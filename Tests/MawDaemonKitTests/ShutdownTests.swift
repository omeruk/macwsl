import MawCore
import MawDaemonKit
import MawXPC
import Testing

/// `maw --shutdown` and the daemon's own exit stop every machine at the same time, so that
/// they take as long as the slowest one, not the sum.
@Suite(.timeLimit(.minutes(2))) struct ShutdownTests {
    @Test func stopsTheDistributionsInParallel() async throws {
        let factory = FakeFactory(holdsStop: true)
        let registry = MachineRegistry(clock: TestClock(), factory: factory.factory)
        let ended = EndedLeases()
        let machines = try ["Alpine", "Debian", "Ubuntu-24.04"].map {
            MachineID.distribution(try DistroName($0))
        }
        for machine in machines.reversed() {
            _ = try await registry.openSession(on: machine, onEnd: ended.handler)
        }
        let shutdown = Task { await registry.shutdown(reason: "maw --shutdown was run") }
        defer { for machine in factory.machines { machine.finishStop() } }
        try await eventually("every machine is being stopped at the same time") {
            factory.machines.allSatisfy(\.isWaitingToStop)
        }
        for machine in factory.machines { machine.finishStop() }
        let summary = await shutdown.value
        #expect(summary.stoppedMachines == machines)
        #expect(summary.endedSessions == 3)
        #expect(ended.all.count == 3)
        #expect(await registry.status().isEmpty)
    }
}
