import CMawSystem
import MawCore

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Relays a plain side and a framed byte stream (`FramedStream`) to each other, on two threads
/// of its own, until both directions have ended; then closes both and reports the end. The
/// daemon relays a Mac's TCP connection to the agent's vsock connection, and the agent that
/// connection to the guest's listener (docs/decisions/0023-localhost-forwarding.md). For a Mac
/// program (docs/decisions/0025-mac-commands.md), the daemon relays a stream to the program's
/// pipes or pseudo-terminal, and the guest's client relays its own standard descriptors.
///
/// The plain side is a socket, as described below, or another kind (`Plain`): pipes, whose
/// end is the writing pipe's close; a pseudo-terminal, which neither end changes; or
/// descriptors that the client inherited, which are never made nonblocking, because the shell
/// shares them, and are read only once `poll(2)` reports input. A direction that the plain
/// side does not have sends its `streamEnd` frame at once, and treats data in the other
/// direction as invalid.
///
/// - Bytes read from the plain socket go out as `streamData` frames, and its end as the
///   `streamEnd` frame. The data of `streamData` frames goes to the plain socket, and the
///   `streamEnd` frame becomes `shutdown(SHUT_WR)` on it, so that a half-close is carried.
/// - The stream's connection itself is never half-closed, and the host closes it first: the
///   `host` role closes as soon as it has sent its end and received the guest's. The `guest`
///   role then waits for that close, for at most `closeWaitLimit` without progress, so that
///   nothing the guest sent is lost (see `FramedStream`).
/// - A failed read or write, invalid stream bytes, the stream's connection ending before its
///   `streamEnd` frame, or `abort()` ends both directions, and both sockets are closed with a
///   reset, so that each peer sees the connection fail rather than end. So does, for a Mac
///   program's pipes, a guest that has gone after that frame.
/// - A Mac program's pipe also ends once the host asks for it (`finishSending()`), although a
///   descendant of the program still has it open.
/// - Each direction holds at most `bufferSize` bytes: it reads only once the previous read is
///   written, so a slow reader holds the writer back through the sockets' flow control.
/// - Neither direction blocks in `read(2)` or `write(2)`. Both sockets are nonblocking, and a
///   direction that must wait does so in `poll(2)` for at most `pollIntervalMilliseconds`,
///   then tries again. On macOS, a thread blocked in `read(2)` on a socket that another
///   thread writes to can miss the wakeup for the peer's end of stream, and stays blocked
///   although the socket polls as readable; the bound turns such a miss into a delay of at
///   most one interval.
public final class ByteRelay: @unchecked Sendable {
    /// Which side of the framed byte stream the relay is.
    public enum Role: Sendable, Equatable {
        /// Closes the stream's connection once both directions have ended.
        case host
        /// Waits for the host to close the stream's connection once both directions have
        /// ended, and closes it itself after `closeWaitLimit` without progress: without its
        /// send queue on that connection shrinking.
        case guest(closeWaitLimit: Duration)
    }

    /// The plain side of a relay.
    public struct Plain: Sendable {
        /// What the plain side is, which decides how its end and an abort are carried.
        public enum Kind: Sendable, Equatable {
            /// A stream socket: its end is `shutdown(SHUT_WR)`, and an abort resets it.
            case socket
            /// Pipes that the relay owns: the stream's end closes `writer`.
            case pipes
            /// A pseudo-terminal's primary side, `reader` and `writer` alike: an end changes
            /// nothing; the program's exit ends its output, and input after it is dropped.
            case terminal
            /// Copies of descriptors that the process inherited: never made nonblocking here,
            /// read only once `poll(2)` reports input, with EAGAIN as none, and an end changes
            /// nothing.
            case inherited
        }

        public let reader: OwnedDescriptor?
        public let writer: OwnedDescriptor?
        public let kind: Kind
        /// An inherited reader is read only while this holds, if given.
        public var readsWhen: (@Sendable () -> Bool)? = nil

