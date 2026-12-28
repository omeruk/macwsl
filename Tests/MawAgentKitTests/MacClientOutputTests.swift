import CMawSystem
import Foundation
import MawCore
import MawProtocol
import Testing

@testable import MawAgentKit

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Output that the client cannot write: a Mac program's output that is cut short is reported,
/// never taken for a success (docs/decisions/0025-mac-commands.md, "Correction of 2026-12-19").
/// In the `Load` suite: the client waits in blocking reads.
extension InteropServerTests.Load {
    /// What the host sends once the streams have passed.
    enum Answer: Sendable {
        case exited(MacExit)
        case refused(MacRefusal)
    }

    /// How a client ended, `nil` if it had not after `patience`, and what it wrote to its
    /// standard error.
    struct ClientRun {
        let ending: MacClient.Ending?
        let error: String
    }

    static let cat = MacStart(
        program: .named("cat"), arguments: ["cat"], workingDirectory: "/mnt/mac")
    static let paste = MacStart(
        program: .clipboard(.paste), arguments: ["pbpaste"], workingDirectory: "/mnt/mac")
    static let catInATerminal = MacStart(
        program: .named("cat"), arguments: ["cat"], workingDirectory: "/mnt/mac",
        terminal: MacTerminal(rows: 24, columns: 80, type: nil, standardError: true))

    /// A descriptor open for reading only, which a write fails on with `EBADF`.
    static func unwritable() throws -> Int32 {
        let descriptor = open("/dev/null", O_RDONLY | O_CLOEXEC)
        try #require(descriptor >= 0)
        return descriptor
    }

    /// The writing end of a pipe whose reader has gone. A program that another test starts holds
    /// a copy of the reading end until its `exec`, so this looks again until the copy has closed
    /// too, at most 10,000 times.
    static func pipeWithoutAReader() throws -> Int32 {
        var pipe: [Int32] = [-1, -1]
        try #require(maw_pipe(&pipe) == 0)
        close(pipe[0])
        var looks = 0
        while !MacClient.outputIsBroken(pipe[1]), looks < 10_000 {
            usleep(1_000)
            looks += 1
        }
        try #require(looks < 10_000, "the pipe still has a reader")
        return pipe[1]
    }

