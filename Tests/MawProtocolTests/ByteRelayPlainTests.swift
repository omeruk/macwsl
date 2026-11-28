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
