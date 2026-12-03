/// The kind of a frame, carried in the byte after the length.
public enum FrameType: UInt8, Sendable, CaseIterable {
    /// The sender's protocol version: 4 bytes, big-endian. Each side sends it first. Its layout
    /// never changes, so that any two versions can detect a mismatch.
    case version = 0x01
    /// A `ControlMessage`, JSON-encoded.
    case control = 0x02
    /// Standard input that the agent has written to the process, or discarded, since its last
    /// such frame: a byte count, 4 bytes, big-endian (guest to host). It returns that much room
    /// to the host's input window. A frame type of its own rather than a control message: it
    /// arrives for every 256 KiB of input, and decoding JSON that often costs throughput.
    case stdinConsumed = 0x03
    /// The nonce of a `dialBack` request, the first frame on the connection that the agent
    /// dials in reply (guest to host): exactly `AgentProtocol.dialBackNonceSize` bytes. A frame
    /// type of its own, with a fixed size that the decoder checks from the header, so that the
    /// host can read it before anything else and leave the rest of the connection unread.
    case dialBackNonce = 0x04
    /// On the DNS channel, guest to host: a DNS query from the guest's resolver
    /// (docs/protocol.md, "DNS"). The payload is a 4-byte big-endian tag that the agent
    /// chose, then the query: at most `AgentProtocol.maximumDNSFramePayload` bytes in all.
    case dnsQuery = 0x05
    /// On the DNS channel, host to guest: the response to the `dnsQuery` with the same tag, in
    /// the same layout.
    case dnsAnswer = 0x06
    /// Bytes of a framed byte stream, in either direction (docs/protocol.md, "Framed byte
    /// streams"): 1 to `AgentProtocol.streamChunkSize` bytes.
    case streamData = 0x07
    /// The end of a framed byte stream in its sender's direction, with no payload. The sender
    /// sends nothing after it; the host closes the connection once both directions have ended.
    case streamEnd = 0x08
    /// Raw bytes for the process's standard input (host to guest).
    case stdin = 0x10
    /// Raw bytes from the process's standard output, or from its terminal (guest to host).
    case stdout = 0x11
    /// Raw bytes from the process's standard error (guest to host).
    case stderr = 0x12
}

/// One frame: a 4-byte big-endian payload length, the 1-byte type, then the payload.
public struct Frame: Equatable, Sendable {
    /// The bytes before the payload.
    public static let headerSize = 5

    public var type: FrameType
    public var payload: [UInt8]

    public init(type: FrameType, payload: [UInt8] = []) {
        self.type = type
        self.payload = payload
    }

