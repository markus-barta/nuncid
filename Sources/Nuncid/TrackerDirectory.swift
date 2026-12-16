import Foundation
import os

extension Notification.Name {
    static let nuncidProjectsRefreshed = Notification.Name("nuncidProjectsRefreshed")
}

struct TrackerConnection: Codable, Equatable, Identifiable, Sendable {
    let tracker: Tracker
    /// The first endpoint opens tickets; all endpoints recognize browser links.
    /// Authentication and API routing belong to the local paimos profile.
    let endpoints: [String]
    var id: String { tracker.rawValue }

    static let defaults: [TrackerConnection] = [
        .init(tracker: .ppm, endpoints: ["https://aeon.barta.cm", "https://pm.barta.cm"]),
        .init(tracker: .pma, endpoints: ["https://pm.augmentoring.com", "https://paimos.agm.ng"])
    ]

    private static let legacyDefaults: [Tracker: String] = [
        .ppm: "https://pm.barta.cm", .pma: "https://paimos.agm.ng"
    ]

    private enum CodingKeys: String, CodingKey { case tracker, endpoints, webURL }

    init(tracker: Tracker, endpoints: [String]) {
        self.tracker = tracker
        self.endpoints = endpoints
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tracker = try values.decode(Tracker.self, forKey: .tracker)
        if values.contains(.endpoints) {
            endpoints = try values.decode([String].self, forKey: .endpoints)
        } else {
            let legacyURL = try values.decode(String.self, forKey: .webURL)
            endpoints = legacyURL.isEmpty ? [] : [legacyURL]
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(tracker, forKey: .tracker)
        try values.encode(endpoints, forKey: .endpoints)
    }

    /// Exact old defaults only. Custom URLs and intentionally empty lists survive.
    func migratingLegacyDefault() -> Self {
        guard let legacy = Self.legacyDefaults[tracker], endpoints == [legacy] else { return self }
        return Self.defaults.first { $0.tracker == tracker } ?? self
    }

    static func validated(name: String, endpoints: [String]) -> TrackerConnection? {
        guard let tracker = Tracker(rawValue: name.trimmingCharacters(in: .whitespacesAndNewlines)),
              tracker.rawValue.lowercased() != "gh" else { return nil }
        let validated = endpoints.compactMap(validatedEndpoint)
        guard validated.count == endpoints.count else { return nil }
        return .init(tracker: tracker, endpoints: validated)
    }

    static func validatedEndpoint(_ endpoint: String) -> String? {
        let value = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: value), url.scheme == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, url.url != nil else { return nil }
        return value.hasSuffix("/") ? String(value.dropLast()) : value
    }

    // Compare new aliases only. Keep the encoded path intact apart from
    // trailing slashes, which destination(key:) strips before appending a key.
    private static func browserAddress(_ endpoint: String) -> String? {
        guard Self.validatedEndpoint(endpoint) != nil, var url = URLComponents(string: endpoint) else { return nil }
        if url.port == 443 { url.port = nil }
        // A scoped IPv6 address may include a case-sensitive interface name.
        if let host = url.encodedHost, !host.contains("%") {
            url.encodedHost = host.lowercased()
        }
        let path = url.percentEncodedPath
        url.percentEncodedPath = path.lastIndex(where: { $0 != "/" }).map { String(path[...$0]) } ?? ""
        return url.string
    }

    func addingEndpoint(_ endpoint: String) -> Self? {
        guard let value = Self.validatedEndpoint(endpoint), let address = Self.browserAddress(value),
              !endpoints.contains(where: { Self.browserAddress($0) == address }) else { return nil }
        return .init(tracker: tracker, endpoints: endpoints + [value])
    }

    func removingEndpoint(at index: Int) -> Self {
        guard endpoints.indices.contains(index) else { return self }
        var updated = endpoints
        updated.remove(at: index)
        return .init(tracker: tracker, endpoints: updated)
    }

    func makingPrimary(at index: Int) -> Self {
        guard endpoints.indices.contains(index) else { return self }
        var updated = endpoints
        updated.insert(updated.remove(at: index), at: 0)
        return .init(tracker: tracker, endpoints: updated)
    }

