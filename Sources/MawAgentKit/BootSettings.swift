import MawCore
import MawProtocol

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// The settings of `/etc/maw.conf` that a start applies
/// (docs/decisions/0030-guest-settings-and-lifecycle.md). `prepare-boot` reads the file once and
/// records them at `path`; the later steps of the boot and the agent read only the record, so
/// that an edit applies from the next start, also when the agent restarts.
public struct BootSettings: Codable, Equatable, Sendable {
    /// The features that the file turns off.
    public var off: Set<GuestFeature> = []
    /// `[boot] command`, or `nil`.
    public var bootCommand: String?
    /// Whether the swap file of `maw.swap` is in use.
    public var swapActive = false

    public init() {}

    /// Where the record is, under the root file system.
    public static let path = "/run/maw/guest-settings"
    /// The most problems that the console shows.
    static let problemLimit = 20

    /// The settings of the file's `text`, and a line for each problem with it. A feature whose
    /// value is not `true` or `false` stays as the Mac set it.
    static func parse(_ text: String) -> (BootSettings, problems: [String]) {
        var result = BootSettings()
        var problems: [String] = []
        let sections = ["user", "automount", "interop", "boot"]
        var ignoresSection = false
        for line in MawConf.lines(of: text) {
            func report(_ problem: String) {
                problems.append("/etc/maw.conf:\(line.number): \(problem)")
            }
            switch line.content {
            case .section(let name):
                ignoresSection = !sections.contains(name)
                if ignoresSection {
                    report("maw has no section [\(shown(name))]; its lines are ignored.")
                }
            case .other:
                if !ignoresSection {
                    report("the line is not a setting of the form key = value; it is ignored.")
                }
            case .setting(let key, let value):
                if ignoresSection || key == "user.default" { continue }
                if key == "boot.command" {
                    result.bootCommand = value.isEmpty ? nil : value
                    continue
                }
                let parts = key.split(
                    separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
                let (section, name) = (String(parts[0]), shown(String(parts[1])))
                guard let feature = GuestFeature.allCases.first(where: { $0.key == key }) else {
                    report(
                        section.isEmpty
                            ? "\"\(name)\" is not under a section; it is ignored."
                            : "maw has no setting \"\(name)\" in [\(section)]; it is ignored. "
                                + "Remove the line, or see README.md, \"Settings\".")
                    continue
                }
                switch value.lowercased() {
                case "true": result.off.remove(feature)
                case "false": result.off.insert(feature)
                default:
                    result.off.remove(feature)
                    report(
                        "\"\(shown(value))\" is not a value of [\(section)] \(name). Use true or "
                            + "false. Until then, the Mac's setting applies.")
                }
            }
        }
        if problems.count > problemLimit {
            let more = problems.count - problemLimit
            problems = problems.prefix(problemLimit) + ["/etc/maw.conf: \(more) more problems."]
        }
        return (result, problems)
    }

    /// The settings of `/etc/maw.conf` in the root file system `root`, resolved inside it; the
    /// defaults, with a line, when the file cannot be read.
    static func read(inRoot root: Int32) -> (BootSettings, problems: [String]) {
        switch InRootFile.contents(
            of: "/etc/maw.conf", inRoot: root, limit: MacShareMount.fileLimit)
        {
        case .success(let text): return parse(text)
        case .failure(.missing): return (BootSettings(), [])
        case .failure(let failure):
            return (
                BootSettings(),
                ["/etc/maw.conf \(failure.description); the Mac's settings apply."]
            )
        }
    }

    /// The record of the running boot under `root`; the defaults without one, as on the
    /// initramfs machine.
    public static func recorded(under root: String = "") -> BootSettings {
        readBytes(root + path, limit: 8 << 20).flatMap {
            try? JSONDecoder().decode(BootSettings.self, from: Data($0))
        } ?? BootSettings()
    }

    private static func shown(_ text: String) -> String { MacShareMount.printable(text) }
}

/// `maw-agent prepare-boot <root>`, which `/init` runs first for a distribution, when `/run` is
/// mounted and holds nothing of the distribution's: it applies `/etc/maw.conf` and the swap
/// file, records the settings, and writes the runtime files that systemd reads.
public enum BootPreparation {
    /// The file that `maw-session-hold.service` makes once systemd-binfmt has finished
    /// (`SessionHold`).
    public static let releasePath = "/run/maw/sessions-released"
    static let documentation =
        "Documentation=https://github.com/omeruk/macwsl/blob/main/docs/distributions.md"

    /// Ordered after systemd-binfmt alone, which systemd also counts as done when the unit
    /// failed, was skipped, or is masked; nothing waits for this unit but sessions.
    static let holdUnit = """
        [Unit]
        Description=maw: let sessions start once binfmt_misc is set up
        \(documentation)
        DefaultDependencies=no
        After=systemd-binfmt.service

        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=/run/maw/maw-agent release-sessions

        """

