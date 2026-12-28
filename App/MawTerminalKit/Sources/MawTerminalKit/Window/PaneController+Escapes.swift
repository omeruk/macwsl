import Foundation
import MawProtocol

/// The clipboard writes of a pane's session (OSC 52), from the request to the write.
struct ClipboardWrites {
    /// The question that lies over the pane, about exactly the text that Allow writes.
    struct Question: Equatable {
        static let previewLimit = 256

        let text: String
        /// Whether it has been visible for a second, before which no click counts: the program
        /// chooses when it appears, and can let it appear where the user is about to click.
        var takesAnswer = false
        /// Whether the user has given it the keys, by a click on its text.
        var takesKeys = false

        /// The start of the text, made safe to show, and whether that is all of it.
        var preview: (text: String, isWhole: Bool) {
            (
                DisplayableText.make(text, replacement: "?", byteLimit: Self.previewLimit),
                text.utf8.count <= Self.previewLimit
            )
        }
    }

    /// The newest text whose first checks run; a newer write takes its place.
    var checked: String?
    var question: Question?
    /// From Allow until the text is written.
    var isWriting = false
    /// After Don't Allow, until the session ends or the setting becomes `on`.
    var isDeclined = false
    /// The request to the daemon under way.
    var request: Task<Void, Never>?
    /// The question's first second, while the pane is on screen.
    var quietTime: Task<Void, Never>?
}

/// What a pane's program may do on the Mac with escape sequences
/// (docs/decisions/0033-terminal-escape-policy.md).
extension PaneController {
    /// A program wrote `content` to the clipboard with OSC 52. While a question is open, and
    /// from Allow until the write, another write is dropped: the user has not seen its text.
    func writeRequested(_ content: Data) {
        guard clipboard.question == nil, !clipboard.isWriting else { return }
        if let refusal = ClipboardRules.copyRefusal([UInt8](content)) {
            return refuseWrite(EscapeRefusal(refusal))
        }
        if let refusal = settingRefusal { return refuseWrite(refusal) }
        let isChecking = clipboard.checked != nil
        clipboard.checked = String(decoding: content, as: UTF8.self)
        guard !isChecking else { return }
        checkAccess { pane, refusal in
            guard let text = pane.clipboard.checked else { return }
            pane.clipboard.checked = nil
            if let refusal = refusal ?? pane.settingRefusal {
                pane.refuseWrite(refusal)
            } else if pane.clipboardSetting() == .on {
                pane.write(text)
            } else {
                pane.clipboard.question = ClipboardWrites.Question(text: text)
                pane.startQuietTime()
            }
        }
    }

    /// Whether the question takes an answer now.
    var takesAnswer: Bool { clipboard.question?.takesAnswer == true }

    /// The pane or its question came on screen or left it: the first second begins anew.
    func visibilityChanged() {
        returnKeys()
        startQuietTime()
    }

    /// Lets the question take an answer after eleven pauses of 100 ms, of which the first does not
    /// count: while output of the program holds the main thread, the question may not be drawn
    /// yet, and a click waits, but no more than one pause ends.
    private func startQuietTime() {
        clipboard.quietTime?.cancel()
        clipboard.question?.takesAnswer = false
        guard isVisible, clipboard.question != nil else { return }
        clipboard.quietTime = Task { [weak self, mac] in
            for _ in 0...10 { await mac.pause(.milliseconds(100)) }
            guard !Task.isCancelled else { return }
            self?.clipboard.question?.takesAnswer = true
        }
    }

    /// A click on the question's text gives it the keys, if it takes an answer.
    func questionClicked() {
        guard takesAnswer else { return }
        onFocus?(id)
        clipboard.question?.takesKeys = true
    }

    /// The user's answer. After Allow, the daemon is asked and the setting is read once more.
    func answer(allow: Bool) {
        guard takesAnswer, let text = clipboard.question?.text else { return }
        endQuestion()
        guard allow else {
            clipboard.isDeclined = true
            return showNotice("clipboard writes refused until this session ends")
        }
        clipboard.isWriting = true
        checkAccess { pane, refusal in
            pane.clipboard.isWriting = false
            if let refusal = refusal ?? pane.settingRefusal {
                pane.refuseWrite(refusal)
            } else {
                pane.write(text)
            }
        }
    }

    /// The session ended or was replaced: its question goes, and nothing is written for it. CAN
    /// drops a write without an end, which the pane's next line, such as `[exited 1]`, would end.
    func endClipboardWrites() {
        terminalView.feed(byteArray: [0x18])
        clipboard.request?.cancel()
        endQuestion()
        clipboard = ClipboardWrites()
    }

    private func endQuestion() {
        returnKeys()
        clipboard.quietTime?.cancel()
        clipboard.question = nil
    }

    /// If the question has the keys, the terminal gets them again.
    private func returnKeys() {
        guard clipboard.question?.takesKeys == true else { return }
        clipboard.question?.takesKeys = false
        onKeysReturned?()
    }

    private var settingRefusal: EscapeRefusal? {
        switch clipboardSetting() {
        case .off: EscapeRefusal("clipboard writes are off in the settings")
        case .ask where clipboard.isDeclined: EscapeRefusal("you did not allow it in this session")
        case .ask, .on: nil
        }
    }

    /// Goes on with the daemon's refusal, if any, unless the session has ended by then; in a
    /// local pane, whose session the daemon's rules do not concern, at once.
    private func checkAccess(_ next: @escaping @MainActor (PaneController, EscapeRefusal?) -> Void)
    {
        let origin = session.origin
        guard origin != .mac else { return next(self, nil) }
        clipboard.request = Task { [weak self, mac] in
            var refusal: EscapeRefusal?
            do throws(EscapeRefusal) {
                _ = try await mac.share(for: origin)
            } catch {
                refusal = error
            }
            guard let self, !Task.isCancelled else { return }
            next(self, refusal)
        }
    }

    private func refuseWrite(_ refusal: EscapeRefusal) {
        showNotice("clipboard not written: \(refusal.reason)")
    }

    private func write(_ text: String) {
        guard mac.writeClipboard(text) else {
            return refuseWrite(EscapeRefusal("macOS did not take it"))
        }
        showNotice(text.isEmpty ? "clipboard cleared" : "copied \(Self.bytes(of: text))")
    }

    static func bytes(of text: String) -> String {
        text.utf8.count == 1 ? "1 byte" : "\(text.utf8.count) bytes"
    }

    // MARK: Links

    /// The user clicked `link`. It is checked, asked about, and checked again by the rules of the
    /// session in which it was clicked; until that ends, another click does nothing.
    func linkClicked(_ link: String) {
        guard opening == nil else { return }
        let origin = session.origin
        opening = Task {
            if let refusal = await open(link, from: origin) {
                showNotice("link not opened: \(refusal)")
            }
            opening = nil
        }
    }

    /// Returns why the link was not opened, or `nil`, also when the user cancelled.
    private func open(_ link: String, from origin: SessionOrigin) async -> String? {
        do throws(EscapeRefusal) {
            let item = try await mac.item(for: link, from: origin)
            guard await confirmLink?(item) ?? false else { return nil }
            guard try await mac.item(for: link, from: origin) == item else {
                return "it leads to another file now"
            }
            return try await mac.inTime { [mac] in await mac.open(item) }
        } catch {
            return error.reason
        }
    }
}
