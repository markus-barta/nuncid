import AppKit
import CoreGraphics
import SwiftUI

@MainActor enum NuncidBrand {
    private static var resourceBundles: [Bundle] {
        var bundles = [Bundle.main]
        if let executable = Bundle.main.executableURL {
            let sibling = executable.deletingLastPathComponent().appendingPathComponent("Nuncid_Nuncid.bundle")
            if let bundle = Bundle(url: sibling) { bundles.append(bundle) }
        }
        return bundles
    }
    private static func image(named name: String) -> NSImage? {
        for bundle in resourceBundles {
            let url = bundle.url(forResource: name, withExtension: "png", subdirectory: "Brand")
                ?? bundle.url(forResource: name, withExtension: "png")
            if let url, let image = NSImage(contentsOf: url) { return image }
        }
        return nil
    }
    static func resourceURL(named name: String, extension ext: String) -> URL? {
        resourceBundles.lazy.compactMap { $0.url(forResource: name, withExtension: ext) }.first
    }
    static var appIcon: NSImage {
        image(named: "nuncid-app-icon-1024") ?? NSApp.applicationIconImage
    }
    static var menuBarIcon: NSImage {
        let targetSize = NSSize(width: 18, height: 18)
        let combined = NSImage(size: targetSize)
        for name in ["nuncid-menubar-18", "nuncid-menubar-36"] {
            guard let source = image(named: name) else { continue }
            for representation in source.representations {
                representation.size = targetSize
                combined.addRepresentation(representation)
            }
        }
        let result = combined.representations.isEmpty
            ? NSImage(systemSymbolName: "sparkle.magnifyingglass", accessibilityDescription: "Nuncid")!
            : combined
        result.isTemplate = true
        return result
    }
    static let releaseRecord: ReleaseBuildRecord? = {
        for bundle in resourceBundles {
            if let url = bundle.url(forResource: "Release", withExtension: "json"),
               let data = try? Data(contentsOf: url),
               let record = try? JSONDecoder().decode(ReleaseBuildRecord.self, from: data),
               record.identity != nil { return record }
        }
        return nil
    }()

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "NuncidCanonicalVersion") as? String
            ?? releaseRecord?.version
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "Development"
    }

    static var releaseSequence: Int? {
        Bundle.main.object(forInfoDictionaryKey: "NuncidReleaseSequence") as? Int ?? releaseRecord?.release_sequence
    }

    /// Explicit version-scheme metadata for this build. Packaged builds carry
    /// it in Info.plist; when it is absent the result is nil and the update
    /// check fails closed rather than guessing from the version string.
    static var versionScheme: VersionScheme? {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "NuncidVersionScheme") as? String {
            return VersionScheme.parse(raw)
        }
        return releaseRecord.flatMap { VersionScheme.parse($0.version_scheme) }
    }
}

@MainActor final class AppState: ObservableObject {
    @Published var activationPreferences: ActivationPreferences {
        didSet {
            activationPreferences.persist()
            if oldValue.mode != activationPreferences.mode {
                hoverScanningEnabled = false
                hoverMatchFound = false
                coordinator?.resetHoverActivation()
            }
        }
    }
    @Published var explorationPreferences = ExplorationPreferences.load() {
        didSet { explorationPreferences.persist() }
    }
    @Published var markerAppearancePreferences = MarkerAppearancePreferences.load() {
        didSet { markerAppearancePreferences.persist() }
    }
    @Published var presentationPreferences: PresentationPreferences { didSet { presentationPreferences.persist() } }
    @Published var popupInteractionPreferences: PopupInteractionPreferences {
        didSet { popupInteractionPreferences.persist() }
    }
    @Published var inspectHotKey: HotKey? { didSet { NuncidPreferences.save(inspectHotKey, key: "inspectHotKey"); configureHotKeys() } }
    @Published var pinHotKey: HotKey? { didSet { NuncidPreferences.save(pinHotKey, key: "pinHotKey"); configureHotKeys(); coordinator?.refreshPinShortcutLabel() } }
    @Published var hotKeyError: String?
    let updater = AppUpdater()
    let permissionFlow = ScreenRecordingPermissionFlow()
    var canDetect: Bool { permissionFlow.captureAllowed }
    @Published var screenRecordingGranted: Bool {
        didSet { permissionFlow.update(granted: screenRecordingGranted) }
    }
    @Published var activity = "Ready"
    @Published private(set) var hoverScanningEnabled = false
    @Published private(set) var hoverMatchFound = false

    private let hotKeyMonitor: GlobalHotKeyMonitor
    private var coordinator: HoverCoordinator!
    private var settingsWindowController: SettingsWindowController?
    private var aboutWindowController: AboutWindowController?
    private var versionHistoryWindowController: VersionHistoryWindowController?

    init() {
        ExplorationPreferences.migrateShortcutIfNeeded()
        let preferences = NuncidPreferences.load()
        var activation = ActivationPreferences.load()
        var presentation = PresentationPreferences.load()
        let popupInteraction = PopupInteractionPreferences.load()
#if DEBUG
        if CommandLine.arguments.contains("--settings-toggle-hover-probe") ||
            CommandLine.arguments.contains("--menu-hover-inactive-probe") ||
            CommandLine.arguments.contains("--menu-hover-active-probe") ||
            CommandLine.arguments.contains("--menu-match-probe") {
            activation.mode = .toggleHover
        }
        if CommandLine.arguments.contains("--settings-appearance-stress-probe") {
            presentation = PresentationPreferences(
                alternativePreviews: 5,
                textSize: .extraLarge,
                width: .wide,
                density: .detailed,
                surface: .solid
            )
        }
#endif
        activationPreferences = activation
        presentationPreferences = presentation
        popupInteractionPreferences = popupInteraction
        inspectHotKey = preferences.inspectHotKey
        pinHotKey = preferences.pinHotKey
        screenRecordingGranted = permissionFlow.granted
        hotKeyMonitor = GlobalHotKeyMonitor()
        coordinator = HoverCoordinator(appState: self)
        permissionFlow.onGrantedChange = { [weak self] granted in
            guard let self, self.screenRecordingGranted != granted else { return }
            self.screenRecordingGranted = granted
        }
        refreshScreenRecordingAccess()
        hotKeyMonitor.onCommand = { [weak self] command in
            guard let self else { return }
            switch command {
            case .inspect: self.performActivationCommand()
            case .pin: self.coordinator.performPinCommand()
            case .cancel: self.coordinator.escapeInspection()
            }
        }
        configureHotKeys()
        coordinator.start()
#if DEBUG
        if CommandLine.arguments.contains("--settings-toggle-hover-probe") ||
            CommandLine.arguments.contains("--menu-hover-active-probe") ||
            CommandLine.arguments.contains("--menu-match-probe") {
            performActivationCommand()
            if CommandLine.arguments.contains("--menu-match-probe") {
                setHoverMatchFound(true)
            }
        }
        if CommandLine.arguments.contains("--settings-probe") || CommandLine.arguments.contains("--settings-capture-probe") {
            DispatchQueue.main.async { [weak self] in self?.openSettings() }
        }
        if CommandLine.arguments.contains("--about-probe") || CommandLine.arguments.contains("--about-capture-probe") {
            DispatchQueue.main.async { [weak self] in self?.openAbout() }
        }
        if CommandLine.arguments.contains("--version-history-probe") ||
            CommandLine.arguments.contains("--version-history-capture-probe") {
            DispatchQueue.main.async { [weak self] in self?.openVersionHistory() }
        }
#endif
    }

