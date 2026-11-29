import Darwin
import Foundation
import Testing

/// The measurements of Mac programs from Linux (prompts/09-interop.md, "Speed targets", pull
/// request A). They run only through scripts/measure-interop.sh, which sets `MAW_MEASURE=1`,
/// never with the other integration tests. The Mac programs are `/usr/bin/true`, `/bin/cat`,
/// and a copy of `/usr/bin/true` in the run's own directory.
@Suite(
    .tags(.integration),
    .enabled(
        if: MawIntegration.isEnabled && MawIntegration.environment["MAW_MEASURE"] == "1",
        "The measurements run only through scripts/measure-interop.sh."),
    .serialized,
    .timeLimit(.minutes(60))
)
struct InteropMeasurements {
    static let runs = 5
    static let gibibyte = 1_073_741_824.0

    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    @discardableResult
    static func report(
        _ what: String, _ values: [Double], unit: String = "ms", higherIsFaster: Bool = false
    ) -> Double {
        ForwardingMeasurements.report(what, values, unit: unit, higherIsFaster: higherIsFaster)
    }

    /// The median, in milliseconds, of 20 runs of `command` in a guest shell, each timed in the
    /// guest from before its start to its exit status, after 3 runs to warm up.
    func guestMedian(_ command: String) async throws -> Double {
        let result = try await maw.guestShell(
            """
            for i in 1 2 3; do \(command) < /dev/null; done
            for i in $(seq 20); do
              s=$(date +%s%N); \(command) < /dev/null; e=$(date +%s%N); echo "t $(( (e - s) / 1000 ))"
            done
            """)
        let times = result.lines.compactMap { line -> Double? in
            line.hasPrefix("t ") ? Double(line.dropFirst(2)).map { $0 / 1000 } : nil
        }
        try #require(times.count == 20, "\(result.output)\(result.standardError)")
        return ForwardingMeasurements.median(times)
    }

