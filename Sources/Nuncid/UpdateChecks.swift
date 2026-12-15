import Combine
import Foundation
import Sparkle

@MainActor enum UpdateChecks {
    static func run() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        let installed = ReleaseIdentity(rawVersion: "260919094934.0.0", scheme: .calendarV2, sequence: 32)!
        let version = "260919120000.0.0"
        let url = URL(string: "https://github.com/markus-barta/nuncid/releases/download/v\(version)/Nuncid-\(version).zip")!
        let description = """
        <!-- nuncid-release-metadata
        version-scheme: inspr-calendar-v2
        version: \(version)
        release-channel: stable
        release-sequence: 33
        -->
        """
        func accepts(_ body: String?, _ candidate: String = version, _ download: URL? = url) -> Bool {
            SignedUpdatePolicy.identity(description: body, displayVersion: candidate, url: download, installed: installed) != nil
        }
        expect(accepts(description), "signed feed release identity accepts a later calendar release")
        let modern = description.replacingOccurrences(of: "inspr-calendar-v2", with: "inspr-calver-3")
        expect(accepts(modern), "CalVer2 to CalVer3 accepts later canonical version")
        expect(!accepts(modern.replacingOccurrences(of: "sequence: 33", with: "sequence: 32")), "conflicting sequence fails closed")
        expect(!accepts(nil), "missing release scheme fails closed")
        expect(!accepts(description.replacingOccurrences(of: "inspr-calendar-v2", with: "unknown")), "unknown scheme fails closed")
        expect(!accepts(description.replacingOccurrences(of: "33", with: "31")), "release sequence downgrade rejected")
        expect(!accepts(description, "5.0.0"), "display identity mismatch rejected")
        let archive = url.absoluteString
        let invalidArchives = [
            archive.replacingOccurrences(of: "https://", with: "http://"),
            archive.replacingOccurrences(of: "github.com", with: "example.org"),
            archive.replacingOccurrences(of: "github.com", with: "github.com:443"),
            archive.replacingOccurrences(of: "github.com", with: "guest@github.com"),
            archive.replacingOccurrences(of: "/markus-barta/", with: "/other/"),
            archive.replacingOccurrences(of: "/nuncid/", with: "/other/"),
            archive.replacingOccurrences(of: "Nuncid-", with: "Other-"),
            archive + "?replacement=true", archive + "#section"
        ]
        for address in invalidArchives {
            expect(!accepts(description, version, URL(string: address)), "noncanonical archive rejected: " + address)
        }
        expect(!accepts(description, version, nil), "missing archive rejected")
        expect(!accepts(description.replacingOccurrences(of: version, with: installed.rawVersion), installed.rawVersion), "same version rejected")
        expect(!accepts(description + "\n" + description), "ambiguous metadata rejected")

