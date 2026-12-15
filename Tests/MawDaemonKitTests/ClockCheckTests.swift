import Foundation
import IOKit.pwr_mgt
import MawCore
import MawDaemonKit
import MawProtocol
import Testing
import os

/// A clock that returns at once from each sleep and records the tolerance it was given.
struct ToleranceRecordingClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (left: Instant, right: Instant) -> Bool { left.offset < right.offset }
    }

    let tolerances = OSAllocatedUnfairLock(initialState: [Duration?]())
    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .nanoseconds(1) }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        tolerances.withLock { $0.append(tolerance) }
    }
}

/// The periodic check of the guests' clocks
/// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 19).
@Suite(.timeLimit(.minutes(1))) struct ClockCheckTests {
    let awake = TestClock()
    let wall = TestClock()
    let checks = TestClock()

    func makeCoordinator(
        _ machines: @escaping @Sendable () async -> [any MachineHandle],
        log: DaemonLog = DaemonLog()
    ) -> SleepCoordinator {
        SleepCoordinator(
            pauseTimers: {}, resumeTimers: {}, runningMachines: machines,
            sleepAwake: { [awake] in try await awake.sleep(for: $0) },
            waitWhilePaused: { [wall] in try await wall.sleep(for: $0) },
            waitForClockCheck: { [checks] in try await checks.sleep(for: $0) }, log: log)
    }

    @Test func checksEveryRunningMachineAtEachInterval() async throws {
        let machines = [try SleepingMachine("One"), try SleepingMachine("Two")]
        let coordinator = makeCoordinator({ machines })
        let running = Task { await coordinator.runClockChecks(every: .seconds(30)) }
        defer { running.cancel() }
        try await eventually("the first wait starts") { checks.sleeperCount == 1 }
        checks.advance(by: .seconds(29))
        #expect(machines.map(\.checkCalls) == [0, 0])
        checks.advance(by: .seconds(1))
        try await eventually("the clocks are checked") { machines.map(\.checkCalls) == [1, 1] }
        try await eventually("the next wait starts") { checks.sleeperCount == 1 }
        checks.advance(by: .seconds(30))
        try await eventually("the clocks are checked again") {
            machines.map(\.checkCalls) == [2, 2]
        }
        running.cancel()
        await running.value
        #expect(machines.map(\.clockCalls) == [0, 0], "The check logs only what it changes.")
    }

    @Test func aChangeOfTheMacsClockChecksTheClocksAtOnce() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator({ [machine] })
        let (events, sink) = AsyncStream.makeStream(of: SleepCoordinator.PowerEvent.self)
        sink.yield(.clockChanged)
        sink.finish()
        await coordinator.run(events)
        #expect(machine.checkCalls == 1)
    }

    /// While the Mac sleeps, nothing is checked: the wake and each clock gap set the clocks.
    @Test func checksNothingWhileTheMacSleeps() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = makeCoordinator({ [machine] })
        await coordinator.willSleep()
        #expect(await coordinator.checkClocks().isEmpty)
        #expect(await coordinator.macClockChanged().isEmpty)
        #expect(machine.checkCalls == 0)
        await coordinator.didWake()
        #expect(machine.clockCalls == 1)
        #expect(await coordinator.checkClocks().count == 1)
        #expect(machine.checkCalls == 1)
    }

    @Test func skipsAMachineInASimulatedSleep() async throws {
        let sleeper = try SleepingMachine("One")
        let other = try SleepingMachine("Two")
        let coordinator = makeCoordinator({ [sleeper, other] })
        let sleeping = Task {
            try await coordinator.simulateSleep(
                of: sleeper, name: try DistroName("One"), seconds: 30)
        }
        try await eventually("the simulated sleep starts") { wall.sleeperCount == 1 }
        let results = await coordinator.checkClocks()
        #expect(results.map(\.machine.name) == ["Two"])
        #expect(sleeper.checkCalls == 0 && other.checkCalls == 1)
        wall.advance(by: .seconds(30))
        _ = try await sleeping.value
    }

    /// A set is logged, a clock that is left is not, and a failure that repeats is logged once,
    /// and once more when a check succeeds again.
    @Test func logsAFailureOnceAndItsEnd() async throws {
        let lines = LogLines()
        let machine = try SleepingMachine("One")
        let failure = Result<ClockAdjustment, MawError>.failure(
            .guestAgentUnavailable(reason: "no reply"))
        machine.queueChecks(
            [.success(ClockAdjustment(offsetNanoseconds: 300_000_000, adjusted: true))]
                + Array(repeating: failure, count: 5)
                + [.success(ClockAdjustment(offsetNanoseconds: 1_000_000, adjusted: false))]
                + [failure])
        let coordinator = makeCoordinator({ [machine] }, log: lines.log)
        for _ in 0..<8 {
            await coordinator.checkClocks()
        }
        #expect(machine.checkCalls == 8)
        #expect(lines.count(containing: "its clock was 300 ms off and was set") == 1)
        #expect(lines.count(containing: "its clock could not be checked: ") == 2, "\(lines.all)")
        #expect(lines.count(containing: "its clock can be checked again") == 1, "\(lines.all)")
        #expect(lines.all.count == 4, "\(lines.all)")
    }

    /// A machine that stops during its check fails it, and that is no failure to log.
    @Test func doesNotLogTheFailureOfAMachineThatStopped() async throws {
        let lines = LogLines()
        let machine = try SleepingMachine("One")
        machine.queueChecks([.failure(.guestAgentUnavailable(reason: "the machine stopped"))])
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let coordinator = makeCoordinator(
            {
                let call = calls.withLock {
                    $0 += 1
                    return $0
                }
                return call == 1 ? [machine] : []
            }, log: lines.log)
        let results = await coordinator.checkClocks()
        #expect(results.count == 1 && results[0].adjustment == nil)
        #expect(lines.all.isEmpty, "\(lines.all)")
    }

    // MARK: The idle timers and the machines' states

    /// The check is no activity: a check during the idle time neither starts the machine's idle
    /// timer again nor holds it, so the machine stops when it would have without the check.
    @Test func aCheckNeitherRestartsNorHoldsTheIdleTimer() async throws {
        let clock = TestClock()
        let idle = TestClock()
        let factory = FakeFactory()
        let registry = MachineRegistry(clock: clock, idleClock: idle, factory: factory.factory)
        let coordinator = makeCoordinator(SleepCoordinator.running(in: registry))
        let (lease, _) = try await registry.openSession(on: .initramfs) { _, _ in }
        await registry.release(lease)
        try await eventually("the idle timer starts") { idle.sleeperCount == 1 }
        idle.advance(by: .seconds(30))
        #expect(await coordinator.checkClocks().count == 1)
        #expect(factory.machines[0].clockCheckCalls == 1)

        factory.machines[0].holdClockChecks()
        let held = Task { await coordinator.checkClocks() }
        try await eventually("the second check is held") {
            factory.machines[0].clockCheckCalls == 2
        }
        idle.advance(by: .seconds(29))
        #expect(factory.machines[0].stopCalls == 0)
        idle.advance(by: .seconds(1))
        try await eventually("the machine stops after 60 s idle in all") {
            await registry.status().isEmpty
        }
        factory.machines[0].releaseClockChecks()
        _ = await held.value
        #expect(factory.machines.count == 1 && factory.machines[0].startCalls == 1)
    }

    @Test func neverStartsAStoppedMachine() async throws {
        let clock = TestClock()
        let idle = TestClock()
        let factory = FakeFactory()
        let registry = MachineRegistry(clock: clock, idleClock: idle, factory: factory.factory)
        let coordinator = makeCoordinator(SleepCoordinator.running(in: registry))
        #expect(await coordinator.checkClocks().isEmpty)
        #expect(factory.machines.isEmpty)

        let (lease, _) = try await registry.openSession(on: .initramfs) { _, _ in }
        await registry.release(lease)
        try await eventually("the idle timer starts") { idle.sleeperCount == 1 }
        idle.advance(by: .seconds(60))
        try await eventually("the machine stops") { await registry.status().isEmpty }
        #expect(await coordinator.checkClocks().isEmpty)
        #expect(factory.machines.count == 1 && factory.machines[0].startCalls == 1)
        #expect(factory.machines[0].clockCheckCalls == 0)
        #expect(await registry.status().isEmpty)
    }

    @Test func skipsAMachineThatIsStarting() async throws {
        let clock = TestClock()
        let factory = FakeFactory { _ in (nil, true) }
        let registry = MachineRegistry(
            clock: clock, idleClock: TestClock(), factory: factory.factory)
        let coordinator = makeCoordinator(SleepCoordinator.running(in: registry))
        let opening = Task { try await registry.openSession(on: .initramfs) { _, _ in } }
        try await eventually("the start is held") {
            factory.machines.first?.isWaitingToStart == true
        }
        #expect(await coordinator.checkClocks().isEmpty)
        #expect(factory.machines[0].clockCheckCalls == 0)
        factory.machines[0].finishStart()
        let (lease, _) = try await opening.value
        #expect(await coordinator.checkClocks().count == 1)
        await registry.release(lease)
    }

    @Test func skipsAMachineThatIsStopping() async throws {
        let clock = TestClock()
        let idle = TestClock()
        let factory = FakeFactory(holdsStop: true)
        let registry = MachineRegistry(clock: clock, idleClock: idle, factory: factory.factory)
        let coordinator = makeCoordinator(SleepCoordinator.running(in: registry))
        let (lease, _) = try await registry.openSession(on: .initramfs) { _, _ in }
        await registry.release(lease)
        try await eventually("the idle timer starts") { idle.sleeperCount == 1 }
        idle.advance(by: .seconds(60))
        try await eventually("the stop is held") { factory.machines[0].isWaitingToStop }
        #expect(await coordinator.checkClocks().isEmpty)
        #expect(factory.machines[0].clockCheckCalls == 0)
        factory.machines[0].finishStop()
        try await eventually("the machine stops") { await registry.status().isEmpty }
    }

    // MARK: The wait between checks

    @Test func waitsWithATolerance() async throws {
        let clock = ToleranceRecordingClock()
        try await SleepCoordinator.waitForClockCheck(.seconds(30), on: clock)
        #expect(clock.tolerances.withLock { $0 } == [SleepCoordinator.clockCheckTolerance])
        #expect(SleepCoordinator.clockCheckTolerance > .zero)
        #expect(SleepCoordinator.clockCheckInterval == .seconds(30))
    }

    /// The checks, on the daemon's own wait, hold no power assertion: they neither keep the Mac
    /// awake nor wake it.
    @Test func holdsNoPowerAssertion() async throws {
        let machine = try SleepingMachine("One")
        let coordinator = SleepCoordinator(
            pauseTimers: {}, resumeTimers: {}, runningMachines: { [machine] },
            sleepAwake: { [awake] in try await awake.sleep(for: $0) })
        let running = Task { await coordinator.runClockChecks(every: .milliseconds(20)) }
        defer { running.cancel() }
        try await eventually("three checks run") { machine.checkCalls >= 3 }
        #expect(Self.powerAssertionsOfThisProcess() == 0)
        running.cancel()
        await running.value
    }

    /// The power assertions that this process holds, as `pmset -g assertions` lists them.
    static func powerAssertionsOfThisProcess() -> Int {
        var byProcess: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess,
            let dictionary = byProcess?.takeRetainedValue() as? [NSNumber: [Any]]
        else {
            Issue.record("IOPMCopyAssertionsByProcess failed")
            return -1
        }
        return dictionary[NSNumber(value: getpid())]?.count ?? 0
    }
}