    /// Runs `MacClient.run` for `start` while the test plays the daemon: `text` and the end on
    /// each output stream (`cutsOutput`: no end; `abortsAfterTheOutput`: the daemon's abort after
    /// it), `errorText` and the end on standard error, the end on the input (`resetsInput`: a
    /// reset after `answer`), then `answer`. Without `input`, standard input is /dev/null;
    /// without `error`, standard error is a pipe that the test reads. The relay of
    /// `failsToStart` does not start, and the daemon sends nothing on it.
    static func runAgainstTheHost(
        _ start: MacStart, input given: Int32? = nil, output: Int32, error: Int32? = nil,
        answer: Answer, resetsInput: Bool = false, cutsOutput: Bool = false,
        abortsAfterTheOutput: Bool = false, text: String = "from the Mac",
        errorText: String? = nil, failsToStart: MacStream? = nil
    ) throws -> ClientRun {
        let fixture = try Self.fixture()
        let channel = try #require(fixture.channel)
        let input = given ?? open("/dev/null", O_RDONLY | O_CLOEXEC)
        try #require(input >= 0)
        var errorPipe: [Int32] = [-1, -1]
        if error == nil { try #require(maw_pipe(&errorPipe) == 0) }
        // Sendable: `ending` is read and written only under `lock`; the semaphore is safe to use
        // from any thread.
        final class Outcome: @unchecked Sendable {
            let lock = ConditionLock()
            var ending: MacClient.Ending?
            /// Signaled once `ending` is set.
            let ended = DispatchSemaphore(value: 0)
        }
        let outcome = Outcome()
        let streams = MacClient.Streams(input: input, output: output, error: error ?? errorPipe[1])
        let failing = failsToStart.flatMap { start.streams.firstIndex(of: $0) }
        // Sendable: `count` is read and written only under `lock`.
        final class Starts: @unchecked Sendable {
            let lock = ConditionLock()
            var count = 0
        }
        let starts = Starts()
        let host = fixture.host
        let startRelay: MacClient.StartRelay = { plain, stream, finished in
            host.closeCopies()
            let index = starts.lock.withLock {
                defer { starts.count += 1 }
                return starts.count
            }
            guard index == failing else { return MacClient.startRelay(plain, stream, finished) }
            // As `ByteRelay.start` when it cannot start a thread.
            plain.reader?.close()
            plain.writer?.close()
            stream.close()
            return nil
        }
        #expect(
            startDetachedThread {
                let ending = MacClient.run(
                    start, notices: [], socketPath: fixture.path, streams: streams,
                    handlesSignals: false, startRelay: startRelay)
                outcome.lock.withLock { outcome.ending = ending }
                outcome.ended.signal()
            })
        func waitForTheClient() -> MacClient.Ending? {
            let patience = DispatchTimeInterval.seconds(Int(Self.patience.components.seconds))
            _ = outcome.ended.wait(timeout: .now() + patience)
            return outcome.lock.withLock { outcome.ending }
        }
        var connections: [OwnedDescriptor] = []
        do {
            guard
                case .macStart(let request) = try channel.receiveControl(
                    until: .now + Self.patience, expecting: "macStart")
            else {
                Issue.record("expected macStart")
                return ClientRun(ending: nil, error: "")
            }
            let nonces = request.streams.map { _ in DialBackNonce.random() }
            channel.enqueue(.control(.macAccepted(id: request.id, nonces: nonces)))
            try channel.flush(until: .now + Self.patience)
            for _ in nonces {
                connections.append(try #require(fixture.host.takeDialed(), "no dial"))
            }
            if !request.program.isBuiltIn {
                channel.enqueue(.control(.macStarted(id: request.id)))
                try channel.flush(until: .now + Self.patience)
            }
            // The agent dials in the order of the nonces.
            for (stream, connection) in zip(request.streams, connections)
            where stream != failsToStart {
                switch stream {
                case .input:
                    if resetsInput { continue }
                    try writeAll(FramedStream.endFrame, to: connection.rawValue)
                case .output, .terminal:
                    // The daemon's abort after its end sends one zero byte, then shuts down.
                    let end = cutsOutput ? [] : FramedStream.endFrame
                    try writeAll(
                        Frame(type: .streamData, payload: Array(text.utf8)).encoded + end
                            + (abortsAfterTheOutput ? [0] : []), to: connection.rawValue)
                    if cutsOutput || abortsAfterTheOutput {
                        _ = shutdown(connection.rawValue, Int32(SHUT_WR))
                    }
                case .error:
                    let data =
                        errorText.map { Frame(type: .streamData, payload: Array($0.utf8)).encoded }
                        ?? []
                    try writeAll(data + FramedStream.endFrame, to: connection.rawValue)
                }
            }
            let deadline = ContinuousClock.now + Self.patience
            if case .refused = answer {
                // The daemon refuses only once the client's reset of the output has reached it.
                for (stream, connection) in zip(request.streams, connections)
                where stream == .output || stream == .terminal {
                    Self.awaitTheClient(on: connection.rawValue, toItsClose: true, until: deadline)
                }
            }
            switch answer {
            case .exited(let exit):
                channel.enqueue(.control(.macExited(id: request.id, exit: exit)))
            case .refused(let refusal):
                channel.enqueue(
                    .control(.macRefused(id: request.id, refusal: refusal, reason: nil)))
            }
            try channel.flush(until: .now + Self.patience)
            // The daemon closes a stream once it has the client's end on it, or the client's close.
            for (stream, connection) in zip(request.streams, connections)
            where !(resetsInput && stream == .input) {
                Self.awaitTheClient(on: connection.rawValue, toItsClose: false, until: deadline)
            }
            if resetsInput, let index = request.streams.firstIndex(of: .input) {
                connections[index].close()
            }
        } catch {
            Issue.record(error)
        }
        for connection in connections { connection.close() }
        let ending = waitForTheClient()
        var message: [UInt8] = []
        // A client still running may write later: its descriptors stay open until it has ended,
        // so that it never writes to a number that another test has reused.
        guard ending != nil else { return ClientRun(ending: nil, error: "") }
        if given == nil { close(input) }
        if error == nil {
            close(errorPipe[1])
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                var ready = pollfd(fd: errorPipe[0], events: Int16(POLLIN), revents: 0)
                guard poll(&ready, 1, 5_000) > 0 else { break }
                let count = read(errorPipe[0], &buffer, buffer.count)
                guard count > 0 else { break }
                message += buffer[..<count]
            }
            close(errorPipe[0])
        }
        return ClientRun(ending: ending, error: String(decoding: message, as: UTF8.self))
    }

