import CoreFoundation
import Foundation
import MawProtocol
import Testing
import os

@testable import MawDaemonKit

/// docs/decisions/0026-clipboard-and-open.md, decision 5. Every instant comes from the test.
@Suite struct SessionGateTests {
    static let start = ContinuousClock.now
    static let unlocked = SessionReading(screenLocked: false, onConsole: true)
    static let locked = SessionReading(screenLocked: true, onConsole: true)

    func at(_ milliseconds: Int) -> ContinuousClock.Instant {
        Self.start + .milliseconds(milliseconds)
    }

    @Test func allowsAnUnlockedSessionOnTheConsole() {
        var gate = SessionGate(initial: Self.unlocked, now: at(0))
        #expect(gate.decide(Self.unlocked, now: at(1)) == (nil, nil))
    }

    @Test func refusesWhenTheKeySaysLocked() {
        var gate = SessionGate(initial: Self.unlocked, now: at(0))
        #expect(gate.decide(Self.locked, now: at(1)).refusal == .sessionLocked)
    }

    @Test func startsFromTheKeysState() {
        var gate = SessionGate(initial: Self.locked, now: at(0))
        #expect(gate.notifiedLocked)
        // The key went, but no unlock notification has come: still refused.
        #expect(gate.decide(Self.unlocked, now: at(1)).refusal == .sessionLocked)
    }

    /// On locking, the key came 118 ms before the notification; on unlocking, the notification
    /// came 17 to 75 ms before the key went (decision record 0026). Both gaps refuse.
    @Test func refusesThroughBothMeasuredGaps() {
        var gate = SessionGate(initial: Self.unlocked, now: at(0))
        // Locking: the key first.
        #expect(gate.decide(Self.locked, now: at(100)).refusal == .sessionLocked)
        gate.notified(locked: true, now: at(218))
        #expect(gate.decide(Self.locked, now: at(300)).refusal == .sessionLocked)
        // Unlocking: the notification first.
        gate.notified(locked: false, now: at(1_000))
        #expect(gate.decide(Self.locked, now: at(1_050)).refusal == .sessionLocked)
        #expect(gate.decide(Self.unlocked, now: at(1_075)).refusal == nil)
    }

    @Test func refusesWhenTheNotificationsSayLockedAndTheKeyIsGone() {
        var gate = SessionGate(initial: Self.unlocked, now: at(0))
        gate.notified(locked: true, now: at(10))
        #expect(gate.decide(Self.unlocked, now: at(20)).refusal == .sessionLocked)
    }

    @Test(arguments: [
        SessionReading(screenLocked: false, onConsole: false),
        SessionReading(screenLocked: false, onConsole: nil),
    ])
    func refusesASessionThatIsNotOnTheConsole(_ reading: SessionReading) {
        var gate = SessionGate(initial: Self.unlocked, now: at(0))
        #expect(gate.decide(reading, now: at(1)).refusal == .notOnConsole)
    }

