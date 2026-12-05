# Phase 10: Rosetta

Read `CLAUDE.md`, `docs/decisions/` (0001, 0003, 0020, 0021, and 0025 above all),
`docs/daemon.md`, `docs/protocol.md`, `docs/distributions.md`, `docs/security.md`, and
`docs/known-limitations.md` first.

On Apple Silicon, Virtualization.framework can give a Linux machine Apple's Rosetta translator
as a directory share (`VZLinuxRosettaDirectoryShare`). With the share mounted and a `binfmt_misc`
entry that names Rosetta as the interpreter of x86_64 ELF executables, the guest runs x86_64
Linux programs as if they were native. maw has planned this since its first decision record:
decision record 0001 lists `VZLinuxRosettaDirectoryShare` as the API for x86_64 binaries
(`docs/decisions/0001-native-virtualization-framework.md`, "Decision"), decision record 0003
chose 4K pages partly because x86_64 software, which runs through Rosetta from this phase, is
written for them (`docs/decisions/0003-guest-kernel.md:69`), and the kernel already has
`CONFIG_BINFMT_MISC=y` for this phase (`Guest/kernel/maw.config:108`,
`Guest/kernel/check-config.sh:70`). Phase 09 built the mechanism that registers maw's
`binfmt_misc` entries and fixed where Rosetta's entry goes
(`docs/decisions/0025-mac-commands.md`, "Decision", item 5, "For phase 10";
`prompts/09-interop.md:303-311`). This phase adds the share, the entry, the switch on the Mac,
and the messages for a Mac without Rosetta.

