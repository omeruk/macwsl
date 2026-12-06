import Foundation
import MawCore
import Testing

#if canImport(CryptoKit)
    import CryptoKit
#endif

/// Rosetta's names, kernel arguments, and messages (docs/decisions/0028-rosetta.md).
@Suite struct RosettaTests {
    let name = try! DistroName("Ubuntu-24.04")

    @Test func tellsTheGuestWhetherItHasTheShare() {
        #expect(
            Rosetta.Arguments.shareAttached.commandLine(distribution: name)
                == "maw.rosetta=maw-rosetta maw.distro=Ubuntu-24.04")
        #expect(
            Rosetta.Arguments.missing(.notInstalledCommand).commandLine(distribution: name)
                == "maw.rosetta-missing=not-installed-command maw.distro=Ubuntu-24.04")
        #expect(
            Rosetta.Arguments.missing(.shareFailed).commandLine(distribution: name)
                == "maw.rosetta-missing=share-failed maw.distro=Ubuntu-24.04")
    }

    @Test func readsTheKernelCommandLine() {
        let attached = Rosetta.CommandLine(
            "console=hvc0 maw.root=/dev/vda maw.rosetta=maw-rosetta maw.distro=Ubuntu-24.04\n")
        #expect(attached.shareTag == "maw-rosetta")
        #expect(attached.missing == nil)
        #expect(attached.distribution == "Ubuntu-24.04")
        #expect(attached.stubReason == .mountFailed)

        for reason in Rosetta.MissingReason.allCases where reason != .mountFailed {
            let missing = Rosetta.CommandLine(
                "console=hvc0 maw.rosetta-missing=\(reason.rawValue) maw.distro=a")
            #expect(missing.missing == reason)
            #expect(missing.stubReason == reason)
            #expect(missing.shareTag == nil)
        }

        // An older daemon's command line says nothing about Rosetta.
        let older = Rosetta.CommandLine("console=hvc0 maw.root=/dev/vda maw.share=maw-mac")
        #expect(older.shareTag == nil && older.missing == nil && older.distribution == nil)
        #expect(older.stubReason == nil)

        // An unknown reason, and a name that maw would not give, are left out.
        let odd = Rosetta.CommandLine("maw.rosetta-missing=other maw.distro=-bad")
        #expect(odd.missing == nil)
        #expect(odd.distribution == nil)
    }

    @Test func namesTheReasonForEachAvailability() {
        #expect(
            Rosetta.MissingReason.notAvailable(.installed, translationIsPartOfMacOS: false) == nil)
        #expect(
            Rosetta.MissingReason.notAvailable(.notInstalled, translationIsPartOfMacOS: false)
                == .notInstalledCommand)
        #expect(
            Rosetta.MissingReason.notAvailable(.notInstalled, translationIsPartOfMacOS: true)
                == .notInstalled)
        #expect(
            Rosetta.MissingReason.notAvailable(.notSupported, translationIsPartOfMacOS: false)
                == .notSupported)
    }

    @Test func namesTheCauseInPlaceOfTheProgram() {
        let command = Rosetta.stubMessage(.notInstalledCommand, distribution: "Ubuntu-24.04")
        #expect(command.contains("softwareupdate --install-rosetta"))
        #expect(command.contains("administrator's password"))
        #expect(command.contains("maw --terminate Ubuntu-24.04"))
        #expect(command.contains("maw does not install it"))

        for reason in [
            Rosetta.MissingReason.notInstalled, .notSupported, .shareFailed, .mountFailed,
        ] {
            #expect(!Rosetta.stubMessage(reason, distribution: "a").contains("softwareupdate"))
        }
        // The console log by the name that the daemon gives it.
        let mount = Rosetta.stubMessage(.mountFailed, distribution: "Ubuntu-24.04")
        #expect(
            mount.contains(
                "~/Library/Logs/maw/"
                    + MawPaths.consoleLogFileName(forMachineNamed: "Ubuntu-24.04")))
        #expect(
            MawPaths.consoleLogFile(
                forMachineNamed: "Ubuntu-24.04",
                in: URL(filePath: "/logs", directoryHint: .isDirectory)
            ).path(percentEncoded: false) == "/logs/Ubuntu-24.04.log")
        #expect(Rosetta.stubMessage(.shareFailed, distribution: "a").contains("mawd.log"))
        #expect(Rosetta.stubMessage(nil, distribution: nil).hasPrefix("maw: "))
        for reason in Rosetta.MissingReason.allCases {
            #expect(!Rosetta.stubMessage(reason, distribution: "a").contains("\n"))
        }
    }

    @Test func showsOneStatusLine() {
        #expect(
            Rosetta.statusLine(
                availability: .installed, translationIsPartOfMacOS: true, shareFailures: [])
                == "Rosetta: installed.")
        let failed = Rosetta.statusLine(
            availability: .installed, translationIsPartOfMacOS: true, shareFailures: ["a", "b"])
        #expect(failed.contains("could not be given to a, b"))
        // The install command only on macOS 14 to 26.
        let older = Rosetta.statusLine(
            availability: .notInstalled, translationIsPartOfMacOS: false, shareFailures: [])
        #expect(older.contains("softwareupdate --install-rosetta"))
        let newer = Rosetta.statusLine(
            availability: .notInstalled, translationIsPartOfMacOS: true, shareFailures: [])
        #expect(!newer.contains("softwareupdate"))
        #expect(
            Rosetta.statusLine(
                availability: .notSupported, translationIsPartOfMacOS: false, shareFailures: []
            )
            .contains("not supported"))
        // No line offers to install Rosetta.
        for availability in [Rosetta.Availability.installed, .notInstalled, .notSupported] {
            for partOfMacOS in [false, true] {
                let line = Rosetta.statusLine(
                    availability: availability, translationIsPartOfMacOS: partOfMacOS,
                    shareFailures: [])
                #expect(!line.contains("?"))
                #expect(!line.contains("--agree-to-license"))
            }
        }
    }
}

