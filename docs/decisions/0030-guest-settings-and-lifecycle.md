# 0030: The guest's settings and the boot

- Status: Accepted
- Date: 2026-12-11

## Context

Pull requests A and B of phase 12 gave the Mac its settings ([0029](0029-settings.md)). This
record holds the decisions of pull request C: `/etc/maw.conf`, `swap`, `dnsTunneling`, the clock
at a start, and the sessions' wait for systemd-binfmt (decisions 1 to 12). Decisions 13 to 19
are pull request D's: sleep and wake, VS Code's Remote-SSH, and the Mac's clock as the guest's
only time authority.

Phase 12's Part 1 measured the owner's sleep procedure, an Apple-menu sleep of seven minutes
with a distribution running, a test daemon, and four dark wakes:

- **Notifications.** NSWorkspace's `willSleep` and IOKit's `kIOMessageSystemWillSleep` arrived
  together, on the main thread, five seconds before the sleep. At the wake, IOKit's
  `kIOMessageSystemWillPowerOn` and `kIOMessageSystemHasPoweredOn` came first, then
  NSWorkspace's `didWake`. The dark wakes, of about 10 to 12 seconds each, brought no
  notification. A check of the difference between `ContinuousClock` and `SuspendingClock` every
  few seconds saw each of them, as gaps of 139.1, 92.3, 38.6, and 25.9 seconds, and 65.4
  seconds before the wake.
- **The guest's clock** stood still while the Mac slept. It was 30.6 ms behind before the sleep,
  139.2, 231.5, and 296.0 seconds behind after the dark wakes, and 361.4 seconds behind after the
  wake: each time the sum of the gaps so far. Two minutes after the wake it was still 361.4
  seconds behind, because systemd-timesyncd's poll interval of 4 minutes 16 seconds runs on the
  guest's clock too.
- **What ran across the sleep** went on: an open session, a running `mac /bin/sleep 600`, a
  `mac /bin/sleep 3` always in flight and a loop of `mac /usr/bin/true`, all 85 DNS queries, and
  a forwarded connection pinged every second. `pbpaste` was refused with "the Mac's screen is
  locked" from the sleep until the unlock, and worked afterwards.
- **The idle timers.** A machine idle for about a minute was stopped "because it was idle" at
  the first dark wake (0029, Context).
- **A paused machine.** `VZVirtualMachine.pause()` for 30 seconds took 12 ms, and the resume
  2 ms. The guest's `CLOCK_REALTIME`, `CLOCK_MONOTONIC`, and `CLOCK_BOOTTIME` all stood still
  during the pause, so the guest's clock was 30,688 ms behind 123 ms after the resume, as after
  a sleep. Forwarding, DNS, a Mac program, and the open session survived the pause. Setting the
  clock with `clock_settime` took 0.013 to 0.059 ms in the guest.

## Decision

1. **`/etc/maw.conf` only turns features off.** `/init` runs `maw-agent prepare-boot` before
   systemd starts. It reads the file once, inside the distribution's root as the share's mount
   does (0021, decision 5), and records the result in `/run/maw/guest-settings` (root, mode 600),
   which every later step and the agent read. An edit therefore applies from the next start, also
   when the agent restarts. `[user] default` is read at each session, as before.

2. **The settings**, each `true` by default:

   | Setting | `false` means |
   |---------|---------------|
   | `[automount] enabled` | `/mnt/mac` is not mounted. |
   | `[interop] enabled` | No Mac program, clipboard, or open request; no Mach-O `binfmt_misc` entries. |
   | `[interop] rosetta` | Rosetta's share is not mounted, and its entry is not written. |
   | `[interop] browser` | maw sets `BROWSER` nowhere (decision 7). |

   Anything else in the file is a line on the console, at most 20 of them, and never stops the
   boot: the Mac's setting then applies. `maw --list --verbose` shows what a running distribution
   turned off. These are preferences, not boundaries: guest root can undo them.

