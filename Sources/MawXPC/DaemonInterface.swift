#if os(macOS)
    import Foundation
    import MawCore
    import MawProtocol

    /// The XPC interface between `mawd` and its clients. docs/daemon.md specifies it.
    ///
    /// Every message is an XPC dictionary with a fixed `interfaceVersion` key and a JSON body
    /// (see `InterfaceCoding`). The client's first request on every connection is `hello`.
    public enum DaemonInterface {
        /// Incremented on every change to the messages below, their fields, or their meaning.
        public static let version: UInt32 = 18

        /// The LaunchAgent label, which is also the name of the daemon's Mach service.
        public static let defaultLabel = "dev.maw.mawd"

        /// Selects another label for clients, so that the integration tests can run against a
        /// daemon of their own. Not for users.
        public static let labelEnvironmentVariable = "MAW_DAEMON_LABEL"

        /// The label clients use: `MAW_DAEMON_LABEL` if set, otherwise `defaultLabel`.
        public static func label(
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> String {
            if let label = environment[labelEnvironmentVariable], !label.isEmpty {
                return label
            }
            return defaultLabel
        }
    }

    /// Client to daemon.
    public enum DaemonRequest: Codable, Equatable, Sendable {
        /// The first request on a connection. `clientVersion` is the client's `MawVersion`.
        case hello(clientVersion: String)
        /// Starts the machine if needed and opens a connection to its guest agent. `nil` means
        /// the default distribution's machine. The reply carries the connection's descriptor.
        /// The session lasts until this XPC connection closes.
        case openSession(MachineID?)
        case status
        /// Stops every machine and ends their sessions. Without `force`, it stops none while a
        /// distribution is busy, and fails with `stopRefused`
        /// (docs/decisions/0031-stopping-a-busy-guest.md, decision 10). Interface version 17.
        case shutdown(force: Bool)
        /// Installs a distribution. The daemon sends `installProgress` events while it works and
        /// replies when the installation has finished, failed, or been cancelled. It cancels
        /// the installation if this XPC connection closes.
        case install(InstallRequest)
        /// Checks what can be checked about an installation without its account: that the
        /// distribution is in the catalog, that the name is free and not being installed, and
        /// that the volume has room. `maw --install` asks before it asks for the account, so
        /// that nobody types a password for an installation that cannot start; `install`
        /// checks the same again.
        case checkInstall(distribution: String?, name: DistroName?)
        /// Cancels this connection's installation, export, or import. Replied to once its traces
        /// are removed, or once it has finished if it could no longer be cancelled: an
        /// installation or an import that had already registered the distribution.
        case cancel
        /// Lists every installed distribution with its machine's state, and the default. It
        /// starts no machine.
        case listDistributions
        /// Records the installed distribution `name` names, matched without regard to case, as
        /// the default. It starts no machine. The reply carries the stored spelling.
        case setDefault(DistroName)
        /// Turns the switch for running Mac programs on or off for the installed distribution
        /// `name` names, matched without regard to case, in its `distro.json`
        /// (docs/decisions/0025-mac-commands.md). It starts no machine; turning it off ends the
        /// distribution's running Mac programs. The reply carries the stored spelling.
        case setInterop(DistroName, enabled: Bool)
        /// Turns Rosetta on or off for the installed distribution `name` names, as `setInterop`
        /// does for Mac programs (docs/decisions/0029-settings.md, decision 6). It applies from
        /// the machine's next start. Interface version 12.
        case setRosetta(DistroName, enabled: Bool)
        /// Stops the machine of the installed distribution `name` names, matched without
        /// regard to case, and ends its sessions. Replied to once the machine has stopped. A
        /// machine that is starting finishes its start first. Without `force`, a busy
        /// distribution is not stopped, and the request fails with `stopRefused`. Interface
        /// version 17.
        case terminate(DistroName, force: Bool)
        /// Replied to with the first snapshot whose sequence is greater than `after`: at once if
        /// there is one, otherwise after the next sample or change. The first such request makes
        /// the connection a watcher until it closes. A connection has at most one outstanding.
        /// It starts no machine and takes no lease.
        case watchDistributions(after: UInt64)
        /// Checks that `name` names an installed distribution, matched without regard to case,
        /// that no other operation holds. `maw --unregister` asks before its question, so that
        /// the question names the stored spelling and is never asked in vain.
        case checkUnregister(DistroName)
        /// Stops the distribution's machine if it runs, ending its sessions, and deletes the
        /// distribution: its directory, with the disk image and `distro.json`, and its logs.
        /// Replied to once everything is deleted.
        case unregister(DistroName)
        /// Checks that `name` names an installed, stopped distribution that no other operation
        /// holds. `maw --export` asks before it creates its file, so that a refused export
        /// creates none.
        case checkExport(DistroName)
        /// Writes the distribution's root file system as an archive to the descriptor that the
        /// message carries, which the client opened for writing. The daemon sends
        /// `installProgress` events while it works and replies when the export has finished,
        /// failed, or been cancelled. It cancels the export if this XPC connection closes.
        case export(ExportRequest)
        /// Creates a distribution from the archive that the descriptor in the message reads,
        /// which the client opened for reading. The daemon sends `installProgress` events while
        /// it works and replies when the distribution is registered and its first start has
        /// ended, or when the import has failed or been cancelled. It cancels the import if this
        /// XPC connection closes before the registration.
        case `import`(ImportRequest)
        /// For the tests only: pauses the running machine of the installed distribution `name`
        /// names for `seconds`, with the idle timers stopped, then resumes it and sets the running
        /// machines' clocks as after the Mac's wake
        /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 17). Refused unless the
        /// daemon was started with `--allow-simulated-sleep`, which `dev.maw.mawd` refuses. It
        /// starts no machine. Interface version 15.
        case simulateSleep(DistroName, seconds: Int)
        /// Asks whether the machine's distribution may use the Mac now, by the checks of
        /// `pbcopy` and `xdg-open`: the terminal app asks it for its panes
        /// (docs/decisions/0033-terminal-escape-policy.md). It starts no machine and takes no
        /// lease. Interface version 18.
        case macAccess(MachineID)

        /// How the request is named in error messages.
        public var displayName: String {
            switch self {
            case .hello: "the version check"
            case .openSession: "opening a session"
            case .status: "the status request"
            case .shutdown: "the shutdown request"
            case .install: "the installation"
            case .checkInstall: "checking the installation"
            case .cancel: "the cancellation"
            case .listDistributions: "listing the distributions"
            case .setDefault: "setting the default distribution"
            case .setInterop: "switching Mac programs on or off"
            case .setRosetta: "switching Rosetta on or off"
            case .terminate: "terminating the distribution"
            case .watchDistributions: "watching the distributions"
            case .checkUnregister: "checking the removal"
            case .unregister: "the removal"
            case .checkExport: "checking the export"
            case .export: "the export"
            case .import: "the import"
            case .simulateSleep: "the simulated sleep"
            case .macAccess: "asking whether the distribution may use the Mac"
            }
        }
    }

    /// A value that must not appear in logs, descriptions, or error messages, such as a
    /// password. It is encoded as the plain value only where a message carries it.
    public struct Secret: Codable, Equatable, Sendable, CustomStringConvertible,
        CustomDebugStringConvertible, CustomReflectable
    {
        public let value: String

        public init(_ value: String) {
            self.value = value
        }

        public init(from decoder: any Decoder) throws {
            value = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(value)
        }

        public var description: String { "<redacted>" }
        public var debugDescription: String { "<redacted>" }
        public var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    public struct InstallRequest: Codable, Equatable, Sendable {
        /// A catalog name or alias; `nil` installs the catalog's recommended entry.
        public var distribution: String?
        /// The name to install it under; `nil` is the catalog entry's name.
        public var name: DistroName?
        /// The new account's name, validated by the client and again by the daemon.
        public var user: String
        public var password: Secret
        /// The Mac's language and region, such as `tr_TR.UTF-8`, generated in the guest if it
        /// supports it.
        public var locale: String?

        public init(
            distribution: String?, name: DistroName? = nil, user: String, password: Secret,
            locale: String?
        ) {
            self.distribution = distribution
            self.name = name
            self.user = user
            self.password = password
            self.locale = locale
        }

        /// The longest password, in bytes of UTF-8, that the new account can use with `sudo`.
        /// Ubuntu 24.04's sudo 1.9.15p5 refuses a password of `PAM_MAX_RESP_SIZE` (512) bytes
        /// or more before it reaches PAM (`plugins/sudoers/auth/pam.c`, `converse`), although
        /// `pam_unix` sets one of up to 512 bytes.
        public static let maximumPasswordBytes = 511

        /// The error for a password longer than `maximumPasswordBytes`.
        public static let passwordTooLong = MawError.invalidPassword(
            reason: "it is longer than sudo's limit of \(maximumPasswordBytes) bytes")
    }

    /// The steps of an installation, an export, and an import. Each operation's steps, in order,
    /// are in `installation`, `export`, and `import`.
    public enum InstallStep: String, Codable, Equatable, Sendable, CaseIterable {
        case download
        case verify
        /// Installation and import: the new disk and the provisioning machine. Export: the
        /// provisioning machine with the distribution's disk attached.
        case prepare
        case format
        case extract
        case configure
        /// Installation and import: writing the disk. Export: stopping the provisioning machine.
        case finish
        case start
        /// Export: the root file system's check, as at a start, and its read-only mount.
        case check
        /// Export: writing the archive.
        case archive
        /// Import: the checks of the extracted root file system before it is configured: its
        /// top level, its `/sbin/init`, and the files that choose its default user.
        case inspect

        /// An installation's steps, in order. `download` and `verify` are the only ones that a
        /// cached image skips; `verify` runs for every installation.
        public static let installation: [InstallStep] = [
            .download, .verify, .prepare, .format, .extract, .configure, .finish, .start,
        ]
        /// An export's steps, in order.
        public static let export: [InstallStep] = [.prepare, .check, .archive, .finish]
        /// An import's steps, in order.
        public static let `import`: [InstallStep] = [
            .prepare, .format, .extract, .inspect, .configure, .finish, .start,
        ]
    }

    /// The progress of an installation, an export, or an import.
    public enum InstallProgress: Codable, Equatable, Sendable {
        case started(InstallStep)
        case finished(InstallStep, milliseconds: UInt64)
        /// Sent at most a few times a second while `download` runs.
        case download(DownloadProgress)
    }

    public struct DownloadProgress: Codable, Equatable, Sendable {
        public var receivedBytes: UInt64
        public var totalBytes: UInt64
        /// The recent rate, or 0 while it is not known yet.
        public var bytesPerSecond: UInt64
        /// The bytes that were already in the cache from an earlier, interrupted download.
        public var resumedFromBytes: UInt64

        public init(
            receivedBytes: UInt64, totalBytes: UInt64, bytesPerSecond: UInt64,
            resumedFromBytes: UInt64
        ) {
            self.receivedBytes = receivedBytes
            self.totalBytes = totalBytes
            self.bytesPerSecond = bytesPerSecond
            self.resumedFromBytes = resumedFromBytes
        }
    }

    public struct InstallSummary: Codable, Equatable, Sendable {
        public var name: DistroName
        public var displayName: String
        public var defaultUser: String
        /// Whether it became the default distribution.
        public var isDefault: Bool
        public var milliseconds: UInt64

        public init(
            name: DistroName, displayName: String, defaultUser: String, isDefault: Bool,
            milliseconds: UInt64
        ) {
            self.name = name
            self.displayName = displayName
            self.defaultUser = defaultUser
            self.isDefault = isDefault
            self.milliseconds = milliseconds
        }
    }

    /// Daemon to client: the reply to a request.
    public enum DaemonReply: Codable, Equatable, Sendable {
        case welcome(DaemonInfo)
        /// The guest agent connection travels next to the body, as an XPC descriptor.
        case sessionOpened(SessionInfo)
        case status(DaemonStatus)
        case shutdownComplete(ShutdownSummary)
        case installed(InstallSummary)
        /// The reply to `checkInstall`: nothing known prevents the installation.
        case installPossible
        /// The reply to `cancel`. `wasRunning` is true if an installation, an export, or an
        /// import was stopped and its traces removed, and false if nothing was running or the
        /// installation or import had already registered the distribution and finished.
        case cancelled(wasRunning: Bool)
        /// The reply to `listDistributions`.
        case distributions(DistributionList)
        /// The reply to `setDefault`, with the stored spelling of the name.
        case defaultSet(DistroName)
        /// The reply to `setInterop`, with the stored spelling of the name and the new state.
        case interopSet(DistroName, enabled: Bool)
        /// The reply to `setRosetta`, with the stored spelling of the name and the new state.
        case rosettaSet(DistroName, enabled: Bool)
        /// The reply to `terminate`, once the machine has stopped.
        case terminated(TerminateSummary)
        /// The reply to `watchDistributions`.
        case distributionSnapshot(DistributionSnapshot)
        /// The reply to `checkUnregister`, with the stored spelling of the name.
        case unregisterPossible(DistroName)
        /// The reply to `unregister`, once the distribution is deleted.
        case unregistered(UnregisterSummary)
        /// The reply to `checkExport`, with the stored spelling of the name.
        case exportPossible(DistroName)
        /// The reply to `export`, once the archive is complete.
        case exported(ExportSummary)
        /// The reply to `import`, once the distribution is registered and its first start has
        /// ended, whether or not that start succeeded.
        case imported(ImportSummary)
        /// The reply to `simulateSleep`, once the machine has resumed and its clock was set, or
        /// at once if it was refused.
        case simulatedSleep(SimulatedSleepOutcome)
        case macAccess(MacAccess)
        case failure(MawError)
    }

    /// Daemon to client, without a request.
    public enum DaemonEvent: Codable, Equatable, Sendable {
        /// The session's machine stopped. The guest agent connection closes with it.
        case sessionEnded(SessionEnded)
        /// The installation, export, or import that this connection requested moved on.
        case installProgress(InstallProgress)
    }

    public struct DaemonInfo: Codable, Equatable, Sendable {
        public var version: String
        public var processID: Int32
        public var interfaceVersion: UInt32

        public init(version: String, processID: Int32, interfaceVersion: UInt32) {
            self.version = version
            self.processID = processID
            self.interfaceVersion = interfaceVersion
        }
    }

    public struct SessionInfo: Codable, Equatable, Sendable {
        public var sessionID: UInt64
        public var machine: MachineID
        /// The warnings of `~/.mawconfig` when this request started the machine, for the
        /// client's standard error; `nil` otherwise. Interface version 12.
        public var settingsWarnings: [String]?
        /// The share of the machine, for the working directory; `nil` for a machine without
        /// one of its own, such as the initramfs machine. Interface version 13.
        public var share: MacShareState?

        public init(
            sessionID: UInt64, machine: MachineID, settingsWarnings: [String]? = nil,
            share: MacShareState? = nil
        ) {
            self.sessionID = sessionID
            self.machine = machine
            self.settingsWarnings = settingsWarnings
            self.share = share
        }
    }

    public struct SessionEnded: Codable, Equatable, Sendable {
        public var sessionID: UInt64
        public var machine: MachineID
        /// Why the machine stopped, for example `maw --shutdown was run`.
        public var reason: String

        public init(sessionID: UInt64, machine: MachineID, reason: String) {
            self.sessionID = sessionID
            self.machine = machine
            self.reason = reason
        }
    }

    public struct DaemonStatus: Codable, Equatable, Sendable {
        public var daemon: DaemonInfo
        public var uptimeMilliseconds: UInt64
        /// Whether the daemon is signed with the virtualization entitlement.
        public var canRunVirtualMachines: Bool
        /// Machines that are starting, running, or stopping. Stopped machines are omitted.
        public var machines: [MachineStatus]
        /// Rosetta's state, asked for this reply (docs/decisions/0028-rosetta.md, decision 7);
        /// `nil` from a daemon that does not report it. Interface version 11.
        public var rosetta: RosettaStatus?
        /// The global settings as read for this reply; `nil` from a daemon that reads none.
        /// Interface version 12.
        public var settings: SettingsStatus?

        public init(
            daemon: DaemonInfo, uptimeMilliseconds: UInt64, canRunVirtualMachines: Bool,
            machines: [MachineStatus], rosetta: RosettaStatus? = nil,
            settings: SettingsStatus? = nil
        ) {
            self.daemon = daemon
            self.uptimeMilliseconds = uptimeMilliseconds
            self.canRunVirtualMachines = canRunVirtualMachines
            self.machines = machines
            self.rosetta = rosetta
            self.settings = settings
        }
    }

    /// `~/.mawconfig` as the daemon read it for a status reply (docs/decisions/0029-settings.md,
    /// decision 4).
    public struct SettingsStatus: Codable, Equatable, Sendable {
        /// How the messages name the file, such as `~/.mawconfig`.
        public var file: String
        /// Each a complete line that names the file's line.
        public var warnings: [String]
        /// Each a complete line; while there is one, no distribution's machine starts.
        public var errors: [String]
        /// The running distributions whose machine started with settings that differ from the
        /// file's now, in name order.
        public var olderSettings: [DistroName]
        /// Whether the switches hold; `nil` while the file has errors. Interface version 13.
        public var switches: SwitchesState?

        public init(
            file: String, warnings: [String] = [], errors: [String] = [],
            olderSettings: [DistroName] = [], switches: SwitchesState? = nil
        ) {
            self.file = file
            self.warnings = warnings
            self.errors = errors
            self.olderSettings = olderSettings
            self.switches = switches
        }
    }

    /// Rosetta for x86_64 Linux programs, as the daemon reports it in `DaemonStatus`.
    public struct RosettaStatus: Codable, Equatable, Sendable {
        /// What `VZLinuxRosettaDirectoryShare.availability` answered for this reply.
        public var availability: Rosetta.Availability
        /// Whether Intel binary translation is part of macOS (macOS 27 and later).
        public var translationIsPartOfMacOS: Bool
        /// The distributions whose machine started without the share at its last start,
        /// because it could not start with it.
        public var shareFailures: [DistroName]

        public init(
            availability: Rosetta.Availability, translationIsPartOfMacOS: Bool,
            shareFailures: [DistroName]
        ) {
            self.availability = availability
            self.translationIsPartOfMacOS = translationIsPartOfMacOS
            self.shareFailures = shareFailures
        }

        /// The line of `maw --status`.
        public var line: String {
            Rosetta.statusLine(
                availability: availability, translationIsPartOfMacOS: translationIsPartOfMacOS,
                shareFailures: shareFailures.map(\.rawValue))
        }
    }

    public struct MachineStatus: Codable, Equatable, Sendable {
        public enum State: String, Codable, Equatable, Sendable {
            case starting, running, stopping
        }

        public var machine: MachineID
        public var state: State
        /// Time since the machine started running; `nil` while it starts.
        public var uptimeMilliseconds: UInt64?
        public var cpuCount: Int
        public var memoryBytes: UInt64
        public var sessionCount: Int
        /// The share the machine started with; `nil` for one without a share of its own, such
        /// as the initramfs machine. Interface version 13.
        public var share: MacShareState?
        /// The packages that dpkg reported unfinished after the machine's start, if any.
        /// Interface version 16.
        public var unfinishedPackages: PackageAudit?

        public init(
            machine: MachineID, state: State, uptimeMilliseconds: UInt64?, cpuCount: Int,
            memoryBytes: UInt64, sessionCount: Int, share: MacShareState? = nil,
            unfinishedPackages: PackageAudit? = nil
        ) {
            self.share = share
            self.unfinishedPackages = unfinishedPackages
            self.machine = machine
            self.state = state
            self.uptimeMilliseconds = uptimeMilliseconds
            self.cpuCount = cpuCount
            self.memoryBytes = memoryBytes
            self.sessionCount = sessionCount
        }
    }

    public struct ShutdownSummary: Codable, Equatable, Sendable {
        public var stoppedMachines: [MachineID]
        public var endedSessions: Int

        public init(stoppedMachines: [MachineID], endedSessions: Int) {
            self.stoppedMachines = stoppedMachines
            self.endedSessions = endedSessions
        }
    }

    /// The reply to `listDistributions`.
    public struct DistributionList: Codable, Equatable, Sendable {
        /// Every installed distribution, by stored name and sorted by name.
        public var distributions: [DistributionEntry]
        /// What `maw` opens without `-d`: the default that `state.json` records if it is
        /// installed, otherwise the first installed distribution by name; `nil` with nothing
        /// installed.
        public var defaultDistribution: DistroName?
        /// How messages name the settings file when it has errors, so that no distribution can
        /// start and each entry's switches are maw's defaults where it has none of its own;
        /// `nil` otherwise. Interface version 12.
        public var invalidSettings: String?
        /// Whether the switches hold; `nil` without a settings file or while it has errors.
        /// Interface version 13.
        public var switches: SwitchesState?

        public init(
            distributions: [DistributionEntry], defaultDistribution: DistroName?,
            invalidSettings: String? = nil, switches: SwitchesState? = nil
        ) {
            self.switches = switches
            self.distributions = distributions
            self.defaultDistribution = defaultDistribution
            self.invalidSettings = invalidSettings
        }
    }

    public struct DistributionEntry: Codable, Equatable, Sendable {
        public var name: DistroName
        public var state: DistributionState
        /// Whether the distribution may run Mac programs: its switch on the Mac, or
        /// `~/.mawconfig`'s `interop` where it has none.
        public var interop: Bool
        /// Whether the distribution's machine gets Rosetta, in the same way. Interface version 12.
        public var rosetta: Bool
        /// The features that the running distribution's own `/etc/maw.conf` turned off, as its
        /// guest reported them, for display only; `nil` while it does not run. Interface
        /// version 14.
        public var offInGuest: [GuestFeature]?

        public init(
            name: DistroName, state: DistributionState, interop: Bool = true, rosetta: Bool = true,
            offInGuest: [GuestFeature]? = nil
        ) {
            self.offInGuest = offInGuest
            self.name = name
            self.state = state
            self.interop = interop
            self.rosetta = rosetta
        }
    }

    /// The state of a distribution's machine.
    public enum DistributionState: String, Codable, Equatable, Sendable, CaseIterable {
        case stopped, starting, running, stopping
    }

    /// The reply to `terminate`.
    public struct TerminateSummary: Codable, Equatable, Sendable {
        /// Whether this request stopped the machine. It is false for a machine that was
        /// stopped, that was already stopping, or whose start failed.
        public var wasRunning: Bool
        /// The sessions that ended with the machine.
        public var endedSessions: Int

        public init(wasRunning: Bool, endedSessions: Int) {
            self.wasRunning = wasRunning
            self.endedSessions = endedSessions
        }
    }

    /// The reply to `macAccess`.
    public enum MacAccess: Codable, Equatable, Sendable {
        case refused(MacRefusal)
        /// The Mac paths that the machine shares (`MacShareScope`), as it started.
        case allowed(home: String?, folders: [String]?)
    }

    /// The reply to `simulateSleep`.
    public enum SimulatedSleepOutcome: Codable, Equatable, Sendable {
        case slept(SimulatedSleepResult)
        case refused(SimulatedSleepRefusal)
    }

    /// What a simulated sleep measured.
    public struct SimulatedSleepResult: Codable, Equatable, Sendable {
        /// From the end of the pause to the end of the resume.
        public var pausedMilliseconds: UInt64
        /// The Mac's time less the guest's that the agent found after the resume, before it set
        /// the clock; `nil` if the agent could not be asked.
        public var offsetNanoseconds: Int64?
        /// Whether the agent set the guest's clock.
        public var clockSet: Bool
        /// From the end of the resume to the agent's reply; `nil` if the agent could not be asked.
        public var correctionMilliseconds: UInt64?
        /// `clock_gettime_nsec_np(CLOCK_UPTIME_RAW)` at the end of the resume, which a client on
        /// the same Mac can compare with its own readings.
        public var resumedAtUptimeNanoseconds: UInt64

        public init(
            pausedMilliseconds: UInt64, offsetNanoseconds: Int64?, clockSet: Bool,
            correctionMilliseconds: UInt64?, resumedAtUptimeNanoseconds: UInt64
        ) {
            self.resumedAtUptimeNanoseconds = resumedAtUptimeNanoseconds
            self.pausedMilliseconds = pausedMilliseconds
            self.offsetNanoseconds = offsetNanoseconds
            self.clockSet = clockSet
            self.correctionMilliseconds = correctionMilliseconds
        }
    }

    /// Why the daemon refused a simulated sleep before it paused anything.
    public enum SimulatedSleepRefusal: Error, Codable, Equatable, Sendable, LocalizedError {
        /// The daemon was not started with `--allow-simulated-sleep`.
        case notAllowed
        /// The distribution's machine is not running.
        case notRunning(DistroName)
        /// The distribution's machine is already in a simulated sleep.
        case alreadySleeping(DistroName)
        /// The duration is outside 1 to 600 seconds.
        case durationOutOfRange(seconds: Int)

        public var errorDescription: String? {
            switch self {
            case .notAllowed:
                "This daemon does not simulate sleeps."
            case .notRunning(let name):
                "\(name) is not running."
            case .alreadySleeping(let name):
                "\(name) is already in a simulated sleep."
            case .durationOutOfRange(let seconds):
                "A simulated sleep of \(seconds) seconds is outside 1 to 600 seconds."
            }
        }

        public var recoverySuggestion: String? {
            switch self {
            case .notAllowed:
                "Only a test daemon registered with mawd install --allow-simulated-sleep under its "
                    + "own --label simulates sleeps."
            case .notRunning:
                "Start the distribution first, for example with maw -d <name> -- true."
            case .alreadySleeping:
                "Wait for the first simulated sleep to end."
            case .durationOutOfRange:
                "Give a duration of 1 to 600 seconds."
            }
        }
    }

    /// The reply to `watchDistributions`: every installed distribution, sorted by name, with its
    /// state and figures (docs/daemon.md, "Watching the distributions").
    public struct DistributionSnapshot: Codable, Equatable, Sendable {
        /// Greater for every newer snapshot of the same daemon process.
        public var sequence: UInt64
        public var distributions: [DistributionFigures]
        /// As in `DistributionList`.
        public var defaultDistribution: DistroName?

        public init(
            sequence: UInt64, distributions: [DistributionFigures], defaultDistribution: DistroName?
        ) {
            self.sequence = sequence
            self.distributions = distributions
            self.defaultDistribution = defaultDistribution
        }
    }

    /// A directory of the Mac mounted in a distribution: the Mac's path, which the daemon
    /// shares, and where the guest mounts it.
    public struct SharedDirectory: Codable, Equatable, Sendable {
        public var macPath: String
        public var linuxPath: String

        public init(macPath: String, linuxPath: String) {
            self.macPath = macPath
            self.linuxPath = linuxPath
        }
    }

    /// One distribution in a snapshot. A figure that is not known is `nil`; the figures from
    /// `run` on exist only while the machine runs.
    public struct DistributionFigures: Codable, Equatable, Sendable {
        public var name: DistroName
        public var state: DistributionState
        /// The default user: `/etc/maw.conf`'s as the guest reported it, and `distro.json`'s
        /// before that and while the distribution does not run. Interface version 14.
        public var defaultUser: String
        public var diskImagePath: String
        /// The space the disk image takes on the Mac, and its size.
        public var diskAllocatedBytes: UInt64?
        public var diskSizeBytes: UInt64?
        /// Running: the release the guest agent reported. Otherwise: the installed guest files'.
        public var kernelRelease: String?
        /// Identifies the machine's run; it changes when the machine starts again.
        public var run: UInt64?
        public var uptimeMilliseconds: UInt64?
        /// From the start of the machine to its agent's answer.
        public var bootMilliseconds: UInt64?
        /// The machine's memory size.
        public var memoryLimitBytes: UInt64?
        /// Memory in use inside the guest: `MemTotal` minus `MemAvailable`.
        public var memoryUsedBytes: UInt64?
        public var ipv4Address: String?
        /// The CPU time of the machine's process over the last interval, in percent of one core.
        public var cpuPercent: Double?
        /// The memory footprint of the machine's process.
        public var hostMemoryBytes: UInt64?
        /// Diagnostic only: the last guest sample's time from the request to the reply.
        public var lastSampleMicroseconds: UInt64?
        /// The number of this run's samples since a client started watching while none did: 1
        /// for the first, and one more for each later sample, including one whose guest request
        /// failed. It lets a client tell a new sample from a snapshot that another change
        /// published.
        public var sampleNumber: UInt64?
        /// The Mac's home directory mounted in the distribution: present only while it runs and
        /// its guest reported the share mounted when it started (interface version 8).
        public var macShare: SharedDirectory?
        /// The distribution's `localhost` forwarding: present only while it runs (interface
        /// version 9).
        public var forwarding: PortForwarding?

        public init(
            name: DistroName, state: DistributionState, defaultUser: String, diskImagePath: String
        ) {
            self.name = name
            self.state = state
            self.defaultUser = defaultUser
            self.diskImagePath = diskImagePath
        }
    }

    /// A running distribution's `localhost` forwarding (docs/decisions/0023): the guest's ports
    /// that reach the Mac's 127.0.0.1 and ::1, and those that do not, with the reason.
    public struct PortForwarding: Codable, Equatable, Sendable {
        /// Why a port on which the guest listens is not forwarded.
        public enum Reason: String, Codable, Equatable, Sendable, CaseIterable {
            /// A Mac program holds the port on 127.0.0.1, on ::1, or on both.
            case inUseOnMac
            /// Another running distribution forwards the port.
            case forwardedForAnotherDistribution
            /// The port is below 1024, which a program that is not root may not use on the
            /// Mac's loopback addresses.
            case privilegedOnMac
            /// The Mac refused the port for another reason; `mawd.log` names the error.
            case bindFailed
            /// The distribution already forwards `PortForwarding.maximumPorts` ports.
            case limit
        }

        public struct NotForwarded: Codable, Equatable, Sendable {
            public var port: UInt16
            public var reason: Reason

            public init(port: UInt16, reason: Reason) {
                self.port = port
                self.reason = reason
            }
        }

        /// The ports a distribution forwards at most.
        public static let maximumPorts = 128

        /// In port order.
        public var forwarded: [UInt16]
        /// In port order.
        public var notForwarded: [NotForwarded]
        /// `true` when `localhostForwarding = false` turned the distribution's forwarding off
        /// at its machine's start; absent otherwise. Interface version 12.
        public var off: Bool?

        public init(forwarded: [UInt16] = [], notForwarded: [NotForwarded] = [], off: Bool? = nil) {
            self.forwarded = forwarded
            self.notForwarded = notForwarded
            self.off = off
        }

        /// Forwarding turned off by `localhostForwarding = false`.
        public static let turnedOff = PortForwarding(off: true)
    }

    /// The reply to `unregister`.
    public struct UnregisterSummary: Codable, Equatable, Sendable {
        /// The stored spelling of the removed distribution.
        public var name: DistroName
        /// The new default distribution, when the removed one was the default and another is
        /// installed; `nil` when the default did not change or nothing is installed any more.
        public var newDefault: DistroName?
        /// The sessions that ended with the machine.
        public var endedSessions: Int

        public init(name: DistroName, newDefault: DistroName?, endedSessions: Int) {
            self.name = name
            self.newDefault = newDefault
            self.endedSessions = endedSessions
        }
    }

    /// What `export` exports. The archive's descriptor travels next to the body.
    public struct ExportRequest: Codable, Equatable, Sendable {
        /// The distribution, matched without regard to case.
        public var name: DistroName
        public var format: ArchiveFormat

        public init(name: DistroName, format: ArchiveFormat) {
            self.name = name
            self.format = format
        }
    }

    /// The reply to `export`.
    public struct ExportSummary: Codable, Equatable, Sendable {
        /// The stored spelling of the exported distribution.
        public var name: DistroName
        public var format: ArchiveFormat
        /// The bytes written to the descriptor: the archive's size.
        public var bytes: UInt64
        public var milliseconds: UInt64

        public init(name: DistroName, format: ArchiveFormat, bytes: UInt64, milliseconds: UInt64) {
            self.name = name
            self.format = format
            self.bytes = bytes
            self.milliseconds = milliseconds
        }
    }

    /// What `import` imports. The archive's descriptor travels next to the body.
    public struct ImportRequest: Codable, Equatable, Sendable {
        /// The longest `archive`, in bytes of UTF-8: macOS's `MAXPATHLEN`, the longest path
        /// that `fcntl(F_GETPATH)` returns.
        public static let maximumArchiveBytes = 1024

        /// The new distribution's name, under the installation's naming rules.
        public var name: DistroName
        /// The user that `-u` names, if given: the default user, which must exist in the
        /// archive.
        public var user: String?
        /// Where the archive comes from, recorded in `distro.json`: the absolute path of the
        /// file that the client opened, or `DistroMetadata.ImportOrigin.standardInput`. The
        /// daemon records it and never opens it.
        public var archive: String
        /// Whether the new distribution may run Mac programs, from `--set-interop`, or `nil` to
        /// follow the settings. A value is written into `distro.json` at the registration, so
        /// that the import's own first start already follows it
        /// (docs/decisions/0025-mac-commands.md). Optional since interface version 12.
        public var interop: Bool?
        /// Whether the new distribution gets Rosetta, from `--set-rosetta`, or `nil` to follow
        /// the settings; written in the same way. Interface version 12.
        public var rosetta: Bool?

        public init(
            name: DistroName, user: String?, archive: String, interop: Bool? = nil,
            rosetta: Bool? = nil
        ) {
            self.name = name
            self.user = user
            self.archive = archive
            self.interop = interop
            self.rosetta = rosetta
        }

        /// Whether `archive` is one the daemon records: standard input, or an absolute path of
        /// at most `maximumArchiveBytes` bytes.
        public var hasValidArchive: Bool {
            archive == DistroMetadata.ImportOrigin.standardInput
                || (archive.hasPrefix("/") && archive.utf8.count <= Self.maximumArchiveBytes)
        }
    }

    /// The reply to `import`.
    public struct ImportSummary: Codable, Equatable, Sendable {
        /// The new distribution's name.
        public var name: DistroName
        /// The user that sessions run as when none is given, and what chose it.
        public var defaultUser: String
        public var defaultUserSource: DefaultUserChoice.Source
        /// Whether it became the default distribution.
        public var isDefault: Bool
        /// The bytes of the uncompressed archive that reached the provisioning machine.
        public var extractedBytes: UInt64
        /// From the request to the end of the first start.
        public var milliseconds: UInt64
        /// Why the first start failed, as `importStartFailed`; `nil` if it succeeded. The
        /// distribution stays installed either way.
        public var firstStartFailure: MawError?

        public init(
            name: DistroName, defaultUser: String, defaultUserSource: DefaultUserChoice.Source,
            isDefault: Bool, extractedBytes: UInt64, milliseconds: UInt64,
            firstStartFailure: MawError?
        ) {
            self.name = name
            self.defaultUser = defaultUser
            self.defaultUserSource = defaultUserSource
            self.isDefault = isDefault
            self.extractedBytes = extractedBytes
            self.milliseconds = milliseconds
            self.firstStartFailure = firstStartFailure
        }
    }
#endif