    func destination(key: String) -> String? {
        let parts = key.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let segmentCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let endpoint = endpoints.first, Self.validatedEndpoint(endpoint) != nil,
              parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              let project = String(parts[0]).addingPercentEncoding(withAllowedCharacters: segmentCharacters),
              let issue = key.addingPercentEncoding(withAllowedCharacters: segmentCharacters),
              var url = URLComponents(string: endpoint) else { return nil }
        while url.percentEncodedPath.hasSuffix("/") { url.percentEncodedPath.removeLast() }
        url.percentEncodedPath += "/p/\(project)/\(issue)"
        return url.url?.absoluteString
    }
}

/// Synchronous snapshots keep OCR planning deterministic; only the refresh actor
/// performs reads. No credential or OCR content is stored in the directory.
final class TrackerDirectory: @unchecked Sendable {
    static let shared = TrackerDirectory(persists: !CommandLine.arguments.contains { $0.hasSuffix("self-test") })
    // Only declared project renames share routing. Search terms and server
    // replies cannot add aliases or rewrite saved ticket keys.
    private static let renamedProjects = ["GLINT": "NUNCID"]

    static func routingKey(for project: String) -> String {
        renamedProjects[project] ?? project
    }

    private let lock = NSLock()
    // Launches may overlap each other. Route changes are barriers, so a
    // profile cannot disappear between authorization and Process.run().
    // Enter this queue before the catalog lock, never in the other order.
    private let launches = DispatchQueue(label: "Nuncid.trackerLaunches", attributes: .concurrent)

    private func changeRoutes<T>(_ change: () -> T) -> T {
        launches.sync(flags: .barrier) { lock.withLock(change) }
    }
    /// Rebuild only when the configuration or project list changes. Readers
    /// see owners and instance order from the same directory revision.
    private struct Catalog {
        let identity = CatalogIdentity()
        let connections: [TrackerConnection]
        let enabled: [Tracker]
        let projects: [ProjectDescriptor]
        let routes: [String: [Tracker]]
        let screenKeys: ScreenProjectKeys?
        var projectIndex: ProjectMatcher.Index?
        // Set only for bytes known to represent this entire active list.
        var savedProjects: Data?

        init(connections: [TrackerConnection], projects: [ProjectDescriptor]) {
            self.connections = connections
            let order = connections.map(\.tracker)
            enabled = order
            let active = Set(order)
            self.projects = projects.filter { active.contains($0.tracker) && $0.key.containsOnlyASCII }
            var owners: [String: Set<Tracker>] = [:]
            for project in self.projects { owners[project.key, default: []].insert(project.tracker) }
            routes = owners.mapValues { verified in order.filter(verified.contains) }
            screenKeys = ScreenProjectKeys(routes.keys)
        }
    }

    // One retained identity per immutable set of ranking and routing
    // inputs. A preview need not retain the project list or search index.
    fileprivate final class CatalogIdentity: Sendable {}

    struct Configuration: Equatable, Sendable {
        let connections: [TrackerConnection]
        let revision: UInt64
    }

    private var revision: UInt64 = 0
    var configuration: Configuration {
        lock.withLock { Configuration(connections: catalog.connections, revision: revision) }
    }
    private var catalog: Catalog
    private let persists: Bool
    private let defaults: UserDefaults
    private static let connectionsKey = "trackerConnectionsV2"
    private static let projectsKey = "trackerProjectsV1"
    private static let migrationKey = "trackerEndpointsMigratedV1"

    init(connections: [TrackerConnection]? = nil, projects: [ProjectDescriptor]? = nil, persists: Bool = true,
         defaults: UserDefaults = .standard) {
        self.persists = persists
        self.defaults = defaults
        let connections = connections ?? Self.loadConnections(defaults: defaults, persist: persists)
        if projects == nil, let saved = defaults.data(forKey: Self.projectsKey),
           let decoded = try? JSONDecoder().decode([ProjectDescriptor].self, from: saved) {
            catalog = Catalog(connections: connections, projects: decoded)
            if persists, catalog.projects.count == decoded.count { catalog.savedProjects = saved }
        } else {
            catalog = Catalog(connections: connections, projects: projects ?? [])
        }
    }

