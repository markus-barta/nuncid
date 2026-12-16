import Carbon
import Foundation

struct Tracker: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: String
    init?(rawValue: String) {
        guard rawValue.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z"#, options: .regularExpression) != nil else { return nil }
        self.rawValue = rawValue
    }
    static let ppm = Tracker(rawValue: "ppm")!
    static let pma = Tracker(rawValue: "pma")!
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let tracker = Tracker(rawValue: value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid instance name")
        }
        self = tracker
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct HotKeyModifiers: OptionSet, Codable, Hashable {
    let rawValue: UInt32

    static let command = HotKeyModifiers(rawValue: 1 << 0)
    static let option = HotKeyModifiers(rawValue: 1 << 1)
    static let control = HotKeyModifiers(rawValue: 1 << 2)
    static let shift = HotKeyModifiers(rawValue: 1 << 3)

    var carbonValue: UInt32 {
        var value: UInt32 = 0
        if contains(.command) { value |= UInt32(cmdKey) }
        if contains(.option) { value |= UInt32(optionKey) }
        if contains(.control) { value |= UInt32(controlKey) }
        if contains(.shift) { value |= UInt32(shiftKey) }
        return value
    }

    var label: String {
        var value = ""
        if contains(.control) { value += "⌃" }
        if contains(.option) { value += "⌥" }
        if contains(.shift) { value += "⇧" }
        if contains(.command) { value += "⌘" }
        return value
    }
}

struct HotKey: Codable, Hashable {
    let keyCode: UInt32
    let modifiers: HotKeyModifiers
    let keyLabel: String

    static let inspect = HotKey(keyCode: 49, modifiers: [.option], keyLabel: "Space")
    static let pin = HotKey(keyCode: 49, modifiers: [.option, .shift], keyLabel: "Space")

    var label: String { modifiers.label + keyLabel }

    /// The key label can change with the keyboard layout. Compare exactly
    /// what RegisterEventHotKey receives without changing stored equality.
    func conflicts(with other: HotKey?) -> Bool {
        guard let other else { return false }
        return keyCode == other.keyCode && modifiers.carbonValue == other.modifiers.carbonValue
    }

    private static let functionKeyLabels: [UInt32: String] = [
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
        UInt32(kVK_F13): "F13", UInt32(kVK_F14): "F14", UInt32(kVK_F15): "F15", UInt32(kVK_F16): "F16",
        UInt32(kVK_F17): "F17", UInt32(kVK_F18): "F18", UInt32(kVK_F19): "F19", UInt32(kVK_F20): "F20"
    ]

    static func functionKeyLabel(for keyCode: UInt32) -> String? {
        functionKeyLabels[keyCode]
    }

    var isSafeGlobalShortcut: Bool {
        return Self.functionKeyLabel(for: keyCode) != nil || !modifiers.intersection([.command, .option, .control]).isEmpty
    }
}

enum ShortcutCaptureDecision: Equatable {
    case cancel
    case clear
    case rejectUnsafe
    case rejectDuplicate
    case accept(HotKey)
}

enum ShortcutCapturePolicy {
    static func decision(for candidate: HotKey, forbiddenHotKey: HotKey?) -> ShortcutCaptureDecision {
        if candidate.keyCode == UInt32(kVK_Escape) { return .cancel }
        if candidate.keyCode == UInt32(kVK_Delete) || candidate.keyCode == UInt32(kVK_ForwardDelete) { return .clear }
        guard candidate.isSafeGlobalShortcut else { return .rejectUnsafe }
        guard !candidate.conflicts(with: forbiddenHotKey) else { return .rejectDuplicate }
        return .accept(candidate)
    }
}

struct NuncidPreferences: Equatable {
    var inspectHotKey: HotKey?
    var pinHotKey: HotKey?

    static func load(defaults: UserDefaults = .standard) -> NuncidPreferences {
        return NuncidPreferences(
            inspectHotKey: decodeHotKey(key: "inspectHotKey", fallback: .inspect, defaults: defaults),
            pinHotKey: decodeHotKey(key: "pinHotKey", fallback: .pin, defaults: defaults)
        )
    }

