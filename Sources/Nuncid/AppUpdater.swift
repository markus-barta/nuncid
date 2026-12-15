import AppKit
import Combine
import Sparkle

enum UpdateCheckCadence: String, Equatable, CaseIterable, Identifiable {
    case weekly
    case daily
    case hourly
    case developing

    var id: String { rawValue }
    var title: String {
        switch self {
        case .weekly: return "Every week"
        case .daily: return "Every day"
        case .hourly: return "Every hour"
        case .developing: return "Every 5 minutes"
        }
    }
    var interval: TimeInterval {
        switch self {
        case .weekly: return 7 * 24 * 60 * 60
        case .daily: return 24 * 60 * 60
        case .hourly: return 60 * 60
        case .developing: return 5 * 60
        }
    }
    var isTestingOnly: Bool { self == .hourly || self == .developing }

    static let storageKey = "updates.checkCadence"

    static func load(defaults: UserDefaults = .standard) -> Self {
        guard let raw = defaults.string(forKey: storageKey), let value = Self(rawValue: raw) else { return .daily }
        return value
    }
}

enum DownloadUpdateState: Equatable {
    case idle, checking, downloading, verifying, ready, installing, current, checkFailed, failed, unavailable

    var busy: Bool { [.checking, .downloading, .verifying, .installing].contains(self) }
}

/// One source for status and actions. A persisted attempt says nothing about
/// its outcome. Only the live updater may report a current or verified build.
struct UpdatePresentation {
    enum Action: Hashable {
        case check, retryCheck, retryDownload
        case restart(version: String, sequence: Int)

        var title: String {
            switch self {
            case .check: return "Check for Updates…"
            case .retryCheck: return "Retry Update Check"
            case .retryDownload: return "Retry Update"
            case let .restart(_, sequence):
                return "Restart to Update (Release \(sequence))"
            }
        }
    }

    let status: String
    let lastAttempt: String?
    var version: String?
    var action: Action?
    var detail: String?

    init(_ state: DownloadUpdateState, latestVersion: String? = nil, sequence: Int? = nil, lastCheck: Date? = nil,
         unavailableDetail: String = "", verificationFailed: Bool = false) {
        lastAttempt = lastCheck.map { "Last check attempt · " + $0.formatted(date: .abbreviated, time: .shortened) }
        switch state {
        case .idle:
            status = lastAttempt ?? "No update check recorded"
            action = .check
        case .checking: status = "Checking for updates…"
        case .downloading: status = "Downloading"
        case .verifying: status = "Verifying"
        case .ready:
            status = "Ready to install"
            if let latestVersion, !latestVersion.isEmpty, let sequence {
                detail = "The update is verified. Restart now or install when you quit Nuncid."
                action = .restart(version: latestVersion, sequence: sequence)
            } else {
                detail = "The update will install when you quit Nuncid."
            }
        case .installing: status = "Restarting to install"
        case .current:
            status = "Nuncid is up to date"
            action = .check
        case .checkFailed:
            status = "Update check failed"
            detail = "Try again later. Your installed version is unchanged."
            action = .retryCheck
        case .failed:
            action = .retryDownload
            if verificationFailed {
                status = "Update couldn’t be verified"
                detail = "Choose Retry Update to check again, or wait for a later release."
                // A failed validation does not establish a release identity.
                return
            }
            status = "Update failed"
        case .unavailable:
            let reason = unavailableDetail.trimmingCharacters(in: .whitespacesAndNewlines)
            status = reason.isEmpty ? "Updates unavailable" : reason
        }
        if [.downloading, .verifying, .ready, .installing, .failed].contains(state),
           let latestVersion, !latestVersion.isEmpty { version = latestVersion }
    }

    var menuTitle: String { version.map { status + " " + $0 } ?? status }

    static func schedule(available: Bool, automatic: Bool, cadence: UpdateCheckCadence) -> String? {
        guard available else { return nil }
        return automatic ? "Update checks · " + cadence.title : "Automatic update checks off"
    }
}

enum SignedUpdatePolicy {
    static let feedURL = "https://github.com/markus-barta/nuncid/releases/latest/download/appcast.xml"

