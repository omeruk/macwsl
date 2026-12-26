import CMawSystem
import Darwin
import Foundation
import MawCore
import MawProtocol
import Testing
import os

@testable import MawDaemonKit

/// Waits for the program's exit on a thread of its own, never on a thread of the cooperative
/// pool, for at most `limit`. An exit that arrived while the test was delayed is read before the
/// deadline is, so a test that resumes late still sees the exit that its signal caused. Past the
/// deadline, SIGKILL ends the program through `send`, and the test fails.
func awaitExit(
    of process: MacProgramProcess, within limit: Duration = .seconds(10),
    sourceLocation: SourceLocation = #_sourceLocation
) async -> MacProgramExit {
    let ended = OSAllocatedUnfairLock<MacProgramExit?>(initialState: nil)
    let started = startDetachedThread {
        let exit = process.waitForExit()
        ended.withLock { $0 = exit }
    }
    guard started else {
        Issue.record("no thread could wait for the program", sourceLocation: sourceLocation)
        process.send(.kill)
        return .exited(code: 255)
    }
    func waitForEnded(until deadline: ContinuousClock.Instant) async -> MacProgramExit? {
        while ContinuousClock.now < deadline {
            if let exit = ended.withLock({ $0 }) { return exit }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return ended.withLock { $0 }
    }
    if let exit = await waitForEnded(until: .now + limit) { return exit }
    // The program may have exited while the waiting thread was not yet scheduled: a check that
    // neither blocks nor reaps tells, and the thread's answer is then a matter of time.
    // macOS reports a stop here as well, which is not an exit.
    var info = siginfo_t()
    if waitid(P_PID, id_t(process.child), &info, WEXITED | WNOHANG | WNOWAIT) == 0,
        info.si_pid != 0, [CLD_EXITED, CLD_KILLED, CLD_DUMPED].contains(info.si_code),
        let exit = await waitForEnded(until: .now + .seconds(60))
    {
        return exit
    }
    Issue.record("the program did not end within \(limit)", sourceLocation: sourceLocation)
    process.send(.kill)
    return await waitForEnded(until: .now + .seconds(10)) ?? .exited(code: 255)
}

/// The Mac programs these tests start are only those that phase 09's Part 1 named
/// (docs/decisions/0025-mac-commands.md, "The security model", item 10).
///
/// A program that a test signals or checks after an `await` is `/bin/cat`, reading an input that
/// the test holds: it ends only by the test's signal or at the end of that input, never by itself,
/// however long the test is delayed. `/bin/sleep 30` ended first when CI delayed a test by more
/// than 30 seconds (CI 47417454542). `endsAStoppedProgramWithSIGKILLAfterTheGrace` and the tests
/// of `MacProgramGuardTests` still start `/bin/sleep 30`: no `await` comes between its start and
/// the signal that should end it, which a thread of their own or the test itself sends. Each test
/// ends its program in a `defer` as well, through `send`, which does nothing once `finish` has
/// reaped the program.
@Suite(.timeLimit(.minutes(5))) struct MacProgramProcessTests {
    struct Pipes {
        var input: (read: Int32, write: Int32)
        var output: (read: Int32, write: Int32)
        var error: (read: Int32, write: Int32)

        init() {
            func pair() -> (Int32, Int32) {
                var ends: [Int32] = [-1, -1]
                precondition(maw_pipe(&ends) == 0)
                return (ends[0], ends[1])
            }
            input = pair()
            output = pair()
            error = pair()
        }

        /// Closes the child's ends once it has started.
        func closeChildEnds() {
            close(input.read)
            close(output.write)
            close(error.write)
        }

        func closeAll() {
            for descriptor in [input.write, output.read, error.read] { close(descriptor) }
        }
    }

    static let daemonEnvironment = ["HOME": NSHomeDirectory(), "USER": "maw-test"]

    func launch(
        _ program: String, _ arguments: [String], pipes: Pipes,
        environment: [String] = MacEnvironment.build(
            daemon: daemonEnvironment, variables: [:], terminalType: nil),
        directory: String = "/"
    ) -> MacProgramLaunch {
        MacProgramLaunch(
            program: program, arguments: [program] + arguments, environment: environment,
            workingDirectory: directory, standardInput: pipes.input.read,
            standardOutput: pipes.output.write, standardError: pipes.error.write, terminal: false)
    }

    func readAll(_ descriptor: Int32) -> String {
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            bytes += buffer[0..<count]
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func run(_ launch: MacProgramLaunch, pipes: Pipes, input: String = "") async throws -> (
        exit: MacProgramExit, output: String, error: String
    ) {
        let process = try MacProgramProcess.start(launch)
        pipes.closeChildEnds()
        try writeAll(Array(input.utf8), to: pipes.input.write)
        close(pipes.input.write)
        let output = readAll(pipes.output.read)
        let error = readAll(pipes.error.read)
        let exit = process.waitForExit()
        await process.finish(grace: .milliseconds(200))
        close(pipes.output.read)
        close(pipes.error.read)
        return (exit, output, error)
    }

    @Test func passesArgumentsUnchangedAndReportsTheExitCode() async throws {
        let pipes = Pipes()
        let result = try await run(
            launch("/bin/echo", ["a b", "'q'", "$HOME", "\"x\""], pipes: pipes), pipes: pipes)
        #expect(result.exit == .exited(code: 0))
        #expect(result.output == "a b 'q' $HOME \"x\"\n")
    }

    @Test func carriesStandardInputAndItsEnd() async throws {
        let pipes = Pipes()
        let result = try await run(
            launch("/bin/cat", [], pipes: pipes), pipes: pipes, input: "hi\n")
        #expect(result.exit == .exited(code: 0))
        #expect(result.output == "hi\n")
    }

    @Test func reportsAFailingProgramsCodeAndItsStandardError() async throws {
        let pipes = Pipes()
        let result = try await run(
            launch("/bin/cat", ["/nonexistent/maw-test"], pipes: pipes), pipes: pipes)
        #expect(result.exit == .exited(code: 1))
        #expect(result.exit.linuxStatus == 1)
        #expect(result.error.contains("No such file or directory"))
    }

    @Test func searchesTheFixedPathForANameAndReportsWhatIsMissing() throws {
        #expect(try MacProgramProcess.resolve("sw_vers") == "/usr/bin/sw_vers")
        #expect(try MacProgramProcess.resolve("/bin/echo") == "/bin/echo")
        #expect(throws: MacProgramSpawnError(code: ENOENT)) {
            try MacProgramProcess.resolve("maw-no-such-program")
        }
        #expect(MacProgramSpawnError(code: ENOENT).isNotFound)
        #expect(!MacProgramSpawnError(code: EACCES).isNotFound)
    }

    /// A program with a slash is a path, as for `execvp`, also when a combining mark follows the
    /// slash and makes one character of the two.
    @Test func takesAProgramWithASlashBeforeACombiningMarkAsAPath() throws {
        #expect(try MacProgramProcess.resolve("bin/\u{301}tool") == "bin/\u{301}tool")
    }

    @Test func refusesAFileThatIsNotExecutable() {
        let pipes = Pipes()
        defer {
            pipes.closeChildEnds()
            pipes.closeAll()
        }
        #expect(throws: MacProgramSpawnError(code: EACCES)) {
            try MacProgramProcess.start(launch("/etc/hosts", [], pipes: pipes))
        }
        #expect(throws: MacProgramSpawnError(code: ENOENT)) {
            try MacProgramProcess.start(launch("/nonexistent/maw-test", [], pipes: pipes))
        }
    }

    @Test func givesTheProgramOnlyItsEnvironment() async throws {
        let pipes = Pipes()
        let environment = MacEnvironment.build(
            daemon: Self.daemonEnvironment, variables: ["FOO": "bar"], terminalType: nil)
        let result = try await run(
            launch("/usr/bin/env", [], pipes: pipes, environment: environment), pipes: pipes)
        #expect(result.output.split(separator: "\n").map(String.init) == environment)
    }

    @Test func startsInTheWorkingDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "maw-mac-pwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // realpath, not URL.resolvingSymlinksInPath, which drops /private.
        let real = String(cString: realpath(directory.path, nil))
        let pipes = Pipes()
        let result = try await run(
            launch("/bin/pwd", ["-P"], pipes: pipes, directory: real), pipes: pipes)
        #expect(result.output == real + "\n")
    }

    @Test func passesNoOtherDescriptor() async throws {
        var leaked: [Int32] = [-1, -1]
        #expect(pipe(&leaked) == 0)  // without close-on-exec
        defer {
            close(leaked[0])
            close(leaked[1])
        }
        let pipes = Pipes()
        let result = try await run(
            launch("/bin/cat", ["/dev/fd/\(leaked[0])"], pipes: pipes), pipes: pipes)
        #expect(result.exit == .exited(code: 1))
        #expect(result.error.contains("Bad file descriptor"))
    }

    @Test(arguments: [Signal.term, .int, .hup])
    func resetsTheDaemonsIgnoredAndBlockedSignals(_ signal: Signal) async throws {
        // The daemon ignores SIGTERM, SIGINT, and SIGHUP; a Mac program must not inherit that.
        // The disposition and this thread's mask hold for the start only, with no `await` in
        // between: a task can resume on another thread, which would then get the old mask while
        // this one kept the signal blocked.
        let pipes = Pipes()
        let process: MacProgramProcess
        do {
            let previous = Darwin.signal(signal.localNumber, SIG_IGN)
            var blocked = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, signal.localNumber)
            var oldMask = sigset_t()
            pthread_sigmask(SIG_BLOCK, &blocked, &oldMask)
            defer {
                pthread_sigmask(SIG_SETMASK, &oldMask, nil)
                Darwin.signal(signal.localNumber, previous)
            }
            process = try MacProgramProcess.start(launch("/bin/cat", [], pipes: pipes))
        }
        pipes.closeChildEnds()
        defer { pipes.closeAll() }
        defer { process.send(.kill) }
        try await Task.sleep(for: .milliseconds(100))
        process.send(signal)
        #expect(await awaitExit(of: process) == .signaled(signal, macNumber: signal.localNumber))
        await process.finish(grace: .milliseconds(100))
    }

    @Test func endsAStoppedProgramWithSIGKILLAfterTheGrace() async throws {
        let pipes = Pipes()
        let process = try MacProgramProcess.start(launch("/bin/sleep", ["30"], pipes: pipes))
        pipes.closeChildEnds()
        defer { pipes.closeAll() }
        defer { process.send(.kill) }
        // SIGHUP ends a stopped program at once. Nothing waits for this one's exit, though, so
        // `finish` learns of it only after the grace.
        #expect(kill(process.pid, SIGSTOP) == 0)
        let start = ContinuousClock.now
        await process.finish(grace: .milliseconds(500))
        #expect(ContinuousClock.now - start >= .milliseconds(450))
        // macOS reports SIGHUP here. SIGKILL, which follows the grace, would do as well.
        let exit = await awaitExit(of: process)
        #expect(
            exit == .signaled(.kill, macNumber: SIGKILL)
                || exit == .signaled(.hup, macNumber: SIGHUP))
        #expect(kill(process.pid, 0) != 0)
    }

    /// Counts the stops that `waitForExit` reports, while it waits on a thread of its own.
    final class Stops: Sendable {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let exit = OSAllocatedUnfairLock<MacProgramExit?>(initialState: nil)

        init(_ process: MacProgramProcess) {
            _ = startDetachedThread { [self] in
                let ended = process.waitForExit { self.count.withLock { $0 += 1 } }
                exit.withLock { $0 = ended }
            }
        }

        /// Looks for `condition` 1,000 times, at least 10 ms apart. It counts its looks and not
        /// the time: what a test waits for may need a thread of the cooperative pool too, which
        /// the tests beside it can keep for more than ten seconds (CI 51603749610). Such a delay
        /// holds up both alike, and counts as one look. The suites' time limit ends the wait.
        func wait(for condition: @Sendable () -> Bool) async -> Bool {
            for _ in 1...1_000 {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }
    }

    /// macOS's `waitid` reports a stop even without `WSTOPPED`. The stop was taken for the
    /// program's end with "signal TSTP", and the daemon then ended the program.
    @Test func reportsAStopWithoutTakingItForTheEnd() async throws {
        let pipes = Pipes()
        let process = try MacProgramProcess.start(launch("/bin/cat", [], pipes: pipes))
        pipes.closeChildEnds()
        defer { pipes.closeAll() }
        defer { process.send(.kill) }
        let stops = Stops(process)
        process.send(.tstp)
        #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
        process.send(.cont)
        try await Task.sleep(for: .milliseconds(100))
        #expect(stops.exit.withLock { $0 } == nil)
        process.send(.term)
        #expect(await stops.wait { stops.exit.withLock { $0 } != nil })
        #expect(stops.exit.withLock { $0 } == .signaled(.term, macNumber: SIGTERM))
        await process.finish(grace: .milliseconds(100))
    }

    /// In terminal mode the program is the child of a monitor that leads its session, so its
    /// group is not orphaned: Ctrl-Z stops it, the monitor tells the stop, and it continues.
    /// As the session's leader, the program's group was orphaned, and macOS discarded the
    /// terminal's SIGTSTP. The monitor ends as the program ends.
    @Test func stopsATerminalProgramAtCtrlZAndContinuesIt() async throws {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        try #require(maw_open_pty(&primary, &secondary, 30, 100) == 0)
        let process = try MacProgramProcess.start(
            MacProgramLaunch(
                program: "/bin/cat", arguments: ["/bin/cat"],
                environment: MacEnvironment.build(
                    daemon: Self.daemonEnvironment, variables: [:], terminalType: "xterm"),
                workingDirectory: "/", standardInput: secondary, standardOutput: secondary,
                standardError: secondary, terminal: true))
        close(secondary)
        process.setTerminalPrimary(primary)
        defer { process.send(.kill) }
        #expect(process.child != process.pid)
        #expect(tcgetpgrp(primary) == process.pid)
        let stops = Stops(process)
        try await Task.sleep(for: .milliseconds(200))
        var suspend: UInt8 = 0x1a
        #expect(write(primary, &suspend, 1) == 1)
        #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
        process.send(.cont)
        try await Task.sleep(for: .milliseconds(200))
        var interrupt: UInt8 = 0x03
        #expect(write(primary, &interrupt, 1) == 1)
        #expect(await stops.wait { stops.exit.withLock { $0 } != nil })
        #expect(stops.exit.withLock { $0 } == .signaled(.int, macNumber: SIGINT))
        await process.finish(grace: .milliseconds(100))
        #expect(kill(process.child, 0) != 0)
    }

    /// `/bin/cat` in a pseudo-terminal whose primary side only the program's process holds.
    func startCatInATerminal() throws -> MacProgramProcess {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        try #require(maw_open_pty(&primary, &secondary, 30, 100) == 0)
        defer {
            close(primary)
            close(secondary)
        }
        let process = try MacProgramProcess.start(
            MacProgramLaunch(
                program: "/bin/cat", arguments: ["/bin/cat"], environment: [],
                workingDirectory: "/", standardInput: secondary, standardOutput: secondary,
                standardError: secondary, terminal: true))
        process.setTerminalPrimary(primary)
        return process
    }

    /// Whether macOS has process `pid` as stopped.
    static func isStopped(_ pid: pid_t) -> Bool {
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        return sysctl(&name, 4, &info, &size, nil, 0) == 0 && size > 0
            && Int32(info.kp_proc.p_stat) == SSTOP
    }

    /// The monitor is not stopped while its program is, so that it sees what comes next: here
    /// another process continues the program and stops it again, and that stop is told too.
    @Test func keepsTheMonitorRunningWhileItsProgramIsStopped() async throws {
        let process = try startCatInATerminal()
        let stops = Stops(process)
        process.send(.stop)
        #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
        #expect(Self.isStopped(process.pid) && !Self.isStopped(process.child))
        let again = await stops.wait {
            kill(process.pid, SIGCONT)
            kill(process.pid, SIGSTOP)
            return stops.count.withLock { $0 } > 1
        }
        #expect(again, "the second stop was not told")
        await process.finish(grace: .zero)
    }

    /// The pipe alone tells a stop, so that none is missed when the daemon has no descriptor
    /// left for a watch of the monitor. Here none is possible: no process has the monitor's ID.
    @Test func hearsOfAStopThroughThePipeAlone() async throws {
        var ends: [Int32] = [-1, -1]
        try #require(maw_pipe(&ends) == 0)
        let writer = OwnedDescriptor(ends[1])
        let process = MacProgramProcess(
            pid: .max, child: .max, terminal: true, stops: OwnedDescriptor(ends[0]))
        try #require(write(writer.rawValue, "", 1) == 1)
        let stops = Stops(process)
        #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
    }

    /// What becomes of the pipe into which a monitor tells the stops of its program.
    enum StopsPipe: CaseIterable { case full, withoutReader, copied }

    /// A monitor sees its program's end, and the daemon the monitor's, whatever becomes of the
    /// pipe: full, when the daemon does not read; without a reader, when the daemon has exited;
    /// or held open by a program that was starting at the same moment, and so never at its end.
    @Test(arguments: StopsPipe.allCases)
    func seesTheEndWhateverBecomesOfThePipe(_ pipe: StopsPipe) async throws {
        var ends: [Int32] = [-1, -1]
        try #require(maw_pipe(&ends) == 0)
        let writer = OwnedDescriptor(ends[1])
        let reader = OwnedDescriptor(ends[0])
        if pipe == .full {
            var bytes = [UInt8](repeating: 0, count: 512)
            try #require(maw_set_nonblocking(ends[1]) == 0)
            for size in [bytes.count, 1] { while write(ends[1], bytes, size) > 0 {} }
            try #require(maw_set_blocking(ends[1]) == 0)
            // Room for the first stop.
            try #require(read(ends[0], &bytes, 1) == 1)
        }
        var primary: Int32 = -1
        var secondary: Int32 = -1
        try #require(maw_open_pty(&primary, &secondary, 30, 100) == 0)
        defer { close(primary) }
        var monitored = maw_monitored_program(pid: 0, stops: ends[1])
        var child: pid_t = 0
        let code = withCStrings(["/bin/cat"]) { arguments in
            withUnsafeMutablePointer(to: &monitored) { monitored in
                var options = maw_spawn_options()
                options.path = UnsafePointer(arguments[0])
                options.argv = arguments
                options.envp = arguments + 1
                (options.stdin_fd, options.stdout_fd) = (secondary, secondary)
                options.stderr_fd = secondary
                options.controlling_terminal = 1
                options.inherited_fd = -1
                options.monitored_program = monitored
                var stage = MAW_SPAWN_STAGE_FORK
                var fallbackError: Int32 = 0
                return maw_spawn(&options, &child, &stage, &fallbackError)
            }
        }
        close(secondary)
        try #require(code == 0)
        let monitor = child
        let process = MacProgramProcess(
            pid: monitored.pid, child: monitor, terminal: true,
            stops: pipe == .copied ? reader : nil)
        let stops = Stops(process)
        // Once it has told a stop, the monitor is past its own start, and only waits and tells.
        let unread = Self.unread(reader)
        process.send(.stop)
        #expect(
            await stops.wait {
                stops.count.withLock { $0 } == 1 || Self.unread(reader) == unread + 1
            })
        let calls = Self.systemCalls(monitor)
        if pipe == .withoutReader { reader.close() }
        process.send(.cont)
        process.send(.stop)
        // One more call may be its wait. The second is the write that the next stop asks for.
        #expect(await stops.wait { Self.systemCalls(monitor) >= calls + 2 })
        process.send(.kill)
        let ended = await stops.wait { stops.exit.withLock { $0 } != nil }
        // Ended by the test, so that the monitor does not outlive it.
        if !ended { kill(monitor, SIGKILL) }
        #expect(ended, "the end was not seen in 1,000 looks")
        #expect(stops.exit.withLock { $0 } == .signaled(.kill, macNumber: SIGKILL))
        await process.finish(grace: .zero)
        withExtendedLifetime((reader, writer)) {}
    }

    /// The monitor holds the pipe and nothing else, such as the terminal, whose end it would
    /// hold up, and the program does not get the pipe.
    @Test func givesThePipeToTheMonitorAlone() async throws {
        let process = try startCatInATerminal()
        let stops = Stops(process)
        // Both close the others while the program starts, the program at its `exec`.
        #expect(await stops.wait { Self.descriptors(process.pid) == [0, 1, 2] })
        #expect(await stops.wait { Self.descriptors(process.child).count == 1 })
        // The daemon keeps no copy of the monitor's end, or the pipe would never end.
        let held = Self.descriptors(process.child).first.flatMap { Self.pipeEnd(process.child, $0) }
        let end = try #require(held?.pipe_handle)
        let own = Self.descriptors(getpid()).compactMap { Self.pipeEnd(getpid(), $0) }
        #expect(!own.contains { $0.pipe_handle == end })
        #expect(own.contains { $0.pipe_peerhandle == end }, "the read end is not in this process")
        process.send(.stop)
        #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
        await process.finish(grace: .zero)
    }

    /// The descriptors that process `pid` has open.
    static func descriptors(_ pid: pid_t) -> [Int32] {
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: 4_096)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &list, Int32(list.count * stride))
        return list.prefix(Int(size) / stride).map(\.proc_fd).sorted()
    }

    /// The end of a pipe that descriptor `fd` of process `pid` is, or `nil` for anything else.
    static func pipeEnd(_ pid: pid_t, _ fd: Int32) -> pipe_info? {
        var info = pipe_fdinfo()
        let size = Int32(MemoryLayout<pipe_fdinfo>.size)
        return proc_pidfdinfo(pid, fd, PROC_PIDFDPIPEINFO, &info, size) == size
            ? info.pipeinfo : nil
    }

    /// How many bytes wait in the pipe that `reader` reads.
    static func unread(_ reader: OwnedDescriptor) -> off_t {
        var status = stat()
        return fstat(reader.rawValue, &status) == 0 ? status.st_size : -1
    }

    /// The system calls that process `pid` has made.
    static func systemCalls(_ pid: pid_t) -> Int32 {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size
            ? info.pti_syscalls_unix : 0
    }

    /// Another process stopped the monitor itself, which then sees nothing. `finish` returns all
    /// the same, and leaves no monitor behind.
    @Test func finishesAProgramWhoseMonitorIsStopped() async throws {
        let process = try startCatInATerminal()
        let finished = OSAllocatedUnfairLock(initialState: false)
        let stops = Stops(process)
        // Until then it holds copies of the descriptors of every test in this process.
        #expect(await stops.wait { Self.descriptors(process.child).count == 1 })
        kill(process.child, SIGSTOP)
        Task {
            await process.finish(grace: .zero)
            finished.withLock { $0 = true }
        }
        let inTime = await stops.wait { finished.withLock { $0 } }
        if !inTime { kill(process.child, SIGCONT) }
        #expect(inTime, "`finish` had not returned after 1,000 looks")
        #expect(kill(process.child, 0) != 0)
    }

    /// A terminal program that is stopped when it is ended leaves nothing behind. Its monitor
    /// had stopped with it and did not see its end, so `finish` never returned. In every
    /// second round, `finish` begins while the stop is still on its way to the monitor.
    @Test func finishesAStoppedTerminalProgram() async throws {
        for round in 1...20 {
            let process = try startCatInATerminal()
            let stops = Stops(process)
            process.send(.stop)
            if round % 2 == 1 {
                #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
            }
            let finished = OSAllocatedUnfairLock(initialState: false)
            Task {
                await process.finish(grace: .zero)
                finished.withLock { $0 = true }
            }
            let inTime = await stops.wait { finished.withLock { $0 } }
            if !inTime {
                // Ended by the test, so that the monitor does not outlive it.
                kill(process.child, SIGKILL)
                _ = await stops.wait { finished.withLock { $0 } }
            }
            try #require(inTime, "round \(round): `finish` had not returned after 1,000 looks")
            #expect(kill(process.child, 0) != 0)
        }
    }

    /// The monitor of a stopped program reports how the program ended, long before the grace
    /// has passed.
    @Test func reportsTheEndOfAStoppedTerminalProgramWithinTheGrace() async throws {
        let process = try startCatInATerminal()
        let stops = Stops(process)
        process.send(.stop)
        #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
        Task { await process.finish(grace: .seconds(30)) }
        let ended = await stops.wait { stops.exit.withLock { $0 } != nil }
        // Ended by the test, so that the monitor does not outlive it.
        if !ended { kill(process.child, SIGKILL) }
        #expect(ended, "the end was not seen in 1,000 looks")
        #expect(stops.exit.withLock { $0 } == .signaled(.hup, macNumber: SIGHUP))
        await process.finish(grace: .zero)
    }

    /// Another process on the Mac ended a terminal program that was stopped, before `finish`
    /// came. Its monitor reports that end, and not one of `finish`'s signals.
    @Test func reportsHowAnotherProcessEndedAStoppedTerminalProgram() async throws {
        let process = try startCatInATerminal()
        let stops = Stops(process)
        process.send(.stop)
        #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
        kill(process.pid, SIGTERM)
        #expect(await stops.wait { MacProgramProcess.members(ofGroup: process.pid) == [] })
        Task { await process.finish(grace: .seconds(30)) }
        let ended = await stops.wait { stops.exit.withLock { $0 } != nil }
        // Ended by the test, so that the monitor does not outlive it.
        if !ended { kill(process.child, SIGKILL) }
        #expect(ended, "the end was not seen in 1,000 looks")
        #expect(stops.exit.withLock { $0 } == .signaled(.term, macNumber: SIGTERM))
        await process.finish(grace: .zero)
    }

    /// The daemon and the guard wait between SIGHUP and SIGKILL, and the ID of a group that has
    /// ended meanwhile is free. A group that was empty at one look and has a member again at a
    /// later one is another program's, and gets no signal. One that cannot be listed stays.
    @Test func neverSignalsAGroupThatWasOnceEmpty() {
        var left = GroupsToEnd(groups: [10, 20, 30])
        left.look { [10: [11], 20: []][$0] }
        #expect(left.groups == [10, 30])
        left.look { [$0 + 1] }
        #expect(left.groups == [10, 30])
        left.look { $0 == 10 ? [] : [31] }
        #expect(left.groups == [30])
    }

    @Test func endsWhatRemainsOfTheProcessGroupAfterTheProgramExits() async throws {
        let pipes = Pipes()
        let process = try MacProgramProcess.start(launch("/bin/sleep", ["0.3"], pipes: pipes))
        pipes.closeChildEnds()
        defer { pipes.closeAll() }
        defer { process.send(.kill) }
        // A background child in the program's process group, as a shell's would be. It sleeps
        // for an hour, so that no delay before `finish` ends it by itself. The test started it,
        // so the test reaps it; until then, a failure ends it as well.
        let member = try spawnIntoGroup(process.pid, ["/bin/sleep", "3600"])
        var memberReaped = false
        defer {
            if !memberReaped {
                // SIGKILL ends the test's own child; the wait for it is bounded all the same.
                kill(member, SIGKILL)
                let deadline = ContinuousClock.now + .seconds(10)
                while waitpid(member, nil, WNOHANG) == 0, ContinuousClock.now < deadline {
                    usleep(10_000)
                }
            }
        }
        #expect(await awaitExit(of: process) == .exited(code: 0))
        #expect(process.groupMembers() == [member])
        await process.finish(grace: .seconds(2))
        switch await reap(member, within: .seconds(10)) {
        case .ended(let status):
            memberReaped = true
            #expect(status & 0x7f == SIGHUP, "wait status \(status)")
        case .running:
            Issue.record("the member still ran after finish")
        case .notAChild:
            // Reaped elsewhere: its number may name another process now, so nothing signals it.
            memberReaped = true
            Issue.record("the member was no longer the test's child to reap")
        }
        #expect(kill(process.pid, 0) != 0)
    }

    /// `finish` sends SIGHUP, and after the grace SIGKILL, only to the groups that `GroupsToEnd`
    /// still has after a look, which this test checks with real groups. In terminal mode the
    /// monitor reaps the program, so once the program has exited its group is empty and its ID
    /// free, and the group is left out; a group that still has a member, as the terminal's
    /// foreground group may, is kept. When nothing has yet seen the monitor end, `finish` then
    /// has no group to signal and does not wait for the grace; when it sent SIGHUP to the
    /// program's empty group, it waited for all of it. A signal to an empty group cannot be
    /// observed itself: `killpg` fails with ESRCH and changes nothing, unless another process
    /// has taken the ID and leads a group, which a test cannot arrange.
    @Test func signalsOnlyGroupsThatStillHaveAMemberWhenItFinishes() async throws {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        try #require(maw_open_pty(&primary, &secondary, 30, 100) == 0)
        let process = try MacProgramProcess.start(
            MacProgramLaunch(
                program: "/bin/cat", arguments: ["/bin/cat"],
                environment: MacEnvironment.build(
                    daemon: Self.daemonEnvironment, variables: [:], terminalType: "xterm"),
                workingDirectory: "/", standardInput: secondary, standardOutput: secondary,
                standardError: secondary, terminal: true))
        close(secondary)
        process.setTerminalPrimary(primary)
        close(primary)
        defer { process.send(.kill) }
        // A process in a group of its own, which the test started, so the test reaps it.
        let other = try spawnIntoGroup(0, ["/bin/sleep", "3600"])
        var otherReaped = false
        defer {
            if !otherReaped {
                // SIGKILL ends the test's own child; the wait for it is bounded all the same.
                kill(other, SIGKILL)
                let deadline = ContinuousClock.now + .seconds(10)
                while waitpid(other, nil, WNOHANG) == 0, ContinuousClock.now < deadline {
                    usleep(10_000)
                }
            }
        }
        var groups = GroupsToEnd(groups: [process.pid, other])
        groups.look()
        #expect(groups.groups == [process.pid, other])
        process.send(.term)
        // The monitor's end, read without `waitForExit`, so that `hasExited` stays false, as it
        // is when `finish` comes before the daemon's wait has seen the end. The status is read
        // once more past the deadline, so that a test that resumes late still sees the end.
        var info = siginfo_t()
        func monitorEnded() -> Bool {
            info = siginfo_t()
            return waitid(P_PID, id_t(process.child), &info, WEXITED | WNOHANG | WNOWAIT) == 0
                && info.si_pid != 0 && [CLD_EXITED, CLD_KILLED, CLD_DUMPED].contains(info.si_code)
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !monitorEnded(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(monitorEnded(), "the monitor did not end within 10 seconds")
        #expect(!process.hasExited)
        // The monitor has ended, so it has reaped the program, which nothing else had joined.
        #expect(MacProgramProcess.members(ofGroup: process.pid) == [])
        groups.look()
        #expect(groups.groups == [other])
        // A grace far longer than any delay of the test: `finish` signals nothing and returns
        // without waiting for it.
        let started = ContinuousClock.now
        await process.finish(grace: .seconds(120))
        #expect(ContinuousClock.now - started < .seconds(60))
        #expect(process.waitForExit() == .signaled(.term, macNumber: SIGTERM))
        #expect(kill(process.child, 0) != 0)
        kill(other, SIGKILL)
        switch await reap(other, within: .seconds(10)) {
        case .running: Issue.record("the other group's process still ran after SIGKILL")
        case .ended, .notAChild: otherReaped = true
        }
    }

    @Test func runsAProgramInAPseudoTerminalAsItsControllingTerminal() async throws {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        #expect(maw_open_pty(&primary, &secondary, 30, 100) == 0)
        defer { close(primary) }
        let process = try MacProgramProcess.start(
            MacProgramLaunch(
                program: "/bin/cat", arguments: ["/bin/cat"],
                environment: MacEnvironment.build(
                    daemon: Self.daemonEnvironment, variables: [:], terminalType: "xterm"),
                workingDirectory: "/", standardInput: secondary, standardOutput: secondary,
                standardError: secondary, terminal: true))
        close(secondary)
        process.setTerminalPrimary(primary)
        defer { process.send(.kill) }
        try await Task.sleep(for: .milliseconds(200))
        // Ctrl-C is a byte that the terminal turns into SIGINT for its foreground group.
        var interrupt: UInt8 = 0x03
        #expect(write(primary, &interrupt, 1) == 1)
        let exit = await awaitExit(of: process)
        #expect(exit == .signaled(.int, macNumber: SIGINT))
        #expect(exit.linuxStatus == 130)
        await process.finish(grace: .milliseconds(100))
    }

    /// The relay closes its primary side when its stream ends, which can be before the program
    /// ends, and the number can then name another program's terminal. The process keeps a copy
    /// of its own: the terminal stays open, and its signals still reach only its own groups.
    /// Without the copy, the caller's close hung up the terminal and the program ended by
    /// SIGHUP. No other number is touched, since other suites' tests run beside this one.
    @Test func keepsItsTerminalAfterTheCallerClosedIt() async throws {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        try #require(maw_open_pty(&primary, &secondary, 30, 100) == 0)
        let process = try MacProgramProcess.start(
            MacProgramLaunch(
                program: "/bin/cat", arguments: ["/bin/cat"],
                environment: MacEnvironment.build(
                    daemon: Self.daemonEnvironment, variables: [:], terminalType: "xterm"),
                workingDirectory: "/", standardInput: secondary, standardOutput: secondary,
                standardError: secondary, terminal: true))
        close(secondary)
        process.setTerminalPrimary(primary)
        defer { process.send(.kill) }
        let check = dup(primary)
        defer { close(check) }
        try await Task.sleep(for: .milliseconds(200))
        close(primary)
        try await Task.sleep(for: .milliseconds(300))
        var info = siginfo_t()
        #expect(waitid(P_PID, id_t(process.child), &info, WEXITED | WNOHANG | WNOWAIT) == 0)
        #expect(info.si_pid == 0, "the program ended when the caller closed its terminal")
        // A resize after the caller's close reaches the terminal through the process's copy.
        process.resize(TerminalSize(rows: 33, columns: 77))
        var rows: UInt16 = 0
        var columns: UInt16 = 0
        #expect(maw_get_window_size(check, &rows, &columns) == 0 && rows == 33 && columns == 77)
        process.send(.term)
        #expect(await awaitExit(of: process) == .signaled(.term, macNumber: SIGTERM))
        await process.finish(grace: .milliseconds(100))
    }

    @Test func echoesThroughThePseudoTerminalAndEndsAtItsEndOfFile() async throws {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        #expect(maw_open_pty(&primary, &secondary, 30, 100) == 0)
        defer { close(primary) }
        let process = try MacProgramProcess.start(
            MacProgramLaunch(
                program: "/bin/cat", arguments: ["/bin/cat"],
                environment: [], workingDirectory: "/", standardInput: secondary,
                standardOutput: secondary, standardError: secondary, terminal: true))
        close(secondary)
        // macOS discards what the primary side holds once the program has closed the
        // secondary side, so the echo is read before the end of file.
        try writeAll(Array("maw\n".utf8), to: primary)
        var echoed: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 256)
        let deadline = ContinuousClock.now + .seconds(5)
        while !String(decoding: echoed, as: UTF8.self).contains("maw\r\nmaw\r\n"),
            ContinuousClock.now < deadline
        {
            let count = read(primary, &buffer, buffer.count)
            guard count > 0 else { break }
            echoed += buffer[0..<count]
        }
        #expect(String(decoding: echoed, as: UTF8.self) == "maw\r\nmaw\r\n")
        try writeAll([0x04], to: primary)
        #expect(process.waitForExit() == .exited(code: 0))
        await process.finish(grace: .milliseconds(100))
    }

    @Test func mapsExitStatusesToLinuxNumbers() {
        #expect(MacProgramExit.exited(code: 3).linuxStatus == 3)
        #expect(MacProgramExit.signaled(.int, macNumber: SIGINT).linuxStatus == 130)
        // SIGUSR1 is 30 on macOS and 10 on Linux.
        #expect(MacProgramExit.signaled(.usr1, macNumber: SIGUSR1).linuxStatus == 138)
        #expect(MacProgramExit.signaled(nil, macNumber: 29).linuxStatus == 157)
    }

    enum Reaping {
        case ended(status: Int32)
        case running, notAChild
    }

    /// Reaps `pid`, a child that the test started itself, waiting at most `limit` for it to end.
    /// It reads the status once more past the deadline, so that a test that resumes late still
    /// sees an end that came meanwhile.
    func reap(_ pid: pid_t, within limit: Duration) async -> Reaping {
        let deadline = ContinuousClock.now + limit
        while true {
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return .ended(status: status) }
            if result < 0, errno != EINTR { return .notAChild }
            if ContinuousClock.now >= deadline { return .running }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Starts a program in `group` with `posix_spawn`, as a shell puts a background job in its
    /// own group.
    func spawnIntoGroup(_ group: pid_t, _ arguments: [String]) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Default dispositions: other tests in this process ignore SIGHUP.
        var all = sigset_t()
        sigfillset(&all)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, group)
        var pid: pid_t = 0
        let code = withCStrings(arguments) { argv in
            withCStrings([]) { envp in
                posix_spawn(&pid, arguments[0], nil, &attributes, argv, envp)
            }
        }
        guard code == 0 else { throw SystemError("posix_spawn", code: code) }
        return pid
    }
}

