import Foundation
import Testing

/// What the stop suites share: scripts run as root in a test distribution, and the lines that
/// the test daemon's log gained since a point.
struct StopSupport {
    let maw: MawIntegration

    /// Runs `script` as root in `sh`, from its standard input, and requires it to succeed.
    @discardableResult
    func root(
        _ script: String, in name: String, timeout: Duration = .seconds(200),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> DebugBootProcess.Result {
        let result = try await maw.run(
            ["-d", name, "-u", "root", "-e", "sh", "-s"], standardInput: Data(script.utf8),
            timeout: timeout)
        try #require(
            result.status == 0, "\(result.output)\(result.standardError)",
            sourceLocation: sourceLocation)
        return result
    }

    /// Writes `text` to `path` in the distribution, as root.
    func put(_ text: String, at path: String, in name: String) async throws {
        let result = try await maw.run(
            ["-d", name, "-u", "root", "-e", "sh", "-c", "cat > \(path)"],
            standardInput: Data(text.utf8))
        try #require(result.status == 0, "\(result.standardError)")
    }

    /// Waits for the end of the boot, then stops apt's timers and waits until its services are
    /// inactive, each with a time limit, since Ubuntu starts them at a random time.
    static let quietApt = """
        timeout 60 systemctl is-system-running --wait > /dev/null
        systemctl stop apt-daily.timer apt-daily-upgrade.timer
        i=0
        while systemctl is-active --quiet apt-daily.service apt-daily-upgrade.service ||
            [ "$(systemctl show -P ActiveState apt-daily.service)" = activating ] ||
            [ "$(systemctl show -P ActiveState apt-daily-upgrade.service)" = activating ]; do
            i=$((i + 1))
            [ $i -lt 240 ] || { echo "apt's services did not end" >&2; exit 1; }
            sleep 0.5
        done

        """

    func logLines() -> [String] {
        let log = maw.logDirectory.appending(path: "mawd.log")
        return String(decoding: (try? Data(contentsOf: log)) ?? Data(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
    }

    /// The lines of the log after its first `count` that are about `name` and contain `text`.
    func lines(of name: String, after count: Int, containing text: String) -> [String] {
        logLines().dropFirst(count).filter { $0.contains(" \(name): ") && $0.contains(text) }
    }

    func postponements(of name: String, after count: Int) -> [String] {
        lines(of: name, after: count, containing: "idle stop postponed")
    }

    func stops(of name: String, after count: Int) -> [String] {
        lines(of: name, after: count, containing: "stopped because")
    }

    /// Waits until the idle stop of `name` has been postponed `times` times or its machine has
    /// stopped, and requires the former.
    func requirePostponed(
        _ name: String, times: Int, after count: Int,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        _ = await maw.eventually(within: .seconds(60)) {
            postponements(of: name, after: count).count >= times
                || !stops(of: name, after: count).isEmpty
        }
        try #require(
            stops(of: name, after: count).isEmpty,
            "the busy guest was stopped: \(stops(of: name, after: count))",
            sourceLocation: sourceLocation)
        try #require(
            postponements(of: name, after: count).count >= times,
            "\(logLines().dropFirst(count))", sourceLocation: sourceLocation)
    }

    /// Waits until the machine of `name` has stopped, and returns the log's line about it.
    func requireStop(
        of name: String, after count: Int, within limit: Duration,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> String {
        _ = await maw.eventually(within: limit) { !stops(of: name, after: count).isEmpty }
        return try #require(
            stops(of: name, after: count).first,
            "\(name) did not stop within \(limit): \(logLines().dropFirst(count))",
            sourceLocation: sourceLocation)
    }
}

/// An idle stop asks the guest first (docs/decisions/0031-stopping-a-busy-guest.md). The test
/// daemon's idle timeout is a few seconds.
@Suite(
    .tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized,
    .timeLimit(.minutes(20)))
struct IdleStopIntegrationTests {
    let maw: MawIntegration
    let support: StopSupport

    init() throws {
        maw = try MawIntegration()
        support = StopSupport(maw: maw)
    }

