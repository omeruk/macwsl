import MawCore

/// `mawpath`, which translates paths between the Mac and the distribution, as `wslpath` does
/// between Windows and WSL. It is the agent's binary under another name: `/usr/local/bin/mawpath`
/// links to `/run/maw/maw-agent` (`MawPathLink`).
///
/// ```
/// mawpath [-u] <path>   a Mac path's place under /mnt/mac (the default)
/// mawpath -m <path>     the Mac path of a path under /mnt/mac
/// mawpath -a ...        an absolute result for a relative path
/// ```
///
/// The translation is textual (`MacPath`); the path need not exist. The Mac home directory
/// comes from the kernel command line (`MacShare.home(fromCommandLine:)`), which the daemon
/// writes.
public enum MawPathCommand {
    public static let name = "mawpath"

    public static let usage = """
        usage: mawpath [-u | -m] [-a] <path>

        Translates a path between the Mac and Linux, as wslpath does between Windows and WSL.
        The Mac's home directory is /mnt/mac in Linux.

          -u   Mac to Linux, the default: /Users/you/Projects becomes /mnt/mac/Projects.
          -m   Linux to Mac: /mnt/mac/Projects becomes /Users/you/Projects.
          -a   Print an absolute path. A relative path is resolved against the current
               directory first; without -a, a relative path gives a relative result.
          -h, --help
               Print this help.

        The path need not exist. A path that the other side cannot see, outside the Mac's
        home directory or outside /mnt/mac, is an error.
        """

    /// What `mawpath` prints and its exit status.
    public struct Outcome: Equatable, Sendable {
        public var status: Int32
        public var output: String
        public var error: String
    }

    /// Runs `mawpath` with `arguments`, its arguments after its name. `commandLine` is the
    /// kernel command line, or `nil` if it cannot be read; `currentDirectory` is the working
    /// directory, or `nil` if it cannot be read. `sharedFolders` lists `/mnt/mac`, whose entries
    /// are the shared folders' names under `macShare = folders`.
    public static func run(
        _ arguments: [String], commandLine: () -> String?, currentDirectory: () -> String?,
        sharedFolders: (() -> [String])? = nil
    ) -> Outcome {
        let sharedFolders = sharedFolders ?? { directoryEntries(MacShare.linuxPath) }
        var toMac = false
        var toLinux = false
        var absolute = false
        var operands: [String] = []
        var optionsEnded = false
        for argument in arguments {
            if optionsEnded || !argument.hasPrefix("-") || argument == "-" {
                operands.append(argument)
                continue
            }
            switch argument {
            case "--":
                optionsEnded = true
            case "-h", "--help":
                return Outcome(status: 0, output: usage + "\n", error: "")
            default:
                for flag in argument.dropFirst() {
                    switch flag {
                    case "u": toLinux = true
                    case "m": toMac = true
                    case "a": absolute = true
                    case "w":
                        return failure("-w is not offered: the Mac has no Windows paths", 64)
                    default:
                        return failure("unknown option -\(flag)\n\(usage)", 64)
                    }
                }
            }
        }
        guard !(toMac && toLinux) else { return failure("-u and -m exclude each other", 64) }
        guard operands.count == 1, let path = operands.first, !path.isEmpty else {
            return failure("expected one path\n\(usage)", 64)
        }
        let line = commandLine()
        let mode = line.map(MacShare.mode(fromCommandLine:)) ?? .readWrite
        guard mode != .off else {
            return failure(
                "the Mac share is off in this machine (macShare = off in ~/.mawconfig on the"
                    + " Mac), so Linux has no Mac paths", 1)
        }
        guard let home = line.flatMap(MacShare.home(fromCommandLine:)),
            let paths = MacPath(home: home)
        else {
            return failure(
                "the Mac's home directory is not known in this machine: the kernel command"
                    + " line carries no valid \(MacShare.homeKernelArgument)", 1)
        }

        var source = path
        if !path.hasPrefix("/") {
            guard absolute else {
                return Outcome(status: 0, output: MacPath.normalized(path) + "\n", error: "")
            }
            guard let directory = currentDirectory() else {
                return failure("the current directory cannot be read", 1)
            }
            // A relative path names a place in the current directory, which is Linux's. For
            // -u, the result is that place; for -m, its Mac path.
            source = MacPath.absolute(path, in: directory)
            if !toMac {
                return Outcome(status: 0, output: source + "\n", error: "")
            }
        }
        if toMac {
            guard let translated = paths.macPath(forLinux: source) else {
                return failure(
                    "\(source) is not under \(MacShare.linuxPath), so the Mac cannot see it", 1)
            }
            if mode == .folders, !isShared(MacPath.normalized(source), sharedFolders()) {
                return failure(notInAFolder(source), 1)
            }
            return Outcome(status: 0, output: translated + "\n", error: "")
        }
        guard let translated = paths.linuxPath(forMac: source) else {
            return failure(
                "\(source) is not under the Mac's home directory, \(paths.home), so Linux"
                    + " cannot see it", 1)
        }
        if mode == .folders, !isShared(translated, sharedFolders()) {
            return failure(notInAFolder(source), 1)
        }
        return Outcome(status: 0, output: translated + "\n", error: "")
    }

