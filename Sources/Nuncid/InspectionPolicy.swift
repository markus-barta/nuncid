import Foundation

/// User intent is independent of transient capture availability and pin state.
/// Intentionally starts OFF on launch; sleep never changes the user's intent.
struct DetectionMode: Equatable {
    private(set) var enabled = false
    mutating func toggle() { enabled.toggle() }
    mutating func stop() { enabled = false }
    func keepsWindow(pinned: Bool) -> Bool { enabled || pinned }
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
    func widthIsCapped(_ width: CGFloat, baseline: CGSize) -> Bool {
        baseline.width > 0 && width >= baseline.width && width < baseline.width * scale
    }

    /// Width can hit the screen edge before height does. The header stays
    /// native and the body scales uniformly. Drop only the unused strip
    /// beneath a magnified preset, never the user's saved zoom or size.
    func windowSize(baseline: CGSize, visible: CGRect, fitHeightToWidth: Bool) -> CGSize {
        let requested = requestedSize(baseline: baseline)
        let size = Self.bounded(requested, visible: visible)
        guard fitHeightToWidth, widthIsCapped(size.width, baseline: baseline) else { return size }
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