@Suite(.timeLimit(.minutes(5))) struct MacProgramGuardTests {
    func sleeper() throws -> MacProgramProcess {
        try MacProgramProcess.start(
            MacProgramLaunch(
                program: "/bin/sleep", arguments: ["/bin/sleep", "30"], environment: [],
                workingDirectory: "/", standardInput: STDIN_FILENO, standardOutput: STDOUT_FILENO,
                standardError: STDERR_FILENO, terminal: false))
    }

    @Test func endsTheRecordedProgramsWhenItsInputEnds() async throws {
        let process = try sleeper()
        defer { process.send(.kill) }
        let link = MacProgramGuardLink(launch: Self.inProcessGuard)
        #expect(link.add(process))
        link.close()
        #expect(await awaitExit(of: process) == .signaled(.hup, macNumber: SIGHUP))
        await process.finish(grace: .milliseconds(100))
    }

    /// Once the daemon has exited, the guard ends a program that is stopped, and its monitor ends
    /// with it. The monitor had stopped too, and stayed behind with the program's zombie.
    @Test func leavesNoMonitorOfAStoppedProgramBehind() async throws {
        let process = try MacProgramProcessTests().startCatInATerminal()
        let stops = MacProgramProcessTests.Stops(process)
        let link = MacProgramGuardLink(launch: Self.inProcessGuard)
        #expect(link.add(process))
        process.send(.stop)
        #expect(await stops.wait { stops.count.withLock { $0 } == 1 })
        link.close()
        let ended = await stops.wait { stops.exit.withLock { $0 } != nil }
        // Ended by the test, so that the monitor does not outlive it.
        if !ended { kill(process.child, SIGKILL) }
        await process.finish(grace: .zero)
        #expect(ended, "the monitor had not ended after 1,000 looks")
    }

    /// The guard ends the monitor as well. One that another process has stopped sees no end of
    /// its program, and both would stay behind. The monitor's end is also what hangs up the
    /// terminal of a program that the daemon may not signal, such as one that runs as root.
    @Test func endsTheMonitorThatAnotherProcessHasStopped() async throws {
        let process = try MacProgramProcessTests().startCatInATerminal()
        let stops = MacProgramProcessTests.Stops(process)
        let link = MacProgramGuardLink(launch: Self.inProcessGuard)
        #expect(link.add(process))
        // Until then it holds copies of the descriptors of every test in this process.
        #expect(await stops.wait { MacProgramProcessTests.descriptors(process.child).count == 1 })
        kill(process.child, SIGSTOP)
        #expect(await stops.wait { MacProgramProcessTests.isStopped(process.child) })
        link.close()
        let ended = await stops.wait { stops.exit.withLock { $0 } != nil }
        // Ended by the test, so that the monitor does not outlive it.
        if !ended { kill(process.child, SIGKILL) }
        await process.finish(grace: .zero)
        #expect(ended, "the monitor had not ended after 1,000 looks")
        // The monitor's stop is not the program's.
        #expect(stops.count.withLock { $0 } == 0)
    }

    @Test func neverSignalsAProcessWhoseStartTimeDiffers() async throws {
        let process = try sleeper()
        defer { process.send(.kill) }
        var ends: [Int32] = [-1, -1]
        #expect(maw_pipe(&ends) == 0)
        let line = "add \(process.pid) 1 2\n"
        try writeAll(Array(line.utf8), to: ends[1])
        close(ends[1])
        #expect(MacProgramGuard.run(input: ends[0], grace: .milliseconds(100)) == 0)
        close(ends[0])
        #expect(kill(process.pid, 0) == 0)
        await process.finish(grace: .milliseconds(100))
    }

    @Test func forgetsAProgramThatWasRemoved() async throws {
        let process = try sleeper()
        defer { process.send(.kill) }
        var ends: [Int32] = [-1, -1]
        #expect(maw_pipe(&ends) == 0)
        let lines =
            "add \(process.pid) \(process.startTime.seconds) \(process.startTime.microseconds)\n"
            + "remove \(process.pid)\nnonsense\nadd 1 0 0\n"
        try writeAll(Array(lines.utf8), to: ends[1])
        close(ends[1])
        #expect(MacProgramGuard.run(input: ends[0], grace: .milliseconds(100)) == 0)
        close(ends[0])
        #expect(kill(process.pid, 0) == 0)
        await process.finish(grace: .milliseconds(100))
    }

    @Test func startsAGuardAgainWithEveryRecordWhenOneEnds() throws {
        let launches = Counter()
        let readers = Readers()
        let writers = Readers()
        let link = MacProgramGuardLink {
            launches.increment()
            var ends: [Int32] = [-1, -1]
            guard maw_socketpair(&ends) == 0 else { return nil }
            readers.append(ends[0])
            writers.append(ends[1])
            return OwnedDescriptor(ends[1])
        }
        let first = try sleeper()
        defer { kill(first.pid, SIGKILL) }
        #expect(link.add(first))
        // The first guard ends: what is written to it fails. A pipe whose reader closed still took
        // it while a program that another test was starting held a copy of the reader.
        shutdown(writers.all[0], SHUT_WR)
        close(readers.all[0])
        let second = try sleeper()
        defer { kill(second.pid, SIGKILL) }
        #expect(link.add(second))
        try #require(launches.value == 2)
        let text = drain(readers.all[1])
        #expect(text.contains("add \(first.pid) "))
        #expect(text.contains("add \(second.pid) "))
    }

    /// The guard gets a record of each process of a job that runs in the program's session, also
    /// once the job's leader has ended, but of none in another session: a group's ID could name
    /// another program's group by then. A record of any of them ends the group: here of a member
    /// whose leader has gone, or of a leader that has exited and is not reaped yet.
    @Test(arguments: ["member", "leader"])
    func recordsAJobsProcessesAndEndsTheGroupByOne(_ last: String) async throws {
        var ends: [Int32] = [-1, -1]
        try #require(maw_pipe(&ends) == 0)
        let writer = ends[1]
        let link = MacProgramGuardLink(launch: { OwnedDescriptor(writer) })
        try #require(link.ensureRunning())
        let tests = MacProgramProcessTests()
        let program = MacProgramHostTests.Load.LastingProgram()
        defer { program.end() }
        let leader = try tests.spawnIntoGroup(0, program.arguments)
        let member = try tests.spawnIntoGroup(leader, program.arguments)
        #expect(link.add(membersOf: leader, inSession: .max).isEmpty)
        #expect(Set(link.add(membersOf: leader, inSession: getsid(0))) == [leader, member])
        kill(leader, SIGKILL)
        var info = siginfo_t()
        while waitid(P_PID, id_t(leader), &info, WEXITED | WNOWAIT) < 0, errno == EINTR {}
        #expect(link.add(membersOf: leader, inSession: getsid(0)) == [member])
        if last == "member" {
            guard case .ended = await tests.reap(leader, within: .seconds(10)) else {
                Issue.record("the leader was not reaped")
                return
            }
        }
        link.remove(last == "member" ? leader : member)
        link.close()
        #expect(MacProgramGuard.run(input: ends[0], grace: .seconds(10)) == 1)
        close(ends[0])
        guard case .ended = await tests.reap(member, within: .seconds(10)) else {
            Issue.record("the member was not ended")
            return
        }
        if last == "leader" { _ = await tests.reap(leader, within: .seconds(10)) }
    }

    /// Runs the guard on a thread of the test process instead of in `mawd`.
    static let inProcessGuard: MacProgramGuardLink.Launcher = {
        var ends: [Int32] = [-1, -1]
        guard maw_pipe(&ends) == 0 else { return nil }
        let reader = ends[0]
        _ = startDetachedThread {
            MacProgramGuard.run(input: reader, grace: .milliseconds(200))
            close(reader)
        }
        return OwnedDescriptor(ends[1])
    }

    func drain(_ descriptor: Int32) -> String {
        _ = maw_set_nonblocking(descriptor)
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            guard count > 0 else { break }
            bytes += buffer[0..<count]
        }
        close(descriptor)
        return String(decoding: bytes, as: UTF8.self)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    final class Readers: @unchecked Sendable {
        private let lock = NSLock()
        private var descriptors: [Int32] = []
        func append(_ descriptor: Int32) { lock.withLock { descriptors.append(descriptor) } }
        var all: [Int32] { lock.withLock { descriptors } }
    }

    /// The foreground group recorded at a terminal's hang-up is signaled only while one of its
    /// members is in the program's session, so that a group ID reused since reaches nothing.
    @Test func signalsARecordedForegroundGroupOnlyInTheProgramsSession() {
        let own = getpgrp()
        #expect(MacProgramProcess.foregroundGroup(own, inSession: getsid(0)) == own)
        // No process has this ID, so no member of the test's group is in a session it leads.
        #expect(MacProgramProcess.foregroundGroup(own, inSession: .max) == 0)
        #expect(MacProgramProcess.foregroundGroup(0, inSession: getsid(0)) == 0)
    }
}
