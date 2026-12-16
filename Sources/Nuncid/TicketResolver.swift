import Darwin
import Foundation
import os

private struct PaimosIssue: Decodable {
    let issueKey: String
    let title: String
    let status: String
    let type: String?
    let priority: String?
    let description: String?
    enum CodingKeys: String, CodingKey { case issueKey = "issue_key", title, status, type, priority, description }
}
private struct PullRequest: Decodable {
    struct Author: Decodable { let login: String }
    let number: Int
    let title: String
    let state: String
    let body: String?
    let isDraft: Bool
    let reviewDecision: String?
    let author: Author?
    let url: String?
}

/// Only facts observed locally can reach a manual card. Never infer a
/// diagnosis from untrusted service text or enable diagnostic collection.
enum ManualLookupProblem: Equatable, Sendable {
    case unavailable(LookupFailure.Tool), timedOut, oversized, unverified

    var heading: String {
        switch self {
        case let .unavailable(tool): return tool.unavailableMessage
        case .timedOut: return "Lookup timed out"
        case .oversized: return "Reply too large"
        case .unverified: return "Reply not verified"
        }
    }
}

private struct CacheEntry: Codable {
    let line: TicketLine?
    let savedAt: Date
    // Share an observed cause with waiters and repeat entries in this session.
    // Keep transient causes out of the saved cache.
    var problem: ManualLookupProblem? = nil
    private enum CodingKeys: String, CodingKey { case line, savedAt }

    func expiresAt(key: String) -> Date {
        savedAt.addingTimeInterval(GitHubRunPreview.cacheLifetime(forCacheKey: key, line: line))
    }

    /// Never reuse a card under another profile, ticket or repository.
    /// A valid miss has no card to check and keeps its shorter expiry.
    func restored(for key: String) -> CacheEntry? {
        guard key.containsOnlyASCII else { return nil }
        guard let line else { return self }
        guard line.id.containsOnlyASCII else { return nil }
        if key.hasPrefix("issue:") {
            guard line.source.lowercased() != "gh", !line.source.utf8.contains(UInt8(ascii: ":")),
                  line.id == "\(line.source):\(line.key)" else { return nil }
            let prefix = "issue:\(line.source):"
            guard key.hasPrefix(prefix),
                  TicketResolver.matchesIssueKey(requested: String(key.dropFirst(prefix.count)), returned: line.key) else { return nil }
            let canonical = line.key.uppercased()
            if line.key == canonical { return self }
            return CacheEntry(line: TicketLine(key: canonical, state: line.state, title: line.title,
                source: line.source, metadata: line.metadata, detail: line.detail), savedAt: savedAt)
        }
        if key.hasPrefix("run:") {
            return line.id == key && line.workflowRunTarget != nil ? self : nil
        }
        guard key.hasPrefix("pr:"), line.pullRequestTarget?.identity == key else { return nil }
        // Scope older gh:#number identities without renewing the cache.
        if line.id == key { return self }
        return CacheEntry(line: TicketLine(key: line.key, state: line.state, title: line.title,
            source: line.source, metadata: line.metadata, detail: line.detail,
            destination: line.destination, identity: key), savedAt: savedAt)
    }

    func freshUntil(key: String, at now: Date) -> Date? {
        guard now >= savedAt else { return nil }
        let deadline = expiresAt(key: key)
        return now < deadline ? deadline : nil
    }

    func isFresh(key: String, at now: Date) -> Bool {
        freshUntil(key: key, at: now) != nil
    }
}

private final class ProcessOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var finished = false

    init(limit: Int) { self.limit = limit }

    // Reading the pipe and appending the bytes must be one operation. Removing
    // a handler alone does not guarantee an already-running callback is done.
    func receive(_ handle: FileHandle) {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return }
        // Keep reading an oversized reply until the child exits or times out.
        // Otherwise it can block on a full pipe even after we have enough.
        let chunk = handle.availableData
        guard data.count < limit else { return }
        data.append(chunk.prefix(limit - data.count))
    }

    func finish(_ handle: FileHandle, drain: Bool) -> Data {
        handle.readabilityHandler = nil
        lock.lock(); defer { lock.unlock() }
        finished = true
        // At process exit the pipe may have unread bytes, or a helper may
        // still own a writer. Drain available bytes without waiting for EOF.
        if drain {
            var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            while data.count < limit {
                let ready = Darwin.poll(&descriptor, 1, 0)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0, descriptor.revents & Int16(POLLIN) != 0 else { break }
                let tail = handle.availableData
                guard !tail.isEmpty else { break }
                data.append(tail.prefix(limit - data.count))
            }
        }
        try? handle.close()
        return data
    }
}

