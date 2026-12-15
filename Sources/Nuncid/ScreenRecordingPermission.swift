import AppKit
import Combine
import SwiftUI

@MainActor final class ScreenRecordingPermissionFlow: ObservableObject {
    @Published private(set) var granted: Bool
    @Published private(set) var access: ScreenRecordingAccess
    @Published private(set) var restartRequired = false
    @Published private(set) var restarting = false
    @Published private(set) var removingApproval = false
    @Published private(set) var verification: ScreenRecordingVerification?
    @Published var error: String?
    let appURL: URL?
    var onCaptureChange: ((Bool) -> Void)?
    private var lastDetail: ContinuousClock.Instant?
    private var consecutiveStaleSamples = 0
    private var helper: PermissionHelperController?
    private let restarter = PermissionRestarter()
    private var setupGeneration = 0
    private let updater: AppUpdater?
    private var updateObservation: AnyCancellable?
    var openUpdates: (() -> Void)?
    var canRestart: Bool { updater?.blocksSetupRestart != true }
    var needsGuidance: Bool { !granted || access == .stale || restartRequired }
    var captureAllowed: Bool { !needsGuidance }
    var blockedStatus: String {
        switch access {
        case .stale: return "Screen Recording needs to be allowed again"
        case .missing: return "Screen Recording required"
        case .ready, .unconfirmed: return "Restart to finish setup"
        }
    }
    var menuActionTitle: String {
        access == .stale ? "Allow Screen Recording Again…" : "Grant Screen Recording…"
    }

