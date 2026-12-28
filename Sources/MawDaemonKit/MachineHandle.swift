#if os(macOS)
    import MawCore
    import os
    import MawProtocol
    import MawXPC

    /// One virtual machine as the registry sees it. `VirtualMachineHandle` is the real one; the
    /// unit tests use a fake.
    ///
    /// A handle boots at most once. After it stops, the registry creates a new one.
    public protocol MachineHandle: AnyObject, Sendable {
        var machine: MachineID { get }
        var cpuCount: Int { get }
        var memoryBytes: UInt64 { get }

        /// The kernel release that the guest agent reported when the machine started, made
        /// safe to show (`ForegroundAnswer.displayableName`); `nil` before it has.
        var kernelRelease: String? { get }
        /// The time from the start of the machine to its agent's answer, as `start()` logs it;
        /// `nil` before the agent has answered.
        var bootMilliseconds: UInt64? { get }
        /// The Mac's home directory and where the guest mounted it, if the guest agent reported
        /// it mounted when the machine started; `nil` before that, and without the share.
        var macShare: SharedDirectory? { get }
        /// The distribution's `localhost` forwarding while it runs; `nil` otherwise.
        var forwarding: PortForwarding? { get }

        /// Boots the machine and returns once its guest agent answers.
        func start() async throws(MawError)

        /// Opens a new session's connection to the guest agent, which the caller owns. The
        /// agent dials it in reply to a `dialBack` request (docs/protocol.md).
        func openSessionConnection() async throws(MawError) -> OwnedDescriptor

        /// Asks the guest agent for the guest's figures (docs/protocol.md, "Sample"), on a
        /// connection of its own, within about a second. Takes no lease and starts nothing.
        func sample() async throws(MawError) -> GuestSample

        /// Asks the guest whether a stop would interrupt work that it does by itself
        /// (docs/decisions/0031-stopping-a-busy-guest.md), within half a second.
        func stopReadiness() async -> StopAnswer

        /// Presses the guest's power key, as `VZVirtualMachine.requestStop()` does, and returns
        /// at once. A guest that still works stops in order; nothing is forced.
        func pressPowerKey() async throws(MawError)

        /// Stops the machine cleanly, or forcibly if the guest does not power off in time.
        /// Returns once it has stopped, with a description of how for the log.
        func stop() async -> String

        /// Yields once, with the reason, if the machine stops without `stop()`: the guest
        /// powered off or crashed, or Virtualization.framework reported an error.
        var unexpectedStops: AsyncStream<String> { get }

        /// The distribution's switch on the Mac was turned off: ends its running Mac programs
        /// (docs/decisions/0025-mac-commands.md). Machines without Mac programs do nothing.
        func interopSwitchedOff() async

        /// Whether the distribution may use the Mac now
        /// (docs/decisions/0033-terminal-escape-policy.md). It has no default, so that no kind of
        /// machine refuses everything because it does not answer.
        func macAccess() async -> MacAccess

        /// How long the machine runs without a session and without being busy; `nil` means
        /// the registry's own timeout.
        var idleTimeout: MawSettings.IdleTimeout? { get }
        /// What the machine does that keeps it running without a session: open forwarded
        /// connections and running Mac programs, clipboard and open requests.
        var activity: MachineActivity? { get }
        /// The settings that the machine started with, and the file's warnings then; `nil` for
        /// a machine that reads none, such as the initramfs machine.
        var startSettings: SettingsFile? { get }
        /// The share the machine started with; `nil` for one without a share of its own.
        var shareState: MacShareState? { get }
        /// The features that the distribution's `/etc/maw.conf` turned off at this start, as the
        /// guest reported them: for display only.
        var featuresOff: [GuestFeature] { get }
        /// The packages that dpkg reported unfinished after this start, or `nil` while nothing is
        /// known: for display only.
        var unfinishedPackages: PackageAudit? { get }

        /// Sets the guest's clock from the Mac's, as after a start, and returns what the agent
        /// did; `nil` if it could not be asked, which is logged.
        func setClock() async -> ClockAdjustment?
        /// Asks the agent as `setClock()` does, but logs nothing, for the periodic check, which
        /// logs only what changes (docs/decisions/0030-guest-settings-and-lifecycle.md,
        /// decision 19).
        func checkClock() async -> Result<ClockAdjustment, MawError>
        /// Pauses the machine for a simulated sleep: its processors stop, and its clocks with
        /// them, as when the Mac sleeps.
        func pause() async throws(MawError)
        /// Resumes a paused machine.
        func resume() async throws(MawError)
        /// Returns once the pause that `pause()` made has ended, by a resume or a stop, or when
        /// the task is cancelled; a machine that cannot be paused returns only when cancelled.
        func pauseEnded() async
    }

    /// A guest's answer to the question whether it may be stopped.
    public enum StopAnswer: Equatable, Sendable {
        case notBusy
        case busy(StopObstacle)
        /// The agent cannot tell, or refuses the question: counts as busy.
        case unclear(MawError)
        /// No answer in time: counts as busy as well, since a guest under the load of an upgrade
        /// is the one that answers late.
        case unanswered(MawError)

        /// Asks the agent, which has `limit` to answer.
        static func asking(
            _ client: GuestAgentClient, within limit: Duration
        ) async -> StopAnswer {
            do throws(MawError) {
                return try await client.stopReadiness(within: limit).map(busy) ?? .notBusy
            } catch {
                if case .guestAgentUnavailable = error { return .unanswered(error) }
                return .unclear(error)
            }
        }
    }

    extension MachineHandle {
        public var forwarding: PortForwarding? { nil }
        public func interopSwitchedOff() async {}
        public var idleTimeout: MawSettings.IdleTimeout? { nil }
        public var activity: MachineActivity? { nil }
        public var startSettings: SettingsFile? { nil }
        public var shareState: MacShareState? { nil }
        public var featuresOff: [GuestFeature] { [] }
        public var unfinishedPackages: PackageAudit? { nil }
        public func stopReadiness() async -> StopAnswer { .notBusy }
        public func pressPowerKey() async throws(MawError) {
            throw .vmFailed(reason: "this machine has no power key")
        }
        public func setClock() async -> ClockAdjustment? { nil }
        public func checkClock() async -> Result<ClockAdjustment, MawError> {
            .failure(.guestAgentUnavailable(reason: "this machine has no clock to check"))
        }
        public func pause() async throws(MawError) {
            throw .vmFailed(reason: "this machine cannot be paused")
        }
        public func resume() async throws(MawError) {
            throw .vmFailed(reason: "this machine cannot be resumed")
        }
        public func pauseEnded() async {
            try? await Task.sleep(for: .seconds(1 << 30))
        }
    }

    /// Counts what keeps a machine busy without a session (docs/decisions/0029-settings.md,
    /// decision 7), and reports each change between busy and not busy, in order.
    public final class MachineActivity: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (count: 0, begins: 0))
        public let changes: AsyncStream<Bool>
        private let continuation: AsyncStream<Bool>.Continuation

        public init() {
            (changes, continuation) = AsyncStream.makeStream(of: Bool.self)
        }

        public var isBusy: Bool { state.withLock { $0.count > 0 } }

        /// How often something in progress has begun, whether or not it has ended since.
        public var begins: Int { state.withLock { $0.begins } }

        /// Adds `delta`, which may be negative, to the count of what is in progress.
        public func add(_ delta: Int) {
            guard delta != 0 else { return }
            // Yielded under the lock, so that two changes are never reported out of order.
            state.withLock {
                let wasBusy = $0.count > 0
                $0.count = max(0, $0.count + delta)
                $0.begins += max(0, delta)
                if wasBusy != ($0.count > 0) { continuation.yield($0.count > 0) }
            }
        }

        /// Ends the stream, when the machine has stopped.
        public func finish() { continuation.finish() }
    }

    /// Creates the handle for a machine. Throws if the machine cannot exist, for example
    /// because the guest files are missing.
    public typealias MachineFactory = @Sendable (MachineID) throws(MawError) -> any MachineHandle

    /// The timings of machine and daemon lifetimes. Phase 12 makes them configurable through
    /// `~/.mawconfig`.
    public enum DaemonTimeouts {
        /// A machine stops this long after its last session ends.
        public static let machineIdle = Duration.seconds(60)
        /// The daemon exits after this long with no client and no running machine.
        public static let daemonIdle = Duration.seconds(300)
    }
#endif