    /// Reads what the client sends on `connection` after its dial-back nonce until its end, or
    /// with `toItsClose` until it closes the connection, and records an issue if neither comes
    /// before `deadline`.
    static func awaitTheClient(
        on connection: Int32, toItsClose: Bool, until deadline: ContinuousClock.Instant
    ) {
        var decoder = FramedStreamDecoder()
        var nonceLeft = Frame.dialBackNonce(DialBackNonce.random()).encoded.count
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var request = [pollfd(fd: connection, events: Int16(POLLIN), revents: 0)]
            guard (try? pollDescriptors(&request, timeout: pollTimeout(until: deadline))) ?? 0 > 0
            else {
                Issue.record("the client neither ended nor closed its stream in time")
                return
            }
            let count = read(connection, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return }
            if toItsClose { continue }
            let ended = buffer.withUnsafeBytes { bytes in
                let received = UnsafeRawBufferPointer(rebasing: bytes[..<count])
                var offset = min(nonceLeft, count)
                nonceLeft -= offset
                do {
                    while let event = try decoder.next(received, from: &offset) {
                        if event == .end { return true }
                    }
                } catch {
                    Issue.record("the client's stream: \(error)")
                    return true
                }
                return false
            }
            if ended { return }
        }
    }

    /// `mac /bin/echo hi > /dev/full`: output that cannot be written is reported on standard
    /// error, with status 255 when the program succeeded, and with the program's own status
    /// or signal when it failed itself. SIGPIPE after the cut, as for `yes | mac /bin/cat >
    /// /dev/full`, comes from the client's reset of the stream: the program did not fail.
    @Test(arguments: [
        (MacExit.code(0), MacClient.Ending.status(255)),
        (MacExit.code(3), MacClient.Ending.status(3)),
        (MacExit.signal(.term), MacClient.Ending.signal(.term)),
        (MacExit.signal(.pipe), MacClient.Ending.status(255)),
    ])
    func reportsOutputThatCouldNotBeWritten(exit: MacExit, ending: MacClient.Ending) throws {
        let output = try Self.unwritable()
        let run = try Self.runAgainstTheHost(Self.cat, output: output, answer: .exited(exit))
        #expect(run.ending == ending)
        #expect(run.error == "mac: standard output was cut short: Bad file descriptor\n")
        if run.ending != nil { close(output) }
    }

    /// `mac /bin/echo hi | { exec <&-; sleep 1; }`: when the reader has gone, the client ends
    /// by SIGPIPE and prints nothing, as a Linux program that writes to the pipe does.
    @Test func endsBySIGPIPEWhenItsReaderHasGone() throws {
        let output = try Self.pipeWithoutAReader()
        let run = try Self.runAgainstTheHost(Self.cat, output: output, answer: .exited(.code(0)))
        #expect(run.ending == .signal(.pipe))
        #expect(run.error == "")
        if run.ending != nil { close(output) }
    }

    /// `mac /bin/echo hi > /dev/full 2> /dev/full`: with neither stream writable, nothing can be
    /// reported, but the client still ends, within `patience`, with a status that is not 0.
    @Test func failsWhenNeitherOutputNorErrorCanBeWritten() throws {
        let output = try Self.unwritable()
        let error = try Self.unwritable()
        let run = try Self.runAgainstTheHost(
            Self.cat, output: output, error: error, answer: .exited(.code(0)),
            errorText: "error from the Mac")
        #expect(run.ending == .status(255))
        if run.ending != nil {
            close(output)
            close(error)
        }
    }

    /// Output whose connection ended before the daemon's end of it is reported as incomplete.
    @Test func reportsOutputThatEndedBeforeItsEnd() throws {
        let output = open("/dev/null", O_WRONLY | O_CLOEXEC)
        try #require(output >= 0)
        let run = try Self.runAgainstTheHost(
            Self.cat, output: output, answer: .exited(.code(0)), cutsOutput: true)
        #expect(run.ending == .status(255))
        #expect(
            run.error == "mac: standard output was cut short: not all of it arrived from the Mac\n")
        if run.ending != nil { close(output) }
    }

    /// A stream whose relay could not start counts as cut, never as complete: the client
    /// reports it and ends with 255, although the program succeeded (review of #61, C-5).
    @Test func countsAStreamWhoseRelayCouldNotStartAsCut() throws {
        let output = open("/dev/null", O_WRONLY | O_CLOEXEC)
        try #require(output >= 0)
        let run = try Self.runAgainstTheHost(
            Self.cat, output: output, answer: .exited(.code(0)), failsToStart: .output)
        #expect(run.ending == .status(255))
        #expect(run.error == "mac: standard output was cut short: it could not be relayed\n")
        if run.ending != nil { close(output) }
    }

    /// A write that failed names its cause, and so decides before an output that only ended
    /// early: standard error's reader has gone, and the client ends by SIGPIPE.
    @Test func prefersAFailedWriteToAnOutputThatEndedEarly() throws {
        let output = open("/dev/null", O_WRONLY | O_CLOEXEC)
        try #require(output >= 0)
        let error = try Self.pipeWithoutAReader()
        let run = try Self.runAgainstTheHost(
            Self.cat, output: output, error: error, answer: .exited(.code(0)),
            cutsOutput: true, errorText: "error from the Mac")
        #expect(run.ending == .signal(.pipe))
        if run.ending != nil {
            close(output)
            close(error)
        }
    }

    /// In terminal mode the stream also carries the keys typed. The daemon's abort after the
    /// output's end, as once for keys that reached a terminal that its program had closed,
    /// takes nothing of the output away: the client ends with the program's status.
    @Test func takesAnAbortAfterTheTerminalsOutputForNoFailure() throws {
        // A terminal's input that has not ended, so that the client's end comes only after
        // `macExited`, as at a terminal.
        var keys: [Int32] = [-1, -1]
        try #require(maw_pipe(&keys) == 0)
        var pipe: [Int32] = [-1, -1]
        try #require(maw_pipe(&pipe) == 0)
        let run = try Self.runAgainstTheHost(
            Self.catInATerminal, input: keys[0], output: pipe[1], answer: .exited(.code(0)),
            abortsAfterTheOutput: true)
        #expect(run.ending == .status(0))
        #expect(run.error == "")
        guard run.ending != nil else { return }
        for descriptor in [keys[0], keys[1], pipe[1]] { close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = read(pipe[0], &buffer, buffer.count)
        #expect(String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self) == "from the Mac")
        close(pipe[0])
    }

    /// The daemon resets the input of a program that has gone, as for `yes | mac /usr/bin/true`:
    /// that is no output cut short, and the client ends with the program's status.
    @Test func takesAnInputThatTheHostResetsForNoFailure() throws {
        var pipe: [Int32] = [-1, -1]
        try #require(maw_pipe(&pipe) == 0)
        let run = try Self.runAgainstTheHost(
            Self.cat, output: pipe[1], answer: .exited(.code(0)), resetsInput: true)
        #expect(run.ending == .status(0))
        #expect(run.error == "")
        guard run.ending != nil else { return }
        close(pipe[1])
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = read(pipe[0], &buffer, buffer.count)
        #expect(String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self) == "from the Mac")
        close(pipe[0])
    }

    /// `pbpaste > /dev/full`: the daemon reports the paste done once it has sent the text, or,
    /// for text larger than the connection holds, unreachable once the client's reset reaches
    /// it. Either way the client names what failed, with status 1.
    @Test(arguments: [Answer.exited(.code(0)), Answer.refused(.unreachable)])
    func pasteReportsTextThatCouldNotBeWritten(_ answer: Answer) throws {
        let output = try Self.unwritable()
        let run = try Self.runAgainstTheHost(Self.paste, output: output, answer: answer)
        #expect(run.ending == .status(1))
        #expect(run.error == "pbpaste: standard output was cut short: Bad file descriptor\n")
        if run.ending != nil { close(output) }
    }

    /// `pbpaste | { exec <&-; sleep 1; }` with a short text, which the daemon reports done: the
    /// client ends by SIGPIPE, as it does when the daemon reports the reset of a longer one.
    @Test func pasteEndsBySIGPIPEWhenItsReaderHasGone() throws {
        let output = try Self.pipeWithoutAReader()
        let run = try Self.runAgainstTheHost(Self.paste, output: output, answer: .exited(.code(0)))
        #expect(run.ending == .signal(.pipe))
        #expect(run.error == "")
        if run.ending != nil { close(output) }
    }
}

