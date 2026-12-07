import Foundation
import MawCore
import MawVirtualization
import Testing

@testable import MawDaemonKit

/// Which machines get the share of the home directory (docs/decisions/0021-mac-share.md): every
/// distribution's machine, and never the provisioning machine, which runs programs of a root
/// file system that may come from outside maw.
@Suite struct MachineConfigurationTests {
    static let home = URL(filePath: "/Users/ayse", directoryHint: .isDirectory)

    static let metadata = DistroMetadata(
        name: try! DistroName("Ubuntu-24.04"), catalogEntry: try! DistroName("Ubuntu-24.04"),
        release: "24.04.5", imageSHA256: String(repeating: "a", count: 64),
        createdAt: Date(timeIntervalSince1970: 0), defaultUser: "ayse", diskSize: 1 << 30,
        macAddress: "02:00:00:00:00:01")

    static let base = VMConfiguration(
        kernelURL: URL(filePath: "/k/Image"), initramfsURL: URL(filePath: "/k/initramfs.cpio.gz"),
        consoleLogURL: URL(filePath: "/logs/Ubuntu-24.04.log"))

    @Test func sharesTheHomeDirectoryWithADistribution() {
        let configuration = VirtualMachineHandle.distributionConfiguration(
            Self.base, disk: URL(filePath: "/d/disk.img"), metadata: Self.metadata,
            macHome: Self.home, now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(configuration.directoryShares == [.init(url: Self.home, tag: "maw-mac")])
        #expect(configuration.directoryShares.first?.isReadOnly == false)
        #expect(
            configuration.commandLine
                == "console=hvc0 maw.root=/dev/vda maw.clock=1800000000 maw.share=maw-mac"
                + " maw.home=/Users/ayse")
    }

    /// The home directory's path reaches `mawpath` intact, spaces and non-ASCII letters
    /// included, and one too long for the kernel command line is left out.
    @Test func putsTheHomeDirectoryOnTheCommandLineForMawpath() throws {
        let home = URL(filePath: "/Users/Ayşe Öz/", directoryHint: .isDirectory)
        let configuration = VirtualMachineHandle.distributionConfiguration(
            Self.base, disk: URL(filePath: "/d/disk.img"), metadata: Self.metadata,
            macHome: home, now: Date(timeIntervalSince1970: 1_800_000_000))
        // URL gives the name decomposed (NFD), as the file system stores it.
        #expect(configuration.commandLine.contains(" maw.home=/Users/Ays%CC%A7e%20O%CC%88z"))
        let decoded = try #require(MacShare.home(fromCommandLine: configuration.commandLine))
        #expect(Array(decoded.utf8) == Array(VirtualMachineHandle.displayPath(home).utf8))
        let long = URL(
            filePath: "/" + String(repeating: "ü", count: 200), directoryHint: .isDirectory)
        let without = VirtualMachineHandle.distributionConfiguration(
            Self.base, disk: URL(filePath: "/d/disk.img"), metadata: Self.metadata,
            macHome: long, now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(!without.commandLine.contains("maw.home"))
        #expect(without.commandLine.hasSuffix("maw.share=maw-mac"))
    }

    /// Without settings, every CPU, half the memory, and `F_FULLFSYNC`, as before phase 12; with
    /// them, their values (docs/decisions/0029-settings.md).
    @Test func takesTheResourcesAndTheDiskSynchronizationFromTheSettings() {
        let disk = URL(filePath: "/d/disk.img")
        let defaults = VirtualMachineHandle.distributionConfiguration(
            Self.base, disk: disk, metadata: Self.metadata, macHome: nil)
        let resources = VMConfiguration.distributionResources()
        #expect(defaults.cpuCount == resources.cpuCount)
        #expect(defaults.memorySize == resources.memorySize)
        #expect(defaults.disks == [.init(url: disk, synchronization: .full)])
        var settings = MawSettings()
        settings.processors = 3
        settings.memory = .mebibytes(1536)
        settings.diskSync = .fsync
        let set = VirtualMachineHandle.distributionConfiguration(
            Self.base, disk: disk, metadata: Self.metadata, macHome: nil, settings: settings)
        #expect(set.cpuCount == 3)
        #expect(set.memorySize == .mebibytes(1536))
        #expect(set.disks == [.init(url: disk, synchronization: .fsync)])
    }

    /// The distribution's switch wins over the settings' `rosetta`; without a switch, the
    /// settings decide.
    @Test func switchesRosettaOffByTheDistributionOrTheSettings() {
        let platform: any RosettaPlatform = NotInstalledRosettaPlatform(
            base: SystemRosettaPlatform())
        var on = MawSettings()
        on.rosetta = true
        var off = MawSettings()
        off.rosetta = false
        var metadata = Self.metadata
        let choose = { (metadata: DistroMetadata, settings: MawSettings) in
            VirtualMachineHandle.rosettaPlatform(platform, metadata: metadata, settings: settings)
                != nil
        }
        #expect(choose(metadata, on) && !choose(metadata, off))
        metadata.rosetta = true
        #expect(choose(metadata, off))
        metadata.rosetta = false
        #expect(!choose(metadata, on))
        #expect(
            VirtualMachineHandle.rosettaPlatform(nil, metadata: Self.metadata, settings: on) == nil)
    }

