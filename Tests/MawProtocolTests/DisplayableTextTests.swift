import Testing

@testable import MawProtocol

@Suite struct DisplayableTextTests {
    /// `text` with at most `limit` bytes, from its start and from its end.
    static func cut(_ text: String, to limit: Int) -> [String] {
        [DisplayableText.Part.start, .end].map {
            DisplayableText.make(text, replacement: "?", byteLimit: limit, keeping: $0)
        }
    }

    @Test func keepsTheStartOrTheEndInWholeScalars() {
        #expect(Self.cut("abcdef", to: 4) == ["abcd", "cdef"])
        #expect(Self.cut("abcd", to: 4) == ["abcd", "abcd"])
        #expect(Self.cut("", to: 4) == ["", ""])
        #expect(Self.cut("abcd", to: 0) == ["", ""])
        // Two bytes each, and four.
        #expect(Self.cut("\u{E7}\u{E7}\u{E7}", to: 5) == ["\u{E7}\u{E7}", "\u{E7}\u{E7}"])
        #expect(Self.cut("a\u{1F600}b", to: 4) == ["a", "b"])
        #expect(Self.cut("a\u{1F600}b", to: 5) == ["a\u{1F600}", "\u{1F600}b"])
    }

    /// Each scalar counts as it is shown: three bytes of an override become one of `?`.
    @Test func countsAReplacedScalarAsItsReplacement() {
        #expect(Self.cut("\u{202E}ab\u{202E}", to: 3) == ["?ab", "ab?"])
        #expect(Self.cut("a\u{1B}[2J\n\u{E000}", to: 64) == ["a?[2J??", "a?[2J??"])
    }
}