    /// `[boot] command`. With `Type=exec`, the boot is finished while a command in the foreground
    /// still runs; `RemainAfterExit` keeps the processes that it leaves in the background.
    static let commandUnit = """
        [Unit]
        Description=maw: [boot] command of /etc/maw.conf
        \(documentation)
        DefaultDependencies=no
        Requires=sysinit.target
        After=basic.target
        Conflicts=shutdown.target
        Before=shutdown.target

        [Service]
        Type=exec
        RemainAfterExit=yes
        ExecStart=/run/maw/maw-agent boot-command

        """

    /// The files for `configuration`, by their paths under the root.
    static func files(_ configuration: BootSettings) -> [(path: String, contents: String)] {
        let comment = "# Written by maw at every boot. docs/distributions.md\n"
        let units = "/run/systemd/system"
        var files = [("\(units)/maw-session-hold.service", holdUnit)]
        if configuration.bootCommand != nil {
            files.append(("\(units)/maw-boot-command.service", commandUnit))
        }
        if configuration.swapActive {
            // Otherwise systemd turns swap off while programs still use it, which can take
            // longer than a stop may, or more memory than there is. systemd-shutdown turns it
            // off once it has ended every process.
            files.append(
                (
                    "\(units)/var-lib-maw-swap.swap.d/10-maw-swap.conf",
                    comment + "[Unit]\nDefaultDependencies=no\n"
                ))
        }
        if !configuration.off.contains(.browser) {
            let setting = "BROWSER=\(SessionPlanner.browser)"
            // Services of the system manager, and those of each user's
            // (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 7). The names sort
            // before the distribution's own files in the same directories of /etc, which win.
            files += [
                (
                    "/run/systemd/system.conf.d/10-maw-browser.conf",
                    comment + "[Manager]\nDefaultEnvironment=\(setting)\n"
                ),
                ("/run/environment.d/10-maw-browser.conf", comment + setting + "\n"),
            ]
        }
        return files
    }

    /// The links that make systemd start the units.
    static func links(_ configuration: BootSettings) -> [(path: String, target: String)] {
        let units = "/run/systemd/system"
        return [
            (
                "\(units)/sysinit.target.wants/maw-session-hold.service",
                "../maw-session-hold.service"
            )
        ]
            + (configuration.bootCommand == nil
                ? []
                : [
                    (
                        "\(units)/multi-user.target.wants/maw-boot-command.service",
                        "../maw-boot-command.service"
                    )
                ])
    }

    /// Prepares the boot of the system at `root`, and returns the lines for the console and
    /// whether everything was written.
    public static func run(root: String, commandLine: String) -> (written: Bool, lines: [String]) {
        run(root: root, commandLine: commandLine, system: .live)
    }

    static func run(root: String, commandLine: String, system: SwapFile.System)
        -> (written: Bool, lines: [String])
    {
        let prefix = "maw-initramfs: "
        let descriptor = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            return (false, ["\(prefix)\(root) cannot be opened (\(MacShareMount.describe(errno)))"])
        }
        let directory = OwnedDescriptor(descriptor)
        defer { directory.close() }
        var (configuration, lines) = BootSettings.read(inRoot: directory.rawValue)
        let swap = SwapFile.apply(
            inRoot: directory.rawValue,
            mebibytes: BootArgument.swap.value(in: commandLine).flatMap { UInt64($0) } ?? 0,
            system: system)
        configuration.swapActive = swap.active
        lines += swap.line.map { [$0] } ?? []

        var written = true
        func write(_ contents: Data, to path: String, mode: mode_t) {
            let error = create(root + path, contents, mode: mode)
            guard error != 0 else { return }
            written = false
            lines.append("\(path) cannot be written (\(MacShareMount.describe(error)))")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        if let record = try? encoder.encode(configuration) {
            write(record, to: BootSettings.path, mode: 0o600)
        }
        for file in files(configuration) {
            write(Data(file.contents.utf8), to: file.path, mode: 0o644)
        }
        for link in links(configuration) {
            makeParent(of: root + link.path)
            if symlink(link.target, root + link.path) != 0 {
                let error = errno
                written = false
                lines.append("\(link.path) cannot be linked (\(MacShareMount.describe(error)))")
            }
        }
        return (written, lines.map { prefix + $0 })
    }

    /// Creates `path`, which must not exist, and returns 0 or an errno value.
    static func create(_ path: String, _ contents: Data, mode: mode_t) -> Int32 {
        makeParent(of: path)
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard descriptor >= 0 else { return errno }
        defer { close(descriptor) }
        do throws(SystemError) {
            try writeAll(Array(contents), to: descriptor)
            return 0
        } catch {
            return error.code
        }
    }

    private static func makeParent(of path: String) {
        var made = ""
        for component in path.split(separator: "/").dropLast() {
            made += "/" + component
            mkdir(made, 0o755)
        }
    }

    /// `maw-agent release-sessions`, from `maw-session-hold.service`.
    public static func releaseSessions(path: String = releasePath) -> Bool {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        if descriptor >= 0 { close(descriptor) }
        return descriptor >= 0
    }
}
