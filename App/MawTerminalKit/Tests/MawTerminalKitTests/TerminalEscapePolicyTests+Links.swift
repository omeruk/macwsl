import AppKit
import MawCore
import MawMacFiles
import MawProtocol
import Testing

@testable import MawTerminalKit

/// Which links of a pane open on the Mac, clicked with the Command key in the pane's terminal
/// (docs/decisions/0033-terminal-escape-policy.md). Nothing is opened: `FakeMac` records it.
extension TerminalEscapePolicyTests {
    /// A pane whose user clicks links. Its distribution shares `home`, a directory of the test.
    @MainActor
    final class Clicker {
        let mac = FakeMac()
        let session = PaneControllerTests.IdleSession()
        let pane: PaneController
        let home: String
        /// The items that the user was asked about, in order, and the answer.
        private(set) var questions: [OpenItem] = []
        var allows = true
        /// What happens while the question is open.
        var whileAsked: () async throws -> Void = {}

        /// `prepare` changes what macOS does before the pane is made.
        init(in origin: SessionOrigin = ubuntu, _ prepare: (FakeMac) -> Void = { _ in }) throws {
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "maw-links-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            home = try realPath(directory.path)
            session.origin = origin
            mac.answer = .success(.allowed(home: home, folders: nil))
            prepare(mac)
            pane = PaneController(
                profile: .localShell("/bin/sh"), session: session, mac: mac.reach)
            pane.confirmLink = { [unowned self] item in
                questions.append(item)
                do { try await whileAsked() } catch { Issue.record(error) }
                return allows
            }
        }

        deinit { try? FileManager.default.removeItem(atPath: home) }

        /// The path by which the pane's program knows the file `name` of `home`.
        func path(_ name: String) -> String {
            (session.origin == .mac ? home : "/mnt/mac") + "/" + name
        }

        /// Writes a file into `home`.
        func write(_ name: String, _ content: String = "text") throws {
            try content.write(toFile: home + "/" + name, atomically: false, encoding: .utf8)
        }

        /// Shows `text` and clicks its fourth character, without waiting for the end.
        func press(_ text: String) throws {
            let view = pane.terminalView
            view.feed(text: "\u{1B}[H\u{1B}[2J" + text)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try view.click(type, column: 3, row: 0, .command)
                type == .leftMouseDown ? view.mouseDown(with: event) : view.mouseUp(with: event)
            }
        }

        func click(_ text: String) async throws {
            try press(text)
            await pane.opening?.value
        }

