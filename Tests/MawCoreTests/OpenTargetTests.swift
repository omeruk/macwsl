import Testing

@testable import MawCore

/// docs/decisions/0026-clipboard-and-open.md, decisions 3 and 4.
@Suite struct OpenTargetTests {
    @Test(arguments: [
        ("https://example.com", "https://example.com"),
        ("HTTPS://Example.com/a?b=c#d", "https://Example.com/a?b=c#d"),
        ("http://user@[::1]:8080/x", "http://user@[::1]:8080/x"),
        (
            "mailto:someone@example.com?subject=Hi%20there",
            "mailto:someone@example.com?subject=Hi%20there"
        ),
        ("MailTo:a@b.c", "mailto:a@b.c"),
        ("https://example.com/ğüşıöç", "https://example.com/%C4%9F%C3%BC%C5%9F%C4%B1%C3%B6%C3%A7"),
    ])
    func opensTheAllowedSchemes(_ argument: String, _ expected: String) throws {
        #expect(try OpenTarget.classify(argument) == .url(expected))
    }

    @Test(arguments: [
        "ftp://example.com", "javascript:alert(1)", "x-apple-systempreferences:com.apple",
        "vnc://host", "ssh://host", "tel:123", "data:text/html,hi", "file://otherhost/etc",
        "https:/no-host", "http://", "https://@/x", "a:b", "C:/Windows",
    ])
    func refusesEveryOtherScheme(_ argument: String) {
        #expect(throws: OpenTarget.Problem.schemeRefused) { try OpenTarget.classify(argument) }
    }

    @Test(arguments: [
        "https://example.com/a b", "https://example.com/\u{7}", "https://example.com/\n",
        "https://example.com/\u{7F}", "", "/mnt/mac/a\u{0}b", "file:///mnt/mac/%00",
        "file:///mnt/mac/%ff", "file:///mnt/mac/%4", "file:relative",
    ])
    func refusesWhatIsNotValid(_ argument: String) {
        #expect(throws: OpenTarget.Problem.invalid) { try OpenTarget.classify(argument) }
    }

    @Test func refusesAURLBeyondItsLimit() throws {
        let fits = "https://example.com/" + String(repeating: "a", count: 65_536 - 20)
        #expect(try OpenTarget.classify(fits) == .url(fits))
        #expect(throws: OpenTarget.Problem.tooLong) { try OpenTarget.classify(fits + "a") }
        // Percent-encoding counts: each byte beyond ASCII takes three.
        let encoded = "https://example.com/" + String(repeating: "ğ", count: 11_000)
        #expect(throws: OpenTarget.Problem.tooLong) { try OpenTarget.classify(encoded) }
    }

    @Test(arguments: [OpenTarget.Problem.schemeRefused, .invalid, .tooLong])
    func describesEachProblem(_ problem: OpenTarget.Problem) {
        #expect(problem.errorDescription?.isEmpty == false)
        #expect(problem.recoverySuggestion?.isEmpty == false)
    }

    @Test(arguments: [
        ("/mnt/mac/Documents/a b.txt", "/mnt/mac/Documents/a b.txt"),
        ("relative/file", "relative/file"),
        ("./a:b", "./a:b"),
        (".", "."),
        ("file:///mnt/mac/a%20b/%C4%9F.txt", "/mnt/mac/a b/ğ.txt"),
        ("file://localhost/mnt/mac/x?query#fragment", "/mnt/mac/x"),
        ("FILE:/mnt/mac/x", "/mnt/mac/x"),
    ])
    func takesPathsAndLocalFileURLsAsPaths(_ argument: String, _ expected: String) throws {
        #expect(try OpenTarget.classify(argument) == .path(expected))
    }
}

@Suite struct ClipboardTextTests {
    @Test func acceptsValidUTF8() {
        for text in [
            "", "maw-check\n", "ğüşıöç\r\n", "e\u{301}", "\u{E9}", "\u{FEFF}x", "a\u{0}b", "😀",
        ] {
            #expect(ClipboardText.isValidUTF8(Array(text.utf8)))
        }
        #expect(ClipboardText.isValidUTF8([0xEF, 0xBF, 0xBD]))  // U+FFFD itself
    }

    @Test(
        arguments: [
            [0x6D, 0x61, 0x77, 0xFF, 0xFE, 0x21],  // Part 1's bytes
            [0xC0, 0xAF],  // an overlong "/"
            [0xED, 0xA0, 0x80],  // a surrogate code point
            [0xF4, 0x90, 0x80, 0x80],  // beyond U+10FFFF
            [0xC4],  // cut off
        ] as [[UInt8]])
    func refusesInvalidUTF8(_ bytes: [UInt8]) {
        #expect(!ClipboardText.isValidUTF8(bytes))
    }

    @Test func limitsTheTextTo16MiB() {
        #expect(ClipboardText.maximumSize == 16_777_216)
    }
}