actor TicketResolver {
    private var cache: [String: CacheEntry] = [:]
    // Register the boundary synchronously. An actor hop from a later lookup
    // can run before the hop from Forget, even when both start on MainActor.
    private nonisolated let requestedClear = OSAllocatedUnfairLock(initialState: 0)
    private var cacheGeneration = 0
    private var removalSucceeded = true
    private var pendingSave: Task<Void, Never>?

    // One wall-clock deadline for the entire snapshot. A sleeping Mac can
    // retire it on wake. Reading a card never extends its lifetime.
    private struct Snapshot {
        let bytes: Data
        let expiresAt: Date

        func schedule(on timer: DispatchSourceTimer) {
            timer.schedule(wallDeadline: .now() + max(0, expiresAt.timeIntervalSinceNow))
        }
    }
    private var snapshot: Snapshot?
    private var expiryTimer: DispatchSourceTimer?
    private enum LookupEnd { case recheck, transient(ManualLookupProblem) }
    // A key is present for the full lifetime of its owner, even with no waiters.
    private var inFlight: [String: [UUID: CheckedContinuation<LookupEnd, Never>]] = [:]
    private let defaultsKey = "resolutionCacheV1"
    private let cacheDefaults: UserDefaults?
#if DEBUG
    private var saves = 0
    private var toolsUnavailable = false

    init(withoutToolsForTesting: Void) {
        cacheDefaults = nil
        lookupForTesting = nil
        toolsUnavailable = true
    }
#endif
    private let lookupForTesting: (@Sendable (CandidateSpec) async throws -> TicketLine?)?

    init(lookupForTesting: (@Sendable (CandidateSpec) async throws -> TicketLine?)? = nil,
         cacheSuiteForTesting: String? = nil) {
        self.lookupForTesting = lookupForTesting
        cacheDefaults = lookupForTesting == nil ? .standard : cacheSuiteForTesting.flatMap(UserDefaults.init(suiteName:))
        guard cacheDefaults != nil else { return }
        let timer = DispatchSource.makeTimerSource()
        expiryTimer = timer
        let observation = lookupForTesting == nil ? DeveloperObservation() : nil
        if let data = cacheDefaults?.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([String: CacheEntry].self, from: data) {
            let now = Date()
            // Avoid rehashing a warm cache without reserving the full
            // size of an old snapshot that may have completely expired.
            cache.reserveCapacity(min(1_024, decoded.count))
            var skipped = 0
            var latest = now
            for (key, entry) in decoded {
                guard let expiry = entry.freshUntil(key: key, at: now) else { continue }
                guard let restored = entry.restored(for: key) else { skipped += 1; continue }
                cache[key] = restored
                latest = max(latest, expiry)
            }
            snapshot = Snapshot(bytes: data, expiresAt: latest)
            snapshot?.schedule(on: timer)
            if skipped > 0, let observation {
                Task { @MainActor [skipped] in DeveloperLog.shared.recordCacheMismatches(skipped, observed: observation) }
            }
        }
        timer.setEventHandler { [weak self] in
            Task { await self?.retireSnapshot() }
        }
        timer.activate()
    }

    func resolve(_ spec: CandidateSpec, retryMiss: Bool = false,
                 access: TrackerDirectory.IssueAccess? = nil) async -> TicketLine? {
        await resolveManual(spec, retryMiss: retryMiss, access: access).line
    }

    func resolveManual(_ spec: CandidateSpec, retryMiss: Bool = false,
                       access: TrackerDirectory.IssueAccess? = nil) async -> (line: TicketLine?, problem: ManualLookupProblem?) {
        guard !Task.isCancelled, access?.permits(spec) != false else { return (nil, nil) }
        applyPendingClear()
        // Only a deliberate retry can retire this destination's cached miss.
        // Verified entries and any in-flight read still win.
        if retryMiss { forgetMisses(for: [spec]) }
        let entry = await resolveEntry(spec, generation: cacheGeneration, access: access)
        return (entry?.line, entry?.problem)
    }

    struct ScreenMatch: Sendable {
        let spec: CandidateSpec
        let line: TicketLine
        let expiresAt: Date
    }

    /// The caller supplies only the already verified owners of one reference.
    /// The sliding window bounds queued work for this job. TrackerReadBudget
    /// still controls actual reads across jobs, manual entry and shared hits.
    func resolveScreen(_ specs: [CandidateSpec], read: ScreenSession.Read,
                       access: TrackerDirectory.IssueAccess? = .init(.screen)) async -> (matches: [ScreenMatch], missingTool: LookupFailure.Tool?) {
        guard !specs.isEmpty, !Task.isCancelled, read.current else { return ([], nil) }
        applyPendingClear()
        let generation = cacheGeneration
        if specs.count == 1 {
            let result = await match(specs[0], generation: generation, read: read, access: access)
            return (result.match.map { [$0] } ?? [], result.missingTool)
        }
        let count = min(specs.count, ExplorationPreferences.load().parallelLookups)
        return await withTaskGroup(of: (Int, ScreenAttempt).self) { group in
            var results = [ScreenAttempt](repeating: (nil, nil), count: specs.count)
            var next = 0
            while next < count {
                let index = next
                group.addTask { (index, await self.match(specs[index], generation: generation, read: read, access: access)) }
                next += 1
            }
            while let (index, value) = await group.next() {
                guard !Task.isCancelled, generation == cacheGeneration, read.current else {
                    group.cancelAll()
                    return ([], nil)
                }
                results[index] = value
                if next < specs.count {
                    let index = next
                    group.addTask { (index, await self.match(specs[index], generation: generation, read: read, access: access)) }
                    next += 1
                }
            }
            // Silence from a service, a retired owner or a mixed result
            // cannot establish that the same local command is missing.
            let common = results[0].missingTool.flatMap { tool in
                results.allSatisfy { $0.missingTool == tool } ? tool : nil
            }
            return (results.compactMap { $0.match }, common)
        }
    }

    private typealias ScreenAttempt = (match: ScreenMatch?, missingTool: LookupFailure.Tool?)

    /// Return the original expiry with the exact result, even on a shared or persisted hit.
    private func match(_ spec: CandidateSpec, generation: Int, read: ScreenSession.Read?,
                       access: TrackerDirectory.IssueAccess? = nil) async -> ScreenAttempt {
        guard read?.current != false,
              let entry = await resolveEntry(spec, generation: generation, screenRead: read, access: access),
              !Task.isCancelled, generation == cacheGeneration, read?.current != false,
              access?.permits(spec) != false else { return (nil, nil) }
        if let line = entry.line {
            return (ScreenMatch(spec: spec, line: line, expiresAt: entry.expiresAt(key: spec.cacheKey)), nil)
        }
        if case let .unavailable(tool) = entry.problem { return (nil, tool) }
        return (nil, nil)
    }

#if DEBUG
    func resolveWithExpiry(_ spec: CandidateSpec, screenRead: ScreenSession.Read? = nil) async -> ScreenMatch? {
        applyPendingClear()
        return await match(spec, generation: cacheGeneration, read: screenRead).match
    }
#endif

    private func resolveEntry(_ spec: CandidateSpec, generation: Int, screenRead: ScreenSession.Read? = nil,
                              access: TrackerDirectory.IssueAccess?) async -> CacheEntry? {
        guard generation == cacheGeneration, !Task.isCancelled, access?.permits(spec) != false else { return nil }
        // Production issue lookups always carry the origin that authorized them.
        if lookupForTesting == nil, case .issue = spec, access == nil { return nil }
        let key = spec.cacheKey
        guard key.containsOnlyASCII else { return nil }
        if let entry = cache[key], entry.isFresh(key: key, at: Date()) { return entry }
        // Wake on completion, cancellation or clear. If the owner was cancelled,
        // the first surviving caller takes over and the rest join that lookup.
        while inFlight[key] != nil {
            let end = await waitForLookup(key, generation: generation)
            guard generation == cacheGeneration, !Task.isCancelled, access?.permits(spec) != false else { return nil }
            if case let .transient(reason) = end {
                guard screenRead?.current != false else { return nil }
                return CacheEntry(line: nil, savedAt: Date(), problem: reason)
            }
            if let entry = cache[key], entry.isFresh(key: key, at: Date()) { return entry }
        }
        inFlight[key] = [:]
        // A cache clear can retire this owner and start a new one for the same key.
        var end = LookupEnd.recheck
        defer { if generation == cacheGeneration { finishLookup(key, end) } }
        guard await TrackerReadBudget.shared.acquire() else { return nil }
        defer { Task { await TrackerReadBudget.shared.release() } }
        guard generation == cacheGeneration, !Task.isCancelled, screenRead?.current != false,
              access?.permits(spec) != false else { return nil }
        var problem: ManualLookupProblem?
        func executable(_ tool: LookupFailure.Tool) -> URL? {
#if DEBUG
            if toolsUnavailable { problem = .unavailable(tool); return nil }
#endif
            if let url = Self.findExecutable(named: tool.rawValue) { return url }
            problem = .unavailable(tool)
            return nil
        }

        // A retired owner must wake waiters for a fresh read, never
        // publish its own failure through the deferred finishLookup.
        func transient(_ reason: ManualLookupProblem) -> CacheEntry? {
            guard generation == cacheGeneration, !Task.isCancelled, screenRead?.current != false,
                  access?.permits(spec) != false else { return nil }
            end = .transient(reason)
            return CacheEntry(line: nil, savedAt: Date(), problem: reason)
        }

        // Only a successful command reaches a decoder, even for an empty reply.
        // Never diagnose an ordinary miss from command text.
        func verified(_ decoded: TicketLine?) throws -> TicketLine {
            guard let decoded else { throw ReadFailure.unverified }
            return decoded
        }

        let line: TicketLine?
        do {
            if let lookupForTesting { line = try await lookupForTesting(spec) }
            else {
                switch spec {
                case let .issue(tracker, key):
                    guard let access else { return nil }
                    if TokenParser.canonicalIssueKey(key) == key, let command = executable(.paimos),
                       let data = try await Self.run(command, screenRead: screenRead,
                                                     paimos: .issue(tracker, key: key, access: access)) {
                        line = try verified(Self.issueLine(data: data, tracker: tracker, key: key))
                    } else { line = nil }
                case let .pullRequest(number, repo):
                    guard let request = GitHubRead.pr.request(id: number, repo: repo) else { return nil }
                    if let command = executable(.gh),
                       let data = try await Self.run(command, screenRead: screenRead, gitHub: request) {
                        line = try verified(Self.pullRequestLine(data: data, number: number, repo: repo))
                    } else { line = nil }
                case let .workflowRun(id, repo):
                    if let request = GitHubRead.run.request(id: id, repo: repo),
                       let command = executable(.gh),
                       let data = try await Self.run(command, screenRead: screenRead, gitHub: request) {
                        line = try verified(GitHubRunPreview.line(data: data, id: id, repo: repo))
                    } else { line = nil }
                }
            }
        } catch ReadFailure.timedOut {
            // Preserve the short cooldown for repeated scans and waiters.
            // A deliberate Retry can still skip it immediately.
            line = nil
            problem = .timedOut
        } catch ReadFailure.oversized {
            return transient(.oversized)
        } catch ReadFailure.unverified {
            line = nil
            // Keep the existing cooldown for issues and runs. A rejected
            // PR has never been cached, so only share it with current waiters.
            if case .pullRequest = spec { return transient(.unverified) }
            problem = .unverified
        } catch {
            return nil
        }
        // Cancellation is not a negative lookup and must never poison the miss cache.
        guard generation == cacheGeneration, !Task.isCancelled, screenRead?.current != false else { return nil }
        if let access {
            guard access.performIfAllowed(spec, { remember(line, for: key, problem: problem) }) else { return nil }
        } else { remember(line, for: key, problem: problem) }
        return cache[key]
    }

    private func waitForLookup(_ key: String, generation: Int) async -> LookupEnd {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, generation == cacheGeneration, inFlight[key] != nil else {
                    continuation.resume(returning: .recheck)
                    return
                }
                inFlight[key]?[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, for: key) }
        }
    }

    private func cancelWaiter(_ id: UUID, for key: String) {
        inFlight[key]?.removeValue(forKey: id)?.resume(returning: .recheck)
    }

    private func finishLookup(_ key: String, _ end: LookupEnd = .recheck) {
        guard let waiters = inFlight.removeValue(forKey: key) else { return }
        for waiter in waiters.values { waiter.resume(returning: end) }
    }

    func forgetMisses(for specs: [CandidateSpec]) {
        applyPendingClear()
        for spec in specs where spec.cacheKey.containsOnlyASCII {
            if let entry = cache[spec.cacheKey], entry.line == nil {
                cache.removeValue(forKey: spec.cacheKey)
                scheduleSave()
            }
        }
    }

    nonisolated func clearCache() -> Task<Bool, Never> {
        requestedClear.withLock { $0 += 1 }
        return Task { await self.applyPendingClear() }
    }

    @discardableResult
    private func applyPendingClear() -> Bool {
        let requested = requestedClear.withLock { $0 }
        guard requested != cacheGeneration else { return removalSucceeded }
        cacheGeneration = requested
        for key in inFlight.keys { finishLookup(key) }
        pendingSave?.cancel()
        pendingSave = nil
        snapshot = nil
        expiryTimer?.schedule(deadline: .distantFuture)
        cache.removeAll()
        cacheDefaults?.removeObject(forKey: defaultsKey)
        removalSucceeded = cacheDefaults?.object(forKey: defaultsKey) == nil
        return removalSucceeded
    }

    static func issueLine(data: Data, tracker: Tracker, key: String) -> TicketLine? {
        guard let issue = try? JSONDecoder().decode(PaimosIssue.self, from: data),
              Self.matchesIssueKey(requested: key, returned: issue.issueKey) else { return nil }
        let canonical = issue.issueKey.uppercased()
        let metadata = [
            issue.type?.replacingOccurrences(of: "_", with: " "),
            issue.priority.map { "\($0) priority" },
        ].compactMap { $0 }.joined(separator: " · ")
        return TicketLine(
            key: canonical,
            state: issue.status,
            title: issue.title,
            source: tracker.rawValue,
            metadata: metadata,
            detail: Self.excerpt(issue.description),
            destination: TrackerDirectory.shared.connections.first { $0.tracker == tracker }?.destination(key: canonical)
        )
    }

    /// Keep each read-only command and its launch permission together.
    enum PaimosRead: Sendable {
        case issue(Tracker, key: String, access: TrackerDirectory.IssueAccess)
        case projects(Tracker, directory: TrackerDirectory, revision: UInt64)

        var arguments: [String] {
            switch self {
            case let .issue(tracker, key, _): return ["--instance", tracker.rawValue, "--json", "issue", "get", key]
            case let .projects(tracker, _, _): return ["--instance", tracker.rawValue, "--json", "project", "list", "--all"]
            }
        }

        func performIfAllowed(_ launch: () throws -> Void) rethrows -> Bool {
            switch self {
            case let .issue(tracker, key, access):
                return try access.startRead(.issue(tracker: tracker, key: key), launch)
            case let .projects(tracker, directory, revision):
                return try directory.startProjectRead(tracker, revision: revision, launch)
            }
        }
    }

    static func readPaimos(_ request: PaimosRead) async throws -> Data? {
        guard let executable = findExecutable(named: "paimos") else { return nil }
        return try await run(executable, paimos: request)
    }

    static func matchesIssueKey(requested: String, returned: String) -> Bool {
        guard let key = TokenParser.canonicalIssueKey(requested),
              let result = TokenParser.canonicalIssueKey(returned) else { return false }
        return key == result || (key.hasPrefix("GLINT-") && result == "NUNCID-" + key.dropFirst(6))
    }

    static func pullRequestLine(data: Data, number: Int, repo: String) -> TicketLine? {
        guard number > 0, let repo = CandidatePlanner.validatedGitHubRepo(repo),
              let pr = try? JSONDecoder().decode(PullRequest.self, from: data),
              pr.number == number, pr.url != nil else { return nil }
        let metadata = [
            repo,
            pr.author.map { "@\($0.login)" },
            pr.reviewDecision?.lowercased().replacingOccurrences(of: "_", with: " "),
        ].compactMap { $0 }.joined(separator: " · ")
        let line = TicketLine(
            key: "#\(pr.number)",
            state: pr.isDraft ? "draft" : pr.state.lowercased(),
            title: pr.title,
            source: "gh",
            metadata: metadata,
            detail: Self.excerpt(pr.body),
            destination: pr.url,
            identity: CandidateSpec.pullRequest(number: number, repo: repo).cacheKey
        )
        return line.pullRequestTarget?.identity == line.id ? line : nil
    }

    private func remember(_ line: TicketLine?, for key: String, problem: ManualLookupProblem? = nil) {
        cache[key] = CacheEntry(line: line, savedAt: Date(), problem: problem)
        scheduleSave()
    }

    /// A fixed window from the first change keeps continuous scans from
    /// delaying persistence indefinitely. Reads see the actor cache immediately.
    private func scheduleSave() {
        guard cacheDefaults != nil, pendingSave == nil else { return }
        let generation = cacheGeneration
        pendingSave = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            await self?.persist(generation: generation)
        }
    }

    private func persist(generation: Int) {
        applyPendingClear()
        guard generation == cacheGeneration, let cacheDefaults, let expiryTimer else { return }
        pendingSave = nil
        let now = Date()
        var latest = now
        cache = cache.filter { key, entry in
            guard let expiry = entry.freshUntil(key: key, at: now) else { return false }
            latest = max(latest, expiry)
            return true
        }
        if let data = try? JSONEncoder().encode(cache) {
#if DEBUG
            saves += 1
#endif
            cacheDefaults.set(data, forKey: defaultsKey)
            snapshot = Snapshot(bytes: data, expiresAt: latest)
            snapshot?.schedule(on: expiryTimer)
        }
    }

    private func retireSnapshot(at now: Date = Date()) {
        applyPendingClear()
        guard pendingSave == nil, let snapshot, let cacheDefaults, let expiryTimer else { return }
        // A previous callback can arrive after a newer save or a clock change.
        guard now >= snapshot.expiresAt else {
            snapshot.schedule(on: expiryTimer)
            return
        }
        self.snapshot = nil
        cache.removeAll()
        if cacheDefaults.data(forKey: defaultsKey) == snapshot.bytes {
            cacheDefaults.removeObject(forKey: defaultsKey)
        }
    }

    /// Used by both the packaged self-test and debug shared-read checks.
    func waitForDuplicates(_ key: String, count: Int, timeout: Duration = .seconds(1)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while inFlight[key]?.count != count && ContinuousClock.now < deadline { await Task.yield() }
        return inFlight[key]?.count == count
    }

