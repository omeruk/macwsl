import MawCore
import MawDaemonKit
import MawProtocol
import Testing

/// The idle stop asks the guest first, and waits while it is busy
/// (docs/decisions/0031-stopping-a-busy-guest.md). The registry's idle timeout is a minute here,
/// and the test's clock moves only when the test says so.
@Suite(.timeLimit(.minutes(2))) struct IdleStopTests {
    let clock = TestClock()
    let lines = LogLines()
    let factory = FakeFactory()
    let registry: MachineRegistry<TestClock>
    let ended = EndedLeases()

    static let locked = StopAnswer.busy(.packageLock(path: .frontend))
    static let silent = StopAnswer.unanswered(.guestAgentUnavailable(reason: "timed out"))

    init() {
        registry = MachineRegistry(clock: clock, log: lines.log, factory: factory.factory)
    }

    /// A machine whose only session has ended, with its idle timer running.
    func idleMachine(_ answer: StopAnswer) async throws -> FakeMachine {
        let (lease, _) = try await registry.openSession(on: .initramfs, onEnd: ended.handler)
        let machine = factory.machines[0]
        machine.stopAnswer = answer
        await registry.release(lease)
        try await eventually("the idle timer starts") { clock.sleeperCount == 1 }
        return machine
    }

    /// Lets the idle timer end, and waits until the daemon has asked for the `count`th time and
    /// started the timer again, or has stopped the machine.
    func passAnInterval(_ machine: FakeMachine, question count: Int) async throws {
        clock.advance(by: .seconds(60))
        try await eventually("question \(count) is answered or the machine stops") {
            (machine.stopQuestionCount == count && clock.sleeperCount == 1)
                || machine.stopCalls > 0
        }
        try #require(machine.stopCalls == 0, "the machine was stopped: \(lines.all)")
    }

    var postponements: [String] { lines.all.filter { $0.contains("idle stop postponed") } }

    @Test func aReadyGuestStopsAtOnce() async throws {
        let machine = try await idleMachine(.notBusy)
        clock.advance(by: .seconds(60))
        try await eventually("the machine stops") { await registry.status().isEmpty }
        #expect(machine.stopQuestionCount == 1)
        #expect(machine.stopCalls == 1)
        #expect(lines.count(containing: "Mac program for 60 s, and its guest is not busy") == 1)
        #expect(postponements.isEmpty)
    }

    /// Each question is one idle interval after the last, the reason is logged when it is new,
    /// and the machine stops at the first question that the guest answers with "not busy".
    @Test func aBusyGuestPostponesTheIdleStop() async throws {
        let machine = try await idleMachine(Self.locked)
        for question in 1...3 {
            try await passAnInterval(machine, question: question)
        }
        machine.stopAnswer = .busy(.unattendedUpgrade)
        try await passAnInterval(machine, question: 4)
        #expect(postponements.count == 4)
        #expect(
            postponements.map { $0.contains("(/var/lib/dpkg/lock-frontend is locked)") }
                == [true, false, false, false], "\(postponements)")
        #expect(postponements.last?.contains("unattended-upgrade is running") == true)
        #expect(postponements[1].contains("(2)") && postponements[2].contains("(3)"))

        machine.stopAnswer = .notBusy
        clock.advance(by: .seconds(60))
        try await eventually("the machine stops") { await registry.status().isEmpty }
        #expect(machine.stopCalls == 1)
        #expect(machine.powerKeyPresses == 0)
    }

    @Test func aReadinessTimeoutCountsAsBusy() async throws {
        let machine = try await idleMachine(Self.silent)
        try await passAnInterval(machine, question: 1)
        try await passAnInterval(machine, question: 2)
        #expect(postponements.count == 2)
        #expect(postponements.first?.contains("timed out") == true, "\(postponements)")
    }

    /// A guest that answers is never stopped, however long it is busy; the daemon says so once.
    @Test func aGuestThatIsBusyForAnHourIsReportedAndKeepsRunning() async throws {
        let machine = try await idleMachine(Self.locked)
        for question in 1...60 {
            try await passAnInterval(machine, question: question)
        }
        #expect(lines.count(containing: "busy for 60 minutes") == 0)
        for question in 61...130 {
            try await passAnInterval(machine, question: question)
        }
        #expect(lines.count(containing: "busy for 60 minutes") == 1)
        #expect(machine.powerKeyPresses == 0)
    }

    /// After 60 minutes without an answer, the daemon presses the power key, once, and forces
    /// nothing.
    @Test func anUnansweredGuestGetsAnOrderlyStopAfter60Minutes() async throws {
        let machine = try await idleMachine(Self.silent)
        for question in 1...60 {
            try await passAnInterval(machine, question: question)
        }
        #expect(machine.powerKeyPresses == 0, "pressed before 60 minutes had passed")
        try await passAnInterval(machine, question: 61)
        #expect(machine.powerKeyPresses == 1)
        for question in 62...125 {
            try await passAnInterval(machine, question: question)
        }
        #expect(machine.powerKeyPresses == 1, "the power key is pressed once")

        machine.crash("the guest powered off")
        try await eventually("the stop is noticed") { await registry.status().isEmpty }
        #expect(machine.stopCalls == 0)
        #expect(lines.count(containing: "stopped after its power key was pressed") == 1)
        #expect(lines.count(containing: "unexpectedly") == 0)
    }

    /// An answer starts the 60 minutes again.
    @Test func anAnswerStartsTheSilentHourAgain() async throws {
        let machine = try await idleMachine(Self.silent)
        for question in 1...59 {
            try await passAnInterval(machine, question: question)
        }
        machine.stopAnswer = Self.locked
        try await passAnInterval(machine, question: 60)
        machine.stopAnswer = Self.silent
        for question in 61...120 {
            try await passAnInterval(machine, question: question)
        }
        #expect(machine.powerKeyPresses == 0)
        try await passAnInterval(machine, question: 121)
        #expect(machine.powerKeyPresses == 1)
    }

    /// A forwarded connection or a Mac program means that the machine is in use and its agent
    /// works: questions without an answer before and after it do not add up to an hour.
    @Test func activityStartsTheSilentHourAgain() async throws {
        let machine = try await idleMachine(Self.silent)
        for question in 1...60 {
            try await passAnInterval(machine, question: question)
        }
        machine.activity?.add(1)
        try await eventually("the idle timer is cancelled") { clock.sleeperCount == 0 }
        machine.activity?.add(-1)
        try await eventually("the idle timer starts again") { clock.sleeperCount == 1 }
        for question in 61...120 {
            try await passAnInterval(machine, question: question)
        }
        #expect(machine.powerKeyPresses == 0)
        try await passAnInterval(machine, question: 121)
        #expect(machine.powerKeyPresses == 1)
    }

    /// A session that opens while the guest is being asked keeps the machine running, whatever
    /// the answer, and the daemon asks again after the session.
    @Test func aSessionDuringTheQuestionKeepsTheMachineRunning() async throws {
        let machine = try await idleMachine(.notBusy)
        machine.holdStopAnswers()
        clock.advance(by: .seconds(60))
        try await eventually("the guest is asked") { machine.stopQuestionCount == 1 }
        let (lease, _) = try await registry.openSession(on: .initramfs, onEnd: ended.handler)
        await registry.release(lease)
        try await eventually("the idle timer starts again") { clock.sleeperCount == 1 }
        machine.releaseStopAnswers()
        clock.advance(by: .seconds(60))
        try await eventually("the guest is asked again") { machine.stopQuestionCount == 2 }
        try await eventually("the machine stops") { await registry.status().isEmpty }
        #expect(machine.stopCalls == 1)
        #expect(ended.all.isEmpty)
    }

    /// The stop that a user asks for does not ask the guest.
    @Test func aRequestedStopAsksNothing() async throws {
        let machine = try await idleMachine(Self.locked)
        let summary = await registry.terminate(.initramfs, reason: "maw --terminate was run")
        #expect(summary.wasRunning)
        #expect(machine.stopCalls == 1)
        #expect(machine.stopQuestionCount == 0)
    }
}
