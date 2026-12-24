#if os(macOS)
    import AppKit
    import Foundation
    import MawProtocol
    import Testing

    @testable import MawDaemonKit

    /// The clipboard as the daemon uses it, on a pasteboard of the test's own: never the
    /// general one. The other tests of the requests have a stand-in for it.
    @Suite struct PasteboardClipboardTests {
        /// A refusal that stands once the main thread is free leaves the clipboard alone.
        @MainActor @Test func leavesThePasteboardAloneWhenItIsRefused() async {
            let name = "maw-test-\(UUID().uuidString)"
            let pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.setString("before", forType: .string)
            let count = pasteboard.changeCount
            let text = pasteboard.string(forType: .string)
            let clipboard = PasteboardClipboard(name: name)

            let copied = await clipboard.copy(Array("typed".utf8), unless: { .sessionLocked })
            #expect(copied?.0 == .sessionLocked)
            let pasted = await clipboard.paste(unless: { .switchedOff })
            #expect(pasted == .refused(.switchedOff, reason: nil))
            #expect(pasteboard.changeCount == count)
            #expect(pasteboard.string(forType: .string) == text)
        }
    }
#endif
