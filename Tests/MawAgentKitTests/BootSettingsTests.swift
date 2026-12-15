import Foundation
import MawCore
import MawProtocol
import Testing

@testable import MawAgentKit

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// `/etc/maw.conf` at a start (docs/decisions/0030-guest-settings-and-lifecycle.md).
@Suite(.timeLimit(.minutes(2))) struct BootSettingsTests {
    // MARK: The file

    @Test func turnsOffWhatTheFileTurnsOff() {
        let (settings, problems) = BootSettings.parse(
            """
            # comment
            [user]
            default = ayse
            [Automount]
            Enabled = FALSE
            [interop]
            enabled = false
            rosetta = "false"
            browser = true
            [boot]
            command = "service start; echo $HOME"
            """)
        #expect(problems == [])
        #expect(settings.off == [.automount, .interop, .rosetta])
        #expect(settings.bootCommand == "service start; echo $HOME")
        #expect(BootSettings.parse("") == BootSettings.parse("[boot]\ncommand =\n"))
        // Quotes that belong to the command stay.
        let quoted = #""/opt/my app/start" --name "db""#
        #expect(BootSettings.parse("[boot]\ncommand = \(quoted)\n").0.bootCommand == quoted)
    }

    @Test func namesEachProblemWithItsLineAndKeepsTheMacsSetting() {
        let (settings, problems) = BootSettings.parse(
            """
            browser = false
            [interop]

            enabled = false
            enabled = maybe
            options = x
            just text
            [network]
            hostname = y
            other
            """)
        #expect(settings == BootSettings())
        #expect(
            problems == [
                "/etc/maw.conf:1: \"browser\" is not under a section; it is ignored.",
                "/etc/maw.conf:5: \"maybe\" is not a value of [interop] enabled. Use true or "
                    + "false. Until then, the Mac's setting applies.",
                "/etc/maw.conf:6: maw has no setting \"options\" in [interop]; it is ignored. "
                    + "Remove the line, or see README.md, \"Settings\".",
                "/etc/maw.conf:7: the line is not a setting of the form key = value; it is "
                    + "ignored.",
                "/etc/maw.conf:8: maw has no section [network]; its lines are ignored.",
            ])
    }

    /// The text is the distribution's: what reaches the console is bounded and has no control
    /// characters.
    @Test func boundsWhatTheConsoleShows() {
        let hostile = "[interop]\nenabled = \u{1B}[31m\(String(repeating: "x", count: 500))\n"
        let problem = BootSettings.parse(hostile).problems.first ?? ""
        #expect(!problem.contains("\u{1B}") && problem.count < 250)
        let many = "[interop]\n" + String(repeating: "x\n", count: 100)
        let problems = BootSettings.parse(many).problems
        #expect(problems.count == 21)
        #expect(problems.last == "/etc/maw.conf: 80 more problems.")
    }

    // MARK: The boot

    static let noSwap = SwapFile.System(
        owner: getuid(), pageSize: 4096, allocate: { _, _ in ENOSPC }, enable: { _ in EPERM })

    func prepare(_ root: RootFixture, _ commandLine: String = "") -> (Bool, [String]) {
        BootPreparation.run(root: root.directory, commandLine: commandLine, system: Self.noSwap)
    }

    @Test func recordsTheSettingsAndWritesTheRuntimeFiles() throws {
        let root = try RootFixture()
        try root.write("etc/maw.conf", "[interop]\nenabled = false\n[boot]\ncommand = true %n\n")
        let (written, lines) = prepare(root)
        #expect(written && lines == [], "\(lines)")
        let recorded = BootSettings.recorded(under: root.directory)
        #expect(recorded.off == [.interop] && recorded.bootCommand == "true %n")
        func text(_ path: String) throws -> String {
            try String(contentsOfFile: root.path(path), encoding: .utf8)
        }
        let units = "run/systemd/system"
        #expect(try text("\(units)/maw-session-hold.service") == BootPreparation.holdUnit)
        #expect(
            try text("\(units)/sysinit.target.wants/maw-session-hold.service")
                == BootPreparation.holdUnit)
        // The command itself is in no unit, where systemd would expand % and $.
        #expect(
            try text("\(units)/multi-user.target.wants/maw-boot-command.service")
                == BootPreparation.commandUnit)
        #expect(!BootPreparation.commandUnit.contains("true %n"))
        #expect(
            try text("run/systemd/system.conf.d/10-maw-browser.conf").hasSuffix(
                "[Manager]\nDefaultEnvironment=BROWSER=xdg-open\n"))
        #expect(
            try text("run/environment.d/10-maw-browser.conf").hasSuffix("\nBROWSER=xdg-open\n"))
    }

    @Test func keepsSwapOnUntilTheEndOfAStopOnlyWithSwap() {
        let path = "/run/systemd/system/var-lib-maw-swap.swap.d/10-maw-swap.conf"
        var settings = BootSettings()
        #expect(!BootPreparation.files(settings).contains { $0.path == path })
        settings.swapActive = true
        let dropIn = BootPreparation.files(settings).first { $0.path == path }
        #expect(dropIn?.contents.hasSuffix("[Unit]\nDefaultDependencies=no\n") == true)
    }

    @Test func writesNoBrowserAndNoCommandUnlessSet() throws {
        let root = try RootFixture()
        try root.write("etc/maw.conf", "[interop]\nbrowser = false\n")
        #expect(prepare(root).0)
        for path in [
            "run/environment.d", "run/systemd/system.conf.d",
            "run/systemd/system/maw-boot-command.service",
        ] {
            #expect(!FileManager.default.fileExists(atPath: root.path(path)), "\(path)")
        }
        // Without /etc/maw.conf, everything stays as the Mac set it.
        let bare = try RootFixture()
        #expect(prepare(bare).0)
        #expect(BootSettings.recorded(under: bare.directory) == BootSettings())
        #expect(BootSettings.recorded(under: "/nonexistent") == BootSettings())
    }

    @Test func goesOnWithAFileThatCannotBeRead() throws {
        let root = try RootFixture()
        try root.makeDirectory("etc")
        try #require(mkfifo(root.path("etc/maw.conf"), 0o644) == 0)
        let (written, lines) = prepare(root, "maw.swap=1")
        #expect(written)
        #expect(
            lines.first
                == "maw-initramfs: /etc/maw.conf is not a regular file; the Mac's settings apply.")
        #expect(lines.last?.hasPrefix("maw-initramfs: no swap: ") == true)
        // The running agent does not block on it either.
        #expect(readTextFile(root.path("etc/maw.conf")) == nil)
    }

    // MARK: The hold

    @Test func holdsSessionsUntilTheyAreReleased() {
        let polls = Counter()
        let hold = SessionHold(limit: .seconds(60)) {
            polls.increment()
            return polls.value >= 3
        }
        hold.wait()
        #expect(polls.value == 3)
        hold.wait()
        #expect(polls.value == 3, "a later session does not wait")
    }

    @Test func holdsSessionsNoLongerThanTheLimit() {
        let polls = Counter()
        let hold = SessionHold(limit: .zero) {
            polls.increment()
            return false
        }
        hold.wait()
        hold.wait()
        #expect(polls.value == 1)
    }

    @Test func releasesSessionsWithAFile() throws {
        let root = try RootFixture()
        try root.makeDirectory("run")
        #expect(BootPreparation.releaseSessions(path: root.path("run/released")))
        #expect(BootPreparation.releaseSessions(path: root.path("run/released")))
        #expect(!BootPreparation.releaseSessions(path: root.path("missing/released")))
    }

    // MARK: The clock

    @Test(arguments: [
        (offset: Int64(24_000_000), adjusted: false), (25_000_000, false), (25_000_001, true),
        (-26_000_000, true), (-3_600_000_000_000, true),
    ])
    func setsTheClockBeyondTheThreshold(_ offset: Int64, _ adjusted: Bool) async throws {
        let now: Int64 = 1_800_000_000_000_000_000
        let times = Counter()
        let clearings = Counter()
        let clock = GuestClock(
            now: { now },
            set: {
                #expect($0 == now + offset)
                #expect(clearings.value == 0, "the correction is cleared after the set")
                times.increment()
                return 0
            },
            clearCorrection: {
                clearings.increment()
                return 0
            })
        let agent = TestAgent(clock: clock)
        let adjustment = try await agent.client.setClock(now: { now + offset })
        #expect(adjustment == ClockAdjustment(offsetNanoseconds: offset, adjusted: adjusted))
        #expect(times.value == (adjusted ? 1 : 0))
        #expect(clearings.value == (adjusted ? 1 : 0))
    }

    /// A correction that cannot be cleared leaves the set in place, and the reply says
    /// that the clock was set; a set that fails clears nothing.
    @Test func keepsASetWhoseCorrectionCannotBeCleared() async throws {
        let clearings = Counter()
        let agent = TestAgent(
            clock: GuestClock(
                now: { 0 }, set: { _ in 0 },
                clearCorrection: {
                    clearings.increment()
                    return EPERM
                }))
        let adjustment = try await agent.client.setClock(now: { 1_000_000_000 })
        #expect(adjustment == ClockAdjustment(offsetNanoseconds: 1_000_000_000, adjusted: true))
        #expect(clearings.value == 1)

        let failing = TestAgent(
            clock: GuestClock(
                now: { 0 }, set: { _ in EPERM },
                clearCorrection: {
                    clearings.increment()
                    return 0
                }))
        await #expect(throws: (any Error).self) {
            _ = try await failing.client.setClock(now: { 1_000_000_000 })
        }
        #expect(clearings.value == 1)
    }

    @Test func reportsAClockThatCannotBeSet() async {
        let agent = TestAgent(
            clock: GuestClock(now: { 0 }, set: { _ in EPERM }, clearCorrection: { 0 }))
        for time in [Int64(1) << 60, -1, .min] {
            await #expect {
                _ = try await agent.client.setClock(now: { time })
            } throws: { error in
                "\(error)".contains("clock_settime")
            }
        }
    }

    // MARK: Sessions and figures

    @Test func reportsTheSettingsAndTheDefaultUser() async throws {
        var settings = BootSettings()
        settings.off = [.browser, .automount]
        settings.swapActive = true
        let agent = TestAgent(settings: settings)
        let info = try await agent.client.info()
        #expect(info.featuresOff == [.automount, .browser] && info.swapActive)

        let passwd = "root:x:0:0::/root:/bin/sh\nayse:x:1000:1000::/home/ayse:/bin/sh\n"
        func user(_ conf: String?) -> String {
            SessionPlanner.defaultUser(
                system: .testing(files: ["/etc/passwd": passwd, "/etc/maw.conf": conf ?? ""]))
        }
        #expect(user("[user]\ndefault = ayse\n") == "ayse")
        // A session of it fails, so the figures must not name another.
        #expect(user("[user]\ndefault = nobody-here\n") == "nobody-here")
        #expect(user(nil) == "root")
    }
}
