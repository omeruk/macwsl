import Foundation
import MawCore
import MawDaemonKit
import MawVirtualization
import Testing

/// The measurements of the global settings (docs/decisions/0029-settings.md). They run only
/// with `MAW_MEASURE=1 scripts/integration-test.sh --filter SettingsMeasurements`, never with
/// the other integration tests; phase 12 has no scripts/measure-settings.sh, by the owner's
/// decision. Every file they use is the test daemon's settings file in the run's log
/// directory, never `~/.mawconfig`.
@Suite(
    .tags(.integration),
    .enabled(
        if: MawIntegration.isEnabled && MawIntegration.environment["MAW_MEASURE"] == "1",
        "The measurements run only with MAW_MEASURE=1."),
    .serialized,
    .timeLimit(.minutes(60))
)
struct SettingsMeasurements {
    static let runs = 5

    /// Every setting, each at this Mac's default, so that the machine is the same as without
    /// the file and only the reading of the file differs.
    static let everySetting = """
        # Every setting at its default.
        [maw]
        memory = \(VMConfiguration.distributionResources().memorySize.bytes >> 20)MB
        processors = \(VMConfiguration.distributionResources().cpuCount)
        swap = 0
        vmIdleTimeout = 60s
        daemonIdleTimeout = 300s
        diskSync = full
        macShare = readWrite
        localhostForwarding = true
        dnsTunneling = true
        interop = true
        rosetta = true

        """

    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    @discardableResult
    static func report(_ what: String, _ values: [Double], unit: String = "ms") -> Double {
        ForwardingMeasurements.report(what, values, unit: unit)
    }

    func writeSettings(_ text: String?) throws {
        if let text {
            try Data(text.utf8).write(to: maw.settingsFile)
        } else {
            try? FileManager.default.removeItem(at: maw.settingsFile)
        }
    }

    /// Reading and parsing a file that sets every setting, as each machine's start does, in
    /// this process's debug build: the first read, and 200 more (target: under 2 ms at the
    /// median).
    @Test func measuresTheParse() throws {
        try writeSettings(Self.everySetting)
        defer { try? writeSettings(nil) }
        let reader = SettingsReader(file: maw.settingsFile, displayName: "settings")
        var times: [Double] = []
        for _ in 0...200 {
            let started = ContinuousClock.now
            let file = reader.read()
            times.append((ContinuousClock.now - started).fractionalMilliseconds)
            #expect(file.errors.isEmpty && file.warnings.isEmpty)
        }
        print("measurement: the first read and parse, \(String(format: "%.3f", times[0])) ms")
        let median = Self.report("read and parse of every setting", Array(times.dropFirst()))
        #expect(median < 2, "the median read and parse took \(median) ms")
    }

