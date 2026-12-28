import Darwin
import Foundation
import MawCore
import MawProtocol
import Testing
import UniformTypeIdentifiers

@testable import MawMacFiles

/// docs/decisions/0026-clipboard-and-open.md, decision 4, against the type database of the
/// Mac that runs the tests.
@Suite struct RefusedTypesTests {
    /// Every identifier in the table is one that the system declares, so that a renamed or
    /// dropped type fails here instead of passing everything.
    @Test func namesOnlyDeclaredTypes() {
        for (kind, identifiers) in RefusedTypes.table {
            for identifier in identifiers {
                #expect(UTType(identifier)?.isDeclared == true, "\(kind): \(identifier)")
            }
        }
    }

    /// Packages, which are directories on disk.
    @Test(arguments: [
        ("app", OpenRefusedKind.bundle), ("workflow", .bundle), ("action", .bundle),
        ("prefPane", .bundle), ("bundle", .bundle), ("plugin", .bundle), ("kext", .bundle),
        ("saver", .bundle), ("appex", .bundle), ("systemextension", .bundle), ("dext", .bundle),
        ("pkg", .installer), ("mpkg", .installer), ("pkpass", .walletPass),
        ("sparsebundle", .diskImage),
    ])
    func refusesEachPackageByItsExtension(_ ext: String, _ kind: OpenRefusedKind) {
        #expect(RefusedTypes.kind(ofExtension: ext, isDirectory: true) == kind, "\(ext)")
        #expect(
            RefusedTypes.kind(ofExtension: ext.uppercased(), isDirectory: true) == kind, "\(ext)")
    }

    /// Regular files.
    @Test(arguments: [
        ("app", OpenRefusedKind.bundle),
        ("command", .terminalFile), ("tool", .terminalFile), ("terminal", .terminalFile),
        ("pkg", .installer), ("mpkg", .installer), ("dmg", .diskImage),
        ("webloc", .locationFile), ("inetloc", .locationFile), ("fileloc", .locationFile),
        ("url", .locationFile), ("mobileconfig", .profile), ("configprofile", .profile),
        ("provisionprofile", .profile), ("mobileprovision", .profile),
        ("networkconnect", .profile), ("shortcut", .shortcut), ("wflow", .shortcut),
        ("pkpass", .walletPass), ("pkpasses", .walletPass), ("jar", .executable),
        ("ipa", .executable),
    ])
    func refusesEachFileTypeByItsExtension(_ ext: String, _ kind: OpenRefusedKind) {
        #expect(RefusedTypes.kind(ofExtension: ext, isDirectory: false) == kind, "\(ext)")
        #expect(
            RefusedTypes.kind(ofExtension: ext.uppercased(), isDirectory: false) == kind, "\(ext)")
    }

    /// A Finder alias has no extension; Launch Services' content type names it.
    @Test func refusesAFinderAlias() throws {
        let alias = try #require(UTType("com.apple.alias-file"))
        #expect(RefusedTypes.kind(of: alias) == .locationFile)
    }

    /// Every identifier of the table names a type of its own kind (decision 3's classes
    /// included): one test per identifier.
    @Test(
        arguments: RefusedTypes.table.flatMap { entry in
            entry.identifiers.map { (entry.kind, $0) }
        })
    func refusesEachIdentifierAsItsKind(_ kind: OpenRefusedKind, _ identifier: String) throws {
        let type = try #require(UTType(identifier), "\(identifier)")
        #expect(type.isDeclared, "\(identifier)")
        #expect(RefusedTypes.kind(of: type) == kind, "\(identifier)")
    }

    /// The classes of decision 3, by the extensions of their files.
    @Test(arguments: [
        ("cer", OpenRefusedKind.certificate), ("crt", .certificate), ("der", .certificate),
        ("pem", .certificate), ("p12", .certificate), ("pfx", .certificate),
        ("keychain", .certificate), ("keychain-db", .certificate), ("cert", .certificate),
        ("p7", .certificate), ("p7b", .certificate), ("p7c", .certificate),
        ("p7m", .certificate), ("p7r", .certificate), ("p7s", .certificate),
        ("p10", .certificate), ("pkcs12", .certificate), ("ttf", .font), ("otf", .font),
        ("ttc", .font), ("otc", .font), ("dfont", .font), ("suit", .font), ("sfont", .font),
        ("ics", .calendar), ("vcs", .calendar), ("vcal", .calendar), ("vcf", .contact),
        ("vcard", .contact), ("abcdp", .contact), ("abcdg", .contact), ("abbu", .contact),
        ("ldif", .contact), ("ldi", .contact), ("persistentcardmodel", .contact),
        ("epub", .book), ("ibooks", .book), ("aa", .book), ("aax", .book), ("m4b", .book),
    ])
    func refusesDecision3sClassesByExtension(_ ext: String, _ kind: OpenRefusedKind) {
        #expect(RefusedTypes.kind(ofExtension: ext, isDirectory: false) == kind, "\(ext)")
        #expect(
            RefusedTypes.kind(ofExtension: ext.uppercased(), isDirectory: false) == kind, "\(ext)")
    }

    /// Books and Calendar's backups stored as folders.
    @Test(arguments: [
        ("epub", OpenRefusedKind.book), ("ibooks", .book), ("icbu", .calendar),
    ])
    func refusesDecision3sPackages(_ ext: String, _ kind: OpenRefusedKind) {
        #expect(RefusedTypes.kind(ofExtension: ext, isDirectory: true) == kind, "\(ext)")
    }

    /// A Keynote document saved as one file is a document, not a key: it is opened.
    @Test func opensAKeynoteFile() {
        #expect(RefusedTypes.kind(ofExtension: "key", isDirectory: false) == nil)
        #expect(RefusedTypes.kind(ofExtension: "KEY", isDirectory: false) == nil)
    }

    @Test(arguments: [
        "txt", "pdf", "png", "jpg", "html", "md", "swift", "sh", "py", "json", "zip", "mp4",
        "docx", "csv", "scpt", "rtf", "webarchive", "pages", "key", "numbers",
    ])
    func opensCommonDocumentFiles(_ ext: String) {
        #expect(RefusedTypes.kind(ofExtension: ext, isDirectory: false) == nil, "\(ext)")
    }

    /// Decision 13 refuses bundles "and other packages": document packages, such as Pages,
    /// Keynote, and Numbers documents saved as packages and RTFD documents, are packages too,
    /// and are refused.
    @Test(arguments: ["pages", "key", "numbers", "rtfd", "xcodeproj", "playground"])
    func refusesDocumentPackagesAsPackages(_ ext: String) {
        #expect(RefusedTypes.kind(ofExtension: ext, isDirectory: true) == .bundle, "\(ext)")
    }
}

