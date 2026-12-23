#if os(macOS)
    import Darwin
    import Foundation
    import MawCore
    import MawProtocol
    import os

    /// `mawd.log`, which launchd opens as the daemon's standard output and error. Each line goes
    /// to standard error. A file that has reached the limit becomes `mawd.log.1` first, in place
    /// of an older one, and a new file begins: launchd opens the file only when it starts the
    /// daemon, so the daemon renames it itself (docs/daemon.md, "Log files").
    public final class DaemonLogFile: Sendable {
        private struct Reported {
            var rotation = false
            var line = false
        }

        private let file: URL
        private let sizeLimit: UInt64
        private let standardOutput: Int32
        private let standardError: Int32
        private let openNew: @Sendable (_ path: String, _ mode: mode_t) -> Int32
        private let report: @Sendable (String) -> Void
        /// The kinds of failure that have been reported. The lock covers the check, the rename,
        /// and the write of a line, so that no line is lost, split, or out of order.
        private let reported = OSAllocatedUnfairLock(initialState: Reported())

        /// The log of the daemon whose log directory is `logDirectory`, begun anew at once if it
        /// has reached the limit.
        public convenience init(in logDirectory: URL) {
            self.init(
                in: logDirectory, sizeLimit: MawPaths.logSizeLimit, standardOutput: STDOUT_FILENO,
                standardError: STDERR_FILENO)
        }

        static let openForAppending: @Sendable (_ path: String, _ mode: mode_t) -> Int32 = {
            open($0, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, $1)
        }

        /// `openNew` opens the new file, and `report` tells the unified log of a failure.
        init(
            in logDirectory: URL, sizeLimit: UInt64, standardOutput: Int32, standardError: Int32,
            openNew: @escaping @Sendable (_ path: String, _ mode: mode_t) -> Int32 =
                DaemonLogFile.openForAppending,
            report: @escaping @Sendable (String) -> Void = {
                Logger.daemon.error("\($0, privacy: .public)")
            }
        ) {
            file = MawPaths.daemonLogFile(in: logDirectory)
            self.sizeLimit = sizeLimit
            self.standardOutput = standardOutput
            self.standardError = standardError
            self.openNew = openNew
            self.report = report
            reported.withLock { rotateIfFull(&$0) }
        }

        /// Writes `line`, for `DaemonLog`. A line that cannot be written is dropped; the unified
        /// log has it as well.
        public func write(_ line: String) {
            reported.withLock { reported in
                rotateIfFull(&reported)
                do {
                    try writeAll(line.utf8, to: standardError)
                } catch {
                    if !reported.line { report("a line cannot be written to mawd.log: \(error)") }
                    reported.line = true
                }
            }
        }

        /// Begins a new file if this one is full and is `mawd.log` of the log directory, by
        /// device and inode, so never a terminal, a pipe, or another file. If that fails, the
        /// full file keeps its name, and the next line tries again.
        private func rotateIfFull(_ reported: inout Reported) {
            let path = file.path(percentEncoded: false)
            let older = MawPaths.olderLogFile(of: file).path(percentEncoded: false)
            var current = stat()
            var named = stat()
            guard fstat(standardError, &current) == 0,
                UInt64(clamping: current.st_size) >= sizeLimit, lstat(path, &named) == 0,
                named.st_dev == current.st_dev, named.st_ino == current.st_ino
            else { return }
            var failure: SystemError?
            if rename(path, older) != 0 {
                failure = SystemError("rename")
            } else if let problem = begin(path, mode: current.st_mode & 0o7777) {
                failure = problem
                _ = rename(older, path)
            }
            guard let failure else { return }
            if !reported.rotation { report("mawd.log cannot begin a new file: \(failure)") }
            reported.rotation = true
        }

        /// Opens the new file at `path`, and puts it in place of standard output and error.
        private func begin(_ path: String, mode: mode_t) -> SystemError? {
            let new = openNew(path, mode)
            guard new >= 0 else { return SystemError("open") }
            defer { close(new) }
            // `open` leaves out what the process's umask forbids.
            _ = fchmod(new, mode)
            guard dup2(new, standardError) >= 0 else { return SystemError("dup2") }
            _ = dup2(new, standardOutput)
            return nil
        }
    }
#endif
