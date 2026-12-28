# Security

This document lists every way into maw's guest and host, what protects each, and what is not
protected yet. A phase that adds an entry point updates it in the same branch. Phase 12b
reviews it as a whole.

## Trust model

- **The user who runs maw** controls it completely. Every part of maw runs as that user: the
  `maw` command, the daemon `mawd` (a LaunchAgent, not a system daemon), and the virtual
  machines. maw adds no privileges on the Mac.
- **The guest is the user's own Linux system.** Its root account is available to the Mac user
  through `maw -u root`, as `wsl -u root` gives it on Windows; the guest's `sudo` password
  protects the guest against processes inside the guest, not against the Mac user.
- **A distribution is as trusted as a program the owner runs on the Mac.** Since phase 07 it has the
  owner's home directory at `/mnt/mac`, with the owner's rights, as a WSL distribution has `C:` at
  `/mnt/c` (see "The share of the home directory"). Since phase 12 `macShare` in `~/.mawconfig`
  sets how much of it: all of it read-write (the default), all of it read-only, only chosen
  folders, or none; with Mac programs on, a distribution still reaches every file through them
  (below). Beyond the home directory, the guest must not
  reach: it has no other files of the Mac, except Apple's Rosetta files, read-only (see "Rosetta"),
  and no network path into the Mac other than NAT's. The only other connections it can open to the
  Mac are to the dial-back listeners on vsock, which give it nothing without a nonce that the daemon
  issued. Since phase 08, the guest's TCP servers on its wildcard and loopback addresses are
  reachable on the Mac's `127.0.0.1` and `::1` (see "`localhost` forwarding"), and the guest's DNS
  queries reach the Mac's resolver through the daemon (see "DNS through the Mac").
- **Since phase 09, a distribution runs programs on the Mac as the owner, at once.** Root and
  the default user of a running distribution can start any program that the owner can run,
  through `mac` or a Mach-O file under `/mnt/mac`, not only through files that they write under
  `/mnt/mac` for later (see "Mac programs from Linux"). Interop is on for every distribution,
  installed and imported alike, unless the owner turns it off for every distribution with
  `interop = false` in `~/.mawconfig` or for one with `maw --manage <name> --set-interop
  false`. Neither is a boundary against guest root or the default user, who can write
  `~/.mawconfig` and `distro.json` through `/mnt/mac`. The same switch governs the Mac's
  clipboard, which such a distribution reads and writes, and the opening of URLs and files on
  the Mac (see "The clipboard and opening, from Linux"); their limits hold for `pbcopy`,
  `pbpaste`, and `xdg-open`, not against the distribution itself.
- **Since phase 12, the settings are files that a distribution can write.** `~/.mawconfig` and
  every distribution's `distro.json` are under the home directory, so a distribution whose
  machine can write them through `/mnt/mac` changes the settings of every distribution at its
  next start: its memory and CPUs, its disk synchronization, `localhost` forwarding, Mac
  programs, Rosetta, and `macShare` itself
  ([decision record 0029](decisions/0029-settings.md); see "Settings").
  - The switches hold against the guests only while no distribution can write the home
    directory: with `macShare = readOnly` or `off` for the next starts, no running machine
    still started with a writable share, and Mac programs off for every distribution
    (`interop = false`, or `--set-interop false` for each). A Mac program runs as the owner and
    reaches every file without the share, so with Mac programs on, `readOnly` and `off` limit
    the share and nothing more.
  - With `readWrite` they do not hold.
  - With `folders` maw cannot guarantee them, because it cannot tell whether a shared folder
    lets a guest run programs as the owner, such as `~/Library/LaunchAgents`, the folder that
    holds `mawd`, or a folder of shell startup files.
  - `maw --status` and `maw --list --verbose` say which applies (decision 12).
- **Downloads are not trusted** until they are verified against a value that maw pins.

## Entry points

### The daemon's XPC service

`mawd` serves the Mach service `dev.maw.mawd` ([docs/daemon.md](daemon.md)). It accepts a
connection only if the peer runs as the same user (`xpc_connection_get_euid`) and satisfies the
code signing requirement
`identifier "dev.maw.maw" or identifier "dev.maw.mawd" or identifier "dev.maw.app"`.

- With ad-hoc signing, any local program can claim those identifiers, so the requirement guards
  against stale or unrelated builds, not against malicious programs. Until phase 13 signs with a
  Developer ID, **the same-user check is the boundary**: only processes of the user who already
  controls maw can use it.
- Since phase 11b, the terminal app (`dev.maw.app`) is a client as well. It sends the requests
  that `maw` sends and receives a session's descriptor in the same way, so accepting it gives
  that user nothing that `maw` does not already give them. Each of its Linux sessions holds a
  connection of its own, and with it a lease, only while the session is open. The descriptor
  is duplicated with close-on-exec set (`InterfaceCoding.descriptor(in:)`), so that no program
  that the client starts afterwards inherits the session; the app also starts its local shells
  so that they inherit no descriptor (see "Descriptors in the terminal app").
- Since interface version 3, a client can also change the default distribution
  (`setDefault`) and stop one distribution (`terminate`). Any process of the same user could
  already do both: `shutdown` stops every distribution, and `state.json`, which records the
  default, belongs to that user. The same-user check therefore stays the boundary. Neither
  request starts a machine, and both accept only names of installed distributions. A client
  can also list the installed distributions with the state of each machine and the default
  (`listDistributions`). The listing changes nothing, and it shows only what that user can
  already read in the distributions directory and with `status`.
- Since interface version 17, `terminate` and `shutdown` carry `force`, and `mawd install` and
  `mawd uninstall` send the same `shutdown`. Without `force`, the daemon does not stop a busy
  distribution and replies with `stopRefused`, whose reasons hold text from the guest, made safe
  as "What the guest says about a stop" describes. Any peer that the peer check accepts can send
  `force`, as `maw --force` does, so the refusal guards against stopping a busy guest by
  mistake; it is not a boundary.
- **`watchDistributions`.** The request is available to every peer that the peer check accepts.
  It reveals what `status` and `listDistributions` reveal, and the figures. The number of
  watchers does not change how often the daemon samples, a connection has at most one watch
  outstanding, and a held connection keeps the daemon running but takes no lease, so it keeps no
  machine running. The terminal app holds one such connection, only while at least one of its
  windows shows the distributions screen, and closes it when none does.
- The app's measurement harness (`App/MawTerminalKit/Tests/FiguresHarness`) is signed ad hoc
  with the app's identifier, `dev.maw.app`, by `scripts/measure-figures.sh`, as
  `scripts/integration-test.sh` signs its probe as `dev.maw.maw`. Nothing installs it, and it
  refuses to run unless `MAW_DAEMON_LABEL` names a daemon other than the installed one. It gains
  nothing that the same-user check does not already allow.
- **Removal and export (interface version 6).** A client can delete a distribution with its
  disk (`unregister`), and have the daemon write a distribution's whole root file system,
  `/etc/shadow` and every user's files included, to a descriptor that the client supplies
  (`export`). Any process of the same user can already do both to the files in `distros/`,
  which belong to that user: delete them, or read the disk image. The same-user check therefore
  stays the boundary. Both accept only names of installed distributions, resolved by the
  daemon; `unregister` never touches a directory without a valid `distro.json`.
- **The export's descriptor.** The daemon never opens a path for an export: `maw` opens the
  file and passes the descriptor in the message's `descriptor` field. The daemon accepts it only
  if it is open for writing, refuses a terminal, and closes its copy before it replies. It
  changes nothing about the descriptor's open file description, which the client's other
  processes share; the daemon ignores SIGPIPE, so a reader that closes its end cannot end it.
  A descriptor in any request other than `export` and `import` is ignored. Because the client
  opens the file, the daemon, a LaunchAgent without the user's privacy permissions, needs no
  access to `~/Desktop` or `~/Documents`, and the privacy prompt never names it.
- **Import (interface version 7).** A client can create a distribution from an archive that it
  supplies through a descriptor (`import`). Any process of the same user can already create
  files in `distros/`, which belong to that user, so the same-user check stays the boundary.
  The daemon accepts the descriptor only if it is open for reading, refuses a terminal, and
  closes its copy before it replies. It never opens a path for an import: the request names the
  archive's path only so that `distro.json` can record it, as an absolute path of at most 1,024
  bytes or `standard input`, and `mawd.log` shows its first 500 bytes, with control characters
  escaped and format characters as `?`. The new name passes the installation's checks, and an
  import never writes into an existing entry of `distros/`.
- **The simulated sleep (interface version 15).** A test daemon registered with the hidden
  `--allow-simulated-sleep` carries out `simulateSleep`, which pauses one of its running
  machines for at most 600 seconds and then resumes it
  ([decision record 0030](decisions/0030-guest-settings-and-lifecycle.md), decision 17).
  `mawd install` and `mawd serve` refuse the option for `dev.maw.mawd`, whether the label is
  given or left at its default, and any daemon without it refuses the request, so the installed
  daemon never pauses a machine. A client of the test daemon could already stop the machine
  (`terminate`); a pause keeps its state, and the daemon resumes it even if the client leaves.
- **`macAccess` (interface version 18)** tells the terminal app whether a distribution may use the
  Mac now ([decision record 0033](decisions/0033-terminal-escape-policy.md)): the interop switch,
  the screen lock, and what the machine shares, which every process of the same user can find out
  without the daemon. The request changes nothing, starts no machine, and keeps none running.
- Every message carries the interface version, which is checked before the body is decoded.
  Bodies are JSON decoded into fixed types; a malformed body fails the request.
- Phase 13 adds the team identifier to the requirement, which only Apple's certificate chain
  can satisfy.

### Descriptors in the terminal app

The terminal app holds a descriptor for each Linux session (the guest connection that the
daemon hands over) and starts local shells, which run any program the user types. A descriptor
that a local shell inherited would let any of those programs read and write a Linux session's
terminal, so the app keeps them apart in two layers:

- **Local shells start through a fork that closes every other descriptor**
  (`maw_terminal_spawn` in `App/MawTerminalKit/Sources/CMawTerminal/terminal.c`). The child,
  which makes only async-signal-safe calls, resets every signal to its default, starts a
  session, makes the pseudo-terminal its controlling terminal and its standard input, output,
  and error, closes every other descriptor below the soft `RLIMIT_NOFILE` (capped at
  `kern.maxfilesperproc`, above which the kernel hands out none), clears its signal mask, and
  executes the shell. The shell therefore receives no descriptor of the app, whether or not it
  is marked close-on-exec, including those that frameworks create, and no window remains between
  a descriptor's creation and its flag. The terminal's own primary side is opened with
  `O_CLOEXEC` as well. Phase 11a started local shells with `forkpty`, which closed nothing.
  - `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT` would close the descriptors as well, but it
    cannot give the shell a controlling terminal on macOS: it runs its file actions before
    `POSIX_SPAWN_SETSID`, so the child opens the terminal before it leads a session, and it
    cannot call `TIOCSCTTY`. Without a controlling terminal, zsh has no job control, and Ctrl-C
    and Ctrl-Z reach no program. This was measured during phase 11b.
- **A received descriptor is duplicated with close-on-exec set**
  (`InterfaceCoding.descriptor(in:)`, `F_DUPFD_CLOEXEC`), as a second defence. libxpc set
  `FD_CLOEXEC` on the descriptors it returned on macOS 27.0.1, but does not document it.

