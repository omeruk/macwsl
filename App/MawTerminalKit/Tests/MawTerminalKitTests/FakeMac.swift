import Foundation
import MawCore
import MawProtocol
import MawXPC
import os

@testable import MawTerminalKit

/// What the escape sequences of a pane can reach on the Mac, replaced: no test writes the user's
/// clipboard, opens anything, or asks a daemon.
@MainActor
final class FakeMac {
    /// The daemon's answer to each request, unless `holdsAnswers`.
    var answer: Result<MacAccess, MawError> = .success(.allowed(home: "/Users/ayse", folders: nil))
    /// The distributions the daemon was asked about, in order.
    private(set) var asked: [DistroName] = []
    /// Whether each request waits for `answerAll()`.
    var holdsAnswers = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// The texts written to the clipboard, in order.
    private(set) var written: [String] = []
    var takesTheText = true
    /// The items opened, in order.
    private(set) var opened: [OpenItem] = []
    /// macOS's reason why it opens nothing, if it does not.
    var openFailure: String?
    /// For each check of a file, whether it ran on the main thread.
    let checksOnTheMainThread = OSAllocatedUnfairLock(initialState: [Bool]())
    /// The time that the pane reads; a test moves it.
    var now = ContinuousClock.now
    private var notices: [AsyncStream<Void>.Continuation] = []

    var reach: MacReach {
        let examine = MacReach().examine
        return MacReach(
            access: { [self] name async throws(MawError) in try await access(of: name).get() },
            writeClipboard: { [self] text in
                if takesTheText { written.append(text) }
                return takesTheText
            },
            examine: { [checksOnTheMainThread] path, share in
                checksOnTheMainThread.withLock { $0.append(pthread_main_np() != 0) }
                return examine(path, share)
            },
            open: { [self] item in
                if openFailure == nil { opened.append(item) }
                return openFailure
            },
            now: { [self] in now },
            noticeTime: { [self] in
                let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
                notices.append(continuation)
                for await _ in stream { return }
            })
    }

    private func access(of name: DistroName) async -> Result<MacAccess, MawError> {
        asked.append(name)
        if holdsAnswers {
            await withCheckedContinuation { waiting.append($0) }
        }
        return answer
    }

    /// Lets every request that waits go on with `answer`, and each later one at once, so that a
    /// request that a test does not expect fails the test and does not hang it.
    func answerAll() {
        holdsAnswers = false
        for request in waiting { request.resume() }
        waiting = []
    }

    /// Ends the time for which a notice is shown.
    func endNotices() {
        for notice in notices { notice.yield() }
    }
}
