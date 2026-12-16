import Darwin
import AppKit
import Foundation
import os

private final class SelfTestAsyncResult: @unchecked Sendable {
    private let lock = NSLock()
    private var succeeded = false

    func set(_ value: Bool) {
        lock.lock(); succeeded = value; lock.unlock()
    }

    func get() -> Bool {
        lock.lock(); let value = succeeded; lock.unlock(); return value
    }
}

private actor ResolverConcurrencyProbe {
    var calls: [String: Int] = [:]
    var active = 0
    var peak = 0
    private var held: [CheckedContinuation<Void, Never>]? = []

    func holdNextBatch() { held = [] }

    // Keep every slot occupied until all distinct reads are either inside
    // this fixture or queued at the real shared budget. Never guess a delay.
    func releaseBatch(reads: Int, limit: Int) async {
        while active < reads {
            if active >= limit {
                let queued = await TrackerReadBudget.shared.queuedForTesting
                if active + queued >= reads { break }
            }
            await Task.yield()
        }
        let pending = held
        held = nil
        pending?.forEach { $0.resume() }
    }

    func lookup(_ spec: CandidateSpec) async -> TicketLine? {
        calls[spec.cacheKey, default: 0] += 1
        active += 1; peak = max(peak, active)
        if held != nil {
            await withCheckedContinuation { held?.append($0) }
        }
        active -= 1
        guard !spec.cacheKey.contains("999999") else { return nil }
        if case let .issue(tracker, key) = spec {
            return TicketLine(key: key, state: "open", title: "Test fixture", source: tracker.rawValue)
        }
        return TicketLine(key: spec.cacheKey, state: "open", title: "Test fixture", source: "gh")
    }
}

