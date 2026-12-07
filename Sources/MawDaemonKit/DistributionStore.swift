#if os(macOS)
    import Foundation
    import MawCore
    import MawProtocol

    /// The installed distributions on disk, and which one is the default.
    ///
    /// A distribution is installed when `distros/<name>/distro.json` exists. An installation
    /// builds it in a staging directory and renames that directory into place as its last step,
    /// so that an interrupted installation never leaves a half-installed distribution: what is
    /// left is a staging directory, which `removeStagingLeftovers()` deletes. Staging directories
    /// belong to the daemon with `daemonLabel` (StagingDirectories.swift).
    public struct DistributionStore: Sendable {
        /// `state.json`: the daemon's settings.
        struct State: Codable, Equatable {
            var defaultDistribution: DistroName?
        }

        /// Serializes every change of `state.json` in this process, so that a check and the write
        /// that depends on it happen in one step: `setDefault` cannot record a distribution that a
        /// removal has just moved away, and two changes cannot lose one of them.
        private static let stateLock = ConditionLock()

        public let paths: MawPaths
        /// The label of the daemon that uses this store, which names its staging directories.
        public let daemonLabel: DaemonLabel

        public init(paths: MawPaths, daemonLabel: DaemonLabel) {
            self.paths = paths
            self.daemonLabel = daemonLabel
        }

        /// Every installed distribution's metadata, by name. Unreadable entries are skipped, and
        /// so is `.staging`, which no distribution name can match.
        public func installed() -> [DistroMetadata] {
            let entries =
                (try? FileManager.default.contentsOfDirectory(
                    at: paths.distrosDirectory, includingPropertiesForKeys: nil)) ?? []
            return entries.compactMap { entry -> DistroMetadata? in
                guard let name = try? DistroName(entry.lastPathComponent) else { return nil }
                return try? metadata(for: name)
            }.sorted { $0.name < $1.name }
        }

        /// The metadata of `name`, or `nil` if it is not installed.
        public func metadata(for name: DistroName) throws(MawError) -> DistroMetadata? {
            let file = paths.metadataFile(for: name)
            guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
                return nil
            }
            do {
                return try DistroMetadata.decode(Data(contentsOf: file))
            } catch {
                throw .fileNotAccessible(
                    path: file.path(percentEncoded: false), reason: error.localizedDescription)
            }
        }

        /// The metadata of the installed distribution that `name` names without regard to case,
        /// or `nil` if none does. Its `name` is the stored spelling.
        ///
        /// The exact lookup comes first, and on a case-insensitive volume it already finds
        /// `ubuntu-24.04` for `Ubuntu-24.04`. Only when it finds nothing are the installed
        /// distributions scanned, so that a session that names its distribution exactly reads
        /// nothing more than that distribution's metadata. The scan covers case-sensitive
        /// volumes; of several matches, the first by name wins.
        public func installedDistribution(named name: DistroName) throws(MawError)
            -> DistroMetadata?
        {
            try installedDistribution(named: name, scanning: installed)
        }

        /// `installedDistribution(named:)`, with the scan given, so that the tests can see
        /// whether it runs.
        func installedDistribution(
            named name: DistroName, scanning installed: () -> [DistroMetadata]
        ) throws(MawError) -> DistroMetadata? {
            if let metadata = try metadata(for: name) {
                return metadata
            }
            let wanted = name.rawValue.lowercased()
            return installed().first { $0.name.rawValue.lowercased() == wanted }
        }

        public func isInstalled(_ name: DistroName) -> Bool {
            FileManager.default.fileExists(
                atPath: paths.metadataFile(for: name).path(percentEncoded: false))
        }

        /// The entry in `distros/` that `name` would be installed as, if it exists but is not
        /// an installed distribution, as a partial manual removal leaves it: a directory without
        /// `distro.json`, or anything else under that name. Names are compared ignoring case,
        /// as APFS does, so that `twin/` is found for `Twin`.
        public func leftoverEntry(for name: DistroName) -> URL? {
            let wanted = name.rawValue.lowercased()
            let entries =
                (try? FileManager.default.contentsOfDirectory(
                    atPath: paths.distrosDirectory.path(percentEncoded: false))) ?? []
            guard let entry = entries.first(where: { $0.lowercased() == wanted }) else {
                return nil
            }
            if let found = try? DistroName(entry), isInstalled(found) {
                return nil
            }
            return paths.distrosDirectory.appending(path: entry)
        }

        /// The default distribution: the one `state.json` names if it is installed, otherwise
        /// the first installed one by name, otherwise `nil`.
        ///
        /// Every session without `-d` asks for it. When `state.json` names a distribution that
        /// `installed()` lists under that name, only that distribution's entry is read; every
        /// other case reads the whole listing, with the same result.
        public func defaultDistribution() -> DistroName? {
            let chosen = readState().defaultDistribution
            if let chosen, isListedUnderItsOwnName(chosen) {
                return chosen
            }
            let installed = self.installed().map(\.name)
            if let chosen, installed.contains(chosen) {
                return chosen
            }
            return installed.first
        }

        /// Whether `installed()` lists `name`, decided from `name`'s own entry: `distros/` can
        /// be listed, the entry that `distros/<name>` resolves to is stored under a valid
        /// distribution name, and its metadata carries `name`. APFS ignores case, and folds
        /// characters such as the Kelvin sign into ASCII letters, so the spelling that
        /// `installed()` sees is read from the entry rather than assumed.
        private func isListedUnderItsOwnName(_ name: DistroName) -> Bool {
            guard
                FileManager.default.isReadableFile(
                    atPath: paths.distrosDirectory.path(percentEncoded: false)),
                let stored = try? paths.distroDirectory(for: name).resourceValues(forKeys: [
                    .nameKey
                ]).name,
                (try? DistroName(stored)) != nil,
                let metadata = try? metadata(for: name)
            else {
                return false
            }
            return metadata.name == name
        }

        /// Records `name` as the default, whether or not it is installed.
        public func setDefaultDistribution(_ name: DistroName) throws(MawError) {
            try Self.stateLock.withLock { () throws(MawError) in
                var state = readState()
                state.defaultDistribution = name
                try writeState(state)
            }
        }

        /// A distribution's switch on the Mac.
        public enum Switch: Sendable {
            /// Mac programs (docs/decisions/0025-mac-commands.md).
            case interop
            /// Rosetta (docs/decisions/0029-settings.md, decision 6).
            case rosetta
        }

        /// Sets the switch for running Mac programs of the installed distribution `name`.
        public func setInterop(_ enabled: Bool, for name: DistroName) throws(MawError) {
            try set(.interop, enabled, for: name)
        }

        /// Sets a switch of the installed distribution `name` in its `distro.json`, written
        /// atomically. Either value is stored, so that it holds whatever `~/.mawconfig` says.
        /// Throws `distributionNotInstalled` if it is not installed.
        public func set(_ which: Switch, _ enabled: Bool, for name: DistroName) throws(MawError) {
            try Self.stateLock.withLock { () throws(MawError) in
                guard var metadata = try metadata(for: name), metadata.name == name else {
                    throw .distributionNotInstalled(name)
                }
                switch which {
                case .interop: metadata.interop = enabled
                case .rosetta: metadata.rosetta = enabled
                }
                let file = paths.metadataFile(for: name)
                do {
                    try metadata.encoded().write(to: file, options: .atomic)
                } catch {
                    throw .fileNotAccessible(
                        path: file.path(percentEncoded: false), reason: error.localizedDescription)
                }
            }
        }

        /// Records `name` as the default if it is installed, checked in the same step as the
        /// write, so that a removal that moves `name` away cannot come between them. Throws
        /// `distributionNotInstalled` otherwise.
        public func setInstalledDefaultDistribution(_ name: DistroName) throws(MawError) {
            try Self.stateLock.withLock { () throws(MawError) in
                guard isInstalled(name) else { throw .distributionNotInstalled(name) }
                var state = readState()
                state.defaultDistribution = name
                try writeState(state)
            }
        }

        /// After the removal of `name`: if `state.json` records `name` as the default, compared
        /// without regard to case, or records none while `name` was the effective default
        /// (`wasDefault`), records the first installed distribution instead, or none if nothing
        /// is installed. A later distribution of that name therefore never becomes the default
        /// by accident, and the new default stays when another one is installed. Returns whether
        /// it changed `state.json`.
        @discardableResult
        public func replaceDefaultDistribution(removed name: DistroName, wasDefault: Bool)
            throws(MawError) -> Bool
        {
            try Self.stateLock.withLock { () throws(MawError) -> Bool in
                var state = readState()
                let namesIt =
                    state.defaultDistribution.map {
                        $0.rawValue.lowercased() == name.rawValue.lowercased()
                    } ?? wasDefault
                guard namesIt else { return false }
                state.defaultDistribution = installed().first?.name
                try writeState(state)
                return true
            }
        }

        /// Writes `state.json` atomically.
        private func writeState(_ state: State) throws(MawError) {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try FileManager.default.createDirectory(
                    at: paths.applicationSupportDirectory, withIntermediateDirectories: true)
                try encoder.encode(state).write(to: paths.stateFile, options: .atomic)
            } catch {
                throw .fileNotAccessible(
                    path: paths.stateFile.path(percentEncoded: false),
                    reason: error.localizedDescription)
            }
        }

        /// Registers a new distribution: `commit(staging:metadata:)`, and, if no distribution was
        /// installed before, records it as the default. Returns whether it became the default.
        /// The decision and the rename happen under the lock of `state.json`, so that of two
        /// installations or imports that register at once, only the first becomes the default.
        public func register(staging: URL, metadata: DistroMetadata) throws(MawError) -> Bool {
            try Self.stateLock.withLock { () throws(MawError) -> Bool in
                let isDefault = defaultDistribution() == nil
                try commit(staging: staging, metadata: metadata)
                if isDefault {
                    // As before, a default that cannot be recorded does not fail the
                    // registration: the first installed distribution is the default anyway.
                    var state = readState()
                    state.defaultDistribution = metadata.name
                    try? writeState(state)
                }
                return isDefault
            }
        }

        /// Writes `metadata` into `staging` and renames it to the distribution's directory.
        /// The rename is the moment the distribution becomes installed.
        public func commit(staging: URL, metadata: DistroMetadata) throws(MawError) {
            let destination = paths.distroDirectory(for: metadata.name)
            do {
                try metadata.encoded().write(
                    to: staging.appending(path: "distro.json"), options: .atomic)
                try FileManager.default.moveItem(at: staging, to: destination)
            } catch {
                throw .provisioningFailed(
                    step: "registering the distribution", reason: error.localizedDescription)
            }
        }

        private func readState() -> State {
            guard let data = try? Data(contentsOf: paths.stateFile),
                let state = try? JSONDecoder().decode(State.self, from: data)
            else {
                return State()
            }
            return state
        }
    }
#endif
