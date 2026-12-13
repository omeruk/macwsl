import Darwin
import Foundation
import MawCore
import MawXPC
import Testing

/// What the sleep tests and the measurement share: the test daemon's simulated sleep
/// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 17), which pauses a machine
/// as the Mac's sleep does, and readings of the guest's clock through an open session. No test
/// puts the Mac to sleep.
extension MawIntegration {
    /// One simulated sleep of `distribution`, through the integration probe: the result, or the
    /// refusal, or a failure of the test.
    func simulateSleep(_ distribution: String? = nil, seconds: Int) async throws
        -> Result<SimulatedSleepResult, SimulatedSleepRefusal>
    {
        let probe = try IntegrationProbe(
            maw: self,
            arguments: ["--simulate-sleep", distribution ?? self.distribution, String(seconds)])
        defer { probe.stop() }
        let line = try #require(
            await probe.result(1, timeout: .seconds(seconds + 60)), "\(probe.transcript)")
        let decoder = JSONDecoder()
        if line.hasPrefix("slept ") {
            return .success(
                try decoder.decode(SimulatedSleepResult.self, from: Data(line.dropFirst(6).utf8)))
        }
        if line.hasPrefix("refused ") {
            return .failure(
                try decoder.decode(
                    SimulatedSleepRefusal.self, from: Data(line.dropFirst(8).utf8)))
        }
        Issue.record("the simulated sleep failed: \(probe.transcript)")
        throw CancellationError()
    }

    /// A session in `distribution` that answers each line on its standard input with the guest's
    /// time, bash's `$EPOCHREALTIME`, without starting a process, so that a reading costs only
    /// the session's round trip.
    func clockReader(in distribution: String? = nil) async throws -> ClockReader {
        let input = Pipe()
        let process = try DebugBootProcess(
            executable: maw,
            arguments: [
                "-d", distribution ?? self.distribution, "-e", "bash", "-c",
                "while read -r line; do echo \"t $EPOCHREALTIME\"; done",
            ], standardInputPipe: input, separateStandardError: true, environment: mawEnvironment)
        let reader = ClockReader(process: process, input: input)
        _ = try await reader.read()
        return reader
    }
}

/// One reading of the guest's clock against the Mac's.
struct ClockReading: CustomStringConvertible {
    /// The guest's time less the midpoint of the two Mac readings that bracket it, in seconds.
    var offset: Double
    /// Half the time between the two Mac readings: the guest read its clock between them, so
    /// the guest's true offset lies within `offset` plus or minus this.
    var uncertainty: Double
    /// `CLOCK_UPTIME_RAW` at the second Mac reading.
    var uptimeNanoseconds: UInt64

    /// The largest offset that the bracket allows, in seconds: the guest is within this of the
    /// Mac's time.
    var bound: Double { abs(offset) + uncertainty }

    var description: String {
        String(format: "offset %.3f ms ± %.3f ms", offset * 1e3, uncertainty * 1e3)
    }
}

/// The session of `clockReader`.
final class ClockReader: @unchecked Sendable {
    let process: DebugBootProcess
    private let input: Pipe
    private var answered = 0

    init(process: DebugBootProcess, input: Pipe) {
        self.process = process
        self.input = input
    }

    /// Asks the guest for its time between two readings of the Mac's, both
    /// `clock_gettime(CLOCK_REALTIME)`. The offset is the guest's time less their midpoint.
    func read(timeout: Duration = .seconds(10)) async throws -> ClockReading {
        let before = Self.macTime()
        input.fileHandleForWriting.write(Data("r\n".utf8))
        let index = answered
        let arrived = await process.waitForLine(
            where: { _ in Self.answers(self.process.output).count > index },
            every: .microseconds(200), timeout: timeout)
        let after = Self.macTime()
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        try #require(arrived, "the guest's clock did not answer: \(process.standardError)")
        let guest = Self.answers(process.output)[index]
        answered += 1
        return ClockReading(
            offset: guest - (before + after) / 2, uncertainty: (after - before) / 2,
            uptimeNanoseconds: uptime)
    }

    func close() async {
        try? input.fileHandleForWriting.close()
        _ = await process.waitForExit(timeout: .seconds(30))
    }

    private static func answers(_ output: String) -> [Double] {
        DebugBootProcess.lines(of: output).compactMap { line in
            line.hasPrefix("t ") ? Double(line.dropFirst(2)) : nil
        }
    }

    private static func macTime() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
}

/// Sleep and wake on the test distribution, through the simulated sleep of the test daemon,
/// which scripts/integration-test.sh registers with `--allow-simulated-sleep`.
@Suite(
    .tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized,
    .timeLimit(.minutes(20)))
