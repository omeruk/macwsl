#if os(macOS)
    import Darwin
    import Foundation
    import MawCore
    import MawProtocol
    import MawVirtualization
    import MawXPC
    import os

    /// Serves the daemon's XPC interface (docs/daemon.md): one task per client connection,
    /// which handles that connection's requests in order and releases its session leases when
    /// the connection closes.
    public final class DaemonService<C: Clock>: Sendable where C.Duration == Duration {
        /// Why sessions end on `shutdown`; shown to their clients.
        static var shutdownReason: String { "maw --shutdown was run" }
        /// Why sessions end on `terminate`; shown to their clients.
        static var terminateReason: String { "maw --terminate was run" }
        /// The answer to an export when the daemon has no exporter, as in unit tests that wire
        /// none; `mawd serve` always has one.
        static var noExporter: MawError {
            .daemonProtocolError(reason: "this daemon was started without exports")
        }
        /// The answer to an import when the daemon has no importer, as in unit tests that wire
        /// none.
        static var noImporter: MawError {
            .daemonProtocolError(reason: "this daemon was started without imports")
        }
        /// Why sessions end on `unregister`; shown to their clients.
        static var unregisterReason: String { MawError.unregisterReason }

        public let registry: MachineRegistry<C>
        public let lifetime: DaemonLifetime<C>
        /// The installed distributions, which resolve the names and the default.
        public let store: DistributionStore?
        public let installer: Installer?
        public let exporter: Exporter?
        public let importer: Importer?
        /// Samples the figures for `watchDistributions`.
        public let sampler: FigureSampler<C>?
        /// The names that installations, exports, imports, and removals hold, shared with the
        /// installer, the exporter, the importer, and the registry.
        public let operations: DistributionOperations
        /// Where the machines' console logs are, whose distribution logs a removal deletes.
        /// `nil` in unit tests that have none.
        private let logDirectory: URL?
        private let clock: C
        /// Rosetta's state for each status reply (docs/decisions/0028-rosetta.md, decision 7).
        private let rosettaStatus: @Sendable () -> RosettaStatus?
        /// Reads the global settings (docs/decisions/0029-settings.md); `nil` in unit tests that
        /// have none.
        private let settings: SettingsReader?
        /// The sleep and wake handling, which carries out simulated sleeps; `nil` in unit tests
        /// that have none.
        private let sleep: SleepCoordinator?
        /// Whether the daemon was started with `--allow-simulated-sleep`.
        private let allowsSimulatedSleep: Bool
        private let started: C.Instant
        private let info: DaemonInfo
        private let canRunVirtualMachines: Bool
        private let log: DaemonLog
        /// Every connection's running installation, export, or import, so that the daemon can
        /// cancel them
        /// all when it stops. One that finishes before it is registered is remembered in
        /// `finished` until then.
        private let operationTasks = OSAllocatedUnfairLock(
            initialState: (running: [UUID: Task<Bool, Never>](), finished: Set<UUID>()))

        public init(
            clock: C, registry: MachineRegistry<C>, lifetime: DaemonLifetime<C>,
            canRunVirtualMachines: Bool, store: DistributionStore? = nil,
            installer: Installer? = nil, exporter: Exporter? = nil, importer: Importer? = nil,
            sampler: FigureSampler<C>? = nil,
            operations: DistributionOperations = DistributionOperations(),
            logDirectory: URL? = nil, log: DaemonLog = DaemonLog(),
            rosettaStatus: @escaping @Sendable () -> RosettaStatus? = { nil },
            settings: SettingsReader? = nil, sleep: SleepCoordinator? = nil,
            allowsSimulatedSleep: Bool = false
        ) {
            self.sleep = sleep
            self.allowsSimulatedSleep = allowsSimulatedSleep
            self.rosettaStatus = rosettaStatus
            self.settings = settings
            self.clock = clock
            self.operations = operations
            self.logDirectory = logDirectory
            self.sampler = sampler
            self.registry = registry
            self.lifetime = lifetime
            self.store = store
            self.installer = installer
            self.exporter = exporter
            self.importer = importer
            self.canRunVirtualMachines = canRunVirtualMachines
            self.log = log
            started = clock.now
            info = DaemonInfo(
                version: MawVersion.current, processID: getpid(),
                interfaceVersion: DaemonInterface.version)
        }

        /// Serves every peer the listener accepts, until it is cancelled.
        public func serve(_ listener: XPCServiceListener) async {
            await lifetime.begin()
            await withDiscardingTaskGroup { group in
                for await peer in listener.peers {
                    group.addTask { await self.serve(peer) }
                }
            }
        }

        /// Handles one connection until it closes.
        func serve(_ peer: XPCConnection) async {
            await lifetime.clientConnected()
            let processID = peer.peerProcessID
            var greeted = false
            var leases: [Lease] = []
            // This connection's installation, export, or import; at most one at a time.
            var running: (id: UUID, task: Task<Bool, Never>)?
            // Whether this connection watches the distributions, and its outstanding request.
            var watching = false
            var watch: Task<Void, Never>?
            let watchPending = OSAllocatedUnfairLock(initialState: false)

            for await event in peer.events {
                guard case .message(let message) = event else {
                    if case .invalidated = event { break }
                    continue
                }
                let reply: DaemonReply
                var descriptor: OwnedDescriptor?
                do throws(MawError) {
                    let request = try InterfaceCoding.decode(
                        DaemonRequest.self, from: message, as: .daemon)
                    let isHello = if case .hello = request { true } else { false }
                    guard greeted || isHello else {
                        throw .daemonProtocolError(
                            reason: "the first request on a connection must be hello")
                    }
                    switch request {
                    case .hello(let clientVersion):
                        greeted = true
                        if clientVersion != MawVersion.current {
                            log.notice(
                                "process \(processID) runs maw \(clientVersion); "
                                    + "this daemon is \(MawVersion.current)")
                        }
                        reply = .welcome(info)
                    case .openSession(let requested):
                        let machine = try resolve(requested)
                        let startBefore = await registry.currentStart(of: machine)
                        let (lease, connection) = try await registry.openSession(on: machine) {
                            lease, reason in
                            Self.notify(peer, that: lease, ended: reason)
                        }
                        leases.append(lease)
                        descriptor = connection
                        log.notice("\(machine): session \(lease.id) opened by process \(processID)")
                        // The settings' warnings go to the session whose request started the
                        // machine, also after a stop that was in progress.
                        let started = await registry.currentStart(of: machine) != startBefore
                        let warnings = started ? await startWarnings(of: machine) : nil
                        let handle = await registry.machines().first {
                            $0.status.machine == machine
                        }?.handle
                        var share = handle?.shareState
                        if handle?.featuresOff.contains(.automount) == true {
                            share?.offInGuest = true
                        }
                        reply = .sessionOpened(
                            SessionInfo(
                                sessionID: lease.id, machine: machine, settingsWarnings: warnings,
                                share: share))
                    case .status:
                        reply = .status(await status())
                    case .shutdown(let force):
                        log.notice(
                            "shutdown\(force ? " with --force" : "") requested by process "
                                + "\(processID)")
                        if !force { try await refuseIfBusy(nil) }
                        reply = .shutdownComplete(
                            await registry.shutdown(reason: Self.shutdownReason))
                    case .install(let request):
                        guard let installer else {
                            throw .notImplemented(feature: "--install", phase: "05")
                        }
                        try refuseASecondOperation(running)
                        try refuseInvalidSettings()
                        running = startOperation(replyingTo: message, on: peer) {
                            () throws(MawError) -> DaemonReply in
                            let summary = try await installer.install(request) { progress in
                                Self.send(progress, to: peer)
                            }
                            await self.sampler?.distributionsChanged()
                            return .installed(summary)
                        }
                        continue
                    case .checkInstall(let distribution, let name):
                        try refuseInvalidSettings()
                        guard let installer else {
                            throw .notImplemented(feature: "--install", phase: "05")
                        }
                        try await installer.check(distribution: distribution, name: name)
                        reply = .installPossible
                    case .cancel:
                        var wasCancelled = false
                        if let running, isRunning(running.id) {
                            log.notice(
                                "process \(processID) cancelled its installation, export, or import"
                            )
                            running.task.cancel()
                            // An installation or an import that had already registered the
                            // distribution finishes regardless, and reports it as such.
                            wasCancelled = !(await running.task.value)
                        }
                        running = nil
                        reply = .cancelled(wasRunning: wasCancelled)
                    case .listDistributions:
                        reply = .distributions(await distributions())
                    case .setDefault(let requested):
                        let name = try installedName(requested)
                        try refuseDuringRemoval(name)
                        try store?.setInstalledDefaultDistribution(name)
                        await sampler?.distributionsChanged()
                        log.notice("process \(processID) made \(name) the default distribution")
                        reply = .defaultSet(name)
                    case .setInterop(let requested, let enabled):
                        let name = try installedName(requested)
                        try refuseDuringRemoval(name)
                        try await setSwitch(.interop, enabled, for: name)
                        log.notice(
                            "process \(processID) switched Mac programs \(enabled ? "on" : "off") "
                                + "for \(name)")
                        if !enabled {
                            for running in await registry.machines()
                            where running.status.machine == .distribution(name) {
                                await running.handle.interopSwitchedOff()
                            }
                        }
                        reply = .interopSet(name, enabled: enabled)
                    case .setRosetta(let requested, let enabled):
                        let name = try installedName(requested)
                        try refuseDuringRemoval(name)
                        try await setSwitch(.rosetta, enabled, for: name)
                        log.notice(
                            "process \(processID) switched Rosetta \(enabled ? "on" : "off") for "
                                + "\(name), from its machine's next start")
                        reply = .rosettaSet(name, enabled: enabled)
                    case .terminate(let requested, let force):
                        let name = try installedName(requested)
                        try refuseDuringRemoval(name)
                        let machine = MachineID.distribution(name)
                        log.notice(
                            "\(machine): terminate\(force ? " with --force" : "") requested by "
                                + "process \(processID)")
                        if !force {
                            try await refuseIfBusy([machine])
                            // A removal may have begun while the question waited.
                            try refuseDuringRemoval(try installedName(requested))
                        }
                        reply = .terminated(
                            await registry.terminate(machine, reason: Self.terminateReason))
                    case .watchDistributions(let after):
                        guard let sampler else {
                            throw .notImplemented(
                                feature: "watching the distributions", phase: "11c")
                        }
                        guard !watchPending.withLock({ $0 }) else {
                            throw .daemonProtocolError(
                                reason: "this connection already waits for a distribution snapshot")
                        }
                        // A connection's first watch is answered at once: its `after` may come from
                        // an earlier daemon process, whose sequence numbers this one does not know.
                        let after = watching ? after : 0
                        if !watching {
                            watching = true
                            log.notice("process \(processID) started watching the distributions")
                            await sampler.addWatcher()
                        }
                        watchPending.withLock { $0 = true }
                        // On a task of its own, so that this loop still sees the connection close.
                        watch = Task {
                            guard let snapshot = await sampler.snapshot(after: after) else {
                                return
                            }
                            watchPending.withLock { $0 = false }
                            self.send(
                                .distributionSnapshot(snapshot), to: message, on: peer,
                                descriptor: nil)
                        }
                        continue
                    case .checkUnregister(let requested):
                        let name = try installedName(requested)
                        try operations.check(name, for: .removal)
                        reply = .unregisterPossible(name)
                    case .unregister(let requested):
                        reply = .unregistered(try await unregister(requested, for: processID))
                    case .checkExport(let requested):
                        guard let exporter else { throw Self.noExporter }
                        reply = .exportPossible(try await exporter.check(requested))
                    case .export(let request):
                        guard let exporter else { throw Self.noExporter }
                        let destination = try Self.archiveDestination(in: message)
                        do throws(MawError) {
                            try refuseASecondOperation(running)
                        } catch {
                            destination.close()
                            throw error
                        }
                        running = startOperation(replyingTo: message, on: peer) {
                            () throws(MawError) -> DaemonReply in
                            .exported(
                                try await exporter.export(
                                    request, to: destination, for: processID
                                ) { progress in Self.send(progress, to: peer) })
                        }
                        continue
                    case .import(let request):
                        guard let importer else { throw Self.noImporter }
                        let source = try Self.archiveSource(in: message)
                        do throws(MawError) {
                            try refuseASecondOperation(running)
                            try refuseInvalidSettings()
                        } catch {
                            source.close()
                            throw error
                        }
                        running = startOperation(replyingTo: message, on: peer) {
                            () throws(MawError) -> DaemonReply in
                            .imported(
                                try await importer.import(
                                    request, from: source, for: processID
                                ) { progress in Self.send(progress, to: peer) })
                        }
                        continue
                    case .simulateSleep(let requested, let seconds):
                        reply = .simulatedSleep(
                            try await simulateSleep(requested, seconds: seconds, for: processID))
                    case .macAccess(let requested):
                        let machine = try resolve(requested)
                        let running = await registry.machines().first {
                            $0.status.machine == machine && $0.status.state == .running
                        }
                        reply = .macAccess(
                            await running?.handle.macAccess() ?? .refused(.machineStopping))
                    }
                } catch {
                    reply = .failure(error)
                }
                send(reply, to: message, on: peer, descriptor: descriptor)
                descriptor?.close()
            }

            watch?.cancel()
            if watching, let sampler {
                await sampler.removeWatcher()
                log.notice("process \(processID) stopped watching the distributions")
            }
            if let running, isRunning(running.id) {
                // The client went away: the operation stops and removes its traces.
                log.notice(
                    "process \(processID) closed its connection; cancelling its installation, "
                        + "export, or import")
                running.task.cancel()
                _ = await running.task.value
            }
            for lease in leases {
                await registry.release(lease)
            }
            if !leases.isEmpty {
                log.notice(
                    "process \(processID) closed its connection; released \(leases.count) "
                        + (leases.count == 1 ? "session" : "sessions"))
            }
            await lifetime.clientDisconnected()
        }

        /// The machine a session runs on: the requested one, or the default distribution's.
        func resolve(_ requested: MachineID?) throws(MawError) -> MachineID {
            if case .distribution(let name) = requested, store != nil {
                // The machine must carry the stored spelling, or one disk would get two machines.
                return .distribution(try installedName(name))
            }
            if let requested {
                return requested
            }
            guard let name = store?.defaultDistribution() else {
                throw .noDistributionInstalled
            }
            return .distribution(name)
        }

        /// The stored spelling of the installed distribution that `name` names without regard
        /// to case. Without a store, nothing is installed.
        func installedName(_ name: DistroName) throws(MawError) -> DistroName {
            guard let metadata = try store?.installedDistribution(named: name) else {
                throw .distributionNotInstalled(name)
            }
            return metadata.name
        }

        /// A simulated sleep of the distribution's running machine (docs/daemon.md, "Sleep and
        /// wake"). It runs on a task of its own, so that the resume follows the pause even if this
        /// connection's task is cancelled or its client leaves.
        private func simulateSleep(_ requested: DistroName, seconds: Int, for processID: Int32)
            async throws(MawError) -> SimulatedSleepOutcome
        {
            guard allowsSimulatedSleep, let sleep else { return .refused(.notAllowed) }
            guard SleepCoordinator.simulatedSleepLimit.contains(seconds) else {
                return .refused(.durationOutOfRange(seconds: seconds))
            }
            let name = try installedName(requested)
            try refuseDuringRemoval(name)
            let machine = MachineID.distribution(name)
            guard
                let handle = await registry.machines().first(where: {
                    $0.status.machine == machine && $0.status.state == .running
                })?.handle
            else {
                return .refused(.notRunning(name))
            }
            log.notice(
                "\(machine): simulated sleep of \(seconds) s requested by process \(processID)")
            let result = await Task { () -> Result<SimulatedSleepResult, SimulatedSleepFailure> in
                do throws(SimulatedSleepFailure) {
                    return .success(
                        try await sleep.simulateSleep(of: handle, name: name, seconds: seconds))
                } catch {
                    return .failure(error)
                }
            }.value
            switch result {
            case .success(let slept): return .slept(slept)
            case .failure(.refused(let refusal)): return .refused(refusal)
            case .failure(.failed(let error)): throw error
            case .failure(.resumeFailed(let error)):
                // A paused machine that the registry lists as running would hang every session.
                _ = await registry.terminate(
                    machine, reason: "its resume after a simulated sleep failed")
                throw error
            }
        }

        /// Throws `distributionBusy` while a removal holds `name`: every request that names a
        /// distribution being removed fails until the removal is done.
        private func refuseDuringRemoval(_ name: DistroName) throws(MawError) {
            if operations.operation(on: name) == .removal {
                throw .distributionBusy(name, operation: .removal)
            }
        }

        // MARK: Removal

        /// Removes the installed distribution that `requested` names (docs/daemon.md,
        /// "Removing a distribution"): stops its machine, ending its sessions with
        /// `unregisterReason`, moves its directory into the staging directory, which is the
        /// moment it stops being installed, records the first installed distribution as the default
        /// if the removed one was the default, deletes its logs, and then the moved directory. Nothing after the move is undone or
        /// interrupted; a directory that the daemon could not delete is removed at its next
        /// start.
        func unregister(_ requested: DistroName, for processID: Int32) async throws(MawError)
            -> UnregisterSummary
        {
            let name = try installedName(requested)
            guard let store else { throw .distributionNotInstalled(requested) }
            let claim = try operations.claim(name, for: .removal)
            defer { operations.release(claim) }
            log.notice("\(name): removal requested by process \(processID)")
            let defaultBefore = store.defaultDistribution()

            let machine = MachineID.distribution(name)
            let stopped = await registry.terminate(machine, reason: Self.unregisterReason)
            let moved: URL
            do throws(MawError) {
                moved = try store.moveForRemoval(name)
            } catch {
                log.error("\(name): removal for process \(processID) failed: \(error.description)")
                throw error
            }
            // From here on the distribution is not installed.
            do throws(MawError) {
                try store.replaceDefaultDistribution(
                    removed: name, wasDefault: defaultBefore == name)
            } catch {
                log.error("\(name): the default could not be recorded: \(error.description)")
            }
            if let logDirectory {
                for file in MawPaths.distributionLogFiles(for: name, in: logDirectory) {
                    removeLog(file, of: name)
                }
            }
            store.removeStagingDirectory(moved)
            let leftOver = FileManager.default.fileExists(atPath: moved.path(percentEncoded: false))
            await sampler?.distributionsChanged()

            let defaultAfter = store.defaultDistribution()
            let newDefault = defaultBefore == name ? defaultAfter : nil
            log.notice(
                "\(name): removed for process \(processID); "
                    + (stopped.wasRunning
                        ? "its machine was stopped and \(stopped.endedSessions) "
                            + (stopped.endedSessions == 1 ? "session" : "sessions") + " ended"
                        : "its machine was not running")
                    + (leftOver ? "; \(moved.lastPathComponent) is removed at the next start" : "")
                    + (newDefault.map { "; \($0) is now the default" } ?? ""))
            return UnregisterSummary(
                name: name, newDefault: newDefault, endedSessions: stopped.endedSessions)
        }

        /// Deletes one of a removed distribution's logs. A log that does not exist is not an
        /// error; one that cannot be deleted is logged and left.
        private func removeLog(_ file: URL, of name: DistroName) {
            do throws(SystemError) {
                try LogFile.delete(file)
            } catch {
                guard error.code != ENOENT else { return }
                log.error("\(name): \(file.lastPathComponent) could not be deleted: \(error)")
            }
        }

        /// Every installed distribution with its machine's state, and the default.
        func distributions() async -> DistributionList {
            guard let store else {
                return DistributionList(distributions: [], defaultDistribution: nil)
            }
            var states: [DistroName: DistributionState] = [:]
            var off: [DistroName: [GuestFeature]] = [:]
            for machine in await registry.machines() {
                guard case .distribution(let name) = machine.status.machine else { continue }
                states[name] = DistributionState(machine.status.state)
                let features = machine.handle.featuresOff
                if machine.status.state == .running, !features.isEmpty { off[name] = features }
            }
            // The values in effect from each machine's next start; maw's defaults while the file
            // has errors, as no value of the file is in effect then.
            let file = settings?.read() ?? SettingsFile()
            let defaults = file.errors.isEmpty ? file.settings : MawSettings()
            let entries = store.installed().map {
                DistributionEntry(
                    name: $0.name, state: states[$0.name] ?? .stopped,
                    interop: $0.interopEnabled(byDefault: defaults.interop),
                    rosetta: $0.rosettaEnabled(byDefault: defaults.rosetta),
                    offInGuest: off[$0.name])
            }
            return DistributionList(
                distributions: entries, defaultDistribution: store.defaultDistribution(),
                invalidSettings: file.errors.isEmpty ? nil : settings?.displayName,
                switches: settings?.file == nil ? nil : await switches(file))
        }

        /// Runs an installation, an export, or an import on a task of its own, so that this
        /// connection can
        /// still cancel it, and replies to `request` when it ends. The task's value is whether it
        /// succeeded.
        private func startOperation(
            replyingTo request: XPCObject, on peer: XPCConnection,
            _ body: @escaping @Sendable () async throws(MawError) -> DaemonReply
        ) -> (id: UUID, task: Task<Bool, Never>) {
            let id = UUID()
            let task = Task {
                defer {
                    operationTasks.withLock {
                        if $0.running.removeValue(forKey: id) == nil {
                            $0.finished.insert(id)
                        }
                    }
                }
                let reply: DaemonReply
                do throws(MawError) {
                    reply = try await body()
                } catch {
                    reply = .failure(error)
                }
                self.send(reply, to: request, on: peer, descriptor: nil)
                if case .failure = reply { return false }
                return true
            }
            operationTasks.withLock {
                if $0.finished.remove(id) == nil {
                    $0.running[id] = task
                }
            }
            return (id, task)
        }

        /// A connection runs at most one installation, export, or import at a time.
        private func refuseASecondOperation(_ running: (id: UUID, task: Task<Bool, Never>)?)
            throws(MawError)
        {
            if let running, isRunning(running.id) {
                throw .daemonProtocolError(
                    reason:
                        "this connection is already installing, exporting, or importing a "
                        + "distribution")
            }
        }

        /// The descriptor that an `export` request carries, which must be open for writing and
        /// must not be a terminal.
        static func archiveDestination(in message: XPCObject) throws(MawError) -> OwnedDescriptor {
            guard let descriptor = try InterfaceCoding.descriptor(in: message) else {
                throw .daemonProtocolError(reason: "the export request carries no descriptor")
            }
            let mode = fcntl(descriptor.rawValue, F_GETFL) & O_ACCMODE
            guard mode == O_WRONLY || mode == O_RDWR else {
                descriptor.close()
                throw .daemonProtocolError(
                    reason: "the export request's descriptor is not open for writing")
            }
            if isatty(descriptor.rawValue) == 1 {
                descriptor.close()
                throw .exportToTerminal
            }
            return descriptor
        }

        /// The descriptor that an `import` request carries, which must be open for reading and
        /// must not be a terminal.
        static func archiveSource(in message: XPCObject) throws(MawError) -> OwnedDescriptor {
            guard let descriptor = try InterfaceCoding.descriptor(in: message) else {
                throw .daemonProtocolError(reason: "the import request carries no descriptor")
            }
            let mode = fcntl(descriptor.rawValue, F_GETFL) & O_ACCMODE
            guard mode == O_RDONLY || mode == O_RDWR else {
                descriptor.close()
                throw .daemonProtocolError(
                    reason: "the import request's descriptor is not open for reading")
            }
            if isatty(descriptor.rawValue) == 1 {
                descriptor.close()
                throw .importFromTerminal
            }
            return descriptor
        }

        /// Sends this connection's installation, export, or import progress as an event.
        private static func send(_ progress: InstallProgress, to peer: XPCConnection) {
            if let object = try? InterfaceCoding.encode(DaemonEvent.installProgress(progress)) {
                peer.send(object)
            }
        }

        /// Whether the installation, export, or import `id` has not finished yet.
        private func isRunning(_ id: UUID) -> Bool {
            operationTasks.withLock { $0.running[id] != nil }
        }

        /// Cancels every installation, export, and import, and waits until each has removed its
        /// traces.
        public func cancelOperations() async {
            let running = operationTasks.withLock { Array($0.running.values) }
            for task in running {
                task.cancel()
            }
            for task in running {
                _ = await task.value
            }
        }

        func status() async -> DaemonStatus {
            DaemonStatus(
                daemon: info,
                uptimeMilliseconds: UInt64(max(0, started.duration(to: clock.now).milliseconds)),
                canRunVirtualMachines: canRunVirtualMachines,
                machines: await registry.status(), rosetta: rosettaStatus(),
                settings: await settingsStatus())
        }

        /// The settings as the file holds them now, with the running distributions whose
        /// machine started with others (docs/decisions/0029-settings.md, decision 4), each
        /// compared with its own switches as they are now; `nil` for a daemon that reads no file.
        func settingsStatus() async -> SettingsStatus? {
            guard let settings, settings.file != nil else { return nil }
            let file = settings.read()
            var older: [DistroName] = []
            if file.errors.isEmpty {
                for running in await registry.machines() {
                    guard case .distribution(let name) = running.status.machine,
                        let started = running.handle.startSettings
                    else { continue }
                    let now = file.settings.withSwitches(of: try? store?.metadata(for: name))
                    guard started.settings.forMachines != now.forMachines else { continue }
                    older.append(name)
                }
            }
            return SettingsStatus(
                file: settings.displayName, warnings: file.warnings, errors: file.errors,
                olderSettings: older.sorted { $0.rawValue < $1.rawValue },
                switches: await switches(file))
        }

        /// Whether the switches hold under `file` and the shares of the running machines
        /// (docs/decisions/0029-settings.md, decision 12); `nil` while the file has errors.
        func switches(_ file: SettingsFile) async -> SwitchesState? {
            guard file.errors.isEmpty else { return nil }
            switch file.settings.macShare {
            case .readWrite:
                return .doNotHold
            case .folders:
                let home = (settings?.shareHome ?? URL(filePath: "/")).resolvingSymlinksInPath()
                let mawd = Bundle.main.executableURL?.resolvingSymlinksInPath().path
                let risky = file.settings.macShareFolders.compactMap { name -> RiskyFolder? in
                    let folder = home.appending(path: name).path
                    if let mawd, MacPath.names(of: mawd, below: folder) != nil {
                        return RiskyFolder(folder: name, holds: "the folder of mawd")
                    }
                    return name == "Library"
                        ? RiskyFolder(folder: name, holds: "~/Library/LaunchAgents") : nil
                }
                return .notGuaranteed(risky: risky)
            case .readOnly, .off:
                // A Mac program runs as the owner and reaches every file without the share: a
                // distribution with Mac programs on, now or at its next start, can change the
                // switches whatever macShare says.
                let running = await registry.machines()
                let interopOn = (store?.installed() ?? []).compactMap { metadata in
                    let started = running.first {
                        $0.status.machine == .distribution(metadata.name)
                    }
                    let fallback =
                        started?.handle.startSettings?.settings.interop ?? file.settings.interop
                    let atNextStart = metadata.interopEnabled(byDefault: file.settings.interop)
                    let now = metadata.interop ?? fallback
                    return atNextStart || (started != nil && now) ? metadata.name : nil
                }
                if !interopOn.isEmpty { return .interopOn(interopOn) }
                let writable = running.compactMap { running in
                    guard case .distribution(let name) = running.status.machine,
                        running.handle.shareState?.isWritable == true
                    else { return nil as DistroName? }
                    return name
                }
                return writable.isEmpty ? .hold : .holdFromNextStart(writable)
            }
        }

        /// The warnings of the settings that `machine` started with; `nil` without any.
        private func startWarnings(of machine: MachineID) async -> [String]? {
            let running = await registry.machines().first { $0.status.machine == machine }
            let warnings = running?.handle.startSettings?.warnings ?? []
            return warnings.isEmpty ? nil : warnings
        }

        /// Refuses an installation or an import while the settings have errors, before it
        /// begins, since its first start would be refused (docs/decisions/0029-settings.md,
        /// decision 3).
        private func refuseInvalidSettings() throws(MawError) {
            guard let settings else { return }
            let file = settings.read()
            if !file.errors.isEmpty {
                throw .invalidSettings(file: settings.displayName, problems: file.errors)
            }
        }

        /// Writes a distribution's switch in its `distro.json`, on a thread of its own, never on
        /// the pool.
        private func setSwitch(
            _ which: DistributionStore.Switch, _ enabled: Bool, for name: DistroName
        ) async throws(MawError) {
            guard let store else { return }
            try await runOnDedicatedThread { () throws(MawError) in
                try store.set(which, enabled, for: name)
            }
        }

        private func send(
            _ reply: DaemonReply, to request: XPCObject, on peer: XPCConnection,
            descriptor: OwnedDescriptor?
        ) {
            do throws(MawError) {
                if let object = try InterfaceCoding.encodeReply(
                    to: request, reply, descriptor: descriptor?.rawValue)
                {
                    peer.send(object)
                }
            } catch {
                log.error("a reply could not be encoded: \(error.description)")
            }
        }

        /// Throws `stopRefused` if a machine in `machines`, or any machine with `nil`, is busy or
        /// its guest cannot say, naming each such distribution, in the order of their names. The
        /// stop that follows begins in the same request (docs/decisions/0031-stopping-a-busy-guest.md,
        /// decision 10).
        private func refuseIfBusy(_ machines: [MachineID]?) async throws(MawError) {
            let busy = await registry.stopAnswers(for: machines)
                .compactMap { machine, answer in
                    Self.reason(answer).map { BusyDistribution(name: machine.name, reason: $0) }
                }
                .sorted { $0.name < $1.name }
            guard busy.isEmpty else {
                log.notice(
                    "stop refused: "
                        + busy.map { "\($0.name): \($0.reason)" }.joined(separator: "; "))
                throw .stopRefused(busy: busy, everyDistribution: machines == nil)
            }
        }

        /// Why `answer` keeps a stop without `--force` from going on, as a clause, or `nil`.
        static func reason(_ answer: StopAnswer) -> String? {
            switch answer {
            case .notBusy:
                return nil
            case .busy(let obstacle):
                return obstacle.description
            case .unclear(let error), .unanswered(let error):
                // The error can hold the agent's own text, which the guest chooses.
                var text = DisplayableText.make(error.description, replacement: "?", byteLimit: 500)
                if text.hasSuffix(".") { text.removeLast() }
                // The agent's errors begin with "The"; other text keeps its case.
                if text.hasPrefix("The ") { text = "the " + text.dropFirst(4) }
                return "maw could not tell whether it is busy: " + text
            }
        }

        private static func notify(_ peer: XPCConnection, that lease: Lease, ended reason: String) {
            let event = DaemonEvent.sessionEnded(
                SessionEnded(sessionID: lease.id, machine: lease.machine, reason: reason))
            if let object = try? InterfaceCoding.encode(event) {
                peer.send(object)
            }
        }
    }
#endif
