# 0025: A process in a distribution runs programs on the Mac through the agent and mawd

- Status: Accepted
- Date: 2026-11-28

## Context

Phase 09 ([prompt](../../prompts/09-interop.md)) lets a Linux process run a Mac program, as WSL
lets a Linux process run `notepad.exe`. Pull request A, which this record describes, adds Mac
commands: the launcher `mac <command>` and Mach-O executables under `/mnt/mac`, with their
standard streams, terminal, signals, and exit status, and a switch per distribution on the Mac.
Pull request B adds the clipboard and `open`, in decision record 0026.

The owner decided before the work began:

1. Interop is on for every distribution, installed or imported, with no action of the owner's.
2. A switch per distribution on the Mac, stored in `distro.json`, set through `maw`, and shown
   by `maw --list --verbose`. Phase 12 adds a global default in `.mawconfig` and the guest-side
   preference `[interop] enabled` in `/etc/maw.conf`; a switch inside the distribution is not a
   boundary, because guest root can change it.
3. Only guest root and the distribution's default user may ask. Processes in containers or in
   other user namespaces are refused.
4. A request may start any program on the Mac that the owner can run.
5. A Mac program is named in Linux through `mac <command>`, and Mach-O executables under
   `/mnt/mac` run directly through a `binfmt_misc` entry whose name begins with `maw-`. There
   is no share of the Mac's system directories, and the Mac's `PATH` is not appended to the
   guest's.
6. `mawd` starts every Mac program.
7. The Mac program's user is the owner. Its environment is fixed: `HOME`, `USER`, `LOGNAME`,
   `SHELL`, `TMPDIR`, and `LANG` from the daemon's environment, and
   `PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`;
   `TERM` from the guest only with a pseudo-terminal. Variables that the guest names in `MAWENV`
   are passed on unchanged, within the limits, and never replace one of the fixed set. After
   Part 1 the owner added: **when the daemon has no `LANG`, the fixed environment sets
   `LANG=en_US.UTF-8`.**
8. A guest working directory under `/mnt/mac` becomes the Mac path that it shares; one outside
   it becomes the Mac home directory, with a one-line notice.
9. Arguments reach the Mac program unchanged; `mawpath -m` translates a path by hand.
10. While the owner's session is locked or not on the console, clipboard and `open` requests
    are refused, and commands still run. Sleep belongs to phase 12.
11. `mawd.log` records one line per Mac program, rate-limited: the executable's name, the
    guest user ID, the process ID, the duration, and the exit status, and nothing else.

## What the platform does

Part 1 of the phase measured the platform on the owner's Mac (MacBook Pro, M1 Pro, macOS 27.0.1
`26A434`) on 2026-11-27 and 2026-11-28, with a throwaway build through the test daemon, on
test distributions from the cached image (Ubuntu 24.04, guest files of `main` at `eed86ea`).

- **The name `mac`.** No package in the image and no command on the default user's `PATH` is
  named `mac` (`dpkg -S`, `dpkg -l`, `apt-cache`, `command -v`, `compgen -c`; the image has no
  `apt-file`).
- **`binfmt_misc` today.** The image registers only `python3.12`, from
  `/usr/lib/binfmt.d/python3.12.conf`; it has no `WSLInterop.conf` and no `binfmt-support`.
  `systemd-binfmt.service` runs at boot (`ConditionDirectoryNotEmpty=|/run/binfmt.d` among
  others). An entry written to `register` directly was removed by `systemctl restart
  systemd-binfmt`; `systemctl stop` removed every entry; an entry from a file under
  `/run/binfmt.d` came back with every `start`. Whether such a file is applied at boot was not
  tested in Part 1, because the initramfs was not changed.
- **Recognizing Mach-O files.** The entry `:…:M::\xcf\xfa\xed\xfe\x0c\x00\x00\x01::…` matches
  a thin arm64 copy of `/usr/bin/true`. For universal files, the magic `ca fe ba be 00 00 00 00`
  with the mask `ff ff ff ff ff ff ff e0` admits architecture counts 0 to 31 and refuses a Java
  class file, whose next four bytes are its version, 45 or more (`Exec format error`). With the
  flags `P` and `F`, the interpreter receives `interpreter, <path>, <argv[0]>, <arguments>`;
  with `F` alone, `argv[0]` is lost. The path is passed as the caller gave it, relative or
  through a link. A Mach-O file copied to the guest's `/tmp` matches as well. Files under
  `/mnt/mac` keep their execute bit (the mount has `nosuid,nodev`). From `execve` to the
  interpreter: 127 µs for a guest ELF program, 251 µs for a Mach-O file under `/mnt/mac`,
  137 µs for one in `/tmp` (medians of five batches of 200).
- **Callers.** On a Unix socket, `SO_PEERCRED` reported user ID 1000 for a process in a user
  namespace that the default user made (`unshare --user --map-root-user`, root inside), and 0
  for a container-like process of root in the initial user namespace. Comparing every
  namespace of `/proc/<pid>/ns` (`user`, `mnt`, `pid`, `net`, `cgroup`, `uts`, `ipc`) with the
  agent's separated every case; `SO_PEERPIDFD` returned a pidfd in every case. The image has no
  Docker, podman, lxc, or systemd-nspawn; containers were made with `unshare` only.
