import CMawSystem
import MawAgentKit
import MawCore
import Testing

@testable import MawProtocol

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The deadline of each step of a scripted side on a thread of its own, and the reply timeout
/// of a client that talks to one. It is only a bound, so that a side whose counterpart stops
/// leaves no thread behind; it is longer than any stall of the cooperative pool, during which
/// its clock runs on while the side under test, which needs the pool, cannot answer
/// (docs/known-limitations.md).
private let peerDeadline = Duration.seconds(60)

@Suite(.timeLimit(.minutes(2))) struct HandshakeTests {
    /// A connected socket pair: `host` for the side under test, `peer` for the scripted side.
    static func socketPair() throws -> (host: OwnedDescriptor, peer: OwnedDescriptor) {
        var fds: [Int32] = [-1, -1]
        try #require(maw_socketpair(&fds) == 0)
        return (OwnedDescriptor(fds[0]), OwnedDescriptor(fds[1]))
    }

    @Test func exchangesMatchingVersions() async throws {
        let (host, peer) = try Self.socketPair()
        let hostConnection = try FrameConnection(host)
        // Each side runs on a thread of its own, and both threads start here, before the test
        // waits for anything, so that both take their deadlines together. A side started from
        // a task would wait for a thread of the cooperative pool, which other tests can hold for
        // seconds, while the other side's deadline ran (docs/known-limitations.md).
        let (peerResult, peerFinished) = AsyncStream.makeStream(of: UInt32?.self)
        let (hostResult, hostFinished) = AsyncStream.makeStream(
            of: Result<UInt32, ConnectionError>.self)
        // Both sides send before they read, so neither waits for the other.
        try #require(
            startDetachedThread {
                let connection = try? FrameConnection(peer)
                peerFinished.yield(try? connection?.exchangeVersions(until: .now + peerDeadline))
                peerFinished.finish()
            })
        try #require(
            startDetachedThread {
                hostFinished.yield(
                    Result { () throws(ConnectionError) in
                        try hostConnection.exchangeVersions(until: .now + peerDeadline)
                    })
                hostFinished.finish()
            })
        // Both results are collected before either is checked, so that a failure reports what
        // each side saw. The peer's deadline bounds the wait for its result.
        let hostOutcome = try #require(await hostResult.first { _ in true })
        let peerVersion = await peerResult.first { _ in true }
        #expect(peerVersion == ProtocolVersion.current)
        #expect(try hostOutcome.get() == ProtocolVersion.current)
    }

    /// The client's request follows its version at once, without waiting for the agent's, which
    /// would cost a round trip. This peer answers nothing before it has both frames, and replies
    /// `dialedBack` only if they are the version and the request; a client that waited for the
    /// peer's version would time out.
    @Test func clientSendsItsRequestWithoutWaitingForTheAgentsVersion() async throws {
        let (host, peer) = try Self.socketPair()
        let client = GuestAgentClient(replyTimeout: peerDeadline) { () throws(MawError) in host }
        let nonce = DialBackNonce.random()
        // A thread of its own, running before the client starts, so that a busy cooperative
        // pool cannot delay the peer past the client's timeout.
        startDetachedThread {
            guard let connection = try? FrameConnection(peer) else { return }
            let deadline = ContinuousClock.now + peerDeadline
            let version = try? connection.receiveFrame(until: deadline).protocolVersion()
            let request = try? connection.receiveControl(until: deadline, expecting: "a request")
            connection.enqueue(.version())
            if version == ProtocolVersion.current && request == .dialBack(nonce) {
                connection.enqueue(.control(.dialedBack))
            } else {
                connection.enqueue(
                    .control(.error(AgentError(.protocolViolation, "not a version and dialBack"))))
            }
            try? connection.flush(until: deadline)
            peer.close()
        }
        try await client.dialBack(nonce)
    }

    @Test func clientReportsAGuestWithAnotherVersion() async throws {
        let (host, peer) = try Self.socketPair()
        let client = GuestAgentClient(replyTimeout: peerDeadline) { () throws(MawError) in host }
        // A guest from a future build: it sends the next version and closes after the mismatch.
        let future = ProtocolVersion.current + 1
        startDetachedThread {
            guard let connection = try? FrameConnection(peer) else { return }
            connection.enqueue(.version(future))
            try? connection.flush(until: .now + peerDeadline)
            _ = try? connection.receiveFrame(until: .now + peerDeadline)
            peer.close()
        }
        await #expect(
            throws: MawError.guestAgentVersionMismatch(host: ProtocolVersion.current, guest: future)
        ) {
            try await client.info()
        }
    }

    /// An agent of version 4, which has no `sample`, answers with its version and an error
    /// naming both versions, before it reads the request.
    @Test func sampleReportsAnAgentOfVersion4() async throws {
        let (host, peer) = try Self.socketPair()
        let client = GuestAgentClient(replyTimeout: peerDeadline) { () throws(MawError) in host }
        startDetachedThread {
            guard let connection = try? FrameConnection(peer) else { return }
            connection.enqueue(.version(4))
            connection.enqueue(
                .control(
                    .error(
                        AgentError(
                            .versionMismatch, "mismatch", hostVersion: ProtocolVersion.current,
                            guestVersion: 4))))
            try? connection.flush(until: .now + peerDeadline)
            _ = try? connection.receiveFrame(until: .now + peerDeadline)
            peer.close()
        }
        await #expect(
            throws: MawError.guestAgentVersionMismatch(host: ProtocolVersion.current, guest: 4)
        ) {
            _ = try await client.sample()
        }
    }

    /// An agent from a build before version 3, as it answers a newer host: its version, then
    /// an error naming both versions.
    @Test func clientReportsAnAgentFromAnEarlierBuild() async throws {
        let (host, peer) = try Self.socketPair()
        let client = GuestAgentClient(replyTimeout: peerDeadline) { () throws(MawError) in host }
        let earlier = ProtocolVersion.current - 1
        startDetachedThread {
            guard let connection = try? FrameConnection(peer) else { return }
            connection.enqueue(.version(earlier))
            connection.enqueue(
                .control(
                    .error(
                        AgentError(
                            .versionMismatch, "mismatch", hostVersion: ProtocolVersion.current,
                            guestVersion: earlier))))
            try? connection.flush(until: .now + peerDeadline)
            _ = try? connection.receiveFrame(until: .now + peerDeadline)
            peer.close()
        }
        await #expect(
            throws: MawError.guestAgentVersionMismatch(
                host: ProtocolVersion.current, guest: earlier)
        ) {
            _ = try await client.exec(ExecRequest(argv: ["true"])) { _, _ in }
        }
    }

    /// An agent of another version that has answered and closed the connection before the
    /// client writes: the client's write fails, and it still reports the mismatch from the
    /// frames that arrived.
    @Test(arguments: [false, true])
    func clientReportsAMismatchAfterItsWriteFails(largeRequest: Bool) async throws {
        let (host, peer) = try Self.socketPair()
        let earlier = ProtocolVersion.current - 1
        let agent = try FrameConnection(peer)
        agent.enqueue(.version(earlier))
        agent.enqueue(
            .control(
                .error(
                    AgentError(
                        .versionMismatch, "mismatch", hostVersion: ProtocolVersion.current,
                        guestVersion: earlier))))
        try agent.flush(until: .now + peerDeadline)
        peer.close()

        let client = GuestAgentClient(replyTimeout: peerDeadline) { () throws(MawError) in host }
        await #expect(
            throws: MawError.guestAgentVersionMismatch(
                host: ProtocolVersion.current, guest: earlier)
        ) {
            if largeRequest {
                // More than the socket holds, so that the request needs several writes.
                let argument = String(repeating: "a", count: 512 << 10)
                _ = try await client.exec(ExecRequest(argv: ["echo", argument])) { _, _ in }
            } else {
                _ = try await client.info()
            }
        }
    }

    /// An agent of another version that has answered and closed the connection before the
    /// client made its connection from the socket, when macOS no longer lets SIGPIPE be
    /// suppressed on it: the client writes nothing, and still reports the mismatch from the
    /// frames that arrived. In a process of its own that does not ignore SIGPIPE, as an app does
    /// not, so that a write ends that process instead of the test run.
    @Test func clientReportsAMismatchFromAnAgentThatClosedBeforeTheConnectionExisted() async {
        await #expect(processExitsWith: .success) {
            signal(SIGPIPE, SIG_DFL)
            // `socketpair`, not `maw_socketpair`, which suppresses SIGPIPE while both ends are
            // open.
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { exit(10) }
            let earlier = ProtocolVersion.current - 1
            let agent = try FrameConnection(OwnedDescriptor(fds[1]))
            agent.enqueue(.version(earlier))
            agent.enqueue(
                .control(
                    .error(
                        AgentError(
                            .versionMismatch, "mismatch", hostVersion: ProtocolVersion.current,
                            guestVersion: earlier))))
            try agent.flush(until: .now + peerDeadline)
            agent.descriptor.close()

            let host = OwnedDescriptor(fds[0])
            let client = GuestAgentClient(replyTimeout: peerDeadline) { () throws(MawError) in
                host
            }
            do throws(MawError) {
                _ = try await client.info()
                exit(11)
            } catch .guestAgentVersionMismatch(let hostVersion, let guestVersion) {
                guard hostVersion == ProtocolVersion.current, guestVersion == earlier else {
                    exit(12)
                }
            } catch {
                exit(13)
            }
        }
    }

    /// `dialBack` against the agent's server: the agent dials, sends the nonce first on the
    /// dialed connection, and replies `dialedBack`.
    @Test func asksTheAgentToDialBack() async throws {
        let (request, agentSide) = try Self.socketPair()
        let (dialedHost, dialedAgent) = try Self.socketPair()
        let server = AgentServer(
            configuration: AgentConfiguration(
                dialBack: { () throws(DialBackError) -> OwnedDescriptor in dialedAgent },
                powerOff: {}))
        server.serveOnNewThread(agentSide)
        let client = GuestAgentClient(replyTimeout: peerDeadline) { () throws(MawError) in request }
        let nonce = DialBackNonce.random()
        try await client.dialBack(nonce)

        let connection = try FrameConnection(dialedHost)
        let first = try await runOnDedicatedThread { () throws(ConnectionError) -> Frame in
            try connection.receiveFrame(until: .now + peerDeadline)
        }
        #expect(try first.dialBackNonce() == nonce)
    }

    @Test func reportsADialBackThatTheAgentCouldNotMake() async throws {
        let (request, agentSide) = try Self.socketPair()
        let server = AgentServer(
            configuration: AgentConfiguration(
                dialBack: { () throws(DialBackError) -> OwnedDescriptor in throw .noFreePort },
                powerOff: {}))
        server.serveOnNewThread(agentSide)
        let client = GuestAgentClient(replyTimeout: peerDeadline) { () throws(MawError) in request }
        await #expect(
            throws: MawError.sessionDialBackFailed(reason: "no source port below 1024 is free")
        ) {
            try await client.dialBack(.random())
        }
    }

    @Test func mapsAFailedDialBack() {
        #expect(
            GuestAgentClient.map(
                .remote(AgentError(.dialBackFailed, "no source port below 1024 is free")),
                during: "dialBack")
                == .sessionDialBackFailed(reason: "no source port below 1024 is free"))
    }

    @Test func agentRejectsAHostWithAnotherVersion() async throws {
        let (host, peer) = try Self.socketPair()
        let server = AgentServer(configuration: AgentConfiguration(powerOff: {}))
        server.serveOnNewThread(peer)

        let connection = try FrameConnection(host)
        let other = ProtocolVersion.current + 1
        connection.enqueue(.version(other))
        try connection.flush(until: .now + peerDeadline)
        let reply = try await runOnDedicatedThread { () throws(ConnectionError) -> [Frame] in
            [
                try connection.receiveFrame(until: .now + peerDeadline),
                try connection.receiveFrame(until: .now + peerDeadline),
            ]
        }
        #expect(try reply[0].protocolVersion() == ProtocolVersion.current)
        let current = ProtocolVersion.current
        let error = AgentError(
            .versionMismatch,
            "the host speaks protocol version \(other), the agent version \(current)",
            hostVersion: other, guestVersion: current)
        #expect(try reply[1].controlMessage() == .error(error))
        // Then the agent closes the connection.
        let end = await runOnDedicatedThread { () -> Bool in
            do {
                _ = try connection.receiveFrame(until: .now + peerDeadline)
                return false
            } catch {
                return error as? ConnectionError == .closed
            }
        }
        #expect(end)
        #expect(
            GuestAgentClient.map(.remote(error), during: "info")
                == .guestAgentVersionMismatch(host: other, guest: current))
    }

    @Test func clientTimesOutOnASilentPeer() async throws {
        let (host, peer) = try Self.socketPair()
        let client = GuestAgentClient(replyTimeout: .milliseconds(200)) {
            () throws(MawError) in host
        }
        await #expect {
            try await client.info()
        } throws: { error in
            guard case .guestAgentUnavailable = error as? MawError else { return false }
            return true
        }
        withExtendedLifetime(peer) {}
    }

    /// The daemon logs these errors, and a value that could not be decoded is the guest's.
    @Test func aMalformedReplysTextIsSafeToLog() throws {
        let reply = #"{"stopReady":{"obstacle":{"packageLock":{"path":"\u001b[2J\u0007"}}}}"#
        let error = try #require(
            #expect(throws: FrameError.self) { try ControlMessage(json: Array(reply.utf8)) })
        let mapped = GuestAgentClient.map(.frame(error), during: "stopReadiness").description
        #expect(mapped.unicodeScalars.allSatisfy { $0.value >= 0x20 }, "\(mapped)")
        #expect(mapped.contains("?[2J?"), "\(mapped)")
    }
}
