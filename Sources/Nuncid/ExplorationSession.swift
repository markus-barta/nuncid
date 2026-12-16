import AppKit
import CoreGraphics
import SwiftUI

/// Keep at least 100 ms between serial OCR starts. For brief reads, rest
/// at least as long as the work took. Heavy reads and constrained systems
/// retain the full pause. Each deadline belongs to one read, with no catch-up.
enum ExplorationReadPacing {
    static func nextStart(after start: ContinuousClock.Instant, finished: ContinuousClock.Instant,
                          constrained: Bool) -> ContinuousClock.Instant {
        let interval = Duration.milliseconds(100)
        let work = finished - start
        let pause = constrained ? interval : min(interval, max(work, interval - work))
        return finished + pause
    }
}

private struct ExplorationJob {
    let id: String
    let literal: String
    let specs: [CandidateSpec]
    let contextReason: String
    var category: ScreenReferenceCategory = .unknown
    var confirmation: GitHubHostConfirmation?
    var explicitIssue = false
    var revision: UInt64?
    var outcome: ExplorationOutcome = .queued
    var lines: [TicketLine] = []
    var matches: [CandidateSpec] = []
    var missingTool: LookupFailure.Tool?
    var expiresAt: Date?
}

private struct ExplorationOccurrence {
    let jobID: String
    let anchor: ScanFeedbackAnchor
    let confidence: Double
    var explicitIssue = false
    var mention: GitHubMention? = nil

    func covered(by blockers: [CGRect]) -> Bool {
        blockers.contains { $0.intersects(anchor.bounds) }
    }
}

#if DEBUG
private actor ExplorationLookupFixture {
    private(set) var calls = 0
    private var missing: CandidateSpec? = .issue(tracker: .pma, key: "NUNCID-1")
    func omit(_ spec: CandidateSpec?) { missing = spec }
    func lookup(_ spec: CandidateSpec) async -> TicketLine? {
        calls += 1
        guard spec != missing else { return nil }
        try? await Task.sleep(nanoseconds: 100_000_000)
        return TicketLine(key: spec.cacheKey, state: "open", title: "Synthetic lifetime fixture", source: "ppm")
    }
}
#endif

private final class ExplorationMarkerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private typealias ExplorationMarker = (CGRect, ExplorationOutcome, Bool)

private final class ExplorationMarkerView: NSView {
    var markers: [ExplorationMarker] = [] { didSet { needsDisplay = true } }
    var appearancePreferences = MarkerAppearancePreferences() {
        didSet { if oldValue != appearancePreferences { needsDisplay = true } }
    }
    override func draw(_ dirtyRect: NSRect) {
        for (bounds, outcome, selected) in markers {
            let state = outcome.markerState
            MarkerRenderer.draw(bounds: bounds, state: state, selected: selected,
                                style: appearancePreferences[state])
        }
    }
}

@MainActor private final class ExplorationMarkerSurface {
    let panel: ExplorationMarkerPanel
    let view = ExplorationMarkerView()
#if DEBUG
    private(set) var updates = 0
#endif

    init() {
        panel = ExplorationMarkerPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false; panel.sharingType = .none
        view.appearancePreferences = MarkerAppearancePreferences.load()
        panel.contentView = view
    }

    /// Keep hit testing live while avoiding window-server work on a steady frame.
    func apply(frame: CGRect, markers: [ExplorationMarker]? = nil) {
        let resize = panel.frame != frame
        let redraw = markers.map { !view.markers.elementsEqual($0, by: ==) } ?? false
        let show = !(markers ?? view.markers).isEmpty
        let reorder = panel.isVisible != show
        guard resize || redraw || reorder else { return }
#if DEBUG
        updates += 1
#endif
        if resize { panel.setFrame(frame, display: false) }
        if redraw, let markers { view.markers = markers }
        if reorder {
            if show { panel.orderFrontRegardless() }
            else { panel.orderOut(nil) }
        }
    }
}

/// Owns one explicit exploration session. Geometry and lookup lifetimes are
/// separate: scrolling discards screen coordinates, not useful resolver work.
@MainActor final class ExplorationSession {
    private let screen: ScreenSession
    private let ocr: ScreenOCR
    private let resolver: TicketResolver
    private let planner: TicketEvidencePlanner
    private let overlay: OverlayController
    var onStateChange: ((Bool, Bool, String) -> Void)?
    enum Pause: String {
        case desktop = "Detection paused · Waiting for desktop access"
        case capture = "Detection paused · Waiting for capture access"
        case display = "Detection paused · Display unavailable"
    }
    var onPauseRequested: ((Pause) -> Void)?
    var onSelectionClaimed: (() -> Void)?
    private(set) var isActive = false
    private(set) var automaticEnabled = false
    private var presentationHeld = false
    private var heldPointer: CGPoint?
    private var presentationGeneration = 0
    private var manualRequests = Set<String>()
    private var sessionGeneration = 0
    private var geometryGeneration = 0
    private var jobs: [String: ExplorationJob] = [:] {
        didSet { markerInputs = nil }
    }
    private var occurrences: [ExplorationOccurrence] = [] {
        didSet { cachedVisibleIDs = nil; markerInputs = nil }
    }
    var hasSourceAnchors: Bool { !occurrences.isEmpty }
#if DEBUG
    private var tickDisplayReads = 0
    private var dispatchPasses = 0
    private var markerBuilds = 0
#endif
    private var lastDispatchLimit = 0
    private var cachedVisibleIDs: [String]?
    private var previousNavigationIDs: [String] = []
    private var workers: [String: Task<Void, Never>] = [:]
    private var discovery: Task<Void, Never>?
    private var readStarted: ContinuousClock.Instant?
    private var tiles = ExplorationScanQueue()
    private var focus = CGPoint.zero {
        didSet { if focus != oldValue { cachedVisibleIDs = nil } }
    }
    private var displays: [ExplorationDisplay] = []
    private var source: LookupSourceSnapshot?
    private var lastValidation = Date.distantPast
    private var refreshAfter: Date?
    private var selected: String? {
        didSet { if oldValue != selected { selectedLineID = nil } }
    }
    private var selectedLineID: String?
    private var selectedBounds: CGRect?
    private var promoted: String?
    private var hover = ExplorationHover()
    private var hoveredAnchor: ScanFeedbackAnchorID?
    private var lastHoverPoint: CGPoint?
    private var enteredByMovement = false
    private var inputGeneration = 0
    private var removeInputMonitor: (() -> Void)?
    private var observeInput: (@escaping (NSEvent) -> Void) -> (() -> Void)? = { handler in
        let events: NSEvent.EventTypeMask = [.scrollWheel, .leftMouseDragged, .leftMouseUp, .keyDown]
        guard let token = NSEvent.addGlobalMonitorForEvents(matching: events, handler: handler) else { return nil }
        return { NSEvent.removeMonitor(token) }
    }
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var markerAppearanceObserver: NSObjectProtocol?
    private var markerSurfaces: [UInt32: ExplorationMarkerSurface] = [:]

    init(ocr: ScreenOCR, resolver: TicketResolver, planner: TicketEvidencePlanner, overlay: OverlayController,
         screen: ScreenSession = .shared) {
        self.screen = screen
        self.ocr = ocr; self.resolver = resolver; self.planner = planner; self.overlay = overlay
        overlay.onRefreshSelection = { [weak self] in
            guard let self else { return }
            // Invalidate any move still waiting for its animation to begin.
            presentationGeneration += 1
            refreshSelection()
        }
    }

    private func mayContinue(_ read: ScreenSession.Read) -> Bool {
        guard read.current else {
            suspend(clearAnchors: true)
            // An obsolete completion after unlock must not pause a fresh desktop.
            if !screen.available { onPauseRequested?(.desktop) }
            return false
        }
        return true
    }

    func start(at point: CGPoint) {
        guard mayContinue(screen.read) else { return }
        let current = Self.currentDisplays()
        guard CGPreflightScreenCaptureAccess(), let first = ExplorationPolicy.orderedDisplays(current, around: point).first else {
            suspend(clearAnchors: true); onPauseRequested?(current.isEmpty ? .display : .capture); return
        }
        let point = current.contains(where: { $0.frame.contains(point) }) ? point : CGPoint(x: first.content.midX, y: first.content.midY)
        focus = point
        lastHoverPoint = point
        if isActive, automaticEnabled, current == displays, refreshAfter == nil {
            tiles.follow(point)
            let hit = occurrence(at: point)
            promoted = hit?.jobID
            if let promoted {
                selectedBounds = hit?.anchor.bounds
                select(promoted, retry: false, near: point)
            }
            pump()
            return
        }
        if !isActive {
            sessionGeneration += 1
            isActive = true
            installObservers()
        }
        automaticEnabled = true
        installInputMonitor()
        refresh(useCurrentPointer: false)
    }

    /// A pin can revisit a screen result after the last marker disappears.
    /// Cancel those workers too. Typed lookups belong to the coordinator.
    func pauseForDesktop() {
        guard isActive else { return }
        suspend(clearAnchors: true)
    }

    /// Cancel screen reads, retaining cached/manual navigation. Generation
    /// gates reject late completions; interrupted jobs can be queued again.
    func suspend(clearAnchors: Bool = false) {
        automaticEnabled = false
        sessionGeneration += 1
        cancelDiscovery(); tiles = ExplorationScanQueue(); refreshAfter = nil
        workers.values.forEach { $0.cancel() }; workers.removeAll(); manualRequests.removeAll()
        for id in jobs.keys where jobs[id]?.outcome == .resolving { jobs[id]?.outcome = .queued }
        hover = ExplorationHover(); hoveredAnchor = nil
        if clearAnchors { invalidateGeometry() }
        if !hasSourceAnchors { releaseSource() }
        renderMarkers()
    }

    /// Direct entry owns presentation until an explicit source selection.
    func holdPresentation() {
        presentationGeneration += 1
        heldPointer = NSEvent.mouseLocation
        presentationHeld = true; selected = nil; promoted = nil
        renderMarkers()
    }

    func end() {
        // The menu and Escape are armed before the first eligible target or
        // capture permission. Always report the stop, even with no OCR to cancel.
        defer { onStateChange?(false, false, "Ready") }
        guard isActive || presentationHeld else { return }
        isActive = false; automaticEnabled = false; presentationHeld = false
        manualRequests.removeAll()
        sessionGeneration += 1
        cancelDiscovery()
        workers.values.forEach { $0.cancel() }; workers.removeAll()
        jobs.removeAll(); occurrences.removeAll(); previousNavigationIDs.removeAll(); tiles = ExplorationScanQueue()
        refreshAfter = nil; selected = nil; selectedBounds = nil; promoted = nil
        hover = ExplorationHover(); hoveredAnchor = nil
        lastHoverPoint = nil
        hideMarkers()
        markerSurfaces.removeAll(); displays.removeAll()
        releaseSource()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let markerAppearanceObserver { NotificationCenter.default.removeObserver(markerAppearanceObserver) }
        markerAppearanceObserver = nil
    }

