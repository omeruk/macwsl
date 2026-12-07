# Phase 12: Configuration and lifecycle

Read `CLAUDE.md`, `docs/decisions/` (0013, 0021, 0023, 0024, 0025, 0026, 0027, and 0028 above
all), `docs/daemon.md`, `docs/protocol.md`, `docs/distributions.md`, `docs/security.md`, and
`docs/known-limitations.md` first.

Until now every setting of maw is fixed in code. A distribution's machine gets every CPU of the Mac
and half of its memory (`VMConfiguration.distributionResources`,
`Sources/MawVirtualization/VMConfiguration.swift:119`;
`docs/decisions/0013-systemd-and-the-agent.md`, item 5), `.full` disk synchronization (item 6), no
swap, the owner's home directory read-write at `/mnt/mac` (`docs/decisions/0021-mac-share.md`),
`localhost` forwarding (`docs/decisions/0023-localhost-forwarding.md`), DNS through the Mac
(`docs/decisions/0024-dns-through-the-mac.md`), Mac programs
(`docs/decisions/0025-mac-commands.md`), and Rosetta (`docs/decisions/0028-rosetta.md`). A machine
stops 60 seconds after its last session, and the daemon exits 300 seconds after its last client and
machine (`DaemonTimeouts`, `Sources/MawDaemonKit/MachineHandle.swift:62`). Nothing handles the Mac's
sleep. `/etc/maw.conf` is read for one setting, `[user] default` (`MawConf`,
`Sources/MawCore/MawConf.swift`).

`docs/ROADMAP.md`, row 12, gives this phase `.mawconfig`, `maw.conf`, idle shutdown, sleep and
wake with the guest clock, and a `.mawconfig` setting for `.fsync` disk synchronization; row 12b
keeps the closing of the remaining limitations, the long-running and sleep-and-wake soak tests,
and the review of `docs/security.md` as a whole. `CLAUDE.md`, "On-disk layout (host)", already
fixes the two files: `~/.mawconfig` holds global settings, "like `.wslconfig`: memory, CPUs, swap,
idle timeout", and `/etc/maw.conf` inside each distribution, "like `wsl.conf`: default user,
automount, boot command". `MawPaths.globalConfigFile` (`Sources/MawCore/MawPaths.swift:176`)
names the first; nothing reads it yet.

`docs/known-limitations.md`, "Phase 12: Configuration and lifecycle", lists 18 items. Each is
named below, under "What happens to each known limitation", with what this phase does with it.

The phase is delivered in several pull requests, in order, each on its own branch from the
latest `main`, as phases 08 and 09 were (question 17). Part 1 comes before the first plan.
Anything not needed for this phase goes into a separate `fix/` branch or into
`docs/known-limitations.md`. If a pull request's plan estimates more than 1,000 added lines
outside `Tests/`, say so in the plan; if its work exceeds 1,500 added lines outside `Tests/`,
stop and ask before going on.

## The owner's decisions

These are decided. Do not reopen them in the plan; if a measurement shows that one cannot hold,
stop and report it with the numbers.

1. **The files and their roles** are those of `CLAUDE.md`, "On-disk layout (host)": `~/.mawconfig`
   for global settings, `/etc/maw.conf` inside each distribution, `distro.json` for a
   distribution's metadata, `state.json` for the daemon's settings such as the default
   distribution, and the other files and directories that it lists. This phase adds no file on
   the Mac beyond them and gives none of them another role. If an answer to a question below
   would need one, it says so, and the owner decides whether to change `CLAUDE.md`; the session
   never changes it.
2. **No automated test puts the Mac to sleep.** Tests simulate a sleep by pausing and resuming a
   test distribution's machine. Checks with a real sleep are a procedure that the owner runs
   (see "Part 1" and "Acceptance criteria").
3. **Nothing is installed on the owner's Mac for VS Code.** The session never installs VS Code or
   any of its extensions. It installs an ssh server only in a test distribution, and only after
   asking the owner each time.
4. **Official measurements are the owner's**, under the conditions of
   `docs/decisions/0020-distribution-figures.md`, "Official measurements" (see "Speed targets").
5. **Out of scope:** the terminal app editing `~/.mawconfig`; `SMAppService` and packaging, which
   belong to phase 13; and the soak tests and the security review of phase 12b.

## What happens to each known limitation

Every item of `docs/known-limitations.md`, "Phase 12: Configuration and lifecycle", in its
order there. "Resolved" names the pull request of question 17's recommended split that removes
it; "Question" names the question whose answer decides it; "12b" moves it, with its reason, to
"Phase 12b: Hardening" in the pull request named.

| # | Item | What this phase does |
|---|------|----------------------|
| 1 | Rosetta cannot be switched off, for one distribution or for all. | Resolved: the switch per distribution, the `.mawconfig` default (pull request A), and the guest's preference (pull request C); question 8. |
| 2 | Rosetta's translation cache is not used. | Question 14: recommended 12b, moved in pull request A. |
| 3 | The switch on the Mac does not hold against the guest. | Question 6 (security); pull request B removes it or rewrites it as the answer decides. |
| 4 | The share of the home directory cannot be turned off. | Resolved (pull request B); question 5. |
| 5 | A copy within the share loses a hole in the middle of a file. | Question 14: recommended 12b, moved in pull request A. |
| 6 | No setting for `.fsync` disk synchronization. | Resolved (pull request A). |
| 7 | The memory balloon is not driven. | Question 14: recommended 12b, moved in pull request A. |
| 8 | The distribution figures name the default user from `distro.json` only. | Resolved (pull request C). |
| 9 | `localhost` forwarding cannot be turned off. | Resolved (pull request A). |
| 10 | DNS through the Mac cannot be turned off. | Resolved (pull request C, a guest change). |
| 11 | A forwarded connection does not keep a machine running. | Question 11; resolved by pull request A under the recommended answer. |
| 12 | A file that a session writes in `/tmp` early in a boot is deleted. | Question 13; Part 1 measures; resolved by pull request C under the recommended answer if the cost meets its target, otherwise moved to 12b in pull request C. |
| 13 | Mac programs cannot be switched off for every distribution, nor from inside one. | Resolved: the `.mawconfig` default (pull request A) and `[interop] enabled` (pull request C). |
| 14 | What a request to run a Mac program sees while the Mac sleeps is not measured. | Resolved: measured by the owner's sleep procedure in Part 1, handled in pull request D. |
| 15 | A running Mac program does not keep its machine running. | Question 11; resolved by pull request A under the recommended answer. |
| 16 | A Mach-O or x86_64 file run right after a cold boot fails with `Exec format error`. | Question 13, as item 12. |
| 17 | What a clipboard or open request sees while the Mac sleeps is not measured. | Resolved as item 14. |
| 18 | `BROWSER` reaches only maw's sessions. | Question 10; pull request C. |

An item that a question moves to 12b is removed from the phase 12 section and added to the
phase 12b section, with its reason, in the pull request named; an item that the phase resolves
is removed in the pull request that resolves it (`CLAUDE.md`, "Workflow").

## Questions for the owner

These are open. The session asks them with the Part 1 report, if not before, and does not plan
until the owner has answered. Each lists the options and a recommendation.