    static func identity(description: String?, displayVersion: String, url: URL?, installed: ReleaseIdentity?) -> ReleaseIdentity? {
        guard let installed, let metadata = ReleaseMetadata.parse(description),
              metadata.version == displayVersion,
              let candidate = ReleaseIdentity(rawVersion: metadata.version, scheme: metadata.scheme, sequence: metadata.sequence),
              candidate.isNewerThan(installed) == true,
              let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let expectedPath = "/markus-barta/nuncid/releases/download/v\(metadata.version)/Nuncid-\(metadata.version).zip"
        guard parts.scheme == "https", parts.host == "github.com", parts.port == nil,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath == expectedPath else { return nil }
        return candidate
    }

    static func unavailableReason(bundle: Bundle, fileManager: FileManager = .default) -> String? {
        let path = bundle.bundleURL.resolvingSymlinksInPath().path
        guard bundle.bundleURL.pathExtension == "app" else { return "Install the packaged app to enable updates." }
        guard !path.contains("/AppTranslocation/"), !path.contains("/Volumes/") else {
            return "Move Nuncid to Applications, then reopen it to enable updates."
        }
        guard !path.contains("/Caskroom/"), !path.contains("/Cellar/"), !path.contains("/nix/store/") else {
            return "Update this installation with its package manager."
        }
        guard fileManager.isWritableFile(atPath: path),
              fileManager.isWritableFile(atPath: bundle.bundleURL.deletingLastPathComponent().path) else {
            return "This installation is read-only. Install a writable copy to enable updates."
        }
        guard let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32,
              bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String == feedURL,
              bundle.object(forInfoDictionaryKey: "SURequireSignedFeed") as? Bool == true,
              bundle.object(forInfoDictionaryKey: "SUVerifyUpdateBeforeExtraction") as? Bool == true else {
            return "This build does not have a signed update feed configured."
        }
        return nil
    }
}

/// Sparkle owns download validation, persistent staging and replacement. This
/// driver provides menu/settings UI only; background work never creates windows.
@MainActor final class AppUpdater: NSObject, ObservableObject, SPUUserDriver, SPUUpdaterDelegate {
    @Published private(set) var state: DownloadUpdateState = .idle
    // A feed refresh can select another release while a previous one
    // remains staged. Only an installation callback can promote it.
    @Published private var candidate: ReleaseIdentity? {
        didSet { if candidate != oldValue { requestedRestart = nil } }
    }
    private var staged: ReleaseIdentity?
    private var displayed: ReleaseIdentity? { state == .ready ? staged : candidate }
    var latestScheme: VersionScheme? { displayed?.scheme }
    private var unavailableDetail = ""

    var presentation: UpdatePresentation {
        UpdatePresentation(state, latestVersion: displayed?.rawVersion, sequence: displayed?.sequence, lastCheck: lastCheck,
                           unavailableDetail: unavailableDetail, verificationFailed: lastFailureWasValidation)
    }

    private var lastCheck: Date? {
#if DEBUG
        if settingsPreview { return Date() }
#endif
        return updater?.lastUpdateCheckDate
    }

    @Published var automaticallyDownloads: Bool {
        didSet {
            defaults.set(automaticallyDownloads, forKey: Self.preferenceKey)
            updater?.automaticallyChecksForUpdates = automaticallyDownloads
            updater?.automaticallyDownloadsUpdates = automaticallyDownloads
            applySchedule(checkNow: false)
        }
    }
    @Published var developerMode: Bool {
        didSet {
            defaults.set(developerMode, forKey: DeveloperMode.key)
            if oldValue != developerMode { developerLog.clear() }
            if !developerMode, cadence.isTestingOnly { cadence = .daily }
            else { applySchedule(checkNow: false) }
        }
    }
    @Published var cadence: UpdateCheckCadence {
        didSet { persistCadence(checkNow: cadence == .developing && oldValue != .developing) }
    }
    static let preferenceKey = "updates.automaticallyDownload"
    private let defaults: UserDefaults
    let developerLog: DeveloperLog
    private var updater: SPUUpdater?
    private var developTimer: Timer?
    private var installReply: ((SPUUserUpdateChoice) -> Void)?
    private enum RestartRequest {
        case requested(ReleaseIdentity)
        case foreground(ReleaseIdentity)
    }
    @Published private var requestedRestart: RestartRequest?
    private var userRequestedCheck = false
    private(set) var lastFailureWasValidation = false
#if DEBUG
    private(set) var lastFailureCodes: [String] = []
    private var integrationProbe = false
    private var settingsPreview = false

