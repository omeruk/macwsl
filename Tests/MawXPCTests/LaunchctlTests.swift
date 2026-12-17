import Foundation
import MawCore
import MawProtocol
import Testing

@testable import MawXPC

/// `Launchctl.run`, with programs other than launchctl standing in for it.
@Suite struct LaunchctlTests {
    /// `Launchctl.run` on a thread of its own: it waits for the program.
    static func run(_ arguments: [String], executable: String, timeout: Duration = .seconds(10))
        async throws(MawError) -> (status: Int32, output: String)
    {
        try await runOnDedicatedThread { () throws(MawError) in
            try Launchctl.run(arguments, executable: executable, timeout: timeout)
        }
    }

    @Test func returnsTheStatusAndTheOutputOfAProgramThatExits() async throws {
        // More than a pipe holds, so that the program finishes only if its output is read
        // while it runs.
        let result = try await Self.run(
            ["-c", "echo error >&2; head -c 300000 /dev/zero | tr '\\\\0' a"],
            executable: "/bin/sh")
        #expect(result.status == 0)
        #expect(result.output.hasPrefix("error\n"))
        #expect(result.output.utf8.count == 6 + 300_000)
    }

    @Test func returnsANonZeroStatus() async throws {
        let result = try await Self.run(["-c", "echo refused; exit 3"], executable: "/bin/sh")
        #expect(result.status == 3)
        #expect(result.output == "refused\n")
    }

    @Test func reportsAProgramEndedByASignal() async throws {
        let result = try await Self.run(["-c", "kill -TERM $$"], executable: "/bin/sh")
        #expect(result.status == 128 + SIGTERM)
    }

    /// launchd waits up to `ExitTimeOut` for the daemon to stop its distributions; a shorter
    /// limit here would fail `mawd install` and `mawd uninstall` while it does.
    @Test func waitsLongerThanLaunchdGivesTheDaemon() {
        #expect(Launchctl.timeout > StopLimits.daemonExit)
        #expect(Launchctl.removalTimeout > StopLimits.daemonExit)
    }

    /// `bootout` returns while launchd still lists the job; the wait ends once it does not. The
    /// timeout of 60 s, on a running clock, is longer than any stall of the cooperative pool,
    /// which delays the polls while the clock runs on (docs/known-limitations.md). A wait that
    /// went on after the last answer would crash on `answers.removeFirst()`.
    @Test(.timeLimit(.minutes(2))) func waitsUntilLaunchdNoLongerListsTheJob() async throws {
        var answers = [true, true, true, false]
        try await Launchctl.waitUntilRemoved(
            service: "gui/501/test", timeout: .seconds(60), interval: .milliseconds(1),
            clock: SuspendingClock()
        ) { () throws(MawError) in answers.removeFirst() }
        #expect(answers.isEmpty)
    }

    @Test func doesNotWaitForAJobThatIsGone() async throws {
        var asked = 0
        try await Launchctl.waitUntilRemoved(
            service: "gui/501/test", timeout: .seconds(10), interval: .seconds(10),
            clock: SuspendingClock()
        ) { () throws(MawError) in
            asked += 1
            return false
        }
        #expect(asked == 1)
    }

    /// The limit counts only the time of its clock: by default `SuspendingClock`, which stands
    /// still while the Mac sleeps. Here a clock that stands still throughout: polls that take
    /// longer than the limit in real time do not end the wait.
    @Test func countsOnlyTheTimeOfItsClock() async throws {
        var answers = [true, true, true, false]
        try await Launchctl.waitUntilRemoved(
            service: "gui/501/test", timeout: .milliseconds(10), interval: .milliseconds(20),
            clock: StoppedClock()
        ) { () throws(MawError) in answers.removeFirst() }
        #expect(answers.isEmpty)
    }

    @Test func passesOnAnErrorFromLaunchctl() async {
        let failure = MawError.launchctlTimedOut(
            command: "launchctl print gui/501/test", seconds: 60)
        await #expect(throws: failure) {
            try await Launchctl.waitUntilRemoved(
                service: "gui/501/test", timeout: .seconds(10), interval: .milliseconds(1),
                clock: SuspendingClock()
            ) { () throws(MawError) in throw failure }
        }
    }

    @Test func reportsAProgramThatCannotBeStarted() {
        #expect {
            _ = try Launchctl.run([], executable: "/nonexistent/launchctl", timeout: .seconds(10))
        } throws: { error in
            guard case .launchAgentFailed(let reason) = error as? MawError else { return false }
            return reason.contains("could not be started")
        }
    }
}

