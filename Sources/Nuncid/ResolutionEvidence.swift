import Foundation

enum LearnedContextStore {
    @discardableResult
    static func clear(defaults: UserDefaults = .standard) -> Bool {
        // Legacy per-app hints are never read or rewritten. Existing clear
        // actions must still remove them, even if the data is undecodable.
        let keys = ResolutionContext.storedKeys + PinnedTicketContext.storedKeys + ["applicationResolutionHistoryV1"]
        for key in keys { defaults.removeObject(forKey: key) }
        return keys.allSatisfy { defaults.object(forKey: $0) == nil }
    }
}

actor TicketEvidencePlanner {
    func classifyScreen(_ input: OCRContextInput) -> [ClassifiedScreenReference] {
        guard !Task.isCancelled else { return [] }
        return ScreenReferenceClassifier.classify(input)
    }
}