Apple's page "Running Intel binaries in Linux VMs"
(https://developer.apple.com/tutorials/data/documentation/virtualization/running-intel-binaries-in-linux-vms.md)
says that macOS 27 directly integrates support for Intel binary translation, without needing
to install Rosetta: from macOS 27, `VZLinuxRosettaDirectoryShare.availability` always returns
`installed`, and `installRosetta(completionHandler:)` returns immediately. On macOS 14 to 26,
Rosetta must be installed on the Mac before a machine can have the share. maw requires macOS 14
(`CLAUDE.md`), so it handles both.

Rosetta adds a new device that the host serves to the guest, and its entry is the first of maw's
that sets the `C` flag, so a `setuid` x86_64 program runs Apple's translator with the program's
privileges. "Security" below is therefore part of every requirement, and a Part 1 result that
shows a requirement cannot be met safely stops the work until the owner has decided.

The phase is delivered in one pull request, on branch `phase/10-rosetta`, which Part 1 creates from
the latest `main` (see "Part 1"), unless the owner decides otherwise (question 7). Keep it small.
Anything not needed for this phase goes into a separate `fix/` branch or into
`docs/known-limitations.md`. If the plan's estimate exceeds 1,000 added lines outside `Tests/`, say
so in the plan; if the work exceeds 1,500 added lines outside `Tests/`, stop and ask before going
on.

## The owner's decisions

These are decided. Do not reopen them in the plan; if a measurement shows that one cannot hold,
stop and report it with the numbers.

1. **Rosetta through Virtualization.framework.** The guest gets Rosetta through
   `VZLinuxRosettaDirectoryShare` on a `VZVirtioFileSystemDeviceConfiguration`, as decision
   record 0001 lists it. No other translator or emulator is shipped or configured.
2. **One `binfmt_misc` mechanism.** Rosetta's entry is a `BinfmtEntry` (`MawCore`) in the list that
   `maw-agent binfmt-entries` writes, in a file of its own under `/run/binfmt.d`, written at the
   same point of `Guest/initramfs/init` as `maw-macos.conf`, under its own name
   (`docs/security.md:742`), with Apple's flags `C`, `P`, and `F`
   (`docs/decisions/0025-mac-commands.md`, "Decision", item 5, "For phase 10"). Apple's page
   "Running Intel binaries in Linux VMs" (see the introduction) registers Rosetta with
   `--credentials yes --preserve yes --fix-binary yes`, which is `C`, `P`, and `F`; its instruction
   to set `preserve` to `no` applies to Rosetta in macOS 13, which maw does not support. The Mach-O
   entries `maw-macho-arm64` and `maw-macho-universal` and their file `maw-macos.conf` do not
   change, and they still never set `C`. maw still never writes to `register` or `status`, and never
   writes `-1` to any `binfmt_misc` entry (`docs/decisions/0025-mac-commands.md`, "Decision", item
   5).
3. **maw never installs Rosetta.** When Rosetta is not installed, maw says so and, on macOS 14
   to 26, suggests a command that the owner runs on the Mac. On macOS 27 and later, Intel binary
   translation is part of macOS and `availability` always returns `installed` (see the
   introduction), so there is nothing to install and no message shows an install command. maw
   never calls `VZLinuxRosettaDirectoryShare.installRosetta`, never runs `softwareupdate`, and
   never accepts Rosetta's license on the owner's behalf. Nothing in this work installs
   Rosetta: not the session, not a test, not a script. If Rosetta is not installed on the owner's
   Mac, Part 1 stops and reports; installing it is the owner's decision.
4. **The kernel.** 4K pages stay (`docs/decisions/0003-guest-kernel.md:69`). The patches in
   `Guest/kernel/patches/` do not change in this phase. If Part 1 shows that Rosetta needs a
   kernel configuration option that `Guest/kernel/maw.config` lacks, report it before the plan;
   if it shows that Rosetta fails because of one of maw's patches, stop and report.
5. **The global default stays in phase 12.** A default for every distribution in `.mawconfig`
   belongs to phase 12, as interop's does (`docs/decisions/0025-mac-commands.md`, the owner's
   decision 2; `docs/known-limitations.md`, "Mac programs cannot be switched off for every
   distribution, nor from inside one").
6. **Official measurements are the owner's.** The boot-time cost of the share is measured by
   the owner under the conditions of `docs/decisions/0020-distribution-figures.md`, "Official
   measurements" (see "Speed targets").

## Questions for the owner

These are open. The session asks them with the Part 1 report, if not before, and does not
plan until the owner has answered. Each lists the options and a recommendation.

1. **A switch per distribution.**
   - (a) No switch: every distribution gets Rosetta when the Mac has it installed.
   - (b) A switch on the Mac per distribution, as interop's (`docs/decisions/0025-mac-commands.md`,
     the owner's decision 2): stored in `distro.json` as `rosetta`, where absent means the default
     of question 2, set through `maw --manage <distro> --set-rosetta <true|false>`, shown by
     `maw --list --verbose`, and applied at the machine's next start, because the share is part of
     the machine's configuration. This changes the daemon interface.
   - Recommendation: (b). Because of the `C` flag (see "Security"), the owner should be able to
     take a distribution's `setuid` x86_64 programs away from Rosetta without uninstalling it,
     and a distribution that brings its own x86_64 handler (such as `qemu-user-static`) should
     be able to keep it. Like interop's, the switch holds against guest users other than root
     and the default user, who cannot write `distro.json` on the share, and not against guest
     root or the default user, who can write it through `/mnt/mac` (`docs/known-limitations.md`,
     "The switch on the Mac does not hold against the guest").
2. **The default.** On for every distribution, installed or imported, when Rosetta is installed
   on the Mac, as interop is, or off until the owner turns it on. Recommendation: on.
3. **What a guest process sees when the Mac has no Rosetta**, or the distribution's switch is
   off.
   - (a) The kernel's own answer: the shell reports `Exec format error`. The CLI says why in
     `maw --status` only.
   - (b) As (a) while the switch is off, and, when Rosetta is not installed, an entry under the same
     name whose interpreter is the agent's binary under its own name (as `mac-exec` is). It writes
     one line on standard error that names the cause and, on macOS 14 to 26, the command that
     installs Rosetta, and says that the distribution uses Rosetta from its next start
     (`maw --terminate <distro>` on the Mac), and exits with status 126. That entry has the flags
     `P` and `F`, never `C`. For this, the guest learns from the daemon why the share is missing
     (the switch is off, or Rosetta is not installed) and which case of decision 3 applies (macOS 14
     to 26, or 27 and later); the plan chooses how the daemon tells it, and unit tests cover it.
     When the distribution has an x86_64 handler of its own, such as `qemu-user-static`'s, this
     entry matches the same files and can take x86_64 programs away from that handler, depending on
     the order of registration (Part 1, "Other x86_64 handlers").
   - Recommendation: (b). The owner learns of the missing translator where the x86_64 program
     fails, not only in `maw --status`. The cost is a second registration path and its tests.
4. **Rosetta's ahead-of-time cache** (`VZLinuxRosettaCachingOptions`, with its two concrete
   classes `VZLinuxRosettaUnixSocketCachingOptions` and
   `VZLinuxRosettaAbstractSocketCachingOptions`, macOS 14: a Unix socket or an abstract socket
   between the Rosetta runtime in the guest and the process that serves the cache). Apple's page
   names that process only as the Rosetta daemon; Part 1 finds what in the share serves the
   cache and how it is started.
   - (a) Not in this phase. Part 1 measures what it would gain, and
     `docs/known-limitations.md` records it under phase 12.
   - (b) On, with an abstract socket name, the process that serves the cache, as Part 1 finds it,
     started by a runtime systemd unit that the initramfs writes, as `maw-agent.service` is, and its
     cache under a root-owned directory of mode 0700 on the distribution's disk. An abstract socket
     has no file permissions: any guest process in the same network namespace can bind a free name
     first, or after the server exits, and serve translated code to other users' x86_64 processes,
     root's included, unless the runtime checks its peer (Part 1, "The cache").
   - (c) As (b), with a Unix socket at a path under `/run/maw`.
   - Recommendation: decide after Part 1. Without numbers, (a): the cache writes to the
     distribution's disk, adds a process that serves it in every distribution, and adds a store
     of translated code that a process able to write it could use to run code in every x86_64
     process of another user, root included. Part 1 says what protects it.
5. **The suggested command, on macOS 14 to 26.** Part 1 reads from `softwareupdate(8)` and
   Apple's documentation, without running anything, which command installs Rosetta on those
   versions, whether it needs an administrator, and what `--agree-to-license` does.
   Recommendation: suggest the command without `--agree-to-license`, so that the owner sees the
   license before agreeing to it. On macOS 27 and later, no install command is shown (decision
   3).
6. **The entry's name.** `maw-rosetta`, which keeps the `maw-` prefix of every entry that maw
   registers and lets maw tell its own entry from a distribution's, or `rosetta`, Apple's name.
   Recommendation: `maw-rosetta`, in `/run/binfmt.d/maw-rosetta.conf`.
7. **Delivery.** One pull request, or two (the share and the entry first; the switch and the
   messages second). Recommendation: one, within the line limits above.

## Part 1 (before the plan): what the platform does

