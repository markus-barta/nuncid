#if DEBUG
import AppKit
import Carbon
import SwiftUI

@MainActor enum SettingsWindowChecks {
    static func run(_ state: AppState, checkSetupRestart: () -> Bool) async {
        guard settingsWindows().isEmpty else {
            fputs("self-test failed: settings window opened at startup\n", stderr); Darwin.exit(1)
        }
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let settingsIndex = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) else {
            fputs("self-test failed: Settings command missing\n", stderr); Darwin.exit(1)
        }
        reopen()
        guard settingsWindows().count == 1, let reopened = settingsWindows().first,
              reopened.isVisible, reopened.contentView is NSHostingView<SettingsView> else {
            fputs("self-test failed: reopening the running app must reveal Settings\n", stderr)
            Darwin.exit(1)
        }
        reopen()
        guard settingsWindows().count == 1, settingsWindows().first === reopened else {
            fputs("self-test failed: repeated reopen replaced Settings\n", stderr)
            Darwin.exit(1)
        }
        guard AppearanceCardPreview.checkStaticSource() else {
            fputs("self-test failed: Appearance did not render a static source label\n", stderr)
            Darwin.exit(1)
        }
        print("Appearance sample rendered a static source without a tracker link")
        guard MenuBarScanFeedbackController.checkLayout() else {
            fputs("self-test failed: detection feedback text or panel geometry\n", stderr)
            Darwin.exit(1)
        }
        print("Menu feedback fit all five states in both appearances with and without reduced motion")
        // Press the native control in this window only, without system events
        // or depending on macOS to expose a SwiftUI accessibility tree.
        let restore = state.popupInteractionPreferences.restorePinned
        guard let content = reopened.contentView,
              await waitForWindow({ lookupButton(in: content) != nil }),
              let lookup = lookupButton(in: content), !lookup.isHiddenOrHasHiddenAncestor,
              lookup.title == "Look Up a Ticket…", lookup.isEnabled else {
            fputs("self-test failed: Settings lookup button missing or disabled\n", stderr)
            Darwin.exit(1)
        }
        guard lookup.accessibilityPerformPress() else {
            fputs("self-test failed: Settings lookup did not accept a press\n", stderr)
            Darwin.exit(1)
        }
        guard await waitForWindow({ state.explorationDebugSnapshot()["manualLookupFocused"] as? Bool == true }) else {
            fputs("self-test failed: Settings did not focus the manual card\n", stderr)
            Darwin.exit(1)
        }
        let report = state.explorationDebugSnapshot()
        guard report["detectionEnabled"] as? Bool == false, report["active"] as? Bool == false,
              report["workers"] as? Int == 0, report["remainingTiles"] as? Int == 0,
              state.popupInteractionPreferences.restorePinned == restore, reopened.isVisible else {
            fputs("self-test failed: manual lookup from Settings changed detection, a pin or Settings\n", stderr)
            Darwin.exit(1)
        }
        state.checkProbeIsolation()
        state.finishManualProbe()
        lookup.performClick(nil)
        guard await waitForWindow({ state.explorationDebugSnapshot()["manualLookupFocused"] as? Bool == true }),
              !state.hoverScanningEnabled, state.popupInteractionPreferences.restorePinned == restore else {
            fputs("self-test failed: clicking the Settings lookup button did not reopen manual entry\n", stderr)
            Darwin.exit(1)
        }
        state.checkProbeIsolation()
        state.finishManualProbe()
        print("Settings manual lookup accessibility press and click passed")
        guard await checkDetection(state, in: content) else {
            fputs("self-test failed: Settings detection command or access boundary\n", stderr)
            Darwin.exit(1)
        }
        print("Settings detection waited for content, preserved pin and stopped while paused without a shortcut")
        guard await checkConfirmations(in: reopened) else {
            fputs("self-test failed: Settings confirmation sheets\n", stderr)
            Darwin.exit(1)
        }
        state.checkProbeIsolation()
        print("Settings browser link removal cancellation and confirmation passed")
        guard checkShortcutRecording(in: reopened) else {
            fputs("self-test failed: shortcut recording and registered commands\n", stderr)
            Darwin.exit(1)
        }
        state.checkProbeIsolation()
        print("Settings shortcut recorder command routing and keyboard checks passed")
        // Exercise delivered callbacks only. Never change secure input on a
        // developer's desktop or depend on synthetic system-wide key events.
        if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
           ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted" {
            guard EnableSecureEventInput() == noErr else {
                fputs("self-test failed: could not enter secure input\n", stderr); Darwin.exit(1)
            }
            // Balance exactly our own request, even on a failed assertion.
            let passed = IsSecureEventInputEnabled() && checkShortcutRecording(in: reopened)
            guard DisableSecureEventInput() == noErr, passed else {
                fputs("self-test failed: secure input recorder callbacks\n", stderr); Darwin.exit(1)
            }
            state.checkProbeIsolation()
            print("Settings shortcut recorder callbacks passed with secure input enabled")
        }
        // A local probe must not animate a window to another display's Dock.
        if NuncidWindowPlacement.probeScreen == nil {
            reopened.miniaturize(nil)
            guard await waitForWindow({ reopened.isMiniaturized }) else {
                fputs("self-test failed: could not minimize Settings\n", stderr); Darwin.exit(1)
            }
            reopen()
            guard await waitForWindow({ reopened.isVisible && !reopened.isMiniaturized }),
                  settingsWindows().count == 1, settingsWindows().first === reopened else {
                fputs("self-test failed: reopen did not restore minimized Settings\n", stderr); Darwin.exit(1)
            }
        }
        reopened.close()
        guard let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else { Darwin.exit(1) }
        let card = OverlayController(allowsCapture: false)
        let line = TicketLine(key: "SAMPLE-42", state: "open", title: "Synthetic", source: Tracker.ppm.rawValue)
        card.show([line], near: CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY))
        card.pin()
        reopen()
        guard reopened.isVisible, settingsWindows().count == 1, settingsWindows().first === reopened,
              card.isSticky, card.isVisible, card.selectedLine == line else {
            fputs("self-test failed: reopen with a pinned inspection\n", stderr)
            Darwin.exit(1)
        }
        card.hide()
        state.checkProbeIsolation()
        reopened.close()
        menu.performActionForItem(at: settingsIndex)
        guard settingsWindows().count == 1, let window = settingsWindows().first, window === reopened,
              window.title == "Nuncid Settings", window.isVisible,
              window.contentView is NSHostingView<SettingsView> else {
            fputs("self-test failed: settings must contain the real settings view\n", stderr); Darwin.exit(1)
        }
        window.close()
        menu.performActionForItem(at: settingsIndex)
        guard settingsWindows().count == 1, settingsWindows().first === window, window.isVisible else {
            fputs("self-test failed: reopening settings must reuse its populated window\n", stderr); Darwin.exit(1)
        }
        guard ScreenRecordingPermissionFlow(appURL: nil).checkHelperRecovery(), window.isVisible else {
            fputs("self-test failed: confirmed access did not retire the setup helper\n", stderr)
            Darwin.exit(1)
        }
        guard checkSetupRestart(), settingsWindows().count == 1, state.settingsWindow === window,
              window.contentView === content, window.isVisible, lookupButton(in: content) != nil else {
            fputs("self-test failed: competing setup restart or update navigation\n", stderr)
            Darwin.exit(1)
        }
        print("Confirmed access retired the setup panel, placement and stale restart through revocation")
        print("Setup restart retired for staged update, stale click ignored, existing Settings opened Updates")
        guard await checkSignIn(in: window) else {
            fputs("self-test failed: Developer sign-in lifetime\n", stderr)
            Darwin.exit(1)
        }
        print("Developer sign-in check stayed manual and reset on disable and close")
        print("Nuncid settings startup and reopen checks passed")
        Darwin.exit(0)
    }

    /// Exercise the real page in the existing probe window, without a CLI
    /// installation, an account or a connection to GitHub.
    private static func checkSignIn(in window: NSWindow) async -> Bool {
        let suite = "NuncidSelfTests.SignIn.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite), let content = window.contentView else { return false }
        defer { defaults.removePersistentDomain(forName: suite) }
        let updater = AppUpdater(startingUpdater: false, defaults: defaults)
        updater.developerMode = true
        let signIn = GitHubSignIn()
        let page = DeveloperSettingsPage(updater: updater, log: updater.developerLog, signIn: signIn,
                                         settingsWindow: { window }, openUpdates: {})
        let host = NSHostingView(rootView: page)
        host.frame = content.bounds
        content.addSubview(host)
        defer { host.removeFromSuperview() }
        host.layoutSubtreeIfNeeded()
        guard signIn.status == .idle else { return false }
        signIn.start { false }
        signIn.start { true }
        guard signIn.status == .checking, await waitForWindow({ signIn.status == .unverified }) else { return false }
        signIn.start { true }
        guard await waitForWindow({ signIn.status == .verified }) else { return false }
        updater.developerMode = false
        guard await waitForWindow({ signIn.status == .idle }) else { return false }
        updater.developerMode = true
        host.layoutSubtreeIfNeeded()
        signIn.start { true }
        guard await waitForWindow({ signIn.status == .verified }) else { return false }
        signIn.start {
            try? await Task.sleep(for: .seconds(2))
            return true // A late success must not restore a closed pane's result.
        }
        guard signIn.status == .checking else { return false }
        window.close()
        guard await waitForWindow({ signIn.status == .idle }) else { return false }
        await Task.yield()
        return signIn.status == .idle && updater.developerLog.errors.isEmpty
    }

    /// Deliver events to the isolated sheet only. Never edit real Settings.
    private static func checkConfirmations(in window: NSWindow) async -> Bool {
        let link = TrackerConnection(tracker: .ppm, endpoints: ["https://a.example"])
        let directory = TrackerDirectory(connections: [link], projects: [], persists: false)
        guard let linkRemoval = TrackerSetup.Removal(link, target: .link(0), in: directory),
              let profileRemoval = TrackerSetup.Removal(link, target: .profile, in: directory),
              linkRemoval.confirmation.title.contains(link.id), profileRemoval.confirmation.title.contains(link.id),
              linkRemoval.confirmation.action == "Remove Link", linkRemoval.confirmation.destructive,
              profileRemoval.confirmation.action == "Remove from Nuncid", profileRemoval.confirmation.destructive,
              SettingsConfirmation.resetDetection.action == "Restore Defaults" else { return false }
        for request in [linkRemoval.confirmation, profileRemoval.confirmation, .resetDetection,
                        ScreenRecordingPermissionFlow.removalConfirmation] {
            guard await exercise(request, in: window) else { return false }
        }
        print("Settings profile removal and detection reset confirmation checks passed")
        guard await checkApprovalPanels(), await checkLookupReview() else { return false }
        window.makeKey()
        print("Approval confirmation cancelled or accepted on Settings, helper and setup card")
        return directory.connections == [link]
    }

    /// Real review sheet with a local sink. No tracker commands or live data.
    private static func checkLookupReview() async -> Bool {
        guard let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else { return false }
        let card = OverlayController()
        let point = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
        let prefix = String(repeating: "w", count: 39) + "/" + String(repeating: "m", count: 50)
        let suffix = String(repeating: "m", count: 49)
        let first = GitHubHostConfirmation(.workflowRun(id: 62, repo: prefix + "a" + suffix))!
        let second = GitHubHostConfirmation(.workflowRun(id: 62, repo: prefix + "b" + suffix))!
        let short = GitHubHostConfirmation(.pullRequest(number: 7, repo: "example/sample-project"))!
        guard LookupAddress(short.destination, width: 276, pointSize: 12).fits(height: 38),
              !LookupAddress(first.destination, width: 276, pointSize: 12).fits(height: 38) else { return false }
        for width: CGFloat in [276, 396, 580] {
            for size: CGFloat in [12, 14, 18] {
                let address = LookupAddress(first.destination, width: width, pointSize: size)
                guard address.lines.joined() == first.destination,
                      address.text != LookupAddress(second.destination, width: width, pointSize: size).text,
                      address.lines.allSatisfy({ ($0 as NSString).size(withAttributes: [.font: address.font]).width <= width }),
                      !address.fits(height: 168) || address.lines.count <= 3 else { return false }
            }
        }
        enum Attempt: Equatable { case gitHub(CandidateSpec), retry(String) }
        var sent: [Attempt] = []
        var presented: NSAlert?
        card.onConfirmGitHub = { sent.append(.gitHub($0)) }
        card.debugOnLookupReview = { presented = $0 }
        defer { card.hide() }
        enum Test { case escape, shortcut, replace, forget, close, approve }
        func exerciseLookup(_ retry: String?) async -> Bool {
            sent = []
            let destination = retry ?? first.destination
            let action = retry == nil ? "Look up on github.com" : "Retry"
            for test in [Test.escape, .shortcut, .replace, .forget, .close, .approve] {
                presented = nil
                if let retry {
                    card.showExploration([], status: ExplorationPolicy.manualMiss(retry, problem: nil), near: point)
                    card.offerRetry(retry) { sent.append(.retry(retry)) }
                } else {
                    card.showExploration([], status: nil, near: point, gitHub: true, confirmation: first)
                }
                guard card.debugOnProbeDisplay, let review = card.debugReviewAction,
                      let submit = retry == nil ? card.debugHostAction : card.debugRetry else { return false }
                review()
                guard let alert = presented, await waitForWindow({ alert.window.isVisible }),
                      let parent = alert.window.sheetParent, parent.attachedSheet === alert.window,
                      alert.window.sharingType == parent.sharingType,
                      let field = alert.accessoryView as? NSTextField, field.window === alert.window, !field.isHiddenOrHasHiddenAncestor,
                      field.stringValue.replacingOccurrences(of: "\n", with: "") == destination,
                      field.fittingSize.height <= field.frame.height + 1,
                      alert.messageText.contains(retry == nil ? first.reference : "Retry"), alert.buttons.count == 2,
                      alert.buttons[0].title == "Cancel", alert.buttons[1].title == action,
                      alert.window.defaultButtonCell !== alert.buttons[1].cell,
                      alert.buttons[1].keyEquivalent.isEmpty else {
                    print("Missing or unreadable lookup review sheet")
                    return false
                }
                review()
                submit()
                guard sent.isEmpty, presented === alert else { return false }
                switch test {
                case .escape: SettingsConfirmation.handleEscape(in: alert.window) { sent.append(.gitHub(second.spec)) }
                case .shortcut: guard card.cancelLookupReview() else { return false }
                case .replace:
                    if let retry { card.offerRetry(retry) { sent.append(.retry("replacement")) } }
                    else { card.showGitHubConfirmation(second) }
                case .forget: card.forgetResults()
                case .close: card.hide()
                case .approve: alert.buttons[1].performClick(nil)
                }
                let expected = test == .approve ? [retry.map(Attempt.retry) ?? .gitHub(first.spec)] : []
                guard await waitForWindow({ parent.attachedSheet == nil && sent == expected }) else {
                    print("Lookup review completion failed for \(test), attached \(parent.attachedSheet != nil), lookups \(sent.count)")
                    return false
                }
                if test == .escape || test == .shortcut {
                    guard card.debugReviewAction != nil, retry == nil ? card.hasHostChoice : card.debugRetry != nil else { return false }
                } else {
                    review()
                    submit()
                    guard sent == expected, parent.attachedSheet == nil else { return false }
                }
            }
            return true
        }
        let tracker = "LONGPROJECT1-123456789 on " + String(repeating: "W", count: 64)
        let run = "Run 9223372036854775807 in " + first.repository
        for target in [tracker, run] {
            let compact = LookupAddress(target, width: 276, preferCallout: true, pointSize: 12)
            guard !compact.fits(height: 38), compact.lines.joined() == target,
                  await exerciseLookup(target) else { return false }
        }
        guard await exerciseLookup(nil) else { return false }
        print("Long Retry reviewed the full tracker and repository and rejected stale controls")
        print("Full GitHub address reviewed before approval with cancellation and stale controls blocked")
        return true
    }

    /// Use the real panel windows, but only a counter as the sheet action.
    /// Never follow System Settings or ask the OS for permission.
    private static func checkApprovalPanels() async -> Bool {
        func hasButton(_ view: NSView) -> Bool {
            if let button = view as? NSButton, button.title == "Remove old approval…" {
                return button.isEnabled && !button.isHiddenOrHasHiddenAncestor && button.window != nil
            }
            return view.subviews.contains(where: hasButton)
        }
        let flow = ScreenRecordingPermissionFlow(granted: true, appURL: nil)
        flow.record(preflightGranted: true, access: .stale)
        let request = ScreenRecordingPermissionFlow.removalConfirmation
        let helper = PermissionHelperController(flow: flow)
        guard let panel = helper.window, let content = panel.contentView else { return false }
        NuncidWindowPlacement.center(panel)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        guard await waitForWindow({ hasButton(content) }), await exercise(request, in: panel) else {
            print("Approval helper confirmation failed")
            return false
        }
        panel.orderOut(nil)
        let card = OverlayController()
        card.configurePermissionGuide(flow)
        guard let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else { return false }
        card.showExploration([], status: nil, near: CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY))
        defer { card.hide() }
        guard card.debugOnProbeDisplay, let window = card.debugPermissionWindow, let guide = window.contentView,
              await waitForWindow({ hasButton(guide) }), await exercise(request, in: window) else {
            print("Approval setup confirmation failed")
            return false
        }
        return !flow.removingApproval && flow.access == .stale
    }

    private static func exercise(_ request: SettingsConfirmation, in window: NSWindow) async -> Bool {
        var confirmations = 0
        var detection = DetectionMode()
        detection.toggle()
        enum Action { case escape, shortcut, confirm }
        for action in [Action.escape, .shortcut, .confirm] {
            guard let alert = request.present(on: window, confirm: { confirmations += 1 }),
                  await waitForWindow({ window.attachedSheet === alert.window && alert.window.isVisible }),
                  alert.messageText == request.title, alert.informativeText == request.message,
                  alert.buttons.count == 2, confirmations == 0,
                  request.present(on: window, confirm: { confirmations += 1 }) == nil else { return false }
            let accept = alert.buttons[1]
            guard accept.title == request.action, accept.hasDestructiveAction == request.destructive, accept.keyEquivalent.isEmpty,
                  alert.window.defaultButtonCell !== accept.cell else { return false }
            switch action {
            case .escape:
                guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: 0, windowNumber: alert.window.windowNumber, context: nil,
                        characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53),
                      alert.buttons[0].performKeyEquivalent(with: escape) else { return false }
            case .shortcut:
                SettingsConfirmation.handleEscape(in: alert.window) { detection.stop() }
            case .confirm:
                accept.performClick(nil)
            }
            guard await waitForWindow({ window.attachedSheet == nil && confirmations == (action == .confirm ? 1 : 0) }),
                  detection.enabled else { return false }
        }
        SettingsConfirmation.handleEscape(in: window) { detection.stop() }
        return !detection.enabled
    }

    /// Exercise the actual Settings button with in-process commands and a
    /// local sink. Never register shortcuts, type globally or start capture.
    private static func checkShortcutRecording(in window: NSWindow) -> Bool {
        func failed(_ stage: String) -> Bool {
            print("Shortcut check failed at " + stage)
            return false
        }
        func find(_ view: NSView) -> ShortcutRecorderButton? {
            if let button = view as? ShortcutRecorderButton { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let content = window.contentView, let button = find(content) else { return failed("recorder present") }
        let change = button.onChange, feedback = button.onFeedback
        let saved = button.hotKey, forbidden = button.forbiddenHotKey
        let notifications = button.windowNotifications
        button.windowNotifications = NotificationCenter()
        defer {
            button.windowNotifications = notifications
            window.makeFirstResponder(nil)
            button.onChange = change; button.onFeedback = feedback
            button.hotKey = saved; button.forbiddenHotKey = forbidden
            button.title = saved?.label ?? "Not set"
        }
        var writes: [HotKey?] = [], latest: PreferenceFeedback?
        button.onChange = { writes.append($0) }
        button.onFeedback = { latest = $0 }
        button.hotKey = .inspect; button.forbiddenHotKey = .pin
        func send(_ command: GlobalHotKeyMonitor.Command, to target: NSWindow?) -> Bool {
            ShortcutRecorderButton.consume(command, in: target, inspect: .inspect, pin: .pin)
        }
        func press(_ code: UInt16) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code)!
            button.keyDown(with: event)
        }
        guard window.makeFirstResponder(button), !send(.inspect, to: window),
              button.accessibilityPerformPress(), button.recording, !send(.inspect, to: nil),
              send(.pin, to: window), latest?.severity == .problem, button.recording,
              send(.cancel, to: window), !button.recording, !send(.cancel, to: window) else { return failed("focus and cancellation") }
        for key: UInt16 in [36, 49] {
            press(key)
            guard button.recording, send(.inspect, to: window), !button.recording, writes.isEmpty else { return failed("Return or Space") }
        }
        button.performClick(nil)
        guard button.recording, window.makeFirstResponder(nil), !button.recording,
              !send(.pin, to: window), writes.isEmpty else { return failed("resign") }
        button.performClick(nil)
        press(48)
        guard !button.recording, writes.isEmpty else { return failed("Tab") }
        // Keep simulated lifecycle notifications private to the recorder.
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            button.beginRecording()
            guard button.recording else { return failed("lifecycle recording") }
            button.windowNotifications.post(name: name, object: window)
            guard !button.recording, !send(.inspect, to: window), writes.isEmpty else { return failed("lifecycle cancellation") }
        }
        button.hotKey = .pin; button.forbiddenHotKey = .inspect
        button.beginRecording()
        guard send(.inspect, to: window), latest?.severity == .problem, button.recording,
              send(.pin, to: window), !button.recording, writes.isEmpty else { return failed("same key") }
        button.beginRecording()
        press(111) // F12
        let function = HotKey(keyCode: 111, modifiers: [], keyLabel: "F12")
        guard !button.recording, writes == [function], latest?.severity == .success else { return failed("function key") }
        button.beginRecording()
        press(51)
        guard !button.recording, writes == [function, nil], latest?.severity == .success else { return failed("clear") }
        return true
    }

    // Only the isolated Settings fixture. Capture, registration, permission
    // polling and the global target monitor stay off throughout this test.
    private static func checkDetection(_ state: AppState, in content: NSView) async -> Bool {
        func button(_ command: AppState.DetectionCommand, in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.action == #selector(AppState.performDetectionCommand(_:)),
               button.title == command.rawValue, !button.isHiddenOrHasHiddenAncestor { return button }
            for child in view.subviews {
                if let found = button(command, in: child) { return found }
            }
            return nil
        }
        func waiting(_ enabled: Bool, pinned: Bool = false) -> Bool {
            let snapshot = state.explorationDebugSnapshot()
            state.checkProbeIsolation()
            return snapshot["detectionEnabled"] as? Bool == enabled && state.hoverScanningEnabled == enabled &&
                snapshot["waitingForTarget"] as? Bool == enabled && snapshot["active"] as? Bool == false &&
                snapshot["pinned"] as? Bool == pinned && snapshot["workers"] as? Int == 0 &&
                snapshot["remainingTiles"] as? Int == 0
        }
        let flow = state.permissionFlow
        guard AutomatedWindowProbe.active else { return false }
        let previouslyAssigned = state.inspectHotKey
        defer { state.inspectHotKey = previouslyAssigned }
        state.inspectHotKey = nil
        guard state.inspectHotKey == nil, waiting(false),
              let review = button(.review, in: content), review.accessibilityPerformPress(),
              state.returnFromAccessReview(), waiting(false) else { return false }
        flow.record(preflightGranted: true, access: .ready)
        guard await waitForWindow({ button(.start, in: content) != nil }),
              let first = button(.start, in: content) else { return false }
        flow.record(preflightGranted: false, access: .missing)
        state.performDetectionCommand(first)
        guard waiting(false), await waitForWindow({ button(.review, in: content) != nil }) else { return false }
        for pinned in [false, true] {
            flow.record(preflightGranted: true, access: .ready)
            if pinned { state.performManualLookup() }
            guard await waitForWindow({ button(.start, in: content) != nil }),
                  let start = button(.start, in: content), waiting(false, pinned: pinned),
                  start.accessibilityPerformPress(), waiting(true, pinned: pinned) else { return false }
            state.performDetectionCommand(start)
            guard waiting(true, pinned: pinned), await waitForWindow({ button(.stop, in: content) != nil }),
                  let stop = button(.stop, in: content) else { return false }
            if pinned { flow.record(preflightGranted: false, access: .missing) }
            stop.performClick(nil)
            state.performDetectionCommand(stop)
            guard waiting(false, pinned: pinned), state.inspectHotKey == nil else { return false }
            if pinned { state.finishManualProbe() }
        }
        return waiting(false) && !flow.restartRequired
    }

    private static func lookupButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.action == #selector(AppState.performManualLookup) { return button }
        for child in view.subviews {
            if let button = lookupButton(in: child) { return button }
        }
        return nil
    }

    private static func settingsWindows() -> [NSWindow] {
        NSApp.windows.filter { $0.title.contains("Settings") }
    }

    // Send the system's reopen event only to this isolated process.
    private static func reopen() {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication), targetDescriptor: .currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        do { _ = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 2) }
        catch {
            fputs("self-test failed: macOS reopen event delivery\n", stderr)
            Darwin.exit(1)
        }
    }

    // The Dock animation can finish after miniaturize returns.
    private static func waitForWindow(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }
}
#endif
