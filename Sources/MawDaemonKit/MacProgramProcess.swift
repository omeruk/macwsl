import CMawSystem
import Darwin
import MawCore
import MawProtocol

/// What a Mac program is started with (docs/decisions/0025-mac-commands.md, decision 8).
public struct MacProgramLaunch: Sendable {
    /// The program as the guest named it: a path, absolute or relative to `workingDirectory`,
    /// or a name without `/`, which is searched for in `MacEnvironment.path`.
    public var program: String
    /// The argument vector, `argv[0]` included, passed unchanged.
    public var arguments: [String]
    /// `NAME=value` strings (`MacEnvironment.build`).
    public var environment: [String]
    /// An absolute Mac path.
    public var workingDirectory: String
    /// The child's standard input, output, and error. In terminal mode, `standardInput` is the
    /// pseudo-terminal's secondary side, which becomes the controlling terminal.
    public var standardInput: Int32
    public var standardOutput: Int32
    public var standardError: Int32
    /// Whether the program runs in a pseudo-terminal of its own.
    public var terminal: Bool

    public init(
        program: String, arguments: [String], environment: [String], workingDirectory: String,
        standardInput: Int32, standardOutput: Int32, standardError: Int32, terminal: Bool
    ) {
        self.program = program
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.standardInput = standardInput
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.terminal = terminal
    }
}

/// Why a Mac program did not start.
public struct MacProgramSpawnError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The errno value of the failure.
    public var code: Int32

    public init(code: Int32) {
        self.code = code
    }

    /// Whether a Linux shell would report status 127, "not found", rather than 126.
    public var isNotFound: Bool { code == ENOENT || code == ENOTDIR }

    /// The Mac's reason, from `strerror`.
    public var description: String { SystemError.message(for: code) }
}

/// How a Mac program ended, as the guest learns it.
public enum MacProgramExit: Equatable, Sendable, CustomStringConvertible {
    /// It exited with `code`.
    case exited(code: Int32)
    /// A signal ended it. `nil` for a Mac signal that has no Linux name (SIGEMT, SIGINFO).
    case signaled(Signal?, macNumber: Int32)

    /// The status a Linux shell reports: the code, or 128 plus the signal's Linux number, or
    /// 128 plus the Mac number for a signal without a Linux name.
    public var linuxStatus: Int32 {
        switch self {
        case .exited(let code): code
        case .signaled(let signal?, _): 128 + signal.linuxNumber
        case .signaled(nil, let number): 128 + number
        }
    }

    public var description: String {
        switch self {
        case .exited(let code): "exit \(code)"
        case .signaled(let signal?, _): "signal \(signal.rawValue)"
        case .signaled(nil, let number): "signal \(number)"
        }
    }
}

/// A Mac program that the daemon started, and its process group.
///
/// The program leads a process group of its own. In terminal mode it is the child of a monitor
/// that leads a session whose controlling terminal is its pseudo-terminal (`maw_spawn`'s
/// `monitored_program`), so that its group is not orphaned and Ctrl-Z can stop it. The
/// daemon's child is kept unreaped (a zombie) once it exits, until `finish(grace:)` has ended
/// what remains of the program's group. Without a terminal, that child is the program, and no
/// other program can take the group's ID meanwhile; a monitor reaps its program at once.
public final class MacProgramProcess: @unchecked Sendable {
    /// The program's process ID, which is also its process group's.
    public let pid: pid_t
    /// The daemon's child, which `waitid` sees: the program, or in terminal mode its monitor.
    let child: pid_t
    /// When the process started, so that a process ID that was reused can be told apart.
    public let startTime: (seconds: UInt64, microseconds: UInt64)
    /// Whether it runs in a pseudo-terminal.
    public let terminal: Bool

    /// Terminal mode: the read end of the pipe into which the monitor writes a byte per stop.
    private let stops: OwnedDescriptor?

    private let lock = ConditionLock()
    private var exitStatus: MacProgramExit?
    private var reaped = false
    private var terminalPrimary: Int32 = -1
    /// The terminal's foreground group when `hangUpTerminal` closed the primary side.
    private var foregroundAtHangUp: pid_t = 0

    init(pid: pid_t, child: pid_t, terminal: Bool, stops: OwnedDescriptor?) {
        self.pid = pid
        self.child = child
        self.terminal = terminal
        self.stops = stops
        var seconds: UInt64 = 0
        var microseconds: UInt64 = 0
        _ = maw_process_start_time(pid, &seconds, &microseconds)
        startTime = (seconds, microseconds)
    }

