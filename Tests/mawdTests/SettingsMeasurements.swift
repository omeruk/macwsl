import Foundation
import MawCore
import MawDaemonKit
import MawVirtualization
import Testing

/// The measurements of the global settings (docs/decisions/0029-settings.md). They run only
/// through scripts/measure-settings.sh, which sets `MAW_MEASURE=1`, never with the other
/// integration tests. Every file they use is the test daemon's settings file in the run's log
/// directory, never `~/.mawconfig`.
@Suite(
    .tags(.integration),
    .enabled(
        if: MawIntegration.isEnabled && MawIntegration.environment["MAW_MEASURE"] == "1",
        "The measurements run only through scripts/measure-settings.sh."),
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
                _ = try await maw.run(["--terminate", maw.distribution])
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
                _ = try await maw.run(["--terminate", maw.distribution])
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
        _ = try await maw.run(["--terminate", maw.distribution])
        Self.report("1,000 flushed files, diskSync = full", times["full"] ?? [])
        Self.report("1,000 flushed files, diskSync = fsync", times["fsync"] ?? [])
    }
}
