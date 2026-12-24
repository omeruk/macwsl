import CMawSystem
import MawCore

/// Talks to the guest agent over connections that `connect` opens, one per request, as
/// docs/protocol.md describes.
///
/// The client does not care what transport the descriptors use. `VirtualMachine` connects over
/// vsock; the unit tests connect to the agent's session code through a `socketpair`.
public struct GuestAgentClient: Sendable {
    public typealias Connector = @Sendable () async throws(MawError) -> OwnedDescriptor

    /// Which stream a piece of output came from.
    public enum OutputStream: Sendable, Equatable {
        case stdout
        case stderr
    }

    /// Receives a process's output, in order, on a thread of the client's own. It may block;
    /// once `GuestProcess.outputLimit` bytes wait for it, the client stops reading the
    /// process's output from the guest, which applies back-pressure to the process. Signals and
    /// resizes still reach the guest while it blocks.
    public typealias OutputHandler = @Sendable (OutputStream, UnsafeRawBufferPointer) -> Void

    private let connect: Connector
    private let replyTimeout: Duration
    private let guestName: String

    /// - Parameters:
    ///   - replyTimeout: How long to wait for the handshake and for each reply to a request.
    ///   - guestName: What errors call the guest, such as the distribution's name.
    ///   - connect: Opens a new connection to the agent.
    public init(
        replyTimeout: Duration = .seconds(10), guestName: String = "the guest",
        connect: @escaping Connector
    ) {
        self.connect = connect
        self.replyTimeout = replyTimeout
        self.guestName = guestName
    }

    /// Asks the agent for its version, the kernel release, and the uptime.
    public func info() async throws(MawError) -> AgentInfo {
        let descriptor = try await connect()
        let timeout = replyTimeout
        return try await runOnDedicatedThread { () throws(MawError) -> AgentInfo in
            try Self.mapErrors(during: "info") { () throws(ConnectionError) -> AgentInfo in
                let connection = try Self.open(descriptor, sending: .info, timeout: timeout)
                switch try Self.reply(on: connection, timeout: timeout, to: "info") {
                case .agentInfo(let info):
                    return info
                case let other:
                    throw .unexpectedMessage("expected agentInfo, received \(other.name)")
                }
            }
        }
    }

    /// Asks the agent for the guest's memory figures and IPv4 address. The reply is one small
    /// message, read in full at once, as the host's own connections require
    /// (docs/protocol.md, "Flow control and ordering").
    public func sample() async throws(MawError) -> GuestSample {
        let descriptor = try await connect()
        let timeout = replyTimeout
        return try await runOnDedicatedThread { () throws(MawError) -> GuestSample in
            try Self.mapErrors(during: "sample") { () throws(ConnectionError) -> GuestSample in
                let connection = try Self.open(descriptor, sending: .sample, timeout: timeout)
                switch try Self.reply(on: connection, timeout: timeout, to: "sample") {
                case .sampled(let sample):
                    return sample
                case let other:
                    throw .unexpectedMessage("expected sampled, received \(other.name)")
                }
            }
        }
    }

    /// Tells the agent the Mac's time, read once the connection exists.
    public func setClock(
        now: @escaping @Sendable () -> Int64 = { maw_wall_clock() }
    ) async throws(MawError) -> ClockAdjustment {
        let descriptor = try await connect()
        let timeout = replyTimeout
        return try await runOnDedicatedThread { () throws(MawError) -> ClockAdjustment in
            try Self.mapErrors(during: "setClock") { () throws(ConnectionError) in
                let connection = try Self.open(
                    descriptor, sending: .setClock(nanoseconds: now()), timeout: timeout)
                switch try Self.reply(on: connection, timeout: timeout, to: "setClock") {
                case .clockSet(let adjustment):
                    return adjustment
                case let other:
                    throw .unexpectedMessage("expected clockSet, received \(other.name)")
                }
            }
        }
    }

