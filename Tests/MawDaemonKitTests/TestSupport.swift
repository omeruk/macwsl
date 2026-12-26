import Darwin
import Foundation
import MawCore
import MawDaemonKit
import MawProtocol
import MawXPC
import os

/// A clock that moves only when a test calls `advance(by:)`, so that timeouts of a minute
/// pass at once.
final class TestClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct Sleeper {
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let state = OSAllocatedUnfairLock(
        initialState: (
            now: Instant(offset: .zero), sleepers: [UUID: Sleeper](),
            whenCancelling: (@Sendable () -> Void)?.none
        ))

    /// Runs on the task that cancels a sleeping task, during the cancellation and before that
    /// task goes on, so that a test can see what the cancelling task did before it cancelled.
    var whenCancelling: (@Sendable () -> Void)? {
        get { state.withLock { $0.whenCancelling } }
        set { state.withLock { $0.whenCancelling = newValue } }
    }

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }

    /// The number of tasks sleeping on this clock.
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let resumeNow = state.withLock { state -> Bool in
                    if deadline <= state.now || Task.isCancelled { return true }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return false
                }
                if resumeNow {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume()
                    }
                }
            }
        } onCancel: {
            let (sleeper, hook) = state.withLock {
                ($0.sleepers.removeValue(forKey: id), $0.whenCancelling)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
            if sleeper != nil {
                hook?()
            }
        }
    }

    /// Moves the clock forward and wakes every sleeper whose deadline has passed.
    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now = state.now.advanced(by: duration)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers.removeValue(forKey: id) }
            return Array(due.values)
        }
        for sleeper in due {
            sleeper.continuation.resume()
        }
    }
}

/// Waits until `condition` holds, without depending on how long other tasks take. Fails
/// after 5,000 sleeps of 1 ms. It counts its sleeps instead of reading a clock: a stall of the
/// cooperative pool delays the sleeps as much as the work that the condition waits for, so it
/// cannot use the wait up (docs/known-limitations.md). The suites that use it have time limits.
func eventually(
    _ description: String = "the condition", _ condition: @Sendable () async -> Bool
) async throws {
    var sleeps = 0
    while !(await condition()) {
        guard sleeps < 5_000 else {
            throw TestFailure("\(description) did not become true within 5,000 sleeps of 1 ms")
        }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(1))
        sleeps += 1
    }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A machine that boots, and with `holdsStop` stops, when the test says so, and whose agent
/// connections are socket pairs.
final class FakeMachine: MachineHandle, @unchecked Sendable {
    let machine: MachineID
    let cpuCount = 2
    let memoryBytes: UInt64 = 1 << 30
    let kernelRelease: String? = "6.18.57-maw"
    let bootMilliseconds: UInt64? = 271
    let macShare: SharedDirectory?
    let unexpectedStops: AsyncStream<String>
    let idleTimeout: MawSettings.IdleTimeout?
    /// Reading it runs `whenActivityIsRead` first, once, on the reader's own thread.
    var activity: MachineActivity? {
        let hook = activityHook.withLock { hook in
            defer { hook = nil }
            return hook
        }
        hook?(counted)
        return counted
    }
    /// What happens at the next read of `activity`: the registry reads it on its actor, so it
    /// cannot have heard yet of a use that begins and ends then.
    var whenActivityIsRead: (@Sendable (MachineActivity) -> Void)? {
        get { activityHook.withLock { $0 } }
        set { activityHook.withLock { $0 = newValue } }
    }
    private let counted = MachineActivity()
    private let activityHook = OSAllocatedUnfairLock(
        initialState: (@Sendable (MachineActivity) -> Void)?.none)
    let startSettings: SettingsFile?
    let shareState: MacShareState?
    let featuresOff: [GuestFeature]
    private let access: MacAccess

    private let lock = OSAllocatedUnfairLock(
        initialState: (
            startCalls: 0, stopCalls: 0, connections: 0,
            release: CheckedContinuation<Void, Never>?(nil),
            released: false,
            stopRelease: CheckedContinuation<Void, Never>?(nil),
            stopReleased: false
        ))
    private let startError: MawError?
    private let holdsStart: Bool
    private let holdsStop: Bool
    private let stopContinuation: AsyncStream<String>.Continuation
    /// Records `<name>: starting`, `started`, `asked`, and `stopping`, in order.
    private let events: StopEvents?

