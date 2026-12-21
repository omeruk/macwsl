import Darwin
import Foundation
import MawCore
import Testing

/// `macShare` and `macShareFolders` (docs/decisions/0029-settings.md, decisions 10 to 14) on the
/// test distribution. The test daemon shares a directory of the run's own in the log directory
/// (`--mac-share-home`), never the owner's home directory, and reads its own settings file.
@Suite(
    .tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized,
    .timeLimit(.minutes(20)))
struct ShareIntegrationTests {
    let maw: MawIntegration
    /// The directory that the test daemon shares: `alpha` and `beta`, a file at its top, and a
    /// link to `alpha`. `alpha` holds a file and a link to the file at the top.
    let home: URL

    init() throws {
        maw = try MawIntegration()
        home = maw.logDirectory.appending(path: "share-home", directoryHint: .isDirectory)
        let manager = FileManager.default
        for folder in ["alpha", "beta"] {
            try manager.createDirectory(
                at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data("top\n".utf8).write(to: home.appending(path: "top.txt"))
        try Data("plan\n".utf8).write(to: home.appending(path: "alpha/plan.txt"))
        for (link, target) in [("linked", "alpha"), ("alpha/away", "top.txt")] {
            let url = home.appending(path: link)
            if (try? manager.destinationOfSymbolicLink(atPath: url.path)) == nil {
                try manager.createSymbolicLink(
                    at: url, withDestinationURL: home.appending(path: target))
            }
        }
    }

    var homePath: String {
        // As mawd standardizes --mac-share-home: no double or trailing slash.
        let path = home.standardizedFileURL.path(percentEncoded: false)
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Runs `body` with the test daemon sharing `home` under `settings`, with the recording
    /// opener and an unlocked session; afterwards, also when `body` throws, the distribution
    /// is stopped and the daemon registered again as scripts/integration-test.sh does.
    func withShare(_ settings: String, _ body: () async throws -> Void) async throws {
        _ = try await maw.run(["--terminate", maw.distribution, "--force"])
        try Data(settings.utf8).write(to: maw.settingsFile)
        try maw.setSession("unlocked")
        try? FileManager.default.removeItem(at: maw.openerRecord)
        try await maw.registerDaemon(["--mac-share-home", homePath])
        defer {
            try? FileManager.default.removeItem(at: maw.settingsFile)
            try? maw.setSession(nil)
            try? maw.reinstallDaemon()
        }
        try await body()
        _ = try await maw.run(["--terminate", maw.distribution, "--force"])
    }

    func text(_ result: DebugBootProcess.Result) -> String {
        "status \(result.status): \(result.output)\(result.standardError)"
    }

    /// `readOnly`: the guest mounts `/mnt/mac` read-only, a write fails as on a read-only file
    /// system, and a read works.
    @Test func mountsTheShareReadOnly() async throws {
        try await withShare("[maw]\nmacShare = readOnly\n") {
            let result = try await maw.guestShell(
                """
                findmnt -no OPTIONS /mnt/mac | cut -d, -f1
                touch /mnt/mac/alpha/written 2>&1; echo "t=$?"
                cat /mnt/mac/alpha/plan.txt
                """, root: true)
            #expect(result.output.hasPrefix("ro\n"), "\(text(result))")
            #expect(
                result.output.contains(
                    "touch: cannot touch '/mnt/mac/alpha/written': Read-only file system\nt=1\n"),
                "\(text(result))")
            #expect(result.output.hasSuffix("plan\n"), "\(text(result))")
            #expect(try await maw.machineRow().hasSuffix(" read-only"))
            let status = try await maw.run(["--status"])
            #expect(
                status.output.contains("The switches do not hold: Mac programs are on for "),
                "\(status.output)")
        }
    }

    /// `off`: no `/mnt/mac`; `mawpath` and `--cd` say why; a Mac program starts in the home
    /// directory, the documented fallback.
    @Test func sharesNothingWithOff() async throws {
        try await withShare("[maw]\nmacShare = off\n") {
            let result = try await maw.guestShell(
                """
                findmnt /mnt/mac > /dev/null; echo "f=$?"
                mawpath '\(homePath)/alpha'; echo "m=$?"
                cd /tmp && mac /bin/pwd
                """)
            #expect(result.output.hasPrefix("f=1\nm=1\n"), "\(text(result))")
            #expect(
                result.standardError.contains(
                    "mawpath: the Mac share is off in this machine (macShare = off in "
                        + "~/.mawconfig on the Mac), so Linux has no Mac paths"),
                "\(text(result))")
            #expect(result.output.hasSuffix(NSHomeDirectory() + "\n"), "\(text(result))")
            #expect(try await maw.machineRow().hasSuffix(" off"))
            let given = try await maw.session(
                ["--cd", NSHomeDirectory() + "/Library", "-e", "true"])
            #expect(given.status == 1, "\(text(given))")
            #expect(
                given.standardError.contains(
                    "is not available in Linux: the Mac share is off (macShare = off in "
                        + "~/.mawconfig)."),
                "\(text(given))")
        }
    }

    /// `folders`: only the named folder, read-write; `mawpath`, Mac programs, and `open` reach
    /// nothing else, also through a link in the shared folder.
    @Test func sharesOnlyTheNamedFolders() async throws {
        let token = UInt32.random(in: 100_000...999_999)
        try await withShare("[maw]\nmacShare = folders\nmacShareFolders = alpha\n") {
            let result = try await maw.guestShell(
                """
                ls /mnt/mac
                touch /mnt/mac/alpha/written-\(token); echo "t=$?"
                mawpath '\(homePath)/beta'; echo "m=$?"
                cd /mnt/mac/alpha && mac /bin/pwd
                xdg-open /mnt/mac/alpha/plan.txt; echo "o=$?"
                xdg-open /mnt/mac/alpha/away; echo "a=$?"
                rm /mnt/mac/alpha/written-\(token)
                """)
            let lines = result.output.split(separator: "\n").map(String.init)
            #expect(lines.prefix(3) == ["alpha", "t=0", "m=1"], "\(text(result))")
            #expect(lines.dropFirst(3).first?.hasSuffix("/share-home/alpha") == true)
            #expect(lines.suffix(2) == ["o=0", "a=4"], "\(text(result))")
            #expect(
                result.standardError.contains(
                    "mawpath: \(homePath)/beta is not in a folder that the Mac shares"),
                "\(text(result))")
            #expect(
                result.standardError.contains(
                    "xdg-open: /mnt/mac/alpha/away: the Mac shares only the folders that "
                        + "macShareFolders names in ~/.mawconfig on the Mac"),
                "\(text(result))")
            let opened = try maw.openRecords()
            #expect(opened.count == 1 && opened[0].value.hasSuffix("/alpha/plan.txt"), "\(opened)")
            #expect(try await maw.machineRow().hasSuffix(" folders"))
            let status = try await maw.run(["--status"])
            #expect(
                status.output.contains("maw cannot guarantee the switches with macShare = folders"),
                "\(status.output)")
        }
    }

    /// A missing folder and a link refuse the start, each named.
    @Test func refusesAMissingFolderAndALink() async throws {
        // A folder that mawd may not read, by its permissions: the start's check reports it
        // as macOS's privacy protection would be, without a protected folder of the owner's.
        let closed = home.appending(path: "closed")
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: closed.path)
        }
        for (name, problem) in [
            ("missing", "macShareFolders: \(homePath)/missing does not exist."),
            (
                "linked",
                "macShareFolders: \(homePath)/linked is a symbolic link; maw shares only folders."
            ),
            (
                "closed",
                "mawd cannot read \(homePath)/closed, which macShareFolders names in ~/.mawconfig"
            ),
        ] {
            try await withShare("[maw]\nmacShare = folders\nmacShareFolders = \(name)\n") {
                let refused = try await maw.session(["-e", "true"])
                #expect(refused.status == 1, "\(text(refused))")
                #expect(refused.standardError.contains(problem), "\(text(refused))")
                #expect(try await maw.machineRow() == "")
            }
        }
    }

    /// A running machine keeps the share that it started with; `--status` shows it and says
    /// that the machine runs with earlier settings.
    @Test func keepsTheEarlierShareUntilTheNextStart() async throws {
        try await withShare("[maw]\nmacShare = readOnly\n") {
            #expect(try await maw.session(["-e", "true"]).status == 0)
            try Data("[maw]\nmacShare = readWrite\n".utf8).write(to: maw.settingsFile)
            #expect(try await maw.machineRow().hasSuffix(" read-only"))
            let status = try await maw.run(["--status"])
            #expect(
                status.output.contains("\(maw.distribution) runs with earlier settings than "),
                "\(status.output)")
            #expect(status.output.contains("The switches do not hold:"), "\(status.output)")
        }
    }
}
