import Darwin
import Foundation
import MawCore
import Testing

/// The global settings (docs/decisions/0029-settings.md) on the test distribution, through the
/// test daemon's settings file in the run's log directory, never `~/.mawconfig`.
@Suite(
    .tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized,
    .timeLimit(.minutes(20)))
struct SettingsIntegrationTests {
    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    // MARK: Helpers

    /// Stops the test distribution, so that its next start reads the settings again, and waits
    /// until `--status` no longer lists it.
    func stopDistribution() async throws {
        _ = try await maw.run(["--terminate", maw.distribution, "--force"])
        let stopped = await maw.eventually(within: .seconds(30)) {
            (try? await maw.machineRow()) == ""
        }
        try #require(stopped, "\(maw.distribution) did not stop")
    }

    /// Runs `body` with the settings file holding `text`, from the distribution's next start,
    /// and removes the file afterwards, also when `body` throws; the distribution is stopped
    /// before and after, so that no other test runs with these settings.
    func withSettings(_ text: String, _ body: () async throws -> Void) async throws {
        try await stopDistribution()
        try Data(text.utf8).write(to: maw.settingsFile)
        do {
            try await body()
        } catch {
            try? FileManager.default.removeItem(at: maw.settingsFile)
            try? await stopDistribution()
            throw error
        }
        try FileManager.default.removeItem(at: maw.settingsFile)
        try await stopDistribution()
    }

    /// Runs `body` with the test daemon registered without `--machine-idle-timeout`, so that
    /// the settings' `vmIdleTimeout` applies, and registers it again as
    /// scripts/integration-test.sh does afterwards.
    func withSettingsIdleTimeout(_ body: () async throws -> Void) async throws {
        try await maw.registerDaemon([], machineIdleTimeout: .some(nil))
        defer { try? maw.reinstallDaemon() }
        try await body()
    }

    /// Whether the test distribution's machine is still running after `duration`, checked
    /// every 200 ms; returns as soon as it stops.
    func staysRunning(for duration: Duration) async throws -> Bool {
        let stopped = await maw.eventually(within: duration) {
            (try? await maw.machineRow()) == ""
        }
        return !stopped
    }

    /// Removes the test distribution's own `interop` and `rosetta` from its `distro.json`, so
    /// that the settings decide, as for a distribution that never had a switch. An earlier test
    /// may have stored `true` with `--set-interop true`. Only while the machine is stopped.
    func clearSwitches() throws {
        let file = maw.paths.metadataFile(for: try DistroName(maw.distribution))
        var object = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        object["interop"] = nil
        object["rosetta"] = nil
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            .write(to: file, options: .atomic)
    }

    /// Starts a session that holds the machine until `endHolder` ends it, as a user's open shell
    /// does, and waits until `--status` counts it.
    func startHolder() async throws -> DebugBootProcess {
        let holder = try maw.start(["-d", maw.distribution, "-e", "sleep", "600"])
        try await maw.waitForSessions(1)
        return holder
    }

    func endHolder(_ holder: DebugBootProcess) async {
        holder.signal(SIGTERM)
        _ = await holder.waitForExit(timeout: .seconds(30))
    }

