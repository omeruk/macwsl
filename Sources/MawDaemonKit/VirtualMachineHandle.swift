#if os(macOS)
    import Foundation
    import MawCore
    import MawProtocol
    import MawVirtualization
    import MawXPC
    import os

    /// A `MachineHandle` backed by a real virtual machine.
    public final class VirtualMachineHandle: MachineHandle {
        /// How long `start()` waits for the guest agent after the virtual machine starts.
        static let agentReadyTimeout = Duration.seconds(30)
        /// How long `stop()` waits for the guest to power off before it stops it by force. The
        /// initramfs machine runs no services that could take longer.
        static func stopLimit(of machine: MachineID) -> Duration {
            if case .distribution = machine { StopLimits.distribution } else { .seconds(10) }
        }
        /// The same after a start whose agent did not answer, before its error is reported.
        static let failedStartStopLimit = Duration.seconds(10)
        /// How long `stopReadiness()` takes at most. Under load, when an answer comes late, a
        /// stop does the most harm.
        static let readinessLimit = Duration.milliseconds(500)
        /// How long the connection for a session's `dialBack` request may take.
        static let connectTimeout = Duration.seconds(5)
        /// How long `sample()` waits for the connection, and then for the reply.
        static let sampleTimeout = Duration.seconds(1)
        /// How long `start()` waits for another virtual machine to release the disk.
        static let diskReleaseTimeout = Duration.seconds(10)

        public let machine: MachineID
        public let unexpectedStops: AsyncStream<String>
        public var cpuCount: Int { settings.cpuCount }
        public var memoryBytes: UInt64 { settings.memorySize.bytes }
        public var kernelRelease: String? { boot.withLock { $0.kernelRelease } }
        public var bootMilliseconds: UInt64? { boot.withLock { $0.milliseconds } }

        /// The share of the home directory, if the machine has one and its guest agent reported
        /// it mounted when it started. The Mac's path is the daemon's own, never the guest's.
        public var macShare: SharedDirectory? {
            guard boot.withLock({ $0.macShareMounted }),
                let share = settings.directoryShares.first(where: { $0.tag == MacShare.tag })
            else { return nil }
            return SharedDirectory(
                macPath: Self.displayPath(share.url), linuxPath: MacShare.linuxPath)
        }

        /// A distribution's share as it started: read-only, folders, the whole home directory, or
        /// none (`off`); `nil` for the initramfs machine.
        public var shareState: MacShareState? {
            guard case .distribution = machine else { return nil }
            guard let share = settings.directoryShares.first(where: { $0.tag == MacShare.tag })
            else { return MacShareState(mode: .off) }
            if let folders = share.folders {
                return MacShareState(mode: .folders, folders: folders)
            }
            return MacShareState(mode: share.isReadOnly ? .readOnly : .readWrite)
        }

        /// The Mac paths that the guest may reach through Mac programs and `open`: those of the
        /// share that the machine started with.
        var shareScope: MacShareScope {
            let share = settings.directoryShares.first(where: { $0.tag == MacShare.tag })
            return MacShareScope(
                home: share.map { Self.displayPath($0.url) }, folders: share?.folders)
        }

        /// The distribution's `localhost` forwarding while its machine runs; `nil` before the
        /// agent answers, after the machine stops, and for the initramfs machine.
        public var forwarding: PortForwarding? {
            if forwardingTurnedOff { return .turnedOff }
            return forwarder.withLock { $0 }?.forwarding
        }

        public let idleTimeout: MawSettings.IdleTimeout?
        /// The file's settings and warnings, and once the agent has answered, a warning when the
        /// swap file could not be used.
        public var startSettings: SettingsFile? {
            guard boot.withLock({ $0.swapFailed }), var file = fileAtStart else {
                return fileAtStart
            }
            file.warnings.append(
                "swap is off in \(machine.name): the guest could not make or use its swap file. "
                    + "\(virtualMachine.consoleLogURL.path(percentEncoded: false)) says why.")
            return file
        }
        public var featuresOff: [GuestFeature] { boot.withLock { $0.featuresOff } }
        public var unfinishedPackages: PackageAudit? { boot.withLock { $0.unfinishedPackages } }
        private let fileAtStart: SettingsFile?
        public let activity: MachineActivity? = MachineActivity()
        /// `localhostForwarding = false` at the machine's start.
        private let forwardingTurnedOff: Bool

        /// A directory's path without a trailing `/`, such as `/Users/ayse`.
        static func displayPath(_ url: URL) -> String {
            let path = url.standardizedFileURL.path(percentEncoded: false)
            return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }

        private let virtualMachine: VirtualMachine
        private let settings: VMConfiguration
        private let stopContinuation: AsyncStream<String>.Continuation
        private let stopRequested = OSAllocatedUnfairLock(initialState: false)
        /// Set by `stopForwarding()`: the machine is stopping or has stopped, by request or
        /// not, and no forwarder may start.
        private let forwardingEnded = OSAllocatedUnfairLock(initialState: false)
        private let boot = OSAllocatedUnfairLock(
            initialState: (
                kernelRelease: String?.none, milliseconds: UInt64?.none, macShareMounted: false,
                featuresOff: [GuestFeature](), swapFailed: false,
                unfinishedPackages: PackageAudit?.none
            ))
        /// The question about unfinished packages after a distribution's start.
        private let packageAudit = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        private let log: DaemonLog
        /// For the measurements only: `sample()` sends `info` instead (`mawd serve
        /// --sample-with-info`).
        private let samplesWithInfo: Bool
        /// The ports that every distribution forwards; `nil` turns forwarding off, as for the
        /// initramfs machine and in tests.
        private let forwardedPorts: ForwardedPortRegistry?
        private let forwardingChanged: @Sendable () -> Void
        private let forwarder = OSAllocatedUnfairLock<PortForwarder?>(initialState: nil)
        /// The Mac's resolver for the distribution's DNS; `nil` turns DNS through the Mac off,
        /// as for the initramfs machine, in tests, and with `mawd serve --without-dns`.
        private let dnsResolver: (any SystemDNSResolving)?
        private let relay = OSAllocatedUnfairLock<DNSRelay?>(initialState: nil)
        /// What the distribution's Mac programs need; `nil` turns them off, as for the initramfs
        /// machine, in tests, and with `mawd serve --without-interop`.
        private let interop: Interop?
        private let macPrograms = OSAllocatedUnfairLock<MacProgramHost?>(initialState: nil)

        /// What a distribution's machine needs for its Mac programs.
        public struct Interop: Sendable {
            public var home: String
            public var daemonEnvironment: [String: String]
            public var isEnabled: @Sendable () -> Bool
            public var programGuard: MacProgramGuardLink
            /// The clipboard, the opener, and the session, shared by every machine.
            public var services: MacServices?

            public init(
                home: String, daemonEnvironment: [String: String],
                isEnabled: @escaping @Sendable () -> Bool, programGuard: MacProgramGuardLink,
                services: MacServices? = nil
            ) {
                self.home = home
                self.daemonEnvironment = daemonEnvironment
                self.isEnabled = isEnabled
                self.programGuard = programGuard
                self.services = services
            }
        }

        /// What the factory gives every distribution's machine for its Mac programs.
        public struct InteropFactory: Sendable {
            public var home: String
            public var daemonEnvironment: [String: String]
            public var programGuard: MacProgramGuardLink
            public var services: MacServices?

            public init(
                home: String, daemonEnvironment: [String: String],
                programGuard: MacProgramGuardLink, services: MacServices? = nil
            ) {
                self.home = home
                self.daemonEnvironment = daemonEnvironment
                self.programGuard = programGuard
                self.services = services
            }
        }

        /// The Mac programs of `machine`: only a distribution's machine has them. The initramfs
        /// machine has none, and the provisioning machines of an installation, an export, or an
        /// import are not built by this factory at all, so none of them gets the interop
        /// channel (docs/security.md, "Mac programs from Linux").
        static func interop(
            for machine: MachineID, factory: InteropFactory?, store: DistributionStore,
            byDefault: Bool = true
        ) -> Interop? {
            guard case .distribution(let name) = machine, let factory else { return nil }
            return Interop(
                home: factory.home, daemonEnvironment: factory.daemonEnvironment,
                isEnabled: {
                    // The switch is read for every request, so that a change applies at once;
                    // without one, `~/.mawconfig`'s value at the machine's start applies.
                    ((try? store.metadata(for: name)) ?? nil)?.interopEnabled(byDefault: byDefault)
                        ?? false
                }, programGuard: factory.programGuard, services: factory.services)
        }

        public init(
            machine: MachineID, configuration: VMConfiguration, log: DaemonLog = DaemonLog(),
            samplesWithInfo: Bool = false, forwardedPorts: ForwardedPortRegistry? = nil,
            forwardingChanged: @escaping @Sendable () -> Void = {},
            dnsResolver: (any SystemDNSResolving)? = nil, interop: Interop? = nil,
            idleTimeout: MawSettings.IdleTimeout? = nil, startSettings: SettingsFile? = nil,
            forwardingTurnedOff: Bool = false
        ) throws(MawError) {
            self.machine = machine
            self.idleTimeout = idleTimeout
            fileAtStart = startSettings
            self.forwardingTurnedOff = forwardingTurnedOff
            self.dnsResolver = dnsResolver
            self.interop = interop
            self.log = log
            self.samplesWithInfo = samplesWithInfo
            self.forwardedPorts = forwardedPorts
            self.forwardingChanged = forwardingChanged
            settings = configuration.clamped(to: .host)
            virtualMachine = try VirtualMachine(name: machine.name, configuration: configuration)
            (unexpectedStops, stopContinuation) = AsyncStream.makeStream(of: String.self)
        }

        /// The factory for the daemon's machines: the initramfs machine, and one machine per
        /// installed distribution, which boots its disk with systemd (decision record 0013) and
        /// mounts `macHome` at `/mnt/mac` (decision record 0021). `macHome` is `nil` only for
        /// the measurements (`mawd serve --without-mac-share`). `rosettaShareFails` makes the
        /// configuration of Rosetta's share fail, for the integration tests
        /// (`mawd serve --rosetta-share-fails`).
        ///
        /// A distribution's machine reads `settings` at each start (docs/decisions/0029-settings.md):
        /// errors refuse the start, and the options of `mawd serve` win over the file's values:
        /// `nil` for `forwardedPorts`, `interop`, or `rosetta`, and `machineIdleTimeout`.
        public static func factory(
            kernelDirectory: URL, logDirectory: URL, store: DistributionStore, log: DaemonLog,
            canRunVirtualMachines: Bool, samplesWithInfo: Bool = false,
            macHome: URL?, forwardedPorts: ForwardedPortRegistry? = nil,
            forwardingChanged: @escaping @Sendable () -> Void = {},
            dnsResolver: (any SystemDNSResolving)? = nil, interop: InteropFactory? = nil,
            rosetta: (any RosettaPlatform)? = nil,
            rosettaFailures: RosettaFailures = RosettaFailures(), rosettaShareFails: Bool = false,
            settings: SettingsReader? = nil, machineIdleTimeout: Duration? = nil,
            withoutSessionHold: Bool = false
        ) -> MachineFactory {
            { (machine: MachineID) throws(MawError) -> any MachineHandle in
                guard canRunVirtualMachines else {
                    throw .virtualizationEntitlementMissing
                }
                let guest = try GuestFiles(directory: kernelDirectory)
                let configuration = VMConfiguration(
                    kernelURL: guest.kernelURL,
                    initramfsURL: guest.initramfsURL,
                    consoleLogURL: MawPaths.consoleLogFile(
                        forMachineNamed: machine.name, in: logDirectory))
                guard case .distribution(let name) = machine else {
                    return try VirtualMachineHandle(
                        machine: machine, configuration: configuration, log: log,
                        samplesWithInfo: samplesWithInfo)
                }
                let (metadata, file) = try startInputs(
                    name, store: store, settings: settings, log: log)
                let values = file?.settings ?? MawSettings()
                let make: @Sendable (VMConfiguration) throws(MawError) -> any MachineHandle = {
                    configuration throws(MawError) in
                    try VirtualMachineHandle(
                        machine: machine, configuration: configuration, log: log,
                        samplesWithInfo: samplesWithInfo,
                        forwardedPorts: values.localhostForwarding ? forwardedPorts : nil,
                        forwardingChanged: forwardingChanged,
                        dnsResolver: values.dnsTunneling ? dnsResolver : nil,
                        interop: Self.interop(
                            for: machine, factory: interop, store: store,
                            byDefault: values.interop),
                        idleTimeout: machineIdleTimeout.map { .after($0) } ?? values.vmIdleTimeout,
                        startSettings: file,
                        forwardingTurnedOff: forwardedPorts != nil && !values.localhostForwarding)
                }
                let disk = store.paths.diskImage(for: name)
                let configure = { (rosetta: Rosetta.Arguments?) in
                    var configured = distributionConfiguration(
                        configuration, disk: disk, metadata: metadata, macHome: macHome,
                        settings: values, rosetta: rosetta)
                    if withoutSessionHold {
                        configured.commandLine += " \(BootArgument.withoutSessionHold)"
                    }
                    return configured
                }
                // Rosetta (docs/decisions/0028-rosetta.md): asked at each start; without a
                // platform (mawd serve --without-rosetta), or switched off for the distribution
                // or in ~/.mawconfig, no Rosetta argument at all.
                switch rosettaArguments(
                    rosettaPlatform(rosetta, metadata: metadata, settings: values))
                {
                case nil:
                    return try make(configure(nil))
                case .missing(let reason):
                    rosettaFailures.clear(name)
                    return try make(configure(.missing(reason)))
                case .shareAttached:
                    let withShare = configure(.shareAttached)
                    let withoutShare = configure(.missing(.shareFailed))
                    return try RosettaFallbackHandle(
                        machine: machine, name: name,
                        withShare: { () throws(MawError) in
                            // mawd serve --rosetta-share-fails, for the integration tests.
                            if rosettaShareFails {
                                throw .invalidVMConfiguration(
                                    reason: "Rosetta's share was refused for a test "
                                        + "(mawd serve --rosetta-share-fails)")
                            }
                            return try make(withShare)
                        },
                        withoutShare: { () throws(MawError) in try make(withoutShare) },
                        failures: rosettaFailures, log: log)
                }
            }
        }

        /// Reads the settings for a start of `machine`: logs their warnings, and throws their
        /// errors, so that the start is refused. `nil` without a reader.
        /// A distribution's metadata, which must be installed, then its settings, as
        /// `readSettings` reads them, with the distribution's own switches in place of the
        /// file's `interop` and `rosetta`: the values that its machine runs with, which
        /// `--status` compares.
        static func startInputs(
            _ name: DistroName, store: DistributionStore, settings: SettingsReader?, log: DaemonLog
        ) throws(MawError) -> (DistroMetadata, SettingsFile?) {
            guard let metadata = try store.metadata(for: name), metadata.name == name else {
                throw .distributionNotInstalled(name)
            }
            var file = try readSettings(settings, for: .distribution(name), log: log)
            if let values = file?.settings { file?.settings = values.withSwitches(of: metadata) }
            return (metadata, file)
        }

        static func readSettings(
            _ reader: SettingsReader?, for machine: MachineID, log: DaemonLog
        ) throws(MawError) -> SettingsFile? {
            guard let reader else { return nil }
            let file = reader.read()
            for warning in file.warnings {
                log.notice("\(machine): \(warning)")
            }
            guard file.errors.isEmpty else {
                for error in file.errors {
                    log.error("\(machine): not started: \(error)")
                }
                throw .invalidSettings(file: reader.displayName, problems: file.errors)
            }
            return file
        }

        /// The Rosetta platform for a distribution's start: `nil`, as without a platform, when
        /// its switch or, without one, the settings turn Rosetta off.
        static func rosettaPlatform(
            _ platform: (any RosettaPlatform)?, metadata: DistroMetadata, settings: MawSettings
        ) -> (any RosettaPlatform)? {
            metadata.rosettaEnabled(byDefault: settings.rosetta) ? platform : nil
        }

        /// What a distribution's machine is told about Rosetta, from the platform's answer now;
        /// `nil` without a platform.
        static func rosettaArguments(_ platform: (any RosettaPlatform)?) -> Rosetta.Arguments? {
            guard let platform else { return nil }
            let reason = Rosetta.MissingReason.notAvailable(
                platform.availability(), translationIsPartOfMacOS: platform.translationIsPartOfMacOS
            )
            return reason.map { .missing($0) } ?? .shareAttached
        }

        /// A distribution's machine: its disk as the root file system, NAT networking with its
        /// MAC address, the CPUs, memory, and disk synchronization of `settings` (by default
        /// every CPU, half the memory, and `F_FULLFSYNC`), the clock set from the Mac's, and
        /// `macHome` as `macShare` shares it, which the initramfs mounts at `/mnt/mac`, with its
        /// path (`maw.home`) and the mode (`maw.share.mode`) on the kernel command line.
        static func distributionConfiguration(
            _ base: VMConfiguration, disk: URL, metadata: DistroMetadata, macHome: URL?,
            settings: MawSettings = MawSettings(), rosetta: Rosetta.Arguments? = nil,
            now: Date = Date()
        ) -> VMConfiguration {
            var configuration = base
            let resources = VMConfiguration.distributionResources()
            configuration.cpuCount = settings.processors ?? resources.cpuCount
            configuration.memorySize = settings.memory ?? resources.memorySize
            configuration.disks = [
                .init(
                    url: disk,
                    synchronization: settings.diskSync == .fsync ? .fsync : .full)
            ]
            configuration.network = .nat(macAddress: metadata.macAddress)
            var arguments = "maw.root=/dev/vda maw.clock=\(Int(now.timeIntervalSince1970))"
            // The share as macShare sets it (docs/decisions/0029-settings.md, decision 10).
            if let macHome, settings.macShare != .off {
                configuration.directoryShares = [
                    .init(
                        url: macHome, tag: MacShare.tag, isReadOnly: settings.macShare == .readOnly,
                        folders: settings.macShare == .folders ? settings.macShareFolders : nil)
                ]
                arguments += " \(MacShare.commandLineArgument)"
                // For mawpath. A home directory too long to encode is left out, and mawpath
                // then says that it is not known.
                if let home = MacShare.homeCommandLineArgument(displayPath(macHome)) {
                    arguments += " \(home)"
                }
            }
            if macHome != nil, let mode = MacShare.modeCommandLineArgument(settings.macShare) {
                arguments += " \(mode)"
            }
            // docs/decisions/0030-guest-settings-and-lifecycle.md, decisions 5 and 6.
            if !settings.dnsTunneling { arguments += " \(BootArgument.dns.rawValue)=off" }
            if settings.swap.bytes > 0 {
                arguments += " \(BootArgument.swap.rawValue)=\(settings.swap.bytes >> 20)"
            }
            if let rosetta {
                // docs/decisions/0028-rosetta.md, decision 3.
                if rosetta == .shareAttached {
                    configuration.rosettaShareTag = Rosetta.tag
                }
                arguments += " " + rosetta.commandLine(distribution: metadata.name)
            }
            configuration.commandLine = VMConfiguration.commandLine(appending: arguments)
            return configuration
        }

        public func start() async throws(MawError) {
            let started = ContinuousClock.now
            // Two machines must never write one disk. Virtualization.framework refuses a
            // locked disk with an unhelpful error, so wait for, or name, the other holder.
            for disk in settings.disks where !disk.isReadOnly {
                if DiskImage.isLocked(disk.url) {
                    log.notice(
                        "\(machine): waiting for another virtual machine to release its disk")
                }
                try await DiskImage.waitUntilUnlocked(disk.url, timeout: Self.diskReleaseTimeout)
            }
            let rootCheck = watchRootFileSystemCheck()
            let info: AgentInfo
            do throws(MawError) {
                try await virtualMachine.start()
                watchForUnexpectedStops()
                info = try await waitForAgent(rootCheck: rootCheck)
            } catch {
                rootCheck?.cancel()
                throw error
            }
            rootCheck?.cancel()
            let milliseconds = (ContinuousClock.now - started).milliseconds
            boot.withLock {
                $0 = (
                    ForegroundAnswer.displayableName(info.kernelRelease),
                    UInt64(max(0, milliseconds)),
                    info.macShareMounted, info.featuresOff,
                    (fileAtStart?.settings.swap.bytes ?? 0) > 0 && !info.swapActive, nil
                )
            }
            log.notice("\(machine): agent ready after \(milliseconds) ms")
            if settings.directoryShares.contains(where: { $0.tag == MacShare.tag }) {
                log.notice(
                    info.macShareMounted
                        ? "\(machine): \(MacShare.linuxPath) is mounted"
                        : "\(machine): \(MacShare.linuxPath) is not mounted; its console log says why"
                )
            }
            if !info.featuresOff.isEmpty {
                log.notice(
                    "\(machine): its /etc/maw.conf turned off "
                        + info.featuresOff.map(\.rawValue).joined(separator: ", "))
            }
            await startDNS()
            await startForwarding()
            if !info.featuresOff.contains(.interop) { await startMacPrograms() }
            if case .distribution = machine {
                // Beside the first session, which does not wait for it: the kernel command line
                // set the clock in whole seconds only (decision record 0030, decision 9).
                Task { await setClock() }
                startPackageAudit()
            }
        }

        /// Sets the guest's clock from the Mac's, and logs the result. A failure is only logged:
        /// the next wake, clock gap, or periodic check tries again.
        @discardableResult
        public func setClock() async -> ClockAdjustment? {
            switch await checkClock() {
            case .success(let adjustment):
                let milliseconds = adjustment.offsetNanoseconds / 1_000_000
                log.notice(
                    "\(machine): its clock was \(milliseconds) ms off"
                        + (adjustment.adjusted ? " and was set" : ""))
                return adjustment
            case .failure(let error):
                log.notice("\(machine): its clock was not set: \(error.description)")
                return nil
            }
        }

        public func checkClock() async -> Result<ClockAdjustment, MawError> {
            let client = virtualMachine.agentClient(
                connectTimeout: Self.sampleTimeout, replyTimeout: Self.sampleTimeout)
            do throws(MawError) {
                return .success(try await client.setClock())
            } catch {
                return .failure(error)
            }
        }

        public func pause() async throws(MawError) {
            try await virtualMachine.pause()
        }

        public func resume() async throws(MawError) {
            try await virtualMachine.resume()
        }

        public func pauseEnded() async {
            await virtualMachine.pauseEnded()
        }

        /// Opens the interop channel, last and on a task of its own, off the path of every
        /// session (docs/decisions/0025-mac-commands.md).
        private func startMacPrograms() async {
            guard let interop, !forwardingEnded.withLock({ $0 }) else { return }
            let virtualMachine = self.virtualMachine
            let started = MacProgramHost(
                machine: machine,
                environment: MacProgramHost.Environment(
                    openChannel: { () throws(MawError) -> OwnedDescriptor in
                        try await virtualMachine.openSessionConnection(
                            connectTimeout: Self.connectTimeout)
                    }, gate: virtualMachine.interopGate, home: interop.home,
                    daemonEnvironment: interop.daemonEnvironment, isEnabled: interop.isEnabled,
                    programGuard: interop.programGuard, services: interop.services,
                    activity: activity, share: shareScope),
                log: log)
            macPrograms.withLock { $0 = started }
            await started.start()
            if forwardingEnded.withLock({ $0 }) {
                await stopMacPrograms()
            }
        }

        /// Ends every Mac program of the machine before it stops.
        private func stopMacPrograms() async {
            let running = macPrograms.withLock { current in
                defer { current = nil }
                return current
            }
            await running?.stop()
        }

        public func interopSwitchedOff() async {
            await macPrograms.withLock { $0 }?.switchedOff()
        }

        public func macAccess() async -> MacAccess {
            if let host = macPrograms.withLock({ $0 }) { return await host.access() }
            return .refused(featuresOff.contains(.interop) ? .switchedOffInGuest : .unreachable)
        }

        /// Starts the distribution's DNS through the Mac before forwarding, so that the channel
        /// is open for the boot's first query. The relay opens its channel on a task of its own.
        private func startDNS() async {
            guard case .distribution = machine, let dnsResolver,
                !forwardingEnded.withLock({ $0 })
            else { return }
            let virtualMachine = self.virtualMachine
            let started = DNSRelay(
                machine: machine,
                environment: DNSRelay.Environment(
                    openChannel: { () throws(MawError) -> OwnedDescriptor in
                        try await virtualMachine.openSessionConnection(
                            connectTimeout: Self.connectTimeout)
                    }, resolver: dnsResolver),
                log: log, console: { virtualMachine.noteInConsole($0) })
            relay.withLock { $0 = started }
            await started.start()
            if forwardingEnded.withLock({ $0 }) {
                await stopDNS()
            }
        }

        private func stopDNS() async {
            let running = relay.withLock { current in
                defer { current = nil }
                return current
            }
            await running?.stop()
        }

        /// Starts the distribution's `localhost` forwarding, off the path of every session:
        /// the forwarder opens its channel on a task of its own.
        private func startForwarding() async {
            guard case .distribution = machine, let forwardedPorts,
                !forwardingEnded.withLock({ $0 })
            else { return }
            let virtualMachine = self.virtualMachine
            let started = PortForwarder(
                machine: machine,
                environment: PortForwarder.Environment(
                    openChannel: { () throws(MawError) -> OwnedDescriptor in
                        try await virtualMachine.openSessionConnection(
                            connectTimeout: Self.connectTimeout)
                    }, gate: virtualMachine.forwardingGate, activity: activity),
                registry: forwardedPorts, log: log, changed: forwardingChanged)
            forwarder.withLock { $0 = started }
            await started.start()
            // A stop that began meanwhile, requested or not, may have found no forwarder to
            // end: `stopForwarding()` sets the flag before it looks for one.
            if forwardingEnded.withLock({ $0 }) {
                await stopForwarding()
            }
        }

        /// Ends forwarding before the machine stops, so that its ports are free on the Mac at
        /// once and every forwarded connection is reset.
        private func stopForwarding() async {
            forwardingEnded.withLock { $0 = true }
            packageAudit.withLock { $0 }?.cancel()
            let running = forwarder.withLock { current in
                defer { current = nil }
                return current
            }
            await running?.stop()
        }

        public func openSessionConnection() async throws(MawError) -> OwnedDescriptor {
            try await virtualMachine.openSessionConnection(connectTimeout: Self.connectTimeout)
        }

        public func sample() async throws(MawError) -> GuestSample {
            let client = virtualMachine.agentClient(
                connectTimeout: Self.sampleTimeout, replyTimeout: Self.sampleTimeout)
            guard !samplesWithInfo else {
                // The cost of a request without reading the guest's figures; no figure results.
                _ = try await client.info()
                throw .guestAgentFailed(reason: "sample: replaced by info for a measurement")
            }
            return try await client.sample()
        }

        public func stopReadiness() async -> StopAnswer {
            // The initramfs machine does nothing by itself.
            guard case .distribution = machine else { return .notBusy }
            return await StopAnswer.asking(
                virtualMachine.agentClient(connectTimeout: Self.readinessLimit),
                within: Self.readinessLimit)
        }

        public func pressPowerKey() async throws(MawError) {
            try await virtualMachine.pressPowerKey()
        }

        /// Asks for unfinished packages beside the sessions, and warns in the log.
        private func startPackageAudit() {
            let client = virtualMachine.agentClient(
                connectTimeout: Self.connectTimeout, replyTimeout: .seconds(40))
            let task = Task { [machine, log, boot] in
                do throws(MawError) {
                    let found = try await PackageAuditing.result(clock: ContinuousClock()) {
                        () throws(MawError) in try await client.packageAudit()
                    }
                    guard let found, found.count > 0 else { return }
                    boot.withLock { $0.unfinishedPackages = found }
                    log.error(
                        "\(machine): dpkg reports unfinished packages: \(found.summary); "
                            + "\(PackageAudit.remedy) finishes them")
                } catch {
                    log.notice(
                        "\(machine): its packages were not checked: \(error.description)")
                }
            }
            packageAudit.withLock { $0 = task }
            if forwardingEnded.withLock({ $0 }) { task.cancel() }
        }

        public func stop() async -> String {
            await stop(within: Self.stopLimit(of: machine))
        }

        private func stop(within limit: Duration) async -> String {
            stopRequested.withLock { $0 = true }
            await stopForwarding()
            await stopMacPrograms()
            await stopDNS()
            let description: String
            do {
                switch try await virtualMachine.stop(within: limit) {
                case .alreadyStopped:
                    description = "it had already stopped"
                case .clean(let elapsed, let request):
                    description = "shutdown: clean after \(elapsed.milliseconds) ms via \(request)"
                case .forced(let elapsed):
                    description = "shutdown: forced after \(elapsed.milliseconds) ms"
                }
            } catch {
                description = "the stop failed: \(error.description)"
            }
            await virtualMachine.waitUntilStopped()
            stopContinuation.finish()
            activity?.finish()
            return description
        }

        /// Stops the machine at once, without asking the guest.
        public func forceStop(reason: String) async {
            stopRequested.withLock { $0 = true }
            await stopForwarding()
            await stopMacPrograms()
            await stopDNS()
            await virtualMachine.forceStop(reason: reason)
            stopContinuation.finish()
            activity?.finish()
        }

        /// Reports a stop that `stop()` did not cause.
        private func watchForUnexpectedStops() {
            Task { [self, virtualMachine, stopRequested, stopContinuation] in
                var reason: String?
                for await state in virtualMachine.states {
                    switch state {
                    case .stopped:
                        reason = "the guest powered off"
                    case .error(let error):
                        reason = error.description
                    case .starting, .running, .stopping:
                        continue
                    }
                    break
                }
                await stopForwarding()
                await stopMacPrograms()
                await stopDNS()
                if let reason, !stopRequested.withLock({ $0 }) {
                    stopContinuation.yield(reason)
                }
                stopContinuation.finish()
                // Ends the registry's task that follows the machine's activity.
                activity?.finish()
            }
        }

        /// On a distribution's machine, follows the console until systemd starts, and returns
        /// the root file system check that the initramfs reported, if any.
        ///
        /// Nothing else reads a distribution machine's console lines. Cancelling the task ends
        /// the line stream, which no one needs once the agent has answered.
        private func watchRootFileSystemCheck() -> Task<RootFileSystemCheck?, Never>? {
            guard case .distribution = machine else { return nil }
            return Task { [lines = virtualMachine.consoleLines] in
                var scanner = RootFileSystemCheckScanner()
                for await line in lines {
                    scanner.read(line)
                    if scanner.isFinished { break }
                }
                return scanner.check
            }
        }

        /// The error for a guest that powered off before its agent answered: a failed root file
        /// system check if the initramfs reported one, and otherwise the error of guest files
        /// that report none, which also covers older ones.
        static func powerOffBeforeAgent(
            machine: MachineID, rootCheck: RootFileSystemCheck?, diskImage: URL?,
            consoleLog: URL
        ) -> MawError {
            if case .distribution(let name) = machine, let rootCheck, !rootCheck.allowsBoot,
                let diskImage
            {
                return .rootFileSystemCheckFailed(
                    distribution: name, e2fsckStatus: rootCheck.e2fsckStatus,
                    diskImage: diskImage.path(percentEncoded: false),
                    consoleLog: consoleLog.path(percentEncoded: false))
            }
            return .vmFailed(reason: "the guest powered off before its agent answered")
        }

        /// Retries `info` until the agent answers, the machine stops, or the deadline passes, and
        /// returns the agent's answer.
        private func waitForAgent(
            rootCheck: Task<RootFileSystemCheck?, Never>?
        ) async throws(MawError) -> AgentInfo {
            let deadline = ContinuousClock.now + Self.agentReadyTimeout
            let client = virtualMachine.agentClient(connectTimeout: .milliseconds(250))
            while true {
                do throws(MawError) {
                    return try await client.info()
                } catch {
                    let state = await virtualMachine.state
                    if case .error(let failure) = state {
                        throw failure
                    }
                    if state == .stopped {
                        // The console has passed on every line once the machine has stopped,
                        // and the watcher has read them all.
                        await virtualMachine.waitUntilStopped()
                        throw Self.powerOffBeforeAgent(
                            machine: machine, rootCheck: await rootCheck?.value,
                            diskImage: settings.disks.first?.url,
                            consoleLog: virtualMachine.consoleLogURL)
                    }
                    guard case .guestAgentUnavailable = error, ContinuousClock.now < deadline
                    else {
                        _ = await stop(within: Self.failedStartStopLimit)
                        throw error
                    }
                }
            }
        }
    }
#endif
