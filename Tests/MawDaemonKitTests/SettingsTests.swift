import Darwin
import Foundation
import MawCore
import MawVirtualization
import Testing

@testable import MawDaemonKit

@Suite struct SettingsTests {
    /// A Mac with 8 CPUs and 16 GiB, with Part 1's framework limits.
    static let host = SettingsHost(
        cpuCount: 8, memory: .gibibytes(16),
        limits: .init(cpuCount: 1...64, memorySize: .mebibytes(4) ... .gibibytes(16)))

    static func parse(_ text: String) -> SettingsFile {
        MawSettings.parse(text, file: "~/.mawconfig", host: host)
    }

    static func setting(_ line: String) -> SettingsFile {
        parse("[maw]\n\(line)\n")
    }

    // MARK: Defaults and the format

    @Test func givesTheDefaultsForAnEmptyFile() {
        #expect(Self.parse("") == SettingsFile())
        #expect(Self.parse("# only a comment\n; and another\n\n") == SettingsFile())
        let defaults = MawSettings()
        #expect(defaults.memory == nil && defaults.processors == nil)
        #expect(defaults.vmIdleTimeout == .after(.seconds(60)))
        #expect(defaults.daemonIdleTimeout == .seconds(300))
        #expect(defaults.diskSync == .full && defaults.macShare == .readWrite)
        #expect(defaults.localhostForwarding && defaults.dnsTunneling)
        #expect(defaults.interop && defaults.rosetta && defaults.swap.bytes == 0)
    }

    @Test func readsEverySettingWithKeysInAnyCaseAndCRLF() {
        let file = Self.parse(
            "[MAW]\r\nMemory = 8GB\r\nprocessors=4\r\nVMIDLETIMEOUT = 90s\r\n"
                + "daemonIdleTimeout = 600000\r\ndiskSync = FSYNC\r\n"
                + "localhostForwarding = False\r\ninterop = false\r\nrosetta = \"false\"\r\n"
                + "swap = 0\r\nmacShare = readWrite\r\ndnsTunneling = true\r\n")
        #expect(file.errors == [] && file.warnings == [])
        let settings = file.settings
        #expect(settings.memory == .gibibytes(8))
        #expect(settings.processors == 4)
        #expect(settings.vmIdleTimeout == .after(.seconds(90)))
        #expect(settings.daemonIdleTimeout == .seconds(600))
        #expect(settings.diskSync == .fsync)
        #expect(!settings.localhostForwarding && !settings.interop && !settings.rosetta)
        #expect(file.keys.count == 11)
    }

    @Test(arguments: [
        ("1GB", ByteSize.gibibytes(1)), ("1024MB", .gibibytes(1)), ("2g", .gibibytes(2)),
        ("14GiB", .gibibytes(14)), ("1073741824", .gibibytes(1)), ("1536 MB", .mebibytes(1536)),
        ("1048576K", .gibibytes(1)),
    ])
    func readsSizesWithTheirUnits(_ text: String, _ size: ByteSize) {
        let file = Self.setting("memory = \(text)")
        #expect(file.errors == [])
        #expect(file.settings.memory == size)
    }

    @Test func roundsMemoryDownToWholeMebibytes() {
        #expect(Self.setting("memory = 1073742000").settings.memory == .gibibytes(1))
    }

    // MARK: Limits

