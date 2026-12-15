import Foundation

/// No capture occurs here. Select one initial content target before starting
/// detection. The wait never expires. A pause resets the dwell, and a
/// consumed selection cannot trigger another scan.
struct MenuBarTargetSelection {
    enum Decision: Equatable {
        case waiting
        case scan(CGPoint)
        case cancelled
    }
    static func isContent(position: CGPoint, screenFrame: CGRect, menuHeight: CGFloat) -> Bool {
        screenFrame.contains(position) && position.y < screenFrame.maxY - menuHeight
    }

    static let settleDuration: TimeInterval = 0.35
    private var anchor: CGPoint?
    private var stableSince: Date?
    private var finished = false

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
        guard permissionGranted, eligible else {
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
