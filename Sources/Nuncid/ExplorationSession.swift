import AppKit
import CoreGraphics
import SwiftUI

private struct ExplorationJob {
    let id: String
    let literal: String
    let primary: [CandidateSpec]
    let fallback: [CandidateSpec]
    let contextReason: String
    var outcome: ExplorationOutcome = .queued
    var lines: [TicketLine] = []
    var resolvedAt: Date?
}

private struct ExplorationOccurrence {
    let jobID: String
    let anchor: ScanFeedbackAnchor
    let confidence: Double
    var pendingIssue: ClassifiedScreenReference.PendingIssue?
}

#if DEBUG
private actor ExplorationLookupFixture {
    private(set) var calls = 0
    func lookup(_ spec: CandidateSpec) async -> TicketLine {
        calls += 1
        try? await Task.sleep(nanoseconds: 100_000_000)
        return TicketLine(key: spec.cacheKey, state: "open", title: "Synthetic lifetime fixture", source: "ppm")
    }
}
#endif

private final class ExplorationMarkerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class ExplorationMarkerView: NSView {
    var markers: [(CGRect, ExplorationOutcome, Bool)] = [] { didSet { needsDisplay = true } }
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

    init() {
        panel = ExplorationMarkerPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false; panel.sharingType = .none
#if DEBUG
        if CommandLine.arguments.contains("--capture-live") { panel.sharingType = .readOnly }
#endif
        view.appearancePreferences = MarkerAppearancePreferences.load()
        panel.contentView = view
    }
}

/// Owns one explicit exploration session. Geometry and lookup lifetimes are
/// separate: scrolling discards screen coordinates, not useful resolver work.
@MainActor final class ExplorationSession {
    private let ocr: ScreenOCR
    private let resolver: TicketResolver
    private let planner: TicketEvidencePlanner
    private let overlay: OverlayController
    var onStateChange: ((Bool, Bool, String) -> Void)?
    var onPauseRequested: (() -> Void)?
    var onSelectionClaimed: (() -> Void)?
    private(set) var isActive = false
    private(set) var automaticEnabled = false
    private var presentationHeld = false
    private var presentationGeneration = 0
    private var manualRequests = Set<String>()
    private var sessionGeneration = 0
    private var geometryGeneration = 0
    private var jobs: [String: ExplorationJob] = [:]
    private var occurrences: [ExplorationOccurrence] = []
    private var previousNavigationIDs: [String] = []
    private var workers: [String: Task<Void, Never>] = [:]
    private var routeRefresh: Task<Void, Never>?
    private var discovery: Task<Void, Never>?

    private var tiles = ExplorationScanQueue()
    private var focus = CGPoint.zero
    private var displays: [ExplorationDisplay] = []
    private var source: LookupSourceSnapshot?
    private var lastValidation = Date.distantPast
    private var refreshAfter: Date?
    private var selected: String?
    private var selectedBounds: CGRect?
    private var promoted: String?
    private var hover = ExplorationHover()
    private var hoveredAnchor: ScanFeedbackAnchorID?
    private var monitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var markerAppearanceObserver: NSObjectProtocol?
    private var markerSurfaces: [UInt32: ExplorationMarkerSurface] = [:]

    init(ocr: ScreenOCR, resolver: TicketResolver, planner: TicketEvidencePlanner, overlay: OverlayController) {
        self.ocr = ocr; self.resolver = resolver; self.planner = planner; self.overlay = overlay
    }

    func start(at point: CGPoint) {
        Task { await TrackerDiscovery.shared.refresh() }
        let current = Self.currentDisplays()
        guard CGPreflightScreenCaptureAccess(), let first = ExplorationPolicy.orderedDisplays(current, around: point).first else { return }
        let point = current.contains(where: { $0.frame.contains(point) }) ? point : CGPoint(x: first.content.midX, y: first.content.midY)
        focus = point
        if isActive, automaticEnabled, current == displays, refreshAfter == nil {
            tiles.follow(point)
            promoted = occurrence(at: point)?.jobID
            if let promoted { select(promoted, retry: false, near: point) }
            pump()
            return
        }
        if !isActive {
            sessionGeneration += 1
            isActive = true
            installObservers()
        }
        automaticEnabled = true
        refresh(useCurrentPointer: false)
    }

