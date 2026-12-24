# 0029: Global settings in `~/.mawconfig`

- Status: Accepted
- Date: 2026-12-07

## Context

Until phase 12 every setting of maw was fixed in code. A distribution's machine got every CPU of
the Mac and half of its memory ([0013](0013-systemd-and-the-agent.md), item 5), `.full` disk
synchronization (item 6), the owner's home directory read-write at `/mnt/mac`
([0021](0021-mac-share.md)), `localhost` forwarding ([0023](0023-localhost-forwarding.md)), DNS
through the Mac ([0024](0024-dns-through-the-mac.md)), Mac programs
([0025](0025-mac-commands.md)), and Rosetta ([0028](0028-rosetta.md)). A machine stopped 60
seconds after its last session, and the daemon exited 300 seconds after its last client and
machine. `CLAUDE.md`, "On-disk layout (host)", already named `~/.mawconfig` for global settings,
"like `.wslconfig`".

Phase 12 (`prompts/12-configuration-and-lifecycle.md`) is delivered in four pull requests: A,
the settings; B, the Mac share; C, the guest's settings and the boot; D, sleep and wake. This
record holds the decisions that A and B use; C and D record theirs in
`docs/decisions/0030-guest-settings-and-lifecycle.md`.

The owner decided before the work began: the files keep the roles that `CLAUDE.md` gives them,
and the phase adds no file on the Mac; no automated test puts the Mac to sleep; nothing is
installed on the owner's Mac for VS Code; official measurements are the owner's; and the
terminal app does not edit `~/.mawconfig`.

## What the platform does

Part 1 of the phase measured, on a Mac with 8 CPUs and 16 GiB of memory (macOS 27.0.1), in the
debug build:

- **Limits.** `VZVirtualMachineConfiguration` allows 1 to 64 CPUs and 4 MiB to 16 GiB of
  memory, that is, up to the Mac's whole memory. The limit "the Mac's memory less 2 GiB" is
  therefore the tighter one.
- **Reading the file.** Reading and parsing a file that sets every setting took 0.3 to 0.6 ms per
  start; the first parse after a daemon start took 0.96 to 2.14 ms. A cold start to a prompt with
  a file at its defaults did not differ from one without a file beyond the noise of five runs
  (+9 ms at a load average of 4.1; +103 ms at 8.8, which the parse cannot explain).
- **Idle time asleep.** In the owner's sleep procedure, a machine that had been idle for a few
  seconds before an Apple-menu sleep was stopped "because it was idle" during the first dark
  wake, 2 minutes 21 seconds later, while the Mac was still asleep: the registry's timer ran on
  `ContinuousClock`, which counts time asleep.

## Decision

1. **The format** is `.wslconfig`'s: one section, `[maw]`, of `key = value` lines; a line that
   begins with `#` or `;` is a comment, and a `#` after a value is part of it; keys are compared without regard to case; LF and CRLF line endings are
   read; booleans are `true` and `false`, without regard to case; a value may be enclosed in
   double quotes. Where a setting means what a `.wslconfig` setting means, it takes that name.

2. **The settings**, their defaults, and their limits. Every default keeps the behavior of
   phase 11.

   | Setting | Default | Limits | Takes effect |
   |---------|---------|--------|--------------|
   | `memory` | half of the Mac's memory | 1 GiB to the Mac's memory less 2 GiB, within the framework's limits | the machine's next start |
   | `processors` | every CPU of the Mac | 1 to the Mac's CPU count, within the framework's limits | the machine's next start |
   | `swap` | `0` | `0`, or 1 MiB to 64 GiB (0030, decision 6) | the machine's next start |
   | `vmIdleTimeout` | 60 seconds | 1 second to 24 hours, or `never` | the machine's next start |
   | `daemonIdleTimeout` | 300 seconds | 30 seconds to 1 hour | the daemon's next idle period |
   | `diskSync` | `full` | `full` or `fsync` | the machine's next start |
   | `macShare` | `readWrite` | `readWrite`, `readOnly`, `off`, or `folders` (decision 10) | the machine's next start |
   | `macShareFolders` | empty | folders directly in the home directory, separated by commas (decision 10) | the machine's next start |
   | `localhostForwarding` | `true` | `true` or `false` | the machine's next start |
   | `dnsTunneling` | `true` | `true` or `false` (0030, decision 5) | the machine's next start |
   | `interop` | `true` | `true` or `false`; a distribution's own switch wins | the machine's next start |
   | `rosetta` | `true` | `true` or `false`; a distribution's own switch wins | the machine's next start |

   Sizes are a number with a unit, `B`, `KB`, `MB`, `GB`, or `TB`, each a power of 1,024 as
   `.wslconfig` reads them; a number without a unit is bytes. `vmIdleTimeout` and
   `daemonIdleTimeout` are in milliseconds, as `.wslconfig`'s `vmIdleTimeout` is, or a number with
   `ms`, `s`, `m`, or `h`. A value outside its limits is an error; it is never clamped.