extension LaunchctlTests {
    /// Tests that assert latency. A suite named `Latency` puts them in the latency group, which
    /// runs one test at a time and never beside a load generator (scripts/test-groups.sh).
    @Suite struct Latency {
        @Test func killsAProgramThatDoesNotFinishInTime() async throws {
            // A duration of its own, so that pgrep finds this sleep and no other, and of an hour,
            // twice the 30-minute limit of CI's job (.github/workflows/ci.yml), so that no delay
            // within a run ends it before the timeout does.
            let token = Int.random(in: 100_000...999_999)
            let duration = "3600.\(token)"
            // Launchctl.run reaps the program itself; a failure only leaves it to be signaled.
            defer { Self.killPrograms(matching: "^/bin/sleep 3600\\.\(token)$") }
            let started = ContinuousClock.now
            await #expect(
                throws: MawError.launchctlTimedOut(command: "sleep \(duration)", seconds: 1)
            ) {
                _ = try await LaunchctlTests.run(
                    [duration], executable: "/bin/sleep", timeout: .seconds(1))
            }
            #expect(ContinuousClock.now - started < .seconds(5))
            let search = try await LaunchctlTests.run(
                ["-f", "^/bin/sleep \(duration)$"], executable: "/usr/bin/pgrep")
            #expect(search.status == 1, "The program is still running: \(search.output)")
        }

        /// Sends SIGKILL to the programs that `pattern` matches, waiting at most five seconds for
        /// `pkill`.
        static func killPrograms(matching pattern: String) {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/pkill")
            process.arguments = ["-KILL", "-f", pattern]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return }
            let deadline = ContinuousClock.now + .seconds(5)
            while process.isRunning, ContinuousClock.now < deadline { usleep(10_000) }
            if process.isRunning { process.terminate() }
        }

        @Test func reportsAJobThatLaunchdDoesNotRemoveInTime() async {
            let started = ContinuousClock.now
            await #expect(
                throws: MawError.launchAgentNotRemoved(service: "gui/501/test", seconds: 1)
            ) {
                try await Launchctl.waitUntilRemoved(
                    service: "gui/501/test", timeout: .seconds(1), interval: .milliseconds(50),
                    clock: SuspendingClock()
                ) { () throws(MawError) in true }
            }
            let waited = ContinuousClock.now - started
            #expect(waited >= .seconds(1) && waited < .seconds(5))
        }
    }

    /// Tests that generate heavy load. A suite named `Load` puts them in the load group, which
    /// runs one test at a time and never beside a latency test (scripts/test-groups.sh).
    @Suite struct Load {
        /// NOTE_EXIT can arrive before `waitpid` with WNOHANG finds the exit. `run` then waited
        /// for events until its timeout although the program had exited, in about 1 of 1,500
        /// calls, and returned the status late; a `launchctl print` from before a job's removal
        /// then reported the job as still loaded. 6,000 short programs on four threads, each
        /// with a 10-second timeout, must all return at once.
        @Test(.timeLimit(.minutes(1)))
        func returnsAsSoonAsTheProgramHasExited() async {
            let durations = await withTaskGroup(of: [Duration].self) { group in
                for worker in 0..<4 {
                    group.addTask {
                        await runOnDedicatedThread { () -> [Duration] in
                            (0..<1500).map { index in
                                let started = ContinuousClock.now
                                if (index + worker).isMultiple(of: 2) {
                                    _ = try? Launchctl.run(
                                        [], executable: "/usr/bin/true", timeout: .seconds(10))
                                } else {
                                    _ = try? Launchctl.run(
                                        ["print", "\(Launchctl.domain)/dev.maw.no-such-service"],
                                        timeout: .seconds(10))
                                }
                                return ContinuousClock.now - started
                            }
                        }
                    }
                }
                var all: [Duration] = []
                for await some in group {
                    all += some
                }
                return all
            }
            let slow = durations.filter { $0 > .seconds(2) }
            #expect(
                slow.isEmpty, "\(slow.count) of \(durations.count) calls took over 2 s: \(slow)")
        }
    }
}

/// A clock whose time does not move.
struct StoppedClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .nanoseconds(1) }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {}
}
