import Foundation

// Screenshot discovery is deliberately stricter than intentional pinned input.
// These are deterministic rule decisions, not probabilities.
enum ScreenReferenceCategory: String, Hashable, Sendable {
    case issue, pullRequest, workflowRun, unknown
    var title: String {
        switch self {
        case .issue: return "Issue"
        case .pullRequest: return "PR"
        case .workflowRun: return "Run"
        case .unknown: return "Reference"
        }
    }
}

enum ScreenReferenceDecision: Hashable, Sendable {
    case ignore
    case unresolved
    case lookup(CandidateSpec)
    case confirmGitHub(CandidateSpec)
}

struct ClassifiedScreenReference: Hashable, Sendable {
    let token: NearbyToken
    let category: ScreenReferenceCategory
    let decision: ScreenReferenceDecision
    let reason: String
    var hasExplicitURL = false
    /// Scope came only from a nearby project key. A unique pull or run URL for
    /// this same number in the window may replace it.
    var projectInferred = false
    /// Cropped, invalid, conflicting or incomplete scope. Another label
    /// cannot safely supply a repository for this occurrence.
    enum WithheldScope { case partial, missingFlagValue, conflict }
    var withheldScope: WithheldScope? = nil
    var scopeWithheld: Bool { withheldScope != nil }
    var contextGroup: Int? = nil
    /// The pictured command supplies its own repository.
    var hasRepositoryFlag = false

    /// Identified target, including an unconfirmed one. Only lookupSpecs
    /// can authorize dispatch to an automatic worker.
    var spec: CandidateSpec? {
        switch decision {
        case let .lookup(spec), let .confirmGitHub(spec): return spec
        case .ignore, .unresolved: return nil
        }
    }
    var gitHubConfirmation: CandidateSpec? {
        if case let .confirmGitHub(spec) = decision { return spec }
        return nil
    }
    var isVisibleCandidate: Bool { decision != .ignore }
    var lookupSpecs: [CandidateSpec] {
        guard case let .lookup(spec) = decision else { return [] }
        guard category == .issue, !hasExplicitURL,
              case let .issue(_, key) = spec, let project = key.split(separator: "-").first else { return [spec] }
        return TrackerDirectory.shared.routes(for: String(project)).map { .issue(tracker: $0, key: key) }
    }
}

