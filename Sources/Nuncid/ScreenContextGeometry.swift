import AppKit
import CoreGraphics

struct ScreenContextWindow: Equatable {
    // A window with no source ID still occludes the windows behind it.
    let id: Int?
    let bounds: CGRect
}

enum ScreenContextGeometry {
    /// Front-to-back ownership. A line crossing a window/occlusion boundary is
    /// not safe context; discard it rather than borrowing text from both apps.
    static func owner(of bounds: CGRect, windows: [ScreenContextWindow]) -> Int? {
        guard !bounds.isEmpty, !bounds.isNull, !bounds.isInfinite else { return nil }
        guard let first = windows.first(where: { $0.bounds.intersects(bounds) }), first.bounds.contains(bounds) else { return nil }
        return first.id
    }

    /// In addition to capture-time ownership, read current blockers once
    /// after OCR. A card may have moved over new text during recognition.
    static func visibleText(_ recognized: [RecognizedTextFragment], in capture: CGRect,
                            windows: [ScreenContextWindow], blockers: () -> [CGRect])
        -> ([RecognizedTextFragment], OCRContextInput) {
        guard !recognized.isEmpty else { return ([], OCRContextInput(fragments: [])) }
        let frames = blockers()
        var fragments: [RecognizedTextFragment] = []
        var context: [OCRContextFragment] = []
        fragments.reserveCapacity(recognized.count)
        context.reserveCapacity(recognized.count)
        for fragment in recognized {
            let bounds = fragment.screenBounds
            guard !frames.contains(where: { $0.intersects(bounds) }),
                  let group = owner(of: bounds, windows: windows) else { continue }
            let index = fragments.count
            let region = fragment.normalizedBounds
            let edgeMargin = max(3, bounds.width / CGFloat(max(1, fragment.text.count)))
            fragments.append(fragment)
            context.append(OCRContextFragment(text: fragment.text, lineIndex: index, order: index,
                confidence: Double(fragment.confidence),
                region: OCRNormalizedRegion(x: region.minX, y: region.minY, width: region.width, height: region.height),
                contextGroup: group,
                startClipped: bounds.minX - capture.minX < edgeMargin,
                endClipped: capture.maxX - bounds.maxX < edgeMargin))
        }
        return (fragments, OCRContextInput(fragments: context))
    }

    static func isCompleteIdentifier(_ bounds: CGRect, in capture: CGRect) -> Bool {
        guard capture.width > 6, capture.height > 6 else { return false }
        return capture.insetBy(dx: 3, dy: 3).contains(bounds)
    }

    @MainActor static func windows(for capture: CapturePlan) -> [ScreenContextWindow] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return windows(for: capture, from: info as? [[String: Any]] ?? []) { id in
            NSApp.window(withWindowNumber: id)?.ignoresMouseEvents == true
        }
    }

    static func windows(for capture: CapturePlan, from info: [[String: Any]],
                        ignoresMouseEvents: (Int) -> Bool) -> [ScreenContextWindow] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return info.compactMap { window in
            guard (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = window[kCGWindowNumber as String] as? Int,
                  let dictionary = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else { return nil }
            // Keep our interactive surfaces in front-to-back order even
            // if they close mid-read. The transparent marker layer is not
            // an obstruction. An unknown own window blocks by default.
            let own = window[kCGWindowOwnerPID as String] as? pid_t == ownPID
            if own && ignoresMouseEvents(id) { return nil }
            return ScreenContextWindow(id: own ? nil : id, bounds: capture.appKitRect(forQuartz: rect))
        }
    }
}