    @Test func holdsMemoryWithinOneGibibyteAndTheMacLessTwo() {
        #expect(Self.setting("memory = 14GB").errors == [])
        #expect(
            Self.setting("memory = 1023MB").errors == [
                "~/.mawconfig:2: \"1023MB\" is too small for memory. Use 1GB or more."
            ])
        #expect(
            Self.setting("memory = 14337MB").errors == [
                "~/.mawconfig:2: \"14337MB\" is too large for memory on this Mac. Use at most "
                    + "14GB."
            ])
    }

    @Test func takesTheFrameworksLimitWhenItIsTighter() {
        let host = SettingsHost(
            cpuCount: 16, memory: .gibibytes(64),
            limits: .init(cpuCount: 1...12, memorySize: .mebibytes(4) ... .gibibytes(32)))
        let parse: (String) -> SettingsFile = {
            MawSettings.parse("[maw]\n\($0)\n", file: "f", host: host)
        }
        #expect(parse("memory = 32GB").errors == [])
        #expect(parse("memory = 33GB").errors.count == 1)
        #expect(parse("processors = 12").errors == [])
        #expect(parse("processors = 13").errors.count == 1)
    }

    @Test(arguments: ["0", "9", "-1", "4.5", "four", "+4", "04x"])
    func refusesProcessorsOutsideOneToTheMacsCount(_ value: String) {
        #expect(
            Self.setting("processors = \(value)").errors == [
                "~/.mawconfig:2: \"\(value)\" is not a value of processors. Use a whole number "
                    + "from 1 to 8."
            ])
    }

    @Test func acceptsProcessorsAtItsLimits() {
        #expect(Self.setting("processors = 1").settings.processors == 1)
        #expect(Self.setting("processors = 8").settings.processors == 8)
    }

    @Test func holdsTheIdleTimeoutsWithinTheirRanges() {
        #expect(Self.setting("vmIdleTimeout = 1s").settings.vmIdleTimeout == .after(.seconds(1)))
        #expect(
            Self.setting("vmIdleTimeout = 24h").settings.vmIdleTimeout == .after(.seconds(86400)))
        #expect(Self.setting("vmIdleTimeout = NEVER").settings.vmIdleTimeout == .never)
        #expect(Self.setting("vmIdleTimeout = 999").errors.count == 1)
        #expect(Self.setting("vmIdleTimeout = 1441m").errors.count == 1)
        #expect(Self.setting("daemonIdleTimeout = 30s").settings.daemonIdleTimeout == .seconds(30))
        #expect(Self.setting("daemonIdleTimeout = 1h").settings.daemonIdleTimeout == .seconds(3600))
        #expect(
            Self.setting("daemonIdleTimeout = 29999").errors == [
                "~/.mawconfig:2: \"29999\" is outside what daemonIdleTimeout allows. Use 30s to 1h."
            ])
        #expect(Self.setting("daemonIdleTimeout = 61m").errors.count == 1)
        #expect(
            Self.setting("daemonIdleTimeout = never").errors == [
                "~/.mawconfig:2: daemonIdleTimeout cannot be never: maw's install steps rely on "
                    + "the daemon's exit when it is idle. Use 30s to 1h."
            ])
        #expect(
            Self.setting("vmIdleTimeout = 5x").errors == [
                "~/.mawconfig:2: \"5x\" is not a duration for vmIdleTimeout. Write milliseconds, "
                    + "or a number with ms, s, m, or h, such as 60s, or never."
            ])
    }

    // MARK: Errors

    @Test func namesTheValuesOfAnInvalidChoice() {
        #expect(
            Self.setting("macShare = maybe").errors == [
                "~/.mawconfig:2: \"maybe\" is not a value of macShare. Use readWrite, readOnly, "
                    + "off, or folders."
            ])
        #expect(
            Self.setting("interop = yes").errors == [
                "~/.mawconfig:2: \"yes\" is not a value of interop. Use true or false."
            ])
        #expect(
            Self.setting("memory = 12XB").errors == [
                "~/.mawconfig:2: \"12XB\" is not a size for memory. Write a number with B, KB, "
                    + "MB, GB, or TB, such as 8GB."
            ])
        #expect(
            Self.setting("memory =").errors == [
                "~/.mawconfig:2: memory has no value. Give one, or remove the line."
            ])
    }

    /// What only the guest can apply is an error while the installed guest files do not name
    /// its kernel argument (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 4).
    @Test func refusesASettingThatTheGuestFilesCannotApplyUnlessItIsTheDefault() {
        var old = Self.host
        old.bootArguments = []
        func errors(_ line: String, _ host: SettingsHost = Self.host) -> [String] {
            MawSettings.parse("[maw]\n\(line)\n", file: "~/.mawconfig", host: host).errors
        }
        for line in ["macShare = readWrite", "swap = 0", "dnsTunneling = true"] {
            #expect(errors(line, old) == [], "\(line)")
        }
        #expect(
            errors("swap = 4GB", old) == [
                "~/.mawconfig:2: the installed guest files cannot apply swap. Install the "
                    + "current guest files with scripts/fetch-guest.sh, or set it to 0."
            ])
        #expect(
            errors("dnsTunneling = false", old) == [
                "~/.mawconfig:2: the installed guest files cannot apply dnsTunneling. Install "
                    + "the current guest files with scripts/fetch-guest.sh, or set it to true."
            ])
        #expect(errors("swap = 4GB") == [] && errors("dnsTunneling = false") == [])
        #expect(Self.setting("swap = 1537KB").settings.swap == .mebibytes(1))
        #expect(
            errors("swap = 4") == [
                "~/.mawconfig:2: \"4\" is too small for swap. Use 1MB or more, or 0 for none."
            ])
        // Empty is macShareFolders' default; any other setting needs a value.
        #expect(Self.setting("macShareFolders =").errors == [])
        #expect(Self.setting("macShareFolders = \"\"").errors == [])
        #expect(Self.setting("swap =").errors.count == 1)
        #expect(Self.setting("swap = 65GB").errors.count == 1)
    }

    /// Every value of macShare, and macShareFolders' names (decision 10).
    @Test func readsTheShareAndItsFolders() {
        for mode in MacShare.Mode.allCases where mode != .folders {
            let file = Self.setting("macShare = \(mode.rawValue)")
            #expect(file.errors == [] && file.settings.macShare == mode)
        }
        let folders = Self.parse("[maw]\nmacShare = folders\nmacShareFolders = Projects, src\n")
        #expect(folders.errors == [] && folders.warnings == [])
        #expect(folders.settings.macShareFolders == ["Projects", "src"])
        #expect(
            Self.setting("macShare = folders").errors == [
                "~/.mawconfig:2: macShare = folders shares the folders that macShareFolders "
                    + "names, and it names none. Name them, such as macShareFolders = Projects, "
                    + "or choose another macShare."
            ])
        #expect(
            Self.setting("macShareFolders = src").warnings == [
                "~/.mawconfig:2: macShareFolders is ignored, because macShare is readWrite, not "
                    + "folders."
            ])
        let refused: [(String, String)] = [
            (
                "a,,b",
                "macShareFolders has an empty name. Separate the names with single commas, "
                    + "such as Projects, src."
            ),
            (
                "Projects/app",
                "\"Projects/app\" is not a folder directly in your home directory; "
                    + "macShareFolders takes only those. Share the folder that holds it."
            ),
            (
                "..",
                "\"..\" is not a folder name that can be shared. Remove it from "
                    + "macShareFolders."
            ),
            ("src, src", "macShareFolders names \"src\" twice. Remove one."),
        ]
        // The folders' own error only, not that macShare = folders names none.
        #expect(
            Self.parse("[maw]\nmacShare = folders\nmacShareFolders = ..\n").errors == [
                "~/.mawconfig:3: \"..\" is not a folder name that can be shared. Remove it from "
                    + "macShareFolders."
            ])
        // The folders count for the comparison only under folders, and in no order.
        var one = MawSettings()
        one.macShareFolders = ["src"]
        #expect(one.forMachines == MawSettings().forMachines)
        one.macShare = .folders
        var other = one
        one.macShareFolders = ["a", "b"]
        other.macShareFolders = ["b", "a"]
        #expect(one.forMachines == other.forMachines)
        for (value, error) in refused {
            #expect(
                Self.setting("macShareFolders = \(value)").errors == ["~/.mawconfig:2: \(error)"],
                "\(value)")
        }
    }

    // MARK: Warnings

    @Test func warnsOfAnUnknownKeyAndIgnoresIt() {
        let file = Self.setting("networkingMode = mirrored")
        #expect(file.errors == [])
        #expect(
            file.warnings == [
                "~/.mawconfig:2: maw has no setting \"networkingMode\"; it is ignored. Remove the "
                    + "line, or see README.md, \"Settings\"."
            ])
    }

    @Test func warnsOfOtherSectionsAndLinesBeforeTheFirst() {
        let file = Self.parse(
            "memory = 99GB\nmore = 1\n[wsl2]\nmemory = 99GB\n[maw]\nmemory = 2GB\n")
        #expect(file.errors == [])
        #expect(file.settings.memory == .gibibytes(2))
        #expect(
            file.warnings == [
                "~/.mawconfig:1: \"memory\" is not under [maw]; the lines before the first "
                    + "section are ignored. Put [maw] above them.",
                "~/.mawconfig:3: maw reads only the section [maw]; the lines of [wsl2] are "
                    + "ignored.",
            ])
    }

    @Test func letsTheLastLineOfAKeyCountAndWarns() {
        let file = Self.parse("[maw]\nmemory = 0\nprocessors = 2\nmemory = 4GB\n")
        #expect(file.errors == [])
        #expect(file.settings.memory == .gibibytes(4))
        #expect(
            file.warnings == [
                "~/.mawconfig:4: memory is set again; this line counts, and line 2 is ignored."
            ])
    }

    /// Only a whole line is a comment: a `#` after a value is part of the value, so that the
    /// mistake is an error rather than a value read in part.
    @Test func readsOnlyWholeLinesAsComments() {
        #expect(Self.setting("  # memory = 99GB").errors == [])
        #expect(
            Self.setting("memory = 8GB # mine").errors == [
                "~/.mawconfig:2: \"8GB # mine\" is not a size for memory. Write a number with B, KB, "
                    + "MB, GB, or TB, such as 8GB."
            ])
    }

    @Test func warnsOfALineThatIsNoSetting() {
        #expect(
            Self.setting("memory 8GB").warnings == [
                "~/.mawconfig:2: the line is not a setting of the form key = value; it is "
                    + "ignored."
            ])
    }

    // MARK: What a message repeats

    @Test func neverRepeatsALongValueOrKey() {
        let long = String(repeating: "x", count: 41)
        #expect(
            Self.setting("memory = \(long)").errors == [
                "~/.mawconfig:2: a text of 41 characters is not a size for memory. Write a number "
                    + "with B, KB, MB, GB, or TB, such as 8GB."
            ])
        #expect(Self.setting("\(long) = 1").warnings.first?.contains("a text of 41") == true)
        let forty = String(repeating: "y", count: 40)
        #expect(Self.setting("memory = \(forty)").errors.first?.contains("\"\(forty)\"") == true)
    }

    @Test func escapesControlAndFormatCharacters() {
        let file = Self.setting("interop = \u{1B}[31mtrue\u{202E}")
        #expect(file.errors.first?.contains("\"\\u{1b}[31mtrue\\u{202e}\"") == true)
    }

    // MARK: The file

    static func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "maw-settings-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func read(_ file: URL) -> SettingsFile {
        SettingsReader(file: file, displayName: "~/.mawconfig", host: { host }).read()
    }

    @Test func readsAMissingFileAsTheDefaults() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(Self.read(directory.appending(path: "absent")) == SettingsFile())
        #expect(
            SettingsReader(file: nil, displayName: "no settings file").read() == SettingsFile())
    }

    @Test func readsAFileOf64KiBAndRefusesOneByteMore() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "settings")
        let line = "[maw]\nprocessors = 2\n"
        let padding = String(
            repeating: "#", count: SettingsReader.largestFile - line.utf8.count - 1)
        try Data((line + padding + "\n").utf8).write(to: file)
        #expect(Self.read(file).settings.processors == 2)
        try Data((line + padding + "\n\n").utf8).write(to: file)
        #expect(
            Self.read(file).errors == [
                "~/.mawconfig has 65537 bytes; maw reads at most 65536. Remove what it does not "
                    + "need."
            ])
    }

    @Test func refusesInvalidUTF8() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "settings")
        try Data([0x5B, 0x6D, 0x61, 0x77, 0x5D, 0x0A, 0xFF, 0xFE]).write(to: file)
        #expect(
            Self.read(file).errors == ["~/.mawconfig is not valid UTF-8 text. Save it as UTF-8."])
    }

    @Test func refusesAFIFOWithoutWaiting() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "settings")
        #expect(mkfifo(file.path(percentEncoded: false), 0o600) == 0)
        let started = ContinuousClock.now
        #expect(
            Self.read(file).errors == [
                "~/.mawconfig is not a regular file. Replace it with a text file, or remove it."
            ])
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func refusesADirectory() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(Self.read(directory).errors.first?.contains("is not a regular file") == true)
    }

    @Test func followsASymbolicLinkToARegularFile() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appending(path: "dotfiles-mawconfig")
        try Data("[maw]\nprocessors = 3\n".utf8).write(to: target)
        let link = directory.appending(path: "settings")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(Self.read(link).settings.processors == 3)
    }

    @Test func readsOnlyTheNamedFileUnderATestLabel() {
        let paths = MawPaths(homeDirectory: URL(filePath: "/Users/someone"))
        let owner = SettingsReader.forDaemon(
            label: "dev.maw.mawd", settingsFile: nil, paths: paths)
        #expect(owner.file == paths.globalConfigFile)
        #expect(owner.displayName == "~/.mawconfig")
        let test = SettingsReader.forDaemon(
            label: "dev.maw.mawd.integration-test", settingsFile: nil, paths: paths)
        #expect(test.file == nil)
        let named = SettingsReader.forDaemon(
            label: "dev.maw.mawd.integration-test",
            settingsFile: URL(filePath: "/tmp/run/settings"), paths: paths)
        #expect(named.file == URL(filePath: "/tmp/run/settings"))
    }
}