        /// A stream socket, read and written.
        public static func socket(_ socket: OwnedDescriptor) -> Plain {
            Plain(reader: socket, writer: socket, kind: .socket)
        }

        /// Pipes: `reader`'s data goes to the stream, and the stream's data to `writer`. Either
        /// may be absent for a direction that the stream does not use.
        public static func pipes(reader: OwnedDescriptor?, writer: OwnedDescriptor?) -> Plain {
            Plain(reader: reader, writer: writer, kind: .pipes)
        }

        /// A pseudo-terminal's primary side.
        public static func terminal(_ primary: OwnedDescriptor) -> Plain {
            Plain(reader: primary, writer: primary, kind: .terminal)
        }

        /// Copies (`dup`) of inherited descriptors; either may be absent. `reader` is not
        /// even polled while `readsWhen` is false, as for a terminal in a background job.
        public static func inherited(
            reader: OwnedDescriptor?, writer: OwnedDescriptor?,
            readsWhen: (@Sendable () -> Bool)? = nil
        ) -> Plain {
            Plain(reader: reader, writer: writer, kind: .inherited, readsWhen: readsWhen)
        }
    }

    /// How the relay ended.
    public enum Ending: Sendable, Equatable {
        /// Both directions ended, and the host closed the stream's connection, or this relay
        /// as the host closed it.
        case completed
        /// An error, invalid stream bytes, an early end of the stream's connection, or
        /// `abort()` reset both connections.
        case aborted
        /// The guest waited `closeWaitLimit` without progress for the host's close, and closed
        /// the connection itself. `sendQueueVisible` is false when its send queue could never
        /// be read (`SIOCOUTQ`), so that only time counted.
        case closedWithoutAcknowledgement(sendQueueVisible: Bool)
    }

    /// The bytes each direction reads and writes at a time, and the most it accepts.
    public static let defaultBufferSize = AgentProtocol.streamChunkSize
    /// The longest a direction waits in `poll(2)` before it reads or writes again.
    static let pollIntervalMilliseconds: Int32 = 1_000
    /// The longest an inherited reader waits in `poll(2)` before it checks again for an abort or
    /// a finish, should its wake pipe be missing; with the pipe, both end the wait at once.
    static let inheritedPollIntervalMilliseconds: Int32 = 100
    /// The shortest `closeWaitLimit` the guest role uses; a shorter one, zero or less
    /// included, is raised to it. Short enough for tests.
    public static let minimumCloseWaitLimit = Duration.milliseconds(100)

    /// The limit in force for a configured `limit`: at least `minimumCloseWaitLimit`.
    public static func closeWaitLimit(_ limit: Duration) -> Duration {
        max(limit, minimumCloseWaitLimit)
    }

    private let lock = ConditionLock()
    private let reader: OwnedDescriptor?
    private let writer: OwnedDescriptor?
    private let plainKind: Plain.Kind
    private let readsWhen: (@Sendable () -> Bool)?
    private let stream: OwnedDescriptor
    private let role: Role
    private let bufferSize: Int
    private let finished: @Sendable (Ending) -> Void
    /// Called once the direction from the plain side has written its `streamEnd` frame.
    private let sentEnd: (@Sendable () -> Void)?
    private let send: Send
    private var running = 2
    private var aborted = false
    /// Set by `finishSending()`: an inherited reader or a pipe's stops and sends its end.
    private var finishRequested = false
    /// An inherited reader's wake pipe, polled with the reader, so that `finishSending()` and
    /// `abort()` end its wait at once instead of after its poll interval. A Mac program's
    /// terminal input has no end of its own, and that interval was the client's wait after
    /// every program in terminal mode. Either end is absent when the pipe cannot be made.
    private let wakeReader: OwnedDescriptor?
    private let wakeWriter: OwnedDescriptor?
    private var unacknowledged: Ending?
    /// Set, under `lock`, once the plain socket's end is read, before the `streamEnd` frame is
    /// written: from then on, the host may close the connection at any moment, and a host's
    /// abort sends its byte.
    private var sendingEnd = false
    /// Set, under `lock`, once the `streamEnd` frame is written in full: the guest's wait for
    /// the host's close starts only then, so that a write that the host holds back is never
    /// taken for a host that does not close.
    private var endWritten = false
    /// Under `lock`: the bytes written to the stream's connection so far, the progress of the
    /// guest's wait for its own end once the host has ended the connection.
    private var bytesSentToStream = 0
    /// Set, under `lock`, before both descriptors are closed: `abort()` must not shut down a
    /// number that may already belong to another socket.
    private var closing = false
    /// Under `lock`: the `errno` of the first write to the plain side that failed.
    private var plainWriteFailure: Int32?
    /// Under `lock`: whether the peer's end of the stream has arrived.
    private var peerEnded = false
    /// Set, under `lock`, once the host's sending direction waits for room to write its end.
    private var waitingForRoomForItsEnd = false

