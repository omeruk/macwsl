# The maw daemon

`mawd` owns every virtual machine. `maw` and the terminal app are its clients.
They talk to it over XPC. For a session, the daemon has the guest agent open a vsock
connection to it and hands that connection's descriptor to the client, which runs the guest
protocol (`docs/protocol.md`) itself, so terminal bytes never pass through the daemon.

The code is in `Sources/MawXPC` (the interface and the XPC wrapper), `Sources/MawDaemonKit`
(the daemon), `Sources/MawClient` (the client library), and `Sources/mawd/Serve.swift`.

## Machines

A **machine** is one virtual machine and its state, identified by a `MachineID`
(`Sources/MawCore/MachineID.swift`):

- `.distribution(DistroName)`: one per installed distribution, which boots its disk with
  systemd as PID 1 ([decision record 0013](decisions/0013-systemd-and-the-agent.md)).
- `.initramfs`: the guest kernel and initramfs with no disk, as `mawd debug-boot` boots them.
  `maw` no longer uses it; the installer provisions disks with a machine of the same kind that
  it owns itself (see "Installing distributions").

`maw -d <name>` names a distribution's machine; without `-d`, `maw` asks for the default
distribution, which the daemon resolves from `state.json`. With nothing installed, the request
fails with `noDistributionInstalled`, whose suggestion names `maw --install`.

The daemon matches a name against the installed distributions without regard to case, and
uses the stored spelling from then on, so that one disk never gets two machines
(`DistributionStore.installedDistribution(named:)`). The exact lookup comes first; on a
case-insensitive APFS volume it already finds `Ubuntu-24.04` for `ubuntu-24.04`. Only when it
finds nothing does the daemon read every installed distribution's metadata and compare the names
lowercased, which covers case-sensitive volumes. A session that names its distribution exactly
therefore reads only that distribution's metadata. `-d`, `--set-default`, and `--terminate`
resolve names this way; a name that matches no installed distribution, including one that is
only being installed, fails with `distributionNotInstalled`.

### Lifecycle

`MachineRegistry` (`Sources/MawDaemonKit/MachineRegistry.swift`) holds one slot per machine:

```
stopped ──openSession──▶ starting ──agent answers info──▶ running ──idle / shutdown──▶ stopping
   ▲                        │ start fails                    │ stops unexpectedly          │
   └────────────────────────┴────────────────────────────────┴─────────────────────────────┘
```

- **Start.** A machine starts on its first session. Starting includes waiting, up to 30
  seconds, for the guest agent to answer `info`. Requests that arrive during the start wait
  for the same start; a request that arrives while the machine stops waits for the stop and
  then starts it again. A machine never runs twice.
- **Idle stop.** A machine stops `vmIdleTimeout` after it last had a session, an open forwarded
  connection, or a running Mac program, clipboard, or open request (60 seconds by default,
  `DaemonTimeouts.machineIdle`; `never` keeps it running). Each machine takes the timeout from
  the settings it started with; the hidden `--machine-idle-timeout` wins. The handle counts
  what keeps it busy in a `MachineActivity`, which the registry holds as a lease. A new session
  or connection cancels the timer, which runs on `SuspendingClock`, so that time asleep does not
  count, and stands still from the Mac's `willSleep` until its wake (see "Sleep and wake").
  When the timer fires, the daemon asks the guest agent, with a limit of 500 ms, whether the
  distribution is busy with work of its own: a package operation, an unattended upgrade, or a
  program that asks systemd-logind not to be stopped. A busy guest, or one that does not answer,
  keeps running, `mawd.log` says `idle stop postponed (<n>)` with the reason, and the timer
  starts again. After 60 minutes without an answer the daemon presses the guest's power key; it
  never forces a busy or silent guest off because it is idle
  ([decision record 0031](decisions/0031-stopping-a-busy-guest.md)).
- **Unfinished packages.** 2 seconds after a distribution's start, the daemon asks its agent to run
  `dpkg --audit`. Packages that dpkg reports appear in `mawd.log` and as a warning in
  `maw --status`.
- **Settings.** A distribution machine's start reads the settings (see "Settings") and
  applies them: CPUs, memory, disk synchronization, the idle timeout, forwarding, and the
  `interop` and `rosetta` defaults. An error in the file refuses the start with
  `invalidSettings`; a warning is logged and given to the session that started the machine.
- **Clean stop.** Stopping uses `VirtualMachine.stop(within:)`, so the console log records
  `shutdown: clean after <n> ms via the guest agent`, or how it stopped otherwise. A
  distribution has 100 seconds to power off (`StopLimits.distribution`), the initramfs machine 10,
  before it is stopped by force; so has a machine whose agent did not answer at its start.
  Several distributions stop at the same time.
- **Terminate.** `maw --terminate <name>` stops one distribution's machine the same way (see
  "Terminating one distribution").
- **A busy guest.** Without `--force`, `maw --terminate` and `maw --shutdown` stop nothing while
  a guest that they would stop is busy or cannot say (see "Refusing to stop a busy guest").
- **Failure.** A machine that fails to start reports the error to every waiting request and
  stays stopped. A machine that stops on its own, or with an error, is marked stopped, its
  sessions end with the reason, and the next session starts it again. A guest that powers off
  before its agent answers fails the start with `vmFailed`, "the guest powered off before its
  agent answered", unless the initramfs reported a failed root file system check (below).
- **Settings.** A distribution's machine gets every CPU of the Mac and half of its memory, its
  disk with full synchronization, a NAT network device with the MAC address in its
  `distro.json`, and a virtiofs device that shares the owner's home directory, read-write,
  under the tag `maw-mac`. Its kernel command line carries `maw.root=/dev/vda`,
  `maw.clock=<seconds>`, and `maw.share=maw-mac`, with which the initramfs mounts the share at
  `/mnt/mac` ([decision record 0021](decisions/0021-mac-share.md)), and
  `maw.home=<home directory>`, percent-encoded, from which `mawpath` translates paths; a home
  directory longer than 1,024 bytes once encoded is left out
  ([decision record 0022](decisions/0022-working-directory-and-logind.md)). `macShare` in
  `~/.mawconfig` changes the device: read-only, only the folders of `macShareFolders` (a
  `VZMultipleDirectoryShare`), or none, without `maw.share` and `maw.home`; every value but
  `readWrite` adds `maw.share.mode=<value>`, with which the initramfs mounts the share
  read-only and `mawpath` says why a path is not available
  ([decision record 0029](decisions/0029-settings.md), decision 10). A test daemon shares the
  directory of its hidden `--mac-share-home` option instead of the home directory, and
  `mawd install` and `mawd serve` refuse that option for `dev.maw.mawd`. The provisioning
  machine of an installation, an export, or an import never gets the share or `maw.home`.
- **The share at the start.** The agent's `info` reply, which the daemon awaits at every start,
  reports whether `/mnt/mac` is mounted. The daemon keeps that for the machine's run and logs
  `<machine>: /mnt/mac is mounted`, or `<machine>: /mnt/mac is not mounted; its console log says
  why`; the console log has the initramfs's reason.
  The initramfs machine keeps the defaults of phase 03: the smaller of 4 and the number of host
  CPUs, and 2 GiB of memory.
- **The dial-back listeners.** When a machine reaches the running state, the daemon sets a
  `VZVirtioSocketListener` on its vsock port 19800 (`AgentProtocol.dialBackPort`) for sessions,
  one on port 19801 (`AgentProtocol.forwardingPort`) for forwarded connections, and one on port
  19802 (`AgentProtocol.interopStreamPort`) for the streams of Mac programs, each with a
  `DialBackGate` of its own. When the machine stops, it removes them and ends every wait. The
  listeners exist only inside the daemon's process; only the machine's guest can reach them
  (docs/security.md).

### `localhost` forwarding

Each running distribution's machine has a `PortForwarder`
(`Sources/MawDaemonKit/PortForwarder.swift`), which makes the TCP ports on which the guest
listens reachable on the Mac's `127.0.0.1` and `::1`
([decision record 0023](decisions/0023-localhost-forwarding.md)). A machine started with
`localhostForwarding = false` has none: it binds nothing on the Mac, and its figures report
forwarding as off.

- **Start and end.** The machine's handle creates it once the agent has answered `info`, and
  ends it before the machine stops, however it stops: `maw --terminate`, `maw --shutdown`, an
  idle stop, a forced stop, or a guest that powers off. Ending it closes its listening sockets,
  so that the ports are free on the Mac at once, releases its ports, and resets every forwarded
  connection. The initramfs machine and the provisioning machines forward nothing.
- **The channel.** It opens the machine's forwarding channel through the dial-back, on a task of
  its own, off the path of every session (docs/protocol.md, "Forwarding"), and opens it again 1
  second after it ends while the machine runs. A thread of its own (`ChannelLink`, which the
  DNS channel uses too) reads the channel at all times and writes what the forwarder queues.
- **Ports.** When the guest reports a port that it did not report before, the forwarder decides
  once:

  | Situation | Outcome | Reason in the snapshot |
  |---|---|---|
  | The distribution already forwards 128 ports | Not forwarded | `limit` |
  | The port is below 1024 | Not bound | `privilegedOnMac` |
  | Another running distribution forwards it | Not bound | `forwardedForAnotherDistribution` |
  | `127.0.0.1` or `::1` is in use on the Mac (`EADDRINUSE`, and the probe is not refused) | Bound on neither | `inUseOnMac` |
  | Another bind error | Bound on neither; `mawd.log` names the address and the errno | `bindFailed` |
  | Otherwise | Bound on `127.0.0.1` and on `::1` (`IPV6_V6ONLY`) | forwarded |

  Each address is bound without `SO_REUSEADDR` first; `SO_REUSEPORT` is never set
  (`maw_tcp_listen_loopback`). When the bind fails with `EADDRINUSE`, the forwarder connects
  once to the same address, for at most 500 ms, and closes the connection without sending
  anything (`maw_tcp_probe_loopback`): only `ECONNREFUSED`, a port held by connections in
  TIME_WAIT that an earlier forward left, leads to a second bind with `SO_REUSEADDR`
  (decision record 0023). So a server restarted in the distribution is forwarded again at
  once.
  A port that was not forwarded is tried again only when the guest reports it anew, after its
  listener went away, or after a restart of the machine; there is no periodic retry, which
  could take a port while a Mac program restarts on it. A port that the guest stops listening
  on is released at its next report, within about 250 ms. `ForwardedPortRegistry` holds the
  ports of every distribution, so that the first to forward a port keeps it.