/// Match the standard project grammar once, then check exact membership in
/// the immutable routing index. Only older saved keys outside that grammar
/// need literal expressions to keep their original boundaries and precedence.
struct ScreenProjectKeys {
    private static let standardWord = try! NSRegularExpression(pattern: #"\b[A-Z][A-Z0-9]{1,11}\b"#)
    private static let standardLabel = try! NSRegularExpression(pattern: #"\b([A-Z][A-Z0-9]{1,11})\s+#?([0-9]+)(?![\w]|\.[0-9])"#)
    let names: Dictionary<String, [Tracker]>.Keys
    private let literal: (word: NSRegularExpression, label: NSRegularExpression)?
    var word: NSRegularExpression { literal?.word ?? Self.standardWord }
    var label: NSRegularExpression { literal?.label ?? Self.standardLabel }

    init?(_ names: Dictionary<String, [Tracker]>.Keys) {
        guard !names.isEmpty else { return nil }
        self.names = names
        if names.allSatisfy(Self.isStandard) {
            literal = nil
        } else {
            let alternatives = names.sorted().map(NSRegularExpression.escapedPattern).joined(separator: "|")
            guard let word = try? NSRegularExpression(pattern: "\\b(?:" + alternatives + ")\\b"),
                  let label = try? NSRegularExpression(pattern: "\\b(" + alternatives + ")\\s+#?([0-9]+)(?![\\w]|\\.[0-9])")
            else { return nil }
            literal = (word, label)
        }
    }

    private static func isStandard(_ key: String) -> Bool {
        guard (2...12).contains(key.utf8.count), let first = key.utf8.first, (65...90).contains(first) else { return false }
        return key.utf8.dropFirst().allSatisfy { (65...90).contains($0) || (48...57).contains($0) }
    }
}

enum ScreenReferenceClassifier {
    static let maximumFragments = 256
    static let maximumCharactersPerFragment = 2_048
    static let maximumReferences = 512
    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }
    private static let url = regex(#"(?i)https?://github\.com/([a-z0-9-]+/[a-z0-9_.-]+)/(pull|actions/runs)/([0-9]+)"#)
    private static let issueURL = regex(#"((?i:https?)://[^\s?#]+?)/(?:(?i:issues)|(?i:p)/([A-Za-z][A-Za-z0-9]{1,11}))/([A-Za-z][A-Za-z0-9]{1,11})-([0-9]+)(?:/)?"#)
    private static let label = regex(#"(?i)(?<![\w-])(?:release-)?(PR|pull[ -]+request|ticket|issue)\s*(?:number\s*|no\.?\s*|[:#]\s*)?([0-9]+)(?![\w]|\.[0-9])"#)
    private static let words = regex(#"'[^']*'|"[^"]*"|[;&|\n]|[^\s;&|]+"#)
    // Keep an attached quoted argument together, including spaces and pipes
    // inside jq filters. Paste retains its original, stricter grammar.
    private static let screenWords = regex(#"[-—–−]+(?:\w+=|[qtR])(?:'[^']*'|"[^"]*")|"# + words.pattern)
    private static let inheritedLabel = regex(#"(?i)(?:\bgh\s+pr\s+(?:view|checks|diff|merge)|\bgh\s+run\s+view|\bPR|\bpull[ -]+request|\bticket|\bissue)\s*[:#]?\s*$"#)
    private static let pullRequestCommands: Set<String> = ["view", "checks", "diff", "merge"]
    private static let runCommands: Set<String> = ["view"]
    private static let switches: Set<String> = [
        "--web", "-w", "--comments", "-c", "--log", "--log-failed", "--verbose", "--exit-status",
        "--squash", "--rebase", "--merge", "--auto", "--admin", "--delete-branch"
    ]
    private static let valuedOptions: Set<String> = ["--json", "--jq", "-q", "--template", "-t", "--attempt"]
    private static let startsNumber = regex(#"^\s*#?[0-9]+\b"#)
    private static let repoFlag = regex(#"(?<!\S)(?:(?:--|[—–−]-?)repo(?:=|\s+)|-R\s*)([^\s;&|]+)"#)
    // Detect a hint even when truncation hides the entire repository or
    // part of its owner. Such hints must veto scope inherited from elsewhere.
    private static let originFragment = regex(#"(?i)\bh[a-z:/.]{0,17}?(?=…|\.{2}|\s|$)"#)
    private static let markupOpeners = "([{<\"'`“‘«„‚»‹*|"
    // Two dots followed by a slash are a relative path, not an ellipsis.
    private static let pathFragment = regex(#"(?:^|[\s\#(NSRegularExpression.escapedPattern(for: markupOpeners))])(?:…|\.{2}(?!/))\S*/"#)
    private static let repoStart = regex(#"(?i)https?://github\.com(?=[/?#\s…]|\.\.|$)"#)
    private static let repoURL = regex(#"(?i)https?://github\.com/([a-z0-9-]+/[a-z0-9_.-]+)"#)
    private static let slug = regex(#"(?<![\w./-])([A-Za-z0-9-]+/[A-Za-z0-9_.-]+)(?![\w./-])"#)

    private struct Noise {
        let pattern: NSRegularExpression
        let reason: String
    }
    // Containers protect every numeric component, including malformed/partial
    // identifiers inside filenames and machine metadata. Typed URLs/commands
    // are recognized first, not executed.
    private static let containers: [Noise] = [
        .init(pattern: regex(#"(?i)\b[a-z][a-z0-9+.-]*://[^\s<>"']+"#), reason: "unsupported URL component"),
        .init(pattern: regex(#"(?<!\w)(?:[~/]|\.{1,2}/|[A-Za-z]:\\)[^\s<>"']+|(?<![\w/])(?:[\w.-]+/)+[\w.-]+"#), reason: "filesystem/repository path component"),
        .init(pattern: regex(#"(?i)\b(?:gpt|claude|gemini|llama|qwen|batch|round|runde)[- ]+[0-9]+(?:[\w.-]*)"#), reason: "model, batch or round label"),
        .init(pattern: regex(#"(?i)(?:["'][a-z_][a-z0-9_]*["']|\b(?:id|[a-z_]+_id|[a-z_]*count|rate_hourly))\s*:\s*-?[0-9]+(?:\.[0-9]+)?"#), reason: "structural field value, not a ticket key")
    ]
    private static let numericNoise: [Noise] = [
        .init(pattern: regex(#"\b[0-9]{1,4}([./-])[0-9]{1,2}\1[0-9]{1,4}\b"#), reason: "date"),
        .init(pattern: regex(#"\b[0-9]{1,2}:[0-9]{1,2}(?::[0-9]{1,2})?\b"#), reason: "time"),
        .init(pattern: regex(#"[0-9]+(?:[.,][0-9]+)*\s*%"#), reason: "percentage"),
        .init(pattern: regex(#"[$€£]\s*[0-9]+(?:[.,][0-9]+)*|[0-9]+(?:[.,][0-9]+)+"#), reason: "amount, rate or decimal/version component"),
        .init(pattern: regex(#"(?i)\b[0-9]+(?:[.,][0-9]+)?\s*(?:k|m|ms|s|sec(?:onds?)?|min(?:utes?)?|h|hours?|d|days?|bytes?|kb|mb|gb|tokens?|lines?|shells?|entries|agents?|terminals?|jobs?|runs?|checks?|tests?|requests?|items?|workers?|commits?)\b"#), reason: "quantity, metric or duration"),
        .init(pattern: regex(#"(?i)\b[0-9]+\s+(?:(?:background|knowledge|active|pending|remaining|parallel|running)\s+){1,3}(?:entries|agents?|terminals?|jobs?|workers?|tests?|shells?)\b"#), reason: "count"),
        .init(pattern: regex(#"(?i)\b(?:round|runde|batch|main|reference_count|count)\s*[:+]?\s*[0-9]+\b"#), reason: "counter"),
        .init(pattern: regex(#"(?<!\S)--?[\w-]+(?:=[^\s]+)?|\[\s*[0-9]+\s*\]"#), reason: "command option or array index")
    ]

    private struct Word {
        let text: String
        let range: NSRange
    }
    private struct Command {
        let category: ScreenReferenceCategory
        let verb: String
        let number: Word
        let scope: [String]
        let explicitHost: Bool
        let invalidScope: Bool
        let foreignHost: Bool
        let missingRepository: Bool
        let span: NSRange
    }

    private struct WindowScope: Hashable {
        let group: Int
        let category: ScreenReferenceCategory
        let number: Int
    }

    enum Paste: Equatable {
        case issue(project: String?, number: Int, tracker: Tracker?)
        case github(CandidateSpec)
        case confirmGitHub(CandidateSpec)
        case rejected(EntryGuidance)
    }

    /// The clipboard contains one intentional reference. Never reinterpret
    /// part of a URL, a command or a structured field as unscoped input.
    static func paste(_ raw: String) -> Paste {
        let incomplete = Paste.rejected(.incomplete)
        guard raw.utf16.count <= maximumCharactersPerFragment else { return incomplete }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.rangeOfCharacter(from: .newlines) == nil else { return incomplete }
        if let value = TokenParser.parse([text]).first, value.raw == text {
            switch value.kind {
            case let .issueKey(project, number) where number > 0:
                return .issue(project: project, number: number, tracker: nil)
            case let .bareNumber(number) where number > 0, let .hashNumber(number) where number > 0:
                return .issue(project: nil, number: number, tracker: nil)
            default: return incomplete
            }
        }

        let isLink = text.contains("://")
        if isLink {
            let path = String(text.prefix { $0 != "?" && $0 != "#" })
            let parts = text.components(separatedBy: "://")
            guard text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  parts.count == 2, parts[1].prefix(while: { $0 != "/" }).last != ":",
                  let link = URLComponents(string: text), link.url != nil,
                  !link.percentEncodedPath.contains("//"),
                  !link.percentEncodedPath.lowercased().contains("%2f") else { return incomplete }
            // OCR regexes can end at surrounding punctuation. A pasted link
            // must instead account for the entire path.
            if let match = url.firstMatch(in: path, options: .anchored, range: fullRange(path)) {
                let suffix = (path as NSString).substring(from: NSMaxRange(match.range))
                let pull = (path as NSString).substring(with: match.range(at: 2)).lowercased() == "pull"
                // A review URL identifies the PR. Its optional full commit
                // hash is path syntax only and never becomes a lookup target.
                let extra = pull
                    ? #"^/(?:files|checks|(?:changes|commits)(?:/[0-9a-fA-F]{40})?)/?$"#
                    : #"^/job/[0-9]+/?$"#
                guard suffix.isEmpty || suffix == "/" || suffix.range(of: extra, options: .regularExpression) != nil else {
                    return incomplete
                }
            } else if issueURL.firstMatch(in: path, options: .anchored, range: fullRange(path))?.range != fullRange(path) {
                return .rejected(.unsupportedLink)
            }
        } else if text.hasPrefix("gh ") || text.hasPrefix("gh\t") {
            let parsed = commands(in: text, startClipped: false, endClipped: false, strict: true)
            guard parsed.count == 1, let command = parsed.first, command.span == fullRange(text),
                  let number = Int(command.number.text), number > 0 else { return incomplete }
            guard !command.invalidScope, Set(command.scope).count == 1, let repo = command.scope.first else {
                return .rejected(command.category == .workflowRun ? .workflow : .pullRequest)
            }
            let spec: CandidateSpec = command.category == .workflowRun
                ? .workflowRun(id: number, repo: repo) : .pullRequest(number: number, repo: repo)
            return command.explicitHost ? .github(spec) : .confirmGitHub(spec)
        } else {
            guard label.firstMatch(in: text, options: .anchored, range: fullRange(text)) != nil,
                  TokenParser.parse([text]).count == 1 else { return incomplete }
        }
        let candidates = classify(.init(lines: [text]), pasted: true).filter(\.isVisibleCandidate)
        guard candidates.count == 1, let reference = candidates.first, reference.hasExplicitURL == isLink else {
            return isLink ? .rejected(.ambiguousLink) : incomplete
        }
        guard let spec = reference.spec else {
            switch reference.category {
            case .issue: return .rejected(.project)
            case .pullRequest: return .rejected(.pullRequest)
            case .workflowRun: return .rejected(.workflow)
            case .unknown: return incomplete
            }
        }
        if let target = reference.gitHubConfirmation { return .confirmGitHub(target) }
        switch spec {
        case let .issue(tracker, _):
            guard isLink, case let .issueKey(project, number) = reference.token.kind else { return incomplete }
            return .issue(project: project, number: number, tracker: tracker)
        case .pullRequest, .workflowRun:
            return .github(spec)
        }
    }

    static func classify(_ input: OCRContextInput) -> [ClassifiedScreenReference] {
        classify(input, pasted: false)
    }

    private static func classify(_ input: OCRContextInput, pasted: Bool) -> [ClassifiedScreenReference] {
        // A missing row can hide a second repository for the very same number.
        // Look only at window IDs beyond the text budget, and bound that work too.
        let overflow = input.fragments.dropFirst(maximumFragments)
        let unknownWindows = overflow.count > maximumFragments
        var incomplete = Set<Int>()
        if !unknownWindows {
            for fragment in overflow {
                if let group = fragment.contextGroup { incomplete.insert(group) }
            }
        }
        let fragments = Array(input.fragments.prefix(maximumFragments)).map { fragment in
            guard (fragment.text as NSString).length > maximumCharactersPerFragment else { return fragment }
            if let group = fragment.contextGroup { incomplete.insert(group) }
            return OCRContextFragment(text: "", lineIndex: fragment.lineIndex, order: fragment.order,
                confidence: fragment.confidence, region: fragment.region, contextGroup: fragment.contextGroup,
                startClipped: fragment.startClipped, endClipped: fragment.endClipped)
        }
        // Every supported reference contains an ASCII digit. Keep all
        // fragments as context, including a project or cue on its own row.
        let candidates = fragments.indices.filter { fragments[$0].hasASCIIDigit }
        guard !candidates.isEmpty else { return [] }
        let keys = TrackerDirectory.shared.screenKeys
        let labels = keys.map { [label, $0.label] } ?? [label]
        let bounded = OCRContextInput(fragments: fragments)
        let tokens = Dictionary(grouping: TokenParser.parse(bounded), by: \.fragmentIndex)
        var result: [ClassifiedScreenReference] = []
        var explicitRepos: [WindowScope: Set<String>] = [:]
        var publicRepos: [WindowScope: Set<String>] = [:]
        var visibleCount = 0
        for index in candidates {
            let fragment = fragments[index]
            lazy var context = contextNeighbors(of: index, in: fragments)
            lazy var neighbors = context.lines
            // A split `PR | 42` or wrapped `gh run view / 123` may inherit only
            // an attached terminal cue, never arbitrary nearby PR language.
            var prefix = ""
            if startsNumber.firstMatch(in: fragment.text, range: fullRange(fragment.text)) != nil,
               let predecessor = neighbors.first(where: {
                   !$0.startClipped && !$0.endClipped && isBefore($0, fragment)
                       && inheritedLabel.firstMatch(in: $0.text, range: fullRange($0.text)) != nil
               }) {
                prefix = predecessor.text + " "
            }
            let text = prefix + fragment.text
            let offset = (prefix as NSString).length
            let ns = text as NSString
            let commandValues = commands(in: text, startClipped: prefix.isEmpty ? fragment.startClipped : false, endClipped: fragment.endClipped)
            func complete(_ range: NSRange) -> Bool {
                !clippedStart(range, in: ns, clipped: prefix.isEmpty && fragment.startClipped)
                    && !clippedEnd(range, in: ns, clipped: fragment.endClipped)
            }
            lazy var protected = spans(containers, in: text)
            lazy var noiseSpans = protected + spans(numericNoise, in: text)
            var covered: [NSRange] = []

            func token(_ range: NSRange, kind: NearbyToken.Kind) -> NearbyToken? {
                guard range.location >= offset, NSMaxRange(range) <= ns.length else { return nil }
                let local = NSRange(location: range.location - offset, length: range.length)
                return NearbyToken(raw: ns.substring(with: range), kind: kind,
                    sourceOrder: fragment.order * 1_000_000 + local.location,
                    fragmentIndex: index, lineIndex: fragment.lineIndex, characterOffset: local.location,
                    confidence: fragment.confidence, region: fragment.region)
            }
            func append(_ range: NSRange, kind: NearbyToken.Kind, category: ScreenReferenceCategory,
                        decision: ScreenReferenceDecision, reason: String, hasExplicitURL: Bool = false, projectInferred: Bool = false, withheldScope: ClassifiedScreenReference.WithheldScope? = nil) {
                guard !covered.contains(where: { NSIntersectionRange($0, range).length > 0 }),
                      let found = token(range, kind: kind) else { return }
                covered.append(range)
                if decision == .ignore {
                    guard result.count < maximumReferences else { return }
                } else {
                    guard visibleCount < maximumReferences else { return }
                    visibleCount += 1
                }
                result.append(ClassifiedScreenReference(token: found, category: category, decision: decision, reason: reason, hasExplicitURL: hasExplicitURL, projectInferred: projectInferred, withheldScope: withheldScope, contextGroup: fragment.contextGroup))
            }
            func remember(_ category: ScreenReferenceCategory, _ number: Int, _ repo: String, explicitHost: Bool) {
                guard let group = fragment.contextGroup, number > 0 else { return }
                let key = WindowScope(group: group, category: category, number: number)
                explicitRepos[key, default: []].insert(repo)
                if explicitHost { publicRepos[key, default: []].insert(repo) }
            }
            func resolve(_ range: NSRange, category: ScreenReferenceCategory, number: Int, scopes: [String], invalid: Bool, reason: String, projectInferred: Bool = false, hasExplicitURL: Bool = false, explicitHost: Bool = false) {
                let unique = Set(scopes)
                let spec: CandidateSpec?
                if !invalid, unique.count == 1, let scope = unique.first, number > 0 {
                    switch category {
                    case .workflowRun: spec = .workflowRun(id: number, repo: scope)
                    case .pullRequest: spec = .pullRequest(number: number, repo: scope)
                    case .issue:
                        spec = TrackerDirectory.shared.routes(for: scope).first.map { .issue(tracker: $0, key: "\(scope)-\(number)") }
                    case .unknown: spec = nil
                    }
                } else { spec = nil }
                let decision: ScreenReferenceDecision
                if let spec {
                    // Built-in project mappings name github.com. A bare repository
                    // flag or slug alone does not establish a GitHub host.
                    decision = category == .issue || hasExplicitURL || projectInferred || explicitHost
                        ? .lookup(spec) : .confirmGitHub(spec)
                } else { decision = number <= 0 ? .ignore : .unresolved }
                append(range, kind: .bareNumber(number), category: category,
                       decision: decision,
                       reason: spec == nil ? (invalid || unique.count > 1 ? "Conflicting or invalid scope" : "\(category == .issue ? "Project" : "Repository") needed") : reason,
                       hasExplicitURL: hasExplicitURL, projectInferred: spec != nil && projectInferred,
                       withheldScope: category == .issue ? nil : unique.count > 1 ? .conflict : invalid ? .partial : nil)
            }

            for match in issueURL.matches(in: text, range: fullRange(text)) {
                guard complete(match.range),
                      screenPath(match.range, in: text, clipped: fragment.endClipped) == match.range,
                      let tracker = TrackerDirectory.shared.tracker(forBaseURL: ns.substring(with: match.range(at: 1))),
                      let number = Int(ns.substring(with: match.range(at: 4))), number > 0 else { continue }
                let project = ns.substring(with: match.range(at: 3)).uppercased()
                if match.range(at: 2).location != NSNotFound,
                   ns.substring(with: match.range(at: 2)).uppercased() != project { continue }
                let range = NSRange(location: match.range(at: 3).location, length: NSMaxRange(match.range(at: 4)) - match.range(at: 3).location)
                append(range, kind: .issueKey(project: project, number: number), category: .issue,
                       decision: .lookup(.issue(tracker: tracker, key: "\(project)-\(number)")), reason: "Explicit Paimos issue URL", hasExplicitURL: true)
            }
            for match in url.matches(in: text, range: fullRange(text)) {
                guard complete(match.range),
                      let path = screenPath(match.range, in: text, clipped: fragment.endClipped),
                      completeGitHubSegment(match.range, path: path, in: ns) else { continue }
                let numberRange = match.range(at: 3)
                guard let number = Int(ns.substring(with: numberRange)) else { continue }
                let repo = repository(ns.substring(with: match.range(at: 1)), pasted: pasted)
                let category: ScreenReferenceCategory = ns.substring(with: match.range(at: 2)).lowercased() == "pull" ? .pullRequest : .workflowRun
                if let repo { remember(category, number, repo, explicitHost: true) }
                resolve(numberRange, category: category, number: number, scopes: repo.map { [$0] } ?? [], invalid: repo == nil, reason: "Explicit GitHub reference URL", hasExplicitURL: true)
            }
            lazy var inferred = repositoryScopes(in: neighbors, keys: keys)
            for command in commandValues {
                guard let number = Int(command.number.text) else { continue }
                let inherited = command.scope.isEmpty && !command.invalidScope
                // A row below may be command output. Only a value next
                // to the flag on the same row can complete a bare --repo.
                // This can veto a host, never supply a destination.
                var foreignHost = command.foreignHost
                var missingRepository = command.missingRepository
                if NSMaxRange(command.span) == ns.length, let next = context.next {
                    let tail = neighbors[next].text
                    if missingRepository, context.sameRow, !fragment.endClipped, !neighbors[next].startClipped,
                       let value = tail.split(maxSplits: 1, whereSeparator: \.isWhitespace).first {
                        foreignHost = foreignHost || namesForeignHost(unquote(String(value)))
                    }
                    if let first = tail.first(where: { !$0.isWhitespace }), "-—–−".contains(first) {
                        let edge = neighbors[next].endClipped ? (tail as NSString).length : nil
                        let warning = continuationWarning(commandWords(tail), from: 0, clippedEdge: edge)
                        foreignHost = foreignHost || warning == .conflict
                        missingRepository = missingRepository || warning == .missingFlagValue
                    }
                }
                // A second, contradictory flag also rules out lending the
                // first flag to another mention in the same window.
                let invalid = foreignHost || missingRepository || command.invalidScope
                if !invalid {
                    for repo in Set(command.scope) { remember(command.category, number, repo, explicitHost: command.explicitHost) }
                }
                let position = result.count
                resolve(command.number.range, category: command.category, number: number,
                        scopes: inherited ? inferred.scopes : command.scope,
                        invalid: invalid || (command.scope.isEmpty && inferred.invalid),
                        reason: "Explicit gh \(command.category == .workflowRun ? "run" : "pr") \(command.verb) command",
                        projectInferred: inherited && inferred.projectOnly,
                        explicitHost: inherited ? inferred.explicitHost : command.explicitHost)
                if result.count > position {
                    result[position].hasRepositoryFlag = !command.scope.isEmpty
                    // A complete foreign host contradicts a public destination,
                    // even if the command's tail disappeared in another tile.
                    if foreignHost { result[position].withheldScope = .conflict }
                    else if missingRepository, result[position].withheldScope == .partial {
                        result[position].withheldScope = .missingFlagValue
                    }
                }
            }
            // A known explicit issue key can contain a long number; numeric/hash
            // heuristics must not reinterpret that key. Paths/compound names still win.
            for original in tokens[index] ?? [] {
                guard case let .issueKey(project, number) = original.kind else { continue }
                let range = NSRange(location: original.characterOffset + offset, length: (original.raw as NSString).length)
                let inCommand = commandValues.contains { NSIntersectionRange($0.span, range).length > 0 }
                let suffix = ns.substring(from: NSMaxRange(range))
                let compound = suffix.hasPrefix("-") || suffix.range(of: #"^\.[A-Za-z0-9]"#, options: .regularExpression) != nil
                if !complete(range) {
                    append(range, kind: original.kind, category: .issue, decision: .ignore, reason: "Clipped identifier")
                } else if let noise = overlaps(range, protected), !inCommand {
                    append(range, kind: original.kind, category: .issue, decision: .ignore, reason: noise)
                } else if compound || inCommand {
                    append(range, kind: original.kind, category: .issue, decision: .ignore, reason: "Compound name or command argument")
                } else if let tracker = TrackerDirectory.shared.routes(for: project).first {
                    append(range, kind: original.kind, category: .issue,
                           decision: number > 0 ? .lookup(.issue(tracker: tracker, key: "\(project)-\(number)")) : .ignore,
                           reason: "Explicit \(project) issue key")
                } else {
                    append(range, kind: original.kind, category: .issue, decision: .unresolved, reason: "Project routing needed")
                }
            }
            // Only the local UTF-16 window changes between labels on this
            // fragment. Neighbor evidence is identical to that for commands.
            func local(_ window: NSRange) -> OCRContextFragment {
                OCRContextFragment(text: ns.substring(with: window), lineIndex: fragment.lineIndex, order: fragment.order,
                    startClipped: window.location > 0 || (prefix.isEmpty && fragment.startClipped),
                    endClipped: fragment.endClipped || NSMaxRange(window) < ns.length)
            }
            func repositories(in window: NSRange) -> RepositoryScopes {
                repositoryScopes(in: [local(window)], keys: keys, startingWith: inferred)
            }
            lazy var neighborProjects = neighbors.flatMap {
                projectScopes(in: $0.text, keys: keys, startClipped: $0.startClipped, endClipped: $0.endClipped)
            }
            func projects(in window: NSRange) -> [String] {
                let row = local(window)
                return projectScopes(in: row.text, keys: keys, startClipped: row.startClipped, endClipped: row.endClipped)
                    + neighborProjects
            }
            lazy var lineRepos = repositories(in: fullRange(text))
            lazy var lineProjects = projects(in: fullRange(text))
            for pattern in labels {
                for match in pattern.matches(in: text, range: fullRange(text)) {
                    if let keys, pattern === keys.label, !keys.names.contains(ns.substring(with: match.range(at: 1))) { continue }
                    let range = match.range(at: 2)
                    guard let number = Int(ns.substring(with: range)) else { continue }
                    guard complete(range) else {
                        append(range, kind: .bareNumber(number), category: .unknown, decision: .ignore, reason: "Clipped identifier")
                        continue
                    }
                    if let noise = overlaps(range, noiseSpans) {
                        append(range, kind: .bareNumber(number), category: .unknown, decision: .ignore, reason: noise)
                        continue
                    }
                    let cue = ns.substring(with: match.range(at: 1))
                    let category: ScreenReferenceCategory = cue.lowercased() == "pr" || cue.lowercased().hasPrefix("pull") ? .pullRequest : .issue
                    let start = max(0, range.location - 100)
                    let window = NSRange(location: start, length: min(ns.length, NSMaxRange(range) + 100) - start)
                    if category == .pullRequest {
                        let repos = window.length == ns.length ? lineRepos : repositories(in: window)
                        resolve(range, category: category, number: number, scopes: repos.scopes, invalid: repos.invalid, reason: "Attached PR label and local repository context", projectInferred: repos.projectOnly, explicitHost: repos.explicitHost)
                    } else {
                        let scopes = window.length == ns.length ? lineProjects : projects(in: window)
                        resolve(range, category: category, number: number, scopes: scopes, invalid: false, reason: "Attached issue label and local project context")
                    }
                }
            }
            for original in tokens[index] ?? [] {
                // Every explicit key was handled before the label pass.
                if case .issueKey = original.kind { continue }
                let range = NSRange(location: original.characterOffset + offset, length: (original.raw as NSString).length)
                let noise = overlaps(range, noiseSpans)
                let inCommand = commandValues.contains { NSIntersectionRange($0.span, range).length > 0 }
                let ambiguousHash: Bool
                if case let .hashNumber(number) = original.kind { ambiguousHash = number > 0 && noise == nil && !inCommand }
                else { ambiguousHash = false }
                append(range, kind: original.kind, category: .unknown,
                       decision: ambiguousHash ? .unresolved : .ignore,
                       reason: noise ?? (ambiguousHash ? "Reference type and scope needed" : "No local reference evidence"))
            }
            if visibleCount >= maximumReferences {
                // All explicit links and flags in this fragment have been read.
                // Only remaining numeric rows can contain another mention.
                for remaining in candidates.reversed() {
                    guard remaining > index else { break }
                    if let group = fragments[remaining].contextGroup { incomplete.insert(group) }
                }
                break
            }
        }
        // A unique pull URL or --repo for this number anywhere in the same
        // window fills mentions the one-line neighborhood could not scope.
        // It replaces a nearby project key. It does not cross windows, replace
        // a cropped or invalid repository, or let a project key break a tie.
        for index in result.indices {
            let reference = result[index]
            guard !reference.scopeWithheld,
                  reference.decision != .ignore,
                  reference.category == .pullRequest || reference.category == .workflowRun,
                  let group = reference.contextGroup,
                  let number = mentionedNumber(reference) else { continue }
            if unknownWindows || incomplete.contains(group) {
                // Keep direct links and explicit --repo commands exactly as parsed.
                // Never promote a host confirmation or fall back to a nearby hint.
                if !reference.hasExplicitURL, !reference.hasRepositoryFlag {
                    result[index] = ClassifiedScreenReference(token: reference.token, category: reference.category,
                        decision: .unresolved, reason: "Incomplete window context", withheldScope: .partial, contextGroup: group)
                }
                continue
            }
            let key = WindowScope(group: group, category: reference.category, number: number)
            guard let repos = explicitRepos[key], !repos.isEmpty else { continue }
            if repos.count > 1 {
                if let own = repository(of: reference.spec), repos.contains(own), !reference.projectInferred { continue }
                result[index] = ClassifiedScreenReference(token: reference.token, category: reference.category, decision: .unresolved, reason: "Conflicting or invalid scope", withheldScope: .conflict, contextGroup: group)
                continue
            }
            guard let repo = repos.first else { continue }
            let spec: CandidateSpec = reference.category == .workflowRun ? .workflowRun(id: number, repo: repo) : .pullRequest(number: number, repo: repo)
            let current = repository(of: reference.spec)
            let publicHost = publicRepos[key]?.contains(repo) == true
            if current == repo {
                guard publicHost, reference.gitHubConfirmation != nil else { continue }
            } else if current != nil && !reference.projectInferred { continue }
            let decision: ScreenReferenceDecision = publicHost ? .lookup(spec) : .confirmGitHub(spec)
            result[index] = ClassifiedScreenReference(token: reference.token, category: reference.category, decision: decision, reason: "Unique \(reference.category == .pullRequest ? "pull request" : "workflow run") in this window", contextGroup: group, hasRepositoryFlag: reference.hasRepositoryFlag)
        }
        // Numeric clutter must not consume the discovery budget before later
        // real references. Retain only as many ignored diagnostics as fit.
        let visible = result.filter(\.isVisibleCandidate)
        let ignored = result.filter { !$0.isVisibleCandidate }.prefix(maximumReferences - visible.count)
        return (visible + ignored).sorted { $0.token.sourceOrder < $1.token.sourceOrder }
    }

    /// Vision often renders two CLI hyphens as an em/en dash, sometimes
    /// retaining one hyphen. Normalize flag prefixes only; never rewrite IDs,
    /// repository names, or executable text, and never execute the source.
    private static func normalizedFlag(_ word: String) -> String {
        let prefix = word.prefix { "-—–−".contains($0) }
        guard prefix.contains(where: { $0 != "-" }) else { return word }
        let rest = word.dropFirst(prefix.count)
        return (rest.hasPrefix("R") ? "-" : "--") + rest
    }

    private static func commandWords(_ text: String, strict: Bool = false) -> [Word] {
        let ns = text as NSString
        let expression = strict ? words : screenWords
        return expression.matches(in: text, range: fullRange(text)).map { Word(text: ns.substring(with: $0.range), range: $0.range) }
    }

    /// Consume exactly one known option and its argument, even when Vision
    /// put the options in a separate box. An empty repository needs a choice.
    private static func option(_ parts: [Word], at i: Int, strict: Bool = false) -> (repository: String?, next: Int)? {
        guard let first = parts[i].text.first, "-—–−".contains(first) else { return nil }
        let word = normalizedFlag(parts[i].text)
        if switches.contains(word) { return (nil, i + 1) }
        let repo = word == "--repo" || word == "-R"
        if repo || valuedOptions.contains(word) {
            guard i + 1 < parts.count, ![";", "|", "&", "\n"].contains(parts[i + 1].text) else {
                if repo { return ("", i + 1) }
                return strict ? nil : (nil, i + 1)
            }
            return (repo ? unquote(parts[i + 1].text) : nil, i + 2)
        }
        if word.hasPrefix("-R") { return (unquote(String(word.dropFirst(2))), i + 1) }
        if !strict, ["-q'", "-q\"", "-t'", "-t\""].contains(where: { word.hasPrefix($0) }) { return (nil, i + 1) }
        guard let separator = word.firstIndex(of: "=") else { return nil }
        let name = String(word[..<separator])
        if name == "--repo" { return (unquote(String(word[word.index(after: separator)...])), i + 1) }
        // Preserve the narrower paste grammar.
        if strict && !["--json", "--jq", "--attempt"].contains(name) { return nil }
        return valuedOptions.contains(name) ? (nil, i + 1) : nil
    }

    /// A continuation can veto an automatic lookup, never authorize one.
    /// Stop at prose, a bullet, another command or a command separator.
    private static func continuationWarning(_ parts: [Word], from start: Int,
                                            clippedEdge: Int?) -> ClassifiedScreenReference.WithheldScope? {
        var i = start
        var missing = false
        while i < parts.count, let flag = option(parts, at: i) {
            i = flag.next
            guard let value = flag.repository else { continue }
            if namesForeignHost(value) { return .conflict }
            // Even a valid owner/repo may be the prefix of a different path.
            if NSMaxRange(parts[i - 1].range) == clippedEdge || repositoryFlag(value, pasted: false) == nil { missing = true }
        }
        return missing ? .missingFlagValue : nil
    }

    private static func commands(in text: String, startClipped: Bool, endClipped: Bool, strict: Bool = false) -> [Command] {
        guard text.contains("gh") else { return [] }
        let ns = text as NSString
        let parts = commandWords(text, strict: strict)
        var result: [Command] = []
        for start in parts.indices where parts[start].text == "gh" {
            if startClipped, parts[start].range.location == 0 { continue }
            var i = start + 1
            var repos: [String] = []
            var invalid = false
            var explicitHost = false
            var foreignHost = false
            var missingRepository = false
            func takeRepo(_ value: String) {
                let clipped = endClipped && NSMaxRange(parts[i - 1].range) == ns.length
                if !clipped, let flag = repositoryFlag(value, pasted: strict) {
                    repos.append(flag.repo)
                    explicitHost = explicitHost || flag.explicitHost
                } else {
                    invalid = true
                    if namesForeignHost(value) { foreignHost = true }
                    else { missingRepository = true }
                }
            }
            while i < parts.count, let flag = option(parts, at: i, strict: strict), let repo = flag.repository {
                i = flag.next
                takeRepo(repo)
            }
            guard i + 1 < parts.count else { continue }
            let family = parts[i].text
            let verb = commandVerb(parts[i + 1].text)
            let category: ScreenReferenceCategory
            if family == "pr", pullRequestCommands.contains(verb) { category = .pullRequest }
            else if family == "run", runCommands.contains(verb) { category = .workflowRun }
            else { continue }
            i += 2
            var ids: [Word] = []
            var unsupported = false
            while i < parts.count, ![";", "|", "&", "\n"].contains(parts[i].text) {
                if let flag = option(parts, at: i, strict: strict) {
                    i = flag.next
                    if let repo = flag.repository { takeRepo(repo) }
                    continue
                }
                let word = parts[i].text
                if let first = word.first, "-—–−".contains(first) { unsupported = true; i += 1; continue }
                if !word.isEmpty, word.allSatisfy({ $0.isASCII && $0.isNumber }) { ids.append(parts[i]) }
                else if strict { unsupported = true }
                i += 1
            }
            let end = i < parts.count ? parts[i].range.location : ns.length
            if ids.count == 1, !unsupported {
                if !strict, i + 1 < parts.count, parts[i].text == "\n" {
                    let warning = continuationWarning(parts, from: i + 1, clippedEdge: endClipped ? ns.length : nil)
                    foreignHost = foreignHost || warning == .conflict
                    missingRepository = missingRepository || warning == .missingFlagValue
                    invalid = invalid || warning != nil
                }
                if endClipped, NSMaxRange(ids[0].range) == ns.length { invalid = true }
                result.append(Command(category: category, verb: verb, number: ids[0], scope: repos, explicitHost: explicitHost, invalidScope: invalid,
                    foreignHost: foreignHost, missingRepository: missingRepository,
                    span: NSRange(location: parts[start].range.location, length: end - parts[start].range.location)))
            }
        }
        return result
    }

    private static func commandVerb(_ raw: String) -> String {
        raw.hasSuffix(":") ? String(raw.dropLast()) : raw
    }

    private static func mentionedNumber(_ reference: ClassifiedScreenReference) -> Int? {
        switch reference.token.kind {
        case let .bareNumber(number), let .hashNumber(number): return number
        default: return nil
        }
    }

    private static func repository(of spec: CandidateSpec?) -> String? {
        switch spec {
        case let .pullRequest(_, repo), let .workflowRun(_, repo): return repo
        default: return nil
        }
    }

    private static let canonicalRepos = Set(ProjectDescriptor.presentationHints.compactMap { CandidatePlanner.repo(for: $0.key) })

    private struct RepositoryScopes {
        var scopes: [String] = []
        var invalid = false
        var explicitHost = false
        private var sawRepository = false
        var projectOnly: Bool { !scopes.isEmpty && !sawRepository }

        mutating func addRepository(_ name: String, explicitHost: Bool) {
            scopes.append(name)
            sawRepository = true
            self.explicitHost = self.explicitHost || explicitHost
        }
    }

    private static func repositoryScopes(in lines: [OCRContextFragment], keys: ScreenProjectKeys?,
                                         startingWith neighbors: RepositoryScopes = RepositoryScopes()) -> RepositoryScopes {
        var result = neighbors
        for fragment in lines {
            let line = fragment.text
            let ns = line as NSString
            func complete(_ range: NSRange) -> Bool {
                !clippedStart(range, in: ns, clipped: fragment.startClipped) && !clippedEnd(range, in: ns, clipped: fragment.endClipped)
            }
            // The context window may cut through the host itself. Never
            // widen the lookup radius to complete it or borrow another URL.
            if fragment.startClipped && line.prefix(while: { !$0.isWhitespace }).contains("/") ||
                pathFragment.firstMatch(in: line, range: fullRange(line)) != nil {
                result.invalid = true
            }
            for match in originFragment.matches(in: line, range: fullRange(line)) {
                let piece = ns.substring(with: match.range).lowercased()
                if (piece.contains("://") || clippedEnd(match.range, in: ns, clipped: fragment.endClipped)),
                   "https://github.com".hasPrefix(piece) || "http://github.com".hasPrefix(piece) {
                    result.invalid = true
                }
            }
            for match in repoFlag.matches(in: line, range: fullRange(line)) {
                let raw = unquote(ns.substring(with: match.range(at: 1)))
                guard complete(match.range) else { result.invalid = true; continue }
                if let flag = repositoryFlag(raw, pasted: false) {
                    result.addRepository(flag.repo, explicitHost: flag.explicitHost)
                } else { result.invalid = true }
            }
            for match in repoStart.matches(in: line, range: fullRange(line)) {
                guard complete(match.range),
                      let path = screenPath(match.range, in: line, clipped: fragment.endClipped),
                      let scope = repoURL.firstMatch(in: line, options: .anchored, range: path),
                      complete(scope.range), completeGitHubSegment(scope.range, path: path, in: ns),
                      let repo = repository(ns.substring(with: scope.range(at: 1))) else {
                    result.invalid = true
                    continue
                }
                // A broken pull/run link cannot supply the scope for a
                // different mention in the same window either.
                if let reference = url.firstMatch(in: line, options: .anchored, range: path),
                   !completeGitHubSegment(reference.range, path: path, in: ns) {
                    result.invalid = true
                    continue
                }
                result.addRepository(repo, explicitHost: true)
            }
            // Only a known slug can supply scope. Check enclosing paths and
            // URLs once per fragment, keeping the original UTF-16 ranges.
            lazy var paths = containers.prefix(2).flatMap { $0.pattern.matches(in: line, range: fullRange(line)) }
            for match in slug.matches(in: line, range: fullRange(line)) {
                let raw = ns.substring(with: match.range(at: 1)).lowercased()
                guard canonicalRepos.contains(raw), complete(match.range) else { continue }
                let enclosing = paths.contains { NSIntersectionRange($0.range, match.range).length > 0 && $0.range != match.range }
                if !enclosing { result.addRepository(raw, explicitHost: false) }
            }
            for key in projectScopes(in: line, keys: keys, startClipped: fragment.startClipped, endClipped: fragment.endClipped) {
                if let repo = CandidatePlanner.repo(for: key) { result.scopes.append(repo) }
            }
        }
        return result
    }

    private static func namesForeignHost(_ value: String) -> Bool {
        let start = value.range(of: "://")?.upperBound ?? value.startIndex
        // An edge crop can remove the closing quote. Only ignore the
        // opening quote for the veto, never to validate a destination.
        let path = value[start...].drop(while: { $0 == "\"" || $0 == "'" })
        guard let slash = path.firstIndex(of: "/") else { return false }
        let host = path[..<slash]
        guard !host.isEmpty, host != ".", host != "..", host.lowercased() != "github.com" else { return false }
        // A two-part slug alone has no host. Dots cannot occur in an
        // owner, and a third path component makes the host explicit.
        return host.contains(".") || path[path.index(after: slash)...].contains("/")
    }

    private static func repositoryFlag(_ raw: String, pasted: Bool) -> (repo: String, explicitHost: Bool)? {
        let prefix = "github.com/"
        let qualified = raw.containsOnlyASCII && raw.lowercased().hasPrefix(prefix)
        let slug = qualified ? String(raw.dropFirst(prefix.count)) : raw
        guard let repo = repository(slug, pasted: pasted) else { return nil }
        return (repo, qualified)
    }

    // A dotted name in an explicit paste is literal. In OCR, repeated
    // dots may stand for truncated text even in the middle of a path.
    private static func repository(_ raw: String, pasted: Bool = false) -> String? {
        guard pasted || !raw.contains("..") else { return nil }
        return CandidatePlanner.validatedGitHubRepo(raw)
    }

    private static func clippedStart(_ range: NSRange, in line: NSString, clipped: Bool) -> Bool {
        // The first visible run could still be part of a URL or query.
        clipped && line.rangeOfCharacter(from: .whitespacesAndNewlines,
            range: NSRange(location: 0, length: range.location)).location == NSNotFound
    }

    private static func clippedEnd(_ range: NSRange, in line: NSString, clipped: Bool) -> Bool {
        let end = NSMaxRange(range)
        if end == line.length { return clipped }
        let suffix = line.substring(with: NSRange(location: end, length: min(2, line.length - end)))
        return suffix.hasPrefix("…") || suffix == ".."
    }

    /// Match the whole visible URL before trusting a project, number or repository.
    /// Keep UTF-16 offsets into the original OCR fragment. Paste still requires
    /// the complete input path and cannot borrow this prose punctuation rule.
    private static func screenPath(_ prefix: NSRange, in text: String, clipped: Bool) -> NSRange? {
        let line = text as NSString
        let leading = line.substring(to: prefix.location)
        // Allow surrounding markup, but never start in another token such as
        // an outer link's query, even when the scheme is outside the tile.
        var before = leading[...]
        if before.hasSuffix(":\""), (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil {
            // A complete JSON object can contain quoted URL fields without
            // any whitespace. Never infer a field from a cut-off query.
            before = ""
        } else if before.hasSuffix("href=\"") || before.hasSuffix("href='") {
            before = before.dropLast(6)
            guard before.last?.isWhitespace != false else { return nil }
        } else if before.hasSuffix("](") {
            guard let start = before.lastIndex(of: "[") else { return nil }
            before = before[..<start]
        }
        for c in before.reversed() {
            if c.isWhitespace { break }
            guard markupOpeners.contains(c) else { return nil }
        }
        guard let container = containers[0].pattern.matches(in: text, range: fullRange(text))
                .first(where: { $0.range.location == prefix.location }),
              !clipped || NSMaxRange(container.range) != line.length
        else { return nil }
        var visible = line.substring(with: container.range)[...]
        let punctuation = ".,;:!?`”’»“‘«›*}|…"
        var parentheses = 0, brackets = 0, dots = 0
        if let last = visible.last, ")]".contains(last) || punctuation.contains(last) || visible.hasSuffix("’s") {
            for c in visible {
                switch c {
                case "(": parentheses += 1
                case ")": parentheses -= 1
                case "[": brackets += 1
                case "]": brackets -= 1
                default: break
                }
            }
            while let c = visible.last {
                if c == ")", parentheses < 0 { parentheses += 1 }
                else if c == "]", brackets < 0 { brackets += 1 }
                else if visible.hasSuffix("’s") { visible.removeLast(2); continue }
                else if !punctuation.contains(c) { break }
                // An ellipsis can hide more digits or part of the repository.
                if c == "…" { return nil }
                if c == "." {
                    dots += 1
                    if dots > 1 { return nil }
                }
                visible.removeLast()
            }
        }
        let path = visible.prefix { $0 != "?" && $0 != "#" }
        return NSRange(location: prefix.location, length: path.utf16.count)
    }

    private static func completeGitHubSegment(_ prefix: NSRange, path: NSRange, in text: NSString) -> Bool {
        let remaining = NSMaxRange(path) - NSMaxRange(prefix)
        guard remaining > 0 else { return remaining == 0 }
        let tail = text.substring(with: NSRange(location: NSMaxRange(prefix), length: remaining))
        guard tail.hasPrefix("/") else { return false }
        let segments = tail.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return segments.enumerated().allSatisfy { index, segment in
            (segment.isEmpty && index == segments.count - 1) ||
                (!segment.isEmpty && segment != "." && segment != ".." &&
                 segment.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.~".contains($0)) })
        }
    }

    private static func projectScopes(in text: String, keys: ScreenProjectKeys?, startClipped: Bool, endClipped: Bool) -> [String] {
        guard let keys else { return [] }
        let matches = keys.word.matches(in: text, range: fullRange(text))
        lazy var protected = spans(containers, in: text)
        return matches.compactMap {
            let key = (text as NSString).substring(with: $0.range)
            guard keys.names.contains(key),
                  !clippedStart($0.range, in: text as NSString, clipped: startClipped),
                  !clippedEnd($0.range, in: text as NSString, clipped: endClipped),
                  overlaps($0.range, protected) == nil else { return nil }
            return key
        }
    }

    private static func contextNeighbors(of index: Int, in fragments: [OCRContextFragment]) -> (lines: [OCRContextFragment], next: Int?, sameRow: Bool) {
        let target = fragments[index]
        var sameRow: [OCRContextFragment] = []
        var preceding = 0
        var above: (OCRContextFragment, Double)?
        var below: (OCRContextFragment, Double)?
        for (otherIndex, other) in fragments.enumerated() where otherIndex != index && other.contextGroup == target.contextGroup {
            guard let a = target.region, let b = other.region else {
                if target.region == nil, other.region == nil, abs(other.lineIndex - target.lineIndex) == 1 {
                    if other.lineIndex < target.lineIndex { above = (other, 1) } else { below = (other, 1) }
                }
                continue
            }
            let h = max(a.height, b.height)
            guard h > 0 else { continue }
            let vertical = abs((a.y + a.height / 2) - (b.y + b.height / 2))
            // Both neighbor rules exclude distant rows. Count graphemes only for rows in reach.
            guard vertical <= h * 2.2 else { continue }
            let charWidth = max(a.width / Double(max(1, target.text.count)), b.width / Double(max(1, other.text.count)))
            let horizontal = max(0, max(a.x, b.x) - min(a.x + a.width, b.x + b.width))
            if vertical <= h * 0.4, horizontal <= min(0.04, charWidth * 3) {
                if b.x <= a.x { preceding += 1 }
                sameRow.append(other)
                continue
            }
            let overlap = min(a.x + a.width, b.x + b.width) - max(a.x, b.x)
            guard vertical > h * 0.4,
                  abs(a.x - b.x) <= min(0.05, charWidth * 4),
                  overlap >= min(a.width, b.width) * 0.6 else { continue }
            if b.y > a.y, above == nil || vertical < above!.1 { above = (other, vertical) }
            if b.y < a.y, below == nil || vertical < below!.1 { below = (other, vertical) }
        }
        // Reuse the row decision above even when the glyph heights differ.
        // Only the closest following box may continue a command.
        sameRow.sort { ($0.region?.x ?? 0) < ($1.region?.x ?? 0) }
        let lines = sameRow + [above?.0, below?.0].compactMap { $0 }
        let right = preceding < sameRow.count ? preceding : nil
        return (lines, right ?? (below == nil ? nil : lines.count - 1), right != nil)
    }

    private static func isBefore(_ other: OCRContextFragment, _ target: OCRContextFragment) -> Bool {
        if let a = other.region, let b = target.region {
            return a.y > b.y + b.height * 0.4 || (abs(a.y - b.y) < b.height * 0.4 && a.x < b.x)
        }
        return other.lineIndex < target.lineIndex
    }
    private static func fullRange(_ text: String) -> NSRange { NSRange(location: 0, length: (text as NSString).length) }
    private static func unquote(_ text: String) -> String {
        if text.count >= 2, (text.first == "\"" && text.last == "\"") || (text.first == "'" && text.last == "'") { return String(text.dropFirst().dropLast()) }
        return text
    }
    private static func spans(_ rules: [Noise], in text: String) -> [(NSRange, String)] {
        rules.flatMap { rule in rule.pattern.matches(in: text, range: fullRange(text)).map { ($0.range, rule.reason) } }
    }
    private static func overlaps(_ range: NSRange, _ spans: [(NSRange, String)]) -> String? {
        spans.first { NSIntersectionRange(range, $0.0).length > 0 }?.1
    }
}
