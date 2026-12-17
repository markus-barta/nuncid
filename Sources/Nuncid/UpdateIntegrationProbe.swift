#if DEBUG
import AppKit
import Combine

/// Invoked only by the isolated macOS CI fixture. It never runs in a release
/// build, against the installed app, or with a production update-signing key.
@MainActor enum UpdateIntegrationProbe {
    private static var updater: AppUpdater?
    private static var observation: AnyCancellable?
    static func startIfRequested() -> Bool {
        guard Bundle.main.bundleIdentifier?.hasPrefix("at.markusbarta.nuncid.update-fixture.") == true,
              let output = Bundle.main.object(forInfoDictionaryKey: "NuncidProbeResultPath") as? String else { return false }
        NSApp.setActivationPolicy(.accessory)
        let result = URL(fileURLWithPath: output)
        func record(_ value: String) {
            try? value.write(to: result, atomically: true, encoding: .utf8)
        }
        let defaults = UserDefaults.standard
        let interrupted = Bundle.main.object(forInfoDictionaryKey: "NuncidProbeInterruptStage") as? Bool == true
        if interrupted, CommandLine.arguments.contains("--check-after-interruption-probe") {
            guard Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "1",
                  defaults.string(forKey: "updateProbe.preserved") == "yes" else { Darwin.exit(1) }
            record("interrupted-preferences-preserved")
            Darwin.exit(0)
        }
        let normalQuit = Bundle.main.object(forInfoDictionaryKey: "NuncidProbeNormalQuit") as? Bool == true
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "2" {
            if interrupted || (normalQuit && !CommandLine.arguments.contains("--reopen-after-quit-probe")) {
                record("unexpected-automatic-relaunch")
                Darwin.exit(1)
            }
            record(defaults.string(forKey: "updateProbe.preserved") == "yes" ? "installed;preferences-preserved" : "preferences-lost")
            Darwin.exit(0)
        }
        defaults.set("yes", forKey: "updateProbe.preserved")
        defaults.synchronize()
        let driver = AppUpdater(startingUpdater: false)
        updater = driver
        let expectsFailure = Bundle.main.object(forInfoDictionaryKey: "NuncidProbeExpectsFailure") as? Bool == true
        let menu = NSMenu()
        menu.addItem(MenuBarActionTarget.updateItem(.check, driver: driver))
        var attemptedRestart = false
        var testingInterruption = false
        observation = driver.$state.sink { state in
            if testingInterruption { return }
            if state == .ready {
                if interrupted {
                    testingInterruption = true
                    record("ready;waiting-for-user")
                    Task { @MainActor in await InterruptedStageProbe.run(record: record) }
                    return
                }
                guard !attemptedRestart else { record("restart-did-not-resume"); Darwin.exit(1) }
                record("ready;waiting-for-user")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    guard !expectsFailure, !NSApp.windows.contains(where: \.isVisible),
                          Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "1" else {
                        record("unexpected-install-or-window"); Darwin.exit(1)
                    }
                    guard let restart = driver.presentation.action, case .restart = restart else {
                        record("missing-restart"); Darwin.exit(1)
                    }
                    let setup = ScreenRecordingPermissionFlow(appURL: nil, updater: driver)
                    setup.settingsOpened()
                    guard !setup.canRestart else { record("competing-restart"); Darwin.exit(1) }
                    setup.restartAction()
                    guard !setup.restarting, setup.error == nil, driver.state == .ready, driver.canAct else {
                        record("setup-changed-staged-update"); Darwin.exit(1)
                    }
                    if normalQuit {
                        record("quitting-with-update")
                        NSApp.terminate(nil)
                        return
                    }
                    menu.performActionForItem(at: 0)
                    guard driver.state == .ready, driver.canAct, menu.items[0].title == restart.title,
                          menu.items[0].isEnabled == false,
                          !driver.performAction(.restart(version: "different", sequence: 9999)) else {
                        record("stale-click-changed-installation"); Darwin.exit(1)
                    }
                    menu.addItem(MenuBarActionTarget.updateItem(restart, driver: driver))
                    attemptedRestart = true
                    menu.performActionForItem(at: 1)
                }
            } else if state == .failed || state == .checkFailed {
                let correctRejection = expectsFailure && driver.lastFailureWasValidation
                fputs("Update rejection codes: \(driver.lastFailureCodes.joined(separator: ", "))\n", stderr)
                // @Published delivers before the new state is stored. Read
                // the same presentation as Settings and the menu after it commits.
                DispatchQueue.main.async {
                    let row = driver.presentation
                    let verified = correctRejection && driver.state == .failed && driver.lastFailureWasValidation
                        && row.menuTitle == "Update couldn’t be verified" && row.detail != nil
                        && row.action == .retryDownload && row.version == nil
                    record(verified ? "rejected;installed-app-preserved" : "unexpected-failure")
                    Darwin.exit(verified ? 0 : 1)
                }
            }
        }
        do { try driver.startIntegrationProbe() }
        catch { record("start-failed"); Darwin.exit(1) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 100) { record("timeout"); Darwin.exit(1) }
        return true
    }
}
#endif