    @Test func refusesAStartWhileTheSettingsHaveErrorsAndLogsWarnings() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "maw-settings-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "settings")
        let reader = SettingsReader(file: file, displayName: "~/.mawconfig")
        let lines = LogLines()
        let machine = MachineID.distribution(Self.metadata.name)
        #expect(try VirtualMachineHandle.readSettings(nil, for: machine, log: lines.log) == nil)
        #expect(
            try VirtualMachineHandle.readSettings(reader, for: machine, log: lines.log)
                == SettingsFile())
        try Data("[maw]\nnetworkingMode = mirrored\nprocessors = 0\n".utf8).write(to: file)
        #expect(
            throws: MawError.invalidSettings(
                file: "~/.mawconfig",
                problems: [
                    "~/.mawconfig:3: \"0\" is not a value of processors. Use a whole number from 1 "
                        + "to \(SettingsHost.current.maximumProcessors)."
                ])
        ) {
            try VirtualMachineHandle.readSettings(reader, for: machine, log: lines.log)
        }
        #expect(lines.all.contains { $0.contains("maw has no setting \"networkingMode\"") })
        #expect(lines.all.contains { $0.contains("not started: ~/.mawconfig:3:") })
    }

    /// A distribution that is not installed is reported as such, also while the settings have
    /// errors; the settings are recorded with the distribution's own switches.
    @Test func checksTheDistributionBeforeTheSettingsAndRecordsItsSwitches() throws {
        let distros = try TemporaryStore()
        let file = distros.home.appending(path: "settings")
        let reader = SettingsReader(file: file, displayName: "~/.mawconfig")
        let log = LogLines().log
        let gone = try DistroName("Gone")
        try Data("[maw]\nprocessors = 0\n".utf8).write(to: file)
        #expect(throws: MawError.distributionNotInstalled(gone)) {
            try VirtualMachineHandle.startInputs(
                gone, store: distros.store, settings: reader, log: log)
        }

        try distros.install("Alpha")
        let alpha = try DistroName("Alpha")
        try distros.store.set(.rosetta, false, for: alpha)
        try Data("[maw]\ninterop = false\nprocessors = 1\n".utf8).write(to: file)
        let (metadata, started) = try VirtualMachineHandle.startInputs(
            alpha, store: distros.store, settings: reader, log: log)
        #expect(metadata.name == alpha)
        #expect(started?.settings.interop == false)
        #expect(started?.settings.rosetta == false)
        #expect(started?.settings.processors == 1)
    }

    /// `mawd serve --without-mac-share`, for the measurements: no device and no argument.
    @Test func leavesTheShareOutWhenAskedTo() {
        let configuration = VirtualMachineHandle.distributionConfiguration(
            Self.base, disk: URL(filePath: "/d/disk.img"), metadata: Self.metadata,
            macHome: nil, now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(configuration.directoryShares.isEmpty)
        #expect(configuration.commandLine == "console=hvc0 maw.root=/dev/vda maw.clock=1800000000")
    }

    /// The snapshot shows the home directory without a trailing slash, so that the app
    /// shortens it to `~`.
    @Test func showsTheSharedDirectoryWithoutATrailingSlash() {
        #expect(VirtualMachineHandle.displayPath(Self.home) == "/Users/ayse")
        #expect(VirtualMachineHandle.displayPath(URL(filePath: "/Users/ayse")) == "/Users/ayse")
        #expect(VirtualMachineHandle.displayPath(URL(filePath: "/")) == "/")
    }

    @Test func neverSharesAnythingWithTheProvisioningMachine() throws {
        let kernel = FileManager.default.temporaryDirectory.appending(
            path: "maw-kernel-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: kernel, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: kernel) }
        for file in ["Image", "initramfs.cpio.gz", "manifest.json"] {
            try Data().write(to: kernel.appending(path: file))
        }
        let configuration = VirtualProvisioningMachine.configuration(
            guest: try GuestFiles(directory: kernel), consoleLog: URL(filePath: "/logs/i.log"),
            disk: URL(filePath: "/d/disk.img"), now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(configuration.directoryShares.isEmpty)
        #expect(!configuration.commandLine.contains(MacShare.kernelArgument))
        #expect(configuration.disks == [.init(url: URL(filePath: "/d/disk.img"))])
    }
}
