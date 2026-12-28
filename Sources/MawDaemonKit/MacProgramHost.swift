#if os(macOS)
    import CMawSystem
    import Darwin
    import MawCore
    import MawMacFiles
    import MawProtocol
    import MawVirtualization
    import MawXPC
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
            /// The daemon's own home directory, where a program starts whose Linux working
            /// directory has no Mac path.
            public var home: String
            /// The Mac paths that the machine shares, from which every Mac path is computed.
            public var share: MacShareScope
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
            /// The clipboard, the opener, and the session for the built-in requests; without
            /// them, as for a test daemon without its test options, those requests are refused.
            public var services: MacServices?
            /// Counts the running programs and requests, which keep the machine running.
            public var activity: MachineActivity?
            /// The limit of the log's lines about programs and requests (`note`).
            public var logWindow: LogWindow

            public init(
                openChannel: @escaping @Sendable () async throws(MawError) -> OwnedDescriptor,
                gate: DialBackGate, home: String, daemonEnvironment: [String: String],
                isEnabled: @escaping @Sendable () -> Bool, programGuard: MacProgramGuardLink,
                reopenDelay: Duration = .seconds(1), outputGrace: Duration = .milliseconds(250),
                endGrace: Duration = .seconds(2), limits: InteropPolicy.Limits = .init(),
                services: MacServices? = nil, activity: MachineActivity? = nil,
                share: MacShareScope? = nil, logWindow: LogWindow = LogWindow()
            ) {
                self.logWindow = logWindow
                self.share = share ?? MacShareScope(home: home)
                self.activity = activity
                self.services = services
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

        /// One request, from `macStart` until its program is reaped and its exit is reported.
        private final class Program: @unchecked Sendable {
            let start: MacStart
            let executable: String
            let link: ChannelLink
            /// The streams' connections yet to be dialed; empty once the program's start has begun.
            var pending: [DialBackGate.Pending] = []
            var process: MacProgramProcess?
            var terminal: OwnedDescriptor?
            /// The daemon's copy of the terminal's secondary side: macOS discards what a terminal
            /// holds 0.6 s after its last close, so the copy keeps the last output until the
            /// relay reads it. Released at an end that resets the streams, in the failure paths,
            /// and when the terminal's relay ends, which also hangs the terminal up.
            var terminalCopy: OwnedDescriptor?
            /// Each relay, and whether it carries output to the guest.
            var relays: [(relay: ByteRelay, isOutput: Bool)] = []
            var openRelays = 0
            var openOutputs = 0
            var startedAt = ContinuousClock.now
            var exit: MacProgramExit?
            var reported = false
            var stopIsTold = false
            var ended = false
            var isBeingReaped = false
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
        private let steps: BuiltInSteps
        private var policy: InteropPolicy
        private var logWindow: LogWindow
        /// Counts the switch's turns off; see `switchedOff()`.
        private var switchGeneration = 0
        private var programs: [UInt32: Program] = [:] {
            didSet { countChanged(by: programs.count - oldValue.count) }
        }
        /// The programs off the list that still have an open stream, because their client in Linux
        /// does not read it to its end. Nothing limits that time, and each stream's relay holds
        /// threads, descriptors, or a terminal. They count toward the limit of running programs,
        /// but do not keep the machine running.
        private var withOpenStreams: [Program] = []
        /// The clipboard and open requests in progress.
        private var builtIns: [UInt32: BuiltIn] = [:] {
            didSet { countChanged(by: builtIns.count - oldValue.count) }
        }
        /// The host itself while it has a program or a request: a machine's stop lets go of the
        /// host, and each of them must still be reported and logged.
        private(set) var selfWhileBusy: MacProgramHost?
        private var link: ChannelLink?
        private var channelTask: Task<Void, Never>?
        private var isStopped = false

        static let channelOpenTimeout = Duration.seconds(10)

        public init(machine: MachineID, environment: Environment, log: DaemonLog) {
            self.init(machine, environment: environment, log: log)
        }

        init(
            _ machine: MachineID, environment: Environment, log: DaemonLog,
            steps: BuiltInSteps = BuiltInSteps()
        ) {
            self.machine = machine
            self.environment = environment
            self.log = log
            self.steps = steps
            policy = InteropPolicy(limits: environment.limits)
            logWindow = environment.logWindow
        }

        private func countChanged(by delta: Int) {
            environment.activity?.add(delta)
            selfWhileBusy = programs.isEmpty && builtIns.isEmpty ? nil : self
        }

        /// The programs that run or start now, built-in requests included; for tests.
        var programCount: Int { programs.count + builtIns.count }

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
            for builtIn in builtIns.values { endBuiltIn(builtIn) }
            reportHeldBackLines()
        }

        /// The distribution's switch was turned off: every program ends, every clipboard and
        /// open request is refused unless the clipboard or Launch Services has it already, and
        /// new requests are refused by the policy, which reads the switch.
        public func switchedOff() {
            // A request that read the switch before it was turned off, and is not among the
            // programs yet, sees the change when it resumes (`begin`).
            switchGeneration += 1
            for (id, builtIn) in builtIns where builtIn.withdraw() {
                finish(id, builtIn, .refused(.switchedOff, reason: nil))
                endBuiltIn(builtIn)
            }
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
            for builtIn in builtIns.values where builtIn.link === link { endBuiltIn(builtIn) }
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
                if signal == .cont { programs[id]?.stopIsTold = false }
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
                if let builtIn = builtIns[id] { endBuiltIn(builtIn) }
            default:
                return false
            }
            return true
        }

        // MARK: A program's start

        /// The log's line comes first, so that whoever learns of the refusal finds it logged.
        private func refuse(
            _ start: MacStart, _ refusal: MacRefusal, reason: String? = nil, on link: ChannelLink
        ) {
            defer {
                link.send(.control(.macRefused(id: start.id, refusal: refusal, reason: reason)))
            }
            if start.program.isBuiltIn {
                note(
                    MacProgramLogLine.builtIn(
                        machine: "\(machine)", kind: Self.logKind(start.program, item: nil),
                        guestUser: start.user, duration: nil, outcome: refusal.rawValue))
            } else {
                note(
                    MacProgramLogLine.refused(
                        machine: "\(machine)", guestUser: start.user, refusal: refusal))
            }
        }

        /// Whether the distribution may use the Mac now, by the checks of a clipboard or open
        /// request in their order. It does not count as activity
        /// (docs/decisions/0033-terminal-escape-policy.md).
        public func access() async -> MacAccess {
            guard await isSwitchedOn() else { return .refused(.switchedOff) }
            guard !isStopped else { return .refused(.machineStopping) }
            guard let services = environment.services else { return .refused(.unreachable) }
            if let refusal = services.session.check() { return .refused(refusal) }
            return .allowed(home: environment.share.home, folders: environment.share.folders)
        }

        /// The switch is in distro.json: read on a thread of its own, never on the pool. A
        /// switch-off while the file is read counts, though the read came before it.
        private func isSwitchedOn() async -> Bool {
            let isEnabled = environment.isEnabled
            let generation = switchGeneration
            let read = await runOnDedicatedThread { () -> Bool in isEnabled() }
            return read && generation == switchGeneration
        }

        private func begin(_ start: MacStart, on link: ChannelLink) async {
            guard programs[start.id] == nil, builtIns[start.id] == nil else {
                refuse(start, .invalidRequest, on: link)
                return
            }
            let enabled = await isSwitchedOn()
            let request = InteropPolicy.Request(
                caller: start.caller, arguments: start.arguments, variables: start.environment,
                terminalType: start.terminal?.type)
            if let refusal = policy.decide(
                request, interopEnabled: enabled, machineRunning: !isStopped,
                running: programs.count + withOpenStreams.count + builtIns.count)
            {
                refuse(start, refusal, on: link)
                return
            }
            if start.program.isBuiltIn {
                beginBuiltIn(start, on: link)
                return
            }
            let executable: String
            switch start.program {
            case .named(let name):
                executable = name
            case .shared(let path):
                switch environment.share.macPath(forGuestPath: path) {
                case .success(let macPath):
                    executable = macPath
                case .failure(let refusal):
                    refuse(start, .notShared, reason: refusal.reason, on: link)
                    return
                }
            case .clipboard, .open:
                // Handled by `beginBuiltIn` above.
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
                await self?.connected(program, connections.compactMap { $0 })
            }
        }

        private func connected(_ program: Program, _ connections: [OwnedDescriptor]) async {
            let id = program.start.id
            guard !program.ended else {
                // `end` has forgotten it, and the guest may use its number again.
                for connection in connections { connection.close() }
                return
            }
            guard connections.count == program.pending.count else {
                // A stream's connection did not arrive in time.
                for connection in connections { connection.close() }
                programs[id] = nil
                refuse(program.start, .unreachable, on: program.link)
                return
            }
            program.pending = []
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
            let start = program.start
            let streams = start.streams
            // A directory that the machine does not share starts the program in the home
            // directory, never in an unshared folder.
            let workingDirectory =
                (try? environment.share.macPath(forGuestPath: start.workingDirectory).get())
                ?? environment.home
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
                    let copy = fcntl(secondary, F_DUPFD_CLOEXEC, 0)
                    guard copy >= 0 else {
                        failed = true
                        break
                    }
                    program.terminalCopy = OwnedDescriptor(copy)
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
                Self.release(program.terminalCopy, discarding: true)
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
                Self.release(program.terminalCopy, discarding: true)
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
                Self.release(program.terminalCopy, discarding: true)
                Task { await Self.finish(process, grace: .zero, programGuard) }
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
                let outputEnded: @Sendable () -> Void = { [weak self, weak program] in
                    let first = counted.withLock { counted in
                        defer { counted = true }
                        return !counted
                    }
                    guard first, let program else { return }
                    Task { await self?.outputEnded(id, program) }
                }
                // A terminal's relay that has ended, as when the guest's connection is lost, reads
                // no more: the terminal hangs up, so that no exit waits for output.
                let isTerminal = plain.kind == .terminal
                let copy = isTerminal ? program.terminalCopy : nil
                let hangUp: @Sendable () -> Void = {
                    Self.release(copy, discarding: true)
                    if isTerminal { process.hangUpTerminal() }
                }
                let relay = ByteRelay.start(
                    plain, stream: connection, role: .host, sentEnd: isOutput ? outputEnded : nil
                ) { [weak self, weak program] _ in
                    hangUp()
                    if isOutput { outputEnded() }
                    guard let program else { return }
                    Task { await self?.relayEnded(program) }
                }
                if let relay {
                    program.relays.append((relay, isOutput))
                    program.openRelays += 1
                } else {
                    hangUp()
                    if isOutput { program.openOutputs -= 1 }
                }
            }
            program.link.send(.control(.macStarted(id: id)))
            // An end that arrived while the program started.
            if program.ended {
                end(id, program, resetStreams: true)
            }
            let stopped: @Sendable () -> Void = { [weak self] in
                Task { await self?.stopped(id, program) }
            }
            Task { [weak self] in
                let exit = await runOnDedicatedThread { () -> MacProgramExit in
                    process.waitForExit(stopped: stopped)
                }
                await self?.exited(id, program, exit)
            }
        }

        // MARK: A program's end
        //
        // What is told late may concern a program that is forgotten, whose number another has.

        /// The program stopped, as by Ctrl-Z: the client stops too, as a Linux program would.
        /// Told once until the client continues it, since macOS reports a stop in `exec` twice.
        private func stopped(_ id: UInt32, _ program: Program) {
            guard programs[id] === program, program.exit == nil, !program.stopIsTold else { return }
            program.stopIsTold = true
            program.link.send(.control(.macStopped(id: id)))
        }

        private func outputEnded(_ id: UInt32, _ program: Program) {
            guard programs[id] === program else { return }
            program.openOutputs -= 1
            if program.openOutputs <= 0, program.exit != nil { report(id, program) }
        }

        private func relayEnded(_ program: Program) {
            program.openRelays -= 1
            if program.openRelays == 0 { withOpenStreams.removeAll { $0 === program } }
        }

        private func exited(_ id: UInt32, _ program: Program, _ exit: MacProgramExit) {
            guard programs[id] === program else { return }
            program.exit = exit
            // The relay has read the last output, or the monitor's exit would not have come. The
            // exit has revoked the terminal already; the copy's number is closed here.
            Self.release(program.terminalCopy, discarding: false)
            if program.openOutputs <= 0 {
                report(id, program)
                return
            }
            let grace = environment.outputGrace
            Task { [weak self] in
                try? await Task.sleep(for: grace)
                await self?.reportIfPending(id, program)
            }
        }

        private func reportIfPending(_ id: UInt32, _ program: Program) {
            guard programs[id] === program else { return }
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
            forgetIfDone(id, program)
        }

        /// The guest process ended, the machine stops, or the switch was turned off: SIGHUP,
        /// then SIGKILL after the grace period, and every stream reset.
        private func end(_ id: UInt32, _ program: Program, resetStreams: Bool) {
            program.ended = true
            guard program.pending.isEmpty else {
                // Nothing has started. After the switch alone, the client still waits.
                for pending in program.pending { environment.gate.cancel(pending) }
                programs[id] = nil
                if !resetStreams { refuse(program.start, .switchedOff, on: program.link) }
                return
            }
            // With its streams reset, nothing reads the terminal any more, and the exit must not
            // wait for it. Otherwise the relays go on, and the copy keeps what the program writes
            // as it ends, as on SIGHUP, until they have read it or end themselves.
            if resetStreams { Self.release(program.terminalCopy, discarding: true) }
            guard let process = program.process else { return }
            if resetStreams {
                for entry in program.relays { entry.relay.abort() }
            } else if process.terminal {
                // A guest that does not read, as with its output stopped by Ctrl-S, must not keep
                // the exit waiting: after the grace and the output's, the relay is reset.
                let limit = environment.endGrace + environment.outputGrace
                Task { [weak self] in
                    try? await Task.sleep(for: limit)
                    await self?.resetIfStillRunning(id, program)
                }
            }
            reap(id, program, process)
        }

        private func resetIfStillRunning(_ id: UInt32, _ program: Program) {
            guard programs[id] === program, program.exit == nil else { return }
            let name = MacProgramLogLine.executableName(program.executable)
            note("\(machine): \(name) did not end; resetting its terminal")
            for entry in program.relays { entry.relay.abort() }
        }

        /// Closes the daemon's copy of a program's terminal once. `discarding` first drops the
        /// output that nothing will read: a last close would wait 0.6 s for it, and the
        /// monitor's exit with it.
        private static func release(_ copy: OwnedDescriptor?, discarding: Bool) {
            guard let descriptor = copy?.take(), descriptor >= 0 else { return }
            if discarding { _ = tcflush(descriptor, TCOFLUSH) }
            Darwin.close(descriptor)
        }

        private func reap(_ id: UInt32, _ program: Program, _ process: MacProgramProcess) {
            guard !program.isBeingReaped else { return }
            program.isBeingReaped = true
            let grace = environment.endGrace
            let programGuard = environment.programGuard
            Task { [weak self] in
                await Self.finish(process, grace: grace, programGuard)
                await self?.reaped(id, program)
            }
        }

        /// Ends and reaps a program, and has the guard forget it and its monitor. The guard's link
        /// keeps a record that it could not send, and would give it to the next guard.
        private static func finish(
            _ process: MacProgramProcess, grace: Duration, _ programGuard: MacProgramGuardLink
        ) async {
            await process.finish(grace: grace, programGuard: programGuard)
            let recorded = Set([process.pid, process.child])
            await runOnDedicatedThread { recorded.forEach(programGuard.remove) }
        }

        private func reaped(_ id: UInt32, _ program: Program) {
            // Nothing of the program's group writes any more. A pipe's relay sends what the pipe
            // holds now, however late the guest reads it, and then ends, although a descendant
            // outside the group may still hold the pipe; a terminal's ends on its own. Standard
            // input has no reader any longer: its relay is reset.
            for entry in program.relays {
                if entry.isOutput { entry.relay.finishSending() } else { entry.relay.abort() }
            }
            program.reaped = true
            forgetIfDone(id, program)
        }

        /// Takes a program off the list once it has been reaped and its exit has been reported,
        /// whichever comes last: the report looks the program up there.
        private func forgetIfDone(_ id: UInt32, _ program: Program) {
            guard program.reaped, program.reported, programs[id] === program else { return }
            if program.openRelays > 0 { withOpenStreams.append(program) }
            programs[id] = nil
        }

        private func note(_ line: String) {
            let heldBack = logWindow.holdsBackLines
            for admitted in logWindow.admit(line, prefix: "\(machine)") {
                log.notice(admitted)
            }
            // The count of the lines held back is logged when the window ends, even if no
            // later line comes to carry it and the machine has stopped.
            if !heldBack, logWindow.holdsBackLines {
                let interval = logWindow.interval
                Task {
                    try? await Task.sleep(for: interval)
                    reportHeldBackLines()
                }
            }
        }

        private func reportHeldBackLines() {
            for line in logWindow.takeHeldBack(prefix: "\(machine)") { log.notice(line) }
        }
    }

    // MARK: Clipboard and open

    /// The clipboard, the opener, and the session that the built-in requests use
    /// (docs/decisions/0026-clipboard-and-open.md), shared by every machine of the daemon.
    public struct MacServices: Sendable {
        public var clipboard: any MacClipboard
        public var opener: any MacOpener
        public var session: MacSession
        /// Returns when an open call has taken too long; 10 seconds, or a test's own.
        public var openDeadline: @Sendable () async -> Void

        public static let openTimeout = Duration.seconds(10)

        public init(
            clipboard: any MacClipboard, opener: any MacOpener, session: MacSession,
            openDeadline: @escaping @Sendable () async -> Void = {
                try? await Task.sleep(for: MacServices.openTimeout)
            }
        ) {
            self.clipboard = clipboard
            self.opener = opener
            self.session = session
            self.openDeadline = openDeadline
        }
    }

    extension MacProgramHost {
        /// A clipboard or open request, from `macStart` until its outcome is reported.
        final class BuiltIn: @unchecked Sendable {
            let start: MacStart
            let link: ChannelLink
            var kind: String
            var pending: DialBackGate.Pending?
            var relay: ByteRelay?
            var ended = false
            let startedAt = ContinuousClock.now

            private enum Turn { case waits, handedOver, withdrawn }
            /// Locked, because the clipboard takes a request on the main thread.
            private let turn = OSAllocatedUnfairLock(initialState: Turn.waits)

            init(start: MacStart, link: ChannelLink, kind: String) {
                self.start = start
                self.link = link
                self.kind = kind
            }

            var isWithdrawn: Bool { turn.withLock { $0 == .withdrawn } }

            /// The clipboard or Launch Services takes the request, which then reports its own
            /// outcome, also after the switch was turned off. `false` if it was withdrawn first.
            func handOver() -> Bool {
                turn.withLock { turn in
                    if turn == .waits { turn = .handedOver }
                    return turn == .handedOver
                }
            }

            /// The switch was turned off. `false` if the request was handed over first.
            func withdraw() -> Bool {
                turn.withLock { turn in
                    if turn == .waits { turn = .withdrawn }
                    return turn == .withdrawn
                }
            }
        }

        /// The steps of a clipboard or open request that take time; the tests hold them.
        struct BuiltInSteps: Sendable {
            /// Carries the request out on a task of its own.
            var start: @Sendable (@escaping @Sendable () async -> Void) -> Void = { work in
                Task { await work() }
            }
            /// Both run on a thread of their own.
            var checkFile: @Sendable (OpenFileCheck, String) -> Result<OpenItem, OpenRefusal> = {
                $0.check(guestPath: $1)
            }
            var readText: @Sendable (Int32) -> (bytes: [UInt8], exceeded: Bool) = {
                MacProgramHost.readAll($0, limit: ClipboardText.maximumSize)
            }
        }

        enum BuiltInOutcome: Equatable {
            case done
            case refused(MacRefusal, reason: String?)
        }

        /// The log's name of a request: never its text, URL, scheme, or path.
        static func logKind(_ program: MacProgram, item: OpenItem?) -> String {
            switch program {
            case .clipboard(let operation): "clipboard: \(operation.rawValue)"
            case .open: "open: \(item?.logKind ?? "request")"
            case .named, .shared: "mac"
            }
        }

        /// Decides what needs no wait, then carries the request out on a task of its own, so
        /// that the channel goes on.
        fileprivate func beginBuiltIn(_ start: MacStart, on link: ChannelLink) {
            guard let services = environment.services else {
                // A test daemon without its test options (`mawd serve`, decision record 0026).
                if case .open = start.program {
                    refuse(
                        start, .openFailed, reason: "this daemon opens nothing on the Mac",
                        on: link)
                } else {
                    refuse(
                        start, .clipboardUnavailable,
                        reason: "this daemon does not use the Mac's clipboard", on: link)
                }
                return
            }
            // Decision 10 comes before anything is read or checked.
            if let refusal = services.session.check() {
                refuse(start, refusal, on: link)
                return
            }
            let builtIn = BuiltIn(
                start: start, link: link, kind: Self.logKind(start.program, item: nil))
            if !start.streams.isEmpty {
                do {
                    builtIn.pending = try environment.gate.expect()
                } catch {
                    refuse(start, .busy, on: link)
                    return
                }
            }
            builtIns[start.id] = builtIn
            steps.start { [weak self] in await self?.runBuiltIn(start.id, builtIn, services) }
        }

        /// Between its steps, a request looks whether it is still in progress: the switch may
        /// have been turned off, which refuses it (`switchedOff`).
        private func runBuiltIn(_ id: UInt32, _ builtIn: BuiltIn, _ services: MacServices) async {
            guard builtIns[id] === builtIn else { return }
            switch builtIn.start.program {
            case .open(let target):
                await open(id, builtIn, target, services)
            case .clipboard(.paste):
                let content = await services.clipboard.paste {
                    builtIn.isWithdrawn ? .switchedOff : services.session.check()
                }
                switch content {
                case .refused(let refusal, let reason):
                    finish(id, builtIn, .refused(refusal, reason: reason))
                case .text(let bytes):
                    await paste(id, builtIn, bytes)
                }
            case .clipboard(.copy):
                await copy(id, builtIn, services)
            case .named, .shared:
                finish(id, builtIn, .refused(.invalidRequest, reason: nil))
            }
        }

        private func open(
            _ id: UInt32, _ builtIn: BuiltIn, _ target: String, _ services: MacServices
        ) async {
            let item: OpenItem
            do throws(OpenTarget.Problem) {
                switch try OpenTarget.classify(target) {
                case .url(let url):
                    item = .url(url)
                case .path(let path):
                    builtIn.kind = "open: file"
                    let check = OpenFileCheck(share: environment.share)
                    let checkFile = steps.checkFile
                    let result = await runOnDedicatedThread { checkFile(check, path) }
                    switch result {
                    case .success(let checked): item = checked
                    case .failure(let refusal):
                        finish(id, builtIn, .refused(refusal.refusal, reason: refusal.reason))
                        return
                    }
                }
            } catch {
                // The client refuses an invalid target itself; only another agent sends one.
                builtIn.kind = "open: url"
                finish(
                    id, builtIn,
                    .refused(
                        error == .schemeRefused ? .openSchemeRefused : .invalidRequest, reason: nil)
                )
                return
            }
            builtIn.kind = Self.logKind(builtIn.start.program, item: item)
            // The screen may have been locked while the file was checked.
            if let refusal = services.session.check() {
                finish(id, builtIn, .refused(refusal, reason: nil))
                return
            }
            guard builtIn.handOver() else { return }
            let failure = await Self.open(
                item, with: services.opener, deadline: services.openDeadline)
            if let failure {
                finish(id, builtIn, .refused(.openFailed, reason: failure))
                return
            }
            builtIn.link.send(.control(.macAccepted(id: id, nonces: [])))
            finish(id, builtIn, .done)
        }

        /// Opens `item`, or gives up once `deadline` returns first; Launch Services' call
        /// cannot be cancelled and is left to end on its own.
        static func open(
            _ item: OpenItem, with opener: any MacOpener,
            deadline: @escaping @Sendable () async -> Void
        ) async -> String? {
            let answered = OSAllocatedUnfairLock(initialState: false)
            let tasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
            let result = await withCheckedContinuation {
                (continuation: CheckedContinuation<String?, Never>) in
                @Sendable func answer(_ value: String?) {
                    let first = answered.withLock { answered in
                        defer { answered = true }
                        return !answered
                    }
                    if first { continuation.resume(returning: value) }
                }
                let opening = Task { answer(await opener.open(item)) }
                let waiting = Task {
                    await deadline()
                    answer("the Mac did not answer within \(MacServices.openTimeout)")
                }
                tasks.withLock { $0 = [opening, waiting] }
            }
            tasks.withLock { tasks in
                for task in tasks { task.cancel() }
            }
            return result
        }

        /// Accepts the request with its one stream and waits for the agent's connection.
        private func connect(_ id: UInt32, _ builtIn: BuiltIn) async -> OwnedDescriptor? {
            guard let pending = builtIn.pending, !builtIn.ended else {
                // Ended while the clipboard was read: the request is forgotten all the same.
                finish(id, builtIn, .refused(.unreachable, reason: nil))
                return nil
            }
            builtIn.link.send(.control(.macAccepted(id: id, nonces: [pending.nonce])))
            let connection = await environment.gate.connection(for: pending)
            builtIn.pending = nil
            guard let connection, !builtIn.ended else {
                connection?.close()
                finish(id, builtIn, .refused(.unreachable, reason: nil))
                return nil
            }
            return connection
        }

        /// Relays `connection` to a socket pair whose other end the daemon reads or writes;
        /// returns that end and the relay's ending.
        private func relay(_ builtIn: BuiltIn, _ connection: OwnedDescriptor) -> (
            OwnedDescriptor, AsyncStream<ByteRelay.Ending>
        )? {
            var pair: [Int32] = [-1, -1]
            guard maw_socketpair(&pair) == 0 else {
                connection.close()
                return nil
            }
            let (endings, continuation) = AsyncStream.makeStream(of: ByteRelay.Ending.self)
            guard
                let relay = ByteRelay.start(
                    .socket(OwnedDescriptor(pair[1])), stream: connection, role: .host,
                    finished: { ending in
                        continuation.yield(ending)
                        continuation.finish()
                    })
            else {
                Darwin.close(pair[0])
                return nil
            }
            builtIn.relay = relay
            return (OwnedDescriptor(pair[0]), endings)
        }

        private static func ending(_ endings: AsyncStream<ByteRelay.Ending>) async
            -> ByteRelay.Ending
        {
            var ending = ByteRelay.Ending.aborted
            for await value in endings { ending = value }
            return ending
        }

        private func paste(_ id: UInt32, _ builtIn: BuiltIn, _ bytes: [UInt8]) async {
            guard let connection = await connect(id, builtIn) else { return }
            guard let (ours, endings) = relay(builtIn, connection) else {
                finish(id, builtIn, .refused(.unreachable, reason: nil))
                return
            }
            let descriptor = ours.rawValue
            await runOnDedicatedThread {
                try? writeAll(bytes, to: descriptor)
                _ = shutdown(descriptor, SHUT_WR)
            }
            let ending = await Self.ending(endings)
            ours.close()
            finish(id, builtIn, ending == .completed ? .done : .refused(.unreachable, reason: nil))
        }

        private func copy(_ id: UInt32, _ builtIn: BuiltIn, _ services: MacServices) async {
            guard let connection = await connect(id, builtIn) else { return }
            guard let (ours, endings) = relay(builtIn, connection) else {
                finish(id, builtIn, .refused(.unreachable, reason: nil))
                return
            }
            let descriptor = ours.rawValue
            // Nothing goes back to the guest: that direction ends at once.
            _ = shutdown(descriptor, SHUT_WR)
            let readText = steps.readText
            let (bytes, exceeded) = await runOnDedicatedThread { readText(descriptor) }
            if exceeded { builtIn.relay?.abort() }
            let ending = await Self.ending(endings)
            ours.close()
            if exceeded {
                finish(id, builtIn, .refused(.clipboardTooLarge, reason: nil))
                return
            }
            // A stream that ended without its end, as when the client was killed, changes
            // nothing.
            guard ending == .completed else {
                finish(id, builtIn, .refused(.unreachable, reason: nil))
                return
            }
            if let refusal = ClipboardRules.copyRefusal(bytes) {
                finish(id, builtIn, .refused(refusal, reason: nil))
                return
            }
            // The session may have been locked while the text was typed.
            let copied = await services.clipboard.copy(bytes) {
                services.session.check() ?? (builtIn.handOver() ? nil : .switchedOff)
            }
            if let (refusal, reason) = copied {
                finish(id, builtIn, .refused(refusal, reason: reason))
                return
            }
            finish(id, builtIn, .done)
        }

        /// Reads `descriptor` to its end, or until it has given more than `limit` bytes.
        static func readAll(_ descriptor: Int32, limit: Int) -> (bytes: [UInt8], exceeded: Bool) {
            var bytes: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: AgentProtocol.streamChunkSize)
            while true {
                let count = buffer.withUnsafeMutableBytes {
                    read(descriptor, $0.baseAddress, $0.count)
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return (bytes, false) }
                bytes += buffer[..<count]
                if bytes.count > limit { return (bytes, true) }
            }
        }

        /// Logs the outcome, then reports it unless the guest has gone: whoever learns of it
        /// finds it logged.
        private func finish(_ id: UInt32, _ builtIn: BuiltIn, _ outcome: BuiltInOutcome) {
            guard builtIns[id] === builtIn else { return }
            builtIns[id] = nil
            if let pending = builtIn.pending { environment.gate.cancel(pending) }
            builtIn.pending = nil
            let message: ControlMessage
            let word: String
            switch outcome {
            case .done:
                word = "done"
                message = .macExited(id: id, exit: .code(0))
            case .refused(let refusal, let reason):
                word = refusal.rawValue
                let shown = reason.map {
                    DisplayableText.make(
                        $0, replacement: "?", byteLimit: ControlMessage.maximumMacReasonSize)
                }
                message = .macRefused(id: id, refusal: refusal, reason: shown)
            }
            note(
                MacProgramLogLine.builtIn(
                    machine: "\(machine)", kind: builtIn.kind, guestUser: builtIn.start.user,
                    duration: .now - builtIn.startedAt, outcome: word))
            if !builtIn.ended { builtIn.link.send(.control(message)) }
        }

        /// The guest's end, the channel's, the machine's stop, or the switch's turn off once
        /// the request has been refused: nothing more is reported, and the stream is reset.
        fileprivate func endBuiltIn(_ builtIn: BuiltIn) {
            builtIn.ended = true
            if let pending = builtIn.pending { environment.gate.cancel(pending) }
            builtIn.pending = nil
            builtIn.relay?.abort()
        }
    }

    extension ByteRelay.Plain {
        /// Whether the plain side carries a Mac program's output to the guest.
        fileprivate var carriesOutput: Bool { kind == .terminal || reader != nil }
    }
#endif
