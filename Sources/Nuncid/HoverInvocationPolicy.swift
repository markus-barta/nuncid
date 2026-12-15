import Foundation

enum ProcessExecutionPolicy {
    static let timeout: TimeInterval = 3
    static let terminationGraceNanoseconds: UInt64 = 125_000_000
    static let killGraceNanoseconds: UInt64 = 125_000_000

    struct Exit {
        let timedOut: Bool
        let signalled: Bool
        let succeeded: Bool
    }

    /// Manage only the lifetime of a child. The caller owns its streams
    /// and any last-moment checks needed before starting it.
    static func run(_ process: Process, timeout: TimeInterval, launch: () throws -> Void) async throws -> Exit {
        try Task.checkCancellation()
        // Attach before launch so even a process that exits immediately wakes
        // the waiter. Finishing a stream is idempotent and survives early exit.
        let (exit, completion) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in completion.finish() }
        do { try launch() } catch {
            completion.finish()
            throw error
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        let timer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            completion.finish()
        }
        // Task cancellation also ends next(). A wake-up alone never releases
        // the lookup slot: confirm termination before reading process status.
        var waiter = exit.makeAsyncIterator()
        _ = await waiter.next()
        timer.cancel()
        let timedOut = process.isRunning && !Task.isCancelled
        if process.isRunning { await terminate(process) }
        let signalled = process.terminationReason == .uncaughtSignal
        let succeeded = !timedOut && !signalled && !Task.isCancelled && process.terminationStatus == 0
        return Exit(timedOut: timedOut, signalled: signalled, succeeded: succeeded)
    }

    private static func terminate(_ process: Process) async {
        if process.isRunning { process.terminate() }
        if process.isRunning { await uncancelledPause(nanoseconds: ProcessExecutionPolicy.terminationGraceNanoseconds) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        while process.isRunning { await uncancelledPause(nanoseconds: ProcessExecutionPolicy.killGraceNanoseconds) }
    }

    private static func uncancelledPause(nanoseconds: UInt64) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds))) {
                continuation.resume()
            }
        }
    }
}
