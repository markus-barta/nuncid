import AppKit
import Combine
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
    // Share one decoded image across active views without extending its lifetime.
    private static weak var currentArtwork: NSImage?
    static var appArtwork: NSImage? {
        if let currentArtwork { return currentArtwork }
        let image = loadArtwork()
        currentArtwork = image
        return image
    }
    static var appIcon: NSImage { appArtwork ?? NSApp.applicationIconImage }

    // Finder's icon already contains the original PNG. Use just that layer
    // at its original size so AppKit scales it exactly like the SwiftPM asset.
    private static func loadArtwork() -> NSImage? {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return image(named: "nuncid-app-icon-1024")
        }
        guard let url = Bundle.main.url(forResource: "Nuncid", withExtension: "icns"),
              let icon = NSImage(contentsOf: url),
              let original = icon.representations.first(where: { $0.pixelsWide == 1024 && $0.pixelsHigh == 1024 })
        else { return nil }
        let result = NSImage(size: NSSize(width: 1024, height: 1024))
        original.size = result.size
        result.addRepresentation(original)
        return result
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

#if DEBUG
/// Noninteractive captures render real views without starting live services.
/// Interactive probes (e.g. testing the registered pin shortcut) stay live.
enum AutomatedWindowProbe {
    static let active = CommandLine.arguments.contains { argument in
        argument == "--settings-window-self-test" || argument == "--menu-update-icon-probe" ||
            (argument.hasPrefix("--") && argument.hasSuffix("-capture-probe"))
    }
}
#endif

/// A tracker edit can supersede an earlier Forget or its confirmation timer.
/// Cancel only the feedback, never the underlying removal.
@MainActor final class ForgetFeedback: ObservableObject {
    enum Phase: String {
        case idle = "Forget Titles & Context"
        case clearing = "Forgetting…"
        case cleared = "Forgotten"
        case failed = "Retry Forget"
    }

    @Published private(set) var phase: Phase = .idle
    private var report: Task<Void, Never>?

#if DEBUG
    init() {
        let arguments = CommandLine.arguments
        guard arguments.contains("--settings-capture-probe") else { return }
        if arguments.contains("--forget-pending-probe") { phase = .clearing }
        if arguments.contains("--forget-success-probe") { phase = .cleared }
        if arguments.contains("--forget-failure-probe") { phase = .failed }
    }

    static func checkCompletion() async -> [String] {
        let feedback = ForgetFeedback()
        let activity = InspectionActivity()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let blocked = Task {
            for await _ in gate {}
            return true
        }
        let first = feedback.observe(blocked, activity: activity)
        defer { release.finish() }
        await Task.yield()
        guard feedback.phase == .clearing, activity.text == "Clearing titles and context…" else {
            return ["Forget reported success before removal"]
        }
        let failed = feedback.observe(Task { false }, activity: activity)
        await failed.value
        release.finish()
        await first.value
        guard feedback.phase == .failed, activity.text.contains("Retry") else {
            return ["an older completion replaced a failed removal"]
        }
        let retry = feedback.observe(Task { true }, activity: activity)
        activity.status("Detection on")
        await retry.value
        guard feedback.phase == .cleared, activity.text == "Detection on" else {
            return ["Forget lost the retry or overwrote newer menu activity"]
        }
        await feedback.observe(Task { true }, activity: activity).value
        guard feedback.phase == .cleared, activity.text == "Titles and context cleared" else {
            return ["successful removal was not confirmed"]
        }
        return []
    }
#endif

    @discardableResult
    func observe(_ removal: Task<Bool, Never>, activity: InspectionActivity) -> Task<Void, Never> {
        report?.cancel()
        phase = .clearing
        activity.beginForgetting()
        let completion = Task { @MainActor [weak self] in
            let success = await removal.value
            guard let self, !Task.isCancelled else { return }
            activity.finishForgetting(success: success)
            self.phase = success ? .cleared : .failed
            if success {
                self.report = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                    self?.phase = .idle
                }
            }
        }
        report = completion
        return completion
    }
}

@MainActor final class AppState: ObservableObject {
    private let defaults: UserDefaults
    @Published var explorationPreferences: ExplorationPreferences {
        didSet {
            let changed = defaults === UserDefaults.standard && explorationPreferences.parallelLookups != oldValue.parallelLookups
            explorationPreferences.persist(defaults: defaults, notifying: changed ? .shared : nil)
        }
    }
    @Published var markerAppearancePreferences: MarkerAppearancePreferences {
        didSet { markerAppearancePreferences.persist(defaults: defaults) }
    }
    @Published var presentationPreferences: PresentationPreferences {
        didSet {
            // A legacy neighbor count can be the only indication of Browse.
            // Remember that choice when an edit or Reset removes the hint.
            if oldValue.alternativePreviews != presentationPreferences.alternativePreviews {
                popupInteractionPreferences.persistView(defaults: defaults)
            }
            presentationPreferences.persist(defaults: defaults)
        }
    }
    @Published var popupInteractionPreferences: PopupInteractionPreferences {
        didSet { popupInteractionPreferences.persist(defaults: defaults) }
    }
    @Published var inspectHotKey: HotKey? {
        didSet {
#if DEBUG
            // The Settings window fixture changes its binding temporarily.
            // Migration tests have their own suite and still exercise storage.
            if AutomatedWindowProbe.active && defaults === UserDefaults.standard { return }
#endif
            NuncidPreferences.save(inspectHotKey, key: "inspectHotKey", defaults: defaults)
            configureHotKeys()
        }
    }
    @Published var pinHotKey: HotKey? {
        didSet {
            NuncidPreferences.save(pinHotKey, key: "pinHotKey", defaults: defaults)
            configureHotKeys()
        }
    }
    @Published var hotKeyError: String?
    let updater = AppUpdater()
    let permissionFlow: ScreenRecordingPermissionFlow
    fileprivate let settingsNavigation = SettingsNavigation()
    var canDetect: Bool { permissionFlow.captureAllowed }
    var settingsWindow: NSWindow? { settingsWindowController?.window }
    var settingsVisible: Bool { settingsWindow?.isVisible == true }
    let menuActivity = InspectionActivity()
    let forgetFeedback = ForgetFeedback()
    @Published private(set) var hoverScanningEnabled = false
    @Published private(set) var hoverMatchFound = false