Before you write the plan, measure on the owner's Mac what the plan depends on, with a throwaway
build in a scratchpad worktree on a detached HEAD, with no branch; nothing of it is pushed, and the
worktree is removed afterwards. Run it as temporary `.integration` tests through
`scripts/integration-test.sh --filter <suite>`, which installs the test daemon under its own label,
on a test distribution that the run installs from the cached image and removes afterwards; never
commit those tests. When Part 1 is reported, leave a build in `.build` that matches the owner's
installed guest files, run `./scripts/sign-dev.sh`, and say so in the report.

Part 1 uses the owner's installed guest files. Its throwaway build changes only host code: it
attaches the Rosetta share to the test distribution's machine, but the initramfs cannot mount the
share or write the entry. In the test distribution only, guest root therefore mounts the share by
hand at a temporary path outside `/run/maw`, read-only, with `nosuid` and `nodev`, and registers the
entry through a temporary file under `/run/binfmt.d` that it writes by hand. Afterwards it removes
the entry (`-1` to that entry only), deletes the file, and only then unmounts the share, because the
`F` flag keeps the interpreter open while the entry exists. That `-1` is a one-off step by hand in
the test distribution, not maw's code, which never writes `-1` (decision 2). The mount and the
registration at boot are verified by the phase's integration tests, not by Part 1.

Part 1 writes the fixture of "Tests", its listing, its variant for the `C` flag, and the arm64
counterpart of "Tests" in the throwaway worktree, and the phase commits them unchanged. The
scratchpad is under `/private/tmp`, which macOS clears at a restart, and the owner's official
measurements require one, so the files are kept in git: right after Part 1, before the throwaway
worktree is removed, the session creates a local branch `phase/10-rosetta` from the latest `main` in
a separate scratchpad worktree (so that the main checkout stays on `main`), commits there the
fixture, its listing, its variant, the arm64 counterpart, and their SHA-256 values, does not push
it, and then removes that worktree; the branch remains. The phase continues on that branch; if
`main` has moved by the time the phase starts, `main` is merged into it, never rebased. Part 1 runs
no other x86_64 program than the fixture, its variant, and their copies in the run's own directory
or in the test distribution, and contacts no network. If a measurement needs a larger x86_64 program
(question 4), ask the owner first which one and from where.

Find out and report, with the commands and their output:

- **The Mac's version.** What `sw_vers` reports, and so which case of decision 3 applies.
- **Rosetta on the owner's Mac.** What `VZLinuxRosettaDirectoryShare.availability` reports in
  the test daemon (`notSupported`, `notInstalled`, or `installed`), how long the call takes
  (median and slowest of 20), and, from Apple's documentation only, whether the answer can
  change while the daemon runs. Read-only: if Rosetta is not installed, stop and report
  (decision 3).
- **The command that installs it.** For question 5, from `softwareupdate(8)` and Apple's
  documentation, without running it.
- **The share.** What the share holds in the guest (`ls -l`, sizes), its mount options, that it is
  read-only from the guest, and what `findmnt` shows. The owner and group that `ls -ln` shows in
  both lookup orders (root first, and the default user first), with patch 0001's mount options
  `uid=0,gid=0` and without them (`docs/decisions/0021-mac-share.md`). Whether a tag of maw's
  choosing works (`VZVirtioFileSystemDeviceConfiguration.validateTag`). What reading
  `Guest/initramfs/init` and the agent's mount code (`Sources/MawAgentKit/MacShareMount.swift`)
  shows about mounting the share under `/sysroot/run/maw` before the line that runs `binfmt-entries`
  (`Guest/initramfs/init:98`): that `/sysroot` and its `/run` are mounted at that point, and that a
  mount there with `nosuid` and `nodev` stays mounted after `switch_root`, as `/mnt/mac` does.
- **Apple's registration.** The `update-binfmts` command that Apple documents for Rosetta (its name,
  magic, mask, and flags), quoted with its source. Its magic and mask must match x86_64 ELF
  executables and shared objects (`e_type` 2 and 3) and no Mach-O header. If Apple's flags differ
  from `C`, `P`, and `F` (decision 2), stop and report the difference.
- **Registration through systemd-binfmt.** Whether the entry from the hand-written file under
  `/run/binfmt.d` is registered by `systemctl restart systemd-binfmt`, and again after
  `systemctl stop` and `start` (which phase 09 found to remove and restore its entries,
  `docs/decisions/0025-mac-commands.md`, "What the platform does"), with the `F` flag opening the
  interpreter at registration. What `/proc/sys/fs/binfmt_misc/<name>` shows (its `flags:` line,
  which lists `O` when `C` is set).
- **Running the fixture.** The fixture of "Tests" from the run's own directory under `/mnt/mac` and
  from the guest's `/tmp`: its output, its exit status, what `file` reports, and the time from
  `execve` to exit, first run and warm, median and slowest of 20, against the arm64 counterpart of
  "Tests".
