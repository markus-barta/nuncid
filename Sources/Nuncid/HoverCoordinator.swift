import AppKit
import CoreGraphics
import Foundation

enum DirectEntryResolutionPlanner {
    static func plan(project: String, key: String, trackers: [Tracker]) -> ResolutionPlan {
        ResolutionPlan(proposals: trackers.enumerated().map { index, tracker in
            CandidateProposal(
                spec: .issue(tracker: tracker, key: key),
                score: 1_000 - index,
                reasons: [ResolutionReason(
                    code: "pinned-direct-entry",
                    label: "entered in pinned card",
                    weight: 1_000 - index,
                    strength: .strong
                )],
                sourceOrder: index,
                inferredProject: project,
                learningEligibility: .userConfirmation
            )
        })
    }
}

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
        guard let application = NSWorkspace.shared.frontmostApplication else { return nil }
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
/// Pointer polling belongs only to detection or an open pinned card.
@MainActor private final class InspectionTimers {
    private(set) var permission: Timer?
    private(set) var pointer: Timer?

    func startPermissionChecks(_ check: @escaping @MainActor () -> Void) {
        guard permission == nil else { return }
        permission = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { check() }
        }
    }

    func updatePointer(detection: DetectionMode, pinned: Bool, tick: @escaping @MainActor () -> Void) {
        guard detection.keepsWindow(pinned: pinned) else {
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
    private var editState = PinnedEditState()
    private var editTask: Task<Void, Never>?
    private var directGeneration = 0
    private var didBeginPinnedEdit = false
    private var menuTargetSelection: MenuBarTargetSelection?
    private var menuTargetClickMonitor: Any?
    private var menuTargetGeneration = 0
    init(appState: AppState) {
        self.appState = appState
        resolver = TicketResolver()
#if DEBUG
        overlay = OverlayController(allowsCapture: CommandLine.arguments.contains("--capture-live"))
#else
        overlay = OverlayController()
#endif
        overlay.configurePermissionGuide(appState.permissionFlow)
        overlay.onCycleProject = { [weak self] direction in self?.cycleProject(direction) }
        overlay.onClose = { [weak self] in self?.closePinned() }
        overlay.onInput = { [weak self] event in self?.handleInput(event) }
        overlay.onSelectionChange = { [weak self] _ in self?.syncSelectionContext() }
        overlay.onExternalContentMayMove = { [weak self] in
            self?.exploration.externalContentMayMove()
        }
        overlay.onExploreNavigation = { [weak self] direction, includeMisses in
            guard let self else { return false }
            directGeneration += 1; resetEditing()
            return exploration.navigate(direction, includeMisses: includeMisses)
        }
        exploration.onSelectionClaimed = { [weak self] in
            guard let self else { return }
            directGeneration += 1; resetEditing()
        }
        exploration.onPauseRequested = { [weak self] in self?.publishDetectionState(activity: "Detection paused · Waiting for capture access/display") }
        exploration.onStateChange = { [weak self] _, found, activity in
            self?.publishDetectionState(found: found, activity: activity)
        }
        overlay.onTogglePin = { [weak self] in self?.togglePinFromOverlay() }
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

#if DEBUG
    var hasActiveTimers: Bool { timers.permission != nil || timers.pointer != nil }
#endif

    func start() {
#if DEBUG
        // Do not start profile discovery, permission polling, or pin restoration.
        guard !AutomatedWindowProbe.active else { return }
#endif
        Task { await TrackerDiscovery.shared.refresh() }
        timers.startPermissionChecks { [weak self] in self?.checkPermission() }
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
    private init(testResolver: TicketResolver) {
        resolver = testResolver
        overlay = OverlayController(allowsCapture: false)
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
        let directory = TrackerDirectory(connections: TrackerConnection.defaults, projects: [project], persists: false)
        let ticket = TicketLine(key: "SAMPLE-42", state: "open", title: "Synthetic", source: Tracker.pma.rawValue)
        let resolver = TicketResolver(lookupForTesting: { spec in
            spec == .issue(tracker: .pma, key: ticket.key) ? ticket : nil
        }, cacheSuiteForTesting: suite)
        let coordinator = HoverCoordinator(testResolver: resolver)
        let center = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
        coordinator.overlay.showExploration([], status: "Manual entry", near: center)
        defer { coordinator.overlay.hide() }
        let before = LookupSourceSnapshot.captureCount
        coordinator.resolveDirect(project: project, number: 42, directory: directory, defaults: defaults)
        await coordinator.editTask?.value
        guard coordinator.overlay.selectedLine == ticket, LookupSourceSnapshot.captureCount == before,
              defaults.data(forKey: "applicationResolutionHistoryV1") == history else {
            return ["manual entry must resolve without window metadata or per-app history"]
        }
        let context = ResolutionContext.load(defaults: defaults)
        guard context.lastSeenTracker == .pma, context.pmaProject == project.key,
              PinnedTicketContext.load(defaults: defaults, fallback: context) == .init(project: project.key, number: 42) else {
            return ["manual entry must remember the pinned key and confirmed route"]
        }

        // Exercise the same save and clear actions as the Trackers pane.
        defaults.set(Data([1]), forKey: "resolutionCacheV1")
        var clearing: Task<Void, Never>?
        TrackerSetup(connections: []).apply(to: directory) {
            clearing = coordinator.clearCache(defaults: defaults)
        }
        await clearing?.value
        guard directory.connections.isEmpty, !coordinator.overlay.isVisible, coordinator.overlay.selectedLine == nil,
              ["resolutionCacheV1", "applicationResolutionHistoryV1", "lastSeenTracker", "lastPMAProject",
               "pinnedProject", "pinnedNumber"].allSatisfy({ defaults.object(forKey: $0) == nil }) else {
            return ["changing trackers must clear cached titles, hints and old per-app history"]
        }
        return await checkPaste(near: center, defaults: defaults)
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
        let coordinator = HoverCoordinator(testResolver: TicketResolver(lookupForTesting: { await requests.read($0) }))
        coordinator.overlay.showExploration([], status: "Paste", near: center)
        defer { coordinator.overlay.hide() }
        var expected: [CandidateSpec] = []
        for (link, tracker, key) in [
            ("https://pm.augmentoring.com/issues/SHARED-62", Tracker.pma, "SHARED-62"),
            ("https://aeon.barta.cm/p/SHARED/SHARED-62", .ppm, "SHARED-62"),
            ("https://paimos.agm.ng/issues/NEW-63", .pma, "NEW-63"),
            ("https://pm.barta.cm/issues/NEW-64", .ppm, "NEW-64")
        ] {
            coordinator.applyPaste(link, defaults: defaults)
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
            coordinator.applyPaste(link, defaults: defaults)
            guard pending.isCancelled, coordinator.editTask == nil, !coordinator.editState.hasInput else {
                pending.cancel()
                coordinator.resetEditing()
                return ["invalid paste must cancel the pending typed lookup"]
            }
            await pending.value
            guard await requests.sent == expected else { return ["invalid paste issued a request"] }
        }

        return []
    }

    static func checkTimers() -> [String] {
        let timers = InspectionTimers()
        var detection = DetectionMode()
        var checks = 0, ticks = 0
        timers.startPermissionChecks { checks += 1 }
        func update(pinned: Bool) {
            timers.updatePointer(detection: detection, pinned: pinned) { ticks += 1 }
        }
        update(pinned: false)
        guard let permission = timers.permission, permission.timeInterval == 1, timers.pointer == nil else {
            return ["idle detection should schedule only the one-second permission timer"]
        }
        permission.fire()
        update(pinned: true)
        guard let pointer = timers.pointer, pointer.timeInterval == 0.05 else { return ["restored pin needs pointer updates"] }
        detection.toggle()
        update(pinned: false)
        guard pointer === timers.pointer else { return ["unpinning while detecting should keep the existing timer"] }
        pointer.fire()
        detection.stop()
        update(pinned: false)
        guard !pointer.isValid, timers.pointer == nil, permission.isValid else { return ["idle pointer timer still running"] }
        detection.toggle()
        update(pinned: false)
        timers.pointer?.fire()
        detection.stop()
        update(pinned: true)
        timers.pointer?.fire()
        update(pinned: false)
        return checks == 1 && ticks == 3 && timers.pointer == nil ? [] : ["pointer timer failed a detection or pin transition"]
    }

    func explorationDebugSnapshot() -> [String: Any] {
        var snapshot = exploration.debugSnapshot()
        snapshot["detectionEnabled"] = detection.enabled
        snapshot["waitingForTarget"] = menuTargetSelection != nil
        snapshot["pinned"] = overlay.isSticky
        return snapshot
    }
#endif

    func endExploration() { closePinned() }

    func escapeInspection() {
        if editState.hasInput {
            if let project = editState.projectBeforeQuery { currentProject = project }
            directGeneration += 1; resetEditing(); overlay.setInput(nil)
        } else { stopDetection() }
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
    func clearCache(defaults: UserDefaults = .standard) -> Task<Void, Never> {
        endExploration()
        overlay.forgetResults()
        LearnedContextStore.clear(defaults: defaults)
        return Task { await resolver.clearCache() }
    }

    func setPinShortcutLabel(_ label: String?) {
        overlay.setShortcutLabel(label)
    }

#if DEBUG
    func debugPinFooterProbe(near: CGPoint) -> String {
        overlay.debugPinFooterProbe(near: near)
    }
#endif

    func resetHoverActivation() {
        defer { updatePointerTimer() }
        detection.stop()
        exploration.end()
        cancelMenuTargetSelection()
        overlay.hide()
        appState?.setHoverMatchFound(false)
        appState?.activity = "Ready"
    }

    /// Both invocation paths toggle persistent intent; never capture menu numbers.
    func toggleMenuTargetSelection() -> Bool {
        toggleDetection(at: NSEvent.mouseLocation, waitForTarget: true)
        return detection.enabled
    }

    private func toggleDetection(at point: CGPoint, waitForTarget: Bool) {
        defer { updatePointerTimer() }
        if detection.enabled { stopDetection(); return }
        detection.toggle(); detectionOrigin = point
        directGeneration += 1
        resetEditing()
        if !overlay.isVisible { overlay.showExploration([], status: "Detection on · Point at an ID", near: point) }
        publishDetectionState(activity: "Detection on · Point at an ID")
        if waitForTarget || !eligibleDetectionTarget(point) { armDetectionTarget() }
        else { resumeDetectionIfAvailable() }
        if appState?.canDetect != true { appState?.requestScreenRecording() }
    }

    private func armDetectionTarget() {
        cancelMenuTargetSelection()
        menuTargetGeneration += 1
        let generation = menuTargetGeneration
        menuTargetSelection = MenuBarTargetSelection(now: Date(), expires: false)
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
        guard menuTargetSelection != nil else { return }
        menuTargetSelection = nil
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
        guard detection.enabled, !exploration.automaticEnabled, menuTargetSelection == nil else { return }
        guard appState?.canDetect == true else {
            publishDetectionState(activity: appState?.permissionFlow.pausedActivity(detectionEnabled: true)
                ?? "Detection paused · Screen Recording required")
            return
        }
        if !NSScreen.screens.contains(where: { $0.frame.contains(detectionOrigin) }) {
            detectionOrigin = NSEvent.mouseLocation
            if !eligibleDetectionTarget(detectionOrigin) { armDetectionTarget(); return }
        }
        exploration.start(at: detectionOrigin)
        if !exploration.automaticEnabled { publishDetectionState(activity: "Detection paused · Display unavailable") }
    }

    private func advanceMenuTargetSelection(at position: CGPoint, clicked: Bool = false) -> Bool {
        guard var selection = menuTargetSelection else { return false }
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

    func performPinCommand() {
        let state = PanelInteractionState(visible: overlay.isVisible, pinned: overlay.isSticky, focused: overlay.isActive)
        let action = PinCommandPolicy.action(for: state)
        switch action {
        case .closePinned:
            togglePinFromOverlay(); return
        case .focusPinned:
            overlay.focusPinned()
            appState?.activity = overlay.selectedLine.map { "Pinned · \($0.title)" } ?? "Pinned navigator"
            return
        case .pinTemporary:
            resetEditing()
            didBeginPinnedEdit = false
            overlay.pin()
            syncSelectionContext()
            appState?.activity = "Pinned"
            return
        case .openPinned:
            resetEditing()
            didBeginPinnedEdit = false
        }
        overlay.openPinned()
        guard appState?.canDetect == true else {
            overlay.showPinnedStatus(appState?.permissionFlow.blockedStatus ?? "Screen Recording required")
            appState?.requestScreenRecording()
            return
        }
        if !detection.enabled { performInspectCommand() }
    }

    private func checkPermission() {
        let couldDetect = appState?.canDetect == true
        appState?.refreshScreenRecordingAccess()
        if couldDetect, appState?.canDetect != true {
            exploration.suspend(clearAnchors: true)
            publishDetectionState(activity: appState?.permissionFlow.pausedActivity(detectionEnabled: detection.enabled)
                ?? "Detection paused · Screen Recording required")
        }
    }

    private func updatePointerTimer(pinned: Bool? = nil) {
        timers.updatePointer(detection: detection, pinned: pinned ?? overlay.isSticky) { [weak self] in self?.tick() }
    }

    private func tick() {
        overlay.updatePointerPresentation()
        if advanceMenuTargetSelection(at: NSEvent.mouseLocation) { return }
        resumeDetectionIfAvailable()
        // A restored pin accepts typing and navigation without starting OCR.
        exploration.tick()
    }

    private func togglePinFromOverlay() {
        if overlay.isSticky {
            resetEditing()
            overlay.unpin()
            if !detection.keepsWindow(pinned: false) { closePinned(); return }
            appState?.activity = overlay.selectedLine?.title ?? "Ready"
            return
        }
        resetEditing()
        didBeginPinnedEdit = false
        overlay.pin()
        syncSelectionContext()
        appState?.activity = "Pinned"
    }

    private func cycleProject(_ direction: Int) {
        if overlay.selectedLine?.id.hasPrefix("run:") == true {
            overlay.setInput("Workflow runs keep their GitHub repository; paste a scoped reference to switch")
            return
        }
        exploration.holdPresentation()
        directGeneration += 1; resetEditing()
        syncSelectionContext()
        guard let number = currentNumber else {
            overlay.setInput("Type a ticket number first"); return
        }
        let projects = ProjectDescriptor.selectable
        let tracker = overlay.selectedLine.flatMap { Tracker(rawValue: $0.source) }
        guard let next = ProjectMatcher.cycle(direction, projects: projects, current: currentProject, tracker: tracker) else {
            overlay.setInput("No projects available. Refresh projects in Trackers settings."); return
        }
        currentProject = next.key
        resolveDirect(project: next, number: number)
    }

    private var currentProject: String {
        get {
            if let (project, _) = overlay.selectedLine.flatMap({ Self.projectAndNumber(from: $0.key) }) { return project }
            return PinnedTicketContext.load().project
        }
        set {
            var context = PinnedTicketContext.load(); context.project = newValue; context.persist()
        }
    }
    private var currentNumber: Int? {
        if let (_, number) = overlay.selectedLine.flatMap({ Self.projectAndNumber(from: $0.key) }) { return number }
        return PinnedTicketContext.load().number
    }

    private func syncSelectionContext() {
        guard let (project, number) = overlay.selectedLine.flatMap({ Self.projectAndNumber(from: $0.key) }) else { return }
        PinnedTicketContext(project: project, number: number).persist()
    }

    private func handleInput(_ event: PinnedInputEvent) {
        if eventClaimsPinnedResults(event) {
            exploration.holdPresentation()
            directGeneration += 1
            notePinnedEditing()
        }
        switch event {
        case let .digits(value):
            editState.appendDigits(value)
            overlay.setInput("\(currentProject)-\(editState.numberBuffer ?? "")")
            scheduleResolve(after: 0.25)
        case let .letters(value):
            editState.appendLetters(value, currentProject: currentProject)
            previewProjectAndSchedule()
        case .backspace:
            switch editState.backspace() {
            case .project:
                previewProjectAndSchedule()
            case .number:
                let value = editState.numberBuffer ?? ""
                overlay.setInput(value.isEmpty ? nil : "\(currentProject)-\(value)")
                if !value.isEmpty { scheduleResolve(after: 0.25) }
            case .none:
                break
            }
        case .submit:
            editTask?.cancel(); commitEditing()
        case .escape:
            escapeInspection()
        case let .paste(value):
            applyPaste(value)
        }
    }

    private func previewProjectAndSchedule() {
        editTask?.cancel()
        guard !editState.projectQuery.isEmpty else { overlay.setInput(nil); return }
        let match = ProjectMatcher.bestMatch(for: editState.projectQuery, current: currentProject)
        overlay.setInput(editState.projectQuery, projectPreview: match?.key)
        scheduleResolve(after: 0.32)
    }

    private func scheduleResolve(after delay: TimeInterval) {
        editTask?.cancel()
        editTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.commitEditing() }
        }
    }

    private func commitEditing() {
        if !editState.projectQuery.isEmpty {
            guard let match = ProjectMatcher.bestMatch(for: editState.projectQuery, current: currentProject) else { return }
            currentProject = match.key
            let number = currentNumber
            editState.clear()
            if let number { resolveDirect(project: match, number: number) }
            else { overlay.setInput(match.key) }
            return
        }
        guard let numberBuffer = editState.numberBuffer, let number = Int(numberBuffer), number > 0 else { return }
        editState.numberBuffer = nil
        PinnedTicketContext(project: currentProject, number: number).persist()
        let project = ProjectDescriptor.known.first(where: { $0.key == currentProject })
            ?? ProjectDescriptor(key: currentProject, name: currentProject, aliases: [], tracker: ResolutionContext.load().lastSeenTracker)
        resolveDirect(project: project, number: number)
    }

    private func applyPaste(_ raw: String, defaults: UserDefaults = .standard) {
        resetEditing()
        switch ScreenReferenceClassifier.paste(raw) {
        case let .rejected(message):
            overlay.setInput(message)
        case let .issue(project, number, tracker):
            let key = project ?? currentProject
            let descriptor = ProjectDescriptor.known.first(where: { $0.key == key })
                ?? ProjectDescriptor(key: key, name: key, aliases: [],
                                     tracker: CandidatePlanner.tracker(for: key, context: .load(defaults: defaults)))
            resolveDirect(project: descriptor, number: number, explicitTracker: tracker, defaults: defaults)
        case let .github(spec):
            let label: String
            switch spec {
            case let .pullRequest(number, _): label = "PR \(number)"
            case let .workflowRun(id, _): label = "Run \(id)"
            case .issue: return
            }
            let generation = directGeneration
            overlay.setInput("Checking \(label)…")
            editTask = Task { [weak self] in
                guard let self else { return }
                let line = await resolver.resolve(spec)
                guard !Task.isCancelled, generation == directGeneration, overlay.isVisible else { return }
                if let line {
                    overlay.replacePinnedResults([line], selecting: line.key)
                    overlay.setInput(nil); appState?.activity = line.title
                } else {
                    overlay.showPinnedStatus("No verified match for \(label)")
                    appState?.activity = "No match"
                }
            }
        }
    }

    private func resolveDirect(project: ProjectDescriptor, number: Int, explicitTracker: Tracker? = nil,
                               directory: TrackerDirectory = .shared, defaults: UserDefaults = .standard) {
        notePinnedEditing()
        editTask?.cancel(); directGeneration += 1
        let generation = directGeneration
        let key = "\(project.key)-\(number)"
        PinnedTicketContext(project: project.key, number: number).persist(defaults: defaults)
        overlay.setInput(key); appState?.activity = "Resolving \(key)…"
        let trackers = explicitTracker.map { [$0] }
            ?? directory.routes(for: project.key, preferred: project.tracker, allowUndiscovered: true)
        let plan = DirectEntryResolutionPlanner.plan(project: project.key, key: key, trackers: trackers)
        editTask = Task {
            let matches = await resolver.resolve(plan)
            guard !Task.isCancelled, generation == directGeneration, overlay.isVisible else { return }
            if let resolved = matches.first,
               case let .issue(tracker, _) = resolved.proposal.spec {
                let line = resolved.line
                overlay.replacePinnedResults(matches.map(\.line), selecting: line.key)
                if matches.count == 1 {
                    var context = ResolutionContext.load(defaults: defaults)
                    context.saw(project: project.key, on: tracker, defaults: defaults)
                }
                PinnedTicketContext(project: project.key, number: number).persist(defaults: defaults)
                appState?.activity = line.title
            } else {
                overlay.showPinnedStatus("No real match for \(key)")
                overlay.setInput(key)
                appState?.activity = "No match for \(key)"
            }
        }
    }

    private func resetEditing() {
        editTask?.cancel(); editTask = nil; editState.clear()
    }

    private func notePinnedEditing() {
        guard !didBeginPinnedEdit else { return }
        didBeginPinnedEdit = true
        appState?.activity = "Pinned · editing"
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
        appState?.activity = "Ready"
    }

    private static func projectAndNumber(from key: String) -> (String, Int)? {
        guard let token = TokenParser.parse([key]).first,
              case let .issueKey(project, number) = token.kind else { return nil }
        return (project, number)
    }
}
