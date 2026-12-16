import AppKit

/// Upgrading never starts a background scan. Enabled shortcuts are preserved;
/// the legacy Off mode migrates to a disabled activation shortcut.
struct ExplorationPreferences: Equatable {
    var hoverMilliseconds = 100
    var parallelLookups = 3
    var refreshOnSourceWindowChanges = false

    static func load(defaults: UserDefaults = .standard) -> Self {
        Self(
            hoverMilliseconds: defaults.object(forKey: "exploration.hoverMilliseconds") == nil ? 100 : min(500, max(0, defaults.integer(forKey: "exploration.hoverMilliseconds"))),
            parallelLookups: defaults.object(forKey: "exploration.parallelLookups") == nil ? 3 : min(5, max(1, defaults.integer(forKey: "exploration.parallelLookups"))),
            refreshOnSourceWindowChanges: defaults.bool(forKey: "exploration.refreshOnSourceWindowChanges")
        )
    }

    static func migrateShortcutIfNeeded(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: "exploration.shortcutsMigrated") else { return }
        let raw = defaults.string(forKey: "activation.mode") ?? defaults.string(forKey: "triggerMode")
        if raw == "off" {
            NuncidPreferences.save(nil, key: "inspectHotKey", defaults: defaults)
        }
        defaults.set(true, forKey: "exploration.shortcutsMigrated")
    }

    func persist(defaults: UserDefaults = .standard, notifying budget: TrackerReadBudget? = nil) {
        defaults.set(min(500, max(0, hoverMilliseconds)), forKey: "exploration.hoverMilliseconds")
        defaults.set(min(5, max(1, parallelLookups)), forKey: "exploration.parallelLookups")
        defaults.set(refreshOnSourceWindowChanges, forKey: "exploration.refreshOnSourceWindowChanges")
        // A delayed notification must never restore an older value.
        if let budget { Task { await budget.preferencesChanged() } }
    }
}

enum ExplorationOutcome: Equatable {
    case queued, resolving, matched, missed

    func isNavigable(includeMisses: Bool) -> Bool { self != .missed || includeMisses }
    var markerState: MarkerVisualState {
        switch self {
        case .queued, .resolving: return .unchecked
        case .matched: return .matched
        case .missed: return .missed
        }
    }
}

enum PopupScrollPresentationPolicy {
    static let settlingDelay: TimeInterval = 0.35
    static func opacity(pointerInside: Bool, recentlyScrolling: Bool, reduceTransparency: Bool) -> CGFloat {
        !pointerInside && recentlyScrolling && !reduceTransparency ? 0.5 : 1
    }
}

struct ExplorationHover {
    private(set) var candidate: String?
    private var since = Date.distantPast
    private var delivered = false

    mutating func update(candidate: String?, now: Date, delay: TimeInterval) -> String? {
        if candidate != self.candidate {
            self.candidate = candidate
            since = now
            delivered = false
        }
        guard let candidate, !delivered, now.timeIntervalSince(since) >= max(0, delay) else { return nil }
        delivered = true
        return candidate
    }
}

/// A stable snapshot of one display's AppKit and Quartz coordinate spaces.
/// Keeping this with each tile prevents a later pointer move from changing
/// which display is captured or where recognized text is anchored.
struct ExplorationDisplay: Equatable {
    let id: UInt32
    let frame: CGRect
    let content: CGRect
    let quartzBounds: CGRect

    func capturePlan(for bounds: CGRect) -> CapturePlan? {
        let bounded = bounds.intersection(content)
        guard bounded.width > 20, bounded.height > 20 else { return nil }
        let quartz = CGRect(x: bounded.minX + (quartzBounds.minX - frame.minX),
                            y: quartzBounds.minY + (frame.maxY - bounded.maxY),
                            width: bounded.width, height: bounded.height)
        // A fractional Vision anchor can put the last edge a few ULPs
        // outside. Clip only rounding error, never a mismatched viewport.
        let margin = CGFloat(0.000_001)
        guard quartzBounds.insetBy(dx: -margin, dy: -margin).contains(quartz) else { return nil }
        return CapturePlan(displayID: id, rect: quartz.intersection(quartzBounds),
                           displayBounds: quartzBounds, screenFrame: frame)
    }
}