/// Rosetta's `binfmt_misc` entry and the one that stands in for it.
@Suite struct RosettaEntryTests {
    /// The bytes of a `--magic` or `--mask` argument as Apple's page writes it: `\xHH` escapes
    /// and literal characters.
    static func bytes(_ text: String) -> [UInt8] {
        var result: [UInt8] = []
        var characters = Array(text.utf8)[...]
        while let first = characters.first {
            if first == UInt8(ascii: "\\"), characters.dropFirst().first == UInt8(ascii: "x") {
                let hex = String(decoding: characters.dropFirst(2).prefix(2), as: UTF8.self)
                result.append(UInt8(hex, radix: 16)!)
                characters = characters.dropFirst(4)
            } else {
                result.append(first)
                characters = characters.dropFirst()
            }
        }
        return result
    }

    /// From "Running Intel binaries in Linux VMs".
    static let appleMagic =
        #"\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00"#
    static let appleMask =
        #"\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff"#

    static func elf(class: UInt8 = 2, data: UInt8 = 1, type: UInt8 = 2, machine: UInt8 = 0x3e)
        -> [UInt8]
    {
        [0x7f, 0x45, 0x4c, 0x46, `class`, data, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, type, 0, machine, 0]
            + [UInt8](repeating: 0, count: 44)
    }