    /// The path that `program` names: itself if it contains the byte `/`, otherwise the first
    /// match in `MacEnvironment.path`, as `execvp` searches. A name that only matches files that
    /// are not executable fails with `EACCES`, and one that matches nothing with `ENOENT`.
    public static func resolve(_ program: String) throws(MacProgramSpawnError) -> String {
        guard !program.isEmpty else { throw MacProgramSpawnError(code: ENOENT) }
        if program.utf8.contains(UInt8(ascii: "/")) { return program }
        var denied = false
        for directory in MacEnvironment.path.split(separator: ":") {
            let candidate = "\(directory)/\(program)"
            var status = stat()
            guard stat(candidate, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
                continue
            }
            if access(candidate, X_OK) == 0 { return candidate }
            denied = true
        }
        throw MacProgramSpawnError(code: denied ? EACCES : ENOENT)
    }

    /// Starts the program. Blocks while macOS holds the spawn, as it may while a privacy
    /// question about the working directory is open, so callers run it on a thread of their own.
    public static func start(_ launch: MacProgramLaunch) throws(MacProgramSpawnError)
        -> MacProgramProcess
    {
        let path = try resolve(launch.program)
        var pid: pid_t = 0
        var monitored = maw_monitored_program(pid: 0, stops: -1)
        var stops: OwnedDescriptor?
        if launch.terminal {
            var ends: [Int32] = [-1, -1]
            let error = maw_pipe(&ends)
            guard error == 0 else { throw MacProgramSpawnError(code: error) }
            stops = OwnedDescriptor(ends[0])
            monitored.stops = ends[1]
        }
        defer { if launch.terminal { close(monitored.stops) } }
        let code = withCStrings(launch.arguments) { argv in
            withCStrings(launch.environment) { envp in
                if launch.terminal {
                    return spawnInTerminal(
                        path: path, argv: argv, envp: envp, launch, &pid, &monitored)
                }
                return maw_spawn_program(
                    path, argv, envp, launch.workingDirectory, launch.standardInput,
                    launch.standardOutput, launch.standardError, 0, &pid)
            }
        }
        guard code == 0 else { throw MacProgramSpawnError(code: code) }
        return MacProgramProcess(
            pid: launch.terminal ? monitored.pid : pid, child: pid, terminal: launch.terminal,
            stops: stops)
    }

    /// Terminal mode: `posix_spawn` cannot give a program a controlling terminal on macOS, so
    /// `maw_spawn` forks; its child resets every signal disposition and the mask, starts a
    /// session, makes `standardInput` its controlling terminal, and stays as the program's
    /// monitor.
    private static func spawnInTerminal(
        path: String, argv: UnsafePointer<UnsafeMutablePointer<CChar>?>,
        envp: UnsafePointer<UnsafeMutablePointer<CChar>?>, _ launch: MacProgramLaunch,
        _ pid: inout pid_t, _ monitored: UnsafeMutablePointer<maw_monitored_program>
    ) -> Int32 {
        path.withCString { path in
            launch.workingDirectory.withCString { directory in
                var options = maw_spawn_options()
                options.path = path
                options.argv = argv
                options.envp = envp
                options.working_directory = directory
                options.stdin_fd = launch.standardInput
                options.stdout_fd = launch.standardOutput
                options.stderr_fd = launch.standardError
                options.controlling_terminal = 1
                options.set_credentials = 0
                options.fallback_directory = nil
                options.inherited_fd = -1
                options.monitored_program = monitored
                var stage = MAW_SPAWN_STAGE_FORK
                var fallbackError: Int32 = 0
                return maw_spawn(&options, &pid, &stage, &fallbackError)
            }
        }
    }

    /// Records the pseudo-terminal's primary side, whose foreground process group receives
    /// signals in terminal mode. The process keeps a copy of its own, closed at the hang-up or
    /// the reap: the relay closes its descriptor when its stream ends, which can be before the
    /// program does, and the number could then name another program's terminal.
    public func setTerminalPrimary(_ descriptor: Int32) {
        let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        let unused = lock.withLock { () -> [Int32] in
            let previous = terminalPrimary
            terminalPrimary = reaped ? -1 : copy
            return reaped ? [previous, copy] : [previous]
        }
        for descriptor in unused where descriptor >= 0 { close(descriptor) }
    }

    /// Closes the process's copy of the primary side once the terminal's relay has ended and
    /// closed its own: the terminal hangs up, its output is dropped, and the program's writes
    /// fail, so that no exit waits for output that nothing will read. The foreground group
    /// is kept, so that `finish` still reaches it.
    public func hangUpTerminal() {
        let descriptor = lock.withLock { () -> Int32 in
            let descriptor = terminalPrimary
            if descriptor >= 0 { foregroundAtHangUp = tcgetpgrp(descriptor) }
            terminalPrimary = -1
            return descriptor
        }
        if descriptor >= 0 { close(descriptor) }
    }

