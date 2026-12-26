import MawCore
import MawDaemonKit
import MawProtocol
import MawXPC
import Testing
import os

/// A machine for the sleep and wake handling: it records its clock requests, pauses, and
/// resumes. `whileSettingTheClock` runs inside `setClock()`, for a test to hold it there.
final class SleepingMachine: MachineHandle, @unchecked Sendable {
    let machine: MachineID
    let cpuCount = 2
    let memoryBytes: UInt64 = 1 << 30
    let kernelRelease: String? = nil
    let bootMilliseconds: UInt64? = nil
    let macShare: SharedDirectory? = nil
    let unexpectedStops: AsyncStream<String>
    private let adjustment: ClockAdjustment?
    private let startError: MawError?
    private let pauseError: MawError?
    private let resumeError: MawError?
    /// Set by `endPause()`, as a stop of the paused machine ends its pause.
    private let pauseHasEnded = OSAllocatedUnfairLock(initialState: false)
    private let state = OSAllocatedUnfairLock(
        initialState: (clockCalls: 0, pauses: 0, resumes: 0, timersPausedAtPause: Bool?.none))
    /// Read at the pause, to see whether the timers had stopped by then.
    let timersPaused: @Sendable () -> Bool
    private let whileSettingTheClock: @Sendable () async -> Void

    init(
        _ name: String,
        adjustment: ClockAdjustment? = ClockAdjustment(
            offsetNanoseconds: 30_000_000_000, adjusted: true),
        startError: MawError? = nil, pauseError: MawError? = nil, resumeError: MawError? = nil,
        timersPaused: @escaping @Sendable () -> Bool = { false },
        whileSettingTheClock: @escaping @Sendable () async -> Void = {}
    ) throws {
        self.whileSettingTheClock = whileSettingTheClock
        machine = .distribution(try DistroName(name))
        self.adjustment = adjustment
        self.startError = startError
        self.pauseError = pauseError
        self.resumeError = resumeError
        self.timersPaused = timersPaused
        (unexpectedStops, _) = AsyncStream.makeStream(of: String.self)
    }

    var clockCalls: Int { state.withLock { $0.clockCalls } }
    var pauses: Int { state.withLock { $0.pauses } }
    var resumes: Int { state.withLock { $0.resumes } }
    var timersPausedAtPause: Bool? { state.withLock { $0.timersPausedAtPause } }

    func start() async throws(MawError) {
        if let startError { throw startError }
    }
    func openSessionConnection() async throws(MawError) -> OwnedDescriptor {
        throw .guestAgentUnavailable(reason: "not in this test")
    }
    func sample() async throws(MawError) -> GuestSample {
        throw .guestAgentUnavailable(reason: "not in this test")
    }
    func stop() async -> String { "stopped" }

    func macAccess() async -> MacAccess { .refused(.unreachable) }
    func setClock() async -> ClockAdjustment? {
        state.withLock { $0.clockCalls += 1 }
        await whileSettingTheClock()
        return adjustment
    }

    /// What the next clock checks return, in order; after them, a clock 1 ms off.
    private let checks = OSAllocatedUnfairLock(
        initialState: (calls: 0, results: [Result<ClockAdjustment, MawError>]()))

    var checkCalls: Int { checks.withLock { $0.calls } }

    func queueChecks(_ results: [Result<ClockAdjustment, MawError>]) {
        checks.withLock { $0.results += results }
    }

    func checkClock() async -> Result<ClockAdjustment, MawError> {
        checks.withLock { state in
            state.calls += 1
            return state.results.isEmpty
                ? .success(ClockAdjustment(offsetNanoseconds: 1_000_000, adjusted: false))
                : state.results.removeFirst()
        }
    }

    func pause() async throws(MawError) {
        let paused = timersPaused()
        state.withLock {
            $0.pauses += 1
            $0.timersPausedAtPause = paused
        }
        if let pauseError { throw pauseError }
    }

    func resume() async throws(MawError) {
        state.withLock { $0.resumes += 1 }
        if let resumeError { throw resumeError }
    }

    /// Ends `pauseEnded()`, as a stop of the paused machine does.
    func endPause() {
        pauseHasEnded.withLock { $0 = true }
    }

    func pauseEnded() async {
        while !pauseHasEnded.withLock({ $0 }) && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// Records what the coordinator does to the idle timers.
final class TimerSwitch: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (paused: false, pauses: 0, resumes: 0))

    var isPaused: Bool { state.withLock { $0.paused } }
    var pauses: Int { state.withLock { $0.pauses } }
    var resumes: Int { state.withLock { $0.resumes } }

