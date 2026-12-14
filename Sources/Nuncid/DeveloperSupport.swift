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
    enum Tool: String, Sendable { case paimos, gh }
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

@MainActor final class DeveloperLog: ObservableObject {
    static let shared = DeveloperLog()
    @Published private(set) var decisions: [String] = []
    @Published private(set) var errors: [String] = []

    func recordDecision(token: String, reason: String, used: Bool) {
        guard DeveloperMode.enabled() else { return }
        let line = DeveloperLogPolicy.decision(token: token, reason: reason, used: used)
        guard decisions.last != line else { return }
        decisions.append(line)
        if decisions.count > 24 { decisions.removeFirst(decisions.count - 24) }
    }

    func recordError(_ failure: LookupFailure) {
        appendError(failure.message)
    }

    func recordCacheMismatches(_ count: Int) {
        guard count > 0 else { return }
        appendError("Skipped mismatched cached cards (\(count)).")
    }

    private func appendError(_ line: String) {
        guard DeveloperMode.enabled(), errors.last != line else { return }
        errors.append(line)
        if errors.count > 16 { errors.removeFirst(errors.count - 16) }
    }

    func clear() {
        decisions = []
        errors = []
    }
}

struct DeveloperToolReport: Equatable {
    var paimos = "Not found"
    var profiles = "None configured"
    var gitHub = "Not found"
}

enum DeveloperTools {
    static func report() async -> DeveloperToolReport {
        var report = DeveloperToolReport()
        if let paimos = ToolLookup.url(named: "paimos") {
            report.paimos = "Installed · \(paimos.path)"
        }
        let profiles = TrackerDirectory.shared.connections.map(\.id)
        if !profiles.isEmpty { report.profiles = profiles.joined(separator: ", ") }
        if let gh = ToolLookup.url(named: "gh") {
            let signedIn = await ToolLookup.succeeded(gh, ["auth", "status"])
            report.gitHub = signedIn ? "Installed · signed in" : "Installed · not signed in"
        }
        return report
    }
}

enum ToolLookup {
    static func url(named name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = ["\(home)/.nix-profile/bin/\(name)", "/etc/profiles/per-user/\(NSUserName())/bin/\(name)", "/run/current-system/sw/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"]
        return paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }).map(URL.init(fileURLWithPath:))
    }

    static func succeeded(_ executable: URL, _ arguments: [String]) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(returning: false)
                    return
                }
                let deadline = Date().addingTimeInterval(4)
                while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
                if process.isRunning { process.terminate() }
                continuation.resume(returning: !process.isRunning && process.terminationStatus == 0)
            }
        }
    }
}