    /// The `errno` of the write to the plain side that failed, after which the relay aborted,
    /// or `nil` if none failed. It is recorded before the abort, so that it is known before the
    /// peer can see the reset: a Mac program's client tells a reader that has gone (`EPIPE`)
    /// from another failure, such as a full disk (docs/decisions/0025-mac-commands.md,
    /// "Correction of 2026-12-19").
    public var plainWriteError: Int32? { lock.withLock { plainWriteFailure } }

    /// Whether the peer's end of the stream arrived, after all that the peer sent before it had
    /// been written to the plain side (or dropped, for a terminal that its program has closed).
    /// An abort afterwards takes none of it back (docs/decisions/0025-mac-commands.md,
    /// "Correction of 2026-12-19").
    public var receivedEnd: Bool { lock.withLock { peerEnded } }

    private init(
        plain: Plain, stream: OwnedDescriptor, role: Role, bufferSize: Int,
        sentEnd: (@Sendable () -> Void)?, send: @escaping Send,
        finished: @escaping @Sendable (Ending) -> Void
    ) {
        self.sentEnd = sentEnd
        self.send = send
        var wake: [Int32] = [-1, -1]
        if plain.kind == .inherited, plain.reader != nil, maw_pipe(&wake) == 0 {
            _ = maw_set_nonblocking(wake[1])
            wakeReader = OwnedDescriptor(wake[0])
            wakeWriter = OwnedDescriptor(wake[1])
        } else {
            wakeReader = nil
            wakeWriter = nil
        }
        reader = plain.reader
        writer = plain.writer
        plainKind = plain.kind
        readsWhen = plain.readsWhen
        self.stream = stream
        self.role = role
        self.bufferSize = bufferSize
        self.finished = finished
    }

    /// Starts relaying between `plain` and `stream`, which it then owns, and makes them
    /// nonblocking. Returns `nil`, with both closed and without calling `finished`, if its
    /// threads cannot start. `finished` runs once, after both are closed, with how the relay
    /// ended. `bufferSize` is at most `AgentProtocol.streamChunkSize`.
    public static func start(
        plain: OwnedDescriptor, stream: OwnedDescriptor, role: Role,
        bufferSize: Int = defaultBufferSize,
        finished: @escaping @Sendable (Ending) -> Void
    ) -> ByteRelay? {
        start(
            .socket(plain), stream: stream, role: role, bufferSize: bufferSize,
            finished: finished)
    }

    /// Starts relaying between `plain` and `stream`, as `start(plain:stream:role:)` does for a
    /// socket. `sentEnd`, if given, runs once the direction from the plain side has written its
    /// `streamEnd` frame, which for a Mac program's output is the output's end, whatever the
    /// other direction still waits for.
    public static func start(
        _ plain: Plain, stream: OwnedDescriptor, role: Role,
        bufferSize: Int = defaultBufferSize, sentEnd: (@Sendable () -> Void)? = nil,
        finished: @escaping @Sendable (Ending) -> Void
    ) -> ByteRelay? {
        start(
            plain, stream: stream, role: role, bufferSize: bufferSize, sentEnd: sentEnd,
            send: { maw_send($0, $1, $2) }, finished: finished)
    }

