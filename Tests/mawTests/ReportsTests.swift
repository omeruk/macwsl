import Foundation
import MawCore
import MawProtocol
import MawXPC
import Testing

@testable import maw

@Suite struct ReportsTests {
    static let daemon = DaemonInfo(version: "0.1.0", processID: 4242, interfaceVersion: 1)

    @Test func showsTheDaemonAndItsMachines() {
        let status = DaemonStatus(
            daemon: Self.daemon, uptimeMilliseconds: 125_000, canRunVirtualMachines: true,
            machines: [
                MachineStatus(
                    machine: .initramfs, state: .running, uptimeMilliseconds: 121_400,
                    cpuCount: 4, memoryBytes: 2 << 30, sessionCount: 2),
                MachineStatus(
                    machine: .distribution(try! DistroName("Ubuntu-24.04")), state: .running,
                    uptimeMilliseconds: 5_000, cpuCount: 8, memoryBytes: 8 << 30, sessionCount: 1,
                    share: MacShareState(mode: .readOnly)),
            ])
        #expect(
            Reports.status(status) == """
                mawd 0.1.0, process 4242, running for 2m 05s

                  NAME          STATE    UPTIME  CPUS  MEMORY  SESSIONS  SHARE
                  initramfs     Running  2m 01s  4     2G      2         -
                  Ubuntu-24.04  Running  5s      8     8G      1         read-only

                """)
    }

    /// A running distribution in which dpkg reported unfinished packages
    /// (docs/decisions/0031-stopping-a-busy-guest.md); nothing without any.
    @Test func warnsOfUnfinishedPackages() throws {
        func status(_ packages: PackageAudit?) throws -> String {
            Reports.status(
                DaemonStatus(
                    daemon: Self.daemon, uptimeMilliseconds: 125_000, canRunVirtualMachines: true,
                    machines: [
                        MachineStatus(
                            machine: .distribution(try DistroName("Ubuntu-24.04")),
                            state: .running, uptimeMilliseconds: 5_000, cpuCount: 8,
                            memoryBytes: 8 << 30, sessionCount: 1, unfinishedPackages: packages)
                    ]))
        }
        #expect(
            try status(PackageAudit(packages: ["systemd", "libc6:arm64"])).contains(
                """
                running for 2m 05s
                warning: When Ubuntu-24.04 started, dpkg reported unfinished packages: \
                libc6:arm64, systemd. To finish them, run in it: sudo dpkg --configure -a

                """))
        let many = PackageAudit(packages: (1...67).map { "package-\(100 + $0)" })
        #expect(
            try status(many).contains(
                "unfinished packages: package-101, package-102, package-103, package-104, "
                    + "package-105, and 62 more. To finish"))
        #expect(try !status(nil).contains("dpkg"))
    }

    /// The Rosetta line, right after the daemon's (docs/decisions/0028-rosetta.md, decision 7).
    @Test func showsRosettasLine() {
        var status = DaemonStatus(
            daemon: Self.daemon, uptimeMilliseconds: 125_000, canRunVirtualMachines: true,
            machines: [],
            rosetta: RosettaStatus(
                availability: .installed, translationIsPartOfMacOS: true, shareFailures: []))
        #expect(
            Reports.status(status) == """
                mawd 0.1.0, process 4242, running for 2m 05s
                Rosetta: installed.

                No virtual machine is running.

                """)
        status.rosetta = RosettaStatus(
            availability: .notInstalled, translationIsPartOfMacOS: false, shareFailures: [])
        #expect(Reports.status(status).contains("run softwareupdate --install-rosetta"))
        status.rosetta = nil
        #expect(!Reports.status(status).contains("Rosetta"))
    }

    /// The lines about ~/.mawconfig, after the daemon's (docs/decisions/0029-settings.md,
    /// decision 4); none when the file has nothing to report.
    @Test func showsTheSettingsErrorsWarningsAndOlderMachines() throws {
        var status = DaemonStatus(
            daemon: Self.daemon, uptimeMilliseconds: 125_000, canRunVirtualMachines: true,
            machines: [], settings: SettingsStatus(file: "~/.mawconfig"))
        #expect(!Reports.status(status).contains("mawconfig"))
        status.settings = SettingsStatus(
            file: "~/.mawconfig", warnings: ["~/.mawconfig:3: a warning."],
            errors: ["~/.mawconfig:2: an error."],
            olderSettings: [try DistroName("Ubuntu-24.04")])
        #expect(
            Reports.status(status) == """
                mawd 0.1.0, process 4242, running for 2m 05s
                error: ~/.mawconfig has an error, so no distribution can start until it is fixed:
                  ~/.mawconfig:2: an error.
                warning: ~/.mawconfig has lines that maw ignores:
                  ~/.mawconfig:3: a warning.
                Ubuntu-24.04 runs with earlier settings than ~/.mawconfig holds now; maw --terminate Ubuntu-24.04 applies them at its next start.

                No virtual machine is running.

                """)
        status.settings?.errors.append("~/.mawconfig:4: another error.")
        #expect(
            Reports.status(status).contains(
                "error: ~/.mawconfig has 2 errors, so no distribution can start until they are "
                    + "fixed:\n"))
    }

    /// Whether the switches hold, in `maw --status` and under `maw --list --verbose`
    /// (docs/decisions/0029-settings.md, decision 12).
    @Test func saysWhetherTheSwitchesHold() throws {
        let file = "~/.mawconfig"
        #expect(
            Reports.switches(.doNotHold, file: file)
                == "The switches do not hold: with macShare = readWrite, any running distribution "
                + "can change ~/.mawconfig and each distro.json through /mnt/mac. Set macShare to "
                + "readOnly or off, and turn Mac programs off (interop = false), for them to hold.")
        #expect(
            Reports.switches(.holdFromNextStart([try DistroName("Ubuntu-24.04")]), file: file)
                == "The switches hold from each machine's next start: Ubuntu-24.04 can still "
                + "change ~/.mawconfig and each distro.json through /mnt/mac; maw --terminate "
                + "applies the current share.")
        #expect(
            Reports.switches(.interopOn([try DistroName("Ubuntu-24.04")]), file: file)
                == "The switches do not hold: Mac programs are on for Ubuntu-24.04, and a Mac "
                + "program runs as you and can change ~/.mawconfig and each distro.json without "
                + "the share. Set interop = false, or maw --manage <name> --set-interop false, for "
                + "macShare = readOnly or off to make them hold.")
        let risky: [RiskyFolder] = [
            .init(folder: "Library", holds: "~/Library/LaunchAgents"),
            .init(folder: "macwsl", holds: "the folder of mawd"),
        ]
        #expect(
            Reports.switches(.notGuaranteed(risky: risky), file: file).hasSuffix(
                "shell startup files. The shared Library holds ~/Library/LaunchAgents. The shared "
                    + "macwsl holds the folder of mawd."))
        var status = DaemonStatus(
            daemon: Self.daemon, uptimeMilliseconds: 1_000, canRunVirtualMachines: true,
            machines: [], settings: SettingsStatus(file: file, switches: .hold))
        #expect(
            Reports.status(status).contains(
                "\nThe switches hold: no distribution can change ~/.mawconfig and each distro.json, "
                    + "as macShare is readOnly or off and Mac programs are off for every "
                    + "distribution.\n"))
        status.settings?.switches = nil
        #expect(!Reports.status(status).contains("switches"))
        let list = DistributionList(
            distributions: [
                DistributionEntry(name: try DistroName("Ubuntu-24.04"), state: .stopped)
            ],
            defaultDistribution: nil, switches: .doNotHold)
        let verbose = try Reports.installed(list, ListOptions(verbose: true))
        #expect(
            verbose.hasSuffix(
                "\n\nThe switches do not hold, as macShare = readWrite; see maw --status.\n"))
        #expect(try !Reports.installed(list, ListOptions()).contains("switches"))
    }

    @Test func showsAStartingMachineWithoutUptime() {
        let status = DaemonStatus(
            daemon: Self.daemon, uptimeMilliseconds: 900, canRunVirtualMachines: true,
            machines: [
                MachineStatus(
                    machine: .initramfs, state: .starting, uptimeMilliseconds: nil,
                    cpuCount: 4, memoryBytes: 2 << 30, sessionCount: 0)
            ])
        #expect(
            Reports.status(status).contains(
                "  initramfs  Starting  -       4     2G      0         -\n"))
    }

    @Test func saysWhenNoMachineRuns() {
        let status = DaemonStatus(
            daemon: Self.daemon, uptimeMilliseconds: 3_000, canRunVirtualMachines: true,
            machines: [])
        #expect(
            Reports.status(status) == """
                mawd 0.1.0, process 4242, running for 3s

                No virtual machine is running.

                """)
    }

    @Test func warnsAboutAMissingEntitlement() {
        let status = DaemonStatus(
            daemon: Self.daemon, uptimeMilliseconds: 0, canRunVirtualMachines: false,
            machines: [])
        let text = Reports.status(status)
        #expect(text.contains("warning: mawd is not signed with the virtualization entitlement"))
        #expect(text.contains("scripts/sign-dev.sh"))
    }

    @Test func saysThatTheDaemonDoesNotRun() {
        #expect(
            Reports.daemonNotRunning
                == "The maw daemon is not running. It starts when a command needs a virtual machine.\n"
        )
    }

    @Test func formatsDurations() {
        #expect(Reports.duration(milliseconds: 0) == "0s")
        #expect(Reports.duration(milliseconds: 59_999) == "59s")
        #expect(Reports.duration(milliseconds: 60_000) == "1m 00s")
        #expect(Reports.duration(milliseconds: 3_599_000) == "59m 59s")
        #expect(Reports.duration(milliseconds: 3_720_000) == "1h 02m")
    }

    @Test func reportsEveryVersion() throws {
        let manifest = try JSONDecoder().decode(
            GuestFiles.Manifest.self,
            from: Data(
                #"{"guestVersion":"7a9b162","gitCommit":"7a9b1624c9541234","kernel":{"release":"6.18.57-maw"}}"#
                    .utf8))
        #expect(
            Reports.version(daemon: .running(Self.daemon), guest: .installed(manifest)) == """
                maw \(MawVersion.current)
                mawd 0.1.0 (process 4242, interface version 1)
                guest 7a9b162, kernel 6.18.57-maw, commit 7a9b1624c954

                """)
    }

    @Test func reportsWhatIsMissing() {
        #expect(
            Reports.version(daemon: .notRunning, guest: .missing) == """
                maw \(MawVersion.current)
                mawd: not running
                guest: not installed (run scripts/fetch-guest.sh)

                """)
        #expect(
            Reports.version(daemon: .notInstalled, guest: .unreadable).contains(
                "mawd: not installed (run mawd install)\nguest: manifest.json could not be read\n"))
    }
}

