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

    /// A descriptor open for reading only, which a write fails on with `EBADF`.
    static func unwritable() throws -> Int32 {
        let descriptor = open("/dev/null", O_RDONLY | O_CLOEXEC)
        try #require(descriptor >= 0)
        return descriptor
    }

    /// Runs `MacClient.run` for `start` against the agent, with /dev/null as its standard input
    /// and `output` and `error` as its standard output and error. The test plays the daemon: it
    /// sends `text` and the end on the stream of standard output, `errorText`, if any, and the
    /// end on that of standard error, and its end on the input's stream, whose connection it
    /// closes without that end with `resetsInput`, as the daemon resets the input of a program
    /// that has gone; then it sends `answer`, and closes each connection 200 ms later. Without
    /// `error`, a pipe that the test reads is standard error.
    static func runAgainstTheHost(
        _ start: MacStart, output: Int32, error: Int32? = nil, answer: Answer,
        resetsInput: Bool = false, text: String = "from the Mac", errorText: String? = nil
    ) throws -> ClientRun {
        let fixture = try Self.fixture()
        let channel = try #require(fixture.channel)
        let input = open("/dev/null", O_RDONLY | O_CLOEXEC)
        try #require(input >= 0)
        var errorPipe: [Int32] = [-1, -1]
        if error == nil { try #require(maw_pipe(&errorPipe) == 0) }
        final class Outcome: @unchecked Sendable {
            let lock = ConditionLock()
            var ending: MacClient.Ending?
        }
        let outcome = Outcome()
        let streams = MacClient.Streams(input: input, output: output, error: error ?? errorPipe[1])
        #expect(
            startDetachedThread {
                let ending = MacClient.run(
                    start, notices: [], socketPath: fixture.path, streams: streams,
                    handlesSignals: false)
                outcome.lock.withLock { outcome.ending = ending }
            })
        func waitForTheClient() -> MacClient.Ending? {
            let deadline = ContinuousClock.now + Self.patience
            while outcome.lock.withLock({ outcome.ending }) == nil, ContinuousClock.now < deadline {
                usleep(10_000)
            }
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
            for (stream, connection) in zip(request.streams, connections) {
                switch stream {
                case .input:
                    if resetsInput { continue }
                    try writeAll(FramedStream.endFrame, to: connection.rawValue)
                case .output, .terminal:
                    try writeAll(
                        Frame(type: .streamData, payload: Array(text.utf8)).encoded
                            + FramedStream.endFrame, to: connection.rawValue)
                case .error:
                    let data =
                        errorText.map { Frame(type: .streamData, payload: Array($0.utf8)).encoded }
                        ?? []
                    try writeAll(data + FramedStream.endFrame, to: connection.rawValue)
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
            if resetsInput, let index = request.streams.firstIndex(of: .input) {
                connections[index].close()
            }
            usleep(200_000)
        } catch {
            Issue.record(error)
        }
        for connection in connections { connection.close() }
        let ending = waitForTheClient()
        var message: [UInt8] = []
        // A client still running may write later: its descriptors stay open until it has ended,
        // so that it never writes to a number that another test has reused.
        guard ending != nil else { return ClientRun(ending: nil, error: "") }
        close(input)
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

    /// `mac /bin/echo hi > /dev/full`: output that cannot be written is reported on standard
    /// error, with status 255 when the program succeeded, and with the program's own status
    /// or signal when it failed itself.
    @Test(arguments: [
        (MacExit.code(0), MacClient.Ending.status(255)),
        (MacExit.code(3), MacClient.Ending.status(3)),
        (MacExit.signal(.term), MacClient.Ending.signal(.term)),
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
        var pipe: [Int32] = [-1, -1]
        try #require(maw_pipe(&pipe) == 0)
        close(pipe[0])
        let run = try Self.runAgainstTheHost(Self.cat, output: pipe[1], answer: .exited(.code(0)))
        #expect(run.ending == .signal(.pipe))
        #expect(run.error == "")
        if run.ending != nil { close(pipe[1]) }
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
        var pipe: [Int32] = [-1, -1]
        try #require(maw_pipe(&pipe) == 0)
        close(pipe[0])
        let run = try Self.runAgainstTheHost(Self.paste, output: pipe[1], answer: .exited(.code(0)))
        #expect(run.ending == .signal(.pipe))
        #expect(run.error == "")
        if run.ending != nil { close(pipe[1]) }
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
        (
            .code(0), Cut(stream: .error, cause: .connection), .status(255),
            "mac: standard error was cut short: its connection to the Mac ended early\n"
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