    /// Whether `linuxPath`, normalized, lies in one of `folders` under `/mnt/mac`.
    static func isShared(_ linuxPath: String, _ folders: [String]) -> Bool {
        guard linuxPath.hasPrefix(MacShare.linuxPath + "/") else { return false }
        let rest = linuxPath.dropFirst(MacShare.linuxPath.count + 1)
        return rest.split(separator: "/").first.map { folders.contains(String($0)) } ?? false
    }

    static func notInAFolder(_ path: String) -> String {
        "\(path) is not in a folder that the Mac shares; macShareFolders in ~/.mawconfig on the"
            + " Mac names those that are"
    }

    private static func failure(_ message: String, _ status: Int32) -> Outcome {
        Outcome(status: status, output: "", error: "mawpath: \(message)\n")
    }
}

/// What the agent's binary does, from its name and arguments.
public enum AgentCommand: Equatable, Sendable {
    /// The launcher's name, linked as `/usr/local/bin/mac`.
    public static let macName = "mac"
    /// The interpreter's name, linked as `/run/maw/mac-exec` (`BinfmtEntry.macInterpreter`).
    public static let macInterpreterName = "mac-exec"
    /// The agent's own name: `/sbin/maw-agent` in the initramfs, `/run/maw/maw-agent` in a
    /// distribution. Only this name serves or runs a subcommand.
    public static let agentName = "maw-agent"
    /// The name that `runuser -l` gives the login-shell helper, as a login shell's.
    public static let loginShellName = "-maw-agent"
    /// The clipboard's and the opener's names, linked under `/usr/local/bin`
    /// (docs/decisions/0026-clipboard-and-open.md, decision 1).
    public static let copyName = "pbcopy"
    public static let pasteName = "pbpaste"
    public static let openName = "xdg-open"
    public static let browserName = "x-www-browser"
    /// The name of the interpreter of the entry that stands in for Rosetta's
    /// (docs/decisions/0028-rosetta.md, decision 5), linked under `/run/maw` by the initramfs.
    public static let rosettaMissingName = "rosetta-missing"
    /// Every name that the agent links under `/usr/local/bin`, after `mawpath`.
    public static let linkedNames = [macName, copyName, pasteName, openName, browserName]