    static func save(_ hotKey: HotKey?, key: String, defaults: UserDefaults = .standard) {
        if let hotKey, let data = try? JSONEncoder().encode(hotKey) {
            defaults.set(data, forKey: key)
        } else {
            defaults.set(Data(), forKey: key)
        }
    }

    static func shortcutsConflict(inspect: HotKey?, pin: HotKey?) -> Bool {
        inspect?.conflicts(with: pin) == true
    }

    private static func decodeHotKey(key: String, fallback: HotKey, defaults: UserDefaults) -> HotKey? {
        guard defaults.object(forKey: key) != nil else { return fallback }
        guard let data = defaults.data(forKey: key), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(HotKey.self, from: data)
    }
}

struct TicketLine: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let key: String
    let state: String
    let title: String
    let source: String
    let metadata: String
    let detail: String
    let destination: String?

    init(key: String, state: String, title: String, source: String, metadata: String = "", detail: String = "", destination: String? = nil, identity: String? = nil) {
        self.id = identity ?? "\(source):\(key)"
        self.key = key
        self.state = state
        self.title = title
        self.source = source
        self.metadata = metadata
        self.detail = detail
        self.destination = destination
    }

    private var gitHubRepository: String? {
        guard source == "gh", let first = metadata.split(separator: "·", maxSplits: 1, omittingEmptySubsequences: false).first else {
            return nil
        }
        return CandidatePlanner.validatedGitHubRepo(first.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var verifiedRepository: String? {
        guard source == "gh", destinationURL != nil else { return nil }
        return gitHubRepository
    }

    var workflowRunTarget: URL? {
        guard key.hasPrefix("Run "), let number = Int(key.dropFirst(4)), number > 0, key == "Run \(number)",
              let repo = gitHubRepository, id == CandidateSpec.workflowRun(id: number, repo: repo).cacheKey else { return nil }
        return GitHubRunPreview.canonicalURL(destination, id: number, repo: repo)
    }

    /// Legacy cards have a repository in the first metadata field and may
    /// lack a URL. Never follow a supplied link that contradicts the card.
    var pullRequestTarget: (identity: String, url: URL)? {
        guard key.hasPrefix("#"), let number = Int(key.dropFirst()),
              number > 0, key == "#\(number)",
              let repo = gitHubRepository else { return nil }
        let identity = CandidateSpec.pullRequest(number: number, repo: repo).cacheKey
        let expected = "https://github.com/\(repo)/pull/\(number)"
        guard id.containsOnlyASCII, id == "gh:\(key)" || id.lowercased() == identity,
              destination.map({ $0.containsOnlyASCII && $0.lowercased() == expected }) ?? true,
              let url = URL(string: expected) else { return nil }
        return (identity, url)
    }

    var destinationURL: URL? {
        switch source.lowercased() {
        case "gh":
            if key.hasPrefix("#") || id.hasPrefix("pr:") { return pullRequestTarget?.url }
            return workflowRunTarget
        default:
            // Cached cards follow current Settings, including endpoint migration,
            // primary changes, and deliberately unconfigured browser links.
            guard TokenParser.canonicalIssueKey(key) == key,
                  let connection = TrackerDirectory.shared.connections.first(where: { $0.id == source }),
                  let destination = connection.destination(key: key) else { return nil }
            return URL(string: destination)
        }
    }
}

enum HoverResultPolicy {
    static let maximumResults = 12

    static func visible(from groups: [[TicketLine]], limit: Int = maximumResults) -> [TicketLine] {
        guard limit > 0 else { return [] }
        let count = min(limit, groups.reduce(0) { $0 + $1.count })
        var seen = Set<String>(minimumCapacity: count)
        var lines: [TicketLine] = []
        lines.reserveCapacity(count)
        for group in groups {
            for line in group where !line.key.isEmpty && seen.insert(line.id).inserted {
                lines.append(line)
                if lines.count == limit { return lines }
            }
        }
        return lines
    }
}

struct ResolutionContext: Equatable, Sendable {
    var lastSeenTracker: Tracker
    var ppmProject: String?
    var pmaProject: String?
    var additionalProjects: [String: String] = [:]

    static func load(defaults: UserDefaults = .standard) -> ResolutionContext {
        ResolutionContext(
            lastSeenTracker: recordedTracker(defaults: defaults) ?? .ppm,
            ppmProject: defaults.string(forKey: "lastPPMProject"),
            pmaProject: defaults.string(forKey: "lastPMAProject"),
            additionalProjects: defaults.dictionary(forKey: "lastAdditionalProjects") as? [String: String] ?? [:]
        )
    }

    static let storedKeys = ["lastSeenTracker", "lastPPMProject", "lastPMAProject", "lastAdditionalProjects"]

    func rememberedProject(for tracker: Tracker) -> String? {
        if tracker == .ppm { return ppmProject }
        if tracker == .pma { return pmaProject }
        return additionalProjects[tracker.rawValue]
    }

    // A legacy tracker name can belong to a different ticket. It remains
    // readable as a preference but cannot authorize a saved number.
    static func recordedTracker(defaults: UserDefaults) -> Tracker? {
        let value = defaults.dictionary(forKey: "lastSeenTracker")?["tracker"] as? String
            ?? defaults.string(forKey: "lastSeenTracker")
        return value.flatMap(Tracker.init(rawValue:))
    }
}

struct PinnedTicketContext: Equatable, Sendable {
    var project: String
    var number: Int?

    /// Only a saved pin can supply a project when the card is empty.
    /// A tracker preference or a historical default is not a pin.
    static func load(defaults: UserDefaults = .standard) -> PinnedTicketContext? {
        guard let project = defaults.object(forKey: "pinnedProject") as? String,
              TokenParser.canonicalIssueKey("\(project)-1") != nil else { return nil }
        let number = defaults.object(forKey: "pinnedNumber") as? Int
        return PinnedTicketContext(project: project.uppercased(), number: number.flatMap { $0 > 0 ? $0 : nil })
    }

    func verifiedTracker(defaults: UserDefaults) -> Tracker? {
        guard let number, let saved = defaults.dictionary(forKey: "lastSeenTracker") as? [String: String],
              saved["ticket"] == "\(project)-\(number)", let tracker = saved["tracker"] else { return nil }
        return Tracker(rawValue: tracker)
    }

    func persist(defaults: UserDefaults = .standard, verifiedBy tracker: Tracker? = nil) {
        // Keep one binding in the existing slot. Older versions of Forget
        // clear it too. A project alone never retains the old ticket key.
        if let tracker, let number {
            defaults.set(["ticket": "\(project)-\(number)", "tracker": tracker.rawValue], forKey: "lastSeenTracker")
        } else if let last = ResolutionContext.recordedTracker(defaults: defaults) {
            defaults.set(last.rawValue, forKey: "lastSeenTracker")
        } else {
            defaults.removeObject(forKey: "lastSeenTracker")
        }
        defaults.set(project, forKey: "pinnedProject")
        if let number { defaults.set(number, forKey: "pinnedNumber") }
        else { defaults.removeObject(forKey: "pinnedNumber") }
    }

    static let storedKeys = ["pinnedProject", "pinnedNumber"]
}

enum CandidateSpec: Hashable, Sendable {
    case issue(tracker: Tracker, key: String)
    case pullRequest(number: Int, repo: String)
    case workflowRun(id: Int, repo: String)
    var cacheKey: String {
        switch self {
        case let .issue(tracker, key): return "issue:\(tracker.rawValue):\(key)"
        case let .pullRequest(number, repo): return "pr:\(repo):\(number)"
        case let .workflowRun(id, repo): return "run:\(repo):\(id)"
        }
    }
}

/// Only fixed recovery text may be displayed for rejected input. In
/// particular a malformed URL or command must never be shown back.
enum EntryGuidance: String {
    case incomplete = "Paste one ticket key, like ABC-42."
    case unsupportedLink = "Unsupported link. Paste the ticket key."
    case ambiguousLink = "Tracker unclear. Paste the ticket key."
    case pullRequest = "Paste the full GitHub pull request link."
    case project = "Include the project, like ABC-42."
    case screenIssue = "Type a project or paste a ticket link."
    case workflow = "Paste the full GitHub workflow run link."
    case gitHub = "Type ABC-42 or paste a GitHub link."
    case number = "Enter a ticket number first."
    case noProjects = "Refresh projects in Settings → Trackers."
}

enum PinnedInputEvent {
    case digits(String)
    case letters(String)
    case hyphen
    case backspace
    case submit
    case escape
    case paste(String)
    case text(String)

    static func typed(_ characters: String) -> Self? {
        // AppKit also uses character strings for navigation and function keys.
        guard characters.unicodeScalars.contains(where: {
            $0.value >= 32 && $0.value != 127 && !(0xF700...0xF8FF).contains($0.value)
        }) else { return nil }
        if characters == "-" { return .hyphen }
        if characters.allSatisfy(\.isNumber) { return .digits(characters) }
        if characters.allSatisfy(\.isLetter) { return .letters(characters) }
        // Never filter an event down to a different, valid ticket.
        return .text(characters)
    }
}

enum PanelInteractionState {
    case hidden, temporary, pinnedInactive, pinnedActive

    init(visible: Bool, pinned: Bool, focused: Bool) {
        if pinned { self = focused ? .pinnedActive : .pinnedInactive }
        else { self = visible ? .temporary : .hidden }
    }
}
enum PinCommandAction: Equatable { case openPinned, pinTemporary, focusPinned, closePinned }

enum PinCommandPolicy {
    static func shortcutHint(for state: PanelInteractionState, label: String?, detectionEnabled: Bool) -> String? {
        guard let label, !label.isEmpty else { return nil }
        switch action(for: state) {
        case .openPinned: return nil
        case .pinTemporary: return "\(label)  Pin"
        case .focusPinned: return "\(label)  Focus"
        case .closePinned: return detectionEnabled ? "\(label)  Unpin" : "\(label)  Unpin & close"
        }
    }

    static func action(for state: PanelInteractionState) -> PinCommandAction {
        switch state {
        case .hidden: return .openPinned
        case .temporary: return .pinTemporary
        case .pinnedInactive: return .focusPinned
        case .pinnedActive: return .closePinned
        }
    }
}

enum CircularNavigation {
    static func advancedIndex(current: Int, direction: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return (current + direction % count + count) % count
    }
}

enum PanelPlacement {
    static func clamped(origin: CGPoint, size: CGSize, visibleFrame: CGRect, inset: CGFloat = 8) -> CGPoint {
        CGPoint(
            x: min(max(origin.x, visibleFrame.minX + inset), visibleFrame.maxX - size.width - inset),
            y: min(max(origin.y, visibleFrame.minY + inset), visibleFrame.maxY - size.height - inset)
        )
    }

    /// Keeps the top-right corner fixed so zoom controls stay under the pointer.
    static func topRightAnchored(current: CGRect, newSize: CGSize, visibleFrame: CGRect) -> CGPoint {
        clamped(
            origin: CGPoint(x: current.maxX - newSize.width, y: current.maxY - newSize.height),
            size: newSize,
            visibleFrame: visibleFrame
        )
    }
}

struct PinnedEditState: Equatable {
    enum Channel { case number, project, literal, none }

    enum NumberProblem: String, Error {
        case zero = "At least 1"
        case overflow = "Too large"
        case digits = "Use 0–9"
    }

    // Reject the whole draft. Dropping a digit could open a different ticket.
    static func ticketNumber(_ text: String) -> Result<Int, NumberProblem> {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return .failure(.digits) }
        guard let number = Int(text) else { return .failure(.overflow) }
        return number > 0 ? .success(number) : .failure(.zero)
    }

    var numberBuffer: String?
    var projectQuery = ""
    private(set) var literal: String?
    // A project can be applied before the old ticket leaves the screen.
    // Digits follow that match. A hyphen must reuse only what was typed.
    private(set) var appliedProject: String?
    private var appliedPrefix = ""
    var canContinueWithHyphen: Bool { !appliedPrefix.isEmpty }
    var hasInput: Bool { literal != nil || numberBuffer?.isEmpty == false || !projectQuery.isEmpty }

    var completeKey: (project: String, number: Int)? {
        guard let literal, literal.utf8.count <= 32,
              let value = TokenParser.parse([literal]).first, value.raw == literal,
              case let .issueKey(project, number) = value.kind, number > 0 else { return nil }
        return (project, number)
    }

    mutating func rememberProject(_ project: String, typedPrefix: String = "") {
        appliedProject = project
        appliedPrefix = typedPrefix
    }

    mutating func finishedProjectLookup() { appliedProject = nil }

    mutating func endContinuation(lookupPending: Bool = false) {
        appliedPrefix = ""
        if !lookupPending, numberBuffer?.isEmpty != false { appliedProject = nil }
    }

    private var hasSeparatedNumber: Bool {
        numberBuffer?.allSatisfy(\.isNumber) == false
    }

    mutating func appendHyphen() { appendText("-") }

    mutating func appendText(_ value: String) {
        if literal != nil { literal?.append(value); return }
        if value == " ", !projectQuery.isEmpty {
            projectQuery.append(value)
            return
        }
        // A malformed number still owns its previewed route. Keep the whole
        // edit there until corrected, including a keypad decimal separator.
        if numberBuffer?.isEmpty == false, value != "-" || hasSeparatedNumber {
            numberBuffer?.append(value)
            return
        }
        if value != "-", projectQuery.isEmpty {
            // Correcting a separator that interrupted a pending read must
            // resume that project, even while the old card is still visible.
            literal = value
            return
        }
        let prefix = projectQuery.isEmpty ? appliedPrefix + (numberBuffer ?? "") : projectQuery
        clear()
        literal = (prefix.containsOnlyASCII ? prefix.uppercased() : prefix) + value
    }

    mutating func appendDigits(_ value: String) {
        if literal != nil { literal?.append(value); return }
        if !projectQuery.isEmpty { projectQuery += value; return }
        numberBuffer = (numberBuffer ?? "") + value
    }

    mutating func appendLetters(_ value: String) {
        if literal != nil {
            literal?.append(value.containsOnlyASCII ? value.uppercased() : value)
            return
        }
        if hasSeparatedNumber {
            numberBuffer?.append(value)
            return
        }
        numberBuffer = nil
        if projectQuery.isEmpty { endContinuation() }
        projectQuery += value
    }

    mutating func backspace() -> Channel {
        if var text = literal {
            text.removeLast()
            literal = text.isEmpty ? nil : text
            return .literal
        }
        if !projectQuery.isEmpty {
            projectQuery.removeLast(); return .project
        }
        if var value = numberBuffer, !value.isEmpty {
            value.removeLast(); numberBuffer = value; return .number
        }
        return .none
    }

    mutating func clear() { self = Self() }
}