/// Routed keys and explicit URLs can start during a directory refresh.
/// Inferred labels need the complete tile: a new project can change scope.
struct ExplorationReferenceBatch {
    let projects: Set<String>
    let immediate: [ClassifiedScreenReference]

    init(_ references: [ClassifiedScreenReference]) {
        projects = Set(references.compactMap { reference in
            guard reference.decision == .unresolved,
                  case let .issueKey(project, _) = reference.token.kind else { return nil }
            return project
        })
        immediate = references.filter { reference in
            guard case .lookup = reference.decision else { return false }
            if case .issueKey = reference.token.kind { return true }
            return reference.hasExplicitURL
        }
    }

    func remaining(after refresh: [ClassifiedScreenReference]) -> [ClassifiedScreenReference] {
        let started = Set(immediate.map(\.token))
        return refresh.filter { !started.contains($0.token) }
    }
}

struct ExplorationTile: Equatable {
    let display: ExplorationDisplay
    let bounds: CGRect
}

/// One serial OCR queue. Pointer movement can reorder pending tiles, never
/// interrupt a recognition pass or displace a targeted context reread.
struct ExplorationScanQueue {
    private var pending: [ExplorationTile] = []
    private var context: [ExplorationTile] = []
    private var lastPointer: CGPoint?

    var count: Int { pending.count + context.count }
    var isEmpty: Bool { pending.isEmpty && context.isEmpty }

    mutating func reset(displays: [ExplorationDisplay], focus: CGPoint, pointer: CGPoint?) {
        let origin = pointer ?? focus
        lastPointer = origin
        pending = ExplorationPolicy.scanTiles(on: displays, around: origin)
        context.removeAll()
    }

    mutating func requestContext(_ tile: ExplorationTile) {
        context.append(tile)
    }

    mutating func follow(_ point: CGPoint) {
        guard point != lastPointer else { return }
        lastPointer = point
        guard pending.count > 1, !pending[0].bounds.contains(point),
              pending.contains(where: { $0.bounds.contains(point) }) else { return }
        pending = ExplorationPolicy.reprioritize(pending, around: point)
    }

    mutating func next(near pointer: CGPoint?) -> ExplorationTile? {
        if let tile = context.popLast() { return tile }
        if let pointer { follow(pointer) }
        return pending.isEmpty ? nil : pending.removeFirst()
    }
}

/// Evidence belongs to one label in one window during this scan. Distinct
/// labels can share a lookup job without sharing their repository history.
struct GitHubMention {
    private let window: Int
    private let category: ScreenReferenceCategory
    private let number: Int
    private enum Evidence {
        case missing, partial(CandidateSpec?), ambiguous
        case project(CandidateSpec), repository(CandidateSpec, needsHost: Bool), review(CandidateSpec)
        // A window link offered for a command whose --repo value is still missing.
        case proposed(CandidateSpec)
    }
    private var evidence: Evidence
    private let explicitFlag: Bool
    private var missingFlagValue: Bool

    init?(_ reference: ClassifiedScreenReference) {
        guard reference.category != .issue, let group = reference.contextGroup,
              !reference.hasExplicitURL else { return nil }
        switch reference.token.kind {
        case let .bareNumber(value), let .hashNumber(value): number = value
        default: return nil
        }
        window = group
        category = reference.category
        explicitFlag = reference.hasRepositoryFlag
        missingFlagValue = reference.withheldScope == .missingFlagValue
        if reference.withheldScope == .conflict { evidence = .ambiguous }
        else if reference.scopeWithheld { evidence = .partial(nil) }
        else if let spec = reference.spec {
            evidence = reference.projectInferred ? .project(spec) : .repository(spec, needsHost: reference.gitHubConfirmation != nil)
        } else { evidence = .missing }
    }

    enum Change: Equatable { case ordinary, keep, confirmHost, review(CandidateSpec), withhold }

