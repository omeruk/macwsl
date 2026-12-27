# 0008: The terminal app's code is a separate Swift package under App/

- Status: Accepted
- Date: 2026-10-21

## Context

The terminal app's logic and views, `MawTerminalKit`, depend on SwiftTerm (approved in
`CLAUDE.md`). Two facts about SwiftTerm 1.20.0 shape where that code can live:

- **It compiles a Metal shader.** Building it requires Xcode's Metal Toolchain, which Xcode 27.1
  installs as a separate download. Without it, the build stops with
  `cannot execute tool 'metal' due to missing Metal Toolchain`.
- **Its manifest is evaluated wherever the package is resolved.** A dependency of the root
  package is fetched and its manifest evaluated even on platforms where no target uses it.

The root `Package.swift` is also built on Linux, by the Guest workflow, with the Swift Static
Linux SDK, to produce `macwsl-agent`. `Package.swift` and `Package.resolved` are among that
workflow's path filters.

The options considered:

1. **A target of the root package.** Every root build, on every developer machine and in the
   main CI job, would need the Metal Toolchain, including builds that never touch the app.
   The Guest workflow would fetch SwiftTerm and evaluate its manifest on every agent build,
   and every SwiftTerm update would change `Package.resolved` and rerun the full guest
   pipeline. A target dependency condition such as `.when(platforms: [.macOS])` does not
   prevent the package from being resolved.
2. **A separate package at `App/MawTerminalKit/`.** The root package, its resolved file, and
   the guest build are unaffected. The app's tests run with
   `swift test --package-path App/MawTerminalKit`, which the CI app job does.

## Decision

Option 2. `App/MawTerminalKit/Package.swift` defines the `MawTerminalKit` library and the
`MawTerminalKitTests` test target. It pins SwiftTerm exactly, at first to `1.20.0`; "Amendment of
2026-12-26" says to what now. The 1.99.x line is a preview of SwiftTerm 2.0, with API changes.

- **Dependencies point from the app to the root package, never back.** The root package never
  depends on anything under `App/`. Since phase 11b, `MawTerminalKit` depends on the root
  package for its Linux sessions; see "Amendment: the dependency on the root package".
- **The package follows the root package's conventions:** Swift 6 language mode, macOS 14,
  swift-testing, `swift format` with the repository's `.swift-format`, and `os.Logger`.
- **It is macOS only.** Unlike the root package's macOS modules, its sources are not wrapped
  in `#if os(macOS)`, because no Linux build ever includes it.

## Consequences

- Building or testing the app requires the Metal Toolchain
  (`xcodebuild -downloadComponent MetalToolchain`). The root package does not.
- The CI app job installs the Metal Toolchain, and the main job does not.
- `swift test` at the repository root does not run the app's tests. The README and the CI
  configuration name both commands.

## Amendment: the dependency on the root package (phase 11b)

- Date: 2026-11-09

`App/MawTerminalKit/Package.swift` declares `.package(name: "maw", path: "../..")`, and the
`MawTerminalKit` target uses the root package's library products `MawClient`, `MawXPC`,
`MawCore`, and `MawProtocol`, which phase 11b exported for it, and since phase 12b `CMawSystem`,
whose `maw_open_ptmx` opens the pseudo-terminal of a local shell as it does for the daemon's
programs, with another try when macOS refuses one that met another opening. The app links no
other root module.

- **The name.** SwiftPM derives a path dependency's identity from the directory's name, not from
  the manifest's `name`. With `.package(path: "../..")`, the products would have to be named with
  `package: "macwsl"`, and a clone into a directory of another name fails with `unknown package
  'macwsl'`, which was measured. The `name:` form refers to the root package as `maw` wherever
  it is cloned; a copy in a directory named `other-name` builds.
- **Resolution.** `App/MawTerminalKit/Package.resolved` also pins swift-argument-parser and
  swift-log, the root package's dependencies, at the root's versions. The app resolves them but
  does not link them.
- **Unchanged:** the root package, its resolved file, and the guest agent's Linux build do not
  resolve SwiftTerm and do not need the Metal Toolchain. Building or testing `MawTerminalKit`
  now also builds the root package's client modules, in both `swift build` and `xcodebuild`.

