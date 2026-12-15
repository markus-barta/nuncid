import AppKit
import Combine

enum MenuBarScanOutcome: Equatable {
    case armed
    case cancelled
    case permissionRequired
}

enum MenuBarAccessibilityPolicy {
    static let openMenuActionName = "Open Nuncid menu"
}

// currentEvent remains the last event even after a cancelled click. Keep
// mouse provenance only while AppKit is actually dispatching the gesture.
// Nested events must not inherit the enclosing click.
@MainActor final class NuncidApplication: NSApplication {
    private(set) var mouseDispatch: NSEvent?

    override func sendEvent(_ event: NSEvent) {
        let enclosing = mouseDispatch
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp: mouseDispatch = event
        default:
            if enclosing == nil { return super.sendEvent(event) }
            mouseDispatch = nil
        }
        defer { mouseDispatch = enclosing }
        super.sendEvent(event)
    }
}

struct MenuBarClickRouter {
    enum Action { case toggleDetection, openMenu, ignore }
    private var lastRelease = -TimeInterval.infinity

    @MainActor mutating func action(for button: NSStatusBarButton) -> Action {
        let event = NSApp.currentEvent
        let dispatch = (NSApp as? NuncidApplication)?.mouseDispatch
        return action(for: event, dispatch: dispatch, now: ProcessInfo.processInfo.systemUptime,
                      fromAppContent: isContentEvent(event, button))
    }

    // The menu bar may present the button in another window on another
    // display. Exclude our own content, not a different window number.
    @MainActor private func isContentEvent(_ event: NSEvent?, _ sender: NSStatusBarButton) -> Bool {
        guard let window = event?.window, window !== sender.window,
              NSApp.windows.contains(window), let view = window.contentView else { return false }
        func hasStatusButton(_ view: NSView) -> Bool {
            view is NSStatusBarButton || view.subviews.contains(where: hasStatusButton)
        }
        return !hasStatusButton(view)
    }

    mutating func action(for event: NSEvent?, dispatch: NSEvent?, now: TimeInterval, fromAppContent: Bool) -> Action {
        guard let dispatch else {
            // currentEvent is often the last movement, modifier or system
            // event when an accessibility command invokes the button.
            switch event?.type {
            case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                 .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                 .otherMouseDown, .otherMouseUp, .otherMouseDragged: return .ignore
            case .keyDown, .keyUp: return event?.isARepeat == true ? .ignore : .openMenu
            default: return .openMenu
            }
        }
        // A button can synchronously track the up event inside mouseDown.
        // Match the live dispatch even if the main thread was busy.
        guard let event, event.timestamp <= now, event.timestamp > lastRelease else { return .ignore }
        switch (dispatch.type, event.type) {
        case (.leftMouseDown, .leftMouseUp), (.rightMouseDown, .rightMouseUp):
            guard dispatch.timestamp <= event.timestamp else { return .ignore }
        case (.leftMouseUp, .leftMouseUp), (.rightMouseUp, .rightMouseUp):
            guard dispatch.timestamp == event.timestamp else { return .ignore }
        default: return .ignore
        }
        lastRelease = event.timestamp
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) { return .openMenu }
        return fromAppContent ? .ignore : .toggleDetection
    }
}

@MainActor final class MenuBarActionTarget: NSObject {
    let action: () -> Void

    init(_ action: @escaping () -> Void) {
        self.action = action
    }

    @objc func invoke(_ sender: Any?) { action() }

    static func updateItem(_ shown: UpdatePresentation.Action, driver: AppUpdater) -> NSMenuItem {
        let item = NSMenuItem(title: shown.title, action: #selector(invoke(_:)), keyEquivalent: "")
        let target = MenuBarActionTarget { [weak item, weak driver] in
            guard let driver, !driver.performAction(shown) else { return }
            // Refresh the label but retire the stale command. Opening the
            // menu again creates a fresh item bound to that exact update.
            item?.title = driver.presentation.action?.title ?? driver.presentation.menuTitle
            item?.isEnabled = false
        }
        item.target = target
        item.representedObject = target
        return item
    }
}

@MainActor final class NuncidStatusItemController: NSObject, NSMenuDelegate {
    private var versionTitles: [(item: NSMenuItem, rest: NSAttributedString, full: NSAttributedString)] = []

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        // AppKit owns highlight timing for both keyboard and mouse.
        for title in versionTitles where title.item.menu === menu {
            let next = item === title.item ? title.full : title.rest
            if title.item.attributedTitle != next { title.item.attributedTitle = next }
        }
    }

