import Foundation
import CoreGraphics
import Vision

/// Describes the captured Quartz rectangle and the display coordinate spaces it
/// belongs to. Quartz uses a top-left global origin while AppKit uses a
/// bottom-left global origin; keeping both display frames makes conversion
/// deterministic even when a display has a negative origin.
struct CapturePlan: Sendable {
    let displayID: CGDirectDisplayID
    let rect: CGRect
    let displayBounds: CGRect
    let screenFrame: CGRect

    /// Converts a Vision normalized bounding box (bottom-left image origin) to
    /// the Quartz global coordinate space used by CGWindowListCreateImage.
    func quartzRect(forVisionNormalized normalized: CGRect) -> CGRect {
        let normalized = normalized.standardized
        return CGRect(
            x: rect.minX + normalized.minX * rect.width,
            y: rect.maxY - normalized.maxY * rect.height,
            width: normalized.width * rect.width,
            height: normalized.height * rect.height
        ).standardized
    }

    /// Converts a Quartz global rectangle to AppKit's global screen space.
    func appKitRect(forQuartz quartzRect: CGRect) -> CGRect {
        Self.appKitRect(quartzRect: quartzRect, displayBounds: displayBounds, screenFrame: screenFrame)
    }

    func appKitRect(forVisionNormalized normalized: CGRect) -> CGRect {
        appKitRect(forQuartz: quartzRect(forVisionNormalized: normalized))
    }

    static func appKitRect(quartzRect: CGRect, displayBounds: CGRect, screenFrame: CGRect) -> CGRect {
        let quartzRect = quartzRect.standardized
        return CGRect(
            x: screenFrame.minX + quartzRect.minX - displayBounds.minX,
            y: screenFrame.maxY - (quartzRect.maxY - displayBounds.minY),
            width: quartzRect.width,
            height: quartzRect.height
        ).standardized
    }

    /// Keep observations ordered by distance from the tile center.
    var normalizedFocus: CGPoint {
        guard rect.width > 0, rect.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let focus = CGPoint(x: rect.midX, y: rect.midY)
        return CGPoint(
            x: (focus.x - rect.minX) / rect.width,
            y: (rect.maxY - focus.y) / rect.height
        )
    }
}

struct RecognizedTextSpan: Hashable, Sendable {
    let literal: String
    let utf16Range: NSRange
    let normalizedBounds: CGRect
    let screenBounds: CGRect
}

/// A Vision result with its confidence and geometry preserved after the
/// request finishes. `spans` contains exact boxes for identifier-like pieces,
/// with a line fallback only when a single identifier has no box.
struct RecognizedTextFragment: Hashable, Sendable {
    let text: String
    let confidence: Float
    let normalizedBounds: CGRect
    let screenBounds: CGRect
    let spans: [RecognizedTextSpan]

    func screenBounds(forUTF16Range range: NSRange, literal: String) -> CGRect? {
        let line = text as NSString
        guard range.location >= 0, range.length > 0, range.length <= line.length,
              range.location <= line.length - range.length,
              line.substring(with: range) == literal else { return nil }

        // Attached labels classify the digits of "PR #42". Vision's
        // identifier span includes the hash. Never search another position.
        var expected = range
        if range.location > 0, line.character(at: range.location - 1) == UInt16(UInt8(ascii: "#")),
           literal.utf8.allSatisfy({ (48...57).contains($0) }) {
            expected = NSRange(location: range.location - 1, length: range.length + 1)
        }
        if spans.isEmpty {
            // A line box is useful only for a single unambiguous identifier.
            // Stop at the second match even on a dense line without boxes.
            let pattern = ScreenOCR.identifierRegex
            let full = NSRange(location: 0, length: line.length)
            guard pattern.firstMatch(in: text, range: full)?.range == expected else { return nil }
            let end = NSMaxRange(expected)
            let rest = NSRange(location: end, length: line.length - end)
            return pattern.firstMatch(in: text, range: rest) == nil ? screenBounds : nil
        }

        let label = expected == range ? literal : "#" + literal
        var found: CGRect?
        for span in spans where span.utf16Range == expected {
            guard found == nil, span.literal == label else { return nil }
            found = span.screenBounds
        }
        return found
    }
}

/// Large context reads can confuse the last "l" in a GitHub pull URL
/// with "1". Only accept an independent, complete reading at the same
/// position in a tile of the original image. Never infer a URL from a typo.
struct PullURLCheck {
    private static let ambiguous = try! NSRegularExpression(
        pattern: #"\Ahttps://github\.com/[A-Za-z0-9-]+/[A-Za-z0-9_.-]+/pul1/[0-9]+\z"#
    )

    // Checking only the first of two suspect lines could make its repository
    // look unique and lend it to an otherwise ambiguous PR mention.
    static func onlyCandidate(in lines: [String]) -> Int? {
        let indices = lines.indices.filter { lines[$0].contains("/pul1/") }
        return indices.count == 1 ? indices[0] : nil
    }

    let crop: CGRect
    private let line: CGRect
    private let expected: String