struct SleepIntegrationTests {
    /// The simulated sleep of the tests and the measurement, in seconds.
    static let sleepSeconds = 30

    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    /// After a simulated sleep of 30 s, the guest's clock is within 50 ms of the Mac's when read
    /// within 1 s of the resume, and an open session, a forwarded connection, a DNS lookup, and
    /// a Mac program still work.
    @Test func setsTheClockAndKeepsEverythingAfterASimulatedSleep() async throws {
        let reader = try await maw.clockReader()
        let port = try MawIntegration.freePort()
        let server = try await maw.startServer(host: "127.0.0.1", port: port)
        let url = "http://127.0.0.1:\(port)/bytes/2"
        let forwarded = try await MawIntegration.waitUntil(url, answers: true, within: .seconds(30))
        try #require(forwarded, "the server's port was not forwarded")

        let before = try await reader.read()
        let result = try await maw.simulateSleep(seconds: Self.sleepSeconds).get()
        let reading = try await reader.read()
        let sinceResume =
            Double(reading.uptimeNanoseconds - result.resumedAtUptimeNanoseconds) / 1e9
        print(
            "sleep: before, \(before); paused for \(result.pausedMilliseconds) ms; after, "
                + "\(reading), read \(Int(sinceResume * 1e3)) ms after the resume; the agent "
                + "found \(result.offsetNanoseconds.map { "\($0 / 1_000_000) ms" } ?? "nothing") "
                + "and \(result.clockSet ? "set" : "did not set") the clock "
                + "\(result.correctionMilliseconds.map(String.init) ?? "-") ms after the resume")
        let found = try #require(result.offsetNanoseconds, "the agent was not asked")
        #expect(
            found >= Int64(Self.sleepSeconds - 1) * 1_000_000_000,
            "the guest's clock went on during the pause")
        #expect(result.clockSet)
        #expect(sinceResume < 1, "the clock was read \(sinceResume) s after the resume")
        #expect(reading.bound < 0.05, "\(reading)")

        #expect(try await MawIntegration.httpStatus(url) == 200, "the forwarded connection")
        let lookup = try await maw.session(["--", "getent", "hosts", "github.com"])
        #expect(lookup.status == 0, "the DNS lookup: \(lookup.standardError)")
        let mac = try await maw.session(["--", "mac", "/usr/bin/true"])
        #expect(mac.status == 0, "the Mac program: \(mac.standardError)")
        let again = try await reader.read()
        #expect(again.bound < 0.05, "the open session, again: \(again)")

        await maw.stopServer(server)
        await reader.close()
    }

    /// A machine whose idle timer runs when the simulated sleep begins keeps running through
    /// it, because the timers stand still, and stops after the time it had left.
    @Test func anIdleMachineSurvivesASimulatedSleep() async throws {
        let timeout = 10
        try await maw.registerDaemon([], machineIdleTimeout: .some(timeout))
        defer { try? maw.reinstallDaemon() }
        let start = try await maw.session(["--", "true"])
        try #require(start.status == 0, "\(start.standardError)")
        let idleSince = ContinuousClock.now

        let result = try await maw.simulateSleep(seconds: Self.sleepSeconds).get()
        let resumed = ContinuousClock.now
        #expect(result.clockSet)
        #expect(
            try await maw.machineRow() != "",
            "the machine stopped during the simulated sleep")
        let stopped = await maw.eventually(within: .seconds(timeout + 10)) {
            (try? await maw.machineRow()) == ""
        }
        #expect(stopped, "the machine did not stop after the time its timer had left")
        print(
            "sleep: the idle machine stopped \(resumed.duration(to: ContinuousClock.now)) after "
                + "the resume, \(idleSince.duration(to: ContinuousClock.now)) after it became idle")
        let log = try maw.daemonLogLines(since: "the idle timers stop: a simulated sleep")
        #expect(!log.isEmpty, "mawd.log does not say that the timers stopped")
    }

    /// A daemon registered without `--allow-simulated-sleep` refuses the request, and the test
    /// daemon refuses a machine that is not running and a duration outside 1 to 600 s. The
    /// daemon is registered again as scripts/integration-test.sh registers it.
    @Test func refusesASimulatedSleepWhenNotAllowedStoppedOrOutOfRange() async throws {
        do {
            try await maw.registerDaemon([], allowsSimulatedSleep: false)
            defer { try? maw.reinstallDaemon() }
            let start = try await maw.session(["--", "true"])
            try #require(start.status == 0, "\(start.standardError)")
            #expect(try await maw.simulateSleep(seconds: 1) == .failure(.notAllowed))
        }
        let terminate = try await maw.run(["--terminate", maw.distribution])
        try #require(terminate.status == 0, "\(terminate.standardError)")
        let name = try DistroName(maw.distribution)
        #expect(try await maw.simulateSleep(seconds: 1) == .failure(.notRunning(name)))
        #expect(
            try await maw.simulateSleep(seconds: 601)
                == .failure(.durationOutOfRange(seconds: 601)))
    }
}
