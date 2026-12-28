import Foundation
import MawCore
import MawProtocol
import Testing

/// `/etc/maw.conf`, `swap`, `dnsTunneling`, the clock, and the sessions' wait for
/// systemd-binfmt (docs/decisions/0030-guest-settings-and-lifecycle.md) on the test
/// distribution, with this branch's guest files: the installed ones, or those of
/// `MAW_TEST_KERNEL_DIRECTORY`.
@Suite(
    .tags(.integration),
    .enabled(
        if: MawIntegration.isEnabled && MawIntegration.environment["MAW_OLDER_GUEST"] != "1",
        "Needs this branch's guest files."),
    .serialized,
    .timeLimit(.minutes(20)))
struct GuestSettingsIntegrationTests {
    let maw: MawIntegration
    let settings: SettingsIntegrationTests

    init() throws {
        maw = try MawIntegration()
        settings = try SettingsIntegrationTests()
    }

    // MARK: Helpers

    /// Runs `body` with `file` in the guest holding `text` after what it held, from the
    /// distribution's next start, and puts the file back afterwards, also when `body` throws.
    func withGuestFile(
        _ file: String, _ text: String, _ body: () async throws -> Void
    ) async throws {
        let saved = "/var/tmp/maw-saved-file"
        let write = try await maw.guestShell(
            "mkdir -p $(dirname \(file)) && rm -f \(saved) && "
                + "{ [ ! -e \(file) ] || cp -p \(file) \(saved); } && cat >> \(file) && sync",
            root: true, standardInput: Data(text.utf8))
        try #require(write.status == 0, "\(write.standardError)")
        func restore() async throws {
            let result = try await maw.guestShell(
                "rm -f \(file) && { [ ! -e \(saved) ] || mv \(saved) \(file); } && sync",
                root: true)
            try #require(result.status == 0, "\(result.standardError)")
            try await settings.stopDistribution()
        }
        try await settings.stopDistribution()
        do {
            try await body()
        } catch {
            try? await restore()
            throw error
        }
        try await restore()
    }

    /// Waits, with a time limit, until `multi-user.target` is active and no job is left.
    func waitForBoot() async throws {
        let booted = await maw.eventually(within: .seconds(60)) {
            let state = try? await maw.guestShell("systemctl is-system-running")
            return ["running\n", "degraded\n"].contains(state?.output)
        }
        try #require(booted, "systemd did not finish the boot within 60 s")
    }

    // MARK: /etc/maw.conf

