import Darwin
import Foundation
import MawProtocol
import Testing

/// Mac programs from Linux (docs/decisions/0025-mac-commands.md) on the test distribution. The
/// Mac programs are only `/usr/bin/true`, `/usr/bin/false`, `/bin/echo`, `/bin/cat`, `/usr/bin/env`, `/bin/pwd`,
/// `/bin/sleep`, `/usr/bin/sw_vers`, copies of them in the run's own directory under
/// `~/Library/Caches/maw`, and `/bin/stty size`, which only reads the terminal (decision record
/// 0025, "The security model", item 10). None reads a protected folder.
@Suite(.tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized)
struct InteropIntegrationTests {
    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    /// The output's lines without the empty one after the last line break.
    func lines(_ result: DebugBootProcess.Result) -> [String] {
        var lines = result.lines
        while lines.last == "" { lines.removeLast() }
        return lines
    }

    func text(_ result: DebugBootProcess.Result) -> String {
        "status \(result.status): \(result.output)\(result.standardError)"
    }

    // MARK: binfmt_misc

    /// The entries come from /run/binfmt.d at a cold boot, and come back after a restart of
    /// systemd-binfmt. A session can begin before systemd-binfmt has run, about 200 ms after the
    /// agent is ready in the first run, so the check waits for it.
    @Test func registersTheEntriesAtBootAndAfterARestart() async throws {
        _ = try await maw.run(["--terminate", maw.distribution, "--force"])
        let check = """
            for i in $(seq 100); do
              test -f /proc/sys/fs/binfmt_misc/maw-macho-universal && break; sleep 0.1
            done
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
        #expect(lines(restarted).count == 2, "\(text(restarted))")
        #expect(restarted.output.contains("maw-macho-universal: enabled"), "\(text(restarted))")
    }

    // MARK: Running

    @Test func reportsTheExitStatusAndPassesArgumentsUnchanged() async throws {
        let result = try await maw.guestShell(
            """
            mac /usr/bin/true; echo "true=$?"
            mac /usr/bin/false; echo "false=$?"
            mac /bin/echo 'a  b' "'q'" '$HOME' '"x"'
            mac sw_vers -productVersion > /dev/null; echo "named=$?"
            """)
        #expect(
            lines(result).prefix(4) == ["true=0", "false=1", "a  b 'q' $HOME \"x\"", "named=0"],
            "\(text(result))")
    }

    @Test func carriesStandardInputAndItsEnd() async throws {
        let result = try await maw.guestShell(
            """
            echo hi | mac /bin/cat
            mac /bin/cat < /dev/null; echo "null=$?"
            """)
        #expect(lines(result) == ["hi", "null=0"], "\(text(result))")
    }

    /// 1 GiB through a Mac `/bin/cat`, guest to guest, compared by SHA-256.
    @Test func carriesAGibibyteIntact() async throws {
        let result = try await maw.guestShell(
            """
            data() { openssl enc -aes-128-ctr -pass pass:maw -nosalt -pbkdf2 < /dev/zero 2>/dev/null | head -c 1073741824; }
            echo "sent $(data | sha256sum | cut -d' ' -f1)"
            echo "back $(data | mac /bin/cat | sha256sum | cut -d' ' -f1)"
            """, timeout: .seconds(300))
        let sent = lines(result).first { $0.hasPrefix("sent ") }?.dropFirst(5)
        let back = lines(result).first { $0.hasPrefix("back ") }?.dropFirst(5)
        #expect(sent != nil && sent == back && sent?.count == 64, "\(text(result))")
    }

    /// Standard output and standard error that are the same file share one stream, in order.
    @Test func keepsTheOrderOfOutputAndErrorThatShareAFile() async throws {
        let result = try await maw.guestShell(
            "mac /bin/echo first; mac /bin/cat /nonexistent/maw-order 2>&1; mac /bin/echo last")
        #expect(lines(result).count == 3, "\(text(result))")
        #expect(lines(result).first == "first" && lines(result).last == "last", "\(text(result))")
        #expect(lines(result)[1].contains("No such file or directory"), "\(text(result))")
    }

    // MARK: Output that is cut short

    /// `body`, with maw started in the run's own directory under the share, so that no notice
    /// about the working directory reaches standard error, wherever the tests run from.
    func inTheRunsDirectory<T>(_ body: () async throws -> T) async throws -> T {
        try await maw.withMacDirectory { mac, _ in
            try await maw.inDirectory(mac.path(percentEncoded: false), body)
        }
    }

    /// Output that Linux cannot take, here into `/dev/full`, is reported on standard error,
    /// never taken for a success: status 255 when the Mac program succeeded or ended by the
    /// SIGPIPE that the cut caused while it still wrote, its own status when it failed, and a
    /// status that is not 0 without a writable standard error (0025, "Correction of 2026-12-19").
    @Test func reportsOutputThatIsCutShort() async throws {
        try await inTheRunsDirectory {
            let result = try await maw.guestShell(
                """
                mac /bin/echo hi > /dev/full; echo "full=$?"
                echo hi | mac /bin/cat - /nonexistent/maw-cut > /dev/full; echo "failed=$?"
                mac /bin/echo hi > /dev/full 2> /dev/full; echo "both=$?"
                bash -c 'yes | mac /bin/cat > /dev/full; echo "writing=${PIPESTATUS[1]}"'
                """, timeout: .seconds(60))
            #expect(
                lines(result) == ["full=255", "failed=1", "both=255", "writing=255"],
                "\(text(result))")
            let errors = result.standardError.split(
                separator: "\n", omittingEmptySubsequences: false)
            let cut = "mac: standard output was cut short: No space left on device"
            #expect(errors.count == 5 && errors.last == "", "\(text(result))")
            #expect(errors.first == Substring(cut), "\(text(result))")
            #expect(
                errors.dropFirst().first?.contains("/nonexistent/maw-cut: No such file") == true,
                "\(text(result))")
            #expect(errors.dropFirst(2).first == Substring(cut), "\(text(result))")
            #expect(errors.dropFirst(3).first == Substring(cut), "\(text(result))")
        }
    }

    /// A reader that goes ends the Mac program by SIGPIPE, and `mac` by the same signal, without
    /// a message: `head` takes one line and the pipeline ends. `/usr/bin/yes` is not among the
    /// tests' Mac programs, so the guest's `yes` writes through the Mac's `/bin/cat`.
    @Test func endsByTheProgramsSIGPIPEWhenTheReaderGoes() async throws {
        try await inTheRunsDirectory {
            let started = ContinuousClock.now
            let result = try await maw.guestShell(
                "bash -c 'yes | mac /bin/cat | head -n 1; echo \"s=${PIPESTATUS[1]}\"'",
                timeout: .seconds(30))
            #expect(lines(result) == ["y", "s=141"], "\(text(result))")
            #expect(result.standardError.isEmpty, "\(text(result))")
            #expect(ContinuousClock.now - started < .seconds(30))
        }
    }

    /// A reader that has gone before the output comes ends `mac` by SIGPIPE, without a message,
    /// although the Mac program, which wrote into its pipe in time, exited with 0. `mac` starts
    /// only once the reader, through a FIFO, reports that it has closed its input.
    @Test func endsBySIGPIPEWhenTheReaderHasGoneBeforeTheOutput() async throws {
        try await inTheRunsDirectory {
            let result = try await maw.guestShell(
                "bash -c 'd=$(mktemp -d); mkfifo \"$d/f\";"
                    + " { read -r _ < \"$d/f\"; mac /bin/echo hi; } | { exec <&-; : > \"$d/f\"; };"
                    + " s=${PIPESTATUS[0]}; rm -r \"$d\"; echo \"s=$s\"'", timeout: .seconds(30))
            #expect(lines(result) == ["s=141"], "\(text(result))")
            #expect(result.standardError.isEmpty, "\(text(result))")
        }
    }

    // MARK: The terminal and signals

    /// In a terminal, the Mac program has a terminal of the guest's size, follows a resize,
    /// and Ctrl-C ends it with status 130.
    @Test func runsInATerminalOfTheGuestsSizeAndCtrlCEndsIt() async throws {
        let session = try maw.interactive(["-d", maw.distribution], rows: 30, columns: 100)
        #expect(
            await session.waitForPrompt(user: maw.user, host: maw.hostname(of: maw.distribution)))
        let prompt = "\(maw.user)@\(maw.hostname(of: maw.distribution))"
        /// Keys typed while a Mac program runs in the terminal go to it, as in ssh, so each
        /// command waits for the prompt after its output. A resize makes bash draw the prompt
        /// again, so prompts are not counted.
        func promptAfter(_ text: String) async -> Bool {
            await maw.eventually(within: .seconds(30)) {
                session.output.components(separatedBy: text).last?.contains(prompt) == true
                    && session.output.contains(text)
            }
        }
        session.type("mac /bin/stty size; echo \"stty=$?\"\r")
        #expect(await promptAfter("stty=0"), "\(session.output)")
        #expect(session.output.contains("30 100"), "\(session.output)")
        session.resize(rows: 40, columns: 120)
        try await Task.sleep(for: .milliseconds(300))
        session.type("mac /bin/stty size\r")
        #expect(await promptAfter("40 120"), "\(session.output)")
        // The client ends by SIGINT, so bash drops the rest of a command list, as for a Linux
        // program: `$?` is read by a command of its own.
        session.type("mac /bin/sleep 100\r")
        try await Task.sleep(for: .seconds(1))
        session.type([0x03])
        #expect(await promptAfter("^C"), "\(session.output)")
        session.type("echo \"slept=$?\"\r")
        #expect(await session.waitForOutput(containing: "slept=130"), "\(session.output)")
        session.type("exit\r")
        _ = await session.waitForExit(timeout: .seconds(30))
    }

    /// Ctrl-C ends a loop of Mac programs at the first one, as it ends a loop of Linux
    /// programs: the client ends by the Mac program's signal, so bash stops the loop, and `$?`
    /// is 130. In terminal mode the Mac's terminal turns Ctrl-C into SIGINT; in pipe mode the
    /// client receives SIGINT and passes it on.
    @Test(arguments: ["terminal", "pipe"])
    func ctrlCEndsALoopOfMacProgramsAtTheFirst(_ mode: String) async throws {
        let session = try maw.interactive(["-d", maw.distribution])
        let host = maw.hostname(of: maw.distribution)
        #expect(await session.waitForPrompt(user: maw.user, host: host))
        let redirect = mode == "pipe" ? " < /dev/null" : ""
        session.type(
            "for i in 1 2 3; do mac /bin/sleep 100\(redirect); echo \"iteration=$i\"; done\r")
        try await Task.sleep(for: .seconds(2))
        session.type([0x03])
        try await Task.sleep(for: .seconds(2))
        session.type("echo \"after=$?\"\r")
        #expect(await session.waitForOutput(containing: "after=130"), "\(session.output)")
        #expect(!session.output.contains("iteration=1"), "\(session.output)")
        #expect(!session.output.contains("iteration=2"), "\(session.output)")
        session.type("exit\r")
        _ = await session.waitForExit(timeout: .seconds(30))
    }

    /// In pipe mode, a signal that the client receives reaches the Mac program by name.
    @Test func passesASignalOnInPipeMode() async throws {
        let result = try await maw.guestShell(
            "mac /bin/sleep 100 < /dev/null & pid=$!; sleep 1; kill -INT $pid; wait $pid; echo \"status=$?\""
        )
        #expect(lines(result).last == "status=130", "\(text(result))")
    }

    // MARK: The working directory

    // MARK: Background programs, job control, and closed streams

    /// An interactive guest shell, at its prompt.
    func shellSession() async throws -> InteractiveSession {
        let session = try maw.interactive(["-d", maw.distribution])
        try #require(
            await session.waitForPrompt(user: maw.user, host: maw.hostname(of: maw.distribution)))
        return session
    }

    /// The owner's loop, typed into an interactive shell: 20 Mac programs in the background run
    /// to their end and print, as `/bin/echo &` does on Linux, again and again for 60 seconds,
    /// then 5 times with an empty line typed while they run. Each client first chose terminal
    /// mode in the background, and the kernel stopped it with SIGTTOU before its output. Then a
    /// typed line stopped clients by SIGTTIN, and the agent's reuse of a source port within
    /// 20 ms had Virtualization.framework reset some streams, so that about one loop in 17 had
    /// a program refused as unreachable. A pause after each loop keeps the starts at about 55
    /// per second, below the daemon's limit of 100 (decision record 0025).
    @Test func runsMacProgramsInTheBackgroundToTheirEnd() async throws {
        let session = try await shellSession()
        let quiet = ContinuousClock.now + .seconds(60)
        var run = 0
        var typed = 0
        while typed < 5 {
            run += 1
            let start = session.output.count
            session.type(
                "for i in $(seq 20); do mac /bin/echo $i & done; wait; echo \"waited-\(run)-$((1))\"\r"
            )
            if ContinuousClock.now >= quiet {
                typed += 1
                try await Task.sleep(for: .milliseconds(5))
                session.type("\r")
            }
            let ended = await session.waitForOutput(
                containing: "waited-\(run)-1", timeout: .seconds(30))
            let output = String(session.output.dropFirst(start))
            let lines = Set(output.split(whereSeparator: \.isNewline).map(String.init))
            guard ended, Set((1...20).map(String.init)).isSubset(of: lines),
                !output.contains("Stopped"), !output.contains("stopped"),
                !output.contains("Exit 126")
            else {
                Issue.record("loop \(run), \(typed) with a typed line: \(output)")
                break
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        session.type("exit\r")
        _ = await session.waitForExit(timeout: .seconds(30))
    }

    /// Standard input that another reader shares: a `head -c1` already reading the same FIFO
    /// takes the byte that `poll(2)` reported to the client, in about 1 of 20 of 60 rounds. The
    /// client read its input with a blocking read(2), which then waited for the next byte after
    /// its Mac program had ended. It now reads its own nonblocking open file description, and the
    /// shell's descriptor stays blocking.
    @Test func endsWhenAnotherReaderTakesItsInput() async throws {
        let result = try await maw.guestShell(
            """
            d=$(mktemp -d); mkfifo "$d/f"; exec 3<>"$d/f"; hung=0
            for i in $(seq 60); do
              head -c1 <&3 >/dev/null & h=$!; sleep 0.05
              mac /bin/sleep 0.3 <&3 & m=$!; sleep 0.1; printf x >&3; sleep 0.5
              if kill -0 $h 2>/dev/null; then printf y >&3; fi
              t=0; while kill -0 $m 2>/dev/null && [ $t -lt 20 ]; do sleep 0.1; t=$((t + 1)); done
              if kill -0 $m 2>/dev/null; then hung=$((hung + 1)); kill $m; printf z >&3; fi
              wait
            done
            echo "hung=$hung flags=$(awk '/^flags/ {print $2}' /proc/$$/fdinfo/3)"; rm -r "$d"
            """, timeout: .seconds(180))
        let last = lines(result).last ?? ""
        #expect(last.hasPrefix("hung=0 "), "\(text(result))")
        let flags = Int(last.split(separator: "=").last ?? "", radix: 8) ?? -1
        #expect(flags >= 0 && flags & 0o4000 == 0, "the shell's descriptor became nonblocking")
    }

    /// Whether the guest terminal `path` is raw, as `cfmakeraw` leaves it, read from another
    /// session. Readline at bash's prompt turns `icanon` off too, but keeps `isig` and `opost`.
    func isRaw(_ path: String) async throws -> Bool {
        let result = try await maw.guestShell("stty -F \(path) -a")
        try #require(result.status == 0, "\(text(result))")
        return result.output.contains("-isig") && result.output.contains("-opost")
    }

    /// `mac sleep`, Ctrl-Z, `bg`, `fg`, and Ctrl-C, as for a Linux `sleep`: the job stops with
    /// status 148 (SIGTSTP), runs in the background, comes back, and ends with 130. In the
    /// background the client leaves the terminal as the shell set it; brought back with `fg`,
    /// which sends no SIGCONT to a job that runs, a client in terminal mode makes it raw
    /// again. In terminal mode, Ctrl-Z did nothing: the Mac program led an orphaned process
    /// group, for which macOS discards the terminal's SIGTSTP. In pipe mode, the daemon took
    /// the stop for the program's end and ended it. After `bg`, a client in terminal mode read
    /// the shell's next command line, and stopped by SIGTTIN.
    @Test(arguments: ["terminal", "pipe"])
    func controlsAMacProgramAsAJob(_ mode: String) async throws {
        let session = try await shellSession()
        session.type("tty\r")
        #expect(await session.waitForOutput(containing: "/dev/pts/"), "\(session.output)")
        let tty = try #require(
            session.output.firstMatch(of: /\/dev\/pts\/[0-9]+/).map { String($0.output) })
        let token = MawIntegration.runToken()
        let redirect = mode == "pipe" ? " < /dev/null" : ""
        session.type("mac /bin/sleep 600.\(token)\(redirect)\r")
        #expect(await maw.waitForMacProcess(token))
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await isRaw(tty) == (mode == "terminal"))
        session.type([0x1a])
        #expect(await session.waitForOutput(containing: "Stopped"), "\(session.output)")
        session.type("echo \"z=$?\"\r")
        #expect(await session.waitForOutput(containing: "z=148"), "\(session.output)")
        #expect(try await !isRaw(tty))
        session.type("bg\r")
        #expect(
            await session.waitForOutput(containing: "600.\(token)\(redirect) &"),
            "\(session.output)")
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await !isRaw(tty), "the client changed the terminal in the background")
        session.type("jobs; echo \"jobs-$((1 + 1))\"\r")
        #expect(await session.waitForOutput(containing: "jobs-2"), "\(session.output)")
        #expect(session.output.contains("Running"), "\(session.output)")
        session.type("fg\r")
        try await Task.sleep(for: .milliseconds(800))
        #expect(try await isRaw(tty) == (mode == "terminal"), "not raw again after fg")
        session.type([0x03])
        try await Task.sleep(for: .seconds(1))
        session.type("echo \"c=$?\"\r")
        #expect(await session.waitForOutput(containing: "c=130"), "\(session.output)")
        #expect(!session.output.contains("Stopped ("), "\(session.output)")
        #expect(await maw.macProcessesEnd(token))
        session.type("exit\r")
        _ = await session.waitForExit(timeout: .seconds(30))
    }

    /// Another process on the Mac ends the program of a job that Ctrl-Z stopped, and `fg` then
    /// ends the job as its program ended. In terminal mode, the daemon did not see that end while
    /// the job was stopped, because the program's monitor was stopped with it.
    @Test(arguments: ["terminal", "pipe"])
    func endsAStoppedJobWhoseProgramAnotherProcessEnded(_ mode: String) async throws {
        let session = try await shellSession()
        session.type("tty\r")
        #expect(await session.waitForOutput(containing: "/dev/pts/"), "\(session.output)")
        let tty = try #require(
            session.output.firstMatch(of: /\/dev\/pts\/[0-9]+/).map { String($0.output) })
        let token = MawIntegration.runToken()
        session.type("mac /bin/sleep 600.\(token)\(mode == "pipe" ? " < /dev/null" : "")\r")
        #expect(await maw.waitForMacProcess(token))
        session.type([0x1a])
        #expect(await session.waitForOutput(containing: "Stopped"), "\(session.output)")
        let program = try #require(MawIntegration.macProcesses(containing: token).first)
        let row = try Self.run("/bin/ps", ["-o", "ppid=", "-p", String(program)])
        let parent = try #require(pid_t(row.trimmingCharacters(in: .whitespacesAndNewlines)))
        // The daemon's child, which it reaps once it has seen the end: the monitor or the program.
        let child = mode == "terminal" ? parent : program
        #expect(kill(program, SIGTERM) == 0)
        let isReaped = await maw.eventually(within: .seconds(5)) { kill(child, 0) != 0 }
        #expect(isReaped, "the daemon did not see the end of the stopped program")
        session.type("fg\r")
        #expect(await session.waitForOutput(containing: "Terminated"), "\(session.output)")
        session.type("echo \"f=$?\"\r")
        #expect(await session.waitForOutput(containing: "f=143"), "\(session.output)")
        #expect(try await !isRaw(tty))
        session.type("mac /bin/echo \"next-$((1 + 1))\"\r")
        #expect(await session.waitForOutput(containing: "next-2"), "\(session.output)")
        #expect(await maw.macProcessesEnd(token, within: .zero))
        session.type("exit\r")
        _ = await session.waitForExit(timeout: .seconds(30))
    }

    /// A closed standard stream is /dev/null for the Mac program, in `mac` and in the
    /// `binfmt_misc` interpreter, typed into an interactive shell as the owner did. The client's
    /// connection to the agent took the closed number, so `mac /bin/cat <&-` relayed the
    /// agent's messages as its input, printed `{"macStarted":{"id":0}}`, and never ended.
    @Test func treatsAClosedStandardStreamAsDevNull() async throws {
        try await maw.withMacDirectory { mac, linux in
            try FileManager.default.copyItem(
                at: URL(filePath: "/usr/bin/true"), to: mac.appending(path: "true-copy"))
            let session = try await shellSession()
            for (command, mark) in [
                ("mac /bin/cat <&-", "in"), ("mac /usr/bin/sw_vers -productVersion >&-", "out"),
                ("mac /usr/bin/sw_vers -productVersion 2>&-", "err"),
                ("'\(linux)/true-copy' <&- >&- 2>&-", "exec"),
            ] {
                session.type("\(command); echo \"\(mark)=$?\"\r")
                #expect(
                    await session.waitForOutput(containing: "\(mark)=0", timeout: .seconds(10)),
                    "\(session.output)")
            }
            #expect(!session.output.contains("macStarted"), "\(session.output)")
            let versions = session.output.split(whereSeparator: \.isNewline).filter {
                $0.wholeMatch(of: /[0-9]+\.[0-9]+(\.[0-9]+)?/) != nil
            }
            #expect(versions.count == 1, "only 2>&- prints the version: \(session.output)")
            session.type("exit\r")
            _ = await session.waitForExit(timeout: .seconds(30))
        }
    }

    @Test func startsInTheSharedDirectoryOrTheHomeDirectory() async throws {
        try await maw.withMacDirectory { mac, linux in
            let inside = try await maw.guestShell("cd '\(linux)' && mac /bin/pwd")
            let real = String(cString: realpath(mac.path(percentEncoded: false), nil))
            #expect(lines(inside) == [real], "\(text(inside))")
            #expect(inside.standardError.isEmpty, "\(text(inside))")
        }
        let outside = try await maw.guestShell("cd /tmp && mac /bin/pwd")
        let home = String(
            cString: realpath(
                FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false), nil))
        #expect(lines(outside) == [home], "\(text(outside))")
        #expect(
            outside.standardError.contains("/tmp is not shared with the Mac"), "\(text(outside))")
    }

    // MARK: Mach-O files under /mnt/mac

    /// A copy of a Mac program under /mnt/mac runs directly, by its absolute path and by a
    /// relative one; a copy in the guest's /tmp is refused. The copies are of /usr/bin/true:
    /// macOS kills copies of some of its programs, such as /bin/echo, at their start.
    @Test func runsAMachOFileUnderTheShareDirectly() async throws {
        try await maw.withMacDirectory { mac, linux in
            try FileManager.default.copyItem(
                at: URL(filePath: "/usr/bin/true"), to: mac.appending(path: "true-copy"))
            let result = try await maw.guestShell(
                """
                '\(linux)/true-copy' a b; echo "copy=$?"
                cd '\(linux)' && ./true-copy; echo "relative=$?"
                cat '\(linux)/true-copy' > /tmp/maw-true-copy && chmod +x /tmp/maw-true-copy
                /tmp/maw-true-copy; echo "tmp=$?"
                rm -f /tmp/maw-true-copy
                """)
            #expect(
                lines(result).prefix(3) == ["copy=0", "relative=0", "tmp=126"], "\(text(result))")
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
        #expect(lines(result) == ["nobody=126", "container=126", "userns=126"], "\(text(result))")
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
            #expect(lines(refused).last == "status=126", "\(text(refused))")
            #expect(refused.standardError.contains("switched off"), "\(text(refused))")
            let list = try await maw.run(["--list", "--verbose"])
            let row = list.lines.first { $0.contains(" \(maw.distribution) ") }
            // NAME, STATE, INTEROP, and ROSETTA.
            #expect(row?.split(separator: " ").suffix(2).first == "off", "\(list.output)")
        }
        let again = try await maw.guestShell("mac /usr/bin/true; echo \"status=$?\"")
        #expect(lines(again).last == "status=0", "\(text(again))")
    }

    /// An import with `--set-interop false` refuses Mac programs from its first session.
    @Test func importsWithInteropOff() async throws {
        try await maw.withExportDirectory { directory in
            _ = try await maw.run(["--terminate", maw.distribution, "--force"])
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
            #expect(lines(refused).last == "status=126", "\(text(refused))")
            #expect(refused.standardError.contains("switched off"), "\(text(refused))")
            try await maw.remove(name)
        }
    }

    // MARK: The end of a Mac program

    /// Interop is switched off while a Mac program's output waits for its reader, as in
    /// `mac yes | less`: the program ends, and once the reader has taken the rest, the command
    /// in Linux ends too, with the status of a program that SIGHUP ended.
    @Test func endsACommandWithUnreadOutputWhenInteropIsSwitchedOff() async throws {
        // An argument that no other process on the Mac has; `cat` never gets that far.
        let token = "maw-unread-\(MawIntegration.runToken())"
        let argument = "/nonexistent/\(token)"
        // The reader takes nothing until the test writes to the FIFO, and then everything. Not
        // in /tmp, which a distribution that has just booted may still empty.
        let gate = "/var/tmp/\(token)"
        let session = try maw.start([
            "-d", maw.distribution, "-e", "sh", "-c",
            """
            mkfifo \(gate)
            { mac /bin/cat /dev/zero \(argument); echo "status=$?" >&2; } | {
              read -r go < \(gate); cat > /dev/null; echo "read to the end"
            }
            rm -f \(gate)
            """,
        ])
        defer { session.signal(SIGTERM) }
        let isRunning = {
            !MawIntegration.macProcesses(withArgument: argument, executable: "/bin/cat").isEmpty
        }
        try #require(await maw.eventually(within: .seconds(30)) { isRunning() })
        try await maw.withInteropOff {
            #expect(await maw.eventually(within: .seconds(10)) { !isRunning() })
            let opened = try await maw.guestShell("echo go > \(gate)")
            #expect(opened.status == 0, "\(text(opened))")
            let result = await session.waitForExit(timeout: .seconds(30))
            #expect(lines(result) == ["read to the end"], "\(text(result))")
            #expect(result.standardError.contains("status=129"), "\(text(result))")
        }
    }

    /// A guest process asks the agent's socket for `/bin/sleep` itself and waits for the
    /// program's start; once the host has seen the program, it sends a frame header that cannot
    /// be decoded and 1,000 bytes: the agent closes the connection, the Mac program ends, and
    /// the agent serves the next request.
    @Test func endsTheMacProgramOnAFrameThatCannotBeDecoded() async throws {
        // An argument that no other process on the Mac has: the program is found by it alone,
        // and no other process is touched.
        let argument = "37.25\(MawIntegration.runToken())"
        let request = Frame.control(
            .macStart(
                MacStart(
                    program: .named("/bin/sleep"), arguments: ["/bin/sleep", argument],
                    workingDirectory: "/mnt/mac"))
        ).encoded
        // The guest only reads the run's directory: the host's marker that it has seen the
        // program, so that the program does not end before the host has looked for it.
        let client = """
            import os, socket, sys, time
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(30)
            s.connect("/run/maw/interop.sock")
            s.sendall(bytes.fromhex(sys.argv[1]))
            seen = b""
            while b"macStarted" not in seen:
                chunk = s.recv(4096)
                if not chunk:
                    print("ended before the start")
                    sys.exit(1)
                seen += chunk
            deadline = time.monotonic() + 30
            while not os.path.exists(sys.argv[2]):
                if time.monotonic() > deadline:
                    print("no marker")
                    sys.exit(1)
                time.sleep(0.05)
            s.sendall(bytes([0, 0, 0, 0, 0xEE]) + b"A" * 1000)
            s.settimeout(10)
            try:
                while s.recv(4096):
                    pass
                print("closed")
            except ConnectionResetError:
                print("closed")
            except socket.timeout:
                print("open")
            """
        try await maw.withMacDirectory { mac, linux in
            let session = try maw.start([
                "-d", maw.distribution, "-e", "python3", "-I", "-c", client,
                request.map { String(format: "%02x", $0) }.joined(), "\(linux)/seen",
            ])
            defer { session.signal(SIGTERM) }
            let started = await maw.eventually(within: .seconds(30)) {
                !MawIntegration.macProcesses(withArgument: argument).isEmpty
            }
            if started {
                try Data().write(to: mac.appending(path: "seen"))
            }
            let ended = await maw.eventually(within: .seconds(10)) {
                MawIntegration.macProcesses(withArgument: argument).isEmpty
            }
            for pid in MawIntegration.macProcesses(withArgument: argument) { kill(pid, SIGKILL) }
            let result = await session.waitForExit(timeout: .seconds(60))
            #expect(started, "\(text(result))")
            #expect(ended)
            #expect(result.status == 0 && lines(result) == ["closed"], "\(text(result))")
        }
        let next = try await maw.guestShell("mac /usr/bin/true; echo \"status $?\"")
        #expect(lines(next) == ["status 0"], "\(text(next))")
    }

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

    /// `maw --terminate` and the switch turned off each end the distribution's Mac programs
    /// within 3 seconds. The end of the interop channel, as at a restart of the agent, is
    /// `MacProgramHostTests`': scripts/integration-test.sh fails a run whose agent restarts.
    @Test(arguments: ["terminate", "switch"])
    func endsTheMacProgramWithTheMachine(_ cause: String) async throws {
        let token = MawIntegration.runToken()
        let session = try maw.start([
            "-d", maw.distribution, "-e", "mac", "/bin/sleep", "600.\(token)",
        ])
        defer { session.signal(SIGTERM) }
        try #require(await maw.waitForMacProcess(token))
        switch cause {
        case "terminate":
            _ = try await maw.run(["--terminate", maw.distribution, "--force"])
            #expect(await maw.macProcessesEnd(token))
        default:
            try await maw.withInteropOff {
                #expect(await maw.macProcessesEnd(token))
            }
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
                at: URL(filePath: "/usr/bin/true"), to: mac.appending(path: "true-\(token)"))
            // The machine may have just started: the entries come about 200 ms after the
            // agent is ready (docs/known-limitations.md).
            let result = try await maw.guestShell(
                """
                for i in $(seq 100); do
                  test -f /proc/sys/fs/binfmt_misc/maw-macho-universal && break; sleep 0.1
                done
                cd '\(linux)'
                MAWENV=MAWTEST MAWTEST=value\(token) mac /usr/bin/env > /dev/null
                mac /bin/echo argument\(token) > /dev/null
                ./true-\(token) other\(token) > /dev/null
                """)
            #expect(result.status == 0, "\(text(result))")
            try await Task.sleep(for: .seconds(1))
            let log = try maw.daemonLog()
            let lines = log.components(separatedBy: "\n").filter { $0.contains(": mac: ") }
            #expect(lines.contains { $0.contains(": mac: env uid ") }, "\(lines.suffix(5))")
            #expect(lines.contains { $0.contains(": mac: echo uid ") }, "\(lines.suffix(5))")
            #expect(
                lines.contains { $0.contains(": mac: true-\(token) uid ") }, "\(lines.suffix(5))")
            for forbidden in [
                "value\(token)", "argument\(token)", "other\(token)", linux, "/usr/bin/env",
                mac.path(percentEncoded: false),
            ] {
                #expect(!log.contains(forbidden), "mawd.log contains \(forbidden)")
            }
        }
    }
}

extension InteropIntegrationTests {
    /// The end-to-end time of a warm Mac program typed into a shell, which a user waits for
    /// after every command. Integration tests run one at a time (`--no-parallel`), and this
    /// suite's name keeps it out of the load group too (docs/decisions/0018-test-groups.md).
    @Suite struct Latency {
        let maw: MawIntegration

        init() throws {
            maw = try MawIntegration()
        }

        /// A warm `mac /usr/bin/true` typed into a shell, timed in the guest, in terminal mode
        /// and in pipe mode with standard input the terminal. Both once waited for the client's
        /// terminal reader to see the program's end at its next 100 ms poll, which the guest
        /// delivered 10 to 20 ms late: about 120 ms each, against 4.3 ms with standard input
        /// from /dev/null. The bound is far above the 4 to 5 ms without that wait, so that a
        /// loaded Mac meets it, and below the wait.
        @Test(arguments: ["mac /usr/bin/true", "mac /usr/bin/true > /dev/null"])
        func runsAWarmProgramFromATerminalWithoutAWait(_ command: String) async throws {
            let times = try await maw.terminalTimes(of: command, count: 15)
            let median = times.sorted()[times.count / 2]
            #expect(median < 50, "median \(median) ms of \(times)")
        }
    }
}
