import AppKit
import Foundation

enum HoverMenuBarState: Equatable {
    case inactive
    case active
    case matchFound

    static func resolve(hoverEnabled: Bool, matchFound: Bool) -> HoverMenuBarState {
        guard hoverEnabled else { return .inactive }
        return matchFound ? .matchFound : .active
    }
}

enum CardTextSize: String, CaseIterable, Identifiable, Codable {
    case small, standard, large, extraLarge
    var id: String { rawValue }
    var title: String {
        switch self { case .small: return "Small"; case .standard: return "Standard"; case .large: return "Large"; case .extraLarge: return "Extra Large" }
    }
    var scale: CGFloat {
        switch self { case .small: return 0.88; case .standard: return 1; case .large: return 1.14; case .extraLarge: return 1.28 }
    }
}

enum CardWidth: String, CaseIterable, Identifiable, Codable {
    case compact, standard, wide, custom
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var points: CGFloat {
        switch self {
        case .compact: return 480
        case .standard, .custom: return 590
        case .wide: return 700
        }
    }
}

enum PopupScrollModifier: String, CaseIterable, Identifiable, Codable {
    case option, control, shift, command

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self { case .option: return "⌥"; case .control: return "⌃"; case .shift: return "⇧"; case .command: return "⌘" }
    }
    var eventFlag: NSEvent.ModifierFlags {
        switch self { case .option: return .option; case .control: return .control; case .shift: return .shift; case .command: return .command }
    }

    func navigation(for event: NSEvent, pointerInside: Bool) -> (delta: CGFloat, shiftingProject: Bool, includeMisses: Bool)? {
        let flags = event.modifierFlags
        guard pointerInside || flags.contains(eventFlag) else { return nil }
        // Shift can turn vertical wheel input into a horizontal delta. Outside
        // the card, only opt in when Shift itself is the configured modifier.
        let shift = flags.contains(.shift)
        let x = event.scrollingDeltaX, y = event.scrollingDeltaY
        let useX = shift && (pointerInside || self == .shift) && abs(x) > abs(y)
        return (useX ? x : y, pointerInside && shift, flags.contains(.option))
    }

    func matches(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection([.option, .control, .shift, .command]) == eventFlag
    }
}

struct PopupInteractionPreferences: Equatable {
    static let defaults = PopupInteractionPreferences(
        scrollModifier: .option,
        restorePinned: false,
        showAllDetectedIDsWhenPinned: false
    )

    var scrollModifier: PopupScrollModifier
    var restorePinned: Bool
    var showAllDetectedIDsWhenPinned: Bool
    var browseResults = false

    static func load(defaults: UserDefaults = .standard) -> PopupInteractionPreferences {
        let prefix = "popup."
        let modifier = PopupScrollModifier(rawValue: defaults.string(forKey: prefix + "scrollModifier") ?? "option") ?? .option
        // Previous releases persisted unrelated defaults together. Infer a
        // preference only from custom navigation values, never key presence.
        let browsing = prefix + "browseResults"
        let custom = modifier != Self.defaults.scrollModifier
            || PresentationPreferences.load(defaults: defaults).alternativePreviews != PresentationPreferences.defaults.alternativePreviews
        return PopupInteractionPreferences(
            scrollModifier: modifier,
            restorePinned: defaults.bool(forKey: prefix + "restorePinned"),
            showAllDetectedIDsWhenPinned: defaults.bool(forKey: prefix + "showAllDetectedIDsWhenPinned"),
            browseResults: defaults.object(forKey: browsing) == nil ? custom : defaults.bool(forKey: browsing)
        )
    }

    func persistView(defaults: UserDefaults) {
        defaults.set(browseResults, forKey: "popup.browseResults")
    }

    func persist(defaults: UserDefaults = .standard) {
        let prefix = "popup."
        persistView(defaults: defaults)
        defaults.set(scrollModifier.rawValue, forKey: prefix + "scrollModifier")
        defaults.set(restorePinned, forKey: prefix + "restorePinned")
        defaults.set(showAllDetectedIDsWhenPinned, forKey: prefix + "showAllDetectedIDsWhenPinned")
        NotificationCenter.default.post(name: .nuncidPopupInteractionPreferencesDidChange, object: nil)
    }
}

enum CardDensity: String, CaseIterable, Identifiable, Codable {
    case compact, comfortable, detailed
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var showsDetail: Bool { self != .compact }
    var showsMetadata: Bool { self == .detailed }
    var detailLines: Int { switch self { case .compact: return 0; case .comfortable: return 2; case .detailed: return 4 } }
    var verticalPadding: CGFloat { switch self { case .compact: return 10; case .comfortable: return 14; case .detailed: return 16 } }
}