    /// Writes bytes to a descriptor and returns how many, or -1 with `errno`, as `write(2)`.
    typealias Send = @Sendable (Int32, UnsafeRawPointer, Int) -> Int

    /// `start` with the function that both directions write with, so that a test can hold a
    /// write at a chosen byte. The byte that `abort()` sends does not go through it.
    static func start(
        _ plain: Plain, stream: OwnedDescriptor, role: Role,
        bufferSize: Int = defaultBufferSize, sentEnd: (@Sendable () -> Void)? = nil,
        send: @escaping Send, finished: @escaping @Sendable (Ending) -> Void
    ) -> ByteRelay? {
        var descriptors = [stream]
        if plain.kind != .inherited {
            descriptors += [plain.reader, plain.writer].compactMap { $0 }
        }
        for descriptor in descriptors {
            _ = maw_set_nonblocking(descriptor.rawValue)
            _ = maw_suppress_sigpipe(descriptor.rawValue)
        }
        if role == .host { requireRoomForAnAbortAfterTheEnd(on: stream) }
        var role = role
        if case .guest(let limit) = role {
            role = .guest(closeWaitLimit: closeWaitLimit(limit))
        }
        let relay = ByteRelay(
            plain: plain, stream: stream, role: role,
            bufferSize: min(max(bufferSize, 1), AgentProtocol.streamChunkSize),
            sentEnd: sentEnd, send: send, finished: finished)
        guard startDetachedThread({ relay.sendToStream() }) else {
            plain.reader?.close()
            plain.writer?.close()
            stream.close()
            return nil
        }
        guard startDetachedThread({ relay.receiveFromStream() }) else {
            // The first thread is running; ending both directions makes it return, and this
            // direction counts as ended.
            relay.abort()
            relay.directionEnded()
            return relay
        }
        return relay
    }

    /// Ends both directions at once and resets both connections.
    ///
    /// Reading ends at once on both sockets. The plain socket's sending side is not shut down:
    /// that would send its peer a clean end of stream before the reset of the close, and a
    /// Mac client would read that end first. Instead, both directions check for the abort
    /// before every write and stop, so that nothing is passed on after it; a write that waits
    /// sees it within one poll interval.
    public func abort() {
        lock.withLock {
            aborted = true
            lock.broadcast()
            guard !closing else { return }
            // One zero byte makes the guest read the abort as invalid stream bytes and so as a
            // reset. Without it, a guest that has the host's whole end and waits for its close
            // would read the shutdown below as that close and report a complete end. The
            // sending direction writes the end without the lock and records it as written only
            // afterwards, when the guest may long have read it, so the byte is sent from the
            // moment that the end may be on its way. The byte may then land before the end's
            // frame, inside it, or after it: no frame type is 0, and nothing may follow the
            // end, so the guest never reads a complete end in any of these places. The write
            // does not wait: the host writes its end only with room beyond it (`sendEnd()`),
            // and nothing after it, so the byte always fits.
            if role == .host, sendingEnd {
                var byte: UInt8 = 0
                _ = maw_send(stream.rawValue, &byte, 1)
            }
            if plainKind == .socket, let reader {
                _ = maw_set_reset_on_close(reader.rawValue)
                _ = shutdown(reader.rawValue, Int32(SHUT_RD))
            }
            _ = shutdown(stream.rawValue, Int32(SHUT_RDWR))
        }
        wakeInheritedReader()
    }

    private var isAborted: Bool { lock.withLock { aborted } }

    /// Ends the direction from the plain side with its `streamEnd` frame. An inherited reader reads
    /// no more, as when the Mac program has exited and its input has no reader any longer, and
    /// ends within one inherited poll interval. A pipe's reader sees it before its next read, at
    /// most one poll interval after the last frame has gone, and first sends what the pipe holds
    /// then: a program that has been reaped has written that, while a descendant may never stop.
    /// A socket and a pseudo-terminal ignore it.
    public func finishSending() {
        lock.withLock { finishRequested = true }
        wakeInheritedReader()
    }

