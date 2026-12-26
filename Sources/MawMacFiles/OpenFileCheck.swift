#if os(macOS)
    import CMawSystem
    import Darwin
    import Foundation
    import MawCore
    import MawProtocol
    import UniformTypeIdentifiers

    /// Checks a path that `xdg-open` asks to open, on the Mac
    /// (docs/decisions/0026-clipboard-and-open.md, decision 4): translated from the daemon's own
    /// home directory, resolved with every link, under that directory, and then examined as the
    /// file it opened, not by its name again.
    public struct OpenFileCheck: Sendable {
        /// What the machine shares (docs/decisions/0029-settings.md, decision 13).
        public let share: MacShareScope
        private let inspect: Inspection

        /// Reads the attributes of the open file at a path, from its descriptor and its mode.
        typealias Inspection = @Sendable (String, Int32, mode_t) -> OpenFileAttributes

        public init(share: MacShareScope) {
            self.init(share)
        }

        public init(home: String) {
            self.init(MacShareScope(home: home))
        }

        /// `inspect` is the step before the check that the file is still where it was opened; the
        /// tests move the file in it.
        init(_ share: MacShareScope, inspect: @escaping Inspection = Self.attributes) {
            self.share = share
            self.inspect = inspect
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
            let resolved: String
            switch Self.resolve(macPath) {
            case .success(let path): resolved = path
            case .failure(let refusal): return .failure(refusal)
            }
            // Every file of the Mac is below a home directory that is the root.
            guard realHome != "/", MacPath.names(of: resolved, below: realHome) != nil else {
                return .failure(OpenRefusal(.openOutsideHome))
            }
            // A link in a shared folder that leads out of the shared folders.
            guard share.contains(realPath: resolved, realHome: realHome) else {
                return .failure(OpenRefusal(.notShared, MacShareScope.foldersReason))
            }
            return Self.examine(resolved, inspect: inspect)
        }

        /// The item to open for a path of the Mac, which may lie anywhere on it, or why not. The
        /// terminal app checks a link of a pane with the Mac's own shell with it
        /// (docs/decisions/0033-terminal-escape-policy.md).
        public static func check(macPath: String) -> Result<OpenItem, OpenRefusal> {
            resolve(macPath).flatMap { examine($0, inspect: attributes) }
        }

        private static func resolve(_ path: String) -> Result<String, OpenRefusal> {
            if let resolved = realPath(path) { return .success(resolved) }
            let error = errno
            if error == ENOENT || error == ENOTDIR { return .failure(OpenRefusal(.openNotFound)) }
            return .failure(OpenRefusal(.openFailed, String(cString: strerror(error))))
        }

        /// Examines the file at `resolved`, a path without links, as the file it opened.
        private static func examine(_ resolved: String, inspect: Inspection)
            -> Result<OpenItem, OpenRefusal>
        {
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
            let attributes = inspect(resolved, descriptor, status.st_mode)
            if let kind = OpenFileRules.refusal(for: attributes) {
                return .failure(OpenRefusal(kind: kind))
            }
            // The open file must still be at the path that was checked.
            guard currentPath(descriptor) == resolved else {
                return .failure(OpenRefusal(.openFailed, "the file was moved while it was checked"))
            }
            return .success(.file(resolved, isDirectory: attributes.kind == .directory))
        }

        /// What the refused-type decision needs of the open file at `path`. The decision refuses
        /// what is neither a regular file nor a folder by its kind alone, so nothing is read of it.
        static func attributes(
            of path: String, descriptor: Int32, mode: mode_t
        ) -> OpenFileAttributes {
            let isDirectory: Bool
            switch mode & S_IFMT {
            case S_IFDIR: isDirectory = true
            case S_IFREG: isDirectory = false
            default:
                return OpenFileAttributes(
                    kind: .other, isExecutable: false, isMachO: false, isPackage: false,
                    pathExtension: "", extensionTypes: [], contentType: nil)
            }
            let url = URL(fileURLWithPath: path, isDirectory: isDirectory)
            var isMachO = false
            if !isDirectory {
                var magic = [UInt8](repeating: 0, count: 4)
                let count = pread(descriptor, &magic, magic.count, 0)
                isMachO = count == 4 && Self.isMachO(magic)
            }
            let values = try? url.resourceValues(forKeys: [.isPackageKey, .contentTypeKey])
            let extensionTypes =
                url.pathExtension.isEmpty
                ? []
                : RefusedTypes.types(ofExtension: url.pathExtension, isDirectory: isDirectory)
            return OpenFileAttributes(
                kind: isDirectory ? .directory : .regular,
                isExecutable: !isDirectory && mode & 0o111 != 0,
                isMachO: isMachO,
                isPackage: isDirectory && values?.isPackage == true,
                pathExtension: url.pathExtension,
                extensionTypes: extensionTypes.map(RefusedTypes.conformance),
                contentType: values?.contentType.map(RefusedTypes.conformance))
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
            return buffer.withUnsafeMutableBufferPointer { bytes in
                guard let path = bytes.baseAddress, fcntl(descriptor, F_GETPATH, path) == 0
                else { return nil }
                return String(validatingCString: path)
            }
        }
    }

    extension RefusedTypes {
        /// The kind that refuses a regular file or a directory with this extension, by every
        /// type that the extension names for it: for a file, the types that conform to
        /// `public.data`, as `UTType(filenameExtension:)` gives them; for a directory, every
        /// type, a package's such as `.bundle`'s or `.plugin`'s included, which that call never
        /// gives.
        public static func kind(ofExtension filenameExtension: String, isDirectory: Bool)
            -> OpenRefusedKind?
        {
            kind(
                ofExtension: filenameExtension,
                types: types(ofExtension: filenameExtension, isDirectory: isDirectory).map(
                    conformance))
        }

        /// The kind that refuses `type`, if any.
        public static func kind(of type: UTType) -> OpenRefusedKind? {
            kind(conformingTo: conformance(type))
        }

        static func types(ofExtension filenameExtension: String, isDirectory: Bool) -> [UTType] {
            UTType.types(
                tag: filenameExtension, tagClass: .filenameExtension,
                conformingTo: isDirectory ? nil : .data)
        }

        /// Whether `type` conforms to the type of an identifier; a type that this Mac does not
        /// declare is not conformed to.
        static func conformance(_ type: UTType) -> (String) -> Bool {
            { identifier in UTType(identifier).map { type.conforms(to: $0) } ?? false }
        }
    }
#endif