    /// Holds dpkg's lock as apt does, with fcntl (flock would not be seen), and goes on at
    /// SIGTERM, as unattended-upgrade does until its current step ends.
    static let holder = #"""
        import fcntl, signal, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        f = open("/var/lib/dpkg/lock-frontend", "a")
        fcntl.lockf(f, fcntl.LOCK_EX)
        open("/run/maw-held", "w").write("held")
        time.sleep(600)
        """#

    @Test func doesNotStopWhileTheDpkgLockIsHeld() async throws {
        try await maw.withDistribution("locked") { name in
            try await support.put(Self.holder, at: "/var/tmp/maw-hold.py", in: name)
            let start = support.logLines().count
            // The stop settings of apt-daily-upgrade.service.
            try await support.root(
                StopSupport.quietApt + """
                    systemd-run --quiet --unit=maw-hold -p KillMode=process \
                        -p TimeoutStopSec=900 python3 /var/tmp/maw-hold.py
                    i=0
                    while [ ! -e /run/maw-held ]; do
                        i=$((i + 1))
                        [ $i -lt 100 ] || exit 1
                        sleep 0.1
                    done
                    """, in: name)
            try await support.requirePostponed(name, times: 3, after: start)
            let postponed = support.postponements(of: name, after: start)
            #expect(
                postponed[0].contains("/var/lib/dpkg/lock-frontend"), "\(postponed)")
            #expect(
                postponed.dropFirst().allSatisfy { !$0.contains("/var/lib/dpkg") },
                "the reason is logged once: \(postponed)")

            let released = support.logLines().count
            try await support.root(
                "systemctl kill --signal=KILL --kill-whom=all maw-hold.service", in: name)
            let stop = try await support.requireStop(
                of: name, after: released, within: .seconds(60))
            #expect(stop.contains("it was idle; shutdown: clean after"), "\(stop)")
        }
    }

    /// Ubuntu's own `delay` inhibitor and `unattended-upgrade-shutdown`, which run from the boot
    /// on, do not count. The distribution is a fresh one, with nothing of the tests in it.
    @Test func aStockUbuntuGuestIsNotBusy() async throws {
        try await maw.withDistribution("stock") { name in
            let start = support.logLines().count
            let state = try await support.root(
                StopSupport.quietApt + """
                    i=0
                    until systemd-inhibit --list --no-pager | grep -q unattended-upgr; do
                        i=$((i + 1))
                        [ $i -lt 100 ] || { systemd-inhibit --list --no-pager; exit 1; }
                        sleep 0.1
                    done
                    systemd-inhibit --list --no-pager
                    """, in: name)
            #expect(state.output.contains("delay"), "\(state.output)")
            let asked = support.logLines().count
            let stop = try await support.requireStop(of: name, after: asked, within: .seconds(60))
            #expect(stop.contains("it was idle; shutdown: clean after"), "\(stop)")
            #expect(support.postponements(of: name, after: start).isEmpty)
            let idle = support.lines(
                of: name, after: asked, containing: "no session, forwarded connection")
            #expect(idle.last?.contains("its guest is not busy") == true, "\(idle)")
        }
    }

    /// A program that asks logind not to be stopped, in a real guest, so that an agent that finds
    /// no logind there, and so asks for no inhibitors, fails here.
    @Test func aBlockingInhibitorPostponesTheIdleStop() async throws {
        try await maw.withDistribution("inhibitor") { name in
            let start = support.logLines().count
            try await support.root(
                StopSupport.quietApt + """
                    systemd-run --quiet --unit=maw-inhibit systemd-inhibit --what=shutdown \
                        --mode=block --who=backup --why='Writing an archive' sleep 600
                    i=0
                    until systemd-inhibit --list --no-pager | grep -q 'Writing an archive'; do
                        i=$((i + 1))
                        [ $i -lt 100 ] || exit 1
                        sleep 0.1
                    done
                    """, in: name)
            try await support.requirePostponed(name, times: 1, after: start)
            let postponed = support.postponements(of: name, after: start)
            #expect(
                postponed[0].contains(#""backup" asks not to be stopped: "Writing an archive""#),
                "\(postponed)")

            let released = support.logLines().count
            try await support.root("systemctl stop maw-inhibit.service", in: name)
            let stop = try await support.requireStop(
                of: name, after: released, within: .seconds(60))
            #expect(stop.contains("it was idle; shutdown: clean after"), "\(stop)")
        }
    }

    /// A small local package, built here and installed from no repository, whose postinst
    /// waits, with a limit of its own, until `/run/maw-go` exists.
    static let buildPackage = #"""
        mkdir -p /var/tmp/maw-slow-package/DEBIAN
        cat > /var/tmp/maw-slow-package/DEBIAN/control <<'CONTROL'
        Package: maw-slow-package
        Version: 1.0
        Architecture: all
        Maintainer: maw tests <root@localhost>
        Description: A local package of maw's integration tests, which holds no files.
        CONTROL
        cat > /var/tmp/maw-slow-package/DEBIAN/postinst <<'POSTINST'
        #!/bin/sh
        trap '' TERM
        touch /run/maw-postinst
        i=0
        while [ ! -e /run/maw-go ] && [ $i -lt 3000 ]; do i=$((i + 1)); sleep 0.1; done
        exit 0
        POSTINST
        chmod 755 /var/tmp/maw-slow-package/DEBIAN/postinst
        dpkg-deb --build /var/tmp/maw-slow-package /var/tmp/maw-slow-package.deb > /dev/null