    /// The frame as it is written to the connection.
    public var encoded: [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Self.headerSize + payload.count)
        bytes.append(contentsOf: Self.header(type: type, payloadSize: payload.count))
        bytes.append(contentsOf: payload)
        return bytes
    }

    /// The five header bytes: the payload length, big-endian, then the type.
    static func header(type: FrameType, payloadSize: Int) -> [UInt8] {
        let length = UInt32(payloadSize)
        return [
            UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
            UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length),
            type.rawValue,
        ]
    }

    // MARK: Version frames

    public static func version(_ version: UInt32 = ProtocolVersion.current) -> Frame {
        Frame(
            type: .version,
            payload: [
                UInt8(truncatingIfNeeded: version >> 24), UInt8(truncatingIfNeeded: version >> 16),
                UInt8(truncatingIfNeeded: version >> 8), UInt8(truncatingIfNeeded: version),
            ])
    }

    /// The version a version frame carries.
    public func protocolVersion() throws(FrameError) -> UInt32 {
        guard type == .version else {
            throw .unexpectedType(type.rawValue, expected: "version")
        }
        guard payload.count == 4 else {
            throw .malformedVersion(size: payload.count)
        }
        return payload.reduce(0) { $0 << 8 | UInt32($1) }
    }

    // MARK: Consumed input

    public static func stdinConsumed(_ byteCount: UInt32) -> Frame {
        Frame(
            type: .stdinConsumed,
            payload: [
                UInt8(truncatingIfNeeded: byteCount >> 24),
                UInt8(truncatingIfNeeded: byteCount >> 16),
                UInt8(truncatingIfNeeded: byteCount >> 8), UInt8(truncatingIfNeeded: byteCount),
            ])
    }

    /// The byte count a `stdinConsumed` frame carries.
    public func consumedByteCount() throws(FrameError) -> UInt32 {
        guard type == .stdinConsumed else {
            throw .unexpectedType(type.rawValue, expected: "stdinConsumed")
        }
        guard payload.count == 4 else {
            throw .malformedStdinConsumed(size: payload.count)
        }
        return payload.reduce(0) { $0 << 8 | UInt32($1) }
    }

    // MARK: Dial-back nonces

    public static func dialBackNonce(_ nonce: DialBackNonce) -> Frame {
        Frame(type: .dialBackNonce, payload: nonce.bytes)
    }

    /// The nonce a `dialBackNonce` frame carries.
    public func dialBackNonce() throws(FrameError) -> DialBackNonce {
        guard type == .dialBackNonce else {
            throw .unexpectedType(type.rawValue, expected: "dialBackNonce")
        }
        guard let nonce = DialBackNonce(bytes: payload) else {
            throw .malformedDialBackNonce(size: payload.count)
        }
        return nonce
    }

    // MARK: DNS frames

    public static func dns(_ type: FrameType, tag: UInt32, message: [UInt8]) -> Frame {
        Frame(
            type: type,
            payload: [
                UInt8(truncatingIfNeeded: tag >> 24), UInt8(truncatingIfNeeded: tag >> 16),
                UInt8(truncatingIfNeeded: tag >> 8), UInt8(truncatingIfNeeded: tag),
            ] + message)
    }

    /// The tag and the message of a `dnsQuery` or `dnsAnswer` frame.
    public func dnsMessage() throws(FrameError) -> (tag: UInt32, message: [UInt8]) {
        guard type == .dnsQuery || type == .dnsAnswer else {
            throw .unexpectedType(type.rawValue, expected: "dnsQuery or dnsAnswer")
        }
        guard (5...AgentProtocol.maximumDNSFramePayload).contains(payload.count) else {
            throw .malformedDNSMessage(size: payload.count)
        }
        return (payload[..<4].reduce(0) { $0 << 8 | UInt32($1) }, Array(payload[4...]))
    }

    // MARK: Control frames

    public static func control(_ message: ControlMessage) -> Frame {
        Frame(type: .control, payload: message.encodedJSON())
    }

    /// The message a control frame carries.
    public func controlMessage() throws(FrameError) -> ControlMessage {
        guard type == .control else {
            throw .unexpectedType(type.rawValue, expected: "control")
        }
        return try ControlMessage(json: payload)
    }
}

/// A frame that cannot be read. Each closes the connection it arrived on, and only that one.
public enum FrameError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The declared payload is larger than `AgentProtocol.maximumPayloadSize`.
    case oversized(UInt32)
    /// The type byte is not a `FrameType`.
    case unknownType(UInt8)
    /// The connection ended in the middle of a frame.
    case truncated(buffered: Int)
    /// A version frame whose payload is not 4 bytes.
    case malformedVersion(size: Int)
    /// A `stdinConsumed` frame whose payload is not 4 bytes.
    case malformedStdinConsumed(size: Int)
    /// A `dialBackNonce` frame whose payload is not `AgentProtocol.dialBackNonceSize` bytes.
    case malformedDialBackNonce(size: Int)
    /// A `dnsQuery` or `dnsAnswer` frame without a message, or with more than
    /// `AgentProtocol.maximumDNSFramePayload` bytes.
    case malformedDNSMessage(size: Int)
    /// A `streamData` or `streamEnd` frame of a size that its type does not allow.
    case malformedStream(FramedStreamError)
    /// A control frame whose payload is not a valid `ControlMessage`.
    case malformedControl(String)
    /// A frame of a known type that is not valid at this point of the conversation.
    case unexpectedType(UInt8, expected: String)

    public var description: String {
        switch self {
        case .oversized(let size):
            "a frame declares \(size) bytes, more than the maximum of "
                + "\(AgentProtocol.maximumPayloadSize)"
        case .unknownType(let type):
            "unknown frame type 0x\(String(type, radix: 16))"
        case .truncated(let buffered):
            "the connection ended in the middle of a frame (\(buffered) bytes buffered)"
        case .malformedVersion(let size):
            "a version frame has \(size) bytes instead of 4"
        case .malformedStdinConsumed(let size):
            "a stdinConsumed frame has \(size) bytes instead of 4"
        case .malformedDialBackNonce(let size):
            "a dialBackNonce frame has \(size) bytes instead of \(AgentProtocol.dialBackNonceSize)"
        case .malformedDNSMessage(let size):
            "a DNS frame has \(size) bytes, not 5 to \(AgentProtocol.maximumDNSFramePayload)"
        case .malformedStream(let problem):
            problem.description
        case .malformedControl(let reason):
            "a control message could not be decoded: \(reason)"
        case .unexpectedType(let type, let expected):
            "expected a \(expected) frame, but received one of type 0x\(String(type, radix: 16))"
        }
    }
}