/// How the client ends when output was cut short (`MacClient.ending(after:cut:command:failure:)`,
/// docs/decisions/0025-mac-commands.md, "Correction of 2026-12-19").
@Suite struct MacClientEndingTests {
    typealias Cut = MacClient.CutShort

    static let full = Cut(stream: .output, cause: .write(ENOSPC))
    static let gone = Cut(stream: .output, cause: .write(EPIPE))
    static let fullLine = "mac: standard output was cut short: No space left on device\n"

    static let cases: [(MacExit, Cut?, MacClient.Ending, String?)] = [
        // Nothing cut: the program's own ending.
        (.code(0), nil, .status(0), nil),
        (.code(3), nil, .status(3), nil),
        (.signal(.int), nil, .signal(.int), nil),
        // A reader that has gone: SIGPIPE without a line, unless a signal ended the program.
        (.code(0), gone, .signal(.pipe), nil),
        (.code(3), gone, .signal(.pipe), nil),
        (.code(0), Cut(stream: .error, cause: .write(EPIPE)), .signal(.pipe), nil),
        (.signal(.pipe), gone, .signal(.pipe), nil),
        (.signal(.int), gone, .signal(.int), nil),
        // Any other cut: a line, and 255 where the program succeeded.
        (.code(0), full, .status(255), fullLine),
        (.code(3), full, .status(3), fullLine),
        (.signal(.term), full, .signal(.term), fullLine),
        // SIGPIPE after any other cut comes from the client's reset: the program did not fail.
        (.signal(.pipe), full, .status(255), fullLine),
        (
            .code(0), Cut(stream: .error, cause: .incomplete), .status(255),
            "mac: standard error was cut short: not all of it arrived from the Mac\n"
        ),
        (
            .signal(.pipe), Cut(stream: .output, cause: .incomplete), .status(255),
            "mac: standard output was cut short: not all of it arrived from the Mac\n"
        ),
        (
            .code(0), Cut(stream: .terminal, cause: .notRelayed), .status(255),
            "mac: the terminal's output was cut short: it could not be relayed\n"
        ),
    ]

    @Test func endsAsTheTableSays() {
        for (exit, cut, ending, message) in Self.cases {
            let result = MacClient.ending(after: exit, cut: cut, command: "mac", failure: 255)
            #expect(result.ending == ending, "\(exit), \(String(describing: cut))")
            #expect(result.message == message, "\(exit), \(String(describing: cut))")
        }
    }

    /// `pbpaste` fails with 1, the status of its other failures.
    @Test func pasteFailsWithStatus1() {
        let result = MacClient.ending(
            after: .code(0), cut: Self.full, command: "pbpaste", failure: 1)
        #expect(result.ending == .status(1))
        #expect(
            result.message == "pbpaste: standard output was cut short: No space left on device\n")
    }
}