    func externalContentMayMove() {
        guard automaticEnabled || hasSourceAnchors else { return }
        if displays.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) { invalidateGeometry() }
    }

    func invalidateGeometry() {
        guard isActive else { return }
        cancelDiscovery()
        if !occurrences.isEmpty { previousNavigationIDs = visibleJobIDs() }
        occurrences.removeAll(); tiles = ExplorationScanQueue(); hover = ExplorationHover(); hoveredAnchor = nil
        hideMarkers()
        if !automaticEnabled { releaseSource() }
        refreshAfter = automaticEnabled ? Date().addingTimeInterval(ExplorationPolicy.settleDuration) : nil
    }

    func tick() {
        guard isActive, automaticEnabled || hasSourceAnchors else { return }
#if DEBUG
        tickDisplayReads += 1
#endif
        let currentDisplays = Self.currentDisplays()
        guard CGPreflightScreenCaptureAccess(), !currentDisplays.isEmpty else {
            if automaticEnabled || !occurrences.isEmpty {
                suspend(clearAnchors: true)
                onPauseRequested?(currentDisplays.isEmpty ? .display : .capture)
            }
            return
        }
        if currentDisplays != displays {
            displays = currentDisplays
            invalidateGeometry()
            if !automaticEnabled { return }
        }
        let now = Date()
        let preferences = ExplorationPreferences.load()
        if !preferences.refreshOnSourceWindowChanges {
            source = nil
        } else if now.timeIntervalSince(lastValidation) >= LookupSourceLifecyclePolicy.validationInterval {
            lastValidation = now
            updateSource(LookupSourceSnapshot.capture(), preferences: preferences)
        }
        guard automaticEnabled else { renderMarkers(); return }
        if let deadline = refreshAfter {
            if now >= deadline { refresh(useCurrentPointer: true) }
            return
        }
        if readStarted != nil { updateReadProgress() }
        let point = NSEvent.mouseLocation
        updateHover(at: point, now: now, delay: Double(preferences.hoverMilliseconds) / 1_000)
        renderMarkers()
        // Discovery, hover promotion, retry and completion already request
        // dispatch. Only a live limit change needs the timer to reconsider it.
        pump(limit: preferences.parallelLookups, onlyIfLimitChanged: true)
    }

    private func updateHover(at point: CGPoint, now: Date, delay: TimeInterval) {
        // Discovering an ID under a stationary cursor is not a new gesture.
        let moved = lastHoverPoint.map { $0 != point } ?? false
        lastHoverPoint = point
        if presentationHeld, heldPointer == point { return }
        let candidate = occurrence(at: point)
        // Uncovering a marker beneath a resting pointer is not a request
        // to replace manual entry. A visible target still gets its full dwell.
        heldPointer = presentationHeld && candidate == nil ? point : nil
        if candidate?.anchor.id != hoveredAnchor {
            enteredByMovement = moved
            hoveredAnchor = candidate?.anchor.id
            hover = ExplorationHover()
        }
        if candidate?.jobID != hover.candidate {
            promoted = candidate?.jobID
            pump()
        }
        if let id = hover.update(candidate: candidate?.jobID, now: now, delay: delay) {
            selectedBounds = candidate?.anchor.bounds
            select(id, retry: false, near: point, revisitAt: enteredByMovement ? now : nil)
        }
    }

    private func rememberSource(preferences: ExplorationPreferences) {
        guard preferences.refreshOnSourceWindowChanges else { source = nil; return }
        let current = LookupSourceSnapshot.capture()
        if current?.processIdentifier != ProcessInfo.processInfo.processIdentifier, sourceIsOnDisplay(current) { source = current }
    }

    private func updateSource(_ current: LookupSourceSnapshot?, preferences: ExplorationPreferences) {
        // Terminal/TUI titles can change on every status update without moving
        // any IDs. Automatic source polling is therefore explicitly opt-in.
        guard preferences.refreshOnSourceWindowChanges else { return }
        // Focusing our card does not move its source. External activation does.
        let sameWindow = source?.windowIdentifier != nil && current?.windowIdentifier == source?.windowIdentifier
        let sourceDisappeared = current?.processIdentifier == source?.processIdentifier && current?.windowIdentifier == nil
        if current?.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           sourceIsOnDisplay(current) || sameWindow || sourceDisappeared, current != source {
            source = current
            invalidateGeometry()
        }
    }

    /// Returns false only outside a session so ordinary pinned navigation can
    /// retain its existing behavior. Unknown outcomes are normal-wheel entries.
    func navigate(_ direction: Int, includeMisses: Bool) -> Bool {
        guard isActive else { return false }
        guard overlay.browsesResults else { return true }
        guard let next = nextResult(direction, includeMisses: includeMisses) else { return true }
        let generation = sessionGeneration
        let presentation = presentationGeneration
        let previous = selected
        overlay.prepareExplorationNavigation(direction)
        DispatchQueue.main.asyncAfter(deadline: .now() + SpatialRailTransitionPolicy.directionLeadTime) { [weak self] in
            guard let self, isActive, generation == sessionGeneration, presentation == presentationGeneration, selected == previous else { return }
            selectedBounds = occurrences.filter { $0.jobID == next.jobID }.min {
                ExplorationPolicy.distance($0.anchor.bounds, to: self.focus) < ExplorationPolicy.distance($1.anchor.bounds, to: self.focus)
            }?.anchor.bounds
            select(next.jobID, retry: includeMisses, near: focus, revisitAt: Date(), lineID: next.lineID)
        }
        return true
    }

    private struct ResultStop: Hashable {
        let jobID: String
        let lineID: String?
    }

    // One screen occurrence can have several verified destinations. Keep
    // pending jobs and misses in spatial order, but visit each result once.
    private func nextResult(_ direction: Int, includeMisses: Bool) -> ResultStop? {
        let ids = navigationIDs()
        let targets = navigationTargets(ids, includeMisses: includeMisses)
        var stops: [ResultStop] = []
        var eligible = Set<ResultStop>()
        var byLineID: [String: ResultStop] = [:]
        var current: ResultStop?
        for id in ids {
            guard let job = jobs[id] else { continue }
            let chosen = id == selected
            let lineID = chosen ? selectedLineID ?? job.lines.first?.id : nil
            if job.lines.isEmpty || (chosen && !job.lines.contains { $0.id == lineID }) {
                // A miss still anchors the wheel even when it is skipped.
                let stop = ResultStop(jobID: id, lineID: nil)
                stops.append(stop)
                if chosen { current = stop }
                if job.lines.isEmpty && targets.contains(id) { eligible.insert(stop) }
            }
            guard targets.contains(id) else { continue }
            for line in job.lines where !line.key.isEmpty {
                if let existing = byLineID[line.id] {
                    if line.id == lineID { current = existing }
                    continue
                }
                let stop = ResultStop(jobID: id, lineID: line.id)
                byLineID[line.id] = stop
                stops.append(stop)
                if line.id == lineID { current = stop }
                eligible.insert(stop)
            }
        }
        return ExplorationPolicy.next(in: stops, selected: current, direction: direction, eligible: eligible)
    }

    // Separate authorizations can still name the same single ticket. Keep
    // one wheel stop for it, preferring the occurrence already selected.
    private func navigationTargets(_ ids: [String], includeMisses: Bool) -> Set<String> {
        var seen = Set<CandidateSpec>()
        var targets = Set<String>()
        let selectedJob = selected.flatMap { ids.contains($0) ? jobs[$0] : nil }
        for id in ids {
            guard let job = jobs[id], job.outcome.isNavigable(includeMisses: includeMisses) else { continue }
            if job.category == .issue, job.specs.count == 1 {
                if id != selected, let current = selectedJob,
                   current.specs == job.specs, current.outcome.isNavigable(includeMisses: includeMisses) { continue }
                guard seen.insert(job.specs[0]).inserted else { continue }
            }
            targets.insert(id)
        }
        return targets
    }

    private func select(_ id: String, retry: Bool, near point: CGPoint, revisitAt now: Date? = nil, lineID: String? = nil) {
        guard var job = jobs[id] else { return }
        focus = point
        onSelectionClaimed?()
        presentationHeld = false; presentationGeneration += 1
        selected = id; promoted = id
        // A rescan or a pending wheel stop identifies the job only. Keep
        // its chosen owner until the job changes or a new result is chosen.
        if let lineID { selectedLineID = lineID }
        if !automaticEnabled { manualRequests.insert(id) }
        if let now, job.outcome == .matched, let expiry = job.expiresAt, now >= expiry {
            // Only a new hover or explicit navigation can refresh a verified route.
            job.outcome = .queued; job.lines = []; job.expiresAt = nil
            jobs[id] = job
        }
        if retry, job.outcome == .missed {
            job.missingTool = nil
            job.outcome = .queued
            jobs[id] = job
            // Bypass only these negative entries, never the entire cache.
            let specs = job.specs
            let generation = sessionGeneration
            workers[id] = Task { [weak self] in
                guard let self else { return }
                await resolver.forgetMisses(for: specs)
                guard !Task.isCancelled, isActive, generation == sessionGeneration else { return }
                workers[id] = nil
                pump()
            }
        }
        present(job, near: point)
        renderMarkers(); pump()
    }

    private func refreshSelection() {
        guard !presentationHeld, let selected, let current = jobs[selected] else { return }
        present(current, near: focus, refreshing: true)
    }

    // Only the current screen reference owns these actions. Reuse an already
    // resolved line, and recheck the route before making it the selected pin.
    private func acceptsAction(for job: ExplorationJob) -> Bool {
        guard isActive, !presentationHeld, selected == job.id, let live = jobs[job.id],
              live.specs == job.specs, live.revision == job.revision, live.outcome == job.outcome,
              live.lines == job.lines, screen.available else { return false }
        guard job.category == .issue else { return true }
        let access = TrackerDirectory.IssueAccess(job.explicitIssue ? .explicit : .screen, revision: job.revision)
        guard job.specs.allSatisfy(access.permits) else {
            // A rejected picker or retry must not return on a later
            // refresh, including dismissal of a number-entry hint.
            retireChangedRoute(job)
            return false
        }
        return true
    }

    private func presentChoice(_ job: ExplorationJob, near point: CGPoint, refreshing: Bool) {
        let options = job.lines.compactMap { Tracker(rawValue: $0.source) }
        guard let first = job.lines.first, options.count == job.lines.count, Set(options).count == options.count else {
            overlay.showExploration([], status: "Paste a complete ticket link", near: point,
                                    refreshing: refreshing, unresolvedTracker: true)
            return
        }
        let status = "Choose a tracker for " + first.key
        overlay.showExploration([], status: status, near: point,
                                refreshing: refreshing, unresolvedTracker: true) { [weak self] in
            guard let self else { return }
            overlay.chooseTracker(for: first.key, options: options, verified: true) { [weak self] choice in
                guard let self else { return }
                guard let choice else {
                    overlay.offerTrackerSelection(first.key) { [weak self] in
                        guard let self else { return }
                        guard acceptsAction(for: job) else {
                            overlay.showPinnedStatus("Tracker changed · Point at the ticket again")
                            return
                        }
                        presentChoice(job, near: point, refreshing: true)
                    }
                    return
                }
                guard acceptsAction(for: job), let line = job.lines.first(where: { $0.source == choice.rawValue }) else {
                    overlay.showPinnedStatus("Tracker changed · Point at the ticket again")
                    return
                }
                selectedLineID = line.id
                present(job, near: point, refreshing: true)
            }
        }
        onStateChange?(true, false, status)
    }

    private func present(_ job: ExplorationJob, near point: CGPoint, refreshing: Bool = false) {
        // A named issue being checked or showing a miss is not the saved
        // ticket, even before discovery finds a route for it.
        let unresolved = job.category == .issue && job.lines.isEmpty
        let status: String?
        switch job.outcome {
        case .queued, .resolving:
            if job.specs.isEmpty {
                status = job.category == .issue && job.literal.contains("-") ? "No tracker yet for \(job.literal)"
                    : "\(job.literal) · \(job.contextReason). Add context or paste a complete reference."
            } else {
                status = "Checking \(job.literal)…"
            }
        case .missed:
            if !overlay.browsesResults, !job.specs.isEmpty, job.confirmation == nil {
                let target = ExplorationPolicy.missTarget(literal: job.literal, specs: job.specs)
                let message = ExplorationPolicy.missStatus(literal: job.literal, specs: job.specs,
                                                           missingTool: job.missingTool, browse: false)
                overlay.showExploration([], status: message, near: point, refreshing: refreshing,
                                        gitHub: job.category == .pullRequest || job.category == .workflowRun,
                                        unresolvedTracker: unresolved) { [weak self] in
                    self?.overlay.offerRetry(target, problem: job.missingTool.map(ManualLookupProblem.unavailable)) { [weak self] in
                        guard let self else { return }
                        guard acceptsAction(for: job) else {
                            overlay.showPinnedStatus("Reference changed · Point again to retry")
                            return
                        }
                        select(job.id, retry: true, near: focus)
                    }
                }
                onStateChange?(true, false, message)
                return
            }
            status = overlay.browsesResults
                ? ExplorationPolicy.missStatus(literal: job.literal, specs: job.specs, missingTool: job.missingTool)
                : "No match for " + job.literal
        case .matched: status = nil
        }
        if !overlay.browsesResults, selectedLineID == nil, !job.lines.isEmpty,
           job.lines.count > 1 || (job.category == .issue && job.specs.count > 1) {
            presentChoice(job, near: point, refreshing: refreshing)
            return
        }
        let current = job.lines.first { selectedLineID == nil || $0.id == selectedLineID }
        if current == nil, !job.lines.isEmpty {
            // The chosen owner disappeared on refresh. Do not silently
            // open, copy or remember a different owner's ticket.
            let unavailable = overlay.browsesResults ? "Match unavailable · Scroll to browse other results"
                : "Match unavailable · Point at another ticket"
            overlay.showExploration([], status: unavailable, near: point,
                                    refreshing: refreshing, unresolvedTracker: true)
            onStateChange?(true, false, unavailable)
            return
        }
        var lines = job.lines
        if let current, !overlay.browsesResults {
            // No neighbor collection, deduplication, or ranking explanation.
            lines = [current]
        } else if let current {
            // The candidate cap applies to jobs, not their combined matches.
            var groups = navigationIDs().compactMap { jobs[$0]?.lines }
            groups.append(job.lines)
            var matches = HoverResultPolicy.visible(from: groups, limit: .max)
            if let index = matches.firstIndex(where: { $0.id == current.id }) {
                // A linked occurrence can still hold an older copy of this ticket.
                matches[index] = TicketLine(key: current.key, state: current.state, title: current.title,
                    source: current.source, metadata: [current.metadata, "Matched: \(job.contextReason)"].filter { !$0.isEmpty }.joined(separator: " · "),
                    detail: current.detail, destination: current.destination, identity: current.id)
                let count = HoverResultPolicy.maximumResults
                lines = matches.count <= count ? matches : (0..<count).map {
                    matches[(index - count / 2 + $0 + matches.count) % matches.count]
                }
            }
        }
        // An unresolved GitHub mention can have no request specs at all.
        let pendingGitHub = lines.isEmpty && (job.category == .pullRequest || job.category == .workflowRun)
        overlay.showExploration(lines, selecting: current?.id, status: status, near: point,
                                refreshing: refreshing, gitHub: pendingGitHub, confirmation: job.confirmation,
                                unresolvedTracker: unresolved)
        let activity = job.confirmation?.explanation ?? status
        onStateChange?(true, job.outcome == .matched, activity ?? current?.title ?? "Exploring")
    }

    private func navigationIDs() -> [String] {
        let visible = visibleJobIDs()
        if !previousNavigationIDs.isEmpty, visible.isEmpty || discovery != nil { return previousNavigationIDs }
        return visible
    }

    /// Only geometry and focus determine this order. Eligibility, hover
    /// promotion and lookup outcomes are evaluated by the callers on each use.
    private func visibleJobIDs() -> [String] {
        if let cachedVisibleIDs { return cachedVisibleIDs }
        var seen = Set<String>()
        let ids = occurrences.sorted {
            let lhs = ExplorationPolicy.distance($0.anchor.bounds, to: focus)
            let rhs = ExplorationPolicy.distance($1.anchor.bounds, to: focus)
            return lhs == rhs ? $0.jobID < $1.jobID : lhs < rhs
        }.compactMap { seen.insert($0.jobID).inserted ? $0.jobID : nil }
        cachedVisibleIDs = ids
        return ids
    }

    private func pump(limit: Int = ExplorationPreferences.load().parallelLookups, onlyIfLimitChanged: Bool = false) {
        guard isActive, !onlyIfLimitChanged || limit != lastDispatchLimit else { return }
        lastDispatchLimit = limit
        guard workers.count < limit else { return }
#if DEBUG
        dispatchPasses += 1
#endif
        let allowed = automaticEnabled ? visibleJobIDs() : manualRequests.sorted()
        var pending = allowed.filter { jobs[$0]?.outcome == .queued && jobs[$0]?.specs.isEmpty == false }
        if let promoted, automaticEnabled || manualRequests.contains(promoted), jobs[promoted]?.outcome == .queued, jobs[promoted]?.specs.isEmpty == false { pending.insert(promoted, at: 0) }
        for id in ExplorationPolicy.dispatch(pending: pending, running: Set(workers.keys), promoted: promoted, limit: limit) {
            guard let job = jobs[id] else { continue }
            jobs[id]?.outcome = .resolving
            let generation = sessionGeneration
            let read = screen.read
            workers[id] = Task { [weak self] in
                guard let self else { return }
                // Revisit only verified owners. Direct links always have a single target.
                let specs = job.matches.isEmpty ? job.specs : job.matches
                let access: TrackerDirectory.IssueAccess? = job.category == .issue
                    ? .init(job.explicitIssue ? .explicit : .screen, revision: job.revision) : nil
                let (results, missingTool) = await resolver.resolveScreen(specs, read: read, access: access)
                guard !Task.isCancelled, isActive, generation == sessionGeneration, mayContinue(read) else { return }
                if let access, !specs.allSatisfy(access.permits) {
                    retireChangedRoute(job)
                    return
                }
                let lines = results.map(\.line)
                // A revisit can cover only a subset of the original owners.
                jobs[id]?.missingTool = specs == job.specs ? missingTool : nil
                jobs[id]?.lines = lines
                // A temporary failure on one verified route must not remove it
                // from future revisits. A full miss allows explicit retry of all.
                if job.matches.isEmpty || lines.isEmpty { jobs[id]?.matches = results.map(\.spec) }
                jobs[id]?.expiresAt = results.map(\.expiresAt).min()
                jobs[id]?.outcome = lines.isEmpty ? .missed : .matched
                workers[id] = nil; manualRequests.remove(id)
                refreshSelection()
                renderMarkers(); pump()
            }
        }
    }

    // A changed route is neither a miss nor an invitation to try another
    // profile. The next scan will classify the key against the new catalog.
    private func retireChangedRoute(_ job: ExplorationJob) {
        let id = job.id
        workers[id] = nil; manualRequests.remove(id)
        jobs[id] = nil
        occurrences.removeAll { $0.jobID == id }
        if !automaticEnabled, !hasSourceAnchors { releaseSource() }
        previousNavigationIDs.removeAll { $0 == id }
        if promoted == id { promoted = nil }
        if selected == id {
            selected = nil; selectedBounds = nil
            let status: String
            if job.explicitIssue, case let .issue(tracker, _) = job.specs.first {
                status = "Tracker \(tracker.rawValue) is no longer available."
            } else { status = "Trackers changed · Point at the ticket again." }
            overlay.retireScreenIssue(status, near: focus)
            onStateChange?(true, false, status)
        }
        renderMarkers(); pump()
    }

    /// Scan priority follows the pointer independently of card placement.
    /// Keep the last useful focus when the pointer is over our UI or a menu.
    private func scanPointer() -> CGPoint? {
        let point = NSEvent.mouseLocation
        guard displays.contains(where: { $0.content.contains(point) }),
              !overOwnWindow(CGRect(origin: point, size: CGSize(width: 1, height: 1))) else { return nil }
        return point
    }

    private func cancelDiscovery() {
        geometryGeneration += 1
        discovery?.cancel(); discovery = nil
        readStarted = nil
        overlay.setReadStatus(nil)
    }

    private func updateReadProgress(at now: ContinuousClock.Instant = .now) {
        guard let readStarted, now - readStarted >= .seconds(1),
              !presentationHeld, selected == nil else { return }
        overlay.setReadStatus("Reading text… · Esc to cancel")
    }

    /// The window snapshot predates the actor hop. Include queueing and sleep
    /// in its age, and reject late results before classification or lookup.
    private func acceptRead(generation: Int, retried: Bool, at now: ContinuousClock.Instant = .now,
                            retry: () -> Void) -> Bool {
        guard !Task.isCancelled, generation == geometryGeneration, automaticEnabled, isActive,
              let started = readStarted else { return false }
        readStarted = nil
        overlay.setReadStatus(nil)
        if now - started < .seconds(2) { return true }
        if !retried {
            retry()
        } else {
            discovery = nil
            let status = "Read timed out · Toggle detection to retry"
            if !presentationHeld, selected == nil { overlay.setReadStatus(status) }
            onStateChange?(true, selected.flatMap { jobs[$0]?.outcome } == .matched, status)
        }
        return false
    }

    private func retrySlowRead() {
        guard CGPreflightScreenCaptureAccess() else {
            suspend(clearAnchors: true); onPauseRequested?(.capture); return
        }
        if let point = scanPointer() { focus = point }
        refresh(useCurrentPointer: false, retried: true)
    }

    private func refresh(useCurrentPointer: Bool, retried: Bool = false) {
        guard isActive, automaticEnabled else { return }
        let read = screen.read
        displays = Self.currentDisplays()
        guard !displays.isEmpty else {
            suspend(clearAnchors: true); onPauseRequested?(.display); return
        }
        cancelDiscovery()
        if !occurrences.isEmpty { previousNavigationIDs = visibleJobIDs() }
        occurrences.removeAll(); hideMarkers(); refreshAfter = nil
        for id in Array(markerSurfaces.keys) where !displays.contains(where: { $0.id == id }) {
            markerSurfaces.removeValue(forKey: id)
        }
        // Remove unreachable cache records to keep long sessions bounded. The
        // resolver still holds its normal TTL cache; active/selected jobs survive.
        if jobs.count >= ExplorationPolicy.maximumCandidates {
            jobs = jobs.filter { workers[$0.key] != nil || $0.key == selected }
        }
        rememberSource(preferences: .load())
        tiles.reset(displays: displays, focus: focus, pointer: useCurrentPointer ? scanPointer() : nil)
        let generation = geometryGeneration
        onStateChange?(true, selected.flatMap { jobs[$0]?.outcome } == .matched, "Exploring outward from pointer…")
        discovery = Task { [weak self] in
            guard let self, !Task.isCancelled, generation == geometryGeneration, mayContinue(read) else { return }
            var contextReads = Set<String>()
            // At most one mixed tile can wait on catalog I/O while we scan
            // ahead. Keep the existing single OCR pass per tile.
            var deferred = initialCatalogLoad()
            var nextStart: ContinuousClock.Instant?
            defer { deferred?.cancel() }
            while !tiles.isEmpty || deferred != nil {
                if tiles.isEmpty {
                    await deferred?.value
                    deferred = nil
                    guard !Task.isCancelled, generation == geometryGeneration else { return }
                    continue
                }
                // Wait only when there is another tile, including any context
                // reread queued by the final deferred classification.
                if let nextStart, nextStart > .now {
                    do { try await Task.sleep(until: nextStart, clock: .continuous) } catch { return }
                }
                guard !Task.isCancelled, isActive, generation == geometryGeneration else { return }
                guard mayContinue(read) else { return }
                guard let tile = tiles.next(near: scanPointer()) else { break }
                guard let capture = tile.display.capturePlan(for: tile.bounds) else { continue }
                readStarted = .now
                let observation = DeveloperObservation()
                let windows = ScreenContextGeometry.windows(for: capture)
                let (started, recognized) = await ocr.recognizeFragments(plan: capture, read: read)
                guard !Task.isCancelled, generation == geometryGeneration, mayContinue(read) else { return }
                guard read.matches(capture) else { invalidateGeometry(); return }
                guard acceptRead(generation: generation, retried: retried, retry: retrySlowRead) else { return }
                let captureBounds = capture.appKitRect(forQuartz: capture.rect)
                let (fragments, input) = ScreenContextGeometry.visibleText(
                    recognized, in: captureBounds, windows: windows, blockers: ownWindowFrames)
                let references = await planner.classifyScreen(input)
                guard !Task.isCancelled, generation == geometryGeneration, mayContinue(read) else { return }
                guard read.matches(capture) else { invalidateGeometry(); return }
                deferred = await scheduleReferences(references, input: input, generation: generation, previous: deferred) { [self] ready, phase in
                    guard self.mayContinue(read), read.matches(capture) else { return }
                    self.publish(ready, phase: phase, observation: observation, fragments: fragments, tile: tile, windows: windows,
                                 captureBounds: captureBounds, contextReads: &contextReads)
                }
                guard !Task.isCancelled, isActive, generation == geometryGeneration else { return }
                let system = ProcessInfo.processInfo
                nextStart = ExplorationReadPacing.nextStart(after: started, finished: .now,
                    constrained: system.isLowPowerModeEnabled || system.thermalState != .nominal)
            }
            discovery = nil
            previousNavigationIDs = visibleJobIDs()
            refreshSelection()
            if occurrences.isEmpty {
                onStateChange?(true, false, "Detection on · No visible ticket IDs")
                if !presentationHeld, selected == nil { overlay.showExploration([], status: "Detection on · No visible ticket IDs", near: focus) }
            }
        }
    }

    /// Reuse the one pending slot for an empty directory. OCR can start
    /// immediately, but the first tile still waits before inferring scope.
    private func initialCatalogLoad(directory: TrackerDirectory = .shared,
                                    catalog: TrackerDiscovery = .shared) -> Task<Void, Never>? {
        guard !directory.connections.isEmpty else { return nil }
        let needsRoutes = directory.projects.isEmpty
        let read = screen.read
        let refresh = Task {
            guard !Task.isCancelled, read.current else { return }
            _ = await catalog.refresh()
        }
        return needsRoutes ? refresh : nil
    }

    private enum TilePhase { case early, complete }

    /// One pending tile overlaps later OCR. Never resolve a provisional ID,
    /// lose bare labels or retain an unbounded queue of OCR context.
    private func scheduleReferences(_ references: [ClassifiedScreenReference], input: OCRContextInput,
                                    generation: Int, previous: Task<Void, Never>?,
                                    catalog: TrackerDiscovery = .shared,
                                    publish: @escaping @MainActor ([ClassifiedScreenReference], TilePhase) -> Void) async -> Task<Void, Never>? {
        let read = screen.read
        let batch = ExplorationReferenceBatch(references)
        guard previous != nil || !batch.projects.isEmpty else {
            publish(references, .complete)
            return nil
        }
        if !batch.immediate.isEmpty { publish(batch.immediate, .early) }
        // Even a tile with no new project key may contain a bare reference
        // whose scope changes when the preceding tile's catalog arrives.
        await previous?.value
        guard !Task.isCancelled, isActive, generation == geometryGeneration else { return nil }
        if batch.projects.isEmpty {
            let refreshed = await planner.classifyScreen(input)
            guard !Task.isCancelled, isActive, generation == geometryGeneration else { return nil }
            publish(batch.remaining(after: refreshed), .complete)
            return nil
        }
        return Task {
            guard !Task.isCancelled, generation == geometryGeneration, mayContinue(read) else { return }
            await catalog.refreshUnknownProjects(batch.projects)
            guard !Task.isCancelled, isActive, generation == geometryGeneration else { return }
            let refreshed = await planner.classifyScreen(input)
            guard !Task.isCancelled, isActive, generation == geometryGeneration else { return }
            publish(batch.remaining(after: refreshed), .complete)
        }
    }

    private func publish(_ references: [ClassifiedScreenReference], phase: TilePhase,
                         observation: DeveloperObservation?, fragments: [RecognizedTextFragment],
                         tile: ExplorationTile, windows: [ScreenContextWindow], captureBounds: CGRect,
                         contextReads: inout Set<String>) {
        var notes = DeveloperLog.shared.batch(for: observation)
        for reference in references where reference.isVisibleCandidate {
            let token = reference.token
            // Fragments were checked against our windows before classification.
            // A card can grow over a valid ID while the catalog is pending.
            // Filter current occlusion at render and hit-test time only.
            guard let anchor = ScanFeedbackAnchor(token: token, fragments: fragments),
                  ScreenContextGeometry.isCompleteIdentifier(anchor.bounds, in: captureBounds) else { continue }
            // Semantic identity, not literal equality: PR42 and run42 in
            // different repositories must never share a resolution job.
            let revision = reference.category == .issue ? TrackerDirectory.shared.configuration.revision : nil
            var specs = reference.lookupSpecs
            if reference.spec == nil, reference.category != .unknown, contextReads.count < 8 {
                let ownerID = ScreenContextGeometry.owner(of: anchor.bounds, windows: windows)
                let owner = ownerID.flatMap { id in windows.first { $0.id == id } }
                let contextKey: String
                if (reference.category == .pullRequest || reference.category == .workflowRun), let ownerID {
                    contextKey = "scope:\(ownerID)"
                } else {
                    contextKey = "\(reference.category.rawValue):\(token.raw):\(Int(anchor.bounds.midX / 20)):\(Int(anchor.bounds.midY / 20))"
                }
                if contextReads.insert(contextKey).inserted {
                    // A narrow crop recovers a --repo flag cut off the
                    // same command. A pull or run rereads its window so
                    // one GitHub URL can scope later mentions of that
                    // number. A cropped repository is never guessed.
                    let wider = ExplorationPolicy.contextRead(around: anchor.bounds, category: reference.category, owner: owner?.bounds, content: tile.display.content)
                    if wider.width > 20, wider.height > 20, !captureBounds.contains(wider) {
                        tiles.requestContext(ExplorationTile(display: tile.display, bounds: wider))
                    }
                }
            }
            let link = reference.category == .issue && reference.hasExplicitURL && !specs.isEmpty
            let overlap = occurrences.firstIndex { ExplorationPolicy.sameOccurrence($0.anchor.bounds, anchor.bounds) }
            var mention = GitHubMention(reference)
            let change = mention?.merge(previous: overlap.flatMap { occurrences[$0].mention }) ?? .ordinary
            var confirmation = reference.gitHubConfirmation.flatMap(GitHubHostConfirmation.init)
            confirmation?.inferredRepository = true
            var reason = reference.reason
            switch change {
            case .keep: continue
            case .withhold:
                specs = []
                confirmation = nil
                reason = "Repository unclear"
            case .ordinary, .preferRepository: break
            }
            let id = confirmation.map { "check-repo:" + $0.spec.cacheKey }
                ?? ExplorationPolicy.jobID(specs: specs, category: reference.category, anchor: anchor, explicitIssue: link)
            // A dispute can reuse the previous job's slot if this was its last marker.
            let newJob = jobs[id] == nil
            if newJob, change == .ordinary, jobs.count >= ExplorationPolicy.maximumCandidates { continue }
            var replacesSelection = false
            let candidate = ExplorationOccurrence(jobID: id, anchor: anchor, confidence: token.confidence ?? 0,
                                                  explicitIssue: link, mention: mention)
            if let index = overlap {
                // A wider tile may reveal a URL around a previously plain key.
                // Its single destination wins even over a verified fallback.
                let previous = occurrences[index]
                let prior = jobs[previous.jobID]
                let verified = prior?.outcome == .matched
                // A wider read can supply a repository without a host.
                // Keep the new choice even at identical OCR confidence.
                let strongerScope = prior?.specs.isEmpty == true &&
                    (!specs.isEmpty || (prior?.confirmation == nil && confirmation != nil))
                let replace = link != previous.explicitIssue ? link
                    : strongerScope || (!verified && candidate.confidence > previous.confidence)
                guard change != .ordinary || replace else { continue }
                occurrences[index] = candidate
                guard previous.jobID != id else { continue }
                // Navigation can precede geometry during a rescan. Do not
                // strand a selection on the last job we are about to retire.
                let retired = !occurrences.contains { $0.jobID == previous.jobID }
                let atSelection = selectedBounds.map { ExplorationPolicy.sameOccurrence($0, previous.anchor.bounds) }
                replacesSelection = selected == previous.jobID && (retired || atSelection == true)
                if retired, link || change != .ordinary {
                    if promoted == previous.jobID { promoted = id }
                    previousNavigationIDs.removeAll { $0 == previous.jobID }
                    manualRequests.remove(previous.jobID)
                    workers.removeValue(forKey: previous.jobID)?.cancel()
                    if change != .ordinary {
                        // A pending wheel stop must not revive the discarded result.
                        jobs[previous.jobID] = nil
                    } else if jobs[previous.jobID]?.outcome == .resolving {
                        jobs[previous.jobID]?.outcome = .queued
                    }
                }
            } else { occurrences.append(candidate) }

            if newJob {
                guard jobs.count < ExplorationPolicy.maximumCandidates else {
                    // A shared job still owns its other markers. Keep this
                    // occurrence's evidence for later tiles without giving
                    // it an actionable marker, a lookup, or a stale result.
                    if replacesSelection {
                        selected = nil
                        selectedBounds = nil
                        if !presentationHeld {
                            presentationHeld = true
                            let message = "Repository unclear · Paste a complete GitHub link"
                            overlay.showExploration([], status: message, near: focus, refreshing: true, gitHub: true)
                            onStateChange?(true, false, message)
                        }
                    }
                    continue
                }
                jobs[id] = ExplorationJob(id: id, literal: token.raw, specs: specs,
                                          contextReason: reason, category: reference.category,
                                          confirmation: confirmation, explicitIssue: link, revision: revision)
                notes?.record(token: token.raw, reason: confirmation?.explanation ?? reason, used: !specs.isEmpty)
            }
            if replacesSelection {
                selected = id
                selectedBounds = anchor.bounds
                refreshSelection()
            }
        }
        if let notes { DeveloperLog.shared.publish(notes) }
        renderMarkers(); pump()
        // A hit can open immediately. The nearest fallback needs the complete
        // tile, otherwise a distant routed key can preempt the pointed-at ID.
        guard !presentationHeld, selected == nil else { return }
        let hit = occurrence(at: focus)
        guard phase == .complete || hit != nil else { return }
        guard let nearest = hit ?? occurrences.min(by: {
            ExplorationPolicy.distance($0.anchor.bounds, to: focus) < ExplorationPolicy.distance($1.anchor.bounds, to: focus)
        }) else { return }
        selectedBounds = nearest.anchor.bounds
        select(nearest.jobID, retry: false, near: focus)
    }

    private func occurrence(at point: CGPoint) -> ExplorationOccurrence? {
        Self.hit(at: point, in: occurrences, blockers: ownWindowFrames())
    }

    private static func hit(at point: CGPoint, in occurrences: [ExplorationOccurrence],
                            blockers frames: @autoclosure () -> [CGRect]) -> ExplorationOccurrence? {
        let verticalPadding: CGFloat = 4
        let nearby = occurrences.filter {
            // Most labels are on other lines. Skip the horizontal work there.
            let box = $0.anchor.bounds
            let y = box.origin.y - verticalPadding
            let height = box.size.height + 2 * verticalPadding
            if box.size.height >= 0, point.y < y || point.y > y + height { return false }
            return box.insetBy(dx: -5, dy: -verticalPadding).contains(point)
        }
        guard let first = nearby.first else { return nil }
        let blockers = frames()
        let pointer = CGRect(origin: point, size: CGSize(width: 1, height: 1))
        guard !blockers.contains(where: { $0.intersects(pointer) }) else { return nil }
        if nearby.count == 1 { return first.covered(by: blockers) ? nil : first }

        var nearest: ExplorationOccurrence?
        var direct = false
        var distance = CGFloat.infinity
        for item in nearby {
            let contains = item.anchor.bounds.contains(point)
            if item.covered(by: blockers) {
                // A covered direct hit vetoes selection even if it comes last.
                if contains { return nil }
                continue
            }
            // Padding can bridge a gap, but never outranks the text itself.
            if direct && !contains { continue }
            let candidate = ExplorationPolicy.distance(item.anchor.bounds, to: point)
            if contains != direct || candidate < distance {
                nearest = item
                direct = contains
                distance = candidate
            }
        }
        return nearest
    }

    static func displayIsAwake(_ screen: NSScreen) -> Bool {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
        let id = CGDirectDisplayID(number.uint32Value)
        return CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0
    }

    private static func currentDisplays() -> [ExplorationDisplay] {
        let available = NSScreen.screens.compactMap { screen -> ExplorationDisplay? in
            guard displayIsAwake(screen),
                  let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return ExplorationDisplay(id: number.uint32Value, frame: screen.frame,
                content: ExplorationPolicy.contentFrame(screen: screen.frame, visible: screen.visibleFrame,
                    menuHeight: max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)),
                quartzBounds: CGDisplayBounds(number.uint32Value))
        }
        return ExplorationPolicy.orderedDisplays(available, around: .zero).sorted { $0.id < $1.id }
    }

    private func sourceIsOnDisplay(_ snapshot: LookupSourceSnapshot?) -> Bool {
        guard let bounds = snapshot?.windowBounds else { return false }
        return displays.contains { $0.quartzBounds.intersects(bounds) }
    }

    private func ownWindowFrames() -> [CGRect] {
        NSApp.windows.compactMap { !$0.ignoresMouseEvents && $0.isVisible ? $0.frame : nil }
    }

    private func overOwnWindow(_ rect: CGRect) -> Bool {
        NSApp.windows.contains { !$0.ignoresMouseEvents && $0.isVisible && $0.frame.intersects(rect) }
    }

    private func hideMarkers() {
        for surface in markerSurfaces.values where surface.panel.isVisible { surface.panel.orderOut(nil) }
    }

    // Jobs and occurrences invalidate this snapshot on mutation. The
    // remaining inputs are small and include the live window geometry.
    private struct MarkerInputs: Equatable {
        let displays: [ExplorationDisplay]
        let blockers: [CGRect]
        let automatic: Bool
        let selected: String?
        let target: CGPoint
    }
    private var markerInputs: MarkerInputs?

    private func renderMarkers() {
        guard isActive, refreshAfter == nil, !occurrences.isEmpty else { hideMarkers(); return }
        let target = selectedBounds.map { CGPoint(x: $0.midX, y: $0.midY) } ?? focus
        let inputs = MarkerInputs(displays: displays, blockers: ownWindowFrames(), automatic: automaticEnabled,
                                  selected: overlay.isVisible ? selected : nil, target: target)
        if markerInputs == inputs {
            // AppKit can move or hide a panel independently of its markers.
            for display in displays { markerSurfaces[display.id]?.apply(frame: display.frame) }
            return
        }
        markerInputs = inputs
#if DEBUG
        markerBuilds += 1
#endif
        let selectedID = occurrences.lazy.filter { $0.jobID == inputs.selected }.min {
            ExplorationPolicy.distance($0.anchor.bounds, to: target) < ExplorationPolicy.distance($1.anchor.bounds, to: target)
        }?.anchor.id
        for display in displays {
            let markers: [ExplorationMarker] = occurrences.compactMap { occurrence in
                guard let localBounds = ExplorationPolicy.localMarker(occurrence.anchor.bounds, on: display.frame),
                      let job = jobs[occurrence.jobID],
                      !occurrence.covered(by: inputs.blockers),
                      automaticEnabled || occurrence.anchor.id == selectedID else { return nil }
                return (localBounds, job.outcome, occurrence.anchor.id == selectedID)
            }
            if let surface = markerSurfaces[display.id] {
                surface.apply(frame: display.frame, markers: markers)
            } else if !markers.isEmpty {
                let surface = ExplorationMarkerSurface()
                markerSurfaces[display.id] = surface
                surface.apply(frame: display.frame, markers: markers)
            }
        }
    }