- **The cold boot.** From a stopped test distribution, how long after the agent accepts the first
  session the Mach-O entries appear in `/proc/sys/fs/binfmt_misc`, median and slowest of 5.
  systemd-binfmt registers them in the same run as it will register Rosetta's entry, so an x86_64
  program run as the first command of a stopped distribution meets the same delay
  (`docs/known-limitations.md`, "A Mach-O file run right after a cold boot fails with
  `Exec format error`"). The phase's integration tests measure it for Rosetta's entry.
- **The kernel.** That Rosetta runs on maw's kernel with patches 0001 and 0002, and whether it
  reports any missing kernel feature (decision 4).
- **The `C` flag.** With a copy of the fixture's variant owned by root, with the `setuid` bit, in
  the test distribution (never under `/mnt/mac`, which is mounted `nosuid`): the effective user ID
  that it runs with and the `AT_SECURE` value that it sees, called by the default user, with the
  flags `C`, `P`, and `F`, and, for the record only, without `C`. Report whether Rosetta works
  without `C` at all, and the variant's size. Then the same `setuid` copy, called by the default
  user, with Rosetta's own environment variables set: `ROSETTA_DEBUGSERVER_PORT` and any other that
  the share's `rosetta` binary names (`strings`), in the test distribution only. The test daemon is
  registered with `mawd serve --without-forwarding` (as
  `Tests/mawdTests/ForwardingMeasurements.swift` does), which stops forwarding to the Mac's
  `localhost` but does not keep a guest listener from the Mac: a guest listener on `0.0.0.0` is
  reachable from the Mac at the guest's NAT address (`docs/decisions/0023-localhost-forwarding.md`,
  "Reaching the guest's NAT address"). Every such check therefore runs inside a guest network
  namespace that has only its own loopback: guest root starts it with `unshare --net`, first runs
  `ip link set lo up` inside it and records `ip addr` there, and runs the copy as the default user
  inside it. Record what `ss -ltnp` shows inside the namespace, and end the process within a time
  limit. A bind error from Rosetta counts as the variable taking effect. Report whether each
  variable takes effect and the `AT_SECURE` value that the variant prints. If any variable takes
  effect in the `setuid` process, stop and report to the owner before anything else.
- **Other x86_64 handlers.** What happens when the distribution has an entry of its own for
  x86_64 ELF files, such as `qemu-user-static`'s or a `rosetta` entry left by another tool:
  which entry the kernel uses, in which order systemd-binfmt registers files from
  `/usr/lib/binfmt.d`, `/etc/binfmt.d`, and `/run/binfmt.d`, and whether a file of the
  distribution's with maw's file's name overrides it (binfmt.d(5)). The same for an entry as
  question 3 (b) describes, under Rosetta's entry's name with the flags `P` and `F`: whether it
  takes x86_64 programs away from the distribution's own handler. Use temporary entry files in
  the test distribution; install no package.
- **The cache.** For question 4: what `VZLinuxRosettaUnixSocketCachingOptions` and
  `VZLinuxRosettaAbstractSocketCachingOptions` do, what in the share serves the cache and how it is
  started, what runs in the guest and as which user, where the cache is stored and with which owner
  and mode, whether a user other than root can bind or connect to the socket's name, whether the
  Rosetta runtime checks its peer (for example with `SO_PEERCRED`), and the time of the fixture's
  first and warm runs with and without the cache.
- **The boot.** The time from the machine's start to a prompt with and without the share
  attached, median and slowest of 5, as development measurements (see "Speed targets"). In
  Part 1 no entry is registered at boot.

Put the results in the plan and, in short, in decision record 0028 (see "Docs"). If a result
makes one of the owner's decisions impossible or unsafe, stop and report before planning.

## Product requirements

