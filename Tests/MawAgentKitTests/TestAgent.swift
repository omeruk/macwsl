import CMawSystem
import Foundation
import MawAgentKit
import MawCore
import MawProtocol
import Testing

/// The deadline of each step of a scripted side on a thread of its own, the agent's and its
/// client's timeouts in `TestAgent`, and the reply timeout of any other client that talks to a
/// scripted side. It is only a bound, so that a side whose counterpart stops
/// leaves no thread behind; it is longer than any stall of the cooperative pool, during which
/// its clock runs on while the side under test, which needs the pool, cannot answer
/// (docs/known-limitations.md).
let peerDeadline = Duration.seconds(60)

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The agent's server code, reached by the agent client through socket pairs: everything but
/// the vsock transport.
final class TestAgent: Sendable {
    let server: AgentServer
    let powerOffRequests = Counter()

    /// `dialBack` opens the connection that a `dialBack` request asks for; by default the
    /// dial fails, as it does without a host. `processDirectory` stands in for `/proc`, which
    /// macOS does not have.
    init(
        maximumConnections: Int = 64, system: GuestSystem = .testing(),
        processDirectory: String = "/nonexistent/proc",
        settings: BootSettings = BootSettings(), clock: GuestClock = GuestClock(),
        readiness: StopReadiness = .live,
        dialBack: @escaping @Sendable () throws(DialBackError) -> OwnedDescriptor = {
            () throws(DialBackError) -> OwnedDescriptor in
            throw .connectFailed(SystemError("connect", code: ECONNREFUSED))
        }
    ) {
        let requests = powerOffRequests
        server = AgentServer(
            configuration: AgentConfiguration(
                maximumConnections: maximumConnections, requestTimeout: peerDeadline,
                system: system, dialBack: dialBack, processDirectory: processDirectory,
                settings: settings, clock: clock, readiness: readiness
            ) {
                requests.increment()
            })
    }

    var client: GuestAgentClient {
        GuestAgentClient(replyTimeout: peerDeadline) { [self] () throws(MawError) in
            try connect()
        }
    }

    /// Opens a connection that the server serves on a thread of its own.
    func connect() throws(MawError) -> OwnedDescriptor {
        var fds: [Int32] = [-1, -1]
        let error = maw_socketpair(&fds)
        guard error == 0 else {
            throw .guestAgentUnavailable(reason: "socketpair failed with errno \(error)")
        }
        server.serveOnNewThread(OwnedDescriptor(fds[1]))
        return OwnedDescriptor(fds[0])
    }
}

/// Output from a guest process, kept per stream.
final class Output: @unchecked Sendable {
    private let lock = ConditionLock()
    private var stdout: [UInt8] = []
    private var stderr: [UInt8] = []

    var handler: GuestAgentClient.OutputHandler {
        { [self] stream, bytes in
            lock.withLock {
                switch stream {
                case .stdout: stdout.append(contentsOf: bytes)
                case .stderr: stderr.append(contentsOf: bytes)
                }
            }
        }
    }

    var standardOutput: String { lock.withLock { String(decoding: stdout, as: UTF8.self) } }
    var standardError: String { lock.withLock { String(decoding: stderr, as: UTF8.self) } }
    var standardOutputBytes: [UInt8] { lock.withLock { stdout } }