3. **Errors and warnings.** An unknown key, a key outside `[maw]` (`[wsl2]` included), and a key
   given twice (the last one counts) are warnings. An invalid value is an error, and so is a
   setting that the installed guest files cannot apply (0030, decision 4). A file that
   is not a regular file, is larger than 64 KiB, or is not valid UTF-8 is an error as well. A
   missing file is no error: every default applies.

   An error refuses every distribution machine's start until it is fixed, so that a mistake never
   gives a machine more than the owner chose. `maw --install` and `maw --import` check the file
   before they begin. The provisioning machine of an installation, an export, or an import
   ignores every setting.

   Every message names the file as `~/.mawconfig`, the line, the key, what is wrong, and the fix,
   such as `~/.mawconfig:7: "12XB" is not a size. Write a number with B, KB, MB, GB, or TB, such
   as 8GB.` No message repeats a key or a value longer than 40 characters; it says how long it is
   instead, and control characters are escaped.

4. **When the file is read.** The daemon reads `~/.mawconfig` at each machine start, and applies
   the machine settings that it read to that machine until it stops; at each status request, for
   the warnings and the comparison below; and each time it becomes idle, for
   `daemonIdleTimeout`. No session reads it, and nothing watches it. Warnings go to `mawd.log`, to
   standard error of the `maw` command whose request started the machine, and to `maw --status`,
   which also names each running machine that was started with settings that differ from the
   file's now, with `maw --terminate <name>` as the fix.

   The file is opened with `O_NONBLOCK`, so that a FIFO in its place is an error, not a hang, and
   the checks apply to the file that was opened (`fstat`): it may be a symbolic link to a regular
   file, as dotfiles often are.

5. **The order of precedence**, from lowest to highest: the built-in defaults; `~/.mawconfig`; a
   distribution's switch in `distro.json` (`interop` and `rosetta`), where an absent field means
   `~/.mawconfig`'s value; and, for the test daemon only, the hidden options of `mawd serve`
   (`--without-forwarding`, `--without-interop`, `--without-rosetta`, `--machine-idle-timeout`,
   `--daemon-idle-timeout`, and the others). `/etc/maw.conf` can only turn a feature off (0030).

6. **Rosetta's switch per distribution.** `maw --manage <distro> --set-rosetta <true|false>`
   stores `rosetta` in `distro.json`, and `maw --import` takes `--set-rosetta false`, alone or
   with `--set-interop false`. `--set-interop true` and `--set-rosetta true` store an explicit
   `true`, so that the distribution keeps it whatever `~/.mawconfig` says. A switched-off
   distribution's machine gets neither Rosetta's share nor any Rosetta argument, so an x86_64
   program fails with `Exec format error`, as with guest files older than phase 10. `maw --list
   --verbose` shows the value in effect.

7. **Idle shutdown.** `vmIdleTimeout` may be `never`. A machine keeps running while it has a
   session, an open forwarded connection, or a running Mac program, clipboard, or open request;
   a forwarded listener alone does not keep it running. One that began after the idle timer was
   set and has ended again before the guest's answer counts too: the daemon compares how many have
   begun, and the timer starts again. The machine's and the daemon's idle
   timers run on `SuspendingClock`, which does not count time asleep, so that a user who opens
   the lid finds what was running before. Uptimes stay on `ContinuousClock`, as before, and
   count time asleep. The daemon logs why a machine stopped, as before.
   From pull request D, the timers also stand still from the Mac's `willSleep` until its wake
   ([0030](0030-guest-settings-and-lifecycle.md), decision 13).

8. **`localhostForwarding = false`**: the daemon opens no forwarding channel for that machine and
   binds nothing on the Mac, and the distributions screen shows forwarding as off.

9. **The test daemon's settings file.** `mawd install` and `mawd serve` accept a hidden option,
   `--settings-file <path>`, which `scripts/integration-test.sh` gives the test daemon with a file
   in the run's own log directory. Both refuse it when the label is `dev.maw.mawd`, given or left
   at its default, and a daemon under any other label reads only that file, never
   `~/.mawconfig`. No test reads, writes, or creates the owner's `~/.mawconfig`.

