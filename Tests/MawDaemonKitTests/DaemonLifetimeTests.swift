import MawDaemonKit
import Testing
import os

@Suite(.timeLimit(.minutes(2))) struct DaemonLifetimeTests {
    let clock = TestClock()
    let exits = OSAllocatedUnfairLock(initialState: 0)

    func makeLifetime() -> DaemonLifetime<TestClock> {
        DaemonLifetime(clock: clock) { [exits] in exits.withLock { $0 += 1 } }
    }

    var exitCount: Int { exits.withLock { $0 } }

    @Test func exitsAfterFiveIdleMinutes() async throws {
        let lifetime = makeLifetime()
        await lifetime.begin()
        try await eventually("the timer starts") { clock.sleeperCount == 1 }

        clock.advance(by: .seconds(299))
        #expect(exitCount == 0)
        clock.advance(by: .seconds(1))
        try await eventually("the daemon exits") { exitCount == 1 }
    }

    @Test func aClientKeepsItRunning() async throws {
        let lifetime = makeLifetime()
        await lifetime.begin()
        await lifetime.clientConnected()
        try await eventually("the timer is cancelled") { clock.sleeperCount == 0 }
        clock.advance(by: .seconds(3_600))
        #expect(exitCount == 0)

        await lifetime.clientDisconnected()
        try await eventually("the timer starts") { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(300))
        try await eventually("the daemon exits") { exitCount == 1 }
    }

    @Test func aRunningMachineKeepsItRunning() async throws {
        let lifetime = makeLifetime()
        await lifetime.begin()
        await lifetime.setMachinesActive(true)
        clock.advance(by: .seconds(3_600))
        #expect(exitCount == 0)
        #expect(await lifetime.isIdle == false)

        await lifetime.setMachinesActive(false)
        try await eventually("the timer starts") { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(300))
        try await eventually("the daemon exits") { exitCount == 1 }
    }

    /// `daemonIdleTimeout` is read each time the daemon becomes idle, and a change applies from
    /// the next idle period.
    @Test func readsTheTimeoutForEachIdlePeriod() async throws {
        let timeout = OSAllocatedUnfairLock(initialState: Duration.seconds(30))
        let expired = OSAllocatedUnfairLock(initialState: [Duration]())
        let lifetime = DaemonLifetime(
            clock: clock, readIdleTimeout: { timeout.withLock { $0 } },
            onIdle: { after in expired.withLock { $0.append(after) } })
        await lifetime.begin()
        try await eventually("the timer starts") { clock.sleeperCount == 1 }
        timeout.withLock { $0 = .seconds(90) }
        clock.advance(by: .seconds(29))
        await lifetime.clientConnected()
        await lifetime.clientDisconnected()
        try await eventually("the timer starts again") { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(89))
        #expect(expired.withLock { $0 }.isEmpty)
        clock.advance(by: .seconds(1))
        try await eventually("the daemon exits") { expired.withLock { $0 } == [.seconds(90)] }
    }

    @Test func activityRestartsTheFullTimeout() async throws {
        let lifetime = makeLifetime()
        await lifetime.begin()
        try await eventually("the timer starts") { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(200))
        await lifetime.clientConnected()
        await lifetime.clientDisconnected()
        try await eventually("a new timer starts") { clock.sleeperCount == 1 }

        clock.advance(by: .seconds(200))
        #expect(exitCount == 0, "The earlier 200 seconds must not count.")
        clock.advance(by: .seconds(100))
        try await eventually("the daemon exits") { exitCount == 1 }
    }

    /// With an idle clock, as `mawd serve` gives `SuspendingClock`, time that passes on the
    /// other clock alone, as time asleep does, does not count toward the exit.
    @Test func leavesTimeAsleepOutOfTheTimer() async throws {
        let idleClock = TestClock()
        let lifetime = DaemonLifetime(
            clock: clock, idleClock: idleClock, readIdleTimeout: { .seconds(300) },
            onIdle: { [exits] _ in exits.withLock { $0 += 1 } })
        await lifetime.begin()
        try await eventually("the timer starts") { idleClock.sleeperCount == 1 }
        #expect(clock.sleeperCount == 0)
        clock.advance(by: .seconds(3_600))
        #expect(exitCount == 0)
        idleClock.advance(by: .seconds(300))
        try await eventually("the daemon exits") { exitCount == 1 }
    }

    @Test func exitsOnlyOnce() async throws {
        let lifetime = makeLifetime()
        await lifetime.begin()
        try await eventually("the timer starts") { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(300))
        try await eventually("the daemon exits") { exitCount == 1 }
        await lifetime.clientConnected()
        await lifetime.clientDisconnected()
        clock.advance(by: .seconds(600))
        #expect(exitCount == 1)
    }
}