    /// Without notifications, as in the test daemon, a session that started locked is
    /// unlocked by the next reading, and a disagreement is never logged.
    @Test func followsTheReadingsAloneWithoutNotifications() {
        var gate = SessionGate(initial: Self.locked, now: at(0), followsNotifications: false)
        #expect(gate.decide(Self.locked, now: at(1)) == (.sessionLocked, nil))
        #expect(gate.decide(Self.unlocked, now: at(10_000)) == (nil, nil))
        #expect(gate.decide(Self.locked, now: at(20_000)) == (.sessionLocked, nil))
        #expect(
            gate.decide(SessionReading(screenLocked: false, onConsole: false), now: at(30_000))
                == (.notOnConsole, nil))
    }

    @Test func refusesWithoutASessionDictionary() {
        var gate = SessionGate(initial: nil, now: at(0))
        #expect(gate.decide(nil, now: at(1)).refusal == .notOnConsole)
    }

    /// A disagreement of 5 seconds or more is logged once; a shorter one, as in the measured
    /// gaps, is not.
    @Test func logsALastingDisagreementOnce() {
        var gate = SessionGate(initial: Self.unlocked, now: at(0))
        gate.notified(locked: true, now: at(1_000))
        #expect(gate.decide(Self.unlocked, now: at(5_999)).logLine == nil)
        let line = gate.decide(Self.unlocked, now: at(6_000)).logLine
        #expect(line?.contains("the screen lock key is absent") == true)
        #expect(gate.decide(Self.unlocked, now: at(9_000)).logLine == nil)
        // Agreement ends the episode; a new disagreement is logged again.
        gate.notified(locked: false, now: at(10_000))
        #expect(gate.decide(Self.unlocked, now: at(10_001)).logLine == nil)
        #expect(
            gate.decide(Self.locked, now: at(15_001)).logLine?.contains("key says locked") == true)
    }

    @Test func agreementAtARequestRestartsTheCount() {
        var gate = SessionGate(initial: Self.unlocked, now: at(0))
        #expect(gate.decide(Self.unlocked, now: at(4_000)).logLine == nil)
        #expect(gate.decide(Self.locked, now: at(8_999)).logLine == nil)
        #expect(gate.decide(Self.locked, now: at(9_000)).logLine != nil)
    }

    final class Reader: SessionReader, @unchecked Sendable {
        let lock = OSAllocatedUnfairLock()
        var reading: SessionReading? = SessionGateTests.unlocked
        func read() -> SessionReading? { lock.withLock { reading } }
    }

    final class Clock: @unchecked Sendable {
        let lock = OSAllocatedUnfairLock()
        var instant = SessionGateTests.start
        var now: ContinuousClock.Instant { lock.withLock { instant } }
        func advance(_ duration: Duration) { lock.withLock { instant += duration } }
    }

    @Test func checksEachRequestAndLogsThroughTheDaemonLog() {
        let reader = Reader()
        let clock = Clock()
        let lines = LogLines()
        let session = MacSession(reader: reader, log: lines.log, now: { clock.now })
        #expect(session.check() == nil)
        session.notified(locked: true)
        #expect(session.check() == .sessionLocked)
        clock.advance(.seconds(5))
        #expect(session.check() == .sessionLocked)
        #expect(lines.count(containing: "the screen lock key is absent") == 1)
        reader.lock.withLock { reader.reading = nil }
        #expect(session.check() == .notOnConsole)
    }

    @Test(arguments: [
        ("unlocked", SessionReading(screenLocked: false, onConsole: true)),
        ("locked\n", SessionReading(screenLocked: true, onConsole: true)),
        ("notOnConsole", SessionReading(screenLocked: false, onConsole: false)),
    ])
    func readsTheTestDaemonsStateFile(_ word: String, _ expected: SessionReading) throws {
        let file = FileManager.default.temporaryDirectory.appending(
            path: "maw-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(word.utf8).write(to: file)
        #expect(SessionStateFileReader(path: file.path).read() == expected)
    }

    @Test func refusesWithoutTheStateFileOrWithAnotherWord() throws {
        let file = FileManager.default.temporaryDirectory.appending(
            path: "maw-session-\(UUID().uuidString)")
        #expect(SessionStateFileReader(path: file.path).read() == nil)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("open".utf8).write(to: file)
        #expect(SessionStateFileReader(path: file.path).read() == nil)
    }

    /// The real observers, with names of the test's own: the real lock notifications are never
    /// posted, since other applications would see them. Distributed notifications arrive
    /// through the run loop of the thread that registered the observers, so a thread of the
    /// test registers them and runs its run loop, as `mawd`'s main thread does.
    @Test(.timeLimit(.minutes(1))) func observesTheLockNotificationsByName() async throws {
        let prefix = "dev.maw.test.\(UUID().uuidString)"
        let received = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let registered = OSAllocatedUnfairLock<ScreenLockMonitor?>(initialState: nil)
        let stop = OSAllocatedUnfairLock(initialState: false)
        let queue = OperationQueue()
        let thread = Thread {
            let monitor = ScreenLockMonitor(
                lockedName: prefix + ".locked", unlockedName: prefix + ".unlocked", queue: queue
            ) { locked in received.withLock { $0.append(locked) } }
            registered.withLock { $0 = monitor }
            while !stop.withLock({ $0 }) {
                _ = CFRunLoopRunInMode(.defaultMode, 0.05, false)
            }
            registered.withLock { $0 = nil }
        }
        thread.start()
        defer { stop.withLock { $0 = true } }
        // Bounded waits for each state, never for a fixed time.
        func wait(until condition: @escaping @Sendable () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }
        #expect(await wait { registered.withLock { $0 != nil } })
        let center = DistributedNotificationCenter.default()
        center.postNotificationName(
            Notification.Name(prefix + ".locked"), object: nil, userInfo: nil,
            deliverImmediately: true)
        #expect(await wait { received.withLock { $0 } == [true] })
        center.postNotificationName(
            Notification.Name(prefix + ".unlocked"), object: nil, userInfo: nil,
            deliverImmediately: true)
        #expect(await wait { received.withLock { $0 } == [true, false] })
    }
}