    init(
        machine: MachineID, startError: MawError? = nil, holdsStart: Bool = false,
        holdsStop: Bool = false, macShare: SharedDirectory? = nil,
        idleTimeout: MawSettings.IdleTimeout? = nil, startSettings: SettingsFile? = nil,
        shareState: MacShareState? = nil, featuresOff: [GuestFeature] = [],
        access: MacAccess = .refused(.unreachable), events: StopEvents? = nil
    ) {
        self.events = events
        self.featuresOff = featuresOff
        self.access = access
        self.shareState = shareState
        self.machine = machine
        self.idleTimeout = idleTimeout
        self.startSettings = startSettings
        self.macShare = macShare
        self.startError = startError
        self.holdsStart = holdsStart
        self.holdsStop = holdsStop
        (unexpectedStops, stopContinuation) = AsyncStream.makeStream(of: String.self)
    }

    var startCalls: Int { lock.withLock { $0.startCalls } }
    var stopCalls: Int { lock.withLock { $0.stopCalls } }
    var connections: Int { lock.withLock { $0.connections } }
    var isWaitingToStart: Bool { lock.withLock { $0.release != nil } }
    var isWaitingToStop: Bool { lock.withLock { $0.stopRelease != nil } }

    func macAccess() async -> MacAccess { access }

    func start() async throws(MawError) {
        lock.withLock { $0.startCalls += 1 }
        events?.record("\(machine.name): starting")
        defer { events?.record("\(machine.name): started") }
        if holdsStart {
            await withCheckedContinuation { continuation in
                let releaseNow = lock.withLock { state -> Bool in
                    if state.released { return true }
                    state.release = continuation
                    return false
                }
                if releaseNow { continuation.resume() }
            }
        }
        if let startError {
            throw startError
        }
    }