    case serve
    case selfTest
    case mountMacShare(root: String, tag: String)
    /// `mount-rosetta-share <root> <tag>`: mounts Rosetta's share at `<root>/run/maw/rosetta`,
    /// from the initramfs (`RosettaShareMount`).
    case mountRosettaShare(root: String, tag: String)
    /// The binary was started as `rosetta-missing`, in place of an x86_64 program, because
    /// Rosetta is missing: it names the cause and exits with status 126.
    case rosettaMissing
    /// `prepare-boot <root>`: applies `/etc/maw.conf` and the swap file, and writes the runtime
    /// files of the boot, from the initramfs (`BootPreparation`).
    case prepareBoot(root: String)
    /// `release-sessions`, from `maw-session-hold.service` (`SessionHold`).
    case releaseSessions
    /// `boot-command`: becomes `[boot] command` of `/etc/maw.conf`, from
    /// `maw-boot-command.service`.
    case bootCommand
    /// `network-dns`: writes the drop-ins that turn off DHCP and router-advertised DNS for
    /// every `.network` file (`NetworkDNS`), from the boot's unit before systemd-networkd.
    case networkDNS
    /// `login-shell <operands>`, as `runuser -l`'s shell helper (`LoginShellHelper`).
    case loginShell([String])
    /// The binary was started as `mawpath`, by a link of that name.
    case mawpath([String])
    /// The binary was started as `mac` or as `mac-exec`, the `binfmt_misc` interpreter of
    /// Mach-O files (`MacClient`).
    case mac(MacClient.Mode)
    /// `binfmt-entries <directory> [<root>]`: writes maw's `binfmt_misc` entries there, from the
    /// initramfs before systemd starts (`BinfmtEntry`). With `<root>`, also Rosetta's entry, or
    /// the one that stands in for it, from the kernel command line and whether Rosetta's
    /// interpreter is mounted under `<root>`.
    case binfmtEntries(directory: String, root: String?)
    case version
    case usage(status: Int32)

    /// `argv` is the whole argument vector. The binary is `mawpath` when the last path
    /// component of `argv[0]` is exactly `mawpath`; a login shell's name, such as
    /// `-maw-agent`, which `runuser -l` gives the helper, never is.
    ///
    /// The server and the subcommands answer to the agent's own name only, `maw-agent`, and
    /// the subcommands also to `-maw-agent`; any other name gets the usage message, so that a
    /// link of a name that this build does not know, made by another build, never starts a
    /// second server (docs/decisions/0026-clipboard-and-open.md, decision 1).
    public init(argv: [String]) {
        let name = argv.first.flatMap { $0.split(separator: "/").last.map(String.init) } ?? ""
        let arguments = Array(argv.dropFirst())
        if name == MawPathCommand.name {
            self = .mawpath(arguments)
            return
        }
        if name == Self.macName {
            self = .mac(.launcher)
            return
        }
        if name == Self.macInterpreterName {
            self = .mac(.binfmt)
            return
        }
        if name == Self.rosettaMissingName {
            self = .rosettaMissing
            return
        }
        switch name {
        case Self.copyName:
            self = .mac(.copy)
            return
        case Self.pasteName:
            self = .mac(.paste)
            return
        case Self.openName, Self.browserName:
            self = .mac(.open)
            return
        default:
            break
        }
        guard name == Self.agentName || name == Self.loginShellName else {
            self = .usage(status: 64)
            return
        }
        switch arguments.first {
        case nil: self = name == Self.agentName ? .serve : .usage(status: 64)
        case "--version": self = .version
        case "self-test": self = .selfTest
        case "mount-mac-share":
            let operands = arguments.dropFirst()
            self =
                operands.count == 2
                ? .mountMacShare(root: operands.first!, tag: operands.last!) : .usage(status: 64)
        case "mount-rosetta-share":
            let operands = arguments.dropFirst()
            self =
                operands.count == 2
                ? .mountRosettaShare(root: operands.first!, tag: operands.last!)
                : .usage(status: 64)
        case "prepare-boot":
            self = arguments.count == 2 ? .prepareBoot(root: arguments[1]) : .usage(status: 64)
        case "release-sessions":
            self = arguments.count == 1 ? .releaseSessions : .usage(status: 64)
        case "boot-command":
            self = arguments.count == 1 ? .bootCommand : .usage(status: 64)
        case "network-dns":
            self = arguments.count == 1 ? .networkDNS : .usage(status: 64)
        case "binfmt-entries":
            switch arguments.count {
            case 2: self = .binfmtEntries(directory: arguments[1], root: nil)
            case 3: self = .binfmtEntries(directory: arguments[1], root: arguments[2])
            default: self = .usage(status: 64)
            }
        case LoginShellHelper.subcommand:
            self = .loginShell(Array(arguments.dropFirst()))
        default:
            self = .usage(status: 64)
        }
    }
}
