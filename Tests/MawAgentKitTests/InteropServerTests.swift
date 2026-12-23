import CMawSystem
import Foundation
import MawCore
import MawProtocol
import Testing

@testable import MawAgentKit

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The agent's interop socket and channel, and the client against them; the test plays the
/// host on the channel and on each stream's connection.
/// In a suite named `Load` (decision record 0018): its tests wait in blocking reads on the
/// cooperative pool, so they run one at a time, never beside the general group.
enum InteropServerTests {
    @Suite(.serialized, .timeLimit(.minutes(2))) struct Load {
        static let patience = Duration.seconds(20)

        /// Ignores SIGPIPE in the test process, as the agent does (`Sources/maw-agent/main.swift`),
        /// before each test: the server's threads outlive a test, and a write to a connection
        /// that the test has closed, such as `macEnd` on the channel after a refusal, fails with
        /// `EPIPE` instead of ending the process.
        init() {
            signal(SIGPIPE, SIG_IGN)
        }

        final class Host: @unchecked Sendable {
            let lock = ConditionLock()
            var dialed: [OwnedDescriptor] = []
            /// While true, the agent's dials wait, as a dialing thread that is slow to run.
            var holdsDials = false
            /// Dials that fail with ECONNRESET before one connects, as Virtualization.framework
            /// resets some of many dials at once.
            var resets = 0
            /// Copies of the agent's ends, open until the client has received them. The agent
            /// closes its own at once: on macOS, the close of any Unix socket can then shut down
            /// one that still travels and that nothing else holds open. Linux does not do so.
            var copies: [OwnedDescriptor] = []

            /// For the moment at which the client has its streams.
            func closeCopies() {
                lock.withLock {
                    for copy in copies { copy.close() }
                    copies = []
                }
            }

            func releaseDials() {
                lock.withLock {
                    holdsDials = false
                    lock.broadcast()
                }
            }

            func takeDialed() -> OwnedDescriptor? {
                let deadline = ContinuousClock.now + InteropServerTests.Load.patience
                while ContinuousClock.now < deadline {
                    if let next = lock.withLock({ dialed.isEmpty ? nil : dialed.removeFirst() }) {
                        return next
                    }
                    usleep(2_000)
                }
                return nil
            }
        }

        struct Fixture {
            let server: InteropServer
            let path: String
            let host: Host
            let channel: FrameConnection?
        }

        /// A server on a socket of its own, a caller that `caller` decides, and, with `channel`, an
        /// open interop channel whose host side the fixture holds.
        static func fixture(
            caller: Result<MacCaller, MacRefusal> = .success(.defaultUser), channel: Bool = true,
            isOff: Bool = false
        ) throws -> Fixture {
            let host = Host()
            let check = InteropCallerCheck(
                system: .init(
                    peer: { _ in
                        switch caller {
                        case .success(.root): (pid: 1, uid: 0)
                        case .success(.defaultUser): (pid: 1, uid: 1000)
                        case .failure: (pid: 1, uid: 65534)
                        }
                    },
                    peerStillLives: { _ in
                        if case .failure(.otherNamespace) = caller { return false }
                        return true
                    },
                    namespace: { _, name in .identity(name) }, defaultUserID: { 1000 }))
            let server = InteropServer(
                environment: .init(
                    callerCheck: check,
                    dialHost: { () throws(DialBackError) -> OwnedDescriptor in
                        let reset = host.lock.withLock { () -> Bool in
                            while host.holdsDials { host.lock.wait() }
                            defer { host.resets -= 1 }
                            return host.resets > 0
                        }
                        if reset { throw .connectFailed(SystemError("connect", code: ECONNRESET)) }
                        var fds: [Int32] = [-1, -1]
                        guard maw_socketpair(&fds) == 0 else {
                            throw .connectFailed(SystemError("socketpair", code: EMFILE))
                        }
                        let copy = OwnedDescriptor(duplicateClosingOnExec(fds[0]))
                        host.lock.withLock {
                            host.dialed.append(OwnedDescriptor(fds[1]))
                            host.copies.append(copy)
                        }
                        return OwnedDescriptor(fds[0])
                    }, requestTimeout: .milliseconds(300), channelWait: .milliseconds(300),
                    isOff: isOff))
            let path = FileManager.default.temporaryDirectory.appending(
                path: "maw-\(UInt32.random(in: 0...UInt32.max)).sock"
            ).path(percentEncoded: false)
            let listener = try InteropServer.listen(at: path)
            #expect(startDetachedThread { server.acceptClients(on: listener) })
            var hostChannel: FrameConnection?
            if channel {
                var fds: [Int32] = [-1, -1]
                try #require(maw_socketpair(&fds) == 0)
                let agentSide = try FrameConnection(OwnedDescriptor(fds[1]))
                #expect(startDetachedThread { try? server.attach(agentSide) })
                hostChannel = try FrameConnection(OwnedDescriptor(fds[0]))
                usleep(50_000)
            }
            return Fixture(server: server, path: path, host: host, channel: hostChannel)
        }

        static func connect(_ path: String) throws -> OwnedDescriptor {
            var descriptor: Int32 = -1
            try #require(maw_unix_connect(path, &descriptor) == 0)
            return OwnedDescriptor(descriptor)
        }

        /// A client's connection to the agent: it keeps what one read brings beyond a frame, as the
        /// client does, and never waits beyond `patience`.
        final class Reader {
            let descriptor: OwnedDescriptor
            private var decoder = FrameDecoder()
            private var passed: [Int32] = []

            init(_ descriptor: OwnedDescriptor) {
                self.descriptor = descriptor
            }

            /// The next control message, with the descriptors that have come so far.
            func next() throws -> (ControlMessage, [Int32]) {
                var buffer = [UInt8](repeating: 0, count: 4096)
                var fds = [Int32](repeating: -1, count: Int(MAW_MAXIMUM_PASSED_DESCRIPTORS))
                let deadline = ContinuousClock.now + InteropServerTests.Load.patience
                while true {
                    if let frame = try decoder.nextFrame() {
                        defer { passed = [] }
                        return (try frame.controlMessage(), passed)
                    }
                    var request = pollfd(fd: descriptor.rawValue, events: Int16(POLLIN), revents: 0)
                    guard poll(&request, 1, 100) > 0 else {
                        try #require(ContinuousClock.now < deadline, "no message from the agent")
                        continue
                    }
                    var count = 0
                    let received = buffer.withUnsafeMutableBytes { bytes in
                        fds.withUnsafeMutableBufferPointer {
                            maw_receive_with_descriptors(
                                descriptor.rawValue, bytes.baseAddress, bytes.count, $0.baseAddress,
                                &count)
                        }
                    }
                    try #require(received > 0, "the agent closed the connection")
                    passed += fds.prefix(count)
                    decoder.append(buffer[..<received])
                }
            }
        }

        /// The next control message on `descriptor`, for a connection that receives one.
        static func receive(_ descriptor: OwnedDescriptor) throws -> (ControlMessage, [Int32]) {
            try Reader(descriptor).next()
        }

        static func send(_ message: ControlMessage, to descriptor: OwnedDescriptor) throws {
            try writeAll(Frame.control(message).encoded, to: descriptor.rawValue)
        }

        static let request = MacStart(
            program: .named("/usr/bin/true"), arguments: ["/usr/bin/true"],
            workingDirectory: "/mnt/mac")

        @Test func refusesACallerBeforeReadingAByte() throws {
            for refusal in [MacRefusal.otherNamespace, .userNotAllowed] {
                let fixture = try Self.fixture(caller: .failure(refusal))
                let client = try Self.connect(fixture.path)
                let (message, _) = try Self.receive(client)
                #expect(message == .macRefused(id: 0, refusal: refusal, reason: nil))
            }
        }

        /// `[interop] enabled = false` in /etc/maw.conf: refused at once, with its own message.
        @Test func refusesEveryRequestWhenTheDistributionTurnedItOff() throws {
            let fixture = try Self.fixture(channel: false, isOff: true)
            let client = try Self.connect(fixture.path)
            #expect(
                try Self.receive(client).0
                    == .macRefused(id: 0, refusal: .switchedOffInGuest, reason: nil))
            #expect(
                MacClient.message(for: .switchedOffInGuest, program: "ls")
                    == "mac: Mac programs are switched off in this distribution's /etc/maw.conf; "
                    + "remove \"enabled = false\" under [interop], then run maw --terminate "
                    + "<distro> on the Mac\n")
        }

        @Test func refusesWithoutAChannelAndWithoutARequest() throws {
            let fixture = try Self.fixture(channel: false)
            let waiting = try Self.connect(fixture.path)
            try Self.send(.macStart(Self.request), to: waiting)
            #expect(
                try Self.receive(waiting).0
                    == .macRefused(id: 0, refusal: .unreachable, reason: nil))
            // An admitted client that sends nothing is closed after the request's time limit.
            let silent = try Self.connect(fixture.path)
            #expect(
                try Self.receive(silent).0
                    == .macRefused(id: 0, refusal: .invalidRequest, reason: nil))
        }

        /// A request above the frame's payload limit, as from a very long argument vector, is
        /// refused as too large rather than as malformed.
        @Test func refusesARequestAboveThePayloadLimitAsTooLarge() throws {
            let fixture = try Self.fixture()
            let client = try Self.connect(fixture.path)
            let size = UInt32(AgentProtocol.maximumPayloadSize + 1)
            try writeAll(
                (0..<4).map { UInt8(truncatingIfNeeded: size >> (24 - 8 * $0)) } + [0x02],
                to: client.rawValue)
            #expect(
                try Self.receive(client).0
                    == .macRefused(id: 0, refusal: .argumentsTooLarge, reason: nil))
        }

        /// Four resets before a dial connects are dialed again; a fifth refuses the program.
        @Test(arguments: [0, 4, 5])
        func passesTheRequestOnAndHandsTheStreamsToTheClient(resets: Int) throws {
            let fixture = try Self.fixture()
            fixture.host.lock.withLock { fixture.host.resets = resets }
            let channel = try #require(fixture.channel)
            let client = try Self.connect(fixture.path)
            try Self.send(.macStart(Self.request), to: client)
            guard
                case .macStart(let start) = try channel.receiveControl(
                    until: .now + Self.patience, expecting: "macStart")
            else {
                Issue.record("expected macStart")
                return
            }
            #expect(start.id != 0 && start.caller == .defaultUser && start.user == 1000)
            let nonce = DialBackNonce.random()
            channel.enqueue(.control(.macAccepted(id: start.id, nonces: [nonce])))
            try channel.flush(until: .now + Self.patience)
            let reader = Reader(client)
            if resets > 4 {
                #expect(
                    try reader.next().0 == .macRefused(id: 0, refusal: .unreachable, reason: nil))
                return
            }
            let dialed = try FrameConnection(try #require(fixture.host.takeDialed()))
            #expect(try dialed.receiveFrame(until: .now + Self.patience).dialBackNonce() == nonce)
            let (streams, descriptors) = try reader.next()
            fixture.host.closeCopies()
            #expect(streams == .macStreams(count: 1))
            #expect(descriptors.count == 1)
            for descriptor in descriptors { close(descriptor) }
            channel.enqueue(.control(.macStarted(id: start.id)))
            channel.enqueue(.control(.macExited(id: start.id, exit: .code(3))))
            try channel.flush(until: .now + Self.patience)
            #expect(try reader.next().0 == .macStarted(id: 0))
            #expect(try reader.next().0 == .macExited(id: 0, exit: .code(3)))
        }

        /// A program that ends before the agent's dialing thread has sent the streams: the
        /// client still receives the streams first, so that it reads the program's output.
        @Test func sendsTheStreamsBeforeTheProgramsStartAndExit() throws {
            let fixture = try Self.fixture()
            let channel = try #require(fixture.channel)
            fixture.host.lock.withLock { fixture.host.holdsDials = true }
            let client = try Self.connect(fixture.path)
            try Self.send(.macStart(Self.request), to: client)
            guard
                case .macStart(let start) = try channel.receiveControl(
                    until: .now + Self.patience, expecting: "macStart")
            else {
                Issue.record("expected macStart")
                return
            }
            channel.enqueue(.control(.macAccepted(id: start.id, nonces: [DialBackNonce.random()])))
            channel.enqueue(.control(.macStarted(id: start.id)))
            channel.enqueue(.control(.macStopped(id: start.id)))
            channel.enqueue(.control(.macExited(id: start.id, exit: .code(0))))
            try channel.flush(until: .now + Self.patience)
            usleep(200_000)
            fixture.host.releaseDials()
            let reader = Reader(client)
            let (first, descriptors) = try reader.next()
            fixture.host.closeCopies()
            #expect(first == .macStreams(count: 1))
            for descriptor in descriptors { close(descriptor) }
            #expect(try reader.next().0 == .macStarted(id: 0))
            #expect(try reader.next().0 == .macStopped(id: 0))
            #expect(try reader.next().0 == .macExited(id: 0, exit: .code(0)))
            _ = fixture.host.takeDialed()
        }

        @Test func endsTheProgramWhenTheClientEndsFirst() throws {
            let fixture = try Self.fixture()
            let channel = try #require(fixture.channel)
            let client = try Self.connect(fixture.path)
            try Self.send(.macStart(Self.request), to: client)
            guard
                case .macStart(let start) = try channel.receiveControl(
                    until: .now + Self.patience, expecting: "macStart")
            else {
                Issue.record("expected macStart")
                return
            }
            try Self.send(.macSignal(id: 0, signal: .int), to: client)
            #expect(
                try channel.receiveControl(until: .now + Self.patience, expecting: "macSignal")
                    == .macSignal(id: start.id, signal: .int))
            client.close()
            #expect(
                try channel.receiveControl(until: .now + Self.patience, expecting: "macEnd")
                    == .macEnd(id: start.id))
        }

        /// How long the agent may take to end a client that broke the protocol.
        static let endWait = Duration.seconds(5)

        /// After its request, a client sends a frame header that cannot be decoded, then a valid
        /// signal and 1,000 bytes, well within what a client may have buffered: the agent ends it
        /// as a client that closes, and passes nothing after the header on.
        @Test(
            arguments: [
                [0xFF, 0xFF, 0xFF, 0xFF, 0x02],  // above the payload limit
                [0x00, 0x00, 0x00, 0x00, 0xEE],  // a type that does not exist
                [0x00, 0x00, 0x00, 0x01, 0x08],  // a stream's end with a payload
            ] as [[UInt8]])
        func endsAClientWhoseFrameCannotBeDecoded(header: [UInt8]) throws {
            try Self.expectTheAgentEndsTheClient(
                after: header + Frame.control(.macSignal(id: 0, signal: .int)).encoded
                    + [UInt8](repeating: 0x41, count: 1000))
        }

        /// After its request, a client sends the header of a valid control frame of 512 KiB and
        /// 68 KiB of its payload: more than a client may have buffered, since it sends only
        /// signals and window sizes, so the agent ends it before the frame is complete.
        @Test func endsAClientThatBuffersMoreThanItsLimit() throws {
            try Self.expectTheAgentEndsTheClient(
                after: [0x00, 0x08, 0x00, 0x00, 0x02] + [UInt8](repeating: 0x20, count: 68 << 10))
        }

        #if canImport(Darwin)
            /// A request of nearly 1 MiB holds none of the agent's memory once it has gone to
            /// the host: 16 clients that each sent one and stay connected grow the memory that
            /// the process has allocated and not freed by less than 8 MiB, where their requests
            /// alone are 14 MiB.
            @Test func holdsNoStorageOfARequestOnceItHasGone() throws {
                let fixture = try Self.fixture()
                let channel = try #require(fixture.channel)
                var request = Self.request
                request.arguments.append(String(repeating: "a", count: 900_000))
                let bytes = Frame.control(.macStart(request)).encoded
                func ask() throws -> OwnedDescriptor {
                    let client = try Self.connect(fixture.path)
                    try writeAll(bytes, to: client.rawValue)
                    guard
                        case .macStart = try channel.receiveControl(
                            until: .now + Self.patience, expecting: "macStart")
                    else {
                        throw ConnectionError.unexpectedMessage("expected macStart")
                    }
                    return client
                }
                // A first client, so that the storage that the test's own side of the channel
                // needs for such a request is allocated before the measurement.
                var clients = [try ask()]
                usleep(100_000)
                let before = Self.allocatedBytes()
                for _ in 0..<16 { clients.append(try ask()) }
                usleep(100_000)
                let grown = Self.allocatedBytes() - before
                #expect(grown < 8 << 20, "the allocated memory grew by \(grown >> 10) KiB")
                for client in clients { client.close() }
            }

            /// The bytes that the process's allocator has handed out and not taken back, in
            /// every zone. Unlike the physical footprint, it leaves out freed memory that the
            /// allocator keeps for later, which depends on the tests that ran before.
            static func allocatedBytes() -> Int {
                var statistics = malloc_statistics_t()
                malloc_zone_statistics(nil, &statistics)
                return Int(statistics.size_in_use)
            }
        #endif

        /// Sends `bytes` after a request that has reached the host, and expects the program's
        /// end on the channel, the end of the client's connection, and no client left.
        static func expectTheAgentEndsTheClient(after bytes: [UInt8]) throws {
            let fixture = try Self.fixture()
            let channel = try #require(fixture.channel)
            let client = try Self.connect(fixture.path)
            try Self.send(.macStart(Self.request), to: client)
            guard
                case .macStart(let start) = try channel.receiveControl(
                    until: .now + Self.patience, expecting: "macStart")
            else {
                Issue.record("expected macStart")
                return
            }
            // The agent may close the connection before it has read every byte.
            try? writeAll(bytes, to: client.rawValue)
            #expect(
                try channel.receiveControl(until: .now + Self.endWait, expecting: "macEnd")
                    == .macEnd(id: start.id))
            var request = pollfd(fd: client.rawValue, events: Int16(POLLIN), revents: 0)
            try #require(
                poll(&request, 1, Int32(Self.endWait.components.seconds * 1000)) > 0,
                "the agent kept the client's connection open")
            var byte: UInt8 = 0
            let count = read(client.rawValue, &byte, 1)
            // A Unix socket closed with bytes unread may reset its peer instead.
            #expect(count == 0 || (count < 0 && errno == ECONNRESET))
            let deadline = ContinuousClock.now + Self.endWait
            while fixture.server.clientCount > 0, ContinuousClock.now < deadline {
                usleep(10_000)
            }
            #expect(fixture.server.clientCount == 0)
        }

        /// `MacClient.run` against an agent that sends a frame that cannot be decoded, before
        /// and after the program's start, and keeps the connection open: the client reports that
        /// the agent broke the protocol and ends with 255.
        @Test(arguments: [false, true])
        func endsTheClientOnAnAgentsFrameThatCannotBeDecoded(afterStart: Bool) throws {
            let (ending, error) = try Self.runAgainstAFakeAgent { agent in
                var bytes: [UInt8] = []
                if afterStart { bytes += Frame.control(.macStarted(id: 0)).encoded }
                try writeAll(bytes + [0x00, 0x00, 0x00, 0x00, 0xEE], to: agent.rawValue)
            }
            #expect(ending == .status(255), "the client went on reading after the frame")
            #expect(error == "mac: the agent broke the protocol\n")
        }

        /// Descriptors that the agent passes with a refusal, with a count of streams that does
        /// not match the request, or beyond the count of streams, are closed when the client
        /// ends, and the client starts no relay.
        @Test(arguments: ["refused", "count", "extra"])
        func closesThePassedDescriptorsThatItDoesNotUse(_ case: String) throws {
            let (message, passed): (ControlMessage, Int) =
                switch `case` {
                case "refused": (.macRefused(id: 0, refusal: .notFound, reason: nil), 1)
                case "count": (.macStreams(count: 1), 1)
                default: (.macStreams(count: 3), 4)
                }
            var kept: [OwnedDescriptor] = []
            var sentEnds: [Int32] = []
            for _ in 0..<passed {
                var pair: [Int32] = [-1, -1]
                try #require(maw_socketpair(&pair) == 0)
                kept.append(OwnedDescriptor(pair[1]))
                sentEnds.append(pair[0])
            }
            let (ending, _) = try Self.runAgainstAFakeAgent { agent in
                let bytes = Frame.control(message).encoded
                let sent = bytes.withUnsafeBytes { buffer in
                    sentEnds.withUnsafeBufferPointer { fds in
                        maw_send_with_descriptors(
                            agent.rawValue, buffer.baseAddress, buffer.count, fds.baseAddress,
                            fds.count)
                    }
                }
                for descriptor in sentEnds { close(descriptor) }
                try #require(sent == bytes.count)
            }
            #expect(ending == .status(`case` == "refused" ? MacRefusal.notFound.status : 126))
            // The client's copy was the last one open: its close ends the other side.
            for descriptor in kept {
                var request = pollfd(fd: descriptor.rawValue, events: Int16(POLLIN), revents: 0)
                try #require(
                    poll(&request, 1, 1_000) > 0, "the client kept a passed descriptor")
                var byte: UInt8 = 0
                #expect(read(descriptor.rawValue, &byte, 1) == 0)
            }
        }

        /// Runs `MacClient.run` for `cat` in pipe mode against a fake agent that the test plays:
        /// once the request has arrived, `send` writes what the agent sends, and the connection
        /// stays open until the client has ended or `endWait` has passed. Returns the client's
        /// ending, `nil` if it has not ended, and what it wrote to its standard error.
        static func runAgainstAFakeAgent(_ send: (OwnedDescriptor) throws -> Void) throws -> (
            MacClient.Ending?, String
        ) {
            let path = FileManager.default.temporaryDirectory.appending(
                path: "maw-\(UInt32.random(in: 0...UInt32.max)).sock"
            ).path(percentEncoded: false)
            let listener = try InteropServer.listen(at: path)
            defer {
                listener.close()
                unlink(path)
            }
            var errorPipe: [Int32] = [-1, -1]
            try #require(maw_pipe(&errorPipe) == 0)
            final class Outcome: @unchecked Sendable {
                let lock = ConditionLock()
                var status: MacClient.Ending?
            }
            let outcome = Outcome()
            // No input or output: the tests start no relay.
            let streams = MacClient.Streams(input: -1, output: -1, error: errorPipe[1])
            let start = MacStart(
                program: .named("cat"), arguments: ["cat"], workingDirectory: "/mnt/mac")
            #expect(
                startDetachedThread {
                    let code = MacClient.run(
                        start, notices: [], socketPath: path, streams: streams,
                        handlesSignals: false)
                    outcome.lock.withLock { outcome.status = code }
                })
            func waitForTheClient() -> MacClient.Ending? {
                let deadline = ContinuousClock.now + Self.endWait
                while outcome.lock.withLock({ outcome.status }) == nil,
                    ContinuousClock.now < deadline
                {
                    usleep(10_000)
                }
                return outcome.lock.withLock { outcome.status }
            }
            var ready = pollfd(fd: listener.rawValue, events: Int16(POLLIN), revents: 0)
            try #require(poll(&ready, 1, 5_000) > 0, "the client did not connect")
            let agent = OwnedDescriptor(accept(listener.rawValue, nil, nil))
            try #require(agent.rawValue >= 0)
            var ending: MacClient.Ending?
            var message = [UInt8](repeating: 0, count: 256)
            var count = 0
            do {
                guard case .macStart = try Reader(agent).next().0 else {
                    throw ConnectionError.unexpectedMessage("expected macStart")
                }
                try send(agent)
                ending = waitForTheClient()
                var readable = pollfd(fd: errorPipe[0], events: Int16(POLLIN), revents: 0)
                if ending != nil, poll(&readable, 1, 1_000) > 0 {
                    count = max(read(errorPipe[0], &message, message.count), 0)
                }
            } catch {
                Issue.record(error)
            }
            // A client still running ends at the connection's end; until it has, its descriptors
            // stay open, so that it never writes to a number that another test has reused.
            agent.close()
            if ending != nil || waitForTheClient() != nil {
                close(errorPipe[0])
                close(errorPipe[1])
            }
            return (ending, String(decoding: message.prefix(count), as: UTF8.self))
        }

        /// `MacClient.run` against the agent: its standard input reaches the Mac side, the Mac
        /// side's output reaches its standard output, and it returns the program's status, or
        /// the signal that ended it, by which the binary then ends itself.
        @Test(arguments: [
            (MacExit.code(3), MacClient.Ending.status(3)),
            (MacExit.signal(.int), MacClient.Ending.signal(.int)),
        ])
        func runsAClientThroughTheAgent(exit: MacExit, ending: MacClient.Ending) throws {
            let fixture = try Self.fixture()
            let channel = try #require(fixture.channel)
            func pipePair() -> (Int32, Int32) {
                var fds: [Int32] = [-1, -1]
                #expect(maw_pipe(&fds) == 0)
                return (fds[0], fds[1])
            }
            let input = pipePair()
            let output = pipePair()
            let error = pipePair()
            try writeAll(Array("to the Mac".utf8), to: input.1)
            close(input.1)
            final class Outcome: @unchecked Sendable {
                let lock = ConditionLock()
                var status: MacClient.Ending?
            }
            let outcome = Outcome()
            let streams = MacClient.Streams(input: input.0, output: output.1, error: error.1)
            let start = MacStart(
                program: .named("cat"), arguments: ["cat"], workingDirectory: "/mnt/mac")
            let host = fixture.host
            let startRelay: MacClient.StartRelay = { plain, stream, finished in
                host.closeCopies()
                return MacClient.startRelay(plain, stream, finished)
            }
            #expect(
                startDetachedThread {
                    let code = MacClient.run(
                        start, notices: [], socketPath: fixture.path, streams: streams,
                        handlesSignals: false, startRelay: startRelay)
                    outcome.lock.withLock { outcome.status = code }
                })
            guard
                case .macStart(let request) = try channel.receiveControl(
                    until: .now + Self.patience, expecting: "macStart")
            else {
                Issue.record("expected macStart")
                return
            }
            let nonces = (0..<3).map { _ in DialBackNonce.random() }
            channel.enqueue(.control(.macAccepted(id: request.id, nonces: nonces)))
            try channel.flush(until: .now + Self.patience)
            var connections: [OwnedDescriptor] = []
            for nonce in nonces {
                let dialed = try #require(fixture.host.takeDialed())
                // Exactly the nonce frame, so that nothing after it is taken from the stream.
                var frame = [UInt8](repeating: 0, count: Frame.headerSize + 32)
                var offset = 0
                while offset < frame.count {
                    var request = pollfd(fd: dialed.rawValue, events: Int16(POLLIN), revents: 0)
                    try #require(poll(&request, 1, 5_000) > 0, "no nonce frame")
                    let count = frame.withUnsafeMutableBytes {
                        read(dialed.rawValue, $0.baseAddress! + offset, $0.count - offset)
                    }
                    try #require(count > 0)
                    offset += count
                }
                #expect(Array(frame.suffix(32)) == Frame.dialBackNonce(nonce).payload)
                connections.append(dialed)
            }
            channel.enqueue(.control(.macStarted(id: request.id)))
            try channel.flush(until: .now + Self.patience)
            // Input: the host reads the client's bytes and end, and ends its own direction.
            try writeAll(FramedStream.endFrame, to: connections[0].rawValue)
            var decoder = FrameDecoder()
            var received: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 4096)
            let inputDeadline = ContinuousClock.now + .seconds(10)
            reading: while true {
                while let frame = try decoder.nextFrame() {
                    if frame.type == .streamEnd { break reading }
                    received += frame.payload
                }
                // FrameConnection made the descriptor nonblocking.
                var request = pollfd(fd: connections[0].rawValue, events: Int16(POLLIN), revents: 0)
                guard poll(&request, 1, 100) > 0 else {
                    try #require(ContinuousClock.now < inputDeadline, "no end of the input")
                    continue
                }
                let count = read(connections[0].rawValue, &buffer, buffer.count)
                if count < 0, errno == EAGAIN { continue }
                try #require(count > 0)
                decoder.append(buffer[..<count])
            }
            #expect(String(decoding: received, as: UTF8.self) == "to the Mac")
            // Output and error: the host's bytes and end.
            try writeAll(
                Frame(type: .streamData, payload: Array("from the Mac".utf8)).encoded
                    + FramedStream.endFrame, to: connections[1].rawValue)
            try writeAll(FramedStream.endFrame, to: connections[2].rawValue)
            channel.enqueue(.control(.macExited(id: request.id, exit: exit)))
            try channel.flush(until: .now + Self.patience)
            // The host closes each stream once both ends have passed.
            usleep(200_000)
            for connection in connections { connection.close() }
            let deadline = ContinuousClock.now + Self.patience
            while outcome.lock.withLock({ outcome.status }) == nil, ContinuousClock.now < deadline {
                usleep(10_000)
            }
            #expect(outcome.lock.withLock { outcome.status } == ending)
            close(output.1)
            var bytes = [UInt8](repeating: 0, count: 256)
            var ready = pollfd(fd: output.0, events: Int16(POLLIN), revents: 0)
            try #require(poll(&ready, 1, 5_000) > 0, "no output")
            let count = read(output.0, &bytes, bytes.count)
            #expect(String(decoding: bytes.prefix(max(count, 0)), as: UTF8.self) == "from the Mac")
            for descriptor in [input.0, output.0, error.0, error.1] { close(descriptor) }
        }
    }
}

