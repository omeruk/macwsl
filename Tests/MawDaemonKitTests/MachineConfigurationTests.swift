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

    /// Each macShare: the device and the kernel arguments (decision 10). `off` has neither the
    /// share nor the home directory's path.
    @Test func sharesAsMacShareSays() {
        func configuration(_ mode: MacShare.Mode, _ folders: [String] = []) -> VMConfiguration {
            var settings = MawSettings()
            settings.macShare = mode
            settings.macShareFolders = folders
            return VirtualMachineHandle.distributionConfiguration(
                Self.base, disk: URL(filePath: "/d/disk.img"), metadata: Self.metadata,
                macHome: Self.home, settings: settings, now: Date(timeIntervalSince1970: 0))
        }
        let readOnly = configuration(.readOnly)
        #expect(
            readOnly.directoryShares == [.init(url: Self.home, tag: "maw-mac", isReadOnly: true)])
        #expect(readOnly.commandLine.hasSuffix(" maw.home=/Users/ayse maw.share.mode=readOnly"))
        let folders = configuration(.folders, ["Projects", "src"])
        #expect(
            folders.directoryShares
                == [.init(url: Self.home, tag: "maw-mac", folders: ["Projects", "src"])])
        #expect(folders.commandLine.hasSuffix(" maw.share.mode=folders"))
        let off = configuration(.off)
        #expect(off.directoryShares.isEmpty)
        #expect(off.commandLine == "console=hvc0 maw.root=/dev/vda maw.clock=0 maw.share.mode=off")
        #expect(!configuration(.readWrite).commandLine.contains("maw.share.mode"))
    }

    /// `swap` and `dnsTunneling` reach the guest as kernel arguments, and only when they differ
    /// from their defaults.
    @Test func passesSwapAndDNSToTheGuest() {
        func commandLine(_ change: (inout MawSettings) -> Void) -> String {
            var settings = MawSettings()
            change(&settings)
            return VirtualMachineHandle.distributionConfiguration(
                Self.base, disk: URL(filePath: "/d/disk.img"), metadata: Self.metadata,
                macHome: nil, settings: settings, now: Date(timeIntervalSince1970: 0)
            ).commandLine
        }
        let plain = "console=hvc0 maw.root=/dev/vda maw.clock=0"
        #expect(commandLine { _ in } == plain)
        #expect(
            commandLine {
                $0.swap = .gibibytes(4)
                $0.dnsTunneling = false
            } == plain + " maw.dns=off maw.swap=4096")
    }

    /// The guest files name the arguments that they apply, and older ones name none.
    @Test func readsTheGuestFilesArguments() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "maw-kernel-\(UUID().uuidString)", directoryHint: .isDirectory)
        // Without guest files the start itself names what is missing.
        #expect(GuestFiles.bootArguments(in: directory) == [.dns, .swap])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for file in ["Image", "initramfs.cpio.gz", "manifest.json"] {
            try Data().write(to: directory.appending(path: file))
        }
        #expect(GuestFiles.bootArguments(in: directory) == [])
        for (list, expected) in [
            ("", Set<BootArgument>()), (#""bootArguments":["maw.swap","maw.new"],"#, [.swap]),
        ] {
            let manifest =
                #"{\#(list)"guestVersion":"1","gitCommit":"a","kernel":{"release":"6"}}"#
            try Data(manifest.utf8).write(to: directory.appending(path: "manifest.json"))
            #expect(GuestFiles.bootArguments(in: directory) == expected)
        }
    }

    /// What `manifest.json` promises is what the build writes and `/init` and the agent read.
    @Test func promisesOnlyWhatTheGuestApplies() throws {
        let guest = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Guest").standardizedFileURL
        let build = try String(
            contentsOf: guest.appending(path: "container-build.sh"), encoding: .utf8)
        let names = BootArgument.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
        #expect(build.contains("\"bootArguments\": [\(names)],"))
        let initialization = try String(
            contentsOf: guest.appending(path: "initramfs/init"), encoding: .utf8)
        #expect(initialization.contains("\"$(argument maw.dns)\" = off"))
        #expect(initialization.contains("maw-agent prepare-boot /sysroot"))
    }

    /// Each folder is checked without following a link, just before the share is built.
    @Test func checksEachFolderWithoutFollowingALink() throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "maw-folders-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: home.appending(path: "src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data().write(to: home.appending(path: "file"))
        try FileManager.default.createSymbolicLink(
            at: home.appending(path: "link"), withDestinationURL: home.appending(path: "src"))
        func problem(_ name: String) -> String? {
            VMConfiguration.folderProblem(name, at: home.appending(path: name))
        }
        let path = { (name: String) in home.appending(path: name).path(percentEncoded: false) }
        #expect(problem("src") == nil)
        #expect(problem("missing") == "\(path("missing")) does not exist")
        #expect(problem("file") == "\(path("file")) is not a folder")
        #expect(problem("link") == "\(path("link")) is a symbolic link; maw shares only folders")
        #expect(problem("a/b") == "a/b is not a folder name that can be shared")
        // A name in another case than the folder's, which a volume that ignores case finds.
        try FileManager.default.createDirectory(
            at: home.appending(path: "Upper"), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: path("upper")) {
            #expect(
                problem("upper")
                    == "\(path("upper")) is written upper, but the folder is named Upper")
        }
        // A folder that mawd may not read: the folder's permissions here, and macOS's privacy
        // protection through its errno, as no test uses a protected folder of the owner's.
        let closed = home.appending(path: "closed")
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: closed.path)
        }
        #expect(VMConfiguration.folderAccessError(at: home.appending(path: "src")) == nil)
        #expect(
            VMConfiguration.folderAccessError(at: closed)
                == .macShareFolderNotReadable(path: path("closed"), deniedByMacOS: false))
        #expect(
            VMConfiguration.folderAccessError(errno: EPERM, path: "/Users/ayse/Desktop")
                == .macShareFolderNotReadable(path: "/Users/ayse/Desktop", deniedByMacOS: true))
        #expect(VMConfiguration.folderAccessError(errno: ENOENT, path: "/x") == nil)
        // A trailing slash would make lstat follow the link.
        #expect(
            VMConfiguration.folderProblem(
                "link", at: home.appending(path: "link", directoryHint: .isDirectory))
                == "\(path("link")) is a symbolic link; maw shares only folders")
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
        let host = SettingsHost.testing
        #expect(
            throws: MawError.invalidSettings(
                file: "~/.mawconfig",
                problems: [
                    "~/.mawconfig:3: \"0\" is not a value of processors. Use a whole number from 1 "
                        + "to \(host.maximumProcessors)."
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