    init(granted: Bool = false, appURL: URL? = AppRelaunch.bundleURL(), updater: AppUpdater? = nil) {
        self.updater = updater
        self.granted = granted
        self.access = granted ? .unconfirmed : .missing
        self.appURL = appURL
        updateObservation = updater?.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    var targetActivity: String {
        captureAllowed ? "Detection on · Point at an ID" : pausedActivity(detectionEnabled: true)
    }

    func pausedActivity(detectionEnabled: Bool) -> String {
        guard detectionEnabled else { return "Detection off" }
        switch access {
        case .stale: return "Detection paused · Screen Recording needs to be allowed again"
        case .missing: return "Detection paused · Screen Recording required"
        case .ready, .unconfirmed: return "Detection paused · Restart to finish setup"
        }
    }

    enum Check {
        case idle, active, event, verify

        static func tick(detecting: Bool, anchors: Bool, settings: Bool) -> Self {
            detecting || anchors || settings ? .active : .idle
        }
    }

    /// The one-second preflight remains live. Only a confirmed, unchanged
    /// grant can skip asking the window server for the list of visible windows.
    @discardableResult
    func checkAccess(_ check: Check, read: ScreenSession.Read = ScreenSession.shared.read,
                     now: ContinuousClock.Instant = .now,
                     preflight: () -> Bool = CGPreflightScreenCaptureAccess,
                     windows: () -> [ScreenCaptureWindowRecord] = ScreenCaptureAccessProbe.currentWindows) -> Bool {
        guard let allowed = read.sample(preflight), read.current else { pauseChecks(); return false }
        if allowed, granted, check != .verify, let lastDetail {
            if check == .idle, access == .ready, !restartRequired, consecutiveStaleSamples == 0 { return true }
            // Wake, activation and screen changes often arrive together. A
            // burst must not turn a single stale observation into a pair.
            let elapsed = now - lastDetail
            if consecutiveStaleSamples == 1, elapsed < .milliseconds(750) { return true }
            if check == .event, !restartRequired, elapsed < .milliseconds(200) { return true }
        }
        let verdict = ScreenCaptureAccessPolicy.verdict(
            preflightGranted: allowed, windows: windows(), ownPID: ProcessInfo.processInfo.processIdentifier)
        guard read.current else { pauseChecks(); return false }
        lastDetail = allowed ? now : nil
        applyLiveVerdict(verdict, preflightGranted: allowed, confirmStaleImmediately: check == .verify)
        if check == .verify { noteVerification() }
        return true
    }

    private func clearFeedback() {
        if verification != nil { verification = nil }
        if error != nil { error = nil }
    }

    func pauseChecks() {
        clearFeedback()
        invalidateRemoval()
        lastDetail = nil
        consecutiveStaleSamples = 0
    }

    func verifyAccess() {
        error = nil
        checkAccess(.verify)
    }

    /// A background poll waits for two stale samples so one untitled window
    /// cannot pause detection or offer to remove a working grant. Verify access
    /// is an explicit check and commits the result immediately.
    func applyLiveVerdict(_ next: ScreenRecordingAccess, preflightGranted: Bool, confirmStaleImmediately: Bool) {
        let committed: ScreenRecordingAccess
        if next == .stale {
            consecutiveStaleSamples += 1
            if confirmStaleImmediately || consecutiveStaleSamples >= 2 || access == .stale {
                committed = .stale
            } else {
                committed = access == .missing ? .unconfirmed : access
            }
        } else {
            consecutiveStaleSamples = 0
            committed = next
        }
        record(preflightGranted: preflightGranted, access: committed)
    }

    func noteVerification() {
        let result: ScreenRecordingVerification?
        switch access {
        case .ready: result = .confirmed
        case .unconfirmed: result = .needAnotherWindow
        case .stale: result = .stillBlocked
        case .missing: result = nil
        }
        if verification != result { verification = result }
    }

    func record(preflightGranted: Bool, access next: ScreenRecordingAccess) {
        let previouslyAllowed = captureAllowed
        let confirmed = preflightGranted && next == .ready && (access != .ready || restartRequired)
        if granted != preflightGranted { granted = preflightGranted }
        if access != next {
            clearFeedback()
            invalidateRemoval()
            access = next
        }
        if confirmed {
            // Access may recover while a menu is open or a restart is being
            // prepared. None of those actions belongs to a later revocation.
            setupGeneration += 1
            restarter.cancelPreparation()
            if restartRequired { restartRequired = false }
            helper?.dismiss()
            helper = nil
        }
        if previouslyAllowed != captureAllowed { onCaptureChange?(captureAllowed) }
    }

    private var approvalRevision = 0
    private weak var approvalSheet: NSWindow?

    var focusedRemovalSheet: NSWindow? {
        guard let sheet = approvalSheet, sheet.isVisible, let parent = sheet.sheetParent,
              sheet.isKeyWindow || parent.isKeyWindow else { return nil }
        return sheet
    }

    func cancelRemoval(on window: NSWindow) {
        if approvalSheet?.sheetParent === window { invalidateRemoval() }
    }

    private func invalidateRemoval() {
        approvalRevision += 1
        if let sheet = approvalSheet, let parent = sheet.sheetParent {
            parent.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        }
        approvalSheet = nil
    }

    static let removalConfirmation = SettingsConfirmation(
        title: "Remove Nuncid’s Screen Recording approval?",
        message: "Only Nuncid’s approval will be removed. Add Nuncid again in System Settings and restart the app to use detection.",
        action: "Remove Approval", destructive: true)

    /// A button can outlive the sample that made it visible. Check before
    /// presenting the question and again when the user confirms.
    func prepareRemoval(read: ScreenSession.Read, preflight: @escaping () -> Bool,
                        windows: @escaping () -> [ScreenCaptureWindowRecord]) -> (() -> Bool)? {
        let stillStale = { [weak self] in
            guard let self, !removingApproval, !restarting, access == .stale,
                  checkAccess(.verify, read: read, preflight: preflight, windows: windows),
                  access == .stale, read.current else { return false }
            return true
        }
        guard stillStale() else { return nil }
        approvalRevision += 1
        let expected = approvalRevision
        return { [weak self] in
            guard let self, approvalRevision == expected else { return false }
            approvalRevision += 1
            guard stillStale() else { return false }
            removingApproval = true
            return true
        }
    }

    func noteUnchangedApproval(read: ScreenSession.Read) {
        // A recheck can replace the diagnosis while the sheet is open.
        // Leave the new instructions or confirmation visible in that case.
        guard read.current, access == .stale, !removingApproval else { return }
        error = "Approval unchanged. Verify access again."
    }

    func requestRemoval(on window: NSWindow?) {
        guard let window, window.isVisible, window.attachedSheet == nil, approvalSheet?.sheetParent == nil,
              !removingApproval, !restarting, access == .stale else { return }
#if DEBUG
        guard !AutomatedWindowProbe.active else { return }
#endif
        guard AppRelaunch.bundleURL() != nil else {
            error = "Open the installed Nuncid.app to remove its approval."
            return
        }
        error = nil
        let read = ScreenSession.shared.read
        guard let authorize = prepareRemoval(read: read, preflight: CGPreflightScreenCaptureAccess,
                                             windows: ScreenCaptureAccessProbe.currentWindows) else {
            noteUnchangedApproval(read: read)
            return
        }
        approvalSheet = Self.removalConfirmation.present(on: window) { [weak self] in
            guard let self else { return }
            guard authorize() else {
                noteUnchangedApproval(read: read)
                return
            }
            removeStaleApproval(read: read)
        }?.window
    }

    private func removeStaleApproval(read: ScreenSession.Read) {
        Task { [weak self] in
            guard let self else { return }
            guard read.current, access == .stale, !restarting else {
                removingApproval = false
                noteUnchangedApproval(read: read)
                return
            }
            let outcome = await Task.detached {
                ScreenRecordingApprovalReset.run(read: read)
            }.value
            removingApproval = false
            guard read.current else { return }
            switch outcome {
            case .cancelled:
                checkAccess(.verify, read: read)
                noteUnchangedApproval(read: read)
            case .removed:
                self.record(preflightGranted: false, access: .missing)
                self.openSystemSettings()
            case .failed:
                guard checkAccess(.verify, read: read), access == .stale else { return }
                self.openSystemSettings()
                self.error = "Couldn’t remove the old approval. In Screen Recording, select Nuncid and click the minus button."
            }
        }
    }

    var settingsAction: () -> Void {
        { [weak self, setupGeneration] in
            guard let self, self.setupGeneration == setupGeneration else { return }
            self.openSystemSettings()
        }
    }

    func openSystemSettings() {
        guard needsGuidance, !restarting, !removingApproval else { return }
        let generation = setupGeneration
        invalidateRemoval()
        error = nil
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
              NSWorkspace.shared.open(url) else {
            if setupGeneration == generation { error = "Open System Settings → Privacy & Security → Screen Recording." }
            return
        }
        guard setupGeneration == generation, needsGuidance else { return }
        showHelper()
    }

    private func showHelper() {
        settingsOpened()
        if helper == nil { helper = PermissionHelperController(flow: self) }
        helper?.show()
    }

#if DEBUG
    func checkHelperRecovery() -> Bool {
        guard AutomatedWindowProbe.active, helper == nil else { return false }
        showHelper()
        guard let panel = helper, let window = panel.window, window.isVisible, panel.isPlacing else { return false }
        defer { panel.dismiss() }
        record(preflightGranted: true, access: .unconfirmed)
        guard window.isVisible, restartRequired, needsGuidance else { return false }
        record(preflightGranted: true, access: .stale)
        guard window.isVisible, restartRequired else { return false }
        record(preflightGranted: true, access: .ready)
        return helper == nil && !window.isVisible && !panel.isPlacing && !restartRequired && captureAllowed
    }
#endif

    func settingsOpened() {
        let previouslyAllowed = captureAllowed
        clearFeedback()
        if !restartRequired { restartRequired = true }
        if previouslyAllowed { onCaptureChange?(false) }
    }

    var restartAction: () -> Void {
        { [weak self, setupGeneration] in self?.restart(for: setupGeneration) }
    }

    private func restart(for generation: Int) {
        guard generation == setupGeneration, needsGuidance, !restarting, !removingApproval else { return }
        guard canRestart else { objectWillChange.send(); return }
        invalidateRemoval()
        error = nil; restarting = true
        restarter.restart(allowed: { [weak self] in
            guard let self else { return false }
            return self.setupGeneration == generation && self.needsGuidance && self.canRestart
        }) { [weak self] message in
            guard let self else { return }
            self.restarting = false
            if self.setupGeneration == generation { self.error = message }
        }
    }
}

private struct PermissionRestartButton: View {
    @ObservedObject var flow: ScreenRecordingPermissionFlow

