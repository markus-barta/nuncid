import AppKit
import Combine
import Darwin

@MainActor enum PermissionChecks {
    static func checkSession() -> [String] {
        let console = kCGSessionOnConsoleKey as String, login = kCGSessionLoginDoneKey as String
        let locked = "CGSSessionScreenIsLocked"
        let active = [console: true, login: true]
        guard !ScreenSession.permits(nil), !ScreenSession.permits([:]),
              !ScreenSession.permits([console: true]), !ScreenSession.permits([login: true]),
              !ScreenSession.permits([console: false, login: true]),
              !ScreenSession.permits([console: true, login: false]),
              !ScreenSession.permits([console: true, login: true, locked: "false"]),
              !ScreenSession.permits([console: true, login: true, locked: true]),
              ScreenSession.permits(active), ScreenSession.permits([console: true, login: true, locked: false])
        else { return ["desktop availability cannot be inferred from login alone"] }
        let session = ScreenSession(probe: { true })
        let before = session.read
        session.set(.locked, active: true)
        session.set(.asleep, active: true)
        session.set(.inactive, active: true)
        let during = session.read
        var captures = 0, titles = 0
        for pause in [ScreenSession.Blocker.asleep, .inactive, .locked] {
            for _ in 0..<400 {
                _ = session.read.sample { captures += 1; return true }
                _ = session.read.sample { titles += 1; return true }
            }
            session.set(pause, active: false)
        }
        let unavailable = ScreenSession(probe: { false })
        unavailable.set(.locked, active: false)
        guard captures == 0, titles == 0, !before.current, !during.current,
              session.available, !unavailable.available else {
            return ["a notification alone unlocked capture, title sampling or an old read"]
        }
        let flow = ScreenRecordingPermissionFlow(granted: false, appURL: nil)
        guard flow.targetActivity == "Detection paused · Screen Recording required" else {
            return ["armed detection lost the reason for the pause after unlock"]
        }
        flow.record(preflightGranted: true, access: .ready)
        let detached = CGPoint(x: -100, y: 200)
        let pointer = CGPoint(x: 50, y: 100)
        guard MenuBarTargetSelection.resumeTarget(origin: detached, visible: false,
                                                 pointer: pointer, eligible: { _ in false }) == nil,
              flow.targetActivity == "Detection on · Point at an ID",
              MenuBarTargetSelection.resumeTarget(origin: detached, visible: false,
                                                 pointer: pointer, eligible: { _ in true }) == pointer,
              MenuBarTargetSelection.resumeTarget(origin: detached, visible: true,
                                                 pointer: pointer, eligible: { _ in false }) == detached
        else { return ["resuming after a display change missed the armed state or chose an invalid target"] }
        let now = Date()
        var waiting = MenuBarTargetSelection(now: now, expires: false)
        _ = waiting.update(position: .zero, eligible: true, now: now)
        waiting.resetDwell()
        guard flow.targetActivity == "Detection on · Point at an ID",
              waiting.update(position: .zero, eligible: true, now: now.addingTimeInterval(60)) == .waiting,
              waiting.update(position: .zero, eligible: true, now: now.addingTimeInterval(61)) == .scan(.zero)
        else { return ["armed detection stayed paused or used a pre-lock dwell after unlock"] }
        return []
    }

