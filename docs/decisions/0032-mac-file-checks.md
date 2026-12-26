# 0032: Where the checks of a Mac file live

- Status: Accepted
- Date: 2026-12-21

## Context

The daemon refuses some of what a guest asks the Mac to open or copy: URLs of other schemes,
paths outside the share, files of refused types, and text that is not UTF-8 or larger than
16 MiB ([0026](0026-clipboard-and-open.md), decisions 3 and 4; [0029](0029-settings.md),
decision 13). The terminal app applies none of it to the links and clipboard writes of its panes
(findings G-03 and G-04 of `prompts/quality-program.md`). WP-01 of that program makes the app
apply the same rules, and requires that they are not duplicated.

The rules lived in `MawDaemonKit`, which the app cannot import: it links
Virtualization.framework and holds the daemon's machines. `CLAUDE.md` keeps platform-specific
code in its own module, and requires that `MawCore` and `MawProtocol` compile on Linux, where
the guest agent is built. The rules are of two kinds:

- **Pure rules.** The scheme allowlist and the UTF-8 and size rule (`OpenTarget` and
  `ClipboardText`, already in `MawCore`); the translation of a guest path under the share
  (`MacShareScope`); the decision whether a file of given attributes and types is refused
  (`RefusedTypes`); and `ClipboardRules.copyRefusal`.
- **The inspection of a file.** `OpenFileCheck` resolves the path with `realpath`, opens it with
  `maw_openat` without following a link, reads its mode with `fstat` and its first bytes with
  `pread`, asks Foundation whether a folder is a package and for its content type, looks up the
  types of its extension with `UTType`, and checks with `F_GETPATH` that the file is still where
  it was checked. Each of these needs macOS.

## Decision

1. **The pure rules move to the portable modules**: `MacShareScope` to `MawCore`, and the
   refused-type decision (`RefusedTypes`, `OpenFileAttributes`, `OpenFileRules`), `OpenItem`,
   `OpenRefusal`, and `ClipboardRules.copyRefusal` to `MawProtocol`, next to `MacRefusal` and
   `OpenRefusedKind`. They compile unchanged on Linux.
2. **A type is given to the decision as a predicate**: whether it conforms to an identifier.
   `UTType.conforms(to:)` answers it on macOS. The decision takes the first kind of the table
   that names an identifier the type conforms to, exactly as the check did with `UTType`; a set
   of identifiers from `UTType.supertypes` would only approximate `conforms(to:)`.
3. **The inspection moves to a new macOS-only module, `MawMacFiles`**, which `MawDaemonKit`
   imports now and the terminal app imports with WP-01's second pull request. As in most files of
   the other macOS-only modules, its code is wrapped in `#if os(macOS)`. No existing module fits:
   `MawXPC` holds the daemon interface's messages; `MawClient` is the client side of that
   interface, and `MawDaemonKit` does not depend on it; `MawTerminalIO` handles a terminal's raw
   mode and signals; `MawVirtualization` would link Virtualization.framework into the app.
4. **What reads the Mac's pasteboard stays in `MawDaemonKit`**: `ClipboardRules.paste`, as an
   extension of the type that `MawProtocol` now declares, and the openers.

## Consequences

- The daemon decides as before: the moved tests (`RefusedTypesTests`, `OpenFileCheckTests`,
  `MacShareScopeTests`) pass unchanged in the test targets of their new modules, and
  `OpenFileRulesTests` runs the decision with injected predicates.
- The check now reads a file's resource values and extension types before it decides, where it
  read them only after the execute bits and the Mach-O header had not refused the file. The
  result is the same; a refused executable costs these reads too.
- The terminal app can apply the daemon's rules by importing `MawCore`, `MawProtocol`, and
  `MawMacFiles`. For a link in a Linux pane, whose path is under `/mnt/mac`, nothing is copied:
  `OpenFileCheck.check(guestPath:)` is public. A link in a local pane names a Mac path, which
  `OpenFileCheck.check(macPath:)` checks since WP-01's second pull request
  ([0033](0033-terminal-escape-policy.md)).