struct ProjectDescriptor: Hashable, Identifiable, Codable, Sendable {
    let key: String
    let name: String
    let aliases: [String]
    let tracker: Tracker
    var id: String { "\(tracker.rawValue):\(key)" }

    static var known: [ProjectDescriptor] { TrackerDirectory.shared.projects }
    // Names/aliases are presentation hints only; they never authorize a route.
    static let presentationHints: [ProjectDescriptor] = [
        .init(key: "NUNCID", name: "Nuncid", aliases: ["nuncid", "nun sid", "identify now", "ticket lens"], tracker: .ppm),
        // Retain OCR/history resolution for old ticket keys; hide from selection.
        .init(key: "GLINT", name: "Glint (historical)", aliases: ["glint"], tracker: .ppm),
        .init(key: "HAUSV", name: "Hausverwaltung", aliases: ["hausv", "hausverwaltung"], tracker: .ppm),
        .init(key: "INSPR", name: "Inspr", aliases: ["inspr", "inspire"], tracker: .ppm),
        .init(key: "JANUS", name: "Janus", aliases: ["janus"], tracker: .ppm),
        .init(key: "PAI", name: "Paimos", aliases: ["pai", "paimos", "ppm"], tracker: .ppm),
        .init(key: "PHAROS", name: "Pharos", aliases: ["pharos", "pharos crm"], tracker: .ppm),
        .init(key: "START", name: "Start AGM", aliases: ["start", "start agm"], tracker: .pma),
    ]
    static func isSelectableKey(_ key: String) -> Bool { key != "GLINT" }
    var isSelectable: Bool { Self.isSelectableKey(key) }
    static var selectable: [ProjectDescriptor] { selectable(from: known) }
    static func selectable(from projects: [ProjectDescriptor]) -> [ProjectDescriptor] {
        projects.filter { $0.isSelectable }.map { project in
            project.key == "NUNCID"
                ? ProjectDescriptor(key: project.key, name: project.name, aliases: project.aliases + ["glint"], tracker: project.tracker)
                : project
        }
    }
}

