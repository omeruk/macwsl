import ArgumentParser
import Darwin
import Foundation
import MawCore
import MawDaemonKit
import MawTerminalIO
import MawVirtualization
import MawXPC
import Virtualization

/// `mawd serve`: the daemon. launchd runs it through the LaunchAgent that `mawd install`
/// writes, when a client connects to its Mach service.
struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Run the daemon (started by launchd; see mawd install).",
        discussion: """
            Serves the XPC interface on the Mach service that launchd registered for the \
            LaunchAgent, owns the virtual machines, and exits after five minutes without a \
            client or a running machine. SIGTERM stops every machine cleanly before it exits.
            """
    )

    @OptionGroup var settings: DaemonSettings

    /// For the measurements only: a shorter interval between samples. `mawd install` neither
    /// accepts nor writes it (docs/daemon.md).
    @Option(name: .customLong("sample-interval-ms"), help: .hidden)
    var sampleInterval: Int?

    /// For the measurements only: each sample sends the guest `info` instead of `sample`, and
    /// reports no memory. `mawd install` neither accepts nor writes it (docs/daemon.md).
    @Flag(name: .customLong("sample-with-info"), help: .hidden)
    var sampleWithInfo = false

    /// For the measurements only: distribution machines get no share of the home directory and
    /// no `maw.share` argument, so that a cold start can be compared with and without it.
    /// `mawd install` neither accepts nor writes it (docs/daemon.md).
    @Flag(name: .customLong("without-mac-share"), help: .hidden)
    var withoutMacShare = false

    /// For the measurements only: distribution machines forward no port, so that a cold start,
    /// the guest agent's idle cost, and sessions can be compared with and without forwarding.
    /// `mawd install` neither accepts nor writes it (docs/daemon.md).
    @Flag(name: .customLong("without-forwarding"), help: .hidden)
    var withoutForwarding = false

    /// For the measurements only: distribution machines open no DNS channel, so that a cold
    /// start can be compared with and without DNS through the Mac. Their agent then answers
    /// SERVFAIL. `mawd install` neither accepts nor writes it (docs/daemon.md).
    @Flag(name: .customLong("without-dns"), help: .hidden)
    var withoutDNS = false

    /// For the measurements only: distribution machines open no interop channel, so that
    /// `scripts/measure-interop.sh` can compare a cold start and the agent's idle cost with and
    /// without Mac programs. `mawd install` neither accepts nor writes it.
    @Flag(name: .customLong("without-interop"), help: .hidden)
    var withoutInterop = false

    /// For the measurements only: distribution machines get no Rosetta share and no Rosetta
    /// argument, so no Rosetta entry of either kind, so that `scripts/measure-rosetta.sh` can
    /// compare a cold start with and without Rosetta. `mawd install` neither accepts nor writes
    /// it (docs/decisions/0028-rosetta.md, decision 9).
    @Flag(name: .customLong("without-rosetta"), help: .hidden)
    var withoutRosetta = false

    /// For the measurements only: the first sessions of a distribution's machine do not wait for
    /// systemd-binfmt, so that a cold start can be compared with and without the hold
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 8). `mawd install` neither
    /// accepts nor writes it.
    @Flag(name: .customLong("without-session-hold"), help: .hidden)
    var withoutSessionHold = false

    /// For the integration tests only: distribution machines start as if Rosetta were not
    /// installed, so that the entry that stands in for it can be tested on any Mac.
    /// `mawd install` neither accepts nor writes it.
    @Flag(name: .customLong("rosetta-not-installed"), help: .hidden)
    var rosettaNotInstalled = false

    /// For the integration tests only: the configuration of Rosetta's share fails, as if
    /// Virtualization.framework had refused it, so that the start without the share
    /// (docs/decisions/0028-rosetta.md, decision 6) can be tested on any Mac. `mawd install`
    /// neither accepts nor writes it.
    @Flag(name: .customLong("rosetta-share-fails"), help: .hidden)
    var rosettaShareFails = false

    /// For the integration tests only: the clipboard requests use a pasteboard of this unique
    /// name instead of the general one. `mawd install` neither accepts nor writes it
    /// (docs/decisions/0026-clipboard-and-open.md, decision 8).
    @Option(name: .customLong("pasteboard-name"), help: .hidden)
    var pasteboardName: String?

    /// For the integration tests only: open requests are appended to this file instead of
    /// being opened. `mawd install` neither accepts nor writes it.
    @Option(name: .customLong("opener-record"), help: .hidden)
    var openerRecord: String?

    /// For the integration tests only: the owner's session is read from this file's word,
    /// `unlocked`, `locked`, or `notOnConsole`, instead of from macOS; a missing file refuses.
    /// `mawd install` neither accepts nor writes it.
    @Option(name: .customLong("session-state-file"), help: .hidden)
    var sessionStateFile: String?

    /// Whether a daemon under `label` may have the clipboard, the opener, and the session. A
    /// daemon under another label than `dev.maw.mawd`, which only the tests use, gets them only
    /// with all three test options, so that a test daemon never reaches the owner's clipboard
    /// or opens anything on the Mac (docs/decisions/0026-clipboard-and-open.md, decision 8).
    static func hasBuiltInServices(
        label: String, pasteboardName: String?, openerRecord: String?, sessionStateFile: String?
    ) -> Bool {
        label == DaemonInterface.defaultLabel
            || (pasteboardName != nil && openerRecord != nil && sessionStateFile != nil)
    }

    /// The clipboard, the opener, and the session of the built-in requests, from the hidden
    /// options or from macOS, and the lock monitor to keep alive with them, if any.
    static func services(
        pasteboardName: String?, openerRecord: String?, sessionStateFile: String?, log: DaemonLog
    ) async -> (MacServices, ScreenLockMonitor?) {
        let clipboard = PasteboardClipboard(name: pasteboardName)
        let opener: any MacOpener =
            openerRecord.map { RecordingOpener(path: $0) } ?? WorkspaceOpener()
        if let sessionStateFile {
            let session = MacSession(
                reader: SessionStateFileReader(path: sessionStateFile), log: log,
                followsNotifications: false)
            return (MacServices(clipboard: clipboard, opener: opener, session: session), nil)
        }
        let session = MacSession(reader: CGSessionReader(), log: log)
        // Registered on the main thread, whose run loop receives distributed notifications;
        // a thread that does not run its run loop never sees them (decision record 0026).
        let monitor = await MainActor.run {
            ScreenLockMonitor { locked in session.notified(locked: locked) }
        }
        return (MacServices(clipboard: clipboard, opener: opener, session: session), monitor)
    }

    /// What distribution machines need for Mac programs: the daemon's own home directory and
    /// environment, the guard, which is this executable run as `guard-mac-programs`, and the
    /// services of the clipboard and open requests.
    static func interop(services: MacServices?) -> VirtualMachineHandle.InteropFactory? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path else {
            return nil
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
            .path(percentEncoded: false)
        return VirtualMachineHandle.InteropFactory(
            home: home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home,
            daemonEnvironment: ProcessInfo.processInfo.environment,
            programGuard: MacProgramGuardLink(
                launch: MacProgramGuardLink.launcher(executable: executable)),
            services: services)
    }

    func validate() throws {
        if let sampleInterval, sampleInterval < 100 {
            throw ValidationError("--sample-interval-ms must be at least 100.")
        }
        if [withoutRosetta, rosettaNotInstalled, rosettaShareFails].filter({ $0 }).count > 1 {
            throw ValidationError(
                "Use at most one of --without-rosetta, --rosetta-not-installed, and "
                    + "--rosetta-share-fails.")
        }
    }

    func run() async throws {
        // A client that disappears must not take the daemon with it.
        signal(SIGPIPE, SIG_IGN)
        let label = settings.label
        let daemonLabel = try DaemonLabel(label)
        let paths = MawPaths()
        guard let lock = try DaemonLock.acquire(at: paths.daemonLockFile(label: label)) else {
            throw ValidationError("Another mawd serve already runs for \(label).")
        }
        // After the lock: a second daemon must not rename the log of the one that runs.
        let logFile = DaemonLogFile(in: settings.logDirectoryURL)
        let log = DaemonLog { logFile.write($0) }

        let canRunVirtualMachines = VirtualizationErrors.processHasEntitlement()
        log.notice(
            "mawd \(MawVersion.current) starting for \(label), process \(getpid()), "
                + "interface version \(DaemonInterface.version)")
        if !canRunVirtualMachines {
            log.error(
                "this executable lacks the \(VirtualizationErrors.entitlement) entitlement; "
                    + "sessions will fail until it is signed with scripts/sign-dev.sh and "
                    + "registered again with mawd install")
        }

        // Kept alive for the daemon's life with the services that it feeds.
        var services: MacServices?
        var lockMonitor: ScreenLockMonitor?
        if Self.hasBuiltInServices(
            label: label, pasteboardName: pasteboardName, openerRecord: openerRecord,
            sessionStateFile: sessionStateFile)
        {
            (services, lockMonitor) = await Self.services(
                pasteboardName: pasteboardName, openerRecord: openerRecord,
                sessionStateFile: sessionStateFile, log: log)
        } else {
            log.notice(
                "\(label) is not maw's own label and was not given --pasteboard-name, "
                    + "--opener-record, and --session-state-file: clipboard and open requests "
                    + "are refused")
        }
        defer { withExtendedLifetime(lockMonitor) {} }

        // The directory that the machines share: the home directory, or a test daemon's own.
        let macHome =
            settings.macShareHomeURL ?? FileManager.default.homeDirectoryForCurrentUser
        // The guest files: the installed ones, or a test daemon's own.
        let kernelDirectory = settings.kernelDirectoryOverride ?? paths.kernelDirectory
        // The settings (docs/decisions/0029-settings.md): ~/.mawconfig for dev.maw.mawd, and
        // only the file of --settings-file for any other label.
        let settingsReader = SettingsReader.forDaemon(
            label: label, settingsFile: settings.settingsFileURL, paths: paths,
            shareHome: macHome, kernelDirectory: kernelDirectory)
        if let file = settingsReader.file {
            log.notice("reading the settings from \(file.path(percentEncoded: false))")
        }
        // Uptimes count time asleep; the idle timers do not (decision 7), and stand still from
        // the Mac's willSleep until its wake.
        let clock = ContinuousClock()
        let idleClock = PausableClock(base: SuspendingClock())
        let lifetime = DaemonLifetime(
            clock: clock, idleClock: idleClock,
            readIdleTimeout: { [settings] in
                settings.daemonIdleTimeout.map { .seconds($0) }
                    ?? settingsReader.read().settings.daemonIdleTimeout
            },
            onIdle: { timeout in
                log.notice("no client and no machine for \(timeout); exiting")
                Darwin.exit(0)
            })
        // The registry reports activity changes in order through this stream, so that the
        // lifetime never sees them out of order.
        let (activity, activityContinuation) = AsyncStream.makeStream(of: Bool.self)
        Task {
            for await active in activity {
                await lifetime.setMachinesActive(active)
            }
        }
        // The registry reports state changes through this stream, to the sampler; a change that
        // arrives while the sampler handles the previous one is handled once.
        let (changes, changesContinuation) = AsyncStream.makeStream(
            of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let store = DistributionStore(paths: paths, daemonLabel: daemonLabel)
        removeStagingLeftovers(store: store, label: label, paths: paths, log: log)
        // The names that installations, exports, and removals hold, for every part below.
        let operations = DistributionOperations()
        // Rosetta (docs/decisions/0028-rosetta.md): asked at each start and each status request.
        let systemRosetta = SystemRosettaPlatform()
        let rosettaPlatform: any RosettaPlatform =
            rosettaNotInstalled ? NotInstalledRosettaPlatform(base: systemRosetta) : systemRosetta
        let rosettaFailures = RosettaFailures()
        let registry = MachineRegistry(
            clock: clock, idleClock: idleClock, idleTimeout: settings.machineIdleDuration,
            log: log,
            factory: VirtualMachineHandle.factory(
                kernelDirectory: kernelDirectory, logDirectory: settings.logDirectoryURL,
                store: store, log: log, canRunVirtualMachines: canRunVirtualMachines,
                samplesWithInfo: sampleWithInfo,
                macHome: withoutMacShare ? nil : macHome,
                forwardedPorts: withoutForwarding ? nil : ForwardedPortRegistry(),
                forwardingChanged: { changesContinuation.yield() },
                dnsResolver: withoutDNS ? nil : MacDNSResolver(),
                interop: withoutInterop ? nil : Self.interop(services: services),
                rosetta: withoutRosetta ? nil : rosettaPlatform, rosettaFailures: rosettaFailures,
                rosettaShareFails: rosettaShareFails, settings: settingsReader,
                machineIdleTimeout: settings.machineIdleTimeout.map { .seconds($0) },
                withoutSessionHold: withoutSessionHold),
            activityChanged: { activityContinuation.yield($0) },
            stateChanged: { changesContinuation.yield() }, operations: operations)
        // Sleep and wake (decisions 13 to 17 of decision record 0030): the idle timers stand
        // still from willSleep until the wake, and each wake and clock gap sets the clocks.
        let sleep = SleepCoordinator(timers: idleClock, registry: registry, log: log)
        // One stream, so that the coordinator handles the notifications in the order they come.
        let (powerEvents, powerEventSink) = AsyncStream.makeStream(
            of: SleepCoordinator.PowerEvent.self)
        let powerMonitor = await MainActor.run {
            PowerNotificationMonitor(
                willSleep: { powerEventSink.yield(.willSleep) },
                didWake: { powerEventSink.yield(.didWake) },
                clockChanged: { powerEventSink.yield(.clockChanged) })
        }
        // Its own observer of the unlock, which also a test daemon without the lock monitor
        // above has: one of the fallbacks when didWake does not arrive.
        let unlockMonitor = await MainActor.run {
            ScreenLockMonitor { locked in
                if !locked { powerEventSink.yield(.screenUnlocked) }
            }
        }
        defer { withExtendedLifetime((powerMonitor, unlockMonitor)) {} }
        Task { await sleep.run(powerEvents) }
        Task {
            await ClockGapDetector.watch { gap in await sleep.clockGap(gap) }
        }
        // The Mac's clock is the guests' only time authority (decision 19): their clocks are
        // checked every 30 s awake, or every --clock-check-interval of a test daemon.
        Task { await sleep.runClockChecks(every: settings.clockCheckDuration) }
        let sampler = FigureSampler(
            clock: clock, registry: registry, store: store, kernelDirectory: kernelDirectory,
            interval: sampleInterval.map { .milliseconds($0) }
                ?? FigureSampler<ContinuousClock>.defaultInterval,
            log: log)
        Task {
            for await _ in changes {
                await sampler.machinesChanged()
            }
        }
        let installer = Installer(
            store: store,
            images: ImageCache(directory: settings.imageCacheDirectoryURL, log: log),
            makeMachine: { (name: DistroName) throws(MawError) -> any ProvisioningMachine in
                guard canRunVirtualMachines else { throw .virtualizationEntitlementMissing }
                return VirtualProvisioningMachine(
                    kernelDirectory: kernelDirectory,
                    consoleLog: MawPaths.installLogFile(for: name, in: settings.logDirectoryURL),
                    log: log)
            },
            freeSpace: FreeSpace.probe,
            startMachine: { machine throws(MawError) in try await registry.start(machine) },
            makeMACAddress: { VZMACAddress.randomLocallyAdministered().string },
            operations: operations, log: log)
        let exporter = Exporter(
            store: store, operations: operations,
            makeMachine: { (name: DistroName) throws(MawError) -> any ExportingMachine in
                guard canRunVirtualMachines else { throw .virtualizationEntitlementMissing }
                return VirtualProvisioningMachine(
                    kernelDirectory: kernelDirectory,
                    consoleLog: MawPaths.exportLogFile(for: name, in: settings.logDirectoryURL),
                    log: log)
            },
            isStopped: { machine in await registry.isStopped(machine) },
            logDirectory: settings.logDirectoryURL, log: log)
        let importer = Importer(
            store: store, operations: operations,
            makeMachine: { (name: DistroName) throws(MawError) -> any ImportingMachine in
                guard canRunVirtualMachines else { throw .virtualizationEntitlementMissing }
                return VirtualProvisioningMachine(
                    kernelDirectory: kernelDirectory,
                    consoleLog: MawPaths.installLogFile(for: name, in: settings.logDirectoryURL),
                    log: log)
            },
            freeSpace: FreeSpace.probe,
            startMachine: { machine throws(MawError) in try await registry.start(machine) },
            makeMACAddress: { VZMACAddress.randomLocallyAdministered().string },
            registered: { await sampler.distributionsChanged() },
            logDirectory: settings.logDirectoryURL, log: log)
        let service = DaemonService(
            clock: clock, registry: registry, lifetime: lifetime,
            canRunVirtualMachines: canRunVirtualMachines, store: store, installer: installer,
            exporter: exporter, importer: importer, sampler: sampler, operations: operations,
            logDirectory: settings.logDirectoryURL,
            log: log,
            rosettaStatus: { [withoutRosetta] in
                // Without Rosetta (--without-rosetta) no machine is told about it, so the status
                // says nothing about it either; a distribution removed since its start is left
                // out.
                withoutRosetta
                    ? nil
                    : RosettaStatus(
                        availability: rosettaPlatform.availability(),
                        translationIsPartOfMacOS: rosettaPlatform.translationIsPartOfMacOS,
                        shareFailures: rosettaFailures.all.filter { store.isInstalled($0) })
            }, settings: settingsReader, sleep: sleep,
            allowsSimulatedSleep: settings.allowSimulatedSleep)

        let signals = SignalMonitor([SIGTERM, SIGINT, SIGHUP])
        Task {
            for await number in signals.signals {
                log.notice("received signal \(number); stopping every machine")
                await service.cancelOperations()
                let summary = await registry.shutdown(
                    reason: "the maw daemon is stopping", forGood: true)
                log.notice(
                    "stopped \(summary.stoppedMachines.count) machines and "
                        + "\(summary.endedSessions) sessions; exiting")
                Darwin.exit(0)
            }
        }

        let listener = XPCServiceListener(
            machService: label, codeSigningRequirement: PeerRequirement.codeSigningRequirement)
        listener.activate()
        await service.serve(listener)
        withExtendedLifetime(lock) {}
    }

    /// Removes the staging directories that an installation or a removal left behind when the
    /// daemon could not clean up, such as one interrupted by a crash or a power loss: this
    /// daemon's own, which no other process uses while it holds its lock, and those of earlier
    /// builds, whose names carry no label, only while no other daemon runs. A daemon creates
    /// staging directories only while it holds its lock, so with no other lock held, none of
    /// them belongs to an installation in progress.
    private func removeStagingLeftovers(
        store: DistributionStore, label: String, paths: MawPaths, log: DaemonLog
    ) {
        for leftover in store.removeStagingLeftovers() {
            let operation =
                leftover.hasSuffix(DistributionStore.removalSuffix) ? "removal" : "installation"
            log.notice("removed \(leftover), left by an interrupted \(operation)")
        }
        let legacy = store.legacyStagingDirectories()
        guard !legacy.isEmpty else { return }
        let others = DaemonLock.labelsHeld(in: paths.applicationSupportDirectory)
            .filter { $0 != label }
        guard others.isEmpty else {
            log.notice(
                "kept \(legacy.count) staging directories of an earlier build while "
                    + "\(others.joined(separator: ", ")) runs; a later start removes them")
            return
        }
        for leftover in store.removeLegacyStagingDirectories() {
            log.notice("removed \(leftover), left by an interrupted installation")
        }
    }
}

