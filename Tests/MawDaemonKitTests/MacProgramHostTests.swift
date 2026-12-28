import CMawSystem
import Darwin
import Foundation
import MawCore
import MawProtocol
import MawVirtualization
import Testing
import os

@testable import MawDaemonKit

/// The daemon's side of Mac programs with a real `DialBackGate` and real Mac programs, those
/// that phase 09's Part 1 named; the test plays the guest agent and the client.
/// In a suite named `Load` (decision record 0018): its tests wait in blocking reads on the
/// cooperative pool, so they run one at a time, never beside the general group.
enum MacProgramHostTests {
    @Suite(.serialized, .timeLimit(.minutes(2))) struct Load {
        static let patience = Duration.seconds(20)

        /// The agent's side of the interop channel.
        final class FakeAgent: @unchecked Sendable {
            /// With nonces for an hour: no test waits for one to expire, and none may expire while
            /// a busy Mac delays a test.
            let gate: DialBackGate = {
                var limits = DialBackGate.Limits()
                limits.nonceLifetime = .seconds(3600)
                return DialBackGate(limits: limits) { _ in }
            }()
            let lock = ConditionLock()
            var channel: FrameConnection?

            var openChannel: @Sendable () async throws(MawError) -> OwnedDescriptor {
                { () throws(MawError) -> OwnedDescriptor in
                    var fds: [Int32] = [-1, -1]
                    guard maw_socketpair(&fds) == 0 else {
                        throw .guestAgentUnavailable(reason: "socketpair")
                    }
                    let agentSide = OwnedDescriptor(fds[1])
                    _ = startDetachedThread { self.accept(agentSide) }
                    return OwnedDescriptor(fds[0])
                }
            }

            private func accept(_ descriptor: OwnedDescriptor) {
                guard let connection = try? FrameConnection(descriptor),
                    (try? connection.exchangeVersions(
                        until: .now + MacProgramHostTests.Load.patience))
                        != nil,
                    (try? connection.receiveControl(
                        until: .now + MacProgramHostTests.Load.patience, expecting: "")) == .interop
                else { return }
                lock.withLock { channel = connection }
            }

            func waitForChannel() -> FrameConnection? {
                let deadline = ContinuousClock.now + MacProgramHostTests.Load.patience
                while ContinuousClock.now < deadline {
                    if let channel = lock.withLock({ channel }) { return channel }
                    usleep(5_000)
                }
                return nil
            }

            func send(_ message: ControlMessage) throws {
                let channel = try #require(waitForChannel())
                channel.enqueue(.control(message))
                try channel.flush(until: .now + MacProgramHostTests.Load.patience)
            }

            func next() throws -> ControlMessage {
                try next(within: MacProgramHostTests.Load.patience)
            }

            /// The next message, or a thrown error once `limit` has passed without one.
            func next(within limit: Duration) throws -> ControlMessage {
                let channel = try #require(waitForChannel())
                return try channel.receiveControl(until: .now + limit, expecting: "a message")
            }

            /// Dials one connection per nonce through the gate, as the agent does, and returns the
            /// guest's ends, positioned after the nonce.
            func dial(_ nonces: [DialBackNonce]) throws -> [OwnedDescriptor] {
                try nonces.map { nonce in
                    var fds: [Int32] = [-1, -1]
                    try #require(maw_socketpair(&fds) == 0)
                    let host = OwnedDescriptor(fds[0])
                    let guest = OwnedDescriptor(fds[1])
                    try writeAll(Frame.dialBackNonce(nonce).encoded, to: guest.rawValue)
                    try #require(gate.admit(sourcePort: 1023) == nil)
                    _ = startDetachedThread { [gate] in _ = gate.authenticate(host) }
                    return guest
                }
            }
        }

        final class Switch: @unchecked Sendable {
            let lock = ConditionLock()
            var on = true
            /// While true, a read returns only once released, with the value it read first.
            var holdsReads = false
            /// Ended with the switch, which its host holds, and so with the host.
            var released: AsyncStream<Void>.Continuation?
            deinit { released?.finish() }
            var reads = 0
            var isOn: Bool {
                lock.withLock {
                    let value = on
                    reads += 1
                    lock.broadcast()
                    while holdsReads { lock.wait() }
                    return value
                }
            }
        }

        static func host(
            _ agent: FakeAgent, enabled: Switch = Switch(),
            programGuard: MacProgramGuardLink = MacProgramGuardLink(
                launch: MacProgramGuardTests.inProcessGuard),
            share: MacShareScope? = nil, outputGrace: Duration = .milliseconds(250),
            endGrace: Duration = .milliseconds(500),
            limits: InteropPolicy.Limits = .init(), log: DaemonLog = DaemonLog(),
            logWindow: LogWindow = LogWindow(), activity: MachineActivity? = nil
        ) -> MacProgramHost {
            MacProgramHost(
                machine: .distribution(try! DistroName("Test")),
                environment: MacProgramHost.Environment(
                    openChannel: agent.openChannel, gate: agent.gate, home: NSHomeDirectory(),
                    daemonEnvironment: ["HOME": NSHomeDirectory()], isEnabled: { enabled.isOn },
                    programGuard: programGuard, outputGrace: outputGrace, endGrace: endGrace,
                    limits: limits, activity: activity, share: share, logWindow: logWindow),
                log: log)
        }

        /// A program that no delay within a run can end by itself: `/bin/sleep` for an hour, twice
        /// the 30-minute limit of CI's job (.github/workflows/ci.yml). With `sleep 30`, a test
        /// that CI delayed by more than 30 seconds saw the program end by itself. The fraction is
        /// the test's own, so that `pattern` finds this program and no other.
        struct LastingProgram {
            let arguments: [String]
            let pattern: String

            init() {
                let token = UInt32.random(in: 100_000...999_999)
                arguments = ["/bin/sleep", "3600.\(token)"]
                pattern = "^/bin/sleep 3600\\.\(token)$"
            }

            /// Whether the program runs, by `pgrep`; nil if `pgrep` did not answer in time.
            func isRunning() -> Bool? {
                switch MacProgramHostTests.Load.run("/usr/bin/pgrep", ["-f", pattern]) {
                case 0: true
                case 1: false
                default: nil
                }
            }

            /// Ends the program with SIGKILL, on every path of the test that started it. The host
            /// started it and reaps it; this only signals it.
            func end() {
                _ = MacProgramHostTests.Load.run("/usr/bin/pkill", ["-KILL", "-f", pattern])
            }
        }

        /// Runs a tool to its exit, for at most five seconds, and returns its status, or nil if it
        /// did not end in time.
        static func run(_ tool: String, _ arguments: [String]) -> Int32? {
            let process = Process()
            process.executableURL = URL(filePath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let deadline = ContinuousClock.now + .seconds(5)
            while process.isRunning, ContinuousClock.now < deadline { usleep(10_000) }
            guard !process.isRunning else {
                process.terminate()
                return nil
            }
            return process.terminationStatus
        }

        static func start(_ arguments: [String], id: UInt32 = 1) -> MacStart {
            MacStart(
                id: id, caller: .defaultUser, user: 1000, program: .named(arguments[0]),
                arguments: arguments, workingDirectory: "/tmp")
        }

        /// The bytes of a framed stream until its end, and sends this side's end.
        static func drain(_ descriptor: OwnedDescriptor) throws -> [UInt8] {
            try writeAll(FramedStream.endFrame, to: descriptor.rawValue)
            var decoder = FrameDecoder()
            var bytes: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 65536)
            let deadline = ContinuousClock.now + patience
            while ContinuousClock.now < deadline {
                while let frame = try decoder.nextFrame() {
                    if frame.type == .streamEnd { return bytes }
                    bytes += frame.payload
                }
                var request = pollfd(fd: descriptor.rawValue, events: Int16(POLLIN), revents: 0)
                guard poll(&request, 1, 100) > 0 else { continue }
                let count = read(descriptor.rawValue, &buffer, buffer.count)
                try #require(count > 0, "the stream ended before its end")
                decoder.append(buffer[..<count])
            }
            Issue.record("no end within \(patience)")
            return bytes
        }

        @Test func runsAProgramAndReportsItsOutputAndExit() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            try agent.send(.macStart(Self.start(["/bin/echo", "a b", "$HOME"])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            #expect(nonces.count == 3)
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try writeAll(FramedStream.endFrame, to: streams[0].rawValue)
            #expect(String(decoding: try Self.drain(streams[1]), as: UTF8.self) == "a b $HOME\n")
            #expect(try Self.drain(streams[2]).isEmpty)
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
        }

        /// In terminal mode, the exit is reported once the program's output has ended, while
        /// the terminal's input, on the same connection, still waits for `macExited`: not after
        /// the 250 ms that a descendant holding the output open would cost.
        @Test func reportsATerminalProgramsExitWithoutWaitingForItsInput() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            var start = Self.start(["/usr/bin/true"])
            start.terminal = MacTerminal(rows: 24, columns: 80, type: "xterm", standardError: true)
            try agent.send(.macStart(start))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            #expect(nonces.count == 1)
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            let started = ContinuousClock.now
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            let elapsed = ContinuousClock.now - started
            #expect(elapsed < .milliseconds(150), "macExited after \(elapsed)")
            // As the client does: the terminal's input ends after macExited.
            _ = try Self.drain(streams[0])
        }

        // MARK: The terminal's last output

        static func inATerminal(_ arguments: [String]) -> MacStart {
            var start = Self.start(arguments)
            start.terminal = MacTerminal(rows: 24, columns: 80, type: "xterm", standardError: true)
            return start
        }

        /// A program in a terminal that writes its last line and exits while the terminal's
        /// output is stopped by Ctrl-S. Without IXANY, which a new terminal has, only Ctrl-Q
        /// restarts the output, so the last output stays unread at the program's exit.
        final class EndingWithOutputUnread {
            /// Where the program reports its process ID.
            let pipe: ProgramPipe

            init() throws { pipe = try ProgramPipe() }

            var start: MacStart {
                MacProgramHostTests.Load.inATerminal([
                    "/bin/sh", "-c",
                    "exec 3>\"$0\"; echo pid $$ >&3; stty -ixany; echo ready; read line; "
                        + "echo last line",
                    pipe.path,
                ])
            }

            /// Waits for `ready`, stops the terminal's output, sends the line, and waits until
            /// the program has exited.
            func run(through stream: OwnedDescriptor) throws {
                let ready = try MacProgramHostTests.Load.readOutput(stream) {
                    String(decoding: $0, as: UTF8.self).contains("ready")
                }
                try #require(!ready.ended, "the stream ended before the program was ready")
                let exit = try #require(
                    pipe.watchProcess(within: MacProgramHostTests.Load.patience),
                    "the program did not report its process ID")
                let keys = Frame(type: .streamData, payload: [0x13] + Array("go\n".utf8))
                try writeAll(keys.encoded, to: stream.rawValue)
                try #require(
                    exit.wait(within: MacProgramHostTests.Load.patience),
                    "the program did not exit")
            }
        }

        /// A FIFO that a test's program opens for writing, as descriptor 3: the test waits with
        /// poll(2) for what the program writes to it. The test holds a writer of its own, so
        /// that the FIFO never reads as ended. macOS reports neither through poll(2) nor through
        /// kqueue that the last writer closed a FIFO, so an exit is watched with `watchProcess`.
        final class ProgramPipe {
            let path: String
            private let reader: Int32
            private let keeper: Int32
            private var received: [UInt8] = []

            init() throws {
                path = FileManager.default.temporaryDirectory
                    .appending(path: "maw-pipe-\(UUID().uuidString)").path(percentEncoded: false)
                try #require(mkfifo(path, 0o600) == 0)
                reader = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                keeper = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
                try #require(reader >= 0 && keeper >= 0)
            }

            deinit {
                close(reader)
                close(keeper)
                unlink(path)
            }

            /// Writes a line into the FIFO, for a program that reads it.
            func write(_ line: String) throws {
                try writeAll(Array("\(line)\n".utf8), to: keeper)
            }

            /// Fills the FIFO, so that the next write to it waits for its reader.
            func fill() {
                while Darwin.write(keeper, "\n", 1) == 1 {}
            }

            /// A guard that is this FIFO: the test reads what the daemon tells it.
            var guardLink: MacProgramGuardLink {
                MacProgramGuardLink(launch: { [path] in
                    let writer = open(path, O_WRONLY | O_CLOEXEC)
                    return writer >= 0 ? OwnedDescriptor(writer) : nil
                })
            }

            /// What has arrived.
            var text: String { String(decoding: received, as: UTF8.self) }

            /// Whether `text` arrived within `limit`.
            func wait(for text: String, within limit: Duration) -> Bool {
                let deadline = ContinuousClock.now + limit
                while !String(decoding: received, as: UTF8.self).contains(text) {
                    guard let count = readSome(until: deadline), count > 0 else { return false }
                }
                return true
            }

            /// Waits for the line `pid <number>` that a program writes with `echo pid $$ >&3`,
            /// and watches that process's exit, or `nil` after `limit`.
            func watchProcess(within limit: Duration) -> ProcessExit? {
                number(after: "pid ", within: limit).map { ProcessExit(pid_t($0)) }
            }

            /// Waits for a line of `text` and a number, or `nil` after `limit`.
            func number(after text: String, within limit: Duration) -> Int? {
                let deadline = ContinuousClock.now + limit
                while true {
                    let lines = String(decoding: received, as: UTF8.self)
                    if let start = lines.range(of: text),
                        let end = lines[start.upperBound...].firstIndex(of: "\n"),
                        let number = Int(lines[start.upperBound..<end])
                    {
                        return number
                    }
                    guard let count = readSome(until: deadline), count > 0 else { return nil }
                }
            }

            /// Reads what has arrived: its count, 0 at the end, or `nil` at the deadline.
            private func readSome(until deadline: ContinuousClock.Instant) -> Int? {
                while true {
                    let left = deadline - .now
                    guard left > .zero else { return nil }
                    let milliseconds =
                        left.components.seconds * 1000
                        + left.components.attoseconds / 1_000_000_000_000_000 + 1
                    var entry = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&entry, 1, Int32(clamping: milliseconds))
                    if ready < 0, errno == EINTR { continue }
                    guard ready > 0 else { return nil }
                    var buffer = [UInt8](repeating: 0, count: 256)
                    let count = read(reader, &buffer, buffer.count)
                    if count >= 0 {
                        received += buffer.prefix(count)
                        return count
                    }
                    guard errno == EAGAIN || errno == EINTR else { return nil }
                }
            }
        }

        /// A process's exit, watched through kqueue (`EVFILT_PROC`, `NOTE_EXIT`) from the moment
        /// it is made; a process that has exited already counts as exited, then and later.
        final class ProcessExit {
            let pid: pid_t
            private let queue: Int32
            private var gone: Bool

            init(_ pid: pid_t) {
                self.pid = pid
                queue = kqueue()
                var change = kevent(
                    ident: UInt(pid), filter: Int16(EVFILT_PROC),
                    flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT), data: 0,
                    udata: nil)
                gone = kevent(queue, &change, 1, nil, 0, nil) < 0 && errno == ESRCH
            }

            deinit { close(queue) }

            /// Whether the process exited within `limit`.
            func wait(within limit: Duration) -> Bool {
                if gone { return true }
                let deadline = ContinuousClock.now + limit
                while true {
                    let left = deadline - .now
                    guard left > .zero else { return false }
                    var timeout = timespec(
                        tv_sec: Int(left.components.seconds),
                        tv_nsec: Int(left.components.attoseconds / 1_000_000_000))
                    var event = kevent()
                    let count = kevent(queue, nil, 0, &event, 1, &timeout)
                    if count > 0 {
                        gone = true  // The queue tells it once only.
                        return true
                    }
                    if count == 0 || errno != EINTR { return false }
                }
            }
        }

        /// Reads a framed stream until `done` holds for its bytes or it ends; returns the bytes
        /// and whether the stream ended.
        static func readOutput(_ descriptor: OwnedDescriptor, until done: ([UInt8]) -> Bool)
            throws -> (bytes: [UInt8], ended: Bool)
        {
            var decoder = FrameDecoder()
            var bytes: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 65536)
            let deadline = ContinuousClock.now + patience
            while ContinuousClock.now < deadline {
                while let frame = try decoder.nextFrame() {
                    if frame.type == .streamEnd { return (bytes, true) }
                    bytes += frame.payload
                    if done(bytes) { return (bytes, false) }
                }
                var request = pollfd(fd: descriptor.rawValue, events: Int16(POLLIN), revents: 0)
                guard poll(&request, 1, 100) > 0 else { continue }
                let count = read(descriptor.rawValue, &buffer, buffer.count)
                if count <= 0 { return (bytes, true) }
                decoder.append(buffer[..<count])
            }
            Issue.record("the stream neither ended nor gave what was awaited within \(patience)")
            return (bytes, false)
        }

        /// The guest's connection is reset after the program has exited with output unread:
        /// `macExited` is still sent, within 5 s. The daemon's copy of the terminal must not
        /// keep the monitor's exit waiting for a relay that reads no more.
        @Test func reportsTheExitWhenTheConnectionIsResetWithOutputUnread() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let program = try EndingWithOutputUnread()
            try agent.send(.macStart(program.start))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try program.run(through: streams[0])
            let reset = ContinuousClock.now
            streams[0].close()
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            let elapsed = ContinuousClock.now - reset
            #expect(elapsed < .seconds(5), "macExited \(elapsed) after the reset")
        }

        /// The guest process ends after the program has exited with output unread: the daemon
        /// ends the program, and the monitor's exit does not wait for the output, within 5 s.
        @Test func endsAProgramThatExitedWithOutputUnreadWhenTheGuestProcessEnds() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let program = try EndingWithOutputUnread()
            try agent.send(.macStart(program.start))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try program.run(through: streams[0])
            try agent.send(.macEnd(id: 1))
            // The daemon reports the exit once the monitor has exited.
            let exited = try? agent.next(within: .seconds(5))
            #expect(
                exited == .macExited(id: 1, exit: .code(0)), "the program had not ended after 5 s")
            withExtendedLifetime(streams) {}
        }

        /// Interop is switched off while a program in a terminal runs with output unread, here
        /// stopped by Ctrl-S: SIGHUP ends it, and its last output still reaches the guest once
        /// the output goes on (Ctrl-Q), because the relays go on after such an end. The long
        /// grace keeps the reset that bounds such an end out of the test.
        @Test func keepsTheLastOutputWhenInteropIsSwitchedOff() async throws {
            let agent = FakeAgent()
            let enabled = Switch()
            let host = Self.host(agent, enabled: enabled, endGrace: .seconds(60))
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            let pipe = try ProgramPipe()
            let script =
                "exec 3>\"$0\"; echo pid $$ >&3; stty -ixany; echo ready; read line; "
                + "echo last line; "
                + "echo sleeping >&3; exec " + program.arguments.joined(separator: " ")
            try agent.send(.macStart(Self.inATerminal(["/bin/sh", "-c", script, pipe.path])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            let ready = try Self.readOutput(streams[0]) {
                String(decoding: $0, as: UTF8.self).contains("ready")
            }
            try #require(!ready.ended, "the stream ended before the program was ready")
            let exit = try #require(
                pipe.watchProcess(within: Self.patience),
                "the program did not report its process ID")
            let keys = Frame(type: .streamData, payload: [0x13] + Array("go\n".utf8))
            try writeAll(keys.encoded, to: streams[0].rawValue)
            try #require(
                pipe.wait(for: "sleeping", within: Self.patience),
                "the program did not reach its sleep")
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()
            try #require(exit.wait(within: Self.patience), "SIGHUP did not end the program")
            try writeAll(Frame(type: .streamData, payload: [0x11]).encoded, to: streams[0].rawValue)
            let rest = try Self.readOutput(streams[0]) {
                String(decoding: $0, as: UTF8.self).contains("last line")
            }
            #expect(String(decoding: rest.bytes, as: UTF8.self).contains("last line"), "\(rest)")
            let exited = try agent.next()
            #expect(exited == .macExited(id: 1, exit: .signal(.hup)), "\(exited)")
        }

        /// Interop is switched off after a program in a terminal has exited with output that
        /// the guest does not read: the relays go on after such an end, but after the grace and
        /// the output's, the daemon resets the terminal, and the exit is reported within 5 s.
        @Test func boundsTheEndOfAProgramWhoseOutputIsNotReadAfterTheSwitch() async throws {
            let agent = FakeAgent()
            let enabled = Switch()
            let host = Self.host(agent, enabled: enabled)
            await host.start()
            defer { Task { await host.stop() } }
            let program = try EndingWithOutputUnread()
            try agent.send(.macStart(program.start))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try program.run(through: streams[0])
            let switched = ContinuousClock.now
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            let elapsed = ContinuousClock.now - switched
            #expect(elapsed < .seconds(5), "macExited \(elapsed) after the switch")
            withExtendedLifetime(streams) {}
        }

        /// A program whose output waits for its reader when it goes on with `command`: it writes
        /// numbered lines until its pipe has taken none for half a second, and tells `pipe` how
        /// many bytes it wrote. No fixed number would do: macOS gives a new pipe 512 bytes
        /// instead of 64 KiB while the Mac's pipes hold 16 MiB, and a program that has more to
        /// write than the pipe and the stream take waits for good.
        static func fillingItsOutput(_ pipe: ProgramPipe, then command: String) -> [String] {
            let writer = """
                use Fcntl; fcntl(STDOUT, F_SETFL, O_WRONLY | O_NONBLOCK);
                while ($refused < 50 && $n < 1000000) {
                    $lines .= ++$i . "\\n" while length $lines < 500;
                    if ($w = syswrite(STDOUT, $lines)) {
                        $n += $w; $refused = 0; substr($lines, 0, $w) = "";
                    } else { $refused++; select(undef, undef, undef, 0.01) }
                }
                open(PIPE, ">&=3"); syswrite(PIPE, "wrote $n\\n");
                """
            return [
                "/bin/sh", "-c", "exec 3>\"$0\"; /usr/bin/perl -e \"$1\"; \(command)", pipe.path,
                writer,
            ]
        }

        /// The first `count` bytes that such a program writes.
        static func numberedLines(_ count: Int) -> [UInt8] {
            Array((1...max(1, count)).lazy.flatMap { "\($0)\n".utf8 }.prefix(count))
        }

        /// Interop is switched off while a program's output waits for its reader, as in
        /// `mac yes | less`. The program is reaped before the grace for its output has passed;
        /// its exit is still reported and logged, because the client in Linux waits for it.
        @Test func reportsTheExitWhenInteropIsSwitchedOffWithOutputUnread() async throws {
            let agent = FakeAgent()
            let enabled = Switch()
            let events = StopEvents()
            let host = Self.host(agent, enabled: enabled, log: events.log)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            let pipe = try ProgramPipe()
            let arguments = Self.fillingItsOutput(
                pipe, then: "exec " + program.arguments.joined(separator: " "))
            try agent.send(.macStart(Self.start(arguments)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            _ = try #require(
                pipe.number(after: "wrote ", within: Self.patience),
                "the program did not write its output")
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()
            #expect(try agent.next() == .macExited(id: 1, exit: .signal(.hup)))
            let line = try await events.first { $0.contains(": mac: sh uid 1000 pid ") }
            #expect(line.hasSuffix(", signal HUP\n"), "\(line)")
            withExtendedLifetime(streams) {}
        }

        /// Stops a host while `program` runs, and lets go of it, as a machine's stop does. The
        /// stream ends once the host is gone.
        private static func stopAHost(
            whileRunning program: LastingProgram, log: DaemonLog,
            logWindow: LogWindow = LogWindow()
        ) async throws -> AsyncStream<Void> {
            let agent = FakeAgent()
            let enabled = Switch()
            let (released, continuation) = AsyncStream.makeStream(of: Void.self)
            enabled.released = continuation
            let host = host(agent, enabled: enabled, log: log, logWindow: logWindow)
            await host.start()
            try agent.send(.macStart(start(program.arguments)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return released
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            await host.stop()
            withExtendedLifetime(streams) {}
            return released
        }

        /// A machine's stop ends its programs and lets go of the host at once. Each program's
        /// line still reaches the log, once the program has ended; then the host is gone.
        @Test func logsAProgramThatEndsAfterItsMachineStopped() async throws {
            let events = StopEvents()
            let program = LastingProgram()
            defer { program.end() }
            let released = try await Self.stopAHost(whileRunning: program, log: events.log)
            let line = try await events.first { $0.contains(": mac: sleep uid 1000 pid ") }
            #expect(line.hasSuffix(", signal HUP\n"), "\(line)")
            for await _ in released {}
        }

        /// A program counts toward the limit, and keeps its machine running, until it has been
        /// reaped, after its exit has been reported: here a child that ignores the SIGHUP which
        /// follows the exit.
        @Test func countsAProgramUntilItIsReaped() async throws {
            let agent = FakeAgent()
            let activity = MachineActivity()
            let host = Self.host(agent, endGrace: .seconds(3600), activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let child = LastingProgram()
            defer { child.end() }
            let script =
                "trap '' HUP; " + child.arguments.joined(separator: " ")
                + " < /dev/null > /dev/null 2>&1 &"
            try agent.send(.macStart(Self.start(["/bin/sh", "-c", script])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            #expect(await host.programCount == 1)
            child.end()
            for await isBusy in activity.changes where !isBusy { break }
            #expect(await host.programCount == 0)
            withExtendedLifetime(streams) {}
        }

        /// Asks for further programs, numbered from `first`, until one is accepted: the daemon
        /// learns a moment later that a place is free again. Each try gets its own answer.
        static func waitForAPlace(_ agent: FakeAgent, from first: UInt32) async throws {
            for id in first...1_000 {
                try agent.send(.macStart(start(["/usr/bin/true"], id: id)))
                let answer = try agent.next()
                if case .macAccepted(id, _) = answer { return }
                try #require(
                    answer == .macRefused(id: id, refusal: .tooManyPrograms, reason: nil))
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("the place was not free again")
        }

        /// A program whose streams have all ended before it is reaped, here because of a child
        /// that ignores the SIGHUP, leaves its place free.
        @Test func freesThePlaceOfAProgramWhoseStreamsEndedFirst() async throws {
            let agent = FakeAgent()
            var limits = InteropPolicy.Limits()
            limits.maximumRunning = 1
            let host = Self.host(agent, endGrace: .seconds(3600), limits: limits)
            await host.start()
            defer { Task { await host.stop() } }
            let child = LastingProgram()
            defer { child.end() }
            let script =
                "trap '' HUP; " + child.arguments.joined(separator: " ")
                + " < /dev/null > /dev/null 2>&1 &"
            try agent.send(.macStart(Self.start(["/bin/sh", "-c", script])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            for stream in try agent.dial(nonces) {
                #expect(try Self.drain(stream).isEmpty)
                // The daemon closes the connection as the relay ends.
                var byte: UInt8 = 0
                #expect(read(stream.rawValue, &byte, 1) == 0)
            }
            #expect(try agent.next() == .macStarted(id: 1))
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            child.end()
            try await Self.waitForAPlace(agent, from: 2)
        }

        /// A program that has ended keeps its place among those that may run while the guest holds
        /// one of its streams open, because the relay keeps a thread, descriptors, and in terminal
        /// mode one of the Mac's terminals. It no longer keeps its machine running.
        @Test(arguments: [false, true])
        func countsAnEndedProgramUntilItsStreamsHaveEnded(isInATerminal: Bool) async throws {
            let agent = FakeAgent()
            let activity = MachineActivity()
            var limits = InteropPolicy.Limits()
            limits.maximumRunning = 1
            let host = Self.host(agent, limits: limits, activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let program = ["/usr/bin/true"]
            try agent.send(
                .macStart(isInATerminal ? Self.inATerminal(program) : Self.start(program)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            var streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            // Of the input, the output, and the error output, the last stays open.
            if !isInATerminal { _ = try Self.drain(streams[1]) }
            for await isBusy in activity.changes where !isBusy { break }

            try agent.send(.macStart(Self.start(program, id: 2)))
            #expect(
                try agent.next() == .macRefused(id: 2, refusal: .tooManyPrograms, reason: nil))
            #expect(!activity.isBusy)
            streams = []
            try await Self.waitForAPlace(agent, from: 3)
        }

        /// A client in Linux that has gone reads no stream any more, so that an ended program keeps
        /// no place, here one whose descendant, in a process group of its own, holds the output.
        @Test func countsNoStreamWhoseClientHasGone() async throws {
            let agent = FakeAgent()
            var limits = InteropPolicy.Limits()
            limits.maximumRunning = 1
            let host = Self.host(agent, limits: limits)
            await host.start()
            defer { Task { await host.stop() } }
            let descendant = LastingProgram()
            defer { descendant.end() }
            let start = Self.start(
                ["/bin/sh", "-c", "set -m; \"$0\" \"$@\" &"] + descendant.arguments)
            try agent.send(.macStart(start))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            var streams = try agent.dial(nonces)
            // A client has nothing to send on an output's connection, and ends it at once.
            for output in streams[1...] { try writeAll(FramedStream.endFrame, to: output.rawValue) }
            #expect(try agent.next() == .macStarted(id: 1))
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            streams = []
            try await Self.waitForAPlace(agent, from: 2)
        }

        /// Asks for a program, dials its streams, and waits until it has started.
        static func begin(_ start: MacStart, on agent: FakeAgent) throws -> [OwnedDescriptor] {
            try agent.send(.macStart(start))
            guard case .macAccepted(start.id, let nonces) = try agent.next() else {
                throw TestFailure("expected macAccepted")
            }
            let streams = try agent.dial(nonces)
            try #require(try agent.next() == .macStarted(id: start.id))
            return streams
        }

        /// What a descendant with a process group of its own does after its program has ended.
        enum Descendant: CaseIterable { case holdsTheOutput, writes, holdsATerminalProgramsErrors }

        /// The daemon ends a program's streams once it has reaped it, so that `mac` ends with it,
        /// although a descendant in a process group of its own still holds a pipe. It closes the
        /// pipe as well: a descendant that goes on writing ends by SIGPIPE.
        @Test(arguments: Descendant.allCases)
        func endsTheStreamsOfAProgramWhoseDescendantLivesOn(_ kind: Descendant) async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let lasting = LastingProgram()
            defer { lasting.end() }
            // `set -m` gives the background job a process group of its own.
            var start = Self.start(
                ["/bin/sh", "-c", "set -m; \"$0\" \"$@\" &"] + lasting.arguments)
            switch kind {
            case .holdsTheOutput: break
            case .writes:
                start.arguments[2] = "set -m; while echo $1; do :; done &"
            case .holdsATerminalProgramsErrors:
                start.arguments[2] = "set -m; \"$0\" \"$@\" < /dev/null > /dev/null &"
                start.terminal = MacTerminal(
                    rows: 24, columns: 80, type: "xterm", standardError: false)
            }
            // 0 while the descendant runs, 1 once it does not; nil says neither.
            let pgrep = { @Sendable in
                Self.run("/usr/bin/pgrep", ["-f", "\(lasting.arguments[1])$"])
            }
            let streams = try Self.begin(start, on: agent)
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            #expect(pgrep() == 0)
            for output in streams[(kind == .holdsATerminalProgramsErrors ? 0 : 1)...] {
                _ = try Self.drain(output)
            }
            if kind == .writes {
                try await eventually("the writing descendant ends") { pgrep() == 1 }
            } else {
                #expect(pgrep() == 0)
            }
        }

        /// What still waits in the pipe when the program is reaped, because the client has not
        /// read yet, arrives in full before the stream's end.
        @Test func deliversTheOutputThatWaitsInThePipeAfterTheReap() async throws {
            let agent = FakeAgent()
            let activity = MachineActivity()
            let host = Self.host(agent, activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let pipe = try ProgramPipe()
            let streams = try Self.begin(
                Self.start(Self.fillingItsOutput(pipe, then: "exit 0")), on: agent)
            let written = try #require(pipe.number(after: "wrote ", within: Self.patience))
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            for await isBusy in activity.changes where !isBusy { break }
            #expect(try Self.drain(streams[1]) == Self.numberedLines(written))
        }

        /// What a child in the program's own process group writes at the SIGHUP that follows the
        /// program's exit arrives before the stream's end, however long it takes: the child writes
        /// again only once the test has read its first word and answered. `wait` lets the child
        /// act on the signal at once, whenever it comes.
        @Test func deliversWhatAChildWritesAtTheHangUp() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent, endGrace: .seconds(3600))
            await host.start()
            defer { Task { await host.stop() } }
            let child = LastingProgram()
            defer { child.end() }
            let script =
                "exec 3<&0; (trap 'echo one; read word <&3; echo $word; exit' HUP; echo ready; "
                + child.arguments.joined(separator: " ") + " & wait) & read line"
            let streams = try Self.begin(Self.start(["/bin/sh", "-c", script]), on: agent)
            func say(_ line: String, after output: String) throws {
                let read = try Self.readOutput(streams[1]) { $0 == Array("\(output)\n".utf8) }
                try #require(!read.ended)
                try writeAll(
                    Frame(type: .streamData, payload: Array("\(line)\n".utf8)).encoded,
                    to: streams[0].rawValue)
            }
            try say("go", after: "ready")
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            try say("two", after: "one")
            #expect(try Self.drain(streams[1]) == Array("two\n".utf8))
        }

        /// Another agent may use a number again once its program is forgotten. That program's
        /// output, which the agent reads only then, must not count for the second one, whose exit
        /// waits for its own output, here to the end of the grace.
        @Test func countsNoOutputOfAnEarlierProgramWithTheSameNumber() async throws {
            let agent = FakeAgent()
            let activity = MachineActivity()
            let grace = Duration.seconds(1)
            let host = Self.host(agent, outputGrace: grace, activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            // Each leaves output that waits for its reader, as in the test before.
            func start(_ script: String) throws -> (streams: [OwnedDescriptor], written: Int) {
                let pipe = try ProgramPipe()
                let streams = try Self.begin(
                    Self.start(Self.fillingItsOutput(pipe, then: script)), on: agent)
                return (
                    streams, try #require(pipe.number(after: "wrote ", within: Self.patience))
                )
            }
            let (first, written) = try start("exit 3")
            #expect(try agent.next() == .macExited(id: 1, exit: .code(3)))
            for await isBusy in activity.changes where !isBusy { break }
            let second = try start("exec " + program.arguments.joined(separator: " ")).streams
            // Its input, its output, and its error output.
            try #require(first.count == 3 && second.count == 3)
            #expect(
                try Self.readOutput(first[1]) { _ in false }.bytes == Self.numberedLines(written))
            let ended = ContinuousClock.now
            program.end()
            guard case .macExited(1, .signal) = try agent.next() else {
                Issue.record("expected the second program's exit")
                return
            }
            #expect(ContinuousClock.now - ended >= grace)
            withExtendedLifetime(second) {}
        }

        /// The lines of programs that end after their machine's stop count toward the log's
        /// limit, and the count of those held back is logged when the window ends, long after
        /// the stop let go of the host. A window without room holds back every line.
        @Test func countsTheLinesHeldBackAfterTheMachinesStop() async throws {
            let events = StopEvents()
            let program = LastingProgram()
            defer { program.end() }
            let released = try await Self.stopAHost(
                whileRunning: program, log: events.log,
                logWindow: LogWindow(limit: 0, interval: .seconds(1)))
            let line = try await events.first { $0.contains("were not logged") }
            #expect(
                line.hasSuffix("Test: 1 more lines about Mac programs were not logged\n"),
                "\(line)")
            for await _ in released {}
        }

        /// The line about a program that did not end names it as the line for a program's end does:
        /// by the last component of its path, with control and format characters replaced. The
        /// guest gives the name, or a path from which the daemon makes the full Mac path.
        @Test(arguments: [false, true])
        func namesAProgramThatDidNotEndWithoutItsPath(isShared: Bool) async throws {
            let home = FileManager.default.temporaryDirectory
                .appending(path: "maw-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            let name = "tool\u{1B}[2J\u{07}\n\u{202E}"
            let path = home.path(percentEncoded: false) + name
            try FileManager.default.createSymbolicLink(
                atPath: path, withDestinationPath: "/bin/sh")

            let agent = FakeAgent()
            let enabled = Switch()
            let events = StopEvents()
            let host = Self.host(
                agent, enabled: enabled,
                share: MacShareScope(home: home.path(percentEncoded: false)), log: events.log)
            await host.start()
            defer { Task { await host.stop() } }
            let program = try EndingWithOutputUnread()
            var start = program.start
            start.program = isShared ? .shared("/mnt/mac/" + name) : .named(path)
            try agent.send(.macStart(start))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try program.run(through: streams[0])
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()

            let line = try await events.first { $0.contains("did not end; ") }
            #expect(
                line.hasSuffix(
                    " mawd: Test: tool?[2J??? did not end; resetting its terminal\n"))
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            withExtendedLifetime(streams) {}
        }

        /// The line about a program that did not end counts toward the limit of the lines about
        /// Mac programs. Two programs give two such lines and two about their ends: a window of
        /// one line lets the first through, and the host's stop reports the other three.
        @Test func countsAProgramThatDidNotEndTowardTheLimitOfTheLog() async throws {
            let agent = FakeAgent()
            let enabled = Switch()
            let events = StopEvents()
            let host = Self.host(
                agent, enabled: enabled, log: events.log,
                logWindow: LogWindow(limit: 1, interval: .seconds(3600)))
            await host.start()
            defer { Task { await host.stop() } }
            var streams: [OwnedDescriptor] = []
            for id in UInt32(1)...2 {
                let program = try EndingWithOutputUnread()
                var start = program.start
                start.id = id
                try agent.send(.macStart(start))
                guard case .macAccepted(id, let nonces) = try agent.next() else {
                    Issue.record("expected macAccepted")
                    return
                }
                let stream = try #require(try agent.dial(nonces).first)
                streams.append(stream)
                #expect(try agent.next() == .macStarted(id: id))
                try program.run(through: stream)
            }
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()
            for _ in streams {
                guard case .macExited(_, exit: .code(0)) = try agent.next() else {
                    Issue.record("expected macExited")
                    return
                }
            }
            await host.stop()
            #expect(
                events.all.map { $0.components(separatedBy: " mawd: ").last } == [
                    "Test: interop was switched off; ending its Mac programs\n",
                    "Test: sh did not end; resetting its terminal\n",
                    "Test: 3 more lines about Mac programs were not logged\n",
                ], "\(events.all)")
            withExtendedLifetime(streams) {}
        }

        /// The connection to the guest is reset while a program in a terminal waits for input:
        /// the terminal hangs up, the program reads its end, and what it writes then keeps no
        /// exit waiting. Before, its read waited for input that could no longer come.
        @Test func hangsUpATerminalWhoseConnectionIsResetWhileItRuns() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let script = "echo ready; read line; echo after the reset; exit 3"
            try agent.send(.macStart(Self.inATerminal(["/bin/sh", "-c", script])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            let ready = try Self.readOutput(streams[0]) {
                String(decoding: $0, as: UTF8.self).contains("ready")
            }
            try #require(!ready.ended, "the stream ended before the program was ready")
            let reset = ContinuousClock.now
            streams[0].close()
            #expect(try agent.next() == .macExited(id: 1, exit: .code(3)))
            let elapsed = ContinuousClock.now - reset
            #expect(elapsed < .seconds(5), "macExited \(elapsed) after the reset")
        }

        /// The guest process ends while a program in a terminal that ignores SIGHUP writes on:
        /// the terminal hangs up, and after SIGKILL the monitor's exit does not wait for output.
        @Test func endsAProgramThatIgnoresHangUpAndWritesOn() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let script = "trap '' HUP; echo ready; while :; do echo more; done"
            try agent.send(.macStart(Self.inATerminal(["/bin/sh", "-c", script])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            let ready = try Self.readOutput(streams[0]) {
                String(decoding: $0, as: UTF8.self).contains("ready")
            }
            try #require(!ready.ended, "the stream ended before the program was ready")
            try agent.send(.macEnd(id: 1))
            // The daemon reports the exit once the monitor has exited.
            let exited = try? agent.next(within: .seconds(5))
            #expect(
                exited == .macExited(id: 1, exit: .signal(.kill)),
                "the program had not ended after 5 s")
            withExtendedLifetime(streams) {}
        }

        /// The terminal hangs up while a job of the program holds its foreground in a group of
        /// its own: the daemon's end still signals that group, as before the hang-up. Both
        /// ignore SIGHUP, so that the shell does not pass it on, and only SIGKILL ends them.
        @Test func signalsTheForegroundGroupAfterAHangUp() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            let pipe = try ProgramPipe()
            let job =
                "echo ready; cat >/dev/null; exec 3>\"$1\"; echo pid $$ >&3; echo hung up >&3; exec "
                + program.arguments.joined(separator: " ")
            let script = "trap '' HUP; set -m; /bin/sh -c '\(job)' job \"$0\"; :"
            try agent.send(.macStart(Self.inATerminal(["/bin/sh", "-c", script, pipe.path])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            let ready = try Self.readOutput(streams[0]) {
                String(decoding: $0, as: UTF8.self).contains("ready")
            }
            try #require(!ready.ended, "the stream ended before the job was ready")
            // The reset hangs the terminal up: the job reads the end, and goes on as the program.
            streams[0].close()
            try #require(
                pipe.wait(for: "hung up", within: Self.patience),
                "the job did not go on after the hang-up")
            let exit = try #require(pipe.watchProcess(within: Self.patience))
            try agent.send(.macEnd(id: 1))
            #expect(exit.wait(within: .seconds(5)), "the foreground job was not ended")
        }

        /// A shell in a terminal whose job, `/bin/sh` with a script, holds the foreground in a
        /// process group of its own, as at an interactive shell's prompt. The shell ends at SIGHUP.
        final class ShellWithAJob {
            /// The job's descriptor 3, where the script first says `pid $$`.
            let pipe: ProgramPipe
            /// The process of the job that wrote that line: its group's leader or another member.
            let job: ProcessExit

            /// Returns once the job runs. `script` gets the pipe's path as `$1`, then `arguments`.
            init(_ script: String, _ arguments: [String] = [], on agent: FakeAgent) throws {
                pipe = try ProgramPipe()
                let shell = ["/bin/sh", "-c", "set -m; /bin/sh -c \"$@\"; :", "shell"]
                let start = MacProgramHostTests.Load.inATerminal(
                    shell + ["exec 3>\"$1\"; \(script)", "job", pipe.path] + arguments)
                streams = try MacProgramHostTests.Load.begin(start, on: agent)
                job = try #require(pipe.watchProcess(within: MacProgramHostTests.Load.patience))
            }
            private let streams: [OwnedDescriptor]

            /// The guest process ends, as when a tab is closed, and the shell ends at the SIGHUP.
            func end(on agent: FakeAgent) throws {
                try agent.send(.macEnd(id: 1))
                #expect(try agent.next() == .macExited(id: 1, exit: .signal(.hup)))
            }

            /// Nothing that a test started outlives it, also when it fails.
            deinit {
                let group = getpgid(job.pid)
                if !job.wait(within: .milliseconds(1)), group > 1 { killpg(group, SIGKILL) }
            }
        }

        /// A shell ends at SIGHUP at once, but its job may need longer to save its work: it has
        /// the whole grace. The job answers the signal, waits until the shell has gone and the
        /// test has said so, and then writes a file that takes it longer than the daemon's next
        /// look. It ignores a second SIGHUP, which macOS sends when the monitor ends. `wait` lets
        /// the shell act on the signal at once, whenever it comes. The guard knows the job for as
        /// long as the daemon waits for it, and not longer.
        @Test func letsAShellsJobSaveItsWorkAfterTheShellHasGone() async throws {
            var ends: [Int32] = [-1, -1]
            try #require(maw_pipe(&ends) == 0)
            _ = maw_suppress_sigpipe(ends[1])
            let writer = ends[1]
            let agent = FakeAgent()
            let activity = MachineActivity()
            let host = Self.host(
                agent, programGuard: MacProgramGuardLink(launch: { OwnedDescriptor(writer) }),
                endGrace: .seconds(3600), activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let answers = try ProgramPipe()
            let file = FileManager.default.temporaryDirectory
                .appending(path: "maw-saved-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: file) }
            let program = LastingProgram()
            defer { program.end() }
            let shell = try ShellWithAJob(
                "exec 4<\"$2\"; trap 'trap \"\" HUP; echo hung up >&3; read word <&4; "
                    + "seq 1 999999 > \"$3\"; echo saved >&3; exit' HUP; echo pid $$ >&3; "
                    + program.arguments.joined(separator: " ") + " & wait",
                [answers.path, file.path(percentEncoded: false)], on: agent)
            try shell.end(on: agent)
            try #require(shell.pipe.wait(for: "hung up", within: Self.patience))
            try answers.write("go on")
            #expect(
                shell.pipe.wait(for: "saved", within: Self.patience),
                "the job was ended while it saved its work")
            let saved = try String(contentsOf: file, encoding: .utf8)
            #expect(saved.utf8.count == 6_888_888 && saved.hasSuffix("\n999999\n"))
            for await isBusy in activity.changes where !isBusy { break }
            let lines = MacProgramGuardTests().drain(ends[0]).split(separator: "\n")
                .map { $0.split(separator: " ") }
            let added = lines.filter { $0[0] == "add" }.map { $0[1] }
            #expect(added.contains("\(shell.job.pid)"))
            #expect(Set(added) == Set(lines.filter { $0[0] == "remove" }.map { $0[1] }))
        }

        /// A shell's job that ignores SIGHUP gets SIGKILL, but only after the grace, although the
        /// shell has gone at once.
        @Test func endsAShellsJobThatIgnoresTheHangUpAfterTheGrace() async throws {
            let agent = FakeAgent()
            let grace = Duration.seconds(1)
            let host = Self.host(agent, endGrace: grace)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            let shell = try ShellWithAJob(
                "trap '' HUP; echo pid $$ >&3; exec " + program.arguments.joined(separator: " "),
                on: agent)
            let ended = ContinuousClock.now
            try shell.end(on: agent)
            #expect(shell.job.wait(within: Self.patience), "the job was not ended")
            let elapsed = ContinuousClock.now - ended
            #expect(elapsed >= grace, "the job was ended after \(elapsed)")
        }

        /// A closed tab: `mac` passes the SIGHUP on, and the shell ends at it by itself. The daemon
        /// then has nothing left to end, and a job that ignores the signal goes on, as in Linux.
        @Test func leavesAShellsJobAloneWhenTheShellEndsByItself() async throws {
            let agent = FakeAgent()
            let activity = MachineActivity()
            let host = Self.host(agent, endGrace: .zero, activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            let shell = try ShellWithAJob(
                "trap '' HUP; echo pid $$ >&3; exec " + program.arguments.joined(separator: " "),
                on: agent)
            try agent.send(.macSignal(id: 1, signal: .hup))
            #expect(try agent.next() == .macExited(id: 1, exit: .signal(.hup)))
            for await isBusy in activity.changes where !isBusy { break }
            #expect(!shell.job.wait(within: .milliseconds(1)), "the job was ended")
        }

        /// The daemon exits while it still waits for a shell's job that ignores SIGHUP, as at a
        /// clean stop, whose machines often stop within the grace. The guard then ends the job,
        /// also when the job's leader has ended at the SIGHUP and only another process of the job
        /// ignores it, as with a script that runs a server.
        @Test(arguments: ["the leader", "another member"])
        func endsAShellsJobWhenTheDaemonExitsDuringTheGrace(_ ignoring: String) async throws {
            let lines = try ProgramPipe()
            let link = lines.guardLink
            let agent = FakeAgent()
            let host = Self.host(agent, programGuard: link, endGrace: .seconds(3600))
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            let ignores =
                "trap '' HUP; echo pid $$ >&3; exec " + program.arguments.joined(separator: " ")
            let shell = try ShellWithAJob(
                ignoring == "the leader"
                    ? ignores
                    : "/bin/sh -c \"\(ignores.replacingOccurrences(of: "$", with: "\\$"))\" & wait",
                on: agent)
            try shell.end(on: agent)
            #expect(
                lines.wait(for: "add \(shell.job.pid) ", within: Self.patience),
                "the guard did not hear of the process")
            link.close()
            var ends: [Int32] = [-1, -1]
            try #require(maw_pipe(&ends) == 0)
            try writeAll(Array(lines.text.utf8), to: ends[1])
            close(ends[1])
            MacProgramGuard.run(input: ends[0], grace: .milliseconds(200))
            close(ends[0])
            #expect(shell.job.wait(within: Self.patience), "the job outlived the daemon")
        }

        /// A guard that does not read, as one that another process has stopped, holds back neither
        /// the SIGHUP nor the SIGKILL of a shell and its job.
        @Test func endsAShellsJobAlthoughTheGuardDoesNotRead() async throws {
            let lines = try ProgramPipe()
            let link = lines.guardLink
            let agent = FakeAgent()
            let activity = MachineActivity()
            let host = Self.host(agent, programGuard: link, activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            let shell = try ShellWithAJob(
                "trap '' HUP; echo pid $$ >&3; exec " + program.arguments.joined(separator: " "),
                on: agent)
            lines.fill()
            try shell.end(on: agent)
            #expect(shell.job.wait(within: Self.patience), "the job was not ended")
            // Once the guard reads again, the program is reaped.
            #expect(lines.wait(for: "remove ", within: Self.patience))
            for await isBusy in activity.changes where !isBusy { break }
            link.close()
        }

        /// A program that closes its terminal and goes on running: the terminal still echoes a
        /// key, and its output ends at the program's exit. The session's reference keeps the
        /// terminal open, without the daemon's copy too.
        @Test func endsTheTerminalsOutputOnlyAtTheProgramsExit() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            let pipe = try ProgramPipe()
            let script =
                "exec </dev/null >/dev/null 2>&1 3>\"$0\"; echo closed >&3; exec "
                + program.arguments.joined(separator: " ")
            try agent.send(.macStart(Self.inATerminal(["/bin/sh", "-c", script, pipe.path])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try #require(
                pipe.wait(for: "closed", within: Self.patience),
                "the program did not close its terminal")
            try writeAll(Frame(type: .streamData, payload: [0x78]).encoded, to: streams[0].rawValue)
            let echo = try Self.readOutput(streams[0], until: { $0.contains(0x78) })
            #expect(!echo.ended && echo.bytes.contains(0x78), "\(echo)")
            try agent.send(.macSignal(id: 1, signal: .term))
            #expect(try agent.next() == .macExited(id: 1, exit: .signal(.term)))
            _ = try Self.drain(streams[0])
        }

        /// Ctrl-Z in pipe mode: the program stops, the agent hears `macStopped`, and the
        /// program goes on once continued. The stop was reported as the program's end, with
        /// "signal TSTP", and the program was then ended.
        @Test func reportsAStopAndGoesOnAfterIt() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            try agent.send(.macStart(Self.start(program.arguments)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try agent.send(.macSignal(id: 1, signal: .tstp))
            #expect(try agent.next() == .macStopped(id: 1))
            try agent.send(.macSignal(id: 1, signal: .cont))
            try await Task.sleep(for: .milliseconds(300))
            try agent.send(.macSignal(id: 1, signal: .term))
            #expect(try agent.next() == .macExited(id: 1, exit: .signal(.term)))
            for stream in streams { stream.close() }
        }

        /// macOS reports a stop that comes during `exec` twice, and a client that heard of both
        /// stopped once more right after `fg`. Here another process on the Mac continues the
        /// program and stops it again: the client, which has not continued it, hears of nothing.
        @Test func tellsAStopOnceUntilTheClientContinuesTheProgram() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let pipe = try ProgramPipe()
            let script = "echo pid $$ > \"$0\"; read line"
            try agent.send(.macStart(Self.start(["/bin/sh", "-c", script, pipe.path])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            let program = try #require(
                pipe.watchProcess(within: Self.patience), "the program did not name itself")
            try agent.send(.macSignal(id: 1, signal: .stop))
            #expect(try agent.next() == .macStopped(id: 1))
            // Several times, since the daemon can miss a stop that is over so soon.
            for _ in 1...100 {
                kill(program.pid, SIGCONT)
                kill(program.pid, SIGSTOP)
            }
            // However late the daemon sees these, the client hears of one more stop, not of two.
            try agent.send(.macSignal(id: 1, signal: .cont))
            try agent.send(.macSignal(id: 1, signal: .stop))
            #expect(try agent.next() == .macStopped(id: 1))
            try agent.send(.macSignal(id: 1, signal: .kill))
            #expect(try agent.next() == .macExited(id: 1, exit: .signal(.kill)))
            withExtendedLifetime(streams) {}
        }

        /// What ends a program from outside.
        enum End: CaseIterable { case switchedOff, clientEnded, machineStopped }

        /// A program in a terminal is stopped, as by Ctrl-Z, when it is ended from outside: its
        /// exit is reported, and it leaves the list. Its monitor stayed stopped, so the daemon
        /// counted the program, and kept its machine running, for ever.
        @Test(arguments: End.allCases)
        func endsAStoppedProgramInATerminal(_ end: End) async throws {
            let agent = FakeAgent()
            let enabled = Switch()
            let events = StopEvents()
            let activity = MachineActivity()
            let host = Self.host(agent, enabled: enabled, log: events.log, activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let pipe = try ProgramPipe()
            // The program's parent is its monitor. The program runs no other: macOS can lose a
            // stop that comes during `exec`.
            let script = "echo pid $PPID > \"$0\"; read line"
            try agent.send(.macStart(Self.inATerminal(["/bin/sh", "-c", script, pipe.path])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            let monitor = try #require(
                pipe.watchProcess(within: Self.patience), "the program did not name its parent")
            try agent.send(.macSignal(id: 1, signal: .stop))
            #expect(try agent.next() == .macStopped(id: 1))

            switch end {
            case .switchedOff:
                enabled.lock.withLock { enabled.on = false }
                await host.switchedOff()
            case .clientEnded: try agent.send(.macEnd(id: 1))
            case .machineStopped: await host.stop()
            }
            let ended = monitor.wait(within: .seconds(5))
            // Ended by the test, so that the monitor does not outlive it.
            if !ended { kill(monitor.pid, SIGKILL) }
            #expect(ended, "the monitor had not ended after five seconds")
            _ = try await events.first { $0.contains(": mac: sh uid 1000 pid ") }
            if end != .machineStopped {
                #expect(try agent.next() == .macExited(id: 1, exit: .signal(.hup)))
            }
            for await isBusy in activity.changes where !isBusy { break }
            #expect(await host.programCount == 0)
            withExtendedLifetime(streams) {}
        }

        /// Another process on the Mac ends a program that is stopped in a terminal, and nobody
        /// continues it: the daemon reports that end, and the program no longer keeps its machine
        /// running. The monitor had stopped with its program, so the daemon saw nothing of it.
        @Test func reportsHowAnotherProcessEndedAProgramThatStaysStopped() async throws {
            let agent = FakeAgent()
            let activity = MachineActivity()
            let host = Self.host(agent, activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            let pipe = try ProgramPipe()
            let script = "echo pid $$ > \"$0\"; read line"
            try agent.send(.macStart(Self.inATerminal(["/bin/sh", "-c", script, pipe.path])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            let program = try #require(
                pipe.watchProcess(within: Self.patience), "the program did not name itself")
            try agent.send(.macSignal(id: 1, signal: .stop))
            #expect(try agent.next() == .macStopped(id: 1))
            kill(program.pid, SIGTERM)
            #expect(try agent.next() == .macExited(id: 1, exit: .signal(.term)))
            for await isBusy in activity.changes where !isBusy { break }
            #expect(await host.programCount == 0)
            withExtendedLifetime(streams) {}
        }

        /// The guard hears of a program in a terminal and of its monitor, which it ends as well,
        /// and forgets both once they have been reaped.
        @Test func recordsAProgramInATerminalAndItsMonitorWithTheGuard() async throws {
            var ends: [Int32] = [-1, -1]
            try #require(maw_pipe(&ends) == 0)
            _ = maw_suppress_sigpipe(ends[1])
            let writer = ends[1]
            let agent = FakeAgent()
            let activity = MachineActivity()
            let host = Self.host(
                agent, programGuard: MacProgramGuardLink(launch: { OwnedDescriptor(writer) }),
                activity: activity)
            await host.start()
            defer { Task { await host.stop() } }
            try agent.send(.macStart(Self.inATerminal(["/usr/bin/true"])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            #expect(try agent.next() == .macExited(id: 1, exit: .code(0)))
            for await isBusy in activity.changes where !isBusy { break }
            let lines = MacProgramGuardTests().drain(ends[0]).split(separator: "\n")
            let added = lines.filter { $0.hasPrefix("add ") }.map { $0.split(separator: " ")[1] }
            let removed = lines.filter { $0.hasPrefix("remove ") }.map { $0.dropFirst(7) }
            #expect(added.count == 2)
            #expect(Set(added) == Set(removed))
            withExtendedLifetime(streams) {}
        }

        @Test func reportsAProgramThatDoesNotExist() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            try agent.send(.macStart(Self.start(["maw-no-such-program"])))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            _ = try agent.dial(nonces)
            guard case .macRefused(1, .notFound, _) = try agent.next() else {
                Issue.record("expected notFound")
                return
            }
        }

        @Test func refusesWhileSwitchedOffAndEndsWhatRuns() async throws {
            let agent = FakeAgent()
            let enabled = Switch()
            let host = Self.host(agent, enabled: enabled)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            try agent.send(.macStart(Self.start(program.arguments)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()
            try writeAll(FramedStream.endFrame, to: streams[0].rawValue)
            _ = try Self.drain(streams[1])
            _ = try Self.drain(streams[2])
            #expect(try agent.next() == .macExited(id: 1, exit: .signal(.hup)))
            try agent.send(.macStart(Self.start(["/usr/bin/true"], id: 2)))
            #expect(try agent.next() == .macRefused(id: 2, refusal: .switchedOff, reason: nil))
        }

        /// The switch is turned off while a request reads it, before the request is among the
        /// programs: the request is refused, though its read came first.
        @Test func refusesARequestThatReadTheSwitchJustBeforeItWasTurnedOff() async throws {
            let agent = FakeAgent()
            let enabled = Switch()
            let host = Self.host(agent, enabled: enabled)
            await host.start()
            defer { Task { await host.stop() } }
            enabled.lock.withLock { enabled.holdsReads = true }
            try agent.send(.macStart(Self.start(["/usr/bin/true"])))
            let deadline = ContinuousClock.now + Self.patience
            while enabled.lock.withLock({ enabled.reads }) == 0, ContinuousClock.now < deadline {
                usleep(2_000)
            }
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()
            enabled.lock.withLock {
                enabled.holdsReads = false
                enabled.lock.broadcast()
            }
            #expect(try agent.next() == .macRefused(id: 1, refusal: .switchedOff, reason: nil))
        }

        /// The switch is turned off after a request was accepted and before the agent has
        /// dialed its streams: nothing has started, and the client in Linux still waits, so the
        /// request is refused. Nobody waits after the guest's end: such a request is forgotten.
        @Test func refusesAnAcceptedRequestWithoutStreamsWhenInteropIsSwitchedOff() async throws {
            let agent = FakeAgent()
            let enabled = Switch()
            let lines = LogLines()
            let host = Self.host(agent, enabled: enabled, log: lines.log)
            await host.start()
            defer { Task { await host.stop() } }
            for id in UInt32(1)...2 {
                try agent.send(.macStart(Self.start(["/usr/bin/true"], id: id)))
                guard case .macAccepted(id, _) = try agent.next() else {
                    Issue.record("expected macAccepted")
                    return
                }
            }
            try agent.send(.macEnd(id: 1))
            // The end has been handled once a later request is answered.
            var refused = Self.start(["/usr/bin/true"], id: 3)
            refused.caller = nil
            try agent.send(.macStart(refused))
            #expect(
                try agent.next() == .macRefused(id: 3, refusal: .userNotAllowed, reason: nil))
            #expect(await host.programCount == 1)
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()
            #expect(await host.programCount == 0)
            #expect(try agent.next() == .macRefused(id: 2, refusal: .switchedOff, reason: nil))
            #expect(lines.count(containing: "mac: refused a request of uid 1000: switchedOff") == 1)
            // No connection is waited for any more, for either.
            #expect(agent.gate.admit(sourcePort: 1) == .noPendingRequest)
        }

        /// The switch is turned off once every stream of a request has arrived, while the
        /// daemon starts its guard for the program: the program still starts, is ended at once,
        /// and its end is reported.
        @Test func endsAProgramWhoseStartIsUnderWayWhenInteropIsSwitchedOff() async throws {
            let start = HeldStep()
            defer { start.release() }
            let programGuard = MacProgramGuardLink(launch: {
                start.pass()
                return MacProgramGuardTests.inProcessGuard()
            })
            let agent = FakeAgent()
            let enabled = Switch()
            let host = Self.host(agent, enabled: enabled, programGuard: programGuard)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            try agent.send(.macStart(Self.start(program.arguments)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            await start.reached()
            enabled.lock.withLock { enabled.on = false }
            await host.switchedOff()
            start.release()
            #expect(try agent.next() == .macStarted(id: 1))
            #expect(try agent.next() == .macExited(id: 1, exit: .signal(.hup)))
            withExtendedLifetime(streams) {}
        }

        /// A guard that cannot record the program: the program is ended and refused, since it
        /// would otherwise outlive a crash of the daemon.
        @Test func refusesAndEndsAProgramThatTheGuardCannotRecord() async throws {
            final class Launches: @unchecked Sendable {
                let lock = ConditionLock()
                var count = 0
            }
            let launches = Launches()
            // The first guard ends at once, and none starts after it.
            let programGuard = MacProgramGuardLink(launch: {
                let first = launches.lock.withLock {
                    launches.count += 1
                    return launches.count == 1
                }
                guard first else { return nil }
                var ends: [Int32] = [-1, -1]
                guard maw_pipe(&ends) == 0 else { return nil }
                close(ends[0])
                _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)
                return OwnedDescriptor(ends[1])
            })
            let agent = FakeAgent()
            let host = Self.host(agent, programGuard: programGuard)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            try agent.send(.macStart(Self.start(program.arguments)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            _ = try agent.dial(nonces)
            guard case .macRefused(1, .notExecutable, let reason?) = try agent.next() else {
                Issue.record("expected macRefused")
                return
            }
            #expect(reason.contains("guard"))
            #expect(await host.programCount == 0)
            try await Task.sleep(for: .milliseconds(500))
            let running = program.isRunning()
            #expect(running != nil, "pgrep did not answer")
            #expect(running != true, "the program still runs")
        }

        /// A connection to a guard that takes only `count` lines, 0 or 1, of any length, and its
        /// other end. A full pipe would not do: macOS can enlarge it later.
        static func guardThatTakes(_ count: Int) throws -> (reader: OwnedDescriptor, writer: Int32)
        {
            var ends: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &ends) == 0)
            var size: Int32 = 64
            let length = socklen_t(MemoryLayout<Int32>.size)
            try #require(setsockopt(ends[1], SOL_SOCKET, SO_RCVBUF, &size, length) == 0)
            try #require(maw_set_nonblocking(ends[0]) == 0)
            if count == 0 { try writeAll([UInt8(ascii: "\n")], to: ends[0]) }
            return (OwnedDescriptor(ends[1]), ends[0])
        }

        /// A program that the guard could not record leaves the daemon's list once it has been
        /// reaped, and so does the monitor of one in a terminal, of which the first guard here
        /// takes the first record and not the second. A later guard is to end neither.
        @Test(arguments: [false, true])
        func forgetsAProgramThatTheGuardCouldNotRecord(isInATerminal: Bool) async throws {
            let first = try Self.guardThatTakes(isInATerminal ? 1 : 0)
            var later: [Int32] = [-1, -1]
            try #require(maw_pipe(&later) == 0)
            try #require(maw_set_nonblocking(later[0]) == 0)
            _ = maw_suppress_sigpipe(later[1])
            let (reader, writer) = (later[0], later[1])
            defer { close(reader) }
            let launches = OSAllocatedUnfairLock(initialState: 0)
            let programGuard = MacProgramGuardLink(launch: {
                switch launches.withLock({ count in
                    count += 1
                    return count
                }) {
                case 1: OwnedDescriptor(first.writer)
                case 2: nil
                default: OwnedDescriptor(writer)
                }
            })
            let agent = FakeAgent()
            let host = Self.host(agent, programGuard: programGuard)
            await host.start()
            defer { Task { await host.stop() } }
            func start(_ id: UInt32) throws -> [OwnedDescriptor] {
                var start = Self.start(["/usr/bin/true"], id: id)
                if isInATerminal { start = Self.inATerminal(["/usr/bin/true"]) }
                start.id = id
                try agent.send(.macStart(start))
                guard case .macAccepted(id, let nonces) = try agent.next() else {
                    throw TestFailure("expected macAccepted")
                }
                return try agent.dial(nonces)
            }
            let refused = try start(1)
            let answer = try agent.next()
            guard case .macRefused(1, .notExecutable, _) = answer else {
                Issue.record("expected macRefused, got \(answer)")
                return
            }
            let streams = try start(2)
            #expect(try agent.next() == .macStarted(id: 2))
            #expect(try agent.next() == .macExited(id: 2, exit: .code(0)))
            let text = OSAllocatedUnfairLock(initialState: "")
            let pids: @Sendable (String) -> [Substring] = { verb in
                text.withLock { $0 }.split(separator: "\n").map { $0.split(separator: " ") }
                    .filter { $0[0] == verb }.map { $0[1] }
            }
            try await eventually("the later guard has forgotten every program") {
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = read(reader, &bytes, bytes.count)
                if count > 0 {
                    let more = String(decoding: bytes[..<count], as: UTF8.self)
                    text.withLock { $0 += more }
                }
                return pids("add").count >= (isInATerminal ? 2 : 1)
                    && Set(pids("add")).isSubset(of: pids("remove"))
            }
            withExtendedLifetime((refused, streams, first.reader)) {}
        }

        /// A channel that the agent refuses at once is reopened ever more slowly, not every
        /// `reopenDelay` for the machine's life.
        @Test func reopensARefusedChannelEverMoreSlowly() async throws {
            final class Attempts: @unchecked Sendable {
                let lock = ConditionLock()
                var count = 0
            }
            let attempts = Attempts()
            let host = MacProgramHost(
                machine: .distribution(try! DistroName("Test")),
                environment: MacProgramHost.Environment(
                    openChannel: { () throws(MawError) -> OwnedDescriptor in
                        attempts.lock.withLock { attempts.count += 1 }
                        throw .guestAgentUnavailable(reason: "refused")
                    }, gate: DialBackGate { _ in }, home: NSHomeDirectory(),
                    daemonEnvironment: [:], isEnabled: { true },
                    programGuard: MacProgramGuardLink(launch: { nil }),
                    reopenDelay: .milliseconds(20)),
                log: DaemonLog())
            await host.start()
            try await Task.sleep(for: .milliseconds(700))
            await host.stop()
            // Every 20 ms would be about 35 attempts; doubling from 20 ms, about 6.
            let count = attempts.lock.withLock { attempts.count }
            #expect(count >= 2 && count <= 9, "\(count) attempts in 700 ms")
        }

        /// The interop channel ends, as when the agent restarts: every program of the machine
        /// ends.
        @Test func endsEveryProgramWhenTheChannelEnds() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            try agent.send(.macStart(Self.start(program.arguments)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try #require(agent.waitForChannel()).descriptor.close()
            let deadline = ContinuousClock.now + .seconds(5)
            while await host.programCount > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await host.programCount == 0)
            for stream in streams { stream.close() }
        }

        @Test func endsTheProgramWhenTheGuestProcessEnds() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            let program = LastingProgram()
            defer { program.end() }
            try agent.send(.macStart(Self.start(program.arguments)))
            guard case .macAccepted(1, let nonces) = try agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let streams = try agent.dial(nonces)
            #expect(try agent.next() == .macStarted(id: 1))
            try agent.send(.macEnd(id: 1))
            for stream in streams { stream.close() }
            let deadline = ContinuousClock.now + .seconds(5)
            while await host.programCount > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await host.programCount == 0)
        }

        @Test func refusesAProgramWithoutACaller() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            var start = Self.start(["/usr/bin/true"])
            start.caller = nil
            try agent.send(.macStart(start))
            #expect(try agent.next() == .macRefused(id: 1, refusal: .userNotAllowed, reason: nil))
        }

        @Test func refusesAMachOPathOutsideTheShare() async throws {
            let agent = FakeAgent()
            let host = Self.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            var start = Self.start(["/tmp/tool"])
            start.program = .shared("/tmp/tool")
            try agent.send(.macStart(start))
            #expect(try agent.next() == .macRefused(id: 1, refusal: .notShared, reason: nil))
        }

        /// Under `macShare = off` and `folders`, a Mach-O file that the machine does not share is
        /// refused with the reason (docs/decisions/0029-settings.md, decision 13).
        @Test(arguments: [
            (MacShareScope(home: nil), "/mnt/mac/Projects/tool", MacShareScope.offReason),
            (
                MacShareScope(home: NSHomeDirectory(), folders: ["src"]), "/mnt/mac/Projects/tool",
                MacShareScope.foldersReason
            ),
        ])
        func refusesAMachOFileThatTheShareLeavesOut(
            _ share: MacShareScope, _ path: String, _ reason: String
        ) async throws {
            let agent = FakeAgent()
            let host = Self.host(agent, share: share)
            await host.start()
            defer { Task { await host.stop() } }
            var start = Self.start([path])
            start.program = .shared(path)
            try agent.send(.macStart(start))
            #expect(try agent.next() == .macRefused(id: 1, refusal: .notShared, reason: reason))
        }

        /// Only a distribution's machine gets Mac programs: the initramfs machine none, and the
        /// provisioning machines are not built by the handle's factory at all.
        @Test func givesOnlyDistributionMachinesTheInteropChannel() throws {
            let paths = MawPaths(
                homeDirectory: FileManager.default.temporaryDirectory.appending(
                    path: "maw-interop-\(UUID())"))
            let store = DistributionStore(paths: paths, daemonLabel: try DaemonLabel("test"))
            let factory = VirtualMachineHandle.InteropFactory(
                home: NSHomeDirectory(), daemonEnvironment: [:],
                programGuard: MacProgramGuardLink(launch: { nil }))
            #expect(
                VirtualMachineHandle.interop(for: .initramfs, factory: factory, store: store) == nil
            )
            #expect(
                VirtualMachineHandle.interop(
                    for: .distribution(try DistroName("A")), factory: factory, store: store) != nil)
            #expect(
                VirtualMachineHandle.interop(
                    for: .distribution(try DistroName("A")), factory: nil, store: store) == nil)
        }
    }
}
