import Foundation
import MawCore
import Testing
import os

@testable import MawVirtualization

/// Every line of `lines`, once the stream ends.
private func collect(_ lines: AsyncStream<String>) async -> [String] {
    var collected: [String] = []
    for await line in lines {
        collected.append(line)
    }
    return collected
}

@Suite struct ConsoleTests {
    private func contents(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    // MARK: Back-pressure policy

    @Test func boundsTheLineStreamButLogsEveryLine() async throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let console = try Console(logURL: log, lineBufferLimit: 3)
        console.start()

        // No consumer reads `lines` while the guest writes 10 lines.
        for number in 1...10 {
            console.ingest(Data("line \(number)\n".utf8))
        }
        console.closeGuestSide()
        await console.waitUntilDrained()

        // The stream kept only the 3 newest lines; the log has all 10.
        #expect(await collect(console.lines) == ["line 8", "line 9", "line 10"])
        #expect(contents(log) == (1...10).map { "line \($0)\n" }.joined())
    }

    @Test func copiesOutputToTheOutputHandle() async throws {
        let directory = try TemporaryDirectory()
        let output = Pipe()
        let console = try Console(
            logURL: directory.file("test-console.log"), output: output.fileHandleForWriting)
        console.start()
        console.ingest(Data("hello\r\nworld".utf8))
        console.closeGuestSide()
        await console.waitUntilDrained()
        try output.fileHandleForWriting.close()

        #expect(output.fileHandleForReading.readDataToEndOfFile() == Data("hello\r\nworld".utf8))
        #expect(await collect(console.lines) == ["hello", "world"])
    }

    @Test func forwardsInputToTheGuest() async throws {
        let directory = try TemporaryDirectory()
        let input = Pipe()
        let console = try Console(
            logURL: directory.file("test-console.log"), input: input.fileHandleForReading)
        console.start()
        try input.fileHandleForWriting.write(contentsOf: Data("uname -a\n".utf8))
        try input.fileHandleForWriting.close()

        let received = console.toGuest.fileHandleForReading.readData(ofLength: 9)
        #expect(received == Data("uname -a\n".utf8))
        console.closeGuestSide()
    }

    /// The guest's console carries its boot messages and anything written to /dev/console; no
    /// program that the daemon starts may inherit either pipe.
    @Test func closesItsPipesOnExec() throws {
        let directory = try TemporaryDirectory()
        let console = try Console(logURL: directory.file("test-console.log"))
        for handle in [
            console.fromGuest.fileHandleForReading, console.fromGuest.fileHandleForWriting,
            console.toGuest.fileHandleForReading, console.toGuest.fileHandleForWriting,
        ] {
            #expect(fcntl(handle.fileDescriptor, F_GETFD) & FD_CLOEXEC != 0)
        }
        console.closeGuestSide()
    }

    // MARK: Log file

    @Test func appendsToAnExistingLogAndMarksHostNotes() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        try Data("earlier boot\n".utf8).write(to: log)

        let console = try Console(logURL: log)
        console.note("starting")
        console.closeGuestSide()

