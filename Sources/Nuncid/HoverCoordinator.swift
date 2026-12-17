import AppKit
import CoreGraphics
import Foundation

struct LookupSourceSnapshot: Equatable {
    let processIdentifier: pid_t
    let windowIdentifier: CGWindowID?
    let windowBounds: CGRect?
    let windowTitle: String?

#if DEBUG
    @MainActor private(set) static var captureCount = 0
#endif
    @MainActor static func capture() -> LookupSourceSnapshot? {
#if DEBUG
        captureCount += 1
#endif
        guard ScreenSession.shared.available, let application = NSWorkspace.shared.frontmostApplication else { return nil }
        let processIdentifier = application.processIdentifier
        let window = windowInfo(for: processIdentifier)
        return LookupSourceSnapshot(
            processIdentifier: processIdentifier,
            windowIdentifier: (window?[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
            windowBounds: window.flatMap(windowBounds(from:)),
            windowTitle: (window?[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    private static func windowInfo(for processIdentifier: pid_t) -> [String: Any]? {
        (CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]])?.first {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == processIdentifier
                && ($0[kCGWindowLayer as String] as? Int) == 0
        }
    }

    private static func windowBounds(from info: [String: Any]) -> CGRect? {
        guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
              let x = bounds["X"] as? NSNumber,
              let y = bounds["Y"] as? NSNumber,
              let width = bounds["Width"] as? NSNumber,
              let height = bounds["Height"] as? NSNumber else { return nil }
        return CGRect(
            x: x.doubleValue,
            y: y.doubleValue,
            width: width.doubleValue,
            height: height.doubleValue
        )
    }
}

enum LookupSourceLifecyclePolicy {
    static let validationInterval: TimeInterval = 0.25
}

/// Permission changes must still reach Settings while detection is off.
/// While capture is blocked, only a pin restoring its scroll opacity needs
/// the fast timer. Normal detection can resume on grant without a new toggle.
@MainActor private final class InspectionTimers {
    private(set) var permission: Timer?
    private(set) var pointer: Timer?

    func startPermissionChecks(_ check: @escaping @MainActor () -> Void) {
        guard permission == nil else { return }
        permission = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { check() }
        }
    }

    func updatePointer(detection: DetectionMode, canDetect: Bool, pinned: Bool, anchors: Bool, fading: Bool,
                       paused: Bool = false, tick: @escaping @MainActor () -> Void) {
        let tracking = canDetect && (detection.enabled || (pinned && anchors))
        guard !paused, tracking || (pinned && fading) else {
            pointer?.invalidate()
            pointer = nil
            return
        }
        guard pointer == nil else { return }
        pointer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { tick() }
        }
    }

    deinit {
        permission?.invalidate()
        pointer?.invalidate()
    }
}

/// AppKit reads this when building the menu. A more recent detection or
/// permission status must survive cancellation, even if its text happens
/// to equal a title, prompt or pending lookup.
@MainActor final class InspectionActivity {
    private enum Owner { case status, entry, selection, forgetting }
    private var owner = Owner.status
    private(set) var text = "Ready"

    func status(_ value: String) {
        owner = .status
        text = value
    }

    func beginForgetting() {
        owner = .forgetting
        text = "Clearing titles and context…"
    }

    func finishForgetting(success: Bool) {
        guard owner == .forgetting else { return }
        status(success ? "Titles and context cleared" : "Couldn’t clear titles and context. Retry in Privacy.")
    }

    func entry(_ value: String) {
        owner = .entry
        text = value
    }

    func selected(_ line: TicketLine?) {
        owner = .selection
        text = line?.title ?? "Ready"
    }

    func cancelEntry(returningTo line: TicketLine?) {
        if owner == .entry { selected(line) }
    }

    func selectionChanged(to line: TicketLine) {
        if owner == .selection { selected(line) }
    }
}

@MainActor final class HoverCoordinator {
    private weak var appState: AppState?
    private let ocr = ScreenOCR()
    private let resolver: TicketResolver
    private let evidencePlanner = TicketEvidencePlanner()
    private let overlay: OverlayController
    private lazy var exploration = ExplorationSession(ocr: ocr, resolver: resolver, planner: evidencePlanner, overlay: overlay)
    private var detection = DetectionMode()
    private var detectionOrigin = NSEvent.mouseLocation
    private let timers = InspectionTimers()
    private var screenObserver: ScreenSessionObserver?
    private var screenPaused = false
    private var needsLaunchRefresh = true
    private let entryDefaults: UserDefaults
    private let activity: InspectionActivity
    private var editState = PinnedEditState() {
        didSet {
            // Deleting the last digit can reveal a pending project. Losing
            // focus can discard it without changing the visible draft.
            if editState.appliedProject != oldValue.appliedProject { overlay.refreshManualEntry() }
        }
    }
    private var editTask: Task<Void, Never>?
    private var previewedProject: TrackerDirectory.ProjectPreview?
    private var previewedNumber: NumberPreview?
    private var entryPause: @MainActor (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    private var directGeneration = 0
    private var menuTargetSelection: MenuBarTargetSelection?
    private var menuTargetClickMonitor: Any?
    private var menuTargetGeneration = 0
    init(appState: AppState) {
        entryDefaults = .standard
        activity = appState.menuActivity
        self.appState = appState
        resolver = TicketResolver()
        overlay = OverlayController()
        overlay.configurePermissionGuide(appState.permissionFlow)
        overlay.onClose = { [weak self] in self?.closePinned() }
        overlay.onInput = { [weak self] event in self?.handleInput(event) }
        connectNavigation()
        exploration.onPauseRequested = { [weak self] reason in self?.pauseScreen(reason) }
        overlay.onScrollActivityChange = { [weak self] in self?.updatePointerTimer() }
        overlay.onPinStateChange = { [weak self] pinned in
            guard let self else { return }
            self.updatePointerTimer(pinned: pinned)
            guard var preferences = self.appState?.popupInteractionPreferences,
                  preferences.restorePinned != pinned else { return }
            preferences.restorePinned = pinned
            self.appState?.popupInteractionPreferences = preferences
        }
        overlay.onPresentationPreferencesChange = { [weak self] preferences in
            guard let self, self.appState?.presentationPreferences != preferences else { return }
            self.appState?.presentationPreferences = preferences
        }
    }

    private func connectNavigation() {
        overlay.onTogglePin = { [weak self] in self?.togglePinFromOverlay() }
        overlay.onLeaveInput = { [weak self] in self?.leaveInput() }
        overlay.onPauseDraft = { [weak self] in self?.pauseDraft() }
        // A pending or verified key can remain in the header without a draft.
        overlay.acceptsEntrySpace = { [weak self] in self?.editState.hasInput == true }
        overlay.onConfirmGitHub = { [weak self] spec in
            guard let self else { return }
            exploration.holdPresentation()
            directGeneration += 1
            resetEditing()
            resolveGitHub(spec)
        }
        overlay.onCycleProject = { [weak self] direction in self?.cycleProject(direction) }
        overlay.manualEntryState = { [weak self] in
            guard let self else { return (.none, nil) }
            let context = overlay.hasGitHubDraft ? nil : currentContext
            let project = overlay.hasGitHubDraft ? nil : projectForNumber(in: context)
            // Even with detection off, a suspended scan keeps its results.
            if exploration.isActive { return (.all, project) }
            guard context?.number != nil, ProjectDescriptor.known.contains(where: { $0.isSelectable }) else { return (.none, project) }
            return (.projects, project)
        }
        exploration.onStateChange = { [weak self] _, found, activity in
            self?.publishDetectionState(found: found, activity: activity)
        }
        overlay.onSelectionChange = { [weak self] line in
            self?.syncSelectionContext()
            self?.activity.selectionChanged(to: line)
        }
        overlay.onExternalContentMayMove = { [weak self] in
            self?.exploration.externalContentMayMove()
        }
        overlay.onExploreNavigation = { [weak self] direction, includeMisses in
            guard let self else { return false }
            directGeneration += 1
            resetEditing()
            // Even when there is no other result, the cancelled key must
            // disappear immediately, before the queued navigation animation.
            overlay.clearUnconfirmedInput()
            overlay.dismissMiss()
            return exploration.navigate(direction, includeMisses: includeMisses)
        }
        exploration.onSelectionClaimed = { [weak self] in
            guard let self else { return }
            directGeneration += 1; resetEditing()
        }
    }

#if DEBUG
    var hasActiveTimers: Bool { timers.permission != nil || timers.pointer != nil }
    func checkUnscopedNumber() {
        guard AutomatedWindowProbe.active, currentContext == nil else { Darwin.exit(1) }
        handleInput(.paste("42"))
        guard editTask == nil, !overlay.isChoosingTracker, overlay.debugGuidance == .project else { Darwin.exit(1) }
    }

    func captureManualLookup(to url: URL) {
        guard overlay.debugOnProbeDisplay, overlay.isActive, !overlay.debugPermissionGuideVisible else { Darwin.exit(1) }
        if CommandLine.arguments.contains("-pinnedProject") {
            guard let project = projectForNumber(in: currentContext),
                  overlay.debugVisibleStatus == "Numbers use \(project)" else { Darwin.exit(1) }
        }
        overlay.captureProbe(to: url)
    }
#endif

    func start() {
#if DEBUG
        // Do not start profile discovery, permission polling, or pin restoration.
        guard !AutomatedWindowProbe.active else { return }
#endif
        appState?.permissionFlow.onCaptureChange = { [weak self] allowed in
            self?.captureAccessChanged(allowed)
        }
        screenObserver = ScreenSessionObserver(session: .shared) { [weak self] pause in
            if pause { self?.pauseScreen() } else { self?.checkPermission() }
        }
        checkPermission()
        timers.startPermissionChecks { [weak self] in self?.checkPermission(periodic: true) }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
#if DEBUG
            if NuncidWindowPlacement.probeScreen != nil { return }
#endif
            self.overlay.restorePinnedIfNeeded()
            self.updatePointerTimer()
        }
    }

#if DEBUG
    var debugOverlay: OverlayController { overlay }
    var debugExploration: ExplorationSession { exploration }
    var debugDetectionEnabled: Bool { detection.enabled }
    var debugEntryPending: Bool { editTask != nil || editState.hasInput }
    func debugInput(_ event: PinnedInputEvent) { handleInput(event) }

    init(testResolver: TicketResolver, defaults: UserDefaults, screen: ScreenSession? = nil) {
        entryDefaults = defaults
        activity = InspectionActivity()
        resolver = testResolver
        overlay = OverlayController(allowsCapture: false, windowDefaults: defaults)
        if let screen {
            exploration = ExplorationSession(ocr: ocr, resolver: resolver, planner: evidencePlanner, overlay: overlay, screen: screen)
        }
        // These scenarios explicitly exercise result navigation, independent
        // of both a fresh install and the test runner's saved view.
        overlay.debugSetBrowsing(true)
        connectNavigation()
    }

    /// Two launches with the same isolated suite. No live tracker reads,
    /// restoration of real pins, or writes to the app's preferences.
    static func checkPinnedRecall(id: UUID, reopening: Bool) async -> [String] {
        let suite = "NuncidSelfTests.Pin.\(id.uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["missing pin fixture"] }
        var keepForReopen = false
        defer { if !keepForReopen { defaults.removePersistentDomain(forName: suite) } }
        let verified = PinnedTicketContext(project: "SAMPLE", number: 42)
        func saved() -> PinnedTicketContext? { .load(defaults: defaults) }
        actor Reads {
            var sent: [CandidateSpec] = []
            func read(_ spec: CandidateSpec) -> TicketLine? {
                sent.append(spec)
                guard spec == .issue(tracker: .ppm, key: "SAMPLE-42") else { return nil }
                return TicketLine(key: "SAMPLE-42", state: "open", title: "Verified", source: "ppm")
            }
        }
        let reads = Reads()
        let coordinator = HoverCoordinator(testResolver: TicketResolver(lookupForTesting: { await reads.read($0) }),
                                            defaults: defaults)
        if reopening {
            return saved() == verified && verified.verifiedTracker(defaults: defaults) == .ppm &&
                coordinator.currentContext == verified &&
                coordinator.overlay.missedIssue == nil ? [] : ["pin did not survive a fresh launch"]
        }
        guard let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else { return ["missing pin display"] }
        let center = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
        let shared = TrackerDirectory.shared
        let savedCatalog = (shared.connections, shared.projects)
        defer { shared.replace(connections: savedCatalog.0, projects: savedCatalog.1, persist: false) }
        let projects = [ProjectDescriptor(key: "SAMPLE", name: "Synthetic", aliases: [], tracker: .ppm),
                        ProjectDescriptor(key: "OTHER", name: "Other", aliases: [], tracker: .pma)]
        shared.replace(connections: TrackerConnection.defaults, projects: projects, persist: false)
        let overlay = coordinator.overlay
        overlay.showExploration([], status: "Ready", near: center)
        defer { overlay.hide() }
        let defaultOwner = ProjectDescriptor(key: "PAI", name: "Synthetic", aliases: [], tracker: .ppm)
        for connections in [[TrackerConnection.defaults[1]], TrackerConnection.defaults] {
            shared.replace(connections: connections, projects: projects + [defaultOwner], persist: false)
            for forgotten in [false, true] {
                if forgotten {
                    verified.persist(defaults: defaults)
                    guard LearnedContextStore.clear(defaults: defaults) else { return ["failed to clear synthetic pin"] }
                }
                for event in [PinnedInputEvent.paste("78"), .digits("7"), .digits("8"), .submit] {
                    coordinator.handleInput(event)
                    guard overlay.debugGuidance == .project, coordinator.currentContext == nil, saved() == nil,
                          !overlay.isChoosingTracker, coordinator.editTask == nil, await reads.sent.isEmpty else {
                        return ["a fresh or forgotten number supplied its own project"]
                    }
                }
                overlay.dismissGuidance()
            }
        }
        // A stored project is not permission to guess its missing owner.
        verified.persist(defaults: defaults)
        shared.replace(connections: [TrackerConnection.defaults[1]], projects: projects, persist: false)
        coordinator.handleInput(.paste("81"))
        guard let unverified = overlay.debugChoice, unverified.key == "SAMPLE-81", unverified.options == [.pma],
              !unverified.verified, unverified.highlighted == nil, coordinator.editTask == nil, await reads.sent.isEmpty else {
            return ["a bare number used an unrelated sole tracker without confirmation"]
        }
        overlay.cancelTrackerChoice()
        guard LearnedContextStore.clear(defaults: defaults) else { return ["failed to clear test context"] }
        shared.replace(connections: TrackerConnection.defaults, projects: projects, persist: false)
        coordinator.handleInput(.letters("sample"))
        coordinator.handleInput(.submit)
        guard saved() == .init(project: "SAMPLE", number: nil), await reads.sent.isEmpty else {
            return ["standalone project selection must not require a lookup"]
        }
        coordinator.handleInput(.digits("42"))
        coordinator.handleInput(.submit)
        await coordinator.editTask?.value
        guard saved() == verified, overlay.selectedLine?.key == "SAMPLE-42" else { return ["missing confirmed pin"] }
        coordinator.handleInput(.paste("OTHER-43"))
        guard let cancelled = coordinator.editTask, saved() == verified else { return ["saved an unfinished lookup"] }
        overlay.advanceCaptureProbe()
        await cancelled.value
        guard cancelled.isCancelled, saved() == verified, await reads.sent.count == 1 else {
            return ["abandoned request changed the pin"]
        }
        // The URL explicitly targets ppm. Discovery lists only pma for OTHER.
        coordinator.handleInput(.paste("https://pm.barta.cm/issues/OTHER-44"))
        await coordinator.editTask?.value
        guard saved() == verified, coordinator.currentContext == .init(project: "OTHER", number: 44),
              overlay.missedIssue?.tracker == .ppm else { return ["a miss must stay on the card only"] }
        coordinator.handleInput(.letters("sam"))
        coordinator.handleInput(.escape)
        guard saved() == verified else { return ["Escape persisted a missed project"] }
        coordinator.handleInput(.paste("45"))
        guard let choice = overlay.debugChoice, choice.options == [.pma], choice.highlighted == nil,
              choice.key == "OTHER-45", await reads.sent.count == 2 else {
            return ["a new sole owner needs confirmation before sending a number"]
        }
        coordinator.cycleProject(1)
        guard overlay.debugChoice?.id == choice.id, coordinator.editTask == nil else {
            return ["project navigation must remain disabled while confirming a tracker"]
        }
        coordinator.leaveInput()
        coordinator.handleInput(.paste("46"))
        guard overlay.debugChoice?.key == "OTHER-46", overlay.debugChoice?.options == [.pma],
              coordinator.editTask == nil, await reads.sent.count == 2 else {
            return ["pasting over a tracker change fell back to the saved pin"]
        }
        choice.answer(choice.id, .pma)
        guard overlay.debugChoiceKey(53), overlay.missedIssue?.number == 44,
              coordinator.editState.appliedProject == nil, saved() == verified else {
            return ["cancelling the choice must restore the correctable miss"]
        }
        coordinator.handleInput(.paste("45"))
        guard let retry = overlay.debugChoice, retry.key == "OTHER-45" else {
            return ["missing tracker confirmation after returning to the miss"]
        }
        // Discovery changed the owners while the prompt was open.
        let added = ProjectDescriptor(key: "OTHER", name: "Synthetic", aliases: [], tracker: .ppm)
        shared.replace(connections: TrackerConnection.defaults, projects: projects + [added], persist: false)
        retry.answer(retry.id, .pma)
        guard coordinator.editTask == nil, overlay.debugChoice == nil, saved() == verified,
              coordinator.currentContext == .init(project: "OTHER", number: 45),
              overlay.debugVisibleStatus?.hasPrefix("Trackers changed") == true else {
            return ["a stale choice must retain the displayed key without sending it"]
        }
        coordinator.handleInput(.paste("46"))
        guard overlay.debugChoice?.key == "OTHER-46", coordinator.editTask == nil,
              await reads.sent.count == 2 else { return ["stale tracker correction fell back to the hidden pin"] }
        coordinator.handleInput(.escape)
        shared.replace(connections: TrackerConnection.defaults, projects: projects, persist: false)
        coordinator.handleInput(.digits("45"))
        guard overlay.debugInput == "OTHER-45" else { return ["typed correction used a hidden project"] }
        coordinator.handleInput(.submit)
        guard let fresh = overlay.debugChoice, fresh.key == "OTHER-45", fresh.options == [.pma],
              coordinator.editTask == nil, await reads.sent.count == 2 else {
            return ["a stale tracker correction must reconfirm the sole destination"]
        }
        fresh.answer(fresh.id, .pma)
        await coordinator.editTask?.value
        guard await reads.sent.last == .issue(tracker: .pma, key: "OTHER-45"),
              saved() == verified, overlay.missedIssue?.number == 45 else { return ["missing confirmed re-route"] }
        coordinator.cycleProject(1)
        await coordinator.editTask?.value
        guard await reads.sent.last == .issue(tracker: .ppm, key: "SAMPLE-45"),
              saved() == verified, overlay.missedIssue?.tracker == .ppm else {
            return ["project navigation lost the missed ticket number"]
        }
        for reference in ["https://github.com/example/demo/pull/42", "https://github.com/example/demo/actions/runs/43"] {
            coordinator.handleInput(.paste(reference))
            await coordinator.editTask?.value
            guard overlay.debugInput == nil, overlay.debugVisibleStatus?.hasPrefix("No verified match") == true,
                  overlay.missedIssue == nil, saved() == verified else { return ["completed GitHub miss left stale progress"] }
        }
        coordinator.handleInput(.paste("OTHER-47"))
        await coordinator.editTask?.value
        overlay.advanceCaptureProbe()
        guard overlay.missedIssue == nil, coordinator.currentContext == verified else {
            return ["abandoning a miss retained an unverified key"]
        }
        coordinator.handleInput(.paste("OTHER-46"))
        await coordinator.editTask?.value
        guard overlay.missedIssue?.number == 46 else { return ["missing final correction context"] }
        coordinator.endExploration()
        guard overlay.missedIssue == nil, coordinator.currentContext == verified, saved() == verified else {
            return ["closing the card retained an unsuccessful lookup"]
        }
        keepForReopen = true
        return []
    }

    static func checkManualPrivacy() async -> [String] {
        let suite = "NuncidSelfTests.Manual.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite),
              let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else {
            return ["manual privacy fixture unavailable"]
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = Data([0, 7, 9])
        defaults.set(history, forKey: "applicationResolutionHistoryV1")
        let project = ProjectDescriptor(key: "SAMPLE", name: "Synthetic", aliases: [], tracker: .pma)
        let extra = Tracker(rawValue: "local-demo")!
        let connections = TrackerConnection.defaults + [TrackerConnection(tracker: extra, endpoints: ["https://demo.example/team"])]
        let directory = TrackerDirectory(connections: connections, projects: [project], persists: false)
        let ticket = TicketLine(key: "SAMPLE-42", state: "open", title: "Synthetic", source: Tracker.pma.rawValue)
        let another = TicketLine(key: "OTHER-43", state: "open", title: "Synthetic", source: extra.rawValue)
        let resolver = TicketResolver(lookupForTesting: { spec in
            if spec == .issue(tracker: .pma, key: ticket.key) { return ticket }
            return spec == .issue(tracker: extra, key: another.key) ? another : nil
        }, cacheSuiteForTesting: suite)
        let coordinator = HoverCoordinator(testResolver: resolver, defaults: defaults)
        let center = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
        coordinator.overlay.showExploration([], status: "Manual entry", near: center)
        defer { coordinator.overlay.hide() }
        let before = LookupSourceSnapshot.captureCount
        coordinator.resolveDirect(project: project.key, number: 42, directory: directory)
        await coordinator.editTask?.value
        guard coordinator.overlay.selectedLine == ticket, LookupSourceSnapshot.captureCount == before,
              defaults.data(forKey: "applicationResolutionHistoryV1") == history else {
            return ["manual entry must resolve without window metadata or per-app history"]
        }
        guard PinnedTicketContext.load(defaults: defaults)?.verifiedTracker(defaults: defaults) == .pma,
              PinnedTicketContext.load(defaults: defaults) == .init(project: project.key, number: 42),
              ["lastPPMProject", "lastPMAProject", "lastAdditionalProjects"].allSatisfy({
                  defaults.object(forKey: $0) == nil
              }) else { return ["manual entry must remember the pin and route without per-profile history"] }

        let oldProjects = [extra.rawValue: "PREVIOUS", "another": "OLD"]
        defaults.set(oldProjects, forKey: "lastAdditionalProjects")
        defaults.set("FIRST", forKey: "lastPPMProject")
        defaults.set("SECOND", forKey: "lastPMAProject")
        coordinator.resolveDirect(project: "OTHER", number: 43, explicitTracker: extra, directory: directory)
        await coordinator.editTask?.value
        guard coordinator.overlay.selectedLine == another, LookupSourceSnapshot.captureCount == before,
              PinnedTicketContext.load(defaults: defaults) == .init(project: "OTHER", number: 43),
              ResolutionContext.load(defaults: defaults) == ResolutionContext(lastSeenTracker: extra,
                  ppmProject: "FIRST", pmaProject: "SECOND", additionalProjects: oldProjects),
              defaults.data(forKey: "applicationResolutionHistoryV1") == history else {
            return ["a verified profile choice must preserve existing history without updating it"]
        }

        // A callback queued before Clear notes must stay retired. Release it
        // only after a new observation, without sleep-based ordering.
        defaults.set(true, forKey: DeveloperMode.key)
        let notes = DeveloperLog(defaults: defaults)
        guard let old = DeveloperObservation(defaults: defaults), var pending = notes.batch(for: old) else {
            return ["missing opt-in note fixture"]
        }
        pending.record(token: "SAMPLE-1", reason: "Synthetic", used: true)
        let (barrier, release) = AsyncStream<Void>.makeStream()
        let late = Task { @MainActor [pending] in
            for await _ in barrier {}
            notes.publish(pending)
            notes.recordCacheMismatches(1, observed: old)
            notes.recordError(LookupFailure(tool: .gh, status: 1, signalled: false, timedOut: false, stderr: Data()), observed: old)
        }
        notes.clear()
        guard let fresh = DeveloperObservation(defaults: defaults), var next = notes.batch(for: fresh) else {
            release.finish()
            return ["new observations should be accepted after clearing"]
        }
        next.record(token: "SAMPLE-2", reason: "Synthetic", used: true)
        notes.publish(next)
        release.finish()
        await late.value
        guard notes.decisions == ["SAMPLE-2 · used · Synthetic"], notes.errors.isEmpty else {
            return ["late diagnostics repopulated cleared notes"]
        }

        // Exercise the same save and clear actions as the Trackers pane.
        defaults.set(Data([1]), forKey: "resolutionCacheV1")
        var clearing: Task<Bool, Never>?
        var settings = TrackerSetup(connections: directory.connections)
        if let candidate = settings.connections.last?.addingEndpoint("https://DEMO.example:443/team//") {
            settings.connections[settings.connections.count - 1] = candidate
            settings.apply(to: directory) { clearing = coordinator.clearCache(defaults: defaults, notes: notes) }
        }
        guard clearing == nil, directory.connections == connections, !notes.decisions.isEmpty,
              coordinator.overlay.isVisible, coordinator.overlay.selectedLine == another,
              PinnedTicketContext.load(defaults: defaults) == .init(project: "OTHER", number: 43) else {
            return ["a duplicate address cleared the card, notes or saved context"]
        }
        print("Duplicate address preserved the card, notes and saved context")
        TrackerSetup(connections: []).apply(to: directory) {
            clearing = coordinator.clearCache(defaults: defaults, notes: notes)
        }
        guard await clearing?.value == true else { return ["tracker clear failed"] }
        guard notes.decisions.isEmpty, notes.batch(for: fresh) == nil, directory.connections.isEmpty,
              !coordinator.overlay.isVisible, coordinator.overlay.selectedLine == nil,
              coordinator.activity.text == "Ready",
              ["resolutionCacheV1", "applicationResolutionHistoryV1", "lastSeenTracker", "lastPMAProject",
               "lastPPMProject", "lastAdditionalProjects", "pinnedProject", "pinnedNumber"].allSatisfy({ defaults.object(forKey: $0) == nil }) else {
            return ["changing trackers must clear cached titles, hints and old per-app history"]
        }
        guard let afterEdit = DeveloperObservation(defaults: defaults) else { return ["developer mode changed"] }
        notes.recordCacheMismatches(2, observed: afterEdit)
        guard notes.errors.count == 1 else { return ["fresh errors unavailable after profile edit"] }
        guard await coordinator.clearCache(defaults: defaults, notes: notes).value else { return ["Forget failed"] }
        guard notes.errors.isEmpty, notes.batch(for: afterEdit) == nil else { return ["Forget retained notes"] }
        let gitHubFailures = await checkGitHubInput(near: center)
        guard gitHubFailures.isEmpty else { return gitHubFailures }
        let manualFailures = await checkManualLookup()
        guard manualFailures.isEmpty else { return manualFailures }
        let refreshFailures = await checkProjectRefresh(near: center)
        guard refreshFailures.isEmpty else { return refreshFailures }
        let singleFailures = await checkSingleManualResult(near: center)
        guard singleFailures.isEmpty else { return singleFailures }
        let navigationFailures = await checkEntryCancellation(near: center, defaults: defaults)
        guard navigationFailures.isEmpty else { return navigationFailures }
        let escapeFailures = await checkTicketEscape(near: center, defaults: defaults)
        guard escapeFailures.isEmpty else { return escapeFailures }
        let pasteFailures = await checkPaste(near: center, defaults: defaults)
        guard pasteFailures.isEmpty else { return pasteFailures }
        return await checkManualRetry(near: center, defaults: defaults)
    }

    private static func checkGitHubInput(near center: CGPoint) async -> [String] {
        let suite = "NuncidSelfTests.GitHubInput.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["missing GitHub input fixture"] }
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = TrackerDirectory.shared
        let saved = (directory.connections, directory.projects)
        defer { directory.replace(connections: saved.0, projects: saved.1, persist: false) }
        directory.replace(connections: TrackerConnection.defaults, projects: [
            ProjectDescriptor(key: "PIN", name: "Previous", aliases: [], tracker: .pma),
            ProjectDescriptor(key: "SAMPLE", name: "Synthetic", aliases: [], tracker: .ppm)
        ], persist: false)
        actor Reads {
            var sent: [CandidateSpec] = []
            func read(_ spec: CandidateSpec) -> TicketLine? {
                sent.append(spec)
                switch spec {
                case let .issue(tracker, key):
                    return TicketLine(key: key, state: "open", title: "Synthetic", source: tracker.rawValue)
                case let .pullRequest(number, repo):
                    return TicketLine(key: "#\(number)", state: "open", title: "Pull", source: "gh",
                                      metadata: repo, identity: spec.cacheKey)
                case .workflowRun: return nil
                }
            }
        }
        let reads = Reads()
        let coordinator = HoverCoordinator(testResolver: TicketResolver(lookupForTesting: { await reads.read($0) }),
                                            defaults: defaults)
        let overlay = coordinator.overlay
        defer { overlay.hide() }
        let pin = PinnedTicketContext(project: "PIN", number: 77)
        pin.persist(defaults: defaults)
        let previous = TicketLine(key: "PIN-77", state: "open", title: "Previous", source: "pma")
        overlay.showExploration([previous], status: nil, near: center)
        let runLink = "https://github.com/example/demo/actions/runs/43"
        coordinator.handleInput(.paste(runLink))
        guard let interrupted = coordinator.editTask else { return ["missing interrupted run"] }
        coordinator.handleInput(.text("4,2"))
        guard overlay.debugKeyHint == .invalidKey, coordinator.currentContext == nil else {
            return ["a malformed draft exposed the pin beneath a pending GitHub lookup"]
        }
        coordinator.handleInput(.paste("51"))
        await interrupted.value
        guard interrupted.isCancelled, overlay.debugGuidance == .gitHub, coordinator.editTask == nil,
              await reads.sent.isEmpty else { return ["a number escaped an interrupted GitHub draft"] }
        coordinator.handleInput(.paste(runLink))
        guard let pending = coordinator.editTask else { return ["missing pending run"] }
        coordinator.handleInput(.paste("#51"))
        await pending.value
        guard pending.isCancelled, overlay.debugGuidance == .gitHub, await reads.sent.isEmpty else {
            return ["a number interrupted a GitHub read with a request for the previous pin"]
        }
        guard coordinator.currentContext == pin else { return ["cancelled paste left GitHub scope behind"] }
        coordinator.handleInput(.paste("78"))
        await coordinator.editTask?.value
        var expected: [CandidateSpec] = [.issue(tracker: .pma, key: "PIN-78")]
        guard await reads.sent == expected, overlay.selectedLine?.key == "PIN-78" else {
            return ["a second paste could not continue the verified card"]
        }
        overlay.showExploration([previous], status: nil, near: center)
        coordinator.handleInput(.paste(runLink))
        coordinator.handleInput(.digits("5"))
        coordinator.handleInput(.digits("1"))
        guard coordinator.editTask == nil, overlay.debugGuidance == .gitHub,
              coordinator.currentContext == pin, await reads.sent == expected else {
            return ["trailing digits of an interruption reached the previous pin"]
        }
        coordinator.handleInput(.backspace)
        coordinator.handleInput(.digits("79"))
        coordinator.handleInput(.submit)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "PIN-79"))
        overlay.showExploration([previous], status: nil, near: center)
        coordinator.handleInput(.paste(runLink))
        coordinator.cycleProject(1)
        guard coordinator.editTask == nil, overlay.debugGuidance == .gitHub,
              coordinator.currentContext == pin else { return ["project arrow left GitHub scope behind"] }
        coordinator.cycleProject(1)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .ppm, key: "SAMPLE-77"))
        guard await reads.sent == expected else { return ["verified project cycling did not resume"] }
        overlay.showExploration([previous], status: nil, near: center)
        coordinator.handleInput(.paste(runLink))
        coordinator.handleInput(.paste("UNKNOWN-81"))
        guard overlay.cancelTrackerChoice(), coordinator.currentContext == pin else {
            return ["cancelled tracker choice left GitHub scope behind"]
        }
        overlay.showExploration([], status: "Ready for a ticket number", near: center)
        coordinator.handleInput(.paste(runLink))
        coordinator.handleInput(.paste("80"))
        guard coordinator.editTask == nil, coordinator.currentContext == pin else {
            return ["fresh card lost its saved pin after cancellation"]
        }
        coordinator.handleInput(.paste("80"))
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "PIN-80"))
        guard await reads.sent == expected else { return ["fresh card did not resume after cancellation"] }
        overlay.showExploration([previous], status: nil, near: center)
        coordinator.handleInput(.paste(runLink))
        coordinator.handleInput(.letters("sample"))
        coordinator.commitEditing(automatic: true)
        guard coordinator.editTask == nil, coordinator.editState.appliedProject == "SAMPLE",
              PinnedTicketContext.load(defaults: defaults) == pin, await reads.sent == expected else {
            return ["a project interrupting a pending lookup reused the saved number"]
        }
        coordinator.resetEditing()
        func checkBlocked(_ label: String) async -> [String] {
            let frame = overlay.debugTrackerFrame
            for event in [PinnedInputEvent.digits("51"), .paste("52"), .paste("#53")] {
                coordinator.handleInput(event)
                guard overlay.debugGuidance == .gitHub, coordinator.editTask == nil, !overlay.isChoosingTracker else {
                    return ["\(label) accepted a number without a project"]
                }
            }
            coordinator.cycleProject(1)
            guard coordinator.editTask == nil, overlay.debugGuidance == .gitHub, !overlay.isChoosingTracker,
                  overlay.debugTrackerFrame == frame, overlay.debugOnProbeDisplay,
                  PinnedTicketContext.load(defaults: defaults) == pin, await reads.sent == expected else {
                return ["\(label) navigation used a hidden number or changed the saved pin"]
            }
            return []
        }
        coordinator.handleInput(.paste(runLink))
        await coordinator.editTask?.value
        expected.append(.workflowRun(id: 43, repo: "example/demo"))
        guard overlay.debugRetry != nil else { return ["expected a missed GitHub run"] }
        var failures = await checkBlocked("failed run")
        coordinator.handleInput(.paste(runLink))
        coordinator.handleInput(.paste("52"))
        guard coordinator.currentContext == nil, coordinator.editTask == nil else {
            return ["cancelling another draft lost the underlying GitHub miss"]
        }
        let run = TicketLine(key: "Run 44", state: "open", title: "Run", source: "gh",
                             metadata: "example/demo", identity: "run:example/demo:44")
        overlay.showExploration([run], status: nil, near: center)
        failures += await checkBlocked("run")
        coordinator.handleInput(.paste("https://github.com/example/demo/pull/42"))
        await coordinator.editTask?.value
        expected.append(.pullRequest(number: 42, repo: "example/demo"))
        guard overlay.selectedLine?.key == "#42" else { return ["explicit PR link blocked"] }
        failures += await checkBlocked("pull request")
        guard failures.isEmpty else { return failures }
        coordinator.handleInput(.letters("sample"))
        coordinator.commitEditing(automatic: true)
        guard coordinator.editTask == nil, coordinator.editState.appliedProject == "SAMPLE",
              PinnedTicketContext.load(defaults: defaults) == pin, await reads.sent == expected else {
            return ["a project pause looked up a hidden number or replaced the pin"]
        }
        coordinator.handleInput(.digits("54"))
        coordinator.handleInput(.submit)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .ppm, key: "SAMPLE-54"))
        overlay.showExploration([run], status: nil, near: center)
        coordinator.handleInput(.paste("SAMPLE-55"))
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .ppm, key: "SAMPLE-55"))
        coordinator.handleInput(.paste("56"))
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .ppm, key: "SAMPLE-56"))
        guard await reads.sent == expected, overlay.selectedLine?.key == "SAMPLE-56" else {
            return ["explicit key, deliberate project or visible ticket continuation changed"]
        }
        let savedPin = PinnedTicketContext.load(defaults: defaults)
        for (command, spec) in [("gh pr view 61 -Rexample/demo", CandidateSpec.pullRequest(number: 61, repo: "example/demo")),
                                ("gh run view 62 --repo example/demo", .workflowRun(id: 62, repo: "example/demo"))] {
            coordinator.handleInput(.paste(command))
            guard let stale = overlay.debugHostAction, coordinator.editTask == nil, coordinator.currentContext == nil,
                  overlay.debugVisibleStatus == GitHubHostConfirmation(spec)?.status,
                  await reads.sent == expected else { return ["bare repository sent a lookup or lost its target"] }
            coordinator.handleInput(.paste(command))
            stale()
            guard !overlay.isSticky, overlay.debugHostAction != nil, coordinator.editTask == nil else {
                return ["missing temporary host choice or old host button stayed live"]
            }
            if case .pullRequest = spec { coordinator.togglePinFromOverlay() }
            else { coordinator.performPinCommand() }
            guard overlay.isSticky, let active = overlay.debugHostAction else { return ["pinning lost host choice"] }
            active()
            active()
            guard overlay.debugVisibleStatus?.hasPrefix("Checking ") == true, overlay.debugHostAction == nil else {
                return ["approved reference retained host prompt"]
            }
            await coordinator.editTask?.value
            expected.append(spec)
            guard await reads.sent == expected, overlay.debugHostAction == nil,
                  PinnedTicketContext.load(defaults: defaults) == savedPin else {
                return ["host choice must resolve only the displayed target once"]
            }
            coordinator.handleInput(.paste(command))
            guard let repeated = overlay.debugHostAction, coordinator.editTask == nil else {
                return ["host choice must not become a preference or a cached approval"]
            }
            coordinator.handleInput(.letters("S"))
            repeated()
            guard await reads.sent == expected, overlay.debugHostAction == nil else { return ["editing retained host choice"] }
            coordinator.escapeInspection()
            repeated()
            guard overlay.debugVisibleStatus != GitHubHostConfirmation(spec)?.status,
                  overlay.debugHostAction == nil, coordinator.currentContext == nil, await reads.sent == expected else {
                return ["cancelling an edit orphaned or revived host choice"]
            }
            coordinator.handleInput(.paste(command))
            overlay.debugHostAction?()
            guard let pending = coordinator.editTask else { return ["missing confirmed read"] }
            coordinator.escapeInspection()
            await pending.value
            guard pending.isCancelled, coordinator.editTask == nil, !overlay.hasGitHubDraft, overlay.isSticky,
                  overlay.debugVisibleStatus == GitHubHostConfirmation.prompt, await reads.sent == expected else {
                return ["Escape did not retire the approved read"]
            }
            overlay.unpin()
        }
        print("Pin button, shortcut, pending status and Escape preserved GitHub confirmation scope")
        print("Bare GitHub commands waited for one target-specific click and retired stale choices")
        return []
    }

    private static func checkManualLookup() async -> [String] {
        let suite = "NuncidSelfTests.ManualLookup.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["missing manual lookup fixture"] }
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = TrackerDirectory.shared
        let saved = (directory.connections, directory.projects)
        defer { directory.replace(connections: saved.0, projects: saved.1, persist: false) }
        let owners = [Tracker.ppm, .pma].map { ProjectDescriptor(key: "SHARED", name: "Synthetic", aliases: [], tracker: $0) }
            + [ProjectDescriptor(key: "SAMPLE", name: "Sample", aliases: [], tracker: .ppm)]
        directory.replace(connections: TrackerConnection.defaults, projects: owners, persist: false)
        actor Reads {
            var sent: [CandidateSpec] = []
            func read(_ spec: CandidateSpec) -> TicketLine? {
                sent.append(spec)
                guard case let .issue(tracker, key) = spec else { return nil }
                return TicketLine(key: key, state: "open", title: "Synthetic", source: tracker.rawValue)
            }
        }
        for access in [ScreenRecordingAccess.missing, .stale, .unconfirmed, .ready] {
            let reads = Reads()
            let coordinator = HoverCoordinator(testResolver: TicketResolver(lookupForTesting: { await reads.read($0) }),
                                                defaults: defaults)
            guard LearnedContextStore.clear(defaults: defaults) else { return ["manual fixture did not reset"] }
            let flow = ScreenRecordingPermissionFlow(granted: access != .missing, appURL: nil)
            flow.record(preflightGranted: access != .missing, access: access)
            if access == .unconfirmed { flow.settingsOpened() } // restart required
            let overlay = coordinator.overlay
            overlay.configurePermissionGuide(flow)
            var pasteReads = 0, pinWrites = 0
            overlay.debugSetPasteReader { pasteReads += 1; return "SHARED-99" }
            overlay.onPinStateChange = { _ in pinWrites += 1 }
            overlay.onInput = { [weak coordinator] in coordinator?.handleInput($0) }
            defer { overlay.hide() }
            let captures = LookupSourceSnapshot.captureCount
            coordinator.performManualLookup()
            guard overlay.debugVisibleStatus == "Look up a ticket" else { return ["invented a saved project"] }
            guard overlay.debugOnProbeDisplay, overlay.isSticky, overlay.isActive,
                  !overlay.debugPermissionGuideVisible, !coordinator.detection.enabled,
                  !coordinator.exploration.isActive, !coordinator.hasActiveTimers,
                  !coordinator.exploration.automaticEnabled, flow.access == access,
                  pinWrites == 0, pasteReads == 0, await reads.sent.isEmpty else {
                return ["manual open changed access, input, preferences or scanning"]
            }
            guard overlay.debugNavigation == .none else {
                return ["empty manual card allowed navigation before paste (\(access))"]
            }
            coordinator.handleInput(.paste("42"))
            if let failure = overlay.debugNavigationFailure(keeping: .project) {
                return ["empty manual card (\(access), visible \(overlay.isVisible), focused \(overlay.isActive)): \(failure)"]
            }
            coordinator.handleInput(.letters("shared"))
            coordinator.handleInput(.hyphen)
            coordinator.handleInput(.digits("42"))
            guard overlay.debugNavigationInputs(), overlay.debugInput == "SHARED-42",
                  coordinator.editState.completeKey?.number == 42, await reads.sent.isEmpty else {
                return ["an unavailable arrow or wheel step discarded a manual draft"]
            }
            coordinator.performManualLookup()
            guard overlay.debugInput == "SHARED-42", overlay.debugReturn(), overlay.debugReturn(release: true),
                  let choice = overlay.debugChoice, choice.key == "SHARED-42", choice.highlighted == nil else {
                return ["manual lookup lost its draft or skipped routing"]
            }
            coordinator.performManualLookup()
            guard overlay.debugChoice?.id == choice.id, await reads.sent.isEmpty, overlay.debugChoiceKey(125),
                  overlay.debugReturn(), overlay.debugReturn(release: true) else { return ["manual choice changed"] }
            guard let pending = coordinator.editTask, overlay.debugNavigationInputs(), !pending.isCancelled else {
                return ["empty navigation cancelled a submitted lookup"]
            }
            await pending.value
            coordinator.performManualLookup()
            guard overlay.debugNavigation == .projects, overlay.selectedLine?.key == "SHARED-42", overlay.selectedLine?.source == "ppm",
                  PinnedTicketContext.load(defaults: defaults)?.verifiedTracker(defaults: defaults) == .ppm,
                  defaults.object(forKey: "lastPPMProject") == nil,
                  await reads.sent == [.issue(tracker: .ppm, key: "SHARED-42")], pinWrites == 0, pasteReads == 0,
                  LookupSourceSnapshot.captureCount == captures, !coordinator.exploration.automaticEnabled else {
                return ["manual result or lookup scope changed"]
            }
            // The first manual hit is a single result. Project arrows are
            // still live, so count those callbacks without moving the card.
            let realProjectStep = overlay.onCycleProject
            var arrowSteps = 0
            overlay.onCycleProject = { _ in arrowSteps += 1 }
            coordinator.handleInput(.letters("sample"))
            coordinator.handleInput(.hyphen)
            coordinator.handleInput(.digits("61"))
            guard let shown = overlay.selectedLine, overlay.debugNavigationInputs(), overlay.debugInput == "SAMPLE-61",
                  coordinator.editState.completeKey?.number == 61, arrowSteps == 2 else {
                return ["result navigation discarded a draft on the only manual result"]
            }
            coordinator.handleInput(.paste("SAMPLE-62"))
            guard let nextRead = coordinator.editTask, overlay.debugNavigationInputs(), !nextRead.isCancelled,
                  overlay.debugInput == "SAMPLE-62", arrowSteps == 4 else {
                return ["result navigation cancelled a request on the only manual result"]
            }
            overlay.onCycleProject = realProjectStep
            let another = TicketLine(key: "SAMPLE-63", state: "open", title: "Another", source: "ppm")
            overlay.replacePinnedResults([shown, another])
            overlay.advanceCaptureProbe()
            overlay.finishNavigationProbe()
            await nextRead.value
            guard nextRead.isCancelled, overlay.debugNavigation == .all, overlay.selectedLine == another,
                  await reads.sent.count == 1 else { return ["a second manual result did not restore navigation"] }
            overlay.retreatCaptureProbe()
            overlay.finishNavigationProbe()
            overlay.replacePinnedResults([shown])
            guard overlay.debugNavigation == .projects, overlay.selectedLine == shown,
                  overlay.debugVisibleStatus == nil, !coordinator.exploration.isActive else {
                return ["a manual result showed an empty-card hint or lost project navigation"]
            }
            // A suspended scan can offer additional stops even when this
            // panel displays one line. Honor the coordinator's navigation.
            let manualState = overlay.manualEntryState
            overlay.manualEntryState = { (.all, "SHARED") }
            overlay.refreshManualEntry()
            guard overlay.debugNavigation == .all, overlay.debugVisibleStatus == nil else {
                return ["manual card suppressed additional scan results"]
            }
            overlay.manualEntryState = manualState
            overlay.refreshManualEntry()
            // Exercise the UI transition without invoking macOS permission or capture APIs.
            coordinator.detection.toggle()
            coordinator.publishDetectionState(activity: "Detection on")
            coordinator.performManualLookup()
            guard overlay.debugPermissionGuideVisible == flow.needsGuidance else {
                return ["a stale menu action hid the normal permission guide"]
            }
            coordinator.closePinned()
            guard !overlay.isVisible else { return ["manual lookup did not close"] }
            coordinator.performManualLookup()
            guard overlay.debugOnProbeDisplay, overlay.isVisible, overlay.isSticky, overlay.isActive,
                  !overlay.debugPermissionGuideVisible, overlay.selectedLine == nil,
                  overlay.debugInput == nil, !coordinator.detection.enabled else {
                return ["manual lookup did not reopen cleanly"]
            }
            guard overlay.debugVisibleStatus == "Numbers use SHARED" else { return ["manual card hid its saved project"] }
            // Let the main-run-loop observer deliver each actual defaults change.
            func changedProject(_ project: String?) async {
                defaults.set(project, forKey: "pinnedProject")
                await withCheckedContinuation { done in RunLoop.main.perform { done.resume() } }
            }
            let frame = overlay.debugTrackerFrame, priorWrites = pinWrites
            await changedProject("wwwwwwwwwwww")
            guard overlay.debugVisibleStatus == "Numbers use WWWWWWWWWWWW",
                  coordinator.currentContext?.project == "WWWWWWWWWWWW" else { return ["manual project hint became stale"] }
            await changedProject(nil)
            guard overlay.debugVisibleStatus == "Look up a ticket", overlay.debugNavigation == .none else {
                return ["manual card still showed the removed project"]
            }
            await changedProject("SHARED")
            guard overlay.debugVisibleStatus == "Numbers use SHARED", overlay.debugTrackerFrame == frame,
                  await reads.sent.count == 1, pinWrites == priorWrites, pasteReads == 0 else {
                return ["manual project refresh moved the card or performed work"]
            }
            // A pending project takes precedence over the saved pin, even
            // after deleting the final digit. Blur retires the continuation.
            for automatic in [false, true] {
                for paste in [false, true] {
                    coordinator.handleInput(.letters("sam"))
                    if automatic { coordinator.commitEditing(automatic: true) }
                    else { coordinator.handleInput(.submit) }
                    coordinator.handleInput(.digits("4"))
                    coordinator.handleInput(.backspace)
                    coordinator.handleInput(.text("."))
                    if paste { coordinator.handleInput(.paste("73")) }
                    else {
                        coordinator.handleInput(.backspace)
                        coordinator.handleInput(.digits("73"))
                    }
                    guard overlay.debugInput == "SAMPLE-73", coordinator.editTask != nil else {
                        return ["a separator after the last digit switched to the stored project"]
                    }
                    coordinator.resetEditing()
                    overlay.setInput(nil)
                }
            }
            coordinator.handleInput(.letters("sam"))
            coordinator.commitEditing(automatic: true)
            guard overlay.debugInput == "SAMPLE-42", !overlay.acceptsEntrySpace() else {
                return ["missing project pause or pending key captured Space"]
            }
            coordinator.handleInput(.text("."))
            coordinator.handleInput(.backspace)
            coordinator.handleInput(.digits("4"))
            guard overlay.debugInput == "SAMPLE-4", overlay.acceptsEntrySpace() else {
                return ["a separator lost the project of a pending read"]
            }
            coordinator.handleInput(.backspace)
            guard overlay.debugVisibleStatus == "Numbers use SAMPLE" else { return ["hint ignored a pending project"] }
            coordinator.handleInput(.digits("7"))
            guard overlay.debugInput == "SAMPLE-7" else { return ["number disagreed with the manual project hint"] }
            coordinator.handleInput(.backspace)
            coordinator.leaveInput()
            guard overlay.debugVisibleStatus == "Numbers use SHARED", await reads.sent.count == 1 else {
                return ["manual card kept a retired project or sent an interrupted number"]
            }
            coordinator.handleInput(.escape)
            let projectAction = overlay.onCycleProject
            var projectSteps = 0
            overlay.onCycleProject = { _ in projectSteps += 1 }
            coordinator.handleInput(.letters("sh"))
            guard overlay.debugNavigation == .projects, overlay.debugNavigationInputs(),
                  projectSteps == 2, overlay.debugInput != nil, overlay.debugVisibleStatus != "Numbers use SHARED" else {
                return ["saved number must allow project steps and ignore result steps"]
            }
            overlay.onCycleProject = projectAction
            coordinator.handleInput(.escape)
            coordinator.handleInput(.paste("https://github.com/example/demo/pull/42"))
            guard let github = coordinator.editTask, overlay.debugNavigation == .none,
                  overlay.debugNavigationInputs(), !github.isCancelled, overlay.hasGitHubDraft,
                  overlay.debugVisibleStatus != "Numbers use SHARED" else {
                return ["a saved ticket allowed project navigation during a GitHub read"]
            }
            coordinator.resetEditing() // Cancel before dispatch.
            guard overlay.debugNavigation == .projects else { return ["project steps did not return after GitHub"] }
            directory.replace(connections: TrackerConnection.defaults, projects: [], persist: false)
            coordinator.performManualLookup()
            coordinator.handleInput(.letters("sh"))
            guard overlay.debugNavigation == .none, overlay.debugNavigationInputs(), overlay.debugInput != nil else {
                return ["a saved ticket allowed navigation without any selectable projects"]
            }
            directory.replace(connections: TrackerConnection.defaults, projects: owners, persist: false)
            coordinator.handleInput(.escape)
            if flow.needsGuidance {
                coordinator.closePinned()
                coordinator.performPinCommand() // No app state in this fixture, so no system prompt.
                guard overlay.debugPermissionGuideVisible else { return ["missing pin access guide"] }
                coordinator.performManualLookup()
                guard !overlay.debugPermissionGuideVisible, overlay.debugVisibleStatus == "Numbers use SHARED",
                      overlay.isActive, flow.needsGuidance, !coordinator.detection.enabled,
                      pasteReads == 0, await reads.sent.count == 1 else {
                    return ["manual lookup retained an access warning or started an extra read"]
                }
            }
        }
        print("One manual result kept drafts and pending requests until another result became available")
        print("Empty manual hint survived paste, both arrows and three wheel routes across all four access states")
        return []
    }

    // Only the synthetic detour arms this observer. Keep the first cause
    // attached to the original task, even if a different edit replaces it.
    private final class DetourTrace {
        enum Cause: String { case reset, escape, input, navigation, selection, unknown }
        let task: Task<Void, Never>?
        let generation: Int
        let guidance: EntryGuidance?
        private let start = DispatchTime.now().uptimeNanoseconds
        var requested = false
        var event: Cause?
        private(set) var stop: (cause: Cause, requested: Bool, elapsed: UInt64)?

        @MainActor init(_ owner: HoverCoordinator) {
            task = owner.editTask
            generation = owner.directGeneration
            guidance = owner.overlay.debugGuidance
        }

        func recordCancellation(_ fallback: Cause) {
            guard stop == nil, task?.isCancelled == true else { return }
            stop = (event ?? fallback, requested, DispatchTime.now().uptimeNanoseconds - start)
        }

        func during<T>(_ cause: Cause, _ action: () -> T) -> T {
            let previous = event
            event = cause
            defer { recordCancellation(cause); event = previous }
            return action()
        }

        @MainActor func summary(_ owner: HoverCoordinator) -> String {
            recordCancellation(.unknown)
            let hint: String
            switch guidance {
            case .project: hint = "project"
            case .number: hint = "number"
            case .noProjects: hint = "catalog"
            case nil: hint = "none"
            default: hint = "other"
            }
            let stopInfo = stop.map { "\($0.cause.rawValue) after \($0.elapsed)ns, resolving \($0.requested)" } ?? "none"
            return "task \(task != nil), guidance \(hint), called resolver \(requested), cancelled \(stopInfo), " +
                "generation changed \(owner.directGeneration != generation), draft \(owner.editState.hasInput)"
        }
    }

    private var detourTrace: DetourTrace?

    private func traceDetourEvents() {
        let input = overlay.onInput, navigation = overlay.onExploreNavigation, selection = exploration.onSelectionClaimed
        overlay.onInput = { [weak self] value in
            guard let trace = self?.detourTrace else { input?(value); return }
            let cause: DetourTrace.Cause
            if case .escape = value { cause = .escape } else { cause = .input }
            trace.during(cause) { input?(value) }
        }
        overlay.onExploreNavigation = { [weak self] direction, misses in
            guard let trace = self?.detourTrace else { return navigation?(direction, misses) ?? false }
            return trace.during(.navigation) { navigation?(direction, misses) ?? false }
        }
        exploration.onSelectionClaimed = { [weak self] in
            guard let trace = self?.detourTrace else { selection?(); return }
            trace.during(.selection) { selection?() }
        }
    }

    private func checkDetourTrace(history: () async -> [CandidateSpec]) async -> [String] {
        let start = await history()
        let project = ProjectDescriptor(key: "SAND", name: "Sand", aliases: [], tracker: .ppm)
        let miss = ProjectDescriptor(key: "MISSING", name: "Missing", aliases: [], tracker: .ppm)
        func prepare(_ hint: EntryGuidance? = nil) {
            closePinned()
            PinnedTicketContext(project: project.key, number: hint == .number ? nil : 818)
                .persist(defaults: entryDefaults, verifiedBy: .ppm)
            if hint == .project { entryDefaults.removeObject(forKey: "pinnedProject") }
            TrackerDirectory.shared.replace(connections: TrackerConnection.defaults,
                                            projects: hint == .noProjects ? [] : [project, miss], persist: false)
            performManualLookup()
        }
        defer { detourTrace = nil; closePinned() }
        for hint in [EntryGuidance.project, .number, .noProjects] {
            prepare(hint)
            cycleProject(1)
            let trace = DetourTrace(self)
            guard trace.task == nil, trace.guidance == hint, await history() == start else {
                return ["missing detour prerequisites did not identify guidance"]
            }
        }
        for cause in [DetourTrace.Cause.escape, .navigation, .selection, .reset] {
            prepare()
            func submit() {
                cycleProject(1)
                detourTrace = DetourTrace(self)
            }
            // Escape goes only to this fixture's event handler. Never post a
            // key to the system or to another window. Exercise both sides of
            // the resolver boundary without using a timing delay.
            if cause == .reset {
                let queued = await TrackerReadBudget.whileQueued(start: submit, change: { self.resetEditing() })
                guard queued else { return ["detour did not queue"] }
            } else {
                submit()
                switch cause {
                case .escape: guard overlay.debugEditingKey(53) else { return ["detour Escape not handled"] }
                case .navigation: _ = overlay.onExploreNavigation?(1, false)
                case .selection: exploration.onSelectionClaimed?()
                default: return ["unexpected detour action"]
                }
            }
            guard let trace = detourTrace, let task = trace.task else { return ["detour task not armed"] }
            await task.value
            detourTrace = nil
            guard task.isCancelled, trace.stop?.cause == cause, trace.stop?.requested == (cause == .reset),
                  editTask == nil, await history() == start else { return ["detour cancellation attribution failed"] }
        }
        print("Saved detour distinguished missing inputs and cancellation before and during a queued read")
        return []
    }

    private static func checkProjectRefresh(near center: CGPoint) async -> [String] {
        let suite = "NuncidSelfTests.Preview.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["missing project preview fixture"] }
        defer { defaults.removePersistentDomain(forName: suite) }
        actor Reads {
            var sent: [CandidateSpec] = []
            func read(_ spec: CandidateSpec) -> TicketLine? {
                sent.append(spec)
                guard case let .issue(tracker, key) = spec, !key.hasPrefix("MISSING-") else { return nil }
                if key.hasPrefix("GLINT-") {
                    let canonical = "NUNCID-" + key.dropFirst(6)
                    let data = Data(#"{"issue_key":"\#(canonical)","title":"Synthetic","status":"open"}"#.utf8)
                    return TicketResolver.issueLine(data: data, tracker: tracker, key: key)
                }
                return TicketLine(key: key, state: "open", title: "Synthetic", source: tracker.rawValue)
            }
        }
        let reads = Reads()
        let shared = TrackerDirectory.shared
        let saved = (shared.connections, shared.projects)
        defer { shared.replace(connections: saved.0, projects: saved.1, persist: false) }
        let sand = ProjectDescriptor(key: "SAND", name: "Sand", aliases: [], tracker: .ppm)
        let salt = ProjectDescriptor(key: "SALT", name: "Salt", aliases: [], tracker: .pma)
        let moved = ProjectDescriptor(key: "SAND", name: "Sand", aliases: [], tracker: .pma)
        func refresh(_ list: [ProjectDescriptor]) {
            shared.replace(connections: TrackerConnection.defaults, projects: list, persist: false)
        }
        let coordinator = HoverCoordinator(testResolver: TicketResolver(lookupForTesting: { await reads.read($0) }),
                                            defaults: defaults)
        let overlay = coordinator.overlay
        overlay.showExploration([], status: "Ready", near: center)
        defer { overlay.hide() }
        overlay.onInput = { [weak coordinator] in coordinator?.handleInput($0) }
        var pauses: [UInt64] = []
        coordinator.entryPause = { pauses.append($0) }
        refresh([sand, salt])
        coordinator.handleInput(.letters("zzzz"))
        coordinator.commitEditing(automatic: true)
        guard coordinator.editTask == nil, overlay.isReviewingProject, coordinator.previewedProject?.key == "SAND",
              defaults.object(forKey: "pinnedProject") == nil, await reads.sent.isEmpty else {
            return ["a standalone unrelated guess was applied without Return"]
        }
        coordinator.handleInput(.escape)
        coordinator.handleInput(.letters("sa"))
        refresh([salt, sand])
        await coordinator.editTask?.value
        guard pauses == [320_000_000], overlay.debugKeyHint == .confirmProject, overlay.debugInput == "SAND → SALT",
              defaults.object(forKey: "pinnedProject") == nil, await reads.sent.isEmpty else {
            return ["standalone project changed without confirmation"]
        }
        guard overlay.debugReturn(repeated: true), overlay.debugReturn(), overlay.isConfirmingProject,
              defaults.object(forKey: "pinnedProject") == nil, overlay.debugReturn(release: true),
              overlay.debugReturn(), overlay.debugReturn(release: true),
              defaults.string(forKey: "pinnedProject") == "SALT" else { return ["expected a fresh project confirmation"] }
        coordinator.handleInput(.letters("sand"))
        refresh([salt, moved])
        guard overlay.debugReturn(), overlay.isConfirmingProject,
              overlay.debugReturn(repeated: true), overlay.debugReturn(), overlay.isConfirmingProject,
              overlay.debugReturn(release: true),
              defaults.string(forKey: "pinnedProject") == "SALT" else {
            return ["a standalone owner change saved a project"]
        }
        coordinator.handleInput(.paste("2"))
        guard overlay.debugChoice?.key == "SAND-2", coordinator.editTask == nil, await reads.sent.isEmpty else {
            return ["a pasted number fell through to the old standalone pin"]
        }
        coordinator.handleInput(.escape)
        // A refresh can complete after the first digit, before the next
        // keystroke or the number timer. Keep the shown key until confirmed.
        let pin = PinnedTicketContext(project: "SAND", number: 12)
        pin.persist(defaults: defaults, verifiedBy: .ppm)
        refresh([sand])
        overlay.pin()
        guard overlay.isActive else { return ["missing focus before number pause"] }
        coordinator.handleInput(.digits("41"))
        guard let pause = coordinator.editTask else { return ["missing number timer"] }
        let other = OverlayController()
        other.showExploration([], status: "Ready", near: center)
        other.pin()
        guard other.debugOnProbeDisplay, other.isActive, !overlay.isActive else {
            other.hide()
            return ["number test did not transfer focus"]
        }
        other.hide()
        overlay.pin()
        await pause.value
        guard pause.isCancelled, coordinator.editTask == nil, overlay.isActive, overlay.debugInput == "SAND-41",
              overlay.debugKeyHint == .submit, await reads.sent.isEmpty,
              PinnedTicketContext.load(defaults: defaults) == pin else {
            return ["focus change submitted or lost the number draft"]
        }
        refresh([moved])
        guard overlay.debugReturn(), overlay.debugReturn(release: true),
              overlay.debugChoice?.key == "SAND-41", overlay.debugChoice?.highlighted == nil,
              overlay.debugChoice?.options == [.pma], await reads.sent.isEmpty else {
            return ["refocused number skipped the original route check"]
        }
        coordinator.handleInput(.escape)
        for pinning in [true, false] {
            if pinning { overlay.unpin() }
            refresh([sand, salt])
            coordinator.handleInput(.letters("salt"))
            coordinator.commitEditing(automatic: true)
            coordinator.handleInput(.digits("41"))
            coordinator.leaveInput()
            if pinning { coordinator.togglePinFromOverlay() }
            else { coordinator.toggleDetection(at: center, waitForTarget: true) }
            guard overlay.debugInput == "SALT-41", overlay.debugKeyHint == .submit,
                  coordinator.editTask == nil, coordinator.editState.appliedProject == "SALT" else {
                return ["changing mode detached the number from its project"]
            }
            coordinator.handleInput(.digits("2"))
            guard overlay.debugInput == "SALT-412", overlay.debugReturn(), overlay.debugReturn(release: true),
                  let submitted = coordinator.editTask, !coordinator.editState.hasInput,
                  overlay.debugInput == "SALT-412" else { return ["mode change retargeted the next digit or Return"] }
            coordinator.leaveInput()
            guard !submitted.isCancelled else { return ["focus change cancelled a submitted number"] }
            coordinator.resetEditing() // Retire the submitted lookup before yielding.
            overlay.clearUnconfirmedInput()
            if !pinning { coordinator.stopDetection() }
            await submitted.value
            guard await reads.sent.isEmpty else { return ["mode change ran a cancelled lookup"] }
        }
        print("Number pause cancelled on focus loss and kept its draft and route for Return")
        refresh([sand])
        for code: UInt16 in [51, 117] {
            for modifier: NSEvent.ModifierFlags in [.command, .option, .control, [.shift, .function]] {
                coordinator.handleInput(.digits("123"))
                guard let timer = coordinator.editTask, overlay.debugEditingKey(code, modifier),
                      overlay.debugEditingKey(code, repeated: true), overlay.debugEditingKey(code, release: true) else {
                    return ["missing Delete shortcut or repeat"]
                }
                await timer.value
                guard timer.isCancelled, coordinator.editTask == nil, overlay.debugInput == "SAND-123",
                      overlay.debugKeyHint == .submit, await reads.sent.isEmpty else {
                    return ["modified Delete submitted or shortened a number"]
                }
                coordinator.handleInput(.text(","))
                guard overlay.debugEditingKey(code, modifier), overlay.debugEditingKey(code, release: true),
                      overlay.debugInput == "SAND-123,", coordinator.editTask == nil,
                      overlay.debugEditingKey(code, .function), overlay.debugInput == "SAND-123",
                      overlay.debugEditingKey(code, .function, repeated: true), overlay.debugInput == "SAND-12",
                      overlay.debugEditingKey(code, release: true), coordinator.editTask != nil else {
                    return ["Delete shortcut repaired a separator or blocked a fresh correction"]
                }
                coordinator.handleInput(.escape)
            }
        }
        coordinator.handleInput(.letters("sand"))
        guard let projectTimer = coordinator.editTask, overlay.debugEditingKey(51, .command),
              overlay.debugEditingKey(51, release: true) else { return ["missing project pause"] }
        await projectTimer.value
        guard projectTimer.isCancelled, coordinator.editTask == nil, overlay.debugKeyHint == .pausedProject,
              coordinator.editState.projectQuery == "sand", await reads.sent.isEmpty,
              PinnedTicketContext.load(defaults: defaults) == pin else {
            return ["Delete shortcut lost or applied a project"]
        }
        coordinator.handleInput(.escape)
        print("Modified Delete paused drafts and ignored repeats until a fresh correction")
        for initial in [[sand], [sand, moved], []] {
            for event in [nil, .submit, .digits("2"), .backspace, .paste("73")] as [PinnedInputEvent?] {
                pin.persist(defaults: defaults, verifiedBy: .ppm)
                refresh(initial)
                coordinator.handleInput(.digits("41"))
                guard overlay.debugInput == "SAND-41" else { return ["missing number preview"] }
                refresh([moved])
                if let event { coordinator.handleInput(event) }
                await coordinator.editTask?.value
                let number: String
                switch event {
                case .digits: number = "412"
                case .backspace: number = "4"
                case .paste: number = "73"
                default: number = "41"
                }
                guard let choice = overlay.debugChoice, choice.key == "SAND-\(number)", choice.options == [.pma],
                      choice.highlighted == nil, coordinator.editTask == nil, await reads.sent.isEmpty,
                      PinnedTicketContext.load(defaults: defaults) == pin else {
                    return ["a number changed tracker during editing without confirmation"]
                }
                coordinator.handleInput(.escape)
            }
        }
        // A replacement may arrive after the draft became a choice or
        // a pending read. Do not lose the old route at either handoff.
        for first in [[sand, moved], [sand], []] {
            for confirm in [false, true] {
                for paste in [false, true] {
                    pin.persist(defaults: defaults, verifiedBy: .ppm)
                    refresh(first)
                    coordinator.handleInput(.digits("41"))
                    coordinator.handleInput(.submit)
                    if let choice = overlay.debugChoice {
                        if confirm { choice.answer(choice.id, .ppm) }
                        else if !paste { coordinator.handleInput(.escape); continue }
                    }
                    guard coordinator.editTask != nil || overlay.isChoosingTracker else {
                        return ["expected a pending read or a tracker choice"]
                    }
                    refresh([moved])
                    if paste { coordinator.handleInput(.paste("73")) }
                    else { coordinator.handleInput(.digits("73")); coordinator.handleInput(.submit) }
                    guard let next = overlay.debugChoice, next.key == "SAND-73", next.options == [.pma],
                          next.highlighted == nil, coordinator.editTask == nil, await reads.sent.isEmpty else {
                        return ["a replacement number bypassed a pending tracker choice or read"]
                    }
                    coordinator.handleInput(.escape)
                }
            }
        }
        refresh([sand, salt])
        coordinator.handleInput(.digits("5"))
        PinnedTicketContext(project: "SALT", number: 7).persist(defaults: defaults)
        coordinator.handleInput(.digits("2"))
        guard overlay.debugInput == "SAND-52" else { return ["a pin change rewrote a number draft"] }
        coordinator.handleInput(.submit)
        guard overlay.debugChoice?.key == "SAND-52", coordinator.editTask == nil, await reads.sent.isEmpty else {
            return ["a new pin redirected a number draft"]
        }
        coordinator.handleInput(.escape)
        coordinator.handleInput(.digits("8"))
        coordinator.handleInput(.backspace)
        pin.persist(defaults: defaults, verifiedBy: .ppm)
        coordinator.handleInput(.digits("9"))
        guard overlay.debugInput == "SAND-9" else { return ["deleting the last digit retained an old destination"] }
        coordinator.handleInput(.escape)
        guard coordinator.previewedNumber == nil, coordinator.editTask == nil else { return ["Escape retained a draft"] }
        print("Number preview refresh: zero unconfirmed reads for 15 owner changes and a pin change")
        for (prefix, suffix, problem) in [("", "00", PinnedEditState.NumberProblem.zero),
                                          ("12", "٣", .digits), (String(Int.max), "0", .overflow)] {
            refresh([sand])
            if !prefix.isEmpty { coordinator.handleInput(.digits(prefix)) }
            let pending = coordinator.editTask
            coordinator.handleInput(.digits(suffix))
            coordinator.handleInput(.submit)
            await pending?.value
            guard coordinator.editTask == nil, overlay.debugInput == "SAND-" + prefix + suffix,
                  overlay.debugKeyHint == .invalidNumber(problem), await reads.sent.isEmpty,
                  PinnedTicketContext.load(defaults: defaults) == pin else {
                return ["invalid number lost its correction or submitted a stale prefix"]
            }
            refresh([moved])
            if prefix.isEmpty { coordinator.handleInput(.digits("4")) }
            else { coordinator.handleInput(.backspace) }
            guard overlay.debugKeyHint == nil, let correction = coordinator.editTask else {
                return ["corrected number did not resume"]
            }
            await correction.value
            guard overlay.debugChoice?.key == "SAND-" + (prefix.isEmpty ? "4" : prefix),
                  overlay.debugChoice?.options == [.pma], await reads.sent.isEmpty else {
                return ["corrected number forgot its original tracker"]
            }
            coordinator.handleInput(.escape)
        }
        print("Invalid ticket numbers kept their draft and required confirmation after an owner change")
        for paste in [false, true] {
            refresh([sand])
            coordinator.handleInput(.digits("41"))
            coordinator.handleInput(.submit)
            guard let pending = coordinator.editTask else { return ["missing pending number before separator"] }
            refresh([moved])
            coordinator.handleInput(.text("."))
            coordinator.handleInput(.hyphen)
            coordinator.handleInput(.backspace)
            if paste { coordinator.handleInput(.paste("73")) }
            else {
                coordinator.handleInput(.backspace)
                coordinator.handleInput(.digits("73"))
                coordinator.handleInput(.submit)
            }
            await pending.value
            guard pending.isCancelled, overlay.debugChoice?.key == "SAND-73", overlay.debugChoice?.options == [.pma],
                  coordinator.editTask == nil, await reads.sent.isEmpty else {
                return ["a separator released a pending number’s tracker"]
            }
            coordinator.handleInput(.escape)
        }
        refresh([ProjectDescriptor(key: "SAND", name: "Sand Hill", aliases: [], tracker: .ppm)])
        coordinator.handleInput(.letters("sand"))
        coordinator.handleInput(.text(" "))
        coordinator.handleInput(.letters("hill"))
        guard coordinator.editState.projectQuery == "sand hill", coordinator.previewedProject?.key == "SAND",
              coordinator.previewedProject?.canApplyAutomatically == true, coordinator.editTask != nil else {
            return ["a multi-word project name became a literal key"]
        }
        coordinator.handleInput(.escape)
        for separator in [".", ",", " ", "–", "/"] {
            guard let input = PinnedInputEvent.typed(separator) else { return ["missing typed separator"] }
            refresh([sand])
            coordinator.handleInput(.digits("4"))
            let pending = coordinator.editTask
            coordinator.handleInput(input)
            guard coordinator.editTask == nil, overlay.debugKeyHint == .invalidNumber(.digits) else {
                return ["a separator left a number timer running"]
            }
            coordinator.handleInput(.digits("2"))
            coordinator.handleInput(.submit)
            await pending?.value
            guard coordinator.editTask == nil, overlay.debugInput == "SAND-4" + separator + "2",
                  await reads.sent.isEmpty else { return ["a number lost a separator or looked up its prefix"] }
            refresh([moved])
            coordinator.handleInput(.backspace)
            guard coordinator.editTask == nil else { return ["a trailing separator submitted a number"] }
            coordinator.handleInput(.backspace)
            guard let correction = coordinator.editTask else { return ["missing corrected number timer"] }
            await correction.value
            guard overlay.debugChoice?.key == "SAND-4", overlay.debugChoice?.options == [.pma],
                  await reads.sent.isEmpty else { return ["correcting a separator redirected a number"] }
            coordinator.handleInput(.escape)
            refresh([sand])
            coordinator.handleInput(.letters("sand"))
            let project = coordinator.editTask
            coordinator.handleInput(.hyphen)
            coordinator.handleInput(.digits("4"))
            coordinator.handleInput(input)
            coordinator.handleInput(.digits("2"))
            coordinator.handleInput(.submit)
            await project?.value
            guard coordinator.editTask == nil, overlay.debugInput == "SAND-4" + separator + "2",
                  overlay.debugKeyHint == .invalidKey, await reads.sent.isEmpty else { return ["a key lost a separator"] }
            coordinator.handleInput(.backspace)
            coordinator.handleInput(.backspace)
            guard overlay.debugInput == "SAND-4", overlay.debugKeyHint == .submit, coordinator.editTask == nil else {
                return ["a corrected literal key must still wait for Return"]
            }
            coordinator.handleInput(.escape)
        }
        guard let mixed = PinnedInputEvent.typed("4.2") else { return ["missing mixed input"] }
        coordinator.handleInput(mixed)
        coordinator.handleInput(.submit)
        guard overlay.debugInput == "4.2", overlay.debugKeyHint == .invalidKey, coordinator.editTask == nil,
              await reads.sent.isEmpty, PinnedTicketContext.load(defaults: defaults) == pin else {
            return ["mixed input changed the saved ticket or started a lookup"]
        }
        coordinator.handleInput(.escape)
        print("Typed separators preserved complete drafts, blocked reads and required confirmation after owner changes")
        refresh([sand, salt])
        let ticket = TicketLine(key: "OTHER-3", state: "open", title: "Previous", source: "ppm")
        overlay.replacePinnedResults([ticket])
        let frame = overlay.debugTrackerFrame
        for rival in [ProjectDescriptor(key: "SAND2", name: "Second", aliases: [], tracker: .pma),
                      ProjectDescriptor(key: "DECOY", name: "Sand", aliases: [], tracker: .pma)] {
            refresh([rival, sand])
            coordinator.handleInput(.letters("sand"))
            coordinator.commitEditing(automatic: true)
            guard coordinator.previewedProject?.key == "SAND", coordinator.editTask == nil,
                  overlay.debugKeyHint == .pausedProject, await reads.sent.isEmpty else {
                return ["another project won a literal key or started an automatic read"]
            }
            coordinator.handleInput(.escape)
            coordinator.handleInput(.letters("sa"))
            coordinator.handleInput(.text(" "))
            coordinator.handleInput(.letters("nd"))
            coordinator.commitEditing(automatic: true)
            guard coordinator.previewedProject?.key == "SAND", coordinator.editTask == nil,
                  overlay.debugKeyHint == .pausedProject, await reads.sent.isEmpty else {
                return ["a space bypassed the exact project prompt"]
            }
            coordinator.handleInput(.escape)
            refresh([sand, rival])
            coordinator.handleInput(.letters("sand"))
            guard let timer = coordinator.editTask, overlay.debugKeyHint == nil else {
                return ["an unchanged exact winner lost its pause"]
            }
            coordinator.handleInput(.escape)
            await timer.value
            guard timer.isCancelled, await reads.sent.isEmpty else { return ["cancelled key started a request"] }
            refresh([rival, sand, moved])
            coordinator.handleInput(.letters("sand"))
            guard overlay.debugKeyHint == .pausedProject, coordinator.editTask == nil else {
                return ["a competing term bypassed the shared key prompt"]
            }
            coordinator.handleInput(.submit)
            guard let choice = overlay.debugChoice, choice.key == "SAND-3", choice.options == [.ppm, .pma],
                  choice.highlighted == nil, overlay.cancelTrackerChoice(), await reads.sent.isEmpty else {
                return ["confirming a literal key bypassed its owner choice"]
            }
        }
        for rival in [ProjectDescriptor(key: "OTHER2", name: "Second", aliases: [], tracker: .pma),
                      ProjectDescriptor(key: "DECOY", name: "Other", aliases: [], tracker: .pma)] {
            refresh([rival])
            for query in ["other", "other ", "oth er"] {
                for character in query {
                    coordinator.handleInput(character == " " ? .text(" ") : .letters(String(character)))
                }
                guard coordinator.editTask == nil else { return ["a missing project scheduled a timed lookup"] }
                coordinator.commitEditing(automatic: true)
                guard coordinator.previewedProject?.key == rival.key, coordinator.editTask == nil,
                      overlay.debugKeyHint == .pausedProject, overlay.selectedLine == ticket,
                      await reads.sent.isEmpty else { return ["a missing current key automatically reused its number"] }
                coordinator.handleInput(.escape)
            }
        }
        print("Spaces in a missing project key scheduled no lookup and kept the Return prompt")
        print("Missing current project keys kept their number until Return")
        print("Contested exact project keys waited for Return and kept the tracker choice unselected")
        for automatic in [false, true] {
            for list in [[salt, sand], [moved], [sand, moved], []] {
                refresh([sand, salt])
                coordinator.handleInput(.letters("sa"))
                guard coordinator.previewedProject?.key == "SAND", let task = coordinator.editTask else {
                    return ["missing scheduled preview"]
                }
                refresh(list)
                if automatic { await task.value }
                else { coordinator.handleInput(.submit); await task.value }
                guard coordinator.editTask == nil, overlay.selectedLine == ticket, overlay.debugTrackerFrame == frame,
                      await reads.sent.isEmpty else { return ["a catalog refresh redirected a ticket"] }
                if let first = list.first {
                    guard let choice = overlay.debugChoice, choice.key == "\(first.key)-3", choice.replacingProject == "SAND",
                          choice.highlighted == nil, choice.options == shared.routes(for: first.key),
                          overlay.debugChoiceKey(36), coordinator.editTask == nil else {
                        return ["a changed project or owner must wait for an explicit choice"]
                    }
                    if automatic {
                        coordinator.handleInput(.hyphen)
                        guard overlay.debugInput == "SA-", !overlay.isChoosingTracker else { return ["lost literal prefix"] }
                    } else {
                        coordinator.leaveInput()
                        coordinator.handleInput(.paste("4"))
                        guard overlay.debugChoice?.key == "\(first.key)-4", coordinator.editTask == nil else {
                            return ["a replacement number bypassed the changed destination"]
                        }
                    }
                } else {
                    guard overlay.debugKeyHint == .incomplete, overlay.debugInput == "sa" else { return ["missing project left a preview"] }
                    coordinator.handleInput(.hyphen)
                    guard overlay.debugInput == "SA-" else { return ["vanished project lost its prefix"] }
                }
                coordinator.handleInput(.escape)
            }
        }
        refresh([sand])
        coordinator.handleInput(.letters("sa"))
        coordinator.handleInput(.submit)
        refresh([moved])
        await coordinator.editTask?.value
        guard overlay.missedIssue?.tracker == nil, overlay.missedIssue?.project == "SAND", await reads.sent.isEmpty else {
            return ["a refresh after Return beat dispatch validation"]
        }
        overlay.dismissMiss()
        overlay.replacePinnedResults([ticket])
        refresh([sand])
        coordinator.handleInput(.letters("sa"))
        refresh([moved])
        await coordinator.editTask?.value
        guard let choice = overlay.debugChoice else { return ["missing owner confirmation"] }
        choice.answer(choice.id, .pma)
        await coordinator.editTask?.value
        let confirmed = CandidateSpec.issue(tracker: .pma, key: "SAND-3")
        guard await reads.sent == [confirmed], overlay.selectedLine?.source == "pma" else {
            return ["a changed owner must receive only the confirmed request"]
        }
        pauses = []
        // Only unrelated projects change while the 320 ms timer is pending.
        refresh([salt, moved])
        coordinator.handleInput(.letters("salt"))
        refresh([salt])
        await coordinator.editTask?.value
        await coordinator.editTask?.value
        guard pauses == [320_000_000], overlay.selectedLine?.key == "SALT-3",
              await reads.sent == [confirmed, .issue(tracker: .pma, key: "SALT-3")] else {
            return ["an unchanged destination lost automatic project entry"]
        }
        refresh([sand])
        let prior: [CandidateSpec] = [confirmed, .issue(tracker: .pma, key: "SALT-3")]
        for query in ["zzzz", String(repeating: "z", count: 36) + "s"] {
            coordinator.handleInput(.letters(query))
            guard overlay.isReviewingProject, coordinator.previewedProject?.key == "SAND", coordinator.editTask == nil,
                  overlay.debugTrackerFrame == frame, await reads.sent == prior else {
                return ["an unsupported guess scheduled a lookup or moved the card"]
            }
            coordinator.handleInput(.paste("4"))
            guard coordinator.editTask == nil, overlay.debugGuidance == .project, await reads.sent == prior else {
                return ["pasting a number silently confirmed an unrelated project"]
            }
            coordinator.handleInput(.escape)
        }
        coordinator.handleInput(.letters("z"))
        coordinator.handleInput(.backspace)
        coordinator.handleInput(.letters("sand"))
        guard let corrected = coordinator.editTask, overlay.debugKeyHint == nil else {
            return ["correcting an unrelated suggestion did not restore automatic matching"]
        }
        coordinator.handleInput(.escape)
        await corrected.value
        guard corrected.isCancelled, await reads.sent == prior else { return ["stale correction started a request"] }
        coordinator.handleInput(.letters("zz"))
        coordinator.handleInput(.hyphen)
        guard overlay.debugInput == "ZZ-", coordinator.editTask == nil else { return ["lost explicit project prefix"] }
        coordinator.handleInput(.escape)
        coordinator.handleInput(.letters("zzzz"))
        coordinator.handleInput(.submit)
        await coordinator.editTask?.value
        guard await reads.sent == prior + [.issue(tracker: .ppm, key: "SAND-3")],
              overlay.selectedLine?.key == "SAND-3" else { return ["Return did not apply the displayed project"] }
        refresh([salt])
        pauses = []
        coordinator.handleInput(.letters("slat"))
        guard let typo = coordinator.editTask, overlay.debugKeyHint == nil else { return ["typo lost automatic lookup"] }
        await typo.value
        await coordinator.editTask?.value
        guard pauses == [320_000_000], overlay.selectedLine?.key == "SALT-3" else { return ["typo changed the entry delay"] }
        refresh([sand])
        let earlier = await reads.sent
        let queued = await TrackerReadBudget.whileQueued {
            coordinator.handleInput(.paste("SAND-48"))
        } change: { refresh([moved]) }
        await coordinator.editTask?.value
        guard queued, let prompt = overlay.debugChoice, prompt.key == "SAND-48",
              prompt.options == [.pma], prompt.highlighted == nil, await reads.sent == earlier else {
            return ["a queued manual key did not wait for the new owner to be confirmed"]
        }
        coordinator.handleInput(.paste("49"))
        guard let updated = overlay.debugChoice, updated.key == "SAND-49", updated.options == [.pma],
              coordinator.editTask == nil, await reads.sent == earlier else {
            return ["a pasted number bypassed a queued owner confirmation"]
        }
        updated.answer(updated.id, .pma)
        await coordinator.editTask?.value
        guard await reads.sent == earlier + [.issue(tracker: .pma, key: "SAND-49")],
              overlay.selectedLine?.key == "SAND-49" else { return ["the confirmed queued key did not resolve"] }
        // A visible verified ticket continues on its own tracker even when
        // another profile has taken over the project in discovery.
        pauses = []
        coordinator.handleInput(.digits("50"))
        refresh([sand])
        await coordinator.editTask?.value
        await coordinator.editTask?.value
        guard pauses == [250_000_000], overlay.selectedLine?.key == "SAND-50",
              overlay.selectedLine?.source == "pma" else { return ["visible number continuation was redirected"] }
        // Discovery now lists only ppm for the visible ticket on pma.
        // Project arrows can wrap to the exact same key, even after removal.
        let beforeWrap = await reads.sent
        let visible = overlay.selectedLine
        for connections in [TrackerConnection.defaults, TrackerConnection.defaults.filter { $0.tracker == .ppm }] {
            shared.replace(connections: connections, projects: [sand], persist: false)
            for direction in [-1, 1] {
                coordinator.cycleProject(direction)
                guard let choice = overlay.debugChoice, choice.key == "SAND-50", choice.highlighted == nil,
                      choice.previousTracker == .pma, choice.options == [.ppm], choice.verified,
                      coordinator.editTask == nil, overlay.cancelTrackerChoice() else {
                    return ["project wrap did not ask before changing the visible tracker"]
                }
                choice.answer(choice.id, .ppm)
                guard overlay.selectedLine == visible, coordinator.editTask == nil, await reads.sent == beforeWrap,
                      ResolutionContext.load(defaults: defaults).lastSeenTracker == .pma else {
                    return ["cancelled project wrap replaced the visible ticket"]
                }
            }
        }
        // The formerly visible owner is now disabled. A bare number
        // cannot continue there, but it still needs a choice to move.
        coordinator.handleInput(.paste("52"))
        guard let disabled = overlay.debugChoice, disabled.key == "SAND-52", disabled.previousTracker == .pma,
              disabled.options == [.ppm], disabled.highlighted == nil, coordinator.editTask == nil,
              await reads.sent == beforeWrap, overlay.cancelTrackerChoice() else {
            return ["a disabled visible tracker silently redirected a new number"]
        }
        // A refresh can also finish before typing starts. The project
        // preview then stays stable while reusing the visible number.
        refresh([sand])
        for automatic in [false, true] {
            coordinator.handleInput(.letters(automatic ? "snad" : "sa"))
            guard let pause = coordinator.editTask else { return ["missing project pause after refresh"] }
            if !automatic { coordinator.handleInput(.submit) }
            await pause.value
            guard let choice = overlay.debugChoice, choice.key == "SAND-50",
                  choice.previousTracker == .pma, choice.options == [.ppm], choice.highlighted == nil,
                  coordinator.editTask == nil, overlay.selectedLine == visible, await reads.sent == beforeWrap else {
                return ["a project suggestion changed the visible tracker without confirmation"]
            }
            coordinator.handleInput(.paste("51"))
            guard let correction = overlay.debugChoice, correction.key == "SAND-51", correction.options == [.ppm],
                  correction.highlighted == nil, coordinator.editTask == nil, await reads.sent == beforeWrap,
                  overlay.cancelTrackerChoice() else { return ["a correction bypassed the tracker change prompt"] }
        }
        refresh([sand, moved])
        coordinator.cycleProject(-1)
        guard let sharedChoice = overlay.debugChoice, sharedChoice.options == [.ppm, .pma],
              sharedChoice.highlighted == nil, overlay.cancelTrackerChoice() else {
            return ["shared project wrap lost its tracker options"]
        }
        refresh([sand])
        coordinator.cycleProject(1)
        guard let confirmed = overlay.debugChoice, confirmed.options == [.ppm] else {
            return ["missing tracker change after cancellation"]
        }
        confirmed.answer(confirmed.id, .ppm)
        await coordinator.editTask?.value
        refresh([sand, salt])
        coordinator.cycleProject(1)
        await coordinator.editTask?.value
        guard await reads.sent == beforeWrap + [.issue(tracker: .ppm, key: "SAND-50"),
                                                .issue(tracker: .pma, key: "SALT-50")],
              overlay.selectedLine?.key == "SALT-50", overlay.selectedLine?.source == "pma" else {
            return ["confirmed tracker or ordinary project change failed"]
        }
        // The empty card shows only the saved project. A different owner
        // still needs confirmation, whether the pin came from hover or entry.
        let moves = [(moved, sand, true), (moved, sand, false), (sand, moved, true), (sand, moved, false)]
        for (index, move) in moves.enumerated() {
            let (origin, destination, manual) = move
            let owner = destination.tracker
            coordinator.closePinned()
            refresh([origin])
            let number = 710 + index * 10
            let key = "SAND-\(number)"
            if manual {
                coordinator.performManualLookup()
                coordinator.handleInput(.paste(key))
                await coordinator.editTask?.value
            } else {
                let shown = TicketLine(key: key, state: "open", title: "Synthetic", source: origin.tracker.rawValue)
                overlay.showExploration([shown], status: nil, near: center)
            }
            let saved = PinnedTicketContext(project: "SAND", number: number)
            guard PinnedTicketContext.load(defaults: defaults) == saved,
                  saved.verifiedTracker(defaults: defaults) == origin.tracker else { return ["lost the saved ticket's tracker"] }
            coordinator.closePinned()
            refresh([destination])
            coordinator.performManualLookup()
            let before = await reads.sent
            for action in 0..<6 {
                switch action {
                case 0: coordinator.handleInput(.digits(String(number)))
                case 1: coordinator.handleInput(.paste(String(number)))
                case 2: coordinator.cycleProject(-1)
                case 3: coordinator.cycleProject(1)
                case 4: coordinator.handleInput(.letters("sa")); coordinator.handleInput(.submit)
                default: coordinator.handleInput(.letters("snad"))
                }
                await coordinator.editTask?.value
                guard let choice = overlay.debugChoice, choice.key == key, choice.previousTracker == origin.tracker,
                      choice.options == [owner], choice.highlighted == nil, overlay.selectedLine == nil,
                      coordinator.editTask == nil, await reads.sent == before, overlay.cancelTrackerChoice() else {
                    return ["saved ticket changed tracker on action \(action) after \(manual ? "entry" : "hover")"]
                }
            }
            // The resolver keeps an in-memory cache even with a fake
            // transport. Exercise new reads for both sources of a pin.
            let correction = String(number + 2), followUp = String(number + 3)
            coordinator.handleInput(.paste(String(number + 1)))
            coordinator.handleInput(.paste(correction))
            guard let next = overlay.debugChoice, next.key == "SAND-" + correction, next.options == [owner],
                  next.highlighted == nil, await reads.sent == before else { return ["lost saved tracker during correction"] }
            next.answer(next.id, owner)
            await coordinator.editTask?.value
            let confirmedReads = before + [.issue(tracker: owner, key: next.key)]
            guard overlay.selectedLine?.key == next.key, overlay.selectedLine?.source == owner.rawValue,
                  await reads.sent == confirmedReads else { return ["missing confirmed correction \(correction)"] }
            coordinator.closePinned()
            coordinator.performManualLookup()
            coordinator.handleInput(.paste(followUp))
            await coordinator.editTask?.value
            let followingKey = "SAND-" + followUp
            guard overlay.selectedLine?.key == followingKey, overlay.selectedLine?.source == owner.rawValue,
                  await reads.sent == confirmedReads + [.issue(tracker: owner, key: followingKey)] else {
                return ["missing same-owner number \(followUp) after reopening"]
            }
            // Refresh again while the old prompt is open. It cannot
            // authorize the new route or leave a retry behind.
            coordinator.closePinned()
            coordinator.performManualLookup()
            let prior = await reads.sent
            refresh([origin])
            coordinator.handleInput(.paste(String(number + 4)))
            guard let stale = overlay.debugChoice, stale.options == [origin.tracker],
                  stale.highlighted == nil, await reads.sent == prior else { return ["missing reverse confirmation"] }
            refresh([destination])
            stale.answer(stale.id, origin.tracker)
            await coordinator.editTask?.value
            guard overlay.debugRetry == nil, overlay.selectedLine == nil,
                  overlay.missedIssue?.tracker == nil, await reads.sent == prior else {
                return ["a retired saved-ticket choice triggered a read or a retry"]
            }
        }
        coordinator.traceDetourEvents()
        // A miss on a different project keeps the pin. Going back
        // through that miss must still check the pin's original owner.
        for (index, move) in moves.enumerated() {
            let (origin, destination, legacy) = move
            let miss = ProjectDescriptor(key: "MISSING", name: "Missing", aliases: [], tracker: origin.tracker)
            for typing in [false, true] {
                coordinator.closePinned()
                let number = 810 + 2 * index + (typing ? 1 : 0)
                let saved = PinnedTicketContext(project: "SAND", number: number)
                saved.persist(defaults: defaults, verifiedBy: origin.tracker)
                if legacy { defaults.set(destination.tracker.rawValue, forKey: "lastSeenTracker") }
                refresh([destination, miss])
                coordinator.performManualLookup()
                let before = await reads.sent
                coordinator.cycleProject(1)
                let trace = DetourTrace(coordinator)
                coordinator.detourTrace = trace
                await trace.task?.value
                coordinator.detourTrace = nil
                let request = CandidateSpec.issue(tracker: origin.tracker, key: "MISSING-\(number)")
                let expected = before + [request]
                // Observe the card and panel together after the edit task, before
                // yielding to the reader. These flags describe the check, not reply time.
                let missed = overlay.missedIssue
                let storedPin = PinnedTicketContext.load(defaults: defaults)
                let visible = overlay.isVisible
                let focused = overlay.isActive
                let choosing = overlay.isChoosingTracker
                let traceDetails = trace.summary(coordinator)
                let sent = await reads.sent
                guard missed?.project == miss.key, missed?.number == number, storedPin == saved, sent == expected else {
                    // Report every mismatch, without logging ticket keys or tracker names.
                    let detail = [
                        "miss present \(missed != nil)",
                        "project matched \(missed?.project == miss.key)",
                        "number matched \(missed?.number == number)",
                        "pin preserved \(storedPin == saved)",
                        "reads matched \(sent == expected)",
                        "prior reads intact \(sent.starts(with: before))",
                        "new reads \(sent.count - before.count)",
                        "expected request seen \(sent.dropFirst(before.count).contains(request))",
                        "visible \(visible)",
                        "focused \(focused)",
                        "pending choice \(choosing)",
                        traceDetails
                    ].joined(separator: ", ")
                    return ["missing project detour \(number) failed (\(detail))"]
                }
                if typing { coordinator.handleInput(.letters("sand")); coordinator.handleInput(.submit) }
                else { coordinator.cycleProject(-1) }
                await coordinator.editTask?.value
                guard let back = overlay.debugChoice, back.key == "SAND-\(number)", back.options == [destination.tracker],
                      back.previousTracker == (legacy ? nil : origin.tracker), back.highlighted == nil,
                      coordinator.editTask == nil, await reads.sent == expected, overlay.cancelTrackerChoice() else {
                    return ["returning from a miss silently changed the saved tracker for \(number)"]
                }
            }
        }
        print("Saved tracker survived a miss and a return by project arrow or name in both directions")
        coordinator.closePinned()
        refresh([sand])
        coordinator.performManualLookup()
        let priorReads = await reads.sent
        for stale in [nil, "ppm", "pma", ["ticket": "SAND-7", "tracker": "ppm"]] as [Any?] {
            defaults.set(stale, forKey: "lastSeenTracker")
            coordinator.handleInput(.paste("76"))
            guard let choice = overlay.debugChoice, choice.options == [.ppm], choice.previousTracker == nil,
                  choice.highlighted == nil, coordinator.editTask == nil, await reads.sent == priorReads,
                  overlay.cancelTrackerChoice() else { return ["a legacy or unrelated tracker authorized a saved number"] }
        }
        coordinator.handleInput(.paste("SAND-77"))
        await coordinator.editTask?.value
        guard await reads.sent == priorReads + [.issue(tracker: .ppm, key: "SAND-77")],
              overlay.selectedLine?.key == "SAND-77" else { return ["a saved tracker blocked an explicit key"] }
        print("Reopened manual and hover tickets asked before changing trackers and preserved confirmed routing")
        print("Project arrows and suggestions asked before switching the same ticket to a new tracker")
        print("Unrelated project guesses waited for Return and a transposition applied after 320 ms")
        print("Project preview refresh: 8 changed or missing routes, zero automatic reads, stable 320 ms pause")
        let renamed = await coordinator.checkRenamedProjects(near: center) { await reads.sent }
        guard renamed.isEmpty else { return renamed }
        return await coordinator.checkDetourTrace { await reads.sent }
    }

    private func checkRenamedProjects(near center: CGPoint, history: () async -> [CandidateSpec]) async -> [String] {
        func refresh(_ list: [ProjectDescriptor]) {
            TrackerDirectory.shared.replace(connections: TrackerConnection.defaults, projects: list, persist: false)
        }
        // A historical request can display a canonical reply. Keep the saved
        // binding literal, but protect both spellings when reusing the number.
        let moves: [(Tracker, Tracker, Bool)] = [(.pma, .ppm, true), (.pma, .ppm, false),
                                                 (.ppm, .pma, true), (.ppm, .pma, false)]
        for (index, move) in moves.enumerated() {
            let (origin, destination, historical) = move
            let number = 910 + index
            let project = historical ? "GLINT" : "NUNCID"
            let key = "\(project)-\(number)"
            let canonical = "NUNCID-\(number)"
            let original = ProjectDescriptor(key: "NUNCID", name: "Nuncid", aliases: [], tracker: origin)
            let changed = ProjectDescriptor(key: "NUNCID", name: "Nuncid", aliases: [], tracker: destination)
            closePinned()
            refresh([original])
            performManualLookup()
            handleInput(.paste(key))
            await editTask?.value
            let pin = PinnedTicketContext(project: project, number: number)
            guard overlay.selectedLine?.key == canonical, PinnedTicketContext.load(defaults: entryDefaults) == pin,
                  pin.verifiedTracker(defaults: entryDefaults) == origin else {
                return ["a historical reply rewrote the saved binding for \(number)"]
            }
            closePinned()
            refresh([changed])
            performManualLookup()
            let other = historical ? "NUNCID" : "GLINT"
            let previous = priorOwner(for: other, reusingContext: true)
            let before = await history()
            guard previous.tracker == origin, !previous.confirm else { return ["lost prior owner for \(number)"] }
            func asked(_ owner: Tracker?) -> Bool {
                guard let choice = overlay.debugChoice, choice.key == canonical, choice.highlighted == nil,
                      choice.previousTracker == owner, choice.options == [destination],
                      editTask == nil else { return false }
                return overlay.cancelTrackerChoice()
            }
            for action in 0..<4 {
                switch action {
                case 0: cycleProject(-1)
                case 1: cycleProject(1)
                default:
                    handleInput(.letters(action == 2 ? "glin" : "nunc"))
                    handleInput(.submit)
                }
                guard asked(origin), await history() == before,
                      pin.verifiedTracker(defaults: entryDefaults) == origin else {
                    return ["renamed project switched tracker on action \(action) for \(number)"]
                }
            }
            if historical {
                entryDefaults.set(destination.rawValue, forKey: "lastSeenTracker")
                cycleProject(1)
                guard asked(nil) else { return ["a legacy rename authorized a tracker for \(number)"] }
                let line = TicketLine(key: key, state: "open", title: "Synthetic", source: origin.rawValue)
                overlay.showExploration([line], status: nil, near: center)
                cycleProject(-1)
                guard asked(origin) else { return ["a visible historical ticket moved for \(number)"] }
                overlay.showPinnedStatus("Missing", miss: .init(project: project, number: number, tracker: origin))
                cycleProject(1)
                guard asked(origin), await history() == before else { return ["a historical miss moved for \(number)"] }
            }
            refresh([original])
            cycleProject(1)
            await editTask?.value
            guard overlay.debugChoice == nil, overlay.selectedLine?.key == canonical,
                  overlay.selectedLine?.source == origin.rawValue else {
                return ["a same-owner rename required confirmation for \(number)"]
            }
        }
        let competing = ProjectDescriptor(key: "OTHER", name: "Other", aliases: ["glint", "nuncid"], tracker: .pma)
        refresh([competing])
        guard let last = currentContext?.number else { return ["lost the canonical ticket"] }
        let prior = await history()
        func typeProject(_ query: String) {
            for character in query {
                if let event = PinnedInputEvent.typed(String(character)) { handleInput(event) }
            }
        }
        for (query, expected) in [("glint", "GLINT"), ("glint ", "GLINT"), ("gl int", "GLINT"),
                                  ("nuncid", "NUNCID"), ("nún cid", "NUNCID")] {
            typeProject(query)
            guard editTask == nil, overlay.debugKeyHint == .pausedProject else {
                return ["competing rename lacked the Return hint"]
            }
            commitEditing(automatic: true)
            guard editTask == nil, overlay.debugChoice == nil, await history() == prior else {
                return ["a competing rename applied on the timer"]
            }
            handleInput(.submit)
            guard let choice = overlay.debugChoice, choice.replacingProject == expected,
                  choice.highlighted == nil, choice.key == "OTHER-\(last)", editTask == nil,
                  overlay.cancelTrackerChoice(), await history() == prior else {
                return ["a competing search hint overrode a declared project name"]
            }
        }
        handleInput(.paste("https://pm.barta.cm/issues/GLINT-920"))
        await editTask?.value
        guard overlay.selectedLine?.key == "NUNCID-920", overlay.selectedLine?.source == "ppm",
              await history() == prior + [.issue(tracker: .ppm, key: "GLINT-920")] else {
            return ["a historical link lost its explicit tracker"]
        }
        for github in [false, true] {
            closePinned()
            for key in PinnedTicketContext.storedKeys { entryDefaults.removeObject(forKey: key) }
            if github {
                let run = TicketLine(key: "Run 73", state: "open", title: "Synthetic run", source: "gh")
                overlay.showExploration([run], status: nil, near: center)
            } else {
                performManualLookup()
            }
            let before = await history()
            typeProject("glint")
            guard editTask == nil, overlay.debugKeyHint == .pausedProject else {
                return ["a competing project armed a timer before the first number"]
            }
            commitEditing(automatic: true)
            handleInput(.digits("42"))
            guard editTask == nil, editState.appliedProject == nil, currentContext == nil,
                  PinnedTicketContext.load(defaults: entryDefaults) == nil, await history() == before else {
                return ["digits used an unconfirmed competing project"]
            }
            handleInput(.escape)
            typeProject("gl int")
            handleInput(.submit)
            guard editState.appliedProject == "OTHER", editTask == nil, await history() == before else {
                return ["Return did not explicitly choose the competing project"]
            }
            let digits = github ? "922" : "921"
            handleInput(.digits(digits))
            handleInput(.submit)
            await editTask?.value
            guard overlay.selectedLine?.key == "OTHER-\(digits)",
                  await history() == before + [.issue(tracker: .pma, key: "OTHER-\(digits)")] else {
                return ["missing confirmed project after the first number"]
            }
        }
        print("Competing historical spellings waited for Return before and after the first number")
        print("Renamed projects required confirmation before changing trackers and preserved the original binding")
        return []
    }

    private static func checkManualRetry(near center: CGPoint, defaults: UserDefaults) async -> [String] {
        actor Reads {
            var sent: [CandidateSpec] = []
            func read(_ spec: CandidateSpec) -> TicketLine? {
                let recovered = sent.contains(spec)
                sent.append(spec)
                guard recovered else { return nil }
                switch spec {
                case let .issue(tracker, key):
                    return TicketLine(key: key, state: "open", title: "Recovered", source: tracker.rawValue)
                case .pullRequest, .workflowRun:
                    return TicketLine(key: spec.cacheKey, state: "open", title: "Recovered", source: "gh")
                }
            }
        }
        let directory = TrackerDirectory.shared
        let saved = (directory.connections, directory.projects)
        defer { directory.replace(connections: saved.0, projects: saved.1, persist: false) }
        let project = ProjectDescriptor(key: "OTHER", name: "Synthetic", aliases: [], tracker: .pma)
        directory.replace(connections: TrackerConnection.defaults, projects: [project], persist: false)
        let targets: [(String, CandidateSpec)] = [
            ("https://pm.barta.cm/issues/OTHER-65", .issue(tracker: .ppm, key: "OTHER-65")),
            ("https://github.com/example/demo/pull/42", .pullRequest(number: 42, repo: "example/demo")),
            ("https://github.com/example/demo/actions/runs/43", .workflowRun(id: 43, repo: "example/demo"))
        ]
        let unavailable = HoverCoordinator(testResolver: TicketResolver(withoutToolsForTesting: ()), defaults: defaults)
        let card = unavailable.overlay
        defer { card.hide() }
        card.showExploration([], status: "Ready", near: center)
        let messages = ["Can’t find paimos · OTHER-65 on ppm", "Can’t find gh · PR 42 in example/demo",
                        "Can’t find gh · Run 43 in example/demo"]
        for ((reference, spec), message) in zip(targets, messages) {
            let github: Bool
            if case .issue = spec { github = false } else { github = true }
            for _ in 0..<2 {
                unavailable.handleInput(.paste(reference))
                await unavailable.editTask?.value
                guard card.debugVisibleStatus == message, card.debugRetry != nil,
                      unavailable.activity.text == (github ? "Can’t find gh" : "Can’t find paimos"),
                      card.hasGitHubEntry == github, card.missedIssue?.tracker == (github ? nil : .ppm) else {
                    return ["missing local command lost the cause or original manual destination"]
                }
            }
            card.debugRetry?()
            await unavailable.editTask?.value
            guard card.debugVisibleStatus == message, card.debugRetry != nil else {
                return ["missing command retry lost its target"]
            }
        }
        card.hide()
        print("Missing paimos and gh identified for ticket, pull request and run with scoped retry")

        let labels = ["OTHER-65 on ppm", "PR 42 in example/demo", "Run 43 in example/demo"]
        for (error, heading) in [(TicketResolver.ReadFailure.timedOut, "Lookup timed out"),
                                 (.oversized, "Reply too large"), (.unverified, "Reply not verified")] {
            let attempts = Reads()
            let reader = TicketResolver(lookupForTesting: { spec in
                guard let line = await attempts.read(spec) else { throw error }
                return line
            })
            let setup = HoverCoordinator(testResolver: reader, defaults: defaults)
            let panel = setup.overlay
            defer { panel.hide() }
            panel.showExploration([], status: "Ready", near: center)
            var sent: [CandidateSpec] = []
            for ((reference, spec), label) in zip(targets, labels) {
                sent.append(spec)
                let attemptsBeforeRetry: Int
                switch (error, spec) {
                case (.unverified, .pullRequest), (.oversized, _): attemptsBeforeRetry = 1
                default: attemptsBeforeRetry = 2
                }
                for _ in 0..<attemptsBeforeRetry {
                    setup.handleInput(.paste(reference))
                    await setup.editTask?.value
                    guard panel.debugVisibleStatus == heading + " · " + label, setup.activity.text == heading,
                          panel.debugRetry != nil, await attempts.sent == sent else {
                        return ["local failure lost its reason, destination or cooldown"]
                    }
                }
                panel.debugRetry?()
                await setup.editTask?.value
                sent.append(spec)
                guard panel.selectedLine?.title == "Recovered", panel.debugRetry == nil,
                      await attempts.sent == sent else { return ["local failure did not retry on the same destination"] }
            }
        }
        print("Timeout and size limit preserved manual destinations and immediate retries")
        print("Unverified replies kept the manual target, cooldown and explicit retry")

        let reads = Reads()
        let resolver = TicketResolver(lookupForTesting: { await reads.read($0) })
        let coordinator = HoverCoordinator(testResolver: resolver, defaults: defaults)
        let overlay = coordinator.overlay
        defer { overlay.hide() }
        overlay.showExploration([], status: "Ready", near: center)

        var expected: [CandidateSpec] = []
        for (reference, spec) in targets {
            coordinator.handleInput(.paste(reference))
            await coordinator.editTask?.value
            expected.append(spec)
            guard let stale = overlay.debugRetry, await reads.sent == expected,
                  overlay.debugVisibleStatus?.hasPrefix("No verified match for ") == true else {
                return ["ordinary manual failure should offer a retry without a tool diagnosis"]
            }
            coordinator.handleInput(.paste(reference))
            await coordinator.editTask?.value
            stale()
            guard let retry = overlay.debugRetry, await reads.sent == expected else {
                return ["ordinary paste must reuse the miss and retire its old action"]
            }
            retry()
            retry()
            guard overlay.retryPending, overlay.debugRetry == nil, let pending = coordinator.editTask else {
                return ["retry must disable itself before reading"]
            }
            await pending.value
            expected.append(spec)
            retry()
            guard overlay.selectedLine?.title == "Recovered", !overlay.retryPending, overlay.debugRetry == nil,
                  await reads.sent == expected else { return ["manual retry did not recover on exactly one original destination"] }
        }

        for (index, action) in ["draft", "escape", "navigate", "changed", "cancel", "hide", "forget"].enumerated() {
            if !overlay.isVisible { overlay.showExploration([], status: "Ready", near: center) }
            let key = "OTHER-\(index + 70)"
            coordinator.handleInput(.paste(key))
            await coordinator.editTask?.value
            expected.append(.issue(tracker: .pma, key: key))
            guard let retry = overlay.debugRetry else { return ["missing manual retry before \(action)"] }
            switch action {
            case "draft":
                coordinator.handleInput(.digits("9"))
                coordinator.handleInput(.escape)
            case "escape": coordinator.handleInput(.escape)
            case "navigate": overlay.advanceCaptureProbe()
            case "changed":
                directory.replace(connections: [TrackerConnection.defaults[0]], projects: [], persist: false)
                retry()
                guard overlay.debugVisibleStatus?.hasPrefix("Trackers changed") == true,
                      overlay.missedIssue?.project == "OTHER", overlay.missedIssue?.tracker == nil else {
                    return ["changed connection did not retire the destination"]
                }
                directory.replace(connections: TrackerConnection.defaults, projects: [project], persist: false)
            case "cancel":
                retry()
                guard let pending = coordinator.editTask else { return ["retry must start before cancellation"] }
                coordinator.handleInput(.escape)
                await pending.value
                guard pending.isCancelled else { return ["Escape should cancel a pending retry"] }
            case "hide": coordinator.endExploration()
            default: _ = await coordinator.clearCache(defaults: defaults).value
            }
            retry()
            await coordinator.editTask?.value
            guard overlay.debugRetry == nil, !overlay.retryPending, await reads.sent == expected else {
                return ["stale retry survived \(action)"]
            }
            overlay.dismissMiss()
        }
        return []
    }

    private static func checkSingleManualResult(near center: CGPoint) async -> [String] {
        let suite = "NuncidSelfTests.SingleResult.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["missing Single ticket fixture"] }
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = TrackerDirectory(connections: TrackerConnection.defaults, projects: [], persists: false)
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let typing = AsyncStream<Void>.makeStream()
        let resolver = TicketResolver(lookupForTesting: { spec in
            guard case let .issue(tracker, key) = spec else { return nil }
            if key == "VIEW-2" {
                started.continuation.finish()
                for await _ in finish.stream {}
            }
            return TicketLine(key: key, state: "open", title: "Synthetic", source: tracker.rawValue)
        })
        let coordinator = HoverCoordinator(testResolver: resolver, defaults: defaults)
        let card = coordinator.overlay
        defer {
            coordinator.resetEditing()
            typing.continuation.finish()
            finish.continuation.finish()
            card.hide()
        }
        card.debugSetBrowsing(false)
        card.showExploration([], status: "Look up a ticket", near: center)
        card.pin()
        guard card.debugOnProbeDisplay else { return ["Single ticket fixture left the probe display"] }
        coordinator.resolveDirect(project: "VIEW", number: 1, explicitTracker: .ppm, directory: directory)
        guard card.debugInputVisible, card.debugKeyHint == .resolving else { return ["pending key disappeared"] }
        await coordinator.editTask?.value
        guard let first = card.selectedLine, first.key == "VIEW-1", card.debugInput == first.key,
              card.debugCompletion == coordinator.directGeneration, !card.debugInputVisible else {
            return ["Single ticket repeated a completed key"]
        }
        card.debugSetBrowsing(true)
        guard card.debugInputVisible else { return ["Browse lost its retained key"] }
        card.debugSetBrowsing(false)
        card.showGuidance(.number)
        guard !card.debugInputVisible, card.dismissGuidance() else { return ["guidance restored a duplicate"] }
        coordinator.handleInput(.digits("1"))
        guard card.debugInputVisible, card.debugInput == first.key, card.debugCompletion == nil,
              coordinator.editState.numberBuffer == "1" else { return ["same-key edit hidden or appended"] }
        coordinator.escapeInspection()
        coordinator.resolveDirect(project: "VIEW", number: 1, explicitTracker: .ppm, directory: directory)
        guard card.debugInputVisible, card.debugKeyHint == .resolving, card.debugCompletion == nil else {
            return ["a repeated lookup did not expose its pending key"]
        }
        await coordinator.editTask?.value
        guard !card.debugInputVisible, card.debugCompletion == coordinator.directGeneration else {
            return ["cached confirmation did not retire the repeated entry"]
        }
        coordinator.resolveDirect(project: "VIEW", number: 2, explicitTracker: .ppm, directory: directory)
        guard let pending = coordinator.editTask else { return ["missing second manual request"] }
        for await _ in started.stream {}
        coordinator.entryPause = { _ in for await _ in typing.stream {} }
        coordinator.handleInput(.digits("1"))
        finish.continuation.finish()
        await pending.value
        guard pending.isCancelled, card.selectedLine == first, card.debugInput == first.key, card.debugInputVisible,
              card.debugCompletion == nil else { return ["late reply hid the replacement draft"] }
        coordinator.escapeInspection()
        card.showVerifiedIssue(first, key: first.key, generation: coordinator.directGeneration)
        card.replacePinnedResults([TicketLine(key: first.key, state: "open", title: "Other owner", source: "pma")])
        card.replacePinnedResults([first])
        guard card.debugCompletion == nil, card.debugInput == nil else { return ["old completion survived owner change"] }
        let renamed = TicketLine(key: "NUNCID-1", state: "open", title: "Renamed", source: "ppm")
        card.showVerifiedIssue(renamed, key: "GLINT-1", generation: coordinator.directGeneration)
        guard card.debugInputVisible else { return ["a distinct requested key was hidden"] }
        print("Single ticket retired only the verified duplicate and kept identical edits through late replies")
        return []
    }

    private static func checkEntryCancellation(near center: CGPoint, defaults: UserDefaults) async -> [String] {
        let first = TicketLine(key: "VIEW-1", state: "open", title: "First result", source: "ppm")
        let next = TicketLine(key: "VIEW-2", state: "open", title: "Next result", source: "ppm")
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        defer { finish.continuation.finish() }
        let resolver = TicketResolver(lookupForTesting: { _ in
            started.continuation.finish()
            for await _ in finish.stream {}
            return TicketLine(key: "VIEW-3", state: "open", title: "Late result", source: "ppm")
        })
        let coordinator = HoverCoordinator(testResolver: resolver, defaults: defaults)
        let overlay = coordinator.overlay
        let menu = coordinator.activity
        overlay.showExploration([first, next], status: nil, near: center)
        defer { overlay.hide() }
        coordinator.resolveDirect(project: "VIEW", number: 3, explicitTracker: .ppm)
        guard let pending = coordinator.editTask, menu.text == "Resolving VIEW-3…" else {
            return ["missing pending lookup before result navigation"]
        }
        for await _ in started.stream {}
        overlay.advanceCaptureProbe()
        guard pending.isCancelled, menu.text == first.title, overlay.debugInput == nil else {
            return ["navigation left an interrupted key or lookup in the menu"]
        }
        overlay.finishNavigationProbe()
        finish.continuation.finish()
        await pending.value
        guard menu.text == next.title, overlay.selectedLine == next, coordinator.editTask == nil else {
            return ["a late lookup replaced the new selection"]
        }
        overlay.retreatCaptureProbe()
        coordinator.handleInput(.digits("9"))
        overlay.finishNavigationProbe()
        guard menu.text == "Pinned · editing", overlay.debugInput == "VIEW-9", overlay.selectedLine == next else {
            return ["queued navigation erased newer input"]
        }
        coordinator.handleInput(.escape)
        // A single card still takes the navigation path, with no later
        // selection callback to clean it up. Cancel before request dispatch.
        overlay.replacePinnedResults([next])
        for (input, message) in [("https://github.com/example/demo/pull/42", "Checking PR 42…"),
                                 ("https://github.com/example/demo/actions/runs/43", "Checking Run 43…")] {
            coordinator.handleInput(.paste(input))
            guard let task = coordinator.editTask, menu.text == message else { return ["missing GitHub activity"] }
            overlay.retreatCaptureProbe()
            await task.value
            guard task.isCancelled, menu.text == next.title, overlay.debugInput == nil else {
                return ["navigation with a single result left a pending GitHub read"]
            }
        }
        coordinator.handleInput(.digits("9"))
        coordinator.handleInput(.escape)
        guard menu.text == next.title else { return ["Escape left the menu in editing mode"] }
        coordinator.handleInput(.digits("3"))
        coordinator.handleInput(.backspace)
        guard menu.text == next.title else { return ["deleting the last digit left a stale activity"] }
        coordinator.resolveDirect(project: "VIEW", number: 4, explicitTracker: .ppm)
        guard let cancelled = coordinator.editTask else { return ["missing interrupted request"] }
        let newer = "Detection paused · Display unavailable"
        menu.status(newer)
        overlay.advanceCaptureProbe()
        await cancelled.value
        guard cancelled.isCancelled, menu.text == newer, overlay.debugInput == nil else {
            return ["navigation overwrote a newer detection status"]
        }
        return []
    }

    private static func checkTicketEscape(near center: CGPoint, defaults: UserDefaults) async -> [String] {
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        defer { finish.continuation.finish() }
        let directory = TrackerDirectory(connections: TrackerConnection.defaults, projects: [], persists: false)
        let resolver = TicketResolver(lookupForTesting: { spec in
            guard case let .issue(tracker, key) = spec else { return nil }
            if key == "OTHER-47" { return nil }
            if key == "NEXT-2" {
                started.continuation.finish()
                for await _ in finish.stream {}
            }
            return TicketLine(key: key, state: "open", title: "Synthetic", source: tracker.rawValue)
        })
        let coordinator = HoverCoordinator(testResolver: resolver, defaults: defaults)
        let card = coordinator.overlay
        let first = TicketLine(key: "VIEW-1", state: "open", title: "First result", source: "ppm")
        card.showExploration([first], status: nil, near: center)
        card.pin()
        defer { card.hide() }
        let pin = PinnedTicketContext(project: "VIEW", number: 1)
        pin.persist(defaults: defaults, verifiedBy: .ppm)
        card.onInput = { [weak coordinator] in coordinator?.handleInput($0) }
        for local in [true, false] {
            for prefix in [false, true] {
                coordinator.detection.toggle()
                if prefix { coordinator.editState.rememberProject("NEXT", typedPrefix: "next") }
                coordinator.handleInput(.digits("9"))
                guard let timer = coordinator.editTask,
                      card.debugInput == (prefix ? "NEXT-9" : "VIEW-9"),
                      card.debugEditingKey(51), card.debugEditingKey(51, release: true),
                      card.debugInput == nil, !card.acceptsEntrySpace(), coordinator.editTask == nil,
                      coordinator.previewedNumber == nil, timer.isCancelled else {
                    return ["last digit did not clear the visible draft and cancel its pause"]
                }
                if local {
                    guard card.debugEditingKey(53) else { return ["card missed Escape"] }
                } else { coordinator.escapeInspection() }
                await timer.value
                guard !coordinator.detection.enabled, !coordinator.editState.hasInput,
                      coordinator.editState.appliedProject == nil, !coordinator.editState.canContinueWithHyphen,
                      card.isSticky, card.isVisible, card.selectedLine == first, card.debugInput == nil,
                      PinnedTicketContext.load(defaults: defaults) == pin else {
                    return ["an erased number retained an interrupted project or disturbed the pin"]
                }
            }
        }
        coordinator.detection.toggle()
        coordinator.handleInput(.digits("93"))
        coordinator.handleInput(.backspace)
        guard card.debugInput == "VIEW-9", card.debugEditingKey(53), card.debugEditingKey(53, repeated: true),
              coordinator.detection.enabled, card.debugInput == nil, coordinator.editTask == nil else {
            return ["Escape after a partial deletion did not clear just the draft"]
        }
        coordinator.escapeInspection()
        guard !coordinator.detection.enabled else { return ["second Escape did not stop detection"] }
        for miss in [true, false] {
            coordinator.detection.toggle()
            if miss {
                card.showPinnedStatus("No verified match for OTHER-44",
                                      miss: .init(project: "OTHER", number: 44, tracker: .pma))
                coordinator.handleInput(.digits("9"))
                guard card.debugInput == "OTHER-9" else { return ["missing correctable miss"] }
            } else {
                card.replacePinnedResults([first])
                coordinator.resolveDirect(project: "NEXT", number: 7, explicitTracker: .pma, directory: directory)
                coordinator.editState.rememberProject("NEXT", typedPrefix: "nex")
                guard let pending = coordinator.editTask else { return ["missing project continuation"] }
                coordinator.handleInput(.text("."))
                guard pending.isCancelled else { return ["separator did not interrupt the project"] }
            }
            coordinator.handleInput(.backspace)
            coordinator.escapeInspection()
            coordinator.handleInput(.digits("7"))
            guard !coordinator.detection.enabled, card.missedIssue == nil, card.debugInput == "VIEW-7",
                  coordinator.previewedNumber?.project == "VIEW", !coordinator.editState.canContinueWithHyphen,
                  PinnedTicketContext.load(defaults: defaults) == pin else {
                return [miss ? "erased digit retained a miss" : "erased separator retained a project"]
            }
            coordinator.escapeInspection()
        }
        print("One Escape stopped detection after the final digit was erased and preserved the pin")
        for github in [false, true] {
            coordinator.detection.toggle()
            card.showExploration([], status: "No match for VISIBLE-2", near: center, unresolvedTracker: true) {
                card.offerRetry("VISIBLE-2") {}
            }
            guard coordinator.currentContext == nil else { return ["screen miss exposed the pin"] }
            if github {
                coordinator.handleInput(.paste("https://github.com/example/demo/pull/42"))
            } else {
                coordinator.resolveDirect(project: "OTHER", number: 47, explicitTracker: .pma, directory: directory)
            }
            guard let task = coordinator.editTask else { return ["missing manual replacement"] }
            await task.value
            guard card.debugRetry != nil, !card.hasExplorationAction,
                  (github ? card.hasGitHubEntry : card.missedIssue?.project == "OTHER") else {
                return ["manual replacement never missed"]
            }
            coordinator.escapeInspection()
            guard !card.awaitingScreenTracker, card.selectedLine == nil, coordinator.currentContext == pin,
                  !card.hasGitHubEntry, card.debugRetry == nil else { return ["empty card did not recover its pin"] }
            // Observe the project arrow before dispatch, without a real request.
            let previous = card.onCycleProject
            var arrow: PinnedTicketContext?
            card.onCycleProject = { _ in arrow = coordinator.currentContext }
            card.debugProjectArrow()
            card.onCycleProject = previous
            coordinator.handleInput(.digits("7"))
            guard arrow == pin, card.debugInput == "VIEW-7", card.debugGuidance == nil,
                  coordinator.editTask != nil else { return ["dismissed manual miss blocked the saved project"] }
            coordinator.escapeInspection()
        }
        card.replacePinnedResults([first])
        for number in [1, 2] {
            coordinator.detection.toggle()
            coordinator.resolveDirect(project: "NEXT", number: number, explicitTracker: .pma, directory: directory)
            guard let task = coordinator.editTask, card.debugKeyHint == .resolving else {
                return ["missing pending ticket cue"]
            }
            if number == 1 { coordinator.handleInput(.escape) } // Before dispatch.
            else {
                for await _ in started.stream {}
                coordinator.escapeInspection() // Global shortcut during the read.
                finish.continuation.finish()
            }
            await task.value
            guard task.isCancelled, !coordinator.detection.enabled, coordinator.editTask == nil,
                  card.isSticky, card.isVisible, card.selectedLine == first, card.debugInput == nil,
                  coordinator.currentContext == pin, PinnedTicketContext.load(defaults: defaults) == pin,
                  ResolutionContext.load(defaults: defaults).lastSeenTracker == .ppm else {
                return ["Escape let a pending ticket replace the pin or kept detection on"]
            }
        }
        coordinator.resolveDirect(project: "NEXT", number: 2, explicitTracker: .pma, directory: directory)
        await coordinator.editTask?.value
        coordinator.escapeInspection()
        guard card.selectedLine?.key == "NEXT-2", card.debugKeyHint == nil,
              PinnedTicketContext.load(defaults: defaults) == .init(project: "NEXT", number: 2),
              ResolutionContext.load(defaults: defaults).lastSeenTracker == .pma else {
            return ["Escape disturbed a fresh, completed ticket"]
        }
        // A current reply may arrive while the panel is temporarily
        // ordered out. Bringing it back must not restore a loading cue.
        coordinator.resolveDirect(project: "NEXT", number: 3, explicitTracker: .pma, directory: directory)
        card.debugOrderOutWithoutClosing()
        guard !card.isVisible else { return ["ticket panel did not order out"] }
        await coordinator.editTask?.value
        card.focusPinned()
        guard card.isVisible, card.debugKeyHint == nil, card.debugInput == nil,
              coordinator.previewedNumber == nil, card.selectedLine?.key == "NEXT-2" else {
            return ["hidden completion retained a pending ticket or replaced the pin"]
        }
        let owner = ProjectDescriptor(key: "NEXT", name: "Synthetic", aliases: [], tracker: .pma)
        let moved = ProjectDescriptor(key: "NEXT", name: "Synthetic", aliases: [], tracker: .ppm)
        directory.replace(connections: TrackerConnection.defaults, projects: [owner], persist: false)
        coordinator.resolveDirect(project: "NEXT", number: 4, directory: directory)
        guard card.debugKeyHint == .resolving else { return ["missing cue before tracker change"] }
        let flow = ScreenRecordingPermissionFlow(granted: false, appURL: nil)
        flow.record(preflightGranted: false, access: .missing)
        card.configurePermissionGuide(flow)
        directory.replace(connections: TrackerConnection.defaults, projects: [moved], persist: false)
        await coordinator.editTask?.value
        guard !card.isChoosingTracker, card.debugKeyHint == nil, card.debugInput == nil,
              coordinator.previewedNumber == nil, card.selectedLine?.key == "NEXT-2" else {
            return ["blocked tracker choice retained a pending ticket"]
        }
        print("Escape cancelled queued and active tickets, stopped detection and preserved the old pin")
        return []
    }

    private static func checkPaste(near center: CGPoint, defaults: UserDefaults) async -> [String] {
        // Intercept the request at the resolver's read boundary, before any
        // tracker command. No probe may inherit the operator's connections.
        actor Requests {
            var sent: [CandidateSpec] = []
            func read(_ spec: CandidateSpec) -> TicketLine? {
                sent.append(spec)
                guard case let .issue(tracker, key) = spec else { return nil }
                return TicketLine(key: key, state: "open", title: "Synthetic", source: tracker.rawValue)
            }
        }
        let shared = TrackerDirectory.shared
        let saved = (shared.connections, shared.projects)
        defer { shared.replace(connections: saved.0, projects: saved.1, persist: false) }
        let owners = [Tracker.ppm, .pma].map { ProjectDescriptor(key: "SHARED", name: "Synthetic", aliases: [], tracker: $0) }
        shared.replace(connections: TrackerConnection.defaults, projects: owners, persist: false)
        let requests = Requests()
        let coordinator = HoverCoordinator(testResolver: TicketResolver(lookupForTesting: { await requests.read($0) }),
                                            defaults: defaults)
        let menu = coordinator.activity
        coordinator.overlay.showExploration([], status: "Paste", near: center)
        defer { coordinator.overlay.hide() }
        var expected: [CandidateSpec] = []
        for (link, tracker, key) in [
            ("https://pm.augmentoring.com/issues/SHARED-62", Tracker.pma, "SHARED-62"),
            ("https://aeon.barta.cm/p/SHARED/SHARED-62", .ppm, "SHARED-62"),
            ("https://paimos.agm.ng/issues/NEW-63", .pma, "NEW-63"),
            ("https://pm.barta.cm/issues/NEW-64", .ppm, "NEW-64")
        ] {
            coordinator.applyPaste(link)
            await coordinator.editTask?.value
            expected.append(.issue(tracker: tracker, key: key))
            guard await requests.sent == expected, coordinator.overlay.selectedLine?.key == key,
                  coordinator.overlay.selectedLine?.source == tracker.rawValue else {
                return ["paste must request and display only the chosen profile"]
            }
        }
        let ambiguous = TrackerConnection.defaults.map {
            TrackerConnection(tracker: $0.tracker, endpoints: $0.endpoints + ["https://shared.example"])
        }
        shared.replace(connections: ambiguous, projects: owners, persist: false)
        for link in ["https://shared.example/issues/SHARED-69", "https://unknown.example/issues/SHARED-70", "https://pm.barta.cm/p/OTHER/SHARED-71",
                     "SHARED-72 https://pm.barta.cm/issues/SHARED-73"] {
            // Both events run on MainActor before the scheduled edit can start.
            coordinator.handleInput(.digits("74"))
            guard let pending = coordinator.editTask else { return ["typed lookup not scheduled"] }
            coordinator.applyPaste(link)
            guard pending.isCancelled, coordinator.editTask == nil, !coordinator.editState.hasInput else {
                pending.cancel()
                coordinator.resetEditing()
                return ["invalid paste must cancel the pending typed lookup"]
            }
            await pending.value
            guard await requests.sent == expected else { return ["invalid paste issued a request"] }
        }

        shared.replace(connections: TrackerConnection.defaults, projects: owners, persist: false)
        let overlay = coordinator.overlay
        let previous = overlay.selectedLine
        let frame = overlay.debugTrackerFrame
        let pinned = PinnedTicketContext.load(defaults: defaults)
        coordinator.detection.toggle()
        for (invalid, notice) in [
            ("gh pr view 91", EntryGuidance.pullRequest),
            ("gh run view 91", .workflow),
            ("https://unknown.example/issues/SHARED-93?view=sample", .ambiguousLink),
            ("not a ticket", .incomplete)
        ] {
            coordinator.handleInput(.paste(invalid))
            guard overlay.debugGuidance == notice, menu.text == previous?.title, overlay.debugInput == nil, !overlay.isChoosingTracker,
                  overlay.debugTrackerFrame == frame, overlay.selectedLine == previous,
                  coordinator.editTask == nil, await requests.sent == expected else {
                return ["rejected paste must give fixed guidance without replacing the ticket or making a request"]
            }
            coordinator.handleInput(.escape)
            guard overlay.debugGuidance == nil, overlay.isVisible, coordinator.detection.enabled,
                  overlay.selectedLine == previous, overlay.debugTrackerFrame == frame,
                  PinnedTicketContext.load(defaults: defaults) == pinned else {
                return ["Escape must dismiss only the input guidance"]
            }
        }
        coordinator.detection.stop()
        coordinator.handleInput(.paste("invalid input"))
        coordinator.handleInput(.backspace)
        guard overlay.debugGuidance == nil else { return ["Delete must clear the guidance"] }
        coordinator.handleInput(.paste("invalid input"))
        coordinator.handleInput(.digits("37"))
        guard overlay.debugGuidance == nil, let pendingNumber = coordinator.editTask else {
            return ["new entry must replace the guidance"]
        }
        coordinator.handleInput(.escape)
        await pendingNumber.value
        coordinator.applyPaste("SHARED-81")
        guard let choice = overlay.debugChoice, choice.options == [.ppm, .pma], choice.highlighted == nil,
              overlay.debugTrackerFrame == frame, overlay.debugChoiceKey(36), coordinator.editTask == nil,
              overlay.debugChoiceKey(53), overlay.debugChoice == nil, overlay.selectedLine == previous, menu.text == previous?.title,
              PinnedTicketContext.load(defaults: defaults) == pinned, await requests.sent == expected else {
            return ["an ambiguous key must keep the previous ticket and wait for an explicit choice"]
        }
        coordinator.applyPaste("SHARED-81")
        coordinator.leaveInput()
        coordinator.handleInput(.paste("82"))
        guard overlay.debugChoice?.key == "SHARED-82", coordinator.editTask == nil else {
            return ["pasting over a choice used the hidden ticket's project"]
        }
        choice.answer(choice.id, .ppm)
        let generation = coordinator.directGeneration
        coordinator.handleInput(.letters("pma"))
        coordinator.handleInput(.digits("2"))
        coordinator.handleInput(.hyphen)
        guard coordinator.directGeneration == generation, coordinator.editTask == nil, !coordinator.editState.hasInput,
              overlay.isChoosingTracker, await requests.sent == expected else {
            coordinator.resetEditing()
            return ["typing within a tracker choice must not launch a different project lookup"]
        }
        guard overlay.debugChoiceKey(126), overlay.debugChoice?.highlighted == 1,
              overlay.debugChoiceKey(36, modifiers: .command), overlay.debugChoiceKey(76, modifiers: .control),
              overlay.debugChoiceKey(36, modifiers: .shift), overlay.debugChoiceKey(76, modifiers: .shift),
              overlay.debugChoiceKey(51, modifiers: .option), overlay.debugChoiceKey(117, modifiers: .command),
              overlay.debugChoice?.highlighted == 1, coordinator.editTask == nil, overlay.debugChoiceKey(36), overlay.debugChoice == nil else {
            return ["stale buttons must not interfere with keyboard choice"]
        }
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "SHARED-82"))
        guard await requests.sent == expected, overlay.selectedLine?.source == "pma" else {
            return ["only the chosen tracker may receive a shared project key"]
        }
        coordinator.applyPaste("#83")
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "SHARED-83"))
        guard await requests.sent == expected else { return ["numbers should continue the visible verified profile"] }
        coordinator.applyPaste("OTHER-84")
        guard let unknown = overlay.debugChoice, !unknown.verified, coordinator.editTask == nil else {
            return ["an unknown project with two profiles requires a choice"]
        }
        unknown.answer(unknown.id, .ppm)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .ppm, key: "OTHER-84"))
        guard await requests.sent == expected else { return ["unknown project must use only the selected profile"] }

        // Simulate a delayed catalog listing a different owner. A number
        // continues the ticket just verified on ppm, even before discovery.
        let differentOwner = ProjectDescriptor(key: "OTHER", name: "Synthetic", aliases: [], tracker: .pma)
        shared.replace(connections: TrackerConnection.defaults, projects: owners + [differentOwner], persist: false)
        coordinator.applyPaste("88")
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .ppm, key: "OTHER-88"))
        guard await requests.sent == expected else { return ["the catalog must not redirect a visible ticket number"] }
        coordinator.applyPaste("OTHER-89")
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "OTHER-89"))
        guard await requests.sent == expected else { return ["a full key must use its single discovered owner"] }

        coordinator.applyPaste("SHARED-85")
        guard let pending = overlay.debugChoice else { return ["shared project did not ask for a tracker"] }
        shared.replace(connections: [TrackerConnection.defaults[1]], projects: owners, persist: false)
        pending.answer(pending.id, .ppm)
        guard coordinator.editTask == nil, overlay.debugChoice == nil else { return ["stale profile choice started a request"] }
        coordinator.handleInput(.paste("86"))
        guard overlay.debugChoice?.key == "SHARED-86", coordinator.editTask == nil,
              await requests.sent == expected else { return ["an invalidated choice exposed the older pin"] }
        coordinator.handleInput(.escape)
        coordinator.applyPaste("OTHER-86")
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "OTHER-86"))
        guard await requests.sent == expected else { return ["a single configured tracker must resolve directly"] }
        shared.replace(connections: [], projects: [], persist: false)
        coordinator.applyPaste("OTHER-87")
        guard coordinator.editTask == nil, overlay.debugChoice == nil, await requests.sent == expected else {
            return ["without configured trackers manual entry must issue no requests"]
        }
        // Send the same events as the focused panel, keeping all reads in
        // the request fixture and resolving timers at explicit boundaries.
        let typed = [
            ProjectDescriptor(key: "SAMPLE", name: "Synthetic", aliases: [], tracker: .ppm),
            ProjectDescriptor(key: "S2", name: "Second", aliases: [], tracker: .pma),
            ProjectDescriptor(key: "OTHER", name: "Other", aliases: [], tracker: .pma)
        ]
        shared.replace(connections: TrackerConnection.defaults, projects: typed + owners, persist: false)
        coordinator.handleInput(.paste("88"))
        guard overlay.debugChoice?.key == "OTHER-88", coordinator.editTask == nil,
              await requests.sent == expected else { return ["an unavailable tracker lost the requested project"] }
        coordinator.handleInput(.escape)
        overlay.dismissMiss()
        coordinator.handleInput(.paste("OTHER-3"))
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "OTHER-3"))
        guard overlay.selectedLine?.key == "OTHER-3" else { return ["typed entry fixture missing previous result"] }
        for letter in "sample" { coordinator.handleInput(.letters(String(letter))) }
        guard let fuzzyTimer = coordinator.editTask else { return ["missing project pause"] }
        coordinator.handleInput(.hyphen)
        coordinator.handleInput(.digits("4"))
        guard fuzzyTimer.isCancelled, coordinator.editTask == nil, overlay.debugInput == "SAMPLE-4" else {
            return ["a literal key must cancel fuzzy completion and wait for Return"]
        }
        await fuzzyTimer.value
        coordinator.handleInput(.digits("2"))
        guard overlay.debugKeyHint == .submit, overlay.debugInput == "SAMPLE-42", await requests.sent == expected else {
            return ["no partial lookups during literal entry"]
        }
        coordinator.handleInput(.submit)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .ppm, key: "SAMPLE-42"))
        guard await requests.sent == expected, overlay.selectedLine?.key == "SAMPLE-42" else {
            return ["a literal key may never reuse the previous project's tracker or digits"]
        }

        coordinator.handleInput(.letters("other"))
        // Simulate the pause winning the race with a hyphen, then type
        // digits slowly. Only the original number may be used for the shortcut.
        coordinator.commitEditing(automatic: true)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "OTHER-42"))
        coordinator.handleInput(.hyphen)
        coordinator.handleInput(.digits("9"))
        coordinator.commitEditing(automatic: true)
        coordinator.handleInput(.digits("0"))
        guard overlay.debugInput == "OTHER-90", coordinator.editTask == nil, await requests.sent == expected else {
            return ["retain the typed prefix across an automatic project switch"]
        }
        coordinator.handleInput(.submit)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "OTHER-90"))
        coordinator.handleInput(.letters("s"))
        coordinator.handleInput(.digits("2"))
        coordinator.handleInput(.hyphen)
        coordinator.handleInput(.digits("1"))
        coordinator.handleInput(.backspace)
        coordinator.handleInput(.submit)
        guard coordinator.editTask == nil, overlay.debugKeyHint == .incomplete, await requests.sent == expected else {
            return ["incomplete literal key cannot fall through to a number"]
        }
        coordinator.handleInput(.digits("123"))
        coordinator.handleInput(.submit)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .pma, key: "S2-123"))
        coordinator.handleInput(.letters("shared"))
        coordinator.handleInput(.hyphen)
        coordinator.handleInput(.digits("91"))
        coordinator.handleInput(.submit)
        guard overlay.debugChoice?.options == [.ppm, .pma], coordinator.editTask == nil else {
            return ["a complete typed key must respect tracker choice"]
        }
        coordinator.handleInput(.escape)
        coordinator.handleInput(.letters("sample"))
        guard let cancelled = coordinator.editTask else { return ["missing backspace timer"] }
        coordinator.handleInput(.backspace)
        guard let replacement = coordinator.editTask else { return ["missing replacement preview"] }
        coordinator.handleInput(.escape)
        await cancelled.value
        await replacement.value
        coordinator.handleInput(.letters("other"))
        coordinator.handleInput(.hyphen)
        coordinator.handleInput(.hyphen)
        coordinator.handleInput(.digits("5"))
        coordinator.handleInput(.submit)
        coordinator.handleInput(.escape)
        guard cancelled.isCancelled, replacement.isCancelled, coordinator.editTask == nil, !coordinator.editState.hasInput,
              overlay.debugInput == nil, overlay.selectedLine?.key == "S2-123", await requests.sent == expected else {
            return ["a cancelled or malformed edit must leave the previous result intact"]
        }
        // Do not yield MainActor between applying a project and typing a
        // number. The old ticket is still selected during that interval.
        for (prefix, project, number, tracker, automatic, blur, pasteNumber) in [
            ("sam", "SAMPLE", "45", Tracker.ppm, true, false, false),
            ("other", "OTHER", "46", Tracker.pma, false, false, false),
            ("sam", "SAMPLE", "49", Tracker.ppm, true, true, false),
            ("other", "OTHER", "50", Tracker.pma, true, true, true)
        ] {
            coordinator.handleInput(.letters(prefix))
            coordinator.commitEditing(automatic: automatic)
            guard let obsolete = coordinator.editTask else { return ["missing project lookup"] }
            if blur { coordinator.leaveInput() }
            coordinator.handleInput(pasteNumber ? .paste(number) : .digits(number))
            let key = project + "-" + number
            guard obsolete.isCancelled, overlay.debugInput == key else {
                return ["number preview must follow the project that was just applied"]
            }
            if !pasteNumber { coordinator.handleInput(.submit) }
            await obsolete.value
            await coordinator.editTask?.value
            expected.append(.issue(tracker: tracker, key: key))
            guard overlay.selectedLine?.key == key, await requests.sent == expected else {
                return ["digits during a project switch went to the wrong ticket or tracker"]
            }
        }
        coordinator.handleInput(.letters("shared"))
        coordinator.commitEditing(automatic: true)
        coordinator.handleInput(.digits("47"))
        guard overlay.isChoosingTracker, coordinator.editTask == nil else { return ["digits bypassed a tracker choice"] }
        coordinator.handleInput(.escape)
        coordinator.handleInput(.digits("48"))
        guard overlay.debugInput == "OTHER-48" else { return ["canceled project leaked into a later number"] }
        coordinator.handleInput(.escape)
        coordinator.handleInput(.letters("sample"))
        guard let delayed = coordinator.editTask else { return ["missing project timer before blur"] }
        coordinator.leaveInput()
        await delayed.value
        guard delayed.isCancelled, coordinator.editTask == nil, coordinator.editState.appliedProject == nil else {
            return ["a timer outlived project input focus"]
        }
        coordinator.handleInput(.digits("42"))
        coordinator.handleInput(.submit)
        guard coordinator.editTask == nil, overlay.debugKeyHint == .incomplete, await requests.sent == expected else {
            return ["unmatched alphanumeric input must stay editable without a lookup"]
        }
        coordinator.handleInput(.escape)
        coordinator.handleInput(.letters("sam"))
        coordinator.commitEditing(automatic: true)
        coordinator.handleInput(.digits("4"))
        coordinator.handleInput(.backspace)
        coordinator.leaveInput()
        guard coordinator.editState.appliedProject == nil else { return ["empty number retained a project on blur"] }
        // Escape on an empty temporary card closes it. Reopen the same
        // verified result for the subsequent shared-project input.
        guard let last = overlay.selectedLine, last.key == "OTHER-50", !overlay.isSticky,
              !coordinator.detection.enabled else { return ["missing temporary card after blur"] }
        coordinator.detection.toggle()
        coordinator.handleInput(.escape)
        guard !overlay.isVisible, !coordinator.detection.enabled, coordinator.editTask == nil,
              !coordinator.editState.hasInput, await requests.sent == expected else {
            return ["Escape after erasing all digits did not close the temporary card"]
        }
        overlay.showExploration([last], status: nil, near: center)
        coordinator.handleInput(.letters("shared"))
        coordinator.commitEditing(automatic: true)
        guard overlay.isChoosingTracker else { return ["shared prefix did not prompt"] }
        coordinator.handleInput(.hyphen)
        coordinator.handleInput(.digits("92"))
        guard !overlay.isChoosingTracker, overlay.debugInput == "SHARED-92" else {
            return ["an automatic project pause swallowed a literal hyphen"]
        }
        coordinator.handleInput(.submit)
        guard let sharedTicket = overlay.debugChoice else { return ["literal shared key did not prompt"] }
        sharedTicket.answer(sharedTicket.id, .ppm)
        await coordinator.editTask?.value
        expected.append(.issue(tracker: .ppm, key: "SHARED-92"))
        for (pasteNumber, blur) in [(false, false), (true, false), (false, true), (true, true)] {
            coordinator.handleInput(.letters("shared"))
            coordinator.commitEditing(automatic: true)
            guard let switchTracker = overlay.debugChoice else { return ["missing tracker switch"] }
            switchTracker.answer(switchTracker.id, .pma)
            guard let pending = coordinator.editTask else { return ["missing pending tracker lookup"] }
            if blur { coordinator.leaveInput() }
            if pasteNumber { coordinator.handleInput(.paste("5")) }
            else { coordinator.handleInput(.digits("5")); coordinator.handleInput(.submit) }
            await pending.value
            guard pending.isCancelled, overlay.debugChoice?.key == "SHARED-5", coordinator.editTask == nil,
                  overlay.selectedLine?.source == Tracker.ppm.rawValue, await requests.sent == expected else {
                return ["a number cannot silently return to the previous tracker while switching"]
            }
            coordinator.handleInput(.escape)
        }
        let run = TicketLine(key: "Run 73", state: "open", title: "Synthetic run", source: "gh",
                             identity: "run:example/demo:73")
        overlay.replacePinnedResults([run])
        coordinator.handleInput(.paste("SAMPLE-73"))
        guard let interrupted = coordinator.editTask, menu.text == "Resolving SAMPLE-73…" else {
            return ["expected a pending read before project navigation"]
        }
        coordinator.cycleProject(1)
        await interrupted.value
        guard interrupted.isCancelled, overlay.debugGuidance == .gitHub, menu.text == run.title,
              overlay.selectedLine == run, await requests.sent == expected else {
            return ["navigation guidance must retire the interrupted lookup and keep the run"]
        }
        overlay.forgetResults()
        guard overlay.debugGuidance == nil, overlay.selectedLine == nil else { return ["forget left input guidance visible"] }
        overlay.showGuidance(.noProjects)
        guard overlay.debugGuidance == .noProjects else { return ["missing guidance before close"] }
        overlay.hide()
        guard overlay.debugGuidance == nil, await requests.sent == expected else { return ["close left input guidance visible"] }
        return []
    }

    static func checkTimers() -> [String] {
        let timers = InspectionTimers()
        var detection = DetectionMode()
        var checks = 0, ticks = 0
        timers.startPermissionChecks { checks += 1 }
        func update(pinned: Bool, anchors: Bool = false, fading: Bool = false, canDetect: Bool = true) {
            timers.updatePointer(detection: detection, canDetect: canDetect, pinned: pinned,
                                 anchors: anchors, fading: fading) { ticks += 1 }
        }
        update(pinned: false)
        guard let permission = timers.permission, permission.timeInterval == 1, timers.pointer == nil else {
            return ["idle detection should schedule only the one-second permission timer"]
        }
        func advanceMinute() {
            checks = 0
            for step in 1...1200 {
                timers.pointer?.fire()
                if step.isMultiple(of: 20) { permission.fire() }
            }
        }
        update(pinned: true)
        advanceMinute()
        guard ticks == 0, checks == 60, timers.pointer == nil else { return ["idle pin kept polling"] }
        update(pinned: true, fading: true)
        guard let fade = timers.pointer, fade.timeInterval == 0.05 else { return ["external scroll must restart polling"] }
        fade.fire()
        update(pinned: true)
        guard !fade.isValid, timers.pointer == nil else { return ["settled scroll kept polling"] }
        update(pinned: true, anchors: true)
        guard let pointer = timers.pointer, pointer.timeInterval == 0.05 else { return ["retained markers need validation"] }
        detection.toggle()
        update(pinned: false)
        guard pointer === timers.pointer else { return ["unpinning while detecting should keep the existing timer"] }
        pointer.fire()
        timers.updatePointer(detection: detection, canDetect: true, pinned: true,
                             anchors: true, fading: true, paused: true) { ticks += 1 }
        advanceMinute()
        guard !pointer.isValid, timers.pointer == nil, ticks == 2, checks == 60, detection.enabled else {
            return ["paused desktop retried pointer work or forgot detection intent"]
        }
        update(pinned: false)
        guard let resumed = timers.pointer else { return ["an unlocked desktop must resume armed detection"] }
        update(pinned: false, canDetect: false)
        advanceMinute()
        guard !resumed.isValid, timers.pointer == nil, ticks == 2, checks == 60, detection.enabled else {
            return ["waiting for access must keep only the slow check and detection intent"]
        }
        update(pinned: true, fading: true, canDetect: false)
        guard let scroll = timers.pointer else { return ["a manual pin still needs opacity feedback"] }
        update(pinned: true, canDetect: false)
        guard !scroll.isValid, timers.pointer == nil else { return ["permission wait polled after a scroll"] }
        update(pinned: true)
        guard timers.pointer != nil else { return ["access restoration must resume armed detection"] }
        detection.stop()
        update(pinned: false)
        guard !pointer.isValid, timers.pointer == nil, permission.isValid else { return ["idle pointer timer still running"] }
        detection.toggle()
        update(pinned: false)
        timers.pointer?.fire()
        detection.stop()
        update(pinned: true, anchors: true)
        timers.pointer?.fire()
        update(pinned: true)
        guard ticks == 4, timers.pointer == nil, permission.isValid else { return ["losing anchors must retire polling"] }
        // A permission gap can be shorter than one timer interval. It must
        // discard elapsed dwell and queued clicks even if no tick saw the gap.
        let coordinator = HoverCoordinator(testResolver: TicketResolver(lookupForTesting: { _ in nil }), defaults: .standard)
        let now = Date()
        coordinator.detection.toggle()
        coordinator.armDetectionTarget()
        let generation = coordinator.menuTargetGeneration
        _ = coordinator.menuTargetSelection?.update(position: .zero, eligible: true, now: now)
        coordinator.captureAccessChanged(false)
        guard generation != coordinator.menuTargetGeneration, coordinator.timers.pointer == nil,
              coordinator.menuTargetSelection?.update(position: .zero, eligible: true,
                  now: now.addingTimeInterval(1)) == .waiting else {
            return ["a click or partial dwell survived a capture pause"]
        }
        coordinator.cancelMenuTargetSelection()
        var samples = 0
        func samplePointer() -> CGPoint { samples += 1; return .zero }
        guard !coordinator.advanceMenuTargetSelection(at: samplePointer()), samples == 0 else {
            return ["a retired menu target still sampled the pointer"]
        }
        print("Retired menu selection skipped the pointer read")
        let card = coordinator.overlay
        card.onScrollActivityChange = { [weak card] in update(pinned: true, fading: card?.hasScrollDeadline == true) }
        let failures = card.checkScrollDeadline { timers.pointer != nil }
        guard failures.isEmpty else { return failures }
        print("Idle pin over 60 simulated seconds: 0 pointer ticks, 60 permission checks")
        return []
    }

    func explorationDebugSnapshot() -> [String: Any] {
        var snapshot = exploration.debugSnapshot()
        snapshot["detectionEnabled"] = detection.enabled
        snapshot["waitingForTarget"] = menuTargetSelection != nil
        snapshot["pinned"] = overlay.isSticky
        snapshot["manualLookupFocused"] = overlay.isSticky && overlay.isActive &&
            !overlay.debugPermissionGuideVisible && overlay.debugOnProbeDisplay
        return snapshot
    }