    func pause() {
        state.withLock {
            $0.paused = true
            $0.pauses += 1
        }
    }

    func resume() {
        state.withLock {
            $0.paused = false
            $0.resumes += 1
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SleepCoordinatorTests {
    let awake = TestClock()
    /// The time that a simulated sleep waits on.
    let wall = TestClock()
    let timers = TimerSwitch()

    func makeCoordinator(_ machines: [SleepingMachine]) -> SleepCoordinator {
        SleepCoordinator(
            pauseTimers: { [timers] in timers.pause() },
            resumeTimers: { [timers] in timers.resume() },
            runningMachines: { machines },
            sleepAwake: { [awake] in try await awake.sleep(for: $0) },
            waitWhilePaused: { [wall] in try await wall.sleep(for: $0) })
    }

    @Test func stopsTheTimersFromWillSleepUntilDidWakeAndSetsEveryClock() async throws {
        let machines = [try SleepingMachine("One"), try SleepingMachine("Two")]
        let coordinator = makeCoordinator(machines)
        await coordinator.willSleep()
        #expect(timers.isPaused)
        #expect(machines.map(\.clockCalls) == [0, 0], "Nothing is done before a sleep.")
        await coordinator.willSleep()
        #expect(timers.pauses == 1)

        let results = await coordinator.didWake()
        #expect(!timers.isPaused && timers.resumes == 1)
        #expect(machines.map(\.clockCalls) == [1, 1])
        #expect(results.map(\.machine.name) == ["One", "Two"])
        #expect(results.allSatisfy { $0.adjustment?.adjusted == true })
    }

    @Test func aWakeWithoutASleepSetsTheClocksAndLeavesTheTimers() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator([machine])
        await coordinator.didWake()
        #expect(machine.clockCalls == 1)
        #expect(timers.pauses == 0 && timers.resumes == 0)
    }

    @Test func theUnlockResumesTheTimersWhenDidWakeDoesNotArrive() async {
        let coordinator = makeCoordinator([])
        await coordinator.screenUnlocked()
        #expect(timers.resumes == 0, "An unlock while awake changes nothing.")
        await coordinator.willSleep()
        await coordinator.screenUnlocked()
        #expect(!timers.isPaused && timers.resumes == 1)
        await coordinator.didWake()
        #expect(timers.resumes == 1)
    }

    @Test func fiveMinutesAwakeResumeTheTimersWhenDidWakeDoesNotArrive() async throws {
        let coordinator = makeCoordinator([])
        await coordinator.willSleep()
        try await eventually("the fallback starts") { awake.sleeperCount == 1 }
        awake.advance(by: .seconds(299))
        #expect(timers.isPaused)
        awake.advance(by: .seconds(1))
        try await eventually("the timers go on") { !timers.isPaused }
        #expect(timers.resumes == 1)
    }

    @Test func aClockGapStartsTheFiveMinutesAgainAndSetsTheClocks() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator([machine])
        await coordinator.willSleep()
        try await eventually("the fallback starts") { awake.sleeperCount == 1 }
        awake.advance(by: .seconds(200))
        await coordinator.clockGap(.seconds(139))
        #expect(machine.clockCalls == 1)
        try await eventually("the fallback starts again") { awake.sleeperCount == 1 }
        awake.advance(by: .seconds(299))
        #expect(timers.isPaused, "The 200 seconds before the gap must not count.")
        awake.advance(by: .seconds(1))
        try await eventually("the timers go on") { !timers.isPaused }
    }

    @Test func aClockGapWhileAwakeLeavesTheTimers() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator([machine])
        await coordinator.clockGap(.milliseconds(30))
        #expect(machine.clockCalls == 1)
        #expect(timers.pauses == 0 && awake.sleeperCount == 0)
    }

    @Test func aSimulatedSleepPausesWithTheTimersStoppedAndSetsEveryClock() async throws {
        let sleeper = try SleepingMachine("One", timersPaused: { [timers] in timers.isPaused })
        let other = try SleepingMachine("Two")
        let coordinator = makeCoordinator([sleeper, other])
        let sleeping = Task {
            try await coordinator.simulateSleep(
                of: sleeper, name: try DistroName("One"), seconds: 30)
        }
        try await eventually("the wait starts") { wall.sleeperCount == 1 }
        #expect(timers.isPaused && sleeper.resumes == 0)
        wall.advance(by: .seconds(29))
        #expect(sleeper.resumes == 0)
        wall.advance(by: .seconds(1))
        let result = try await sleeping.value
        #expect(sleeper.pauses == 1 && sleeper.resumes == 1)
        #expect(sleeper.timersPausedAtPause == true)
        #expect(!timers.isPaused && timers.resumes == 1)
        #expect(sleeper.clockCalls == 1 && other.clockCalls == 1)
        #expect(result.offsetNanoseconds == 30_000_000_000 && result.clockSet)
        #expect(result.correctionMilliseconds != nil)
    }

