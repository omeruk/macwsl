import Darwin
import Foundation
import MawProtocol
import Testing

/// A terminal's last output reaches Linux even when the daemon reads it late. macOS discards
/// what a pseudo-terminal still holds 0.6 s after its last close; the guest cannot hold the
/// daemon's relay back that long by itself, so the test stops the test daemon's process.
extension InteropIntegrationTests {
    /// `mac /bin/cat <FIFO>` in terminal mode: once a first line has arrived, the test stops
    /// the test daemon, writes the last line into the FIFO, waits for `cat`'s exit, and
    /// continues the daemon. The last line must arrive, and `mac` ends with 0.
    @Test func keepsATerminalsLastOutputThatTheDaemonReadsLate() async throws {
        try await maw.withMacDirectory { mac, _ in
            let name = "fifo-\(UUID().uuidString)"
            let fifo = mac.appending(path: name).path(percentEncoded: false)
            try #require(mkfifo(fifo, 0o600) == 0, "mkfifo failed with errno \(errno)")
            // Started in the run's directory, which is the shell's there too; wide, so that
            // bash does not wrap the command line.
            let session = try await maw.inDirectory(mac.path(percentEncoded: false)) {
                try maw.interactive(["-d", maw.distribution], columns: 300)
            }
            let host = maw.hostname(of: maw.distribution)
            try #require(await session.waitForPrompt(user: maw.user, host: host))
            // Before the Mac program starts: its monitor is a fork of the daemon, with the same
            // arguments, until the program ends.
            let daemon = try Self.testDaemon(label: maw.label)
            session.type("mac /bin/cat \(name); echo \"status-$?-end\"\r")
            // `cat` opens the FIFO for reading, which ends the test's open for writing.
            let writer = try #require(
                await Self.openForWriting(fifo, within: .seconds(60)),
                "cat did not open the FIFO: \(session.output)")
            var writerIsOpen = true
            defer { if writerIsOpen { close(writer) } }
            let cat = try Self.onlyProcess(matching: "cat \(name)$")
            // The daemon starts its relays only after it has closed the descriptors that it opened
            // for the program's start, so a line that arrives shows that none of them is left;
            // the daemon's copy of the terminal, which the fix adds, is kept on purpose.
            let first = Array("first line\n".utf8)
            #expect(write(writer, first, first.count) == first.count)
            try #require(
                await session.waitForOutput(containing: "first line"), "\(session.output)")
            try Self.requireTestDaemon(daemon, label: maw.label)
            try #require(kill(daemon, SIGSTOP) == 0)
            var stopped = true
            // A path that leaves the daemon stopped continues it, once it is still the test
            // daemon; the script's cleanup continues it otherwise.
            defer {
                if stopped, (try? Self.requireTestDaemon(daemon, label: maw.label)) != nil {
                    kill(daemon, SIGCONT)
                }
            }
            let line = Array("last line\n".utf8)
            #expect(write(writer, line, line.count) == line.count)
            close(writer)
            writerIsOpen = false
            // Before the fix, cat exits once macOS has discarded the line, about 0.6 s later;
            // with it, at once, and the line stays in the terminal until the daemon reads it.
            #expect(
                await runOnDedicatedThread { Self.waitForExit(of: cat, within: .seconds(10)) },
                "cat did not exit")
            #expect(kill(daemon, SIGCONT) == 0)
            stopped = false
            #expect(
                await session.waitForOutput(containing: "-end", count: 2),
                "\(session.output)")
            #expect(session.output.contains("last line"), "\(session.output)")
            #expect(session.output.contains("status-0-end"), "\(session.output)")
            session.type("exit\r")
            _ = await session.waitForExit(timeout: .seconds(30))
        }
    }

    /// Opens `path`, a FIFO, for writing, once a reader has opened it, or returns `nil` after
    /// `limit`; then it opens the FIFO for reading itself, so that the waiting thread ends.
    static func openForWriting(_ path: String, within limit: Duration) async -> Int32? {
        await runOnDedicatedThread { () -> Int32? in
            // Sendable: `descriptor` is written once, before `opened` is signaled, and read
            // only after the wait for that signal.
            final class Opening: @unchecked Sendable {
                var descriptor: Int32 = -1
                let opened = DispatchSemaphore(value: 0)
            }
            let opening = Opening()
            guard
                startDetachedThread({
                    opening.descriptor = open(path, O_WRONLY | O_CLOEXEC)
                    opening.opened.signal()
                })
            else { return nil }
            let seconds = DispatchTimeInterval.seconds(Int(limit.components.seconds))
            if opening.opened.wait(timeout: .now() + seconds) == .success {
                return opening.descriptor >= 0 ? opening.descriptor : nil
            }
            let release = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            // If the release fails too, the thread stays in its open; the test fails anyway.
            if opening.opened.wait(timeout: .now() + .seconds(5)) == .success,
                opening.descriptor >= 0
            {
                close(opening.descriptor)
            }
            if release >= 0 { close(release) }
            return nil
        }
    }

    /// The process ID of the one process whose arguments match `pattern` (`pgrep -f`).
    static func onlyProcess(matching pattern: String) throws -> pid_t {
        let found = try processes(matching: pattern)
        try #require(found.count == 1, "\(found.count) processes match \(pattern)")
        return found[0]
    }

    /// The test daemon's process: `mawd serve --label <label>`, the one process with those
    /// arguments while no Mac program runs. The owner's daemon, dev.maw.mawd, runs without
    /// `--label`, and `mawd install` or `uninstall` with the label is not `serve`.
    static func testDaemon(label: String) throws -> pid_t {
        try #require(label != "dev.maw.mawd" && label.hasPrefix("dev.maw.mawd."))
        let escaped = label.replacingOccurrences(of: ".", with: "[.]")
        // launchd's children only: a Mac program's monitor, a fork of the daemon, matches too.
        let found = try run(
            "/usr/bin/pgrep", ["-P", "1", "-f", "--", " serve --label \(escaped)( |$)"]
        )
        .split(separator: "\n").compactMap { pid_t($0) }
        try #require(found.count == 1, "\(found.count) test daemons run")
        let daemon = found[0]
        try requireTestDaemon(daemon, label: label)
        return daemon
    }

    /// Requires that `pid` still runs `serve --label <label>` and that launchd started it.
    static func requireTestDaemon(_ pid: pid_t, label: String) throws {
        let row = try run("/bin/ps", ["-o", "ppid=,args=", "-p", String(pid)])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(
            row.hasPrefix("1 ") && row.contains(" serve --label \(label)"),
            "pid \(pid) is \(row)")
    }

    static func processes(matching pattern: String) throws -> [pid_t] {
        try run("/usr/bin/pgrep", ["-f", "--", pattern])
            .split(separator: "\n").compactMap { pid_t($0) }
    }

    /// Runs `executable` with `arguments` and returns its standard output.
    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Waits until `pid`, which need not be this process's child, has exited, at most `limit`.
    static func waitForExit(of pid: pid_t, within limit: Duration) -> Bool {
        let queue = kqueue()
        defer { close(queue) }
        var change = kevent(
            ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: NOTE_EXIT, data: 0, udata: nil)
        // Registered alone, so that a failure is an error of the call: ESRCH for a process that
        // has already exited, which counts as its exit, and any other error as no exit.
        if kevent(queue, &change, 1, nil, 0, nil) < 0 { return errno == ESRCH }
        var event = kevent()
        var timeout = timespec(
            tv_sec: Int(limit.components.seconds),
            tv_nsec: Int(limit.components.attoseconds / 1_000_000_000))
        var ready: Int32
        repeat {
            ready = kevent(queue, nil, 0, &event, 1, &timeout)
        } while ready < 0 && errno == EINTR
        return ready > 0 && event.flags & UInt16(EV_ERROR) == 0
    }
}
