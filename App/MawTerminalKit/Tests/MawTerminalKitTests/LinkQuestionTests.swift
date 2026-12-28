import AppKit
import MawProtocol
import Testing

@testable import MawTerminalKit

/// The question before a link opens: what it says, and that it fits its window.
@MainActor
@Suite struct LinkQuestionTests {
    /// The window's model with one Linux pane, and the host that is asked.
    func window(mac: FakeMac) throws -> (WindowModel, WindowModelTests.FakeHost, PaneController) {
        let (model, host, _) = WindowModelTests().window(mac: mac) { _ in
            let session = PaneControllerTests.IdleSession()
            session.origin = TerminalEscapePolicyTests.ubuntu
            return session
        }
        return (model, host, try #require(model.focusedPane))
    }

    /// All of it, also of the longest link that may open.
    @Test func itNamesWhatOpens() async throws {
        let clicker = try TerminalEscapePolicyTests.Clicker()
        try clicker.write("a\u{202E}b.txt")
        let mac = clicker.mac
        let (model, host, pane) = try window(mac: mac)
        defer { model.shutDown() }
        let longest = "https://example.com/" + String(repeating: "a", count: 2_028)
        for link in [longest, "/mnt/mac", "/mnt/mac/a\u{202E}b.txt"] {
            pane.linkClicked(link)
            await pane.opening?.value
        }
        #expect(
            host.questions.map(\.message)
                == ["Open this link?", "Open this folder?", "Open this file?"])
        #expect(
            host.questions.map(\.text)
                == [longest, clicker.home, clicker.home + "/a?b.txt"])
        #expect(mac.opened.isEmpty)
        host.answer = true
        pane.linkClicked("https://example.com/a")
        await pane.opening?.value
        #expect(mac.opened == [.url("https://example.com/a")])
    }

    /// A URL can be longer than what the box shows at once, and end with the host that counts. A
    /// long host keeps its end, which names its owner.
    @Test func itNamesTheHostOrTheFileApart() async throws {
        let clicker = try TerminalEscapePolicyTests.Clicker()
        try clicker.write("a\u{202E}b.txt")
        let (model, host, pane) = try window(mac: clicker.mac)
        defer { model.shutDown() }
        let hidden = "https://accounts.google.com%2F" + String(repeating: "a", count: 400)
        let labels = String(repeating: "label.", count: 300)
        for link in [
            hidden + "@example.org/x", "https://example.com:8080/a",
            "https://" + labels + "example.org", "mailto:a@example.com", "/mnt/mac/a\u{202E}b.txt",
        ] {
            pane.linkClicked(link)
            await pane.opening?.value
        }
        let targets = [
            "example.org", "example.com", String((labels + "example.org").suffix(256)), nil,
            "a?b.txt",
        ]
        #expect(
            host.questions.map(\.detail)
                == targets.map {
                    ($0.map { "It leads to \($0). " } ?? "")
                        + "The text in the pane can say something else."
                })
    }

    /// The pane can close while the daemon has not answered yet.
    @Test func aClosedPaneAsksNothing() async throws {
        let mac = FakeMac()
        let (model, host, pane) = try window(mac: mac)
        defer { model.shutDown() }
        host.answer = true
        mac.holdsAnswers = true
        pane.linkClicked("https://example.com")
        let opening = pane.opening
        #expect(await waitUntil(seconds: 10) { mac.asked.count == 1 })
        model.closePane(pane.id, confirm: false)
        mac.answerAll()
        await opening?.value
        #expect(host.questions.isEmpty && mac.opened.isEmpty)
    }

    /// The longest link can be read to its end, and both buttons stay in a window that is no
    /// higher than for a short one.
    @Test func theLongestLinkLeavesTheButtonsInTheWindow() throws {
        func alert(_ text: String) -> NSAlert {
            let alert = TerminalWindowController.alert(
                for: Confirmation(
                    message: "Open this link?", detail: String(repeating: "W", count: 320),
                    confirmTitle: "Open", text: text))
            alert.layout()
            return alert
        }
        let link = "https://example.com/" + String(repeating: "W", count: 2_028)
        let long = alert(link)
        #expect(long.window.frame.size == alert("https://example.com").window.frame.size)
        #expect(long.buttons.map(\.title) == ["Open", "Cancel"])
        let content = try #require(long.window.contentView)
        for button in long.buttons {
            #expect(content.bounds.contains(button.convert(button.bounds, to: content)))
        }
        let box = try #require(long.accessoryView as? NSScrollView)
        let text = try #require(box.documentView as? NSTextView)
        #expect(text.string == link && text.isSelectable && !text.isEditable)
        let manager = try #require(text.layoutManager)
        let container = try #require(text.textContainer)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        #expect(used.width <= box.contentSize.width)
        #expect(text.frame.height >= used.height && used.height > box.contentSize.height)
        // Its scroller shows that there is more, also while nobody scrolls.
        let scroller = try #require(box.verticalScroller)
        #expect(box.scrollerStyle == .legacy && !box.autohidesScrollers && !scroller.isHidden)
        #expect(scroller.knobProportion < 1)
        // With the longest host in the text above it, the question is less high than any screen.
        #expect(long.window.frame.height < 500)
    }
}