1. **The format and the names of `~/.mawconfig`.**
   - (a) `.wslconfig`'s format: one section, `[maw]`, of `key = value` lines; `#` and `;` begin a
     comment; keys are compared without regard to case; sizes as `.wslconfig` writes them (`8GB`,
     `512MB`); booleans `true` and `false`. Where a setting means what a `.wslconfig` setting
     means, it takes that name: `memory`, `processors`, `swap`, `vmIdleTimeout`,
     `localhostForwarding`, and `dnsTunneling`. The others take maw's own names:
     `daemonIdleTimeout`, `diskSync`, `macShare`, `macShareFolders`, `interop`, and `rosetta`.
   - (b) As (a), with the section `[wsl2]`, so that a copied `.wslconfig` is read; its settings
     that maw does not have then become warnings (question 3).
   - (c) maw's own sections, such as `[machine]`, `[network]`, `[share]`, and `[daemon]`.
   - Recommendation: (a). A user who knows `.wslconfig` reads the file at once, and a file
     copied from Windows is not mistaken for one written for maw.
2. **The defaults and the limits.** Every default keeps today's behavior. Proposed:

   | Setting | Default | Limits | Takes effect |
   |---------|---------|--------|--------------|
   | `memory` | half of the Mac's memory | 1 GiB to the Mac's memory less 2 GiB, and within `VZVirtualMachineConfiguration`'s minimum and maximum (`VMConfiguration.Limits.host`) | the machine's next start |
   | `processors` | every CPU of the Mac | 1 to the Mac's CPU count, within the same limits | the machine's next start |
   | `swap` | `0`, none (question 4) | 0 to 64 GiB | the machine's next start |
   | `vmIdleTimeout` | 60 seconds | 1 second to 24 hours, or `never` (question 11) | the machine's next start |
   | `daemonIdleTimeout` | 300 seconds | 30 seconds to 1 hour; never `never`, because the owner's install procedures rely on the daemon's idle exit (`prompts/11c-distribution-figures.md`, "Installing the builds") | the daemon's next idle period |
   | `diskSync` | `full` | `full` or `fsync` | the machine's next start |
   | `macShare` | `readWrite` | question 5 | the machine's next start |
   | `localhostForwarding` | `true` | `true` or `false` | the machine's next start |
   | `dnsTunneling` | `true` | `true` or `false` | the machine's next start |
   | `interop` | `true` | `true` or `false`; a distribution's own switch wins (question 7) | the machine's next start |
   | `rosetta` | `true` | `true` or `false`; a distribution's own switch wins (question 7) | the machine's next start |

   `vmIdleTimeout` and `daemonIdleTimeout` are in milliseconds, as `.wslconfig`'s
   `vmIdleTimeout` is, or with a unit (`60s`, `5m`). Recommendation: the table.
3. **Errors, and when a change takes effect.**
   - An unknown key, a key outside `[maw]`, and a key given twice (the last one counts) are
     warnings. An invalid value, such as `memory = 0` or `macShare = maybe`, is an error that
     refuses every machine start until it is fixed, so that a mistake never gives a machine more
     than the owner chose (a `macShare` that fell back to its default would share the whole home
     directory read-write). A file that is not a regular file, is larger than 64 KiB, or is not
     valid UTF-8 is an error as well. A missing file is no error: every default applies.
   - Every message names the file as `~/.mawconfig`, the line number, the key, what is wrong,
     and the fix, for example: `~/.mawconfig:7: "maybe" is not a value of macShare. Use
     readWrite, readOnly, off, or folders.` A warning: `~/.mawconfig:3: maw has no setting
     "networkingMode"; it is ignored. Remove the line, or see README.md, "Settings".`
   - The daemon reads the file at each machine start, and applies the machine settings that it
     read to that machine until it stops; at each status request, for the warnings and the
     comparison below; and each time it becomes idle, for `daemonIdleTimeout`. No session reads
     it, and nothing watches it. Warnings go to `mawd.log`, to standard error of
     the `maw` command whose request started the machine, and to `maw --status`, which also
     names each running machine that was started with settings that differ from the file's
     now, with `maw --terminate <name>` as the fix.
   - A setting that the installed guest files cannot apply (`dnsTunneling = false` or `swap`
     with guest files older than pull request C; see "Product requirements"): (a) the start is
     refused with a message that names the setting and says that the fix is to install the
     current guest files; (b) the start goes on without the setting, with that message.
     Recommendation: (a), for the reason given above for an invalid value: a machine never runs
     with less than the owner chose without the owner's knowing it.
   - Recommendation: as described, with (a) for a setting that the guest files cannot apply.
4. **Swap.** maw configures none today, and the kernel has `CONFIG_SWAP=y`
   (`Guest/kernel/maw.config:28`).
   - (a) A sparse swap image next to the distribution's `disk.img`, attached as a second virtio
     block device and formatted by the initramfs at each start, as WSL's swap file is. This adds
     a file to "On-disk layout (host)", which decision 1 fixes: the owner would change
     `CLAUDE.md` first.
   - (b) A swap file in the distribution's root file system, at a path that the plan fixes (for
     example `/var/lib/maw/swap`), which the initramfs creates with `fallocate` and `mkswap`
     when the size changes, enables with `swapon --discard`, and which `maw --export` leaves
     out. The daemon passes the size as `maw.swap=<MiB>`. A guest file change. The distribution,
     or an imported archive, controls that path, so the initramfs treats it as "Product
     requirements", `swap`, requires.
   - (c) zram, a compressed swap device in memory: a kernel configuration option, no file, and
     no gain beyond what compression gives.
   - (d) No swap setting in this phase; `swap` is a warning, and the item moves to 12b.
   - Recommendation: (b), with the default `0`. It needs no new file on the Mac and no kernel
     change, the disk image stays sparse until pages are swapped out, and `--discard` returns
     them. Part 1 measures what it adds to a start that creates the file.
5. **What `macShare` offers.** Part 1 establishes which of these Virtualization.framework
   supports.
   - `readWrite`: the home directory, as now.
   - `readOnly`: the home directory through `VZSharedDirectory(url:readOnly:)`. Writes fail in
     the guest.
   - `off`: no device and no `maw.share` or `maw.home` argument, as `mawd serve
     --without-mac-share` gives now (`docs/daemon.md`); the machine has no `/mnt/mac` mount.
   - `folders`: only the folders that `macShareFolders` names, read-write, through
     `VZMultipleDirectoryShare`, each at `/mnt/mac/<its path below the home directory>`, so that
     `mawpath`, the working directory's translation, and `MacPath` keep their mapping. Whether a
     name may contain `/`, so that a folder below the home directory's first level can be shared,
     is a Part 1 result; if it may not, `folders` takes first-level folders only.
   - Per distribution or for all: the setting is global; a switch per distribution
     (`--set-mac-share`) is recorded under 12b.
   - Recommendation: all four, global only, as described. A switch per distribution is worth
     little while another distribution with the full share can write that switch (question 6).
6. **The switches against the guest** (`docs/known-limitations.md`, "The switch on the Mac does
   not hold against the guest"; `docs/decisions/0025-mac-commands.md`, "The security model",
   item 1). The switches live in `distro.json`, and from this phase also in `~/.mawconfig`. Both
   are under the home directory, so with `macShare = readWrite`, guest root and the default user
   of any running distribution can write them through `/mnt/mac` and change any setting for any
   distribution at its next start, `macShare` itself included. The same access already lets them
   write `~/.zshrc` or `~/Library/LaunchAgents` and run programs as the owner
   (`docs/decisions/0021-mac-share.md`, "Consequences").
   - (a) State it, and let the share setting make the boundary: the switches hold only with
     `macShare` set to `readOnly` or `off`. maw cannot tell reliably whether a shared folder lets a
     guest run programs as the owner, so with `folders`, `maw --status` says that maw cannot
     guarantee the switches, and names `~/Library/LaunchAgents`, the folder that holds the `mawd`
     executable, and the shell startup files as examples of what a shared folder must not
     contain. `maw --status` and `maw --list --verbose` say whether the switches hold under the
     current settings. `docs/security.md` says so in "Trust model".
   - (b) Keep maw's own files out of the share whatever `macShare` says: share the home
     directory as `VZMultipleDirectoryShare` of its first-level folders except `Library`. Files
     at the first level, `~/.mawconfig` and every other dotfile among them, are then not shared,
     and a folder created in the home directory appears in the guest at the next start only.
   - (c) Store the switches outside the home directory, such as in the Keychain. This gives
     `distro.json` and `~/.mawconfig` other roles, which decision 1 excludes, and leaves the
     other ways from the share to the owner's account open.
   - (d) Protect `distro.json` with a message authentication code whose key is in the Keychain,
     so that the daemon refuses a file that maw did not write. `~/.mawconfig` is written by the
     owner's hand and cannot be protected this way.
   - Recommendation: (a). (b) and (c) protect two files while the share still lets the guest run
     programs as the owner by other paths; (a) is honest about that, and gives the owner a
     setting under which the switches are a boundary.