    /// Asks whether a stop would interrupt work that the guest does by itself. The whole request,
    /// its connection included, takes at most `limit`.
    public func stopReadiness(within limit: Duration) async throws(MawError) -> StopObstacle? {
        let deadline = ContinuousClock.now + limit
        let descriptor = try await connect()
        return try await runOnDedicatedThread { () throws(MawError) -> StopObstacle? in
            try Self.mapErrors(during: "stopReadiness") { () throws(ConnectionError) in
                let connection = try Self.open(
                    descriptor, sending: .stopReadiness, timeout: deadline - .now)
                let reply = try Self.reply(
                    on: connection, timeout: deadline - .now, to: "stopReadiness")
                guard case .stopReady(let obstacle) = reply else {
                    throw .unexpectedMessage("expected stopReady, received \(reply.name)")
                }
                return obstacle
            }
        }
    }

    /// Asks which packages an interrupted package operation left unfinished; `nil` while a
    /// package operation runs.
    public func packageAudit() async throws(MawError) -> PackageAudit? {
        let descriptor = try await connect()
        let timeout = replyTimeout
        return try await runOnDedicatedThread { () throws(MawError) -> PackageAudit? in
            try Self.mapErrors(during: "packageAudit") { () throws(ConnectionError) in
                let connection = try Self.open(descriptor, sending: .packageAudit, timeout: timeout)
                let reply = try Self.reply(on: connection, timeout: timeout, to: "packageAudit")
                guard case .packagesAudited(let audit) = reply else {
                    throw .unexpectedMessage("expected packagesAudited, received \(reply.name)")
                }
                return audit
            }
        }
    }

    /// Asks the guest to power off. Returns once the agent has acknowledged; the virtual
    /// machine stops shortly after.
    public func shutdown() async throws(MawError) {
        let descriptor = try await connect()
        let timeout = replyTimeout
        try await runOnDedicatedThread { () throws(MawError) in
            try Self.mapErrors(during: "shutdown") { () throws(ConnectionError) in
                let connection = try Self.open(descriptor, sending: .shutdown, timeout: timeout)
                switch try Self.reply(on: connection, timeout: timeout, to: "shutdown") {
                case .shutdownAcknowledged:
                    return
                case let other:
                    throw .unexpectedMessage(
                        "expected shutdownAcknowledged, received \(other.name)")
                }
            }
        }
    }

    /// Asks the agent to open a connection to the host's dial-back port that starts with
    /// `nonce`. Returns once the agent reports that it connected; the host's listener receives
    /// the connection.
    public func dialBack(_ nonce: DialBackNonce) async throws(MawError) {
        try await dialBack(registering: { nonce })
    }

    /// Like `dialBack(_:)`, with the nonce that `register` returns. `register` runs once the
    /// connection to the agent exists, just before the request is sent, so that a nonce's
    /// lifetime does not include the time the connect takes. If it throws, nothing is sent.
    public func dialBack(
        registering register: () throws(MawError) -> DialBackNonce
    ) async throws(MawError) {
        let descriptor = try await connect()
        let nonce: DialBackNonce
        do {
            nonce = try register()
        } catch {
            descriptor.close()
            throw error
        }
        let timeout = replyTimeout
        try await runOnDedicatedThread { () throws(MawError) in
            try Self.mapErrors(during: "dialBack") { () throws(ConnectionError) in
                let connection = try Self.open(
                    descriptor, sending: .dialBack(nonce), timeout: timeout)
                switch try Self.reply(on: connection, timeout: timeout, to: "dialBack") {
                case .dialedBack:
                    return
                case let other:
                    throw .unexpectedMessage("expected dialedBack, received \(other.name)")
                }
            }
        }
    }

