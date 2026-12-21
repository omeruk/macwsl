#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// Errors shared by every maw component.
///
/// Each case carries a user-facing message (`errorDescription`) and, where one exists, a concrete
/// next step (`recoverySuggestion`). Front ends print both; they never print a raw Swift error.
///
/// `Codable`, so that the daemon can return an error to its clients unchanged.
public enum MawError: Error, Equatable, Sendable, Codable {
    /// The reason of `machineStopped` when `maw --unregister` stopped the machine, after which
    /// running the command again cannot start it.
    public static let unregisterReason = "maw --unregister was run"

    /// A distribution name failed validation. `reason` explains which rule it broke.
    case invalidDistroName(String, reason: String)
    /// The requested feature exists in the command surface but has no implementation yet.
    /// `phase` names the roadmap phase that adds it, for example `"05"`.
    case notImplemented(feature: String, phase: String)
    /// A size such as `--memory 4G` could not be parsed.
    case invalidSize(String, reason: String)

    // MARK: Distributions and sessions

    /// `-d`, `--set-default`, or `--terminate` names a distribution that is not installed.
    case distributionNotInstalled(DistroName)
    /// `--cd` names a Mac directory outside the home directory, which Linux cannot see: an
    /// absolute macOS path (`SessionPlan.macOSDirectories`), or a relative path resolved
    /// against the Mac's current directory.
    case directoryNotShared(String)
    /// `--cd` names a Mac directory under the home directory that the machine's share leaves
    /// out, under `macShare = off` or `folders`; `reason` says which.
    case directoryNotInShare(String, reason: String)
    /// `--cd` names a relative path, and the Mac's current directory, against which it is
    /// resolved, cannot be read.
    case currentDirectoryUnreadable(reason: String)
    /// A session needs a distribution, and none is installed.
    case noDistributionInstalled
    /// `-u` names a user that does not exist in the distribution.
    case userNotFound(String, distribution: String)
    /// The initramfs did not boot `distribution`, because `e2fsck -p` could not check or repair
    /// its root file system: it exited with `e2fsckStatus`, 4 or more
    /// (`RootFileSystemCheck`). `diskImage` and `consoleLog` are the paths of the
    /// distribution's disk image and console log.
    case rootFileSystemCheckFailed(
        distribution: DistroName, e2fsckStatus: Int, diskImage: String, consoleLog: String)

    // MARK: Installation

    /// `--install` names a distribution that the catalog does not have.
    case unknownDistribution(String)
    /// `--install` names a distribution that is already installed.
    case distributionAlreadyInstalled(DistroName)
    /// Another `maw --install` or `maw --import`, `operation`, is creating a distribution of
    /// the same name.
    case installationInProgress(DistroName, by: DistributionOperation)
    /// The distribution's directory, `path`, exists but holds no `distro.json`, as a partial
    /// manual removal leaves it. maw never changes it: it may hold the distribution's disk.
    case distributionDirectoryExists(path: String)
    /// A user name failed Ubuntu's rules. `reason` explains which.
    case invalidUserName(String, reason: String)
    /// The password is empty, or the two entries differ, or standard input had none.
    case invalidPassword(reason: String)
    /// `--install` without `--user` must ask for the user, but standard input is not a
    /// terminal.
    case installNeedsTerminal
    /// The Mac has no network connection, or the server cannot be reached.
    case networkUnavailable(host: String, reason: String)
    /// The download failed for another reason, such as an HTTP error.
    case downloadFailed(url: String, reason: String)
    /// A downloaded image is shorter or longer than the catalog says.
    case imageSizeMismatch(path: String, expected: UInt64, actual: UInt64)
    /// A downloaded image does not have the SHA-256 that the catalog pins.
    case imageChecksumMismatch(path: String, expected: String, actual: String)
    /// A downloaded image that should be in the cache is not there.
    case imageMissing(path: String)
    /// The Mac's volume has less free space than the installation or the import, `operation`,
    /// needs.
    case insufficientDiskSpace(
        required: UInt64, available: UInt64, volume: String, for: DistributionOperation)
    /// A provisioning step failed. `step` names it.
    case provisioningFailed(step: String, reason: String)
    /// The installation was cancelled, because its client went away or the daemon stopped.
    case installationCancelled(DistroName)
    /// After Ctrl-C, the daemon answered that the installation had already ended, but its
    /// result did not reach maw, so whether the distribution was installed is not known.
    case installationOutcomeUnknown(DistroName)
    /// After Ctrl-C, the daemon did not answer the cancellation within the time that maw waits
    /// for it, although the connection stayed open, so the installation may still be ending.
    case installationCancellationUnconfirmed(DistroName)

    // MARK: Removal and export

