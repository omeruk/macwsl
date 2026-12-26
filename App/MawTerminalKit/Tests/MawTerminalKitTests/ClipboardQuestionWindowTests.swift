import AppKit
import SwiftUI
import Testing

@testable import MawTerminalKit

/// The question about the clipboard in a window, with each key delivered as AppKit delivers a
/// typed key. The window is never ordered on screen, so its `isVisible` is set by the test.
@MainActor @Suite struct ClipboardQuestionWindowTests {
    /// Gives a terminal the keys, as `TerminalWindowController` does.
    final class Host: WindowHost {
        weak var window: NSWindow?

        func focusTerminal(_ view: NSView) {
            guard let window, view.window === window else { return }
            window.makeFirstResponder(view)
        }

        func confirm(_ confirmation: MawTerminalKit.Confirmation) async -> Bool { false }
        func report(failure message: String, detail: String) {}
        func closeWindow() {}
        func openNewWindow() {}
        func setWindowTitle(_ title: String) {}
        func chromeDidChange() {}
    }

    @MainActor
    struct Shown {
        let mac = FakeMac()
        let host = Host()
        let model: WindowModel
        let window: NSWindow
        let pane: PaneController
        let session: PaneControllerTests.IdleSession
        /// The terminal's frame before the question, and how often its size had changed by then.
        let before: (frame: NSRect, resizes: Int)

        /// A window with one pane, or with two of which the second has the keys. The program of the
        /// pane at `index` has asked to write "text".
        init(paneAt index: Int = 0, isSplit: Bool = false) async throws {
            (model, _, _) = WindowModelTests().window(mac: mac) { _ in
                PaneControllerTests.IdleSession()
            }
            model.host = host
            window = CommandPaletteWindowTests().show(model)
            host.window = window
            model.isWindowVisible = true
            if isSplit { model.perform(.splitRight) }
            window.contentView?.layoutSubtreeIfNeeded()
            let panes = try #require(model.selectedTab?.splitTree?.panes)
            pane = try #require(model.panes[panes[index]])
            session = try #require(pane.session as? PaneControllerTests.IdleSession)
            let focused = try #require(model.focusedPane).terminalView
            host.focusTerminal(focused)
            before = (pane.terminalView.frame, session.resizes)
            pane.terminalView.feed(text: "\u{1B}]52;c;dGV4dA==\u{07}")
            window.contentView?.layoutSubtreeIfNeeded()
            try #require(pane.clipboard.question?.text == "text")
            try #require(window.firstResponder === focused)
        }

        var terminalHasTheKeys: Bool { window.firstResponder === pane.terminalView }
        var questionHasTheKeys: Bool { !(window.firstResponder is MawTerminalView) }

        func press(_ characters: String, _ keyCode: UInt16) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(
                    try #require(
                        NSEvent.keyEvent(
                            with: type, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil,
                            characters: characters, charactersIgnoringModifiers: characters,
                            isARepeat: false, keyCode: keyCode)))
            }
            window.contentView?.layoutSubtreeIfNeeded()
        }

        /// Lets SwiftUI move the keys, which it does on the main queue. The bound counts turns,
        /// not time.
        func wait(for condition: () -> Bool) async {
            var turns = 0
            while !condition(), turns < 1000 {
                window.contentView?.layoutSubtreeIfNeeded()
                await Task.yield()
                turns += 1
            }
        }

        func close() {
            window.close()
            model.shutDown()
        }
    }

    /// The user may be typing when the question appears: whatever they press goes to the
    /// terminal, also once the question takes an answer. Before the click on its text, it cannot
    /// take the keys at all, not even when AppKit moves them on.
    @Test func osc52QuestionTakesNoKeyFromTheTerminal() async throws {
        let shown = try await Shown()
        defer { shown.close() }
        for _ in 0..<2 {
            shown.window.selectNextKeyView(nil)
            try shown.press("\r", 36)
            try shown.press("\u{1B}", 53)
            try shown.press(" ", 49)
            shown.mac.now += .seconds(2)
        }
        #expect(shown.session.input == Array("\r\u{1B} \r\u{1B} ".utf8))
        #expect(shown.pane.clipboard.question != nil && !shown.pane.clipboard.isDeclined)
        #expect(shown.mac.written.isEmpty && shown.terminalHasTheKeys)
    }

    /// After a click on its text, Return allows and Escape refuses, and what the user types next
    /// goes to the terminal again.
    @Test(arguments: [("\r", UInt16(36), ["text"]), ("\u{1B}", 53, [])])
    func osc52QuestionTakesKeysAfterAClickOnItsText(
        _ characters: String, _ keyCode: UInt16, _ written: [String]
    ) async throws {
        let shown = try await Shown()
        defer { shown.close() }
        shown.mac.now += .seconds(1)
        shown.pane.questionClicked()
        await shown.wait { !shown.terminalHasTheKeys }
        #expect(!shown.terminalHasTheKeys)
        try shown.press(characters, keyCode)
        #expect(shown.pane.clipboard.question == nil && shown.session.input.isEmpty)
        #expect(shown.mac.written == written)
        #expect(shown.pane.clipboard.isDeclined == written.isEmpty)
        await shown.wait { shown.terminalHasTheKeys }
        try shown.press("a", 0)
        #expect(shown.session.input == Array("a".utf8))
    }

    /// In a split, they go to the pane whose question it was, whichever had them before.
    @Test(arguments: [0, 1])
    func osc52QuestionLeavesTheKeysToItsPane(_ index: Int) async throws {
        let shown = try await Shown(paneAt: index, isSplit: true)
        defer { shown.close() }
        shown.mac.now += .seconds(1)
        shown.pane.questionClicked()
        await shown.wait { shown.questionHasTheKeys }
        #expect(shown.questionHasTheKeys)
        try shown.press("\r", 36)
        #expect(shown.mac.written == ["text"])
        await shown.wait { shown.terminalHasTheKeys }
        try shown.press("a", 0)
        #expect(shown.session.input == Array("a".utf8))
    }

    /// Don't Allow ends when the user chooses `on`, also for a later `ask`.
    @Test func osc52SettingOnEndsDontAllow() async throws {
        let shown = try await Shown()
        defer {
            shown.close()
            try? FileManager.default.removeItem(at: shown.model.settingsStore.fileURL)
        }
        shown.mac.now += .seconds(1)
        shown.pane.answer(allow: false)
        #expect(shown.pane.clipboard.isDeclined)
        for setting in [ClipboardWriteSetting.on, .ask] {
            shown.model.settingsStore.update { $0.clipboardWrite = setting }
            shown.model.applyAppearance()
            shown.pane.terminalView.feed(text: "\u{1B}]52;c;dGV4dA==\u{07}")
        }
        #expect(shown.mac.written == ["text"] && shown.pane.clipboard.question?.text == "text")
    }

    /// The program would notice another size and draw its screen again.
    @Test func osc52QuestionLeavesTheTerminalsSizeAsItIs() async throws {
        let shown = try await Shown()
        defer { shown.close() }
        #expect(shown.pane.terminalView.frame == shown.before.frame)
        shown.mac.now += .seconds(1)
        shown.pane.answer(allow: false)
        shown.window.contentView?.layoutSubtreeIfNeeded()
        #expect(shown.pane.terminalView.frame == shown.before.frame)
        #expect(shown.session.resizes == shown.before.resizes)
    }
}
