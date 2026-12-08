import Foundation
import MawCore
import Testing

@testable import MawAgentKit

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

@Suite struct MawPathCommandTests {
    static let commandLine = "console=hvc0 maw.share=maw-mac maw.home=/Users/Ay%C5%9Fe%20%C3%96z"

    func run(
        _ arguments: [String], commandLine: String? = Self.commandLine,
        currentDirectory: String? = "/mnt/mac/src/app", folders: [String] = []
    ) -> MawPathCommand.Outcome {
        MawPathCommand.run(
            arguments, commandLine: { commandLine }, currentDirectory: { currentDirectory },
            sharedFolders: { folders })
    }

    /// `macShare = off`: no Mac path at all; `folders`: only paths in a shared folder, either
    /// way; `readOnly`: as `readWrite`.
    @Test func saysWhyAPathIsNotAvailableUnderEachMode() {
        let off = run(["/Users/Ayşe Öz/Projects"], commandLine: "maw.share.mode=off")
        #expect(off.status == 1)
        #expect(
            off.error
                == "mawpath: the Mac share is off in this machine (macShare = off in ~/.mawconfig"
                + " on the Mac), so Linux has no Mac paths\n")
        let folders = Self.commandLine + " maw.share.mode=folders"
        #expect(
            run(["/Users/Ayşe Öz/Projects/app"], commandLine: folders, folders: ["Projects"])
                == output("/mnt/mac/Projects/app"))
        #expect(
            run(["-m", "/mnt/mac/Projects/a/../b"], commandLine: folders, folders: ["Projects"])
                == output("/Users/Ayşe Öz/Projects/b"))
        for arguments in [
            ["/Users/Ayşe Öz/Secret/a"], ["/Users/Ayşe Öz"], ["-m", "/mnt/mac/Secret"],
        ] {
            let refused = run(arguments, commandLine: folders, folders: ["Projects"])
            #expect(refused.status == 1, "\(arguments)")
            #expect(
                refused.error
                    == "mawpath: \(arguments.last!) is not in a folder that the Mac shares;"
                    + " macShareFolders in ~/.mawconfig on the Mac names those that are\n")
        }
        #expect(
            run(
                ["/Users/Ayşe Öz/Secret"],
                commandLine: Self.commandLine + " maw.share.mode=readOnly")
                == output("/mnt/mac/Secret"))
    }

    func output(_ text: String) -> MawPathCommand.Outcome {
        .init(status: 0, output: text + "\n", error: "")
    }

    @Test func translatesMacToLinuxByDefault() {
        #expect(run(["/Users/Ayşe Öz/Projects/app"]) == output("/mnt/mac/Projects/app"))
        #expect(run(["-u", "/Users/Ayşe Öz/Projects/app"]) == output("/mnt/mac/Projects/app"))
        #expect(run(["/Users/Ayşe Öz"]) == output("/mnt/mac"))
    }

    @Test func translatesLinuxToMac() {
        #expect(run(["-m", "/mnt/mac/Projects/app"]) == output("/Users/Ayşe Öz/Projects/app"))
        #expect(run(["-m", "/mnt/mac/a/../b/"]) == output("/Users/Ayşe Öz/b"))
    }

    @Test func resolvesARelativePathAgainstTheCurrentDirectoryWithA() {
        #expect(run(["-a", "-m", "."]) == output("/Users/Ayşe Öz/src/app"))
        #expect(run(["-am", "../lib"]) == output("/Users/Ayşe Öz/src/lib"))
        #expect(run(["-a", "lib"]) == output("/mnt/mac/src/app/lib"))
        #expect(run(["-a", "-u", "./lib/"]) == output("/mnt/mac/src/app/lib"))
    }

    @Test func givesARelativeResultForARelativePathWithoutA() {
        #expect(run(["src/./app/"]) == output("src/app"))
        #expect(run(["-m", "a/../../b"]) == output("../b"))
        #expect(run(["-m", "."]) == output("."))
    }

    @Test func failsForAPathThatTheOtherSideCannotSee() {
        let outside = run(["-m", "/home/ayse"])
        #expect(outside.status == 1)
        #expect(outside.output.isEmpty)
        #expect(
            outside.error == "mawpath: /home/ayse is not under /mnt/mac, so the Mac cannot see it\n"
        )
        let mac = run(["/Volumes/USB"])
        #expect(mac.status == 1)
        #expect(mac.error.hasPrefix("mawpath: /Volumes/USB is not under the Mac's home directory"))
        #expect(run(["-a", "-m", "."], currentDirectory: "/tmp").status == 1)
        #expect(run(["/Users/Ayşe Özkan"]).status == 1)
    }

    @Test func reportsAnUnknownHomeDirectory() {
        for commandLine in [nil, "console=hvc0", "maw.home=%ZZ", "maw.home=%C5", "maw.home=rel"] {
            let outcome = run(["/Users/a"], commandLine: commandLine)
            #expect(outcome.status == 1, "\(commandLine ?? "nil")")
            #expect(outcome.error.contains("the Mac's home directory is not known"))
        }
    }

    @Test func refusesWrongArguments() {
        for arguments in [[], ["a", "b"], ["-x", "a"], ["-u", "-m", "a"], ["-w", "a"], [""]] {
            let outcome = run(arguments)
            #expect(outcome.status == 64, "\(arguments)")
            #expect(outcome.error.hasPrefix("mawpath: "))
        }
        #expect(run(["--", "-dir"]).status == 0)
    }

    @Test func describesItsFlags() {
        let help = run(["--help"])
        #expect(help.status == 0)
        for flag in ["-u ", "-m ", "-a ", "-h, --help"] {
            #expect(help.output.contains(flag))
        }
        #expect(run(["-h"]) == help)
    }
}

