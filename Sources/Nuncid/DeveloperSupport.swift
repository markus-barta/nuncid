import Foundation

enum DeveloperMode {
    static let key = "developer.enabled"
    static func enabled(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: key) }
}

enum UpdateSchedule {
    static func visible(developerMode: Bool) -> [UpdateCheckCadence] {
        developerMode ? [.weekly, .daily, .hourly, .developing] : [.weekly, .daily]
    }

    static func afterDisablingDeveloper(_ cadence: UpdateCheckCadence) -> UpdateCheckCadence {
        cadence.isTestingOnly ? .daily : cadence
    }
}

enum DeveloperLogPolicy {
    static func decision(token: String, reason: String, used: Bool) -> String {
        "\(token) · \(used ? "used" : "dropped") · \(reason)"
    }
}

/// Tool output is untrusted. Only a fixed classification and process facts
/// can cross into the Developer UI, even for an unfamiliar error format.
struct LookupFailure: Equatable, Sendable {
    enum Tool: String, Sendable {
        case paimos, gh
        var unavailableMessage: String { "Can’t find \(rawValue)" }
    }
    enum Reason: String, Sendable {
        case timeout = "Lookup timed out. Try again."
        case signal = "The lookup process stopped unexpectedly."
        case rateLimit = "Request limit reached. Try again later."
        case signIn = "Check your local sign-in."
        case denied = "Check your access to this project or repository."
        case offline = "Check your network connection."
        case missing = "Reference unavailable. Check its ID and your access."
        case other = "Lookup failed. Check the local tool and your access."
    }

    static let byteLimit = 4_096
    let tool: Tool
    let reason: Reason
    let status: Int32
    let signalled: Bool

    init(tool: Tool, status: Int32, signalled: Bool, timedOut: Bool, stderr: Data) {
        self.tool = tool
        self.status = status
        self.signalled = signalled
        if timedOut { reason = .timeout }
        else if signalled { reason = .signal }
        else { reason = Self.classify(stderr) }
    }

    private static func classify(_ data: Data) -> Reason {
        let text = String(decoding: data.prefix(byteLimit), as: UTF8.self).lowercased()
        func contains(_ phrases: String...) -> Bool { phrases.contains(where: text.contains) }
        if contains("rate limit", "http 429", "too many requests") { return .rateLimit }
        if contains("http 401", "authentication required", "requires authentication", "authentication failed",
                    "bad credentials", "unauthorized", "auth login", "not logged in") { return .signIn }
        if contains("http 403", "forbidden", "resource not accessible") { return .denied }
        // GraphQL "Could not resolve to a Repository" is a resource lookup,
        // distinct from a network failure such as "Could not resolve host".
        if contains("could not resolve to ", "http 404", "not found") { return .missing }
        if contains("timed out", "deadline exceeded", "i/o timeout") { return .timeout }
        if contains("could not resolve host", "no such host", "network is unreachable", "connection refused",
                    "connection reset", "error connecting to", "failed to connect", "could not connect") { return .offline }
        return .other
    }

    var message: String {
        "\(tool.rawValue) · \(signalled ? "signal" : "exit") \(status) · \(reason.rawValue)"
    }
}

/// Capture permission before OCR or tool work starts. A monotonic timestamp
/// distinguishes work already underway at Clear, even across a quick off/on.
struct DeveloperObservation: Sendable {
    fileprivate let started = ContinuousClock.now
    init?(defaults: UserDefaults = .standard) {
        guard DeveloperMode.enabled(defaults: defaults) else { return nil }
    }
}

@MainActor final class DeveloperLog: ObservableObject {
    static let shared = DeveloperLog()
    @Published private(set) var decisions: [String] = []
    @Published private(set) var errors: [String] = []
    private let defaults: UserDefaults
    private var clearedAt: ContinuousClock.Instant?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func accepts(_ observation: DeveloperObservation) -> Bool {
        if let clearedAt, observation.started <= clearedAt { return false }
        return DeveloperMode.enabled(defaults: defaults)
    }

    /// Publish at most once per tile phase. The regular path allocates no
    /// strings or tasks for notes, even for hundreds of new identifiers.
    struct Batch {
        fileprivate let observation: DeveloperObservation
        fileprivate var lines: [String]

        mutating func record(token: String, reason: String, used: Bool) {
            let line = DeveloperLogPolicy.decision(token: token, reason: reason, used: used)
            guard lines.last != line else { return }
            if lines.count == 24 { lines.removeFirst() }
            lines.append(line)
        }
    }

    func batch(for observation: DeveloperObservation?) -> Batch? {
        guard let observation, accepts(observation) else { return nil }
        return Batch(observation: observation, lines: decisions)
    }

    func publish(_ batch: Batch) {
        guard accepts(batch.observation), decisions != batch.lines else { return }
        decisions = batch.lines
    }

    func recordError(_ failure: LookupFailure, observed: DeveloperObservation) {
        appendError(failure.message, observed: observed)
    }

    func recordCacheMismatches(_ count: Int, observed: DeveloperObservation) {
        guard count > 0 else { return }
        appendError("Skipped mismatched cached cards (\(count)).", observed: observed)
    }

    private func appendError(_ line: String, observed: DeveloperObservation) {
        guard accepts(observed), errors.last != line else { return }
        if errors.count == 16 { errors.removeFirst() }
        errors.append(line)
    }

    func clear() {
        clearedAt = .now
        if !decisions.isEmpty { decisions = [] }
        if !errors.isEmpty { errors = [] }
    }
}

struct DeveloperToolReport: Equatable {
    var paimos = "Not found"
    var profiles = "None configured"
    var gitHubInstalled = false
}

enum DeveloperTools {
    /// Opening the pane only checks the local installation and profiles.
    static func report() async -> DeveloperToolReport {
        var report = DeveloperToolReport()
        if let paimos = ToolLookup.url(named: "paimos") {
            report.paimos = "Installed · \(paimos.path)"
        }
        let profiles = TrackerDirectory.shared.connections.map(\.id)
        if !profiles.isEmpty { report.profiles = profiles.joined(separator: ", ") }
        report.gitHubInstalled = ToolLookup.url(named: "gh") != nil
        return report
    }

    static func verifyGitHub() async -> Bool {
#if DEBUG
        guard !AutomatedWindowProbe.active else { return false }
#endif
        guard !Task.isCancelled, let gh = ToolLookup.url(named: "gh") else { return false }
        let process = GitHubRead.signInCheck(gh)
        let result = try? await ProcessExecutionPolicy.run(process, timeout: 4) { try process.run() }
        return result?.succeeded == true
    }
}

@MainActor final class GitHubSignIn: ObservableObject {
    enum Status: String {
        case idle = "Installed"
        case checking = "Checking github.com…"
        case verified = "Signed in to github.com"
        case unverified = "Sign-in not verified"
    }

    @Published private(set) var status = Status.idle
    private var task: Task<Void, Never>?

    func start(check: @escaping @Sendable () async -> Bool = { await DeveloperTools.verifyGitHub() }) {
        guard task == nil else { return }
        status = .checking
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let verified = await check()
            guard !Task.isCancelled, let self else { return }
            task = nil
            status = verified ? .verified : .unverified
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        status = .idle
    }

    deinit { task?.cancel() }
}

enum ToolLookup {
    static func url(named name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = ["\(home)/.nix-profile/bin/\(name)", "/etc/profiles/per-user/\(NSUserName())/bin/\(name)", "/run/current-system/sw/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"]
        return paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }).map(URL.init(fileURLWithPath:))
    }
}
