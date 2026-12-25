#if os(macOS)
    import MawCore
    import MawProtocol
    import MawXPC

    /// A machine that is not stopped. `run` is the registry's generation of its handle, which
    /// changes when the machine starts again.
    public struct RegisteredMachine: Sendable {
        public let status: MachineStatus
        public let run: UInt64
        public let handle: any MachineHandle
    }

    /// A session's claim on a running machine. While a machine has a lease, it keeps running.
    public struct Lease: Hashable, Sendable {
        public let id: UInt64
        public let machine: MachineID
    }

    /// Owns every machine: starts it on its first session, stops it after its last, and ends
    /// its sessions when it stops.
    ///
    /// ```
    /// stopped ──openSession──▶ starting ──agent ready──▶ running ──idle / shutdown──▶ stopping
    ///    ▲                        │ fails                   │ stops unexpectedly         │
    ///    └────────────────────────┴─────────────────────────┴────────────────────────────┘
    /// ```
    ///
    /// Concurrent requests for a machine that is starting wait for that start, and requests
    /// for one that is stopping wait for the stop and then start it again, so that a machine
    /// never runs twice. Transitions happen inside the tasks that start and stop machines,
    /// before anyone waiting on those tasks resumes; code after every `await` re-reads the
    /// state, because the actor may have been re-entered.
    public actor MachineRegistry<C: Clock> where C.Duration == Duration {
        /// Called when a lease ends because its machine stopped, with the reason.
        public typealias LeaseEndHandler = @Sendable (Lease, String) -> Void

        private enum State {
            case stopped
            case starting(any MachineHandle, Task<Result<any MachineHandle, MawError>, Never>)
            case running(any MachineHandle, since: C.Instant)
            case stopping(any MachineHandle, Task<Void, Never>)

            var handle: (any MachineHandle)? {
                switch self {
                case .stopped: nil
                case .starting(let handle, _), .running(let handle, _), .stopping(let handle, _):
                    handle
                }
            }
        }

        private struct Slot {
            var state: State = .stopped
            /// Incremented for every new handle, so that events from an earlier one are ignored.
            var generation: UInt64 = 0
            var leases: [UInt64: LeaseEndHandler] = [:]
            var idleTimer: Task<Void, Never>?
            /// The idle stop's questions that the guest did not answer with "not busy" so far.
            var postponed = Postponement()
            /// The machine has open forwarded connections or running Mac programs, which keep
            /// it running as a lease does (docs/decisions/0029-settings.md, decision 7).
            var busy = false
        }

        /// A row of idle stops that the guest postponed, by being busy or by not answering
        /// (docs/decisions/0031-stopping-a-busy-guest.md).
        private struct Postponement {
            var count = 0
            var reason = ""
            /// Whether the guest did not answer the last time, and for how long that or its
            /// opposite has been so, counted in idle intervals, so that time in which the Mac
            /// sleeps does not count.
            var isSilent: Bool?
            var lasted = Duration.zero
            var isReported = false
            var powerKeyPressed = false
        }

        /// How long a guest may be busy before the daemon warns, and may not answer before the
        /// daemon presses its power key.
        private static var patience: Duration { .seconds(3600) }

        /// Why no machine starts any more, once the daemon exits.
        private var exitReason: String?

        private let clock: C
        /// Sleeps for the idle timers, on `idleClock` if one was given.
        private let sleepWhileIdle: @Sendable (Duration) async throws -> Void
        private let idleTimeout: Duration
        private let factory: MachineFactory
        private let log: DaemonLog
        private let activityChanged: @Sendable (Bool) -> Void
        private let stateChanged: @Sendable () -> Void
        /// The names that installations, exports, and removals hold. A distribution whose name an
        /// export or a removal holds does not start.
        private let operations: DistributionOperations?
        private var slots: [MachineID: Slot] = [:]
        private var nextLeaseID: UInt64 = 1
        /// Leases whose agent connection is being opened. If their machine stops meanwhile,
        /// the reason is kept here for `openSession` to throw, instead of calling `onEnd`.
        private var connecting: [UInt64: String?] = [:]

        /// - Parameters:
        ///   - activityChanged: Called with whether any machine is starting, running, or
        ///     stopping, whenever that may have changed.
        ///   - stateChanged: Called after every change of a machine's state.
        ///   - operations: The names that other operations hold.
        /// `clock` gives the uptimes and the start times; `idleClock`, if given, runs the idle
        /// timers, so that the daemon can leave time asleep out of them alone.
        public init(
            clock: C, idleClock: (any Clock<Duration>)? = nil,
            idleTimeout: Duration = DaemonTimeouts.machineIdle,
            log: DaemonLog = DaemonLog(),
            factory: @escaping MachineFactory,
            activityChanged: @escaping @Sendable (Bool) -> Void = { _ in },
            stateChanged: @escaping @Sendable () -> Void = {},
            operations: DistributionOperations? = nil
        ) {
            self.operations = operations
            self.clock = clock
            if let idleClock {
                sleepWhileIdle = { @Sendable in try await idleClock.sleep(for: $0) }
            } else {
                sleepWhileIdle = { @Sendable in try await clock.sleep(for: $0) }
            }
            self.idleTimeout = idleTimeout
            self.factory = factory
            self.log = log
            self.activityChanged = activityChanged
            self.stateChanged = stateChanged
        }

        // MARK: Sessions

        /// Starts `machine` if needed, takes a lease on it, and opens a session's connection to
        /// its guest agent. `onEnd` runs if the machine stops while the lease is held.
        public func openSession(
            on machine: MachineID, onEnd: @escaping LeaseEndHandler
        ) async throws(MawError) -> (Lease, OwnedDescriptor) {
            while true {
                try await start(machine)
                // The actor may have been re-entered while the machine started.
                guard case .running(let handle, _) = slots[machine]?.state else { continue }
                // The lease comes first, so that the idle timer cannot stop the machine while the
                // connection is being made.
                let lease = addLease(on: machine, onEnd: onEnd)
                connecting[lease.id] = .some(nil)
                let result: Result<OwnedDescriptor, MawError>
                do throws(MawError) {
                    result = .success(try await handle.openSessionConnection())
                } catch {
                    result = .failure(error)
                }
                if case .some(.some(let reason)) = connecting.removeValue(forKey: lease.id) {
                    // The machine stopped while the connection was being made.
                    throw .machineStopped(machine: machine.name, reason: reason)
                }
                switch result {
                case .success(let descriptor):
                    // The agent answers and the machine is in use: a later wait starts anew.
                    slots[machine]?.postponed = Postponement()
                    return (lease, descriptor)
                case .failure(let error):
                    release(lease)
                    throw error
                }
            }
        }

        /// Starts `machine` if it is not running, and returns once it runs. Without a session,
        /// it stops after the idle timeout as usual. The installer and the importer use this for
        /// a new distribution's first boot, while they still hold its name.
        ///
        /// While an export or a removal holds the distribution's name, it throws
        /// `distributionBusy`, also for a machine that runs, so that no new session reaches a
        /// distribution being removed. The check and a start that it allows happen in one turn of
        /// the actor, so that an operation that claims the name and then finds the machine
        /// stopped knows that no start can follow.
        public func start(_ machine: MachineID) async throws(MawError) {
            while true {
                if let exitReason {
                    throw .machineStopped(machine: machine.name, reason: exitReason)
                }
                if case .distribution(let name) = machine,
                    let operation = operations?.operation(on: name),
                    !operation.createsTheDistribution
                {
                    throw .distributionBusy(name, operation: operation)
                }
                switch slots[machine, default: Slot()].state {
                case .stopped:
                    try beginStart(machine)
                case .starting(_, let task):
                    if case .failure(let error) = await task.value {
                        throw error
                    }
                case .stopping(_, let task):
                    await task.value
                case .running:
                    return
                }
            }
        }

        /// Ends a lease. Releasing the last one starts the idle timer. Releasing a lease that
        /// has already ended does nothing.
        public func release(_ lease: Lease) {
            guard slots[lease.machine]?.leases.removeValue(forKey: lease.id) != nil else {
                return
            }
            scheduleIdleStopIfUnused(lease.machine)
        }

        private func addLease(on machine: MachineID, onEnd: @escaping LeaseEndHandler) -> Lease {
            let lease = Lease(id: nextLeaseID, machine: machine)
            nextLeaseID += 1
            slots[machine]?.leases[lease.id] = onEnd
            slots[machine]?.idleTimer?.cancel()
            slots[machine]?.idleTimer = nil
            return lease
        }

        // MARK: Starting

        private func beginStart(_ machine: MachineID) throws(MawError) {
            let handle = try factory(machine)
            var slot = slots[machine, default: Slot()]
            slot.generation += 1
            slot.busy = false
            slot.postponed = Postponement()
            let generation = slot.generation
            log.notice("\(machine): starting")
            let started = clock.now
            slot.state = .starting(
                handle,
                Task {
                    let result: Result<any MachineHandle, MawError>
                    do throws(MawError) {
                        try await handle.start()
                        result = .success(handle)
                    } catch {
                        result = .failure(error)
                    }
                    didFinishStart(machine, generation: generation, result, since: started)
                    return result
                })
            slots[machine] = slot
            activityChanged(true)
            stateChanged()
        }

        private func didFinishStart(
            _ machine: MachineID, generation: UInt64, _ result: Result<any MachineHandle, MawError>,
            since started: C.Instant
        ) {
            guard slots[machine]?.generation == generation else { return }
            switch result {
            case .success(let handle):
                let elapsed = started.duration(to: clock.now)
                log.notice("\(machine): running after \(elapsed.milliseconds) ms")
                slots[machine]?.state = .running(handle, since: clock.now)
                Task { [weak self] in
                    for await reason in handle.unexpectedStops {
                        await self?.didStopUnexpectedly(
                            machine, generation: generation, reason: reason)
                        return
                    }
                }
                if let activity = handle.activity {
                    Task { [weak self] in
                        for await busy in activity.changes {
                            await self?.busyChanged(machine, generation: generation, busy: busy)
                        }
                    }
                }
                // A start that nobody uses, because its requester failed or left, still stops.
                scheduleIdleStopIfUnused(machine)
                stateChanged()
            case .failure(let error):
                log.error("\(machine): failed to start: \(error.description)")
                slots[machine]?.state = .stopped
                reportActivity()
            }
        }

        // MARK: Stopping

        private func didStopUnexpectedly(_ machine: MachineID, generation: UInt64, reason: String) {
            guard var slot = slots[machine], slot.generation == generation,
                case .running = slot.state
            else { return }
            if slot.postponed.powerKeyPressed {
                log.notice("\(machine): stopped after its power key was pressed: \(reason)")
            } else {
                log.error("\(machine): stopped unexpectedly: \(reason)")
            }
            slot.state = .stopped
            slot.idleTimer?.cancel()
            slot.idleTimer = nil
            let ended = slot.leases
            slot.leases = [:]
            slots[machine] = slot
            end(ended, on: machine, reason: reason)
            reportActivity()
        }

        /// Calls each lease's end handler, except for leases still connecting, which
        /// `openSession` fails instead.
        private func end(
            _ leases: [UInt64: LeaseEndHandler], on machine: MachineID, reason: String
        ) {
            for (id, onEnd) in leases {
                if connecting[id] != nil {
                    connecting[id] = .some(reason)
                } else {
                    onEnd(Lease(id: id, machine: machine), reason)
                }
            }
        }

        /// A timeout for the log, such as `60 s` or `500 ms`.
        static func describe(_ timeout: Duration) -> String {
            let milliseconds = timeout.milliseconds
            return milliseconds % 1000 == 0 ? "\(milliseconds / 1000) s" : "\(milliseconds) ms"
        }

        private func busyChanged(_ machine: MachineID, generation: UInt64, busy: Bool) {
            guard slots[machine]?.generation == generation else { return }
            slots[machine]?.busy = busy
            if busy {
                // In use, as with a session: a later wait for the guest starts anew.
                slots[machine]?.postponed = Postponement()
                slots[machine]?.idleTimer?.cancel()
                slots[machine]?.idleTimer = nil
            } else {
                scheduleIdleStopIfUnused(machine)
            }
        }

        /// The machine's idle timeout: its own from the settings it started with, or the
        /// registry's; `nil` for `never`.
        private func idleTimeout(of handle: any MachineHandle) -> Duration? {
            switch handle.idleTimeout ?? .after(idleTimeout) {
            case .after(let timeout): timeout
            case .never: nil
            }
        }

        /// Whether the machine has a forwarded connection or a Mac program. The activity's own
        /// count is read as well as the slot's, which a separate task updates from the
        /// activity's stream and which can be a change behind.
        private func isBusy(_ slot: Slot, _ handle: any MachineHandle) -> Bool {
            slot.busy || handle.activity?.isBusy == true
        }

        private func scheduleIdleStopIfUnused(_ machine: MachineID) {
            guard var slot = slots[machine], slot.leases.isEmpty,
                case .running(let handle, _) = slot.state
            else { return }
            // Read first: whatever begins from here on counts as a use after the timer was set.
            let begins = handle.activity?.begins
            guard !isBusy(slot, handle) else { return }
            slot.idleTimer?.cancel()
            slot.idleTimer = nil
            guard let timeout = idleTimeout(of: handle) else {
                slots[machine] = slot
                return
            }
            let generation = slot.generation
            slot.idleTimer = Task { [sleepWhileIdle] in
                do {
                    try await sleepWhileIdle(timeout)
                } catch {
                    return
                }
                await idleTimerFired(
                    machine, generation: generation, begins: begins, after: timeout)
            }
            slots[machine] = slot
        }

        /// Asks the guest whether a stop would interrupt work that it does by itself, and stops
        /// it if not. Otherwise the idle timer starts again: a guest that is busy, or does not
        /// answer, is never forced off (docs/decisions/0031-stopping-a-busy-guest.md).
        private func idleTimerFired(
            _ machine: MachineID, generation: UInt64, begins: Int?, after timeout: Duration
        ) async {
            guard let handle = unusedHandle(of: machine, generation: generation, since: begins)
            else { return }
            // This task stays the slot's idle timer meanwhile, so that a new session or activity
            // cancels it and the answer no longer counts.
            let answer = await handle.stopReadiness()
            guard !Task.isCancelled,
                unusedHandle(of: machine, generation: generation, since: begins) != nil
            else { return }
            slots[machine]?.idleTimer = nil
            let reason: String
            var isSilent = false
            switch answer {
            case .notBusy:
                log.notice(
                    "\(machine): no session, forwarded connection, or Mac program for "
                        + "\(Self.describe(timeout)), and its guest is not busy")
                _ = await stop(machine, reason: "it was idle")
                return
            case .busy(let obstacle): reason = obstacle.description
            case .unclear(let error):
                reason = "its guest could not say whether it is busy: \(error.description)"
            case .unanswered(let error):
                reason = "its guest did not answer: \(error.description)"
                isSilent = true
            }
            if postpone(machine, reason: reason, isSilent: isSilent, interval: timeout) {
                log.notice("\(machine): has not answered for 60 minutes; pressing its power key")
                do throws(MawError) {
                    try await handle.pressPowerKey()
                } catch {
                    log.error("\(machine): the power key failed: \(error.description)")
                }
            }
            scheduleIdleStopIfUnused(machine)
        }

        /// The handle of a machine that runs, in the given run, with nothing that keeps it
        /// running, and nothing that did since the idle timer was set, when the activity had
        /// counted `begins`. A use that has ended again may not have reached the registry yet: its
        /// changes are on their way (`busyChanged`), and start the timer again.
        private func unusedHandle(of machine: MachineID, generation: UInt64, since begins: Int?)
            -> (any MachineHandle)?
        {
            guard let slot = slots[machine], slot.generation == generation, slot.leases.isEmpty,
                case .running(let handle, _) = slot.state, !isBusy(slot, handle),
                handle.activity?.begins == begins
            else { return nil }
            return handle
        }

        /// Records and logs one postponement: the reason when it is new, and a warning once the
        /// guest has been busy for an hour. Returns whether the power key is to be pressed now.
        private func postpone(
            _ machine: MachineID, reason: String, isSilent: Bool, interval: Duration
        ) -> Bool {
            guard var postponed = slots[machine]?.postponed else { return false }
            postponed.count += 1
            if postponed.isSilent == isSilent {
                postponed.lasted += interval
            } else {
                (postponed.isSilent, postponed.lasted) = (isSilent, .zero)
            }
            log.notice(
                "\(machine): idle stop postponed (\(postponed.count))"
                    + (reason == postponed.reason ? "" : ": \(reason)"))
            postponed.reason = reason
            let isLong = postponed.lasted >= Self.patience
            if isLong, !isSilent, !postponed.isReported {
                postponed.isReported = true
                log.error(
                    "\(machine): busy for 60 minutes, so it keeps running without a session: "
                        + reason)
            }
            let presses = isLong && isSilent && !postponed.powerKeyPressed
            if presses { postponed.powerKeyPressed = true }
            slots[machine]?.postponed = postponed
            return presses
        }

        /// Stops a machine, waiting first for a start in progress. Ends its leases with
        /// `reason`, and returns how many there were, or `nil` if it was not running.
        private func stop(_ machine: MachineID, reason: String) async -> Int? {
            while true {
                guard var slot = slots[machine] else { return nil }
                switch slot.state {
                case .stopped:
                    return nil
                case .starting(_, let task):
                    _ = await task.value
                case .stopping(_, let task):
                    await task.value
                    return nil
                case .running(let handle, _):
                    slot.idleTimer?.cancel()
                    slot.idleTimer = nil
                    let ended = slot.leases
                    slot.leases = [:]
                    let generation = slot.generation
                    let task = Task {
                        let outcome = await handle.stop()
                        log.notice("\(machine): stopped because \(reason); \(outcome)")
                        didFinishStop(machine, generation: generation)
                    }
                    slot.state = .stopping(handle, task)
                    slots[machine] = slot
                    stateChanged()
                    end(ended, on: machine, reason: reason)
                    await task.value
                    return ended.count
                }
            }
        }

        private func didFinishStop(_ machine: MachineID, generation: UInt64) {
            guard slots[machine]?.generation == generation else { return }
            slots[machine]?.state = .stopped
            reportActivity()
        }

        /// Asks whether the machines in `machines`, or every machine with `nil`, may be stopped,
        /// for a stop without `--force` (docs/decisions/0031-stopping-a-busy-guest.md, decision
        /// 10). It waits for the starts in progress when it is called, without asking, and then
        /// asks every machine that runs then at once. A start that begins meanwhile is not waited
        /// for. Returns the answer of each machine that it asked.
        public func stopAnswers(for machines: [MachineID]? = nil) async -> [MachineID: StopAnswer] {
            let listed = machines ?? Array(slots.keys)
            let starts = listed.compactMap {
                machine -> Task<Result<any MachineHandle, MawError>, Never>? in
                guard case .starting(_, let task) = slots[machine]?.state else { return nil }
                log.notice("\(machine): its start is awaited before it is asked whether it is busy")
                return task
            }
            for start in starts { _ = await start.value }
            // Listed again: a machine whose first start began meanwhile has a slot only now.
            let running = (machines ?? Array(slots.keys)).compactMap {
                machine -> (MachineID, any MachineHandle)? in
                guard case .running(let handle, _) = slots[machine]?.state else { return nil }
                return (machine, handle)
            }
            return await withTaskGroup(of: (MachineID, StopAnswer).self) { group in
                for (machine, handle) in running {
                    group.addTask { (machine, await handle.stopReadiness()) }
                }
                var answers: [MachineID: StopAnswer] = [:]
                for await (machine, answer) in group { answers[machine] = answer }
                return answers
            }
        }

        /// Stops every machine, all at the same time, and ends every session with `reason`. With
        /// `forGood`, before the daemon exits, no machine starts any more: the exit would cut it
        /// off.
        public func shutdown(reason: String, forGood: Bool = false) async -> ShutdownSummary {
            if forGood { exitReason = reason }
            var stopped: [MachineID: Int] = [:]
            await withTaskGroup(of: (MachineID, Int?).self) { group in
                for machine in slots.keys {
                    group.addTask { (machine, await self.stop(machine, reason: reason)) }
                }
                for await (machine, ended) in group { stopped[machine] = ended }
            }
            return ShutdownSummary(
                stoppedMachines: stopped.keys.sorted { $0.name < $1.name },
                endedSessions: stopped.values.reduce(0, +))
        }

        /// Stops one machine as `shutdown` stops each, and ends its sessions with `reason`.
        /// Returns once it has stopped. A machine that is stopped stays so, and nothing starts.
        /// One that is stopping is waited for. One that is starting finishes its start first,
        /// because a start cannot be cancelled (`VirtualMachine.forceStop` does nothing while
        /// a machine starts), and is then stopped; if its start fails, it is stopped already.
        public func terminate(_ machine: MachineID, reason: String) async -> TerminateSummary {
            let ended = await stop(machine, reason: reason)
            return TerminateSummary(wasRunning: ended != nil, endedSessions: ended ?? 0)
        }

        // MARK: Status

        /// Whether `machine` is stopped: not starting, running, or stopping.
        /// The number of the machine's current start while it is starting or running; `nil`
        /// while it is stopped or stopping, when the next session starts it again.
        public func currentStart(of machine: MachineID) -> UInt64? {
            guard let slot = slots[machine] else { return nil }
            switch slot.state {
            case .starting, .running: return slot.generation
            case .stopped, .stopping: return nil
            }
        }

        public func isStopped(_ machine: MachineID) -> Bool {
            if case .stopped = slots[machine]?.state ?? .stopped { true } else { false }
        }

        /// Every machine that is not stopped, by name.
        public func status() -> [MachineStatus] {
            machines().map(\.status)
        }

        /// Every machine that is not stopped, by name, with its run and its handle.
        public func machines() -> [RegisteredMachine] {
            slots.compactMap { machine, slot -> RegisteredMachine? in
                let state: MachineStatus.State
                var uptime: UInt64?
                switch slot.state {
                case .stopped:
                    return nil
                case .starting:
                    state = .starting
                case .running(_, let since):
                    state = .running
                    uptime = UInt64(max(0, since.duration(to: clock.now).milliseconds))
                case .stopping:
                    state = .stopping
                }
                guard let handle = slot.state.handle else { return nil }
                let status = MachineStatus(
                    machine: machine, state: state, uptimeMilliseconds: uptime,
                    cpuCount: handle.cpuCount, memoryBytes: handle.memoryBytes,
                    sessionCount: slot.leases.count, share: handle.shareState,
                    unfinishedPackages: handle.unfinishedPackages)
                return RegisteredMachine(status: status, run: slot.generation, handle: handle)
            }
            .sorted { $0.status.machine.name < $1.status.machine.name }
        }

        /// Whether any machine is starting, running, or stopping.
        public var isActive: Bool {
            slots.values.contains {
                if case .stopped = $0.state { false } else { true }
            }
        }

        /// Reports a machine that has stopped.
        private func reportActivity() {
            activityChanged(isActive)
            stateChanged()
        }
    }
#endif
