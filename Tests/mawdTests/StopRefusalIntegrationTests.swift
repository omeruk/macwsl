import Foundation
import MawXPC
import Testing

/// A requested stop, and `mawd install`, refuse a guest that holds dpkg's lock unless `--force`
/// is given (docs/decisions/0031-stopping-a-busy-guest.md, decision 10).
@Suite(
    .tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized,
    .timeLimit(.minutes(20)))
struct StopRefusalIntegrationTests {
    let maw: MawIntegration
    let support: StopSupport

    init() throws {
        maw = try MawIntegration()
        support = StopSupport(maw: maw)
    }

    static let reason = "a package operation is running (/var/lib/dpkg/lock-frontend is locked)"

    /// Runs `body` while a process holds dpkg's lock in `name`, as apt does. The process has a
    /// time limit of its own, and is ended when `body` returns or throws; with
    /// `TimeoutStopSec`, a stop of the guest ends it at once although it ignores SIGTERM.
    func whileLocked(_ name: String, _ body: () async throws -> Void) async throws {
        try await support.put(
            IdleStopIntegrationTests.holder, at: "/var/tmp/maw-hold.py", in: name)
        // The holder writes to the FIFO once it holds the lock; cat waits for that.
        try await support.root(
            StopSupport.quietApt + """
                mkfifo /run/maw-held
                systemd-run --quiet --unit=maw-hold -p RuntimeMaxSec=300 -p TimeoutStopSec=1 \
                    python3 /var/tmp/maw-hold.py
                timeout 30 cat /run/maw-held > /dev/null
                """, in: name)
        do {
            try await body()
        } catch {
            await end(name)
            throw error
        }
        await end(name)
    }

    /// Ends the holder if its distribution still runs, without starting it.
    func end(_ name: String) async {
        guard (try? await running())?.contains(name) == true else { return }
        _ = try? await maw.run(
            ["-d", name, "-u", "root", "-e", "systemctl", "kill", "--signal=KILL", "maw-hold"])
    }

    func running() async throws -> [String] {
        let list = try await maw.run(["--list", "--running", "--quiet"])
        try #require(list.status == 0, "\(list.standardError)")
        return list.output.split(separator: "\n").map(String.init)
    }

    @Test func aRequestedStopIsRefusedWhileTheDpkgLockIsHeld() async throws {
        try await maw.withDistribution("refused") { name in
            try await whileLocked(name) {
                let terminate = try await maw.run(["--terminate", name])
                #expect(terminate.status == 1, "\(terminate.standardError)")
                #expect(
                    terminate.standardError.hasPrefix(
                        "maw: \(name) was not stopped:\n\(Self.reason).\n"),
                    "\(terminate.standardError)")
                #expect(terminate.standardError.contains("add --force"))
                #expect(try await running().contains(name))

                let shutdown = try await maw.run(["--shutdown"])
                #expect(shutdown.status == 1, "\(shutdown.standardError)")
                #expect(
                    shutdown.standardError.hasPrefix("maw: No distribution was stopped, because"),
                    "\(shutdown.standardError)")
                #expect(shutdown.standardError.contains("\n\(name): \(Self.reason).\n"))
                #expect(try await running().contains(name))

                let forced = try await maw.run(["--terminate", name, "--force"])
                #expect(forced.status == 0, "\(forced.standardError)")
                #expect(try await !running().contains(name))
            }
        }
    }

    /// `mawd install` asks the running test daemon first and changes nothing while a
    /// distribution is busy; with `--force`, it registers the test daemon again with the
    /// options of scripts/integration-test.sh, so that the tests after it use the same daemon.
    @Test func mawdInstallRefusesWhileADistributionIsBusy() async throws {
        // Never the installed daemon: the label is checked before anything runs.
        try #require(!maw.label.isEmpty, "the test daemon's label is empty")
        try #require(maw.label != DaemonInterface.defaultLabel, "\(maw.label) is not a test label")
        let mawd = URL(filePath: try #require(MawIntegration.environment["MAWD_PATH"]))
        let plist = maw.paths.launchAgentFile(label: maw.label)
        try await maw.withDistribution("install") { name in
            try await whileLocked(name) {
                let before = try Data(contentsOf: plist)
                let refused = try await DebugBootProcess(
                    executable: mawd, arguments: maw.installArguments,
                    separateStandardError: true, environment: maw.mawEnvironment
                ).waitForExit(timeout: .seconds(300))
                #expect(refused.status == 1, "\(refused.output)\(refused.standardError)")
                #expect(
                    refused.standardError.contains("\n\(name): \(Self.reason).\n"),
                    "\(refused.standardError)")
                #expect(try Data(contentsOf: plist) == before)
                #expect(try await running().contains(name))

                let forced = try await DebugBootProcess(
                    executable: mawd, arguments: maw.installArguments + ["--force"],
                    separateStandardError: true, environment: maw.mawEnvironment
                ).waitForExit(timeout: .seconds(300))
                #expect(forced.status == 0, "\(forced.output)\(forced.standardError)")
                #expect(try await !running().contains(name))
            }
        }
    }
}
