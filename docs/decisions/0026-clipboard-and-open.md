# 0026: The Mac's clipboard and opener reach Linux through the daemon's NSPasteboard and NSWorkspace

- Status: Accepted
- Date: 2026-12-04

## Context

Phase 09 ([prompt](../../prompts/09-interop.md)) gives a distribution the Mac's clipboard and
lets it open URLs and files on the Mac, as WSL gives a distribution `clip.exe` and `wslview`.
Pull request A ([0025](0025-mac-commands.md)) lets a guest process run Mac programs through the
agent and `mawd`. Pull request B, which this record describes, adds `pbcopy` and `pbpaste` on
the guest's `PATH`, and `xdg-open`, with the programs that call it.

The owner decided before the work began (the prompt's numbering):

5. In B, a distribution has `pbcopy` and `pbpaste` on its `PATH`.
10. While the owner's session is locked or is not on the console (fast user switching),
    clipboard and open requests are refused, and commands still run. Sleep belongs to phase 12.
11. `mawd.log` never records clipboard text or URLs.
12. The clipboard carries plain text only, read and written, at most 16 MiB. When the
    clipboard's item is marked `org.nspasteboard.ConcealedType` or
    `org.nspasteboard.TransientType`, as password managers mark theirs, `pbpaste` prints
    nothing, writes one line on standard error, and exits with status 1.
13. Only `http`, `https`, and `mailto` URLs are opened, and files and folders under the shared
    home directory. The Mac side resolves the real path, symbolic links included, from its own
    home directory before it checks, and refuses anything that resolves outside it. Refused,
    whatever the extension says: files with an execute bit or a Mach-O header; bundles and other
    packages; `.command`, `.tool`, and `.terminal` files; installer packages and disk images;
    `.webloc`, `.inetloc`, and `.fileloc` files; and every other URL scheme. When the plan was
    approved, the owner added: **every type that macOS installs, or imports into a system
    setting or an application, after a single confirmation, such as configuration profiles and
    Shortcuts files.** Asked about the common types that this covers, the owner decided to
    refuse all five classes: **certificates, keychains, and key stores such as PKCS#12 and
    PKCS#7; fonts; calendar files; contact cards; and books**, each by conformance to its base
    types as the system declares them; Keynote documents stay opened.

## What the platform does

Part 1 of the phase measured on the owner's Mac (MacBook Pro, M1 Pro, macOS 27.0.1 `26A434`) on
2026-11-27 and 2026-11-28, through the test daemon ([0025](0025-mac-commands.md), "What the
platform does").

- **The clipboard from the daemon.** `NSPasteboard.general` in the daemon, and `/usr/bin/pbcopy`
  and `/usr/bin/pbpaste` started by it, read and wrote the owner's clipboard without a privacy
  alert; `NSPasteboard.accessBehavior` was `alwaysAllow` (2) before and after. Why the daemon is
  not subject to the alert that Apple announced for 2025 is not established. All three see an
  item's types, the concealed and transient markers included.

  | Path | 1 KiB write, read | 16 MiB write, read |
  |---|---|---|
  | `NSPasteboard.general`, medians of 5 | 0.23 ms, 0.04 ms | 4.06 ms, 1.76 ms |
  | `/usr/bin/pbcopy`, `/usr/bin/pbpaste`, medians of 5 | 10.17 ms, 11.19 ms | 21.59 ms, 21.89 ms |

- **Text and its encoding.** Without `LANG`, which a LaunchAgent lacks, `/usr/bin/pbcopy` stores
  valid UTF-8 as Mac OS Roman: `ğüşıöç` reaches other applications as `ƒü√º≈üƒ±√∂√ß`, while
  `pbpaste` without `LANG` returns the original bytes and so hides the fault in a round trip.
  `NSPasteboard` does not depend on the locale and returned the text exactly. Bytes that are not
  valid UTF-8, written as data, came back as data, and `string(forType:)` returned nil for them.
- **Opening a URL.** `NSWorkspace.shared.open(_:configuration:)` returned after 57.2 ms and
  named the application (Brave); `/usr/bin/open` took 76.3 ms. While the screen was locked,
  `/usr/bin/open` returned 0 after 101.9 ms and created a tab: macOS itself does not refuse.
  `open(1)` opens a file "just as if you had double-clicked the file's icon": an application
  bundle is launched, a `.command` file runs in Terminal, a `.terminal` file opens Terminal with
  settings that can run a command, and a URL of a custom scheme is passed to the application
  that claims it.
- **The screen lock.** The distributed notifications `com.apple.screenIsLocked` and
  `com.apple.screenIsUnlocked` reach a LaunchAgent on its main run loop, which `mawd`'s `async`
  `main` runs. The undocumented key `CGSSessionScreenIsLocked` of
  `CGSessionCopyCurrentDictionary` is present while the screen is locked; a call costs 81.3 µs.
  On locking, the key appeared 118 ms before the notification; on unlocking, the notification
  came 17 to 75 ms before the key went (three transitions). `kCGSessionOnConsoleKey` stays 1
  while the screen is locked. `notify(3)` does not carry these names. Fast user switching was
  not measured: the owner has no second account.
- **What the guest has.** The image has no `xdg-open`, `xdg-utils`, `wslu`, `x-www-browser`, or
  `www-browser`, no `BROWSER`, and no browser alternatives; Python's `webbrowser` finds nothing.
  It has `git` and `/usr/bin/sensible-browser`, and no `gh`. Read from the image's files on
  2026-12-04: `sensible-browser` tries `BROWSER`, then only `/usr/bin/x-www-browser` and
  `/usr/bin/www-browser` by their full paths; Python 3.12's `webbrowser` registers `xdg-open`
  only when `DISPLAY` or `WAYLAND_DISPLAY` is set, and otherwise only `www-browser`, when `TERM`
  is set, besides `BROWSER`. gh's browser library (`cli/browser`, `browser_linux.go`) tries
  `xdg-open`, `x-www-browser`, `www-browser`, and `wslview` on `PATH`, in that order. Git's
  built-in credential helpers open no browser.

## Decision

1. **The guest side is the agent's binary**, as `mac` is ([0025](0025-mac-commands.md),
   decision 1): recognized by the last component of `argv[0]` as `pbcopy`, `pbpaste`,
   `xdg-open`, and `x-www-browser`, and linked as `/usr/local/bin/<name>` →
   `/run/maw/maw-agent` by the agent at its start, as `mac` and `mawpath` are. A file of another
   kind already there is left as it is, with a line on the console. `/usr/local/bin` precedes
   `/usr/bin` on the default `PATH`, so the links take precedence over `xdg-utils` if the owner
   installs it. `www-browser` is not linked: the name belongs to console browsers.

   Programs that reach a browser only through `BROWSER`, Python's `webbrowser` without a display
   and `sensible-browser`, need that variable, which only `/etc` could set for every process.
   The agent sets `BROWSER=xdg-open` in the environment of maw's sessions when the request does
   not carry one; ssh sessions into the guest do not get it, and systemd's services do since 0030.

   The binary starts the agent's server only when the last component of `argv[0]` is
   `maw-agent`, and runs a subcommand only under that name or `-maw-agent`, the name that
   `runuser -l` gives the login-shell helper. Any other name gets the usage message: before this
   change, an older agent run through one of the new links without arguments would have started
   a second server.

2. **Requests travel as built-in requests on the interop channel.** `macStart` names the
   program `{"clipboard": "copy"}`, `{"clipboard": "paste"}`, or `{"open": <target>}`; the
   agent checks the caller and passes the request on, and the daemon decides it, exactly as for
   a Mac program ([0025](0025-mac-commands.md), decisions 2, 6, and 7). No Mac process is
   started. A copy has one stream, the guest's standard input; a paste one, its standard output;
   an open none. The daemon answers with `macAccepted` (0 or 1 nonce), then `macExited` with
   code 0, or `macRefused` with a code; it sends no `macStarted` or `macStopped`. Built-in
   requests count against the 64 programs and the start rate of each distribution.

   Built-in requests forward no signal. Ctrl-C ends the client, and its connection's end makes
   the agent send `macEnd`; Ctrl-Z stops the client, whose stream then waits. A copy whose
   stream ends without its `streamEnd` frame, as when the client is killed, leaves the clipboard
   unchanged.

   Turning the switch off refuses every built-in request in progress with `switchedOff` and ends
   its stream. From then on the request neither reads nor writes the clipboard, opens nothing,
   and sends no more text to Linux. A copy that was already handed to the clipboard, or an item
   that was already handed to Launch Services, cannot be taken back, and reports its own outcome.

3. **The clipboard is `NSPasteboard.general` in `mawd`**, used on the main actor. It does not
   depend on the locale, it sees the types that decision 12 needs, it starts no process, and it
   is about 44 times faster than `/usr/bin/pbcopy` for 1 KiB.
   - **Writing.** The daemon reads the stream to its `streamEnd`, at most 16 MiB, and checks
     that the bytes are valid UTF-8, strictly: no replacement, no overlong forms, no surrogate
     code points. It then clears the pasteboard and writes one item of type
     `public.utf8-plain-text` with `setString(_:forType:)`. The bytes arrive unchanged: line
     endings, a byte order mark, NUL, and both Unicode normalization forms pass as they are.
     It checks the session again before it writes (decision 6), and writes nothing once the
     switch has been turned off (decision 2).
   - **Reading.** The daemon refuses when any item's types contain
     `org.nspasteboard.ConcealedType` or `org.nspasteboard.TransientType`. Otherwise it takes
     the first item's `public.utf8-plain-text` data, if it has some, and sends those bytes
     exactly when they are valid UTF-8; without it, `string(forType: .string)`, which macOS
     converts from the other text types, if that string converts to UTF-8 without loss, so that
     a lone surrogate is refused rather than replaced. A clipboard without text gives no output
     and status 0.
   - **`accessBehavior`.** Where the SDK offers it: `alwaysDeny` is refused with a message that
     names the setting; `ask` goes ahead, so that macOS asks the owner, and the request waits
     for the answer.
   - **The guest's locale does not matter.** The client never decodes; it relays bytes.

4. **Opening** decides from the request's target, on the Mac.
   - **URLs.** An argument that begins with a scheme (`[A-Za-z][A-Za-z0-9+.-]*:`, as `xdg-open`
     itself tells URLs from paths) is a URL. `http` and `https` with a host, and `mailto`, are
     opened; the scheme is compared without regard to case. Every other scheme is refused, and
     `file:` URLs with an empty host or `localhost` are taken as their path. A URL is at most
     64 KiB; control characters and spaces are refused, and other bytes beyond ASCII are
     percent-encoded as UTF-8.
   - **Files and folders.**
     1. The client resolves its argument in the guest with `realpath`. If that fails or leaves
        `/mnt/mac`, it resolves the parent directory and appends the last component, so that a
        Mac link with an absolute Mac target, which the guest cannot follow, reaches the Mac. A
        path that is still outside `/mnt/mac` is refused, because it has no Mac path.
     2. The daemon translates the path from its own home directory (`MacPath`), refusing `.`,
        `..`, empty components, and NUL.
     3. It resolves the Mac path with `realpath(3)`, all symbolic links included. A path that
        does not exist gives status 2.
     4. The result must be the home directory, resolved the same way, or lie under it at a
        component boundary.
     5. It opens the result with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` and checks that
        open file, never the name again: only a regular file or a directory passes; a regular
        file with any execute bit is refused; so is one whose first bytes are a Mach-O magic
        (`feedface`, `feedfacf`, `cefaedfe`, `cffaedfe`, `cafebabe`, `cafebabf`), Java class
        files included; a directory that Launch Services reports as a package (`isPackage`) is
        refused.
     6. Its type is taken twice, from the name's extension and as Launch Services sees the path
        (`URLResourceValues.contentType`), and refused if either conforms to a type in the table
        below. For the extension, every type that it names is taken: for a regular file, those
        that conform to `public.data`, as `UTType(filenameExtension:)` gives them; for a
        directory, all of them (`UTType.types(tag:tagClass:conformingTo:)`), since the first
        lookup never names a package's type, such as `.bundle`'s or `.plugin`'s.
     7. The path that the open file has now (`F_GETPATH`) must still be the checked one; then
        `NSWorkspace.shared.open` opens it. A call that has not returned after 10 seconds is
        reported as a failure, status 4.

   **Refused types.** Each type is checked by conformance, so the types that conform to it are
   refused with it. Every identifier was read on 2026-12-04 from the declarations of macOS
   27.0.1 (`CoreTypes.bundle`, Terminal, Automator, Shortcuts, Font Book, Calendar,
   DiskImageMounter, ProfileHelper, Finder), and a unit test checks each against the system's
   type database.

   | Refused | UTTypes | Examples | Why |
   |---|---|---|---|
   | Executables | `public.executable`, `public.unix-executable`, and by content: an execute bit or a Mach-O header | `com.sun.java-archive` (`.jar`), `com.apple.iTunes.ipa` (`.ipa`) | Opening runs them |
   | Bundles and packages | `com.apple.package`, `com.apple.bundle`, `com.apple.application` (`com.apple.application-bundle`, `com.apple.application-file`), `com.apple.plugin`, `com.apple.automator-workflow`, `com.apple.automator-action`, `com.apple.systempreference.prefpane`; any directory with `isPackage` | `.app`, `.workflow`, `.action`, `.prefPane`, `.bundle`, `.plugin`, `.kext`, `.saver`, `.appex`, `.systemextension`, `.dext` | Opening launches or installs them |
   | Terminal files | `com.apple.terminal.shell-script`, `com.apple.terminal.settings` | `.command`, `.tool`, `.terminal` | Terminal runs their commands |
   | Installers | `com.apple.installer-package-archive`, `com.apple.installer-package`, `com.apple.installer-meta-package` | `.pkg`, `.mpkg` | They install software |
   | Disk images | `com.apple.disk-image`, `public.disk-image` | `com.apple.disk-image-udif` (`.dmg`) | Mounting exposes their content to Launch Services |
   | Location files | `public.stored-url`, `com.apple.internet-location`, `com.apple.resolvable` | `com.apple.web-internet-location` (`.webloc`), `com.apple.generic-internet-location` (`.inetloc`), `com.apple.file-internet-location` (`.fileloc`), `com.microsoft.internet-shortcut` (`.url`), `com.apple.alias-file` (Finder aliases, without an extension) | They open another URL or file, unchecked |
   | Profiles and settings | `com.apple.mobileconfig`, `com.apple.configprofile`, `com.apple.provisionprofile`, `com.apple.mobileprovision`, `com.apple.preference.network` | `.mobileconfig`, `.configprofile`, `.provisionprofile`, `.mobileprovision`, `.networkconnect` | macOS installs them into System Settings after one confirmation |
   | Shortcuts | `com.apple.shortcut`, `com.apple.shortcuts.workflow-file` | `.shortcut`, `.wflow` | Shortcuts adds them after one confirmation, and they can run actions |
   | Wallet passes | `com.apple.pkpass`, `com.apple.pkpass-data`, `com.apple.pkpasses-data` | `.pkpass`, `.pkpasses` | Wallet adds them after one confirmation |
   | Certificates, keychains, and key stores | `public.x509-certificate`, `public.x509-printable-encoded-archive`, `com.rsa.pkcs-12`, `com.apple.keychain`; and the extensions `.cert`, `.p7`, `.p7b`, `.p7c`, `.p7m`, `.p7r`, `.p7s`, `.p10`, `.pkcs12` | `.cer`, `.crt`, `.der`, `.pem`, `.p12`, `.pfx`, `.keychain`, `.keychain-db` | Keychain Access adds their certificates and keys to a keychain after one confirmation |
   | Fonts | `public.font` | `.ttf`, `.otf`, `.ttc`, `.otc`, `.dfont`, `.suit`, `.sfont` | Font Book installs them after one confirmation |
   | Calendar files | `public.calendar-event`, `com.apple.ical.backup-package` | `.ics`, `.vcs`, `.vcal`, `.icbu` | Calendar adds their events, or restores a backup, after one confirmation |
   | Contact cards | `public.contact`, `com.apple.addressbook.person`, `com.apple.addressbook.group`; and the extensions `.abbu`, `.ldif`, `.ldi`, `.persistentcardmodel` | `.vcf`, `.vcard`, `.abcdp`, `.abcdg` | Contacts imports them after one confirmation, or restores an archive |
   | Books and audiobooks | `org.idpf.epub-container`, `org.idpf.epub-folder`, `com.apple.ibooks.epub`, `com.apple.ibooks-container`, `com.apple.ibooks-folder`, `com.audible.aa-audiobook`, `com.audible.aax-audiobook`, `com.apple.protected-mpeg-4-audio-b` | `.epub`, `.ibooks`, `.aa`, `.aax`, `.m4b` | Books copies them into its library without a confirmation |

   PKCS#7 files, certificate requests, `.pkcs12` and `.cert` files, Contacts' archives, LDIF
   files, and card models have no declared type on macOS 27.0.1: Keychain Access and Contacts
   claim them by extension only, as Launch Services' records show (`lsregister -dump`). No
   conformance can name them, so these extensions are refused by name, in any case. Books claims
   the Audible audiobook types and `.m4b` audiobooks at its default rank, and is the default
   application for them, and Contacts claims `.persistentcardmodel` as an editor (`lsregister
   -dump`); the reviews of the five classes named these. A Keynote document saved as one file
   (`com.apple.iwork.keynote.sffkey`, `.key`) conforms to none of these types and is opened; a
   PDF, which Books also claims, opens in its default application.

   Every other URL scheme and file type is opened by the application that macOS assigns to it.
   Documents that are packages, such as Pages, Keynote, and Numbers documents saved as
   packages, RTFD documents, and Xcode projects, conform to `com.apple.package` and are refused
   with the bundles, as decision 13 names "other packages"; the same documents saved as a single
   file are opened. The owner kept this after the question was raised: opening an `.xcodeproj`,
   an `.xcworkspace`, or a `.swiftpm` can make Xcode or Swift Playgrounds resolve its packages,
   which evaluates their manifests and downloads their dependencies, and a `.playground` can
   run code.

5. **The session (decision 10).** Each clipboard and open request is refused while the screen
   is locked or the owner's session is not on the console.
   - The daemon observes the distributed notifications `com.apple.screenIsLocked` and
     `com.apple.screenIsUnlocked` on its main run loop (`ScreenLockMonitor`), starting from the
     key's state when it starts.
   - For each request, when it arrives and again right before the clipboard is used or the item
     is opened, it reads `CGSessionCopyCurrentDictionary` (81 µs) and refuses with
     `sessionLocked` when the key `CGSSessionScreenIsLocked` or the notifications say locked,
     and with `notOnConsole` when the dictionary is missing or its `kCGSessionOnConsoleKey` is
     not 1. Both measured gaps between the two signals therefore refuse.
   - When the two disagree for 5 seconds or more, one line in `mawd.log` names the signal that
     disagrees, so that a macOS that drops the undocumented key shows in the log instead of
     failing open silently.
   - `SessionGate`, a pure type, decides from the readings and a clock that tests control.
   - **Sleep.** When the screen locks with the sleep, these requests are refused with
     `sessionLocked` from the sleep until the owner unlocks. Phase 12 measured it for paste: a
     loop of `pbpaste` across a sleep of seven minutes was refused with "the Mac's screen is
     locked" from the sleep until the unlock, and worked afterwards
     ([0030](0030-guest-settings-and-lifecycle.md), Context). Open requests go through the same
     gate, `SessionGate`, and were not measured on their own
     ([known limitations](../known-limitations.md)).

6. **Exit statuses.**

   | Outcome | `pbcopy` | `pbpaste` | `xdg-open` |
   |---|---|---|---|
   | Done | 0 | 0, empty output without text | 0 |
   | Usage | 1 | 1 | 1 |
   | Locked, or not on the console | 1 | 1 | 4 |
   | Concealed or transient, beyond 16 MiB, not UTF-8, access denied | 1 | 1 | |
   | A file that does not exist | | | 2 |
   | Refused by decision 13, or the open failed | | | 4 |
   | Interop refused, as for a Mac program (switched off, user, namespace, unreachable, busy, rate) | 126 | 126 | 126 |
   | Text that Linux could not take, as on a full disk ([0025](0025-mac-commands.md), "Correction of 2026-12-19") | | 1 | |

   `xdg-open`'s statuses are those of `xdg-open(1)`, so that a program that calls it reads them
   as it would there.

7. **Logging.** One line per request in `mawd.log`, within the window of
   [0025](0025-mac-commands.md), decision 14: `clipboard: copy`, `clipboard: paste`, `open: url`,
   `open: file`, or `open: folder`, the guest user ID, the duration, and `done` or the refusal's
   code. The line is written when the request ends, also after its machine has stopped; a request
   in progress when the daemon itself exits gets none. Clipboard text, URLs, their schemes, and
   paths are never logged.

8. **The protocol and the interface.** The guest protocol becomes version 12: the program
   kinds `clipboard` and `open`, 0 to 3 nonces in `macAccepted` and streams in `macStreams`, and
   the refusal codes of these requests ([docs/protocol.md](../protocol.md), "Interop"). The daemon
   interface does not change. Three hidden options of `mawd serve` let the integration tests run
   without the owner's clipboard, Launch Services, or screen lock: `--pasteboard-name <name>`,
   a pasteboard of that name instead of the general one; `--opener-record <file>`, which appends
   each request to the file instead of opening it; and `--session-state-file <file>`, whose
   word, `unlocked`, `locked`, or `notOnConsole`, replaces both signals of decision 5, with a
   missing or unreadable file refusing. `mawd install` neither accepts nor writes them. A daemon
   under another label than `dev.maw.mawd`, as the test daemon is, refuses every clipboard and
   open request unless it has all three, so that no registration of the test daemon reaches the
   owner's clipboard or opens anything; every text, URL, and path that the tests send carries
   the word `maw-private-`, and `scripts/integration-test.sh` fails a run whose daemon log holds
   it.

## Limits

| Limit | Value | Beyond it |
|---|---|---|
| Clipboard text, each direction | 16 MiB of UTF-8 | Refused with a message, status 1; nothing is cut and the clipboard is unchanged |
| A URL | 64 KiB, after percent-encoding | Refused, status 4 |
| A path | `PATH_MAX` in the guest; the Mac's `realpath(3)` | Refused, status 4 |
| An open call | 10 seconds | Reported as failed, status 4 |
| Requests | [0025](0025-mac-commands.md)'s 64 per distribution, 100 starts per second in bursts of 200 | Refused, status 126 |

## Development runs

Development runs, not official ones, with `scripts/measure-clipboard-open.sh` through the test
daemon on test distributions from the cached image, on the owner's Mac, on AC power, without a
restart, with the guest files of `70d77f3` (Guest run 47342767343). Each figure is the median of
5 runs, each run itself the median of 20 timings in the guest, with the slowest run in
parentheses. The `xdg-open` figures use the recording opener and add Part 1's 57.2 ms for
`NSWorkspace.open`.

| Measurement | Target | First, at `b0f7f80`, load 1.63 | Second, at `da6acbb`, load 2.94 |
|---|---|---|---|
| `pbcopy` of 1 KiB, from a guest shell | under 50 ms | not valid: the input was gone | 3.087 ms (3.298 ms): met |
| `pbcopy` of 1 KiB, typed into a guest shell | under 50 ms | not valid: the input was gone | 2.753 ms (2.764 ms): met |
| `pbpaste` of 1 MiB, from a guest shell | under 100 ms | 87.810 ms (87.965 ms) | 6.171 ms (6.233 ms): met |
| `pbpaste` of 1 MiB, typed into a guest shell | under 100 ms | 88.286 ms (88.450 ms) | 6.530 ms (6.627 ms): met |
| `xdg-open https://…`, from a guest shell, plus 57.2 ms | under 200 ms | 59.028 ms: met | 59.010 ms: met |
| `xdg-open https://…`, typed, plus 57.2 ms | under 200 ms | 59.426 ms: met | 59.114 ms: met |
| Cold start to a prompt, against `--without-interop` | adds under 20 ms | -1 ms: met | +15 ms (893.671 against 878.730 ms): met |

In the first run, the input of `pbcopy` was in `/tmp`, which the distribution empties in the
moments after a cold boot, so every timed `pbcopy` failed at once; the input is now in
`/var/tmp`, and a timed command that fails ends the measurement. The 88 ms of `pbpaste` were the
daemon's UTF-8 check, a generic comparison that a debug build runs element by element; it now
compares with `memcmp`. The cold start's single runs ranged from 843 to 929 ms in the second
run, more than the difference between the two medians, and pull request A's official run 2
gave -4 ms; the two come from different runs.

## The owner's official runs

Both runs were taken by the owner with `caffeinate -dims scripts/measure-clipboard-open.sh` after
a restart, on AC power, with the lid open, Low Power Mode off, and only Terminal open, through
the test daemon, at commit `7b18037` with the guest files of `70d77f3` (Guest run 47342767343),
on the Mac described in "What the platform does". Each figure is the median of 5 runs, each run
itself the median of 20 timings in the guest. The `xdg-open` figures use the recording opener and
add Part 1's 57.2 ms for `NSWorkspace.open`. Nothing was left behind in either run.

- **Run 1:** 2026-12-04T17:49:39Z, a load average of 1.48 over one minute (18.35 and 16.04 over
  five and fifteen minutes).
- **Run 2:** 2026-12-04T18:04:26Z, in the same boot, a load average of 1.51 (8.86 and 14.89).

| Measurement | Target | Run 1 | Run 2 |
|---|---|---|---|
| `pbcopy` of 1 KiB, from a guest shell | under 50 ms | 3.260 ms: met | 3.322 ms: met |
| `pbcopy` of 1 KiB, typed into a guest shell | under 50 ms | 2.844 ms: met | 2.919 ms: met |
| `pbpaste` of 1 MiB, from a guest shell | under 100 ms | 6.269 ms: met | 6.191 ms: met |
| `pbpaste` of 1 MiB, typed into a guest shell | under 100 ms | 6.668 ms: met | 6.617 ms: met |
| `xdg-open https://…`, from a guest shell, plus 57.2 ms | under 200 ms | 59.231 ms: met | 59.068 ms: met |
| `xdg-open https://…`, typed, plus 57.2 ms | under 200 ms | 59.258 ms: met | 59.184 ms: met |
| Cold start to a prompt, with interop against `--without-interop` | adds under 20 ms | 891.010 against 871.098 ms: +19.912 ms | 855.079 against 880.256 ms: -25.177 ms |

The cold start's single runs ranged from 816 to 957 ms over both runs, a spread of 141 ms. Both
differences, +19.912 and -25.177 ms, lie well within that run-to-run range, so neither shows an
effect of interop on the cold start: the two runs disagree in sign by 45 ms. Pull request A's
official run 2 gave -4 ms, in a different run. Run 1 printed its difference rounded, as "adds
20 ms"; the measurement now prints three decimals.

**An observation beside the median targets.** In the owner's manual check of `xdg-open
https://example.com` through the installed daemon, timed in the guest, the first open after the
daemon's restart took 260 ms, of which the daemon's log gives 257 ms to its own work, which the
owner attributes to the daemon's first `NSWorkspace.open`; five more opens took 142, 33, 40, 31,
and 27 ms (139, 24, 27, 22, and 20 ms in the daemon). The 200 ms target is for the median; the
first open of a daemon's life exceeds it once.

## The owner's checks

At `7b18037` with the guest files of `70d77f3`, on `Ubuntu-24.04` through the installed daemon,
on 2026-12-04. The only macOS prompt was the "App Background Activity" notice after the rebuilt
`mawd` was installed.

| Check | Result |
|---|---|
| `echo maw-check \| pbcopy`, then Cmd-V in TextEdit | Status 0; TextEdit pasted `maw-check` |
| Text copied in TextEdit, then `pbpaste` | Printed exactly; the bytes ended in `c4 9f c3 bc c5 9f c4 b1 c3 b6 c3 a7` |
| Turkish letters through `pbcopy`, then the Mac's `pbpaste \| od` | `c4 9f c3 bc c5 9f c4 b1 c3 b6 c3 a7 0a`: the letters stay composed |
| `xdg-open https://example.com` | The default browser opened it, status 0, every time |
| `xdg-open` of a text file under `/mnt/mac`, and of `/mnt/mac` | TextEdit opened the file; the Finder opened the home folder |
| Refused by decision 13: a `.command` file, `ftp://example.com`, a link to `/etc/hosts`, `/etc/hosts` | Status 4 with "is a Terminal command or settings file", "only http, https, and mailto URLs", "resolves outside the Mac's home directory", and "is not under /mnt/mac"; nothing opened. The daemon logged the first and the third; the guest's client refuses the other two before any request |
| Refused by decision 13: a `.txt` with an execute bit, a Mach-O file named `.png`, an `.app`, a `.pkg`, a `.dmg`, a `.webloc` | Status 4 with "is an executable" (twice), "is an application or another bundle", "is an installer package", "is a disk image", and "is a location file"; nothing opened |
| Refused by decision 12: text that is not UTF-8, and 16 MiB and one byte, to `pbcopy` | Status 1 with "the text is not valid UTF-8; the clipboard is unchanged" and "the text is larger than 16 MiB; the clipboard is unchanged" |
| Refused by decision 12: 16 MiB and one byte on the Mac's clipboard, then `pbpaste` | Status 1 with "the clipboard's text is larger than 16 MiB; nothing was printed" |
| Refused by decision 12: a concealed and a transient item, put on the clipboard with `osascript` | Status 1 with "the clipboard holds an item marked concealed or transient, as password managers mark theirs; it is not given to Linux"; the item's text never printed |
| Plain text only: a screenshot on the clipboard, then `pbpaste` | No output, status 0 |
| Refused by decision 10: the screen locked, twice | `pbpaste` 1 and `xdg-open` 4, each with "the Mac's screen is locked; the clipboard and opening on the Mac are refused until it is unlocked"; `mac /usr/bin/true` 0; no browser tab |
| Decision 10: fast user switching | Not checked: the owner's Mac has one account. Covered by `SessionGateTests.refusesASessionThatIsNotOnTheConsole`, `SessionGateTests.refusesWithoutASessionDictionary`, `MacBuiltInTests.Load.refusesEveryRequestWhileTheSessionIsAway`, and `ClipboardOpenIntegrationTests.refusesWhileTheSessionIsAway` |
| Job control: `pbcopy`, Ctrl-Z, `bg`, `fg`, a typed line, Ctrl-D, then `pbpaste` | Stopped, continued, and printed the line |
| `mawd.log` | The clipboard and open lines show only the kind, the user ID, the duration, and the outcome |
| `Ubuntu-24.04` otherwise unchanged | `find /usr/local` listed only the four new links (2026-12-04 14:15, each to `/run/maw/maw-agent`) besides `mac` and `mawpath` from earlier phases; `find /usr /etc -newer /usr/local/bin/x-www-browser` printed only `/usr/local/bin`, whose time the links changed; `distro.json` and `state.json` were unchanged after every test run |

## Consequences

- **Decisions 10, 12, and 13 bind `pbcopy`, `pbpaste`, and `xdg-open`, not the
  distribution.** A process that may run Mac programs (decision 4) can run `mac pbpaste`, which
  reads concealed items too, or `mac open x.command`, while the screen is locked or not. The
  limits protect the owner from programs that pass what they did not choose to `xdg-open` or
  `pbpaste`, such as a link in a document or a terminal; they are no boundary against the
  distribution's own root or default user ([docs/security.md](../security.md)).
- The terminal app holds the clipboard writes (OSC 52) and the links of a pane's program to the
  same rules, and asks the owner as well ([0033](0033-terminal-escape-policy.md)).
- Between the checks on the open file and Launch Services' open, a guest that replaces a
  component of the path could have a refused type opened; it gains nothing that `mac open` does
  not give it.
- The opener reads the first bytes of a file as `mawd`, so a file in a protected folder uses
  the owner's privacy answer for `mawd`, and each ad-hoc build makes macOS ask again
  ([0021](0021-mac-share.md)).
- The four links stay on the distribution's disk and dangle while it does not run, as `mac`
  and `mawpath` do.
- The lock key is undocumented, and in the daemon's first moments a lock relies on it alone.
  Fast user switching was not measured, nor a copy or open request across a sleep on its own
  ([known limitations](../known-limitations.md)).
- `BROWSER` reaches maw's sessions and, since [0030](0030-guest-settings-and-lifecycle.md),
  systemd's services.
