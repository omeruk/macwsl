import Foundation
import Testing
import os

/// The waits of the shutdown and terminate tests end when their test is cancelled, as a suite's
/// time limit cancels it, so that the limit ends the test with a failure that names it.
@Suite(.timeLimit(.minutes(1))) struct TestWaitTests {
    @Test func aCancelledWaitForAnEventEnds() async {
        let events = StopEvents()
        let waiter = Task { try await events.first { $0 == "never recorded" } }
        waiter.cancel()
        let result = await waiter.result
        #expect(throws: CancellationError.self) { try result.get() }
        events.record("never recorded")
    }

    /// Opens once; a task waiting for it ignores its cancellation.
    final class Gate: Sendable {
        private let state = OSAllocatedUnfairLock(
            initialState: (open: false, waiting: CheckedContinuation<Void, Never>?.none))

        func wait() async {
            await withCheckedContinuation { continuation in
                let openNow = state.withLock { state -> Bool in
                    if state.open { return true }
                    state.waiting = continuation
                    return false
                }
                if openNow { continuation.resume() }
            }
        }

        func open() {
            let waiting = state.withLock { state -> CheckedContinuation<Void, Never>? in
                state.open = true
                defer { state.waiting = nil }
                return state.waiting
            }
            waiting?.resume()
        }
    }

    /// The task waited for ignores its cancellation and is still running when the wait ends.
    @Test func aCancelledWaitForATaskEndsWhileTheTaskRuns() async {
        let gate = Gate()
        let running = Task { () async -> Int in
            await gate.wait()
            return 1
        }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let waiter = Task {
            try await value(of: running) { cancelled.withLock { $0 = true } }
        }
        waiter.cancel()
        let result = await waiter.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(cancelled.withLock { $0 })
        gate.open()
        #expect(await running.value == 1)
    }

    @Test func aWaitForATaskGivesItsValue() async throws {
        let running = Task { () async -> Int in 7 }
        #expect(try await value(of: running) == 7)
    }
}