    private func cancelDiscovery() {
        discovery?.cancel(); discovery = nil
        routeRefresh?.cancel(); routeRefresh = nil
    }

    /// Cancel automatic reads, retaining cached/manual navigation. Generation
    /// gates reject late completions; interrupted jobs can be queued again.
    func suspend(clearAnchors: Bool = false) {
        automaticEnabled = false
        sessionGeneration += 1; geometryGeneration += 1
        cancelDiscovery(); tiles = ExplorationScanQueue(); refreshAfter = nil
        workers.values.forEach { $0.cancel() }; workers.removeAll(); manualRequests.removeAll()
        for id in jobs.keys where jobs[id]?.outcome == .resolving { jobs[id]?.outcome = .queued }
        hover = ExplorationHover(); hoveredAnchor = nil
        if clearAnchors { invalidateGeometry() }
        renderMarkers()
    }

    /// Direct entry owns presentation until an explicit source selection.
    func holdPresentation() {
        presentationGeneration += 1
        presentationHeld = true; selected = nil; promoted = nil
        renderMarkers()
    }

    func end() {
        guard isActive || presentationHeld else { return }
        isActive = false; automaticEnabled = false; presentationHeld = false
        manualRequests.removeAll()
        sessionGeneration += 1; geometryGeneration += 1
        cancelDiscovery()
        workers.values.forEach { $0.cancel() }; workers.removeAll()
        jobs.removeAll(); occurrences.removeAll(); previousNavigationIDs.removeAll(); tiles = ExplorationScanQueue()
        refreshAfter = nil; selected = nil; selectedBounds = nil; promoted = nil
        hover = ExplorationHover(); hoveredAnchor = nil
        hideMarkers()
        markerSurfaces.removeAll(); displays.removeAll()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let markerAppearanceObserver { NotificationCenter.default.removeObserver(markerAppearanceObserver) }
        markerAppearanceObserver = nil
        onStateChange?(false, false, "Ready")
    }