    static func checkIdleAccess() -> [String] {
        let session = ScreenSession(probe: { true })
        let flow = ScreenRecordingPermissionFlow(granted: false, appURL: nil)
        typealias Check = ScreenRecordingPermissionFlow.Check
        let idle = Check.tick(detecting: false, anchors: false, settings: false)
        var now = ContinuousClock.now
        final class Calls {
            var polls = 0, lists = 0
            var changes: [Bool] = []
        }
        let calls = Calls()
        flow.onCaptureChange = { calls.changes.append($0) }
        @discardableResult
        func sample(_ check: Check, _ name: ScreenCaptureWindowName? = .titled,
                    granted: Bool = true, advance: Duration = .seconds(1)) -> Bool {
            now += advance
            return flow.checkAccess(check, read: session.read, now: now, preflight: {
                calls.polls += 1
                return granted
            }, windows: {
                calls.lists += 1
                guard let name else { return [] }
                return [ScreenCaptureWindowRecord(ownerPID: 1, layer: 0, name: name)]
            })
        }

        sample(.event)
        guard calls.lists == 1, flow.access == .ready else { return ["launch must check the actual grant"] }
        calls.polls = 0
        calls.lists = 0
        for _ in 0..<3600 { sample(idle) }
        guard calls.polls == 3600, calls.lists == 0, calls.changes == [true] else { return ["idle requested window lists or lost preflight"] }
        for tick in [Check.tick(detecting: true, anchors: false, settings: false),
                     Check.tick(detecting: false, anchors: true, settings: false),
                     Check.tick(detecting: false, anchors: false, settings: true), .event] {
            let before = calls.lists
            sample(tick)
            guard calls.lists == before + 1 else { return ["a live check skipped its window list"] }
        }
        for _ in 0..<10 { sample(.event, advance: .milliseconds(5)) }
        guard calls.lists == 4 else { return ["duplicate activation events repeated the detailed check"] }
        sample(idle, granted: false, advance: .zero)
        guard calls.lists == 4, !flow.captureAllowed, calls.changes == [true, false] else { return ["idle ignored revocation"] }
        sample(idle, nil, advance: .zero)
        sample(idle)
        guard calls.lists == 6, flow.access == .ready else { return ["regrant or unconfirmed grant skipped a check"] }

        sample(.event, .absent)
        sample(.event, .absent, advance: .milliseconds(100))
        guard calls.lists == 7, flow.captureAllowed else { return ["two events counted as two stale samples"] }
        session.set(.locked, active: true)
        let beforeLock = calls.polls
        guard !sample(.verify), !sample(.event), !sample(idle), calls.polls == beforeLock,
              calls.lists == 7, flow.verification == nil else { return ["locked check sampled or confirmed an old result"] }
        session.set(.locked, active: false)
        sample(idle, .absent)
        guard calls.lists == 8, flow.captureAllowed else { return ["stale samples crossed a session boundary"] }
        sample(idle, .absent)
        guard calls.lists == 9, flow.access == .stale, !flow.captureAllowed else { return ["stale follow-up missed"] }
        sample(idle)
        sample(.verify, .absent, advance: .zero)
        guard calls.lists == 11, flow.verification == .stillBlocked,
              calls.changes == [true, false, true, false, true, false] else { return ["stale recovery or explicit verify missed"] }
        return []
    }