#if DEBUG
    /// Keep a first catalog read blocked while a tile contains a direct
    /// link and a project label that needs the catalog. No real tracker I/O.
    private static func checkInitialCatalog() async -> [String] {
        let directory = TrackerDirectory.shared
        let connections = directory.connections, projects = directory.projects
        defer { directory.replace(connections: connections, projects: projects, persist: false) }
        let connection = TrackerConnection.defaults[0]
        var failures: [String] = []
        enum Outcome { case success, cancelled, failed, disabled }
        for outcome in [Outcome.success, .cancelled, .failed, .disabled] {
            directory.replace(connections: [connection], projects: [], persist: false)
            let isolated = TrackerDirectory(connections: [connection], projects: [], persists: false)
            let (gate, resume) = AsyncStream<Void>.makeStream()
            let (reads, count) = AsyncStream<Tracker>.makeStream()
            var attempts: [Tracker] = []
            let observer = Task { for await tracker in reads { attempts.append(tracker) } }
            let catalog = TrackerDiscovery(directory: isolated) { tracker in
                count.yield(tracker)
                for await _ in gate {}
                return outcome == .failed ? nil : Data(#"[{"key":"LATER"}]"#.utf8)
            }
            let session = ExplorationSession(ocr: ScreenOCR(), resolver: TicketResolver(lookupForTesting: { _ in nil }),
                                             planner: TicketEvidencePlanner(), overlay: OverlayController(),
                                             screen: ScreenSession(probe: { true }))
            if session.overlay.debugSharingType != .none { failures.append("a normal inspection card enabled preview sharing") }
            session.isActive = true; session.automaticEnabled = true
            session.screen.set(.locked, active: true)
            let paused = TrackerDiscovery(directory: isolated) { tracker in
                count.yield(tracker)
                return nil
            }
            await session.initialCatalogLoad(directory: isolated, catalog: paused)?.value
            session.screen.set(.locked, active: false)
            let generation = session.geometryGeneration
            let initial = session.initialCatalogLoad(directory: isolated, catalog: catalog)
            let load = Task {
                await initial?.value
                directory.replace(connections: isolated.connections, projects: isolated.projects, persist: false)
            }
            var lines = ["https://github.com/example/project/pull/42",
                         "https://github.com/example/project/actions/runs/43", "LATER 44"]
            if outcome == .success { lines.append("LATER-45") }
            let input = OCRContextInput(lines: lines)
            var seen: [CandidateSpec] = []
            let flight = Task {
                let pending = await session.scheduleReferences(ScreenReferenceClassifier.classify(input),
                    input: input, generation: generation, previous: load, catalog: catalog) { ready, _ in
                    seen += ready.flatMap(\.lookupSpecs)
                }
                await pending?.value
            }
            let early: [CandidateSpec] = [.pullRequest(number: 42, repo: "example/project"),
                                         .workflowRun(id: 43, repo: "example/project")]
            for _ in 0..<100 where seen.isEmpty || attempts.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
            if initial == nil || seen != early { failures.append("explicit links must not wait for initial discovery") }
            if outcome == .cancelled { session.invalidateGeometry() }
            if outcome == .disabled { isolated.replace(connections: [], projects: [], persist: false) }
            resume.finish()
            await flight.value
            count.finish()
            await observer.value
            if attempts != [.ppm] { failures.append("catalog load must issue only one read") }
            let late: [CandidateSpec] = outcome == .success
                ? [.issue(tracker: .ppm, key: "LATER-44"), .issue(tracker: .ppm, key: "LATER-45")] : []
            if seen != early + late { failures.append("initial discovery lost scope or repeated a link") }
            session.end()
        }
        return failures
    }

    /// Hold a synthetic directory read open while known keys and the next
    /// tile are dispatched. No timing assumptions or real tracker calls.
    private static func checkRouteOrdering() async -> [String] {
        let directory = TrackerDirectory.shared
        let connections = directory.connections, projects = directory.projects
        defer { directory.replace(connections: connections, projects: projects, persist: false) }
        var failures: [String] = []
        for cancel in [false, true] {
            let known = ProjectDescriptor(key: "KNOWN", name: "Known", aliases: [], tracker: .ppm)
            let connection = TrackerConnection.defaults[0]
            directory.replace(connections: [connection], projects: [known], persist: false)
            let isolated = TrackerDirectory(connections: [connection], projects: [], persists: false)
            var resume: AsyncStream<Void>.Continuation!
            let gate = AsyncStream<Void> { resume = $0 }
            let catalog = TrackerDiscovery(directory: isolated) { _ in
                for await _ in gate {}
                return nil
            }
            let session = ExplorationSession(ocr: ScreenOCR(), resolver: TicketResolver(lookupForTesting: { _ in nil }),
                                             planner: TicketEvidencePlanner(), overlay: OverlayController(allowsCapture: false),
                                             screen: ScreenSession(probe: { true }))
            session.isActive = true
            session.automaticEnabled = true
            if cancel { session.holdPresentation() }
            guard let frame = (NuncidWindowPlacement.probeScreen ?? NSScreen.main)?.visibleFrame else {
                resume.finish()
                return ["missing display for mixed tile probe"]
            }
            let display = ExplorationDisplay(id: 1, frame: frame, content: frame, quartzBounds: frame)
            let tile = ExplorationTile(display: display, bounds: frame)
            let lines = ["KNOWN-1", "LATER-2", "LATER issue 3", "LATER 4"]
            let fragments = lines.enumerated().map { index, text in
                RecognizedTextFragment(text: text, confidence: 1, normalizedBounds: .zero,
                    screenBounds: CGRect(x: frame.midX, y: frame.midY - CGFloat(index * 36), width: 90, height: 20), spans: [])
            }
            let covered = fragments[1].screenBounds
            // Nearest to LATER-2, but outside every hover target.
            session.focus = CGPoint(x: covered.maxX + 12, y: covered.midY)
            let card = NSPanel(contentRect: covered, styleMask: [.nonactivatingPanel, .borderless],
                               backing: .buffered, defer: false)
            defer { card.orderOut(nil) }
            var reads = Set<String>()
            let mixed = OCRContextInput(lines: lines)
            let next = OCRContextInput(lines: ["KNOWN-5", "LATER issue 6", "LATER 7"])
            var seen: [CandidateSpec] = []
            let generation = session.geometryGeneration
            let pending = await session.scheduleReferences(ScreenReferenceClassifier.classify(mixed),
                input: mixed, generation: generation, previous: nil, catalog: catalog) {
                seen += $0.flatMap(\.lookupSpecs)
                session.publish($0, phase: $1, observation: nil, fragments: fragments, tile: tile, windows: [ScreenContextWindow(id: 1, bounds: frame)],
                                captureBounds: frame, contextReads: &reads)
            }
            let flight = Task {
                let last = await session.scheduleReferences(ScreenReferenceClassifier.classify(next),
                    input: next, generation: generation, previous: pending, catalog: catalog) { ready, _ in
                    seen += ready.flatMap(\.lookupSpecs)
                }
                await last?.value
            }
            let early = ["KNOWN-1", "KNOWN-5"].map { CandidateSpec.issue(tracker: .ppm, key: $0) }
            for _ in 0..<100 where seen.count < 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
            if seen != early || pending == nil { failures.append("known keys must start before catalog completion") }
            if session.selected != nil { failures.append("a partial tile must not guess the nearest ID") }
            // The first result can enlarge our card over a pending ID.
            card.orderFrontRegardless()
            if !session.overOwnWindow(covered) { failures.append("fixture did not cover deferred anchor") }
            if cancel { session.invalidateGeometry() }
            directory.replace(connections: [connection], projects: [known,
                ProjectDescriptor(key: "LATER", name: "Later", aliases: [], tracker: .ppm)], persist: false)
            resume.finish()
            await flight.value
            // LATER issue 6 borders KNOWN-5. The complete catalog makes the
            // scope ambiguous. Never dispatch KNOWN-6 (or LATER-6).
            let late = ["LATER-2", "LATER-3", "LATER-4", "LATER-7"].map { CandidateSpec.issue(tracker: .ppm, key: $0) }
            if seen != early + (cancel ? [] : late) { failures.append("reclassification lost scope, duplicated a key or used stale geometry") }
            let laterID = "owners:" + late[0].cacheKey
            if !cancel && session.selected != laterID { failures.append("nearest selection must include deferred IDs") }
            session.overlay.hide()
            let point = CGPoint(x: covered.midX, y: covered.midY)
            if session.occurrence(at: point) != nil { failures.append("covered ID must not take hover") }
            card.orderOut(nil)
            if cancel {
                if !session.occurrences.isEmpty || session.jobs[laterID] != nil { failures.append("cancelled tile republished") }
            } else if session.occurrence(at: point)?.jobID != laterID || session.jobs[laterID] == nil {
                failures.append("card growth discarded a valid deferred lookup")
            }
            session.end()
        }
        return failures
    }

    private static func checkReadPacing() -> [String] {
        let start = ContinuousClock.now
        for (elapsed, pause) in [(0, 100), (1, 99), (49, 51), (50, 50), (51, 51), (99, 99), (100, 100), (1900, 100)] {
            let finished = start + .milliseconds(elapsed)
            let next = ExplorationReadPacing.nextStart(after: start, finished: finished, constrained: false)
            let limited = ExplorationReadPacing.nextStart(after: start, finished: finished, constrained: true)
            guard next - start >= .milliseconds(100), next - finished == .milliseconds(pause),
                  limited - finished == .milliseconds(100) else {
                return ["conserve serial OCR cadence and rest time across light, slow and constrained reads"]
            }
        }
        return []
    }

    /// One actor turn keeps the started workers from completing during this
    /// check. End cancels them before any lookup can run.
    private func checkDispatchChanges() -> [String] {
        isActive = true; automaticEnabled = true
        defer { end() }
        for index in 1...3 {
            let id = "SAMPLE-\(index)"
            let rect = CGRect(x: index * 20, y: 0, width: 10, height: 10)
            occurrences.append(ExplorationOccurrence(jobID: id, anchor: ScanFeedbackAnchor(literal: id, bounds: rect), confidence: 1))
            jobs[id] = ExplorationJob(id: id, literal: id, specs: [.issue(tracker: .ppm, key: id)],
                                      contextReason: "Fixture", outcome: .matched)
        }
        pump(limit: 1)
        let settled = dispatchPasses
        for _ in 0..<1_200 { pump(limit: 1, onlyIfLimitChanged: true) }
        guard dispatchPasses == settled, workers.isEmpty else { return ["settled page rescanned its lookup queue"] }

        for key in jobs.keys { jobs[key]?.outcome = .queued }
        promoted = "SAMPLE-3"
        pump(limit: 1)
        guard workers.count == 1, workers["SAMPLE-3"] != nil else { return ["missed a new promoted request"] }
        let busy = dispatchPasses
        for _ in 0..<1_200 { pump(limit: 1) }
        guard dispatchPasses == busy else { return ["full queue rescanned without a free slot"] }
        pump(limit: 2, onlyIfLimitChanged: true)
        pump(limit: 1, onlyIfLimitChanged: true)
        guard workers.count == 2, workers["SAMPLE-1"] != nil else { return ["live limit increase or decrease lost work"] }
        pump(limit: 3, onlyIfLimitChanged: true)
        guard workers.count == 3 else { return ["live increase left an idle slot"] }
        suspend()
        automaticEnabled = true
        pump(limit: 3)
        return workers.count == 3 ? [] : ["same-limit resumption stranded work"]
    }

    private func checkVisibleOrder() -> [String] {
        defer { occurrences.removeAll(); focus = .zero }
        func occurrence(_ id: String, _ x: CGFloat) -> ExplorationOccurrence {
            let frame = CGRect(x: x - 5, y: -5, width: 10, height: 10)
            return ExplorationOccurrence(jobID: id, anchor: ScanFeedbackAnchor(literal: id, bounds: frame), confidence: 1)
        }
        focus = .zero
        occurrences = [occurrence("B", 20), occurrence("A", -20), occurrence("B", 100)]
        guard visibleJobIDs() == ["A", "B"] else { return ["break distance ties by ID and deduplicate"] }
        for _ in 0..<100 {
            focus = CGPoint.zero
            guard cachedVisibleIDs != nil, visibleJobIDs() == ["A", "B"] else { return ["stable focus lost its order"] }
        }
        focus = CGPoint(x: 100, y: 0)
        guard visibleJobIDs() == ["B", "A"] else { return ["moving focus must reorder visible IDs"] }
        occurrences.append(occurrence("C", 95))
        guard visibleJobIDs() == ["B", "C", "A"] else { return ["insertions must invalidate the order"] }
        occurrences[2] = occurrence("D", 100)
        guard visibleJobIDs() == ["D", "C", "B", "A"] else { return ["a stronger replacement must reorder IDs"] }
        occurrences.removeAll()
        return visibleJobIDs().isEmpty ? [] : ["clearing geometry retained stale IDs"]
    }

    /// Exercise the real read gate with a synthetic clock. No permissions,
    /// live capture or tracker access, including on the retry path.
    private func checkSlowReads(near point: CGPoint) -> [String] {
        let start = ContinuousClock.now
        let prompt = "Detection on · Point at an ID"
        overlay.setDetectionEnabled(true)
        overlay.showExploration([], status: prompt, near: point)
        defer { end(); overlay.setDetectionEnabled(false); overlay.hide() }
        isActive = true; automaticEnabled = true
        var retries = 0
        func accept(after duration: Duration, retried: Bool = false) -> Bool {
            acceptRead(generation: geometryGeneration, retried: retried, at: start + duration) { retries += 1 }
        }
        readStarted = start
        updateReadProgress(at: start + .milliseconds(999))
        guard overlay.debugVisibleStatus == prompt, accept(after: .milliseconds(999)), retries == 0 else {
            return ["warm reads must complete without progress UI or retry"]
        }
        readStarted = start
        updateReadProgress(at: start + .seconds(1))
        guard overlay.debugVisibleStatus == "Reading text… · Esc to cancel" else { return ["missing slow read status"] }
        overlay.setInput("42", projectPreview: "FIX")
        guard overlay.debugVisibleStatus == prompt else { return ["progress covered direct entry"] }
        overlay.setInput(nil)
        guard !accept(after: .seconds(40)), retries == 1, overlay.debugVisibleStatus == prompt else {
            return ["a stale read must be discarded and retried once"]
        }
        readStarted = start
        guard !accept(after: .seconds(2), retried: true), retries == 1,
              overlay.debugVisibleStatus?.hasPrefix("Read timed out") == true else { return ["unbounded slow read retry"] }
        let old = geometryGeneration
        invalidateGeometry()
        readStarted = start
        updateReadProgress(at: start + .seconds(1))
        guard !acceptRead(generation: old, retried: false, at: start + .seconds(40), retry: { retries += 1 }),
              readStarted == start, overlay.debugVisibleStatus?.hasPrefix("Reading") == true else {
            return ["a previous scan must not clear its successor"]
        }
        suspend()
        guard !accept(after: .seconds(40)), retries == 1, overlay.debugVisibleStatus == prompt else {
            return ["a paused read must not retry"]
        }
        automaticEnabled = true
        readStarted = start
        overlay.hide()
        updateReadProgress(at: start + .seconds(1))
        end()
        guard !overlay.isVisible, !accept(after: .seconds(40)), retries == 1 else {
            return ["cancelled reads must not reopen a card or retry"]
        }
        return []
    }

    /// Drive the production dispatch loop with one reference and several
    /// configured owners. Hold each read until every available slot is busy.
    private static func checkOwnerDispatch(overlay: OverlayController) async -> [String] {
        actor Probe {
            private var waiting: [CandidateSpec: CheckedContinuation<Void, Never>] = [:]
            private(set) var started: [CandidateSpec] = []
            private(set) var finished: [CandidateSpec] = []
            private(set) var cancelled = 0
            private(set) var peak = 0
            private var stopped = false
            private var missing = false

            func blockAgain(missing: Bool) {
                stopped = false
                self.missing = missing
            }

            func lookup(_ spec: CandidateSpec) async -> TicketLine? {
                started.append(spec)
                guard waiting[spec] == nil, case let .issue(owner, key) = spec else { return nil }
                if !stopped {
                    await withCheckedContinuation { waiting[spec] = $0; peak = max(peak, waiting.count) }
                }
                if Task.isCancelled { cancelled += 1 }
                if missing { return nil }
                finished.append(spec)
                return TicketLine(key: key, state: "open", title: "Test", source: owner.rawValue)
            }

            func full(_ count: Int) async -> Bool {
                let deadline = ContinuousClock.now + .seconds(2)
                while waiting.count < count && ContinuousClock.now < deadline { await Task.yield() }
                return waiting.count == count
            }

            func release(_ spec: CandidateSpec) { waiting.removeValue(forKey: spec)?.resume() }

            func stop() {
                stopped = true
                waiting.values.forEach { $0.resume() }
                waiting.removeAll()
            }
        }

        let limit = ExplorationPreferences.load().parallelLookups
        let owners = (0..<5).map { Tracker(rawValue: "test" + String($0))! }
        let specs = owners.map { CandidateSpec.issue(tracker: $0, key: "SHARED-2") }
        let count = min(limit, specs.count)
        enum Mode { case finish, pauseScan, pausePinnedRevisit }
        for mode in [Mode.finish, .pauseScan, .pausePinnedRevisit] {
            let probe = Probe()
            let screen = ScreenSession(probe: { true })
            let resolver = TicketResolver(lookupForTesting: { await probe.lookup($0) })
            let session = ExplorationSession(ocr: ScreenOCR(), resolver: resolver, planner: TicketEvidencePlanner(),
                                             overlay: overlay, screen: screen)
            session.isActive = true
            session.automaticEnabled = mode != .pausePinnedRevisit
            session.jobs["shared"] = ExplorationJob(id: "shared", literal: "SHARED-2", specs: specs, contextReason: "Fixture")
            if mode == .pausePinnedRevisit {
                session.previousNavigationIDs = ["shared"]
                session.manualRequests.insert("shared")
            } else {
                session.cachedVisibleIDs = ["shared"]
            }
            session.pump()
            guard let worker = session.workers["shared"], await probe.full(count) else {
                session.suspend()
                await probe.stop()
                return ["a live multi-owner job did not fill its available slots"]
            }
            if mode != .finish {
                screen.set(.locked, active: true)
                session.pauseForDesktop()
                await probe.stop()
                await worker.value
                guard await probe.cancelled == count, await probe.started.count == count,
                      session.jobs["shared"]?.outcome == .queued, session.jobs["shared"]?.lines.isEmpty == true
                else { return ["a locked owner group started another read or published late"] }
                if mode == .pausePinnedRevisit {
                    guard session.navigationIDs() == ["shared"], session.manualRequests.isEmpty,
                          session.workers.isEmpty else { return ["paused pin lost its results or retained a worker"] }
                    print("Desktop pause cancelled a pinned screen revisit with no markers and retained navigation")
                }
            } else {
                // Finish the last owner of the first batch before the first.
                let first = specs[count - 1]
                await probe.release(first)
                let deadline = ContinuousClock.now + .seconds(2)
                while await probe.finished.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
                await probe.stop()
                await worker.value
                guard await probe.peak == count, await probe.started.count == specs.count,
                      await probe.finished.first == first, session.jobs["shared"]?.matches == specs,
                      session.jobs["shared"]?.lines.map(\.source) == owners.map(\.rawValue),
                      session.jobs["shared"]?.expiresAt != nil
                else { return ["owner concurrency, destination set, order or expiry changed"] }

                defer { session.end(); overlay.hide() }
                let frame = (NuncidWindowPlacement.probeScreen ?? NSScreen.main)?.visibleFrame ?? .zero
                let point = CGPoint(x: frame.midX, y: frame.midY)
                session.previousNavigationIDs = ["shared"]
                session.select("shared", retry: false, near: point)
                func move(_ direction: Int, to index: Int?, retry: Bool = false) async -> Bool {
                    let before = session.presentationGeneration
                    guard session.navigate(direction, includeMisses: retry) else { return false }
                    let deadline = ContinuousClock.now + .seconds(2)
                    while before == session.presentationGeneration && ContinuousClock.now < deadline { await Task.yield() }
                    session.refreshSelection()
                    guard before != session.presentationGeneration else { return false }
                    return overlay.selectedLine?.source == index.map { owners[$0].rawValue }
                }
                // The resolver keeps unannotated lines. Check the exact
                // explanation shown for the selected ticket in Browse.
                let displayed = owners.map {
                    TicketLine(key: "SHARED-2", state: "open", title: "Test", source: $0.rawValue, metadata: "Matched: Fixture")
                }
                guard let original = session.jobs["shared"]?.lines, overlay.selectedLine == displayed.first,
                      await move(1, to: 1), await move(-1, to: 0), await move(-1, to: 4), await move(1, to: 0)
                else { return ["navigation skipped a verified owner or lost selection on refresh"] }

                // A link to owner zero is not an extra wheel stop.
                session.jobs["link"] = ExplorationJob(id: "link", literal: "SHARED-2", specs: [specs[0]],
                    contextReason: "Fixture", category: .issue, explicitIssue: true, outcome: .matched, lines: [original[0]])
                session.cachedVisibleIDs = nil
                session.previousNavigationIDs = ["link", "shared"]
                guard await move(1, to: 1) else { return ["a duplicate link blocked the next owner"] }
                session.jobs["shared"]?.lines = Array(original.dropFirst())
                session.refreshSelection()
                guard overlay.selectedLine == displayed[1] else { return ["changing owner order moved selection"] }
                session.jobs["shared"]?.lines = Array(original.dropFirst(2))
                session.refreshSelection()
                guard overlay.selectedLine == nil, await move(1, to: 2), await probe.started.count == specs.count,
                      session.workers.isEmpty else { return ["a missing owner silently redirected or caused a read"] }
                // Modifier scrolling invalidates geometry. When the same marker
                // returns under a resting pointer, the second owner must stick.
                session.jobs["shared"]?.lines = original
                session.previousNavigationIDs = ["shared"]
                guard await move(-1, to: 1) else { return ["failed to restore the second owner"] }
                overlay.hide()
                let anchor = ScanFeedbackAnchor(literal: "SHARED-2", bounds: CGRect(origin: point, size: CGSize(width: 80, height: 20)))
                let item = ExplorationOccurrence(jobID: "shared", anchor: anchor, confidence: 1)
                session.occurrences = [item]
                session.lastHoverPoint = point
                session.invalidateGeometry()
                session.occurrences = [item]
                let now = Date()
                session.updateHover(at: point, now: now, delay: 0.1)
                session.updateHover(at: point, now: now.addingTimeInterval(0.2), delay: 0.1)
                guard session.selectedBounds == anchor.bounds, overlay.selectedLine == displayed[1],
                      await probe.started.count == specs.count else { return ["stationary rescan lost the chosen tracker"] }

                // Revisit B past expiry, missing all owners, then retry. In
                // each case navigate again while the read is still pending.
                guard await move(-1, to: 0), await resolver.clearCache().value else { return ["cannot prepare expiry check"] }
                session.jobs["shared"]?.expiresAt = .distantPast
                for retry in [false, true] {
                    await probe.blockAgain(missing: !retry)
                    let started = await move(1, to: nil, retry: retry)
                    let waiting = await probe.full(count)
                    let repeated = await move(1, to: nil)
                    let pending = session.workers["shared"]
                    await probe.stop()
                    guard started, waiting, repeated, let worker = pending else {
                        return ["could not revisit the pending shared result"]
                    }
                    await worker.value
                    guard session.selectedLineID == original[1].id,
                          session.jobs["shared"]?.outcome == (retry ? .matched : .missed),
                          overlay.selectedLine == (retry ? displayed[1] : nil) else {
                        return ["expiry or retry silently selected a different tracker"]
                    }
                }
                print("Shared results navigated both ways and retained the chosen tracker across refresh")
            }
        }
        return []
    }

    private static func checkRepositoryConflict(overlay: OverlayController) async -> [String] {
        let fixture = ExplorationLookupFixture()
        let resolver = TicketResolver(lookupForTesting: { spec in await fixture.lookup(spec) })
        let session = ExplorationSession(ocr: ScreenOCR(), resolver: resolver, planner: TicketEvidencePlanner(),
                                         overlay: overlay, screen: ScreenSession(probe: { true }))
        var approved: [CandidateSpec] = []
        overlay.onConfirmGitHub = { approved.append($0) }
        session.isActive = true
        session.presentationHeld = true
        defer { session.end(); overlay.hide(); overlay.onConfirmGitHub = nil }
        let frame = NuncidWindowPlacement.probeScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 600)
        let display = ExplorationDisplay(id: 1, frame: frame, content: frame, quartzBounds: frame)
        let tile = ExplorationTile(display: display, bounds: frame)
        let bounds = CGRect(x: frame.midX, y: frame.midY, width: 40, height: 18)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let directory = TrackerDirectory.shared
        let connections = directory.connections, projects = directory.projects
        directory.replace(connections: TrackerConnection.defaults, projects: ProjectDescriptor.presentationHints, persist: false)
        defer { directory.replace(connections: connections, projects: projects, persist: false) }
        var reads = Set<String>()
        func publish(_ label: String = "Deployment PR #722", repo: String? = nil, confidence: Double = 1) {
            var rows = [OCRContextFragment(text: label, lineIndex: 0, order: 0, confidence: confidence, contextGroup: 1),
                        OCRContextFragment(text: "PAI-1056", lineIndex: 1, order: 1, contextGroup: 1)]
            if let repo {
                let path = label.hasPrefix("gh run") ? "actions/runs" : "pull"
                rows.append(OCRContextFragment(text: "https://github.com/\(repo)/\(path)/722",
                                               lineIndex: 6, order: 2, contextGroup: 1))
            }
            publishRows(rows)
        }
        func publishRows(_ rows: [OCRContextFragment]) {
            // Only the label belongs at this anchor. A URL may have its own number elsewhere.
            let refs = ScreenReferenceClassifier.classify(.init(fragments: rows)).filter {
                $0.token.fragmentIndex == 0 && !$0.hasExplicitURL
            }
            let label = rows[0].text
            let literal = label.contains("#722") ? "#722" : "722"
            let span = RecognizedTextSpan(literal: literal, utf16Range: (label as NSString).range(of: literal),
                                          normalizedBounds: .zero, screenBounds: bounds)
            let fragments = [RecognizedTextFragment(text: label, confidence: Float(rows[0].confidence ?? 1),
                                                    normalizedBounds: .zero, screenBounds: bounds, spans: [span])]
            session.publish(refs, phase: .complete, observation: nil, fragments: fragments, tile: tile,
                            windows: [], captureBounds: frame, contextReads: &reads)
        }
        let project = "inspr-at/paimos", different = "example/app"
        let hint = CandidateSpec.pullRequest(number: 722, repo: project)
        let linked = CandidateSpec.pullRequest(number: 722, repo: different)
        func compare(_ label: String, reverse: Bool, verified: Bool, score: Double, agrees: Bool) -> Bool {
            session.jobs.removeAll()
            session.occurrences.removeAll()
            session.selected = nil
            let repo = agrees ? project : different
            let run = label.hasPrefix("gh run")
            let expected: CandidateSpec = run ? .workflowRun(id: 722, repo: repo) : .pullRequest(number: 722, repo: repo)
            publish(label, repo: reverse ? repo : nil, confidence: 0.9)
            guard let prior = session.occurrences.first?.jobID else { return false }
            if verified { session.jobs[prior]?.outcome = .matched }
            session.selected = prior
            session.selectedBounds = bounds
            session.promoted = prior
            publish(label, repo: reverse ? nil : repo, confidence: score)
            guard let id = session.selected, let job = session.jobs[id], session.occurrences.first?.jobID == id else { return false }
            return (id == prior) == (agrees || reverse) && job.specs.isEmpty && job.confirmation?.spec == expected && job.confirmation?.inferredRepository == true
        }
        for label in ["Deployment PR #722", "gh pr view 722", "gh pr merge 722 --squash", "gh pr checks 722",
                      "gh pr diff 722", "gh run view 722"] {
            for reverse in [false, true] {
                for verified in [false, true] {
                    for score in [0.8, 0.9, 1.0] {
                        for agrees in [false, true] where !compare(label, reverse: reverse, verified: verified, score: score, agrees: agrees) {
                            return ["repository overlap: \(label), reverse \(reverse), verified \(verified), score \(score), agrees \(agrees)"]
                        }
                    }
                }
            }
        }
        // A missing piece of a URL is not a second repository. A readable
        // destination, or a request to check it, must survive the next crop.
        func row(_ value: String, _ line: Int = 0, start: Bool = false, end: Bool = false, score: Double = 1) -> OCRContextFragment {
            OCRContextFragment(text: value, lineIndex: line, order: line, confidence: score, contextGroup: 1,
                               startClipped: start, endClipped: end)
        }
        func clear() {
            session.jobs.removeAll()
            session.occurrences.removeAll()
            session.selected = nil
            session.promoted = nil
        }
        func current() -> ExplorationJob? { session.occurrences.first.flatMap { session.jobs[$0.jobID] } }
        let label = row("PR #722")
        let command = row("gh pr view 722")
        let url = row("https://github.com/example/app/pull/722", 6)
        let long = row(String(repeating: " ", count: 2049) + "notes", 8)
        let partials = [[row("PR #722 https://github.com/example/ap", end: true)],
                        [label, row("hub.com/example/app", 1, start: true)],
                        [row("gh pr view 722", end: true)], [command, url, long], [label, long]]
        for (index, partial) in partials.enumerated() {
            let complete = [partial[0].text.hasPrefix("gh") ? command : label, url]
            clear()
            publishRows(partial)
            guard current()?.specs.isEmpty == true, current()?.confirmation == nil else { return ["partial scope \(index) launched a read"] }
            publishRows(complete)
            guard current()?.specs.isEmpty == true, current()?.confirmation?.spec == linked else { return ["partial scope \(index) blocked a complete suggestion"] }
            for verified in [false, true] {
                clear()
                publishRows(complete)
                if verified, let id = current()?.id { session.jobs[id]?.outcome = .matched }
                publishRows(partial)
                guard current()?.specs.isEmpty == true, current()?.confirmation?.spec == linked else { return ["partial scope \(index) displaced a repository"] }
            }
            clear()
            publish()
            publishRows(partial)
            guard current()?.specs.isEmpty == true, current()?.confirmation == nil else { return ["partial scope \(index) retained a hint"] }
            publishRows(complete)
            publishRows(partial)
            guard current()?.confirmation?.spec == linked, current()?.specs.isEmpty == true else {
                return ["partial scope \(index) lost a repository choice"]
            }
        }

        // A public link belongs to its own anchor. It must not lend its
        // host to an overlapping command that names another server.
        let commands = ["gh pr view 722 --web", "gh pr checks 722 --web", "gh pr diff 722 --web",
                        "gh pr merge 722 --squash", "gh run view 722 --web"]
        let flags = [("--repo ", "github.example/team/private"), ("--repo=", "example.invalid/example/app"),
                     ("-R ", "internal/team/private")]
        func section(_ text: String, _ index: Int, x: Double, y: Double, score: Double = 1) -> OCRContextFragment {
            OCRContextFragment(text: text, lineIndex: index, order: index, confidence: score,
                               region: OCRNormalizedRegion(x: x, y: y, width: 0.36, height: 0.05), contextGroup: 1)
        }
        func checkHost(_ narrow: [OCRContextFragment], _ wide: [OCRContextFragment], reverse: Bool, verified: Bool) -> Bool {
            clear()
            publishRows(reverse ? wide : narrow)
            guard let prior = current(), prior.specs.isEmpty, (prior.confirmation == nil) == reverse else { return false }
            session.selected = prior.id
            session.selectedBounds = bounds
            if verified, !reverse { session.jobs[prior.id]?.outcome = .matched }
            publishRows(reverse ? narrow : wide)
            publishRows(narrow)
            session.automaticEnabled = true
            session.pump()
            session.automaticEnabled = false
            guard let blocked = current() else { return false }
            return blocked.specs.isEmpty && blocked.confirmation == nil && session.selected == blocked.id
                && session.jobs.count == 1 && session.workers.isEmpty
        }
        func recovers(_ crop: [OCRContextFragment], _ full: [OCRContextFragment], _ expected: CandidateSpec,
                      reverse: Bool, verified: Bool) -> Bool {
            clear()
            publishRows(reverse ? full : crop)
            guard let first = current(), first.specs.isEmpty, first.confirmation?.spec == (reverse ? expected : nil) else { return false }
            if reverse, verified { session.jobs[first.id]?.outcome = .matched }
            publishRows(reverse ? crop : full)
            guard let resolved = current(), resolved.specs.isEmpty, resolved.confirmation?.spec == expected else { return false }
            if verified { session.jobs[resolved.id]?.outcome = .matched }
            publishRows(crop)
            return current()?.id == resolved.id && current()?.specs.isEmpty == true && current()?.confirmation?.spec == expected
        }
        func checkMissing(_ crop: [OCRContextFragment], _ unscoped: [OCRContextFragment],
                          _ full: [OCRContextFragment], _ expected: CandidateSpec, reverse: Bool, verified: Bool) -> Bool {
            clear()
            publishRows(reverse ? unscoped : crop)
            guard let prior = current(), prior.specs.isEmpty, prior.confirmation?.spec == (reverse ? expected : nil) else { return false }
            if reverse, verified { session.jobs[prior.id]?.outcome = .matched }
            publishRows(reverse ? crop : unscoped)
            publishRows(unscoped)
            session.automaticEnabled = true
            session.pump()
            session.automaticEnabled = false
            guard let offered = current(), offered.specs.isEmpty, offered.confirmation?.spec == expected,
                  offered.confirmation?.inferredRepository == true, session.workers.isEmpty else { return false }
            publishRows(full)
            return current()?.specs.isEmpty == true && current()?.confirmation?.spec == expected
        }
        // A clipped flag is stronger evidence than an unrelated partial URL.
        // Even a matching prefix may name another repository or host.
        let pictured = [row("gh pr view 722 --repo github.com/example/app")]
        for value in ["example/ap", "example/oth", "github.com/example/app"] {
            let tail = "--repo " + value
            let crops = [[command, row(tail, 1, end: true)], [row("gh pr view 722 " + tail, end: true)],
                         [row("gh pr view 722\n" + tail, end: true)]]
            for crop in crops {
                for reverse in [false, true] {
                    for verified in [false, true] {
                        guard checkMissing(crop, [command, url], pictured, linked, reverse: reverse, verified: verified) else {
                            return ["clipped repository borrowed a window link or failed to recover"]
                        }
                    }
                }
                clear()
                publish()
                publishRows(crop)
                guard current()?.specs.isEmpty == true, current()?.confirmation == nil else { return ["clipped repository retained a hint"] }
                publishRows([command, url])
                publishRows(crop)
                guard current()?.confirmation?.spec == linked, current()?.specs.isEmpty == true else {
                    return ["clipped repository lost a repository choice"]
                }
            }
        }
        // The command parser need not recognize every flag, wrap, or
        // cropped continuation to keep an inferred destination inert.
        var inferenceChecks = 0
        for verb in ["pr view", "pr checks", "pr diff", "pr merge", "run view"] {
            let prefix = "gh " + verb + " 722"
            let path = verb == "run view" ? "actions/runs" : "pull"
            let link = row("https://github.com/example/app/\(path)/722", 6)
            let first = prefix + " --repo github.com/example/app"
            for value in ["github.example/team/private", "github.com/example/other"] {
                let flag = "--repo " + value
                let alternatives = [
                    [row(prefix + " \\"), row("--json state \\", 1), row(flag, 2)],
                    [row(prefix), row("--watch " + flag, 1)],
                    [row(prefix + " --json"), row("state " + flag, 1)],
                    [row(first), row(flag, 1)],
                    [row(first + "\n" + flag)],
                    [row(first), row(flag, 1, end: true)],
                    [row(prefix), row("PAI-1056", 1)],
                ]
                for (i, alternative) in alternatives.enumerated() {
                    let wide = alternative + [link]
                    let narrow = [row(prefix), link]
                    for reverse in [false, true] {
                        for verified in [false, true] {
                            clear()
                            let pair = reverse ? [wide, narrow] : [narrow, wide]
                            for step in pair.indices {
                                publishRows(pair[step])
                                guard let job = current(), job.specs.isEmpty,
                                      job.confirmation?.inferredRepository != false else {
                                    return ["inferred GitHub read for \(verb), layout \(i), step \(step)"]
                                }
                                if !reverse, step == 0, job.confirmation?.spec == nil { return ["missed repository choice"] }
                                if step == 0, verified { session.jobs[job.id]?.outcome = .matched }
                                session.automaticEnabled = true
                                session.pump()
                                session.automaticEnabled = false
                                guard session.workers.isEmpty else { return ["inferred GitHub worker started"] }
                            }
                            inferenceChecks += 1
                        }
                    }
                }
            }
        }
        guard await fixture.calls == 0 else { return ["inferred GitHub read bypassed confirmation"] }
        print("Inferred GitHub targets started zero automatic reads in \(inferenceChecks) overlapping pairs")
        var optionChecks = 0, repeatedChecks = 0
        var hostChecks = 0, quoteChecks = 0, neighborChecks = 0, missingChecks = 0
        for command in commands {
            let path = command.hasPrefix("gh run") ? "actions/runs" : "pull"
            let link = row("https://github.com/example/app/\(path)/722", 6)
            let expected: CandidateSpec = command.hasPrefix("gh run") ? .workflowRun(id: 722, repo: different) : linked
            // A wrapped option may itself have a value. Include quoted pipes
            // and spaces, a second flag, and a host cut before its first slash.
            let options = ["--json state", "--json=state", "--jq '.state'", "--jq='.state | length'",
                           "-q '.title'", "-q=.title", "--template '{{ .title }}'", "--template='{{ .number }}'",
                           "-t '{{ .state }}'", "-t='{{ .title }}'", "--attempt 2", "--attempt=2",
                           "--repo github.com/example/app", "-R example/app", "--json files -q '.files[] | .name'"]
            let unscoped = [row(command), link]
            let complete = [row(command + " --repo github.com/example/app")]
            // The first complete flag must not hide a second one on a
            // wrapped line, including after a successful narrower read.
            for first in ["--repo github.com/example/app", "-R example/app"] {
                for reverse in [false, true] {
                    for score in [0.8, 0.9, 1.0] {
                        let head = command + " " + first
                        let tail = row("--json state --repo github.example/team/private", 1)
                        let wide = [row(head, score: reverse ? score : 0.9), tail, link]
                        for before in [head, command] {
                            let narrow = [row(before, score: reverse ? 0.9 : score), link]
                            for verified in [false, true] {
                                guard checkHost(narrow, wide, reverse: reverse, verified: verified) else {
                                    return ["first repository flag hid a second host"]
                                }
                                repeatedChecks += 1
                            }
                        }
                    }
                }
            }
            for option in options {
                func layouts(_ value: String, clipped: Bool) -> [[OCRContextFragment]] {
                    let tail = option + " --repo " + value
                    return [[row(command + " " + tail, end: clipped), link],
                            [row(command), row(tail, 1, end: clipped), link],
                            [row(command + "\n" + tail, end: clipped), link]]
                }
                let foreign = layouts("github.example/team/private", clipped: false)
                let incomplete = layouts("git.exam", clipped: true)
                for reverse in [false, true] {
                    for verified in [false, true] {
                        for i in foreign.indices {
                            guard checkHost(unscoped, foreign[i], reverse: reverse, verified: verified),
                                  checkMissing(incomplete[i], unscoped, complete, expected, reverse: reverse, verified: verified) else {
                                return ["repository after \(option) lost protection at layout \(i), reverse \(reverse), verified \(verified)"]
                            }
                            optionChecks += 1
                        }
                    }
                }
            }
            for (prefix, value) in flags {
                let option = prefix.trimmingCharacters(in: .whitespaces)
                let tail = prefix + value
                let flag = " " + tail
                for reverse in [false, true] {
                    for score in [0.8, 0.9, 1.0] {
                        let narrow = [row(command, end: true, score: reverse ? score : 0.9), link]
                        let confidence = reverse ? 0.9 : score
                        let head = row(command, score: confidence)
                        let left = section(command, 0, x: 0.1, y: 0.5, score: confidence)
                        let small = OCRContextFragment(text: tail, lineIndex: 1, order: 1,
                            region: OCRNormalizedRegion(x: 0.47, y: 0.516, width: 0.36, height: 0.022), contextGroup: 1)
                        let layouts = [[row(command + flag, score: confidence), link],
                                       [head, row(tail, 1), link],
                                       [left, section(tail, 1, x: 0.47, y: 0.5), link],
                                       [left, section(tail, 1, x: 0.1, y: 0.43), link],
                                       [left, small, link],
                                       [head, row("--web " + tail, 1), link],
                                       [row(command + "\n" + tail, score: confidence), link],
                                       [section(command + " " + option, 0, x: 0.1, y: 0.5, score: confidence),
                                        section(value, 1, x: 0.47, y: 0.5), link]]
                        for (layout, wide) in layouts.enumerated() {
                            for verified in [false, true] {
                                guard checkHost(narrow, wide, reverse: reverse, verified: verified) else {
                                    return ["other host allowed a public lookup at layout \(layout), reverse \(reverse), verified \(verified)"]
                                }
                                hostChecks += 1
                            }
                        }
                    }
                }
                // Output paths and other commands below a clipped line
                // are not evidence of this command's host.
                let partial = row(command + " " + option, end: true)
                let full = [row(command + " " + prefix + "github.com/example/app")]
                // No flag on the second row. Offer the window link for
                // review until a full read of the command supplies the value.
                for reverse in [false, true] {
                    for score in [0.8, 0.9, 1.0] {
                        let head = row(command + " " + option, score: reverse ? score : 0.9)
                        let dangling = [head, row(value, 1), link]
                        let unscoped = [row(command, score: reverse ? 0.9 : score), link]
                        for verified in [false, true] {
                            guard checkMissing(dangling, unscoped, full, expected, reverse: reverse, verified: verified) else {
                                return ["split repository value skipped confirmation or did not recover"]
                            }
                            missingChecks += 1
                        }
                    }
                }
                let output = [[partial, row("Sources/Nuncid/ExplorationPolicy.swift", 1)],
                              [partial, row("https://example.invalid/team/app", 1)],
                              [row(command + " " + option), row("Sources/App/View.swift", 1)]]
                let others = ["gh pr view 54", "- PR 54", "- `gh pr view 54", "--web PR 54"]
                let neighbors = output + others.map { [row(command), row($0 + flag, 1), link] }
                for (index, crop) in neighbors.enumerated() {
                    let recovered = index < output.count ? full : [row(command), link]
                    for reverse in [false, true] {
                        for verified in [false, true] {
                            guard recovers(crop, recovered, expected, reverse: reverse, verified: verified) else {
                                return ["unrelated row \(index) prevented recovery, reverse \(reverse), verified \(verified)"]
                            }
                            neighborChecks += 1
                        }
                    }
                }
            }
            for quote in ["\"", "'"] {
                for separator in [" --repo ", " --repo="] {
                    let prefix = command + separator + quote + "github.com/example/"
                    for reverse in [false, true] {
                        for score in [0.8, 0.9, 1.0] {
                            let crop = [row(prefix + "ap", end: true, score: reverse ? score : 0.9)]
                            let full = [row(prefix + "app" + quote, score: reverse ? 0.9 : score)]
                            for verified in [false, true] {
                                guard recovers(crop, full, expected, reverse: reverse, verified: verified) else {
                                    return ["quoted crop prevented repository confirmation"]
                                }
                                quoteChecks += 1
                            }
                        }
                    }
                }
            }
        }
        // A match completed before the other host was legible. Retire
        // the visible result and reject its old actions as well.
        clear()
        publishRows([row(commands[0], end: true), url])
        let old = TicketLine(key: "PR #722", state: "open", title: "Synthetic", source: "gh")
        guard let suggestion = current(), suggestion.specs.isEmpty, suggestion.confirmation?.spec == linked else {
            return ["initial command bypassed repository confirmation"]
        }
        // Simulate an existing result in the job slot. The suggestion itself
        // must never start this lookup.
        session.jobs[suggestion.id] = ExplorationJob(id: suggestion.id, literal: "722", specs: [linked],
                                                      contextReason: "Fixture", category: .pullRequest,
                                                      outcome: .matched, lines: [old])
        guard let completed = current(), completed.lines == [old] else { return ["missing prior public result"] }
        session.select(completed.id, retry: false, near: center)
        guard overlay.selectedLine?.key == old.key else { return ["missing public card"] }
        publishRows([row(commands[0] + " " + flags[0].0 + flags[0].1), url])
        guard overlay.selectedLine == nil, !session.acceptsAction(for: completed), session.jobs[completed.id] == nil,
              session.workers.isEmpty, await fixture.calls == 0 else { return ["other host retained a public result"] }
        session.presentationHeld = true
        print("Other hosts blocked \(hostChecks) overlapping command lookups and retired a completed result")
        print("Quoted public flags survived \(quoteChecks) cropped command comparisons")
        print("Output and adjacent commands allowed \(neighborChecks) public repository recoveries")
        print("Wrapped second flags vetoed \(repeatedChecks) conflicting repository lookups")
        print("Valued options preserved other-host blocks and cropped-host choices in \(optionChecks) pairs")
        print("Missing repository flags required confirmation without a read in \(missingChecks) cases")

        // The same lookup may also back an independent occurrence.
        session.jobs.removeAll()
        session.occurrences.removeAll()
        session.selected = nil
        publish()
        guard let original = session.occurrences.first else { return ["missing shared lookup"] }
        let otherBounds = bounds.offsetBy(dx: 0, dy: 60)
        let other = RecognizedTextFragment(text: "722", confidence: 1, normalizedBounds: .zero,
                                           screenBounds: otherBounds, spans: [])
        let token = NearbyToken(raw: "722", kind: .bareNumber(722), sourceOrder: 0,
                                lineIndex: 0, characterOffset: 0, confidence: 1)
        guard let anchor = ScanFeedbackAnchor(token: token, fragments: [other]) else { return ["missing separate anchor"] }
        session.occurrences.append(ExplorationOccurrence(jobID: original.jobID, anchor: anchor, confidence: 1))
        session.selected = original.jobID
        session.selectedBounds = otherBounds
        publish(repo: different)
        guard session.selected == original.jobID, session.occurrences.last?.jobID == original.jobID,
              session.occurrences.first?.jobID != original.jobID else { return ["conflict changed a separate anchor"] }

        // Even a full scan must retire a disputed target and its worker.
        session.jobs.removeAll()
        session.occurrences = [original]
        for index in 0..<ExplorationPolicy.maximumCandidates {
            let id = index == 0 ? original.jobID : "other-\(index)"
            session.jobs[id] = ExplorationJob(id: id, literal: "722", specs: [hint], contextReason: "Fixture")
        }
        let worker = Task<Void, Never> {}
        session.workers[original.jobID] = worker
        session.promoted = original.jobID
        session.selectedBounds = bounds
        publish(repo: different)
        publish()
        guard let choice = session.selected, session.jobs[choice]?.confirmation?.spec == linked,
              session.promoted == choice, session.occurrences.count == 1, worker.isCancelled,
              session.workers.isEmpty, session.jobs[original.jobID] == nil,
              session.jobs.count == ExplorationPolicy.maximumCandidates else { return ["a full scan kept a disputed lookup"] }
        session.jobs[choice] = nil
        session.jobs[original.jobID] = ExplorationJob(id: original.jobID, literal: "722", specs: [hint], contextReason: "Fixture")
        session.occurrences = [original, ExplorationOccurrence(jobID: original.jobID, anchor: anchor, confidence: 1)]
        session.selected = original.jobID
        session.selectedBounds = bounds
        publish(repo: different)
        publish()
        guard session.selected == nil, session.occurrences.count == 2, session.occurrences.last?.jobID == original.jobID,
              let withheld = session.occurrences.first, session.jobs[withheld.jobID] == nil,
              session.jobs.count == ExplorationPolicy.maximumCandidates else { return ["a full scan reactivated a disputed marker"] }
        session.jobs.removeAll()
        session.occurrences.removeAll()
        publish()
        publish(repo: different)
        publish()
        session.automaticEnabled = true
        guard let id = session.occurrences.first?.jobID else { return ["missing conflict action"] }
        session.select(id, retry: false, near: center)
        guard session.workers.isEmpty, let action = overlay.debugHostAction, overlay.debugOnProbeDisplay,
              approved.isEmpty, await fixture.calls == 0 else { return ["repository conflict triggered an automatic lookup"] }
        action()
        action()
        guard approved == [linked] else { return ["conflict action approved the wrong destination or ran twice"] }
        print("Conflicting GitHub repositories required one explicit choice in both reading orders")
        return []
    }

    /// An OCR suggestion may present a target without submitting a request.
    private static func checkGitHubHost(overlay: OverlayController) async -> [String] {
        let fixture = ExplorationLookupFixture()
        let resolver = TicketResolver(lookupForTesting: { spec in await fixture.lookup(spec) })
        let session = ExplorationSession(ocr: ScreenOCR(), resolver: resolver, planner: TicketEvidencePlanner(),
                                         overlay: overlay, screen: ScreenSession(probe: { true }))
        var approved: [CandidateSpec] = []
        overlay.onConfirmGitHub = { approved.append($0) }
        session.isActive = true
        session.automaticEnabled = true
        session.presentationHeld = true
        defer { session.end(); overlay.hide(); overlay.onConfirmGitHub = nil }
        let frame = NuncidWindowPlacement.probeScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 600)
        let display = ExplorationDisplay(id: 1, frame: frame, content: frame, quartzBounds: frame)
        let tile = ExplorationTile(display: display, bounds: frame)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        var stale: (() -> Void)?
        for (index, kind) in ["pr", "run"].enumerated() {
            let text = "gh " + kind + " view 77 --repo example/demo"
            let bounds = CGRect(x: frame.midX, y: frame.midY + CGFloat(index) * 55, width: 120, height: 20)
            var reads = Set<String>()
            func publish(_ value: String) {
                let fragments = [RecognizedTextFragment(text: value, confidence: 1, normalizedBounds: .zero,
                                                        screenBounds: bounds, spans: [])]
                session.publish(ScreenReferenceClassifier.classify(.init(lines: [value])), phase: .complete,
                                observation: nil, fragments: fragments, tile: tile, windows: [],
                                captureBounds: frame, contextReads: &reads)
            }
            let narrow = "gh " + kind + " view 77"
            publish(narrow)
            guard let id = session.occurrences.first(where: { $0.anchor.bounds == bounds })?.jobID,
                  session.jobs[id]?.confirmation == nil else { return ["missing unscoped screen reference"] }
            session.select(id, retry: true, near: center)
            publish(text)
            publish(narrow)
            guard let selected = session.selected, selected != id, session.jobs[selected]?.confirmation != nil,
                  session.jobs[selected]?.specs.isEmpty == true else { return ["wider reread lost host confirmation"] }
            session.refreshSelection()
            stale?()
            guard let action = overlay.debugHostAction, approved.isEmpty, session.workers.isEmpty,
                  overlay.hasGitHubEntry, overlay.debugOnProbeDisplay else { return ["screen host choice was lost or bypassed"] }
            stale = action
        }
        stale?()
        stale?()
        guard approved == [.workflowRun(id: 77, repo: "example/demo")], await fixture.calls == 0 else {
            return ["host choice crossed PR and run targets or sent an automatic read"]
        }
        print("Screen GitHub references waited for one exact host choice with zero automatic reads")
        return []
    }

    /// A link to the first owner must not inherit another owner's hit.
    /// Exercise classification, overlapping tiles, real dispatch and retry.
    private static func checkLinkIsolation(overlay: OverlayController) async -> [String] {
        actor Probe {
            private(set) var calls: [CandidateSpec] = []
            func lookup(_ spec: CandidateSpec) -> TicketLine? {
                calls.append(spec)
                guard case let .issue(owner, key) = spec, owner == .pma else { return nil }
                return TicketLine(key: key, state: "open", title: "Test", source: owner.rawValue)
            }
        }
        let directory = TrackerDirectory.shared
        let connections = directory.connections, projects = directory.projects
        defer { directory.replace(connections: connections, projects: projects, persist: false) }
        let owners: [Tracker] = [.ppm, .pma]
        directory.replace(connections: owners.map {
            TrackerConnection(tracker: $0, endpoints: ["https://\($0.rawValue).invalid"])
        }, projects: owners.map {
            ProjectDescriptor(key: "SHARED", name: "Shared", aliases: [], tracker: $0)
        }, persist: false)
        let key = "SHARED-2", link = "https://ppm.invalid/p/SHARED/SHARED-2"
        let specs = owners.map { CandidateSpec.issue(tracker: $0, key: key) }
        let frame = NuncidWindowPlacement.probeScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 600)
        let display = ExplorationDisplay(id: 1, frame: frame, content: frame, quartzBounds: frame)
        let tile = ExplorationTile(display: display, bounds: frame)
        let upper = CGRect(x: frame.midX, y: frame.midY, width: 90, height: 20)
        let lower = upper.offsetBy(dx: 0, dy: -45)
        let point = CGPoint(x: lower.midX, y: lower.midY)
        for linkFirst in [false, true] {
            let fixture = Probe()
            let resolver = TicketResolver(lookupForTesting: { spec in await fixture.lookup(spec) })
            let session = ExplorationSession(ocr: ScreenOCR(), resolver: resolver, planner: TicketEvidencePlanner(),
                                             overlay: overlay, screen: ScreenSession(probe: { true }))
            var status = ""
            session.onStateChange = { _, _, message in status = message }
            session.isActive = true; session.automaticEnabled = true; session.presentationHeld = true
            defer { session.end(); overlay.hide() }
            func publish(_ text: String, _ bounds: CGRect) {
                let fragments = [RecognizedTextFragment(text: text, confidence: 1, normalizedBounds: .zero,
                                                         screenBounds: bounds, spans: [])]
                var reads = Set<String>()
                session.publish(ScreenReferenceClassifier.classify(.init(lines: [text])), phase: .complete,
                                observation: nil, fragments: fragments, tile: tile, windows: [],
                                captureBounds: frame, contextReads: &reads)
            }
            func drain() async {
                for _ in 0..<6 {
                    guard let worker = session.workers.values.first else { break }
                    await worker.value
                }
            }
            if linkFirst { publish(link, upper); publish(key, lower) }
            else { publish(key, lower); publish(link, upper) }
            await drain()
            let single = "issue:ppm:SHARED-2"
            guard let multi = session.occurrences.first(where: { $0.anchor.bounds == lower })?.jobID,
                  session.occurrences.first(where: { $0.anchor.bounds == upper })?.jobID == single,
                  let anchor = session.occurrences.first?.anchor,
                  multi != ExplorationPolicy.jobID(specs: specs.reversed(), category: .issue, anchor: anchor),
                  session.jobs.count == 2, session.jobs[single]?.specs == [specs[0]],
                  session.jobs[single]?.outcome == .missed, session.jobs[single]?.lines.isEmpty == true,
                  session.jobs[multi]?.specs == specs, session.jobs[multi]?.matches == [specs[1]],
                  let expiry = session.jobs[multi]?.expiresAt, await fixture.calls.count == 2
            else { return ["a link and a shared key inherited one another's destinations or results"] }
            session.selectedBounds = lower
            session.select(multi, retry: false, near: point)
            guard overlay.selectedLine?.source == "pma" else { return ["shared key lost its second owner"] }
            // Only the occurrence at the link's position may change selection.
            let repeatBounds = lower.offsetBy(dx: 0, dy: -45)
            publish(key, repeatBounds)
            // Navigation can precede this scan. Without bounds, keep the
            // selected job as long as a plain occurrence is still visible.
            session.selectedBounds = linkFirst ? nil : lower
            publish(link, repeatBounds)
            publish(key, upper)
            guard session.selected == multi, session.occurrences.filter({ $0.jobID == single }).count == 2,
                  session.jobs.count == 2 else { return ["overlapping tiles displaced an explicit URL or moved selection"] }
            // The selected occurrence becomes a URL while another plain
            // one still exists. Now the known position must follow the URL.
            let exact = lower.offsetBy(dx: 0, dy: -90)
            publish(key, exact)
            session.selectedBounds = exact
            publish(link, exact)
            guard session.selected == single, session.selectedBounds == exact, overlay.selectedLine == nil,
                  session.occurrences.contains(where: { $0.jobID == multi })
            else { return ["the URL at the selected position lost to another occurrence"] }
            session.select(multi, retry: false, near: point)
            guard overlay.selectedLine?.source == "pma" else { return ["the other plain key lost its result"] }
            // Simulate navigation before geometry arrives, and a stale
            // selection rectangle from a previous scan.
            session.selectedBounds = linkFirst ? nil : repeatBounds
            publish(link, lower)
            guard session.selected == single, session.selectedBounds == lower,
                  overlay.selectedLine == nil, status.contains("SHARED-2 on ppm"),
                  session.occurrences.allSatisfy({ $0.jobID == single })
            else { return ["a verified fallback overrode the selected explicit link"] }
            session.select(single, retry: true, near: point)
            await drain()
            let calls = await fixture.calls
            guard calls.count == 3, calls.last == specs[0], session.jobs[single]?.outcome == .missed,
                  session.jobs[multi]?.expiresAt == expiry, session.jobs[multi]?.matches == [specs[1]],
                  overlay.selectedLine == nil else { return ["link retry changed a shared job or tried a second owner"] }

            // Start with just one verified owner. A link and plain key used
            // to share a worker here, although only the link can survive a move.
            session.end()
            session.isActive = true; session.automaticEnabled = true; session.presentationHeld = true
            let catalog = directory.projects
            defer { directory.replace(connections: directory.connections, projects: catalog, persist: false) }
            directory.replace(connections: directory.connections, projects: [catalog[0]], persist: false)
            let direct = "issue:ppm:SHARED-3", inferred = "owners:" + direct
            var ids: [String] = []
            var targets = Set<String>()
            let queued = await TrackerReadBudget.whileQueued {
                if linkFirst { publish("https://ppm.invalid/p/SHARED/SHARED-3", upper) }
                publish("SHARED-3", lower)
                if !linkFirst { publish("https://ppm.invalid/p/SHARED/SHARED-3", upper) }
                ids = session.navigationIDs()
                session.selected = inferred
                targets = session.navigationTargets(ids, includeMisses: true)
            } change: {
                directory.replace(connections: directory.connections, projects: [catalog[1]], persist: false)
            }
            await drain()
            guard queued, Set(ids) == [inferred, direct], targets == [inferred],
                  session.jobs[inferred] == nil, session.jobs[direct]?.outcome == .missed,
                  session.navigationIDs() == [direct], session.workers.isEmpty,
                  await fixture.calls == calls + [.issue(tracker: .ppm, key: "SHARED-3")] else {
                return ["a moved key blocked its explicit link or left a stale exploration job"]
            }
            publish("SHARED-3", lower)
            await drain()
            guard session.jobs["owners:issue:pma:SHARED-3"]?.lines.first?.source == "pma",
                  await fixture.calls.count == calls.count + 2 else { return ["the next scan retained a retired route"] }
        }
        return []
    }

    private static func checkNamedScreenEntry(_ coordinator: HoverCoordinator, fixture: ExplorationLookupFixture,
                                              defaults: UserDefaults, near point: CGPoint) async -> [String] {
        let session = coordinator.debugExploration, overlay = coordinator.debugOverlay
        let saved = PinnedTicketContext(project: "SAMPLE", number: 36)
        let issue = CandidateSpec.issue(tracker: .ppm, key: "VISIBLE-2")
        let jobID = "named"
        defer { session.jobs[jobID] = nil; overlay.debugSetBrowsing(false) }
        for browse in [false, true] {
            overlay.debugSetBrowsing(browse)
            for outcome in [ExplorationOutcome.queued, .resolving, .missed] {
                let unrouted = outcome == .queued
                for step in ["paste", "digits", "arrow"] {
                    session.jobs[jobID] = ExplorationJob(id: jobID, literal: "VISIBLE-2", specs: unrouted ? [] : [issue],
                        contextReason: unrouted ? "Project routing needed" : "Reference", category: .issue, revision: TrackerDirectory.shared.configuration.revision,
                        outcome: outcome)
                    session.select(jobID, retry: false, near: point)
                    let retry = !browse && outcome == .missed
                    guard overlay.selectedLine == nil, (overlay.debugRetry != nil) == retry else {
                        return ["wrong action before a named screen correction"]
                    }
                    switch step {
                    case "paste": coordinator.debugInput(.paste("45"))
                    case "digits": coordinator.debugInput(.digits("4")); coordinator.debugInput(.digits("5"))
                    default: overlay.debugProjectArrow()
                    }
                    guard !coordinator.debugEntryPending, overlay.debugGuidance == .screenIssue,
                          !overlay.isChoosingTracker, overlay.selectedLine == nil,
                          PinnedTicketContext.load(defaults: defaults) == saved,
                          saved.verifiedTracker(defaults: defaults) == .ppm, await fixture.calls == 0 else {
                        return ["a named \(outcome) used a hidden pin for \(step) in \(browse ? "Browse" : "Single")"]
                    }
                    overlay.debugRetry?() // A hidden action cannot fire through the hint.
                    if outcome == .resolving {
                        session.jobs[jobID]?.outcome = .missed
                        session.refreshSelection()
                        guard overlay.debugGuidance == .screenIssue else { return ["refresh erased the project hint"] }
                    }
                    coordinator.escapeInspection()
                    guard overlay.debugGuidance == nil, (overlay.debugRetry != nil) == (!browse && !unrouted),
                          overlay.debugVisibleStatus?.contains(unrouted ? "No tracker yet" : "No match") == true,
                          session.workers.isEmpty, await fixture.calls == 0 else {
                        return ["a named screen hint lost the latest result or started a retry"]
                    }
                }
            }
            // Bare labels can have competing project evidence, not a missing tracker.
            session.jobs[jobID] = ExplorationJob(id: jobID, literal: "42", specs: [],
                contextReason: "Conflicting or invalid scope", category: .issue)
            session.select(jobID, retry: false, near: point)
            guard overlay.debugVisibleStatus?.contains("Conflicting or invalid scope") == true else {
                return ["bare issue label lost its project context"]
            }
            // The chosen issue can also finish successfully under the hint.
            // Dismissing it must reuse the result, regardless of the control.
            let line = TicketLine(key: "VISIBLE-2", state: "open", title: "Test", source: Tracker.ppm.rawValue)
            func startCheck() {
                session.selectedLineID = nil
                session.jobs[jobID] = ExplorationJob(id: jobID, literal: line.key, specs: [issue],
                    contextReason: "Reference", category: .issue, revision: TrackerDirectory.shared.configuration.revision,
                    outcome: .resolving)
                session.select(jobID, retry: false, near: point)
                coordinator.debugInput(.paste("45"))
            }
            func dismissHint(_ dismiss: String) {
                switch dismiss {
                case "escape": coordinator.escapeInspection()
                case "backspace": coordinator.debugInput(.backspace)
                default: overlay.dismissGuidance(resumeSelection: true)
                }
            }
            for dismiss in ["escape", "backspace", "button"] {
                startCheck()
                guard let pending = session.jobs[jobID] else { return ["missing queued route"] }
                session.retireChangedRoute(pending)
                guard overlay.debugGuidance == .screenIssue else { return ["a route change erased the hint"] }
                dismissHint(dismiss)
                guard overlay.debugGuidance == nil, overlay.awaitingScreenTracker,
                      overlay.debugVisibleStatus == "Trackers changed · Point at the ticket again.",
                      !overlay.hasExplorationAction, overlay.selectedLine == nil,
                      session.workers.isEmpty, !coordinator.debugEntryPending, await fixture.calls == 0 else {
                    return ["a retired route stayed pending after \(dismiss)"]
                }
                startCheck()
                session.jobs[jobID]?.outcome = .matched
                session.jobs[jobID]?.lines = [line]
                session.jobs[jobID]?.matches = [issue]
                session.refreshSelection()
                guard overlay.debugGuidance == .screenIssue, overlay.selectedLine == nil else {
                    return ["a late match displaced the project hint"]
                }
                dismissHint(dismiss)
                guard overlay.debugGuidance == nil, !overlay.awaitingScreenTracker,
                      overlay.selectedLine?.id == line.id, session.workers.isEmpty,
                      !coordinator.debugEntryPending, await fixture.calls == 0 else {
                    return ["a late match was lost or read twice after \(dismiss)"]
                }
            }
            if browse {
                startCheck()
                session.jobs[jobID]?.outcome = .missed
                session.cachedVisibleIDs = [jobID]
                session.refreshSelection()
                overlay.debugResultArrow()
                session.cachedVisibleIDs = nil
                guard overlay.debugGuidance == nil, overlay.debugVisibleStatus?.hasPrefix("No match") == true,
                      overlay.selectedLine == nil, session.workers.isEmpty, await fixture.calls == 0 else {
                    return ["Browse arrow left a completed miss checking"]
                }
            }
            overlay.showExploration([], status: "Detection on · No visible ticket IDs", near: point)
            coordinator.debugInput(.digits("7"))
            guard overlay.debugInput == "SAMPLE-7", coordinator.debugEntryPending else {
                return ["no-reference screen lost the normal saved project"]
            }
            coordinator.escapeInspection()
            guard !coordinator.debugEntryPending, await fixture.calls == 0 else {
                return ["empty screen control sent a cancelled number"]
            }
        }
        print("Named screen checks and misses rejected hidden pin input in both views without losing retry")
        return []
    }

    private static func checkSingleTicket() async -> [String] {
        let directory = TrackerDirectory.shared
        let connections = directory.connections, projects = directory.projects
        defer { directory.replace(connections: connections, projects: projects, persist: false) }
        let owners: [Tracker] = [.ppm, .pma]
        let catalog = owners.map { ProjectDescriptor(key: "SHARED", name: "Shared", aliases: [], tracker: $0) }
        let hidden = ProjectDescriptor(key: "SAMPLE", name: "Previous", aliases: [], tracker: .ppm)
        let visible = ProjectDescriptor(key: "VISIBLE", name: "On screen", aliases: [], tracker: .ppm)
        directory.replace(connections: owners.map {
            TrackerConnection(tracker: $0, endpoints: ["https://\($0.rawValue).invalid"])
        }, projects: catalog + [hidden, visible], persist: false)
        let suite = "NuncidSelfTests.Single.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["single ticket test settings unavailable"] }
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = ExplorationLookupFixture()
        let resolver = TicketResolver(lookupForTesting: { spec in
            guard await fixture.lookup(spec) != nil, case let .issue(tracker, key) = spec else { return nil }
            return TicketLine(key: key, state: "open", title: "Test", source: tracker.rawValue)
        })
        let coordinator = HoverCoordinator(testResolver: resolver, defaults: defaults, screen: ScreenSession(probe: { true }))
        let overlay = coordinator.debugOverlay, session = coordinator.debugExploration
        overlay.debugSetBrowsing(false)
        defer { session.end(); overlay.hide() }
        session.isActive = true
        session.automaticEnabled = true
        let frame = (NuncidWindowPlacement.probeScreen ?? NSScreen.main)?.visibleFrame ?? .zero
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let original = owners.map {
            TicketLine(key: "SHARED-2", state: "open", title: "Test", source: $0.rawValue,
                       metadata: "Bug")
        }
        let routes = owners.map { CandidateSpec.issue(tracker: $0, key: "SHARED-2") }
        var job = ExplorationJob(id: "shared", literal: "SHARED-2", specs: routes, contextReason: "Reference",
                                 category: .issue, revision: directory.configuration.revision,
                                 outcome: .matched, lines: original, matches: routes)
        session.jobs[job.id] = job
        var selections: [String] = []
        overlay.onSelectionChange = { selections.append($0.id) }

        let saved = PinnedTicketContext(project: hidden.key, number: 36)
        saved.persist(defaults: defaults, verifiedBy: .ppm)
        let named = await checkNamedScreenEntry(coordinator, fixture: fixture, defaults: defaults, near: point)
        if !named.isEmpty { return named }
        guard selections == Array(repeating: TicketLine(key: "VISIBLE-2", state: "open",
                title: "Test", source: Tracker.ppm.rawValue).id, count: 6) else {
            return ["late named matches did not appear exactly once per dismissal"]
        }
        selections.removeAll()
        // A visible owner must first clear any earlier block. Exercise
        // both partial and total loss of that selection in each view.
        enum ScreenState: String, CaseIterable { case picker, partial, checking, miss }
        for browse in [false, true] {
            for state in ScreenState.allCases where !browse || state != .picker {
                for step in ["paste", "digits", "arrow"] {
                    session.jobs[job.id] = job
                    session.selectedLineID = nil
                    overlay.debugSetBrowsing(browse)
                    let label = "\(browse ? "Browse" : "Single") \(state) \(step)"
                    let stale: TrackerChoice?
                    if state == .picker {
                        session.select(job.id, retry: false, near: point)
                        stale = overlay.debugChoice
                        guard stale != nil else { return ["missing screen choice for \(label)"] }
                        if step != "paste" { coordinator.escapeInspection() }
                    } else {
                        stale = nil
                        session.select(job.id, retry: false, near: point, lineID: original[1].id)
                        guard overlay.selectedLine?.id == original[1].id, !overlay.awaitingScreenTracker else {
                            return ["owner never visible before \(label)"]
                        }
                        session.jobs[job.id]?.lines = state == .partial ? [original[0]] : []
                        if state == .checking { session.jobs[job.id]?.outcome = .resolving }
                        if state == .miss { session.jobs[job.id]?.outcome = .missed }
                        session.refreshSelection()
                        guard overlay.selectedLine == nil, !overlay.isChoosingTracker else {
                            return ["missing owner silently replaced for \(label)"]
                        }
                    }
                    selections.removeAll()
                    switch step {
                    case "paste": coordinator.debugInput(.paste("45"))
                    case "digits": coordinator.debugInput(.digits("4")); coordinator.debugInput(.digits("5"))
                    default: overlay.debugProjectArrow()
                    }
                    let expectedHint: EntryGuidance = state == .picker ? .project : .screenIssue
                    guard overlay.debugGuidance == expectedHint, !coordinator.debugEntryPending,
                          overlay.selectedLine == nil, !overlay.isChoosingTracker, await fixture.calls == 0 else {
                        return ["unresolved tracker accepted \(label) before a project was chosen"]
                    }
                    let reopen = overlay.debugReopenChoice
                    reopen?() // A queued click cannot bypass the visible guidance.
                    if let stale { stale.answer(stale.id, .ppm) }
                    session.refreshSelection()
                    coordinator.debugInput(.paste("46"))
                    guard overlay.debugGuidance == expectedHint, !coordinator.debugEntryPending,
                          overlay.selectedLine == nil, !overlay.isChoosingTracker, selections.isEmpty,
                          PinnedTicketContext.load(defaults: defaults) == saved,
                          saved.verifiedTracker(defaults: defaults) == .ppm, await fixture.calls == 0 else {
                        return ["hidden pin used after \(label)"]
                    }
                    coordinator.escapeInspection()
                    if let stale {
                        reopen?()
                        guard let next = overlay.debugChoice, next.key == "SHARED-2", next.highlighted == nil,
                              next.id != stale.id else { return ["guidance lost the tracker choice"] }
                    }
                }
            }
        }
        // A complete key remains actionable and must get its own choice.
        coordinator.debugInput(.paste("SHARED-46"))
        guard overlay.debugChoice?.key == "SHARED-46", !coordinator.debugEntryPending,
              await fixture.calls == 0 else { return ["full key did not replace the ambiguous target safely"] }
        coordinator.escapeInspection()
        coordinator.debugInput(.letters("shared"))
        coordinator.debugInput(.submit)
        overlay.onLeaveInput?()
        guard PinnedTicketContext.load(defaults: defaults) == .init(project: "SHARED", number: nil),
              !overlay.awaitingScreenTracker, overlay.debugInput == "SHARED", await fixture.calls == 0 else {
            return ["standalone project did not replace the screen choice"]
        }
        overlay.debugProjectArrow()
        guard overlay.debugGuidance == .number else { return ["standalone project used a hidden number"] }
        coordinator.escapeInspection()
        coordinator.debugInput(.paste("45"))
        guard overlay.debugChoice?.key == "SHARED-45", await fixture.calls == 0 else {
            return ["lost the new project after leaving the card to paste a number"]
        }
        coordinator.escapeInspection()
        session.jobs[job.id] = job
        overlay.debugSetBrowsing(false)
        session.selectedLineID = nil
        print("Unresolved screen owners kept paste, digits and project arrows off a hidden pin in both views")

        func survivesPin(_ stillOffered: () -> Bool) -> Bool {
            overlay.onTogglePin?()
            guard overlay.isSticky, stillOffered(), coordinator.toggleMenuTargetSelection(), stillOffered() else { return false }
            overlay.onTogglePin?()
            guard !overlay.isSticky, stillOffered() else { return false }
            coordinator.performPinCommand()
            guard overlay.isSticky, stillOffered(), !coordinator.toggleMenuTargetSelection() else { return false }
            return stillOffered()
        }
        session.select(job.id, retry: false, near: point)
        guard let first = overlay.debugChoice, survivesPin({ overlay.debugChoice?.id == first.id }),
              coordinator.toggleMenuTargetSelection() else { return ["pin lost the screen tracker action"] }
        coordinator.escapeInspection()
        guard coordinator.debugDetectionEnabled, let reopen = overlay.debugReopenChoice else {
            return ["cancelling the chooser did not offer it again"]
        }
        coordinator.escapeInspection()
        guard !coordinator.debugDetectionEnabled, overlay.isSticky, overlay.debugReopenChoice != nil else {
            return ["stopping detection with Escape lost the pinned tracker action"]
        }
        session.refreshSelection()
        reopen()
        guard overlay.debugOnProbeDisplay, overlay.selectedLine == nil, selections.isEmpty,
              let choice = overlay.debugChoice, choice.options == owners, choice.highlighted == nil,
              overlay.debugChoiceKey(36), overlay.debugChoice?.id == choice.id,
              overlay.debugChoiceKey(125), overlay.debugChoiceKey(125),
              overlay.debugChoice?.highlighted == 1 else { return ["single ticket selected an owner without asking"] }
        let deadline = ContinuousClock.now + .seconds(2)
        while !choice.selection.isVisible(1), ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard overlay.debugChoiceKey(36), !overlay.isChoosingTracker,
              !overlay.awaitingScreenTracker, overlay.selectedLine?.id == original[1].id,
              overlay.selectedLine?.metadata == "Bug",
              overlay.debugCardLines.count == 1, selections == [original[1].id] else {
            return ["single ticket did not honor keyboard choice"]
        }
        session.refreshSelection()
        overlay.debugSetBrowsing(true)
        guard overlay.debugCardLines.map(\.id) == original.map(\.id), overlay.selectedLine?.id == original[1].id,
              overlay.selectedLine?.metadata == "Bug · Matched: Reference" else {
            return ["Browse did not retain the chosen owner"]
        }
        overlay.debugSetBrowsing(false)
        guard overlay.debugCardLines.count == 1, overlay.selectedLine?.id == original[1].id else {
            return ["return to a single ticket changed the selected owner"]
        }
        session.selectedLineID = nil
        job.lines = [original[0]]
        session.jobs[job.id] = job
        session.select(job.id, retry: false, near: point)
        guard overlay.selectedLine == nil, let pending = overlay.debugChoice,
              pending.options == [.ppm], pending.highlighted == nil else {
            return ["a partial response silently chose one of two owners"]
        }
        overlay.debugSetBrowsing(true)
        guard !overlay.isChoosingTracker, overlay.selectedLine?.id == original[0].id else {
            return ["Browse remained blocked by a screen tracker choice"]
        }
        overlay.debugSetBrowsing(false)
        guard let fresh = overlay.debugChoice, fresh.id != pending.id else {
            return ["return to Single ticket did not ask again"]
        }
        let before = selections
        pending.answer(pending.id, .ppm)
        guard overlay.debugChoice?.id == fresh.id else { return ["a retired screen chooser answered a newer one"] }
        directory.replace(connections: directory.connections, projects: [catalog[1]], persist: false)
        fresh.answer(fresh.id, .ppm)
        guard overlay.selectedLine == nil, selections == before, await fixture.calls == 0 else {
            return ["a stale tracker choice reached the card or launched a lookup"]
        }
        func staysRetired(_ reason: String) async -> Bool {
            for dismiss in ["escape", "backspace", "button"] {
                guard session.selected == nil, !overlay.hasExplorationAction,
                      overlay.debugVisibleStatus == reason else { return false }
                coordinator.debugInput(.digits("4"))
                guard overlay.debugGuidance == .screenIssue else { return false }
                switch dismiss {
                case "escape": coordinator.escapeInspection()
                case "backspace": coordinator.debugInput(.backspace)
                default: overlay.dismissGuidance(resumeSelection: true)
                }
                guard overlay.debugVisibleStatus == reason, overlay.debugGuidance == nil,
                      !overlay.hasExplorationAction, !overlay.isChoosingTracker,
                      !coordinator.debugEntryPending, session.workers.isEmpty, await fixture.calls == 0 else {
                    return false
                }
            }
            return true
        }
        guard await staysRetired("Tracker changed · Point at the ticket again") else {
            return ["a rejected tracker choice returned after guidance"]
        }
        let rejected = ExplorationJob(id: "old", literal: job.literal, specs: [routes[0]], contextReason: "Fixture",
                                      category: .issue, revision: job.revision, outcome: .missed)
        session.jobs[rejected.id] = rejected
        session.select(rejected.id, retry: false, near: point)
        guard let rejectedRetry = overlay.debugRetry else { return ["missing old tracker retry"] }
        rejectedRetry()
        guard await staysRetired("Reference changed · Point again to retry") else {
            return ["a rejected retry returned after guidance"]
        }
        // Use the remaining owner for the independent source-scroll check.
        job = ExplorationJob(id: job.id, literal: job.literal, specs: [routes[1]], contextReason: "Fixture",
                             category: .issue, revision: directory.configuration.revision,
                             outcome: .matched, lines: [original[1]], matches: [routes[1]])
        session.jobs[job.id] = job
        session.select(job.id, retry: false, near: point)
        print("Single ticket required a keyboard choice for shared keys and rejected changed owners without a read")
        var send: ((NSEvent) -> Void)?
        session.automaticEnabled = true
        session.displays = [ExplorationDisplay(id: 1, frame: .infinite, content: frame, quartzBounds: frame)]
        session.observeInput = { handler in send = handler; return { send = nil } }
        session.installInputMonitor()
        let generation = session.geometryGeneration
        guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: 12, wheel2: 0, wheel3: 0), let event = NSEvent(cgEvent: wheel) else {
            return ["single ticket source event missing"]
        }
        send?(event)
        guard session.geometryGeneration == generation + 1, session.selected == job.id else {
            return ["single ticket lost source refresh or selected another result"]
        }
        session.suspend()
        guard coordinator.toggleMenuTargetSelection() else { return ["could not rearm the synthetic scan"] }
        overlay.onTogglePin?()
        guard !overlay.isSticky, !coordinator.toggleMenuTargetSelection() else { return ["could not unpin the test card"] }
        session.isActive = true
        let miss = ExplorationJob(id: "miss", literal: "SHARED-2", specs: [routes[1]], contextReason: "Fixture",
                                  category: .issue, revision: directory.configuration.revision, outcome: .missed)
        session.jobs[miss.id] = miss
        session.select(miss.id, retry: false, near: point)
        guard overlay.debugRetry != nil, overlay.debugVisibleStatus?.contains("scroll") != true else {
            return ["single ticket did not offer explicit retry"]
        }
        session.jobs[miss.id]?.missingTool = .paimos
        session.select(miss.id, retry: false, near: point)
        guard let retry = overlay.debugRetry, overlay.debugVisibleStatus?.hasPrefix("Can’t find paimos · ") == true,
              overlay.debugVisibleStatus?.contains("scroll") == false else {
            return ["missing screen command lost the target or showed a wheel hint"]
        }
        guard survivesPin({ overlay.debugRetry != nil }), coordinator.toggleMenuTargetSelection() else {
            return ["pinning lost the screen retry action"]
        }
        coordinator.escapeInspection()
        guard !coordinator.debugDetectionEnabled, overlay.isSticky, overlay.debugRetry != nil else {
            return ["stopping detection with Escape lost the pinned retry action"]
        }
        retry()
        retry()
        guard let reset = session.workers[miss.id] else { return ["explicit retry did not begin"] }
        await reset.value
        await session.workers[miss.id]?.value
        guard await fixture.calls == 1, session.jobs[miss.id]?.matches == [routes[1]],
              session.jobs[miss.id]?.missingTool == nil, overlay.selectedLine?.id == original[1].id else {
            return ["single ticket retry changed route or ran twice"]
        }
        print("Missing screen command kept the target and cleared after Retry")
        print("Single ticket kept source refresh and retried the same missed target once")
        session.holdPresentation()
        overlay.chooseTracker(for: "SHARED-2", options: owners, verified: false) { _ in }
        guard let manual = overlay.debugChoice else { return ["manual chooser missing before view change"] }
        overlay.debugSetBrowsing(true)
        guard overlay.debugChoice?.id == manual.id else { return ["view change cancelled a manual choice"] }
        print("Single ticket kept actions across pins and Escape, dismissed stale answers and respected manual choices")
        return []
    }

    private static func checkHitPriority() -> [String] {
        // Vision spans from a 2× synthetic Menlo 14 pt sample, separated by
        // 1.5 pt. The shorter key's hover margin covers the final long digit.
        func label(_ key: String, _ box: CGRect) -> ExplorationOccurrence {
            ExplorationOccurrence(jobID: key, anchor: ScanFeedbackAnchor(literal: key, bounds: box), confidence: 1)
        }
        let long = label("NUNCID-314", CGRect(x: 31, y: 47, width: 85.5, height: 12))
        let short = label("UX-8", CGRect(x: 118, y: 47, width: 36, height: 12))
        let edge = CGPoint(x: 115.5, y: 53)
        let gap = CGPoint(x: 117, y: 53)
        for pair in [[long, short], [short, long]] {
            guard hit(at: edge, in: pair, blockers: [])?.jobID == long.jobID,
                  hit(at: gap, in: pair, blockers: [])?.jobID == short.jobID else {
                return ["a hover margin won over text or stopped bridging a gap"]
            }
            let covered = CGRect(x: 31, y: 47, width: 2, height: 12)
            let blocked = CGRect(x: 117, y: 53, width: 0.5, height: 1)
            guard hit(at: edge, in: pair, blockers: [covered]) == nil,
                  hit(at: gap, in: pair, blockers: [blocked]) == nil else {
                return ["hover crossed a covered label or a blocked pointer"]
            }
        }
        let duplicate = label("UX-9", long.anchor.bounds)
        let overlap = label("UX-8", CGRect(x: 114, y: 47, width: 36, height: 12))
        guard hit(at: edge, in: [long, duplicate], blockers: [])?.jobID == long.jobID,
              hit(at: edge, in: [duplicate, long], blockers: [])?.jobID == duplicate.jobID,
              hit(at: edge, in: [long, overlap], blockers: [])?.jobID == overlap.jobID else {
            return ["overlapping labels changed distance or tie order"]
        }
        print("Hover favored visible text over padding and preserved gaps, overlaps and occlusion")
        return []
    }

    /// Real queue/lifetime paths with synthetic jobs and an in-process resolver.
    /// No OCR, subprocess or network work is performed by this probe.
    static func checkInspectionLifetimes() async -> [String] {
        var failures = await checkInitialCatalog()
        failures += checkHitPriority()
        failures += await checkRouteOrdering()
        failures += await checkSingleTicket()
        let overlay = OverlayController(allowsCapture: true)
        overlay.debugSetBrowsing(true)
        failures += await checkOwnerDispatch(overlay: overlay)
        failures += await checkLinkIsolation(overlay: overlay)
        failures += await checkGitHubHost(overlay: overlay)
        failures += await checkRepositoryConflict(overlay: overlay)
        let fixture = ExplorationLookupFixture()
        let resolver = TicketResolver(lookupForTesting: { spec in await fixture.lookup(spec) })
        let session = ExplorationSession(ocr: ScreenOCR(), resolver: resolver, planner: TicketEvidencePlanner(), overlay: overlay,
                                         screen: ScreenSession(probe: { true }))
        // The coordinator stops intent, cancels target selection, then calls
        // end(). The callback drives both the menu and Escape registration.
        var stops = 0
        session.onStateChange = { active, found, activity in
            if !active && !found && activity == "Ready" { stops += 1 }
        }
        session.end()
        if stops != 1 || session.isActive || session.automaticEnabled || session.discovery != nil {
            failures.append("closing before the first scan must disarm the menu and Escape")
        }
        failures += checkReadPacing()
        failures += session.checkVisibleOrder()
        let dispatch = ExplorationSession(ocr: ScreenOCR(), resolver: resolver, planner: TicketEvidencePlanner(), overlay: overlay,
                                         screen: ScreenSession(probe: { true }))
        failures += dispatch.checkDispatchChanges()
        session.isActive = true; session.automaticEnabled = true
        let frame = NuncidWindowPlacement.probeScreen?.frame ?? NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1000, height: 800)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let slow = ExplorationSession(ocr: ScreenOCR(), resolver: resolver, planner: TicketEvidencePlanner(), overlay: overlay,
                                         screen: ScreenSession(probe: { true }))
        failures += slow.checkSlowReads(near: center)
        for kind in [ScreenReferenceCategory.pullRequest, .workflowRun, .issue] {
            for state in [ExplorationOutcome.queued, .resolving, .missed] {
                let job = ExplorationJob(id: "fixture", literal: "42", specs: [], contextReason: "Fixture",
                                         category: kind, outcome: state)
                slow.present(job, near: center)
                if overlay.hasGitHubEntry != (kind != .issue) { failures.append("missing screen reference scope") }
            }
        }
        overlay.hide()
        failures += overlay.checkBackgroundRefresh(near: center)
        let suite = "NuncidSelfTests.CardInput.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return failures + ["missing card input fixture"] }
        defer { defaults.removePersistentDomain(forName: suite) }
        failures += OverlayController(windowDefaults: defaults).checkLocalInput(near: center)
        failures += OverlayController(windowDefaults: defaults).checkGlobalScroll(near: center)
        failures += await OverlayController(windowDefaults: defaults).checkEarlyChoice(near: center)
        failures += await OverlayController(windowDefaults: defaults).checkScrolledChoice(near: center)
        // Both synthetic displays stay inside the chosen probe screen. Offset and
        // negative desktop geometry is covered without windows in ExplorationDisplayChecks.
        let firstFrame = CGRect(x: frame.minX, y: frame.minY, width: frame.width / 2, height: frame.height)
        session.displays = [ExplorationDisplay(id: 1, frame: firstFrame, content: firstFrame, quartzBounds: firstFrame)]
        session.focus = CGPoint(x: frame.minX + 100, y: frame.maxY - 200)
        for index in 1...2 {
            let id = "fixture-\(index)"
            let specs = [Tracker.ppm, .pma].map { CandidateSpec.issue(tracker: $0, key: "NUNCID-\(index)") }
            session.jobs[id] = ExplorationJob(id: id, literal: id, specs: specs, contextReason: "Synthetic fixture")
            session.occurrences.append(ExplorationOccurrence(jobID: id, anchor: ScanFeedbackAnchor(literal: id, bounds: CGRect(x: session.focus.x, y: session.focus.y + CGFloat(index * 30), width: 80, height: 20)), confidence: 1))
        }
        let secondFrame = firstFrame.offsetBy(dx: firstFrame.width, dy: 0)
        session.displays.append(ExplorationDisplay(id: 2, frame: secondFrame, content: secondFrame, quartzBounds: secondFrame))
        let secondBounds = CGRect(x: secondFrame.minX + 100, y: secondFrame.minY + 100, width: 80, height: 20)
        session.occurrences.append(ExplorationOccurrence(jobID: "fixture-1", anchor: ScanFeedbackAnchor(literal: "fixture-1", bounds: secondBounds), confidence: 1))
        session.selected = "fixture-1"
        session.pump(); session.holdPresentation()
        let still = CGPoint(x: secondBounds.midX, y: secondBounds.midY)
        session.heldPointer = still
        session.updateHover(at: still, now: Date(), delay: 0)
        if !session.presentationHeld || session.selected != nil {
            failures.append("a late route under a stationary pointer cannot replace direct entry")
        }
        session.heldPointer = nil
        for _ in 0..<100 where !session.workers.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
        if overlay.isVisible || !session.automaticEnabled || session.jobs.values.contains(where: { $0.outcome != .matched }) {
            failures.append("editing must retain automatic discovery without late presentation")
        }
        if await fixture.calls != 4 || session.markerSurfaces[1]?.view.markers.count != 2
            || session.markerSurfaces[2]?.view.markers.count != 1 || session.navigationIDs().count != 2 {
            failures.append("multiple displays retain separate markers but share duplicate ticket lookups and navigation")
        }
        let panels = Array(session.markerSurfaces.values)
        if overlay.debugSharingType != .readOnly || panels.contains(where: { $0.panel.sharingType != .none }) {
            failures.append("preview sharing must stay on the synthetic card and off its markers")
        }
        if panels.contains(where: { NSApp.window(withWindowNumber: $0.panel.windowNumber)?.ignoresMouseEvents != true }) {
            failures.append("a marker must remain identifiable as transparent during screen discovery")
        }
        let before = panels.map(\.updates)
        let builds = session.markerBuilds
        for _ in 0..<120 { session.renderMarkers() }
        if session.markerBuilds != builds { failures.append("a settled page rebuilt its marker lists") }
        if panels.map(\.updates) != before { failures.append("unchanged marker ticks must leave all surfaces untouched") }
        session.jobs["fixture-2"]?.outcome = .missed
        session.renderMarkers()
        if session.markerBuilds != builds + 1 || session.markerSurfaces[1]?.view.markers.last?.1 != .missed ||
            zip(before, panels).filter({ $1.updates != $0 }).count != 1 {
            failures.append("a lookup change should redraw only its own display")
        }
        session.jobs["fixture-2"]?.outcome = .matched
        session.renderMarkers()
        let blocker = NSPanel(contentRect: secondBounds, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        blocker.orderFrontRegardless()
        session.renderMarkers()
        if session.markerSurfaces[2]?.panel.isVisible != false || session.markerSurfaces[1]?.panel.isVisible != true {
            failures.append("a covering window should hide only the obscured marker")
        }
        // A small overlap hides the entire marker. Neither its exposed
        // text nor the hit padding next to it may take a draft.
        blocker.setFrame(secondBounds.offsetBy(dx: -60, dy: 0), display: false)
        session.renderMarkers()
        let exposed = CGPoint(x: secondBounds.maxX - 12, y: secondBounds.midY)
        let padding = CGPoint(x: secondBounds.maxX + 4, y: secondBounds.midY)
        if blocker.frame.contains(exposed) || session.markerSurfaces[2]?.panel.isVisible != false ||
            session.occurrence(at: exposed) != nil || session.occurrence(at: padding) != nil {
            failures.append("partially covered marker retained a hover target")
        }
        let next = CGRect(x: secondBounds.maxX + 2, y: secondBounds.minY, width: 12, height: secondBounds.height)
        let neighbor = ScanFeedbackAnchor(literal: "fixture-2", bounds: next)
        session.occurrences.append(ExplorationOccurrence(jobID: "fixture-2", anchor: neighbor, confidence: 1))
        if session.occurrence(at: CGPoint(x: secondBounds.maxX - 1, y: exposed.y)) != nil ||
            session.occurrence(at: padding)?.anchor.id != neighbor.id {
            failures.append("neighbor padding claimed covered text or lost its own marker")
        }
        session.occurrences.removeLast()
        session.updateHover(at: exposed, now: Date(), delay: 0)
        blocker.orderOut(nil)
        session.renderMarkers()
        if session.markerSurfaces[2]?.panel.isVisible != true { failures.append("uncovered markers must return") }
        session.updateHover(at: exposed, now: Date(), delay: 0)
        if !session.presentationHeld || session.selected != nil || session.promoted != nil || !session.workers.isEmpty {
            failures.append("a hidden or newly uncovered marker took entry without a fresh hover")
        }
        print("Covered markers ignored exposed text, neighboring padding and stationary uncover")
        let settled = session.markerBuilds
        session.hideMarkers()
        if panels.contains(where: { $0.panel.isVisible }) { failures.append("hidden markers must order out") }
        session.markerSurfaces[1]?.panel.setFrame(firstFrame.insetBy(dx: 4, dy: 4), display: false)
        session.renderMarkers()
        if !panels.allSatisfy({ $0.panel.isVisible }) || session.markerSurfaces[1]?.panel.frame != firstFrame ||
            session.markerBuilds != settled { failures.append("unchanged markers must restore their panels without rebuilding") }
        print("Settled marker lists survived 120 ticks and restored hidden and resized panels")
        let firstBounds = session.occurrences.first!.anchor.bounds
        let firstPoint = CGPoint(x: firstBounds.midX, y: firstBounds.midY)
        let secondPoint = CGPoint(x: secondBounds.midX, y: secondBounds.midY)
        if session.occurrence(at: secondPoint)?.jobID != "fixture-1" {
            failures.append("hover locates the occurrence on the second display")
        }
        let hoverTime = Date()
        session.updateHover(at: firstPoint, now: hoverTime, delay: 0)
        session.updateHover(at: secondPoint, now: hoverTime.addingTimeInterval(0.01), delay: 0.1)
        if session.selectedBounds == secondBounds { failures.append("moving to another occurrence still respects hover dwell") }
        session.updateHover(at: secondPoint, now: hoverTime.addingTimeInterval(0.12), delay: 0.1)
        if session.focus != secondPoint || session.markerSurfaces[2]?.view.markers.first?.2 != true
            || session.markerSurfaces[1]?.view.markers.contains(where: { $0.2 }) != false {
            failures.append("selection highlights only the hovered occurrence and retains its display focus")
        }
        // Simulate expiry without a wall-clock wait. Remove the resolver's
        // cached hit and miss so an unintended read of either is observable.
        if let expiry = session.jobs["fixture-1"]?.expiresAt {
            _ = await resolver.clearCache().value
            session.select("fixture-1", retry: false, near: secondPoint, revisitAt: expiry.addingTimeInterval(-0.1))
            overlay.hide()
            let anchors = session.occurrences
            session.invalidateGeometry()
            session.occurrences = anchors
            session.updateHover(at: secondPoint, now: expiry, delay: 0)
            for _ in 0..<120 { session.updateHover(at: secondPoint, now: expiry, delay: 0) }
            if !session.workers.isEmpty || session.jobs["fixture-1"]?.outcome != .matched {
                failures.append("a fresh visit or stationary rediscovery must not refresh a match")
            }
            overlay.hide()
            session.updateHover(at: firstPoint, now: expiry, delay: 0)
            if session.jobs["fixture-1"]?.outcome != .resolving || session.jobs["fixture-1"]?.lines.isEmpty != true {
                failures.append("returning at expiry must replace old lines with checking status")
            }
            for _ in 0..<100 where !session.workers.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
            if await fixture.calls != 5 || session.jobs["fixture-1"]?.outcome != .matched {
                failures.append("a revisit must recheck only the previously matched route once")
            }
        } else { failures.append("a confirmed ticket must carry its resolver expiry") }
        let both = session.jobs["fixture-2"]?.lines
        for expected in [1, 2] {
            _ = await resolver.clearCache().value
            await fixture.omit(expected == 1 ? .issue(tracker: .pma, key: "NUNCID-2") : nil)
            session.select("fixture-2", retry: false, near: firstPoint, revisitAt: .distantFuture)
            for _ in 0..<100 where !session.workers.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
            if session.jobs["fixture-2"]?.lines.count != expected {
                failures.append("a partial outage must hide missing lines and retry verified routes on a later visit")
            }
        }
        if both?.count != 2 || session.jobs["fixture-2"]?.lines != both {
            failures.append("both original matches must return when the second route recovers")
        }
        overlay.hide()
        session.refreshSelection()
        if overlay.isVisible { failures.append("finishing a scan must not reopen a closed selection") }
        session.holdPresentation()
        _ = await resolver.clearCache().value
        for id in session.jobs.keys { session.jobs[id]?.outcome = .queued }
        session.pump()
        try? await Task.sleep(nanoseconds: 20_000_000)
        session.suspend(clearAnchors: true)
        try? await Task.sleep(nanoseconds: 200_000_000)
        if session.automaticEnabled || !session.workers.isEmpty || overlay.isVisible || session.jobs.values.contains(where: { $0.outcome != .queued }) {
            failures.append("suspension cancels workers and rejects late completions")
        }
        session.select("fixture-1", retry: false, near: session.focus)
        for _ in 0..<100 where !session.workers.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
        if !overlay.isVisible || session.automaticEnabled || session.jobs["fixture-1"]?.outcome != .matched || session.jobs["fixture-2"]?.outcome != .queued {
            failures.append("OFF manual selection resolves only the explicit job")
        }
        failures.append(contentsOf: overlay.checkHeaderDragTargets())
        failures.append(contentsOf: overlay.checkTransparentCorners())
        _ = session.navigate(1, includeMisses: false)
        session.holdPresentation()
        try? await Task.sleep(nanoseconds: 150_000_000)
        if session.selected != nil || !session.presentationHeld { failures.append("typing invalidates deferred navigation") }
        session.end(); overlay.hide()
        if stops != 2 { failures.append("a subsequent active session must report exactly one stop") }
        session.onStateChange = nil
        if session.isActive || !session.jobs.isEmpty || !session.workers.isEmpty || !session.markerSurfaces.isEmpty { failures.append("end releases session ownership and every display marker surface") }

        // A restored pin can receive direct input without an explicit scan.
        // Ticks must never revive the former automatic hover path.
        let priorCalls = await fixture.calls
        session.holdPresentation()
        for _ in 0..<120 { session.tick() }
        let afterCalls = await fixture.calls
        if session.isActive || session.automaticEnabled || session.discovery != nil ||
            !session.jobs.isEmpty || !session.workers.isEmpty || afterCalls != priorCalls {
            failures.append("typing with detection off must not trigger automatic scanning")
        }
        session.end()

        // Replay a live TUI changing only its title on successive validation
        // ticks. Exercise the production invalidation path, not just defaults.
        session.isActive = true; session.automaticEnabled = true
        session.displays = [ExplorationDisplay(id: 1, frame: frame, content: frame, quartzBounds: frame)]
        let sourceBounds = CGRect(x: 10, y: 20, width: 900, height: 700)
        let originalSource = LookupSourceSnapshot(processIdentifier: -1, windowIdentifier: 7, windowBounds: sourceBounds, windowTitle: "TUI idle")
        let previousCaptures = LookupSourceSnapshot.captureCount
        session.source = originalSource
        session.rememberSource(preferences: ExplorationPreferences())
        if session.source != nil || LookupSourceSnapshot.captureCount != previousCaptures {
            failures.append("default discovery must skip source window titles and drop the previous snapshot")
        }
        session.source = originalSource
        session.jobs["stable"] = ExplorationJob(id: "stable", literal: "NUNCID-77", specs: [], contextReason: "Fixture", outcome: .matched)
        session.occurrences = [ExplorationOccurrence(jobID: "stable", anchor: ScanFeedbackAnchor(literal: "NUNCID-77", bounds: sourceBounds), confidence: 1)]
        let geometry = session.geometryGeneration
        for index in 0..<60 {
            session.updateSource(LookupSourceSnapshot(processIdentifier: -1, windowIdentifier: 7, windowBounds: sourceBounds, windowTitle: "TUI working \(index)"), preferences: ExplorationPreferences())
        }
        if session.geometryGeneration != geometry || session.occurrences.count != 1 || session.refreshAfter != nil || session.jobs["stable"]?.outcome != .matched {
            failures.append("default OFF retains markers and results through repeated TUI title changes")
        }
        let enabled = ExplorationPreferences(refreshOnSourceWindowChanges: true)
        session.updateSource(originalSource, preferences: enabled)
        if session.geometryGeneration != geometry { failures.append("unchanged source never triggers a refresh") }
        let changedSource = LookupSourceSnapshot(processIdentifier: -1, windowIdentifier: 7, windowBounds: sourceBounds, windowTitle: "TUI done")
        session.updateSource(changedSource, preferences: enabled)
        if session.geometryGeneration != geometry + 1 || !session.occurrences.isEmpty || session.refreshAfter == nil || session.jobs["stable"]?.outcome != .matched {
            failures.append("opt-in source refresh invalidates geometry while retaining cached results")
        }
        session.updateSource(changedSource, preferences: enabled)
        if session.geometryGeneration != geometry + 1 { failures.append("a handled source change does not repeat") }
        session.occurrences = [ExplorationOccurrence(jobID: "stable", anchor: ScanFeedbackAnchor(literal: "NUNCID-77", bounds: sourceBounds), confidence: 1)]
        session.suspend()
        if !session.hasSourceAnchors || session.source == nil { failures.append("retained anchors still need source validation") }
        session.invalidateGeometry()
        let displayReads = session.tickDisplayReads
        let titleReads = LookupSourceSnapshot.captureCount
        for _ in 0..<1200 { session.tick() }
        if session.hasSourceAnchors || session.source != nil || session.tickDisplayReads != displayReads ||
            LookupSourceSnapshot.captureCount != titleReads || session.navigationIDs() != ["stable"] {
            failures.append("suspended pin without anchors must keep cached navigation without source queries")
        }
        // Exercise the real lifecycle with a private event source. No global
        // registration, permission prompt, key text or posted input.
        var listeners = 0, installs = 0, peak = 0
        var send: ((NSEvent) -> Void)?
        session.observeInput = { _ in nil }
        session.installInputMonitor()
        if session.removeInputMonitor != nil { failures.append("a denied monitor remained installed") }
        session.observeInput = { handler in
            installs += 1
            listeners += 1
            peak = max(peak, listeners)
            send = handler
            return { listeners -= 1; send = nil }
        }
        session.displays = [ExplorationDisplay(id: 1, frame: .infinite, content: frame, quartzBounds: frame)]
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 0)
        else { return failures + ["could not create a private marker event"] }
        var previous: ((NSEvent) -> Void)?
        for _ in 0..<20 {
            session.automaticEnabled = true
            session.installInputMonitor()
            session.installInputMonitor()
            let before = session.geometryGeneration
            previous?(event)
            if session.geometryGeneration != before { failures.append("late input invalidated a resumed scan") }
            send?(event)
            if session.geometryGeneration != before + 1 { failures.append("missed first input after resuming") }
            previous = send
            session.suspend()
            if listeners != 0 { failures.append("quiet pin kept an input monitor") }
        }
        session.automaticEnabled = true
        session.installInputMonitor()
        session.occurrences = [ExplorationOccurrence(jobID: "stable", anchor: ScanFeedbackAnchor(literal: "NUNCID-77", bounds: sourceBounds), confidence: 1)]
        session.suspend()
        if listeners != 1 { failures.append("last marker lost its input monitor") }
        send?(event)
        if listeners != 0 || session.hasSourceAnchors { failures.append("last marker did not release its monitor") }
        // A manual revisit can retire a changed route without an input event.
        session.automaticEnabled = true
        session.installInputMonitor()
        session.source = originalSource
        for id in ["first", "last"] {
            session.jobs[id] = ExplorationJob(id: id, literal: id, specs: [], contextReason: "Fixture", outcome: .queued)
            session.occurrences.append(ExplorationOccurrence(jobID: id, anchor: ScanFeedbackAnchor(literal: id, bounds: sourceBounds), confidence: 1))
        }
        session.suspend()
        session.retireChangedRoute(session.jobs["first"]!)
        if listeners != 1 || session.source == nil { failures.append("another marker still needs its monitor") }
        session.retireChangedRoute(session.jobs["last"]!)
        if listeners != 0 || session.source != nil { failures.append("retired route kept its source or monitor") }
        session.automaticEnabled = true
        session.installInputMonitor()
        session.suspend(clearAnchors: true)
        if listeners != 0 { failures.append("desktop pause kept a monitor") }
        session.automaticEnabled = true
        session.installInputMonitor()
        session.end()
        if listeners != 0 || peak != 1 || installs != 24 { failures.append("input monitor lifetime or duplicate registration") }
        if failures.isEmpty { print("Quiet pinned card released its input monitor and resumed once per activation") }
        return failures
    }

    func debugSnapshot() -> [String: Any] {
        ["active": isActive, "automaticEnabled": automaticEnabled, "presentationHeld": presentationHeld, "geometryGeneration": geometryGeneration,
         "remainingTiles": tiles.count, "workers": workers.count,
         "cardVisible": overlay.isVisible, "opacity": overlay.debugOpacity, "scrollPresentation": overlay.debugScrollPresentation, "selected": selected.flatMap { jobs[$0]?.literal } ?? "",
         "candidates": occurrences.map { occurrence -> [String: Any] in
             let job = jobs[occurrence.jobID]!
             return ["literal": job.literal, "outcome": String(describing: job.outcome),
                     "x": occurrence.anchor.bounds.midX, "y": occurrence.anchor.bounds.midY]
         }]
    }