3. **`[boot] command`** runs once per start as root, `/bin/sh -c <command>`, in the runtime unit
   `maw-boot-command.service`, after `basic.target`. Nothing waits for it, and what it leaves in
   the background keeps running. The agent passes the text to the shell, so systemd expands
   nothing in it. `systemctl status maw-boot-command` shows its result.

4. **Guest files name the kernel arguments that they apply**, in `manifest.json`'s
   `bootArguments`. A setting that needs one that the installed files do not name is an error in
   `~/.mawconfig`, so a start never ignores it. Files older than this pull request name none.

5. **`dnsTunneling = false`** adds `maw.dns=off`. The initramfs then writes none of 0024's files,
   and neither the agent nor the daemon opens the DNS channel, so the NAT network's server
   answers. Without systemd-resolved, `/etc/resolv.conf` is the distribution's own matter.

6. **`swap`** is `0` (none, the default) or 1 MB to 64 GB, sent as `maw.swap=<MiB>`. The initramfs
   allocates `/var/lib/maw/swap`, writes its header, and enables it with discard.
   - It follows no link. The directories belong to root, and only root can write them; the file is
     created with `O_CREAT | O_EXCL | O_NOFOLLOW` and used only if it is a regular file of root's,
     with mode 600 and one link. A file that fails the checks is neither used nor changed.
   - A file of another size is made anew, and `swap = 0` deletes it at the next start.
   - At a stop, a runtime drop-in keeps systemd from turning swap off before every process has
     ended: with more swapped than fits into memory, the kernel killed `swapoff`.
   - A failure, such as a full disk, leaves no file, does not stop the boot, and is a warning of
     the command that started the machine. An export leaves the file out.

7. **`BROWSER=xdg-open` for services** comes from runtime drop-ins for the system manager
   (`DefaultEnvironment=`) and the users' managers (`environment.d`). A file of a later name in
   `/etc/systemd/system.conf.d` or `/etc/environment.d` wins over them; `/etc/systemd/system.conf`,
   which systemd reads first, does not. Login shells that PAM starts
   (ssh, cron) read neither; only files in `/etc` reach them, which maw does not write. `README.md`
   says how to set it there.

8. **Sessions wait for systemd-binfmt**, and for nothing else, so that the first command of a cold
   start can be a Mac or an x86_64 program. `maw-session-hold.service`, ordered after
   `systemd-binfmt.service`, makes `/run/maw/sessions-released`; a masked, skipped, or failed
   systemd-binfmt counts as finished. The agent checks for the file every 2 ms before a session's
   program starts, for at most one second from its own start, and then logs a warning. Waiting for
   `systemd-tmpfiles-setup` as well cost 145.6 ms in Part 1 of the phase, so the `/tmp` item stays
   in phase 12b. The owner's target is at most 50 ms more for a cold start; the hidden
   `mawd serve --without-session-hold` gives the measurement its other half.

9. **The clock.** `maw.clock` has whole seconds. Once the agent answers, the daemon sends
   `setClock` with the Mac's time, and the agent steps the clock when it is more than 25 ms off,
   which is above the spread of the request's own delay. No session waits for it. Since
   decision 19, the agent also clears the kernel's frequency correction after a step, and the
   daemon sends `setClock` every 30 seconds as well.

10. **The figures name the default user that the guest reports**, the one that a session would run
    as, at each sample. `distro.json`'s is shown while the machine is stopped, and when the name is
    not one that maw itself would give a user, as it comes from the guest.

11. **"The switches hold"** (0029, decision 12) ignores `/etc/maw.conf`: what a guest switched off,
    it can switch on again.

12. **A test daemon can start other guest files** with the hidden `--kernel-directory`
    (`MAW_TEST_KERNEL_DIRECTORY` for `scripts/integration-test.sh`), which `dev.maw.mawd` refuses.