        let lines = contents(log).split(separator: "\n")
        #expect(lines.first == "earlier boot")
        #expect(lines.last?.hasPrefix("[mawd] ") == true)
        #expect(lines.last?.hasSuffix(" starting") == true)
    }

    @Test func startsANoteOnANewLine() async throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let console = try Console(logURL: log)
        console.start()
        console.ingest(Data("~ # ".utf8))
        console.closeGuestSide()
        await console.waitUntilDrained()
        console.note("shutdown: forced")

        #expect(contents(log).hasPrefix("~ # \n[mawd] "))
    }

    @Test func rotatesALogThatIsAlreadyTooLarge() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        try Data(repeating: UInt8(ascii: "a"), count: 150).write(to: log)

        let console = try Console(logURL: log, rotationSize: 100)
        console.note("new boot")
        console.closeGuestSide()

        #expect(
            contents(directory.file("test-console.log.1")) == String(repeating: "a", count: 150))
        #expect(contents(log).contains("new boot"))
        #expect(!contents(log).contains("aaa"))
    }

    @Test func rotatesOnceWhileWriting() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let console = try Console(logURL: log, rotationSize: 100)
        console.note(String(repeating: "x", count: 120))
        console.note("second")
        console.note(String(repeating: "y", count: 120))
        console.note("fourth")
        console.closeGuestSide()

        // Only one previous log is kept.
        #expect(contents(directory.file("test-console.log.1")).contains("yyyy"))
        #expect(contents(log).contains("fourth"))
        #expect(
            !FileManager.default.fileExists(
                atPath: directory.file("test-console.log.2").path(percentEncoded: false)))
    }

    /// Someone has deleted the log while its machine runs: the older one stays, and the next
    /// output begins a new log.
    @Test func keepsTheOlderLogWhenTheLogIsGone() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let older = directory.file("test-console.log.1")
        try Data("long ago\n".utf8).write(to: older)
        let console = try Console(logURL: log, rotationSize: 100)
        console.note(String(repeating: "x", count: 120))
        try FileManager.default.removeItem(at: log)
        console.note("second")
        console.closeGuestSide()

        #expect(contents(older) == "long ago\n")
        #expect(contents(log).contains("second"))
    }

    /// What someone puts in place of a running machine's log does not become the older log, but
    /// makes way for the new one.
    @Test(arguments: ["link", "pipe", "file"])
    func keepsTheOlderLogWhenSomethingElseHasItsName(_ other: String) throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let older = directory.file("test-console.log.1")
        let target = directory.file("target")
        try Data("long ago\n".utf8).write(to: older)
        try Data("of someone else\n".utf8).write(to: target)
        let console = try Console(logURL: log, rotationSize: 100)
        console.note(String(repeating: "x", count: 120))
        try FileManager.default.removeItem(at: log)
        switch other {
        case "link":
            try FileManager.default.createSymbolicLink(at: log, withDestinationURL: target)
        case "pipe": try #require(mkfifo(log.path(percentEncoded: false), 0o600) == 0)
        default: try Data("of someone else\n".utf8).write(to: log)
        }
        console.note("second")
        console.closeGuestSide()

        // A pipe with the older log's name would hold the test that reads it.
        let kind = try FileManager.default.attributesOfItem(
            atPath: older.path(percentEncoded: false))[.type]
        try #require(kind as? FileAttributeType == .typeRegular)
        #expect(contents(older) == "long ago\n")
        #expect(contents(target) == "of someone else\n")
        #expect(contents(log).hasSuffix("second\n"))
    }

    /// The same for a link that leads to the log itself, which someone has moved away.
    @Test func keepsTheOlderLogWhenALinkLeadsToTheMovedLog() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let older = directory.file("test-console.log.1")
        let moved = directory.file("moved.log")
        try Data("long ago\n".utf8).write(to: older)
        let console = try Console(logURL: log, rotationSize: 100)
        console.note(String(repeating: "x", count: 120))
        try FileManager.default.moveItem(at: log, to: moved)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: moved)
        console.note("second")
        console.closeGuestSide()

        #expect(contents(older) == "long ago\n")
        #expect(contents(moved).contains("xxxx") && !contents(moved).contains("second"))
        #expect(contents(log).hasSuffix("second\n"))
    }

    /// A folder cannot make way: nothing is logged until it is gone. It does not become the
    /// older log either, which no later log could replace.
    @Test func leavesAFolderWithTheNameOfTheLog() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let older = directory.file("test-console.log.1")
        let console = try Console(logURL: log, rotationSize: 100)
        console.note(String(repeating: "x", count: 120))
        try FileManager.default.removeItem(at: log)
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
        console.note("second")
        #expect(!FileManager.default.fileExists(atPath: older.path(percentEncoded: false)))
        try FileManager.default.removeItem(at: log)
        console.note("third")
        console.closeGuestSide()
        #expect(contents(log).hasSuffix("third\n"))
    }

    /// The same when a machine starts: it starts, and logs nothing until the folder is gone.
    @Test func startsWhenAFolderHasTheNameOfTheLog() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
        let console = try Console(logURL: log)
        console.note("first")
        let names = try FileManager.default.contentsOfDirectory(
            atPath: log.deletingLastPathComponent().path(percentEncoded: false))
        #expect(names == ["test-console.log"])
        try FileManager.default.removeItem(at: log)
        console.note("second")
        console.closeGuestSide()
        #expect(contents(log).hasPrefix("[mawd] ") && contents(log).hasSuffix("second\n"))
    }

    /// A folder has the name of the new file, or of the older one: what is there stays, nothing
    /// is added, and the first output after the folder is gone begins the new log.
    @Test(arguments: ["test-console.log.new", "test-console.log.1"])
    func keepsTheLogsWhenNoNewOneCanBegin(_ folder: String) throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let older = directory.file("test-console.log.1")
        let blocker = directory.file(folder)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        if blocker != older { try Data("long ago\n".utf8).write(to: older) }
        let console = try Console(logURL: log, rotationSize: 100)
        console.note(String(repeating: "x", count: 120))
        console.note("second")
        #expect(contents(log).contains("xxxx") && !contents(log).contains("second"))
        #expect(blocker == older || contents(older) == "long ago\n")
        let names = try FileManager.default.contentsOfDirectory(
            atPath: log.deletingLastPathComponent().path(percentEncoded: false))
        #expect(Set(names) == Set([log, older, blocker].map(\.lastPathComponent)))
        try FileManager.default.removeItem(at: blocker)
        console.note("third")
        console.closeGuestSide()
        #expect(contents(older).contains("xxxx"))
        #expect(contents(log).contains("third") && !contents(log).contains("xxxx"))
    }

    /// The same when a machine starts with a full log: it starts, and the log stays as it is
    /// until the folder is gone.
    @Test(arguments: ["test-console.log.new", "test-console.log.1"])
    func startsWithAFullLogWhenNoNewOneCanBegin(_ folder: String) throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let blocker = directory.file(folder)
        let full = String(repeating: "x", count: 120)
        try Data(full.utf8).write(to: log)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        let console = try Console(logURL: log, rotationSize: 100)
        console.note("first")
        #expect(contents(log) == full)
        try FileManager.default.removeItem(at: blocker)
        console.note("second")
        console.closeGuestSide()
        #expect(contents(directory.file("test-console.log.1")) == full)
        #expect(contents(log).contains("second"))
    }

    /// The new log does not begin with what an interrupted rotation has left.
    @Test func beginsAnewAfterAnInterruptedRotation() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        try Data(repeating: UInt8(ascii: "x"), count: 120).write(to: log)
        try Data("left behind\n".utf8).write(to: directory.file("test-console.log.new"))
        try Console(logURL: log, rotationSize: 100).note("first")
        #expect(contents(log).hasPrefix("[mawd] ") && contents(log).hasSuffix("first\n"))
    }

    /// Whoever can write in the log directory can put a link in place of a log, or of the new
    /// file of a rotation. A console writes through neither, and the older log stays.
    @Test func writesThroughNoLink() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let older = directory.file("test-console.log.1")
        let target = directory.file("target")
        try Data("of someone else\n".utf8).write(to: target)
        try Data("long ago\n".utf8).write(to: older)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: target)
        let console = try Console(logURL: log, rotationSize: 100)
        #expect(contents(older) == "long ago\n")
        try FileManager.default.createSymbolicLink(
            at: directory.file("test-console.log.new"), withDestinationURL: target)
        console.note(String(repeating: "x", count: 120))
        console.note("second")
        console.closeGuestSide()

        #expect(contents(target) == "of someone else\n")
        #expect(contents(older).contains("xxxx"))
        #expect(contents(log).contains("second"))
    }

    /// A named pipe in place of a log would hold the machine's start until someone reads it.
    /// This one has a reader, so that the test itself never waits.
    @Test func putsALogInPlaceOfAPipe() throws {
        let directory = try TemporaryDirectory()
        let log = directory.file("test-console.log")
        let path = log.path(percentEncoded: false)
        try #require(mkfifo(path, 0o600) == 0)
        let reader = open(path, O_RDONLY | O_NONBLOCK)
        defer { close(reader) }
        let console = try Console(logURL: log)
        console.note("first")
        console.closeGuestSide()
        #expect(contents(log).contains("first"))
    }

    /// A link in place of a directory that maw makes in the log directory leads no log away. The
    /// error names the directory, since the log's own name is not at fault.
    @Test(arguments: [MawPaths.installLogDirectoryName, MawPaths.exportLogDirectoryName])
    func writesIntoNoLinkedDirectory(_ name: String) throws {
        let directory = try TemporaryDirectory()
        let elsewhere = directory.file("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            at: directory.file(name), withDestinationURL: elsewhere)
        let log = directory.file(name).appending(path: "test-console.log")
        let reason = try #require(refusal(of: log))
        #expect(reason.hasPrefix("open \(name): "), "\(reason)")
        let written = try FileManager.default.contentsOfDirectory(
            atPath: elsewhere.path(percentEncoded: false))
        #expect(written.isEmpty)
    }

    /// The same while a machine runs: nothing behind the link is written or deleted.
    @Test func touchesNothingBehindALinkThatReplacesTheDirectory() throws {
        let directory = try TemporaryDirectory()
        let install = directory.file(MawPaths.installLogDirectoryName)
        let console = try Console(
            logURL: install.appending(path: "test-console.log"), rotationSize: 100)
        console.note(String(repeating: "x", count: 120))
        let elsewhere = directory.file("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let foreign = elsewhere.appending(path: "test-console.log.new")
        try Data("of someone else\n".utf8).write(to: foreign)
        try FileManager.default.removeItem(at: install)
        try FileManager.default.createSymbolicLink(at: install, withDestinationURL: elsewhere)
        console.note("second")
        console.closeGuestSide()

        #expect(contents(foreign) == "of someone else\n")
        let names = try FileManager.default.contentsOfDirectory(
            atPath: elsewhere.path(percentEncoded: false))
        #expect(names == ["test-console.log.new"])
    }

    /// The same at every moment of a rotation, while a link and the directory keep changing
    /// places: the rotation ends in the directory in which it began, also if it fails, as
    /// here through a folder with the older log's name.
    @Test(arguments: [false, true]) func rotatesInTheDirectoryThatItOpened(fails: Bool) throws {
        let directory = try TemporaryDirectory()
        let install = directory.file(MawPaths.installLogDirectoryName)
        let elsewhere = directory.file("elsewhere")
        let link = directory.file("link")
        let blocker = install.appending(path: "test-console.log.1")
        for made in [install, elsewhere] + (fails ? [blocker] : []) {
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        }
        let foreign = ["test-console.log", "test-console.log.new"].map {
            elsewhere.appending(path: $0)
        }
        for file in foreign { try Data(file.lastPathComponent.utf8).write(to: file) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        let console = try Console(
            logURL: install.appending(path: "test-console.log"), rotationSize: 1)
        let isSwapping = OSAllocatedUnfairLock(initialState: true)
        let ended = DispatchSemaphore(value: 0)
        let (path, other) = (install.path, link.path)
        try #require(renamex_np(path, other, UInt32(RENAME_SWAP)) == 0)
        Thread {
            while isSwapping.withLock({ $0 }) { renamex_np(path, other, UInt32(RENAME_SWAP)) }
            ended.signal()
        }.start()
        for _ in 1...500 { console.note("one rotation") }
        isSwapping.withLock { $0 = false }
        #expect(ended.wait(timeout: .now() + 30) == .success)
        console.closeGuestSide()

        for file in foreign { #expect(contents(file) == file.lastPathComponent) }
        let names = try FileManager.default.contentsOfDirectory(
            atPath: elsewhere.path(percentEncoded: false))
        #expect(Set(names) == Set(foreign.map(\.lastPathComponent)))
    }

    /// The log directory itself may be a link: its owner may keep the logs elsewhere.
    @Test func writesIntoALinkedLogDirectory() throws {
        let directory = try TemporaryDirectory()
        let elsewhere = directory.file("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let logs = directory.file("logs")
        try FileManager.default.createSymbolicLink(at: logs, withDestinationURL: elsewhere)
        try Console(logURL: logs.appending(path: "test-console.log")).note("first")
        #expect(contents(elsewhere.appending(path: "test-console.log")).contains("first"))
    }

    /// In a directory from which nothing can be removed, a link or a pipe in place of a log is
    /// refused at once, and what the link leads to stays as it is.
    @Test func refusesWhatCannotBeRemoved() throws {
        let directory = try TemporaryDirectory()
        let target = directory.file("target")
        try Data("of someone else\n".utf8).write(to: target)
        let logs = directory.file("logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)
        let link = logs.appending(path: "link.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let pipe = logs.appending(path: "pipe.log")
        try #require(mkfifo(pipe.path(percentEncoded: false), 0o600) == 0)
        try #require(chmod(logs.path(percentEncoded: false), 0o500) == 0)
        defer { chmod(logs.path(percentEncoded: false), 0o700) }

        #expect(refusal(of: link) == "open: Too many levels of symbolic links")
        #expect(refusal(of: pipe) == "open: Device not configured")
        #expect(contents(target) == "of someone else\n")
    }

    /// Why `log` cannot be opened; `nil` if it was, or if the attempt waits, as for the reader
    /// of a pipe. The attempt is then given one, so that its thread ends.
    private func refusal(of log: URL) -> String? {
        let reason = OSAllocatedUnfairLock<String?>(initialState: nil)
        let ended = DispatchSemaphore(value: 0)
        Thread {
            do {
                _ = try Console(logURL: log)
            } catch MawError.consoleLogFailed(_, let failure) {
                reason.withLock { $0 = failure }
            } catch {}
            ended.signal()
        }.start()
        if ended.wait(timeout: .now() + 30) == .timedOut {
            close(open(log.path(percentEncoded: false), O_RDONLY | O_NONBLOCK))
        }
        return reason.withLock { $0 }
    }

    @Test func reportsALogThatCannotBeCreated() throws {
        let directory = try TemporaryDirectory()
        let blocker = directory.file("not-a-directory")
        try Data().write(to: blocker)
        let log = blocker.appending(path: "test-console.log")
        #expect {
            _ = try Console(logURL: log)
        } throws: { error in
            guard case MawError.consoleLogFailed(let path, _) = error else { return false }
            return path == log.path(percentEncoded: false)
        }
    }

    // MARK: Line splitting

    @Test func splitsLinesAcrossChunks() {
        var splitter = LineSplitter(maximumLineLength: 100)
        #expect(splitter.append(Array("hel".utf8)).isEmpty)
        #expect(splitter.append(Array("lo\r\nwor".utf8)) == ["hello"])
        #expect(splitter.append(Array("ld\n\n".utf8)) == ["world", ""])
        #expect(splitter.finish() == nil)
    }

    @Test func boundsALineWithoutANewline() {
        var splitter = LineSplitter(maximumLineLength: 8)
        #expect(splitter.append(Array("abcdefghij\n".utf8)) == ["abcdefgh", "ij"])
        #expect(splitter.append(Array("tail".utf8)).isEmpty)
        #expect(splitter.finish() == "tail")
    }

    @Test func decodesInvalidUTF8Lossily() {
        var splitter = LineSplitter(maximumLineLength: 100)
        #expect(splitter.append([0x61, 0xFF, 0x62, 0x0A]) == ["a\u{FFFD}b"])
    }
}

extension ConsoleTests {
    /// Tests that assert latency. A suite named `Latency` puts them in the latency group, which
    /// runs one test at a time and never beside a load generator (scripts/test-groups.sh).
    @Suite struct Latency {
        @Test func deliversEveryLineToAConsumerThatKeepsUp() async throws {
            let directory = try TemporaryDirectory()
            let console = try Console(
                logURL: directory.file("test-console.log"), lineBufferLimit: 3)
            let consumer = Task { await collect(console.lines) }
            console.start()

            for number in 1...10 {
                console.ingest(Data("line \(number)\n".utf8))
                // Give the consumer time to take each line before the next one arrives.
                try await Task.sleep(for: .milliseconds(20))
            }
            console.closeGuestSide()
            #expect(await consumer.value == (1...10).map { "line \($0)" })
        }
    }
}
