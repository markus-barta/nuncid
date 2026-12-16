import CoreGraphics
import Foundation

/// Synthetic fixtures only. No screenshot, private transcript or tracker call.
enum ScreenReferenceChecks {
    private static func checkAnchorPositions() -> [String] {
        let start = CGRect(x: -920, y: -224, width: 110, height: 22)
        let end = start.offsetBy(dx: 160, dy: 0)
        let line = start.union(end)
        func fragment(_ text: String, _ spans: [RecognizedTextSpan]) -> RecognizedTextFragment {
            .init(text: text, confidence: 1, normalizedBounds: .zero, screenBounds: line, spans: spans)
        }
        for (earlier, other) in [("NUNCID-142", "NUNCID-142"), ("PR #42", "#42"), ("PR #142", "#142"),
                                 ("0.42.8", "0.42.8"), ("42 tests", "42"),
                                 ("https://github.com/example/demo/pull/42", "42")] {
            let text = "🔎 Überblick \(earlier) then PR #42"
            let last = (text as NSString).range(of: "#42", options: .backwards)
            let refs = ScreenReferenceClassifier.classify(.init(lines: [text])).filter(\.isVisibleCandidate)
            guard let token = refs.last?.token, token.raw == "42", token.characterOffset == last.location + 1
            else { return ["missing attached PR label for repeated number"] }
            let first = RecognizedTextSpan(literal: other, utf16Range: (text as NSString).range(of: other),
                                           normalizedBounds: .zero, screenBounds: start)
            let second = RecognizedTextSpan(literal: "#42", utf16Range: last,
                                            normalizedBounds: .zero, screenBounds: end)
            func anchor(_ spans: [RecognizedTextSpan]) -> CGRect? {
                ScanFeedbackAnchor(token: token, fragments: [fragment(text, spans)])?.bounds
            }
            guard anchor([first, second]) == end, anchor([second, first]) == end,
                  anchor([second]) == end, anchor([first]) == nil, anchor([]) == nil,
                  anchor([second, second]) == nil else { return ["PR label borrowed another position"] }
            if earlier == "NUNCID-142" {
                guard let issue = refs.first?.token, issue.raw == earlier,
                      ScanFeedbackAnchor(token: issue, fragments: [fragment(text, [first, second])])?.bounds == start
                else { return ["an exact key lost its position next to a shorter number"] }
            }
        }
        let unique = fragment("PR #42", [])
        guard unique.screenBounds(forUTF16Range: NSRange(location: 4, length: 2), literal: "42") == line,
              unique.screenBounds(forUTF16Range: NSRange(location: 4, length: 2), literal: "43") == nil,
              unique.screenBounds(forUTF16Range: NSRange(location: 5, length: 1), literal: "2") == nil,
              unique.screenBounds(forUTF16Range: NSRange(location: NSNotFound, length: 2), literal: "42") == nil
        else { return ["ambiguous or invalid line fallback"] }
        print("Repeated identifiers retained their own boxes and rejected ambiguous line highlights")
        return []
    }

