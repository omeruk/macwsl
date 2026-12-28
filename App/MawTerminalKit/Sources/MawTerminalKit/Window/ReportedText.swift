import MawProtocol

/// What a program in a pane reports about itself, as the app shows it: titles and working
/// directories from escape sequences, and the name of the foreground program. Each is at most
/// 256 bytes of text without control and format characters. Its right-to-left letters and
/// combining marks stay and can still affect how the text around it is shown (docs/security.md).
enum ReportedText {
    static let byteLimit = 256

    /// A title or a program's name, which loses its end beyond the limit.
    static func shown(_ text: String) -> String {
        DisplayableText.make(text, replacement: "?", byteLimit: byteLimit)
    }

    /// A working directory, which loses its start: the tab shows its last folders. So does the
    /// host of a link, whose owner its end names.
    static func shownDirectory(_ path: String) -> String {
        DisplayableText.make(path, replacement: "?", byteLimit: byteLimit, keeping: .end)
    }
}
