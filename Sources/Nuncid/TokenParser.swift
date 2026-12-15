import Foundation

/// Geometry is deliberately expressed in normalized capture coordinates so the resolver does
/// not depend on Vision, AppKit, or the scan overlay's concrete observation type.
struct OCRNormalizedRegion: Hashable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct OCRContextFragment: Hashable, Sendable {
    let text: String
    let lineIndex: Int
    let order: Int
    let confidence: Double?
    let region: OCRNormalizedRegion?
    /// Window/block ownership when available; different groups never share context.
    let contextGroup: Int?
    let startClipped: Bool
    let endClipped: Bool

    var hasASCIIDigit: Bool { text.utf8.contains { (48...57).contains($0) } }

    init(
        text: String,
        lineIndex: Int,
        order: Int,
        confidence: Double? = nil,
        region: OCRNormalizedRegion? = nil,
        contextGroup: Int? = nil,
        startClipped: Bool = false,
        endClipped: Bool = false
    ) {
        self.text = text
        self.lineIndex = lineIndex
        self.order = order
        self.confidence = confidence
        self.region = region
        self.contextGroup = contextGroup
        self.startClipped = startClipped
        self.endClipped = endClipped
    }
}

struct OCRContextInput: Hashable, Sendable {
    let fragments: [OCRContextFragment]

    init(fragments: [OCRContextFragment]) { self.fragments = fragments }

    init(lines: [String]) {
        fragments = lines.enumerated().map {
            OCRContextFragment(text: $0.element, lineIndex: $0.offset, order: $0.offset)
        }
    }
}

struct NearbyToken: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case issueKey(project: String, number: Int)
        case hashNumber(Int)
        case bareNumber(Int)
        case version
    }
    let raw: String
    let kind: Kind
    let sourceOrder: Int
    let fragmentIndex: Int
    let lineIndex: Int
    let characterOffset: Int
    let confidence: Double?
    let region: OCRNormalizedRegion?

    init(
        raw: String,
        kind: Kind,
        sourceOrder: Int,
        fragmentIndex: Int = 0,
        lineIndex: Int = 0,
        characterOffset: Int = 0,
        confidence: Double? = nil,
        region: OCRNormalizedRegion? = nil
    ) {
        self.raw = raw
        self.kind = kind
        self.sourceOrder = sourceOrder
        self.fragmentIndex = fragmentIndex
        self.lineIndex = lineIndex
        self.characterOffset = characterOffset
        self.confidence = confidence
        self.region = region
    }
}

extension String {
    var containsOnlyASCII: Bool { utf8.allSatisfy { $0 < 128 } }
}

enum TokenParser {
    private static let keyRegex = try! NSRegularExpression(
        pattern: #"\b([A-Za-z][A-Za-z0-9]{1,11})-([0-9]+)\b"#
    )

    // Check original bytes before uppercasing or comparing. For example,
    // Swift considers the Kelvin sign and ASCII K equal even as map keys.
    // OCR input may contain padding. Stored and returned numbers may not.
    static func canonicalIssueKey(_ text: String) -> String? {
        guard text.utf8.count <= 32, text.containsOnlyASCII else { return nil }
        let range = NSRange(location: 0, length: text.utf8.count)
        guard let match = keyRegex.firstMatch(in: text, options: .anchored, range: range), match.range == range else { return nil }
        let digits = (text as NSString).substring(with: match.range(at: 2))
        guard digits.first != "0", Int(digits) != nil else { return nil }
        return text.uppercased()
    }

