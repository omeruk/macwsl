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
    /// Whether macOS holds each opening until `endOpenings()`.
    var holdsOpenings = false
    private(set) var openings: [AsyncStream<Void>.Continuation] = []
    /// For each check of a file, whether it ran on the main thread.
    let checksOnTheMainThread = OSAllocatedUnfairLock(initialState: [Bool]())
    /// What macOS does before each check of a file, on the thread of the check.
    var beforeCheck: @Sendable () -> Void = {}
    /// The pauses under way, which `endPauses(_:)` ends, and how many have ended so.
    private var pauses: [AsyncStream<Void>.Continuation] = []
    private var endedPauses = 0
    private var notices: [AsyncStream<Void>.Continuation] = []
    /// The minutes under way that macOS has for a file or an opening.
    private var limits: [AsyncStream<Void>.Continuation] = []

    var reach: MacReach {
        let examine = MacReach().examine
        return MacReach(
            access: { [self] name async throws(MawError) in try await access(of: name).get() },
            writeClipboard: { [self] text in
                if takesTheText { written.append(text) }
                return takesTheText
            },
            examine: { [checksOnTheMainThread, beforeCheck] path, share in
                checksOnTheMainThread.withLock { $0.append(pthread_main_np() != 0) }
                beforeCheck()
                return examine(path, share)
            },
            open: { [self] item in
                if holdsOpenings { await wait { openings.append($0) } }
                if openFailure == nil { opened.append(item) }
                return openFailure
            },
            pause: { [self] length in
                switch length {
                case .milliseconds(100):
                    await wait { pauses.append($0) }
                    if !Task.isCancelled { endedPauses += 1 }
                case .seconds(60): await wait { limits.append($0) }
                default: await wait { notices.append($0) }
                }
            })
    }

    /// Returns once the continuation that `add` gets is resumed, or the task is cancelled.
    private func wait(_ add: (AsyncStream<Void>.Continuation) -> Void) async {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        add(continuation)
        for await _ in stream { return }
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

    /// Ends `count` pauses, one after the other, as each begins. A question takes an answer after
    /// eleven: the first does not count, and ten make its second.
    func endPauses(_ count: Int) async {
        for _ in 0..<count {
            let ended = endedPauses
            await turn {
                guard endedPauses == ended else { return true }
                for pause in pauses { pause.yield() }
                pauses = []
                return false
            }
        }
    }

    /// Lets other tasks run until `condition` holds. The bound counts turns, not time.
    private func turn(until condition: () -> Bool) async {
        var turns = 0
        while !condition(), turns < 100 {
            await Task.yield()
            turns += 1
        }
    }

    /// Ends the time for which a notice is shown, once it has begun.
    func endNotices() async {
        await turn { !notices.isEmpty }
        for notice in notices { notice.yield() }
    }

    /// Ends the minute that macOS has for the step under way, once it has begun.
    func endLimit() async {
        await turn { !limits.isEmpty }
        for limit in limits { limit.yield() }
        limits = []
    }

    /// Lets macOS go on with every opening that it holds, and with each later one at once.
    func endOpenings() {
        holdsOpenings = false
        for opening in openings { opening.yield() }
    }
}
