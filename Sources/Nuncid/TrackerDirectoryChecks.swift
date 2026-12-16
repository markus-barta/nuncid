import Foundation

enum TrackerDirectoryChecks {
    static func run() -> [String] {
        var failures: [String] = []
        func check(_ value: Bool, _ name: String) { if !value { failures.append(name) } }
        var setup = TrackerSetup(connections: TrackerConnection.defaults)
        setup.name = " ppm "
        check(setup.nameProblem != nil && !setup.add(), "duplicate profile stays a draft")
        setup.name = "gh"
        check(!setup.add(), "a reserved profile cannot be added")
        setup.name = " local-demo "
        setup.url = "http://tickets.example"
        check(!setup.add() && setup.connections == TrackerConnection.defaults, "invalid draft cannot change routing")
        setup.url = "  "
        check(setup.add() && setup.name.isEmpty && setup.url.isEmpty, "a browser URL is optional")
        if let added = setup.connections.last, added.id == "local-demo" {
            check(added.endpoints.isEmpty, "no implicit endpoint on a new profile")
            setup.endpointDrafts = [added.id: "unfinished", "ppm": "kept"]
            setup.editing = added.id
            setup.remove(added)
            check(setup.connections == TrackerConnection.defaults && setup.editing == nil &&
                  setup.endpointDrafts == ["ppm": "kept"], "remove only the selected profile and its draft")
        } else { failures.append("profile name must be trimmed") }
        let extra = Tracker(rawValue: "another-instance")!
        let connection = TrackerConnection(tracker: extra, endpoints: ["https://tickets.example"])
        let data = Data(#"[{"key":"HNET","name":"Home network"},{"key":"FRESH","name":"New project"},{"key":"HNET","name":"Duplicate"},{"key":"--bad","name":"Invalid"}]"#.utf8)
        guard case .projects(let found) = TrackerDiscovery.decodeProjects(data, tracker: extra) else {
            return failures + ["supported keys alongside duplicates and unsupported formats"]
        }
        check(found.map(\.key) == ["FRESH", "HNET"], "discover new project, validate and deduplicate keys")
        for broken in ["{", "{}", "[null]", "[{}]", #"[{"key":42}]"#, #"[{"key":" " }]"#, #"[{"key":"OK"},{"key":null}]"#] {
            guard case .malformed = TrackerDiscovery.decodeProjects(Data(broken.utf8), tracker: extra) else {
                failures.append("a malformed row must invalidate the entire profile")
                continue
            }
        }
        let tricky = Data(#"[{"key":"ſAMPLE"},{"key":"KEY"},{"key":"pın"},{"key":"ßA"},{"key":"ﬂy"},{"key":"mixed","name":"Büro"}]"#.utf8)
        guard case .projects(let safe) = TrackerDiscovery.decodeProjects(tricky, tracker: extra),
              safe.map(\.key) == ["MIXED"], safe.first?.name == "Büro" else {
            return failures + ["project identity must be ASCII before case folding"]
        }
        for (raw, known) in [("ſAMPLE","SAMPLE"), ("KEY","KEY"), ("pın","PIN"), ("ßA","SSA"), ("ﬂy","FLY")] {
            let item = ProjectDescriptor(key: known, name: "Synthetic", aliases: [], tracker: extra)
            let scope = TrackerDirectory(connections: [connection], projects: [item], persists: false)
            check(scope.routes(for: raw).isEmpty && scope.manualRoute(for: raw) == .unavailable &&
                  scope.preview(for: raw, current: known)?.canApplyAutomatically != true, "look-alike reused a project")
            var draft = PinnedEditState()
            draft.appendLetters(raw); draft.appendHyphen(); draft.appendDigits("42")
            check(draft.completeKey == nil, "typing mapped a look-alike to another key")
            check(!TicketResolver.matchesIssueKey(requested: known + "-42", returned: raw + "-42"),
                  "a case-folded server key matched a different ticket")
        }
        let directory = TrackerDirectory(connections: TrackerConnection.defaults + [connection], projects: found)
        check(directory.routes(for: "HNET", preferred: .pma) == [extra], "discovered owner wins over history")
        check(directory.routes(for: "UNSEEN").isEmpty, "unknown screen keys require catalog refresh")
        check(directory.manualRoute(for: "UNSEEN") == .choose([.ppm, .pma, extra], verified: false),
              "manual entry should offer enabled profiles before lookup")
        check(directory.tracker(forHost: "tickets.example") == extra, "custom browser URL route")
        check(directory.tracker(forHost: "tickets.example.evil") == nil, "host matching is exact")
        let collision = found + [ProjectDescriptor(key: "HNET", name: "Other HNET", aliases: [], tracker: .ppm)]
        check(ProjectMatcher.cycle(1, projects: [], current: "HNET", tracker: .ppm) == nil, "empty catalog cannot crash project cycling")
        check(ProjectMatcher.bestMatch(for: "HNET", projects: []) == nil, "empty catalog has no project match")
        let legacy = ProjectDescriptor(key: "GLINT", name: "Old name", aliases: [], tracker: .ppm)
        let current = ProjectDescriptor(key: "NUNCID", name: "Current", aliases: [], tracker: .ppm)
        let shared = ProjectDescriptor(key: "NUNCID", name: "Other", aliases: [], tracker: .pma)
        let catalog = [legacy, current, legacy, shared, legacy]
        check(!legacy.isSelectable && ProjectMatcher.cycle(1, projects: [legacy], current: "GLINT", tracker: .ppm) == nil,
              "hidden history alone cannot enable project arrows")
        for direction in [-1, 1] {
            check(ProjectMatcher.cycle(direction, projects: [legacy, current, legacy], current: "OTHER", tracker: nil) == current,
                  "one selectable project did not wrap")
            check(ProjectMatcher.cycle(direction, projects: catalog, current: "NUNCID", tracker: .pma) == current &&
                  ProjectMatcher.cycle(direction, projects: catalog, current: "NUNCID", tracker: extra) == shared &&
                  ProjectMatcher.cycle(direction, projects: catalog, current: "GLINT", tracker: .ppm) == shared,
                  "project cycling lost its owner, fallback or history exclusion")
        }
        let searchable = ProjectDescriptor.selectable(from: catalog)
        check(searchable.count == 2 && searchable.allSatisfy { $0.aliases.contains("glint") },
              "project search lost its legacy alias")
        print("Project arrows skipped legacy entries and preserved owner order in both directions")
        let first = ProjectDescriptor(key: "TEST", name: "Synthetic", aliases: ["Büro", "workroom"], tracker: .ppm)
        let second = ProjectDescriptor(key: "TEST2", name: "Synthetic", aliases: [], tracker: .pma)
        let search = TrackerDirectory(connections: TrackerConnection.defaults, projects: [first, second], persists: false)
        let terms = search.projectIndex
        check(terms.bestMatch(for: "synthetic") == first, "matching ties keep the first project")
        for query in ["test", "test2", "sy", "snthtc", "synthetiq", "tset", "Büro", "wrkrm"] {
            check(terms.suggestion(for: query)?.canApplyAutomatically == true, "supported project match waits for Return")
        }
        // The literal key can coexist with a digit-suffixed key, title or
        // alias. Reuse the normal pause only if the previous winner agrees.
        let decoys = [
            ProjectDescriptor(key: "TEST2", name: "Second", aliases: [], tracker: .pma),
            ProjectDescriptor(key: "OTHER", name: "Test", aliases: [], tracker: .pma),
            ProjectDescriptor(key: "OTHER", name: "Other", aliases: ["test"], tracker: .pma),
            ProjectDescriptor(key: "OTHER", name: "Tést", aliases: [], tracker: .pma)
        ]
        for item in decoys {
            for reversed in [false, true] {
                let target = ProjectDescriptor(key: "TEST", name: "Testing", aliases: [], tracker: reversed ? .pma : .ppm)
                let rival = ProjectDescriptor(key: item.key, name: item.name, aliases: item.aliases, tracker: reversed ? .ppm : .pma)
                let missing = ProjectMatcher.Index([rival])
                for query in ["test", "test ", "te st", "t e s t", "te  st "] {
                    check(missing.suggestion(for: query, current: target.key)?.canApplyAutomatically == false,
                          "a missing current key started a timed lookup")
                }
                check(missing.suggestion(for: "tes", current: target.key)?.canApplyAutomatically == true,
                      "a missing current key disabled ordinary prefixes")
                for rivalFirst in [false, true] {
                    let index = ProjectMatcher.Index(rivalFirst ? [rival, target] : [target, rival])
                    for selected in [target.key, rival.key, "SAND"] {
                        let same = selected == target.key || (selected != rival.key && !rivalFirst)
                        for raw in ["test", "TEST", "TeSt"] {
                            let match = index.suggestion(for: raw, current: selected)
                            check(match?.project == target && match?.canApplyAutomatically == same,
                                  "an exact key was redirected or lost its Return requirement")
                        }
                    }
                }
            }
        }
        let spaced = ProjectMatcher.Index([second, first])
        for query in ["test ", "te st", "t e s t", "te  st "] {
            let alternative = spaced.suggestion(for: query, current: "TEST2")
            let same = terms.suggestion(for: query, current: "TEST")
            check(alternative?.project == first && alternative?.canApplyAutomatically == false &&
                  same?.project == first && same?.canApplyAutomatically == true,
                  "spacing changed a literal project or its confirmation")
        }
        let namedWords = ProjectDescriptor(key: "WORDS", name: "Te St", aliases: ["T Est"], tracker: .pma)
        let phrases = ProjectMatcher.Index([namedWords, first])
        for query in ["te st", "T Est", "TE  ST "] {
            let exact = phrases.suggestion(for: query)
            check(exact?.project == namedWords && exact?.canApplyAutomatically == true,
                  "a real multiword name or alias lost its normal pause")
        }
        print("Spaced keys kept their confirmation and multiword names kept their normal pause")
        let historicalIndex = ProjectMatcher.Index(ProjectDescriptor.selectable(from: [current]))
        check(historicalIndex.suggestion(for: "glint", current: "GLINT")?.canApplyAutomatically == true,
              "an intentional project rename lost its matching shortcut")
        print("Exact project keys survived 144 name, alias and digit collisions with both tracker orders")
        // Only the second descriptor of the current key has this alias.
        // Another project with an exact title still wins without that bias.
        let secondOwnerAtEnd = ProjectDescriptor(key: "TEST", name: "Separate", aliases: ["workshop"], tracker: .pma)
        let workshop = ProjectDescriptor(key: "SHOP", name: "Workshop", aliases: [], tracker: .ppm)
        let exactTerms = ProjectMatcher.Index([first, workshop, secondOwnerAtEnd])
        check(exactTerms.bestMatch(for: "workshop") == workshop &&
              exactTerms.bestMatch(for: "workshop", current: "TEST") == secondOwnerAtEnd &&
              exactTerms.bestMatch(for: "workshop", current: "SHOP") == workshop,
              "an exact match lost a later owner or changed the first matching descriptor")
        let accents = ProjectMatcher.Index([first, workshop])
        check(accents.suggestion(for: "Büro")?.canApplyAutomatically == true &&
              accents.suggestion(for: "BÜRO")?.canApplyAutomatically == false &&
              accents.suggestion(for: "buro")?.canApplyAutomatically == true,
              "an exact folded term bypassed the original Unicode confirmation rule")
        print("Exact project terms preserved duplicate owners, catalog order and Unicode confirmation")
        let long = String(repeating: "z", count: 36) + "t"
        for query in ["", "zzzz", long] {
            let guess = terms.suggestion(for: query, current: "TEST")
            check(guess?.project == first && guess?.canApplyAutomatically == false,
                  "current-project bias or unrelated text enabled a timed search")
        }
        let named = ProjectMatcher.Index([.init(key: "AB", name: "Réseau", aliases: ["Büro"], tracker: .ppm)])
        check(named.suggestion(for: "reseau")?.canApplyAutomatically == true &&
              named.suggestion(for: "uro")?.canApplyAutomatically == true, "normalize names and aliases before comparing")
        check(terms.bestMatch(for: "synthetic", current: "TEST2") == second, "current project wins a close tie")
        check(terms.bestMatch(for: "", current: "TEST2") == second, "empty query keeps the current project")
        check(terms.bestMatch(for: "test2") == second && terms.bestMatch(for: "test3") == nil, "digits require an exact key")
        check(terms.bestMatch(for: "bu\u{308}ro") == first && terms.bestMatch(for: "wrkrm") == first,
              "normalized alias and non-contiguous subsequence")
        check(ProjectMatcher.damerauLevenshtein("A👋🏽é", "Aé👋🏽") == 1 &&
              ProjectMatcher.damerauLevenshtein("", "👋🏽") == 1, "adjacent transpositions use whole characters")
        guard let preview = search.preview(for: "synthetic", current: "") else { return ["missing ranked project"] }
        check(preview.isCurrent(in: search), "unchanged directory lost its preview")
        let alternate = TrackerDirectory(connections: TrackerConnection.defaults, projects: [second, first], persists: false)
        check(!preview.isCurrent(in: alternate), "a different directory reused another winner")
        search.replace(connections: TrackerConnection.defaults, projects: [first], persist: false)
        check(preview.isCurrent(in: search), "unrelated catalog changes must preserve a valid preview")
        search.replace(connections: TrackerConnection.defaults, projects: [second, first], persist: false)
        check(!preview.isCurrent(in: search), "reordered catalog retained an obsolete preview")
        check(search.projectIndex.bestMatch(for: "synthetic") == second, "catalog replacement invalidates ranking order")
        search.replace(connections: [], projects: [first, second], persist: false)
        check(search.projectIndex.bestMatch(for: "test2") == nil, "removed owners leave no selectable terms")
        check(ProjectMatcher.Index(collision).bestMatch(for: "HNET")?.tracker == extra,
              "a duplicate key retains its first catalog owner")
        check(ProjectMatcher.cycle(1, projects: collision, current: "HNET", tracker: extra)?.tracker == .ppm, "cycle reaches duplicate project on next instance")
        check(ProjectMatcher.cycle(1, projects: collision, current: "HNET", tracker: .ppm)?.key == "FRESH", "cycle leaves duplicate namespace and wraps")
        directory.replace(connections: TrackerConnection.defaults + [connection], projects: collision, persist: false)
        check(directory.routes(for: "HNET") == [.ppm, extra], "duplicate project keys retain separate namespaces")
        check(directory.routes(for: "hnet", preferred: extra) == [extra, .ppm], "preference reorders known owners")
        let reordered = [connection] + TrackerConnection.defaults
        directory.replace(connections: reordered, projects: collision + collision, persist: false)
        check(directory.routes(for: "HNET") == [extra, .ppm], "configuration order beats discovery order and duplicate projects")
        directory.replace(connections: TrackerConnection.defaults, projects: found, persist: false)
        check(!directory.projects.contains { $0.tracker == extra }, "removed instances stop participating")
        check(!directory.commit(projects: collision, ifConnections: reordered) && directory.routes(for: "HNET").isEmpty,
              "an obsolete refresh cannot restore removed routes")
        check(directory.routes(for: "HNET", preferred: extra).isEmpty &&
              directory.manualRoute(for: "HNET", continuing: extra) == .choose([.ppm, .pma], verified: false),
              "neither discovery nor manual choice can re-enable a removed tracker")
        check(TrackerConnection.validated(name: "--bad", endpoints: []) == nil, "option-like profile rejected")
        check(TrackerConnection.validated(name: "Gh", endpoints: []) == nil, "GitHub provider name is reserved")
        check(Tracker(rawValue: "ppm\n") == nil, "newline profile rejected")
        check(TicketResolver.matchesIssueKey(requested: "GLINT-12", returned: "NUNCID-12"), "historical key redirect retained")
        check(!TicketResolver.matchesIssueKey(requested: "HNET-12", returned: "NUNCID-12"), "mismatched response rejected")
        for invalid in ["https://user:pass@example.com", "http://example.com", "https://example.com/?key=value", "https://example.com/#fragment", ""] {
            check(TrackerConnection.validated(name: "ok", endpoints: ["https://tickets.example", invalid]) == nil, "every endpoint is validated: \(invalid)")
            check(connection.addingEndpoint(invalid) == nil, "invalid endpoint cannot be added: \(invalid)")
        }
        check((try? JSONDecoder().decode(Tracker.self, from: Data(#""ppm""#.utf8))) == .ppm, "legacy tracker history decodes")
        check((try? JSONDecoder().decode(Tracker.self, from: JSONEncoder().encode(extra))) == extra, "additional tracker roundtrip")
        let references = ScreenReferenceClassifier.classify(.init(lines: ["HNET-130 | One origin for all floors", "HNET-131 | One outline"]))
        check(references.filter(\.isVisibleCandidate).count == 2 && references.allSatisfy { $0.decision == .unresolved }, "HNET screenshot shape requests discovery before reads")
        check(references.flatMap(\.lookupSpecs).isEmpty, "unseen screenshot key is not broadcast")
        let explicit = ScreenReferenceClassifier.classify(.init(lines: ["https://pm.barta.cm/issues/HNET-130"]))
        check(explicit.first?.lookupSpecs == [.issue(tracker: .ppm, key: "HNET-130")], "explicit URL never crosses instances")
        let originalConnections = TrackerDirectory.shared.connections
        let originalProjects = TrackerDirectory.shared.projects
        defer { TrackerDirectory.shared.replace(connections: originalConnections, projects: originalProjects, persist: false) }
        // A catalog can replace a key without changing its size.
        for key in ["HNET", "FRESH", "HNET"] {
            TrackerDirectory.shared.replace(connections: [connection], projects: found.filter { $0.key == key }, persist: false)
            let labels = ["HNET #22", "FRESH #22", "hnet #22", "HNET2 22", "FRESH 22.1"]
            let specs = labels.flatMap { ScreenReferenceClassifier.classify(.init(lines: [$0])).flatMap(\.lookupSpecs) }
            check(specs == [.issue(tracker: extra, key: "\(key)-22")], "project matcher must follow current keys and preserve boundaries")
        }
        let savedKeys = TrackerDirectory.shared.screenKeys
        for keys in [["TEAM1", "TEAM10"], ["TEAM1", "TEAM10", "TEAM+OLD"]] {
            let projects = keys.map { ProjectDescriptor(key: $0, name: "Team", aliases: [], tracker: extra) }
            TrackerDirectory.shared.replace(connections: [connection], projects: projects, persist: false)
            let input = ["TEAM1 24", "TEAM10 #25", "TEAM100 26", "UNKNOWN 27 TEAM1", "team1 28", "KEY 29",
                         "TEAM1 issue 30 TEAM10", "TEAM1 #31.8", "/tmp/TEAM10 issue 32"]
            let matches = input.flatMap { ScreenReferenceClassifier.classify(.init(lines: [$0])).flatMap(\.lookupSpecs) }
            check(matches == [.issue(tracker: extra, key: "TEAM1-24"), .issue(tracker: extra, key: "TEAM10-25")],
                  "only complete, known project words supply labels or scope")
            check(savedKeys?.names.contains("HNET") == true && savedKeys?.names.contains("TEAM1") == false,
                  "a refreshed directory changed an existing screen snapshot")
        }
        print("Screen project words preserved exact keys and earlier directory snapshots")
        let mixed = OCRContextInput(lines: ["FRESH-42", "HNET-130", "HNET issue 131", "HNET 132"])
        TrackerDirectory.shared.replace(connections: [connection], projects: found.filter { $0.key == "FRESH" }, persist: false)
        let batch = ExplorationReferenceBatch(ScreenReferenceClassifier.classify(mixed))
        check(batch.projects == ["HNET"] && batch.immediate.flatMap(\.lookupSpecs) == [.issue(tracker: extra, key: "FRESH-42")],
              "start verified keys only while the project catalog is pending")
        TrackerDirectory.shared.replace(connections: [connection], projects: found, persist: false)
        let refreshed = ScreenReferenceClassifier.classify(mixed)
        check(batch.remaining(after: refreshed).flatMap(\.lookupSpecs) == [
            .issue(tracker: extra, key: "HNET-130"), .issue(tracker: extra, key: "HNET-131"),
            .issue(tracker: extra, key: "HNET-132")
        ], "reclassify bare and labeled numbers exactly once after project discovery")
        check(ExplorationReferenceBatch(refreshed).projects.isEmpty, "no second pass on an entirely known tile")
        let discoveredReference = ["HNET-130", "HNET issue 131", "FRESH 42"].flatMap { ScreenReferenceClassifier.classify(.init(lines: [$0])) }
        check(discoveredReference.compactMap(\.spec) == [
            .issue(tracker: extra, key: "HNET-130"), .issue(tracker: extra, key: "HNET-131"), .issue(tracker: extra, key: "FRESH-42")
        ], "refreshed directory changes classification without restarting")
        check(ProjectDescriptor.selectable.contains { $0.key == "HNET" && $0.tracker == extra }, "new projects reach selector")
        let customURL = ScreenReferenceClassifier.classify(.init(lines: ["https://tickets.example/issues/HNET-130"]))
        check(customURL.first?.lookupSpecs == [.issue(tracker: extra, key: "HNET-130")], "custom URL stays on explicit instance")
        check(ScreenReferenceClassifier.classify(.init(lines: ["42"])).flatMap(\.lookupSpecs).isEmpty,
              "a selected custom instance never authorizes an unscoped number")
        TrackerDirectory.shared.replace(connections: [], projects: [], persist: false)
        check(ScreenReferenceClassifier.classify(.init(lines: ["ticket 42", "HNET-130"])).flatMap(\.lookupSpecs).isEmpty, "empty configuration never dispatches")
        TrackerDirectory.shared.replace(connections: TrackerConnection.defaults, projects: [], persist: false)
        check(ScreenReferenceClassifier.classify(.init(lines: ["ZZZ-1"])).flatMap(\.lookupSpecs).isEmpty,
              "an unknown project never broadcasts across configured instances")
        TrackerDirectory.shared.replace(connections: [.init(tracker: .ppm, endpoints: [])], projects: [], persist: false)
        check(TicketLine(key: "NUNCID-1", state: "open", title: "Fixture", source: "ppm").destinationURL == nil, "empty browser URL does not fall back to hardcoded host")
        let pathConnection = TrackerConnection(tracker: extra, endpoints: ["https://tickets.example:8443/team"])
        TrackerDirectory.shared.replace(connections: [pathConnection], projects: [], persist: false)
        check(ScreenReferenceClassifier.classify(.init(lines: ["https://tickets.example:8443/team/issues/HNET-130"])).flatMap(\.lookupSpecs) == [.issue(tracker: extra, key: "HNET-130")], "custom ports and path prefixes route explicitly")
        check(ScreenReferenceClassifier.classify(.init(lines: ["https://tickets.example:8443/team/p/HNET/HNET-130"])).flatMap(\.lookupSpecs) == [.issue(tracker: extra, key: "HNET-130")], "AEON links preserve custom ports and path prefixes")
        check(pathConnection.destination(key: "HNET-130") == "https://tickets.example:8443/team/p/HNET/HNET-130", "custom endpoint generates AEON links")
        check(pathConnection.destination(key: "A B/C-12?x#%") == "https://tickets.example:8443/team/p/A%20B%2FC/A%20B%2FC-12%3Fx%23%25", "project and canonical key are escaped as separate segments")
        check(pathConnection.destination(key: "invalid") == nil, "ticket destination needs a project in the key")
        failures.append(contentsOf: linkRemovalChecks())
        failures.append(contentsOf: endpointPersistenceChecks())
        failures.append(contentsOf: identicalRefreshChecks())

        TrackerDirectory.shared.replace(connections: TrackerConnection.defaults, projects: [], persist: false)
        let issue = Data(#"{"issue_key":"NUNCID-111","title":"Canonical redirect","status":"open"}"#.utf8)
        let mixedCaseIssue = Data(#"{"issue_key":"nUnCiD-111","title":"Canonical redirect","status":"open"}"#.utf8)
        let canonical = TicketResolver.issueLine(data: issue, tracker: .ppm, key: "GLINT-111")
        check(TicketResolver.issueLine(data: mixedCaseIssue, tracker: .ppm, key: "GLINT-111") == canonical,
              "mixed-case response must yield a canonical historical redirect")
        check(canonical?.key == "NUNCID-111" && canonical?.destination == "https://aeon.barta.cm/p/NUNCID/NUNCID-111", "resolver links use the canonical server key and project")
        check(TicketResolver.issueLine(data: issue, tracker: .ppm, key: "HNET-111") == nil, "canonical destination does not bypass response identity validation")
        let cached = TicketLine(key: "NUNCID-111", state: "open", title: "Cached", source: "ppm", destination: "https://pm.barta.cm/issues/NUNCID-111")
        check(cached.destinationURL?.absoluteString == "https://aeon.barta.cm/p/NUNCID/NUNCID-111", "cached destinations follow migrated settings")
        TrackerDirectory.shared.replace(connections: [TrackerConnection.defaults[0].makingPrimary(at: 1)], projects: [], persist: false)
        check(cached.destinationURL?.absoluteString == "https://pm.barta.cm/p/NUNCID/NUNCID-111", "cached destinations follow a primary change")
        TrackerDirectory.shared.replace(connections: [.init(tracker: .ppm, endpoints: [])], projects: [], persist: false)
        check(cached.destinationURL == nil, "cached destinations respect an empty browser configuration")
        let aliases = TrackerConnection(tracker: extra, endpoints: ["https://primary.example", "https://alias.example:443/team", "https://alias.example:443/team"])
        for duplicate in ["https://PRIMARY.example:443//", " https://ALIAS.example/team/// ", "https://alias.example:443/team"] {
            check(aliases.addingEndpoint(duplicate) == nil, "equivalent alias should keep Add disabled")
        }
        let international = TrackerConnection(tracker: extra, endpoints: ["https://xn--bcher-kva.example"])
        check(international.addingEndpoint("https://XN--BCHER-KVA.EXAMPLE:443/") == nil, "host case includes encoded domains")
        let encoded = TrackerConnection(tracker: extra, endpoints: ["https://alias.example/a%2Fb/"])
        for suffix in [":8443/a%2Fb", "/a/b", "/A%2Fb", "//a%2Fb", "/a%2Fb%2F"] {
            let distinct = "https://alias.example" + suffix
            check(encoded.addingEndpoint(distinct)?.endpoints == encoded.endpoints + [distinct],
                  "different browser destinations must stay available")
        }
        let aliasDirectory = TrackerDirectory(connections: [aliases], projects: [], persists: false)
        check(aliasDirectory.tracker(forBaseURL: "https://ALIAS.example/team") == extra, "matching aliases counts instances rather than endpoints and normalizes default ports")
        let sharedEndpoint = TrackerConnection(tracker: .ppm, endpoints: ["https://alias.example/team"])
        aliasDirectory.replace(connections: [aliases, sharedEndpoint], projects: [], persist: false)
        check(aliasDirectory.tracker(forBaseURL: "https://alias.example/team") == nil, "endpoint configured on two instances is ambiguous")
        TrackerDirectory.shared.replace(connections: [aliases, sharedEndpoint], projects: [], persist: false)
        for path in ["/p/HNET/HNET-130", "/issues/HNET-130"] {
            check(ScreenReferenceClassifier.classify(.init(lines: ["https://alias.example/team" + path])).flatMap(\.lookupSpecs).isEmpty, "ambiguous primary or alias never dispatches: \(path)")
        }
        var settings = TrackerSetup(connections: [aliases])
        settings.name = "ppm"
        settings.url = "  https://ALIAS.example/team/ "
        guard let draft = settings.newConnection, let address = draft.endpoints.first else {
            return failures + ["a deliberate shared address should still be allowed"]
        }
        check(settings.otherProfile(for: address, excluding: draft.tracker) == extra.rawValue
              && settings.otherProfile(for: address, excluding: extra) == nil,
              "only another profile should trigger the shared address warning")
        for distinct in ["https://alias.example:8443/team", "https://alias.example/Team", "https://alias.example/other", ""] {
            check(settings.otherProfile(for: distinct, excluding: .ppm) == nil, "distinct address warned as shared")
        }
        check(settings.connections == [aliases] && settings.add(), "only saving may change the draft list")
        check(settings.otherProfile(for: "https://alias.example:443/team", excluding: extra) == "ppm",
              "an existing alias must warn about a new primary")
        settings.remove(draft)
        check(settings.otherProfile(for: address, excluding: extra) == nil && settings.connections == [aliases],
              "removing the other profile must retire its warning without touching aliases")
        let encodedPrefix = TrackerConnection(tracker: extra, endpoints: ["https://tickets.example/team%20space/"])
        check(encodedPrefix.destination(key: "HNET-130") == "https://tickets.example/team%20space/p/HNET/HNET-130", "encoded endpoint path prefixes are not double escaped")
        return failures
    }

    private static func linkRemovalChecks() -> [String] {
        let a = "https://a.example", b = "https://b.example/team"
        let other = TrackerConnection(tracker: .pma, endpoints: [a])
        for (links, index, remaining, consequence) in [
            ([a, b], 0, [b], "open at \(b) instead"),
            ([a, b], 1, [a], "still open at \(a)"),
            ([a], 0, [], "no longer open in a browser")
        ] {
            let item = TrackerConnection(tracker: .ppm, endpoints: links)
            let initial = [other, item]
            let directory = TrackerDirectory(connections: initial, projects: [], persists: false)
            var setup = TrackerSetup(connections: initial)
            setup.endpointDrafts[item.id] = "unfinished"
            guard let request = TrackerSetup.Removal(item, target: .link(index), in: directory),
                  request.confirmation.message.hasPrefix(links[index] + "\n"), request.confirmation.message.contains(consequence),
                  TrackerSetup.Removal(item, target: .link(links.count), in: directory) == nil,
                  setup.connections == initial, directory.connections == initial else {
                return ["link removal did not preview the selected address safely"]
            }
            var profile = setup
            guard let whole = TrackerSetup.Removal(item, target: .profile, in: directory),
                  profile.confirm(whole, in: directory), profile.connections == [other],
                  profile.endpointDrafts[item.id] == nil, !profile.confirm(whole, in: directory) else {
                return ["profile removal must affect only the chosen profile once"]
            }
            var changed = setup
            changed.connections[1] = item.addingEndpoint("https://c.example")!
            let edited = changed.connections
            guard !changed.confirm(request, in: directory), changed.connections == edited, !changed.status.isEmpty else {
                return ["link removal overwrote a profile edit"]
            }
            guard setup.confirm(request, in: directory), !setup.confirm(request, in: directory),
                  setup.connections == [other, TrackerConnection(tracker: .ppm, endpoints: remaining)],
                  setup.endpointDrafts[item.id] == "unfinished", directory.connections == initial else {
                return ["link confirmation removed the wrong address or changed a draft"]
            }
            var clears = 0
            setup.apply(to: directory) { clears += 1 }
            guard directory.connections == setup.connections, clears == 1 else { return ["link removal did not save once"] }
            directory.replace(connections: initial, projects: [])
            setup = TrackerSetup(connections: initial)
            guard !setup.confirm(request, in: directory), !setup.confirm(whole, in: directory), setup.connections == initial else {
                return ["an older confirmation survived removal and re-addition"]
            }
        }
        return []
    }

    private static func identicalRefreshChecks() -> [String] {
        let suite = "nuncid.refresh-checks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = "trackerProjectsV1"
        let active = TrackerConnection.defaults
        let first = ProjectDescriptor(key: "MOON", name: "Fixture", aliases: ["luna"], tracker: .ppm)
        let second = ProjectDescriptor(key: "STAR", name: "Fixture", aliases: [], tracker: .pma)
        let list = [first, second]
        let injected = TrackerDirectory(connections: active, projects: list, defaults: defaults)
        func stored() -> [ProjectDescriptor]? {
            defaults.data(forKey: storage).flatMap { try? JSONDecoder().decode([ProjectDescriptor].self, from: $0) }
        }
        guard injected.commit(projects: list, ifConnections: active), stored() == list else {
            return ["identical initial refresh skipped the first save"]
        }
        // A valid but noncanonical representation exposes even a redundant
        // encode of the same records, independent of JSON field order.
        guard var original = defaults.data(forKey: storage) else { return ["missing catalog fixture"] }
        original.append(10)
        defaults.set(original, forKey: storage)
        let directory = TrackerDirectory(connections: active, defaults: defaults)
        _ = directory.projectIndex
        for _ in 0..<20 {
            guard directory.commit(projects: list, ifConnections: active),
                  defaults.data(forKey: storage) == original else { return ["rewrote unchanged projects"] }
        }
#if DEBUG
        guard directory.hasPreparedProjectIndex else { return ["discarded an unchanged search index"] }
#endif
        defaults.set(Data([0]), forKey: storage)
        guard !directory.commit(projects: list, ifConnections: []), stored() == nil,
              directory.commit(projects: list, ifConnections: active), stored() == list else {
            return ["only a current refresh may repair corrupt storage"]
        }
        defaults.removeObject(forKey: storage)
        guard directory.commit(projects: list, ifConnections: active), stored() == list else {
            return ["an identical refresh must repair missing storage"]
        }
        let renamed = ProjectDescriptor(key: "MOON", name: "Renamed", aliases: first.aliases, tracker: .ppm)
        let alias = ProjectDescriptor(key: "MOON", name: renamed.name, aliases: ["orbit"], tracker: .ppm)
        let moved = ProjectDescriptor(key: "MOON", name: alias.name, aliases: alias.aliases, tracker: .pma)
        for changed in [[second, first], [second, renamed], [second, alias], [second, moved]] {
            guard directory.commit(projects: changed, ifConnections: active), stored() == changed,
                  directory.projects == changed else { return ["dropped changed project data"] }
#if DEBUG
            guard !directory.hasPreparedProjectIndex else { return ["kept stale project terms"] }
#endif
            _ = directory.projectIndex
        }
        guard directory.projectIndex.bestMatch(for: "orbit") == moved, directory.routes(for: "MOON") == [.pma] else {
            return ["changed ownership or alias was not indexed"]
        }
        let only = [active[0]]
        TrackerSetup(connections: only).apply(to: directory) {}
        guard directory.projects.isEmpty, stored() == [], TrackerDirectory(defaults: defaults).projects.isEmpty else {
            return ["removed profiles persisted after a settings edit"]
        }
        defaults.set(original, forKey: storage)
        let filtered = TrackerDirectory(defaults: defaults)
        guard filtered.projects == [first], filtered.commit(projects: [first], ifConnections: only),
              stored() == [first] else { return ["cached bytes include a removed profile"] }
        return []
    }

    private static func endpointPersistenceChecks() -> [String] {
        var failures: [String] = []
        func check(_ value: Bool, _ name: String) { if !value { failures.append(name) } }
        let domain = "nuncid.endpoint-checks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let fresh = TrackerDirectory(projects: [], defaults: defaults)
        let current = ProjectDescriptor(key: "NUNCID", name: "Synthetic fixture", aliases: [], tracker: .ppm)
        check(fresh.commit(projects: [current], ifConnections: fresh.connections), "commit discovered projects")
        let reloaded = TrackerDirectory(defaults: defaults)
        check(reloaded.routes(for: "glint") == [.ppm] && reloaded.projects == [current],
              "reloading restores the route index and historical alias")
        check(reloaded.commit(projects: [], ifConnections: reloaded.connections) && reloaded.routes(for: "NUNCID").isEmpty,
              "a successful empty catalog removes earlier verified routes")
        check(fresh.connections == TrackerConnection.defaults, "fresh install has both new primaries and legacy aliases")
        check(fresh.connections.map { $0.destination(key: "NUNCID-111") } == [
            "https://aeon.barta.cm/p/NUNCID/NUNCID-111", "https://pm.augmentoring.com/p/NUNCID/NUNCID-111"
        ], "PPM and PMA defaults generate direct AEON links")
        check(TrackerDirectory(projects: [], defaults: defaults).connections == fresh.connections, "fresh defaults survive a relaunch")
        defaults.removePersistentDomain(forName: domain)

        let legacy = Data(#"[{"tracker":"ppm","webURL":"https://pm.barta.cm"},{"tracker":"pma","webURL":"https://paimos.agm.ng"},{"tracker":"custom","webURL":"https://custom.example/team/"},{"tracker":"empty","webURL":""},{"tracker":"almost","webURL":"https://pm.barta.cm/"}]"#.utf8)
        defaults.set(legacy, forKey: "trackerConnectionsV1")
        let migrated = TrackerDirectory(projects: [], defaults: defaults)
        check(Array(migrated.connections.prefix(2)) == TrackerConnection.defaults, "both saved old defaults migrate to new primaries plus aliases")
        check(migrated.connections[2].endpoints == ["https://custom.example/team/"] && migrated.connections[3].endpoints.isEmpty
            && migrated.connections[4].endpoints == ["https://pm.barta.cm/"], "migration leaves custom and empty URLs untouched")
        check(defaults.data(forKey: "trackerConnectionsV1") == legacy, "migration preserves original V1 bytes for rollback")
        check(defaults.bool(forKey: "trackerEndpointsMigratedV1"), "successful migration records its one-time marker")
        check(TrackerDirectory(projects: [], defaults: defaults).connections == migrated.connections, "migration is idempotent on relaunch")

        let exactDomain = "nuncid.endpoint-exact-checks.\(UUID().uuidString)"
        let exactDefaults = UserDefaults(suiteName: exactDomain)!
        defer { exactDefaults.removePersistentDomain(forName: exactDomain) }
        exactDefaults.set(Data(#"[{"tracker":"ppm","webURL":"https://pm.barta.cm/"},{"tracker":"pma","webURL":""}]"#.utf8), forKey: "trackerConnectionsV1")
        let exact = TrackerDirectory(projects: [], defaults: exactDefaults)
        check(exact.connections.map(\.endpoints) == [["https://pm.barta.cm/"], []], "known profiles keep nonexact old URLs and intentionally empty browser settings")
        exactDefaults.removePersistentDomain(forName: exactDomain)
        exactDefaults.set(Data(#"[{"tracker":"ppm","webURL":"https://custom.example/team"},{"tracker":"pma","webURL":"https://custom-pma.example"}]"#.utf8), forKey: "trackerConnectionsV1")
        check(TrackerDirectory(projects: [], defaults: exactDefaults).connections.map(\.endpoints) == [["https://custom.example/team"], ["https://custom-pma.example"]], "custom PPM and PMA URLs are never replaced by defaults")
        exactDefaults.removePersistentDomain(forName: exactDomain)
        exactDefaults.set(Data("[]".utf8), forKey: "trackerConnectionsV1")
        check(TrackerDirectory(projects: [], defaults: exactDefaults).connections.isEmpty, "intentionally empty instance lists remain empty after migration")

        let restoredOld = TrackerConnection(tracker: .ppm, endpoints: ["https://pm.barta.cm"])
        migrated.replace(connections: [restoredOld], projects: [])
        check(TrackerDirectory(projects: [], defaults: defaults).connections == [restoredOld], "an old host chosen after migration is never migrated again")
        defaults.removeObject(forKey: "trackerConnectionsV2")
        check(TrackerDirectory(projects: [], defaults: defaults).connections.first == restoredOld, "one-time marker also prevents re-migration of V1")

        let base = TrackerConnection(tracker: .ppm, endpoints: ["https://first.example"])
        let added = base.addingEndpoint(" https://second.example/ ")!.addingEndpoint("https://third.example")!
        check(added.endpoints.count == 3 && added.tracker == base.tracker, "add multiple endpoints without replacing the profile")
        check(added.addingEndpoint("https://second.example") == nil, "duplicate endpoint addition rejected")
        let primary = added.makingPrimary(at: 2)
        let removed = primary.removingEndpoint(at: 1)
        check(removed.endpoints == ["https://third.example", "https://second.example"], "make primary and remove preserve ordered aliases")
        let project = ProjectDescriptor(key: "NUNCID", name: "Nuncid", aliases: [], tracker: .ppm)
        migrated.replace(connections: [removed], projects: [project])
        let relaunched = TrackerDirectory(defaults: defaults)
        check(relaunched.connections == [removed] && relaunched.projects == [project], "endpoint edits and the existing profile catalog survive relaunch")
        check(relaunched.tracker(forHost: "second.example") == .ppm && relaunched.tracker(forHost: "first.example") == nil, "only remaining aliases recognize links after relaunch")
        let empty = removed.removingEndpoint(at: 0).removingEndpoint(at: 0)
        relaunched.replace(connections: [empty], projects: [project])
        check(TrackerDirectory(defaults: defaults).connections == [empty] && empty.destination(key: "NUNCID-111") == nil, "removing the last endpoint retains the instance across relaunch")
        check((try? JSONDecoder().decode(TrackerConnection.self, from: JSONEncoder().encode(removed))) == removed, "multiple endpoints roundtrip in the new format")

        defaults.removePersistentDomain(forName: domain)
        // Preserve unreadable settings even when a rollback profile exists.
        defaults.set(false, forKey: "trackerConnectionsV1")
        let incompatible = TrackerDirectory(defaults: defaults)
        check(incompatible.connections.isEmpty && defaults.object(forKey: "trackerConnectionsV1") as? Bool == false
            && defaults.object(forKey: "trackerConnectionsV2") == nil && defaults.object(forKey: "trackerEndpointsMigratedV1") == nil,
            "incompatible legacy settings must not activate or save default profiles")

        defaults.removePersistentDomain(forName: domain)
        defaults.set(legacy, forKey: "trackerConnectionsV1")
        defaults.set("unreadable", forKey: "trackerConnectionsV2")
        defaults.set(try? JSONEncoder().encode([current]), forKey: "trackerProjectsV1")
        defaults.set(true, forKey: "trackerEndpointsMigratedV1")
        let blocked = TrackerDirectory(defaults: defaults)
        check(blocked.connections.isEmpty && blocked.projects.isEmpty && blocked.routes(for: current.key).isEmpty
            && blocked.manualRoute(for: current.key) == .unavailable && blocked.tracker(forBaseURL: "https://custom.example/team") == nil
            && defaults.object(forKey: "trackerConnectionsV2") as? String == "unreadable"
            && defaults.data(forKey: "trackerConnectionsV1") == legacy && defaults.bool(forKey: "trackerEndpointsMigratedV1"),
            "incompatible current settings must not reactivate a rollback profile")
        defaults.set(try? JSONEncoder().encode([base]), forKey: "trackerConnectionsV2")
        let repaired = TrackerDirectory(defaults: defaults)
        check(repaired.connections == [base] && repaired.manualRoute(for: current.key) == .direct(.ppm),
              "a repaired current configuration must still take precedence over a rollback profile")
        defaults.set(Data("[]".utf8), forKey: "trackerConnectionsV2")
        check(TrackerDirectory(defaults: defaults).connections.isEmpty, "an empty current list must override legacy profiles")
        if failures.isEmpty { print("Unreadable tracker settings stayed intact and blocked fallback until repair") }

        defaults.removePersistentDomain(forName: domain)
        let invalid = Data("undecodable settings".utf8)
        defaults.set(invalid, forKey: "trackerConnectionsV1")
        check(TrackerDirectory(projects: [], defaults: defaults).connections.isEmpty
            && defaults.data(forKey: "trackerConnectionsV1") == invalid
            && defaults.data(forKey: "trackerConnectionsV2") == nil
            && !defaults.bool(forKey: "trackerEndpointsMigratedV1"), "failed decoding retains saved data and permits a later migration retry")
        defaults.set(invalid, forKey: "trackerConnectionsV2")
        check(TrackerDirectory(projects: [], defaults: defaults).connections.isEmpty
            && defaults.data(forKey: "trackerConnectionsV2") == invalid, "undecodable V2 settings are preserved without enabling defaults")
        return failures
    }
}

private actor DirectoryReadFixture {
    var calls: [Tracker: Int] = [:]
    var fails = false
    var active = 0
    var peak = 0
    var failingTrackers = Set<Tracker>()
    // Tests can opt into a controllable gate instead of the simulated delay.
    private var held: Bool?
    func hold(_ value: Bool) { held = value }
    private var replies: [Tracker: Data] = [:]
    func respond(_ json: String, for tracker: Tracker) { replies[tracker] = Data(json.utf8) }
    func setFailure() { fails = true }
    func setFailure(for tracker: Tracker) { failingTrackers.insert(tracker) }
    func read(_ tracker: Tracker) async -> Data? {
        calls[tracker, default: 0] += 1
        if let reply = replies[tracker] { return reply }
        active += 1; peak = max(peak, active)
        defer { active -= 1 }
        if held != nil {
            while held == true && !Task.isCancelled { await Task.yield() }
        } else {
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        return fails || failingTrackers.contains(tracker) ? nil : Data(#"[{"id":1,"key":"HNET","name":"Home network","status":"active"},{"key":"NONAME","name":null}]"#.utf8)
    }
}

enum TrackerDiscoveryChecks {
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ContinuousClock.now
        var now: ContinuousClock.Instant { lock.withLock { value } }
        func advance(_ seconds: Int) { lock.withLock { value += .seconds(seconds) } }
    }

    private static func checkFreshness() async -> [String] {
        let clock = TestClock()
        let profiles = [TrackerConnection.defaults[0]]
        let directory = TrackerDirectory(connections: profiles, projects: [], persists: false)
        let reads = DirectoryReadFixture()
        await reads.respond("[]", for: .ppm)
        let discovery = TrackerDiscovery(directory: directory, now: { clock.now }) { await reads.read($0) }
        _ = await discovery.refresh()
        clock.advance(29)
        for _ in 0..<100 { await discovery.refreshUnknownProjects(["LATER"]) }
        guard await reads.calls[.ppm] == 1 else { return ["unknown tiles reread a fresh list"] }
        clock.advance(270)
        await discovery.refreshUnknownProjects(["LATER"])
        _ = await discovery.refresh()
        guard await reads.calls[.ppm] == 1 else { return ["successful list or miss expired early"] }
        clock.advance(1)
        await reads.respond(#"[{"key":"LATER"}]"#, for: .ppm)
        await discovery.refreshUnknownProjects(["LATER"])
        guard await reads.calls[.ppm] == 2, directory.routes(for: "LATER") == [.ppm] else {
            return ["a later hit extended the original five-minute miss"]
        }

        await reads.respond("{}", for: .ppm)
        let failed = await discovery.refresh(force: true)
        clock.advance(29)
        let cached = await discovery.refresh()
        guard failed == cached, cached.contains("Invalid project list"), await reads.calls[.ppm] == 3,
              directory.routes(for: "LATER") == [.ppm] else { return ["explicit refresh, failure status or offline list lost"] }
        await reads.respond(#"[{"key":"BACK"}]"#, for: .ppm)
        clock.advance(1)
        guard await reads.calls[.ppm] == 3 else { return ["discovery retried without demand"] }
        _ = await discovery.refresh()
        guard await reads.calls[.ppm] == 4, directory.routes(for: "BACK") == [.ppm] else {
            return ["ordinary demand could not recover after 30 seconds"]
        }

        // Fill to the cap, touch the oldest key, then overflow by one.
        for i in 0..<TrackerDiscovery.missLimit { await discovery.refreshUnknownProjects(["TEST" + String(i)]) }
        await discovery.refreshUnknownProjects(["TEST0"])
        await discovery.refreshUnknownProjects(["EXTRA"])
        clock.advance(30)
        await discovery.refreshUnknownProjects(["TEST0"])
        guard await reads.calls[.ppm] == 4 else { return ["recently used miss was evicted"] }
        await discovery.refreshUnknownProjects(["TEST1"])
        guard await reads.calls[.ppm] == 5 else { return ["oldest unused miss survived overflow"] }
        _ = await discovery.refresh(force: true)
        clock.advance(30)
        await discovery.refreshUnknownProjects(["TEST0"])
        guard await reads.calls[.ppm] == 7 else { return ["Refresh Projects retained an old miss"] }

        // Switch away and back during an actual read. Equal names and
        // endpoints are insufficient to accept the old response.
        let race = TrackerDiscovery(directory: directory) { _ in
            directory.replace(connections: [], projects: [], persist: false)
            directory.replace(connections: profiles, projects: [], persist: false)
            return Data(#"[{"key":"SUPERSEDED"}]"#.utf8)
        }
        let discarded = await race.refresh()
        guard discarded.contains("Instances changed"), directory.projects.isEmpty else {
            return ["an old project list committed after switching away and back"]
        }
        let removal = TrackerDiscovery(directory: directory) { _ in
            directory.replace(connections: [], projects: [], persist: false)
            return nil
        }
        guard await removal.refresh().hasPrefix("Profile removed.") else { return ["removed profile looked like a read failure"] }
        directory.replace(connections: profiles, projects: [], persist: false)
        await reads.respond(#"[{"key":"TEST0"}]"#, for: .ppm)
        await discovery.refreshUnknownProjects(["TEST0"])
        guard await reads.calls[.ppm] == 8, directory.routes(for: "TEST0") == [.ppm] else {
            return ["miss or cooldown crossed a configuration revision"]
        }
        return []
    }

    private static func checkPartialOrder() async -> [String] {
        // Each profile supplies an equal prefix match and a shared key.
        // Exercise every nonempty proper subset of failures in each order.
        let trackers: [Tracker] = [.ppm, .pma, Tracker(rawValue: "extra")!]
        let keys = ["ATLAS", "BRAVO", "CHARM"]
        let replies = Dictionary(uniqueKeysWithValues: zip(trackers, keys).map { tracker, key in
            (tracker, Data(#"[{"key":"SHARED"},{"key":"\#(key)","name":"Studio"}]"#.utf8))
        })
        let orders = [[0, 1], [1, 0], [0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        var checks = 0
        for order in orders {
            let peers = order.map { trackers[$0] }
            let profiles = peers.map { TrackerConnection(tracker: $0, endpoints: []) }
            let directory = TrackerDirectory(connections: profiles, projects: [], persists: false)
            let initial = TrackerDiscovery(directory: directory) { replies[$0] }
            _ = await initial.refresh(force: true)
            let rows = directory.projects
            guard let preview = directory.preview(for: "stu", current: "DISTINCT"),
                  preview.key == keys[order[0]], preview.owners == [peers[0]], preview.canApplyAutomatically else {
                return ["missing initial tied suggestion"]
            }
            for mask in 1..<((1 << peers.count) - 1) {
                let failed = Set(peers.indices.filter { mask & (1 << $0) != 0 }.map { peers[$0] })
                for failure in 0..<4 {
                    let partial = TrackerDiscovery(directory: directory) { tracker in
                        guard failed.contains(tracker) else { return replies[tracker] }
                        switch failure {
                        case 0: return nil
                        case 1: return Data(#"[{"name":"incomplete"}]"#.utf8)
                        case 2: return Data(#"[{"key":"unsupported-key"}]"#.utf8)
                        default: throw TicketResolver.ReadFailure.oversized
                        }
                    }
                    let summary = await partial.refresh(force: true)
                    let after = directory.projects
                    guard summary.contains("\(peers.count - failed.count) of \(peers.count) profiles refreshed"),
                          after == rows, directory.routes(for: "SHARED") == peers,
                          directory.preview(for: preview.query, current: preview.current) == preview else {
                        return ["partial refresh changed order or suggestion at case \(checks)"]
                    }
                    for (index, row) in rows.enumerated() {
                        for step in [-1, 1] {
                            guard ProjectMatcher.cycle(step, projects: after, current: row.key, tracker: row.tracker)
                                == rows[(index + step + rows.count) % rows.count] else {
                                return ["partial refresh moved a project arrow at case \(checks)"]
                            }
                        }
                    }
                    checks += 1
                }
            }
            let clearing = TrackerDiscovery(directory: directory) { $0 == peers[0] ? Data("[]".utf8) : replies[$0] }
            _ = await clearing.refresh(force: true)
            let old = TrackerDirectory.IssueAccess(.manual, directory: directory, preview: preview)
            guard !preview.isCurrent(in: directory), directory.routes(for: preview.key).isEmpty,
                  !old.permits(.issue(tracker: peers[0], key: "\(preview.key)-53")) else {
                return ["a real project removal retained the previous suggestion"]
            }
        }
        guard checks == 160 else { return ["missing partial refresh cases"] }
        print("Partial refresh kept tied suggestions and arrows in profile order across 160 cases")
        return []
    }

    private static func checkCatalogRecovery() async -> [String] {
        let domain = "nuncid.catalog-checks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let directory = TrackerDirectory(defaults: defaults)
        let saved = ProjectDescriptor(key: "SAVED", name: "Cached project", aliases: [], tracker: .ppm)
        directory.replace(connections: TrackerConnection.defaults, projects: [saved])
        let replies = DirectoryReadFixture()
        await replies.respond(#"[{"key":"PARTIAL"},{"name":"private fixture"}]"#, for: .ppm)
        await replies.respond(#"[{"key":"FRESH"}]"#, for: .pma)
        let clock = TestClock()
        let discovery = TrackerDiscovery(directory: directory, now: { clock.now }) { await replies.read($0) }
        await discovery.refreshUnknownProjects(["LATER"])
        let summary = await discovery.refresh()
        let reopened = TrackerDirectory(defaults: defaults)
        guard summary.contains("Invalid project list from ppm."), !summary.contains("private fixture"),
              await replies.calls[.ppm] == 1, reopened.routes(for: "SAVED") == [.ppm],
              reopened.routes(for: "PARTIAL").isEmpty, reopened.routes(for: "FRESH") == [.pma] else {
            return ["a broken profile retains its saved routes and failure status while healthy profiles update"]
        }
        await replies.respond(#"[{"key":"LATER"}]"#, for: .ppm)
        // The global 30-second limit has passed. A false authoritative miss would suppress this read for five minutes.
        clock.advance(31)
        await discovery.refreshUnknownProjects(["LATER"])
        let recovered = await discovery.refresh()
        guard recovered.contains("2 of 2 profiles refreshed"), directory.routes(for: "LATER") == [.ppm],
              directory.routes(for: "SAVED").isEmpty else { return ["bad catalogs must not cache unknown projects as misses"] }
        await replies.respond(#"[{"key":"unsupported-key"}]"#, for: .ppm)
        let unsupported = await discovery.refresh(force: true)
        guard unsupported.contains("No supported project keys in ppm."), directory.routes(for: "LATER") == [.ppm] else {
            return ["an unsupported list must keep the last usable catalog"]
        }
        await replies.respond("[]", for: .ppm)
        _ = await discovery.refresh(force: true)
        let cleared = TrackerDirectory(defaults: defaults)
        guard cleared.routes(for: "LATER").isEmpty, cleared.routes(for: "FRESH") == [.pma] else {
            return ["an explicit empty response clears only that profile across relaunch"]
        }
        directory.replace(connections: [], projects: [])
        let disabled = await discovery.refresh()
        guard disabled == "No profiles selected.", directory.projects.isEmpty else {
            return ["a cached status must not outlive the selected profiles"]
        }
        return []
    }

    private static func checkQueuedReads() -> [String] {
        let profiles = [TrackerConnection.defaults[0]]
        let directory = TrackerDirectory(connections: profiles, projects: [], persists: false)
        func request(_ tracker: Tracker) -> TicketResolver.PaimosRead {
            .projects(tracker, directory: directory, revision: directory.configuration.revision)
        }
        let queued = request(.ppm)
        var launches = 0
        func start(_ request: TicketResolver.PaimosRead) -> Bool {
            request.performIfAllowed {
                // Both launch paths must allow ordinary directory reads.
                if directory.connections == profiles { launches += 1 }
            }
        }
        let access = TrackerDirectory.IssueAccess(.manual, directory: directory)
        let issue = TicketResolver.PaimosRead.issue(.ppm, key: "SAMPLE-1", access: access)
        guard queued.arguments == ["--instance", "ppm", "--json", "project", "list", "--all"],
              issue.arguments == ["--instance", "ppm", "--json", "issue", "get", "SAMPLE-1"] else {
            return ["read command does not match the authorized request"]
        }
        guard start(issue), start(queued), launches == 2 else { return ["current requests could not start"] }
        launches = 0
        directory.replace(connections: [], projects: [], persist: false)
        guard !start(queued) else { return ["removed profile launched a pending project read"] }
        directory.replace(connections: profiles, projects: [], persist: false)
        guard !start(queued), !start(issue), !start(request(.pma)), launches == 0,
              start(request(.ppm)), launches == 1 else { return ["stale or disabled project request after re-adding a profile"] }
        return []
    }

    private static func checkReadBudget() async -> [String] {
        let profiles = (1...9).map { TrackerConnection(tracker: Tracker(rawValue: "source\($0)")!, endpoints: []) }
        let directory = TrackerDirectory(connections: profiles, projects: [], persists: false)
        let reads = DirectoryReadFixture()
        await reads.hold(true)
        let discovery = TrackerDiscovery(directory: directory) { await reads.read($0) }
        let old = Task { await discovery.refresh(force: true) }
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if await reads.active == 3, await TrackerDiscovery.projectBudget.queuedForTesting == 6 { break }
            await Task.yield()
        }
        let peak = await reads.peak
        let waiting = await TrackerDiscovery.projectBudget.queuedForTesting
        let replacement = TrackerConnection.defaults[0]
        directory.replace(connections: [replacement], projects: [], persist: false)
        let fresh = Task { await discovery.refresh(force: true) }
        // Superseding a configuration retires its readers. The new
        // profile can start without the fixture releasing the old ones.
        let expiry = ContinuousClock.now + .seconds(1)
        while await reads.calls[replacement.tracker] == nil && ContinuousClock.now < expiry { await Task.yield() }
        let started = await reads.calls[replacement.tracker] == 1
        await reads.hold(false)
        _ = await old.value
        _ = await fresh.value
        guard peak == 3, waiting == 6, started, await reads.calls.count == 4,
              await reads.peak == 3, directory.routes(for: "HNET") == [replacement.tracker] else {
            return ["bounded project refresh held a new profile or launched obsolete work"]
        }
        // All nine still finish and retain configuration order without a change.
        directory.replace(connections: profiles, projects: [], persist: false)
        _ = await discovery.refresh(force: true)
        guard await reads.peak == 3, directory.routes(for: "HNET") == profiles.map(\.tracker) else {
            return ["bounded project refresh lost owners or exceeded three active lists"]
        }
        print("Three project readers served nine profiles and retired a superseded queue")
        return []
    }

    static func run() async -> [String] {
        var failures = await checkReadBudget()
        failures += await checkCatalogRecovery()
        failures += await checkPartialOrder()
        failures += checkQueuedReads()
        failures += await checkFreshness()
        let connection = TrackerConnection.defaults[0]
        let directory = TrackerDirectory(connections: [connection], projects: [], persists: false)
        let reads = DirectoryReadFixture()
        let discovery = TrackerDiscovery(directory: directory, read: { await reads.read($0) })
        let cancelledWaiter = Task { await discovery.refresh(force: true) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        cancelledWaiter.cancel()
        _ = await discovery.refresh(force: true)
        _ = await cancelledWaiter.value
        if await reads.calls[.ppm] != 1 || directory.routes(for: "HNET") != [.ppm] {
            failures.append("shared discovery survives caller cancellation and coalesces reads")
        }
        if !directory.projects.contains(where: { $0.key == "NONAME" && $0.name == "NONAME" }) {
            failures.append("one nameless row must not discard the catalog")
        }
        await discovery.refreshUnknownProjects(["MISSING"])
        let callsAfterMiss = await reads.calls[.ppm]
        await discovery.refreshUnknownProjects(["MISSING"])
        await discovery.refreshUnknownProjects(["ANOTHER"])
        if await reads.calls[.ppm] != callsAfterMiss { failures.append("unknown refresh miss and throttle are bounded") }
        await reads.setFailure()
        _ = await discovery.refresh(force: true)
        if directory.routes(for: "HNET") != [.ppm] { failures.append("offline refresh retains known routes") }

        let oversized = TrackerDiscovery(directory: directory, read: { _ in throw TicketResolver.ReadFailure.oversized })
        let report = await oversized.refresh(force: true)
        if !report.contains("too large") || report.contains("sign-in") || directory.routes(for: "HNET") != [.ppm] {
            failures.append("oversized project list must explain the failure and preserve the previous catalog")
        }

        let replacement = TrackerConnection(tracker: Tracker(rawValue: "extra")!, endpoints: [])
        let racingReads = DirectoryReadFixture()
        let racing = TrackerDiscovery(directory: directory, read: { await racingReads.read($0) })
        let oldRefresh = Task { await racing.refresh(force: true) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        directory.replace(connections: [replacement], projects: [], persist: false)
        _ = await racing.refresh(force: true)
        _ = await oldRefresh.value
        if directory.connections != [replacement] || directory.routes(for: "HNET") != [replacement.tracker] {
            failures.append("settings changes queue a refresh without reviving removed instances")
        }
        let parallelConnections = TrackerConnection.defaults + [replacement]
        let parallelDirectory = TrackerDirectory(connections: parallelConnections, projects: [], persists: false)
        let parallelReads = DirectoryReadFixture()
        let parallel = TrackerDiscovery(directory: parallelDirectory, read: { await parallelReads.read($0) })
        _ = await parallel.refresh(force: true)
        if await parallelReads.peak != 3 || parallelDirectory.routes(for: "HNET") != parallelConnections.map(\.tracker) {
            failures.append("three configured instances discover projects concurrently and retain every owner")
        }
        await parallelReads.setFailure(for: .pma)
        let summary = await parallel.refresh(force: true)
        if !summary.contains("Could not read pma.") || parallelDirectory.routes(for: "HNET") != parallelConnections.map(\.tracker) {
            failures.append("concurrent partial failure preserves the failed instance's offline catalog")
        }
        return failures
    }
}