    private func addVersionItem(_ version: String, scheme: VersionScheme?, prefix: String, to menu: NSMenu) {
        let item = addActionItem(prefix + version, to: menu) { VersionDisplay.copy(version) }
        let label = prefix + VersionDisplay.label(version, scheme: scheme) + " · Copy version"
        item.setAccessibilityLabel(label)
        item.toolTip = label
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let rest = VersionDisplay.attributed(version, scheme: scheme, prefix: prefix, font: font)
        let full = VersionDisplay.attributed(version, scheme: scheme, prefix: prefix, font: font,
                                             reveal: 1, menuHighlight: true)
        item.attributedTitle = rest
        versionTitles.append((item, rest, full))
    }

    private let state: AppState
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let scanFeedback = MenuBarScanFeedbackController()
    private var clickRouter = MenuBarClickRouter()
    private var handlingClick = false
    private var cancellables = Set<AnyCancellable>()
    private var menuActionTargets: [MenuBarActionTarget] = []

    init(state: AppState) {
        self.state = state
        super.init()
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusItemClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: MenuBarAccessibilityPolicy.openMenuActionName) { [weak self, weak button] in
                guard let self, let button else { return false }
                self.openMenu(from: button)
                return true
            },
        ])
        state.$hoverScanningEnabled
            .combineLatest(state.$hoverMatchFound, state.updater.$state)
            .sink { [weak self] hoverEnabled, matchFound, updateState in
                guard let button = self?.statusItem.button else { return }
                MenuBarIconPresentation.apply(to: button, hoverEnabled: hoverEnabled,
                                              matchFound: matchFound, updateReady: updateState == .ready)
            }
            .store(in: &cancellables)
    }

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        // Opening the menu calls performClick with a temporary menu attached.
        guard !handlingClick, statusItem.menu == nil else { return }
        handlingClick = true
        defer { handlingClick = false }
        switch clickRouter.action(for: sender) {
        case .ignore: break
        case .toggleDetection: toggleDetection(from: sender)
        case .openMenu: openMenu(from: sender)
        }
    }

    private func toggleDetection(from button: NSStatusBarButton) {
        let outcome = state.performMenuBarScan()
        switch outcome {
        case .armed:
            scanFeedback.show(.armed, anchoredTo: button)
        case .cancelled:
            scanFeedback.dismiss()
        case .permissionRequired:
            let access = state.permissionFlow
            scanFeedback.show(.blocked(access.access, canRestart: access.canRestart), anchoredTo: button)
        }
    }

    private func openMenu(from button: NSStatusBarButton) {
        guard statusItem.menu == nil else { return }
        state.refreshScreenRecordingAccess()
        let menu = makeMenu()
        statusItem.menu = menu
        defer { statusItem.menu = nil }
        button.performClick(nil)
    }

    private func makeMenu() -> NSMenu {
        menuActionTargets.removeAll()
        let menu = NSMenu()

        versionTitles.removeAll()
        menu.delegate = self
        addVersionItem(NuncidBrand.version, scheme: NuncidBrand.versionScheme, prefix: "Nuncid version ", to: menu)
        let update = state.updater
        let updateRow = update.presentation
        if let version = updateRow.version, let scheme = update.latestScheme {
            addVersionItem(version, scheme: scheme, prefix: updateRow.status + " ", to: menu)
        } else {
            addDisabledItem(updateRow.menuTitle, to: menu)
        }
        if let action = updateRow.action, update.canAct {
            menu.addItem(MenuBarActionTarget.updateItem(action, driver: update))
        }
        menu.addItem(.separator())

        addDisabledItem(state.canDetect ? state.menuActivity.text : state.permissionFlow.blockedStatus, to: menu)
        addDisabledItem(state.hoverScanningEnabled ? "Detection on" : "Detection off", image: state.hoverScanningEnabled ? "circle.inset.filled" : "circle", to: menu)
        if let schedule = UpdatePresentation.schedule(available: update.available, automatic: update.automaticallyDownloads,
                                                       cadence: update.cadence) {
            addDisabledItem(schedule, image: "arrow.clockwise", to: menu)
        }
        if let hotKeyError = state.hotKeyError {
            addDisabledItem(hotKeyError, image: "exclamationmark.triangle.fill", to: menu)
        } else {
            if let inspect = state.inspectHotKey { addDisabledItem("Activation: \(inspect.label)", to: menu) }
            if let pin = state.pinHotKey { addDisabledItem("Pin: \(pin.label)", to: menu) }
        }
        menu.addItem(.separator())

        if !state.hoverScanningEnabled {
            addActionItem(AppState.manualLookupTitle, to: menu) { [weak state] in state?.performManualLookup() }
        }
        if !state.canDetect {
            addActionItem(state.permissionFlow.menuActionTitle, to: menu, action: state.permissionFlow.settingsAction)
            if state.permissionFlow.restartRequired && state.permissionFlow.canRestart {
                addActionItem("Restart Nuncid", to: menu, action: state.permissionFlow.restartAction)
            }
        }
        addActionItem("Settings…", keyEquivalent: ",", to: menu) { [weak state] in state?.openSettings() }
        addActionItem("Version History…", to: menu) { [weak state] in state?.openVersionHistory() }
        addActionItem("About Nuncid", to: menu) { [weak state] in state?.openAbout() }
        addActionItem("Quit Nuncid", keyEquivalent: "q", to: menu) { NSApp.terminate(nil) }
        return menu
    }

