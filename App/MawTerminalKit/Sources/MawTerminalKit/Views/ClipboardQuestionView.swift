import SwiftUI

/// The question whether a pane's program may write the clipboard, over the pane's terminal, whose
/// size it leaves as it is. No key answers it until the user has clicked its text, because the
/// program chooses the moment at which it appears, and the user may be typing then. A click counts
/// only once the question has been visible for a second (`PaneController.takesAnswer`).
struct ClipboardQuestionView: View {
    let pane: PaneController
    let question: ClipboardWrites.Question
    @FocusState private var hasKeys: Bool
    @Environment(\.chrome) private var chrome

    var body: some View {
        Box(
            title: "clipboard", titleColor: chrome.text,
            borderColor: hasKeys ? chrome.accent : chrome.lineStrong
        ) {
            VStack(alignment: .leading, spacing: 10) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(request).chromeStyle(chrome.text)
                        if !question.text.isEmpty {
                            Text(question.preview.text).chromeStyle(chrome.accent)
                        }
                        if !question.preview.isWhole {
                            Text("This is only the beginning of the text.")
                                .chromeStyle(chrome.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    Button("Don't Allow") { pane.answer(allow: false) }
                    Button("Allow") { pane.answer(allow: true) }
                }
            }
        }
        .frame(maxWidth: 560, maxHeight: 190)
        .background(chrome.background.color, ignoresSafeAreaEdges: [])
        .contentShape(Rectangle())
        .onTapGesture {
            pane.questionClicked()
            hasKeys = pane.clipboard.question?.takesKeys == true
        }
        .focusable(question.takesKeys)
        .focusEffectDisabled()
        .focused($hasKeys)
        // The first click makes it focusable, which it is only after the update.
        .onChange(of: question.takesKeys) { hasKeys = question.takesKeys }
        .onKeyPress(.return) { answer(allow: true) }
        .onKeyPress(.escape) { answer(allow: false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(request)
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
