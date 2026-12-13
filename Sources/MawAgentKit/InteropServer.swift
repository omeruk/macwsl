import CMawSystem
import Logging
import MawCore
import MawProtocol

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// The agent's side of Mac programs (docs/decisions/0025-mac-commands.md, docs/protocol.md,
/// "Interop"): it serves the guest's clients, `mac` and Mach-O files under `/mnt/mac`, on a
/// Unix socket, checks each caller before it reads a byte, passes each request on the interop
/// channel, dials one connection per stream to the host's `AgentProtocol.interopStreamPort`,
/// and hands those connections to the client. It copies no byte of a program's streams.
public final class InteropServer: @unchecked Sendable {
    public struct Environment: Sendable {
        public var callerCheck: InteropCallerCheck
        /// Dials the host's `AgentProtocol.interopStreamPort`.
        public var dialHost: @Sendable () throws(DialBackError) -> OwnedDescriptor
        public var maximumClients: Int
        public var requestTimeout: Duration
        public var channelWait: Duration
        /// `[interop] enabled = false` in `/etc/maw.conf`: every request is refused, with a
        /// message of its own, and the interop channel is not served.
        public var isOff: Bool

        public init(
            callerCheck: InteropCallerCheck,
            dialHost: @escaping @Sendable () throws(DialBackError) -> OwnedDescriptor = {
                () throws(DialBackError) -> OwnedDescriptor in
                try DialBackDialer(port: AgentProtocol.interopStreamPort).dial()
            },
            maximumClients: Int = AgentProtocol.maximumInteropClients,
            requestTimeout: Duration = AgentProtocol.interopRequestTimeout,
            channelWait: Duration = AgentProtocol.interopChannelWait, isOff: Bool = false
        ) {
            self.isOff = isOff
            self.callerCheck = callerCheck
            self.dialHost = dialHost
            self.maximumClients = maximumClients
            self.requestTimeout = requestTimeout
            self.channelWait = channelWait
        }
    }

    /// A client whose request has gone to the host. Its connection is written, shut down, and
    /// closed only under `writeLock`, so that no thread acts on its number after the close,
    /// when the number may already be another client's.
    private final class Client: @unchecked Sendable {
        let connection: OwnedDescriptor
        let writeLock = ConditionLock()
        var started = false
        var finished = false
        /// Under `writeLock`: whether `macStreams` has gone to the client. `macStarted` and
        /// `macExited` wait for it, so that a program that ends at once still has its output
        /// read: they come from the channel's thread and the streams from the dialing one.
        private var streamsSent = false
        private var held: [ControlMessage] = []

        init(connection: OwnedDescriptor) {
            self.connection = connection
        }

        /// Sends `message` to the client. Errors are the client's end, which its own thread
        /// sees.
        func send(_ message: ControlMessage) {
            writeLock.withLock { write(message, descriptors: []) }
        }

        /// Sends `macStarted` or `macExited`, after the streams.
        func sendAfterStreams(_ message: ControlMessage) {
            writeLock.withLock {
                if streamsSent {
                    write(message, descriptors: [])
                } else {
                    held.append(message)
                }
            }
        }

        /// Sends `macStreams` with the streams' descriptors, then what waited for them.
        func sendStreams(_ message: ControlMessage, descriptors: [Int32]) {
            writeLock.withLock {
                write(message, descriptors: descriptors)
                streamsSent = true
                for message in held { write(message, descriptors: []) }
                held = []
            }
        }

        func shutDown() {
            writeLock.withLock {
                let descriptor = connection.rawValue
                if descriptor >= 0 { _ = shutdown(descriptor, Int32(SHUT_RDWR)) }
            }
        }

        func close() {
            writeLock.withLock { connection.close() }
        }

        /// Under `writeLock`.
        private func write(_ message: ControlMessage, descriptors: [Int32]) {
            let descriptor = connection.rawValue
            guard descriptor >= 0 else { return }
            let bytes = Frame.control(message).encoded
            if descriptors.isEmpty {
                try? writeAll(bytes, to: descriptor)
                return
            }
            // The descriptors travel with the frame's first bytes; the rest follows.
            let sent = bytes.withUnsafeBytes { buffer in
                descriptors.withUnsafeBufferPointer { fds in
                    maw_send_with_descriptors(
                        descriptor, buffer.baseAddress, buffer.count, fds.baseAddress, fds.count)
                }
            }
            if sent > 0, sent < bytes.count {
                try? writeAll(bytes[sent...], to: descriptor)
            }
        }
    }

