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

    static func expectShownSafely(
        _ text: String?, sourceLocation: SourceLocation = #_sourceLocation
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
        let pane = PaneController(profile: .localShell("/bin/sh"), session: session)
        pane.session(session, didChangeTitle: Self.hostile)
        Self.expectShownSafely(pane.title)
    }

    @Test func workingDirectoryWithControlCharactersIsFiltered() {
        let session = PaneControllerTests.IdleSession()
        let pane = PaneController(profile: .localShell("/bin/sh"), session: session)
        pane.session(session, didChangeWorkingDirectory: Self.hostile)
        Self.expectShownSafely(pane.workingDirectory)
    }

    @Test func programNameWithFormatCharactersIsFiltered() async {
        let session = WindowModelTests.FakeSession(
            "Ubuntu-24.04", answer: .now(.program(name: Self.hostile)))
        let pane = PaneController(profile: .localShell("/bin/sh"), session: session)
        let detail = await WindowModel.runningDetail(of: [pane])
        #expect(detail == "\(Self.shown) is still running and will be ended.")
    }
}