    static func checkRemoval() -> [String] {
        let session = ScreenSession(probe: { true })
        final class Evidence {
            var verdict = ScreenRecordingAccess.stale
            var checks = 0

            func windows() -> [ScreenCaptureWindowRecord] {
                guard verdict != .unconfirmed else { return [] }
                return [.init(ownerPID: 1, layer: 0, name: verdict == .ready ? .titled : .absent)]
            }
        }
        let evidence = Evidence()
        func staleFlow() -> ScreenRecordingPermissionFlow {
            evidence.verdict = .stale
            let flow = ScreenRecordingPermissionFlow(granted: true, appURL: nil)
            flow.record(preflightGranted: true, access: .stale)
            return flow
        }
        func request(_ flow: ScreenRecordingPermissionFlow) -> (() -> Bool)? {
            flow.prepareRemoval(read: session.read, preflight: {
                evidence.checks += 1
                return evidence.verdict != .missing
            }, windows: evidence.windows)
        }
        let read = session.read
        func mayStart() -> Bool {
            ScreenRecordingApprovalReset.stillStale(read: read,
                preflight: { evidence.verdict != .missing }, windows: evidence.windows)
        }
        guard mayStart() else { return ["stale approval did not pass the final check"] }
        for state in [ScreenRecordingAccess.ready, .unconfirmed, .missing] {
            let before = staleFlow()
            evidence.verdict = state
            guard !mayStart(), request(before) == nil, !before.removingApproval, before.access == state else {
                return ["outdated approval action reached the confirmation"]
            }
            let during = staleFlow()
            guard let confirm = request(during), !during.removingApproval else { return ["removal skipped confirmation"] }
            evidence.verdict = state
            guard !confirm(), !during.removingApproval, during.access == state else {
                return ["changed approval survived confirmation"]
            }
        }
        for blocker in [ScreenSession.Blocker.locked, .asleep, .inactive] {
            let flow = staleFlow()
            guard let confirm = request(flow) else { return ["missing removal request"] }
            let original = evidence.checks
            session.set(blocker, active: true)
            guard request(flow) == nil else { return ["unavailable desktop offered removal"] }
            session.set(blocker, active: false)
            flow.noteUnchangedApproval(read: read)
            guard !mayStart(), !confirm(), flow.error == nil, evidence.checks == original, !flow.removingApproval else {
                return ["removal crossed a screen session"]
            }
        }
        let flow = staleFlow()
        guard !ScreenRecordingApprovalReset.stillStale(read: session.read, preflight: { true }, windows: {
            session.set(.locked, active: true)
            session.set(.locked, active: false)
            return evidence.windows()
        }) else { return ["a session change during the last sample allowed removal"] }
        guard let old = request(flow) else { return ["missing approval request"] }
        flow.record(preflightGranted: true, access: .ready)
        flow.record(preflightGranted: true, access: .stale)
        guard !old(), let prior = request(flow), let latest = request(flow), !prior(),
              !flow.removingApproval, latest(), flow.removingApproval, !latest(), request(flow) == nil else {
            return ["removal must require one current decision for one stale grant"]
        }
        return []
    }

    static func checkVerification() -> [String] {
        let cases: [(ScreenRecordingAccess, ScreenRecordingVerification?)] = [
            (.missing, nil), (.ready, .confirmed), (.unconfirmed, .needAnotherWindow), (.stale, .stillBlocked)
        ]
        let session = ScreenSession(probe: { true })
        for (start, result) in cases {
            for (end, _) in cases {
                let flow = ScreenRecordingPermissionFlow(granted: false, appURL: nil)
                flow.record(preflightGranted: start != .missing, access: start)
                flow.noteVerification()
                var changes = 0
                let listener = flow.objectWillChange.sink { changes += 1 }
                flow.noteVerification()
                listener.cancel()
                guard changes == 0, flow.verification == result else { return ["repeated verification changed feedback"] }
                flow.error = "Old instructions"
                flow.record(preflightGranted: end != .missing, access: end)
                guard flow.error == (start == end ? "Old instructions" : nil),
                      flow.verification == (start == end ? result : nil),
                      flow.captureAllowed == (end == .ready || end == .unconfirmed) else {
                    return ["access change retained old feedback or changed detection"]
                }
                flow.error = nil
                flow.noteUnchangedApproval(read: session.read)
                guard (flow.error != nil) == (end == .stale) else { return ["obsolete removal error hid current instructions"] }
                flow.noteVerification()
                flow.pauseChecks()
                guard flow.verification == nil, flow.error == nil else { return ["feedback crossed a session boundary"] }
                flow.noteVerification()
                flow.error = "Old instructions"
                flow.settingsOpened()
                guard flow.verification == nil, flow.error == nil, !flow.captureAllowed, flow.restartRequired else {
                    return ["verification crossed a new setup"]
                }
            }
        }
        let hint = ScreenRecordingAccessCopy.settingsDetail(access: .unconfirmed, restartRequired: false)
        let retry = ScreenRecordingAccessCopy.settingsDetail(access: .unconfirmed, restartRequired: false,
                                                             verification: .needAnotherWindow)
        let restart = ScreenRecordingAccessCopy.settingsDetail(access: .unconfirmed, restartRequired: true,
                                                               verification: .needAnotherWindow)
        let stale = ScreenRecordingAccessCopy.settingsDetail(access: .stale, restartRequired: true, verification: .stillBlocked)
        let ready = ScreenRecordingAccessCopy.settingsDetail(access: .ready, restartRequired: false, verification: .confirmed)
        guard ready.contains("Access confirmed"), stale.contains("still can’t read"), stale.contains("restart"),
              restart.contains("Restart"), restart.contains("another app’s window"),
              hint.contains("another app’s window"), retry.contains("try again"), hint != retry,
              ScreenRecordingAccessCopy.settingsTitle(access: .unconfirmed, restartRequired: true) == "Restart to finish setup"
        else { return ["access feedback must preserve the result and the next step"] }
        return []
    }

