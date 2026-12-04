#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// What `xdg-open` is asked to open, by the rules of decision 13
/// (docs/decisions/0026-clipboard-and-open.md, decision 4): a URL of an allowed scheme, or a
/// path. The guest's client classifies its argument with it, and the daemon checks again what
/// the client sends. A pure type that compiles on Linux.
public enum OpenTarget: Equatable, Sendable {
    /// An `http`, `https`, or `mailto` URL, with its scheme in lowercase and every byte beyond
    /// ASCII percent-encoded.
    case url(String)
    /// A path, as given or from a `file:` URL with an empty host or `localhost`, decoded.
    case path(String)

    /// Why an argument cannot be opened. The guest's client words its own message from the
    /// refusal code that a problem becomes; these texts serve any other caller.
    public enum Problem: Error, Equatable, Sendable, LocalizedError {
        /// A URL of another scheme, a `file:` URL of another host, or an `http` or `https` URL
        /// without a host.
        case schemeRefused
        /// A control character or a space in a URL, an empty argument, a NUL, or a `file:`
        /// URL whose path is not valid UTF-8 once decoded.
        case invalid
        /// A URL longer than `maximumURLSize`, after percent-encoding.
        case tooLong

        public var errorDescription: String? {
            switch self {
            case .schemeRefused:
                "Only http and https URLs with a host, mailto URLs, and file URLs of this "
                    + "machine are opened."
            case .invalid: "The URL or path is not valid."
            case .tooLong: "The URL is longer than 64 KiB."
            }
        }

        public var recoverySuggestion: String? {
            switch self {
            case .schemeRefused: "Open the URL in a program on the Mac instead."
            case .invalid:
                "Give a valid URL, an absolute path, or a file URL of an absolute path."
            case .tooLong: "Shorten the URL."
            }
        }
    }

    /// The longest URL that is opened, in bytes, after percent-encoding.
    public static let maximumURLSize = 64 * 1024
    /// The schemes that are opened; every other is refused.
    public static let allowedSchemes: Set<String> = ["http", "https", "mailto"]

    /// Classifies `argument`. An argument that begins with a scheme, `[A-Za-z][A-Za-z0-9+.-]*:`,
    /// is a URL, as `xdg-open` itself tells URLs from paths; any other is a path.
    public static func classify(_ argument: String) throws(Problem) -> OpenTarget {
        guard !argument.isEmpty, !argument.utf8.contains(0) else { throw .invalid }
        guard let scheme = scheme(of: argument) else { return .path(argument) }
        let rest = String(argument[argument.index(after: scheme.endIndex)...])
        let lowercased = scheme.lowercased()
        if lowercased == "file" {
            return .path(try filePath(rest))
        }
        guard allowedSchemes.contains(lowercased) else { throw .schemeRefused }
        if lowercased != "mailto", host(of: rest) == nil { throw .schemeRefused }
        var encoded = lowercased + ":"
        for byte in rest.utf8 {
            guard byte > 0x20, byte != 0x7F else { throw .invalid }
            if byte < 0x80 {
                encoded.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                encoded += "%" + hexadecimal(byte)
            }
            guard encoded.utf8.count <= maximumURLSize else { throw .tooLong }
        }
        return .url(encoded)
    }

    /// The scheme of `text`, if it begins with one.
    static func scheme(of text: String) -> Substring? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let candidate = text[..<colon]
        func isLetter(_ byte: UInt8) -> Bool {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
        }
        guard let first = candidate.utf8.first, isLetter(first) else { return nil }
        for byte in candidate.utf8.dropFirst() {
            let allowed =
                isLetter(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-")
                || byte == UInt8(ascii: ".")
            guard allowed else { return nil }
        }
        return candidate
    }

    /// The host of a URL's remainder after its scheme, `//[userinfo@]host[:port]…`, or `nil` if
    /// it has none.
    static func host(of rest: String) -> Substring? {
        guard rest.hasPrefix("//") else { return nil }
        let authority = rest.dropFirst(2).prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        let afterUser =
            authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] }
            ?? authority
        let host: Substring
        if afterUser.hasPrefix("[") {
            guard let close = afterUser.firstIndex(of: "]") else { return nil }
            host = afterUser[...close]
        } else {
            host = afterUser.prefix { $0 != ":" }
        }
        return host.isEmpty ? nil : host
    }

    /// The path of a `file:` URL's remainder: `///path`, `//localhost/path`, or `/path`,
    /// percent-decoded.
    static func filePath(_ rest: String) throws(Problem) -> String {
        var path: Substring
        if rest.hasPrefix("//") {
            let afterSlashes = rest.dropFirst(2)
            let host = afterSlashes.prefix { $0 != "/" }
            guard host.isEmpty || host.lowercased() == "localhost" else { throw .schemeRefused }
            path = afterSlashes.dropFirst(host.count)
        } else {
            path = rest[...]
        }
        // A query or a fragment is not part of the file's path.
        path = path.prefix { $0 != "?" && $0 != "#" }
        guard path.hasPrefix("/") else { throw .invalid }
        var bytes: [UInt8] = []
        var iterator = path.utf8.makeIterator()
        while let byte = iterator.next() {
            if byte == UInt8(ascii: "%") {
                guard let high = iterator.next().flatMap(hexadecimalValue),
                    let low = iterator.next().flatMap(hexadecimalValue)
                else { throw .invalid }
                bytes.append(high << 4 | low)
            } else {
                bytes.append(byte)
            }
        }
        guard !bytes.contains(0), ClipboardText.isValidUTF8(bytes) else { throw .invalid }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func hexadecimal(_ byte: UInt8) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        return String(decoding: [digits[Int(byte >> 4)], digits[Int(byte & 0xF)]], as: UTF8.self)
    }

    private static func hexadecimalValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}

/// The clipboard's text (docs/decisions/0026-clipboard-and-open.md, decision 3): at most
/// `maximumSize` bytes of valid UTF-8 in each direction. A pure type that compiles on Linux.
public enum ClipboardText {
    /// 16 MiB.
    public static let maximumSize = 16 << 20

    /// Whether `bytes` are valid UTF-8, strictly: no overlong forms, no surrogate code points,
    /// nothing beyond U+10FFFF. NUL and a byte order mark are valid.
    public static func isValidUTF8(_ bytes: some Collection<UInt8>) -> Bool {
        // Decoding replaces every ill-formed sequence with U+FFFD, so the bytes come back
        // unchanged exactly when they were valid. (`String(validating:as:)` needs macOS 15.)
        String(decoding: bytes, as: UTF8.self).utf8.elementsEqual(bytes)
    }
}