    private static func loadConnections(defaults: UserDefaults, persist: Bool) -> [TrackerConnection] {
        // Only a missing key permits fallback. A typed read also returns
        // nil for an incompatible value and could resurrect removed profiles.
        func decode(_ value: Any) -> [TrackerConnection]? {
            guard let data = value as? Data else { return nil }
            return try? JSONDecoder().decode([TrackerConnection].self, from: data)
        }
        if let saved = defaults.object(forKey: connectionsKey) { return decode(saved) ?? [] }
        let connections: [TrackerConnection]
        if let legacy = defaults.object(forKey: "trackerConnectionsV1") {
            guard let decoded = decode(legacy) else { return [] }
            connections = defaults.bool(forKey: migrationKey) ? decoded : decoded.map { $0.migratingLegacyDefault() }
        } else {
            connections = TrackerConnection.defaults
        }
        if persist, let saved = try? JSONEncoder().encode(connections) {
            // Leave V1 untouched as a rollback copy; subsequent launches prefer V2.
            defaults.set(saved, forKey: connectionsKey)
            defaults.set(true, forKey: migrationKey)
        }
        return connections
    }

    var connections: [TrackerConnection] { lock.withLock { catalog.connections } }
    var projects: [ProjectDescriptor] { lock.withLock { catalog.projects } }
    var screenKeys: ScreenProjectKeys? { lock.withLock { catalog.screenKeys } }

    /// Build lazily, outside the route lock. A concurrent catalog refresh
    /// must never install the old index in the new snapshot.
    var projectIndex: ProjectMatcher.Index { projectIndex(for: lock.withLock { catalog }) }

    private func projectIndex(for snapshot: Catalog) -> ProjectMatcher.Index {
        let locale = Locale.current
        if let index = snapshot.projectIndex, index.locale == locale { return index }
        let index = ProjectMatcher.Index(ProjectDescriptor.selectable(from: snapshot.projects), locale: locale)
        lock.withLock {
            if catalog.identity === snapshot.identity { catalog.projectIndex = index }
        }
        return index
    }

    /// Capture the ranked key and its possible destinations together. A
    /// routine refresh with the same winner and owners preserves intent.
    struct ProjectPreview: Equatable {
        let query: String
        let current: String
        let key: String
        let canApplyAutomatically: Bool
        let owners: [Tracker]
        let connections: [TrackerConnection]

        fileprivate let source: CatalogIdentity
        fileprivate let locale: Locale

        let conflictingRename: String?

        // Reloading an equivalent list must not force another confirmation.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.query == rhs.query && lhs.current == rhs.current && lhs.key == rhs.key &&
                lhs.canApplyAutomatically == rhs.canApplyAutomatically && lhs.conflictingRename == rhs.conflictingRename &&
                lhs.owners == rhs.owners && lhs.connections == rhs.connections
        }

