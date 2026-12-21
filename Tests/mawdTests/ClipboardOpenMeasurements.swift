import Darwin
import Foundation
import Testing

/// The measurements of the clipboard and open (prompts/09-interop.md, "Speed targets", pull
/// request B). They run only through scripts/measure-clipboard-open.sh, which sets
/// `MAW_MEASURE=1`, never with the other integration tests. They use the test daemon's
/// pasteboard of the run's own name and its recording opener: nothing touches the owner's
/// clipboard or opens anything on the Mac. Each time is taken in the guest, with `date +%s%N`
/// before the command and after its exit status, which follows the daemon's write or open.
@Suite(
    .tags(.integration),
    .enabled(
        if: MawIntegration.isEnabled && MawIntegration.environment["MAW_MEASURE"] == "1",
        "The measurements run only through scripts/measure-clipboard-open.sh."),
    .serialized,
    .timeLimit(.minutes(60))
)
struct ClipboardOpenMeasurements {
    static let runs = 5
    /// `NSWorkspace.open` of an https URL from the daemon, Part 1 of the phase (decision record
    /// 0026): the part of `xdg-open` that the recording opener leaves out.
    static let workspaceOpen = 57.2
    /// Pull request A's official difference in the cold start, run 2 (decision record 0025).
    static let officialColdStartDifferenceOfA = -4.0

    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    @discardableResult
    static func report(_ what: String, _ values: [Double]) -> Double {
        ForwardingMeasurements.report(what, values)
    }

