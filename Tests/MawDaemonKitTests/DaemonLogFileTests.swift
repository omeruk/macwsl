import CMawSystem
import Darwin
import Foundation
import Testing
import os

@testable import MawDaemonKit

/// `mawd.log` and its one older file, with a small limit, in a directory of the test's own and
/// on descriptors of its own in place of the process's standard output and error.
@Suite struct DaemonLogFileTests {
    /// A log directory whose `mawd.log` holds `text` and is open for appending as standard
    /// output and as standard error, as launchd opens it.
    final class LogDirectory {
        let url: URL
        let log: URL
        let older: URL
        let standardOutput: Int32
        let standardError: Int32
        let reports = OSAllocatedUnfairLock(initialState: [String]())

        init(_ text: String = "") throws {
            url = FileManager.default.temporaryDirectory.appending(
                path: "maw-log-\(UUID().uuidString)", directoryHint: .isDirectory)
            log = url.appending(path: "mawd.log")
            older = url.appending(path: "mawd.log.1")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: log)
            standardOutput = open(log.path, O_WRONLY | O_APPEND | O_CLOEXEC)
            standardError = open(log.path, O_WRONLY | O_APPEND | O_CLOEXEC)
            try #require(standardOutput >= 0 && standardError >= 0)
        }

        deinit {
            close(standardOutput)
            close(standardError)
            try? FileManager.default.removeItem(at: url)
        }

        func file(
            sizeLimit: UInt64, standardError: Int32? = nil,
            openNew: @escaping @Sendable (String, mode_t) -> Int32 =
                DaemonLogFile.openForAppending
        ) -> DaemonLogFile {
            DaemonLogFile(
                in: url, sizeLimit: sizeLimit, standardOutput: standardOutput,
                standardError: standardError ?? self.standardError, openNew: openNew,
                report: { [reports] message in reports.withLock { $0.append(message) } })
        }

        /// What the older file and the log hold, `nil` for a file that does not exist.
        var texts: [String?] {
            [older, log].map { try? String(contentsOf: $0, encoding: .utf8) }
        }