    func startIntegrationProbe() throws {
        guard ProcessInfo.processInfo.environment["CI"] == "true",
              Bundle.main.bundleIdentifier?.hasPrefix("at.markusbarta.nuncid.update-fixture.") == true,
              let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: feed), url.scheme == "http", url.host == "127.0.0.1" else {
            throw NSError(domain: "Nuncid.UpdateProbe", code: 1)
        }
        integrationProbe = true
        let instance = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        updater = instance
        instance.automaticallyChecksForUpdates = true
        instance.automaticallyDownloadsUpdates = true
        instance.sendsSystemProfile = false
        try instance.start()
        instance.checkForUpdatesInBackground()
    }
#endif
    var installedRelease: (version: String, scheme: VersionScheme?) {
#if DEBUG
        // The release preview shows the previous build upgrading to this one.
        if settingsPreview,
           let previous = ReleaseHistory.notes.dropFirst().first {
            return (previous.version, previous.versionScheme)
        }
#endif
        return (NuncidBrand.version, NuncidBrand.versionScheme)
    }

    var available: Bool {
#if DEBUG
        if settingsPreview { return true }
#endif
        return updater != nil
    }
    // A background installer can outlive its Sparkle session. Conversely a
    // session can start before its first download/status callback.
    var blocksSetupRestart: Bool {
        state == .ready || state.busy || staged != nil || updater?.sessionInProgress == true
    }

    var canAct: Bool {
        guard !state.busy, requestedRestart == nil else { return false }
        if state == .ready { return staged != nil && staged == candidate && (installReply != nil || available) }
        return available
    }

    init(startingUpdater: Bool = true, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        developerLog = defaults === UserDefaults.standard ? .shared : DeveloperLog(defaults: defaults)
        automaticallyDownloads = defaults.object(forKey: Self.preferenceKey) as? Bool ?? true
        developerMode = DeveloperMode.enabled(defaults: defaults)
        cadence = UpdateCheckCadence.load(defaults: defaults)
        super.init()
        if !developerMode, cadence.isTestingOnly { cadence = .daily }
#if DEBUG
        if CommandLine.arguments.contains("--settings-updates-probe") ||
            CommandLine.arguments.contains("--setup-update-probe") {
            settingsPreview = true
            candidate = NuncidBrand.versionScheme.flatMap {
                ReleaseIdentity(rawVersion: NuncidBrand.version, scheme: $0, sequence: NuncidBrand.releaseSequence)
            }
            stage()
            if CommandLine.arguments.contains("--settings-rejected-update-probe") {
                fail(NSError(domain: SUSparkleErrorDomain, code: Int(SUError.validationError.rawValue)))
            }
            return
        }
#endif
        guard startingUpdater, !CommandLine.arguments.dropFirst().contains(where: {
            $0.hasPrefix("--") && ($0.hasSuffix("-probe") || $0.hasSuffix("-self-test") || $0 == "--self-test")
        }) else {
            state = .unavailable
            unavailableDetail = "Updates are disabled in test runs."
            return
        }
        if let reason = SignedUpdatePolicy.unavailableReason(bundle: .main) {
            state = .unavailable; unavailableDetail = reason; return
        }
        let instance = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        updater = instance
        instance.automaticallyChecksForUpdates = automaticallyDownloads
        instance.automaticallyDownloadsUpdates = automaticallyDownloads
        instance.sendsSystemProfile = false
        do {
            try instance.start()
            applySchedule(checkNow: cadence == .developing)
        }
        catch { updater = nil; state = .unavailable; unavailableDetail = "The updater could not start. Reinstall Nuncid to retry." }
    }

    private func persistCadence(checkNow: Bool) {
        let stored = developerMode || !cadence.isTestingOnly ? cadence : .daily
        if stored != cadence { cadence = stored; return }
        defaults.set(stored.rawValue, forKey: UpdateCheckCadence.storageKey)
        applySchedule(checkNow: checkNow)
    }

    /// Sparkle's release scheduler will not run faster than once an hour, so
    /// the 5-minute development cadence uses its own timer.
    private func applySchedule(checkNow: Bool) {
        updater?.updateCheckInterval = cadence.interval
        developTimer?.invalidate()
        developTimer = nil
        guard developerMode, cadence == .developing, automaticallyDownloads, updater != nil else { return }
        startDevelopmentTimer { $0.updater?.checkForUpdatesInBackground() }
        if checkNow { updater?.checkForUpdatesInBackground() }
    }

    private func startDevelopmentTimer(_ check: @escaping @MainActor (AppUpdater) -> Void) {
        let timer = Timer(timeInterval: cadence.interval, repeats: true) { [weak self] fired in
            DispatchQueue.main.async {
                // Invalidation cannot recall work already on the main queue.
                // Re-enabling checks creates a different timer.
                guard let self, self.developTimer === fired, fired.isValid else { return }
                check(self)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        developTimer = timer
    }

#if DEBUG
    static func checkDevelopmentTimer() async -> [String] {
        let suite = "Nuncid.TimerChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let driver = AppUpdater(startingUpdater: false, defaults: defaults)
        driver.developerMode = true
        driver.cadence = .developing
        var checks: [String] = []
        func fire(_ name: String) {
            driver.startDevelopmentTimer { _ in checks.append(name) }
            driver.developTimer?.fire()
        }
        defer { driver.developTimer?.invalidate() }
        fire("disabled")
        driver.automaticallyDownloads = false
        driver.automaticallyDownloads = true
        fire("rescheduled")
        driver.cadence = .weekly
        driver.cadence = .developing
        fire("current")
        await withCheckedContinuation { wait in DispatchQueue.main.async { wait.resume() } }
        guard checks == ["current"] else { return ["stale or missing development update check"] }
        print("Only the current development timer requested a check after disable and reschedule")
        return []
    }
#endif

    /// The command comes from the rendered control. Never upgrade a check
    /// into a restart if staging finishes while a menu is open.
    @discardableResult
    func performAction(_ shown: UpdatePresentation.Action) -> Bool {
        guard canAct, shown == presentation.action else {
            objectWillChange.send()
            return false
        }
        switch shown {
        case .restart:
            if let reply = installReply {
                installReply = nil
                state = .installing
                reply(.install)
                return true
            }
            // Sparkle owns the on-quit installer. Resuming its foreground
            // cycle is asynchronous, so check the target again on reply.
            guard beginRestart(canCheck: updater?.canCheckForUpdates == true && updater?.sessionInProgress == false)
            else { return false }
        case .check, .retryCheck, .retryDownload:
            guard updater?.canCheckForUpdates == true else { return false }
            userRequestedCheck = true
            state = .checking
        }
        updater?.checkForUpdates()
        return true
    }

    // A click is a request to resume one check, never standing permission
    // for a later automatic session to install the same release.
    func beginRestart(canCheck: Bool) -> Bool {
        guard canCheck, state == .ready, installReply == nil, requestedRestart == nil,
              let staged, staged == candidate else { return false }
        requestedRestart = .requested(staged)
        return true
    }

    func notePresentation(userInitiated: Bool) {
        guard userInitiated, case let .requested(target) = requestedRestart else {
            requestedRestart = nil
            return
        }
        requestedRestart = .foreground(target)
    }

    private func consumeRestart() -> Bool {
        defer { requestedRestart = nil }
        guard case let .foreground(target) = requestedRestart else { return false }
        return target == staged && target == candidate
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        let installed = NuncidBrand.versionScheme.flatMap {
            ReleaseIdentity(rawVersion: NuncidBrand.version, scheme: $0, sequence: NuncidBrand.releaseSequence)
        }
        var downloadURL = item.fileURL
#if DEBUG
        // The CI fixture uses an isolated loopback server and a PUBLIC test key.
        // All signature, identity, staging and installation code remains real.
        if integrationProbe, item.fileURL?.host == "127.0.0.1",
           item.fileURL?.path == "/Nuncid-fixture.zip" {
            downloadURL = URL(string: "https://github.com/markus-barta/nuncid/releases/download/v\(item.displayVersionString)/Nuncid-\(item.displayVersionString).zip")
        }
#endif
        guard item.signingValidationStatus == .succeeded,
              let candidate = SignedUpdatePolicy.identity(description: item.itemDescription, displayVersion: item.displayVersionString,
                                                          url: downloadURL, installed: installed),
              !item.isInformationOnlyUpdate else {
            throw NSError(domain: "Nuncid.Updates", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The update's release identity is invalid. Your installed app is unchanged."])
        }
        noteCandidate(candidate)
    }

    func noteCandidate(_ release: ReleaseIdentity) {
        candidate = release
    }

    private func checkIdentity(_ item: SUAppcastItem) {
        guard let candidate, candidate.rawVersion == item.displayVersionString,
              let metadata = ReleaseMetadata.parse(item.itemDescription),
              candidate.sequence == metadata.sequence, candidate.rawVersion == metadata.version,
              candidate.scheme == metadata.scheme else {
            self.candidate = nil
            return
        }
    }

    // Always replace the target and its optional foreground reply together.
    private func stage(reply: ((SPUUserUpdateChoice) -> Void)? = nil) {
        requestedRestart = nil
        staged = candidate
        installReply = reply
        state = .ready
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock: @escaping () -> Void) -> Bool {
        checkIdentity(item)
        stage()
        // As in CodexBar, let Sparkle keep its scheduler/session. A manual check
        // resumes the staged installer; retaining this callback stalls checks.
        return false
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        state = .downloading
        checkIdentity(item)
    }
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        if (error as NSError).domain != SUSparkleErrorDomain || (error as NSError).code != SUError.noUpdateError.rawValue { fail(error) }
    }
    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        if state != .ready { state = .current }
    }
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        // An unsuccessful scheduled check can leave the state unchanged.
        // Refresh the timestamp in an open Settings window in that case too.
        objectWillChange.send()
        finishCycle(updateCheck)
    }

    func finishCycle(_ updateCheck: SPUUpdateCheck) {
        requestedRestart = nil
        if updateCheck == .updates { userRequestedCheck = false }
    }
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate item: SUAppcastItem) -> Bool { false }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: automaticallyDownloads, sendSystemProfile: false))
    }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { if state != .ready { state = .checking } }
    func showUpdateFound(with appcastItem: SUAppcastItem, state updateState: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        checkIdentity(appcastItem)
        notePresentation(userInitiated: updateState.userInitiated && !appcastItem.isInformationOnlyUpdate)
        guard !appcastItem.isInformationOnlyUpdate else { reply(.dismiss); return }
        if updateState.stage == .installing {
            if consumeRestart() { state = .installing; reply(.install) }
            else {
                stage()
                reply(.dismiss)
            }
        } else if automaticallyDownloads || userRequestedCheck || updateState.stage == .downloaded {
            state = updateState.stage == .downloaded ? .verifying : .downloading
            reply(.install)
        } else { reply(.dismiss) }
    }
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        if state != .ready { state = .current }
        acknowledgement()
    }
    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) { fail(error); acknowledgement() }
    func showDownloadInitiated(cancellation: @escaping () -> Void) { state = .downloading }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() { state = .verifying }
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if consumeRestart() { state = .installing; reply(.install) }
        else { stage(reply: reply) }
    }
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        state = .installing
    }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func dismissUpdateInstallation() { installReply = nil }
    func showUpdateInFocus() {}

    func fail(_ error: Error) {
        requestedRestart = nil
        let failure = error as NSError
        let checkFailure = failure.domain == NSURLErrorDomain
            || (failure.domain == SUSparkleErrorDomain
                && [Int(SUError.appcastError.rawValue), Int(SUError.appcastParseError.rawValue)].contains(failure.code))
            || failure.domain == "Nuncid.Updates"
        if checkFailure && ![.downloading, .verifying, .installing].contains(state) {
            // A failed feed refresh does not invalidate Sparkle's staged update.
            if state == .ready { return }
            if userRequestedCheck || state == .checking {
                state = .checkFailed
            } else if state == .current || (state == .failed && lastFailureWasValidation) {
                // A failed scheduled check establishes neither a current
                // version nor a verification result for the new attempt.
                state = .idle
            }
            return
        }
        var cause: NSError? = failure
        lastFailureWasValidation = false
#if DEBUG
        lastFailureCodes = []
#endif
        for _ in 0..<8 {
            guard let current = cause else { break }
#if DEBUG
            if integrationProbe { lastFailureCodes.append("\(current.domain):\(current.code)") }
#endif
            // Sparkle 2.10's SUSignatureVerifier reports SUValidationError;
            // older framework paths can still report SUSignatureError.
            if current.domain == SUSparkleErrorDomain &&
                [Int(SUError.signatureError.rawValue), Int(SUError.validationError.rawValue)].contains(current.code) {
                lastFailureWasValidation = true
            }
            cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        installReply = nil
        staged = nil
        state = .failed
    }
}