enum ProjectMatcher {
    static func compactKey(_ literal: String?) -> String? {
        guard let literal, literal.utf8.contains(UInt8(ascii: " ")) else { return literal }
        return literal.filter { $0 != " " }
    }

    static func cycle(_ direction: Int, projects: [ProjectDescriptor], current: String, tracker: Tracker?) -> ProjectDescriptor? {
        // Search aliases are irrelevant to arrows. Prefer the visible
        // tracker, then the first owner of the key, then the first project.
        guard let first = projects.firstIndex(where: { $0.isSelectable }) else { return nil }
        var matched: Int?
        for i in projects.indices where projects[i].key == current && projects[i].isSelectable {
            if matched == nil { matched = i }
            if tracker == nil || projects[i].tracker == tracker {
                matched = i
                break
            }
        }
        let index = matched ?? first
        if direction < 0 {
            let end = index == first ? projects.endIndex : index
            return projects[..<end].last(where: { $0.isSelectable })
        }
        return projects[(index + 1)...].first(where: { $0.isSelectable }) ?? projects[first]
    }

    /// One immutable set of search terms per directory revision. Keep
    /// duplicate owners and their order. A tie always keeps the first result.
    struct Index {
        let locale: Locale
        private let projects: [ProjectDescriptor]
        private let terms: [[String]]

