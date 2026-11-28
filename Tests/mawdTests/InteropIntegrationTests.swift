import Darwin
import Foundation
import Testing

/// Mac programs from Linux (docs/decisions/0025-mac-commands.md) on the test distribution. The
/// Mac programs are only `/usr/bin/true`, `/bin/echo`, `/bin/cat`, `/usr/bin/env`, `/bin/pwd`,
/// `/bin/sleep`, `/usr/bin/sw_vers`, copies of them in the run's own directory under
/// `~/Library/Caches/maw`, and `/bin/stty size`, which only reads the terminal (decision record
/// 0025, "The security model", item 10). None reads a protected folder.
@Suite(.tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized)
struct InteropIntegrationTests {
    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    func text(_ result: DebugBootProcess.Result) -> String {
        "status \(result.status): \(result.output)\(result.standardError)"
    }

    // MARK: binfmt_misc

    /// The entries come from /run/binfmt.d at a cold boot, and come back after a restart of
    /// systemd-binfmt.
    @Test func registersTheEntriesAtBootAndAfterARestart() async throws {
        _ = try await maw.run(["--terminate", maw.distribution])
        let check = """
            for name in maw-macho-arm64 maw-macho-universal; do
              f=/proc/sys/fs/binfmt_misc/$name
              test -f $f && echo "$name: $(head -1 $f) $(grep -E '^(interpreter|flags)' $f | tr '\\n' ' ')"
            done
            """
        let booted = try await maw.guestShell(check, root: true)
        for name in ["maw-macho-arm64", "maw-macho-universal"] {
            #expect(
                booted.output.contains(
                    "\(name): enabled interpreter /run/maw/mac-exec flags: PF "), "\(text(booted))")
        }
        let restarted = try await maw.guestShell(
            "systemctl restart systemd-binfmt && " + check, root: true)
        #expect(restarted.lines.count == 2, "\(text(restarted))")
        #expect(restarted.output.contains("maw-macho-universal: enabled"), "\(text(restarted))")
    }

    // MARK: Running

    @Test func reportsTheExitStatusAndPassesArgumentsUnchanged() async throws {
        let result = try await maw.guestShell(
            """
            mac /usr/bin/true; echo "true=$?"
            mac /bin/cat /nonexistent/maw-test 2>/dev/null; echo "missing=$?"
            mac /bin/echo 'a  b' "'q'" '$HOME' '"x"'
            mac sw_vers -productVersion > /dev/null; echo "named=$?"
            """)
        #expect(
            result.lines.prefix(4) == ["true=0", "missing=1", "a  b 'q' $HOME \"x\"", "named=0"],
            "\(text(result))")
    }

    @Test func carriesStandardInputAndItsEnd() async throws {
        let result = try await maw.guestShell(
            """
            echo hi | mac /bin/cat
            mac /bin/cat < /dev/null; echo "null=$?"
            """)
        #expect(result.lines == ["hi", "null=0"], "\(text(result))")
    }

    /// 1 GiB through a Mac `/bin/cat`, guest to guest, compared by SHA-256.
    @Test func carriesAGibibyteIntact() async throws {
        let result = try await maw.guestShell(
            """
            data() { openssl enc -aes-128-ctr -pass pass:maw -nosalt -pbkdf2 < /dev/zero 2>/dev/null | head -c 1073741824; }
            echo "sent $(data | sha256sum | cut -d' ' -f1)"
            echo "back $(data | mac /bin/cat | sha256sum | cut -d' ' -f1)"
            """, timeout: .seconds(300))
        let sent = result.lines.first { $0.hasPrefix("sent ") }?.dropFirst(5)
        let back = result.lines.first { $0.hasPrefix("back ") }?.dropFirst(5)
        #expect(sent != nil && sent == back && sent?.count == 64, "\(text(result))")
    }

    /// Standard output and standard error that are the same file share one stream, in order.
    @Test func keepsTheOrderOfOutputAndErrorThatShareAFile() async throws {
        let result = try await maw.guestShell(
            "mac /bin/echo first; mac /bin/cat /nonexistent/maw-order 2>&1; mac /bin/echo last")
        #expect(result.lines.count == 3, "\(text(result))")
        #expect(result.lines.first == "first" && result.lines.last == "last", "\(text(result))")
        #expect(result.lines[1].contains("No such file or directory"), "\(text(result))")
    }

    // MARK: The terminal and signals

    /// In a terminal, the Mac program has a terminal of the guest's size, follows a resize,
    /// and Ctrl-C ends it with status 130.
    @Test func runsInATerminalOfTheGuestsSizeAndCtrlCEndsIt() async throws {
        let session = try maw.interactive(["-d", maw.distribution], rows: 30, columns: 100)
        #expect(
            await session.waitForPrompt(user: maw.user, host: maw.hostname(of: maw.distribution)))
        session.type("mac /bin/stty size; echo \"stty=$?\"\r")
        #expect(await session.waitForOutput(containing: "30 100"), "\(session.output)")
        session.resize(rows: 40, columns: 120)
        try await Task.sleep(for: .milliseconds(300))
        session.type("mac /bin/stty size\r")
        #expect(await session.waitForOutput(containing: "40 120"), "\(session.output)")
        session.type("mac /bin/sleep 100; echo \"slept=$?\"\r")
        try await Task.sleep(for: .seconds(1))
        session.type([0x03])
        #expect(await session.waitForOutput(containing: "slept=130"), "\(session.output)")
        session.type("exit\r")
        _ = await session.waitForExit(timeout: .seconds(30))
    }

    /// In pipe mode, a signal that the client receives reaches the Mac program by name.
    @Test func passesASignalOnInPipeMode() async throws {
        let result = try await maw.guestShell(
            "mac /bin/sleep 100 < /dev/null & pid=$!; sleep 1; kill -INT $pid; wait $pid; echo \"status=$?\""
        )
        #expect(result.lines.last == "status=130", "\(text(result))")
    }

    // MARK: The working directory

    @Test func startsInTheSharedDirectoryOrTheHomeDirectory() async throws {
        try await maw.withMacDirectory { mac, linux in
            let inside = try await maw.guestShell("cd '\(linux)' && mac /bin/pwd")
            let real = String(cString: realpath(mac.path(percentEncoded: false), nil))
            #expect(inside.lines == [real], "\(text(inside))")
            #expect(inside.standardError.isEmpty, "\(text(inside))")
        }
        let outside = try await maw.guestShell("cd /tmp && mac /bin/pwd")
        let home = String(
            cString: realpath(
                FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false), nil))
        #expect(outside.lines == [home], "\(text(outside))")
        #expect(
            outside.standardError.contains("/tmp is not shared with the Mac"), "\(text(outside))")
    }

    // MARK: Mach-O files under /mnt/mac

    /// A copy of a Mac program under /mnt/mac runs directly, with its arguments and argv[0];
    /// a copy in the guest's /tmp is refused.
    @Test func runsAMachOFileUnderTheShareDirectly() async throws {
        try await maw.withMacDirectory { mac, linux in
            for name in ["true", "echo"] {
                try FileManager.default.copyItem(
                    at: URL(filePath: name == "true" ? "/usr/bin/true" : "/bin/echo"),
                    to: mac.appending(path: "\(name)-copy"))
            }
            let result = try await maw.guestShell(
                """
                '\(linux)/true-copy' a b; echo "copy=$?"
                cd '\(linux)' && ./echo-copy hello there
                cp '\(linux)/true-copy' /tmp/maw-true-copy && /tmp/maw-true-copy; echo "tmp=$?"
                rm -f /tmp/maw-true-copy
                """)
            #expect(
                result.lines.prefix(3) == ["copy=0", "hello there", "tmp=126"], "\(text(result))")
            #expect(result.standardError.contains("outside /mnt/mac"), "\(text(result))")
        }
    }

    // MARK: Refusals

    @Test func refusesAnotherUserAndOtherNamespaces() async throws {
        let result = try await maw.guestShell(
            """
            runuser -u nobody -- mac /usr/bin/true; echo "nobody=$?"
            unshare --mount --pid --fork mac /usr/bin/true; echo "container=$?"
            runuser -u \(maw.user) -- unshare --user --map-root-user mac /usr/bin/true; echo "userns=$?"
            """, root: true)
        #expect(result.lines == ["nobody=126", "container=126", "userns=126"], "\(text(result))")
        #expect(result.standardError.contains("only root and the distribution's default user"))
        #expect(
            result.standardError.components(separatedBy: "from a container or another namespace")
                .count == 3, "\(text(result))")
    }

    /// The switch on the Mac refuses at once, shows in the list, and works again when on.
    @Test func refusesASwitchedOffDistributionAndWorksAgain() async throws {
        try await maw.withInteropOff {
            let started = ContinuousClock.now
            let refused = try await maw.guestShell("mac /usr/bin/true; echo \"status=$?\"")
            #expect(ContinuousClock.now - started < .seconds(5))
            #expect(refused.lines.last == "status=126", "\(text(refused))")
            #expect(refused.standardError.contains("switched off"), "\(text(refused))")
            let list = try await maw.run(["--list", "--verbose"])
            let row = list.lines.first { $0.contains(" \(maw.distribution) ") }
            #expect(row?.hasSuffix("off") == true, "\(list.output)")
        }
        let again = try await maw.guestShell("mac /usr/bin/true; echo \"status=$?\"")
        #expect(again.lines.last == "status=0", "\(text(again))")
    }

    /// An import with `--set-interop false` refuses Mac programs from its first session.
    @Test func importsWithInteropOff() async throws {
        try await maw.withExportDirectory { directory in
            _ = try await maw.run(["--terminate", maw.distribution])
            let file = directory.appending(path: "interop.tar").path(percentEncoded: false)
            let exported = try await maw.run(
                ["--export", maw.distribution, file], timeout: .seconds(600))
            try #require(exported.status == 0, "\(exported.standardError)")
            let name = "\(maw.prefix)-interop-off"
            try maw.willCreate(name)
            let imported = await
                (try maw.start(["--import", name, file, "--set-interop", "false"]))
                .waitForExit(timeout: .seconds(600))
            defer { Task { try? await maw.remove(name) } }
            try #require(imported.status == 0, "\(text(imported))")
            let refused = try await maw.guestShell(
                "mac /usr/bin/true; echo \"status=$?\"", in: name)
            #expect(refused.lines.last == "status=126", "\(text(refused))")
            #expect(refused.standardError.contains("switched off"), "\(text(refused))")
            try await maw.remove(name)
        }
    }

    // MARK: The end of a Mac program

    /// The guest process killed: its Mac program ends.
    @Test func endsTheMacProgramWhenTheGuestProcessIsKilled() async throws {
        let token = MawIntegration.runToken()
        let session = try maw.start(
            [
                "-d", maw.distribution, "-e", "sh", "-c",
                "mac /bin/sleep 600.\(token) < /dev/null & pid=$!; sleep 2; kill -KILL $pid; sleep 5",
            ])
        #expect(await maw.waitForMacProcess(token))
        let ended = await maw.eventually(within: .seconds(6)) {
            MawIntegration.macProcesses(containing: token).isEmpty
        }
        #expect(ended)
        _ = await session.waitForExit(timeout: .seconds(30))
        #expect(await maw.macProcessesEnd(token, within: .zero))
    }

    /// `maw --terminate`, the switch turned off, and a restart of the agent each end the
    /// distribution's Mac programs within 3 seconds.
    @Test(arguments: ["terminate", "switch", "agent"])
    func endsTheMacProgramWithTheMachine(_ cause: String) async throws {
        let token = MawIntegration.runToken()
        let session = try maw.start([
            "-d", maw.distribution, "-e", "mac", "/bin/sleep", "600.\(token)",
        ])
        defer { session.signal(SIGTERM) }
        try #require(await maw.waitForMacProcess(token))
        switch cause {
        case "terminate":
            _ = try await maw.run(["--terminate", maw.distribution])
            #expect(await maw.macProcessesEnd(token))
        case "switch":
            try await maw.withInteropOff {
                #expect(await maw.macProcessesEnd(token))
            }
        default:
            _ = try await maw.guestShell("systemctl restart maw-agent", root: true)
            #expect(await maw.macProcessesEnd(token))
        }
        _ = await session.waitForExit(timeout: .seconds(30))
    }

    /// SIGKILL to the test daemon, by the process ID that `--status` reports for the label of
    /// scripts/integration-test.sh: the guard ends the daemon's Mac programs.
    @Test func endsTheMacProgramsWhenTheDaemonIsKilled() async throws {
        let token = MawIntegration.runToken()
        let session = try maw.start([
            "-d", maw.distribution, "-e", "mac", "/bin/sleep", "600.\(token)",
        ])
        defer { session.signal(SIGTERM) }
        try #require(await maw.waitForMacProcess(token))
        let daemon = try await maw.daemonProcessID()
        try #require(daemon > 1)
        #expect(kill(daemon, SIGKILL) == 0)
        #expect(await maw.macProcessesEnd(token))
        _ = await session.waitForExit(timeout: .seconds(30))
    }

    // MARK: The log

    /// `mawd.log` records the executable's name and the figures of decision 11, and none of
    /// the run's arguments, variables, directories, or full paths.
    @Test func logsNoArgumentEnvironmentOrDirectory() async throws {
        let token = MawIntegration.runToken()
        try await maw.withMacDirectory { mac, linux in
            try FileManager.default.copyItem(
                at: URL(filePath: "/bin/echo"), to: mac.appending(path: "echo-\(token)"))
            let result = try await maw.guestShell(
                """
                cd '\(linux)'
                MAWENV=MAWTEST MAWTEST=value\(token) mac /usr/bin/env > /dev/null
                mac /bin/echo argument\(token) > /dev/null
                ./echo-\(token) other\(token) > /dev/null
                """)
            #expect(result.status == 0, "\(text(result))")
            try await Task.sleep(for: .seconds(1))
            let log = try String(
                contentsOf: maw.logDirectory.appending(path: "mawd.log"), encoding: .utf8)
            let lines = log.components(separatedBy: "\n").filter { $0.contains(": mac: ") }
            #expect(lines.contains { $0.contains(": mac: env uid ") }, "\(lines.suffix(5))")
            #expect(lines.contains { $0.contains(": mac: echo uid ") }, "\(lines.suffix(5))")
            for forbidden in [
                "value\(token)", "argument\(token)", "other\(token)", linux, "/usr/bin/env",
                mac.path(percentEncoded: false),
            ] {
                #expect(!log.contains(forbidden), "mawd.log contains \(forbidden)")
            }
        }
    }
}
