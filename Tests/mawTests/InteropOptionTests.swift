import ArgumentParser
import MawCore
import Testing

@testable import maw

/// `--manage <distro> --set-interop <true|false>` and `--import … --set-interop false`
/// (docs/decisions/0025-mac-commands.md, decision 13), and the same for `--set-rosetta`
/// (docs/decisions/0029-settings.md, decision 6).
@Suite struct InteropOptionTests {
    /// The message `maw` prints for `arguments`, or `nil` if they are valid.
    private func failure(_ arguments: String...) -> String? {
        do {
            _ = try Maw.parse(ArgumentNormalizer.normalize(arguments))
            return nil
        } catch {
            #expect(Maw.exitCode(for: error) == .validationFailure)
            return Maw.message(for: error)
        }
    }

    @Test func switchesInteropOffAndOn() throws {
        #expect(
            try action("--manage", "Ubuntu-24.04", "--set-interop", "false")
                == .setInterop(distro("Ubuntu-24.04"), enabled: false))
        #expect(
            try action("--set-interop", "true", "--manage", "Ubuntu-24.04")
                == .setInterop(distro("Ubuntu-24.04"), enabled: true))
        #expect(
            try action("--manage=Ubuntu-24.04", "--set-interop=false")
                == .setInterop(distro("Ubuntu-24.04"), enabled: false))
    }

    @Test func importsWithInteropOff() throws {
        #expect(
            try action("--import", "Copy", "u.tar", "--set-interop", "false")
                == .importDistro(distro("Copy"), file: "u.tar", user: nil, interop: false))
        #expect(
            try action("--import", "Copy", "u.tar")
                == .importDistro(distro("Copy"), file: "u.tar", user: nil))
        #expect(
            try action("--import", "Copy", "u.tar", "--set-interop", "true")
                == .importDistro(distro("Copy"), file: "u.tar", user: nil, interop: true))
    }

    @Test func refusesManageWithoutWhatToChange() {
        #expect(
            failure("--manage", "Ubuntu-24.04")
                == "--manage needs what to change: maw --manage <distro> --set-interop "
                + "<true|false>, or --set-rosetta <true|false>.")
    }

    @Test func switchesRosettaOffAndOn() throws {
        #expect(
            try action("--manage", "Ubuntu-24.04", "--set-rosetta", "false")
                == .setRosetta(distro("Ubuntu-24.04"), enabled: false))
        #expect(
            try action("--set-rosetta=true", "--manage=Ubuntu-24.04")
                == .setRosetta(distro("Ubuntu-24.04"), enabled: true))
        #expect(
            failure("--manage", "A", "--set-rosetta", "no")
                == "--set-rosetta takes true or false, not 'no'.")
        #expect(
            failure("--status", "--set-rosetta", "false")
                == "--set-rosetta can only be used with --manage or --import.")
    }

    @Test func importsWithRosettaOffAloneOrWithInterop() throws {
        #expect(
            try action("--import", "Copy", "u.tar", "--set-rosetta", "false")
                == .importDistro(
                    distro("Copy"), file: "u.tar", user: nil, rosetta: false))
        #expect(
            try action(
                "--import", "Copy", "u.tar", "--set-interop", "false", "--set-rosetta", "false")
                == .importDistro(
                    distro("Copy"), file: "u.tar", user: nil, interop: false, rosetta: false))
    }

    @Test func refusesBothSwitchesInOneManage() {
        #expect(
            failure("--manage", "A", "--set-interop", "true", "--set-rosetta", "false")
                == "--manage changes one setting at a time: give --set-interop or --set-rosetta, "
                + "and run it again for the other.")
    }

    @Test func refusesAnotherValue() {
        #expect(
            failure("--manage", "Ubuntu-24.04", "--set-interop", "off")
                == "--set-interop takes true or false, not 'off'.")
    }

    @Test func refusesTheSwitchWithOtherActions() {
        #expect(
            failure("--list", "--set-interop", "false")
                == "--set-interop can only be used with --manage or --import.")
        #expect(
            failure("--set-interop", "false")
                == "--set-interop can only be used with --manage or --import.")
    }

    @Test func refusesManageWithAnotherAction() {
        #expect(
            failure("--manage", "A", "--set-interop", "true", "--shutdown")
                == "--manage cannot be combined with --shutdown.")
    }
}