    /// The caller has already checked that the boxes overlap. A successful
    /// read proves that a number exists in a repo, not that it belongs here.
    mutating func merge(previous: GitHubMention?) -> Change {
        guard let old = previous, old.window == window, old.number == number else { return .ordinary }
        // Losing the PR label on a later crop cannot undo a pending choice.
        if category == .unknown, old.category != .unknown { return .keep }
        guard old.category == category, category != .unknown else { return .ordinary }
        switch (old.evidence, evidence) {
        case (.ambiguous, _): return .keep
        case (_, .ambiguous): return .withhold
        // A line below --repo could be a wrapped value or command output.
        // A link elsewhere may be offered, but only the command's own
        // complete flag can settle the missing value without a choice.
        case let (.proposed(repo), .repository(next, needsHost)):
            guard next == repo else { evidence = .ambiguous; return .withhold }
            guard explicitFlag else { return .keep }
            return needsHost ? .confirmHost : .ordinary
        case let (.proposed(repo), .project(hint)) where repo != hint:
            evidence = .review(repo)
            return .review(repo)
        case (.proposed, _): return .keep
        case let (.repository(repo, _), .partial) where missingFlagValue && !old.explicitFlag:
            evidence = .proposed(repo)
            return .review(repo)
        case let (.partial(hint), .partial) where missingFlagValue && !old.missingFlagValue:
            evidence = .partial(hint)
            return .withhold
        // Other crops don't contradict a complete destination.
        case (.repository, .partial), (.review, .partial), (.partial, .partial): return .keep
        case let (.project(hint), .partial), let (.partial(nil), .project(hint)):
            missingFlagValue = missingFlagValue || old.missingFlagValue
            evidence = .partial(hint)
            return .withhold
        case let (.partial(prior?), .project(hint)):
            if prior == hint { return .keep }
            evidence = .ambiguous
            return .withhold
        case (.missing, .partial): return .withhold
        case let (.partial(hint?), .repository(repo, _)) where hint != repo:
            evidence = .review(repo)
            return .review(repo)
        case let (.partial, .repository(repo, _)) where old.missingFlagValue && !explicitFlag:
            evidence = .proposed(repo)
            return .review(repo)
        case let (.review(target), .repository(next, _)) where target != next:
            evidence = .ambiguous
            return .withhold
        case (.review, _), (_, .missing): return .keep
        case let (.project(hint), .repository(repo, needsHost)),
             let (.repository(repo, needsHost), .project(hint)):
            if hint != repo {
                evidence = .review(repo)
                return .review(repo)
            }
            // A project hint cannot supply the host missing from a slug.
            if needsHost {
                if case .project = evidence { return .keep }
                return .confirmHost
            }
            return .ordinary
        case let (.repository(a, _), .repository(b, _)) where a != b,
             let (.project(a), .project(b)) where a != b:
            evidence = .ambiguous
            return .withhold
        default: return .ordinary
        }
    }
}

enum ExplorationPolicy {
    static let settleDuration: TimeInterval = 0.3
    static let maximumCandidates = 512

    static func contentFrame(screen: CGRect, visible: CGRect, menuHeight: CGFloat) -> CGRect {
        CGRect(x: screen.minX, y: screen.minY, width: screen.width,
               height: max(0, screen.height - max(0, menuHeight))).intersection(visible)
    }

    static func orderedDisplays(_ displays: [ExplorationDisplay], around point: CGPoint) -> [ExplorationDisplay] {
        var unique: [ExplorationDisplay] = []
        // Mirrored displays share a frame and should only be scanned once.
        for display in displays.sorted(by: { $0.id < $1.id }) where !unique.contains(where: { $0.frame == display.frame }) {
            unique.append(display)
        }
        return unique.sorted {
            let lhsContains = $0.frame.contains(point), rhsContains = $1.frame.contains(point)
            if lhsContains != rhsContains { return lhsContains }
            let lhs = distance($0.frame, to: point), rhs = distance($1.frame, to: point)
            return lhs == rhs ? $0.id < $1.id : lhs < rhs
        }
    }

    /// Keep each display's tiles together until a pointer move changes priority.
    static func scanTiles(on displays: [ExplorationDisplay], around point: CGPoint) -> [ExplorationTile] {
        orderedDisplays(displays, around: point).flatMap { display in
            tiles(in: display.content, around: point).map { ExplorationTile(display: display, bounds: $0) }
        }
    }

