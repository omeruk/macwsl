import CMawSystem
import Darwin
import Foundation
import MawCore
import MawProtocol
import MawXPC
import Testing
import os

@testable import MawDaemonKit

/// The text of an archive, or of a program that maw runs for an installation, an import, or an
/// export, reaches the terminal and `mawd.log` without control and format characters and without
/// line breaks (docs/security.md, "The extraction").
@Suite(.timeLimit(.minutes(2))) struct ArchiveTextTests {
    static let copy = ImporterTests.copy

    /// An escape sequence that sets the terminal's title, a line that looks like a record of
    /// `mawd.log`, and a character that overrides the direction of text.
    static let hostile = "x\u{1B}]0;t\u{07}\n1999-12-31T23:59:59.000Z mawd: forged\u{202E}y"
    /// `hostile` as a name, a path, or a reason.
    static let name = "x?]0;t??1999-12-31T23:59:59.000Z mawd: forged?y"
    /// `hostile` as a program's output.
    static let output = "x?]0;t?; 1999-12-31T23:59:59.000Z mawd: forged?y"

    /// The end of `text` as the two collectors of a guest command's output give it. What maw
    /// itself parses stays as it came.
    static func tails(of text: String) -> [String] {
        let collector = OutputCollector()
        let bounded = BoundedOutput(limit: 64 << 10)
        Array(text.utf8).withUnsafeBytes {
            collector.handler(.stderr, $0)
            bounded.handler(.stderr, $0)
        }
        #expect(collector.text == String(text.suffix(2048)))
        #expect(bounded.text == text)
        return [collector.tail, bounded.tail]
    }

    @Test func aCommandsOutputKeepsItsEndAsText() {
        #expect(Self.tails(of: Self.hostile + "\r\n\n") == [Self.output, Self.output])
        #expect(Self.tails(of: "a\r\n\nb\n") == ["a; b", "a; b"])
        #expect(Self.tails(of: " \n\r\n") == ["no output", "no output"])
        let long = String(repeating: "a", count: 3000) + "\nb"
        let end = String(repeating: "a", count: 2048 - 3) + "; b"
        #expect(Self.tails(of: long) == [end, end])
    }

    /// Each command that the provisioning machine runs in the guest.
    @Test(arguments: GuestCommand.all)
    func aFailedCommandOfTheGuestIsShownAsText(_ command: GuestCommand) async throws {
        let succeeding = Array(repeating: ProvisioningAgent.Answer(), count: command.earlier)
        let agent = ProvisioningAgent(
            succeeding + [.init(output: Self.hostile, status: .exited(code: 1))])
        await #expect(
            throws: MawError.provisioningFailed(
                step: command.step, reason: command.reason + Self.output)
        ) {
            try await command.run(agent.machine)
        }
    }

    /// The command gets the path as the archive has it, the error names it as text.
    @Test func thePathOfAFileIsShownAsText() async throws {
        let agent = ProvisioningAgent([.init(output: "cat: no", status: .exited(code: 1))])
        await #expect(
            throws: MawError.provisioningFailed(
                step: "reading /etc/" + Self.name, reason: "exited with code 1: cat: no")
        ) {
            try await agent.machine.readFile("/etc/" + Self.hostile)
        }
        #expect(agent.commands == [.argv(["cat", "--", "/mnt/root/etc/" + Self.hostile])])

        let long = "/" + String(repeating: "n", count: 4000)
        await #expect(
            throws: MawError.provisioningFailed(
                step: "reading " + long.prefix(500), reason: "exited with code 1: cat: no")
        ) {
            try await agent.machine.readFile(long)
        }
    }

    /// The program on the Mac that reads the image of an installation, or decompresses the
    /// archive of an import.
    @Test(arguments: ["/usr/bin/tar", ImportStream.decompressor])
    func theErrorsOfAMacProgramAreShownAsText(_ program: String) {
        #expect(
            VirtualProvisioningMachine.extractionFailure(
                program: program, tar: .success(.init(status: 1, errors: Self.hostile)),
                bsdtar: .exited(code: 0), bsdtarErrors: "no output")
                == "\(program) exited with status 1: \(Self.output)")
    }

    /// The Mac's own tar, for an export and for an installation. It names a socket, which a pax
    /// archive cannot hold, in its errors as the archive names it. The bytes after the socket
    /// are no entry, so that it fails.
    @Test func theErrorsOfTheMacsTarAreShownAsText() async throws {
        let archive = Self.archive(withASocketNamed: Self.hostile)
        let pipe = try DrainedPipe()
        let output = try ArchiveOutput(
            format: .tarGzip, destination: OwnedDescriptor(dup(pipe.writer.rawValue)))
        pipe.writer.close()
        _ = await feed(output, archive)
        guard case .compressorFailed(let compression) = await output.finish().failure else {
            Issue.record("the Mac's tar accepted the archive")
            return
        }

        let image = FileManager.default.temporaryDirectory.appending(
            path: "maw-image-\(UUID().uuidString)")
        try Data(archive).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let error = await #expect(throws: MawError.self) {
            try await ProvisioningAgent([.init()]).machine.extract(image: image, format: .tarGzip)
        }
        guard case .provisioningFailed("extracting the root file system", let extraction) = error
        else {
            Issue.record("\(String(describing: error))")
            return
        }

        for reason in [compression, extraction] {
            #expect(reason.hasPrefix("/usr/bin/tar exited with status 1: "), "\(reason)")
            #expect(reason.contains("forged"), "\(reason)")
            #expect(
                reason == DisplayableText.make(reason, replacement: "?", byteLimit: .max),
                "\(reason)")
        }
    }

    /// The paths and names that the inspection found in the extracted archive.
    @Test func whatTheInspectionFoundIsShownAsText() {
        typealias Report = ImportInspection.Report
        #expect(
            throws: MawError.importPathNotResolvable(
                Self.copy, path: "/etc/passwd", reason: Self.name)
        ) {
            try Report(findings: [.passwd: .init(kind: .unresolvable, found: Self.hostile)])
                .evaluate(for: Self.copy)
        }
        let long = String(repeating: "n", count: 4000)
        #expect(
            throws: MawError.importPathNotResolvable(
                Self.copy, path: "/usr", reason: String(long.prefix(500)))
        ) {
            try Report(findings: [.usr: .init(kind: .unresolvable, found: long)])
                .evaluate(for: Self.copy)
        }

        let names = Report(entries: ["a\u{202E}b\n/"], entryCount: 1)
        #expect(
            names.topLevel(missingPasswd: true, missingUsr: true)
                == "its top level holds only the directory a?b?/")
        let link = Report(findings: [
            .initProgram: .init(kind: .missing, found: "/usr/\u{202E}\u{1B}x", isLink: true)
        ])
        #expect(link.initReason() == "/sbin/init leads to /usr/??x, which does not exist")
        // One character of 1,201 bytes: the limit in characters alone does not shorten it.
        let marks = "e" + String(repeating: "\u{301}", count: 600)
        #expect(Report.printable(marks, limit: 12).utf8.count == 499)
    }

    /// The path and the reason that the configuration script gives.
    @Test func aPathThatTheConfigurationCannotResolveIsShownAsText() async throws {
        let long = String(repeating: "n", count: 4000)
        for (given, shown) in [(Self.hostile, Self.name), (long, String(long.prefix(500)))] {
            let machine = FakeImportingMachine()
            machine.unresolvable = (given, given)
            let tests = try ImporterTests(machine: machine)
            await #expect(
                throws: MawError.importPathNotResolvable(Self.copy, path: shown, reason: shown)
            ) {
                try await tests.run(try tests.request())
            }
        }
    }

    /// The name of the archive's file, whose control characters the log shows escaped.
    @Test func theNameOfAnArchiveIsLoggedAsText() {
        #expect(Importer.loggable("/a/\u{202E}\nx.tar") == "/a/?\\nx.tar")
        #expect(
            Importer.loggable("/" + String(repeating: "n", count: 4000))
                == "/" + String(repeating: "n", count: 499))
    }

    /// A line break inside a message, maw's own included, cannot start a line of the log.
    @Test func aRecordOfTheLogIsOneLine() {
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let log = DaemonLog { line in lines.withLock { $0.append(line) } }
        log.notice("a\nb\r\nc\u{2028}d")
        log.error("a\n\nb")
        #expect(
            lines.withLock { $0 }.map { $0.drop { $0 != " " } }
                == [" mawd: a b c d\n", " mawd: error: a  b\n"])
    }

    /// A cpio archive, which the Mac's tar reads as well, whose only entry is a socket. A tar
    /// archive cannot hold one.
    static func archive(withASocketNamed name: String) -> [UInt8] {
        func field(_ value: Int, _ width: Int) -> String {
            let digits = String(value, radix: 8)
            return String(repeating: "0", count: width - digits.count) + digits
        }
        let header =
            "070707" + [1, 2, 0o140644, 0, 0, 1, 0].map { field($0, 6) }.joined()
            + field(0, 11) + field(name.utf8.count + 1, 6) + field(0, 11)
        return Array((header + name + "\0").utf8) + Array(repeating: UInt8(ascii: "z"), count: 512)
    }
}