/// The checks of a path to open, in a temporary directory that plays the home directory.
@Suite struct OpenFileCheckTests {
    let home: URL
    let outside: URL

    init() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appending(
            path: "maw-open-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        outside = base.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    var check: OpenFileCheck { OpenFileCheck(home: home.path) }

    /// The real path that the check reports, for a name under the home directory.
    func real(_ name: String) -> String {
        // realpath(3), as the check uses: Foundation's resolvingSymlinksInPath drops /private.
        let resolved = realpath(home.path, nil)!
        defer { free(resolved) }
        return String(cString: resolved) + (name.isEmpty ? "" : "/" + name)
    }

    func write(_ name: String, _ bytes: [UInt8] = Array("text\n".utf8), mode: Int = 0o644)
        throws
    {
        let url = home.appending(path: name)
        try Data(bytes).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    @Test func opensAFileAndAFolderUnderTheHomeDirectory() throws {
        try write("note.txt")
        try FileManager.default.createDirectory(
            at: home.appending(path: "Projects"), withIntermediateDirectories: true)
        #expect(
            check.check(guestPath: "/mnt/mac/note.txt")
                == .success(.file(real("note.txt"), isDirectory: false)))
        #expect(
            check.check(guestPath: "/mnt/mac/Projects")
                == .success(.file(real("Projects"), isDirectory: true)))
        #expect(check.check(guestPath: "/mnt/mac") == .success(.file(real(""), isDirectory: true)))
    }