#if DEBUG
    func checkSetupRestart() -> Bool {
        let flow = state.permissionFlow
        let driver = state.updater
        flow.settingsOpened()
        let previous = makeMenu()
        guard AppRelaunch.bundleURL() == nil, flow.canRestart,
              let index = previous.items.firstIndex(where: { $0.title == "Restart Nuncid" }),
              let release = ReleaseIdentity(rawVersion: "260919120000.0.0", scheme: .calVer3, sequence: 33)
        else { return false }
        flow.record(preflightGranted: true, access: .ready)
        previous.performActionForItem(at: index)
        guard flow.captureAllowed, !flow.restarting, flow.error == nil else { return false }
        flow.record(preflightGranted: false, access: .missing)
        flow.settingsOpened()
        previous.performActionForItem(at: index)
        guard flow.needsGuidance, flow.error == nil, !flow.restarting else { return false }
        let fresh = makeMenu()
        guard let freshIndex = fresh.items.firstIndex(where: { $0.title == "Restart Nuncid" }) else { return false }
        driver.noteCandidate(release)
        var installs = 0
        driver.showReady { _ in installs += 1 }
        fresh.performActionForItem(at: freshIndex)
        let current = makeMenu()
        guard !flow.canRestart, !flow.restarting, flow.error == nil, flow.restartRequired,
              current.item(withTitle: "Restart Nuncid") == nil,
              current.item(withTitle: "Restart to Update (Release 33)")?.isEnabled == true else { return false }
        flow.openUpdates?()
        return installs == 0 && driver.state == .ready && driver.canAct
    }

    func checkManualCommand() {
        let menu = makeMenu()
        let restore = state.popupInteractionPreferences.restorePinned
        guard let index = menu.items.firstIndex(where: { $0.title == "Look Up a Ticket…" }),
              menu.items[index].isEnabled, menu.items[index].keyEquivalent.isEmpty else {
            fputs("self-test failed: missing manual lookup action\n", stderr)
            Darwin.exit(1)
        }
        menu.performActionForItem(at: index)
        let report = state.explorationDebugSnapshot()
        guard report["pinned"] as? Bool == true, report["cardVisible"] as? Bool == true,
              report["detectionEnabled"] as? Bool == false, report["active"] as? Bool == false,
              report["workers"] as? Int == 0, report["remainingTiles"] as? Int == 0,
              state.popupInteractionPreferences.restorePinned == restore else {
            fputs("self-test failed: manual menu action started scanning or changed a preference\n", stderr)
            Darwin.exit(1)
        }
        state.checkProbeIsolation()
    }

    func debugMenuReport() -> String {
        let menu = makeMenu()
        let screen = statusItem.button?.window?.screen
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let titles = menu.items.map { item in
            let mark = item.isEnabled ? "action" : "status"
            return "\(mark)\t\(item.title)"
        }
        let name = screen?.localizedName ?? "none"
        let id = displayID.map(String.init) ?? "none"
        return (["screen\t\(name)\t\(id)"] + titles).joined(separator: "\n")
    }