/// A command that the provisioning machine runs in the guest, and the error that its failure
/// gives, up to the command's output.
struct GuestCommand: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// How many commands succeed before it.
    var earlier = 0
    var step: String
    var reason = "exited with code 1: "
    var run: @Sendable (VirtualProvisioningMachine) async throws -> Void

    static let all: [GuestCommand] = [
        .init(testDescription: "format", step: "formatting the disk") { try await $0.format() },
        .init(testDescription: "extract", step: "extracting the root file system", reason: bsdtar) {
            _ = try await $0.extract(archive: try source())
        },
        .init(testDescription: "configure", step: configuring) {
            try await $0.configure(try installation())
        },
        .init(testDescription: "maw.conf", earlier: 1, step: configuring) {
            try await $0.configure(try installation())
        },
        .init(testDescription: "password", earlier: 2, step: "setting the password") {
            try await $0.configure(try installation())
        },
        .init(testDescription: "finish", step: "writing the disk") { try await $0.finish() },
        .init(testDescription: "inspect", step: "checking the root file system") {
            _ = try await $0.inspect()
        },
        .init(testDescription: "read", step: "reading /etc/passwd") {
            _ = try await $0.readFile("/etc/passwd")
        },
        .init(testDescription: "import: configure", step: configuring) {
            _ = try await $0.configureImport(hostname: "copy", defaultUser: root, mawConf: "")
        },
        .init(testDescription: "import: maw.conf", earlier: 1, step: configuring) {
            _ = try await $0.configureImport(hostname: "copy", defaultUser: root, mawConf: "")
        },
        .init(
            testDescription: "export: check", step: "checking the file system",
            reason: "maw-check-root reported no status: "
        ) { _ = try await $0.checkFileSystem() },
        .init(testDescription: "export: mount", step: "mounting the file system") {
            try await $0.mountReadOnly()
        },
        .init(testDescription: "export: archive", step: "writing the archive", reason: bsdtar) {
            try await $0.archive { _ in true }
        },
    ]

    private static let configuring = "configuring the distribution"
    private static let bsdtar = "bsdtar exited with code 1: "
    private static let root = DefaultUserChoice(user: "root", source: .fallback)

    private static func installation() throws -> GuestConfiguration {
        GuestConfiguration(
            hostname: "copy", user: try UserName("ayse"), password: Secret("a password"),
            locale: nil)
    }

    private static func source() throws -> OwnedDescriptor {
        let file = FileManager.default.temporaryDirectory.appending(
            path: "maw-source-\(UUID().uuidString)")
        try Data(paxArchive(holding: "text")).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let descriptor = open(file.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        try #require(descriptor >= 0)
        return OwnedDescriptor(descriptor)
    }
}

