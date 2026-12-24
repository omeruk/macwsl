import MawCore
import Testing

@Suite struct GuestPathTranslationTests {
    let paths = MacPath(home: "/Users/alice")!

    @Test func translatesTheShareAndPathsUnderIt() {
        #expect(paths.macPath(forGuestPath: "/mnt/mac") == "/Users/alice")
        #expect(paths.macPath(forGuestPath: "/mnt/mac/Projects/app") == "/Users/alice/Projects/app")
    }

    @Test func refusesPathsOutsideTheShare() {
        #expect(paths.macPath(forGuestPath: "/tmp") == nil)
        #expect(paths.macPath(forGuestPath: "/mnt") == nil)
        #expect(paths.macPath(forGuestPath: "/mnt/macintosh") == nil)
        #expect(paths.macPath(forGuestPath: "/") == nil)
        #expect(paths.macPath(forGuestPath: "mnt/mac") == nil)
        #expect(paths.macPath(forGuestPath: "") == nil)
    }

    @Test func refusesWhatWouldNeedResolving() {
        #expect(paths.macPath(forGuestPath: "/mnt/mac/..") == nil)
        #expect(paths.macPath(forGuestPath: "/mnt/mac/a/../../etc") == nil)
        #expect(paths.macPath(forGuestPath: "/mnt/mac/./a") == nil)
        #expect(paths.macPath(forGuestPath: "/mnt//mac/a") == nil)
        #expect(paths.macPath(forGuestPath: "/mnt/mac/a//b") == nil)
        #expect(paths.macPath(forGuestPath: "/mnt/mac/a/") == nil)
        #expect(paths.macPath(forGuestPath: "/mnt/mac/a\u{0}b") == nil)
    }

    /// A slash and a combining mark after it are one character in Swift, but still two bytes, and
    /// the slash still ends a name for the Mac's kernel.
    @Test func endsANameAtASlashThatACombiningMarkFollows() {
        for path in ["../\u{301}b", "a/../\u{301}b", "./\u{301}b", "a//\u{301}b", "/\u{301}b"] {
            #expect(paths.macPath(forGuestPath: "/mnt/mac/" + path) == nil, "\(path)")
        }
        #expect(paths.macPath(forGuestPath: "/mnt/mac\u{301}/b") == nil)
        for path in ["\u{301}b", "a/\u{301}b"] {
            #expect(
                paths.macPath(forGuestPath: "/mnt/mac/" + path).map { Array($0.utf8) }
                    == Array("/Users/alice/\(path)".utf8), "\(path)")
        }
    }

    @Test func keepsTheBytesOfNamesInEitherNormalizationForm() {
        let composed = "/mnt/mac/caf\u{e9}"
        let decomposed = "/mnt/mac/cafe\u{301}"
        #expect(
            Array(paths.macPath(forGuestPath: composed)!.utf8)
                == Array("/Users/alice/caf\u{e9}".utf8))
        #expect(
            Array(paths.macPath(forGuestPath: decomposed)!.utf8)
                == Array("/Users/alice/cafe\u{301}".utf8))
        #expect(paths.macPath(forGuestPath: "/mnt/mac/a b/ğüş") == "/Users/alice/a b/ğüş")
    }
}

@Suite struct MacEnvironmentTests {
    let daemon = [
        "HOME": "/Users/alice", "USER": "alice", "LOGNAME": "alice", "SHELL": "/bin/zsh",
        "TMPDIR": "/var/folders/x/T/", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "SSH_AUTH_SOCK": "/private/tmp/launch/Listeners", "XPC_SERVICE_NAME": "dev.maw.mawd",
        "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0",
    ]

