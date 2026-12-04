#if os(macOS)
    import CMawSystem
    import Darwin
    import MawCore
    import MawProtocol
    import MawVirtualization
    import os

    /// A distribution's Mac programs (docs/decisions/0025-mac-commands.md): it keeps the
    /// machine's interop channel open, decides each request (`InteropPolicy`), has the agent
    /// dial one connection per stream through its own `DialBackGate`, starts the program, relays
    /// its streams, and ends it, and every program of the machine when the machine stops.
    public actor MacProgramHost {
        public struct Environment: Sendable {
            /// Opens a connection that the agent dialed, positioned before its version exchange.
            public var openChannel: @Sendable () async throws(MawError) -> OwnedDescriptor
            /// The gate of `AgentProtocol.interopStreamPort`.
            public var gate: DialBackGate
            /// The daemon's own home directory, from which every Mac path is computed.
            public var home: String
            /// The daemon's environment, from which the fixed set is taken.
            public var daemonEnvironment: [String: String]
            /// Whether the distribution's switch is on, read for every request.
            public var isEnabled: @Sendable () -> Bool
            /// The guard that ends the programs when the daemon exits.
            public var programGuard: MacProgramGuardLink
            public var reopenDelay: Duration
            /// How long the daemon waits, after a program exits, for its output to end before it
            /// reports the exit, as the agent does for exec sessions.
            public var outputGrace: Duration
            /// From SIGHUP to SIGKILL.
            public var endGrace: Duration
            public var limits: InteropPolicy.Limits

            public init(
                openChannel: @escaping @Sendable () async throws(MawError) -> OwnedDescriptor,
                gate: DialBackGate, home: String, daemonEnvironment: [String: String],
                isEnabled: @escaping @Sendable () -> Bool, programGuard: MacProgramGuardLink,
                reopenDelay: Duration = .seconds(1), outputGrace: Duration = .milliseconds(250),
                endGrace: Duration = .seconds(2), limits: InteropPolicy.Limits = .init()
            ) {
                self.openChannel = openChannel
                self.gate = gate
                self.home = home
                self.daemonEnvironment = daemonEnvironment
                self.isEnabled = isEnabled
                self.programGuard = programGuard
                self.reopenDelay = reopenDelay
                self.outputGrace = outputGrace
                self.endGrace = endGrace
                self.limits = limits
            }
        }

        /// One request, from `macStart` until its program has been reaped and its streams
        /// have ended.
        private final class Program: @unchecked Sendable {
            let start: MacStart
            let executable: String
            let link: ChannelLink
            var pending: [DialBackGate.Pending] = []
            var process: MacProgramProcess?
            var terminal: OwnedDescriptor?
            /// Each relay, and whether it carries output to the guest.
            var relays: [(relay: ByteRelay, isOutput: Bool)] = []
            var openOutputs = 0
            var startedAt = ContinuousClock.now
            var exit: MacProgramExit?
            var reported = false
            var ended = false
            var reaped = false

            init(start: MacStart, executable: String, link: ChannelLink) {
                self.start = start
                self.executable = executable
                self.link = link
            }
        }

        private let machine: MachineID
        private let environment: Environment
        private let log: DaemonLog
        private var policy: InteropPolicy
        private var logWindow = LogWindow()
        /// Counts the switch's turns off; see `switchedOff()`.
        private var switchGeneration = 0
        private var programs: [UInt32: Program] = [:]
        private var link: ChannelLink?
        private var channelTask: Task<Void, Never>?
        private var isStopped = false
        private let macPaths: MacPath?

        static let channelOpenTimeout = Duration.seconds(10)

        public init(machine: MachineID, environment: Environment, log: DaemonLog) {
            self.machine = machine
            self.environment = environment
            self.log = log
            policy = InteropPolicy(limits: environment.limits)
            macPaths = MacPath(home: environment.home)
        }

        /// The programs that run or start now; for tests.
        var programCount: Int { programs.count }

        public func start() {
            guard !isStopped, channelTask == nil else { return }
            channelTask = Task { [weak self] in await self?.keepChannelOpen() }
        }

        /// Ends every program of the machine and closes the channel, before the machine stops.
        /// Returns at once; the SIGKILL after the grace period follows on its own.
        public func stop() {
            guard !isStopped else { return }
            isStopped = true
            channelTask?.cancel()
            link?.close()
            link = nil
            endAll(resetStreams: true)
            reportHeldBackLines()
        }

        /// The distribution's switch was turned off: every program ends, and new requests are
        /// refused by the policy, which reads the switch.
        public func switchedOff() {
            // A request that read the switch before it was turned off, and is not among the
            // programs yet, sees the change when it resumes (`begin`).
            switchGeneration += 1
            guard !programs.isEmpty else { return }
            log.notice("\(machine): interop was switched off; ending its Mac programs")
            endAll()
        }

        /// Ends every program. `resetStreams` resets their streams at once, when their clients
        /// can no longer be reached; otherwise the programs end through SIGHUP and report it.
        private func endAll(resetStreams: Bool = false) {
            for (id, program) in programs {
                end(id, program, resetStreams: resetStreams)
            }
        }

        // MARK: The channel

        /// Reopens the channel whenever it ends. A channel that ends within
        /// `servedChannel` of its start, as one that the agent refuses does, is reopened ever
        /// more slowly, up to `maximumReopenDelay`; an ending is logged once, and when another
        /// kind follows, with how often it repeated.
        private func keepChannelOpen() async {
            var delay = environment.reopenDelay
            var lastEnding: String?
            var repeats = 0
            while !isStopped && !Task.isCancelled {
                let opened = ContinuousClock.now
                if let ending = await runChannel() {
                    if ending == lastEnding {
                        repeats += 1
                    } else {
                        if repeats > 0 {
                            log.notice(
                                "\(machine): the interop channel ended so \(repeats) more times")
                        }
                        log.notice("\(machine): the interop channel ended: \(ending)")
                        lastEnding = ending
                        repeats = 0
                    }
                }
                guard !isStopped else { return }
                let served = ContinuousClock.now - opened >= Self.servedChannel
                let wait = served ? environment.reopenDelay : delay
                delay = min((served ? environment.reopenDelay : delay) * 2, Self.maximumReopenDelay)
                try? await Task.sleep(for: wait)
            }
        }

        /// A channel open this long was served, and its end restarts the reopening's backoff.
        static let servedChannel = Duration.seconds(10)
        static let maximumReopenDelay = Duration.seconds(60)

        private func runChannel() async -> String? {
            let descriptor: OwnedDescriptor
            do {
                descriptor = try await environment.openChannel()
            } catch {
                return isStopped ? nil : "it could not be opened: \(error.description)"
            }
            let connection: FrameConnection
            do {
                connection = try await runOnDedicatedThread {
                    () throws(ConnectionError) -> FrameConnection in
                    let connection = try FrameConnection(descriptor)
                    let version = try connection.exchangeVersions(
                        until: .now + Self.channelOpenTimeout, thenSending: [.control(.interop)])
                    guard version == ProtocolVersion.current else {
                        throw .versionMismatch(local: ProtocolVersion.current, remote: version)
                    }
                    return connection
                }
            } catch {
                descriptor.close()
                return isStopped ? nil : "it could not be opened: \(error)"
            }
            let (endings, endingContinuation) = AsyncStream.makeStream(of: ChannelLink.Ending.self)
            let link: ChannelLink
            do {
                link = try ChannelLink(connection: connection) { ending in
                    endingContinuation.yield(ending)
                    endingContinuation.finish()
                }
            } catch {
                connection.descriptor.close()
                return "it could not be served: \(error)"
            }
            guard !isStopped else {
                link.close()
                return nil
            }
            self.link = link
            var closeReason: String?
            for await frame in link.frames {
                guard let message = try? frame.controlMessage(), await receive(message, on: link)
                else {
                    let reason =
                        (try? frame.controlMessage()).map { message -> String in
                            if case .error(let error) = message {
                                return "the agent refused it: \(error.code.rawValue)"
                            }
                            return "unexpected \(message.name)"
                        } ?? "a frame of type 0x\(String(frame.type.rawValue, radix: 16))"
                    closeReason = "the daemon closed it: \(reason)"
                    link.close()
                    break
                }
            }
            if self.link === link { self.link = nil }
            // The agent's end of every program: nothing more can reach their clients.
            for (id, program) in programs where program.link === link {
                end(id, program, resetStreams: true)
            }
            var ending = ChannelLink.Ending.closed
            for await value in endings { ending = value }
            if isStopped { return nil }
            if let closeReason { return closeReason }
            switch ending {
            case .closed: return "it was closed"
            case .failed(let reason): return reason
            }
        }

        /// Acts on one message from the agent; false for a message that breaks the protocol.
        private func receive(_ message: ControlMessage, on link: ChannelLink) async -> Bool {
            switch message {
            case .macStart(let start):
                await begin(start, on: link)
            case .macSignal(let id, let signal):
                programs[id]?.process?.send(signal)
            case .macResize(let id, let size):
                // Once started, through the process's copy: the relay closes its descriptor.
                if let process = programs[id]?.process {
                    process.resize(size)
                } else if let terminal = programs[id]?.terminal {
                    _ = maw_set_window_size(terminal.rawValue, size.rows, size.columns)
                }
            case .macEnd(let id):
                if let program = programs[id] { end(id, program, resetStreams: true) }
            default:
                return false
            }
            return true
        }

        // MARK: A program's start

        private func refuse(
            _ start: MacStart, _ refusal: MacRefusal, reason: String? = nil, on link: ChannelLink
        ) {
            link.send(.control(.macRefused(id: start.id, refusal: refusal, reason: reason)))
            note(
                MacProgramLogLine.refused(
                    machine: "\(machine)", guestUser: start.user, refusal: refusal))
        }

        private func begin(_ start: MacStart, on link: ChannelLink) async {
            guard programs[start.id] == nil else {
                refuse(start, .invalidRequest, on: link)
                return
            }
            // The switch is in distro.json: read on a thread of its own, never on the pool.
            let isEnabled = environment.isEnabled
            let generation = switchGeneration
            let read = await runOnDedicatedThread { () -> Bool in isEnabled() }
            // A switch-off while the file was read counts, though the read came before it.
            let enabled = read && generation == switchGeneration
            let request = InteropPolicy.Request(
                caller: start.caller, arguments: start.arguments, variables: start.environment,
                terminalType: start.terminal?.type)
            if let refusal = policy.decide(
                request, interopEnabled: enabled, machineRunning: !isStopped,
                running: programs.count)
            {
                refuse(start, refusal, on: link)
                return
            }
            let executable: String
            switch start.program {
            case .named(let name):
                executable = name
            case .shared(let path):
                guard let macPath = macPaths?.macPath(forGuestPath: path) else {
                    refuse(start, .notShared, on: link)
                    return
                }
                executable = macPath
            case .clipboard, .open:
                refuse(start, .invalidRequest, on: link)
                return
            }
            let program = Program(start: start, executable: executable, link: link)
            for _ in start.streams {
                do {
                    program.pending.append(try environment.gate.expect())
                } catch {
                    for pending in program.pending { environment.gate.cancel(pending) }
                    refuse(start, .busy, on: link)
                    return
                }
            }
            programs[start.id] = program
            link.send(.control(.macAccepted(id: start.id, nonces: program.pending.map(\.nonce))))
            let gate = environment.gate
            let pending = program.pending
            Task { [weak self] in
                var connections: [OwnedDescriptor?] = []
                for item in pending {
                    connections.append(await gate.connection(for: item))
                }
                await self?.connected(start.id, connections.compactMap { $0 }, all: pending.count)
            }
        }

        private func connected(_ id: UInt32, _ connections: [OwnedDescriptor], all: Int) async {
            guard let program = programs[id] else {
                for connection in connections { connection.close() }
                return
            }
            guard !program.ended, connections.count == all else {
                // The guest ended first, or a stream's connection did not arrive in time.
                for connection in connections { connection.close() }
                programs[id] = nil
                if !program.ended { refuse(program.start, .unreachable, on: program.link) }
                return
            }
            // The guard's start and its pipe's writes run on a thread of their own.
            let programGuard = environment.programGuard
            guard await runOnDedicatedThread({ () -> Bool in programGuard.ensureRunning() }) else {
                for connection in connections { connection.close() }
                programs[id] = nil
                refuse(
                    program.start, .notExecutable,
                    reason: "the daemon could not start the guard that ends Mac programs",
                    on: program.link)
                return
            }
            program.pending = []
            let start = program.start
            let streams = start.streams
            let workingDirectory =
                macPaths?.macPath(forGuestPath: start.workingDirectory) ?? environment.home
            let variables = MacEnvironment.build(
                daemon: environment.daemonEnvironment, variables: start.environment,
                terminalType: start.terminal.flatMap(\.type))

            // The child's ends, and the daemon's.
            var childEnds: [Int32] = []
            var plains: [ByteRelay.Plain] = []
            var outputs = 0
            var standard: (input: Int32, output: Int32, error: Int32) = (-1, -1, -1)
            func pipePair() -> (read: Int32, write: Int32)? {
                var fds: [Int32] = [-1, -1]
                guard maw_pipe(&fds) == 0 else { return nil }
                return (fds[0], fds[1])
            }
            var failed = false
            for stream in streams {
                switch stream {
                case .terminal:
                    var primary: Int32 = -1
                    var secondary: Int32 = -1
                    guard
                        maw_open_pty(
                            &primary, &secondary, start.terminal?.rows ?? 24,
                            start.terminal?.columns ?? 80) == 0
                    else {
                        failed = true
                        break
                    }
                    let owned = OwnedDescriptor(primary)
                    program.terminal = owned
                    plains.append(.terminal(owned))
                    childEnds.append(secondary)
                    standard.input = secondary
                    standard.output = secondary
                    if start.terminal?.standardError == true { standard.error = secondary }
                    outputs += 1
                case .input:
                    guard let pair = pipePair() else {
                        failed = true
                        break
                    }
                    plains.append(.pipes(reader: nil, writer: OwnedDescriptor(pair.write)))
                    childEnds.append(pair.read)
                    standard.input = pair.read
                case .output:
                    guard let pair = pipePair() else {
                        failed = true
                        break
                    }
                    plains.append(.pipes(reader: OwnedDescriptor(pair.read), writer: nil))
                    childEnds.append(pair.write)
                    standard.output = pair.write
                    if start.sharedOutput { standard.error = pair.write }
                    outputs += 1
                case .error:
                    guard let pair = pipePair() else {
                        failed = true
                        break
                    }
                    plains.append(.pipes(reader: OwnedDescriptor(pair.read), writer: nil))
                    childEnds.append(pair.write)
                    standard.error = pair.write
                    outputs += 1
                }
                if failed { break }
            }
            func closeChildEnds() {
                for descriptor in Set(childEnds) { Darwin.close(descriptor) }
            }
            guard !failed else {
                closeChildEnds()
                for connection in connections { connection.close() }
                programs[id] = nil
                refuse(
                    start, .notExecutable, reason: "the Mac could not make its pipes",
                    on: program.link)
                return
            }
            let launch = MacProgramLaunch(
                program: program.executable, arguments: start.arguments, environment: variables,
                workingDirectory: workingDirectory, standardInput: standard.input,
                standardOutput: standard.output, standardError: standard.error,
                terminal: start.terminal != nil)
            let outcome = await runOnDedicatedThread {
                () -> Result<MacProgramProcess, MacProgramSpawnError> in
                do throws(MacProgramSpawnError) {
                    return .success(try MacProgramProcess.start(launch))
                } catch {
                    return .failure(error)
                }
            }
            closeChildEnds()
            let process: MacProgramProcess
            switch outcome {
            case .success(let started):
                process = started
            case .failure(let error):
                for connection in connections { connection.close() }
                programs[id] = nil
                refuse(
                    start, error.isNotFound ? .notFound : .notExecutable,
                    reason: error.description, on: program.link)
                return
            }
            guard await runOnDedicatedThread({ () -> Bool in programGuard.add(process) }) else {
                // Unknown to the guard, the program would outlive a crash of the daemon.
                process.send(.kill)
                Task { await process.finish(grace: .zero) }
                for connection in connections { connection.close() }
                programs[id] = nil
                refuse(
                    start, .notExecutable,
                    reason:
                        "the daemon could not record the program with the guard that ends Mac programs",
                    on: program.link)
                return
            }
            program.process = process
            program.startedAt = .now
            if let terminal = program.terminal { process.setTerminalPrimary(terminal.rawValue) }
            program.openOutputs = outputs
            for (plain, connection) in zip(plains, connections) {
                let isOutput = plain.carriesOutput
                // The output has ended once its direction has sent its end, or once the relay
                // has ended without sending it, whichever comes first. In terminal mode the same
                // connection carries the terminal's input, whose end the client sends only after
                // `macExited`, so the relay's own end would come only after the output grace.
                let counted = OSAllocatedUnfairLock(initialState: false)
                let outputEnded: @Sendable () -> Void = { [weak self] in
                    let first = counted.withLock { counted in
                        defer { counted = true }
                        return !counted
                    }
                    guard first else { return }
                    Task { await self?.outputEnded(id) }
                }
                let relay = ByteRelay.start(
                    plain, stream: connection, role: .host, sentEnd: isOutput ? outputEnded : nil
                ) { _ in
                    if isOutput { outputEnded() }
                }
                if let relay {
                    program.relays.append((relay, isOutput))
                } else if isOutput {
                    program.openOutputs -= 1
                }
            }
            program.link.send(.control(.macStarted(id: id)))
            // An end that arrived while the program started.
            if program.ended {
                end(id, program, resetStreams: true)
            }
            let stopped: @Sendable () -> Void = { [weak self] in
                Task { await self?.stopped(id) }
            }
            Task { [weak self] in
                let exit = await runOnDedicatedThread { () -> MacProgramExit in
                    process.waitForExit(stopped: stopped)
                }
                await self?.exited(id, exit)
            }
        }

        // MARK: A program's end

        /// The program stopped, as by Ctrl-Z: the client stops too, as a Linux program would.
        private func stopped(_ id: UInt32) {
            guard let program = programs[id], program.exit == nil else { return }
            program.link.send(.control(.macStopped(id: id)))
        }

        private func outputEnded(_ id: UInt32) {
            guard let program = programs[id] else { return }
            program.openOutputs -= 1
            if program.openOutputs <= 0, program.exit != nil { report(id, program) }
        }

        private func exited(_ id: UInt32, _ exit: MacProgramExit) {
            guard let program = programs[id] else { return }
            program.exit = exit
            if program.openOutputs <= 0 {
                report(id, program)
                return
            }
            let grace = environment.outputGrace
            Task { [weak self] in
                try? await Task.sleep(for: grace)
                await self?.reportIfPending(id)
            }
        }

        private func reportIfPending(_ id: UInt32) {
            guard let program = programs[id] else { return }
            report(id, program)
        }

        /// Reports the exit to the agent, then ends what remains of the process group and
        /// reaps the program.
        private func report(_ id: UInt32, _ program: Program) {
            guard !program.reported, let exit = program.exit, let process = program.process else {
                return
            }
            program.reported = true
            let macExit: MacExit
            switch exit {
            case .exited(let code): macExit = .code(code)
            case .signaled(let signal?, _): macExit = .signal(signal)
            case .signaled(nil, let number): macExit = .code(128 + number)
            }
            program.link.send(.control(.macExited(id: id, exit: macExit)))
            note(
                MacProgramLogLine.ended(
                    machine: "\(machine)", executable: program.executable,
                    guestUser: program.start.user, pid: process.pid,
                    duration: .now - program.startedAt, exit: exit))
            reap(id, program, process)
        }

        /// The guest process ended, the machine stops, or the switch was turned off: SIGHUP,
        /// then SIGKILL after the grace period, and every stream reset.
        private func end(_ id: UInt32, _ program: Program, resetStreams: Bool) {
            program.ended = true
            for pending in program.pending { environment.gate.cancel(pending) }
            program.pending = []
            guard let process = program.process else { return }
            if resetStreams {
                for entry in program.relays { entry.relay.abort() }
            }
            reap(id, program, process)
        }

        private func reap(_ id: UInt32, _ program: Program, _ process: MacProgramProcess) {
            guard !program.reaped else { return }
            program.reaped = true
            let grace = environment.endGrace
            let programGuard = environment.programGuard
            Task { [weak self] in
                await process.finish(grace: grace)
                let pid = process.pid
                await runOnDedicatedThread { programGuard.remove(pid) }
                await self?.reaped(id, program)
            }
        }

        private func reaped(_ id: UInt32, _ program: Program) {
            // Output relays end on their own once the program's pipes have closed, after the
            // guest has read the rest, and must not be cut short. Standard input has no reader
            // any longer: its relay is reset.
            for entry in program.relays where !entry.isOutput { entry.relay.abort() }
            if programs[id] === program { programs[id] = nil }
        }

        private func note(_ line: String) {
            let heldBack = logWindow.holdsBackLines
            for admitted in logWindow.admit(line, prefix: "\(machine)") {
                log.notice(admitted)
            }
            // The count of the lines held back is logged when the window ends, even if no
            // later line comes to carry it.
            if !heldBack, logWindow.holdsBackLines {
                let interval = logWindow.interval
                Task { [weak self] in
                    try? await Task.sleep(for: interval)
                    await self?.reportHeldBackLines()
                }
            }
        }

        private func reportHeldBackLines() {
            for line in logWindow.takeHeldBack(prefix: "\(machine)") { log.notice(line) }
        }
    }

    extension ByteRelay.Plain {
        /// Whether the plain side carries a Mac program's output to the guest.
        fileprivate var carriesOutput: Bool { kind == .terminal || reader != nil }
    }
#endif