- **Connections.** One thread per machine (`LoopbackAcceptor`) polls every listening socket.
  For each accepted connection, the forwarder registers a nonce with the machine's second
  `DialBackGate` (vsock port 19801), sends `connect`, and, when the agent's connection with that
  nonce arrives, relays the two with `ByteRelay`: two threads, 128 KiB per direction, the
  agent's connection carried as a framed byte stream (docs/protocol.md, "Framed byte
  streams"), the end of a stream carried as a half-close of the Mac's connection, and an
  error or a stream that ends early carried as a reset. The forwarder closes the agent's
  connection once both ends have passed; the agent never closes it first. Both sockets are
  nonblocking, and a direction waits in `poll(2)` for at most one second before it tries
  again, because a thread blocked in `read(2)` on macOS can miss its socket's wakeup
  (`docs/decisions/0023-localhost-forwarding.md`). A `connectFailed`, a
  nonce that does not arrive within 5 seconds, or a stopped forwarder resets the Mac's
  connection. At most 256 connections per distribution are open or waiting; beyond them, the
  Mac's connection is accepted and reset at once.
- **The log.** `mawd.log` records each port forwarded, not forwarded with its reason, and no
  longer forwarded, at most 20 lines per machine per 10 seconds, and the count of the rest. It
  never records a `connectFailed` reason, which comes from the guest.
- **The snapshot.** `forwarding` in each running distribution's figures (see "Watching the
  distributions"). A change publishes a snapshot at once.

### DNS through the Mac

Each running distribution's machine has a `DNSRelay` (`Sources/MawDaemonKit/DNSRelay.swift`),
which answers the guest's DNS queries with the Mac's system resolver
([decision record 0024](decisions/0024-dns-through-the-mac.md)).

- **Start and end.** The machine's handle creates it once the agent has answered `info`, before
  the forwarder, and ends it before the machine stops, however it stops. The initramfs machine
  and the provisioning machines have none.
- **The channel.** It opens the machine's DNS channel through the dial-back, on a task of its
  own (docs/protocol.md, "DNS"), and opens it again 1 second after it ends while the machine
  runs. A `ChannelLink` thread reads it at all times.
- **The DNS client.** `DNSAnswerer` answers each query through `SystemDNSResolving`, a protocol
  that unit tests implement without the network. The daemon's `MacDNSResolver` implements it
  with `DNSServiceQueryRecord`, a connection to mDNSResponder per lookup, with the flags
  `ReturnIntermediates` and `Timeout`, on a dispatch queue that `dns_sd.h` requires, and a
  deadline of 3.5 s per lookup; it reads the Mac's search domains from SystemConfiguration
  (`State:/Network/Global/DNS`). When mDNSResponder restarts, the lookups in flight fail and
  the next ones connect again.
- **Answers.** A query is checked again (`DNSQuery`, `DNSQueryPolicy`). When the Mac has no
  record of the requested type, the end of the CNAME chain is looked up for the existence
  probes, A, AAAA, TXT, MX, SRV, NS, and SOA, and only when none has a record is the answer
  NXDOMAIN. A single-label A or AAAA name is tried with the Mac's search domains first.
- **Limits.** 128 queries in flight and 500 queries per second, in bursts of 1,000, per
  distribution, then REFUSED; 256 lookups of the Mac's resolver per distribution, the probes
  included; 4 seconds to an answer, then SERVFAIL; a response larger than 65,535 bytes is
  SERVFAIL.
- **The log.** Every 60 seconds in which the machine's queries were answered, and when it
  stops, one line in `mawd.log` and in the machine's console log counts the answers by kind,
  such as `Ubuntu-24.04: dns: answered 42 queries in 60 s: 30 with records, 8 NODATA,
  3 NXDOMAIN, 1 SERVFAIL, 0 refused, not supported, or malformed`. Names are never logged.
  Both logs record when the channel ends and why.

### Mac programs from Linux

Each running distribution's machine has a `MacProgramHost`
(`Sources/MawDaemonKit/MacProgramHost.swift`), which starts the Mac programs that its guest asks
for ([decision record 0025](decisions/0025-mac-commands.md), docs/protocol.md, "Interop";
their security in docs/security.md, "Mac programs from Linux").

- **Start and end.** The machine's handle creates it once the agent has answered `info`, after
  the DNS relay and the forwarder, and ends it before the machine stops, however it stops. The
  initramfs machine and the provisioning machines have none (`VirtualMachineHandle.interop`).
- **The channel.** It opens the interop channel through the dial-back, on a task of its own, and
  opens it again 1 second after it ends while the machine runs. A channel that ends within
  10 seconds of its start, as one that the agent refuses does, is opened again ever more slowly,
  doubling up to 1 minute, and an ending is logged once, with a count when another follows. When
  the channel ends, every Mac program of the machine ends.
- **A request.** `InteropPolicy` decides from the switch, which the host reads from
  `distro.json` for every request, the machine's state, and the limits of decision record 0025.
  The host registers one nonce per stream with the 19802 gate, and once every connection has
  arrived it makes the program's pipes or pseudo-terminal, starts it
  (`MacProgramProcess`: `posix_spawn` in pipe mode, `maw_spawn` in terminal mode, with a
  monitor that leads the session, on a thread of its own), records both with the guard, and
  relays each stream with `ByteRelay` (`host` role); a program that the guard cannot record is
  killed and refused. A request that read the switch just before it was turned off is refused,
  and so is an accepted one whose connections have not all arrived by then, because its client
  still waits for an answer. The host reports the exit once the program's output has ended, that
  is once each output stream's `streamEnd` is written, or 250 ms after the exit. A stop is
  reported as `macStopped`; in terminal mode the monitor, which never stops itself, tells it
  through a pipe of its own.
- **The end.** SIGHUP to what remains of the program's process group and, while the program runs,
  to the job in its terminal's foreground; SIGKILL 2 seconds later to each that has not ended; then
  the daemon's child is reaped. Without a terminal, that is the program, a zombie until then, so
  that its group's ID cannot be reused; in terminal mode it is the monitor, which has reaped the
  program at once. Then the host ends the output streams: the relay of a pipe delivers what the
  pipe holds at that moment, as the guest reads it, and sends its `streamEnd`, although a
  descendant in a process group of its own may still hold the pipe; with nothing to deliver, that
  takes at most a second. The output of a terminal has ended with the monitor. The same happens
  when the switch is turned off. When the guest process ends (`macEnd`), the machine stops, or the
  switch is turned off while the program is being started, the program ends in the same way, but
  its streams are reset at once. The host forgets a program only once it has been reaped and its
  exit has been reported, whichever comes last, and lives on until then after the machine's stop. A
  forgotten program still counts toward the limit of 64 until its streams have ended, as when its
  client does not read them: their relays keep threads, descriptors, or a terminal. It does not
  keep the machine running. While a program runs, the relay of its pipe ends within a second once
  the client in Linux has gone. In terminal mode, the terminal hangs up when its relay ends, as
  when the connection to the guest is lost, and the relay is reset if a program that the switch
  ended has not ended after the grace and 250 ms more (decision record 0025).
- **The guard.** Before the first Mac program of its run, the daemon starts
  `mawd guard-mac-programs` (`MacProgramGuard`), the same executable, in a session of its own,
  with a pipe from the daemon as its standard input and `/dev/null` as its standard output and
  error, and no other descriptor of the daemon's. The daemon writes the process ID and the start
  time of each program, and in terminal mode of its monitor, to the pipe as they start, and the ID
  again once they have been reaped, and the same for each process of a shell's job while the host
  waits for that job to end. When the pipe ends, because the daemon exited in any way, a
  crash included, the guard sends SIGHUP to the process group of each whose start time still
  matches, SIGKILL 2 seconds later, and exits. The SIGKILL ends a monitor that another process has
  stopped, or whose program the guard may not signal, as one that runs as root through `sudo`: at
  the monitor's end, macOS sends SIGHUP to the terminal's foreground group. The guard ignores
  SIGTERM, SIGINT, and SIGHUP; the daemon starts it again if it ends while the daemon runs.
- **The log.** One line per Mac program in `mawd.log`, such as
  `Ubuntu-24.04: mac: sw_vers uid 1000 pid 4211 ran 27 ms, exit 0`, and one per refusal with its
  code, at most 20 per distribution per 10 seconds, then the count, which is also logged when the
  window ends and when the machine stops (decision record 0025, decision 14). A program's line is
  written when its exit is reported, also after its machine has stopped. A program that has not
  ended when the daemon itself exits gets none; the guard ends it.
- **The clipboard and open.** The host carries out `pbcopy`, `pbpaste`, and `xdg-open` itself,
  with no Mac process ([decision record 0026](decisions/0026-clipboard-and-open.md)), through
  `MacServices`, which the daemon creates once and shares with every machine: the clipboard
  (`PasteboardClipboard`, `NSPasteboard` on the main actor), the opener (`WorkspaceOpener`,
  `NSWorkspace`), and the owner's session (`MacSession`, fed by `ScreenLockMonitor`, whose
  observers the daemon registers on its main thread, and a `CGSessionCopyCurrentDictionary`
  reading per request). Such a request passes `InteropPolicy` and the session check, then runs
  on a task of its own, so that the channel goes on: a paste reads the clipboard before it
  accepts, a copy reads its one stream through a socket pair and a `ByteRelay` to its end, at
  most 16 MiB, and an open checks its target (`OpenTarget`, `OpenFileCheck`) and answers once the
  opener returns, or after 10 seconds (`MacServices.openTimeout`). Each looks at the session again
  right before its turn: a paste and a copy once the main thread is free, an open after the check
  of its target. When the switch is turned off, each request in progress is refused with
  `switchedOff` and its stream ends; it then neither reads nor writes the clipboard, opens
  nothing, and sends no more text, but a copy that the clipboard has already, or an item that
  Launch Services has already, still reports its own outcome. The log has one line per request,
  written when it ends, such as `Ubuntu-24.04: clipboard: copy uid 1000 ran 3 ms, done`, within
  the same window.

### Rosetta

Every distribution's machine whose Mac has Rosetta gets Apple's Rosetta through
`VZLinuxRosettaDirectoryShare` ([decision record 0028](decisions/0028-rosetta.md); its security
in docs/security.md, "Rosetta").

- **At each start.** The machine factory (`VirtualMachineHandle.factory`) asks
  `RosettaPlatform.availability()` (`Sources/MawVirtualization/RosettaPlatform.swift`), never a
  cached answer. With `installed`, the machine gets a virtiofs device with the tag `maw-rosetta`
  and the kernel arguments `maw.rosetta=maw-rosetta maw.distro=<name>`; otherwise no device and
  `maw.rosetta-missing=<reason> maw.distro=<name>`, the reason `not-installed-command` (macOS 14
  to 26), `not-installed` (macOS 27 and later), or `not-supported`. The initramfs machine and the
  provisioning machines never get either.
