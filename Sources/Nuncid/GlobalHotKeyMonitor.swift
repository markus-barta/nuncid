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
    Task { @MainActor in monitor.invoke(id: identifier.id) }
    return noErr
}

@MainActor final class GlobalHotKeyMonitor {
    enum Command: UInt32, CaseIterable { case inspect = 1, pin = 2, cancel = 3 }

    var onCommand: ((Command) -> Void)?
    private(set) var errors: [Command: String] = [:]
    private var references: [Command: EventHotKeyRef] = [:]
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
        references.values.forEach { _ = UnregisterEventHotKey($0) }
        if let handler { RemoveEventHandler(handler) }
    }

    func isRegistered(_ command: Command) -> Bool {
        handler != nil && references[command] != nil
    }

    func configure(inspect: HotKey?, pin: HotKey?) {
        references.values.forEach { _ = UnregisterEventHotKey($0) }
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
        if let reference = references.removeValue(forKey: .cancel) { UnregisterEventHotKey(reference) }
        errors.removeValue(forKey: .cancel)
        if enabled { register(HotKey(keyCode: UInt32(kVK_Escape), modifiers: [], keyLabel: "Esc"), command: .cancel) }
    }

    fileprivate func invoke(id: UInt32) {
        guard let command = Command(rawValue: id) else { return }
        onCommand?(command)
    }

    private func register(_ hotKey: HotKey?, command: Command) {
        guard let hotKey else { return }
        var reference: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: nuncidHotKeySignature, id: command.rawValue)
        let status = RegisterEventHotKey(
            hotKey.keyCode,
            hotKey.modifiers.carbonValue,
            identifier,
            GetApplicationEventTarget(),
            0,
            &reference
        )
        if status == noErr, let reference {
            references[command] = reference
        } else {
            errors[command] = "macOS could not register \(hotKey.label) (error \(status))."
        }
    }
}
