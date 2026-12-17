# 0013: A distribution boots systemd as PID 1, with the agent supplied by the initramfs

- Status: Accepted
- Date: 2026-10-22
- Supersedes [0005](0005-init-supervises-the-agent.md) for distribution machines. busybox
  `init` stays PID 1 on the initramfs machine, which provisions distributions and serves
  `mawd debug-boot`.

## Context

A distribution's machine boots the maw kernel and initramfs with the distribution's disk
attached. Ubuntu expects systemd: its services, `systemctl`, `systemd-logind`, user managers,
and timers for security updates all depend on it, and current WSL releases run it as PID 1.

The guest agent (`maw-agent`) must run in every distribution, start as early as possible so
that a session does not wait for the whole boot, and never require changes inside an installed
distribution when maw updates it.

## Decision

1. **Boot sequence.** With `maw.root=/dev/vda` on the kernel command line, `/init`:
   1. sets the clock from `maw.clock=<seconds>` (the virtual machine has no real-time clock,
      and its clock would start in 1970, which breaks TLS and apt);
   2. runs `e2fsck -p` on the disk and mounts it at `/sysroot`, read-write. e2fsck runs in
      `maw-check-root`, which reports its exit status on the console and lets the
      distribution boot only with a status below 4 (docs/daemon.md, "A root file system that
      fails its check");
   3. mounts a tmpfs on `/sysroot/run`, copies the agent to `/run/maw/maw-agent`, and writes the
      runtime unit `/run/systemd/system/maw-agent.service`, enabled for `sysinit.target`;
   4. moves `/dev`, `/proc`, and `/sys` into the new root, and runs
      `switch_root /sysroot /sbin/init`.

   systemd keeps a `/run` that is already mounted and reads runtime units from
   `/run/systemd/system`, so the agent runs without being installed in the distribution, and is
   gone when the machine stops. Step 3 also writes the drop-in of item 7 there.
2. **The agent's unit** has `DefaultDependencies=no`, so that it starts as soon as systemd does
   and is not stopped before the final kill at power-off; `KillMode=process`, so that a
   restarted agent keeps its sessions; `Restart=always`; and its output goes to the journal and
   the console.
3. **Sessions do not wait for the boot**, except, since
   [0030](0030-guest-settings-and-lifecycle.md), for systemd-binfmt. The daemon opens sessions
   once the agent answers.
   Commands run at once; a login shell waits at most 2 seconds for the system bus, so that
   `pam_systemd` can register it (decision record 0015).
4. **Shutdown.** The agent sends PID 1 SIGRTMIN+4, which starts `poweroff.target`. systemd is
   built against glibc, whose SIGRTMIN is 34; the agent is linked against musl, whose SIGRTMIN
   is 35, so the signal number, 38, is spelled out (`InitSystem.powerOffSignal`).
5. **Resources**, by default: every CPU of the Mac and half of its memory, as WSL gives its
   virtual machine. Since phase 12, `processors` and `memory` in `~/.mawconfig` set them
   ([0029](0029-settings.md)). The configuration includes a memory balloon device, but nothing
   drives it yet, so memory that the guest has used is not returned to macOS until the machine
   stops; `docs/known-limitations.md` records the balloon's control under phase 12b.
6. **Disk.** Virtualization.framework chooses the caching mode (`.automatic`). The
   synchronization mode is `.full`: every flush from the guest issues `F_FULLFSYNC`, so that
   data the guest has flushed survives a crash or a power loss of the Mac. The measurements
   below record the cost and the choice. Since phase 12, `diskSync = fsync` in `~/.mawconfig`
   chooses `.fsync` instead ([0029](0029-settings.md)).
7. **`systemd-timesyncd` stops before `systemd-resolved`.** Next to the agent's unit, `/init`
   writes the runtime drop-in
   `/run/systemd/system/systemd-timesyncd.service.d/maw-order.conf`, with
   `After=systemd-resolved.service` in its `[Unit]` section. A failure to write it prints a
   warning on the console and does not stop the boot; nothing is written into the
   distribution's own files.

   Ubuntu 24.04's units do not order the two services, so systemd stops them at the same time.
   For about the first 5.5 seconds of a boot, `systemd-timesyncd` is usually resolving its
   time server, because the first DNS query that `systemd-resolved` sends after the DHCP lease
   is not answered and is retried only after 5 s. When a shutdown begins during that lookup
   and `systemd-resolved` exits before it answers, `systemd-timesyncd` exits about 5.0 s after
   its stop began. The guest then does not power off within the daemon's 5 s limit after the
   agent's acknowledgement (`VirtualMachineHandle.stopTimeout`), and the daemon falls back to
   Virtualization.framework's stop request. `maw --shutdown` and idle stops use this sequence,
   as does `maw --terminate`, which phase 06a adds. Ordered after `systemd-resolved`,
   `systemd-timesyncd` stops first, while `systemd-resolved` still runs, and its lookup fails
   at once. The ordering also makes `systemd-timesyncd` start after `systemd-resolved`, which
   is not on the agent's path. Why the first DNS query is not answered is not determined.

   Since pull request D of phase 12, `systemd-timesyncd` does not start at all: a second
   runtime drop-in leaves its start condition unmet, because the daemon sets the clock from the
   Mac's ([0030](0030-guest-settings-and-lifecycle.md), decision 19). The ordering stays, for a
   user who starts it.

   Since 2026-12-15, a distribution has 100 seconds to power off, not 5, and the stop request is
   used only when the agent cannot be asked ([0031](0031-stopping-a-busy-guest.md)).

## Measurements

Median of 5 runs, M1 Pro, 2026-10-22.

**Cold start** of `maw -e true`, machine stopped and daemon running: 593 ms (slowest 611 ms).
Breakdown of the median run, in the guest's uptime:

| Stage | Time |
|-------|------|
| Virtualization.framework creates and starts the machine, before the kernel runs | about 190 ms (the daemon's 483 ms to agent readiness, less the guest's 292 ms) |
| Kernel, until `/init` runs | 0.10 s |
| `/init`: clock, `e2fsck -p`, mount, agent unit, until `switch_root` | 0.12 s |
| systemd starts the agent's unit | 0.275 s |
| The agent is ready | 0.292 s |
| maw connects, opens the session, runs `true`, and exits | about 110 ms |

**Cold start to a prompt** (`maw`): 864.9 ms (slowest 1,039.8 ms). **Clean shutdown** through
the agent: 650 to 730 ms.

**Disk synchronization.** `apt-get install build-essential` from a local package cache, in a
fresh distribution, median of 3:

| Mode | Runs | Median |
|------|------|--------|
| `.full` | 19.59, 17.49, 17.58 s | 17.58 s |
| `.fsync` | 4.68, 4.20, 4.06 s | 4.20 s |

`.full` makes package installation about 4.2 times slower, because dpkg flushes after every
package. The owner decided to keep `.full` (2026-10-23): a flush the guest has made survives a
crash or a power loss of the Mac, which `.fsync` does not guarantee, and the integrity of the
user's data comes before speed. Phase 12 adds a `.mawconfig` setting with which a user can
choose `.fsync` for their machines and accept that risk.

**Discard.** Virtualization.framework has no setting for it. On macOS 27 the guest's virtio
block device accepts discard requests (`discard_max_bytes` is the disk's size, the granularity
512 bytes), and Ubuntu's `fstrim.timer`, enabled by default, trims weekly. Measured on a
distribution's disk image on the Mac:

| Step | Allocated on the Mac |
|------|----------------------|
| Before | 1.59 GB |
| After writing a 1 GiB file in the guest | 2.68 GB |
| After deleting it | 2.68 GB |
| After `fstrim /` | 1.61 GB |

The file system is mounted without the `discard` option, so deleting a file does not discard at
once; the weekly trim returns the space, and `sudo fstrim /` does so on demand. Whether macOS 14
advertises discard has not been verified on a Mac running macOS 14.

**Shutdown soon after a boot** (item 7). Test distributions, M1 Pro, macOS 27, 2026-11-08,
under `.full` synchronization. Each machine was stopped at once after systemd reported
`running`. A shutdown counts as slow when the guest did not power off within the daemon's 5 s
limit after the agent's acknowledgement, and the daemon fell back to the stop request.

Before the change, measured during phase 06a with `maw --terminate`, which uses the same stop
sequence, and with the drop-in written by hand at runtime:

| `systemd-timesyncd` drop-in | Slow shutdowns |
|-----------------------------|----------------|
| None (Ubuntu's units, two passes of 10) | 10 of 20 |
| `Before=systemd-resolved.service` | 13 of 20 |
| `After=systemd-resolved.service` | 0 of 20 |

Every slow shutdown spent 4.98 to 5.05 s between the start of `systemd-timesyncd`'s stop and
its exit; no fast one spent more than 0.07 s. With `After=`, every boot still had a lookup
pending at the stop, and `systemd-timesyncd` exited within 45 ms of its stop.

After the change, with the guest files that `/init` builds, 20 boots each, stopped with
`maw --shutdown`. systemd reported `running` 0.51 to 0.60 s after each boot began.

| Condition | Slow shutdowns | Shutdown, in the daemon's console note |
|-----------|----------------|----------------------------------------|
| The drop-in from `/init` | 0 of 20 | 570 to 713 ms, all through the agent |
| Control: the drop-in removed and `systemctl daemon-reload` run before each stop | 7 of 20 | slow: 5588 to 5654 ms; fast: 557 to 643 ms |

The control shows that these stops fall within the window in which the race occurs.

## Consequences

- The initramfs needs only the agent binary to serve every distribution; a guest update never
  modifies an installed distribution.
- `mkfs.ext4` runs with `assume_storage_prezeroed=1,nodiscard`: the sparse file already reads as
  zeros, so neither `mke2fs` nor the kernel's lazy initialization writes zeros, which would
  allocate them on the Mac. Formatting the 256 GiB disk takes 30 to 45 ms.
- An installed distribution uses 1.3 GB of the Mac's disk after installation (allocated blocks
  of the sparse image).