        init(_ projects: [ProjectDescriptor], locale: Locale = .current) {
            self.locale = locale
            self.projects = projects
            terms = projects.map { project in
                ([project.key, project.name] + project.aliases).map { normalize($0, locale: locale) }
            }
        }

        struct Suggestion {
            let project: ProjectDescriptor
            let canApplyAutomatically: Bool
        }

        func bestMatch(for rawQuery: String, current: String? = nil) -> ProjectDescriptor? {
            suggestion(for: rawQuery, current: current)?.project
        }

        // An exact term beats every fuzzy score, even with current-project
        // bias. A shared key may have a different alias on its second owner.
        private func ranked(_ query: String, current: String?) -> (index: Int, supported: Bool)? {
            if let first = terms.firstIndex(where: { $0.contains(query) }) {
                if let current, projects[first].key != current,
                   let preferred = projects.indices.suffix(from: first + 1).first(where: {
                       projects[$0].key == current && terms[$0].contains(query)
                   }) {
                    return (preferred, true)
                }
                return (first, true)
            }
            let length = query.count
            var winner: (index: Int, score: Int)?
            var best = Int.min
            for (index, project) in projects.enumerated() {
                let bias = project.key == current ? 5 : 0
                for term in terms[index] {
                    // For a prefix or subsequence, insertion alone is
                    // optimal: distance equals the length difference.
                    let delta = term.count - length
                    let ceiling = max(0, 1_000 - 93 * abs(delta))
                    let score: Int
                    if term.hasPrefix(query) {
                        score = ceiling + 5_000 - delta * 10
                    } else if delta > 0, best < ceiling + 2_000 + bias, isSubsequence(query, of: term) {
                        score = ceiling + 2_000
                    } else {
                        guard best < ceiling + bias else { continue }
                        score = ceiling == 0 ? 0 : max(0, 1_000 - damerauLevenshtein(query, term) * 85 - abs(delta) * 8)
                    }
                    if score + bias > best {
                        best = score + bias
                        winner = (index, score)
                    }
                }
            }
            guard let winner else { return nil }
            // Current-project bias breaks ties. It must not turn a zero
            // score or completely unrelated letters into a timed lookup.
            let supported = winner.score > 0 && terms[winner.index].contains { term in
                term.contains { query.contains($0) }
            }
            return (winner.index, supported)
        }