    func clearCache() {
        coordinator.clearCache()
        LearnedContextStore.clear()
        activity = "Titles and learned context cleared"
    }
    func requestScreenRecording() {
        permissionFlow.openSystemSettings()
    }
    func refreshScreenRecordingAccess() {
        permissionFlow.recheckAccess()
        if screenRecordingGranted != permissionFlow.granted {
            screenRecordingGranted = permissionFlow.granted
        }
    }
    func openSettings() {
        if settingsWindowController == nil { settingsWindowController = SettingsWindowController(state: self) }
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        if NuncidWindowPlacement.probeScreen == nil { NSApp.activate(ignoringOtherApps: true) }
#if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--settings-capture-probe"),
           CommandLine.arguments.indices.contains(index + 1) {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.settingsWindowController?.captureProbe(to: url)
            }
        }
#endif
    }
    func openAbout() {
        if aboutWindowController == nil {
            aboutWindowController = AboutWindowController { [weak self] in self?.openVersionHistory() }
        }
        aboutWindowController?.showWindow(nil)
        aboutWindowController?.window?.makeKeyAndOrderFront(nil)
        if NuncidWindowPlacement.probeScreen == nil { NSApp.activate(ignoringOtherApps: true) }
#if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--about-capture-probe"),
           CommandLine.arguments.indices.contains(index + 1) {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.aboutWindowController?.captureProbe(to: url)
            }
        }
#endif
    }
    func openVersionHistory() {
        if versionHistoryWindowController == nil { versionHistoryWindowController = VersionHistoryWindowController() }
        versionHistoryWindowController?.showWindow(nil)
        versionHistoryWindowController?.window?.makeKeyAndOrderFront(nil)
        if NuncidWindowPlacement.probeScreen == nil { NSApp.activate(ignoringOtherApps: true) }
#if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--version-history-capture-probe"),
           CommandLine.arguments.indices.contains(index + 1) {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.versionHistoryWindowController?.captureProbe(to: url)
            }
        }
#endif
    }
    func resetActivation() {
        inspectHotKey = .inspect
        activationPreferences = .defaults
        explorationPreferences = ExplorationPreferences()
    }
    func resetPinHotKey() { pinHotKey = .pin }
    func resetAppearance() { presentationPreferences = .defaults }

#if DEBUG
    func explorationDebugSnapshot() -> [String: Any] { coordinator.explorationDebugSnapshot() }
    func performExplorationProbe(at point: CGPoint) { coordinator.performInspectCommand(at: point) }
    func debugPinFooterProbe(near: CGPoint) -> String { coordinator.debugPinFooterProbe(near: near) }
#endif

    func performActivationCommand() {
        coordinator.performInspectCommand()
    }

    /// Persistent toggle; OFF remains available when capture permission is lost.
    @discardableResult
    func performMenuBarScan() -> MenuBarScanOutcome {
        let enabled = coordinator.toggleMenuTargetSelection()
        return enabled ? (canDetect ? .armed : .permissionRequired) : .cancelled
    }

    func setExplorationState(active: Bool, found: Bool, activity: String) {
        hotKeyMonitor.configureCancellation(enabled: active)
        if hoverScanningEnabled != active { hoverScanningEnabled = active }
        if hoverMatchFound != (active && found) { hoverMatchFound = active && found }
        if self.activity != activity { self.activity = activity }
    }

    func setHoverMatchFound(_ found: Bool) {
        hoverMatchFound = hoverScanningEnabled && found
    }

    private func configureHotKeys() {
        guard coordinator != nil else { return }
        defer { hotKeyMonitor.configureCancellation(enabled: hoverScanningEnabled) }
        if NuncidPreferences.shortcutsConflict(inspect: inspectHotKey, pin: pinHotKey), let inspectHotKey {
            hotKeyMonitor.configure(inspect: inspectHotKey, pin: nil)
            hotKeyError = ["Detection and Pinned Card need different shortcuts.", hotKeyMonitor.errors[.inspect]]
                .compactMap { $0 }.joined(separator: " ")
            return
        }
        hotKeyMonitor.configure(inspect: inspectHotKey, pin: pinHotKey)
        hotKeyError = hotKeyMonitor.errors.values.first
    }
}

@MainActor enum NuncidWindowPlacement {
    static var probeScreen: NSScreen? {
#if DEBUG
        if let raw = ProcessInfo.processInfo.environment["NUNCID_PROBE_DISPLAY_ID"], let id = UInt32(raw) {
            return NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
        }
#endif
        return nil
    }

    static func center(_ window: NSWindow) {
        guard let screen = probeScreen else { window.center(); return }
        window.setFrameOrigin(CGPoint(x: screen.visibleFrame.midX - window.frame.width / 2, y: screen.visibleFrame.midY - window.frame.height / 2))
    }
}

@MainActor final class SettingsWindowController: NSWindowController {
    init(state: AppState) {
        #if DEBUG
        let captureHeight: CGFloat = CommandLine.arguments.contains("--settings-tall-capture-probe") ? 780 : 720
        #else
        let captureHeight: CGFloat = 720
        #endif
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: captureHeight), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Nuncid Settings"
#if DEBUG
        if CommandLine.arguments.contains("--settings-capture-probe") {
            window.appearance = NSAppearance(named: CommandLine.arguments.contains("--settings-dark-probe") ? .darkAqua : .aqua)
        }
#endif
        window.titlebarSeparatorStyle = .line
        window.minSize = NSSize(width: 760, height: 650)
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: SettingsView(state: state))
        hostingView.sizingOptions = []
        window.contentView = hostingView
        NuncidWindowPlacement.center(window)
        super.init(window: window)
    }
#if DEBUG
    func captureProbe(to url: URL) {
        guard let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url, options: .atomic)
    }
#endif
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor final class AboutWindowController: NSWindowController {
    init(onVersionHistory: @escaping () -> Void) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 440), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "About Nuncid"
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: AboutView(onVersionHistory: onVersionHistory))
        hostingView.sizingOptions = []
        window.contentView = hostingView
        NuncidWindowPlacement.center(window)
        super.init(window: window)
    }
#if DEBUG
    func captureProbe(to url: URL) {
        guard let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url, options: .atomic)
    }
#endif
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor final class VersionHistoryWindowController: NSWindowController {
    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 680), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Nuncid Version History"
        window.titlebarSeparatorStyle = .line
        window.minSize = NSSize(width: 720, height: 480)
        window.isReleasedWhenClosed = false
        let view = VersionHistoryView(currentVersion: NuncidBrand.version)
#if DEBUG
        let darkProbe = CommandLine.arguments.contains("--version-history-dark-probe")
        let captureProbe = CommandLine.arguments.contains("--version-history-capture-probe")
        let rootView = darkProbe ? AnyView(view.preferredColorScheme(.dark))
            : (captureProbe ? AnyView(view.preferredColorScheme(.light)) : AnyView(view))
        if captureProbe { window.appearance = NSAppearance(named: darkProbe ? .darkAqua : .aqua) }
#else
        let rootView = AnyView(view)
#endif
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        window.contentView = hostingView
        NuncidWindowPlacement.center(window)
        super.init(window: window)
    }
#if DEBUG
    func captureProbe(to url: URL) {
        guard let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url, options: .atomic)
    }
