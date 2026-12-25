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

/// The guest's `pbcopy`, `pbpaste`, and `xdg-open` (docs/decisions/0026-clipboard-and-open.md).
@Suite struct MacClientBuiltInTests {
    static func context(
        _ arguments: [String], directory: String = "/mnt/mac/Projects",
        shareMounted: Bool = true, real: @escaping @Sendable (String) -> String? = { $0 }
    ) -> MacClient.Context {
        MacClient.Context(
            arguments: arguments, environment: [:], workingDirectory: directory,
            shareMounted: shareMounted, realPath: real, terminals: (true, true, true),
            outputIsError: false, windowSize: (30, 100))
    }

    static func request(_ plan: MacClient.Plan) -> MacStart? {
        guard case .request(let start, let notices) = plan, notices.isEmpty else { return nil }
        return start
    }

    @Test func recognizesTheLinkedNames() {
        #expect(AgentCommand(argv: ["/usr/local/bin/pbcopy"]) == .mac(.copy))
        #expect(AgentCommand(argv: ["pbpaste"]) == .mac(.paste))
        #expect(AgentCommand(argv: ["/usr/local/bin/xdg-open", "x"]) == .mac(.open))
        #expect(AgentCommand(argv: ["x-www-browser", "x"]) == .mac(.open))
        #expect(AgentCommand(argv: ["www-browser", "x"]) == .usage(status: 64))
        #expect(
            AgentCommand.linkedNames == ["mac", "pbcopy", "pbpaste", "xdg-open", "x-www-browser"])
    }

    /// A built-in request has no terminal, no environment, and its command as its only
    /// argument, whatever the guest's terminals are.
    @Test func copiesAndPastesWithoutATerminal() throws {
        let copy = try #require(
            Self.request(MacClient.plan(mode: .copy, context: Self.context(["pbcopy"]))))
        #expect(copy.program == .clipboard(.copy))
        #expect(copy.arguments == ["pbcopy"] && copy.terminal == nil && copy.environment.isEmpty)
        #expect(copy.streams == [.input])
        let paste = try #require(
            Self.request(
                MacClient.plan(mode: .paste, context: Self.context(["/usr/local/bin/pbpaste"]))))
        #expect(paste.program == .clipboard(.paste))
        #expect(paste.streams == [.output])
    }

    @Test func refusesOperandsAndPrintsHelp() {
        guard
            case .fail(1, let usage) = MacClient.plan(
                mode: .copy, context: Self.context(["pbcopy", "-pboard", "find"]))
        else {
            Issue.record("expected a usage error")
            return
        }
        #expect(usage.hasPrefix("usage: pbcopy"))
        guard
            case .fail(0, let help) = MacClient.plan(
                mode: .paste, context: Self.context(["pbpaste", "--help"]))
        else {
            Issue.record("expected help")
            return
        }
        #expect(help.hasPrefix("usage: pbpaste"))
        guard case .fail(1, _) = MacClient.plan(mode: .open, context: Self.context(["xdg-open"]))
        else {
            Issue.record("expected a usage error without an operand")
            return
        }
        guard
            case .fail(1, _) = MacClient.plan(
                mode: .open, context: Self.context(["xdg-open", "a", "b"]))
        else {
            Issue.record("expected a usage error with two operands")
            return
        }
        guard
            case .fail(0, let version) = MacClient.plan(
                mode: .open, context: Self.context(["xdg-open", "--version"]))
        else {
            Issue.record("expected the version")
            return
        }
        #expect(version.hasPrefix("xdg-open (maw "))
    }

    @Test func opensAURL() throws {
        let start = try #require(
            Self.request(
                MacClient.plan(
                    mode: .open, context: Self.context(["xdg-open", "https://example.com/ğ"]))))
        #expect(start.program == .open("https://example.com/%C4%9F"))
        #expect(start.arguments == ["xdg-open"] && start.streams.isEmpty)
    }

    @Test func refusesAnotherSchemeWithStatus4() {
        #expect(
            MacClient.plan(mode: .open, context: Self.context(["x-www-browser", "/etc/hosts"]))
                == .fail(
                    status: 4,
                    message:
                        "x-www-browser: /etc/hosts is not under /mnt/mac, so the Mac cannot open it\n"
                ))
        #expect(
            MacClient.plan(mode: .open, context: Self.context(["xdg-open", "ftp://example.com"]))
                == .fail(
                    status: 4,
                    message: "xdg-open: only http, https, and mailto URLs are opened on the Mac\n"))
        guard
            case .fail(4, let message) = MacClient.plan(
                mode: .open, context: Self.context(["/usr/local/bin/x-www-browser", "vnc://host"]))
        else {
            Issue.record("expected a refusal")
            return
        }
        #expect(message.hasPrefix("x-www-browser: "))
    }

    @Test func resolvesARelativePathUnderTheShare() throws {
        let start = try #require(
            Self.request(
                MacClient.plan(
                    mode: .open,
                    context: Self.context(["xdg-open", "notes.txt"], real: { $0 + ".real" }))))
        #expect(start.program == .open("/mnt/mac/Projects/notes.txt.real"))
        let fromURL = try #require(
            Self.request(
                MacClient.plan(
                    mode: .open, context: Self.context(["xdg-open", "file:///mnt/mac/a%20b.txt"]))))
        #expect(fromURL.program == .open("/mnt/mac/a b.txt"))
    }

    /// A Mac link with an absolute Mac target cannot be followed in the guest: its resolved
    /// parent and its own name go to the Mac, which resolves it.
    @Test func sendsALinkThatTheGuestCannotFollowByItsParent() throws {
        let start = try #require(
            Self.request(
                MacClient.plan(
                    mode: .open,
                    context: Self.context(
                        ["xdg-open", "/mnt/mac/link"],
                        real: { $0 == "/mnt/mac/link" ? nil : $0 }))))
        #expect(start.program == .open("/mnt/mac/link"))
    }

    @Test(arguments: [
        ("/tmp/x", true), ("/home/ayse/file", true), ("/mnt/mac/x", false), ("..", true),
    ])
    func refusesAPathOutsideTheShare(_ path: String, _ mounted: Bool) {
        let plan = MacClient.plan(
            mode: .open,
            context: Self.context(
                ["xdg-open", path], directory: "/mnt/mac", shareMounted: mounted,
                real: { $0.hasPrefix("/mnt/mac/..") || $0 == "/mnt/mac/.." ? "/mnt" : $0 }))
        guard case .fail(4, let message) = plan else {
            Issue.record("expected a refusal: \(plan)")
            return
        }
        #expect(message.contains("is not under /mnt/mac, so the Mac cannot open it"))
    }

    /// A link under /mnt/mac is the Mac's own: the Mac resolves it, and refuses it if it
    /// leaves the home directory (`OpenFileCheck`).
    @Test func leavesALinkUnderTheShareToTheMac() throws {
        let start = try #require(
            Self.request(
                MacClient.plan(
                    mode: .open,
                    context: Self.context(
                        ["xdg-open", "/mnt/mac/out"],
                        real: { $0 == "/mnt/mac/out" ? "/etc/passwd" : $0 }))))
        #expect(start.program == .open("/mnt/mac/out"))
    }

    /// A link of the guest's that leads into the share is followed in the guest.
    @Test func followsAGuestLinkIntoTheShare() throws {
        let start = try #require(
            Self.request(
                MacClient.plan(
                    mode: .open,
                    context: Self.context(
                        ["xdg-open", "/home/ayse/doc"], directory: "/home/ayse",
                        real: { $0 == "/home/ayse/doc" ? "/mnt/mac/Documents/doc.pdf" : $0 }))))
        #expect(start.program == .open("/mnt/mac/Documents/doc.pdf"))
    }

    /// Every refusal is one line that begins with the command's name.
    @Test func wordsEveryRefusalForEachCommand() {
        for command in ["pbcopy", "pbpaste", "xdg-open", "x-www-browser"] {
            for refusal in MacRefusal.allCases {
                let message = MacClient.message(
                    for: refusal, reason: "bundle", program: "/mnt/mac/a", command: command)
                #expect(message.hasPrefix(command + ": ") && message.hasSuffix("\n"))
                #expect(!message.dropLast().contains("\n"))
            }
        }
        #expect(
            MacClient.message(
                for: .openTypeRefused, reason: "terminalFile", program: "/mnt/mac/x.command",
                command: "xdg-open")
                == "xdg-open: /mnt/mac/x.command is a Terminal command or settings file; it is "
                + "not opened on the Mac\n")
        #expect(
            MacClient.message(for: .clipboardConcealed, program: "pbpaste", command: "pbpaste")
                == "pbpaste: the clipboard holds an item marked concealed or transient, as "
                + "password managers mark theirs; it is not given to Linux\n")
    }

    /// A path that the Mac refuses as not shared, under `macShare = off` or `folders`, shows
    /// the Mac's reason; without one, the message is the earlier one.
    @Test func showsTheMacsReasonForAPathThatIsNotShared() {
        let reason = "the Mac shares only the folders that macShareFolders names"
        for command in ["mac", "xdg-open"] {
            #expect(
                MacClient.message(
                    for: .notShared, reason: reason, program: "/mnt/mac/a", command: command)
                    == "\(command): /mnt/mac/a: \(reason)\n")
        }
        #expect(
            MacClient.message(for: .notShared, program: "/mnt/mac/a", command: "xdg-open")
                == "xdg-open: /mnt/mac/a is not under /mnt/mac, so the Mac cannot open it\n")
    }

    /// Each kind of a refused file has a message of its own.
    @Test(arguments: [
        (OpenRefusedKind.certificate, "a certificate, a keychain, or a key store"),
        (.font, "a font"), (.calendar, "a calendar file"), (.contact, "a contact card"),
        (.book, "a book"),
    ])
    func wordsEachRefusedKind(_ kind: OpenRefusedKind, _ words: String) {
        #expect(
            MacClient.message(
                for: .openTypeRefused, reason: kind.rawValue, program: "/mnt/mac/f",
                command: "xdg-open")
                == "xdg-open: /mnt/mac/f is \(words); it is not opened on the Mac\n")
        for other in OpenRefusedKind.allCases {
            #expect(MacClient.describe(other) != MacClient.describe(nil), "\(other)")
        }
    }

    /// `pbpaste | head -c 1`: a pipe whose reader has gone. A program that another test starts at
    /// this moment holds a copy of the read end until its `exec`, so the test looks again until
    /// the copy has closed too, at most 10,000 times.
    @Test func seesAnOutputWhoseReaderHasGone() throws {
        var fds: [Int32] = [-1, -1]
        try #require(maw_pipe(&fds) == 0)
        defer { close(fds[1]) }
        #expect(!MacClient.outputIsBroken(fds[1]))
        close(fds[0])
        var looks = 0
        while !MacClient.outputIsBroken(fds[1]), looks < 10_000 {
            usleep(1_000)
            looks += 1
        }
        #expect(looks < 10_000, "the pipe still has a reader")
    }
}