        """#

    /// `dpkg -i` runs in a unit of its own, with no session open, and the idle stop waits until
    /// it has ended, so that dpkg's database is consistent after the next boot.
    @Test func anOrderlyStopLeavesDpkgConsistent() async throws {
        try await maw.withDistribution("dpkg") { name in
            let start = support.logLines().count
            try await support.root(
                StopSupport.quietApt + Self.buildPackage + """
                    systemd-run --quiet --unit=maw-install -p KillMode=process \
                        -p TimeoutStopSec=900 dpkg -i /var/tmp/maw-slow-package.deb
                    i=0
                    while [ ! -e /run/maw-postinst ]; do
                        i=$((i + 1))
                        [ $i -lt 100 ] || exit 1
                        sleep 0.1
                    done
                    """, in: name)
            _ = await maw.eventually(within: .seconds(60)) {
                !support.postponements(of: name, after: start).isEmpty
                    || !support.stops(of: name, after: start).isEmpty
            }
            let early = support.stops(of: name, after: start)
            if early.isEmpty {
                try await support.requirePostponed(name, times: 1, after: start)
            }
            let asked = support.logLines().count
            if early.isEmpty {
                try await support.root("touch /run/maw-go", in: name)
                let stop = try await support.requireStop(
                    of: name, after: asked, within: .seconds(60))
                #expect(stop.contains("it was idle; shutdown: clean after"), "\(stop)")
            }
            #expect(early.isEmpty, "the guest was stopped during postinst: \(early)")

            let audit = try await support.root(
                """
                dpkg --audit
                dpkg-query -W -f '${Package} ${Status}\\n' maw-slow-package
                """, in: name)
            #expect(
                audit.output == "maw-slow-package install ok installed\n", "\(audit.output)")
            try await support.root("dpkg --purge --force-all maw-slow-package", in: name)
        }
    }

    /// A package whose configuration was interrupted is named in mawd.log after the next start
    /// and in `maw --status`. The test writes the state that dpkg would have left into dpkg's
    /// own database of a distribution that it then removes; it installs nothing.
    @Test func reportsAHalfConfiguredPackageAfterTheStart() async throws {
        try await maw.withDistribution("audit") { name in
            try await support.root(
                StopSupport.quietApt + """
                    cat >> /var/lib/dpkg/status <<'STATUS'

