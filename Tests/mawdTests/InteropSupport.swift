import Darwin
import Foundation
import Testing

/// Helpers for the tests of Mac programs from Linux (docs/decisions/0025-mac-commands.md).
/// The Mac programs that the tests start are only those that phase 09's Part 1 named, and
/// `/bin/stty size` and `/usr/bin/false`, which the owner added for pull request A.
extension MawIntegration {
    /// A token of digits only, unique to this run, that a test puts in a Mac program's
    /// arguments so that it can find the program on the Mac: `/bin/sleep` accepts it as
    /// `600.<token>` seconds.
    static func runToken() -> String {
        "\(Int(Date().timeIntervalSince1970))\(UInt32.random(in: 100_000...999_999))"
    }

    /// The Mac processes of `executable` whose argument vector contains `token`, from the
    /// kernel's process table (`KERN_PROCARGS2`). It starts no program. Only `executable`
    /// counts: the `maw` that started the guest's command carries the token too.
    static func macProcesses(containing token: String, executable: String = "/bin/sleep")
        -> [pid_t]
    {
        processIDs().filter { pid in
            guard pid > 0, pid != getpid() else { return false }
            var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 0 else { return false }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0 else { return false }
            // argc, then the executable's path, NUL-terminated, then the arguments.
            let text = buffer.prefix(size).dropFirst(MemoryLayout<Int32>.size)
            let path = String(decoding: text.prefix { $0 != 0 }, as: UTF8.self)
            return path == executable
                && String(decoding: text.map { $0 == 0 ? 0x20 : $0 }, as: UTF8.self).contains(token)
        }
    }

    /// The Mac processes of `executable` that have `argument` as one of their arguments, exactly,
    /// from the kernel's process table (`KERN_PROCARGS2`). It starts no program.
    static func macProcesses(withArgument argument: String, executable: String = "/bin/sleep")
        -> [pid_t]
    {
        processIDs().filter { pid in
            guard pid > 0, pid != getpid() else { return false }
            var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 0 else { return false }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0,
                size > MemoryLayout<Int32>.size
            else { return false }
            let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
            // argc, then the executable's path, NUL-terminated and padded with NULs, then the
            // arguments, each NUL-terminated, then the environment. An empty argument would be
            // skipped here; the tests pass none.
            let fields = buffer.prefix(size).dropFirst(MemoryLayout<Int32>.size).split(
                separator: 0)
            guard let path = fields.first, String(decoding: path, as: UTF8.self) == executable
            else { return false }
            return fields.dropFirst().prefix(max(argc, 0)).dropFirst().contains {
                String(decoding: $0, as: UTF8.self) == argument
            }
        }
    }

    /// Every process ID in the kernel's process table.
    private static func processIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let listed = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard listed > 0 else { return [] }
        return Array(pids.prefix(Int(listed)))
    }

    /// Waits until a Mac process with `token` exists, or `timeout` has passed.
    func waitForMacProcess(_ token: String, timeout: Duration = .seconds(30)) async -> Bool {
        await eventually(within: timeout) { !Self.macProcesses(containing: token).isEmpty }
    }

    /// Waits until no Mac process with `token` exists, or `timeout` has passed; kills any that
    /// remain, so that no test leaves one behind, and returns whether none remained.
    func macProcessesEnd(_ token: String, within timeout: Duration = .seconds(3)) async -> Bool {
        let ended = await eventually(within: timeout) {
            Self.macProcesses(containing: token).isEmpty
        }
        for pid in Self.macProcesses(containing: token) { kill(pid, SIGKILL) }
        return ended
    }

    /// `maw -d <distribution> -e sh -c <script>`, as the default user or root.
    func guestShell(
        _ script: String, root: Bool = false, in distribution: String? = nil,
        standardInput: Data? = nil, timeout: Duration = .seconds(120)
    ) async throws -> DebugBootProcess.Result {
        try await run(
            ["-d", distribution ?? self.distribution] + (root ? ["-u", "root"] : [])
                + ["-e", "sh", "-c", script], standardInput: standardInput, timeout: timeout)
    }

    /// Runs `body` with Mac programs switched off for `distribution`, and on again afterwards,
    /// also when `body` throws.
    func withInteropOff(
        _ distribution: String? = nil, _ body: () async throws -> Void
    ) async throws {
        let name = distribution ?? self.distribution
        let off = try await run(["--manage", name, "--set-interop", "false"])
        try #require(off.status == 0, "\(off.standardError)")
        do {
            try await body()
        } catch {
            _ = try? await run(["--manage", name, "--set-interop", "true"])
            throw error
        }
        let on = try await run(["--manage", name, "--set-interop", "true"])
        #expect(on.status == 0, "\(on.standardError)")
    }

    /// The times, in milliseconds, of `count` runs of `command` typed into an interactive guest
    /// shell, as a user types it: its standard input and output are the session's terminal, so
    /// a Mac program runs in terminal mode. Each run is timed in the guest, from before its
    /// start to its exit status, after 3 runs to warm up.
    func terminalTimes(of command: String, count: Int) async throws -> [Double] {
        let session = try interactive(["-d", distribution])
        try #require(await session.waitForPrompt(user: user, host: hostname(of: distribution)))
        // The end and failure markers are computed, so that the echo of the typed line does not
        // contain them. A command that fails at once would pass for a fast one.
        session.type(
            "for i in 1 2 3; do \(command); done; for i in $(seq \(count)); do s=$(date +%s%N);"
                + " \(command) || echo \"timed-failed-$((40 + 2))\"; e=$(date +%s%N);"
                + " echo \"t $(( (e - s) / 1000 ))\"; done;"
                + " echo \"timed-$((\(count) + 1))-end\"\r")
        try #require(
            await session.waitForOutput(
                containing: "timed-\(count + 1)-end", timeout: .seconds(120)),
            "\(session.output)")
        try #require(!session.output.contains("timed-failed-42"), "\(session.output)")
        let times = Self.timedLines(session.output)
        try #require(times.count == count, "\(session.output)")
        session.type("exit\r")
        _ = await session.waitForExit(timeout: .seconds(30))
        return times
    }

    /// The times, in milliseconds, of the lines `t <microseconds>` in `output`. A terminal ends
    /// its lines with CR LF, which Swift reads as one `Character`, so lines are split on
    /// `isNewline`, not on CR and LF one at a time.
    static func timedLines(_ output: String) -> [Double] {
        output.split(whereSeparator: \.isNewline).compactMap { line -> Double? in
            line.hasPrefix("t ") ? Double(line.dropFirst(2)).map { $0 / 1000 } : nil
        }
    }
}