- **A start that fails with the share.** `RosettaFallbackHandle`
  (`Sources/MawDaemonKit/RosettaMachine.swift`) starts the machine once more without the share,
  with `maw.rosetta-missing=share-failed`, when Virtualization.framework cannot configure or
  start it with the share (`invalidVMConfiguration` or `vmStartFailed`). Any other error, such
  as a failed check of the disk or an agent that does not answer in time, fails the start at
  once, unchanged. Only if the second start succeeds does `RosettaFailures` record the
  distribution, until its next start; if it fails too, the start fails with both errors, or
  with the one error if both are the same. Each step has a line in the log.
- **Status.** Each `status` reply carries `RosettaStatus`: `availability`, asked for that reply;
  whether Intel binary translation is part of macOS; and the distributions in `RosettaFailures`
  that are still installed. A daemon started with `--without-rosetta` sends none.

### Refusing to stop a busy guest

`terminate(name, force:)` and `shutdown(force:)` carry `force`
([0031](decisions/0031-stopping-a-busy-guest.md), decision 10). Without it, the daemon, in the
same request:

1. waits for the starts in progress when the request arrives, and asks nothing meanwhile; it logs
   `<machine>: its start is awaited before it is asked whether it is busy` for each;
2. sends `stopReadiness` to every running machine that the request names at once, each with 500
   ms: for `terminate` the named distribution, for `shutdown` every machine;
3. stops them as `terminate` and `shutdown` always did, as soon as the last answer is "not busy".

If one is busy, or its agent answered with an error or not within the 500 ms, nothing is stopped,
`mawd.log` notes `stop refused: <name>: <reason>`, and the reply is `failure(stopRefused)`. It
names each such distribution in the order of the names, with the reason, for example `a package
operation is running (/var/lib/dpkg/lock-frontend is locked)` or `maw could not tell whether it
is busy: ...`, and suggests `--force` with its risk. With `force`, nothing is asked. A machine
whose start began after step 1 is not asked if it is still starting at step 2: the stop waits for
its start and stops it. Decision 10 of the record states what the order does not guarantee.

### Terminating one distribution

`maw --terminate <name>` sends `terminate(name)`; launchd starts the daemon if it is not
running. The daemon resolves the name (see "Machines"), logs the request with the client's
process ID, and calls `MachineRegistry.terminate(_:reason:)` for that distribution's machine
with the reason `maw --terminate was run`. By the machine's state:

| State | What happens | `wasRunning` |
|-------|--------------|--------------|
| Stopped | Nothing; no machine starts. | false |
| Stopping | The request waits for that stop. | false |
| Starting | The request waits for the start to finish, and then continues as for Running. If the start fails, the machine is stopped already. | true, or false after a failed start |
| Running | The idle timer is cancelled, every lease ends and its client receives `sessionEnded` with the reason, and the machine stops as on `shutdown`: a clean shutdown through the guest agent, or through the guest's power key if the agent cannot be asked, and a forced stop after 100 seconds (`VirtualMachine.stop(within:)`). | true |

Before that, without `--force`, the daemon asks the machine whether it may be stopped, and a busy
one is not stopped (see "Refusing to stop a busy guest").

The daemon replies `terminated` once the machine has stopped, and `maw` prints nothing, or after
5 seconds, on standard error, that it waits. Other
machines are not affected. A session on the terminated distribution ends with `machineStopped`
naming the reason, after its terminal is restored; the next session starts the machine again,
as after an idle stop.

- **Why a start is not cancelled.** `VirtualMachine.forceStop` does nothing while a machine
  starts (CR-8, [docs/known-limitations.md](known-limitations.md), phase 12b). Waiting costs the
  rest of the boot: about 0.4 s normally, and up to 30 s if the agent never answers.
- **A request during the stop** waits for it and then starts the machine again, as under
  "Lifecycle".
- **A session that waits for the same start.** When the start finishes, the waiting session
  and the terminate request resume in the registry in an order that is not defined. If the
  session resumes first, it takes a lease and then ends with `machineStopped` naming
  `maw --terminate`. If the terminate request resumes first, the session finds the machine
  stopping, waits, and starts a new machine. Either outcome is correct; no test depends on
  which occurs.
- **Installations.** A distribution that is being installed has nothing in `distros/` under its
  name until the installer registers it, so `--terminate` of that name fails with
  `distributionNotInstalled` and does not affect the installation. Once it is registered, it is
  installed: a `--terminate` during the installer's first boot (the `start` step) waits for
  that boot and then stops the machine, and the installation still reports success.

### A root file system that fails its check

Before it mounts a distribution's disk, the initramfs runs `Guest/initramfs/maw-check-root`,
which runs `e2fsck -p` and prints e2fsck's exit status on the console in a line of its own:

```
maw-initramfs: root-check e2fsck-status=<status>
```

A line that explains the status follows it, and e2fsck's own messages precede it; all of them
are in the machine's console log. The distribution boots with a status below 4, and otherwise
the initramfs powers the machine off without mounting the disk:

| Status | e2fsck(8) | Outcome |
|--------|-----------|---------|
| 0 | no errors | boots |
| 1 to 3 | errors corrected (2: reboot requested, which a file system that is not mounted does not need) | boots; the console log records the status |
| 4 to 7 | errors left uncorrected | `rootFileSystemCheckFailed` |
| 8 to 15 | operational error, which includes a disk that cannot be opened and a superblock that cannot be read | `rootFileSystemCheckFailed` |
| 16 and more | usage error (16), cancelled (32), library error (128), or a shell's status for a program that could not run or was killed | `rootFileSystemCheckFailed` |

`VirtualMachineHandle` follows a distribution machine's console from its start until the line
`maw-initramfs: starting systemd`, and keeps the last marker before it
(`RootFileSystemCheckScanner`). Only the exact marker line is read, never e2fsck's free-form
output. If the guest powers off before its agent answers, the daemon waits until the console
has passed on every line, and fails the start with `rootFileSystemCheckFailed` if the marker's
status did not allow the boot. Without a marker, as with guest files from before it, or after a
status that allowed the boot, the error is `vmFailed` as before. The marker only selects the
error; the daemon takes no action on it.

The error names the distribution and the path of its console log, and says what the status
establishes: errors that e2fsck left uncorrected for 4 to 7, and for 8 and more only that the
check could not be completed, which is not proof that the disk is damaged. Its suggestion says
that the disk image is kept where it is and that nothing but `e2fsck -p` has written to it,
that it should be copied to a safe place before any repair by hand, and that maw has no repair
command yet. maw never deletes, reformats, or writes to the disk image on this path.

### Opening a session

Every session, whether `maw`'s, the installer's, or `mawd debug-boot`'s, runs on a connection
that the guest agent dials ([decision record 0017](decisions/0017-dial-back-for-sessions.md)):

1. The daemon opens a connection to the agent (port 19799).
2. Once that connection exists, it registers a new 32-byte nonce with the machine's
   `DialBackGate`, so that the time the connect takes does not count against the nonce. The
   nonce is valid for 5 seconds from then; at most 64 sessions of a machine wait at once. The
   daemon then sends its version and `dialBack` with the nonce, and checks the agent's version
   before it reads the reply.
3. The agent binds a source port below 1024, connects to port 19800 within 2 seconds, sends
   the nonce first, replies `dialedBack`, and closes the request connection.
4. The listener admits the connection, reads exactly its 37-byte nonce frame within 2 seconds,
   and gives the connection to the session whose nonce it carries. Connections from a source
   port of 1024 or above, connections while no session waits, connections beyond the waiting
   sessions plus 4 that have not sent their nonce, and connections with any other nonce are
   refused or closed; the console log records each refusal, at most 5 in 10 seconds.
5. The daemon hands the connection's descriptor, positioned after the nonce frame, to the
   client in `sessionOpened`.

The connections that the daemon opens itself carry only `info`, `shutdown`, and `dialBack`,
whose replies it reads in full at once. A session's output on such a connection could stop the
machine's vsock device while the client did not read it (docs/protocol.md, "Flow control and
ordering").

A dial-back can fail in three ways, each with its own error:

| Error | Situation | Suggested fix |
|-------|-----------|---------------|
| `sessionDialBackFailed` | The agent replied `dialBackFailed`: no source port below 1024 was free, binding one failed, or its connection was refused or did not complete within 2 seconds. The message gives the agent's reason. | Run the command again. If it fails again, restart the virtual machines with `maw --shutdown`; the console log in `~/Library/Logs/maw` has the agent's warning. |
| `sessionDialBackMissing` | The agent replied `dialedBack`, but no connection with the session's nonce arrived within the nonce's 5 seconds. | Run the command again. If it fails again, restart the virtual machines with `maw --shutdown`; the virtual machine's console log in `~/Library/Logs/maw` lists the connections that were refused. |
| `sessionDialBackBusy` | 64 sessions of the machine were already waiting for their connections. | Wait for other sessions to start, then run the command again. |

### Sleep and wake

`SleepCoordinator` (`Sources/MawDaemonKit/SleepCoordinator.swift`) handles the Mac's sleep and
keeps the guests' clocks to the Mac's
([decision record 0030](decisions/0030-guest-settings-and-lifecycle.md), decisions 13 to 17
and 19):

- **How the daemon learns of a sleep.** It observes NSWorkspace's `willSleepNotification` and
  `didWakeNotification` on the main thread (`PowerNotificationMonitor`). Every 2 seconds, on
  `ContinuousClock`, it also checks how much more `ContinuousClock` has advanced than
  `SuspendingClock` since the last check (`ClockGapDetector`). The two clocks differ only by time
  asleep, so a gap above 25 ms (`AgentProtocol.clockThreshold`) counts as a sleep. A dark wake,
  in which the Mac runs for a few seconds without waking the display, brings no notification;
  only the gap shows it.
- **The idle timers.** The machines' and the daemon's idle timers run on a `PausableClock` over
  `SuspendingClock`. At `willSleep` that clock stops: each timer keeps the time it had left, and
  a timer that would start meanwhile starts when the clock goes on. It goes on at `didWake`. If
  `didWake` does not arrive, it goes on at the screen's unlock notification, or after five
  minutes awake without a clock gap (`SleepCoordinator.wakeFallback`, on `SuspendingClock`),
  whichever comes first; each gap starts the five minutes again.
- **The clocks.** After `didWake` and after each gap, the daemon sends `setClock` to every
  running machine at once (docs/protocol.md), and the agent sets the guest's clock when it is
  more than 25 ms off. A machine may get two requests for one wake; the second finds its clock
  set and leaves it. A machine that is starting sets its clock at the end of its start, as after
  every start.
