/// Rosetta for x86_64 Linux programs (docs/decisions/0028-rosetta.md): the names that the host
/// and the guest agree on, the kernel command line that tells the guest whether it has the
/// share, and the messages for a distribution without it.
public enum Rosetta {
    /// The virtiofs tag of Rosetta's share.
    public static let tag = "maw-rosetta"
    /// Where the initramfs mounts the share, on the distribution's `/run`.
    public static let mountPoint = "/run/maw/rosetta"
    /// The `binfmt_misc` interpreter: Rosetta itself, in the share.
    public static let interpreter = "\(mountPoint)/rosetta"
    /// The interpreter of the entry written when Rosetta is missing: the agent's binary under
    /// this name.
    public static let missingInterpreter = "/run/maw/rosetta-missing"
    /// The command that installs Rosetta on macOS 14 to 26, which maw names and never runs.
    public static let installCommand = "softwareupdate --install-rosetta"

    /// `maw.rosetta=<tag>`: the machine has the share.
    public static let kernelArgument = "maw.rosetta"
    /// `maw.rosetta-missing=<reason>`: the machine has no share, and why.
    public static let missingKernelArgument = "maw.rosetta-missing"
    /// `maw.distro=<name>`: the distribution's name, for the messages.
    public static let distributionKernelArgument = "maw.distro"

    /// What `VZLinuxRosettaDirectoryShare.availability` answers.
    public enum Availability: String, Codable, Sendable, Equatable {
        case installed
        case notInstalled
        case notSupported
    }

    /// Why a distribution's machine has no share.
    public enum MissingReason: String, Sendable, Equatable, CaseIterable {
        /// Not installed, on macOS 14 to 26, where the owner may install it.
        case notInstalledCommand = "not-installed-command"
        /// Not installed, on macOS 27 and later, where there is nothing to install.
        case notInstalled = "not-installed"
        case notSupported = "not-supported"
        /// The machine could not start with the share and was started without it.
        case shareFailed = "share-failed"
        /// The guest's own finding: the command line names the share, but its mount failed.
        /// The daemon never sends it.
        case mountFailed = "mount-failed"

        /// The reason for an availability that is not `installed`.
        public static func notAvailable(
            _ availability: Availability, translationIsPartOfMacOS: Bool
        ) -> MissingReason? {
            switch availability {
            case .installed: nil
            case .notInstalled: translationIsPartOfMacOS ? .notInstalled : .notInstalledCommand
            case .notSupported: .notSupported
            }
        }
    }

    /// What the daemon tells a distribution's machine.
    public enum Arguments: Sendable, Equatable {
        case shareAttached
        case missing(MissingReason)

        /// The kernel command line arguments for the distribution `name`.
        public func commandLine(distribution name: DistroName) -> String {
            let first =
                switch self {
                case .shareAttached: "\(Rosetta.kernelArgument)=\(Rosetta.tag)"
                case .missing(let reason): "\(Rosetta.missingKernelArgument)=\(reason.rawValue)"
                }
            return "\(first) \(Rosetta.distributionKernelArgument)=\(name.rawValue)"
        }
    }

    /// What a kernel command line (`/proc/cmdline`) says about Rosetta.
    public struct CommandLine: Sendable, Equatable {
        /// The tag of `maw.rosetta`, or `nil`.
        public var shareTag: String?
        /// The reason of `maw.rosetta-missing`, or `nil` if it is absent or unknown.
        public var missing: MissingReason?
        /// The distribution of `maw.distro`, or `nil` if it is absent or not a valid name.
        public var distribution: String?

        public init(_ commandLine: String) {
            for word in commandLine.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            {
                if let value = Self.value(of: Rosetta.kernelArgument, in: word) {
                    shareTag = value
                } else if let value = Self.value(of: Rosetta.missingKernelArgument, in: word) {
                    missing = MissingReason(rawValue: value)
                } else if let value = Self.value(of: Rosetta.distributionKernelArgument, in: word) {
                    distribution = (try? DistroName(value))?.rawValue
                }
            }
        }

        /// Why the stub runs: the reason on the command line, or a failed mount when the
        /// command line names the share; `nil` when it says nothing about Rosetta.
        public var stubReason: MissingReason? {
            if let missing { return missing }
            return shareTag == nil ? nil : .mountFailed
        }

        private static func value(of key: String, in word: Substring) -> String? {
            let prefix = "\(key)="
            guard word.hasPrefix(prefix) else { return nil }
            return String(word.dropFirst(prefix.count))
        }
    }

    /// The line that the stub writes on standard error in place of an x86_64 program.
    public static func stubMessage(_ reason: MissingReason?, distribution: String?) -> String {
        let name = distribution ?? "<distribution>"
        let restart = "then run maw --terminate \(name) on the Mac"
        let cause: String
        switch reason {
        case .notInstalledCommand:
            cause =
                "Rosetta is not installed on the Mac, and maw does not install it. To install it,"
                + " run \(installCommand) on the Mac, which asks for an administrator's password;"
                + " \(restart)."
        case .notInstalled:
            cause =
                "Rosetta is not available on the Mac, and maw does not install it. When it is"
                + " available, \(restart)."
        case .notSupported:
            cause = "Rosetta is not supported on this Mac."
        case .shareFailed:
            cause =
                "the Mac could not give Rosetta to this distribution when it started; see"
                + " ~/\(MawPaths.logsDirectoryPath)/mawd.log on the Mac, \(restart)."
        case .mountFailed:
            let log = MawPaths.consoleLogFileName(forMachineNamed: name)
            cause =
                "Rosetta's share could not be mounted in this distribution; see its console log,"
                + " ~/\(MawPaths.logsDirectoryPath)/\(log) on the Mac, \(restart)."
        case nil:
            cause = "Rosetta is not available in this distribution."
        }
        return "maw: this x86_64 program needs Rosetta: \(cause)"
    }

    /// The line of `maw --status`.
    public static func statusLine(
        availability: Availability, translationIsPartOfMacOS: Bool, shareFailures: [String]
    ) -> String {
        switch availability {
        case .installed where shareFailures.isEmpty:
            return "Rosetta: installed."
        case .installed:
            let names = shareFailures.joined(separator: ", ")
            return
                "Rosetta: installed, but it could not be given to \(names) at the last start;"
                + " x86_64 programs fail there until the next start (maw --terminate <name>)."
                + " See ~/\(MawPaths.logsDirectoryPath)/mawd.log."
        case .notInstalled where translationIsPartOfMacOS:
            return
                "Rosetta: not available, so x86_64 Linux programs cannot run. maw does not install"
                + " it. Running distributions use it from their next start"
                + " (maw --terminate <name>)."
        case .notInstalled:
            return
                "Rosetta: not installed, so x86_64 Linux programs cannot run. maw does not install"
                + " it. To install it, run \(installCommand), which asks for an administrator's"
                + " password; running distributions use it from their next start"
                + " (maw --terminate <name>)."
        case .notSupported:
            return "Rosetta: not supported on this Mac; x86_64 Linux programs cannot run."
        }
    }
}