    static func reprioritize(_ tiles: [ExplorationTile], around point: CGPoint) -> [ExplorationTile] {
        orderedDisplays(tiles.map(\.display), around: point).flatMap { display in
            tiles.filter { $0.display.id == display.id }.sorted {
                let leftContains = $0.bounds.contains(point), rightContains = $1.bounds.contains(point)
                if leftContains != rightContains { return leftContains }
                let lhs = distance($0.bounds, to: point), rhs = distance($1.bounds, to: point)
                if lhs != rhs { return lhs < rhs }
                if $0.bounds.minY != $1.bounds.minY { return $0.bounds.minY > $1.bounds.minY }
                return $0.bounds.minX < $1.bounds.minX
            }
        }
    }

    static func localMarker(_ bounds: CGRect, on frame: CGRect) -> CGRect? {
        let clipped = bounds.intersection(frame)
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        return clipped.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    /// Overlapping fixed-size tiles preserve small-text recognition accuracy as
    /// discovery expands. The invoked tile is first, then increasing distance.
    static func tiles(in frame: CGRect, around point: CGPoint) -> [CGRect] {
        guard frame.width > 20, frame.height > 20 else { return [] }
        let size = CGSize(width: min(620, frame.width), height: min(300, frame.height))
        let lastX = frame.minX + (frame.width - size.width)
        let lastY = frame.minY + (frame.height - size.height)
        // Slide the first tile inside the content instead of cutting off the
        // rest of a link near an edge. Adjacent displays need only their grid.
        let first = frame.contains(point) ? CGRect(
            x: min(max(frame.minX, point.x - size.width / 2), lastX),
            y: min(max(frame.minY, point.y - size.height / 2), lastY),
            width: size.width, height: size.height
        ) : nil

        // Add the final edge-aligned row and column exactly once, including
        // when all available content fits in a single tile.
        let columns = Array(stride(from: frame.minX, to: lastX, by: max(1, size.width - 80))) + [lastX]
        let rows = Array(stride(from: frame.minY, to: lastY, by: max(1, size.height - 60))) + [lastY]
        var tiles: [CGRect] = []
        for y in rows {
            for x in columns {
                let tile = CGRect(origin: CGPoint(x: x, y: y), size: size)
                if tile != first { tiles.append(tile) }
            }
        }
        tiles.sort {
            let lhs = distance($0, to: point), rhs = distance($1, to: point)
            if lhs != rhs { return lhs < rhs }
            if $0.minY != $1.minY { return $0.minY > $1.minY }
            return $0.minX < $1.minX
        }
        if let first { tiles.insert(first, at: 0) }
        return tiles
    }

    /// One resolver cache entry per destination, one exploration job per
    /// ordered set and origin. A plain key follows ownership changes. An
    /// explicit link keeps its chosen profile, even with one initial owner.
    static func jobID(specs: [CandidateSpec], category: ScreenReferenceCategory, anchor: ScanFeedbackAnchor,
                      explicitIssue: Bool = false) -> String {
        guard let first = specs.first else { return "unresolved:\(category.rawValue):\(anchor.id)" }
        if specs.count == 1, category != .issue || explicitIssue { return first.cacheKey }
        // Only issue keys expand. Profile names and keys cannot contain "|".
        return "owners:" + specs.map(\.cacheKey).joined(separator: "|")
    }

    static func manualMiss(_ target: String, problem: ManualLookupProblem?) -> String {
        if let problem { return "\(problem.heading) · \(target)" }
        return "No verified match for \(target)"
    }

    static func missTarget(literal: String, specs: [CandidateSpec]) -> String {
        let target: String
        if specs.count == 1, case let .issue(tracker, key) = specs.first {
            target = "\(key) on \(tracker.rawValue)"
        } else { target = literal }
        return target
    }

    static func missStatus(literal: String, specs: [CandidateSpec], missingTool: LookupFailure.Tool? = nil,
                           browse: Bool = true) -> String {
        let target = missTarget(literal: literal, specs: specs)
        let message = missingTool.map { "\($0.unavailableMessage) · \(target)" } ?? "No match for \(target)"
        return browse ? message + " · Option + scroll to retry" : message
    }

    static func sameOccurrence(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        // Most label pairs are on different rows. Skip the intersection for
        // separated bounds, leaving negative spans to Core Graphics.
        if lhs.size.height >= 0, rhs.size.height >= 0,
           lhs.origin.y + lhs.size.height < rhs.origin.y || rhs.origin.y + rhs.size.height < lhs.origin.y {
            return false
        }
        if lhs.size.width >= 0, rhs.size.width >= 0,
           lhs.origin.x + lhs.size.width < rhs.origin.x || rhs.origin.x + rhs.size.width < lhs.origin.x {
            return false
        }
        let overlap = lhs.intersection(rhs)
        let smaller = min(lhs.width * lhs.height, rhs.width * rhs.height)
        return smaller > 0 && !overlap.isNull && overlap.width * overlap.height / smaller > 0.75
    }

    static func distance(_ rect: CGRect, to point: CGPoint) -> CGFloat {
        hypot(rect.midX - point.x, rect.midY - point.y)
    }

    /// Pull requests and workflow runs reread the owning window, capped, so a
    /// GitHub URL above a later mention shares one capture. Other references
    /// keep the narrow crop used to recover a flag cut off the same line.
    static func contextRead(around anchor: CGRect, category: ScreenReferenceCategory, owner: CGRect?, content: CGRect) -> CGRect {
        if category == .pullRequest || category == .workflowRun, let owner {
            let window = owner.intersection(content)
            if window.width > 20, window.height > 20 {
                if window.height <= 1_600 { return window }
                return CGRect(x: window.minX, y: anchor.midY - 800, width: window.width, height: 1_600).intersection(window)
            }
        }
        return CGRect(x: anchor.midX - 500, y: anchor.midY - 120, width: 1_000, height: 240).intersection(content)
    }

    static func dispatch(pending: [String], running: Set<String>, promoted: String?, limit: Int) -> [String] {
        var seen = running
        var ready = pending.filter { seen.insert($0).inserted }
        if let promoted, let index = ready.firstIndex(of: promoted) { ready.insert(ready.remove(at: index), at: 0) }
        return Array(ready.prefix(max(0, min(5, max(1, limit)) - running.count)))
    }

    static func next<ID: Hashable>(in ids: [ID], selected: ID?, direction: Int, eligible: Set<ID>? = nil) -> ID? {
        guard !ids.isEmpty else { return nil }
        let step = direction < 0 ? -1 : 1
        let index = selected.flatMap { ids.firstIndex(of: $0) } ?? (step < 0 ? 0 : -1)
        for offset in 1...ids.count {
            let candidate = ids[(index + step * offset + ids.count * 2) % ids.count]
            if eligible?.contains(candidate) != false { return candidate }
        }
        return nil
    }
}

/// Shared by OCR exploration and manual entry. Cancelled waiters never acquire
/// a slot. A slot is held until the child process has actually terminated.
actor TrackerReadBudget {
    static let shared = TrackerReadBudget { ExplorationPreferences.load().parallelLookups }
    private var active = 0
    private let currentLimit: @Sendable () -> Int

    init(currentLimit: @escaping @Sendable () -> Int) {
        self.currentLimit = currentLimit
    }

    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    var queuedForTesting: Int { waiters.count }

    // Raising the limit can free slots without another release or request.
    func preferencesChanged() { grantAvailableSlots() }

    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if waiters.isEmpty && active < currentLimit() {
            active += 1
            return true
        }

        let id = UUID()
        let granted: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                waiters.append((id, continuation))
                grantAvailableSlots()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        // A grant can beat the cancellation callback. Return its reservation
        // here only if the caller has not yet taken ownership of the slot.
        guard granted else { return false }
        if Task.isCancelled { release(); return false }
        return true
    }

