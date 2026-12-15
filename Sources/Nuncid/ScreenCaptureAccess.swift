import CoreGraphics
import Foundation

/// What a window-list entry says about its title. macOS omits `kCGWindowName`
/// for other apps when Screen Recording is not actually granted, including when
/// System Settings still shows the switch on after the binary changes.
enum ScreenCaptureWindowName: Equatable {
    case absent
    case empty
    case titled
}

struct ScreenCaptureWindowRecord: Equatable {
    var ownerPID: Int32
    var layer: Int
    var name: ScreenCaptureWindowName
}

/// `CGPreflightScreenCaptureAccess` only reports the stored switch. After an
/// update the switch can stay on while the new binary's code directory hash is
/// not the one macOS authorized, so captures of other apps come back empty.
enum ScreenRecordingAccess: Equatable {
    case missing
    case ready
    case stale
    case unconfirmed
}

enum ScreenCaptureAccessPolicy {
    static func verdict(
        preflightGranted: Bool,
        windows: @autoclosure () -> [ScreenCaptureWindowRecord],
        ownPID: Int32
    ) -> ScreenRecordingAccess {
        // Defer the window server query until macOS reports a grant.
        guard preflightGranted else { return .missing }
        let foreign = windows().filter { $0.ownerPID > 0 && $0.ownerPID != ownPID && $0.layer == 0 }
        if foreign.contains(where: { $0.name == .titled }) { return .ready }
        if foreign.contains(where: { $0.name == .absent }) { return .stale }
        if foreign.isEmpty { return .unconfirmed }
        return .ready
    }
}

enum ScreenCaptureAccessProbe {
    static func currentWindows() -> [ScreenCaptureWindowRecord] {
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return [] }
        return infos.map { info in
            let name: ScreenCaptureWindowName
            if let value = info[kCGWindowName as String] as? String {
                name = value.isEmpty ? .empty : .titled
            } else {
                name = .absent
            }
            return ScreenCaptureWindowRecord(
                ownerPID: info[kCGWindowOwnerPID as String] as? pid_t ?? -1,
                layer: info[kCGWindowLayer as String] as? Int ?? -1,
                name: name
            )
        }
    }
}

enum ScreenRecordingApprovalReset {
    enum Outcome: Equatable, Sendable {
        case removed
        case failed
        case cancelled
    }

    static let arguments = ["reset", "ScreenCapture", AppIdentity.bundleIdentifier]

    /// The detached worker may start after the evidence that authorized it
    /// has changed. Check once more immediately before launching the process.
    static func stillStale(read: ScreenSession.Read, preflight: () -> Bool,
                           windows: () -> [ScreenCaptureWindowRecord]) -> Bool {
        guard read.sample(preflight) == true, read.current else { return false }
        let verdict = ScreenCaptureAccessPolicy.verdict(
            preflightGranted: true, windows: windows(), ownPID: ProcessInfo.processInfo.processIdentifier)
        return verdict == .stale && read.current
    }

    static func run(read: ScreenSession.Read) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard AppRelaunch.bundleURL() != nil,
              stillStale(read: read, preflight: CGPreflightScreenCaptureAccess,
                         windows: ScreenCaptureAccessProbe.currentWindows) else { return .cancelled }
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? .removed : .failed
        } catch {
            return .failed
        }
    }
}

enum ScreenRecordingAccessCopy {
    static func settingsTitle(access: ScreenRecordingAccess, restartRequired: Bool) -> String {
        switch access {
        case .stale: return "Screen Recording needs to be allowed again"
        case .missing: return "Allow Screen Recording"
        case .ready, .unconfirmed:
            if restartRequired { return "Restart to finish setup" }
            return access == .ready ? "Screen Recording is allowed" : "Screen Recording is on"
        }
    }

    static func settingsDetail(access: ScreenRecordingAccess, restartRequired: Bool,
                               verification: ScreenRecordingVerification? = nil) -> String {
        switch access {
        case .stale:
            if verification == .stillBlocked {
                return "Nuncid still can’t read other windows. Remove its old approval, add it again in System Settings, then restart."
            }
            return "Screen Recording is on, but Nuncid can’t read other windows. Remove its old approval, add it again, then restart."
        case .missing:
            return "Open settings, drag Nuncid into the list, enable it, then restart."
        case .ready, .unconfirmed:
            if restartRequired {
                if verification == .needAnotherWindow {
                    return "Restart Nuncid to apply the change. To verify first, open another app’s window."
                }
                return "Restart Nuncid to apply the change."
            }
            if access == .ready {
                if verification == .confirmed { return "Access confirmed. Nuncid can read other windows." }
                return "Nuncid is ready to recognize references on your screen."
            }
            if verification == .needAnotherWindow { return "Nuncid couldn’t verify access. Open another app’s window and try again." }
            return "Open another app’s window to verify access."
        }
    }
}

enum ScreenRecordingVerification: Equatable {
    case confirmed
    case needAnotherWindow
    case stillBlocked

    var message: String {
        switch self {
        case .confirmed: return "Access confirmed."
        case .needAnotherWindow: return "Open another app’s window, then verify again."
        case .stillBlocked: return "This version still can’t see other windows."
        }
    }
}