    /// Sets the terminal's window size through the process's own copy of the primary side.
    public func resize(_ size: TerminalSize) {
        lock.withLock {
            if terminalPrimary >= 0 {
                _ = maw_set_window_size(terminalPrimary, size.rows, size.columns)
            }
        }
    }

    /// Waits, blocking, until the program exits, without reaping it, and calls `stopped` each
    /// time it stops. macOS's `waitid` reports a stop even without `WSTOPPED`, so each stop
    /// is taken, with a call that never reaps, before the next wait. In terminal mode the
    /// monitor tells the stops through its pipe, which a thread of its own reads: the pipe's end
    /// is not the monitor's, since a program that is just starting can hold a copy of it.
    public func waitForExit(stopped: (@Sendable () -> Void)? = nil) -> MacProgramExit {
        if let status = lock.withLock({ exitStatus }) { return status }
        if let stops, let stopped {
            let tell: @Sendable () -> Void = { Self.tellStops(from: stops, to: stopped) }
            // Without a thread, the exit comes later rather than a stop never.
            if !startDetachedThread(tell) { tell() }
        }
        var info = siginfo_t()
        while true {
            if waitid(P_PID, id_t(child), &info, WEXITED | WSTOPPED | WNOWAIT) < 0 {
                guard errno == EINTR else {
                    // ECHILD: reaped already, which only `finish` does.
                    return lock.withLock { exitStatus ?? .exited(code: 255) }
                }
                continue
            }
            guard info.si_code == CLD_STOPPED || info.si_code == CLD_CONTINUED else { break }
            var taken = siginfo_t()
            _ = waitid(P_PID, id_t(child), &taken, WSTOPPED | WCONTINUED | WNOHANG)
            if taken.si_code == CLD_STOPPED, stops == nil { stopped?() }
        }
        let status: MacProgramExit =
            info.si_code == CLD_EXITED
            ? .exited(code: info.si_status)
            : .signaled(Signal(localNumber: info.si_status), macNumber: info.si_status)
        lock.withLock { exitStatus = status }
        return status
    }

    /// Terminal mode: calls `stopped` for the stops that the monitor writes into `pipe`, until
    /// the pipe ends, and closes it.
    private static func tellStops(from pipe: OwnedDescriptor, to stopped: @Sendable () -> Void) {
        var bytes = [UInt8](repeating: 0, count: 64)
        while true {
            let count = read(pipe.rawValue, &bytes, bytes.count)
            if count > 0 {
                stopped()
            } else if count == 0 || errno != EINTR {
                break
            }
        }
        pipe.close()
    }

    /// Whether the program has exited, as far as `waitForExit` has seen.
    public var hasExited: Bool { lock.withLock { exitStatus != nil } }

    /// Sends `signal` to the program's process group, and in terminal mode to the terminal's
    /// foreground process group as well, as the agent does for exec sessions.
    public func send(_ signal: Signal) {
        for group in groups() {
            _ = killpg(group, signal.localNumber)
        }
    }

    /// The process groups that signals reach: the program's own, and in terminal mode the
    /// terminal's foreground group when it differs. None once the program has been reaped.
    private func groups() -> [pid_t] {
        // One acquisition: `finish` closes the primary side under the lock when it reaps, so
        // the descriptor is the process's own copy for as long as `tcgetpgrp` reads it.
        let read = lock.withLock { () -> (group: pid_t, recorded: Bool)? in
            guard !reaped else { return nil }
            return terminalPrimary >= 0
                ? (tcgetpgrp(terminalPrimary), false) : (foregroundAtHangUp, true)
        }
        guard let read else { return [] }
        // The monitor, `child`, leads the program's session.
        let foreground =
            read.recorded ? Self.foregroundGroup(read.group, inSession: child) : read.group
        return foreground > 0 && foreground != pid ? [pid, foreground] : [pid]
    }

    /// `recorded`, the foreground group read at the hang-up, while one of its members is still
    /// in the session that `session` leads; 0 otherwise. A live `tcgetpgrp` names no group once
    /// it has ended, but the record could name one whose ID another process took since.
    static func foregroundGroup(_ recorded: pid_t, inSession session: pid_t) -> pid_t {
        guard recorded > 0, let members = members(ofGroup: recorded) else { return 0 }
        return members.contains { getsid($0) == session } ? recorded : 0
    }