        func expectRefused(_ reason: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(mac.opened.isEmpty, sourceLocation: sourceLocation)
            #expect(pane.notice == "link not opened: \(reason)", sourceLocation: sourceLocation)
        }
    }

    /// An OSC 8 link whose text says something else.
    static func osc8(_ link: String, parameters: String = "id=a") -> String {
        "\u{1B}]8;\(parameters);\(link)\u{1B}\\harmless\u{1B}]8;;\u{1B}\\"
    }

    nonisolated static let origins = [SessionOrigin.mac, ubuntu]

    /// `path` without symbolic links, as the question names a file.
    nonisolated static func realPath(_ path: String) throws -> String {
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Every link asks

    /// The question shows what opens. A link that the user did not open asks again.
    @Test(arguments: origins)
    func osc8LinkAsksFirst(_ origin: SessionOrigin) async throws {
        let clicker = try Clicker(in: origin)
        let (link, item) = ("HTTPS://example.com/a?b=\"c\"#d", "https://example.com/a?b=%22c%22#d")
        clicker.allows = false
        for _ in 0..<2 { try await clicker.click(Self.osc8(link)) }
        #expect(clicker.questions == [.url(item), .url(item)])
        #expect(clicker.mac.opened.isEmpty && clicker.pane.notice == nil)
        clicker.allows = true
        try await clicker.click(Self.osc8(link))
        #expect(clicker.questions.count == 3 && clicker.mac.opened == [.url(item)])
    }

    /// SwiftTerm reports it as it reports a URL that it finds in the text.
    @Test(arguments: origins)
    func osc8LinkWithoutParametersAsksFirst(_ origin: SessionOrigin) async throws {
        let clicker = try Clicker(in: origin)
        clicker.allows = false
        try await clicker.click(Self.osc8("mailto:a@example.com", parameters: ""))
        try await clicker.click("https://example.com/implicit")
        let items = [OpenItem.url("mailto:a@example.com"), .url("https://example.com/implicit")]
        #expect(clicker.questions == items)
        #expect(clicker.mac.opened.isEmpty)
    }

    /// A double click does not ask twice, and neither does a click while the question is open.
    @Test func aPaneHasOneLinkInProgress() async throws {
        let clicker = try Clicker()
        clicker.mac.holdsAnswers = true
        try clicker.press(Self.osc8("https://example.com/1"))
        try clicker.press(Self.osc8("https://example.com/2"))
        #expect(await waitUntil(seconds: 10) { clicker.mac.asked.count == 1 })
        clicker.whileAsked = { [unowned clicker] in
            try clicker.press(Self.osc8("https://example.com/3"))
        }
        clicker.mac.answerAll()
        await clicker.pane.opening?.value
        #expect(clicker.mac.opened == [.url("https://example.com/1")])
        #expect(clicker.questions.count == 1 && clicker.mac.asked.count == 2)
    }

    // MARK: What is refused

    @Test(arguments: origins)
    func osc8CustomSchemeIsRefused(_ origin: SessionOrigin) async throws {
        let clicker = try Clicker(in: origin)
        for link in [
            "x-apple.systempreferences:com.apple.preference.security", "vscode://file/etc/hosts",
            "javascript:alert(1)", "ssh://example.com", "ftp://example.com/a", "https:///path",
            "file://example.com/etc/hosts",
        ] {
            try await clicker.click(Self.osc8(link))
            clicker.expectRefused(OpenTarget.Problem.schemeRefused.localizedDescription)
        }
        #expect(clicker.questions.isEmpty && clicker.mac.asked.isEmpty)
    }

    /// Whatever its text says, a file of a type that runs is never opened.
    @Test(arguments: origins)
    func osc8FileURLToACommandFileIsRefused(_ origin: SessionOrigin) async throws {
        let clicker = try Clicker(in: origin)
        try clicker.write("x.command", "#!/bin/sh\n")
        try await clicker.click(Self.osc8("file://" + clicker.path("x.command")))
        #expect(clicker.questions.isEmpty)
        clicker.expectRefused(OpenRefusal(kind: .terminalFile).localizedDescription)
    }

    /// A path of Linux is never read as one of the Mac, where a file can have the same name.
    @Test func osc8GuestPathOutsideTheShareIsRefused() async throws {
        let clicker = try Clicker()
        let outside = OpenRefusal(.notShared).localizedDescription
        for link in ["file:///etc/hosts", "/etc/hosts", "file://localhost" + clicker.home] {
            try await clicker.click(Self.osc8(link))
            clicker.expectRefused(outside)
        }
        try FileManager.default.createSymbolicLink(
            atPath: clicker.home + "/hosts", withDestinationPath: "/etc/hosts")
        try await clicker.click(Self.osc8(clicker.path("hosts")))
        clicker.expectRefused(OpenRefusal(.openOutsideHome).localizedDescription)
        try clicker.write("notes.txt")
        clicker.mac.answer = .success(.allowed(home: clicker.home, folders: ["Documents"]))
        try await clicker.click(Self.osc8(clicker.path("notes.txt")))
        clicker.expectRefused(
            OpenRefusal(.notShared, MacShareScope.foldersReason).localizedDescription)
        #expect(clicker.questions.isEmpty)
    }

    /// The same for a path that SwiftTerm finds in the text; in a local pane it opens.
    @Test func implicitPathOutsideTheShareIsRefused() async throws {
        let linux = try Clicker()
        try await linux.click("/etc/hosts")
        #expect(linux.questions.isEmpty)
        linux.expectRefused(OpenRefusal(.notShared).localizedDescription)
        let local = try Clicker(in: .mac)
        try await local.click("/etc/hosts")
        #expect(local.mac.opened == [.file("/private/etc/hosts", isDirectory: false)])
        #expect(local.questions == local.mac.opened)
    }

    /// `~` is the user's home only in a local pane, and the pane does not know in which folder
    /// a relative path lies.
    @Test func osc8PathThatIsNotAbsoluteIsRefused() async throws {
        let linux = try Clicker()
        let local = try Clicker(in: .mac)
        for (clicker, link) in [(linux, "~"), (linux, "notes.txt"), (local, "notes.txt")] {
            try await clicker.click(Self.osc8(link))
            #expect(clicker.questions.isEmpty)
            clicker.expectRefused("only absolute paths are opened")
        }
        try await local.click(Self.osc8("~"))
        let home = try Self.realPath(NSHomeDirectory())
        #expect(local.mac.opened == [.file(home, isDirectory: true)])
    }

    /// The limit counts the form in which the link would be opened: `"` becomes three bytes.
    @Test func osc8LinkAboveTheLimitIsRefused() async throws {
        let clicker = try Clicker(in: .mac)
        let start = "https://example.com/\""
        let link = start + String(repeating: "a", count: 2_048 - (start.utf8.count + 2))
        try await clicker.click(Self.osc8(link + "a"))
        #expect(clicker.questions.isEmpty)
        clicker.expectRefused("it is longer than 2048 bytes")
        try await clicker.click(Self.osc8(link))
        #expect(clicker.mac.opened.map(\.name.utf8.count) == [2_048])
    }

    // MARK: The daemon's rules

    /// They count for every link of a Linux pane, before the question and again after Open.
    @Test(arguments: [
        (MacRefusal.switchedOff, "Mac programs are off for this distribution"),
        (.switchedOffInGuest, "interop is off in this distribution's /etc/maw.conf"),
        (.sessionLocked, "the screen is locked"),
        (.machineStopping, "the distribution does not run"),
    ])
    func osc8LinkObeysTheDaemonsRules(_ refusal: MacRefusal, _ reason: String) async throws {
        let clicker = try Clicker()
        try clicker.write("notes.txt")
        for link in ["https://example.com", clicker.path("notes.txt")] {
            clicker.mac.answer = .success(.allowed(home: clicker.home, folders: nil))
            clicker.whileAsked = { [unowned clicker] in
                clicker.mac.answer = .success(.refused(refusal))
            }
            let asked = clicker.questions.count
            try await clicker.click(Self.osc8(link))
            #expect(clicker.questions.count == asked + 1)
            clicker.expectRefused(reason)
            clicker.pane.showNotice("")
            try await clicker.click(Self.osc8(link))
            #expect(clicker.questions.count == asked + 1)
            clicker.expectRefused(reason)
        }
    }

    @Test func osc8LinkIsRefusedWhenTheDaemonDoesNotAnswer() async throws {
        let clicker = try Clicker()
        clicker.mac.answer = .failure(
            .daemonUnreachable(reason: "it did not answer within 5 seconds"))
        try await clicker.click(Self.osc8("https://example.com"))
        clicker.expectRefused("maw's daemon could not be asked")
        clicker.session.origin = .distribution(nil)
        try await clicker.click(Self.osc8("https://example.com"))
        clicker.expectRefused("the distribution has not opened yet")
        #expect(clicker.questions.isEmpty && clicker.mac.asked.count == 1)
    }

    /// The Mac's own shell is not a guest: its links open while the daemon refuses every other.
    @Test func osc8LinkInALocalPaneDoesNotAskTheDaemon() async throws {
        let clicker = try Clicker(in: .mac)
        clicker.mac.answer = .success(.refused(.sessionLocked))
        try clicker.write("notes.txt")
        for link in ["https://example.com", clicker.path("notes.txt")] {
            try await clicker.click(Self.osc8(link))
        }
        #expect(
            clicker.mac.opened == [
                .url("https://example.com"),
                .file(clicker.home + "/notes.txt", isDirectory: false),
            ])
        #expect(clicker.mac.asked.isEmpty)
    }

    /// The tab can fall back to the local shell while the link is checked or asked about.
    @Test func osc8LinkKeepsTheRulesOfTheSessionInWhichItWasClicked() async throws {
        let clicker = try Clicker()
        try clicker.write("notes.txt")
        let link = Self.osc8(clicker.path("notes.txt"))
        clicker.whileAsked = { [unowned clicker] in clicker.session.origin = .mac }
        try await clicker.click(link)
        let item = OpenItem.file(clicker.home + "/notes.txt", isDirectory: false)
        #expect(clicker.mac.opened == [item] && clicker.mac.asked.count == 2)
    }

    // MARK: Files

    /// As a compiler prints it: the whole name counts first, and then the name without the number.
    @Test(arguments: origins)
    func aPathWithALineNumberOpensItsFile(_ origin: SessionOrigin) async throws {
        let clicker = try Clicker(in: origin)
        for name in ["main.swift", "notes", "notes:12"] { try clicker.write(name) }
        for (name, file) in [
            ("main.swift:12:4", "main.swift"), ("main.swift:12", "main.swift"),
            ("notes:12", "notes:12"), ("notes:12:4", "notes"),
        ] {
            try await clicker.click(clicker.path(name))
            #expect(
                clicker.mac.opened.last == .file(clicker.home + "/" + file, isDirectory: false))
        }
        try await clicker.click(clicker.path("gone.swift:12"))
        #expect(clicker.mac.opened.count == 4)
        let gone = OpenRefusal(.openNotFound).localizedDescription
        #expect(clicker.pane.notice == "link not opened: \(gone)")
    }

    /// What opens is what the question named: another file in its place is refused.
    @Test(arguments: origins)
    func aFileReplacedWhileTheQuestionIsOpenIsRefused(_ origin: SessionOrigin) async throws {
        let clicker = try Clicker(in: origin)
        try clicker.write("notes.txt")
        try clicker.write("other.txt")
        let file = clicker.home + "/notes.txt"
        clicker.whileAsked = {
            try FileManager.default.removeItem(atPath: file)
            try FileManager.default.createSymbolicLink(
                atPath: file, withDestinationPath: "other.txt")
        }
        try await clicker.click(Self.osc8(clicker.path("notes.txt")))
        clicker.expectRefused("it leads to another file now")
        clicker.whileAsked = {
            try FileManager.default.removeItem(atPath: file)
        }
        try await clicker.click(Self.osc8(clicker.path("notes.txt")))
        clicker.expectRefused(OpenRefusal(.openNotFound).localizedDescription)
        #expect(clicker.questions.count == 2)
    }

    /// macOS can hold the opening of a file, and the app would hang meanwhile.
    @Test(arguments: origins)
    func aFileIsNotCheckedOnTheMainThread(_ origin: SessionOrigin) async throws {
        let clicker = try Clicker(in: origin)
        try clicker.write("notes.txt")
        try await clicker.click(Self.osc8(clicker.path("notes.txt")))
        #expect(clicker.mac.checksOnTheMainThread.withLock { $0 } == [false, false])
    }

    /// macOS can hold a file of a volume that is gone, or an opening, for as long as it likes. A
    /// minute later the pane says so, and its next link opens.
    @Test func aLinkThatMacOSHoldsIsGivenUpAfterAMinute() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let clicker = try Clicker(in: .mac) {
            $0.beforeCheck = { _ = gate.wait(timeout: .now() + 30) }
        }
        try clicker.write("notes.txt")
        try clicker.press(Self.osc8(clicker.path("notes.txt")))
        await clicker.mac.endLimit()
        try #require(await waitUntil(seconds: 10) { clicker.pane.opening == nil })
        clicker.expectRefused("macOS did not answer in time")
        #expect(clicker.questions.isEmpty)
        clicker.pane.showNotice("")
        clicker.mac.holdsOpenings = true
        try clicker.press(Self.osc8("https://example.com/1"))
        try #require(await waitUntil(seconds: 10) { clicker.mac.openings.count == 1 })
        await clicker.mac.endLimit()
        try #require(await waitUntil(seconds: 10) { clicker.pane.opening == nil })
        clicker.expectRefused("macOS did not answer in time")
        clicker.mac.endOpenings()
        try await clicker.click(Self.osc8("https://example.com/2"))
        #expect(clicker.mac.opened.last == .url("https://example.com/2"))
    }

    @Test func aLinkThatMacOSDoesNotOpenIsReported() async throws {
        let clicker = try Clicker()
        clicker.mac.openFailure = "no application opens it"
        try await clicker.click(Self.osc8("https://example.com"))
        clicker.expectRefused("no application opens it")
    }
}

extension NSView {
    /// A mouse event at a cell of the terminal that this view shows.
    func click(
        _ type: NSEvent.EventType, column: Int, row: Int, count: Int = 1,
        _ flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        let terminal = try #require(self as? MawTerminalView).getTerminal()
        let cell = NSSize(
            width: frame.width / CGFloat(terminal.cols),
            height: frame.height / CGFloat(terminal.rows))
        let location = NSPoint(
            x: (CGFloat(column) + 0.5) * cell.width,
            y: frame.height - (CGFloat(row) + 0.5) * cell.height)
        return try #require(
            NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
    }
}