7. **The order of precedence.** From lowest to highest: the built-in defaults; `~/.mawconfig`;
   a distribution's switch in `distro.json`, where one exists (`interop`, and `rosetta` from
   question 8), with an absent field meaning `~/.mawconfig`'s value; and `/etc/maw.conf` in the
   distribution, which can only turn a feature off, never on. The hidden options of `mawd serve`
   (`--without-forwarding` and the others, `--machine-idle-timeout` and `--daemon-idle-timeout`)
   win over all of them, for the test daemon.
   - Recommendation: as described, with guest-side switches for Mac programs, Rosetta, and the
     mount of the share only (question 9). A setting inside the guest can only turn a feature off
     because the guest controls that file: guest root writes it, and an imported archive brings
     it. If it could turn a feature on, an archive could take back what the owner turned off on
     the Mac. Turning a feature off from inside gives the guest nothing that guest root could not
     already do, such as masking the `binfmt_misc` entries or not mounting the share, and it lets
     a distribution's owner say what that distribution wants.
8. **Rosetta's switch per distribution.** `maw --manage <distro> --set-rosetta <true|false>`,
   stored in `distro.json` as `rosetta`, shown by `maw --list --verbose`, taken by `maw --import`
   as `--set-interop` is (with both together), and applied at the next start, as phase 10's
   prompt proposed (`prompts/10-rosetta.md`, question 1 (b)). With the switch off, the daemon
   attaches no share and adds neither `maw.rosetta` nor `maw.rosetta-missing`
   (`docs/decisions/0028-rosetta.md`, decision 3).
   - (a) A switched-off distribution gets no Rosetta file, so an x86_64 program fails with
     `Exec format error`, as with older guest files (0028, "Compatibility"). No guest change.
   - (b) A new reason, `maw.rosetta-missing=switched-off`, for which the stub entry (0028,
     decision 5) names the switch and the command that turns it on. A guest change.
   - Recommendation: (a). The owner turned it off; `maw --list --verbose` says so, and the guest's
     behavior does not change.
9. **`/etc/maw.conf`.** Proposed settings, read by the agent's subcommands in the initramfs and
   by the agent, never by the daemon:
   - `[user] default`: unchanged; the agent reads it for each session, and `maw-agent
     mount-mac-share` at each start.
   - `[boot] command`: run once at each start, as guest root, through `/bin/sh -c`, by a runtime
     unit that the initramfs writes and that runs `maw-agent boot-command`, which reads the
     command from the file itself, so that no command text is copied into a unit file. Its output
     goes to the journal. Sessions do not wait for it. The provisioning machine never runs it.
   - `[automount] enabled`: `false` leaves `/mnt/mac` unmounted (`maw-agent mount-mac-share`
     reads it, as it reads `[user] default`). `root` and `options`, which `wsl.conf` has, are not
     supported: maw's paths depend on `/mnt/mac`. Each gives a line on the console.
   - `[interop] enabled`: `false` makes the agent refuse requests for Mac programs, the clipboard,
     and opening, and leaves out `maw-macos.conf`.
   - `[interop] rosetta`: `false` leaves out Rosetta's file and the stub.
   - `[interop] browser`: `false` leaves `BROWSER` unset (question 10).
   - Every setting but `[user] default` takes effect at the distribution's next start, as
     `wsl.conf`'s settings do; `[user] default` applies to each new session, as now. maw still
     reads only `[user] default` from `/etc/wsl.conf`; an imported archive's other `wsl.conf`
     settings stay unapplied (`docs/distributions.md:532-538`).
   - Recommendation: as described.
10. **`BROWSER` for every process** (`docs/decisions/0026-clipboard-and-open.md`, decision 1).
    - (a) Runtime files only, written by the initramfs under `/run`: a drop-in of the system
      manager (`DefaultEnvironment=BROWSER=xdg-open` in `/run/systemd/system.conf.d/`) for
      services, and `/run/environment.d/` for user managers. Part 1 measures which processes then
      have it: a system service, a user service, a login shell through `runuser -l` and `su -l`,
      and a cron job. An ssh login reads `/etc/environment` and `/etc/profile.d`, not `/run`, and
      is expected not to have it; README.md says how to set it for ssh.
    - (b) As (a), and a file under the distribution's `/etc` (such as
      `/etc/profile.d/maw-browser.sh`) written at each start, so that ssh logins have it. maw then
      writes to the distribution's own files at every boot, which 0013 avoided ("a guest update
      never modifies an installed distribution").
    - (c) As now.
    - Recommendation: (a). Part 1's results decide whether the ssh gap is worth (b).
