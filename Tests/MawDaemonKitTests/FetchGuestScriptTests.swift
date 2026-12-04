import CryptoKit
import Foundation
import MawTestSupport
import Testing

/// `scripts/fetch-guest.sh`, run against a stand-in for the GitHub CLI and a temporary git
/// repository, never against GitHub or the Mac's kernel directory. It checks which Guest run the
/// script selects, when it accepts or refuses a run whose commit differs from HEAD, and that a
/// refusal leaves the installed files as they were.
///
/// The stand-in for gh applies the script's filter with /usr/bin/jq, which macOS includes from
/// macOS 15; without it the suite is skipped. The tests run one at a time, since each starts many
/// processes, and suites that measure time run beside them.
@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/jq")), .serialized)
struct FetchGuestScriptTests {
    static let repositoryRoot = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // MARK: Selection

    @Test func installsTheRunOfHEAD() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.publishArtifact(of: 7, commit: head)
        try sandbox.installOldFiles()
        // Changes outside the Guest paths do not matter.
        try sandbox.write("changed", to: "docs/notes.md")
        try sandbox.write("new", to: "Sources/MawDaemonKit/New.swift")

        let run = try await sandbox.fetch()
        #expect(run.status == 0, "\(run)")
        #expect(
            run.lines.first
                == "fetch-guest: run 7 on 'main', commit \(head.prefix(12)), 2026-12-04T10:00:00Z")
        #expect(!run.output.contains("ancestor"), "\(run)")
        #expect(run.output.contains("fetch-guest: installed and verified in"), "\(run)")
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 7))
        let listings = try sandbox.ghCalls().filter { $0.hasPrefix("api ") }
        #expect(listings.count == 1)
        for listing in listings {
            #expect(listing.hasPrefix("api --method GET "), "\(listing)")
            #expect(listing.contains("-f branch=main"), "\(listing)")
        }
    }

    @Test func skipsNewerRunsThatDidNotSucceed() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [
            [
                FakeRun(id: 11, commit: head, status: "in_progress", conclusion: nil),
                FakeRun(id: 10, commit: head, status: "queued", conclusion: nil),
                FakeRun(id: 9, commit: head, conclusion: "failure"),
                FakeRun(id: 8, commit: head, conclusion: "cancelled"),
                FakeRun(id: 7, commit: head),
            ]
        ])
        try sandbox.publishArtifact(of: 7, commit: head)

        let run = try await sandbox.fetch()
        #expect(run.status == 0, "\(run)")
        #expect(run.lines.first?.hasPrefix("fetch-guest: run 7 on 'main'") == true, "\(run)")
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 7))
    }

    @Test func findsAnOlderSuccessOnALaterPage() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [
            [
                FakeRun(id: 12, commit: head, conclusion: "failure"),
                FakeRun(id: 11, commit: head, conclusion: "failure"),
            ],
            [FakeRun(id: 10, commit: head, conclusion: "failure"), FakeRun(id: 7, commit: head)],
        ])
        try sandbox.publishArtifact(of: 7, commit: head)

        let run = try await sandbox.fetch()
        #expect(run.status == 0, "\(run)")
        #expect(run.lines.first?.hasPrefix("fetch-guest: run 7 on 'main'") == true, "\(run)")
        let pages = try sandbox.ghCalls().filter { $0.hasPrefix("api ") }
            .compactMap { $0.split(separator: " ").last(where: { $0.hasPrefix("page=") }) }
        #expect(pages == ["page=1", "page=2"])
    }

    @Test(arguments: [FakeRun.Origin.fork, .noHeadRepository])
    func skipsARunOfAnotherRepository(_ origin: FakeRun.Origin) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [
            [FakeRun(id: 9, commit: head, origin: origin), FakeRun(id: 7, commit: head)]
        ])
        try sandbox.publishArtifact(of: 9, commit: head)
        try sandbox.publishArtifact(of: 7, commit: head)

        let run = try await sandbox.fetch()
        #expect(run.status == 0, "\(run)")
        #expect(run.lines.first?.hasPrefix("fetch-guest: run 7 on 'main'") == true, "\(run)")
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 7))
    }

    /// A newer successful run that is ahead of HEAD, on another line of history, or missing is
    /// skipped, and the newest that HEAD contains is installed.
    @Test(arguments: ["ahead", "diverged", "missing"])
    func installsAnOlderRunThatHEADContains(_ relation: String) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        var newer = String(String(repeating: "0123456789abcdef", count: 3).prefix(40))
        var arguments: [String] = []
        var head = base
        var expected = [
            "fetch-guest: run 7 on 'main', commit \(base.prefix(12)), 2026-12-04T10:00:00Z"
        ]
        switch relation {
        case "ahead":
            try await sandbox.git("switch", "-q", "-c", "ahead")
            newer = try await sandbox.commitChange(to: "Guest/kernel/config")
            try await sandbox.git("switch", "-q", "main")
            expected.append(
                "fetch-guest: skipped the newer successful run 9 of \(newer.prefix(12)), which is "
                    + "ahead of HEAD.")
        case "diverged":
            // The owner's case: a branch from main, while main has moved on with a Guest change.
            newer = try await sandbox.commitChange(to: "Guest/kernel/config")
            try await sandbox.git("switch", "-q", "-c", "feature", base)
            head = try await sandbox.commitChange(to: "docs/notes.md")
            arguments = ["main"]
            expected.append(
                "fetch-guest: 'main' is not the checked-out branch, 'feature'; its run is checked "
                    + "against HEAD \(head.prefix(12)) all the same.")
            expected.append(
                "fetch-guest: skipped the newer successful run 9 of \(newer.prefix(12)), which is "
                    + "on another line of history.")
            expected.append(
                text(
                    "fetch-guest: run 7 built \(base.prefix(12)), an ancestor of HEAD ",
                    "\(head.prefix(12)); no path that the Guest workflow builds from changed ",
                    "between them, so its files match HEAD."))
        default:
            expected.append(
                "fetch-guest: skipped the newer successful run 9 of \(newer.prefix(12)), which is "
                    + "not in this repository.")
        }
        try sandbox.publish(pages: [[FakeRun(id: 9, commit: newer), FakeRun(id: 7, commit: base)]])
        try sandbox.publishArtifact(of: 9, commit: newer)
        try sandbox.publishArtifact(of: 7, commit: base)

        let run = try await sandbox.fetchWith(arguments)
        #expect(run.status == 0, "\(run)")
        #expect(Array(run.lines.prefix(expected.count)) == expected, "\(run)")
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 7))
    }

    /// After a rebase, the newest successful run is on the old line of history; the advice is to
    /// wait for the run of the new HEAD.
    @Test func namesTheRunOfARebasedHEAD() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        try await sandbox.git("switch", "-q", "-c", "old")
        let old = try await sandbox.commitChange(to: "docs/notes.md")
        try await sandbox.git("switch", "-q", "main")
        let head = try await sandbox.commitChange(to: "docs/other.md")
        try sandbox.publish(pages: [
            [
                FakeRun(id: 50, commit: head, status: "in_progress", conclusion: nil),
                FakeRun(id: 40, commit: old),
            ]
        ])
        try sandbox.publishArtifact(of: 40, commit: old)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the newest successful Guest run on 'main', 40, built ",
                    "\(old.prefix(12)), which is on another line of history than HEAD ",
                    "\(head.prefix(12)). No other successful run was built from HEAD or an ",
                    "ancestor of it (2 runs listed). Guest run 50 of \(head.prefix(12)), which ",
                    "includes \(base.prefix(12)), is in_progress: wait for it ",
                    "(https://github.com/owner/repo/actions/runs/50), then try again."))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// With another branch's run ahead of HEAD, pulling the checked-out branch would not help.
    @Test func refusesAnotherBranchsRunAheadOfHEAD() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        let ahead = try await sandbox.commitChange(to: "docs/notes.md")
        try await sandbox.git("switch", "-q", "-c", "feature", head)
        try sandbox.publish(pages: [[FakeRun(id: 9, commit: ahead)]])
        try sandbox.publishArtifact(of: 9, commit: ahead)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch("main")
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the newest successful Guest run on 'main', 9, built ",
                    "\(ahead.prefix(12)), which is ahead of HEAD \(head.prefix(12)). No other ",
                    "successful run was built from HEAD or an ancestor of it (1 run listed). ",
                    "Check out 'main' and run 'git pull --ff-only', or run ",
                    "scripts/fetch-guest.sh feature."))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// A run of a commit after HEAD that includes the change counts too: the advice is to pull
    /// and wait for it.
    @Test func namesARunAheadOfHEADThatIncludesTheChange() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        let changed = try await sandbox.commitChange(to: "Guest/kernel/config")
        try await sandbox.git("switch", "-q", "-c", "teammate")
        let later = try await sandbox.commitChange(to: "docs/notes.md")
        try await sandbox.git("switch", "-q", "main")
        try sandbox.publish(pages: [
            [
                FakeRun(id: 60, commit: later, status: "in_progress", conclusion: nil),
                FakeRun(id: 59, commit: changed, conclusion: "cancelled"),
                FakeRun(id: 7, commit: base),
            ]
        ])
        try sandbox.publishArtifact(of: 7, commit: base)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last?.hasSuffix(
                text(
                    "Guest run 60 of \(later.prefix(12)), which includes \(changed.prefix(12)), ",
                    "is in_progress: wait for it (https://github.com/owner/repo/actions/runs/60), ",
                    "run 'git pull --ff-only', then try again."))
                == true, "\(run)")
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func reportsAListingErrorOnALaterPageAsAFailure() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [[FakeRun(id: 9, commit: head, conclusion: "failure")]])
        try sandbox.write(
            "gh: HTTP 502: Bad Gateway\n", to: "pages/2.error", in: sandbox.fake)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: could not list the Guest workflow's runs on branch 'main' ",
                    "(page 2)."))
        #expect(!run.output.contains("no successful"), "\(run)")
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func refusesWhenNoRunSucceededInTenPages() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(
            pages: (1...11).map { [FakeRun(id: 100 - $0, commit: head, conclusion: "failure")] })
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: none of the newest 10 Guest workflow runs on branch 'main' ",
                    "succeeded in this repository. Guest run 99 of \(head.prefix(12)), which ",
                    "includes \(head.prefix(12)), ended with 'failure': look at ",
                    "https://github.com/owner/repo/actions/runs/99."))
        #expect(try sandbox.ghCalls().filter { $0.hasPrefix("api ") }.count == 10)
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    // MARK: The run's commit against HEAD

    @Test func acceptsAnAncestorWithNoGuestPathChange() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        try sandbox.write("more", to: "docs/notes.md")
        try sandbox.write("daemon", to: "Sources/MawDaemonKit/X.swift")
        try sandbox.write("near miss", to: "Sources/MawCoreExtra/X.swift")
        try sandbox.write("near miss", to: "Guestbook/x")
        let head = try await sandbox.commit("Change paths the Guest workflow does not watch")
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: base)]])
        try sandbox.publishArtifact(of: 7, commit: base)

        let run = try await sandbox.fetch()
        #expect(run.status == 0, "\(run)")
        #expect(
            run.lines.dropFirst().first
                == text(
                    "fetch-guest: run 7 built \(base.prefix(12)), an ancestor of HEAD ",
                    "\(head.prefix(12)); no path that the Guest workflow builds from changed ",
                    "between them, so its files match HEAD."))
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 7))
    }

    @Test(arguments: [
        "Guest/a/b/c", "Sources/MawCore/X.swift", "Package.swift", "scripts/fetch-guest.sh",
    ])
    func refusesAnAncestorWithAGuestPathChange(_ path: String) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        try sandbox.append("\n# changed\n", to: path)
        let changed = try await sandbox.commit("Change \(path)")
        let head = try await sandbox.commitChange(to: "docs/notes.md")
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: base)]])
        try sandbox.publishArtifact(of: 7, commit: base)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: a path that the Guest workflow builds from changed after the ",
                    "run's commit \(base.prefix(12)): \(path) (last in \(changed.prefix(12))), so ",
                    "the run's files do not match HEAD \(head.prefix(12)). No Guest run on 'main' ",
                    "includes \(changed.prefix(12)): push it and wait for its Guest run, or run ",
                    "'git fetch' and check that its Guest run started; Guest runs start only for ",
                    "pull requests and pushes to main.")
        )
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// The advice names the newest run whose commit includes the change: here a run of a later
    /// commit, while the run of the change itself was cancelled by it.
    @Test(
        arguments: [
            ("in_progress", nil, "is in_progress: wait for it (URL), then try again."),
            ("queued", nil, "is queued: wait for it (URL), then try again."),
            ("completed", "failure", "ended with 'failure': look at URL."),
            ("completed", "cancelled", "ended with 'cancelled': look at URL."),
        ] as [(String, String?, String)])
    func namesTheRunThatIncludesTheChange(
        _ status: String, _ conclusion: String?, _ advice: String
    ) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        let changed = try await sandbox.commitChange(to: "Guest/kernel/config")
        let head = try await sandbox.commitChange(to: "docs/notes.md")
        try sandbox.publish(pages: [
            [
                FakeRun(id: 11, commit: head, status: status, conclusion: conclusion),
                FakeRun(id: 10, commit: changed, conclusion: "cancelled"),
                FakeRun(id: 7, commit: base),
            ]
        ])
        try sandbox.publishArtifact(of: 7, commit: base)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        let url = "https://github.com/owner/repo/actions/runs/11"
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: a path that the Guest workflow builds from changed after the ",
                    "run's commit \(base.prefix(12)): Guest/kernel/config (last in ",
                    "\(changed.prefix(12))), so the run's files do not match HEAD ",
                    "\(head.prefix(12)). Guest run 11 of \(head.prefix(12)), which includes ",
                    "\(changed.prefix(12)), \(advice.replacingOccurrences(of: "URL", with: url))"))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func refusesACommitMissingLocally() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let missing = String(repeating: "0123456789abcdef", count: 3).prefix(40)
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: String(missing))]])
        try sandbox.publishArtifact(of: 7, commit: String(missing))
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the newest successful Guest run on 'main', 7, built ",
                    "0123456789ab, which is not in this repository. No other successful run was ",
                    "built from HEAD or an ancestor of it (1 run listed). Run 'git fetch', then ",
                    "try again."))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func refusesACommitAheadOfHEAD() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try await sandbox.git("switch", "-q", "-c", "ahead")
        let ahead = try await sandbox.commitChange(to: "docs/notes.md")
        try await sandbox.git("switch", "-q", "main")
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: ahead)]])
        try sandbox.publishArtifact(of: 7, commit: ahead)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the newest successful Guest run on 'main', 7, built ",
                    "\(ahead.prefix(12)), which is ahead of HEAD \(head.prefix(12)). No other ",
                    "successful run was built from HEAD or an ancestor of it (1 run listed). ",
                    "Run 'git pull --ff-only', then try again."))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func refusesADivergedCommit() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        try await sandbox.git("switch", "-q", "-c", "side")
        let side = try await sandbox.commitChange(to: "docs/notes.md")
        try await sandbox.git("switch", "-q", "main")
        let head = try await sandbox.commitChange(to: "docs/other.md")
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: side)]])
        try sandbox.publishArtifact(of: 7, commit: side)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the newest successful Guest run on 'main', 7, built ",
                    "\(side.prefix(12)), which is on another line of history than HEAD ",
                    "\(head.prefix(12)). No other successful run was built from HEAD or an ",
                    "ancestor of it (1 run listed). Push HEAD and wait for its Guest run, then ",
                    "try again; Guest runs start only for pull requests and pushes to main."))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func acceptsAnotherBranchsRunWithNoGuestPathChange() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        try await sandbox.git("switch", "-q", "-c", "feature")
        let head = try await sandbox.commitChange(to: "docs/notes.md")
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: base)]])
        try sandbox.publishArtifact(of: 7, commit: base)

        let run = try await sandbox.fetch("main")
        #expect(run.status == 0, "\(run)")
        #expect(
            Array(run.lines.prefix(3)) == [
                "fetch-guest: run 7 on 'main', commit \(base.prefix(12)), 2026-12-04T10:00:00Z",
                text(
                    "fetch-guest: 'main' is not the checked-out branch, 'feature'; its run is ",
                    "checked against HEAD \(head.prefix(12)) all the same."),
                text(
                    "fetch-guest: run 7 built \(base.prefix(12)), an ancestor of HEAD ",
                    "\(head.prefix(12)); no path that the Guest workflow builds from changed ",
                    "between them, so its files match HEAD."),
            ])
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 7))
    }

    /// With another branch's run, the change's own run may belong to any branch, so the advice
    /// names the branch that is checked out instead.
    @Test(arguments: [false, true])
    func refusesAnotherBranchsRunWithAGuestPathChange(detached: Bool) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        try await sandbox.git("switch", "-q", "-c", "feature")
        let head = try await sandbox.commitChange(to: "Guest/kernel/config")
        if detached {
            try await sandbox.git("switch", "-q", "--detach")
        }
        try sandbox.publish(pages: [
            [
                FakeRun(id: 9, commit: head, status: "in_progress", conclusion: nil),
                FakeRun(id: 7, commit: base),
            ]
        ])
        try sandbox.publishArtifact(of: 7, commit: base)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch("main")
        #expect(run.status == 1, "\(run)")
        let reason = text(
            "fetch-guest: a path that the Guest workflow builds from changed after the run's ",
            "commit \(base.prefix(12)): Guest/kernel/config (last in \(head.prefix(12))), so ",
            "the run's files do not match HEAD \(head.prefix(12)).")
        let note =
            detached
            ? text(
                "fetch-guest: HEAD \(head.prefix(12)) is detached; the run of 'main' is checked ",
                "against it.")
            : text(
                "fetch-guest: 'main' is not the checked-out branch, 'feature'; its run is ",
                "checked against HEAD \(head.prefix(12)) all the same.")
        let advice =
            detached
            ? " HEAD is detached: check out the branch whose guest files you want."
            : " Run scripts/fetch-guest.sh feature."
        #expect(run.lines.dropFirst().first == note)
        #expect(run.lines.last == text(reason, advice))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    // MARK: The working tree

    /// Every entry of the real workflow's `&guest-paths` list, read here independently of the
    /// script, counts: an uncommitted change to a path it matches is refused.
    @Test func refusesUncommittedChangesToEveryGuestPath() async throws {
        let entries = try Self.guestPathEntries()
        #expect(entries.count >= 11, "\(entries)")
        #expect(entries.contains("Guest/**"))
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.publishArtifact(of: 7, commit: head)
        try sandbox.installOldFiles()

        // A tracked file changed, and for each entry an untracked or changed file it matches.
        var samples = ["Guest/kernel/config"]
        samples += entries.map { $0.replacingOccurrences(of: "**", with: "a/b/sample.txt") }
        for sample in samples {
            try sandbox.append("\n# uncommitted\n", to: sample)
            let run = try await sandbox.fetch()
            #expect(run.status == 1, "\(sample): \(run)")
            #expect(
                run.lines.last
                    == text(
                        "fetch-guest: these paths that the Guest workflow builds from have ",
                        "uncommitted changes, which no Guest run contains: \(sample) Commit and ",
                        "push them and wait for their Guest run, or stash them, then try again; ",
                        "Guest runs start only for pull requests and pushes to main."),
                "\(sample)")
            try await sandbox.git("stash", "-q", "--include-untracked")
            try await sandbox.git("stash", "drop", "-q")
        }
        #expect(try sandbox.ghCalls().isEmpty)
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// GitHub reads an entry that starts with `!` as an exclusion, which git's pathspecs
    /// would not; the script refuses rather than match it differently.
    @Test func refusesAnExcludedGuestPath() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let workflow = sandbox.repository.appending(path: ".github/workflows/guest.yml")
        let original = try String(contentsOf: workflow, encoding: .utf8)
        let excluding = original.replacingOccurrences(
            of: "      - 'Guest/**'\n", with: "      - 'Guest/**'\n      - '!Guest/docs/**'\n")
        #expect(excluding != original)
        try excluding.write(to: workflow, atomically: true, encoding: .utf8)
        _ = try await sandbox.commit("Exclude a path")
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the paths: &guest-paths list of HEAD's ",
                    ".github/workflows/guest.yml excludes a path with !, which this script ",
                    "cannot match as GitHub does."))
        #expect(try sandbox.ghCalls().isEmpty)
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// GitHub reads blank lines and comments in the list as nothing; the script must read every
    /// entry after them too.
    @Test(arguments: ["Sources/MawProtocol/X.swift", "Package.swift"])
    func readsEveryEntryAfterABlankLineOrAComment(_ path: String) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let workflow = sandbox.repository.appending(path: ".github/workflows/guest.yml")
        let original = try String(contentsOf: workflow, encoding: .utf8)
        let spaced = original.replacingOccurrences(
            of: "      - 'Package.swift'\n",
            with: "\n      - 'Package.swift' # the agent's package\n")
        #expect(spaced != original)
        try spaced.write(to: workflow, atomically: true, encoding: .utf8)
        let base = try await sandbox.commit("Space out the list")
        try sandbox.append("\n// changed\n", to: path)
        let changed = try await sandbox.commit("Change \(path)")
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: base)]])
        try sandbox.publishArtifact(of: 7, commit: base)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last?.hasPrefix(
                text(
                    "fetch-guest: a path that the Guest workflow builds from changed after the ",
                    "run's commit \(base.prefix(12)): \(path) (last in \(changed.prefix(12)))"))
                == true, "\(run)")
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func refusesAGuestPathListItCannotRead() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let workflow = sandbox.repository.appending(path: ".github/workflows/guest.yml")
        let original = try String(contentsOf: workflow, encoding: .utf8)
        let unreadable = original.replacingOccurrences(
            of: "      - 'Sources/MawCore/**'\n", with: "      - 'Sources/Maw Core/**'\n")
        #expect(unreadable != original)
        try unreadable.write(to: workflow, atomically: true, encoding: .utf8)
        let head = try await sandbox.commit("Name a path with a space")
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.publishArtifact(of: 7, commit: head)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: could not read the paths: &guest-paths list of HEAD's ",
                    ".github/workflows/guest.yml."))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// GitHub gives `**` a meaning in any position, and `?`, `+`, and `[ ]` their own; git's
    /// `:(glob)` agrees only on `**` as a whole path component, so the script refuses the rest.
    @Test(arguments: ["Sources/**.swift", "Sources/Maw?ore/**", "Sources/[A-Z]*/**"])
    func refusesAGuestPathItCannotMatch(_ entry: String) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let workflow = sandbox.repository.appending(path: ".github/workflows/guest.yml")
        let original = try String(contentsOf: workflow, encoding: .utf8)
        let changed = original.replacingOccurrences(
            of: "      - 'Guest/**'\n", with: "      - 'Guest/**'\n      - '\(entry)'\n")
        #expect(changed != original)
        try changed.write(to: workflow, atomically: true, encoding: .utf8)
        _ = try await sandbox.commit("Add \(entry)")
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the paths: &guest-paths list of HEAD's ",
                    ".github/workflows/guest.yml has the entry \(entry), whose pattern this ",
                    "script cannot match as GitHub does."))
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// git status leaves out ignored files, but SwiftPM compiles a source file in an ignored
    /// directory such as build/ all the same; ignored files that no build compiles do not count.
    @Test(arguments: ["Frames.swift", "My Frames.swift"])
    func refusesAnIgnoredSourceFileThatABuildCompiles(_ name: String) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.publishArtifact(of: 7, commit: head)
        try sandbox.write("finder\n", to: "Sources/MawCore/.DS_Store")
        try sandbox.write("output\n", to: "Guest/out/Image")
        try sandbox.installOldFiles()

        let accepted = try await sandbox.fetch()
        #expect(accepted.status == 0, "\(accepted)")

        try sandbox.installOldFiles()
        try sandbox.write("// compiled\n", to: "Sources/MawProtocol/build/\(name)")
        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: these paths that the Guest workflow builds from have ",
                    "uncommitted changes, which no Guest run contains: ",
                    "Sources/MawProtocol/build/\(name) Commit and push them and wait for ",
                    "their Guest run, or stash them, then try again; Guest runs start only for ",
                    "pull requests and pushes to main."))
        try sandbox.expectUnchanged()
    }

    @Test func runsThroughASymbolicLink() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.publishArtifact(of: 7, commit: head)
        let link = sandbox.home.appending(path: "fetch-guest")
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: sandbox.repository.appending(path: "scripts/fetch-guest.sh"))

        let run = try await sandbox.fetch(script: link)
        #expect(run.status == 0, "\(run)")
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 7))
    }

    /// A commit missing locally keeps its advice to fetch, even when an older run of HEAD failed.
    @Test func keepsTheFetchAdviceForAMissingCommit() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        let missing = String(String(repeating: "0123456789abcdef", count: 3).prefix(40))
        try sandbox.publish(pages: [
            [FakeRun(id: 9, commit: missing), FakeRun(id: 8, commit: head, conclusion: "failure")]
        ])
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last?.hasSuffix("(2 runs listed). Run 'git fetch', then try again.") == true,
            "\(run)")
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// The API lists runs by creation time, which need not follow the commits: a run created
    /// later for an older commit does not hide a run whose files match HEAD.
    @Test func takesAMatchingRunListedAfterAnOlderCommitsRun() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        let changed = try await sandbox.commitChange(to: "Guest/kernel/config")
        let head = try await sandbox.commitChange(to: "docs/notes.md")
        try sandbox.publish(pages: [
            [FakeRun(id: 9, commit: base), FakeRun(id: 8, commit: changed)]
        ])
        try sandbox.publishArtifact(of: 9, commit: base)
        try sandbox.publishArtifact(of: 8, commit: changed)

        let run = try await sandbox.fetch()
        #expect(run.status == 0, "\(run)")
        #expect(
            Array(run.lines.prefix(3)) == [
                "fetch-guest: run 8 on 'main', commit \(changed.prefix(12)), 2026-12-04T10:00:00Z",
                text(
                    "fetch-guest: skipped the newer successful run 9 of \(base.prefix(12)), ",
                    "whose files do not match HEAD."),
                text(
                    "fetch-guest: run 8 built \(changed.prefix(12)), an ancestor of HEAD ",
                    "\(head.prefix(12)); no path that the Guest workflow builds from changed ",
                    "between them, so its files match HEAD."),
            ], "\(run)")
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 8))
    }

    /// Ignored files outside the Guest paths, and hidden files that SwiftPM never compiles, are
    /// not uncommitted changes, also when no Guest path is outside Guest/.
    @Test(arguments: [false, true])
    func ignoresIgnoredFilesThatNoBuildCompiles(onlyGuestDirectory: Bool) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        if onlyGuestDirectory {
            let workflow = sandbox.repository.appending(path: ".github/workflows/guest.yml")
            var lines = try String(contentsOf: workflow, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false)
            let start = try #require(lines.firstIndex { $0.hasSuffix("paths: &guest-paths") })
            var end = start + 1
            while lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("-")
                || lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("#")
            {
                end += 1
            }
            lines.replaceSubrange((start + 1)..<end, with: ["      - 'Guest/**'"])
            try lines.joined(separator: "\n").write(to: workflow, atomically: true, encoding: .utf8)
        }
        try sandbox.write("// dependency\n", to: ".build/checkouts/dependency/Sources/A.swift")
        try sandbox.write("resource fork\n", to: "Sources/MawCore/._Core.swift")
        let head =
            try await onlyGuestDirectory ? sandbox.commit("Watch Guest/ only") : sandbox.head()
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.publishArtifact(of: 7, commit: head)

        let run = try await sandbox.fetch()
        #expect(run.status == 0, "\(run)")
        #expect(try sandbox.installedFiles() == sandbox.artifactFiles(of: 7))
    }

    @Test func namesBothSidesOfAnUncommittedRename() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        try await sandbox.git("mv", "Guest/kernel/config", "Guest/kernel/configuration")
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last?.contains(
                "which no Guest run contains: Guest/kernel/config Guest/kernel/configuration Commit"
            )
                == true, "\(run)")
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func refusesAShallowClone() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        _ = try await sandbox.commitChange(to: "docs/notes.md")
        let shallow = sandbox.root.appending(path: "shallow", directoryHint: .isDirectory)
        try await sandbox.git(
            "clone", "-q", "--depth", "1",
            "file://\(sandbox.repository.path(percentEncoded: false))",
            shallow.path(percentEncoded: false))
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch(script: shallow.appending(path: "scripts/fetch-guest.sh"))
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the checkout is a shallow clone, whose history cannot show ",
                    "which runs match HEAD. Run 'git fetch --unshallow', then try again."))
        #expect(try sandbox.ghCalls().isEmpty)
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func suggestsADispatchWhenTheArtifactCannotBeDownloaded() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: could not download the maw-guest artifact of run 7 ",
                    "(https://github.com/owner/repo/actions/runs/7). If it has expired, run ",
                    "'gh workflow run guest.yml --ref main', wait for that run, then try again."))
        try sandbox.expectUnchanged()
    }

    @Test func refusesWhenGitStatusFails() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        try Data("not an index".utf8).write(to: sandbox.repository.appending(path: ".git/index"))
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == "fetch-guest: could not read the status of the working tree with git status.")
        #expect(try sandbox.ghCalls().isEmpty)
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    /// Runs created while the script reads move older runs to later pages; a run read twice
    /// counts once.
    @Test func countsARunListedOnTwoPagesOnce() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [
            [FakeRun(id: 9, commit: head, conclusion: "failure")],
            [FakeRun(id: 9, commit: head, conclusion: "failure")],
        ])
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last?.hasPrefix(
                text(
                    "fetch-guest: no successful Guest workflow run of this repository found on ",
                    "branch 'main' (1 run listed)."))
                == true, "\(run)")
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    @Test func refusesOutsideAGitCheckout() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let plain = sandbox.root.appending(path: "plain", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: plain.appending(path: "scripts"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: sandbox.repository.appending(path: "scripts/fetch-guest.sh"),
            to: plain.appending(path: "scripts/fetch-guest.sh"))
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch(script: plain.appending(path: "scripts/fetch-guest.sh"))
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: \(plain.path(percentEncoded: false).dropLast()) is not a git ",
                    "checkout. The script installs only guest files that match the ",
                    "checkout's HEAD, ",
                    "so run it from the repository's working tree."))
        #expect(try sandbox.ghCalls().isEmpty)
        try sandbox.expectUnchangedAndNotDownloaded()
    }

    // MARK: The downloaded files

    @Test func refusesFilesBuiltFromAnotherCommit() async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let base = try await sandbox.head()
        let head = try await sandbox.commitChange(to: "docs/notes.md")
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.publishArtifact(of: 7, commit: head, manifestCommit: base)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == text(
                    "fetch-guest: the files of run 7 were built from commit \(base.prefix(12)), ",
                    "not from the run's commit \(head.prefix(12))."))
        try sandbox.expectUnchanged()
    }

    @Test(arguments: [Corruption.changedImage, .missingChecksum, .misnamedChecksum, .extraChecksum])
    func refusesFilesThatDoNotMatchTheirChecksums(_ corruption: Corruption) async throws {
        let sandbox = try await Sandbox()
        defer { sandbox.remove() }
        let head = try await sandbox.head()
        try sandbox.publish(pages: [[FakeRun(id: 7, commit: head)]])
        try sandbox.publishArtifact(of: 7, commit: head, corruption: corruption)
        try sandbox.installOldFiles()

        let run = try await sandbox.fetch()
        #expect(run.status == 1, "\(run)")
        #expect(
            run.lines.last
                == [
                    Corruption.changedImage:
                        "fetch-guest: the files from run 7 do not match their SHA256SUMS.",
                    .missingChecksum:
                        "fetch-guest: the SHA256SUMS of run 7 has no checksum for manifest.json.",
                    .extraChecksum:
                        text(
                            "fetch-guest: the SHA256SUMS of run 7 lists other files than the ",
                            "four guest files."),
                    .misnamedChecksum:
                        text(
                            "fetch-guest: the SHA256SUMS of run 7 has no checksum for ",
                            "initramfs.cpio.gz."),
                ][corruption])
        try sandbox.expectUnchanged()
    }

    // MARK: Support

    /// The parts joined, so that long expected lines need no chain of `+`.
    func text(_ parts: String...) -> String {
        parts.joined()
    }

    /// The entries of the `paths: &guest-paths` list in the repository's own guest.yml.
    static func guestPathEntries() throws -> [String] {
        let workflow = try String(
            contentsOf: repositoryRoot.appending(path: ".github/workflows/guest.yml"),
            encoding: .utf8)
        var entries: [String] = []
        var inList = false
        for line in workflow.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("paths: &guest-paths") {
                inList = true
            } else if inList, trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            } else if inList, trimmed.hasPrefix("- ") {
                var entry = trimmed.dropFirst(2)
                if let comment = entry.range(of: " #") {
                    entry = entry[..<comment.lowerBound]
                }
                entries.append(
                    entry.trimmingCharacters(in: CharacterSet(["'", "\"", " "])))
            } else if inList {
                break
            }
        }
        return entries
    }
}