    /// Waits until standard output contains `text`. Returns whether it did.
    ///
    /// Without `timeout`, it waits for at most 500 sleeps of 20 ms, counted instead of read from
    /// a clock: a stall of the cooperative pool delays the sleeps as much as the output, so it
    /// cannot use the wait up (docs/known-limitations.md). With `timeout`, it waits for that much
    /// real time, for the tests of the latency group, which assert it and run one at a time.
    func waitForOutput(containing text: String, timeout: Duration? = nil) async -> Bool {
        if let timeout {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if standardOutput.contains(text) {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return standardOutput.contains(text)
        }
        for _ in 0..<500 {
            if standardOutput.contains(text) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return standardOutput.contains(text)
    }
}

/// An output handler that blocks until `release()`, as a write to a standard output that
/// nobody reads does, and discards what it receives.
final class UnreadOutput: @unchecked Sendable {
    private let lock = ConditionLock()
    private var entered = false
    private var released = false

    var handler: GuestAgentClient.OutputHandler {
        { [self] _, _ in
            lock.withLock {
                entered = true
                while !released {
                    lock.wait()
                }
            }
        }
    }

    /// Waits until the handler has received output and blocked, for at most 1,000 sleeps of
    /// 10 ms, counted instead of read from a clock (`TestAgent.waitForOutput`). Returns whether
    /// it did.
    func waitUntilBlocked() async -> Bool {
        for _ in 0..<1_000 {
            if lock.withLock({ entered }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return lock.withLock { entered }
    }

    func release() {
        lock.withLock {
            released = true
            lock.broadcast()
        }
    }
}

/// Writes lines of `y` to a process's standard input on a thread of its own, as `yes` does,
/// until the process ends.
final class InputFlood: @unchecked Sendable {
    private let lock = ConditionLock()
    private var written = 0

    init(_ process: GuestProcess) {
        startDetachedThread { [self] in
            let chunk = [UInt8](repeating: 0, count: 32 << 10).enumerated().map {
                $0.offset % 2 == 0 ? UInt8(ascii: "y") : UInt8(ascii: "\n")
            }
            while process.write(chunk) {
                lock.withLock { written += chunk.count }
            }
        }
    }

    /// Waits until the writer has been blocked for 300 ms, and returns the bytes it queued.
    func waitUntilBlocked() async -> Int {
        var last = -1
        while true {
            let current = lock.withLock { written }
            if current == last {
                return current
            }
            last = current
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}

/// The process's exit status, or `nil` if it has not ended within `timeout`. A task group
/// would wait for `waitForExit`, which does not end on cancellation.
func exitStatus(of process: GuestProcess, within timeout: Duration) async
    -> MawProtocol.ExitStatus?
{
    let settled = OnceFlag()
    return await withCheckedContinuation { continuation in
        Task.detached {
            let status = try? await process.waitForExit()
            if settled.set() { continuation.resume(returning: status) }
        }
        Task.detached {
            try? await Task.sleep(for: timeout)
            if settled.set() { continuation.resume(returning: nil) }
        }
    }
}

/// A duration that no delay within a run reaches: an hour, twice the 30-minute limit of CI's job
/// (.github/workflows/ci.yml). With `sleep 30` and `sleep 100`, a test that the load on CI delayed
/// for longer could see its process end by itself, before the test's signal or check.
let lastingSleep = ["sleep", "3600"]

/// Sends `signal` and waits for the process's exit. A status of the test's own signal is taken
/// however late it arrives. Past `limit`, SIGKILL follows on the same connection, behind the
/// test's signal, and if it is SIGKILL that ended the process, the test fails with that reason.
/// Past twice the limit, as when the agent itself hangs, the wait gives up and returns nil, so
/// that no test waits for good, and hangs up on the session, so that the agent ends the process;
/// twice the default limit is within the suites' two minutes. An error from the wait is recorded
/// as such, and nil returned.
func exitStatus(
    of process: GuestProcess, afterSending signal: Signal,
    killingAfter limit: Duration = .seconds(40),
    sourceLocation: SourceLocation = #_sourceLocation
) async -> MawProtocol.ExitStatus? {
    process.send(signal)
    let fired = Counter()
    let watchdog = Task {
        try await Task.sleep(for: limit)
        fired.increment()
        process.send(.kill)
    }
    defer { watchdog.cancel() }
    let settled = OnceFlag()
    let timers = TaskHolder()
    let outcome: Result<MawProtocol.ExitStatus, any Error>? = await withCheckedContinuation {
        continuation in
        Task.detached {
            let result: Result<MawProtocol.ExitStatus, any Error>
            do { result = .success(try await process.waitForExit()) } catch {
                result = .failure(error)
            }
            if settled.set() { continuation.resume(returning: result) }
        }
        timers.hold(
            Task.detached {
                try? await Task.sleep(for: limit * 2)
                if settled.set() { continuation.resume(returning: nil) }
            })
    }
    watchdog.cancel()
    timers.cancelAll()
    let status: MawProtocol.ExitStatus
    switch outcome {
    case .success(let exit): status = exit
    case .failure(let error):
        Issue.record(
            error, "the wait for the process's exit failed", sourceLocation: sourceLocation)
        return nil
    case nil:
        Issue.record(
            "the process did not end within \(limit * 2) of the test's signal",
            sourceLocation: sourceLocation)
        process.hangUp()
        return nil
    }
    if fired.value > 0, signal != .kill,
        status == .signaled(signal: Signal.kill.linuxNumber)
    {
        Issue.record(
            "the process did not end within \(limit) of the test's signal; SIGKILL ended it",
            sourceLocation: sourceLocation)
    }
    return status
}

/// Sends SIGKILL to the processes that `pattern` matches, for a test that started them in the
/// background, where neither the test nor the agent holds them. It waits at most five seconds for
/// `pkill`, and reaps nothing.
func killProcesses(matching pattern: String) {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/pkill")
    process.arguments = ["-KILL", "-f", pattern]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return }
    let deadline = ContinuousClock.now + .seconds(5)
    while process.isRunning, ContinuousClock.now < deadline { usleep(10_000) }
    if process.isRunning { process.terminate() }
}

/// Tasks to cancel once a wait has settled.
final class TaskHolder: @unchecked Sendable {
    private let lock = ConditionLock()
    private var tasks: [Task<Void, Never>] = []

    func hold(_ task: Task<Void, Never>) { lock.withLock { tasks.append(task) } }
    func cancelAll() {
        for task in lock.withLock({ tasks }) { task.cancel() }
    }
}

/// True for the first caller of `set` only.
final class OnceFlag: @unchecked Sendable {
    private let lock = ConditionLock()
    private var isSet = false

    func set() -> Bool {
        lock.withLock {
            defer { isSet = true }
            return !isSet
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = ConditionLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var value: Int { lock.withLock { count } }
}

extension GuestSystem {
    /// A guest whose files are `files`, by path. By default its only account is root, which is
    /// the user running the tests, so that sessions need no switch of identity; its home is
    /// /tmp.
    static func testing(
        files: [String: String] = [:], directories: Set<String> = ["/tmp"],
        executables: Set<String> = [], locales: [String] = ["C.utf8"],
        initSystem: InitSystem = .busybox
    ) -> GuestSystem {
        let uid = getuid()
        let gid = getgid()
        var files = files
        if files["/etc/passwd"] == nil {
            files["/etc/passwd"] = "root:x:\(uid):\(gid):root:/tmp:/bin/sh\n"
        }
        if files["/etc/group"] == nil {
            files["/etc/group"] = "root:x:\(gid):\n"
        }
        let fixedFiles = files
        return GuestSystem(
            readFile: { fixedFiles[$0] },
            isDirectory: { directories.contains($0) },
            isExecutable: { executables.contains($0) },
            exists: { fixedFiles[$0] != nil || directories.contains($0) },
            availableLocales: { locales },
            initSystem: { initSystem },
            currentUserID: UInt32(uid))
    }
}
