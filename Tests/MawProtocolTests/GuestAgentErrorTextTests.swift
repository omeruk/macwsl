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

    static let codes: [AgentError.Code] = [
        .versionMismatch, .protocolViolation, .commandNotFound, .permissionDenied, .spawnFailed,
        .shutdownFailed, .busy, .userNotFound, .dialBackFailed, .sampleFailed, .clockFailed,
        .readinessFailed, .auditFailed,
    ]

    @Test(arguments: codes)
    func everyAgentTextIsShownSafely(code: AgentError.Code) {
        let error = AgentError(code, Self.hostile, user: Self.hostile)
        let mapped = GuestAgentClient.map(.remote(error), during: "exec", command: "sh")
        let texts = [mapped.errorDescription, mapped.recoverySuggestion].compactMap { $0 }
        for text in texts {
            let unsafe = text.unicodeScalars.filter {
                [.control, .format].contains($0.properties.generalCategory) && $0 != "\n"
            }
            #expect(unsafe.isEmpty, "\(code): \(unsafe.map { String($0.value, radix: 16) })")
            #expect(!text.contains(Self.hostile.prefix(40)), "\(code): the text is unchanged")
        }
        // The version numbers are shown, not the message.
        guard code != .versionMismatch else { return }
        #expect(texts.joined().contains("AGENT-MARKER"), "\(code): the agent's text is missing")
        #expect(
            !texts.joined().contains(String(repeating: "a", count: 501)),
            "\(code): the agent's text is not cut to 500 bytes")
    }
}
