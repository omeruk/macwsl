import SwiftUI

/// The question whether a pane's program may write the clipboard, over the pane, whose terminal
/// keeps its size. No key answers it until the user has clicked its text, because the program
/// chooses the moment at which it appears, and the user may be typing then. A click counts only
/// once the question has been visible for a second (`PaneController.takesAnswer`).
struct ClipboardQuestionView: View {
    let pane: PaneController
    let question: ClipboardWrites.Question
    @FocusState private var hasKeys: Bool
    @Environment(\.chrome) private var chrome

    var body: some View {
        let hint = Text("clipboard: enlarge the pane").chromeStyle(chrome.accent, lines: nil)
            .onAppear { pane.visibilityChanged() }
        // All of the text or the hint: nobody sees what lies below the edge of one that scrolls.
        ViewThatFits(in: .horizontal) {
            ViewThatFits(in: .vertical) {
                box.fixedSize(horizontal: false, vertical: true)
                hint
            }
            .frame(minWidth: 200, idealWidth: 200, maxWidth: 560)  // Room for both buttons.
            hint
        }
        .background(chrome.background.color, ignoresSafeAreaEdges: [])
        // A sheet or another window may have covered it until now.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
            if $0.object as? NSWindow === pane.terminalView.window { pane.visibilityChanged() }
        }
    }

    private var box: some View {
        Box(
            title: "clipboard", titleColor: chrome.text,
            borderColor: hasKeys ? chrome.accent : chrome.lineStrong
        ) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(request).chromeStyle(chrome.text, lines: nil)
                    if !question.text.isEmpty {
                        Text(question.preview.text).chromeStyle(chrome.accent, lines: nil)
                    }
                    if !question.preview.isWhole {
                        Text("This is only the beginning of the text.")
                            .chromeStyle(chrome.textSecondary, lines: nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusable(question.takesKeys)
                .focusEffectDisabled()
                .focused($hasKeys)
                // The first click makes it focusable, which it is only after the update.
                .onChange(of: question.takesKeys) { hasKeys = question.takesKeys }
                // Only here: Return on Don't Allow would move up to the whole box and allow.
                .onKeyPress(.return) { answer(allow: true) }
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    Button("Don't Allow") { pane.answer(allow: false) }
                    Button("Allow") { pane.answer(allow: true) }
                }
            }
        }
        .padding(.top, 8)  // Its title would lie under the pane's.
        .contentShape(Rectangle())
        .onTapGesture {
            pane.questionClicked()
            hasKeys = pane.clipboard.question?.takesKeys == true
        }
        .onKeyPress(.escape) { answer(allow: false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(request)
        .onAppear { pane.visibilityChanged() }
    }

    private func answer(allow: Bool) -> KeyPress.Result {
        guard question.takesKeys else { return .ignored }
        pane.answer(allow: allow)
        return .handled
    }

    /// Names the pane as maw knows it, never by the title that its program has set.
    var request: String {
        let name = ReportedText.shown(pane.displayName)
        return question.text.isEmpty
            ? "A program in \(name) wants to clear the clipboard."
            : "A program in \(name) wants to write \(PaneController.bytes(of: question.text)) "
                + "to the clipboard:"
    }
}
