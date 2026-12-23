#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

// What the Mac opens for a guest, and why it refuses a file, as pure rules: the daemon's
// `xdg-open` and the terminal app's links decide with them. The macOS module `MawMacFiles`
// reads the file and its types (docs/decisions/0032-mac-file-checks.md).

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

    /// The kind that refuses a type, with `conforms` telling whether the type conforms to an
    /// identifier: the first kind whose identifiers include one that it conforms to.
    public static func kind(conformingTo conforms: (String) -> Bool) -> OpenRefusedKind? {
        for (kind, identifiers) in table where identifiers.contains(where: conforms) {
            return kind
        }
        return nil
    }

    /// The kind that refuses a file with this extension, with `types` the conformance of each
    /// type that the extension names for it: a claimed extension's kind, or else the first
    /// kind of `table` that refuses one of the types.
    public static func kind(ofExtension filenameExtension: String, types: [(String) -> Bool])
        -> OpenRefusedKind?
    {
        let lowercased = filenameExtension.lowercased()
        for (kind, extensions) in claimedExtensions where extensions.contains(lowercased) {
            return kind
        }
        let kinds = types.map { kind(conformingTo: $0) }
        for (kind, _) in table where kinds.contains(kind) {
            return kind
        }
        return nil
    }
}

/// What a check read of a file that it opened, as the refused-type decision takes it. A type
/// is given as its conformance: whether it conforms to an identifier.
public struct OpenFileAttributes {
    public enum Kind: Sendable {
        case regular
        case directory
        /// Neither, such as a FIFO or a device.
        case other
    }

    public var kind: Kind
    /// Whether a regular file has an execute bit.
    public var isExecutable: Bool
    /// Whether a regular file begins with a Mach-O header.
    public var isMachO: Bool
    /// Whether a directory is a package.
    public var isPackage: Bool
    public var pathExtension: String
    /// Each type that the extension names for the file.
    public var extensionTypes: [(String) -> Bool]
    /// The file's own content type, when it could be read.
    public var contentType: ((String) -> Bool)?

    /// No argument has a default: a check that leaves one out does not compile.
    public init(
        kind: Kind, isExecutable: Bool, isMachO: Bool, isPackage: Bool, pathExtension: String,
        extensionTypes: [(String) -> Bool], contentType: ((String) -> Bool)?
    ) {
        self.kind = kind
        self.isExecutable = isExecutable
        self.isMachO = isMachO
        self.isPackage = isPackage
        self.pathExtension = pathExtension
        self.extensionTypes = extensionTypes
        self.contentType = contentType
    }
}

/// The refused-type decision (docs/decisions/0026-clipboard-and-open.md, decision 4).
public enum OpenFileRules {
    /// The kind that refuses `file`, checked in this order: not a regular file or a folder, an
    /// executable or a Mach-O file, a package, the extension's types, the content type.
    public static func refusal(for file: OpenFileAttributes) -> OpenRefusedKind? {
        switch file.kind {
        case .other: return .special
        case .regular where file.isExecutable || file.isMachO: return .executable
        case .directory where file.isPackage: return .bundle
        default: break
        }
        if !file.pathExtension.isEmpty,
            let kind = RefusedTypes.kind(
                ofExtension: file.pathExtension, types: file.extensionTypes)
        {
            return kind
        }
        if let contentType = file.contentType,
            let kind = RefusedTypes.kind(conformingTo: contentType)
        {
            return kind
        }
        return nil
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
