import Foundation

/// Cards and source links are verified against github.com. Bind the read
/// to the same host before gh can apply its own default to a bare slug.
enum GitHubRead {
    case pr, run

    /// Only affect gh children launched by Nuncid. Keep terminal settings,
    /// account selection and all other CLI configuration intact.
    private static var childEnvironment: [String: String] {
        var child = ProcessInfo.processInfo.environment
        child["GH_TELEMETRY"] = "false"
        child["GH_NO_UPDATE_NOTIFIER"] = "1"
        child["GH_PROMPT_DISABLED"] = "1"
        return child
    }

    struct Request {
        fileprivate let arguments: [String]

        func configure(_ process: Process) {
            process.arguments = arguments
            var child = GitHubRead.childEnvironment
            child["GH_HOST"] = "github.com"
            child.removeValue(forKey: "GH_REPO")
            process.environment = child
        }
    }

    /// Only an explicit Developer action can request this check.
    /// No account details or tool diagnostics are collected, even on failure.
    static func signInCheck(_ executable: URL) -> Process {
        let process = Process()
        process.executableURL = executable
        Request(arguments: ["auth", "status", "--hostname", "github.com", "--active", "--no-refresh"]).configure(process)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    func request(id: Int, repo: String) -> Request? {
        guard id > 0, let repo = CandidatePlanner.validatedGitHubRepo(repo) else { return nil }
        switch self {
        case .pr:
            return Request(arguments: ["pr", "view", "https://github.com/\(repo)/pull/\(id)", "--json",
                                       "author,body,isDraft,number,reviewDecision,state,title,url"])
        case .run:
            return Request(arguments: ["run", "view", String(id), "--repo", "github.com/\(repo)", "--json",
                                       "databaseId,workflowName,displayTitle,status,conclusion,headBranch,headSha,createdAt,startedAt,updatedAt,url,event"])
        }
    }
}

/// The exact target of a single user decision. Never save a host preference
/// from this confirmation or attach it to the worker queue.
struct GitHubHostConfirmation: Equatable, Sendable {
    let spec: CandidateSpec
    let reference: String
    let repository: String
    var target: String { "\(reference) in \(repository)" }
    var destination: String { "github.com/\(repository)" }
    static let headline = "GitHub host not specified"
    static let prompt = "Paste a GitHub link or command"
    var conflictingRepository = false
    var explanation: String { conflictingRepository ? "Check the repository" : Self.headline }
    var status: String { "\(explanation) · \(target)" }

    init?(_ spec: CandidateSpec) {
        switch spec {
        case let .pullRequest(number, repo): reference = "PR \(number)"; repository = repo
        case let .workflowRun(id, repo): reference = "Run \(id)"; repository = repo
        case .issue: return nil
        }
        self.spec = spec
    }
}

/// A run is a different GitHub entity from a PR, even when their numeric IDs
/// happen to match. No logs or artifacts are requested for this summary.
enum GitHubRunPreview {
    private struct Payload: Decodable {
        let databaseId: Int
        let workflowName: String?
        let displayTitle: String?
        let status: String
        let conclusion: String?
        let headBranch: String?
        let headSha: String?
        let createdAt: String?
        let startedAt: String?
        let updatedAt: String?
        let url: String
        let event: String?
    }

    /// Both a fresh response and a restored card must point at this exact
    /// run. Build the link from the validated repository and numeric ID.
    static func canonicalURL(_ raw: String?, id: Int, repo: String) -> URL? {
        let expected = "https://github.com/\(repo)/actions/runs/\(id)"
        guard let raw, raw.containsOnlyASCII, raw.lowercased() == expected else { return nil }
        return URL(string: expected)
    }

    static func line(data: Data, id: Int, repo: String) -> TicketLine? {
        guard let repo = CandidatePlanner.validatedGitHubRepo(repo),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.databaseId == id, id > 0,
              canonicalURL(payload.url, id: id, repo: repo) != nil else { return nil }
        let title = nonempty(payload.displayTitle) ?? nonempty(payload.workflowName) ?? "Workflow run \(id)"
        let state = payload.status == "completed" ? nonempty(payload.conclusion) ?? "completed" : payload.status
        var metadata = [repo, "workflow run"]
        if let branch = nonempty(payload.headBranch) { metadata.append(branch) }
        if let sha = nonempty(payload.headSha) { metadata.append(String(sha.prefix(7))) }
        var detail = [nonempty(payload.workflowName), nonempty(payload.event)].compactMap { $0 }
        if payload.status == "completed", let start = date(payload.startedAt ?? payload.createdAt),
           let end = date(payload.updatedAt), end >= start {
            let seconds = Int(end.timeIntervalSince(start))
            detail.append("Duration \(seconds / 60)m \(seconds % 60)s")
        } else if let started = nonempty(payload.startedAt ?? payload.createdAt) {
            detail.append("Started \(started)")
        }
        return TicketLine(key: "Run \(id)", state: state.replacingOccurrences(of: "_", with: "-"),
                          title: title, source: "gh", metadata: metadata.joined(separator: " · "),
                          detail: detail.joined(separator: " · "), destination: payload.url,
                          identity: CandidateSpec.workflowRun(id: id, repo: repo).cacheKey)
    }

    static func cacheLifetime(for spec: CandidateSpec, line: TicketLine?) -> TimeInterval {
        cacheLifetime(forCacheKey: spec.cacheKey, line: line)
    }

    static func cacheLifetime(forCacheKey key: String, line: TicketLine?) -> TimeInterval {
        guard let line else { return 60 }
        if key.hasPrefix("run:") {
            return ["queued", "in-progress", "waiting", "pending", "requested"].contains(line.state) ? 30 : 300
        }
        return 15 * 60
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
    private static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}