        func suggestion(for rawQuery: String, current: String? = nil) -> Suggestion? {
            let literal = rawQuery.containsOnlyASCII ? rawQuery.uppercased() : nil
            if rawQuery.contains(where: \.isNumber) {
                guard let exact = literal else { return nil }
                return projects.first { $0.key == exact }.map { Suggestion(project: $0, canApplyAutomatically: true) }
            }
            let query = normalize(rawQuery, locale: locale)
            guard !query.isEmpty else {
                let fallback = projects.first(where: { $0.key == current }) ?? projects.first
                return fallback.map { Suggestion(project: $0, canApplyAutomatically: false) }
            }
            // Spaces are legal while typing names. A trailing or inserted
            // space must not let a digit-stripped key outrank the real key.
            let compact = ProjectMatcher.compactKey(literal)
            let exactIndex = compact.flatMap { key in projects.firstIndex { $0.key == key } }
            guard let winner = ranked(query, current: current) else { return nil }
            // Normalization drops digits and accents. A name, alias or TEST2
            // can otherwise outrank the literal key TEST. Show the key, but
            // wait for Return before moving a number to a different project.
            if let exactIndex, let literal, projects[exactIndex].key != projects[winner.index].key {
                let ranked = projects[winner.index]
                let words = literal.split(separator: " ")
                // An actual multiword name or alias is still a search term.
                let named = words.count > 1 && ([ranked.name] + ranked.aliases).contains {
                    $0.containsOnlyASCII && $0.uppercased().split(separator: " ") == words
                }
                if !named { return Suggestion(project: projects[exactIndex], canApplyAutomatically: false) }
            }
            // Even after the current key disappears it is still an exact
            // reference to the card. Do not send its number to a look-alike.
            // Retired names use their declared historical route.
            if let compact, compact == current, exactIndex == nil, ProjectDescriptor.isSelectableKey(compact) {
                return Suggestion(project: projects[winner.index], canApplyAutomatically: false)
            }
            let project = projects[winner.index]
            // Keep accented names and aliases searchable. A fuzzy Unicode
            // resemblance alone must wait for deliberate confirmation.
            let intentional = literal != nil
                || ([project.name] + project.aliases).contains { $0.utf8.elementsEqual(rawQuery.utf8) }
            return Suggestion(project: project, canApplyAutomatically: winner.supported && intentional)
        }
    }

