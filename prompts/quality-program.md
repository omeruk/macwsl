# Quality program: from the external review to 10 out of 10

Read `CLAUDE.md`, `docs/security.md`, `docs/known-limitations.md`, `docs/daemon.md`,
`docs/protocol.md`, and the decision records that a work package names, before anything else.

This document turns an external review of the repository into work that agents can carry out.
The review read `main` at `e229509` (Phase 12, PR #56) and then the follow-up `bc7b549`
(Phase 12, PR #57, "Sleep and wake"), on 2026-12-14 and 2026-12-15. It gave the scores below.
Every work package (WP) states the findings it closes, what "done" means, and how to prove it.
The program is done when every dimension meets its 10/10 definition in "Scoring rubric" and the
final audit at the end passes.

## How to read this document

The key words MUST, MUST NOT, SHOULD, SHOULD NOT, and MAY are used as in RFC 2119.

Order of authority, highest first:

1. The owner's answers in the conversation.
2. `CLAUDE.md` (conventions, workflow, writing standards). Nothing here overrides it.
3. This document.
4. The review's findings. They are evidence, not truth: see the verification protocol.

Each WP is self-contained. An agent assigned one WP reads this section, "Directives for every
agent", "Scoring rubric", its own WP, and nothing else of this document unless the WP points
elsewhere.

<verification_protocol>
The review was static: it did not build the code, run the tests, or boot a machine. Line
numbers drift with every merge. Before changing anything for a finding, the agent MUST:

1. Locate the code by symbol, not by line number (`grep -rn "func requestOpenLink"`), on the
   latest `main`.
2. Confirm that the behavior the finding describes still exists. If it does not, record
   "already resolved by <commit>" in the pull request, and do not change code for it.
3. For a finding marked "verify on a Mac", reproduce it first with a test or a measurement and
   record the result. If it does not reproduce, the WP's code changes for it are dropped and
   only the documentation of the measured behavior remains.
4. Write the failing test before the fix, run it, and record that it failed for the stated
   reason. A fix without a test that failed first is not accepted.
</verification_protocol>

## Directives for every agent

These rules exist because the review found that points were lost through the patterns they
forbid. Each rule names the pattern it prevents.

### Scope and size

- One WP, or one numbered part of a WP, per pull request. Do not bundle unrelated features
  (PR #57 combined sleep and wake, clock authority, a VS Code guide, and test hooks in 44 files;
  the clock defect it shipped was found only after review).
- A pull request SHOULD stay under 800 added lines outside `Tests/`. Over 1,000: say so in the
  plan. Over 1,500: stop and ask (as the phase prompts already require; `CLAUDE.md` sets no
  line limit).
- Branch names: `fix/<short-name>` for WP-00 to WP-03 and WP-09, `phase/12b-<short-name>` for
  hardening work, `phase/13-<short-name>` for release work, as the owner assigns.

### Fix, do not only document

- A defect that loses or corrupts user data, or a security finding rated Medium or above, MUST
  be fixed in the pull request that finds it or in the next one. It MUST NOT be merged as a
  "known limitation" only. (PR #57 documented the idle stop that left dpkg half-installed and
  merged without a fix.)
- Exception: a finding listed in Appendix A closes in the WP that Appendix A assigns, even when
  that WP comes in a later wave. A WP that only measures or documents such a finding (WP-02 for
  G-05) MAY merge first; it records the finding as open, with the WP that will close it.
- Any other deferral goes into `docs/known-limitations.md` with its phase, as `CLAUDE.md`
  requires. A pull request MUST NOT add more known-limitation items than it removes, unless the
  pull request description explains each new one and the owner accepts it.

### Compatibility

- Any change in what guest files do, or what the daemon expects of them, MUST change
  `ProtocolVersion.current`, even if no message changes. (PR #57 changed guest behavior and kept
  protocol 13, so a new guest with an old daemon starts silently and its clock drifts.)
- Any change in what the daemon's interface offers MUST change its `interfaceVersion`.
- A new `mawd` cannot ask an installed daemon of another `interfaceVersion` anything: every
  message carries the version, and a mismatch refuses it
  (`Sources/MawXPC/InterfaceCoding.swift`). Once the installed `maw --shutdown` refuses to
  stop a busy distribution (WP-00), the install procedure of a build that changes
  `interfaceVersion` runs that `maw --shutdown` without `--force` before the new build
  replaces it, starts no distribution until the install, and runs the new
  `mawd install --force` only after the shutdown has succeeded. WP-10 states how this rule
  changes once machines survive a daemon update.
- Interface and protocol changes MUST be listed in the pull request with their version numbers.

### Tests

- New tests MUST NOT wait with `sleep`, `Task.sleep`, or a fixed delay to let something happen.
  Use the injected clocks that already exist (`SessionGate`, `DialBackGate`, `PausableClock`,
  `TestClock`), a continuation, an `AsyncStream`, or a test hook that signals completion.
  A delay MAY bound a wait that otherwise ends on an event (a timeout), never replace the event.
- A negative test ("X does not happen") MUST check a state that the code sets at once, such as
  `TestClock.sleeperCount`, not an effect that arrives a few task switches later. (Three
  negative tests of PR #57 would pass even if a timer fired early.)
- Never delete, skip, or weaken a test to make CI pass. If a test is wrong, fix it in its own
  commit and explain why in the commit body.
- Security-relevant code (anything listed in `docs/security.md`) MUST have a test for each
  refusal path, not only the success path.

### Production code

- Test-only behavior MUST NOT ship in release builds. Put it behind a compile-time condition
  (`#if MAW_TEST_HOOKS`), not behind a run-time flag or label check. Only builds for tests
  define it, in a build folder of their own (`--scratch-path`), so that a daemon built in
  `.build` for installation never contains the hooks.
- No new `@unchecked Sendable`, `nonisolated(unsafe)`, `Thread`, or `DispatchQueue` without a
  one-line `// Sendable:` or `// Thread:` comment directly above it that says why it is safe and
  which lock or queue protects it. Prefer an actor.
- No `precondition`, `fatalError`, `try!`, or force unwrap on a path that data from a guest, a
  file, or a client can reach. Return a typed error.
- Doc comments: at most five lines. They state what and why. Measurements, history, and
  alternatives go in a decision record that the comment links.

### Stop and ask the owner when

- A WP lists an owner question that has no answer yet.
- A change would loosen any security default, or change what a user sees by default.
- A finding does not reproduce, and the WP depends on it.
- A new third-party dependency is needed (`CLAUDE.md` requires a decision record first).
- The work needs money, an account, a certificate, a machine, or a legal decision.
- The estimate exceeds the size limits above.

### Reporting

Every pull request description MUST contain, in addition to the template:

- **Findings:** the IDs this pull request closes (for example `G-03, G-04`), each with
  "fixed", "already resolved by <commit>", or "did not reproduce: <measurement>".
- **Rubric effect:** which 10/10 criteria below it satisfies, by their IDs (for example
  `R2.4`).
- **Failing-first evidence:** for each fix, the test name and the failure it showed before the
  fix.
- **Known limitations:** items added and removed, with their count.

## Scoring rubric

The scores are the review's judgment. The 10/10 definitions are concrete and checkable: a
dimension reaches 10 only when every one of its criteria holds and is shown in a merged pull
request or in CI.

| ID | Dimension | Score | Main reasons for lost points |
| --- | --- | --- | --- |
| R1 | Secure coding | 9 | No structure-aware fuzzing; guest-reachable crash paths not audited |
| R2 | Security architecture and defaults | 6 | Permissive defaults; guest-writable settings; terminal escape paths; undocumented network paths |
| R3 | Code quality and structure | 7.5 | Concurrency outside the compiler's checks; duplicated setup; large files; long comments |
| R4 | Tests and CI | 6.5 | No VM tests in CI; time-dependent tests; no coverage; one macOS version |
| R5 | Documentation | 7 | Heavy for users; mixed audiences; gaps in `security.md`; no disclosure policy |
| R6 | Product maturity | 3.5 | No signed package; no updates; data-loss defect open; one distribution |
| R7 | Clock design (PR #57) | 5.5 | One-way time with no round-trip compensation; steps instead of slews; frequency reset |
| R8 | Process (PR #57) | 6 | Oversized pull requests; defects documented instead of fixed; protocol not bumped |

### R1 Secure coding: 10/10 means

- **R1.1** Every parser of data from a guest, a file, or a client has a libFuzzer target that
  runs weekly for at least 30 minutes: frames (`FrameDecoder`), DNS (`DNSQuery.parse`), control
  messages (`ControlMessage` JSON), `MawConf`, `.mawconfig` (`Settings`), and the import
  stream's header checks. A parser in a macOS-only module first moves its parsing core into
  `MawCore` or `MawProtocol`, so that it builds on the Linux fuzzing runner (WP-08).
- **R1.2** A written list of every `precondition`, `fatalError`, `try!`, and force unwrap in
  `Sources/`, each marked "not reachable from outside input" with the reason, or replaced.
  Checked by a script in CI that fails on any new one that is not in the list (WP-08).
- **R1.3** An independent security review (a person or firm, not the tool that wrote the code)
  of the final state found no Medium or higher finding that remains open. **Owner action.**

### R2 Security architecture and defaults: 10/10 means

- **R2.1** A new installation asks for a trust profile. The recommended answer neither shares
  the whole home folder writable nor turns interop on. The profile's description and
  `docs/security.md` state that a shared folder still lets the guest run code on the Mac,
  through git hooks, git settings, or build scripts that the Mac later runs (WP-06).
- **R2.2** maw states exactly when the security switches hold, as decision record 0029
  (decision 12) defines and `SwitchesState` computes: only with `macShare = readOnly` or `off`
  (each distribution's own mode, after WP-05b), no running machine that started with a share it
  can write, and Mac programs off for every distribution, now and at its next start. With
  `folders`, maw cannot guarantee them, since the Mac may later run what the guest writes in a
  shared folder; with `readWrite`, or with Mac programs on, they do not hold. Every place that
  shows the switches shows that state (WP-05a). Proven by integration tests with guest root:
  with `readOnly` and interop off, the guest cannot change any settings file; with `folders`
  and interop off, it cannot reach one directly.
- **R2.3** The terminal app applies the same policy to OSC 52 and OSC 8 as the daemon applies to
  `pbcopy` and `xdg-open` (WP-01).
- **R2.4** Every entry point in the code is in `docs/security.md`. An entry is a `###` section
  under "Entry points" with a line that starts with `Tests:` and names at least one test of its
  refusal path. A CI script checks that every entry has that line and that every named test
  exists (WP-02c). The independent reviewer of each WP (Appendix C) and the final audit check
  that no entry point is missing; a script cannot.
- **R2.5** The NAT path is measured and documented, and an isolated network mode exists and is
  tested (WP-02, WP-11).
- **R2.6** Guest loopback services are not forwarded by default, or, if the owner chooses to
  keep forwarding them (WP-02, owner question 1), `maw --status` and the documentation warn
  about it. The forwarding policy is configurable per port (WP-02b).
- **R2.7** Release binaries and guest files are signed, and the daemon verifies the guest files
  before boot (WP-15).

### R3 Code quality and structure: 10/10 means

- **R3.1** Every `@unchecked Sendable`, `nonisolated(unsafe)`, `Thread`, and `DispatchQueue` has
  its justification comment; a lint script fails CI otherwise.
- **R3.2** The full test suite passes under Thread Sanitizer in a weekly CI job.
- **R3.3** One shared `posix_spawn` setup, one queued-input writer, one step-timing helper
  (K-02).
- **R3.4** No blocking call on the cooperative pool; timeouts that must not count sleep use
  `SuspendingClock` (K-03).
- **R3.5** No file in `Sources/` or `App/` over 700 lines, except generated code.
- **R3.6** No doc comment over five lines.

### R4 Tests and CI: 10/10 means

- **R4.1** A smoke set of VM integration tests, including every security integration test, runs
  on physical Apple Silicon on every push to a branch of this repository, never for a pull
  request from a fork, and finishes in under 10 minutes; the full integration suite runs
  nightly (WP-08).
- **R4.2** No flaky test in the last 30 days of CI history (a weekly job runs every test three
  times and reports differences).
- **R4.3** At most 50 `sleep` or `Task.sleep` calls in `Tests/`, each a timeout bound, not a
  wait.
- **R4.4** Region coverage, as `llvm-cov export` reports it for Swift, whose coverage data has
  no branch counts, of at least 90 % for `MawProtocol`, `DialBackGate`, `InteropCaller`,
  `MacOpener`, `MacClipboard`, `SessionGate`, and the `macShareFolders` checks of WP-05a,
  reported on every pull request.
- **R4.5** Unit tests run in CI on every macOS version the project supports (14, 15, and 26,
  unless the owner raises the minimum in WP-08); integration tests on at least two macOS
  versions nightly.
- **R4.6** Soak tests: 24 hours of sleep and wake, network and VPN changes, and 7 days of
  continuous use with no growth in memory, descriptors, or threads.
- **R4.7** Actions are pinned by commit SHA, Dependabot is on, and guest artifacts carry build
  provenance.

### R5 Documentation: 10/10 means

- **R5.1** `README.md` is at most 150 lines: what maw is, the trust warning, install, the first
  five commands, links.
- **R5.2** User, developer, and design documents live in separate folders.
- **R5.3** `SECURITY.md` with a contact, a response time, and the scope; GitHub private
  vulnerability reporting is on. **Owner action** for the contact.
- **R5.4** Each entry of `docs/known-limitations.md` links a labeled GitHub issue. The file
  stays, as `CLAUDE.md` requires.
- **R5.5** Every `path:line` reference in `docs/` is checked by a CI script.

### R6 Product maturity: 10/10 means

- **R6.1** A notarized `maw.app` that a user installs with `brew install --cask maw` on a clean
  macOS 14, with no Gatekeeper warning, and that updates itself (WP-15).
- **R6.2** No open defect that loses or corrupts data (WP-00).
- **R6.3** Sessions survive a daemon restart (WP-10).
- **R6.4** The daemon and guest files of adjacent versions work together (WP-14).
- **R6.5** At least three distributions in a signed remote catalog (WP-16).
- **R6.6** A closed beta of at least 20 users ran for one week with no critical defect.
  **Owner action.**

### R7 Clock design: 10/10 means

- **R7.1** The offset is computed from a round trip, and a sample whose round trip exceeds a
  bound is discarded (WP-04).
- **R7.2** Offsets below the step threshold are slewed, not stepped. The threshold is at most
  0.5 s, the most the kernel slews at once (`MAXPHASE`), and 128 ms unless a measurement in
  WP-04 supports another value. Steps happen only after a wake, after a boot, or at or above the
  threshold.
- **R7.3** Under the load trial of PR #57 (64 spinning shells; 32 process loops and 4 writers),
  for 10 minutes each, the guest's clock never steps backward and its offset stays under 10 ms
  at the 99th percentile. The pull request states the measurement method and its uncertainty,
  which is under 2 ms (for example, the midpoint of samples whose round trip is under 4 ms).
- **R7.4** Drift between checks is corrected by frequency, not by periodic steps. The learned
  frequency is kept across steps and wakes.
- **R7.5** The daemon's short requests have a reserved agent connection, so a clock check
  succeeds with 64 sessions open.

### R8 Process: 10/10 means

- **R8.1** The last ten merged pull requests each stayed within the size limits above.
- **R8.2** No data-loss or Medium-or-higher security finding was merged as a known limitation
  only. An Appendix A finding that stays open until the WP assigned to it closes it does not
  count.
- **R8.3** Every guest behavior change bumped the protocol version.
- **R8.4** No test-only code in release builds (WP-09).
- **R8.5** The count of known limitations goes down over the program, tracked in each pull
  request.

## Work packages

Work packages are listed in the order to do them. "Wave" sets the priority; work packages run
one at a time (see "Sequencing"). Size is added lines outside `Tests/`, estimated by the review;
the agent MUST re-estimate in its plan.

---

### WP-00: Idle stop must not interrupt work in the guest

- **Wave:** 0. Do this first; it is a data-loss defect.
- **Closes:** the known limitation "A stop can force a distribution off in the middle of a
  package upgrade" (new finding N-01, High), and P57-4 for later changes: the protocol bump
  keeps this WP's guest files and older daemons apart. Rubric: R6.2, R8.2, R8.3.
- **Size:** 600–1,000 lines. Guest protocol and daemon interface change. If the plan's estimate
  exceeds 800 lines, it splits the work into two pull requests.
  - (a): items 1–3 and 5–8 without the refusal and `--force`; the apt-timer part of item 9;
    the tests of the readiness request, the idle stop, and the parallel stop. It rewords the
    known-limitations entry to say that a requested stop can still force a busy guest off.
  - (b): item 4, owner questions 1 and 3, the `mawd install` and `mawd uninstall` bullet of
    item 6, the `--force` part of item 9, and their tests. It removes the entry.
  - In (a), a requested stop of a busy guest proceeds as item 3 describes: up to 90 seconds,
    then forced. That is what the reworded entry says, and (b) replaces it with the refusal.
  - (b) starts from `main` after (a) has merged, with no other WP between them. Each bumps
    what it changes (item 8), and the plan states the versions of each.

**Why.** On 2026-11-10, an idle stop forced the owner's distribution off 10 seconds after the
stop began, while unattended-upgrades was installing 67 packages. systemd was left
half-installed for five weeks. The idle rule
(`MachineRegistry.idleTimerFired`, `Sources/MawDaemonKit/MachineRegistry.swift`) counts
sessions, forwarded connections, and Mac programs, not work the guest does by itself, and
`VirtualMachine.stop(timeout:)` forces the machine off after 5 s plus 5 s
(`VirtualMachineHandle.stopTimeout`).

**Verify first.** Read `idleTimerFired`, `VirtualMachine.stop(timeout:)`, and the
`known-limitations.md` entry. Then, in a test distribution of a test daemon:

- On a stock Ubuntu guest with no upgrade running, record `systemd-inhibit --list` and
  `systemctl cat unattended-upgrades.service`.
- Reproduce: with no session open and a short idle timeout, hold the dpkg lock as dpkg and apt
  do, with an `fcntl` lock, as root in the guest, and observe the forced stop. For example, this
  holds it for 5 minutes after the session that starts it has ended:
  `systemd-run python3 -c 'import fcntl, time; f = open("/var/lib/dpkg/lock-frontend", "a"); fcntl.lockf(f, fcntl.LOCK_EX); time.sleep(300)'`.
  Do not use `flock(1)`: on Linux, `flock` and `fcntl` locks do not see each other, so it
  does not imitate apt.
- Where a test distribution can be reached only through the integration tests, reproduce with
  a temporary probe test outside any branch, before the plan. That is not the failing-first
  run of `IdleStopIntegrationTests.doesNotStopWhileTheDpkgLockIsHeld`, which comes after the
  plan is approved.
- Record which locks `apt-get update` and `apt-get install` hold while they run, for example
  with `lslocks`. Install no package from a repository: use a small local package that the
  probe builds with `dpkg-deb`, as `anOrderlyStopLeavesDpkgConsistent` does, installed with
  `apt-get install ./<file>.deb` and removed with `dpkg --purge`. For the download phase,
  which a local package does not have, cite apt's source (`apt-pkg/deb/debsystem.cc`,
  `apt-private/private-install.cc`).

**Required changes.**

1. A new agent request, `stopReadiness`, answers whether the guest is busy and why. Busy means
   any of:
   - a logind inhibitor in `block` or `block-weak` mode for `shutdown` or `idle`, read with
     `org.freedesktop.login1.Manager.ListInhibitors` over D-Bus or with
     `systemd-inhibit --list` parsed robustly. systemd 257 added `block-weak`, which has the
     old meaning of `block`. Inhibitors in `delay` mode do not count: Ubuntu's
     `unattended-upgrade-shutdown` holds one from boot for as long as it runs, so counting them
     would keep every Ubuntu guest busy forever;
   - a held `fcntl` lock on `/var/lib/dpkg/lock-frontend` or `/var/lib/dpkg/lock`
     (`fcntl(F_GETLK)`);
   - a running `apt`, `apt-get`, `dpkg`, or `/usr/bin/unattended-upgrade` process, matched by
     the program that its command line runs (`/proc/<pid>/cmdline`): the first argument, or,
     when the first argument is an interpreter such as `/usr/bin/python3`, the script that
     follows it. Not by the process name: the kernel names a script's process after the
     script's file, cut to 15 characters, so `unattended-upgrade` and
     `unattended-upgrade-shutdown` both appear as `unattended-upgr`. Interrupting
     `apt-get update`, which apt-daily runs, loses nothing, and counting it makes refusals and
     postponements more frequent: the plan keeps a process in this list only where the
     measurement of "Verify first" shows work that no lock covers.
2. An idle stop asks first. If the guest is busy, the daemon postpones the stop by one idle
   interval, logs each postponement with its number, and the reason only when it differs from
   the last one, and asks again. After 60 minutes of continuous busy answers it logs a warning
   and keeps waiting; it never forces an idle stop on a busy guest. If the agent has not
   answered for 60 minutes, the daemon asks the machine to stop through
   Virtualization.framework (`requestStop`), which lets systemd stop the guest in order, and
   does not force it off.
3. Every stop (idle, `--terminate`, `--shutdown`) of a guest that is not busy asks the agent for
   an orderly power-off and waits up to 90 seconds in all, across the agent's request and
   Virtualization.framework's `requestStop`, matching systemd's `DefaultTimeoutStopSec`, before
   forcing the machine off. The CLI shows progress after 5 seconds.
   - Today the agent powers off by sending SIGRTMIN+4 to systemd (`InitSystem.powerOffSignal`,
     `Sources/MawAgentKit/InitSystem.swift`). systemd documents that signal as mostly
     equivalent to `systemctl start poweroff.target --job-mode=replace-irreversibly`, which
     does not go through logind's `PowerOff`.
   - Measure in a test guest whether logind still sends `PrepareForShutdown` on that path.
     Programs that hold a `delay` inhibitor wait for that signal; `unattended-upgrade-shutdown`
     also reacts to the SIGTERM that systemd sends when it stops the service.
   - The plan states whether the agent keeps the signal or asks logind
     (`org.freedesktop.login1.Manager.PowerOff`), and why. Since systemd 257, logind enforces
     `block` inhibitors for privileged callers too, so a call through logind can be refused;
     the plan states what the agent does then.
4. A busy guest's orderly stop can legitimately take far longer: `unattended-upgrades.service`
   sets `TimeoutStopSec=1800`, and at shutdown it waits up to 25 minutes for a running upgrade.
   `maw --terminate` and `maw --shutdown` on a busy guest: see owner question 1. With
   `--force`, the stop proceeds as item 3 describes. The refusal message and the help text of
   `--force` say that a forced stop can leave packages half-installed. The app's stop of a
   distribution (`App/MawTerminalKit/Sources/MawTerminalKit/Distributions/Distributions.swift`)
   shows the refusal's reason and offers a forced stop with the same warning.
5. `maw --shutdown` stops the distributions in parallel. Today `MachineRegistry.shutdown`
   (`Sources/MawDaemonKit/MachineRegistry.swift`) stops them one after another, so with the
   90-second limit of item 3, N distributions could take N × 90 seconds. When some of them
   are busy, see owner question 3.
6. When the daemon itself exits, it also asks each agent for an orderly stop, but it cannot wait
   90 seconds: launchd kills it 20 seconds after `SIGTERM` unless its property list sets
   `ExitTimeOut`, and `LaunchAgent.propertyList` (`Sources/MawDaemonKit/LaunchAgent.swift`)
   does not. Measure an orderly stop of a guest that is not busy, and set `ExitTimeOut` if a
   longer limit covers it. `Launchctl.timeout` (60 s) and `Launchctl.removalTimeout` (30 s), in
   `Sources/MawXPC/Launchctl.swift`, assume those 20 seconds. With a longer `ExitTimeOut`, both
   must cover it, or `mawd install` and `mawd uninstall` can fail while they wait for the
   daemon to exit, for example with `launchAgentNotRemoved`, and a failed install leaves the
   agent unloaded; `docs/daemon.md` and decision record 0011 state the 30 seconds. That a
   daemon exit can still interrupt a busy guest is the one part of N-01 that no change inside
   the daemon removes: record it in `docs/known-limitations.md` under M-01, which WP-10 closes.
   `docs/daemon.md` states what a Mac shutdown or logout does to a running machine.
   - `mawd install`, when it replaces a running daemon, and `mawd uninstall` first send the
     daemon the `--shutdown` request without `--force`, and stop with its refusal when a
     distribution is busy, unless they are given `--force`. Today `mawd install` goes straight
     to `launchctl bootout` (`Sources/mawd/Install.swift`), and `mawd uninstall` goes on to it
     when the request fails, so either stops a busy guest within launchd's 20 seconds.
     With `--force`, they send the request with `--force`, so that every guest gets the orderly
     stop of item 3, and go straight to `launchctl bootout` only when the daemon cannot answer.
     `mawd install` decides before it writes the property list, so that a refused install
     changes nothing. A daemon that is not running has no machines (`DaemonClient.isRunning`):
     the command goes on without asking, and does not start it. A running daemon that cannot
     answer, such as one with another `interfaceVersion` or one that has not answered within a
     time limit longer than item 3's 90 seconds, counts as busy. `DaemonClient` sets no time
     limit on a request today (`Sources/MawClient/DaemonClient.swift`): without one, a hung
     daemon would hang both commands, while today `mawd install` replaces even a hung daemon,
     since it never asks it. The install procedure of each WP-00 build says how the owner
     checks that no distribution is busy, since the running daemon that it replaces cannot
     answer.
7. At boot, the agent runs `dpkg --audit` if the distribution has `dpkg`. A non-empty result
   goes to `mawd.log` and to `maw --status` as a warning naming `sudo dpkg --configure -a`.
8. Bump `ProtocolVersion.current`, and the daemon's `interfaceVersion`: `--force` and the dpkg
   warning in `maw --status` change the daemon's interface.
9. The integration tests keep working with the refusal. `scripts/integration-test.sh` stops
   the test daemon's machines with `maw --shutdown --force` and removes it with
   `mawd uninstall --force`: its cleanup ignores errors (`|| true`), and a refusal would leave
   the test daemon registered. It also installs the test daemon with `mawd install --force`,
   since a test daemon left by an earlier run may still be loaded. Every integration test that
   stops a distribution or waits for an idle stop, other than WP-00's own, either uses
   `--force` or first stops the apt timers as `aStockUbuntuGuestIsNotBusy` does, since Ubuntu
   can start apt at any time during a run.

**Constraints.**

- MUST NOT add a dependency on D-Bus libraries in the agent if `busctl` or a direct socket
  call is enough; record the choice in a decision record.
- The readiness check MUST answer within 500 ms. A timeout, or a request that the agent
  refuses (such as `busy` while it serves 64 connections, until WP-04 reserves a connection for
  the daemon), counts as busy for every stop. An idle stop is postponed. A requested stop
  without `--force` is refused, with a message that maw could not tell whether the
  distribution is busy. Under the load of an upgrade the check is most likely to time out, and
  that is when a stop does the most harm.
- The refusal belongs to the requests of `--terminate`, `--shutdown`, `mawd install`, and
  `mawd uninstall`, not to `MachineRegistry`: `--unregister`, which deletes the disk, the
  daemon's own exit, and the stop after 60 minutes without an answer are never refused.

**Tests.**

- Unit: `IdleStopTests.aBusyGuestPostponesTheIdleStop`, `...aReadyGuestStopsAtOnce`,
  `...aReadinessTimeoutCountsAsBusy`, `...anUnansweredGuestGetsAnOrderlyStopAfter60Minutes`;
  `TerminateTests.aBusyGuestIsRefusedWithoutForce` and
  `...aReadinessTimeoutIsRefusedWithoutForce`, each for `--terminate` and `--shutdown`;
  `ShutdownTests.stopsTheDistributionsInParallel` and
  `...aBusyDistributionStopsNoneWithoutForce` (the rule of owner question 3, answer (a));
  a new suite `DaemonCommandTests` with `installRefusesToReplaceADaemonWithABusyDistribution`
  (the property list stays unchanged), `uninstallRefusesWithABusyDistribution`,
  `aDaemonThatDoesNotAnswerCountsAsBusy` (with an injected clock), and
  `aDaemonThatIsNotRunningIsReplacedWithoutAsking`. `mawd install` and `mawd uninstall` call
  `Launchctl`, `DaemonClient`, and `MawPaths()` directly today. These tests inject fakes for
  the first two, and a `MawPaths` whose home directory is a temporary directory: the commands
  write and remove the property list in `~/Library/LaunchAgents`, which launchd loads at the
  next login, and the daemon's lock file. `mawd install` also creates its log directory, which
  `DaemonSettings.logDirectoryURL` (`Sources/mawd/Serve.swift`) takes, without
  `--log-directory`, from a `MawPaths()` of its own: the tests give `--log-directory` inside
  the temporary directory, or the change derives it from the injected `MawPaths`.
  None of these tests runs `launchctl`, connects to a daemon, writes or removes a file outside
  its temporary directory, or gives a command under test the label `dev.maw.mawd`, explicitly
  or as its default. Existing unit tests that use that label only as a value, such as
  `ServeOptionsTests`, stay as they are.
- Agent: `StopReadinessTests` for each busy source, using a fake `/var/lib/dpkg` root and a
  fake inhibitor list. Include a `delay` inhibitor and an `unattended-upgrade-shutdown`
  process, and assert that neither counts.
- Integration, in `IdleStopIntegrationTests`:
  - `doesNotStopWhileTheDpkgLockIsHeld`: hold an `fcntl` lock as in "Verify first", with a
    short idle timeout. Wait until either the third postponement appears in the daemon's log
    or the machine stops, with a time limit, and assert the former; `MAW_TEST_HOOKS` does not
    exist before WP-09. Before the fix the machine stops, which is the failing-first evidence.
    Release the lock; assert that the machine stops.
  - `aStockUbuntuGuestIsNotBusy`: start the test distribution, stop its `apt-daily.timer` and
    `apt-daily-upgrade.timer`, and wait, with a time limit, until `apt-daily.service` and
    `apt-daily-upgrade.service` are inactive, since Ubuntu starts them at a random delay after
    boot. Assert that the readiness answer is "not busy" and that the guest then stops at its
    idle timeout.
  - `anOrderlyStopLeavesDpkgConsistent`: the test builds a small local package with
    `dpkg-deb`, whose `postinst` waits, with a time limit of its own, until the test creates a
    file. It installs the package with `dpkg -i`, started by `systemd-run` so that no session
    stays open. It waits until either the first postponement appears in the daemon's log or
    the machine stops, with a time limit, and asserts the former. It creates the file, asserts
    that the machine stops once the installation has ended and that `dpkg --audit` is empty
    after the next boot, and removes the package with `dpkg --purge`. No repository is used.
    Before the fix, the idle stop forces the machine off during `postinst`, and `dpkg --audit`
    lists the package: that is the failing-first evidence.

**Acceptance.** The integration tests pass on physical hardware; the known-limitations entry is
removed (by (b), when the work is split), and the entry of item 6 is added; the pull request
states the new guest protocol and daemon interface versions. These describe the new behavior:
`docs/daemon.md` and `docs/security.md` (the readiness request); `README.md` (the reference of
`--terminate` and `--shutdown`, and the procedure "After a change of the guest protocol or the
daemon interface", whose step 1 can refuse while a distribution is busy and whose step 5
needs `mawd install --force`, run only after step 1 has succeeded, when the daemon interface
changed); `docs/distributions.md` (the row on `unattended-upgrades.service`); and, if the
power-off path changes, decision 4 of decision record 0013. When the work is split, each pull
request updates what describes its own items: the README's update procedure, `--force`, and
what `docs/daemon.md` says about `mawd install` and `mawd uninstall` belong to (b).

**Owner questions.**

1. Should `maw --terminate` and `maw --shutdown` on a busy guest (a) refuse unless `--force` is
   given, (b) warn and proceed, or (c) proceed silently as WSL does? The review recommends (a).
2. Is 90 seconds the right orderly-stop limit for a guest that is not busy, including
   `--shutdown` with several distributions?
3. When `maw --shutdown` without `--force` finds some distributions busy, should it (a) stop
   none of them and name each busy one with its reason, or (b) stop those that are not busy
   and name the busy ones? The review recommends (a): `--shutdown` usually comes before an
   update, and a partial stop is not what it promises.

---

### WP-01: Terminal escape sequences follow the same policy as the daemon

- **Wave:** 0.
- **Closes:** G-03 (OSC 52), G-04 (OSC 8), G-13 (unfiltered titles), N-02 (unfiltered texts
  of the agent's errors). Rubric: R2.3.
- **Size:** 350–500 lines.

**Why.** `PaneController.clipboardCopy` writes OSC 52 data to `NSPasteboard.general` with no
check, and `PaneController.requestOpenLink` calls `TerminalView.openDefaultLink`, which opens
any URL scheme (`App/MawTerminalKit/Sources/MawTerminalKit/Window/PaneController.swift`). The
daemon's rules for `pbcopy` (interop switch, screen lock, 16 MiB, UTF-8: `ClipboardRules` in
`Sources/MawDaemonKit/MacClipboard.swift`, `SessionGate`) and for `xdg-open` (scheme allowlist
and refused types: `OpenFileCheck` in `Sources/MawDaemonKit/MacOpener.swift`) do not apply. A
distribution with `interop = false` can still write the clipboard, and a link whose text reads
`https://…` can open `file:///…/x.command`. Titles, working directories, and program names reach
the window title unfiltered (`WindowModel.updateWindowTitle()` and the views named in
`known-limitations.md`). Some of the agent's error texts also reach the terminal, the app, and
`mawd.log` unfiltered (N-02, found in PR #63).

**Verify first.** Confirm that SwiftTerm's `openDefaultLink` passes any scheme to
`NSWorkspace.open` in the pinned SwiftTerm version (1.20.0 at `238849a`). Write the failing
tests below first.

**Required changes.**

1. Move the pure policy into a module that the app may import: `MawProtocol` or `MawCore`.
   - The scheme allowlist.
   - The UTF-8 and size rule.
   - The refused-type decision as a function of a file's type and attributes.

   The daemon keeps calling the same code. MUST NOT duplicate the policy.
2. OSC 52: new setting `clipboardWrite` in the app's `settings.json` with values `off`, `ask`,
   `on`; default `ask` (see owner question 1).
   - In a Linux pane, the write also obeys the distribution's interop switch and the screen
     lock, as reported by the daemon through `MawClient`.
   - In a local pane, only the setting applies.
   - Every accepted write shows a transient notice in the pane with the byte count.
3. Links: SwiftTerm 1.20.0 reports both OSC 8 links and the implicit links that it finds in the
   text (URLs and file paths; `linkReporting` is `.implicit` by default) through
   `requestOpenLink(source:link:params:)`, which carries the link and the OSC 8 parameters but
   not the visible text. Apply the policy to both kinds: open only `http`, `https`, `mailto`,
   and `file` URLs, and treat a link without a scheme as a path, that is as a `file` URL. A
   `file` URL goes through the shared refused-type check. In a Linux pane its path is a guest
   path: translate it with the rule that the daemon applies to `open` (`MacShareScope`;
   decision record 0029, decision 13), from the share that the machine started with, and
   refuse it otherwise. Move `MacShareScope` with the policy of item 1, since the app cannot
   import `MawDaemonKit`. Since the callback does not carry the visible text, ask before
   opening every OSC 8 link, and show its full URL; an implicit link is its own visible text
   and opens without the question. Nor does the callback say which kind a link is: an OSC 8
   link without parameters reaches it as an implicit link does (`linkForClick` in SwiftTerm's
   `AppleTerminalView.swift`), and SwiftTerm's `LinkMatch.isExplicit` is internal. The plan
   states how the app tells the kinds apart, and a link whose kind it cannot establish is
   treated as an OSC 8 link. In a Linux pane, both kinds obey the interop switch and the
   screen lock.
4. Pass titles, working directories, and program names through `DisplayableText.make` with a
   256-byte limit at every place they are shown.
5. Pass every text of the agent that `GuestAgentClient.map`
   (`Sources/MawProtocol/GuestAgentClient.swift`) puts into a `MawError` through
   `DisplayableText`, as it already passes the other codes' messages: the message of
   `commandNotFound`, `permissionDenied`, `spawnFailed`, and `dialBackFailed`, and the user of
   `userNotFound` (N-02). Today they reach `maw`'s standard error when a session's command
   cannot start, the app's error text, a failed dial-back, and the line of an idle stop's
   postponement in `mawd.log` unchanged. `docs/security.md`, "What the guest says about a
   stop", states that the message of an agent's error is cut to 500 bytes without control
   characters before it reaches `mawd.log`, which does not hold for these codes: after the
   change it holds for every code, and the pull request corrects any part of that section that
   still differs.

**Tests.** `TerminalEscapePolicyTests`:

- `osc52IsRefusedWhenInteropIsOff`
- `osc52IsRefusedWhileTheScreenIsLocked`
- `osc52AboveTheLimitIsRefused`
- `osc8FileURLToACommandFileIsRefused`
- `osc8CustomSchemeIsRefused`
- `osc8GuestPathOutsideTheShareIsRefused`
- `osc8LinkAsksFirst`
- `osc8LinkWithoutParametersAsksFirst`
- `implicitPathOutsideTheShareIsRefused`
- `titleWithRightToLeftOverrideIsFiltered`

For item 5, `GuestAgentErrorTextTests.everyAgentTextIsShownSafely`.

**Acceptance.** All tests pass in CI: `TerminalEscapePolicyTests` in the "Terminal app" job,
`GuestAgentErrorTextTests` with the package's unit tests. `docs/security.md` gains an entry
"Escape sequences in the terminal app" naming these tests, and its section "What the guest says
about a stop" holds for every code of the agent's errors. The known-limitations entry on titles
is removed.

**Owner questions.**

1. Default for `clipboardWrite`: `ask` (review's recommendation) or `off`?

---

### WP-02: Network exposure is measured, documented, and narrowed by default

- **Wave:** 0.
- **Closes:** G-05 part 1 (measure and document; WP-11 closes G-05), G-06, D-03. Rubric: R2.4,
  R2.5 (part), R2.6.
- **Size:** three pull requests: WP-02a (items 1, 2, and 6) and WP-02c (item 7) under 200 lines
  each; WP-02b (items 3 to 5) 250–400 lines.

**Why.** `docs/security.md`, "The NAT network", says nothing on the Mac listens for the guest.
For maw's own services that is true, but with `VZNATNetworkDeviceAttachment` the Mac is the
gateway at `192.168.64.1`, so any Mac service bound to all addresses is reachable from the
guest, and machines on the same bridge may reach each other. PR #57's ssh section already
states the reverse direction (any Mac user reaches the guest's NAT address). Separately,
`localhost` forwarding also forwards services bound only to the guest's `127.0.0.1`. Those
services become reachable by any web page in the Mac's browser (DNS rebinding, localhost
CSRF). The threat model names only other local users.

**Verify first (on a Mac).**

- Guest to Mac: `nc -l 0.0.0.0 9999` on the Mac; `nc -z 192.168.64.1 9999` in the guest.
- Guest to guest: two distributions; `nc -l 0.0.0.0 9998` in one; connect from the other to its
  NAT address.
- Record both results with the macOS version.

**Required changes.**

1. Integration tests that encode the measured behavior: `NATReachabilityTests.guestReachesAMacServiceOnAllAddresses`
   and `...guestReachesAnotherGuest`. If a direction is blocked, the test asserts the block.
2. `docs/security.md`, "The NAT network": state the measured reachability, its consequence for
   `macShare = off` with `interop = false`, and the planned isolation (WP-11).
3. New setting `forwardGuestLoopback`, default `false`. With `false`, only listeners on `0.0.0.0`
   or `::` are forwarded.
4. New setting `forwardedPorts`: an allow list of ports and ranges. New setting `blockedPorts`,
   whose default list is owner question 2. Agents MUST NOT put a port in the default list that
   the owner has not chosen.
5. `docs/security.md`, "`localhost` forwarding": add the browser threat (DNS rebinding,
   cross-site requests to `localhost`) and the new defaults. `README.md`'s VS Code section,
   way (a), has the ssh server listen on port 2222 of the guest's `127.0.0.1`, which the new
   default no longer forwards. WP-02b changes way (a) to listen on `0.0.0.0:2222` for that port
   alone, and says that the port is then also reachable on the guest's NAT address by every
   user of the Mac; or it tells the user to set `forwardGuestLoopback = true`. The plan
   verifies the `sshd` configuration and states the choice (owner question 3).
6. Add the missing entry points: the LaunchAgent plist and `launchctl` registration (SR-M-3),
   and WP-01's escape sequences once merged.
7. Add `scripts/check-security-entries.sh` for the entry format that R2.4 defines: every `###`
   section under "Entry points" in `docs/security.md` has a `Tests:` line that names at least
   one test, and each named test exists in `Tests/`. Add the missing `Tests:` lines. Run the
   script in CI.

**Acceptance.** Tests and the CI script pass; the defaults are described in `README.md` under
`localhost` forwarding.

**Owner questions.**

1. Changing `forwardGuestLoopback` to `false` changes behavior for existing users. Accept, or
   default to `true` with a warning?
2. The default `blockedPorts`: the review suggests 2375 and 2376 (Docker), 6379 (Redis), 9200
   (Elasticsearch), and 11211 (memcached). Blocking database ports by default breaks setups
   that WSL users expect to work. Which list?
3. `README.md`'s VS Code way (a) with `forwardGuestLoopback = false` (item 5): the ssh server
   listens on `0.0.0.0:2222`, or the user sets `forwardGuestLoopback = true`?

---

### WP-03: Repository hygiene

- **Wave:** 0.
- **Closes:** D-04, T-06, K-06, G-01 part 1 (warning). Rubric: R4.7, R5.3.
- **Size:** under 200 lines, in two pull requests: WP-03a (items 1 to 3, the repository and its
  workflows) and WP-03b (items 4 and 5, the CLI).

**Required changes.**

1. `SECURITY.md` at the root: contact (owner question 1), response within 7 days, scope (the
   daemon, the agent, the CLI, the app, guest files), and a request to use GitHub's private
   reporting. Ask the owner to enable private vulnerability reporting in the repository
   settings.
2. Pin every `uses:` in `.github/workflows/*.yml` to a full commit SHA with the version in a
   trailing comment. Add `.github/dependabot.yml` for `github-actions` (weekly) and `swift`
   (weekly).
3. Add `actions/attest-build-provenance` to the Guest workflow's artifacts. Make sure the
   release artifacts are built from a clean checkout, not from a restored cache.
4. K-06: route every write to standard error through one helper that ignores `EBADF` and
   `EPIPE`. Test: `maw --version 2>&-` exits 0, and `maw --list 2>&-` exits with its normal
   status.
5. G-01 part 1: the first screen of `README.md` says, in one sentence, that by default a
   distribution can do anything the Mac user can. `maw --status` prints, per distribution,
   whether the switches hold (it already computes this) in a form that stands out (owner
   question 2).

**Owner questions.**

1. The contact in `SECURITY.md`: GitHub private vulnerability reporting only (recommended for a
   public repository, since it publishes no address), or also an email address?
2. Colors in `maw --status`, or a plain-text marker such as `[full access]`?

---

### WP-04: Clock synchronization with round-trip compensation

- **Wave:** 1.
- **Closes:** P57-1 (one-way time), P57-2 (frequency reset and periodic steps), P57-3 and M-07
  (no reserved connection). Rubric: R7.1 to R7.5, R8.3. WP-00 closes P57-4; see item 4 for the
  pair of versions that no bump can separate.
- **Size:** 400–600 lines. Protocol change.

**Why.** `GuestAgentClient.setClock` (`Sources/MawProtocol/GuestAgentClient.swift`) sends the
Mac's time read before sending. `GuestClock.adjust` (`Sources/MawAgentKit/AgentServer.swift`)
compares it with the guest's time when it handles the request, and steps the clock if the
difference exceeds `AgentProtocol.clockThreshold` (25 ms). Any delay counts as clock error, so a
busy guest's correct clock is stepped back and then forward. PR #57 measured −31.8 ms and
−43.5 ms backward steps under load. After each step `maw_clear_clock_correction` resets the
kernel's frequency, and with systemd-timesyncd disabled nothing disciplines the frequency. The
measured drift is about 0.7 ms per minute, so the clock is stepped about every 36 minutes. With
64 sessions open the agent answers `busy` and no check runs.

**Required changes.**

1. Protocol: replace `setClock(time)` with a two-step exchange:
   - `readClock` returns the guest's `CLOCK_REALTIME` in nanoseconds.
   - The daemon records its own realtime `t0` before sending and `t1` after the reply, and
     computes `offset = (t0 + t1) / 2 − guest`, the Mac's time less the guest's, as
     `offsetNanoseconds` in `docs/protocol.md` defines it and as a step or `ADJ_OFFSET` adds it
     to the guest's clock, and `delay = t1 − t0`.
   - Take up to four samples per check. Discard samples whose delay exceeds 20 ms, and use the
     one with the smallest delay. If none is left, skip the check and count it, as the current
     failure log does; but the first check after a wake or a boot steps with the sample of the
     smallest delay, whose error is at most half that delay, and the next check follows after
     the shorter interval that the plan states.
2. `adjustClock(offset, mode)` applies the correction, with the step threshold of R7.2:
   - If |offset| is at or above the threshold, or this is the first check after a wake or a
     boot: step (`clock_settime`). Keep the learned frequency: the kernel keeps it across a
     step, and the rate of the guest's clock relative to the Mac's does not change across a
     pause.
   - Below the threshold: give every sample that passed the delay bound to the kernel's PLL
     (`adjtimex` with `ADJ_OFFSET`, and `ADJ_STATUS` setting `STA_PLL` while it keeps the other
     status bits as read), with no dead band, so that the PLL learns the frequency.
   - Give offsets in nanoseconds: set `ADJ_NANO` in the modes. `STA_NANO` is a read-only
     status bit that `ADJ_NANO` turns on; setting it through `ADJ_STATUS` has no effect.
   - Choose `ADJ_TIMECONST` together with the check interval, and record both. The constant
     sets how fast and how stably the PLL corrects, and the kernel gives a smaller frequency
     correction to updates more than `1 << (SHIFT_PLL + 1 + constant)` seconds apart (32 s at
     the kernel's initial constant of 2). In microsecond mode the kernel adds 4 to a constant
     set with `ADJ_TIMECONST`; in nanosecond mode it takes the value as given.
   - Stop resetting the frequency: `maw_clear_clock_correction`
     (`Sources/CMawSystem/system.c`) sets it to 0.

   Record the decision in decision record 0030 or a new one.
3. Reserve agent connections for the daemon's requests that are not sessions: `readClock` and
   `adjustClock`, `sample`, `stopReadiness`, `packageAudit`, `shutdown`, and `info`. One shared
   slot is not enough, since several of them can be in flight at once. Either reserve one slot
   per kind, or have the daemon send them one at a time per machine; the plan states which,
   and how long a request may wait for another (the readiness question has 500 ms). The agent
   accepts at most 64 session connections besides them, and identifies a reserved connection
   by its request type within the first frame. MUST NOT let sessions use the reserved slots.
4. Bump `ProtocolVersion.current`. No bump can separate PR #57's guest files from a daemon
   built before PR #57, since both report protocol 13; the bump keeps this WP's guest files and
   older daemons apart.
5. Remove the known-limitation entries that this closes: "steps a busy guest's correct clock",
   "falls behind between two sets", and "64 open connections gets no clock check". Reword
   "version check accepts pull request D's guest files": it concerns only that pair, and it
   closes when those guest files are no longer in use.

**Constraints.**

- MUST NOT re-enable systemd-timesyncd. The Mac stays the only time authority (decision record
  0030, decision 19).
- The exchange MUST work for a guest that does not answer within 1 s: count a failure, never
  block the coordinator.

**Tests.**

- Unit `ClockOffsetTests`:
  - `usesTheSampleWithTheSmallestDelay`
  - `discardsSamplesAboveTheDelayBound`
  - `stepsOnlyAtOrAboveTheStepThresholdOrAfterAWake`
  - `slewsEverySampleBelowTheStepThreshold`
  - `neverStepsBackwardForADelayedReply`: inject a 60 ms delay on a correct clock and assert no
    adjustment.
- Agent `GuestClockTests`: `slewKeepsTheFrequencyCorrection`, `aStepKeepsTheFrequency`.
- Integration `ClockUnderLoadIntegrationTests`: rerun PR #57's two load trials for 10 minutes
  each, sample the offset every second with the method and uncertainty that R7.3 requires, and
  assert no backward step and a 99th-percentile offset under 10 ms. Also
  `aCheckSucceedsWith64SessionsOpen` and
  `aReadinessQuestionIsAnsweredDuringAClockCheckWith64SessionsOpen`.

**Acceptance.** R7.1 to R7.5 hold, with the integration results recorded in the pull request.

---

### WP-05: Settings stay out of the guest's reach; imports start contained

- **Wave:** 1.
- **Closes:** G-02, G-07. Rubric: R2.2.
- **Size:** two pull requests, each a daemon interface change: WP-05a (settings scope)
  150–300 lines; WP-05b (import, and the share per distribution) 500–800 lines.

**Why.** `~/.mawconfig`, each `distro.json` (`Sources/MawCore/DistroMetadata.swift`: `interop`,
`rosetta`), and the app's `settings.json` (`localShell`) are under the home folder, which the
default share makes writable for the guest. A guest can turn interop and the share back on for
the next start, and can choose the program the app runs on the Mac. An import boots the
imported archive with the share mounted and interop on, before the user has seen what it
starts.

**Why not a seal.** With the whole home folder shared writable, a guest can run code on the Mac
without touching maw's settings: through `~/Library/LaunchAgents`, `~/.zshrc`, `~/.config/git`
(a `core.fsmonitor` command runs at the next `git status`), or the `.git/hooks` of any project.
That code could confirm any change that a seal holds back. In that mode no setting is a
boundary, and a seal would only suggest one. The same holds with interop on: the guest runs Mac
programs as the user, and they can write the settings files directly. Only a share that the
guest cannot write (`readOnly` or `off`), with interop off, is a boundary. A folder share keeps
the settings files out of the guest's direct reach, but what the Mac later runs from a shared
folder can still change them, so maw reports the switches as not guaranteed under `folders`
(decision record 0029, decision 12).

**Required changes (WP-05a, settings scope).**

1. Every settings file is under `~/Library` (`state.json`, each `distro.json`, the app's
   `settings.json`) or directly in the home folder (`~/.mawconfig`, which a folder share cannot
   include, since a share holds folders only). `macShareFolders` MUST refuse `Library`, in any
   letter case and also when a symbolic link leads to it, with an error that names the folder
   and the reason (owner question 1). `VMConfiguration.folderProblem`
   (`Sources/MawVirtualization/VMConfiguration+Virtualization.swift`) already refuses every
   symbolic link and every name whose letter case differs from the folder's own, so only the
   plain name `Library` is a new refusal. `DaemonService.switches(_:)`
   (`Sources/MawDaemonKit/DaemonService.swift`) already reports `Library` and the folder that
   holds the running `mawd` as risky. `Library` becomes a refusal; the folder of `mawd` stays a
   warning until WP-15 moves `mawd` out of the home folder.
2. The state that `SwitchesState` (`Sources/MawXPC/MacShareState.swift`) computes, and that
   `maw --status` and `maw --list --verbose` already show (`Sources/maw/Reports.swift`), also
   appears in the app's distribution settings and wherever `maw --manage` changes a switch.
   Under `folders`, a distribution with interop on is reported as `interopOn`: today
   `switches(_:)` does not look at interop under `folders`. With `readOnly`, the state adds
   that the guest can still read the whole home folder, for example the private keys in
   `~/.ssh` and what other apps keep in `~/Library` outside the folders that macOS privacy
   permissions protect. `SwitchesState.hold` stands for both `readOnly` and `off`, and no
   reply names the mode of the settings file, so this item changes the daemon interface, as
   does the wider meaning of `interopOn`: bump `interfaceVersion` (Compatibility).
3. `docs/security.md`, "Settings": state when the switches hold, as decision 12 of decision
   record 0029 does; that `readOnly` protects the settings' integrity but not the
   confidentiality of the home folder; and that under `folders` the settings files are out of
   the guest's direct reach but not guaranteed.

**Required changes (WP-05b, import).**

1. `maw --import` registers the distribution with `interop = false` and `macShare = off` for
   that distribution, and does not start it (owner question 2). maw has no share setting per
   distribution today: `distro.json` holds only `interop` and `rosetta` (decision record 0029,
   decision 5), and `--manage` sets only those two. Add `macShare` to `distro.json` as they
   were added, with `maw --manage <distro> --set-mac-share <mode>`; record the new order of
   precedence in a decision record; and compute `SwitchesState` from each distribution's own
   mode. This changes the daemon interface: bump `interfaceVersion`. The new field lives in
   `distro.json` like `interop`, so another distribution whose share can write the home folder
   can change it: the containment holds only in the states where decision 12 says the switches
   hold, and `maw --status` and the import's own message say so. Where they do not hold, the
   message says both that the imported distribution starts with no share and no Mac programs
   and that another distribution could turn them back on.
2. Before the first start, `maw` lists:
   - `[boot] command` from the archive's `/etc/maw.conf`;
   - the enabled systemd units outside the distribution's stock set (a diff against a list
     shipped in guest files is enough for Ubuntu; otherwise list all enabled units);
   - the files in `/etc/profile.d`.

   Read them from the disk image in a provisioning machine, not on the Mac.
3. `maw --import --trust` keeps the previous behavior. The switches can be turned on later with
   `--manage`.

**Tests.**

- Unit `SettingsScopeTests`:
  - `libraryIsRefusedAsASharedFolder` (fails before the change)
  - `aSymbolicLinkToLibraryIsRefused` and `libraryInAnotherLetterCaseIsRefused` (regression
    tests: they pass before the change, because `folderProblem` already refuses both. The pull
    request records that under "Failing-first evidence" instead of a failure.)
  - `foldersWithInteropOnIsReportedAsInteropOn` (fails before the change)
  - `readOnlyNamesTheReadableHomeFolder` (fails before the change)
  - The existing tests in `Tests/MawDaemonKitTests/DaemonServiceSettingsTests.swift` and
    `Tests/mawTests/ReportsTests.swift` keep covering the other states.
- Integration `SettingsScopeIntegrationTests`:
  - `guestRootCannotChangeTheSettingsWithAReadOnlyShare`: with `macShare = readOnly` and
    `interop = false`, as root in the guest, every write under `/mnt/mac` fails.
  - `guestRootCannotReachTheSettingsWithAFolderShare`: with `macShare = folders`, one shared
    folder, and `interop = false`, as root in the guest, search every mounted share for
    `state.json`, `distro.json`, `settings.json`, and `.mawconfig`; assert that none is found
    and that no write outside the shared folder reaches the Mac.
- `ImportContainmentTests.anImportStartsWithInteropAndShareOff` and
  `...theFirstStartListsTheBootCommandAndUnits`.

**Owner questions.**

1. Refuse `Library` in `macShareFolders` (recommended), or only warn? The folder that holds
   the running `mawd` stays a warning either way.
2. `maw --import` will no longer start the distribution, and the distribution starts with
   interop and the share off, which needs a share setting per distribution (item 1). Accept
   this change for existing users?

---

### WP-06: Trust profiles at installation

- **Wave:** 1, after WP-05b, which adds `macShare` to `distro.json`.
- **Closes:** G-01 part 2. Rubric: R2.1.
- **Size:** 300–450 lines.

**Required changes.**

1. `maw --install` asks, when standard input is a terminal, for a trust profile:
   - **full:** as today (WSL-like);
   - **folders:** `macShare = folders` with folders the user names (suggest `~/Projects` if it
     exists), and `interop = false`;
   - **isolated:** `macShare = off`, `interop = false`, `forwardGuestLoopback = false`.

   `--trust-profile <name>` sets it without the question. Without a terminal and without the
   option, use the owner's default (owner question 1). The description of `folders` says that
   the guest can still run code on the Mac through a shared folder: git hooks and settings in a
   repository, build scripts, and editor settings that a Mac program later runs.
2. The profile is written to the new distribution's `distro.json` (`interop`, and `macShare`
   from WP-05b). maw never writes `~/.mawconfig`. The folders that `folders` names need a place
   per distribution too: add them to `distro.json` with `macShare`, in WP-05b or here, and the
   plan states which. `forwardGuestLoopback` applies to every distribution: for `isolated`,
   add a per-distribution `localhostForwarding` to `distro.json` as WP-05b adds `macShare`, or
   leave forwarding out of the profile and say so in its description (owner question 2).
3. Do not build an exclusion list for `full`. A share holds folders only, so files directly in
   the home folder (`~/.zshrc`) cannot be left out, and every list of risky folders misses some
   (`~/.config`, `~/.vscode`). G-11 replaces a deny list for the same reason.

**Tests.** `InstallProfileTests` for each profile, for the non-interactive default, and for the
`folders` warning; integration `isolatedProfileHasNoShareAndNoInterop`.

**Owner questions.**

1. Default profile without a terminal: `full` (compatible) or `folders` (safer)?
2. `isolated` and `localhost` forwarding (item 2): add a per-distribution `localhostForwarding`
   to `distro.json`, or leave forwarding out of the profile?

---

### WP-07: Guest-side and host-side hardening

- **Wave:** 1. Each item MAY be its own pull request.
- **Closes:** G-11, G-12, G-14, G-15, G-16, G-17, K-05. Rubric: R2 (partial), R1.
- **Size:** 50–250 lines each.

| Item | Change | Test |
| --- | --- | --- |
| G-12 | Hold vsock port 19799 with a `maw-agent.socket` unit (`ListenStream=vsock::19799`) that init writes; the agent takes the descriptor with `sd_listen_fds`. Bump the protocol, as "Compatibility" requires. A guest without systemd keeps today's listener (WP-16). | Integration: kill the agent; a non-root process fails to bind 19799; sessions resume after the restart. |
| G-11 | Replace the refused-type list with an allow list (`public.plain-text` and its non-script descendants, `public.image`, `public.audiovisual-content`, `com.adobe.pdf`, `public.html`, office documents, and plain folders (`public.folder`), which `xdg-open .` opens in the Finder as `README.md` documents, but no package or bundle (`com.apple.package`, which includes applications)), and also refuse when the default handler (`LSCopyDefaultApplicationURLForURL`) has a bundle ID in a deny list: Terminal, iTerm2, Python Launcher, Jar Launcher, Installer, Script Editor, Automator. First verify on a Mac whether `.py` opens in Python Launcher. | `OpenerTests.aPythonScriptIsRefused`, `...aShellScriptIsRefused`, `...aHandlerThatRunsFilesIsRefused`, `...aFolderOpensInTheFinder`, `...anApplicationIsRefused`. |
| G-15 | Start each distribution's Mac programs under a per-distribution launchd job, or track every descendant, and kill them at stop or when interop is turned off. `proc_listchildpids` lists direct children only, and a program that forks twice moves under launchd, so tracking by parent misses it; choose a mechanism that a double fork cannot escape and record the choice. | Integration: a Mac program that forks twice, calls `setsid`, and sleeps is gone 2 s after `--terminate`. |
| G-16 | When the two screen-lock signals disagree for more than 5 s, refuse clipboard and open requests until they agree. | `SessionGateTests.disagreementRefuses`. |
| G-17 | Rate-limit clipboard reads per distribution (owner question 1) and add `clipboardRead = ask`. | `ClipboardReadLimitTests`. |
| G-14 | Keep the password in `[UInt8]`, zero it with `memset_s` after use, send it as `xpc_data`; never form a `String`. | Unit test that the buffer is zero after `install` returns. |
| K-05 CR-3 | Parse `Content-Range`; restart from 0 when its start differs from the requested offset. | `ImageCacheTests.aMismatchedRangeRestartsFromZero`. |
| K-05 CR-8 | Record a stop requested during a start and carry it out as soon as the start completes. | `VirtualMachineTests.aStopDuringStartStopsAfterTheStart`. |

**Owner questions.**

1. The clipboard read limit per distribution (G-17): 30 per minute, as the review suggests, or
   another value?

---

### WP-08: Test infrastructure

- **Wave:** 1. Start the owner action of item 1 at once.
- **Closes:** T-01 to T-05, T-07, K-01, K-08 (with WP-13), U-04. Rubric: R1.1, R1.2, R3.2,
  R4.1 to R4.6.

1. **T-01 (owner action first).** A physical Apple Silicon Mac as a self-hosted runner. A Mac
   mini is enough; a rented bare-metal Mac (EC2 mac2.metal, MacStadium) also works.
   - Label the runner `maw-hardware`, and run it as a dedicated user.
   - Jobs on the runner run only on `push` to branches of this repository, on `schedule`, and
     on `workflow_dispatch`; never on `pull_request` or `pull_request_target`. A pull request
     from a fork runs the workflow file from the fork, so an `if:` condition in it protects
     nothing, while only collaborators can push to this repository's branches. Nor on the
     branches that Dependabot creates (WP-03, item 2): the runner's jobs set
     `branches-ignore: ['dependabot/**']` on `push`.
   - **Owner action:** in the repository settings, require approval for workflow runs from
     outside contributors.
   - Define the smoke set as a group of `scripts/test-groups.sh`, listed by suite and test as
     the groups of decision record 0018 are, since the pinned toolchain's `swift test` cannot
     select tests by tag; move to a tag once it can. The group includes every integration test
     named in `docs/security.md` and one boot test; it must run in under 10 minutes on every
     push to a branch of this repository. A CI check fails when a test that `docs/security.md`
     names is missing from the group. Run the full integration suite nightly; on how many
     macOS versions is owner question 1.
2. **T-02.** Replace waits in tests, file by file, worst first, with event-based waits. Track
   the count in the pull request; the target is at most 50 (R4.3). Add a weekly job that runs
   each test three times and posts the differences. Start with the two tests that failed
   intermittently in PR #63's runs: `IdleStopTests.useDuringTheQuestionKeepsTheMachineRunning`
   (`macProgram`), a polling wait, and
   `ByteRelayPlainTests.dropsInputForATerminalThatItsProgramHasClosed`.
3. **T-03.** Unit tests on `macos-14`, `macos-15`, and `macos-26` runners. First check that each
   runner image has a toolchain that builds the package with the Swift version that `ci.yml`
   uses today. If one has none, report it and ask the owner whether to raise the supported
   minimum instead (R4.5). Keep a macOS 26 runner while macOS 26 is supported: it found the
   abort of PR #63, which macOS 27 did not show. Add a test that cancels each public default
   argument that is an async closure that waits (K-08: `openDeadline` of `MacServices`,
   `answerDeadline` of `DNSRelay.Environment`, and `waitWhilePaused` of `SleepCoordinator`),
   and run it there; if one aborts, that pull request fixes it as WP-13, item 5, describes.
4. **T-04.** libFuzzer targets on a Linux runner with the swift.org toolchain. `MawCore` and
   `MawProtocol` compile on Linux, and Apple's toolchain does not ship libFuzzer.
   - Targets: `FrameDecoder`, `DNSQuery.parse`, `ControlMessage`, `MawConf`, `Settings`, and
     the import stream's header checks.
   - Move the parsing core of `Settings` and of the import stream's header checks
     (`Sources/MawDaemonKit/ImportStream.swift`) into `MawCore` so that they can be fuzzed
     (small refactors; keep the macOS parts in `MawDaemonKit`).
   - Seed corpora from the existing tests.
   - Weekly 30 minutes per target; every crash becomes a regression test.
5. **T-05.** `swift test --enable-code-coverage` and `llvm-cov export`; report region coverage,
   as `llvm-cov export` reports it for Swift, whose coverage data has no branch counts, for the
   modules in R4.4 on each pull request; fail when a listed module drops below 90 %. The plan
   checks this with the pinned toolchain first.
6. **K-01.** Weekly `swift test --sanitize=thread`. Add `scripts/check-concurrency-escapes.sh`
   for R3.1 and run it in CI.
7. **U-04.** Soak tests as a manual-dispatch workflow on the hardware runner:
   - sleep and wake every 10 minutes for 24 hours (`pmset sleepnow` with a scheduled wake);
   - Wi-Fi off and on, and VPN up and down, if the runner has one;
   - 7 days of a scripted workload.

   Record memory, descriptors, and threads of `mawd` and each VM process every minute, and
   fail on monotonic growth. Where the soak runs is owner question 2.
8. **R1.2.** List every `precondition`, `fatalError`, `try!`, and force unwrap in `Sources/`,
   each with the reason it is not reachable from outside input, or replace it. Add
   `scripts/check-crash-sites.sh`, which fails on any site that is not in the list, and run it
   in CI.
9. **T-07.** Processes that a test starts end when the test process ends, also when it
   crashes, for example by watching a pipe from it: the `/bin/sleep` children of
   `MacProgramProcessTests` (`spawnIntoGroup`), the lock holder of `DiskImageTests`, and the
   monitors of Mac programs (`maw_spawn`). Every CI test step has `timeout-minutes`. In PR #63,
   such processes kept `swift test`'s output open after a crash, and the step waited 60
   minutes.

**Owner questions.**

1. One Mac runs one macOS version, so integration tests on two macOS versions nightly (R4.5)
   need a second hardware runner. Add one (owner action), with R4.5 unchanged; or change R4.5
   to integration tests nightly on one macOS version, and on the oldest supported version
   before each release (WP-15)?
2. The soak tests of item 7 (R4.6) take the runner for up to 7 days, during which item 1 needs
   it for every push. Run them on a second runner; or in windows that the owner sets, during
   which push jobs wait and R4.1's 10 minutes do not apply?

---

### WP-09: Leftovers of PR #57

- **Wave:** 1, after WP-04, which changes the same `setClocks`.
- **Closes:** P57-5 (test hooks in production), P57-6 (`setClocks` does not skip paused
  machines), P57-7 (`pauseEnded` sleeps 2^30 s), P57-8 (weak negative tests). Rubric: R8.4,
  R4.
- **Size:** under 250 lines.

1. Put `simulateSleep`, `--allow-simulated-sleep`, and `--clock-check-interval` behind
   `#if MAW_TEST_HOOKS`, defined only in builds for tests, in their own build folder (see
   "Production code"). A release build's daemon interface MUST NOT offer the hook. Removing it
   changes the interface, so bump `interfaceVersion`.
   - Today `scripts/integration-test.sh` builds in `.build` with `swift build --build-tests`,
     and starts the test daemon with `--allow-simulated-sleep`, which the sleep and clock
     integration tests need. Change it to build in the test build folder with the condition
     defined, and change `scripts/sign-dev.sh` to sign that folder's products too.
   - Check that a build in `.build` has no hook: its daemon refuses `--allow-simulated-sleep`
     as an unknown option.
   - Every test that uses the hooks is behind the same condition, so that
     `swift build --build-tests` and `swift test` in `.build`, which `CLAUDE.md` lists, still
     build. Today these are in `ServeOptionsTests`, `LaunchAgentTests`, `ClockCheckTests`,
     `DaemonServiceTests`, `RemovalTests`, `SleepCoordinatorTests`, `InterfaceCodingTests`,
     the integration tests, and `Tests/maw-integration-probe`; the plan lists them from a
     search.
   - The same condition covers the other options of `mawd serve` that exist only for tests:
     `--rosetta-not-installed`, `--rosetta-share-fails`, `--pasteboard-name`,
     `--opener-record`, and `--session-state-file`, for the integration tests; and
     `--sample-interval-ms`, `--sample-with-info`, `--without-mac-share`,
     `--without-forwarding`, `--without-dns`, `--without-interop`, `--without-rosetta`, and
     `--without-session-hold`, for the measurements, whose scripts then build with the
     condition. The options that keep a test daemon apart from the owner's (`--label`,
     `--log-directory`, `--settings-file`, `--mac-share-home`, `--kernel-directory`,
     `--image-cache-directory`, and the two idle timeouts) stay, refused for `dev.maw.mawd`
     where they are refused today. The plan lists them from a search.
   - CI builds and runs the unit tests with the condition defined, in the test build folder,
     and every `scripts/test-groups.sh` step, `check` included, uses that folder. A second
     step builds `mawd` in `.build` without the condition and checks that
     `--allow-simulated-sleep` is refused. No test stops running in CI because of the
     condition.
2. `SleepCoordinator.setClocks` skips machines in `simulated`, as `checkClocks` does; the
   figure sampler skips paused machines.
3. Replace the default `pauseEnded()` with a continuation that is resumed only by cancellation,
   or make the requirement non-defaulted.
4. Rewrite the negative checks of `PausableClockTests` and `IdleTimersAsleepTests` to assert
   `TestClock.sleeperCount` right after `advance`.
5. Remove the known-limitation entry "Three review notes on the test daemon's simulated sleep
   remain open".

---

### WP-10: Machines survive the daemon; sessions resume

- **Wave:** 2. Needs the owner's approval of the design first.
- **Closes:** M-01, M-04, M-07 (queueing part). Rubric: R6.3.
- **Size:** large (1,500 or more). Split into a design pull request and at least three
  implementation pull requests.

**Why.** All machines belong to `mawd`. A daemon crash or update stops every distribution and
ends every session. A guest-triggered crash of the daemon is a denial of service for all
distributions.

**Design to propose (decision record first).**

- Each machine runs in its own process, `maw-vm`, started by `mawd`, owning its
  `VZVirtualMachine`. `mawd` talks to it over XPC or a Unix socket, using the same peer
  validation as clients. If `mawd` exits, `maw-vm` keeps running; a new `mawd` reconnects by
  scanning a registry file of running machines (PID, start time, socket path) and validating
  each.
- Sessions get an identifier. On loss of the client connection, the agent keeps the PTY and up
  to 1 MiB of output for 60 seconds. A client reconnects with the identifier and a fresh
  dial-back nonce.
- Figures read the `maw-vm` PID directly. The disk-image lookup goes away (M-04).
- Requests beyond the agent's session limit wait up to 10 s in a queue instead of failing with
  `busy` (M-07).
- A daemon update keeps the machines running, unless it changes the guest protocol or the
  interface between `mawd` and `maw-vm`; the design states what such an update does to them.
  Where they keep running, `mawd install` no longer needs WP-00's `--shutdown` request: the
  design states how that request, the install rule of "Compatibility", and the README's update
  procedure change. `mawd uninstall` still stops the machines, with WP-00's refusal; the
  design states how it stops them when the daemon cannot answer, since the daemon's exit no
  longer does.
- launchd kills the processes left in a job's process group when the job ends, unless the job
  sets `AbandonProcessGroup` (launchd.plist(5)): the design states how `maw-vm` outlives the
  job of `mawd`. The daemon's exit then no longer stops the machines (WP-00 item 6), so the
  design also states what stops each guest in order at logout and at a Mac shutdown, within
  which time limit, and how item 6's text in `docs/daemon.md` and its entry under M-01 in
  `docs/known-limitations.md` change.

**Tests.**

- `DaemonRestartIntegrationTests.aRunningSessionSurvivesKillingTheDaemon`: `vim` open; kill
  `mawd`; it restarts; the session continues with its screen.
- `...aMachineSurvivesADaemonUpdate`.
- `...aMawVmStopsItsGuestInOrderOnSIGTERM`: send `SIGTERM` to a test machine's `maw-vm`;
  assert that its guest stopped in order, not forced off.
- `SessionQueueTests.the65thSessionWaitsThenStarts`.

---

### WP-11: Isolated network mode

- **Wave:** 2.
- **Closes:** G-05 part 2. Rubric: R2.5.

Replace or complement `VZNATNetworkDeviceAttachment` with `VZFileHandleNetworkDeviceAttachment`
and a user-space network stack in the daemon or in `maw-vm`. gvisor-tap-vsock and Lima's
`user-v2` mode are prior art; do not add a dependency without a decision record. With
`networkIsolation = true`, the stack drops traffic to the gateway, to other machines' addresses,
and optionally to RFC 1918 ranges (owner question 1). Measure throughput against the NAT
attachment and report it; do not make isolation the default unless the cost is under 10 %.

Tests: the WP-02 reachability tests run again with `networkIsolation = true` and assert that
both paths are blocked; outbound HTTPS still works.

**Owner questions.**

1. Should isolated mode also block RFC 1918 ranges (the local network)?

---

### WP-12: Memory and disk defaults

- **Wave:** 2.
- **Closes:** M-02, M-08.

1. Drive the balloon from `MemAvailable`. `FigureSampler` reads it only while a client watches the
   distributions, so the balloon takes a reading of its own while a machine runs, through a
   reserved connection of WP-04, item 3, which counts as no activity; the plan states its interval
   and cost. When the guest has more than 25 % of its memory free for 2 minutes, inflate the
   balloon by half of the free memory above that 25 %; deflate when free memory falls under 15 %.
   Before choosing the policy, measure what happens when the guest suddenly needs memory while the
   balloon is inflated: whether Virtualization.framework deflates it on its own, and whether the
   guest's OOM killer acts first. Keep a reserve that covers that case. Record the policy in a
   decision record with measurements.
2. Consider capping the default memory at `min(half of the Mac's memory, 8 GiB)` (owner
   question 1).
3. `maw --install` explains `diskSync` and offers `fsync` with the measured speed difference.

Tests: a unit test of the balloon policy with an injected clock; integration
`hostMemoryFallsAfterTheGuestFreesMemory` (allocate 2 GiB in the guest, free it, and assert the
VM process's footprint falls within 10 minutes) and `aSuddenAllocationAfterInflationSucceeds`
(inflate the balloon, then allocate 2 GiB at once in the guest, and assert that no process is
killed).

**Owner questions.**

1. Cap the default memory at `min(half of the Mac's memory, 8 GiB)`?

---

### WP-13: Code structure

- **Wave:** 2. Pure refactors; no behavior change. Each pull request states "no behavior
  change" and passes the full suite unchanged.
- **Closes:** K-02, K-03, K-04, K-07, K-08 (with WP-08). Rubric: R3.3 to R3.6.

1. One `SpawnConfiguration` used by `StreamingProcess` and `Launchctl` (K-02); one
   queued-input writer; one step-timing helper.
2. Move blocking calls (`Install.swift`, `DaemonClient.swift` `launchctl print`,
   `VirtualProvisioningMachine` input, `Launchctl.waitUntilRemoved`) off the cooperative pool;
   use `SuspendingClock` for `Launchctl`'s time limit (K-03). Also in tests: the `readToEnd` of
   `PortForwarderTests.resetsAConnectionBeyondItsLimit`, which hangs a run with one cooperative
   thread (PR #63).
3. Split files over 700 lines:
   - `MacProgramHost` into policy, process lifetime, and I/O relay;
   - `Messages` by channel;
   - `MawError` by domain;
   - `MacClient`, `DaemonInterface`, `VirtualMachineHandle`, `DaemonService` as their structure
     suggests.
4. Shorten doc comments over five lines; move their history and measurements into the decision
   records they belong to, and link them (K-07). Add `scripts/check-doc-comment-length.sh` to CI.
5. Replace each public default argument that is an async closure that waits and may be
   cancelled (K-08: `openDeadline` of `MacServices`, `answerDeadline` of
   `DNSRelay.Environment`, and `waitWhilePaused` of `SleepCoordinator`) with an overload that
   passes a named function, as `StopProgress.reporting` (`Sources/MawClient/StopProgress.swift`)
   does since PR #63.

---

### WP-14: Adjacent versions work together

- **Wave:** 3.
- **Closes:** M-05. Rubric: R6.4.

The handshake carries a supported range instead of one version: the daemon supports guest
protocol versions N and N−1, and the agent reports its own. Features that need N are used only
when both sides have N. Guest files ship inside the app bundle (WP-15); a running machine keeps
its files until it stops. Add `CompatibilityTests` for N with N−1 in both directions and an
integration test that updates the daemon while a machine runs.

---

### WP-15: Release and the chain of trust

- **Wave:** 3. Mostly owner actions; agents prepare and verify.
- **Closes:** D-05, G-08, G-09, G-10, U-01, U-02. Rubric: R2.7, R6.1.

Order matters. Do not start step 2 before step 1 is decided.

1. **License (owner decision).**
   - Choose open source (Apache 2.0 or MPL 2.0), source-available (BSL), or a private
     repository.
   - In every case, add `THIRD_PARTY_NOTICES` with the licenses of SwiftTerm (MIT),
     swift-argument-parser (Apache 2.0), and swift-log (Apache 2.0).
2. **Developer ID (owner action: Apple Developer Program).**
   - Sign every binary with a Developer ID and enable Hardened Runtime, without
     `get-task-allow`.
   - Notarize, and staple the ticket.
   - Change `PeerRequirement` to
     `anchor apple generic and certificate leaf[subject.OU] = "<TEAMID>" and identifier "dev.maw.maw"`
     (and the matching identifiers).
3. **App bundle.**
   - `maw.app` contains `maw`, `mawd`, `maw-vm` (WP-10), the guest files, and the terminal app.
   - Register `mawd` with `SMAppService.agent`, so that the daemon no longer runs from the
     working tree under the home folder (G-08).
   - Add a menu item that installs a symbolic link to `maw` in `/usr/local/bin`.
4. **Guest files.**
   - Sign `SHA256SUMS` with minisign or Sigstore. Decide which, with a decision record (a new
     dependency for verification).
   - Embed the public key and the expected hashes in `mawd`, and verify before every boot.
   - `fetch-guest.sh` replaces the set atomically by renaming a directory.
5. **Distribution.** Publish a Homebrew cask. Updates through Sparkle 2 with an EdDSA-signed
   appcast; record the dependency first.
6. **U-02 (owner action: create the certificate).** This step depends on no other; do it at
   any time, the sooner the better. Until step 2, sign development builds with a stable
   self-signed code-signing certificate from the Keychain, so that TCC permissions persist
   across builds; document it in the developer guide.

Acceptance: R6.1 on a clean physical Mac with macOS 14. A macOS virtual machine cannot start
virtual machines of its own, so it can check only installation, Gatekeeper, and updates.

---

### WP-16: Signed remote catalog and more distributions

- **Wave:** 3.
- **Closes:** M-06, U-03. Rubric: R6.5.

1. A catalog JSON hosted on GitHub Releases or a static site, signed with the same key system
   as WP-15 step 4, with a version and an expiry date. `CatalogData.swift` becomes the
   fallback for offline first runs.
2. Add Debian, Fedora, and Alpine images, each with its SHA-256 in the signed catalog. Verify
   that systemd-based images and Alpine's OpenRC work with the agent's assumptions, or exclude
   OpenRC and record why.
   - WP-00's busy check knows dpkg and apt only. Before adding a distribution, extend it to
     that distribution's package manager (the locks and processes of `rpm` and `dnf`, or of
     `apk`), or the idle-stop defect returns there.
   - Without systemd and logind, decide how the busy check and the agent's port (G-12) work.
3. Import: support zstd archives by decompressing with `/usr/bin/zstd` if present (or a
   recorded dependency), keeping the rule that only the compression layer is undone on the Mac.

---

### WP-17: Kernel patch and UDP

- **Wave:** 3.
- **Closes:** M-03, U-05.

1. Try idmapped mounts (`mount_setattr` with `MOUNT_ATTR_IDMAP`) on virtiofs in the current
   kernel. If they work, drop `0001-virtiofs-owner-options.patch`. Otherwise prepare an
   upstream submission and a weekly CI job that applies the patches to the latest LTS kernel
   and boots it.
2. UDP forwarding over the same framed model, preserving datagram boundaries. Add a port
   mapping for ports under 1024 (`80 → 8080`).

---

### WP-18: Documentation and ownership

- **Wave:** 3 and ongoing.
- **Closes:** D-01, D-02. Rubric: R5.1, R5.2, R5.4, R5.5.

1. `README.md` at most 150 lines. Move the rest to `docs/user/`, `docs/dev/`, and
   `docs/design/`.
2. Open a labeled GitHub issue (`limitation`, `phase:12b`, and so on) for each entry of
   `docs/known-limitations.md`, with a script, and link it from the entry. The file stays, as
   `CLAUDE.md` requires.
3. `scripts/check-doc-references.sh` validates every `path:line` and `path` reference in
   `docs/`.
4. **Owner action (D-01).** For each trust boundary, the owner writes half a page in their own
   words: dial-back, interop caller checks, opening, XPC peer validation, settings scope.
   Agents MUST NOT write these; they MAY review them for accuracy afterwards. Look for a second
   maintainer once the license allows it.

U-06 (Apple Silicon and macOS 14 or later only) needs no change.

## Sequencing

- Work packages run one at a time: `CLAUDE.md` allows one phase at a time, and the Mac has one
  test daemon for integration tests. The waves set the priority.
- **Wave 0** (about 2 weeks): WP-00 first, then WP-01, WP-02, WP-03.
- **Wave 1** (4 to 6 weeks): WP-04, WP-05, WP-06 (after WP-05b), WP-07, WP-08, WP-09 (after
  WP-04).
  WP-08's hardware runner unblocks the integration acceptance of every later WP; start its
  owner action at once.
- **Wave 2** (6 to 10 weeks): WP-10, WP-11, WP-12, WP-13. WP-11 after WP-10, since it uses
  `maw-vm`.
- **Wave 3** (4 to 8 weeks): WP-14, WP-15, WP-16, WP-17, WP-18. WP-14 before WP-15 step 3.

The estimates assume one full-time developer working with agents.

## Final audit

The program is complete when an agent that has not worked on it runs this audit on `main` and
every line passes. It reports each line with evidence (a command and its output, a CI run, or a
merged pull request).

- [ ] Every criterion R1.1 to R8.5 holds, with evidence.
- [ ] Every finding ID in Appendix A is "fixed", "already resolved", or "did not reproduce" in
      a merged pull request.
- [ ] `scripts/check-security-entries.sh`, `check-concurrency-escapes.sh`,
      `check-doc-comment-length.sh`, `check-doc-references.sh`, and `check-crash-sites.sh`
      pass in CI.
- [ ] The latest nightly integration run, the latest weekly fuzz, sanitizer, and flake runs, and
      the latest soak run are green.
- [ ] An independent security review of the final state has no open Medium or higher finding.
- [ ] The known-limitations count is lower than on `bc7b549`, and none of the remaining items
      loses data or is a Medium or higher security finding.

## Appendix A: findings and their work packages

| ID | Finding | Severity | WP |
| --- | --- | --- | --- |
| N-01 | Idle stop forces a busy guest off and corrupts dpkg | High | WP-00 |
| G-01 | Default settings give the guest the Mac user's power | High | WP-03, WP-06 |
| G-02 | Security settings live in guest-writable files | High | WP-05 |
| G-03 | OSC 52 writes the Mac clipboard unchecked | Medium | WP-01 |
| G-04 | OSC 8 opens any URL scheme | Medium | WP-01 |
| G-05 | NAT reachability of Mac services and other guests | Medium | WP-02, WP-11 |
| G-06 | Guest loopback services exposed to the Mac's browser | Medium | WP-02 |
| G-07 | Imports boot with the share and interop on | Medium | WP-05 |
| G-08 | Development daemon runs from the home folder | Medium | WP-15 |
| G-09 | Ad-hoc signing makes the code requirement an identifier only | Medium | WP-15 |
| G-10 | Guest files are unsigned CI artifacts | Medium | WP-15 |
| M-01 | One daemon owns every machine; sessions do not resume | Medium | WP-10 |
| K-01 | Concurrency outside the compiler's checks | Medium | WP-08, WP-13 |
| T-01 | No VM tests in CI | Medium | WP-08 |
| T-02 | Time-dependent, flaky tests | Medium | WP-08 |
| D-01 | One developer; ownership of generated code | Medium | WP-18 |
| U-01 | No distributable package | Medium | WP-15 |
| P57-1 | Clock offset ignores the round trip; steps correct clocks back | Medium | WP-04 |
| P57-3 | No clock check with 64 sessions open (with M-07) | Medium | WP-04 |
| N-02 | The agent's error texts reach the terminal, the app, and `mawd.log` unfiltered | Medium | WP-01 |
| G-11 | `xdg-open` relies on a deny list | Low | WP-07 |
| G-12 | Agent port can be taken during a restart | Low | WP-07 |
| G-13 | Titles and program names unfiltered | Low | WP-01 |
| G-14 | Password not zeroed | Low | WP-07 |
| G-15 | Mac program descendants outlive the distribution | Low | WP-07 |
| G-16 | Screen lock read partly from an undocumented key | Low | WP-07 |
| G-17 | `pbpaste` hands every copied text to the guest | Low | WP-07 |
| M-02 | Balloon not driven | Low | WP-12 |
| M-03 | Own kernel patch | Low | WP-17 |
| M-04 | Figures depend on an undocumented process model | Low | WP-10 |
| M-05 | Host and guest must come from the same build | Low | WP-14 |
| M-07 | 64-session limit without queueing | Low | WP-04, WP-10 |
| K-02 | Duplicated logic | Low | WP-13 |
| K-03 | Blocking calls on the cooperative pool | Low | WP-13 |
| K-04 | Large files | Low | WP-13 |
| K-05 | CR-3 and CR-8 | Low | WP-07 |
| K-06 | `maw` crashes with standard error closed | Low | WP-03 |
| T-03 | One macOS version | Low | WP-08 |
| T-04 | No structure-aware fuzzing | Low | WP-08 |
| T-05 | No coverage | Low | WP-08 |
| T-06 | Actions pinned by tag | Low | WP-03 |
| D-02 | Documentation volume and mixed audiences | Low | WP-18 |
| D-03 | Missing entries in `security.md` | Low | WP-02 |
| U-02 | TCC questions after every build | Low | WP-15 |
| U-04 | Sleep, VPN, and soak not measured | Low | WP-08 |
| P57-2 | Frequency reset; periodic steps | Low | WP-04 |
| P57-4 | Protocol not bumped for a guest behavior change | Low | WP-00 |
| P57-5 | Test hooks in the production daemon | Low | WP-09 |
| P57-6 | `setClocks` does not skip paused machines | Low | WP-09 |
| P57-7 | `pauseEnded` waits 2^30 s | Low | WP-09 |
| P57-8 | Negative tests can pass when a timer fires early | Low | WP-09 |
| K-08 | Public default arguments that are cancellable async closures; one aborted on macOS 26 (PR #63) | Low | WP-08, WP-13 |
| T-07 | Processes of a crashed test hold `swift test`'s output | Low | WP-08 |
| M-06 | One catalog entry; no signed remote catalog | Info | WP-16 |
| M-08 | Full disk synchronization by default | Info | WP-12 |
| K-07 | Doc comments are 15 % of the source | Info | WP-13 |
| D-04 | No `SECURITY.md` | Info | WP-03 |
| D-05 | Proprietary license on a public repository | Info | WP-15 |
| U-03 | One distribution | Info | WP-16 |
| U-05 | No UDP, no ports under 1024 | Info | WP-17 |
| U-06 | Apple Silicon and macOS 14 or later only | Info | none |

## Appendix B: prompt for a worker agent

Give a worker agent this text, with the WP number filled in:

```text
You are working on the maw repository. Your task is work package WP-<NN> of
prompts/quality-program.md.

Read, in this order: CLAUDE.md; the sections "How to read this document",
"Directives for every agent", and "Scoring rubric" of prompts/quality-program.md;
then WP-<NN> in full, and every file and decision record it names.

Before writing any code:
1. Follow the verification protocol for every finding that WP-<NN> closes, on the
   latest main, and report what you found, including findings that are already
   resolved or that do not reproduce.
2. List the owner questions of WP-<NN> that have no answer in this conversation,
   and stop until they are answered.
3. Present a plan: branch name, files to change, tests to write first, interface
   and protocol version changes, known-limitation entries added and removed, and
   an estimate of added lines outside Tests/.

Wait for approval of the plan. Then write each failing test first, show that it
fails for the stated reason, implement, and run the acceptance checks of CLAUDE.md
and of WP-<NN>. Do not mark anything done that you have not run. Report failures
and skipped checks as plainly as successes.
```

## Appendix C: prompt for the independent reviewer agent

Before a WP's pull request is opened, give a separate agent this text. That agent MUST NOT have
written the code.

```text
Review the diff of branch <branch> against main in the maw repository, for work
package WP-<NN> of prompts/quality-program.md.

You did not write this code. Assume it contains at least one defect, and look for
it. For each acceptance criterion and rubric criterion that the pull request
claims, check whether it actually holds: run the named tests, read the code paths,
and try to construct an input or a timing that breaks it. Pay particular attention
to: refusal paths, data from the guest, cancellation and races, version checks,
anything that loosens a default, and tests that would pass even if the code were
wrong. Check that every way into the guest or the host that the diff adds or
changes has an entry in docs/security.md.

Report each finding as: observation, impact, proposed resolution, and severity
(High, Medium, Low). Report "no finding" only for criteria you actually checked,
and name how you checked each.
```
