import Darwin
import Foundation
import MawXPC
import Testing

/// The clipboard and opening from Linux (docs/decisions/0026-clipboard-and-open.md) on the test
/// distribution, against the test daemon's pasteboard of the run's own name and its recording
/// opener: nothing touches the owner's clipboard or opens anything on the Mac. Files to open
/// are made only in the run's own directory under `~/Library/Caches/maw`. The only Mac program
/// is `/usr/bin/true`, and a copy of it in the run's own directory, which is never run.
@Suite(.tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized)
struct ClipboardOpenIntegrationTests {
    let maw: MawIntegration
    let marker: String

    init() throws {
        maw = try MawIntegration()
        marker = MawIntegration.privateMarker + MawIntegration.runToken()
    }

    func text(_ result: DebugBootProcess.Result) -> String {
        "status \(result.status): \(result.output)\(result.standardError)"
    }

    /// Checks that nothing this test sent is in the test daemon's log (decision 11).
    func expectNothingPrivateInTheLog(_ extra: [String] = []) throws {
        let log = try maw.daemonLog()
        for secret in [marker] + extra where !secret.isEmpty {
            #expect(!log.contains(secret), "\(secret) is in the test daemon's log")
        }
    }

    /// Waits until a guest process named `name` runs, and, with `foreground`, until it is in
    /// its terminal's foreground process group, as `ps` marks with `+`.
    func waitForGuestProcess(_ name: String, foreground: Bool = false) async throws -> Bool {
        let check =
            foreground
            ? "ps -o stat= -C \(name) | grep -q '+' && echo up"
            : "pgrep -x \(name) > /dev/null && echo up"
        return await maw.eventually(within: .seconds(20)) {
            let result = try? await maw.guestShell(check)
            return result?.output.contains("up") == true
        }
    }

    /// The lines of the test daemon's log about open requests, which must name no scheme.
    func openLogLines() throws -> [Substring] {
        try maw.daemonLog().split(separator: "\n").filter { $0.contains(": open: ") }
    }

    /// Whether the test pasteboard holds exactly `expected`; records what it holds otherwise.
    func pasteboardIs(
        _ expected: [UInt8], sourceLocation: SourceLocation = #_sourceLocation
    ) async -> Bool {
        let bytes = await maw.pasteboardBytes()
        if bytes != expected {
            // In hex: a difference of normalization looks the same as text.
            Issue.record(
                "the test pasteboard holds \(bytes.map(Self.hex) ?? "nothing"), not \(Self.hex(expected))",
                sourceLocation: sourceLocation)
        }
        return bytes == expected
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    func shellSession() async throws -> InteractiveSession {
        let session = try maw.interactive(["-d", maw.distribution])
        try #require(
            await session.waitForPrompt(user: maw.user, host: maw.hostname(of: maw.distribution)))
        return session
    }

    // MARK: Without the test options