    var body: some View {
        Group {
            if flow.canRestart {
                Button(flow.restarting ? "Restarting…" : "Restart Nuncid", action: flow.restartAction)
            } else {
                Button("Open Updates") { flow.openUpdates?() }
                    .help("Review the update before restarting Nuncid to finish setup.")
            }
        }
        .disabled(flow.restarting || flow.removingApproval)
    }
}

/// Attach the sheet to the invoking Settings window, helper or card,
/// including a click in a nonactivating panel.
private struct ApprovalRemovalButton: NSViewRepresentable {
    @ObservedObject var flow: ScreenRecordingPermissionFlow

    final class Control: NSButton {
        weak var flow: ScreenRecordingPermissionFlow?
        @objc func request() {
            guard isEnabled, !isHiddenOrHasHiddenAncestor else { return }
            flow?.requestRemoval(on: window)
        }
    }

    func makeNSView(context: Context) -> Control {
        let button = Control(title: "Remove old approval…", target: nil, action: #selector(Control.request))
        button.bezelStyle = .rounded
        button.target = button
        return button
    }

    func updateNSView(_ button: Control, context: Context) {
        button.flow = flow
        button.title = flow.removingApproval ? "Removing…" : "Remove old approval…"
        button.isEnabled = !flow.removingApproval && !flow.restarting && flow.access == .stale
    }
}

enum LookupPrivacy {
    static let summary = "Detection scans awake displays in sections. Images and surrounding text stay on this Mac. " +
        "Read-only lookups can send ticket keys to your trackers. GitHub may receive a repository name and a pull request number or run ID."
}

struct PermissionGuideView: View {
    @ObservedObject var flow: ScreenRecordingPermissionFlow
    var onClose: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: flow.access == .stale ? 14 : 22) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(flow.access == .stale ? "Let Nuncid read your screen again" : "Let Nuncid read your screen")
                            .font(.system(size: 25, weight: .bold))
                        Text(LookupPrivacy.summary)
                            .font(.callout).settingsInstruction()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button(action: onClose) { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("Close setup")
                }
                if flow.access == .stale {
                    step(1, title: "Remove the old approval") {
                        Text("Nuncid can’t see other windows. Confirm removal below, or remove Nuncid in System Settings.")
                            .settingsInstruction()
                        HStack {
                            ApprovalRemovalButton(flow: flow).fixedSize()
                            Button("Open System Settings…", action: flow.settingsAction)
                        }
                    }
                    step(2, title: "Add this version") {
                        Text("Drag Nuncid back into Screen Recording, then turn its switch on.")
                            .settingsInstruction()
                        PermissionAppTile(appURL: flow.appURL)
                    }
                    step(3, title: "Restart Nuncid") {
                        Text(flow.canRestart ? "After restarting, verify that Nuncid can see other windows."
                             : "Review the update first. Verify access after restarting.")
                            .settingsInstruction()
                        HStack {
                            PermissionRestartButton(flow: flow)
                                .buttonStyle(.bordered).controlSize(.large)
                            Button("Verify access") { flow.verifyAccess() }
                                .buttonStyle(.bordered).controlSize(.large)
                        }
                    }
                } else {
                    step(1, title: "Open Screen Recording") {
                        Button("Open System Settings…", action: flow.settingsAction)
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    step(2, title: "Drag Nuncid into the list") {
                        Text("Drop the app into Screen Recording, then turn its switch on.")
                            .settingsInstruction()
                        PermissionAppTile(appURL: flow.appURL)
                    }
                    step(3, title: "Restart Nuncid") {
                        Text(flow.canRestart
                             ? (flow.granted ? "Access detected. Restart to finish setup." : "After enabling access, restart to apply it.")
                             : "After enabling access, review the update before restarting.")
                            .settingsInstruction()
                        PermissionRestartButton(flow: flow)
                            .buttonStyle(.bordered).controlSize(.large)
                    }
                }
                PermissionFeedback(error: flow.error, message: flow.verification?.message)
            }
            .padding(26)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func step<Content: View>(_ number: Int, title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(String(number)).font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundStyle(Color.accentColor).frame(width: 42, height: 42)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 9) {
                Text(title).font(.system(size: 18, weight: .semibold))
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct PermissionAppTile: View {
    let appURL: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false
    var body: some View {
        HStack(spacing: 12) {
            if let appURL {
                AppBundleDragSource(url: appURL).frame(height: 68)
                    .accessibilityLabel("Drag Nuncid into the Screen Recording list")
            } else {
                Text("Open the installed Nuncid.app to drag it here.").font(.callout)
            }
            Image(systemName: "arrow.up")
                .font(.system(size: 22, weight: .semibold)).foregroundStyle(Color.accentColor)
                .offset(y: pulse && !reduceMotion ? -4 : 0)
                .opacity(pulse && !reduceMotion ? 1 : 0.6)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        .onAppear { if !reduceMotion { withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true } } }
        .help("Drag the app icon into Screen Recording. You can also use + and select this app.")
    }
}

private struct AppBundleDragSource: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> AppBundleDragView { AppBundleDragView(url: url) }
    func updateNSView(_ view: AppBundleDragView, context: Context) { view.url = url }
}

final class AppBundleDragView: NSView {
    var url: URL
    init(url: URL) {
        self.url = url; super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Nuncid app — drag to Screen Recording, or press to reveal in Finder")
    }
    override func accessibilityPerformPress() -> Bool {
        NSWorkspace.shared.activateFileViewerSelecting([url]); return true
    }
    required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { }
    override func draw(_ dirtyRect: NSRect) {
        let icon = NuncidBrand.appIcon
        icon.draw(in: NSRect(x: 0, y: (bounds.height - 52) / 2, width: 52, height: 52))
        ("Nuncid.app" as NSString).draw(at: NSPoint(x: 65, y: bounds.midY + 1), withAttributes: [
            .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: NSColor.labelColor])
        let instruction = SettingsInstruction.color(
            dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
            increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        ("Drag to allow screen access" as NSString).draw(at: NSPoint(x: 65, y: bounds.midY - 20), withAttributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: instruction])
    }
    override func mouseDragged(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let location = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: location.x - 26, y: location.y - 26, width: 52, height: 52),
                              contents: NuncidBrand.appIcon)
        beginDraggingSession(with: [item], event: event, source: AppBundleDragSourceOwner.shared)
    }
}