11. **Idle shutdown** (`MachineRegistry.scheduleIdleStopIfUnused`,
    `Sources/MawDaemonKit/MachineRegistry.swift:268`, counts the daemon's leases only).
    - **`never`**: allowed for `vmIdleTimeout`. Recommendation: allowed.
    - **What keeps a machine running**: (a) sessions only, as now; (b) sessions, open forwarded
      connections, and running Mac programs, clipboard, and open requests; (c) as (b), and any
      forwarded listener. Recommendation: (b). An open connection or a running Mac program is
      work in progress that the stop would cut; a listener alone is not, and under (c) any
      distribution that runs a server would never stop.
    - **Time asleep**: the registry's timer runs on `ContinuousClock`
      (`Sources/mawd/Serve.swift:199`), which on macOS counts time asleep, so a machine idle for
      30 seconds before a sleep stops as soon as the Mac wakes. (d) Count it, as now; (e) do not:
      the timers use `SuspendingClock`. Recommendation: (e), for the machine's and the daemon's
      idle timers. A machine was paused, not idle, while the Mac slept, and a user who opens the
      lid finds what was running before.
12. **Sleep and wake.**
    - **How `mawd` learns of them**: (a) `NSWorkspace`'s `willSleepNotification` and
      `didWakeNotification` on the main run loop, which the daemon already runs for
      `ScreenLockMonitor` (0026, decision 5); (b) IOKit's `IORegisterForSystemPower`, which can
      also delay the sleep; (c) a gap between `ContinuousClock` and `SuspendingClock`, checked
      on a timer, without either API. Recommendation: (a), with (c) as a check when a
      notification is missing; Part 1 shows whether (a)'s notifications reach the daemon in the
      owner's sleep procedure.
    - **What the daemon does before a sleep**: (d) nothing, as now; (e) pause every machine
      (`VZVirtualMachine.pause`) and resume it after the wake. Recommendation: (d), unless Part 1
      shows a defect that (e) avoids.
    - **The guest's clock after a wake.** The guest's clock starts from `maw.clock`, the Mac's time
      in whole seconds (`Guest/initramfs/init:65`), and only `systemd-timesyncd` corrects it later.
      Decision record 0013, item 7, found that its first lookup usually takes about 5.5 seconds, and
      it depends on the NAT network, the DNS path, and a time server; nothing tells it of a wake,
      which the guest does not see. (f) Leave it to `systemd-timesyncd`; (g) a new request of the
      guest protocol, `setClock`, in which the daemon sends the Mac's time and the agent sets
      `CLOCK_REALTIME` when the difference exceeds a threshold that the plan sets from Part 1, sent
      after each wake and once after each start, which also gives the boot's clock better than whole
      seconds. Recommendation: (g).
13. **The boot's order** (0013, item 3, "Sessions do not wait for the boot";
    `docs/known-limitations.md`, "A file that a session writes in `/tmp` early in a boot is
    deleted." and "A Mach-O or x86_64 file run right after a cold boot fails with `Exec format
    error`.").
    - (a) The agent holds each session that arrives before `systemd-tmpfiles-setup.service` and
      `systemd-binfmt.service` have finished, for at most a limit that the plan sets from Part 1,
      and lets it go when both have finished, failed, or are masked, or at the limit, with a line on
      the console. Sessions after that pay nothing.
    - (b) The agent registers the `binfmt_misc` entries itself before it is ready. This reverses
      maw's rule that it never writes to `register` (0025, "Decision", item 5) and does nothing
      for `/tmp`.
    - (c) As now; both items move to 12b.
    - Recommendation: (a) if Part 1 shows that it adds less than the target under "Speed targets"
      to a cold start to a prompt, otherwise (c).
14. **The memory balloon, Rosetta's cache, and the hole lost in a copy within the share.**
    - **The balloon**: 12b. Virtualization.framework's traditional balloon only takes memory to
      a target that the host sets; driving it needs a policy that follows the guest's free memory
      without causing its out-of-memory killer, and that policy can only be judged over long runs,
      which are 12b's soak tests. This phase gives the owner `memory` instead.
    - **Rosetta's cache**: 12b. It needs a socket that only its own server can hold (0028,
      decision 8), and its gain must be measured on a larger x86_64 program, which the tests do not
      have and which would have to be fetched.
    - **The hole**: 12b. It is not a setting: the bytes are intact
      (`docs/decisions/0027-compressed-files-on-the-share.md`, "Consequences"), the kernel patches
      change only for a defect that loses data or gives a wrong answer, and whether Apple's server
      or the kernel's fallback fills the hole is still to be established.
    - Recommendation: 12b for all three, for these reasons.
15. **VS Code Remote-SSH.** The phase checks whether Ubuntu's image has an ssh server; if not, the
    owner installs one in the distribution. The guest's sshd listens on port 22, which `localhost`
    forwarding never binds on the Mac, because the daemon binds no port below 1024
    (`privilegedOnMac`, 0023, "Decision", item 5). The Mac's own port 22, used by Remote Login when
    it is on, therefore never collides with the guest's.
    - (a) sshd on a second port of 1024 or above (such as 2222), which forwarding makes reachable
      at the Mac's `localhost:2222`; VS Code connects there. If a Mac program holds that port, it is
      not forwarded (`inUseOnMac`), and the distributions screen says why.
    - (b) An ssh `ProxyCommand` that runs `maw -d <distro> -e nc 127.0.0.1 22` (or another
      relay that the distribution has; the phase checks whether the image has `nc`), so that no
      port on the Mac is opened, `localhost` forwarding may be off, and the session that VS Code
      holds keeps the machine running.
    - Recommendation: document both, (b) first. The phase tries both with the Mac's own `ssh`
      client against a test distribution, with a throwaway key and `known_hosts` file in the run's
      own directory, never `~/.ssh`; the owner tries VS Code itself (decision 3).
16. **Where `~/.mawconfig`'s parser lives.**
    - (a) In `MawCore`, beside `MawConf`, sharing its tokenizer. `Sources/MawCore/**` is a Guest
      workflow path, so the pull request that adds it changes the guest files, opens as a draft,
      and needs an install by the owner although the guest's behavior does not change.
    - (b) In a host module (`MawDaemonKit`, or a new macOS-only module), so that the parser itself
      adds nothing to a Guest workflow path. Pull request A still changes one, because `rosetta` is
      a field of `DistroMetadata` (`Sources/MawCore/DistroMetadata.swift`), and pull request B does
      if `mawpath` (`Sources/MawAgentKit/MawPathCommand.swift`) or `MacPath` (`Sources/MawCore`)
      change their messages (question 17). The two parsers share one tokenizer in `MawCore` only
      from pull request C, which changes the guest files anyway.
    - Recommendation: (b).
17. **Delivery.** Four pull requests, in this order, each on its own branch from the latest
    `main` after the previous one is merged:

    | Pull request | Branch | Content | Guest files | Added lines outside `Tests/` (estimate) |
    |---|---|---|---|---|
    | A, Settings | `phase/12-settings` | `~/.mawconfig`'s parser, messages, and `maw --status` lines; `memory`, `processors`, `diskSync`, `vmIdleTimeout` (what keeps a machine running, `SuspendingClock`), `daemonIdleTimeout`, `localhostForwarding`, the `interop` and `rosetta` defaults; `--set-rosetta`; the test daemon's settings file | Yes: `DistroMetadata` (`Sources/MawCore`) gains `rosetta`; draft | 1,000 |
    | B, The Mac share | `phase/12-mac-share` | `macShare` and `macShareFolders`; the switches' boundary (question 6); the security changes of the share | Yes if `mawpath` or `MacPath` (`Sources/MawAgentKit`, `Sources/MawCore`) change, or Part 1 shows that the guest must change: draft | 500 |
    | C, The guest's settings and the boot | `phase/12-guest-settings` | `/etc/maw.conf`'s settings; `BROWSER`; `dnsTunneling = false` (`maw.dns=off`); `swap` (`maw.swap`); the boot's order; the default user from the agent for the figures; `setClock` in the agent and once after each start | Yes: draft | 1,200 |
    | D, Sleep and wake | `phase/12-sleep-and-wake` | the daemon's sleep and wake handling, `setClock` after a wake, the simulated sleep for tests, the owner's sleep procedure, the VS Code documentation, and `docs/ROADMAP.md` | No | 500 |

    - Recommendation: this split. C carries every change of the guest's behavior except B's messages
      of `mawpath`; the plan of A states whether the guest uses `DistroMetadata`, and so whether the
      owner must install A's guest files. D then only uses C's request. A pull request that touches
      a Guest workflow path after all opens as a draft at that point.

## Part 1 (before the first plan): what the platform does

Before you write the plan of pull request A, measure on the owner's Mac what the plans depend
on, with a throwaway build in a scratchpad worktree on a detached HEAD, with no branch; nothing
of it is pushed, and the worktree is removed afterwards. Run it as temporary `.integration` tests
through `scripts/integration-test.sh --filter <suite>`, which installs the test daemon under its
own label, on a test distribution that the run installs from the cached image and removes
afterwards; never commit those tests. Part 1 uses the owner's installed guest files: its
throwaway build changes host code only, and whatever the guest must do for a measurement, guest
root does by hand in the test distribution only, with files under `/run` that the next start
discards. When Part 1 is reported, leave a build in `.build` that matches the owner's installed
guest files, run `./scripts/sign-dev.sh`, and say so in the report. If Part 1 produces a file
that the phase commits unchanged, keep it on a local, unpushed branch as phase 10's Part 1 did
(`prompts/10-rosetta.md`, "Part 1").