    @Test func buildsTheFixedSetWithTheFallbackLanguage() {
        let environment = MacEnvironment.build(daemon: daemon, variables: [:], terminalType: nil)
        #expect(
            environment == [
                "HOME=/Users/alice", "USER=alice", "LOGNAME=alice", "SHELL=/bin/zsh",
                "TMPDIR=/var/folders/x/T/", "LANG=en_US.UTF-8", "PATH=\(MacEnvironment.path)",
            ])
    }

    @Test func takesTheDaemonsLanguageWhenItHasOne() {
        var withLanguage = daemon
        withLanguage["LANG"] = "tr_TR.UTF-8"
        let environment = MacEnvironment.build(
            daemon: withLanguage, variables: [:], terminalType: nil)
        #expect(environment.contains("LANG=tr_TR.UTF-8"))
        #expect(!environment.contains("LANG=en_US.UTF-8"))
    }

    @Test func neverPassesTheDaemonsOtherVariables() {
        let environment = MacEnvironment.build(
            daemon: daemon, variables: ["FOO": "bar"], terminalType: "xterm-256color")
        for name in ["SSH_AUTH_SOCK", "XPC_SERVICE_NAME", "__CF_USER_TEXT_ENCODING"] {
            #expect(!environment.contains { $0.hasPrefix(name + "=") })
        }
        #expect(environment.filter { $0.hasPrefix("PATH=") } == ["PATH=\(MacEnvironment.path)"])
        #expect(environment.contains("TERM=xterm-256color"))
        #expect(environment.last == "FOO=bar")
    }

    @Test func addsTermOnlyWithATerminal() {
        let environment = MacEnvironment.build(daemon: daemon, variables: [:], terminalType: nil)
        #expect(!environment.contains { $0.hasPrefix("TERM=") })
    }

    @Test func passesTheVariablesThatMawenvNames() throws {
        let guest = ["FOO": "one two", "BAR": "/mnt/mac/x", "UNSET_ELSEWHERE": "z"]
        let requested = try MacEnvironment.requested(mawenv: "FOO:BAR:MISSING", guest: guest)
        #expect(requested.variables == ["FOO": "one two", "BAR": "/mnt/mac/x"])
        #expect(requested.ignored.isEmpty)
    }

    @Test func ignoresNamesOfTheFixedSet() throws {
        let guest = ["PATH": "/evil", "HOME": "/root", "TERM": "vt100", "LANG": "C", "A": "1"]
        let requested = try MacEnvironment.requested(
            mawenv: "PATH:HOME:TERM:LANG:A:PATH", guest: guest)
        #expect(requested.variables == ["A": "1"])
        #expect(requested.ignored == ["PATH", "HOME", "TERM", "LANG"])
        let environment = MacEnvironment.build(
            daemon: daemon, variables: ["PATH": "/evil", "A": "1"], terminalType: nil)
        #expect(!environment.contains("PATH=/evil"))
    }

    @Test func refusesWhatIsBeyondTheLimits() {
        let many = (0...MacEnvironment.maximumNames).map { "V\($0)" }.joined(separator: ":")
        #expect(throws: MacEnvironment.Refusal.tooManyNames(MacEnvironment.maximumNames + 1)) {
            try MacEnvironment.requested(mawenv: many, guest: [:])
        }
        let large = String(repeating: "x", count: MacEnvironment.maximumValueBytes + 1)
        #expect(throws: MacEnvironment.Refusal.valuesTooLarge(MacEnvironment.maximumValueBytes + 1))
        {
            try MacEnvironment.requested(mawenv: "BIG", guest: ["BIG": large])
        }
        #expect(throws: MacEnvironment.Refusal.invalidName("WORK/p")) {
            try MacEnvironment.requested(mawenv: "WORK/p", guest: ["WORK": "/x"])
        }
        #expect(throws: MacEnvironment.Refusal.invalidName("1A")) {
            try MacEnvironment.requested(mawenv: "1A", guest: [:])
        }
    }

    @Test func acceptsExactlyTheLimits() throws {
        let names = (0..<MacEnvironment.maximumNames).map { "V\($0)" }
        let guest = Dictionary(uniqueKeysWithValues: names.map { ($0, "v") })
        let requested = try MacEnvironment.requested(
            mawenv: names.joined(separator: ":"), guest: guest)
        #expect(requested.variables.count == MacEnvironment.maximumNames)
        try MacEnvironment.validate(requested.variables)
    }

    @Test func validatesVariablesFromTheGuest() {
        #expect(throws: MacEnvironment.Refusal.invalidName("PATH")) {
            try MacEnvironment.validate(["PATH": "/x"])
        }
        #expect(throws: MacEnvironment.Refusal.invalidName("A")) {
            try MacEnvironment.validate(["A": "a\u{0}b"])
        }
    }

    @Test func checksTerminalTypes() {
        #expect(MacEnvironment.isTerminalType("xterm-256color"))
        #expect(MacEnvironment.isTerminalType("screen.xterm+new_1"))
        #expect(!MacEnvironment.isTerminalType(""))
        #expect(!MacEnvironment.isTerminalType("xterm\u{1b}[0m"))
        #expect(!MacEnvironment.isTerminalType("a b"))
        #expect(!MacEnvironment.isTerminalType(String(repeating: "x", count: 65)))
    }
}