    /// A request names a distribution that `operation` holds, such as `maw --export`.
    case distributionBusy(DistroName, operation: DistributionOperation)
    /// `maw --export` names a distribution whose machine is not stopped: it runs, starts, or
    /// stops.
    case distributionRunning(DistroName)
    /// `maw --unregister` asked whether to delete the distribution, and the answer was not yes.
    case unregisterDeclined(DistroName)
    /// `maw --unregister` could not move the distribution's directory away, so nothing was
    /// deleted. `reason` says why.
    case removalFailed(DistroName, reason: String)
    /// `maw --export` names a file that exists already; it never replaces one.
    case exportFileExists(path: String)
    /// `maw --export <distro> -` was run with standard output on a terminal.
    case exportToTerminal
    /// `maw --export <distro> -` was run with standard output closed or open only for reading.
    case exportOutputNotWritable
    /// A step of an export failed. `step` names it.
    case exportFailed(DistroName, step: String, reason: String)
    /// The reader of an export's archive closed its end before the archive was complete, as
    /// `maw --export <distro> - | head -c 1` does.
    case exportOutputClosed(DistroName)
    /// The export was cancelled, because its client went away or the daemon stopped.
    case exportCancelled(DistroName)

    // MARK: Import

    /// `maw --import` cannot open or read the archive at `path`. `reason` says why.
    case importArchiveNotReadable(path: String, reason: String)
    /// `maw --import <distro> -` was run with standard input on a terminal.
    case importFromTerminal
    /// `maw --import <distro> -` was run with standard input closed or open only for writing.
    case importInputNotReadable
    /// The archive, once decompressed, is not a tar archive: its first block has no `ustar`
    /// at offset 257. maw does not let the Mac read any other archive format.
    case importNotATarArchive(DistroName)
    /// The archive holds no root file system at its top level, for example because all of its
    /// files are under one directory. `found` says what its top level holds.
    case importNotARootFileSystem(DistroName, found: String)
    /// The archive's `/sbin/init`, followed through links inside the archive's root, is not
    /// systemd, which every maw distribution boots. `reason` says what it is instead.
    case importInitNotSystemd(DistroName, reason: String)
    /// A path that the import reads or writes in the archive's root file system cannot be
    /// resolved inside that root, for example because its links form a loop.
    case importPathNotResolvable(DistroName, path: String, reason: String)
    /// A step of an import failed before the distribution was registered. `step` names it.
    case importFailed(DistroName, step: String, reason: String)
    /// The import was cancelled, because its client went away or the daemon stopped.
    case importCancelled(DistroName)
    /// After Ctrl-C, the daemon did not confirm the cancellation of the import, or the import's
    /// own reply did not reach maw, so whether the distribution was imported is not known. An
    /// import that had registered its distribution goes on to its first start.
    case importOutcomeUnknown(DistroName)
    /// The imported distribution is registered, but its first start failed. `consoleLog` is
    /// the path of its console log, which explains the failure.
    case importStartFailed(DistroName, consoleLog: String, reason: String)

    // MARK: Daemon

    /// The LaunchAgent that runs `mawd` is not registered with launchd. `label` names it.
    case daemonNotInstalled(label: String)
    /// The daemon could not be reached, or it closed the connection.
    case daemonUnreachable(reason: String)
    /// The daemon exited, or the connection to it broke, while a request or session was active.
    case daemonConnectionLost(during: String)
    /// The client and the daemon speak different versions of the XPC interface.
    case daemonVersionMismatch(client: UInt32, daemon: UInt32)
    /// The daemon sent a message that the client cannot read, or the reverse.
    case daemonProtocolError(reason: String)
    /// This executable's code signature does not satisfy the daemon's peer requirement, so the
    /// daemon would refuse its connection. `identifier` is the signature's identifier.
    case clientSignatureRejected(identifier: String)
    /// The virtual machine that ran the session stopped. `reason` says why; it is
    /// `unregisterReason` when the distribution was deleted.
    case machineStopped(machine: String, reason: String)
    /// The LaunchAgent could not be installed or removed.
    case launchAgentFailed(reason: String)
    /// A `launchctl` command did not finish within `seconds` and was killed. `command` is the
    /// command line.
    case launchctlTimedOut(command: String, seconds: Int)
    /// launchd still had the job `service` (`gui/<uid>/<label>`) `seconds` seconds after
    /// `launchctl bootout`, so it could not be loaded again.
    case launchAgentNotRemoved(service: String, seconds: Int)
    /// A stop without `--force` stopped nothing, because the distributions in `busy` are busy or
    /// their guests could not say. `everyDistribution` is set for `maw --shutdown`, which then
    /// stops none (docs/decisions/0031-stopping-a-busy-guest.md, decision 10).
    case stopRefused(busy: [BusyDistribution], everyDistribution: Bool)
    /// `mawd install` or `mawd uninstall` (`command`) changed nothing, because the running
    /// daemon could not be asked to stop its distributions. `reason` is a sentence.
    case daemonNotAsked(command: String, reason: String)
    /// The daemon had the shutdown of `mawd install` or `mawd uninstall` but did not answer it
    /// within `seconds`, so it may still be stopping its distributions.
    case daemonStopUnanswered(seconds: Int)