@Suite struct AgentCommandTests {
    @Test func recognizesMawpathByTheLastComponentOfItsName() {
        #expect(AgentCommand(argv: ["mawpath", "-m", "."]) == .mawpath(["-m", "."]))
        #expect(AgentCommand(argv: ["/usr/local/bin/mawpath"]) == .mawpath([]))
        #expect(AgentCommand(argv: ["./mawpath", "--version"]) == .mawpath(["--version"]))
    }

    /// runuser -l names the helper `-maw-agent`, as a login shell; it is never mawpath.
    @Test func neverTakesTheHelpersLoginNameForMawpath() {
        #expect(
            AgentCommand(argv: ["-maw-agent", "login-shell", "/tmp", "exact", "/bin/sh"])
                == .loginShell(["/tmp", "exact", "/bin/sh"]))
        #expect(AgentCommand(argv: ["-mawpath", "x"]) == .usage(status: 64))
        #expect(AgentCommand(argv: ["/run/maw/mawpath-old"]) == .usage(status: 64))
        #expect(AgentCommand(argv: ["mawpath/maw-agent"]) == .serve)
    }

    /// Every way that the agent's binary is started on main, each by its argv[0]: the
    /// initramfs (`Guest/initramfs/init`), the systemd units it writes, the binfmt_misc
    /// interpreter, the links under /usr/local/bin, and runuser -l's login-shell helper.
    @Test func keepsEveryWayTheAgentIsStarted() {
        // The initramfs: /sbin/maw-agent self-test, binfmt-entries, mount-mac-share, and the
        // respawn fallback of its inittab.
        #expect(AgentCommand(argv: ["/sbin/maw-agent", "self-test"]) == .selfTest)
        #expect(
            AgentCommand(argv: ["/sbin/maw-agent", "binfmt-entries", "/sysroot/run/binfmt.d"])
                == .binfmtEntries(directory: "/sysroot/run/binfmt.d", root: nil))
        #expect(
            AgentCommand(
                argv: ["/sbin/maw-agent", "binfmt-entries", "/sysroot/run/binfmt.d", "/sysroot"])
                == .binfmtEntries(directory: "/sysroot/run/binfmt.d", root: "/sysroot"))
        #expect(
            AgentCommand(argv: [
                "/sbin/maw-agent", "mount-rosetta-share", "/sysroot", "maw-rosetta",
            ])
                == .mountRosettaShare(root: "/sysroot", tag: "maw-rosetta"))
        #expect(
            AgentCommand(argv: ["/sbin/maw-agent", "mount-rosetta-share", "/sysroot"])
                == .usage(status: 64))
        // The interpreter of the entry that stands in for Rosetta's, by its link.
        #expect(AgentCommand(argv: ["/run/maw/rosetta-missing"]) == .rosettaMissing)
        #expect(AgentCommand(argv: ["/run/maw/rosetta-missing", "/tmp/x86"]) == .rosettaMissing)
        #expect(
            AgentCommand(argv: ["/sbin/maw-agent", "mount-mac-share", "/sysroot", "maw-mac"])
                == .mountMacShare(root: "/sysroot", tag: "maw-mac"))
        #expect(AgentCommand(argv: ["/sbin/maw-agent"]) == .serve)
        // The systemd units: the server and network-dns.
        #expect(AgentCommand(argv: ["/run/maw/maw-agent"]) == .serve)
        #expect(AgentCommand(argv: ["/run/maw/maw-agent", "network-dns"]) == .networkDNS)
        #expect(AgentCommand(argv: ["/run/maw/maw-agent", "--version"]) == .version)
        // The binfmt_misc interpreter and the links.
        #expect(
            AgentCommand(argv: ["/run/maw/mac-exec", "/mnt/mac/true", "true"]) == .mac(.binfmt))
        #expect(AgentCommand(argv: ["/usr/local/bin/mac", "true"]) == .mac(.launcher))
        #expect(AgentCommand(argv: ["mac", "true"]) == .mac(.launcher))
        #expect(
            AgentCommand(argv: ["/usr/local/bin/mawpath", "-m", "."]) == .mawpath(["-m", "."]))
        // runuser -l's login-shell helper.
        #expect(
            AgentCommand(argv: ["-maw-agent", "login-shell", "/tmp", "fall-back", "/bin/bash"])
                == .loginShell(["/tmp", "fall-back", "/bin/bash"]))
    }

    /// Another name, as a link that an older or a newer build made, never serves or runs a
    /// subcommand, and neither does the login name without one.
    @Test func servesOnlyUnderTheAgentsOwnName() {
        #expect(AgentCommand(argv: ["/usr/local/bin/unknown"]) == .usage(status: 64))
        #expect(AgentCommand(argv: ["unknown", "self-test"]) == .usage(status: 64))
        #expect(AgentCommand(argv: ["maw-agent-old"]) == .usage(status: 64))
        #expect(AgentCommand(argv: ["-maw-agent"]) == .usage(status: 64))
        #expect(AgentCommand(argv: ["-maw-agent", "self-test"]) == .selfTest)
        #expect(AgentCommand(argv: [""]) == .usage(status: 64))
    }

    @Test func readsTheAgentsSubcommands() {
        #expect(AgentCommand(argv: ["/run/maw/maw-agent"]) == .serve)
        #expect(AgentCommand(argv: ["maw-agent", "--version"]) == .version)
        #expect(AgentCommand(argv: ["maw-agent", "self-test"]) == .selfTest)
        #expect(
            AgentCommand(argv: ["maw-agent", "mount-mac-share", "/sysroot", "maw-mac"])
                == .mountMacShare(root: "/sysroot", tag: "maw-mac"))
        #expect(
            AgentCommand(argv: ["maw-agent", "mount-mac-share", "/sysroot"]) == .usage(status: 64))
        #expect(AgentCommand(argv: ["maw-agent", "other"]) == .usage(status: 64))
        #expect(AgentCommand(argv: []) == .usage(status: 64))
    }
}