#endif

    @discardableResult
    private func addDisabledItem(_ title: String, image: String? = nil, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        if let image { item.image = NSImage(systemSymbolName: image, accessibilityDescription: nil) }
        menu.addItem(item)
        return item
    }

    @discardableResult
    private func addActionItem(
        _ title: String,
        keyEquivalent: String = "",
        to menu: NSMenu,
        action: @escaping () -> Void
    ) -> NSMenuItem {
        let target = MenuBarActionTarget(action)
        menuActionTargets.append(target)
        let item = NSMenuItem(title: title, action: #selector(MenuBarActionTarget.invoke(_:)), keyEquivalent: keyEquivalent)
        item.target = target
        menu.addItem(item)
        return item
    }
}

enum MenuBarFeedback: String, CaseIterable {
    case armed, missing, stale, restart, updates

    static func blocked(_ access: ScreenRecordingAccess, canRestart: Bool) -> Self {
        switch access {
        case .missing: return .missing
        case .stale: return .stale
        case .ready, .unconfirmed: return canRestart ? .restart : .updates
        }
    }

    var title: String {
        switch self {
        case .armed: return "Detection on · Point at an ID"
        case .missing: return "Screen Recording required"
        case .stale: return "Allow Screen Recording again"
        case .restart: return "Restart to finish setup"
        case .updates: return "Setup needs a restart"
        }
    }

    var hint: String {
        switch self {
        case .armed: return "Right-click the icon for Settings"
        case .missing: return "Enable Nuncid in System Settings"
        case .stale: return "Open Nuncid Settings → Privacy"
        case .restart: return "Choose Restart Nuncid in the menu"
        case .updates: return "Review Updates in Nuncid Settings"
        }
    }
}

@MainActor private final class MenuBarScanFeedbackPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor final class MenuBarScanFeedbackController {
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    func show(_ message: MenuBarFeedback, anchoredTo button: NSStatusBarButton) {
        dismiss()
        guard let window = button.window, let screen = window.screen else { return }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let panel = makePanel(message: message, reduceMotion: reduceMotion)
        panel.setFrameOrigin(origin(for: panel.frame.size, below: anchor, in: screen.visibleFrame))
        self.panel = panel
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                panel.animator().alphaValue = 1
            }
        }
        let workItem = DispatchWorkItem { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel else { return }
            if reduceMotion {
                panel.orderOut(nil)
                self.panel = nil
            } else {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.18
                    panel.animator().alphaValue = 0
                })
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self, weak panel] in
                    panel?.orderOut(nil)
                    if self?.panel === panel { self?.panel = nil }
                }
            }
        }
        hideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: workItem)
    }

    func dismiss() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func makePanel(message: MenuBarFeedback, reduceMotion: Bool) -> NSPanel {
        let size = NSSize(width: 280, height: 58)
        let panel = MenuBarScanFeedbackPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        panel.sharingType = .none

        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true

        let symbol = message == .armed ? (reduceMotion ? "viewfinder" : "sparkle.magnifyingglass") : "exclamationmark.shield"
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        icon.contentTintColor = .controlAccentColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: message.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor
        let hint = NSTextField(labelWithString: message.hint)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .labelColor
        let labels = NSStackView(views: [title, hint])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        labels.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(icon)
        effect.addSubview(labels)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: effect.trailingAnchor, constant: -12),
            labels.centerYAnchor.constraint(equalTo: effect.centerYAnchor)
        ])
        panel.contentView = effect
        return panel
    }

    private func origin(for size: NSSize, below anchor: NSRect, in visibleFrame: NSRect) -> NSPoint {
        NSPoint(
            x: min(max(anchor.midX - size.width / 2, visibleFrame.minX + 8), visibleFrame.maxX - size.width - 8),
            y: min(max(visibleFrame.minY + 8, anchor.minY - size.height - 8), visibleFrame.maxY - size.height - 8)
        )
    }

