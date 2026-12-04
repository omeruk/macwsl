import Foundation
import MawCore
import MawProtocol
import Testing

@testable import MawDaemonKit

/// docs/decisions/0026-clipboard-and-open.md, decision 3.
@Suite struct ClipboardRulesTests {
    @Test(arguments: [ClipboardRules.concealedType, ClipboardRules.transientType])
    func refusesAConcealedOrTransientItem(_ marker: String) {
        let pasted = ClipboardRules.paste(
            itemTypes: [["public.utf8-plain-text"], ["public.utf8-plain-text", marker]],
            utf8: Array("secret".utf8), string: { "secret" })
        #expect(pasted == .refused(.clipboardConcealed, reason: nil))
    }

    @Test func givesTheTextsBytesExactly() {
        let bytes = Array("ğüşıöç\r\n\u{FEFF}e\u{301}\u{0}".utf8)
        let pasted = ClipboardRules.paste(
            itemTypes: [["public.utf8-plain-text"]], utf8: bytes, string: { nil })
        #expect(pasted == .text(bytes))
    }

    @Test func refusesUTF8DataThatIsNotValid() {
        let pasted = ClipboardRules.paste(
            itemTypes: [["public.utf8-plain-text"]], utf8: [0x6D, 0x61, 0x77, 0xFF, 0xFE, 0x21],
            string: { nil })
        #expect(pasted == .refused(.clipboardNotUTF8, reason: nil))
    }

    @Test func convertsOtherTextTypesWithoutLoss() {
        let pasted = ClipboardRules.paste(
            itemTypes: [["public.utf16-plain-text"]], utf8: nil, string: { "ğ" as NSString })
        #expect(pasted == .text(Array("ğ".utf8)))
    }

    /// A lone surrogate, which some applications leave in UTF-16 text, is refused rather than
    /// replaced.
    @Test func refusesALoneSurrogate() {
        let units: [unichar] = [0x61, 0xD800, 0x62]
        let string = NSString(characters: units, length: units.count)
        let pasted = ClipboardRules.paste(
            itemTypes: [["public.utf16-plain-text"]], utf8: nil, string: { string })
        #expect(pasted == .refused(.clipboardNotUTF8, reason: nil))
    }

    @Test func givesNothingWithoutText() {
        #expect(ClipboardRules.paste(itemTypes: [], utf8: nil, string: { nil }) == .text([]))
        #expect(
            ClipboardRules.paste(itemTypes: [["public.png"]], utf8: nil, string: { nil })
                == .text([]))
    }

    /// The daemon's check agrees with `ClipboardText.isValidUTF8` on every sample.
    @Test func checksUTF8AsTheCoreDoes() {
        let samples: [[UInt8]] = [
            [], Array("maw-check\n".utf8), Array("ğüşıöç\r\n".utf8), Array("e\u{301}\u{0}".utf8),
            [0xEF, 0xBF, 0xBD], [0x6D, 0x61, 0x77, 0xFF, 0xFE, 0x21], [0xC0, 0xAF],
            [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xC4], [0xF0, 0x9F, 0x98, 0x80],
        ]
        for sample in samples {
            #expect(
                ClipboardRules.isValidUTF8(sample) == ClipboardText.isValidUTF8(sample), "\(sample)"
            )
        }
        let large = [UInt8](repeating: 0x6D, count: ClipboardText.maximumSize)
        #expect(ClipboardRules.isValidUTF8(large))
        #expect(!ClipboardRules.isValidUTF8(large + [0xFF]))
    }

    @Test func refusesTextBeyond16MiB() {
        let exact = [UInt8](repeating: 0x61, count: ClipboardText.maximumSize)
        #expect(
            ClipboardRules.paste(
                itemTypes: [["public.utf8-plain-text"]], utf8: exact, string: { nil })
                == .text(exact))
        #expect(
            ClipboardRules.paste(
                itemTypes: [["public.utf8-plain-text"]], utf8: exact + [0x61], string: { nil })
                == .refused(.clipboardTooLarge, reason: nil))
        #expect(ClipboardRules.copyRefusal(exact) == nil)
        #expect(ClipboardRules.copyRefusal(exact + [0x61]) == .clipboardTooLarge)
        #expect(ClipboardRules.copyRefusal([0xC0, 0xAF]) == .clipboardNotUTF8)
        #expect(ClipboardRules.copyRefusal([]) == nil)
    }
}
