import MawCore
import MawProtocol
import MawXPC
import Testing
import os

@testable import MawDaemonKit

/// The question after a distribution's start, and the limits of its stop
/// (docs/decisions/0031-stopping-a-busy-guest.md).
@Suite(.timeLimit(.minutes(2))) struct PackageAuditingTests {
    /// Answers the questions in order, and counts them.
    final class Guest: Sendable {
        private let state: OSAllocatedUnfairLock<(answers: [PackageAudit?], asked: Int)>

        init(_ answers: [PackageAudit?]) {
            state = OSAllocatedUnfairLock(initialState: (answers, 0))
        }

        var asked: Int { state.withLock { $0.asked } }

        func answer() -> PackageAudit? {
            state.withLock { state in
                state.asked += 1
                return state.answers.isEmpty ? nil : state.answers.removeFirst()
            }
        }
    }

    static let found = PackageAudit(packages: ["systemd"])

    /// The first question comes after the delay, and the next ones only while a package
    /// operation runs, a minute apart.
    @Test func asksAgainWhileAPackageOperationRuns() async throws {
        let clock = TestClock()
        let guest = Guest([nil, nil, Self.found])
        let result = Task {
            try await PackageAuditing.result(clock: clock) { () throws(MawError) in guest.answer() }
        }
        try await eventually("the delay starts") { clock.sleeperCount == 1 }
        #expect(guest.asked == 0)
        clock.advance(by: PackageAuditing.delay)
        for question in 1...2 {
            try await eventually("question \(question) is answered") {
                guest.asked == question && clock.sleeperCount == 1
            }
            clock.advance(by: PackageAuditing.interval)
        }
        #expect(try await result.value == Self.found)
        #expect(guest.asked == 3)
    }

    /// A guest whose package operations never end is not asked for ever.
    @Test func givesUpAfterItsLastQuestion() async throws {
        let clock = TestClock()
        let guest = Guest([])
        let result = Task {
            try await PackageAuditing.result(clock: clock) { () throws(MawError) in guest.answer() }
        }
        for question in 0..<PackageAuditing.questions {
            try await eventually("the wait before question \(question + 1) starts") {
                guest.asked == question && clock.sleeperCount == 1
            }
            clock.advance(by: .seconds(60))
        }
        #expect(try await result.value == nil)
        #expect(guest.asked == PackageAuditing.questions)
    }

    @Test func passesAFailureOnAndDoesNotAskAgain() async throws {
        let clock = TestClock()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let result = Task {
            try await PackageAuditing.result(clock: clock) { () throws(MawError) in
                asked.withLock { $0 += 1 }
                throw .guestAgentFailed(reason: "packageAudit: dpkg")
            }
        }
        try await eventually("the delay starts") { clock.sleeperCount == 1 }
        clock.advance(by: PackageAuditing.delay)
        await #expect(throws: MawError.guestAgentFailed(reason: "packageAudit: dpkg")) {
            try await result.value
        }
        #expect(asked.withLock { $0 } == 1)
    }

    // MARK: The limits

    /// systemd gives a service 90 seconds by default; the initramfs machine, which runs no
    /// services, keeps its short limit.
    @Test func aDistributionHasLongerThanSystemdsDefaultToStop() throws {
        let distribution = MachineID.distribution(try DistroName("Ubuntu-24.04"))
        #expect(VirtualMachineHandle.stopLimit(of: distribution) == .seconds(100))
        #expect(VirtualMachineHandle.stopLimit(of: .initramfs) == .seconds(10))
        #expect(StopLimits.daemonExit > StopLimits.distribution)
    }
}
