import MawClient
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

    /// Without `--force`, one busy distribution keeps every distribution running, and the
    /// refusal names each busy one, in the order of their names.
    @Test func aBusyDistributionStopsNoneWithoutForce() async throws {
        let distros = try TemporaryStore()
        let names = ["Alpha", "Beta", "Gamma"]
        for name in names { try distros.install(name) }
        let daemon = DaemonServiceTests.Daemon(store: distros.store)
        let client = try await daemon.connect()
        defer { client.close() }
        for name in names.reversed() {
            try await daemon.registry.start(.distribution(try DistroName(name)))
        }
        let machines = Dictionary(
            uniqueKeysWithValues: daemon.factory.machines.map { ($0.machine.name, $0) })
        let gamma = try #require(machines["Gamma"])
        let alpha = try #require(machines["Alpha"])
        gamma.stopAnswer = .busy(TerminateTests.lock)
        alpha.stopAnswer = .busy(.unattendedUpgrade)

        await #expect(
            throws: MawError.stopRefused(
                busy: [
                    BusyDistribution(name: "Alpha", reason: "unattended-upgrade is running"),
                    BusyDistribution(name: "Gamma", reason: TerminateTests.lockReason),
                ], everyDistribution: true)
        ) {
            _ = try await client.shutdown(force: false)
        }
        for machine in machines.values {
            #expect(machine.stopQuestionCount == 1, "\(machine.machine.name)")
            #expect(machine.stopCalls == 0, "\(machine.machine.name)")
        }
        #expect(await daemon.registry.status().map(\.machine.name) == names)
    }

    /// A shutdown first waits for a start in progress, without asking, and then asks every
    /// running machine before it stops any: a machine that answered does not wait unasked for
    /// the rest of another's start.
    @Test func aRunningMachineIsAskedOnlyAfterAStartInProgress() async throws {
        let distros = try TemporaryStore()
        for name in ["Alpha", "Beta"] { try distros.install(name) }
        let events = StopEvents()
        let daemon = DaemonServiceTests.Daemon(
            factory: FakeFactory(events: events) { index in (nil, index == 1) },
            store: distros.store, log: events.log)
        let client = try await daemon.connect()
        defer { client.close() }
        try await daemon.registry.start(.distribution(try DistroName("Alpha")))
        let starting = Task {
            try? await daemon.registry.start(.distribution(try DistroName("Beta")))
        }
        _ = try await events.first { $0 == "Beta: starting" }
        let beta = daemon.factory.machines[1]
        defer { beta.finishStart() }

        let shutdown = Task { () async -> Result<ShutdownSummary, MawError> in
            do throws(MawError) {
                return .success(try await client.shutdown(force: false))
            } catch {
                return .failure(error)
            }
        }
        // The daemon waits for Beta's start: it says so in its log. Had it asked or stopped
        // Alpha, that would come first.
        let first = try await events.first {
            $0.contains("start is awaited before") || $0 == "Alpha: asked"
                || $0.hasSuffix(": stopping")
        }
        beta.finishStart()
        let result = try await value(of: shutdown)
        _ = try await value(of: starting)

        #expect(first.hasPrefix("log: "), "the first event was \(first)")
        let started = try #require(events.index(of: "Beta: started"))
        let asked = ["Alpha: asked", "Beta: asked"].map { events.index(of: $0) }
        let firstStop = events.all.firstIndex { $0.hasSuffix(": stopping") }
        for (name, index) in zip(["Alpha", "Beta"], asked) {
            let index = try #require(index, "\(name) was never asked")
            #expect(index > started, "\(name) was asked before Beta's start ended")
            #expect(index < (firstStop ?? .max), "\(name) was asked after a stop began")
        }
        #expect(throws: Never.self) { try result.get() }
        #expect(events.all.filter { $0.hasSuffix(": asked") }.count == 2)
    }

    /// A machine whose first start begins while the shutdown waits for another's start, and
    /// that runs when the shutdown asks, is asked like the others: busy, it stops the shutdown.
    @Test func aMachineThatStartsDuringTheWaitIsAsked() async throws {
        let distros = try TemporaryStore()
        for name in ["Alpha", "Gamma"] { try distros.install(name) }
        let events = StopEvents()
        let daemon = DaemonServiceTests.Daemon(
            factory: FakeFactory(events: events) { index in (nil, index == 0) },
            store: distros.store, log: events.log)
        let client = try await daemon.connect()
        defer { client.close() }
        let starting = Task {
            try? await daemon.registry.start(.distribution(try DistroName("Alpha")))
        }
        _ = try await events.first { $0 == "Alpha: starting" }
        let alpha = daemon.factory.machines[0]
        defer { alpha.finishStart() }

        let shutdown = Task { () async -> Result<ShutdownSummary, MawError> in
            do throws(MawError) {
                return .success(try await client.shutdown(force: false))
            } catch {
                return .failure(error)
            }
        }
        _ = try await events.first { $0.contains("start is awaited before") }
        try await daemon.registry.start(.distribution(try DistroName("Gamma")))
        daemon.factory.machines[1].stopAnswer = .busy(TerminateTests.lock)
        alpha.finishStart()
        let result = try await value(of: shutdown)
        _ = try await value(of: starting)

        #expect(
            throws: MawError.stopRefused(
                busy: [BusyDistribution(name: "Gamma", reason: TerminateTests.lockReason)],
                everyDistribution: true)
        ) { try result.get() }
        #expect(events.index(of: "Gamma: asked") != nil)
        #expect(!events.all.contains { $0.hasSuffix(": stopping") })
    }
}