    /// Cold start to a prompt with a file that sets every setting at its default, against none,
    /// alternating (report).
    @Test func measuresColdStartWithTheFile() async throws {
        defer { try? writeSettings(nil) }
        var times: [Bool: [Double]] = [true: [], false: []]
        for _ in 1...Self.runs {
            for withFile in [true, false] {
                try writeSettings(withFile ? Self.everySetting : nil)
                _ = try await maw.run(["--terminate", maw.distribution, "--force"])
                try await Task.sleep(for: .seconds(2))
                let started = ContinuousClock.now
                let session = try maw.interactive(["-d", maw.distribution])
                #expect(
                    await session.waitForPrompt(
                        user: maw.user, host: maw.hostname(of: maw.distribution)))
                times[withFile]?.append((ContinuousClock.now - started).fractionalMilliseconds)
                session.type("exit\r")
                _ = await session.waitForExit(timeout: .seconds(30))
            }
        }
        let with = Self.report("cold start to a prompt, with the file", times[true] ?? [])
        let without = Self.report("cold start to a prompt, without a file", times[false] ?? [])
        print(
            "measurement: the file adds \(String(format: "%.1f", with - without)) ms to the "
                + "median cold start")
    }

    /// Cold start to a prompt with `macShare = readOnly` and with `folders` of two folders,
    /// against `readWrite`, alternating, each sharing a directory of the run's own (report).
    @Test func measuresColdStartWithEachShare() async throws {
        let home = maw.logDirectory.appending(path: "measure-home", directoryHint: .isDirectory)
        for folder in ["alpha", "beta"] {
            try FileManager.default.createDirectory(
                at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        let path = home.path(percentEncoded: false)
        try await maw.registerDaemon([
            "--mac-share-home", path.hasSuffix("/") ? String(path.dropLast()) : path,
        ])
        defer {
            try? writeSettings(nil)
            try? maw.reinstallDaemon()
        }
        let shares = [
            ("readWrite", "[maw]\nmacShare = readWrite\n"),
            ("readOnly", "[maw]\nmacShare = readOnly\n"),
            ("folders", "[maw]\nmacShare = folders\nmacShareFolders = alpha, beta\n"),
        ]
        var times: [String: [Double]] = [:]
        for _ in 1...Self.runs {
            for (name, settings) in shares {
                try writeSettings(settings)
                _ = try await maw.run(["--terminate", maw.distribution, "--force"])
                try await Task.sleep(for: .seconds(2))
                let started = ContinuousClock.now
                let session = try maw.interactive(["-d", maw.distribution])
                #expect(
                    await session.waitForPrompt(
                        user: maw.user, host: maw.hostname(of: maw.distribution)))
                times[name, default: []].append(
                    (ContinuousClock.now - started).fractionalMilliseconds)
                session.type("exit\r")
                _ = await session.waitForExit(timeout: .seconds(30))
            }
        }
        let readWrite = Self.report("cold start to a prompt, readWrite", times["readWrite"] ?? [])
        for name in ["readOnly", "folders"] {
            let median = Self.report("cold start to a prompt, \(name)", times[name] ?? [])
            print(
                "measurement: \(name) adds \(String(format: "%.1f", median - readWrite)) ms to "
                    + "the median cold start")
        }
    }

    /// Cold start of `maw -e true` and to a prompt with the sessions' wait for systemd-binfmt
    /// against without it, alternating, so that the Mac's state affects both alike
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 8; target: the wait adds
    /// at most 50 ms to each median).
    @Test func measuresColdStartWithTheSessionHold() async throws {
        defer { try? maw.reinstallDaemon() }
        var commands: [Bool: [Double]] = [true: [], false: []]
        var prompts: [Bool: [Double]] = [true: [], false: []]
        /// The machine stopped and the daemon running, as for the project's cold start.
        func stop() async throws {
            _ = try await maw.run(["--terminate", maw.distribution, "--force"])
            try await Task.sleep(for: .seconds(2))
        }
        // Twenty of each: the wait is near the target, and single cold starts differ by as much.
        for _ in 1...(Self.runs * 4) {
            for holds in [true, false] {
                try await maw.registerDaemon(holds ? [] : ["--without-session-hold"])
                _ = try await maw.run(["--status"])
                try await stop()
                let command = try await maw.timed(["-d", maw.distribution, "-e", "true"])
                #expect(command.status == 0)
                commands[holds]?.append(command.milliseconds)
                try await stop()
                let started = ContinuousClock.now
                let session = try maw.interactive(["-d", maw.distribution])
                #expect(
                    await session.waitForPrompt(
                        user: maw.user, host: maw.hostname(of: maw.distribution)))
                prompts[holds]?.append((ContinuousClock.now - started).fractionalMilliseconds)
                session.type("exit\r")
                _ = await session.waitForExit(timeout: .seconds(30))
            }
        }
        for (what, times) in [("maw -e true", commands), ("maw to a prompt", prompts)] {
            let with = Self.report("cold start of \(what), with the wait", times[true] ?? [])
            let without = Self.report("cold start of \(what), without it", times[false] ?? [])
            print(
                "measurement: the wait adds \(String(format: "%.1f", with - without)) ms to the "
                    + "median cold start of \(what) (target: at most 50 ms)")
        }
    }

    /// A warm `maw -- true` with the file against without it: no session reads the file, so
    /// they should not differ beyond the noise (report).
    @Test func measuresAWarmCommandWithTheFile() async throws {
        defer { try? writeSettings(nil) }
        _ = try await maw.session(["-e", "true"])
        var times: [Bool: [Double]] = [true: [], false: []]
        for _ in 1...(Self.runs * 4) {
            for withFile in [true, false] {
                try writeSettings(withFile ? Self.everySetting : nil)
                let result = try await maw.timed(["-d", maw.distribution, "--", "true"])
                #expect(result.status == 0)
                times[withFile]?.append(result.milliseconds)
            }
        }
        Self.report("warm maw -- true, with the file", times[true] ?? [])
        Self.report("warm maw -- true, without a file", times[false] ?? [])
    }

    /// 1,000 files of 4 KiB, each flushed with `fsync`, in the guest's `/var/tmp`, with
    /// `diskSync = full` and `diskSync = fsync`, alternating (report).
    @Test func measuresDiskSynchronization() async throws {
        defer { try? writeSettings(nil) }
        let script = """
            d=/var/tmp/maw-disk-sync; rm -rf $d; mkdir -p $d
            start=$(date +%s%N)
            i=0; while [ $i -lt 1000 ]; do
              dd if=/dev/zero of=$d/$i bs=4k count=1 conv=fsync status=none; i=$((i+1))
            done
            end=$(date +%s%N); rm -rf $d
            echo $(( (end - start) / 1000000 ))
            """
        var times: [String: [Double]] = ["full": [], "fsync": []]
        for _ in 1...Self.runs {
            for mode in ["full", "fsync"] {
                try writeSettings("[maw]\ndiskSync = \(mode)\n")
                _ = try await maw.run(["--terminate", maw.distribution, "--force"])
                try await Task.sleep(for: .seconds(2))
                let result = try await maw.guestShell(script, timeout: .seconds(600))
                #expect(result.status == 0, "\(result.standardError)")
                if let milliseconds = Double(
                    result.output.trimmingCharacters(in: .whitespacesAndNewlines))
                {
                    times[mode]?.append(milliseconds)
                }
            }
        }
        _ = try await maw.run(["--terminate", maw.distribution, "--force"])
        Self.report("1,000 flushed files, diskSync = full", times["full"] ?? [])
        Self.report("1,000 flushed files, diskSync = fsync", times["fsync"] ?? [])
    }

    /// The guest's clock after a simulated sleep of 30 s
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decisions 16 and 17), five times:
    /// the offset read within 1 s of the resume (target: under 50 ms), and the time from the
    /// resume to the agent's correction (reported). Each offset is the guest's time, read
    /// through an open session, less the midpoint of two Mac readings that bracket it; half
    /// their difference is its uncertainty, and the target holds when the offset's size plus
    /// that uncertainty is under 50 ms.
    @Test func measuresTheClockAfterASimulatedSleep() async throws {
        let reader = try await maw.clockReader()
        var offsets: [Double] = []
        var bounds: [Double] = []
        var corrections: [Double] = []
        var readings: [Double] = []
        for run in 1...Self.runs {
            let before = try await reader.read()
            let result = try await maw.simulateSleep(seconds: SleepIntegrationTests.sleepSeconds)
                .get()
            let reading = try await reader.read()
            let correction = try #require(result.correctionMilliseconds, "the agent was not asked")
            let sinceResume =
                Double(reading.uptimeNanoseconds - result.resumedAtUptimeNanoseconds) / 1e6
            print(
                "measurement: run \(run): before, \(before); paused for "
                    + "\(result.pausedMilliseconds) ms; after, \(reading), read "
                    + "\(String(format: "%.1f", sinceResume)) "
                    + "ms after the resume; the agent found "
                    + "\((result.offsetNanoseconds ?? 0) / 1_000_000) ms and set the clock "
                    + "\(correction) ms after the resume")
            offsets.append(reading.offset * 1e3)
            bounds.append(reading.bound * 1e3)
            corrections.append(Double(correction))
            readings.append(sinceResume)
        }
        await reader.close()
        Self.report("offset after a simulated sleep of 30 s", offsets)
        Self.report("offset size plus uncertainty", bounds)
        Self.report("time from the resume to the correction", corrections)
        Self.report("time from the resume to the reading", readings)
        #expect(bounds.allSatisfy { $0 < 50 }, "\(bounds)")
        #expect(readings.allSatisfy { $0 < 1_000 }, "\(readings)")
    }
}
