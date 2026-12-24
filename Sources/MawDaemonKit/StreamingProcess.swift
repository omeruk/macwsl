#if os(macOS)
    import Darwin
    import Foundation
    import MawProtocol
    import os

    /// Runs a program on the Mac and hands its standard output to a consumer in chunks.
    ///
    /// It uses `posix_spawn` rather than Foundation's `Process`: the parent keeps no copy of
    /// the output pipe's write end, so that reading ends at end-of-file when the program exits;
    /// the child gets only its three standard descriptors (`POSIX_SPAWN_CLOEXEC_DEFAULT`), so
    /// that it cannot inherit the daemon's connections; and it starts with default signal
    /// dispositions.
    enum StreamingProcess {
        struct Outcome: Equatable {
            /// The exit status, or 128 plus the signal that ended it.
            var status: Int32
            /// The end of what it wrote to standard error, from a whole character on: at most
            /// `ArchiveText.outputLimit` bytes, with U+FFFD for each that is not UTF-8.
            var errors: String
            /// Whether `errors` is all that it wrote, unchanged but for the blanks around it.
            var errorsAreWhole = true
        }

        /// Runs `path` with `arguments` and calls `consume` with each chunk of its standard
        /// output. If `consume` returns false, the program is terminated and the rest of its
        /// output discarded. Blocks until the program has exited; call it on a thread of its
        /// own.
        ///
        /// Its standard input is `input`, which this closes as soon as the program has started,
        /// so that the program is its only reader, or `/dev/null` without one. `stopper` ends
        /// the program from another thread, also while it waits for its input.
        static func run(
            _ path: String, _ arguments: [String], input: OwnedDescriptor? = nil,
            stopper: Stopper? = nil, consume: (Data) -> Bool
        ) throws -> Outcome {
            defer { input?.close() }
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let (reader, writer) = (fds[0], fds[1])
            _ = fcntl(reader, F_SETFD, FD_CLOEXEC)
            _ = fcntl(writer, F_SETFD, FD_CLOEXEC)
            let errorFile = FileManager.default.temporaryDirectory.appending(
                path: "maw-\(UUID().uuidString).stderr")
            defer { try? FileManager.default.removeItem(at: errorFile) }

            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            if let input {
                posix_spawn_file_actions_adddup2(&actions, input.rawValue, STDIN_FILENO)
            } else {
                posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            }
            posix_spawn_file_actions_adddup2(&actions, writer, STDOUT_FILENO)
            posix_spawn_file_actions_addopen(
                &actions, STDERR_FILENO, errorFile.path(percentEncoded: false),
                O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            // Default signal dispositions and an empty mask: the daemon ignores SIGPIPE, and
            // the child must still end when its reader goes away.
            var everySignal = sigset_t()
            sigfillset(&everySignal)
            var noSignal = sigset_t()
            sigemptyset(&noSignal)
            posix_spawnattr_setsigdefault(&attributes, &everySignal)
            posix_spawnattr_setsigmask(&attributes, &noSignal)
            posix_spawnattr_setflags(
                &attributes,
                Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

            let argv = ([path] + arguments).map { strdup($0) } + [nil]
            defer {
                for argument in argv {
                    free(argument)
                }
            }
            var pid: pid_t = 0
            let spawned = posix_spawn(&pid, path, &actions, &attributes, argv, environ)
            close(writer)
            input?.close()
            if spawned == 0, let stopper, !stopper.started(pid) {
                kill(pid, SIGTERM)
            }
            guard spawned == 0 else {
                close(reader)
                throw POSIXError(.init(rawValue: spawned) ?? .EIO)
            }

            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            var consuming = true
            while true {
                let count = read(reader, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                if consuming, !consume(Data(buffer[..<count])) {
                    consuming = false
                    kill(pid, SIGTERM)
                }
            }
            close(reader)

            // From here on a stop does not signal the process ID, which the program gives up
            // when it is reaped.
            stopper?.finished()
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            let exitStatus = status & 0x7F == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
            let (errors, areWhole) = Self.end(of: errorFile)
            return Outcome(status: exitStatus, errors: errors, errorsAreWhole: areWhole)
        }

        /// The end of the text in `file`, and whether it is all of it (`Outcome`).
        private static func end(of file: URL) -> (text: String, isWhole: Bool) {
            let limit = ArchiveText.outputLimit
            guard let handle = try? FileHandle(forReadingFrom: file),
                let size = try? handle.seekToEnd()
            else { return ("", false) }
            defer { try? handle.close() }
            let isCut = size > limit
            try? handle.seek(toOffset: isCut ? size - UInt64(limit) : 0)
            var bytes = (try? handle.read(upToCount: limit)) ?? Data()
            if isCut { bytes = Data(bytes.drop { $0 & 0xC0 == 0x80 }) }
            var text = String(decoding: bytes, as: UTF8.self)
            let isWhole = !isCut && text.utf8.elementsEqual(bytes)
            // What is left of the first character may follow the rest of it, as an accent does.
            if isCut { text = String(text.dropFirst()) }
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), isWhole)
        }
    }

    extension StreamingProcess {
        /// Why `program` failed, with what it wrote to its standard error as `ArchiveText`, or
        /// `nil` if it succeeded.
        static func failure(of program: String, _ result: Result<Outcome, any Error>) -> String? {
            switch result {
            case .failure(let error):
                "\(program) cannot start: \(error.localizedDescription)"
            case .success(let outcome) where outcome.status != 0:
                "\(program) exited with status \(outcome.status): "
                    + ArchiveText.output(outcome.errors)
            case .success:
                nil
            }
        }

        /// Ends a program that `run` started, from any thread: a cancellation calls `stop()`,
        /// which sends SIGTERM if the program runs, or makes `run` send it as soon as the
        /// program has started.
        final class Stopper: Sendable {
            private struct State {
                var processID: pid_t?
                var isStopped = false
                var isFinished = false
            }

            private let state = OSAllocatedUnfairLock(initialState: State())

            init() {}

            func stop() {
                let processID = state.withLock { state -> pid_t? in
                    state.isStopped = true
                    return state.isFinished ? nil : state.processID
                }
                if let processID {
                    kill(processID, SIGTERM)
                }
            }

            var isStopped: Bool {
                state.withLock { $0.isStopped }
            }

            /// Records the program's process ID. Returns false if `stop()` came first.
            func started(_ processID: pid_t) -> Bool {
                state.withLock { state in
                    state.processID = processID
                    return !state.isStopped
                }
            }

            /// The program's output has ended, and it is about to be reaped.
            func finished() {
                state.withLock { $0.isFinished = true }
            }
        }
    }
#endif
