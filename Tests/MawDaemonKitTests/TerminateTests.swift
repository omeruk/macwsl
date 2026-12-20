import Foundation
import MawClient
import MawCore
import MawDaemonKit
import MawProtocol
import Testing

/// `maw --terminate` and `maw --shutdown` stop a busy distribution only with `--force`, and
/// name why they stopped none without it (docs/decisions/0031-stopping-a-busy-guest.md,
/// decision 10). Through the daemon's service, over XPC, with fake machines.
@Suite(.timeLimit(.minutes(1))) struct TerminateTests {
    enum Stop: String, CaseIterable, Sendable {
        case terminate, shutdown
    }

    static let lock = StopObstacle.packageLock(path: .frontend)
    static let lockReason = "a package operation is running (/var/lib/dpkg/lock-frontend is locked)"

    /// A daemon with `Ubuntu-24.04` installed and running, whose guest answers `answer`.
    struct Running {
        let distros: TemporaryStore
        let daemon: DaemonServiceTests.Daemon
        let client: DaemonClient
        let machine: FakeMachine

        init(answering answer: StopAnswer) async throws {
            distros = try TemporaryStore()
            try distros.install("Ubuntu-24.04")
            daemon = DaemonServiceTests.Daemon(store: distros.store)
            client = try await daemon.connect()
            try await daemon.registry.start(.distribution(try DistroName("Ubuntu-24.04")))
            machine = try #require(daemon.factory.machines.first)
            machine.stopAnswer = answer
        }

        func stop(_ stop: Stop, force: Bool) async throws {
            switch stop {
            case .terminate:
                try await client.terminate(try DistroName("Ubuntu-24.04"), force: force)
            case .shutdown:
                _ = try await client.shutdown(force: force)
            }
        }

        var isRunning: Bool {
            get async { await daemon.registry.status().map(\.state) == [.running] }
        }
    }

    static func refusal(_ stop: Stop, reason: String) -> MawError {
        .stopRefused(
            busy: [BusyDistribution(name: "Ubuntu-24.04", reason: reason)],
            everyDistribution: stop == .shutdown)
    }

    @Test(arguments: Stop.allCases)
    func aBusyGuestIsRefusedWithoutForce(_ stop: Stop) async throws {
        let running = try await Running(answering: .busy(Self.lock))
        defer { running.client.close() }
        await #expect(throws: Self.refusal(stop, reason: Self.lockReason)) {
            try await running.stop(stop, force: false)
        }
        #expect(running.machine.stopQuestionCount == 1)
        #expect(running.machine.stopCalls == 0)
        #expect(await running.isRunning)
    }

    /// A guest that does not answer within the question's limit counts as busy; the reason
    /// says that maw could not tell.
    @Test(arguments: Stop.allCases)
    func aReadinessTimeoutIsRefusedWithoutForce(_ stop: Stop) async throws {
        let running = try await Running(
            answering: .unanswered(.guestAgentUnavailable(reason: "no answer within 500 ms")))
        defer { running.client.close() }
        await #expect(
            throws: Self.refusal(
                stop,
                reason: "maw could not tell whether it is busy: the guest agent is not "
                    + "responding: no answer within 500 ms")
        ) {
            try await running.stop(stop, force: false)
        }
        #expect(running.machine.stopCalls == 0)
        #expect(await running.isRunning)
    }

    /// Only the article that begins the agent's errors is lowercased; a name keeps its case.
    @Test func anErrorKeepsTheCaseOfItsName() async throws {
        let running = try await Running(
            answering: .unclear(.distributionRunning(try DistroName("Ubuntu-24.04"))))
        defer { running.client.close() }
        await #expect(
            throws: Self.refusal(
                .terminate,
                reason: "maw could not tell whether it is busy: Ubuntu-24.04 is not stopped; "
                    + "only a stopped distribution can be exported")
        ) {
            try await running.stop(.terminate, force: false)
        }
    }

    @Test(arguments: Stop.allCases)
    func aGuestThatIsNotBusyStopsWithoutForce(_ stop: Stop) async throws {
        let running = try await Running(answering: .notBusy)
        defer { running.client.close() }
        try await running.stop(stop, force: false)
        #expect(running.machine.stopQuestionCount == 1)
        #expect(running.machine.stopCalls == 1)
        #expect(await running.daemon.registry.status().isEmpty)
    }

    /// With `--force`, nothing is asked: the stop proceeds as before.
    @Test(arguments: Stop.allCases)
    func aBusyGuestStopsWithForce(_ stop: Stop) async throws {
        let running = try await Running(answering: .busy(Self.lock))
        defer { running.client.close() }
        try await running.stop(stop, force: true)
        #expect(running.machine.stopQuestionCount == 0)
        #expect(running.machine.stopCalls == 1)
        #expect(await running.daemon.registry.status().isEmpty)
    }
}
