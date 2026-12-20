import Foundation
import Testing

/// The Mac's clock as the guest's only time authority
/// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 19): systemd-timesyncd does
/// not start, a time from NTP that differs from the Mac's does not pull the clock after a wake,
/// and the periodic check corrects a clock that moves during uptime.
@Suite(
    .tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized,
    .timeLimit(.minutes(20)))
struct ClockAuthorityIntegrationTests {
    /// How far the guest's clock may be from the Mac's.
    static let target = 0.05

    /// A minimal SNTP server on 127.0.0.1:123 in the guest, whose time is the guest's own plus
    /// `argv[1]` seconds: an NTP time that differs from the Mac's.
    static let fakeServer = #"""
        import socket, struct, sys, time
        offset = float(sys.argv[1])
        DELTA = 2208988800
        def stamp(t):
            t += DELTA
            seconds = int(t)
            return struct.pack("!II", seconds, int((t - seconds) * 2**32) & 0xffffffff)
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("127.0.0.1", 123))
        while True:
            data, peer = s.recvfrom(1024)
            received = time.time() + offset
            if len(data) < 48:
                continue
            version = (data[0] >> 3) & 7
            header = struct.pack("!BBbbII", (version << 3) | 4, 2, 4, -20, 0, 0) + b"MAWT"
            s.sendto(header + stamp(received - 1) + data[40:48] + stamp(received)
                     + stamp(time.time() + offset), peer)
        """#

    /// Prints the kernel's frequency correction in ppm, after setting it to `argv[1]` ppm if
    /// given, through adjtimex(2): the correction that an NTP client leaves behind.
    static let frequency = #"""
        import ctypes, struct, sys
        libc = ctypes.CDLL(None, use_errno=True)
        timex = ctypes.create_string_buffer(256)
        if len(sys.argv) > 1:
            struct.pack_into("=I", timex, 0, 0x0002)
            struct.pack_into("=q", timex, 16, int(float(sys.argv[1]) * 65536))
        if libc.adjtimex(timex) == -1:
            raise OSError(ctypes.get_errno(), "adjtimex")
        print("%.3f" % (struct.unpack_from("=q", timex, 16)[0] / 65536))
        """#

    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    /// `script` as root, in sh.
    func root(
        _ script: String, standardInput: Data? = nil
    ) async throws -> DebugBootProcess.Result {
        try await maw.session(
            ["-u", "root", "-e", "sh", "-c", script], standardInput: standardInput)
    }

    /// Sets the kernel's frequency correction to `ppm`, or only reads it, and returns it.
    func frequency(setting ppm: Double? = nil) async throws -> Double {
        let result = try await maw.session(
            ["-u", "root", "-e", "python3", "-"] + (ppm.map { ["\($0)"] } ?? []),
            standardInput: Data(Self.frequency.utf8))
        try #require(result.status == 0, "adjtimex: \(result.output)\(result.standardError)")
        return try #require(Double(result.output.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// Moves the guest's clock by `seconds`, with GNU date.
    func step(by seconds: Double) async throws {
        let result = try await root(
            "t=$(date +%s.%N); date -s \"@$(awk -v t=$t "
                + "'BEGIN { printf \"%.6f\", t + \(seconds) }')\" > /dev/null")
        try #require(result.status == 0, "date -s: \(result.standardError)")
    }

    /// After a boot, systemd-timesyncd's start condition, which /init adds from /run, is unmet,
    /// so it does not run; nothing of it is written into the distribution. The test prints what
    /// timedatectl says of the clock's synchronization.
    @Test func timesyncdDoesNotStartAfterABoot() async throws {
        let terminate = try await maw.run(["--terminate", maw.distribution, "--force"])
        try #require(terminate.status == 0, "\(terminate.standardError)")
        // systemd evaluates the condition early in the boot; the loop tries 200 times, 50 ms
        // apart, and says if it never does.
        let result = try await root(
            """
            for i in $(seq 200); do
                [ -S /run/systemd/private ] &&
                    [ "$(systemctl show systemd-timesyncd -p ConditionTimestampMonotonic --value)" \
                        != 0 ] && break
                sleep 0.05
            done
            systemctl show systemd-timesyncd -p ConditionResult -p ActiveState \
                -p ConditionTimestampMonotonic -p DropInPaths
            test -e /run/maw/clock-from-mac && echo "marker"
            test -e /etc/systemd/system/systemd-timesyncd.service.d/zz-maw-clock.conf && echo "in-etc"
            timedatectl | grep -i "synchronized"
            true
            """)
        #expect(result.status == 0, "\(result.standardError)")
        print("clock authority: after a boot:\n\(result.output)")
        #expect(result.lines.contains("ConditionResult=no"), "\(result.output)")
        #expect(result.lines.contains("ActiveState=inactive"), "\(result.output)")
        #expect(!result.lines.contains("ConditionTimestampMonotonic=0"), "\(result.output)")
        #expect(
            result.output.contains(
                "/run/systemd/system/systemd-timesyncd.service.d/zz-maw-clock.conf"),
            "\(result.output)")
        #expect(result.lines.contains("marker"))
        #expect(!result.lines.contains("in-etc"))
    }

    /// An NTP server 250 ms ahead of the Mac does not pull the clock after a simulated sleep:
    /// for 20 s after the wake, every reading is within 50 ms. With systemd-timesyncd running,
    /// as at 602d55d, it resynchronized after the wake's set and slewed the clock some 190 ms
    /// ahead within 12 s.
    @Test func anNTPTimeDoesNotPullTheClockAfterAWake() async throws {
        let python = try await root("command -v python3")
        try #require(python.status == 0, "the test needs python3 in the distribution")
        let cleanup =
            "systemctl stop maw-fake-ntp 2>/dev/null; "
            + "rm -f /run/maw-fake-ntp.py /run/systemd/timesyncd.conf.d/maw-test.conf; true"
        _ = try await root(cleanup)
        do {
            let started = try await root(
                "cat > /run/maw-fake-ntp.py && "
                    + "systemd-run --unit=maw-fake-ntp python3 /run/maw-fake-ntp.py 0.25 && "
                    + "mkdir -p /run/systemd/timesyncd.conf.d && "
                    + "printf '[Time]\\nNTP=127.0.0.1\\nFallbackNTP=\\n' "
                    + "> /run/systemd/timesyncd.conf.d/maw-test.conf && "
                    + "systemctl restart systemd-timesyncd && "
                    + "systemctl show systemd-timesyncd -p ConditionResult --value",
                standardInput: Data(Self.fakeServer.utf8))
            try #require(started.status == 0, "\(started.output)\(started.standardError)")
            // The output ends with a newline, so its last line is empty: the condition's result is
            // the last line that is not.
            if started.lines.last(where: { !$0.isEmpty }) != "no" {
                // systemd-timesyncd runs: the test waits until it has synchronized with the
                // server, up to 90 s, so that the sleep below finds it as the owner's check did.
                var status = ""
                let synchronized = await maw.eventually(within: .seconds(90)) {
                    let result = try? await root(
                        "timedatectl timesync-status 2>&1 | sed -n '1,4p'; "
                            + "timedatectl show -p NTPSynchronized")
                    status = result?.output ?? ""
                    return status.contains("127.0.0.1")
                        && result?.lines.contains("NTPSynchronized=yes") == true
                }
                print(
                    "clock authority: systemd-timesyncd runs; synchronized: \(synchronized); "
                        + status)
            }

            let reader = try await maw.clockReader()
            let result = try await maw.simulateSleep(seconds: SleepIntegrationTests.sleepSeconds)
                .get()
            #expect(result.clockSet)
            var readings: [ClockReading] = []
            let start = ContinuousClock.now
            for second in 0...20 {
                readings.append(try await reader.read())
                try await Task.sleep(until: start + .seconds(second + 1), clock: .continuous)
            }
            await reader.close()
            print(
                "clock authority: after the wake, "
                    + readings.map(\.description).joined(separator: "; "))
            let worst = try #require(readings.max { $0.bound < $1.bound })
            #expect(worst.bound < Self.target, "the largest reading: \(worst)")
        } catch {
            _ = try? await root(cleanup)
            throw error
        }
        _ = try await root(cleanup)
    }

    /// A clock that moves during uptime, here by 300 ms, with a frequency correction of 400 ppm
    /// that an NTP client could have left, is back within 50 ms by the next check: with checks
    /// every 2 s, within 5 s. The set clears the correction. The daemon is registered again as
    /// scripts/integration-test.sh registers it.
    @Test func thePeriodicCheckCorrectsAClockThatMoves() async throws {
        try await maw.registerDaemon([], clockCheckInterval: 2)
        defer { try? maw.reinstallDaemon() }
        let python = try await root("command -v python3")
        try #require(python.status == 0, "the test needs python3 in the distribution")
        let reader = try await maw.clockReader()
        let set = try await frequency(setting: 400)
        #expect(abs(set - 400) < 1, "the correction was not set: \(set) ppm")
        try await step(by: 0.3)
        let stepped = ContinuousClock.now
        var readings: [(Duration, ClockReading)] = []
        while stepped.duration(to: .now) < .seconds(8) {
            let reading = try await reader.read()
            readings.append((stepped.duration(to: .now), reading))
            if reading.bound < Self.target { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        print(
            "clock authority: after a step of 300 ms, "
                + readings.map { "\($0.0): \($0.1)" }.joined(separator: "; "))
        let (after, last) = try #require(readings.last)
        #expect(last.bound < Self.target, "not corrected within 8 s: \(last)")
        #expect(after < .seconds(5), "corrected only after \(after)")
        // Only a set clears the correction: zero shows that the check, not chance, set the clock.
        #expect(try await frequency() == 0, "the set did not clear the correction")
        try await Task.sleep(for: .seconds(3))
        let again = try await reader.read()
        #expect(again.bound < Self.target, "3 s later: \(again)")
        await reader.close()
    }
}