/// The settings that `mawd install` passes to `mawd serve` through the LaunchAgent. All but
/// the defaults exist for the integration tests, which run a daemon of their own.
struct DaemonSettings: ParsableArguments {
    @Option(help: .hidden)
    var label = DaemonInterface.defaultLabel

    @Option(name: .customLong("log-directory"), help: .hidden)
    var logDirectory: String?

    @Option(name: .customLong("machine-idle-timeout"), help: .hidden)
    var machineIdleTimeout: Int?

    @Option(name: .customLong("daemon-idle-timeout"), help: .hidden)
    var daemonIdleTimeout: Int?

    @Option(name: .customLong("image-cache-directory"), help: .hidden)
    var imageCacheDirectory: String?

    /// The settings file of a test daemon, in place of ~/.mawconfig
    /// (docs/decisions/0029-settings.md, decision 9).
    @Option(name: .customLong("settings-file"), help: .hidden)
    var settingsFile: String?

    /// The directory that a test daemon shares in place of the home directory, so that its
    /// tests never share the owner's folders (decision 14).
    @Option(name: .customLong("mac-share-home"), help: .hidden)
    var macShareHome: String?

    /// The guest files that a test daemon starts its machines with, so that a branch's files can
    /// be tested while the installed ones stay as they are
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 12).
    @Option(name: .customLong("kernel-directory"), help: .hidden)
    var kernelDirectory: String?

    /// For a test daemon only: it carries out the `simulateSleep` request, which pauses one of
    /// its machines (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 17).
    @Flag(name: .customLong("allow-simulated-sleep"), help: .hidden)
    var allowSimulatedSleep = false

    /// For a test daemon only: the seconds between the checks of the guests' clocks, in place of
    /// 30, so that a test sees a correction within seconds
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 19).
    @Option(name: .customLong("clock-check-interval"), help: .hidden)
    var clockCheckInterval: Int?

    func validate() throws {
        do {
            _ = try DaemonLabel(label)
        } catch {
            throw ValidationError(
                "--label must be a launchd label such as dev.maw.mawd: \(error.reason).")
        }
        if settingsFile != nil, label == DaemonInterface.defaultLabel {
            throw ValidationError(
                "--settings-file is only for a test daemon under its own --label; "
                    + "\(DaemonInterface.defaultLabel) always reads ~/.mawconfig.")
        }
        if macShareHome != nil, label == DaemonInterface.defaultLabel {
            throw ValidationError(
                "--mac-share-home is only for a test daemon under its own --label; "
                    + "\(DaemonInterface.defaultLabel) always shares your home directory.")
        }
        if kernelDirectory != nil, label == DaemonInterface.defaultLabel {
            throw ValidationError(
                "--kernel-directory is only for a test daemon under its own --label; "
                    + "\(DaemonInterface.defaultLabel) always uses the installed guest files.")
        }
        if allowSimulatedSleep, label == DaemonInterface.defaultLabel {
            throw ValidationError(
                "--allow-simulated-sleep is only for a test daemon under its own --label; "
                    + "\(DaemonInterface.defaultLabel) never pauses its machines.")
        }
        if clockCheckInterval != nil, label == DaemonInterface.defaultLabel {
            throw ValidationError(
                "--clock-check-interval is only for a test daemon under its own --label; "
                    + "\(DaemonInterface.defaultLabel) always checks the clocks every 30 seconds.")
        }
        for (name, value) in [
            ("--machine-idle-timeout", machineIdleTimeout),
            ("--daemon-idle-timeout", daemonIdleTimeout),
            ("--clock-check-interval", clockCheckInterval),
        ] {
            if let value, value < 1 {
                throw ValidationError("\(name) must be at least 1 second.")
            }
        }
    }

    var logDirectoryURL: URL {
        logDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? MawPaths().logsDirectory
    }

    var imageCacheDirectoryOverride: URL? {
        imageCacheDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    var imageCacheDirectoryURL: URL {
        imageCacheDirectoryOverride ?? MawPaths().imageCacheDirectory
    }

    /// `--mac-share-home` as an absolute directory.
    var macShareHomeURL: URL? {
        macShareHome.map {
            URL(filePath: $0, directoryHint: .isDirectory).absoluteURL.standardizedFileURL
        }
    }

    /// `--kernel-directory` as an absolute directory.
    var kernelDirectoryOverride: URL? {
        kernelDirectory.map {
            URL(filePath: $0, directoryHint: .isDirectory).absoluteURL.standardizedFileURL
        }
    }

    /// `--settings-file` as an absolute path.
    var settingsFileURL: URL? {
        settingsFile.map { URL(filePath: $0).absoluteURL.standardizedFileURL }
    }

    var machineIdleDuration: Duration {
        machineIdleTimeout.map { .seconds($0) } ?? DaemonTimeouts.machineIdle
    }

    var daemonIdleDuration: Duration {
        daemonIdleTimeout.map { .seconds($0) } ?? DaemonTimeouts.daemonIdle
    }

    var clockCheckDuration: Duration {
        clockCheckInterval.map { .seconds($0) } ?? SleepCoordinator.clockCheckInterval
    }
}