@Suite struct MacClientPlanTests {
    /// A descriptor that the client does not have open, as in `mac cat <&-`, becomes
    /// /dev/null: an input that ends at once, and an output that discards.
    @Test func relaysAClosedDescriptorAsDevNull() throws {
        // Far above the numbers that tests beside this one open, so that it stays closed: a pipe
        // closed here was reopened by another test before `copy` ran.
        let closed = try #require((900...1000).first { fcntl($0, F_GETFD) < 0 })
        let input = MacClient.copy(of: closed, writing: false)
        var byte: UInt8 = 0
        #expect(input.rawValue >= 0)
        #expect(read(input.rawValue, &byte, 1) == 0)
        let output = MacClient.copy(of: closed, writing: true)
        #expect(write(output.rawValue, &byte, 1) == 1)
    }

    static func context(
        _ arguments: [String]?, environment: [String: String] = [:],
        directory: String = "/mnt/mac/Projects", shareMounted: Bool = true,
        terminals: (Bool, Bool, Bool) = (false, false, false), outputIsError: Bool = false,
        real: String? = nil
    ) -> MacClient.Context {
        MacClient.Context(
            arguments: arguments, environment: environment, workingDirectory: directory,
            shareMounted: shareMounted, realPath: { real ?? $0 },
            terminals: (terminals.0, terminals.1, terminals.2), outputIsError: outputIsError,
            windowSize: (30, 100))
    }