    static func run() -> [String] {
        var failures = checkSession() + checkIdleAccess() + checkRemoval() + checkVerification()
        func check(_ value: Bool, _ name: String) { if !value { failures.append(name) } }
        let flow = ScreenRecordingPermissionFlow(granted: false, appURL: nil)
        check(flow.needsGuidance, "denied permission gates detection")
        flow.settingsOpened()
        flow.record(preflightGranted: true, access: .unconfirmed)
        check(flow.granted && flow.needsGuidance && flow.restartRequired, "grant waits for restart")
        flow.settingsOpened()
        check(flow.restartRequired, "repeated setup preserves restart requirement")
        flow.record(preflightGranted: false, access: .missing)
        check(flow.needsGuidance, "revocation keeps guidance")
        let restarted = ScreenRecordingPermissionFlow(granted: true, appURL: nil)
        check(!restarted.needsGuidance, "fresh process uses granted permission")
        restarted.record(preflightGranted: false, access: .missing)
        check(restarted.needsGuidance, "revocation replaces detection UI")
        let own = Int32(42)
        func window(_ pid: Int32, _ layer: Int, _ name: ScreenCaptureWindowName) -> ScreenCaptureWindowRecord {
            ScreenCaptureWindowRecord(ownerPID: pid, layer: layer, name: name)
        }
        let sampled = ScreenRecordingPermissionFlow(granted: false, appURL: nil)
        var queries = 0, publications = 0
        var grants: [Bool] = []
        sampled.onCaptureChange = { grants.append($0) }
        let observation = sampled.objectWillChange.sink { publications += 1 }
        func windows() -> [ScreenCaptureWindowRecord] {
            queries += 1
            return [window(7, 0, .titled)]
        }
        func sample(granted: Bool) {
            let verdict = ScreenCaptureAccessPolicy.verdict(preflightGranted: granted, windows: windows(), ownPID: own)
            sampled.applyLiveVerdict(verdict, preflightGranted: granted, confirmStaleImmediately: false)
        }
        withExtendedLifetime(observation) {
            for _ in 0..<100 { sample(granted: false) }
            check(queries == 0 && publications == 0 && !sampled.captureAllowed,
                  "unchanged denial neither queries windows nor publishes")
            sampled.settingsOpened()
            sample(granted: true)
            check(sampled.captureAllowed && !sampled.restartRequired && publications > 0,
                  "first confirmed grant clears the restart wait")
            queries = 0
            publications = 0
            for _ in 0..<100 { sample(granted: true) }
            check(queries == 100 && publications == 0 && sampled.captureAllowed,
                  "ready checks still verify live windows without republishing")
            sampled.settingsOpened()
            sample(granted: true)
            check(!sampled.restartRequired, "ready sample clears a new restart wait even when access is unchanged")
            sampled.noteVerification()
            queries = 0
            publications = 0
            sample(granted: false)
            check(queries == 0 && publications > 0 && !sampled.captureAllowed && sampled.verification == nil,
                  "revocation clears a previous confirmation and publishes without querying windows")
            check(grants == [true, false, true, false], "only capture changes invoke the callback, including restart waits")
        }
        check(ScreenCaptureAccessPolicy.verdict(preflightGranted: false, windows: [window(7, 0, .titled)], ownPID: own) == .missing,
              "preflight denial ignores visible window titles")
        check(ScreenCaptureAccessPolicy.verdict(preflightGranted: true, windows: [window(7, 0, .titled)], ownPID: own) == .ready,
              "another app's window title confirms access")
        check(ScreenCaptureAccessPolicy.verdict(preflightGranted: true, windows: [window(7, 0, .absent), window(8, 0, .titled)], ownPID: own) == .ready,
              "one visible foreign title outweighs a stripped window")
        check(ScreenCaptureAccessPolicy.verdict(preflightGranted: true, windows: [window(7, 0, .absent), window(own, 0, .titled)], ownPID: own) == .stale,
              "stripped foreign titles are a stale grant")
        check(ScreenCaptureAccessPolicy.verdict(preflightGranted: true, windows: [window(7, 0, .empty)], ownPID: own) == .ready,
              "an untitled window that still publishes its name means access works")
        check(ScreenCaptureAccessPolicy.verdict(preflightGranted: true, windows: [window(7, 3, .absent), window(own, 0, .titled)], ownPID: own) == .unconfirmed,
              "menu-bar windows and our own titles do not prove or deny access")
        check(ScreenCaptureAccessPolicy.verdict(preflightGranted: true, windows: [], ownPID: own) == .unconfirmed,
              "no other windows leaves the grant unconfirmed")
        let stale = ScreenRecordingPermissionFlow(granted: true, appURL: nil)
        stale.settingsOpened()
        stale.record(preflightGranted: true, access: .stale)
        check(stale.granted && stale.needsGuidance && !stale.captureAllowed && stale.restartRequired, "stale grant blocks detection")
        check(stale.blockedStatus == "Screen Recording needs to be allowed again", "stale grant names the menu status")
        for canRestart in [true, false] {
            check(MenuBarFeedback.blocked(.missing, canRestart: canRestart) == .missing &&
                  MenuBarFeedback.blocked(.stale, canRestart: canRestart) == .stale,
                  "feedback distinguishes a missing grant from a stale one")
            for access in [ScreenRecordingAccess.unconfirmed, .ready] {
                check(MenuBarFeedback.blocked(access, canRestart: canRestart) == (canRestart ? .restart : .updates),
                      "feedback must respect competing updates")
            }
        }
        check(stale.menuActionTitle == "Allow Screen Recording Again…", "stale grant asks to allow screen recording again")
        check(ScreenRecordingAccessCopy.settingsTitle(access: .stale, restartRequired: false) == "Screen Recording needs to be allowed again",
              "settings names a stale grant")
        check(stale.pausedActivity(detectionEnabled: true) == "Detection paused · Screen Recording needs to be allowed again",
              "detection pauses with the stale-grant reason")
        stale.record(preflightGranted: true, access: .ready)
        check(stale.captureAllowed && !stale.needsGuidance && !stale.restartRequired, "confirmed access clears the restart wait")
        check(ScreenRecordingAccessCopy.settingsTitle(access: .ready, restartRequired: false) == "Screen Recording is allowed",
              "confirmed access keeps the allowed title")
        check(ScreenRecordingAccessCopy.settingsDetail(access: .ready, restartRequired: false) == "Nuncid is ready to recognize references on your screen.",
              "confirmed access keeps the ready detail")
        let held = ScreenRecordingPermissionFlow(granted: true, appURL: nil)
        held.record(preflightGranted: true, access: .ready)
        held.applyLiveVerdict(.stale, preflightGranted: true, confirmStaleImmediately: false)
        check(held.access == .ready && held.captureAllowed, "one stale sample keeps a working grant")
        held.applyLiveVerdict(.stale, preflightGranted: true, confirmStaleImmediately: false)
        check(held.access == .stale && !held.captureAllowed, "a second stale sample blocks detection")
        let explicit = ScreenRecordingPermissionFlow(granted: true, appURL: nil)
        explicit.record(preflightGranted: true, access: .ready)
        explicit.applyLiveVerdict(.stale, preflightGranted: true, confirmStaleImmediately: true)
        check(explicit.access == .stale, "verify access commits one stale sample")
        check(ScreenRecordingApprovalReset.arguments == ["reset", "ScreenCapture", AppIdentity.bundleIdentifier],
              "approval reset targets only this app's screen recording entry")
#if DEBUG
        let point = NuncidWindowPlacement.probeCenter ?? NSEvent.mouseLocation
        let overlay = OverlayController()
        overlay.configurePermissionGuide(flow)
        overlay.showExploration([], status: "Should be replaced", near: point)
        check(overlay.debugOnProbeDisplay, "permission guide stays on the probe display")
        check(overlay.debugPermissionGuideVisible, "inspection window replaces normal UI while blocked")
        let ready = ScreenRecordingPermissionFlow(granted: true, appURL: nil)
        overlay.configurePermissionGuide(ready)
        check(!overlay.debugPermissionGuideVisible, "ready session uses normal inspection UI")
        overlay.hide()
        let labeled = OverlayController()
        labeled.setShortcutLabel("F19")
        labeled.showExploration([], status: "Detection on", near: point)
        check(labeled.debugOnProbeDisplay, "shortcut card stays on the probe display")
        check(labeled.debugShortcutLabel == "F19", "exploration footer keeps the saved pin shortcut")
        labeled.setShortcutLabel(nil)
        labeled.setInput("12")
        check(labeled.debugShortcutLabel == nil, "cleared shortcuts stay hidden when card contents change")
        labeled.hide()
#endif
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let settings = CGRect(x: 350, y: 300, width: 720, height: 600)
        let size = CGSize(width: 450, height: 220)
        let below = PermissionHelperPlacement.frame(settings: settings, visible: main, size: size)
        check(below.maxY < settings.minY && main.contains(below), "helper fits below Settings")
        for visible in [main, CGRect(x: -1920, y: -300, width: 1920, height: 1080),
                        CGRect(x: 1440, y: 0, width: 800, height: 600), CGRect(x: 0, y: 0, width: 320, height: 180)] {
            for target: CGRect? in [nil, visible.insetBy(dx: 50, dy: 20), CGRect(x: 9999, y: 9999, width: 800, height: 900)] {
                check(visible.contains(PermissionHelperPlacement.frame(settings: target, visible: visible, size: size)), "helper stays on target display")
            }
        }
        let url = URL(fileURLWithPath: "/Applications/A folder/Nuncid's app.app")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.writeObjects([url as NSURL])
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        check(urls == [url], "drag payload is the exact file URL, including spaces")
        if let executable = Bundle.main.executableURL, AppRelaunch.bundleURL() != nil {
            let child = Process(); let pipe = Pipe()
            let request = Pipe()
            child.standardInput = request
            child.executableURL = executable
            child.arguments = [AppRelaunch.helperFlag, String(getpid())]
            child.standardOutput = pipe; child.standardError = FileHandle.nullDevice
            do {
                try child.run()
                let ready = pipe.fileHandleForReading.availableData
                check(String(data: ready, encoding: .utf8) == "ready\n", "packaged relaunch helper handshake")
                check(child.isRunning, "helper waits while original app lives")
                try request.fileHandleForWriting.close()
                child.waitUntilExit()
                check(child.terminationStatus == 5, "a helper without authorization cannot reopen the app")
            } catch { failures.append("relaunch helper starts from packaged executable") }
        }
        return failures
    }
}