@MainActor enum SelfTests {
    private static func verifyHeaderDragEvents() {
        guard let screen = NuncidWindowPlacement.probeScreen ?? NSScreen.main else { return }
        let origin = CGPoint(x: screen.visibleFrame.midX - 150, y: screen.visibleFrame.midY - 100)
        let panel = NSPanel(contentRect: CGRect(origin: origin, size: CGSize(width: 300, height: 200)), styleMask: [.borderless], backing: .buffered, defer: false)
        let view = InspectionWindowDragArea.DragView()
        panel.contentView = view
        func event(_ type: NSEvent.EventType, _ location: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 1,
                              windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        view.mouseDown(with: event(.leftMouseDown, CGPoint(x: 20, y: 20)))
        view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: 80, y: 50)))
        let moved = panel.frame.origin
        view.mouseUp(with: event(.leftMouseUp, CGPoint(x: 80, y: 50)))
        view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: 100, y: 100)))
        guard !panel.isVisible, abs(moved.x - origin.x - 60) < 0.1, abs(moved.y - origin.y - 30) < 0.1, panel.frame.origin == moved else {
            fputs("self-test failed: hidden header drag uses event coordinates and stops on mouse up\n", stderr); exit(1)
        }
    }

    private static func verifyTrackerDiscovery() {
        let finished = DispatchSemaphore(value: 0)
        let result = SelfTestAsyncResult()
        Task.detached {
            let failures = await TrackerDiscoveryChecks.run()
            if !failures.isEmpty { fputs("tracker discovery: \(failures.joined(separator: "; "))\n", stderr) }
            result.set(failures.isEmpty); finished.signal()
        }
        guard finished.wait(timeout: .now() + 5) == .success, result.get() else {
            fputs("self-test failed: shared tracker discovery\n", stderr); exit(1)
        }
    }

    private static func verifyCalendarV2() {
        let valid = ["100101000000.0.0", "260911101807.0.0", "280229235959.0.0", "991231235959.0.0"]
        let invalid = ["090101000000.0.0", "260229120000.0.0", "260431120000.0.0", "260911240000.0.0",
                       "260911126000.0.0", "260911120060.0.0", "260911120000.0.1", "260911120000.1.0",
                       "260911120000", "260911120000.0.0-rc1", "260911120000.0.0+build", "v260911120000.0.0",
                       "260911120000.0.0\n", "26.09.11.12.00.00", "1.2.3", "20260911120000.0.0"]
        guard valid.allSatisfy({ raw in
            guard let value = CalendarVersionV2(raw) else { return false }
            return CalendarVersionV2.fromMacOSShortVersion(value.macOSShortVersion)?.raw == raw
        }), invalid.allSatisfy({ CalendarVersionV2($0) == nil }),
              CalendarVersionV2.fromMacOSShortVersion("2026.911.0") == nil else {
            fputs("self-test failed: calendar v2 grammar, real dates and injective bundle mapping\n", stderr); exit(1)
        }
        let first = ReleaseIdentity(rawVersion: "260911101807.0.0", scheme: .calendarV2, sequence: 26)!
        let next = ReleaseIdentity(rawVersion: "260911101808.0.0", scheme: .calendarV2, sequence: 27)!
        let finalV1 = ReleaseIdentity(rawVersion: ReleaseMigration.lastCalendarV1Version, scheme: .calendar, sequence: 25)!
        let legacy = ReleaseIdentity(rawVersion: "1.2.3", scheme: .legacy)!
        guard first.isNewerThan(finalV1) == true, finalV1.isNewerThan(first) == false,
              first.isNewerThan(legacy) == true, legacy.isNewerThan(first) == false,
              next.isNewerThan(first) == true, first.isNewerThan(next) == false,
              first.isNewerThan(first) == false,
              ReleaseIdentity(rawVersion: "260911101808.0.0", scheme: .calendarV2, sequence: 26)!.isNewerThan(first) == nil,
              ReleaseIdentity(rawVersion: first.rawVersion, scheme: .calendarV2, sequence: 25) == nil,
              ReleaseIdentity(rawVersion: first.rawVersion, scheme: .calendar) == nil,
              ReleaseIdentity.unclassified(first.rawVersion) == nil,
              ReleaseIdentity(rawVersion: "26.09.12", scheme: .calendar, sequence: 26) == nil else {
            fputs("self-test failed: v1/v2/legacy anchor ordering and fail-closed metadata\n", stderr); exit(1)
        }
        let alias = ReleaseIdentity(rawVersion: first.rawVersion, scheme: .calVer3, sequence: 26)!
        let modern = ReleaseIdentity(rawVersion: next.rawVersion, scheme: .calVer3, sequence: 27)!
        guard alias.isNewerThan(first) == false, first.isNewerThan(alias) == false,
              modern.isNewerThan(first) == true, first.isNewerThan(modern) == false,
              modern.isNewerThan(alias) == true, next.isNewerThan(alias) == true,
              modern.isNewerThan(finalV1) == true, legacy.isNewerThan(modern) == false,
              ReleaseIdentity(rawVersion: next.rawVersion, scheme: .calVer3, sequence: 26)!.isNewerThan(first) == nil,
              ReleaseIdentity(rawVersion: "260230101808.0.0", scheme: .calVer3, sequence: 27) == nil else {
            fputs("self-test failed: shared CalVer2/3 coordinate ordering\n", stderr); exit(1)
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for scheme in [VersionScheme.calendarV2, .calVer3] {
            let text = VersionDisplay.attributed(first.rawVersion, scheme: scheme, prefix: "v", font: font)
            let full = VersionDisplay.attributed(first.rawVersion, scheme: scheme, prefix: "v", font: font, reveal: 1)
            guard text.string == "26·09·11 10:18", full.string == "26·09·11 10:18:07",
                  text.size().width < full.size().width,
                  VersionDisplay.label(first.rawVersion, scheme: scheme) == "260911101807.0.0 · 2026-09-11 10:18:07 UTC",
                  VersionDisplay.copy(first.rawVersion, to: board), board.string(forType: .string) == first.rawVersion else {
                fputs("self-test failed: Pretty display, UTC label or canonical copy\n", stderr); exit(1)
            }
            for (segment, position) in [("yy", 0), ("mm", 3), ("dd", 6), ("hh", 9), ("mi", 12), ("ss", 15)] {
                let weight = VersionDisplay.design.weights[segment]!
                for (rendered, opacity) in [(text, weight), (full, 0.7 + 0.3 * weight)] where opacity > 0 {
                    guard let color = rendered.attribute(.foregroundColor, at: position, effectiveRange: nil) as? NSColor,
                          let resolved = color.usingColorSpace(.sRGB),
                          abs(resolved.alphaComponent - NSColor.labelColor.alphaComponent * opacity) < 0.001 else {
                        fputs("self-test failed: native attributed version weights follow pinned design\n", stderr); exit(1)
                    }
                }
            }
        }
        let plain = VersionDisplay.attributed(finalV1.rawVersion, scheme: finalV1.scheme,
            font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        var runs = 0
        plain.enumerateAttributes(in: NSRange(location: 0, length: plain.length)) { _, _, _ in runs += 1 }
        guard plain.string == finalV1.rawVersion, runs == 1 else { exit(1) }
        for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
            let appearance = NSAppearance(named: name)!
            let highlighted = VersionDisplay.attributed(first.rawVersion, scheme: .calVer3,
                font: font, appearance: appearance, reveal: 1, menuHighlight: true)
            appearance.performAsCurrentDrawingAppearance {
                let expected = NSColor.selectedMenuItemTextColor.usingColorSpace(.sRGB)!
                for index in 0..<highlighted.length {
                    guard let ink = highlighted.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor,
                          let rgb = ink.usingColorSpace(.sRGB),
                          abs(rgb.redComponent - expected.redComponent) < 0.001,
                          abs(rgb.greenComponent - expected.greenComponent) < 0.001,
                          abs(rgb.blueComponent - expected.blueComponent) < 0.001,
                          rgb.alphaComponent >= expected.alphaComponent * 0.7 - 0.001 else {
                        fputs("self-test failed: highlighted menu digits and separators use selected text color\n", stderr)
                        exit(1)
                    }
                }
            }
            let rendered = VersionDisplay.attributed(first.rawVersion, scheme: .calendarV2,
                font: .monospacedSystemFont(ofSize: 13, weight: .regular), appearance: NSAppearance(named: name))
            guard let color = rendered.attribute(.foregroundColor, at: 9, effectiveRange: nil) as? NSColor,
                  let rgb = color.usingColorSpace(.sRGB), (rgb.redComponent > 0.5) == dark else {
                fputs("self-test failed: version text follows the view light/dark appearance\n", stderr); exit(1)
            }
        }
        let url = URL(string: "https://github.com/markus-barta/nuncid/releases/download/v\(first.rawVersion)/Nuncid-\(first.rawVersion).zip")!
        func transition(from installed: ReleaseIdentity, scheme: String?) -> ReleaseIdentity? {
            let body = scheme.map {
                "<!-- nuncid-release-metadata\nversion-scheme: \($0)\nversion: \(first.rawVersion)\nrelease-channel: stable\nrelease-sequence: 26\n-->"
            }
            return SignedUpdatePolicy.identity(description: body, displayVersion: first.rawVersion, url: url, installed: installed)
        }
        guard transition(from: finalV1, scheme: "inspr-calver-3") == alias,
              transition(from: finalV1, scheme: "inspr-calendar-v2") == first,
              transition(from: next, scheme: "inspr-calendar-v2") == nil,
              [nil, "unknown", "legacy", "inspr-calendar-v1"].allSatisfy({ transition(from: finalV1, scheme: $0) == nil }) else {
            fputs("self-test failed: v2 updater transition, rollback and explicit scheme propagation\n", stderr); exit(1)
        }
    }

    /// Exercise the exact classification and owner expansion used by screen
    /// exploration. A proposal from remembered history cannot authorize a read.
    static func checkScreenRouting() -> [String] {
        var failures: [String] = []
        func check(_ input: String, _ expected: [CandidateSpec]) {
            let actual = ScreenReferenceClassifier.classify(.init(lines: [input])).flatMap(\.lookupSpecs)
            if actual != expected { failures.append("unexpected destinations for " + input) }
        }
        for (project, tracker) in [("GLINT", Tracker.ppm), ("NUNCID", .ppm), ("HAUSV", .ppm),
                                   ("PHAROS", .ppm), ("START", .pma)] {
            let key = project + "-203"
            check(key, [.issue(tracker: tracker, key: key)])
        }
        check("START 203", [.issue(tracker: .pma, key: "START-203")])
        check("START ticket 203", [.issue(tracker: .pma, key: "START-203")])
        check("PHAROS #203", [.issue(tracker: .ppm, key: "PHAROS-203")])
        let pull = CandidateSpec.pullRequest(number: 20, repo: "markus-barta/nuncid")
        for label in ["markus-barta/nuncid PR #20", "NUNCID PR #20", "https://github.com/markus-barta/nuncid PR #20"] {
            check(label, [])
            if ScreenReferenceClassifier.classify(.init(lines: [label])).compactMap(\.gitHubConfirmation) != [pull] {
                failures.append("an inferred repository needs a decision even for a known project")
            }
        }
        check("https://github.com/example/custom/pull/42", [.pullRequest(number: 42, repo: "example/custom")])
        for unsafe in ["203", "300", "#300", "ticket 203", "inspire 203", "Pharos issue 203",
                       "START PHAROS ticket 203",
                       "PHAROS START issue 203", "Sources/Nuncid #42", "2026/08/29 #42", "and/or #42"] {
            check(unsafe, [])
        }

        // A bare number above an explicit reference cannot borrow its route.
        let duplicate = ScreenReferenceClassifier.classify(.init(lines: ["24", "GLINT-24"]))
        let anchored = duplicate.filter { !$0.lookupSpecs.isEmpty }
        if anchored.count != 1 || anchored.first?.token.fragmentIndex != 1 ||
            anchored.first?.lookupSpecs != [.issue(tracker: .ppm, key: "GLINT-24")] {
            failures.append("a bare number stole the explicit anchor")
        }
        let repeated = OCRContextInput(lines: ["NUNCID-24 NUNCID-24"])
        let refs = ScreenReferenceClassifier.classify(repeated)
        if refs.map(\.token.characterOffset) != [0, 10] ||
            Set(refs.flatMap(\.lookupSpecs)) != [.issue(tracker: .ppm, key: "NUNCID-24")] ||
            refs != ScreenReferenceClassifier.classify(repeated) {
            failures.append("repeated references changed destination, anchor or order")
        }

        // Fragments arrive by pointer distance. Only the key on the visual
        // row of the label can supply a project, regardless of input order.
        let label = OCRContextFragment(text: "ticket 314", lineIndex: 0, order: 0, confidence: 0.98,
                                       region: .init(x: 0.51, y: 0.47, width: 0.16, height: 0.065))
        let other = OCRContextFragment(text: "PAI", lineIndex: 0, order: 1, confidence: 0.99,
                                       region: .init(x: 0.43, y: 0.76, width: 0.08, height: 0.06))
        let near = OCRContextFragment(text: "NUNCID", lineIndex: 2, order: 2, confidence: 0.99,
                                      region: .init(x: 0.36, y: 0.475, width: 0.12, height: 0.06))
        let separate = OCRContextFragment(text: near.text, lineIndex: 2, order: 2, confidence: 0.99,
                                          region: near.region, contextGroup: 1)
        for row in [[label, other, near], [near, other, label], [label, near, near], [label, other], [label, separate]] {
            let result = ScreenReferenceClassifier.classify(.init(fragments: row)).flatMap(\.lookupSpecs)
            let expected: [CandidateSpec] = row.contains(near) ? [.issue(tracker: .ppm, key: "NUNCID-314")] : []
            if result != expected { failures.append("visual row borrowed a distant or duplicate project") }
        }
        let cropped = OCRContextFragment(text: "GLINT-203", lineIndex: 0, order: 0, endClipped: true)
        if !ScreenReferenceClassifier.classify(.init(fragments: [cropped])).flatMap(\.lookupSpecs).isEmpty {
            failures.append("an incomplete key authorized a lookup")
        }
        return failures
    }

    private static func verifyResolverConcurrency() {
        let originalConnections = TrackerDirectory.shared.connections
        let originalProjects = TrackerDirectory.shared.projects
        defer { TrackerDirectory.shared.replace(connections: originalConnections, projects: originalProjects, persist: false) }
        TrackerDirectory.shared.replace(connections: TrackerConnection.defaults,
                                        projects: [Tracker.ppm, .pma].map { ProjectDescriptor(key: "SHARED", name: "Shared project", aliases: [], tracker: $0) }, persist: false)
        let finished = DispatchSemaphore(value: 0)
        let limit = ExplorationPreferences.load().parallelLookups
        let stage = OSAllocatedUnfairLock(initialState: "starting owner")
        Task.detached {
            defer { finished.signal() }
            func checking(_ step: String) { stage.withLock { $0 = step } }
            let probe = ResolverConcurrencyProbe()
            let resolver = TicketResolver(lookupForTesting: { await probe.lookup($0) })
            let key = CandidateSpec.issue(tracker: .ppm, key: "NUNCID-63")
            let owner = Task { await resolver.resolve(key) }
            while await probe.active == 0 { await Task.yield() }
            checking("duplicate registration")
            let waiter = Task { await resolver.resolve(key) }
            let joined = await resolver.waitForDuplicates(key.cacheKey, count: 1, timeout: .seconds(5))
            if joined { checking("waiter cancellation") }
            waiter.cancel()
            let cancelled = await waiter.value
            await probe.releaseBatch(reads: 1, limit: limit)
            let first = await owner.value
            guard joined, cancelled == nil, first != nil else { return }

            checking("shared lookup budget")
            await probe.holdNextBatch()
            await withTaskGroup(of: Void.self) { group in
                for number in [63, 64, 64, 65, 66, 66] {
                    group.addTask { _ = await resolver.resolve(.issue(tracker: .ppm, key: "NUNCID-\(number)")) }
                }
                // 63 is cached. The other three distinct reads must fill available slots.
                await probe.releaseBatch(reads: 3, limit: limit)
            }
            guard await probe.peak == min(3, limit) else { return }
            checking("cache reuse and deduplication")
            let counts = await probe.calls
            guard (63...66).allSatisfy({ counts["issue:ppm:NUNCID-\($0)"] == 1 }) else { return }

            checking("cached miss")
            let miss = CandidateSpec.issue(tracker: .ppm, key: "NUNCID-999999")
            _ = await resolver.resolve(miss)
            _ = await resolver.resolve(miss)
            guard await probe.calls[miss.cacheKey] == 1 else { return }
            checking("explicit miss retry")
            await resolver.forgetMisses(for: [miss])
            _ = await resolver.resolve(miss)
            guard await probe.calls[miss.cacheKey] == 2 else { return }

            checking("manual retry stays on the exact failed destination")
            let other = CandidateSpec.issue(tracker: .pma, key: "NUNCID-999999")
            _ = await resolver.resolve(other)
            _ = await resolver.resolve(miss, retryMiss: true)
            _ = await resolver.resolve(other)
            guard await resolver.resolve(key, retryMiss: true) == first else { return }
            let retried = await probe.calls
            guard retried[miss.cacheKey] == 3, retried[other.cacheKey] == 1, retried[key.cacheKey] == 1 else { return }

            checking("profile classification")
            let parallelProbe = ResolverConcurrencyProbe()
            let parallelResolver = TicketResolver(lookupForTesting: { await parallelProbe.lookup($0) })
            let specs = ScreenReferenceClassifier.classify(.init(lines: ["SHARED-111"])).flatMap(\.lookupSpecs)
            guard specs == [.issue(tracker: .ppm, key: "SHARED-111"), .issue(tracker: .pma, key: "SHARED-111")] else { return }
            checking("profile overlap")
            let screen = ScreenSession(probe: { true })
#if DEBUG
            checking("missing screen command")
            let unavailable = TicketResolver(withoutToolsForTesting: ())
            let pull = CandidateSpec.pullRequest(number: 42, repo: "example/project")
            let run = CandidateSpec.workflowRun(id: 43, repo: "example/project")
            let groups: [([CandidateSpec], LookupFailure.Tool?)] = [
                ([], nil), ([specs[0]], .paimos), (specs, .paimos),
                ([pull], .gh), ([run], .gh), ([pull, run], .gh),
                ([pull, specs[0]], nil), ([specs[0], pull], nil),
                ([pull, .workflowRun(id: 0, repo: "example/project")], nil)
            ]
            for (group, expected) in groups {
                await unavailable.forgetMisses(for: group)
                for _ in 0..<2 {
                    let result = await unavailable.resolveScreen(group, read: screen.read)
                    guard result.matches.isEmpty, result.missingTool == expected else { return }
                }
            }
            let ordinary = TicketResolver(lookupForTesting: { _ in nil })
            guard await ordinary.resolveScreen(specs, read: screen.read).missingTool == nil,
                  ExplorationPolicy.missStatus(literal: "SHARED-111", specs: specs, missingTool: .paimos)
                      == "Can’t find paimos · SHARED-111 · Option + scroll to retry",
                  ExplorationPolicy.missStatus(literal: "PR 42", specs: [pull], missingTool: .gh, browse: false)
                      == "Can’t find gh · PR 42" else { return }
            checking("profile overlap")
#endif
            let fanout = Task { await parallelResolver.resolveScreen(specs, read: screen.read) }
            await parallelProbe.releaseBatch(reads: min(2, limit), limit: limit)
            let resolved = await fanout.value.matches
            guard await parallelProbe.peak == min(2, limit) else { return }
            checking("profile result order")
            guard resolved.map(\.spec) == specs else { return }
            checking("profile read counts")
            let parallelCalls = await parallelProbe.calls
            guard specs.allSatisfy({ parallelCalls[$0.cacheKey] == 1 }) else { return }
            checking("profile cache and exact destinations")
            let cached = await parallelResolver.resolveScreen(specs, read: screen.read).matches
            guard resolved.map(\.expiresAt) == cached.map(\.expiresAt), await parallelProbe.calls == parallelCalls else { return }
            let explicit = ScreenReferenceClassifier.classify(.init(lines: ["https://pm.barta.cm/issues/SHARED-112"]))
                .flatMap(\.lookupSpecs)
            guard explicit == [.issue(tracker: .ppm, key: "SHARED-112")],
                  await parallelResolver.resolveScreen(explicit, read: screen.read, access: .init(.explicit)).matches.map(\.spec) == explicit else { return }
            TrackerDirectory.shared.replace(connections: [TrackerConnection.defaults[1]],
                                            projects: TrackerDirectory.shared.projects, persist: false)
            let current = ScreenReferenceClassifier.classify(.init(lines: ["SHARED-113"])).flatMap(\.lookupSpecs)
            guard current == [.issue(tracker: .pma, key: "SHARED-113")],
                  await parallelResolver.resolveScreen(current, read: screen.read).matches.map(\.spec) == current,
                  await parallelProbe.calls.count == 4 else { return }
            checking("")
        }
        let timedOut = finished.wait(timeout: .now() + 5) == .timedOut
        let step = stage.withLock { $0 }
        if timedOut || !step.isEmpty {
            let reason = timedOut ? "5s timeout" : "invariant failed"
            fputs("self-test failed: resolver \(reason), step \(step), limit \(limit)\n", stderr)
            exit(1)
        }
    }

    private static func verifyMarkerAppearance() {
        let original = MarkerAppearancePreferences()
        let sourceBounds = CGRect(x: 30, y: 20, width: 120, height: 30)
        let previousFrame = sourceBounds.insetBy(dx: -5, dy: -3)
        let extendedFrame = MarkerRenderer.frame(for: sourceBounds)
        guard extendedFrame.minY == previousFrame.minY,
              extendedFrame.maxY == previousFrame.maxY + 3,
              extendedFrame.minX == previousFrame.minX, extendedFrame.width == previousFrame.width else {
            fputs("self-test failed: marker top headroom preserves bottom/source position\n", stderr); exit(1)
        }
        let missed = MarkerVisualState.missed
        guard missed.explanation(browseResults: false) == "No Paimos or GitHub match was verified.",
              missed.explanation(browseResults: true) == "No Paimos or GitHub match was verified. Option + scroll can retry." else {
            fputs("self-test failed: detection frames advertised an unavailable retry gesture\n", stderr); exit(1)
        }
        print("Detection Frames offered wheel retry only in Browse")
        guard MarkerVisualState.allCases.count == 3,
              original.unchecked.outlineColor == "#808080", original.unchecked.outlineOpacity == 0.7,
              !MarkerVisualState.unchecked.dash.isEmpty, original.unchecked.fillOpacity == 0,
              original.missed.outlineColor == "#555555", original.missed.strikeThroughEnabled,
              original.missed.strikeThroughOpacity == 0.5, MarkerVisualState.missed.dash.isEmpty,
              original.matched.outlineColor == "#34C759", original.matched.fillOpacity == 0.1,
              !original.matched.strikeThroughEnabled, !original.unchecked.strikeThroughEnabled else {
            fputs("self-test failed: three-state marker defaults\n", stderr); exit(1)
        }
        let suite = "nuncid-marker-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); defaults.synchronize() }
        defaults.set("sentinel", forKey: "inspectHotKey")
        let notified = SelfTestAsyncResult()
        let observer = NotificationCenter.default.addObserver(forName: .nuncidMarkerAppearanceDidChange, object: nil, queue: nil) { _ in notified.set(true) }
        defer { NotificationCenter.default.removeObserver(observer) }
        var preferences = original
        preferences[.matched].outlineColor = "123abc"
        preferences[.matched].outlineOpacity = 0.43
        preferences[.matched].fillColor = "#ABCDEF"
        preferences[.matched].fillOpacity = 0.17
        preferences[.matched].strikeThroughEnabled = true
        preferences[.matched].strikeThroughColor = "#CC1100"
        preferences[.matched].strikeThroughOpacity = 0.23
        preferences.persist(defaults: defaults)
        let restored = MarkerAppearancePreferences.load(defaults: defaults)
        guard restored == preferences.normalized, notified.get(),
              restored.unchecked == original.unchecked, restored.missed == original.missed,
              restored.matched.outlineColor == "#123ABC",
              defaults.string(forKey: "inspectHotKey") == "sentinel" else {
            fputs("self-test failed: independent marker preferences persist/notify without changing shortcuts\n", stderr); exit(1)
        }
        var bad = original.matched
        bad.outlineColor = "#oops"; bad.outlineOpacity = -5
        bad.fillOpacity = 5; bad.strikeThroughOpacity = .nan
        let fixed = bad.normalized(for: .matched)
        guard fixed.outlineColor == original.matched.outlineColor, fixed.outlineOpacity == 0,
              fixed.fillOpacity == 1, fixed.strikeThroughOpacity == 0.5,
              MarkerColor.normalized("#12345") == nil,
              MarkerColor.normalized("#12345678") == nil,
              MarkerColor.normalized(" 123456") == nil,
              MarkerColor.hex(MarkerColor.nsColor("#34C759")) == "#34C759" else {
            fputs("self-test failed: marker color/opacity normalization\n", stderr); exit(1)
        }
        defaults.set(Data("broken JSON".utf8), forKey: MarkerAppearancePreferences.defaultsKey)
        guard MarkerAppearancePreferences.load(defaults: defaults) == original else { exit(1) }

        func bitmap(_ style: MarkerStyle, state: MarkerVisualState, selected: Bool = false) -> NSBitmapImageRep {
            let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 80,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            image.bitmapData!.initialize(repeating: 0, count: image.bytesPerRow * image.pixelsHigh)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            MarkerRenderer.draw(bounds: CGRect(x: 30, y: 20, width: 120, height: 30), state: state, selected: selected, style: style)
            NSGraphicsContext.restoreGraphicsState()
            return image
        }
        func peakAlpha(_ image: NSBitmapImageRep) -> CGFloat {
            (0..<80).flatMap { y in (0..<200).map { x in image.colorAt(x: x, y: y)!.alphaComponent } }.max()!
        }
        for selected in [false, true] {
            let fill = bitmap(original.matched, state: .matched, selected: selected)
            guard abs(fill.colorAt(x: 90, y: 40)!.alphaComponent - 0.1) < 0.01,
                  fill.colorAt(x: 159, y: 25)!.alphaComponent == 0 else {
                fputs("self-test failed: exact green fill opacity, no corner badges, selected opacity unchanged\n", stderr); exit(1)
            }
            let pending = bitmap(original.unchecked, state: .unchecked, selected: selected)
            guard peakAlpha(pending) <= 0.71, peakAlpha(pending) > 0.5 else { exit(1) }
        }
        var strike = original.missed
        strike.outlineOpacity = 0; strike.fillOpacity = 0
        let diagonal = bitmap(strike, state: .missed)
        guard peakAlpha(diagonal) > 0, peakAlpha(diagonal) <= 0.51 else { exit(1) }
        for state in [MarkerVisualState.unchecked, .matched] {
            guard !strike.normalized(for: state).strikeThroughEnabled,
                  peakAlpha(bitmap(strike, state: state)) == 0 else {
                fputs("self-test failed: strike-through must never appear on unchecked or matched IDs\n", stderr); exit(1)
            }
        }
        strike.strikeThroughEnabled = false
        guard peakAlpha(bitmap(strike, state: .missed)) == 0 else {
            fputs("self-test failed: strike-through opacity/toggle are independent of outline/fill\n", stderr); exit(1)
        }
    }

    private static func verifyExploration() {
        let displayFailures = ExplorationDisplayChecks.run()
        guard displayFailures.isEmpty else {
            fputs("self-test failed: \(displayFailures.joined(separator: "; "))\n", stderr); exit(1)
        }
        let label = CGRect(x: -100, y: -20, width: 100, height: 20)
        let near = label.offsetBy(dx: 24.99, dy: 0)
        guard !ExplorationPolicy.sameOccurrence(label, label.offsetBy(dx: 25, dy: 0)),
              !ExplorationPolicy.sameOccurrence(label, label.offsetBy(dx: 100, dy: 0)),
              !ExplorationPolicy.sameOccurrence(label.offsetBy(dx: 0, dy: 20), label),
              !ExplorationPolicy.sameOccurrence(label, .zero),
              !ExplorationPolicy.sameOccurrence(.null, label),
              ExplorationPolicy.sameOccurrence(label, .infinite),
              ExplorationPolicy.sameOccurrence(label, CGRect(x: 0, y: 0, width: -100, height: -20)),
              ExplorationPolicy.sameOccurrence(label.insetBy(dx: 25, dy: 5), label),
              [near, label].firstIndex(where: { ExplorationPolicy.sameOccurrence($0, label) }) == 0 else {
            fputs("self-test failed: ticket label overlap and first match\n", stderr); exit(1)
        }
        let states: [ExplorationOutcome] = [.matched, .queued, .resolving, .missed]
        guard states.filter({ $0.isNavigable(includeMisses: false) }) == [.matched, .queued, .resolving],
              states.allSatisfy({ $0.isNavigable(includeMisses: true) }),
              states.map(\.markerState) == [.matched, .unchecked, .unchecked, .missed],
              PopupScrollPresentationPolicy.opacity(pointerInside: false, recentlyScrolling: true, reduceTransparency: false) == 0.5,
              PopupScrollPresentationPolicy.opacity(pointerInside: true, recentlyScrolling: true, reduceTransparency: false) == 1,
              PopupScrollPresentationPolicy.opacity(pointerInside: false, recentlyScrolling: false, reduceTransparency: false) == 1,
              PopupScrollPresentationPolicy.opacity(pointerInside: false, recentlyScrolling: true, reduceTransparency: true) == 1,
              ExplorationPolicy.next(in: ["a", "b", "c"], selected: "c", direction: 1) == "a",
              ExplorationPolicy.next(in: ["a", "b", "c"], selected: "a", direction: -1) == "c",
              ExplorationPolicy.next(in: [String](), selected: nil, direction: 1) == nil,
              ExplorationPolicy.next(in: ["a", "miss", "b"], selected: "miss", direction: 1, eligible: ["a", "b"]) == "b",
              ExplorationPolicy.next(in: ["a", "miss", "b"], selected: "miss", direction: -1, eligible: ["a", "b"]) == "a",
              ExplorationPolicy.next(in: ["miss"], selected: "miss", direction: 1, eligible: []) == nil,
              ExplorationPolicy.sameOccurrence(CGRect(x: 0, y: 0, width: 100, height: 20), CGRect(x: 1, y: 1, width: 99, height: 19)),
              !ExplorationPolicy.sameOccurrence(CGRect(x: 0, y: 0, width: 100, height: 20), CGRect(x: 120, y: 0, width: 100, height: 20)),
              ExplorationPolicy.dispatch(pending: ["a", "b", "b", "c", "d"], running: ["a"], promoted: "d", limit: 3) == ["d", "b"],
              ExplorationPolicy.dispatch(pending: ["b"], running: ["a"], promoted: "b", limit: 1).isEmpty,
              ExplorationPolicy.dispatch(pending: ["a", "b", "c"], running: ["a", "b"], promoted: "c", limit: 1).isEmpty else {
            fputs("self-test failed: exploration navigation, dedup and bounded priority dispatch\n", stderr); exit(1)
        }
        let frame = CGRect(x: -1600, y: -500, width: 1400, height: 900)
        let point = CGPoint(x: -800, y: -60)
        let tiles = ExplorationPolicy.tiles(in: frame, around: point)
        let content = ExplorationPolicy.contentFrame(screen: frame, visible: frame, menuHeight: 32)
        guard content.maxY == frame.maxY - 32,
              !content.contains(CGPoint(x: frame.midX, y: frame.maxY - 10)),
              tiles.first?.contains(point) == true,
              tiles.allSatisfy({ frame.contains($0) }),
              stride(from: frame.minX, to: frame.maxX, by: 30).allSatisfy({ x in
                  stride(from: frame.minY, to: frame.maxY, by: 30).allSatisfy { y in tiles.contains { $0.contains(CGPoint(x: x, y: y)) } }
              }),
              ExplorationPolicy.tiles(in: .zero, around: .zero).isEmpty,
              ExplorationPolicy.tiles(in: CGRect(x: 0, y: 0, width: 30, height: 30), around: CGPoint(x: 15, y: 15)).count == 1 else {
            fputs("self-test failed: progressive tile coverage on offset displays\n", stderr); exit(1)
        }
        var dwell = ExplorationHover()
        let now = Date(timeIntervalSince1970: 1_000)
        guard dwell.update(candidate: "a", now: now, delay: 0.1) == nil,
              dwell.update(candidate: "a", now: now.addingTimeInterval(0.11), delay: 0.1) == "a",
              dwell.update(candidate: "a", now: now.addingTimeInterval(1), delay: 0.1) == nil,
              dwell.update(candidate: "b", now: now.addingTimeInterval(1), delay: 0) == "b",
              dwell.update(candidate: nil, now: now, delay: 0) == nil else {
            fputs("self-test failed: configurable once-per-entry hover dwell\n", stderr); exit(1)
        }
        let suite = "nuncid-exploration-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); defaults.synchronize() }
        guard ExplorationPreferences.load(defaults: defaults) == ExplorationPreferences() else { exit(1) }
        guard !ExplorationPreferences.load(defaults: defaults).refreshOnSourceWindowChanges else {
            fputs("self-test failed: automatic source refresh defaults off\n", stderr); exit(1)
        }
        var refreshPreferences = ExplorationPreferences(hoverMilliseconds: 175, parallelLookups: 2)
        refreshPreferences.refreshOnSourceWindowChanges = true
        refreshPreferences.persist(defaults: defaults)
        guard ExplorationPreferences.load(defaults: defaults) == refreshPreferences else {
            fputs("self-test failed: automatic source refresh opt-in persists\n", stderr); exit(1)
        }
        refreshPreferences.refreshOnSourceWindowChanges = false
        refreshPreferences.persist(defaults: defaults)
        guard ExplorationPreferences.load(defaults: defaults) == refreshPreferences else {
            fputs("self-test failed: automatic source refresh opt-out preserves other settings\n", stderr); exit(1)
        }
        defaults.removeObject(forKey: "exploration.refreshOnSourceWindowChanges")
        guard ExplorationPreferences.load(defaults: defaults) == refreshPreferences else {
            fputs("self-test failed: existing preferences upgrade with automatic source refresh off\n", stderr); exit(1)
        }
        ExplorationPreferences(hoverMilliseconds: -1, parallelLookups: 99).persist(defaults: defaults)
        defaults.set("off", forKey: "activation.mode")
        ExplorationPreferences.migrateShortcutIfNeeded(defaults: defaults)
        guard ExplorationPreferences.load(defaults: defaults) == ExplorationPreferences(hoverMilliseconds: 0, parallelLookups: 5),
              NuncidPreferences.load(defaults: defaults).inspectHotKey == nil,
              NuncidPreferences.load(defaults: defaults).pinHotKey == .pin else {
            fputs("self-test failed: exploration preference clamps and disabled shortcut migration\n", stderr); exit(1)
        }
        NuncidPreferences.save(.inspect, key: "inspectHotKey", defaults: defaults)
        ExplorationPreferences.migrateShortcutIfNeeded(defaults: defaults)
        guard NuncidPreferences.load(defaults: defaults).inspectHotKey == .inspect else { exit(1) }
        for raw in ["00.01.01", "00.01.01.00.00.00", "24.02.29", "26.09.06.17.00.01", "99.12.31.23.59.59"] {
            guard let version = CalendarVersion(raw), CalendarVersion.fromMacOSShortVersion(version.macOSShortVersion)?.raw == raw else {
                fputs("self-test failed: injective macOS calendar mapping\n", stderr); exit(1)
            }
        }
        guard ["2026.229.0", "2026.0906.1", "2026.906.86401", "2100.101.1"].allSatisfy({ CalendarVersion.fromMacOSShortVersion($0) == nil }),
              CalendarVersion("26.09.06")?.macOSShortVersion != CalendarVersion("26.09.06.00.00.00")?.macOSShortVersion else { exit(1) }
        let finished = DispatchSemaphore(value: 0)
        let result = SelfTestAsyncResult()
        Task.detached {
            let budget = TrackerReadBudget { 1 }
            let first = await budget.acquire()
            let waiter = Task { await budget.acquire() }
            let deadline = ContinuousClock.now + .seconds(1)
            while await budget.queuedForTesting == 0 && ContinuousClock.now < deadline { await Task.yield() }
            let queued = await budget.queuedForTesting == 1
            waiter.cancel()
            let cancelled = await waiter.value
            await budget.release()
            let next = await budget.acquire()
            await budget.release()
            result.set(first && queued && !cancelled && next)
            finished.signal()
        }
        guard finished.wait(timeout: .now() + 2) == .success, result.get() else {
            fputs("self-test failed: global tracker budget/cancellation slot ownership\n", stderr); exit(1)
        }
    }

    static func verifyMenuBarActivation() {
        var router = MenuBarClickRouter()
        func mouse(_ type: NSEvent.EventType, _ time: TimeInterval, control: Bool = false) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: control ? .control : [],
                               timestamp: time, windowNumber: 42, context: nil,
                               eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        let left = mouse(.leftMouseUp, 1)
        func key(_ type: NSEvent.EventType, repeating: Bool = false) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 2,
                             windowNumber: 42, context: nil, characters: " ",
                             charactersIgnoringModifiers: " ", isARepeat: repeating, keyCode: 49)!
        }
        let appKit = NSEvent.otherEvent(with: .appKitDefined, location: .zero, modifierFlags: [], timestamp: 2,
                                        windowNumber: 42, context: nil, subtype: 0, data1: 0, data2: 0)!
        func action(_ event: NSEvent?, at now: TimeInterval, dispatch: NSEvent? = nil, content: Bool = false) -> MenuBarClickRouter.Action {
            router.action(for: event, dispatch: dispatch, now: now, fromAppContent: content)
        }
        let right = mouse(.rightMouseUp, 3)
        let control = mouse(.leftMouseUp, 4, control: true)
        let cancelled = mouse(.leftMouseUp, 5)
        let late = mouse(.leftMouseUp, 6)
        let next = mouse(.leftMouseUp, 7)
        guard NSApp is NuncidApplication,
              action(left, at: 1.01, dispatch: left) == .toggleDetection,
              action(left, at: 1.02, dispatch: left) == .ignore,
              action(key(.keyDown), at: 2) == .openMenu,
              action(key(.keyDown, repeating: true), at: 2) == .ignore,
              action(key(.flagsChanged), at: 2) == .openMenu,
              action(mouse(.mouseMoved, 2), at: 2) == .openMenu,
              action(appKit, at: 2) == .openMenu,
              action(nil, at: 2) == .openMenu,
              action(right, at: 3.8, dispatch: right) == .openMenu,
              action(right, at: 3.8, dispatch: right) == .ignore,
              action(control, at: 4, dispatch: mouse(.leftMouseDown, 3.8)) == .openMenu,
              action(cancelled, at: 5, dispatch: cancelled, content: true) == .ignore,
              action(cancelled, at: 5.001) == .ignore,
              action(cancelled, at: 5.02, dispatch: mouse(.leftMouseDown, 5.01)) == .ignore,
              action(cancelled, at: 5.01, dispatch: right) == .ignore,
              action(late, at: 6.51) == .ignore,
              action(late, at: 6.51, dispatch: late) == .toggleDetection,
              action(next, at: 6.9, dispatch: next) == .ignore,
              action(next, at: 7.5, dispatch: mouse(.leftMouseDown, 6)) == .toggleDetection,
              action(left, at: 1.1, dispatch: left) == .ignore else {
            fputs("self-test failed: only a fresh left click on the status button may toggle detection\n", stderr); exit(1)
        }
        print("Status menu handled non-pointer activation and reserved detection for a fresh left click")
    }

    private static func verifyMenuBarTargetSelection() {
        let start = Date(timeIntervalSince1970: 1_000)
        let target = CGPoint(x: 400, y: 300)
        let secondScreen = CGRect(x: 2000, y: -400, width: 1000, height: 800)
        guard !MenuBarTargetSelection.isContent(position: CGPoint(x: 2400, y: 390), screenFrame: secondScreen, menuHeight: 33),
              MenuBarTargetSelection.isContent(position: CGPoint(x: 2400, y: 350), screenFrame: secondScreen, menuHeight: 33),
              !MenuBarTargetSelection.isContent(position: target, screenFrame: secondScreen, menuHeight: 33) else {
            fputs("self-test failed: menu-bar exclusion on offset/notched displays\n", stderr); exit(1)
        }
        var selection = MenuBarTargetSelection()
        func time(_ offset: TimeInterval) -> Date { start.addingTimeInterval(offset) }
        guard selection.update(position: .zero, eligible: false, now: time(0)) == .waiting,
              selection.update(position: .zero, eligible: false, now: time(2), clicked: true) == .waiting,
              selection.update(position: target, eligible: true, now: time(3)) == .waiting,
              selection.update(position: target, eligible: true, now: time(3.2)) == .waiting,
              selection.update(position: target, eligible: true, now: time(3.4)) == .scan(target),
              selection.update(position: target, eligible: true, now: time(3.5), clicked: true) == .cancelled else {
            fputs("self-test failed: menu selection waits outside bars, dwells, scans exactly once\n", stderr); exit(1)
        }
        var click = MenuBarTargetSelection()
        guard click.update(position: target, eligible: true, now: time(0.1), clicked: true) == .scan(target),
              click.update(position: target, eligible: true, now: time(1)) == .cancelled else {
            fputs("self-test failed: menu target click consumes one selection\n", stderr); exit(1)
        }
        var movement = MenuBarTargetSelection()
        let moved = CGPoint(x: 420, y: 300)
        guard movement.update(position: target, eligible: true, now: time(0)) == .waiting,
              movement.update(position: moved, eligible: true, now: time(0.2)) == .waiting,
              movement.update(position: moved, eligible: true, now: time(0.4)) == .waiting,
              movement.update(position: moved, eligible: false, now: time(0.5)) == .waiting,
              movement.update(position: moved, eligible: true, now: time(0.6)) == .waiting,
              movement.update(position: moved, eligible: true, now: time(1)) == .scan(moved) else {
            fputs("self-test failed: movement and re-entering a menu bar reset target dwell\n", stderr); exit(1)
        }
        var late = MenuBarTargetSelection()
        var paused = MenuBarTargetSelection()
        guard late.update(position: target, eligible: true, now: time(15), clicked: true) == .scan(target),
              late.update(position: target, eligible: true, now: time(16)) == .cancelled,
              paused.update(position: target, eligible: true, now: time(0)) == .waiting,
              paused.update(position: target, eligible: true, now: time(0.4), clicked: true,
                            permissionGranted: false) == .waiting,
              paused.update(position: target, eligible: true, now: time(60)) == .waiting,
              paused.update(position: target, eligible: true, now: time(60.4)) == .scan(target) else {
            fputs("self-test failed: late click or fresh dwell after permission pause\n", stderr); exit(1)
        }
    }

    private static func verifyLabelContrast() {
        // Test the actual label and its 12% capsule tint on muted surfaces
        // in both appearances. A bright symbol on white may need more contrast.
        func luminance(_ color: NSColor, opacity: CGFloat, over gray: CGFloat) -> CGFloat {
            let rgb = color.usingColorSpace(.sRGB)!
            let alpha = rgb.alphaComponent * opacity
            func linear(_ channel: CGFloat) -> CGFloat {
                let v = channel * alpha + gray * (1 - alpha)
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        for dark in [false, true] {
            NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                // The hardest selection tints are black on the light base
                // and white on the dark base. The label uses primary ink.
                let base = NSColor.controlBackgroundColor.usingColorSpace(.sRGB)!
                let edge: NSColor = dark ? .white : .black
                let background = luminance(edge, opacity: SettingsSelection.tintOpacity, over: base.redComponent)
                let ink = luminance(.labelColor, opacity: 1, over: dark ? 0 : 1)
                guard (max(ink, background) + 0.05) / (min(ink, background) + 0.05) >= 4.5 else {
                    fputs("self-test failed: selected Settings page contrast\n", stderr); exit(1)
                }
                let surface: CGFloat = dark ? 0.30 : 0.72
                for tone in [StatusPill.Tone.positive, .active, .negative, .other] {
                    let normal = tone.foreground(increased: false)
                    let label = luminance(normal, opacity: 1, over: surface)
                    let fill = luminance(tone.tint, opacity: 0.12, over: surface)
                    let ratio = (max(label, fill) + 0.05) / (min(label, fill) + 0.05)
                    guard ratio >= 4.5, (label > fill) == dark, tone.foreground(increased: true) == .labelColor else {
                        fputs("self-test failed: status foreground contrast\n", stderr); exit(1)
                    }
                }
            }
        }
        print("Status labels contrasted with each tint and respected increased contrast")
        print("Selected Settings page stayed legible at both accent extremes")
    }

    private static func verifySettingsInstructions() {
        for dark in [false, true] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            appearance.performAsCurrentDrawingAppearance {
                let stronger = SettingsInstruction.color(dark: dark, increasedContrast: true)
                let regular = SettingsInstruction.color(dark: dark, increasedContrast: false)
                // Request light text even when the drawing appearance is dark.
                let light = SettingsInstruction.color(dark: false, increasedContrast: false)
                guard let rgb = light.usingColorSpace(.sRGB),
                      rgb.redComponent < 0.01, rgb.greenComponent < 0.01, rgb.blueComponent < 0.01,
                      rgb.alphaComponent >= 0.6, rgb.alphaComponent < stronger.alphaComponent,
                      stronger == NSColor.labelColor, regular == (dark ? NSColor.secondaryLabelColor : light) else {
                    fputs("self-test failed: adaptive Settings instructions\n", stderr); exit(1)
                }
            }
        }
        print("Settings instructions preserved dark labels and strengthened increased contrast")
    }

    private static func verifyMenuBarIconPresentation() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        guard let button = item.button else { fatalError("Missing test status button") }
        // Exercise the real status-button presenter across all state transitions.
        // Pixel contrast is owned by AppKit; these checks guard its prerequisites.
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua,
                               .accessibilityHighContrastDarkAqua] {
            let appearance = NSAppearance(named: appearanceName)!
            button.appearance = appearance
            for highlighted in [false, true] {
                button.highlight(highlighted)
                for hover in [false, true] {
                    for found in [false, true] {
                        button.contentTintColor = .systemRed
                        MenuBarIconPresentation.apply(to: button,
                                                      hoverEnabled: hover, matchFound: found)
                        let expected = hover ? (found ? "Nuncid, detection on, ticket found" : "Nuncid, detection on")
                                             : "Nuncid, detection off."
                        guard button.image?.isTemplate == true,
                              button.contentTintColor == nil,
                              button.appearance === appearance,
                              button.isEnabled,
                              button.accessibilityLabel()?.hasPrefix(expected) == true,
                              button.accessibilityLabel()?.contains("ticket found") == (hover && found) else {
                            fputs("self-test failed: native menu-bar template appearance\n", stderr); exit(1)
                        }
                        let ordinaryLabel = button.accessibilityLabel()
                        MenuBarIconPresentation.apply(to: button,
                            hoverEnabled: hover, matchFound: found, updateReady: true)
                        guard button.image?.isTemplate == true, button.image?.size == NSSize(width: 20, height: 18),
                              button.contentTintColor == nil, button.appearance === appearance, button.isEnabled,
                              button.accessibilityLabel()?.hasPrefix((ordinaryLabel ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))) == true,
                              button.accessibilityLabel()?.contains("update ready") == true,
                              button.toolTip?.contains("Restart to Update") == true else {
                            fputs("self-test failed: update arrow retains native icon and access to install action\n", stderr); exit(1)
                        }
                        MenuBarIconPresentation.apply(to: button, hoverEnabled: hover, matchFound: found)
                        guard button.accessibilityLabel() == ordinaryLabel, button.toolTip?.contains("Update ready") == false else {
                            fputs("self-test failed: clearing readiness removes update badge accessibility state\n", stderr); exit(1)
                        }
                    }
                }
            }
        }
        button.appearance = nil
        MenuBarIconPresentation.apply(to: button, hoverEnabled: false, matchFound: false)
        guard button.appearance == nil, button.contentTintColor == nil else {
            fputs("self-test failed: status icon inherits menu-bar appearance\n", stderr); exit(1)
        }
    }

    static func runAndExit() -> Never {
        run()
        exit(0)
    }

    // Return normally before exit so isolated preference domains are cleaned up.
    private static func run() {
        let updateFailures = UpdateChecks.run()
        guard updateFailures.isEmpty else {
            fputs("self-test failed: updates: \(updateFailures.joined(separator: "; "))\n", stderr); exit(1)
        }
        verifyHeaderDragEvents()
        verifyTrackerDiscovery()
        // Synthetic directory: self-tests never read trackers or depend on the
        // operator's cached project catalog.
        TrackerDirectory.shared.replace(connections: TrackerConnection.defaults,
                                        projects: ProjectDescriptor.presentationHints, persist: false)
        let directoryFailures = TrackerDirectoryChecks.run()
        guard directoryFailures.isEmpty else {
            fputs("self-test failed: tracker directory: \(directoryFailures.joined(separator: "; "))\n", stderr); exit(1)
        }
        guard let icon = NuncidBrand.appArtwork, NuncidBrand.appIcon === icon,
              icon.size == NSSize(width: 1024, height: 1024),
              icon.representations.count == 1,
              let original = icon.representations.first,
              original.pixelsWide == 1024, original.pixelsHigh == 1024 else {
            fputs("self-test failed: original app artwork missing\n", stderr); exit(1)
        }
        print("Original app artwork loaded at full resolution")
        verifyMenuBarIconPresentation()
        verifyLabelContrast()
        verifySettingsInstructions()
        verifyMenuBarTargetSelection()
        verifyExploration()
        verifyCalendarV2()
        let permissionFailures = PermissionChecks.run()
        guard permissionFailures.isEmpty else {
            fputs("self-test failed: permission setup: \(permissionFailures.joined(separator: "; "))\n", stderr); exit(1)
        }
        do { try IdentityMigrationChecks.run() }
        catch { fputs("self-test failed: identity migration: \(error)\n", stderr); exit(1) }
        verifyMarkerAppearance()
        verifyResolverConcurrency()
        // A process-wide CLI override also affects isolated preference suites.
        // Scope each supported limit to this check and restore the original domain.
        let configured = ExplorationPreferences.load().parallelLookups
        for limit in 1...5 where limit != configured {
            let defaults = UserDefaults.standard
            let original = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            var limited = original
            limited["exploration.parallelLookups"] = limit
            defaults.setVolatileDomain(limited, forName: UserDefaults.argumentDomain)
            defer { defaults.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
            guard ExplorationPreferences.load().parallelLookups == limit else {
                fputs("self-test failed: isolated resolver preference\n", stderr); exit(1)
            }
            verifyResolverConcurrency()
        }
        let inspectionFailures = InspectionChecks.run()
        guard inspectionFailures.isEmpty else {
            fputs("self-test failed: inspection: \(inspectionFailures.joined(separator: "; "))\n", stderr); exit(1)
        }
        let contextFailures = ScreenReferenceChecks.run()
        guard contextFailures.isEmpty else {
            fputs("self-test failed: screen reference context: \(contextFailures.joined(separator: "; "))\n", stderr); exit(1)
        }
        let tokens = TokenParser.parse([
            "HAUSV-578 PAI-843 START-186 PHAROS-203 JANUS-455",
            "collision #130 bare 130 release 0.99.12",
        ])
        guard tokens.map(\.raw) == [
            "HAUSV-578", "PAI-843", "START-186", "PHAROS-203", "JANUS-455",
            "#130", "130", "0.99.12",
        ] else {
            fputs("self-test failed: token parsing: \(tokens.map(\.raw))\n", stderr)
            exit(1)
        }

        // Key and hash matches take precedence over overlapping versions.
        // Tied orders, repeated text and UTF-16 offsets identify distinct hits.
        let repeated = OCRContextFragment(text: "🙂 UX-12.4.5 #1.2.3 UX-12 #1", lineIndex: 2, order: 0)
        let parsed = TokenParser.parse(.init(fragments: [repeated, repeated]))
        let offsets = [3, 13, 20, 26]
        let kinds: [NearbyToken.Kind] = [.issueKey(project: "UX", number: 12), .hashNumber(1)]
        guard parsed.map(\.characterOffset) == offsets.flatMap({ [$0, $0] }),
              parsed.map(\.fragmentIndex) == [0, 1, 0, 1, 0, 1, 0, 1],
              parsed.map(\.kind) == (kinds + kinds).flatMap({ [$0, $0] }),
              parsed.map(\.raw) == ["UX-12", "#1", "UX-12", "#1"].flatMap({ [$0, $0] }) else {
            fputs("self-test failed: token overlap and repeated positions\n", stderr)
            exit(1)
        }
        print("Token passes preserved repeated IDs, overlapping versions and UTF-16 positions")

        let emittedHoverStates = [
            (false, false),
            (false, true),
            (true, false),
            (true, true),
            (true, false),
        ].map { hoverEnabled, matchFound in
            HoverMenuBarState.resolve(
                hoverEnabled: hoverEnabled,
                matchFound: matchFound
            )
        }
        guard emittedHoverStates == [.inactive, .inactive, .active, .matchFound, .active] else {
            fputs("self-test failed: emitted hover state drives the current menu bar icon\n", stderr)
            exit(1)
        }
        verifyMenuBarActivation()
        guard MenuBarAccessibilityPolicy.openMenuActionName == "Open Nuncid menu" else {
            fputs("self-test failed: menu bar accessibility menu action\n", stderr)
            exit(1)
        }
        var menuActionCount = 0
        let menuActionTarget = MenuBarActionTarget { menuActionCount += 1 }
        let menuActionItem = NSMenuItem(
            title: "Dispatch probe",
            action: #selector(MenuBarActionTarget.invoke(_:)),
            keyEquivalent: ""
        )
        menuActionItem.target = menuActionTarget
        guard NSStringFromSelector(menuActionItem.action!) == "invoke:",
              NSApp.sendAction(menuActionItem.action!, to: menuActionItem.target, from: menuActionItem),
              menuActionCount == 1 else {
            fputs("self-test failed: menu item selector dispatches its retained action target\n", stderr)
            exit(1)
        }
        guard SemanticVersion("1.2.0") == SemanticVersion("1.2.0"),
              SemanticVersion("1.2.0")! > SemanticVersion("1.1.9")!,
              SemanticVersion("2.0.0")! > SemanticVersion("1.99.99")!,
              ["1.2", "1.2.3.4", "v1.2.3", "1.02.3", "1.-2.3", "1.2.x", ""].allSatisfy({ SemanticVersion($0) == nil }) else {
            fputs("self-test failed: strict semantic version parsing and comparison\n", stderr)
            exit(1)
        }
        let newer = "260928130837.0.0"
        let attempt = Date(timeIntervalSinceReferenceDate: 750_000_000)
        let recorded = "Last check attempt · " + attempt.formatted(date: .abbreviated, time: .shortened)
        let rows: [(DownloadUpdateState, String, String?)] = [
            (.idle, recorded, "Check for Updates…"),
            (.checking, "Checking for updates…", nil),
            (.downloading, "Downloading \(newer)", nil),
            (.verifying, "Verifying \(newer)", nil),
            (.ready, "Ready to install \(newer)", "Restart to Update (Release 33)"),
            (.installing, "Restarting to install \(newer)", nil),
            (.current, "Nuncid is up to date", "Check for Updates…"),
            (.checkFailed, "Update check failed", "Retry Update Check"),
            (.failed, "Update failed \(newer)", "Retry Update"),
            (.unavailable, "Install the packaged app to enable updates.", nil)
        ]
        for (state, title, action) in rows {
            let row = UpdatePresentation(state, latestVersion: newer, sequence: 33, lastCheck: attempt,
                                         unavailableDetail: "Install the packaged app to enable updates.")
            guard row.menuTitle == title, row.lastAttempt == recorded, row.action?.title == action,
                  row.action?.title != row.status, !state.busy || row.detail == nil else {
                fputs("self-test failed: update status or action for \(state)\n", stderr); exit(1)
            }
        }
        guard UpdatePresentation(.idle).menuTitle == "No update check recorded",
              UpdatePresentation(.verifying).menuTitle == "Verifying",
              UpdatePresentation(.ready, latestVersion: newer).action == nil,
              UpdatePresentation(.unavailable).menuTitle == "Updates unavailable",
              UpdatePresentation.schedule(available: false, automatic: true, cadence: .weekly) == nil,
              UpdatePresentation.schedule(available: true, automatic: false, cadence: .daily) == "Automatic update checks off",
              UpdatePresentation.schedule(available: true, automatic: true, cadence: .weekly) == "Update checks · Every week" else {
            fputs("self-test failed: update history or schedule availability\n", stderr); exit(1)
        }
        let validCalendar = ["26.08.31", "26.08.31.14.05.09", "24.02.29", "00.01.01.00.00.00"]
        let invalidCalendar = ["2026.08.31", "26.8.31", "26.02.29", "26.04.31", "26.08.31.24.00.00", "26.08.31.12.60.00", "26.08.31.12.00", "26.13.01", "26.00.10"]
        guard CalendarVersion("26.09.00") == nil,
              CalendarVersion("26.09.06\n") == nil,
              validCalendar.allSatisfy({ CalendarVersion($0) != nil }),
              invalidCalendar.allSatisfy({ CalendarVersion($0) == nil }) else {
            fputs("self-test failed: strict calendar version parsing (inspr-calendar-v1)\n", stderr)
            exit(1)
        }
        guard CalendarVersion("24.02.29")! < CalendarVersion("26.01.01")!,
              CalendarVersion("26.08.31")! < CalendarVersion("26.08.31.14.05.09")!,
              CalendarVersion("26.08.31")! == CalendarVersion("26.08.31.00.00.00")!,
              CalendarVersion("26.08.31.14.05.09")! < CalendarVersion("26.08.31.14.05.10")! else {
            fputs("self-test failed: calendar ordering (short form normalizes to 00.00.00)\n", stderr)
            exit(1)
        }
        func legacyIdentity(_ raw: String) -> ReleaseIdentity? {
            ReleaseIdentity(rawVersion: raw, scheme: .legacy)
        }
        func calendarIdentity(_ raw: String) -> ReleaseIdentity? {
            ReleaseIdentity(rawVersion: raw, scheme: .calendar, sequence: ReleaseMigration.firstCalendarSequence + (raw == "26.09.06" ? 0 : 1))
        }
        guard legacyIdentity("1.2.0") != nil,
              calendarIdentity("26.09.06") != nil,
              ReleaseIdentity.unclassified("1.2.0")?.scheme == .legacy,
              ReleaseIdentity.unclassified("26.08.31") == nil,
              ReleaseIdentity.unclassified("26.11.11") == nil,
              legacyIdentity("26.11.11") == nil,
              calendarIdentity("1.2.0") == nil,
              ReleaseIdentity.unclassified("Development") == nil else {
            fputs("self-test failed: release identity discrimination (ambiguous or invalid values fail closed)\n", stderr)
            exit(1)
        }
        guard calendarIdentity("26.09.06")!.isNewerThan(legacyIdentity("1.2.0")!) == true,
              legacyIdentity("1.2.0")!.isNewerThan(calendarIdentity("26.09.06")!) == false,
              legacyIdentity("2.0.0") == nil,
              SemanticVersion("26.09.06") == nil,
              SemanticVersion("1.2.1")! > SemanticVersion("1.2.0")!,
              calendarIdentity("26.09.06.10.30.00")!.isNewerThan(calendarIdentity("26.09.06")!) == true,
              calendarIdentity("26.09.06")!.isNewerThan(calendarIdentity("26.09.06.10.30.00")!) == false,
              calendarIdentity("26.09.06")!.isNewerThan(calendarIdentity("26.09.06")!) == false else {
            fputs("self-test failed: mixed-era and same-day release ordering through the migration anchor\n", stderr)
            exit(1)
        }
        func calendarMetadata(_ version: String, sequence: Int, scheme: String = "inspr-calendar-v1") -> String {
            "\nSome user-facing release notes.\n\n<!-- nuncid-release-metadata\nversion-scheme: \(scheme)\nversion: \(version)\nrelease-channel: stable\nrelease-sequence: \(sequence)\n-->\n"
        }
        let firstSequence = ReleaseMigration.firstCalendarSequence
        let metadata = calendarMetadata("26.09.06", sequence: firstSequence)
        let sequenceLine = "release-sequence: \(firstSequence)"
        let invalidBodies: [String?] = [
            nil, "", "not release metadata", metadata.replacingOccurrences(of: "-->\n", with: ""),
            metadata.replacingOccurrences(of: sequenceLine, with: ""),
            metadata.replacingOccurrences(of: sequenceLine, with: "release-sequence: 0"),
            metadata.replacingOccurrences(of: sequenceLine, with: "release-sequence: -1"),
            metadata + metadata,
            metadata.replacingOccurrences(of: "inspr-calendar-v1", with: "unknown"),
            metadata.replacingOccurrences(of: sequenceLine, with: "release-sequence: \(firstSequence - 1)"),
            metadata.replacingOccurrences(of: sequenceLine, with: "release-sequence: 0\(firstSequence)"),
            metadata.replacingOccurrences(of: "release-channel: stable", with: "release-channel: beta"),
            metadata.replacingOccurrences(of: "version: 26.09.06", with: "version: 26.09.07"),
            metadata.replacingOccurrences(of: sequenceLine, with: "version: 26.09.06\n\(sequenceLine)")
        ]
        // Exercise the same metadata, ordering and archive path as Sparkle.
        func signedCandidate(_ installed: ReleaseIdentity?, _ version: String, _ body: String?) -> ReleaseIdentity? {
            let path = "https://github.com/markus-barta/nuncid/releases/download/v\(version)/Nuncid-\(version).zip"
            return SignedUpdatePolicy.identity(description: body, displayVersion: version,
                                               url: URL(string: path), installed: installed)
        }
        let bridge = legacyIdentity("1.2.1")
        let calendarStart = calendarIdentity("26.09.06")
        let sameDay = "26.09.06.10.30.00"
        guard let bridge, let calendarStart,
              ReleaseIdentity.fromReleaseTag("v1.2.1", body: nil) == bridge,
              ReleaseIdentity.fromReleaseTag("1.2.0", body: nil) == legacyIdentity("1.2.0"),
              ReleaseIdentity.fromReleaseTag("nightly", body: nil) == nil,
              ReleaseIdentity.fromReleaseTag("v26.09.06", body: metadata) == calendarStart,
              ReleaseIdentity.fromReleaseTag("v" + sameDay, body: calendarMetadata(sameDay, sequence: firstSequence + 1)) == calendarIdentity(sameDay),
              invalidBodies.allSatisfy({ ReleaseIdentity.fromReleaseTag("v26.09.06", body: $0) == nil }),
              legacyIdentity("1.2.0")!.isNewerThan(legacyIdentity("1.1.0")!) == true,
              bridge.isNewerThan(legacyIdentity("1.2.0")!) == true,
              bridge.isNewerThan(bridge) == false,
              legacyIdentity("1.1.0")!.isNewerThan(legacyIdentity("1.2.0")!) == false,
              ReleaseIdentity(rawVersion: "26.09.06", scheme: .calendar) == nil,
              ReleaseIdentity(rawVersion: "1.2.1", scheme: .legacy, sequence: 16) == nil,
              ReleaseIdentity(rawVersion: sameDay, scheme: .calendar, sequence: firstSequence)!
                  .isNewerThan(calendarStart) == nil,
              invalidBodies.allSatisfy({ signedCandidate(bridge, calendarStart.rawVersion, $0) == nil }),
              signedCandidate(nil, calendarStart.rawVersion, metadata) == nil,
              signedCandidate(bridge, "nightly", calendarMetadata("nightly", sequence: firstSequence)) == nil,
              signedCandidate(bridge, calendarStart.rawVersion, metadata) == calendarStart,
              signedCandidate(legacyIdentity("1.2.0"), calendarStart.rawVersion, metadata) == calendarStart,
              signedCandidate(calendarStart, calendarStart.rawVersion, metadata) == nil,
              signedCandidate(calendarStart, "1.2.0", calendarMetadata("1.2.0", sequence: 16, scheme: "legacy")) == nil,
              signedCandidate(calendarStart, sameDay, calendarMetadata(sameDay, sequence: firstSequence + 1)) == calendarIdentity(sameDay)
        else {
            fputs("self-test failed: signed update policy across release eras and the migration bridge\n", stderr)
            exit(1)
        }
        guard let catalogueVersion = ReleaseHistory.notes.first?.version else {
            fputs("self-test failed: empty version history catalogue\n", stderr)
            exit(1)
        }
        let packagedVersion = NuncidBrand.version == "Development" ? catalogueVersion : NuncidBrand.version
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard Bundle.main.bundleIdentifier == AppIdentity.bundleIdentifier,
                  let rawScheme = Bundle.main.object(forInfoDictionaryKey: "NuncidVersionScheme") as? String,
                  let scheme = VersionScheme.parse(rawScheme),
                  let sequence = Bundle.main.object(forInfoDictionaryKey: "NuncidReleaseSequence") as? Int,
                  Bundle.main.object(forInfoDictionaryKey: "NuncidReleaseChannel") as? String == ReleaseMigration.channel,
                  let identity = ReleaseIdentity(rawVersion: packagedVersion, scheme: scheme, sequence: sequence),
                  let external = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  external == (identity.calendarV2?.macOSShortVersion ?? identity.calendar?.macOSShortVersion ?? packagedVersion),
                  identity.calendar == nil || CalendarVersion.fromMacOSShortVersion(external)?.raw == packagedVersion,
                  identity.calendarV2 == nil || CalendarVersionV2.fromMacOSShortVersion(external)?.raw == packagedVersion else {
                fputs("self-test failed: packaged release identity\n", stderr); exit(1)
            }
        }
        guard ReleaseHistory.isValid(currentVersion: packagedVersion == "Development" ? catalogueVersion : packagedVersion),
              ReleaseHistory.notes.first?.versionScheme == NuncidBrand.releaseRecord?.identity?.scheme,
              ReleaseHistory.notes.allSatisfy({ note in
                  note.items.allSatisfy { !$0.label.isEmpty && !$0.detail.isEmpty }
              }) else {
            fputs("self-test failed: positive version history catalogue\n", stderr)
            exit(1)
        }
        guard CandidatePlanner.repo(for: "NUNCID") == "markus-barta/nuncid",
              CandidatePlanner.repo(for: "GLINT") == "markus-barta/nuncid",
              CandidatePlanner.repo(for: "PAI") == "inspr-at/paimos",
              CandidatePlanner.repo(for: "UNKNOWN") == nil else {
            fputs("self-test failed: canonical repo routing\n", stderr)
            exit(1)
        }
        let first = TicketLine(key: "GLINT-7", state: "in-progress", title: "First", source: "ppm")
        let second = TicketLine(key: "#7", state: "open", title: "Second", source: "gh")
        let duplicate = TicketLine(key: first.key, state: "open", title: "Later copy", source: first.source)
        let empty = TicketLine(key: "", state: "open", title: "Missing key", source: "ppm")
        guard HoverResultPolicy.visible(from: [[], []]).isEmpty,
              HoverResultPolicy.visible(from: [[empty, first], [duplicate, second]], limit: 2) == [first, second],
              HoverResultPolicy.visible(from: [[], [first], [], [second, first]]) == [first, second],
              HoverResultPolicy.visible(from: [[first, first], [second]], limit: 1) == [first],
              HoverResultPolicy.visible(from: [[first]], limit: 0).isEmpty,
              HoverResultPolicy.visible(from: (1...20).map {
                  [TicketLine(key: "PAI-\($0)", state: "open", title: "Result \($0)", source: "ppm")]
              }).count == HoverResultPolicy.maximumResults else {
            fputs("self-test failed: visible result policy\n", stderr)
            exit(1)
        }
        let suite = "NuncidSelfTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            fputs("self-test failed: isolated preferences\n", stderr)
            exit(1)
        }
        defer { defaults.removePersistentDomain(forName: suite); defaults.synchronize() }
        defaults.set("always", forKey: "triggerMode")
        let customInspect = HotKey(keyCode: 2, modifiers: [.command, .control], keyLabel: "D")
        let relabeled = HotKey(keyCode: 49, modifiers: [.option], keyLabel: "Leertaste")
        let alternatePin = HotKey(keyCode: 49, modifiers: [.shift, .option], keyLabel: "Leertaste")
        let otherKey = HotKey(keyCode: 48, modifiers: [.option], keyLabel: "Space")
        let extraFlag = HotKey(keyCode: 49, modifiers: [.option, HotKeyModifiers(rawValue: 1 << 8)], keyLabel: "Space")
        guard relabeled != .inspect,
              HotKey.pin.conflicts(with: alternatePin),
              NuncidPreferences.shortcutsConflict(inspect: .inspect, pin: relabeled),
              NuncidPreferences.shortcutsConflict(inspect: alternatePin, pin: .pin),
              ShortcutCapturePolicy.decision(for: relabeled, forbiddenHotKey: .inspect) == .rejectDuplicate,
              ShortcutCapturePolicy.decision(for: extraFlag, forbiddenHotKey: .inspect) == .rejectDuplicate,
              ShortcutCapturePolicy.decision(for: relabeled, forbiddenHotKey: .pin) == .accept(relabeled),
              !HotKey.inspect.conflicts(with: otherKey),
              !HotKey.pin.conflicts(with: nil) else {
            fputs("self-test failed: shortcut conflicts must match macOS registration\n", stderr)
            exit(1)
        }
        let f19 = HotKey(keyCode: 80, modifiers: [], keyLabel: "F19")
        NuncidPreferences.save(customInspect, key: "inspectHotKey", defaults: defaults)
        NuncidPreferences.save(nil, key: "pinHotKey", defaults: defaults)
        guard NuncidPreferences.load(defaults: defaults) == NuncidPreferences(
            inspectHotKey: customInspect,
            pinHotKey: nil
        ) else {
            fputs("self-test failed: persisted preferences\n", stderr)
            exit(1)
        }
        NuncidPreferences.save(f19, key: "pinHotKey", defaults: defaults)
        guard NuncidPreferences.load(defaults: defaults).pinHotKey == f19 else {
            fputs("self-test failed: persisted F19 shortcut\n", stderr)
            exit(1)
        }
        let unsafePlainKey = HotKey(keyCode: 0, modifiers: [.shift], keyLabel: "A")
        let escape = HotKey(keyCode: 53, modifiers: [], keyLabel: "Esc")
        let backwardDelete = HotKey(keyCode: 51, modifiers: [], keyLabel: "Delete")
        let forwardDelete = HotKey(keyCode: 117, modifiers: [], keyLabel: "Forward Delete")
        guard HotKey.inspect.label == "⌥Space", HotKey.pin.label == "⌥⇧Space",
              HotKey.inspect.isSafeGlobalShortcut,
              HotKey(keyCode: 120, modifiers: [], keyLabel: "F2").isSafeGlobalShortcut,
              HotKey(keyCode: 122, modifiers: [], keyLabel: "F1").isSafeGlobalShortcut,
              HotKey(keyCode: 111, modifiers: [], keyLabel: "F12").isSafeGlobalShortcut,
              HotKey(keyCode: 105, modifiers: [], keyLabel: "F13").isSafeGlobalShortcut,
              f19.isSafeGlobalShortcut,
              HotKey(keyCode: 90, modifiers: [], keyLabel: "F20").isSafeGlobalShortcut,
              HotKey.functionKeyLabel(for: f19.keyCode) == "F19",
              !HotKey(keyCode: 123, modifiers: [], keyLabel: "←").isSafeGlobalShortcut,
              !unsafePlainKey.isSafeGlobalShortcut,
              ShortcutCapturePolicy.decision(for: f19, forbiddenHotKey: nil) == .accept(f19),
              ShortcutCapturePolicy.decision(for: unsafePlainKey, forbiddenHotKey: nil) == .rejectUnsafe,
              ShortcutCapturePolicy.decision(for: escape, forbiddenHotKey: nil) == .cancel,
              ShortcutCapturePolicy.decision(for: backwardDelete, forbiddenHotKey: nil) == .clear,
              ShortcutCapturePolicy.decision(for: forwardDelete, forbiddenHotKey: nil) == .clear,
              ShortcutCapturePolicy.decision(for: f19, forbiddenHotKey: f19) == .rejectDuplicate,
              NuncidPreferences.shortcutsConflict(inspect: .inspect, pin: .inspect),
              !NuncidPreferences.shortcutsConflict(inspect: .inspect, pin: .pin),
              !NuncidPreferences.shortcutsConflict(inspect: nil, pin: .pin) else {
            fputs("self-test failed: global shortcuts\n", stderr)
            exit(1)
        }
        guard PinCommandPolicy.action(for: .hidden) == .openPinned,
              PinCommandPolicy.action(for: .temporary) == .pinTemporary,
              PinCommandPolicy.action(for: .pinnedInactive) == .focusPinned,
              PinCommandPolicy.action(for: .pinnedActive) == .closePinned else {
            fputs("self-test failed: pin command state transitions\n", stderr)
            exit(1)
        }
        func hint(_ pinned: Bool, _ focused: Bool, detection: Bool = true, label: String? = "F19") -> String? {
            let state = PanelInteractionState(visible: true, pinned: pinned, focused: focused)
            return PinCommandPolicy.shortcutHint(for: state, label: label, detectionEnabled: detection)
        }
        guard hint(false, false) == "F19  Pin", hint(false, true) == "F19  Pin",
              hint(true, false) == "F19  Focus", hint(true, false, detection: false) == "F19  Focus",
              hint(true, true) == "F19  Unpin", hint(true, true, detection: false) == "F19  Unpin & close",
              hint(false, true, label: nil) == nil, hint(true, true, label: "") == nil,
              PinCommandPolicy.shortcutHint(for: .hidden, label: "F19", detectionEnabled: false) == nil else {
            fputs("self-test failed: card shortcut hints follow focus and detection state\n", stderr)
            exit(1)
        }
        guard CircularNavigation.advancedIndex(current: 0, direction: -1, count: 3) == 2,
              CircularNavigation.advancedIndex(current: 2, direction: 1, count: 3) == 0,
              CircularNavigation.advancedIndex(current: 1, direction: 1, count: 3) == 2,
              CircularNavigation.advancedIndex(current: 7, direction: 1, count: 0) == 0 else {
            fputs("self-test failed: circular result navigation\n", stderr)
            exit(1)
        }
        let visibleFrame = CGRect(x: 100, y: 200, width: 800, height: 600)
        guard PanelPlacement.clamped(origin: CGPoint(x: -500, y: 2_000), size: CGSize(width: 300, height: 200), visibleFrame: visibleFrame) == CGPoint(x: 108, y: 592),
              PanelPlacement.clamped(origin: CGPoint(x: 400, y: 350), size: CGSize(width: 300, height: 200), visibleFrame: visibleFrame) == CGPoint(x: 400, y: 350) else {
            fputs("self-test failed: screen clamping\n", stderr)
            exit(1)
        }
        var editing = PinnedEditState()
        editing.appendDigits("2"); editing.appendDigits("03")
        guard editing.numberBuffer == "203", editing.projectQuery.isEmpty,
              editing.backspace() == .number, editing.numberBuffer == "20" else {
            fputs("self-test failed: rapid numeric editing\n", stderr)
            exit(1)
        }
        editing.appendLetters("ph")
        editing.appendLetters("raos")
        guard editing.numberBuffer == nil, editing.projectQuery == "phraos",
              editing.backspace() == .project, editing.projectQuery == "phrao" else {
            fputs("self-test failed: project edit and backspace\n", stderr)
            exit(1)
        }
        editing.clear()
        guard !editing.hasInput else {
            fputs("self-test failed: clearing pinned input\n", stderr)
            exit(1)
        }
        for bad in ["", "A", "A_LONG_PREFIX", "OVERLONGPROJECT"] {
            editing.appendLetters(bad)
            editing.appendHyphen()
            editing.appendDigits("42")
            guard editing.completeKey == nil else {
                fputs("self-test failed: an invalid prefix became a ticket\n", stderr); exit(1)
            }
            editing.clear()
        }
        editing.appendLetters("s")
        editing.appendDigits("2")
        editing.appendHyphen()
        editing.appendDigits("012")
        guard editing.completeKey?.project == "S2", editing.completeKey?.number == 12,
              editing.backspace() == .literal, editing.completeKey?.number == 1 else {
            fputs("self-test failed: exact editing with an alphanumeric project\n", stderr); exit(1)
        }
        let pasteTokens = TokenParser.parse(["PHAROS-203", "#123", "456"])
        guard pasteTokens.map(\.kind) == [.issueKey(project: "PHAROS", number: 203), .hashNumber(123), .bareNumber(456)] else {
            fputs("self-test failed: pasted ticket forms\n", stderr)
            exit(1)
        }
        let compactPRTokens = TokenParser.parse(["PR#42", "pr#43"])
        guard compactPRTokens.map(\.kind) == [.hashNumber(42), .hashNumber(43)] else {
            fputs("self-test failed: case-symmetric compact PR parsing\n", stderr); exit(1)
        }
        guard ProjectMatcher.bestMatch(for: "nunc")?.key == "NUNCID",
              ProjectMatcher.bestMatch(for: "phraos")?.key == "PHAROS",
              ProjectMatcher.bestMatch(for: "pamo")?.key == "PAI",
              ProjectMatcher.bestMatch(for: "haus")?.key == "HAUSV",
              ProjectMatcher.damerauLevenshtein("phraos", "pharos") == 1 else {
            fputs("self-test failed: fuzzy project matching\n", stderr)
            exit(1)
        }
        guard PinnedTicketContext.load(defaults: defaults) == nil,
              ResolutionContext.load(defaults: defaults).rememberedProject(for: .ppm) == nil,
              ResolutionContext.load(defaults: defaults).rememberedProject(for: .pma) == nil else {
            fputs("self-test failed: empty context invented a project\n", stderr); exit(1)
        }
        defaults.set("ppm", forKey: "lastSeenTracker")
        defaults.set("PAI", forKey: "lastPPMProject")
        defaults.set(843, forKey: "pinnedNumber")
        for project in [nil, "", "KEY", "BAD-KEY"] {
            defaults.set(project, forKey: "pinnedProject")
            guard PinnedTicketContext.load(defaults: defaults) == nil else {
                fputs("self-test failed: malformed or absent pin used tracker history\n", stderr); exit(1)
            }
        }
        let pinned = PinnedTicketContext(project: "PAI", number: 843)
        pinned.persist(defaults: defaults)
        guard PinnedTicketContext.load(defaults: defaults) == pinned else {
            fputs("self-test failed: pinned ticket context\n", stderr)
            exit(1)
        }
        // A stored activation.mode wins even when unrecognized. Only an
        // explicit Off disables the old shortcut, and only on first upgrade.
        let migrations: [(String?, String?, Bool)] = [
            (nil, nil, false), (nil, "off", true), ("off", "always", true),
            ("toggleHover", "off", false), ("pressToScan", "off", false),
            ("dwell", nil, false), ("continuous", nil, false), ("hold", nil, false),
            (nil, "always", false), (nil, "option", false), ("unknown", "off", false)
        ]
        for (mode, trigger, disabled) in migrations {
            let name = "NuncidSelfTests.Migration.\(UUID().uuidString)"
            guard let store = UserDefaults(suiteName: name) else { exit(1) }
            defer { store.removePersistentDomain(forName: name) }
            store.set(mode, forKey: "activation.mode")
            store.set(trigger, forKey: "triggerMode")
            NuncidPreferences.save(customInspect, key: "inspectHotKey", defaults: store)
            ExplorationPreferences.migrateShortcutIfNeeded(defaults: store)
            guard NuncidPreferences.load(defaults: store).inspectHotKey == (disabled ? nil : customInspect),
                  store.bool(forKey: "exploration.shortcutsMigrated"),
                  store.string(forKey: "activation.mode") == mode,
                  store.string(forKey: "triggerMode") == trigger,
                  store.object(forKey: "activation.scanFeedbackEnabled") == nil else {
                fputs("self-test failed: legacy shortcut precedence or rollback data\n", stderr); exit(1)
            }
            NuncidPreferences.save(f19, key: "inspectHotKey", defaults: store)
            ExplorationPreferences.migrateShortcutIfNeeded(defaults: store)
            guard NuncidPreferences.load(defaults: store).inspectHotKey == f19 else {
                fputs("self-test failed: upgrade overwrote a new shortcut\n", stderr); exit(1)
            }
        }
        let stableAnchor = ScanFeedbackAnchor(
            literal: "GLINT-24",
            bounds: CGRect(x: 120.1, y: 340.1, width: 72.1, height: 18.1)
        )
        let reconstructedAnchor = ScanFeedbackAnchor(
            literal: "GLINT-24",
            bounds: CGRect(x: 120.2, y: 340.2, width: 72.2, height: 18.2)
        )
        let changedAnchor = ScanFeedbackAnchor(
            literal: "GLINT-25",
            bounds: CGRect(x: 120.1, y: 340.1, width: 72.1, height: 18.1)
        )
        let scannedSource = LookupSourceSnapshot(
            processIdentifier: 42,
            windowIdentifier: 7,
            windowBounds: CGRect(x: 10, y: 20, width: 900, height: 700),
            windowTitle: "NUNCID-52"
        )
        let movedSource = LookupSourceSnapshot(
            processIdentifier: 42,
            windowIdentifier: 7,
            windowBounds: CGRect(x: 11, y: 20, width: 900, height: 700),
            windowTitle: "NUNCID-52"
        )
        guard stableAnchor.id == reconstructedAnchor.id,
              stableAnchor.id != changedAnchor.id,
              stableAnchor.id != ScanFeedbackAnchorID(literal: stableAnchor.literal, bounds: stableAnchor.bounds.offsetBy(dx: 1, dy: 0)),
              scannedSource != movedSource else {
            fputs("self-test failed: stable anchor identity and source movement\n", stderr); exit(1)
        }
        let owners = [Tracker.ppm, .pma].map { ProjectDescriptor(key: "NUNCID", name: "Synthetic", aliases: [], tracker: $0) }
        let manualDirectory = TrackerDirectory(connections: TrackerConnection.defaults, projects: owners, persists: false)
        guard manualDirectory.manualRoute(for: "GLINT") == .choose([.ppm, .pma], verified: true),
              manualDirectory.manualRoute(for: "NUNCID", continuing: .pma) == .direct(.pma),
              manualDirectory.manualRoute(for: "UNSEEN", continuing: .ppm) == .direct(.ppm),
              manualDirectory.manualRoute(for: "UNSEEN") == .choose([.ppm, .pma], verified: false) else {
            fputs("self-test failed: ambiguous manual lookup must have an explicit destination\n", stderr); exit(1)
        }
        let presentation = PresentationPreferences(
            alternativePreviews: 5,
            textSize: .extraLarge,
            width: .wide,
            density: .detailed,
            surface: .solid
        )
        presentation.persist(defaults: defaults)
        guard PresentationPreferences.load(defaults: defaults) == presentation,
              presentation.circularAlternativeIndices(count: 4, selectedIndex: 3) == [0, 1, 2] else {
            fputs("self-test failed: ticket appearance persistence/navigation\n", stderr)
            exit(1)
        }
        var customPresentation = presentation
        customPresentation.width = .custom
        customPresentation.customWidth = 777
        customPresentation.customHeight = 333
        customPresentation.persist(defaults: defaults)
        let neighborRail = NeighborRailPolicy.indices(count: 7, selectedIndex: 3, visibleCount: 6)
        let customOverlay = OverlayMetrics.size(
            lines: [],
            sticky: true,
            preferences: customPresentation,
            visibleFrame: CGRect(x: 0, y: 0, width: 720, height: 300)
        )
        let popupPreferences = PopupInteractionPreferences(
            scrollModifier: .command,
            restorePinned: true,
            showAllDetectedIDsWhenPinned: true
        )
        popupPreferences.persist(defaults: defaults)
        let forwardGeneration = 1
        let reverseGeneration = 2
        let staleCompletedGeneration = TicketTitleSettlePolicy.completedGeneration(
            current: 0,
            callbackGeneration: forwardGeneration
        )
        let reverseCompletedGeneration = TicketTitleSettlePolicy.completedGeneration(
            current: staleCompletedGeneration,
            callbackGeneration: reverseGeneration
        )
        let alreadySettledGeneration = 7
        let nextResultSetFlightGeneration = TicketTitleSettlePolicy.nextGeneration(
            after: alreadySettledGeneration
        )
        let upwardRail = SpatialRailTransitionPolicy.boundaries(navigationDirection: 1)
        let downwardRail = SpatialRailTransitionPolicy.boundaries(navigationDirection: -1)
        guard PresentationPreferences.load(defaults: defaults) == customPresentation,
              customOverlay == CGSize(width: 704, height: 284),
              neighborRail.previous == [0, 1, 2],
              neighborRail.next == [4, 5, 6],
              TicketKeyMotionPolicy.style(reduceMotion: false) == .matchedFlight,
              TicketKeyMotionPolicy.style(reduceMotion: true) == .opacityOnly,
              TicketKeyMotionPolicy.titleSettleDelay >= 0.34,
              forwardGeneration == 1,
              reverseGeneration == 2,
              !TicketTitleSettlePolicy.isSettled(
                  navigationGeneration: reverseGeneration,
                  settledGeneration: staleCompletedGeneration,
                  reduceMotion: false
              ),
              TicketTitleSettlePolicy.isSettled(
                  navigationGeneration: reverseGeneration,
                  settledGeneration: reverseCompletedGeneration,
                  reduceMotion: false
              ),
              TicketTitleSettlePolicy.isSettled(
                  navigationGeneration: reverseGeneration,
                  settledGeneration: 0,
                  reduceMotion: true
              ),
              nextResultSetFlightGeneration == 8,
              !TicketTitleSettlePolicy.isSettled(
                  navigationGeneration: nextResultSetFlightGeneration,
                  settledGeneration: alreadySettledGeneration,
                  reduceMotion: false
              ),
              upwardRail.insertion == .bottom,
              upwardRail.removal == .top,
              downwardRail.insertion == .top,
              downwardRail.removal == .bottom,
              SpatialRailTransitionPolicy.directionLeadTime > 0,
              SpatialRailTransitionPolicy.directionLeadTime <= 1.0 / 60.0,
              ProjectMatchLabel(input: "sample", key: "SAMPLE").query == nil,
              ProjectMatchLabel(input: "SAMPLE2", key: "SAMPLE2").description == "Project SAMPLE2",
              ProjectMatchLabel(input: "workspace", key: "WWWWWWWWWWWW").description ==
                  "Typed workspace. Matched project WWWWWWWWWWWW.",
              ProjectMatchLabel(input: "projectaplha", key: "PROJECTALPHA").query == "projectaplha",
              PopupInteractionPreferences.load(defaults: defaults) == popupPreferences,
              PopupScrollModifier.option.matches([.option, .capsLock]),
              !PopupScrollModifier.option.matches([.option, .shift]) else {
            fputs("self-test failed: custom popup geometry, rail, and interaction preferences\n", stderr); exit(1)
        }
        let ppmDestination = TicketLine(key: "NUNCID-35", state: "done", title: "Link", source: "ppm").destinationURL
        let githubDestination = TicketLine(key: "#184", state: "open", title: "Link", source: "gh", metadata: "markus-barta/nuncid · pull request").destinationURL
        guard ppmDestination?.absoluteString == "https://aeon.barta.cm/p/NUNCID/NUNCID-35",
              githubDestination?.absoluteString == "https://github.com/markus-barta/nuncid/pull/184" else {
            fputs("self-test failed: source destination links\n", stderr); exit(1)
        }
        let naturalSingle = OverlayMetrics.size(
            lines: [TicketLine(key: "NUNCID-1", state: "open", title: "Short result", source: "ppm")],
            sticky: false,
            preferences: .defaults,
            visibleFrame: CGRect(x: 0, y: 0, width: 1_200, height: 800)
        )
        guard naturalSingle.height < OverlaySizePolicy.minimum.height,
              OverlayMetrics.temporaryBodyHeight(totalHeight: naturalSingle.height) == naturalSingle.height - OverlayMetrics.outerPadding * 2 - 28 else {
            fputs("self-test failed: naturally measured popup height and temporary body budget\n", stderr); exit(1)
        }
        guard AppearanceResetPolicy.shouldKeepUndo(previous: presentation, current: .defaults),
              !AppearanceResetPolicy.shouldKeepUndo(previous: presentation, current: presentation),
              !AppearanceResetPolicy.shouldKeepUndo(previous: nil, current: .defaults) else {
            fputs("self-test failed: appearance reset undo lifecycle\n", stderr); exit(1)
        }
        let previewLines = (1...6).map {
            TicketLine(key: "GLINT-\($0)", state: "open", title: "Preview \($0)", source: "ppm", detail: "Detail")
        }
        let variedPrimaryLines = [
            TicketLine(key: "NUNCID-16", state: "done", title: "Short title", source: "ppm"),
            TicketLine(key: "HAUSV-38", state: "in-progress", title: "A much longer title that wraps and proves the primary card does not move while identities travel", source: "ppm", metadata: "ticket · high priority", detail: "Longer supporting detail occupies the stable slot without pushing either spatial rail.")
        ]
        let stablePrimary = OverlayMetrics.stableSlots(
            lines: variedPrimaryLines,
            preferences: presentation,
            width: presentation.width.points
        )
        let individualPrimaryHeights = variedPrimaryLines.map({
            OverlayMetrics.primarySlots(line: $0, preferences: presentation, width: presentation.width.points).height
        })
        guard individualPrimaryHeights.allSatisfy({ stablePrimary.height >= $0 }),
              stablePrimary.title == variedPrimaryLines.map({
                  OverlayMetrics.primaryTitleHeight(
                      line: $0,
                      preferences: presentation,
                      width: presentation.width.points
                  )
              }).max() else {
            fputs("self-test failed: stable primary slot and ticket-key motion policy\n", stderr); exit(1)
        }
        // The title and supporting text maxima need not come from the same
        // result. A new title on the same ID and width must resize its slot.
        let multiline = TicketLine(key: "APP-1", state: "open", title: "First\nSecond", source: "ppm")
        let detail = TicketLine(key: "APP-2", state: "open", title: "Short", source: "ppm", detail: "One\nTwo")
        let shortened = TicketLine(key: "APP-1", state: "open", title: "First", source: "ppm")
        let width = CardWidth.standard.points
        let single = OverlayMetrics.primarySlots(line: detail, preferences: .defaults, width: width)
        let tall = OverlayMetrics.primarySlots(line: multiline, preferences: .defaults, width: width)
        let mixed = OverlayMetrics.sizing(lines: [multiline, detail], preferences: .defaults)
        let changed = OverlayMetrics.sizing(lines: [shortened, detail], preferences: .defaults)
        guard tall.title > single.title, mixed.window == mixed.content.size,
              mixed.content.slots == .init(height: single.height - single.title + tall.title, title: tall.title),
              changed.content.slots == single, changed.window.width == mixed.window.width,
              changed.window.height < mixed.window.height else {
            fputs("self-test failed: same-width card change or independent title and detail slots\n", stderr); exit(1)
        }
        let titleFont = NSFont.systemFont(ofSize: 17, weight: .semibold)
        let wrapped = String(repeating: "🌎 Straße 空 مرحبا ", count: 40)
        for limit in 1...4 {
            let measured = OverlayMetrics.boundedTextHeight(wrapped, font: titleFont, width: 160, lineLimit: limit)
            guard measured == OverlayMetrics.lineHeight(for: titleFont) * CGFloat(limit) else {
                fputs("self-test failed: clipped multilingual card text\n", stderr); exit(1)
            }
        }
        var shortTemporaryPreferences = customPresentation
        shortTemporaryPreferences.alternativePreviews = 6
        shortTemporaryPreferences.customWidth = 420
        shortTemporaryPreferences.customHeight = 260
        let shortTemporarySize = OverlayMetrics.size(
            lines: previewLines,
            sticky: false,
            preferences: shortTemporaryPreferences,
            visibleFrame: CGRect(x: 0, y: 0, width: 1_200, height: 800)
        )
        let shortTemporaryNeighbors = OverlayMetrics.visibleAlternativeCount(
            lineCount: previewLines.count,
            preferences: shortTemporaryPreferences,
            primary: OverlayMetrics.stableSlots(lines: previewLines, preferences: shortTemporaryPreferences, width: shortTemporarySize.width).height,
            totalHeight: shortTemporarySize.height,
            sticky: false
        )
        guard shortTemporarySize == CGSize(width: 420, height: 260),
              shortTemporaryNeighbors < shortTemporaryPreferences.alternativePreviews else {
            fputs("self-test failed: short temporary card adaptive neighbor budget\n", stderr); exit(1)
        }
        let previewHeight = OverlayMetrics.preferredHeight(lines: previewLines, sticky: true, preferences: presentation)
        let previewScale = OverlayMetrics.previewScale(
            contentWidth: presentation.width.points,
            availableWidth: 556,
            contentHeight: previewHeight,
            maximumHeight: 300
        )
        var noAlternatives = presentation
        noAlternatives.alternativePreviews = 0
        guard presentation.width.points * previewScale <= 556.001,
              previewHeight * previewScale <= 300.001,
              previewScale > 0,
              noAlternatives.circularAlternativeIndices(count: 6, selectedIndex: 0).isEmpty,
              OverlayMetrics.preferredHeight(lines: previewLines, sticky: true, preferences: noAlternatives) < previewHeight else {
            fputs("self-test failed: bounded XL appearance preview\n", stderr)
            exit(1)
        }
        let constrainedOverlay = OverlayMetrics.size(
            lines: previewLines,
            sticky: true,
            preferences: presentation,
            visibleFrame: CGRect(x: 0, y: 0, width: 900, height: 330)
        )
        let pinnedBody = OverlayMetrics.pinnedBodyHeight(totalHeight: constrainedOverlay.height)
        guard pinnedBody > 0,
              pinnedBody + OverlayMetrics.pinnedReservedChromeHeight <= constrainedOverlay.height + 0.001 else {
            fputs("self-test failed: footer-safe max-stress pinned layout\n", stderr); exit(1)
        }
        let shortStressLines = [
            TicketLine(
                key: "GLINT-24",
                state: "in-progress",
                title: "Make detailed ticket cards adapt precisely to long real-world titles without hiding alternatives",
                source: "ppm",
                metadata: "ticket · high priority · release 0.3",
                detail: "A deliberately long tracker detail verifies that the primary result remains legible while every alternative row is either fully visible or omitted from the rail."
            )
        ] + Array(previewLines.prefix(5))
        let requestedCard = CGSize(width: 420, height: 260)
        let shortLines = [shortStressLines[0],
            TicketLine(key: "LONGPROJECT1-123456789", state: "open", title: "First", source: "ppm"),
            TicketLine(key: "LONGPROJECT1-123456790", state: "open", title: "Second", source: "ppm")]
        let shortLayout = OverlayMetrics.inspectionLayout(requested: requestedCard, lines: shortLines,
                                                          preferences: shortTemporaryPreferences)
        let loneLayout = OverlayMetrics.inspectionLayout(requested: requestedCard, lines: [shortLines[0]],
                                                         preferences: shortTemporaryPreferences)
        let normalLayout = OverlayMetrics.inspectionLayout(requested: CGSize(width: 590, height: 600),
                                                           lines: shortLines, preferences: .defaults)
        var singleCard = shortTemporaryPreferences
        singleCard.density = .detailed
        singleCard.textSize = .extraLarge
        let singleLines = [shortLines[0]]
        let fitted = OverlayMetrics.sizing(lines: singleLines, preferences: singleCard, browseResults: false)
        let content = fitted.content
        let natural = CGSize(width: content.size.width, height: content.size.height - InspectionZoom.headerHeight)
        let available = CGSize(width: requestedCard.width, height: requestedCard.height - InspectionZoom.headerHeight)
        let scale = InspectionZoom.contentScale(natural: natural, available: available)
        guard fitted.window == requestedCard, !content.compactNeighbors,
              content.slots == OverlayMetrics.stableSlots(lines: singleLines, preferences: singleCard, width: content.size.width),
              content.slots.height <= OverlayMetrics.pinnedBodyHeight(totalHeight: content.size.height),
              abs(natural.width * scale - available.width) < 1 else {
            fputs("self-test failed: single ticket wasted width or lost its saved size\n", stderr)
            exit(1)
        }
        let smallest = InspectionZoom.minimumWindow
        let smallHeight = smallest.height - InspectionZoom.headerHeight
        let smallRow = OverlayMetrics.ActionRow(preferences: singleCard, window: smallest, bodyScale: scale)
        let defaultRow = OverlayMetrics.ActionRow(preferences: .defaults, window: smallest, bodyScale: 0.5)
        guard OverlayMetrics.summaryTitleLines(height: smallHeight, row: smallRow, hasBanner: false) == 2,
              OverlayMetrics.summaryTitleLines(height: smallHeight, row: defaultRow, hasBanner: false) == 2,
              OverlayMetrics.summaryTitleLines(height: 95, row: defaultRow, hasBanner: false) == 2,
              OverlayMetrics.summaryTitleLines(height: 95, row: defaultRow, hasBanner: true) == 1,
              OverlayMetrics.summaryTitleLines(height: 89, row: defaultRow, hasBanner: true) == 1,
              OverlayMetrics.summaryTitleLines(height: 88.5, row: defaultRow, hasBanner: true) == 1,
              OverlayMetrics.summaryTitleLines(height: 88, row: defaultRow, hasBanner: true) == 0,
              OverlayMetrics.summaryTitleLines(height: smallHeight, row: defaultRow, hasBanner: true) == 0,
              OverlayMetrics.summaryTitleLines(height: 103, row: defaultRow, hasBanner: true) == 1,
              OverlayMetrics.summaryTitleLines(height: 103.5, row: defaultRow, hasBanner: true) == 2,
              OverlayMetrics.summaryTitleLines(height: 105, row: defaultRow, hasBanner: true) == 2,
              OverlayMetrics.summaryTitleLines(height: 108, row: defaultRow, hasBanner: true) == 2,
              OverlayMetrics.summaryTitleLines(height: smallRow.bottom + 30, row: smallRow, hasBanner: false) == 2,
              OverlayMetrics.summaryTitleLines(height: smallRow.bottom + 29.5, row: smallRow, hasBanner: false) == 1,
              OverlayMetrics.summaryTitleLines(height: smallRow.bottom + 20, row: smallRow, hasBanner: false) == 1,
              OverlayMetrics.summaryTitleLines(height: smallHeight, row: nil, hasBanner: false) == 1,
              OverlayMetrics.summaryTitleLines(height: 105, row: nil, hasBanner: true) == 2 else {
            fputs("self-test failed: compact title clipped or displaced a neighbor\n", stderr)
            exit(1)
        }
        var compact = PresentationPreferences.defaults
        compact.width = .compact
        compact.textSize = .small
        compact.density = .detailed
        let crowded = OverlayMetrics.ActionRow(preferences: compact, window: smallest, bodyScale: 0.5)
        guard OverlayMetrics.bannerInset(height: smallHeight, row: crowded) == 6,
              OverlayMetrics.bannerInset(height: smallHeight + 5, row: crowded) == 1,
              OverlayMetrics.bannerInset(height: smallHeight + 6, row: crowded) == 0,
              OverlayMetrics.bannerInset(height: smallHeight, row: defaultRow) == 0,
              OverlayMetrics.bannerInset(height: smallHeight, row: nil) == 0 else {
            fputs("self-test failed: banner backing covers the heading or moved at a safe size\n", stderr)
            exit(1)
        }
        print("Single ticket used the full width of a short card without resizing the window")
        let bodyHeight = shortLayout.size.height - InspectionZoom.headerHeight
        let reserved = 2 * (OverlayMetrics.compactRowHeight(shortTemporaryPreferences) + OverlayMetrics.sectionSpacing)
        let measured = OverlayMetrics.stableSlots(lines: shortLines, preferences: shortTemporaryPreferences,
                                                  width: shortLayout.size.width)
        guard shortLayout.slots == measured, shortLayout.compactNeighbors, shortLayout == loneLayout, !normalLayout.compactNeighbors,
              normalLayout.size == CGSize(width: 590, height: 600),
              shortLayout.size.width > requestedCard.width,
              reserved + measured.height <= OverlayMetrics.pinnedBodyHeight(totalHeight: shortLayout.size.height) else {
            fputs("self-test failed: adjacent IDs and stable primary slot on a short card\n", stderr)
            exit(1)
        }
        let naturalBody = CGSize(width: shortLayout.size.width, height: bodyHeight)
        func summaryAt(_ height: CGFloat, previously: Bool) -> Bool {
            OverlayMetrics.needsSummary(natural: CGSize(width: 420, height: 300),
                available: CGSize(width: 420, height: height), idSize: 12.5, wasSummary: previously, liveResize: true)
        }
        guard summaryAt(239, previously: false), summaryAt(241, previously: true),
              !summaryAt(241, previously: false), !summaryAt(242, previously: true) else {
            fputs("self-test failed: compact threshold and resize hysteresis\n", stderr)
            exit(1)
        }
        // Zoom steps (including a re-open) must give the same answer from
        // either direction, on fractional and pixel-rounded result heights.
        for start in [70, 90] {
            for height in 210...600 {
                let body = CGSize(width: CardWidth.standard.points, height: CGFloat(height))
                var previous = false
                for percent in [start, 80] {
                    let frame = InspectionZoom(percent).requestedSize(
                        baseline: CGSize(width: body.width, height: body.height + InspectionZoom.headerHeight))
                    let space = CGSize(width: frame.width, height: frame.height.rounded() - InspectionZoom.headerHeight)
                    previous = OverlayMetrics.needsSummary(natural: body, available: space, idSize: 12.5,
                                                           wasSummary: previous)
                    guard previous == (percent < 80) else {
                        fputs("self-test failed: zoom step depended on history or window rounding\n", stderr)
                        exit(1)
                    }
                }
            }
        }
        var summaries = 0
        for percent in stride(from: 30, through: 300, by: 10) {
            let frame = InspectionZoom(percent).requestedSize(baseline: requestedCard)
            let space = CGSize(width: frame.width, height: frame.height - InspectionZoom.headerHeight)
            let scale = InspectionZoom.contentScale(natural: naturalBody, available: space)
            let idSize = 13 * shortTemporaryPreferences.textSize.scale
            let summary = OverlayMetrics.needsSummary(natural: naturalBody, available: space, idSize: idSize, wasSummary: false)
            if summary { summaries += 1 }
            guard summary == (scale * idSize < 10),
                  percent < 100 || scale * naturalBody.width >= space.width * 0.90 else {
                fputs("self-test failed: adjacent IDs exceed zoom bounds\n", stderr)
                exit(1)
            }
        }
        guard summaries > 0, summaries < 28 else {
            fputs("self-test failed: both short-card presentations must be reachable\n", stderr)
            exit(1)
        }
        let shortVisibleFrame = CGRect(x: 0, y: 0, width: 900, height: 500)
        let shortOverlay = OverlayMetrics.size(
            lines: shortStressLines,
            sticky: true,
            preferences: presentation,
            visibleFrame: shortVisibleFrame
        )
        let shortAlternativeCount = OverlayMetrics.visibleAlternativeCount(
            lineCount: shortStressLines.count,
            preferences: presentation,
            primary: OverlayMetrics.stableSlots(lines: shortStressLines, preferences: presentation, width: shortOverlay.width).height,
            totalHeight: shortOverlay.height,
            sticky: true
        )
        let shortPrimaryHeight = OverlayMetrics.primarySlots(
            line: shortStressLines[0],
            preferences: presentation,
            width: shortOverlay.width
        ).height
        let shortBodyBudget = OverlayMetrics.pinnedBodyHeight(totalHeight: shortOverlay.height)
        let shortUsedHeight = shortPrimaryHeight + OverlayMetrics.sectionSpacing +
            OverlayMetrics.alternativeBlockHeight(
                count: shortAlternativeCount,
                sticky: true,
                preferences: presentation
            )
        let shortNextHeight = shortPrimaryHeight + OverlayMetrics.sectionSpacing +
            OverlayMetrics.alternativeBlockHeight(
                count: shortAlternativeCount + 1,
                sticky: true,
                preferences: presentation
            )
        guard shortAlternativeCount > 0,
              shortAlternativeCount < presentation.alternativePreviews,
              shortPrimaryHeight <= shortBodyBudget,
              shortUsedHeight <= shortBodyBudget,
              shortNextHeight > shortBodyBudget else {
            fputs("self-test failed: short-display whole-row alternative budget\n", stderr); exit(1)
        }
        let negativeDisplay = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let negativeScreen = CGRect(x: -1920, y: -120, width: 1920, height: 1080)
        let syntheticCapture = CapturePlan(
            displayID: 2,
            rect: CGRect(x: -1820, y: 100, width: 200, height: 50),
            displayBounds: negativeDisplay,
            screenFrame: negativeScreen
        )
        guard syntheticCapture.appKitRect(forQuartz: syntheticCapture.rect) == CGRect(x: -1820, y: 810, width: 200, height: 50),
              syntheticCapture.quartzRect(forVisionNormalized: CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.4)) == CGRect(x: -1770, y: 120, width: 100, height: 20) else {
            fputs("self-test failed: CapturePlan coordinate conversion\n", stderr); exit(1)
        }
        let anchorBounds = CGRect(x: 120, y: 340, width: 72, height: 18)
        let fragment = RecognizedTextFragment(
            text: "Open GLINT-24 now",
            confidence: 0.98,
            normalizedBounds: CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1),
            screenBounds: CGRect(x: 100, y: 330, width: 220, height: 28),
            spans: [RecognizedTextSpan(
                literal: "GLINT-24",
                utf16Range: NSRange(location: 5, length: 8),
                normalizedBounds: CGRect(x: 0.2, y: 0.2, width: 0.15, height: 0.08),
                screenBounds: anchorBounds
            )]
        )
        let anchorInput = OCRContextInput(fragments: [
            OCRContextFragment(text: fragment.text, lineIndex: 0, order: 0, confidence: 0.98)
        ])
        guard let anchorToken = TokenParser.parse(anchorInput).first,
              ScanFeedbackAnchor(token: anchorToken, fragments: [fragment])?.bounds == anchorBounds else {
            fputs("self-test failed: token-anchored scan feedback\n", stderr)
            exit(1)
        }
        let denseInput = OCRContextInput(lines: [
            "Release 0.3.0 build 2026 08 29 GLINT-19 #184 PAI-843 999 1000"
        ])
        let denseReferences = ScreenReferenceClassifier.classify(denseInput)
        guard !denseReferences.contains(where: {
            if case .version = $0.token.kind { return $0.isVisibleCandidate || !$0.lookupSpecs.isEmpty }
            return false
        }), denseReferences.contains(where: { $0.token.raw == "GLINT-19" }) else {
            fputs("self-test failed: version text must not become a visible ticket\n", stderr); exit(1)
        }
        let legacyHistory = Data([0xff, 0x00, 0x03])
        defaults.set(legacyHistory, forKey: "applicationResolutionHistoryV1")
        defaults.set("GLINT", forKey: "lastPPMProject")
        defaults.set("OTHER", forKey: "lastPMAProject")
        defaults.set(["local-demo": "OLD"], forKey: "lastAdditionalProjects")
        pinned.persist(defaults: defaults, verifiedBy: .pma)
        guard defaults.data(forKey: "applicationResolutionHistoryV1") == legacyHistory,
              ResolutionContext.load(defaults: defaults) == ResolutionContext(lastSeenTracker: .pma,
                  ppmProject: "GLINT", pmaProject: "OTHER", additionalProjects: ["local-demo": "OLD"]) else {
            fputs("self-test failed: learned context round-trip\n", stderr); exit(1)
        }
        LearnedContextStore.clear(defaults: defaults)
        guard defaults.object(forKey: "applicationResolutionHistoryV1") == nil,
              defaults.object(forKey: "lastSeenTracker") == nil,
              defaults.object(forKey: "lastPPMProject") == nil,
              defaults.object(forKey: "lastPMAProject") == nil,
              defaults.object(forKey: "lastAdditionalProjects") == nil,
              defaults.object(forKey: "pinnedProject") == nil,
              defaults.object(forKey: "pinnedNumber") == nil else {
            fputs("self-test failed: learned context clear\n", stderr); exit(1)
        }
        let resolverFailures = checkScreenRouting()
        guard resolverFailures.isEmpty else {
            fputs("self-test failed: screen routing: \(resolverFailures.joined(separator: ", "))\n", stderr)
            exit(1)
        }
        let processFinished = DispatchSemaphore(value: 0)
        let processResult = SelfTestAsyncResult()
        Task.detached {
            defer { processFinished.signal() }
            guard TicketResolver.checkPipeCompletion() else { return }
            let printf = URL(fileURLWithPath: "/usr/bin/printf")
            for _ in 0..<8 {
                guard await TicketResolver.runProcessForTesting(printf, ["quick"]) == Data("quick".utf8) else { return }
            }
            // Larger than a pipe buffer: keep draining while waiting for exit.
            let large = await TicketResolver.runProcessForTesting(printf, ["%131072s", ""])
            guard large == Data(repeating: 32, count: 131_072),
                  await TicketResolver.runProcessForTesting(URL(fileURLWithPath: "/usr/bin/false"), []) == nil,
                  await TicketResolver.runProcessForTesting(URL(fileURLWithPath: "/dev/null"), []) == nil else { return }
            let limit = TicketResolver.recordByteLimit
            // A valid JSON prefix padded to exactly the limit must not mask
            // even one additional byte, including one in the final drain.
            guard await TicketResolver.runProcessForTesting(printf, ["[]%\(limit - 2)s", ""])?.count == limit,
                  await TicketResolver.runProcessForTesting(printf, ["[]%\(limit - 1)s", ""]) == nil,
                  await TicketResolver.runProcessForTesting(printf, ["[]%\(2 * limit)s", ""]) == nil,
                  await TicketResolver.runProcessForTesting(printf, ["ok"]) == Data("ok".utf8) else { return }
            print("Exact command output accepted, oversized replies rejected and next read succeeded")
            let start = ContinuousClock.now
            let timedOut = await TicketResolver.runProcessForTesting(URL(fileURLWithPath: "/bin/sleep"), ["5"], timeout: 0.1)
            processResult.set(timedOut == nil && start.duration(to: .now) < .seconds(2))
        }
        guard processFinished.wait(timeout: .now() + 5) == .success, processResult.get() else {
            fputs("self-test failed: subprocess completion, output integrity or timeout\n", stderr); exit(1)
        }
        let cancellationFinished = DispatchSemaphore(value: 0)
        let cancellationResult = SelfTestAsyncResult()
        Task.detached {
            let startedAt = Date()
            let processTask = Task {
                await TicketResolver.runProcessForTesting(
                    URL(fileURLWithPath: "/bin/sleep"), ["5"]
                )
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
            processTask.cancel()
            let output = await processTask.value
            defer { cancellationFinished.signal() }
            guard output == nil, Date().timeIntervalSince(startedAt) < 2 else { return }
            // Cancel exactly at launch, before waiting for termination. A
            // cancelled task must still reap its child before the next read.
            let sleeper = Process()
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sleeper.arguments = ["5"]
            let immediate = Task {
                try await ProcessExecutionPolicy.run(sleeper, timeout: 1) {
                    try sleeper.run()
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            guard let result = try? await immediate.value, !result.succeeded, !result.timedOut,
                  result.signalled, !sleeper.isRunning,
                  await TicketResolver.runProcessForTesting(URL(fileURLWithPath: "/usr/bin/printf"), ["ok"]) == Data("ok".utf8)
            else { return }
            print("Cancellation at launch reaped the child before a fresh read")
            cancellationResult.set(true)
        }
        guard cancellationFinished.wait(timeout: .now() + 3) == .success,
              cancellationResult.get() else {
            fputs("self-test failed: subprocess cancellation propagation\n", stderr); exit(1)
        }
        print("Nuncid self-tests passed")
    }
}