    /// Ends an inherited reader's wait in `poll(2)`. The byte stays in the pipe, so that every
    /// later wait ends at once too.
    private func wakeInheritedReader() {
        guard let wakeWriter else { return }
        var byte: UInt8 = 0
        _ = write(wakeWriter.rawValue, &byte, 1)
    }

    // MARK: Plain to stream

    /// Frames what the plain socket sends, then its end.
    private func sendToStream() {
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: Frame.headerSize + bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        guard let reader else {
            // A direction the plain side does not have: its end at once.
            sendEnd()
            directionEnded()
            return
        }
        // Set once a pipe is asked to end: how much of what it held then is still to be sent.
        var left: Int?
        while true {
            if plainKind == .pipes, left == nil, lock.withLock({ finishRequested }) {
                let held = maw_readable_bytes(reader.rawValue)
                guard held >= 0 else {
                    abort()
                    break
                }
                left = Int(held)
            }
            if plainKind == .inherited {
                guard waitForInheritedInput(reader) else { break }
                if lock.withLock({ finishRequested }) {
                    sendEnd()
                    break
                }
            }
            // With nothing left to send, the pipe counts as ended.
            let most = min(bufferSize, left ?? bufferSize)
            let count = most == 0 ? 0 : read(reader.rawValue, buffer + Frame.headerSize, most)
            if count > 0 {
                left? -= count
                FramedStream.writeDataHeader(count: count, to: buffer)
                guard sendAll(buffer, Frame.headerSize + count, to: stream) else {
                    abort()
                    break
                }
            } else if count == 0 || (count < 0 && plainKind == .terminal && errno == EIO) {
                // After `abort()`, the plain socket reads as ended; that end is not its peer's.
                // A pseudo-terminal's primary side reports EIO once the program has closed the
                // secondary side, which is its end.
                if isAborted { break }
                sendEnd()
                break
            } else if plainKind == .inherited, Self.mustWait(errno) {
                continue  // input that another reader took: the poll with the wake pipe again
            } else if Self.mustWait(errno) {
                // Only a socket's reading side is shut down by `abort()`; pipes and a
                // pseudo-terminal see it here, within one poll interval.
                if isAborted { break }
                if guestHasGone {
                    abort()
                    break
                }
                Self.wait(for: reader, Int32(POLLIN))
            } else {
                abort()
                break
            }
        }
        directionEnded()
    }

    /// Whether the guest has gone after its own end, as when a Mac program's client was killed.
    /// The host reads no more after that end, and would learn it only from its next write; so a
    /// program that still runs learns within a second that its output has no reader. Nothing
    /// follows the guest's end, and the host closes first, so all but "no bytes yet" means that
    /// it has gone. Internal for tests.
    var guestHasGone: Bool {
        guard role == .host, plainKind == .pipes, receivedEnd else { return false }
        var byte: UInt8 = 0
        let count = recv(stream.rawValue, &byte, 1, Int32(MSG_PEEK) | Int32(MSG_DONTWAIT))
        return count >= 0 || !Self.mustWait(errno)
    }

    /// Sends the `streamEnd` frame and records it, or aborts. The host first waits until the
    /// connection is writable, which on a Unix socket means that its send low-water mark,
    /// at least 6 bytes, is free: the end then leaves room for an abort's byte.
    private func sendEnd() {
        // The wait fails only once the relay has aborted.
        guard role != .host || waitForRoomForTheEnd() else { return }
        lock.withLock { sendingEnd = true }
        let sent = FramedStream.endFrame.withUnsafeBytes {
            sendAll($0.baseAddress!, $0.count, to: stream)
        }
        if sent {
            lock.withLock {
                endWritten = true
                lock.broadcast()
            }
            sentEnd?()
        } else {
            abort()
        }
    }