    @Test func refusesAnOutOfRangeDuration() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator([machine])
        for seconds in [0, 601] {
            await #expect(throws: SimulatedSleepFailure.self) {
                _ = try await coordinator.simulateSleep(
                    of: machine, name: try DistroName("One"), seconds: seconds)
            }
        }
        #expect(machine.pauses == 0)
    }

    /// A second simulated sleep of the same machine is refused, and the resume follows the pause
    /// even when the first one's task is cancelled during its wait.
    @Test func refusesASecondSleepAndResumesWhenCancelled() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator([machine])
        let name = try DistroName("One")
        let first = Task {
            try await coordinator.simulateSleep(of: machine, name: name, seconds: 600)
        }
        try await eventually("the wait starts") { wall.sleeperCount == 1 }
        do throws(SimulatedSleepFailure) {
            _ = try await coordinator.simulateSleep(of: machine, name: name, seconds: 1)
            Issue.record("The second simulated sleep was not refused.")
        } catch {
            guard case .refused(.alreadySleeping(let refused)) = error else {
                Issue.record("Refused with \(error)")
                return
            }
            #expect(refused == name)
        }
        #expect(machine.pauses == 1)
        first.cancel()
        _ = try await first.value
        #expect(machine.resumes == 1)
        #expect(!timers.isPaused)
    }

    /// The machine stays in its simulated sleep until the call ends: a second one is refused
    /// also while the first sets the clocks after the resume.
    @Test func refusesASecondSleepWhileTheFirstSetsTheClocks() async throws {
        let gate = TestClock()
        let machine = try SleepingMachine(
            "One", whileSettingTheClock: { [gate] in try? await gate.sleep(for: .seconds(1)) })
        let coordinator = makeCoordinator([machine])
        let name = try DistroName("One")
        let first = Task {
            try await coordinator.simulateSleep(of: machine, name: name, seconds: 1)
        }
        try await eventually("the wait starts") { wall.sleeperCount == 1 }
        wall.advance(by: .seconds(1))
        try await eventually("the clock is being set") { gate.sleeperCount == 1 }
        #expect(machine.resumes == 1)
        do throws(SimulatedSleepFailure) {
            _ = try await coordinator.simulateSleep(of: machine, name: name, seconds: 1)
            Issue.record("The second simulated sleep was not refused.")
        } catch {
            guard case .refused(.alreadySleeping) = error else {
                Issue.record("Refused with \(error)")
                return
            }
        }
        #expect(machine.pauses == 1)
        gate.advance(by: .seconds(1))
        _ = try await first.value
        #expect(!timers.isPaused)
        // Admitted again once the first call has ended.
        let third = Task {
            try await coordinator.simulateSleep(of: machine, name: name, seconds: 1)
        }
        try await eventually("the third wait starts") { wall.sleeperCount == 1 }
        wall.advance(by: .seconds(1))
        try await eventually("the clock is being set again") { gate.sleeperCount == 1 }
        gate.advance(by: .seconds(1))
        _ = try await third.value
        #expect(machine.pauses == 2 && machine.resumes == 2)
    }

    /// Without the agent's answer, the result carries no offset and no correction time.
    @Test func reportsNoCorrectionWhenTheAgentDidNotAnswer() async throws {
        let machine = try SleepingMachine("One", adjustment: nil)
        let coordinator = makeCoordinator([machine])
        let sleeping = Task {
            try await coordinator.simulateSleep(
                of: machine, name: try DistroName("One"), seconds: 1)
        }
        try await eventually("the wait starts") { wall.sleeperCount == 1 }
        wall.advance(by: .seconds(1))
        let result = try await sleeping.value
        #expect(machine.clockCalls == 1)
        #expect(result.offsetNanoseconds == nil && !result.clockSet)
        #expect(result.correctionMilliseconds == nil)
    }

    /// A stop that ends the pause ends the wait at once: the timers go on, and the sleep fails
    /// without a resume of its own.
    @Test func aStopDuringTheSleepEndsItAndResumesTheTimers() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator([machine])
        let sleeping = Task { () -> SimulatedSleepFailure? in
            do throws(SimulatedSleepFailure) {
                _ = try await coordinator.simulateSleep(
                    of: machine, name: try! DistroName("One"), seconds: 600)
                return nil
            } catch {
                return error
            }
        }
        try await eventually("the wait starts") { wall.sleeperCount == 1 }
        #expect(timers.isPaused)
        machine.endPause()
        let failure = await sleeping.value
        guard case .failed(.vmFailed) = failure else {
            Issue.record("The sleep ended with \(String(describing: failure))")
            return
        }
        #expect(machine.resumes == 0)
        #expect(!timers.isPaused)
        try await eventually("the wait is cancelled") { wall.sleeperCount == 0 }
    }

    /// A resume that fails is reported as such, so that the daemon can stop the machine.
    @Test func reportsAFailedResume() async throws {
        let machine = try SleepingMachine("One", resumeError: .vmFailed(reason: "no"))
        let coordinator = makeCoordinator([machine])
        let sleeping = Task { () -> SimulatedSleepFailure? in
            do throws(SimulatedSleepFailure) {
                _ = try await coordinator.simulateSleep(
                    of: machine, name: try! DistroName("One"), seconds: 1)
                return nil
            } catch {
                return error
            }
        }
        try await eventually("the wait starts") { wall.sleeperCount == 1 }
        wall.advance(by: .seconds(1))
        guard case .resumeFailed(.vmFailed) = await sleeping.value else {
            Issue.record("The failed resume was not reported as one.")
            return
        }
        #expect(!timers.isPaused)
    }

    /// The events take effect in the order they arrive: a wake after a sleep leaves the timers
    /// going.
    @Test func handlesThePowerEventsInOrder() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator([machine])
        let (events, sink) = AsyncStream.makeStream(of: SleepCoordinator.PowerEvent.self)
        sink.yield(.willSleep)
        sink.yield(.didWake)
        sink.yield(.willSleep)
        sink.yield(.screenUnlocked)
        sink.finish()
        await coordinator.run(events)
        #expect(timers.pauses == 2 && timers.resumes == 2 && !timers.isPaused)
        #expect(machine.clockCalls == 1)
    }

    @Test func aFailedPauseResumesTheTimers() async throws {
        let machine = try SleepingMachine("One", pauseError: .vmFailed(reason: "no"))
        let coordinator = makeCoordinator([machine])
        let name = try DistroName("One")
        do throws(SimulatedSleepFailure) {
            _ = try await coordinator.simulateSleep(of: machine, name: name, seconds: 1)
            Issue.record("The pause did not fail.")
        } catch {
            guard case .failed(.vmFailed) = error else {
                Issue.record("Failed with \(error)")
                return
            }
        }
        #expect(machine.resumes == 0)
        #expect(timers.pauses == 1 && !timers.isPaused)
    }
}

