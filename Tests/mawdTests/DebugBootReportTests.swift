import Darwin
import Foundation
import MawCore
import Testing

@testable import MawVirtualization
@testable import mawd

/// The order of debug-boot's report and the guest's output on one terminal. No virtual machine
/// starts: the tests write what a guest would write into the machine's console, and end the
/// session through `finish`. They do so in a child process, whose standard error goes where its
/// standard output goes.
@Suite struct DebugBootReportTests {
    static let banner = "maw-initramfs c1abd31 kernel=6.18.57-maw"
    static let endings: [DebugBoot.Ending] = [
        .guestStopped(.stopped), .signal(SIGTERM), .detached, .timedOut,
    ]
    static let rounds = 1_000

    /// The guest's terminal driver sends the text of a line and its line ending one after the
    /// other. The banner's time must not land between the two, as in
    /// `maw-initramfs: virtiofs tags: noneboot: banner after 182 ms`.
    @Test(.timeLimit(.minutes(1)))
    func printsTheBannersTimeAfterTheGuestsOutput() async throws {
        let result = try await #require(
            processExitsWith: .success, observing: [\.standardOutputContent]
        ) {
            try await DebugBootReportTests.onOneTerminal { log in
                for ending in DebugBootReportTests.endings {
                    try await DebugBootReportTests.endConsoleSession(ending, log: log)
                }
            }
        }
        let sessions = Self.sessions(in: result)
        #expect(sessions.count == Self.endings.count)
        for lines in sessions {
            #expect(
                lines.prefix(3) == [
                    Self.banner, "maw-initramfs: virtiofs tags: none", "maw-initramfs: poweroff",
                ])
            #expect(Self.reportsTheBannersTime(lines.suffix(2)), "\(lines)")
        }
    }

    /// The session waits for its task, which ends with the guest's output and not only with a
    /// banner.
    @Test(.timeLimit(.minutes(1)))
    func endsWithoutTheBannersTimeIfTheGuestPrintedNoBanner() async throws {
        let result = try await #require(
            processExitsWith: .success, observing: [\.standardOutputContent]
        ) {
            try await DebugBootReportTests.onOneTerminal { log in
                try await DebugBootReportTests.endConsoleSession(
                    .guestStopped(.stopped), firstLine: "Kernel panic - not syncing", log: log)
            }
        }
        let lines = try #require(Self.sessions(in: result).first)
        #expect(!lines.contains(where: Self.isBannersTime), "\(lines)")
        #expect(lines.last?.hasPrefix("debug-boot: vm: stopped after ") == true, "\(lines)")
    }

    /// `--exec` and `--shell` do not show the console, so their task prints the banner's time at
    /// once. If the guest's output ends directly after the banner, the task and the end of the
    /// session race, and the time could come after the report or not at all. One round proves
    /// little, so there are many, and one bad round fails the test.
    @Test(.timeLimit(.minutes(1)))
    func waitsForATaskThatPrintsTheBannersTimeAtOnce() async throws {
        let result = try await #require(
            processExitsWith: .success, observing: [\.standardOutputContent]
        ) {
            try await DebugBootReportTests.onOneTerminal { log in
                let command = try DebugBootReportTests.command("--exec", "--", "true")
                for _ in 0..<DebugBootReportTests.rounds {
                    try await DebugBootReportTests.endExecSessionAtTheBanner(command, log: log)
                }
            }
        }
        let sessions = Self.sessions(in: result)
        #expect(sessions.count == Self.rounds)
        let bad = sessions.filter {
            $0.count != 3 || !Self.reportsTheBannersTime($0.prefix(2)) || $0[2] != "finished"
        }
        if let first = bad.first {
            Issue.record("\(bad.count) of \(sessions.count) rounds are bad. The first: \(first)")
        }
    }

    // MARK: In the test process

    /// The lines of each session in the child's output.
    static func sessions(in result: ExitTest.Result) -> [[String]] {
        String(decoding: result.standardOutputContent, as: UTF8.self)
            .split(separator: "-- session over\n")
            .map { DebugBootProcess.lines(of: String($0)).dropLast() }
    }

    static func isBannersTime(_ line: String) -> Bool {
        line.hasPrefix("boot: banner after ") && line.hasSuffix(" ms")
    }

    /// Whether `lines` are the banner's time and the time at which the machine stopped.
    static func reportsTheBannersTime(_ lines: ArraySlice<String>) -> Bool {
        lines.count == 2 && isBannersTime(lines[lines.startIndex])
            && lines[lines.startIndex + 1].hasPrefix("debug-boot: vm: stopped after ")
    }

    // MARK: In the child process

    /// Runs `body` with standard error on standard output, as on a terminal, and with a console
    /// log in a temporary directory.
    static func onOneTerminal(_ body: (URL) async throws -> Void) async throws {
        // Ends a child that hangs, before the time limit ends the test, which may leave it.
        alarm(45)
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "maw-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let standardError = dup(STDERR_FILENO)
        guard standardError >= 0, dup2(STDOUT_FILENO, STDERR_FILENO) >= 0 else { exit(10) }
        try await body(directory.appending(path: "console.log"))
        // The test library writes to standard error when the child ends.
        guard dup2(standardError, STDERR_FILENO) >= 0 else { exit(11) }
    }

    static func command(_ arguments: String...) throws -> DebugBoot {
        try #require(try Mawd.parseAsRoot(["debug-boot"] + arguments) as? DebugBoot)
    }

    /// A machine that never starts, so that its console carries only what the test writes.
    static func machine(log: URL, output: FileHandle? = nil) throws -> VirtualMachine {
        try VirtualMachine(
            name: "report-test",
            configuration: VMConfiguration(kernelURL: log, initramfsURL: log, consoleLogURL: log),
            consoleIO: .init(output: output))
    }

    /// Ends a session that shows the console. The guest's second line gets its line ending only
    /// once the task has seen the banner, if there is one.
    static func endConsoleSession(
        _ ending: DebugBoot.Ending, firstLine: String = banner, log: URL
    ) async throws {
        let machine = try machine(log: log, output: .standardOutput)
        let started = ContinuousClock.now
        let task = Task {
            await DebugBoot.bannerTime(in: machine.consoleLines, since: started)
        }
        let console = await machine.console
        console.start()
        console.ingest(Data("\(firstLine)\r\nmaw-initramfs: virtiofs tags: none".utf8))
        if firstLine == banner {
            _ = await task.value
        }
        console.ingest(Data("\r\nmaw-initramfs: poweroff\r\n".utf8))
        console.closeGuestSide()
        // A signal and the timeout end the command with an error, which is not checked here.
        try? await command().finish(machine, after: ending, started: started, banner: task)
        DebugBoot.writeToStandardError("-- session over\n")
    }

    /// Ends a session of `--exec`, whose console goes only to the log, with a guest whose output
    /// ends directly after the banner.
    static func endExecSessionAtTheBanner(_ command: DebugBoot, log: URL) async throws {
        let machine = try machine(log: log)
        let started = ContinuousClock.now
        let task = Task {
            await DebugBoot.reportBanner(in: machine.consoleLines, since: started)
        }
        let console = await machine.console
        console.ingest(Data("\(banner)\r\n".utf8))
        console.closeGuestSide()
        console.start()
        try await command.finish(
            machine, after: .guestStopped(.stopped), started: started, banner: task)
        DebugBoot.writeToStandardError("finished\n")
        task.cancel()
        _ = await task.value
        DebugBoot.writeToStandardError("-- session over\n")
    }
}