    init?(text: String, bounds: CGRect, capture: CGSize, pixels: CGSize) {
        guard capture.height > 300, capture.width > 0, let path = text.range(of: "/pul1/", options: .backwards),
              Self.ambiguous.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { return nil }
        // Vision uses a bottom-left origin, CGImage cropping a top-left origin.
        line = Self.pixelRect(bounds, in: CGRect(origin: .zero, size: pixels))
        let width = min(pixels.width, 620 * pixels.width / capture.width)
        let height = 300 * pixels.height / capture.height
        crop = CGRect(x: min(max(0, line.midX - width / 2), pixels.width - width),
                      y: min(max(0, line.midY - height / 2), pixels.height - height),
                      width: width, height: height).integral
        guard !line.isEmpty, crop.insetBy(dx: 2, dy: 2).contains(line) else { return nil }
        expected = text.replacingCharacters(in: path, with: "/pull/")
    }

    private static func pixelRect(_ box: CGRect, in image: CGRect) -> CGRect {
        CGRect(x: image.minX + box.minX * image.width, y: image.minY + (1 - box.maxY) * image.height,
               width: box.width * image.width, height: box.height * image.height)
    }

    func confirms(_ text: String, bounds: CGRect) -> Bool {
        guard text == expected else { return false }
        let other = Self.pixelRect(bounds, in: crop)
        let overlap = line.intersection(other)
        let largerArea = max(line.width * line.height, other.width * other.height)
        return !overlap.isNull && overlap.width * overlap.height > 0.6 * largerArea
    }
}

actor ScreenOCR {
    fileprivate static let identifierRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z][A-Za-z0-9]{1,31}-[0-9]+|#[0-9]+|[0-9]+(?:\.[0-9]+){2,}|[0-9]+"#
    )

    /// Geometry-preserving API for anchored scan feedback.
    func recognizeFragments(plan: CapturePlan, read: ScreenSession.Read)
        -> (started: ContinuousClock.Instant, fragments: [RecognizedTextFragment]) {
        // Timestamp on the OCR actor so queueing cannot use up the next pause.
        let started = ContinuousClock.now
        return (started, performRecognition(plan: plan, read: read))
    }

    private func performRecognition(plan: CapturePlan, read: ScreenSession.Read) -> [RecognizedTextFragment] {
        guard let image = read.sample(plan: plan, {
            CGWindowListCreateImage(plan.rect, .optionOnScreenOnly, kCGNullWindowID,
                                    [.boundsIgnoreFraming, .bestResolution])
        }) else { return [] }

        let observations = observe(image)
        guard !Task.isCancelled else { return [] }
        let target = plan.rect.height > 300 ? PullURLCheck.onlyCandidate(in: observations.map {
            $0.topCandidates(1).first?.string ?? ""
        }) : nil
        let focus = plan.normalizedFocus
        return observations.enumerated().compactMap { index, observation -> (RecognizedTextFragment, CGFloat)? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let normalizedBounds = observation.boundingBox.standardized
            var text = candidate.string
            if index == target, !Task.isCancelled,
               let check = PullURLCheck(text: text, bounds: normalizedBounds, capture: plan.rect.size,
                                        pixels: CGSize(width: image.width, height: image.height)),
               let crop = image.cropping(to: check.crop) {
                for line in observe(crop) {
                    if let reading = line.topCandidates(1).first, check.confirms(reading.string, bounds: line.boundingBox) {
                        text = reading.string
                        break
                    }
                }
            }
            let fragment = RecognizedTextFragment(
                text: text,
                confidence: candidate.confidence,
                normalizedBounds: normalizedBounds,
                screenBounds: plan.appKitRect(forVisionNormalized: normalizedBounds),
                spans: identifierSpans(in: candidate, text: text, plan: plan)
            )
            let distance = hypot(normalizedBounds.midX - focus.x, normalizedBounds.midY - focus.y)
            return (fragment, distance)
        }
        .sorted { $0.1 < $1.1 }
        .map(\.0)
    }

    private func observe(_ image: CGImage) -> [VNRecognizedTextObservation] {
        guard !Task.isCancelled else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "de-DE"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.018
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return [] }

        return request.results ?? []
    }

    private func identifierSpans(in candidate: VNRecognizedText, text string: String, plan: CapturePlan) -> [RecognizedTextSpan] {
        // The only confirmed substitution is one ASCII character. The number
        // keeps its original UTF-16 offset and full-capture Vision geometry.
        let nsString = string as NSString
        // This deliberately recognizes shapes rather than projects/sources.
        // Project inference remains the resolver's responsibility.
        var occupied: [NSRange] = []
        var spans: [RecognizedTextSpan] = []
        for match in Self.identifierRegex.matches(in: string, range: NSRange(location: 0, length: nsString.length)) {
            guard !occupied.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                  let swiftRange = Range(match.range, in: candidate.string),
                  let box = try? candidate.boundingBox(for: swiftRange) else { continue }
            let normalizedBounds = box.boundingBox.standardized
            spans.append(RecognizedTextSpan(
                literal: nsString.substring(with: match.range),
                utf16Range: match.range,
                normalizedBounds: normalizedBounds,
                screenBounds: plan.appKitRect(forVisionNormalized: normalizedBounds)
            ))
            occupied.append(match.range)
        }
        return spans
    }
}