#endif
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: AppState?
    private var statusItemController: NuncidStatusItemController?

    // AppKit owns all windows. Keep normal keyboard commands without creating
    // a second, empty SwiftUI Settings scene that macOS can open or restore.
    private func installApplicationMenu() {
        let menu = NSMenu()
        let application = NSMenu(title: "Nuncid")
        for (title, action, key) in [
            ("About Nuncid", #selector(openAbout), ""),
            ("Settings…", #selector(openSettings), ",")
        ] {
            let item = application.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
        }
        application.addItem(.separator())
        application.addItem(withTitle: "Quit Nuncid", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"),
                                    ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
                                    ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for submenu in [application, edit, window] {
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.addItem(item)
        }
        NSApp.mainMenu = menu
    }

    @objc private func openSettings() { state?.openSettings() }
    @objc private func openAbout() { state?.openAbout() }
#if DEBUG
    private var probeOverlay: OverlayController?
    private var probeScanFeedback: [ScanFeedbackController] = []
    private var probeScanBackdrop: NSWindow?
    private var probeLookupWindow: NSWindow?
#endif
    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--self-test") { SelfTests.runAndExit() }
#if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--menu-update-icon-probe"), CommandLine.arguments.indices.contains(index + 1) {
            do { try MenuBarIconPresentation.capturePreview(to: URL(fileURLWithPath: CommandLine.arguments[index + 1])); Darwin.exit(0) }
            catch { fputs("Menu update icon capture failed\n", stderr); Darwin.exit(1) }
        }
        if UpdateIntegrationProbe.startIfRequested() { return }
        if CommandLine.arguments.contains("--menu-click-routing-probe") {
            MenuBarClickRoutingProbe.runAndExit()
        }
        if CommandLine.arguments.contains("--permission-status") { print(CGPreflightScreenCaptureAccess() ? "granted" : "missing"); Darwin.exit(0) }
        if let probeIndex = CommandLine.arguments.firstIndex(of: "--resolve-probe"), CommandLine.arguments.indices.contains(probeIndex + 1) {
            let raw = CommandLine.arguments[probeIndex + 1].uppercased()
            Task {
                print(await TrackerDiscovery.shared.refresh(force: true))
                let references = ScreenReferenceClassifier.classify(.init(lines: [raw]))
                let resolver = TicketResolver()
                for spec in references.flatMap(\.lookupSpecs) {
                    if let line = await resolver.resolve(spec) {
                        print("\(line.key) | \(line.source) | \(line.state) | \(line.title)"); Darwin.exit(0)
                    }
                }
                Darwin.exit(1)
            }
            return
        }
        if CommandLine.arguments.contains("--ocr-probe") {
            guard let plan = CapturePlan.around(NSEvent.mouseLocation) else { Darwin.exit(1) }
            Task { let recognized = await ScreenOCR().recognize(plan: plan); print(recognized.joined(separator: "\n")); Darwin.exit(recognized.isEmpty ? 1 : 0) }
            return
        }
#endif
        NSApp.setActivationPolicy(.accessory)
#if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--permission-capture-probe"),
           CommandLine.arguments.indices.contains(index + 2) {
            let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let appURL = URL(fileURLWithPath: CommandLine.arguments[index + 2])
            let flow = ScreenRecordingPermissionFlow(granted: false, appURL: appURL)
            let helper = CommandLine.arguments.contains("--permission-helper-probe")
            if !helper {
                let overlay = OverlayController(allowsCapture: true)
                overlay.configurePermissionGuide(flow)
                overlay.showExploration([], status: nil, near: NuncidWindowPlacement.probeScreen?.visibleFrame.origin ?? NSEvent.mouseLocation)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    overlay.captureProbe(to: output)
                    Darwin.exit(FileManager.default.fileExists(atPath: output.path) ? 0 : 1)
                }
                return
            }
            let window = PermissionHelperController(flow: flow).window!
            NuncidWindowPlacement.center(window)
            window.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let view = window.contentView else { Darwin.exit(1) }
                view.layoutSubtreeIfNeeded()
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { Darwin.exit(1) }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                guard let data = bitmap.representation(using: .png, properties: [:]) else { Darwin.exit(1) }
                do { try data.write(to: output); Darwin.exit(0) } catch { Darwin.exit(1) }
            }
            return
        }
        if CommandLine.arguments.contains("--inspection-state-self-test") {
            Task { @MainActor in
                var failures = await ExplorationSession.checkInspectionLifetimes() + HoverCoordinator.checkTimers()
                failures += await TicketResolver.checkCachePersistence()
                if failures.isEmpty { print("Nuncid inspection runtime lifetime checks passed") }
                else { print(failures.joined(separator: "\n")) }
                Darwin.exit(failures.isEmpty ? 0 : 1)
            }
            return
        }