    private static func checkCapturedWindows() -> [String] {
        let frame = CGRect(x: -600, y: 0, width: 600, height: 300)
        let plan = CapturePlan(displayID: 1, rect: frame, displayBounds: frame, screenFrame: frame)
        func row(_ id: Int, _ rect: CGRect, own: Bool = true) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowBounds as String: rect.dictionaryRepresentation,
             kCGWindowOwnerPID as String: own ? ProcessInfo.processInfo.processIdentifier : pid_t(-1)]
        }
        let example = CGRect(x: -550, y: 70, width: 100, height: 40)
        let neighbor = example.offsetBy(dx: 180, dy: 0)
        let marker = row(1, frame)
        let background = row(2, frame, own: false)
        let surfaces = [
            ("Settings preview", example.insetBy(dx: -45, dy: -60)),
            ("pinned card", example.insetBy(dx: -25, dy: -20)),
            ("inspection panel", example.offsetBy(dx: -35, dy: 0)),
            ("choice sheet", example.offsetBy(dx: 30, dy: 10))
        ]
        let lines = [example, neighbor].enumerated().map { index, rect in
            RecognizedTextFragment(text: "NUNCID-\(70 + index)", confidence: 1,
                normalizedBounds: CGRect(x: 0.1 + Double(index) * 0.3, y: 0.62, width: 0.1, height: 0.1),
                screenBounds: plan.appKitRect(forQuartz: rect), spans: [])
        }
        for (i, pair) in surfaces.enumerated() {
            let (name, bounds) = pair
            let surface = row(10 + i, bounds)
            let snapshot = ScreenContextGeometry.windows(for: plan, from: [marker, surface, background]) { $0 == 1 }
            let initial = plan.appKitRect(forQuartz: bounds)
            // Closed, stationary, then moved over the other key.
            for current in [[], [initial], [initial.offsetBy(dx: 180, dy: 0)]] {
                let (kept, input) = ScreenContextGeometry.visibleText(lines, in: frame, windows: snapshot) { current }
                let covered = current.contains { $0.intersects(lines[1].screenBounds) }
                let expected = covered ? [] : [lines[1]]
                guard kept == expected, input.fragments.map(\.text) == expected.map(\.text),
                      input.fragments.allSatisfy({ $0.contextGroup == 2 }),
                      ScreenReferenceClassifier.classify(input).compactMap(\.spec) ==
                        (expected.isEmpty ? [] : [.issue(tracker: .ppm, key: "NUNCID-71")])
                else { return ["\(name) leaked into recognition or hid an uncovered key"] }
            }
            let behind = ScreenContextGeometry.windows(for: plan, from: [background, surface]) { _ in false }
            guard ScreenContextGeometry.owner(of: lines[0].screenBounds, windows: behind) == 2 else {
                return ["a covered \(name) hid a foreground key"]
            }
        }
        return []
    }

    private static func checkExcerpts(_ preview: (String) -> TicketLine?) -> [String] {
        let prefix = String(repeating: "a", count: 278)
        let emoji = "🧑🏽‍💻"
        let accent = "e\u{301}"
        let exact = prefix + emoji + accent
        // Both readers must preserve the same graphemes and whitespace at
        // the cut, including an isolated mark joining a folded separator.
        for (body, expected) in [
            ("", ""), ("  \t\n", ""), ("  a\r\n\tb\u{a0}c ", "a b c"),
            (exact + "\t  ", exact), (exact + "!", prefix + emoji + "…"),
            (prefix + "  \r\nabc", prefix + "…"),
            (prefix + "\t\u{301}z", prefix + " \u{301}z"),
            (String(repeating: "b", count: 65536), String(repeating: "b", count: 279) + "…")
        ] {
            let fields = ["issue_key": "TEST-42", "status": "open", "title": "Synthetic", "description": body]
            guard let bytes = try? JSONSerialization.data(withJSONObject: fields) else {
                return ["synthetic issue encoding"]
            }
            let issue = TicketResolver.issueLine(data: bytes, tracker: .ppm, key: "TEST-42")
            let pr = preview(body)
            guard issue?.detail.utf8.elementsEqual(expected.utf8) == true,
                  pr?.detail.utf8.elementsEqual(expected.utf8) == true else {
                return ["issue and pull request excerpt boundaries"]
            }
        }
        return []
    }

    private static func checkIncompleteWindows() -> [String] {
        var failures: [String] = []
        func row(_ text: String, _ index: Int, group: Int = 1) -> OCRContextFragment {
            OCRContextFragment(text: text, lineIndex: index * 2, order: index, contextGroup: group)
        }
        let url = row("https://github.com/example/project/pull/42", 1)
        let second = "https://github.com/example/other/pull/42"
        let target = CandidateSpec.pullRequest(number: 42, repo: "example/project")
        let start = [row("gh pr view 42", 0), url]
        func check(_ input: [OCRContextFragment], inherits: Bool, _ name: String) {
            let hits = ScreenReferenceClassifier.classify(.init(fragments: input)).filter(\.isVisibleCandidate)
            guard hits.count >= 2, hits.count <= 512,
                  hits[0].token.fragmentIndex == 0, hits[0].decision == (inherits ? .confirmGitHub(target) : .unresolved),
                  hits[1].hasExplicitURL, hits[1].lookupSpecs == [target] else { failures.append(name); return }
        }
        let full = start + (2..<256).map { row("notes", $0, group: 2) }
        check(full, inherits: true, "lost complete 256th row")
        check(full + [row(second, 256)], inherits: false, "inherited past the fragment limit")
        check(full + [row(second, 256, group: 2)], inherits: true, "another window truncated this one")
        let dense = start + (2..<172).map { row("NUNCID-1 NUNCID-2 NUNCID-3", $0, group: 2) }
        check(dense, inherits: true, "lost complete 512th reference")
        check(dense + [row(second, 172)], inherits: false, "inherited past the reference limit")
        check(dense + [row(second, 172, group: 2)], inherits: true, "another window exhausted this one")

        let long = row(String(repeating: " ", count: 2048) + second, 4)
        check(start + [long], inherits: false, "inherited despite an overlong row")
        let run = "https://github.com/example/project/actions/runs/42"
        let runTarget = CandidateSpec.workflowRun(id: 42, repo: "example/project")
        let commands = [row("gh run view 42", 0), row(run, 1),
                        row("gh run view 42 --repo example/project", 2), long]
        let hits = ScreenReferenceClassifier.classify(.init(fragments: commands)).filter(\.isVisibleCandidate)
        if hits.map(\.decision) != [.unresolved, .lookup(runTarget), .confirmGitHub(runTarget)] {
            failures.append("a partial window changed a direct URL or confirmed a run host")
        }
        return failures
    }

    // A tile starting inside a link must never turn its last digits
    // into a lookup for an adjacent project. Test every leading cut.
    private static func checkLinkCrops() -> [String] {
        let project = OCRContextFragment(text: "PAI-1056", lineIndex: 1, order: 1, contextGroup: 1)
        for path in ["pull", "actions/runs"] {
            let expected: CandidateSpec = path == "pull" ? .pullRequest(number: 722, repo: "example/first")
                : .workflowRun(id: 722, repo: "example/first")
            for suffix in ["", "/files", "?diff=split"] {
                for prefix in ["", "Text: ", "Open "] {
                    let line = prefix + "https://github.com/example/first/" + path + "/722" + suffix
                    for cut in 0...(line.count - 3 - suffix.count) {
                        for clipped in [true, false] {
                            let row = OCRContextFragment(text: String(line.dropFirst(cut)), lineIndex: 0,
                                                         order: 0, contextGroup: 1, startClipped: clipped)
                            let hits = ScreenReferenceClassifier.classify(.init(fragments: [row, project]))
                                .filter { $0.token.fragmentIndex == 0 && !$0.lookupSpecs.isEmpty }
                            if cut == 0, !clipped, hits.count != 1 { return ["lost an intact GitHub URL"] }
                            if hits.contains(where: { !$0.hasExplicitURL || $0.lookupSpecs != [expected] }) {
                                return ["a cropped GitHub link inherited a project"]
                            }
                        }
                    }
                }
            }
        }
        return []
    }

    private static func checkOverlappingRepositories() -> [String] {
        let labels = ["Deployment PR #722", "gh pr view 722", "gh pr merge 722", "gh pr checks 722",
                      "gh pr diff 722", "gh run view 722"]
        func row(_ value: String, _ line: Int, _ group: Int = 1) -> OCRContextFragment {
            OCRContextFragment(text: value, lineIndex: line, order: line, contextGroup: group)
        }
        for label in labels {
            let run = label.hasPrefix("gh run")
            let path = run ? "actions/runs" : "pull"
            let url = "https://github.com/example/app/\(path)/722"
            let first = row(url, 6)
            let other = row("https://github.com/inspr-at/paimos/\(path)/722", 8)
            func mention(_ more: [OCRContextFragment]) -> GitHubMention? {
                let rows = [row(label, 0), row("PAI-1056", 1)] + more
                let refs = ScreenReferenceClassifier.classify(.init(fragments: rows))
                return refs.first(where: { $0.isVisibleCandidate && $0.token.fragmentIndex == 0 }).flatMap(GitHubMention.init)
            }
            guard let hint = mention([]), let wider = mention([first]) else { return ["missing repository fixture"] }
            for (one, two, change) in [(hint, wider, GitHubMention.Change.preferRepository), (wider, hint, .keep)] {
                var current = two
                guard current.merge(previous: one) == change else { return ["repository conflict accepted"] }
                var again = hint
                guard again.merge(previous: change == .keep ? one : current) == .keep else { return ["a hint bypassed repository review"] }
            }
            if label.hasPrefix("gh ") {
                func command(_ suffix: String) -> GitHubMention? {
                    let refs = ScreenReferenceClassifier.classify(.init(fragments: [row(label + suffix, 0)]))
                    return refs.first(where: { $0.token.fragmentIndex == 0 }).flatMap(GitHubMention.init)
                }
                for host in ["github.com/", ""] {
                    guard let flag = command(" --repo " + host + "example/app"), let partial = command(" --repo") else {
                        return ["missing repo flag fixture"]
                    }
                    var complete = flag, cropped = partial
                    guard complete.merge(previous: partial) == .ordinary,
                          cropped.merge(previous: flag) == .keep else { return ["cropped flag displaced a complete one"] }
                    for (one, two, change) in [(flag, hint, GitHubMention.Change.keep), (hint, flag, .preferRepository)] {
                        var current = two
                        guard current.merge(previous: one) == change else { return ["flag conflict ignored"] }
                        let hash = ScreenReferenceClassifier.classify(.init(fragments: [row("#722", 0)]))
                        guard var bare = hash.first.flatMap(GitHubMention.init), bare.merge(previous: change == .keep ? one : current) == .keep else {
                            return ["a bare number erased a pending repository choice"]
                        }
                    }
                }
            }
            for rows in [[other], [row(url, 6, 2)], [row(url + "0", 6)]] {
                let expected: GitHubMention.Change = rows[0].lineIndex == 8 ? .preferRepository : .ordinary
                guard var current = mention(rows), current.merge(previous: hint) == expected else {
                    return ["a compatible or unrelated link caused a repository conflict"]
                }
            }
            let bareFlag = row("gh \(run ? "run" : "pr") view 722 --repo inspr-at/paimos", 7)
            let refs = ScreenReferenceClassifier.classify(.init(fragments: [row(label, 0), bareFlag]))
            guard var unconfirmed = refs.first(where: { $0.token.fragmentIndex == 0 }).flatMap(GitHubMention.init),
                  unconfirmed.merge(previous: hint) == .preferRepository else { return ["project bypassed a missing host"] }
            var again = hint
            guard again.merge(previous: unconfirmed) == .keep else { return ["host choice lost on another read"] }
            for rows in [[first, other], [first, row(String(repeating: " ", count: 2049) + url, 8)]] {
                guard var current = mention(rows), current.merge(previous: hint) == .withhold else {
                    return ["ambiguous or partial evidence left a project hint active"]
                }
                var earlier = hint
                guard earlier.merge(previous: current) == .keep else { return ["a partial window recovered a guess"] }
            }
        }
        return []
    }

    static func run() -> [String] {
        var failures = checkIncompleteWindows() + checkOverlappingRepositories() + checkLinkCrops()
        func check(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }
        func classify(_ text: String) -> [ClassifiedScreenReference] {
            ScreenReferenceClassifier.classify(OCRContextInput(lines: [text]))
        }
        func specs(_ text: String) -> [CandidateSpec] { classify(text).compactMap(\.spec) }
        let ignored = [
            "75% 100 % 85% 0% 51% 26% 35%",
            "07.09.2026, 10:10 CEST — ETA 11:00",
            "2026-09-01 06:50:22 and 18:08:06",
            "+5 lines (ctrl + t to view transcript)", "+2 lines", "+354 lines",
            "Prepared 8 knowledge entries", "1 background agent; 1 shell; 1 background terminal",
            "QA round 2; QA-Runde 2; main +16", "tail -2 /tmp/example-delivery-20260907/output.log",
            "gpt-6-astra", "Batch-2-PRs", "GPT-6", "claude-4-model",
            "/tmp/example-foundation-20260907-a1b2c3d", "Sources/Nuncid NUNCID-42.txt",
            #"{"id":8,"name":"INSPR","reference_count":0,"user_id":2}"#,
            #"{"id":30,"key":"START","issue_id":5186,"id":583}"#,
            "PR checks took 42 seconds", "PR #42% complete", "NUNCID 42 tokens",
            "510k/1.0M 592.30 6.67/h 2h02m 7d", "5.0M 415k 182M 99.4% $274.697",
            "abcdef1234567890", "34000001234", "Release-PR 1.8.0",
            "gh run view --job 9876 --repo example/project", "gh pr list --limit 20 --repo example/project"
        ]
        for text in ignored {
            check(classify(text).allSatisfy { !$0.isVisibleCandidate }, "ignore: \(text)")
        }
        check(specs("NUNCID-70") == [.issue(tracker: .ppm, key: "NUNCID-70")], "explicit Paimos key")
        check(specs("START-42") == [.issue(tracker: .pma, key: "START-42")], "explicit PMA route")
        check(specs("https://pm.barta.cm/issues/CUSTOM-42") == [.issue(tracker: .ppm, key: "CUSTOM-42")], "explicit Paimos URL scope")
        for (tracker, endpoints) in [(Tracker.ppm, ["https://aeon.barta.cm", "https://pm.barta.cm"]), (.pma, ["https://pm.augmentoring.com", "https://paimos.agm.ng"])] {
            for endpoint in endpoints {
                for path in ["/p/CUSTOM/CUSTOM-42", "/issues/CUSTOM-42", "/p/CUSTOM/CUSTOM-42/", "/issues/CUSTOM-42/"] {
                    let references = classify(endpoint + path).filter(\.isVisibleCandidate)
                    check(references.count == 1 && references.first?.lookupSpecs == [.issue(tracker: tracker, key: "CUSTOM-42")]
                        && references.first?.hasExplicitURL == true, "every primary and alias recognizes both routes: \(endpoint + path)")
                }
            }
        }
        for link in [
            "https://unconfigured.example/p/NUNCID/NUNCID-111",
            "https://unconfigured.example/issues/NUNCID-111",
            "https://aeon.barta.cm.evil.example/p/NUNCID/NUNCID-111",
            "https://aeon.barta.cm:8443/p/NUNCID/NUNCID-111",
            "https://aeon.barta.cm/other/p/NUNCID/NUNCID-111",
            "https://aeon.barta.cm/p/OTHER/NUNCID-111",
            "https://aeon.barta.cm/p/NUNCID/NUNCID-111/extra",
            "https://aeon.barta.cm/p/NUNCID/NUNCID-111//",
            "https://aeon.barta.cm/p/NUNCID/NUNCID-111/%2Fextra",
            "https://aeon.barta.cm/p/NUNCID/NUNCID-111%2Fextra",
            "https://pm.barta.cm/issues/NUNCID-111/extra",
            "https://evil.example/?next=https://aeon.barta.cm/p/NUNCID/NUNCID-111",
            "https://evil.example/#https://pm.augmentoring.com/p/START/START-42",
            "http://aeon.barta.cm/p/NUNCID/NUNCID-111",
            "https://user:pass@aeon.barta.cm/p/NUNCID/NUNCID-111"
        ] {
            check(classify(link).flatMap(\.lookupSpecs).isEmpty, "unsupported or nested endpoint URL does not dispatch: \(link)")
            if case .rejected = ScreenReferenceClassifier.paste(link) { continue }
            failures.append("a pasted unsupported link must never turn into a key")
        }
        let paste = ScreenReferenceClassifier.paste
        check(paste("  sample-007\n") == .issue(project: "SAMPLE", number: 7, tracker: nil), "plain pasted key")
        let lookalikes = ["ſTART-42", "KEY-42", "pın-42", "ßA-42", "ﬂy-42", "START-４２", "START-٤٢",
                          "START‐42", "START‑42", "START‒42", "START–42", "START—42", "START―42", "START−42", "START－42"]
        for value in lookalikes + ["https://pm.barta.cm/p/ſTART/START-42", "https://pm.barta.cm/p/START/ſTART-42",
                                  "https://pm.barta.cm/issues/ſTART-42", "https://pm.barta.cm/issues/%C5%BFTART-42",
                                  "https://github.com/Key/repo/pull/42", "gh run view 42 -R Key/repo"] {
            check(classify(value).flatMap(\.lookupSpecs).isEmpty, "look-alike dispatched from a screen")
            if case .rejected = paste(value) { continue }
            failures.append("look-alike accepted on paste")
        }
        check(specs("sTaRt-42") == [.issue(tracker: .pma, key: "START-42")], "ASCII case is still accepted")
        for value in ["#42", "42"] {
            check(paste(value) == .issue(project: nil, number: 42, tracker: nil), "deliberate pinned number")
        }
        check(paste("https://pm.barta.cm/p/custom/custom-42/?view=brief#details")
            == .issue(project: "CUSTOM", number: 42, tracker: .ppm), "pasted alias with query")
        let origin = "https://github.com/example/demo"
        let pullLink = origin + "/pull/12"
        let runLink = origin + "/actions/runs/43"
        for link in [pullLink, runLink, "https://pm.barta.cm/issues/CUSTOM-44",
                     "https://aeon.barta.cm/p/CUSTOM/CUSTOM-45"] {
            let expected = specs(link)
            for punctuation in [".", ",", ";", ":", "!", "?", ")", "]", ").", "].", "/."] {
                check(expected.count == 1 && specs("See " + link + punctuation + " Next") == expected,
                      "terminal punctuation hid a complete URL")
            }
            for (open, close) in [("`", "`."), ("“", "”"), ("", "’s"), ("**", "**"),
                                  ("|", "|"), ("{", "}"), ("«", "»"), ("[link](", ")"),
                                  ("„", "“"), ("‚", "‘"), ("»", "«"), ("‹", "›"), ("href=\"", "\"")] {
                check(specs("Read " + open + link + close) == expected, "markup hid a complete URL")
            }
            check(specs(link + "?view=brief#details") == expected, "a query or fragment changed a URL")
            let clipped = OCRContextFragment(text: link + ".", lineIndex: 0, order: 0, endClipped: true)
            check(ScreenReferenceClassifier.classify(.init(fragments: [clipped])).flatMap(\.lookupSpecs).isEmpty,
                  "clipped text supplied a sentence boundary")
            for suffix in [".5", "%33", "%2Fmore", ".txt", "@extra", "+1", "-9", "$x", ";suffix", "/../wrong", "=3",
                           "…", "..", "...", "/..", "/..)", "/...", "/..?x", "/%2E.", "/job/..", "/[", "/..#t"] {
                check(specs(link + suffix).isEmpty, "a partial URL supplied an identifier")
                if case .rejected = paste(link + suffix) { continue }
                failures.append("a partial pasted URL supplied an identifier")
            }
            if case .rejected = paste(link + ".") { continue }
            failures.append("paste silently stripped prose punctuation")
        }
        check(specs("(" + pullLink + ")") == [.pullRequest(number: 12, repo: "example/demo")] &&
              specs(runLink + "/job/123.") == [.workflowRun(id: 43, repo: "example/demo")],
              "wrapped PR or job link lost its full identity")
        for damage in ["%35","%2fother","@suffix","+more","$x","ß","=more",";suffix","!x/pull/12",
                       "/pull/12%33", "/actions/runs/12+1", "…", "..", "..."] {
            check(specs("PR #12 " + origin + damage).isEmpty, "partial repository or broken link supplied nearby scope")
        }
        for unsafe in ["https://github.com.example/example/demo/pull/12.", "https://user@github.com/example/demo/pull/12.",
                       "https://other.invalid/?next=" + pullLink, "https://user@pm.barta.cm/issues/CUSTOM-44."] {
            check(specs(unsafe).isEmpty, "a nested URL or untrusted origin was followed")
        }
        for mark in ["…", "..", "..."] {
            for damaged in ["NUNCID-7" + mark, "PR #12 " + "https://github.com/example/de" + mark,
                            "NUNCID PR #12" + mark, "gh pr view 12 --repo example/de" + mark] {
                check(specs(damaged).isEmpty, "truncation supplied a tracker, repository or number")
            }
        }
        for damaged in ["de..", "de...", "...", "de...mo", "de…mo"] {
            let partial = "https://github.com/example/" + damaged
            check(specs(partial + "/pull/12").isEmpty && specs(partial + "/actions/runs/43").isEmpty &&
                  specs("PR #12 " + partial + "/tree/main").isEmpty, "a shortened path supplied a repository")
        }
        let json = "{\"state\":\"open\",\"url\":\"" + pullLink + "\"}"
        let compact = ScreenReferenceClassifier.classify(.init(lines: [json, "gh pr checks 12"]))
        check(compact.compactMap(\.spec) == Array(repeating: .pullRequest(number: 12, repo: "example/demo"), count: 2),
              "a compact JSON URL did not supply its repository")
        check(specs("other.invalid/?next=href=\"" + pullLink + "\"").isEmpty,
              "an embedded attribute supplied a destination")
        let adjacent = ScreenReferenceClassifier.classify(.init(lines: ["Opened `" + pullLink + "`.", "gh pr checks 12"]))
        check(adjacent.compactMap(\.spec) == Array(repeating: .pullRequest(number: 12, repo: "example/demo"), count: 2),
              "quoted link no longer supplies its repository to the next line")
        check(specs("PR #12 at " + origin + ".") == specs(pullLink), "repository inherited sentence punctuation")
        let longURL = "https://other.invalid/" + String(repeating: "a", count: 60)
        for text in [longURL + "?next=" + origin + " PR #12", longURL + "?k=NUNCID ticket 42",
                     "other.invalid/?next=" + pullLink, "other.invalid/?next=(" + pullLink + ")",
                     "other.invalid/?next=[x](" + pullLink + ")", "other.invalid/?next=](" + pullLink + ")"] {
            check(specs(text).isEmpty, "truncating label context exposed part of a URL")
        }
        for text in ["ther.invalid/?next=" + pullLink, "(" + pullLink + ")",
                     "ther.invalid/?next=" + origin + " PR #12", "ther.invalid/?k=NUNCID ticket 42"] {
            let partial = OCRContextFragment(text: text, lineIndex: 0, order: 0, startClipped: true)
            check(ScreenReferenceClassifier.classify(.init(fragments: [partial])).flatMap(\.lookupSpecs).isEmpty,
                  "first visible run of a clipped token supplied routing context")
        }
        let pastedPull = ScreenReferenceClassifier.Paste.github(.pullRequest(number: 7, repo: "example/project"))
        let run = ScreenReferenceClassifier.Paste.github(.workflowRun(id: 8, repo: "example/project"))
        check(paste("gh pr view 7 -Rgithub.com/example/project") == pastedPull && paste("https://github.com/example/project/pull/7/files") == pastedPull,
              "pasted PR command and link")
        let review = "https://github.com/example/project/pull/7/"
        let hash = String(repeating: "abcDEF0123", count: 4)
        for tab in ["changes", "commits"] {
            let path = review + tab
            for suffix in ["", "/", "?w=1", "/\(hash)", "/\(hash)/#diff-123", "/\(hash)?w=1#r248"] {
                check(paste(path + suffix) == pastedPull, "review link did not identify only its pull request")
            }
            for invalid in [hash + "0", String(hash.dropLast()), hash + ".." + hash, "x" + hash.dropFirst(),
                            "%61" + hash.dropFirst(), "/" + hash, hash + "/more", hash + ".", hash + "/..",
                            hash + "?next=" + review, hash + " PR 8"] {
                if case .rejected = paste(path + "/" + invalid) { continue }
                failures.append("a malformed or ambiguous review link supplied a pull request")
            }
        }
        check(paste("gh run view 8 --repo github.com/example/project --attempt 2") == run
            && paste("https://github.com/example/project/actions/runs/8/job/123") == run, "pasted run command and link")
        for bad in ["0", "#0", "SAMPLE-0", "SAMPLE-1 SAMPLE-2", "#2 3", "7.0.2", "issue_id: 7",
                    "https://pm.barta.cm/issues/CUSTOM-42!", "pm.barta.cm/issues/CUSTOM-42",
                    "https://pm.barta.cm/issues/CUSTOM-42?next=https://pm.barta.cm/issues/CUSTOM-43",
                    "https://pm.barta.cm/issues/CUSTOM-42 https://github.com/example/project/pull/7",
                    "https://pm.barta.cm//issues/CUSTOM-42", "https://pm.barta.cm:/issues/CUSTOM-42",
                    "https://pm.barta.cm/%2F/issues/CUSTOM-42", "gh pr view 7 -Rexample/project --json",
                    "gh pr view 7", "gh pr view 7 -Rexample/project CUSTOM-42", "gh pr view 7 -Rexample/a; gh run view 8 -Rexample/b",
                    "https://github.com/example/project/pull/7/extra", "CUSTOM-42" + String(repeating: " ", count: 2_049)] {
            if case .rejected = paste(bad) { continue }
            failures.append("invalid or mixed paste must not look up a fragment")
        }
        let clippedAEON = OCRContextFragment(text: "https://aeon.barta.cm/p/NUNCID/NUNCID-111", lineIndex: 0, order: 0, endClipped: true)
        check(ScreenReferenceClassifier.classify(.init(fragments: [clippedAEON])).flatMap(\.lookupSpecs).isEmpty, "clipped AEON link does not dispatch")
        let ambiguous = "https://github.com/example/project/pul1/42"
        check(specs(ambiguous).isEmpty, "a malformed path alone cannot trigger a lookup")
        check(PullURLCheck.onlyCandidate(in: ["PR #42", ambiguous]) == 1, "find the suspect line")
        check(PullURLCheck.onlyCandidate(in: [ambiguous, "https://github.com/other/project/pul1/42"]) == nil,
              "do not make one of two possible repositories look unique")
        let tallBounds = CGRect(x: 0.1, y: 0.90, width: 0.4, height: 0.02)
        func confirmation(_ text: String, height: CGFloat = 1_000, scale: CGFloat = 2,
                          bounds: CGRect? = nil) -> PullURLCheck? {
            PullURLCheck(text: text, bounds: bounds ?? tallBounds,
                         capture: CGSize(width: 1_000, height: height),
                         pixels: CGSize(width: 1_000 * scale, height: height * scale))
        }
        let exact = "https://github.com/example/project/pull/42"
        for text in [exact, "https://example.org/?next=" + ambiguous, ambiguous + ".txt",
                     "https://github.com.evil.example/example/project/pul1/42", ambiguous + " another"] {
            check(confirmation(text) == nil, "only a standalone GitHub path is eligible for a second read")
        }
        check(confirmation(ambiguous, height: 300) == nil, "ordinary tiles are never reread")
        check(confirmation(ambiguous, bounds: CGRect(x: 0, y: 0.9, width: 0.4, height: 0.02)) == nil,
              "edge-clipped URL cannot be confirmed")
        for scale: CGFloat in [1, 2] {
            let probe = confirmation(ambiguous, scale: scale)
            check(probe?.crop == CGRect(x: 0, y: 0, width: 620 * scale, height: 300 * scale),
                  "top-left crop stays inside the same image")
            let same = CGRect(x: 100.0 / 620, y: 200.0 / 300, width: 400.0 / 620, height: 20.0 / 300)
            check(probe?.confirms(exact, bounds: same) == true, "second reading confirms full URL at source position")
            check(probe?.confirms(exact, bounds: same.offsetBy(dx: 0, dy: -0.10)) == false, "reject a nearby line")
            for text in [ambiguous, exact + "0", "https://github.com/other/project/pull/42",
                         "https://github.com/example/project/actions/runs/42"] {
                check(probe?.confirms(text, bounds: same) == false, "host, path, owner, repo and ID must agree")
            }
            let owner = confirmation("https://github.com/pul1/project/pul1/42", scale: scale)
            check(owner?.confirms("https://github.com/pul1/project/pull/42", bounds: same) == true
                  && owner?.confirms("https://github.com/pull/project/pull/42", bounds: same) == false,
                  "an owner named pul1 must remain unchanged")
        }
        check(specs("https://github.com/example/project/pull/42") == [.pullRequest(number: 42, repo: "example/project")], "PR URL")
        check(specs("https://github.com/example/project/actions/runs/34000001234") == [.workflowRun(id: 34000001234, repo: "example/project")], "run URL")
        check(specs("gh run view 34000001234 --repo example/project --json jobs --jq '.jobs[0]' --attempt 2") == [.workflowRun(id: 34000001234, repo: "example/project")], "run argv and non-ID flag values")
        check(specs("gh --repo Example/Project run view 34000001234 --log") == [.workflowRun(id: 34000001234, repo: "example/project")], "global repo option; never copy log flag")
        check(specs("gh run view 42 —-repo example/project —json status") == [.workflowRun(id: 42, repo: "example/project")], "OCR dash normalization for CLI flags only")
        check(specs("gh run view: 42 --repo example/project") == [.workflowRun(id: 42, repo: "example/project")], "OCR verb punctuation")
        check(specs("gh run view 42 –repo example/project") == [.workflowRun(id: 42, repo: "example/project")], "OCR en dash flag")
        check(specs("gh pr view 42 -Rexample/project") == [.pullRequest(number: 42, repo: "example/project")], "attached repo option")
        check(specs("gh run view 42 --repo='example/project'") == [.workflowRun(id: 42, repo: "example/project")], "quoted repo")
        check(specs("Release-PR #191 (1.8.0) markus-barta/nuncid") == [.pullRequest(number: 191, repo: "markus-barta/nuncid")], "release PR versus release version")
        check(specs("PR42 markus-barta/nuncid") == [.pullRequest(number: 42, repo: "markus-barta/nuncid")], "attached PR and configured repo")
        check(specs("PR: 42 markus-barta/nuncid") == [.pullRequest(number: 42, repo: "markus-barta/nuncid")], "PR colon not a JSON field")
        check(specs("pull request #42 NUNCID") == [.pullRequest(number: 42, repo: "markus-barta/nuncid")], "PR label and explicit project scope")
        check(specs("NUNCID issue 42") == [.issue(tracker: .ppm, key: "NUNCID-42")], "issue label")
        check(specs("NUNCID 42") == [.issue(tracker: .ppm, key: "NUNCID-42")], "attached project/number")
        check(specs("🙂 PR42 markus-barta/nuncid") == [.pullRequest(number: 42, repo: "markus-barta/nuncid")], "UTF16 offsets")
        for text in ["#42", "PR42", "gh run view 34000001234", "gh run view 42 --repo ../secret", "gh run view 42 --repo example/a --repo example/b"] {
            let result = classify(text).filter(\.isVisibleCandidate)
            check(result.count == 1 && result[0].decision == .unresolved && result[0].spec == nil, "hold: \(text)")
        }
        check(specs("gh run view 42 --repo example/a; gh pr view 42 --repo example/b") == [.workflowRun(id: 42, repo: "example/a"), .pullRequest(number: 42, repo: "example/b")], "same literal, distinct command entities")
        check(specs("gh run view 42 --repo example/a\ngh run view 42 --repo example/b").count == 2, "newline command boundaries")
        check(classify("PR42 markus-barta/nuncid inspr-at/paimos").first?.decision == .unresolved, "conflicting repo context")
        check(specs("https://github.com.evil.example/example/project/actions/runs/42").isEmpty, "spoofed URL host")
        check(specs("https://evil.example/?next=https://github.com/example/project/pull/42").isEmpty, "nested URL does not authorize lookup")
        check(specs("https://evil.example/?next=https://pm.barta.cm/issues/NUNCID-70").isEmpty, "nested Paimos URL does not authorize lookup")
        check(specs("PR42 /tmp/markus-barta/nuncid").isEmpty, "filesystem path is not repository context")
        check(specs("PR42 /tmp/NUNCID").isEmpty, "project word in path is not repository context")
        check(specs("ticket 42 /tmp/NUNCID").isEmpty, "project word in path is not issue context")
        for value in ["../repo", "owner/../repo", "--bad/repo", "owner/repo;touch", "host/owner/repo", "owner/repo\n"] {
            check(CandidatePlanner.validatedGitHubRepo(value) == nil, "invalid repository: \(value)")
        }
        // Digit-free rows can carry scope. Moving the mention must never
        // change its identity, order or UTF-16 position inside its row.
        for indent in ["", "🙂 ", "👨‍👨‍👦   ", String(repeating: " ", count: 100)] {
            let line = indent + "PR #41 PR #42"
            let lines = ["Overview", "markus-barta/nuncid", line, "General"]
            let hits = ScreenReferenceClassifier.classify(.init(lines: lines)).filter(\.isVisibleCandidate)
            let offsets = ["41", "42"].map { (line as NSString).range(of: $0).location }
            check(hits.compactMap(\.spec) == [41, 42].map { .pullRequest(number: $0, repo: "markus-barta/nuncid") }
                && hits.map { $0.token.fragmentIndex } == [2, 2]
                && hits.map { $0.token.characterOffset } == offsets, "repeated labels lost their scope or anchor")
        }
        let gap = String(repeating: " ", count: 208)
        check(specs("markus-barta/nuncid PR 21" + gap + "inspr-at/paimos PR 22") ==
            [.pullRequest(number: 21, repo: "markus-barta/nuncid"), .pullRequest(number: 22, repo: "inspr-at/paimos")],
            "separate PR windows shared a repository")
        check(specs("NUNCID ticket 21" + gap + "START ticket 22") ==
            [.issue(tracker: .ppm, key: "NUNCID-21"), .issue(tracker: .pma, key: "START-22")],
            "separate issue windows shared a project")
        let clippedRepo = OCRContextFragment(text: "gh run view 42 --repo example/proj", lineIndex: 0, order: 0, endClipped: true)
        check(ScreenReferenceClassifier.classify(.init(fragments: [clippedRepo])).compactMap(\.spec).isEmpty, "syntactically valid truncated repository is not dispatched")
        let clippedPR = OCRContextFragment(text: "markus-barta/nuncid PR123", lineIndex: 0, order: 0, endClipped: true)
        check(ScreenReferenceClassifier.classify(.init(fragments: [clippedPR])).compactMap(\.spec).isEmpty, "truncated PR number is not dispatched")
        let clippedKey = OCRContextFragment(text: "NUNCID-70", lineIndex: 0, order: 0, startClipped: true)
        check(ScreenReferenceClassifier.classify(.init(fragments: [clippedKey])).compactMap(\.spec).isEmpty, "clipped prefix is not trusted")
        let completeScope = OCRContextFragment(text: "gh run view 42 --repo example/project --json stat", lineIndex: 0, order: 0, endClipped: true)
        check(ScreenReferenceClassifier.classify(.init(fragments: [completeScope])).compactMap(\.spec) == [.workflowRun(id: 42, repo: "example/project")], "complete scope survives unrelated trailing clipping")
        let dense = (1...50).map { "NUNCID-\($0)" }.joined(separator: " ")
        check(specs(dense).count == 50, "no legacy twelve-token cap in screen classification")
        check(classify(String(repeating: "NUNCID-1 ", count: 1000)).isEmpty, "oversized fragment fail closed")
        let metrics = Array(repeating: (0..<20).map { "\($0)%" }.joined(separator: " "), count: 40) + ["NUNCID-70"]
        check(ScreenReferenceClassifier.classify(.init(lines: metrics)).compactMap(\.spec) == [.issue(tracker: .ppm, key: "NUNCID-70")], "noise cannot starve later reference budget")

        func fragment(_ text: String, _ index: Int, _ x: Double, _ y: Double, _ width: Double, group: Int? = 1) -> OCRContextFragment {
            OCRContextFragment(text: text, lineIndex: index, order: index, confidence: 0.99,
                               region: OCRNormalizedRegion(x: x, y: y, width: width, height: 0.04), contextGroup: group)
        }
        let pullSpec = CandidateSpec.pullRequest(number: 7, repo: "example/project")
        let runSpec = CandidateSpec.workflowRun(id: 8, repo: "example/project")
        for (command, spec) in [("gh pr view 7 -Rexample/project", pullSpec),
                                ("gh run view 8 --repo example/project --attempt 2", runSpec)] {
            let unresolved = classify(command)
            check(paste(command) == .confirmGitHub(spec) && unresolved.flatMap(\.lookupSpecs).isEmpty &&
                  unresolved.compactMap(\.gitHubConfirmation) == [spec], "bare gh repository needs the exact host decision")
            let qualified = command.replacingOccurrences(of: "example/project", with: "github.com/example/project")
            check(paste(qualified) == .github(spec) && classify(qualified).flatMap(\.lookupSpecs).isEmpty &&
                  classify(qualified).compactMap(\.gitHubConfirmation) == [spec],
                  "only an intentional github.com command authorizes a read")
            for host in ["git.example", "github.com.example", "github.coℳ", "github.com:443"] {
                let foreign = command.replacingOccurrences(of: "example/project", with: host + "/example/project")
                check(classify(foreign).compactMap(\.spec).isEmpty, "foreign host cannot authorize a screen lookup")
                if case .rejected = paste(foreign) {} else { failures.append("foreign host paste supplied a target") }
            }
        }
        let knownSlug = "markus-barta/nuncid"
        let knownPull = CandidateSpec.pullRequest(number: 7, repo: knownSlug)
        for text in ["PR 7 " + knownSlug, "PR 7 --repo " + knownSlug, "gh pr view 7 -R" + knownSlug] {
            let refs = classify(text)
            check(refs.flatMap(\.lookupSpecs).isEmpty && refs.compactMap(\.gitHubConfirmation) == [knownPull],
                  "a known repository slug alone cannot supply its host")
        }
        let labels = ["PR 7 https://github.com/" + knownSlug, "PR 8", "PR 9 inspr-at/paimos"]
        for pieces in [labels, Array(labels.reversed())] {
            let input = OCRContextInput(lines: [knownSlug, pieces.joined(separator: gap)])
            let refs = ScreenReferenceClassifier.classify(input)
            check(refs.flatMap(\.lookupSpecs).isEmpty
                  && Set(refs.compactMap(\.gitHubConfirmation)) == [knownPull, .pullRequest(number: 8, repo: knownSlug)]
                  && refs.contains { $0.token.raw == "9" && $0.scopeWithheld && $0.spec == nil },
                  "a local host or conflict cannot affect another label sharing a neighbor")
        }
        let separateIssues = OCRContextInput(lines: ["PAI", "issue 71 NUNCID" + gap + "issue 72"])
        let issues = ScreenReferenceClassifier.classify(separateIssues)
        check(issues.contains { $0.token.raw == "71" && $0.decision == .unresolved }
              && issues.contains { $0.token.raw == "72" && $0.lookupSpecs == [.issue(tracker: .ppm, key: "PAI-72")] },
              "neighbor projects are shared while local conflicts stay within the label window")
        let embedded = "https://example.invalid/?ref=" + knownSlug
        let paths = "src/App.swift docs/guide.md " + embedded
        check(classify("PR 7 " + paths).compactMap(\.spec).isEmpty,
              "an enclosed repository in a list of paths cannot supply scope")
        let repeated = classify("PR 7 " + embedded + " " + knownSlug.uppercased() + " " + knownSlug)
        check(repeated.flatMap(\.lookupSpecs).isEmpty && repeated.compactMap(\.gitHubConfirmation) == [knownPull],
              "enclosed and bare copies must use their own ranges and retain host confirmation")
        check(classify("PR 7 " + knownSlug + " src/App.swift inspr-at/paimos").compactMap(\.spec).isEmpty,
              "another repository after an unrelated path still conflicts")
        check(classify("NUNCID PR 7").compactMap(\.gitHubConfirmation) == [knownPull], "built-in project offers a repository choice")
        let bare = fragment("gh pr view 7 --repo example/project", 0, 0.1, 0.2, 0.5)
        let publicURL = "https://github.com/example/project/pull/7"
        for group in [1, 2] {
            let evidence = fragment(publicURL, 1, 0.1, 0.8, 0.6, group: group)
            let refs = ScreenReferenceClassifier.classify(.init(fragments: [bare, evidence]))
            check(refs.flatMap(\.lookupSpecs) == [pullSpec] && refs.compactMap(\.gitHubConfirmation) == [pullSpec]
                  && refs.first(where: { !$0.lookupSpecs.isEmpty })?.hasExplicitURL == true,
                  "GitHub link authorized a separate command")
        }
        let target = fragment("PR42", 0, 0.1, 0.6, 0.1)
        let near = fragment("--repo example/project", 1, 0.1, 0.66, 0.3)
        let far = fragment("--repo example/project", 1, 0.7, 0.66, 0.25)
        check(ScreenReferenceClassifier.classify(.init(fragments: [target, near])).compactMap(\.spec) == [.pullRequest(number: 42, repo: "example/project")], "same-block adjacent scope")
        check(ScreenReferenceClassifier.classify(.init(fragments: [target, far])).compactMap(\.spec).isEmpty, "no context across gutter")
        // A bare repository flag at the boundary still needs host confirmation.
        let rowHeight = 0.125
        let limit = 2.2 * rowHeight
        for distance in [limit.nextDown, limit, limit.nextUp] {
            let label = OCRContextFragment(text: "PR42", lineIndex: 0, order: 0,
                region: .init(x: 0.1, y: 0, width: 0.1, height: rowHeight))
            let scope = OCRContextFragment(text: "--repo example/project", lineIndex: 1, order: 1,
                region: .init(x: 0.1, y: distance, width: 0.3, height: rowHeight))
            let refs = ScreenReferenceClassifier.classify(.init(fragments: [label, scope]))
            let expected: [CandidateSpec] = distance <= limit ? [.pullRequest(number: 42, repo: "example/project")] : []
            check(refs.compactMap(\.gitHubConfirmation) == expected && refs.flatMap(\.lookupSpecs).isEmpty,
                  "repository context respects the last eligible row and host confirmation")
        }
        let otherWindow = fragment("--repo example/project", 1, 0.1, 0.66, 0.3, group: 2)
        check(ScreenReferenceClassifier.classify(.init(fragments: [target, otherWindow])).compactMap(\.spec).isEmpty, "no context across windows")
        let split = [fragment("PR", 0, 0.1, 0.6, 0.025), fragment("42", 1, 0.13, 0.6, 0.025), fragment("--repo example/project", 2, 0.16, 0.6, 0.3)]
        let joined = ScreenReferenceClassifier.classify(.init(fragments: split)).filter { $0.spec != nil }
        check(joined.count == 1 && joined[0].token.fragmentIndex == 1 && joined[0].token.characterOffset == 0, "split visual line preserves anchor")
        let wrapped = [fragment("gh run view", 0, 0.1, 0.66, 0.16), fragment("34000001234 --repo example/project", 1, 0.1, 0.6, 0.45)]
        check(ScreenReferenceClassifier.classify(.init(fragments: wrapped)).compactMap(\.spec) == [.workflowRun(id: 34000001234, repo: "example/project")], "wrapped command")
        check(ScreenReferenceClassifier.classify(.init(fragments: [near, target])).compactMap(\.spec) == ScreenReferenceClassifier.classify(.init(fragments: [target, near])).compactMap(\.spec), "geometry independent of OCR array order")
        let windows = [ScreenContextWindow(id: 1, bounds: CGRect(x: 0, y: 0, width: 100, height: 100)), ScreenContextWindow(id: 2, bounds: CGRect(x: 0, y: 0, width: 200, height: 200))]
        check(ScreenContextGeometry.owner(of: CGRect(x: 10, y: 10, width: 20, height: 10), windows: windows) == 1, "topmost context owner")
        check(ScreenContextGeometry.owner(of: CGRect(x: 90, y: 10, width: 30, height: 10), windows: windows) == nil, "reject line crossing occlusion")
        let capture = CGRect(x: 0, y: 0, width: 200, height: 200)
        let recognized = [1, 50, 90, 130, 179, 220].map { x in
            RecognizedTextFragment(text: "TEST-\(x)", confidence: 0.75,
                normalizedBounds: CGRect(x: 0.1, y: 0.3, width: 0.1, height: 0.05),
                screenBounds: CGRect(x: x, y: 10, width: 20, height: 10), spans: [])
        }
        var snapshots = 0
        func filter(_ lines: [RecognizedTextFragment], blocking index: Int) -> ([RecognizedTextFragment], OCRContextInput) {
            ScreenContextGeometry.visibleText(lines, in: capture, windows: windows) {
                snapshots += 1
                return [recognized[index].screenBounds]
            }
        }
        check(filter([], blocking: 0).0.isEmpty && snapshots == 0, "empty tile needs no app window list")
        let (kept, input) = filter(recognized, blocking: 1)
        check(snapshots == 1 && kept == [recognized[0], recognized[3], recognized[4]], "one window read skips covered, mixed and unowned text")
        check(input.fragments.map(\.text) == kept.map(\.text) && input.fragments.map(\.contextGroup) == [1, 2, 2] &&
              input.fragments.enumerated().allSatisfy { i, part in
                  part.lineIndex == i && part.order == i && part.confidence == 0.75 &&
                  part.startClipped == (i == 0) && part.endClipped == (i == 2)
              }, "tile context retains indices, window ownership, clipping and confidence")
        let moved = filter(recognized, blocking: 0)
        check(snapshots == 2 && moved.0.first == recognized[1], "the next tile reads fresh blockers")
        failures += checkCapturedWindows()
        failures += checkAnchorPositions()
        check(!ScreenContextGeometry.isCompleteIdentifier(CGRect(x: 0, y: 20, width: 20, height: 10), in: CGRect(x: 0, y: 0, width: 100, height: 100)), "crop-edge token rejected")

        let payload = #"{"databaseId":42,"workflowName":"CI","displayTitle":"Build main","status":"completed","conclusion":"success","headBranch":"main","headSha":"abcdef1234567890","createdAt":"2026-09-07T10:00:00Z","startedAt":"2026-09-07T10:00:02Z","updatedAt":"2026-09-07T10:02:05Z","url":"https://github.com/example/project/actions/runs/42","event":"push"}"#
        let line = GitHubRunPreview.line(data: Data(payload.utf8), id: 42, repo: "example/project")
        check(line?.key == "Run 42" && line?.state == "success" && line?.title == "Build main" && line?.detail.contains("Duration 2m 3s") == true, "run summary fields/duration")
        check(line?.id == CandidateSpec.workflowRun(id: 42, repo: "example/project").cacheKey, "run identity includes repo/type")
        check(line?.id != CandidateSpec.pullRequest(number: 42, repo: "example/project").cacheKey, "run/PR cache isolation")
        check(GitHubRunPreview.line(data: Data(payload.utf8), id: 43, repo: "example/project") == nil, "run response ID mismatch")
        check(GitHubRunPreview.line(data: Data(payload.utf8), id: 42, repo: "example/other") == nil, "run response repository mismatch")
        for link in ["file:///tmp/fixture", "https://example.net/example/project/actions/runs/42",
                     "https://github.com/example/project/actions/runs/43",
                     "https://github.com/example/other/actions/runs/42",
                     "https://github.com/example/project/actions/runs/42?next=1"] {
            let card = TicketLine(key: "Run 42", state: "success", title: "Synthetic", source: "gh",
                                  metadata: "example/project", destination: link, identity: "run:example/project:42")
            check(card.destinationURL == nil, "only the matching GitHub run can open from a card")
        }
        let pullFields = "author,body,isDraft,number,reviewDecision,state,title,url"
        let runFields = "databaseId,workflowName,displayTitle,status,conclusion,headBranch,headSha,createdAt,startedAt,updatedAt,url,event"
        func quiet(_ child: [String: String]?) -> Bool {
            child?["GH_TELEMETRY"] == "false" && child?["GH_NO_UPDATE_NOTIFIER"] == "1"
                && child?["GH_PROMPT_DISABLED"] == "1"
        }
        let signIn = GitHubRead.signInCheck(URL(fileURLWithPath: "/dev/null"))
        check(quiet(signIn.environment), "Developer checks suppress optional CLI activity")
        check(signIn.arguments == ["auth", "status", "--hostname", "github.com", "--active", "--no-refresh"]
              && signIn.environment?["GH_HOST"] == "github.com" && signIn.environment?["GH_REPO"] == nil,
              "only the active github.com account, without refreshing credentials")
        check([signIn.standardInput, signIn.standardOutput, signIn.standardError].allSatisfy {
            ($0 as? FileHandle) === FileHandle.nullDevice
        }, "sign-in checks must discard all streams")
        for command in [GitHubRead.pr, .run] {
            let process = Process()
            command.request(id: 42, repo: "Example/Project.git")?.configure(process)
            let expected = command == .pr
                ? ["pr", "view", "https://github.com/example/project/pull/42", "--json", pullFields]
                : ["run", "view", "42", "--repo", "github.com/example/project", "--json", runFields]
            check(quiet(process.environment), "GitHub lookups suppress optional CLI activity")
            check(process.arguments == expected && process.environment?["GH_HOST"] == "github.com"
                  && process.environment?["GH_REPO"] == nil, "fixed github.com summary read before launch")
            for invalid in ["host/owner/repo", "github.com/example/project", "evil/repo; rm", "owner/..", "-Rowner/repo",
                            "owner/demo.git.git", "owner/demo\n", "owner\r/demo"] {
                check(command.request(id: 42, repo: invalid) == nil, "invalid repository cannot change the destination")
            }
            check(command.request(id: 0, repo: "example/project") == nil, "invalid GitHub reference number")
        }
        check(GitHubRunPreview.cacheLifetime(for: .workflowRun(id: 42, repo: "example/project"), line: line) == 300, "completed run cache TTL")
        let running = TicketLine(key: "Run 42", state: "in-progress", title: "CI", source: "gh")
        check(GitHubRunPreview.cacheLifetime(for: .workflowRun(id: 42, repo: "example/project"), line: running) == 30, "active run freshness")

        let pullURL = "https://github.com/Example/Project/pull/42"
        func preview(_ url: String?, number: Int = 42, repo: String = "example/project", body: String? = nil) -> TicketLine? {
            var fields: [String: Any] = ["number": number, "state": "OPEN", "isDraft": true,
                                         "title": "Synthetic", "author": ["login": "dev"], "reviewDecision": "REVIEW_REQUIRED"]
            fields["url"] = url
            fields["body"] = body
            guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
            return TicketResolver.pullRequestLine(data: data, number: 42, repo: repo)
        }
        check(preview("https://github.com/Key/demo/pull/42", repo: "key/demo") == nil &&
              GitHubRunPreview.canonicalURL("https://github.com/Key/demo/actions/runs/42", id: 42, repo: "key/demo") == nil,
              "repository look-alikes cannot supply a matching response")
        failures += checkExcerpts { preview(pullURL, body: $0) }
        let pull = preview(pullURL, repo: "Example/Project.git")
        check(pull?.detail == "", "missing pull request body")
        check(pull?.key == "#42" && pull?.state == "draft" && pull?.title == "Synthetic" &&
              pull?.id == "pr:example/project:42" && pull?.metadata == "example/project · @dev · review required" &&
              pull?.destinationURL?.absoluteString == pullURL.lowercased(), "canonical pull identity and summary")
        check(preview(pullURL, number: 43) == nil && preview(pullURL, repo: "example/other") == nil &&
              preview(nil) == nil, "pull response must identify the requested number and repository")
        for mismatch in ["https://github.com/example/project/pull/43", "https://github.com/example/project/issues/42",
                         "https://example.invalid/example/project/pull/42", pullURL + "?tab=1", pullURL + "/files"] {
            check(preview(mismatch) == nil, "pull destination must match the canonical reference")
        }
        let otherPull = preview("https://github.com/example/other/pull/42", repo: "example/other")
        let group = [pull, otherPull, pull].compactMap { $0 }
        check(HoverResultPolicy.visible(from: [group]).count == 2, "same number stays distinct across repositories")

        func pulls(_ input: OCRContextInput) -> [CandidateSpec] {
            ScreenReferenceClassifier.classify(input).compactMap(\.spec).filter {
                if case .pullRequest = $0 { return true }
                return false
            }
        }
        let transcript = OCRContextInput(fragments: [
            fragment("https://github.com/markus-barta/nixcfg/pull/722", 0, 0.1, 0.90, 0.7),
            fragment("Completed PAI-1056 and tidyrepo | paimos", 1, 0.1, 0.62, 0.6),
            fragment("gh pr merge 722 --squash --auto", 2, 0.1, 0.48, 0.6),
            fragment("gh pr checks 722 --json name,state", 3, 0.1, 0.40, 0.6),
            fragment("Deployment PR #722 is running its protected checks", 4, 0.1, 0.58, 0.75),
            fragment("gh pr diff 722", 5, 0.1, 0.30, 0.4),
            fragment("gh pr view 722 --json state", 6, 0.1, 0.20, 0.5),
            fragment("PR #99", 7, 0.1, 0.05, 0.2),
        ])
        let transcriptResult = ScreenReferenceClassifier.classify(transcript)
        let transcriptPulls = transcriptResult.compactMap(\.spec).filter { if case .pullRequest = $0 { return true }; return false }
        check(transcriptPulls.count == 6 && Set(transcriptPulls) == [.pullRequest(number: 722, repo: "markus-barta/nixcfg")], "unique pull URL scopes every mention of that pull request")
        check(transcriptResult.contains { if case .issue(_, "PAI-1056") = $0.spec { return true }; return false }, "nearby project key stays its own issue")
        check(transcriptResult.contains { $0.token.raw == "99" && $0.spec == nil && $0.decision == .unresolved }, "a different pull number does not borrow the URL")
        let observed = [
            "Complete PAI-1050 and tidyrepo | paimos",
            "✓ commented on NIX-570",
            "branch 'deploy/nix-570-pai-1050' set up to track 'origin/deploy/nix-570-pai-1050'.",
            "https://github.com/markus-barta/nixcfg/pull/722",
            "Ran gh pr merge 722 --squash --auto",
            "gh pr checks 722 --json name,state --jq 'group_by(.state)|map({state:.[0].state,count:length})'",
            #"[{"count":9,"state":"IN_PROGRESS"},{"count":1,"state":"NEUTRAL"},{"count":2,"state":"SUCCESS"}]"#,
            "Deployment PR #722 is running its protected checks with auto-merge enabled. The release and final pin review are complete.",
            "✓ updated NIX-570",
            "08:22:27 UTC",
            "Ran gh pr checks 722 --json name,state --jq 'group_by(.state)|map({state:.[0].state,count:length})'",
            "gh pr view 722 --json state,mergeStateStatus,mergeCommit,headRefOid",
            #"{"headRefOid":"6a61506850ac02510f09dc872a91b5b5fcc23cc2","mergeCommit":null,"mergeStateStatus":"BLOCKED","state":"OPEN"}"#,
            "Twelve deployment checks passed; one remains."
        ]
        let observedInput = OCRContextInput(fragments: observed.enumerated().map { index, line in
            fragment(line, index, 0.08, 0.92 - Double(index) * 0.05, 0.84)
        })
        let observedResult = ScreenReferenceClassifier.classify(observedInput)
        let observedPulls = observedResult.compactMap(\.spec).filter { if case .pullRequest = $0 { return true }; return false }
        check(observedPulls.count == 6 && Set(observedPulls) == [.pullRequest(number: 722, repo: "markus-barta/nixcfg")], "observed nixcfg transcript resolves every pull-request mention")
        check(observedResult.contains { if case .issue(_, "PAI-1050") = $0.spec { return true }; return false }, "window title keeps PAI-1050 as its own issue")
        check(!observedResult.contains { if case .pullRequest(_, "inspr-at/paimos") = $0.spec { return true }; return false }, "paimos in the window title does not claim the pull request")
        func withheld(_ input: OCRContextInput, _ label: String) {
            let found = ScreenReferenceClassifier.classify(input)
            let pulls = found.compactMap(\.spec).filter { if case .pullRequest = $0 { return true }; return false }
            check(pulls == [.pullRequest(number: 722, repo: "markus-barta/nixcfg")], "\(label): only the URL is looked up")
            check(found.contains { $0.scopeWithheld && $0.spec == nil && $0.reason == "Conflicting or invalid scope" }, "\(label): withheld repository is not replaced")
        }
        let url = fragment("https://github.com/markus-barta/nixcfg/pull/722", 0, 0.1, 0.90, 0.7)
        withheld(.init(fragments: [url, fragment("gh pr view 722 --repo ../paimos", 1, 0.1, 0.20, 0.6)]), "invalid --repo")
        withheld(.init(fragments: [url, fragment("gh pr view 722 --repo", 2, 0.1, 0.20, 0.5)]), "missing --repo value")
        let clipped = OCRContextFragment(text: "gh pr view 722 --repo inspr-at/pai", lineIndex: 3, order: 3, confidence: 0.99,
            region: OCRNormalizedRegion(x: 0.1, y: 0.24, width: 0.6, height: 0.04), contextGroup: 1, endClipped: true)
        withheld(.init(fragments: [url, clipped]), "cropped --repo")
        let labelAboveClip = fragment("Deployment PR #722", 4, 0.1, 0.30, 0.45)
        let clippedBeside = ScreenReferenceClassifier.classify(.init(fragments: [url, labelAboveClip, clipped]))
        check(clippedBeside.filter { $0.token.raw == "722" && $0.spec == nil }.count == 2, "a label beside a cropped --repo stays withheld")
        let tied = OCRContextInput(fragments: [
            fragment("https://github.com/markus-barta/nixcfg/pull/722", 0, 0.1, 0.90, 0.7),
            fragment("https://github.com/inspr-at/paimos/pull/722", 1, 0.1, 0.70, 0.7),
            fragment("PR #722 PAI-1050", 2, 0.1, 0.20, 0.4),
        ])
        let tiedResult = ScreenReferenceClassifier.classify(tied)
        check(Set(tiedResult.compactMap(\.spec).filter { if case .pullRequest = $0 { return true }; return false }) == [.pullRequest(number: 722, repo: "markus-barta/nixcfg"), .pullRequest(number: 722, repo: "inspr-at/paimos")], "conflicting URLs stay on their own lines")
        check(tiedResult.contains { $0.token.raw == "722" && $0.projectInferred == false && $0.spec == nil && $0.reason == "Conflicting or invalid scope" }, "a ticket key does not choose between two pull URLs")
        let croppedURL = OCRContextFragment(text: "PR #722 https://github.com/inspr-at/pai", lineIndex: 5, order: 5, confidence: 0.99,
            region: OCRNormalizedRegion(x: 0.1, y: 0.20, width: 0.7, height: 0.04), contextGroup: 1, endClipped: true)
        withheld(.init(fragments: [url, croppedURL]), "cropped repository URL")
        let gitHubOrigin = "https://github.com"
        for end in 1...gitHubOrigin.count {
            let prefix = String(gitHubOrigin.prefix(end))
            let cropped = OCRContextFragment(text: "PR #722 at " + prefix, lineIndex: 1, order: 1, confidence: 0.99,
                region: .init(x: 0.1, y: 0.20, width: 0.7, height: 0.04), contextGroup: 1, endClipped: true)
            withheld(.init(fragments: [url, cropped]), "cropped host")
            for mark in ["…", "..."] {
                check(pulls(.init(lines: ["PAI PR #722 at " + prefix + mark])).isEmpty,
                      "shortened host borrowed a project")
            }
        }
        check(pulls(.init(lines: ["PAI PR #722 https://"])).isEmpty, "a missing host inherited a repository")
        let cutLeft = OCRContextFragment(text: "b.com/inspr-at/paimos/pull/722", lineIndex: 2, order: 2,
            region: .init(x: 0.1, y: 0.24, width: 0.6, height: 0.04), contextGroup: 1, startClipped: true)
        withheld(.init(fragments: [url, fragment("PR #722", 1, 0.1, 0.20, 0.55), cutLeft]), "cropped origin on neighbor")
        for opener in "([{<\"'`“‘«„‚»‹*|" {
            for mark in ["…", "..", "..."] {
                check(pulls(.init(lines: ["PAI PR #722 \(opener)\(mark)hub.com/other/repo"])).isEmpty,
                      "shortened host inside markup borrowed a project")
            }
        }
        let adjacentPath = fragment("cd ../nixcfg", 2, 0.1, 0.24, 0.3)
        for mention in ["gh pr view 722", "Deployment PR #722 touches ../shared/x"] {
            let references = pulls(.init(fragments: [url, adjacentPath, fragment(mention, 1, 0.1, 0.20, 0.4)]))
            check(references == Array(repeating: .pullRequest(number: 722, repo: "markus-barta/nixcfg"), count: 2),
                  "ordinary relative paths must preserve window scope")
        }
        for path in ["…hub.com/inspr-at/paimos", "...com/inspr-at/paimos",
                     gitHubOrigin + "/inspr-at/paimos/blob/" + String(repeating: "a", count: 72)] {
            withheld(.init(fragments: [url, fragment(path + " PR #722", 1, 0.1, 0.20, 0.7)]),
                     "clipped origin on the left")
        }
        for tail in ["inspr-at/…", "inspr-at/...", "insp…", "insp...", "…/paimos/pull/722",
                     ".../paimos/pull/722", "inspr-at/", "inspr-at", ""] {
            let partial = "https://github.com/" + tail
            withheld(.init(fragments: [url, fragment("PR #722 " + partial, 1, 0.1, 0.20, 0.7)]),
                     "incomplete owner or repository")
            check(pulls(.init(lines: ["PAI PR #722 " + partial])).isEmpty,
                  "incomplete owner borrowed a project")
            check(pulls(.init(lines: ["PAI", "gh pr checks 722", partial])).isEmpty,
                  "incomplete repository routed a command")
        }
        withheld(.init(fragments: [
            fragment("https://github.com/markus-barta/nixcfg/pull/722", 0, 0.1, 0.90, 0.7),
            fragment("PR #722 inspr-at/paimos PHAROS", 1, 0.1, 0.20, 0.55),
        ]), "conflicting repositories on the mention")
        let replaced = OCRContextInput(fragments: [
            fragment("pull request #42 NUNCID", 0, 0.1, 0.20, 0.5),
            fragment("https://github.com/markus-barta/nixcfg/pull/42", 1, 0.1, 0.80, 0.7),
        ])
        check(Set(pulls(replaced)) == [.pullRequest(number: 42, repo: "markus-barta/nixcfg")], "explicit pull URL replaces a nearby project key")
        let keptSlug = OCRContextInput(fragments: [
            fragment("PR42 markus-barta/nuncid", 0, 0.1, 0.20, 0.5),
            fragment("https://github.com/example/other/pull/42", 1, 0.1, 0.80, 0.6),
        ])
        check(Set(pulls(keptSlug)) == [.pullRequest(number: 42, repo: "markus-barta/nuncid"), .pullRequest(number: 42, repo: "example/other")], "same-line repository slug keeps its own scope")
        let conflict = OCRContextInput(fragments: [
            fragment("https://github.com/markus-barta/nixcfg/pull/722", 0, 0.1, 0.80, 0.7),
            fragment("https://github.com/inspr-at/paimos/pull/722", 1, 0.1, 0.40, 0.7),
            fragment("PR #722", 2, 0.1, 0.10, 0.2),
        ])
        let conflicted = ScreenReferenceClassifier.classify(conflict)
        check(Set(conflicted.compactMap(\.spec).filter { if case .pullRequest = $0 { return true }; return false }) == [.pullRequest(number: 722, repo: "markus-barta/nixcfg"), .pullRequest(number: 722, repo: "inspr-at/paimos")], "distinct pull URLs stay distinct")
        check(conflicted.filter { $0.spec == nil && $0.decision == .unresolved && $0.reason == "Conflicting or invalid scope" }.count == 1, "unscoped mention does not choose between two URLs")
        let separateWindow = OCRContextInput(fragments: [
            fragment("https://github.com/markus-barta/nixcfg/pull/722", 0, 0.1, 0.80, 0.7, group: 1),
            fragment("gh pr view 722", 1, 0.1, 0.20, 0.4, group: 2),
        ])
        check(pulls(separateWindow) == [.pullRequest(number: 722, repo: "markus-barta/nixcfg")], "pull URL does not cross windows")
        check(ScreenReferenceClassifier.classify(separateWindow).contains { $0.contextGroup == 2 && $0.spec == nil }, "the other window still needs a repository")
        let runs = OCRContextInput(fragments: [
            fragment("https://github.com/example/project/actions/runs/42", 0, 0.1, 0.80, 0.7),
            fragment("gh run view 42", 1, 0.1, 0.20, 0.4),
            fragment("gh pr view 42", 2, 0.1, 0.10, 0.4),
        ])
        let runResult = ScreenReferenceClassifier.classify(runs)
        check(runResult.compactMap(\.spec) == [.workflowRun(id: 42, repo: "example/project"), .workflowRun(id: 42, repo: "example/project")], "unique run URL scopes a later gh run view")
        check(runResult.contains { $0.category == .pullRequest && $0.spec == nil }, "a run URL does not scope a pull request")
        let wrappedChecks = OCRContextInput(fragments: [
            fragment("gh pr checks", 0, 0.1, 0.66, 0.2),
            fragment("722", 1, 0.1, 0.60, 0.08),
            fragment("https://github.com/markus-barta/nixcfg/pull/722", 2, 0.1, 0.90, 0.7),
        ])
        check(Set(pulls(wrappedChecks)) == [.pullRequest(number: 722, repo: "markus-barta/nixcfg")], "wrapped gh pr checks inherits the window URL")
        for text in ["gh pr checks 722", "gh pr diff 722", "gh pr merge 722 --squash --auto"] {
            let found = classify(text).filter(\.isVisibleCandidate)
            check(found.count == 1 && found[0].spec == nil && found[0].decision == .unresolved, "hold without a repository: \(text)")
        }
        let anchor = CGRect(x: 100, y: 400, width: 40, height: 16)
        let content = CGRect(x: 0, y: 0, width: 2_000, height: 1_200)
        let owner = CGRect(x: 40, y: 80, width: 900, height: 1_000)
        check(ExplorationPolicy.contextRead(around: anchor, category: .pullRequest, owner: owner, content: content) == owner.intersection(content), "pull context reads the whole owning window")
        let tall = CGRect(x: 0, y: 0, width: 800, height: 2_400)
        let band = ExplorationPolicy.contextRead(around: anchor, category: .workflowRun, owner: tall, content: tall)
        check(tall.contains(band) && band.contains(anchor) && band.height <= 1_600 && band.height > 1_000, "tall window context stays bounded around the mention")
        let crop = ExplorationPolicy.contextRead(around: anchor, category: .issue, owner: owner, content: content)
        let narrow = CGRect(x: anchor.midX - 500, y: anchor.midY - 120, width: 1_000, height: 240).intersection(content)
        check(crop == narrow && crop.contains(CGPoint(x: anchor.midX, y: anchor.midY)) && crop.height <= 240 && crop.width <= 1_000, "issue context stays a narrow crop")
        return failures
    }
}
