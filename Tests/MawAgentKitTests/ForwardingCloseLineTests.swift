import MawProtocol
import Testing

@testable import MawAgentKit

/// The agent's line for a forwarded connection that the host did not close names the limit in
/// force, which `ByteRelay` raises to `minimumCloseWaitLimit`, not the configured one.
@Suite struct ForwardingCloseLineTests {
    @Test func namesTheLimitInForce() {
        let line = ForwardingChannel.unacknowledgedCloseLine(
            limit: .zero, sendQueueVisible: true, count: 3)
        #expect(
            line == "closed a forwarded connection that the host did not close within "
                + "\(ByteRelay.minimumCloseWaitLimit) without progress (3 on this channel)")
    }

    @Test func saysWhenOnlyTimeCounted() {
        let line = ForwardingChannel.unacknowledgedCloseLine(
            limit: .seconds(120), sendQueueVisible: false, count: 1)
        #expect(line.contains("within 120.0 seconds (its send queue could not be read"))
    }
}