        func isCurrent(in directory: TrackerDirectory) -> Bool {
            // Reuse only the ranking. IssueAccess still checks authorization
            // and the live route at every read, launch and cache update.
            if locale == Locale.current, directory.lock.withLock({ directory.catalog.identity === source }) {
                return true
            }
            return directory.preview(for: query, current: current) == self
        }
    }

    func preview(for query: String, current: String) -> ProjectPreview? {
        let snapshot = lock.withLock { catalog }
        let index = projectIndex(for: snapshot)
        guard let match = index.suggestion(for: query, current: current) else { return nil }
        let key = match.project.key
        let conflict = Self.conflictingRename(query, winner: key, locale: index.locale)
        return ProjectPreview(query: query, current: current, key: key,
                              canApplyAutomatically: match.canApplyAutomatically && conflict == nil,
                              owners: snapshot.routes[key] ?? [], connections: snapshot.connections,
                              source: snapshot.identity, locale: index.locale, conflictingRename: conflict)
    }

    // Use the same search spelling as ranking, including spaces and accents.
    // It may require Return, never authorize a destination. Keys with digits
    // use literal matching instead of the normalized search index.
    private static func conflictingRename(_ query: String, winner: String, locale: Locale) -> String? {
        guard !query.contains(where: \.isNumber) else { return nil }
        let typed = ProjectMatcher.normalize(query, locale: locale).uppercased()
        guard renamedProjects[typed] != nil || renamedProjects.values.contains(typed),
              routingKey(for: typed) != winner else { return nil }
        return typed
    }

    func replace(connections: [TrackerConnection], projects: [ProjectDescriptor], persist: Bool = true) {
        let replacement = Catalog(connections: connections, projects: projects)
        changeRoutes {
            if catalog.connections != connections { revision += 1 }
            catalog = replacement
            if persist && persists {
                defaults.set(try? JSONEncoder().encode(connections), forKey: Self.connectionsKey)
                saveProjects()
            }
        }
    }

    /// The caller captured this revision before scheduling the refresh.
    /// Serialize only the final check and launch with profile changes.
    func startProjectRead(_ tracker: Tracker, revision expected: UInt64,
                          _ launch: () throws -> Void) rethrows -> Bool {
        try launches.sync {
            guard lock.withLock({ revision == expected && catalog.enabled.contains(tracker) }) else { return false }
            try launch()
            return true
        }
    }

    /// One dispatch attempt. A route refused while waiting is not a cache
    /// miss, even if a later refresh restores the original project.
    struct IssueAccess: Sendable {
        enum Origin { case screen, manual, number, continuation, explicit }
        private let origin: Origin
        private let directory: TrackerDirectory
        private let revision: UInt64
        private let preview: ProjectPreview?
        private let refused = OSAllocatedUnfairLock(initialState: false)

        init(_ origin: Origin, directory: TrackerDirectory = .shared,
             revision: UInt64? = nil, preview: ProjectPreview? = nil) {
            self.origin = origin
            self.directory = directory
            self.revision = revision ?? directory.configuration.revision
            self.preview = preview
        }

        func permits(_ spec: CandidateSpec) -> Bool { performIfAllowed(spec) {} }

        func startRead(_ spec: CandidateSpec, _ launch: () throws -> Void) rethrows -> Bool {
            try directory.launches.sync {
                guard permits(spec) else { return false }
                try launch()
                return true
            }
        }

        // Cache updates are atomic with the route check. Process launch uses
        // startRead so it never holds the catalog lock.
        func performIfAllowed(_ spec: CandidateSpec, _ action: () throws -> Void) rethrows -> Bool {
            guard case let .issue(tracker, key) = spec else { try action(); return true }
            // Ranking can be expensive. Compute it outside the lock, then
            // ensure the catalog used for it still holds at dispatch.
            let rankedProjects = preview == nil ? nil : directory.projects
            if let preview, !preview.isCurrent(in: directory) {
                refused.withLock { $0 = true }
                return false
            }
            let project = String(key.prefix { $0 != "-" })
            return try directory.lock.withLock {
                let current = directory.catalog
                let owners = current.routes[TrackerDirectory.routingKey(for: project)] ?? []
                let allowed: Bool
                switch origin {
                case .explicit: allowed = current.enabled.contains(tracker)
                case .continuation: allowed = directory.revision == revision && current.enabled.contains(tracker)
                case .screen: allowed = directory.revision == revision && owners.contains(tracker)
                case .number: allowed = directory.revision == revision && owners == [tracker]
                case .manual:
                    allowed = directory.revision == revision && (owners.isEmpty ? current.enabled : owners) == [tracker]
                }
                guard allowed, !refused.withLock({ $0 }),
                      rankedProjects.map({ $0 == current.projects }) != false else {
                    refused.withLock { $0 = true }
                    return false
                }
                try action()
                return true
            }
        }
    }

    enum ManualRoute: Equatable {
        case unavailable
        case direct(Tracker)
        case choose([Tracker], verified: Bool)
    }

    /// A number may continue the visible result's project and tracker. A
    /// remembered preference or a fuzzy match is never consent to pick an owner.
    func manualRoute(for project: String, continuing tracker: Tracker? = nil,
                     previousTracker previous: Tracker? = nil, confirmOwner: Bool = false,
                     requireOwner: Bool = false) -> ManualRoute {
        guard project.containsOnlyASCII else { return .unavailable }
        let key = project.uppercased()
        return lock.withLock {
            let owners = catalog.routes[Self.routingKey(for: key)] ?? []
            // The currently displayed, verified ticket can be newer than
            // discovery. Never silently redirect its next number elsewhere.
            if let tracker, catalog.enabled.contains(tracker) { return .direct(tracker) }
            let options = owners.isEmpty ? catalog.enabled : owners
            guard let only = options.first else { return .unavailable }
            if options.count == 1, !confirmOwner, !requireOwner || !owners.isEmpty,
               previous == nil || previous == only { return .direct(only) }
            return .choose(options, verified: !owners.isEmpty)
        }
    }

    func routes(for project: String, preferred: Tracker? = nil) -> [Tracker] {
        guard project.containsOnlyASCII else { return [] }
        let key = project.uppercased()
        let canonical = Self.routingKey(for: key)
        let routes = lock.withLock { catalog.routes[canonical] ?? [] }
        guard let preferred, routes.count > 1, routes.contains(preferred) else { return routes }
        return routes.filter { $0 == preferred } + routes.filter { $0 != preferred }
    }

    func commit(projects: [ProjectDescriptor], ifConnections connections: [TrackerConnection],
                revision expected: UInt64? = nil) -> Bool {
        let previous = lock.withLock { catalog }
        guard previous.connections == connections else { return false }
        let next = previous.projects == projects ? previous : Catalog(connections: connections, projects: projects)
        return changeRoutes {
            guard catalog.connections == connections, expected == nil || expected == revision else { return false }
            // Keep any index prepared while we were comparing the incoming list.
            if catalog.projects != next.projects { catalog = next }
            if persists { saveProjects() }
            return true
        }
    }

    /// Called under the catalog lock. Even an identical refresh must repair
    /// absent or damaged storage, and must not keep rows from removed profiles.
    private func saveProjects() {
        if let saved = catalog.savedProjects, defaults.data(forKey: Self.projectsKey) == saved { return }
        guard let data = try? JSONEncoder().encode(catalog.projects) else { return }
        defaults.set(data, forKey: Self.projectsKey)
        catalog.savedProjects = data
    }

