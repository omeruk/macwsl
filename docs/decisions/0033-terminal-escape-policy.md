# 0033: What a program in a pane may do to the Mac

- Status: Accepted
- Date: 2026-12-26

## Context

A program in a pane of the terminal app reaches the Mac through its output alone. OSC 52 writes
the clipboard, and a link, one of OSC 8 or a URL or a path that SwiftTerm finds in the text, opens
at a click. The app carried out both without a look at the interop switch or the screen lock, asked
nothing, and opened every scheme and every file (findings G-03 and G-04 of
`prompts/quality-program.md`). For `pbcopy` and `xdg-open`, the daemon refuses what is dangerous
([0026](0026-clipboard-and-open.md)).

Output is not a decision of the owner. A file that they show with `cat`, a log, or a program on
another computer that they reach with ssh can hold any sequence, and chooses when it arrives.

## Decision

1. **In a Linux pane, the daemon answers whether the distribution may use the Mac now.** The new
   request `macAccess` (interface version 18) makes the checks of a clipboard or open request in
   their order: the interop switch, then the screen lock and the console. Its answer is the refusal,
   or what the machine shares, as it started. The app applies the rules on the text, the URL, and
   the file itself, with the code that the daemon uses ([0032](0032-mac-file-checks.md)).
2. **No answer is a refusal**, also when none comes within 5 seconds: a daemon that hangs would
   otherwise hold up the pane's next write for good.
3. **The session decides which pane it is, not the profile**, because a Linux tab can fall back to
   the local shell. A Linux session that has not opened its distribution yet is refused.
4. **In a local pane, the daemon is not asked.** A program there already runs on the Mac as the
   owner. The questions and the setting still hold, because its output can come from elsewhere.

### The clipboard

5. **The setting `clipboardWrite`** is `off`, `ask` (the default), or `on`. The checks come in this
   order: at most 16 MiB of UTF-8, the setting, the daemon's answer, the question. After **Allow**,
   the app looks at the setting and asks the daemon once more, and then writes exactly the text
   that the question was about.
6. **The question names what the owner can trust**: the distribution or the shell, never the title
   that the program sets, the number of bytes, and up to 256 bytes of the text, all of them in
   sight. In a pane without room for that, it asks for a larger one.
7. **A program cannot have its own question answered.** It chooses when the question appears, so no
   key that is typed for the pane answers it, and no click counts in its first second, which begins
   anew when it was out of sight. The app counts this second in steps, because output can hold it
   until the question is drawn. The question lies over the pane, whose size stays the same, because
   a program would notice a change.
8. **One question at a time.** While the first checks of a write run, a newer write of the pane
   takes its place; from the question until the text is written, further writes are dropped.
   **Don't Allow** holds for the pane until its session ends or the setting becomes `on`.
9. **Reading the clipboard with OSC 52 stays refused.** The owner can start `pbpaste` for it.

### Links

10. **Every link asks first**, with the whole URL exactly as it will be opened, or the whole path
    of the file on the Mac, and with its host or the file's name apart, which a long text can hide
    at its end. The visible text of an OSC 8 link can say something else.
11. **`OpenTarget` decides what may be opened**, as for `xdg-open`, up to 2,048 bytes in the form in
    which it would be opened. A `file` URL that names a computer other than `localhost` is refused.
    In a Linux pane, a path is one in Linux: it must lie in what the machine shares and pass the
    full check of the file. In a local pane, any path of the Mac passes the check of its type.
12. **`~` stands for the home folder in a local pane only**, and relative paths are refused: the
    app does not know the directory that a program means. A line number at the end of a path, such
    as `/mnt/mac/main.swift:12:4`, is left out unless a file has the whole name.
13. **The checks run before the question and again after Open**, with the rules of the session in
    which the owner clicked. Those of a file never run on the main thread, because macOS can hold
    the opening of a file while it asks for access to a folder. A pane has one link in progress, for
    at most a minute at each step that macOS holds.

## Alternatives

- **The daemon writes the clipboard and opens the link.** The app would still have to ask the owner
  between the daemon's checks and its action, and it runs as the same user.
- **Refuse OSC 52, as some terminals do.** Neovim and tmux copy with it, also from another computer
  over ssh, where `pbcopy` does not exist.
- **Open `http` and `https` without a question.** A URL can carry what a program has read.

## Consequences

- The rules protect the owner from output that they did not choose. They are no boundary against
  the distribution ([docs/security.md](../security.md), "Escape sequences in the terminal app").
- A program that writes the clipboard often asks often, until the owner sets `on` or `off`.