struct FakeRun: Sendable {
    enum Origin: Sendable, CustomTestStringConvertible {
        case same, fork, noHeadRepository
        var testDescription: String { "\(self)" }
    }

    var id: Int
    var commit: String
    var status = "completed"
    var conclusion: String? = "success"
    var origin = Origin.same

    var json: [String: Any] {
        let repository = ["full_name": "owner/repo"]
        let head: Any =
            switch origin {
            case .same: repository
            case .fork: ["full_name": "someone/repo"]
            case .noHeadRepository: NSNull()
            }
        return [
            "id": id, "head_sha": commit, "status": status,
            "conclusion": conclusion.map { $0 as Any } ?? NSNull(),
            "created_at": "2026-12-04T10:00:00Z",
            "html_url": "https://github.com/owner/repo/actions/runs/\(id)",
            "head_repository": head, "repository": repository,
        ]
    }
}

enum Corruption: Sendable { case changedImage, missingChecksum, misnamedChecksum, extraChecksum }

/// A temporary directory with a git repository that holds the script and the real guest.yml,
/// a stand-in `gh` first on PATH, its answers, and a kernel directory.
struct Sandbox {
    let root: URL
    var repository: URL { root.appending(path: "repository", directoryHint: .isDirectory) }
    var fake: URL { root.appending(path: "fake", directoryHint: .isDirectory) }
    var bin: URL { root.appending(path: "bin", directoryHint: .isDirectory) }
    var kernel: URL { root.appending(path: "kernel", directoryHint: .isDirectory) }
    var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }

    struct Run: CustomStringConvertible {
        var status: Int32
        var output: String
        var lines: [String] { output.split(separator: "\n").map(String.init) }
        var description: String { "status \(status):\n\(output)" }
    }

    static let fakeGH = #"""
        #!/bin/sh
        # Answers the calls that scripts/fetch-guest.sh makes, from files in $FAKE_GH.
        echo "$*" >> "$FAKE_GH/calls"
        case $1 in
            auth) exit 0 ;;
            api)
                [ "$2" = --method ] && [ "$3" = GET ] ||
                    { echo "fake gh: not a GET request: $*" >&2; exit 2; }
                [ "$4" = 'repos/{owner}/{repo}/actions/workflows/guest.yml/runs' ] ||
                    { echo "fake gh: unexpected endpoint: $4" >&2; exit 2; }
                shift 4
                page="" jq=""
                while [ "$#" -gt 0 ]; do
                    case $1 in
                        -f) case $2 in page=*) page=${2#page=} ;; esac; shift 2 ;;
                        --jq) jq=$2; shift 2 ;;
                        *) echo "fake gh: unexpected argument: $1" >&2; exit 2 ;;
                    esac
                done
                if [ -f "$FAKE_GH/pages/$page.error" ]; then
                    cat "$FAKE_GH/pages/$page.error" >&2
                    exit 1
                fi
                answer="$FAKE_GH/pages/$page.json"
                [ -f "$answer" ] || answer="$FAKE_GH/pages/empty.json"
                exec /usr/bin/jq -r "$jq" "$answer"
                ;;
            run)
                [ "$2" = download ] && [ "$4" = --name ] && [ "$5" = maw-guest ] &&
                    [ "$6" = --dir ] || { echo "fake gh: unexpected call: $*" >&2; exit 2; }
                [ -d "$FAKE_GH/artifacts/$3" ] ||
                    { echo "fake gh: run $3 has no artifact" >&2; exit 1; }
                mkdir -p "$7" && cp "$FAKE_GH/artifacts/$3/"* "$7/"
                ;;
            *) echo "fake gh: unexpected call: $*" >&2; exit 2 ;;
        esac

        """#

    static let gitEnvironment = [
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
        "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
    ]

    init() async throws {
        // The physical path, as the script's `pwd -P` gives it: /private/var, not /var.
        let resolved = realpath(FileManager.default.temporaryDirectory.path, nil)
        defer { free(resolved) }
        let temporary = String(cString: try #require(resolved))
        root = URL(filePath: temporary, directoryHint: .isDirectory)
            .appending(path: "maw-fetch-guest-\(UUID().uuidString)", directoryHint: .isDirectory)
        for directory in [repository, fake.appending(path: "pages"), bin, home] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
        try Self.fakeGH.write(to: bin.appending(path: "gh"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: bin.appending(path: "gh").path)
        try #"{"workflow_runs": []}"#.write(
            to: fake.appending(path: "pages/empty.json"), atomically: true, encoding: .utf8)

        try await git("init", "-q", "-b", "main")
        let source = FetchGuestScriptTests.repositoryRoot
        for path in ["scripts/fetch-guest.sh", ".github/workflows/guest.yml", ".gitignore"] {
            let destination = repository.appending(path: path)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source.appending(path: path), to: destination)
        }
        try write("kernel configuration\n", to: "Guest/kernel/config")
        try write("// core\n", to: "Sources/MawCore/Core.swift")
        try write("// package\n", to: "Package.swift")
        try write("notes\n", to: "docs/notes.md")
        _ = try await commit("Begin")
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Git

    @discardableResult
    func git(_ arguments: String...) async throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = repository
        process.environment = Self.gitEnvironment.merging([
            "PATH": "/usr/bin:/bin", "HOME": home.path(percentEncoded: false),
        ]) { $1 }
        let outputFile = root.appending(path: "git-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: outputFile.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: outputFile) }
        let output = try FileHandle(forWritingTo: outputFile)
        process.standardOutput = output
        process.standardError = output
        try process.run()
        // Awaited, not waited for on a thread of the cooperative pool, which other suites' tests
        // share; bounded, so that a git that waits for a lock or a prompt fails the test.
        let finished = await process.waitForExit(within: .seconds(30))
        if !finished {
            process.terminate()
        }
        try output.close()
        let text = try String(contentsOf: outputFile, encoding: .utf8)
        try #require(finished, "git \(arguments) did not finish within 30 seconds: \(text)")
        try #require(process.terminationStatus == 0, "git \(arguments): \(text)")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func head() async throws -> String { try await git("rev-parse", "HEAD") }

    func commit(_ message: String) async throws -> String {
        try await git("add", "-A")
        try await git("commit", "-q", "-m", message)
        return try await head()
    }

    /// Appends a line to a file and commits it.
    func commitChange(to path: String) async throws -> String {
        try append("\(UUID().uuidString)\n", to: path)
        return try await commit("Change \(path)")
    }

    func write(_ text: String, to path: String, in directory: URL? = nil) throws {
        let file = (directory ?? repository).appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func append(_ text: String, to path: String) throws {
        let file = repository.appending(path: path)
        let existing = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        try write(existing + text, to: path)
    }

    // MARK: The stand-in's answers

    /// The runs API's pages, newest run first, page 1 first.
    func publish(pages: [[FakeRun]]) throws {
        for (index, runs) in pages.enumerated() {
            let data = try JSONSerialization.data(
                withJSONObject: ["total_count": runs.count, "workflow_runs": runs.map(\.json)])
            try data.write(to: fake.appending(path: "pages/\(index + 1).json"))
        }
    }

    /// The maw-guest artifact of a run, with a manifest naming `manifestCommit`.
    func publishArtifact(
        of run: Int, commit: String, manifestCommit: String? = nil,
        corruption: Corruption? = nil
    ) throws {
        let directory = fake.appending(path: "artifacts/\(run)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var files = [
            "Image": "kernel of run \(run)\n",
            "initramfs.cpio.gz": "initramfs of run \(run)\n",
            "kernel.config": "configuration of run \(run)\n",
            "manifest.json": "{\n  \"gitCommit\": \"\(manifestCommit ?? commit)\"\n}\n",
        ]
        var sums = files.keys.sorted().map { name in
            let digest = SHA256.hash(data: Data(files[name]!.utf8))
            return digest.map { String(format: "%02x", $0) }.joined() + "  \(name)\n"
        }
        switch corruption {
        case .changedImage: files["Image"]! += "changed\n"
        case .missingChecksum: sums.removeAll { $0.hasSuffix("  manifest.json\n") }
        case .extraChecksum:
            files["extra.bin"] = "extra\n"
            let digest = SHA256.hash(data: Data("extra\n".utf8))
            sums.append(digest.map { String(format: "%02x", $0) }.joined() + "  extra.bin\n")
        case .misnamedChecksum:
            // A name that the unescaped pattern initramfs.cpio.gz would match.
            sums = sums.map {
                $0.replacingOccurrences(of: "initramfs.cpio.gz", with: "initramfsXcpioXgz")
            }
            files["initramfsXcpioXgz"] = files["initramfs.cpio.gz"]
            files["initramfs.cpio.gz"]! += "changed\n"
        case nil: break
        }
        files["SHA256SUMS"] = sums.joined()
        for (name, contents) in files {
            try Data(contents.utf8).write(to: directory.appending(path: name))
        }
    }

    func artifactFiles(of run: Int) throws -> [String: Data] {
        try files(in: fake.appending(path: "artifacts/\(run)"))
    }

    func ghCalls() throws -> [String] {
        let calls = fake.appending(path: "calls")
        guard FileManager.default.fileExists(atPath: calls.path) else { return [] }
        return try String(contentsOf: calls, encoding: .utf8)
            .split(separator: "\n").map(String.init)
            .filter { !$0.hasPrefix("auth ") }
    }

    // MARK: The kernel directory

    static let oldFiles = [
        "Image": "old kernel\n", "initramfs.cpio.gz": "old initramfs\n",
        "kernel.config": "old configuration\n", "manifest.json": "{}\n", "SHA256SUMS": "old\n",
    ]

    func installOldFiles() throws {
        try FileManager.default.createDirectory(at: kernel, withIntermediateDirectories: true)
        for (name, contents) in Self.oldFiles {
            try Data(contents.utf8).write(to: kernel.appending(path: name))
        }
    }

    func installedFiles() throws -> [String: Data] {
        try files(in: kernel)
    }

    /// The kernel directory holds exactly the files it held before the run.
    func expectUnchanged() throws {
        #expect(try installedFiles() == Self.oldFiles.mapValues { Data($0.utf8) })
    }

    /// The kernel directory is unchanged, and the run was refused before any download.
    func expectUnchangedAndNotDownloaded() throws {
        try expectUnchanged()
        #expect(try !ghCalls().contains { $0.hasPrefix("run download") })
    }

    private func files(in directory: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            files[name] = try Data(contentsOf: directory.appending(path: name))
        }
        return files
    }

    // MARK: Running the script

    /// Runs the script with the stand-in `gh` first on PATH and MAW_KERNEL_DIR in the sandbox,
    /// and refuses to run it otherwise.
    func fetch(_ arguments: String..., script: URL? = nil) async throws -> Run {
        try await fetchWith(arguments, script: script)
    }

    func fetchWith(_ arguments: [String], script: URL? = nil) async throws -> Run {
        let script = script ?? repository.appending(path: "scripts/fetch-guest.sh")
        let environment = Self.gitEnvironment.merging([
            "PATH": "\(bin.path(percentEncoded: false)):/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": home.path(percentEncoded: false),
            "MAW_KERNEL_DIR": kernel.path(percentEncoded: false),
            "FAKE_GH": fake.path(percentEncoded: false),
            "TMPDIR": root.path(percentEncoded: false),
        ]) { $1 }
        try #require(Self.isInside(environment["MAW_KERNEL_DIR"]!, root))
        let gh = environment["PATH"]!.split(separator: ":")
            .map { "\($0)/gh" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        let ghIsInside = gh.map { Self.isInside($0, root) } ?? false
        try #require(ghIsInside, "gh on PATH: \(gh ?? "none")")
        try #require(FileManager.default.isExecutableFile(atPath: "/usr/bin/jq"))

        let outputFile = root.appending(path: "output-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: outputFile.path, contents: nil)
        let output = try FileHandle(forWritingTo: outputFile)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [script.path(percentEncoded: false)] + arguments
        process.currentDirectoryURL = root
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let exited = await process.waitForExit(within: .seconds(60))
        if !exited {
            process.terminate()
        }
        try output.close()
        try #require(exited, "the script did not finish within 60 seconds")
        let text = try String(contentsOf: outputFile, encoding: .utf8)
        try FileManager.default.removeItem(at: outputFile)
        return Run(status: process.terminationStatus, output: text)
    }

    static func isInside(_ path: String, _ directory: URL) -> Bool {
        let prefix = directory.path(percentEncoded: false)
        return path.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
    }
}