    /// `off` opens no path; `folders` only paths in a shared folder, also after links are
    /// resolved; `readOnly` shares the whole home directory, and opening counts as reading.
    @Test func opensOnlyWhatTheShareHolds() throws {
        try write("note.txt")
        let projects = home.appending(path: "Projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try write("Projects/plan.txt")
        try FileManager.default.createSymbolicLink(
            atPath: projects.appending(path: "away").path, withDestinationPath: real("note.txt"))
        let off = OpenFileCheck(share: MacShareScope(home: nil))
        #expect(
            off.check(guestPath: "/mnt/mac/note.txt")
                == .failure(OpenRefusal(.notShared, MacShareScope.offReason)))
        let folders = OpenFileCheck(share: MacShareScope(home: home.path, folders: ["Projects"]))
        #expect(
            folders.check(guestPath: "/mnt/mac/Projects/plan.txt")
                == .success(.file(real("Projects/plan.txt"), isDirectory: false)))
        for path in ["/mnt/mac/note.txt", "/mnt/mac", "/mnt/mac/Projects/away"] {
            #expect(
                folders.check(guestPath: path)
                    == .failure(OpenRefusal(.notShared, MacShareScope.foldersReason)), "\(path)")
        }
    }

    /// Names keep their bytes: a name in NFD is opened as itself, beside one in NFC.
    @Test func keepsNonASCIINames() throws {
        let composed = "\u{E7}a\u{11F}.txt"
        let decomposed = "c\u{327}ag\u{306}.txt"
        try write(composed)
        #expect(
            check.check(guestPath: "/mnt/mac/" + composed) != .failure(OpenRefusal(.openNotFound)))
        try write(decomposed)
        guard
            case .success(.file(let path, false)) = check.check(guestPath: "/mnt/mac/" + decomposed)
        else {
            Issue.record("expected the decomposed name to be opened")
            return
        }
        #expect(path.hasSuffix(".txt"))
    }

    /// A name that begins with a combining mark, which makes one character of it and the slash
    /// before it, is opened directly in the home directory and in a shared folder.
    @Test func opensANameThatBeginsWithACombiningMark() throws {
        let name = "\u{301}b.txt"
        try #require(mkdir(real("src"), 0o755) == 0)
        for path in [name, "src/" + name] {
            try #require(FileManager.default.createFile(atPath: real(path), contents: nil))
            #expect(
                check.check(guestPath: "/mnt/mac/" + path)
                    == .success(.file(real(path), isDirectory: false)))
        }
        let folders = OpenFileCheck(share: MacShareScope(home: home.path, folders: ["src"]))
        #expect(
            folders.check(guestPath: "/mnt/mac/src/" + name)
                == .success(.file(real("src/" + name), isDirectory: false)))
    }

    /// The disk holds a shared folder's name with its letters decomposed: its files are opened.
    @Test func opensAFileInASharedFolderWithDecomposedLetters() throws {
        let folder = "Bu\u{308}cher"
        try #require(mkdir(real(folder), 0o755) == 0)
        try #require(
            FileManager.default.createFile(atPath: real(folder + "/plan.txt"), contents: nil))
        let folders = OpenFileCheck(
            share: MacShareScope(home: home.path, folders: ["B\u{FC}cher"]))
        #expect(
            folders.check(guestPath: "/mnt/mac/\(folder)/plan.txt")
                == .success(.file(real(folder + "/plan.txt"), isDirectory: false)))
    }

    /// The home directory leads to the root directory, which has every file of the Mac below it:
    /// nothing is opened.
    @Test func refusesEveryFileWhenTheHomeDirectoryIsTheRoot() throws {
        let link = home.appending(path: "root")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/")
        let root = OpenFileCheck(share: MacShareScope(home: link.path))
        for path in ["/mnt/mac/private/etc/hosts", "/mnt/mac"] {
            #expect(
                root.check(guestPath: path) == .failure(OpenRefusal(.openOutsideHome)), "\(path)")
        }
    }

    @Test func resolvesALinkInsideTheHomeDirectory() throws {
        try write("target.txt")
        try FileManager.default.createSymbolicLink(
            atPath: home.appending(path: "link").path, withDestinationPath: "target.txt")
        #expect(
            check.check(guestPath: "/mnt/mac/link")
                == .success(.file(real("target.txt"), isDirectory: false)))
    }

    @Test func refusesALinkThatResolvesOutside() throws {
        try Data("x".utf8).write(to: outside.appending(path: "secret.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: home.appending(path: "away").path,
            withDestinationPath: outside.appending(path: "secret.txt").path)
        try FileManager.default.createSymbolicLink(
            atPath: home.appending(path: "up").path, withDestinationPath: "../outside")
        #expect(check.check(guestPath: "/mnt/mac/away") == .failure(OpenRefusal(.openOutsideHome)))
        #expect(check.check(guestPath: "/mnt/mac/up") == .failure(OpenRefusal(.openOutsideHome)))
    }

    @Test(arguments: [
        "/tmp/x", "/mnt/macintosh", "/mnt/mac/../etc", "/mnt/mac/./x", "/mnt/mac//x", "relative",
        "/mnt/mac/../\u{301}outside",
    ])
    func refusesWhatIsNotAPathUnderTheShare(_ path: String) {
        #expect(check.check(guestPath: path) == .failure(OpenRefusal(.notShared)))
    }

    @Test func reportsAMissingFile() {
        #expect(check.check(guestPath: "/mnt/mac/none.txt") == .failure(OpenRefusal(.openNotFound)))
        #expect(check.check(guestPath: "/mnt/mac/none/x") == .failure(OpenRefusal(.openNotFound)))
    }

    /// Whatever the extension says.
    @Test func refusesAFileWithAnExecuteBit() throws {
        try write("notes.txt", mode: 0o755)
        try write("run.txt", mode: 0o641)
        #expect(
            check.check(guestPath: "/mnt/mac/notes.txt") == .failure(OpenRefusal(kind: .executable))
        )
        #expect(
            check.check(guestPath: "/mnt/mac/run.txt") == .failure(OpenRefusal(kind: .executable)))
    }

    @Test(
        arguments: [
            [0xCF, 0xFA, 0xED, 0xFE], [0xCE, 0xFA, 0xED, 0xFE], [0xFE, 0xED, 0xFA, 0xCF],
            [0xFE, 0xED, 0xFA, 0xCE], [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF],
        ] as [[UInt8]])
    func refusesAMachOHeader(_ magic: [UInt8]) throws {
        try write("image.png", magic + [0, 0, 0, 2, 1, 2, 3, 4])
        #expect(
            check.check(guestPath: "/mnt/mac/image.png") == .failure(OpenRefusal(kind: .executable))
        )
    }

    @Test(arguments: [
        ("run.command", OpenRefusedKind.terminalFile), ("x.tool", .terminalFile),
        ("x.terminal", .terminalFile), ("x.pkg", .installer), ("x.dmg", .diskImage),
        ("x.webloc", .locationFile), ("x.fileloc", .locationFile), ("x.mobileconfig", .profile),
        ("x.shortcut", .shortcut), ("x.jar", .executable), ("x.url", .locationFile),
        ("cert.pem", .certificate), ("bundle.p7b", .certificate), ("font.ttf", .font),
        ("invite.ics", .calendar), ("card.vcf", .contact), ("old.abbu", .contact),
        ("novel.epub", .book), ("Story.AAX", .book), ("Story.aa", .book), ("Story.M4B", .book),
        ("Replay.PERSISTENTCARDMODEL", .contact),
    ])
    func refusesAFileOfARefusedType(_ name: String, _ kind: OpenRefusedKind) throws {
        try write(name)
        #expect(check.check(guestPath: "/mnt/mac/" + name) == .failure(OpenRefusal(kind: kind)))
    }

    @Test(arguments: ["Tool.app", "Flow.workflow", "Pane.prefPane", "Thing.bundle"])
    func refusesABundle(_ name: String) throws {
        try FileManager.default.createDirectory(
            at: home.appending(path: name).appending(path: "Contents"),
            withIntermediateDirectories: true)
        #expect(check.check(guestPath: "/mnt/mac/" + name) == .failure(OpenRefusal(kind: .bundle)))
    }

    /// A folder that is no package is refused by its extension, as a file is.
    @Test func refusesAFolderWithTheExtensionOfARefusedType() throws {
        try FileManager.default.createDirectory(
            at: home.appending(path: "x.cer"), withIntermediateDirectories: true)
        #expect(
            check.check(guestPath: "/mnt/mac/x.cer") == .failure(OpenRefusal(kind: .certificate)))
    }

    /// The Finder's flag makes any folder a package, whatever its name. Foundation says so twice,
    /// as the folder's package attribute and as its content type.
    @Test func refusesAFolderWithThePackageFlag() throws {
        var folder = home.appending(path: "Papers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(
            check.check(guestPath: "/mnt/mac/Papers")
                == .success(.file(real("Papers"), isDirectory: true)))
        var values = URLResourceValues()
        values.isPackage = true
        try folder.setResourceValues(values)
        #expect(
            check.check(guestPath: "/mnt/mac/Papers") == .failure(OpenRefusal(kind: .bundle)))
        let attributes = OpenFileCheck.attributes(
            of: real("Papers"), descriptor: -1, mode: S_IFDIR | 0o755)
        #expect(attributes.isPackage)
        #expect(attributes.contentType?("com.apple.package") == true)
    }

    /// A Finder alias opens another location. Only its content type names it, which also counts
    /// when its name has the extension of a document.
    @Test(arguments: ["Alias", "notes.txt", "photo.png"])
    func refusesAFinderAliasFile(_ name: String) throws {
        try write("target.txt")
        let bookmark = try home.appending(path: "target.txt").bookmarkData(
            options: .suitableForBookmarkFile)
        try URL.writeBookmarkData(bookmark, to: home.appending(path: name))
        #expect(
            check.check(guestPath: "/mnt/mac/" + name)
                == .failure(OpenRefusal(kind: .locationFile)))
    }

    /// The file that was checked is no longer at its path when the check ends, with nothing or
    /// another file in its place.
    @Test(arguments: [false, true])
    func refusesAFileThatMovesDuringTheCheck(anotherTakesItsPlace: Bool) throws {
        try write("note.txt")
        try write("other.txt")
        let home = self.home
        let moving = OpenFileCheck(MacShareScope(home: home.path)) { path, descriptor, mode in
            let attributes = OpenFileCheck.attributes(
                of: path, descriptor: descriptor, mode: mode)
            #expect(rename(path, home.appending(path: "moved.txt").path) == 0)
            if anotherTakesItsPlace {
                #expect(rename(home.appending(path: "other.txt").path, path) == 0)
            }
            return attributes
        }
        #expect(
            moving.check(guestPath: "/mnt/mac/note.txt")
                == .failure(OpenRefusal(.openFailed, "the file was moved while it was checked")))
        #expect(
            check.check(guestPath: "/mnt/mac/moved.txt")
                == .success(.file(real("moved.txt"), isDirectory: false)))
    }

    /// A link in a pane with the Mac's own shell may name a file or a folder anywhere on the
    /// Mac. The item is what the path leads to.
    @Test func opensAPathOfTheMacOutsideTheHomeDirectory() throws {
        let note = outside.appending(path: "note.txt")
        try Data("text\n".utf8).write(to: note)
        try FileManager.default.createSymbolicLink(
            atPath: home.appending(path: "link").path, withDestinationPath: note.path)
        let folder = try #require(OpenFileCheck.realPath(outside.path))
        for path in [note.path, real("link")] {
            #expect(
                OpenFileCheck.check(macPath: path)
                    == .success(.file(folder + "/note.txt", isDirectory: false)))
        }
        #expect(
            OpenFileCheck.check(macPath: outside.path)
                == .success(.file(folder, isDirectory: true)))
    }

    /// Such a path passes the same examination as one that `xdg-open` names.
    @Test func examinesAPathOfTheMacLikeASharedOne() throws {
        try write("run.txt", mode: 0o755)
        try write("tool.txt", [0xCF, 0xFA, 0xED, 0xFE])
        try write("run.command")
        #expect(
            OpenFileCheck.check(macPath: real("run.txt"))
                == .failure(OpenRefusal(kind: .executable)))
        #expect(
            OpenFileCheck.check(macPath: real("tool.txt"))
                == .failure(OpenRefusal(kind: .executable)))
        #expect(
            OpenFileCheck.check(macPath: real("run.command"))
                == .failure(OpenRefusal(kind: .terminalFile)))
        for name in ["none.txt", "none/x", "run.txt/x"] {
            #expect(
                OpenFileCheck.check(macPath: real(name)) == .failure(OpenRefusal(.openNotFound)))
        }
    }

    /// A Keynote document saved as one file is opened.
    @Test func opensAKeynoteDocumentFile() throws {
        try write("Talk.key", Array("PK\u{3}\u{4}".utf8))
        #expect(
            check.check(guestPath: "/mnt/mac/Talk.key")
                == .success(.file(real("Talk.key"), isDirectory: false)))
    }

    /// Every refusal has a message and a suggestion.
    @Test func describesEachRefusal() {
        for refusal in [
            OpenRefusal(kind: .font), OpenRefusal(.openOutsideHome), OpenRefusal(.openNotFound),
            OpenRefusal(.notShared), OpenRefusal(.openFailed, "no application"),
        ] {
            #expect(refusal.errorDescription?.isEmpty == false)
        }
        #expect(OpenRefusal(kind: .font).recoverySuggestion?.isEmpty == false)
    }

    @Test func refusesAFIFO() throws {
        #expect(mkfifo(home.appending(path: "pipe").path, 0o644) == 0)
        #expect(check.check(guestPath: "/mnt/mac/pipe") == .failure(OpenRefusal(kind: .special)))
    }

    @Test func recognizesTheMachOMagics() {
        #expect(OpenFileCheck.isMachO([0xCF, 0xFA, 0xED, 0xFE]))
        #expect(!OpenFileCheck.isMachO(Array("%PDF".utf8)))
        #expect(!OpenFileCheck.isMachO([0x7F, 0x45, 0x4C, 0x46]))
    }
}