The throwaway test daemon never reads the owner's `~/.mawconfig`: it reads a settings file in the
run's own directory, through an option of its own. Part 1 installs nothing in the test
distribution and contacts no network beyond what the test distribution's boot does by itself.

Find out and report, with the commands and their output:

- **The limits.** `VZVirtualMachineConfiguration`'s minimum and maximum CPU count and memory size
  on the owner's Mac (`VMConfiguration.Limits.host`), and the Mac's CPU count and memory, for
  question 2.
- **Reading the settings.** The time to read and parse a `~/.mawconfig` that sets every setting
  of question 2, median and slowest of 20, in the daemon; and the cold start to a prompt with
  that file at its defaults against no file, median and slowest of 5, as development
  measurements.
- **The share.** For question 5, on test distributions:
  - `VZSharedDirectory(url:readOnly: true)`: what `findmnt` shows for `/mnt/mac`, and what a
    write, a `chmod`, a `touch`, a `mkdir`, and a `rm` return in the guest, as root and as the
    default user.
  - `VZMultipleDirectoryShare` of two folders under a temporary directory of the run's own
    (never the owner's folders): which names it accepts (a `/` inside a name, a name that begins
    with `.`, an empty name, a name of 255 bytes), what the guest sees at the mount point, the
    owner that `ls -ln` shows with patch 0001's `uid=` and `gid=` options
    (`docs/decisions/0021-mac-share.md`, decision 3), what happens to a folder that is missing at
    the start or removed while the machine runs, a symbolic link as a folder, and whether
    `VZVirtioFileSystemDeviceConfiguration.validateTag` and the cold start change.
  - Whether a share's configuration can change while the machine runs (expected: no; the
    setting applies at the next start).
- **The boot's order.** In five cold boots of a test distribution, from the journal's monotonic
  timestamps (`systemctl show -p ActiveEnterTimestampMonotonic,InactiveExitTimestampMonotonic`
  and `ExecMainExitTimestampMonotonic`): when the agent was ready, and when
  `systemd-tmpfiles-setup.service` and `systemd-binfmt.service` finished. Their difference, median
  and slowest, is what holding the first session would add (question 13); also the time when
  `multi-user.target` was reached, for comparison.
- **`BROWSER`.** For question 10, with temporary files written by guest root under `/run` as
  option (a) describes, after `systemctl daemon-reexec` and a new user manager: which of a
  system service, a user service, `runuser -l`, `su -l`, and a cron entry made by hand see
  `BROWSER`. Then remove the files.
- **A paused machine.** A test distribution's machine paused (`VZVirtualMachine.pause`) for 30
  seconds and resumed: how far the guest's `CLOCK_REALTIME` falls behind the Mac's, read through
  a session right after the resume; what `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME` show; whether the
  agent's channels (forwarding, DNS, interop) and an open session survive; what
  `systemd-timesyncd` does in the next 60 seconds (journal); and how long setting the clock with
  `date -s` as guest root takes. This is the simulation that the tests use (decision 2).
- **The owner's sleep procedure.** A procedure that the owner runs, given in full by the session:
  the throwaway test daemon logs `NSWorkspace`'s sleep and wake notifications and IOKit's power
  messages with their times; a temporary `.integration` suite starts a test distribution and
  records the guest's and the Mac's clocks, starts `mac /bin/sleep 600` and a request for a Mac
  program made just before the sleep, a paste request on the test daemon's own pasteboard, and
  an open forwarded connection, then waits, with a time limit measured with `SuspendingClock`
  (`docs/known-limitations.md`, phase 12b, "The integration tests' waits count time asleep"), for
  the owner to put the Mac to sleep from the Apple menu for at least two minutes and wake it. It
  reports: which notifications arrived and when; the guest clock's offset after the wake and
  for 60 seconds after; what the Mac program, the request, the paste, the connection, and the
  idle timers did; and whether a machine stopped. The suite never writes the general clipboard
  and opens nothing on the Mac.