    /// The median, in milliseconds, of 20 runs of `command` typed into an interactive guest
    /// shell, as a user types it: its standard input and output are the session's terminal, so a
    /// Mac program runs in terminal mode. Each is timed in the guest, after 3 runs to warm up.
    func terminalMedian(_ command: String) async throws -> Double {
        let session = try maw.interactive(["-d", maw.distribution])
        try #require(
            await session.waitForPrompt(user: maw.user, host: maw.hostname(of: maw.distribution)))
        // The end marker is computed, so that the echo of the typed line does not contain it.
        session.type(
            "for i in 1 2 3; do \(command); done; for i in $(seq 20); do s=$(date +%s%N);"
                + " \(command); e=$(date +%s%N); echo \"t $(( (e - s) / 1000 ))\"; done;"
                + " echo \"measured-$((20 + 1))-end\"\r")
        try #require(
            await session.waitForOutput(containing: "measured-21-end", timeout: .seconds(120)),
            "\(session.output)")
        let times = session.output.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .compactMap { line -> Double? in
                line.hasPrefix("t ") ? Double(line.dropFirst(2)).map { $0 / 1000 } : nil
            }
        try #require(times.count == 20, "\(session.output)")
        session.type("exit\r")
        _ = await session.waitForExit(timeout: .seconds(30))
        return ForwardingMeasurements.median(times)
    }

    /// A warm `mac /usr/bin/true` to its exit status, in pipe mode from a guest shell whose
    /// standard input is `/dev/null`, and in terminal mode from an interactive shell, as a user
    /// types it, alternating (target: under 30 ms in each mode).
    @Test func measuresAWarmMacTrue() async throws {
        var pipes: [Double] = []
        var terminals: [Double] = []
        for _ in 1...Self.runs {
            pipes.append(try await guestMedian("mac /usr/bin/true"))
            terminals.append(try await terminalMedian("mac /usr/bin/true"))
        }
        let pipe = Self.report(
            "a warm mac /usr/bin/true in pipe mode, median of 20 per run (target: under 30 ms)",
            pipes)
        let terminal = Self.report(
            "a warm mac /usr/bin/true in terminal mode, median of 20 per run (target: under 30 ms)",
            terminals)
        #expect(pipe < 30)
        #expect(terminal < 30)
    }

    /// A copy of `/usr/bin/true` under /mnt/mac through the binfmt_misc entry, against `mac`.
    @Test func measuresTheBinfmtCopyAgainstMac() async throws {
        try await maw.withMacDirectory { mac, linux in
            try FileManager.default.copyItem(
                at: URL(filePath: "/usr/bin/true"), to: mac.appending(path: "true-copy"))
            var copies: [Double] = []
            var launched: [Double] = []
            for _ in 1...Self.runs {
                copies.append(try await guestMedian("'\(linux)/true-copy'"))
                launched.append(try await guestMedian("mac /usr/bin/true"))
            }
            let copy = Self.report(
                "a copy of /usr/bin/true under /mnt/mac, through binfmt_misc, median of 20", copies)
            let direct = Self.report("mac /usr/bin/true in the same runs, median of 20", launched)
            print(
                "measurement: the binfmt_misc entry adds \(String(format: "%.3f", copy - direct))"
                    + " ms against mac")
        }
    }

    /// 1 GiB through a Mac `/bin/cat`, guest to guest, against `maw -e cat`.
    @Test func measuresAGibibyteThroughMacCat() async throws {
        var through: [Double] = []
        var session: [Double] = []
        for _ in 1...Self.runs {
            let result = try await maw.guestShell(
                """
                s=$(date +%s%N); head -c 1073741824 /dev/zero | mac /bin/cat > /dev/null; e=$(date +%s%N)
                echo "t $(( (e - s) / 1000 ))"
                """, timeout: .seconds(300))
            let line = try #require(result.lines.first { $0.hasPrefix("t ") }, "\(result.output)")
            let seconds = try #require(Double(line.dropFirst(2))) / 1_000_000
            through.append(Self.gibibyte / seconds / 1_000_000)
            session.append(try await sessionThroughput())
        }
        Self.report(
            "1 GiB through a Mac /bin/cat, guest to guest", through, unit: "MB/s",
            higherIsFaster: true)
        Self.report(
            "1 GiB through maw -e cat, Mac to guest to Mac", session, unit: "MB/s",
            higherIsFaster: true)
    }

    /// `maw -e cat` with 1 GiB of zeros on its standard input, written by this process, to its
    /// end of output, in MB/s.
    func sessionThroughput() async throws -> Double {
        let process = Process()
        process.executableURL = maw.maw
        process.arguments = ["-d", maw.distribution, "-e", "cat"]
        process.environment = maw.mawEnvironment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let started = ContinuousClock.now
        try process.run()
        let writer = input.fileHandleForWriting
        Thread.detachNewThread {
            let chunk = Data(count: 1 << 20)
            for _ in 0..<1024 { try? writer.write(contentsOf: chunk) }
            try? writer.close()
        }
        var received = 0
        let reader = output.fileHandleForReading
        while let data = try reader.read(upToCount: 1 << 20), !data.isEmpty {
            received += data.count
        }
        process.waitUntilExit()
        let seconds = (ContinuousClock.now - started).fractionalMilliseconds / 1000
        try #require(received == 1 << 30, "received \(received) bytes")
        return Self.gibibyte / seconds / 1_000_000
    }

    /// The agent's CPU time per minute on an idle machine, with interop and with
    /// `mawd serve --without-interop`.
    @Test func measuresTheAgentsIdleCost() async throws {
        defer { try? maw.reinstallDaemon() }
        var costs: [Bool: [Double]] = [true: [], false: []]
        let read = "cut -d' ' -f14,15 /proc/$(pidof maw-agent | cut -d' ' -f1)/stat"
        for _ in 1...Self.runs {
            for interop in [true, false] {
                if interop {
                    try maw.reinstallDaemon()
                } else {
                    try await maw.registerDaemon(["--without-interop"])
                }
                _ = try await maw.run(["--terminate", maw.distribution])
                let keeper = try maw.start(["-d", maw.distribution, "-e", "sleep", "600"])
                defer { keeper.signal(SIGTERM) }
                try await Task.sleep(for: .seconds(10))
                func ticks() async throws -> Double {
                    let result = try await maw.guestShell(read, root: true)
                    let parts = result.output.split(whereSeparator: \.isWhitespace)
                        .compactMap { Double($0) }
                    try #require(parts.count == 2, "\(result.output)\(result.standardError)")
                    return parts[0] + parts[1]
                }
                let before = try await ticks()
                try await Task.sleep(for: .seconds(60))
                let after = try await ticks()
                // USER_HZ is 100: a tick is 10 ms.
                costs[interop]?.append((after - before) * 10)
                keeper.signal(SIGTERM)
                _ = await keeper.waitForExit(timeout: .seconds(30))
            }
        }
        let with = Self.report(
            "the guest agent's CPU time per minute on an idle machine, with interop",
            costs[true] ?? [])
        let without = Self.report(
            "the same with mawd serve --without-interop, as on main", costs[false] ?? [])
        print(
            "measurement: interop adds \(String(format: "%.0f", with - without)) ms of the"
                + " agent's CPU time per minute")
    }

    /// Cold start to a prompt, with interop and with `mawd serve --without-interop`,
    /// alternating (target: adds under 20 ms to the median).
    @Test func measuresColdStartToAPrompt() async throws {
        defer { try? maw.reinstallDaemon() }
        var times: [Bool: [Double]] = [true: [], false: []]
        for _ in 1...Self.runs {
            for interop in [true, false] {
                if interop {
                    try maw.reinstallDaemon()
                } else {
                    try await maw.registerDaemon(["--without-interop"])
                }
                _ = try await maw.run(["--status"])
                _ = try await maw.run(["--terminate", maw.distribution])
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
            "measurement: interop adds \(String(format: "%.0f", with - without)) ms to the"
                + " median cold start to a prompt (target: under 20 ms)")
        #expect(with - without < 20)
    }
}
