# maw

maw is a Linux subsystem for macOS in the spirit of WSL2. You install a Linux distribution
(Ubuntu first) and run it in a lightweight virtual machine that boots in about a second. Your
Mac home directory is shared at `/mnt/mac`. You use it from the `maw` command, which accepts
the same flags as `wsl.exe`, or from a native tabbed terminal app. VMs run on Apple's
Virtualization.framework, with no QEMU, Lima or Docker underneath. maw is in early
development; see [the roadmap](docs/ROADMAP.md) for what works today.

### Renamed from MacWSL

The project was called MacWSL until October 2026; the repository keeps that name.
[Decision record 0009](docs/decisions/0009-rename-to-maw.md) lists every renamed executable,
module, path, and guest file. If you ran it before the rename, move its files once:

```sh
ditto "$HOME/Library/Application Support/MacWSL" "$HOME/Library/Application Support/maw" && rm -r "$HOME/Library/Application Support/MacWSL"
```

`ditto` merges into the directory the terminal app already uses and keeps its `settings.json`.
Then install guest files built with the new names with `scripts/fetch-guest.sh`. The old log
directory, `~/Library/Logs/MacWSL`, can be deleted.

## Requirements

- A Mac with Apple Silicon, running macOS 14 Sonoma or later
- Xcode 16 or later, or a Swift 6 toolchain

## Building

```sh
swift build                                   # build the CLI, daemon and libraries
swift test                                    # run the unit tests
swift format lint --recursive Sources Tests   # lint
./scripts/sign-dev.sh                         # build and ad-hoc sign maw and mawd
swift run maw --help                          # see the command surface
```

Virtualization.framework refuses to create VMs from unsigned binaries, and the daemon accepts
only a `maw` with the identifier that the script signs it with, so run `scripts/sign-dev.sh`
after any build that relinks `maw` or `mawd`.