- **The periodic check.** The Mac's clock is the guests' only time authority: systemd-timesyncd
  does not start in a guest (docs/distributions.md, "Booting"). Every 30 seconds awake
  (`SleepCoordinator.clockCheckInterval`), the daemon sends `setClock` to every running machine,
  and at once when Foundation posts `NSSystemClockDidChange`, as when macOS steps its clock. The
  wait runs on `SuspendingClock` with a tolerance of 1 second and holds no power assertion, so it
  neither keeps the Mac awake nor wakes it; from `willSleep` until the wake it checks nothing.
  The check is no activity: it opens no session and holds no lease, so a machine's idle timer
  neither starts again nor waits for it. It skips machines that are starting or stopping and a
  machine in a simulated sleep, and starts no machine. The agent clears the kernel's frequency
  correction after each set, so that the clock does not drift from what an NTP client left.
- **Before a sleep** nothing else happens: the machines keep running. Sessions, Mac programs,
  forwarded connections, and DNS went on across the sleeps that phase 12 measured.
- **The log.** `mawd.log` records `the Mac is going to sleep`, `the idle timers stop: <reason>`,
  `the Mac woke`, `the Mac slept for <n> ms (clock gap)`, `the idle timers go on: <reason>`
  (the wake, the unlock, or the five minutes), and each machine's `its clock was <n> ms off and
  was set`. The periodic check logs only a set; a check that fails is logged once, as `its clock
  could not be checked: <reason>`, and once more, as `its clock can be checked again`, when a
  check of that machine succeeds; `the Mac's clock was changed` records the notification.
- **The simulated sleep.** For the tests, `simulateSleep(name, seconds)` pauses a running
  distribution machine with `VZVirtualMachine.pause()` for 1 to 600 seconds, with the idle
  timers stopped, then resumes it and sets the clocks as after `didWake`. The guest's clocks
  stand still while it is paused, as they do while the Mac sleeps. The wait has a tolerance of
  10 ms (`SleepCoordinator.simulatedSleepTolerance`); without one, Dispatch could end it up to a
  tenth of its length late. The pause, the wait, and the
  resume run on a task of their own, so that the resume follows the pause even if the client
  leaves; a stop during the pause resumes the machine first. Only a daemon started with the
  hidden `--allow-simulated-sleep` carries it out; any other replies `refused(notAllowed)`. It
  is also refused for a machine that is not running (`notRunning`), one already in a simulated
  sleep (`alreadySleeping`), and a duration outside 1 to 600 seconds (`durationOutOfRange`).
  The result holds how long the machine was paused, the offset that the agent found and whether
  it set the clock, the time from the resume to the agent's reply, and the
  `CLOCK_UPTIME_RAW` time of the resume, which a client on the same Mac compares with its own
  readings.

### Console logs

Each machine writes its console to `~/Library/Logs/maw/<machine>.log`, for example
`Ubuntu-24.04.log`, together with the daemon's notes about it (lines starting with `[mawd]`).
The provisioning machine of an installation writes to `install/<name>.log`, in a directory of
its own, so that it never shares a file with a distribution's console log: a distribution named
`install-foo` writes `install-foo.log`. No distribution may be named after another file there
(`mawd`, `debug-boot-console`, `initramfs`, in any case). A log that has reached 10 MiB makes
room for a new one (see "Log files").

## The daemon

- **`mawd serve`** is the daemon. launchd runs it when a client connects; it does not run at
  load.
- **`--sample-interval-ms` and `--sample-with-info`** are hidden options of `mawd serve` for
  tests only. The first sets the interval between figure samples to at least 100 ms, so that
  `scripts/measure-figures.sh` can time a batch of samples; the second makes each sample send
  the guest `info` instead of `sample` and report no memory, so that the batch measures the
  cost of a request without the guest's figures. `mawd install` accepts neither and writes
  neither into the LaunchAgent, so an installed daemon always samples every 1.5 seconds with
  `sample`.
- **`--without-forwarding`** is a hidden option of `mawd serve` for measurements only:
  distribution machines forward no port, so that `scripts/measure-forwarding.sh` can compare a
  cold start, the guest agent's idle cost, and sessions with and without forwarding.
  `mawd install` neither accepts nor writes it.
- **`--without-dns`** is a hidden option of `mawd serve` for measurements only: distribution
  machines open no DNS channel, so that `scripts/measure-dns.sh` can compare a cold start with
  and without DNS through the Mac; their agent then answers every query SERVFAIL.
  `mawd install` neither accepts nor writes it.
- **`--without-mac-share`** is a hidden option of `mawd serve` for measurements only:
  distribution machines get neither the share of the home directory nor `maw.share` and
  `maw.home`, so that
  `scripts/measure-mac-share.sh` can compare a cold start with and without them. `mawd install`
  neither accepts nor writes it.
- **`--without-interop`** is a hidden option of `mawd serve` for measurements only:
  distribution machines open no interop channel, so that `scripts/measure-interop.sh` can compare
  a cold start and the agent's idle cost with and without Mac programs. `mawd install` neither
  accepts nor writes it.
- **`--without-rosetta`** is a hidden option of `mawd serve` for measurements only: distribution
  machines get no Rosetta share and no Rosetta argument, so that `scripts/measure-rosetta.sh` can
  compare a cold start and a shutdown with and without Rosetta. `mawd install` neither accepts
  nor writes it.
- **`--rosetta-not-installed`** is a hidden option of `mawd serve` for the integration tests
  only: distribution machines start as if Rosetta were not installed, so that the entry that
  stands in for Rosetta's can be tested on any Mac. `mawd install` neither accepts nor writes it.
- **`--rosetta-share-fails`** is a hidden option of `mawd serve` for the integration tests only:
  the configuration of Rosetta's share fails, as if Virtualization.framework had refused it, so
  that the start without the share can be tested on any Mac. `mawd install` neither accepts nor
  writes it. `mawd serve` accepts at most one of the three Rosetta options.
- **`--pasteboard-name <name>`, `--opener-record <file>`, and `--session-state-file <file>`**
  are hidden options of `mawd serve` for the integration tests only: the clipboard requests use
  a pasteboard of that name instead of the general one, open requests are appended to the file
  as lines of JSON instead of being opened, and the owner's session is the file's word,
  `unlocked`, `locked`, or `notOnConsole`, with a missing file refusing. A daemon under another
  label than `dev.maw.mawd` without all three refuses every clipboard and open request, so that
  a test daemon never reaches the owner's clipboard or opens anything. `mawd install` neither
  accepts nor writes them.