    private let hotKeyMonitor: GlobalHotKeyMonitor
    private var coordinator: HoverCoordinator!
    private var settingsWindowController: SettingsWindowController?
    private var aboutWindowController: AboutWindowController?
    private var versionHistoryWindowController: VersionHistoryWindowController?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        ExplorationPreferences.migrateShortcutIfNeeded(defaults: defaults)
        let preferences = NuncidPreferences.load(defaults: defaults)
        explorationPreferences = ExplorationPreferences.load(defaults: defaults)
        markerAppearancePreferences = MarkerAppearancePreferences.load(defaults: defaults)
        var presentation = PresentationPreferences.load(defaults: defaults)
        popupInteractionPreferences = PopupInteractionPreferences.load(defaults: defaults)
#if DEBUG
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
        presentationPreferences = presentation
        inspectHotKey = preferences.inspectHotKey
        pinHotKey = preferences.pinHotKey
#if DEBUG
        if AutomatedWindowProbe.active, CommandLine.arguments.contains("--settings-no-shortcut-probe") {
            inspectHotKey = nil
        }
        if AutomatedWindowProbe.active, CommandLine.arguments.contains("--settings-conflict-probe") {
            // Restoring the default would conflict with the current pin shortcut.
            inspectHotKey = .pin
            pinHotKey = .inspect
        }
#endif
        hotKeyMonitor = GlobalHotKeyMonitor()
        permissionFlow = ScreenRecordingPermissionFlow(updater: updater)
        permissionFlow.openUpdates = { [weak self] in
            self?.settingsNavigation.selection = .updates
            self?.openSettings()
        }
        coordinator = HoverCoordinator(appState: self)
        hotKeyMonitor.onCommand = { [weak self] command in
            guard let self else { return }
            // Carbon can consume the combination before the focused recorder
            // gets keyDown. Never perform the action it is trying to record.
            if ShortcutRecorderButton.consume(command, in: NSApp.isActive ? NSApp.keyWindow : nil,
                                              inspect: self.inspectHotKey, pin: self.pinHotKey) { return }
            switch command {
            case .inspect: self.performActivationCommand()
            case .pin: self.coordinator.performPinCommand()
            case .cancel:
                // The helper and setup card can be key without activating the app.
                let focus = self.permissionFlow.focusedRemovalSheet ?? (NSApp.isActive ? NSApp.keyWindow : nil)
                SettingsConfirmation.handleEscape(in: focus, otherwise: self.coordinator.escapeInspection)
            }
        }
        configureHotKeys()
        coordinator.start()
#if DEBUG
        if !AutomatedWindowProbe.active && (CommandLine.arguments.contains("--settings-toggle-hover-probe") ||
            CommandLine.arguments.contains("--menu-hover-active-probe") ||
            CommandLine.arguments.contains("--menu-match-probe")) {
            performActivationCommand()
            if CommandLine.arguments.contains("--menu-match-probe") {
                setHoverMatchFound(true)
            }
        }
        if CommandLine.arguments.contains("--settings-probe") || CommandLine.arguments.contains("--settings-capture-probe") {
            if AutomatedWindowProbe.active {
                let args = CommandLine.arguments
                if args.contains("--permission-stale-probe") {
                    permissionFlow.record(preflightGranted: true, access: .stale)
                } else if args.contains("--permission-unconfirmed-probe") || args.contains("--permission-ready-probe") {
                    permissionFlow.record(preflightGranted: true, access: args.contains("--permission-ready-probe") ? .ready : .unconfirmed)
                }
                if args.contains("--settings-detecting-probe") { hoverScanningEnabled = true }
                if args.contains("--permission-restart-probe") { permissionFlow.settingsOpened() }
                if args.contains("--permission-verified-probe") { permissionFlow.noteVerification() }
                if args.contains("--permission-error-probe") {
                    permissionFlow.error = "Approval unchanged. Verify access again."
                }
            }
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
        forgetFeedback.observe(coordinator.clearCache(), activity: menuActivity)
    }
    func requestScreenRecording() {
        permissionFlow.openSystemSettings()
    }
    func refreshScreenRecordingAccess() {
        coordinator.checkPermission()
    }
    func openSettings() {
        refreshScreenRecordingAccess()
        if settingsWindowController == nil { settingsWindowController = SettingsWindowController(state: self) }
        if let window = settingsWindowController?.window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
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
    var detectionIsDefault: Bool {
        inspectHotKey == .inspect && explorationPreferences == ExplorationPreferences()
    }

    func resetDetectionDefaults(ifMatching shortcut: HotKey?, preferences: ExplorationPreferences) -> Bool {
        guard !detectionIsDefault, inspectHotKey == shortcut, explorationPreferences == preferences,
              !NuncidPreferences.shortcutsConflict(inspect: .inspect, pin: pinHotKey) else { return false }
        if inspectHotKey != .inspect { inspectHotKey = .inspect }
        explorationPreferences = ExplorationPreferences()
        return true
    }
    func resetPinHotKey() { pinHotKey = .pin }
    func resetAppearance() { presentationPreferences = .defaults }

#if DEBUG
    /// Exercise the actual Settings action with a migrated, isolated profile.
    static func checkDetectionReset() {
        let suite = "NuncidSelfTests.Restore.\(UUID().uuidString)"
        guard AutomatedWindowProbe.active, let store = UserDefaults(suiteName: suite) else { Darwin.exit(1) }
        defer { store.removePersistentDomain(forName: suite) }
        store.set("dwell", forKey: "activation.mode")
        store.set("always", forKey: "triggerMode")
        store.set(false, forKey: "activation.scanFeedbackEnabled")
        func legacyBytes() -> Data? {
            let keys = ["activation.mode", "triggerMode", "activation.scanFeedbackEnabled"]
            let values = keys.compactMap { store.object(forKey: $0) }
            return try? PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        }
        let before = legacyBytes()
        store.set(4, forKey: "presentation.alternativePreviews")
        let state = AppState(defaults: store)
        guard state.popupInteractionPreferences.browseResults, store.object(forKey: "popup.browseResults") == nil else {
            fputs("self-test failed: upgrade changed the saved view\n", stderr)
            Darwin.exit(1)
        }
        state.resetAppearance()
        guard PresentationPreferences.load(defaults: store).alternativePreviews == PresentationPreferences.defaults.alternativePreviews,
              PopupInteractionPreferences.load(defaults: store).browseResults else {
            fputs("self-test failed: appearance reset forgot Browse\n", stderr)
            Darwin.exit(1)
        }
        guard before != nil, legacyBytes() == before, state.detectionIsDefault,
              !state.hoverScanningEnabled, !state.hoverMatchFound else {
            fputs("self-test failed: old settings changed startup or enabled Restore\n", stderr)
            Darwin.exit(1)
        }
        state.inspectHotKey = nil
        state.explorationPreferences = .init(hoverMilliseconds: 300, parallelLookups: 1, refreshOnSourceWindowChanges: true)
        state.hoverScanningEnabled = true
        state.hoverMatchFound = true
        let custom = state.explorationPreferences
        state.pinHotKey = .inspect
        guard !state.resetDetectionDefaults(ifMatching: nil, preferences: custom) else {
            fputs("self-test failed: restoring Detection replaced a conflicting shortcut\n", stderr)
            Darwin.exit(1)
        }
        state.pinHotKey = .pin
        guard !state.detectionIsDefault,
              !state.resetDetectionDefaults(ifMatching: .inspect, preferences: custom),
              !state.resetDetectionDefaults(ifMatching: nil, preferences: .init()),
              state.inspectHotKey == nil, state.explorationPreferences == custom,
              state.coordinator.checkPinnedReset({ _ = state.resetDetectionDefaults(ifMatching: nil, preferences: custom) }),
              !state.resetDetectionDefaults(ifMatching: nil, preferences: custom),
              state.hoverScanningEnabled, state.hoverMatchFound, state.detectionIsDefault,
              state.popupInteractionPreferences.restorePinned,
              NuncidPreferences.load(defaults: store) == .init(inspectHotKey: .inspect, pinHotKey: .pin),
              ExplorationPreferences.load(defaults: store) == ExplorationPreferences(),
              legacyBytes() == before else {
            fputs("self-test failed: restoring Detection changed a pin, active detection or legacy settings\n", stderr)
            Darwin.exit(1)
        }
        state.checkProbeIsolation()
        print("Nuncid migrated Detection and pinned reset checks passed")
    }

    func returnFromAccessReview() -> Bool {
        guard settingsNavigation.selection == .privacy else { return false }
        settingsNavigation.selection = .scanning
        return true
    }

    func checkUnscopedNumber() { coordinator.checkUnscopedNumber() }

    func finishManualProbe(capture url: URL? = nil) {
        if let url { coordinator.captureManualLookup(to: url) }
        coordinator.endExploration()
    }

    func checkProbeIsolation() {
        guard !coordinator.hasActiveTimers,
              !GlobalHotKeyMonitor.Command.allCases.contains(where: hotKeyMonitor.isRegistered),
              hotKeyMonitor.errors.isEmpty else {
            fputs("Automated preview started background services or registered shortcuts.\n", stderr)
            Darwin.exit(1)
        }
    }

    func explorationDebugSnapshot() -> [String: Any] { coordinator.explorationDebugSnapshot() }
    func performExplorationProbe(at point: CGPoint) { coordinator.performInspectCommand(at: point) }
    func debugPinFooterProbe(near: CGPoint) -> String { coordinator.debugPinFooterProbe(near: near) }
#endif

    enum DetectionCommand: String {
        case start = "Start Detection"
        case stop = "Stop Detection"
        case review = "Review Access…"
    }

    var detectionCommand: DetectionCommand {
        if hoverScanningEnabled { return .stop }
        return canDetect ? .start : .review
    }

    @objc func performDetectionCommand(_ button: NSButton) {
        guard button.isEnabled, !button.isHiddenOrHasHiddenAncestor,
              let window = button.window, window === settingsWindow, window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil, settingsNavigation.selection == .scanning,
              let shown = (button as? SettingsActionButton)?.detectionCommand,
              shown == detectionCommand else { return }
        switch shown {
        case .review: settingsNavigation.selection = .privacy
        case .start, .stop:
            let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            let point = window.convertPoint(toScreen: button.convert(center, to: nil))
            coordinator.setDetectionFromSettings(enabled: shown == .start, near: point)
        }
    }

    static let manualLookupTitle = "Look Up a Ticket…"

    @objc func performManualLookup() {
        coordinator.performManualLookup()
    }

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
        menuActivity.status(activity)
    }

    func setHoverMatchFound(_ found: Bool) {
        hoverMatchFound = hoverScanningEnabled && found
    }

    var registeredPinLabel: String? {
        hotKeyMonitor.isRegistered(.pin) ? pinHotKey?.label : nil
    }

    private func configureHotKeys() {
#if DEBUG
        guard !AutomatedWindowProbe.active else { return }
#endif
        guard coordinator != nil else { return }
        defer {
            hotKeyMonitor.configureCancellation(enabled: hoverScanningEnabled)
            coordinator.setPinShortcutLabel(registeredPinLabel)
        }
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
        guard let raw = ProcessInfo.processInfo.environment["NUNCID_PROBE_DISPLAY_ID"] else { return nil }
        // Recheck at placement, too. The laptop may have closed since launch.
        guard let id = UInt32(raw), CGDisplayIsBuiltin(id) != 0, CGDisplayIsActive(id) != 0,
              CGDisplayIsAsleep(id) == 0, let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
              }) else {
            fputs("The requested built-in probe display is unavailable.\n", stderr)
            Darwin.exit(2)
        }
        return screen
#else
        return nil
#endif
    }

#if DEBUG
    static var probeCenter: CGPoint? {
        probeScreen.map { CGPoint(x: $0.visibleFrame.midX, y: $0.visibleFrame.midY) }
    }
#endif

    static func center(_ window: NSWindow) {
        guard let screen = probeScreen else { window.center(); return }
        window.setFrameOrigin(CGPoint(x: screen.visibleFrame.midX - window.frame.width / 2, y: screen.visibleFrame.midY - window.frame.height / 2))
    }
}

