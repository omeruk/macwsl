import Testing

@testable import mawd

/// The hidden option of `mawd serve` for the measurements.
@Suite struct ServeOptionsTests {
    private func failure(_ arguments: String...) -> String? {
        do {
            _ = try Mawd.parseAsRoot(arguments)
            return nil
        } catch {
            return Mawd.message(for: error)
        }
    }

    @Test func acceptsASampleIntervalOfAtLeast100Milliseconds() throws {
        #expect(failure("serve", "--sample-interval-ms", "100") == nil)
        #expect(
            failure("serve", "--sample-interval-ms", "99")
                == "--sample-interval-ms must be at least 100.")
    }

    @Test func acceptsSamplingWithInfo() {
        #expect(failure("serve", "--sample-with-info") == nil)
    }

    @Test func acceptsLeavingOutTheMacShare() throws {
        #expect(failure("serve", "--without-mac-share") == nil)
        let command = try Mawd.parseAsRoot(["serve", "--without-mac-share"])
        #expect((command as? Serve)?.withoutMacShare == true)
        #expect((try Mawd.parseAsRoot(["serve"]) as? Serve)?.withoutMacShare == false)
    }

    @Test func acceptsLeavingOutForwarding() throws {
        #expect(failure("serve", "--without-forwarding") == nil)
        let command = try Mawd.parseAsRoot(["serve", "--without-forwarding"])
        #expect((command as? Serve)?.withoutForwarding == true)
        #expect((try Mawd.parseAsRoot(["serve"]) as? Serve)?.withoutForwarding == false)
    }

    @Test func acceptsLeavingOutDNS() throws {
        #expect(failure("serve", "--without-dns") == nil)
        let command = try Mawd.parseAsRoot(["serve", "--without-dns"])
        #expect((command as? Serve)?.withoutDNS == true)
        #expect((try Mawd.parseAsRoot(["serve"]) as? Serve)?.withoutDNS == false)
    }

    /// The test options of the clipboard and open requests
    /// (docs/decisions/0026-clipboard-and-open.md, decision 8).
    @Test func acceptsTheClipboardAndOpenTestOptions() throws {
        let command = try Mawd.parseAsRoot([
            "serve", "--pasteboard-name", "dev.maw.test", "--opener-record", "/tmp/r",
            "--session-state-file", "/tmp/s",
        ])
        let serve = try #require(command as? Serve)
        #expect(serve.pasteboardName == "dev.maw.test")
        #expect(serve.openerRecord == "/tmp/r" && serve.sessionStateFile == "/tmp/s")
        let plain = try #require(try Mawd.parseAsRoot(["serve"]) as? Serve)
        #expect(plain.pasteboardName == nil && plain.openerRecord == nil)
        #expect(plain.sessionStateFile == nil)
    }

    /// A daemon under another label than maw's own gets the clipboard, the opener, and the
    /// session only with all three test options.
    @Test func givesATestDaemonTheClipboardOnlyWithEveryTestOption() {
        #expect(
            Serve.hasBuiltInServices(
                label: "dev.maw.mawd", pasteboardName: nil, openerRecord: nil,
                sessionStateFile: nil))
        #expect(
            !Serve.hasBuiltInServices(
                label: "dev.maw.mawd.integration-test", pasteboardName: nil, openerRecord: nil,
                sessionStateFile: nil))
        #expect(
            !Serve.hasBuiltInServices(
                label: "dev.maw.mawd.integration-test", pasteboardName: "p", openerRecord: "r",
                sessionStateFile: nil))
        #expect(
            Serve.hasBuiltInServices(
                label: "dev.maw.mawd.integration-test", pasteboardName: "p", openerRecord: "r",
                sessionStateFile: "s"))
    }

    /// The Rosetta options (docs/decisions/0028-rosetta.md, decision 9).
    @Test func acceptsTheRosettaOptions() throws {
        let without = try Mawd.parseAsRoot(["serve", "--without-rosetta"])
        #expect((without as? Serve)?.withoutRosetta == true)
        let notInstalled = try Mawd.parseAsRoot(["serve", "--rosetta-not-installed"])
        #expect((notInstalled as? Serve)?.rosettaNotInstalled == true)
        let shareFails = try Mawd.parseAsRoot(["serve", "--rosetta-share-fails"])
        #expect((shareFails as? Serve)?.rosettaShareFails == true)
        let neither = try Mawd.parseAsRoot(["serve"])
        #expect((neither as? Serve)?.withoutRosetta == false)
        #expect((neither as? Serve)?.rosettaNotInstalled == false)
        #expect((neither as? Serve)?.rosettaShareFails == false)
    }

    /// The Rosetta options contradict one another, so `serve` accepts at most one.
    @Test func rejectsTwoRosettaOptions() {
        let options = ["--without-rosetta", "--rosetta-not-installed", "--rosetta-share-fails"]
        for (index, first) in options.enumerated() {
            for second in options[(index + 1)...] {
                #expect(failure("serve", first, second)?.contains("at most one") == true)
            }
        }
    }

    /// `mawd install` accepts neither option, so neither can reach the LaunchAgent.
    @Test func installRejectsTheMeasurementOptions() {
        #expect(failure("install", "--sample-interval-ms", "100") != nil)
        #expect(failure("install", "--sample-with-info") != nil)
        #expect(failure("install", "--without-mac-share") != nil)
        #expect(failure("install", "--without-forwarding") != nil)
        #expect(failure("install", "--without-dns") != nil)
        #expect(failure("install", "--without-interop") != nil)
        #expect(failure("install", "--without-rosetta") != nil)
        #expect(failure("install", "--rosetta-not-installed") != nil)
        #expect(failure("install", "--rosetta-share-fails") != nil)
        #expect(failure("install", "--pasteboard-name", "p") != nil)
        #expect(failure("install", "--opener-record", "/tmp/r") != nil)
        #expect(failure("install", "--session-state-file", "/tmp/s") != nil)
    }

    /// `--settings-file` is for a test daemon only: `dev.maw.mawd` refuses it, whether its
    /// label is given or left at its default (docs/decisions/0029-settings.md, decision 9).
    @Test func refusesASettingsFileForMawsOwnLabel() throws {
        let refusal =
            "--settings-file is only for a test daemon under its own --label; dev.maw.mawd "
            + "always reads ~/.mawconfig."
        for command in ["serve", "install"] {
            #expect(failure(command, "--settings-file", "/tmp/s") == refusal)
            #expect(
                failure(command, "--label", "dev.maw.mawd", "--settings-file", "/tmp/s") == refusal)
            #expect(
                failure(
                    command, "--label", "dev.maw.mawd.integration-test", "--settings-file",
                    "/tmp/s") == nil)
        }
        let serve = try #require(
            try Mawd.parseAsRoot([
                "serve", "--label", "dev.maw.mawd.integration-test", "--settings-file", "s",
            ]) as? Serve)
        #expect(serve.settings.settingsFileURL?.path(percentEncoded: false).hasPrefix("/") == true)
    }

    /// `--mac-share-home` is for a test daemon only, so that its tests share a directory of
    /// their own (docs/decisions/0029-settings.md, decision 14).
    @Test func refusesAShareHomeForMawsOwnLabel() {
        let refusal =
            "--mac-share-home is only for a test daemon under its own --label; dev.maw.mawd "
            + "always shares your home directory."
        for command in ["serve", "install"] {
            #expect(failure(command, "--mac-share-home", "/tmp/h") == refusal)
            #expect(
                failure(
                    command, "--label", "dev.maw.mawd.integration-test", "--mac-share-home",
                    "/tmp/h") == nil)
        }
    }

    /// `--kernel-directory` is for a test daemon only: `dev.maw.mawd` always starts the
    /// installed guest files (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 12).
    @Test func refusesAKernelDirectoryForMawsOwnLabel() throws {
        let refusal =
            "--kernel-directory is only for a test daemon under its own --label; dev.maw.mawd "
            + "always uses the installed guest files."
        for command in ["serve", "install"] {
            #expect(failure(command, "--kernel-directory", "/tmp/k") == refusal)
            #expect(
                failure(command, "--label", "dev.maw.mawd", "--kernel-directory", "/tmp/k")
                    == refusal)
            #expect(
                failure(
                    command, "--label", "dev.maw.mawd.integration-test", "--kernel-directory",
                    "/tmp/k") == nil)
        }
        let serve = try #require(
            try Mawd.parseAsRoot([
                "serve", "--label", "dev.maw.mawd.integration-test", "--kernel-directory", "k",
            ]) as? Serve)
        let directory = try #require(serve.settings.kernelDirectoryOverride)
        #expect(directory.path(percentEncoded: false).hasPrefix("/"))
    }

    /// `--allow-simulated-sleep` is for a test daemon only: `dev.maw.mawd` refuses it, whether
    /// its label is given or left at its default
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 17).
    @Test func refusesSimulatedSleepForMawsOwnLabel() throws {
        let refusal =
            "--allow-simulated-sleep is only for a test daemon under its own --label; "
            + "dev.maw.mawd never pauses its machines."
        for command in ["serve", "install"] {
            #expect(failure(command, "--allow-simulated-sleep") == refusal)
            #expect(
                failure(command, "--label", "dev.maw.mawd", "--allow-simulated-sleep") == refusal)
            #expect(
                failure(
                    command, "--label", "dev.maw.mawd.integration-test", "--allow-simulated-sleep")
                    == nil)
        }
        let serve = try #require(
            try Mawd.parseAsRoot([
                "serve", "--label", "dev.maw.mawd.integration-test", "--allow-simulated-sleep",
            ]) as? Serve)
        #expect(serve.settings.allowSimulatedSleep)
        let plain = try #require(try Mawd.parseAsRoot(["serve"]) as? Serve)
        #expect(!plain.settings.allowSimulatedSleep)
    }

    /// `--clock-check-interval` is for a test daemon only: `dev.maw.mawd` refuses it, whether
    /// its label is given or left at its default, and checks the clocks every 30 seconds
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 19).
    @Test func refusesAClockCheckIntervalForMawsOwnLabel() throws {
        let refusal =
            "--clock-check-interval is only for a test daemon under its own --label; "
            + "dev.maw.mawd always checks the clocks every 30 seconds."
        let test = ["--label", "dev.maw.mawd.integration-test"]
        for command in ["serve", "install"] {
            #expect(failure(command, "--clock-check-interval", "2") == refusal)
            #expect(
                failure(command, "--label", "dev.maw.mawd", "--clock-check-interval", "2")
                    == refusal)
            #expect(failure(command, test[0], test[1], "--clock-check-interval", "2") == nil)
            #expect(
                failure(command, test[0], test[1], "--clock-check-interval", "0")
                    == "--clock-check-interval must be at least 1 second.")
        }
        let serve = try #require(
            try Mawd.parseAsRoot(["serve"] + test + ["--clock-check-interval", "2"]) as? Serve)
        #expect(serve.settings.clockCheckDuration == .seconds(2))
        let plain = try #require(try Mawd.parseAsRoot(["serve"]) as? Serve)
        #expect(plain.settings.clockCheckDuration == .seconds(30))
    }
}