- **Swap** (question 4 (b) only): with a file that guest root makes on the test distribution's
  root file system under `/var/tmp` (not under `/run`, a tmpfs, on which `swapon` refuses a swap
  file and which would not change the disk image's allocated size), the time of `fallocate`,
  `mkswap`, and `swapon --discard` for 1 GiB and 8 GiB, and the disk image's allocated size on the
  Mac before and after, and after `swapoff`. Guest root removes the file after `swapoff`, once the
  measurement is done.

Put the results in the plan and, in short, in the decision records of "Docs". If a result makes
one of the owner's decisions impossible or unsafe, stop and report before planning.

## Product requirements

- **`~/.mawconfig`** as questions 1 to 3 decide. The daemon reads it when question 3 says; the
  CLI never reads it. A setting applies to every distribution machine; the provisioning machine
  of an installation, an export, or an import keeps its own resources and `full` synchronization,
  has no share, and ignores every setting.
- **Settings that a build cannot apply yet.** From pull request A, the parser knows every key of
  question 1. A key that the build cannot apply yet, such as `macShare`, `macShareFolders`, `swap`,
  or `dnsTunneling` before the pull request that adds it, refuses machine starts with a message
  that names the setting when it is set to anything but its default, as question 3 refuses an
  invalid value, so that `macShare = off` is never ignored while the share stays read-write.
- **Error messages** name the file, the line, the key, what is wrong, and the fix, and follow
  `CLAUDE.md`: a typed error with a user-facing message and a suggested fix, never a raw Swift
  error. A machine start refused for an invalid setting says which setting and how to fix it,
  in `maw` and in the terminal app's tab.
- **`memory` and `processors`** set the distribution machine's resources, within
  `VMConfiguration.Limits.host`; a value outside question 2's limits is an error, never clamped
  in silence.
- **`swap`** as question 4 decides. Under question 4 (b), the swap file's path is in the
  distribution's root file system, which the distribution or an imported archive controls, and the
  initramfs handles it as root. It resolves the path inside the root without following links (an
  absolute link starts again at the root, `..` stops there), and uses the file only if it is a
  regular file owned by root, with mode 600 and a link count of 1: a hard link to a root-owned file
  such as `/etc/shadow` is a regular file owned by root, and `mkswap` would overwrite its contents.
  When the file does not exist, the initramfs creates it without following links and without
  replacing anything already at the path (`O_CREAT`, `O_EXCL`, and `O_NOFOLLOW`, or their
  equivalent in the tools that it uses). Anything else means no swap for that start, with a line on
  the console that names the reason.
- **`diskSync`**: `full` keeps `F_FULLFSYNC` for every flush; `fsync` uses
  `VMConfiguration.Disk.Synchronization.fsync`
  (`Sources/MawVirtualization/VMConfiguration.swift:14`). README.md states the risk in 0013's
  words: a flush that the guest made may be lost in a crash or a power loss of the Mac.
- **`vmIdleTimeout` and what keeps a machine running** as question 11 decides. The daemon logs
  why a machine stopped, as now.
- **`daemonIdleTimeout`**: replaces `DaemonTimeouts.daemonIdle`'s fixed 300 seconds; a running
  machine still keeps the daemon running.
- **`macShare` and `macShareFolders`** as questions 5 and 6 decide. `/mnt/mac` stays the mount
  point. With `off` or `readOnly`, the working directory's translation and `mawpath` say why a path
  is not available, and `maw --status` names the share's state.
- **`localhostForwarding = false`**: the daemon opens no forwarding channel, binds nothing on the
  Mac, and the distributions screen shows forwarding as off, not as empty.
- **`dnsTunneling = false`**: the daemon adds `maw.dns=off`; the initramfs then writes neither
  `/run/systemd/resolved.conf.d/99-maw-dns.conf` nor the runtime unit `maw-network-dns.service`
  (0024, "Decision", item 4), the agent does not answer on `169.254.77.53`, and the guest uses the
  NAT network's server, as before phase 08 (0024, "Context"). Kernel arguments are sent before
  the agent answers and its version is known, and older guest files ignore an argument that they
  do not know (0028, "Compatibility"), so the plan states how the daemon knows, before a start,
  whether the installed guest files apply `maw.dns=off` and `maw.swap`. A setting is never left
  unapplied in silence: `maw --status`, the `maw` command whose request started the machine, and
  the terminal app's tab say which setting is not applied and that the fix is to install the
  current guest files; whether such a start is refused is question 3.
- **`interop`**: the default for every distribution whose `distro.json` has no `interop` field
  (`DistroMetadata.interop`, `Sources/MawCore/DistroMetadata.swift:55`). A distribution's
  `--set-interop` still wins (question 7): `--set-interop true` and `--set-rosetta true` store an
  explicit `true`, not the absent field that `--set-interop true` stores now
  (`Sources/MawDaemonKit/DistributionStore.swift:163`; `docs/daemon.md`, `setInterop`, "absent
  when on"). A field that is absent in an existing `distro.json` reads as `~/.mawconfig`'s value,
  which is `true` unless the owner sets it otherwise.
- **`rosetta` and `--set-rosetta`** as question 8 decides. `maw --manage` takes one setting per
  call (`Sources/maw/Maw+Validation.swift:91-98`). `maw --import` takes `--set-rosetta false`, and
  `--set-interop false` and `--set-rosetta false` together. An older `distro.json` without the
  field reads as `~/.mawconfig`'s `rosetta`.
- **`/etc/maw.conf`** as question 9 decides. The guest controls the file, so every reader treats
  it as untrusted input: it is resolved inside the root (an absolute link starts again at the
  root, `..` stops there), only a regular file of at most 4 MiB is read, as `maw-agent
  mount-mac-share` reads it now (0021, decision 2), and an unknown key or an invalid value is a
  line on the console naming the file, the line, and the fix, and leaves that feature as the Mac
  set it.
- **The default user in the figures.** The agent reports the default user that it resolves from
  `/etc/maw.conf`, or `root` when none is valid, in its `sample` reply, which the daemon validates
  as a `UserName` before it uses it; an invalid or missing value shows `distro.json`'s, as now
  (`FigureSampler`, `Sources/MawDaemonKit/FigureSampler.swift:348`). The agent resolves it as it
  does for sessions (`SessionPlanner`, `Sources/MawAgentKit/SessionPlanner.swift:271`).
- **What the Mac learns of the guest's switches.** The agent's `info` reply reports which of
  `[interop] enabled`, `[interop] rosetta`, `[interop] browser`, and `[automount] enabled` turned a
  feature off, so that `maw --list --verbose` shows "off in `/etc/maw.conf`" beside the Mac's
  switch.
- **`BROWSER`** as question 10 decides.
- **Sleep and wake** as question 12 decides. After a wake, every running machine's clock is
  within the target under "Speed targets" of the Mac's. A Mac program, a clipboard or open
  request, a forwarded connection, and a session that were active across a sleep behave as the
  owner's sleep procedure in Part 1 found, or as the plan corrects;
  `docs/decisions/0026-clipboard-and-open.md`, decision 5, and
  `docs/decisions/0025-mac-commands.md`, "The security model", item 8, then state the measured
  behavior.
- **The boot's order** as question 13 decides.
- **VS Code Remote-SSH** as question 15 decides, in README.md, tried during the phase within
  decision 3.
- **Nothing else changes.** A user with no `~/.mawconfig` and an unchanged `/etc/maw.conf` sees
  the behavior of `main`, except where question 11 or 13 changes it.

## Speed targets

Measure through the test daemon on test distributions that the measurement installs from the
cached image and removes afterwards. Record the median and the slowest of 5 runs in the pull
request, with the date, the commit, and the load average, as development measurements. The owner
then runs the same measurements under the conditions of
`docs/decisions/0020-distribution-figures.md`, "Official measurements" (decision 4). Provide one
command for that run, `scripts/measure-settings.sh`, which runs the measurements through
`scripts/integration-test.sh` as `scripts/measure-rosetta.sh` does, and tag the measurements so
that the integration tests can run without them. If a target is missed, report the number,
where the time goes, and what would close the gap.

| Measurement | Pull request | Target |
|-------------|--------------|--------|
| Reading and parsing `~/.mawconfig` with every setting, in the daemon, per machine start | A | under 2 ms (proposed; the owner sets it after Part 1) |
| Cold start to a prompt with that file, against no file | A | adds under 10 ms to the median (proposed) |
| A warm `maw -- true`, with the file, against no file | A | adds nothing measurable: no session reads the file |
| Cold start to a prompt with `macShare` `readOnly` and `folders`, against `readWrite` | B | report |
| Cold start to a prompt with sessions held (question 13 (a)), against `main` | C | adds under 50 ms to the median (proposed; the owner sets it after Part 1) |
| A `/tmp` file written by the first session, and a Mach-O file run as the first command, after a cold start | C | kept, and runs, in 5 of 5 |
| The guest clock's offset from the Mac's after a simulated sleep of 30 s, read within 1 s of the resume | D | under 50 ms (proposed) |
| The time from the resume to the clock's correction | D | report |
| 1,000 files written and flushed one by one, `diskSync` `fsync` against `full` | A | report |

## Architecture

- **The settings.** A value type for `~/.mawconfig`'s settings, with a parser that returns the
  settings, the warnings, and the errors, each with its line, in the module that question 16
  chooses. The daemon reads the file through `MawPaths.globalConfigFile`; the test daemon reads a
  file that an option names. `scripts/integration-test.sh` registers the test daemon with `mawd
  install --label` (`scripts/integration-test.sh:388-390`), so the plan states how that option
  reaches it: `mawd install` accepts it only with a label other than maw's own, or a daemon under
  any other label never reads `~/.mawconfig`. Either way, no test reads or writes the owner's
  `~/.mawconfig`. The file is opened without blocking (a FIFO in its place is an error, not a
  hang) and read only if it is a regular file of at most 64 KiB.
- **The test daemon's options.** `mawd install` and `mawd serve` refuse both the settings file's
  option and `--allow-simulated-sleep` when the label is `dev.maw.mawd`, including when the label
  is left at its default, so that only a test daemon can have them. A unit test covers that
  refusal.
- **The machine's configuration.** `VirtualMachineHandle.distributionConfiguration`
  (`Sources/MawDaemonKit/VirtualMachineHandle.swift:246`) takes the settings in place of
  `VMConfiguration.distributionResources()`: resources, synchronization, the share, and the kernel
  arguments `maw.dns`, `maw.swap`, and those of Rosetta. A unit test covers each setting's effect
  on the configuration.
- **The idle timers.** `MachineRegistry` and `DaemonLifetime` take their timeouts from the settings
  and, under question 11 (e), `SuspendingClock`; the registry counts forwarded connections and Mac
  programs as question 11 decides.
- **Sleep and wake.** A monitor in `MawDaemonKit` behind a protocol, so that tests drive it
  without a sleep; it tells the registry, which sends `setClock` to each running machine after a
  wake. The simulated sleep for tests is a hidden option, `--allow-simulated-sleep`, without which
  the daemon refuses the test request that pauses a machine, resumes it, and then runs the
  daemon's wake handling as after a real wake. Like the settings file's option, it reaches the test
  daemon, which `scripts/integration-test.sh` registers with `mawd install --label`, in a way that
  the plan states, and only a test daemon can have it (see "The test daemon's options").
- **The daemon interface.** Each pull request that changes it increments `DaemonInterface.version`
  (11 on `main`, `Sources/MawXPC/DaemonInterface.swift:11`) and updates `docs/daemon.md`:
  - A: `maw --manage --set-rosetta`; `rosetta` in `maw --list --verbose`'s entries; `--import`'s
    `--set-rosetta false`; the settings' warnings and errors, and the running machines with older
    settings, in the status reply; the refusal of a start for an invalid setting.
  - B: the share's state and whether the switches hold, in the status reply and the list.
  - C: the default user from the guest in the snapshot; the guest's own switches in the list.
  - D: the test request of the simulated sleep, refused without `--allow-simulated-sleep`.
- **The guest protocol.** Pull request C increments `ProtocolVersion` (12 on `main`,
  `Sources/MawProtocol/ProtocolVersion.swift:8`) once and updates `docs/protocol.md`: the default
  user in `sample`; the guest's switches in `info`; the request `setClock`. New kernel arguments:
  `maw.dns=off` and `maw.swap=<MiB>`. The Rosetta switch adds none (question 8 (a)).
- **The guest files.** `Guest/initramfs/init` and `maw-agent`'s subcommands read `/etc/maw.conf`
  and the new kernel arguments; the agent handles `setClock`, reports the default user and its
  switches, and holds sessions under question 13 (a).
- **No new third-party dependency.** Approved ones only (`CLAUDE.md`).
- Each plan says which parts change the guest files, the guest protocol, and the daemon interface.

## Security

Write each pull request's decision record and `docs/security.md` changes before the code they
describe, and show both in its plan. Record in `docs/security.md`:

- **"Trust model"**: that `~/.mawconfig` and every `distro.json` are under the home directory, so
  that any distribution whose machine can write them through `/mnt/mac` changes the settings of
  every distribution at its next start, `macShare` included; when the switches hold (question 6);
  and that the sentence "it has no other files of the Mac" (`docs/security.md:17-18`) holds as
  `macShare` sets it. Pull requests A and B.
- **A new entry point, "Settings"**: `~/.mawconfig`, read by the daemon, as input that a guest
  with write access to the share can write: its limits (a regular file, 64 KiB, UTF-8, read
  without blocking), that an invalid value refuses machine starts rather than falling back to a
  default, and that a warning names lines but never echoes a value longer than the plan's limit
  into a log. `/etc/maw.conf`, read in the guest by the agent as root, as untrusted input with
  0021's limits; the daemon never reads it, and what reaches the daemon from it (the default user,
  the switches) is validated. Pull requests A and C.
- **"The share of the home directory"**: `readOnly`, `off`, and `folders`, what each protects,
  and that `[automount] enabled = false` is no boundary, because the device is still attached and
  guest root can mount it. Pull request B.
- **"Files on the Mac"**: `~/.mawconfig`, written only by the owner, never by maw; and swap's
  file, which holds guest memory pages on the distribution's disk (mode 600), and the checks
  under "Product requirements", `swap`, that keep a link or a hard link in its place from making
  `mkswap` overwrite another file or a device. Pull requests A and C.
- **The boot command** runs as guest root, gives the guest nothing new, and never runs on the
  provisioning machine. Pull request C.
- **`setClock`**: only the daemon sends it, on a connection that the daemon opens to the agent;
  the agent accepts no time from the guest, and the guest cannot set the Mac's clock. What a
  process that holds the agent's port during a restart can do with it (`docs/security.md`, "Known
  gaps", "The agent's port while the agent restarts"). Pull request C.
- **The simulated sleep**: a hidden option of the test daemon only. Pull request D.
- **ssh into a distribution**: a forwarded sshd port is reachable by every user of the Mac on
  `localhost` (0023), and `ProxyCommand` through `maw` opens no port. Pull request D.
- **"`localhost` forwarding"** and **"DNS through the Mac"**: that each can now be turned off.
  Pull requests A and C.

## Guest files

Pull request C changes the guest files (the initramfs, for `/etc/maw.conf`, `maw.dns`, `maw.swap`,
`BROWSER`, and the boot command's unit; the agent, for its subcommands, `setClock`, the default
user, its switches, and the boot's order). Pull request A changes a Guest workflow path
(`DistroMetadata`, question 17), and pull request B does if `mawpath` or `MacPath` change; each then
opens as a draft. A and B change more if question 16 (a) is chosen or Part 1 shows that the share
needs a guest change. Follow `README.md`, "After a change of
the guest protocol or the daemon interface", and the rules for the shared working tree in
`prompts/11c-distribution-figures.md`, "Installing the builds": open the pull request as a draft
as soon as Guest workflow paths have changed, so that the Guest workflow builds the guest files;
tell the owner before the first build that changes the guest protocol or the daemon interface;
and give the owner the exact procedure to install the branch's build, with
`scripts/fetch-guest.sh`, and to return to `main`. The owner installs the branch's build; never
run `scripts/fetch-guest.sh` or `mawd install` yourself. The kernel does not change, unless the
owner chooses question 4 (c); the procedure to install the branch's build then also confirms that
the new kernel runs.

## Tests

Follow decision record 0018 for the test groups. No test reads, writes, or creates the owner's
`~/.mawconfig`; no test puts the Mac to sleep (decision 2); no test writes the general clipboard or
opens anything on the Mac.

**Unit tests, run in CI:**
- The parser: every setting of question 2, at its limits and one beyond, with its units; `never`;
  booleans; comments; CRLF line endings; a key outside `[maw]`, an unknown key, and a key given
  twice; each error and warning with its line number and its message; a missing file, a file of
  64 KiB and one byte more, invalid UTF-8, and a FIFO in the file's place.
- The machine's configuration for each setting, the provisioning machine unchanged, and the order
  of precedence of question 7 in every combination of the default, `~/.mawconfig`, `distro.json`,
  and the hidden options.
- `--set-rosetta` and `--import` with `--set-rosetta false`, with and without `--set-interop
  false`; `--manage` with both settings refused with its message; an older `distro.json` without
  the field.
- The idle timers with a test clock: each case of question 11, `never`, and time asleep.
- The sleep monitor and `setClock` with a test clock: a wake sends one `setClock` to each running
  machine, and none to a stopped one.
- `/etc/maw.conf`'s settings: each key and value, an unknown key, an invalid value, a link out of
  the root, a file over 4 MiB, and the console lines.
- `mawd install` and `mawd serve` refuse the settings file's option and `--allow-simulated-sleep`
  with the label `dev.maw.mawd`, given or left at its default.
- A key of question 1 that the build cannot apply yet, set to its default and to another value.
- The swap file's checks (question 4 (b)): a link out of the root, a link to a device, a hard link
  to a root-owned file, a file of another owner or mode, and a file that does not exist, which is
  created without replacing anything at the path.
- The agent's `setClock` (the threshold, and a time that cannot be set), its default user in
  `sample`, and its switches in `info`.

**Integration tests** (`.integration`, through `scripts/integration-test.sh`), on test
distributions from the cached image, each with a settings file in the run's own directory:
- `memory` and `processors` as `/proc/meminfo` and `nproc` show them; `swap` in `/proc/swaps`.
- `macShare = readOnly`: a write under `/mnt/mac` fails; `off`: `/mnt/mac` is not mounted and
  `maw --status` says why; `folders`: only the named folders, under a temporary directory of the
  run's own.
- `localhostForwarding = false`: a guest listener is not reachable on the Mac's `localhost`;
  `dnsTunneling = false`: the guest's resolver names the NAT network's server and a lookup works.
- `interop = false` without a switch in `distro.json`: `mac /usr/bin/true` is refused; with
  `--set-interop true` it runs. The same for `rosetta` with the fixture of
  `Tests/Fixtures/rosetta`.
- `/etc/maw.conf` in the test distribution: `[boot] command` writes a file in `/run` at the next
  start; `[automount] enabled = false`; `[interop] enabled = false`; `[interop] rosetta = false`;
  `[interop] browser = false`; and an attempt to turn on what the Mac turned off, which stays off.
- The figures name the default user from `/etc/maw.conf` after it changes.
- An invalid setting refuses a start with its message, and the start succeeds after the fix.
- The test daemon is registered with `--machine-idle-timeout 3`
  (`scripts/integration-test.sh:78,389`), which wins over the settings file (question 7), so the
  tests of `vmIdleTimeout`, `never` included, run with a test daemon registered without it; the
  plan says how.
- Under question 11 (b) (what keeps a machine running), with `vmIdleTimeout` of a few seconds: an
  open forwarded connection and a running Mac program each keep the machine running, and it stops
  after they end.
- Under question 13 (a): after a cold start, a file that the first session writes in `/tmp` is
  still there 5 seconds later, and a Mach-O copy under the run's own directory runs as the first
  command.
- A simulated sleep (decision 2): the machine is paused for 30 seconds and resumed; its clock is
  then within the target of "Speed targets", and an open session and the channels still work.
- `mawd serve` without `--allow-simulated-sleep` refuses the simulated sleep.
- The measurements under "Speed targets", tagged as described there.

## Docs

- `docs/decisions/0029-settings.md` (pull requests A and B): the owner's decisions and answers,
  Part 1's results, the format, every setting with its default, limits, and when it takes
  effect, the errors, the order of precedence, the share's forms, and the switches' boundary.
- `docs/decisions/0030-guest-settings-and-lifecycle.md` (pull requests C and D): `/etc/maw.conf`,
  `BROWSER`, DNS off, swap, the boot's order, idle shutdown, sleep and wake, and `setClock`.
- `docs/decisions/0013-systemd-and-the-agent.md`: items 3, 5, 6, and 7 point to the new records
  where they no longer describe `main`. `0021`, `0023`, `0024`, `0025` (the owner's decision 2),
  `0026` (decisions 1 and 5), and `0028` (decisions 1 and 8): the statements that this phase makes
  false are updated or marked as superseded.
- `docs/daemon.md`: the settings, the idle rules, sleep and wake, the hidden options, and each
  interface change.
- `docs/protocol.md`: pull request C's changes.
- `docs/distributions.md`: the row of `/etc/maw.conf` (line 85) lists its settings, and the rows
  of `/etc/wsl.conf` (lines 532-538) say which settings maw applies from `/etc/maw.conf` instead.
- `docs/security.md`: as described under "Security".
- `README.md`: a section "Settings" with every setting of `~/.mawconfig` and `/etc/maw.conf`, an
  example file, the order of precedence, the switches' boundary, and VS Code Remote-SSH.
- `docs/known-limitations.md`: as "What happens to each known limitation" says, and whatever a
  pull request defers.
- `docs/ROADMAP.md`: 12 is marked done in the last pull request, and the paragraph below the table
  names the phase's pull requests.
- This file reaches `main` through its own pull request before the phase's first pull request,
  which does not add it again.

## Out of scope

- The terminal app editing `~/.mawconfig` (decision 5); the app may show what the daemon reports,
  as any client does.
- `SMAppService` and packaging (phase 13; decision 5).
- The soak tests of long runs and of sleep and wake, and the review of `docs/security.md` as a
  whole (phase 12b; decision 5).
- Any change of the kernel patches in `Guest/kernel/patches/`, and of the kernel's configuration
  except under question 4 (c).
- `.wslconfig` settings without a meaning in maw, such as `networkingMode`, `kernel`, and
  `kernelCommandLine`; they are warnings (question 3).
- Per-distribution values of the global settings, other than the switches of question 7.
- What question 14 moves to 12b.

## Acceptance criteria

For each pull request:

- The root package: `swift build -Xswiftc -warnings-as-errors`; `swift build --build-tests
  -Xswiftc -warnings-as-errors`, then `scripts/test-groups.sh all .build/test-results`;
  `swift format lint --strict --recursive Sources Tests Package.swift`.
- `App/MawTerminalKit` builds and its tests pass, as CI's "Terminal app" job runs them.
- After every build or test command, `./scripts/sign-dev.sh`, so that the installed daemon stays
  signed.
- CI, and the Guest workflow where the pull request changes Guest workflow paths, are green.
- `scripts/integration-test.sh` passes, and the pull request records its development
  measurements and the owner's official run under "Speed targets".
- `/code-review` and `/security-review` ran on the complete diff against `main`, and the pull
  request states what each found and what was done about it (`CLAUDE.md`, "Workflow").

The owner confirms, with the branch's build (and, for pull request C, its guest files) installed,
using the signed `maw` by its full path. The session gives every command, and writes nothing to
`~/.mawconfig` itself: the owner writes each file that a check needs.

- **A:** with a `~/.mawconfig` that sets `memory`, `processors`, and `diskSync = fsync`,
  `Ubuntu-24.04` after `maw --terminate` shows them; an invalid value refuses the start with its
  message; `maw --manage Ubuntu-24.04 --set-rosetta false` takes effect at the next start; and with
  no `~/.mawconfig`, everything is as on `main`.
- **B:** `macShare = readOnly`, then `off`, then `folders`, each after `maw --terminate`, behave as
  described, and `maw --status` says whether the switches hold.
- **C:** a `/etc/maw.conf` with `[boot] command`, `[automount] enabled = false`, and `[interop]
  enabled = false` takes effect at the next start; `BROWSER` as question 10 decides; `dnsTunneling
  = false` uses the NAT network's server; the figures name the default user from `/etc/maw.conf`.
- **D:** the owner's sleep procedure: with `Ubuntu-24.04` running, the Mac sleeps for at least ten
  minutes; after the wake, `maw -- date` agrees with the Mac's clock within the target, and the
  machine is still running (or stopped, as question 11 decides). VS Code Remote-SSH connects to the
  distribution as README.md describes, with the ssh server that the owner installed.
- After each check, the owner returns `~/.mawconfig`, `/etc/maw.conf`, and every switch (such as
  `--set-rosetta`) to what they were before the check, with commands that the session gives, so
  that `Ubuntu-24.04` ends unchanged.
- No macOS question appeared, or the owner reports what appeared.
- `Ubuntu-24.04` is otherwise unchanged.

## How to work

1. Run Part 1 and report its results with the questions above. Wait for the owner's answers.
2. For each pull request, in the order of question 17: create its branch from the latest `main`,
   present a short plan, and wait for approval. Each plan covers: the Part 1 results and answers
   it uses; the draft of its decision record and of `docs/security.md`'s changes; each setting and
   message; the interface and protocol changes; the guest files and the procedure to install and
   return; which known limitations it resolves or moves; and an estimate of the added lines
   outside `Tests/`.
3. Before the first test-daemon run of each pull request, record, in addition to the owner's
   baseline (`state.json`, each `distro.json`, and the `~/Library/Caches/maw` list), the SHA-256
   of `~/.mawconfig`, or that it does not exist, and check it after each run.
4. Ask the owner before installing an ssh server, or anything else, in a test distribution
   (decision 3).
5. Push each branch early, as a draft pull request where "Guest files" requires it; ask the owner
   to install its build and to run the checks above and the official measurements; finish as
   described in the Workflow section of `CLAUDE.md`. Wait for the owner to merge it before the
   next pull request's branch is created.