    public let environment: Environment
    private let logger: Logger
    private let lock = ConditionLock()
    private let channelWriteLock = ConditionLock()
    private var channel: Int32 = -1
    private var clients: [UInt32: Client] = [:]
    private var nextID: UInt32 = 1
    private var activeClients = 0

    public init(environment: Environment, logger: Logger = Logger(label: "dev.maw.agent.interop")) {
        self.environment = environment
        self.logger = logger
    }

    /// The clients served now; for tests.
    var clientCount: Int { lock.withLock { activeClients } }

    /// Listens on the Unix socket at `path`, mode 0666, so that every guest user's client gets
    /// a precise refusal.
    public static func listen(at path: String = AgentProtocol.interopSocketPath)
        throws(SystemError) -> OwnedDescriptor
    {
        var descriptor: Int32 = -1
        let code = maw_unix_listen(path, 0o666, 64, &descriptor)
        guard code == 0 else { throw SystemError("listen on \(path)", code: code) }
        return OwnedDescriptor(descriptor)
    }

    /// Accepts clients until accepting fails for a reason other than a transient one.
    public func acceptClients(on listener: OwnedDescriptor) {
        while true {
            let descriptor = accept(listener.rawValue, nil, nil)
            if descriptor < 0 {
                if errno == EINTR || errno == ECONNABORTED || errno == EMFILE || errno == ENFILE {
                    if errno != EINTR { usleep(100_000) }
                    continue
                }
                logger.warning("the interop socket failed: \(SystemError("accept"))")
                return
            }
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            let connection = OwnedDescriptor(descriptor)
            let admitted = lock.withLock {
                guard activeClients < environment.maximumClients else { return false }
                activeClients += 1
                return true
            }
            guard admitted else {
                Client(connection: connection).send(.macRefused(id: 0, refusal: .busy, reason: nil))
                connection.close()
                continue
            }
            let started = startDetachedThread { [self] in
                serve(connection)
                lock.withLock { activeClients -= 1 }
            }
            if !started {
                lock.withLock { activeClients -= 1 }
                connection.close()
            }
        }
    }

    // MARK: A client

    func serve(_ connection: OwnedDescriptor) {
        let client = Client(connection: connection)
        defer { client.close() }
        // Before a byte is read: who asks (decision record 0025, decision 7).
        let (user, checked) = environment.callerCheck.check(connection.rawValue)
        let caller: MacCaller
        switch checked {
        case .success(let value): caller = value
        case .failure(let refusal):
            client.send(.macRefused(id: 0, refusal: refusal, reason: nil))
            return
        }
        guard !environment.isOff else {
            client.send(.macRefused(id: 0, refusal: .switchedOffInGuest, reason: nil))
            return
        }
        guard case (let id, var decoder)? = request(for: client, caller: caller, user: user)
        else { return }
        defer { lock.withLock { clients[id] = nil } }
        relayClientMessages(from: client, id: id, decoder: &decoder)
        let finished = client.writeLock.withLock { client.finished }
        if !finished {
            _ = sendOnChannel(.macEnd(id: id))
        }
    }

    /// Reads the client's request, registers the client, and passes the request on: the
    /// client's number and the decoder with whatever arrived after the request, or `nil` once
    /// the client has been refused. The request, up to 1 MiB, ends with this function, so that
    /// it holds no memory while the program runs.
    private func request(for client: Client, caller: MacCaller, user: UInt32?)
        -> (UInt32, FrameDecoder)?
    {
        var refusal = MacRefusal.invalidRequest
        guard
            case (var start, let decoder)? = readRequest(
                from: client.connection, refusal: &refusal)
        else {
            client.send(.macRefused(id: 0, refusal: refusal, reason: nil))
            return nil
        }
        guard let id = register(client) else {
            client.send(.macRefused(id: 0, refusal: .unreachable, reason: nil))
            return nil
        }
        start.id = id
        start.caller = caller
        start.user = user
        guard sendOnChannel(.macStart(start)) else {
            lock.withLock { clients[id] = nil }
            client.send(.macRefused(id: 0, refusal: .unreachable, reason: nil))
            return nil
        }
        return (id, decoder)
    }

