#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// Every location maw reads or writes on the host.
///
/// All paths derive from the user's home directory, which tests replace with a temporary
/// directory. Nothing here touches the file system; callers create directories as needed.
public struct MawPaths: Sendable, Equatable {
    /// The home directory every other path is relative to.
    public let homeDirectory: URL

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
    }

    /// `~/Library/Application Support/maw`
    public var applicationSupportDirectory: URL {
        homeDirectory.appending(
            path: "Library/Application Support/maw", directoryHint: .isDirectory)
    }

    /// `~/Library/Application Support/maw/distros`
    public var distrosDirectory: URL {
        applicationSupportDirectory.appending(path: "distros", directoryHint: .isDirectory)
    }

    /// `~/Library/Application Support/maw/distros/<name>`
    public func distroDirectory(for name: DistroName) -> URL {
        distrosDirectory.appending(path: name.rawValue, directoryHint: .isDirectory)
    }

    /// `~/Library/Application Support/maw/distros/<name>/disk.img`, the sparse raw ext4 disk.
    public func diskImage(for name: DistroName) -> URL {
        distroDirectory(for: name).appending(path: "disk.img", directoryHint: .notDirectory)
    }

    /// `~/Library/Application Support/maw/distros/<name>/distro.json`, the distro metadata.
    public func metadataFile(for name: DistroName) -> URL {
        distroDirectory(for: name).appending(path: "distro.json", directoryHint: .notDirectory)
    }

    /// `~/Library/Application Support/maw/distros/.staging`, holding each daemon's staging
    /// directories. Distribution names cannot start with `.`, so it never collides with one.
    public var stagingRoot: URL {
        distrosDirectory.appending(path: Self.stagingRootName, directoryHint: .isDirectory)
    }

    /// `~/Library/Application Support/maw/distros/.staging/<label>`, the staging directories of
    /// the daemon with `label`, which only that daemon creates and removes.
    public func stagingDirectory(label: DaemonLabel) -> URL {
        stagingRoot.appending(path: label.rawValue, directoryHint: .isDirectory)
    }

    /// `~/Library/Application Support/maw/distros/.staging/<label>/<name>-<id>`, where an
    /// installation by the daemon with `label` builds a distribution before it renames the
    /// directory to `distroDirectory(for:)`.
    public func stagingDirectory(for name: DistroName, id: UUID, label: DaemonLabel) -> URL {
        stagingDirectory(label: label).appending(
            path: "\(name.rawValue)-\(id.uuidString)", directoryHint: .isDirectory)
    }

    /// The name of `stagingRoot`.
    public static let stagingRootName = ".staging"

    /// The prefix of the staging directories of earlier builds, `distros/.staging-<name>-<id>`,
    /// which carried no label.
    public static let legacyStagingPrefix = ".staging-"

    /// `~/Library/Application Support/maw/state.json`, the daemon's settings, such as the
    /// default distribution.
    public var stateFile: URL {
        applicationSupportDirectory.appending(path: "state.json", directoryHint: .notDirectory)
    }

    /// `~/Library/Caches/maw/images`, holding verified distribution images and partial
    /// downloads.
    public var imageCacheDirectory: URL {
        homeDirectory.appending(path: "Library/Caches/maw/images", directoryHint: .isDirectory)
    }

    /// `~/Library/Logs/maw/install/<name>.log`, the console of the machine that provisions
    /// the distribution `name`.
    public func installLogFile(for name: DistroName) -> URL {
        Self.installLogFile(for: name, in: logsDirectory)
    }

    // MARK: Log names

    /// The daemon's log is `mawd.log`, where launchd sends its output.
    public static let daemonLogName = "mawd"
    /// `mawd debug-boot` writes its machine's console to `debug-boot-console.log`.
    public static let debugBootConsoleLogName = "debug-boot-console"
    /// The directory, in a logs directory, of the provisioning machines' console logs. They
    /// have a directory of their own, so that no installation's log has the name of another
    /// file: a distribution named `install-foo` writes its console to `install-foo.log`.
    public static let installLogDirectoryName = "install"
    /// The directory, in a logs directory, of the console logs of the machines that export
    /// distributions. It is separate from `install`, so that an export never replaces the log
    /// of a distribution's installation.
    public static let exportLogDirectoryName = "export"

    /// `<log directory>/<machine>.log`, the console log of the machine named `machine`: a
    /// distribution's, or `initramfs`. A machine must not be named after another file in the
    /// directory, such as `mawd` (`daemonLogName`).
    public static func consoleLogFile(forMachineNamed machine: String, in logDirectory: URL)
        -> URL
    {
        logDirectory.appending(
            path: consoleLogFileName(forMachineNamed: machine), directoryHint: .notDirectory)
    }

    /// `<machine>.log`, the name of a machine's console log in the log directory.
    public static func consoleLogFileName(forMachineNamed machine: String) -> String {
        "\(machine).log"
    }

    /// `Library/Logs/maw`, the log directory's path relative to the home directory.
    public static let logsDirectoryPath = "Library/Logs/maw"

    /// `<log directory>/install/<name>.log`, the console of the machine that provisions the
    /// distribution `name`.
    public static func installLogFile(for name: DistroName, in logDirectory: URL) -> URL {
        logDirectory.appending(path: installLogDirectoryName, directoryHint: .isDirectory)
            .appending(path: "\(name.rawValue).log", directoryHint: .notDirectory)
    }

    /// `<log directory>/export/<name>.log`, the console of the machine that exported the
    /// distribution `name` last.
    public static func exportLogFile(for name: DistroName, in logDirectory: URL) -> URL {
        logDirectory.appending(path: exportLogDirectoryName, directoryHint: .isDirectory)
            .appending(path: "\(name.rawValue).log", directoryHint: .notDirectory)
    }

    /// The size at which a log is full: the daemon's, or a machine's console log.
    public static let logSizeLimit: UInt64 = 10 << 20

    /// `<log>.1`, which a full log becomes, in place of an older one.
    public static func olderLogFile(of log: URL) -> URL {
        log.appendingPathExtension("1")
    }

    /// `<log>.new`, under which the new file of a full log begins. Only a rotation that was
    /// interrupted leaves one.
    public static func newLogFile(of log: URL) -> URL {
        log.appendingPathExtension("new")
    }

    /// Every log that belongs to the distribution `name` alone, which `maw --unregister`
    /// deletes: its console log, its provisioning log, and the console log of its last
    /// export, then the older file of each and its new one. `Installer.reservedNames` keeps
    /// the first from being one of maw's own logs.
    public static func distributionLogFiles(for name: DistroName, in logDirectory: URL) -> [URL] {
        let logs = [
            consoleLogFile(forMachineNamed: name.rawValue, in: logDirectory),
            installLogFile(for: name, in: logDirectory),
            exportLogFile(for: name, in: logDirectory),
        ]
        return logs + logs.map(olderLogFile) + logs.map(newLogFile)
    }

    /// `~/Library/Application Support/maw/kernel`, holding the guest kernel and initramfs.
    public var kernelDirectory: URL {
        applicationSupportDirectory.appending(path: "kernel", directoryHint: .isDirectory)
    }

    /// `~/Library/Logs/maw`, holding daemon and per-VM console logs.
    public var logsDirectory: URL {
        homeDirectory.appending(path: Self.logsDirectoryPath, directoryHint: .isDirectory)
    }

    /// `~/Library/Logs/maw/mawd.log`, where launchd sends the daemon's output.
    public var daemonLogFile: URL {
        Self.daemonLogFile(in: logsDirectory)
    }

    /// `<log directory>/mawd.log`.
    public static func daemonLogFile(in logDirectory: URL) -> URL {
        logDirectory.appending(path: "\(daemonLogName).log", directoryHint: .notDirectory)
    }

    /// `~/Library/LaunchAgents/<label>.plist`, the daemon's LaunchAgent.
    public func launchAgentFile(label: String) -> URL {
        homeDirectory.appending(
            path: "Library/LaunchAgents/\(label).plist", directoryHint: .notDirectory)
    }

    /// `~/Library/Application Support/maw/<label>.lock`, which the running daemon holds locked,
    /// so that clients can tell whether it runs without connecting (and so starting it).
    public func daemonLockFile(label: String) -> URL {
        applicationSupportDirectory.appending(path: "\(label).lock", directoryHint: .notDirectory)
    }

    /// `~/.mawconfig`, the global settings file.
    public var globalConfigFile: URL {
        homeDirectory.appending(path: ".mawconfig", directoryHint: .notDirectory)
    }
}
