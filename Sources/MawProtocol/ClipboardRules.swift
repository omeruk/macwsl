import MawCore

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// What the clipboard requests decide from the text alone, apart from how it is read or
/// written: pure functions that the unit tests run without a pasteboard
/// (docs/decisions/0026-clipboard-and-open.md, decision 3).
public enum ClipboardRules {
    /// `ClipboardText.isValidUTF8`'s rule, checked with `memcmp`: the bytes decode to
    /// themselves exactly when they are valid. The generic comparison there costs a debug
    /// build, as `scripts/sign-dev.sh` makes, about 88 ms per MiB of text, and 16 MiB about
    /// 1.32 s; `memcmp` takes about 1.4 ms for 16 MiB. The guest's agent, which `MawCore`
    /// builds, never checks text this large.
    public static func isValidUTF8(_ bytes: [UInt8]) -> Bool {
        var decoded = String(decoding: bytes, as: UTF8.self)
        return decoded.withUTF8 { utf8 in
            guard utf8.count == bytes.count else { return false }
            return bytes.withUnsafeBytes { original in
                // The buffer of an empty text need not have an address.
                guard let decodedBytes = utf8.baseAddress, let originalBytes = original.baseAddress
                else { return bytes.isEmpty }
                return memcmp(decodedBytes, originalBytes, bytes.count) == 0
            }
        }
    }

    /// Why a copy of `bytes` is refused, if it is.
    public static func copyRefusal(_ bytes: [UInt8]) -> MacRefusal? {
        if bytes.count > ClipboardText.maximumSize { return .clipboardTooLarge }
        if !isValidUTF8(bytes) { return .clipboardNotUTF8 }
        return nil
    }
}