- **`guard-mac-programs`** is a hidden subcommand that only the daemon starts (see "Mac programs
  from Linux").
- **Idle exit.** It exits after `daemonIdleTimeout`, 5 minutes by default
  (`DaemonTimeouts.daemonIdle`), with no connected client and no running machine, so that an
  idle daemon costs nothing. The settings are read each time it becomes idle; the hidden
  `--daemon-idle-timeout` wins. The timer runs on `SuspendingClock`, and stands still from the
  Mac's `willSleep` until its wake (see "Sleep and wake").
- **`--settings-file <path>`** is a hidden option of `mawd install` and `mawd serve` for the
  test daemon: it reads that file in place of `~/.mawconfig`. Both refuse it for
  `dev.maw.mawd`, whether the label is given or left at its default, and a daemon under another
  label without it reads no settings at all, so that no test reads the owner's file.
- **`--allow-simulated-sleep`** is a hidden option of `mawd install` and `mawd serve` for the
  test daemon: it carries out `simulateSleep` (see "Sleep and wake"). Both refuse it for
  `dev.maw.mawd`, whether the label is given or left at its default, and
  `scripts/integration-test.sh` registers the test daemon with it.
- **`--clock-check-interval <seconds>`** is a hidden option of `mawd install` and `mawd serve`
  for the test daemon: the clocks are checked every that many seconds, at least 1, in place of
  30 (see "Sleep and wake"). Both refuse it for `dev.maw.mawd`, whether the label is given or
  left at its default. It is a command-line option in the LaunchAgent's arguments, not part of
  the daemon interface; only the integration test of the periodic check registers the test
  daemon with it, and registers it again without it afterwards.

## Settings

The daemon reads `~/.mawconfig` (`SettingsReader`, `Sources/MawDaemonKit/SettingsReader.swift`)
at each distribution machine's start, at each `status` and `listDistributions` request, and
each time it becomes idle; nothing watches the file. It opens the file with `O_NONBLOCK` and
reads it only if `fstat` shows a regular file of at most 64 KiB, in UTF-8; a symbolic link to
such a file is read, and a missing file gives every default. `MawSettings.parse`
(`Sources/MawDaemonKit/Settings.swift`) returns the settings with every warning and error, each
a complete line that names the file's line. README.md, "Settings", lists the settings, and
[decision record 0029](decisions/0029-settings.md) holds the decisions.

The order of precedence, from lowest to highest: the defaults, the file, a distribution's
`interop` and `rosetta` in `distro.json`, and the hidden options of `mawd serve`; a
running distribution's `/etc/maw.conf` can only turn features off ([0030](decisions/0030-guest-settings-and-lifecycle.md)).
The provisioning machine of an installation, an export, or an import reads no settings.
- **SIGTERM.** On SIGTERM (from launchd, `mawd install`, or `mawd uninstall`), SIGINT, or
  SIGHUP, it stops every machine cleanly before it exits, without asking whether a guest is busy
  ([known limitations](known-limitations.md)). launchd gives it 110 seconds
  (`ExitTimeOut`), more than the 100 that a distribution may take. From the signal on, no
  machine starts: a request for a session fails with `machineStopped`.
- **The end of the Mac's session.** At a logout, a restart, or a shutdown of the Mac, launchd ends
  the daemon the same way. How long macOS then waits for it is not measured.
- **Running or not.** It holds an exclusive `flock` on
  `~/Library/Application Support/maw/<label>.lock`. Clients that only want to know whether the
  daemon runs, such as `maw --status`, check the lock, because connecting would start the
  daemon.
- **Missing entitlement.** A `mawd` without the virtualization entitlement still starts. It
  logs the problem, `maw --status` shows a warning, and every session fails with
  `virtualizationEntitlementMissing`, whose suggestion names `scripts/sign-dev.sh` and
  `mawd install`.

## Registration with launchd

`mawd install` registers the daemon as a per-user LaunchAgent; `mawd uninstall` removes it.
`docs/decisions/0011-launchctl-registration.md` explains why this is not `SMAppService` yet, and
how phase 13 moves to it.

| | |
|---|---|
| Label and Mach service | `dev.maw.mawd` |
| Plist | `~/Library/LaunchAgents/dev.maw.mawd.plist` |
| Program | the absolute path of the `mawd` that ran `mawd install`, with `serve` |
| Output | `~/Library/Logs/maw/mawd.log` (standard output and error) |
| `RunAtLoad`, `KeepAlive` | absent: launchd starts the daemon on demand and does not restart it |
| `ProcessType` | `Interactive` |
| `ExitTimeOut` | 110 seconds, from SIGTERM until launchd kills the daemon |

- **A running daemon is asked first.** When launchd has loaded the agent and its daemon runs, `mawd
  install` and `mawd uninstall` first send it `shutdown(force:)`, before they write a file or change
  what launchd has loaded, and say on standard error after 5 seconds that they wait. Without
  `--force`, its refusal (`stopRefused`), or any failure to ask it, such as a daemon of another
  interface version, ends the command with nothing changed; the failure is reported as
  `daemonNotAsked`, whose suggestion is `maw --shutdown` with the build that installed the running
  daemon, then `--force`. With `--force`, they send the forced shutdown, and leave a daemon that
  cannot be asked to the SIGTERM of `launchctl bootout`. The request ends after **210 seconds**
  (`StopLimits.daemonAnswer`) with `daemonStopUnanswered`, "The maw daemon did not answer within 210
  seconds. It may still be stopping its distributions.", not with `daemonNotAsked`, since the daemon
  had the request; so is a connection lost during the request (`daemonConnectionLost`). A daemon
  that does not answer `hello` within the 210 seconds did not have it, and counts as not asked. A
  `mawd` whose own signature the daemon refuses reports `clientSignatureRejected`, whose fix is
  `scripts/sign-dev.sh`. A daemon that runs without launchd, such as one started by hand with `mawd
  serve`, is not asked, as before. The sessions that the shutdown ends report `maw --shutdown was
  run`. A distribution that a session starts after the shutdown and before `bootout` is stopped by
  the SIGTERM without being asked. The 210 seconds lie above the sum of the code's limits for one
  machine: a start in progress (up to 10 seconds for its disk, the agent's 30, and a failed start's
  own stop of 10), a start that begins meanwhile (40), the questions (0.5), and the stop (100),
  190.5 seconds in all. `VirtualMachine.start()` has no limit of its own, so a start that hangs
  inside it is not covered ([0031](decisions/0031-stopping-a-busy-guest.md), decision 10).
- `mawd install` is idempotent. When the agent is already loaded, it replaces the plist and
  restarts the daemon (`launchctl bootout`, then `bootstrap`), so that a rebuilt `mawd` takes
  effect. Between the two, it waits until launchd has removed the previous job, which launchd
  keeps until the daemon has exited, for up to 130 seconds of time that the Mac is awake.
- `mawd uninstall` asks a running daemon to stop its machines, as above, unloads the agent, and
  removes the plist and the lock file.

## The XPC interface

### Messages

Every message is an XPC dictionary (`Sources/MawXPC/InterfaceCoding.swift`):

| Key | Type | Content |
|-----|------|---------|
| `interfaceVersion` | uint64 | `DaemonInterface.version`, currently **17**. This key never changes. |
| `body` | data | the message, JSON-encoded from the `Codable` types in `Sources/MawXPC/DaemonInterface.swift` |
| `descriptor` | fd | only in `sessionOpened`, the guest agent connection, and in `export`, the file or standard output that `maw --export` opened |

The receiver checks the version before it decodes the body, so that any two versions can
detect a mismatch even when their bodies differ. Any change to the messages, their fields, or
their meaning increments the version. Clients and the daemon come from the same build, so
there is no negotiation.

**Requests** (client to daemon), each answered by one reply:

| Request | Reply | Meaning |
|---------|-------|---------|
| `hello(clientVersion)` | `welcome(DaemonInfo)` | The first request on every connection. `DaemonInfo` holds the daemon's maw version, process ID, and interface version. |
| `openSession(MachineID?)` | `sessionOpened(SessionInfo)` plus `descriptor` | Starts the machine if needed and has its guest agent dial a connection (see "Opening a session"); `nil` is the default distribution's machine. The client owns the descriptor and runs the guest protocol over it with `GuestAgentClient`. `SessionInfo` names the machine and, from interface version 12, the settings' warnings when this request started it (`settingsWarnings`), which `maw` prints on standard error, and, from interface version 13, the machine's share (`share`, a `MacShareState`: the mode and the shared folders, and, from interface version 14, whether `/etc/maw.conf` left it unmounted, `offInGuest`), against which `maw` checks its working directory. |
| `status` | `status(DaemonStatus)` | The daemon's version, process ID, and uptime, whether it may run virtual machines, and each machine with its state, uptime, CPUs, memory, and session count, and from interface version 13 the share it started with (`share`), and from interface version 16 the packages that dpkg reported unfinished after its start (`unfinishedPackages`: their number and at most 16 names). From interface version 12, also `SettingsStatus`: the file's name in messages, its warnings and errors as read for the reply, and the running distributions whose machine started with other settings, and, from interface version 13, whether the switches hold (`switches`, a `SwitchesState`; `nil` while the file has errors); `nil` from a daemon that reads no file. From interface version 11, also `RosettaStatus`: Rosetta's availability, asked for each reply, whether Intel binary translation is part of macOS, and the distributions that started without Rosetta's share at their last start. |
| `shutdown(force:)` | `shutdownComplete(ShutdownSummary)` | Stops every machine and ends its sessions. Returns once they have stopped. Without `force`, from interface version 17, it first asks the running machines and stops none if one is busy (`failure(stopRefused)`, see "Refusing to stop a busy guest"). |
| `install(InstallRequest)` | `installed(InstallSummary)` | Installs a distribution. The reply comes when the installation has finished; meanwhile the daemon sends `installProgress` events. `InstallRequest` holds the catalog name, an optional name to install under, the user, the password as a `Secret`, and the Mac's locale. |
| `checkInstall(distribution:name:)` | `installPossible` | Checks what can be checked before the account is known: the distribution is in the catalog, the name is free and not being installed, and the volume has room. `maw --install` sends it before it asks for the account; `install` checks the same again. From interface version 12, `checkInstall`, `install`, and `import` fail with `invalidSettings` while the settings have errors. |
| `cancel` | `cancelled(wasRunning:)` | Cancels this connection's installation, export, or import, and replies once its traces are removed; the operation's own reply is then `failure(installationCancelled)`, `failure(exportCancelled)`, or `failure(importCancelled)`. An installation or an import that has already registered the distribution finishes instead, and `wasRunning` is false; so is it for one that had already ended, successfully or not. The daemon sends the installation's own reply before this one, but in `maw` the two replies resume different tasks, which run in either order. When `wasRunning` is false, `maw` therefore waits up to 500 ms for the installation's reply and reports what it says: installed, or the failure. Without the reply, it reports that whether the distribution was installed is not known (`installationOutcomeUnknown`). |
| `listDistributions` | `distributions(DistributionList)` | Every installed distribution, by stored name and sorted by name, each with a `DistributionState` (`stopped`, `starting`, `running`, or `stopping`) and the switches in effect from its next start, for Mac programs (`interop`) and, from interface version 12, for Rosetta (`rosetta`): its own, or the settings' where it has none (maw's defaults while the settings file has errors, which `invalidSettings`, from interface version 12, then names), whether the switches hold (`switches`, from interface version 13), what a running one's `/etc/maw.conf` turned off (`offInGuest`, from interface version 14), and the effective default: the one `state.json` names if it is installed, otherwise the first installed one by name. With nothing installed, the list is empty and the default is absent; clients report that. It starts no machine. |
| `setInterop(DistroName, enabled:)` | `interopSet(DistroName, enabled:)` | Resolves the name and writes the switch for Mac programs into the distribution's `distro.json` (`interop`), atomically; from interface version 12, `true` is stored as well, so that it holds whatever the settings say. It starts no machine; turning it off ends the distribution's running Mac programs and refuses its requests in progress. The reply carries the stored spelling. Interface version 10. |
| `setRosetta(DistroName, enabled:)` | `rosettaSet(DistroName, enabled:)` | The same for Rosetta (`rosetta` in `distro.json`), from the machine's next start. Interface version 12. |
| `setDefault(DistroName)` | `defaultSet(DistroName)` | Resolves the name (see "Machines") and records the stored spelling in `state.json`, which is written atomically. The reply carries the stored spelling. It starts no machine. |
| `terminate(DistroName, force:)` | `terminated(TerminateSummary)` | Resolves the name and stops that one machine (see "Terminating one distribution"); without `force`, from interface version 17, only if it is not busy. The reply comes once the machine has stopped. `TerminateSummary` holds whether this request stopped the machine and how many sessions ended. |
| `checkUnregister(DistroName)` | `unregisterPossible(DistroName)` | Resolves the name and checks that no operation holds it. `maw --unregister` sends it before its question, so that a name that is not installed fails without one and the question shows the stored spelling. |
| `unregister(DistroName)` | `unregistered(UnregisterSummary)` | Removes the distribution (see "Removing a distribution"). The reply comes once it is no longer installed. `UnregisterSummary` holds the stored name, the new default if the removed distribution was the default, and how many sessions ended. |
| `checkExport(DistroName)` | `exportPossible(DistroName)` | Resolves the name and checks that no operation holds it and that its machine is stopped. `maw --export` sends it before it creates the file, so that a refused export creates none. |
| `export(ExportRequest)` plus `descriptor` | `exported(ExportSummary)` | Writes the distribution's root file system to the descriptor (see "Exporting a distribution"). The reply comes when the archive is complete and the daemon has closed its copy of the descriptor; meanwhile the daemon sends `installProgress` events with the export's steps. `ExportRequest` holds the name and the format; `ExportSummary` the stored name, the format, the bytes written, and the duration. |
| `import(ImportRequest)` plus `descriptor` | `imported(ImportSummary)` | Creates a distribution from the archive that the descriptor reads (see "Importing a distribution"). The reply comes when the distribution is registered and its first start has ended; meanwhile the daemon sends `installProgress` events with the import's steps. `ImportRequest` holds the new name, the user that `-u` names, whether Mac programs are switched on (`interop`, the value of `--set-interop`, written into `distro.json` at the registration, before the first start; from interface version 12 absent without the option, so that the settings decide), whether Rosetta is (`rosetta`, from interface version 12, in the same way), and where the archive comes from: the absolute path of the file that the client opened, or `standard input`. `ImportSummary` holds the name, the default user and what chose it, whether the distribution became the default, the bytes of the uncompressed archive, the duration, and, when the first start failed, its error as `importStartFailed`. |
| `simulateSleep(DistroName, seconds:)` | `simulatedSleep(SimulatedSleepOutcome)` | For the tests only: pauses the running machine of the installed distribution for `seconds`, then resumes it and sets the clocks (see "Sleep and wake"). `SimulatedSleepOutcome` is `slept(SimulatedSleepResult)` or `refused(SimulatedSleepRefusal)`: `notAllowed` without `--allow-simulated-sleep`, `notRunning`, `alreadySleeping`, or `durationOutOfRange`. It starts no machine. Interface version 15. |
| `macAccess(MachineID)` | `macAccess(MacAccess)` | Whether the machine's distribution may use the Mac now; the terminal app asks it for its panes ([decision record 0033](decisions/0033-terminal-escape-policy.md)). `MacAccess` is `allowed(home:folders:)`, the Mac paths that the machine shares, as it started, or `refused(MacRefusal)`: `machineStopping` for a machine that does not run, `switchedOffInGuest` for one whose `/etc/maw.conf` turned Mac programs off, and otherwise the first check of a clipboard or open request that refuses, `switchedOff` before `sessionLocked` and `notOnConsole`. It starts no machine, takes no lease, and does not count as activity. Interface version 18. |
| `watchDistributions(after: UInt64)` | `distributionSnapshot(DistributionSnapshot)` | A long poll: the reply comes at once if the daemon's latest snapshot has a sequence number greater than `after`, and otherwise when the next one exists. Makes the connection a watcher until it closes (see "Watching the distributions"). It starts no machine. |

