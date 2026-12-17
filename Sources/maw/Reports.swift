import Foundation
import MawCore
import MawProtocol
import MawXPC

/// The text of `maw --status` and `maw --version`. Pure functions, so that the tests can
/// check the output without a daemon.
enum Reports {
    /// `maw --status` with a running daemon, in the style of `maw --list --verbose`:
    ///
    /// ```
    /// mawd 0.1.0, process 4242, running for 2m 05s
    /// Rosetta: installed.
    ///
    ///   NAME        STATE      UPTIME    CPUS  MEMORY  SESSIONS
    ///   initramfs   Running    2m 01s    4     2G      2
    /// ```
    static func status(_ status: DaemonStatus) -> String {
        var lines = [
            "mawd \(status.daemon.version), process \(status.daemon.processID), running for "
                + duration(milliseconds: status.uptimeMilliseconds)
        ]
        if !status.canRunVirtualMachines {
            lines.append(
                "warning: mawd is not signed with the virtualization entitlement, so it cannot "
                    + "start virtual machines. Run scripts/sign-dev.sh, then mawd install.")
        }
        // docs/decisions/0028-rosetta.md, decision 7.
        if let rosetta = status.rosetta {
            lines.append(rosetta.line)
        }
        // docs/decisions/0029-settings.md, decision 4.
        if let settings = status.settings {
            lines += Self.settings(settings)
        }
        // docs/decisions/0031-stopping-a-busy-guest.md.
        for machine in status.machines {
            guard let packages = machine.unfinishedPackages, packages.count > 0 else { continue }
            lines.append(
                "warning: When \(machine.machine.name) started, dpkg reported unfinished packages: "
                    + "\(packages.summary). To finish them, run in it: \(PackageAudit.remedy)")
        }
        lines.append("")
        if status.machines.isEmpty {
            lines.append("No virtual machine is running.")
        } else {
            let rows =
                [["NAME", "STATE", "UPTIME", "CPUS", "MEMORY", "SESSIONS", "SHARE"]]
                + status.machines.map { machine in
                    [
                        machine.machine.name,
                        machine.state.rawValue.capitalized,
                        machine.uptimeMilliseconds.map(duration(milliseconds:)) ?? "-",
                        String(machine.cpuCount),
                        ByteSize(bytes: machine.memoryBytes).description,
                        String(machine.sessionCount),
                        machine.share.map { Self.shareName($0.mode) } ?? "-",
                    ]
                }
            lines += table(rows).map { "  " + $0 }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The lines of `maw --status` about `~/.mawconfig`: its errors, its warnings, and the
    /// running distributions that started with other settings; nothing when all is well.
    static func settings(_ settings: SettingsStatus) -> [String] {
        var lines: [String] = []
        if !settings.errors.isEmpty {
            // The same count as the error that a refused start prints (MawError.invalidSettings).
            let count = settings.errors.count
            lines.append(
                "error: \(settings.file) has \(count == 1 ? "an error" : "\(count) errors"), so no "
                    + "distribution can start until \(count == 1 ? "it is" : "they are") fixed:")
            lines += settings.errors.map { "  " + $0 }
        }
        if !settings.warnings.isEmpty {
            lines.append("warning: \(settings.file) has lines that maw ignores:")
            lines += settings.warnings.map { "  " + $0 }
        }
        for name in settings.olderSettings {
            lines.append(
                "\(name) runs with earlier settings than \(settings.file) holds now; "
                    + "maw --terminate \(name) applies them at its next start.")
        }
        if let switches = settings.switches {
            lines.append(Self.switches(switches, file: settings.file))
        }
        return lines
    }

    /// The share's name in the SHARE column.
    static func shareName(_ mode: MacShare.Mode) -> String {
        switch mode {
        case .readWrite: "read-write"
        case .readOnly: "read-only"
        case .off: "off"
        case .folders: "folders"
        }
    }

    /// Whether the switches hold against the distributions (docs/decisions/0029-settings.md,
    /// decision 12), in `maw --status`.
    static func switches(_ switches: SwitchesState, file: String) -> String {
        let names = "\(file) and each distro.json"
        switch switches {
        case .hold:
            return "The switches hold: no distribution can change \(names), as macShare is "
                + "readOnly or off and Mac programs are off for every distribution."
        case .holdFromNextStart(let running):
            let list = running.map(\.rawValue).joined(separator: ", ")
            return "The switches hold from each machine's next start: \(list) can still change "
                + "\(names) through /mnt/mac; maw --terminate applies the current share."
        case .interopOn(let distributions):
            let list = distributions.map(\.rawValue).joined(separator: ", ")
            return "The switches do not hold: Mac programs are on for \(list), and a Mac program "
                + "runs as you and can change \(names) without the share. Set interop = false, or "
                + "maw --manage <name> --set-interop false, for macShare = readOnly or off to "
                + "make them hold."
        case .doNotHold:
            return "The switches do not hold: with macShare = readWrite, any running "
                + "distribution can change \(names) through /mnt/mac. Set macShare to readOnly "
                + "or off, and turn Mac programs off (interop = false), for them to hold."
        case .notGuaranteed(let risky):
            let named = risky.map { " The shared \($0.folder) holds \($0.holds)." }.joined()
            return "maw cannot guarantee the switches with macShare = folders: no shared folder "
                + "may hold ~/Library/LaunchAgents, the folder of mawd, or shell startup files."
                + named
        }
    }

    /// The line under `maw --list --verbose` about the switches.
    static func switchesNote(_ switches: SwitchesState) -> String {
        switch switches {
        case .hold: "The switches hold: macShare is readOnly or off, and Mac programs are off."
        case .holdFromNextStart: "The switches hold from each machine's next start."
        case .interopOn: "The switches do not hold while Mac programs are on; see maw --status."
        case .doNotHold: "The switches do not hold, as macShare = readWrite; see maw --status."
        case .notGuaranteed: "maw cannot guarantee the switches, as macShare = folders."
        }
    }

    /// `maw --list --online`:
    ///
    /// ```
    /// The distributions that maw --install can install. * marks the one it installs when no
    /// name is given.
    ///
    ///     NAME          ALSO      DESCRIPTION        DOWNLOAD
    ///   * Ubuntu-24.04  Ubuntu    Ubuntu 24.04 LTS   388.3 MB
    /// ```
    static func online(_ catalog: DistroCatalog) -> String {
        let rows =
            [["  NAME", "ALSO", "DESCRIPTION", "DOWNLOAD"]]
            + catalog.entries.map { entry in
                [
                    (entry.name == catalog.recommended ? "* " : "  ") + entry.name.rawValue,
                    entry.aliases.isEmpty
                        ? "-" : entry.aliases.map(\.rawValue).joined(separator: ", "),
                    entry.displayName,
                    ByteSize(bytes: entry.image.size).approximateDescription,
                ]
            }
        let lines =
            [
                "The distributions that maw --install can install. * marks the one it installs "
                    + "when no name is given.",
                "",
            ] + table(rows).map { "  " + $0 }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `maw --list` in each form that `options` selects:
    ///
    /// ```
    /// The installed distributions. * marks the default, which maw opens without -d.
    ///
    ///     NAME           STATE     INTEROP  ROSETTA
    ///   * Ubuntu-24.04   Running   on       on
    ///     maw-test-work  Stopped   off      off
    /// ```
    ///
    /// `STATE`, `INTEROP`, and `ROSETTA` appear with `verbose`: the switches in effect from the
    /// next start, the distribution's own or `~/.mawconfig`'s. `running` keeps the distributions whose machine is not
    /// stopped, and says so in one line when there is none. `quiet` prints the names only, one
    /// per line, and nothing when there is none.
    ///
    /// - Throws: `noDistributionInstalled` when nothing is installed, unless `quiet` is set.
    static func installed(_ list: DistributionList, _ options: ListOptions) throws(MawError)
        -> String
    {
        if list.distributions.isEmpty && !options.quiet {
            throw .noDistributionInstalled
        }
        let shown =
            options.running
            ? list.distributions.filter { $0.state != .stopped } : list.distributions
        if options.quiet {
            return shown.map { $0.name.rawValue + "\n" }.joined()
        }
        if shown.isEmpty {
            return noDistributionRunning
        }
        let header = [
            options.verbose ? ["  NAME", "STATE", "INTEROP", "ROSETTA"] : ["  NAME"]
        ]
        let rows = shown.map { entry in
            let name = (entry.name == list.defaultDistribution ? "* " : "  ") + entry.name.rawValue
            return options.verbose
                ? [
                    name, entry.state.rawValue.capitalized,
                    Self.switchState(entry.interop, .interop, in: entry),
                    Self.switchState(entry.rosetta, .rosetta, in: entry),
                ] : [name]
        }
        let lines =
            [
                "The \(options.running ? "running" : "installed") distributions. * marks the "
                    + "default, which maw opens without -d.",
                "",
            ] + table(header + rows).map { "  " + $0 }
        let note = list.invalidSettings.map { file in
            [
                "",
                "\(file) is not valid, so no distribution can start; maw --status says why.",
                "INTEROP and ROSETTA show the defaults, or a distribution's own switch.",
            ]
        }
        let switches = list.switches.map { ["", Self.switchesNote($0)] }
        // What /etc/maw.conf turned off without a column of its own (decision record 0030).
        let others = shown.compactMap { entry -> String? in
            let off = (entry.offInGuest ?? []).compactMap { feature in
                switch feature {
                case .automount: MacShare.linuxPath
                case .browser: "BROWSER"
                case .interop, .rosetta: nil
                }
            }
            return off.isEmpty
                ? nil
                : "\(entry.name): its /etc/maw.conf turns off \(off.joined(separator: " and "))."
        }
        return
            (lines
            + (options.verbose
                ? (note ?? []) + (others.isEmpty ? [] : [""] + others) + (switches ?? []) : []))
            .joined(separator: "\n") + "\n"
    }

    /// A switch's column: the Mac's switch, and whether the running distribution's own
    /// `/etc/maw.conf` turned the feature off all the same.
    private static func switchState(
        _ isOn: Bool, _ feature: GuestFeature, in entry: DistributionEntry
    ) -> String {
        guard isOn else { return "off" }
        return entry.offInGuest?.contains(feature) == true ? "on (off in /etc/maw.conf)" : "on"
    }

    /// `maw --list --running` when every installed distribution is stopped.
    static let noDistributionRunning = "No distribution is running.\n"

    /// `maw --status` when the daemon does not run.
    static let daemonNotRunning =
        "The maw daemon is not running. It starts when a command needs a virtual machine.\n"

    /// What `--version` reports about the daemon.
    enum DaemonVersion: Equatable {
        case running(DaemonInfo)
        case notRunning
        case notInstalled
        case unreachable(MawError)
    }

    /// What `--version` reports about the guest files.
    enum GuestVersion: Equatable {
        case installed(GuestFiles.Manifest)
        case unreadable
        case missing
    }

    /// `maw --version`:
    ///
    /// ```
    /// maw 0.1.0
    /// mawd 0.1.0 (process 4242, interface version 1)
    /// guest 2026.10.21, kernel 6.18.57-maw, commit c1abd31a2b3c
    /// ```
    static func version(daemon: DaemonVersion, guest: GuestVersion) -> String {
        var lines = ["maw \(MawVersion.current)"]
        switch daemon {
        case .running(let info):
            lines.append(
                "mawd \(info.version) (process \(info.processID), interface version "
                    + "\(info.interfaceVersion))")
        case .notRunning:
            lines.append("mawd: not running")
        case .notInstalled:
            lines.append("mawd: not installed (run mawd install)")
        case .unreachable(let error):
            lines.append("mawd: \(error.description)")
        }
        switch guest {
        case .installed(let manifest):
            lines.append(
                "guest \(manifest.guestVersion), kernel \(manifest.kernel.release), "
                    + "commit \(manifest.gitCommit.prefix(12))")
        case .unreadable:
            lines.append("guest: manifest.json could not be read")
        case .missing:
            lines.append("guest: not installed (run scripts/fetch-guest.sh)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `45s`, `2m 05s`, or `1h 02m`.
    static func duration(milliseconds: UInt64) -> String {
        let seconds = milliseconds / 1000
        if seconds < 60 {
            return "\(seconds)s"
        }
        if seconds < 3600 {
            return "\(seconds / 60)m " + twoDigits(seconds % 60) + "s"
        }
        return "\(seconds / 3600)h " + twoDigits(seconds / 60 % 60) + "m"
    }

    private static func twoDigits(_ value: UInt64) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }

    /// Left-aligned columns separated by at least two spaces.
    static func table(_ rows: [[String]]) -> [String] {
        let widths = rows.reduce(into: [Int]()) { widths, row in
            for (index, cell) in row.enumerated() {
                if index < widths.count {
                    widths[index] = max(widths[index], cell.count)
                } else {
                    widths.append(cell.count)
                }
            }
        }
        return rows.map { row in
            row.enumerated().map { index, cell in
                index == row.count - 1
                    ? cell : cell.padding(toLength: widths[index] + 2, withPad: " ", startingAt: 0)
            }.joined()
        }
    }
}