@Suite struct ClockGapDetectorTests {
    @Test func countsAGapAboveTwentyFiveMilliseconds() {
        var detector = ClockGapDetector()
        #expect(detector.check(continuous: .seconds(10), suspending: .seconds(10)) == nil)
        #expect(detector.check(continuous: .seconds(12), suspending: .seconds(12)) == nil)
        #expect(
            detector.check(
                continuous: .seconds(14) + .milliseconds(25), suspending: .seconds(14)) == nil,
            "25 ms is the threshold, not a gap.")
        #expect(
            detector.check(
                continuous: .seconds(16) + .milliseconds(51), suspending: .seconds(16))
                == .milliseconds(26))
        #expect(
            detector.check(continuous: .seconds(157), suspending: .seconds(18))
                == .seconds(139) - .milliseconds(51))
    }

    @Test func theFirstReadingIsNoGap() {
        var detector = ClockGapDetector()
        #expect(detector.check(continuous: .seconds(500), suspending: .seconds(1)) == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct PausableClockTests {
    let base = TestClock()

    @Test func standsStillWhilePaused() {
        let clock = PausableClock(base: base)
        let start = clock.now
        base.advance(by: .seconds(5))
        #expect(start.duration(to: clock.now) == .seconds(5))
        clock.pause()
        base.advance(by: .seconds(100))
        #expect(start.duration(to: clock.now) == .seconds(5))
        clock.resume()
        base.advance(by: .seconds(1))
        #expect(start.duration(to: clock.now) == .seconds(6))
    }

    @Test func aSleepKeepsTheTimeItHadLeft() async throws {
        let clock = PausableClock(base: base)
        let done = OSAllocatedUnfairLock(initialState: false)
        let sleeper = Task {
            try await clock.sleep(for: .seconds(60))
            done.withLock { $0 = true }
        }
        try await eventually("the sleep starts") { base.sleeperCount == 1 }
        base.advance(by: .seconds(20))
        clock.pause()
        try await eventually("the base sleep ends") { base.sleeperCount == 0 }
        base.advance(by: .seconds(3_600))
        #expect(!done.withLock { $0 })
        clock.resume()
        try await eventually("the sleep goes on") { base.sleeperCount == 1 }
        base.advance(by: .seconds(39))
        #expect(!done.withLock { $0 })
        base.advance(by: .seconds(1))
        try await sleeper.value
        #expect(done.withLock { $0 })
    }

    @Test func aSleepThatStartsWhilePausedBeginsAtTheResume() async throws {
        let clock = PausableClock(base: base)
        clock.pause()
        let sleeper = Task { try await clock.sleep(for: .seconds(60)) }
        base.advance(by: .seconds(3_600))
        #expect(base.sleeperCount == 0)
        clock.resume()
        try await eventually("the sleep starts") { base.sleeperCount == 1 }
        base.advance(by: .seconds(60))
        try await sleeper.value
    }

    @Test func aCancelledSleepEndsWhilePaused() async throws {
        let clock = PausableClock(base: base)
        clock.pause()
        let sleeper = Task { try await clock.sleep(for: .seconds(60)) }
        sleeper.cancel()
        await #expect(throws: CancellationError.self) { try await sleeper.value }
    }
}

