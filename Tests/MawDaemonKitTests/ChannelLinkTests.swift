import CMawSystem
import Darwin
import MawCore
import MawProtocol
import Testing

@testable import MawDaemonKit

/// The daemon's side of a channel to the agent, with the test as the agent at the other end of
/// a socket pair.
@Suite(.timeLimit(.minutes(1))) struct ChannelLinkTests {
    /// The limit of the test's writes and of the version exchange, whose data the other side
    /// has already written.
    static let patience = Duration.seconds(5)

    /// How many sleeps of 5 ms `firstFrame(of:)` waits: at least 5 seconds of the test's own
    /// running.
    static let sleeps = 1_000

    /// The first frame that `link` hands on, or `nil` if none comes within `sleeps` sleeps of
    /// 5 ms. A number of sleeps, not one sleep of a fixed length on the real clock: a delay of
    /// the test uses up one sleep, so a frame that arrived meanwhile is handed on before the
    /// wait ends.
    static func firstFrame(of link: ChannelLink) async -> Frame? {
        await withTaskGroup(of: Frame?.self) { group in
            group.addTask {
                for await frame in link.frames { return frame }
                return nil
            }
            group.addTask {
                for _ in 0..<sleeps {
                    do {
                        try await Task.sleep(for: .milliseconds(5))
                    } catch {
                        return nil
                    }
                }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// A frame that the agent sent right after its version can reach the daemon in the same
    /// read as the version, so the version exchange decodes it too. The link hands it on
    /// without waiting for more input from the agent.
    @Test func handsOnAFrameThatCameWithTheVersion() async throws {
        var fds: [Int32] = [-1, -1]
        try #require(maw_socketpair(&fds) == 0)
        let agent = try FrameConnection(OwnedDescriptor(fds[1]))
        let host = try FrameConnection(OwnedDescriptor(fds[0]))
        let query = Frame.dns(.dnsQuery, tag: 7, message: [1, 2, 3])
        agent.enqueue(.version())
        agent.enqueue(query)
        try agent.flush(until: .now + Self.patience)

        let version = try host.exchangeVersions(
            until: .now + Self.patience, thenSending: [.control(.dns)])
        #expect(version == ProtocolVersion.current)
        let link = try ChannelLink(connection: host) { _ in }
        defer { link.close() }

        let frame = await Self.firstFrame(of: link)
        #expect(frame == query)
    }
}
