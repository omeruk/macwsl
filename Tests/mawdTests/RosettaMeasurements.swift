import CryptoKit
import Foundation
import MawCore
import MawVirtualization
import Testing

/// The measurements of Rosetta (prompts/10-rosetta.md, "Speed targets"). They run only through
/// scripts/measure-rosetta.sh, which sets `MAW_MEASURE=1`, never with the other integration
/// tests. The x86_64 program is the hand-written fixture, timed against its arm64 counterpart,
/// both copied into the run's own directory.
@Suite(
    .tags(.integration),
    .enabled(
        if: MawIntegration.isEnabled && MawIntegration.environment["MAW_MEASURE"] == "1",
        "The measurements run only through scripts/measure-rosetta.sh."),
    .serialized,
    .timeLimit(.minutes(60))
)
struct RosettaMeasurements {
    static let runs = 5

    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    @discardableResult
    static func report(_ what: String, _ values: [Double], unit: String = "ms") -> Double {
        ForwardingMeasurements.report(what, values, unit: unit)
    }

    /// Cold start to a prompt, with Rosetta's share and entry and with
    /// `mawd serve --without-rosetta`, alternating (target: adds under 20 ms to the median).
    @Test func measuresColdStartToAPrompt() async throws {
        defer { try? maw.reinstallDaemon() }
        var times: [Bool: [Double]] = [true: [], false: []]
        // Shutdowns that ended with Virtualization.framework's stop request instead of the
        // agent's, as some soon after a boot do (docs/known-limitations.md, phase 12b).
        var stopRequests: [Bool: Int] = [true: 0, false: 0]
        for _ in 1...Self.runs {
            for rosetta in [true, false] {
                if rosetta {
                    try maw.reinstallDaemon()
                } else {
                    try await maw.registerDaemon(["--without-rosetta"])
                }
                _ = try await maw.run(["--status"])
                _ = try await maw.run(["--terminate", maw.distribution])
                try await Task.sleep(for: .seconds(2))
                let started = ContinuousClock.now
                let session = try maw.interactive(["-d", maw.distribution])
                #expect(
                    await session.waitForPrompt(
                        user: maw.user, host: maw.hostname(of: maw.distribution)))
                times[rosetta]?.append((ContinuousClock.now - started).fractionalMilliseconds)
                session.type("exit\r")
                _ = await session.waitForExit(timeout: .seconds(30))
            }
        }
        let with = Self.report("cold start to a prompt, with Rosetta", times[true] ?? [])
        let without = Self.report(
            "cold start to a prompt, with mawd serve --without-rosetta", times[false] ?? [])
        print(
            "measurement: Rosetta adds \(String(format: "%.1f", with - without)) ms to the"
                + " median cold start to a prompt (target: under 20 ms)")
        #expect(with - without < 20)
    }

    /// The fixture against its arm64 counterpart, each from `execve` to its exit status in the
    /// guest: its first run after a boot, and the median and slowest of 20 warm runs, in 5 boots.
    @Test func measuresTheFixture() async throws {
        try await maw.withMacDirectory { mac, linux in
            let sums = try String(
                contentsOf: RosettaIntegrationTests.fixtures.appending(path: "SHA256SUMS"),
                encoding: .utf8)
            for name in ["x86_64-fixture", "arm64-counterpart"] {
                let data = try Data(
                    contentsOf: RosettaIntegrationTests.fixtures.appending(path: name))
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                try #require(sums.contains("\(digest)  \(name)"))
                try data.write(to: mac.appending(path: name))
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o755],
                    ofItemAtPath: mac.appending(path: name).path(percentEncoded: false))
            }
            var first: [String: [Double]] = [:]
            var warm: [String: [Double]] = [:]
            for _ in 1...Self.runs {
                _ = try await maw.run(["--terminate", maw.distribution])
                try await Task.sleep(for: .seconds(2))
                let result = try await maw.guestShell(
                    """
                    i=0
                    while [ "$(systemctl is-active systemd-binfmt)" != active ] && [ $i -lt 100 ]; do
                      i=$((i + 1)); sleep 0.1
                    done
                    for p in x86_64-fixture arm64-counterpart; do
                      cp \(linux)/$p /tmp/maw-measure-$p; chmod 755 /tmp/maw-measure-$p
                    done
                    for p in x86_64-fixture arm64-counterpart; do
                      s=$(date +%s%N); /tmp/maw-measure-$p > /dev/null; e=$(date +%s%N)
                      echo "first $p $(( (e - s) / 1000 ))"
                    done
                    for p in x86_64-fixture arm64-counterpart; do
                      for i in $(seq 20); do
                        s=$(date +%s%N); /tmp/maw-measure-$p > /dev/null; e=$(date +%s%N)
                        echo "warm $p $(( (e - s) / 1000 ))"
                      done
                    done
                    rm -f /tmp/maw-measure-*
                    """)
                for line in result.lines {
                    let fields = line.split(separator: " ")
                    guard fields.count == 3, let microseconds = Double(fields[2]) else { continue }
                    let name = String(fields[1])
                    if fields[0] == "first" {
                        first[name, default: []].append(microseconds / 1000)
                    } else {
                        warm[name, default: []].append(microseconds / 1000)
                    }
                }
            }
            for name in ["x86_64-fixture", "arm64-counterpart"] {
                Self.report("\(name), first run after a boot", first[name] ?? [])
                let medians = (warm[name] ?? []).chunked(20).map(ForwardingMeasurements.median)
                Self.report("\(name), median of 20 warm runs per boot", medians)
                Self.report(
                    "\(name), slowest warm run per boot",
                    (warm[name] ?? []).chunked(20).map { $0.max() ?? 0 })
            }
        }
    }

    /// `availability`, which the daemon asks at each start and each status request, timed
    /// here in the same process kind: 20 calls, median and slowest.
    @Test func measuresAvailability() {
        let platform = SystemRosettaPlatform()
        var times: [Double] = []
        for _ in 1...20 {
            let started = ContinuousClock.now
            _ = platform.availability()
            times.append((ContinuousClock.now - started).fractionalMilliseconds * 1000)
        }
        Self.report("availability, 20 calls", times, unit: "µs")
    }

    /// A clean shutdown, from `maw --terminate` to the machine's stop as the daemon logs it,
    /// with Rosetta's share and entry and with `mawd serve --without-rosetta`, alternating
    /// (pull request 48, note 10).
    @Test func measuresShutdown() async throws {
        defer { try? maw.reinstallDaemon() }
        var times: [Bool: [Double]] = [true: [], false: []]
        // Shutdowns that ended with Virtualization.framework's stop request instead of the
        // agent's, as some soon after a boot do (docs/known-limitations.md, phase 12b).
        var stopRequests: [Bool: Int] = [true: 0, false: 0]
        for _ in 1...Self.runs {
            for rosetta in [true, false] {
                if rosetta {
                    try maw.reinstallDaemon()
                } else {
                    try await maw.registerDaemon(["--without-rosetta"])
                }
                _ = try await maw.run(["--terminate", maw.distribution])
                _ = try await maw.guestShell("true")
                let terminate = try await maw.run(["--terminate", maw.distribution])
                #expect(terminate.status == 0)
                let line = try maw.daemonLogLines(since: "\(maw.distribution): stopped")
                    .first { $0.contains("shutdown: clean after") }
                if let line,
                    let milliseconds = Double(
                        line.split(separator: " ").drop { $0 != "after" }.dropFirst().first ?? "")
                {
                    times[rosetta]?.append(milliseconds)
                    if line.contains("via a stop request") {
                        stopRequests[rosetta, default: 0] += 1
                    }
                } else {
                    Issue.record("no clean shutdown: \(line ?? "no line")")
                }
            }
        }
        Self.report("clean shutdown, with Rosetta", times[true] ?? [])
        Self.report("clean shutdown, with mawd serve --without-rosetta", times[false] ?? [])
        for (rosetta, label) in [
            (true, "with Rosetta"), (false, "with mawd serve --without-rosetta"),
        ] {
            print(
                "measurement: clean shutdown, \(label): \(stopRequests[rosetta] ?? 0) of"
                    + " \(times[rosetta]?.count ?? 0) ended with the stop request, not the agent")
        }
    }
}

extension Array {
    /// The elements in consecutive slices of `size`.
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
