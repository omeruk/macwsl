import MawProtocol

/// What a program in a pane reports about itself, as the app shows it: titles and working
/// directories from escape sequences, and the name of the foreground program. Each is plain
/// text of at most 256 bytes, so that it cannot reorder or hide the text around it
/// (docs/security.md).
enum ReportedText {
    static let byteLimit = 256

    /// A title or a program's name, which loses its end beyond the limit.
    static func shown(_ text: String) -> String {
        DisplayableText.make(text, replacement: "?", byteLimit: byteLimit)
    }

    /// A working directory, which loses its start: the tab shows its last folders.
    static func shownDirectory(_ path: String) -> String {
        DisplayableText.make(path, replacement: "?", byteLimit: byteLimit, keeping: .end)
    }
}
