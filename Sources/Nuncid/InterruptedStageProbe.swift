#if DEBUG
import AppKit
import Darwin
import Security

/// Exercise Sparkle's loss of the progress agent before final replacement.
/// Keep the synthetic host alive so the ordering is deterministic. This
/// covers the failure branch without logging out or restarting the runner.
@MainActor enum InterruptedStageProbe {
    private static let agentID = "org.sparkle-project.Sparkle.Updater"

    static func run(record: @escaping (String) -> Void) async {
        let host = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let root = host.deletingLastPathComponent().deletingLastPathComponent()
        let files = FileManager.default
        let temporary = files.temporaryDirectory.resolvingSymlinksInPath()
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
              ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
              root.deletingLastPathComponent().path == temporary.path,
              root.lastPathComponent.hasPrefix("nuncid-update-integration-"),
              host.path == root.appendingPathComponent("installed/Nuncid.app").path,
              let id = Bundle.main.bundleIdentifier,
              id.range(of: #"^at\.markusbarta\.nuncid\.update-fixture\.[a-f0-9]{32}$"#, options: .regularExpression) != nil,
              let cache = files.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            record("outside-disposable-fixture")
            Darwin.exit(1)
        }

        let installation = cache.appendingPathComponent(id).appendingPathComponent("org.sparkle-project.Sparkle/Installation")
        let agent = host.appendingPathComponent("Contents/Frameworks/Sparkle.framework/Versions/Current/Updater.app")
            .resolvingSymlinksInPath()
        let binary = agent.appendingPathComponent("Contents/MacOS/Updater")
        guard agent.path.hasPrefix(host.path + "/Contents/Frameworks/Sparkle.framework/Versions/"),
              binary.resolvingSymlinksInPath().path == binary.path,
              Bundle(url: agent)?.bundleIdentifier == agentID else {
            record("invalid-fixture-helper")
            Darwin.exit(1)
        }

        func candidates() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: agentID).filter {
                $0.bundleURL?.resolvingSymlinksInPath().path == agent.path &&
                    $0.executableURL?.resolvingSymlinksInPath().path == binary.path && !$0.isTerminated
            }
        }
        let deadline = ContinuousClock.now + .seconds(15)
        var candidate: (NSRunningApplication, UInt64)?
        while ContinuousClock.now < deadline {
            let matches = candidates()
            guard matches.count <= 1 else { break }
            if let app = matches.first, app.isFinishedLaunching {
                guard let started = startTime(app.processIdentifier) else { break }
                candidate = (app, started)
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let (helper, started) = candidate, let hostStart = startTime(getpid()), started >= hostStart,
              let folders = try? files.contentsOfDirectory(atPath: installation.path), folders.count == 1,
              let staged = folders.first, !staged.hasPrefix(".") else {
            record("missing-unique-fixture-stage-or-helper")
            Darwin.exit(1)
        }

        // Address this NSRunningApplication instance, never a PID or name
        // alone. Recheck identity after validation, without an actor yield.
        let pid = helper.processIdentifier
        let current = candidates()
        guard current.count == 1, current[0].isEqual(helper),
              matchesSignedAgent(pid, at: agent),
              let same = NSRunningApplication(processIdentifier: pid), same.isEqual(helper),
              same.bundleIdentifier == agentID,
              same.bundleURL?.resolvingSymlinksInPath().path == agent.path,
              same.executableURL?.resolvingSymlinksInPath().path == binary.path,
              !helper.isTerminated, startTime(pid) == started, helper.terminate() else {
            record("unverified-fixture-helper-or-quit-failed")
            Darwin.exit(1)
        }

        let clearedBy = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < clearedBy {
            if helper.isTerminated, let contents = try? files.contentsOfDirectory(atPath: installation.path),
               contents.isEmpty {
                record("interrupted-stage-cleared")
                NSApp.terminate(nil)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        record("stage-not-cleared")
        Darwin.exit(1)
    }

    // LaunchServices may not know the launch date of either process.
    // Bind the live PID to its kernel start time across both checks.
    private static func startTime(_ pid: pid_t) -> UInt64? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_start_tvsec > 0,
              info.pbi_start_tvusec < 1_000_000,
              info.pbi_start_tvsec <= (UInt64.max - info.pbi_start_tvusec) / 1_000_000 else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    private static func matchesSignedAgent(_ pid: pid_t, at url: URL) -> Bool {
        let flags = SecCSFlags(rawValue: 0)
        var expected: SecStaticCode?
        var requirement: SecRequirement?
        var live: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &expected) == errSecSuccess, let expected,
              SecStaticCodeCheckValidity(expected, flags, nil) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(expected, flags, &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, flags, &live) == errSecSuccess, let live,
              SecCodeCheckValidity(live, flags, requirement) == errSecSuccess else { return false }
        return true
    }
}
#endif
