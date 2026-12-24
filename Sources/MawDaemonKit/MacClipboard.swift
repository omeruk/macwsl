#if os(macOS)
    import AppKit
    import MawCore
    import MawProtocol

    /// The outcome of reading the clipboard for `pbpaste`.
    public enum ClipboardPaste: Equatable, Sendable {
        /// The text's bytes, valid UTF-8; empty when the clipboard holds no text.
        case text([UInt8])
        case refused(MacRefusal, reason: String?)
    }

    /// The Mac's clipboard for `pbcopy` and `pbpaste`
    /// (docs/decisions/0026-clipboard-and-open.md, decision 3). Tests give one of their own.
    /// Both functions ask `refusal` right before they touch the clipboard, once the main thread
    /// is free. If there is one, they leave the clipboard alone and pass it on.
    public protocol MacClipboard: Sendable {
        /// Replaces the clipboard with `bytes`, which are valid UTF-8 within the limit; the
        /// refusal and its reason otherwise.
        func copy(_ bytes: [UInt8], unless refusal: @escaping @Sendable () -> MacRefusal?) async
            -> (MacRefusal, reason: String?)?
        func paste(unless refusal: @escaping @Sendable () -> MacRefusal?) async -> ClipboardPaste
    }

    /// What `pbpaste` decides from the clipboard's content, apart from how it is read: a pure
    /// function that the unit tests run without a pasteboard.
    extension ClipboardRules {
        public static let concealedType = "org.nspasteboard.ConcealedType"
        public static let transientType = "org.nspasteboard.TransientType"

        /// What a paste gives. `itemTypes` are the types of every item; `utf8` the first item's
        /// `public.utf8-plain-text` data; `string` the text that macOS converts from the other
        /// text types, read only without `utf8`, as the `NSString` that macOS gives, so that a
        /// lone surrogate is still seen, and `nil` when there is none.
        public static func paste(
            itemTypes: [[String]], utf8: [UInt8]?, string: () -> NSString?
        ) -> ClipboardPaste {
            if itemTypes.contains(where: {
                $0.contains(concealedType) || $0.contains(transientType)
            }) {
                return .refused(.clipboardConcealed, reason: nil)
            }
            let bytes: [UInt8]
            if let utf8 {
                guard isValidUTF8(utf8) else {
                    return .refused(.clipboardNotUTF8, reason: nil)
                }
                bytes = utf8
            } else if let string = string() {
                // A lone surrogate cannot become UTF-8: the text is refused, not replaced.
                guard string.canBeConverted(to: String.Encoding.utf8.rawValue),
                    let converted = string.data(using: String.Encoding.utf8.rawValue)
                else { return .refused(.clipboardNotUTF8, reason: nil) }
                bytes = Array(converted)
            } else {
                return .text([])
            }
            guard bytes.count <= ClipboardText.maximumSize else {
                return .refused(.clipboardTooLarge, reason: nil)
            }
            return .text(bytes)
        }
    }

    /// The clipboard through `NSPasteboard`: the general pasteboard, or, for the test daemon
    /// (`mawd serve --pasteboard-name`), one of a unique name. Every call runs on the main
    /// actor.
    public struct PasteboardClipboard: MacClipboard {
        /// `nil` for the general pasteboard.
        public let name: String?

        public init(name: String?) {
            self.name = name
        }

        @MainActor private func pasteboard() -> NSPasteboard {
            name.map { NSPasteboard(name: NSPasteboard.Name($0)) } ?? .general
        }

        /// `alwaysDeny` refuses; `ask` and the others go ahead, so that macOS asks the owner.
        @MainActor private func denied(_ pasteboard: NSPasteboard) -> Bool {
            if #available(macOS 15.4, *) {
                return pasteboard.accessBehavior == .alwaysDeny
            }
            return false
        }

        static let deniedReason =
            "macOS denies maw access to the clipboard; see System Settings, Privacy & Security, "
            + "Paste from Other Apps"

        public func copy(
            _ bytes: [UInt8], unless refusal: @escaping @Sendable () -> MacRefusal?
        ) async -> (MacRefusal, reason: String?)? {
            if let refusal = ClipboardRules.copyRefusal(bytes) { return (refusal, nil) }
            let text = String(decoding: bytes, as: UTF8.self)
            return await MainActor.run { () -> (MacRefusal, reason: String?)? in
                if let refusal = refusal() { return (refusal, nil) }
                let pasteboard = pasteboard()
                if denied(pasteboard) { return (.clipboardUnavailable, Self.deniedReason) }
                pasteboard.clearContents()
                guard pasteboard.setString(text, forType: .string) else {
                    return (.clipboardUnavailable, "the pasteboard did not take the text")
                }
                return nil
            }
        }

        public func paste(
            unless refusal: @escaping @Sendable () -> MacRefusal?
        ) async -> ClipboardPaste {
            await MainActor.run {
                if let refusal = refusal() { return .refused(refusal, reason: nil) }
                let pasteboard = pasteboard()
                if denied(pasteboard) {
                    return .refused(.clipboardUnavailable, reason: Self.deniedReason)
                }
                let items = pasteboard.pasteboardItems ?? []
                let first = items.first
                return ClipboardRules.paste(
                    itemTypes: items.map { $0.types.map(\.rawValue) },
                    utf8: first?.data(forType: .string).map { Array($0) },
                    string: {
                        first == nil ? nil : pasteboard.string(forType: .string) as NSString?
                    })
            }
        }
    }
#endif