    @Test func runsANamedProgramWithItsArgumentsUnchanged() {
        let plan = MacClient.plan(
            mode: .launcher, context: Self.context(["mac", "sw_vers", "a b", "$X"]))
        guard case .request(let start, let notices) = plan else {
            Issue.record("expected a request")
            return
        }
        #expect(start.program == .named("sw_vers"))
        #expect(start.arguments == ["sw_vers", "a b", "$X"])
        #expect(start.workingDirectory == "/mnt/mac/Projects")
        #expect(start.terminal == nil && notices.isEmpty)
    }

    @Test func printsItsUsageWithoutACommand() {
        #expect(
            MacClient.plan(mode: .launcher, context: Self.context(["mac"]))
                == .fail(status: 2, message: MacClient.usage))
    }

    @Test func runsAMachOFileUnderTheShareByItsRealPath() {
        let plan = MacClient.plan(
            mode: .binfmt,
            context: Self.context(
                ["/run/maw/mac-exec", "./tool", "tool", "x"], real: "/mnt/mac/bin/tool"))
        guard case .request(let start, _) = plan else {
            Issue.record("expected a request")
            return
        }
        #expect(start.program == .shared("/mnt/mac/bin/tool"))
        #expect(start.arguments == ["tool", "x"])
    }

    @Test func refusesAMachOFileOutsideTheShare() {
        for context in [
            Self.context(["/run/maw/mac-exec", "/tmp/tool", "tool"]),
            Self.context(
                ["/run/maw/mac-exec", "/mnt/mac/tool", "tool"], shareMounted: false),
        ] {
            guard case .fail(126, let message) = MacClient.plan(mode: .binfmt, context: context)
            else {
                Issue.record("expected a refusal")
                continue
            }
            #expect(message.contains("only Mac programs under /mnt/mac run on the Mac"))
        }
    }

    @Test func refusesArgumentsThatAreNotUTF8() {
        guard
            case .fail(126, let message) = MacClient.plan(
                mode: .launcher, context: Self.context(nil))
        else {
            Issue.record("expected a refusal")
            return
        }
        #expect(message.contains("not valid UTF-8"))
    }

    @Test func passesWhatMawenvNamesAndSaysWhatItIgnores() {
        let plan = MacClient.plan(
            mode: .launcher,
            context: Self.context(
                ["mac", "env"], environment: ["MAWENV": "FOO:PATH", "FOO": "bar", "PATH": "/x"]))
        guard case .request(let start, let notices) = plan else {
            Issue.record("expected a request")
            return
        }
        #expect(start.environment == ["FOO": "bar"])
        #expect(notices == ["mac: MAWENV's PATH is set by the Mac and is not passed on\n"])
    }

    @Test func noticesADirectoryOutsideTheShare() {
        guard
            case .request(_, let notices) = MacClient.plan(
                mode: .launcher, context: Self.context(["mac", "pwd"], directory: "/tmp"))
        else {
            Issue.record("expected a request")
            return
        }
        #expect(
            notices == [
                "mac: /tmp is not shared with the Mac; starting in the Mac's home directory.\n"
            ])
    }

    @Test func usesATerminalOnlyWhenInputAndOutputAreTerminals() {
        func start(_ terminals: (Bool, Bool, Bool), outputIsError: Bool = false) -> MacStart? {
            guard
                case .request(let start, _) = MacClient.plan(
                    mode: .launcher,
                    context: Self.context(
                        ["mac", "top"], environment: ["TERM": "xterm-256color"],
                        terminals: terminals, outputIsError: outputIsError))
            else { return nil }
            return start
        }
        #expect(
            start((true, true, true))?.terminal
                == MacTerminal(rows: 30, columns: 100, type: "xterm-256color", standardError: true))
        #expect(start((true, true, false))?.streams == [.terminal, .error])
        #expect(start((false, true, true))?.terminal == nil)
        #expect(start((true, false, false))?.streams == [.input, .output, .error])
        #expect(start((false, false, false), outputIsError: true)?.streams == [.input, .output])
    }

    /// A background job, such as `mac /bin/echo 1 &` in an interactive shell, may not change
    /// the terminal's settings: its client runs in pipe mode, even with terminals for its
    /// standard streams. In terminal mode, the kernel stopped it with SIGTTOU.
    @Test func usesNoTerminalInTheBackground() {
        var context = Self.context(["mac", "/bin/echo", "1"], terminals: (true, true, true))
        context.isForeground = false
        guard case .request(let start, _) = MacClient.plan(mode: .launcher, context: context)
        else {
            Issue.record("no request")
            return
        }
        #expect(start.terminal == nil)
        #expect(start.streams == [.input, .output, .error])
    }

    @Test func wordsEveryRefusalOnOneLine() {
        for refusal in MacRefusal.allCases {
            let message = MacClient.message(for: refusal, program: "tool")
            #expect(message.hasPrefix("mac: ") && message.hasSuffix("\n"))
            #expect(message.dropLast().contains("\n") == false)
        }
        #expect(MacRefusal.notFound.status == 127)
        #expect(MacRefusal.switchedOff.status == 126)
    }
}