#endif

    func endExploration() { closePinned() }

    func escapeInspection() {
        if overlay.cancelLookupReview() || overlay.cancelTrackerChoice() || overlay.dismissGuidance(resumeSelection: true) { return }
        let clearOnly = editState.hasInput || overlay.retryPending || overlay.hasGitHubDraft
        // An erased draft can still retain a project for corrections.
        // Retire that destination even when the pin stays open, but keep a
        // verified ticket's header unless there's a draft or pending read.
        let pendingTicket = previewedNumber != nil && editTask != nil
        directGeneration += 1
        // Stopping detection leaves a pin usable, just like the menu command.
        if !overlay.hasExplorationAction { resetEditing() }
        if clearOnly || pendingTicket { overlay.setInput(nil) }
        guard !clearOnly else { return }
        overlay.dismissMiss()
        stopDetection()
    }

    private func publishDetectionState(found: Bool = false, activity: String) {
        overlay.setDetectionEnabled(detection.enabled)
        appState?.setExplorationState(active: detection.enabled, found: found, activity: activity)
    }

    private func stopDetection() {
        defer { updatePointerTimer() }
        detection.stop(); cancelMenuTargetSelection()
        exploration.suspend()
        if !detection.keepsWindow(pinned: overlay.isSticky) {
            directGeneration += 1; resetEditing(); exploration.end(); overlay.hide()
        }
        publishDetectionState(activity: overlay.isSticky ? "Detection off · Pinned" : "Detection off")
    }

    @discardableResult
    func clearCache(defaults: UserDefaults = .standard, notes: DeveloperLog? = nil) -> Task<Bool, Never> {
        endExploration()
        (notes ?? DeveloperLog.shared).clear()
        overlay.forgetResults()
        let contextCleared = LearnedContextStore.clear(defaults: defaults)
        let removal = resolver.clearCache()
        if contextCleared { return removal }
        return Task {
            _ = await removal.value
            return false
        }
    }

    func setPinShortcutLabel(_ label: String?) {
        overlay.setShortcutLabel(label)
    }

