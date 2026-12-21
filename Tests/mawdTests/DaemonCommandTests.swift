import Foundation
import MawCore
import MawDaemonKit
import MawXPC
import Testing
import os

@testable import mawd

/// `mawd install` and `mawd uninstall` (docs/decisions/0031-stopping-a-busy-guest.md,
/// decision 10).
@Suite struct DaemonCommandOptionsTests {
    @Test func takesForce() throws {
        #expect((try Mawd.parseAsRoot(["install"]) as? Install)?.force == false)
        #expect((try Mawd.parseAsRoot(["install", "--force"]) as? Install)?.force == true)
        #expect((try Mawd.parseAsRoot(["uninstall"]) as? Uninstall)?.force == false)
        #expect((try Mawd.parseAsRoot(["uninstall", "--force"]) as? Uninstall)?.force == true)
    }

    @Test(arguments: ["install", "uninstall"])
    func explainsForce(_ command: String) {
        let help = Mawd.helpMessage(for: command == "install" ? Install.self : Uninstall.self)
        #expect(help.contains("--force"))
        #expect(help.contains("can leave packages half-installed"))
    }
}

/// `mawd install` and `mawd uninstall` ask the running daemon to stop its distributions before
/// they change anything, and change nothing when it refuses or cannot be asked, unless
/// `--force` is given. With a temporary home directory, a fake launchd, and a fake daemon: no
/// test runs `launchctl`, connects to a daemon, or writes outside its directory.
@Suite struct DaemonCommandTests {
    static let label = "dev.maw.mawd.unit-test"

    /// Records the calls it gets; `loaded` is what `isLoaded` answers.
    final class FakeLaunchd: Launchd, Sendable {
        let loaded: Bool
        private let recorded = OSAllocatedUnfairLock(initialState: [String]())

        init(loaded: Bool) { self.loaded = loaded }

        var calls: [String] { recorded.withLock { $0 } }

        func isLoaded(_ label: String) throws(MawError) -> Bool {
            recorded.withLock { $0.append("isLoaded") }
            return loaded
        }
        func bootstrap(_ plist: URL) throws(MawError) {
            recorded.withLock { $0.append("bootstrap") }
        }
        func bootout(_ label: String) throws(MawError) {
            recorded.withLock { $0.append("bootout") }
        }
        func waitUntilRemoved(_ label: String) async throws(MawError) {
            recorded.withLock { $0.append("waitUntilRemoved") }
        }
    }

    /// A daemon that runs or not, and answers the shutdown with `answer`.
    final class FakeDaemon: RunningDaemon, Sendable {
        let running: Bool
        let answer: Result<ShutdownSummary, MawError>
        private let asked = OSAllocatedUnfairLock(initialState: [Bool]())

        init(running: Bool, answer: Result<ShutdownSummary, MawError>) {
            self.running = running
            self.answer = answer
        }

        /// The `force` of each shutdown request.
        var requests: [Bool] { asked.withLock { $0 } }

        func isRunning(label: String, paths: MawPaths) -> Bool { running }

        func shutDown(label: String, paths: MawPaths, force: Bool) async throws(MawError)
            -> ShutdownSummary
        {
            asked.withLock { $0.append(force) }
            return try answer.get()
        }
    }

    /// A temporary home with the agent's plist as an earlier install left it.
    final class Home: Sendable {
        let url: URL
        let paths: MawPaths
        let oldPlist = Data("an earlier install".utf8)

        init() throws {
            url = FileManager.default.temporaryDirectory.appending(
                path: "mawd-command-\(UUID().uuidString)", directoryHint: .isDirectory)
            paths = MawPaths(homeDirectory: url)
            try FileManager.default.createDirectory(
                at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try oldPlist.write(to: plist)
        }

        deinit { try? FileManager.default.removeItem(at: url) }

        var plist: URL { paths.launchAgentFile(label: DaemonCommandTests.label) }
        var logDirectory: URL { url.appending(path: "Logs", directoryHint: .isDirectory) }
        var plistData: Data? { try? Data(contentsOf: plist) }
        var hasLogDirectory: Bool {
            FileManager.default.fileExists(atPath: logDirectory.path(percentEncoded: false))
        }

        func registration(_ launchd: FakeLaunchd, _ daemon: FakeDaemon) -> DaemonRegistration {
            DaemonRegistration(
                label: DaemonCommandTests.label, paths: paths, launchd: launchd, daemon: daemon,
                print: { _ in })
        }

        var agent: LaunchAgent {
            LaunchAgent(
                label: DaemonCommandTests.label, program: "/nonexistent/mawd",
                logDirectory: logDirectory)
        }
    }

    enum Command: String, CaseIterable, Sendable {
        case install, uninstall

        func run(_ registration: DaemonRegistration, _ home: Home, force: Bool)
            async throws(MawError)
        {
            switch self {
            case .install: _ = try await registration.install(home.agent, force: force)
            case .uninstall: try await registration.uninstall(force: force)
            }
        }

        var name: String { "mawd \(rawValue)" }
    }

    static let stopped = ShutdownSummary(stoppedMachines: [], endedSessions: 0)
    static let refusal = MawError.stopRefused(
        busy: [BusyDistribution(name: "Ubuntu-24.04", reason: "unattended-upgrade is running")],
        everyDistribution: true)
    static let silence = MawError.daemonStopUnanswered(seconds: 210)

