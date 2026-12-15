# 0031: Stopping a busy guest

- Status: Accepted
- Date: 2026-12-15

## Context

maw stopped a distribution after 60 seconds without a session, whatever the distribution did by
itself, and forced it off about 10 seconds after asking it to power off. On 2026-11-10 that
interrupted Ubuntu's automatic upgrade and left the owner's distribution with half-installed
packages, unnoticed for five weeks (finding N-01 of `prompts/quality-program.md`).

Measured on 2026-12-15 in test distributions of Ubuntu 24.04 (systemd 255.4-1ubuntu8.17, apt
2.8.3, dpkg 1.22.6ubuntu6.6, kernel 6.18.57-maw) on macOS 27.0.1, with the code before this
change:

- **An idle stop during a package's `postinst`** was forced after 10,573 ms. `dpkg --audit` then
  listed the package as half configured.
- **An orderly stop** took 431 to 746 ms; three at the same time took 0.86 to 0.90 s. A service
  that ignored SIGTERM delayed it to 90.8 s: systemd kills a service after 90 s by default.
- **launchd** ended the test daemon about 5.1 s after `launchctl bootout`, although
  `launchd.plist(5)` gives 20 seconds as the default of `ExitTimeOut`. A guest that needed longer
  was cut off with it.
- **Virtualization.framework's `requestStop()`** had no effect: the guest's kernel had no driver
  for the power key that it presses.
- **The locks.** `apt-get install` and `dpkg` hold `/var/lib/dpkg/lock-frontend` or
  `/var/lib/dpkg/lock` for as long as they change packages; `apt-get update` holds neither.
  Reading them took at most 5 ms.
- **The inhibitors.** Ubuntu's `unattended-upgrade-shutdown` runs from the boot on and holds an
  inhibitor for `shutdown` in `delay` mode, so a stock distribution always has one.
  `busctl call … ListInhibitors` took 10 to 42 ms (medians of three situations), at most 93 ms.

## Decisions

1. **An idle stop asks the guest first.** When the idle timer fires, the daemon sends
   `stopReadiness` (guest protocol version 14) and stops the distribution only after the answer
   "not busy". The initramfs machine, which does nothing by itself, is not asked.

2. **What counts as busy**, in the order in which the agent looks:
   1. a process holds a write lock on `/var/lib/dpkg/lock-frontend` or `/var/lib/dpkg/lock`
      (`F_GETLK`, since apt and dpkg lock with `fcntl`);
   2. `/usr/bin/unattended-upgrade` runs: the first argument of a process, or the script of a
      Python interpreter, is that path or its link `/usr/bin/unattended-upgrades`;
   3. logind has an inhibitor for `shutdown` or `idle` in mode `block` or `block-weak`. Where no
      `systemd-logind` runs, nothing is inhibited.

   `apt`, `apt-get`, and `dpkg` are not in the process list, because the locks cover them, and
   `apt-get update` alone may be interrupted. `unattended-upgrade` is in it, because the
   measurements used only a local package and so do not show whether a real run holds a lock
   between its steps. The kernel's name of a process is not used: it cuts `unattended-upgrade`
   and `unattended-upgrade-shutdown` to the same 15 characters. A server or a job started with
   `nohup` does not count, as before; `systemd-inhibit --what=shutdown --mode=block <command>`
   makes a command count.

3. **No answer counts as busy.** The question has 500 ms, the connection included. A guest that
   is too loaded to answer is the one that a stop harms most, so a timeout, an error, and a list
   that the agent cannot read all postpone the stop. The timer starts again for one idle timeout.
   The daemon tells an agent that answers with an error, which counts as busy, from one that does
   not answer.

4. **Busy or silent for an hour.** A guest that is busy for 60 minutes is reported once in
   `mawd.log` and goes on running. A guest that has not answered for 60 minutes has its power key
   pressed, once. Neither is ever forced off because it is idle. The hour is the sum of the idle
   timeouts, so it stands still while the Mac sleeps. A session, a forwarded connection, or a Mac
   program starts the count again.

5. **A requested stop has 100 seconds**, for each distribution, before it is forced: systemd's
   90 seconds and a margin. `maw --terminate` and `maw --shutdown` say on standard error, after 5
   seconds, that they wait, and so does a command that opens a session meanwhile. The initramfs
   machine, `mawd debug-boot`, and a machine whose agent did not answer at its start have 10
   seconds. Time in which the Mac sleeps does not count.

6. **All distributions stop at the same time** at `maw --shutdown` and when the daemon exits, so
   that the limit holds for all of them together.

7. **launchd gives the daemon 110 seconds** (`ExitTimeOut` in the property list), and `mawd
   install` and `mawd uninstall` wait longer than that, 120 seconds for a `launchctl` command and
   130 for the job's removal. A daemon that exits starts no machine any more. The stop of a
   distribution that is still starting waits for the start first, so a slow start and a service
   that uses all of systemd's limit can together exceed the 110 seconds.

8. **The power key works.** The kernel gets the PL061 GPIO controller, gpio-keys, and evdev, with
   which logind reads the key and powers the guest off. The daemon presses it when the agent
   refuses, or does not accept a connection within 1 second and answer within 2 more. logind
   ignores the key while an inhibitor for `handle-power-key` or a `block` inhibitor for
   `shutdown` is held, or with `HandlePowerKey=ignore`; the stop is then forced at its limit.

9. **The packages are checked once after each start.** The agent runs `dpkg --audit` 2 seconds
   after the start, beside the sessions, and while a package operation runs the daemon asks again
   every minute, at most 60 times. The packages that dpkg names appear in `mawd.log` and as a
   warning in `maw --status`, with `sudo dpkg --configure -a`. The result is judged by the text,
   because dpkg exits with status 0 also when it finds something.

## Alternatives

- **`systemctl is-system-running` or the list of running jobs** does not show an upgrade, whose
  service is active, not starting.
- **Asking logind directly over D-Bus** saves the `busctl` process but needs a D-Bus client in
  the agent, and its slowest answer, 244 ms, was slower than busctl's.
- **Stopping the upgrade first** (`systemctl stop unattended-upgrades`) waits for the same
  steps, and leaves an upgrade half done that could have finished.

## Consequences

- A distribution can run for longer than `vmIdleTimeout` without a session; `mawd.log` says why.
- `maw --terminate`, `maw --shutdown`, and `mawd install` still stop a busy distribution, with
  100 seconds to finish. The second pull request of this work makes them refuse
  ([known limitations](../known-limitations.md)).
- `busctl --json` came with systemd 240, in 2018. An imported distribution with an older systemd
  cannot answer for its inhibitors, so it counts as busy and stops only when asked to.
- The guest protocol is version 14 and the daemon interface version 16, and the kernel changes,
  so `maw`, `mawd`, the app, and the guest files are installed together.