10. **The share** (pull request B; the owner's answers 3 and 5).
    - The four values of `macShare`, for every distribution:
      - `readWrite` is the share as before.
      - `readOnly` shares the home directory through `VZSharedDirectory(url:readOnly: true)`, and
        the guest mounts `/mnt/mac` read-only, so that `findmnt` shows `ro` and a write fails
        with "Read-only file system". Part 1 found that the device alone fails writes with
        "Operation not permitted" or "Permission denied" on a mount that shows `rw`.
      - `off` attaches no device and gives the guest neither `maw.share` nor `maw.home`.
      - `folders` shares the folders that `macShareFolders` names, read-write, through
        `VZMultipleDirectoryShare` under the same tag, each at `/mnt/mac/<name>`, so that
        `MacPath`'s mapping is unchanged.
    - `maw.share.mode=<mode>` tells the guest the mode; `readWrite` has no argument.
    - **Folder names** must be names directly in the home directory: Part 1 found that `/` is not
      a valid name. They are checked when the file is read, each with
      `VZMultipleDirectoryShare.validateName`, so that an invalid name, which ends the process
      with an exception, never reaches the framework.
    - **Each folder** must exist and be a folder. A symbolic link is refused: the framework
      would follow it, so the share would expose its target, which can lie outside the home
      directory, under a name that says otherwise. Each start checks each folder with `lstat`,
      without following a link, immediately before the share is built, and the file's reading
      checks them as well, so that `maw --status` names a missing folder.
    - **A folder that `mawd` may not read**, because macOS's privacy protection denies it or
      its permissions do, stops the start with `macShareFolderNotReadable`, which names the
      folder and the fix. Each start opens each folder, never listing it, right after the
      `lstat`: the framework reports such a folder only as "A directory sharing device
      configuration is invalid", which the owner's check of pull request B showed, and
      macOS's decision is the process's, so the opening fails exactly when the share would.
    - A change applies at a machine's next start, never to a running machine, because Part 1
      found that a share changed at runtime gives ENOENT and EIO. `maw --status` shows each
      machine's share in the column SHARE.

11. **Paths that the share leaves out.**
    - `maw` learns the machine's share from the session's reply. A Mac directory that `off` or
      `folders` leaves out starts the session in the home directory with a notice; given with
      `--cd`, it is an error that says why.
    - `mawpath` says why under `off`, and under `folders` for a path outside the shared folders,
      which it learns from the entries of `/mnt/mac`.

12. **Whether the switches hold** (question 6 (a)). `maw --status` and `maw --list --verbose`
    say so for the current file and the running machines:
    - the switches hold when the file says `readOnly` or `off`, no running machine has a share
      that it can write, and Mac programs are off for every distribution, now and at its next
      start: a Mac program runs as the owner and reaches every file without the share;
    - they do not hold while Mac programs are on for a distribution, which the line names;
    - they hold from each such machine's next start while one still has one;
    - they do not hold with `readWrite`;
    - with `folders`, maw cannot guarantee them. The line names `~/Library/LaunchAgents`, the
      folder of `mawd`, and shell startup files, and a shared folder in particular that is
      `Library` or holds the running `mawd`.

13. **The Mac paths computed from guest paths lie in what the machine shares.** The daemon
    computes each Mac path for Mac programs, `open`, and the browser from the share that the
    machine started with, not from its own home directory. A Mac program started by name takes
    its arguments unchanged and reaches every file of the owner, so `macShare` limits a
    distribution's reach only together with `interop = false`:
    - under `off`, no Linux path has a Mac path;
    - under `folders`, only paths in a shared folder do, also after `open` resolves links;
    - each refusal gives the reason.
    - A Mac program whose Linux working directory has no Mac path starts in the home directory,
      the documented fallback, never in a folder that the machine does not share.
    - `readOnly` keeps the behavior of `readWrite`: opening a file counts as reading it, since
      the guest can read the file itself and the program that opens it runs for the owner at
      the Mac's screen.

14. **The test daemon's share.** `mawd install` and `mawd serve` accept a hidden option,
    `--mac-share-home <directory>`, refused for `dev.maw.mawd`, which a test daemon shares in
    place of the home directory. The tests of the share and its measurement share a directory
    in the run's own log directory, never the owner's folders.

## Official measurements

### Pull request A

The owner's official measurements of pull request A, taken at `a90c03b` on 2026-12-08 on macOS
27.0.1 (build 26A434), with `caffeinate -dims env MAW_MEASURE=1 scripts/integration-test.sh
--filter SettingsMeasurements`:

- **Conditions:** 13 minutes after a restart, on AC power, with Low Power Mode off, under
  `caffeinate -dims`, and with only Terminal open.
- **Load averages:** 1.53, 15.15, and 18.43 before the run, from `uptime`; 2.21, 9.05, and 15.17
  after it, from `sysctl -n vm.loadavg`. The one-minute average, on which decision record 0020
  sets its condition, was under 2 at the start.
- **Run:** all 4 tests passed, and the script reported that nothing was left behind.

| Measurement | Target | Result |
|-------------|--------|--------|
| Reading and parsing `~/.mawconfig` with every setting, per machine start | under 2 ms | Median 0.149 ms, slowest 0.331 ms of 200 reads; the first read and parse took 0.628 ms. Met. |
| Cold start to a prompt with that file, against no file | adds under 10 ms to the median | With the file: median 885.822 ms, slowest 954.475 ms. Without: median 879.911 ms, slowest 909.441 ms (5 runs each). The file adds 5.9 ms to the median. Met. |
| A warm `maw -- true`, with the file, against no file | nothing measurable | With the file: median 37.516 ms, slowest 55.255 ms. Without: median 37.757 ms, slowest 42.622 ms (20 runs each). No difference at the median. Met. |
| 1,000 files of 4 KiB, each flushed with `fsync`, `diskSync` `fsync` against `full` | report | `full`: median 13,953 ms, slowest 14,036 ms. `fsync`: median 1,296 ms, slowest 1,486 ms (5 runs each). |

### Pull request B

The owner's official measurement of pull request B, taken at `e066553` on 2026-12-08, with
`caffeinate -dims env MAW_MEASURE=1 scripts/integration-test.sh --filter
SettingsMeasurements/measuresColdStartWithEachShare`:

- **Conditions:** restart ten minutes before the run, AC power, Low Power Mode off, `caffeinate
  -dims`, and only Terminal open.
- **Load average:** 1.32 (one minute) at the start, 3.16 at the end.
- **Run:** it passed after 58.514 seconds, and the script reported that nothing was left behind.

| Share | 5 runs | Median | Slowest | Against `readWrite` |
|-------|--------|--------|---------|---------------------|
| `readWrite` | 888.731, 845.477, 886.228, 884.313, 856.655 ms | 884.313 ms | 888.731 ms | |
| `readOnly` | 959.993, 895.422, 906.152, 869.347, 922.417 ms | 906.152 ms | 959.993 ms | adds 21.8 ms to the median |
| `folders` | 949.874, 845.662, 890.177, 868.058, 897.540 ms | 890.177 ms | 949.874 ms | adds 5.9 ms to the median |

The target of "Cold start to a prompt with `macShare` `readOnly` and `folders`, against
`readWrite`" is "report".

## Consequences

- `~/.mawconfig` and every `distro.json` are under the home directory. A distribution whose
  machine can write them through `/mnt/mac` changes the settings of every distribution at its
  next start ([docs/security.md](../security.md), "Trust model").
- `diskSync = fsync` gives up `F_FULLFSYNC`: a flush that the guest made may be lost in a crash
  or a power loss of the Mac ([0013](0013-systemd-and-the-agent.md), item 6).
- A change of the file reaches a running machine only at its next start; `maw --status` names the
  machines that run with older settings.
- An invalid file stops every distribution from starting, including the default one that the
  terminal app opens. The message names the line and the fix.

## Alternatives considered

- **`[wsl2]` as the section**, so that a copied `.wslconfig` is read: a file copied from Windows
  would be mistaken for one written for maw, and its other settings would become warnings.
- **maw's own sections** (`[machine]`, `[network]`): less familiar to a user who knows WSL.
- **A setting that the build cannot apply, or an invalid value, falling back to its default**: a
  `macShare` that fell back would share the whole home directory read-write.
- **Sessions only keep a machine running**, as before: the stop would cut an open connection or a
  running Mac program.
- **Any forwarded listener keeps a machine running**: a distribution that runs a server would
  never stop.
- **The parser in `MawCore`**, beside `MawConf`: `MawCore` is a Guest workflow path, so every
  change of the parser would rebuild the guest files.
