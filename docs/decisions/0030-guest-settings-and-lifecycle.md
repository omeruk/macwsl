# 0030: The guest's settings and the boot

- Status: Accepted
- Date: 2026-12-11

## Context

Pull requests A and B of phase 12 gave the Mac its settings ([0029](0029-settings.md)). This
record holds the decisions of pull request C: `/etc/maw.conf`, `swap`, `dnsTunneling`, the clock
at a start, and the sessions' wait for systemd-binfmt. Pull request D adds sleep and wake.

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
   which is above the spread of the request's own delay. No session waits for it.

10. **The figures name the default user that the guest reports**, the one that a session would run
    as, at each sample. `distro.json`'s is shown while the machine is stopped, and when the name is
    not one that maw itself would give a user, as it comes from the guest.

11. **"The switches hold"** (0029, decision 12) ignores `/etc/maw.conf`: what a guest switched off,
    it can switch on again.

12. **A test daemon can start other guest files** with the hidden `--kernel-directory`
    (`MAW_TEST_KERNEL_DIRECTORY` for `scripts/integration-test.sh`), which `dev.maw.mawd` refuses.

## Consequences

- The guest protocol is version 13 and the daemon interface version 14, so the guest files and
  `mawd` must be installed together.
- A cold start takes as long as systemd-binfmt needs; the pull request records the measurement.
