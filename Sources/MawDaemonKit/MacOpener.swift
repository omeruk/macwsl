#if os(macOS)
    import AppKit
    import CMawSystem
    import Darwin
    import MawCore
    import MawProtocol
    import UniformTypeIdentifiers
    import os

    /// What `xdg-open` opens on the Mac, once checked.
    public enum OpenItem: Equatable, Sendable {
        /// An `http`, `https`, or `mailto` URL, as `OpenTarget` gives it.
        case url(String)
        /// A file's or a folder's real path under the home directory.
        case file(String, isDirectory: Bool)

        /// The word for the log, which never names the URL or the path.
        public var logKind: String {
            switch self {
            case .url: "url"
            case .file(_, let isDirectory): isDirectory ? "folder" : "file"
            }
        }
    }

    /// Opens a checked item on the Mac (docs/decisions/0026-clipboard-and-open.md, decision 4).
    /// Tests give one of their own.
    public protocol MacOpener: Sendable {
        /// `nil` once opened, or Launch Services' reason.
        func open(_ item: OpenItem) async -> String?
    }

    /// Opens through `NSWorkspace`, on the main actor.
    public struct WorkspaceOpener: MacOpener {
        public init() {}

        public func open(_ item: OpenItem) async -> String? {
            let url: URL
            switch item {
            case .url(let text):
                guard let parsed = URL(string: text) else { return "the URL is not valid" }
                url = parsed
            case .file(let path, let isDirectory):
                url = URL(fileURLWithPath: path, isDirectory: isDirectory)
            }
            do {
                _ = try await NSWorkspace.shared.open(
                    url, configuration: NSWorkspace.OpenConfiguration())
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    /// The test daemon's opener (`mawd serve --opener-record <file>`): appends one line of JSON
    /// per item to the file, `{"kind":"url","value":…}` or `{"kind":"file","value":…}`, and
    /// opens nothing.
    public struct RecordingOpener: MacOpener {
        public let path: String
        private let lock = OSAllocatedUnfairLock()

        public init(path: String) {
            self.path = path
        }

        private struct Record: Encodable {
            var kind: String
            var value: String
        }

        public func open(_ item: OpenItem) async -> String? {
            let record: Record
            switch item {
            case .url(let text): record = Record(kind: "url", value: text)
            case .file(let path, _): record = Record(kind: "file", value: path)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(record) else { return "cannot record" }
            let line = Array(data) + [0x0A]
            return lock.withLock { () -> String? in
                let descriptor = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
                guard descriptor >= 0 else {
                    return "cannot record: \(String(cString: strerror(errno)))"
                }
                defer { Darwin.close(descriptor) }
                let written = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                return written == line.count ? nil : "cannot record"
            }
        }
    }

    /// The types that are never opened, by the kind that `openTypeRefused` names, checked by
    /// conformance (docs/decisions/0026-clipboard-and-open.md, decision 4). The more specific
    /// kinds come first: an installer package or a Wallet pass is a package too.
    public enum RefusedTypes {
        public static let table: [(kind: OpenRefusedKind, identifiers: [String])] = [
            (
                .installer,
                [
                    "com.apple.installer-package-archive", "com.apple.installer-package",
                    "com.apple.installer-meta-package",
                ]
            ),
            (.diskImage, ["com.apple.disk-image", "public.disk-image"]),
            (.terminalFile, ["com.apple.terminal.shell-script", "com.apple.terminal.settings"]),
            // Stored URLs (.webloc, .inetloc, .fileloc, and Windows .url files) and Finder
            // aliases, which open another location unchecked.
            (
                .locationFile,
                ["public.stored-url", "com.apple.internet-location", "com.apple.resolvable"]
            ),
            (
                .profile,
                [
                    "com.apple.mobileconfig", "com.apple.configprofile",
                    "com.apple.provisionprofile",
                    "com.apple.mobileprovision", "com.apple.preference.network",
                ]
            ),
            (.shortcut, ["com.apple.shortcut", "com.apple.shortcuts.workflow-file"]),
            (
                .walletPass,
                ["com.apple.pkpass", "com.apple.pkpass-data", "com.apple.pkpasses-data"]
            ),
            // Keychain Access adds certificates and keys to a keychain, and Font Book installs a
            // font, Calendar its events, and Contacts its cards, each after one confirmation;
            // Books copies a book into its library without one.
            (
                .certificate,
                [
                    "public.x509-certificate", "public.x509-printable-encoded-archive",
                    "com.rsa.pkcs-12", "com.apple.keychain",
                ]
            ),
            (.font, ["public.font"]),
            (.calendar, ["public.calendar-event", "com.apple.ical.backup-package"]),
            (
                .contact,
                ["public.contact", "com.apple.addressbook.person", "com.apple.addressbook.group"]
            ),
            (
                .book,
                [
                    "org.idpf.epub-container", "org.idpf.epub-folder", "com.apple.ibooks.epub",
                    "com.apple.ibooks-container", "com.apple.ibooks-folder",
                    "com.audible.aa-audiobook", "com.audible.aax-audiobook",
                    "com.apple.protected-mpeg-4-audio-b",
                ]
            ),
            (
                .bundle,
                [
                    "com.apple.package", "com.apple.bundle", "com.apple.application",
                    "com.apple.plugin", "com.apple.automator-workflow",
                    "com.apple.automator-action",
                    "com.apple.systempreference.prefpane",
                ]
            ),
            // An application conforms to public.executable too, and is named a bundle above.
            (.executable, ["public.executable", "public.unix-executable"]),
        ]

        /// Extensions that an application claims without a declared type, so that no
        /// conformance names them: Keychain Access's PKCS#7 files, certificate requests, and
        /// `.pkcs12` and `.cert` files, and Contacts' archives, LDIF files, and card models, as
        /// Launch Services records the applications' claims on macOS 27.0.1.
        public static let claimedExtensions: [(kind: OpenRefusedKind, extensions: [String])] = [
            (.certificate, ["cert", "p7", "p7b", "p7c", "p7m", "p7r", "p7s", "p10", "pkcs12"]),
            (.contact, ["abbu", "ldi", "ldif", "persistentcardmodel"]),
        ]

        /// The kind that refuses a regular file or a directory with this extension, by every
        /// type that the extension names for it: for a file, the types that conform to
        /// `public.data`, as `UTType(filenameExtension:)` gives them; for a directory, every
        /// type, a package's such as `.bundle`'s or `.plugin`'s included, which that call never
        /// gives.
        public static func kind(ofExtension filenameExtension: String, isDirectory: Bool)
            -> OpenRefusedKind?
        {
            let lowercased = filenameExtension.lowercased()
            for (kind, extensions) in claimedExtensions where extensions.contains(lowercased) {
                return kind
            }
            let types = UTType.types(
                tag: filenameExtension, tagClass: .filenameExtension,
                conformingTo: isDirectory ? nil : .data)
            for (kind, _) in table where types.contains(where: { self.kind(of: $0) == kind }) {
                return kind
            }
            return nil
        }

        /// The kind that refuses `type`, if any.
        public static func kind(of type: UTType) -> OpenRefusedKind? {
            for (kind, identifiers) in table {
                for identifier in identifiers {
                    if let refused = UTType(identifier), type.conforms(to: refused) { return kind }
                }
            }
            return nil
        }
    }

    /// Checks a path that `xdg-open` asks to open, on the Mac
    /// (docs/decisions/0026-clipboard-and-open.md, decision 4): translated from the daemon's own
    /// home directory, resolved with every link, under that directory, and then examined as the
    /// file it opened, not by its name again.
    public struct OpenFileCheck: Sendable {
        /// What the machine shares (docs/decisions/0029-settings.md, decision 13).
        public let share: MacShareScope

        public init(share: MacShareScope) {
            self.share = share
        }

        public init(home: String) {
            self.init(share: MacShareScope(home: home))
        }

        /// The item to open, or why not.
        public func check(guestPath: String) -> Result<OpenItem, OpenRefusal> {
            let macPath: String
            switch share.macPath(forGuestPath: guestPath) {
            case .success(let path): macPath = path
            case .failure(let refusal): return .failure(OpenRefusal(.notShared, refusal.reason))
            }
            guard let home = share.home, let realHome = Self.realPath(home) else {
                return .failure(
                    OpenRefusal(.openFailed, "the Mac's home directory cannot be resolved"))
            }
            guard let resolved = Self.realPath(macPath) else {
                let error = errno
                if error == ENOENT || error == ENOTDIR {
                    return .failure(OpenRefusal(.openNotFound))
                }
                return .failure(OpenRefusal(.openFailed, String(cString: strerror(error))))
            }
            guard resolved == realHome || resolved.hasPrefix(realHome + "/") else {
                return .failure(OpenRefusal(.openOutsideHome))
            }
            // A link in a shared folder that leads out of the shared folders.
            guard share.contains(realPath: resolved, realHome: realHome) else {
                return .failure(OpenRefusal(.notShared, MacShareScope.foldersReason))
            }
            var descriptor: Int32 = -1
            let error = maw_openat(
                AT_FDCWD, resolved, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, &descriptor)
            guard error == 0 else {
                return .failure(OpenRefusal(.openFailed, String(cString: strerror(error))))
            }
            defer { Darwin.close(descriptor) }
            var status = stat()
            guard fstat(descriptor, &status) == 0 else {
                return .failure(OpenRefusal(.openFailed, String(cString: strerror(errno))))
            }
            let isDirectory: Bool
            switch status.st_mode & S_IFMT {
            case S_IFDIR: isDirectory = true
            case S_IFREG: isDirectory = false
            default: return .failure(OpenRefusal(kind: .special))
            }
            let url = URL(fileURLWithPath: resolved, isDirectory: isDirectory)
            if !isDirectory {
                if status.st_mode & 0o111 != 0 { return .failure(OpenRefusal(kind: .executable)) }
                var magic = [UInt8](repeating: 0, count: 4)
                let count = pread(descriptor, &magic, magic.count, 0)
                if count == 4, Self.isMachO(magic) {
                    return .failure(OpenRefusal(kind: .executable))
                }
            }
            let values = try? url.resourceValues(forKeys: [.isPackageKey, .contentTypeKey])
            if isDirectory, values?.isPackage == true {
                return .failure(OpenRefusal(kind: .bundle))
            }
            if !url.pathExtension.isEmpty,
                let kind = RefusedTypes.kind(
                    ofExtension: url.pathExtension, isDirectory: isDirectory)
            {
                return .failure(OpenRefusal(kind: kind))
            }
            if let type = values?.contentType, let kind = RefusedTypes.kind(of: type) {
                return .failure(OpenRefusal(kind: kind))
            }
            // The open file must still be at the path that was checked.
            guard Self.currentPath(descriptor) == resolved else {
                return .failure(OpenRefusal(.openFailed, "the file was moved while it was checked"))
            }
            return .success(.file(resolved, isDirectory: isDirectory))
        }

        /// The Mach-O magics, in the byte order of a file's first four bytes: 32- and 64-bit,
        /// either byte order, and both universal headers, Java class files included.
        static let machOMagics: [[UInt8]] = [
            [0xFE, 0xED, 0xFA, 0xCE], [0xFE, 0xED, 0xFA, 0xCF], [0xCE, 0xFA, 0xED, 0xFE],
            [0xCF, 0xFA, 0xED, 0xFE], [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF],
        ]

        static func isMachO(_ bytes: [UInt8]) -> Bool {
            machOMagics.contains(Array(bytes.prefix(4)))
        }

        static func realPath(_ path: String) -> String? {
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(validatingCString: resolved)
        }

        static func currentPath(_ descriptor: Int32) -> String? {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
            return buffer.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) }
        }
    }

    /// Why an open is refused: the code, and its reason. The guest's client words its own
    /// message from the code; these texts serve the daemon and its tests.
    public struct OpenRefusal: Error, Equatable, Sendable, LocalizedError {
        public var refusal: MacRefusal
        public var reason: String?

        public init(_ refusal: MacRefusal, _ reason: String? = nil) {
            self.refusal = refusal
            self.reason = reason
        }

        public init(kind: OpenRefusedKind) {
            self.init(.openTypeRefused, kind.rawValue)
        }

        public var errorDescription: String? {
            switch refusal {
            case .openTypeRefused:
                "The file is of a type that is not opened: \(reason ?? "refused")."
            case .openOutsideHome: "The file resolves outside the Mac's home directory."
            case .openNotFound: "The file does not exist on the Mac."
            case .notShared:
                reason.map { "The path is not shared: \($0)." } ?? "The path is not under /mnt/mac."
            default: "The file cannot be opened: \(reason ?? refusal.rawValue)."
            }
        }

        public var recoverySuggestion: String? {
            switch refusal {
            case .openTypeRefused: "Open it in a program on the Mac yourself if you trust it."
            case .openOutsideHome, .notShared: "Give a file under the home directory, at /mnt/mac."
            case .openNotFound: "Check the path."
            default: nil
            }
        }
    }
#endif
