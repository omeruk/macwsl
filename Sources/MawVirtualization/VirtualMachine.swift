#if os(macOS)
    import Dispatch
    import Foundation
    import MawCore
    import MawProtocol
    import Virtualization
    import os

    /// One Linux virtual machine.
    ///
    /// The actor's executor is the serial dispatch queue that its `VZVirtualMachine` was created
    /// with. Virtualization.framework requires every call to come from that queue, and actor
    /// isolation guarantees exactly that: every isolated method runs on the queue, and the
    /// framework's completion handlers and delegate callbacks arrive on it too.
    /// docs/decisions/0004-vm-actor-executor.md records the design.
    ///
    /// An instance boots once. To boot again, create a new instance.
    public actor VirtualMachine {
        public enum State: Sendable, Equatable {
            case stopped
            case starting
            case running
            case stopping
            case error(MawError)
        }

        /// How `stop(within:)` ended.
        public enum StopOutcome: Sendable, Equatable {
            /// The virtual machine was not running.
            case alreadyStopped
            /// The guest powered off after being asked to.
            case clean(after: Duration, via: StopRequest)
            /// The guest did not stop in time, or could not be asked to, and was stopped forcibly.
            case forced(after: Duration)
        }

        /// How the guest was asked to power off.
        public enum StopRequest: Sendable, Equatable, CustomStringConvertible {
            /// The guest agent's `shutdown` request.
            case agent
            /// Virtualization.framework's `requestStop()`, the guest's power key, used when the
            /// agent cannot be asked.
            case stopRequest
            /// The guest powered off on its own while a request was outstanding.
            case guest

            public var description: String {
                switch self {
                case .agent: "the guest agent"
                case .stopRequest: "a stop request"
                case .guest: "the guest itself"
                }
            }
        }

        /// How long `stop(within:)` waits for a connection to the agent, which is normally
        /// already listening.
        static let agentShutdownConnectTimeout = Duration.seconds(1)
        /// How long `stop(within:)` waits for the agent to acknowledge `shutdown`.
        static let agentShutdownReplyTimeout = Duration.seconds(2)
        /// How often `connectToAgent(timeout:)` retries while the agent is not listening yet.
        static let agentConnectRetryInterval = Duration.milliseconds(20)

        /// Where the console's output goes besides the console log, and where its input comes
        /// from. With neither, the console is only logged.
        public struct ConsoleIO: Sendable {
            public var input: FileHandle?
            public var output: FileHandle?

            public init(input: FileHandle? = nil, output: FileHandle? = nil) {
                self.input = input
                self.output = output
            }
        }

        public nonisolated let name: String
        public nonisolated let configuration: VMConfiguration
        /// Every state change, in order. Finishes after the final `stopped` or `error` state.
        /// Bounded: a consumer that falls more than 32 changes behind loses the oldest.
        public nonisolated let states: AsyncStream<State>
        /// Lines of guest console output. Bounded; see `Console` for the back-pressure policy.
        public nonisolated var consoleLines: AsyncStream<String> { console.lines }
        public nonisolated var consoleLogURL: URL { console.logURL }

        /// Appends a line from the daemon to the machine's console log, marked `[mawd]`.
        public nonisolated func noteInConsole(_ message: String) {
            console.note(message)
        }
        /// Admits the connections that the agent dials for sessions, on
        /// `AgentProtocol.dialBackPort`.
        public nonisolated let dialBackGate: DialBackGate
        /// Admits the connections that the agent dials for forwarded connections, on
        /// `AgentProtocol.forwardingPort`. A gate of its own, so that forwarded connections
        /// and sessions never take each other's places (docs/decisions/0023).
        public nonisolated let forwardingGate: DialBackGate
        /// Admits the connections that the agent dials for the streams of Mac programs, on
        /// `AgentProtocol.interopStreamPort`, with budgets of their own (docs/decisions/0025).
        public nonisolated let interopGate: DialBackGate

        public private(set) var state: State = .stopped

        private let queue: DispatchSerialQueue
        /// The guest's console: its log, its lines, and its output. Internal for tests.
        let console: Console
        private let stateContinuation: AsyncStream<State>.Continuation
        private var machine: VZVirtualMachine?
        private var delegate: Delegate?
        private var dialBackListener: (VZVirtioSocketListener, DialBackListenerDelegate)?
        private var forwardingListener: (VZVirtioSocketListener, DialBackListenerDelegate)?
        private var interopListener: (VZVirtioSocketListener, DialBackListenerDelegate)?
        private var hasStarted = false
        /// Whether `pause()` paused the machine, for a simulated sleep.
        private var isPaused = false
        /// Whether a pause or a resume is in progress; a stop waits for it to finish.
        private var pausing = false
        private var resuming = false
        private var transitionWaiters: [CheckedContinuation<Void, Never>] = []
        /// Those waiting in `pauseEnded()`.
        private var pauseEndWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        private var stopWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        private let logger = Logger.virtualization

        public nonisolated var unownedExecutor: UnownedSerialExecutor {
            queue.asUnownedSerialExecutor()
        }

        public init(
            name: String,
            configuration: VMConfiguration,
            consoleIO: ConsoleIO = ConsoleIO(),
            consoleLineBufferLimit: Int = 1_000
        ) throws(MawError) {
            self.name = name
            self.configuration = configuration
            self.queue = DispatchSerialQueue(label: "dev.maw.vm.\(name)")
            self.console = try Console(
                logURL: configuration.consoleLogURL,
                output: consoleIO.output,
                input: consoleIO.input,
                lineBufferLimit: consoleLineBufferLimit)
            (states, stateContinuation) = AsyncStream.makeStream(
                of: State.self, bufferingPolicy: .bufferingNewest(32))
            dialBackGate = DialBackGate { [console, name] message in
                Logger.virtualization.notice(
                    "\(name, privacy: .public): \(message, privacy: .public)")
                console.note("dial-back: \(message)")
            }
            forwardingGate = DialBackGate { [console, name] message in
                Logger.virtualization.notice(
                    "\(name, privacy: .public): forwarding: \(message, privacy: .public)")
                console.note("forwarding: \(message)")
            }
            interopGate = DialBackGate { [console, name] message in
                Logger.virtualization.notice(
                    "\(name, privacy: .public): interop: \(message, privacy: .public)")
                console.note("interop: \(message)")
            }
        }

        // MARK: Starting

        /// Boots the virtual machine. Returns once Virtualization.framework reports it running.
        public func start() async throws(MawError) {
            guard !hasStarted else {
                throw .vmStartFailed(reason: "this virtual machine has already been started once")
            }
            hasStarted = true
            guard VZVirtualMachine.isSupported else {
                throw finish(
                    .virtualizationUnavailable(
                        reason: "Virtualization.framework reports that it is not supported"))
            }

            let attachment = VZFileHandleSerialPortAttachment(
                fileHandleForReading: console.toGuest.fileHandleForReading,
                fileHandleForWriting: console.fromGuest.fileHandleForWriting)
            let virtualizationConfiguration: VZVirtualMachineConfiguration
            do {
                virtualizationConfiguration = try configuration.makeVirtualizationConfiguration(
                    consoleAttachment: attachment)
            } catch {
                throw finish(error)
            }

            transition(to: .starting)
            console.start()
            let settings = configuration.clamped(to: .host)
            console.note(
                "starting \(name): \(settings.cpuCount) CPUs, \(settings.memorySize) memory, "
                    + "command line \"\(configuration.commandLine)\"")

            let machine = VZVirtualMachine(configuration: virtualizationConfiguration, queue: queue)
            let (events, eventContinuation) = AsyncStream.makeStream(of: Delegate.Event.self)
            let delegate = Delegate(events: eventContinuation)
            machine.delegate = delegate
            self.machine = machine
            self.delegate = delegate

            // Delegate callbacks arrive on the queue, outside any task. They are forwarded
            // through `events` and handled here, in order, isolated to the actor.
            Task {
                for await event in events {
                    handle(event)
                }
            }

            do {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, any Error>) in
                    machine.start { result in continuation.resume(with: result) }
                }
            } catch {
                throw finish(VirtualizationErrors.map(error, during: .start))
            }
            if state == .starting {
                transition(to: .running)
                listenForDialBacks(on: machine)
            }
        }

        /// Accepts the connections that the agent dials for sessions and for forwarded
        /// connections until the machine stops.
        private func listenForDialBacks(on machine: VZVirtualMachine) {
            guard let device = machine.socketDevices.first as? VZVirtioSocketDevice else { return }
            func listen(_ gate: DialBackGate, on port: UInt32)
                -> (VZVirtioSocketListener, DialBackListenerDelegate)
            {
                let delegate = DialBackListenerDelegate(gate: gate, queue: queue)
                let listener = VZVirtioSocketListener()
                listener.delegate = delegate
                device.setSocketListener(listener, forPort: port)
                return (listener, delegate)
            }
            dialBackListener = listen(dialBackGate, on: AgentProtocol.dialBackPort)
            forwardingListener = listen(forwardingGate, on: AgentProtocol.forwardingPort)
            interopListener = listen(interopGate, on: AgentProtocol.interopStreamPort)
        }

        // MARK: Stopping

        /// Stops the virtual machine. The guest is asked through its agent or, if the agent
        /// cannot be asked, through its power key (`requestStop()`). Once `limit` has passed for
        /// both together, it is stopped by force. The console log records what stopped it.
        @discardableResult
        public func stop(within limit: Duration) async throws(MawError) -> StopOutcome {
            guard machine != nil, state == .running || state == .starting else {
                return .alreadyStopped
            }
            transition(to: .stopping)
            // A paused guest cannot answer the agent's request or power off: a pause or resume in
            // progress is waited for, and a paused machine is resumed first.
            while pausing || resuming {
                await withCheckedContinuation { transitionWaiters.append($0) }
            }
            if let machine = self.machine, machine.state == .paused {
                do throws(MawError) {
                    try await resumeMachine(machine)
                } catch {
                    console.note(
                        "shutdown: the paused machine did not resume: \(error.description)")
                }
            }
            // The limit does not count time in which the Mac sleeps, as `waitForStop` does not.
            let clock = SuspendingClock()
            let start = clock.now

            // Asking the guest.
            var why = "the guest did not stop in time"
            var request: StopRequest? = .agent
            do {
                try await agentClient(
                    connectTimeout: Self.agentShutdownConnectTimeout,
                    replyTimeout: Self.agentShutdownReplyTimeout
                ).shutdown()
            } catch {
                why = "the agent could not be asked: \(error.description)"
                guard self.machine != nil else {
                    return noteCleanStop(after: clock.now - start, via: .guest)
                }
                console.note("shutdown: \(why)")
                do throws(MawError) {
                    try pressPowerKey()
                    request = .stopRequest
                } catch {
                    request = nil
                    why += "; the stop request failed: \(error.description)"
                }
            }
            if let request, await waitForStop(timeout: limit - (clock.now - start)) {
                return noteCleanStop(after: clock.now - start, via: request)
            }
            guard let machine = self.machine else {
                return noteCleanStop(after: clock.now - start, via: .guest)
            }

            // Forced.
            do {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, any Error>) in
                    machine.stop { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                }
            } catch {
                throw finish(VirtualizationErrors.map(error, during: .stop))
            }
            let elapsed = clock.now - start
            console.note("shutdown: forced after \(elapsed.milliseconds) ms; \(why)")
            logger.notice(
                "\(self.name, privacy: .public): forced shutdown; \(why, privacy: .public)")
            didStop(.stopped)
            return .forced(after: elapsed)
        }

        /// Presses the guest's power key, which a running systemd-logind answers with an orderly
        /// power-off, and returns at once. A guest that ignores the key goes on running.
        public func pressPowerKey() throws(MawError) {
            guard let machine, machine.canRequestStop else {
                throw .vmFailed(reason: "the virtual machine cannot accept a stop request")
            }
            do {
                try machine.requestStop()
            } catch {
                throw VirtualizationErrors.map(error, during: .stop)
            }
            console.note("the power key was pressed")
        }

        /// Stops the virtual machine at once, without asking the guest, for a machine whose
        /// work is being thrown away, such as a cancelled installation's. Does nothing if it
        /// is not running.
        public func forceStop(reason: String) async {
            guard let machine, state == .running || state == .stopping else { return }
            let stopped: Bool = await withCheckedContinuation { continuation in
                machine.stop { error in
                    continuation.resume(returning: error == nil)
                }
            }
            guard stopped, self.machine != nil else { return }
            console.note("shutdown: forced at once because \(reason)")
            didStop(.stopped)
        }

        // MARK: Pausing

        /// Pauses the running machine for a simulated sleep: its processors, and with them the
        /// guest's clocks, stop until `resume()`, as when the Mac sleeps.
        public func pause() async throws(MawError) {
            guard let machine, state == .running else {
                throw .vmFailed(reason: "\(name) is not running")
            }
            guard !isPaused, !pausing, !resuming else {
                throw .vmFailed(reason: "\(name) is already paused, or being paused or resumed")
            }
            guard machine.canPause else {
                throw .vmFailed(reason: "Virtualization.framework cannot pause \(name) now")
            }
            pausing = true
            defer {
                pausing = false
                transitionEnded()
            }
            do {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, any Error>) in
                    machine.pause { result in continuation.resume(with: result) }
                }
            } catch {
                throw VirtualizationErrors.map(error, during: .run)
            }
            // A stop that began meanwhile resumes the machine itself.
            guard self.machine === machine, state == .running else {
                throw .vmFailed(reason: "\(name) stopped while it was being paused")
            }
            isPaused = true
            console.note("paused")
        }

        /// Resumes a machine that `pause()` paused.
        public func resume() async throws(MawError) {
            guard let machine, isPaused, !resuming else {
                throw .vmFailed(reason: "\(name) is no longer paused: a stop resumed it")
            }
            try await resumeMachine(machine)
        }

        /// Returns once the pause that `pause()` made has ended, by a resume or a stop, or at
        /// once if the machine is not paused, or when the task is cancelled.
        public func pauseEnded() async {
            guard isPaused else { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if !isPaused || Task.isCancelled {
                        continuation.resume()
                    } else {
                        pauseEndWaiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.endPauseWait(id) }
            }
        }

        private func endPauseWait(_ id: UUID) {
            pauseEndWaiters.removeValue(forKey: id)?.resume()
        }

        private func pauseEndedNow() {
            let waiters = pauseEndWaiters
            pauseEndWaiters = [:]
            for waiter in waiters.values { waiter.resume() }
        }

        private func transitionEnded() {
            let waiters = transitionWaiters
            transitionWaiters = []
            for waiter in waiters { waiter.resume() }
        }

        private func resumeMachine(_ machine: VZVirtualMachine) async throws(MawError) {
            resuming = true
            defer {
                resuming = false
                transitionEnded()
            }
            do {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, any Error>) in
                    machine.resume { result in continuation.resume(with: result) }
                }
            } catch {
                throw VirtualizationErrors.map(error, during: .run)
            }
            isPaused = false
            pauseEndedNow()
            console.note("resumed")
        }

        private func noteCleanStop(after elapsed: Duration, via request: StopRequest)
            -> StopOutcome
        {
            console.note("shutdown: clean after \(elapsed.milliseconds) ms via \(request)")
            return .clean(after: elapsed, via: request)
        }

        // MARK: Guest agent

        /// Opens a connection to the guest agent on vsock port `AgentProtocol.vsockPort`. While
        /// the agent is not listening yet, retries every 20 ms until `timeout` has passed.
        ///
        /// Returns the connection as a plain descriptor, which the caller owns. It does not
        /// depend on this instance, so that it can be handed to another process.
        public func connectToAgent(timeout: Duration) async throws(MawError)
            -> OwnedDescriptor
        {
            let deadline = ContinuousClock.now + timeout
            var lastFailure = "no attempt was made"
            while true {
                guard let machine, state == .running || state == .stopping,
                    let device = machine.socketDevices.first as? VZVirtioSocketDevice
                else {
                    throw .guestAgentUnavailable(reason: "the virtual machine is not running")
                }
                switch await connect(device, port: AgentProtocol.vsockPort, until: deadline) {
                case .success(let descriptor):
                    return OwnedDescriptor(descriptor)
                case .failure(let failure):
                    lastFailure = failure.reason
                }
                if ContinuousClock.now >= deadline {
                    throw .guestAgentUnavailable(
                        reason: "no connection to vsock port \(AgentProtocol.vsockPort) within "
                            + "\(timeout.milliseconds) ms; the last attempt failed: \(lastFailure)")
                }
                try? await Task.sleep(for: Self.agentConnectRetryInterval)
            }
        }

        /// Opens a session's connection: the agent dials it in reply to a `dialBack` request
        /// sent over a connection from `connectToAgent` (`DialBackGate`). Returns it positioned
        /// where the version exchange starts, for `GuestAgentClient`.
        public nonisolated func openSessionConnection(connectTimeout: Duration)
            async throws(MawError) -> OwnedDescriptor
        {
            try await dialBackGate.openSessionConnection(
                through: agentClient(connectTimeout: connectTimeout))
        }

        /// A client for the guest agent whose sessions run on connections from
        /// `openSessionConnection`.
        public nonisolated func sessionClient(
            connectTimeout: Duration, replyTimeout: Duration = .seconds(10)
        ) -> GuestAgentClient {
            GuestAgentClient(replyTimeout: replyTimeout) { [self] () throws(MawError) in
                try await openSessionConnection(connectTimeout: connectTimeout)
            }
        }

        /// A client for the guest agent whose connections come from `connectToAgent`. Only
        /// for `info`, `sample`, `shutdown`, and `dialBack`, whose replies are small: a session's output
        /// on such a connection could stall the machine's vsock device (docs/protocol.md).
        public nonisolated func agentClient(
            connectTimeout: Duration, replyTimeout: Duration = .seconds(10)
        ) -> GuestAgentClient {
            GuestAgentClient(replyTimeout: replyTimeout) { [self] () throws(MawError) in
                try await connectToAgent(timeout: connectTimeout)
            }
        }

        fileprivate struct ConnectFailure: Error {
            var reason: String
        }

        /// One connection attempt. Gives up at `deadline`, because the framework's completion
        /// handler may not run until the guest's vsock driver answers. A connection that
        /// arrives after that is closed. Isolated, because the device may only be used on the
        /// virtual machine's queue.
        private func connect(
            _ device: VZVirtioSocketDevice, port: UInt32, until deadline: ContinuousClock.Instant
        ) async -> Result<Int32, ConnectFailure> {
            let attempt = ConnectAttempt()
            return await withCheckedContinuation { continuation in
                attempt.setContinuation(continuation)
                device.connect(toPort: port) { result in
                    switch result {
                    case .success(let connection):
                        // The connection object closes its descriptor when it is closed or
                        // released; the caller gets a duplicate of its own, which no program
                        // that the daemon starts inherits.
                        let descriptor = duplicateClosingOnExec(connection.fileDescriptor)
                        let code = errno
                        connection.close()
                        if descriptor < 0 {
                            attempt.resume(
                                .failure(
                                    ConnectFailure(
                                        reason: SystemError("fcntl(F_DUPFD_CLOEXEC)", code: code)
                                            .description)))
                        } else if !attempt.resume(.success(descriptor)) {
                            close(descriptor)
                        }
                    case .failure(let error):
                        attempt.resume(.failure(ConnectFailure(reason: error.localizedDescription)))
                    }
                }
                Task {
                    try? await Task.sleep(until: deadline)
                    attempt.resume(
                        .failure(ConnectFailure(reason: "the connection attempt timed out")))
                }
            }
        }

        /// Waits until the virtual machine has stopped and the console has passed on all output.
        public func waitUntilStopped() async {
            if machine != nil {
                _ = await waitForStop(timeout: nil)
            }
            await console.waitUntilDrained()
        }

        // MARK: State

        private func handle(_ event: Delegate.Event) {
            guard machine != nil else { return }
            switch event {
            case .guestDidStop:
                console.note("the guest powered off")
                didStop(.stopped)
            case .stoppedWithError(let error):
                console.note("the virtual machine stopped with an error: \(error.description)")
                didStop(.error(error))
            }
        }

        /// Enters a final state, wakes everyone waiting for the stop, and releases the machine.
        private func didStop(_ finalState: State) {
            isPaused = false
            pauseEndedNow()
            transition(to: finalState)
            dialBackGate.close()
            forwardingGate.close()
            interopGate.close()
            let device = machine?.socketDevices.first as? VZVirtioSocketDevice
            if dialBackListener != nil {
                device?.removeSocketListener(forPort: AgentProtocol.dialBackPort)
                dialBackListener = nil
            }
            if forwardingListener != nil {
                device?.removeSocketListener(forPort: AgentProtocol.forwardingPort)
                forwardingListener = nil
            }
            if interopListener != nil {
                device?.removeSocketListener(forPort: AgentProtocol.interopStreamPort)
                interopListener = nil
            }
            for waiter in stopWaiters.values {
                waiter.resume(returning: true)
            }
            stopWaiters.removeAll()
            machine?.delegate = nil
            machine = nil
            delegate?.events.finish()
            delegate = nil
            stateContinuation.finish()
            console.closeGuestSide()
        }

        /// Records a failure that ends this instance and returns it for throwing.
        private func finish(_ error: MawError) -> MawError {
            console.note("error: \(error.description)")
            if machine != nil {
                didStop(.error(error))
            } else {
                transition(to: .error(error))
                stateContinuation.finish()
                console.closeGuestSide()
            }
            return error
        }

        private func transition(to newState: State) {
            state = newState
            stateContinuation.yield(newState)
        }

        /// Waits until the machine stops, up to `timeout`. Returns whether it stopped.
        private func waitForStop(timeout: Duration?) async -> Bool {
            guard machine != nil else { return true }
            let id = UUID()
            // Time in which the Mac sleeps does not count, since the guest stands still then.
            let timer = timeout.map { timeout in
                Task {
                    guard (try? await Task.sleep(for: timeout, clock: .suspending)) != nil else {
                        return
                    }
                    stopWaiters.removeValue(forKey: id)?.resume(returning: false)
                }
            }
            defer { timer?.cancel() }
            return await withCheckedContinuation { continuation in
                stopWaiters[id] = continuation
            }
        }
    }

    /// Resumes a connection attempt's continuation once: with the connection, the failure, or
    /// the timeout, whichever comes first.
    private final class ConnectAttempt: Sendable {
        private let state = OSAllocatedUnfairLock<
            CheckedContinuation<Result<Int32, VirtualMachine.ConnectFailure>, Never>?
        >(initialState: nil)

        func setContinuation(
            _ continuation: CheckedContinuation<Result<Int32, VirtualMachine.ConnectFailure>, Never>
        ) {
            state.withLock { $0 = continuation }
        }

        /// Returns false if the attempt had already been resumed.
        @discardableResult
        func resume(_ result: Result<Int32, VirtualMachine.ConnectFailure>) -> Bool {
            guard let continuation = state.withLock({ $0.take() }) else { return false }
            continuation.resume(returning: result)
            return true
        }
    }

    /// Admits or refuses each connection to the dial-back port, on the virtual machine's queue,
    /// without reading from it, and authenticates an admitted one on a thread of its own.
    private final class DialBackListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
        let gate: DialBackGate
        let queue: DispatchSerialQueue

        init(gate: DialBackGate, queue: DispatchSerialQueue) {
            self.gate = gate
            self.queue = queue
        }

        func listener(
            _ listener: VZVirtioSocketListener,
            shouldAcceptNewConnection connection: VZVirtioSocketConnection,
            from socketDevice: VZVirtioSocketDevice
        ) -> Bool {
            guard gate.admit(sourcePort: connection.sourcePort) == nil else { return false }
            // As for a connection the host opens: keep a duplicate of the descriptor, closed on
            // exec, and close the connection object, here once the delegate has returned.
            let descriptor = duplicateClosingOnExec(connection.fileDescriptor)
            guard descriptor >= 0 else {
                gate.abandon()
                return false
            }
            nonisolated(unsafe) let connection = connection
            queue.async { connection.close() }
            let owned = OwnedDescriptor(descriptor)
            let gate = self.gate
            guard startDetachedThread({ gate.authenticate(owned) }) else {
                owned.close()
                gate.abandon()
                return false
            }
            return true
        }
    }

    /// Receives Virtualization.framework callbacks on the virtual machine's queue and forwards
    /// them to the actor.
    private final class Delegate: NSObject, VZVirtualMachineDelegate {
        enum Event: Sendable {
            case guestDidStop
            case stoppedWithError(MawError)
        }

        let events: AsyncStream<Event>.Continuation

        init(events: AsyncStream<Event>.Continuation) {
            self.events = events
        }

        func guestDidStop(_ virtualMachine: VZVirtualMachine) {
            events.yield(.guestDidStop)
        }

        func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
            events.yield(.stoppedWithError(VirtualizationErrors.map(error, during: .run)))
        }
    }

#endif
