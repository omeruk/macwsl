#if os(macOS)
    import os

    /// A clock that stands still while it is paused, for the idle timers: the daemon pauses it
    /// from the Mac's `willSleep` until its wake (docs/decisions/0030-guest-settings-and-lifecycle.md,
    /// decision 13). A timer sleeping on it keeps the time it had left, and one that starts
    /// while it is paused begins to count at the resume.
    public final class PausableClock<Base: Clock>: Clock, Sendable where Base.Duration == Duration {
        public struct Instant: InstantProtocol {
            /// The time that has passed on this clock since it was created.
            var offset: Duration

            public func advanced(by duration: Duration) -> Instant {
                Instant(offset: offset + duration)
            }

            public func duration(to other: Instant) -> Duration {
                other.offset - offset
            }

            public static func < (lhs: Instant, rhs: Instant) -> Bool {
                lhs.offset < rhs.offset
            }
        }

        private struct State {
            /// The base clock's time at the pause, while paused.
            var pausedAt: Base.Instant?
            /// The time that every earlier pause took on the base clock.
            var pausedTotal: Duration = .zero
            /// Incremented at every pause and resume, so that a sleeper sees each change.
            var epoch: UInt64 = 0
            var nextWaiter: UInt64 = 0
            var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
        }

        private let base: Base
        private let origin: Base.Instant
        private let state = OSAllocatedUnfairLock(uncheckedState: State())

        public init(base: Base) {
            self.base = base
            origin = base.now
        }

        public var now: Instant {
            state.withLockUnchecked { instant(in: $0) }
        }

        public var minimumResolution: Duration { base.minimumResolution }

        public var isPaused: Bool {
            state.withLockUnchecked { $0.pausedAt != nil }
        }

        /// Stops the clock. Does nothing while it is paused.
        public func pause() {
            let woken = state.withLockUnchecked { state -> [CheckedContinuation<Void, Never>] in
                guard state.pausedAt == nil else { return [] }
                state.pausedAt = base.now
                return Self.changed(&state)
            }
            for waiter in woken { waiter.resume() }
        }

        /// Starts the clock again. Does nothing while it runs.
        public func resume() {
            let woken = state.withLockUnchecked { state -> [CheckedContinuation<Void, Never>] in
                guard let pausedAt = state.pausedAt else { return [] }
                state.pausedTotal += pausedAt.duration(to: base.now)
                state.pausedAt = nil
                return Self.changed(&state)
            }
            for waiter in woken { waiter.resume() }
        }

        /// Sleeps until this clock reaches `deadline`: on the base clock while it runs, and not
        /// at all while it is paused.
        public func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
            while true {
                try Task.checkCancellation()
                let (paused, remaining, epoch) = state.withLockUnchecked {
                    ($0.pausedAt != nil, instant(in: $0).duration(to: deadline), $0.epoch)
                }
                if paused {
                    await waitForChange(after: epoch)
                    continue
                }
                guard remaining > .zero else { return }
                // The base clock's sleep, cut short by a pause.
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { [base] in try await base.sleep(for: remaining) }
                    group.addTask { await self.waitForChange(after: epoch) }
                    _ = try await group.next()
                    group.cancelAll()
                }
            }
        }

        private func instant(in state: State) -> Instant {
            Instant(offset: origin.duration(to: state.pausedAt ?? base.now) - state.pausedTotal)
        }

        private static func changed(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
            state.epoch += 1
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }

        /// Returns once the clock has been paused or resumed since `epoch`, or the task is
        /// cancelled.
        private func waitForChange(after epoch: UInt64) async {
            let id = state.withLockUnchecked { state -> UInt64 in
                state.nextWaiter += 1
                return state.nextWaiter
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let resumeNow = state.withLockUnchecked { state -> Bool in
                        if state.epoch != epoch || Task.isCancelled { return true }
                        state.waiters[id] = continuation
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                state.withLockUnchecked { $0.waiters.removeValue(forKey: id) }?.resume()
            }
        }
    }
#endif