    /// Opens a TCP connection to `port` on the Mac's 127.0.0.1 and keeps it open; the caller
    /// closes it.
    static func openConnection(to port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            let error = errno
            Darwin.close(fd)
            throw TestFailure("connect to 127.0.0.1:\(port) failed with errno \(error)")
        }
        return fd
    }

    struct TestFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: Resources

    /// `memory` and `processors` as the guest sees them, and `maw --status` naming the running
    /// distribution once the file differs from its start's settings.
    @Test func givesTheMachineTheMemoryAndProcessorsOfTheSettings() async throws {
        try await withSettings("[maw]\nmemory = 1536MB\nprocessors = 2\n") {
            let result = try await maw.guestShell("nproc; sed -n 's/^MemTotal: *//p' /proc/meminfo")
            #expect(result.status == 0, "\(result.standardError)")
            let lines = result.output.split(separator: "\n")
            #expect(lines.first == "2", "\(result.output)")
            // MemTotal is the machine's memory less what the kernel reserves.
            let kibibytes = Int(lines.last?.split(separator: " ").first ?? "") ?? 0
            #expect(kibibytes > 1200 * 1024 && kibibytes <= 1536 * 1024, "\(result.output)")
            // CPUS and MEMORY, before SESSIONS and SHARE; UPTIME has a space of its own.
            let fields = try await maw.machineRow().split(separator: " ")
            #expect(fields.suffix(4).prefix(2) == ["2", "1536M"], "\(fields)")

            try Data("[maw]\nmemory = 2GB\nprocessors = 2\n".utf8).write(to: maw.settingsFile)
            let status = try await maw.run(["--status"])
            #expect(
                status.output.contains("\(maw.distribution) runs with earlier settings than "),
                "\(status.output)")
        }
    }

    // MARK: Errors

    /// An invalid value refuses the start with the line and the fix, and the start succeeds
    /// once the file is fixed; a warning reaches the command that started the machine.
    @Test func refusesAStartUntilTheSettingsAreFixed() async throws {
        try await withSettings("[maw]\nprocessors = 0\n") {
            let refused = try await maw.session(["-e", "true"])
            #expect(refused.status != 0)
            #expect(
                refused.standardError.contains(":2: \"0\" is not a value of processors."),
                "\(refused.standardError)")
            #expect(refused.standardError.contains("so no distribution can start"))
            #expect(try await maw.machineRow() == "")
            let status = try await maw.run(["--status"])
            #expect(
                status.output.contains("has an error, so no distribution can start until it is"),
                "\(status.output)")

            try Data("[maw]\nprocessors = 2\nnetworkingMode = mirrored\n".utf8).write(
                to: maw.settingsFile)
            let started = try await maw.session(["-e", "true"])
            #expect(started.status == 0, "\(started.standardError)")
            // After the notice about the working directory, when there is one.
            #expect(started.standardError.contains("maw: warning: "), "\(started.standardError)")
            #expect(
                started.standardError.contains("settings:3: maw has no setting \"networkingMode\""),
                "\(started.standardError)")
        }
    }

    // MARK: Switches

    /// `localhostForwarding = false`: a guest listener is not reachable on the Mac.
    @Test func forwardsNothingWithForwardingOff() async throws {
        let port = try MawIntegration.freePort()
        try await withSettings("[maw]\nlocalhostForwarding = false\n") {
            let server = try await maw.startServer(host: "127.0.0.1", port: port)
            defer { Task { await maw.stopServer(server) } }
            // Forwarding would bind the port within a second or two of the listener.
            try await Task.sleep(for: .seconds(3))
            #expect(MawIntegration.refuses(port), "port \(port) is forwarded")
            await maw.stopServer(server)
        }
    }

    /// `interop = false` turns Mac programs off for a distribution without a switch of its own,
    /// and the distribution's `--set-interop true` wins over it.
    @Test func turnsInteropOffUnlessTheDistributionTurnsItOn() async throws {
        let name = maw.distribution
        try await withSettings("[maw]\ninterop = false\n") {
            try clearSwitches()
            let refused = try await maw.guestShell("mac /usr/bin/true; echo \"status=$?\"")
            #expect(refused.output.hasSuffix("status=126\n"), "\(refused.output)")
            let on = try await maw.run(["--manage", name, "--set-interop", "true"])
            #expect(on.status == 0, "\(on.standardError)")
            let allowed = try await maw.guestShell("mac /usr/bin/true; echo \"status=$?\"")
            #expect(allowed.output.hasSuffix("status=0\n"), "\(allowed.output)")
        }
    }

    /// `rosetta = false` and `--set-rosetta false`: no Rosetta for x86_64 programs, which fail
    /// to run as without Rosetta's share; `--set-rosetta true` wins over the file.
    @Test func turnsRosettaOffByTheSettingsOrTheSwitch() async throws {
        let name = maw.distribution
        try await maw.withMacDirectory { mac, linux in
            try RosettaIntegrationTests.copyFixtures(to: mac)
            let run = "\(linux)/x86_64-fixture; echo \"status=$?\""
            // The check needs systemd-binfmt to be active, which the sessions' wait for it
            // (decision record 0030) does not promise after its time limit.
            let rosetta = try RosettaIntegrationTests()
            try await withSettings("[maw]\nrosetta = false\n") {
                try clearSwitches()
                let entries = try await rosetta.registeredEntries()
                #expect(!entries.output.contains("rosetta"), "\(entries.output)")
                let off = try await maw.guestShell(run)
                #expect(!off.output.contains("maw rosetta fixture ok"), "\(off.output)")
                #expect(!off.output.hasSuffix("status=42\n"), "\(off.output)")
                let list = try await maw.run(["--list", "--verbose"])
                let row = list.lines.first { $0.contains(" \(name) ") }
                #expect(row?.split(separator: " ").last == "off", "\(list.output)")

                try #require(
                    try await maw.run(["--manage", name, "--set-rosetta", "true"]).status == 0)
                try await stopDistribution()
                _ = try await rosetta.registeredEntries()
                let on = try await maw.guestShell(run)
                #expect(on.output.hasSuffix("status=42\n"), "\(on.output)")
                try #require(
                    try await maw.run(["--manage", name, "--set-rosetta", "false"]).status == 0)
            }
            try #require(
                try await maw.run(["--manage", name, "--set-rosetta", "true"]).status == 0)
        }
    }

    // MARK: Idle shutdown

    /// `vmIdleTimeout` stops the machine after its value, and `never` keeps it running; the
    /// daemon registered without `--machine-idle-timeout`.
    @Test func stopsTheMachineAfterTheSettingsIdleTimeoutOrNever() async throws {
        try await withSettingsIdleTimeout {
            try await withSettings("[maw]\nvmIdleTimeout = 2s\n") {
                let started = ContinuousClock.now
                #expect(try await maw.session(["-e", "true"]).status == 0)
                let stopped = await maw.eventually(within: .seconds(20)) {
                    (try? await maw.machineRow()) == ""
                }
                #expect(stopped, "the machine did not stop within 20 s")
                #expect(ContinuousClock.now - started >= .seconds(2))
                let lines = try maw.daemonLogLines(since: "\(maw.distribution): starting")
                #expect(
                    lines.contains {
                        $0.contains("no session, forwarded connection, or Mac program for 2 s")
                    }, "\(lines)")
            }
            try await withSettings("[maw]\nvmIdleTimeout = never\n") {
                let started = try await maw.session(["-e", "true"])
                #expect(started.status == 0, "\(started.standardError)")
                let running = try await staysRunning(for: .seconds(10))
                #expect(running, "the machine stopped with vmIdleTimeout = never")
            }
        }
    }

    /// An open forwarded connection and a running Mac program each keep the machine running
    /// without a session, and the machine stops once they have ended.
    @Test func keepsTheMachineRunningWhileItIsBusy() async throws {
        let port = try MawIntegration.freePort()
        let token = MawIntegration.runToken()
        try await withSettingsIdleTimeout {
            try await withSettings("[maw]\nvmIdleTimeout = 2s\n") {
                // A session holds the machine while the server and the connection are set up: a
                // listener alone does not keep it running.
                var holder = try await startHolder()
                // A server detached from every session.
                let script = try await maw.guestShell(
                    "cat > /tmp/maw-settings-server.py",
                    standardInput: Data(MawIntegration.serverScript.utf8))
                try #require(script.status == 0, "\(script.standardError)")
                let detached = try await maw.guestShell(
                    "setsid nohup python3 /tmp/maw-settings-server.py http 127.0.0.1 \(port) "
                        + "> /dev/null 2>&1 < /dev/null &")
                try #require(detached.status == 0, "\(detached.standardError)")
                let forwarded = await maw.eventually(within: .seconds(10)) {
                    !MawIntegration.refuses(port)
                }
                try #require(forwarded, "port \(port) was not forwarded")
                let connection = try Self.openConnection(to: port)
                await endHolder(holder)
                #expect(try await staysRunning(for: .seconds(6)))
                Darwin.close(connection)
                let stopped = await maw.eventually(within: .seconds(20)) {
                    (try? await maw.machineRow()) == ""
                }
                #expect(stopped, "the machine did not stop after the connection closed")

                // A Mac program that outlives its session.
                holder = try await startHolder()
                let program = try await maw.guestShell(
                    "setsid nohup mac /bin/sleep 6.\(token) > /dev/null 2>&1 < /dev/null &")
                try #require(program.status == 0, "\(program.standardError)")
                try #require(await maw.waitForMacProcess(token))
                await endHolder(holder)
                #expect(try await staysRunning(for: .seconds(3)))
                let ended = await maw.eventually(within: .seconds(25)) {
                    (try? await maw.machineRow()) == ""
                }
                #expect(ended, "the machine did not stop after the Mac program ended")
                #expect(await maw.macProcessesEnd(token))
            }
        }
    }
}