/// The link `/usr/local/bin/mawpath`, made under a root laid out in a temporary directory.
@Suite struct MawPathLinkTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "maw-mawpath-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func path(_ relative: String) -> String {
        root.appending(path: relative).path(percentEncoded: false)
    }

    func makeBin() throws {
        try FileManager.default.createDirectory(
            atPath: path("usr/local/bin"), withIntermediateDirectories: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    @Test func createsTheLinkAndKeepsItAfterwards() throws {
        defer { cleanUp() }
        try makeBin()
        #expect(MawPathLink.install(root: root.path(percentEncoded: false)) == .created)
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: path("usr/local/bin/mawpath"))
                == "/run/maw/maw-agent")
        #expect(MawPathLink.install(root: root.path(percentEncoded: false)) == .alreadyPresent)
        #expect(MawPathLink.consoleLine(.created) == nil)
    }

    /// mac, pbcopy, pbpaste, xdg-open, and x-www-browser, as the agent links them at its start;
    /// an xdg-open that is not maw's is left as it is.
    @Test func createsEveryLinkedName() throws {
        defer { cleanUp() }
        try makeBin()
        try "#!/bin/sh\n".write(
            toFile: path("usr/local/bin/xdg-open"), atomically: false, encoding: .utf8)
        for name in AgentCommand.linkedNames {
            let outcome = MawPathLink.install(root: root.path(percentEncoded: false), name: name)
            if name == "xdg-open" {
                #expect(outcome != .created)
                #expect(
                    try String(contentsOfFile: path("usr/local/bin/xdg-open"), encoding: .utf8)
                        == "#!/bin/sh\n")
            } else {
                #expect(outcome == .created, "\(name)")
                #expect(
                    try FileManager.default.destinationOfSymbolicLink(
                        atPath: path("usr/local/bin/\(name)")) == "/run/maw/maw-agent")
            }
        }
    }

    @Test func leavesAnotherMawpathAsItIs() throws {
        defer { cleanUp() }
        try makeBin()
        try "#!/bin/sh\n".write(
            toFile: path("usr/local/bin/mawpath"), atomically: false, encoding: .utf8)
        let outcome = MawPathLink.install(root: root.path(percentEncoded: false))
        #expect(
            outcome
                == .refused(
                    "/usr/local/bin/mawpath exists and is not maw's link; it is left as it is"))
        #expect(
            try String(contentsOfFile: path("usr/local/bin/mawpath"), encoding: .utf8)
                == "#!/bin/sh\n")
        try FileManager.default.removeItem(atPath: path("usr/local/bin/mawpath"))
        try FileManager.default.createSymbolicLink(
            atPath: path("usr/local/bin/mawpath"), withDestinationPath: "/elsewhere")
        #expect(MawPathLink.install(root: root.path(percentEncoded: false)) == outcome)
    }

    @Test func refusesAMissingOrLinkedDirectory() throws {
        defer { cleanUp() }
        let rootPath = root.path(percentEncoded: false)
        try FileManager.default.createDirectory(
            atPath: path("usr/local"), withIntermediateDirectories: true)
        #expect(MawPathLink.install(root: rootPath) == .refused("/usr/local/bin does not exist"))
        try FileManager.default.createDirectory(
            atPath: path("elsewhere"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: path("usr/local/bin"), withDestinationPath: "../../elsewhere")
        #expect(
            MawPathLink.install(root: rootPath) == .refused("/usr/local/bin is a symbolic link"))
        #expect(!FileManager.default.fileExists(atPath: path("elsewhere/mawpath")))
        try FileManager.default.removeItem(atPath: path("usr"))
        try FileManager.default.createSymbolicLink(
            atPath: path("usr"), withDestinationPath: "elsewhere")
        #expect(MawPathLink.install(root: rootPath) == .refused("/usr is a symbolic link"))
        #expect(
            MawPathLink.consoleLine(.refused("/usr is a symbolic link"))
                == "maw-agent: mawpath is not on PATH: /usr is a symbolic link")
    }
}
