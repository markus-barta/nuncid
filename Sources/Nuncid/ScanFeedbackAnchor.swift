import Foundation

struct ScanFeedbackAnchorID: Hashable, Sendable {
    let literal: String
    let minX: Int
    let minY: Int
    let width: Int
    let height: Int

    init(literal: String, bounds: CGRect) {
        self.literal = literal
        minX = Self.quantized(bounds.minX)
        minY = Self.quantized(bounds.minY)
        width = Self.quantized(bounds.width)
        height = Self.quantized(bounds.height)
    }

    private static func quantized(_ value: CGFloat) -> Int {
        guard value.isFinite else { return 0 }
        return Int((value * 2).rounded())
    }
}

struct ScanFeedbackAnchor: Hashable, Identifiable, Sendable {
    let id: ScanFeedbackAnchorID
    let literal: String
    let bounds: CGRect

    init(literal: String, bounds: CGRect) {
        self.literal = literal
        self.bounds = bounds.standardized
        id = ScanFeedbackAnchorID(literal: literal, bounds: self.bounds)
    }

    /// Maps the parser's stable source order back to the exact Vision span.
    /// This keeps integration free of coordinate-space or range arithmetic.
    init?(token: NearbyToken, fragments: [RecognizedTextFragment]) {
        let fragmentIndex = token.sourceOrder / 1_000_000
        let utf16Location = token.sourceOrder % 1_000_000
        guard fragments.indices.contains(fragmentIndex),
              let bounds = fragments[fragmentIndex].screenBounds(
                forUTF16Range: NSRange(location: utf16Location, length: (token.raw as NSString).length),
                literal: token.raw
              ) else { return nil }
        self.init(literal: token.raw, bounds: bounds)
    }
}
