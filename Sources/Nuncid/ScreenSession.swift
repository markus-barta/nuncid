import AppKit

/// Notifications close the gate immediately. A wake or unlock notification
/// only removes its own blocker. Every read still checks the current session.
final class ScreenSession: @unchecked Sendable {
    static let shared = ScreenSession()
    enum Blocker: Hashable { case locked, inactive, asleep }
    private let lock = NSLock()
    private var blockers: Set<Blocker> = []
    private let probe: @Sendable () -> Bool
    private var generation = 0
    // Retire queued tiles on layout changes. Permission checks and
    // tracker reads for verified results can continue.
    private var layout = 0

    func displaysChanged() {
        lock.withLock { layout += 1 }
    }

    init(probe: @escaping @Sendable () -> Bool = { ScreenSession.currentDesktop() }) {
        self.probe = probe
    }

    func set(_ blocker: Blocker, active: Bool) {
        lock.withLock {
            if active {
                blockers.insert(blocker)
                generation += 1
            } else if blockers.remove(blocker) != nil {
                // Reads created during a pause cannot cross its end either.
                generation += 1
            }
        }
    }

    // A quick lock/unlock still invalidates work already queued or in flight.
    struct Read: Sendable {
        fileprivate let session: ScreenSession
        fileprivate let generation: Int
        fileprivate let layout: Int

        private static func awakeBounds(_ id: CGDirectDisplayID) -> CGRect? {
            guard CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else { return nil }
            return CGDisplayBounds(id)
        }

        func matches(_ plan: CapturePlan, awakeBounds: (CGDirectDisplayID) -> CGRect? = Self.awakeBounds) -> Bool {
            guard !Task.isCancelled, !plan.rect.isEmpty, !plan.displayBounds.isInfinite,
                  plan.displayBounds.contains(plan.rect), awakeBounds(plan.displayID) == plan.displayBounds
            else { return false }
            return session.lock.withLock { layout == session.layout && generation == session.generation && session.blockers.isEmpty }
        }

        // Quartz takes a global rectangle. Recheck the intended display on
        // both sides so a change during the call discards the image before OCR.
        func sample<T>(plan: CapturePlan, awakeBounds: (CGDirectDisplayID) -> CGRect? = Self.awakeBounds,
                       _ body: () -> T?) -> T? {
            guard !Task.isCancelled, current, matches(plan, awakeBounds: awakeBounds), let image = body(),
                  current, matches(plan, awakeBounds: awakeBounds) else { return nil }
            return image
        }

        func sample<T>(_ body: () -> T?) -> T? {
            guard current else { return nil }
            return body()
        }

        var current: Bool {
            guard session.lock.withLock({ generation == session.generation && session.blockers.isEmpty }),
                  session.probe() else { return false }
            return session.lock.withLock { generation == session.generation }
        }
    }

    var read: Read { lock.withLock { Read(session: self, generation: generation, layout: layout) } }
    var available: Bool { read.current }

    static func permits(_ session: [String: Any]?) -> Bool {
        guard let session, session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session[kCGSessionLoginDoneKey as String] as? Bool == true else { return false }
        // This supplemental flag is not an SDK constant. It can be absent
        // on an unlocked desktop, but a malformed value must never grant access.
        guard let locked = session["CGSSessionScreenIsLocked"] else { return true }
        return locked as? Bool == false
    }

    private static func currentDesktop() -> Bool {
        guard permits(CGSessionCopyCurrentDictionary() as? [String: Any]) else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains { CGDisplayIsAsleep($0) == 0 }
    }
}

/// Keep observing when detection is off, before its first target, and while
/// paused. Screen permission sampling also needs to respect the lock screen.
final class ScreenSessionObserver: NSObject {
    private let session: ScreenSession
    private let changed: @MainActor @Sendable (Bool) -> Void
    private static let locked = Notification.Name("com.apple.screenIsLocked")
    private static let unlocked = Notification.Name("com.apple.screenIsUnlocked")

    @MainActor init(session: ScreenSession, changed: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.session = session
        self.changed = changed
        super.init()
        for name in [NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(receive), name: name, object: nil)
        }
        for name in [NSApplication.didChangeScreenParametersNotification, NSApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(receive), name: name, object: nil)
        }
        for name in [Self.locked, Self.unlocked] {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(receive), name: name,
                                                               object: nil, suspensionBehavior: .deliverImmediately)
        }
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func receive(_ notification: Notification) {
        let blocker: ScreenSession.Blocker, pause: Bool
        if notification.name == NSApplication.didChangeScreenParametersNotification {
            session.displaysChanged()
        }
        switch notification.name {
        case NSWorkspace.activeSpaceDidChangeNotification, NSApplication.didChangeScreenParametersNotification,
             NSApplication.didBecomeActiveNotification:
            Task { @MainActor [changed] in changed(false) }
            return
        case Self.locked: (blocker, pause) = (.locked, true)
        case Self.unlocked: (blocker, pause) = (.locked, false)
        case NSWorkspace.sessionDidResignActiveNotification: (blocker, pause) = (.inactive, true)
        case NSWorkspace.sessionDidBecomeActiveNotification: (blocker, pause) = (.inactive, false)
        case NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification: (blocker, pause) = (.asleep, true)
        case NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification: (blocker, pause) = (.asleep, false)
        default: return
        }
        session.set(blocker, active: pause)
        Task { @MainActor [changed] in changed(pause) }
    }
}