13. **The idle timers stand still from `willSleep` until the wake.** The machines' and the
    daemon's idle timers run on a clock that stops at `willSleep` and goes on at `didWake`
    (`PausableClock`, over `SuspendingClock`). Each timer keeps the time it had left, and one that
    would start meanwhile starts when the clock goes on. If `didWake` does not arrive, the clock
    goes on at the screen's unlock notification, or after five minutes awake without a clock
    gap, whichever comes first; a dark wake in Part 1 lasted 10 to 12 seconds, and each gap
    starts the five minutes again. A machine is therefore not stopped as idle in a dark wake of
    less than five minutes. In a longer one, the clock goes on after five minutes, and a machine
    can then stop as idle ([known limitations](../known-limitations.md), phase 12b).
    0029, decision 7, still holds: `never` is allowed, and what keeps a machine busy keeps it
    running.

14. **How the daemon learns of a sleep.** It observes NSWorkspace's `willSleep` and `didWake` on
    the main thread, which the daemon runs for 0026's lock notifications. A clock gap is a source
    of its own, because dark wakes bring no notification: every 2 seconds on `ContinuousClock`,
    so that the first check after a wake comes at once, the daemon compares how far
    `ContinuousClock` and `SuspendingClock` have advanced since the last check. They differ only
    by time asleep, and the guest's clock falls behind by about the gap, so a gap above 25 ms,
    the threshold of decision 9, counts as a sleep. IOKit's power messages, which can also
    delay a sleep, are not used.

15. **Nothing is done before a sleep.** Machines are not paused or stopped at `willSleep`:
    everything that ran across the sleep in Part 1 went on, and the guest's clock stands still
    while the Mac sleeps whatever the daemon does.

16. **`setClock` after `didWake` and after each clock gap**, to every running machine at once,
    with the threshold of decision 9, which stays at 25 ms: a running guest's clock differed by
    1 to 15 ms in Part 1. A wake that both `didWake` and a gap report sends two requests; the
    second finds the clock set and leaves it. A stopped machine gets none, and a machine that is
    starting sets its clock at the end of its start, as before. Decision 19 adds a check every
    30 seconds awake and one at each change of the Mac's clock.

17. **The simulated sleep.** A test daemon registered with the hidden `--allow-simulated-sleep`,
    which `mawd install` and `mawd serve` refuse for `dev.maw.mawd`, carries out the request
    `simulateSleep(name, seconds)` (daemon interface version 15): it stops the idle timers,
    pauses the machine for 1 to 600 seconds, resumes it, and sets the clocks as after `didWake`.
    The resume follows the pause even when the client leaves. Its refusals are a typed
    `SimulatedSleepRefusal` in `MawXPC`, not a `MawError` case, so that no guest file changes.
    No automated test puts the Mac to sleep; the owner's acceptance check does.

18. **VS Code's Remote-SSH** reaches a distribution through an ssh server that the user installs
    in it. README.md documents two ways, (b) first: a `ProxyCommand` that runs
    `maw -d <distro> -e sh -c '…; exec nc 127.0.0.1 22'`, which opens no port on the Mac and
    keeps the machine running while VS Code is connected. Its loop waits up to 5 seconds for
    sshd's socket, because a session that starts the machine runs before systemd listens on
    `ssh.socket` (0013, item 3): in phase 12's trial, `nc` alone failed in 7 of 7 connections
    that started the distribution, and the loop connected in 3 of 3. And (a), sshd on a second
    port of 1024 or above, which
    `localhost` forwarding makes reachable at `localhost:<port>` to every user of the Mac. For
    both, a drop-in in `/etc/ssh/sshd_config.d/` limits sshd to `127.0.0.1` and turns password
    authentication off. maw installs nothing for VS Code on the Mac or in the guest.