                    Package: maw-half-configured
                    Status: install ok half-configured
                    Priority: optional
                    Section: misc
                    Maintainer: maw tests <root@localhost>
                    Architecture: all
                    Version: 1.0
                    Description: A record of maw's integration tests.
                    STATUS
                    """, in: name)
            let terminate = try await maw.run(["--terminate", name])
            try #require(terminate.status == 0, "\(terminate.standardError)")
            let start = support.logLines().count
            // A session holds the machine until the warning is there.
            let hold = try maw.start(["-d", name, "-e", "sleep", "60"])
            defer { DialBackSecurityTests.kill(hold) }
            let reported = await maw.eventually(within: .seconds(45)) {
                (try? await maw.run(["--status"]).output)?.contains("dpkg --configure -a") == true
            }
            let status = try await maw.run(["--status"])
            #expect(reported, "\(status.output)")
            #expect(
                status.output.contains("\(name)") && status.output.contains("maw-half-configured"),
                "\(status.output)")
            #expect(
                !support.lines(of: name, after: start, containing: "maw-half-configured").isEmpty,
                "\(support.logLines().dropFirst(start))")
        }
    }
}

/// Stops of guests that are not busy, up to the limit of 100 seconds
/// (docs/decisions/0031-stopping-a-busy-guest.md), on the shared test distribution.
@Suite(
    .tags(.integration), .enabled(if: MawIntegration.isEnabled), .serialized,
    .timeLimit(.minutes(20)))
struct OrderlyStopIntegrationTests {
    let maw: MawIntegration
    let support: StopSupport

    init() throws {
        maw = try MawIntegration()
        support = StopSupport(maw: maw)
    }

    /// launchd gives the daemon time to wait for its guests: a service of this one needs 8
    /// seconds to stop, more than launchd's default allows.
    @Test func aDaemonExitWaitsForItsGuest() async throws {
        try await support.root(
            StopSupport.quietApt + """
                systemctl reset-failed maw-slow.service 2> /dev/null
                systemd-run --quiet --unit=maw-slow -p ExecStop='/bin/sleep 8' sleep 600
                """, in: maw.distribution)
        let start = support.logLines().count
        // Registers the test daemon again, as `mawd install` does: launchd stops the old one.
        try await maw.registerDaemon([])
        defer { try? maw.reinstallDaemon() }
        let stop = try #require(
            support.stops(of: maw.distribution, after: start).first,
            "the daemon was ended before its guest stopped: \(support.logLines().dropFirst(start))")
        let clean = try #require(
            stop.firstMatch(of: /shutdown: clean after (\d+) ms via the guest agent/), "\(stop)")
        #expect(Int(clean.1).map { $0 >= 8000 } == true, "\(stop)")
    }

    /// systemd kills a service that ignores SIGTERM after 90 seconds; the daemon waits for that,
    /// and `maw` says on standard error that it does.
    @Test func aServiceMayTakeSystemdsWholeLimitToStop() async throws {
        try await support.root(
            StopSupport.quietApt + """
                rm -f /run/maw-stuck
                systemctl reset-failed maw-stuck.service 2> /dev/null
                systemd-run --quiet --unit=maw-stuck \
                    sh -c 'trap "" TERM; : > /run/maw-stuck; while :; do sleep 1; done'
                i=0
                while [ ! -e /run/maw-stuck ]; do
                    i=$((i + 1))
                    [ $i -lt 100 ] || exit 1
                    sleep 0.1
                done
                """, in: maw.distribution)
        let start = support.logLines().count
        let terminate = try await maw.run(
            ["--terminate", maw.distribution], timeout: .seconds(150))
        #expect(terminate.status == 0)
        #expect(
            terminate.standardError.hasPrefix(
                "Waiting for \(maw.distribution) to shut down, if it is not busy."),
            "\(terminate.standardError)")
        let stop = try await support.requireStop(
            of: maw.distribution, after: start, within: .seconds(5))
        let clean = try #require(
            stop.firstMatch(of: /shutdown: clean after (\d+) ms via the guest agent/), "\(stop)")
        #expect(Int(clean.1).map { $0 >= 85_000 } == true, "\(stop)")
    }

    /// Virtualization.framework's stop request presses the guest's power key, which logind
    /// answers with an orderly power-off, when the agent has ended and when it hangs.
    @Test(arguments: [
        "systemctl stop maw-agent.service",
        "kill -STOP $(systemctl show -P MainPID maw-agent.service)",
    ])
    func theStopRequestStopsAGuestWhoseAgentDoesNotAnswer(_ lose: String) async throws {
        try await maw.withMacDirectory { mac, linux in
            let start = support.logLines().count
            // The session loses its agent here, and so never ends by itself; the file on the
            // Mac says that the agent is gone, and in which boot.
            let session = try maw.start(
                ["-d", maw.distribution, "-u", "root", "-e", "sh", "-s"],
                standardInput: Data(
                    (StopSupport.quietApt + """
                        \(lose)
                        tr -d - < /proc/sys/kernel/random/boot_id > '\(linux)/lost'
                        sleep 600

                        """).utf8))
            defer { DialBackSecurityTests.kill(session) }
            let file = mac.appending(path: "lost")
            let lost = await maw.eventually(within: .seconds(150)) {
                (try? String(contentsOf: file, encoding: .utf8))?.count == 33
            }
            try #require(lost, "the agent was not stopped")
            let boot = try String(contentsOf: file, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Without --force, a guest that cannot say whether it is busy is not stopped.
            let refused = try await maw.run(["--terminate", maw.distribution])
            #expect(refused.status == 1, "\(refused.standardError)")
            #expect(
                refused.standardError.contains("maw could not tell whether it is busy"),
                "\(refused.standardError)")
            let terminate = try await maw.run(
                ["--terminate", maw.distribution, "--force"], timeout: .seconds(150))
            #expect(terminate.status == 0, "\(terminate.standardError)")
            let stop = try await support.requireStop(
                of: maw.distribution, after: start, within: .seconds(5))
            #expect(
                stop.firstMatch(of: /shutdown: clean after \d+ ms via a stop request/) != nil,
                "\(stop); \(maw.consoleLogLines(of: maw.distribution).suffix(5))")
            // By its ID, and once the next boot has finished: `-b -1` found nothing while
            // systemd-journald was still starting.
            let journal = try await support.root(
                StopSupport.quietApt + """

                    journalctl -b \(boot) --no-pager -o cat 2>&1 |
                        grep -E 'Power key|System Power Off|No journal|not found' || true
                    """, in: maw.distribution)
            #expect(journal.output.contains("Power key pressed"), "\(journal.output)")
            #expect(journal.output.contains("System Power Off"), "\(journal.output)")
        }
    }
}