Any request can be answered with `failure(MawError)`, which carries the error unchanged; the
client shows its message and suggested fix. A daemon without a distribution store, as in some
unit tests, lists nothing and answers `setDefault` and `terminate` with
`distributionNotInstalled`.

Version 3 added `listDistributions`, `setDefault`, and `terminate`. Version 4 added
`watchDistributions` ([decision record 0020](decisions/0020-distribution-figures.md)). Version 5
added `sampleNumber` to each distribution's figures, so that the terminal app can tell each sample
from a snapshot that another change published. Version 6 adds `checkUnregister`, `unregister`,
`checkExport`, and `export`, the descriptor in a request, and the steps `check` and `archive`;
it renames `cancelInstall` to `cancel` and `installCancelled` to `cancelled`, because they also
cancel an export. Version 7 adds `import` and the step `inspect`; `installationInProgress` names
the installation or import that holds the name, and `insufficientDiskSpace` the operation that
needs the space. Version 8 adds `macShare` to each distribution's figures
([decision record 0021](decisions/0021-mac-share.md)). Version 9 adds `forwarding` to each
distribution's figures ([decision record 0023](decisions/0023-localhost-forwarding.md)).
Versions 10 to 14 are noted in the rows above. Version 15 adds `simulateSleep` and its reply.
Version 17 adds `force` to `shutdown` and `terminate`, and the errors `stopRefused`,
`daemonNotAsked`, and `daemonStopUnanswered`. Version 18 adds `macAccess` and its reply.

**Events** (daemon to client, without a request):

| Event | Meaning |
|-------|---------|
| `sessionEnded(SessionEnded)` | A session's machine stopped. `reason` says why, for example `maw --shutdown was run`. The daemon sends it before it stops the machine, so it normally arrives before the guest connection closes. |
| `installProgress(InstallProgress)` | This connection's installation, export, or import started or finished a step (for an installation `download`, `verify`, `prepare`, `format`, `extract`, `configure`, `finish`, `start`; for an export `prepare`, `check`, `archive`, `finish`; for an import `prepare`, `format`, `extract`, `inspect`, `configure`, `finish`, `start`; each with its duration), or downloaded more (bytes, total, rate, and where it resumed), at most five times a second. An event can arrive after the reply it precedes; `maw` waits briefly for the last step's event. |

### The version check

- **The daemon** answers a request whose `interfaceVersion` differs with
  `failure(daemonVersionMismatch)`, and any request before `hello` with
  `failure(daemonProtocolError)`.
- **The client** checks the version of every reply first. A mismatch fails with
  `daemonVersionMismatch`, whose suggested fix, for a client newer than the daemon, is to run `mawd
  install --force` from the client's build, so that launchd runs the daemon from the same build as
  the client. `--force`, because the new `mawd` cannot ask a daemon of another version whether a
  distribution is busy; README.md's update procedure stops the distributions first. An older client
  is told to use the `maw` of the daemon's build instead.

### Installing distributions

`Installer` (`Sources/MawDaemonKit/Installer.swift`) runs each installation on a task of its
own, so that the connection can still cancel it. Before it downloads anything, it refuses a
name reserved for maw's own log files (see "Console logs"), an installed name, a name being
installed by another connection, a name under which anything is left in `distros/` in any
case (`distributionDirectoryExists`), an invalid user or password, and too little free space.
`ImageCache` downloads over HTTPS into `~/Library/Caches/maw/images` and
verifies the SHA-256 before every use. `VirtualProvisioningMachine` boots the initramfs with the
new disk and runs each step as a command through the guest agent; the image is decompressed on
the Mac and streamed to `bsdtar` in the guest. [docs/distributions.md](distributions.md) lists
the steps and what they change.

An installation is cancelled when its client sends `cancelInstall`, when the client's
connection closes, and when the daemon receives SIGTERM: the provisioning machine stops at once,
and the staging directory is removed before the cancellation is confirmed. A cancellation
during the image check stops the check before its next 4 MiB read; the check then has no
result, the image is not read, the provisioning machine does not boot, and the cached file
stays for the next check.

Each daemon builds new distributions in `distros/.staging/<label>/`, named by its own launchd
label, so that daemons of different labels, such as the integration tests' and the user's,
never remove each other's installations in progress. At start, while it holds its lock, the
daemon removes what a crash left in its own label's directory, and nothing of another label's.
Staging directories of earlier builds, `distros/.staging-<name>-<id>/`, carry no label; the
daemon removes them only when no other daemon holds its lock, because a daemon creates staging
directories only while it holds its lock, and otherwise keeps them for a later start. Creating
and removing staging directories never follows a symbolic link below `distros/`. The label
must be 1 to 128 letters, digits, `.`, `-`, and `_`, start with a letter or digit, and contain
no `..`, so that it names exactly one directory.

The password is in the daemon's memory only while the installation runs, travels to the
guest as `chpasswd`'s standard input, and never appears in a log, a description, or an error
message.

`state.json` in `~/Library/Application Support/maw` records the default distribution. An
installation that registers its distribution while none is installed makes it the default;
of two installations that run at once, the first to register does. If `state.json` names a
distribution that is no longer installed, the default is the first installed one by name.
`maw --set-default <name>` records another installed distribution as the default through the
`setDefault` request, whether or not any machine runs, and starts none. Plain `maw` and
`maw --list` see the new default at once, and it survives a restart of the daemon.

### Operations on a distribution