#if DEBUG
    /// All mutations happen on the actor before yielding, so this test does
    /// not depend on the speed of the runner or the tracker concurrency limit.
    private func syntheticBurst(_ line: TicketLine) -> Bool {
        let stale = Date().addingTimeInterval(-901)
        cache["issue:ppm:OLD-1"] = CacheEntry(line: line, savedAt: stale)
        remember(line, for: "issue:ppm:SAMPLE-1")
        let first = pendingSave
        for i in 2...128 {
            let item = TicketLine(key: "SAMPLE-\(i)", state: line.state, title: line.title, source: line.source)
            remember(item, for: "issue:\(item.id)")
        }
        return first != nil && pendingSave == first
    }

    private actor SharedReadFixture {
        let started = AsyncStream<Void>.makeStream()
        let old = AsyncStream<Void>.makeStream()
        let fresh = AsyncStream<Void>.makeStream()
        private(set) var calls = 0

        func read() async -> TicketLine {
            calls += 1
            let first = calls == 1
            started.continuation.finish()
            for await _ in (first ? old.stream : fresh.stream) {}
            return TicketLine(key: "SHARED-1", state: "open", title: first ? "Old" : "Fresh", source: "ppm")
        }
    }

    static func checkSharedReads() async -> [String] {
        let spec = CandidateSpec.issue(tracker: .ppm, key: "SHARED-1")
        for clear in [true, false] {
            let fixture = SharedReadFixture()
            let old = fixture.old.continuation, fresh = fixture.fresh.continuation
            defer { old.finish(); fresh.finish() }
            let resolver = TicketResolver(lookupForTesting: { _ in await fixture.read() })
            let owner = Task { await resolver.resolve(spec) }
            for await _ in fixture.started.stream {}
            let waiting = Task { await resolver.resolveWithExpiry(spec) }
            let cancelled = Task { await resolver.resolve(spec) }
            guard await resolver.waitForDuplicates(spec.cacheKey, count: 2) else { return ["duplicate lookup did not join"] }
            cancelled.cancel()
            guard await resolver.waitForDuplicates(spec.cacheKey, count: 1), await cancelled.value == nil else {
                return ["cancelling one waiter must leave the owner and other waiters alone"]
            }
            if clear {
                _ = await resolver.clearCache().value
                guard await waiting.value == nil else { return ["retired waiter survived clear"] }
                // A new flight may queue at the global limit while the old process retires.
                let a = Task { await resolver.resolveWithExpiry(spec) }
                let b = Task { await resolver.resolveWithExpiry(spec) }
                guard await resolver.waitForDuplicates(spec.cacheKey, count: 1) else { return ["fresh lookup could not start"] }
                old.finish()
                guard await owner.value == nil, await resolver.inFlight[spec.cacheKey]?.count == 1 else {
                    return ["retired owner affected a new lookup"]
                }
                fresh.finish()
                guard let first = await a.value, let second = await b.value, first.line.title == "Fresh",
                      first.line == second.line, first.expiresAt == second.expiresAt else { return ["shared result or expiry changed"] }
            } else {
                owner.cancel()
                old.finish(); fresh.finish()
                guard await owner.value == nil, await waiting.value?.line.title == "Fresh" else {
                    return ["a surviving caller must retry a cancelled lookup"]
                }
            }
            guard await fixture.calls == 2, await resolver.inFlight.isEmpty else { return ["duplicate reads or stranded waiters"] }
        }
        let errors = await checkTransientWaiters(spec, error: .oversized, expected: .oversized)
        guard errors.isEmpty else { return errors }
        print("Oversized lookup shared only with current waiters and allowed fresh reads after cancellation, pause and clear")
        return await checkTransientWaiters(.pullRequest(number: 42, repo: "example/demo"),
                                           error: .unverified, expected: .unverified)
    }

    private static func checkTransientWaiters(_ spec: CandidateSpec, error: ReadFailure,
                                              expected: ManualLookupProblem) async -> [String] {
        enum Outcome { case shared, cancelled, paused, revoked, cleared }
        for outcome in [Outcome.shared, .cancelled, .paused, .revoked, .cleared] {
            let fixture = SharedReadFixture()
            let old = fixture.old.continuation
            defer { old.finish() }
            fixture.fresh.continuation.finish()
            let resolver = TicketResolver(lookupForTesting: { _ in
                let line = await fixture.read()
                if line.title == "Old" { throw error }
                return line
            })
            let permitted = OSAllocatedUnfairLock(initialState: true)
            let session = ScreenSession(probe: { permitted.withLock { $0 } })
            let read = session.read
            let owner = Task { await resolver.resolveWithExpiry(spec, screenRead: read) }
            for await _ in fixture.started.stream {}
            let waiting = Task { await resolver.resolveManual(spec) }
            let directory = TrackerDirectory(connections: TrackerConnection.defaults, projects: [], persists: false)
            let access = TrackerDirectory.IssueAccess(.continuation, directory: directory)
            // Only Paimos waiters lose access on a directory change.
            let issue = if case .issue = spec { true } else { false }
            let retired = issue ? Task { await resolver.resolveManual(spec, access: access) } : nil
            guard await resolver.waitForDuplicates(spec.cacheKey, count: issue ? 2 : 1) else {
                return ["transient waiters did not join"]
            }
            directory.replace(connections: [], projects: [], persist: false)
            switch outcome {
            case .shared: break
            case .cancelled: owner.cancel()
            case .paused: session.set(.asleep, active: true)
            case .revoked: permitted.withLock { $0 = false }
            case .cleared: _ = await resolver.clearCache().value
            }
            old.finish()
            let stale = await retired?.value
            let result = await waiting.value
            guard await owner.value == nil, stale?.problem == nil, stale?.line == nil else {
                return ["a retired read received a transient result"]
            }
            switch outcome {
            case .shared:
                guard result.problem == expected, result.line == nil, await fixture.calls == 1,
                      await resolver.cache.isEmpty else { return ["transient reply reread or cached"] }
            case .cancelled, .paused, .revoked:
                guard result.line?.title == "Fresh", result.problem == nil else { return ["surviving waiter lost its read"] }
            case .cleared:
                guard result.line == nil, result.problem == nil else { return ["transient waiter crossed Forget"] }
            }
            guard await resolver.resolve(spec)?.title == "Fresh", await fixture.calls == 2,
                  await resolver.inFlight.isEmpty else { return ["transient lookup left a stale result or waiter"] }
        }
        return []
    }

    // Hold this actor turn so the next request can overtake the task
    // scheduled by Forget. Neither that read nor a queued save may see the
    // previous generation, and delayed cleanup must preserve the new read.
    private func checkClearOrdering(_ spec: CandidateSpec, fresh: TicketLine) async -> Bool {
        guard cache[spec.cacheKey]?.line != nil else { return false }
        let previous = cacheGeneration
        let first = clearCache()
        let second = clearCache()
        let result = await resolve(spec)
        persist(generation: previous)
        guard await first.value, await second.value else { return false }
        return result == fresh && cache[spec.cacheKey]?.line == fresh
    }

    @MainActor static func checkQueuedOwnership() async -> [String] {
        let a = ProjectDescriptor(key: "SHARED", name: "Shared", aliases: [], tracker: .ppm)
        let b = ProjectDescriptor(key: "SHARED", name: "Shared", aliases: [], tracker: .pma)
        let spec = CandidateSpec.issue(tracker: .ppm, key: "SHARED-2")
        let line = TicketLine(key: "SHARED-2", state: "open", title: "Test", source: "ppm")
        let screen = ScreenSession(probe: { true })
        let all = TrackerConnection.defaults
        let single = [all[0]]
        typealias Origin = TrackerDirectory.IssueAccess.Origin
        enum Change { case move, share, remove, disable, restore, same }
        let cases: [(Origin, Change, Bool)] = [
            (.screen, .move, false), (.screen, .remove, false), (.screen, .restore, false),
            (.screen, .same, true), (.manual, .move, false), (.manual, .share, false),
            (.manual, .restore, false), (.manual, .same, true), (.explicit, .move, true),
            (.number, .same, true), (.number, .remove, false), (.number, .move, false),
            (.explicit, .disable, false), (.continuation, .move, true), (.continuation, .restore, false)
        ]
        for (origin, change, allowed) in cases {
            let directory = TrackerDirectory(connections: all, projects: [a], persists: false)
            let access = TrackerDirectory.IssueAccess(origin, directory: directory)
            let requests = OSAllocatedUnfairLock(initialState: [CandidateSpec]())
            let resolver = TicketResolver(lookupForTesting: { requested in
                requests.withLock { $0.append(requested) }
                return line
            })
            var pending: Task<TicketLine?, Never>?
            let queued = await TrackerReadBudget.whileQueued {
                pending = Task {
                    if origin == .screen || origin == .explicit {
                        return await resolver.resolveScreen([spec], read: screen.read, access: access).matches.first?.line
                    }
                    return await resolver.resolve(spec, access: access)
                }
            } change: {
                switch change {
                case .move: directory.replace(connections: all, projects: [b])
                case .share: directory.replace(connections: all, projects: [a, b])
                case .remove: directory.replace(connections: all, projects: [])
                case .disable: directory.replace(connections: [all[1]], projects: [b])
                case .restore:
                    directory.replace(connections: single, projects: [a])
                    directory.replace(connections: all, projects: [a])
                case .same: directory.replace(connections: all, projects: [a])
                }
            }
            let result = await pending?.value
            guard queued, requests.withLock({ $0 }) == (allowed ? [spec] : []),
                  result == (allowed ? line : nil), await resolver.cache.count == (allowed ? 1 : 0),
                  await resolver.inFlight.isEmpty else { return ["stale queued lookup: \(origin) / \(change)"] }
        }
        let directory = TrackerDirectory(connections: single, projects: [], persists: false)
        let fallback = TrackerDirectory.IssueAccess(.manual, directory: directory)
        guard fallback.permits(spec), !TrackerDirectory.IssueAccess(.number, directory: directory).permits(spec)
        else { return ["a bare number and a full key shared the sole-profile fallback"] }
        directory.replace(connections: all, projects: [a])
        guard !fallback.permits(spec) else { return ["fallback survived a configuration change"] }
        for hit in [true, false] {
            let access = TrackerDirectory.IssueAccess(.screen, directory: directory)
            let resolver = TicketResolver(lookupForTesting: { _ in
                directory.replace(connections: all, projects: [b])
                return hit ? line : nil
            })
            guard await resolver.resolveScreen([spec], read: screen.read, access: access).matches.isEmpty,
                  await resolver.cache.isEmpty else { return ["late response became a cached hit or miss"] }
            directory.replace(connections: all, projects: [a])
            guard !access.permits(spec) else { return ["refused lookup revived after ownership was restored"] }
        }
        return []
    }

    static func checkScreenPause() async -> [String] {
        let session = ScreenSession(probe: { true })
        let demo = ProjectDescriptor(key: "TEST", name: "Synthetic", aliases: [], tracker: .ppm)
        let directory = TrackerDirectory(connections: TrackerConnection.defaults, projects: [demo], persists: false)
        let issue = PaimosRead.issue(.ppm, key: "TEST-42", access: .init(.screen, directory: directory))
        let typed = PaimosRead.issue(.ppm, key: "TEST-42", access: .init(.manual, directory: directory))
        func allowed(_ request: PaimosRead?, _ read: ScreenSession.Read?) -> Bool {
            var started = false
            try? start(request, screenRead: read) { started = true }
            return started
        }
        // Both issue and GitHub launches use the original screen read.
        // Neither the child nor its authorization touches a real tracker.
        for pause in [ScreenSession.Blocker.locked, .asleep, .inactive] {
            let original = session.read
            session.set(pause, active: true)
            guard !allowed(issue, original), !allowed(nil, original), allowed(typed, nil) else {
                return ["launch during a screen pause or paused manual request"]
            }
            session.set(pause, active: false)
            guard !allowed(issue, original), !allowed(nil, original),
                  allowed(issue, session.read), allowed(nil, session.read) else {
                return ["launch reused an old screen session or refused a fresh one"]
            }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return allowed(issue, session.read) || allowed(nil, session.read) || allowed(typed, nil)
        }
        guard await !cancelled.value else { return ["cancelled lookup started a command"] }
        directory.replace(connections: [], projects: [], persist: false)
        guard !allowed(issue, session.read), !allowed(typed, nil) else { return ["launch lost its route guard"] }

        actor Fixture {
            private(set) var count = 0
            func lookup(_ screen: ScreenSession) -> TicketLine {
                count += 1
                if count == 1 {
                    screen.set(.locked, active: true)
                    screen.set(.locked, active: false)
                }
                return TicketLine(key: "TEST-42", state: "open", title: "Synthetic", source: "ppm")
            }
        }
        let calls = Fixture()
        let screen = ScreenSession(probe: { true })
        let resolver = TicketResolver(lookupForTesting: { _ in await calls.lookup(screen) })
        let spec = CandidateSpec.issue(tracker: .ppm, key: "TEST-42")
        screen.set(.locked, active: true)
        guard await resolver.resolveWithExpiry(spec, screenRead: screen.read) == nil,
              await calls.count == 0 else { return ["a locked session sent a screen lookup"] }
        screen.set(.locked, active: false)
        guard await resolver.resolveWithExpiry(spec, screenRead: screen.read) == nil,
              await calls.count == 1, await resolver.cache.isEmpty else { return ["a stale reply escaped a lock cycle"] }
        guard await resolver.resolveWithExpiry(spec, screenRead: screen.read) != nil,
              await calls.count == 2 else { return ["fresh screen requests did not resume"] }
        screen.set(.inactive, active: true)
        guard await resolver.resolveWithExpiry(spec, screenRead: screen.read) == nil,
              await resolver.resolve(spec) != nil else { return ["session pause changed the independent manual path"] }
        print("Paused and cancelled lookups stopped at launch, fresh and manual lookups succeeded")
        return []
    }

    private func expireDuringSave(_ line: TicketLine) -> Bool {
        remember(line, for: "issue:\(line.id)")
        retireSnapshot(at: .distantFuture)
        return pendingSave != nil && cache["issue:\(line.id)"]?.line == line
    }

    private static func checkIdleExpiry() async -> [String] {
        let suite = "NuncidSelfTests.Expiry.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["isolated expiry fixture unavailable"] }
        defer { defaults.removePersistentDomain(forName: suite) }
        func launch() -> TicketResolver {
            TicketResolver(lookupForTesting: { _ in nil }, cacheSuiteForTesting: suite)
        }
        let line = TicketLine(key: "SAMPLE-1", state: "open", title: "Test", source: "ppm")
        let key = "issue:\(line.id)"
        let now = Date(timeIntervalSinceReferenceDate: Date.timeIntervalSinceReferenceDate.rounded(.down))
        let old = [key: CacheEntry(line: line, savedAt: now.addingTimeInterval(-901))]
        let mixed = ["issue:ppm:MISS-1": CacheEntry(line: nil, savedAt: now),
                     key: CacheEntry(line: line, savedAt: now),
                     "issue:ppm:OLD-1": CacheEntry(line: nil, savedAt: now.addingTimeInterval(-61))]
        guard let expired = try? JSONEncoder().encode(old),
              let valid = try? JSONEncoder().encode(mixed) else { return ["expiry fixture encoding failed"] }
        let stored = "resolutionCacheV1"
        defaults.set(true, forKey: "keep")
        defaults.set(expired, forKey: stored)
        let stale = launch()
        let deadline = ContinuousClock.now + .seconds(3)
        while await stale.snapshot != nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard await stale.snapshot == nil, defaults.object(forKey: stored) == nil,
              await stale.saves == 0 else { return ["expired cache survived launch without further reads"] }

        defaults.set(valid, forKey: stored)
        let loaded = launch()
        guard let last = await loaded.snapshot?.expiresAt, last == now.addingTimeInterval(900) else {
            return ["snapshot deadline must follow the last usable row"]
        }
        await loaded.retireSnapshot(at: last.addingTimeInterval(-0.1))
        guard defaults.data(forKey: stored) == valid else { return ["a shorter miss discarded a fresh title"] }
        await loaded.retireSnapshot(at: last)
        guard defaults.object(forKey: stored) == nil, await loaded.cache.isEmpty,
              await loaded.snapshot == nil else { return ["last expiry must retire the snapshot"] }

        defaults.set(valid, forKey: stored)
        let changed = launch()
        let other = Data([1, 2, 3])
        defaults.set(other, forKey: stored)
        await changed.retireSnapshot(at: .distantFuture)
        let unreadable = launch()
        guard await unreadable.snapshot == nil, defaults.data(forKey: stored) == other else {
            return ["expiry removed a replacement or unreadable cache"]
        }
        defaults.set(valid, forKey: stored)
        let saving = launch()
        guard await saving.expireDuringSave(line), defaults.data(forKey: stored) == valid,
              await saving.clearCache().value, await saving.snapshot == nil,
              defaults.bool(forKey: "keep") else { return ["retirement raced a save, Forget or a preference"] }
        print("Idle cache expired after its last entry and respected replacement, save and Forget")
        return []
    }

    static func checkCachePersistence() async -> [String] {
        let expiryFailures = await checkIdleExpiry()
        guard expiryFailures.isEmpty else { return expiryFailures }
        let sessionFailures = await checkScreenPause()
        guard sessionFailures.isEmpty else { return sessionFailures }
        let suite = "NuncidSelfTests.Cache.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["isolated cache unavailable"] }
        defer { defaults.removePersistentDomain(forName: suite) }
        let line = TicketLine(key: "SAMPLE-1", state: "open", title: "Synthetic title", source: "ppm")
        let spec = CandidateSpec.issue(tracker: .ppm, key: line.key)
        let resolver = TicketResolver(lookupForTesting: { _ in nil }, cacheSuiteForTesting: suite)
        guard await resolver.syntheticBurst(line) else { return ["cache writes must share a fixed deadline"] }
        await resolver.pendingSave?.value
        guard await resolver.saves == 1, let bytes = defaults.data(forKey: resolver.defaultsKey),
              await resolver.snapshot?.bytes == bytes,
              var entries = try? JSONDecoder().decode([String: CacheEntry].self, from: bytes),
              entries.count == 128, entries["issue:ppm:OLD-1"] == nil else {
            return ["a burst should persist only fresh entries in one cache write"]
        }

        let fresh = TicketLine(key: line.key, state: "open", title: "New result", source: line.source)
        let racing = TicketResolver(lookupForTesting: { _ in fresh }, cacheSuiteForTesting: suite)
        guard await racing.checkClearOrdering(spec, fresh: fresh),
              await racing.clearCache().value, defaults.object(forKey: resolver.defaultsKey) == nil else {
            return ["a lookup or pending write raced Forget"]
        }
        let reopened = TicketResolver(lookupForTesting: { _ in nil }, cacheSuiteForTesting: suite)
        guard await reopened.cache.isEmpty else { return ["reopening after Forget restored old titles"] }

        let oldMiss = "issue:ppm:SAMPLE-2", oldRun = "run:example/sample:3"
        entries[oldMiss] = CacheEntry(line: nil, savedAt: Date().addingTimeInterval(-65))
        entries[oldRun] = CacheEntry(line: line, savedAt: Date().addingTimeInterval(-305))
        let pull = CandidateSpec.pullRequest(number: 7, repo: "example/project")
        let sameNumber = CandidateSpec.pullRequest(number: 7, repo: "example/other")
        let legacy = TicketLine(key: "#7", state: "open", title: "Test", source: "gh", metadata: "Example/Project · @dev")
        let savedAt = Date().addingTimeInterval(-50)
        entries[pull.cacheKey] = CacheEntry(line: legacy, savedAt: savedAt)
        entries[sameNumber.cacheKey] = CacheEntry(line: legacy, savedAt: savedAt)
        let crossed = TicketLine(key: "#8", state: "open", title: "Other", source: "gh", metadata: "example/project",
                                 destination: "https://github.com/example/other/pull/8", identity: "pr:example/project:8")
        entries[crossed.id] = CacheEntry(line: crossed, savedAt: savedAt)
        let differentProfile = CandidateSpec.issue(tracker: .pma, key: line.key)
        entries[differentProfile.cacheKey] = CacheEntry(line: line, savedAt: savedAt)
        entries["issue:ppm:SAMPLE-901"] = CacheEntry(line: line, savedAt: savedAt)
        let forged = TicketLine(key: "ſAMPLE-902", state: "open", title: "Test", source: "ppm")
        entries["issue:ppm:SAMPLE-902"] = CacheEntry(line: forged, savedAt: savedAt)
        entries["issue:ppm:KEY-73"] = CacheEntry(line: nil, savedAt: savedAt)
        let mixed = TicketLine(key: "keY-74", state: "open", title: "Test", source: "ppm")
        entries["issue:ppm:KEY-74"] = CacheEntry(line: mixed, savedAt: savedAt)
        let alias = CandidateSpec.issue(tracker: .ppm, key: "GLINT-42")
        let current = TicketLine(key: "NUNCID-42", state: "open", title: "Test", source: "ppm")
        entries[alias.cacheKey] = CacheEntry(line: current, savedAt: savedAt)
        let miss = CandidateSpec.issue(tracker: .ppm, key: "MISSING-123")
        entries[miss.cacheKey] = CacheEntry(line: nil, savedAt: Date(), problem: .unavailable(.paimos))
        let run = CandidateSpec.workflowRun(id: 7, repo: "example/project")
        let url = "https://github.com/Example/Project/actions/runs/7"
        let validRun = TicketLine(key: "Run 7", state: "success", title: "CI", source: "gh",
                                  metadata: "Example/Project · workflow run", destination: url, identity: run.cacheKey)
        entries[run.cacheKey] = CacheEntry(line: validRun, savedAt: savedAt)
        entries["run:example/other:7"] = CacheEntry(line: validRun, savedAt: savedAt)
        let wrongRun = TicketLine(key: "Run 8", state: "success", title: "CI", source: "gh",
                                  metadata: "example/project", destination: url, identity: "run:example/project:8")
        entries[wrongRun.id] = CacheEntry(line: wrongRun, savedAt: savedAt)
        guard let seeded = try? JSONEncoder().encode(entries) else { return ["cache fixture encoding failed"] }
        defaults.set(seeded, forKey: resolver.defaultsKey)
        actor Requests {
            var sent: [CandidateSpec] = []
            func read(_ spec: CandidateSpec) -> TicketLine? { sent.append(spec); return nil }
        }
        let requests = Requests()
        let loaded = TicketResolver(lookupForTesting: { await requests.read($0) }, cacheSuiteForTesting: suite)
        guard let restored = await loaded.resolveWithExpiry(pull),
              restored.line.id == pull.cacheKey, restored.line.destinationURL?.absoluteString == "https://github.com/example/project/pull/7",
              restored.expiresAt == savedAt.addingTimeInterval(900), crossed.destinationURL == nil,
              await loaded.cache[sameNumber.cacheKey] == nil, await loaded.cache[crossed.id] == nil else {
            return ["reload must preserve a valid legacy PR and discard only crossed repository rows"]
        }
        guard await loaded.cache["issue:ppm:SAMPLE-902"] == nil, await loaded.cache["issue:ppm:KEY-73"] == nil,
              await loaded.resolve(.issue(tracker: .ppm, key: "KEY-74")) == nil,
              let fixed = await loaded.resolveWithExpiry(.issue(tracker: .ppm, key: "KEY-74")),
              fixed.line.id == "ppm:KEY-74", fixed.expiresAt == savedAt.addingTimeInterval(900),
              await requests.sent.isEmpty else { return ["cache mixed up a project identity or renewed an old result"] }
        guard await loaded.cache.count == 132, await loaded.resolve(spec) == line,
              await loaded.resolve(alias) == current, await loaded.resolve(miss) == nil,
              await loaded.resolveManual(miss).problem == nil,
              let restoredRun = await loaded.resolveWithExpiry(run), restoredRun.line == validRun,
              restoredRun.expiresAt == savedAt.addingTimeInterval(300), validRun.destinationURL?.absoluteString == url.lowercased(),
              wrongRun.destinationURL == nil, await loaded.cache[wrongRun.id] == nil,
              await loaded.cache["run:example/other:7"] == nil, await loaded.cache["issue:ppm:SAMPLE-901"] == nil,
              await requests.sent.isEmpty else {
            return ["only correctly scoped hits and fresh misses should survive offline with their original expiry"]
        }
        guard await loaded.resolve(differentProfile) == nil, await requests.sent == [differentProfile] else {
            return ["a crossed ticket must be discarded and retried only on the requested profile"]
        }
        guard let saved = entries[spec.cacheKey]?.savedAt,
              let hit = await loaded.resolveWithExpiry(spec), hit.expiresAt == saved.addingTimeInterval(900) else {
            return ["a cached match must preserve the original expiry"]
        }
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let active = TicketLine(key: "run", state: "in-progress", title: "Test", source: "gh")
        let checks: [(String, TicketLine, TimeInterval)] = [
            (spec.cacheKey, line, 900), ("pr:example/sample:4", line, 900),
            (oldRun, active, 30), (oldRun, line, 300)
        ]
        for (key, value, seconds) in checks {
            let entry = CacheEntry(line: value, savedAt: start)
            let expiry = start.addingTimeInterval(seconds)
            guard entry.expiresAt(key: key) == expiry,
                  entry.isFresh(key: key, at: expiry.addingTimeInterval(-0.1)),
                  !entry.isFresh(key: key, at: expiry) else { return ["incorrect card expiry for " + key] }
        }
        _ = await loaded.resolve(.issue(tracker: .ppm, key: "SAMPLE-2"))
        guard let pending = await loaded.pendingSave else { return ["expected a pending miss save"] }
        _ = await loaded.clearCache().value
        await pending.value
        guard defaults.data(forKey: resolver.defaultsKey) == nil, await loaded.cache.isEmpty else {
            return ["pending save restored a cleared cache"]
        }

        let (started, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let blocked = TicketResolver(lookupForTesting: { _ in
            signal.finish()
            for await _ in gate {}
            return line
        }, cacheSuiteForTesting: suite)
        let lookup = Task { await blocked.resolve(spec) }
        for await _ in started {}
        _ = await blocked.clearCache().value
        release.finish()
        guard await lookup.value == nil, await blocked.pendingSave == nil, await blocked.cache.isEmpty,
              defaults.data(forKey: resolver.defaultsKey) == nil else { return ["late lookup restored cleared titles"] }
        guard await blocked.resolve(spec) == line else { return ["clear must allow a new lookup for the same key"] }
        _ = await blocked.clearCache().value
        return []
    }
#endif

    private static func findExecutable(named name: String) -> URL? {
#if DEBUG
        // The resolver also searches absolute paths outside a preview's HOME.
        guard !AutomatedWindowProbe.active else { return nil }
#endif
        return ToolLookup.url(named: name)
    }

    private static func excerpt(_ raw: String?, limit: Int = 280) -> String {
        guard let raw else { return "" }
        var text = ""
        text.reserveCapacity(min(limit + 1, raw.utf8.count))
        var space = false
        var appended = 0
        for character in raw {
            if character.isWhitespace {
                space = !text.isEmpty
                continue
            }
            if space {
                text.append(" ")
                appended += 1
                space = false
            }
            text.append(character)
            appended += 1
            // Folding whitespace can join a combining mark to the new space.
            // Count actual graphemes only when the prefix might be full.
            if appended > limit {
                appended = text.count
                if appended > limit {
                    return String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                }
            }
        }
        return text
    }

    static func checkPipeCompletion() -> Bool {
        let pipe = Pipe()
        let input = pipe.fileHandleForReading
        let buffer = ProcessOutputBuffer(limit: 5)
        pipe.fileHandleForWriting.write(Data("ab".utf8))
        buffer.receive(input)
        pipe.fileHandleForWriting.write(Data("cdef".utf8))
        // Leave the writer open as if another helper had inherited it.
        let bytes = buffer.finish(input, drain: true)
        buffer.receive(input) // A callback queued before close must be harmless.
        return bytes == Data("abcde".utf8)
    }

    static func runProcessForTesting(_ executable: URL, _ arguments: [String],
                                     timeout: TimeInterval = ProcessExecutionPolicy.timeout) async -> Data? {
        try? await run(executable, arguments, timeout: timeout)
    }

    /// Paimos authorization can wait for a route change. Check the original
    /// screen session inside the authorized region, immediately before launch.
    /// Typed input and project discovery do not depend on a display.
    private static func start(_ request: PaimosRead?, screenRead: ScreenSession.Read?,
                              launch: () throws -> Void) throws {
        func checkedLaunch() throws {
            guard screenRead?.current != false else { throw CancellationError() }
            try Task.checkCancellation()
            try launch()
        }
        if let request {
            guard try request.performIfAllowed(checkedLaunch) else { throw CancellationError() }
        } else { try checkedLaunch() }
    }

    enum ReadFailure: Error { case oversized, interrupted, timedOut, unverified }
    static let recordByteLimit = 4 * 1024 * 1024
    static let projectByteLimit = 16 * 1024 * 1024

    private static func run(_ executable: URL, _ arguments: [String] = [], screenRead: ScreenSession.Read? = nil,
                            paimos: PaimosRead? = nil, gitHub: GitHubRead.Request? = nil,
                            timeout: TimeInterval = ProcessExecutionPolicy.timeout) async throws -> Data? {
        try Task.checkCancellation()
        let process = Process()
        let stdout = Pipe()
        let byteLimit: Int
        if case .projects? = paimos { byteLimit = projectByteLimit }
        else { byteLimit = recordByteLimit }
        // One sentinel byte distinguishes an exact fit from a possibly valid
        // JSON prefix. Never decode or cache a partial command response.
        let output = ProcessOutputBuffer(limit: byteLimit + 1)
        process.executableURL = executable
        if let gitHub {
            gitHub.configure(process)
        } else { process.arguments = paimos?.arguments ?? arguments }
        if paimos != nil {
            // An inherited process override must never send every named instance
            // to one URL or reuse one credential across namespaces.
            var environment = ProcessInfo.processInfo.environment
            for name in ["PAIMOS_URL", "PAIMOS_API_KEY", "PPM_URL", "PPMAPIKEY"] { environment.removeValue(forKey: name) }
            process.environment = environment
        }
        let observation = DeveloperObservation()
        let diagnostics = observation == nil ? nil : LookupFailure.Tool(rawValue: executable.lastPathComponent)
        let stderr = diagnostics.map { _ in Pipe() }
        let errorOutput = ProcessOutputBuffer(limit: LookupFailure.byteLimit)
        process.standardOutput = stdout
        if let stderr {
            process.standardError = stderr
            stderr.fileHandleForReading.readabilityHandler = { errorOutput.receive($0) }
        } else {
            process.standardError = FileHandle.nullDevice
        }
        stdout.fileHandleForReading.readabilityHandler = { output.receive($0) }
        let exit: ProcessExecutionPolicy.Exit
        do {
            exit = try await ProcessExecutionPolicy.run(process, timeout: timeout) {
                try start(paimos, screenRead: screenRead) { try process.run() }
            }
        } catch {
            _ = output.finish(stdout.fileHandleForReading, drain: false)
            if let stderr { _ = errorOutput.finish(stderr.fileHandleForReading, drain: false) }
            if error is CancellationError { throw error }
            return nil
        }
        let result = output.finish(stdout.fileHandleForReading, drain: exit.succeeded)
        if let diagnostics, let stderr, let observation {
            let bytes = errorOutput.finish(stderr.fileHandleForReading,
                                           drain: !exit.succeeded && !exit.timedOut && !exit.signalled && !Task.isCancelled)
            if !exit.succeeded && !Task.isCancelled {
                let failure = LookupFailure(tool: diagnostics, status: process.terminationStatus,
                                            signalled: exit.signalled, timedOut: exit.timedOut, stderr: bytes)
                Task { @MainActor in DeveloperLog.shared.recordError(failure, observed: observation) }
            }
        }
        // Even a failed command can write more than the limit. Keep its
        // existing failure classification, without remembering a miss.
        if result.count > byteLimit {
            throw exit.succeeded && !Task.isCancelled ? ReadFailure.oversized : .interrupted
        }
        if exit.timedOut && !Task.isCancelled { throw ReadFailure.timedOut }
        return exit.succeeded && !Task.isCancelled ? result : nil
    }
}