    func release() {
        active -= 1
        grantAvailableSlots()
    }

    private func grantAvailableSlots() {
        // A release can beat the notification after a decrease. Keep
        // existing reads, but admit no new ones above the saved limit.
        while !waiters.isEmpty && active < currentLimit() {
            active += 1
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

#if DEBUG
extension TrackerReadBudget {
    /// Occupy every real slot, then change the test directory only once
    /// the request has reached the queue. Never depend on a timer delay.
    @MainActor static func whileQueued(start: () -> Void, change: () -> Void) async -> Bool {
        let slots = ExplorationPreferences.load().parallelLookups
        for index in 0..<slots {
            guard await shared.acquire() else {
                for _ in 0..<index { await shared.release() }
                return false
            }
        }
        start()
        let deadline = ContinuousClock.now + .seconds(2)
        while await shared.queuedForTesting == 0 && ContinuousClock.now < deadline { await Task.yield() }
        let queued = await shared.queuedForTesting == 1
        if queued { change() }
        for _ in 0..<slots { await shared.release() }
        return queued
    }

    /// Exercise a private budget on its actor so grants and cancellation can
    /// be sequenced deterministically without any live reads or timer sleeps.
    static func checkHandoffs() async -> [String] {
        let suite = "nuncid-read-budget-" + UUID().uuidString
        guard let store = UserDefaults(suiteName: suite) else { return ["isolated read budget unavailable"] }
        defer { store.removePersistentDomain(forName: suite) }
        let budget = TrackerReadBudget {
            ExplorationPreferences.load(defaults: UserDefaults(suiteName: suite)!).parallelLookups
        }
        let failures = await budget.checkHandoffs(suite: suite)
        if failures.isEmpty { print("Queued reads observed the saved limit on releases and live increases") }
        return failures
    }

    private func checkHandoffs(suite: String) async -> [String] {
        let store = UserDefaults(suiteName: suite)!
        func save(_ value: Int) {
            ExplorationPreferences(parallelLookups: value).persist(defaults: store)
        }
        save(1)
        guard await acquire() else { return ["initial slot unavailable"] }
        var queued: [Task<Bool, Never>] = []
        defer { queued.forEach { $0.cancel() } }
        for count in 1...3 {
            queued.append(Task { await self.acquire() })
            let deadline = ContinuousClock.now + .seconds(1)
            while waiters.count < count && ContinuousClock.now < deadline { await Task.yield() }
            guard waiters.count == count else { return ["lookup failed to queue"] }
        }
        let order = waiters.map(\.id)
        save(2)
        preferencesChanged()
        guard active == 2, waiters.map(\.id) == Array(order.dropFirst()) else {
            return ["a larger budget must reserve the oldest waiter's slot immediately"]
        }
        // Cancellation races the grant. If acquire already succeeded, the
        // caller owns the slot and must release it, just as the resolver does.
        queued[0].cancel()
        if await queued[0].value { release() }
        guard active == 2, waiters.map(\.id) == [order[2]],
              await queued[1].value else { return ["cancelled grant must pass exactly one slot to the next waiter"] }
        // Drain against the saved value before a delayed notification.
        save(5)
        save(1)
        release()
        preferencesChanged()
        guard active == 1, waiters.count == 1 else { return ["reducing the budget must let active work finish"] }
        release()
        guard active == 1, waiters.isEmpty, await queued[2].value else { return ["last queued lookup stalled"] }
        release()
        guard active == 0, await acquire() else { return ["lookup slot leaked"] }

        // Exercise the real asynchronous notification without releasing
        // the first slot or starting any further requests.
        queued.removeAll()
        for _ in 0..<4 { queued.append(Task { await self.acquire() }) }
        let deadline = ContinuousClock.now + .seconds(2)
        while waiters.count < 4 && ContinuousClock.now < deadline { await Task.yield() }
        guard waiters.count == 4 else { return ["new reads bypassed the lower limit"] }
        ExplorationPreferences(parallelLookups: 5).persist(defaults: store, notifying: self)
        while active < 5 && ContinuousClock.now < deadline { await Task.yield() }
        guard active == 5, waiters.isEmpty else { return ["live limit increase failed to wake queued reads"] }
        for task in queued {
            guard await task.value else { return ["lost live lookup grant"] }
            release()
        }
        release()
        return active == 0 ? [] : ["live lookup slot leaked"]
    }
}
#endif
