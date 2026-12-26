import Foundation
import MawClient
import MawCore
import MawDaemonKit
import MawProtocol
import MawXPC
import Testing

/// The daemon's service and `DaemonClient`, over real XPC connections through an anonymous
/// listener, with fake machines.
@Suite(.timeLimit(.minutes(2))) struct DaemonServiceTests {
    final class Daemon: Sendable {
        let clock = TestClock()
        let factory: FakeFactory
        let registry: MachineRegistry<TestClock>
        let sampler: FigureSampler<TestClock>
        let service: DaemonService<TestClock>
        let listener = XPCServiceListener.anonymous()
        let lines = LogLines()
        private let task: Task<Void, Never>
        private let follower: Task<Void, Never>

        let operations: DistributionOperations

        init(
            factory: FakeFactory = FakeFactory(), store: DistributionStore? = nil,
            operations: DistributionOperations = DistributionOperations(),
            logDirectory: URL? = nil,
            makeExporter: (
                @Sendable (MachineRegistry<TestClock>, DistributionOperations, DaemonLog) ->
                    Exporter
            )? = nil,
            makeImporter: (@Sendable (DistributionOperations, DaemonLog) -> Importer)? = nil,
            settings: SettingsReader? = nil, allowsSimulatedSleep: Bool = false,
            log: DaemonLog? = nil
        ) {
            let lines = self.lines
            let log = log ?? lines.log
            self.factory = factory
            self.operations = operations
            let (changes, continuation) = AsyncStream.makeStream(of: Void.self)
            registry = MachineRegistry(
                clock: clock, log: log, factory: factory.factory,
                stateChanged: { continuation.yield() }, operations: operations)
            sampler = FigureSampler(
                clock: clock, registry: registry, store: store, processes: FakeProcessTable([]))
            service = DaemonService(
                clock: clock, registry: registry,
                lifetime: DaemonLifetime(clock: clock) {}, canRunVirtualMachines: true,
                store: store, exporter: makeExporter?(registry, operations, log),
                importer: makeImporter?(operations, log), sampler: sampler,
                operations: operations,
                logDirectory: logDirectory, log: log, settings: settings,
                sleep: SleepCoordinator(
                    pauseTimers: {}, resumeTimers: {}, runningMachines: { [] },
                    sleepAwake: { try await Task.sleep(for: $0) }, waitWhilePaused: { _ in }),
                allowsSimulatedSleep: allowsSimulatedSleep)
            task = Task { [service, listener] in await service.serve(listener) }
            follower = Task { [sampler] in
                for await _ in changes {
                    await sampler.machinesChanged()
                }
            }
            listener.activate()
        }

        deinit {
            listener.cancel()
            task.cancel()
            follower.cancel()
        }

        func connect() async throws -> DaemonClient {
            try await DaemonClient.connect(
                over: XPCConnection(endpoint: listener.endpoint), label: "test")
        }

        /// Asks on a connection of its own, as the terminal app does.
        func macAccess(of machine: MachineID) async throws -> MacAccess {
            try await DaemonClient.macAccess(
                of: machine, over: XPCConnection(endpoint: listener.endpoint), label: "test",
                within: .seconds(5), clock: TestClock())
        }

        /// A connection that has not said hello.
        func rawConnection() -> XPCConnection {
            let connection = XPCConnection(endpoint: listener.endpoint)
            connection.activate()
            return connection
        }
    }

    /// The simulated sleep is refused by a daemon that does not allow it, and by one that does
    /// for a duration outside 1 to 600 s or a distribution that is not running; neither starts
    /// a machine.
    @Test func refusesASimulatedSleepUnlessAllowedRunningAndInRange() async throws {
        let distros = try TemporaryStore()
        try distros.install("Copy")
        let name = try DistroName("Copy")
        let refusing = Daemon(store: distros.store)
        let first = try await refusing.connect()
        defer { first.close() }
        #expect(try await first.simulateSleep(name, seconds: 30) == .refused(.notAllowed))

        let allowing = Daemon(store: distros.store, allowsSimulatedSleep: true)
        let second = try await allowing.connect()
        defer { second.close() }
        #expect(
            try await second.simulateSleep(name, seconds: 601)
                == .refused(.durationOutOfRange(seconds: 601)))
        #expect(try await second.simulateSleep(name, seconds: 30) == .refused(.notRunning(name)))
        #expect(refusing.factory.machines.isEmpty && allowing.factory.machines.isEmpty)
    }

    /// The answer is that of the running machine, and asking does not put off the stop of an
    /// idle one.
    @Test func macAccessIsTheRunningMachinesAnswer() async throws {
        let access = MacAccess.allowed(home: "/Users/ayse", folders: ["src"])
        let daemon = Daemon(factory: FakeFactory(access: access))
        // While a client is connected, the machine's timer is the only one.
        let observer = try await daemon.connect()
        defer { observer.close() }
        let client = try await daemon.connect()
        _ = try await client.openSession(on: .initramfs)
        #expect(try await daemon.macAccess(of: .initramfs) == access)

        client.close()
        try await eventually("the idle timer starts") { daemon.clock.sleeperCount == 1 }
        daemon.clock.advance(by: .seconds(59))
        #expect(try await daemon.macAccess(of: .initramfs) == access)
        daemon.clock.advance(by: .seconds(1))
        try await eventually("the machine stops") {
            daemon.factory.machines.first?.stopCalls == 1
        }
    }

    /// A machine that does not run, or has not started yet, is refused, and asking starts none.
    @Test func macAccessRefusesAStoppedMachine() async throws {
        let factory = FakeFactory(access: .allowed(home: "/Users/ayse", folders: nil)) { _ in
            (nil, holdsStart: true)
        }
        let daemon = Daemon(factory: factory)
        #expect(try await daemon.macAccess(of: .initramfs) == .refused(.machineStopping))
        #expect(factory.machines.isEmpty)

        let client = try await daemon.connect()
        defer { client.close() }
        async let session = client.openSession(on: .initramfs)
        try await eventually("the machine starts") {
            factory.machines.first?.isWaitingToStart == true
        }
        #expect(try await daemon.macAccess(of: .initramfs) == .refused(.machineStopping))
        factory.machines.first?.finishStart()
        _ = try await session
    }

    @Test func greetsWithItsVersion() async throws {
        let daemon = Daemon()
        let client = try await daemon.connect()
        defer { client.close() }
        #expect(client.daemon.version == MawVersion.current)
        #expect(client.daemon.interfaceVersion == DaemonInterface.version)
        #expect(client.daemon.processID == getpid())
    }

    @Test func opensASessionWithAnAgentConnection() async throws {
        let daemon = Daemon()
        let client = try await daemon.connect()
        defer { client.close() }

        let session = try await client.openSession(on: .initramfs)
        #expect(session.info.machine == .initramfs)
        #expect(session.agentConnection.rawValue >= 0)
        let status = try await client.status()
        #expect(status.machines.count == 1)
        #expect(status.machines.first?.sessionCount == 1)
        #expect(status.canRunVirtualMachines)
    }

    @Test func twoClientsShareOneMachine() async throws {
        let daemon = Daemon()
        let first = try await daemon.connect()
        let second = try await daemon.connect()
        defer {
            first.close()
            second.close()
        }
        async let a = first.openSession(on: .initramfs)
        async let b = second.openSession(on: .initramfs)
        _ = try await (a, b)

        #expect(daemon.factory.machines.count == 1)
        let status = try await first.status()
        #expect(status.machines.map(\.sessionCount) == [2])
    }

    @Test func closingTheConnectionReleasesTheSession() async throws {
        let daemon = Daemon()
        let observer = try await daemon.connect()
        defer { observer.close() }
        let client = try await daemon.connect()
        _ = try await client.openSession(on: .initramfs)
        #expect(try await observer.status().machines.first?.sessionCount == 1)

        client.close()
        try await eventually("the lease is released") {
            (try? await observer.status().machines.first?.sessionCount) == 0
        }
        try await eventually("the idle timer starts") { daemon.clock.sleeperCount == 1 }
        daemon.clock.advance(by: .seconds(60))
        try await eventually("the machine stops") {
            (try? await observer.status().machines.isEmpty) == true
        }
    }

    @Test func shutdownEndsOtherClientsSessionsWithTheReason() async throws {
        let daemon = Daemon()
        let client = try await daemon.connect()
        defer { client.close() }
        let session = try await client.openSession(on: .initramfs)

        let admin = try await daemon.connect()
        defer { admin.close() }
        let summary = try await admin.shutdown()
        #expect(summary == ShutdownSummary(stoppedMachines: [.initramfs], endedSessions: 1))

        for await event in client.events {
            #expect(
                event
                    == .sessionEnded(
                        SessionEnded(
                            sessionID: session.info.sessionID, machine: .initramfs,
                            reason: "maw --shutdown was run")))
            break
        }
        #expect(try await admin.status().machines.isEmpty)
    }

    @Test func returnsTheMachinesErrorToTheClient() async throws {
        let daemon = Daemon(
            factory: FakeFactory { _ in (.virtualizationEntitlementMissing, false) })
        let client = try await daemon.connect()
        defer { client.close() }
        await #expect(throws: MawError.virtualizationEntitlementMissing) {
            try await client.openSession(on: .initramfs)
        }
    }

    @Test func requiresHelloFirst() async throws {
        let daemon = Daemon()
        let connection = daemon.rawConnection()
        defer { connection.cancel() }
        let reply = try await connection.request(InterfaceCoding.encode(DaemonRequest.status))
            .get()
        #expect(
            try InterfaceCoding.decode(DaemonReply.self, from: reply, as: .client)
                == .failure(
                    .daemonProtocolError(reason: "the first request on a connection must be hello"))
        )
    }

    @Test func refusesAClientOfAnotherInterfaceVersion() async throws {
        let daemon = Daemon()
        let connection = daemon.rawConnection()
        defer { connection.cancel() }
        let current = DaemonInterface.version
        let hello = try InterfaceCoding.encode(
            DaemonRequest.hello(clientVersion: "9.0.0"), version: current + 1)
        let reply = try await connection.request(hello).get()
        #expect(
            try InterfaceCoding.decode(DaemonReply.self, from: reply, as: .client)
                == .failure(.daemonVersionMismatch(client: current + 1, daemon: current)))
    }

    /// A listener that answers `hello` with `welcome` at interface `version`, then, with
    /// `dropsAfterHello`, closes the connection.
    final class ScriptedDaemon: Sendable {
        let listener = XPCServiceListener.anonymous()
        private let task: Task<Void, Never>

        init(version: UInt32 = DaemonInterface.version, dropsAfterHello: Bool = false) {
            task = Task { [listener] in
                for await peer in listener.peers {
                    for await case .message(let message) in peer.events {
                        let welcome = DaemonReply.welcome(
                            DaemonInfo(version: "9.0.0", processID: 1, interfaceVersion: version))
                        if let reply = try? InterfaceCoding.encodeReply(
                            to: message, welcome, version: version)
                        {
                            peer.send(reply)
                        }
                        if dropsAfterHello {
                            try? await Task.sleep(for: .milliseconds(50))
                            peer.cancel()
                        }
                    }
                }
            }
            listener.activate()
        }

        deinit {
            listener.cancel()
            task.cancel()
        }

        func connect() async throws(MawError) -> DaemonClient {
            try await DaemonClient.connect(
                over: XPCConnection(endpoint: listener.endpoint), label: "test")
        }
    }

    @Test func reportsADaemonOfAnotherInterfaceVersion() async throws {
        let current = DaemonInterface.version
        let daemon = ScriptedDaemon(version: current + 1)
        await #expect(throws: MawError.daemonVersionMismatch(client: current, daemon: current + 1))
        {
            try await daemon.connect()
        }
    }

    @Test func reportsADaemonThatClosesTheConnection() async throws {
        let daemon = ScriptedDaemon(dropsAfterHello: true)
        let client = try await daemon.connect()
        defer { client.close() }

        for await event in client.events {
            #expect(event == .connectionLost)
            break
        }
        await #expect(throws: MawError.daemonConnectionLost(during: "the status request")) {
            try await client.status()
        }
    }

    @Test func doesNotReportItsOwnClosingAsALoss() async throws {
        let daemon = Daemon()
        let client = try await daemon.connect()
        client.close()
        var events: [DaemonClient.Event] = []
        for await event in client.events {
            events.append(event)
        }
        #expect(events.isEmpty)
    }
}