// Confirmation can retire the entire helper during a drag. Its source
// needs no window or permission state and outlives the session.
private final class AppBundleDragSourceOwner: NSObject, NSDraggingSource {
    static let shared = AppBundleDragSourceOwner()
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

/// Prefer free space below Settings, then beside it; on smaller displays keep
/// the compact helper at the bottom without moving another app's window.
enum PermissionHelperPlacement {
    static func frame(settings: CGRect?, visible: CGRect, size: CGSize) -> CGRect {
        let size = CGSize(width: min(size.width, visible.width), height: min(size.height, visible.height))
        var origin = CGPoint(x: visible.midX - size.width / 2, y: visible.minY + 12)
        if let settings {
            if settings.minY - visible.minY >= size.height + 16 {
                origin = CGPoint(x: settings.midX - size.width / 2, y: settings.minY - size.height - 12)
            } else if visible.maxX - settings.maxX >= size.width + 16 {
                origin = CGPoint(x: settings.maxX + 12, y: settings.minY)
            } else if settings.minX - visible.minX >= size.width + 16 {
                origin = CGPoint(x: settings.minX - size.width - 12, y: settings.minY)
            }
        }
        return CGRect(origin: CGPoint(x: min(max(origin.x, visible.minX), visible.maxX - size.width),
                                      y: min(max(origin.y, visible.minY), visible.maxY - size.height)), size: size)
    }
}

@MainActor final class PermissionHelperController: NSWindowController {
    private let flow: ScreenRecordingPermissionFlow
    private var placementTimer: Timer?
    init(flow: ScreenRecordingPermissionFlow) {
        self.flow = flow
        let height: CGFloat = flow.access == .stale ? 230 : 192
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 450, height: height),
                            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Allow Nuncid"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: PermissionHelperView(flow: flow))
        super.init(window: panel)
    }
    required init?(coder: NSCoder) { nil }
    func show() {
        if flow.access == .stale, var frame = window?.frame, frame.height < 220 {
            frame.origin.y -= 230 - frame.height
            frame.size.height = 230
            window?.setFrame(frame, display: false)
        }
        place()
        window?.orderFrontRegardless()
        placementTimer?.invalidate()
        // Settings opens asynchronously. Follow its initial layout, then leave
        // the helper where the user puts it instead of chasing every movement.
        var attempts = 0
        placementTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard timer.isValid, let self, self.window?.isVisible == true else { timer.invalidate(); return }
                self.place(); attempts += 1
                if attempts >= 5 { timer.invalidate() }
            }
        }
    }
