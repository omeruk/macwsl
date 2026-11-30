import CMawSystem
import Testing

@testable import MawProtocol

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The guest's wait for the host's close (docs/protocol.md, "Framed byte streams", items 3 and
/// 4), and the three of its imprecisions that pull request 40's fourth code review found and
/// phase 09 A corrects.
@Suite(.timeLimit(.minutes(2))) struct ByteRelayCloseWaitTests {
    typealias Helpers = ByteRelayTests

    /// A host that aborts once its own end is written sends a byte after it, which the guest
    /// reads as invalid stream bytes and so as a reset, never as the host's close. Before the
    /// correction, the abort shut the connection down first, and a guest already waiting for
    /// the close read that as the close and reported a complete end.
    @Test func aHostsAbortAfterItsEndIsAResetForTheGuest() throws {
        let (client, plain) = try Helpers.pair()
        let (stream, peer) = try Helpers.pair()
        let host = Helpers.Ending()
        let relay = try #require(
            ByteRelay.start(plain: plain, stream: stream, role: .host, finished: host.report))
        _ = shutdown(client.rawValue, Int32(SHUT_WR))
        let frames = try #require(try Helpers.readFramesToEnd(peer))
        #expect(frames.last == Frame(type: .streamEnd))
        relay.abort()
        // What a guest that waits for the close reads after the host's end.
        let after = try #require(Helpers.readToEnd(peer))
        #expect(!after.isEmpty)
        #expect(host.wait() == .aborted)
    }

    /// What the guest does with what the host sends after its end: a byte is a reset, the end
    /// of the connection alone the host's close.
    @Test(arguments: [true, false])
    func theGuestTellsTheHostsAbortFromItsClose(byteAfterTheEnd: Bool) throws {
        let (plain, server) = try Helpers.pair()
        let (stream, host) = try Helpers.pair()
        let guest = Helpers.Ending()
        try #require(
            ByteRelay.start(
                plain: plain, stream: stream, role: .guest(closeWaitLimit: .seconds(60)),
                finished: guest.report) != nil)
        _ = shutdown(server.rawValue, Int32(SHUT_WR))
        let frames = try #require(try Helpers.readFramesToEnd(host))
        #expect(frames.last == Frame(type: .streamEnd))
        try writeAll(FramedStream.endFrame + (byteAfterTheEnd ? [0] : []), to: host.rawValue)
        host.close()
        #expect(guest.wait() == (byteAfterTheEnd ? .aborted : .completed))
    }

    /// The limit starts once the guest's own end is written, never before it. Before the
    /// correction, it could start up to one poll interval earlier, while the end was still
    /// being written, and a limit shorter than that interval could expire the moment the end
    /// was written. Here the guest's server closes just before the guest's first wait of one
    /// second ends.
    @Test func theLimitStartsOnceTheGuestsEndIsWritten() throws {
        let (plain, server) = try Helpers.pair()
        let (stream, host) = try Helpers.pair()
        let guest = Helpers.Ending()
        try #require(
            ByteRelay.start(
                plain: plain, stream: stream, role: .guest(closeWaitLimit: .zero),
                finished: guest.report) != nil)
        try writeAll(FramedStream.endFrame, to: host.rawValue)
        usleep(950_000)
        let closed = ContinuousClock.now
        server.close()
        let ended = guest.wait(within: .seconds(5))
        #expect(ContinuousClock.now - closed >= ByteRelay.minimumCloseWaitLimit)
        guard case .closedWithoutAcknowledgement = ended else {
            Issue.record("the relay ended \(ended.map { "\($0)" } ?? "never")")
            return
        }
    }

    /// Once the host has ended the connection, the guest's wait for its own end to be written
    /// gives up after the limit without progress, and the relay aborts: a host that half-closed
    /// and stopped reading cannot hold the guest without end. Before the correction, the wait
    /// had no deadline. The wait is called directly, as `ByteRelayTests` does, with a server
    /// whose 4 MiB the host does not read.
    @Test func theWaitForTheGuestsEndHasADeadlineWithoutProgress() throws {
        let (plain, server) = try Helpers.pair()
        let (host, stream) = try Helpers.pair()
        _ = maw_suppress_sigpipe(server.rawValue)
        let guest = Helpers.Ending()
        let relay = try #require(
            ByteRelay.start(
                plain: plain, stream: stream, role: .guest(closeWaitLimit: .milliseconds(300)),
                finished: guest.report))
        #expect(
            startDetachedThread {
                try? writeAll([UInt8](repeating: 4, count: 4 << 20), to: server.rawValue)
                server.close()
            })
        let result = Helpers.WaitResult()
        #expect(
            startDetachedThread {
                let written = relay.sendingDirectionWroteItsEnd()
                result.lock.withLock { result.written = written }
            })
        #expect(result.wait(within: .seconds(5)) == false)
        #expect(guest.wait(within: .seconds(5)) == .aborted)
        _ = host
    }

    /// The wait counts only time without progress: a write that moves resets it.
    @Test func theWaitForTheGuestsEndCountsOnlyTimeWithoutProgress() {
        let start = ContinuousClock.now
        var wait = ByteRelay.EndWriteWait(limit: .seconds(1), bytesSent: 0, now: start)
        let early = wait.hasExpired(bytesSent: 0, now: start + .milliseconds(900))
        let progressed = wait.hasExpired(bytesSent: 10, now: start + .milliseconds(1_500))
        let within = wait.hasExpired(bytesSent: 10, now: start + .milliseconds(2_400))
        let expired = wait.hasExpired(bytesSent: 10, now: start + .milliseconds(2_500))
        #expect(!early)
        #expect(!progressed)
        #expect(!within)
        #expect(expired)
    }

    /// A guest server that sends nothing for longer than the limit, but has not ended, is not
    /// cut off: only a write that waits counts against the limit.
    @Test func anIdleGuestServerIsNotCutOff() throws {
        let (plain, server) = try Helpers.pair()
        let (stream, host) = try Helpers.pair()
        let guest = Helpers.Ending()
        try #require(
            ByteRelay.start(
                plain: plain, stream: stream, role: .guest(closeWaitLimit: .zero),
                finished: guest.report) != nil)
        try writeAll(FramedStream.endFrame, to: host.rawValue)
        usleep(1_500_000)
        #expect(guest.now == nil)
        try writeAll([1, 2, 3], to: server.rawValue)
        server.close()
        let frames = try #require(try Helpers.readFramesToEnd(host))
        #expect(frames.dropLast().flatMap(\.payload) == [1, 2, 3])
        guard case .closedWithoutAcknowledgement = guest.wait(within: .seconds(5)) else {
            Issue.record("the relay did not close the connection itself")
            return
        }
    }

    /// The limit in force: one shorter than `minimumCloseWaitLimit` is raised to it.
    @Test func raisesAShortLimit() {
        #expect(ByteRelay.closeWaitLimit(.zero) == ByteRelay.minimumCloseWaitLimit)
        #expect(ByteRelay.closeWaitLimit(.seconds(-1)) == ByteRelay.minimumCloseWaitLimit)
        #expect(ByteRelay.closeWaitLimit(.seconds(120)) == .seconds(120))
    }
}