    /// How long `finish` waits for the monitor once it has ended the program.
    static let monitorLimit = Duration.seconds(2)

    /// Ends the program, what remains of its process group, and the job in its terminal's
    /// foreground: SIGHUP, then SIGKILL after `grace` to the groups that have not ended by then
    /// (`GroupsToEnd`); then reaps the program. Returns once it has been reaped. Safe to call
    /// more than once; later calls wait for the first. `programGuard` knows the job meanwhile.
    public func finish(
        grace: Duration = .seconds(2), programGuard: MacProgramGuardLink? = nil
    ) async {
        if lock.withLock({ reaped }) { return }
        var left = GroupsToEnd(groups: groups())
        left.look()
        if hasExited, groupMembers()?.isEmpty == true {
            left = GroupsToEnd(groups: [])
        }
        // The daemon may exit during the wait, as after a machine's stop: the guard, which knows
        // the program only, then ends the job. It is told before the job can end at SIGHUP.
        var recordedJob: pid_t?
        if let programGuard, let job = left.groups.first(where: { $0 != pid }) {
            let isRecorded = await runOnDedicatedThread { [child] () -> Bool in
                programGuard.add(leaderOf: job, inSession: child)
            }
            if isRecorded { recordedJob = job }
            left.look()
        }
        left.signal(SIGHUP)
        if !left.groups.isEmpty {
            let deadline = ContinuousClock.now + grace
            while ContinuousClock.now < deadline {
                left.look()
                if hasExited, left.groups.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            left.look()
            left.signal(SIGKILL)
        }
        if let programGuard, let recordedJob {
            await runOnDedicatedThread { programGuard.remove(recordedJob) }
        }
        // The monitor now ends as the program did, unless another process has stopped it, or the
        // program may not be signaled, as one that runs as root: only the monitor's end, which
        // hangs up the terminal, reaches it.
        let last = Task {
            try await Task.sleep(for: Self.monitorLimit)
            lock.withLock { if child != pid, !reaped { kill(child, SIGKILL) } }
        }
        _ = await runOnDedicatedThread { () -> MacProgramExit in self.waitForExit() }
        last.cancel()
        lock.withLock {
            guard !reaped else { return }
            reaped = true
            // The program has exited (`waitForExit` above), so the reap never waits: WNOHANG
            // keeps it from blocking a thread of the cooperative pool in any case.
            var status: Int32 = 0
            while waitpid(child, &status, WNOHANG) < 0 && errno == EINTR {}
            if terminalPrimary >= 0 {
                close(terminalPrimary)
                terminalPrimary = -1
            }
        }
    }

    /// The processes other than the program itself in its process group that have not exited,
    /// or `nil` if they cannot be listed, which `finish` does not take for an empty group.
    func groupMembers() -> [pid_t]? {
        Self.members(ofGroup: pid)?.filter { $0 != pid }
    }

    /// The processes in process group `group` that have not exited, or `nil` if `sysctl` fails.
    static func members(ofGroup group: pid_t) -> [pid_t]? {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PGRP, group]
        var size = 0
        guard sysctl(&name, 4, nil, &size, nil, 0) == 0 else { return nil }
        guard size > 0 else { return [] }
        var processes = [kinfo_proc](
            repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 4)
        size = processes.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, 4, &processes, &size, nil, 0) == 0 else { return nil }
        let count = size / MemoryLayout<kinfo_proc>.stride
        return processes.prefix(count).compactMap { process in
            process.kp_proc.p_stat != SZOMB ? process.kp_proc.p_pid : nil
        }
    }
}

/// The process groups that the daemon or the guard ends, each for as long as every look has found
/// a member in it. An empty group's ID is free, as the program's is in terminal mode once the
/// monitor has reaped it, and another program can take it: a group that was empty once gets no
/// further signal, whatever a later look would find.
struct GroupsToEnd {
    private(set) var groups: [pid_t]

    /// Drops the groups that are empty now. One whose members cannot be listed stays, so that the
    /// signals still reach what may remain of it. `members` is the kernel's list, or a test's.
    mutating func look(members: (pid_t) -> [pid_t]? = MacProgramProcess.members(ofGroup:)) {
        groups.removeAll { members($0)?.isEmpty == true }
    }

    func signal(_ signal: Int32) {
        for group in groups { _ = killpg(group, signal) }
    }
}

/// Calls `body` with a NULL-terminated array of C strings.
func withCStrings<Result>(
    _ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> Result
) -> Result {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for pointer in pointers { free(pointer) } }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}