@Suite struct BinfmtEntryTests {
    @Test func registersBothEntriesByteForByte() {
        #expect(
            BinfmtEntry.machOArm64.registration
                == #":maw-macho-arm64:M::\xcf\xfa\xed\xfe\x0c\x00\x00\x01::/run/maw/mac-exec:PF"#)
        #expect(
            BinfmtEntry.machOUniversal.registration
                == #":maw-macho-universal:M::\xca\xfe\xba\xbe\x00\x00\x00\x00:\xff\xff\xff\xff\xff\xff\xff\xe0:/run/maw/mac-exec:PF"#
        )
        #expect(
            BinfmtEntry.fileContents
                == "# Written by maw at every boot. docs/distributions.md\n"
                + BinfmtEntry.machOArm64.registration + "\n"
                + BinfmtEntry.machOUniversal.registration + "\n")
    }

    @Test func neverUsesTheCredentialsFlagAndNamesEveryEntryForMaw() {
        for entry in BinfmtEntry.entries {
            #expect(!entry.flags.contains("C"))
            #expect(entry.name.hasPrefix("maw-"))
            #expect(entry.interpreter == "/run/maw/mac-exec")
        }
    }

    @Test func matchesThinAndUniversalArm64Headers() {
        let thin: [UInt8] = [0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01, 0, 0, 0, 0]
        #expect(BinfmtEntry.machOArm64.matches(header: thin))
        #expect(!BinfmtEntry.machOUniversal.matches(header: thin))
        for count: UInt8 in [1, 2, 3, 31] {
            let universal: [UInt8] = [0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, count]
            #expect(BinfmtEntry.machOUniversal.matches(header: universal))
            #expect(!BinfmtEntry.machOArm64.matches(header: universal))
        }
    }

    @Test func neverMatchesAnELFFileAJavaClassOrAThinX8664File() {
        let elfArm64: [UInt8] = [
            0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x00,
            0xb7, 0x00,
        ]
        let elfX8664: [UInt8] = [
            0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x00,
            0x3e, 0x00,
        ]
        let thinX8664: [UInt8] = [0xcf, 0xfa, 0xed, 0xfe, 0x07, 0x00, 0x00, 0x01]
        var headers = [elfArm64, elfX8664, thinX8664]
        for version: UInt8 in 45...70 {
            headers.append([0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, version])
        }
        for header in headers {
            for entry in BinfmtEntry.entries {
                #expect(!entry.matches(header: header), "\(entry.name) matched \(header)")
            }
        }
    }

    @Test func needsTheWholeMagic() {
        #expect(!BinfmtEntry.machOArm64.matches(header: [0xcf, 0xfa, 0xed]))
    }
}
