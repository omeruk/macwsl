import Foundation
import MawCore
import MawProtocol
import Testing

@testable import MawTerminalKit

/// What a program in a pane may write to the clipboard (OSC 52), with the sequence fed to the
/// pane's terminal (docs/decisions/0033-terminal-escape-policy.md).
extension TerminalEscapePolicyTests {
    nonisolated static let ubuntu = SessionOrigin.distribution(try! DistroName("Ubuntu-24.04"))

    /// A pane that is on screen, whose program writes the clipboard.
    @MainActor
    final class Writer {
        let mac = FakeMac()
        private(set) var session = PaneControllerTests.IdleSession()
        let pane: PaneController
        var setting: ClipboardWriteSetting

        init(in origin: SessionOrigin = ubuntu, _ setting: ClipboardWriteSetting = .ask) {
            self.setting = setting
            session.origin = origin
            pane = PaneController(
                profile: .localShell("/bin/sh"), session: session, mac: mac.reach)
            pane.clipboardSetting = { [unowned self] in self.setting }
            pane.isVisible = true
        }

        func feed(_ content: Data) {
            print("\u{1B}]52;c;\(content.base64EncodedString())\u{07}")
        }

        /// What the pane's program prints, as its session gives it to the pane.
        func print(_ text: String) {
            session.delegate?.session(session, didReceive: ArraySlice(text.utf8))
        }

        /// The program ends with an error, and the user presses Enter for a new session.
        func startNewSession() {
            let next = PaneControllerTests.IdleSession()
            next.origin = session.origin
            pane.makeSession = { _ in next }
            pane.session(session, didTerminateWith: .exited(1))
            pane.send(source: pane.terminalView, data: [0x0D])
            session = next
        }

        /// Writes `text` and waits for the daemon's answer, if it was asked.
        func write(_ text: String) async {
            feed(Data(text.utf8))
            await settle()
        }

        func settle() async {
            await pane.clipboard.request?.value
        }

        /// Answers the question once it takes an answer, and waits for the daemon's.
        func answer(allow: Bool) async {
            await mac.endPauses(11)
            pane.answer(allow: allow)
            await settle()
        }