/// The registry's and the daemon's idle timers on a `PausableClock`, as `mawd serve` runs them.
@Suite(.timeLimit(.minutes(1))) struct IdleTimersAsleepTests {
    let clock = TestClock()
    let idle = TestClock()

    @Test func theMachineTimerKeepsTheTimeItHadLeft() async throws {
        let timers = PausableClock(base: idle)
        let factory = FakeFactory()
        let registry = MachineRegistry(clock: clock, idleClock: timers, factory: factory.factory)
        let (lease, _) = try await registry.openSession(on: .initramfs) { _, _ in }
        await registry.release(lease)
        try await eventually("the idle timer starts") { idle.sleeperCount == 1 }
        idle.advance(by: .seconds(30))
        timers.pause()
        try await eventually("the idle timer stops") { idle.sleeperCount == 0 }
        idle.advance(by: .seconds(3_600))
        #expect(factory.machines[0].stopCalls == 0)
        timers.resume()
        try await eventually("the idle timer goes on") { idle.sleeperCount == 1 }
        idle.advance(by: .seconds(29))
        #expect(factory.machines[0].stopCalls == 0)
        idle.advance(by: .seconds(1))
        try await eventually("the machine stops") { await registry.status().isEmpty }
    }

    @Test func aMachineTimerThatWouldStartAsleepStartsAtTheResume() async throws {
        let timers = PausableClock(base: idle)
        let factory = FakeFactory()
        let registry = MachineRegistry(clock: clock, idleClock: timers, factory: factory.factory)
        let (lease, _) = try await registry.openSession(on: .initramfs) { _, _ in }
        timers.pause()
        await registry.release(lease)
        idle.advance(by: .seconds(3_600))
        #expect(idle.sleeperCount == 0)
        #expect(factory.machines[0].stopCalls == 0)
        timers.resume()
        try await eventually("the idle timer starts") { idle.sleeperCount == 1 }
        idle.advance(by: .seconds(60))
        try await eventually("the machine stops") { await registry.status().isEmpty }
    }

    @Test func theDaemonTimerKeepsTheTimeItHadLeft() async throws {
        let timers = PausableClock(base: idle)
        let exits = OSAllocatedUnfairLock(initialState: 0)
        let lifetime = DaemonLifetime(
            clock: clock, idleClock: timers, readIdleTimeout: { .seconds(300) },
            onIdle: { _ in exits.withLock { $0 += 1 } })
        await lifetime.begin()
        try await eventually("the timer starts") { idle.sleeperCount == 1 }
        idle.advance(by: .seconds(200))
        timers.pause()
        try await eventually("the timer stops") { idle.sleeperCount == 0 }
        idle.advance(by: .seconds(3_600))
        #expect(exits.withLock { $0 } == 0)
        timers.resume()
        try await eventually("the timer goes on") { idle.sleeperCount == 1 }
        idle.advance(by: .seconds(100))
        try await eventually("the daemon exits") { exits.withLock { $0 } == 1 }
    }
}
