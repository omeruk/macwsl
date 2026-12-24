#if os(macOS)
    import Darwin
    import Foundation
    import MawCore
    import MawProtocol
    import os

    /// The guest's console: the host side of the virtio console (hvc0).
    ///
    /// The guest writes into one pipe and reads from another. A dedicated thread reads the
    /// guest's output and passes each chunk, in order, to:
    ///
    /// 1. the console log, with one rotation at `rotationSize` (the previous log is kept as
    ///    `<name>.1`);
    /// 2. the optional `output` handle, such as the terminal in an interactive session;
    /// 3. the `lines` stream.
    ///
    /// Back-pressure policy:
    ///
    /// - **The log and `output` drop nothing for being slow.** The thread writes to them
    ///   synchronously. When either is slow, the thread reads more slowly, the pipe fills, and
    ///   the guest blocks on its next console write until there is room again.
    /// - **`lines` is bounded.** It holds at most `lineBufferLimit` lines that no consumer has
    ///   taken yet, and discards the oldest when a consumer falls behind or never reads
    ///   (`bufferingNewest`). A line longer than `maximumLineLength` is delivered in pieces.
    ///   Memory therefore stays bounded whatever the consumer does, and the log still contains
    ///   every line, unless its file cannot take it (`LogFile`).
    ///
    /// If an `input` handle is given, a second thread copies it to the guest.
    final class Console: Sendable {
        static let defaultRotationSize = MawPaths.logSizeLimit
        static let defaultLineBufferLimit = 1_000
        static let maximumLineLength = 64 << 10

        /// The guest writes its console output into this pipe.
        let fromGuest = Pipe.closedOnExec()
        /// The guest reads its console input from this pipe.
        let toGuest = Pipe.closedOnExec()

        /// Lines of guest output, without line terminators. See the back-pressure policy.
        let lines: AsyncStream<String>
        private let lineContinuation: AsyncStream<String>.Continuation
        private let drained: AsyncStream<Void>
        private let drainedContinuation: AsyncStream<Void>.Continuation

        let logURL: URL
        private let log: OSAllocatedUnfairLock<LogFile>
        private let output: FileHandle?
        private let input: FileHandle?

        init(
            logURL: URL,
            output: FileHandle? = nil,
            input: FileHandle? = nil,
            lineBufferLimit: Int = Console.defaultLineBufferLimit,
            rotationSize: UInt64 = Console.defaultRotationSize
        ) throws(MawError) {
            self.logURL = logURL
            self.output = output
            self.input = input
            (lines, lineContinuation) = AsyncStream.makeStream(
                of: String.self, bufferingPolicy: .bufferingNewest(max(1, lineBufferLimit)))
            (drained, drainedContinuation) = AsyncStream.makeStream(of: Void.self)
            log = OSAllocatedUnfairLock(
                uncheckedState: try LogFile(url: logURL, rotationSize: rotationSize))
            // A write to the guest after it has gone must fail with EPIPE, not kill the process.
            _ = fcntl(toGuest.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }

        /// Starts the threads that copy console data. Call once.
        func start() {
            Thread { [self] in pumpGuestOutput() }.start()
            if let input {
                Thread { [self] in pumpInput(from: input) }.start()
            }
        }

        /// Appends a line from the host to the log, marked `[mawd]` and timestamped, so that
        /// lifecycle events appear in order with the guest's output.
        func note(_ message: String) {
            let timestamp = Date.now.formatted(.iso8601)
            log.withLockUnchecked { log in
                let separator = log.isAtLineStart ? "" : "\n"
                log.write(Data("\(separator)[mawd] \(timestamp) \(message)\n".utf8))
            }
        }

        /// Closes the host's copies of the guest's ends of both pipes, so that the reader
        /// thread sees end-of-file once the virtual machine has released its copies.
        func closeGuestSide() {
            try? fromGuest.fileHandleForWriting.close()
            try? toGuest.fileHandleForReading.close()
        }

        /// Waits until the reader thread has passed on all guest output and finished `lines`.
        func waitUntilDrained() async {
            for await _ in drained {}
        }

        /// Writes `data` to the log as if the guest had written it. For tests.
        func ingest(_ data: Data) {
            try? fromGuest.fileHandleForWriting.write(contentsOf: data)
        }

        // MARK: Threads

        private func pumpGuestOutput() {
            let descriptor = fromGuest.fileHandleForReading.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 16 << 10)
            var splitter = LineSplitter(maximumLineLength: Self.maximumLineLength)
            while true {
                let count = buffer.withUnsafeMutableBytes {
                    read(descriptor, $0.baseAddress, $0.count)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                let chunk = Data(buffer[..<count])
                log.withLockUnchecked { $0.write(chunk) }
                if let output {
                    try? output.write(contentsOf: chunk)
                }
                for line in splitter.append(chunk) {
                    lineContinuation.yield(line)
                }
            }
            if let rest = splitter.finish() {
                lineContinuation.yield(rest)
            }
            lineContinuation.finish()
            drainedContinuation.finish()
        }

        private func pumpInput(from input: FileHandle) {
            let source = input.fileDescriptor
            let destination = toGuest.fileHandleForWriting.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 4 << 10)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0, Self.writeAll(buffer[..<count], to: destination) else { break }
            }
        }

        private static func writeAll(_ bytes: ArraySlice<UInt8>, to descriptor: Int32) -> Bool {
            var remaining = bytes[...]
            while !remaining.isEmpty {
                let written = remaining.withUnsafeBytes {
                    write(descriptor, $0.baseAddress, $0.count)
                }
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { return false }
                remaining = remaining.dropFirst(written)
            }
            return true
        }
    }

    /// The console log file, with a single rotation.
    public struct LogFile {
        let url: URL
        let rotatedURL: URL
        let rotationSize: UInt64
        private var handle: FileHandle
        private(set) var size: UInt64
        private(set) var isAtLineStart = true
        private var reportedFailure = false

        init(url: URL, rotationSize: UInt64) throws(MawError) {
            self.url = url
            self.rotatedURL = MawPaths.olderLogFile(of: url)
            self.rotationSize = rotationSize
            (handle, size, _) = try Self.open(url)
            // A machine starts also when no new log can begin: its next output tries again.
            if size >= rotationSize { try? rotate() }
        }

        /// Writes `data`, rotating first if the log has reached `rotationSize`. A failure is
        /// reported once through the unified log; the console keeps running without the file.
        mutating func write(_ data: Data) {
            guard !data.isEmpty else { return }
            do {
                if size >= rotationSize {
                    try rotate()
                }
                try handle.write(contentsOf: data)
                size += UInt64(data.count)
                isAtLineStart = data.last == UInt8(ascii: "\n")
            } catch {
                if !reportedFailure {
                    reportedFailure = true
                    let failure = error as? MawError ?? failure(error)
                    Logger.virtualization.error("\(failure.description, privacy: .public)")
                }
            }
        }

        /// Makes the full log the older one, and begins a new one. The new one is opened first,
        /// under a name of its own: without it, both files stay as they are, and the next
        /// output tries again. The rest happens in the directory of the new one, whatever takes
        /// its place meanwhile.
        private mutating func rotate() throws(MawError) {
            let name = url.lastPathComponent
            let begun = MawPaths.newLogFile(of: url)
            let new = try Self.open(begun, isNew: true)
            defer { new.directory.close() }
            let directory = new.directory.rawValue
            // Only the console's own file becomes the older log. Someone may have deleted it, or
            // put something else in its place, which makes way for the new log.
            var own = stat()
            var named = stat()
            let isInPlace =
                fstat(handle.fileDescriptor, &own) == 0
                && fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0
                && own.st_dev == named.st_dev && own.st_ino == named.st_ino
            guard
                !isInPlace
                    || renameat(directory, name, directory, rotatedURL.lastPathComponent) == 0,
                renameat(directory, begun.lastPathComponent, directory, name) == 0
            else {
                let reason = SystemError("rename").description
                unlinkat(directory, begun.lastPathComponent, 0)
                throw .consoleLogFailed(path: url.path(percentEncoded: false), reason: reason)
            }
            try? handle.close()
            (handle, size) = (new.handle, new.size)
            isAtLineStart = true
        }

        /// Deletes the log file at `url`, in the directory in which `open` would open it.
        public static func delete(_ url: URL) throws(SystemError) {
            let directory = try directory(of: url)
            defer { directory.close() }
            guard unlinkat(directory.rawValue, url.lastPathComponent, 0) == 0 else {
                throw SystemError("unlink")
            }
        }

        /// Opens the directory of the log at `url`. A link with the name of a directory that maw
        /// makes is refused; the log directory itself may otherwise be one.
        private static func directory(of url: URL) throws(SystemError) -> OwnedDescriptor {
            let directory = url.deletingLastPathComponent()
            let isMade = [MawPaths.installLogDirectoryName, MawPaths.exportLogDirectoryName]
                .contains(directory.lastPathComponent)
            // `URL.path` has no slash at its end, with which a link would be followed.
            let descriptor = Darwin.open(
                directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (isMade ? O_NOFOLLOW : 0))
            guard descriptor >= 0 else { throw SystemError("open \(directory.lastPathComponent)") }
            return OwnedDescriptor(descriptor)
        }

        /// Opens the file at its end, and creates it and its directory if needed. Whoever can
        /// write in the log directory can put something else there: a link or a pipe in place of
        /// the file goes, so that none is followed or waited for. In place of a folder, which
        /// stays, the log counts as full, so that each output tries again. `isNew` also removes
        /// a file, which an interrupted rotation has left.
        private static func open(_ url: URL, isNew: Bool = false) throws(MawError)
            -> (handle: FileHandle, size: UInt64, directory: OwnedDescriptor)
        {
            let name = url.lastPathComponent
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let directory = try directory(of: url)
                var status = stat()
                if fstatat(directory.rawValue, name, &status, AT_SYMLINK_NOFOLLOW) == 0,
                    isNew || status.st_mode & S_IFMT != S_IFREG
                {
                    unlinkat(directory.rawValue, name, 0)
                }
                let descriptor = openat(
                    directory.rawValue, name,
                    O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o644)
                if descriptor < 0, errno == EISDIR, !isNew { return (.nullDevice, .max, directory) }
                guard descriptor >= 0 else { throw SystemError("open") }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                return (handle, try handle.seekToEnd(), directory)
            } catch {
                let reason = (error as? SystemError)?.description ?? error.localizedDescription
                throw .consoleLogFailed(path: url.path(percentEncoded: false), reason: reason)
            }
        }

        private func failure(_ error: any Error) -> MawError {
            .consoleLogFailed(
                path: url.path(percentEncoded: false), reason: error.localizedDescription)
        }
    }

    /// Splits a byte stream into lines. A line ends at "\n"; a trailing "\r" is removed. A
    /// partial line longer than `maximumLineLength` is emitted in pieces, so that the pending
    /// buffer stays bounded.
    struct LineSplitter {
        let maximumLineLength: Int
        private var pending: [UInt8] = []

        init(maximumLineLength: Int) {
            self.maximumLineLength = maximumLineLength
        }

        mutating func append(_ bytes: some Sequence<UInt8>) -> [String] {
            var lines: [String] = []
            for byte in bytes {
                if byte == UInt8(ascii: "\n") {
                    lines.append(Self.line(from: pending))
                    pending.removeAll(keepingCapacity: true)
                } else {
                    pending.append(byte)
                    if pending.count >= maximumLineLength {
                        lines.append(Self.line(from: pending))
                        pending.removeAll(keepingCapacity: true)
                    }
                }
            }
            return lines
        }

        /// The final, unterminated line, if any.
        mutating func finish() -> String? {
            defer { pending.removeAll() }
            return pending.isEmpty ? nil : Self.line(from: pending)
        }

        private static func line(from bytes: [UInt8]) -> String {
            let trimmed = bytes.last == UInt8(ascii: "\r") ? bytes.dropLast() : bytes[...]
            return String(decoding: trimmed, as: UTF8.self)
        }
    }

    extension Pipe {
        /// A pipe whose two descriptors are closed on exec, so that no program the process
        /// starts inherits them. Foundation's `Pipe` leaves the flag clear. macOS has no
        /// `pipe2`, so the flag is set just after the pipe is created; the daemon's own
        /// `posix_spawn` calls also pass `POSIX_SPAWN_CLOEXEC_DEFAULT`.
        public static func closedOnExec() -> Pipe {
            let pipe = Pipe()
            for descriptor in [
                pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor,
            ] {
                _ = fcntl(descriptor, F_SETFD, fcntl(descriptor, F_GETFD) | FD_CLOEXEC)
            }
            return pipe
        }
    }
#endif