    private static let hashRegex = try! NSRegularExpression(pattern: #"#([0-9]+)\b"#)
    private static let versionRegex = try! NSRegularExpression(pattern: #"\b[0-9]+\.[0-9]+(?:\.[0-9]+)+\b"#)
    private static let bareRegex = try! NSRegularExpression(pattern: #"(?<![A-Z0-9#.-])\b[0-9]+\b(?![.-])"#)

    static func parse(_ strings: [String]) -> [NearbyToken] {
        parse(OCRContextInput(lines: strings))
    }

    static func parse(_ input: OCRContextInput) -> [NearbyToken] {
        var result: [NearbyToken] = []
        for (fragmentIndex, fragment) in input.fragments.enumerated() {
            guard fragment.hasASCIIDigit else { continue }
            let string = fragment.text
            let ns = string as NSString
            var occupied: [NSRange] = []
            func add(
                _ regex: NSRegularExpression,
                _ make: (NSTextCheckingResult, String) -> NearbyToken.Kind?
            ) {
                for match in regex.matches(in: string, range: NSRange(location: 0, length: ns.length)) {
                    guard !occupied.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
                    let raw = ns.substring(with: match.range)
                    guard let kind = make(match, raw) else { continue }
                    result.append(NearbyToken(
                        raw: raw,
                        kind: kind,
                        sourceOrder: fragment.order * 1_000_000 + match.range.location,
                        fragmentIndex: fragmentIndex,
                        lineIndex: fragment.lineIndex,
                        characterOffset: match.range.location,
                        confidence: fragment.confidence,
                        region: fragment.region
                    ))
                    occupied.append(match.range)
                }
            }
            add(keyRegex) { match, _ in
                guard let n = Int(ns.substring(with: match.range(at: 2))) else { return nil }
                return .issueKey(project: ns.substring(with: match.range(at: 1)).uppercased(), number: n)
            }
            add(hashRegex) { match, _ in Int(ns.substring(with: match.range(at: 1))).map(NearbyToken.Kind.hashNumber) }
            add(versionRegex) { _, _ in .version }
            add(bareRegex) { _, raw in Int(raw).map(NearbyToken.Kind.bareNumber) }
        }
        var seen = Set<String>()
        return result.sorted { $0.sourceOrder < $1.sourceOrder }
            .filter { seen.insert("\($0.kind):\($0.raw):\($0.fragmentIndex):\($0.characterOffset)").inserted }
    }
}

enum CandidatePlanner {
    static var projectKeys: Set<String> { Set(ProjectDescriptor.known.map(\.key)) }

    /// Explicit GitHub CLI/URL scope only. Reject hosts, paths, shell syntax,
    /// empty components and option-like owner names before constructing argv.
    static func validatedGitHubRepo(_ raw: String) -> String? {
        guard raw.containsOnlyASCII else { return nil }
        let value = raw.lowercased()
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].range(of: #"^[a-z0-9](?:[a-z0-9-]{0,37}[a-z0-9])?$"#, options: .regularExpression) != nil,
              parts[1].range(of: #"^[a-z0-9_.-]{1,100}$"#, options: .regularExpression) != nil,
              parts[1] != ".", parts[1] != ".." else { return nil }
        let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : String(parts[1])
        guard !repo.isEmpty, repo != ".", repo != ".." else { return nil }
        return "\(parts[0])/\(repo)"
    }

    static func tracker(for project: String, context: ResolutionContext) -> Tracker {
        TrackerDirectory.shared.routes(for: project, preferred: context.lastSeenTracker).first ?? context.lastSeenTracker
    }

    static func candidates(for token: NearbyToken, context: ResolutionContext) -> [CandidateSpec] {
        switch token.kind {
        case let .issueKey(project, number):
            let key = "\(project)-\(number)"
            return TrackerDirectory.shared.routes(for: project, preferred: context.lastSeenTracker)
                .map { .issue(tracker: $0, key: key) }
        case let .hashNumber(number), let .bareNumber(number):
            let first = context.lastSeenTracker
            let firstProject = context.rememberedProject(for: first)
            let configured = TrackerDirectory.shared.connections.map(\.tracker)
            let trackers = configured.filter { $0 == first } + configured.filter { $0 != first }
            var candidates: [CandidateSpec] = trackers.compactMap { tracker in
                context.rememberedProject(for: tracker).map { .issue(tracker: tracker, key: "\($0)-\(number)") }
            }
            if let firstProject, let repo = repo(for: firstProject) {
                candidates.append(.pullRequest(number: number, repo: repo))
            }
            return candidates
        case .version: return []
        }
    }

    static func repo(for project: String) -> String? {
        switch project {
        case "NUNCID", "GLINT": return "markus-barta/nuncid"
        case "PAI": return "inspr-at/paimos"
        case "HAUSV": return "inspr-at/hausv-org"
        case "PHAROS": return "inspr-at/pharos"
        case "JANUS": return "inspr-at/janus"
        case "START": return "augmentoring-team/start-agm-com"
        case "INSPR": return "inspr-at/inspr"
        default: return nil
        }
    }
}
