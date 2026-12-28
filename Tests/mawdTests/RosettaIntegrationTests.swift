import CryptoKit
import Foundation
import MawCore
import Testing

/// x86_64 programs through Rosetta (docs/decisions/0028-rosetta.md), on the test distribution,
/// with this branch's guest files. The Mac must have Rosetta, as macOS 27 always has.
///
/// With older guest files installed, run with `MAW_OLDER_GUEST=1`: this suite is then left out,
/// and `RosettaOlderGuestTests` checks that such files boot unchanged.
@Suite(
    .tags(.integration),
    .enabled(
        if: MawIntegration.isEnabled && MawIntegration.environment["MAW_OLDER_GUEST"] != "1",
        "Needs this branch's guest files; with older ones, RosettaOlderGuestTests runs instead."),
    .serialized,
    .timeLimit(.minutes(20))
)
struct RosettaIntegrationTests {
    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    // MARK: Helpers

    static let fixtures = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../Fixtures/rosetta", directoryHint: .isDirectory).standardizedFileURL

    /// Writes the fixtures into the run's own directory, after checking each one's SHA-256
    /// against `SHA256SUMS`.
    static func copyFixtures(to mac: URL) throws {
        let sums = try String(contentsOf: fixtures.appending(path: "SHA256SUMS"), encoding: .utf8)
        for name in ["x86_64-fixture", "x86_64-variant", "x86_64-arguments"] {
            let data = try Data(contentsOf: fixtures.appending(path: name))
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            try #require(sums.contains("\(digest)  \(name)"), "SHA-256 of \(name): \(digest)")
            let target = mac.appending(path: name)
            try data.write(to: target)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: target.path(percentEncoded: false))
        }
    }

    /// Stops the machine, so that the next session boots it with the test daemon's current
    /// options.
    func restart() async throws {
        _ = try await maw.run(["--terminate", maw.distribution, "--force"])
        try await Task.sleep(for: .seconds(1))
    }

    /// Waits, with a time limit, until systemd-binfmt has finished its run, which registers
    /// `maw-macos.conf` and `maw-rosetta.conf` (pull request 48, note 1), and prints what
    /// `/proc/sys/fs/binfmt_misc` holds then.
    func registeredEntries() async throws -> DebugBootProcess.Result {
        let result = try await maw.guestShell(
            """
            i=0
            while [ "$(systemctl is-active systemd-binfmt)" != active ] && [ $i -lt 100 ]; do
              i=$((i + 1)); sleep 0.1
            done
            echo "systemd-binfmt: $(systemctl is-active systemd-binfmt)"
            ls /proc/sys/fs/binfmt_misc
            """, root: true)
        try #require(result.output.contains("systemd-binfmt: active"), "\(result.output)")
        return result
    }

    func entry(_ name: String) async throws -> String {
        try await maw.guestShell("cat /proc/sys/fs/binfmt_misc/\(name) 2>&1", root: true).output
    }

    // MARK: The share and the entry

    /// The share is mounted read-only, with root as its files' owner whoever looks first, and
    /// Rosetta's entry is registered with P and F, also after a restart of systemd-binfmt.
    @Test func mountsTheShareAndRegistersTheEntry() async throws {
        try await restart()
        // The default user looks first.
        let owners = try await maw.guestShell("stat -c '%u:%g %n' /run/maw/rosetta/rosetta")
        #expect(owners.output.hasPrefix("0:0 "), "\(owners.output)\(owners.standardError)")
        let entries = try await registeredEntries()
        #expect(entries.lines.contains("maw-rosetta"))
        let rosetta = try await entry("maw-rosetta")
        #expect(rosetta.contains("enabled"))
        #expect(rosetta.contains("interpreter /run/maw/rosetta/rosetta"))
        #expect(rosetta.contains("flags: PF"), "\(rosetta)")
        #expect(rosetta.contains("magic 7f454c4602010100000000000000000002003e00"))
        #expect(rosetta.contains("mask fffffffffffefe00fffffffffffffffffeffffff"))

        let mount = try await maw.guestShell(
            "findmnt -n -o FSTYPE,OPTIONS /run/maw/rosetta; touch /run/maw/rosetta/x 2>&1; true",
            root: true)
        #expect(mount.output.contains("virtiofs"), "\(mount.output)")
        for option in ["ro", "nosuid", "nodev", "uid=0", "gid=0"] {
            #expect(mount.output.contains(option), "\(option): \(mount.output)")
        }
        #expect(mount.output.contains("Read-only file system"), "\(mount.output)")

        _ = try await maw.guestShell("systemctl restart systemd-binfmt", root: true)
        _ = try await registeredEntries()
        #expect(try await entry("maw-rosetta").contains("flags: PF"))
        for macho in ["maw-macho-arm64", "maw-macho-universal"] {
            let text = try await entry(macho)
            #expect(text.contains("interpreter /run/maw/mac-exec") && text.contains("flags: PF"))
        }

        let console = maw.consoleLogLines(of: maw.distribution)
        #expect(
            MawIntegration.virtiofsTags(console).last == ["maw-mac", "maw-rosetta"],
            "\(MawIntegration.virtiofsTags(console))")
        #expect(
            console.contains(
                "maw-initramfs: /run/maw/rosetta: mounted the share maw-rosetta, read-only"))
        let status = try await maw.run(["--status"])
        #expect(status.output.contains("Rosetta: installed."), "\(status.output)")
    }

    // MARK: Running x86_64 programs

    /// The fixture runs from the run's own directory under /mnt/mac and from the distribution's
    /// /tmp, started directly with `maw -e`, without a shell (pull request 48, note 6).
    @Test func runsTheFixture() async throws {
        try await maw.withMacDirectory { mac, linux in
            try Self.copyFixtures(to: mac)
            _ = try await registeredEntries()
            let shared = try await maw.session(["-e", "\(linux)/x86_64-fixture"])
            #expect(shared.status == 42, "\(shared.standardError)")
            #expect(shared.output == "maw rosetta fixture ok\n")
            _ = try await maw.guestShell(
                "cp \(linux)/x86_64-fixture /tmp/maw-rosetta-fixture && chmod 755 /tmp/maw-rosetta-fixture"
            )
            let local = try await maw.session(["-e", "/tmp/maw-rosetta-fixture"])
            #expect(local.status == 42, "\(local.standardError)")
            #expect(local.output == "maw rosetta fixture ok\n")
            _ = try await maw.guestShell("rm -f /tmp/maw-rosetta-fixture")
        }
    }

    /// An x86_64 program gets its argv[0] (the P flag), its arguments, and its environment, and
    /// a signal ends it (pull request 48, note 2).
    @Test func passesArgumentsEnvironmentAndSignals() async throws {
        try await maw.withMacDirectory { mac, linux in
            try Self.copyFixtures(to: mac)
            _ = try await registeredEntries()
            let program = "\(linux)/x86_64-arguments"
            let plain = try await maw.guestShell("MAW_FIXTURE='a b' \(program) one")
            #expect(
                plain.output
                    == "argv0=\(program)\nargc=2\nargv1=one\nenv=a b\n",
                "\(plain.output)\(plain.standardError)")
            #expect(plain.status == 0)
            let renamed = try await maw.guestShell("bash -c 'exec -a renamed \(program)'")
            #expect(renamed.output.hasPrefix("argv0=renamed\nargc=1\n"), "\(renamed.output)")

            let waiting = try maw.start(["-d", maw.distribution, "-e", program, "wait"])
            defer { waiting.signal(SIGKILL) }
            let started = await maw.eventually(within: .seconds(10)) {
                waiting.output.contains("argv1=wait")
            }
            try #require(started, "\(waiting.output)")
            _ = try await maw.guestShell("pkill -TERM -f 'x86_64-arguments wait'")
            let ended = await waiting.waitForExit(timeout: .seconds(10))
            #expect(ended.status == 143, "\(ended.output)\(ended.standardError)")
        }
    }

    // MARK: Without C

    /// A root-owned setuid x86_64 program runs with its caller's rights; with
    /// ROSETTA_DEBUGSERVER_PORT set, any listener and the waiting process belong to the
    /// caller, never to root (docs/decisions/0028-rosetta.md, decision 4).
    @Test func runsSetuidProgramsWithTheCallersRights() async throws {
        try await maw.withMacDirectory { mac, linux in
            try Self.copyFixtures(to: mac)
            _ = try await registeredEntries()
            let uid = try await maw.guestShell("id -u").output
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let setup = try await maw.guestShell(
                """
                set -e
                mkdir -p /var/tmp/maw-rosetta-test
                cp \(linux)/x86_64-variant /var/tmp/maw-rosetta-test/variant-suid
                chown root:root /var/tmp/maw-rosetta-test/variant-suid
                chmod 4755 /var/tmp/maw-rosetta-test/variant-suid
                cp \(linux)/x86_64-fixture /var/tmp/maw-rosetta-test/fixture-xo
                chown root:root /var/tmp/maw-rosetta-test/fixture-xo
                chmod 0711 /var/tmp/maw-rosetta-test/fixture-xo
                """, root: true)
            try #require(setup.status == 0, "\(setup.standardError)")

            // Without the variable: the caller's rights, and no secure mode.
            let plain = try await maw.session(["-e", "/var/tmp/maw-rosetta-test/variant-suid"])
            #expect(plain.output == "euid=\(uid) at_secure=0\n", "\(plain.output)")

            // With it: the waiting process and its listener are the caller's.
            let debug = try await maw.guestShell(
                """
                unshare --net sh -c '
                  ip link set lo up
                  timeout -s KILL 10 runuser -u \(maw.user) -- env ROSETTA_DEBUGSERVER_PORT=47001 \\
                    /var/tmp/maw-rosetta-test/variant-suid > /dev/null 2>&1 &
                  i=0; while [ -z "$(ss -ltnH)" ] && [ $i -lt 50 ]; do i=$((i + 1)); sleep 0.1; done
                  ss -ltnpH
                  for pid in $(ss -ltnpH | grep -o "pid=[0-9]*" | cut -d= -f2); do
                    echo "listener $pid: $(grep "^Uid:" /proc/$pid/status)"
                  done
                  for pid in $(pgrep -x variant-suid); do
                    echo "process $pid: $(grep "^Uid:" /proc/$pid/status)"
                  done
                  pkill -KILL -x variant-suid; wait
                '
                """, root: true)
            print("rosetta: debug server: \(debug.output.debugDescription)")
            // The program by its name, not its command line, which the root-owned shell,
            // timeout, and runuser around it also contain.
            let uids = debug.lines.filter { $0.hasPrefix("listener ") || $0.hasPrefix("process ") }
            #expect(
                uids.contains { $0.hasPrefix("process ") }, "\(debug.output)\(debug.standardError)")
            for line in uids {
                let fields = line.split(separator: "\t").map(String.init)
                // "Uid:" real, effective, saved, file system.
                #expect(fields.count == 5 && fields[2] == uid && fields[3] == uid, "\(line)")
                #expect(!fields.dropFirst().contains("0"), "\(line)")
            }

            // An execute-only x86_64 program that its caller may not read.
            let executeOnly = try await maw.session(["-e", "/var/tmp/maw-rosetta-test/fixture-xo"])
            print(
                "rosetta: execute-only x86_64 program: status \(executeOnly.status), output"
                    + " \(executeOnly.output.debugDescription), error"
                    + " \(executeOnly.standardError.debugDescription)")
            #expect(executeOnly.status != 42, "an execute-only x86_64 program ran")
            _ = try await maw.guestShell("rm -rf /var/tmp/maw-rosetta-test", root: true)
        }
    }

    // MARK: Without Rosetta

    /// With `mawd serve --rosetta-not-installed`, the entry that stands in for Rosetta's names
    /// the cause in place of the program, and `maw --status` says so.
    @Test func standsInWhenRosettaIsNotInstalled() async throws {
        defer { try? maw.reinstallDaemon() }
        try await maw.registerDaemon(["--rosetta-not-installed"])
        try await restart()
        try await maw.withMacDirectory { mac, linux in
            try Self.copyFixtures(to: mac)
            _ = try await registeredEntries()
            let stub = try await entry("maw-rosetta")
            #expect(stub.contains("interpreter /run/maw/rosetta-missing"), "\(stub)")
            #expect(stub.contains("flags: PF"))
            let mounted = try await maw.guestShell("findmnt /run/maw/rosetta; true", root: true)
            #expect(mounted.output.isEmpty, "\(mounted.output)")

            let run = try await maw.session(["-e", "\(linux)/x86_64-fixture"])
            #expect(run.status == 126)
            #expect(run.output.isEmpty)
            #expect(run.standardError.contains("this x86_64 program needs Rosetta"))
            #expect(run.standardError.contains("maw --terminate \(maw.distribution)"))
            let partOfMacOS = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
            #expect(run.standardError.contains("softwareupdate") == !partOfMacOS)

            let status = try await maw.run(["--status"])
            #expect(status.output.contains("Rosetta: not "), "\(status.output)")
            #expect(status.output.contains("softwareupdate") == !partOfMacOS)
        }
        try await restart()
    }

    /// With `mawd serve --without-rosetta`, the machine has no share and no Rosetta entry of
    /// either kind, and an x86_64 program is refused by the kernel.
    @Test func hasNothingWithoutRosetta() async throws {
        defer { try? maw.reinstallDaemon() }
        try await maw.registerDaemon(["--without-rosetta"])
        try await restart()
        try await maw.withMacDirectory { mac, linux in
            try Self.copyFixtures(to: mac)
            let entries = try await registeredEntries()
            #expect(!entries.lines.contains("maw-rosetta"), "\(entries.output)")
            let run = try await maw.session(["-e", "\(linux)/x86_64-fixture"])
            #expect(run.status != 0 && run.status != 42)
            #expect(run.standardError.contains("Exec format error"), "\(run.standardError)")
            #expect(
                MawIntegration.virtiofsTags(maw.consoleLogLines(of: maw.distribution)).last
                    == ["maw-mac"])
        }
        try await restart()
    }

    /// With `mawd serve --rosetta-share-fails`, the machine cannot be configured with the share
    /// and is started once more without it (docs/decisions/0028-rosetta.md, decision 6): it
    /// runs, the entry that stands in for Rosetta's names the daemon's log, and `maw --status`
    /// names the distribution until a start with the share.
    @Test func startsWithoutTheShareWhenItFails() async throws {
        defer { try? maw.reinstallDaemon() }
        try await maw.registerDaemon(["--rosetta-share-fails"])
        try await restart()
        try await maw.withMacDirectory { mac, linux in
            try Self.copyFixtures(to: mac)
            _ = try await registeredEntries()
            let stub = try await entry("maw-rosetta")
            #expect(stub.contains("interpreter /run/maw/rosetta-missing"), "\(stub)")
            #expect(
                MawIntegration.virtiofsTags(maw.consoleLogLines(of: maw.distribution)).last
                    == ["maw-mac"])
            let configured = try maw.daemonLogLines(
                since: "\(maw.distribution): could not be configured with Rosetta's share")
            #expect(
                configured.contains {
                    $0.contains("\(maw.distribution): started without Rosetta's share")
                },
                "\(configured)")

            let run = try await maw.session(["-e", "\(linux)/x86_64-fixture"])
            #expect(run.status == 126)
            #expect(run.output.isEmpty)
            #expect(
                run.standardError.contains("could not give Rosetta to this distribution"),
                "\(run.standardError)")
            #expect(run.standardError.contains("mawd.log"))

            let status = try await maw.run(["--status"])
            #expect(
                status.output.contains("could not be given to \(maw.distribution)"),
                "\(status.output)")
        }
        try await restart()
        // With the daemon's usual options again, the next start has the share, and clears the
        // distribution from the status.
        try maw.reinstallDaemon()
        _ = try await registeredEntries()
        let status = try await maw.run(["--status"])
        #expect(status.output.contains("Rosetta: installed."), "\(status.output)")
    }

    // MARK: Shutdown

    /// A machine with the share and the entry shuts down cleanly: the console shows no failed
    /// unmount of /run/maw/rosetta (pull request 48, note 10). The search covers the log of the
    /// whole run on purpose, so it checks every shutdown before this one too, whichever test
    /// caused it.
    @Test func shutsDownCleanlyWithTheShare() async throws {
        try await restart()
        _ = try await registeredEntries()
        _ = try await maw.run(["--terminate", maw.distribution, "--force"])
        let console = maw.consoleLogLines(of: maw.distribution)
        let failures = console.filter {
            $0.contains("/run/maw/rosetta") && ($0.contains("Failed") || $0.contains("busy"))
        }
        #expect(failures.isEmpty, "\(failures)")
        let shutdown = try maw.daemonLogLines(since: "\(maw.distribution): stopped")
            .first { $0.contains("shutdown:") }
        print("rosetta: \(shutdown ?? "no shutdown line")")
        #expect(shutdown?.contains("shutdown: clean") == true, "\(shutdown ?? "")")
    }
}