enum CardSurface: String, CaseIterable, Identifiable, Codable {
    case system, solid
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

struct PresentationPreferences: Equatable {
    static let defaults = PresentationPreferences(alternativePreviews: 2, textSize: .standard, width: .standard, density: .comfortable, surface: .system)

    var alternativePreviews: Int
    var textSize: CardTextSize
    var width: CardWidth
    var density: CardDensity
    var surface: CardSurface
    var customWidth: CGFloat
    var customHeight: CGFloat

    init(
        alternativePreviews: Int,
        textSize: CardTextSize,
        width: CardWidth,
        density: CardDensity,
        surface: CardSurface,
        customWidth: CGFloat = CardWidth.standard.points,
        customHeight: CGFloat = 440
    ) {
        self.alternativePreviews = alternativePreviews
        self.textSize = textSize
        self.width = width
        self.density = density
        self.surface = surface
        self.customWidth = customWidth
        self.customHeight = customHeight
    }

    static func load(defaults: UserDefaults = .standard) -> PresentationPreferences {
        let prefix = "presentation."
        let previews = defaults.object(forKey: prefix + "alternativePreviews") == nil ? 2 : defaults.integer(forKey: prefix + "alternativePreviews")
        return PresentationPreferences(
            alternativePreviews: min(max(previews, 0), 6),
            textSize: CardTextSize(rawValue: defaults.string(forKey: prefix + "textSize") ?? "standard") ?? .standard,
            width: CardWidth(rawValue: defaults.string(forKey: prefix + "width") ?? "standard") ?? .standard,
            density: CardDensity(rawValue: defaults.string(forKey: prefix + "density") ?? "comfortable") ?? .comfortable,
            surface: CardSurface(rawValue: defaults.string(forKey: prefix + "surface") ?? "system") ?? .system,
            customWidth: defaults.object(forKey: prefix + "customWidth") == nil ? CardWidth.standard.points : defaults.double(forKey: prefix + "customWidth"),
            customHeight: defaults.object(forKey: prefix + "customHeight") == nil ? 440 : defaults.double(forKey: prefix + "customHeight")
        )
    }

    func persist(defaults: UserDefaults = .standard) {
        let prefix = "presentation."
        defaults.set(min(max(alternativePreviews, 0), 6), forKey: prefix + "alternativePreviews")
        defaults.set(textSize.rawValue, forKey: prefix + "textSize")
        defaults.set(width.rawValue, forKey: prefix + "width")
        defaults.set(density.rawValue, forKey: prefix + "density")
        defaults.set(surface.rawValue, forKey: prefix + "surface")
        defaults.set(customWidth, forKey: prefix + "customWidth")
        defaults.set(customHeight, forKey: prefix + "customHeight")
        NotificationCenter.default.post(name: .nuncidPresentationPreferencesDidChange, object: nil)
    }

    func circularAlternativeIndices(count: Int, selectedIndex: Int) -> [Int] {
        guard count > 1, alternativePreviews > 0 else { return [] }
        let limit = min(alternativePreviews, count - 1)
        let selected = ((selectedIndex % count) + count) % count
        return (1...limit).map { (selected + $0) % count }
    }
}

enum AppearanceResetPolicy {
    static func shouldKeepUndo(previous: PresentationPreferences?, current: PresentationPreferences) -> Bool {
        guard let previous, previous != .defaults else { return false }
        return current == .defaults
    }
}

enum PreferenceFeedbackSeverity: Equatable {
    case success
    case problem
}

struct PreferenceFeedback: Equatable {
    let message: String
    let severity: PreferenceFeedbackSeverity

    static func success(_ message: String) -> PreferenceFeedback { PreferenceFeedback(message: message, severity: .success) }
    static func problem(_ message: String) -> PreferenceFeedback { PreferenceFeedback(message: message, severity: .problem) }

    /// Global registration failures always win over a local success message.
    static func resolved(local: PreferenceFeedback?, globalError: String?) -> PreferenceFeedback? {
        if let globalError { return .problem(globalError) }
        return local
    }
}

extension Notification.Name {
    static let nuncidPresentationPreferencesDidChange = Notification.Name("nuncid.presentationPreferencesDidChange")
    static let nuncidPopupInteractionPreferencesDidChange = Notification.Name("nuncid.popupInteractionPreferencesDidChange")
}