    @Test func usesApplesMagicAndMaskWithoutC() {
        for entry in [BinfmtEntry.rosetta, .rosettaMissing] {
            #expect(entry.magic == Self.bytes(Self.appleMagic))
            #expect(entry.mask == Self.bytes(Self.appleMask))
            #expect(entry.flags == "PF")
            #expect(entry.name == "maw-rosetta")
        }
        #expect(BinfmtEntry.rosetta.interpreter == "/run/maw/rosetta/rosetta")
        #expect(BinfmtEntry.rosettaMissing.interpreter == "/run/maw/rosetta-missing")
        #expect(
            BinfmtEntry.rosetta.registration
                == #":maw-rosetta:M::\x7f\x45\x4c\x46\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/run/maw/rosetta/rosetta:PF"#
        )
        #expect(
            BinfmtEntry.rosettaFileContents(.rosetta)
                == "# Written by maw at every boot. docs/distributions.md\n"
                + BinfmtEntry.rosetta.registration + "\n")
    }

    /// No entry of maw's sets C (docs/decisions/0028-rosetta.md, decision 4).
    @Test func noEntrySetsC() {
        for entry in BinfmtEntry.entries + [.rosetta, .rosettaMissing] {
            #expect(!entry.flags.contains("C"), "\(entry.name)")
            #expect(!entry.flags.contains("O"), "\(entry.name)")
        }
    }

    /// The Mach-O entries' names begin with `maw-`, Rosetta's is `maw-rosetta`, and the names
    /// that one boot writes are unique.
    @Test func namesItsEntries() {
        for entry in BinfmtEntry.entries {
            #expect(entry.name.hasPrefix("maw-"))
        }
        for rosetta in [BinfmtEntry.rosetta, .rosettaMissing] {
            let names = (BinfmtEntry.entries + [rosetta]).map(\.name)
            #expect(Set(names).count == names.count)
        }
        #expect(BinfmtEntry.rosettaFileName == "maw-rosetta.conf")
        #expect(BinfmtEntry.fileName < BinfmtEntry.rosettaFileName)
    }

    @Test func matchesX86ELFFilesOnly() {
        for entry in [BinfmtEntry.rosetta, .rosettaMissing] {
            #expect(entry.matches(header: Self.elf(type: 2)))
            #expect(entry.matches(header: Self.elf(type: 3)))
            #expect(!entry.matches(header: Self.elf(machine: 0xb7)))
            #expect(!entry.matches(header: Self.elf(class: 1)))
            #expect(!entry.matches(header: Self.elf(data: 2)))
            #expect(!entry.matches(header: Self.elf(type: 1)))
            #expect(!entry.matches(header: Array("#!/bin/sh\necho hi\n".utf8) + [0, 0, 0]))
            #expect(
                !entry.matches(
                    header: [0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 52] + .init(repeating: 0, count: 20)))
            for macho: [UInt8] in [
                [0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01],
                [0xcf, 0xfa, 0xed, 0xfe, 0x07, 0x00, 0x00, 0x01],
                [0xce, 0xfa, 0xed, 0xfe, 0x07, 0x00, 0x00, 0x00],
                [0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x02],
                [0xca, 0xfe, 0xba, 0xbf, 0x00, 0x00, 0x00, 0x02],
            ] {
                #expect(!entry.matches(header: macho + .init(repeating: 0, count: 24)))
            }
        }
        // The Mach-O entries match no ELF header, an x86_64 one included.
        for entry in BinfmtEntry.entries {
            for header in [Self.elf(), Self.elf(type: 3), Self.elf(machine: 0xb7)] {
                #expect(!entry.matches(header: header))
            }
        }
    }

    /// What `maw-rosetta.conf` holds for each command line (docs/decisions/0028-rosetta.md,
    /// decisions 4 and 5, and "Compatibility").
    @Test func writesTheEntryForWhatTheCommandLineSays() {
        let attached = "console=hvc0 maw.rosetta=maw-rosetta maw.distro=a"
        #expect(
            BinfmtEntry.rosettaEntry(commandLine: attached, interpreterMounted: true) == .rosetta)
        #expect(
            BinfmtEntry.rosettaEntry(commandLine: attached, interpreterMounted: false)
                == .rosettaMissing)
        for reason in ["not-installed-command", "not-installed", "not-supported", "share-failed"] {
            let missing = "console=hvc0 maw.rosetta-missing=\(reason) maw.distro=a"
            #expect(
                BinfmtEntry.rosettaEntry(commandLine: missing, interpreterMounted: false)
                    == .rosettaMissing)
        }
        // An older daemon, or mawd serve --without-rosetta: no Rosetta file.
        let older = "console=hvc0 maw.root=/dev/vda maw.share=maw-mac"
        #expect(BinfmtEntry.rosettaEntry(commandLine: older, interpreterMounted: false) == nil)
        #expect(BinfmtEntry.rosettaEntry(commandLine: "", interpreterMounted: true) == nil)
        // A tag that is not Rosetta's never makes Rosetta's entry.
        #expect(
            BinfmtEntry.rosettaEntry(commandLine: "maw.rosetta=other", interpreterMounted: true)
                == .rosettaMissing)
    }
}

#if canImport(CryptoKit)
    /// The hand-written fixtures of `Tests/Fixtures/rosetta` (prompts/10-rosetta.md, "The
    /// fixture").
    @Suite struct RosettaFixtureTests {
        static let directory = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../Fixtures/rosetta", directoryHint: .isDirectory)
            .standardizedFileURL
        static let sums = [
            "x86_64-fixture": "8f57b37c6138ce9c02c4af399dde97b09a3ceb990a1ce1e32ccea3327d11041c",
            "x86_64-variant": "37ec96e645be5daaf54257dd002e900e74950442824bfb5e26fff33824a5e0d2",
            "arm64-counterpart": "ca387c39460e1b545bbeb06591b00cea8dc7e90f3e7b6bceb52952396bb835ad",
            "x86_64-arguments": "7a191dee384d36500108d2a2b883d2222206e89fbc4f1ac364112b559f88a90e",
        ]

        static func bytes(_ name: String) throws -> [UInt8] {
            [UInt8](try Data(contentsOf: directory.appending(path: name)))
        }

        @Test(arguments: sums.keys.sorted())
        func hasItsSHA256(_ name: String) throws {
            let digest = SHA256.hash(data: try Self.bytes(name)).map { String(format: "%02x", $0) }
                .joined()
            #expect(digest == Self.sums[name])
            let listed = try String(
                contentsOf: Self.directory.appending(path: "SHA256SUMS"), encoding: .utf8)
            #expect(listed.contains("\(digest)  \(name)"))
        }

        @Test func matchesRosettasEntryOnlyWhenX86() throws {
            for name in ["x86_64-fixture", "x86_64-variant", "x86_64-arguments"] {
                let header = try Self.bytes(name)
                #expect(BinfmtEntry.rosetta.matches(header: header))
                for entry in BinfmtEntry.entries {
                    #expect(!entry.matches(header: header))
                }
            }
            let arm64 = try Self.bytes("arm64-counterpart")
            for entry in BinfmtEntry.entries + [.rosetta] {
                #expect(!entry.matches(header: arm64))
            }
        }
    }
#endif