    /// The median, in milliseconds, of 20 runs of `command` from a guest shell whose terminals
    /// are pipes, each timed in the guest, after 3 runs to warm up.
    func pipeMedian(_ command: String) async throws -> Double {
        let result = try await maw.guestShell(
            """
            for i in 1 2 3; do \(command); done
            for i in $(seq 20); do
              s=$(date +%s%N); \(command) || echo "failed with $?"; e=$(date +%s%N)
              echo "t $(( (e - s) / 1000 ))"
            done
            """)
        // A command that fails at once would pass for a fast one.
        try #require(
            !result.output.contains("failed with"), "\(result.output)\(result.standardError)")
        let times = MawIntegration.timedLines(result.output)
        try #require(times.count == 20, "\(result.output)\(result.standardError)")
        return ForwardingMeasurements.median(times)
    }

    /// The same, typed into an interactive guest shell (`MawIntegration.terminalTimes`).
    func terminalMedian(_ command: String) async throws -> Double {
        ForwardingMeasurements.median(try await maw.terminalTimes(of: command, count: 20))
    }

    /// `pbcopy` of 1 KiB from the guest, to its exit status, which the client reports once the
    /// daemon has written the text to the pasteboard (target: under 50 ms).
    @Test func measuresPbcopyOf1KiB() async throws {
        try await maw.withClipboardAndOpener {
            // /var/tmp: the distribution empties /tmp in the moments after a cold boot
            // (docs/known-limitations.md), and the restart of the test daemon is one.
            let file = "/var/tmp/\(MawIntegration.privateMarker)1k"
            let made = try await maw.guestShell("head -c 1024 /dev/zero | tr '\\0' m > \(file)")
            try #require(made.status == 0, "\(made.standardError)")
            var pipes: [Double] = []
            var terminals: [Double] = []
            for _ in 1...Self.runs {
                let present = try await maw.guestShell("test -s \(file) && echo present")
                try #require(present.output == "present\n", "the input file is gone")
                pipes.append(try await pipeMedian("pbcopy < \(file)"))
                terminals.append(try await terminalMedian("pbcopy < \(file)"))
                #expect(await maw.pasteboardBytes()?.count == 1024)
            }
            let pipe = Self.report(
                "pbcopy of 1 KiB from a guest shell, median of 20 per run (target: under 50 ms)",
                pipes)
            let terminal = Self.report(
                "pbcopy of 1 KiB typed into a guest shell, median of 20 per run (target: under"
                    + " 50 ms)", terminals)
            #expect(pipe < 50)
            #expect(terminal < 50)
        }
    }

    /// `pbpaste` of 1 MiB in the guest, to its exit status (target: under 100 ms).
    @Test func measuresPbpasteOf1MiB() async throws {
        try await maw.withClipboardAndOpener {
            await maw.setPasteboard(String(repeating: "m", count: 1 << 20))
            let check = try await maw.guestShell("pbpaste | wc -c")
            try #require(check.output == "1048576\n", "\(check.output)\(check.standardError)")
            var pipes: [Double] = []
            var terminals: [Double] = []
            for _ in 1...Self.runs {
                pipes.append(try await pipeMedian("pbpaste > /dev/null"))
                terminals.append(try await terminalMedian("pbpaste > /dev/null"))
            }
            let pipe = Self.report(
                "pbpaste of 1 MiB in a guest shell, median of 20 per run (target: under 100 ms)",
                pipes)
            let terminal = Self.report(
                "pbpaste of 1 MiB typed into a guest shell, median of 20 per run (target: under"
                    + " 100 ms)", terminals)
            #expect(pipe < 100)
            #expect(terminal < 100)
        }
    }

    /// `xdg-open https://…` to its exit status, through the recording opener, plus Part 1's
    /// `NSWorkspace.open`, which the recording opener leaves out (target: under 200 ms).
    @Test func measuresXdgOpenOfAURL() async throws {
        try await maw.withClipboardAndOpener {
            let command = "xdg-open https://example.com/\(MawIntegration.privateMarker)measure"
            var pipes: [Double] = []
            var terminals: [Double] = []
            for _ in 1...Self.runs {
                pipes.append(try await pipeMedian(command))
                terminals.append(try await terminalMedian(command))
            }
            let pipe = Self.report(
                "xdg-open of an https URL to the recording opener, from a guest shell, median of"
                    + " 20 per run", pipes)
            let terminal = Self.report(
                "xdg-open of an https URL to the recording opener, typed into a guest shell,"
                    + " median of 20 per run", terminals)
            for (mode, median) in [("from a guest shell", pipe), ("typed", terminal)] {
                let sum = median + Self.workspaceOpen
                print(
                    "measurement: xdg-open \(mode), \(String(format: "%.3f", median)) ms plus Part"
                        + " 1's NSWorkspace.open of \(Self.workspaceOpen) ms: "
                        + "\(String(format: "%.3f", sum)) ms (target: under 200 ms)")
                #expect(sum < 200)
            }
            #expect(try maw.openRecords().count == Self.runs * 2 * 23)
        }
    }

    /// Cold start to a prompt, with interop and with `mawd serve --without-interop`,
    /// alternating; the difference is reported beside pull request A's official one, from a
    /// different run (target: adds under 20 ms to the median).
    @Test func measuresColdStartToAPrompt() async throws {
        defer { try? maw.reinstallDaemon() }
        var times: [Bool: [Double]] = [true: [], false: []]
        for _ in 1...Self.runs {
            for interop in [true, false] {
                try await maw.registerDaemon(interop ? [] : ["--without-interop"])
                _ = try await maw.run(["--status"])
                _ = try await maw.run(["--terminate", maw.distribution, "--force"])
                try await Task.sleep(for: .seconds(2))
                let started = ContinuousClock.now
                let session = try maw.interactive(["-d", maw.distribution])
                #expect(
                    await session.waitForPrompt(
                        user: maw.user, host: maw.hostname(of: maw.distribution)))
                times[interop]?.append((ContinuousClock.now - started).fractionalMilliseconds)
                session.type("exit\r")
                _ = await session.waitForExit(timeout: .seconds(30))
            }
        }
        let with = Self.report("cold start to a prompt, with interop", times[true] ?? [])
        let without = Self.report(
            "cold start to a prompt, with mawd serve --without-interop", times[false] ?? [])
        print(
            "measurement: interop adds \(String(format: "%.3f", with - without)) ms to the median"
                + " cold start to a prompt (target: under 20 ms); pull request A's official run 2"
                + " gave \(String(format: "%.0f", Self.officialColdStartDifferenceOfA)) ms, in a"
                + " different run")
        #expect(with - without < 20)
    }
}
