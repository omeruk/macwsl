#if os(macOS)
    import Foundation
    import MawCore
    import MawProtocol
    import MawXPC
    import os

    /// A connection to `mawd`. It checks the interface version on connecting and maps every
    /// failure to a `MawError`. It has no AppKit dependency, so that the terminal app can use
    /// it as well as the command line.
    ///
    /// A session opened through a client lasts until the client is closed or its process
    /// exits: the daemon ties each session lease to the XPC connection that opened it.
    public final class DaemonClient: Sendable {
        /// What the daemon tells the client without being asked.
        public enum Event: Sendable, Equatable {
            /// A session's machine stopped.
            case sessionEnded(SessionEnded)
            /// This connection's installation or export moved on.
            case installProgress(InstallProgress)
            /// The daemon exited or closed the connection.
            case connectionLost
        }

        public let label: String
        /// The daemon's reply to `hello`.
        public let daemon: DaemonInfo
        /// Every event, in order. Finishes when the connection ends.
        public let events: AsyncStream<Event>

        private let connection: XPCConnection
        private let state: OSAllocatedUnfairLock<ConnectionState>

        private init(
            label: String, daemon: DaemonInfo, connection: XPCConnection,
            events: AsyncStream<Event>, state: OSAllocatedUnfairLock<ConnectionState>
        ) {
            self.label = label
            self.daemon = daemon
            self.connection = connection
            self.events = events
            self.state = state
        }

        deinit {
            connection.cancel()
        }

        /// Connects to the daemon's Mach service, which makes launchd start it if it is not
        /// running, and exchanges `hello`.
        ///
        /// - Parameter checkSignature: Whether to check first that this process is signed
        ///   as the daemon requires (see `PeerRequirement`).
        public static func connect(
            label: String = DaemonInterface.label(), paths: MawPaths = MawPaths(),
            checkSignature: Bool = true
        ) async throws(MawError) -> DaemonClient {
            if checkSignature {
                try PeerRequirement.checkCurrentProcess()
            }
            return try await connect(
                over: XPCConnection(machService: label), label: label, paths: paths)
        }

        /// Connects over `connection`, which is not active yet. The unit tests pass a
        /// connection to an anonymous listener.
        public static func connect(
            over connection: XPCConnection, label: String, paths: MawPaths = MawPaths()
        ) async throws(MawError) -> DaemonClient {
            let (events, continuation) = AsyncStream.makeStream(of: Event.self)
            let state = OSAllocatedUnfairLock(initialState: ConnectionState())
            Task {
                for await event in connection.events {
                    switch event {
                    case .message(let message):
                        switch try? InterfaceCoding.decode(
                            DaemonEvent.self, from: message, as: .client)
                        {
                        case .sessionEnded(let ended):
                            continuation.yield(.sessionEnded(ended))
                        case .installProgress(let progress):
                            continuation.yield(.installProgress(progress))
                        case nil:
                            break
                        }
                    case .interrupted, .invalidated:
                        // After an interruption, libxpc would send the next request to a new
                        // daemon process, which knows neither this client nor its sessions.
                        // The connection ends here instead.
                        let wasClosed = state.withLock { state in
                            defer { state.isLost = true }
                            return state.isClosed || state.isLost
                        }
                        connection.cancel()
                        if !wasClosed {
                            continuation.yield(.connectionLost)
                        }
                    }
                }
                continuation.finish()
            }
            connection.activate()

            let hello = DaemonRequest.hello(clientVersion: MawVersion.current)
            let message = try InterfaceCoding.encode(hello)
            let reply: DaemonReply
            switch await connection.request(message) {
            case .success(let object):
                reply = try InterfaceCoding.decode(DaemonReply.self, from: object, as: .client)
            case .failure(.invalidated):
                connection.cancel()
                throw unavailable(label: label, paths: paths)
            case .failure(.interrupted):
                connection.cancel()
                throw .daemonUnreachable(reason: "it exited before it answered")
            }
            switch reply {
            case .welcome(let info):
                return DaemonClient(
                    label: label, daemon: info, connection: connection, events: events,
                    state: state)
            case .failure(let error):
                connection.cancel()
                throw error
            default:
                connection.cancel()
                throw .daemonProtocolError(reason: "the reply to hello is not welcome")
            }
        }

        /// Why the first message found no service: the LaunchAgent is not installed or not
        /// loaded, or launchd refused the connection.
        static func unavailable(label: String, paths: MawPaths) -> MawError {
            let plist = paths.launchAgentFile(label: label).path(percentEncoded: false)
            do throws(MawError) {
                guard FileManager.default.fileExists(atPath: plist), try Launchctl.isLoaded(label)
                else {
                    return .daemonNotInstalled(label: label)
                }
            } catch {
                return error
            }
            return .daemonUnreachable(reason: "launchd refused the connection to \(label)")
        }

        // MARK: Requests

        /// Starts the machine if needed and returns a connection to its guest agent. `nil` is the
        /// default distribution's machine. The session lasts until this client is closed.
        public func openSession(on machine: MachineID?) async throws(MawError) -> DaemonSession {
            let request = DaemonRequest.openSession(machine)
            let (reply, object) = try await send(request)
            guard case .sessionOpened(let info) = reply else {
                throw .daemonProtocolError(reason: "the reply to openSession is not sessionOpened")
            }
            guard let descriptor = try InterfaceCoding.descriptor(in: object) else {
                throw .daemonProtocolError(reason: "sessionOpened carries no descriptor")
            }
            return DaemonSession(info: info, agentConnection: descriptor)
        }

        public func status() async throws(MawError) -> DaemonStatus {
            guard case .status(let status) = try await send(.status).reply else {
                throw .daemonProtocolError(reason: "the reply to status is not status")
            }
            return status
        }

        /// Stops every machine and ends their sessions. Without `force`, the daemon stops none
        /// while a distribution is busy, and the request fails with `stopRefused`.
        public func shutdown(force: Bool = false) async throws(MawError) -> ShutdownSummary {
            guard
                case .shutdownComplete(let summary) = try await send(.shutdown(force: force)).reply
            else {
                throw .daemonProtocolError(reason: "the reply to shutdown is not shutdownComplete")
            }
            return summary
        }

        /// Installs a distribution and returns when it is installed. `events` carries its
        /// progress meanwhile. Closing the client, or `cancel()`, cancels it.
        public func install(_ request: InstallRequest) async throws(MawError) -> InstallSummary {
            guard case .installed(let summary) = try await send(.install(request)).reply else {
                throw .daemonProtocolError(reason: "the reply to install is not installed")
            }
            return summary
        }

        /// Checks what can be checked about an installation before its account is known, and
        /// throws the error that `install` would throw for it.
        public func checkInstall(distribution: String?, name: DistroName?) async throws(MawError) {
            guard
                case .installPossible = try await send(
                    .checkInstall(distribution: distribution, name: name)
                ).reply
            else {
                throw .daemonProtocolError(
                    reason: "the reply to checkInstall is not installPossible")
            }
        }

        /// Cancels this client's installation or export and returns once the daemon has removed
        /// its traces. Returns whether one was running.
        @discardableResult
        public func cancel() async throws(MawError) -> Bool {
            guard case .cancelled(let wasRunning) = try await send(.cancel).reply else {
                throw .daemonProtocolError(reason: "the reply to cancel is not cancelled")
            }
            return wasRunning
        }

        /// Every installed distribution with its machine's state, and the default. It starts no
        /// machine.
        public func listDistributions() async throws(MawError) -> DistributionList {
            guard case .distributions(let list) = try await send(.listDistributions).reply else {
                throw .daemonProtocolError(
                    reason: "the reply to listDistributions is not distributions")
            }
            return list
        }

        /// Makes the installed distribution that `name` names, without regard to case, the
        /// default. Returns its stored spelling. It starts no machine.
        @discardableResult
        public func setDefault(_ name: DistroName) async throws(MawError) -> DistroName {
            guard case .defaultSet(let stored) = try await send(.setDefault(name)).reply else {
                throw .daemonProtocolError(reason: "the reply to setDefault is not defaultSet")
            }
            return stored
        }

        /// Turns the switch for running Mac programs of the installed distribution that `name`
        /// names, without regard to case, on or off. Returns its stored spelling. It starts no
        /// machine.
        @discardableResult
        public func setInterop(_ name: DistroName, enabled: Bool) async throws(MawError)
            -> DistroName
        {
            guard
                case .interopSet(let stored, enabled) = try await send(
                    .setInterop(name, enabled: enabled)
                ).reply
            else {
                throw .daemonProtocolError(reason: "the reply to setInterop is not interopSet")
            }
            return stored
        }

        /// Turns Rosetta on or off for the installed distribution that `name` names, without
        /// regard to case, from its machine's next start. Returns its stored spelling.
        @discardableResult
        public func setRosetta(_ name: DistroName, enabled: Bool) async throws(MawError)
            -> DistroName
        {
            guard
                case .rosettaSet(let stored, enabled) = try await send(
                    .setRosetta(name, enabled: enabled)
                ).reply
            else {
                throw .daemonProtocolError(reason: "the reply to setRosetta is not rosettaSet")
            }
            return stored
        }

        /// Stops the machine of the installed distribution that `name` names, without regard to
        /// case, and ends its sessions. Returns once it has stopped. Without `force`, a busy
        /// distribution is not stopped, and the request fails with `stopRefused`.
        @discardableResult
        public func terminate(_ name: DistroName, force: Bool = false) async throws(MawError)
            -> TerminateSummary
        {
            guard
                case .terminated(let summary) = try await send(.terminate(name, force: force)).reply
            else {
                throw .daemonProtocolError(reason: "the reply to terminate is not terminated")
            }
            return summary
        }

        /// For the tests only: pauses the running machine of the installed distribution that
        /// `name` names for `seconds`, then resumes it and sets the clocks as after the Mac's wake
        /// (docs/daemon.md, "Sleep and wake"). Returns once the machine has resumed, or at once
        /// with the refusal.
        public func simulateSleep(_ name: DistroName, seconds: Int) async throws(MawError)
            -> SimulatedSleepOutcome
        {
            guard
                case .simulatedSleep(let outcome) = try await send(
                    .simulateSleep(name, seconds: seconds)
                ).reply
            else {
                throw .daemonProtocolError(
                    reason: "the reply to simulateSleep is not simulatedSleep")
            }
            return outcome
        }

        /// Returns the first snapshot of the distributions whose sequence is greater than
        /// `after`, waiting for the next sample or change if there is none yet; pass 0 for the
        /// first. The first call makes this connection a watcher until it is closed, which keeps
        /// the daemon sampling but no machine running. One call at a time.
        public func watchDistributions(after: UInt64) async throws(MawError)
            -> DistributionSnapshot
        {
            guard
                case .distributionSnapshot(let snapshot) = try await send(
                    .watchDistributions(after: after)
                ).reply
            else {
                throw .daemonProtocolError(
                    reason: "the reply to watchDistributions is not distributionSnapshot")
            }
            return snapshot
        }

        /// Checks that `name` names an installed distribution that no other operation holds, and
        /// returns its stored spelling. Throws the error that `unregister` would throw for it.
        public func checkUnregister(_ name: DistroName) async throws(MawError) -> DistroName {
            guard
                case .unregisterPossible(let stored) = try await send(.checkUnregister(name)).reply
            else {
                throw .daemonProtocolError(
                    reason: "the reply to checkUnregister is not unregisterPossible")
            }
            return stored
        }

        /// Stops the distribution that `name` names, without regard to case, and deletes it.
        /// Returns once it is deleted.
        public func unregister(_ name: DistroName) async throws(MawError) -> UnregisterSummary {
            guard case .unregistered(let summary) = try await send(.unregister(name)).reply else {
                throw .daemonProtocolError(reason: "the reply to unregister is not unregistered")
            }
            return summary
        }

        /// Checks that `name` names an installed, stopped distribution that no other operation
        /// holds, and returns its stored spelling. Throws the error that `export` would throw.
        public func checkExport(_ name: DistroName) async throws(MawError) -> DistroName {
            guard case .exportPossible(let stored) = try await send(.checkExport(name)).reply else {
                throw .daemonProtocolError(reason: "the reply to checkExport is not exportPossible")
            }
            return stored
        }

        /// Exports a distribution's root file system to `descriptor`, which this process opened
        /// for writing and still owns, and returns when the archive is complete. `events` carries
        /// the progress meanwhile. Closing the client, or `cancel()`, cancels it.
        public func export(_ request: ExportRequest, to descriptor: Int32) async throws(MawError)
            -> ExportSummary
        {
            guard
                case .exported(let summary) = try await send(
                    .export(request), descriptor: descriptor
                ).reply
            else {
                throw .daemonProtocolError(reason: "the reply to export is not exported")
            }
            return summary
        }

        /// Creates a distribution from the archive that `descriptor` reads, which this process
        /// opened for reading and still owns, and returns when the distribution is registered
        /// and its first start has ended. `events` carries the progress meanwhile. Closing the
        /// client, or `cancel()`, cancels it until the registration.
        public func `import`(_ request: ImportRequest, from descriptor: Int32)
            async throws(MawError)
            -> ImportSummary
        {
            guard
                case .imported(let summary) = try await send(
                    .import(request), descriptor: descriptor
                ).reply
            else {
                throw .daemonProtocolError(reason: "the reply to import is not imported")
            }
            return summary
        }

        /// Closes the connection, which ends its sessions.
        public func close() {
            state.withLock { $0.isClosed = true }
            connection.cancel()
        }

        /// Sends `request`, with a duplicate of `descriptor` if one is given, and returns the
        /// reply. The caller keeps `descriptor`.
        private func send(_ request: DaemonRequest, descriptor: Int32? = nil) async throws(MawError)
            -> (reply: DaemonReply, object: XPCObject)
        {
            let message = try InterfaceCoding.encode(request, descriptor: descriptor)
            guard !state.withLock({ $0.isLost || $0.isClosed }),
                case .success(let object) = await connection.request(message)
            else {
                throw .daemonConnectionLost(during: request.displayName)
            }
            let reply = try InterfaceCoding.decode(DaemonReply.self, from: object, as: .client)
            if case .failure(let error) = reply {
                throw error
            }
            return (reply, object)
        }

        // MARK: Stopping a daemon that runs

        /// Connects to the daemon under `label` and asks it to stop its distributions, as
        /// `mawd install` and `mawd uninstall` do before they replace or remove it. Without an
        /// answer within `limit` of `clock`, it cancels the connection and throws
        /// `daemonStopUnanswered` if the daemon had the request, and `daemonUnreachable` if not.
        public static func shutDown<C: Clock<Duration>>(
            label: String, paths: MawPaths, force: Bool, within limit: Duration, clock: C,
            notes: (@Sendable (String) -> Void)? = nil
        ) async throws(MawError) -> ShutdownSummary {
            try PeerRequirement.checkCurrentProcess()
            return try await shutDown(
                over: XPCConnection(machService: label), label: label, paths: paths,
                force: force, within: limit, clock: clock, notes: notes)
        }

        /// The same over `connection`, which is not active yet. The unit tests pass a
        /// connection to an anonymous listener. `notes` gets `StopProgress`'s notes once the
        /// shutdown request is sent.
        public static func shutDown<C: Clock<Duration>>(
            over connection: XPCConnection, label: String, paths: MawPaths, force: Bool,
            within limit: Duration, clock: C, notes: (@Sendable (String) -> Void)? = nil
        ) async throws(MawError) -> ShutdownSummary {
            let deadline = clock.now.advanced(by: limit)
            // Whether the limit has passed, and whether the shutdown request was sent by then.
            let state = OSAllocatedUnfairLock(initialState: (expired: false, sent: false))
            let timer = cancel(connection, at: deadline, of: clock) {
                state.withLock { $0.expired = true }
            }
            defer { timer.cancel() }
            do throws(MawError) {
                let client = try await connect(over: connection, label: label, paths: paths)
                defer { client.close() }
                state.withLock { $0.sent = true }
                guard let notes else { return try await client.shutdown(force: force) }
                do {
                    return try await StopProgress.reporting(
                        StopProgress.stopping("each distribution", force ? nil : "if none is busy"),
                        write: notes, while: { try await client.shutdown(force: force) })
                } catch {
                    // The request throws only MawError; the notes throw nothing.
                    throw error as? MawError ?? .daemonProtocolError(reason: "\(error)")
                }
            } catch {
                let (expired, sent) = state.withLock { ($0.expired, $0.sent) }
                guard expired else { throw error }
                guard sent else {
                    throw .daemonUnreachable(
                        reason: "it did not answer hello within \(limit.components.seconds) "
                            + "seconds")
                }
                throw shutdownExpired(within: limit)
            }
        }

        /// Calls `expired` and cancels `connection` at `deadline`. A cancelled connection ends
        /// the outstanding request, whose reply libxpc then gives as an error.
        private static func cancel<C: Clock<Duration>>(
            _ connection: XPCConnection, at deadline: C.Instant, of clock: C,
            expired: @escaping @Sendable () -> Void
        ) -> Task<Void, Never> {
            Task {
                do {
                    try await clock.sleep(until: deadline, tolerance: nil)
                } catch {
                    return
                }
                expired()
                connection.cancel()
            }
        }

        /// Asks over `connection`, which is not active yet and serves this request alone, whether
        /// the distribution of `machine` may use the Mac now. Without an answer within `limit` of
        /// `clock`, it cancels the connection and throws `daemonUnreachable`.
        public static func macAccess<C: Clock<Duration>>(
            of machine: MachineID, over connection: XPCConnection,
            label: String = DaemonInterface.label(), paths: MawPaths = MawPaths(),
            within limit: Duration, clock: C
        ) async throws(MawError) -> MacAccess {
            let hasExpired = OSAllocatedUnfairLock(initialState: false)
            let timer = cancel(connection, at: clock.now.advanced(by: limit), of: clock) {
                hasExpired.withLock { $0 = true }
            }
            defer { timer.cancel() }
            do throws(MawError) {
                let client = try await connect(over: connection, label: label, paths: paths)
                defer { client.close() }
                guard case .macAccess(let access) = try await client.send(.macAccess(machine)).reply
                else {
                    throw .daemonProtocolError(reason: "the reply to macAccess is not macAccess")
                }
                return access
            } catch {
                guard hasExpired.withLock({ $0 }) else { throw error }
                throw .daemonUnreachable(
                    reason: "it did not answer within \(limit.components.seconds) seconds")
            }
        }

        /// The error of `shutDown` when the daemon has not answered within `limit`: it had the
        /// request, so it may still be stopping its distributions.
        public static func shutdownExpired(within limit: Duration) -> MawError {
            .daemonStopUnanswered(seconds: Int(limit.components.seconds))
        }

        // MARK: Without connecting

        /// Whether the daemon runs, judged by its lock, without starting it.
        public static func isRunning(
            label: String = DaemonInterface.label(), paths: MawPaths = MawPaths()
        ) -> Bool {
            DaemonLock.isHeld(at: paths.daemonLockFile(label: label))
        }

        /// Whether the LaunchAgent's plist exists.
        public static func isInstalled(
            label: String = DaemonInterface.label(), paths: MawPaths = MawPaths()
        ) -> Bool {
            FileManager.default.fileExists(
                atPath: paths.launchAgentFile(label: label).path(percentEncoded: false))
        }
    }

    struct ConnectionState {
        /// Set by `close()`, so that the event task does not report the closing as a loss.
        var isClosed = false
        /// Set when the daemon exits or closes the connection.
        var isLost = false
    }

    /// A session opened by `DaemonClient.openSession(on:)`.
    public struct DaemonSession: Sendable {
        public let info: SessionInfo
        /// The connection to the guest agent, for `GuestAgentClient`.
        public let agentConnection: OwnedDescriptor

        /// A client for the guest agent that runs one request over `agentConnection`.
        public func agentClient() -> GuestAgentClient {
            let connection = agentConnection
            return GuestAgentClient(guestName: info.machine.name) { () throws(MawError) in
                guard connection.rawValue >= 0 else {
                    throw .guestAgentFailed(reason: "the session's connection was already used")
                }
                return OwnedDescriptor(connection.take())
            }
        }
    }
#endif