The guest agent runs inside Linux and is built with the
[Swift Static Linux SDK](https://www.swift.org/documentation/articles/static-linux-getting-started.html),
from the swift.org toolchain and SDK that `Guest/agent/SWIFT` pins; Xcode's toolchain cannot
use the SDK. `Guest/README.md` describes their one-time installation. A local agent build is
optional, since `scripts/fetch-guest.sh` installs guest files that CI built:

```sh
scripts/build-guest-agent.sh                  # writes .build/guest-agent/maw-agent
```

### Integration tests

`scripts/integration-test.sh` runs the whole test suite, including the integration tests that
boot real virtual machines. It builds, signs `mawd`, and sets `MAW_INTEGRATION=1`.
Without that variable, `swift test` skips the integration tests. They need an Apple silicon
Mac that is not itself a virtual machine, the guest files from `scripts/fetch-guest.sh`, and a
network connection. They install test distributions named `maw-it-<time>-...` with a daemon of
their own, remove them at the end, and download the Ubuntu image only if
`~/Library/Caches/maw/images` does not have it yet. The script fails the run if the guest
agent started more than once in one boot of a machine. When a test fails, it keeps the test
daemon's logs and the agent's journal and prints where they are.

### Test groups

Tests that assert latency sit in nested suites named `Latency`, and tests that generate heavy
load in nested suites named `Load`. CI runs the tests in three groups, so that load never
delays a latency test: every other test in parallel, then the latency tests one at a time,
then the load generators one at a time. It then checks that every test ran in exactly one group
(`docs/decisions/0018-test-groups.md`). To run the groups the way CI does:

```sh
swift build --build-tests
scripts/test-groups.sh all .build/test-results
```

### Running tests with only the Command Line Tools

Some Command Line Tools releases ship `Testing.framework` but don't put it on the compiler's
framework search path, so `swift test` fails with `no such module 'Testing'`. Installing Xcode
fixes this. Without Xcode, pass the paths yourself:

```sh
DEV=/Library/Developer/CommandLineTools/Library/Developer
swift test -Xswiftc -F -Xswiftc $DEV/Frameworks \
    -Xlinker -rpath -Xlinker $DEV/Frameworks -Xlinker -rpath -Xlinker $DEV/usr/lib
```

### After a change of the guest protocol or the daemon interface

`maw`, `mawd`, the guest files, and the app refuse each other when they come from builds with a
different guest protocol (`guestAgentVersionMismatch`, `docs/protocol.md`) or daemon interface
(`daemonVersionMismatch`, `docs/daemon.md`). The installed daemon is the `mawd` in this working
tree, so every `swift build` replaces the program that launchd starts next. After pulling such a
change, with the app closed and from the repository's root:

```sh
.build/out/Products/Debug/maw --shutdown          # 1. stop every machine with the old build
git pull --ff-only                                # 2. the new sources
scripts/fetch-guest.sh <branch>                   # 3. guest files that CI built for the branch
./scripts/sign-dev.sh                             # 4. build and sign maw and mawd
.build/out/Products/Debug/mawd install            # 5. restart the daemon from the new build
(cd App && xcodegen && xcodebuild build -project maw.xcodeproj -scheme maw \
    -configuration Debug -skipPackagePluginValidation)   # 6. rebuild the app
.build/out/Products/Debug/maw -- uname -r         # 7. check: prints the guest kernel's release
```

- `scripts/fetch-guest.sh` takes the newest successful Guest workflow run of this repository on
  the branch, without a branch `main`, whose files match the checked-out `HEAD`: built from
  `HEAD`, or from an ancestor of it after which no path that `.github/workflows/guest.yml`
  watches changed, as a later line then says. It names that run's commit in its first line, and
  any newer successful run that it skipped. Without such a run it refuses and says what to do:
  `git fetch` or `git pull --ff-only` when the newest run's commit is missing or ahead, or wait
  for or look at the Guest run that includes the change. It also refuses uncommitted changes to
  those paths, which step 4 would build into the daemon but no Guest run contains, and files
  whose `manifest.json` names another commit than the run's.
- Step 1 matters because `fetch-guest.sh` replaces the guest files without stopping any
  machine. `maw --shutdown` does nothing when the daemon does not run. From daemon interface
  version 17 on, it refuses while a distribution is busy, for example with an upgrade; run it
  again when that has finished. Start no distribution between step 1 and step 5.
- After a change of the daemon interface, step 5 is `mawd install --force`: the new `mawd` cannot
  ask the old daemon whether a distribution is busy, and without `--force` it changes nothing.
  Run it only after step 1 has succeeded, so that no distribution runs that `--force` could
  interrupt. Otherwise `mawd install` asks the daemon, which refuses while a distribution is busy.
- Run `scripts/sign-dev.sh` after every later `swift build` or `swift test`, which remove the
  signature that the daemon needs.

### Privacy questions for development builds

Distributions reach the Mac's files through `mawd` (`/mnt/mac`, below), so macOS's privacy
protection asks about `mawd` the first time a distribution opens a protected folder, such as
`~/Desktop`, `~/Documents`, or `~/Downloads`. A development build is signed ad hoc, and macOS
treats every build whose code differs as a new program: after each such build, the question
comes back for every protected folder, also for those allowed before. Folders that need Full
Disk Access, such as `~/Library/Mail`, are refused without a question. Phase 13 signs the
release build, so that an answer lasts across updates
([docs/known-limitations.md](docs/known-limitations.md)).

When installing the build of phase 07's first pull request, the owner answers Allow for
Desktop, Documents, and Downloads, and grants `mawd` no Full Disk Access. An answer can be
changed later in System Settings → Privacy & Security → Files and Folders, under `mawd`.

## Using maw

`maw` runs Linux distributions through the maw daemon, `mawd`, which launchd starts when `maw`
needs it.

1. Install the guest files and build. `scripts/sign-dev.sh` builds `maw` and `mawd` and signs
   them: `mawd` needs the virtualization entitlement, and the daemon accepts only a `maw`
   signed by the script.

   ```sh
   scripts/fetch-guest.sh
   scripts/sign-dev.sh
   ```

2. Put the build directory on your `PATH`, for example in `~/.zshrc`:

   ```sh
   export PATH="$HOME/path/to/maw/.build/debug:$PATH"
   ```

3. Register the daemon with launchd, once. Run it again after rebuilding, so that a running
   daemon restarts with the new build.

   ```sh
   mawd install
   ```

### Installing Ubuntu

```sh
maw --list --online     # the distributions that can be installed
maw --install           # Ubuntu 24.04 LTS, the recommended one
```

maw downloads the image (388 MB, once; an interrupted download resumes), verifies its SHA-256,
and asks for the name and password of your Linux account. The name does not need to match your
Mac user name; the password is what `sudo` asks for. The installation takes about 10 seconds
after the download, and ends in a shell in the new distribution. Ctrl-C at any point cancels
it and leaves nothing behind but the download in the image cache, complete or partial. To install without a terminal, name the
user and give the password on standard input:

```sh
printf '%s\n' "$password" | maw --install -u ayse
```

The questions go to the terminal itself, `/dev/tty`, not to standard output or standard
error, so `maw --install 2>&1 | tee install.log` keeps the progress in a file and still asks
on the terminal; neither the questions nor the answers reach the file.

[`docs/distributions.md`](docs/distributions.md) describes what the installation does and
changes, and where its files are.

### First steps

```sh
maw                             # a login shell as your user, in the current directory
maw -- sudo apt update          # package management
maw -- uname -r                 # the maw kernel, 6.18.x-maw
maw -u root -- id -u            # run as root: prints 0
maw -e sh -c 'exit 3'; echo $?  # -e runs the command directly, without a shell: prints 3
echo hello | maw -e cat         # standard input reaches the command: prints hello
maw --status                    # the daemon, its virtual machines, and their sessions
maw --shutdown                  # stop every virtual machine, unless a distribution is busy
maw --version                   # the versions of maw, the daemon, and the guest files
```

The first command starts the daemon and boots the distribution, which takes under a second;
later commands reuse it, and shells in several terminals share it. It stops a minute after the
last session ends, and the daemon exits after five idle minutes. A session ends when its
command or shell exits. Without an installed distribution, `maw` reports that none is installed
and names `maw --install`.

**How `maw --` joins its arguments.** `maw <command> [<argument>...]` and `maw -- <command>`
join their arguments with spaces into one command line for your Linux shell, as `wsl.exe`
does, so the quoting of your Mac shell is lost: `maw -- sh -c 'echo a; echo b'` runs
`sh -c echo a; echo b`, which prints an empty line and then `b`. Keep the arguments intact in
one of two ways:

```sh
maw -e sh -c 'echo a; echo b'   # -e runs the command directly: prints a and b
maw -- 'echo a; echo b'         # one quoted command line for the Linux shell: the same
```

### The working directory

`maw` starts Linux in the directory you are in on the Mac, under `/mnt/mac`:

```sh
cd ~/Projects/app && maw -- pwd    # /mnt/mac/Projects/app
cd ~ && maw -- pwd                 # /mnt/mac
cd /tmp && maw -- pwd              # your Linux home directory, and on standard error:
                                   # maw: /private/tmp is not shared with Linux; starting in
                                   # the home directory.
```

- **Outside your home directory**, such as in `/tmp` or `/Volumes/USB`, Linux cannot see the
  directory, so the session starts in your Linux home directory, and `maw` says so in one line
  on standard error. The same happens when the directory you are in was deleted, or when Linux
  cannot enter it, for example because `/mnt/mac` is not mounted; `maw` then says why.
- **`--cd`** chooses the directory: `--cd /tmp` is Linux's `/tmp`, `--cd ~/src` a directory
  under your Mac home directory, `--cd ../other` a path relative to where you are, and
  `--cd '~'` your Linux home directory. A Mac path outside your home directory, such as
  `--cd /Volumes/USB`, is an error, and so is a `--cd` directory that Linux cannot enter.
- **Quote the `~`.** Your Mac shell turns an unquoted `~` into your Mac home directory before
  `maw` sees it, so `maw --cd ~ -- pwd` prints `/mnt/mac`, and `maw --cd '~' -- pwd` prints
  your Linux home directory.
- **Shells are logind sessions** in any directory: `loginctl` lists them, and
  `XDG_RUNTIME_DIR` and `systemctl --user` work.
- **Tabs of the terminal app** start in your Linux home directory: a new tab has no Mac
  directory of its own.

### Translating paths with mawpath

`mawpath` runs inside every distribution and translates paths, as `wslpath` does in WSL:

```sh
mawpath /Users/you/Projects/app     # Mac to Linux, the default: /mnt/mac/Projects/app
mawpath -u /Users/you/Projects/app  # the same, -u stated
mawpath -m /mnt/mac/Projects/app    # Linux to Mac: /Users/you/Projects/app
mawpath -a -m .                     # the Mac path of the current directory
mawpath -a src                      # an absolute result for a relative path
```

Without `-a`, a relative path gives a relative result. A path that the other side cannot see,
outside `/mnt/mac` or outside your Mac home directory, is an error, and the path need not
exist. `mawpath --help` describes the flags. maw links `/usr/local/bin/mawpath` to its guest
agent when a distribution starts; if `/usr/local/bin` is missing or is a link, the console log
says so ([docs/distributions.md](docs/distributions.md#mawpath)).

### The Mac's files in Linux (/mnt/mac)

Your home directory is `/mnt/mac` in every distribution, as `C:` is `/mnt/c` in WSL:

```sh
maw -- ls /mnt/mac                            # your Mac home directory
maw -- cat /mnt/mac/Projects/app/README.md    # ~/Projects/app/README.md on the Mac
```

- **It is read-write, with your rights.** Root and the distribution's user can read and change
  everything in your home directory that you can, `~/.ssh` and `~/Library` included. Run only
  software that you would run on the Mac itself ([docs/security.md](docs/security.md)).
- **Every file shows your Linux user as its owner**, so `git` and other tools that check
  ownership accept your projects. Other Linux users are held to each file's mode, and on the
  Mac every file that Linux creates is yours.
- **macOS asks about `mawd`** the first time a distribution opens `~/Desktop`, `~/Documents`,
  `~/Downloads`, or another protected folder. If you refuse, the folder shows as `Operation not
  permitted` in Linux, not as an empty folder, while it is a folder inside the shared home
  directory. A folder that `macShareFolders` names is checked at each start instead: if `mawd`
  may not read it, the distribution does not start, and `maw` says which folder and how to
  allow it. To change the answer, open System Settings →
  Privacy & Security → Files and Folders, and switch the folder on or off under `mawd`.
  Folders that need Full Disk Access, such as `~/Library/Mail`, are refused without a
  question.
- **Names ignore case.** The Mac's volume does not tell `a` from `A`, so in `/mnt/mac` they are
  one file: `echo 1 > a; echo 2 > A` leaves one file, `a`, holding `2`. A rename that changes
  only the case, such as `mv notes Notes`, fails with "are the same file"; rename through
  another name instead. Names with letters such as `ç` arrive as they were written.
- **Absolute links work only on the side that made them.** A link to `/Users/you/...` made on
  the Mac leads nowhere in Linux, and one to `/mnt/mac/...` made in Linux leads nowhere on the
  Mac. Relative links work on both sides.
- **Listing large directories is slower than on the Mac**: `ls -l` of 10,000 files took
  1.2 s in Linux in the official measurements, and 0.08 s on the Mac in the development
  figures; the two come from runs under different load. In the official measurements, a
  1 GiB file was written at 1,185 MB/s and read at 2,635 MB/s, and a second `git status` in a
  clone of maw's repository took 41 ms. All are medians of 5 runs on an M1 Pro;
  [decision record 0021](docs/decisions/0021-mac-share.md) has every figure and how it was
  measured.
- **Just after a change on the Mac**, Linux can for a fraction of a second still see the old
  size of a file or the old contents of a directory that was replaced.
- **Only your home directory is shared**, not `/Volumes` or `/tmp`.

If the share cannot be mounted, the distribution still starts, and its console log,
`~/Library/Logs/maw/<name>.log`, has a line `maw-initramfs: /mnt/mac is not mounted:` with the
reason. [docs/distributions.md](docs/distributions.md#the-macs-files-mntmac) describes the
mount.

### Reaching a Linux server from the Mac as localhost

A server that a distribution runs is reachable on the Mac as `localhost`, as in WSL, with no
command and no setting:

```sh
maw -- python3 -m http.server 8000      # in Linux
curl -s localhost:8000 | head -3         # on the Mac, or open http://localhost:8000 in Safari
```

- **What is forwarded.** Every TCP port on which a running distribution listens, on `0.0.0.0`,
  `::`, `127.0.0.1`, or `::1`, is forwarded to the same port on the Mac's `127.0.0.1` and `::1`,
  within a second of the server starting, and ends within a second of the server stopping or
  when the distribution stops. A server bound to the guest's `127.0.0.1` is forwarded too.
  Other machines on your network cannot reach it: maw listens on the Mac's loopback addresses
  only, and any program on this Mac, including other users' programs, can connect.
- **The Mac's ports come first.** A port that a Mac program uses, or that another distribution
  already forwards, is not forwarded, and maw never picks another port. Once the port is free
  on the Mac, restart the server in Linux. While a distribution forwards a port, a Mac program
  that wants it may fail to bind it, or bind it without receiving `localhost` connections; stop
  the Linux server, or run `maw --terminate <name>`.
- **Ports below 1024 are not forwarded**: macOS reserves them on the loopback addresses for
  administrators. Use port 1024 or above, such as 8080 instead of 80.
- **UDP is not forwarded.**
- The distributions screen shows the forwarded ports (`forwarded  localhost:8000 → 8000`), and
  the reason for each port that was not forwarded when the pointer rests on the row.
  [docs/decisions/0023-localhost-forwarding.md](docs/decisions/0023-localhost-forwarding.md)
  describes the design.

### DNS in Linux, VPNs included

Linux looks names up through the Mac's own resolver, as WSL's DNS tunneling does: a name that
the Mac resolves, through a VPN, a corporate DNS server, or a resolver file under
`/etc/resolver/`, resolves in Linux too, and stops resolving when the Mac stops resolving it,
without restarting the distribution.

```sh
maw -- getent hosts github.com           # an address, through the Mac
maw -- resolvectl status                 # the DNS server is 169.254.77.53, the guest agent
```

- Every distribution with systemd-resolved, as Ubuntu has, uses it, and nothing is written into
  the distribution: maw configures it in `/run` at every boot. The DNS server of the virtual
  network, `192.168.64.1`, is not used.
- A name without dots, such as `buildhost`, is tried with the Mac's search domains.
- A, AAAA, CNAME, MX, TXT, SRV, and PTR records are answered; other types are not supported.
- The daemon's log, `~/Library/Logs/maw/mawd.log`, counts the answers once a minute, without
  names.
  [docs/decisions/0024-dns-through-the-mac.md](docs/decisions/0024-dns-through-the-mac.md)
  describes the design.

### Running Mac programs from Linux

As WSL runs Windows programs from Linux, a distribution runs Mac programs, as you, with this
terminal, these streams, and their exit status:

```sh
mac sw_vers -productVersion              # the Mac's version
echo hello | mac cat                     # standard input and output
mac top                                  # full screen in the Linux terminal
cd /mnt/mac/Projects && mac pwd          # /Users/<you>/Projects
/mnt/mac/bin/tool                        # a Mac program under /mnt/mac runs directly
MAWENV=FOO FOO=bar mac env               # FOO is passed on; other variables are fixed
```

- Only root and the distribution's default user may, and not from a container. Arguments reach
  the Mac program unchanged; `mawpath -m` translates a path. Outside `/mnt/mac`, the program
  starts in your Mac home directory.
- The program sees a terminal only when Linux's standard input and output are terminals: then
  Ctrl-C and Ctrl-Z act on the Mac. Otherwise each stream is a pipe, so `echo x | mac ls` lists
  one name per line. In both cases a program that Ctrl-C ends ends `mac` by the same signal,
  so a shell loop of Mac programs stops at the first Ctrl-C, as a loop of Linux programs does.
- A program started in the background gets pipes. In the background, as with `mac sleep 100 &`
  or after Ctrl-Z and `bg`, `mac` reads no terminal in either case: the program runs to its end
  whatever you type, and one that reads the terminal waits until `fg`, where a Linux program
  would stop by SIGTTIN until then.
- When the Linux process ends, its Mac program ends, its background children included, and so
  does every Mac program of a distribution when the distribution stops.
- Output that `mac` cannot write is never reported as a success. When the reader has gone, as
  in `mac cat file | head -n 1`, `mac` ends by SIGPIPE without a message, as a Linux program
  does. When the output cannot be written for another reason, as on a full disk, `mac` prints
  one line on standard error and exits with 255, or with the program's own status or signal if
  the program failed itself; a program that ends by SIGPIPE because `mac` stopped taking its
  output did not fail itself. `pbpaste` does the same, with status 1. A closed standard stream
  is `/dev/null` for a Mac program, so what the program writes there is discarded.
  [docs/decisions/0025-mac-commands.md](docs/decisions/0025-mac-commands.md), "Correction of
  2026-12-19", records the details.
- **A Mac program from Linux uses the privacy permissions that you gave `mawd`, and a question
  that it causes names `mawd`.** Allowing `mawd` access to Documents lets every distribution
  read it this way.
- Switch it off for a distribution, without starting it, and on again:

  ```sh
  maw --manage Ubuntu-24.04 --set-interop false
  maw --list --verbose                     # INTEROP: off
  maw --manage Ubuntu-24.04 --set-interop true
  ```

  Switching off ends the distribution's running Mac programs, refuses a `pbcopy`, `pbpaste`, or
  `xdg-open` that is still in progress, and refuses later requests. It is your choice, not a
  boundary: the distribution's root and default user can switch it on again by writing its
  `distro.json` through `/mnt/mac`. So `maw --import <name> <file> --set-interop false` does not
  make an archive safe; importing an archive is running its programs as you.
- [docs/decisions/0025-mac-commands.md](docs/decisions/0025-mac-commands.md) describes the design,
  and [docs/security.md](docs/security.md), "Mac programs from Linux", what it allows.

### Running x86_64 Linux programs

x86_64 Linux programs run in a distribution through Apple's Rosetta, as arm64 ones do:

```sh
./some-x86_64-program        # runs through Rosetta
file ./some-x86_64-program   # ELF 64-bit LSB executable, x86-64
```

- On macOS 27 and later, Intel binary translation is part of macOS, and nothing needs
  installing.
- On macOS 14 to 26, Rosetta must be installed on the Mac. maw does not install it: run
  `softwareupdate --install-rosetta`, which asks for an administrator's password, and then
  `maw --terminate <name>` for each running distribution. `maw --status` shows whether maw sees
  Rosetta.
- `setuid` and `setgid` x86_64 programs run with their caller's rights, not their own.
- A dynamic x86_64 program needs its x86_64 libraries in the distribution, which maw does not
  provide.
- `maw --manage <name> --set-rosetta false` switches Rosetta off for one distribution, and
  `rosetta = false` in `~/.mawconfig` for every one without a switch of its own (see
  "Settings"), from each machine's next start. x86_64 programs then fail with `Exec format
  error`.

[docs/decisions/0028-rosetta.md](docs/decisions/0028-rosetta.md) describes the design, and
[docs/security.md](docs/security.md), "Rosetta", what it allows.

### The Mac's clipboard and opening on the Mac

```sh
echo hello | pbcopy                      # to the Mac's clipboard; Cmd-V pastes it
pbpaste > notes.txt                      # from the Mac's clipboard
xdg-open https://example.com             # in the Mac's default browser
xdg-open /mnt/mac/Documents/report.pdf   # in its Mac application
xdg-open .                               # a folder under /mnt/mac in the Finder
```

- `pbcopy` and `pbpaste` carry plain text, as UTF-8, up to 16 MiB, byte for byte, whatever the
  Linux locale. Text that is not UTF-8, or larger, is refused with a message, and the clipboard
  stays as it was.
- **`pbpaste` gives Linux whatever you copy**, passwords included, except items that a password
  manager marks as concealed or transient: those it refuses, with status 1.
- `xdg-open` opens `http`, `https`, and `mailto` URLs, and files and folders whose real path is
  under your home directory. It refuses other URL schemes, applications and other bundles and
  packages, executables, Terminal command files, installers, disk images, location files and
  aliases, configuration profiles, Shortcuts files, Wallet passes, certificates and keychains,
  fonts, calendar files, contact cards, books, and audiobooks. Programs that open a browser
  through `xdg-open`, `x-www-browser`, or `BROWSER`, which maw's sessions set to `xdg-open`, such
  as Python's `webbrowser`, open it on the Mac.
- While your Mac's screen is locked, all three are refused; Mac programs still run.
- The switch above turns them off with Mac programs. These limits protect you from programs
  that pass text they did not choose to `xdg-open` or `pbpaste`; they are not a boundary against
  the distribution itself, which can run `mac pbpaste` or `mac open`.
- [docs/decisions/0026-clipboard-and-open.md](docs/decisions/0026-clipboard-and-open.md)
  describes the design, and [docs/security.md](docs/security.md), "The clipboard and opening,
  from Linux", what it allows.

### Managing distributions

```sh
maw --list                      # the installed distributions; * marks the default
maw --list --verbose            # with the state of each virtual machine (also maw -l -v)
maw --list --running            # only the distributions whose virtual machine runs
maw --list --quiet              # the names only, one per line, for scripts (also maw -l -q)
maw --set-default Work          # plain maw now opens Work (also maw -s Work)
maw --terminate Work            # stop Work's virtual machine and no other (also maw -t Work)
```

Names are matched without regard to case, and maw prints each as it was installed. A catalog
alias such as `Ubuntu` is not an installed name; use the name that `maw --list` shows.
`--set-default` and `--terminate` print nothing when they succeed at once, and neither starts a
virtual machine: `--terminate` of a distribution that is not running succeeds at once.

`--terminate` and `--shutdown` wait until the distribution has shut down, and say so after 5
seconds. A distribution that has not shut down after 100 seconds is stopped by force.

`--terminate` and `--shutdown` stop nothing while a distribution that they would stop is busy:
while a package operation holds dpkg's lock, `unattended-upgrade` runs, or a program blocks the
shutdown through logind, or when the distribution cannot say within half a second. They name
each such distribution with the reason and exit with status 1; `--shutdown` then stops none.
Run the command again when that has finished, or add `--force` to stop it anyway:

```sh
maw --terminate Work --force    # stop Work even while it upgrades packages
maw --shutdown --force          # stop every virtual machine, busy or not
```

A forced stop can interrupt a package operation and leave packages half-installed; `sudo dpkg
--configure -a` finishes them, and `maw --status` warns after the next start when dpkg reports
unfinished packages.

`--terminate` ends every session in the distribution, and each reports that the virtual machine
stopped because `maw --terminate` was run. The next command there starts the machine again.
`--running` also lists the distributions whose machine is starting or stopping, so this loop
stops every distribution that has a machine:

```sh
for name in $(maw --list --running --quiet); do maw --terminate "$name"; done
```

With no distribution installed, `maw --list` says so and exits with status 1, as plain `maw`
does; `maw --list --quiet` prints nothing and exits with 0. With none running,
`maw --list --running` prints "No distribution is running." and exits with 0.

### Removing, exporting, and importing a distribution

```sh
maw --unregister Work                    # ask, then stop Work and delete it with its disk
maw --unregister Work --yes              # the same without the question
maw --export Work work.tar               # write Work's root file system to a tar archive
maw --export Work work.tar.gz            # compressed, chosen by the file's extension
maw --export Work work.tar --format tar.xz   # or by --format: tar, tar.gz, or tar.xz
maw --export Work - | ssh other-mac 'cat > work.tar'   # the archive to standard output
maw --import Copy work.tar.xz            # create Copy from a tar archive
maw --import Copy work.tar -u ayse       # with ayse, a user in the archive, as its default user
maw --export Work - | maw --import Copy -   # copy Work through a pipe
```

`--unregister` permanently deletes the distribution's disk and every file in it. On a
terminal it asks "Delete Work and its disk for good? [y/N]" and goes on only after `y` or
`yes`; without a terminal on standard input, as in a script, and with `--yes`, it asks
nothing. It stops the distribution's virtual machine first, which ends its sessions with the
reason "maw --unregister was run", and deletes its logs. If it was the default, maw names the
new default on standard error.

`--export` writes the root file system of a stopped distribution; stop a running one with
`maw --terminate` first. maw creates the file itself with mode 600, because the archive
holds `/etc/shadow` and every user's files, and never replaces an existing file. The format
follows the extension, as `tar -a` does: `.tar.gz`, `.tgz`, and `.gz` give `tar.gz`;
`.tar.xz`, `.txz`, and `.xz` give `tar.xz`, in any case; any other name, and `-`, give an
uncompressed `tar`. A `--format` that is given always wins. Progress goes to standard error,
and Ctrl-C cancels the export and removes the file. POSIX ACLs are not kept
([`docs/known-limitations.md`](docs/known-limitations.md)).

`--import` creates a distribution from a tar archive, such as one from `maw --export` or
`wsl.exe --export`, uncompressed or compressed with gzip, bzip2, xz, compress, or lzip, or from
standard input for `-`. It keeps the archive's
users, files, and locale, and changes only what the distribution needs to boot in maw: its host
name, its network, its machine ID, and a new MAC address. No user is created and no password is
asked. Sessions run as the user that `-u` names, or else as the default user of the archive's
`/etc/maw.conf` or `/etc/wsl.conf`, or else as `root`; maw's last lines name that user. An
archive whose files are all under one directory, or whose `/sbin/init` is not systemd, is
refused. If the first start fails, the distribution stays installed, and maw names its console
log. [`docs/distributions.md`](docs/distributions.md) lists what the import changes.

> **Importing an archive runs its programs with your files.** They run at the import's first
> start and at every later start of the distribution, as you, with read-write access to your
> home directory through `/mnt/mac`. Import only archives that you trust, as you would run
> only programs that you trust ([docs/security.md](docs/security.md)).

To remove the daemon, which stops its virtual machines first:

```sh
mawd uninstall
```

Like `maw --shutdown`, it changes nothing while a distribution is busy, or when the running
daemon cannot be asked, for example one from a build with another daemon interface. `mawd
uninstall --force` removes it anyway; `mawd install --force` replaces it in the same way.

Logs are in `~/Library/Logs/maw`: `mawd.log` for the daemon, `<distribution>.log` for each
distribution's console, including how each shutdown went, `install/<distribution>.log` for
its installation or import, and `export/<distribution>.log` for its last export. Each has a
limit: a log that has reached 10 MiB gets the ending `.1`, as in `mawd.log.1`, in place of an
older one, and a new file begins. [`docs/daemon.md`](docs/daemon.md) describes the daemon in
detail.

### Settings

`~/.mawconfig` holds the settings for every distribution, in the format of WSL's `.wslconfig`:
one `[maw]` section of `key = value` lines; a line that begins with `#` or `;` is a comment.
maw never writes the file; without it, every default applies.

```ini
[maw]
# Each machine's memory and CPUs.
memory = 8GB
processors = 4
# Stop a machine 5 minutes after it was last used.
vmIdleTimeout = 5m
```

| Setting | Default | Values |
|---------|---------|--------|
| `memory` | half of the Mac's memory | 1GB to the Mac's memory less 2 GB |
| `processors` | every CPU of the Mac | 1 to the Mac's CPU count |
| `vmIdleTimeout` | `60s` | `1s` to `24h`, or `never` |
| `daemonIdleTimeout` | `300s` | `30s` to `1h`: when the daemon exits with nothing to do |
| `diskSync` | `full` | `full`, or `fsync`, which is faster but may lose a flush in a crash or power loss of the Mac |
| `localhostForwarding` | `true` | `false` forwards no port to the Mac |
| `interop` | `true` | `false` switches Mac programs off |
| `rosetta` | `true` | `false` switches Rosetta off |
| `macShare` | `readWrite` | `readOnly`, `off`, or `folders`: what `/mnt/mac` holds (below) |
| `macShareFolders` | empty | with `macShare = folders`, the folders to share, such as `Projects, src` |
| `swap` | `0` | the size of each distribution's swap file, `1MB` to `64GB`; it takes that much of the Mac's disk |
| `dnsTunneling` | `true` | `false` leaves DNS to the virtual network's server instead of the Mac's resolver |

Sizes take `B`, `KB`, `MB`, `GB`, or `TB`, each a power of 1,024; durations take `ms`, `s`,
`m`, or `h`, and a plain number is milliseconds. Keys and `true` and `false` may be in any case.

- **When a setting applies.** At each machine's next start; `daemonIdleTimeout` from the
  daemon's next idle period. `maw --status` names each running distribution that started with
  other settings; `maw --terminate <name>` applies the new ones at its next start.
- **Mistakes.** A value that is invalid, or outside its limits, stops every distribution from
  starting, with a message that names the line and the fix: maw never falls back to a default
  that gives a machine more than you chose. An unknown key, a key outside `[maw]` (such as
  `[wsl2]`), and a key given twice (the last one counts) are warnings, which `maw --status` and
  the command that starts a machine print.
- **A distribution's own switch wins.** `maw --manage <name> --set-interop` and `--set-rosetta`,
  also with `--import`, store `true` or `false` for that distribution, whatever `~/.mawconfig`
  says; `maw --list --verbose` shows the values in effect.
- **What keeps a machine running.** A session, an open connection to a forwarded port, or a
  running Mac program, clipboard, or open request. So does the installation or upgrade of
  packages, Ubuntu's automatic upgrades included, and a program run with
  `systemd-inhibit --what=shutdown --mode=block <command>`; `mawd.log` then says why the
  distribution was not stopped. A server that only listens does not. The idle
  timeout stands still from the moment the Mac starts to go to sleep until it wakes, including
  dark wakes of less than five minutes, and after the wake maw sets each running distribution's
  clock.
- **The clock comes from the Mac.** maw sets each running distribution's clock from the Mac's
  after a start, after a wake, every 30 seconds, and when the Mac's clock is changed, and
  systemd-timesyncd does not start, so Ubuntu's image sends no NTP queries. Another NTP client,
  which you run yourself or which an imported distribution enables, such as chrony, would pull
  the clock away from the Mac's between maw's corrections.
- **Newer guest files.** A value of `swap` or `dnsTunneling` that the installed guest files cannot
  apply stops the start as a mistake does; `scripts/fetch-guest.sh` installs the current ones.
- **The share of your home directory** (`macShare`):
  - `readWrite` is `/mnt/mac` as before.
  - `readOnly` mounts it read-only: `findmnt /mnt/mac` shows `ro`, and a write fails with
    "Read-only file system".
  - `off` gives no `/mnt/mac` at all.
  - `folders` gives only the folders that `macShareFolders` names, each directly in your home
    directory, at `/mnt/mac/<name>`. A missing folder, a file, or a symbolic link stops the
    start with a message that names it.
  - Under `off` and `folders`, a Mac directory that the share leaves out starts `maw` in the
    Linux home directory with a notice, `maw --cd` to one fails, and `mawpath`, `mac`, and
    `xdg-open` say why they refuse a path. A protected folder such as `Desktop` still needs
    your answer when macOS asks about `mawd`, which happens at the first start that shares it;
    if `mawd` may not read it, the start fails with a message that names the folder and how to
    allow it in System Settings > Privacy & Security > Files & Folders.
  - `maw --status` shows each running machine's share in the column SHARE.
- **Whether the switches hold.** The settings, like every `distro.json`, are files in your
  home directory, so a distribution that can write `/mnt/mac` can change them
  ([docs/security.md](docs/security.md)).
  - With `macShare = readOnly` or `off` and Mac programs off (`interop = false`) no
    distribution can, once every running machine has started with those settings. A Mac
    program runs as you and reaches every file without the share.
  - With `folders`, maw cannot tell whether a shared folder lets a distribution run programs
    as you.
  - `maw --status` and `maw --list --verbose` say which applies.

#### In the distribution: `/etc/maw.conf`

Each distribution's `/etc/maw.conf`, like WSL's `wsl.conf`, applies from its next start
(`maw --terminate <name>` first). It can turn a feature off, never on against the Mac's setting.

```ini
[user]
default = ayse
[automount]
enabled = false
[interop]
enabled = false
rosetta = false
browser = false
[boot]
command = "service postgresql start"
```

- `[user] default` is the user of a session without `-u`.
- `[automount] enabled = false` leaves `/mnt/mac` out; `[interop] enabled = false` turns Mac
  programs, the clipboard, and opening on the Mac off; `rosetta = false` turns x86_64 programs off.
- `[boot] command` runs as root through `/bin/sh` at every start; no session waits for it.
- `browser = false` stops maw from setting `BROWSER=xdg-open`, which maw's own sessions and
  systemd's services, the user's included, have. Programs that ssh or cron starts do not have it.
  For ssh and login shells, add `BROWSER=xdg-open` to `/etc/environment`; for cron, add the same
  line at the top of the crontab.
- `maw --list --verbose` shows what a running distribution turned off.

[0029](docs/decisions/0029-settings.md) and [0030](docs/decisions/0030-guest-settings-and-lifecycle.md)
describe the design.

### VS Code Remote-SSH

VS Code's Remote-SSH extension, and any ssh client, can work in a distribution through an ssh
server that you install in it. maw installs nothing for this, on the Mac or in Linux. The
examples use `Ubuntu-24.04`.

**In the distribution.** First a drop-in that keeps the server on Linux's own loopback address
and refuses passwords, then the server. Without the drop-in, the server listens on every address
of the distribution, including the one that every user of your Mac can reach, and accepts
passwords. The last command shows the server listening on `127.0.0.1:22` only:

```sh
maw -d Ubuntu-24.04 -u root -e sh -c 'mkdir -p /etc/ssh/sshd_config.d && printf "ListenAddress 127.0.0.1\nPasswordAuthentication no\n" > /etc/ssh/sshd_config.d/maw-local.conf'
maw -d Ubuntu-24.04 -u root -e apt-get update
maw -d Ubuntu-24.04 -u root -e apt-get install -y openssh-server
maw -d Ubuntu-24.04 -e ss -ltn
```

**A key.** Create one on the Mac, and add its public half to your Linux account:

```sh
ssh-keygen -t ed25519 -C maw-ubuntu -f ~/.ssh/maw_ubuntu
maw -d Ubuntu-24.04 -e sh -c 'umask 077; mkdir -p ~/.ssh; cat >> ~/.ssh/authorized_keys' < ~/.ssh/maw_ubuntu.pub
```

**(b) Through maw, the recommended way.** Add this entry to `~/.ssh/config`, with your Linux
user name, which `maw -d Ubuntu-24.04 -e id -un` prints, and maw's full path, which
`command -v maw` prints, because VS Code may start ssh without your shell's `PATH`:

```
Host maw-ubuntu
    User <your Linux user>
    IdentityFile ~/.ssh/maw_ubuntu
    IdentitiesOnly yes
    ProxyCommand /path/to/maw -d Ubuntu-24.04 -e sh -c 'for i in $(seq 50); do ss -Hltn "sport = :22" | grep -q . && break; sleep 0.1; done; exec nc 127.0.0.1 22'
```

`ssh maw-ubuntu` then connects, and VS Code lists `maw-ubuntu` under "Remote-SSH: Connect to
Host…". The connection is a maw session: it opens no port on the Mac, works with `localhost`
forwarding switched off, starts the distribution if it is stopped, and keeps it running while VS
Code is connected. The loop waits up to 5 seconds for the server to listen: a command that starts
the distribution runs before the distribution's services have started, and `nc` alone then finds
no server. ssh uses the first value that it finds for each setting, so an earlier `Host *` entry
that sets `User` or `ProxyCommand` takes precedence over this one.

**(a) Through `localhost` forwarding.** The server can also listen on a second port of 1024 or
above, which maw forwards to the Mac while the distribution runs:

```sh
maw -d Ubuntu-24.04 -u root -e sh -c 'printf "Port 22\nPort 2222\n" >> /etc/ssh/sshd_config.d/maw-local.conf && systemctl daemon-reload && systemctl restart ssh.socket'
ssh -p 2222 -i ~/.ssh/maw_ubuntu <your Linux user>@localhost
```

Every user of your Mac can reach a forwarded port, so the key is then the only protection. The
distribution must already be running, as with any forwarded server, and a connection keeps it
running.

**Removing it.**

```sh
maw -d Ubuntu-24.04 -u root -e apt-get purge -y openssh-server
maw -d Ubuntu-24.04 -u root -e rm -f /etc/ssh/sshd_config.d/maw-local.conf
maw -d Ubuntu-24.04 -e sh -c 'sed -i "/ maw-ubuntu\$/d" ~/.ssh/authorized_keys'
```

Then delete the `Host` entry from `~/.ssh/config`, and `~/.ssh/maw_ubuntu` and its `.pub` file.
Some of what came with the server stays: `apt-get autoremove --purge` removes most of the other
packages, but keeps `ssh-import-id`, which Ubuntu's `cloud-init` suggests; the system user `sshd`
and the directory `/etc/ssh/sshd_config.d`, which the purge leaves because the drop-in is still in
it, remain; and an `openssh-client` that the installation upgraded to the server's version stays
upgraded. [docs/security.md](docs/security.md), "ssh into a distribution", describes who can
reach the server.

## Booting the guest on your Mac

> **Build with `scripts/sign-dev.sh`, not `swift build`, before you boot.** Virtualization.framework
> only runs virtual machines for executables signed with the virtualization entitlement, and
> every `swift build` or `swift test` that relinks `mawd` removes the signature.
> `scripts/sign-dev.sh` builds and signs in one step. If you forget, `mawd` stops with a
> message that names the script.

`mawd debug-boot` boots the guest kernel and initramfs directly, without the daemon, and stops
the virtual machine when the command ends. It is useful when developing the guest:

```sh
scripts/fetch-guest.sh                                    # 1. install the CI-built guest files
scripts/sign-dev.sh                                       # 2. build and sign mawd
.build/debug/mawd debug-boot --exec -- uname -a           # 3. run one command in the guest
.build/debug/mawd debug-boot --shell                      #    or open a shell in the guest
```

`--exec -- <command> [<argument>...]` runs one command through the guest agent. Standard
input, output, and error are connected to the command, SIGINT, SIGTERM, and SIGHUP are passed
to it, and `mawd` exits with the command's exit status (128 plus the signal number if a
signal ended it, 127 if the command does not exist) once the virtual machine has shut down:

```sh
echo hello | .build/debug/mawd debug-boot --exec -- cat             # prints hello
.build/debug/mawd debug-boot --exec -- sh -c 'exit 3'; echo $?      # prints 3
```

`--shell` runs `/bin/sh -l` in the guest on a pseudo-terminal that follows your terminal's
window size. Ctrl-C goes to the guest. To stop the virtual machine and return to your shell,
type `~.` at the start of a line, that is, after pressing Enter, as in ssh. `~?` lists the
escape sequences, and `~~` types a single `~`. The `~` sequences work on every keyboard
layout. Ctrl-] works as well, but needs the Option key on many non-US layouts, such as
Turkish, German, and French; `--detach-key ^Q` chooses another control key, and
`--detach-key none` turns it off.

`--interactive` connects the terminal to the guest's console (`hvc0`) instead, with the same
escape sequences. It adds `maw.debug=shell` to the kernel command line, which makes the
guest's `init` run a shell on the console. This is useful when the agent itself does not
start.

Each command reports `boot: banner after <n> ms` and, with `--exec` and `--shell`,
`boot: agent ready after <n> ms`. A command that shows the guest's console prints the banner's
time after the guest's output has ended. The guest's console is written to
`~/Library/Logs/maw/debug-boot-console.log`, which also records how the virtual machine
shut down, for example `shutdown: clean after 56 ms via the guest agent`. Run
`.build/debug/mawd debug-boot --help` for the other options, such as `--cmdline`,
`--memory`, and `--disk`. If the terminal is ever left in raw mode, for example after
`kill -9`, `stty sane` restores it.

## Running the terminal app

The terminal app, maw, lives in `App/`. Its code is the `App/MawTerminalKit` package; the
Xcode project is generated from `App/project.yml` with XcodeGen.

1. `xcodebuild -downloadComponent MetalToolchain` (once; SwiftTerm compiles a Metal shader)
2. `brew install xcodegen`
3. `cd App && xcodegen`
4. Open `maw.xcodeproj` and run the `maw` scheme. On the first build, Xcode asks you to trust
   SwiftTerm's `SwiftTermBuildInfoPlugin`; choose Trust & Enable.

Run `xcodegen` again after pulling a change to `project.yml`. The package's tests run without
Xcode's project: `swift test --package-path App/MawTerminalKit`.

### Linux tabs

⌘T, the title bar's `+`, and Shell > New Tab open a tab of the new-tab profile, which is the
default distribution unless the settings say otherwise (see "The new-tab profile" below). A
Linux tab runs the distribution's login shell, as `maw` does, and starts its virtual machine
first if it is stopped. The tab is named `linux` until the session opens, and then takes the
distribution's name. Shell > New Tab and the command palette (⌘⇧P) also offer the default
distribution, each installed distribution by name, and the local shell; the list is read from
the daemon when the menu or the palette opens.

- **Nothing installed.** When no distribution is installed, the tab opens the local shell and
  says so in one line: "No Linux distribution is installed, so this tab opened the local
  shell." When the daemon is not installed, it opens the local shell with maw's message and
  the suggestion to run `mawd install`.
- **Errors.** Any other failure to reach the daemon or to open the session is shown in the
  pane as `maw` prints it, with its suggestion. A tab never opens the local shell in place of a
  distribution in these cases, so that a command meant for Linux does not run on the Mac.
- **A new session.** When a session ends or fails, for example after
  `maw --terminate <name>`, the pane shows `[↩ new session]`. Enter starts a new session of the
  same profile in the same pane and keeps the scrollback.
- **Splits.** ⌘D and ⌘⇧D in a Linux pane open another session of the distribution that the pane
  opened.
- **Closing.** Closing a pane, a tab, or a window, or quitting the app, asks first while a
  program runs in a Linux tab, and names it, for example "sleep is still running and will be
  ended." At the shell's prompt it closes without asking.

### The new-tab profile

The settings (⌘,), page `general`, field `default profile`, choose what ⌘T opens. The app
stores the choice as `defaultProfile` in `~/Library/Application Support/maw/settings.json`:

| `defaultProfile` | ⌘T opens |
|------------------|----------|
| `default-distribution` | The default distribution, the one that `maw --set-default` chose. This is the initial value. |
| `local` | The local shell. |
| `distribution:<name>` | The distribution named `<name>`, for example `distribution:Ubuntu-24.04`. |

If the distribution that `distribution:<name>` names is not installed, ⌘T opens the default
distribution instead and says so in one line, for example "Debian-13 is not installed. This tab
opened Ubuntu-24.04, the default distribution." If nothing is installed, the tab opens the
local shell as described above.

### The clipboard, links, and pictures

What a program prints can act on the Mac, also when the text comes from a file or from another
computer that you reach with ssh. The app therefore asks first:

- **The clipboard.** When a program writes the clipboard, as Neovim and tmux do with OSC 52, a
  question lies over the pane, with the start of the text. What you type still goes to the program
  until you click the question's text, and no click counts in its first second. **Don't Allow**
  holds until the pane's session ends. In the settings (⌘,), page `general`, `programs write
  clipboard` is `ask` at first, or `on` or `off` (`clipboardWrite` in `settings.json`).
- **Links.** A ⌘-click on a link, a URL, or a path asks first, with the whole URL or the whole
  path on the Mac. A line number at its end, such as in `/mnt/mac/main.swift:12`, is left out.

A program cannot read the clipboard. What opens is an `http`, `https`, `mailto`, or `file` URL, or
an absolute path, of at most 2,048 bytes, and no file that `xdg-open` refuses, such as a script. In
a Linux pane, Mac programs must be on for the distribution, the screen must be unlocked, and a path
must lie under `/mnt/mac`. The pane's top border says for a short time what was copied or refused.

A program can show pictures in iTerm2's way, in Kitty's way, or as sixel. It has to send the
picture itself: one that it only names as a file is refused, and so is a format such as PDF or
SVG.

### The distributions screen

⌘⇧L, or View > Distributions, opens the distributions screen. It lists the installed
distributions with the state of each one (starting, running, stopping, or stopped), marks the
default, and shows live figures:

| Column | What it shows |
|--------|---------------|
| MEMORY | Memory in use inside the guest, as `free` reports it as used. |
| CPU | The CPU use of the machine's process on the Mac, in percent of one core, as Activity Monitor shows it; it may exceed 100 %. |
| DISK | The space the disk image takes on the Mac, and the most it can grow to: `2.2G/256G`. |
| UPTIME | The time since the machine started. |
| KERNEL | The running guest's kernel, or the one the next start boots. |

A stopped distribution shows its disk and kernel only. Below the table, a details box shows the
selected distribution's default flag, user, and disk image, and while it runs its IPv4
address, the ports forwarded to the Mac (`forwarded  localhost:8000 → 8000`, with the reason
for each port that was not forwarded in the row's help text), the Mac's home directory mounted
at `/mnt/mac` (`mounts  /mnt/mac ← ~`), the time from
its start to its agent (`boot`), and the memory its process takes on the Mac (`host memory`).
A memory chart shows the last 60 seconds of MEMORY while it runs. A figure that is not known
is left empty.

The screen follows the daemon while it is visible in a window: a machine that starts or stops
for any reason, such as a tab in another window, `maw` in a terminal, or the idle stop, changes
its row at once, and the figures follow every 1.5 seconds. Reading them never starts a machine
or keeps one running. While no window shows the screen, because another tab is selected or the
window is minimized or covered, the app holds no connection for it and the daemon samples
nothing. When the daemon cannot be reached, the screen shows maw's message and suggestion, and
tries again after 1, 2, 4, 8, and 16 seconds, then every 30 seconds while it stays visible.

| Key | Action |
|-----|--------|
| ↩ | Open a tab in the selected distribution. |
| `s` | Stop the selected distribution while it starts or runs. When sessions are open in it, the screen asks first and names their number. |
| `d` | Make the selected distribution the default, as `maw --set-default` does. |
| `i` | Install a distribution. This arrives in a later version; until then, use `maw --install`. |
| esc | Return to the previous tab. |

## Documentation

- [`CLAUDE.md`](CLAUDE.md): architecture, repository layout and conventions
- [`docs/decisions/`](docs/decisions/): design decisions and their reasons
- [`docs/protocol.md`](docs/protocol.md): the host and guest agent protocol
- [`docs/daemon.md`](docs/daemon.md): the daemon, its machines, and its XPC interface
- [`docs/distributions.md`](docs/distributions.md): installing distributions, and what maw
  changes in them
- [`docs/security.md`](docs/security.md): every way into the guest and the host, and what
  protects it
- [`docs/known-limitations.md`](docs/known-limitations.md): known limitations and deferred
  work, by the phase that owns them
- [`docs/ROADMAP.md`](docs/ROADMAP.md): phases and their status
