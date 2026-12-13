#if os(macOS)
    import Foundation
    import MawCore
    import MawVirtualization

    /// The global settings of `~/.mawconfig` (docs/decisions/0029-settings.md). Every default
    /// keeps the behavior from before the file existed.
    public struct MawSettings: Equatable, Sendable {
        public enum DiskSync: String, Equatable, Sendable, CaseIterable {
            case full, fsync
        }

        public enum IdleTimeout: Equatable, Sendable {
            case after(Duration)
            case never
        }

        /// The machine's memory; `nil` means half of the Mac's.
        public var memory: ByteSize?
        /// The machine's CPUs; `nil` means every CPU of the Mac.
        public var processors: Int?
        /// The swap file's size in whole mebibytes; 0 means none.
        public var swap = ByteSize(bytes: 0)
        public var vmIdleTimeout = IdleTimeout.after(DaemonTimeouts.machineIdle)
        public var daemonIdleTimeout = DaemonTimeouts.daemonIdle
        public var diskSync = DiskSync.full
        public var macShare = MawCore.MacShare.Mode.readWrite
        /// The folders directly in the home directory that `macShare = folders` shares.
        public var macShareFolders: [String] = []
        public var localhostForwarding = true
        public var dnsTunneling = true
        public var interop = true
        public var rosetta = true

        public init() {}

        /// The settings that apply to a machine at its start: all but `daemonIdleTimeout`.
        public var forMachines: MawSettings {
            var copy = self
            copy.daemonIdleTimeout = DaemonTimeouts.daemonIdle
            // The folders count only for `folders`, and in no order.
            copy.macShareFolders = macShare == .folders ? macShareFolders.sorted() : []
            return copy
        }

        /// The settings with the distribution's own `interop` and `rosetta`, where it has them,
        /// in place of the file's: the values that its machine runs with.
        public func withSwitches(of metadata: DistroMetadata?) -> MawSettings {
            var copy = self
            copy.interop = metadata?.interop ?? interop
            copy.rosetta = metadata?.rosetta ?? rosetta
            return copy
        }

        /// The settings' names, as the file and the messages write them.
        public enum Key: String, CaseIterable, Sendable {
            case memory, processors, swap, vmIdleTimeout, daemonIdleTimeout, diskSync, macShare
            case macShareFolders, localhostForwarding, dnsTunneling, interop, rosetta

            init?(caseInsensitive name: String) {
                guard let key = Self.allCases.first(where: { $0.rawValue.lowercased() == name })
                else { return nil }
                self = key
            }
        }
    }

    /// What the limits of `memory` and `processors` depend on: the Mac and
    /// Virtualization.framework.
    public struct SettingsHost: Equatable, Sendable {
        public var cpuCount: Int
        public var memory: ByteSize
        public var limits: VMConfiguration.Limits
        /// The kernel arguments that the guest files apply
        /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 4).
        public var bootArguments: Set<BootArgument>

        public init(
            cpuCount: Int, memory: ByteSize, limits: VMConfiguration.Limits,
            bootArguments: Set<BootArgument> = Set(BootArgument.allCases)
        ) {
            self.bootArguments = bootArguments
            self.cpuCount = cpuCount
            self.memory = memory
            self.limits = limits
        }

        /// This Mac, with the guest files in `kernelDirectory`.
        public static func current(kernelDirectory: URL) -> SettingsHost {
            SettingsHost(
                cpuCount: max(1, ProcessInfo.processInfo.processorCount),
                memory: ByteSize(bytes: ProcessInfo.processInfo.physicalMemory),
                limits: VMConfiguration.Limits.host,
                bootArguments: GuestFiles.bootArguments(in: kernelDirectory))
        }

        /// The largest `processors`: the Mac's CPU count, within the framework's limit.
        var maximumProcessors: Int { max(1, min(cpuCount, limits.cpuCount.upperBound)) }

        /// The smallest `memory`: 1 GiB, or the framework's minimum if that is larger.
        var minimumMemory: ByteSize { max(.gibibytes(1), limits.memorySize.lowerBound) }

        /// The largest `memory`: the Mac's memory less 2 GiB, within the framework's limit.
        var maximumMemory: ByteSize {
            let less = memory.bytes > (2 << 30) ? memory.bytes - (2 << 30) : 0
            return ByteSize(bytes: min(less, limits.memorySize.upperBound.bytes))
                .roundedDownToMebibytes
        }
    }

    /// `~/.mawconfig` as read: its settings, and its warnings and errors, each a complete line
    /// for the user.
    public struct SettingsFile: Equatable, Sendable {
        public var settings: MawSettings
        public var warnings: [String]
        public var errors: [String]
        /// The settings the file sets, valid or not.
        public var keys: Set<MawSettings.Key>

        public init(
            settings: MawSettings = MawSettings(), warnings: [String] = [], errors: [String] = [],
            keys: Set<MawSettings.Key> = []
        ) {
            self.settings = settings
            self.warnings = warnings
            self.errors = errors
            self.keys = keys
        }
    }

    extension MawSettings {
        /// The most characters of a key or a value that a message repeats.
        public static let longestShownText = 40

        /// Parses the text of `~/.mawconfig`. `file` is how messages name it.
        public static func parse(_ text: String, file: String, host: SettingsHost) -> SettingsFile {
            var result = SettingsFile()
            var section: String?
            var warnedSection = false
            var lineOfKey: [Key: Int] = [:]
            var number = 0
            for scalars in text.unicodeScalars.split(
                separator: "\n", omittingEmptySubsequences: false)
            {
                number += 1
                var line = String(String.UnicodeScalarView(scalars))
                if line.hasSuffix("\r") { line.removeLast() }
                let trimmed = trimmingBlanks(line)
                if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
                    continue
                }
                let at = "\(file):\(number):"
                if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
                    let name = trimmingBlanks(trimmed.dropFirst().dropLast())
                    section = name.lowercased()
                    warnedSection = false
                    if section != "maw" {
                        result.warnings.append(
                            "\(at) maw reads only the section [maw]; the lines of "
                                + "[\(shown(name, quoted: false))] are ignored.")
                        warnedSection = true
                    }
                    continue
                }
                guard let equals = trimmed.firstIndex(of: "=") else {
                    result.warnings.append(
                        "\(at) the line is not a setting of the form key = value; it is ignored.")
                    continue
                }
                let name = trimmingBlanks(trimmed[..<equals])
                var value = trimmingBlanks(trimmed[trimmed.index(after: equals)...])
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    value = String(value.dropFirst().dropLast())
                }
                guard section == "maw" else {
                    if !warnedSection {
                        result.warnings.append(
                            "\(at) \(shown(name)) is not under [maw]; the lines before the first "
                                + "section are ignored. Put [maw] above them.")
                        warnedSection = true
                    }
                    continue
                }
                guard let key = Key(caseInsensitive: name.lowercased()) else {
                    result.warnings.append(
                        "\(at) maw has no setting \(shown(name)); it is ignored. Remove the line, "
                            + "or see README.md, \"Settings\".")
                    continue
                }
                if let earlier = lineOfKey[key] {
                    result.warnings.append(
                        "\(at) \(key.rawValue) is set again; this line counts, and line \(earlier) "
                            + "is ignored.")
                    result.errors.removeAll { $0.hasPrefix("\(file):\(earlier):") }
                }
                lineOfKey[key] = number
                result.keys.insert(key)
                if let problem = result.settings.set(key, to: value, host: host) {
                    result.errors.append("\(at) \(problem)")
                }
            }
            // The two share settings together (decision 10), unless the folders' own line has
            // an error already.
            let settings = result.settings
            let foldersFailed = lineOfKey[.macShareFolders].map { line in
                result.errors.contains { $0.hasPrefix("\(file):\(line):") }
            }
            if settings.macShare == .folders, settings.macShareFolders.isEmpty,
                foldersFailed != true, let line = lineOfKey[.macShare]
            {
                result.errors.append(
                    "\(file):\(line): macShare = folders shares the folders that "
                        + "macShareFolders names, and it names none. Name them, such as "
                        + "macShareFolders = Projects, or choose another macShare.")
            }
            if settings.macShare != .folders, !settings.macShareFolders.isEmpty,
                let line = lineOfKey[.macShareFolders]
            {
                result.warnings.append(
                    "\(file):\(line): macShareFolders is ignored, because macShare is "
                        + "\(settings.macShare.rawValue), not folders.")
            }
            return result
        }

        /// Sets `key` from `value`, or returns what is wrong with it and the fix.
        mutating func set(_ key: Key, to value: String, host: SettingsHost) -> String? {
            // Empty is macShareFolders' default, which this version applies.
            if value.isEmpty, key != .macShareFolders {
                return "\(key.rawValue) has no value. Give one, or remove the line."
            }
            switch key {
            case .memory:
                guard let size = Self.size(value) else { return Self.notASize(value, key) }
                let minimum = host.minimumMemory
                let maximum = host.maximumMemory
                if size < minimum {
                    return "\(shown(value)) is too small for memory. Use \(Self.text(minimum)) "
                        + "or more."
                }
                if size > maximum {
                    return "\(shown(value)) is too large for memory on this Mac. Use at most "
                        + "\(Self.text(maximum))."
                }
                memory = size.roundedDownToMebibytes
            case .processors:
                let maximum = host.maximumProcessors
                guard let count = Int(value), (1...maximum).contains(count),
                    value.allSatisfy({ $0.isASCII && $0.isNumber })
                else {
                    return "\(shown(value)) is not a value of processors. Use a whole number "
                        + "from 1 to \(maximum)."
                }
                processors = count
            case .swap:
                guard let size = Self.size(value) else { return Self.notASize(value, key) }
                guard size <= .gibibytes(64) else {
                    return "\(shown(value)) is too large for swap. Use at most 64GB."
                }
                guard size.bytes == 0 || size.bytes >= 1 << 20 else {
                    return "\(shown(value)) is too small for swap. Use 1MB or more, or 0 for none."
                }
                swap = size.roundedDownToMebibytes
                if swap.bytes != 0, !host.bootArguments.contains(.swap) {
                    return Self.notApplied(key, "set it to 0")
                }
            case .vmIdleTimeout:
                if value.lowercased() == "never" {
                    vmIdleTimeout = .never
                    return nil
                }
                guard let duration = Self.duration(value) else {
                    return Self.notADuration(value, key, orNever: true)
                }
                guard duration >= .seconds(1), duration <= .seconds(24 * 3600) else {
                    return "\(shown(value)) is outside what vmIdleTimeout allows. Use 1s to 24h, "
                        + "or never."
                }
                vmIdleTimeout = .after(duration)
            case .daemonIdleTimeout:
                if value.lowercased() == "never" {
                    return "daemonIdleTimeout cannot be never: maw's install steps rely on the "
                        + "daemon's exit when it is idle. Use 30s to 1h."
                }
                guard let duration = Self.duration(value) else {
                    return Self.notADuration(value, key, orNever: false)
                }
                guard duration >= .seconds(30), duration <= .seconds(3600) else {
                    return "\(shown(value)) is outside what daemonIdleTimeout allows. Use 30s "
                        + "to 1h."
                }
                daemonIdleTimeout = duration
            case .diskSync:
                guard let sync = Self.choice(value, of: DiskSync.self) else {
                    return Self.notAValue(value, key, DiskSync.allCases.map(\.rawValue))
                }
                diskSync = sync
            case .macShare:
                guard let share = Self.choice(value, of: MawCore.MacShare.Mode.self) else {
                    return Self.notAValue(
                        value, key, MawCore.MacShare.Mode.allCases.map(\.rawValue))
                }
                macShare = share
            case .macShareFolders:
                return setFolders(value)
            case .localhostForwarding, .dnsTunneling, .interop, .rosetta:
                guard let enabled = Self.choice(value, of: Bool.self) else {
                    return Self.notAValue(value, key, ["true", "false"])
                }
                switch key {
                case .localhostForwarding: localhostForwarding = enabled
                case .dnsTunneling:
                    dnsTunneling = enabled
                    if !enabled, !host.bootArguments.contains(.dns) {
                        return Self.notApplied(key, "set it to true")
                    }
                case .interop: interop = enabled
                default: rosetta = enabled
                }
            }
            return nil
        }

        // MARK: Values

        /// A whole number of bytes, or one with `B`, `K`, `KB`, `M`, `MB`, `G`, `GB`, `T`, or `TB`
        /// (each a power of 1,024, `KiB` and the like too), in any letter case.
        static func size(_ text: String) -> ByteSize? {
            let digits = text.prefix { $0.isASCII && $0.isNumber }
            let unit = trimmingBlanks(text.dropFirst(digits.count)).uppercased()
            let shifts: [String: UInt64] = [
                "": 0, "B": 0, "K": 10, "KB": 10, "KIB": 10, "M": 20, "MB": 20, "MIB": 20,
                "G": 30, "GB": 30, "GIB": 30, "T": 40, "TB": 40, "TIB": 40,
            ]
            guard !digits.isEmpty, let shift = shifts[unit], let count = UInt64(digits),
                count <= UInt64.max >> shift
            else { return nil }
            return ByteSize(bytes: count << shift)
        }

        /// Milliseconds, or a whole number with `ms`, `s`, `m`, or `h`.
        static func duration(_ text: String) -> Duration? {
            let digits = text.prefix { $0.isASCII && $0.isNumber }
            let unit = trimmingBlanks(text.dropFirst(digits.count)).lowercased()
            let milliseconds: [String: Int64] = [
                "": 1, "ms": 1, "s": 1000, "m": 60_000, "h": 3_600_000,
            ]
            guard !digits.isEmpty, digits.count <= 12, let count = Int64(digits),
                let factor = milliseconds[unit]
            else { return nil }
            return .milliseconds(count * factor)
        }

        static func choice<T: RawRepresentable & CaseIterable>(_ text: String, of type: T.Type)
            -> T? where T.RawValue == String
        {
            T.allCases.first { $0.rawValue.lowercased() == text.lowercased() }
        }

        static func choice(_ text: String, of type: Bool.Type) -> Bool? {
            switch text.lowercased() {
            case "true": true
            case "false": false
            default: nil
            }
        }

        /// `macShareFolders`: names separated by commas, each a folder directly in the home
        /// directory, as `VZMultipleDirectoryShare` accepts it, and none twice.
        mutating func setFolders(_ value: String) -> String? {
            var names: [String] = []
            macShareFolders = []
            guard !value.isEmpty else { return nil }
            for part in value.split(separator: ",", omittingEmptySubsequences: false) {
                let name = trimmingBlanks(part)
                if name.isEmpty {
                    return "macShareFolders has an empty name. Separate the names with single "
                        + "commas, such as Projects, src."
                }
                if name.contains("/") {
                    return "\(shown(name)) is not a folder directly in your home directory; "
                        + "macShareFolders takes only those. Share the folder that holds it."
                }
                if name == "." || name == ".." || !VMConfiguration.isValidFolderName(name) {
                    return "\(shown(name)) is not a folder name that can be shared. Remove it "
                        + "from macShareFolders."
                }
                if names.contains(name) {
                    return "macShareFolders names \(shown(name)) twice. Remove one."
                }
                names.append(name)
            }
            macShareFolders = names
            return nil
        }

        /// A size as the file would write it: whole gibibytes as `GB`, otherwise `MB`.
        static func text(_ size: ByteSize) -> String {
            size.bytes % (1 << 30) == 0 ? "\(size.bytes >> 30)GB" : "\(size.bytes >> 20)MB"
        }

        // MARK: Messages

        static func notASize(_ value: String, _ key: Key) -> String {
            "\(shown(value)) is not a size for \(key.rawValue). Write a number with B, KB, MB, "
                + "GB, or TB, such as 8GB."
        }

        static func notADuration(_ value: String, _ key: Key, orNever: Bool) -> String {
            "\(shown(value)) is not a duration for \(key.rawValue). Write milliseconds, or a "
                + "number with ms, s, m, or h, such as 60s\(orNever ? ", or never" : "")."
        }

        static func notAValue(_ value: String, _ key: Key, _ choices: [String]) -> String {
            let list =
                choices.count == 2
                ? "\(choices[0]) or \(choices[1])"
                : choices.dropLast().joined(separator: ", ") + ", or \(choices.last ?? "")"
            return "\(shown(value)) is not a value of \(key.rawValue). Use \(list)."
        }

        /// A setting other than its default that the installed guest files are too old to apply:
        /// an error, so that it is never ignored in silence.
        static func notApplied(_ key: Key, _ alternative: String) -> String {
            "the installed guest files cannot apply \(key.rawValue). Install the current guest "
                + "files with scripts/fetch-guest.sh, or \(alternative)."
        }
    }

    /// `text` in quotes with its control and format characters escaped, or, when longer than
    /// `MawSettings.longestShownText`, only its length, so that the file cannot put long or
    /// misleading text into a log or a terminal.
    func shown(_ text: some StringProtocol, quoted: Bool = true) -> String {
        guard text.count <= MawSettings.longestShownText else {
            return "a text of \(text.count) characters"
        }
        var escaped = ""
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse,
                .surrogate, .unassigned:
                escaped += "\\u{\(String(scalar.value, radix: 16))}"
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        return quoted ? "\"\(escaped)\"" : escaped
    }

    /// `text` without leading and trailing spaces and tabs.
    func trimmingBlanks(_ text: some StringProtocol) -> String {
        let isBlank: (Character) -> Bool = { $0 == " " || $0 == "\t" }
        let start = text.firstIndex { !isBlank($0) } ?? text.endIndex
        let end = text.lastIndex { !isBlank($0) }.map(text.index(after:)) ?? start
        return String(text[start..<end])
    }
#endif