    /// Lets a held start finish.
    func finishStart() {
        let continuation = lock.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            defer { state.release = nil }
            return state.release
        }
        continuation?.resume()
    }

    func openSessionConnection() async throws(MawError) -> OwnedDescriptor {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw .guestAgentUnavailable(reason: "socketpair failed")
        }
        close(fds[1])
        lock.withLock { $0.connections += 1 }
        return OwnedDescriptor(fds[0])
    }

    /// 412 MiB in use of 2 GiB.
    static let defaultSample = GuestSample(
        memoryTotalBytes: 2 << 30, memoryAvailableBytes: (2 << 30) - (412 << 20),
        ipv4Address: "192.168.64.3", defaultUser: "fatma")

    /// What `sample()` returns.
    let sampleResult = OSAllocatedUnfairLock(
        initialState: Result<GuestSample, MawError>.success(defaultSample))

    private let samples = OSAllocatedUnfairLock(
        initialState: (calls: 0, holds: false, held: [CheckedContinuation<Void, Never>]()))

    var sampleCalls: Int { samples.withLock { $0.calls } }

    /// Makes every `sample()` wait until `releaseSamples()`.
    func holdSamples() {
        samples.withLock { $0.holds = true }
    }

    func releaseSamples() {
        let held = samples.withLock { state in
            defer { state = (state.calls, false, []) }
            return state.held
        }
        for continuation in held {
            continuation.resume()
        }
    }

    func sample() async throws(MawError) -> GuestSample {
        await withCheckedContinuation { continuation in
            let resumeNow = samples.withLock { state -> Bool in
                state.calls += 1
                if !state.holds { return true }
                state.held.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
        return try sampleResult.withLock { $0 }.get()
    }

    static let unfinished = PackageAudit(packages: ["systemd"])
    var unfinishedPackages: PackageAudit? { Self.unfinished }

    private let stopQuestions = OSAllocatedUnfairLock(
        initialState: (
            answer: StopAnswer.notBusy, calls: 0, holds: false,
            held: [CheckedContinuation<Void, Never>](), powerKeyPresses: 0
        ))

    /// What `stopReadiness()` answers.
    var stopAnswer: StopAnswer {
        get { stopQuestions.withLock { $0.answer } }
        set { stopQuestions.withLock { $0.answer = newValue } }
    }
    /// How often the machine was asked whether it may be stopped.
    var stopQuestionCount: Int { stopQuestions.withLock { $0.calls } }
    var powerKeyPresses: Int { stopQuestions.withLock { $0.powerKeyPresses } }

    /// Makes every `stopReadiness()` wait until `releaseStopAnswers()`; its answer is the one
    /// of the moment when it was asked.
    func holdStopAnswers() {
        stopQuestions.withLock { $0.holds = true }
    }

    func releaseStopAnswers() {
        let held = stopQuestions.withLock { state in
            defer { (state.holds, state.held) = (false, []) }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }

    func stopReadiness() async -> StopAnswer {
        events?.record("\(machine.name): asked")
        let answer = stopAnswer
        await withCheckedContinuation { continuation in
            let resumeNow = stopQuestions.withLock { state -> Bool in
                state.calls += 1
                if !state.holds { return true }
                state.held.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
        return answer
    }

    func pressPowerKey() async throws(MawError) {
        stopQuestions.withLock { $0.powerKeyPresses += 1 }
    }

    private let clockChecks = OSAllocatedUnfairLock(
        initialState: (calls: 0, holds: false, held: [CheckedContinuation<Void, Never>]()))

    var clockCheckCalls: Int { clockChecks.withLock { $0.calls } }

    /// Makes every `checkClock()` wait until `releaseClockChecks()`.
    func holdClockChecks() {
        clockChecks.withLock { $0.holds = true }
    }

    func releaseClockChecks() {
        let held = clockChecks.withLock { state in
            defer { state = (state.calls, false, []) }
            return state.held
        }
        for continuation in held {
            continuation.resume()
        }
    }

    /// A clock 1 ms off, which the agent leaves.
    func checkClock() async -> Result<ClockAdjustment, MawError> {
        await withCheckedContinuation { continuation in
            let resumeNow = clockChecks.withLock { state -> Bool in
                state.calls += 1
                if !state.holds { return true }
                state.held.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
        return .success(ClockAdjustment(offsetNanoseconds: 1_000_000, adjusted: false))
    }

    func stop() async -> String {
        lock.withLock { $0.stopCalls += 1 }
        events?.record("\(machine.name): stopping")
        if holdsStop {
            await withCheckedContinuation { continuation in
                let releaseNow = lock.withLock { state -> Bool in
                    if state.stopReleased { return true }
                    state.stopRelease = continuation
                    return false
                }
                if releaseNow { continuation.resume() }
            }
        }
        stopContinuation.finish()
        return "stopped by the test"
    }

    /// Lets a held stop finish.
    func finishStop() {
        let continuation = lock.withLock { state -> CheckedContinuation<Void, Never>? in
            state.stopReleased = true
            defer { state.stopRelease = nil }
            return state.stopRelease
        }
        continuation?.resume()
    }

    /// Simulates the guest powering off or crashing.
    func crash(_ reason: String) {
        stopContinuation.yield(reason)
        stopContinuation.finish()
    }
}

/// Creates `FakeMachine`s and remembers them, newest last.
final class FakeFactory: Sendable {
    private let made = OSAllocatedUnfairLock(initialState: [FakeMachine]())
    private let configure: @Sendable (Int) -> (startError: MawError?, holdsStart: Bool)
    private let holdsStop: Bool
    private let macShare: SharedDirectory?
    private let idleTimeout: MawSettings.IdleTimeout?
    private let startSettings: SettingsFile?
    private let shareState: MacShareState?
    private let featuresOff: [GuestFeature]
    private let access: MacAccess
    private let events: StopEvents?

    /// - Parameter holdsStop: Whether every machine's stop waits for `finishStop()`.
    /// - Parameter macShare: What every machine reports as its share once it runs.
    /// - Parameter idleTimeout: Every machine's own idle timeout, as from its settings.
    init(
        holdsStop: Bool = false, macShare: SharedDirectory? = nil,
        idleTimeout: MawSettings.IdleTimeout? = nil, startSettings: SettingsFile? = nil,
        shareState: MacShareState? = nil, featuresOff: [GuestFeature] = [],
        access: MacAccess = .refused(.unreachable), events: StopEvents? = nil,
        _ configure: @escaping @Sendable (Int) -> (startError: MawError?, holdsStart: Bool) = {
            _ in (nil, false)
        }
    ) {
        self.events = events
        self.shareState = shareState
        self.featuresOff = featuresOff
        self.access = access
        self.holdsStop = holdsStop
        self.macShare = macShare
        self.idleTimeout = idleTimeout
        self.startSettings = startSettings
        self.configure = configure
    }

    var machines: [FakeMachine] { made.withLock { $0 } }

    var factory: MachineFactory {
        { [self] (machine: MachineID) throws(MawError) -> any MachineHandle in
            let index = made.withLock { $0.count }
            let (startError, holdsStart) = configure(index)
            let fake = FakeMachine(
                machine: machine, startError: startError, holdsStart: holdsStart,
                holdsStop: holdsStop, macShare: macShare, idleTimeout: idleTimeout,
                startSettings: startSettings, shareState: shareState, featuresOff: featuresOff,
                access: access, events: events)
            made.withLock { $0.append(fake) }
            return fake
        }
    }
}

/// Collects the leases that ended, with their reasons.
final class EndedLeases: Sendable {
    private let ended = OSAllocatedUnfairLock(initialState: [(Lease, String)]())

    var all: [(Lease, String)] { ended.withLock { $0 } }

    var handler: @Sendable (Lease, String) -> Void {
        { [ended] lease, reason in ended.withLock { $0.append((lease, reason)) } }
    }
}

/// Collects the daemon's log lines.
final class LogLines: Sendable {
    private let lines = OSAllocatedUnfairLock(initialState: [String]())

    var all: [String] { lines.withLock { $0 } }

    var log: DaemonLog {
        DaemonLog { [lines] line in lines.withLock { $0.append(line) } }
    }

    /// The same, with each line arriving 50 ms after it is written, as on a busy machine.
    var slowLog: DaemonLog {
        DaemonLog { [lines] line in
            usleep(50_000)
            lines.withLock { $0.append(line) }
        }
    }

    func count(containing text: String) -> Int {
        all.filter { $0.contains(text) }.count
    }
}

/// A step of the product that a test holds: the step waits in `pass()`, on a thread of its own,
/// until the test calls `release()`; the test waits in `reached()` until the step is there.
final class HeldStep: @unchecked Sendable {
    private let lock = ConditionLock()
    private var isReleased = false
    private let arrivals: AsyncStream<Void>
    private let arrival: AsyncStream<Void>.Continuation

    init() { (arrivals, arrival) = AsyncStream.makeStream(of: Void.self) }

    func pass() {
        arrival.finish()
        lock.withLock {
            while !isReleased { lock.wait() }
        }
    }

    func reached() async {
        for await _ in arrivals {}
    }

    func release() {
        lock.withLock {
            isReleased = true
            lock.broadcast()
        }
    }
}

/// What happened, in order: the fake machines' events and the daemon's log lines. A test waits
/// for an event without polling; its suite's time limit bounds the wait, which a cancellation
/// ends.
final class StopEvents: Sendable {
    private struct Waiter {
        let matches: @Sendable (String) -> Bool
        let continuation: CheckedContinuation<String, any Error>
    }

    private let state = OSAllocatedUnfairLock(
        initialState: (all: [String](), waiters: [UUID: Waiter]()))

    var all: [String] { state.withLock { $0.all } }

    /// The daemon's log, each line recorded as `log: <line>`.
    var log: DaemonLog {
        DaemonLog { [self] line in record("log: \(line)") }
    }

    func record(_ event: String) {
        let woken = state.withLock { state -> [CheckedContinuation<String, any Error>] in
            state.all.append(event)
            let due = state.waiters.filter { $0.value.matches(event) }
            for id in due.keys { state.waiters.removeValue(forKey: id) }
            return due.values.map(\.continuation)
        }
        for continuation in woken { continuation.resume(returning: event) }
    }

    /// The first event, recorded already or later, that `matches`. Throws `CancellationError`
    /// once the waiting task is cancelled.
    func first(where matches: @escaping @Sendable (String) -> Bool) async throws -> String {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let found = state.withLock { state -> String? in
                    if let found = state.all.first(where: matches) { return found }
                    state.waiters[id] = Waiter(matches: matches, continuation: continuation)
                    return nil
                }
                if let found {
                    continuation.resume(returning: found)
                } else if Task.isCancelled {
                    cancel(id)
                }
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func cancel(_ id: UUID) {
        let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: CancellationError())
    }

    /// The position of the first event equal to `event`, or `nil`.
    func index(of event: String) -> Int? {
        all.firstIndex(of: event)
    }
}

/// The value of `task`, or `CancellationError` once the waiting task is cancelled, whether or not
/// `task` has ended then. `onCancel` runs at that cancellation, and `task` is cancelled.
func value<Success: Sendable>(
    of task: Task<Success, Never>, onCancel: @escaping @Sendable () -> Void = {}
) async throws -> Success {
    let waiting = OSAllocatedUnfairLock<CheckedContinuation<Success, any Error>?>(
        initialState: nil)
    let end = { @Sendable (result: Result<Success, any Error>) in
        waiting.withLock { continuation -> CheckedContinuation<Success, any Error>? in
            defer { continuation = nil }
            return continuation
        }?.resume(with: result)
    }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            waiting.withLock { $0 = continuation }
            Task { end(.success(await task.value)) }
            if Task.isCancelled { end(.failure(CancellationError())) }
        }
    } onCancel: {
        end(.failure(CancellationError()))
        onCancel()
        task.cancel()
    }
}

extension SettingsHost {
    /// This Mac with guest files that apply every setting; none are read.
    static var testing: SettingsHost { current(kernelDirectory: URL(filePath: "/nonexistent")) }
}