/// With older guest files and this branch's daemon (docs/decisions/0028-rosetta.md,
/// "Compatibility"): the machine boots with the share and the new arguments, and nothing is
/// mounted or registered for Rosetta. Runs only with `MAW_OLDER_GUEST=1`.
@Suite(
    .tags(.integration),
    .enabled(
        if: MawIntegration.isEnabled && MawIntegration.environment["MAW_OLDER_GUEST"] == "1",
        "Only with older guest files installed (MAW_OLDER_GUEST=1)."),
    .serialized
)
struct RosettaOlderGuestTests {
    let maw: MawIntegration

    init() throws {
        maw = try MawIntegration()
    }

    @Test func bootsUnchanged() async throws {
        _ = try await maw.run(["--terminate", maw.distribution, "--force"])
        try await Task.sleep(for: .seconds(1))
        let result = try await maw.guestShell(
            """
            i=0
            while [ "$(systemctl is-active systemd-binfmt)" != active ] && [ $i -lt 100 ]; do
              i=$((i + 1)); sleep 0.1
            done
            echo "systemd-binfmt: $(systemctl is-active systemd-binfmt)"
            ls /proc/sys/fs/binfmt_misc
            echo "mount: $(findmnt -n /run/maw/rosetta)"
            echo "file: $(ls /run/binfmt.d)"
            tr ' ' '\\n' < /proc/cmdline | grep '^maw\\.'
            """, root: true)
        #expect(result.status == 0)
        #expect(result.output.contains("systemd-binfmt: active"), "\(result.output)")
        #expect(!result.lines.contains("maw-rosetta"), "\(result.output)")
        #expect(result.lines.contains("mount: "), "\(result.output)")
        #expect(!result.output.contains("maw-rosetta.conf"))
        #expect(result.lines.contains("maw.rosetta=maw-rosetta"), "\(result.output)")
        #expect(result.lines.contains("maw.distro=\(maw.distribution)"))
        #expect(
            MawIntegration.virtiofsTags(maw.consoleLogLines(of: maw.distribution)).last
                == ["maw-mac", "maw-rosetta"])
    }
}