/// Splits a byte stream into frames. Bytes may arrive in pieces of any size.
///
/// The buffer never holds more than one maximal frame plus one read's worth of bytes, because
/// the header is validated as soon as it is complete, and callers stop reading while a whole
/// frame is buffered (`canAcceptMoreInput`).
public struct FrameDecoder: Sendable {
    private var buffer: [UInt8] = []
    private var start = 0

    public init() {}

    /// Bytes received but not yet returned as frames.
    public var bufferedByteCount: Int { buffer.count - start }

    /// Whether to read more from the connection. False while a complete frame waits to be
    /// taken, which bounds the buffer.
    public var canAcceptMoreInput: Bool {
        bufferedByteCount < Frame.headerSize + AgentProtocol.maximumPayloadSize
    }

    public mutating func append(_ bytes: some Collection<UInt8>) {
        if start > 0 && start == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// The next complete frame, or `nil` if more bytes are needed.
    public mutating func nextFrame() throws(FrameError) -> Frame? {
        guard bufferedByteCount >= Frame.headerSize else { return nil }
        let length =
            UInt32(buffer[start]) << 24 | UInt32(buffer[start + 1]) << 16
            | UInt32(buffer[start + 2]) << 8 | UInt32(buffer[start + 3])
        guard length <= AgentProtocol.maximumPayloadSize else {
            throw .oversized(length)
        }
        guard let type = FrameType(rawValue: buffer[start + 4]) else {
            throw .unknownType(buffer[start + 4])
        }
        // A nonce frame has one size; any other is rejected before its payload arrives.
        guard type != .dialBackNonce || length == AgentProtocol.dialBackNonceSize else {
            throw .malformedDialBackNonce(size: Int(length))
        }
        // A DNS frame carries a tag and one message, which TCP's length field bounds.
        guard
            type != .dnsQuery && type != .dnsAnswer
                || (5...AgentProtocol.maximumDNSFramePayload).contains(Int(length))
        else {
            throw .malformedDNSMessage(size: Int(length))
        }
        // A stream frame's size depends on its type alone, as for a nonce frame.
        if let problem = FramedStreamError.sizeProblem(type, length) {
            throw .malformedStream(problem)
        }
        let end = start + Frame.headerSize + Int(length)
        guard buffer.count >= end else { return nil }
        let frame = Frame(type: type, payload: Array(buffer[(start + Frame.headerSize)..<end]))
        start = end
        // Compact once the consumed prefix dominates, so that the buffer does not keep growing.
        if start > 64 << 10 && start * 2 > buffer.count {
            buffer.removeFirst(start)
            start = 0
        }
        return frame
    }

    /// Moves the bytes not yet returned as frames into storage of their own size, and frees the
    /// rest. Otherwise the decoder keeps the storage of its largest frame, which matters for a
    /// connection whose later frames are small after a large first one.
    public mutating func releaseConsumedStorage() {
        // A copy into new storage: `Array(buffer[start...])` keeps the old storage when the
        // slice covers all of it, as after `nextFrame` has compacted.
        var unread: [UInt8] = []
        unread.reserveCapacity(bufferedByteCount)
        unread.append(contentsOf: buffer[start...])
        buffer = unread
        start = 0
    }

    /// The capacity of the decoder's storage; for tests.
    var storageCapacity: Int { buffer.capacity }

    /// Called at end-of-file. Throws if a partial frame is left over.
    public func finish() throws(FrameError) {
        if bufferedByteCount > 0 {
            throw .truncated(buffered: bufferedByteCount)
        }
    }
}
