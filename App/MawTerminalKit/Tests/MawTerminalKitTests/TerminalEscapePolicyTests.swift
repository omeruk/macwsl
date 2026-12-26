import Testing

@testable import MawTerminalKit

/// What a program in a pane reports about itself is shown only as plain text, at most 256
/// bytes long (WP-01 of prompts/quality-program.md, item 4).
@MainActor
@Suite struct TerminalEscapePolicyTests {
    /// A right-to-left override, a left-to-right isolate, a zero-width space, an escape
    /// sequence, a bell, and a line feed, followed by more than 256 bytes.
    static let hostile =
        "a\u{202E}b\u{2066}c\u{200B}d\u{1B}]0;x\u{07}\n" + String(repeating: "e", count: 600)
    /// `hostile` as it may be shown.
    static let shown = String(("a?b?c?d?]0;x??" + String(repeating: "e", count: 600)).prefix(256))
    /// The same characters at the end of a directory, of which the last 256 bytes stay.
    static let hostileDirectory =
        "/" + String(repeating: "e", count: 600)
        + "/a\u{202E}b\u{2066}c\u{200B}d\u{1B}]0;x\u{07}\n"
    /// `hostileDirectory` as it may be shown: 241 bytes, and 15 of the last folder.
    static let shownDirectory = String(repeating: "e", count: 241) + "/a?b?c?d?]0;x??"

    static func expectShownSafely(
        _ text: String?, as shown: String = shown,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(text == shown, sourceLocation: sourceLocation)
        let unsafe = (text ?? "").unicodeScalars.filter {
            [.control, .format].contains($0.properties.generalCategory)
        }
        let codes = unsafe.map { String($0.value, radix: 16) }
        #expect(unsafe.isEmpty, "\(codes)", sourceLocation: sourceLocation)
    }

    @Test func titleWithRightToLeftOverrideIsFiltered() {
        let session = PaneControllerTests.IdleSession()
        let pane = PaneController(
            profile: .localShell("/bin/sh"), session: session, mac: FakeMac().reach)
        pane.session(session, didChangeTitle: Self.hostile)
        Self.expectShownSafely(pane.title)
    }

    @Test func workingDirectoryWithControlCharactersIsFiltered() {
        let session = PaneControllerTests.IdleSession()
        let pane = PaneController(
            profile: .localShell("/bin/sh"), session: session, mac: FakeMac().reach)
        pane.session(session, didChangeWorkingDirectory: Self.hostileDirectory)
        Self.expectShownSafely(pane.workingDirectory, as: Self.shownDirectory)
    }

    /// The tab shows the last folders of a directory, so a longer one than 256 bytes keeps its
    /// end, in whole scalars and without a mark.
    @Test func aLongDirectoryKeepsTheFolderThatTheTabNames() {
        let session = PaneControllerTests.IdleSession()
        let pane = PaneController(
            profile: .localShell("/bin/sh"), session: session, mac: FakeMac().reach)
        let folders = "/home/user/" + String(repeating: "deep-folder-name/", count: 16)
        pane.session(session, didChangeWorkingDirectory: folders + "current")
        #expect(pane.workingDirectory == String((folders + "current").suffix(256)))
        #expect(
            pane.workingDirectory.map { TabButton.shortened($0) }
                == "…/deep-folder-name/current")
        // Two bytes each: 127 of them and the last byte stay, 255 bytes.
        pane.session(
            session, didChangeWorkingDirectory: "/" + String(repeating: "\u{E7}", count: 200) + "x")
        #expect(pane.workingDirectory == String(repeating: "\u{E7}", count: 127) + "x")
    }

    @Test func programNameWithFormatCharactersIsFiltered() async {
        let session = WindowModelTests.FakeSession(
            "Ubuntu-24.04", answer: .now(.program(name: Self.hostile)))
        let pane = PaneController(
            profile: .localShell("/bin/sh"), session: session, mac: FakeMac().reach)
        let detail = await WindowModel.runningDetail(of: [pane])
        #expect(detail == "\(Self.shown) is still running and will be ended.")
    }
}