    func externalContentMayMove() {
        if displays.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) { invalidateGeometry() }
    }

    func invalidateGeometry() {
        guard isActive else { return }
        geometryGeneration += 1
        cancelDiscovery()
        if !occurrences.isEmpty { previousNavigationIDs = visibleJobIDs() }
        occurrences.removeAll(); tiles = ExplorationScanQueue(); hover = ExplorationHover(); hoveredAnchor = nil
        hideMarkers()
        refreshAfter = automaticEnabled ? Date().addingTimeInterval(ExplorationPolicy.settleDuration) : nil
    }

    func tick() {
        guard isActive else { return }
        let currentDisplays = Self.currentDisplays()
        guard CGPreflightScreenCaptureAccess(), !currentDisplays.isEmpty else {
            if automaticEnabled || !occurrences.isEmpty { suspend(clearAnchors: true); onPauseRequested?() }
            return
        }
        if currentDisplays != displays {
            displays = currentDisplays
            invalidateGeometry()
        }
        let now = Date()
        let preferences = ExplorationPreferences.load()
        if preferences.refreshOnSourceWindowChanges,
           now.timeIntervalSince(lastValidation) >= LookupSourceLifecyclePolicy.validationInterval {
            lastValidation = now
            updateSource(LookupSourceSnapshot.capture(), preferences: preferences)
        }
        guard automaticEnabled else { renderMarkers(); return }
        if let deadline = refreshAfter {
            if now >= deadline { refresh(useCurrentPointer: true) }
            return
        }
        let point = NSEvent.mouseLocation
        updateHover(at: point, now: now, delay: Double(preferences.hoverMilliseconds) / 1_000)
        renderMarkers()
        pump()
    }

    private func updateHover(at point: CGPoint, now: Date, delay: TimeInterval) {
        let candidate = occurrence(at: point)
        if candidate?.anchor.id != hoveredAnchor {
            hoveredAnchor = candidate?.anchor.id
            hover = ExplorationHover()
        }
        if candidate?.jobID != hover.candidate {
            promoted = candidate?.jobID
            pump()
        }
        if let id = hover.update(candidate: candidate?.jobID, now: now, delay: delay) {
            selectedBounds = candidate?.anchor.bounds
            select(id, retry: false, near: point)
        }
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
        let ids = navigationIDs()
        let eligible = Set(ids.filter { jobs[$0]?.outcome.isNavigable(includeMisses: includeMisses) == true })
        guard let next = ExplorationPolicy.next(in: ids, selected: selected, direction: direction, eligible: eligible) else { return true }
        let generation = sessionGeneration
        let presentation = presentationGeneration
        let previous = selected
        overlay.prepareExplorationNavigation(direction)
        DispatchQueue.main.asyncAfter(deadline: .now() + SpatialRailTransitionPolicy.directionLeadTime) { [weak self] in
            guard let self, isActive, generation == sessionGeneration, presentation == presentationGeneration, selected == previous else { return }
            selectedBounds = occurrences.filter { $0.jobID == next }.min {
                ExplorationPolicy.distance($0.anchor.bounds, to: self.focus) < ExplorationPolicy.distance($1.anchor.bounds, to: self.focus)
            }?.anchor.bounds
            select(next, retry: includeMisses, near: focus)
        }
        return true
    }

    private func select(_ id: String, retry: Bool, near point: CGPoint) {
        guard var job = jobs[id] else { return }
        focus = point
        onSelectionClaimed?()
        presentationHeld = false; presentationGeneration += 1
        selected = id; promoted = id
        if !automaticEnabled { manualRequests.insert(id) }
        if let spec = job.primary.first, case .workflowRun = spec,
           job.outcome == .matched, let resolvedAt = job.resolvedAt,
           Date().timeIntervalSince(resolvedAt) >= GitHubRunPreview.cacheLifetime(for: spec, line: job.lines.first) {
            // Refresh stale run summaries on an explicit revisit, not an OCR
            // timer or background log/artifact poll.
            job.outcome = .queued; job.lines = []; jobs[id] = job
        }
        if retry, job.outcome == .missed {
            job.outcome = .queued
            jobs[id] = job
            // Bypass only these negative entries, never the entire cache.
            let specs = job.primary + job.fallback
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

    private func present(_ job: ExplorationJob, near point: CGPoint) {
        let status: String?
        switch job.outcome {
        case .queued, .resolving:
            status = job.primary.isEmpty ? "\(job.literal) · \(job.contextReason). Add context or paste a complete reference." : "Checking \(job.literal)…"
        case .missed: status = "No match for \(job.literal) · Option + scroll to retry"
        case .matched: status = nil
        }
        var lines = job.lines
        if let current = job.lines.first {
            let matches = HoverResultPolicy.visible(from: navigationIDs().flatMap { jobs[$0]?.lines ?? [] } + job.lines, limit: ExplorationPolicy.maximumCandidates)
            if matches.count <= HoverResultPolicy.maximumResults { lines = matches }
            else if let index = matches.firstIndex(where: { $0.id == current.id }) {
                let count = HoverResultPolicy.maximumResults
                lines = (0..<count).map { matches[(index - count / 2 + $0 + matches.count) % matches.count] }
            }
        }
        overlay.showExploration(lines, selecting: job.lines.first?.id, status: status, near: point)
        onStateChange?(true, job.outcome == .matched, status ?? job.lines.first?.title ?? "Exploring")
    }

    private func navigationIDs() -> [String] {
        let visible = visibleJobIDs()
        if !previousNavigationIDs.isEmpty, visible.isEmpty || discovery != nil { return previousNavigationIDs }
        return visible
    }

    private func visibleJobIDs() -> [String] {
        var seen = Set<String>()
        return occurrences.sorted {
            let lhs = ExplorationPolicy.distance($0.anchor.bounds, to: focus)
            let rhs = ExplorationPolicy.distance($1.anchor.bounds, to: focus)
            return lhs == rhs ? $0.jobID < $1.jobID : lhs < rhs
        }.compactMap { seen.insert($0.jobID).inserted ? $0.jobID : nil }
    }

    private func pump() {
        guard isActive else { return }
        let limit = ExplorationPreferences.load().parallelLookups
        let allowed = automaticEnabled ? visibleJobIDs() : manualRequests.sorted()
        var pending = allowed.filter { jobs[$0]?.outcome == .queued && jobs[$0]?.primary.isEmpty == false }
        if let promoted, automaticEnabled || manualRequests.contains(promoted), jobs[promoted]?.outcome == .queued, jobs[promoted]?.primary.isEmpty == false { pending.insert(promoted, at: 0) }
        for id in ExplorationPolicy.dispatch(pending: pending, running: Set(workers.keys), promoted: promoted, limit: limit) {
            guard let job = jobs[id] else { continue }
            jobs[id]?.outcome = .resolving
            let generation = sessionGeneration
            workers[id] = Task { [weak self] in
                guard let self else { return }
                var lines: [TicketLine] = []
                for phase in [job.primary, job.fallback] {
                    for spec in phase {
                        guard !Task.isCancelled else { return }
                        if let line = await resolver.resolve(spec) {
                            lines.append(TicketLine(key: line.key, state: line.state, title: line.title,
                                source: line.source, metadata: [line.metadata, "Matched: \(job.contextReason)"].filter { !$0.isEmpty }.joined(separator: " · "),
                                detail: line.detail, destination: line.destination, identity: line.id))
                        }
                    }
                    if !lines.isEmpty { break }
                }
                guard !Task.isCancelled, isActive, generation == sessionGeneration else { return }
                jobs[id]?.lines = lines
                jobs[id]?.resolvedAt = Date()
                jobs[id]?.outcome = lines.isEmpty ? .missed : .matched
                workers[id] = nil; manualRequests.remove(id)
                if !presentationHeld, let selected, let completed = jobs[selected] { present(completed, near: focus) }
                renderMarkers(); pump()
            }
        }
    }

    /// Scan priority follows the pointer independently of card placement.
    /// Keep the last useful focus when the pointer is over our UI or a menu.
    private func scanPointer() -> CGPoint? {
        let point = NSEvent.mouseLocation
        guard displays.contains(where: { $0.content.contains(point) }),
              !overOwnWindow(CGRect(origin: point, size: CGSize(width: 1, height: 1))) else { return nil }
        return point
    }

    private func refresh(useCurrentPointer: Bool) {
        guard isActive, automaticEnabled else { return }
        displays = Self.currentDisplays()
        guard !displays.isEmpty else {
            suspend(clearAnchors: true); onPauseRequested?(); return
        }
        geometryGeneration += 1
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
        let current = LookupSourceSnapshot.capture()
        if current?.processIdentifier != ProcessInfo.processInfo.processIdentifier, sourceIsOnDisplay(current) { source = current }
        tiles.reset(displays: displays, focus: focus, pointer: useCurrentPointer ? scanPointer() : nil)
        let generation = geometryGeneration
        onStateChange?(true, selected.flatMap { jobs[$0]?.outcome } == .matched, "Exploring outward from pointer…")
        discovery = Task { [weak self] in
            guard let self else { return }
            Task { await TrackerDiscovery.shared.refresh() }
            var contextReads = Set<String>()
            while !tiles.isEmpty {
                guard !Task.isCancelled, isActive, generation == geometryGeneration else { return }
                guard let tile = tiles.next(near: scanPointer()) else { break }
                guard let capture = tile.display.capturePlan(for: tile.bounds) else { continue }
                let content = tile.display.content
                let windows = ScreenContextGeometry.windows(for: capture)
                let recognized = await ocr.recognizeFragments(plan: capture)
                guard !Task.isCancelled, generation == geometryGeneration else { return }
                let fragments = recognized.filter { !self.overOwnWindow($0.screenBounds) && ScreenContextGeometry.owner(of: $0.screenBounds, windows: windows) != nil }
                let captureBounds = capture.appKitRect(forQuartz: capture.rect)
                let input = OCRContextInput(fragments: fragments.enumerated().map { index, fragment in
                    let edgeMargin = max(3, fragment.screenBounds.width / CGFloat(max(1, fragment.text.count)))
                    return OCRContextFragment(text: fragment.text, lineIndex: index, order: index,
                        confidence: Double(fragment.confidence),
                        region: OCRNormalizedRegion(x: fragment.normalizedBounds.minX, y: fragment.normalizedBounds.minY, width: fragment.normalizedBounds.width, height: fragment.normalizedBounds.height),
                        contextGroup: ScreenContextGeometry.owner(of: fragment.screenBounds, windows: windows),
                        startClipped: fragment.screenBounds.minX - captureBounds.minX < edgeMargin,
                        endClipped: captureBounds.maxX - fragment.screenBounds.maxX < edgeMargin)
                })
                let references = await planner.classifyScreen(input)
                guard !Task.isCancelled, generation == geometryGeneration else { return }
                var unknownProjects = Set<String>()
                for reference in references where reference.isVisibleCandidate {
                    let token = reference.token
                    guard let anchor = ScanFeedbackAnchor(token: token, fragments: fragments), !overOwnWindow(anchor.bounds),
                          ScreenContextGeometry.isCompleteIdentifier(anchor.bounds, in: capture.appKitRect(forQuartz: capture.rect)) else { continue }
                    // Semantic identity, not literal equality: PR42 and run42 in
                    // different repositories must never share a resolution job.
                    let primary = reference.lookupSpecs
                    let pending = reference.pendingIssue
                    if let pending { unknownProjects.insert(pending.project) }
                    if primary.isEmpty, reference.category != .unknown, contextReads.count < 8 {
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
                            let wider = ExplorationPolicy.contextRead(around: anchor.bounds, category: reference.category, owner: owner?.bounds, content: content)
                            if wider.width > 20, wider.height > 20, !captureBounds.contains(wider) {
                                tiles.requestContext(ExplorationTile(display: tile.display, bounds: wider))
                            }
                        }
                    }
                    let id = reference.spec?.cacheKey ?? "unresolved:\(reference.category.rawValue):\(anchor.id)"
                    if jobs[id] == nil {
                        guard jobs.count < ExplorationPolicy.maximumCandidates else { continue }
                        jobs[id] = ExplorationJob(id: id, literal: token.raw, primary: primary, fallback: [], contextReason: reference.reason)
                        let literal = token.raw
                        let reason = reference.reason
                        let used = reference.spec != nil
                        Task { @MainActor in DeveloperLog.shared.recordDecision(token: literal, reason: reason, used: used) }
                    }
                    let candidate = ExplorationOccurrence(jobID: id, anchor: anchor, confidence: token.confidence ?? 0,
                                                          pendingIssue: pending)
                    if let index = occurrences.firstIndex(where: { ExplorationPolicy.sameOccurrence($0.anchor.bounds, anchor.bounds) }) {
                        // Overlapping tiles may OCR one glyph differently. Keep
                        // one marker, preferring a verified result then confidence.
                        let previous = occurrences[index]
                        let verified = jobs[previous.jobID]?.outcome == .matched
                        let strongerScope = jobs[previous.jobID]?.primary.isEmpty == true && !primary.isEmpty
                        if strongerScope || (!verified && candidate.confidence > previous.confidence) {
                            occurrences[index] = candidate
                            if selected == previous.jobID { selected = id }
                        }
                    } else { occurrences.append(candidate) }
                }
                renderMarkers(); pump()
                refreshRoutes(unknownProjects, generation: generation)
                if !presentationHeld, selected == nil, let nearest = occurrence(at: focus) ?? occurrences.min(by: { ExplorationPolicy.distance($0.anchor.bounds, to: self.focus) < ExplorationPolicy.distance($1.anchor.bounds, to: self.focus) }) {
                    selectedBounds = nearest.anchor.bounds
                    select(nearest.jobID, retry: false, near: focus)
                }
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            }
            guard !Task.isCancelled, isActive, generation == geometryGeneration else { return }
            discovery = nil
            previousNavigationIDs = visibleJobIDs()
            if !presentationHeld, let selected, let current = jobs[selected] { present(current, near: focus) }
            if occurrences.isEmpty {
                onStateChange?(true, false, "Detection on · No visible ticket IDs")
                if !presentationHeld, selected == nil { overlay.showExploration([], status: "Detection on · No visible ticket IDs", near: focus) }
            }
        }
    }

    // A project list covers all keys, including arrivals during this request.
    // Keep scanning and dispatching known jobs without retaining OCR fragments.
    private func refreshRoutes(_ projects: Set<String>, generation: Int, catalog: TrackerDiscovery = .shared) {
        guard !projects.isEmpty, routeRefresh == nil else { return }
        routeRefresh = Task { [weak self] in
            await catalog.refreshUnknownProjects(projects)
            guard !Task.isCancelled, let self, isActive, geometryGeneration == generation else { return }
            routeRefresh = nil
            if promoteDiscoveredIssues(directory: catalog.directory) {
                renderMarkers(); pump()
                if !presentationHeld, let selected, let job = jobs[selected] { present(job, near: focus) }
            }
        }
    }

    private func promoteDiscoveredIssues(directory: TrackerDirectory) -> Bool {
        var changed = false
        for index in occurrences.indices {
            let occurrence = occurrences[index]
            let previous = occurrence.jobID
            guard let issue = occurrence.pendingIssue, let job = jobs[previous] else { continue }
            let routes = issue.routes(in: directory)
            guard let id = routes.first?.cacheKey else { continue }
            // Replace the placeholder without spending a second candidate slot.
            jobs.removeValue(forKey: previous)
            if jobs[id] == nil {
                jobs[id] = ExplorationJob(id: id, literal: job.literal, primary: routes, fallback: [],
                                          contextReason: "Discovered \(issue.project) project")
            }
            occurrences[index] = ExplorationOccurrence(jobID: id, anchor: occurrence.anchor, confidence: occurrence.confidence)
            if selected == previous { selected = id }
            if promoted == previous { promoted = id }
            if previousNavigationIDs.contains(id) { previousNavigationIDs.removeAll { $0 == previous } }
            else if let position = previousNavigationIDs.firstIndex(of: previous) { previousNavigationIDs[position] = id }
            changed = true
        }
        return changed
    }

    private func occurrence(at point: CGPoint) -> ExplorationOccurrence? {
        guard !overOwnWindow(CGRect(x: point.x, y: point.y, width: 1, height: 1)) else { return nil }
        return occurrences.filter { $0.anchor.bounds.insetBy(dx: -5, dy: -4).contains(point) }.min {
            ExplorationPolicy.distance($0.anchor.bounds, to: point) < ExplorationPolicy.distance($1.anchor.bounds, to: point)
        }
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

    private func overOwnWindow(_ rect: CGRect) -> Bool {
        NSApp.windows.contains { !$0.ignoresMouseEvents && $0.isVisible && $0.frame.intersects(rect) }
    }

    private func hideMarkers() {
        for surface in markerSurfaces.values { surface.panel.orderOut(nil) }
    }

    private func renderMarkers() {
        guard isActive, refreshAfter == nil, !occurrences.isEmpty else { hideMarkers(); return }
        let selectedOccurrence = occurrences.filter { $0.jobID == selected }.min {
            ExplorationPolicy.distance($0.anchor.bounds, to: selectedBounds.map { CGPoint(x: $0.midX, y: $0.midY) } ?? focus) < ExplorationPolicy.distance($1.anchor.bounds, to: selectedBounds.map { CGPoint(x: $0.midX, y: $0.midY) } ?? focus)
        }
        for display in displays {
            let surface = markerSurfaces[display.id] ?? ExplorationMarkerSurface()
            markerSurfaces[display.id] = surface
            surface.panel.setFrame(display.frame, display: false)
            surface.view.markers = occurrences.compactMap { occurrence in
                guard let localBounds = ExplorationPolicy.localMarker(occurrence.anchor.bounds, on: display.frame),
                      let job = jobs[occurrence.jobID], !overOwnWindow(occurrence.anchor.bounds),
                      automaticEnabled || (overlay.isVisible && occurrence.anchor.id == selectedOccurrence?.anchor.id) else { return nil }
                return (localBounds, job.outcome, occurrence.anchor.id == selectedOccurrence?.anchor.id && overlay.isVisible)
            }
            if surface.view.markers.isEmpty { surface.panel.orderOut(nil) }
            else { surface.panel.orderFrontRegardless() }
        }
    }

#if DEBUG
    /// Hold catalog discovery indefinitely until the known ticket has resolved.
    /// No OCR, windows, process launches, saved settings or wall-clock race.
    private static func checkDeferredRoutes() async -> [String] {
        var failures: [String] = []
        for cancel in [false, true] {
            var resume: AsyncStream<Void>.Continuation!
            let gate = AsyncStream<Void> { resume = $0 }
            let directory = TrackerDirectory(connections: [TrackerConnection.defaults[0]], projects: [], persists: false)
            let catalog = TrackerDiscovery(directory: directory) { _ in
                for await _ in gate {}
                return Data(#"[{"key":"LATER","name":"Deferred"}]"#.utf8)
            }
            let fixture = ExplorationLookupFixture()
            let session = ExplorationSession(ocr: ScreenOCR(),
                resolver: TicketResolver(lookupForTesting: { spec in await fixture.lookup(spec) }),
                planner: TicketEvidencePlanner(), overlay: OverlayController(allowsCapture: false))
            session.isActive = true; session.automaticEnabled = true; session.presentationHeld = true
            let known = CandidateSpec.issue(tracker: .ppm, key: "KNOWN-1")
            let later = CandidateSpec.issue(tracker: .ppm, key: "LATER-2")
            for index in 0...2 {
                let key = index == 0 ? known.cacheKey : "waiting-\(index)"
                let literal = index == 0 ? "KNOWN-1" : "LATER-2"
                session.jobs[key] = ExplorationJob(id: key, literal: literal, primary: index == 0 ? [known] : [],
                                                    fallback: [], contextReason: "Fixture")
                let anchor = ScanFeedbackAnchor(literal: literal, bounds: CGRect(x: 0, y: index * 30, width: 80, height: 20))
                session.occurrences.append(ExplorationOccurrence(jobID: key, anchor: anchor, confidence: 1,
                    pendingIssue: index == 0 ? nil : .init(project: "LATER", number: 2)))
            }
            session.selected = "waiting-2"
            session.promoted = "waiting-2"
            session.previousNavigationIDs = ["waiting-1", known.cacheKey, "waiting-2"]
            let generation = session.geometryGeneration
            session.refreshRoutes(["LATER"], generation: generation, catalog: catalog)
            let flight = session.routeRefresh
            session.pump()
            await session.workers[known.cacheKey]?.value
            if await fixture.calls != 1 || session.jobs[known.cacheKey]?.outcome != .matched
                || session.jobs[later.cacheKey] != nil || session.routeRefresh == nil {
                failures.append("a blocked catalog must not delay a known ticket or dispatch an unknown one")
            }
            if cancel { session.invalidateGeometry() }
            resume.finish()
            await flight?.value
            await session.workers[later.cacheKey]?.value
            if cancel {
                if await fixture.calls != 1 || !session.occurrences.isEmpty || session.jobs[later.cacheKey] != nil {
                    failures.append("a late route must not resurrect stale screen geometry")
                }
            } else if await fixture.calls != 2 || session.jobs[later.cacheKey]?.outcome != .matched
                || session.jobs.count != 2 || session.selected != later.cacheKey || session.promoted != later.cacheKey
                || session.occurrences.filter({ $0.jobID == later.cacheKey }).count != 2
                || session.previousNavigationIDs != [later.cacheKey, known.cacheKey] {
                failures.append("confirmed routes must preserve selection, coalesce duplicates and avoid repeat reads")
            }
            session.end()
        }
        return failures
    }

    /// Real queue/lifetime paths with synthetic jobs and an in-process resolver.
    /// No OCR, subprocess or network work is performed by this probe.
    static func checkInspectionLifetimes() async -> [String] {
        var failures = await checkDeferredRoutes()
        let overlay = OverlayController(allowsCapture: true)
        let fixture = ExplorationLookupFixture()
        let resolver = TicketResolver(lookupForTesting: { spec in await fixture.lookup(spec) })
        let session = ExplorationSession(ocr: ScreenOCR(), resolver: resolver, planner: TicketEvidencePlanner(), overlay: overlay)
        session.isActive = true; session.automaticEnabled = true
        let frame = NuncidWindowPlacement.probeScreen?.frame ?? NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1000, height: 800)
        // Both synthetic displays stay inside the chosen probe screen. Offset and
        // negative desktop geometry is covered without windows in ExplorationDisplayChecks.
        let firstFrame = CGRect(x: frame.minX, y: frame.minY, width: frame.width / 2, height: frame.height)
        session.displays = [ExplorationDisplay(id: 1, frame: firstFrame, content: firstFrame, quartzBounds: firstFrame)]
        session.focus = CGPoint(x: frame.minX + 100, y: frame.maxY - 200)
        for index in 1...2 {
            let id = "fixture-\(index)"
            session.jobs[id] = ExplorationJob(id: id, literal: id, primary: [.issue(tracker: .ppm, key: "NUNCID-\(index)")], fallback: [], contextReason: "Synthetic fixture")
            session.occurrences.append(ExplorationOccurrence(jobID: id, anchor: ScanFeedbackAnchor(literal: id, bounds: CGRect(x: session.focus.x, y: session.focus.y + CGFloat(index * 30), width: 80, height: 20)), confidence: 1))
        }
        let secondFrame = firstFrame.offsetBy(dx: firstFrame.width, dy: 0)
        session.displays.append(ExplorationDisplay(id: 2, frame: secondFrame, content: secondFrame, quartzBounds: secondFrame))
        let secondBounds = CGRect(x: secondFrame.minX + 100, y: secondFrame.minY + 100, width: 80, height: 20)
        session.occurrences.append(ExplorationOccurrence(jobID: "fixture-1", anchor: ScanFeedbackAnchor(literal: "fixture-1", bounds: secondBounds), confidence: 1))
        session.selected = "fixture-1"
        session.pump(); session.holdPresentation()
        for _ in 0..<100 where !session.workers.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
        if overlay.isVisible || !session.automaticEnabled || session.jobs.values.contains(where: { $0.outcome != .matched }) {
            failures.append("editing must retain automatic discovery without late presentation")
        }
        if await fixture.calls != 2 || session.markerSurfaces[1]?.view.markers.count != 2
            || session.markerSurfaces[2]?.view.markers.count != 1 || session.navigationIDs().count != 2 {
            failures.append("multiple displays retain separate markers but share duplicate ticket lookups and navigation")
        }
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
        session.holdPresentation(); overlay.hide()
        await resolver.clearCache()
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
        if session.isActive || !session.jobs.isEmpty || !session.workers.isEmpty || !session.markerSurfaces.isEmpty { failures.append("end releases session ownership and every display marker surface") }

        // Replay a live TUI changing only its title on successive validation
        // ticks. Exercise the production invalidation path, not just defaults.
        session.isActive = true; session.automaticEnabled = true
        session.displays = [ExplorationDisplay(id: 1, frame: frame, content: frame, quartzBounds: frame)]
        let sourceBounds = CGRect(x: 10, y: 20, width: 900, height: 700)
        let originalSource = LookupSourceSnapshot(processIdentifier: -1, windowIdentifier: 7, windowBounds: sourceBounds, windowTitle: "TUI idle")
        session.source = originalSource
        session.jobs["stable"] = ExplorationJob(id: "stable", literal: "NUNCID-77", primary: [], fallback: [], contextReason: "Fixture", outcome: .matched)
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
        session.end()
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

    private func installObservers() {
        markerAppearanceObserver = NotificationCenter.default.addObserver(forName: .nuncidMarkerAppearanceDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive else { return }
                // Presentation-only: never invalidate OCR geometry or relaunch a lookup.
                for surface in self.markerSurfaces.values { surface.view.appearancePreferences = MarkerAppearancePreferences.load() }
            }
        }
        // Passive event observation; never inspect keystroke text or swallow
        // events belonging to the source app. Global key observation may be
        // unavailable without existing Accessibility permission.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            guard let self else { return }
            // The popup's monitor owns navigation-before-invalidation when it
            // is visible. Handling the same scroll twice would erase its queue.
            if event.type == .scrollWheel, overlay.isVisible { return }
            // Carbon owns global Escape; the overlay owns local text entry.
            if event.type == .keyDown, event.keyCode == 53 { return }
            guard displays.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) else { return }
            invalidateGeometry()
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.invalidateGeometry() }
            })
        }
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.suspend(clearAnchors: true); self?.onPauseRequested?() }
        })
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
            Text("Scroll through matches and pending IDs. Hold Option to include misses.").font(.headline)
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
