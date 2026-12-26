import CMawSystem
import Testing

@testable import MawProtocol

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The plain sides other than a socket, which a Mac program's streams use
/// (docs/decisions/0025-mac-commands.md, decision 3).
@Suite(.timeLimit(.minutes(2))) struct ByteRelayPlainTests {
    typealias Helpers = ByteRelayTests

    static func pipePair() throws -> (read: OwnedDescriptor, write: OwnedDescriptor) {
        var fds: [Int32] = [-1, -1]
        try #require(maw_pipe(&fds) == 0)
        return (OwnedDescriptor(fds[0]), OwnedDescriptor(fds[1]))
    }

    /// Whether a write to the pipe finds no reader any more. A program that another test starts
    /// holds a copy of every descriptor between its fork and its exec, so the pipe can still have
    /// a reader for a moment after its own has been closed.
    static func losesItsReader(_ writer: OwnedDescriptor) -> Bool {
        Helpers.eventually { write(writer.rawValue, [4], 1) == -1 && errno == EPIPE }
    }

    static func isNonblocking(_ descriptor: Int32) -> Bool {
        fcntl(descriptor, F_GETFL) & O_NONBLOCK != 0
    }

    static func bytes(_ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
    }

    @Test func carriesTheGuestsInheritedInputToAMacPipeWithItsEnd() throws {
        // The guest's standard input, a pipe that the shell shares, and the Mac program's.
        let guestInput = try Self.pipePair()
        let macInput = try Self.pipePair()
        let (hostStream, guestStream) = try Helpers.pair()
        let host = Helpers.Ending()
        let guest = Helpers.Ending()
        try #require(
            ByteRelay.start(
                .pipes(reader: nil, writer: macInput.write), stream: hostStream, role: .host,
                finished: host.report) != nil)
        try #require(
            ByteRelay.start(
                .inherited(
                    reader: OwnedDescriptor(dup(guestInput.read.rawValue)), writer: nil),
                stream: guestStream, role: .guest(closeWaitLimit: .seconds(60)),
                finished: guest.report) != nil)
        let sent = Self.bytes(1 << 20)
        #expect(
            startDetachedThread {
                try? writeAll(sent, to: guestInput.write.rawValue)
                guestInput.write.close()
            })
        #expect(Helpers.readToEnd(macInput.read) == sent)
        #expect(host.wait() == .completed)
        #expect(guest.wait() == .completed)
        // The shell's descriptor was never made nonblocking.
        #expect(!Self.isNonblocking(guestInput.read.rawValue))
    }

    @Test func carriesAMacPipesOutputToTheGuestsInheritedOutput() throws {
        let macOutput = try Self.pipePair()
        let guestOutput = try Self.pipePair()
        let (hostStream, guestStream) = try Helpers.pair()
        let host = Helpers.Ending()
        let guest = Helpers.Ending()
        try #require(
            ByteRelay.start(
                .pipes(reader: macOutput.read, writer: nil), stream: hostStream, role: .host,
                finished: host.report) != nil)
        try #require(
            ByteRelay.start(
                .inherited(reader: nil, writer: OwnedDescriptor(dup(guestOutput.write.rawValue))),
                stream: guestStream, role: .guest(closeWaitLimit: .seconds(60)),
                finished: guest.report) != nil)
        guestOutput.write.close()
        let sent = Self.bytes(1 << 20)
        #expect(
            startDetachedThread {
                try? writeAll(sent, to: macOutput.write.rawValue)
                macOutput.write.close()
            })
        #expect(Helpers.readToEnd(guestOutput.read) == sent)
        #expect(host.wait() == .completed)
        #expect(guest.wait() == .completed)
    }

    /// A guest's client that is killed closes its connection. The relay of a pipe whose writer
    /// still runs, and writes nothing now, ends then and closes the pipe, so that the program's
    /// next write tells it that its reader has gone. A client that is still there keeps it.
    @Test func endsAPipesRelayOnceTheGuestHasGone() throws {
        let macOutput = try Self.pipePair()
        try #require(maw_suppress_sigpipe(macOutput.write.rawValue) == 0)
        let (hostStream, client) = try Helpers.pair()
        let host = Helpers.Ending()
        let relay = try #require(
            ByteRelay.start(
                .pipes(reader: macOutput.read, writer: nil), stream: hostStream, role: .host,
                finished: host.report))
        // A client has nothing to send for an output, and ends its direction at once.
        try writeAll(FramedStream.endFrame, to: client.rawValue)
        #expect(Helpers.eventually { relay.receivedEnd })
        try writeAll([1, 2, 3], to: macOutput.write.rawValue)
        #expect(Helpers.isReadable(client, within: 10_000))
        #expect(!relay.guestHasGone)
        #expect(host.now == nil)
        client.close()
        #expect(host.wait() == .aborted)
        #expect(Self.losesItsReader(macOutput.write))
    }

    /// Before the guest's end, bytes that wait in the connection are input that the program
    /// has not taken yet: the guest is still there.
    @Test func takesWaitingInputForNoSignOfAGuestThatHasGone() throws {
        let macInput = try Self.pipePair()
        let macOutput = try Self.pipePair()
        let (hostStream, client) = try Helpers.pair()
        let host = Helpers.Ending()
        try #require(maw_set_nonblocking(macInput.write.rawValue) == 0)
        let full = Self.bytes(4096)
        while write(macInput.write.rawValue, full, full.count) > 0 {}
        // The relay takes 16 bytes at a time, and the program's pipe has no room for them.
        try writeAll(Helpers.dataFrame(Self.bytes(64)), to: client.rawValue)
        let relay = try #require(
            ByteRelay.start(
                .pipes(reader: macOutput.read, writer: macInput.write), stream: hostStream,
                role: .host, bufferSize: 16, finished: host.report))
        #expect(!relay.guestHasGone)
        try writeAll([1, 2, 3], to: macOutput.write.rawValue)
        var frame = [UInt8](repeating: 0, count: 8)
        #expect(Helpers.isReadable(client, within: 10_000))
        #expect(read(client.rawValue, &frame, frame.count) == frame.count)
        #expect(frame == Helpers.dataFrame([1, 2, 3]))
        #expect(host.now == nil)
        relay.abort()
        #expect(host.wait() == .aborted)
    }

    /// A write function in which another writer of the pipe adds 16 bytes before each data frame
    /// goes out. The first frame waits until the test releases it.
    private final class OtherWriter: @unchecked Sendable {
        private let lock = ConditionLock()
        private let pipe: OwnedDescriptor
        private var reached = false
        private var released = false

        init(_ pipe: OwnedDescriptor) { self.pipe = pipe }

        var send: ByteRelay.Send {
            { descriptor, bytes, size in
                if size > FramedStream.endFrame.count {
                    try? writeAll([UInt8](repeating: 0, count: 16), to: self.pipe.rawValue)
                    self.lock.withLock { self.reached = true }
                    _ = Helpers.eventually { self.lock.withLock { self.released } }
                }
                return maw_send(descriptor, bytes, size)
            }
        }

        var isReached: Bool { lock.withLock { reached } }
        func release() { lock.withLock { released = true } }
    }

    /// Asked to end, a pipe's relay sends the bytes that the pipe holds at that moment, and its
    /// end, although a descendant of the program has the pipe open and goes on writing.
    @Test func endsAPipesStreamAfterWhatThePipeHolds() throws {
        let macOutput = try Self.pipePair()
        try writeAll(Self.bytes(64), to: macOutput.write.rawValue)
        let (hostStream, client) = try Helpers.pair()
        let host = Helpers.Ending()
        let other = OtherWriter(macOutput.write)
        let relay = try #require(
            ByteRelay.start(
                .pipes(reader: macOutput.read, writer: nil), stream: hostStream, role: .host,
                bufferSize: 16, send: other.send, finished: host.report))
        // The relay has taken 16 bytes, and the pipe holds 48 and the other writer's first 16.
        try #require(Helpers.eventually { other.isReached })
        relay.finishSending()
        other.release()
        let frames = try #require(try Helpers.readFramesToEnd(client))
        let data = frames.filter { $0.type == .streamData }.flatMap(\.payload)
        #expect(data == Self.bytes(64) + [UInt8](repeating: 0, count: 16))
        try writeAll(FramedStream.endFrame, to: client.rawValue)
        #expect(host.wait() == .completed)
        macOutput.write.close()
    }

    /// A write to the plain side that fails is recorded with its `errno` before the relay
    /// aborts, so that a Mac program's client can tell a reader that has gone from another
    /// failure (docs/decisions/0025-mac-commands.md, "Correction of 2026-12-19"): a pipe
    /// without its reader gives `EPIPE`, and a descriptor open for reading only `EBADF`.
    @Test func recordsTheErrorOfAWriteToThePlainSide() throws {
        // As the agent and the client do, so that the write to the pipe fails with EPIPE.
        signal(SIGPIPE, SIG_IGN)
        let gone = try Self.pipePair()
        gone.read.close()
        try #require(Self.losesItsReader(gone.write))
        let readOnly = OwnedDescriptor(open("/dev/null", O_RDONLY | O_CLOEXEC))
        try #require(readOnly.rawValue >= 0)
        for (writer, expected) in [(gone.write, EPIPE), (readOnly, EBADF)] {
            let (peer, guestStream) = try Helpers.pair()
            let guest = Helpers.Ending()
            let relay = try #require(
                ByteRelay.start(
                    .inherited(reader: nil, writer: OwnedDescriptor(dup(writer.rawValue))),
                    stream: guestStream, role: .guest(closeWaitLimit: .seconds(60)),
                    finished: guest.report))
            try writeAll(Helpers.dataFrame([1, 2, 3]) + FramedStream.endFrame, to: peer.rawValue)
            #expect(guest.wait() == .aborted)
            #expect(relay.plainWriteError == expected)
            #expect(!relay.receivedEnd)
            peer.close()
        }
        gone.write.close()
        readOnly.close()
    }

    /// A relay that completes, or that aborts because its stream ends early, records no failed
    /// write: the client then reports a connection that ended, not a write.
    @Test func recordsNoWriteErrorWithoutAFailedWrite() throws {
        for early in [false, true] {
            let output = try Self.pipePair()
            let (peer, guestStream) = try Helpers.pair()
            let guest = Helpers.Ending()
            let relay = try #require(
                ByteRelay.start(
                    .inherited(reader: nil, writer: OwnedDescriptor(dup(output.write.rawValue))),
                    stream: guestStream, role: .guest(closeWaitLimit: .seconds(60)),
                    finished: guest.report))
            output.write.close()
            try writeAll(
                Helpers.dataFrame([1, 2, 3]) + (early ? [] : FramedStream.endFrame),
                to: peer.rawValue)
            // A host closes only once the guest's end has come, which the relay without a
            // reader sends at once; the relay keeps its copy of the output open until then.
            var end = [UInt8](repeating: 0, count: FramedStream.endFrame.count)
            var received = 0
            while received < end.count {
                var ready = pollfd(fd: peer.rawValue, events: Int16(POLLIN), revents: 0)
                try #require(poll(&ready, 1, 10_000) > 0, "no end from the guest")
                let count = end.withUnsafeMutableBytes {
                    read(peer.rawValue, $0.baseAddress! + received, $0.count - received)
                }
                try #require(count > 0)
                received += count
            }
            #expect(end == FramedStream.endFrame)
            peer.close()
            #expect(guest.wait() == (early ? .aborted : .completed))
            #expect(relay.plainWriteError == nil)
            #expect(relay.receivedEnd == !early)
            #expect(Helpers.readToEnd(output.read) == [1, 2, 3])
        }
    }

    /// The host's abort after its end, which sends one zero byte, still aborts the guest's
    /// relay, but the output that came before the end has arrived in full: the relay records
    /// the end, and a Mac program's client takes the output for complete.
    @Test func keepsTheEndThatArrivedBeforeAnAbort() throws {
        let output = try Self.pipePair()
        let (peer, guestStream) = try Helpers.pair()
        let guest = Helpers.Ending()
        let relay = try #require(
            ByteRelay.start(
                .inherited(reader: nil, writer: OwnedDescriptor(dup(output.write.rawValue))),
                stream: guestStream, role: .guest(closeWaitLimit: .seconds(60)),
                finished: guest.report))
        output.write.close()
        try writeAll(
            Helpers.dataFrame([1, 2, 3]) + FramedStream.endFrame + [0], to: peer.rawValue)
        #expect(guest.wait() == .aborted)
        #expect(relay.receivedEnd)
        #expect(relay.plainWriteError == nil)
        #expect(Helpers.readToEnd(output.read) == [1, 2, 3])
        peer.close()
    }

    @Test func refusesDataForADirectionThePlainSideDoesNotHave() throws {
        let macOutput = try Self.pipePair()
        let (hostStream, peer) = try Helpers.pair()
        let host = Helpers.Ending()
        try #require(
            ByteRelay.start(
                .pipes(reader: macOutput.read, writer: nil), stream: hostStream, role: .host,
                finished: host.report) != nil)
        try writeAll(Helpers.dataFrame([1, 2, 3]), to: peer.rawValue)
        #expect(host.wait() == .aborted)
        macOutput.write.close()
    }

    @Test func endsAPseudoTerminalsOutputWhenTheProgramClosesIt() throws {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        try #require(maw_open_pty(&primary, &secondary, 24, 80) == 0)
        let (hostStream, peer) = try Helpers.pair()
        let host = Helpers.Ending()
        try #require(
            ByteRelay.start(
                .terminal(OwnedDescriptor(primary)), stream: hostStream, role: .host,
                finished: host.report) != nil)
        try writeAll(Array("out".utf8), to: secondary)
        close(secondary)
        let frames = try #require(try Helpers.readFramesToEnd(peer))
        let data = frames.filter { $0.type == .streamData }.flatMap(\.payload)
        #expect(String(decoding: data, as: UTF8.self) == "out")
        try writeAll(FramedStream.endFrame, to: peer.rawValue)
        #expect(host.wait() == .completed)
    }

    /// Keys typed after the program has closed its terminal have no reader: the write to the
    /// primary side fails with EIO, and the relay drops them (decision record 0025, "Correction
    /// of 2026-12-19"). A relay that resets its stream for such input fails this test, which
    /// types only after the output's end: until then, a program that another test starts can
    /// hold a copy of the terminal, and the keys come back as its echo.
    @Test func dropsInputForATerminalThatItsProgramHasClosed() throws {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        try #require(maw_open_pty(&primary, &secondary, 24, 80) == 0)
        let (hostStream, peer) = try Helpers.pair()
        let host = Helpers.Ending()
        try #require(
            ByteRelay.start(
                .terminal(OwnedDescriptor(primary)), stream: hostStream, role: .host,
                finished: host.report) != nil)
        try writeAll(Array("out".utf8), to: secondary)
        close(secondary)
        let frames = try #require(try Helpers.readFramesToEnd(peer))
        let data = frames.filter { $0.type == .streamData }.flatMap(\.payload)
        #expect(String(decoding: data, as: UTF8.self) == "out")
        try writeAll(Helpers.dataFrame(Array("typed".utf8)), to: peer.rawValue)
        try writeAll(FramedStream.endFrame, to: peer.rawValue)
        #expect(host.wait() == .completed)
    }

    /// `finishSending()` sends an inherited reader's end at once, while the reader has no input:
    /// a terminal's input has no end of its own, and the client finishes it after every Mac
    /// program. Waiting for the reader's poll interval instead cost up to 100 ms.
    @Test func finishesInheritedInputAtOnceWithoutInput() throws {
        let guestInput = try Self.pipePair()
        let (guestStream, peer) = try Helpers.pair()
        let guest = Helpers.Ending()
        let relay = try #require(
            ByteRelay.start(
                .inherited(reader: OwnedDescriptor(dup(guestInput.read.rawValue)), writer: nil),
                stream: guestStream, role: .guest(closeWaitLimit: .seconds(60)),
                finished: guest.report))
        // The reader is in its poll by now.
        usleep(10_000)
        let finished = ContinuousClock.now
        relay.finishSending()
        var received: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64)
        while received.count < FramedStream.endFrame.count {
            var request = pollfd(fd: peer.rawValue, events: Int16(POLLIN), revents: 0)
            try #require(poll(&request, 1, 5_000) > 0, "no end")
            let count = read(peer.rawValue, &buffer, buffer.count)
            try #require(count > 0)
            received += buffer[..<count]
        }
        let elapsed = ContinuousClock.now - finished
        #expect(received == FramedStream.endFrame)
        #expect(elapsed < .milliseconds(50), "the end came after \(elapsed)")
        relay.abort()
        _ = guest.wait()
        peer.close()
    }

    /// An inherited reader leaves its input alone while `readsWhen` is false, as a terminal
    /// client in a background job, and reads it once the condition holds again.
    @Test func readsInheritedInputOnlyWhileItsConditionHolds() throws {
        let guestInput = try Self.pipePair()
        let (guestStream, peer) = try Helpers.pair()
        let guest = Helpers.Ending()
        let foreground = ConditionLock()
        nonisolated(unsafe) var isForeground = false
        let relay = try #require(
            ByteRelay.start(
                .inherited(
                    reader: OwnedDescriptor(dup(guestInput.read.rawValue)), writer: nil,
                    readsWhen: { foreground.withLock { isForeground } }),
                stream: guestStream, role: .guest(closeWaitLimit: .seconds(60)),
                finished: guest.report))
        try writeAll([0x78], to: guestInput.write.rawValue)
        usleep(300_000)
        var request = pollfd(fd: guestInput.read.rawValue, events: Int16(POLLIN), revents: 0)
        #expect(poll(&request, 1, 0) == 1, "the reader took input in the background")
        foreground.withLock { isForeground = true }
        var buffer = [UInt8](repeating: 0, count: 64)
        request = pollfd(fd: peer.rawValue, events: Int16(POLLIN), revents: 0)
        #expect(poll(&request, 1, 5_000) > 0, "no input once in the foreground")
        #expect(read(peer.rawValue, &buffer, buffer.count) > 0)
        relay.abort()
        _ = guest.wait()
        peer.close()
    }

    @Test func stopsTakingInheritedInputOnceItAborts() throws {
        let guestInput = try Self.pipePair()
        let (guestStream, peer) = try Helpers.pair()
        let guest = Helpers.Ending()
        let relay = try #require(
            ByteRelay.start(
                .inherited(reader: OwnedDescriptor(dup(guestInput.read.rawValue)), writer: nil),
                stream: guestStream, role: .guest(closeWaitLimit: .seconds(60)),
                finished: guest.report))
        relay.abort()
        #expect(guest.wait() == .aborted)
        // Input that arrives afterwards stays for the shell.
        try writeAll([0x78], to: guestInput.write.rawValue)
        var byte: UInt8 = 0
        #expect(read(guestInput.read.rawValue, &byte, 1) == 1)
        #expect(byte == 0x78)
        peer.close()
    }
}
