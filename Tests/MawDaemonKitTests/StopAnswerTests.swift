import CMawSystem
import MawCore
import MawProtocol
import MawXPC
import Testing

@testable import MawDaemonKit

/// What the daemon takes from its question before an idle stop, over a connection to a scripted
/// agent (docs/decisions/0031-stopping-a-busy-guest.md). Only an answer without an obstacle lets
/// the stop happen.
@Suite(.timeLimit(.minutes(2))) struct StopAnswerTests {
    /// Bounds each side, so that neither outlives its test for long; no test waits for it.
    static let patience = Duration.seconds(60)

    /// Asks an agent that replies to `stopReadiness` with `reply`, or never with `nil`.
    static func answer(
        _ reply: ControlMessage?, within limit: Duration = patience
    ) async -> StopAnswer {
        let client = GuestAgentClient(replyTimeout: patience) {
            () throws(MawError) -> OwnedDescriptor in
            var fds: [Int32] = [-1, -1]
            guard maw_socketpair(&fds) == 0 else {
                throw .guestAgentUnavailable(reason: "socketpair")
            }
            let agentSide = OwnedDescriptor(fds[1])
            _ = startDetachedThread {
                let deadline = ContinuousClock.now + patience
                guard let agent = try? FrameConnection(agentSide),
                    (try? agent.exchangeVersions(until: deadline)) != nil,
                    (try? agent.receiveControl(until: deadline, expecting: "")) == .stopReadiness
                else { return }
                if let reply {
                    agent.enqueue(.control(reply))
                    try? agent.flush(until: deadline)
                }
                // Until the daemon closes its side.
                _ = try? agent.receiveFrame(until: deadline)
            }
            return OwnedDescriptor(fds[0])
        }
        return await StopAnswer.asking(client, within: limit)
    }

    @Test func takesTheAgentsAnswer() async {
        #expect(await Self.answer(.stopReady(obstacle: nil)) == .notBusy)
        #expect(
            await Self.answer(.stopReady(obstacle: .unattendedUpgrade))
                == .busy(.unattendedUpgrade))
    }

    /// An agent that cannot tell, one that serves 64 connections, and one that answers
    /// something else.
    @Test(arguments: [
        ControlMessage.error(AgentError(.readinessFailed, "busctl: no bus")),
        .error(AgentError(.busy, "64 connections")), .shutdownAcknowledged,
    ])
    func aRefusalIsNotAnAnswer(_ reply: ControlMessage) async {
        let answer = await Self.answer(reply)
        guard case .unclear(.guestAgentFailed) = answer else {
            Issue.record("\(answer)")
            return
        }
    }

    /// The limit holds for the whole question, whatever the client's own timeouts are.
    @Test func anAgentThatDoesNotReplyInTimeIsSilent() async {
        let started = ContinuousClock.now
        let answer = await Self.answer(nil, within: .milliseconds(100))
        #expect(ContinuousClock.now - started < Self.patience / 2)
        guard case .unanswered(.guestAgentUnavailable) = answer else {
            Issue.record("\(answer)")
            return
        }
    }

    @Test func anUnreachableAgentIsSilent() async {
        let client = GuestAgentClient { () throws(MawError) -> OwnedDescriptor in
            throw .guestAgentUnavailable(reason: "no connection")
        }
        let answer = await StopAnswer.asking(client, within: Self.patience)
        #expect(answer == .unanswered(.guestAgentUnavailable(reason: "no connection")))
    }

    /// A start that fails leaves a machine in which nobody works; it does not delay its error by
    /// the limit of a stop, nor outlast launchd's patience with the daemon.
    @Test func theTimeLimitsFitTheirPurposes() {
        #expect(VirtualMachineHandle.readinessLimit == .milliseconds(500))
        #expect(VirtualMachineHandle.failedStartStopLimit == .seconds(10))
        #expect(
            VirtualMachineHandle.agentReadyTimeout + VirtualMachineHandle.failedStartStopLimit
                < StopLimits.daemonExit)
    }
}