/// Plays the agent of a provisioning machine: it takes the input of each command to its end,
/// and then answers with the next of `answers`, whose last it repeats.
final class ProvisioningAgent: Sendable {
    struct Answer: Sendable {
        var output = ""
        var status = ExitStatus.exited(code: 0)
    }

    /// Bounds each connection, so that none outlives its test for long; no test waits for it.
    private static let patience = Duration.seconds(60)

    private let state: OSAllocatedUnfairLock<(answers: [Answer], commands: [ExecProgram])>

    init(_ answers: [Answer]) {
        state = OSAllocatedUnfairLock(initialState: (answers, []))
    }

    /// What each command was to run, in order.
    var commands: [ExecProgram] { state.withLock { $0.commands } }

    /// A machine whose agent this is. Nothing boots, so it needs no guest files.
    var machine: VirtualProvisioningMachine {
        let nowhere = URL(filePath: "/nonexistent")
        return VirtualProvisioningMachine(
            kernelDirectory: nowhere, consoleLog: nowhere, log: DaemonLog()
        ) { [self] _ throws(MawError) in try connect() }
    }

    private func connect() throws(MawError) -> OwnedDescriptor {
        var fds: [Int32] = [-1, -1]
        guard maw_socketpair(&fds) == 0 else {
            throw .guestAgentUnavailable(reason: "socketpair")
        }
        let side = OwnedDescriptor(fds[1])
        guard startDetachedThread({ [self] in serve(side) }) else {
            side.close()
            throw .guestAgentUnavailable(reason: "thread")
        }
        return OwnedDescriptor(fds[0])
    }

    private func serve(_ side: OwnedDescriptor) {
        let deadline = ContinuousClock.now + Self.patience
        guard let connection = try? FrameConnection(side),
            (try? connection.exchangeVersions(until: deadline)) != nil,
            case .exec(let request) = try? connection.receiveControl(
                until: deadline, expecting: "exec")
        else { return }
        let answer = state.withLock { state -> Answer in
            state.commands.append(request.program)
            return state.answers.count > 1
                ? state.answers.removeFirst() : state.answers.first ?? Answer()
        }
        connection.enqueue(.control(.started(pid: 7)))
        while (try? connection.flush(until: deadline)) != nil,
            let frame = try? connection.receiveFrame(until: deadline),
            (try? frame.controlMessage()) != .stdinEOF
        {
            if frame.type == .stdin {
                connection.enqueue(.stdinConsumed(UInt32(frame.payload.count)))
            }
        }
        if !answer.output.isEmpty {
            connection.enqueue(Frame(type: .stderr, payload: Array(answer.output.utf8)))
        }
        connection.enqueue(.control(.exited(answer.status)))
        try? connection.flush(until: deadline)
        // Until the daemon closes its side, as the agent waits after `exited`.
        while (try? connection.receiveFrame(until: deadline)) != nil {}
    }
}