`DistributionOperations` (`Sources/MawDaemonKit/DistributionOperations.swift`) holds, for each
distribution name in any case, the one operation that runs on it: an installation, an export,
an import, or a removal. A second operation on the same name fails: an installation or an
import of a name that an installation or an import holds with `installationInProgress`, every
other pair with `distributionBusy`; both name the operation in progress ("<name> is being
imported by maw --import."). While an export
or a removal holds a name, the registry refuses to start its machine or open a session on it,
so that no start can follow the export's check that the machine is stopped. While a removal
holds a name, `setDefault` and `terminate` of it fail in the same way; during an export they
work as for any stopped distribution. The list shows an exported distribution as `stopped`.

A connection runs at most one installation, export, or import at a time. `cancel`, the
connection's closing, and SIGTERM end it; `shutdown` stops only the distributions' machines and
does not end an installation, an export, or an import, which run on provisioning machines of
their own. A `shutdown` during the first start of an installation or an import stops the new
distribution's machine, and the import reports that start as failed.

### Removing a distribution

`unregister` resolves the name, holds it for the removal, and then:

1. stops the distribution's machine, if it runs, as `terminate` does, with the reason
   `maw --unregister was run`, which each ended session reports;
2. renames `distros/<name>` to `distros/.staging/<label>/<name>-<UUID>.removed`, which is the
   moment the distribution stops being installed; a failed rename fails the request with
   `removalFailed`, and nothing is changed;
3. if the distribution was the default, records the first installed distribution as the
   default in `state.json`, or none if nothing is left;
4. deletes `<name>.log`, `install/<name>.log`, and `export/<name>.log` in the log directory,
   each with its older file, such as `<name>.log.1`, and with the `<name>.log.new` that an
   interrupted rotation can leave;
5. deletes the renamed directory, and publishes a snapshot to the watchers.

Nothing after the rename is undone or interrupted. A
`.removed` directory that the daemon could not delete, because it exited or a file could not
be removed, is deleted at the daemon's next start with the rest of its staging directory, and
`mawd.log` notes it as left by an interrupted removal. The daemon logs the request and the
outcome: whether the machine was running, how many sessions ended, and the new default.

### Exporting a distribution

`Exporter` (`Sources/MawDaemonKit/Exporter.swift`) runs an export on a task of its own, like an
installation. It holds the name, checks that the machine is stopped, and boots the provisioning
machine with the distribution's disk; its console log is `export/<name>.log`. In the guest it
runs `maw-check-root`, the check of a start, and refuses a file system that fails it with
`rootFileSystemCheckFailed`; it mounts the file system with `ro,noload`, so that the journal is
not replayed, and runs `bsdtar -c -f - --format pax --numeric-owner --xattrs -C /mnt/root .`.

The archive's bytes arrive over the guest agent's vsock connection. `ArchiveOutput`
(`Sources/MawDaemonKit/ArchiveOutput.swift`) writes them to the client's descriptor, or for
`tar.gz` and `tar.xz` into a pipe to `/usr/bin/tar -c -f - --format pax --gzip @-` or `--xz`,
whose output the daemon writes to the descriptor. A thread of its own writes to the descriptor,
one chunk at a time; the next chunk waits until the previous one is written, and the daemon
reads the next bytes from the agent's connection only after that, so vsock's flow control
stops the guest's writes and a slow reader holds the guest's `bsdtar` back instead of making
the daemon buffer. Cancelling ends the wait at once, even while a write waits for a reader that
has stopped reading; that write's thread closes the descriptor when the write returns. The
daemon ignores SIGPIPE and leaves the client's descriptor unchanged, so a reader that closes
its end gives `EPIPE`: the export fails with `exportOutputClosed`, the machine stops, and the
daemon keeps serving.

The daemon checks the descriptor before it starts: one that is missing or not open for
writing is a protocol error, and a terminal is refused with `exportToTerminal`. It never opens
a path of its own for an export. When the export ends, successfully or not, the daemon closes
its copy of the descriptor before it replies, and the client removes its file on a failure.

### Importing a distribution

`Importer` (`Sources/MawDaemonKit/Importer.swift`) runs an import on a task of its own, like an
installation. Before anything is created it refuses what an installation refuses about the name
(reserved, installed, held by another operation in any case of the letters, or anything left in
`distros/` under it), a `-u` that fails `UserName`'s rules, and too little free space. The free
space it requires is 1 GiB, plus, when the descriptor is a regular file, the archive's size from
the descriptor's offset times a factor that the archive's first bytes choose: 1 for a plain tar
archive (`ustar` at offset 257), 4 for gzip, and 6 for anything else. From a pipe or a socket it
requires the 1 GiB only. It then holds the name, as an installation does, until the end of the
first start; an installation or a second import of the name fails meanwhile with
`installationInProgress`, which names the import.

The steps, with the provisioning machine's console in `install/<name>.log`:

1. **prepare**: a new sparse disk in the import's staging directory and the provisioning machine.
2. **format**: as at installation.
3. **extract**: `/usr/bin/gzip -dcf` on the Mac reads the client's descriptor as its standard
   input and decompresses gzip, bzip2, xz, compress, and lzip; it passes anything else through
   unchanged. No program on the Mac reads the archive's format: `/usr/bin/tar` would follow an
   mtree archive's names to files of the Mac (docs/security.md, "The extraction").
   `ImportStream` holds back the start of the output until its first block shows the tar magic,
   `ustar` at offset 257, and refuses anything else with `importNotATarArchive`. The tar stream
   goes to `bsdtar -x -p --numeric-owner --xattrs -C /mnt/root` in the guest, as an
   installation's image does. A thread of its own reads gzip's output and writes each chunk to
   the guest agent; the write waits while 256 KiB are queued for the guest, so a slow disk in
   the guest stops the reading of gzip's pipe, gzip stops reading the descriptor, and the writer
   of a pipe waits. A slow writer makes gzip wait for input, and bsdtar for its own. The daemon
   holds at most one chunk of 1 MiB and the agent's queue.
4. **inspect**: a script resolves `/etc/passwd`, `/usr`, `/sbin/init`, `/etc/maw.conf`, and
   `/etc/wsl.conf` inside the extracted root, following links as the imported system would,
   never into the provisioning machine's files. It refuses an archive without `etc/passwd` and
   `usr/` at its top level (`importNotARootFileSystem`, which names what the top level holds),
   one whose `/sbin/init` does not lead to an executable named `systemd`
   (`importInitNotSystemd`), and a path whose links loop (`importPathNotResolvable`). The daemon
   then reads `/etc/passwd`, `/etc/maw.conf`, and `/etc/wsl.conf`, at most 4 MiB each, and chooses
   the default user ([docs/distributions.md](distributions.md), "What --import configures").
5. **configure**: `ProvisioningScript` in its `import` mode, and the default user written into
   `/etc/maw.conf` if the file does not name it yet.
6. **finish**: as at installation.

The import then registers the distribution with a new MAC address and `distro.json` schema 2,
which records the archive's path or `standard input`, publishes a snapshot to the watchers, and
starts the distribution. A failed start does not undo the registration: the reply carries it as
`importStartFailed`, which names the console log, and `maw` prints it and exits with status 1.

A refusal, a failure, or a cancellation before the registration stops the provisioning machine,
sends SIGTERM to `/usr/bin/gzip`, also while it waits on an idle pipe, and removes the staging
directory. A truncated or corrupt archive fails the extraction with the messages of gzip and
bsdtar.
The daemon closes its copy of the descriptor before it replies, and it records the archive's
path but never opens it; `mawd.log` shows its first 500 bytes, with control characters escaped
and format characters as `?`.

### The session lease

A session counts as active while the XPC connection that opened it stays open. When the client
exits, crashes, or closes the connection, libxpc invalidates the daemon's side, and the daemon
releases every lease the connection holds. That drives the idle timer without trusting the
client to report anything.

A connection should therefore open one session. `maw` opens one connection per invocation, and
each Linux session of the terminal app opens one of its own (see "The client library").

### Watching the distributions

`watchDistributions(after:)` gives a client every installed distribution with its state, the
default, and its figures, and follows them
([decision record 0020](decisions/0020-distribution-figures.md)). `maw` does not use it;
`DaemonClient.watchDistributions(after:)` is for the terminal app.

- **The snapshot.** `DistributionSnapshot` holds a sequence number, the default distribution,
  and one `DistributionFigures` per installed distribution, sorted by name. Each has its name,
  its state, the default user (the running guest's answer, or `distro.json`'s), the disk image's path, and, when they can be
  read, the image's allocated size and size on the Mac. KERNEL is the running guest's release,
  or otherwise `kernel.release` in the installed guest files' `manifest.json`. A running
  distribution adds its run identifier, uptime, time from start to agent, memory size, and the
  sampled figures: the guest's memory in use and IPv4 address, the CPU of the machine's process
  in percent of one core, and its memory footprint. A figure that is not known is absent.
  `lastSampleMicroseconds`, the time of the last guest request, is for diagnosis and
  measurement only; clients do not show it or depend on it. `macShare`, the Mac's path that the
  daemon shares and `/mnt/mac`, is present while the distribution runs, if its guest reported
  the share mounted when it started; the Mac's path is the daemon's own, never the guest's.
  `forwarding`, present while the distribution runs, lists the ports forwarded to the Mac's
  loopback addresses, in order, and the ports that were not, each with its reason:
  `inUseOnMac`, `forwardedForAnotherDistribution`, `privilegedOnMac`, `bindFailed`, or `limit`
  (see "`localhost` forwarding"); from interface version 12, `off` is `true` for a machine
  started with `localhostForwarding = false`.
  `sampleNumber` counts the samples of the distribution's run: one more for each sample,
  including one whose guest request failed or timed out. It starts from 1 with a new run, and
  when watching starts while no client watched; a client that starts watching while another
  watches sees the count where it stands. The terminal app draws one bar of its memory chart
  per number, from the first number it sees.
- **When a reply comes.** The sequence number grows after each sample of a distribution, at once
  when a machine changes state or its forwarding changes, after an installation completes, and
  after `setDefault`. The
  numbers start again with each daemon process, so a connection's first `watchDistributions` is
  answered at once, whatever its `after`. A connection has at most one `watchDistributions`
  outstanding; a second fails with `daemonProtocolError`, and a client withdraws a watch only by
  closing its connection. A daemon without a sampler, as in some unit tests, answers
  `notImplemented`.
- **Watchers.** A connection that has sent `watchDistributions` is a watcher until it closes.
  The daemon logs `process <pid> started watching the distributions` at its first request and
  `process <pid> stopped watching the distributions` when it closes, and never a sample.
- **The sampler** (`FigureSampler`, `Sources/MawDaemonKit/FigureSampler.swift`). When the first
  watcher arrives, and when a machine reaches the running state while watched, it samples that
  machine at once, and then every 1.5 seconds. Its timer exists only while a client watches and
  a distribution runs. A sample sends the guest agent `sample` on a host-opened connection
  (docs/protocol.md, "Sample") and reads the machine's process on the Mac. The guest's answer
  is bounded to 1 second, connection included, and at most one guest request per machine is in
  flight; a request past its bound goes on in the background and the next sample does not ask
  the guest until it ends. A failed, late, or malformed answer leaves MEMORY and the address
  empty for that sample, and never fails the machine. CPU is the difference of two CPU times
  over the difference of two clock readings, so it appears from the second sample. When the
  last watcher leaves, the sampler forgets the figures, so that a later watch never reports
  CPU over a time nobody watched.
- **The machine's process.** Virtualization.framework runs each machine in a process of its own,
  `com.apple.Virtualization.VirtualMachine`, and does not name it. At the first sample of a run,
  the daemon lists the process IDs, keeps those whose executable is that path and whose user is
  its own, and only for those reads the open files, to find the one process that has the
  distribution's disk image open, by device and inode (`MachineProcessFinder`). It keeps the
  process's ID with its start time for the run, and reads the usage only while the start time
  matches. A lookup that finds no process, or two, is repeated at each following sample, at most
  10 more times; then CPU and host memory stay empty for that run, and the daemon logs once
  `<machine>: its virtual machine process was not found; CPU and host memory stay empty until
  it restarts`.
- **Idle exit and idle stop.** A watcher's connection keeps the daemon from its idle exit, as any
  connected client does. It takes no lease, and the sampler never starts a machine or touches
  its idle timer, so a distribution with no session stops after the idle timeout while it is
  watched. With no watcher, the daemon holds no timer and samples nothing.

### The client library

`DaemonClient` (`Sources/MawClient/DaemonClient.swift`) has no AppKit dependency. It connects,
exchanges `hello`, sends the requests above, including `watchDistributions(after:)`, and maps
every failure to a `MawError`:

| Situation | Error |
|-----------|-------|
| The plist is missing, or launchd has not loaded it | `daemonNotInstalled`, fix: `mawd install` |
| launchd refused the connection although the agent is loaded | `daemonUnreachable` |
| The daemon exited before it answered `hello` | `daemonUnreachable` |
| The daemon exited, or closed the connection, during a request or a session | `daemonConnectionLost` |
| The interface versions differ | `daemonVersionMismatch`, fix: `mawd install --force` when the client is newer, the daemon's build's `maw` when it is older |
| `mawd install` or `mawd uninstall` had no answer to its shutdown within 210 seconds | `daemonStopUnanswered`, which says that the daemon may still be stopping its distributions |
| This process is not signed as the daemon requires | `clientSignatureRejected`, fix: `scripts/sign-dev.sh` |

The daemon-related errors point to `~/Library/Logs/maw/mawd.log`. An interrupted connection is
final: libxpc would send the next message to a new daemon process, which knows neither the
client nor its sessions, so the client cancels the connection and reports the loss.

`DistributionSession` (`Sources/MawClient/DistributionSession.swift`) is the terminal app's
session without its interface: it connects a `DaemonClient` of its own, opens a session on the
default or a named distribution, and runs the login shell there on a pseudo-terminal with
`GuestAgentClient` and `GuestProcess`. It closes its connection, and so releases the lease, on
every ending:

| How the session ends | `Ending` |
|----------------------|----------|
| The shell exits | `exited(ExitStatus)` |
| The machine stops (`maw --terminate`, `maw --shutdown`, a crash) | `failed(machineStopped)` |
| The guest connection ends, and the daemon gives no reason within 1 second | `failed(sessionConnectionEnded)` |
| The daemon exits or closes the connection | `failed(daemonConnectionLost)` |
| The agent fails | `failed(guestAgentFailed)` |
| The session cannot open | `failed` with the error of connecting, opening, or starting the shell |
| `hangUp()`, also while the session opens | `hungUp`, which reports nothing |

`hangUp()` closes the guest connection, so that the agent sends the shell SIGHUP, and the
daemon connection, so that the lease ends at once and the machine's idle timer starts. `maw`
reports its sessions' endings through the same code (`SessionEnding`).

The app's `LinuxSession` calls `hangUp()` when its pane, tab, or window closes and when the app
quits. It shows a failure in the pane as `maw` prints it (`runtimeErrorText` in `MawClient`),
except that where maw's suggestion names a step that does not apply in a pane, such as running
the command again, it words its own (`LinuxSession.suggestion(for:)`); the pane then offers a
new session. A new tab of the default distribution opens the local shell instead, with a
one-line notice, only on `noDistributionInstalled` and `daemonNotInstalled`.
A new tab of a named distribution (`distribution:<name>`) that the daemon reports as
`distributionNotInstalled` opens the default distribution instead, and its pane names both
distributions in a one-line notice; the default distribution then falls back as above.

Outside sessions, the app's `DaemonDistributions`
(`App/MawTerminalKit/Sources/MawTerminalKit/Distributions/Distributions.swift`) sends
`listDistributions`, `status`, `setDefault`, and `terminate` for its profiles and its
distributions screen. Each request connects a `DaemonClient` of its own and closes it once the
answer arrives. While at least one window shows the distributions screen, the app also holds one
connection that repeats `watchDistributions`, and closes it when no window shows the screen, so
that otherwise it holds no connection that would keep the daemon from its idle exit. The app
reads the list when a menu, the palette, or the settings open while no window shows the screen,
and never polls.

## Peer validation

The daemon accepts a connection only if both checks pass (`XPCServiceListener`):

1. **Same user.** `xpc_connection_get_euid` of the peer equals the daemon's effective user.
2. **Code signature.** The peer satisfies the code signing requirement
   (`PeerRequirement.codeSigningRequirement`):

   ```
   identifier "dev.maw.maw" or identifier "dev.maw.mawd" or identifier "dev.maw.app"
   ```

   It is set with `xpc_connection_set_peer_code_signing_requirement` before the connection is
   activated, and libxpc checks every message against it. `mawd` is included because
   `mawd uninstall` asks the daemon to stop its machines, and `dev.maw.app` is the terminal
   app.

`scripts/sign-dev.sh` signs the development builds of `maw` and `mawd` ad hoc with their
identifiers. A plain
`swift build` relinks them with a signature whose identifier is derived from the file name,
such as `maw-5555…`, which the daemon rejects. Because a rejected client sees only an
interrupted connection, `DaemonClient` checks its own identifier first and reports
`clientSignatureRejected`.

### What the requirement protects against

With ad-hoc signing, the identifier requirement guards against accidents, not against a
malicious process: any local program can be signed ad hoc with any identifier, so it can claim
`dev.maw.maw`. It keeps unrelated or stale builds, such as a `maw` relinked by `swift build`,
from driving the daemon. Until phase 13 signs with a team identifier, the same-user check is
the effective boundary: only processes of the user who owns the daemon, who can already run
`mawd` and its virtual machines directly, can use it.

### Tightening in phase 13

Phase 13 signs the executables with a Developer ID. The requirement then names the team as
well, which only Apple's certificate chain can satisfy:

```
anchor apple generic and certificate leaf[subject.OU] = "<TEAM ID>" and
(identifier "dev.maw.maw" or identifier "dev.maw.mawd" or identifier "dev.maw.app")
```

### The terminal app

Xcode signs the app with its bundle identifier, `dev.maw.app` (`App/project.yml`), and a
development build is signed ad hoc as well. `codesign -dv` reports `Identifier=dev.maw.app` for
the bundle and its main executable. The Debug build puts the code in
`Contents/MacOS/maw.debug.dylib`, whose identifier is `maw.debug`; that does not matter, because
libxpc evaluates the requirement against the process's main executable. The app is not
sandboxed, so it can look up the daemon's Mach service. As for `maw`, the same-user check stays
the boundary until phase 13.

## Log files

| File | Content |
|------|---------|
| `~/Library/Logs/maw/mawd.log` | The daemon's own log: start, machines starting and stopping and why, sessions opened and released, errors. launchd sends the daemon's standard output and error here. |
| `~/Library/Logs/maw/<machine>.log` | One machine's console, with the daemon's notes, including how each shutdown went. |
| `~/Library/Logs/maw/install/<name>.log` | The console of the machine that provisioned `<name>`, from its last installation attempt. Earlier builds wrote `install-<name>.log`; those files stay where they are. |
| `~/Library/Logs/maw/export/<name>.log` | The console of the machine that exported `<name>`, from its last export. |
| `~/Library/Logs/maw/debug-boot-console.log` | The console of the machine that `mawd debug-boot` boots, without the daemon. |

Each of these files has a limit of 10 MiB (`MawPaths.logSizeLimit`). A file that has reached it is
renamed to `<file>.1`, such as `mawd.log.1`, which replaces an older one, and a new file begins,
so that a log and its older file together take little more than 20 MiB. A `mawd.log` that an
earlier build let grow beyond that keeps its size as `mawd.log.1` until the next new file begins.
The new file is created first, as `<file>.new`: if that fails, both files stay as they are.

A console's log is checked when its machine starts and before each output is written (`LogFile` in
`Sources/MawVirtualization/Console.swift`). While no new file can begin, the machine runs and its
output is not logged. A symbolic link or a named pipe in place of a console's log is removed, so
that no output goes to a link's target and no start waits for a pipe's reader. Only the console's
own file becomes `<file>.1`: what else has its name when the new file begins makes way for it, and
a folder keeps the new file from beginning. A link in place of the directory `install` or `export`
is refused, also when a log is to be deleted; the log directory itself may be a link, unless it has
one of these names.