    // MARK: Guest files

    /// A guest file (kernel, initramfs, or manifest) is missing. `path` is the missing file.
    case kernelNotFound(path: String)

    // MARK: Virtualization

    /// The process is not signed with the `com.apple.security.virtualization` entitlement.
    case virtualizationEntitlementMissing
    /// Virtualization.framework cannot run virtual machines here, for example inside a VM.
    case virtualizationUnavailable(reason: String)
    /// Virtualization.framework rejected the virtual machine configuration.
    case invalidVMConfiguration(reason: String)
    /// `mawd` may not read a folder that `macShareFolders` names: macOS's privacy protection
    /// denies it (`deniedByMacOS`), or the folder's permissions do
    /// (docs/decisions/0029-settings.md, decision 10).
    case macShareFolderNotReadable(path: String, deniedByMacOS: Bool)
    /// `~/.mawconfig` (`file`, as the user writes its path) has errors, so no distribution's
    /// machine starts until they are fixed (docs/decisions/0029-settings.md). Each problem is
    /// one line that names the file's line, the key, what is wrong, and the fix.
    case invalidSettings(file: String, problems: [String])
    /// The virtual machine failed to start.
    case vmStartFailed(reason: String)
    /// The virtual machine stopped because of an error, or an operation on it failed.
    case vmFailed(reason: String)
    /// The guest did not stop within the allowed time.
    case guestStopTimedOut(seconds: Int)

    // MARK: Disk images

    /// A disk image to be created already exists.
    case diskImageExists(path: String)
    /// A disk image to be attached does not exist.
    case diskImageNotFound(path: String)
    /// The volume cannot store sparse files, so a disk image would occupy its full size.
    case sparseFilesUnsupported(path: String)
    /// Creating a disk image failed.
    case diskImageCreationFailed(path: String, reason: String)
    /// Another virtual machine holds the disk image.
    case diskImageInUse(path: String)
    /// One of maw's own files cannot be read or written, such as a distribution's
    /// `distro.json`.
    case fileNotAccessible(path: String, reason: String)

    // MARK: Console and terminal

    /// The console log could not be opened or written.
    case consoleLogFailed(path: String, reason: String)
    /// An interactive session, selected by `option`, needs a terminal, but `stream` is not one.
    case notATerminal(option: String, stream: String)
    /// `--detach-key` could not be parsed or names a key that the session needs.
    case invalidDetachKey(String, reason: String)

    // MARK: Guest agent

    /// The guest agent did not answer before the deadline, or could not be reached.
    case guestAgentUnavailable(reason: String)
    /// The host and the guest agent speak different protocol versions.
    case guestAgentVersionMismatch(host: UInt32, guest: UInt32)
    /// A conversation with the guest agent failed partway through.
    case guestAgentFailed(reason: String)
    /// A session's connection to `distribution` ended before the command's exit status
    /// arrived, and the daemon reported no stop of the machine. The command's output may be
    /// incomplete, and the command may still be running in the guest.
    case sessionConnectionEnded(distribution: String)
    /// The guest agent could not open a session's connection to the host (protocol version 3's
    /// `dialBack`), and reported why.
    case sessionDialBackFailed(reason: String)
    /// The guest agent reported that it opened a session's connection to the host, but no
    /// connection with the session's nonce arrived within `milliseconds`.
    case sessionDialBackMissing(milliseconds: Int)
    /// `limit` sessions are already waiting for their connections from one machine's agent.
    case sessionDialBackBusy(limit: Int)
    /// The command to run in the guest does not exist there. Shells report this as 127.
    case guestCommandNotFound(command: String, reason: String)
    /// The command exists in the guest but could not be started. Shells report this as 126.
    case guestCommandNotStarted(command: String, reason: String)
}

extension MawError: LocalizedError {
    public var errorDescription: String? {
        // A reason from Foundation, such as a URLError's description, ends with a period of
        // its own.
        guard let message, message.hasSuffix("..") else { return message }
        return String(message.dropLast())
    }