#endif
        do {
            try AppIdentity.migratePreferencesIfNeeded()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Nuncid couldn’t migrate your settings"
            alert.informativeText = "Your previous settings are preserved. Free disk space or check your Library folder permissions, then reopen Nuncid."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        let state = AppState()
        self.state = state
        installApplicationMenu()
        let statusItemController = NuncidStatusItemController(state: state)
        self.statusItemController = statusItemController
#if DEBUG
        if CommandLine.arguments.contains("--pin-footer-probe") {
            guard let screen = NuncidWindowPlacement.probeScreen else {
                fputs("pin footer probe requires NUNCID_PROBE_DISPLAY_ID for the built-in display\n", stderr)
                Darwin.exit(2)
            }
            let point = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
            let expected = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            let report = state.debugPinFooterProbe(near: point)
            print(report)
            let landed = report.split(separator: " ").last.map(String.init)
            guard let expected, landed == "id=\(expected)" else {
                fputs("pin footer probe left the built-in display\n", stderr)
                Darwin.exit(3)
            }
            Darwin.exit(0)
        }
        if CommandLine.arguments.contains("--menu-update-header-probe") {
            print(statusItemController.debugMenuReport())
            Darwin.exit(0)
        }
        if CommandLine.arguments.contains("--settings-window-self-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                func settingsWindows() -> [NSWindow] { NSApp.windows.filter { $0.title.contains("Settings") } }
                guard settingsWindows().isEmpty else {
                    fputs("self-test failed: settings window opened at startup\n", stderr); Darwin.exit(1)
                }
                guard let menu = NSApp.mainMenu?.items.first?.submenu,
                      let settingsIndex = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) else {
                    fputs("self-test failed: Settings command missing\n", stderr); Darwin.exit(1)
                }
                menu.performActionForItem(at: settingsIndex)
                guard settingsWindows().count == 1, let window = settingsWindows().first,
                      window.title == "Nuncid Settings", window.isVisible,
                      window.contentView is NSHostingView<SettingsView> else {
                    fputs("self-test failed: settings must contain the real settings view\n", stderr); Darwin.exit(1)
                }
                window.close()
                menu.performActionForItem(at: settingsIndex)
                guard settingsWindows().count == 1, settingsWindows().first === window, window.isVisible else {
                    fputs("self-test failed: reopening settings must reuse its populated window\n", stderr); Darwin.exit(1)
                }
                window.close()
                print("Nuncid settings startup and reopen checks passed")
                Darwin.exit(0)
            }
            return
        }
        if let index = CommandLine.arguments.firstIndex(where: { ["--exploration-live-probe", "--menu-detection-live-probe"].contains($0) }), CommandLine.arguments.indices.contains(index + 1) {
            let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            if CommandLine.arguments[index] == "--menu-detection-live-probe" { state.performMenuBarScan() }
            else if CommandLine.arguments.indices.contains(index + 3),
               let x = Double(CommandLine.arguments[index + 2]), let y = Double(CommandLine.arguments[index + 3]) {
                state.performExplorationProbe(at: CGPoint(x: x, y: y))
            } else { state.performActivationCommand() }
            _ = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak state] _ in
                Task { @MainActor in
                    guard let state, let data = try? JSONSerialization.data(withJSONObject: state.explorationDebugSnapshot(), options: [.sortedKeys]) else { return }
                    try? data.write(to: output, options: .atomic)
                }
            }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--menu-scan-feedback-capture-probe"),
           CommandLine.arguments.indices.contains(index + 1) {
            statusItemController.captureScanFeedbackProbe(
                to: URL(fileURLWithPath: CommandLine.arguments[index + 1])
            )
        }
        if CommandLine.arguments.contains("--scan-feedback-probe") {
            Task { @MainActor [weak self] in self?.showScanFeedbackProbe() }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--lookup-highlight-capture-probe"),
           CommandLine.arguments.indices.contains(index + 1) {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            Task { @MainActor [weak self] in self?.captureLookupHighlightProbe(to: url) }
        }
        if CommandLine.arguments.contains("--overlay-probe") || CommandLine.arguments.contains("--overlay-stress-probe") {
            let overlay = OverlayController(allowsCapture: true)
            let stress = CommandLine.arguments.contains("--overlay-stress-probe")
            let single = CommandLine.arguments.contains("--overlay-single-probe")
            let minimumStress = CommandLine.arguments.contains("--overlay-minimum-stress-probe")
            let keyFlight = CommandLine.arguments.contains("--overlay-key-flight-probe")
            let lines: [TicketLine] = CommandLine.arguments.contains("--overlay-run-probe") ? [
                TicketLine(key: "Run 34000001234", state: "success", title: "Context-aware reference discovery", source: "gh",
                    metadata: "markus-barta/nuncid · workflow run · main · abcdef1",
                    detail: "CI · push · Duration 2m 26s",
                    destination: "https://github.com/markus-barta/nuncid/actions/runs/34000001234",
                    identity: "run:markus-barta/nuncid:34000001234")
            ] : keyFlight ? [
                TicketLine(key: "HAUSV-16", state: "in-progress", title: "Current result holds its exact card position", source: "ppm", detail: "Only the key label travels when the wheel advances."),
                TicketLine(key: "HAUSV-38", state: "done", title: "Next result arrives cleanly in the fixed card header without wrapping until its motion has finished", source: "ppm", detail: "Matched identity gives the movement one continuous path."),
                TicketLine(key: "HAUSV-52", state: "backlog", title: "Following result remains ready below", source: "ppm"),
                TicketLine(key: "HAUSV-11", state: "done", title: "Previous result stays oriented above", source: "ppm")
            ] : minimumStress ? [
                TicketLine(key: "NUNCID-34", state: "in-progress", title: "Make a very small custom card adapt safely to unusually long real-world ticket content", source: "ppm", metadata: "ticket · high priority · release 0.5", detail: "This deliberately long detail verifies that extra-large detailed content remains inside the rounded popup surface even at the minimum remembered dimensions."),
                TicketLine(key: "NUNCID-36", state: "done", title: "Navigate spatially", source: "ppm"),
                TicketLine(key: "NUNCID-35", state: "done", title: "Open the source", source: "ppm")
            ] : single ? [
                TicketLine(key: "NUNCID-36", state: "in-progress", title: "Navigate results spatially", source: "ppm")
            ] : stress ? [
                TicketLine(key: "NUNCID-36", state: "in-progress", title: "Navigate results spatially from anywhere while the current ticket remains fixed and readable", source: "ppm", metadata: "ticket · high priority · release 0.5", detail: "Hold your chosen modifier and scroll from any app, or simply scroll inside the popup. Previous and next destinations move around a stable primary card so every step stays understandable."),
                TicketLine(key: "NUNCID-35", state: "done", title: "Open the source and read every neighboring ID", source: "ppm"),
                TicketLine(key: "#184", state: "review", title: "Keep GitHub pull requests visible", source: "gh"),
                TicketLine(key: "NUNCID-34", state: "done", title: "Remember a custom card size", source: "ppm"),
                TicketLine(key: "NUNCID-33", state: "done", title: "Pin directly without racing the popup", source: "ppm"),
                TicketLine(key: "NUNCID-37", state: "done", title: "Use F19 and other function keys as shortcuts", source: "ppm")
            ] : [
                TicketLine(key: "NUNCID-36", state: "in-progress", title: "Navigate results spatially from anywhere", source: "ppm", metadata: "ticket · high priority", detail: "The current ticket stays fixed while previous and next destinations move around it."),
                TicketLine(key: "NUNCID-35", state: "done", title: "Open the ticket source directly", source: "ppm", metadata: "ticket · medium priority", detail: "The source label is now a clear, quiet link."),
                TicketLine(key: "NUNCID-33", state: "done", title: "Pin without racing the popup", source: "ppm", metadata: "ticket · high priority", detail: "Move into the card and pin it directly.")
            ]
            let point = NuncidWindowPlacement.probeScreen.map { CGPoint(x: $0.visibleFrame.midX, y: $0.visibleFrame.midY) } ?? NSEvent.mouseLocation
            overlay.setDetectionEnabled(true)
            overlay.show(lines, near: point, shortcutLabel: "⌥⇧Space")
            if !CommandLine.arguments.contains("--overlay-temporary-probe") {
                overlay.pin(shortcutLabel: "⌥⇧Space")
            }
            if CommandLine.arguments.contains("--overlay-header-context-probe") {
                overlay.setInput("HAUSVERW", projectPreview: "HAUSVERW")
            }
            probeOverlay = overlay
            if keyFlight {
                if CommandLine.arguments.contains("--overlay-key-flight-new-results-probe") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { overlay.advanceCaptureProbe() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { overlay.advanceCaptureProbe() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { overlay.advanceCaptureProbe() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
                        overlay.replacePinnedResults(lines, selecting: "HAUSV-16")
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { overlay.advanceCaptureProbe() }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { overlay.advanceCaptureProbe() }
                }
                if CommandLine.arguments.contains("--overlay-key-flight-reverse-probe") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { overlay.retreatCaptureProbe() }
                }
            }
            if let index = CommandLine.arguments.firstIndex(of: "--overlay-capture-probe"),
               CommandLine.arguments.indices.contains(index + 1) {
                let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
                let newResultsFlight = CommandLine.arguments.contains("--overlay-key-flight-new-results-probe")
                let settledFlight = CommandLine.arguments.contains("--overlay-key-flight-settled-probe")
                let delay = keyFlight
                    ? (newResultsFlight ? (settledFlight ? 1.35 : 0.94) : (settledFlight ? 0.82 : (CommandLine.arguments.contains("--overlay-key-flight-reverse-probe") ? 0.43 : 0.31)))
                    : 0.4
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { overlay.captureProbe(to: url) }
            }
        }
#endif
    }

#if DEBUG
    @MainActor
    private func captureLookupHighlightProbe(to url: URL) {
        let size = ExplorationReleaseProbe.canvasSize
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.sharingType = .readOnly
        let hostingView = NSHostingView(rootView: ExplorationReleaseProbe())
        hostingView.frame = CGRect(origin: .zero, size: size)
        window.contentView = hostingView
        NuncidWindowPlacement.center(window)
        window.orderFrontRegardless()
        probeLookupWindow = window
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let view = self?.probeLookupWindow?.contentView else { return }
            view.layoutSubtreeIfNeeded()
            guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: representation)
            guard let data = representation.representation(using: .png, properties: [:]) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    @MainActor
    private func showScanFeedbackProbe() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = CGSize(width: min(1120, screen.visibleFrame.width - 40), height: 280)
        let frame = CGRect(
            x: screen.visibleFrame.midX - size.width / 2,
            y: screen.visibleFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        let backdrop = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        backdrop.level = .floating
        backdrop.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        backdrop.isOpaque = true
        backdrop.backgroundColor = .windowBackgroundColor
        backdrop.hasShadow = true
        backdrop.sharingType = .readOnly
        backdrop.contentView = NSHostingView(rootView: ScanFeedbackProbeBackdrop())
        backdrop.orderFrontRegardless()
        probeScanBackdrop = backdrop

        // The debug anchors deliberately sit on the visible ticket glyphs so the
        // probe exercises the same spatial relationship as live OCR feedback.
        let centerY = frame.minY + 74
        let invoked = ScanFeedbackController(allowsCapture: true)
        invoked.showDebugInvoked(at: CGPoint(x: frame.minX + frame.width / 8, y: centerY))

        let recognized = ScanFeedbackController(allowsCapture: true)
        let recognizedPrimary = ScanFeedbackAnchor(
            literal: "NUNCID-29",
            bounds: CGRect(x: frame.minX + frame.width * 3 / 8 - 92, y: centerY - 10, width: 94, height: 22)
        )
        let recognizedAlternate = ScanFeedbackAnchor(
            literal: "#184",
            bounds: CGRect(x: frame.minX + frame.width * 3 / 8 + 22, y: centerY - 10, width: 52, height: 22)
        )
        recognized.showDebugRecognized(
            anchors: [recognizedPrimary, recognizedAlternate],
            selected: recognizedPrimary
        )

        let resolved = ScanFeedbackController(allowsCapture: true)
        resolved.showDebugResolved(anchor: ScanFeedbackAnchor(
            literal: "NUNCID-29",
            bounds: CGRect(x: frame.minX + frame.width * 5 / 8 - 42, y: centerY - 10, width: 84, height: 22)
        ))

        let lookup = ScanFeedbackController(allowsCapture: true)
        let lookupPrimary = ScanFeedbackAnchor(
            literal: "NUNCID-52",
            bounds: CGRect(x: frame.minX + frame.width * 7 / 8 - 96, y: centerY - 10, width: 94, height: 22)
        )
        let lookupAlternate = ScanFeedbackAnchor(
            literal: "HAUSV-38",
            bounds: CGRect(x: frame.minX + frame.width * 7 / 8 + 18, y: centerY - 10, width: 88, height: 22)
        )
        lookup.highlight(
            anchors: [lookupPrimary, lookupAlternate],
            selected: lookupPrimary,
            showAll: true,
            animateFound: true
        )
        probeScanFeedback = [invoked, recognized, resolved, lookup]
    }
#endif
}