    /// The least send low-water mark of a host's connection: the `streamEnd` frame and an
    /// abort's byte. A Unix socket on macOS has 2,048 (docs/protocol.md); one that has less is
    /// raised, so that `sendEnd()`'s wait leaves room for the byte.
    static let leastSendLowWaterMark: Int32 = 6

    static func requireRoomForAnAbortAfterTheEnd(on stream: OwnedDescriptor) {
        var mark: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(stream.rawValue, SOL_SOCKET, SO_SNDLOWAT, &mark, &size) == 0,
            mark < leastSendLowWaterMark
        else { return }
        var least = leastSendLowWaterMark
        _ = setsockopt(stream.rawValue, SOL_SOCKET, SO_SNDLOWAT, &least, size)
    }

    /// Waits until the stream's connection is writable, or reports `false` after an abort.
    private func waitForRoomForTheEnd() -> Bool {
        var request = pollfd(fd: stream.rawValue, events: Int16(POLLOUT), revents: 0)
        while poll(&request, 1, 0) <= 0 || request.revents & Int16(POLLOUT) == 0 {
            if isAborted { return false }
            if request.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return true }
            lock.withLock { waitingForRoomForItsEnd = true }
            Self.wait(for: stream, Int32(POLLOUT))
            request.revents = 0
        }
        return !isAborted
    }

    /// Whether the host's sending direction has waited for room to write its end.
    var waitsForRoomForItsEnd: Bool { lock.withLock { waitingForRoomForItsEnd } }

    /// Waits until an inherited reader has input or its end, or `finishSending()` was called;
    /// returns false once the relay has aborted, so that no input is taken from the shell after
    /// the relay's end.
    private func waitForInheritedInput(_ reader: OwnedDescriptor) -> Bool {
        while !isAborted {
            if lock.withLock({ finishRequested }) { return true }
            let reads = readsWhen?() ?? true
            var requests = [
                pollfd(fd: reads ? reader.rawValue : -1, events: Int16(POLLIN), revents: 0)
            ]
            if let wakeReader {
                requests.append(pollfd(fd: wakeReader.rawValue, events: Int16(POLLIN), revents: 0))
            }
            let ready = poll(
                &requests, nfds_t(requests.count), Self.inheritedPollIntervalMilliseconds)
            // The wake pipe: the loop checks again for the abort or the finish.
            if ready > 0, requests[0].revents == 0 || !(readsWhen?() ?? true) { continue }
            if ready > 0 { return !isAborted }
            if ready < 0, errno != EINTR { return !isAborted }
        }
        return false
    }

    // MARK: Stream to plain

    /// Writes the stream's data to the plain socket, and its end as `shutdown(SHUT_WR)`. As
    /// the guest, then waits for the host to close the connection.
    private func receiveFromStream() {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        var decoder = FramedStreamDecoder()
        var closeWait: CloseWait?
        receiving: while true {
            let count = read(stream.rawValue, buffer, bufferSize)
            if count > 0 {
                var offset = 0
                // The host stops reading at the guest's end, but first decodes the rest of the
                // read that carried it, so that a byte after the end resets both connections.
                var hostReachedEnd = false
                do {
                    while let event = try decoder.next(
                        UnsafeRawBufferPointer(start: buffer, count: count), from: &offset)
                    {
                        switch event {
                        case .data(let range):
                            // Data for a direction the plain side does not have is invalid.
                            guard let writer,
                                sendAll(buffer + range.lowerBound, range.count, to: writer)
                            else {
                                abort()
                                break receiving
                            }
                        case .end:
                            lock.withLock { peerEnded = true }
                            endPlainWriter()
                            if case .guest(let limit) = role {
                                closeWait = CloseWait(limit: limit)
                            } else {
                                hostReachedEnd = true
                            }
                        }
                    }
                } catch {
                    abort()
                    break
                }
                if hostReachedEnd { break }
            } else if count < 0 && Self.mustWait(errno) {
                if var wait = closeWait {
                    let expired = wait.waitForClose(of: stream, endWritten: hasWrittenEnd)
                    closeWait = wait
                    if expired {
                        let ending = Ending.closedWithoutAcknowledgement(
                            sendQueueVisible: wait.sendQueueVisible)
                        lock.withLock { unacknowledged = ending }
                        break
                    }
                } else {
                    Self.wait(for: stream, Int32(POLLIN))
                }
            } else if count == 0 {
                // The connection ended: the host's close, which the guest waits for once both
                // directions have ended, or else an early end, which loses data. The host may
                // close as soon as the guest's end arrives, before the sending direction has
                // recorded that the write finished, so that direction decides.
                if closeWait == nil || !hasSentEnd || !sendingDirectionWroteItsEnd() {
                    abort()
                }
                break
            } else {
                // A reset or another failure is never the host's close.
                abort()
                break
            }
        }
        directionEnded()
    }

    private var hasSentEnd: Bool { lock.withLock { sendingEnd } }

    /// Carries the stream's end to the plain side: a half-close of a socket, or the close of
    /// the writing pipe. A pseudo-terminal and inherited descriptors are left as they are.
    private func endPlainWriter() {
        guard let writer else { return }
        switch plainKind {
        case .socket: _ = shutdown(writer.rawValue, Int32(SHUT_WR))
        case .pipes: writer.close()
        case .terminal, .inherited: break
        }
    }

    /// Waits until the sending direction has written its `streamEnd` frame in full, or the
    /// relay has aborted; returns whether the frame was written. Each of the three ways the
    /// sending direction's write can end wakes it: the write finishes and sets `endWritten`;
    /// it fails, and the direction calls `abort()`; or another thread calls `abort()`, which
    /// the waiting write sees within one poll interval. A write to a connection whose peer
    /// has ended, as here, fails rather than waits. Internal for tests.
    ///
    /// The host has ended the connection by then, so a write that makes no progress for the
    /// guest's close-wait limit never will: the relay then aborts, rather than wait without end
    /// for a host that half-closed and stopped reading, which docs/protocol.md does not allow.
    func sendingDirectionWroteItsEnd() -> Bool {
        let limit: Duration
        if case .guest(let configured) = role {
            limit = configured
        } else {
            limit = AgentProtocol.streamCloseWaitLimit
        }
        var wait = EndWriteWait(limit: limit, bytesSent: lock.withLock { bytesSentToStream })
        while true {
            let (written, isAborted, sent) = lock.withLock {
                (endWritten, aborted, bytesSentToStream)
            }
            if written { return true }
            if isAborted { return false }
            if wait.hasExpired(bytesSent: sent) {
                abort()
                return false
            }
            usleep(10_000)
        }
    }

    /// How long the guest waits for its own end to be written once the host has ended the
    /// connection: `limit` without a write's progress.
    struct EndWriteWait {
        let limit: Duration
        private var lastProgress: ContinuousClock.Instant
        private var lastBytesSent: Int

        init(limit: Duration, bytesSent: Int, now: ContinuousClock.Instant = .now) {
            self.limit = limit
            lastBytesSent = bytesSent
            lastProgress = now
        }

        mutating func hasExpired(bytesSent: Int, now: ContinuousClock.Instant = .now) -> Bool {
            if bytesSent != lastBytesSent {
                lastBytesSent = bytesSent
                lastProgress = now
            }
            return now - lastProgress >= limit
        }
    }
    private var hasWrittenEnd: Bool { lock.withLock { endWritten } }

    /// The guest's wait for the host's close, which counts only time without progress.
    private struct CloseWait {
        let limit: Duration
        private var lastProgress = ContinuousClock.now
        private var unsent = Int32.max
        private var sawEndWritten = false
        /// Whether `SIOCOUTQ` could be read at least once.
        private(set) var sendQueueVisible = false

        init(limit: Duration) { self.limit = limit }

        /// Waits up to one poll interval for the connection's end; returns whether the limit
        /// has passed without progress. Until the guest's own `streamEnd` frame is written in
        /// full, its sending direction is still writing, and the limit does not run. It runs
        /// from the moment that the end is seen written, never earlier: a wait of up to one
        /// poll interval may have begun while the end was still being written.
        mutating func waitForClose(of stream: OwnedDescriptor, endWritten: Bool) -> Bool {
            let now = ContinuousClock.now
            let queued = maw_unsent_bytes(stream.rawValue)
            var progressed = !endWritten || (queued >= 0 && queued < unsent)
            if endWritten && !sawEndWritten {
                sawEndWritten = true
                progressed = true
            }
            if progressed {
                lastProgress = now
            }
            if queued >= 0 {
                unsent = queued
                sendQueueVisible = true
            }
            // Until the guest's own end is written, the limit does not run at all, however
            // short it is.
            guard endWritten else {
                ByteRelay.wait(for: stream, Int32(POLLIN))
                return false
            }
            let left = limit - (now - lastProgress)
            guard left > .zero else { return true }
            let milliseconds =
                left.components.seconds * 1_000
                + left.components.attoseconds / 1_000_000_000_000_000 + 1
            ByteRelay.wait(
                for: stream, Int32(POLLIN),
                milliseconds: Int32(min(Int64(ByteRelay.pollIntervalMilliseconds), milliseconds)))
            return false
        }
    }

    // MARK: Shared

    /// Writes `count` bytes from `pointer` to `destination`, waiting while it cannot take
    /// them. Returns false on an error.
    private func sendAll(
        _ pointer: UnsafeRawPointer, _ count: Int, to destination: OwnedDescriptor
    ) -> Bool {
        var offset = 0
        while offset < count {
            // Nothing is passed on after an abort, not even what was already read.
            if isAborted { return false }
            let written = send(destination.rawValue, pointer + offset, count - offset)
            let code = errno
            if written > 0 {
                offset += written
                if destination === stream {
                    lock.withLock { bytesSentToStream += written }
                }
            } else if written < 0 && Self.mustWait(code) {
                // A peer that does not read would otherwise hold an aborted relay forever.
                if isAborted { return false }
                Self.wait(for: destination, Int32(POLLOUT))
            } else {
                if written < 0, destination === writer {
                    // A terminal that its program has closed fails each write with EIO: what was
                    // typed after the program ended has no reader and is dropped, so that the
                    // program's output still reaches its end and the stream is not reset.
                    if plainKind == .terminal, code == EIO { return true }
                    lock.withLock {
                        if plainWriteFailure == nil { plainWriteFailure = code }
                    }
                }
                return false
            }
        }
        return true
    }

    /// Whether a nonblocking read or write that failed with `code` is to be tried again.
    private static func mustWait(_ code: Int32) -> Bool {
        code == EAGAIN || code == EWOULDBLOCK || code == EINTR
    }

    /// Waits until `descriptor` reports `events`, an error, or its end, or until the interval
    /// has passed. The caller tries again in every case, so a missed wakeup costs at most the
    /// interval.
    private static func wait(
        for descriptor: OwnedDescriptor, _ events: Int32,
        milliseconds: Int32 = pollIntervalMilliseconds
    ) {
        var request = pollfd(fd: descriptor.rawValue, events: Int16(events), revents: 0)
        _ = poll(&request, 1, milliseconds)
    }

    /// Counts one direction as ended; after the second, closes both sockets and reports.
    private func directionEnded() {
        let (last, ending) = lock.withLock { () -> (Bool, Ending) in
            running -= 1
            closing = running == 0
            let ending: Ending = aborted ? .aborted : unacknowledged ?? .completed
            return (running == 0, ending)
        }
        guard last else { return }
        if ending == .aborted {
            if plainKind == .socket, let reader {
                _ = maw_set_reset_on_close(reader.rawValue)
            }
            _ = maw_set_reset_on_close(stream.rawValue)
        }
        reader?.close()
        writer?.close()
        stream.close()
        finished(ending)
    }
}
