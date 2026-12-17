import Foundation
import MawAgentKit
import MawCore
import MawProtocol
import Testing

/// The agent's answers to `stopReadiness` and `packageAudit`, against a stand-in for
/// `/var/lib/dpkg`, fixture files laid out as `/proc`, and answers of `busctl` and `dpkg`
/// recorded from Ubuntu 24.04.
@Suite(.timeLimit(.minutes(2))) final class StopReadinessTests {
    let root: URL
    var packages: URL { root.appending(path: "dpkg") }
    var processes: URL { root.appending(path: "proc") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "maw-readiness-\(UUID().uuidString)", directoryHint: .isDirectory)
        for directory in [packages, processes] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
        for lock in ["lock", "lock-frontend"] {
            try Data().write(to: packages.appending(path: lock))
        }
        try addProcess(1, "/sbin/init")
        try addProcess(540, "/usr/lib/systemd/systemd-logind")
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// What a stock Ubuntu 24.04 answers: `unattended-upgrade-shutdown` holds a `delay`
    /// inhibitor from the boot on.
    static let stock = inhibitors(
        #"["shutdown","Unattended Upgrades Shutdown","Stop ongoing upgrades or perform upgrades before shutdown","delay",0,626]"#
    )

    static func inhibitors(_ entries: String...) -> String {
        #"{"type":"a(ssssuu)","data":[["# + entries.joined(separator: ",") + "]]}\n"
    }

    func readiness(inhibitors: String = stock, audit: String? = "") -> StopReadiness {
        StopReadiness(
            packageDirectory: packages.path(percentEncoded: false),
            processDirectory: processes.path(percentEncoded: false),
            inhibitors: { Array(inhibitors.utf8) },
            audit: { audit.map { Array($0.utf8) } })
    }

    /// Adds a process with this command line, as `/proc/<pid>/cmdline` shows it.
    func addProcess(_ pid: Int, _ arguments: String...) throws {
        let directory = processes.appending(path: String(pid))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(arguments.map { $0 + "\0" }.joined().utf8).write(
            to: directory.appending(path: "cmdline"))
    }

    /// Runs `body` while another owner holds the `fcntl` lock on `name` in dpkg's directory. An
    /// open file description's lock conflicts with every process's own, this one's included.
    func withLock<T>(on name: String, _ body: () throws -> T) throws -> T {
        let file = packages.appending(path: name).path(percentEncoded: false)
        let descriptor = open(file, O_RDWR)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        try #require(fcntl(descriptor, F_OFD_SETLK, &lock) == 0, "errno \(errno)")
        // Unlocked, not only closed: a child that another test forks at this moment shares the
        // open file description, and with it the lock.
        defer {
            lock.l_type = Int16(F_UNLCK)
            _ = fcntl(descriptor, F_OFD_SETLK, &lock)
        }
        return try body()
    }

    // MARK: Not busy

    /// The stock guest: free locks, its `delay` inhibitor, and the program that holds it, whose
    /// process the kernel names `unattended-upgr`, as it does `unattended-upgrade`'s.
    @Test func aStockGuestIsNotBusy() throws {
        try addProcess(2)
        try addProcess(
            626, "/usr/bin/python3",
            "/usr/share/unattended-upgrades/unattended-upgrade-shutdown", "--wait-for-signal")
        #expect(try readiness().obstacle() == nil)
    }

    /// A distribution without dpkg, and one whose logind is masked or cannot run, where
    /// `busctl` fails: an idle machine there stops as before.
    @Test func aGuestWithoutDpkgAndLogindIsNotBusy() throws {
        try FileManager.default.removeItem(at: packages)
        #expect(try readiness(audit: nil).obstacle() == nil)
        #expect(
            try readiness(audit: nil).unfinishedPackages() == PackageAudit(packages: []))
        var failing = readiness()
        failing.inhibitors = { () throws(StopReadiness.Failure) in throw .init("busctl: no bus") }
        #expect(throws: StopReadiness.Failure.self) { try failing.obstacle() }
        try FileManager.default.removeItem(at: processes.appending(path: "540"))
        #expect(try failing.obstacle() == nil)
    }

    /// Programs that only name `unattended-upgrade` in an argument, and apt itself, whose work
    /// the locks cover.
    @Test func programsThatTheListLeavesOutDoNotCount() throws {
        try addProcess(10, "/usr/bin/vim", "/usr/bin/unattended-upgrade")
        try addProcess(11, "/usr/bin/apt-get", "update")
        try addProcess(12, "/usr/bin/python3", "-c", "/usr/bin/unattended-upgrade")
        try addProcess(13, "/usr/bin/python3")
        #expect(try readiness().obstacle() == nil)
    }

    /// Inhibitors in `delay` mode, and those for other operations, do not count.
    @Test(arguments: [
        #"["shutdown","x","y","delay",0,1]"#, #"["shutdown:idle","x","y","delay-weak",0,1]"#,
        #"["sleep","x","y","block",0,1]"#,
        #"["handle-lid-switch:handle-power-key","x","y","block",0,1]"#,
    ])
    func inhibitorsThatDoNotCount(_ entry: String) throws {
        #expect(try readiness(inhibitors: Self.inhibitors(entry)).obstacle() == nil)
        #expect(try readiness(inhibitors: Self.inhibitors()).obstacle() == nil)
    }

    // MARK: Busy

    @Test(arguments: StopObstacle.PackageLock.allCases)
    func aHeldDpkgLockIsBusy(_ lock: StopObstacle.PackageLock) throws {
        let name = try #require(lock.rawValue.split(separator: "/").last).description
        let found = try withLock(on: name) { try readiness().obstacle() }
        #expect(found == .packageLock(path: lock))
        #expect(try readiness().obstacle() == nil, "the lock was released")
    }

    @Test(arguments: [
        ["/usr/bin/python3", "/usr/bin/unattended-upgrade"],
        ["/usr/bin/python3", "-u", "/usr/bin/unattended-upgrade", "--verbose"],
        ["/usr/bin/python3.12", "/usr/bin/unattended-upgrades"],
        ["/usr/bin/unattended-upgrade"],
    ])
    func aRunningUnattendedUpgradeIsBusy(_ command: [String]) throws {
        let directory = processes.appending(path: "812")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(command.map { $0 + "\0" }.joined().utf8).write(
            to: directory.appending(path: "cmdline"))
        #expect(try readiness().obstacle() == .unattendedUpgrade)
    }

    @Test(arguments: ["block", "block-weak"], ["shutdown", "idle", "sleep:shutdown:idle"])
    func aBlockingInhibitorIsBusy(mode: String, what: String) throws {
        let list = Self.inhibitors(
            #"["shutdown","Unattended Upgrades Shutdown","y","delay",0,626]"#,
            #"["\#(what)","backup","Writing the archive","\#(mode)",1000,900]"#)
        #expect(
            try readiness(inhibitors: list).obstacle()
                == .inhibitor(who: "backup", why: "Writing the archive"))
    }

    // MARK: No answer

    /// What cannot be read is an error, never "not busy".
    @Test(arguments: [
        "", "Call failed: Connection timed out\n", #"{"type":"a(ssssuu)"}"#,
        #"{"type":"a(ssssuu)","data":[[["shutdown","x"]]]}"#,
    ])
    func anUnreadableListIsAnError(_ list: String) throws {
        #expect(throws: StopReadiness.Failure.self) {
            try readiness(inhibitors: list).obstacle()
        }
    }

    @Test func processesThatCannotBeReadAreAnError() throws {
        try FileManager.default.removeItem(at: processes)
        #expect(throws: StopReadiness.Failure.self) { try readiness().obstacle() }
    }

    @Test func aFailedListIsAnError() throws {
        var failing = readiness()
        failing.inhibitors = { () throws(StopReadiness.Failure) in throw .init("busctl: no bus") }
        #expect(throws: StopReadiness.Failure("busctl: no bus")) { try failing.obstacle() }
    }

    /// The locks are looked at first: under an upgrade's load, logind need not answer.
    @Test func aHeldLockNeedsNoList() throws {
        var failing = readiness()
        failing.inhibitors = { () throws(StopReadiness.Failure) in throw .init("busctl: no bus") }
        let found = try withLock(on: "lock-frontend") { try failing.obstacle() }
        #expect(found == .packageLock(path: .frontend))
    }

    // MARK: The audit

    static let audit = """
        The following packages are in a mess due to serious problems during
        installation.  They must be reinstalled for them (and any packages
        that depend on them) to function properly:
         systemd              system and service manager

        The following packages have been unpacked but not yet configured.
        They must be configured using dpkg --configure or the configure
        menu option in dselect for them to work:
         libc6:arm64          GNU C Library: Shared libraries
         systemd              system and service manager


        """

    @Test func listsTheUnfinishedPackages() throws {
        let found = try readiness(audit: Self.audit).unfinishedPackages()
        #expect(found == PackageAudit(packages: ["libc6:arm64", "systemd"]))
        #expect(found?.count == 2)
        #expect(try readiness(audit: "").unfinishedPackages()?.count == 0)
        #expect(throws: StopReadiness.Failure.self) {
            try readiness(audit: "dpkg: something new\n").unfinishedPackages()
        }
    }

    /// dpkg would name the packages that a running operation has not finished yet.
    @Test func asksNoAuditWhileAPackageOperationRuns() throws {
        let found = try withLock(on: "lock") {
            try readiness(audit: Self.audit).unfinishedPackages()
        }
        #expect(found == nil)
    }

    // MARK: Over the connection

    @Test func answersBothRequests() async throws {
        let list = Self.inhibitors(#"["idle","backup","Writing","block",0,900]"#)
        let agent = TestAgent(readiness: readiness(inhibitors: list, audit: Self.audit))
        #expect(
            try await agent.client.stopReadiness(within: peerDeadline)
                == .inhibitor(who: "backup", why: "Writing"))
        #expect(try await agent.client.packageAudit()?.packages == ["libc6:arm64", "systemd"])
        let stock = TestAgent(readiness: readiness())
        #expect(try await stock.client.stopReadiness(within: peerDeadline) == nil)
    }

    /// The daemon logs the error, whose text is the guest's: no control character goes through.
    @Test func reportsAFailureAsAnErrorThatIsSafeToLog() async throws {
        let failing = StopReadiness(
            packageDirectory: packages.path, processDirectory: processes.path,
            inhibitors: { () throws(StopReadiness.Failure) in throw .init("a\u{1B}[2J\nb") },
            audit: { () throws(StopReadiness.Failure) in throw .init("c\u{7}") })
        let agent = TestAgent(readiness: failing)
        await #expect(throws: MawError.guestAgentFailed(reason: "stopReadiness: a?[2J?b")) {
            try await agent.client.stopReadiness(within: peerDeadline)
        }
        await #expect(throws: MawError.guestAgentFailed(reason: "packageAudit: c?")) {
            try await agent.client.packageAudit()
        }
    }

    // MARK: Programs

    /// The agent's own programs have a time limit, after which they are killed, and a limit of
    /// output.
    @Test func runsAProgramWithinItsLimits() throws {
        let printed = try AgentProgram.run(["/bin/echo", "ready"], within: peerDeadline)
        #expect(String(decoding: printed.output, as: UTF8.self) == "ready\n")
        #expect(printed.status == .exited(code: 0))
        let started = ContinuousClock.now
        #expect(throws: StopReadiness.Failure.self) {
            try AgentProgram.run(["/bin/sleep", "60"], within: .milliseconds(50))
        }
        #expect(ContinuousClock.now - started < .seconds(50), "the program was waited for")
        #expect(throws: StopReadiness.Failure.self) {
            try AgentProgram.run(
                ["/bin/sh", "-c", "while :; do echo more; done"], within: peerDeadline,
                outputLimit: 1000)
        }
        #expect(throws: StopReadiness.Failure.self) {
            try AgentProgram.run(["/nonexistent/program"], within: peerDeadline)
        }
    }
}