    /// A refused install leaves the plist as it was, creates no log directory, and asks launchd
    /// only whether the agent is loaded.
    @Test(arguments: Command.allCases)
    func aBusyDistributionIsRefused(_ command: Command) async throws {
        let home = try Home()
        let launchd = FakeLaunchd(loaded: true)
        let daemon = FakeDaemon(running: true, answer: .failure(Self.refusal))
        await #expect(throws: Self.refusal) {
            try await command.run(home.registration(launchd, daemon), home, force: false)
        }
        #expect(daemon.requests == [false])
        #expect(launchd.calls == ["isLoaded"])
        #expect(home.plistData == home.oldPlist)
        #expect(!home.hasLogDirectory)
    }

    /// A daemon that cannot be asked, because it speaks another interface version or cannot be
    /// reached, counts as busy; with `--force`, launchd stops it. A daemon that had the request
    /// and did not answer it, or lost the connection during it, and a `mawd` whose own
    /// signature is refused are reported as they are: the first may still be stopping its
    /// distributions, and the second needs scripts/sign-dev.sh, not `--force`.
    @Test(
        arguments: Command.allCases,
        [
            MawError.daemonVersionMismatch(client: 17, daemon: 16),
            .daemonUnreachable(reason: "it did not answer hello within 210 seconds"),
            silence, .daemonConnectionLost(during: "the shutdown request"),
            .clientSignatureRejected(identifier: "dev.maw.mawd"),
        ])
    func aDaemonThatCannotAnswerCountsAsBusy(_ command: Command, _ failure: MawError)
        async throws
    {
        let home = try Home()
        let launchd = FakeLaunchd(loaded: true)
        let daemon = FakeDaemon(running: true, answer: .failure(failure))
        let expected: MawError =
            switch failure {
            case .daemonVersionMismatch, .daemonUnreachable:
                .daemonNotAsked(command: command.name, reason: failure.description)
            default: failure
            }
        await #expect(throws: expected) {
            try await command.run(home.registration(launchd, daemon), home, force: false)
        }
        #expect(launchd.calls == ["isLoaded"])
        #expect(home.plistData == home.oldPlist)

        let forcedLaunchd = FakeLaunchd(loaded: true)
        try await command.run(home.registration(forcedLaunchd, daemon), home, force: true)
        #expect(daemon.requests == [false, true])
        #expect(forcedLaunchd.calls.prefix(3) == ["isLoaded", "bootout", "waitUntilRemoved"])
    }

    @Test(arguments: Command.allCases)
    func aForcedCommandAsksForAForcedStop(_ command: Command) async throws {
        let home = try Home()
        let launchd = FakeLaunchd(loaded: true)
        let daemon = FakeDaemon(running: true, answer: .success(Self.stopped))
        try await command.run(home.registration(launchd, daemon), home, force: true)
        #expect(daemon.requests == [true])
        #expect(
            launchd.calls
                == ["isLoaded", "bootout", "waitUntilRemoved"]
                + (command == .install ? ["bootstrap"] : []))
    }

    /// A plist that cannot be written after the daemon has stopped its distributions says so.
    @Test func aFailedWriteSaysThatTheDistributionsWereStopped() async throws {
        let home = try Home()
        try FileManager.default.removeItem(at: home.plist)
        try FileManager.default.createDirectory(
            at: home.plist.appending(path: "in-the-way"), withIntermediateDirectories: true)
        let launchd = FakeLaunchd(loaded: true)
        let daemon = FakeDaemon(running: true, answer: .success(Self.stopped))
        do throws(MawError) {
            _ = try await home.registration(launchd, daemon).install(home.agent, force: false)
            Issue.record("the install wrote over a directory")
        } catch {
            guard case .launchAgentFailed(let reason) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(reason.hasSuffix("; the running daemon had stopped its distributions"))
        }
        #expect(launchd.calls == ["isLoaded"])
    }

    /// A daemon that runs but that launchd has not loaded, such as one started by hand with
    /// `mawd serve`, is not this registration's: it is not asked, as before.
    @Test(arguments: Command.allCases)
    func aDaemonThatLaunchdHasNotLoadedIsNotAsked(_ command: Command) async throws {
        let home = try Home()
        let launchd = FakeLaunchd(loaded: false)
        let daemon = FakeDaemon(running: true, answer: .failure(Self.refusal))
        try await command.run(home.registration(launchd, daemon), home, force: false)
        #expect(daemon.requests == [])
        #expect(launchd.calls == ["isLoaded"] + (command == .install ? ["bootstrap"] : []))
    }

    /// A daemon that does not run has no machine: nothing is asked, and nothing starts it.
    @Test(arguments: Command.allCases)
    func aDaemonThatIsNotRunningIsReplacedWithoutAsking(_ command: Command) async throws {
        let home = try Home()
        let launchd = FakeLaunchd(loaded: true)
        let daemon = FakeDaemon(running: false, answer: .failure(Self.refusal))
        try await command.run(home.registration(launchd, daemon), home, force: false)
        #expect(daemon.requests == [])
        #expect(
            launchd.calls
                == ["isLoaded", "bootout", "waitUntilRemoved"]
                + (command == .install ? ["bootstrap"] : []))
    }
}