    /// Each feature stays off from the next start to the one after the file is put back, with
    /// messages that name the file, also in `maw --list --verbose`.
    @Test func turnsOffWhatMawConfTurnsOff() async throws {
        let check = """
            findmnt -n -o FSTYPE /mnt/mac; echo "mount=$?"
            mac /usr/bin/true; echo "mac=$?"
            echo "browser=$BROWSER"
            test -e /run/maw/rosetta/rosetta; echo "rosetta=$?"
            """
        let text = """

            [automount]
            enabled = false
            [interop]
            enabled = false
            rosetta = false
            browser = false
            [network]
            """
        try await withGuestFile("/etc/maw.conf", text) {
            let off = try await maw.guestShell(check)
            #expect(off.output == "mount=1\nmac=126\nbrowser=\nrosetta=1\n", "\(off.output)")
            #expect(
                off.standardError.contains(
                    "mac: Mac programs are switched off in this distribution's /etc/maw.conf;"),
                "\(off.standardError)")
            let entries = try await RosettaIntegrationTests().registeredEntries()
            #expect(!entries.output.contains("maw-"), "\(entries.output)")
            let console = maw.consoleLogLines(of: maw.distribution)
            for line in [
                "/mnt/mac is not mounted: /etc/maw.conf sets [automount] enabled = false",
                "Rosetta is off: /etc/maw.conf sets [interop] rosetta = false",
            ] {
                #expect(console.contains("maw-initramfs: \(line)"), "\(line)")
            }
            #expect(
                console.contains {
                    $0.hasSuffix("maw has no section [network]; its lines are ignored.")
                })
            let list = try await maw.run(["--list", "--verbose"])
            let row = list.lines.first { $0.contains(" \(maw.distribution) ") } ?? ""
            #expect(
                row.hasSuffix("on (off in /etc/maw.conf)  on (off in /etc/maw.conf)"),
                "\(list.output)")
            #expect(
                list.output.contains(
                    "\(maw.distribution): its /etc/maw.conf turns off /mnt/mac and BROWSER."),
                "\(list.output)")

            // Nothing may start in the empty mount point.
            let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
            let given = try await maw.session(["--cd", home, "-e", "pwd"])
            #expect(given.status != 0 && given.output == "", "\(given.output)")
            #expect(
                given.standardError.contains("/etc/maw.conf turns /mnt/mac off"),
                "\(given.standardError)")

            // An edit applies from the next start, also when the agent starts again.
            let edit = try await maw.guestShell(
                "sed -i 's/= false/= true/' /etc/maw.conf", root: true)
            #expect(edit.status == 0, "\(edit.standardError)")
            #expect(try await maw.guestShell(check).output == off.output)
            try await settings.stopDistribution()
            let on = try await maw.guestShell(check)
            #expect(
                on.output == "virtiofs\nmount=0\nmac=0\nbrowser=xdg-open\nrosetta=0\n",
                "\(on.output)")
        }
    }

    /// What the Mac turned off stays off, whatever `/etc/maw.conf` says.
    @Test func turnsOnNothingThatTheMacTurnedOff() async throws {
        let text = """

            [automount]
            enabled = true
            [interop]
            enabled = true
            rosetta = true
            """
        try await withGuestFile("/etc/maw.conf", text) {
            try await settings.withSettings(
                "[maw]\nmacShare = off\ninterop = false\nrosetta = false\n"
            ) {
                try settings.clearSwitches()
                let off = try await maw.guestShell(
                    "findmnt /mnt/mac; echo \"mount=$?\"; mac /usr/bin/true; echo \"mac=$?\"; "
                        + "test -e /run/maw/rosetta/rosetta; echo \"rosetta=$?\"")
                #expect(off.output == "mount=1\nmac=126\nrosetta=1\n", "\(off.output)")
            }
        }
    }

    /// `[boot] command` runs once as root through `/bin/sh`, as it is written, without holding
    /// the boot, and what it starts keeps running; services of both managers get BROWSER.
    @Test func runsTheBootCommandAndGivesServicesABrowser() async throws {
        let command =
            #"printf '%s %s\n' "$(id -un)" "$((6*7))%n" >> /run/maw-boot-test; sleep 987 & sleep 2"#
        try await withGuestFile("/etc/maw.conf", "\n[boot]\ncommand = \(command)\n") {
            try await waitForBoot()
            let result = try await maw.guestShell(
                """
                cat /run/maw-boot-test
                pgrep -u root -fx 'sleep 987' > /dev/null; echo "left=$?"
                systemctl is-active maw-boot-command.service
                systemctl show -P ActiveEnterTimestampMonotonic multi-user.target
                systemctl show -P ExecMainExitTimestampMonotonic maw-boot-command.service
                """)
            let lines = result.lines.filter { !$0.isEmpty }
            #expect(lines.prefix(3) == ["root 42%n", "left=0", "active"], "\(result.output)")
            // The boot does not wait for the command's two seconds: it ended before the command,
            // whose end is 0 while it runs.
            let times = lines.suffix(2).compactMap { Int($0) }
            #expect(times.count == 2 && (times[1] == 0 || times[0] < times[1]), "\(result.output)")

            let system = try await maw.guestShell(
                "systemd-run --quiet --wait --pipe sh -c 'echo \"browser=$BROWSER\"'", root: true)
            #expect(
                system.output == "browser=xdg-open\n", "\(system.output)\(system.standardError)")
            let user = try await maw.guestShell(
                "systemd-run --user --quiet --wait --pipe sh -c 'echo \"browser=$BROWSER\"'")
            #expect(user.output == "browser=xdg-open\n", "\(user.output)\(user.standardError)")
        }
    }

    /// `maw --status --watch`'s user is the one that sessions run as, also after an edit.
    @Test func showsTheGuestsDefaultUser() async throws {
        try await withGuestFile("/etc/maw.conf", "\n[user]\ndefault = root\n") {
            let watcher = try Watcher(maw)
            defer { watcher.stop() }
            #expect(try await maw.session(["-e", "id", "-un"]).output == "root\n")
            _ = try await watcher.first("root as the default user") {
                $0.state == .running && $0.defaultUser == "root"
            }
        }
    }

    // MARK: DNS

    /// With `dnsTunneling = false`, nothing of maw's is in the resolver: the network's own
    /// servers, which the guest gets with its address, are.
    @Test func leavesDNSToTheNetwork() async throws {
        let check = """
            ls /run/systemd/resolved.conf.d/99-maw-dns.conf 2> /dev/null
            systemctl is-active maw-network-dns.service
            resolvectl dns | grep -c 169.254.77.53
            link=$(ip -o route show default | sed -n '1s/.* dev \\([^ ]*\\).*/\\1/p')
            resolvectl dns "$link"
            """
        try await settings.withSettings("[maw]\ndnsTunneling = false\n") {
            _ = try await maw.session(["-e", "true"])
            try await waitForBoot()
            let off = try await maw.guestShell(check)
            #expect(off.output.hasPrefix("inactive\n0\n"), "\(off.output)")
            #expect(off.output.contains(#/\): [0-9]+\./#), "\(off.output)")
            let lookup = try await maw.guestShell("resolvectl query github.com")
            #expect(lookup.status == 0, "\(lookup.output)\(lookup.standardError)")
        }
        try await waitForBoot()
        let on = try await maw.guestShell(check)
        #expect(
            on.output.hasPrefix("/run/systemd/resolved.conf.d/99-maw-dns.conf\nactive\n1\n"),
            "\(on.output)")
    }

    // MARK: swap

    /// The file is made, used, kept, made again for another size, and deleted; a stop with pages
    /// in it is clean, and an export leaves it out.
    @Test func swapsToAFile() async throws {
        let show =
            "swapon --show=NAME,SIZE --bytes --noheadings; stat -c '%a %U %h %s %i' "
            + "/var/lib/maw/swap"
        func lines() async throws -> [String] {
            try await maw.guestShell(show, root: true).lines.filter { !$0.isEmpty }
        }
        try await settings.withSettings("[maw]\nmemory = 1GB\nswap = 512MB\n") {
            let started = try await maw.session(["-e", "true"])
            #expect(!started.standardError.contains("swap"), "\(started.standardError)")
            let first = try await lines()
            try #require(first.count == 2, "\(first)")
            #expect(first[0].split(separator: " ") == ["/var/lib/maw/swap", "536866816"])
            #expect(first[1].hasPrefix("600 root 1 536870912 "), "\(first)")

            // 1 GiB of anonymous memory does not fit into the machine's memory.
            let used = try await maw.guestShell(
                """
                python3 -c '
                import time
                data = bytearray(b"maw" * (1 << 20)) * 340
                print(sum(data[::4096]) > 0, flush=True)
                time.sleep(120)' &
                for i in $(seq 600); do
                  free=$(sed -n 's/^SwapFree: *\\([0-9]*\\).*/\\1/p' /proc/meminfo)
                  [ "$free" -lt 400000 ] && break; sleep 0.1
                done
                echo "free=$free"
                """, root: true)
            let free = used.output.firstMatch(of: #/free=(\d+)/#).flatMap { Int($0.1) }
            #expect((free ?? .max) < 400_000, "\(used.output)\(used.standardError)")
            let before = maw.shutdownLines(of: maw.distribution).count
            try await settings.stopDistribution()
            let stops = maw.shutdownLines(of: maw.distribution).dropFirst(before)
            #expect(
                stops.allSatisfy { $0.contains("shutdown: clean") } && !stops.isEmpty, "\(stops)")

            // systemd turns swap off only after it has ended the process that uses it.
            let stop = maw.consoleLogLines(of: maw.distribution)
            #expect(!stop.contains { $0.contains("eactivating swap") })

            // The same file again.
            #expect(try await lines() == first)

            try Data("[maw]\nmemory = 1GB\nswap = 256MB\n".utf8).write(to: maw.settingsFile)
            try await settings.stopDistribution()
            let smaller = try await lines()
            #expect(smaller.last?.hasPrefix("600 root 1 268435456 ") == true, "\(smaller)")

            try await settings.stopDistribution()
            try await maw.withExportDirectory { directory in
                let file = directory.appending(path: "swap.tar")
                let path = file.path(percentEncoded: false)
                let result = try await maw.run(
                    ["--export", maw.distribution, path], timeout: .seconds(600))
                try #require(result.status == 0, "\(result.standardError)")
                let names = try await runOnDedicatedThread { () throws in
                    try PaxArchiveEntry.read(file).map(\.path)
                }
                #expect(
                    names.count > 10_000 && !names.contains { $0.hasSuffix("var/lib/maw/swap") })
            }
        }
        // Without `swap`, the next start deletes it.
        #expect(try await maw.guestShell("ls /var/lib/maw; swapon --show", root: true).output == "")
    }

    /// A file that is not maw's is neither used nor changed, and the start says so.
    @Test func swapsToNoFileOfTheUsers() async throws {
        let make = try await maw.guestShell(
            "mkdir -p /var/lib/maw && echo mine > /var/lib/maw/swap && sync", root: true)
        try #require(make.status == 0, "\(make.standardError)")
        try await settings.withSettings("[maw]\nswap = 256MB\n") {
            let started = try await maw.guestShell(
                "swapon --show; cat /var/lib/maw/swap", root: true)
            #expect(started.output == "mine\n", "\(started.output)")
            #expect(
                started.standardError.contains("swap is off in \(maw.distribution)"),
                "\(started.standardError)")
            #expect(
                maw.consoleLogLines(of: maw.distribution).contains(
                    "maw-initramfs: no swap: /var/lib/maw/swap does not have mode 600"))
        }
        let remove = try await maw.guestShell("rm /var/lib/maw/swap", root: true)
        #expect(remove.status == 0, "\(remove.standardError)")
    }

    // MARK: The clock

    /// The daemon sets the clock of each start, whose kernel argument has whole seconds only.
    @Test func setsTheClockAtAStart() async throws {
        try await settings.stopDistribution()
        _ = try await maw.session(["-e", "true"])
        let logged = await maw.eventually(within: .seconds(10)) {
            (try? maw.daemonLogLines(since: "\(maw.distribution): starting").contains {
                $0.contains(" its clock was ")
            }) == true
        }
        #expect(logged, "the clock was not set")
        var nearest = Double.infinity
        for _ in 0..<20 {
            let before = Date.now.timeIntervalSince1970
            let guest = try await maw.session(["-e", "date", "+%s.%N"])
            let after = Date.now.timeIntervalSince1970
            let time = Double(guest.output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            // No difference while the guest's time lies between the two.
            let difference = max(0, before - time, time - after)
            nearest = min(nearest, difference)
        }
        #expect(nearest < 0.025, "the guest's clock is \(nearest) s off")
    }

    // MARK: The first session

    /// The first command of each of five cold starts is a Mac program, and of five more an
    /// x86_64 one; each runs. Reports how many files that it makes in /tmp stay
    /// (docs/known-limitations.md, phase 12b).
    @Test func runsMacAndRosettaProgramsFirst() async throws {
        try await maw.withMacDirectory { mac, linux in
            try RosettaIntegrationTests.copyFixtures(to: mac)
            try FileManager.default.copyItem(
                at: URL(filePath: "/usr/bin/true"), to: mac.appending(path: "true-copy"))
            var kept = 0
            for (program, status) in [("true-copy", 0), ("x86_64-fixture", 42)] {
                for run in 1...5 {
                    try await settings.stopDistribution()
                    let first = try await maw.session(["-e", "\(linux)/\(program)"])
                    #expect(
                        first.status == Int32(status),
                        "\(program), start \(run): \(first.standardError)")
                }
            }
            for _ in 1...5 {
                try await settings.stopDistribution()
                _ = try await maw.session(["-e", "touch", "/tmp/maw-first"])
                try await waitForBoot()
                kept +=
                    try await maw.session(["-e", "test", "-e", "/tmp/maw-first"]).status == 0
                    ? 1 : 0
            }
            print("measurement: \(kept) of 5 files made in /tmp by a first command stay")
        }
    }

    /// A systemd-binfmt that does not finish holds the first session for a second, and a masked
    /// one for no time.
    @Test func holdsTheFirstSessionForASecondAtMost() async throws {
        func firstSession() async throws -> (milliseconds: Double, warned: Bool) {
            let (status, elapsed) = try await maw.timed(["-d", maw.distribution, "-e", "true"])
            #expect(status == 0)
            try await waitForBoot()
            let journal = try await maw.guestShell(
                "journalctl -b -o cat -u maw-agent | grep -c 'systemd-binfmt has not finished'",
                root: true)
            return (elapsed, journal.output == "1\n")
        }
        let dropIn = "/etc/systemd/system/systemd-binfmt.service.d/maw-test.conf"
        try await withGuestFile(dropIn, "[Service]\nExecStartPre=/bin/sleep 4\n") {
            let blocked = try await firstSession()
            #expect(blocked.warned && blocked.milliseconds < 4_000, "\(blocked)")
        }
        // Stopped first, which removes the entries in binfmt_misc. The shutdown does not stop a
        // masked service, and Rosetta's entry keeps a file of /run/maw/rosetta open, so the
        // unmount of that folder could fail. `mask --now` leaves the entries too.
        let mask = try await maw.guestShell(
            "systemctl stop systemd-binfmt && systemctl mask systemd-binfmt", root: true)
        try #require(mask.status == 0, "\(mask.standardError)")
        try await settings.stopDistribution()
        let masked = try await firstSession()
        #expect(!masked.warned, "\(masked)")
        let unmask = try await maw.guestShell("systemctl unmask systemd-binfmt", root: true)
        #expect(unmask.status == 0, "\(unmask.standardError)")
        try await settings.stopDistribution()
    }
}
