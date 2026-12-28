#if os(macOS)
    import MawCore
    import MawProtocol
    import MawXPC
    import os

    /// The distributions whose machine started without Rosetta's share at its last start,
    /// because it could not start with it (docs/decisions/0028-rosetta.md, decision 6), for
    /// `maw --status`. A start with the share, or a start on a Mac without Rosetta, clears the
    /// distribution.
    public final class RosettaFailures: Sendable {
        private let names = OSAllocatedUnfairLock(initialState: Set<DistroName>())

        public init() {}

        func record(_ name: DistroName) {
            names.withLock { _ = $0.insert(name) }
        }

        func clear(_ name: DistroName) {
            names.withLock { _ = $0.remove(name) }
        }

        /// The distributions, sorted.
        public var all: [DistroName] {
            names.withLock { $0.sorted() }
        }
    }

    /// A distribution's machine with Rosetta's share that, if Virtualization.framework cannot
    /// configure or start it with the share, is started once more without it
    /// (docs/decisions/0028-rosetta.md, decision 6). Only those two errors
    /// (`mayBeTheShares(_:)`) can come from the share; any other, such as a failed check of the
    /// disk or an agent that does not answer in time, fails the start at once, unchanged. The
    /// failure is attributed to Rosetta, and recorded in `RosettaFailures`, only if the start
    /// without the share succeeds; if that start fails too, `start()` fails with both errors and
    /// nothing is recorded. Every other member is the started machine's.
    final class RosettaFallbackHandle: MachineHandle, Sendable {
        typealias Build = @Sendable () throws(MawError) -> any MachineHandle

        let machine: MachineID
        let cpuCount: Int
        let memoryBytes: UInt64
        private let name: DistroName
        private let withoutShare: Build
        private let failures: RosettaFailures
        private let log: DaemonLog

        private struct State: @unchecked Sendable {
            /// The machine with the share, or the error that configuring or starting it gave; a
            /// machine that failed to start is not kept.
            var withShare: Result<any MachineHandle, MawError>
            /// The machine without the share, once it was built.
            var fallback: (any MachineHandle)?
            /// The machine that started, or that a call before a start reaches.
            var active: any MachineHandle
        }
        private let state: OSAllocatedUnfairLock<State>

        /// Builds the machine with the share, and the machine without it at once if that fails,
        /// so that `cpuCount` and `memoryBytes` are known; throws an error that cannot come from
        /// the share unchanged, and both errors if neither machine can be built.
        init(
            machine: MachineID, name: DistroName, withShare: Build, withoutShare: @escaping Build,
            failures: RosettaFailures, log: DaemonLog
        ) throws(MawError) {
            self.machine = machine
            self.name = name
            self.withoutShare = withoutShare
            self.failures = failures
            self.log = log
            let initial: State
            do throws(MawError) {
                let handle = try withShare()
                initial = State(withShare: .success(handle), fallback: nil, active: handle)
            } catch {
                guard Self.mayBeTheShares(error) else {
                    failures.clear(name)
                    throw error
                }
                let fallback: any MachineHandle
                do throws(MawError) {
                    fallback = try withoutShare()
                } catch let second {
                    throw Self.bothFailed(error, second)
                }
                initial = State(withShare: .failure(error), fallback: fallback, active: fallback)
            }
            cpuCount = initial.active.cpuCount
            memoryBytes = initial.active.memoryBytes
            state = OSAllocatedUnfairLock(initialState: initial)
        }

        /// Whether `error` can come from Rosetta's share: Virtualization.framework refused the
        /// configuration or the start. Every other error of a start, such as a failed check of the
        /// disk, an agent that does not answer in time, or a disk that another machine holds,
        /// would fail without the share as well.
        static func mayBeTheShares(_ error: MawError) -> Bool {
            switch error {
            case .invalidVMConfiguration, .vmStartFailed: true
            default: false
            }
        }

        /// The error of a start that failed with the share and without it: the error itself when
        /// both are the same, as when Virtualization.framework refuses the machine for a reason
        /// other than the share, so that its message and suggested fix stay as they are; both
        /// otherwise.
        static func bothFailed(_ first: MawError, _ second: MawError) -> MawError {
            guard first.description != second.description else { return first }
            return .vmStartFailed(
                reason: "with Rosetta's share: \(first.description); without it: "
                    + second.description)
        }

        private var active: any MachineHandle {
            state.withLock { $0.active }
        }

        func start() async throws(MawError) {
            let (withShare, existing) = state.withLock { ($0.withShare, $0.fallback) }
            let first: MawError
            switch withShare {
            case .success(let handle):
                do throws(MawError) {
                    try await handle.start()
                    failures.clear(name)
                    return
                } catch {
                    // The machine that failed is not kept, whatever follows.
                    state.withLock { $0.withShare = .failure(error) }
                    guard Self.mayBeTheShares(error) else {
                        failures.clear(name)
                        throw error
                    }
                    first = error
                    log.notice(
                        "\(machine): could not start with Rosetta's share (\(error.description));"
                            + " starting it again without the share")
                }
            case .failure(let error):
                first = error
                log.notice(
                    "\(machine): could not be configured with Rosetta's share"
                        + " (\(error.description)); starting it without the share")
            }
            let fallback: any MachineHandle
            if let existing {
                fallback = existing
            } else {
                do throws(MawError) {
                    fallback = try withoutShare()
                } catch {
                    throw Self.bothFailed(first, error)
                }
            }
            state.withLock {
                $0.fallback = fallback
                $0.active = fallback
            }
            do throws(MawError) {
                try await fallback.start()
            } catch {
                throw Self.bothFailed(first, error)
            }
            failures.record(name)
            log.notice("\(machine): started without Rosetta's share")
        }

        var kernelRelease: String? { active.kernelRelease }
        var bootMilliseconds: UInt64? { active.bootMilliseconds }
        var macShare: SharedDirectory? { active.macShare }
        var forwarding: PortForwarding? { active.forwarding }
        var unexpectedStops: AsyncStream<String> { active.unexpectedStops }
        var idleTimeout: MawSettings.IdleTimeout? { active.idleTimeout }
        var activity: MachineActivity? { active.activity }
        var startSettings: SettingsFile? { active.startSettings }
        var shareState: MacShareState? { active.shareState }
        var featuresOff: [GuestFeature] { active.featuresOff }
        var unfinishedPackages: PackageAudit? { active.unfinishedPackages }

        func openSessionConnection() async throws(MawError) -> OwnedDescriptor {
            try await active.openSessionConnection()
        }

        func sample() async throws(MawError) -> GuestSample {
            try await active.sample()
        }

        func stopReadiness() async -> StopAnswer {
            await active.stopReadiness()
        }

        func pressPowerKey() async throws(MawError) {
            try await active.pressPowerKey()
        }

        func stop() async -> String {
            await active.stop()
        }

        func interopSwitchedOff() async {
            await active.interopSwitchedOff()
        }

        func macAccess() async -> MacAccess {
            await active.macAccess()
        }

        func setClock() async -> ClockAdjustment? {
            await active.setClock()
        }

        func checkClock() async -> Result<ClockAdjustment, MawError> {
            await active.checkClock()
        }

        func pause() async throws(MawError) {
            try await active.pause()
        }

        func resume() async throws(MawError) {
            try await active.resume()
        }

        func pauseEnded() async {
            await active.pauseEnded()
        }
    }
#endif