        /// The names of the directory's files.
        var names: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
        }

        /// Whether `descriptor` is the file that has the log's name, open for appending.
        func isLog(_ descriptor: Int32) -> Bool {
            var open = stat()
            var named = stat()
            return fstat(descriptor, &open) == 0 && lstat(log.path, &named) == 0
                && open.st_dev == named.st_dev && open.st_ino == named.st_ino
                && fcntl(descriptor, F_GETFL) & O_APPEND != 0
        }
    }

    /// The line that finds the log full is the first of the new file, which takes its place as
    /// standard output and as standard error. The full one replaces an older one, and nothing
    /// is left of a rotation that was interrupted.
    @Test func beginsANewFileWhenTheLogIsFull() throws {
        let directory = try LogDirectory()
        try Data("long ago\n".utf8).write(to: directory.older)
        try Data("left over\n".utf8).write(to: directory.url.appending(path: "mawd.log.new"))
        let file = directory.file(sizeLimit: 10)
        file.write("first\n")
        file.write("second\n")
        #expect(directory.texts == ["long ago\n", "first\nsecond\n"])
        file.write("third\n")
        #expect(directory.texts == ["first\nsecond\n", "third\n"])
        #expect(directory.names == ["mawd.log", "mawd.log.1"])
        #expect(directory.isLog(directory.standardOutput))
        #expect(directory.isLog(directory.standardError))
        #expect(directory.reports.withLock { $0 } == [])
    }

    /// A log that is full when the daemon starts becomes the older file before any line.
    @Test func beginsANewFileAtTheDaemonsStart() throws {
        let short = try LogDirectory("123456789")
        _ = short.file(sizeLimit: 10)
        #expect(short.texts == [nil, "123456789"])
        let full = try LogDirectory("1234567890")
        _ = full.file(sizeLimit: 10)
        #expect(full.texts == ["1234567890", ""])
    }

    /// Also a mode that the process's umask leaves out of a new file's.
    @Test(arguments: [0o600, 0o666] as [mode_t])
    func keepsTheModeOfTheLog(_ mode: mode_t) throws {
        let directory = try LogDirectory("1234567890")
        try #require(chmod(directory.log.path, mode) == 0)
        directory.file(sizeLimit: 10).write("a line\n")
        #expect(directory.texts == ["1234567890", "a line\n"])
        var status = stat()
        try #require(lstat(directory.log.path, &status) == 0)
        #expect(status.st_mode & 0o7777 == mode)
    }

    /// Ten writers at once, through many files. The step that opens a new file sets the older
    /// one of the time before aside, so that every line is counted: none is lost, split, or out
    /// of order.
    @Test func keepsEveryLineOfSeveralWriters() async throws {
        let directory = try LogDirectory()
        let fileCount = OSAllocatedUnfairLock(initialState: 0)
        let (older, aside) = (directory.older.path, directory.url.path)
        let file = directory.file(sizeLimit: 4096) { path, mode in
            let number = fileCount.withLock { count in
                defer { count += 1 }
                return count
            }
            _ = rename(older, "\(aside)/\(number)")
            return DaemonLogFile.openForAppending(path, mode)
        }
        @Sendable func line(_ writer: Int, _ number: Int) -> String {
            "writer \(writer) line \(number) " + String(repeating: "x", count: number % 50)
        }
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<10 {
                group.addTask {
                    for number in 0..<200 { file.write(line(writer, number) + "\n") }
                }
            }
        }
        let count = fileCount.withLock { $0 }
        #expect(count >= 16)
        var text = ""
        for name in (1..<max(count, 1)).map(String.init) + ["mawd.log.1", "mawd.log"] {
            let part = try String(contentsOfFile: "\(aside)/\(name)", encoding: .utf8)
            #expect(name == "mawd.log" || part.utf8.count >= 4096 && part.hasSuffix("\n"))
            text += part
        }
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.count == 2000)
        for writer in 0..<10 {
            #expect(
                lines.filter { $0.hasPrefix("writer \(writer) ") }
                    == (0..<200).map { line(writer, $0) })
        }
    }

    /// The standard error of a daemon that a person starts is a terminal, here a pipe, or a file
    /// of their choice: the lines go there, and the log directory stays as it is.
    @Test func leavesALogThatIsNotItsStandardError() throws {
        let directory = try LogDirectory("1234567890")
        let other = directory.url.appending(path: "other.log")
        try Data("1234567890".utf8).write(to: other)
        let descriptor = open(other.path, O_WRONLY | O_APPEND | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        directory.file(sizeLimit: 10, standardError: descriptor).write("a line\n")
        #expect(try String(contentsOf: other, encoding: .utf8) == "1234567890a line\n")

        var pipe: [Int32] = [-1, -1]
        try #require(maw_pipe(&pipe) == 0)
        defer { for end in pipe { close(end) } }
        let file = directory.file(sizeLimit: 1, standardError: pipe[1])
        file.write("a line\n")
        file.write("another\n")
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(pipe[0], &buffer, buffer.count)
        let received = String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
        #expect(received == "a line\nanother\n")
        #expect(directory.texts == [nil, "1234567890"])
        #expect(directory.reports.withLock { $0 } == [])
    }

    /// A folder has the older file's name: the full log goes on, one report says so, and a
    /// later line begins the new file once it can.
    @Test func goesOnWithTheFullLogWhenItCannotBeRenamed() throws {
        let directory = try LogDirectory("1234567890\n")
        try FileManager.default.createDirectory(
            at: directory.older, withIntermediateDirectories: false)
        let file = directory.file(sizeLimit: 10)
        file.write("first\n")
        file.write("second\n")
        #expect(directory.texts == [nil, "1234567890\nfirst\nsecond\n"])
        #expect(directory.names == ["mawd.log", "mawd.log.1"])
        #expect(
            directory.reports.withLock { $0 }
                == ["mawd.log cannot begin a new file: rename: Is a directory"])
        try FileManager.default.removeItem(at: directory.older)
        file.write("third\n")
        #expect(directory.texts == ["1234567890\nfirst\nsecond\n", "third\n"])
    }

    /// The new file is gone before it can take the log's name: the full log gets its name back.
    @Test func goesOnWithTheFullLogWhenTheNewOneCannotTakeItsName() throws {
        let directory = try LogDirectory("1234567890\n")
        let file = directory.file(sizeLimit: 10) { path, mode in
            defer { unlink(path) }
            return DaemonLogFile.openForAppending(path, mode)
        }
        file.write("first\n")
        #expect(directory.texts == [nil, "1234567890\nfirst\n"])
        #expect(directory.isLog(directory.standardError))
        #expect(
            directory.reports.withLock { $0 }
                == ["mawd.log cannot begin a new file: rename: No such file or directory"])
    }

    /// Whoever can write in the log directory can put a link in place of the new file. The
    /// daemon opens only a file that it creates.
    @Test func followsNoLinkInPlaceOfTheNewFile() throws {
        let directory = try LogDirectory("1234567890\n")
        let target = directory.url.appending(path: "target").path
        let file = directory.file(sizeLimit: 10) { path, mode in
            _ = symlink(target, path)
            return DaemonLogFile.openForAppending(path, mode)
        }
        file.write("first\n")
        #expect(directory.texts == [nil, "1234567890\nfirst\n"])
        #expect(!FileManager.default.fileExists(atPath: target))
        #expect(
            directory.reports.withLock { $0 }
                == ["mawd.log cannot begin a new file: open: File exists"])
    }

    /// No file can be opened, as without a free descriptor: the lines go on in the full log, and
    /// the older one stays.
    @Test func goesOnWithTheFullLogWhenNoNewOneCanBeOpened() throws {
        let directory = try LogDirectory("1234567890\n")
        try Data("long ago\n".utf8).write(to: directory.older)
        let file = directory.file(sizeLimit: 10) { _, _ in
            errno = EMFILE
            return -1
        }
        file.write("first\n")
        file.write("second\n")
        #expect(directory.texts == ["long ago\n", "1234567890\nfirst\nsecond\n"])
        #expect(directory.isLog(directory.standardError))
        #expect(
            directory.reports.withLock { $0 }
                == ["mawd.log cannot begin a new file: open: Too many open files"])
    }

    /// A line that cannot be written, as on a full disk, is dropped, and one report says so.
    @Test func dropsALineThatCannotBeWritten() throws {
        let directory = try LogDirectory()
        let descriptor = open("/dev/null", O_RDONLY | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let file = directory.file(sizeLimit: 10, standardError: descriptor)
        file.write("first\n")
        file.write("second\n")
        #expect(
            directory.reports.withLock { $0 }
                == ["a line cannot be written to mawd.log: write: Bad file descriptor"])
    }
}
