import Foundation

/// No capture occurs here. Select one initial content target before starting
/// detection; consuming it prevents duplicate dwell/click starts. Persistent
/// detection disables expiry and keeps waiting through permission pauses.
struct MenuBarTargetSelection {
    enum Decision: Equatable {
        case waiting
        case scan(CGPoint)
        case cancelled
    }
    static func isContent(position: CGPoint, screenFrame: CGRect, menuHeight: CGFloat) -> Bool {
        screenFrame.contains(position) && position.y < screenFrame.maxY - menuHeight
    }

    static let timeout: TimeInterval = 15
    static let settleDuration: TimeInterval = 0.35
    private let startedAt: Date
    private let expires: Bool
    private var anchor: CGPoint?
    private var stableSince: Date?
    private var finished = false

    init(now: Date, expires: Bool = true) { startedAt = now; self.expires = expires }

    static func resumeTarget(origin: CGPoint, visible: Bool, pointer: @autoclosure () -> CGPoint,
                             eligible: (CGPoint) -> Bool) -> CGPoint? {
        if visible { return origin }
        let position = pointer()
        return eligible(position) ? position : nil
    }

    mutating func resetDwell() {
        anchor = nil
        stableSince = nil
    }

    mutating func update(position: CGPoint, eligible: Bool, now: Date,
                         clicked: Bool = false, permissionGranted: Bool = true) -> Decision {
        guard !finished else { return .cancelled }
        if !expires, !permissionGranted {
            resetDwell()
            return .waiting
        }
        guard permissionGranted, !expires || now.timeIntervalSince(startedAt) < Self.timeout else {
            finished = true
            return .cancelled
        }
        guard eligible else {
            resetDwell()
            return .waiting
        }
        if clicked {
            finished = true
            return .scan(position)
        }
        if anchor.map({ hypot(position.x - $0.x, position.y - $0.y) > 4 }) ?? true {
            anchor = position
            stableSince = now
        }
        guard let stableSince, now.timeIntervalSince(stableSince) >= Self.settleDuration else { return .waiting }
        finished = true
        return .scan(position)
    }
}