        let suite = "Nuncid.UpdateChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("preserved", forKey: "unrelated.preference")
        let driver = AppUpdater(startingUpdater: false, defaults: defaults)
        expect(driver.automaticallyDownloads, "automatic downloads default on")
        expect(driver.cadence == .daily && driver.cadence.interval == 86_400, "update checks default to once a day")
        expect(UpdateCheckCadence.weekly.interval == 604_800 && UpdateCheckCadence.hourly.interval == 3_600 && UpdateCheckCadence.developing.interval == 300, "week, hour, and testing intervals")
        expect(UpdateSchedule.visible(developerMode: false) == [.weekly, .daily], "public schedule is week and day")
        expect(UpdateSchedule.visible(developerMode: true) == [.weekly, .daily, .hourly, .developing], "developer schedule adds the testing intervals")
        expect(UpdateSchedule.afterDisablingDeveloper(.developing) == .daily && UpdateSchedule.afterDisablingDeveloper(.hourly) == .daily && UpdateSchedule.afterDisablingDeveloper(.weekly) == .weekly, "leaving developer mode restores a public interval")
        defaults.set(true, forKey: DeveloperMode.key)
        defaults.set(UpdateCheckCadence.developing.rawValue, forKey: UpdateCheckCadence.storageKey)
        expect(AppUpdater(startingUpdater: false, defaults: defaults).cadence == .developing, "developer mode keeps a 5-minute schedule")
        let closed = AppUpdater(startingUpdater: false, defaults: defaults)
        closed.developerMode = false
        expect(closed.cadence == .daily && !DeveloperMode.enabled(defaults: defaults), "turning developer mode off returns to every day")
        expect(DeveloperLogPolicy.decision(token: "722", reason: "Repository needed", used: false) == "722 · dropped · Repository needed", "decision log names the id and reason")
        func failure(_ text: String, signalled: Bool = false, timedOut: Bool = false) -> LookupFailure {
            LookupFailure(tool: .gh, status: 1, signalled: signalled, timedOut: timedOut, stderr: Data(text.utf8))
        }
        let marker = "private-fixture-marker"
        for (text, reason) in [("HTTP 401", LookupFailure.Reason.signIn), ("HTTP 403", .denied),
                               ("HTTP 404", .missing), ("HTTP 403 rate limit", .rateLimit),
                               ("GraphQL: Could not resolve to a PullRequest with the number of 1", .missing),
                               ("GraphQL: Could not resolve to a Repository with the name fixture", .missing),
                               ("could not resolve host", .offline), ("error connecting to example.invalid", .offline),
                               ("Bad credentials", .signIn), ("resource not accessible", .denied),
                               ("no such host", .offline), ("", .other), ("unrecognized", .other)] {
            let item = failure("\(marker) \(text)\n\(marker)")
            expect(item.reason == reason && item.message == "gh · exit 1 · \(reason.rawValue)",
                   "only known process facts and fixed lookup guidance reach the UI")
        }
        expect(failure("HTTP 401", signalled: true, timedOut: true).reason == .timeout &&
               failure("HTTP 401", signalled: true).reason == .signal, "process facts override error text")
        expect(failure(String(repeating: " ", count: LookupFailure.byteLimit) + "HTTP 401").reason == .other,
               "error classification reads only the bounded prefix")
        expect(LookupFailure.Tool(rawValue: marker) == nil, "unknown tool names are not displayed")
        let notes = closed.developerLog
        let off = DeveloperObservation(defaults: defaults)
        expect(off == nil && notes.batch(for: off) == nil, "developer off cannot start a note batch")
        closed.developerMode = true
        expect(notes.batch(for: off) == nil, "enabling diagnostics must not accept earlier work")
        guard let captured = DeveloperObservation(defaults: defaults), var batch = notes.batch(for: captured) else {
            return failures + ["missing opt-in diagnostic session"]
        }
        var changes = 0
        let subscription = notes.$decisions.dropFirst().sink { _ in changes += 1 }
        for index in 1...ExplorationPolicy.maximumCandidates {
            batch.record(token: "SAMPLE-\(index)", reason: "Synthetic", used: true)
            batch.record(token: "SAMPLE-\(index)", reason: "Synthetic", used: true)
            notes.recordCacheMismatches(index, observed: captured)
        }
        notes.publish(batch)
        notes.publish(batch)
        subscription.cancel()
        expect(changes == 1 && notes.decisions.count == 24 &&
               notes.decisions.last == "SAMPLE-\(ExplorationPolicy.maximumCandidates) · used · Synthetic",
               "one bounded publication per dense tile, no duplicate notes")
        expect(notes.errors.count == 16, "diagnostic error bound")
        closed.developerMode = false
        expect(notes.decisions.isEmpty && notes.errors.isEmpty, "off releases all notes")
        closed.developerMode = true
        notes.publish(batch)
        notes.recordError(failure(marker), observed: captured)
        expect(notes.decisions.isEmpty && notes.errors.isEmpty && notes.batch(for: captured) == nil,
               "an earlier session cannot reappear after off/on")
        closed.developerMode = false
        driver.cadence = .weekly
        expect(AppUpdater(startingUpdater: false, defaults: defaults).cadence == .weekly, "chosen cadence survives restart")
        driver.cadence = .weekly
        driver.automaticallyDownloads = false
        expect(!AppUpdater(startingUpdater: false, defaults: defaults).automaticallyDownloads, "setting survives restart")
        expect(defaults.string(forKey: "unrelated.preference") == "preserved", "update preference preserves other settings")
        let release = ReleaseIdentity(rawVersion: version, scheme: .calVer3, sequence: 33)!
        driver.noteCandidate(release)
        let setup = ScreenRecordingPermissionFlow(appURL: nil, updater: driver)
        expect(setup.canRestart, "standalone setup can restart without an updater")
        driver.showDownloadInitiated(cancellation: {})
        expect(!setup.canRestart, "setup must wait for an update download")
        expect(driver.state == .downloading && !driver.canAct, "download is not ready")
        driver.showDownloadDidStartExtractingUpdate()
        expect(driver.state == .verifying && !driver.canAct && !setup.canRestart, "unverified archive is not ready")
        var installs = 0
        driver.showReady(toInstallAndRelaunch: { if $0 == .install { installs += 1 } })
        expect(driver.state == .ready && driver.canAct && installs == 0 && !setup.canRestart,
               "verified update waits for a versioned choice")
        let restart = UpdatePresentation.Action.restart(version: version, sequence: 33)
        expect(driver.presentation.action == restart && restart.title == "Restart to Update (Release 33)", "staged target in menu")
        let stale: [UpdatePresentation.Action] = [.check, .retryCheck, .retryDownload,
            .restart(version: installed.rawVersion, sequence: 32), .restart(version: version, sequence: 32)]
        for action in stale {
            expect(!driver.performAction(action) && driver.state == .ready && driver.canAct && installs == 0,
                   "stale update action changed the staged installation")
        }
        let changed = ReleaseIdentity(rawVersion: version, scheme: .calVer3, sequence: 34)!
        driver.noteCandidate(changed)
        expect(!setup.canRestart && !driver.canAct && !driver.performAction(restart)
               && !driver.performAction(.restart(version: version, sequence: 34)) && installs == 0,
               "a new feed candidate cannot take over an older installation callback")
        driver.noteCandidate(release)
        expect(driver.performAction(restart) && installs == 1 && driver.state == .installing, "menu action installs once")
        driver.performAction(restart)
        expect(installs == 1 && !setup.canRestart, "double click or setup cannot restart twice")
        // Sparkle also stages updates for normal quit without holding an
        // install reply. Exercise that path without starting a real updater.
        func deferred(_ change: (AppUpdater) -> Void) -> Int {
            let session = AppUpdater(startingUpdater: false, defaults: defaults)
            session.noteCandidate(release)
            var count = 0
            session.showReady { if $0 == .install { count += 1 } }
            session.dismissUpdateInstallation()
            expect(!session.beginRestart(canCheck: false), "a busy updater cannot accept a restart")
            expect(session.beginRestart(canCheck: true) && !session.beginRestart(canCheck: true),
                   "only one foreground request can be pending")
            change(session)
            session.showReady { if $0 == .install { count += 1 } }
            return count
        }
        expect(deferred { _ in } == 0, "an unconfirmed cycle inherited restart consent")
        expect(deferred { $0.notePresentation(userInitiated: false) } == 0, "a scheduled cycle inherited restart consent")
        expect(deferred { $0.notePresentation(userInitiated: true); $0.noteCandidate(changed) } == 0,
               "a changed sequence inherited restart consent")
        expect(deferred { $0.notePresentation(userInitiated: true); $0.noteCandidate(installed) } == 0,
               "a changed version inherited restart consent")
        expect(deferred { $0.notePresentation(userInitiated: true); $0.finishCycle(.updates) } == 0,
               "a finished check left restart consent behind")
        expect(deferred {
            $0.notePresentation(userInitiated: true)
            $0.fail(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        } == 0, "an unsuccessful check left restart consent behind")
        expect(deferred { $0.notePresentation(userInitiated: true) } == 1, "matching foreground resume was blocked")
        var acknowledged = false
        driver.showUpdaterError(NSError(domain: "test", code: 1), acknowledgement: { acknowledged = true })
        expect(acknowledged && driver.state == .failed && !driver.canAct && setup.canRestart,
               "failure discards stale install callback and restores setup restart")
        driver.showReady(toInstallAndRelaunch: { _ in installs += 1 })
        driver.dismissUpdateInstallation()
        expect(!driver.canAct && !setup.canRestart, "dismissed session cannot invoke stale callback or setup restart")
        expect(!DownloadUpdateState.failed.busy, "failure permits retry on active updater")
        let offlineDriver = AppUpdater(startingUpdater: false, defaults: defaults)
        offlineDriver.showUpdateNotFoundWithError(NSError(domain: SUSparkleErrorDomain, code: 1001), acknowledgement: {})
        offlineDriver.fail(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        expect(offlineDriver.state == .idle, "an offline scheduled check retires an outdated current claim quietly")
        offlineDriver.showUpdateNotFoundWithError(NSError(domain: SUSparkleErrorDomain, code: 1001), acknowledgement: {})
        expect(offlineDriver.state == .current, "a later successful check can confirm the current version again")
        offlineDriver.fail(NSError(domain: "Nuncid.Updates", code: 1))
        expect(offlineDriver.state == .idle, "a rejected release identity cannot confirm a previous check")
        offlineDriver.showUserInitiatedUpdateCheck(cancellation: {})
        offlineDriver.fail(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        expect(offlineDriver.state == .checkFailed, "manual offline check reports check failure")
        offlineDriver.showUserInitiatedUpdateCheck(cancellation: {})
        expect(offlineDriver.presentation.detail == nil && offlineDriver.presentation.action == nil,
               "a retry hides the previous error and action")
        offlineDriver.noteCandidate(release)
        offlineDriver.showReady(toInstallAndRelaunch: { _ in installs += 1 })
        offlineDriver.fail(NSError(domain: SUSparkleErrorDomain, code: Int(SUError.appcastError.rawValue)))
        expect(offlineDriver.state == .ready && offlineDriver.canAct, "feed failure preserves verified staged update")
        offlineDriver.fail(NSError(domain: SUSparkleErrorDomain, code: Int(SUError.signatureError.rawValue)))
        expect(offlineDriver.state == .failed && !offlineDriver.canAct && offlineDriver.lastFailureWasValidation,
               "signature rejection invalidates readiness and identifies validation failure")
        offlineDriver.fail(NSError(domain: SUSparkleErrorDomain, code: Int(SUError.validationError.rawValue)))
        expect(offlineDriver.lastFailureWasValidation, "Sparkle 2.10 validation error is recognized")
        for code in [SUError.validationError, SUError.signatureError] {
            let rejection = NSError(domain: SUSparkleErrorDomain, code: Int(code.rawValue),
                                    userInfo: [NSLocalizedDescriptionKey: "Synthetic private detail"])
            for error in [rejection, NSError(domain: "Fixture", code: 1, userInfo: [NSUnderlyingErrorKey: rejection])] {
                offlineDriver.fail(error)
                let row = offlineDriver.presentation
                expect(row.menuTitle == "Update couldn’t be verified" && row.version == nil &&
                       row.detail == "Choose Retry Update to check again, or wait for a later release." &&
                       row.action == .retryDownload && !offlineDriver.performAction(restart),
                       "rejection stays specific without error details, stale version or restart")
                offlineDriver.fail(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
                expect(offlineDriver.state == .idle && offlineDriver.presentation.detail == nil &&
                       offlineDriver.presentation.action == .check && offlineDriver.presentation.version == nil,
                       "a failed scheduled recheck repeated an older verification result")
                offlineDriver.fail(error)
                offlineDriver.showUserInitiatedUpdateCheck(cancellation: {})
                expect(offlineDriver.presentation.status == "Checking for updates…" &&
                       offlineDriver.presentation.detail == nil && offlineDriver.presentation.action == nil,
                       "a new check cleared the rejection")
                offlineDriver.fail(NSError(domain: "Fixture", code: Int(code.rawValue)))
                expect(offlineDriver.presentation.status == "Update failed" &&
                       offlineDriver.presentation.detail == nil && offlineDriver.presentation.action == .retryDownload,
                       "unrelated code reused a validation error")
            }
        }
        print("Update verification feedback stayed specific and retired on a fresh check")
        return failures
    }
}