#if DEBUG
    var isPlacing: Bool { placementTimer?.isValid == true }
#endif
    func dismiss() {
        placementTimer?.invalidate()
        placementTimer = nil
        window?.orderOut(nil)
    }
    private func place() {
        guard let window else { return }
#if DEBUG
        if AutomatedWindowProbe.active {
            NuncidWindowPlacement.center(window)
            return
        }
#endif
        guard ScreenSession.shared.available else { return }
        let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first?.processIdentifier
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let bounds = entries.first { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }?[kCGWindowBounds as String] as? [String: Any]
        let quartz = bounds.flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let settings = quartz.map { CGRect(x: $0.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - $0.maxY, width: $0.width, height: $0.height) }
        guard let screen = NSScreen.screens.first(where: { screen in settings.map { $0.intersects(screen.frame) } == true }) else {
            if let visible = NSScreen.main?.visibleFrame { window.setFrame(PermissionHelperPlacement.frame(settings: nil, visible: visible, size: window.frame.size), display: true) }
            return
        }
        window.setFrame(PermissionHelperPlacement.frame(settings: settings, visible: screen.visibleFrame, size: window.frame.size), display: true)
    }
}

private struct PermissionHelperView: View {
    @ObservedObject var flow: ScreenRecordingPermissionFlow
    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 10) {
            Text(flow.access == .stale ? "Remove Nuncid, then drag it back in" : "Drag Nuncid into Screen Recording").font(.headline)
            PermissionAppTile(appURL: flow.appURL)
            if flow.access == .stale {
                Text(flow.canRestart ? "After adding Nuncid again, turn its switch on and restart."
                     : "Turn Nuncid on and review the update before restarting.")
                    .font(.callout).settingsInstruction()
            }
            HStack {
                if flow.access == .stale {
                    ApprovalRemovalButton(flow: flow).fixedSize()
                } else {
                    Text(flow.canRestart ? "Turn its switch on, then restart." : "Turn it on, then review the update.")
                        .font(.callout).settingsInstruction()
                }
                Spacer()
                PermissionRestartButton(flow: flow)
            }
            PermissionFeedback(error: flow.error)
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct PermissionFeedback: View {
    let error: String?
    var message: String?

    var body: some View {
        Group {
            if let error {
                Label {
                    Text(error)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            } else if let message {
                Text(message)
            }
        }
        .font(.callout).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
    }
}

struct PermissionPrivacyStatus: View {
    @ObservedObject var flow: ScreenRecordingPermissionFlow
    @ScaledMetric(relativeTo: .callout) private var detailHeight: CGFloat = 32
    private var icon: (name: String, color: Color) {
        if flow.needsGuidance { return ("exclamationmark.shield.fill", .orange) }
        if flow.access == .ready { return ("checkmark.shield.fill", .green) }
        return ("shield", .secondary)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon.name)
                .font(.system(size: 34)).symbolRenderingMode(.hierarchical)
                .foregroundStyle(icon.color)
            VStack(alignment: .leading, spacing: 8) {
                Text(ScreenRecordingAccessCopy.settingsTitle(access: flow.access, restartRequired: flow.restartRequired))
                    .font(.headline)
                // Replace the hint in place. Allow two lines before moving the actions.
                let detail = ScreenRecordingAccessCopy.settingsDetail(access: flow.access,
                                                                      restartRequired: flow.restartRequired,
                                                                      verification: flow.verification)
                PermissionFeedback(error: flow.error, message: detail)
                    .frame(minHeight: detailHeight, alignment: .leading)
                HStack {
                    if flow.access != .missing {
                        Button("Verify access") { flow.verifyAccess() }
                            .help("Check whether Nuncid can see other windows, not only the Screen Recording switch.")
                    }
                    if flow.needsGuidance {
                        Button("Open System Settings…", action: flow.settingsAction)
                        if flow.restartRequired {
                            PermissionRestartButton(flow: flow)
                        }
                    }
                }
                // The four actions together exceed the available width.
                // Keep the destructive option separate from the checks.
                if flow.access == .stale {
                    ApprovalRemovalButton(flow: flow).fixedSize()
                }
            }
        }
    }
}