#if DEBUG
    var hasPreparedProjectIndex: Bool { lock.withLock { catalog.projectIndex != nil } }
#endif

    func tracker(forHost host: String) -> Tracker? {
        tracker(forBaseURL: "https://" + host)
    }

    func tracker(forBaseURL base: String) -> Tracker? {
        let matches = Self.matchingConnections(forBaseURL: base, in: connections)
        return matches.count == 1 ? matches[0].tracker : nil
    }

    /// Check the exact same addresses in Settings and during lookup.
    /// Multiple aliases on a single profile still count as one match.
    static func matchingConnections(forBaseURL base: String, in connections: [TrackerConnection]) -> [TrackerConnection] {
        guard let target = URLComponents(string: base), target.scheme?.lowercased() == "https",
              target.host?.isEmpty == false, target.user == nil, target.password == nil,
              target.query == nil, target.fragment == nil else { return [] }
        return connections.filter { connection in
            connection.endpoints.contains { endpoint in
                guard let url = URLComponents(string: endpoint), url.scheme == "https",
                      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
                return url.host?.lowercased() == target.host?.lowercased() && (url.port ?? 443) == (target.port ?? 443)
                    && url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == target.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
        }
    }
}

actor TrackerDiscovery {
    // A project list can be 16 MiB. Share the cap across revisions and
    // reserve the separate lookup budget for known ticket destinations.
    static let projectBudget = TrackerReadBudget { 3 }
    static let shared = TrackerDiscovery(directory: .shared, read: { tracker, revision in
        guard !CommandLine.arguments.contains(where: { $0.hasSuffix("self-test") || $0.contains("capture-probe") }) else { return nil }
        return try await TicketResolver.readPaimos(.projects(tracker, directory: .shared, revision: revision))
    })
    private typealias Configuration = TrackerDirectory.Configuration
    private typealias Instant = ContinuousClock.Instant
    private var lastRefresh: (at: Instant, config: Configuration, summary: String, complete: Bool)?
    private var inFlight: (id: UUID, config: Configuration, task: Task<String, Never>)?
    private struct Miss {
        let key: String
        let checked: Instant
    }
    static let missLimit = 128
    private var misses: [Miss] = [] // least recently used first
    private let directory: TrackerDirectory
    private let now: @Sendable () -> Instant
    private let read: @Sendable (Tracker, UInt64) async throws -> Data?

    init(directory: TrackerDirectory, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         read: @escaping @Sendable (Tracker) async throws -> Data?) {
        self.init(directory: directory, now: now, read: { tracker, _ in try await read(tracker) })
    }

    private init(directory: TrackerDirectory, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                 read: @escaping @Sendable (Tracker, UInt64) async throws -> Data?) {
        self.directory = directory
        self.now = now
        self.read = read
    }

    func refreshUnknownProjects(_ keys: Set<String>) async {
        guard !keys.isEmpty, !Task.isCancelled else { return }
        let config = directory.configuration
        if lastRefresh?.config != config { misses.removeAll() }
        let instant = now()
        misses.removeAll { instant - $0.checked >= .seconds(300) }
        var missing = keys.filter { directory.routes(for: $0).isEmpty }
        guard !missing.isEmpty else { return }
        // Touch a repeated miss without extending its lifetime.
        let hits = misses.filter { missing.contains($0.key) }
        if !hits.isEmpty {
            misses.removeAll { missing.contains($0.key) }
            misses += hits
            missing.subtract(hits.map(\.key))
        }
        guard !missing.isEmpty else { return }
        _ = await refresh(.unknown, config: config)
        guard !Task.isCancelled, let lastRefresh, lastRefresh.complete,
              lastRefresh.config == config, directory.configuration == config else { return }
        for key in missing where directory.routes(for: key).isEmpty {
            // Multiple tiles can finish the same shared read together.
            misses.removeAll { $0.key == key }
            misses.append(Miss(key: key, checked: lastRefresh.at))
            if misses.count > Self.missLimit { misses.removeFirst() }
        }
    }

    /// Failed instances keep their last successful directory for offline use.
    func refresh(force: Bool = false) async -> String {
        await refresh(force ? .explicit : .ordinary, config: directory.configuration)
    }

    private enum Request { case ordinary, unknown, explicit }

    private func refresh(_ request: Request, config: Configuration) async -> String {
        guard config == directory.configuration else { return interruptedRefresh(config) }
        if request == .explicit || lastRefresh?.config != config { misses.removeAll() }
        if let flight = inFlight, flight.config == config {
            let result = await flight.task.value
            if inFlight?.id == flight.id { inFlight = nil }
            return result
        }
        if request != .explicit, let lastRefresh, lastRefresh.config == config {
            // A new key needs no second copy of the list we just fetched.
            // Failed lists become retryable on demand, without a retry timer.
            let lifetime: Duration = request == .ordinary && lastRefresh.complete ? .seconds(300) : .seconds(30)
            if now() - lastRefresh.at < lifetime { return lastRefresh.summary }
        }
        let id = UUID()
        // One caller leaving does not cancel a shared refresh. A newer
        // configuration, however, makes every old reply unusable.
        inFlight?.task.cancel()
        let task = Task { await self.performRefresh(config: config) }
        inFlight = (id, config, task)
        let result = await task.value
        if inFlight?.id == id { inFlight = nil }
        return result
    }

    private func interruptedRefresh(_ config: Configuration) -> String {
        let active = Set(directory.connections.map(\.tracker))
        if config.connections.contains(where: { !active.contains($0.tracker) }) {
            return "Profile removed. Refresh again to check the remaining profiles."
        }
        return "Instances changed; refresh again."
    }

    private func performRefresh(config: Configuration) async -> String {
        guard directory.configuration == config else { return interruptedRefresh(config) }
        let connections = config.connections
        let previous = directory.projects
        var failures: [String] = []
        let read = self.read
        let directory = self.directory
        let foundByTracker = await withTaskGroup(of: (Tracker, ProjectList).self) { group in
            for connection in connections {
                group.addTask {
                    let tracker = connection.tracker
                    guard await Self.projectBudget.acquire() else { return (tracker, .unavailable) }
                    defer { Task { await Self.projectBudget.release() } }
                    // Launch still revalidates the profile atomically. Skip
                    // obsolete queued work before even preparing the command.
                    guard !Task.isCancelled, directory.configuration.revision == config.revision else {
                        return (tracker, .unavailable)
                    }
                    do {
                        let data = try await read(tracker, config.revision)
                        try Task.checkCancellation()
                        return (tracker, Self.decodeProjects(data, tracker: tracker))
                    } catch TicketResolver.ReadFailure.oversized {
                        return (tracker, .oversized)
                    } catch {
                        return (tracker, .unavailable)
                    }
                }
            }
            var found: [Tracker: ProjectList] = [:]
            for await (tracker, result) in group { found[tracker] = result }
            return found
        }
        // A failed profile keeps its place. Moving it to the front changes
        // tied suggestions and project arrows even when every row is identical.
        var projects: [ProjectDescriptor] = []
        var included = Set<Tracker>()
        lazy var cached = Dictionary(grouping: previous, by: \.tracker)
        for connection in connections {
            let first = included.insert(connection.tracker).inserted
            switch foundByTracker[connection.tracker] ?? .unavailable {
            case .projects(let found):
                if first { projects.append(contentsOf: found) }
                continue
            case .unavailable: failures.append("Could not read \(connection.id). Check your local paimos sign-in.")
            case .oversized: failures.append("Project list from \(connection.id) is too large (over \(TicketResolver.projectByteLimit / 1_048_576) MiB).")
            case .malformed: failures.append("Invalid project list from \(connection.id).")
            case .unsupported: failures.append("No supported project keys in \(connection.id).")
            }
            if first { projects.append(contentsOf: cached[connection.tracker] ?? []) }
        }
        // A settings edit during a read must not resurrect removed instances.
        guard directory.commit(projects: projects, ifConnections: connections, revision: config.revision) else {
            return interruptedRefresh(config)
        }
        NotificationCenter.default.post(name: .nuncidProjectsRefreshed, object: nil)
        let count = projects.count == 1 ? "1 project" : "\(projects.count) projects"
        let status: String
        switch connections.count {
        case 0: status = "No profiles selected."
        case 1: status = failures.isEmpty ? "\(count) available. Profile refreshed." : "\(count) available."
        default: status = "\(count) available · \(connections.count - failures.count) of \(connections.count) profiles refreshed."
        }
        let summary = ([status] + failures).joined(separator: " ")
        if failures.isEmpty {
            misses.removeAll { !directory.routes(for: $0.key).isEmpty }
        } else {
            misses.removeAll()
        }
        lastRefresh = (now(), config, summary, failures.isEmpty)
        return summary
    }

    enum ProjectList {
        case projects([ProjectDescriptor]), unavailable, malformed, unsupported, oversized
    }

    static func decodeProjects(_ data: Data?, tracker: Tracker) -> ProjectList {
        guard let data else { return .unavailable }
        guard let values = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return .malformed }
        var seen = Set<String>()
        var projects: [ProjectDescriptor] = []
        for project in values {
            // A missing key breaks the response contract. Well-formed strings
            // outside the parser's supported grammar can coexist with usable keys.
            guard let rawKey = project["key"] as? String,
                  !rawKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .malformed }
            guard rawKey.range(of: #"\A[A-Za-z][A-Za-z0-9]{1,11}\z"#, options: .regularExpression) != nil else { continue }
            let key = rawKey.uppercased()
            guard seen.insert(key).inserted else { continue }
            let hints = ProjectDescriptor.presentationHints.first { $0.key == key }
            let name = String((project["name"] as? String ?? key).prefix(200))
            projects.append(ProjectDescriptor(key: key, name: name, aliases: hints?.aliases ?? [], tracker: tracker))
        }
        // Only a genuinely empty list may clear a previously usable catalog.
        if projects.isEmpty && !values.isEmpty { return .unsupported }
        return .projects(projects.sorted { $0.key < $1.key })
    }
}