    /// Starts a command. Returns once the agent reports it started. `started` runs with the
    /// working directory's fallback, if any, once the process has started on this side and
    /// before the first output reaches `output`; it never runs for a process that fails.
    public func exec(
        _ request: ExecRequest, output: @escaping OutputHandler,
        started: @escaping @Sendable (WorkingDirectoryFallback?) -> Void = { _ in }
    ) async throws(MawError) -> GuestProcess {
        let descriptor = try await connect()
        let timeout = replyTimeout
        let command: String
        switch request.program {
        case .argv(let argv): command = argv.first ?? ""
        case .shellCommand, .loginShell: command = request.program.description
        }
        let guestName = self.guestName
        return try await runOnDedicatedThread { () throws(MawError) -> GuestProcess in
            let (connection, pid, fallback) = try Self.mapErrors(
                during: "exec", command: command, guestName: guestName
            ) {
                () throws(ConnectionError) -> (FrameConnection, Int32, WorkingDirectoryFallback?)
                in
                let connection = try Self.open(
                    descriptor, sending: .exec(request), timeout: timeout)
                switch try Self.reply(on: connection, timeout: timeout, to: "exec") {
                case .started(let pid, let fallback):
                    return (connection, pid, fallback)
                case let other:
                    throw .unexpectedMessage("expected started, received \(other.name)")
                }
            }
            return try GuestProcess(
                connection: connection, pid: pid, workingDirectoryFallback: fallback,
                output: output, started: started)
        }
    }

    // MARK: Conversation steps

    /// Wraps a descriptor, sends this side's version and `request` together, and checks the
    /// agent's version. The request does not wait for the agent's version, which would cost a
    /// round trip: the agent reads it only once the versions match, and a mismatch is reported
    /// before any reply is read.
    static func open(
        _ descriptor: OwnedDescriptor, sending request: ControlMessage, timeout: Duration
    ) throws(ConnectionError) -> FrameConnection {
        let connection = try FrameConnection(descriptor)
        let deadline = ContinuousClock.now + timeout
        let remote = try connection.exchangeVersions(
            until: deadline, thenSending: [.control(request)])
        guard remote == ProtocolVersion.current else {
            throw .versionMismatch(local: ProtocolVersion.current, remote: remote)
        }
        return connection
    }

    /// Sends what is queued and waits for one control message in reply. An `error` reply is
    /// thrown.
    static func reply(on connection: FrameConnection, timeout: Duration, to request: String)
        throws(ConnectionError) -> ControlMessage
    {
        let deadline = ContinuousClock.now + timeout
        try connection.flush(until: deadline)
        let message = try connection.receiveControl(
            until: deadline, expecting: "the reply to \(request)")
        if case .error(let error) = message {
            throw .remote(error)
        }
        return message
    }

    /// Runs one conversation and turns its errors into `MawError`s.
    static func mapErrors<Result>(
        during request: String, command: String = "", guestName: String = "the guest",
        _ body: () throws(ConnectionError) -> Result
    ) throws(MawError) -> Result {
        do {
            return try body()
        } catch {
            throw map(error, during: request, command: command, guestName: guestName)
        }
    }

    static func map(
        _ error: ConnectionError, during request: String, command: String = "",
        guestName: String = "the guest"
    ) -> MawError {
        switch error {
        case .versionMismatch(let local, let remote):
            return .guestAgentVersionMismatch(host: local, guest: remote)
        case .remote(let agentError):
            switch agentError.code {
            case .versionMismatch:
                return .guestAgentVersionMismatch(
                    host: agentError.hostVersion ?? ProtocolVersion.current,
                    guest: agentError.guestVersion ?? 0)
            case .commandNotFound:
                return .guestCommandNotFound(command: command, reason: shown(agentError.message))
            case .permissionDenied, .spawnFailed:
                return .guestCommandNotStarted(
                    command: command, reason: shown(agentError.message))
            case .userNotFound:
                return .userNotFound(shown(agentError.user ?? ""), distribution: guestName)
            case .dialBackFailed:
                return .sessionDialBackFailed(reason: shown(agentError.message))
            case .protocolViolation, .shutdownFailed, .busy, .sampleFailed, .clockFailed,
                .readinessFailed, .auditFailed:
                return .guestAgentFailed(reason: "\(request): \(shown(agentError.message))")
            }
        case .timedOut(let what):
            return .guestAgentUnavailable(reason: "\(request): timed out waiting for \(what)")
        case .frame, .closed, .system, .unexpectedMessage:
            return .guestAgentFailed(reason: "\(request): \(shown("\(error)"))")
        }
    }

    /// A text that can hold the guest's own, such as an error's message or a value that could not
    /// be decoded, made safe for the daemon's log and the terminal.
    private static func shown(_ text: String) -> String {
        DisplayableText.make(text, replacement: "?", byteLimit: 500)
    }
}
