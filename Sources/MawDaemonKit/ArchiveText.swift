#if os(macOS)
    import Foundation
    import MawProtocol

    /// The text of an archive, or of a program that maw runs for an installation, an import, or
    /// an export, as an error or a line of `mawd.log` shows it: without control and format
    /// characters and without line breaks (docs/security.md, "The extraction"). What maw itself
    /// parses stays as it came.
    enum ArchiveText {
        static let nameLimit = 500
        static let outputLimit = 2 << 10

        /// A name, a path, or the reason why a path cannot be resolved: its first 500 bytes.
        static func name(_ text: String) -> String {
            DisplayableText.make(text, replacement: "?", byteLimit: nameLimit)
        }

        /// What a program wrote: its last 2 KiB, with its lines joined by "; ".
        static func output(_ text: String) -> String {
            let lines = text.split(whereSeparator: \.isNewline).joined(separator: "; ")
            return DisplayableText.make(
                lines, replacement: "?", byteLimit: outputLimit, keeping: .end)
        }

        /// `output` of what a guest command wrote, or "no output".
        static func tail(of text: String) -> String {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "no output" : output(text)
        }
    }
#endif
