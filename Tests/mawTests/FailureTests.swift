import ArgumentParser
import MawCommandLine
import MawCore
import Testing

@testable import maw

@Suite struct FailureTests {
    /// Inputs that fail parsing or validation, which ArgumentParser reports with a usage hint.
    static let usageErrors: [[String]] = [
        ["--shutdown", "-d", "Ubuntu"],
        ["--cd"],
        ["--bogus"],
        ["-d", "-v"],
        ["-e"],
        ["-l", "-o", "-v"],
        ["-l", "-q", "-v"],
        ["-l", "-o", "--running"],
        ["-l", "-o", "-q"],
        ["--running"],
        ["-q"],
        ["-l", "-d", "Ubuntu"],
        ["-s", "Ubuntu", "-d", "Debian"],
        ["-t"],
        ["--install", "a", "b"],
        ["-dUbuntu", "ls"],
    ]

    /// The error `main()` catches for `arguments`, or `nil` if the run succeeds.
    private func caughtError(_ arguments: [String]) async -> (any Error)? {
        do {
            let command = try Maw.parse(ArgumentNormalizer.normalize(arguments))
            try await command.run()
            return nil
        } catch {
            return error
        }
    }

    private func failure(_ arguments: [String]) async throws -> CommandFailure {
        let error = try #require(await caughtError(arguments))
        return try #require(Maw.failure(for: error))
    }

    // MARK: Usage errors

    @Test(arguments: usageErrors)
    func reportsUsageErrorsInTheMawFormat(_ arguments: [String]) async throws {
        let failure = try await failure(arguments)
        #expect(failure.output.hasPrefix("maw: "))
        #expect(!failure.output.contains("Error: "))
        #expect(failure.output.contains("\nUsage: maw "))
        #expect(failure.output.hasSuffix("  See 'maw --help' for more information.\n"))
        #expect(failure.exitCode == .validationFailure)
        #expect(failure.exitCode.rawValue == 64)
    }

    @Test(arguments: usageErrors)
    func keepsArgumentParsersUsageHintUnchanged(_ arguments: [String]) async throws {
        let error = try #require(await caughtError(arguments))
        let failure = try #require(Maw.failure(for: error))
        let argumentParserText = Maw.fullMessage(for: error)
        #expect(argumentParserText.hasPrefix("Error: "))
        #expect(failure.output == "maw: " + argumentParserText.dropFirst("Error: ".count) + "\n")
    }

    @Test func reportsAValidationError() async throws {
        let output = try await failure(["--shutdown", "-d", "Ubuntu"]).output
        #expect(
            output.hasPrefix(
                """
                maw: --shutdown cannot be combined with --distribution (-d).
                Usage: maw [-d <distro>] [-u <user>] [--cd <directory>] [<command> [<argument>...]]

                """))
    }

    @Test func includesTheHelpLineForAMissingValue() async throws {
        let output = try await failure(["--cd"]).output
        #expect(
            output.hasPrefix(
                """
                maw: Missing value for '--cd <directory>'
                Help:  --cd <directory>  Start in <directory>.
                Usage: maw
                """))
    }

    // MARK: Runtime errors

    /// `--import` of a file that does not exist fails before it connects to any daemon: a test
    /// must never reach the installed one.
    @Test func reportsARuntimeErrorWithoutUsage() async throws {
        let file = "/maw-tests/no-such-archive.tar"
        #expect(
            try await failure(["--import", "Ubuntu", file])
                == CommandFailure(
                    output: "maw: maw --import cannot read \(file): No such file or directory.\n"
                        + "Check the file's name and permissions, or give the archive on standard "
                        + "input\nwith - in place of the file name.\n",
                    exitCode: .failure))
    }

    @Test func appendsTheSuggestedFix() throws {
        let error = MawError.invalidDistroName("a b", reason: "the character ' ' is not allowed")
        let failure = try #require(Maw.failure(for: error))
        let description = try #require(error.errorDescription)
        let suggestion = try #require(error.recoverySuggestion)
        #expect(failure.output == "maw: \(description)\n\(suggestion)\n")
        #expect(failure.exitCode.rawValue == 1)
    }

    @Test func printsNothingForAnErrorWithoutAMessage() {
        #expect(
            Maw.failure(for: ExitCode.failure) == CommandFailure(output: "", exitCode: .failure))
        #expect(
            Maw.failure(for: ExitCode(70)) == CommandFailure(output: "", exitCode: ExitCode(70)))
    }

    // MARK: Clean exits

    @Test(arguments: [["--help"], ["-h"], ["--generate-completion-script", "zsh"]])
    func leavesHelpAndCompletionToArgumentParser(_ arguments: [String]) async throws {
        let error = try #require(await caughtError(arguments))
        #expect(Maw.failure(for: error) == nil)
        #expect(Maw.exitCode(for: error) == .success)
    }

    @Test func leavesTheHelpTextUnchanged() async throws {
        let error = try #require(await caughtError(["--help"]))
        #expect(Maw.fullMessage(for: error) == Maw.helpMessage())
        #expect(Maw.fullMessage(for: error).hasPrefix("OVERVIEW: "))
    }

    @Test func leavesASuccessfulExitAlone() {
        #expect(Maw.failure(for: ExitCode.success) == nil)
    }
}