#if DEBUG
    static func checkLayout() -> Bool {
        let controller = MenuBarScanFeedbackController()
        let visible = NSRect(x: -1280, y: 80, width: 1280, height: 750)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for message in MenuBarFeedback.allCases {
                for reduced in [false, true] {
                    let panel = controller.makePanel(message: message, reduceMotion: reduced)
                    panel.appearance = NSAppearance(named: appearance)
                    guard let view = panel.contentView, let stack = view.subviews.compactMap({ $0 as? NSStackView }).first,
                          !panel.canBecomeKey, !panel.canBecomeMain, panel.ignoresMouseEvents,
                          panel.sharingType == .none else { return false }
                    view.layoutSubtreeIfNeeded()
                    let lines = stack.arrangedSubviews.compactMap { $0 as? NSTextField }
                    guard lines.map(\.stringValue) == [message.title, message.hint] else { return false }
                    for line in lines {
                        let frame = line.convert(line.bounds, to: view)
                        // NSTextField pads the glyph alignment rect on each side.
                        let text = line.alignmentRect(forFrame: frame)
                        guard !line.isHiddenOrHasHiddenAncestor, text.width >= line.intrinsicContentSize.width,
                              text.height >= line.intrinsicContentSize.height,
                              text.minX >= 44, text.maxX <= 268, view.bounds.contains(frame) else { return false }
                    }
                    for x in [visible.minX, visible.midX, visible.maxX] {
                        let anchor = NSRect(x: x, y: visible.maxY, width: 22, height: 22)
                        let point = controller.origin(for: panel.frame.size, below: anchor, in: visible)
                        let frame = NSRect(origin: point, size: panel.frame.size)
                        guard visible.insetBy(dx: 8, dy: 8).contains(frame) else { return false }
                    }
                }
            }
        }
        return true
    }

    static func captureProbe(_ message: MenuBarFeedback, to url: URL) {
        let panel = MenuBarScanFeedbackController().makePanel(message: message, reduceMotion: false)
        NuncidWindowPlacement.center(panel)
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard let view = panel.contentView else { Darwin.exit(1) }
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { Darwin.exit(1) }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { Darwin.exit(1) }
            do { try data.write(to: url, options: .atomic); Darwin.exit(0) } catch { Darwin.exit(1) }
        }
    }
#endif
}

#if DEBUG
@MainActor enum MenuBarClickRoutingProbe {
    // Let AppKit deliver a synthetic release to our own unordered panel.
    // No status item, global events, permission prompts or detection.
    private final class Receiver: NSPanel {
        var received: ((NSEvent) -> Void)?
        override func sendEvent(_ event: NSEvent) { received?(event) }
    }

