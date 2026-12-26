import CMawSystem
import Darwin
import MawProtocol

/// The guard that ends the daemon's Mac programs when the daemon exits in any way, a crash
/// included (docs/decisions/0025-mac-commands.md, decision 12).
///
/// The daemon starts `mawd guard-mac-programs` before its first Mac program, in a session of
/// its own, with a pipe as its standard input and `/dev/null` as its standard output and
/// error, and no other descriptor. It writes a line to the pipe for each program or monitor started
/// (`add <pid> <seconds> <microseconds>`, its start time) and each that has been
/// reaped (`remove <pid>`), and likewise for the processes of a program's job while the daemon waits
/// for that job to end. When the pipe reaches its end, because the daemon exited, the guard
/// sends SIGHUP to the process group of each recorded program whose start time still matches,
/// waits up to `grace`, sends SIGKILL to the groups that have not ended by then, and exits.
public enum MacProgramGuard {
    /// The `mawd` subcommand that runs the guard.
    public static let subcommand = "guard-mac-programs"

    struct Record: Equatable {
        var seconds: UInt64
        var microseconds: UInt64
    }

    /// Runs the guard on `input` until it ends, then ends the recorded programs. Returns the
    /// number of process groups that it signaled.
    @discardableResult
    public static func run(input: Int32, grace: Duration = .seconds(2)) -> Int {
        // SIGTERM from launchd's end of the daemon's job, SIGINT from a terminal, and SIGHUP
        // must not end the guard before it has done its work.
        for signal in [SIGTERM, SIGINT, SIGHUP, SIGPIPE] {
            Darwin.signal(signal, SIG_IGN)
        }
        var records: [pid_t: Record] = [:]
        var pending: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            pending.append(contentsOf: buffer[0..<count])
            while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                apply(String(decoding: pending[..<newline], as: UTF8.self), to: &records)
                pending.removeSubrange(...newline)
            }
        }
        return end(records, grace: grace)
    }

    static func apply(_ line: String, to records: inout [pid_t: Record]) {
        let fields = line.split(separator: " ")
        switch (fields.first, fields.count) {
        case ("add", 4):
            guard let pid = pid_t(fields[1]), pid > 1, let seconds = UInt64(fields[2]),
                let microseconds = UInt64(fields[3])
            else { return }
            records[pid] = Record(seconds: seconds, microseconds: microseconds)
        case ("remove", 2):
            if let pid = pid_t(fields[1]) { records[pid] = nil }
        default:
            return
        }
    }

    /// Ends every recorded program whose start time still matches, so that a process ID that
    /// another program has taken since is never signaled. A job ends with any of its processes.
    static func end(_ records: [pid_t: Record], grace: Duration) -> Int {
        let recorded = records.compactMap { pid, record -> pid_t? in
            var seconds: UInt64 = 0
            var microseconds: UInt64 = 0
            guard maw_process_start_time(pid, &seconds, &microseconds) == 0,
                seconds == record.seconds, microseconds == record.microseconds
            else { return nil }
            let group = getpgid(pid)  // Fails for one that has exited and is not reaped yet.
            return group > 0 ? group : pid
        }
        let groups = Set(recorded)
        guard !groups.isEmpty else { return 0 }
        var left = GroupsToEnd(groups: Array(groups))
        left.signal(SIGHUP)
        let deadline = ContinuousClock.now + grace
        while ContinuousClock.now < deadline {
            left.look()
            if left.groups.isEmpty { return groups.count }
            usleep(50_000)
        }
        left.look()
        left.signal(SIGKILL)
        return groups.count
    }
}

/// The daemon's side of the guard: starts it when first needed and again if it ends, and
/// tells it about every Mac program.
public final class MacProgramGuardLink: @unchecked Sendable {
    /// Starts the guard and returns the write end of its pipe, or `nil` if it cannot start.
    public typealias Launcher = @Sendable () -> OwnedDescriptor?

    private let lock = ConditionLock()
    private let launch: Launcher
    private var pipe: OwnedDescriptor?
    private var records: [pid_t: MacProgramGuard.Record] = [:]

    public init(launch: @escaping Launcher) {
        self.launch = launch
    }