/// Messages that were wider than 80 columns, as `maw` prints them, with the "maw: " prefix.
@Suite struct MessageWidthTests {
    func expectWithinEightyColumns(
        _ error: MawError, printing expected: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let output = try #require(Maw.failure(for: error)?.output)
        #expect(output == expected, sourceLocation: sourceLocation)
        for line in output.split(separator: "\n") {
            #expect(line.count <= 80, "\(line)", sourceLocation: sourceLocation)
        }
    }

    @Test func fitsTheCancellation() throws {
        try expectWithinEightyColumns(
            .installationCancelled(try DistroName("Ubuntu-24.04")),
            printing: """
                maw: The installation of Ubuntu-24.04 was cancelled.
                Nothing was installed. Run maw --install to start again; an interrupted
                download resumes where it stopped.

                """)
    }

    @Test func fitsAPasswordWithAControlCharacter() throws {
        try expectWithinEightyColumns(
            .invalidPassword(reason: "it contains a line break\nor a control character"),
            printing: """
                maw: The password cannot be used: it contains a line break
                or a control character.
                Type the same non-empty password twice. With --user, give it as the first
                line of standard input.

                """)
    }

    @Test func fitsAnUnconfirmedCancellation() throws {
        try expectWithinEightyColumns(
            .installationCancellationUnconfirmed(try DistroName("Ubuntu-24.04")),
            printing: """
                maw: The daemon has not yet confirmed the cancellation of the installation of
                Ubuntu-24.04. The installation may still be ending.
                Wait a moment, then run maw --list. It lists Ubuntu-24.04 if the installation
                finished after all.

                """)
    }

    @Test func fitsTheStopOfATerminatedMachine() throws {
        try expectWithinEightyColumns(
            .machineStopped(machine: "Ubuntu-24.04", reason: "maw --terminate was run"),
            printing: """
                maw: The session ended because the virtual machine Ubuntu-24.04 stopped:
                maw --terminate was run.
                Run the command again to start a new virtual machine.

                """)
    }

    /// A deleted distribution cannot be started again, so the suggestion points to the list.
    @Test func fitsTheStopOfAnUnregisteredMachine() throws {
        try expectWithinEightyColumns(
            .machineStopped(machine: "Ubuntu-24.04", reason: MawError.unregisterReason),
            printing: """
                maw: The session ended because the virtual machine Ubuntu-24.04 stopped:
                maw --unregister was run.
                Ubuntu-24.04 was deleted; maw --list shows the installed distributions.

                """)
    }

    @Test func fitsTheStopOfAMachineThatWasShutDownOrIdle() throws {
        try expectWithinEightyColumns(
            .machineStopped(machine: "Ubuntu-24.04", reason: "maw --shutdown was run"),
            printing: """
                maw: The session ended because the virtual machine Ubuntu-24.04 stopped:
                maw --shutdown was run.
                Run the command again to start a new virtual machine.

                """)
        try expectWithinEightyColumns(
            .machineStopped(machine: "Ubuntu-24.04", reason: "it was idle"),
            printing: """
                maw: The session ended because the virtual machine Ubuntu-24.04 stopped:
                it was idle.
                Run the command again to start a new virtual machine.

                """)
    }

    @Test func fitsAMissingDistributionThatTheCatalogHas() throws {
        let expected = """
            maw: No distribution named 'Ubuntu-24.04' is installed.
            Install it with maw --install Ubuntu-24.04, or see maw --list.

            """
        try expectWithinEightyColumns(
            .distributionNotInstalled(try DistroName("Ubuntu-24.04")), printing: expected)
    }

    /// An alias names the catalog entry it belongs to, in the catalog's spelling.
    @Test func fitsAMissingDistributionThatIsAnAliasInAnotherCase() throws {
        try expectWithinEightyColumns(
            .distributionNotInstalled(try DistroName("ubuntu")),
            printing: """
                maw: No distribution named 'ubuntu' is installed.
                Install it with maw --install Ubuntu-24.04, or see maw --list.

                """)
    }

    @Test func fitsAMissingDistributionThatTheCatalogDoesNotHave() throws {
        try expectWithinEightyColumns(
            .distributionNotInstalled(try DistroName("Work-12345678")),
            printing: """
                maw: No distribution named 'Work-12345678' is installed.
                maw --list shows the installed distributions.

                """)
    }