#endif

    // A pin can retain its cached results long after the last source marker
    // disappears. Only the overlay's own navigation needs input at that point.
    private func releaseSource() {
        source = nil
        guard let remove = removeInputMonitor else { return }
        removeInputMonitor = nil
        inputGeneration += 1
        remove()
    }

    private func installInputMonitor() {
        // Passive event observation; never inspect keystroke text or swallow
        // events belonging to the source app. Global key observation may be
        // unavailable without existing Accessibility permission.
        guard removeInputMonitor == nil else { return }
        inputGeneration += 1
        let generation = inputGeneration
        removeInputMonitor = observeInput { [weak self] event in
            guard let self, generation == inputGeneration, isActive, automaticEnabled || hasSourceAnchors else { return }
            // The popup's monitor owns navigation-before-invalidation when it
            // is visible. Handling the same scroll twice would erase its queue.
            if event.type == .scrollWheel, overlay.isVisible, overlay.browsesResults { return }
            // Carbon owns global Escape; the overlay owns local text entry.
            if event.type == .keyDown, event.keyCode == 53 { return }
            guard displays.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) else { return }
            invalidateGeometry()
        }
    }

    private func installObservers() {
        markerAppearanceObserver = NotificationCenter.default.addObserver(forName: .nuncidMarkerAppearanceDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive else { return }
                // Presentation-only: never invalidate OCR geometry or relaunch a lookup.
                for surface in self.markerSurfaces.values { surface.view.appearancePreferences = MarkerAppearancePreferences.load() }
            }
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.invalidateGeometry() }
            })
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.invalidateGeometry() }
        }
    }
}

