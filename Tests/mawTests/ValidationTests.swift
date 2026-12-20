import ArgumentParser
import Testing

@testable import maw

@Suite struct ValidationTests {
    /// The message `maw` prints for `arguments`, or `nil` if they are valid.
    private func failure(_ arguments: String...) -> String? {
        failure(arguments)
    }

    private func failure(_ arguments: [String]) -> String? {
        do {
            _ = try Maw.parse(ArgumentNormalizer.normalize(arguments))
            return nil
        } catch {
            #expect(Maw.exitCode(for: error) == .validationFailure)
            return Maw.message(for: error)
        }
    }

    // MARK: Conflicting actions

    @Test func rejectsShutdownWithADistribution() {
        #expect(
            failure("--shutdown", "-d", "Ubuntu")
                == "--shutdown cannot be combined with --distribution (-d).")
    }

    @Test func rejectsTwoActions() {
        #expect(failure("--status", "--version") == "--status cannot be combined with --version.")
        #expect(
            failure("-s", "Ubuntu", "-t", "Debian")
                == "--set-default (-s) cannot be combined with --terminate (-t).")
        #expect(failure("--install", "-l") == "--install cannot be combined with --list (-l).")
    }

    @Test func rejectsDashVBeforeList() {
        #expect(failure("-v", "-l") == "--list (-l) cannot be combined with --version.")
    }

    @Test func rejectsAnActionWithACommand() {
        #expect(
            failure("--shutdown", "--", "ls") == "--shutdown cannot be combined with a command.")
        #expect(failure("--status", "-e", "ls") == "--status cannot be combined with --exec (-e).")
    }

    // MARK: Session options

    @Test func rejectsUserAndDirectoryOutsideASession() {
        #expect(failure("-l", "-u", "root") == "--list (-l) cannot be combined with --user (-u).")
        #expect(failure("--install", "--cd", "/") == "--install cannot be combined with --cd.")
        #expect(failure("-l", "--name", "Work") == "--name can only be used with --install.")
        #expect(failure("--name", "Work") == "--name can only be used with --install.")
        #expect(
            failure("-t", "Ubuntu", "-d", "Debian")
                == "--terminate (-t) cannot be combined with --distribution (-d).")
    }

    @Test func rejectsExecWithoutACommand() {
        let expected = "--exec (-e) needs a command to run: maw -e <command> [<argument>...]."
        #expect(failure("-e") == expected)
        #expect(failure("-d", "Ubuntu", "--exec") == expected)
    }

    @Test func rejectsAMissingOptionValue() {
        #expect(failure("--cd")?.hasPrefix("Missing value for '--cd <directory>'") == true)
        #expect(failure("-d")?.hasPrefix("Missing value for '-d <distro>'") == true)
    }

    @Test func reportsAttachedShortOptionValuesAsUnknownOptions() {
        // ArgumentParser may add an "or:" line naming letters of the cluster; only the first line
        // depends on how `ArgumentNormalizer` reads the cluster.
        func firstLine(_ arguments: String...) -> String? {
            failure(arguments).flatMap { $0.split(separator: "\n").first.map(String.init) }
        }
        #expect(firstLine("-dUbuntu") == "Unknown option '-dUbuntu'")
        #expect(firstLine("-dUbuntu", "ls", "-la") == "Unknown option '-dUbuntu'")
        #expect(firstLine("-uroot", "ls") == "Unknown option '-uroot'")
        #expect(firstLine("-lx", "-v") == "Unknown option '-x'")
    }

    // MARK: List modifiers

    @Test func rejectsListModifiersWithoutList() {
        #expect(failure("--online") == "--online (-o) can only be used with --list (-l).")
        #expect(failure("--verbose") == "--verbose (-v) can only be used with --list (-l).")
        #expect(failure("--running") == "--running can only be used with --list (-l).")
        #expect(failure("-q") == "--quiet (-q) can only be used with --list (-l).")
        #expect(failure("--quiet") == "--quiet (-q) can only be used with --list (-l).")
        #expect(failure("--running", "-q") == "--running can only be used with --list (-l).")
    }

    @Test func rejectsListModifiersWithOtherActions() {
        #expect(failure("-s", "Ubuntu", "-q") == "--quiet (-q) can only be used with --list (-l).")
        #expect(
            failure("-t", "Ubuntu", "--running") == "--running can only be used with --list (-l).")
        #expect(failure("--status", "-q") == "--quiet (-q) can only be used with --list (-l).")
        // `-v` without `--list` before it is `--version`.
        #expect(
            failure("--running", "-v", "-l") == "--list (-l) cannot be combined with --version.")
    }

    @Test func rejectsVerboseWithOnline() {
        #expect(
            failure("-l", "-o", "-v") == "--verbose (-v) cannot be combined with --online (-o).")
    }

    @Test(arguments: [
        ["-l", "-q", "-v"], ["-l", "-v", "-q"], ["-lqv"], ["-lvq"],
        ["--list", "--quiet", "--verbose"],
        ["-l", "--running", "-q", "-v"], ["-lq", "--running", "-v"],
    ])
    func rejectsQuietWithVerbose(_ arguments: [String]) {
        #expect(failure(arguments) == "--quiet (-q) cannot be combined with --verbose (-v).")
    }

    @Test(arguments: [["-l", "-o", "--running"], ["--list", "--online", "--running"]])
    func rejectsRunningWithOnline(_ arguments: [String]) {
        #expect(failure(arguments) == "--running cannot be combined with --online (-o).")
    }

    @Test(arguments: [["-l", "-o", "-q"], ["-loq"], ["-l", "--online", "--quiet"]])
    func rejectsQuietWithOnline(_ arguments: [String]) {
        #expect(failure(arguments) == "--quiet (-q) cannot be combined with --online (-o).")
    }

    @Test func reportsTheFirstConflictWhenThereAreSeveral() {
        #expect(
            failure("-l", "-o", "-v", "-q", "--running")
                == "--verbose (-v) cannot be combined with --online (-o).")
        #expect(
            failure("-l", "-o", "-q", "--running")
                == "--running cannot be combined with --online (-o).")
    }

    // MARK: Listing, the default, and terminate with other options

    @Test func rejectsSessionOptionsWithTheDistributionActions() {
        #expect(
            failure("-l", "-d", "Ubuntu")
                == "--list (-l) cannot be combined with --distribution (-d).")
        #expect(
            failure("-l", "--running", "-d", "Ubuntu")
                == "--list (-l) cannot be combined with --distribution (-d).")
        #expect(failure("-l", "--cd", "/") == "--list (-l) cannot be combined with --cd.")
        #expect(
            failure("-s", "Ubuntu", "-d", "Debian")
                == "--set-default (-s) cannot be combined with --distribution (-d).")
        #expect(
            failure("-s", "Ubuntu", "-u", "root")
                == "--set-default (-s) cannot be combined with --user (-u).")
        #expect(
            failure("-t", "Ubuntu", "--cd", "/")
                == "--terminate (-t) cannot be combined with --cd.")
    }

    @Test func rejectsTheDistributionActionsWithOtherActions() {
        #expect(
            failure("-l", "-s", "Ubuntu")
                == "--list (-l) cannot be combined with --set-default (-s).")
        #expect(
            failure("-l", "-t", "Ubuntu") == "--list (-l) cannot be combined with --terminate (-t)."
        )
        #expect(
            failure("-t", "Ubuntu", "--shutdown")
                == "--terminate (-t) cannot be combined with --shutdown.")
        #expect(
            failure("-s", "Ubuntu", "--", "ls")
                == "--set-default (-s) cannot be combined with a command.")
        #expect(
            failure("-t", "Ubuntu", "-e", "ls")
                == "--terminate (-t) cannot be combined with --exec (-e).")
    }

    @Test func rejectsAMissingName() {
        #expect(failure("-s")?.hasPrefix("Missing value for '-s <distro>'") == true)
        #expect(
            failure("--set-default")?.hasPrefix("Missing value for '--set-default <distro>'")
                == true)
        #expect(failure("-t")?.hasPrefix("Missing value for '-t <distro>'") == true)
        #expect(
            failure("--terminate")?.hasPrefix("Missing value for '--terminate <distro>'") == true)
    }

    @Test func rejectsASecondName() {
        #expect(
            failure("-s", "Ubuntu", "Debian")
                == "Unexpected argument 'Debian' after --set-default (-s).")
        #expect(
            failure("-t", "Ubuntu", "Debian")
                == "Unexpected argument 'Debian' after --terminate (-t).")
    }

    // MARK: Operands

    @Test func rejectsTwoNamesForInstall() {
        #expect(
            failure("--install", "Ubuntu", "-d", "Debian")
                == "Name the distribution to install either after --install or with "
                + "--distribution (-d), not both.")
    }

    @Test func rejectsExtraInstallOperands() {
        #expect(failure("--install", "a", "b") == "Unexpected argument 'b'")
    }

    @Test func rejectsExportAndImportWithoutAFile() {
        #expect(
            failure("--export", "Ubuntu")
                == "--export needs a file to write: maw --export <distro> <file>.")
        #expect(
            failure("--import", "Ubuntu")
                == "--import needs a file to read: maw --import <distro> <file>.")
    }

    /// `--format` belongs to `--export`, and `--yes` to `--unregister`.
    @Test(arguments: [
        ["--format", "tar"], ["--format", "tar", "-l"], ["--format", "tar", "--unregister", "U"],
        ["--format", "tar.gz", "--import", "U", "u.tar"], ["--format", "tar", "--", "ls"],
    ])
    func rejectsFormatWithoutExport(_ arguments: [String]) {
        #expect(failure(arguments) == "--format can only be used with --export.")
    }

    @Test(arguments: [
        ["--yes"], ["--yes", "--export", "U", "u.tar"], ["--yes", "--shutdown"],
        ["--yes", "-t", "U"], ["--yes", "--", "ls"],
    ])
    func rejectsYesWithoutUnregister(_ arguments: [String]) {
        #expect(failure(arguments) == "--yes can only be used with --unregister.")
    }

    @Test(arguments: [
        ["--force"], ["--force", "-l"], ["--force", "--unregister", "U"],
        ["--force", "--export", "U", "u.tar"], ["--force", "--", "ls"],
    ])
    func rejectsForceWithoutTerminateOrShutdown(_ arguments: [String]) {
        #expect(
            failure(arguments) == "--force can only be used with --terminate (-t) or --shutdown.")
    }

    @Test func acceptsOnlyTheThreeFormats() {
        let message = failure("--export", "U", "u.tar", "--format", "zip")
        #expect(message?.contains("'zip'") == true, "\(message ?? "")")
        for value in ["tar", "tar.gz", "tar.xz"] {
            #expect(message?.contains(value) == true, "\(message ?? "")")
        }
        #expect(failure("--export", "U", "u.tar", "--format", "TAR.GZ") != nil)
        #expect(failure("--export", "U", "u.tar", "--format") != nil)
    }

    /// The three commands name their distribution after the option, never with -d, and take
    /// no session options.
    @Test(arguments: [
        ["-d", "A", "--unregister", "B"], ["-d", "A", "--export", "B", "b.tar"],
        ["-u", "root", "--unregister", "B"], ["-u", "root", "--export", "B", "-"],
        ["--cd", "/root", "--export", "B", "-"], ["-d", "A", "--import", "B", "b.tar"],
        ["--cd", "/root", "--import", "B", "b.tar"],
    ])
    func rejectsSessionOptionsWithRemovalAndExport(_ arguments: [String]) {
        #expect(failure(arguments)?.contains("cannot be combined with") == true)
    }

    @Test func rejectsRemovalAndExportWithOtherActions() {
        #expect(
            failure("--unregister", "A", "--export", "B", "b.tar")
                == "--export cannot be combined with --unregister.")
        #expect(
            failure("--unregister", "A", "-l")
                == "--list (-l) cannot be combined with --unregister.")
        #expect(failure("--unregister") != nil)
        #expect(
            failure("--unregister", "A", "extra")
                == "Unexpected argument 'extra' after --unregister.")
        #expect(failure("--export", "A", "a.tar", "extra") == "Unexpected argument 'extra'")
    }

    @Test func rejectsOperandsForActionsThatTakeNone() {
        #expect(failure("--shutdown", "now") == "Unexpected argument 'now' after --shutdown.")
        #expect(failure("-l", "x") == "Unexpected argument 'x' after --list (-l).")
    }

    // MARK: Distribution names

    @Test func explainsInvalidDistributionNames() {
        #expect(
            failure("-d", "-v")
                == "The value '-v' is invalid for '-d <distro>': '-v' is not a valid "
                + "distribution name: the name must start with a letter or digit.")
        #expect(failure("-t", "a/b")?.contains("the character '/' is not allowed") == true)
        #expect(failure("--install", "../etc")?.hasPrefix("'../etc' is not a valid") == true)
    }
}

@Suite struct HelpTests {
    @Test func documentsEveryOption() {
        let help = Maw.helpMessage(columns: 100)
        for option in CLIOption.all where option != .generateCompletionScript {
            #expect(help.contains("--\(option.long)"), "help does not mention --\(option.long)")
            if let short = option.short {
                #expect(help.contains("-\(short), --\(option.long)"))
            }
        }
    }

    @Test func showsEveryActionInTheUsage() {
        let usage = Maw.usageString()
        for form in [
            "-- <command>", "-e <command>", "--install [<distro>]",
            "--list [--running] [--verbose | --quiet]", "--list --online",
            "--set-default <distro>", "--terminate <distro> [--force]", "--shutdown [--force]",
            "--export <distro> <file> [--format tar | tar.gz | tar.xz]",
            "--import <distro> <file> [-u <user>]",
            "--unregister <distro> [--yes]",
            "--status", "--version",
        ] {
            #expect(usage.contains(form), "usage does not show \(form)")
        }
    }
}