    /// The client's request, within `requestTimeout`, or `nil`, and the decoder with whatever
    /// arrived after it. A frame above the payload limit is `argumentsTooLarge`.
    private func readRequest(from connection: OwnedDescriptor, refusal: inout MacRefusal)
        -> (MacStart, FrameDecoder)?
    {
        let deadline = ContinuousClock.now + environment.requestTimeout
        var decoder = FrameDecoder()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while ContinuousClock.now < deadline {
            do {
                if let frame = try decoder.nextFrame() {
                    guard case .macStart(let start) = try frame.controlMessage() else { return nil }
                    return (start, decoder)
                }
            } catch {
                if case .oversized = error { refusal = .argumentsTooLarge }
                return nil
            }
            var request = pollfd(fd: connection.rawValue, events: Int16(POLLIN), revents: 0)
            guard poll(&request, 1, pollTimeout(until: deadline)) > 0 else { continue }
            let count = read(connection.rawValue, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            decoder.append(buffer[..<count])
        }
        return nil
    }

    /// Waits up to `channelWait` for the interop channel and gives the client its number.
    private func register(_ client: Client) -> UInt32? {
        let deadline = ContinuousClock.now + environment.channelWait
        while true {
            let id = lock.withLock { () -> UInt32? in
                guard channel >= 0 else { return nil }
                let id = nextID
                nextID = nextID == UInt32.max ? 1 : nextID + 1
                clients[id] = client
                return id
            }
            if let id { return id }
            guard ContinuousClock.now < deadline else { return nil }
            usleep(10_000)
        }
    }

    /// What a client may have buffered after its request. It sends only signals and window
    /// sizes then, each well under 1 KiB.
    static let maximumBufferedAfterRequest = 64 << 10

    /// Passes the client's signals and window sizes on until the client ends. A frame that
    /// cannot be decoded, or more than `maximumBufferedAfterRequest` bytes buffered, ends the
    /// client as its own end does. Before each read, the decoder keeps only its unread bytes,
    /// so that a request of up to 1 MiB, or bytes already passed on, hold no storage; the
    /// decoder is the caller's own, not a copy that would share the request's storage.
    private func relayClientMessages(
        from client: Client, id: UInt32, decoder: inout FrameDecoder
    ) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            do {
                while let frame = try decoder.nextFrame() {
                    guard forward(frame, id: id) else { return }
                }
            } catch {
                return
            }
            guard decoder.bufferedByteCount <= Self.maximumBufferedAfterRequest else { return }
            decoder.releaseConsumedStorage()
            let count = read(client.connection.rawValue, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            decoder.append(buffer[..<count])
        }
    }

    /// Passes a client's signal or window size on; false for anything else, which ends it.
    private func forward(_ frame: Frame, id: UInt32) -> Bool {
        switch try? frame.controlMessage() {
        case .macSignal(_, let signal):
            _ = sendOnChannel(.macSignal(id: id, signal: signal))
        case .macResize(_, let size):
            _ = sendOnChannel(.macResize(id: id, size: size))
        default:
            return false
        }
        return true
    }

    /// Writes on the channel. The number is read under `channelWriteLock`, which
    /// `channelEnded()` takes before the channel is closed, so that no write reaches a number
    /// that was closed and reused.
    private func sendOnChannel(_ message: ControlMessage) -> Bool {
        channelWriteLock.withLock {
            let descriptor = lock.withLock { channel }
            guard descriptor >= 0 else { return false }
            return (try? writeAll(Frame.control(message).encoded, to: descriptor)) != nil
        }
    }

    // MARK: The channel