struct SettingsConfirmation {
    let title: String
    let message: String
    let action: String
    let destructive: Bool

    static let resetDetection = SettingsConfirmation(
        title: "Restore detection defaults?",
        message: "The shortcut will return to \(HotKey.inspect.label). Hover delay, parallel lookups and window refresh will return to their defaults. Detection and pinned cards stay as they are.",
        action: "Restore Defaults", destructive: false)

    private static let sheetID = NSUserInterfaceItemIdentifier("Nuncid.SettingsConfirmation")

    // Detection owns a global Escape shortcut. Give only the focused
    // confirmation priority, without changing registrations.
    @MainActor static func handleEscape(in keyWindow: NSWindow?, otherwise escapeInspection: () -> Void) {
        guard let sheet = keyWindow?.attachedSheet ?? keyWindow, sheet.identifier == sheetID,
              let parent = sheet.sheetParent else {
            escapeInspection()
            return
        }
        parent.endSheet(sheet, returnCode: .alertFirstButtonReturn)
    }

    @MainActor @discardableResult
    func present(on window: NSWindow?, accessory: NSView? = nil, confirm: @escaping () -> Void) -> NSAlert? {
        guard let window, window.isVisible, window.attachedSheet == nil else { return nil }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.accessoryView = accessory
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        let accept = alert.addButton(withTitle: action)
        accept.hasDestructiveAction = destructive
        accept.keyEquivalent = ""
        alert.window.identifier = Self.sheetID
        alert.window.sharingType = window.sharingType
        alert.beginSheetModal(for: window) { [weak window] response in
            guard response == .alertSecondButtonReturn, window?.isVisible == true else { return }
            confirm()
        }
        return alert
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

    // Finder and Spotlight can reopen a running menu-bar app even when
    // its icon is hidden. A visible inspection panel is not Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if let dialog = sender.modalWindow ?? sender.windows.first(where: { $0.isVisible && $0.attachedSheet != nil }) {
            dialog.makeKeyAndOrderFront(nil)
            if NuncidWindowPlacement.probeScreen == nil { sender.activate(ignoringOtherApps: true) }
        } else {
            state?.openSettings()
        }
        return false
    }

    @objc private func openSettings() { state?.openSettings() }
    @objc private func openAbout() { state?.openAbout() }
#if DEBUG
    private var probeOverlay: OverlayController?
    private var probeLookupWindow: NSWindow?
