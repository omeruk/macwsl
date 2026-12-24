import Foundation
import MawProtocol
import Testing

@testable import MawDaemonKit

@Suite struct StreamingProcessTests {
    /// `StreamingProcess.run` on a thread of its own, since it waits for the program, with
    /// the output that the consumer received.
    static func run(
        _ path: String, _ arguments: [String], consumeAtMost limit: Int = .max
    ) async throws -> (StreamingProcess.Outcome, Data) {
        try await runOnDedicatedThread { () throws -> (StreamingProcess.Outcome, Data) in
            var output = Data()
            let outcome = try StreamingProcess.run(path, arguments) { chunk in
                guard output.count < limit else { return false }
                output.append(chunk)
                return true
            }
            return (outcome, output)
        }
    }

    @Test func streamsTheOutputAndReportsTheStatus() async throws {
        let (outcome, output) = try await Self.run(
            "/bin/sh", ["-c", "printf hello; printf oops >&2; exit 3"])
        #expect(String(decoding: output, as: UTF8.self) == "hello")
        #expect(outcome == StreamingProcess.Outcome(status: 3, errors: "oops"))
    }

    /// A byte that is not UTF-8, as in a file's name that an archive stored in another encoding,
    /// does not hide the rest of the error text.
    @Test func keepsAnErrorTextWithAByteThatIsNotUTF8() async throws {
        let (outcome, _) = try await Self.run(
            "/bin/sh", ["-c", "printf 'tar: caf\\351: cannot open\\n' >&2; exit 1"])
        #expect(outcome.errors == "tar: caf\u{FFFD}: cannot open")
    }

    /// Only the end of a long error text is kept, at most 2 KiB. It begins with a whole
    /// character, wherever its bytes were cut.
    @Test(arguments: ["e", "\u{E9}", "\u{20AC}", "\u{1F600}", "e\u{301}"], 0...3)
    func beginsALongErrorTextWithAWholeCharacter(_ character: String, offset: Int) async throws {
        let text = String(repeating: "x", count: offset) + String(repeating: character, count: 3000)
        let (outcome, _) = try await Self.run(
            "/bin/sh", ["-c", "printf %s \"$0\" >&2", text])
        #expect(outcome.errors.allSatisfy { String($0) == character })
        let size = outcome.errors.utf8.count
        #expect(size <= 2048 && size > 2048 - 2 * character.utf8.count - 3, "\(size)")
    }

    @Test func endsWhenTheProgramExitsEvenIfItLeftNothingBehind() async throws {
        // `yes` would run for ever; head ends the pipeline, and the read must see end-of-file.
        let (outcome, output) = try await Self.run("/bin/sh", ["-c", "yes | head -c 3000000"])
        #expect(output.count == 3_000_000)
        #expect(outcome.status == 0)
    }

    @Test func givesTheProgramOnlyItsStandardDescriptors() async throws {
        // A descriptor of this process without close-on-exec must not reach the child. A high
        // number keeps it apart from the descriptors the shell opens itself.
        let opened = open("/dev/null", O_RDONLY)
        let leaked = fcntl(opened, F_DUPFD, 57)
        close(opened)
        defer { close(leaked) }
        let (_, output) = try await Self.run(
            "/bin/sh", ["-c", "if [ -e /dev/fd/\(leaked) ]; then echo open; else echo closed; fi"])
        #expect(String(decoding: output, as: UTF8.self) == "closed\n")
    }

    /// A stop ends a program that waits for input that does not come, as an import's
    /// `/usr/bin/tar` waits on an idle pipe, and one that comes before the program has
    /// started ends it as soon as it starts.
    @Test(arguments: [false, true])
    func stopsAProgramThatWaitsForItsInput(stopFirst: Bool) async throws {
        var fds: [Int32] = [-1, -1]
        try #require(pipe(&fds) == 0)
        let writer = fds[1]
        defer { close(writer) }
        let input = OwnedDescriptor(fds[0])
        let stopper = StreamingProcess.Stopper()
        if stopFirst {
            stopper.stop()
        }
        let running = Task {
            try await runOnDedicatedThread { () throws -> StreamingProcess.Outcome in
                try StreamingProcess.run("/bin/cat", [], input: input, stopper: stopper) { _ in
                    true
                }
            }
        }
        if !stopFirst {
            try await Task.sleep(for: .milliseconds(200))
            stopper.stop()
        }
        let outcome = try await running.value
        #expect(outcome.status == 128 + SIGTERM)
        #expect(stopper.isStopped)
    }

    @Test func reportsAProgramThatCannotStart() {
        #expect(throws: POSIXError.self) {
            try StreamingProcess.run("/no/such/program", []) { _ in true }
        }
    }
}

extension StreamingProcessTests {
    /// Tests that assert latency. A suite named `Latency` puts them in the latency group, which
    /// runs one test at a time and never beside a load generator (scripts/test-groups.sh).
    @Suite struct Latency {
        @Test func terminatesTheProgramWhenTheConsumerStops() async throws {
            let started = ContinuousClock.now
            let (outcome, _) = try await StreamingProcessTests.run(
                "/usr/bin/yes", [], consumeAtMost: 0)
            #expect(outcome.status == 128 + SIGTERM)
            #expect(ContinuousClock.now - started < .seconds(5))
        }
    }
}
