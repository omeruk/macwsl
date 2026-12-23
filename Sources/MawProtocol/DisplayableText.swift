/// Text from the guest made safe to show on a terminal or in the console.
public enum DisplayableText {
    /// `text` with every control, format, line or paragraph separator, surrogate, private-use,
    /// and unassigned scalar replaced by `replacement`, and cut to `byteLimit` bytes of UTF-8, in
    /// whole scalars, from the `part` that stays. It then holds no escape sequence, direction
    /// override, or icon of a font's own. Right-to-left letters and combining marks stay, so it
    /// can still affect how the text around it is shown.
    public static func make(
        _ text: String, replacement: Unicode.Scalar, byteLimit: Int, keeping part: Part = .start
    ) -> String {
        let scalars = text.unicodeScalars
        switch part {
        case .start:
            return String(kept(of: scalars, replacement: replacement, byteLimit: byteLimit))
        case .end:
            let end = kept(of: scalars.reversed(), replacement: replacement, byteLimit: byteLimit)
            return String(String.UnicodeScalarView(end.reversed()))
        }
    }

    /// The part of a text longer than the limit that stays.
    public enum Part: Sendable {
        case start
        case end
    }

    /// The first of `scalars`, each as it is shown, that fit into `byteLimit` bytes.
    private static func kept(
        of scalars: some Sequence<Unicode.Scalar>, replacement: Unicode.Scalar, byteLimit: Int
    ) -> String.UnicodeScalarView {
        var result = String.UnicodeScalarView()
        var size = 0
        for scalar in scalars {
            let shown: Unicode.Scalar
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse,
                .unassigned:
                shown = replacement
            default:
                shown = scalar
            }
            size += shown.utf8.count
            guard size <= byteLimit else { break }
            result.append(shown)
        }
        return result
    }
}
