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

    /// While the daemon waits for a slow machine before it exits, a request starts no other:
    /// the exit would cut it off. After `maw --shutdown`, the next session starts one as usual.
    @Test(arguments: [false, true])
    func startsNoMachineOnceTheDaemonExits(_ exits: Bool) async throws {
        let factory = FakeFactory(holdsStop: true)
        let registry = MachineRegistry(clock: TestClock(), factory: factory.factory)
        let ended = EndedLeases()
        _ = try await registry.openSession(on: .initramfs, onEnd: ended.handler)
        let shutdown = Task {
            await registry.shutdown(reason: "the maw daemon is stopping", forGood: exits)
        }
        let slow = factory.machines[0]
        defer { slow.finishStop() }
        try await eventually("the machine is being stopped") { slow.isWaitingToStop }
        let other = MachineID.distribution(try DistroName("Ubuntu-24.04"))
        if exits {
            await #expect(
                throws: MawError.machineStopped(
                    machine: other.name, reason: "the maw daemon is stopping")
            ) {
                try await registry.openSession(on: other, onEnd: ended.handler)
            }
            #expect(factory.machines.count == 1)
        } else {
            _ = try await registry.openSession(on: other, onEnd: ended.handler)
            #expect(factory.machines.count == 2)
        }
        slow.finishStop()
        #expect(await shutdown.value.stoppedMachines == [.initramfs])
    }
}