    private var message: String? {
        switch self {
        case .invalidDistroName(let name, let reason):
            "'\(name)' is not a valid distribution name: \(reason)."
        case .notImplemented(let feature, let phase):
            "\(feature) is not implemented yet; phase \(phase) adds it."
        case .invalidSize(let text, let reason):
            "'\(text)' is not a valid size: \(reason)."
        case .distributionNotInstalled(let name):
            "No distribution named '\(name)' is installed."
        case .directoryNotShared(let path):
            "\(path) is not shared with Linux: only your home directory is, at /mnt/mac."
        case .directoryNotInShare(let path, let reason):
            "\(path) is not available in Linux: \(reason)."
        case .currentDirectoryUnreadable(let reason):
            "The current directory cannot be read (\(reason)), so a relative --cd path has "
                + "nothing to start from."
        case .noDistributionInstalled:
            "No Linux distribution is installed."
        case .userNotFound(let user, let distribution):
            "There is no user named '\(user)' in \(distribution)."
        case .rootFileSystemCheckFailed(let name, let status, _, let consoleLog):
            "The file system of \(name) "
                + Self.rootFileSystemCheckFinding(e2fsckStatus: status)
                + ". \(name) was not started; its console log, \(consoleLog), has the details."
        case .unknownDistribution(let name):
            "There is no distribution named '\(name)' that maw can install."
        case .distributionAlreadyInstalled(let name):
            "\(name) is already installed."
        case .installationInProgress(let name, let operation):
            "\(name) is being \(operation.participle) by \(operation.command)."
        case .distributionDirectoryExists(let path):
            "\(path) already exists, but it holds no installed distribution: its distro.json is "
                + "missing."
        case .invalidUserName(let name, let reason):
            "'\(name)' cannot be the user name: \(reason)."
        case .invalidPassword(let reason):
            "The password cannot be used: \(reason)."
        case .installNeedsTerminal:
            "maw --install asks for a user name and a password, but standard input is not a "
                + "terminal."
        case .networkUnavailable(let host, let reason):
            "Cannot reach \(host): \(reason)."
        case .downloadFailed(let url, let reason):
            "The download of \(url) failed: \(reason)."
        case .imageSizeMismatch(let path, let expected, let actual):
            "The downloaded image \(path) has \(actual) bytes, but it should have \(expected)."
        case .imageChecksumMismatch(let path, let expected, let actual):
            "The downloaded image \(path) is not the expected file: its SHA-256 is \(actual), "
                + "but it should be \(expected)."
        case .imageMissing(let path):
            "The downloaded image \(path) is missing."
        case .insufficientDiskSpace(let required, let available, let volume, let operation):
            "The \(operation.noun) needs \(ByteSize(bytes: required).approximateDescription) of free "
                + "space on \(volume),\nbut only \(ByteSize(bytes: available).approximateDescription) "
                + "is available."
        case .provisioningFailed(let step, let reason):
            "The installation failed while \(step): \(reason)."
        case .installationCancelled(let name):
            "The installation of \(name) was cancelled."
        case .installationOutcomeUnknown(let name):
            "The installation of \(name) had already ended when maw asked the daemon to cancel "
                + "it, but its result did not reach maw, so it is not known whether \(name) was "
                + "installed."
        case .installationCancellationUnconfirmed(let name):
            "The daemon has not yet confirmed the cancellation of the installation of\n"
                + "\(name). The installation may still be ending."
        case .distributionBusy(let name, let operation):
            "\(name) is being \(operation.participle) by \(operation.command)."
        case .distributionRunning(let name):
            "\(name) is not stopped; only a stopped distribution can be exported."
        case .unregisterDeclined(let name):
            "\(name) was not deleted, because the answer was not yes."
        case .removalFailed(let name, let reason):
            "\(name) could not be removed: \(reason)."
        case .exportFileExists(let path):
            "\(path) already exists.\nmaw --export never replaces a file."
        case .exportToTerminal:
            "maw --export - would write the archive to a terminal."
        case .exportOutputNotWritable:
            "Standard output is not open for writing, so maw --export - cannot use it."
        case .exportFailed(let name, let step, let reason):
            "The export of \(name) failed while \(step):\n\(reason)."
        case .exportOutputClosed(let name):
            "The export of \(name) stopped, because the program that reads the\n"
                + "archive closed its end of the pipe before the archive was complete."
        case .exportCancelled(let name):
            "The export of \(name) was cancelled."
        case .importArchiveNotReadable(let path, let reason):
            "maw --import cannot read \(path): \(reason)."
        case .importFromTerminal:
            "maw --import - would read the archive from a terminal."
        case .importInputNotReadable:
            "Standard input is not open for reading, so maw --import - cannot use it."
        case .importNotATarArchive(let name):
            "The archive for \(name) is not a tar archive."
        case .importNotARootFileSystem(let name, let found):
            "The archive for \(name) holds no root file system at its top level:\n\(found)."
        case .importInitNotSystemd(let name, let reason):
            "\(name) cannot be imported, because its /sbin/init is not systemd:\n\(reason)."
        case .importPathNotResolvable(let name, let path, let reason):
            "\(name) cannot be imported, because a path in the archive\n"
                + "cannot be resolved inside it: \(path)\n\(reason)."
        case .importFailed(let name, let step, let reason):
            "The import of \(name) failed while \(step):\n\(reason)."
        case .importCancelled(let name):
            "The import of \(name) was cancelled."
        case .importOutcomeUnknown(let name):
            "The import of \(name) may have registered it before the cancellation\n"
                + "reached it, and its result did not reach maw."
        case .importStartFailed(let name, _, let reason):
            "\(name) was imported, but its first start failed:\n\(reason)."
        case .daemonNotInstalled(let label):
            "The maw daemon is not installed: launchd has no LaunchAgent named \(label)."
        case .daemonUnreachable(let reason):
            "The maw daemon cannot be reached: \(reason)."
        case .daemonConnectionLost(let request):
            "The maw daemon exited or closed the connection during \(request)."
        case .daemonVersionMismatch(let client, let daemon):
            "The maw daemon speaks interface version \(daemon), but this maw speaks version "
                + "\(client)."
        case .daemonProtocolError(let reason):
            "A message between maw and its daemon could not be read: \(reason)."
        case .clientSignatureRejected(let identifier):
            "This executable is signed as '\(identifier)', which the maw daemon does not accept."
        // The reason starts a line of its own, so that the daemon's own reasons (maw
        // --shutdown, maw --terminate, idle) fit in 80 columns with `maw: ` and a name as long
        // as Ubuntu-24.04. The reason for an unexpected stop comes from the framework.
        case .machineStopped(let machine, let reason):
            "The session ended because the virtual machine \(machine) stopped:\n\(reason)."
        case .launchAgentFailed(let reason):
            "The maw LaunchAgent could not be changed: \(reason)."
        case .launchctlTimedOut(let command, let seconds):
            "\(command) did not finish within \(seconds) seconds and was stopped."
        case .launchAgentNotRemoved(let service, let seconds):
            "launchd had not removed \(service) \(seconds) seconds after launchctl bootout, "
                + "so it could not be loaded again."
        // Each reason starts a line of its own, as `machineStopped`'s does.
        case .stopRefused(let busy, everyDistribution: false) where busy.count == 1:
            "\(busy[0].name) was not stopped:\n\(busy[0].reason)."
        case .stopRefused(let busy, _):
            "No distribution was stopped, because \(busy.count) \(busy.count == 1 ? "is" : "are") "
                + "busy:" + busy.map { "\n\($0.name): \($0.reason)." }.joined()
        case .daemonNotAsked(let command, let reason):
            "\(command) changed nothing: the running daemon could not be asked\n"
                + "whether a distribution is busy:\n\(reason)"
        case .daemonStopUnanswered(let seconds):
            "The maw daemon did not answer within \(seconds) seconds. It may still be\n"
                + "stopping its distributions."
        case .kernelNotFound(let path):
            "The guest kernel files are missing: \(path) does not exist."
        case .virtualizationEntitlementMissing:
            "mawd is not signed with the virtualization entitlement "
                + "(com.apple.security.virtualization), so it cannot create virtual machines."
        case .virtualizationUnavailable(let reason):
            "Virtualization is not available on this Mac: \(reason)"
        case .invalidVMConfiguration(let reason):
            "The virtual machine configuration is invalid: \(reason)"
        case .macShareFolderNotReadable(let path, let deniedByMacOS):
            deniedByMacOS
                ? "macOS does not let mawd read \(path), which macShareFolders names in "
                    + "~/.mawconfig, so the distribution cannot start."
                : "mawd cannot read \(path), which macShareFolders names in ~/.mawconfig: the "
                    + "folder's permissions do not allow it, so the distribution cannot start."
        case .invalidSettings(let file, let problems):
            "\(file) has \(problems.count == 1 ? "an error" : "\(problems.count) errors"), so no "
                + "distribution can start:\n" + problems.map { "  \($0)" }.joined(separator: "\n")
        case .vmStartFailed(let reason):
            "The virtual machine failed to start: \(reason)"
        case .vmFailed(let reason):
            "The virtual machine failed: \(reason)"
        case .guestStopTimedOut(let seconds):
            "The guest did not stop within \(seconds) seconds."
        case .diskImageExists(let path):
            "The disk image \(path) already exists."
        case .diskImageNotFound(let path):
            "The disk image \(path) does not exist."
        case .sparseFilesUnsupported(let path):
            "The volume that contains \(path) does not support sparse files."
        case .diskImageCreationFailed(let path, let reason):
            "Could not create the disk image \(path): \(reason)."
        case .diskImageInUse(let path):
            "The disk image \(path) is in use by another virtual machine."
        case .fileNotAccessible(let path, let reason):
            "The file \(path) cannot be used: \(reason)."
        case .consoleLogFailed(let path, let reason):
            "Could not write the console log \(path): \(reason)."
        case .notATerminal(let option, let stream):
            "\(option) needs a terminal, but \(stream) is not a terminal."
        case .invalidDetachKey(let text, let reason):
            "'\(text)' cannot be the detach key: \(reason)."
        case .guestAgentUnavailable(let reason):
            "The guest agent is not responding: \(reason)."
        case .guestAgentVersionMismatch(let host, let guest):
            "The guest agent speaks protocol version \(guest), but this build of maw speaks "
                + "version \(host)."
        case .guestAgentFailed(let reason):
            "The connection to the guest agent failed: \(reason)."
        // The line breaks keep each line within 80 columns, `maw: ` included, for a name as
        // long as Ubuntu-24.04: the terminal prints these lines as they are.
        case .sessionConnectionEnded(let name):
            "The connection to the session in \(name) ended unexpectedly.\n"
                + "The output may be incomplete, and the command may still be running there."
        case .sessionDialBackFailed(let reason):
            "The guest agent could not connect to maw for the session: \(reason)."
        case .sessionDialBackMissing(let milliseconds):
            "The guest agent reported that it connected to maw for the session, but no "
                + "connection with the session's nonce arrived within \(milliseconds) ms."
        case .sessionDialBackBusy(let limit):
            "\(limit) sessions are already waiting for a connection from this virtual "
                + "machine's agent."
        case .guestCommandNotFound(let command, let reason):
            "\(command): command not found in the guest (\(reason))."
        case .guestCommandNotStarted(let command, let reason):
            "\(command) could not be started in the guest: \(reason)."
        }
    }