extension InteropServerTests.Load {
    /// An open has no stream: the agent passes none, and the client ends with the host's
    /// status. A refusal of a built-in request is worded for its command, with its status.
    @Test(arguments: [
        (ControlMessage.macExited(id: 0, exit: .code(0)), Int32(0), ""),
        (
            .macRefused(id: 0, refusal: .openTypeRefused, reason: "bundle"), 4,
            "xdg-open: /mnt/mac/Tool.app is an application or another bundle; it is not opened on the Mac\n"
        ),
    ])
    func runsABuiltInRequestWithoutStreams(
        _ answer: ControlMessage, _ status: Int32, _ message: String
    ) throws {
        let fixture = try Self.fixture()
        let channel = try #require(fixture.channel)
        var pair: [Int32] = [-1, -1]
        try #require(maw_pipe(&pair) == 0)
        let (errorReader, errorWriter) = (pair[0], pair[1])
        defer { close(errorReader) }
        final class Outcome: @unchecked Sendable {
            let lock = ConditionLock()
            var ending: MacClient.Ending?
        }
        let outcome = Outcome()
        let start = MacStart(
            program: .open("/mnt/mac/Tool.app"), arguments: ["xdg-open"],
            workingDirectory: "/mnt/mac")
        let streams = MacClient.Streams(input: -1, output: -1, error: errorWriter)
        #expect(
            startDetachedThread {
                let ending = MacClient.run(
                    start, notices: [], socketPath: fixture.path, streams: streams)
                outcome.lock.withLock { outcome.ending = ending }
                close(errorWriter)
            })
        guard
            case .macStart(let request) = try channel.receiveControl(
                until: .now + Self.patience, expecting: "macStart")
        else {
            Issue.record("expected macStart")
            return
        }
        #expect(request.program == .open("/mnt/mac/Tool.app") && request.caller == .defaultUser)
        if case .macExited = answer {
            channel.enqueue(.control(.macAccepted(id: request.id, nonces: [])))
        }
        switch answer {
        case .macExited(_, let exit):
            channel.enqueue(.control(.macExited(id: request.id, exit: exit)))
        case .macRefused(_, let refusal, let reason):
            channel.enqueue(.control(.macRefused(id: request.id, refusal: refusal, reason: reason)))
        default:
            break
        }
        try channel.flush(until: .now + Self.patience)
        // Bounded: the client ends once the agent passes the host's answer on.
        let deadline = ContinuousClock.now + Self.patience
        while outcome.lock.withLock({ outcome.ending }) == nil, ContinuousClock.now < deadline {
            usleep(10_000)
        }
        #expect(outcome.lock.withLock { outcome.ending } == .status(status))
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = read(errorReader, &buffer, buffer.count)
            guard count > 0 else { break }
            bytes += buffer[..<count]
        }
        #expect(String(decoding: bytes, as: UTF8.self) == message)
    }
}