- **The daemon's environment.** A LaunchAgent has `HOME`, `USER`, `LOGNAME`, `SHELL`,
  `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, `TMPDIR`, `__CF_USER_TEXT_ENCODING`, `SSH_AUTH_SOCK`,
  `XPC_FLAGS`, `XPC_SERVICE_NAME`, `OSLogRateLimit`, and no `LANG` or `LC_*`. Without `LANG`,
  `/usr/bin/pbcopy` stores valid UTF-8 as Mac OS Roman, so `echo ğ | mac pbcopy` would corrupt
  the clipboard; other locale-dependent programs see the C locale.
- **Spawning.** `posix_spawn` of `/usr/bin/true` to its exit took a median of 2 ms, at most
  3 ms, in 20 runs. A missing program gave `ENOENT`, a file without an execute bit `EACCES`. A
  pseudo-terminal on the Mac gave the program `isatty` and its window size, before and after a
  resize.
- **Signals.** The daemon ignores SIGTERM, SIGINT, and SIGHUP (`SignalMonitor`). A program
  spawned with `POSIX_SPAWN_SETSIGDEF` but no signal set inherited those ignored dispositions,
  and SIGTERM did not end it.
- **Lifetime.** Mac programs that the daemon started, in its process group or in a session of
  their own, outlived `maw --terminate` and the daemon's exit, reparented to launchd.
- **Bytes.** A connection that the agent dials, given to a Mac program, is a socket to it
  (`isatty` false). 1 GiB from the guest to a Mac `/bin/cat` through the agent's relay, with the
  Mac side half-closed and the guest closing at once after its last write, lost its last
  212,992 to 237,568 bytes in 5 of 5 runs; waiting 1 s, waiting for the Mac's byte count
  (510.8 MB/s), or dialing directly (590.7 and 656.1 MB/s) delivered everything. 1 GiB from a
  Mac `/bin/cat` to the guest arrived intact, as the program's standard output directly
  (313.7 MB/s) and through a copy in the daemon (319.1 MB/s). `maw -e cat` carried 1 GiB at a
  median of 226.4 MB/s. The cause of the loss was verified on the branch `fix/forwarding-close`
  ([0023](0023-localhost-forwarding.md), "Correction of 2026-11-28"): Virtualization.framework
  drops a guest's half-close once data waits for the host, and discards data when the guest
  closes after the host has half-closed.
- **Dial-back setup** through the forwarding path, under load (battery, one-minute load average
  11.53): one connection, a median of 5 ms (slowest 22 ms); four at once, a median of 10 ms
  (slowest 20 ms).
- **Privacy questions.** When a Mac program that the daemon started (`/bin/cat ~/Documents`)
  read a protected folder, macOS named the daemon: the responsible process was `dev.maw.mawd`,
  and `cat` only the accessing process. With a new ad-hoc signed build, macOS asked again
  ("“mawd” would like to access files in your Documents folder."); with the build that the
  owner's answer belonged to, it applied the answer to the Mac program without a question. The
  open question blocked the program for more than 13 minutes, and stayed after the program and
  the daemon had gone.

Part 1's results for the clipboard, `open`, the screen lock, and the guest's tools for `open`
belong to pull request B and are recorded in decision record 0026.

## Decision

1. **The guest side is the agent's binary.** It is recognized by the last component of
   `argv[0]`, as `mawpath` is ([0022](0022-working-directory-and-logind.md)): `mac`, linked as
   `/usr/local/bin/mac` → `/run/maw/maw-agent` by the agent at its start in the way that it
   links `mawpath`, and `mac-exec`, the link `/run/maw/mac-exec` → `maw-agent` that the
   initramfs makes, as the `binfmt_misc` interpreter. It runs as the calling user and holds no
   privilege. No new guest executable is shipped. It is called the client below.

2. **The request's path.**

   ```
   client ──Unix socket /run/maw/interop.sock──▶ maw-agent ──interop channel──▶ mawd
      ▲                                               │                           │
      │  SCM_RIGHTS: one connection per stream        │ dials vsock 19802         │ InteropPolicy,
      └───────────────────────────────────────────────┘  with the daemon's nonces │ MacProgramHost
   ```

   - The client connects to the agent's Unix socket `/run/maw/interop.sock` (mode 0666,
     owned by root, under `/run/maw`). The agent checks the caller (decision 3) as soon as it
     accepts the connection, before it reads a byte, and refuses at once with a code.
   - The agent passes the request on the **interop channel**: a connection that the agent
     dialed, which the daemon opens through the dial-back of
     [0017](0017-dial-back-for-sessions.md) with the request `interop`, as the forwarding and
     DNS channels are opened ([0023](0023-localhost-forwarding.md),
     [0024](0024-dns-through-the-mac.md)). It carries only control messages, does not take one
     of the agent's 64 session slots, and is opened again 1 second after it ends while the
     machine runs.
   - The daemon decides (decision 6), registers one nonce per stream with a third
     `DialBackGate`, on vsock port **19802** (`AgentProtocol.interopStreamPort`, `0x4D5A`),
     with budgets of its own, and answers with the nonces.
   - The agent dials 19802 once per stream from a source port below 1024, sends the nonce
     frame first, and passes each connection to the client with `SCM_RIGHTS`. A dial that
     `connect` ends with ECONNRESET, before any byte is sent, is repeated up to four times, 10
     to 80 ms apart; the nonce is still unused. In bursts of 20 Mac programs in the background,
     Virtualization.framework reset 342 of 4,809 connections from a source port bound again
     within 20 ms of its last connection, and none of 10,361 from one bound later; most never
     reached the gate, and some were reset after the nonce had been written, so that the
     program was refused after 5 seconds. The agent therefore rotates its source ports (0017).
     Why the framework resets such a connection is not known.
   - The client relays its own standard input, output, and error; the daemon relays each
     stream to a pipe or a pseudo-terminal of the Mac program's. The daemon starts the program
     once every stream has arrived, and reports its start and its end on the channel.

   Every connection that carries a Mac program's bytes is one that the agent dialed; the
   daemon opens none (0017). The agent copies no byte: the client, which runs as the calling
   user, does, so that the work is the caller's and the agent stays small. One connection per
   stream, rather than one per program, lets each stream's transport block only that stream: a
   Mac program whose standard output the guest does not read blocks only itself, and standard
   error, signals, and other programs go on. Carrying all three on one connection would need a
   window per stream, as [0016](0016-input-window.md) built for input.

3. **The bytes are framed byte streams** (docs/protocol.md, "Framed byte streams"; 0023,
   "Correction of 2026-11-28"). After the nonce frame, each direction of a stream's connection
   carries `streamData` frames and one `streamEnd` frame; the connection's own half-close is
   never used; the daemon closes the connection once both ends have passed, and the guest
   waits for that close for as long as its send queue shrinks. A direction that a stream does
   not use, such as the Mac-to-guest direction of standard input, carries its `streamEnd` at
   once. A connection that ends before its `streamEnd` is a failure that the receiver reports,
   never a complete end ("Correction of 2026-12-19" defines how the client in the guest reports
   it). The daemon copies both directions, between the stream and a pipe or a
   pseudo-terminal that it owns, rather than giving the Mac program the connection: the guest's
   input needs the copy for its in-band end, the copy cost nothing measurable for output
   (319.1 against 313.7 MB/s), one mechanism serves both directions, and the Mac program sees
   pipes, as a Linux program in a pipeline does, rather than a socket. `ByteRelay` gains a plain
   side for pipes and for descriptors that the client inherited: the end of a direction closes
   the pipe's end instead of `shutdown(2)`, and the client never sets `O_NONBLOCK` on an
   inherited descriptor, which the shell shares. **The client's reader of an inherited
   descriptor waits in `poll(2)` on it and on a wake pipe**, which the client writes when the
   Mac program has ended (`finishSending()`) and when the relay aborts. A terminal's input has
   no end of its own, so that reader must be told to stop after every program. The first
   version only set a flag and let the reader see it at its next 100 ms poll timeout, which the
   guest delivered 10 to 20 ms late: a warm `mac /usr/bin/true` typed into a shell took about
   120 ms in terminal mode, and in pipe mode with standard input the terminal, against 4.3 ms
   with standard input from /dev/null, while the daemon logged 2 to 4 ms for each run. In the
   same guest, `sleep 0.1` took a median of 109 ms and a 100 ms `poll(2)` about 30 ms more than
   asked, while waits that an event ends were not late.

4. **Terminal mode and pipe mode.**
   - **Terminal mode** when the guest's standard input and standard output are both
     terminals and the client's process group is the terminal's foreground group: the Mac
     program gets one pseudo-terminal on the Mac as its standard input and
     output, and as its standard error when the guest's standard error is a terminal too,
     otherwise a stream of its own. The client puts its terminal into raw mode, restores it at
     its exit and before it stops, sends the window size at the start and on SIGWINCH, and sends
     `TERM`. Ctrl-C, Ctrl-Z, and Ctrl-\ are bytes that the Mac's terminal turns into signals for
     its foreground process group, as in ssh and `maw`. Interactive programs such as
     `/usr/bin/top` and `/usr/bin/vim` work.
   - **Pipe mode** otherwise: each standard stream is a stream of its own, except that standard
     output and standard error share one when they are the same open file (the same device and
     inode), so that `2>&1` keeps their order. The guest's terminal is left as it is, so Ctrl-C
     there still reaches every process of a Linux pipeline; the client forwards the signals that
     it receives.
   - **In the background**, as `mac /bin/echo 1 &` in an interactive shell, the client runs in
     pipe mode and never changes the terminal's settings. No client reads a terminal outside
     the foreground, although `poll(2)` reports the shell's input there too: a program runs to
     its end whatever is typed. The first versions chose terminal mode there, which the kernel
     stopped by SIGTTOU at `tcsetattr`, and then read typed input, which it stopped by SIGTTIN.
     A client in terminal mode that `bg` continues makes the terminal raw again once `fg` gives
     it back; one started in the background stays in pipe mode. **The cost:** a Mac program
     that reads the terminal in the background waits until `fg`, where a Linux program would
     stop by SIGTTIN, so `jobs` shows it running.
   - This is ssh's rule for interactive sessions. **The cost:** a Mac program sees a terminal
     only in terminal mode, so `echo x | mac ls` lists one name per line, as `ls | cat` does,
     although the guest's standard output is a terminal.

5. **The `binfmt_misc` entries.** The initramfs runs `maw-agent binfmt-entries
   /sysroot/run/binfmt.d` before `switch_root`, which writes `maw-macos.conf`:

   ```
   :maw-macho-arm64:M::\xcf\xfa\xed\xfe\x0c\x00\x00\x01::/run/maw/mac-exec:PF
   :maw-macho-universal:M::\xca\xfe\xba\xbe\x00\x00\x00\x00:\xff\xff\xff\xff\xff\xff\xff\xe0:/run/maw/mac-exec:PF
   ```

   The distribution's systemd-binfmt registers them at boot and again at every start, so a
   restart keeps them; `systemctl stop systemd-binfmt` removes them until the next start, and
   `mac` does not depend on them. maw never writes to `register` or `status`, never writes `-1`
   to an entry, and never sets `C`, so the interpreter runs with the caller's credentials. `P`
   keeps the caller's `argv[0]`, and `F` opens the interpreter at registration, so that the
   entries match in other mount namespaces too, whose callers the agent then refuses. The
   client resolves the path that it receives with `realpath`; a file outside `/mnt/mac`, or
   while the share is not mounted, is refused with a message, because it has no Mac path. Thin
   x86_64 Mach-O files and 64-bit fat headers (`0xcafebabf`) are not recognized; `mac` runs
   them by their Mac path.

   **For phase 10.** Phase 10 did so, with the flags `P` and `F` and not Apple's `C`
   ([0028](0028-rosetta.md)). Rosetta's entry for x86_64 ELF executables is registered in the same
   place: an entry of its own in the list that `maw-agent binfmt-entries` writes
   (`BinfmtEntry` in `MawCore`), in a file of its own under `/run/binfmt.d`, written at the
   same point of `Guest/initramfs/init`, with its own name and flags (Apple's uses `C`, `P`,
   and `F`). ELF and Mach-O magics cannot overlap; a unit test checks that no maw entry matches
   an ELF header.

6. **The policy.** `InteropPolicy` (`MawDaemonKit`), a pure type, decides each request from
   the distribution's switch, the caller's class that the agent reports (root or the default
   user), the machine's state, and the limits below. The agent refuses early what only it can
   see, the caller's user ID and namespaces; the daemon decides everything else, and checks the
   reported class again.

7. **The caller.** The agent admits user ID 0 and the default user's ID (`[user] default` in
   `/etc/maw.conf`, as sessions use it), and only if every namespace of the caller is the
   agent's: `user`, `mnt`, `pid`, `net`, `cgroup`, `uts`, `ipc`, and `time`. It reads them for
   the process ID from `SO_PEERCRED`, then checks through the pidfd from `SO_PEERPIDFD` that
   the process still lives, so that a process ID reused in between cannot pass. An admitted
   client has 2 seconds to send its request, and the socket admits at most 64 clients at once,
   so that no process can hold its places.

8. **Starting a Mac program.** `MacProgramHost` (`MawDaemonKit`), an actor, one per
   distribution's machine, created once the agent answers `info` and ended before the machine
   stops, however it stops. The initramfs machine and the provisioning machine of an
   installation, an export, or an import never get the interop channel or a host, as they never
   get the share.
   - **Pipe mode:** `posix_spawn` with `POSIX_SPAWN_SETSIGDEF` and a full signal set
     (`sigfillset`), `POSIX_SPAWN_SETSIGMASK` with an empty mask, `POSIX_SPAWN_SETPGROUP` with
     0, `POSIX_SPAWN_CLOEXEC_DEFAULT`, and `posix_spawn_file_actions_addchdir_np`.
   - **Terminal mode:** `posix_spawn` cannot give a program a controlling terminal on macOS: it
     runs its file actions before `POSIX_SPAWN_SETSID` and cannot call `TIOCSCTTY` (measured in
     phase 11b, docs/security.md). The daemon therefore uses `maw_spawn` (`CMawSystem`), whose
     child resets every signal disposition and clears the mask, starts a session, makes the
     pseudo-terminal its controlling terminal, and marks every descriptor above 2 close-on-exec,
     up to the soft `RLIMIT_NOFILE` capped at `kern.maxfilesperproc`.
   - The spawn call runs on a thread of its own: macOS can hold it while a privacy question is
     open, and then only that program waits.
   - `ENOENT` gives 127 in the guest, and `EACCES` and every other spawn error 126, with the
     Mac's reason.
   - A name without `/` is searched for in the fixed `PATH` by the daemon, as `execvp` does.
     The arguments, `argv[0]` included, are passed unchanged as a vector; no shell interprets
     them unless the program is a shell.

9. **The environment** (`MacEnvironment`, `MawCore`): `HOME`, `USER`, `LOGNAME`, `SHELL`, and
   `TMPDIR` from the daemon; `LANG` from the daemon, or `en_US.UTF-8` when it has none; the
   fixed `PATH`; `TERM` from the guest in terminal mode only; then the variables that the
   guest's `MAWENV` names (colon-separated names, as in `WSLENV`), with their guest values. A
   name of the fixed set or `TERM` in `MAWENV` is ignored, with a line on standard error; a name
   with a `WSLENV` flag (`/p`, `/l`, `/u`, `/w`) is refused, because paths are never translated.
   Nothing else of the daemon's environment passes.

10. **The working directory** (`MacPath.macPath(forGuestPath:)`, `MawCore`, the type that
    `mawpath` uses): the client sends its `getcwd()`; a path under `/mnt/mac` becomes the same
    path under the daemon's own home directory, and any other path the home directory, with a
    notice on standard error. `.`, `..`, empty components, and NUL are refused; names are passed as
    their bytes, without Unicode normalization.

11. **Signals and the exit status.** In pipe mode, the client forwards HUP, INT, QUIT, TERM,
    USR1, USR2, and ALRM by name, and TSTP, and CONT when the client continues. WINCH becomes
    a window size. The client ignores SIGPIPE: a
    write that fails ends that stream, and the Mac program then receives EPIPE or SIGPIPE on its
    pipe; the client then ends as "Correction of 2026-12-19" describes. The daemon signals the
    program's process group in pipe mode and the terminal's
    foreground process group in terminal mode. The exit status is the Mac program's code, or
    128 plus the Linux number of the signal that ended it, which the daemon sends by name.
    **When a signal ended the Mac program, the client ends itself by the same signal**, as sudo
    does: after it has restored the terminal, it sets the signal's default disposition,
    unblocks it, sets its core file limit to 0 so that no core file is written, and raises it.
    A Linux shell then sees its child end by the signal, as for a Linux program: `$?` is still
    128 plus the signal's number, and bash stops a loop such as
    `for i in 1 2 3; do mac sleep 100; done` at the first Ctrl-C, in both modes. A client that
    exited with status 130 instead, as the first version did, let the loop go on to its next
    iteration. A signal whose default disposition does not end a process leaves the client to
    exit with 128 plus its number. **When the Mac program stops**, by Ctrl-Z or otherwise, the
    daemon sends `macStopped`, and the client restores the terminal and stops itself by SIGTSTP:
    bash reports the job stopped with `$?` 148, as for a Linux `sleep`, and `bg` and `fg`
    continue both. macOS's `waitid` reports a stop even without `WSTOPPED`, so the daemon takes
    each stop with a call that never reaps (`WSTOPPED | WCONTINUED | WNOHANG`); the first version
    read the stop as the program's end, with "signal TSTP", and ended the program.

12. **The end of a Mac program.**
    - **Its process.** In pipe mode the program is the daemon's child. In terminal mode a
      monitor, the daemon's child forked by `maw_spawn`, leads the session, and the program is its
      child, leading a process group of its own in the terminal's foreground. A session's leader
      leads an orphaned group, for which macOS discards the terminal's SIGTSTP, so Ctrl-Z did
      nothing in the first version; sudo has a monitor for the same reason. The monitor holds only
      a pipe to the daemon, in which it tells each stop of the program with one byte. It never
      stops itself ("Correction of 2026-12-24"), and ends by the program's status or signal.
      Signals reach the program's group; `waitid` and the reap reach the monitor. The daemon and the
      guard reach the group, and end the monitor as well: another process may have stopped it, and
      at its end macOS sends SIGHUP to the terminal's foreground group, which also reaches a program
      that they may not signal, such as one that runs as root through `sudo`.
    - **Its exit.** The daemon keeps its child unreaped once it exits (`waitid` with
      `WNOWAIT`), so that its process ID cannot be reused. In pipe mode that is the
      program's own and its group's; in terminal mode it is the monitor's, which reaps the
      program at once (docs/known-limitations.md). The daemon waits for the program's output
      to end, or 250 ms after the exit if a descendant keeps it open, as the agent does for
      exec sessions; reports the exit; sends SIGHUP to what remains of the process group and
      SIGKILL 2 seconds later; reaps its child; and then ends the streams. An output that
      goes through a pipe still delivers what the pipe holds at that moment, however late
      the guest reads it, and then its `streamEnd`; the daemon closes the pipe once the
      client has ended its side too, at the latest as it exits, so that a descendant outside
      the group that writes later gets SIGPIPE ("Correction of 2026-12-25"). The output has
      ended once the daemon has written the `streamEnd` frame of each output direction. In
      terminal mode the same connection also carries the terminal's input, which the client
      ends only after `macExited`; the first version waited for the whole connection, and so
      cost every program in terminal mode the full 250 ms. **The signals also end the Mac
      program's background children** that stayed in its process group, such as those of
      `mac sh -c 'sleep 100 &'`, unlike on Linux, where they would go on.
    - **The guest process's end**, when the client ends or its connection to the agent
      closes: the agent sends `macEnd`, and the daemon sends SIGHUP to the process group, and
      in terminal mode to the terminal's foreground process group, as that of a shell's job, and
      SIGKILL 2 seconds later to each that has not ended by then ("Correction of 2026-12-26"). When
      a tab is closed, `mac` passes SIGHUP on first; a shell that ends at it has ended by itself.
    - **The machine's stop**, however it stops, the agent's restart, and the end of the
      channel: the same, for every Mac program of that machine. The stop does not wait for the
      2 seconds.
    - **The switch turned off:** the same, for every Mac program of that distribution. Unlike
      after the ends above, the clients still wait for an answer. A program that has exited but
      whose output the guest has not read is reaped at once, and its exit is still reported. A
      request that was accepted but whose streams have not arrived is refused with `switchedOff`,
      as are the clipboard and open requests in progress ([0026](0026-clipboard-and-open.md),
      decision 2).
    - **The daemon's exit, clean or a crash.** Before the first Mac program of its run, the
      daemon starts a guard, `mawd guard-mac-programs`, the same signed binary, in a session of
      its own, with a pipe as its standard input and `/dev/null` as its standard output and
      error, and no other descriptor of the daemon's. The daemon writes to the pipe the process ID
      and the start time of each Mac program, and in terminal mode of its monitor, as they start,
      and the ID again once they have been reaped; likewise the leader of a shell's job, while the
      daemon waits for that job to end. When the pipe reaches its end, because the daemon
      exited in any way, the guard checks each recorded process's start time in the kernel's process
      table (`sysctl` `KERN_PROC_PID`), sends SIGHUP to its process group, and SIGKILL 2 seconds
      later, then exits. It ignores SIGTERM, SIGINT, and SIGHUP. If it ends while the daemon runs,
      the daemon starts it again and sends the list again.
    - A Mac descendant that starts a session or a process group of its own escapes all of
      this, as one does on Linux with `setsid`.
    - **A program that runs as root**, as through `sudo`, gets none of these signals, nor those of
      its client: the daemon and the guard run as the owner, and macOS refuses them. In a terminal,
      the monitor's end hangs it up (above). Without one, it ends by itself, or by the close of its
      pipes, which follows the end of its client, its machine, or the daemon: its input ends, and
      its next write gives SIGPIPE. One that neither reads nor writes goes on. The switch alone
      closes nothing, because the client still waits for the exit. Until the program ends, it keeps
      its place among the 64, and its machine does not stop for idleness. This is by reading; no
      test runs `sudo`.

13. **The switch.** `maw --manage <Distro> --set-interop <true|false>`, after WSL's `wsl
    --manage <Distro> --set-sparse`, stores `interop` in `distro.json` (absent means on,
    decision 1; the schema version stays 2). Since phase 12, absent means `interop` in
    `~/.mawconfig`, `true` by default, and `--set-interop true` stores `true`, so that the
    distribution keeps it whatever the file says ([0029](0029-settings.md), decisions 5 and 6).
    It works on a stopped distribution without starting its machine. A change applies at once to
    new requests and needs no restart; turning the switch off also ends every running Mac program
    of that distribution and refuses its requests in progress (decision 12). `maw --list
    --verbose` shows an `INTEROP` column.

    An import starts the new distribution itself, right after registering it, so a switch
    afterwards would come after the archive's programs had run with interop on. `maw --import
    <name> <archive> --set-interop false` therefore has the daemon write `interop: false` into
    `distro.json` at the registration, and the import's first start already runs without
    interop. Without the option, interop is on (decision 1). The option records the owner's
    choice; it does not protect the Mac from the archive, whose programs, as root or as the
    default user, can turn interop on again by writing `distro.json` through `/mnt/mac`
    (security model, item 1).

14. **Logging.** When the exit of a Mac program is reported (decision 12), `mawd.log` records one
    line, such as
    `Ubuntu-24.04: mac: sw_vers uid 1000 pid 4211 ran 27 ms, exit 0`: the last component of
    the executable's path with control and format characters replaced, the guest user ID, the
    Mac process ID, the duration, and the exit code or the signal's name; a user that the agent
    did not name is `unknown`, never taken for root. A refusal records its code and the guest
    user ID. At most 20 lines per distribution per 10 seconds; beyond them, the count, logged
    when the window ends. Both are also written after the machine has stopped. A program that has
    not ended when the daemon itself exits gets no line; the guard ends it. Arguments, the
    environment, the working directory, the executable's full path, and the streams' bytes are
    never logged.

15. **The protocol and the interface.** The guest protocol becomes version 11: the request
    `interop`, the messages on its channel, and port 19802 ([docs/protocol.md](../protocol.md),
    "Interop"). The daemon interface becomes version 10: the request `setInterop`, its reply,
    and the `interop` field of each distribution in `listDistributions`
    ([docs/daemon.md](../daemon.md)). `mawd serve --without-interop`, a hidden option for the
    measurements, opens no interop channel; `mawd install` neither accepts nor writes it.

## Limits

| Limit | Value | Beyond it |
|---|---|---|
| Mac programs per distribution, each until its streams have ended | 64 | Refused: 126 |
| Starts per distribution, in the daemon | 100 per second, bursts of 200 | Refused: 126 |
| Starts waiting for their streams | the 19802 gate's 64 nonces, 1 to 3 per start | Refused: 126 (`busy`) |
| Clients of the agent's socket | 64 at once, beside the 64 session slots; 2 s for the request | Refused, or closed |
| The argument vector | 4,096 arguments and 256 KiB in all, valid UTF-8 | Refused: 126; nothing is cut |
| `MAWENV` | 64 names of `[A-Za-z_][A-Za-z0-9_]*`, 64 KiB of values | Refused: 126 |
| `TERM` | 64 bytes of `[A-Za-z0-9._+-]` | Refused: 126 |
| A window size | 1 to 65,535 rows and columns | A protocol violation closes the channel |
| A control message | the frame limit, 1 MiB | The client refuses before sending: 126 |
| Bytes held per stream | 128 KiB per direction in the daemon and in the client | The reading side waits |
| Signals | the protocol's names; one of each name pending per program | Another name: a protocol violation |
| Lines in `mawd.log` | 20 per distribution per 10 seconds | Counted, and the count logged |

## The security model

1. **The boundary is the Mac, not the distribution.** With interop on, every process that may
   ask (decision 7) runs any program that the owner can run (decision 4), as the owner, at
   once. A distribution was already as trusted as a program that the owner runs on the Mac
   ([0021](0021-mac-share.md): `/mnt/mac`, `~/Library/LaunchAgents`); interop removes the
   delay, not a barrier. The switch on the Mac (decision 2) expresses the owner's choice and
   stops guest processes that leave `distro.json` alone, but it is no boundary against guest
   root or the default user, who can write that file through `/mnt/mac`. Pull request 41's
   second security review found this: with the present share, decision 2's switch cannot hold
   against guest root ([known limitations](../known-limitations.md), phase 12).
2. **Who may ask.** Only the agent sees the caller. A user namespace made by the default user
   reports user ID 1000, and a rootful container 0 (Part 1); both are refused by the namespace
   comparison. Systemd services with private namespaces (`PrivateTmp=`, `ProtectSystem=`) and
   snap applications are refused as well. A default user's process that hands its connection to
   another process lends it the right to ask, which that user already has. Containers were made
   with `unshare` only; Docker was not available.
3. **The daemon decides.** Guest root can replace the agent and let any guest process, or a
   container, ask; it cannot pass the limits, and passes the switch only by writing
   `distro.json` (item 1).
4. **What a request cannot do.** Choose the Mac user; raise a privilege (maw adds no `sudo`, no
   authorization prompt, and no set-user-ID path, and never sets `C`); give the Mac program a
   descriptor of the daemon's; choose an address on which the daemon listens; change the
   daemon's state or settings; start a machine (the channel exists only while the machine
   runs); or reach a shell that it did not name.
5. **The Mac program's identity.** The owner, decision 9's environment, and decision 10's
   working directory. macOS counts the program as `mawd`'s: it uses the privacy permissions
   that the owner gave `mawd` (Files and Folders and any other), and a question that it causes
   names `mawd`, which the owner may take for maw itself. An open question blocks the program,
   and the guest process, until it is answered.
6. **Paths.** Only the working directory and `mac-exec`'s path are used as Mac paths, and both
   are computed from the daemon's own home directory from a path under `/mnt/mac`. No Mac path
   that the guest supplies is used.
7. **Executables that the guest writes** under `/mnt/mac` carry no quarantine attribute and run
   without a Gatekeeper check, through the entries or `mac`. The guest could already make the
   owner run them through `~/Library/LaunchAgents`.
8. **A locked, switched-out, or sleeping Mac.** Commands run while the owner's session is
   locked or switched out (decision 10). Phase 12 measured a sleep of seven minutes with four
   dark wakes ([0030](0030-guest-settings-and-lifecycle.md), Context): a running
   `mac /bin/sleep 600`, a `mac /bin/sleep 3` always in flight, and a loop of
   `mac /usr/bin/true` went on across the sleep, its dark wakes, and the wake, and no request
   failed. The machine runs during a dark wake, so a request is answered then or after the wake.
9. **The end.** No Mac program outlives the guest process that started it, its machine, or the
   daemon, except a descendant that leaves its process group.
10. **The tests' Mac programs.** The integration tests start only the programs that Part 1
    named, `/usr/bin/true`, `/bin/echo`, `/bin/cat`, `/usr/bin/env`, `/bin/pwd`, `/bin/sleep`,
    and `/usr/bin/sw_vers`, copies of them in the run's own directory, and, added with the
    owner's approval for pull request A, `/bin/stty size`, which only reads the terminal's
    window size, and `/usr/bin/false`, which the prompt's integration tests name. They never read a protected folder and never cause a privacy question.

## The owner's official runs

Both runs were taken by the owner with `caffeinate -dims scripts/measure-interop.sh` under the
conditions in the script, after a restart and on AC power, through the test daemon, on the Mac
described above. Each measurement ran 5 times; a figure is the median of the 5, with the
slowest in parentheses where the owner reported it. Nothing was left behind in either run.

**Run 1:** commit `3079636`, guest files of `cd56c12` (Guest run 46204331971), a one-minute
load average of 1.54 at the start. `measuresAWarmMacTrue` failed: its parser split a terminal's
lines on CR and on LF separately, which Swift reads as one `Character` when they come together,
and so found none of the 20 timings that the output held. Those timings put terminal mode at
116.6 to 127.1 ms, a median of about 121 ms, against about 4.3 ms in pipe mode. The cause was
the client's reader of the terminal's input, which saw the program's end only at its next
100 ms poll timeout, which the guest delivered late ("Decision", item 3); the wake pipe and the parser
were fixed before run 2.

**Run 2:** commit `3012919`, guest files of `4948960` (Guest run 46251437578), a one-minute
load average of 1.69 at the start. Every measurement passed. These figures are the official
ones.

| Measurement | Target | Run 2 | Run 1 |
|---|---|---|---|
| A warm `mac /usr/bin/true` in pipe mode, median of 20 per run | under 30 ms | 4.014 ms (4.604 ms): met | about 4.3 ms |
| A warm `mac /usr/bin/true` in terminal mode, typed into a shell, median of 20 per run | under 30 ms | 6.556 ms (6.629 ms): met | about 121 ms: not met; the measurement failed |
| A copy of `/usr/bin/true` under `/mnt/mac` through `binfmt_misc`, against `mac /usr/bin/true` in the same runs | report | 4.606 ms (4.761 ms) against 4.151 ms, so 0.455 ms | 4.714 ms (5.139 ms) against 4.310 ms, so 0.404 ms |
| 1 GiB through a Mac `/bin/cat`, guest to guest, against `maw -e cat`, Mac to guest to Mac | report | 243.470 MB/s (238.386 MB/s) against 235.700 MB/s (226.835 MB/s) | 243.485 MB/s (238.632 MB/s) against 237.412 MB/s (226.592 MB/s) |
| The agent's CPU time per minute on an idle machine, against `mawd serve --without-interop` | report | 100 ms (110 ms) against 90 ms (90 ms), so 10 ms | 100 ms against 100 ms, so 0 ms |
| Cold start to a prompt, against `mawd serve --without-interop` | adds under 20 ms | 875.503 ms against 879.204 ms, so -4 ms: met | 876.833 ms against 879.489 ms, so -3 ms: met |

The agent's CPU time is read from `/proc/<pid>/stat` in clock ticks of 10 ms (`USER_HZ` is 100),
so every value is a multiple of 10 ms, and a difference of 10 ms, as in run 2, is one tick: the
measurement's resolution. Run 1 gave 0 ms for the same difference.

## Development runs

Development runs, not official ones. The first was run once with `caffeinate -dims
scripts/measure-interop.sh`, after the full integration run passed at commit `744a6f4` with its
guest files (Guest run 46261944871), on AC power and without a restart, with a one-minute load
average of 1.83 at the start (2.50 and 2.47 over 5 and 15 minutes). It checks that the
corrections of both reviews, made after run 2, did not change the figures. Nothing was left
behind. The second ran the same way after the full integration run passed at `2f1eeac` with its
guest files (Guest run 46289735556), at a load average of 1.85 (2.68 and 2.56), after the
monitor of decision 12 and the corrections of the owner's checks of `744a6f4`. The third ran
at `4a9f989`, the pull request's final head, with its guest files (Guest run 46317348943), at
a load average of 1.91 (2.31 and 2.26). The figures are medians of 5 runs, with the slowest
in parentheses.

| Measurement | Target | First, at `744a6f4` | Second, at `2f1eeac` | Third, at `4a9f989` | Official run 2 |
|---|---|---|---|---|---|
| A warm `mac /usr/bin/true` in pipe mode | under 30 ms | 3.958 ms (4.267 ms): met | 4.033 ms (4.356 ms): met | 4.038 ms (4.143 ms): met | 4.014 ms |
| A warm `mac /usr/bin/true` in terminal mode | under 30 ms | 6.236 ms (7.545 ms): met | 7.087 ms (8.034 ms): met | 7.171 ms (7.194 ms): met | 6.556 ms |
| A copy of `/usr/bin/true` under `/mnt/mac` through `binfmt_misc`, against `mac /usr/bin/true` in the same runs | report | 4.492 ms (4.506 ms) against 3.965 ms, so 0.527 ms | 4.486 ms (4.515 ms) against 4.035 ms, so 0.451 ms | 4.567 ms (4.576 ms) against 4.027 ms, so 0.540 ms | 4.606 ms against 4.151 ms, so 0.455 ms |
| 1 GiB through a Mac `/bin/cat`, against `maw -e cat` | report | 243.848 MB/s (242.986 MB/s) against 236.958 MB/s (235.766 MB/s) | 246.677 MB/s (243.737 MB/s) against 238.518 MB/s (237.587 MB/s) | 243.338 MB/s (238.200 MB/s) against 235.267 MB/s (229.513 MB/s) | 243.470 MB/s against 235.700 MB/s |
| The agent's CPU time per minute on an idle machine, against `mawd serve --without-interop` | report | 100 ms (120 ms) against 110 ms (110 ms), so -10 ms | 90 ms (110 ms) against 100 ms (110 ms), so -10 ms | 80 ms (120 ms) against 80 ms (100 ms), so 0 ms | 100 ms against 90 ms, so 10 ms |
| Cold start to a prompt, against `mawd serve --without-interop` | adds under 20 ms | 844.153 ms against 851.079 ms, so -7 ms: met | 830.653 ms against 872.778 ms, so -42 ms: met | 866.238 ms against 871.905 ms, so -6 ms: met | 875.503 ms against 879.204 ms, so -4 ms |

Every row of `mac /usr/bin/true` is within 0.4 ms of run 2, and each throughput within 1%.
Interop's addition to the agent's idle CPU time differs from run 2's by 20 ms, two ticks. The
owner kept official run 2: the difference comes from the baseline without interop, 110 ms
against 90 ms, at the measurement's 10 ms resolution, while the figure with interop was 100 ms in
both runs. For later development runs the limit of this row is 20 ms.

The second run is within every limit: each row of `mac /usr/bin/true` within 1 ms of run 2, the
largest 0.531 ms in terminal mode, whose start now includes the monitor's fork, a share that was
not measured; each throughput within 5%, the largest 1.3%; interop's addition to the idle CPU time 20 ms from run 2's, the limit; and the cold
start's addition under 20 ms, with one run with interop at 1,008 ms. The third, after the
redial, the rotated source ports, and the reviews' corrections, is within every limit as well:
0.615 ms in terminal mode, at most 0.2% in throughput, 10 ms in the idle CPU row, and -6 ms
added to the cold start.

## Consequences

- A distribution's processes can run Mac programs as the owner from its first boot, an
  imported archive's included. `--set-interop false` on the import turns Mac programs off,
  but the archive's programs, as root or as the default user, can turn them on again by writing
  `distro.json` through `/mnt/mac`; importing an archive remains running its programs on the
  Mac as the owner ([docs/security.md](../security.md)).
- `mac`, the entries, and the agent's socket exist only while the machine runs; the link
  `/usr/local/bin/mac` stays on the disk and dangles while the distribution does not run, as
  `mawpath` does.
- A Mac program sees a terminal only in terminal mode (decision 4).
- A Mac program's background children in its process group end when it does (decision 12).
- An unsigned arm64 Mach-O file, which macOS kills at its start, ends with status 137 (128 plus
  SIGKILL's Linux number), and so does a copy of some of macOS's own programs, such as
  `/bin/echo`, which macOS refuses to run from another place; a copy of `/usr/bin/true` runs
  (first integration run, 2026-11-29).
- Every rebuild of `mawd` with ad-hoc signing makes macOS ask again for the folders that a Mac
  program reads, as for `/mnt/mac` ([0021](0021-mac-share.md)).
- The behavior relied on was measured on macOS 27.0.1 on one M1 Pro; macOS 14 to 26 are
  untested.

## Correction of 2026-12-19

The code review of the branch `fix/byte-relay-end-race` found that decision 3's rule, that the
receiver reports a connection that ends before its `streamEnd`, did not hold for the client in
the guest, and the branch `fix/mac-output-cut-short` corrects it. Decision 3 defines no exit
statuses; this correction defines them. The figures below were taken through the test daemon
on the Mac described above, macOS 27.0.1, on battery power.

**The defect.** The client did not look at how the relays of the program's output ended, so
output that it could not write ended with the Mac program's status and no message. With
`main`'s code (`f842a70`) and the guest files of its Guest run 50461867264, 3 of 3 times each:

- `mac /bin/echo hi > /dev/full` exited with 0, and so did the same command with standard
  error also into `/dev/full`.
- `pbpaste > /dev/full` exited with 0 for a short text, which the daemon had sent in full
  before the write failed, and with 126 and "the Mac cannot be reached from this distribution
  right now" for a text of 4 MiB, which the daemon could not send.
- In `{ sleep 1; mac /bin/echo hi; } | { exec <&-; sleep 3; }`, the Mac program wrote into its
  pipe in time and exited with 0, and `mac` exited with 0 although its reader had gone.

A Mac program that writes after the reader has gone already ended by SIGPIPE, and `mac` by the
same signal (decision 11): `yes | mac /bin/cat | head -n 1` printed `y`, and bash's
`PIPESTATUS` showed 141 for `mac`.

**The decision.** The relay records the `errno` of a write to Linux that fails, before it
resets the stream (`ByteRelay.plainWriteError`), and whether the host's end of the stream
arrived (`ByteRelay.receivedEnd`). The client looks at the streams that carry output, and never
at standard input, which the daemon resets once the program has gone. Once the program and
every relay have ended, the first such stream whose write to Linux failed decides how the
client ends (`MacClient.ending(after:cut:command:failure:)`), and failing that, the first whose
relay aborted before the host's end arrived, or could not start. A relay that aborted only
after the host's end arrived had passed on all of the output, so it is no cut.

1. **A reader that has gone** (`EPIPE`): the client ends by SIGPIPE, without a message, as a
   Linux program that writes to the pipe does. A shell's `$?` is 141.
2. **Any other cut**, such as a full disk or output of which not all arrived: the client prints
   one line on standard error, such as `mac: standard output was cut short: No space left on
   device`, and ends with status 255 for `mac` and 1 for `pbpaste`, the status of its other
   failures ([0026](0026-clipboard-and-open.md), decision 6), when the program succeeded, and
   with the program's own status when it failed. A program that still wrote when the client
   reset its stream ends by SIGPIPE: it did not fail itself, and the client ends with 255.
   Without a writable standard error, the line is lost, and the status still shows the failure.
3. **A program that a signal ended** ends the client by that signal in both cases, except for
   the SIGPIPE of item 2, as decision 11 requires, so that Ctrl-C still stops a shell's loop.

A closed standard stream stays `/dev/null` for the program
([security model](../security.md), "Closed standard streams"): what the program writes there
is discarded, which is no cut.

**A terminal's input after the program.** In terminal mode, one stream carries both the
program's output and the keys typed. On macOS 27.0.1, a write to a pseudo-terminal's primary
side fails with EIO once the program has closed its terminal, and the daemon's relay aborted on
that failure: a key that reached it between the program's end and the client's own end reset
the stream, and output that the relay had read but not yet sent was lost. The daemon's relay
now drops such keys, which no program can read, and the output goes on to its end. The code
review of `fix/mac-output-cut-short` found this; a unit test with a pseudo-terminal covers it,
because an end-to-end test would depend on when the keys arrive.

**A terminal's last output.** On macOS 27.0.1, the last close of a pseudo-terminal's secondary
side waits for the primary side to read what the terminal still holds, and discards it after
about 0.6 s. The program's exit was that close, so its last output was lost when the guest
took no output for that long as the program ended; the client could not see the loss. The
daemon now keeps its own copy of the secondary side until the program's exit, so the exit no
longer closes the terminal and the output waits for the relay. The monitor's exit then waits
for that read, so no exit may depend on a read that will not come:

- When the terminal's relay ends, as when the connection to the guest is lost, the daemon
  discards what the terminal holds, closes its copy, and closes the program's own copy of the
  primary side, the last one. The terminal hangs up: what the program writes afterwards fails,
  and its reads end. Its foreground group, read just before, still receives the end's signals.
- An end that resets the streams, and the failure paths, discard and close the copy; the
  copy's close would otherwise wait 0.6 s.
- An end that does not reset them, when interop is switched off, keeps the copy, so that what
  the program writes on SIGHUP reaches the guest. If the program has not ended after the end
  grace and the output grace, as when the guest keeps its output stopped with Ctrl-S, the
  daemon resets the terminal's relay, which hangs it up.

The monitor's exit revokes the terminal, so the copy's close at the exit only frees its
number. Before this change, a program that exited while the guest kept its output stopped,
or that wrote after the guest's connection was lost, left the monitor waiting in its exit
without a limit, and the program was never reaped. An integration test stops the test daemon
while `cat` writes its last line and ends, and unit tests cover each of these ends.

`pbpaste` comes to the same decision when the daemon reports the paste done, because it had
sent the whole text before the write failed, and when it reports `unreachable`, because the
client's reset stopped it: the relay records the failure before the reset, so the client knows
it when the refusal arrives.

**The protocol.** No message changes. The guest files behave differently, so the guest protocol
becomes version 15; the daemon interface stays at version 16.

## Correction of 2026-12-24

The review of pull request #65 left two points open about programs in a terminal, and reading the
code for them showed a third.

**The monitor of a stopped program.** The monitor stopped itself with its program, for the daemon's
`waitid` to see. While it was stopped, it saw neither the program's end nor its next stop, and it
could stay stopped for good: macOS marks a process as stopped before it suspends it, a SIGCONT in
between marks it as running but resumes nothing, and each later one is only held back, because the
monitor blocks every signal (`psignal_internal` and `stop` in xnu's `bsd/kern/kern_sig.c`). The
monitor now never stops. macOS wakes its `waitid` at each stop and at the end of the program, and
until then it takes no processor time. The pipe in which it tells a stop is nonblocking, so that a
full one does not hold it up. The daemon reads the pipe on a thread of its own, beside the one that
waits for the monitor's exit, because another program that is starting can hold a copy of the pipe.
A second watch in the daemon, on the program itself, would have left the cause in place. One case
is worse than before: while another process on the Mac has stopped the monitor itself, the daemon
hears of no stop and no end, and `fg` no longer continues the monitor. The program's place is free
again once the client ends, or that process continues the monitor.

**A refused terminal.** macOS chooses the number of a new pseudo-terminal before it takes it, with
no lock held in between (`ptmx_clone` and `ptmx_get_ioctl` in `bsd/kern/tty_ptmx.c`). An opening
that meets another one, or a close, is now and then refused, with -6 or with ENXIO, although
terminals are free: 5 of 39,554 openings with four threads. `maw_open_ptmx`, with which the daemon
and the app open one, asks again at once and gives up at the fifth refusal. At the Mac's limit of
511 terminals, the error is still ENXIO.

**Ended programs with open streams.** The limit of 64 counted a program until it was reaped, but
the relays of its output wait until the guest ends the streams, without a limit. A process in Linux
that kept them open could so collect threads and terminals: 80 ended programs held 80
pseudo-terminals. A program now counts until its streams have ended too. It keeps its machine
running only until it is reaped, as before, so that the machine can still stop for idleness. The
relay of a pipe now also ends once its client in Linux has gone. It learned that only from its next
write; now a program that still runs learns within a second that its output has no reader.

## Correction of 2026-12-25

**The end of the streams.** Decision 12 said that the daemon ends an ended program's streams, but it
left the end of a pipe to the pipe's last writer. A descendant in a process group of its own could
therefore keep `mac` waiting for as long as it lived, without a word or while it went on writing,
also when it held only the redirected standard error of a program in a terminal, and also after
interop was switched off. Ctrl-C did not end `mac` either, since its program was gone.

The daemon now asks for the end once it has reaped the program, and not before, because the process
group may still write at SIGHUP. The relay of a pipe then asks once how many bytes the pipe holds
(`FIONREAD`), delivers exactly that many as the guest reads them, and sends its `streamEnd`; with
nothing to deliver, that takes at most a second. To wait for an empty pipe would not do: a
descendant that goes on writing never leaves it empty. `mac` ends by itself, with its program's own
status. A pseudo-terminal's relay is unchanged: the monitor's exit ends its output. To let Ctrl-C
end `mac` would have left a script waiting, and needed new guest files.

**A program that the guard could not record** is ended and refused. Its record, and its monitor's,
now leave the daemon's list once it has been reaped; before, a later guard was still given them.

**Not corrected:** a program that macOS holds at its start for a privacy question keeps copies of
the daemon's descriptors until the answer (docs/known-limitations.md, "Accepted trade-offs"). No
test may cause such a question, so no test could fail before a correction.

## Correction of 2026-12-26

**A shell's job lost what it was saving.** After the SIGHUP, the daemon waited for the program's own
group only. A shell ends at once, so the job in its foreground, a group of its own, got SIGKILL
about 50 ms later. The daemon now waits for every group that got SIGHUP, at most the 2 seconds.

- **The groups' IDs.** During that wait, the ID of the shell's group is free. A group that one look
  finds empty therefore gets no further signal, from the daemon or the guard (`GroupsToEnd`).
- **The daemon's exit.** A machine often stops sooner, and the daemon may then exit. Before the
  SIGHUP, the guard therefore gets a record of the job's leader, and ends the job's group if the
  daemon exits. It gets none if the leader has ended already, as in a pipeline: what remains is a
  descendant that has left its program's group (point 9 of the security model).