    /// What e2fsck's exit status establishes about a file system that failed its check. Only
    /// statuses 4 to 7 say that the file system has errors; 8 and more say only that the check
    /// did not complete.
    private static func rootFileSystemCheckFinding(e2fsckStatus status: Int) -> String {
        switch (RootFileSystemCheck(e2fsckStatus: status).outcome, status) {
        case (.errorsLeftUncorrected, _):
            "could not be repaired automatically: e2fsck found errors that it left uncorrected "
                + "(exit status \(status))"
        case (_, 8...15):
            "could not be checked automatically: e2fsck stopped with an operational error "
                + "(exit status \(status)), as it does, for example, when it cannot open the disk "
                + "or read its superblock"
        default:
            "could not be checked automatically: e2fsck ended with exit status \(status) and "
                + "did not complete the check"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .invalidDistroName:
            "Use 1 to \(DistroName.maximumLength) letters, digits, '.', '-' or '_', "
                + "starting with a letter or digit (for example 'Ubuntu-24.04')."
        case .notImplemented:
            nil
        case .invalidSize:
            "Write a whole number followed by K, M, G, or T, for example 512M or 4G."
        // A catalog name or alias, such as `ubuntu`, may be what the user meant to install. The
        // entry may also be installed already under its catalog name, which maw --list shows.
        case .distributionNotInstalled(let name):
            if let entry = DistroCatalog.builtIn.entry(named: name.rawValue) {
                "Install it with maw --install \(entry.name), or see maw --list."
            } else {
                "maw --list shows the installed distributions."
            }
        case .directoryNotShared:
            "Give a directory under your home directory, or a Linux path, such as --cd /tmp "
                + "or --cd '~'."
        case .directoryNotInShare:
            "Give a directory that the share holds, or a Linux path, such as --cd '~'; or change "
                + "the setting and run maw --terminate on the distribution."
        case .currentDirectoryUnreadable:
            "Change to an existing directory, or give an absolute path."
        case .noDistributionInstalled:
            "Install Ubuntu with maw --install."
        case .userNotFound:
            "Check the name. In a distribution, sudo adduser creates a user. For\n"
                + "maw --import, -u must name a user in the archive's /etc/passwd."
        case .rootFileSystemCheckFailed(let name, _, let diskImage, _):
            "maw keeps the disk image \(diskImage) and has not written to it; only e2fsck -p "
                + "may have repaired parts of it before it stopped. Copy the image to a safe "
                + "place before you try any repair by hand. maw has no command to repair a "
                + "file system yet; a later phase adds one. If you do not need the "
                + "distribution's files, maw --unregister \(name) removes it, after which "
                + "maw --install can install it again."
        case .unknownDistribution:
            "maw --list --online shows the distributions that can be installed."
        case .distributionAlreadyInstalled(let name):
            "Use it with maw -d \(name), or remove it with\nmaw --unregister \(name)."
        case .installationInProgress(_, let operation):
            "Wait for the other \(operation.noun) to finish."
        case .distributionDirectoryExists:
            "maw leaves the directory as it is, because it may hold a distribution's disk.img. "
                + "Move it elsewhere, or delete it if you no longer need what it holds, then run "
                + "maw --install again. Or install under another name with --name."
        case .invalidUserName:
            "Choose another name: 1 to \(UserName.maximumLength) lowercase letters, digits, '-' or "
                + "'_', starting with a letter, and not one the distribution already uses, for "
                + "example 'ayse'."
        case .invalidPassword:
            "Type the same non-empty password twice. With --user, give it as the first\n"
                + "line of standard input."
        case .installNeedsTerminal:
            "Run it in a terminal, or give the user with --user <name> and the password as the "
                + "first line of standard input."
        case .networkUnavailable:
            "Check the Mac's internet connection and run maw --install again; the download "
                + "resumes where it stopped."
        case .downloadFailed:
            "Run maw --install again; the download resumes where it stopped."
        case .imageSizeMismatch, .imageChecksumMismatch:
            "The file was removed. Run maw --install again to download it again; if this "
                + "happens again, the download is being altered on its way to this Mac."
        case .imageMissing:
            "Run maw --install again to download it again."
        case .insufficientDiskSpace(_, _, _, let operation):
            "Free up space on the volume, then run \(operation.command) again."
        case .provisioningFailed:
            "Nothing was installed. The installation's console log in ~/Library/Logs/maw has "
                + "details."
        case .installationCancelled:
            "Nothing was installed. Run maw --install to start again; an interrupted\n"
                + "download resumes where it stopped."
        case .installationOutcomeUnknown(let name):
            "maw --list shows whether \(name) was installed. If it was not, run\n"
                + "maw --install again."
        case .installationCancellationUnconfirmed(let name):
            "Wait a moment, then run maw --list. It lists \(name) if the installation\n"
                + "finished after all."
        case .distributionBusy(_, let operation):
            "Wait until \(operation.command) has finished, then run the command again."
        case .distributionRunning(let name):
            "Stop it with maw --terminate \(name), which ends its sessions and\n"
                + "waits for its stop, then run maw --export again."
        case .unregisterDeclined:
            nil
        case .removalFailed(let name, _):
            "Nothing was deleted, and \(name) is still installed. Check the\n"
                + "permissions of ~/Library/Application Support/maw/distros."
        case .exportFileExists:
            "Choose another file name, or move the existing file away first."
        case .exportToTerminal, .exportOutputNotWritable:
            "Redirect standard output to a file or a pipe, or give a file name instead of -."
        case .exportFailed(let name, _, _):
            "The export's console log, ~/Library/Logs/maw/export/\(name).log,\n"
                + "may have details."
        case .exportOutputClosed:
            "Run maw --export again with a reader that reads the whole archive."
        case .exportCancelled:
            "Run maw --export again to start over."
        case .importArchiveNotReadable:
            "Check the file's name and permissions, or give the archive on standard input\n"
                + "with - in place of the file name."
        case .importFromTerminal, .importInputNotReadable:
            "Redirect standard input from a file or a pipe, or give a file name instead of -."
        case .importNotATarArchive:
            "Nothing was installed. maw --import reads tar archives, uncompressed or\n"
                + "compressed with gzip, bzip2, xz, or lzip, as maw --export and wsl --export\n"
                + "write them."
        case .importNotARootFileSystem:
            "Nothing was installed. maw --import needs etc/passwd and usr/ at the archive's\n"
                + "top level, as maw --export and wsl --export write them."
        case .importInitNotSystemd:
            "Nothing was installed. maw starts every distribution with systemd."
        case .importPathNotResolvable:
            "Nothing was installed. Repair the links on that path in the distribution\n"
                + "that the archive comes from, then export it and import it again."
        case .importFailed(let name, _, _):
            "Nothing was installed. The import's console log,\n"
                + "~/Library/Logs/maw/install/\(name).log, may have details."
        case .importCancelled:
            "Nothing was installed. Run maw --import again to start over."
        case .importOutcomeUnknown(let name):
            "maw --list shows whether \(name) was imported: it lists \(name)\n"
                + "once the import has registered it."
        // The console log comes first, because maw --unregister deletes it.
        case .importStartFailed(let name, let consoleLog, _):
            "Its console log shows why:\n\(consoleLog)\n"
                + "To delete \(name) and that log: maw --unregister \(name)"
        case .daemonNotInstalled:
            "Register the daemon with mawd install."
        case .daemonUnreachable, .daemonConnectionLost, .daemonProtocolError:
            "The daemon's log, ~/Library/Logs/maw/mawd.log, may say why."
        case .daemonVersionMismatch(let client, let daemon) where client < daemon:
            "This maw is older than the running daemon. Use the maw of the build that\n"
                + "installed the daemon."
        case .daemonVersionMismatch:
            "Run mawd install --force from this build, so that launchd runs its daemon.\n"
                + "It stops every distribution, even a busy one; README.md's update\n"
                + "procedure stops them first."
        case .clientSignatureRejected:
            "Build and sign with scripts/sign-dev.sh; a plain swift build replaces the signature."
        case .machineStopped(let machine, let reason) where reason == Self.unregisterReason:
            "\(machine) was deleted; maw --list shows the installed distributions."
        case .machineStopped:
            "Run the command again to start a new virtual machine."
        case .launchAgentFailed:
            nil
        case .launchctlTimedOut:
            "launchd did not answer in time. Run the command again; if it still does not "
                + "finish, log out and back in, which restarts your launchd session."
        case .stopRefused(let busy, _):
            "Run the command again when that has finished, or add --force to stop "
                + (busy.count == 1 ? "it" : "them") + "\nanyway. A forced stop can interrupt a "
                + "package operation and leave packages\nhalf-installed; sudo dpkg --configure -a "
                + "finishes them."
        case .daemonNotAsked(let command, _):
            "Stop every distribution with maw --shutdown, with the maw of the build that\n"
                + "installed the running daemon, then run \(command) --force. Without\n"
                + "that build, \(command) --force stops every distribution, even a busy one."
        case .daemonStopUnanswered:
            "Nothing was replaced or removed. The daemon's log, ~/Library/Logs/maw/mawd.log,\n"
                + "says what it stops; run the command again later, or add --force."
        case .launchAgentNotRemoved(let service, _):
            "Wait until launchctl print \(service) reports that it cannot find the service, "
                + "then run mawd install again. If the daemon does not exit, find it with "
                + "pgrep -fl 'mawd serve' and end it with kill."
        case .kernelNotFound:
            "Install the guest kernel and initramfs with scripts/fetch-guest.sh."
        case .virtualizationEntitlementMissing:
            "Build and sign with scripts/sign-dev.sh, then run it again. For the daemon, run "
                + "mawd install after signing, so that launchd starts the signed build."
        case .virtualizationUnavailable:
            "Run maw on an Apple silicon Mac directly; nested virtualization is not supported."
        case .invalidVMConfiguration, .vmStartFailed, .vmFailed:
            "The console log may contain details."
        case .macShareFolderNotReadable(_, let deniedByMacOS):
            deniedByMacOS
                ? "Allow mawd for the folder in System Settings > Privacy & Security > Files & "
                    + "Folders, or remove the folder from macShareFolders."
                : "Give yourself read access to the folder, or remove it from macShareFolders."
        case .invalidSettings(let file, _):
            "Fix \(file) as each line says, then run the command again. README.md, \"Settings\", "
                + "lists every setting with its values."
        case .guestStopTimedOut:
            "Increase --timeout, or check the console log for what the guest was doing."
        case .diskImageExists:
            "Choose another path, or remove the existing file first."
        case .diskImageNotFound:
            "Pass --create-disk <size> to create it as a sparse image."
        case .sparseFilesUnsupported:
            "Create the disk image on an APFS volume."
        case .diskImageCreationFailed:
            nil
        case .diskImageInUse:
            "A virtual machine of a daemon that stopped may still be exiting; run the command "
                + "again in a moment. Otherwise another process runs it."
        case .fileNotAccessible:
            "Check the file's permissions and the free space on its volume. A damaged "
                + "distro.json can be restored from a backup."
        case .consoleLogFailed:
            "Check that ~/Library/Logs/maw is writable."
        case .notATerminal(let option, _):
            "Run the command from a terminal, or omit \(option)."
        case .invalidDetachKey:
            "Use a control key such as ^Q or ^], or none. The ~. escape always works."
        case .guestAgentUnavailable:
            "Check the console log. Guest files from before the agent existed have no agent; "
                + "update them with scripts/fetch-guest.sh."
        case .guestAgentVersionMismatch:
            "The guest files come from another build of maw. Install guest files built from "
                + "the same commit: fetch them with scripts/fetch-guest.sh, or rebuild them as "
                + "Guest/README.md describes. The script fetches main's files; for a build of "
                + "another branch, pass the branch's name: scripts/fetch-guest.sh <branch>."
        case .guestAgentFailed:
            "The console log may contain details."
        case .sessionConnectionEnded(let name):
            "If the command is still running, find its process ID with\n"
                + "maw -d \(name) -e ps -ef and end it with maw -d \(name) -e kill <ID>.\n"
                + "maw --terminate \(name) also ends it, and every other session there."
        case .sessionDialBackFailed:
            "Run the command again. If it fails again, restart the virtual machines with "
                + "maw --shutdown; the console log in ~/Library/Logs/maw has the agent's "
                + "warning."
        case .sessionDialBackMissing:
            "Run the command again. If it fails again, restart the virtual machines with "
                + "maw --shutdown; the virtual machine's console log in ~/Library/Logs/maw "
                + "lists the connections that were refused."
        case .sessionDialBackBusy:
            "Wait for other sessions to start, then run the command again."
        case .guestCommandNotFound:
            "Check the command's name, or give its full path."
        case .guestCommandNotStarted:
            nil
        }
    }
}

extension MawError: CustomStringConvertible {
    public var description: String {
        errorDescription ?? String(describing: self)
    }
}