    static func checkDispatch() -> [String] {
        guard let app = NSApp as? NuncidApplication else { return ["missing Nuncid event dispatcher"] }
        let origin = NuncidWindowPlacement.probeScreen?.visibleFrame.origin ?? .zero
        let panel = Receiver(contentRect: CGRect(origin: origin, size: CGSize(width: 24, height: 24)),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let now = ProcessInfo.processInfo.systemUptime
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: 8, y: 8), modifierFlags: [],
                                    timestamp: now, windowNumber: panel.windowNumber, context: nil,
                                    eventNumber: 1, clickCount: 1, pressure: 0)!
        var router = MenuBarClickRouter()
        var received = 0
        panel.received = { event in
            if router.action(for: event, dispatch: app.mouseDispatch, now: now, fromAppContent: false) == .toggleDetection {
                received += 1
            }
        }
        app.sendEvent(up)
        app.sendEvent(up)
        // A separate router simulates a cancelled release that was never consumed.
        var cancelled = MenuBarClickRouter()
        guard received == 1, !panel.isVisible, app.mouseDispatch == nil,
              cancelled.action(for: up, dispatch: app.mouseDispatch, now: now, fromAppContent: false) == .ignore
        else { return ["status button reused a cancelled release or lost its event dispatch"] }
        print("Panel received one eligible release and ignored the residual event")
        return []
    }

    @MainActor private final class ButtonTarget: NSObject {
        var router = MenuBarClickRouter()
        var received: [MenuBarClickRouter.Action] = []
        @objc func pressed(_ sender: NSStatusBarButton) { received.append(router.action(for: sender)) }
    }

    // Only on a hosted runner. Send a mouse pair to this process's status
    // window via AppKit's local queue, without moving the system pointer.
    static func checkMountedButton() async -> [String] {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
              ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
              NuncidWindowPlacement.probeScreen == nil else { return [] }
        // AppKit may enter a nested tracking loop during mouse-down.
        let watchdog = DispatchWorkItem {
            fputs("hosted status dispatch stalled\n", stderr)
            Darwin.exit(1)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
        defer { watchdog.cancel() }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        guard let button = item.button else { return ["missing hosted status button"] }
        let target = ButtonTarget()
        button.title = "N"
        button.target = target
        button.action = #selector(ButtonTarget.pressed(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        let ready = ContinuousClock.now + .seconds(2)
        repeat {
            try? await Task.sleep(nanoseconds: 20_000_000)
            button.window?.contentView?.layoutSubtreeIfNeeded()
            if let window = button.window, window.isVisible, !button.visibleRect.isEmpty { break }
        } while ContinuousClock.now < ready
        guard let window = button.window else { return ["missing hosted status window"] }
        let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let hit = window.contentView?.hitTest(center)
        if !window.isVisible { print("hosted status window hidden") }
        if button.visibleRect.isEmpty { print("hosted status button empty") }
        if hit == nil { print("hosted status center did not hit") }
        else if hit === button || hit?.isDescendant(of: button) == true { print("hosted hit status button") }
        else { print("hosted center hit another view") }
        var downs = 0, ups = 0
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]) { event in
            if event.window === window {
                if event.type == .leftMouseDown || event.type == .rightMouseDown { downs += 1 }
                else { ups += 1 }
            }
            return event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        for (index, kind) in ["left", "control", "right"].enumerated() {
            let time = ProcessInfo.processInfo.systemUptime
            func event(_ type: NSEvent.EventType, _ time: TimeInterval) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: center, modifierFlags: kind == "control" ? .control : [],
                                   timestamp: time, windowNumber: window.windowNumber, context: nil,
                                   eventNumber: index + 1, clickCount: 1, pressure: 1)!
            }
            NSApp.postEvent(event(kind == "right" ? .rightMouseUp : .leftMouseUp, time), atStart: true)
            NSApp.postEvent(event(kind == "right" ? .rightMouseDown : .leftMouseDown, time - 0.001), atStart: true)
            let deadline = ContinuousClock.now + .seconds(2)
            while target.received.count <= index && ContinuousClock.now < deadline {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            guard target.received.count == index + 1 else {
                if downs <= index { print("hosted status missed down") }
                if ups <= index { print("hosted status missed up") }
                if target.received.count > index + 1 { print("hosted status duplicate") }
                return ["hosted status dispatch count for \(kind)"]
            }
            guard target.received[index] == (index == 0 ? .toggleDetection : .openMenu) else {
                return ["hosted status route for \(kind)"]
            }
        }
        print("Hosted status button routed local left, Control and right releases")
        return []
    }

    static func runAndExit() -> Never {
        SelfTests.verifyMenuBarActivation()
        print("menu click routing probe passed: left=1 target-selection request, right=0 scans")
        Darwin.exit(0)
    }
}
#endif