The daemon does this for `mawd.log` itself (`DaemonLogFile`), because launchd opens the file only
when it starts the daemon, and never looks at its size:

- It checks the size at its start and before each line, and renames the file only if its standard
  error is the `mawd.log` of its own log directory, by device and inode, so never when it runs in
  a terminal.
- It creates the new file for appending, with the mode of the old one, and puts it in place of its
  standard output and standard error. One lock covers the check, the renames, and the write, so
  that no line is lost, split, or out of order.
- If no new file can begin, the daemon goes on with the full one under its old name. A line that
  cannot be written, as on a full disk, is dropped, and the daemon goes on. It says so once for
  each of the two in the unified log, which has every line as well.

The daemon also logs to the unified log, subsystem `dev.maw`, categories `daemon` and `xpc`:

```sh
log stream --predicate 'subsystem == "dev.maw"'
```

## Testing without the installed daemon

`scripts/integration-test.sh` registers a second daemon with the hidden options of
`mawd install`: the label and Mach service `dev.maw.mawd.integration-test`, logs in a temporary
directory, a machine idle timeout of 3 seconds, and a settings file in that directory, which
the tests write. With `MAW_TEST_KERNEL_DIRECTORY`, that daemon and `mawd debug-boot` start the guest
files of that directory instead of the installed ones. It sets `MAW_DAEMON_LABEL` so that the
`maw` processes of the tests connect to it, and removes the agent when it exits, also when a
test fails or the script is interrupted. `MAW_DAEMON_LABEL` is not meant for users.

Without arguments, the script runs the tests in the three groups of `scripts/test-groups.sh`,
each one test at a time, and then checks that every test ran in exactly one group ([decision
record 0018](decisions/0018-test-groups.md)). Arguments, such as `--filter`, are passed to a
single `swift test` instead, without the groups and the check.

The script fails the run if a boot of any machine started the guest agent more than once,
according to the console logs: each boot starts it once, and a second start means that it
exited and ended every session it served. When a test fails, the agent restarted, or the run
left something behind, the script saves the agent's journal from the test distribution into
the test daemon's log directory, keeps that directory with the daemon's log and every console
log, and prints its path. Otherwise it deletes it.

## Known limitations

[docs/known-limitations.md](known-limitations.md) lists every deferred item, with its phase.

- A connection that arrives while an idle daemon is exiting is interrupted, and the command
  fails with `daemonUnreachable`; running it again starts a new daemon. The window is the time
  between the idle decision and the process's exit.
- launchd starts a job at most once every 10 seconds (the default `ThrottleInterval`). When the
  daemon ends within 10 seconds of its start, for example because it was killed or crashed,
  the next command waits up to the rest of those 10 seconds. A daemon that exits after its
  idle timeout is not affected.
- The daemon does not detect that a client of the same interface version comes from another
  build. `hello` carries the client's maw version, and the daemon logs a difference.
- A distribution's machine and its console log are named after the distribution. The installer
  refuses the names `initramfs`, `mawd`, and `debug-boot-console`, in any case, whose console
  logs would be the initramfs machine's, the daemon's, or `mawd debug-boot`'s log files.
- maw has no command to repair a distribution whose root file system failed its check. The
  disk image stays where it is, unchanged except for what `e2fsck -p` repaired before it
  stopped, and a repair needs e2fsck from a Linux system, run on a copy. No phase owns such a
  command yet ([known limitations](known-limitations.md#no-phase-yet)). It would boot the
  initramfs machine with the disk attached, as the installer does, and run e2fsck interactively
  or with `-y` after the user has made a copy.
- A session's connection can end on the host's side while the guest's side stays open.
  Virtualization.framework did this, rarely, to connections that the agent dials: in phase 05's
  integration runs, one running session's connection ended in the middle of a frame, and in
  bursts of 64 sessions a connection that the daemon had accepted was reset (Part 5a of pull
  request #19 records the evidence; the cause is not established).
  - **What the user sees.** `maw` prints `sessionConnectionEnded`: the connection to the
    session ended unexpectedly, the output may be incomplete, and the command may still be
    running. The output received before the end stays printed, and a terminal is restored
    first. If the daemon reports within a second that the machine stopped, the error is
    `machineStopped` instead, as for any session whose machine stops.
  - **The command keeps running.** The agent never learns that the host has gone, so it does
    not send the command SIGHUP. The machine's idle stop counts only the daemon's leases
    (`MachineRegistry.scheduleIdleStopIfUnused`), and the lease ends when `maw` exits, so the
    command does not keep the machine running: it runs until the machine stops, 60 seconds
    after its last session ends (`DaemonTimeouts.machineIdle`), later while other sessions keep
    the machine running, or until the user ends it: with `kill` through `maw -e`, with
    `maw --terminate <name>`, which stops that distribution only and which the message
    suggests, or with `maw --shutdown`, which stops every running distribution.
  - **The exit status is 1**, the status of every runtime error (`CommandFailure`), which cannot
    be told apart from a command that itself exits with 1.
  - **Phase 12b, a mitigation; both options change the protocol.**
    - **The client asks the daemon to end the session in the guest.** On an unexpected end,
      `maw` asks the daemon, over XPC, to have the agent end that session's process, for
      example with a new request on a host-opened connection that names the session. It acts
      at once, but only when `maw` sees the end and the daemon still answers, and it needs a
      way to name a session to the agent.
    - **Session connections carry a keepalive.** The host sends a small frame at an interval,
      and the agent treats a connection that has carried none for several intervals as a dead
      host and hangs up the command, as it does when the host closes. It works whatever the
      client does, but it detects the end only after the timeout, adds traffic to every idle
      session, and must not mistake a `maw` that Ctrl-Z stopped for a dead host.
