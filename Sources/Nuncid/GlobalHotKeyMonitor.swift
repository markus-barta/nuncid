import AppKit
import Carbon

private let nuncidHotKeySignature: OSType = 0x4E554E43 // NUNC

private func nuncidHotKeyHandler(_: EventHandlerCallRef?, event: EventRef?, userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var identifier = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &identifier
    )
    guard status == noErr, identifier.signature == nuncidHotKeySignature else { return OSStatus(eventNotHandledErr) }
    let monitor = Unmanaged<GlobalHotKeyMonitor>.fromOpaque(userData).takeUnretainedValue()
    monitor.enqueue(id: identifier.id)
    return noErr
}

@MainActor final class GlobalHotKeyMonitor {
    enum Command: CaseIterable { case inspect, pin, cancel }

    private struct Registration {
        let id: UInt32
        let unregister: () -> Void
    }

    // A Carbon callback can arrive after a replacement, even for the same
    // key. Never reuse an ID across registrations or monitor instances.
    private static var lastID: UInt32 = 0
    private static func nextID() -> UInt32? {
        guard lastID < .max else { return nil }
        lastID += 1
        return lastID
    }

    var onCommand: ((Command) -> Void)?
    private(set) var errors: [Command: String] = [:]
    private var references: [Command: Registration] = [:]
    private var handler: EventHandlerRef?

    init() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            nuncidHotKeyHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &handler
        )
    }

    deinit {
        references.values.forEach { $0.unregister() }
        if let handler { RemoveEventHandler(handler) }
    }

    func isRegistered(_ command: Command) -> Bool {
        handler != nil && references[command] != nil
    }

    func configure(inspect: HotKey?, pin: HotKey?) {
        references.values.forEach { $0.unregister() }
        references.removeAll()
        errors.removeAll()
        register(inspect, command: .inspect)
        register(pin, command: .pin)
    }

    func configureCancellation(enabled: Bool) {
#if DEBUG
        guard !AutomatedWindowProbe.active else { return }
#endif
        if enabled, references[.cancel] != nil { return }
        references.removeValue(forKey: .cancel)?.unregister()
        errors.removeValue(forKey: .cancel)
        if enabled { register(HotKey(keyCode: UInt32(kVK_Escape), modifiers: [], keyLabel: "Esc"), command: .cancel) }
    }

    @discardableResult
    nonisolated fileprivate func enqueue(id: UInt32) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            // Resolve at delivery time. A settings change or a new Escape
            // session may already have retired the originating shortcut.
            guard let self, let command = references.first(where: { $0.value.id == id })?.key else { return }
            onCommand?(command)
        }
    }

#if DEBUG
    // Exercise the real main-actor handoff without installing a Carbon
    // handler, registering a key or delivering any command to the app.
    private init(testing: Void) {}

    static func checkRetirement() async -> [String] {
        let monitor = GlobalHotKeyMonitor(testing: ())
        var calls: [Command] = []
        var retired = 0
        monitor.onCommand = { calls.append($0) }
        func install(_ command: Command) -> UInt32 {
            let id = nextID()!
            monitor.references[command] = Registration(id: id) { retired += 1 }
            return id
        }

        let old = Command.allCases.map(install)
        let pending = old.map { monitor.enqueue(id: $0) }
        monitor.configure(inspect: nil, pin: nil)
        let fresh = Command.allCases.map(install)
        for task in pending { await task.value }
        for id in old { await monitor.enqueue(id: id).value }
        guard calls.isEmpty, retired == old.count else { return ["retired shortcut invoked or not released"] }
        for id in fresh { await monitor.enqueue(id: id).value }
        guard calls == Command.allCases else { return ["fresh shortcut did not reach its own command"] }

        guard let id = monitor.references[.cancel]?.id else { return ["missing Escape registration"] }
        let staleEscape = monitor.enqueue(id: id)
        monitor.references.removeValue(forKey: .cancel)?.unregister()
        let currentEscape = install(.cancel)
        await staleEscape.value
        await monitor.enqueue(id: currentEscape).value
        guard calls == Command.allCases + [.cancel] else { return ["old Escape reached a new session"] }
        print("Replaced shortcuts and retired Escape callbacks stayed silent while current commands arrived")
        return []
    }
#endif

    private func register(_ hotKey: HotKey?, command: Command) {
        guard let hotKey else { return }
        guard let id = Self.nextID() else {
            errors[command] = "Restart Nuncid to register more shortcuts."
            return
        }
        var reference: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: nuncidHotKeySignature, id: id)
        let status = RegisterEventHotKey(
            hotKey.keyCode,
            hotKey.modifiers.carbonValue,
            identifier,
            GetApplicationEventTarget(),
            0,
            &reference
        )
        if status == noErr, let reference {
            references[command] = Registration(id: id) { _ = UnregisterEventHotKey(reference) }
        } else {
            errors[command] = "macOS could not register \(hotKey.label) (error \(status))."
        }
    }
}