## Amendment of 2026-12-26: SwiftTerm from a fork that holds the work of two releases

The app builds SwiftTerm from the branch `maw-1.x` of `https://github.com/omeruk/SwiftTerm`, a fork
in the owner's account, at the commit whose full ID `App/MawTerminalKit/Package.swift` names. No
other dependency changes, and the root package does not either.

**Why no release is enough.** With 1.20.0, a program in a pane can name a file or a shared memory
object of the Mac as a picture (Kitty's graphics protocol, `t=f`, `t=t`, `t=s`). SwiftTerm reads it,
removes a temporary one, and its answer says whether the file exists. Any format that macOS knows,
such as PDF, reaches a decoder inside the app, and six sequences end the app, hang it, or read
outside a line's memory. 1.21.0 closes all of this but one sequence, which the next commit on its
branch closes, and was made from a state shortly before 1.20.0. It lacks whole lines while a
selection that began with a triple click grows, mode 1007, with which a program keeps the wheel from
sending arrow keys, and the recovery of the Metal renderer.

**What the app uses.**

| Commit | What it is |
|---|---|
| `c8e89376c8673f73e6715d90f9606753f9584e3f`, tree `4dc3470d27810100f8637f3174578b71de44b588` | The merge of v1.20.0 (`5d14406844143538cd8f8851d2d8a67c1fe443e5`) into the head of v1.x (`1eadf7df4d22ca8dbad0bf424af6c11d6a2f5659`), which is 1.21.0 and one later correction. It has no conflict, and every line is SwiftTerm's own. |
| `874f81cc33ec77aa9ace391421efec9ba956494e` | maw's only commit of its own, on top of the merge. It changes how a picture is built on the Mac, in `Sources/SwiftTerm/Apple/AppleTerminalView.swift`. |

**What maw's commit corrects.** Since 1.21.0, a picture is decoded into a second bitmap before its
lines are cut from it. On the Mac, this lost four things that 1.20.0 had:

- **Size:** a PNG in Kitty's way without a size was twice as wide and high on a Retina display.
- **Colors:** every color that sRGB lacks became paler, such as in the photo of a phone, in the
  screenshot of a wide display, or in a picture for a printer. The bright parts of a photo lost
  what its gain map holds, the second picture that a phone saves with it. A gain map that goes
  beyond the limits for a picture is not used.
- **Speed:** a photo was decoded in full, however small it was shown. 1.20.0 in turn decodes a HEIC
  file, an animated PNG, or a damaged file again for each line, so a small file could hang the app.
  A picture is now decoded once at most, and its lines come from that copy or from one drawing of
  it, which looks as AppKit's lines did. Only the lines of a small picture of up to eight lines are
  still drawn from the file.
- **Length:** a picture in iTerm2's way or a sixel picture was shrunk until it was 4,096 points
  high, so that nobody could read the screenshot of a long web page. It now shrinks only as far as
  its width, its lines, or its pixels on the screen go beyond the limits below.

Both releases also keep what they make for a picture until the end of a chunk of output, 1.21.0 for
raw pixels only. Many short commands that place one picture could so fill the memory. maw's commit
releases it before the next picture comes. The decoded copy of a large picture lies in memory that
goes back to macOS at once.

Both releases add an empty bitmap to the image of each line, which AppKit has to enlarge on a Retina
display. It took most of the time in which a large picture is shown. maw's commit leaves it out.

**The options.** `TerminalOptions.pane` raises five of SwiftTerm's limits, so that the screenshots
of large displays, the photos of current phones, and long web pages are shown as with 1.20.0.
`localMediaPolicy` stays empty.

**The way back.** The app goes back to SwiftTerm itself as soon as a 1.x version holds the work of
both releases and what maw's commit corrects; `SwiftTermPolicyTests` says whether it does. The fork
must stay as long as a version of maw is built from it.

**The scrollback.** The app keeps SwiftTerm's 500 lines of scrollback. 0 lines need a new check of
SwiftTerm first.

**The Mac's files.** The app links `MawMacFiles` too ([0032](0032-mac-file-checks.md)), so that a
link in a pane passes the check of `xdg-open` ([0033](0033-terminal-escape-policy.md)).
