# 0033: What a program in a pane may do to the Mac

- Status: Accepted
- Date: 2026-12-26

## Context

A program in a pane of the terminal app reaches the Mac through its output alone. OSC 52 writes
the clipboard, and a link, one of OSC 8 or a URL or a path that SwiftTerm finds in the text, opens
at a click. The app carried out both without a limit: it did not look at the distribution's
interop switch or at the screen lock, asked nothing, and opened every scheme and every file
(findings G-03 and G-04 of `prompts/quality-program.md`). For `pbcopy` and `xdg-open`, the daemon
has refused what is dangerous since [0026](0026-clipboard-and-open.md).

Output is not a decision of the owner. A file that they show with `cat`, a log, or a program on
another computer that they reach with ssh can hold any sequence, and chooses when it arrives.

## Decision

### Which rules hold

1. **In a Linux pane, the daemon answers whether the distribution may use the Mac now.** The new
   request `macAccess` (interface version 18) makes the checks of a clipboard or open request in
   their order: the interop switch, then the screen lock and the console. Its answer is the
   refusal, or what the machine shares, as it started. The app applies the rules on the text, the
   URL, and the file itself, with the code that the daemon uses ([0032](0032-mac-file-checks.md)).
   The request starts no machine and does not keep one running.
2. **No answer is a refusal**, also when none comes within 5 seconds. Without that limit, a daemon
   that hangs would hold up the pane's next write for good.
3. **The session decides which pane it is, not the profile.** A Linux tab can fall back to the
   local shell, and the default distribution can change while a tab is open. A Linux session that
   has not opened its distribution yet is refused, and never counts as local.
4. **In a local pane, the daemon is not asked.** A program there already runs on the Mac as the
   owner. The questions and the setting still hold, because its output can come from elsewhere.

### The clipboard

5. **The setting `clipboardWrite`** has the values `off`, `ask`, and `on`; without it, the app
   asks. The checks come in this order: at most 16 MiB of UTF-8, the setting, the daemon's answer,
   the question. After **Allow**, the app looks at the setting and asks the daemon once more, and
   then writes exactly the text that the question was about.
6. **The question names what the owner can trust**: the distribution or the shell, never the title
   that the program sets, the number of bytes, and up to 256 bytes of the text. An empty text
   clears the clipboard, and the question says so.
7. **A program cannot have its own question answered.** It chooses when the question appears, so
   no key that is typed for the pane answers it. Its buttons, and a click on its text, do nothing
   until it has been visible for one second. For a tab in the background, that second begins when
   the tab comes to the front. The question lies over the pane, whose size stays the same, because
   a program would notice a change.
8. **One question at a time.** While the first checks of a write run, a newer write of the pane
   takes its place. While the question is open, and after **Allow** until the text is written,
   further writes are dropped. **Don't Allow** holds for the pane until its session ends or the
   setting becomes `on`. When the session ends, the question goes and nothing is written.
9. **Reading the clipboard with OSC 52 stays refused.** `pbpaste` gives it to a program that the
   owner starts for it.

### Links

10. **Every link asks first**, with the whole URL exactly as it will be opened, or the whole path
    of the file on the Mac. The visible text of an OSC 8 link can say something else.
11. **`OpenTarget` decides what may be opened**, as for `xdg-open`: `http`, `https`, `mailto`, and
    `file` URLs, and paths, of at most 2,048 bytes in the form in which they would be opened. In a
    Linux pane, the daemon's answer counts for every link, and a path is one in Linux: it must lie
    in what the machine shares and pass the full check of the file. In a local pane, the file may
    lie anywhere on the Mac, and its type is checked in the same way.
12. **`~` stands for the home folder in a local pane only**, and relative paths are refused: the
    app does not know the directory that a program means. A path that ends in a line number, such
    as `main.swift:12:4`, opens the file without it, unless a file has the whole name.
13. **The checks run before the question and again after Open**, with the rules of the session in
    which the owner clicked, and those of a file never on the main thread: macOS can hold the
    opening of a file while it asks for access to a folder. A pane has one link in progress; a
    further click does nothing meanwhile.

### What the owner sees

14. **The pane's top border says for a short time** why a write or a link was refused, or how many
    bytes were copied. Whatever the border or a question shows from a program passes
    `DisplayableText`.

## Alternatives

- **The daemon writes the clipboard and opens the link for the app.** It would need the text and
  the URL in a request of its own, and the app would still have to ask the owner, between the
  daemon's checks and its action. The app runs as the same user and can do both itself.
- **Refuse OSC 52, as some terminals do.** Neovim and tmux copy with it, also from another computer
  over ssh, where `pbcopy` does not exist.
- **Open `http` and `https` without a question.** The visible text of a link can name another
  address than its URL, and a URL can carry what a program has read.

## Consequences

- The app needs a daemon of interface version 18, as `maw` does.
- The rules protect the owner from output that they did not choose. They are no boundary against
  the distribution: root and the default user may run any Mac program
  ([0025](0025-mac-commands.md)), and a distribution that can write the home folder can change
  `clipboardWrite` in the app's `settings.json`, as any other setting.
- A program that writes the clipboard often asks often, until the owner sets `on` or `off`.
