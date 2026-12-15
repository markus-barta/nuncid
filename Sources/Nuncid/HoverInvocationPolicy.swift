import Foundation
import os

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
        let grace = GraceTimer(initialState: nil)
        process.terminationHandler = { _ in
            let timer = grace.withLock { $0 }
            timer?.cancel()
            completion.finish()
        }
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
        if process.isRunning { await terminate(process, grace: grace) }
        let signalled = process.terminationReason == .uncaughtSignal
        let succeeded = !timedOut && !signalled && !Task.isCancelled && process.terminationStatus == 0
        return Exit(timedOut: timedOut, signalled: signalled, succeeded: succeeded)
    }

    private typealias GraceTimer = OSAllocatedUnfairLock<Task<Void, Never>?>

    private static func terminate(_ process: Process, grace: GraceTimer) async {
        func wait(_ nanoseconds: UInt64) async {
            // The caller may already be cancelled. Only a confirmed child
            // exit should shorten this independent grace period.
            let timer = Task {
                do { try await Task.sleep(nanoseconds: nanoseconds) }
                catch { return }
            }
            grace.withLock { $0 = timer }
            // Exit may have beaten registration of this particular timer.
            if !process.isRunning { timer.cancel() }
            await timer.value
        }

        if process.isRunning { process.terminate() }
        if process.isRunning { await wait(terminationGraceNanoseconds) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        while process.isRunning { await wait(killGraceNanoseconds) }
    }
}
