import MawCore
import Testing

@testable import MawProtocol

/// Every text that the agent puts into an error reaches `maw`, the app, and `mawd.log` only as
/// plain text of at most 500 bytes (WP-01 of prompts/quality-program.md, item 5; N-02).
@Suite struct GuestAgentErrorTextTests {
    /// An OSC 52 clipboard write, a screen clear, a line feed, a right-to-left override, an
    /// isolate, and a zero-width space before a marker, followed by more than 500 bytes.
    static let hostile =
        "x\u{1B}]52;c;aGk=\u{07}\u{1B}[2J\n\u{202E}\u{2066}\u{200B}AGENT-MARKER"
        + String(repeating: "a", count: 600)

    /// `hostile` as it may be shown, written out rather than computed with the filter: 33 bytes,
    /// a question mark for each character that is not shown, and 467 more, 500 in all.
    static let shown = "x?]52;c;aGk=??[2J????AGENT-MARKER" + String(repeating: "a", count: 467)

    /// The message for each code. It has no default case, so that a code that is missing here
    /// does not compile.
    static func message(for code: AgentError.Code) -> String {
        switch code {
        case .versionMismatch:
            "The guest agent speaks protocol version 2, but this build of maw speaks version 3."
        case .commandNotFound:
            "sh: command not found in the guest (\(shown))."
        case .permissionDenied, .spawnFailed:
            "sh could not be started in the guest: \(shown)."
        case .userNotFound:
            "There is no user named '\(shown)' in Debian."
        case .dialBackFailed:
            "The guest agent could not connect to maw for the session: \(shown)."
        case .protocolViolation, .shutdownFailed, .busy, .sampleFailed, .clockFailed,
            .readinessFailed, .auditFailed:
            "The connection to the guest agent failed: exec: \(shown)."
        }
    }

    static func mapped(_ code: AgentError.Code, _ text: String) -> MawError {
        let error = AgentError(code, text, hostVersion: 3, guestVersion: 2, user: text)
        return GuestAgentClient.map(
            .remote(error), during: "exec", command: "sh", guestName: "Debian")
    }

    @Test(arguments: AgentError.Code.allCases)
    func everyAgentTextIsShownSafely(code: AgentError.Code) {
        let mapped = Self.mapped(code, Self.hostile)
        #expect(mapped.errorDescription == Self.message(for: code), "\(code)")
        // The suggestion holds nothing of the agent's: another text leaves it as it is.
        #expect(
            mapped.recoverySuggestion == Self.mapped(code, "another text").recoverySuggestion,
            "\(code)")
    }
}