    /// Starts `executable` with `MacProgramGuard.subcommand`, in a session of its own, with
    /// only a pipe and `/dev/null` as its descriptors.
    public static func launcher(executable: String) -> Launcher {
        { () -> OwnedDescriptor? in
            var ends: [Int32] = [-1, -1]
            guard maw_pipe(&ends) == 0 else { return nil }
            let reader = OwnedDescriptor(ends[0])
            let writer = OwnedDescriptor(ends[1])
            let null = open("/dev/null", O_RDWR | O_CLOEXEC)
            guard null >= 0 else { return nil }
            defer { Darwin.close(null) }
            var pid: pid_t = 0
            let code = withCStrings([executable, MacProgramGuard.subcommand]) { argv in
                withCStrings([]) { envp in
                    maw_spawn_program(
                        executable, argv, envp, nil, reader.rawValue, null, null, 1, &pid)
                }
            }
            reader.close()
            guard code == 0 else { return nil }
            _ = maw_suppress_sigpipe(writer.rawValue)
            // The guard is not the daemon's child to wait for: it outlives the daemon by design.
            // Reap it on a thread when it ends while the daemon runs.
            let child = pid
            _ = startDetachedThread {
                var status: Int32 = 0
                while waitpid(child, &status, 0) < 0 && errno == EINTR {}
            }
            return writer
        }
    }

    /// Records a program that has started, and its monitor. Returns false if the guard could not
    /// be started, in which case the caller must not start more programs.
    @discardableResult
    public func add(_ process: MacProgramProcess) -> Bool {
        lock.withLock {
            Set([process.pid, process.child]).allSatisfy { pid in
                var (seconds, microseconds) = process.startTime
                if pid != process.pid { _ = maw_process_start_time(pid, &seconds, &microseconds) }
                return record(pid, seconds, microseconds)
            }
        }
    }

    /// Records the processes of `group`, a job in the session that `session` leads, until
    /// `remove`, and returns them: the job's leader may end before the others. The start time is
    /// read first, so that it is never that of a process that took the ID of one in the session.
    func add(membersOf group: pid_t, inSession session: pid_t) -> [pid_t] {
        (MacProgramProcess.members(ofGroup: group) ?? [group]).filter { member in
            var seconds: UInt64 = 0
            var microseconds: UInt64 = 0
            guard maw_process_start_time(member, &seconds, &microseconds) == 0,
                getsid(member) == session
            else { return false }
            _ = lock.withLock { record(member, seconds, microseconds) }
            return true
        }
    }

    /// Under `lock`.
    private func record(_ pid: pid_t, _ seconds: UInt64, _ microseconds: UInt64) -> Bool {
        records[pid] = MacProgramGuard.Record(seconds: seconds, microseconds: microseconds)
        return send("add \(pid) \(seconds) \(microseconds)\n")
    }

    /// Records a program that has been reaped, or a job whose wait is over.
    public func remove(_ pid: pid_t) {
        lock.withLock {
            records[pid] = nil
            _ = send("remove \(pid)\n")
        }
    }

    /// Closes the pipe, which makes the guard end every recorded program, as the daemon's exit
    /// does.
    public func close() {
        lock.withLock {
            pipe?.close()
            pipe = nil
        }
    }

    /// Makes sure that the guard runs, before the first program starts.
    public func ensureRunning() -> Bool {
        lock.withLock { connect() }
    }

    /// Sends `line`, starting the guard again with every record if the old one has ended.
    /// Under `lock`.
    private func send(_ line: String) -> Bool {
        guard connect() else { return false }
        if (try? writeAll(Array(line.utf8), to: pipe!.rawValue)) != nil { return true }
        pipe?.close()
        pipe = nil
        guard connect() else { return false }
        return (try? writeAll(Array(line.utf8), to: pipe!.rawValue)) != nil
    }

    /// Starts the guard if none runs, and gives it every record. Under `lock`.
    private func connect() -> Bool {
        if pipe != nil { return true }
        guard let started = launch() else { return false }
        let lines = records.map { "add \($0.key) \($0.value.seconds) \($0.value.microseconds)\n" }
        do {
            for line in lines { try writeAll(Array(line.utf8), to: started.rawValue) }
        } catch {
            started.close()
            return false
        }
        pipe = started
        return true
    }
}