19. **The Mac's clock is the guest's only time authority.** The owner's sleep check of pull
    request D found the guest 184 to 232 ms ahead of the Mac 11.7 seconds after a wake, after
    the wake's `setClock` had set it. systemd-timesyncd (systemd 255) resynchronizes whenever
    the clock is set, and slews an offset below 0.4 s toward its server's time; the Linux
    kernel removes one eighth of such an offset each second, at the shortest poll interval. A
    test with an NTP server in the guest 250 ms ahead of the Mac reproduced it: 9 ms behind
    after the set, 182.5 ms ahead 11 seconds later. With systemd-timesyncd stopped, the set
    held, but the clock drifted 25 to 30 ms a minute from the frequency correction that it had
    left, which a step keeps. Two authorities that differ by more than the 50 ms target cannot
    both hold, so the guest has one:

    - **systemd-timesyncd does not start.** `/init` writes the runtime drop-in
      `/run/systemd/system/systemd-timesyncd.service.d/zz-maw-clock.conf`, with
      `ConditionPathExists=!/run/maw/clock-from-mac` in its `[Unit]` section, and creates that
      file; `systemctl status` shows the unmet condition. A condition, not a mask: a mask in
      `/run/systemd/system` is overridden by a unit file in `/etc/systemd/system`, while drop-ins
      from every directory apply. systemd reads them in the order of their names, whatever their
      directory, and an empty `Condition…=` line resets every condition read before it. Ubuntu
      24.04's image has one, in
      `/usr/lib/systemd/system/systemd-timesyncd.service.d/wsl.conf`
      (`ConditionVirtualization=`, then `|!container` and `|wsl`): in a test guest, the
      condition in a drop-in named `maw-clock.conf` was reset and systemd-timesyncd started, and
      named `zz-maw-clock.conf` it held. A drop-in that the user names to sort later can still
      reset it. Nothing is written into the distribution, and a failure only
      prints a warning. `maw-order.conf` (0013, item 7) stays.
    - **The agent clears the kernel's correction** after each step: the frequency correction
      and the remaining offset are set to zero, and the clock is marked unsynchronized, with
      `adjtimex`. A failure of that is logged, and the step stands.
    - **The daemon checks every 30 seconds awake**, and at once when Foundation posts
      `NSSystemClockDidChange`: it sends `setClock` to every running machine, which leaves a
      clock within 25 ms. The guest's clock counts the same hardware counter as the Mac's, so
      only the Mac's own slews move them apart: at 500 ppm, 30 seconds add 15 ms to the
      threshold. The wait runs on `SuspendingClock` with a tolerance of 1 second, holds no
      power assertion, and checks nothing from `willSleep` until the wake. The check is no
      activity: it opens no session and holds no lease, so a machine's idle timer neither
      starts again nor waits for it, and idle stops work as before. It skips machines that are
      starting or stopping, which set their clocks themselves or are going away, and a machine
      in a simulated sleep; it starts no machine. It logs each set, and a failure once, with one
      more line when a check of that machine succeeds again.
    - **A test daemon's hidden `--clock-check-interval <seconds>`**, which `mawd install` and
      `mawd serve` refuse for `dev.maw.mawd`, shortens the interval for the integration test of
      the periodic check. It is a command-line option in the LaunchAgent's arguments; the daemon
      interface stays at version 15.

    The guest protocol stays at version 13: `setClock` keeps its message and reply. The guest
    files change, `/init` and the agent. Ubuntu's image sends no NTP queries. A user who runs an
    NTP client of their own, or who imports a distribution that enables one, such as chrony, has
    two authorities again; maw offers no setting for it (docs/known-limitations.md, phase 12b).

## Consequences

- Two versions bind the parts. The guest protocol, version 13, binds the guest files to
  `mawd`, `maw`, and the app, which all speak it to the guest agent; those are installed
  together. The daemon interface, version 15 from pull request D, binds `maw` and the app to
  `mawd`, and does not concern the guest files. D changes the daemon interface and the guest
  files, `/init` and the agent (decision 19), but not the guest protocol, so its `maw`, `mawd`,
  app, and guest files are installed together. The version check does not enforce it: with D's
  guest files and an older `mawd`, a guest's clock stays behind after a sleep.
- A cold start takes as long as systemd-binfmt needs; the pull request records the measurement.