#if DEBUG
    func checkPinnedReset(_ reset: () -> Void) -> Bool {
        guard let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else { return false }
        let ticket = TicketLine(key: "SAMPLE-42", state: "open", title: "Synthetic", source: Tracker.ppm.rawValue)
        overlay.show([ticket], near: CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY))
        overlay.pin()
        defer { detection.stop(); overlay.hide() }
        // No real shortcut, pointer scanning, permission request or lookup.
        detection.toggle()
        editState.appendLetters("sample")
        handleInput(.hyphen)
        let generation = directGeneration
        reset()
        return detection.enabled && overlay.isVisible && overlay.isSticky && overlay.selectedLine == ticket
            && overlay.debugInput == "SAMPLE-" && editState.hasInput && directGeneration == generation
    }

    func debugPinFooterProbe(near: CGPoint) -> String {
        overlay.debugPinFooterProbe(near: near)
    }
#endif

    /// Both invocation paths toggle persistent intent; never capture menu numbers.
    func toggleMenuTargetSelection() -> Bool {
        toggleDetection(at: NSEvent.mouseLocation, waitForTarget: true)
        return detection.enabled
    }

    /// Settings commands express a direction. A delayed Stop must never
    /// turn detection back on, even if a shortcut already stopped it.
    func setDetectionFromSettings(enabled: Bool, near point: CGPoint) {
        guard enabled != detection.enabled else { return }
        toggleDetection(at: point, waitForTarget: true, requiresAccess: true)
    }

    private func toggleDetection(at point: CGPoint, waitForTarget: Bool, requiresAccess: Bool = false) {
        defer { updatePointerTimer() }
        if detection.enabled { stopDetection(); return }
        checkPermission()
        // Settings offers a separate review step if access changed.
        if requiresAccess && (screenPaused || appState?.canDetect != true) { return }
        detection.toggle(); detectionOrigin = point
        directGeneration += 1
        prepareForModeChange()
        if !overlay.isVisible { overlay.showExploration([], status: "Detection on · Point at an ID", near: point) }
        if screenPaused || waitForTarget || !eligibleDetectionTarget(point) { armDetectionTarget() }
        else { resumeDetectionIfAvailable() }
        if appState?.canDetect != true { appState?.requestScreenRecording() }
    }

    private func armDetectionTarget() {
        cancelMenuTargetSelection()
        menuTargetSelection = MenuBarTargetSelection()
        // This is also the recovery path if the original display went away.
        publishDetectionState(activity: screenPaused ? ExplorationSession.Pause.desktop.rawValue :
            (appState?.permissionFlow.targetActivity ?? "Detection on · Point at an ID"))
        startTargetMonitor()
    }

    private func startTargetMonitor() {
#if DEBUG
        guard !AutomatedWindowProbe.active else { return }
#endif
        guard menuTargetSelection != nil, menuTargetClickMonitor == nil,
              !screenPaused, appState?.canDetect == true else { return }
        menuTargetGeneration += 1
        let generation = menuTargetGeneration
        // Mouse-only, passive observation: never swallow a target-app click or
        // request keyboard monitoring. Dwell works even without this monitor.
        menuTargetClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let position = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self, self.menuTargetGeneration == generation else { return }
                _ = self.advanceMenuTargetSelection(at: position, clicked: true)
            }
        }
    }

    func cancelMenuTargetSelection() {
        pauseTargetSelection()
        menuTargetSelection = nil
    }

    private func pauseTargetSelection() {
        guard menuTargetSelection != nil else { return }
        // Neither partial dwell nor a queued click can cross a permission or desktop pause.
        menuTargetSelection?.resetDwell()
        menuTargetGeneration += 1
        if let monitor = menuTargetClickMonitor { NSEvent.removeMonitor(monitor) }
        menuTargetClickMonitor = nil
    }

    private func eligibleDetectionTarget(_ position: CGPoint) -> Bool {
        let inContent = NSScreen.screens.contains { screen in
            let height = max(NSStatusBar.system.thickness, screen.frame.maxY - screen.visibleFrame.maxY)
            return ExplorationSession.displayIsAwake(screen) && MenuBarTargetSelection.isContent(position: position, screenFrame: screen.frame, menuHeight: height)
        }
        return inContent && !NSApp.windows.contains { !$0.ignoresMouseEvents && $0.isVisible && $0.frame.contains(position) }
    }

    private func resumeDetectionIfAvailable() {
        guard detection.enabled, !screenPaused, !exploration.automaticEnabled, menuTargetSelection == nil else { return }
        guard appState?.canDetect == true else {
            publishDetectionState(activity: appState?.permissionFlow.pausedActivity(detectionEnabled: true)
                ?? "Detection paused · Screen Recording required")
            return
        }
        let visible = NSScreen.screens.contains { $0.frame.contains(detectionOrigin) && ExplorationSession.displayIsAwake($0) }
        guard let target = MenuBarTargetSelection.resumeTarget(origin: detectionOrigin, visible: visible,
            pointer: NSEvent.mouseLocation, eligible: eligibleDetectionTarget) else {
            armDetectionTarget()
            return
        }
        detectionOrigin = target
        exploration.start(at: target)
        if !exploration.automaticEnabled, !screenPaused {
            publishDetectionState(activity: ExplorationSession.Pause.display.rawValue)
        }
    }

    private func advanceMenuTargetSelection(at pointer: @autoclosure () -> CGPoint, clicked: Bool = false) -> Bool {
        guard !screenPaused, var selection = menuTargetSelection else { return false }
        // Once armed selection ends, exploration owns the fresh pointer sample.
        let position = pointer()
        let decision = selection.update(position: position, eligible: eligibleDetectionTarget(position),
                                        now: Date(), clicked: clicked,
                                        permissionGranted: appState?.canDetect == true)
        menuTargetSelection = selection
        switch decision {
        case .waiting: break
        case .cancelled: cancelMenuTargetSelection()
        case let .scan(target):
            cancelMenuTargetSelection() // Consume ownership before OCR or another mouse event.
            detectionOrigin = target
            resumeDetectionIfAvailable()
        }
        return true
    }

    func performInspectCommand(at target: CGPoint? = nil) {
        toggleDetection(at: target ?? NSEvent.mouseLocation, waitForTarget: false)
    }

    func performManualLookup() {
        // A menu may be kept open while a global shortcut toggles detection.
        guard !detection.enabled else { return }
        overlay.openManualLookup(defaults: entryDefaults)
    }

    func performPinCommand() {
        let state = PanelInteractionState(visible: overlay.isVisible, pinned: overlay.isSticky, focused: overlay.isActive)
        let action = PinCommandPolicy.action(for: state)
        switch action {
        case .closePinned, .pinTemporary:
            togglePinFromOverlay(); return
        case .focusPinned:
            overlay.focusPinned()
            activity.status(overlay.selectedLine.map { "Pinned · \($0.title)" } ?? "Pinned navigator")
            return
        case .openPinned:
            resetEditing()
        }
        checkPermission()
        guard appState?.canDetect == true else {
            // The permission guide owns the access warning. Keep the card
            // underneath usable if the user switches to manual entry.
            overlay.openPinned(status: "Look up a ticket")
            appState?.requestScreenRecording()
            return
        }
        overlay.openPinned()
        if !detection.enabled { performInspectCommand() }
    }

    private func pauseScreen(_ reason: ExplorationSession.Pause = .desktop) {
        guard !screenPaused else { return }
        screenPaused = true
        _ = overlay.cancelLookupReview()
        appState?.permissionFlow.pauseChecks()
        pauseTargetSelection()
        exploration.pauseForDesktop()
        updatePointerTimer()
        if detection.enabled { publishDetectionState(activity: reason.rawValue) }
    }

    func checkPermission(periodic: Bool = false) {
        guard let appState else { return }
#if DEBUG
        guard !AutomatedWindowProbe.active else { return }
#endif
        let check: ScreenRecordingPermissionFlow.Check = periodic && !screenPaused
            ? .tick(detecting: detection.enabled, anchors: exploration.hasSourceAnchors, settings: appState.settingsVisible)
            : .event
        guard appState.permissionFlow.checkAccess(check) else { pauseScreen(); return }
        if needsLaunchRefresh {
            needsLaunchRefresh = false
            Task {
                guard ScreenSession.shared.available else { return }
                _ = await TrackerDiscovery.shared.refresh()
            }
        }
        if screenPaused {
            screenPaused = false
            captureAccessChanged(appState.canDetect)
        }
    }

    private func captureAccessChanged(_ canDetect: Bool) {
        guard !screenPaused else { return }
        defer { updatePointerTimer() }
        if canDetect {
            startTargetMonitor()
        } else {
            pauseTargetSelection()
            exploration.suspend(clearAnchors: true)
        }
        if detection.enabled, menuTargetSelection != nil, let flow = appState?.permissionFlow {
            publishDetectionState(activity: flow.targetActivity)
        } else if canDetect {
            resumeDetectionIfAvailable()
        } else if detection.enabled {
            publishDetectionState(activity: appState?.permissionFlow.pausedActivity(detectionEnabled: detection.enabled)
                ?? "Detection paused · Screen Recording required")
        }
    }

    private func updatePointerTimer(pinned: Bool? = nil) {
#if DEBUG
        guard !AutomatedWindowProbe.active else { return }
#endif
        timers.updatePointer(detection: detection, canDetect: appState?.canDetect == true,
                             pinned: pinned ?? overlay.isSticky, anchors: exploration.hasSourceAnchors,
                             fading: overlay.hasScrollDeadline, paused: screenPaused) { [weak self] in
            self?.tick()
        }
    }

    private func tick() {
        guard !screenPaused else { return }
        overlay.updatePointerPresentation()
        guard appState?.canDetect == true else { return }
        if !detection.enabled {
            // An external event may have retired the last source marker.
            if exploration.hasSourceAnchors { exploration.tick() }
            if !exploration.hasSourceAnchors && !overlay.hasScrollDeadline { updatePointerTimer() }
            return
        }
        if advanceMenuTargetSelection(at: NSEvent.mouseLocation) { return }
        resumeDetectionIfAvailable()
        exploration.tick()
    }

    private func togglePinFromOverlay() {
        if overlay.isSticky {
            if !overlay.hasExplorationAction { resetEditing() }
            overlay.unpin()
            if !detection.keepsWindow(pinned: false) { closePinned(); return }
            activity.selected(overlay.selectedLine)
            return
        }
        if !overlay.hasHostChoice { prepareForModeChange() }
        overlay.pin()
        syncSelectionContext()
        activity.status("Pinned")
    }

    private func showGuidance(_ guidance: EntryGuidance) {
        overlay.showGuidance(guidance)
        activity.selected(overlay.selectedLine)
    }

    private func cycleProject(_ direction: Int) {
        // Match the disabled header arrows and scroll handling in the panel.
        guard !overlay.isChoosingTracker else { return }
        exploration.holdPresentation()
        let context = currentContext
        let guidance = missingProjectGuidance
        directGeneration += 1; resetEditing()
        guard let context else { showGuidance(guidance); return }
        syncSelectionContext()
        guard let number = context.number else {
            showGuidance(.number); return
        }
        let projects = ProjectDescriptor.known
        let tracker = overlay.selectedLine.flatMap { Tracker(rawValue: $0.source) } ?? overlay.missedIssue?.tracker
        guard let next = ProjectMatcher.cycle(direction, projects: projects, current: context.project, tracker: tracker) else {
            showGuidance(.noProjects); return
        }
        // If the list wraps to the visible key after a change of owner,
        // ask before sending that same ticket to the new tracker.
        resolveDirect(project: next.key, number: number, cyclingProject: true)
    }

    private var inGitHubContext: Bool {
        overlay.isVisible && (overlay.hasGitHubDraft || overlay.hasGitHubEntry || overlay.selectedLine?.source == "gh")
    }

    private var missingProjectGuidance: EntryGuidance {
        inGitHubContext || overlay.showingGitHubGuidance ? .gitHub : .project
    }

    private var currentContext: PinnedTicketContext? {
        // A GitHub card has neither a ticket project nor a ticket number.
        // Never fill either half from an unrelated, previously saved pin.
        if inGitHubContext { return nil }
        if let (project, number) = overlay.selectedLine.flatMap({ Self.projectAndNumber(from: $0.key) }) {
            return PinnedTicketContext(project: project, number: number)
        }
        if let miss = overlay.missedIssue {
            return PinnedTicketContext(project: miss.project, number: miss.number)
        }
        // The unresolved screen key has no chosen owner. A hidden pin
        // supplies neither a project for digits nor a number for arrows.
        guard !overlay.awaitingScreenTracker else { return nil }
        return PinnedTicketContext.load(defaults: entryDefaults)
    }

    private func syncSelectionContext() {
        guard let (project, number) = overlay.selectedLine.flatMap({ Self.projectAndNumber(from: $0.key) }) else { return }
        let owner = continuingTracker(for: project)
        PinnedTicketContext(project: project, number: number).persist(defaults: entryDefaults, verifiedBy: owner)
    }

    // Pinning and enabling detection reuse the card. Keep an unfinished
    // entry paired with its displayed destination until a result replaces it.
    private func prepareForModeChange() {
        guard !overlay.hasExplorationAction else { return }
        if overlay.isVisible, editState.hasInput {
            leaveInput()
        } else {
            resetEditing()
            overlay.clearUnconfirmedInput()
        }
    }

    private func pauseDraft() {
        // While there's still a draft, the task is a typing pause. A
        // submitted lookup clears the draft before starting its read.
        if editState.hasInput, let pause = editTask {
            pause.cancel()
            editTask = nil
            if let digits = editState.numberBuffer, let draft = previewedNumber {
                overlay.setInput("\(draft.project)-\(digits)", keyHint: .submit)
            } else if let match = previewedProject {
                overlay.setInput(editState.projectQuery, projectPreview: match.key, keyHint: .pausedProject,
                                 gitHub: inGitHubContext)
            }
        }
    }

    private func leaveInput() {
        pauseDraft()
        // Focus ends prefix entry, not an already submitted lookup. Keep its
        // destination until the new ticket is visible or the lookup is reset.
        editState.endContinuation(lookupPending: editTask != nil || overlay.isChoosingTracker)
    }

    private func handleInput(_ event: PinnedInputEvent) {
        // Check before claiming the presentation or clearing the action.
        // An explicit key or link can still replace the screen choice.
        if overlay.awaitingScreenTracker, !editState.hasInput, editState.appliedProject == nil, previewedNumber == nil {
            switch event {
            case .digits:
                if overlay.guideScreenTracker() { return }
            case let .paste(value):
                if case .issue(nil, _, _) = ScreenReferenceClassifier.paste(value),
                   overlay.guideScreenTracker() { return }
            default: break
            }
        }
        // While choosing a tracker, typing its name or number must never
        // start a fuzzy project search with the previous ticket number.
        if overlay.isChoosingTracker {
            switch event {
            case .letters, .digits, .text, .submit, .backspace: return
            // Only a project pause can be interrupted by its literal hyphen.
            // A hyphen in an unrelated picker must leave the choice alone.
            case .hyphen where !editState.canContinueWithHyphen: return
            default: break
            }
        }
        if !editState.hasInput {
            switch event {
            case .backspace: overlay.dismissGuidance(resumeSelection: true); return
            case .submit: return
            default: break
            }
        }
        if eventClaimsPinnedResults(event) {
            exploration.holdPresentation()
            directGeneration += 1
        }
        switch event {
        case let .digits(value):
            editState.appendDigits(value)
        case let .letters(value):
            editState.appendLetters(value)
        case .hyphen:
            let startsKey = editState.literal == nil
            editState.appendHyphen()
            if startsKey, editState.literal != nil { previewedNumber = nil }
        case let .text(value):
            editState.appendText(value)
        case .backspace:
            guard editState.backspace() != .none else { return }
        case .submit:
            editTask?.cancel(); commitEditing()
            return
        case .escape:
            escapeInspection()
            return
        case let .paste(value):
            applyPaste(value)
            return
        }
        previewEditing()
    }

    private func projectForNumber(in context: @autoclosure () -> PinnedTicketContext?) -> String? {
        editState.appliedProject ?? context()?.project
    }

    private struct NumberPreview {
        let project: String
        let revision: UInt64
        let route: TrackerDirectory.ManualRoute
    }

    private var visibleIssue: (project: String, tracker: Tracker?)? {
        guard let line = overlay.selectedLine, let (project, _) = Self.projectAndNumber(from: line.key) else { return nil }
        let verified = line.id == "\(line.source):\(line.key)"
        return (project, verified ? Tracker(rawValue: line.source) : nil)
    }

    private func continuingTracker(for project: String) -> Tracker? {
        // Only a literal match may authorize continuation on the visible tracker.
        guard let issue = visibleIssue, issue.project == project else { return nil }
        return issue.tracker
    }

    // Previous ownership can require confirmation, never grant permission.
    private func priorOwner(for project: String, reusingContext: Bool) -> (tracker: Tracker?, confirm: Bool) {
        func matches(_ previous: String) -> Bool {
            previous == project || (reusingContext &&
                TrackerDirectory.routingKey(for: previous) == TrackerDirectory.routingKey(for: project))
        }
        // A miss only supersedes the pin for the project it names.
        if let miss = overlay.missedIssue, matches(miss.project) {
            return (miss.tracker, miss.tracker == nil)
        }
        guard reusingContext, !inGitHubContext else { return (nil, false) }
        if overlay.selectedLine != nil {
            guard let issue = visibleIssue, matches(issue.project) else { return (nil, false) }
            return (issue.tracker, issue.tracker == nil)
        }
        guard let pin = PinnedTicketContext.load(defaults: entryDefaults),
              matches(pin.project), pin.number != nil else { return (nil, false) }
        let owner = pin.verifiedTracker(defaults: entryDefaults)
        return (owner, owner == nil)
    }

    private func previewEditing() {
        // An interrupted pending number still owns the next correction.
        // Release it on a project search or deleting the last actual digit.
        if editState.numberBuffer?.isEmpty == true || !editState.projectQuery.isEmpty { previewedNumber = nil }
        editTask?.cancel()
        editTask = nil
        previewedProject = nil
        if let literal = editState.literal {
            // An explicit key waits for Return. A pause between digits must
            // never send half a key or fall back to the previous project.
            let malformed = literal.contains { !$0.isLetter && !$0.isNumber && $0 != "-" }
            let hint: LiteralKeyHint = malformed ? .invalidKey : (editState.completeKey == nil ? .incomplete : .submit)
            overlay.setInput(literal, keyHint: hint, gitHub: inGitHubContext || overlay.showingGitHubGuidance)
        } else if !editState.projectQuery.isEmpty {
            let context = currentContext
            let match = TrackerDirectory.shared.preview(for: editState.projectQuery, current: context?.project ?? "")
            previewedProject = match
            if let match {
                var prompt: LiteralKeyHint?
                if !match.canApplyAutomatically {
                    let literal = match.query.containsOnlyASCII ? match.query.uppercased() : nil
                    let compact = ProjectMatcher.compactKey(literal)
                    let needsReturn = match.conflictingRename != nil || compact == match.key || compact == match.current
                    prompt = needsReturn ? .pausedProject : .reviewProject
                }
                overlay.setInput(editState.projectQuery, projectPreview: match.key,
                                 keyHint: prompt, gitHub: inGitHubContext)
                if match.canApplyAutomatically { scheduleResolve(after: 0.32) }
            } else {
                overlay.setInput(editState.projectQuery, keyHint: .incomplete, gitHub: inGitHubContext)
            }
        } else if let value = editState.numberBuffer, !value.isEmpty {
            // The first digit may cancel a GitHub read. Don't route the
            // remaining digits of the same entry to the card underneath.
            guard !overlay.showingGitHubGuidance,
                  let project = projectForNumber(in: currentContext) else {
                let guidance = missingProjectGuidance
                resetEditing()
                showGuidance(guidance)
                return
            }
            // One draft spans all its digits. A refresh between keystrokes
            // must not silently replace the first destination.
            if previewedNumber == nil {
                let directory = TrackerDirectory.shared
                let current = editState.appliedProject == nil ? continuingTracker(for: project) : nil
                let revision = directory.configuration.revision
                let prior = priorOwner(for: project, reusingContext: true)
                let route = directory.manualRoute(for: project, continuing: current, previousTracker: prior.tracker,
                                                  confirmOwner: prior.confirm, requireOwner: true)
                previewedNumber = NumberPreview(project: project, revision: revision, route: route)
            }
            let draft = "\(previewedNumber?.project ?? project)-\(value)"
            if case let .failure(problem) = PinnedEditState.ticketNumber(value) {
                overlay.setInput(draft, keyHint: .invalidNumber(problem))
                activity.entry("Ticket number · \(problem.rawValue)")
                return
            }
            overlay.setInput(draft)
            scheduleResolve(after: 0.25)
        } else {
            overlay.setInput(nil)
            activity.cancelEntry(returningTo: overlay.selectedLine)
            return
        }
        activity.entry("Pinned · editing")
    }

    private func scheduleResolve(after delay: TimeInterval) {
        let generation = directGeneration
        let pause = entryPause
        editTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            try? await pause(UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, generation == directGeneration else { return }
            commitEditing(automatic: true)
        }
    }

    private func commitEditing(automatic: Bool = false) {
        if editState.literal != nil {
            guard !automatic, let key = editState.completeKey else { return }
            resolveDirect(project: key.project, number: key.number)
            return
        }
        if !editState.projectQuery.isEmpty {
            let query = editState.projectQuery
            editTask?.cancel()
            editTask = nil
            let previous = previewedProject
            guard !automatic || previous?.canApplyAutomatically == true else { return }
            let context = currentContext
            previewedProject = TrackerDirectory.shared.preview(for: query, current: context?.project ?? "")
            guard let match = previewedProject else {
                // Leave the actual typed prefix available for a literal key.
                overlay.setInput(query, keyHint: .incomplete, gitHub: inGitHubContext)
                return
            }
            let changed = match != previous
            if changed, context?.number == nil {
                let label: String
                if let previous, previous.key != match.key { label = "\(previous.key) → \(match.key)" }
                else if match.owners.count == 1, let owner = match.owners.first { label = "\(match.key) · \(owner.rawValue)" }
                else { label = match.key }
                overlay.setInput(label, keyHint: .confirmProject, gitHub: inGitHubContext)
                return
            }
            previewedProject = nil
            editState.clear()
            if let number = context?.number {
                resolveDirect(project: match.key, number: number, preview: match,
                              replacingProject: changed ? previous?.key ?? match.key : match.conflictingRename)
            } else {
                // A project chosen without a ticket number is useful on its own.
                // Over GitHub this is only a local prefix. Keep the saved
                // ticket until a complete Paimos lookup succeeds.
                if !inGitHubContext {
                    PinnedTicketContext(project: match.key, number: nil).persist(defaults: entryDefaults)
                    overlay.didAcceptManualProject()
                }
                overlay.setInput(match.key, gitHub: inGitHubContext)
                activity.selected(overlay.selectedLine)
            }
            editState.rememberProject(match.key, typedPrefix: automatic && query.utf8.count <= 12 ? query : "")
            return
        }
        guard let digits = editState.numberBuffer, case let .success(number) = PinnedEditState.ticketNumber(digits) else { return }
        submitNumber(number)
    }

    private func submitNumber(_ number: Int) {
        guard let draft = previewedNumber, let project = projectForNumber(in: currentContext) else {
            let guidance = missingProjectGuidance
            resetEditing()
            showGuidance(guidance)
            return
        }
        let changed = project != draft.project
        resolveDirect(project: draft.project, number: number, continuingNumber: !changed && editState.appliedProject == nil,
                      bareNumber: true, replacingProject: changed ? draft.project : nil)
    }

    private func applyPaste(_ raw: String) {
        let reference = ScreenReferenceClassifier.paste(raw)
        if case let .issue(nil, number, _) = reference, previewedNumber != nil {
            submitNumber(number)
            return
        }
        // A pasted number during confirmation must not fall through
        // to the old pin, including a standalone project with no number.
        let confirming = overlay.isConfirmingProject ? previewedProject?.key : nil
        let pendingProject = confirming ?? editState.appliedProject
        let replacing = overlay.replacingProject ?? confirming
        let reviewing = overlay.isReviewingProject
        let interruptedGitHub = overlay.hasGitHubDraft
        resetEditing()
        switch reference {
        case let .rejected(guidance):
            showGuidance(guidance)
        case let .issue(project, number, tracker):
            if reviewing, project == nil {
                // A number alone confirms neither the unrelated suggestion
                // nor the project on the ticket underneath.
                showGuidance(.project)
                return
            }
            guard let destination = project ?? pendingProject ?? (interruptedGitHub ? nil : currentContext?.project) else {
                showGuidance(interruptedGitHub ? .gitHub : missingProjectGuidance)
                return
            }
            resolveDirect(project: destination, number: number, explicitTracker: tracker,
                          continuingNumber: project == nil && pendingProject == nil, bareNumber: project == nil,
                          replacingProject: project == nil ? replacing : nil)
        case let .github(spec):
            resolveGitHub(spec)
        case let .confirmGitHub(spec):
            guard let confirmation = GitHubHostConfirmation(spec) else { return }
            overlay.setInput(nil)
            overlay.showGitHubConfirmation(confirmation)
            activity.status(GitHubHostConfirmation.headline)
        }
    }

    private func acceptManualReply(_ generation: Int) -> Bool {
        guard !Task.isCancelled, generation == directGeneration else { return false }
        guard overlay.isVisible else {
            // AppKit can order the panel out without calling hide(). Drop
            // this result and its progress, never a later request's draft.
            editTask = nil
            resetEditing()
            overlay.setInput(nil)
            return false
        }
        return true
    }

    private func resolveGitHub(_ spec: CandidateSpec, retry: Bool = false) {
        let label, repository: String
        switch spec {
        case let .pullRequest(number, repo): label = "PR \(number)"; repository = repo
        case let .workflowRun(id, repo): label = "Run \(id)"; repository = repo
        case .issue: return
        }
        let generation = directGeneration
        let checking = "Checking \(label)…"
        overlay.setInput(checking, gitHub: true)
        if retry { overlay.retryStarted(label) }
        activity.entry(checking)
        editTask = Task { [weak self] in
            guard let self, !Task.isCancelled, generation == directGeneration else { return }
            let (line, problem) = await resolver.resolveManual(spec, retryMiss: retry)
            guard acceptManualReply(generation) else { return }
            overlay.setInput(nil)
            if let line {
                overlay.replacePinnedResults([line], selecting: line.key)
                activity.selected(line)
            } else {
                let target = "\(label) in \(repository)"
                let status = ExplorationPolicy.manualMiss(target, problem: problem)
                overlay.showPinnedStatus(status, gitHub: true)
                activity.status(problem?.heading ?? "No match")
                overlay.offerRetry(target, problem: problem) { [weak self] in
                    guard let self, generation == directGeneration else { return }
                    exploration.holdPresentation()
                    directGeneration += 1
                    resetEditing()
                    resolveGitHub(spec, retry: true)
                }
            }
        }
    }

    private func resolveDirect(project: String, number: Int, explicitTracker: Tracker? = nil,
                               continuingNumber: Bool = false, bareNumber: Bool = false,
                               directory: TrackerDirectory = .shared,
                               retry: Bool = false, preview: TrackerDirectory.ProjectPreview? = nil,
                               replacingProject: String? = nil, cyclingProject: Bool = false) {
        let draft = bareNumber ? previewedNumber : nil
        resetEditing()
        directGeneration += 1
        let generation = directGeneration
        let key = "\(project)-\(number)"
        let current = continuingNumber ? continuingTracker(for: project) : nil
        let prior = priorOwner(for: project, reusingContext: cyclingProject || bareNumber || preview != nil)
        let previous = prior.tracker
        let revision = directory.configuration.revision
        let confirmOwner = replacingProject != nil || prior.confirm
        let route = explicitTracker.map(TrackerDirectory.ManualRoute.direct)
            ?? directory.manualRoute(for: project, continuing: current, previousTracker: previous,
                                     confirmOwner: confirmOwner, requireOwner: bareNumber)
        if let draft, replacingProject == nil, draft.revision != revision || draft.route != route {
            // Use the existing unselected confirmation, including its checks
            // on a later click or replacement number. The draft is now clear.
            resolveDirect(project: project, number: number, directory: directory, replacingProject: project)
            return
        }
        switch route {
        case .unavailable:
            overlay.setInput(nil)
            let status = "Add a tracker in Settings to look up \(key)"
            overlay.showPinnedStatus(status, miss: .init(project: project, number: number, tracker: nil))
            activity.status(status)
        case let .choose(options, verified):
            let prompt = options.count == 1 ? "Confirm tracker for \(key)" : "Choose a tracker for \(key)"
            let presented = overlay.chooseTracker(for: key, options: options, verified: verified,
                                                   replacingProject: replacingProject, previousTracker: previous) { [weak self] tracker in
                guard let self else { return }
                guard let tracker else {
                    previewedNumber = nil
                    editState.endContinuation()
                    activity.cancelEntry(returningTo: overlay.selectedLine)
                    return
                }
                guard generation == directGeneration else { return }
                guard options.contains(tracker), revision == directory.configuration.revision,
                      directory.manualRoute(for: project, previousTracker: previous, confirmOwner: confirmOwner,
                                            requireOwner: bareNumber) == route else {
                    invalidateDestination(project: project, number: number)
                    return
                }
                resolveDirect(project: project, number: number, explicitTracker: tracker, directory: directory, preview: preview)
            }
            if presented {
                // A pasted correction belongs to the project in the prompt.
                // Recheck its route, even if a different ticket is underneath.
                previewedNumber = NumberPreview(project: project, revision: revision, route: route)
                editState.rememberProject(project)
                activity.entry(prompt)
            } else {
                // A permission guide can prevent a new choice after the
                // original lookup lost its owner. No lookup is pending now.
                overlay.setInput(nil)
                activity.selected(overlay.selectedLine)
            }
        case let .direct(tracker):
            // A replacement number can cancel this read before the resolver
            // rechecks ownership. Keep even an explicit choice until it lands.
            previewedNumber = NumberPreview(project: project, revision: revision, route: route)
            if !continuingNumber { editState.rememberProject(project) }
            let connections = directory.connections
            let spec = CandidateSpec.issue(tracker: tracker, key: key)
            let origin: TrackerDirectory.IssueAccess.Origin
            if explicitTracker != nil { origin = .explicit }
            else if current == tracker { origin = .continuation }
            else { origin = bareNumber ? .number : .manual }
            let access = TrackerDirectory.IssueAccess(origin, directory: directory, revision: revision,
                                                      preview: explicitTracker == nil ? preview : nil)
            overlay.setInput(key, keyHint: retry ? nil : .resolving)
            if retry { overlay.retryStarted(key) }
            activity.entry("Resolving \(key)…")
            editTask = Task { [weak self] in
                guard let self, !Task.isCancelled, generation == directGeneration else { return }
                // A refresh can also win the gap between Return and this
                // task, or between presenting and answering a tracker choice.
                if let preview, !preview.owners.contains(tracker) || !preview.isCurrent(in: directory) {
                    invalidateDestination(project: project, number: number)
                    return
                }
#if DEBUG
                if detourTrace?.generation == generation { detourTrace?.requested = true }
#endif
                let (line, problem) = await resolver.resolveManual(spec, retryMiss: retry, access: access)
                guard acceptManualReply(generation) else { return }
                previewedNumber = nil
                guard access.permits(spec) else {
                    if explicitTracker != nil {
                        editState.endContinuation()
                        overlay.setInput(nil)
                        let status = "Tracker \(tracker.rawValue) is no longer available."
                        overlay.showPinnedStatus(status, miss: .init(project: project, number: number, tracker: nil))
                        activity.status(status)
                    } else if let preview, directory.preview(for: preview.query, current: preview.current)?.key != project {
                        invalidateDestination(project: project, number: number)
                    } else {
                        // Never switch owners after a queued Return. Even one
                        // remaining option requires a fresh confirmation.
                        resolveDirect(project: project, number: number, directory: directory, replacingProject: project)
                    }
                    return
                }
                editState.finishedProjectLookup()
                if let line {
                    overlay.showVerifiedIssue(line, key: key, generation: generation)
                    PinnedTicketContext(project: project, number: number).persist(defaults: entryDefaults, verifiedBy: tracker)
                    activity.selected(line)
                } else {
                    if !retry { overlay.setInput(key) }
                    let target = "\(key) on \(tracker.rawValue)"
                    let status = ExplorationPolicy.manualMiss(target, problem: problem)
                    overlay.showPinnedStatus(status, miss: .init(project: project, number: number, tracker: tracker))
                    activity.status(problem?.heading ?? "No match for \(key)")
                    overlay.offerRetry(target, problem: problem) { [weak self] in
                        guard let self, generation == directGeneration else { return }
                        // A retry never asks discovery to pick a different owner.
                        guard connections == directory.connections, connections.contains(where: { $0.tracker == tracker }) else {
                            invalidateDestination(project: project, number: number)
                            return
                        }
                        exploration.holdPresentation()
                        resolveDirect(project: project, number: number, explicitTracker: tracker,
                                      directory: directory, retry: true)
                    }
                }
            }
        }
    }

    private func invalidateDestination(project: String, number: Int) {
        previewedNumber = nil
        editState.endContinuation()
        overlay.setInput(nil)
        let status = "Trackers changed. Enter \(project)-\(number) again."
        overlay.showPinnedStatus(status, miss: .init(project: project, number: number, tracker: nil))
        activity.status(status)
    }

    private func resetEditing() {
        previewedNumber = nil
        previewedProject = nil
        overlay.discardTrackerChoice()
        overlay.clearRetry()
        editTask?.cancel(); editTask = nil; editState.clear()
#if DEBUG
        detourTrace?.recordCancellation(.reset)
#endif
        if overlay.hasGitHubDraft { overlay.setInput(nil) }
        activity.cancelEntry(returningTo: overlay.selectedLine)
    }

    private func eventClaimsPinnedResults(_ event: PinnedInputEvent) -> Bool {
        if case .escape = event { return false }
        return true
    }

    private func closePinned() {
        defer { updatePointerTimer() }
        detection.stop(); cancelMenuTargetSelection()
        exploration.end()
        directGeneration += 1
        resetEditing()
        overlay.closePinned()
        overlay.hide()
        appState?.setHoverMatchFound(false)
        activity.status("Ready")
    }

    private static func projectAndNumber(from key: String) -> (String, Int)? {
        guard let token = TokenParser.parse([key]).first,
              case let .issueKey(project, number) = token.kind else { return nil }
        return (project, number)
    }
}