A unit test opens a pipe without close-on-exec in the test process, starts a local shell
(`/bin/sh` and `/bin/zsh`), and checks through `/dev/fd` that the shell does not have it; with
`forkpty`, the same test fails.

### The share of the home directory (/mnt/mac)

By default every distribution's machine shares the owner's home directory, read-write, through
Virtualization.framework's virtiofs device, and the initramfs mounts it at `/mnt/mac`
([decision record 0021](decisions/0021-mac-share.md)). Since phase 12, `macShare` in
`~/.mawconfig` sets the share for every distribution from its next start
([decision record 0029](decisions/0029-settings.md), decisions 10 to 13):

- **`readOnly`** shares the home directory read-only on the Mac's side, and the guest mounts
  it read-only. Through the share, a guest can still read everything that `readWrite` gives,
  secrets included, but can write nothing of the Mac. With Mac programs off, it can therefore
  change neither the settings nor `~/Library/LaunchAgents`.
- **`off`** attaches no device and tells the guest neither the share nor the home directory's
  path. With Mac programs off, the guest has no file of the Mac.
- **With Mac programs on**, a distribution reaches every file of the owner through a Mac
  program, whatever `macShare` says (see "Mac programs from Linux"). `macShare` is a boundary
  only together with `interop = false`.
- **`folders`** shares only the folders that `macShareFolders` names, directly in the home
  directory, read-write. Each name is checked with `VZMultipleDirectoryShare.validateName`
  when the file is read. Each folder is checked with `lstat`, without following a link, when
  the file is read and again at each start immediately before the share is built; a missing
  folder, a file, or a symbolic link refuses the start.
  - Between that check and the moment the framework opens the folder, while the machine
    starts, the folder could be replaced by a link.
  - Only a process with write access to the home directory's first level can do that. That is
    the owner's own programs, or a guest whose running machine has a writable share of the
    whole home directory; the switches' line in `maw --status` reports such a machine.
- **The guest's own mount is no boundary**: the device is what the Mac shares. A setting in the
  guest that leaves `/mnt/mac` unmounted protects nothing, because guest root can mount the
  device itself.