    /// The test daemon as scripts/integration-test.sh registers it has no test options, so it
    /// refuses every clipboard and open request rather than reach the owner's clipboard.
    @Test func refusesTheClipboardAndOpenWithoutTheTestOptions() async throws {
        let result = try await maw.guestShell(
            """
            echo \(marker) | pbcopy; echo "c=$?"
            pbpaste; echo "p=$?"
            xdg-open https://example.com/\(marker); echo "o=$?"
            """)
        #expect(result.output.contains("c=1") && result.output.contains("p=1"), "\(text(result))")
        #expect(result.output.contains("o=4"), "\(text(result))")
        #expect(
            result.standardError.contains("pbcopy: the Mac's clipboard is not available"),
            "\(text(result))")
        #expect(
            result.standardError.contains("this daemon opens nothing on the Mac"), "\(text(result))"
        )
        try expectNothingPrivateInTheLog()
    }

    // MARK: The clipboard

    @Test func copiesAndPastesTextExactly() async throws {
        try await maw.withClipboardAndOpener {
            // Turkish letters, CRLF, and both normalization forms, from a pipe, whatever the
            // guest's locale. Every byte beyond ASCII is written by printf in the guest: Foundation's
            // Process passes its arguments decomposed (NFD), so a letter in the script itself would
            // reach the guest in another form than the test expects.
            let copied = try await maw.guestShell(
                """
                printf '%s \\304\\237\\303\\274\\305\\237\\304\\261\\303\\266\\303\\247\\r\\ne\\314\\201 \\303\\251\\n' \(marker) | pbcopy; echo "s=$?"
                """)
            #expect(copied.output == "s=0\n", "\(text(copied))")
            #expect(await pasteboardIs(Array("\(marker) ğüşıöç\r\ne\u{301} \u{E9}\n".utf8)))
            let localeC = try await maw.guestShell(
                "printf '\\304\\237%s' \(marker) | LANG=C LC_ALL=C pbcopy; echo \"s=$?\"")
            #expect(localeC.output == "s=0\n", "\(text(localeC))")
            #expect(await pasteboardIs(Array("ğ\(marker)".utf8)))

            // From the Mac's side to the guest, byte for byte.
            await maw.setPasteboard("Mac ğ \(marker)\n")
            let pasted = try await maw.guestShell(
                "pbpaste | od -An -tx1 | tr -d ' \\n'; echo; echo \"s=$?\"")
            let expected = Array("Mac ğ \(marker)\n".utf8).map { String(format: "%02x", $0) }
                .joined()
            #expect(pasted.output == "\(expected)\ns=0\n", "\(text(pasted))")

            // No text: nothing, and status 0.
            await maw.clearPasteboard()
            let empty = try await maw.guestShell("pbpaste | wc -c; echo \"s=$?\"")
            #expect(empty.output == "0\ns=0\n", "\(text(empty))")
            try expectNothingPrivateInTheLog()
        }
    }

    /// Decision 12: a concealed or transient item prints nothing, one line on standard error,
    /// and status 1.
    @Test(arguments: ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"])
    func refusesAConcealedOrTransientItem(_ type: String) async throws {
        try await maw.withClipboardAndOpener {
            await maw.setPasteboard("password \(marker)", markers: [type])
            let result = try await maw.guestShell("pbpaste; echo \"s=$?\"")
            #expect(result.output == "s=1\n", "\(text(result))")
            #expect(
                result.standardError
                    == "pbpaste: the clipboard holds an item marked concealed or transient, as "
                    + "password managers mark theirs; it is not given to Linux\n",
                "\(text(result))")
            let quiet = try await maw.guestShell("pbpaste 2>&-; echo \"s=$?\"")
            #expect(quiet.output == "s=1\n", "\(text(quiet))")
            try expectNothingPrivateInTheLog(["password"])
        }
    }

    /// Nothing is cut: 16 MiB pass in both directions, one byte more is refused and leaves the
    /// clipboard as it was, and so does text that is not UTF-8.
    @Test func keepsTheLimitAndRefusesWhatIsNotUTF8() async throws {
        try await maw.withClipboardAndOpener {
            let exact = try await maw.guestShell(
                """
                head -c 16777216 /dev/zero | tr '\\0' m | pbcopy; echo "c=$?"
                pbpaste | wc -c; echo "p=$?"
                """, timeout: .seconds(300))
            #expect(exact.output == "c=0\n16777216\np=0\n", "\(text(exact))")
            #expect(await maw.pasteboardBytes()?.count == 16_777_216)

            await maw.setPasteboard("kept \(marker)")
            let over = try await maw.guestShell(
                "head -c 16777217 /dev/zero | tr '\\0' m | pbcopy; echo \"c=$?\"",
                timeout: .seconds(300))
            #expect(over.output == "c=1\n", "\(text(over))")
            #expect(
                over.standardError
                    == "pbcopy: the text is larger than 16 MiB; the clipboard is unchanged\n",
                "\(text(over))")
            let invalid = try await maw.guestShell(
                "printf 'maw\\377\\376!' | pbcopy; echo \"c=$?\"")
            #expect(invalid.output == "c=1\n", "\(text(invalid))")
            #expect(
                invalid.standardError
                    == "pbcopy: the text is not valid UTF-8; the clipboard is unchanged\n",
                "\(text(invalid))")
            #expect(await pasteboardIs(Array("kept \(marker)".utf8)))
            try expectNothingPrivateInTheLog()
        }
    }

    /// Closed standard streams, a broken pipe, and operands.
    @Test func handlesClosedStreamsBrokenPipesAndOperands() async throws {
        try await maw.withClipboardAndOpener {
            await maw.setPasteboard("before \(marker)")
            let closed = try await maw.guestShell(
                """
                pbcopy <&-; echo "in=$?"
                pbpaste >&-; echo "out=$?"
                pbpaste 2>&-; echo "err=$?"
                pbcopy extra; echo "operand=$?"
                """)
            #expect(
                closed.output == "in=0\nout=0\nerr=0\noperand=1\n", "\(text(closed))")
            // pbcopy with a closed input copies empty text, as the Mac's pbcopy does.
            #expect(await pasteboardIs([]))
            // pbpaste ends by SIGPIPE when its reader goes, as a Linux program does.
            await maw.setPasteboard(String(repeating: "x", count: 4 << 20))
            let broken = try await maw.guestShell(
                "bash -c 'pbpaste | head -c 1 > /dev/null; echo \"s=${PIPESTATUS[0]}\"'")
            #expect(broken.output == "s=141\n", "\(text(broken))")
            #expect(broken.standardError.isEmpty, "\(text(broken))")
        }
    }

    /// Text that Linux cannot take, here into `/dev/full`, is reported with status 1, whether the
    /// daemon had sent all of it when the write failed (a short text) or not (4 MiB); a reader
    /// that has gone before a short text ends `pbpaste` by SIGPIPE (0025, "Correction of
    /// 2026-12-19"). maw starts in the run's own directory, so that no notice about the working
    /// directory reaches standard error.
    @Test func reportsTextThatCouldNotBeWritten() async throws {
        try await maw.withClipboardAndOpener {
            try await maw.withMacDirectory { mac, _ in
                try await maw.inDirectory(mac.path(percentEncoded: false)) {
                    let cut = "pbpaste: standard output was cut short: No space left on device\n"
                    for text in ["short \(marker)", String(repeating: "x", count: 4 << 20)] {
                        await maw.setPasteboard(text)
                        let full = try await maw.guestShell(
                            "pbpaste > /dev/full; echo \"s=$?\"", timeout: .seconds(60))
                        #expect(full.output == "s=1\n", "\(text.count) bytes: \(self.text(full))")
                        #expect(
                            full.standardError == cut, "\(text.count) bytes: \(self.text(full))")
                    }
                    await maw.setPasteboard("short \(marker)")
                    // `pbpaste` starts only once the reader, through a FIFO, reports that it
                    // has closed its input.
                    let gone = try await maw.guestShell(
                        "bash -c 'd=$(mktemp -d); mkfifo \"$d/f\";"
                            + " { read -r _ < \"$d/f\"; pbpaste; } | { exec <&-; : > \"$d/f\"; };"
                            + " s=${PIPESTATUS[0]}; rm -r \"$d\"; echo \"s=$s\"'",
                        timeout: .seconds(30))
                    #expect(gone.output == "s=141\n", "\(self.text(gone))")
                    #expect(gone.standardError.isEmpty, "\(self.text(gone))")
                }
            }
            try expectNothingPrivateInTheLog()
        }
    }

    // MARK: Decision 10

    /// A locked session, one that is not on the console, and no session at all refuse the
    /// clipboard and open; Mac programs still run.
    @Test func refusesWhileTheSessionIsAway() async throws {
        try await maw.withClipboardAndOpener {
            await maw.setPasteboard("unchanged \(marker)")
            for (word, line): (String?, String) in [
                ("locked", "the Mac's screen is locked"),
                ("notOnConsole", "the owner's session is not the one at the Mac's screen"),
                (nil, "the owner's session is not the one at the Mac's screen"),
            ] {
                try maw.setSession(word)
                let result = try await maw.guestShell(
                    """
                    echo new | pbcopy; echo "c=$?"
                    pbpaste; echo "p=$?"
                    xdg-open https://example.com/\(marker); echo "o=$?"
                    mac /usr/bin/true; echo "m=$?"
                    """)
                #expect(
                    result.output == "c=1\np=1\no=4\nm=0\n", "\(word ?? "no file"): \(text(result))"
                )
                #expect(
                    result.standardError.components(separatedBy: line).count == 4,
                    "\(word ?? "no file"): \(text(result))")
            }
            #expect(await pasteboardIs(Array("unchanged \(marker)".utf8)))
            #expect(try maw.openRecords().isEmpty)
            try maw.setSession("unlocked")
            let again = try await maw.guestShell("pbpaste; echo; echo \"p=$?\"")
            #expect(again.output == "unchanged \(marker)\np=0\n", "\(text(again))")
        }
    }

    /// What the terminal app asks for a pane (docs/decisions/0033-terminal-escape-policy.md):
    /// a distribution that does not run is refused and stays stopped, one that runs answers with
    /// what it shares, and the switch and the screen lock count at once.
    @Test func answersTheTerminalAppWithTheMachinesShare() async throws {
        try await maw.withClipboardAndOpener {
            // The registration has started the test daemon again, so nothing runs.
            #expect(try await maw.macAccess() == .refused(.machineStopping))
            #expect(try await maw.machineRow() == "")

            let start = try await maw.guestShell("true")
            try #require(start.status == 0, "\(text(start))")
            #expect(try await maw.macAccess() == .allowed(home: NSHomeDirectory(), folders: nil))
            try maw.setSession("locked")
            #expect(try await maw.macAccess() == .refused(.sessionLocked))
            try await maw.withInteropOff {
                let access = try await maw.macAccess()
                #expect(access == .refused(.switchedOff))
            }
        }
    }

    // MARK: Opening

    /// `xdg-open`, the programs that look it up as gh's browser library does, `x-www-browser`,
    /// and Python's webbrowser through `BROWSER`, in the foreground, in the background, and with
    /// closed streams.
    @Test func opensURLsFromEveryCaller() async throws {
        try await maw.withClipboardAndOpener {
            let base = "https://example.com/\(marker)"
            let result = try await maw.guestShell(
                """
                xdg-open "$(printf '%s/plain/\\304\\237' '\(base)')"; echo "a=$?"
                "$(command -v xdg-open)" '\(base)/lookup'; echo "b=$?"
                x-www-browser '\(base)/browser'; echo "c=$?"
                python3 -c 'import sys, webbrowser; sys.exit(0 if webbrowser.open("\(base)/python") else 1)'; echo "d=$?"
                xdg-open '\(base)/background' & wait $!; echo "e=$?"
                xdg-open '\(base)/closed' <&- >&- 2>&-; echo "f=$?"
                xdg-open 'mailto:\(marker)@example.com'; echo "g=$?"
                echo "browser=$BROWSER"
                """)
            #expect(
                result.output
                    == "a=0\nb=0\nc=0\nd=0\ne=0\nf=0\ng=0\nbrowser=xdg-open\n", "\(text(result))")
            let records = try maw.openRecords()
            #expect(
                records.map(\.value) == [
                    "\(base)/plain/%C4%9F", "\(base)/lookup", "\(base)/browser", "\(base)/python",
                    "\(base)/background", "\(base)/closed", "mailto:\(marker)@example.com",
                ], "\(records.map { Self.hex(Array($0.value.utf8)) })")
            #expect(try maw.openRecords().allSatisfy { $0.kind == "url" })
            try expectNothingPrivateInTheLog()
            for line in try openLogLines() {
                for word in ["http", "mailto", "example"] {
                    #expect(!line.contains(word), "\(line)")
                }
            }
        }
    }

    @Test func refusesOtherSchemes() async throws {
        try await maw.withClipboardAndOpener {
            let result = try await maw.guestShell(
                """
                for url in 'ftp://example.com/\(marker)' 'javascript:\(marker)' 'vnc://\(marker)' 'x-apple.systempreferences:\(marker)'; do
                  xdg-open "$url"; echo "s=$?"
                done
                """)
            #expect(result.output == "s=4\ns=4\ns=4\ns=4\n", "\(text(result))")
            #expect(
                result.standardError.components(
                    separatedBy: "xdg-open: only http, https, and mailto URLs are opened on the Mac"
                ).count == 5, "\(text(result))")
            #expect(try maw.openRecords().isEmpty)
            try expectNothingPrivateInTheLog()
            for line in try openLogLines() {
                for word in ["ftp", "javascript", "vnc", "x-apple"] {
                    #expect(!line.contains(word), "\(line)")
                }
            }
        }
    }

    /// Files and folders in the run's own directory, by absolute and relative paths, and each
    /// refusal of decision 13, by its real path on the Mac.
    @Test func opensSharedFilesAndRefusesTheRefusedOnes() async throws {
        try await maw.withClipboardAndOpener {
            try await maw.withMacDirectory { mac, linux in
                let fileManager = FileManager.default
                func make(
                    _ name: String, _ bytes: [UInt8] = Array("text\n".utf8), mode: Int = 0o644
                )
                    throws
                {
                    let url = mac.appending(path: name)
                    try Data(bytes).write(to: url)
                    try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
                }
                try make("doc ğ \(marker).txt")
                try make("run.command")
                try make("x.webloc")
                try make("cert.pem")
                try make("invite.ics")
                try make("Talk.key", Array("PK\u{3}\u{4}".utf8))
                try make("notes.txt", mode: 0o755)
                // A Mach-O header without an execute bit: a copy of /usr/bin/true, never run.
                try make("image.png", Array(try Data(contentsOf: URL(filePath: "/usr/bin/true"))))
                try fileManager.createDirectory(
                    at: mac.appending(path: "Tool.app/Contents"), withIntermediateDirectories: true)
                try fileManager.createDirectory(
                    at: mac.appending(path: "Folder"), withIntermediateDirectories: true)
                try fileManager.createSymbolicLink(
                    atPath: mac.appending(path: "away").path, withDestinationPath: "/etc/hosts")
                let real = String(cString: realpath(mac.path(percentEncoded: false), nil))

                let opened = try await maw.guestShell(
                    """
                    xdg-open "$(printf '%s/doc \\304\\237 %s.txt' '\(linux)' '\(marker)')"; echo "a=$?"
                    cd '\(linux)' && xdg-open "$(printf 'doc \\304\\237 %s.txt' '\(marker)')"; echo "b=$?"
                    xdg-open '\(linux)/Folder'; echo "c=$?"
                    xdg-open 'file://\(linux)/Folder'; echo "d=$?"
                    xdg-open '\(linux)/Talk.key'; echo "e=$?"
                    """)
                #expect(opened.output == "a=0\nb=0\nc=0\nd=0\ne=0\n", "\(text(opened))")
                // Byte for byte: String's == takes either normalization form for the other. The
                // name is the real one on the Mac: Foundation, which made the file, stores it
                // decomposed, and the daemon reports the path that realpath(3) gives.
                let document = String(
                    cString: realpath(
                        mac.appending(path: "doc ğ \(marker).txt").path(percentEncoded: false), nil)
                )
                let records = try maw.openRecords()
                let expectedOpened: [MawIntegration.OpenRecord] = [
                    .init(kind: "file", value: document),
                    .init(kind: "file", value: document),
                    .init(kind: "file", value: "\(real)/Folder"),
                    .init(kind: "file", value: "\(real)/Folder"),
                    .init(kind: "file", value: "\(real)/Talk.key"),
                ]
                let openedBytes: [[UInt8]] = records.map { Array("\($0.kind) \($0.value)".utf8) }
                let expectedBytes: [[UInt8]] = expectedOpened.map {
                    Array("\($0.kind) \($0.value)".utf8)
                }
                let openedHex: [String] = openedBytes.map { Self.hex($0) }
                #expect(openedBytes == expectedBytes, "\(openedHex)")

                let refused = try await maw.guestShell(
                    """
                    for name in run.command x.webloc cert.pem invite.ics notes.txt image.png Tool.app away none; do
                      xdg-open "\(linux)/$name"; echo "$name=$?"
                    done
                    echo private > /tmp/\(marker); xdg-open /tmp/\(marker); echo "tmp=$?"
                    """)
                #expect(
                    refused.output
                        == "run.command=4\nx.webloc=4\ncert.pem=4\ninvite.ics=4\nnotes.txt=4\n"
                        + "image.png=4\nTool.app=4\n"
                        + "away=4\nnone=2\ntmp=4\n", "\(text(refused))")
                for line in [
                    "run.command is a Terminal command or settings file; it is not opened",
                    "x.webloc is a location file",
                    "cert.pem is a certificate, a keychain, or a key store",
                    "invite.ics is a calendar file", "notes.txt is an executable",
                    "image.png is an executable", "Tool.app is an application or another bundle",
                    "away resolves outside the Mac's home directory",
                    "none: no such file or folder on the Mac",
                    "/tmp/\(marker) is not under /mnt/mac, so the Mac cannot open it",
                ] {
                    #expect(refused.standardError.contains(line), "\(line): \(text(refused))")
                }
                #expect(try maw.openRecords().count == 5)
                try expectNothingPrivateInTheLog([real, linux])
                for line in try openLogLines() {
                    for word in ["Folder", "Tool.app", "run.command", "/etc/hosts"] {
                        #expect(!line.contains(word), "\(line)")
                    }
                }
            }
        }
    }

    // MARK: An interactive shell

    /// Typed into an interactive shell, as a user does: pbcopy reading the terminal, pbpaste
    /// to it, a background job, Ctrl-Z with bg and fg, Ctrl-C, and a background job that writes
    /// with tostop set.
    @Test func runsInAnInteractiveShell() async throws {
        try await maw.withClipboardAndOpener {
            let session = try await shellSession()
            defer {
                session.type("exit\r")
            }
            // Typed text, ended by Ctrl-D.
            session.type("pbcopy; echo \"t=$?\"\r")
            #expect(try await waitForGuestProcess("pbcopy"))
            session.type("typed ğ \(marker)\r")
            session.type([0x04])
            #expect(await session.waitForOutput(containing: "t=0"), "\(session.output)")
            #expect(await pasteboardIs(Array("typed ğ \(marker)\n".utf8)))

            // To the terminal.
            session.type("pbpaste; echo \"p=$((1 + 1))\"\r")
            #expect(await session.waitForOutput(containing: "p=2"), "\(session.output)")
            #expect(session.output.contains("typed ğ \(marker)\r\n"), "\(session.output)")

            // A background job from a file.
            session.type(
                "printf 'bg \(marker)' > /tmp/in-\(marker); pbcopy < /tmp/in-\(marker) & wait $!; echo \"b=$?\"\r"
            )
            #expect(await session.waitForOutput(containing: "b=0"), "\(session.output)")
            #expect(await pasteboardIs(Array("bg \(marker)".utf8)))

            // Ctrl-Z, bg, and fg: the job stops, runs on without reading the terminal in the
            // background, and reads it again in the foreground.
            session.type("pbcopy\r")
            #expect(try await waitForGuestProcess("pbcopy"))
            session.type([0x1a])
            #expect(await session.waitForOutput(containing: "Stopped"), "\(session.output)")
            session.type("echo \"z=$?\"\r")
            #expect(await session.waitForOutput(containing: "z=148"), "\(session.output)")
            session.type("bg; jobs; echo \"jobs-$((1 + 1))\"\r")
            #expect(await session.waitForOutput(containing: "jobs-2"), "\(session.output)")
            #expect(session.output.contains("Running"), "\(session.output)")
            session.type("fg\r")
            // Typed before the job has the terminal, the text would go to the shell.
            #expect(try await waitForGuestProcess("pbcopy", foreground: true))
            session.type("after fg \(marker)\r")
            session.type([0x04])
            session.type("echo \"f=$?\"\r")
            #expect(await session.waitForOutput(containing: "f=0"), "\(session.output)")
            #expect(await pasteboardIs(Array("after fg \(marker)\n".utf8)))

            // Ctrl-C: status 130, and the clipboard as it was.
            session.type("pbcopy\r")
            #expect(try await waitForGuestProcess("pbcopy"))
            session.type("partial")
            session.type([0x03])
            session.type("echo \"c=$?\"\r")
            #expect(await session.waitForOutput(containing: "c=130"), "\(session.output)")
            #expect(await pasteboardIs(Array("after fg \(marker)\n".utf8)))

            // With tostop, a background pbpaste stops at its first write to the terminal, as a
            // Linux program does, and prints once it is in the foreground.
            // Waits for the job's state itself, within 10 seconds, not for a time.
            session.type(
                "stty tostop; pbpaste & for i in $(seq 100); do jobs | grep -q Stopped && break;"
                    + " sleep 0.1; done; jobs -l; echo \"tostop-$((1 + 1))\"\r")
            #expect(await session.waitForOutput(containing: "tostop-2"), "\(session.output)")
            #expect(session.output.contains("Stopped (tty output)"), "\(session.output)")
            session.type("fg; stty -tostop; echo \"g=$?\"\r")
            #expect(await session.waitForOutput(containing: "g=0"), "\(session.output)")
            #expect(
                session.output.components(separatedBy: "after fg \(marker)").count >= 3,
                "\(session.output)")
            try expectNothingPrivateInTheLog()
        }
    }
}