    /// Serves the machine's interop channel until it ends. One channel at a time.
    public func attach(_ connection: FrameConnection) throws(ConnectionError) {
        let opened = lock.withLock {
            guard channel < 0 else { return false }
            channel = connection.rawDescriptor
            return true
        }
        guard opened else {
            connection.enqueue(
                .control(.error(AgentError(.busy, "an interop channel is already open"))))
            try connection.flush(until: .now + .seconds(2))
            return
        }
        _ = maw_set_blocking(connection.rawDescriptor)
        defer { channelEnded() }
        while true {
            var request = pollfd(fd: connection.rawDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&request, 1, -1) >= 0 || errno == EINTR else { return }
            try connection.receive()
            while let frame = try connection.nextFrame() {
                let message: ControlMessage
                do {
                    message = try frame.controlMessage()
                } catch {
                    throw .frame(error)
                }
                try handle(message)
            }
            if connection.isAtEndOfInput { return }
        }
    }

    private func handle(_ message: ControlMessage) throws(ConnectionError) {
        switch message {
        case .macAccepted(let id, let nonces):
            guard let client = lock.withLock({ clients[id] }) else { return }
            guard startDetachedThread({ [self] in dial(nonces, for: client, id: id) }) else {
                client.send(.macRefused(id: 0, refusal: .busy, reason: nil))
                _ = sendOnChannel(.macEnd(id: id))
                return
            }
        case .macRefused(let id, let refusal, let reason):
            guard let client = lock.withLock({ clients[id] }) else { return }
            client.writeLock.withLock { client.finished = true }
            client.send(.macRefused(id: 0, refusal: refusal, reason: reason))
            client.shutDown()
        case .macStarted(let id):
            guard let client = lock.withLock({ clients[id] }) else { return }
            client.writeLock.withLock { client.started = true }
            client.sendAfterStreams(.macStarted(id: 0))
        case .macStopped(let id):
            lock.withLock { clients[id] }?.sendAfterStreams(.macStopped(id: 0))
        case .macExited(let id, let exit):
            guard let client = lock.withLock({ clients[id] }) else { return }
            client.writeLock.withLock { client.finished = true }
            client.sendAfterStreams(.macExited(id: 0, exit: exit))
        default:
            throw .unexpectedMessage("unexpected \(message.name) on the interop channel")
        }
    }

    /// Dials one connection per nonce and hands them to the client.
    private func dial(_ nonces: [DialBackNonce], for client: Client, id: UInt32) {
        var connections: [OwnedDescriptor] = []
        for nonce in nonces {
            do {
                let host = try dialStream()
                _ = maw_set_blocking(host.rawValue)
                try writeAll(Frame.dialBackNonce(nonce).encoded, to: host.rawValue)
                connections.append(host)
            } catch {
                logger.warning("cannot dial the host for a Mac program's stream: \(error)")
                for connection in connections { connection.close() }
                client.send(.macRefused(id: 0, refusal: .unreachable, reason: nil))
                _ = sendOnChannel(.macEnd(id: id))
                return
            }
        }
        client.sendStreams(
            .macStreams(count: UInt8(connections.count)),
            descriptors: connections.map(\.rawValue))
        for connection in connections { connection.close() }
    }

    /// Virtualization.framework resets some of the connections that the guest opens at once,
    /// in `connect`, before the nonce is sent (decision record 0025), so such a dial is repeated
    /// up to four times, 10 to 80 ms apart.
    private func dialStream() throws(DialBackError) -> OwnedDescriptor {
        var delay: UInt32 = 10_000
        while true {
            do {
                return try environment.dialHost()
            } catch .connectFailed(let error) where error.code == ECONNRESET && delay <= 80_000 {
                logger.info("a Mac program's stream was reset before it connected; dialing again")
                usleep(delay)
                delay *= 2
            }
        }
    }

    /// The channel ended: clients whose program had not started are refused, and the others
    /// see their connection end, which they report as lost.
    private func channelEnded() {
        // A write that waits on the channel returns once it is shut down; the number is then
        // given up under the write lock, before `AgentServer` closes it.
        let descriptor = lock.withLock { channel }
        if descriptor >= 0 { _ = shutdown(descriptor, Int32(SHUT_RDWR)) }
        let ended = channelWriteLock.withLock {
            lock.withLock { () -> [Client] in
                channel = -1
                defer { clients = [:] }
                return Array(clients.values)
            }
        }
        for client in ended {
            let started = client.writeLock.withLock { client.started || client.finished }
            if !started {
                client.send(.macRefused(id: 0, refusal: .unreachable, reason: nil))
            }
            client.shutDown()
        }
    }
}