    static func bestMatch(for rawQuery: String, projects: [ProjectDescriptor]? = nil, current: String? = nil) -> ProjectDescriptor? {
        let index = projects.map { Index($0) } ?? TrackerDirectory.shared.projectIndex
        return index.bestMatch(for: rawQuery, current: current)
    }

    static func normalize(_ value: String, locale: Locale) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
            .filter(\.isLetter)
            .lowercased()
    }

    private static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var remainder = needle[...]
        for character in haystack where !remainder.isEmpty && character == remainder.first { remainder.removeFirst() }
        return remainder.isEmpty
    }

    static func damerauLevenshtein(_ lhs: String, _ rhs: String) -> Int {
        var a = Array(lhs), b = Array(rhs)
        if b.count > a.count { swap(&a, &b) }
        guard !b.isEmpty else { return a.count }
        // Adjacent transposition only needs the row two steps back.
        var older = Array(repeating: 0, count: b.count + 1)
        var previous = Array(0...b.count)
        var row = older
        for i in 1...a.count {
            row[0] = i
            for j in 1...b.count {
                let substitution = a[i - 1] == b[j - 1] ? 0 : 1
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + substitution)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    row[j] = min(row[j], older[j - 2] + 1)
                }
            }
            swap(&older, &previous)
            swap(&previous, &row)
        }
        return previous[b.count]
    }
}
