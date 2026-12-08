# 0028: x86_64 Linux programs run through Rosetta, registered without the C flag

- Status: Accepted
- Date: 2026-12-05

## Context

Phase 10 (`prompts/10-rosetta.md`) runs x86_64 Linux programs in a distribution through Apple's
Rosetta, which Virtualization.framework gives a Linux machine as a directory share
(`VZLinuxRosettaDirectoryShare`, [0001](0001-native-virtualization-framework.md)). The guest
mounts the share and registers a `binfmt_misc` entry that names Rosetta as the interpreter of
x86_64 ELF files, in the mechanism of [0025](0025-mac-commands.md), decision 5 ("For phase
10"). The kernel already has 4K pages ([0003](0003-guest-kernel.md)) and `CONFIG_BINFMT_MISC=y`.

Apple's page "Running Intel binaries in Linux VMs"
(<https://developer.apple.com/tutorials/data/documentation/virtualization/running-intel-binaries-in-linux-vms.md>)
registers Rosetta with `update-binfmts --install rosetta <mount point>/rosetta --magic
"\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00" --mask
"\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff" --credentials
yes --preserve yes --fix-binary yes`, that is, with the flags `C`, `P`, and `F`. From macOS 27,
Intel binary translation is part of macOS: `VZLinuxRosettaDirectoryShare.availability` always
returns `installed`, and `installRosetta(completionHandler:)` returns at once.

The owner decided before the work began: Rosetta through `VZLinuxRosettaDirectoryShare`; its
entry in maw's `binfmt_misc` mechanism, in a file of its own under `/run/binfmt.d`, under its own
name; maw never installs Rosetta and never accepts its license; the kernel patches and 4K pages
stay; the global default belongs to phase 12; the official measurements are the owner's. Part 1
changed one decision: the entry's flags (see "Decision", item 4).

## What the platform does

Part 1 measured the platform on the owner's Mac (MacBook Pro, M1 Pro, macOS 27.0.1 `26A434`) on
2026-12-05, with a throwaway build that attached the share to the test daemon's distribution
machines, on test distributions from the cached image (Ubuntu 24.04, guest files of `main` at
`feb3742`). The share was mounted and the entry registered by hand, by guest root, in the test
distribution only. The x86_64 programs were the hand-written fixtures of
`Tests/Fixtures/rosetta`; nothing was downloaded.

- **Availability.** `availability` answered `installed`; 20 calls took 1.584 µs at the median
  and 3.042 µs at the slowest, and 20 creations of the share 1.833 µs and 27 µs.
- **The share.** It holds two static aarch64 executables, `rosetta` (1,726,424 bytes) and
  `rosettad` (393,224 bytes). Mounted with `ro,nosuid,nodev`, a write fails with `Read-only file
  system`. Without the options `uid=0,gid=0` of maw's patch 0001
  ([0021](0021-mac-share.md)), its files belong to whoever looks first, 1000 when the default user
  does and 0 when root does; with them, root in both orders.
- **Registration.** An entry in a file under `/run/binfmt.d` is registered by `systemctl restart
  systemd-binfmt`; `systemctl stop` removes every entry and `start` restores them. With Apple's
  flags the kernel shows `flags: POCF` (`C` implies `O`).
- **Running.** The fixture (static x86_64, 179 bytes) prints its line and exits 42 from
  `/mnt/mac` and from `/tmp`, on maw's kernel with its patches, with no kernel message about a
  missing feature. From `execve` to its exit status: from `/tmp`, 4.344 ms the first time and
  2.753 ms at the median of 20 warm runs (slowest 4.999 ms); from `/mnt/mac`, 10.798 ms and
  2.557 ms (2.799 ms). The arm64 counterpart: 0.778 ms and 0.323 ms (0.390 ms) from `/tmp`,
  1.062 ms and 0.480 ms (0.719 ms) from `/mnt/mac`.
- **The C flag.** A root-owned `setuid` copy of the variant, called by the default user, reports
  `euid=0 at_secure=1` with `C`, `P`, and `F`, and `euid=1000 at_secure=0` with `P` and `F`.
  Rosetta works without `C`.
- **Rosetta's environment variables.** Each of 31 names (`ROSETTA_DEBUGSERVER_PORT`, every
  `ROSETTA_` name in `rosetta`, and every capitalized string there with the `ROSETTA_` prefix)
  was set for one process, in a new network namespace with only its loopback up, for the
  root-owned `setuid` variant and the plain variant, each run by the default user and ended by
  root within 10 seconds. With `C`, in the `setuid` process:
  - `ROSETTA_DEBUGSERVER_PORT=47001` took effect: the process listened on `0.0.0.0:47001` as root
    (`users:(("variant-suid",pid=467,fd=5))`) and waited for a debugger before the program ran.
    Part 1 never connected to the port.
  - `ROSETTA_PRINT_IR=1` took effect: Rosetta wrote the program's code, as x86_64 instructions,
    to the caller's standard error.
  - `ROSETTA_PRINT_SEGMENTS=1` took effect: Rosetta wrote an address range to standard error.
  - Nine were ignored (`ADVERTISE_AVX`, `ALLOW_GUARD_PAGES`, `AOT_ERRORS_ARE_FATAL`,
    `DISABLE_AOT`, `DISABLE_EXCEPTIONS`, `DISABLE_SIGACTION`, `HARDWARE_TRACING_PATH`,
    `MEMORY_ACCESS_INSTRUMENTATION`, `SCRIBBLE_TRANSLATIONS`), and nineteen were rejected before
    the program ran (`rosetta error: invalid ROSETTA_ environment variable`, SIGTRAP, status
    133).
  The plain variant gave the same results.
- **An execute-only program.** With `C` (and so `O`), the default user runs a root-owned copy of
  mode 0711 that it cannot read, and `ROSETTA_PRINT_IR` then prints its code.
- **Other x86_64 handlers.** The kernel uses the matching entry registered last, and
  systemd-binfmt registers the files of `/usr/lib/binfmt.d`, `/etc/binfmt.d`, and `/run/binfmt.d`
  together, in the order of their names. A distribution's `qemu-x86_64.conf` is registered after
  `maw-rosetta.conf` and wins; `aa-qemu-x86_64.conf` loses. A file of the same name in
  `/etc/binfmt.d`, empty or linked to `/dev/null`, masks maw's file. A file whose interpreter is
  missing fails the service and leaves the other entries registered. Without any x86_64 entry,
  `dash` runs an x86_64 file as a shell script (status 2).
- **The cold boot.** In five boots, the Mach-O entries appeared 0.294 to 43.657 ms (median
  28.490 ms) after the first session's shell started; Rosetta's entry is registered in the same
  run of systemd-binfmt.
- **The cache.** `VZLinuxRosettaAbstractSocketCachingOptions` and
  `VZLinuxRosettaUnixSocketCachingOptions` tell the Rosetta runtime where to find a cache server,
  the share's `rosettad`, started as `rosettad daemon [<cache directory>]`. With an abstract
  socket, any guest user can connect to the name or bind it first; when the default user did, the
  runtimes of its own program and of a `setuid`-root program (uid 0) connected to its server and
  sent data, and `rosettad` then failed to start (`Failed bind socket: 98`). With a Unix socket,
  `rosettad` puts it in its root-owned cache directory of mode 0700, so no other user's program
  can use the cache. The fixture ran no faster with the cache.
- **The boot.** From a stopped machine to a prompt, 855.974 ms at the median of five with the
  share and 859.328 ms without it (development runs, load average about 1.9).

## Decision

1. **The share.** Every distribution machine whose Mac has Rosetta gets
   `VZLinuxRosettaDirectoryShare` on a virtiofs device with the tag `maw-rosetta`, without
   caching options. The provisioning machine of an installation, an export, or an import, and
   the initramfs machine of `mawd debug-boot`, never get it. Since phase 12, `maw --manage
   <name> --set-rosetta false` or `rosetta = false` in `~/.mawconfig` turns the share and its
   arguments off for a distribution ([0029](0029-settings.md), decision 6).
2. **Availability.** The daemon asks `availability` at each start of a distribution's machine and
   at each status request, never from a cached answer, through a protocol (`RosettaPlatform`)
   that also says whether the Mac is macOS 27 or later.
3. **The guest learns it from the kernel command line.** With the share, the daemon adds
   `maw.rosetta=maw-rosetta`; without it, `maw.rosetta-missing=<reason>`, one of
   `not-installed-command` (macOS 14 to 26), `not-installed` (macOS 27 and later), `not-supported`,
   and `share-failed`. Either comes with `maw.distro=<name>`, whose characters (letters, digits,
   `.`, `_`, and `-`, at most 64) need no encoding.
4. **The entry, without C.** The initramfs mounts the share at `/sysroot/run/maw/rosetta`,
   read-only, with `nosuid`, `nodev`, `uid=0`, and `gid=0`, before it runs
   `maw-agent binfmt-entries`, so that the entry is still written at the same point as
   `maw-macos.conf` (0025, decision 5). The agent then writes `/run/binfmt.d/maw-rosetta.conf`:

   ```
   :maw-rosetta:M::<Apple's magic>:<Apple's mask>:/run/maw/rosetta/rosetta:PF
   ```

   Its flags are `P` and `F`, not Apple's `C`, `P`, and `F`. With `C`, Part 1 showed that any
   guest user can make a `setuid`-root x86_64 program wait for a debugger as root on `0.0.0.0`,
   and can read the code of `setuid` and execute-only programs through `ROSETTA_PRINT_IR`.
   Without `C`, the kernel gives an x86_64 program the caller's credentials, and Rosetta's
   variables reach only the caller's own processes. The cost: a `setuid` or `setgid` x86_64
   program runs without its privilege, and an x86_64 program that its caller may execute but not
   read is probably not run (`O` is gone), which an integration test establishes. Both are in
   `docs/known-limitations.md`. maw's rule that no entry sets `C` stays true for every entry.
5. **The stub entry.** When the command line says that Rosetta is missing, or names the share but
   its mount failed, the agent writes an entry of the same name, magic, and mask whose
   interpreter is the agent's binary as `/run/maw/rosetta-missing`, with the flags `P` and `F`.
   Run in place of an x86_64 program, it writes one line on standard error that names the cause;
   on macOS 14 to 26, the command that installs Rosetta (`softwareupdate --install-rosetta`, which
   asks for an administrator's password); for a failed mount, the distribution's console log
   (`~/Library/Logs/maw/<name>.log`, the name `MawPaths.consoleLogFileName` gives); and that the
   distribution uses Rosetta from its next start (`maw --terminate <name>`). It exits with status
   126. Without either argument, no Rosetta file is written.
6. **A start that fails with the share.** If Virtualization.framework cannot configure or start
   a distribution's machine with the share, the daemon starts it once more without the share,
   with `maw.rosetta-missing=share-failed`. Only those two errors can come from the share; any
   other, such as a failed check of the disk or an agent that does not answer in time, fails the
   start at once, unchanged, so that a disk is not checked twice and a slow boot is not taken
   for Rosetta's fault. Only if the second start succeeds is the failure attributed to Rosetta:
   `maw --status` names the distribution until its next start with the share. If the second
   start fails too, the start fails as any other, with both errors, or with the one error if
   both are the same, and no Rosetta failure is recorded.
7. **What the CLI says.** `maw --status` shows one Rosetta line from the daemon's status reply:
   installed; installed but not given to a distribution at its last start; not installed (with
   the install command on macOS 14 to 26 only); or not supported. No message offers to install
   Rosetta. When the daemon does not run, `maw --status` prints its usual line and no Rosetta
   line. The status reply's new field makes the daemon interface version 11.
8. **No cache.** The abstract-socket mode is rejected: any guest user can take the name, and
   root's runtime connects to whoever holds it. The Unix-socket mode gives no user but root a
   cache. `docs/known-limitations.md` records the cache under phase 12b.
9. **Hidden options of `mawd serve`**, which `mawd install` neither accepts nor writes:
   `--without-rosetta` (no share and no Rosetta argument, the measurements' baseline),
   `--rosetta-not-installed` (machines start as if `availability` were `notInstalled`, so the
   integration tests reach the stub on any Mac), and `--rosetta-share-fails` (the share's
   configuration fails, so the integration tests reach the start without the share). `mawd
   serve` accepts at most one of them.

## Compatibility

- **This daemon with older guest files.** The machine gets the share and the new arguments. The
  older `init` reads only the arguments it knows, so it neither mounts the share nor writes a
  Rosetta file; the boot is unchanged and x86_64 programs fail as before.
- **An older daemon with these guest files.** The machine has no share and no Rosetta argument,
  so `init` mounts nothing and `binfmt-entries` writes `maw-macos.conf` only; the boot is
  unchanged.

Neither combination can fail a boot. A unit test covers the second, and an integration run of
this branch's daemon against `main`'s guest files covers the first.

## The security model

1. **The share.** A read-only virtiofs device of Apple's two files, under a tag and a mount point
   that maw fixes, owned by root in the guest whoever looks first. The guest can read it and
   cannot write it; the provisioning and initramfs machines never get it.
2. **No C.** An x86_64 program runs with its caller's credentials. Rosetta's variables,
   `ROSETTA_DEBUGSERVER_PORT` included, act only on processes of the user who sets them.
3. **A user's own debug server.** A user who runs their own x86_64 program with
   `ROSETTA_DEBUGSERVER_PORT` gets a listener on `0.0.0.0` with that user's rights, which phase
   08 forwards to the Mac's `localhost` as it forwards any listener of that user
   ([0023](0023-localhost-forwarding.md)).
4. **The entry.** Guest root can remove it, or mask it with `/etc/binfmt.d/maw-rosetta.conf`,
   which only changes how that machine runs x86_64 programs. A distribution's own x86_64 entry
   whose file sorts after `maw-rosetta.conf` wins.
5. **Installing Rosetta.** maw never installs it and never accepts its license; the guest cannot
   cause either.
6. **What the guest learns.** Only what the daemon writes on the kernel command line: whether
   the share is there, why not, and the distribution's name.

## The owner's official run

The owner ran `caffeinate -dims scripts/measure-rosetta.sh` on 2026-12-06 at 12:14:35Z, after a
restart, under the conditions of [0020](0020-distribution-figures.md), "Official measurements",
through the test daemon, on the Mac described above. The run was at commit `c53810b`, with the
guest files of `2c4bfc5` (Guest run 47554964262); no later commit changes the guest files. The
load average at the start was 1.58, 15.68, 15.26: the one-minute figure was under 2, and the 5-
and 15-minute figures were still high from the restart. The load average at the end was not
recorded, because the script printed it only at the start; it now prints a line at the end as
well. Each measurement ran in 5 boots; a figure is the median of the 5, with the slowest in
parentheses. All four measurements passed, and nothing was left behind.

| Measurement | Target | Result |
|---|---|---|
| Cold start to a prompt, with the share and the entry, against `mawd serve --without-rosetta` | adds under 20 ms | 875.437 ms (905.340 ms) against 884.864 ms (897.766 ms), so -9.4 ms: met |
| `x86_64-fixture`, first run after a boot | report | 3.796 ms (7.988 ms) |
| `x86_64-fixture`, median of 20 warm runs per boot | report | 2.502 ms (2.671 ms) |
| `x86_64-fixture`, slowest warm run per boot | report | 589.452 ms (1,215.219 ms) |
| `arm64-counterpart`, first run after a boot | report | 0.402 ms (0.417 ms) |
| `arm64-counterpart`, median of 20 warm runs per boot | report | 0.319 ms (0.364 ms) |
| `arm64-counterpart`, slowest warm run per boot | report | 0.429 ms (1,153.934 ms) |
| `availability`, 20 calls | report | 1.375 µs (29.000 µs) |
| Clean shutdown, with the share | report | 6,040 ms (6,562 ms); 3 of 5 ended with the stop request |
| Clean shutdown, `mawd serve --without-rosetta` | report | 472 ms (6,591 ms); 2 of 5 ended with the stop request |

The difference between the two shutdown medians is not Rosetta's cost. The times fall into two
groups, about 0.4 to 0.5 s, when the agent's shutdown completed, and about 6.0 to 6.6 s, when the
guest did not power off within 5,000 ms of the agent's acknowledgement and the daemon ended it
with Virtualization.framework's stop request; the median falls in whichever group holds three of
the five. In the development runs the stop request ended 6 of 15 shutdowns with the share and 3
of 15 without. `docs/known-limitations.md` records it under phase 12b ("Some shutdowns soon
after a boot take about 2.6 s.").

**The slowest warm runs.** In 3 of the 5 boots, one of the 20 warm runs of `x86_64-fixture` took
684.310, 589.452, and 1,215.219 ms, and in 1 of the 5, one of `arm64-counterpart` took
1,153.934 ms, while the medians of the warm runs were 2.502 and 0.319 ms. The development run of
the same measurements, on 2026-12-06 at 10:44:46Z at `72ea3e5` with a one-minute load average
of 3.37, showed the same kind of outlier once: `arm64-counterpart` 424.442 ms in 1 of 5 boots,
with the slowest warm run of `x86_64-fixture` at most 5.893 ms. The outliers therefore occur
with both programs, the native one included, and are not the translation's. What the
measurement does (`Tests/mawdTests/RosettaMeasurements.swift`, `measuresTheFixture`) bounds the
possible causes but does not establish one:

- It times each run with `date +%s%N`, the wall clock, so a step of the guest's clock during a
  run adds to that run. The guest's clock starts from `maw.clock`, the Mac's time in whole
  seconds (`Guest/initramfs/init`), and `systemd-timesyncd` may step it once it reaches its time
  server; decision record 0013, item 7, found that its first lookup usually takes about 5.5 s,
  which would put most steps after these runs. No record of the steps exists for this run.
- It starts the runs as soon as `systemd-binfmt` is active, shortly after the boot, while
  systemd may still be starting other services, so a stall of the guest during that start
  would also show here. The warm runs of `x86_64-fixture` come first, and so earlier in the
  boot than those of `arm64-counterpart`.

The run's logs were removed because nothing was left behind, so neither cause can be checked
against it. `docs/known-limitations.md` records the outliers under phase 12b.

## Consequences

- x86_64 Linux programs, static or dynamic, run in every distribution on a Mac with Rosetta; a
  dynamic one needs its x86_64 libraries in the distribution, which maw does not provide.
- `setuid` and `setgid` x86_64 programs run without their privilege, and execute-only x86_64
  programs do not run: Rosetta cannot read them, and exits with status 133
  (`RosettaIntegrationTests.runsSetuidProgramsWithTheCallersRights`).
- An x86_64 program run as the first command of a stopped distribution can fail until
  systemd-binfmt has run, as a Mach-O file can.
- There is no translation cache and no switch per distribution until phase 12.
