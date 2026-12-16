import Foundation

/// User intent is independent of transient capture availability and pin state.
/// Intentionally starts OFF on launch; sleep never changes the user's intent.
struct DetectionMode: Equatable {
    private(set) var enabled = false
    mutating func toggle() { enabled.toggle() }
    mutating func stop() { enabled = false }
    func keepsWindow(pinned: Bool) -> Bool { enabled || pinned }
}

/// Keep the bottom-left pair readable by older versions. In either view a
/// preset may change height while a lookup completes, so its top travels
/// with the pair only when the user explicitly positions that window.
struct PinnedPlacement {
    let display: String
    let scale: CGFloat
    let bottom: CGPoint
    private(set) var top: CGFloat?

    init(display: String, scale: CGFloat, frame: CGRect, anchorTop: Bool) {
        self.display = display
        self.scale = scale
        bottom = frame.origin
        top = anchorTop ? frame.maxY : nil
    }

    init?(defaults: UserDefaults, display: String, scale: CGFloat, anchorTop: Bool) {
        guard let pair = defaults.string(forKey: "pinnedOrigin.\(display)") else { return nil }
        let fields = pair.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 2, let x = Double(fields[0]), let y = Double(fields[1]),
              x.isFinite, y.isFinite else { return nil }
        self.display = display
        self.scale = scale
        bottom = CGPoint(x: x, y: y)
        if anchorTop, let saved = defaults.dictionary(forKey: "pinnedTop.\(display)"),
           saved["origin"] as? String == pair, saved["scale"] as? Double == Double(scale),
           let value = saved["top"] as? Double, value.isFinite, value > y {
            top = CGFloat(value)
        }
    }

    func save(to defaults: UserDefaults) {
        let pair = "\(bottom.x),\(bottom.y)"
        defaults.set(pair, forKey: "pinnedOrigin.\(display)")
        let key = "pinnedTop.\(display)"
        if let top {
            defaults.set(["origin": pair, "scale": Double(scale), "top": Double(top)] as [String: Any], forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    mutating func origin(size: CGSize, visible: CGRect, firstResult: Bool) -> CGPoint {
        let point = CGPoint(x: bottom.x, y: top.map { $0 - size.height } ?? bottom.y)
        let clamped = PanelPlacement.clamped(origin: point, size: size, visibleFrame: visible)
        // A legacy pin has no height. Restore the first result at the old
        // bottom and hold its top in memory, without migrating on read.
        if top == nil, firstResult { top = clamped.y + size.height }
        return clamped
    }
}

struct InspectionZoom: Equatable {
    static let key = "inspectionZoomPercent"
    static let minimum = 30
    static let maximum = 300
    static let step = 10
    static let headerHeight: CGFloat = 58
    static let minimumWindow = CGSize(width: 300, height: 130)
    let percent: Int
    var scale: CGFloat { CGFloat(percent) / 100 }

    init(_ percent: Int = 100) { self.percent = min(Self.maximum, max(Self.minimum, percent)) }
    func changed(by steps: Int) -> Self { Self(percent + steps * Self.step) }
    static func load(defaults: UserDefaults = .standard) -> Self {
        guard defaults.object(forKey: key) != nil else { return Self() }
        return Self(defaults.integer(forKey: key))
    }
    func persist(defaults: UserDefaults = .standard) { defaults.set(percent, forKey: Self.key) }

    /// Chrome is kept at native size. Everything below it, including spacing,
    /// icons and hit targets, is magnified together without reflowing text.
    func requestedSize(baseline: CGSize) -> CGSize {
        CGSize(width: max(Self.minimumWindow.width, baseline.width * scale),
               height: max(Self.minimumWindow.height, Self.headerHeight + max(0, baseline.height - Self.headerHeight) * scale))
    }
    static func bounded(_ size: CGSize, visible: CGRect) -> CGSize {
        CGSize(width: min(max(minimumWindow.width, size.width), max(1, visible.width - 16)),
               height: min(max(minimumWindow.height, size.height), max(1, visible.height - 16)))
    }

    // AppKit expands a fractional frame outward. Multiply before dividing:
    // 700 * 1.1 would request 770.0000000000001 pt and open a 771 pt panel.
    private func presetWidth(_ width: CGFloat) -> CGFloat {
        ceil(width * CGFloat(percent) / 100)
    }

    func widthIsCapped(_ width: CGFloat, baseline: CGSize) -> Bool {
        baseline.width > 0 && width >= baseline.width && width < presetWidth(baseline.width)
    }

    /// Width can hit the screen edge before height does. The header stays
    /// native and the body scales uniformly. Drop only the unused strip
    /// beneath a magnified preset, never the user's saved zoom or size.
    func windowSize(baseline: CGSize, visible: CGRect, preset: Bool, fitHeightToWidth: Bool) -> CGSize {
        var requested = requestedSize(baseline: baseline)
        if preset { requested.width = presetWidth(baseline.width) }
        let size = Self.bounded(requested, visible: visible)
        guard preset, fitHeightToWidth, widthIsCapped(size.width, baseline: baseline) else { return size }
        let scaledBody = (baseline.height - Self.headerHeight) * (size.width / baseline.width)
        let height = max(Self.minimumWindow.height, ceil(Self.headerHeight + scaledBody))
        return CGSize(width: size.width, height: min(size.height, height))
    }
    func baseline(afterResize size: CGSize) -> CGSize {
        CGSize(width: size.width / scale, height: Self.headerHeight + max(0, size.height - Self.headerHeight) / scale)
    }

    /// Scales the card body into the window. The result is never larger than
    /// the body area, so the window does not need a scrollbar.
    static func contentScale(natural: CGSize, available: CGSize) -> CGFloat {
        guard natural.width > 0.5, natural.height > 0.5, available.width > 0.5, available.height > 0.5 else { return 1 }
        return min(available.width / natural.width, available.height / natural.height)
    }
}