#if DEBUG
private struct ExplorationMarkerSample: NSViewRepresentable {
    let literal: String
    let outcome: ExplorationOutcome
    func makeNSView(context: Context) -> NSView {
        let view = ExplorationMarkerView(frame: CGRect(x: 0, y: 0, width: 225, height: 75))
        let label = NSTextField(labelWithString: literal)
        label.font = .monospacedSystemFont(ofSize: 21, weight: .medium)
        label.sizeToFit()
        label.setFrameOrigin(CGPoint(x: (225 - label.frame.width) / 2, y: (75 - label.frame.height) / 2))
        view.addSubview(label)
        view.markers = [(label.frame, outcome, outcome == .matched)]
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct ExplorationReleaseProbe: View {
    static let canvasSize = CGSize(width: 1160, height: 560)
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            Text("Explore at your own pace.").font(.system(size: 40, weight: .bold))
            Text("Three quiet states. No badges. Configure every color and opacity in Detection Frames.").font(.title3).foregroundStyle(.secondary)
            HStack(spacing: 22) {
                sample("NUNCID-63", .queued, "Unchecked / checking", "Gray dashes · 70% outline")
                sample("999999", .missed, "No match", "Dark gray · 50% diagonal")
                sample("NUNCID-65", .matched, "Matched", "Green · 10% fill")
            }
            Divider()
            Text("Point at a marked ticket to see its details. Pin the card to keep it in view.").font(.headline)
            Text("Detection stays ON until you turn it OFF. OFF preserves a pinned window; Close always closes it. Zoom content from 30–300%.").font(.body).foregroundStyle(.secondary)
            Spacer()
            HStack(spacing: 4) {
                VersionText(version: NuncidBrand.version, scheme: NuncidBrand.versionScheme, prefix: "Nuncid ", size: 11)
                Text("· Local OCR · Read-only lookups").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(44)
        .frame(width: Self.canvasSize.width, height: Self.canvasSize.height)
        .background(Color(nsColor: .windowBackgroundColor))
    }
    private func sample(_ literal: String, _ outcome: ExplorationOutcome, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ExplorationMarkerSample(literal: literal, outcome: outcome).frame(width: 225, height: 75)
            Text(title).font(.headline).foregroundStyle(.primary)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