- **Running x86_64 programs.** With Rosetta installed on the Mac and the distribution's switch on
  (question 1), an x86_64 Linux ELF executable, static or dynamic, runs in the distribution by its
  path, from the distribution's disk and from `/mnt/mac`, with its arguments, environment, standard
  streams, signals, and exit status as an arm64 program has them. A dynamic executable needs its
  x86_64 libraries in the distribution; maw does not provide them (see "Out of scope"). Until
  systemd-binfmt has registered Rosetta's entry, about 200 ms after the agent accepts the first
  session, an x86_64 program run as the first command of a stopped distribution fails with
  `Exec format error`, as a Mach-O file does (`docs/known-limitations.md`, "A Mach-O file run right
  after a cold boot fails with `Exec format error`"). This phase does not change the boot's
  ordering, which belongs to phase 12 there.
- **Availability.** `mawd` asks `VZLinuxRosettaDirectoryShare.availability` at each start of a
  distribution's machine, never from a cached answer, so that Rosetta installed while `mawd` runs is
  used at the machine's next start. A machine starts with the share only when Rosetta is installed
  and the switch is on; otherwise it starts without the share and without Rosetta's entry, and never
  fails to start for that reason. Under question 3 (b), a machine whose Mac has no Rosetta, with the
  switch on, gets the entry of question 3 (b) instead. When `availability` is `notSupported`, or
  when creating the share fails although `availability` returned `installed`, the machine starts
  without the share and without Rosetta's entry; the plan defines the line that `maw --status` shows
  for each case, with its suggested fix, and what the guest learns in each (question 3 (b)). The
  provisioning machine of an installation, an export, or an import, and the initramfs machine of
  `mawd debug-boot`, never get the share.
- **What the CLI says.** `maw --status` shows one line for Rosetta: installed, not installed, not
  supported, or, after a machine start at which creating the share failed, that failure (see
  "Availability"). The line comes from the daemon's status reply, as the test daemon's
  `--rosetta-not-installed` requires (see "Architecture"); when the daemon is not running,
  `maw --status` prints its not-running line as it does now (`Sources/maw/Maw.swift:191-203`),
  without a Rosetta line. When Rosetta is not installed, the line says that maw does not install it
  and that each running distribution uses it from its next start (`maw --terminate <distro>`); on
  macOS 14 to 26 it also names the command of question 5, and on macOS 27 and later it names no
  install command (decision 3). `--set-rosetta true` (question 1) on a Mac without Rosetta succeeds
  and prints the same line on standard error. No message offers to install Rosetta. Messages follow
  `CLAUDE.md`: a typed error or notice with a user-facing message and a suggested fix, never a raw
  Swift error.
- **The switch** (question 1 (b)): `maw --manage <distro> --set-rosetta <true|false>`, stored in
  `distro.json`, shown by `maw --list --verbose`, applied at the next start; the CLI says so when
  the machine is running. `maw --manage` takes one setting per call, as it does now
  (`Sources/maw/Maw+Validation.swift:91-98`). `maw --import` takes `--set-rosetta false` as it takes
  `--set-interop false`, and takes both together, because an import starts the distribution at once
  (`docs/decisions/0025-mac-commands.md`, "Decision", item 13), so that an archive's first start can
  run with neither. An older `distro.json` without the field reads as the default of question 2. The
  daemon interface changes: increment `DaemonInterface.version`, update `docs/daemon.md`.
- **Mac programs keep working.** `mac`, the Mach-O entries, `pbcopy`, `pbpaste`, and `xdg-open`
  behave as on `main`.

## Speed targets

Measure through the test daemon on test distributions that the measurement installs from the
cached image and removes afterwards. Record the median and the slowest of 5 runs in the pull
request, with the date, the commit, and the load average, as development measurements. The owner
then runs the same measurements under the conditions of
`docs/decisions/0020-distribution-figures.md`, "Official measurements": after a restart, on AC
power, with Low Power Mode off, under `caffeinate -dims`, with only Terminal open, and with the
load averages that `sysctl -n vm.loadavg` gives at the start and end of the run. Provide one
command for that run, `scripts/measure-rosetta.sh`, which runs the measurements through
`scripts/integration-test.sh` as `scripts/measure-interop.sh` does, and tag the measurements so
that the integration tests can run without them. The cold start without the share uses a hidden
option of `mawd serve`, `--without-rosetta`, which `mawd install` neither accepts nor writes, as
`--without-mac-share` is (`docs/daemon.md`). With it, a machine gets no share and no Rosetta
entry of either kind, the entry of question 3 (b) included. If a target is missed, report the
number, where the time goes, and what would close the gap.

| Measurement | Target |
|-------------|--------|
| Cold start to a prompt, with the share and the entry, against `--without-rosetta` | adds under 20 ms to the median (proposed; the owner sets it) |
| The fixture, from `execve` to its exit status in the guest, first run after boot and warm | report, against the arm64 counterpart of "Tests" |
| `availability` in the daemon, per machine start | report |
| With the cache (question 4 (b) or (c) only): the fixture's first and warm runs | report, against no cache |

## Architecture

- **The share.** `MawVirtualization` adds a second `VZVirtioFileSystemDeviceConfiguration` with
  a `VZLinuxRosettaDirectoryShare` to a distribution machine's configuration when the daemon asks
  for it. Its tag is `maw-rosetta`, a constant next to `MacShare.tag` (`maw-mac`,
  `Sources/MawCore/MacShare.swift`), unless Part 1 shows that it cannot be.
- **Who mounts it, and where.** The daemon adds `maw.rosetta=<tag>` to the kernel command line, as
  it adds `maw.share=<tag>`. The initramfs has the agent mount the share at
  `/sysroot/run/maw/rosetta` before the line that runs `binfmt-entries` (`Guest/initramfs/init:98`),
  and so before `switch_root`. The mount is read-only, with `nosuid`, `nodev`, `uid=0`, and `gid=0`
  (patch 0001's options, `docs/decisions/0021-mac-share.md`; the patch does not change), so that its
  files show root as their owner whoever looks first. The distribution sees it at
  `/run/maw/rosetta`, on the `/run` that the initramfs mounted, and nothing is written to the
  distribution's disk, except the cache directory if question 4 (b) or (c) is chosen. The
  interpreter is `/run/maw/rosetta/rosetta`. The agent's mount command checks its target without
  following links, as `maw-agent mount-mac-share` does, and a failure never stops the boot.
- **The entry.** `BinfmtEntry` gains Rosetta's entry (question 6) and a file per group of entries,
  so that `maw-agent binfmt-entries` writes `maw-macos.conf` unchanged and Rosetta's file beside it.
  Because the share is mounted before that line, decision 2's point stays, and `binfmt-entries`
  writes Rosetta's file only if `/sysroot/run/maw/rosetta/rosetta` exists. Under question 3 (b), it
  writes the other entry instead when what the guest learns from the daemon is that Rosetta is not
  installed, and nothing when the switch is off or with `--without-rosetta`. The magic and mask are
  Apple's, from Part 1. The type's documentation and its invariant change from "never `C`" to "never
  `C` except Rosetta's entry, whose flags are Apple's".
- **The availability** is behind a protocol in `MawDaemonKit` or `MawVirtualization`, so that unit
  tests and the integration tests run every case without changing the Mac. The protocol takes the
  case from the platform: the answer of `availability`, and whether the macOS version is 14 to 26,
  where Rosetta is installed separately, or 27 and later, where it is part of macOS. The protocol
  also wraps creating the share (`VZLinuxRosettaDirectoryShare()`), so that a unit test can make the
  creation fail. The unit tests cover both cases on any Mac. A hidden option of `mawd serve`,
  `--rosetta-not-installed`, makes the test daemon behave as if Rosetta were not installed, so that
  the integration tests cover that path on any Mac, whatever its version: the guest learns that
  Rosetta is not installed and, under question 3 (b), gets the entry of question 3 (b). It differs
  from `--without-rosetta`, the measurements' baseline (see "Speed targets"), with which the machine
  gets no Rosetta entry of either kind. `mawd install` neither accepts nor writes either option.
- **The protocol.** No change of the guest protocol is expected. If the plan needs one,
  increment `ProtocolVersion` and update `docs/protocol.md`. A change of the daemon interface
  increments `DaemonInterface.version` and updates `docs/daemon.md`.
- **No new third-party dependency.** Approved ones only (`CLAUDE.md`).
- The plan says which parts change the guest files, the guest protocol, and the daemon interface.

## Security

Write decision record 0028 and `docs/security.md`'s changes before the code they describe, and
show both in the plan. Record in `docs/security.md`:

- **A new entry point, "Rosetta".** A second virtiofs device that Virtualization.framework serves
  to every distribution machine with the switch on: what it shares (Apple's Rosetta directory,
  from Part 1), that the guest can read it and cannot write it, that its tag and mount point are
  fixed by maw, and that the provisioning machine never gets it.
- **The `C` flag.** With `C`, the kernel computes the new process's credentials from the x86_64
  program, its `setuid` and `setgid` bits and file capabilities included, rather than from the
  interpreter, and opens the program for the interpreter (`O`). A `setuid`-root x86_64 program
  therefore runs Rosetta, Apple's closed-source translator, as root, with arguments, environment,
  and input that an unprivileged caller chooses. A defect in Rosetta would then be a way to guest
  root for any guest user. Guest root may ask for Mac programs through interop
  (`docs/decisions/0025-mac-commands.md`, the owner's decision 3), so such a defect would also give
  a guest user who is not the default user a way to run programs on the Mac as the owner. Say what
  limits it: `/mnt/mac` is mounted `nosuid`, so only programs on the distribution's own disk count;
  the switch (question 1), which holds against guest users other than root and the default user, who
  are held to file modes on the share and cannot write `distro.json` (`docs/security.md`, "Other
  users of the distribution"), but not against guest root or the default user, who can write it
  through `/mnt/mac`, as for interop (`docs/decisions/0025-mac-commands.md`, "The security model",
  item 1; `docs/known-limitations.md`, "The switch on the Mac does not hold against the guest"); and
  Part 1's result for a `setuid` copy. Say why maw keeps `C` (Apple's registration, decision 2) and
  that maw's own Mach-O entries still never set it.
- **The entry.** Its name, file, magic, mask, and flags; who can remove or replace it (guest root,
  which only changes how that machine runs x86_64 programs); and what happens when the distribution
  registers its own x86_64 handler (Part 1). Replace the sentence at `docs/security.md:742` ("Phase
  10 registers Rosetta's entry in the same way, under its own name.") with a reference to the new
  section, and reword `docs/security.md:693` ("the `binfmt_misc` entries never have the `C` flag")
  to say that the Mach-O entries never have it, with a reference to the new section.
- **Installing Rosetta.** maw never installs it and never accepts its license (decision 3); the
  guest cannot cause either.
- **The cache** (question 4 (b) or (c) only): the socket and who can reach it, the cache
  directory's owner and mode, the daemon's user, and what a process that can write the cache
  could do.
- **The trust model.** Reword the sentence in "Trust model" that says the guest "has no other files
  of the Mac" (`docs/security.md:17-18`), which the Rosetta share makes false, so that it names the
  read-only Rosetta share; and update "Trust model" further if Part 1 shows that the share changes
  more of what a distribution can reach on the Mac.

## Guest files

This phase changes the guest files (the initramfs, for the mount and the entry, and the agent, for
the mount command, the entries, and question 3 (b)). Follow `README.md`, "After a change of the
guest protocol or the daemon interface", and the rules for the shared working tree in
`prompts/11c-distribution-figures.md`, "Installing the builds": open the pull request as a draft as
soon as Guest workflow paths have changed, so that the Guest workflow builds the guest files; tell
the owner before the first build that changes the guest protocol or the daemon interface; and give
the owner the exact procedure to install the branch's build, with `scripts/fetch-guest.sh`, and to
return to `main`. The owner installs the branch's build; never run `scripts/fetch-guest.sh` or
`mawd install` yourself. The kernel does not change, unless the owner approves a kernel
configuration option after Part 1 (decision 4); the procedure to install the branch's build then
also confirms that the new kernel runs.

## Tests

Follow decision record 0018 for the test groups.

**The fixture.** The x86_64 program that the tests and Part 1 run, written in Part 1 and committed
unchanged by the phase (see "Part 1"), is a minimal static x86_64 ELF executable of at most 512
bytes, which writes one fixed line and exits with a fixed status. It is written by hand from an
annotated listing kept in the repository next to its bytes, so that a reviewer can check every byte
against the listing; no compiler, assembler, or download produces it. Its SHA-256 is a constant in
the tests. The tests check the bytes against that constant before they write them to the run's own
directory or into the test distribution, and a unit test checks the same. A variant for the `C`
flag, which prints its effective user ID and the value of `AT_SECURE` (auxiliary vector type 23)
from its own stack, is built the same way, with its own listing and SHA-256 constant. The 512-byte
limit applies to the fixture only: the plan sets the variant's size limit, and Part 1 reports its
size. The arm64 counterpart against which the fixture is timed, an arm64 ELF executable of the same
behavior, is built the same way, with its own listing and SHA-256 constant. No test fetches anything
from the network.

**Unit tests, run in CI:**
- The entries: Rosetta's magic and mask, as bytes, equal to those of Apple's command from Part 1,
  its flags `C`, `P`, and `F`, and its registration string, in the format of `maw-macos.conf`; that
  it matches x86_64 ELF executables and shared objects, and matches no arm64 ELF, 32-bit ELF,
  big-endian ELF, shell script, or Java class file header, and no Mach-O header: thin arm64
  (`0xfeedfacf` with `CPU_TYPE_ARM64`), thin x86_64 (`0xfeedfacf` with `CPU_TYPE_X86_64`,
  `0x01000007`), 32-bit (`0xfeedface`), universal (`0xcafebabe`), and 64-bit universal
  (`0xcafebabf`); that the Mach-O entries still match no ELF header, an x86_64 ELF header included;
  that every Mach-O entry's name begins with `maw-`, that Rosetta's is the name of question 6, and
  that names are unique among the entries that one boot writes (the entry of question 3 (b) takes
  Rosetta's name only when Rosetta's entry is not written); that only Rosetta's entry sets `C`; that
  `maw-macos.conf` is unchanged byte for byte; and which files `binfmt-entries` writes with and
  without the share.
- The fixture, its variant, and the arm64 counterpart: their SHA-256, and that the fixture's and the
  variant's headers match Rosetta's entry and no Mach-O entry.
- The machine's configuration: the share and `maw.rosetta` present only when Rosetta is installed
  and the switch is on, never on the provisioning machine or the initramfs machine, and never
  with `--without-rosetta` or `--rosetta-not-installed`; what the guest learns of the reason
  (the switch off, or Rosetta not installed) and of the case of decision 3, in each case;
  `--rosetta-not-installed` gives the not-installed case, and `--without-rosetta` gives no
  Rosetta entry of either kind.
- The availability and the messages: each case of `availability` on macOS 14 to 26 and on macOS 27
  and later, `notSupported`, and a share whose creation fails; the line of `maw --status` in each;
  that an install command appears only on macOS 14 to 26; and that no message offers to install
  Rosetta.
- The switch (question 1 (b)): `distro.json` with and without the field, the CLI's parsing,
  `--import --set-rosetta false`, `--import` with `--set-interop false` and `--set-rosetta false`
  together, `--manage` with both settings refused with its message, the daemon interface's messages,
  and the notice that the change applies at the next start.
- The agent's mount command: its arguments, its target checks, and its failures.

**Integration tests** (`.integration`, through `scripts/integration-test.sh`), on test distributions
from the cached image. Every test that checks Rosetta's entry, its absence, or the fixture after a
machine starts first waits, with a time limit, until the Mach-O entries are registered, as
`Tests/mawdTests/InteropIntegrationTests.swift` does, because systemd-binfmt registers Rosetta's
entry in the same run; the time it took is reported.
- The fixture runs from the run's own directory under `/mnt/mac` and from the distribution's
  `/tmp`, with its output and exit status.
- `/proc/sys/fs/binfmt_misc/maw-rosetta` (or the name of question 6) is enabled with the
  expected flags, and is still there after `systemctl restart systemd-binfmt`; the Mach-O
  entries are unchanged.
- `/run/maw/rosetta` is mounted read-only, a write to it fails, and its files show root as owner and
  group when the default user looks first.
- A root-owned `setuid` copy of the fixture's variant reports the effective user ID and the
  `AT_SECURE` value that Part 1 found, so that a change of the flags is noticed.
- The same `setuid` copy, run as the default user with `ROSETTA_DEBUGSERVER_PORT` and the other
  Rosetta variables that Part 1 found set, inside a guest network namespace made by guest root with
  `unshare --net` and `lo` up, with a time limit: nothing listens in the namespace, and the program
  exits normally. Rosetta comes with macOS and changes with its updates, so this is checked at every
  run, not only in Part 1.
- With the switch off and the machine restarted: no share, no Rosetta entry, and the fixture
  fails with `Exec format error`. With `--rosetta-not-installed`: no share; under question 3 (b),
  the entry of question 3 (b) with the flags `P` and `F`, and the fixture fails with its message
  and exit status 126; under question 3 (a), no Rosetta entry and `Exec format error`; and
  `maw --status` shows the line for the Mac's version.
- The provisioning machine's console shows no Rosetta tag (`maw-initramfs: virtiofs tags:`). The
  tests that compare that whole console line (`Tests/mawdTests/MacShareIntegrationTests.swift:74`
  and `:103-105`) are changed to match the tags as a set, because a distribution machine's line then
  names both shares; the new check is written the same way.
- An import with `--set-rosetta false`, and one with `--set-interop false` and `--set-rosetta false`
  together, start their first boot without the Rosetta tag on the console and without Rosetta's
  entry in the first session, as `Tests/mawdTests/InteropIntegrationTests.swift:407-418` checks an
  import with `--set-interop false` (`CLAUDE.md`: anything touching VM lifecycle needs an
  integration test).
- `mac /usr/bin/true` and a Mach-O copy under the run's own directory still run.
- The measurements under "Speed targets", tagged as described there.

The tests never install Rosetta, never call `installRosetta`, and never run `softwareupdate`.

## Docs

- `docs/decisions/0028-rosetta.md`: the owner's decisions and answers, Part 1's results, the
  share, its tag and mount point, the entry and its flags, the availability and the messages,
  the switch, the cache decision, and the security model of this phase.
- `docs/decisions/0025-mac-commands.md`: the paragraph "For phase 10" points to 0028, and the
  statements that Rosetta's entry makes false are updated, or marked as superseded by 0028: in
  "Decision", item 5, "never sets `C`" (line 231) and "a unit test checks that no maw entry matches
  an ELF header" (lines 243-244); in "The security model", item 4, "and never sets `C`" (line 428).
- `docs/daemon.md`: the share, the availability, the switch, the hidden options
  `--without-rosetta` and `--rosetta-not-installed`, and the interface change.
- `docs/protocol.md`: only if the guest protocol changes.
- `docs/distributions.md`: what a distribution sees (`/run/maw/rosetta`, the entry and its file, the
  kernel argument), that maw writes nothing to its disk for Rosetta (except the cache directory,
  under question 4 (b) or (c)), and how to add x86_64 libraries for dynamic programs, as a pointer
  to Ubuntu's documentation rather than a procedure that maw supports.
- `docs/security.md`: as described under "Security".
- `README.md`: running x86_64 Linux programs; on macOS 14 to 26, installing Rosetta on the Mac
  with the command of question 5; on macOS 27 and later, that Intel binary translation is part of
  macOS and nothing is installed; and the switch.
- `docs/known-limitations.md`: add what the pull request defers (the global default in `.mawconfig`
  under phase 12; the cache, if question 4 defers it; x86_64 containers, untested; anything Part 1
  found that is not fixed). Extend the item "A Mach-O file run right after a cold boot fails with
  `Exec format error`" to x86_64 programs, and the item "The switch on the Mac does not hold against
  the guest" to `rosetta` in `distro.json`.
- `docs/ROADMAP.md`: 10 is marked done.
- This file reaches `main` through its own pull request before the phase's pull request, which
  does not add it again.

## Out of scope

- x86_64 containers in Docker or Podman, and `binfmt_misc` inside containers. The `F` flag may
  let them work, but this phase neither tests nor documents them beyond a line in
  `docs/known-limitations.md`.
- Multiarch `apt` setup (`dpkg --add-architecture amd64`, x86_64 package sources) beyond what the
  acceptance criteria need, which is none: the fixture is static.
- Any change of the kernel patches in `Guest/kernel/patches/` (decision 4).
- Installing Rosetta, or accepting its license, by any part of maw (decision 3).
- A global default in `.mawconfig` and a guest-side preference in `/etc/maw.conf` (phase 12).
- Thin x86_64 Mach-O files in the Mach-O entries; `mac` runs them by their Mac path
  (`docs/decisions/0025-mac-commands.md`, "Decision", item 5). 32-bit x86 Linux programs.
- Changes to the terminal app.

## Acceptance criteria

- The root package: `swift build -Xswiftc -warnings-as-errors`; `swift build --build-tests
  -Xswiftc -warnings-as-errors`, then `scripts/test-groups.sh all .build/test-results`;
  `swift format lint --strict --recursive Sources Tests Package.swift`.
- `App/MawTerminalKit` builds and its tests pass, as CI's "Terminal app" job runs them.
- After every build or test command, `./scripts/sign-dev.sh`, so that the installed daemon stays
  signed.
- CI and the Guest workflow are green.
- `scripts/integration-test.sh` passes, and the pull request records the development
  measurements and the owner's official run under "Speed targets".
- `/code-review` and `/security-review` ran on the complete diff against `main`, and the pull
  request states what each found and what was done about it (`CLAUDE.md`, "Workflow").

The owner confirms, with the branch's build and guest files installed, using the signed `maw` by its
full path (it is not on the owner's `PATH`). The session gives every command and writes the fixture
into a directory under `/mnt/mac` of the session's choosing. Every check that runs the fixture runs
it in a shell opened after the machine has started, never as the first command of a stopped
distribution (see "Product requirements").

- With `Ubuntu-24.04` running, `maw --status` shows Rosetta as installed.
- In a shell in `Ubuntu-24.04`, the fixture prints its line and gives its exit status, and
  `file` names it an x86_64 executable.
- `cat /proc/sys/fs/binfmt_misc/maw-rosetta` (or the name of question 6) shows it enabled with
  the expected flags, and `findmnt /run/maw/rosetta` shows the share read-only.
- With the switch off for `Ubuntu-24.04` (question 1 (b)), after `maw --terminate Ubuntu-24.04`,
  the fixture fails as question 3 decides, `maw --list --verbose` shows the switch, and the
  fixture runs again after the switch is on and the machine has restarted.
- `mac sw_vers -productVersion` and a Mach-O copy under `/mnt/mac` still run.
- No macOS question appeared, or the owner reports what appeared.
- `Ubuntu-24.04` is otherwise unchanged.

## How to work

1. Run Part 1 and report its results with the questions above. Wait for the owner's answers.
2. Present a short plan. It must cover: Part 1's results and what follows from each; the owner's
   answers; the draft of decision record 0028's security model and of `docs/security.md`'s
   changes; the share, its tag, its mount point, and who mounts it; the entry, its file, and
   `BinfmtEntry`'s changes; the availability and every message; the switch and the interface
   change; the fixture, its listing, and its checksum; the guest files and the procedure to
   install and return; and an estimate of the added lines outside `Tests/`. Wait for approval.
3. Push the branch early as a draft pull request, as "Guest files" requires; ask the owner to
   install its build and to run the checks above and the official measurements; finish as
   described in the Workflow section of `CLAUDE.md`. Wait for the owner to merge it.
