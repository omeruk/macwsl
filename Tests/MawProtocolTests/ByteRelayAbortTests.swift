import CMawSystem
import Testing

@testable import MawProtocol

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The host's abort while its sending direction writes the `streamEnd` frame, which the guest
/// must read as a reset (docs/protocol.md, "Framed byte streams", item 2).
@Suite(.timeLimit(.minutes(2))) struct ByteRelayAbortTests {
    typealias Helpers = ByteRelayTests

    /// A write function that sends the first `count` bytes of the `streamEnd` frame and then
    /// holds the writing direction until the test releases it. With 0 bytes, it holds before
    /// the write and then tries to send the whole frame.
    private final class HeldEnd: @unchecked Sendable {
        private let lock = ConditionLock()
        private let count: Int
        private var reached = false
        private var released = false

        init(after count: Int) { self.count = count }

        var send: ByteRelay.Send {
            { descriptor, bytes, size in
                let isEnd = UnsafeRawBufferPointer(start: bytes, count: size)
                    .elementsEqual(FramedStream.endFrame)
                guard isEnd else { return maw_send(descriptor, bytes, size) }
                let sent = self.count == 0 ? 0 : maw_send(descriptor, bytes, self.count)
                self.lock.withLock { self.reached = true }
                _ = Helpers.eventually { self.lock.withLock { self.released } }
                return self.count == 0 ? maw_send(descriptor, bytes, size) : sent
            }
        }

        var isReached: Bool { lock.withLock { reached } }
        func release() { lock.withLock { released = true } }
    }

    /// The guest has sent its own end and waits for the host's close, so that only the byte
    /// tells the abort from that close. With the whole frame sent, the guest reported a
    /// complete end before the correction, because the host recorded its end as written only
    /// after the write had returned.
    @Test(arguments: 0...5)
    func anAbortWhileTheEndIsWrittenIsAResetForTheGuest(bytesSent: Int) throws {
        let (client, hostPlain) = try Helpers.pair()
        let (hostStream, guestStream) = try Helpers.pair()
        let (guestPlain, server) = try Helpers.pair()
        let host = Helpers.Ending()
        let guest = Helpers.Ending()
        let guestsEnd = Helpers.Ending()
        let held = HeldEnd(after: bytesSent)
        try #require(
            ByteRelay.start(
                .socket(guestPlain), stream: guestStream,
                role: .guest(closeWaitLimit: .seconds(60)),
                sentEnd: { guestsEnd.report(.completed) }, finished: guest.report) != nil)
        let relay = try #require(
            ByteRelay.start(
                .socket(hostPlain), stream: hostStream, role: .host, send: held.send,
                finished: host.report))
        _ = shutdown(server.rawValue, Int32(SHUT_WR))
        try #require(guestsEnd.wait() != nil)
        _ = shutdown(client.rawValue, Int32(SHUT_WR))
        try #require(Helpers.eventually { held.isReached })
        relay.abort()
        held.release()
        #expect(host.wait() == .aborted)
        #expect(guest.wait() == .aborted)
    }

    /// The byte can also arrive before bytes of the frame, when the two writes run at once,
    /// which `HeldEnd` does not show, because it goes on only after the shutdown. The places
    /// 0 to 4 give the same six bytes.
    @Test(arguments: [0, 5])
    func aZeroByteInTheHostsEndIsAResetForTheGuest(position: Int) throws {
        let (plain, server) = try Helpers.pair()
        let (stream, host) = try Helpers.pair()
        let guest = Helpers.Ending()
        let guestsEnd = Helpers.Ending()
        try #require(
            ByteRelay.start(
                .socket(plain), stream: stream, role: .guest(closeWaitLimit: .seconds(60)),
                sentEnd: { guestsEnd.report(.completed) }, finished: guest.report) != nil)
        _ = shutdown(server.rawValue, Int32(SHUT_WR))
        try #require(guestsEnd.wait() != nil)
        var bytes = FramedStream.endFrame
        bytes.insert(0, at: position)
        try writeAll(bytes, to: host.rawValue)
        _ = shutdown(host.rawValue, Int32(SHUT_RDWR))
        #expect(guest.wait() == .aborted)
    }

    /// What the host sends in the same cases: the part of the frame, then one zero byte.
    @Test(arguments: 0...5)
    func anAbortSendsOneByteOnceTheEndHasBegun(bytesSent: Int) throws {
        let (client, plain) = try Helpers.pair()
        let (stream, peer) = try Helpers.pair()
        let host = Helpers.Ending()
        let held = HeldEnd(after: bytesSent)
        let relay = try #require(
            ByteRelay.start(
                .socket(plain), stream: stream, role: .host, send: held.send,
                finished: host.report))
        _ = shutdown(client.rawValue, Int32(SHUT_WR))
        try #require(Helpers.eventually { held.isReached })
        relay.abort()
        held.release()
        #expect(host.wait() == .aborted)
        #expect(Helpers.readToEnd(peer) == Array(FramedStream.endFrame.prefix(bytesSent)) + [0])
    }

    /// A host's end that would fill the connection to the last byte leaves no room for the
    /// abort's byte, and the guest read the abort as a complete end. The test fills the
    /// connection's buffer, frees exactly the room of the data's frame and the end, and then
    /// gives what the host sent to a guest's relay, which must report an abort. With a send
    /// low-water mark of 1, the relay raises the mark to 6, or the end would fill the room.
    @Test(arguments: [nil, 1] as [Int32?])
    func anAbortAfterAnEndThatWouldFillTheConnectionIsAResetForTheGuest(
        lowWaterMark: Int32?
    ) throws {
        let (client, plain) = try Helpers.pair()
        let (stream, peer) = try Helpers.pair()
        try #require(maw_set_nonblocking(stream.rawValue) == 0)
        if var mark = lowWaterMark {
            let size = socklen_t(MemoryLayout<Int32>.size)
            try #require(setsockopt(stream.rawValue, SOL_SOCKET, SO_SNDLOWAT, &mark, size) == 0)
        }
        var filled = 0
        var byte: UInt8 = 0x78
        while maw_send(stream.rawValue, &byte, 1) == 1 { filled += 1 }
        try #require(errno == EAGAIN && filled > 0, "errno \(errno) after \(filled) bytes")
        let data = Array("0123456789".utf8)
        let frame = Frame(type: .streamData, payload: data).encoded
        let room = frame.count + FramedStream.endFrame.count
        var freed = [UInt8](repeating: 0, count: room)
        try #require(read(peer.rawValue, &freed, room) == room)
        let host = Helpers.Ending()
        let sentEnd = Helpers.Ending()
        let started = ByteRelay.start(
            .socket(plain), stream: stream, role: .host,
            sentEnd: { sentEnd.report(.completed) }, finished: host.report)
        let relay = try #require(started)
        var mark: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        try #require(getsockopt(stream.rawValue, SOL_SOCKET, SO_SNDLOWAT, &mark, &size) == 0)
        #expect(mark >= 6, "the send low-water mark is \(mark)")
        try writeAll(data, to: client.rawValue)
        _ = shutdown(client.rawValue, Int32(SHUT_WR))
        // The relay aborts once it has written its end, or once it waits for room to write it.
        try #require(
            Helpers.eventually { sentEnd.now != nil || relay.waitsForRoomForItsEnd },
            "the relay neither wrote its end nor waited for room")
        relay.abort()
        #expect(host.wait() == .aborted)
        let received = try #require(Helpers.readToEnd(peer))
        let sent = Array(received.dropFirst(filled - room))
        #expect(Array(sent.prefix(frame.count)) == frame, "\(sent)")
        // What the host sent after the bytes that the test wrote, given to a guest's relay that
        // has sent its own end and waits for the host's close.
        let (guestPlain, server) = try Helpers.pair()
        let (guestStream, hostSide) = try Helpers.pair()
        let guest = Helpers.Ending()
        let guestsEnd = Helpers.Ending()
        try #require(
            ByteRelay.start(
                .socket(guestPlain), stream: guestStream,
                role: .guest(closeWaitLimit: .seconds(60)),
                sentEnd: { guestsEnd.report(.completed) }, finished: guest.report) != nil)
        _ = shutdown(server.rawValue, Int32(SHUT_WR))
        try #require(guestsEnd.wait() != nil)
        try writeAll(sent, to: hostSide.rawValue)
        _ = shutdown(hostSide.rawValue, Int32(SHUT_RDWR))
        #expect(guest.wait() == .aborted, "the host sent \(sent)")
        withExtendedLifetime(client) {}
    }

    /// Before its end, the host's abort needs no byte: the connection then ends without a
    /// `streamEnd` frame, which the guest reads as an early end.
    @Test func anAbortBeforeTheEndSendsNothing() throws {
        let (client, plain) = try Helpers.pair()
        let (stream, peer) = try Helpers.pair()
        let host = Helpers.Ending()
        let relay = try #require(
            ByteRelay.start(plain: plain, stream: stream, role: .host, finished: host.report))
        relay.abort()
        #expect(host.wait() == .aborted)
        #expect(Helpers.readToEnd(peer) == [])
        withExtendedLifetime(client) {}
    }
}
