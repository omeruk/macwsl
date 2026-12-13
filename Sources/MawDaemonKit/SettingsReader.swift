#if os(macOS)
    import Darwin
    import Foundation
    import MawCore
    import MawVirtualization
    import MawXPC

    /// Reads the global settings file for the daemon (docs/decisions/0029-settings.md, decision
    /// 4): `~/.mawconfig` for `dev.maw.mawd`, the file that `--settings-file` names for a test
    /// daemon, or none.
    public struct SettingsReader: Sendable {
        /// The largest file that is read.
        public static let largestFile = 64 << 10

        /// The file, or `nil` for a daemon that reads none: one under a label other than
        /// `dev.maw.mawd` without `--settings-file`.
        public let file: URL?
        /// How messages name the file, such as `~/.mawconfig`.
        public let displayName: String
        let host: @Sendable () -> SettingsHost
        /// The home directory whose folders `macShareFolders` names.
        public let shareHome: URL

        public init(
            file: URL?, displayName: String,
            host: @escaping @Sendable () -> SettingsHost = {
                .current(kernelDirectory: MawPaths().kernelDirectory)
            },
            shareHome: URL = FileManager.default.homeDirectoryForCurrentUser
        ) {
            self.file = file
            self.displayName = displayName
            self.host = host
            self.shareHome = shareHome
        }

        /// The reader of a daemon under `label`: `~/.mawconfig` for `dev.maw.mawd`, only
        /// `settingsFile` for any other label, and nothing if that is `nil`.
        public static func forDaemon(
            label: String, settingsFile: URL?, paths: MawPaths = MawPaths(),
            shareHome: URL = FileManager.default.homeDirectoryForCurrentUser,
            kernelDirectory: URL? = nil
        ) -> SettingsReader {
            let kernelDirectory = kernelDirectory ?? paths.kernelDirectory
            let host = { @Sendable in SettingsHost.current(kernelDirectory: kernelDirectory) }
            if label == DaemonInterface.defaultLabel {
                return SettingsReader(
                    file: paths.globalConfigFile, displayName: "~/.mawconfig", host: host,
                    shareHome: shareHome)
            }
            return SettingsReader(
                file: settingsFile,
                displayName: settingsFile?.path(percentEncoded: false) ?? "no settings file",
                host: host, shareHome: shareHome)
        }

        /// Reads and parses the file now. A missing file gives the defaults.
        public func read() -> SettingsFile {
            guard let file else { return SettingsFile() }
            switch Self.contents(of: file) {
            case .missing:
                return SettingsFile()
            case .text(let text):
                var parsed = MawSettings.parse(text, file: displayName, host: host())
                // The folders as they are now; each start checks them again just before the
                // share is built.
                if parsed.errors.isEmpty, parsed.settings.macShare == .folders {
                    for name in parsed.settings.macShareFolders {
                        let url = shareHome.appending(path: name, directoryHint: .notDirectory)
                        if let problem = VMConfiguration.folderProblem(name, at: url) {
                            parsed.errors.append(
                                "\(displayName): macShareFolders: \(problem). Use a folder "
                                    + "directly in your home directory, or remove \(shown(name)) "
                                    + "from the list.")
                        }
                    }
                }
                return parsed
            case .problem(let problem):
                return SettingsFile(errors: ["\(displayName) \(problem)"])
            }
        }

        enum Contents: Equatable {
            case missing
            case text(String)
            case problem(String)
        }

        /// The file's text, read without blocking, so that a FIFO in its place cannot hang the
        /// daemon, and only if the file that was opened is a regular file of at most
        /// `largestFile` bytes and valid UTF-8. A symbolic link to such a file is read.
        static func contents(of file: URL) -> Contents {
            let descriptor = open(
                file.path(percentEncoded: false), O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
            guard descriptor >= 0 else {
                let error = errno
                if error == ENOENT || error == ENOTDIR { return .missing }
                return .problem(
                    "cannot be read: \(String(cString: strerror(error))). Check its permissions.")
            }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else {
                return .problem("cannot be read: \(String(cString: strerror(errno))).")
            }
            guard info.st_mode & S_IFMT == S_IFREG else {
                return .problem("is not a regular file. Replace it with a text file, or remove it.")
            }
            guard info.st_size <= largestFile else {
                return .problem(
                    "has \(info.st_size) bytes; maw reads at most \(largestFile). Remove what it "
                        + "does not need.")
            }
            var bytes = [UInt8](repeating: 0, count: largestFile + 1)
            var count = 0
            while count < bytes.count {
                let read = bytes.withUnsafeMutableBytes {
                    Darwin.read(descriptor, $0.baseAddress! + count, $0.count - count)
                }
                if read < 0 {
                    if errno == EINTR { continue }
                    return .problem("cannot be read: \(String(cString: strerror(errno))).")
                }
                if read == 0 { break }
                count += read
            }
            guard count <= largestFile else {
                return .problem(
                    "has more than \(largestFile) bytes; maw reads at most \(largestFile). Remove "
                        + "what it does not need.")
            }
            guard let text = String(bytes: bytes[..<count], encoding: .utf8) else {
                return .problem("is not valid UTF-8 text. Save it as UTF-8.")
            }
            return .text(text)
        }
    }
#endif
