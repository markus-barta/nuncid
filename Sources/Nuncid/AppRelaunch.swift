import AppKit
import Darwin

/// A second invocation of this exact executable waits for the old process to
/// exit before asking Launch Services to reopen this exact app bundle.
@MainActor enum AppRelaunch {
    static let helperFlag = "--relaunch-after-exit"

    nonisolated static func bundleURL(_ bundle: Bundle = .main) -> URL? {
        let url = bundle.bundleURL.standardizedFileURL
        guard url.pathExtension == "app", bundle.bundleIdentifier == AppIdentity.bundleIdentifier,
              let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return url
    }

    static func runHelperIfRequested() -> Bool {
        guard CommandLine.arguments.contains(helperFlag) else { return false }
        guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == helperFlag,
              let parent = Int32(CommandLine.arguments[2]), parent > 1,
              parent == getppid(), let app = bundleURL() else { Darwin.exit(2) }
        // Signal readiness only after validating the parent and launch target.
        FileHandle.standardOutput.write(Data("ready\n".utf8))
        // The parent might quit for another reason (including Sparkle)
        // while we prepare. EOF or a timeout is never consent to relaunch.
        var request = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        var proceed: UInt8 = 0
        guard poll(&request, 1, 10_000) > 0, Darwin.read(STDIN_FILENO, &proceed, 1) == 1,
              proceed == 1 else { Darwin.exit(5) }
        let deadline = Date().addingTimeInterval(20)
        while kill(parent, 0) == 0 {
            guard Date() < deadline else { Darwin.exit(3) }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = ["-n", app.path]
        do {
            try opener.run()
            opener.waitUntilExit()
            guard opener.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        } catch {
            let application = NSApplication.shared
            application.setActivationPolicy(.accessory)
            let alert = NSAlert()
            alert.messageText = "Nuncid couldn’t reopen"
            alert.informativeText = "Your settings are saved. Open Nuncid again from its installation folder."
            alert.addButton(withTitle: "Show Nuncid")
            alert.runModal()
            NSWorkspace.shared.activateFileViewerSelecting([app])
            Darwin.exit(4)
        }
        Darwin.exit(0)
    }
}

@MainActor final class PermissionRestarter {
    private var helper: Process?
    private var timeout: DispatchWorkItem?
    private var cancelPending: (() -> Void)?

    func cancelPreparation() {
        cancelPending?()
    }

    func restart(allowed: @escaping @MainActor () -> Bool, onFailure: @escaping (String?) -> Void) {
        guard helper == nil else { return }
        guard AppRelaunch.bundleURL() != nil, let executable = Bundle.main.executableURL else {
            onFailure("Open the installed Nuncid.app to restart automatically."); return
        }
        guard UserDefaults.standard.synchronize() else {
            onFailure("Your settings couldn’t be saved. Please try again before quitting."); return
        }
        let process = Process()
        let output = Pipe()
        let request = Pipe()
        let writer = request.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            onFailure("Restart couldn’t be prepared. Please try again."); return
        }
        process.standardInput = request
        process.executableURL = executable
        process.arguments = [AppRelaunch.helperFlag, String(getpid())]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        helper = process
        func cancel(_ message: String?) {
            cancelPending = nil
            self.timeout?.cancel(); self.timeout = nil
            output.fileHandleForReading.readabilityHandler = nil
            try? writer.close()
            if process.isRunning { process.terminate() }
            helper = nil
            onFailure(message)
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            Task { @MainActor in
                guard let self, self.helper === process else { return }
                if String(data: data, encoding: .utf8) == "ready\n" {
                    self.timeout?.cancel(); self.timeout = nil
                    handle.readabilityHandler = nil
                    // Recheck on the main actor immediately before committing
                    // to the restart. Only one process should own reopening.
                    guard allowed() else { cancel(nil); return }
                    self.cancelPending = nil
                    do { try writer.write(contentsOf: Data([1])) }
                    catch { cancel("The restart helper stopped. Please try again."); return }
                    NSApp.terminate(nil)
                }
            }
        }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.helper === process else { return }
            cancel("Restart couldn’t be prepared. Nuncid is still open. Please try again.")
        }
        self.timeout = timeout
        cancelPending = { cancel(nil) }
        do {
            try process.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
        } catch {
            timeout.perform()
        }
    }
}