#if DEBUG
private struct ScanFeedbackProbeBackdrop: View {
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                phase("1", "INVOKED", "Immediate acknowledgement", ticket: "PAI-843")
                Divider().padding(.vertical, 22)
                phase("2", "RECOGNIZED", "Candidate anchors", ticket: "NUNCID-29     #184")
                Divider().padding(.vertical, 22)
                phase("3", "FOUND", "Confirmed ticket", ticket: "NUNCID-29")
                Divider().padding(.vertical, 22)
                phase("4", "PERSISTENT", "Follows the card", ticket: "NUNCID-52     HAUSV-38")
            }
            Text("DEBUG VISUAL PROBE · release scan feedback remains capture-excluded")
                .font(.caption2.monospaced().weight(.medium))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 14)
        }
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.18)))
        .padding(8)
    }

    private func phase(_ number: String, _ title: String, _ subtitle: String, ticket: String) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 7) {
                Text(number)
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .frame(width: 20, height: 20)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                Text(title).font(.caption.weight(.bold)).tracking(0.6)
            }
            Text(subtitle).font(.caption2).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(ticket)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
                .padding(.bottom, 29)
        }
        .frame(maxWidth: .infinity)
        .frame(maxHeight: .infinity)
        .padding(.top, 20)
    }
}
#endif