    /// The reason starts a line of its own; the dpkg lock's is the longest that maw itself
    /// gives.
    @Test func fitsARefusedTerminate() throws {
        try expectWithinEightyColumns(
            .stopRefused(
                busy: [
                    BusyDistribution(
                        name: "Ubuntu-24.04",
                        reason:
                            "a package operation is running (/var/lib/dpkg/lock-frontend is locked)"
                    )
                ], everyDistribution: false),
            printing: """
                maw: Ubuntu-24.04 was not stopped:
                a package operation is running (/var/lib/dpkg/lock-frontend is locked).
                Run the command again when that has finished, or add --force to stop it
                anyway. A forced stop can interrupt a package operation and leave packages
                half-installed; sudo dpkg --configure -a finishes them.

                """)
    }

    /// `maw --shutdown` names each busy distribution on a line of its own.
    @Test func fitsARefusedShutdown() throws {
        try expectWithinEightyColumns(
            .stopRefused(
                busy: [
                    BusyDistribution(name: "Debian-13", reason: "unattended-upgrade is running"),
                    BusyDistribution(
                        name: "Ubuntu-24.04",
                        reason: "a package operation is running (/var/lib/dpkg/lock is locked)"),
                ], everyDistribution: true),
            printing: """
                maw: No distribution was stopped, because 2 are busy:
                Debian-13: unattended-upgrade is running.
                Ubuntu-24.04: a package operation is running (/var/lib/dpkg/lock is locked).
                Run the command again when that has finished, or add --force to stop them
                anyway. A forced stop can interrupt a package operation and leave packages
                half-installed; sudo dpkg --configure -a finishes them.

                """)
        try expectWithinEightyColumns(
            .stopRefused(
                busy: [
                    BusyDistribution(name: "Debian-13", reason: "unattended-upgrade is running")
                ],
                everyDistribution: true),
            printing: """
                maw: No distribution was stopped, because 1 is busy:
                Debian-13: unattended-upgrade is running.
                Run the command again when that has finished, or add --force to stop it
                anyway. A forced stop can interrupt a package operation and leave packages
                half-installed; sudo dpkg --configure -a finishes them.

                """)
    }

    /// `mawd install` and `mawd uninstall` print in the same format.
    @Test func fitsADaemonThatWasNotAsked() throws {
        try expectWithinEightyColumns(
            .daemonNotAsked(
                command: "mawd uninstall",
                reason:
                    "The maw daemon speaks interface version 16, but this maw speaks version 17."),
            printing: """
                maw: mawd uninstall changed nothing: the running daemon could not be asked
                whether a distribution is busy:
                The maw daemon speaks interface version 16, but this maw speaks version 17.
                Stop every distribution with maw --shutdown, with the maw of the build that
                installed the running daemon, then run mawd uninstall --force. Without
                that build, mawd uninstall --force stops every distribution, even a busy one.

                """)
    }

    /// The daemon had the request, so the message does not say that it was not asked.
    @Test func fitsAShutdownThatWasNotAnswered() throws {
        try expectWithinEightyColumns(
            .daemonStopUnanswered(seconds: 210),
            printing: """
                maw: The maw daemon did not answer within 210 seconds. It may still be
                stopping its distributions.
                Nothing was replaced or removed. The daemon's log, ~/Library/Logs/maw/mawd.log,
                says what it stops; run the command again later, or add --force.

                """)
    }

    /// An older maw is not told to replace a newer daemon with its own, by force.
    @Test func fitsAVersionMismatchWithANewerDaemon() throws {
        try expectWithinEightyColumns(
            .daemonVersionMismatch(client: 16, daemon: 17),
            printing: """
                maw: The maw daemon speaks interface version 17, but this maw speaks version 16.
                This maw is older than the running daemon. Use the maw of the build that
                installed the daemon.

                """)
    }

    /// After an interface change, plain `mawd install` cannot ask the old daemon.
    @Test func fitsAVersionMismatch() throws {
        try expectWithinEightyColumns(
            .daemonVersionMismatch(client: 17, daemon: 16),
            printing: """
                maw: The maw daemon speaks interface version 16, but this maw speaks version 17.
                Run mawd install --force from this build, so that launchd runs its daemon.
                It stops every distribution, even a busy one; README.md's update
                procedure stops them first.

                """)
    }

    @Test func fitsTheSuggestionOfAnUnknownOutcome() throws {
        // The message itself is a single line of 184 columns, as many messages are wider than
        // 80 (docs/known-limitations.md, phase 12b); the suggestion that changed in phase 06a
        // fits.
        let error = MawError.installationOutcomeUnknown(try DistroName("Ubuntu-24.04"))
        let suggestion = try #require(error.recoverySuggestion)
        #expect(
            suggestion == """
                maw --list shows whether Ubuntu-24.04 was installed. If it was not, run
                maw --install again.
                """)
        for line in suggestion.split(separator: "\n") {
            #expect(line.count <= 80, "\(line)")
        }
    }
}
