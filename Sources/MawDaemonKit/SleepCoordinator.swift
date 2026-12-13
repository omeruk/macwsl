#if os(macOS)
    import AppKit
    import MawCore
    import MawProtocol
    import MawXPC
    import os

    /// What the daemon does when the Mac sleeps and wakes
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decisions 13 to 17):
    ///
    /// - from `willSleep`, the idle timers stand still, until `didWake`, or failing that until the
    ///   screen is unlocked or five minutes have passed awake without a clock gap;
    /// - after `didWake` and after each clock gap, each running machine's clock is set;
    /// - before a sleep, nothing else is done.
    ///
    /// A simulated sleep, for the tests, pauses one machine and stops the timers while it lasts.
    public actor SleepCoordinator {
        /// How long the timers stay stopped awake, without a clock gap, when `didWake` does not
        /// arrive. The dark wakes that phase 12's Part 1 saw lasted about 10 to 12 s each.
        public static let wakeFallback = Duration.seconds(300)
        /// The longest simulated sleep, in seconds.
        public static let simulatedSleepLimit = 1...600
        /// How late a simulated sleep's wait may end. Without a tolerance, Dispatch may end a
        /// wait up to a tenth of its length late, which made a simulated sleep of 30 s last up to
        /// 1.5 s longer.
        public static let simulatedSleepTolerance = Duration.milliseconds(10)

        /// What NSWorkspace and the screen lock report, in the order they arrive.
        public enum PowerEvent: Sendable, Equatable {
            case willSleep
            case didWake
            case screenUnlocked
        }

        /// One machine's clock after a wake: what the agent did, and when its reply came.
        public struct ClockResult: Sendable {
            public var machine: MachineID
            /// The handle that was asked, so that a result matches one start of the machine.
            public var handle: ObjectIdentifier
            public var adjustment: ClockAdjustment?
            public var completed: ContinuousClock.Instant
        }

        private let pauseTimers: @Sendable () -> Void
        private let resumeTimers: @Sendable () -> Void
        private let runningMachines: @Sendable () async -> [any MachineHandle]
        /// Sleeps for awake time only, as `SuspendingClock` does, for the fallback.
        private let sleepAwake: @Sendable (Duration) async throws -> Void
        /// Waits while a machine is paused for a simulated sleep.
        private let waitWhilePaused: @Sendable (Duration) async throws -> Void
        private let log: DaemonLog

        /// Between `willSleep` and its wake.
        private var macAsleep = false
        /// The machines whose simulated sleep holds the timers: from before the pause until the
        /// resume.
        private var simulated: Set<MachineID> = []
        /// The machines with a simulated sleep in progress, until the call ends, so that a second
        /// one is refused also while the first sets the clocks.
        private var sleeping: Set<MachineID> = []
        private var timersPaused = false
        private var fallback: Task<Void, Never>?
        private var fallbackGeneration: UInt64 = 0

        /// - Parameters:
        ///   - pauseTimers: Stops the idle timers' clock.
        ///   - resumeTimers: Starts it again.
        ///   - runningMachines: The machines that run, whose clocks a wake sets.
        ///   - sleepAwake: Sleeps for awake time, for the fallback of five minutes.
        ///   - waitWhilePaused: Waits for the duration of a simulated sleep.
        public init(
            pauseTimers: @escaping @Sendable () -> Void,
            resumeTimers: @escaping @Sendable () -> Void,
            runningMachines: @escaping @Sendable () async -> [any MachineHandle],
            sleepAwake: @escaping @Sendable (Duration) async throws -> Void,
            waitWhilePaused: @escaping @Sendable (Duration) async throws -> Void = {
                try await ContinuousClock().sleep(
                    for: $0, tolerance: SleepCoordinator.simulatedSleepTolerance)
            },
            log: DaemonLog = DaemonLog()
        ) {
            self.waitWhilePaused = waitWhilePaused
            self.pauseTimers = pauseTimers
            self.resumeTimers = resumeTimers
            self.runningMachines = runningMachines
            self.sleepAwake = sleepAwake
            self.log = log
        }

        /// The idle timers of `registry` on `clock`, which the registry and the daemon's
        /// lifetime use as their idle clock.
        public init<C: Clock>(
            timers clock: PausableClock<SuspendingClock>, registry: MachineRegistry<C>,
            log: DaemonLog
        ) {
            self.init(
                pauseTimers: { clock.pause() }, resumeTimers: { clock.resume() },
                runningMachines: {
                    await registry.machines().filter { $0.status.state == .running }.map(\.handle)
                },
                sleepAwake: { try await SuspendingClock().sleep(for: $0) }, log: log)
        }

        // MARK: The Mac's sleep

        /// Handles each event in the order it arrives, until the stream ends. The notifications
        /// come on the main thread, and one stream keeps their order, which a task per event
        /// would not: a `willSleep` handled after its `didWake` would stop the timers on an awake
        /// Mac until the fallback.
        public func run(_ events: AsyncStream<PowerEvent>) async {
            for await event in events {
                switch event {
                case .willSleep: willSleep()
                case .didWake: await didWake()
                case .screenUnlocked: screenUnlocked()
                }
            }
        }

        /// The Mac is going to sleep (NSWorkspace's `willSleep`).
        public func willSleep() {
            log.notice("the Mac is going to sleep")
            guard !macAsleep else { return }
            macAsleep = true
            applyTimers(because: "the Mac is going to sleep")
            startFallback()
        }

        /// The Mac woke (NSWorkspace's `didWake`): the timers go on, and the clocks are set.
        @discardableResult
        public func didWake() async -> [ClockResult] {
            log.notice("the Mac woke")
            endMacSleep(because: "the Mac woke")
            return await setClocks()
        }

        /// The screen was unlocked: the timers go on, if `didWake` has not yet arrived.
        public func screenUnlocked() {
            guard macAsleep else { return }
            endMacSleep(because: "the screen was unlocked without a wake notification")
        }

        /// The clocks differed by `gap` more than at the last check: the Mac slept, perhaps only
        /// for a dark wake, which brings no notification. The clocks are set, and the fallback's
        /// five minutes begin again.
        @discardableResult
        public func clockGap(_ gap: Duration) async -> [ClockResult] {
            log.notice("the Mac slept for \(gap.milliseconds) ms (clock gap)")
            if macAsleep { startFallback() }
            return await setClocks()
        }

        private func endMacSleep(because reason: String) {
            guard macAsleep else { return }
            macAsleep = false
            fallback?.cancel()
            fallback = nil
            applyTimers(because: reason)
        }

        private func startFallback() {
            fallback?.cancel()
            fallbackGeneration += 1
            let generation = fallbackGeneration
            fallback = Task { [sleepAwake] in
                do {
                    try await sleepAwake(Self.wakeFallback)
                } catch {
                    return
                }
                fallbackExpired(generation)
            }
        }

        private func fallbackExpired(_ generation: UInt64) {
            guard generation == fallbackGeneration, macAsleep else { return }
            fallback = nil
            endMacSleep(
                because: "\(Self.wakeFallback.milliseconds / 60000) minutes passed awake "
                    + "without a wake notification")
        }

        /// Stops or starts the timers' clock to match what holds it.
        private func applyTimers(because reason: String) {
            let pause = macAsleep || !simulated.isEmpty
            guard pause != timersPaused else { return }
            timersPaused = pause
            if pause {
                pauseTimers()
                log.notice("the idle timers stop: \(reason)")
            } else {
                resumeTimers()
                log.notice("the idle timers go on: \(reason)")
            }
        }

        /// Sets the clock of every running machine, all at once, and returns what each agent did.
        private func setClocks() async -> [ClockResult] {
            let machines = await runningMachines()
            return await withTaskGroup(of: ClockResult.self) { group in
                for handle in machines {
                    group.addTask {
                        let adjustment = await handle.setClock()
                        return ClockResult(
                            machine: handle.machine, handle: ObjectIdentifier(handle),
                            adjustment: adjustment,
                            completed: ContinuousClock.now)
                    }
                }
                var results: [ClockResult] = []
                for await result in group { results.append(result) }
                return results.sorted { $0.machine.name < $1.machine.name }
            }
        }

        // MARK: The simulated sleep

        /// Pauses `handle`'s machine for `seconds`, with the timers stopped, then resumes it and
        /// sets every running machine's clock as after a wake. The resume follows the pause even
        /// if the task is cancelled, which only cuts the wait short; the caller runs this on a
        /// task of its own, so that a client that leaves does not cancel it.
        public func simulateSleep(of handle: any MachineHandle, name: DistroName, seconds: Int)
            async throws(SimulatedSleepFailure) -> SimulatedSleepResult
        {
            let machine = handle.machine
            guard Self.simulatedSleepLimit.contains(seconds) else {
                throw .refused(.durationOutOfRange(seconds: seconds))
            }
            guard !sleeping.contains(machine) else {
                throw .refused(.alreadySleeping(name))
            }
            sleeping.insert(machine)
            simulated.insert(machine)
            applyTimers(because: "a simulated sleep of \(machine) begins")
            defer {
                sleeping.remove(machine)
                simulated.remove(machine)
                applyTimers(because: "the simulated sleep of \(machine) ended")
            }
            let clock = ContinuousClock()
            do throws(MawError) {
                try await handle.pause()
            } catch {
                throw .failed(error)
            }
            let paused = clock.now
            log.notice("\(machine): paused for a simulated sleep of \(seconds) s")
            // The wait ends early if the pause ends otherwise, as when a stop resumes the machine.
            let stoppedMeanwhile = await withTaskGroup(of: Bool.self) { group in
                group.addTask { [waitWhilePaused] in
                    try? await waitWhilePaused(.seconds(seconds))
                    return false
                }
                group.addTask {
                    await handle.pauseEnded()
                    return !Task.isCancelled
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            if stoppedMeanwhile {
                log.notice("\(machine): stopped during its simulated sleep")
                throw .failed(.vmFailed(reason: "\(name) stopped during the simulated sleep"))
            }
            do throws(MawError) {
                try await handle.resume()
            } catch {
                throw .resumeFailed(error)
            }
            let resumed = clock.now
            let resumedUptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            log.notice(
                "\(machine): resumed after \(paused.duration(to: resumed).milliseconds) ms")
            simulated.remove(machine)
            applyTimers(because: "the simulated sleep of \(machine) ended")
            let mine = await setClocks().first { $0.handle == ObjectIdentifier(handle) }
            return SimulatedSleepResult(
                pausedMilliseconds: UInt64(max(0, paused.duration(to: resumed).milliseconds)),
                offsetNanoseconds: mine?.adjustment?.offsetNanoseconds,
                clockSet: mine?.adjustment?.adjusted ?? false,
                correctionMilliseconds: mine.flatMap {
                    $0.adjustment == nil
                        ? nil : UInt64(max(0, resumed.duration(to: $0.completed).milliseconds))
                }, resumedAtUptimeNanoseconds: resumedUptime)
        }
    }

    /// Why a simulated sleep did not complete: refused before the pause, failed before the
    /// resume, or failed to resume, which leaves the machine paused.
    public enum SimulatedSleepFailure: Error, Sendable {
        case refused(SimulatedSleepRefusal)
        case failed(MawError)
        case resumeFailed(MawError)
    }

    /// Watches for clock gaps: a difference between the time that `ContinuousClock` and
    /// `SuspendingClock` have advanced since the last check, which only time asleep makes. A
    /// gap above `threshold` counts as a sleep. A pure type: the readings come from outside.
    public struct ClockGapDetector: Sendable {
        /// The same as the agent's own threshold for setting the clock
        /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 14).
        public static let threshold = AgentProtocol.clockThreshold
        /// How often the daemon checks, on `ContinuousClock`, so that its first check after a
        /// wake comes at once.
        public static let interval = Duration.seconds(2)
        /// How long reading both clocks may take for the reading to count.
        static let readingLimit = Duration.milliseconds(5)

        private var last: (continuous: Duration, suspending: Duration)?

        public init() {}

        /// The gap since the last reading, if it is above the threshold. Each reading is the time
        /// each clock has advanced since a fixed instant of its own.
        public mutating func check(continuous: Duration, suspending: Duration) -> Duration? {
            defer { last = (continuous, suspending) }
            guard let last else { return nil }
            let gap = (continuous - last.continuous) - (suspending - last.suspending)
            return gap > Self.threshold ? gap : nil
        }

        /// Checks every `interval` until the task is cancelled, and calls `onGap` for each gap.
        public static func watch(onGap: @escaping @Sendable (Duration) async -> Void) async {
            let continuous = ContinuousClock()
            let suspending = SuspendingClock()
            let continuousOrigin = continuous.now
            let suspendingOrigin = suspending.now
            var detector = ClockGapDetector()
            while !Task.isCancelled {
                // A reading counts only if the thread ran between the two clocks' readings:
                // a preemption there would look like a gap.
                let before = continuous.now
                let suspendingNow = suspending.now
                let after = continuous.now
                if before.duration(to: after) < Self.readingLimit,
                    let gap = detector.check(
                        continuous: continuousOrigin.duration(to: before),
                        suspending: suspendingOrigin.duration(to: suspendingNow))
                {
                    await onGap(gap)
                }
                try? await continuous.sleep(for: interval)
            }
        }
    }

    /// Observes NSWorkspace's `willSleep` and `didWake` notifications on the main thread, for as
    /// long as it lives.
    public final class PowerNotificationMonitor: Sendable {
        private let observers: OSAllocatedUnfairLock<(NotificationCenter, [NSObjectProtocol])>

        /// Registers the observers. NSWorkspace delivers them on the main thread, which `mawd`
        /// runs; phase 12's Part 1 saw both arrive there.
        @MainActor
        public init(
            willSleep: @escaping @Sendable () -> Void, didWake: @escaping @Sendable () -> Void
        ) {
            let center = NSWorkspace.shared.notificationCenter
            let sleep = center.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
            ) { _ in willSleep() }
            let wake = center.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
            ) { _ in didWake() }
            observers = OSAllocatedUnfairLock(uncheckedState: (center, [sleep, wake]))
        }

        deinit {
            observers.withLockUnchecked { registered in
                for observer in registered.1 { registered.0.removeObserver(observer) }
            }
        }
    }
#endif