@Suite struct OnlineListTests {
    @Test func listsTheCatalogWithTheRecommendedEntryMarked() {
        #expect(
            Reports.online(DistroCatalog.builtIn) == """
                The distributions that maw --install can install. * marks the one it installs \
                when no name is given.

                    NAME          ALSO    DESCRIPTION       DOWNLOAD
                  * Ubuntu-24.04  Ubuntu  Ubuntu 24.04 LTS  388.3 MB

                """)
    }
}

@Suite struct InstallProgressTextTests {
    let text = InstallProgressText(
        name: try! DistroName("Ubuntu-24.04"), displayName: "Ubuntu 24.04 LTS")

    @Test func padsEveryLabelToTheSameWidth() {
        #expect(text.padded(.verify) == "Verifying the image" + String(repeating: " ", count: 14))
        #expect(Set(InstallStep.allCases.map { text.padded($0).count }) == [33])
    }

    @Test func describesTheDownload() {
        let progress = DownloadProgress(
            receivedBytes: 134_200_000, totalBytes: 388_300_496, bytesPerSecond: 5_400_000,
            resumedFromBytes: 0)
        #expect(
            InstallProgressText.downloading(progress)
                == "134.2 MB of 388.3 MB, 5.4 MB/s, 47 s left")
        var resumed = progress
        resumed.resumedFromBytes = 100_000_000
        #expect(InstallProgressText.downloading(resumed).hasSuffix(" (resumed at 100 MB)"))
        var done = progress
        done.receivedBytes = done.totalBytes
        #expect(
            InstallProgressText.downloaded(done, milliseconds: 69_000)
                == "388.3 MB in 1 min 9 s (5.6 MB/s)")
        done.resumedFromBytes = 42_800_000
        #expect(
            InstallProgressText.downloaded(done, milliseconds: 69_000)
                == "388.3 MB in 1 min 9 s (5 MB/s), resumed at 42.8 MB")
    }

    @Test(arguments: [
        (UInt64(0), "0.0 s"), (349, "0.3 s"), (5_460, "5.5 s"), (59_940, "59.9 s"),
        (69_000, "1 min 9 s"), (120_000, "2 min"), (725_000, "12 min"),
    ])
    func formatsDurations(_ milliseconds: UInt64, _ expected: String) {
        #expect(InstallProgressText.duration(milliseconds: milliseconds) == expected)
    }
}