#endif
    func applicationDidFinishLaunching(_ notification: Notification) {
#if DEBUG
        _ = NuncidWindowPlacement.probeScreen // Reject invalid targets before creating any windows.
#endif
        if CommandLine.arguments.contains("--self-test") { SelfTests.runAndExit() }
#if DEBUG
        // The release preview is synthetic. No tracker access, update checks or hotkeys.
        if let index = CommandLine.arguments.firstIndex(of: "--lookup-highlight-capture-probe"),
           CommandLine.arguments.indices.contains(index + 1) {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            Task { @MainActor [weak self] in self?.showScanFeedbackProbe(capturing: url) }
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--menu-update-icon-probe"), CommandLine.arguments.indices.contains(index + 1) {
            do { try MenuBarIconPresentation.capturePreview(to: URL(fileURLWithPath: CommandLine.arguments[index + 1])); Darwin.exit(0) }
            catch { fputs("Menu update icon capture failed\n", stderr); Darwin.exit(1) }
        }
        if UpdateIntegrationProbe.startIfRequested() { return }
        if CommandLine.arguments.contains("--menu-click-routing-probe") {
            MenuBarClickRoutingProbe.runAndExit()
        }
        if CommandLine.arguments.contains("--permission-status") { print(CGPreflightScreenCaptureAccess() ? "granted" : "missing"); Darwin.exit(0) }
#endif
        NSApp.setActivationPolicy(.accessory)
#if DEBUG
        if AutomatedWindowProbe.active, CommandLine.arguments.contains("--privacy-dark-probe") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        if let index = CommandLine.arguments.firstIndex(of: "--menu-scan-feedback-capture-probe") {
            guard CommandLine.arguments.indices.contains(index + 1) else { Darwin.exit(2) }
            let message = MenuBarFeedback.allCases.first { CommandLine.arguments.contains("--feedback-" + $0.rawValue) }
            MenuBarScanFeedbackController.captureProbe(message ?? .armed, to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--permission-capture-probe"),
           CommandLine.arguments.indices.contains(index + 2) {
            let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let appURL = URL(fileURLWithPath: CommandLine.arguments[index + 2])
            let flow = ScreenRecordingPermissionFlow(granted: false, appURL: appURL,
                                                     updater: AppUpdater(startingUpdater: false))
            if CommandLine.arguments.contains("--permission-stale-probe") {
                flow.applyLiveVerdict(.stale, preflightGranted: true, confirmStaleImmediately: true)
            }
            let helper = CommandLine.arguments.contains("--permission-helper-probe")
            if !helper {
                let overlay = OverlayController(allowsCapture: true)
                overlay.configurePermissionGuide(flow)
                overlay.showExploration([], status: nil, near: NuncidWindowPlacement.probeCenter ?? NSEvent.mouseLocation)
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
        if let index = CommandLine.arguments.firstIndex(of: "--pin-context-self-test") {
            guard CommandLine.arguments.indices.contains(index + 1),
                  let id = UUID(uuidString: CommandLine.arguments[index + 1]) else { Darwin.exit(2) }
            Task { @MainActor in
                let reopening = CommandLine.arguments.contains("--reopen-pin")
                let failures = await HoverCoordinator.checkPinnedRecall(id: id, reopening: reopening)
                if failures.isEmpty { print(reopening ? "Verified pin survived relaunch" : "Pin lifetime checks passed") }
                else { print(failures.joined(separator: "\n")) }
                Darwin.exit(failures.isEmpty ? 0 : 1)
            }
            return
        }
        if CommandLine.arguments.contains("--inspection-state-self-test") {
            Task { @MainActor in
                var failures = await ExplorationSession.checkInspectionLifetimes() + HoverCoordinator.checkTimers()
                failures += MenuBarClickRoutingProbe.checkDispatch()
                failures += await MenuBarClickRoutingProbe.checkMountedButton()
                failures += await GlobalHotKeyMonitor.checkRetirement()
                failures += await HoverCoordinator.checkManualPrivacy()
                failures += await TrackerReadBudget.checkHandoffs()
                failures += await TicketResolver.checkSharedReads()
                failures += await TicketResolver.checkQueuedOwnership()
                failures += await TicketResolver.checkCachePersistence()
                failures += await ReferenceCopy.checkFeedbackLink()
                failures += await ForgetFeedback.checkCompletion()
                failures += await AppUpdater.checkDevelopmentTimer()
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
#if DEBUG
        if AutomatedWindowProbe.active {
            state.checkProbeIsolation()
        }
#endif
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
        if let index = CommandLine.arguments.firstIndex(of: "--manual-lookup-capture-probe"),
           CommandLine.arguments.indices.contains(index + 1) {
            NSApp.appearance = NSAppearance(named: CommandLine.arguments.contains("--overlay-layout-dark-probe") ? .darkAqua : .aqua)
            state.permissionFlow.record(preflightGranted: false, access: .missing)
            statusItemController.checkManualCommand()
            if CommandLine.arguments.contains("--unscoped-number-probe") { state.checkUnscopedNumber() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                state.finishManualProbe(capture: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
                Darwin.exit(0)
            }
            return
        }
        if CommandLine.arguments.contains("--settings-window-self-test") {
            AppState.checkDetectionReset()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                statusItemController.checkManualCommand()
                state.finishManualProbe()
                Task {
                    await SettingsWindowChecks.run(state) {
                        statusItemController.checkSetupRestart() && state.settingsNavigation.selection == .updates
                    }
                }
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
        if CommandLine.arguments.contains("--scan-feedback-probe") {
            Task { @MainActor [weak self] in self?.showScanFeedbackProbe() }
        }
        if CommandLine.arguments.contains("--overlay-probe") || CommandLine.arguments.contains("--overlay-stress-probe") {
            if CommandLine.arguments.contains("--chooser-barrier-capture-probe") {
                let barrierSuite = "org.example.nuncid.barrier-" + UUID().uuidString
                guard AutomatedWindowProbe.active, let isolated = UserDefaults(suiteName: barrierSuite),
                      let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else { Darwin.exit(3) }
                let center = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
                Task { @MainActor in
                    let early = await OverlayController(windowDefaults: isolated).checkEarlyChoice(near: center)
                    let scroll = await OverlayController(windowDefaults: isolated).checkScrolledChoice(near: center)
                    isolated.removePersistentDomain(forName: barrierSuite)
                    print("Choice barriers", early.isEmpty ? 1 : 0, scroll.isEmpty ? 1 : 0)
                    Darwin.exit(early.isEmpty && scroll.isEmpty ? 0 : 91)
                }
                return
            }
            let reopen = CommandLine.arguments.contains("--overlay-reopen-probe")
            let suite = "org.example.nuncid.lookup-" + UUID().uuidString
            guard let store = reopen ? UserDefaults(suiteName: suite) : UserDefaults.standard else { Darwin.exit(2) }
            defer { if reopen { store.removePersistentDomain(forName: suite) } }
            let overlay = OverlayController(allowsCapture: true, windowDefaults: store)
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
            ] : stress && !overlay.browsesResults ? [
                TicketLine(key: "NUNCID-36", state: "in-progress", title: "Keep the ticket in view while you work",
                           source: "ppm", metadata: "ticket · high priority",
                           detail: "Pin the card for reference. Click its source to open the full conversation.")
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
            let point = NuncidWindowPlacement.probeCenter ?? NSEvent.mouseLocation
            let compareTitles = CommandLine.arguments.contains("--overlay-compare-titles-probe")
            let mixedDetail = CommandLine.arguments.contains("--overlay-mixed-detail-probe")
            let full = CommandLine.arguments.contains("--overlay-tall-preset-probe")
                || CommandLine.arguments.contains("--overlay-short-custom-probe")
            let repeatCount = CommandLine.arguments.contains("--overlay-short-detail-probe") ? 3 : 8
            let detail = full || mixedDetail
                ? String(repeating: "Read the ticket without losing your place. ", count: repeatCount)
                : "Read the ticket without losing your place."
            let title = "Keep the inspection controls in place when switching to a ticket with a long title that spans several lines"
            let pair = compareTitles ? [
                TicketLine(key: "NUNCID-36", state: "open",
                    title: full ? String(repeating: title + " ", count: 3) : title,
                    source: "ppm", metadata: "ticket · high priority", detail: detail),
                TicketLine(key: "NUNCID-37", state: "open", title: "Read a ticket",
                    source: "ppm", metadata: "ticket · high priority", detail: mixedDetail ? "" : detail)
            ] : lines
            overlay.setDetectionEnabled(!CommandLine.arguments.contains("--overlay-detection-off-probe"))
            overlay.setShortcutLabel("⌥⇧Space")
            let replaceTitle = compareTitles && CommandLine.arguments.contains("--overlay-replace-title-probe")
            if replaceTitle {
                // Start like a manual lookup, with room for the card to grow below its header.
                overlay.openPinned(status: "Look up a ticket")
                overlay.replacePinnedResults([pair[1]])
                if reopen && !overlay.checkReopenedLookup(pair[1]) { Darwin.exit(3) }
            } else {
                overlay.show(pair, near: point)
                if !CommandLine.arguments.contains("--overlay-temporary-probe") {
                    overlay.pin()
                }
            }
            if compareTitles && CommandLine.arguments.contains("--overlay-repin-probe"),
               !overlay.checkRepinAfterMove() { Darwin.exit(2) }
            let shortTitle = CommandLine.arguments.contains("--overlay-short-title-probe")
            if replaceTitle {
                // A fresh lookup replaces the list. There is no tall peer to reserve its height.
                if !shortTitle { overlay.replacePinnedResults([pair[0]]) }
            } else if compareTitles && shortTitle {
                overlay.replacePinnedResults(pair, selecting: "NUNCID-37")
            }
            if CommandLine.arguments.contains("--overlay-layout-probe") {
                let dark = CommandLine.arguments.contains("--overlay-layout-dark-probe")
                if CommandLine.arguments.contains("--overlay-contrast-probe") {
                    NSApp.appearance = NSAppearance(named: dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                } else {
                    NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                }
                if CommandLine.arguments.contains("--overlay-empty-probe") {
                    overlay.replacePinnedResults([], status: "Ready")
                } else if let index = CommandLine.arguments.firstIndex(of: "--overlay-status-probe"),
                          CommandLine.arguments.indices.contains(index + 1) {
                    let message: String
                    let state = CommandLine.arguments[index + 1]
                    let target: String
                    switch state {
                    case "missing-gh": target = "Run 123456789 in example/demo"
                    case "retry-wrap": target = "LONGPROJECT1-123456789 on " + String(repeating: "W", count: 31)
                        + "42" + String(repeating: "W", count: 31)
                    case "retry-long": target = "Run 9223372036854775807 in " + String(repeating: "w", count: 39) + "/"
                        + String(repeating: "m", count: 49) + "42" + String(repeating: "m", count: 49)
                    default: target = "LONGPROJECT1-123456789 on sample-tracker"
                    }
                    let problem: ManualLookupProblem?
                    switch state {
                    case "missing-gh": problem = .unavailable(.gh)
                    case "missing-paimos": problem = .unavailable(.paimos)
                    case "timed-out": problem = .timedOut
                    case "oversized": problem = .oversized
                    default: problem = nil
                    }
                    switch state {
                    case "confirm-host", "confirm-wrap", "confirm-long": message = GitHubHostConfirmation.headline
                    case "reading": message = "Reading text… · Esc to cancel"
                    case "checking": message = "Checking LONGPROJECT1-123456789…"
                    case "link-miss", "link-missing-paimos":
                        message = ExplorationPolicy.missStatus(literal: "LONGPROJECT1-123456789",
                            specs: [.issue(tracker: Tracker(rawValue: "sample-tracker")!, key: "LONGPROJECT1-123456789")],
                            missingTool: state == "link-missing-paimos" ? .paimos : nil)
                    case "miss", "retry", "retry-wrap", "retry-long", "retrying", "missing-gh", "missing-paimos", "timed-out", "oversized":
                        message = ExplorationPolicy.manualMiss(target, problem: problem)
                    case "context": message = "#123456789 · Reference type and scope needed. Add context or paste a complete reference."
                    default: message = "Ready for a ticket number"
                    }
                    overlay.replacePinnedResults([], status: message)
                    if ["confirm-host", "confirm-wrap", "confirm-long"].contains(state) {
                        let spec: CandidateSpec
                        switch state {
                        case "confirm-wrap":
                            spec = .pullRequest(number: 123456789, repo: "example/" + String(repeating: "sample-", count: 8) + "project")
                        case "confirm-long":
                            spec = .workflowRun(id: 123456789, repo: String(repeating: "w", count: 39) + "/"
                                + String(repeating: "m", count: 49) + "42" + String(repeating: "m", count: 49))
                        default: spec = .pullRequest(number: 123456789, repo: "example/sample-project")
                        }
                        var choice = GitHubHostConfirmation(spec)!
                        choice.inferredRepository = CommandLine.arguments.contains("--inferred-repository-probe")
                        overlay.showGitHubConfirmation(choice)
                    } else if ["retry", "retry-wrap", "retry-long"].contains(state) || problem != nil {
                        overlay.offerRetry(target, problem: problem) {}
                    } else if state == "retrying" {
                        overlay.retryStarted("LONGPROJECT1-123456789")
                    }
                } else if let i = CommandLine.arguments.firstIndex(of: "--overlay-source-probe"),
                          CommandLine.arguments.indices.contains(i + 1) {
                    let variant = CommandLine.arguments[i + 1]
                    if variant == "rail" {
                        overlay.replacePinnedResults(["blue/first", "red/repository", "green/repository"].map {
                            TicketLine(key: "Run 42", state: "action-required",
                                       title: "Check the latest build before merging this change", source: "gh",
                                       metadata: $0, destination: "https://github.com/\($0)/actions/runs/42",
                                       identity: "run:\($0):42")
                        })
                    } else if variant == "repo" || variant == "run" {
                        overlay.replacePinnedResults(["blue/widget", "red/widget", "blue/project"].map { repo in
                            if variant == "run" {
                                return TicketLine(key: "Run 42", state: "success", title: "Check the latest build", source: "gh",
                                                  metadata: repo, destination: "https://github.com/\(repo)/actions/runs/42",
                                                  identity: "run:\(repo):42")
                            }
                            return TicketLine(key: "#42", state: "review", title: "Check the latest build", source: "gh",
                                       metadata: repo, identity: "pr:\(repo):42")
                        })
                    } else {
                        let profiles = variant == "long" ? [String(repeating: "W", count: 64)]
                            : variant == "none" ? ["None"] : ["acme", "ACME", "Acme"]
                        let connections = profiles.map {
                            TrackerConnection.validated(name: $0, endpoints: variant == "none" ? [] : ["https://example.invalid"])!
                        }
                        TrackerDirectory.shared.replace(connections: connections, projects: [], persist: false)
                        overlay.replacePinnedResults(profiles.map {
                            TicketLine(key: variant == "long" ? "LONGPROJECT1-9223372036854775807" : "TEST-42",
                                       state: "in-progress", title: "Check the latest build", source: $0)
                        })
                    }
                } else if CommandLine.arguments.contains("--overlay-first-probe") {
                    overlay.replacePinnedResults(Array(lines.prefix(1)))
                } else if CommandLine.arguments.contains("--overlay-long-keys-probe") {
                    let neighbors = ["LONGPROJECT1-123456789", "LONGPROJECT1-123456790"].map {
                        TicketLine(key: $0, state: "open", title: "Keep both long ticket numbers distinct during navigation", source: "ppm")
                    }
                    overlay.replacePinnedResults(Array(lines.prefix(1)) + neighbors)
                }
            }
            if CommandLine.arguments.contains("--overlay-guidance-probe") {
                overlay.setInput(overlay.selectedLine?.key)
                if CommandLine.arguments.contains("--overlay-invalid-entry-probe") {
                    let message: EntryGuidance = CommandLine.arguments.contains("--overlay-layout-dark-probe")
                        ? .noProjects : .pullRequest
                    overlay.showGuidance(message)
                }
            }
            if CommandLine.arguments.contains("--overlay-pending-retry-probe"), let selected = overlay.selectedLine {
                overlay.retryStarted(selected.key)
            }
            if CommandLine.arguments.contains("--overlay-github-guidance-probe") {
                overlay.replacePinnedResults([TicketLine(key: "#42", state: "open", title: "Synthetic pull request",
                    source: "gh", metadata: "example/demo", identity: "pr:example/demo:42")])
                overlay.showGuidance(.gitHub)
            }
            if CommandLine.arguments.contains("--overlay-screen-unrouted-probe") {
                overlay.showExploration([], status: "No tracker yet for VISIBLE-2", near: point, unresolvedTracker: true)
                guard overlay.guideScreenTracker() else { Darwin.exit(3) }
            } else if CommandLine.arguments.contains("--overlay-screen-miss-probe") {
                overlay.showExploration([], status: "No match for VISIBLE-2", near: point,
                                        unresolvedTracker: true) {
                    overlay.offerRetry("VISIBLE-2") {}
                }
                guard overlay.guideScreenTracker() else { Darwin.exit(3) }
            } else if CommandLine.arguments.contains("--overlay-screen-checking-probe") {
                overlay.showExploration([], status: "Checking VISIBLE-2…", near: point, unresolvedTracker: true)
                guard overlay.guideScreenTracker() else { Darwin.exit(3) }
            } else if CommandLine.arguments.contains("--overlay-unresolved-tracker-probe") {
                overlay.showExploration([], status: "Choose a tracker for SHARED-2", near: point,
                                        unresolvedTracker: true) {
                    overlay.offerTrackerSelection("SHARED-2") {}
                }
                guard overlay.guideScreenTracker() else { Darwin.exit(3) }
                if CommandLine.arguments.contains("--overlay-applied-project-probe") {
                    overlay.didAcceptManualProject()
                    overlay.setInput("SHARED")
                }
            }
            if CommandLine.arguments.contains("--overlay-header-context-probe") {
                overlay.setInput("HAUSVERW", projectPreview: "HAUSVERW")
            }
            if CommandLine.arguments.contains("--overlay-header-typo-probe") {
                overlay.setInput("projectaplha", projectPreview: "PROJECTALPHA")
            }
            if CommandLine.arguments.contains("--overlay-header-alias-probe") {
                overlay.setInput("workspace", projectPreview: "WWWWWWWWWWWW")
            }
            if CommandLine.arguments.contains("--overlay-header-review-probe") {
                overlay.setInput("zzzzzzzz", projectPreview: "WWWWWWWWWWWW", keyHint: .reviewProject)
            }
            if CommandLine.arguments.contains("--overlay-header-prefix-probe") {
                overlay.setInput("ab", projectPreview: "ALBUM")
            }
            if let index = CommandLine.arguments.firstIndex(of: "--overlay-number-probe"),
               CommandLine.arguments.indices.contains(index + 1) {
                let digits = CommandLine.arguments[index + 1]
                if case let .failure(problem) = PinnedEditState.ticketNumber(digits) {
                    overlay.setInput("WWWWWWWWWWWW-\(digits)", keyHint: .invalidNumber(problem))
                }
            }
            if CommandLine.arguments.contains("--overlay-invalid-key-probe") {
                overlay.setInput("WWWWWWWWWWWW-4.2", keyHint: .invalidKey)
            }
            if CommandLine.arguments.contains("--overlay-typed-key-probe") {
                overlay.setInput("SAMPLE2-42", keyHint: .submit)
            }
            if CommandLine.arguments.contains("--overlay-pending-ticket-probe") {
                overlay.setInput("WWWWWWWWWWWW-9223372036854775807", keyHint: .resolving)
            }
            if CommandLine.arguments.contains("--overlay-confirm-project-probe") {
                overlay.setInput("SAND → SALT", keyHint: .confirmProject)
            }
            if CommandLine.arguments.contains("--overlay-replaced-project-probe") {
                overlay.chooseTracker(for: "LONGPROJECT1-123456789", options: [.pma], verified: true,
                                      replacingProject: "SAMPLE") { _ in }
            }
            if CommandLine.arguments.contains("--chooser-paired-capture-probe") {
                guard minimumStress, AutomatedWindowProbe.active else { Darwin.exit(3) }
                probeOverlay = overlay
                Task { @MainActor in await overlay.pairedChooserTimes() }
                return
            }
            if let i = CommandLine.arguments.firstIndex(of: "--chooser-timing-capture-probe"),
               CommandLine.arguments.indices.contains(i + 1), let count = Int(CommandLine.arguments[i + 1]),
               [2, 3, 17, 200].contains(count), minimumStress {
                guard AutomatedWindowProbe.active else { Darwin.exit(3) }
                probeOverlay = overlay
                overlay.timeChooser(count, delayed: CommandLine.arguments.contains("--chooser-delayed"))
                return
            }
            if CommandLine.arguments.contains("--overlay-tracker-choice-probe") {
                if CommandLine.arguments.contains("--overlay-choice-light-probe") {
                    NSApp.appearance = NSAppearance(named: .aqua)
                }
                let changed = CommandLine.arguments.contains("--overlay-changed-owner-probe")
                let long = Tracker(rawValue: String(repeating: "W", count: 64))!
                let key = minimumStress ? "LONGPROJECT1-\(Int.max)" : "SAMPLE-42"
                let similar = Tracker(rawValue: String(repeating: "W", count: 63) + "A")!
                let options: [Tracker] = changed ? [.pma] : minimumStress ? [long, .pma, similar] : [.ppm, .pma]
                overlay.chooseTracker(for: key, options: options, verified: changed || !minimumStress,
                                      previousTracker: changed ? (minimumStress ? long : .ppm) : nil) { _ in }
            }
            probeOverlay = overlay
            let arguments = CommandLine.arguments
            let capture = arguments.firstIndex(of: "--overlay-capture-probe").flatMap { index in
                arguments.indices.contains(index + 1) ? URL(fileURLWithPath: arguments[index + 1]) : nil
            }
            if arguments.contains("--overlay-choice-highlight-probe") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    _ = overlay.debugChoiceKey(126)
                    if let capture { overlay.captureHighlightedTracker(to: capture) }
                }
                return
            }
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
            if let url = capture {
                let newResultsFlight = CommandLine.arguments.contains("--overlay-key-flight-new-results-probe")
                let settledFlight = CommandLine.arguments.contains("--overlay-key-flight-settled-probe")
                let delay = keyFlight
                    ? (newResultsFlight ? (settledFlight ? 1.35 : 0.94) : (settledFlight ? 0.82 : (CommandLine.arguments.contains("--overlay-key-flight-reverse-probe") ? 0.43 : 0.31)))
                    : 0.4
                let deadline = DispatchTime.now() + delay
                if arguments.contains("--overlay-layout-probe"), !keyFlight,
                   !arguments.contains("--overlay-copy-success-probe"),
                   !arguments.contains("--overlay-copy-failure-probe") {
                    overlay.captureStaticLayout(to: url, deadline: deadline)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: deadline) { overlay.captureProbe(to: url) }
                }
            }
        }
#endif
    }

#if DEBUG
    @MainActor
    private func showScanFeedbackProbe(capturing url: URL? = nil) {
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
        if let target = NuncidWindowPlacement.probeScreen, !target.visibleFrame.contains(window.frame) {
            fputs("Marker preview does not fit the requested built-in display.\n", stderr)
            Darwin.exit(2)
        }
        window.orderFrontRegardless()
        probeLookupWindow = window
        guard let url else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let view = self?.probeLookupWindow?.contentView else { return }
            view.layoutSubtreeIfNeeded()
            guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: representation)
            guard let data = representation.representation(using: .png, properties: [:]) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
#endif
}

final class ShortcutRecorderButton: NSButton {
    var hotKey: HotKey?
    var forbiddenHotKey: HotKey?
    var onChange: ((HotKey?) -> Void)?
    var onFeedback: ((PreferenceFeedback?) -> Void)?
    var windowNotifications = NotificationCenter.default
    private var focusWatch: AnyCancellable?
    var recording: Bool { focusWatch != nil }
    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign, recording { endRecording(nil) }
        return didResign
    }

    static func consume(_ command: GlobalHotKeyMonitor.Command, in window: NSWindow?,
                        inspect: HotKey?, pin: HotKey?) -> Bool {
        guard let window, window.isVisible, window.attachedSheet == nil,
              let button = window.firstResponder as? ShortcutRecorderButton,
              button.window === window, button.recording, button.isEnabled, !button.isHiddenOrHasHiddenAncestor else { return false }
        switch command {
        case .cancel: button.capture(.cancel)
        case .inspect: if let inspect { button.record(inspect) }
        case .pin: if let pin { button.record(pin) }
        }
        return true
    }

    override func accessibilityPerformPress() -> Bool {
        beginRecording()
        return recording
    }

    @objc func beginRecording() {
        guard isEnabled, !recording, !isHiddenOrHasHiddenAncestor, let window,
              window.makeFirstResponder(self), window.firstResponder === self else { return }
        focusWatch = windowNotifications.publisher(for: NSWindow.didResignKeyNotification, object: window)
            .merge(with: windowNotifications.publisher(for: NSWindow.willCloseNotification, object: window))
            .sink { [weak self] _ in self?.endRecording(nil) }
        title = "Press shortcut…"
        bezelColor = .controlAccentColor
        contentTintColor = .white
        announce("Press a shortcut. Escape cancels.")
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = Self.modifiers(from: event.modifierFlags)
        guard recording else {
            if modifiers.isEmpty, [36, 49, 76].contains(event.keyCode) {
                if !event.isARepeat { beginRecording() }
                return
            }
            return super.keyDown(with: event)
        }
        if event.keyCode == 48, modifiers.isEmpty || modifiers == .shift {
            endRecording(nil)
            if modifiers == .shift { window?.selectPreviousKeyView(self) }
            else { window?.selectNextKeyView(self) }
            return
        }
        guard !event.isARepeat else { return }
        record(HotKey(keyCode: UInt32(event.keyCode), modifiers: modifiers, keyLabel: Self.label(for: event)))
    }

    private func record(_ candidate: HotKey) {
        capture(ShortcutCapturePolicy.decision(for: candidate, forbiddenHotKey: forbiddenHotKey))
    }

    private func capture(_ decision: ShortcutCaptureDecision) {
        switch decision {
        case .cancel:
            endRecording(nil)
            window?.makeFirstResponder(nil)
        case .clear:
            finish(nil, feedback: .success("Shortcut cleared."))
        case .rejectUnsafe:
            reject("Use ⌘, ⌥, or ⌃ with regular keys. Function keys may be used alone.")
        case .rejectDuplicate:
            reject("Detection and Pinned Card need different shortcuts.")
        case .accept(let candidate):
            if candidate.conflicts(with: hotKey) {
                endRecording(nil)
                window?.makeFirstResponder(nil)
            } else {
                finish(candidate, feedback: .success("Shortcut updated."))
            }
        }
    }

    private func reject(_ message: String) {
        onFeedback?(.problem(message))
        announce(message)
#if DEBUG
        guard !AutomatedWindowProbe.active else { return }
#endif
        NSSound.beep()
    }

    private func announce(_ message: String) {
#if DEBUG
        guard !AutomatedWindowProbe.active else { return }
#endif
        NSAccessibility.post(element: self, notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    private func finish(_ value: HotKey?, feedback: PreferenceFeedback) {
        hotKey = value
        endRecording(feedback)
        onChange?(value)
        window?.makeFirstResponder(nil)
    }

    private func endRecording(_ feedback: PreferenceFeedback?) {
        focusWatch = nil
        title = hotKey?.label ?? "Not set"
        bezelColor = nil
        contentTintColor = nil
        onFeedback?(feedback)
        if let feedback { announce(feedback.message) }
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

// Route the accessibility press through the same AppKit target as a click.
private final class SettingsActionButton: NSButton {
    private(set) var detectionCommand: AppState.DetectionCommand?

    convenience init(command: AppState.DetectionCommand, state: AppState) {
        self.init(title: command.rawValue, target: state, action: #selector(AppState.performDetectionCommand(_:)))
        detectionCommand = command
    }

    override func mouseDown(with event: NSEvent) {
        // The second half of a double click on Stop must not hit Start.
        if detectionCommand != nil && event.clickCount > 1 { return }
        super.mouseDown(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, let action, let target else { return false }
        return sendAction(action, to: target)
    }
}

private struct DetectionButton: NSViewRepresentable {
    let state: AppState
    let command: AppState.DetectionCommand

    func makeNSView(context: Context) -> SettingsActionButton {
        let button = SettingsActionButton(command: command, state: state)
        button.bezelStyle = .rounded
        return button
    }

    // The view identity is the command. Do not repurpose an old Stop button.
    func updateNSView(_ button: SettingsActionButton, context: Context) { button.target = state }
}

private struct ManualLookupButton: NSViewRepresentable {
    let state: AppState

    func makeNSView(context: Context) -> SettingsActionButton {
        let button = SettingsActionButton(title: AppState.manualLookupTitle, target: state, action: #selector(AppState.performManualLookup))
        button.bezelStyle = .rounded
        button.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.toolTip = "Type a key or paste a link without scanning your screen."
        return button
    }

    func updateNSView(_ button: SettingsActionButton, context: Context) { button.target = state }
}

private struct ShortcutRecorder: NSViewRepresentable {
    @Binding var hotKey: HotKey?
    let forbiddenHotKey: HotKey?
    @Binding var feedback: PreferenceFeedback?
    func makeNSView(context: Context) -> ShortcutRecorderButton {
        let button = ShortcutRecorderButton(title: hotKey?.label ?? "Not set", target: nil, action: nil)
        button.target = button
        button.action = #selector(ShortcutRecorderButton.beginRecording)
        button.setAccessibilityHelp("Press to record a shortcut. Escape cancels.")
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
        if !button.recording {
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

@MainActor private final class SettingsNavigation: ObservableObject {
    @Published var selection: SettingsPane = .scanning
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var permissionFlow: ScreenRecordingPermissionFlow
    @ObservedObject private var navigation: SettingsNavigation
    @StateObject private var signIn = GitHubSignIn()
    private static let defaultShortcutConflict = PreferenceFeedback.problem(
        "Pinned Card uses \(HotKey.inspect.label). Change its shortcut before restoring detection defaults."
    )
    @FocusState private var historyFocused: Bool
    @State private var recorderFeedback: PreferenceFeedback?
    @ObservedObject private var forgetFeedback: ForgetFeedback
    @State private var appearanceBeforeReset: PresentationPreferences?
    @State private var trackerSetup = TrackerSetup(connections: TrackerDirectory.shared.connections)

    init(state: AppState) {
        self.state = state
        self.permissionFlow = state.permissionFlow
        self.navigation = state.settingsNavigation
        self.forgetFeedback = state.forgetFeedback
#if DEBUG
        if CommandLine.arguments.contains("--settings-capture-probe"),
           CommandLine.arguments.contains("--settings-conflict-probe") {
            _recorderFeedback = State(initialValue: Self.defaultShortcutConflict)
        }
        if CommandLine.arguments.contains("--settings-appearance-probe") { navigation.selection = .appearance }
        else if CommandLine.arguments.contains("--settings-pinned-probe") { navigation.selection = .pinned }
        else if CommandLine.arguments.contains("--settings-markers-probe") { navigation.selection = .markers }
        else if CommandLine.arguments.contains("--settings-updates-probe") { navigation.selection = .updates }
        else if CommandLine.arguments.contains("--settings-trackers-probe") {
            navigation.selection = .trackers
            if CommandLine.arguments.contains("--settings-capture-probe"),
               CommandLine.arguments.contains("--shared-address-probe") {
                var sample = TrackerSetup(connections: [
                    .init(tracker: .ppm, endpoints: ["https://tickets.example/team", "https://shared.example"]),
                    .init(tracker: .pma, endpoints: ["https://other.example", "https://SHARED.example:443"])
                ])
                sample.adding = CommandLine.arguments.contains("--new-profile-probe")
                sample.name = "local-demo"
                sample.url = "https://TICKETS.example:443/team/"
                if !sample.adding {
                    sample.editing = "ppm"
                    sample.endpointDrafts["ppm"] = "https://other.example/"
                }
                _trackerSetup = State(initialValue: sample)
            }
        }
        else if CommandLine.arguments.contains("--settings-privacy-probe") { navigation.selection = .privacy }
        else if CommandLine.arguments.contains("--settings-developer-probe") { navigation.selection = .developer }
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
                        if navigation.selection != pane { recorderFeedback = nil }
                        navigation.selection = pane
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: pane.icon)
                                .symbolRenderingMode(.hierarchical)
                                .frame(width: 16, height: 18)
                            Text(pane.title).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                        .font(.body.weight(navigation.selection == pane ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.primary)
                    .background {
                        if navigation.selection == pane {
                            SettingsSelection().allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel(pane.title)
                    .accessibilityAddTraits(navigation.selection == pane ? .isSelected : [])
                }
            }
            .padding(.horizontal, 10)

            Spacer()
            if !state.hoverScanningEnabled {
                ManualLookupButton(state: state)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
            }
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
        switch navigation.selection {
        case .scanning: scanningPage
        case .markers: markersPage
        case .pinned: pinnedPage
        case .appearance: appearancePage
        case .trackers:
            TrackerSettingsPage(setup: $trackerSetup, settingsWindow: { state.settingsWindow },
                                clearFailed: forgetFeedback.phase == .failed, clearCache: state.clearCache)
        case .updates: UpdateSettingsPage(updater: state.updater)
        case .privacy: privacyPage
        case .developer:
            DeveloperSettingsPage(updater: state.updater, log: state.updater.developerLog, signIn: signIn,
                                  settingsWindow: { state.settingsWindow }) { navigation.selection = .updates }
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
        if !permissionFlow.captureAllowed { return "Review Screen Recording access before starting detection." }
        if state.hoverScanningEnabled { return "Move to another window and pause over a reference to inspect it." }
        if state.inspectHotKey == nil || state.hotKeyError != nil {
            return "Start here or click the Nuncid menu bar icon."
        }
        return "Start here, click the menu bar icon or use your shortcut."
    }

    private var scanningPage: some View {
        SettingsPage(title: "Detection", subtitle: detectionHint, status: detectionStatus,
                     detectionButton: DetectionButton(state: state, command: state.detectionCommand)) {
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
                settingsRow("Parallel lookups", detail: "Tickets, pull requests and runs share this limit.") {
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
                Label("To begin scanning, move outside Nuncid and pause over the window you want.", systemImage: "cursorarrow.motionlines")
                if state.popupInteractionPreferences.browseResults {
                    Label("Scroll through results. Hold Option while scrolling to retry missed IDs.", systemImage: "computermouse")
                } else {
                    Label("Point at a marked ticket to see its details.", systemImage: "viewfinder")
                }
            }
            .font(.callout)
            .settingsInstruction()

            HStack {
                Text("Changes apply immediately.").font(.caption).settingsInstruction()
                Spacer()
                Button("Restore Detection Defaults…") {
                    guard !NuncidPreferences.shortcutsConflict(inspect: .inspect, pin: state.pinHotKey) else {
                        recorderFeedback = Self.defaultShortcutConflict
                        return
                    }
                    let shortcut = state.inspectHotKey, preferences = state.explorationPreferences
                    SettingsConfirmation.resetDetection.present(on: state.settingsWindow) {
                        if state.resetDetectionDefaults(ifMatching: shortcut, preferences: preferences) {
                            recorderFeedback = .success("Detection defaults restored.")
                        } else {
                            recorderFeedback = .problem("Settings changed. Review the shortcuts and try again.")
                        }
                    }
                }
                .disabled(state.detectionIsDefault)
            }
        }
    }

    private var markersPage: some View {
        SettingsPage(title: "Detection Frames", subtitle: "Three quiet states. Colors, opacity, and diagonal strike-through are independent.") {
            SettingsCard {
                MarkerAppearanceEditor(preferences: $state.markerAppearancePreferences,
                                       browseResults: state.popupInteractionPreferences.browseResults)
            }
            Text("Changes apply immediately to visible markers without rescanning. The preview uses local sample text; it never contacts a tracker.")
                .font(.caption).settingsInstruction()
        }
    }

    private var pinnedPage: some View {
        SettingsPage(title: "Pinned Card", subtitle: "Choose what the card shows and how to keep it on screen.") {
            SettingsCard(padding: 0) {
                shortcutRow(icon: "pin.fill", title: "Pin inspection",
                            subtitle: "Pin, focus or unpin. With no card open, this starts detection or opens Screen Recording setup.",
                            hotKey: $state.pinHotKey, forbidden: state.inspectHotKey)
            }
            settingsFeedback
            SettingsCard {
                let browsing = state.popupInteractionPreferences.browseResults
                settingsRow("Card view", detail: browsing
                    ? "Show nearby tickets. Scroll over the card to browse."
                    : "Show only the ticket you point to. Scrolling won’t switch tickets.") {
                    Picker("Card view", selection: $state.popupInteractionPreferences.browseResults) {
                        Text("Single ticket").tag(false)
                        Text("Browse").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 192)
                }
                Divider()
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 12) {
                    interactionHint("0–9", "Enter a ticket number")
                    interactionHint("A–Z", "Find a project")
                    interactionHint("Return", "Look up your entry")
                    interactionHint("Esc", "Clear input or stop detection")
                    if browsing {
                        interactionHint("⌥ Scroll", "Include misses and retry")
                        interactionHint("⇧ Scroll", "Change projects over the card")
                    }
                }
                if browsing {
                    Divider()
                    let modifier = state.popupInteractionPreferences.scrollModifier
                    let action = modifier == .option ? "browse and retry misses" : "browse results"
                    settingsRow("Scroll outside the card", detail: "Hold \(modifier.title) and scroll to \(action). The app under the pointer may scroll too.") {
                        Picker("Global scroll modifier", selection: $state.popupInteractionPreferences.scrollModifier) {
                            ForEach(PopupScrollModifier.allCases) { modifier in
                                Text("\(modifier.symbol) \(modifier.title)").tag(modifier)
                            }
                        }
                        .labelsHidden().pickerStyle(.menu).frame(width: 150)
                    }
                }
                Text("Click the card to type. You can also paste a complete ticket link.").font(.caption).settingsInstruction()
            }
            HStack {
                Text("Drag the detection label or the space beside it to move the card. Drag an edge to resize. Hover to reveal zoom controls.").font(.caption).settingsInstruction()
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

    private var previewPinLabel: String? {
#if DEBUG
        // Public screenshots show the default shortcut without registering it.
        if CommandLine.arguments.contains("--settings-capture-probe") { return HotKey.pin.label }
#endif
        return state.registeredPinLabel
    }

    private var appearancePage: some View {
        VStack(spacing: 0) {
            SettingsPage(title: "Card Appearance", subtitle: "Set the default card style. Zoom (30–300%) is saved separately.",
                         bottomPadding: 12) {
                AppearanceCardPreview(preferences: state.presentationPreferences, shortcutLabel: previewPinLabel,
                                      scrollModifier: state.popupInteractionPreferences.scrollModifier,
                                      browseResults: state.popupInteractionPreferences.browseResults)
                    .frame(maxWidth: .infinity)
                appearanceControls
            }
            HStack {
                if let previous = appearanceBeforeReset {
                    Label("Appearance defaults restored.", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                    Button("Undo") { state.presentationPreferences = previous; appearanceBeforeReset = nil }
                } else {
                    Text("The preview uses local sample data.").font(.caption).settingsInstruction()
                }
                Spacer()
                Button("Restore Appearance Defaults") {
                    appearanceBeforeReset = state.presentationPreferences
                    state.resetAppearance()
                }
                .disabled(state.presentationPreferences == .defaults)
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
        .onChange(of: state.presentationPreferences) { value in
            if !AppearanceResetPolicy.shouldKeepUndo(previous: appearanceBeforeReset, current: value) {
                appearanceBeforeReset = nil
            }
        }
    }

    private var appearanceControls: some View {
        SettingsCard(padding: 12, spacing: 8) {
            if state.popupInteractionPreferences.browseResults {
                settingsRow("Visible neighbors", detail: "Previous and next results shown around the card.") {
                    HStack(spacing: 8) {
                        Text("\(state.presentationPreferences.alternativePreviews)").font(.body.monospacedDigit()).frame(width: 20)
                        Stepper("Visible neighbors", value: $state.presentationPreferences.alternativePreviews, in: 0...6).labelsHidden()
                    }
                }
                Divider()
            }
            presetPicker("Text size", selection: $state.presentationPreferences.textSize, values: CardTextSize.allCases)
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                presetPicker("Card size", selection: $state.presentationPreferences.width, values: CardWidth.allCases)
                if state.presentationPreferences.width == .custom {
                    Text("Custom · \(Int(state.presentationPreferences.customWidth.rounded())) × \(Int(state.presentationPreferences.customHeight.rounded())) pt")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text("Drag any edge of the card to save a custom size.")
                        .font(.caption).settingsInstruction()
                }
            }
            Divider()
            presetPicker("Content", selection: $state.presentationPreferences.density, values: CardDensity.allCases)
            Divider()
            presetPicker("Surface", selection: $state.presentationPreferences.surface, values: CardSurface.allCases)
        }
    }

    private var privacyPage: some View {
        SettingsPage(title: "Privacy", subtitle: "Turn off detection to stop scanning. An open pinned card stays available.") {
            SettingsCard {
                PermissionPrivacyStatus(flow: state.permissionFlow)
            }

            SettingsCard {
                SettingsCardHeader(icon: "lock.laptopcomputer", title: "Local detection and read-only lookups",
                                   subtitle: "Apple Vision reads text on this Mac. Nuncid doesn’t save or upload screen images.")
                VStack(spacing: 10) {
                    privacyRow("viewfinder", "Screen detection", "Nuncid scans awake displays in sections. Surrounding text stays on this Mac.")
                    privacyRow("macwindow", "Window changes", "Optional source refresh compares window titles. Manual entry uses no app ID or title.")
                    privacyRow("tray", "Ticket lookups", "Paimos reads project lists and can send ticket keys to configured trackers. For a shared project, more than one tracker may receive a detected key.")
                    privacyRow("network", "GitHub lookups", "GitHub can receive a repository name and a pull request number or workflow run ID.")
                    privacyRow("doc.on.doc", "Clipboard", "Copy puts only the key or link on this Mac’s clipboard. Other apps can read it.")
                    privacyRow("arrow.down.circle", "Updates", "Nuncid checks GitHub for signed updates. Change automatic checks in Updates.")
                }
            }

            SettingsCard {
                HStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath").font(.title3).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        if forgetFeedback.phase == .failed {
                            Label("Couldn’t clear all titles and context", systemImage: "exclamationmark.triangle")
                                .fontWeight(.medium)
                        } else {
                            Text("Cached titles & recent choices").fontWeight(.medium)
                        }
                        Text("Forget clears cached titles, your pinned ticket, the last tracker and old project history for apps and profiles. Changing a profile or link does the same. Both clear in-memory Developer notes.")
                            .font(.caption).settingsInstruction().fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    ZStack {
                        // Keep the action slot stable without dimming the result as a disabled button.
                        Button(ForgetFeedback.Phase.idle.rawValue) {}
                            .hidden().accessibilityHidden(true)
                        switch forgetFeedback.phase {
                        case .idle, .failed:
                            Button(forgetFeedback.phase.rawValue, action: state.clearCache)
                        case .clearing:
                            Label(forgetFeedback.phase.rawValue, systemImage: "hourglass")
                        case .cleared:
                            Label(forgetFeedback.phase.rawValue, systemImage: "checkmark.circle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                    }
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
                .font(.callout).settingsInstruction()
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
                Text(subtitle).font(.callout).settingsInstruction()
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
                Text(detail).font(.callout).settingsInstruction()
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
            Text(action).font(.caption).settingsInstruction()
        }
    }

    private func privacyRow(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).settingsInstruction()
            }
            Spacer()
        }
    }

}

// Reserve secondary labels for metadata. Instructions must remain
// readable on white, on cards and on the tinted AppKit drag target.
enum SettingsInstruction {
    static func color(dark: Bool, increasedContrast: Bool) -> NSColor {
        if increasedContrast { return .labelColor }
        // Applying alpha to labelColor would freeze the ambient AppKit
        // appearance, which can differ from SwiftUI's requested scheme.
        return dark ? .secondaryLabelColor : NSColor.black.withAlphaComponent(0.62)
    }
}

private struct InstructionStyle: ViewModifier {
    @Environment(\.colorScheme) var scheme
    @Environment(\.colorSchemeContrast) var contrast

    func body(content: Content) -> some View {
        let color = SettingsInstruction.color(dark: scheme == .dark, increasedContrast: contrast == .increased)
        return content.foregroundStyle(Color(nsColor: color))
    }
}

extension View {
    func settingsInstruction() -> some View { modifier(InstructionStyle()) }
}

private struct SettingsPage<Content: View>: View {
    let title: String
    let subtitle: String
    var status: String? = nil
    var detectionButton: DetectionButton? = nil
    var bottomPadding: CGFloat = 24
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
                    if let detectionButton {
                        Spacer()
                        detectionButton.id(detectionButton.command).fixedSize()
                    }
                }
                Text(subtitle).font(.title3).settingsInstruction()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 4)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 24)
        .padding(.bottom, bottomPadding)
    }
}

struct SettingsCard<Content: View>: View {
    let padding: CGFloat
    let spacing: CGFloat
    @ViewBuilder let content: Content

    init(padding: CGFloat = 16, spacing: CGFloat = 14, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.primary.opacity(0.10)))
            .shadow(color: Color.black.opacity(0.035), radius: 2, y: 1)
    }
}

/// Keep labels independent of both the desktop behind the sidebar and
/// the user's accent. A thin outline identifies selection in grayscale.
struct SettingsSelection: View {
    static let tintOpacity = 0.16

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        shape.fill(Color(nsColor: .controlBackgroundColor))
            .overlay(shape.fill(Color.accentColor.opacity(Self.tintOpacity)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.60), lineWidth: 1))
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
                Text(subtitle).font(.callout).settingsInstruction().fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct AboutView: View {
    let onVersionHistory: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NuncidBrand.appIcon).resizable().interpolation(.high).frame(width: 112, height: 112)
            Text("Nuncid").font(.largeTitle.weight(.bold))
            Text("Pronounced NUN-sid").font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
            Text("Ticket context, right where you point.").font(.headline).foregroundStyle(.secondary)
            VersionText(version: NuncidBrand.version, scheme: NuncidBrand.versionScheme, prefix: "Version ")
            Button("Version History…", action: onVersionHistory)
            Text(LookupPrivacy.summary)
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 350).fixedSize(horizontal: false, vertical: true)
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
#if DEBUG
        // Old scripts must neither expose local content nor start the app.
        if CommandLine.arguments.dropFirst().contains(where: {
            $0 == "--ocr-probe" || $0 == "--resolve-probe" || $0 == "--capture-live"
        }) {
            fputs("Live content probes were retired. Use --self-test with synthetic data.\n", stderr)
            Darwin.exit(64)
        }
#endif
        if AppRelaunch.runHelperIfRequested() { return }
        let application = NuncidApplication.shared
        let delegate = AppDelegate()
        application.setActivationPolicy(.accessory)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

struct DeveloperSettingsPage: View {
    @ObservedObject var updater: AppUpdater
    @ObservedObject var log: DeveloperLog
    @ObservedObject var signIn: GitHubSignIn
    var settingsWindow: () -> NSWindow?
    var openUpdates: () -> Void
    @State private var tools = DeveloperToolReport()

    var body: some View {
        SettingsPage(title: "Developer", subtitle: "Local notes for testing detection and updates.") {
            SettingsCard {
                Toggle("Developer mode", isOn: $updater.developerMode)
                Text(updater.developerMode
                     ? "Notes stay in memory until you turn this off, clear notes, forget titles or change tracker settings. Shorter update intervals are for testing."
                     : "Adds testing intervals and keeps recent IDs and lookup errors in memory while enabled.")
                    .font(.callout).settingsInstruction()
                if updater.developerMode {
                    Button("Open Updates", action: openUpdates)
                }
            }
            if updater.developerMode {
                SettingsCard {
                    SettingsCardHeader(icon: "text.magnifyingglass", title: "Recent decisions", subtitle: "IDs Nuncid kept or could not look up, and why. Ignored IDs are omitted.")
                    if log.decisions.isEmpty {
                        Text("None yet.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(log.decisions.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    SettingsCardHeader(icon: "exclamationmark.triangle", title: "Recent errors", subtitle: "Failed paimos and gh lookups show the exit status and suggested next step. Tool output stays hidden.")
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
                    SettingsCardHeader(icon: "terminal", title: "Tools", subtitle: "Checking sign-in contacts github.com. Nuncid keeps no credentials.")
                    Text("paimos · \(tools.paimos)").font(.callout)
                    Text("Profiles · \(tools.profiles)").font(.callout)
                    HStack {
                        Text("gh · \(tools.gitHubInstalled ? signIn.status.rawValue : "Not found")").font(.callout)
                        Spacer()
                        if tools.gitHubInstalled {
                            Button("Check github.com sign-in") {
                                guard updater.developerMode, settingsWindow()?.isVisible == true else { return }
                                signIn.start()
                            }
                            .disabled(signIn.status == .checking)
                        }
                    }
                }
                .onDisappear { signIn.reset() }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
                    // Settings keeps its hosting view for the next open.
                    if let window = event.object as? NSWindow, window === settingsWindow() { signIn.reset() }
                }
                .task(id: updater.developerMode) {
#if DEBUG
                    if AutomatedWindowProbe.active {
                        tools = DeveloperToolReport(paimos: "Installed", profiles: "Two sample profiles", gitHubInstalled: true)
                        return
                    }
#endif
                    tools = await DeveloperTools.report()
                }
            }
        }
    }
}

struct UpdateSettingsPage: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        let row = updater.presentation
        SettingsPage(title: "Updates", subtitle: "Nuncid waits for you to restart or quit before installing an update.") {
            SettingsCard {
                Toggle("Download updates automatically", isOn: $updater.automaticallyDownloads)
                    .disabled(!updater.available)
                Picker(updater.automaticallyDownloads ? "Check for updates" : "Interval when enabled", selection: $updater.cadence) {
                    ForEach(UpdateSchedule.visible(developerMode: updater.developerMode)) { cadence in
                        Text(cadence.title).tag(cadence)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!updater.available)
                if updater.available {
                    Text(updater.automaticallyDownloads
                         ? "An up arrow appears in the menu bar when an update is ready."
                         : "Automatic checks are off. You can still check for updates manually.")
                        .font(.callout).settingsInstruction()
                    if updater.developerMode {
                        Text("Shorter intervals are for testing only.").font(.callout).settingsInstruction()
                    }
                }
            }
            SettingsCard {
                HStack {
                    let installed = updater.installedRelease
                    Text("Installed version")
                    Spacer()
                    VersionText(version: installed.version, scheme: installed.scheme, size: 12)
                }
                if let version = row.version {
                    HStack {
                        Text("Update version")
                        Spacer()
                        VersionText(version: version, scheme: updater.latestScheme, size: 12)
                    }
                }
                Divider()
                Label(row.status, systemImage: updater.state == .ready ? "checkmark.seal" : "arrow.down.circle")
                    .font(.headline)
                if let detail = row.detail { Text(detail).font(.callout).settingsInstruction() }
                if let attempt = row.lastAttempt, updater.state != .idle, !updater.state.busy {
                    Text(attempt).font(.callout).foregroundStyle(.secondary)
                }
                if let action = row.action {
                    Button(action.title) { updater.performAction(action) }.id(action).disabled(!updater.canAct)
                }
            }
            SettingsCard {
                Text("Update checks contact GitHub for the release feed and download. Screen contents, ticket data, and system profiles are never sent.")
                    .font(.callout).settingsInstruction()
            }
        }
    }
}