private final class ShortcutRecorderButton: NSButton {
    var hotKey: HotKey?
    var forbiddenHotKey: HotKey?
    var onChange: ((HotKey?) -> Void)?
    var onFeedback: ((PreferenceFeedback?) -> Void)?
    private var recording = false
    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign, recording { cancelRecording() }
        return didResign
    }

    override func mouseDown(with event: NSEvent) {
        recording = true
        title = "Press shortcut…"
        bezelColor = .controlAccentColor
        contentTintColor = .white
        window?.makeFirstResponder(self)
    }
    override func keyDown(with event: NSEvent) {
        guard recording else { return super.keyDown(with: event) }
        let candidate = HotKey(keyCode: UInt32(event.keyCode), modifiers: Self.modifiers(from: event.modifierFlags), keyLabel: Self.label(for: event))
        switch ShortcutCapturePolicy.decision(for: candidate, forbiddenHotKey: forbiddenHotKey) {
        case .cancel:
            cancelRecording()
            window?.makeFirstResponder(nil)
        case .clear:
            finish(nil, feedback: .success("Shortcut cleared."))
        case .rejectUnsafe:
            onFeedback?(.problem("Use ⌘, ⌥, or ⌃ with regular keys. Function keys may be used alone.")); NSSound.beep(); return
        case .rejectDuplicate:
            onFeedback?(.problem("Detection and Pinned Card need different shortcuts.")); NSSound.beep(); return
        case .accept(let hotKey):
            finish(hotKey, feedback: .success("Shortcut updated."))
        }
    }
    private func finish(_ value: HotKey?, feedback: PreferenceFeedback) {
        recording = false
        hotKey = value
        title = value?.label ?? "Not set"
        bezelColor = nil
        contentTintColor = nil
        onFeedback?(feedback)
        onChange?(value)
        window?.makeFirstResponder(nil)
    }
    private func cancelRecording() {
        recording = false
        title = hotKey?.label ?? "Not set"
        bezelColor = nil
        contentTintColor = nil
        onFeedback?(nil)
    }
    private static func modifiers(from flags: NSEvent.ModifierFlags) -> HotKeyModifiers {
        var result: HotKeyModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        return result
    }
    private static func label(for event: NSEvent) -> String {
        if let functionKey = HotKey.functionKeyLabel(for: UInt32(event.keyCode)) { return functionKey }
        let names: [UInt16: String] = [36: "Return", 48: "Tab", 49: "Space", 51: "Delete", 53: "Esc", 76: "Enter", 115: "Home", 116: "Page Up", 117: "Forward Delete", 119: "End", 121: "Page Down", 123: "←", 124: "→", 125: "↓", 126: "↑"]
        if let name = names[event.keyCode] { return name }
        return event.charactersIgnoringModifiers?.uppercased() ?? "Key \(event.keyCode)"
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    @Binding var hotKey: HotKey?
    let forbiddenHotKey: HotKey?
    @Binding var feedback: PreferenceFeedback?
    func makeNSView(context: Context) -> ShortcutRecorderButton {
        let button = ShortcutRecorderButton(title: hotKey?.label ?? "Not set", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        button.setButtonType(.momentaryPushIn)
        button.onChange = { hotKey = $0 }; button.onFeedback = { feedback = $0 }
        return button
    }
    func updateNSView(_ button: ShortcutRecorderButton, context: Context) {
        button.hotKey = hotKey
        button.forbiddenHotKey = forbiddenHotKey
        if button.window?.firstResponder !== button {
            button.title = hotKey?.label ?? "Not set"
        }
    }
}

private enum SettingsPane: String, CaseIterable, Identifiable {
    case scanning, markers, pinned, appearance, trackers, updates, privacy, developer

    var id: String { rawValue }
    var title: String {
        switch self {
        case .scanning: return "Detection"
        case .markers: return "Detection Frames"
        case .pinned: return "Pinned Card"
        case .appearance: return "Appearance"
        case .trackers: return "Trackers"
        case .updates: return "Updates"
        case .privacy: return "Privacy"
        case .developer: return "Developer"
        }
    }
    var icon: String {
        switch self {
        case .scanning: return "viewfinder"
        case .markers: return "rectangle.dashed"
        case .pinned: return "pin"
        case .appearance: return "paintbrush"
        case .trackers: return "server.rack"
        case .updates: return "arrow.down.circle"
        case .privacy: return "hand.raised"
        case .developer: return "wrench.and.screwdriver"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var permissionFlow: ScreenRecordingPermissionFlow
    @State private var selection: SettingsPane = .scanning
    @State private var confirmDetectionReset = false
    private static let defaultShortcutConflict = PreferenceFeedback.problem(
        "Pinned Card uses \(HotKey.inspect.label). Change its shortcut before restoring detection defaults."
    )
    @FocusState private var historyFocused: Bool
    @State private var recorderFeedback: PreferenceFeedback?
    @State private var cacheCleared = false
    @State private var appearanceBeforeReset: PresentationPreferences?
    @State private var trackerConnections = TrackerDirectory.shared.connections
    @State private var trackerName = ""
    @State private var trackerURL = ""
    @State private var trackerEndpointDrafts: [String: String] = [:]
    @State private var trackerStatus = ""
    @State private var discoveringProjects = false


    init(state: AppState) {
        self.state = state
        self.permissionFlow = state.permissionFlow
#if DEBUG
        if CommandLine.arguments.contains("--settings-capture-probe"),
           CommandLine.arguments.contains("--settings-conflict-probe") {
            _recorderFeedback = State(initialValue: Self.defaultShortcutConflict)
        }
        if CommandLine.arguments.contains("--settings-appearance-probe") { _selection = State(initialValue: .appearance) }
        else if CommandLine.arguments.contains("--settings-pinned-probe") { _selection = State(initialValue: .pinned) }
        else if CommandLine.arguments.contains("--settings-markers-probe") { _selection = State(initialValue: .markers) }
        else if CommandLine.arguments.contains("--settings-updates-probe") { _selection = State(initialValue: .updates) }
        else if CommandLine.arguments.contains("--settings-trackers-probe") { _selection = State(initialValue: .trackers) }
#endif
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 760, idealWidth: 840, minHeight: 650, idealHeight: 720)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(nsImage: NuncidBrand.appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Nuncid").font(.headline.weight(.bold))
                    Text("Settings").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 22)

            VStack(spacing: 4) {
                ForEach(SettingsPane.allCases) { pane in
                    Button {
                        if selection != pane { recorderFeedback = nil }
                        selection = pane
                    } label: {
                        Label(pane.title, systemImage: pane.icon)
                            .font(.body.weight(selection == pane ? .semibold : .regular))
                            .symbolRenderingMode(.hierarchical)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(selection == pane ? Color.white : Color.primary)
                    .background(selection == pane ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityAddTraits(selection == pane ? .isSelected : [])
                }
            }
            .padding(.horizontal, 10)

            Spacer()
            let installed = state.updater.installedRelease
            Button { state.openVersionHistory() } label: {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Version")
                        VersionText(version: installed.version, scheme: installed.scheme,
                                    size: 12, navigationLabel: true, navigationFocused: historyFocused)
                    }
                } icon: { Image(systemName: "clock.arrow.circlepath") }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .focused($historyFocused)
            .help("Open version history · " + VersionDisplay.label(installed.version, scheme: installed.scheme))
            .contextMenu { Button("Copy Version") { VersionDisplay.copy(installed.version) } }
            .accessibilityAction(named: "Copy Version") { VersionDisplay.copy(installed.version) }
            .padding(18)
        }
        .frame(width: 180)
        .background(SidebarMaterial())
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .scanning: scanningPage
        case .markers: markersPage
        case .pinned: pinnedPage
        case .appearance: appearancePage
        case .trackers: trackersPage
        case .updates: UpdateSettingsPage(updater: state.updater)
        case .privacy: privacyPage
        case .developer: DeveloperSettingsPage(updater: state.updater) { selection = .updates }
        }
    }

    private var trackersPage: some View {
        SettingsPage(title: "Trackers", subtitle: "Discover projects automatically from your Paimos instances.") {
            SettingsCard {
                SettingsCardHeader(icon: "key", title: "Local paimos authentication · preferred", subtitle: "Nuncid uses your existing named paimos profiles and their Keychain credentials. No credentials are copied into Nuncid.")
                Text("Authenticate an additional instance with paimos auth login, then add its profile name here. Nuncid only reads projects and issues.").font(.callout)
                Text("Projects refresh at launch and when detection starts. A new screen key refreshes the catalog before lookup; only its discovered instances receive the key. Ordinary numbers need local project context.").font(.caption).foregroundStyle(.secondary)
            }
            SettingsCard {
                ForEach(trackerConnections) { connection in
                    trackerConnectionRow(connection)
                    Divider()
                }
                TextField("Local paimos profile name", text: $trackerName)
                TextField("Browser base URL (optional, https://…)", text: $trackerURL)
                Text("The primary endpoint opens tickets. All endpoints recognize links on screen; the local paimos profile chooses the API server.").font(.caption).foregroundStyle(.secondary)
                Button("Add Instance") {
                    let endpoints = trackerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [trackerURL]
                    guard let connection = TrackerConnection.validated(name: trackerName, endpoints: endpoints) else {
                        trackerStatus = "Enter a valid profile name and an HTTPS URL without credentials, query or fragment."; return
                    }
                    guard !trackerConnections.contains(where: { $0.id == connection.id }) else {
                        trackerStatus = "This instance is already configured. Change its endpoints above."; return
                    }
                    trackerConnections.append(connection)
                    trackerName = ""; trackerURL = ""
                    saveTrackers()
                }.disabled(discoveringProjects)
            }
            SettingsCard {
                Button(discoveringProjects ? "Discovering…" : "Refresh Projects") { refreshProjects() }
                    .disabled(discoveringProjects)
                Text(trackerStatus.isEmpty ? "\(TrackerDirectory.shared.projects.count) cached projects. New projects need no app update." : trackerStatus)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func trackerConnectionRow(_ connection: TrackerConnection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(connection.id).fontWeight(.semibold)
                Spacer()
                Button("Remove Instance") {
                    trackerConnections.removeAll { $0.id == connection.id }
                    trackerEndpointDrafts.removeValue(forKey: connection.id)
                    saveTrackers()
                }
            }
            if connection.endpoints.isEmpty {
                Text("Browser link not configured").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(connection.endpoints.enumerated()), id: \.offset) { index, endpoint in
                HStack {
                    Text(endpoint).font(.caption).textSelection(.enabled)
                    Spacer()
                    if index == 0 {
                        Text("Primary").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Make Primary") { updateTracker(connection.makingPrimary(at: index)) }
                    }
                    Button("Remove Endpoint") { updateTracker(connection.removingEndpoint(at: index)) }
                        .accessibilityLabel("Remove endpoint \(endpoint)")
                }
            }
            HStack {
                TextField("New HTTPS browser endpoint", text: Binding(
                    get: { trackerEndpointDrafts[connection.id] ?? "" },
                    set: { trackerEndpointDrafts[connection.id] = $0 }
                ))
                Button("Add Endpoint") {
                    guard let updated = connection.addingEndpoint(trackerEndpointDrafts[connection.id] ?? "") else {
                        trackerStatus = "Enter a new HTTPS URL without credentials, query or fragment."; return
                    }
                    trackerEndpointDrafts.removeValue(forKey: connection.id)
                    updateTracker(updated)
                }
            }
        }.disabled(discoveringProjects)
    }

    private func updateTracker(_ connection: TrackerConnection) {
        guard let index = trackerConnections.firstIndex(where: { $0.id == connection.id }) else { return }
        trackerConnections[index] = connection
        saveTrackers()
    }

    private func saveTrackers() {
        TrackerDirectory.shared.replace(connections: trackerConnections, projects: TrackerDirectory.shared.projects.filter { project in trackerConnections.contains { $0.tracker == project.tracker } })
        state.clearCache()
        refreshProjects()
    }

    private func refreshProjects() {
        discoveringProjects = true
        Task {
            trackerStatus = await TrackerDiscovery.shared.refresh(force: true)
            discoveringProjects = false
        }
    }

    private var detectionStatus: String {
        guard state.hoverScanningEnabled else { return "Off" }
        return permissionFlow.captureAllowed ? "On" : "Paused"
    }

    private var detectionHint: String {
        if state.hoverScanningEnabled && permissionFlow.needsGuidance {
            return "\(permissionFlow.blockedStatus). See Privacy for help."
        }
        if state.inspectHotKey == nil || state.hotKeyError != nil {
            return "Click the menu bar icon to start or stop detection."
        }
        return "Click the menu bar icon or use your shortcut to start or stop detection."
    }

    private var scanningPage: some View {
        SettingsPage(title: "Detection", subtitle: detectionHint, status: detectionStatus) {
            SettingsCard(padding: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    shortcutRow(icon: "cursorarrow.rays", title: "Activation shortcut",
                                subtitle: "Pinned cards stay open when detection stops.",
                                hotKey: $state.inspectHotKey, forbidden: state.pinHotKey)
                    settingsFeedback
                        .fixedSize(horizontal: false, vertical: true)
                        .padding([.horizontal, .bottom], 16)
                }
            }

            SettingsCard {
                settingsRow("Hover delay", detail: "How long to point at an ID before its card opens.") {
                    Stepper(value: $state.explorationPreferences.hoverMilliseconds, in: 0...500, step: 25) {
                        Text("\(state.explorationPreferences.hoverMilliseconds) ms").monospacedDigit()
                    }
                    .accessibilityLabel("Hover delay")
                    .accessibilityValue("\(state.explorationPreferences.hoverMilliseconds) milliseconds")
                }
                Divider()
                settingsRow("Parallel lookups", detail: "How many requests can run at once across your trackers.") {
                    Stepper(value: $state.explorationPreferences.parallelLookups, in: 1...5) {
                        Text("\(state.explorationPreferences.parallelLookups)").monospacedDigit()
                    }
                    .accessibilityLabel("Parallel lookups")
                    .accessibilityValue("\(state.explorationPreferences.parallelLookups)")
                }
                Divider()
                settingsRow("Refresh when the source window changes",
                            detail: "Rescan when you switch windows or the title changes. Leave this off for busy terminals. Scrolling still refreshes markers.") {
                    Toggle("Refresh when the source window changes", isOn: $state.explorationPreferences.refreshOnSourceWindowChanges)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("After turning detection on, move from the menu bar onto the window to scan.", systemImage: "cursorarrow.motionlines")
                Label("Scroll through results. Hold Option while scrolling to retry missed IDs.", systemImage: "computermouse")
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            HStack {
                Text("Changes apply immediately.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Restore Detection Defaults…") {
                    if NuncidPreferences.shortcutsConflict(inspect: .inspect, pin: state.pinHotKey) {
                        recorderFeedback = Self.defaultShortcutConflict
                    } else {
                        confirmDetectionReset = true
                    }
                }
                .disabled(state.inspectHotKey == .inspect && state.activationPreferences == .defaults
                          && state.explorationPreferences == ExplorationPreferences())
                .alert("Restore detection defaults?", isPresented: $confirmDetectionReset) {
                    Button("Cancel", role: .cancel) {}
                    Button("Restore Defaults") {
                        state.resetActivation()
                        recorderFeedback = .success("Detection defaults restored.")
                    }
                } message: {
                    Text("The shortcut will return to \(HotKey.inspect.label). Activation, hover delay, parallel lookups and window refresh will return to their defaults.")
                }
            }
        }
    }

    private var markersPage: some View {
        SettingsPage(title: "Detection Frames", subtitle: "Three quiet states. Colors, opacity, and diagonal strike-through are independent.") {
            SettingsCard {
                MarkerAppearanceEditor(preferences: $state.markerAppearancePreferences)
            }
            Text("Changes apply immediately to visible markers without rescanning. The preview uses local sample text; it never contacts a tracker.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var pinnedPage: some View {
        SettingsPage(title: "Pinned Card", subtitle: "Keep a result on screen and navigate without leaving your work.") {
            SettingsCard(padding: 0) {
                shortcutRow(icon: "pin.fill", title: "Pin inspection", subtitle: "Open, focus, or unpin the inspection window.", hotKey: $state.pinHotKey, forbidden: state.inspectHotKey)
            }
            settingsFeedback
            SettingsCard {
                SettingsCardHeader(icon: "computermouse", title: "Navigate in place", subtitle: "The pinned card stays focused while you browse or jump directly.")
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 12) {
                    interactionHint("Scroll", "Browse matches and pending IDs")
                    interactionHint("⌥ Scroll", "Include misses and retry")
                    interactionHint("⇧ Scroll", "Try another project")
                    interactionHint("0–9", "Enter a ticket number")
                    interactionHint("A–Z", "Fuzzy-match a project")
                    interactionHint("Return", "Resolve your entry")
                    interactionHint("Esc", "Clear input, otherwise detection off")
                }
                Divider()
                settingsRow("Scroll from anywhere", detail: "Hold this modifier to browse results. Magnified overflow scrolls natively; the header and arrow buttons always navigate results.") {
                    Picker("Global scroll modifier", selection: $state.popupInteractionPreferences.scrollModifier) {
                        ForEach(PopupScrollModifier.allCases) { modifier in
                            Text("\(modifier.symbol) \(modifier.title)").tag(modifier)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu).frame(width: 150)
                }
                Text("During exploration all visible IDs stay marked, with the selected source emphasized. Source scrolling refreshes their positions without discarding the card.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("Drag the top handle or any edge. Zoom controls appear while the pointer is inside, and the card fits the window without a scrollbar.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Restore Shortcut Default") {
                    guard !HotKey.pin.conflicts(with: state.inspectHotKey) else {
                        recorderFeedback = .problem("Detection uses \(HotKey.pin.label). Change its shortcut before restoring the Pinned Card shortcut.")
                        return
                    }
                    state.resetPinHotKey()
                    recorderFeedback = .success("Pinned Card shortcut restored.")
                }
            }
        }
    }

    private var appearancePage: some View {
        SettingsPage(title: "Card Appearance", subtitle: "These settings define the 100% baseline. The inspection header independently remembers 30–300% zoom.") {
            AppearanceCardPreview(preferences: state.presentationPreferences)
                .frame(maxWidth: .infinity)

            SettingsCard {
                settingsRow("Visible neighbors", detail: "Shows prior and next wheel destinations around the fixed primary card.") {
                    HStack(spacing: 8) {
                        Text("\(state.presentationPreferences.alternativePreviews)").font(.body.monospacedDigit()).frame(width: 20)
                        Stepper("Visible neighbors", value: $state.presentationPreferences.alternativePreviews, in: 0...6).labelsHidden()
                    }
                }
                Divider()
                presetPicker("Text size", selection: $state.presentationPreferences.textSize, values: CardTextSize.allCases)
                Divider()
                VStack(alignment: .leading, spacing: 7) {
                    presetPicker("Card size", selection: $state.presentationPreferences.width, values: CardWidth.allCases)
                    if state.presentationPreferences.width == .custom {
                        Text("Custom · \(Int(state.presentationPreferences.customWidth.rounded())) × \(Int(state.presentationPreferences.customHeight.rounded())) pt")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text("Resize any popup from an edge or corner to create a remembered Custom size.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                presetPicker("Content", selection: $state.presentationPreferences.density, values: CardDensity.allCases)
                Divider()
                presetPicker("Surface", selection: $state.presentationPreferences.surface, values: CardSurface.allCases)
            }
            HStack {
                if let previous = appearanceBeforeReset {
                    Label("Appearance defaults restored.", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                    Button("Undo") { state.presentationPreferences = previous; appearanceBeforeReset = nil }
                } else {
                    Text("The preview uses sample data and never contacts a tracker.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Restore Appearance Defaults") {
                    appearanceBeforeReset = state.presentationPreferences
                    state.resetAppearance()
                }
                .disabled(state.presentationPreferences == .defaults)
            }
        }
        .onChange(of: state.presentationPreferences) { value in
            if !AppearanceResetPolicy.shouldKeepUndo(previous: appearanceBeforeReset, current: value) {
                appearanceBeforeReset = nil
            }
        }
    }

    private var privacyPage: some View {
        SettingsPage(title: "Privacy", subtitle: "Screen understanding stays on your Mac.") {
            SettingsCard {
                PermissionPrivacyStatus(flow: state.permissionFlow)
            }

            SettingsCard {
                SettingsCardHeader(icon: "lock.laptopcomputer", title: "On-device by design", subtitle: "Nuncid uses Apple Vision locally. Screen pixels never leave your Mac.")
                VStack(spacing: 10) {
                    privacyRow("viewfinder", "Small crop only", "Captures only the area needed to find a ticket ID.")
                    privacyRow("text.viewfinder", "Local OCR", "Recognition runs entirely through Apple Vision.")
                    privacyRow("app.badge", "Foreground app context", "Reads the active app’s bundle identifier and visible window title locally to disambiguate matches.")
                    privacyRow("externaldrive.badge.xmark", "No pixel storage", "Images are never saved, uploaded, or sent to a model.")
                }
            }

            SettingsCard {
                HStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath").font(.title3).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Resolved titles & learned context").fontWeight(.medium)
                        Text("Nuncid caches ticket titles and remembers confirmed project or repository choices by the foreground app’s bundle identifier.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(cacheCleared ? "Forgotten" : "Forget Titles & Context") {
                        state.clearCache()
                        cacheCleared = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            cacheCleared = false
                        }
                    }
                    .disabled(cacheCleared)
                }
            }
        }
    }

    @ViewBuilder private var settingsFeedback: some View {
        if let feedback = PreferenceFeedback.resolved(local: recorderFeedback, globalError: state.hotKeyError) {
            Label {
                Text(feedback.message)
            } icon: {
                Image(systemName: feedback.severity == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(feedback.severity == .success ? Color.green : Color.orange)
            }
            .font(.callout)
        } else {
            Text("Click the shortcut, then press new keys. Delete clears it. Esc cancels.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func shortcutRow(icon: String, title: String, subtitle: String, hotKey: Binding<HotKey?>, forbidden: HotKey?) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 22))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .frame(width: 38, height: 38)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            ShortcutRecorder(hotKey: hotKey, forbiddenHotKey: forbidden, feedback: $recorderFeedback)
                .frame(width: 148, height: 32)
        }
        .padding(16)
    }

    private func settingsRow<Content: View>(_ title: String, detail: String, @ViewBuilder control: () -> Content) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 10)
            control()
        }
    }

    private func presetPicker<Value>(_ title: String, selection: Binding<Value>, values: [Value]) -> some View where Value: Hashable & Identifiable, Value.ID == String {
        HStack {
            Text(title).fontWeight(.medium)
            Spacer()
            Picker(title, selection: selection) {
                ForEach(values) { value in Text(presetTitle(value)).tag(value) }
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 330)
        }
    }

    private func presetTitle<Value>(_ value: Value) -> String {
        if let value = value as? CardTextSize { return value.title }
        if let value = value as? CardWidth { return value.title }
        if let value = value as? CardDensity { return value.title }
        if let value = value as? CardSurface { return value.title }
        return String(describing: value)
    }

    private func interactionHint(_ key: String, _ action: String) -> some View {
        HStack(spacing: 9) {
            Text(key)
                .font(.caption.monospaced().weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.1)))
            Text(action).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func privacyRow(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

}

private struct SettingsPage<Content: View>: View {
    let title: String
    let subtitle: String
    var status: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(title).font(.largeTitle.weight(.bold))
                    if let status {
                        Text(status)
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                            .accessibilityLabel("\(title) \(status)")
                    }
                }
                Text(subtitle).font(.title3).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 4)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
    }
}

private struct SettingsCard<Content: View>: View {
    let padding: CGFloat
    @ViewBuilder let content: Content

    init(padding: CGFloat = 16, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.primary.opacity(0.10)))
            .shadow(color: Color.black.opacity(0.035), radius: 2, y: 1)
    }
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct SettingsCardHeader: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: icon)
                .font(.title3)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct AboutView: View {
    let onVersionHistory: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NuncidBrand.appIcon).resizable().interpolation(.high).frame(width: 112, height: 112)
            Text("Nuncid").font(.largeTitle.weight(.bold))
            Text("Pronounced NUN-sid").font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
            Text("Ticket context, right where you point.").font(.headline).foregroundStyle(.secondary)
            VersionText(version: NuncidBrand.version, scheme: NuncidBrand.versionScheme, prefix: "Version ")
            Button("Version History…", action: onVersionHistory)
            Text("Reads a tiny on-screen region locally and resolves real PPM, PMA, and GitHub records—never invented placeholders.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 330)
            Divider().frame(width: 250)
            HStack(spacing: 4) {
                Text("Open source under")
                Link("GNU AGPL v3.0", destination: URL(string: "https://github.com/markus-barta/nuncid/blob/main/LICENSE")!)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(width: 420, height: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

@main @MainActor enum NuncidApp {
    static func main() {
        if AppRelaunch.runHelperIfRequested() { return }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.setActivationPolicy(.accessory)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

struct DeveloperSettingsPage: View {
    @ObservedObject var updater: AppUpdater
    @ObservedObject private var log = DeveloperLog.shared
    var openUpdates: () -> Void
    @State private var tools = DeveloperToolReport()

    var body: some View {
        SettingsPage(title: "Developer", subtitle: "Local notes for testing detection and updates.") {
            SettingsCard {
                Toggle("Developer mode", isOn: $updater.developerMode)
                Text(updater.developerMode
                     ? "Shorter intervals are for testing only. They appear in Updates."
                     : "Shows testing update intervals and the latest detection decisions on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
                if updater.developerMode {
                    Button("Open Updates", action: openUpdates)
                }
            }
            if updater.developerMode {
                SettingsCard {
                    SettingsCardHeader(icon: "text.magnifyingglass", title: "Recent decisions", subtitle: "Ids Nuncid kept or could not look up, and why. Ids it ignored are not listed.")
                    if log.decisions.isEmpty {
                        Text("None yet.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(log.decisions.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    SettingsCardHeader(icon: "exclamationmark.triangle", title: "Recent errors", subtitle: "The last failed paimos or gh lookup. Credentials are omitted.")
                    if log.errors.isEmpty {
                        Text("None yet.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(log.errors.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Button("Clear notes") { log.clear() }
                }
                SettingsCard {
                    SettingsCardHeader(icon: "terminal", title: "Tools", subtitle: "Nuncid only reads these. It does not store credentials.")
                    Text("paimos · \(tools.paimos)").font(.callout)
                    Text("Profiles · \(tools.profiles)").font(.callout)
                    Text("gh · \(tools.gitHub)").font(.callout)
                }
                .task(id: updater.developerMode) {
                    tools = await DeveloperTools.report()
                }
            }
        }
    }
}

struct UpdateSettingsPage: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        SettingsPage(title: "Updates", subtitle: "Download quietly. Restart when you are ready.") {
            SettingsCard {
                Toggle("Download updates automatically", isOn: $updater.automaticallyDownloads)
                    .disabled(!updater.available)
                Picker("Check for updates", selection: $updater.cadence) {
                    ForEach(UpdateSchedule.visible(developerMode: updater.developerMode)) { cadence in
                        Text(cadence.title).tag(cadence)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!updater.available)
                Text(updater.developerMode
                     ? "Shorter intervals are for testing only. Checks run while automatic downloads are on. The up arrow appears when an update is ready."
                     : "Checks run while automatic downloads are on. The up arrow appears when an update is ready. Nuncid never restarts automatically.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            SettingsCard {
                HStack {
                    let installed = updater.installedRelease
                    Text("Installed version")
                    Spacer()
                    VersionText(version: installed.version, scheme: installed.scheme, size: 12)
                }
                if let version = updater.latestVersion {
                    HStack {
                        Text("Latest version")
                        Spacer()
                        VersionText(version: version, scheme: updater.latestScheme, size: 12)
                    }
                }
                Divider()
                Label(updater.state.title, systemImage: updater.state == .ready ? "checkmark.seal" : "arrow.down.circle")
                    .font(.headline)
                Text(updater.detail).font(.callout).foregroundStyle(.secondary)
                Button(updater.state == .ready ? "Restart to Update" : "Check for Updates…") { updater.performAction() }
                    .disabled(!updater.canAct)
            }
            SettingsCard {
                Text("Update checks contact GitHub for the release feed and download. Screen contents, ticket data, and system profiles are never sent.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