        func expectRefused(_ reason: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(mac.written.isEmpty, sourceLocation: sourceLocation)
            #expect(pane.clipboard.question == nil, sourceLocation: sourceLocation)
            #expect(
                pane.notice == "clipboard not written: \(reason)", sourceLocation: sourceLocation)
        }
    }

    // MARK: Which rules hold

    /// Whatever the setting, the daemon's refusal counts in a Linux pane, and nothing is asked.
    @Test(arguments: [ClipboardWriteSetting.ask, .on])
    func osc52IsRefusedWhenInteropIsOff(_ setting: ClipboardWriteSetting) async {
        for (refusal, reason) in [
            (MacRefusal.switchedOff, "Mac programs are off for this distribution"),
            (.switchedOffInGuest, "interop is off in this distribution's /etc/maw.conf"),
            (.machineStopping, "the distribution does not run"),
            (.unreachable, "the distribution cannot reach the Mac now"),
        ] {
            let writer = Writer(setting)
            writer.mac.answer = .success(.refused(refusal))
            await writer.write("text")
            writer.expectRefused(reason)
        }
    }

    @Test func osc52IsRefusedWhileTheScreenIsLocked() async {
        for (refusal, reason) in [
            (MacRefusal.sessionLocked, "the screen is locked"),
            (.notOnConsole, "your session is not on the screen"),
        ] {
            let writer = Writer(.on)
            writer.mac.answer = .success(.refused(refusal))
            await writer.write("text")
            writer.expectRefused(reason)
        }
    }

    /// A daemon that cannot be asked, or that did not answer in time, is no permission.
    @Test func osc52IsRefusedWhenTheDaemonDoesNotAnswer() async {
        let writer = Writer(.on)
        writer.mac.answer = .failure(
            .daemonUnreachable(reason: "it did not answer within 5 seconds"))
        await writer.write("text")
        writer.expectRefused("maw's daemon could not be asked")
    }

    /// A Linux session that has not opened its distribution never counts as a local one.
    @Test func osc52IsRefusedBeforeTheDistributionHasOpened() async {
        let writer = Writer(in: .distribution(nil), .on)
        await writer.write("text")
        writer.expectRefused("the distribution has not opened yet")
        #expect(writer.mac.asked.isEmpty)
    }

    @Test func osc52InALocalPaneObeysOnlyTheSetting() async {
        let writer = Writer(in: .mac, .on)
        writer.mac.answer = .success(.refused(.sessionLocked))
        await writer.write("on")
        #expect(writer.mac.written == ["on"])
        writer.setting = .off
        await writer.write("off")
        #expect(
            writer.pane.notice == "clipboard not written: clipboard writes are off in the settings")
        writer.setting = .ask
        await writer.write("ask")
        #expect(writer.pane.clipboard.question?.text == "ask")
        #expect(writer.mac.written == ["on"] && writer.mac.asked.isEmpty)
    }

    /// The setting is looked at before the daemon is asked.
    @Test func osc52IsRefusedWhenItIsOffInTheSettings() async {
        let writer = Writer(.off)
        await writer.write("text")
        writer.expectRefused("clipboard writes are off in the settings")
        #expect(writer.mac.asked.isEmpty)
    }

    /// It is looked at again once the daemon has answered.
    @Test func osc52IsRefusedWhenItIsSwitchedOffWhileTheDaemonIsAsked() async {
        let writer = Writer()
        writer.mac.holdsAnswers = true
        writer.feed(Data("text".utf8))
        #expect(await waitUntil(seconds: 10) { writer.mac.asked.count == 1 })
        writer.setting = .off
        writer.mac.answerAll()
        await writer.settle()
        writer.expectRefused("clipboard writes are off in the settings")
    }

    /// A test that holds the main thread for long. The other tests need the main thread too, so CI
    /// runs this one after them.
    @MainActor
    @Suite struct Latency {
        /// 16 MiB pass, as for `pbcopy`, and one byte more is refused before anything is asked.
        @Test func osc52AboveTheLimitIsRefused() async {
            let writer = Writer(.on)
            writer.feed(Data(repeating: UInt8(ascii: "m"), count: 16_777_217))
            writer.expectRefused("the text is larger than 16 MiB")
            #expect(writer.mac.asked.isEmpty)
            writer.feed(Data(repeating: UInt8(ascii: "m"), count: 16_777_216))
            await writer.settle()
            #expect(writer.mac.written.map(\.utf8.count) == [16_777_216])
        }
    }

    @Test func osc52ThatIsNotUTF8IsRefused() {
        let writer = Writer(.on)
        writer.feed(Data([0x6D, 0xFF, 0xFE]))
        writer.expectRefused("the text is not valid UTF-8")
        #expect(writer.mac.asked.isEmpty)
    }

    @Test func osc52MacOSDoesNotTakeIsReported() async {
        let writer = Writer(.on)
        writer.mac.takesTheText = false
        await writer.write("text")
        writer.expectRefused("macOS did not take it")
    }

    /// Neither a request to read the clipboard nor its answer reaches anything.
    @Test func osc52CannotReadTheClipboard() async {
        for origin in [SessionOrigin.mac, Self.ubuntu] {
            let writer = Writer(in: origin, .on)
            writer.pane.terminalView.feed(text: "\u{1B}]52;c;?\u{07}\u{1B}]52;c;?\u{1B}\\")
            await writer.settle()
            #expect(writer.session.input.isEmpty)
            #expect(writer.mac.written.isEmpty && writer.mac.asked.isEmpty)
        }
    }

    // MARK: What the border says

    @Test func osc52ShowsANoticeWithTheByteCount() async {
        let writer = Writer(.on)
        for (text, notice) in [
            ("ğü", "copied 4 bytes"), ("a", "copied 1 byte"), ("", "clipboard cleared"),
        ] {
            await writer.write(text)
            #expect(writer.pane.notice == notice)
        }
        #expect(writer.mac.written == ["ğü", "a", ""])
        await writer.mac.endNotices()
        #expect(await waitUntil(seconds: 10) { writer.pane.notice == nil })
    }

    // MARK: The question

    /// The question is about exactly the text that is written, however it is shown, and names
    /// the pane as maw knows it, not by the title that the program chose.
    @Test func osc52WritesExactlyTheTextOfTheQuestion() async throws {
        let writer = Writer()
        let text = "rm -rf ~\n\u{202E}\u{1B}[31m" + String(repeating: "ğ", count: 200)
        writer.pane.session(writer.session, didChangeTitle: "System Settings")
        await writer.write(text)
        let question = try #require(writer.pane.clipboard.question)
        #expect(question.preview.text.hasPrefix("rm -rf ~???[31mğğ"))
        #expect(question.preview.text.utf8.count <= 256 && !question.preview.isWhole)
        #expect(
            ClipboardQuestionView(pane: writer.pane, question: question).request
                == "A program in idle wants to write \(text.utf8.count) bytes to the clipboard:")
        #expect(writer.mac.written.isEmpty)
        await writer.answer(allow: true)
        #expect(writer.mac.written == [text] && writer.pane.clipboard.question == nil)
        #expect(writer.pane.notice == "copied \(text.utf8.count) bytes")
    }

    /// An empty text clears the clipboard, which the question says instead of `0 bytes`.
    @Test func osc52AsksBeforeItClearsTheClipboard() async throws {
        let writer = Writer()
        await writer.write("")
        let question = try #require(writer.pane.clipboard.question)
        #expect(
            ClipboardQuestionView(pane: writer.pane, question: question).request
                == "A program in idle wants to clear the clipboard.")
        await writer.answer(allow: true)
        #expect(writer.mac.written == [""])
    }

    /// The program chooses when the question appears, so a click counts only once it has been
    /// visible for a second, neither on a button nor on its text, which would give it the keys.
    /// Only the pauses count: output that holds the main thread hides the question meanwhile.
    @Test func osc52QuestionIgnoresClicksInItsFirstSecond() async {
        let writer = Writer()
        var focused = 0
        writer.pane.onFocus = { _ in focused += 1 }
        await writer.write("text")
        for _ in 0..<11 {
            writer.pane.answer(allow: true)
            writer.pane.answer(allow: false)
            writer.pane.questionClicked()
            #expect(writer.pane.clipboard.question?.takesKeys == false && focused == 0)
            #expect(writer.mac.asked.count == 1 && !writer.pane.clipboard.isDeclined)
            await writer.mac.endPauses(1)
        }
        writer.pane.questionClicked()
        #expect(writer.pane.clipboard.question?.takesKeys == true && focused == 1)
        writer.pane.answer(allow: true)
        await writer.settle()
        #expect(writer.mac.written == ["text"])
    }

    /// In a tab in the background, the second begins when the tab comes to the front, each time.
    /// When the tab leaves it, the terminal gets the keys again.
    @Test func osc52QuestionWaitsForItsTabToComeToTheFront() async {
        let writer = Writer()
        var returns = 0
        writer.pane.onKeysReturned = { returns += 1 }
        writer.pane.isVisible = false
        await writer.write("text")
        #expect(!writer.pane.takesAnswer && writer.pane.clipboard.quietTime == nil)
        for round in 1...2 {
            writer.pane.isVisible = true
            await writer.mac.endPauses(10)
            #expect(!writer.pane.takesAnswer)
            await writer.mac.endPauses(1)
            #expect(writer.pane.takesAnswer)
            writer.pane.questionClicked()
            #expect(writer.pane.clipboard.question?.takesKeys == true && returns == round - 1)
            writer.pane.isVisible = false
            #expect(!writer.pane.takesAnswer)
            #expect(writer.pane.clipboard.question?.takesKeys == false && returns == round)
        }
    }

    /// The daemon and the setting are asked once more after Allow.
    @Test func osc52IsRefusedWhenTheScreenLocksWhileTheQuestionIsOpen() async {
        let writer = Writer()
        await writer.write("text")
        writer.mac.answer = .success(.refused(.sessionLocked))
        await writer.answer(allow: true)
        #expect(writer.mac.asked.count == 2)
        writer.expectRefused("the screen is locked")
    }

    @Test func osc52IsRefusedWhenItIsSwitchedOffWhileTheQuestionIsOpen() async {
        for origin in [SessionOrigin.mac, Self.ubuntu] {
            let writer = Writer(in: origin)
            await writer.write("text")
            writer.setting = .off
            await writer.answer(allow: true)
            writer.expectRefused("clipboard writes are off in the settings")
        }
    }

    /// Don't Allow holds for the pane until its session ends or the setting becomes `on`.
    @Test func osc52StaysRefusedAfterDontAllow() async throws {
        let writer = Writer()
        await writer.write("text")
        await writer.answer(allow: false)
        #expect(writer.pane.notice == "clipboard writes refused until this session ends")
        await writer.write("again")
        writer.expectRefused("you did not allow it in this session")
        #expect(writer.mac.asked.count == 1)
        writer.startNewSession()
        await writer.write("in a new session")
        #expect(writer.pane.session === writer.session && writer.session.isRunning)
        #expect(writer.pane.clipboard.question?.text == "in a new session")
    }

    /// The first second of a question that has gone does not count for the next one.
    @Test func osc52QuestionOfANewSessionHasItsOwnFirstSecond() async {
        let writer = Writer()
        await writer.write("text")
        await writer.mac.endPauses(10)
        writer.startNewSession()
        await writer.write("in a new session")
        await writer.mac.endPauses(10)
        #expect(writer.pane.clipboard.question != nil && !writer.pane.takesAnswer)
        await writer.mac.endPauses(1)
        #expect(writer.pane.takesAnswer)
    }

    // MARK: Several writes

    @Test func osc52WritesWhileAQuestionIsOpenAreDropped() async {
        let writer = Writer()
        await writer.write("first")
        await writer.write("second")
        #expect(writer.pane.clipboard.question?.text == "first" && writer.mac.asked.count == 1)
        await writer.answer(allow: true)
        #expect(writer.mac.written == ["first"])
    }

    /// A text that the user has not seen cannot take the place of the one that they allowed.
    @Test func osc52WritesAfterAllowAreDroppedUntilTheTextIsWritten() async {
        let writer = Writer()
        await writer.write("allowed")
        writer.mac.holdsAnswers = true
        await writer.mac.endPauses(11)
        writer.pane.answer(allow: true)
        #expect(await waitUntil(seconds: 10) { writer.mac.asked.count == 2 })
        writer.feed(Data("later".utf8))
        #expect(writer.pane.clipboard.isWriting && writer.pane.clipboard.checked == nil)
        writer.mac.answerAll()
        await writer.settle()
        #expect(writer.mac.written == ["allowed"] && writer.mac.asked.count == 2)
    }

    /// A program that writes in a loop causes one request at a time, and its last text arrives.
    @Test(arguments: [ClipboardWriteSetting.ask, .on])
    func osc52InALoopAsksOnceAndTakesTheNewestText(_ setting: ClipboardWriteSetting) async {
        let writer = Writer(setting)
        writer.mac.holdsAnswers = true
        for index in 0..<100 { writer.feed(Data("text \(index)".utf8)) }
        #expect(await waitUntil(seconds: 10) { !writer.mac.asked.isEmpty })
        for index in 100..<200 { writer.feed(Data("text \(index)".utf8)) }
        writer.mac.answerAll()
        await writer.settle()
        #expect(writer.mac.asked.count == 1)
        #expect(writer.pane.clipboard.question?.text == (setting == .ask ? "text 199" : nil))
        #expect(writer.mac.written == (setting == .on ? ["text 199"] : []))
    }

    // MARK: The end of the session

    enum Ending: CaseIterable { case ends, fails, closes, isReplaced }

    static func end(_ writer: Writer, _ ending: Ending) {
        let (pane, session) = (writer.pane, writer.session)
        switch ending {
        case .ends: pane.session(session, didTerminateWith: .exited(1))
        case .fails: pane.session(session, didFailWith: .failed(message: "gone", suggestion: nil))
        case .closes: pane.terminate()
        case .isReplaced:
            pane.session(
                session, didFallBackTo: PaneControllerTests.IdleSession(), notice: nil)
        }
    }

    @Test(arguments: Ending.allCases)
    func osc52QuestionGoesWithItsSession(_ ending: Ending) async {
        let writer = Writer()
        await writer.write("text")
        Self.end(writer, ending)
        #expect(writer.pane.clipboard.question == nil)
        await writer.answer(allow: true)
        #expect(writer.mac.written.isEmpty)
    }

    /// The same when the daemon's answer comes only then, before the question or after Allow.
    @Test(arguments: Ending.allCases, [false, true])
    func osc52WritesNothingAfterItsSession(_ ending: Ending, allowed: Bool) async {
        let writer = Writer(allowed ? .ask : .on)
        if allowed { await writer.write("text") }
        writer.mac.holdsAnswers = true
        if allowed {
            await writer.mac.endPauses(11)
            writer.pane.answer(allow: true)
        } else {
            writer.feed(Data("text".utf8))
        }
        #expect(await waitUntil(seconds: 10) { writer.mac.asked.count == (allowed ? 2 : 1) })
        let request = writer.pane.clipboard.request
        Self.end(writer, ending)
        writer.mac.answerAll()
        await request?.value
        #expect(writer.mac.written.isEmpty && writer.pane.clipboard.question == nil)
    }

    /// What the program printed last can be on its way when its pane closes.
    @Test(arguments: [Ending.closes, .isReplaced], [SessionOrigin.mac, ubuntu])
    func osc52ThatArrivesAfterItsSessionIsDropped(_ ending: Ending, _ origin: SessionOrigin) async {
        let writer = Writer(in: origin, .on)
        Self.end(writer, ending)
        await writer.write("text")
        #expect(writer.mac.written.isEmpty && writer.mac.asked.isEmpty)
    }

    /// The pane's own next line, such as `[exited 1]`, or the next session's output would
    /// otherwise end the write that its program had begun.
    @Test(arguments: Ending.allCases, [ClipboardWriteSetting.ask, .on])
    func osc52WithoutAnEndGoesWithItsSession(
        _ ending: Ending, _ setting: ClipboardWriteSetting
    ) async {
        for origin in [SessionOrigin.mac, Self.ubuntu] {
            let writer = Writer(in: origin, setting)
            writer.print("\u{1B}]52;c;dGV4dA==")
            Self.end(writer, ending)
            writer.pane.terminalView.feed(text: "\u{07}")
            await writer.settle()
            #expect(writer.mac.written.isEmpty && writer.mac.asked.isEmpty)
            #expect(writer.pane.clipboard.question == nil)
        }
    }
}