- **What follows `macShare`.** The Mac paths that the daemon computes from guest paths, a Mach-O
  file's, a Mac program's working directory, and what `open` and the browser open, lie only in
  what the machine shares (see "Mac programs from Linux" and "The clipboard and opening, from
  Linux"). A Mac program started by name, such as `mac cat`, takes its arguments unchanged and
  reaches every file of the owner, so `macShare` limits a distribution's reach only together
  with `interop = false`.

- **What it gives a distribution.** Root and the distribution's default user can read and write
  everything in the home directory that the owner can, with the owner's rights on the Mac:
  - `~/.ssh` and every other secret kept there;
  - `~/Library/LaunchAgents`, where a program put by the guest runs at the owner's next login,
    outside any virtual machine;
  - the other distributions' disks under `~/Library/Application Support/maw/distros/`, and
    maw's `state.json`;
  - the terminal app's `settings.json`.

  A distribution is therefore as trusted as a program the owner runs on the Mac. The owner
  decided this for phase 07, as WSL does for `/mnt/c`; since phase 12, `macShare` makes the
  share read-only, limits it to chosen folders, or turns it off.
- **Other users of the distribution** are held to each file's mode, against the default user as
  owner. maw's kernel patch (`Guest/kernel/patches/0001-virtiofs-owner-options.patch`) makes
  every file show the default user as its owner, and virtiofs checks modes in the guest:
  `nobody` can neither write a file of mode 644 nor read one of mode 600
  (`MacShareIntegrationTests.holdsOtherGuestUsersToTheFilesModes`). Without the patch, Apple's
  server reported every requester as the owner, and every guest user had the owner's full
  rights; decision record 0021 records the measurement.
- **What it does not give.**
  - Files that the owner cannot read or write on the Mac stay so: every access is made again
    on the Mac with the owner's identity, and a file of mode 000 is refused even to guest root.
  - The guest's ownership changes are ignored on the Mac. The set-user-ID bit is never set, the
    mount has `nosuid` and `nodev`, and `mknod` of a device is refused.
  - Folders under macOS's privacy protection (Desktop, Documents, Downloads, and others) are
    reached only if the owner allows `mawd` when macOS asks; a refusal is `Operation not
    permitted` in the guest for a folder inside a shared home directory. A folder that
    `macShareFolders` names is opened by the daemon, never listed, just before the share is
    built, so that a refusal stops the start with `macShareFolderNotReadable`, which names the
    folder and the fix; the framework would report only an invalid configuration. That opening
    makes macOS ask if it has no answer yet, as the share's start would. Folders that need Full Disk Access, such as `~/Library/Mail`, are
    refused without a question, because `mawd` does not have it.
  - Nothing outside the home directory is shared: not `/Volumes`, `/tmp`, or another user's
    home directory.
  - The provisioning machine of an installation, an export, or an import, which runs programs of
    root file systems that may come from outside maw, never gets the share. A unit test checks
    its configuration (`MachineConfigurationTests`), and the integration tests read its console:
    `maw-initramfs: virtiofs tags: none`.
- **The mount reads the distribution's files.** Before `switch_root`, the agent reads
  `/etc/maw.conf` and `/etc/passwd` of a root file system that may have been imported. It
  resolves both inside that root, so that an absolute link starts again at the root and `..`
  stops there; it reads only regular files, of at most 4 MiB; and it replaces control
  characters in a name before the console shows it. It examines `/mnt` and `/mnt/mac` without
  following links, refuses a link, another kind of file, or a mount point that is not empty, and
  mounts on the directory that it opened, so that no link in the path is followed.
- **Where the guest's input reaches the Mac.** Nothing that the guest sends is used as a Mac
  path ([decision record 0022](decisions/0022-working-directory-and-logind.md)).
  - The guest sends one Boolean, `macShareMounted` in its `info` reply, which only decides
    whether the distributions screen shows its `mounts` row. The Mac path in that row is the
    daemon's own.
  - The working directory is computed on the Mac: `maw` translates its own `getcwd` and its
    `--cd` argument into a Linux path and sends that to the guest, never the other way round.
  - When the guest falls back from that directory, it sends a code from a fixed set in
    `started` (`workingDirectoryFallback`, protocol version 7), and `maw` words the line from
    the code and the Linux path that it computed itself; no text from the guest is shown.
  - `mawpath`'s Mac home directory is the daemon's own, handed to the guest on the kernel
    command line (`maw.home`), percent-encoded. `mawpath` runs in the guest and prints to the
    guest; its results never return to the Mac.
- **Files that the guest can now write, and the app reads.** The terminal app's
  `settings.json` names the new-tab profile, such as `distribution:<name>`. A pane's notice
  never shows a name that is not a valid distribution name, because the notice goes to the
  terminal emulator, where control characters would take effect
  (`LinuxSessionTests.anInvalidNameOpensTheDefaultAndSaysSo`). The local shell's path from
  `localShell` is shown in two places: whole, in the pane's error when the shell cannot start,
  and its last component as the name of the tab and the window. Both show it with its control
  and format characters replaced by `?`
  (`LocalShellSessionTests.showsAMissingShellsPathWithoutControlCharacters`,
  `namesTheShellWithoutControlCharacters`), and cut after the last whole character within 256
  Unicode scalars, then "…" (`showsAtMost256CharactersOfAShellsPath`,
  `cutsAPathOfCombiningMarksAt256Scalars`, `neverSplitsACharacterAtTheCut`); the path that
  runs is unchanged. Every notice and error that a pane writes to the terminal emulator has
  its control and format characters replaced in the same way, except its line feeds, CR LF
  pairs, and tabs (`PaneControllerTests.aFailureWithEscapeSequencesAppearsAsTextInRed`,
  `endsALineAtACRLF`, `replacesControlCharactersButKeepsTheStyleAndTheLineBreaks`). The
  setting itself
  names the program that a local tab runs as the owner, so a guest that writes
  `settings.json` can already run a program on the Mac, as through `~/Library/LaunchAgents`.
- **Titles, working directories, and program names that programs report.** A program in a
  pane, local or Linux, sets the pane's title with OSC 0 or 2 and its working directory with
  OSC 7, and the question before a tab or the app closes names the foreground program. The app
  keeps each with its control, format, separator, surrogate, private-use, and unassigned
  scalars replaced by `?`, and at most 256 bytes, so that the window's title, the title bar, the
  pane grid, the key-hint bar, and the question show no escape sequence, line break, or
  character that overrides the direction of text
  (`TerminalEscapePolicyTests.titleWithRightToLeftOverrideIsFiltered`,
  `workingDirectoryWithControlCharactersIsFiltered`, `programNameWithFormatCharactersIsFiltered`).
  Right-to-left letters and combining marks are ordinary text and stay, and nothing sets the
  text apart from what stands around it. Such a text can therefore still change the order in
  which its line is shown, and many marks on one letter make it higher than the line.
  The rule costs ordinary text two things: the joiners U+200C and U+200D are format characters
  too, so an emoji sequence or a Persian or Indic name shows a `?` where they were, and a longer
  text is cut between two scalars, without a mark. A title or a name keeps its first 256 bytes;
  a directory keeps its last 256, because the tab shows a directory's last folders
  (`aLongDirectoryKeepsTheFolderThatTheTabNames`).

### The guest agent over vsock

`maw-agent` listens on vsock port 19799 in every machine ([docs/protocol.md](protocol.md)). Only
the host may connect:

- On the Mac, vsock connections into a machine are opened through Virtualization.framework,
  which only the process that runs the machine, `mawd`, can do. The daemon opens them only
  for `info`, `sample`, `shutdown`, and `dialBack` requests; a session runs on a connection that the
  agent dials back (see the next section), whose descriptor the daemon hands to its client
  after the XPC checks above.
- Inside the guest, the kernel is built without the vsock loopback transport
  (`CONFIG_VSOCKETS_LOOPBACK` is not set, and `Guest/kernel/check-config.sh` requires that), so a
  guest process cannot connect to the guest's own ports.
- The agent independently accepts only peers whose context ID is the host's (2), and closes
  any other connection before reading from it, logging the refusal.

The phase 05 security review found that both were missing: Kconfig enables the loopback
transport by default, and any account in a distribution could reach the agent and run commands
as root without a password. An integration test now checks that a guest process cannot.

- The agent runs as root and starts any program as any user it is asked to. It is the
  boundary's guest side, not a boundary itself.
- A login shell in a working directory starts through `runuser -l` with the agent as its shell
  helper, which runs as the user. The agent passes the helper exactly one descriptor, a pipe
  for its report, as descriptor 3; the helper closes it before the user's shell starts, so no
  descriptor of the agent's reaches the user's programs
  (`LoginShellHelperTests.reportsAndClosesItsDescriptorBeforeTheShellStarts`,
  `SpawnDirectoryTests.passesOnlyTheInheritedDescriptor`,
  `PathIntegrationTests.registersALoginShellInADirectoryWithLogind`). The helper's subcommand
  can be run by any guest user, and then only changes its own directory and executes the shell
  that it is given, as that user. The agent waits at most 5 seconds for the report.
- At its start in a distribution, the agent, as root, links `/usr/local/bin/mawpath` to its
  binary. It walks `/usr`, `/usr/local`, and `/usr/local/bin` without following links and makes
  the link in the directory that it opened, so a link planted in that path cannot make it
  create a file elsewhere, such as under `/mnt/mac`. It never replaces an existing file.
- The host treats the guest as untrusted input: frames are length-checked before they are
  read, payloads are limited to 1 MiB, buffers are bounded in both directions, and a malformed
  frame closes only its connection. The fuzz test sends 10,000 random frames.
- The foreground program's name (protocol version 4), which the terminal app shows when it asks
  before closing a Linux tab, is guest input as well. The host keeps at most 64 bytes of whole
  Unicode scalars and replaces control, format, separator, surrogate, private-use, and
  unassigned scalars with U+FFFD (`ForegroundAnswer.displayableName`, through
  `DisplayableText`), so that a name cannot move the cursor, change colors, override the
  direction of a dialog's text, or show as an icon of a font's own. Its right-to-left letters
  and combining marks stay, as in the titles that programs report.
- The message of each of the agent's errors, and the user that `userNotFound` names, are guest
  input that `maw`, the app, and `mawd.log` show. `GuestAgentClient.map` replaces their control,
  format, separator, surrogate, private-use, and unassigned scalars with `?` and keeps at most
  500 bytes, for every code (`GuestAgentErrorTextTests.everyAgentTextIsShownSafely`). When the
  default user is missing, the app suggests a command to type on the Mac, and names the user in
  it only if the name is a valid `UserName`, which holds nothing that a shell would interpret
  (`LinuxSessionTests.namesNoInvalidUserInTheCommandThatItSuggests`).
- The kernel release in the agent's `info` reply is guest input too. The daemon keeps it for the
  distribution figures only after the same treatment (`ForegroundAnswer.displayableName`, in
  `VirtualMachineHandle.start()`), so that a client shows it as text.

### Figures from the guest

The `sample` request is a new reply from the guest, on a connection that the host opens. Root in
the guest can report any memory figures and any address for its own machine; they are only
displayed, in that machine's row. The host decodes the reply strictly, bounds its size by the
frame limit, rejects a reply whose available memory exceeds its total, accepts the address only
if it parses as an IPv4 address, and never logs text that the guest supplied. At most one
`sample` request is in flight per machine, with a reply timeout of 1 second, so a guest that
does not answer holds neither the daemon's threads nor more than one of the agent's 64
connections.

### What the guest says about a stop

The daemon asks the agent before an idle stop, and before a stop without `--force`, whether the
guest is busy, and after each start which packages dpkg reports unfinished
([0031](decisions/0031-stopping-a-busy-guest.md)). The answers are guest input:

- Any user of the distribution can keep the machine running without a session, for example with
  a process whose command line names `/usr/bin/unattended-upgrade`, and can make `maw
  --terminate`, `maw --shutdown`, `mawd install`, and `mawd uninstall` without `--force` refuse
  in the same way. With `--force`, they stop the machine whatever the guest answers, and force it
  off after 100 seconds; the daemon's exit does too.
- The reason that a refusal shows is the guest's answer: an inhibitor's texts are cut as below,
  a lock's path is one of dpkg's two, and an error of the agent is cut to 500 bytes without
  control characters, so that the refusal shows no other text of the guest.
- An inhibitor's two texts are cut to 100 bytes each, and the message of an agent's error to 500,
  without control characters, before they reach `mawd.log`. A package's name is accepted only
  with the characters of Debian package names, and at most 16 names, so that neither the log nor
  `maw --status` shows other text of the guest.
- The agent runs `busctl` and `dpkg --audit` as root, with fixed arguments, `PATH`, and locale,
  no input, a time limit, and at most 256 KiB of output.

### Finding a machine's process

To read a machine's CPU time and memory footprint, the daemon looks for the machine's process
at the first sample of the machine's run, and only while a client watches the distributions; a
machine that runs while nothing watches is never looked up. It lists the process IDs and keeps
only processes whose executable is Virtualization.framework's
`com.apple.Virtualization.VirtualMachine` and whose user is the daemon's user. Only for those
processes does it list the open files, to find the one that has the distribution's disk image
open; it never lists the open files of any other process. These processes include the virtual
machines of other programs of the same user, such as other virtualization apps; the daemon
reads their open files' paths and identities, and nothing else, and keeps only the matching
process's ID and start time. A lookup that finds nothing is repeated at the next samples, at
most 10 times, and then given up for that run. It needs no privilege and gains no right.

### The dial-back listener

While a machine runs, `mawd` listens on the machine's vsock port 19800
(`AgentProtocol.dialBackPort`), where the agent dials each session's connection in reply to a
`dialBack` request ([decision record 0017](decisions/0017-dial-back-for-sessions.md),
[docs/protocol.md](protocol.md)). It, port 19801 of `localhost` forwarding, and port 19802 of
Mac programs from Linux (below), which have the same checks, are the exceptions to the phase 05 rule that nothing on the Mac listens for
the guest.

- **Who can reach it.** Only processes in that machine's guest, through its vsock device. The
  listener is a `VZVirtioSocketListener` inside `mawd`, not a socket of the Mac's network stack:
  other machines, other hosts, and processes on the Mac cannot connect to it. It is set when
  the machine starts running and removed when it stops.
- **The nonce is the boundary.** For each session, the daemon draws a 32-byte nonce from the
  system's random number generator and sends it to the agent on a connection that the daemon
  opened. It hands a dialed connection to a session only if the connection's first frame
  carries a nonce that a session of that machine waits for. A nonce is used once, is valid for
  5 seconds, and is compared in constant time. At most 64 sessions of a machine wait at once.
- **The source port only filters.** The daemon refuses at once, before reading anything, a
  connection from a source port of 1024 or above. In the guest kernel (6.18.57,
  `net/vmw_vsock/af_vsock.c`, `__vsock_bind_connectible`), binding a port at or below 1023
  needs `capable(CAP_NET_BIND_SERVICE)`, which is `ns_capable(&init_user_ns, ...)`: the
  capability in the initial user namespace. Root in a container that runs in that namespace,
  such as Docker's default, whose capabilities include `CAP_NET_BIND_SERVICE`, therefore
  passes the filter; a process in another user namespace does not, even as root there. Bound
  vsock ports are not separated by network namespace.
- **Before anything is read**, the daemon also refuses every connection while no session of
  the machine waits for one, and every connection once as many admitted connections have not
  yet sent their nonce as there are waiting sessions plus 4. From an admitted connection it
  reads exactly the 37-byte nonce frame, within 2 seconds, on a thread of its own, and closes
  the connection if the frame is late, malformed, or carries no waiting session's nonce.
- **A guest process without the capability** cannot bind a source port below 1024 (EACCES),
  and the daemon refuses its dials without reading from them. While the agent runs, it cannot
  learn a nonce either: the nonce travels only on the daemon's connection to the agent, which
  no other guest process can read, and the agent runs as root. While the agent restarts, such
  a process can take the agent's port and receive nonces, but still cannot use one, because
  its dials are refused before they are read (see "Known gaps").
- **Guest root** can bind such a port and connect while a session opens, but without the
  nonce its connection is closed after at most 37 bytes or 2 seconds and receives nothing;
  guessing a 256-bit nonce is not feasible. Root could read a nonce from the agent's memory and
  take a session's connection, but root can already trace or replace the agent and read every
  session, so it gains nothing; the host treats every byte from the guest as untrusted.
- **Denial of service by guest root, accepted.** While a session opens, guest root can hold
  the places for connections without a nonce, as many as there are waiting sessions plus 4,
  for up to 2 seconds each, or bind every source port below 1024. The agent's dial is then
  refused, or finds no port, and the session fails with `sessionDialBackFailed`. While no
  session opens, every connection is refused before anything is read. This is accepted
  because root in the guest can stop or disturb its own machine in many other ways, and the
  failure is limited to that machine.
- **Nonces are never logged.** A nonce describes itself as `<nonce>`, refusals name their
  reason without it, and the security integration test checks that the console log contains
  neither the nonce that a refused dial sent nor any 64-digit hexadecimal string in a refusal.
  Refusals go to the machine's console log, at most 5 in 10 seconds.
- **Descriptors are closed on exec.** Virtualization.framework's own descriptor of a vsock
  connection does not have `FD_CLOEXEC` set. The daemon duplicates it with `F_DUPFD_CLOEXEC`
  and closes the framework's connection right away: in the connect completion handler for a
  connection it opens, and once the listener's delegate has returned for a dialed one. The
  console pipes are closed on exec as well, and the daemon starts programs with
  `POSIX_SPAWN_CLOEXEC_DEFAULT`, so that no program it starts inherits a session.

### Guest files from CI

`scripts/fetch-guest.sh` downloads the kernel and initramfs that the Guest workflow built, with
the signed-in GitHub CLI, from the newest run on a branch whose conclusion is `success`, whose
head repository is this repository, and whose commit is the checked-out `HEAD`, or an ancestor
of it with the same content as `HEAD` at every path that the workflow builds from (its
`paths: &guest-paths` list, read from `HEAD`'s committed workflow); runs from forks are never
installed. Without such a run it refuses before any download, and it refuses while those paths
have uncommitted changes, including ignored source files that a build would compile. After the download it refuses files whose `manifest.json`
names another commit than the run's, and files that `SHA256SUMS` does not cover or that do not
match it. It replaces each file by a rename, so that `mawd` never reads a partly written one,
and checks the installed files against `SHA256SUMS` again; the five files are replaced one by
one, not as a set (`docs/known-limitations.md`).

- The trust anchor is the GitHub repository and its workflow: whoever can push a branch and get
  a Guest run to succeed can produce files that `fetch-guest.sh` accepts. The build is
  reproducible, so that anyone can rebuild a run's files and compare them.
- Phase 13 replaces this with signed guest releases.

### Distribution images

`maw --install` downloads a root file system image ([decision record
0012](decisions/0012-ubuntu-image.md), [docs/distributions.md](distributions.md)).

- The catalog, compiled into `maw` and `mawd`, pins each image's HTTPS URL, size, and SHA-256.
  The SHA-256 of Ubuntu 24.04.5's WSL image is the one in Canonical's `SHA256SUMS`, whose
  OpenPGP signature was checked when it was pinned.
- Downloads use HTTPS only; a redirect to another scheme fails. A download that grows beyond
  the pinned size is stopped.
- **Nothing reads an image before its size and SHA-256 match.** The check runs before every
  installation, also for a cached image; a file that fails is deleted. A cancellation stops
  the check before its next 4 MiB read. A cancelled check has no result, so the installation
  stops without reading the image or booting the provisioning machine, and the file stays for
  the next check.
- A partial download is resumed only when the server's validator, its `ETag` or otherwise its
  `Last-Modified`, still matches (`If-Range`); the final SHA-256 check covers the joined file
  in any case.
- maw does not check OpenPGP signatures at installation; it has no OpenPGP implementation. The
  pinned SHA-256 makes that unnecessary for pinned images, at the cost of a maw release for
  every new image.

### The extraction

The verified image is decompressed on the Mac by `/usr/bin/tar` and extracted in the
provisioning machine by `bsdtar`, as root, with `--numeric-owner`, into the new disk only.

- An image cannot write outside the new root: `bsdtar` refuses absolute paths and `..`
  components by default, and the disk is the only one attached.
- `bsdtar` comes from libarchive 3.8.10, built in the guest build container from a tarball
  pinned by SHA-256 (`Guest/initramfs/SOURCES`), whose OpenPGP signature by libarchive's release
  maintainer was checked when it was pinned. It is linked statically, without compression
  libraries.
- `/usr/bin/tar` and `/usr/bin/gzip` run with only their standard descriptors
  (`POSIX_SPAWN_CLOEXEC_DEFAULT`), so they cannot reach the daemon's connections or any other
  descriptor of the daemon. For an installation, tar's input is `/dev/null`; for an export's
  compression, a pipe from the daemon, and its output a pipe that the daemon copies to the
  client's descriptor. For an import, gzip's input is the client's descriptor, which the daemon
  closes as soon as gzip has started, and its output a pipe to the daemon.
- **An imported archive is input from outside maw, and no program on the Mac reads its
  format.** libarchive, behind `/usr/bin/tar`, reads every archive format it knows, mtree
  among them, and an mtree entry names a file on the disk whose contents libarchive reads: an
  archive could have made the daemon copy any file that the user can read into the new
  distribution. The import therefore passes the archive on the Mac only through
  `/usr/bin/gzip -dcf`, which decompresses gzip, bzip2, xz, compress, and lzip and passes
  anything else through unchanged, and forwards the result only if its first block is a tar
  header (`ustar` at offset 257, `ImportStream`); anything else fails with
  `importNotATarArchive`. `bsdtar` reads the archive in the provisioning machine, without `-P`,
  so absolute paths lose their leading `/`, `..` components and extraction through links are
  refused, and links and special files act only inside that machine and on the new disk. The
  machine has no access to the Mac's files and no other disk. A truncated or corrupt archive
  fails the import before anything is registered.
- **The import's checks and configuration resolve every path inside the new root.** The
  inspection and `ProvisioningScript` follow each link of a path as the imported system would:
  an absolute target starts again at the root, and `..` stops there. The configuration replaces
  a link where it writes a file instead of writing through it, and refuses a path whose links
  loop. So a link in the archive cannot make the configuration write outside the new root, not
  even into the provisioning machine's own files. The daemon reads at most 4 MiB of
  `/etc/passwd`, `/etc/maw.conf`, and `/etc/wsl.conf` each.
- **The import's configuration runs programs of the imported root file system**, through
  `chroot`: `dpkg-divert`, if the archive has it, to divert the message of the day. They run as
  root inside the provisioning machine, which has no access to the Mac's files and no other
  disk; during the configuration, at worst they damage the new distribution.
- **What an archive holds, and what programs print, reaches the terminal, the app, and `mawd.log`
  as text only.** The errors of an installation, an import, and an export name files and links
  of the archive or the distribution, and quote the programs that maw runs for them, some of
  which are the archive's own. No control or format character and no line break from there gets
  through: `ArchiveText` replaces them with `?`. A name, a path, or the reason why a path cannot
  be resolved keeps its first 500 bytes. A program's output keeps its last 2 KiB, with its lines
  joined by `; `. maw applies the rule where such a text goes into an error or a line of the
  log, because it parses some of these texts itself (`ArchiveTextTests`). Right-to-left letters
  and combining marks stay, as in the titles that programs report.
- **Each record of `mawd.log` is one line.** `DaemonLog.line`, which forms every record, writes
  each line break inside a message as a space, those of maw's own wording included; the terminal
  and the app keep the latter. The filter alone would not be enough: the archive's `dpkg-divert`
  can print the line with which maw's script names a path that cannot be resolved, with a reason
  of its choice, and the error puts that reason at the start of a line, where it could look like
  a record with a time and `mawd:` (`aRecordOfTheLogIsOneLine`,
  `ImportConfigurationTests.Load.aReasonFromTheArchiveIsNoRecordOfTheLog`).
- **The import's first start, and every later start, boots the archive's programs with the
  share of the home directory mounted.** The import ends by starting the new distribution, so
  that its first session is warm; from then on, the archive's units, generators, and login
  scripts run as root or as its users, with read-write access to the owner's home directory
  through `/mnt/mac` (see "The share of the home directory"), before the owner has opened a
  session. Importing an archive is therefore running its programs on the Mac as the owner: an
  archive should be imported only if its source is trusted, as a program would be run only if
  its source is trusted. Decision record 0021 explains why the share is not withheld from the
  first start.
- **With interop on, the archive's programs run Mac programs at once.** Interop is on for an
  imported distribution as for an installed one (decision record 0025), so from the import's
  first start, which the import itself performs, the archive's programs, as root or as its
  default user, can start any Mac program as the owner directly. Importing with interop off,
  which the daemon writes into `distro.json` when it registers the distribution, makes the
  import's first start run without it, but the archive's programs can switch it on again by
  writing that file through `/mnt/mac`: the option does not make an untrusted archive safe, and
  importing an archive remains running its programs on the Mac as the owner.

  ```sh
  maw --import <name> <archive> --set-interop false
  ```

  Without the option, interop is on. `maw --manage <name> --set-interop true` turns it on
  later, without starting the machine.
- **The archive's `/etc/maw.conf` can name a `[boot] command`**, which runs as guest root at that
  distribution's first start, which the import performs, and at every later one. Importing an
  archive means trusting its contents for this as for its own systemd units.
- **The default user that `/etc/maw.conf` or `/etc/wsl.conf` names is validated** with
  `UserName`'s rules and must be a user in the archive's `/etc/passwd`; otherwise it is ignored.
  It reaches the configuration script as an argument, never inside the script's text.

### The password

maw asks for the new account's password once per installation.

| Stage | How it travels |
|-------|----------------|
| `maw` | When standard input is a terminal, read with `readpassphrase(3)` (`RPP_ECHO_OFF`, `RPP_REQUIRE_TTY`) from the controlling terminal, `/dev/tty`, without echo, twice. With `--user` and standard input that is not a terminal, the first line of standard input. The buffer of `readpassphrase` is cleared after reading. |
| XPC to `mawd` | Inside the `install` request's JSON body, to the same-user peer that passed the checks above. The value is a `Secret`, whose descriptions print `<redacted>`. |
| `mawd` | In memory while the installation runs. It is never logged and is not part of any error message. |
| vsock to the provisioning machine | As the standard input of `chroot /mnt/root /usr/sbin/chpasswd`, never in an argument, the environment, or a script. |
| The guest | `chpasswd` stores its hash in `/etc/shadow`. |

The password never reaches standard output, standard error, or a log. `maw` writes its
questions, and the terminal echoes the account name as it is typed, on `/dev/tty`
(`Sources/maw/PromptTerminal.swift`), never on standard output or standard error, so none of
it reaches a pipe or a file that those go to, as in `maw --install 2>&1 | tee install.log`.
The password itself is never echoed, not even to the terminal, and it is not part of the
progress, the summary, or any error message. `mawd` never logs it, and in the provisioning
machine it reaches only `chpasswd`'s standard input, so the console log in
`~/Library/Logs/maw/install/` does not contain it either.

Swift strings cannot be wiped, so copies may stay in the memory of `maw` and `mawd` until it is
reused. A test checks that no description of an install request contains the password.

### The NAT network

From phase 05 each distribution has a virtio network device with
`VZNATNetworkDeviceAttachment` ([decision record 0014](decisions/0014-network-in-phase-05.md)).

- The guest can open outbound connections, as any program on the Mac can.
- Nothing on the Mac listens for the guest on this network, and other machines cannot connect
  to the guest: the NAT network is private to this Mac. The dial-back listener above is on
  vsock, not on this network.
- `localhost` forwarding (phase 08) reaches the guest over vsock, not over this network, and
  the daemon never connects to the NAT address: see "`localhost` forwarding".
- Since phase 08, the guest's DNS no longer uses the NAT network's server at `192.168.64.1`:
  see "DNS through the Mac".

### Settings

Since phase 12 the daemon reads `~/.mawconfig`, the owner's global settings
([decision record 0029](decisions/0029-settings.md)). A distribution that can write the home
directory through `/mnt/mac` can write this file too (see "Trust model"), so the daemon reads it
as untrusted input:

- **What it reads.** The file is opened with `O_NONBLOCK`, so that a FIFO in its place is an
  error, not a hang, and is read only if the file that was opened is a regular file of at most
  64 KiB and valid UTF-8; it may be a symbolic link to one. A missing file means the defaults.
  No session and no other process reads it; the test daemon reads only a file that its hidden
  option names, never `~/.mawconfig`, and `mawd install` and `mawd serve` refuse that option for
  `dev.maw.mawd`.
- **An invalid value refuses machine starts** rather than falling back to a default, so that a
  mistake never gives a machine more than the owner chose; so does a setting that the installed
  guest files cannot apply. The message names the line and the
  fix. The provisioning machine of an installation, an export, or an import ignores the file.
- **What reaches a log.** Warnings and errors name the line and the key, but never repeat a key
  or a value longer than 40 characters, and escape control characters, so that the file cannot
  write long or misleading text into `mawd.log` or a terminal.
- **What the settings can do.** Each value is checked against fixed limits: memory from 1 GiB to
  the Mac's memory less 2 GiB, CPUs up to the Mac's count, and the idle timeouts within their
  ranges. `macShareFolders` names folders directly in the home directory, each checked as "The
  share of the home directory" describes; no other setting names a path, a program, or a
  command in this version. The test daemon's hidden `--mac-share-home` option, which `mawd
  install` and `mawd serve` refuse for `dev.maw.mawd`, shares a directory of the tests' own.

### Files on the Mac

- `~/.mawconfig` is written only by the owner, never by maw. maw only reads it (see "Settings").

- Disk images are created with mode 600: they contain the distribution's files, including its
  password hashes.
- `distro.json`, `state.json`, the image cache, and the logs contain no secrets. An imported
  distribution's `distro.json` and `mawd.log` record the path of the archive it came from. The console
  logs, the provisioning machines' in `~/Library/Logs/maw/install/` included, contain what the
  guest prints on its console: the kernel log, systemd's status messages, and the agent's log,
  which records commands' process IDs but not their arguments or input.
- **Each log has a limit, because a guest decides how much its console prints, and its requests
  add lines to `mawd.log`.** A log that has reached 10 MiB becomes `<log>.1`, such as
  `mawd.log.1`, in place of an older one, and a new file begins (docs/daemon.md, "Log files"). The
  daemon renames only the file that is both its standard error and the `mawd.log` of its log
  directory, and creates the new one with the same mode (`DaemonLogFileTests`:
  `leavesALogThatIsNotItsStandardError`, `keepsTheModeOfTheLog`). Whoever can write in the log
  directory, as a guest with a writable share of it, could put something else in place of a log.
  The daemon follows no symbolic link in place of a new file (`followsNoLinkInPlaceOfTheNewFile`),
  of a console's log (`ConsoleTests.writesThroughNoLink`), or of the directories `install` and
  `export`, neither to write a log (`writesIntoNoLinkedDirectory`,
  `rotatesInTheDirectoryThatItOpened`) nor to delete one (`deletesNoLogBehindALinkedDirectory`,
  `removesNoLogBehindALinkedDirectory`). The log directory itself may be a link, unless it has
  one of these two names; the daemon follows it, whoever put it there. It waits for no pipe's
  reader (`putsALogInPlaceOfAPipe`), and refuses what it cannot remove
  (`refusesWhatCannotBeRemoved`). Only a console's own file becomes its older log
  (`keepsTheOlderLogWhenSomethingElseHasItsName`). A folder in place of a console's log costs the
  console's output, and so does one in place of its new file or of its older log once the log is
  full, but none costs a machine's start (`startsWhenAFolderHasTheNameOfTheLog`,
  `startsWithAFullLogWhenNoNewOneCanBegin`). The `mawd.log` that is there when the daemon starts is
  opened by launchd, not by the daemon. A line that cannot be written, as on a full disk, does not
  end the daemon, which every running distribution needs (`dropsALineThatCannotBeWritten`).
  `maw --unregister` deletes a distribution's older logs with the others
  (`deletesTheLogsOfTheRemovedDistributionOnly`).
- An installation never writes into an existing entry of `distros/`. It refuses a name under
  which anything is left there, in any case, such as a directory with a disk image but no
  `distro.json` after a partial manual removal, and leaves that entry as it is. It builds the
  new distribution in its own staging directory, which it creates and removes without
  following symbolic links (docs/daemon.md).
- `maw --export` creates its file with `O_CREAT | O_EXCL` and mode 600, because the archive
  holds the password hashes in `/etc/shadow` and every user's files. It never replaces an
  existing file and never follows a symbolic link in its place, dangling or not. It creates the
  file only after the daemon has accepted the export. On a failure or a cancellation it removes
  the file only if the path still names the device and inode that it created, so that it never
  removes a file that replaced its own. A `maw` killed with SIGKILL leaves the partial file
  behind ([docs/known-limitations.md](known-limitations.md)).
- An export mounts the distribution's file system read-only and without replaying its journal
  (`ro,noload`); only the check before it, `e2fsck -p`, may repair it, as at every start. The
  provisioning machine has that disk only, and no access to the Mac's files.
- `maw --unregister` asks before it deletes, on a terminal, and the daemon removes a
  distribution by renaming its directory into its own staging directory first, so that a
  removal that stops halfway leaves no partly deleted distribution under its name; the daemon
  deletes the rest at its next start.
- A distribution whose root file system fails its check at boot is not changed further. The
  initramfs does not mount it, and the daemon neither deletes, reformats, nor writes to its
  disk image; only `e2fsck -p` may have repaired parts of it before it stopped
  (docs/daemon.md, "A root file system that fails its check").

### The guest's console

The daemon writes everything the guest prints on its console to the console log, and reads it
for one purpose: on a distribution's machine, until the initramfs's line
`maw-initramfs: starting systemd`, it looks for the exact line
`maw-initramfs: root-check e2fsck-status=<status>`, with a status of 0 to 255, and keeps the
last one. That status only selects the error message when the guest powers off before its
agent answers; the daemon takes no action on it. Until systemd starts, only the initramfs and
the kernel write to the console. A marker-like line in e2fsck's output, which can include
names from the file system, precedes the initramfs's own marker and is replaced by it; lines
after systemd starts are not read. A guest that forged the marker could at most change the
message of its own failed start.

### `localhost` forwarding

Since phase 08, each TCP port on which a running distribution listens, on `0.0.0.0`, `::`,
`127.0.0.1`, or `::1`, is reachable on the Mac's `127.0.0.1` and `::1`
([decision record 0023](decisions/0023-localhost-forwarding.md), docs/daemon.md). Since phase
12, `localhostForwarding = false` in `~/.mawconfig` turns it off: a machine started with it has no
forwarding channel, and the daemon binds nothing on the Mac for it
([decision record 0029](decisions/0029-settings.md)).

- **Who can connect.** Any program on the Mac, including other users' programs, can connect to
  a forwarded port on the loopback addresses, as with WSL. A server in the guest that is meant
  only for the guest's own loopback, and any guest user's server, is therefore reachable by
  every local user of the Mac while the distribution runs. Nothing listens on the Mac's other
  interfaces: the daemon binds only the constants `127.0.0.1` and `::1`, so other machines on
  the owner's network cannot reach a distribution. No firewall or privacy question appears,
  because nothing listens beyond the loopback addresses and the daemon never connects to the
  NAT network.
- **What a distribution can make the daemon do.** A process in a running distribution, as any
  user, can make the daemon listen on any port from 1024 to 65535 that is free on the Mac's
  loopback addresses, at most 128 per distribution, by listening on it in the guest. A Mac
  program that later wants such a port is delayed until the forward ends: when the guest
  closes its listener, or at `maw --terminate <name>`, which ends the distribution's
  forwarding at once. Measured on 2026-11-23 (decision record 0023): a Mac program that binds
  the port on `127.0.0.1` or `::1`, or on `0.0.0.0` or `::` without `SO_REUSEADDR`, fails with
  `EADDRINUSE`; one that binds `0.0.0.0` or `::` with `SO_REUSEADDR`, as Python's
  `http.server` does, succeeds, but connections to `127.0.0.1` and `::1` still reach the
  distribution until the forward ends. maw does not detect this case.
- **The Mac's ports come first.** The daemon's listening sockets never set `SO_REUSEPORT`, and
  set `SO_REUSEADDR` only after a refused probe (`maw_tcp_listen_loopback`, checked by
  `LoopbackListenersTests`): with either option, macOS lets a bind to `127.0.0.1` succeed
  beside a Mac program on the wildcard address and take its loopback traffic. Each address is
  bound without `SO_REUSEADDR` first. When that fails with `EADDRINUSE`, the daemon connects
  once to the same loopback address, waits at most 500 ms, and closes the connection without
  sending anything; only "connection refused", which means that nothing listens there and the
  port is held by connections in TIME_WAIT that an earlier forward left (30.2 seconds,
  measured in decision record 0023), leads to a second bind with `SO_REUSEADDR`. An accepted
  connection, a timeout, or any other error leaves the port to the Mac. A port in use on
  either loopback address is forwarded on neither, and is not tried again until the guest
  reports it anew. Ports below 1024 are never bound.
  - **The probe.** A Mac program that holds a port sees one connection that ends without a
    byte each time a server on that port starts in a distribution, from the daemon, which
    runs as the owner.
  - **The moment between the probe and the bind.** A Mac program that starts to listen on
    `0.0.0.0` or `::` in the microseconds between a refused probe and the daemon's bind, with or
    without `SO_REUSEADDR`, keeps its bind, but the daemon's bind with `SO_REUSEADDR` then
    succeeds beside it (measured in decision record 0023), and the program's connections to
    `127.0.0.1` or `::1` reach the distribution until the forward ends. A Mac program that
    binds `127.0.0.1` or `::1` in that moment makes the daemon's bind fail instead, and keeps
    the port. maw does not detect the first case.
- **What comes from the guest, and how it is bounded.**
  - **Port numbers**, in `listeners`: at most 1,024 per message, from 1 to 65535, no
    duplicates, and only for the addresses `0.0.0.0`, `::`, `127.0.0.1`, and `::1`; anything
    else closes the channel. They choose only which port to bind, never an address. The daemon
    forwards at most 128 ports per distribution and logs at most 20 lines about ports per
    machine per 10 seconds.
  - **A message that cannot be decoded** closes the channel too. The line of `mawd.log` that
    says why repeats part of the message, such as an unknown name, code, or address: with `?`
    for each control, format, separator, surrogate, private-use, and unassigned scalar, and cut
    to 500 bytes (`PortForwarderTests.logsAMessageThatItCannotDecodeAsPlainText`).
  - **Connection bytes** travel as a framed byte stream (docs/protocol.md, "Framed byte
    streams"). The daemon parses only the five-byte header of each frame from the guest, in
    place, without copying or interpreting the payload: a `streamData` frame of 1 to
    131,072 bytes or one empty `streamEnd` frame, and nothing after it. Any other type or
    size, or a byte after `streamEnd` in the read that carried it, resets both connections;
    the daemon reads nothing more after the guest's `streamEnd`. At most 128 KiB is read at a time in each
    direction, and the reading side waits while the writing side cannot write, so nothing is
    queued beyond that. At most 256 connections per distribution are open or waiting.
  - **The close.** The daemon closes the agent's connection; the agent waits for that close
    for as long as its send queue moves, and closes it itself after 120 seconds without
    progress once its own end is written, so that a daemon that never closes leaves no
    connection or memory behind in the guest. A connection that ends before its `streamEnd` frame resets the Mac's
    connection, so that a Mac client never mistakes a truncated response for a complete one.
  - **`connectFailed` reasons**: at most 256 bytes, never logged or shown.
  - **`connect`** goes from the daemon to the guest only, and names a port that the guest
    reported; the agent connects to the guest's own loopback address only.
- **Port 19801.** The agent dials each forwarded connection to the machine's vsock port 19801
  (`AgentProtocol.forwardingPort`), which a second `DialBackGate` admits with the same checks as
  port 19800 (see "The dial-back listener"): a source port below 1024, a 32-byte nonce that a
  waiting forwarded connection registered, valid for 5 seconds, used once, compared in constant
  time, and never logged. It has its own budgets, so that forwarded connections and sessions
  cannot take each other's places. Guest root can make forwarded connections fail as it can
  make sessions fail; a guest process without `CAP_NET_BIND_SERVICE` cannot dial the port.
- **The channel** is a connection that the agent dialed through port 19800, as a session's is.
  A guest process cannot open it: the daemon opens it, and only the agent receives the nonce.
  Guest root can replace the agent, and then report any listeners: that makes the daemon listen
  on free loopback ports within the limits above, which any guest process can do by listening.

### ssh into a distribution

maw installs no ssh server. README.md describes how a user who installs one in a distribution
reaches it from VS Code's Remote-SSH or any ssh client
([decision record 0030](decisions/0030-guest-settings-and-lifecycle.md), decision 18):

- **Without maw's drop-in.** Ubuntu 24.04's `openssh-server` starts through `ssh.socket`, which
  listens on port 22 on every address of the guest, its NAT address included, and its default
  configuration accepts passwords. The NAT network is private to the Mac, not to one user (see
  "The NAT network"): any process of any user of the Mac can connect to the guest's NAT address,
  and so reach sshd and try the passwords of the distribution's accounts. Port 22 is below 1024,
  so `localhost` forwarding does not forward it.
- **The drop-in.** README.md and the owner's check write
  `/etc/ssh/sshd_config.d/maw-local.conf` with `ListenAddress 127.0.0.1` and
  `PasswordAuthentication no` before the package is installed, so that sshd never listens
  beyond the guest's loopback address and accepts only keys. Guest root can remove it, as it can
  start any server.
- **(b), a `ProxyCommand`.** `ssh` runs `maw -d <distro> -e sh -c '…; exec nc 127.0.0.1 22'`,
  which waits up to 5 seconds for sshd's socket and opens no port on the Mac. maw writes only
  the relayed bytes to its standard output, and its notices, such as the one for a working
  directory outside the share, to standard error. The relay is a maw session, which only a
  process that passes the daemon's peer
  validation, a process of the same user, can open; such a process can already run anything in
  the distribution. sshd's own authentication still applies to the connection.
- **(a), a second port.** sshd also listens on `127.0.0.1` at a port of 1024 or above, which
  `localhost` forwarding makes reachable at the Mac's `127.0.0.1` and `::1` to every user of the
  Mac while the distribution runs (see "`localhost` forwarding"). sshd's public-key
  authentication is then the only boundary against other users of the Mac.
- **The keys.** The user's key pair stays on the Mac; the distribution holds only the public key,
  in the user's `~/.ssh/authorized_keys`.

### The guest's own settings

`/etc/maw.conf` is written by guest root, and an imported one by anyone
([decision record 0030](decisions/0030-guest-settings-and-lifecycle.md)).

- **It only takes away.** It cannot enable what the Mac's settings turned off, and maw never counts
  it as a protection: "the switches hold" ignores it, since guest root can change it back.
- **How it is read.** Before the distribution's first program runs, inside its root, only as a
  regular file of at most 4 MiB. The console shows bounded, escaped text of it. `[boot] command`
  reaches `/bin/sh` through a record that only root can read or write, never a unit file's text.
- **The swap file** is made before systemd starts, so no guest process can race it; the checks
  (decision 6) also keep an archive from making maw use, resize, or delete another file through a
  link. It holds memory of every guest user, so only root can read it, and an export omits it. Its
  pages stay in `disk.img` on the Mac until the file is deleted, protected as that file is.
- **What the guest reports**, the features that are off, the swap file's state, and the default
  user, only changes what maw displays, except that the daemon then starts no Mac programs for it.
- **`setClock`** carries the Mac's time to the guest on a connection that the daemon opens, and
  nothing in the guest can send it. A process that holds the agent's port ("Known gaps") learns
  the time, and can keep the clock from being set: since pull request D of phase 12, nothing
  else in the guest corrects it, because systemd-timesyncd does not start. Since that pull
  request, the daemon also sends it after the Mac's wake and after each clock gap (decision
  record 0030, decision 16), and every 30 seconds and when the Mac's clock is changed
  (decision 19); a running guest therefore learns when the Mac slept and when its clock was
  changed. After a step, the agent clears the kernel's frequency correction with `adjtimex`.
- **No NTP queries from systemd-timesyncd.** Since pull request D of phase 12, it does not start
  (decision record 0030, decision 19). In Ubuntu's image, the guest's time therefore comes only
  from the daemon, and no time server learns of the guest or can move its clock. Another NTP
  client, which a user starts or which an imported distribution enables, such as chrony, still
  queries its servers and moves the clock.
- **The provisioning machine** applies none of this file: no boot command and no swap.

### DNS through the Mac

Since phase 08, the guest's DNS queries are answered by the Mac's system resolver through the
agent and the daemon ([decision record 0024](decisions/0024-dns-through-the-mac.md),
docs/daemon.md).

- **What it gives the guest.** Any process in a distribution, as any user, and any container in
  it, can ask the Mac's resolver for any name, as any program on the Mac can. With a VPN
  connected, or a scoped resolver under `/etc/resolver/`, that includes the names that only
  the VPN or that resolver knows, and their addresses. A single-label name is tried with the
  Mac's search domains, so the CNAME of a name found that way shows one of them to the guest.
- **What it never does.** A query only makes the daemon look a name up with
  `DNSServiceQueryRecord`: nothing registers, reconfirms, or flushes a record, and nothing
  changes the Mac's DNS configuration or its cache beyond an ordinary lookup. Names under
  `.local` and the link-local reverse zones are refused, so a query never makes the Mac send
  multicast DNS, which would need the Local Network permission. Nothing from the guest chooses
  a server or an address: the daemon asks only the Mac's resolver, and only the name and type
  of a well-formed query reach it.
- **Who can reach the agent's server.** The agent answers on `169.254.77.53`, port 53, an
  address that it adds to the guest's dummy link `maw-dns`; processes and containers in the
  guest reach it. Other machines cannot: the NAT network is private to this Mac. Guest root
  can bind the same address and port with `SO_REUSEADDR` and receive the guest's UDP queries
  itself; it can do more than that as root.
- **What comes from the guest, and how it is bounded.**
  - **Queries**: at most 512 bytes, one question of class IN, at most one OPT record, names
    of labels of 1 to 63 bytes and at most 255 bytes, no compression; the agent parses each
    one and passes it on re-encoded, and the daemon parses it again. Anything else is answered
    FORMERR, NOTIMP, or REFUSED, or not at all.
  - **Volume**: at most 128 queries in flight and 500 per second, in bursts of 1,000, per
    distribution, and 256 lookups of the Mac's resolver per distribution, the existence probes
    included; beyond them, REFUSED or no probe. Each lookup ends after 3.5 s, each query after
    4 s in the daemon and 5 s in the agent.
  - **Frames**: a `dnsQuery` carries a 4-byte tag and 1 to 65,535 bytes; any other size, or any
    other frame on the channel, closes it.
  - **Logs**: the daemon never logs a name, an address, or a type; it counts the answers by
    kind, once a minute. When the channel ends, it writes at most two lines, why it closed the
    channel and how the channel ended, and it opens the next channel only after one second. An
    agent that ends every channel at once thus causes at most 20 lines per 10 seconds, the same
    rate as the limit for the lines about ports and about Mac programs.
- **The channel** is a connection that the agent dialed through port 19800, as the forwarding
  channel is; a guest process cannot open it. Guest root can replace the agent and send
  queries within the limits above, which any guest process can do through the agent's server.

### Mac programs from Linux

Since phase 09, a process in a running distribution can start a program on the Mac through
`mac <command>` or by executing a Mach-O file under `/mnt/mac`
([decision record 0025](decisions/0025-mac-commands.md), docs/daemon.md, docs/protocol.md).
`mawd` starts every such program, as the owner.

- **What a distribution can ask.** Root and the distribution's default user, in the
  distribution's own namespaces, may start any program that the owner can run, with the owner's
  rights and the privacy permissions given to `mawd`. The agent refuses every other guest user,
  and every process whose user, mount, PID, network, cgroup, UTS, IPC, or time namespace differs
  from its own: processes in containers, in user namespaces, in systemd services with private
  namespaces, and snap applications. It checks the caller as soon as it accepts the connection,
  before it reads a byte: the user ID from `SO_PEERCRED`, the namespaces through
  `/proc/<pid>/ns`, and then, through the pidfd from `SO_PEERPIDFD`, that the process still
  lives, so that a process ID reused in between cannot pass. A namespace that the agent cannot
  read for itself refuses the caller; only one that the kernel lacks is skipped. `SO_PEERCRED`
  alone would not do:
  a user namespace that the default user made reports user ID 1000, and a rootful container
  reports 0 (measured in decision record 0025 with `unshare`; Docker was not available).
- **What guest root can do that the default user cannot.** Replace the agent, and so let any
  guest user or container ask; change the default user in `/etc/maw.conf`; remove the
  `binfmt_misc` entries or the agent's socket. A switch inside the distribution, which phase 12
  adds, does not hold against guest root, and neither does the switch on the Mac, `maw --manage
  <name> --set-interop false`. It works on a stopped distribution, ends every running Mac
  program of the distribution, and makes the daemon refuse its requests in progress and later
  ones, so it expresses the owner's choice and stops guest processes that leave `distro.json`
  alone; but guest root and the default user can write that file through `/mnt/mac` (phase 12 in
  [known-limitations.md](known-limitations.md)).
- **What a request cannot do**, whoever sends it:
  - choose the Mac user: every program runs as the daemon's user;
  - raise a privilege: maw adds no `sudo`, no authorization prompt, and no set-user-ID path, and
    the `binfmt_misc` entries never have the `C` flag;
  - give the Mac program a descriptor of the daemon's: pipe mode spawns with
    `POSIX_SPAWN_CLOEXEC_DEFAULT`, and terminal mode marks every descriptor above 2
    close-on-exec up to the descriptor limit; the program receives only its own pipes or
    pseudo-terminal;
  - choose an address on which the daemon listens, change the daemon's state or settings, or
    start a machine: the channel exists only while the machine runs, and none of its messages
    names an address, a setting, or a machine;
  - reach a shell that it did not name: the argument vector goes to `posix_spawn` or `execve`
    as it is.
- **The Mac program's identity.**
  - **User:** the owner, always.
  - **Environment:** `HOME`, `USER`, `LOGNAME`, `SHELL`, and `TMPDIR` from the daemon; `LANG`
    from the daemon, or `en_US.UTF-8` when it has none;
    `PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`;
    `TERM` from the guest only with a pseudo-terminal; and the variables that the guest's
    `MAWENV` names, with the guest's values, which never replace one of the others. Nothing else
    of the daemon's environment, such as `SSH_AUTH_SOCK`, reaches it.
  - **Working directory:** the Mac path that the guest's directory under `/mnt/mac` shares, or
    the home directory.
  - **Privacy permissions.** macOS counts a Mac program started from Linux as `mawd`'s: it uses
    the permissions that the owner gave `mawd` (Files and Folders, and any other), and a privacy
    question that it causes names `mawd`, not the program, which the owner may take for maw
    itself. A guest process that runs `mac cat ~/Documents/<file>` reads it with the owner's
    answer for `mawd`. An open question blocks the program, and the guest process, until it is
    answered.
- **Paths and arguments.** Arguments reach the Mac program unchanged (decision record 0025).
  Nothing that the guest sends is used as a Mac path except the working directory and the path
  of a Mach-O file run through `binfmt_misc`, and both are computed from a path under
  `/mnt/mac`, with `.`, `..`, and empty components refused, under the share that the machine
  started with (decision record 0029, decision 13):
  - under `macShare = off`, no path has a Mac path;
  - under `folders`, only a path in a shared folder has one.
  - A Mach-O file outside them is refused with the reason.
  - A working directory without a Mac path starts the program in the home directory, never in
    a folder that the machine does not share.
- **Closed standard streams.** The agent's binary opens `/dev/null` on each closed standard
  descriptor before it opens anything, as sudo does. Before that, `mac`'s connection to the agent
  took the closed number: the Mac program read that client's messages from the agent (its own
  identifier and status), or its output went to the agent as that client's messages, which can
  only signal or resize that same program, or end it. No other client or program was reachable.
- **Executables that the guest writes.** A Mach-O file that the guest writes under `/mnt/mac`
  carries no quarantine attribute and runs on the Mac without a Gatekeeper check, through the
  `binfmt_misc` entries or `mac`. The guest could already make the owner run it through
  `~/Library/LaunchAgents`.
- **A locked, switched-out, or sleeping Mac.** Commands run while the owner's session is locked
  or not on the console; clipboard and open requests are refused then (see "The clipboard and
  opening, from Linux"). Across a sleep, running Mac programs and requests in flight went on in
  phase 12's measurement (decision record 0025, "The security model", item 8).
- **The `binfmt_misc` entries.** `maw-macho-arm64` and `maw-macho-universal`, written by the
  initramfs into `/run/binfmt.d/maw-macos.conf` and registered by the distribution's
  systemd-binfmt. Their magics match thin arm64 and universal Mach-O headers only, never an ELF
  file or a Java class file. Their flags are `P` and `F`, never `C`, so the interpreter, the
  agent's binary as `/run/maw/mac-exec`, runs as the caller, with no privilege. Guest root can
  remove them, which only disables the direct execution of Mach-O files on that machine; `mac`
  keeps working. Rosetta's entry is registered in the same way, under its own name, also without
  `C` (see "Rosetta").
- **The agent's socket.** `/run/maw/interop.sock`, mode 0666, owned by root, so that every guest
  user gets a precise refusal. The agent admits at most 64 clients at once and gives each
  2 seconds for its request, so that no process can hold its places. After the request, a
  client sends only signals and window sizes: a frame that cannot be decoded, any other
  message, or more than 64 KiB buffered ends the client's connection, and with it the Mac
  program. Before each read the agent keeps only the client's unread bytes, in storage of their
  own size, and keeps no copy of the request, so that a client that stays connected holds at
  most 68 KiB of the agent's buffers while the agent waits for its bytes (the limit and a read
  buffer of 4 KiB). Before its request, a client can make the agent hold a frame of up to
  1 MiB and one read of 64 KiB, in storage of up to twice that size, for 2 seconds. Guest root
  can remove the socket or put its own in its place.
- **Port 19802.** The agent dials each stream's connection to the machine's vsock port 19802
  (`AgentProtocol.interopStreamPort`), which a third `DialBackGate` admits with the checks of
  port 19800 (see "The dial-back listener") and budgets of its own. The agent sends the nonce,
  then passes the connection to the client that asked for it; the client never sees a nonce.
- **The channel** is a connection that the agent dialed through port 19800, as the forwarding
  and DNS channels are; a guest process cannot open it. The provisioning machine of an
  installation, an export, or an import never gets it, as it never gets the share.
- **Where the guest's input reaches the Mac, and how it is bounded.**

  | Input | Bound and check |
  |---|---|
  | The request | one control message within the 1 MiB frame limit, decoded strictly; 64 programs per distribution, each until its streams have ended, 100 starts per second in bursts of 200 |
  | The argument vector | 4,096 arguments and 256 KiB in all, valid UTF-8; passed as a vector, never to a shell |
  | The environment | only the names in `MAWENV`: 64 names of `[A-Za-z_][A-Za-z0-9_]*`, 64 KiB of values |
  | The working directory, a Mach-O file's path | a path under `/mnt/mac` only, translated from the daemon's home directory |
  | `TERM` | 64 bytes of `[A-Za-z0-9._+-]` |
  | Stream bytes | framed byte streams; the daemon parses only each frame's 5-byte header; 128 KiB per direction |
  | Signals | the protocol's signal names, to that program's process group or its terminal's foreground group only |
  | Window sizes | 1 to 65,535 rows and columns |
  | Clipboard text | 16 MiB, valid UTF-8 only, written as one plain-text item |
  | A URL to open | `http`, `https` with a host, or `mailto`; 64 KiB; no control characters or spaces |
  | A path to open | under `/mnt/mac` only, translated from the daemon's home directory, resolved, and checked on the open file |

- **The end.** A Mac program receives SIGHUP, and SIGKILL 2 seconds later, when its guest
  process ends, when its machine stops however it stops, when the switch is turned off, and
  when the daemon exits. So does the job in the foreground of a shell that still runs then
  (`endsAShellsJobWhenTheDaemonExitsDuringTheGrace`). It gets SIGHUP, but no SIGKILL, if the daemon
  crashes, or if the shell ends first at the SIGHUP that `mac` passes on, as when a tab is closed:
  a job that ignores SIGHUP then goes on, as in Linux. What remains of the program's process
  group when it exits ends in the same way,
  its background children included. A child that has left the group goes on, but its command in
  Linux does not wait for it: the daemon ends the program's streams once it has reaped the
  program (`endsTheStreamsOfAProgramWhoseDescendantLivesOn`), and closes each output pipe once
  the command has ended its side too. The daemon's exit, a crash included, is covered by a guard,
  `mawd guard-mac-programs`: it inherits only a pipe from the daemon as its standard input and
  `/dev/null` as its standard output and error, and no other descriptor of the daemon's; it
  holds no right but `kill(2)` on the processes whose ID and start time the daemon recorded, and
  it checks the start time in the kernel's process table (`sysctl` `KERN_PROC_PID`) before it
  signals one. After the switch is turned off, every command in Linux still gets its answer: the
  exit of its program, also when the program's output has not been read
  (`MacProgramHostTests.Load.reportsTheExitWhenInteropIsSwitchedOffWithOutputUnread`,
  `InteropIntegrationTests.endsACommandWithUnreadOutputWhenInteropIsSwitchedOff`), or a refusal
  if its streams had not arrived
  (`refusesAnAcceptedRequestWithoutStreamsWhenInteropIsSwitchedOff`). A program whose start was
  under way starts and is ended at once
  (`endsAProgramWhoseStartIsUnderWayWhenInteropIsSwitchedOff`). The daemon forgets a program, and
  lets its machine stop for idleness, only once it has been reaped
  (`countsAProgramUntilItIsReaped`). It then still counts toward the limit until its streams have
  ended, so that no process in Linux can collect the threads and terminals of ended programs
  (`countsAnEndedProgramUntilItsStreamsHaveEnded`); the streams of a client that has gone end as
  well (`countsNoStreamWhoseClientHasGone`). The agent chooses the number of a program or a
  request. The daemon refuses one that is in use
  (`MacBuiltInTests.Load.refusesANumberThatIsInUse`), and what it learns late about an ended one
  changes no later one with that number (`countsNoOutputOfAnEarlierProgramWithTheSameNumber`,
  `refusesACopyThatHasTheNumberOfAnEarlierRequest`), so that the switch and the limit reach each.
- **A Mac program that runs as root**, as through `sudo` where that asks for no password, gets no
  signal from the daemon or the guard, because `mawd` runs as the owner.
  - **In a terminal,** they end its monitor instead, and macOS then sends SIGHUP to the terminal's
    foreground group.
  - **Without a terminal,** only its pipes reach it, and a signal that its command in Linux
    forwards, as at Ctrl-C, does not. The pipes close when that command, its machine, or the daemon
    ends: its input ends, and its next write gives SIGPIPE. A program that neither reads nor
    writes goes on until it ends by itself or the owner ends it with `sudo kill` on the Mac.
  - **Switching interop off** alone ends no such program without a terminal, and its command in
    Linux goes on waiting for its exit.
- **Logging.** `mawd.log` records one line per Mac program, at most 20 per distribution per
  10 seconds: the executable's name, the last component of its path with control and format
  characters replaced, the guest user ID, the Mac process ID, the duration, and the exit status.
  Arguments, environment values, the working directory, the executable's full path, and the
  streams' bytes are never logged; a unit test and an integration test check the log for each
  of them. The line is written when the exit is reported, also after the machine has stopped
  (`logsAProgramThatEndsAfterItsMachineStopped`; for a clipboard or open request,
  `logsARequestThatEndsAfterItsMachineStopped`), as is the count of the lines beyond the limit
  (`countsTheLinesHeldBackAfterTheMachinesStop`); a program that has not ended when the daemon
  itself exits gets none. After interop is switched off, a second line about a program in a
  terminal that did not end names the executable in the same way and counts toward the same
  limit (`MacProgramHostTests.Load.namesAProgramThatDidNotEndWithoutItsPath`,
  `countsAProgramThatDidNotEndTowardTheLimitOfTheLog`).

### The clipboard and opening, from Linux

Since phase 09, a running distribution reads and writes the Mac's clipboard through `pbcopy` and
`pbpaste`, and opens URLs and files on the Mac through `xdg-open`
([decision record 0026](decisions/0026-clipboard-and-open.md)). The requests travel as Mac
programs do, with the same caller checks, switch, and limits (see "Mac programs from Linux"),
and `mawd` carries them out itself, through `NSPasteboard` and `NSWorkspace`; no Mac process is
started.

- **The clipboard is exposed.** `pbpaste` gives the distribution whatever the owner copies,
  passwords included, except items marked `org.nspasteboard.ConcealedType` or
  `org.nspasteboard.TransientType`, which password managers set: `pbpaste` refuses them with
  status 1. A password manager that does not mark its items exposes them. `pbcopy` replaces the
  clipboard with one plain-text item. Text is at most 16 MiB in each direction and must be valid
  UTF-8; nothing is cut or reinterpreted. Clipboard text is never logged.
- **What can be opened.** `http` and `https` URLs with a host, `mailto` URLs, and files and
  folders whose real path lies under what the machine shares: the home directory, or under
  `macShare = folders` a shared folder, and nothing under `off`. The daemon computes the Mac
  path from the machine's share, resolves it with `realpath(3)`, symbolic links included,
  checks that the result is under the home directory and in the share, and then checks the open
  file, not the name again. A link in a shared folder that leads out of the shared folders is
  refused. Under `readOnly`, opening counts as reading, which the guest can do itself: the file
  opens in a program on the Mac for the owner at the screen.
- **What is refused, and why.** Every other URL scheme, which macOS would pass to whatever
  application claims it. Files with an execute bit or a Mach-O header, and Java archives:
  opening runs them. Application bundles and every other package: opening launches or installs
  them. `.command`, `.tool`, and `.terminal` files: Terminal runs their commands. Installer
  packages and disk images. `.webloc`, `.inetloc`, `.fileloc`, and Windows `.url` files, and
  Finder aliases, which open another location without these checks. Configuration profiles,
  network settings, Shortcuts files, Wallet passes, certificates, keychains, and key stores,
  fonts, calendar files, and contact cards, which macOS installs or imports into a setting or an
  application after a single confirmation, and books and audiobooks, which Books copies into its
  library without one. Anything that is neither a regular file nor a folder. The types are
  checked by UTType, from the name's extension and as Launch Services sees the path, by
  conformance; the table is in decision record 0026.
- **These limits are not a boundary against the distribution.** Root and the default user may
  run any Mac program (see "Mac programs from Linux"), so they can run `mac pbpaste`, which reads
  concealed items, or `mac open` on any file, while the screen is locked or not. The limits
  protect the owner from programs that pass text they did not choose to `xdg-open` or
  `pbpaste`, such as a link in a document. For the same reason, a guest that replaces a
  component of a path between the daemon's checks and Launch Services' open gains nothing.
- **A locked or switched-out session.** Clipboard and open requests are refused while the screen
  is locked, by either of two signals: the distributed `com.apple.screenIsLocked` notifications
  that the daemon observes, and the undocumented `CGSSessionScreenIsLocked` key of
  `CGSessionCopyCurrentDictionary`, read for each request. A session that is not on the console
  (`kCGSessionOnConsoleKey`), or a missing session dictionary, refuses too. The daemon looks when
  a request arrives, and again right before it uses the clipboard
  (`leavesTheClipboardAloneWhenTheScreenIsLockedBeforeItsTurn`) or opens the item
  (`opensNothingWhenTheScreenIsLockedDuringTheCheck`). macOS itself opens
  URLs while the screen is locked (decision record 0026). When the two signals disagree for
  5 seconds or more, `mawd.log` says so. When the screen locks with a sleep, these requests are
  refused until the unlock, as phase 12 measured for paste; fast user switching, and a copy or
  open request across a sleep on its own, were not measured.
- **Switching interop off** also refuses the clipboard and open requests in progress and ends
  their streams (`MacBuiltInTests.Load`). From then on, such a request does not write the
  clipboard (`refusesACopyThatWaitsForItsTextWhenInteropIsSwitchedOff`,
  `copiesNothingAfterInteropIsSwitchedOff`), does not read it
  (`readsNoClipboardAfterInteropIsSwitchedOff`), also if it waited for the daemon's main thread
  (`leavesTheClipboardAloneWhenInteropIsSwitchedOffBeforeItsTurn`), sends no more of its text to
  Linux
  (`offersNoTextAfterInteropIsSwitchedOff`, `sendsNoMoreTextAfterInteropIsSwitchedOff`), and
  opens nothing (`opensNothingAfterInteropIsSwitchedOff`). A copy that the clipboard has already,
  and an item that Launch Services has already, still report their own outcome
  (`reportsTheOutcomeOfWhatWasHandedOverBeforeTheSwitchOff`).
- **The opener reads a file as `mawd`.** To find a Mach-O header, the daemon reads the first
  bytes of the file it is asked to open, with the privacy permissions that the owner gave
  `mawd`, as `/mnt/mac` does.
- **The test daemon's options.** `mawd serve --pasteboard-name`, `--opener-record`, and
  `--session-state-file` replace the general pasteboard, Launch Services, and the session's
  signals for the integration tests. A daemon under another label than `dev.maw.mawd` without
  all three refuses every clipboard and open request. `mawd install` neither accepts nor writes
  them; whoever can change the LaunchAgent's property list controls the daemon already.
- **Logging.** One line per request: its kind (`clipboard: copy`, `clipboard: paste`,
  `open: url`, `open: file`, `open: folder`), the guest user ID, the duration, and the outcome.
  Clipboard text, URLs, their schemes, and paths are never logged; a unit test and a check of
  the test daemon's log after the integration runs confirm it.

### Escape sequences in the terminal app

What a program in a pane prints can act on the Mac, and can come from a file that the owner shows
or from a computer that they reach with ssh. So the app checks it and asks
([decision record 0033](decisions/0033-terminal-escape-policy.md)).

- **The clipboard (OSC 52).** A write is at most 16 MiB of valid UTF-8, and the setting
  `clipboardWrite` asks before each one, unless the owner sets `on` or `off`. The question names the
  distribution or the shell, never the title that the program sets, and shows up to 256 bytes of
  the text; exactly that text is written after Allow. The program chooses when it appears, so no
  key answers it until the owner has clicked its text, and no click counts in its first second.
  Reading the clipboard is refused.
- **Links.** Every link asks first, with the whole URL or path, and with its host or the file's name
  apart, which a long text can hide at its end. What `xdg-open` refuses is refused by the same code
  (see "The clipboard and opening, from Linux"), and so is a link of more than 2,048 bytes. In a
  local pane, the file can lie anywhere on the Mac. All of it is checked again after Open.
- **Pictures.** A program must send the picture itself. SwiftTerm opens no file and no shared memory
  of the Mac that a program names (its `localMediaPolicy` stays empty), and its answer is the same
  whether or not the file exists. It takes 13 raster formats, among them PNG, JPEG, HEIC, and TIFF,
  so the decoders of others, such as PDF, SVG, or PSD, never see a program's bytes. A picture's file
  may have about 300 MB. A picture in iTerm2's way or a sixel picture is shown smaller only if it
  goes beyond 4,096 points in width, 104.8 million pixels on the screen, or 4,096 lines. These
  limits, and those that "Accepted trade-offs" in [known-limitations.md](known-limitations.md) adds,
  bound what one picture takes. They do not stop a program that sends many, or other long sequences:
  it can fill the app's memory, hold the app for minutes, or end it, as with SwiftTerm 1.20.0. The
  app builds SwiftTerm from a fork, because no release closes all of this without taking something
  else away ([decision record 0008](decisions/0008-app-package.md), "Amendment of 2026-12-26").
- **The daemon's answer** (`macAccess`) counts in a Linux pane at each check: the interop switch,
  the screen lock, and what the machine shares. A daemon that cannot be asked, or does not answer
  within 5 seconds, is a refusal, and so is a session that has not opened its distribution yet.
- **No boundary against the distribution.** Root and the default user may run any Mac program (see
  "Mac programs from Linux"), and a distribution that can write the home folder can change
  `clipboardWrite` in the app's `settings.json`, like every other setting of the app.

Tests: `TerminalEscapePolicyTests`, for each refusal; `ClipboardQuestionWindowTests` and
`LinkQuestionTests`, for the two questions; `SwiftTermPolicyTests`, for pictures and for sequences
that ended or hung the app with SwiftTerm 1.20.0; and
`ClipboardOpenIntegrationTests.answersTheTerminalAppWithTheMachinesShare`, for the daemon.

### Rosetta

Every distribution machine whose Mac has Rosetta gets Apple's Rosetta through
`VZLinuxRosettaDirectoryShare`, and x86_64 Linux programs run through it
([0028](decisions/0028-rosetta.md)). Since phase 12, `rosetta = false` in `~/.mawconfig` or `maw
--manage <name> --set-rosetta false` turns it off: the machine then gets neither the share nor
any Rosetta argument ([decision record 0029](decisions/0029-settings.md)).

- **The share.** A second virtiofs device that Virtualization.framework serves, under the tag
  `maw-rosetta`. It holds Apple's two files, `rosetta` and `rosettad`. The initramfs mounts it
  at `/run/maw/rosetta`, read-only, with `nosuid`, `nodev`, `uid=0`, and `gid=0`, so that its
  files show root as their owner whoever looks first; the guest can read it and cannot write it.
  The provisioning machine of an installation, an export, or an import, and the initramfs machine
  of `mawd debug-boot`, never get it.
- **The entry, without `C`.** `maw-rosetta` in `/run/binfmt.d/maw-rosetta.conf`, with Apple's
  magic and mask and the flags `P` and `F`. Apple's registration also sets `C`, with which the
  kernel computes a program's credentials from the x86_64 file, its `setuid` and `setgid` bits
  included, and opens the file for Rosetta (`O`). Part 1 of phase 10 showed what that would
  allow: any guest user could run a `setuid`-root x86_64 program with
  `ROSETTA_DEBUGSERVER_PORT` set, and Rosetta, running as root, listened on `0.0.0.0` and waited
  for a debugger before the program ran; `ROSETTA_PRINT_IR` printed the code of `setuid` and
  execute-only programs to their caller. maw therefore does not set `C`: an x86_64 program runs
  with its caller's credentials, and Rosetta's variables act only on processes of the user who
  sets them. The cost is that `setuid` and `setgid` x86_64 programs run without their privilege,
  and that an x86_64 program its caller may execute but not read is not run
  ([known limitations](known-limitations.md)). No entry of maw's sets `C`.
- **A user's own debug server.** A user who runs their own x86_64 program with
  `ROSETTA_DEBUGSERVER_PORT` set gets a listener on `0.0.0.0` with that user's rights, which
  phase 08 forwards to the Mac's `localhost` as it forwards any listener of that user (see
  "`localhost` forwarding").
- **The entry when Rosetta is missing.** When the daemon reports on the kernel command line that
  Rosetta is not installed or not supported, or that the share failed, or when the share could
  not be mounted, the same name, magic, and mask name the agent's binary as
  `/run/maw/rosetta-missing`, with `P` and `F`. It writes one line that names the cause and exits
  with status 126; it reads nothing but `/proc/cmdline`.
- **Who can change it.** Guest root can remove the entry or mask it with
  `/etc/binfmt.d/maw-rosetta.conf`, which only changes how that machine runs x86_64 programs. A
  distribution's own x86_64 entry whose file sorts after `maw-rosetta.conf`, such as
  `qemu-x86_64.conf`, wins, because systemd-binfmt registers the files in the order of their
  names and the kernel uses the matching entry registered last.
- **What the guest learns.** Only what the daemon writes on the kernel command line:
  `maw.rosetta=maw-rosetta` with the share, or `maw.rosetta-missing=<reason>` without it, and
  `maw.distro=<name>`.
- **Installing Rosetta.** maw never installs Rosetta, never calls `installRosetta`, never runs
  `softwareupdate`, and never accepts Rosetta's license; on macOS 14 to 26 it names the command
  that the owner may run. The guest cannot cause any of it.
- **No cache.** Rosetta's translation cache is not used. With an abstract socket, any guest user
  could take its name, and the runtime of a root process connected to whoever held it; with a
  Unix socket, only root's programs could use it.

## Known gaps

[docs/known-limitations.md](known-limitations.md) lists every deferred item, with its phase.

- The ad-hoc code signing requirement does not identify maw's builds; phase 13.
- Guest files come from CI artifacts rather than signed releases; phase 13.
- The password's copies in memory are not wiped (see above).
- A Mac program's descendant that starts a session or a process group of its own outlives its
  distribution's machine, and so can a program that runs as root without a terminal (see "Mac
  programs from Linux").
- The refusal of processes in containers was shown with `unshare` only; Docker was not
  available in the image.
- The screen lock is read partly from an undocumented key, fast user switching was not
  measured, and a copy or open request across a sleep was not measured on its own (see "The
  clipboard and opening, from Linux").
- **The agent's port while the agent restarts.**
  - **The window.** On a distribution's machine, systemd restarts the agent 100 ms after it
    exits (`Restart=always`, `RestartSec=100ms`, `Guest/initramfs/init`). Its vsock port, 19799
    (`AgentProtocol.vsockPort`), is above 1023, so in that window any guest process can bind
    it, without root. The daemon's connections to the agent then reach that process. The
    restarted agent cannot bind the port and exits, and after five failed starts within
    10 seconds, systemd's default start limit, it is not started again until the machine
    stops.
  - **What the daemon sends on those connections.** Each one begins with the protocol
    version and carries one request:
    - `info`, without a payload, which the daemon sends only while it waits for the agent at
      the machine's start;
    - `sample`, without a payload, while a client watches the distributions, and `setClock`;
    - `stopReadiness` and `packageAudit`, without a payload;
    - `shutdown`, without a payload;
    - `dialBack`, whose payload is the 32-byte nonce of a session that is opening.

    Commands, their arguments, environment, input and output travel only on connections that
    the agent dials, never on these.
  - **What such a process can learn:** the nonces, and when sessions open and when the
    machine is asked to stop.
  - **What it can fake:** the replies.
    - To `dialBack`:
      - a false `dialedBack` makes the session fail with `sessionDialBackMissing` once the
        nonce expires, after 5 seconds;
      - an error makes it fail at once with `sessionDialBackFailed`;
      - no reply makes it fail after the reply timeout of 10 seconds.
    - To `shutdown`, a false `shutdownAcknowledged` delays the stop to its limit of 100
      seconds, at which the machine is stopped by force. No reply delays it by 2 seconds; the
      power key then still powers the machine off cleanly (`VirtualMachine.stop`).
    - A false `stopReady` postpones the idle stop or lets it happen during an upgrade, and a
      false `packagesAudited` hides or invents a warning (see "What the guest says about a stop").
    - A false `agentInfo` could only matter during a start.
    - A false `sampled` shows false memory figures and a false address in that machine's row,
      as root in the guest can (see "Figures from the guest").
  - **What it can block:** every new session of that machine, until the machine stops.
  - **What it cannot do:** use a nonce. It cannot bind a source port below 1024, so the
    daemon refuses its dials before reading them, as above.
  - **What starts the window.** No way was found for a process without root to cause the
    restart; it can only wait for one that something else causes:
    - The agent accepts connections only from the host (`maw_vsock_accept_host`), and the
      kernel has no vsock loopback, so no guest process can send it anything.
    - It runs as root, so such a process cannot signal it.
    - `systemctl` needs root to stop or restart it.
    - The agent exits only when it cannot listen at start, or when `accept` fails for an
      unexpected reason (`AgentServer.acceptConnections`).
    - What remains is a crash of the agent, or the kernel's out-of-memory killer, which
      `OOMScoreAdjust=-900` makes pick the agent nearly last. Neither is known to be within
      such a process's reach.
  - **Mitigation, phase 12b.** One of two:
    - a systemd socket unit, written by `Guest/initramfs/init` beside the agent's service,
      that holds vsock port 19799 across restarts and hands the listening descriptor to the
      agent;
    - an agent port below 1024, which only a process with `CAP_NET_BIND_SERVICE` can bind,
      and which changes the protocol.
