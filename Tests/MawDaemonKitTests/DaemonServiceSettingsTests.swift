import Foundation
import MawClient
import MawCore
import MawXPC
import Testing

@testable import MawDaemonKit

/// The settings through the daemon's interface (docs/decisions/0029-settings.md), against a
/// settings file and a store in temporary directories, with fake machines.
extension DaemonServiceTests {
    final class SettingsFixture: Sendable {
        let directory: URL
        let file: URL
        let reader: SettingsReader

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(
                path: "maw-service-settings-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            file = directory.appending(path: "settings")
            reader = SettingsReader(file: file, displayName: "~/.mawconfig", shareHome: directory)
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }

        func write(_ text: String) throws {
            try Data(text.utf8).write(to: file)
        }
    }

    @Test func reportsTheSettingsAndTheMachinesWithOlderOnes() async throws {
        let settings = try SettingsFixture()
        let distros = try TemporaryStore()
        try distros.install("Ubuntu-24.04")
        let started = MawSettings.parse("[maw]\nprocessors = 2\n", file: "f", host: .testing)
        let daemon = Daemon(
            factory: FakeFactory(startSettings: started), store: distros.store,
            settings: settings.reader)
        let client = try await daemon.connect()
        defer { client.close() }

        #expect(
            try await client.status().settings
                == SettingsStatus(file: "~/.mawconfig", switches: .doNotHold))
        _ = try await client.openSession(on: .distribution(Self.name("Ubuntu-24.04")))
        #expect(
            try await client.status().settings
                == SettingsStatus(
                    file: "~/.mawconfig", olderSettings: [Self.name("Ubuntu-24.04")],
                    switches: .doNotHold))
        try settings.write("[maw]\nprocessors = 2\nunknown = 1\n")
        #expect(
            try await client.status().settings
                == SettingsStatus(
                    file: "~/.mawconfig",
                    warnings: [
                        "~/.mawconfig:3: maw has no setting \"unknown\"; it is ignored. Remove the "
                            + "line, or see README.md, \"Settings\"."
                    ], switches: .doNotHold))
        try settings.write("[maw]\nprocessors = 0\n")
        let errors = try await client.status().settings?.errors ?? []
        #expect(errors.count == 1 && errors[0].hasPrefix("~/.mawconfig:2: \"0\""))
    }

    /// A distribution's own switch, as it is now, decides over the file's value in the
    /// comparison: a change of the file's `interop` that its switch overrides is no change, and
    /// `--set-interop` after the start is one.
    @Test func comparesEachDistributionWithItsOwnSwitches() async throws {
        let settings = try SettingsFixture()
        let distros = try TemporaryStore()
        try distros.install("Ubuntu-24.04")
        let name = Self.name("Ubuntu-24.04")
        try distros.store.set(.interop, false, for: name)
        var started = MawSettings.parse("[maw]\n", file: "f", host: .testing)
        started.settings.interop = false
        let daemon = Daemon(
            factory: FakeFactory(startSettings: started), store: distros.store,
            settings: settings.reader)
        let client = try await daemon.connect()
        defer { client.close() }
        _ = try await client.openSession(on: .distribution(name))
        try settings.write("[maw]\ninterop = true\n")
        #expect(try await client.status().settings?.olderSettings == [])
        try await client.setInterop(name, enabled: true)
        #expect(try await client.status().settings?.olderSettings == [name])
    }

    /// While the file has errors, the list shows maw's defaults where a distribution has no
    /// switch, and names the file.
    @Test func listsTheDefaultsWhileTheSettingsHaveErrors() async throws {
        let settings = try SettingsFixture()
        try settings.write("[maw]\ninterop = false\nrosetta = maybe\n")
        let distros = try TemporaryStore()
        try distros.install("Alpha")
        let daemon = Daemon(store: distros.store, settings: settings.reader)
        let client = try await daemon.connect()
        defer { client.close() }
        let list = try await client.listDistributions()
        #expect(
            list.distributions == [DistributionEntry(name: Self.name("Alpha"), state: .stopped)])
        #expect(list.invalidSettings == "~/.mawconfig")
        try settings.write("[maw]\ninterop = false\n")
        let valid = try await client.listDistributions()
        #expect(valid.invalidSettings == nil)
        #expect(valid.distributions.first?.interop == false)
    }

    /// The switches hold only while no machine can write the home directory: `readOnly` or
    /// `off` for the next starts and for every running machine (decision 12).
    @Test func saysWhetherTheSwitchesHold() async throws {
        let settings = try SettingsFixture()
        let distros = try TemporaryStore()
        try distros.install("Ubuntu-24.04")
        let factory = FakeFactory(shareState: MacShareState(mode: .readWrite))
        let daemon = Daemon(factory: factory, store: distros.store, settings: settings.reader)
        let client = try await daemon.connect()
        defer { client.close() }
        // Mac programs run as the owner and reach every file without the share.
        try settings.write("[maw]\nmacShare = readOnly\n")
        #expect(
            try await client.status().settings?.switches
                == .interopOn([Self.name("Ubuntu-24.04")]))
        try settings.write("[maw]\nmacShare = readOnly\ninterop = false\n")
        #expect(try await client.status().settings?.switches == .hold)
        #expect(try await client.listDistributions().switches == .hold)
        _ = try await client.openSession(on: .distribution(Self.name("Ubuntu-24.04")))
        #expect(
            try await client.status().settings?.switches
                == .holdFromNextStart([Self.name("Ubuntu-24.04")]))
        try settings.write("[maw]\nmacShare = folders\nmacShareFolders = Library\n")
        let library = settings.directory.appending(path: "Library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        #expect(
            try await client.status().settings?.switches
                == .notGuaranteed(risky: [.init(folder: "Library", holds: "~/Library/LaunchAgents")]
                ))
        try settings.write("[maw]\nmacShare = folders\nmacShareFolders = Missing\n")
        let status = try #require(try await client.status().settings)
        #expect(status.switches == nil)
        #expect(status.errors.count == 1 && status.errors[0].contains("Missing"))
    }

    @Test func reportsNoSettingsForADaemonThatReadsNone() async throws {
        let daemon = Daemon(settings: SettingsReader(file: nil, displayName: "no settings file"))
        let client = try await daemon.connect()
        defer { client.close() }
        #expect(try await client.status().settings == nil)
    }

    /// The warnings reach the command whose request started the machine, and only it.
    @Test func givesTheStartsWarningsToTheSessionThatStartedTheMachine() async throws {
        let started = MawSettings.parse(
            "[maw]\nunknown = 1\n", file: "~/.mawconfig", host: .testing)
        let daemon = Daemon(factory: FakeFactory(startSettings: started))
        let client = try await daemon.connect()
        defer { client.close() }
        let first = try await client.openSession(on: .initramfs)
        #expect(first.info.settingsWarnings == started.warnings)
        #expect(started.warnings.count == 1)
        let second = try await client.openSession(on: .initramfs)
        #expect(second.info.settingsWarnings == nil)
    }

    /// A session whose request starts the machine again after a stop in progress gets the
    /// warnings of the new start.
    @Test func givesTheWarningsToASessionThatRestartsAStoppingMachine() async throws {
        let started = MawSettings.parse(
            "[maw]\nunknown = 1\n", file: "~/.mawconfig", host: .testing)
        let factory = FakeFactory(holdsStop: true, startSettings: started)
        let distros = try TemporaryStore()
        try distros.install("Ubuntu-24.04")
        let name = Self.name("Ubuntu-24.04")
        let daemon = Daemon(factory: factory, store: distros.store)
        let client = try await daemon.connect()
        defer { client.close() }
        _ = try await client.openSession(on: .distribution(name))
        let terminate = Task { try await client.terminate(name) }
        try await eventually("the machine waits to stop") {
            factory.machines.first?.isWaitingToStop == true
        }
        let reopen = Task { try await client.openSession(on: .distribution(name)) }
        // Time for the request to reach the daemon while the machine is stopping. Nothing
        // shows whether it has; if not, the test passes without a defect as well.
        for _ in 0..<10 {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await daemon.registry.status().map(\.state) == [.stopping])
        factory.machines[0].finishStop()
        _ = try await terminate.value
        #expect(try await reopen.value.info.settingsWarnings == started.warnings)
        #expect(factory.machines.count == 2)
    }

    @Test func refusesAnInstallationOrAnImportWhileTheSettingsHaveErrors() async throws {
        let settings = try SettingsFixture()
        try settings.write("[maw]\nmemory = 12XB\n")
        let daemon = Daemon(settings: settings.reader)
        let client = try await daemon.connect()
        defer { client.close() }
        let error = MawError.invalidSettings(
            file: "~/.mawconfig",
            problems: [
                "~/.mawconfig:2: \"12XB\" is not a size for memory. Write a number with B, KB, MB, "
                    + "GB, or TB, such as 8GB."
            ])
        await #expect(throws: error) {
            try await client.checkInstall(distribution: "Ubuntu", name: nil)
        }
    }

    /// Either value is stored, so that it holds whatever the settings say; the list shows the
    /// value in effect, which is the settings' where the distribution has no switch.
    @Test func storesTheRosettaAndInteropSwitchesAndListsTheValuesInEffect() async throws {
        let settings = try SettingsFixture()
        try settings.write("[maw]\nrosetta = false\ninterop = false\n")
        let distros = try TemporaryStore()
        try distros.install("Alpha")
        try distros.install("Zeta")
        let daemon = Daemon(store: distros.store, settings: settings.reader)
        let client = try await daemon.connect()
        defer { client.close() }

        #expect(
            try await client.setRosetta(Self.name("alpha"), enabled: true) == Self.name("Alpha"))
        try await client.setInterop(Self.name("Alpha"), enabled: true)
        let alpha = try distros.store.metadata(for: Self.name("Alpha"))
        #expect(alpha?.rosetta == true && alpha?.interop == true)
        #expect(
            try await client.listDistributions().distributions == [
                DistributionEntry(name: Self.name("Alpha"), state: .stopped),
                DistributionEntry(
                    name: Self.name("Zeta"), state: .stopped, interop: false, rosetta: false),
            ])
        try await client.setRosetta(Self.name("Alpha"), enabled: false)
        #expect(try distros.store.metadata(for: Self.name("Alpha"))?.rosetta == false)
        #expect(daemon.factory.machines.isEmpty, "Setting a switch started a machine.")
        await #expect(throws: MawError.distributionNotInstalled(Self.name("Gone"))) {
            try await client.setRosetta(Self.name("Gone"), enabled: false)
        }
    }

    /// What a running distribution's own /etc/maw.conf turned off is listed beside the Mac's
    /// switches, and is never taken for them: the guest can change it.
    @Test func listsWhatTheGuestTurnedOffBesideTheSwitches() async throws {
        let settings = try SettingsFixture()
        try settings.write("[maw]\nmacShare = off\n")
        let distros = try TemporaryStore()
        try distros.install("Alpha")
        try distros.install("Zeta")
        let daemon = Daemon(
            factory: FakeFactory(
                shareState: MacShareState(mode: .off),
                featuresOff: [.automount, .interop, .browser]),
            store: distros.store, settings: settings.reader)
        let client = try await daemon.connect()
        defer { client.close() }
        let session = try await client.openSession(on: .distribution(Self.name("Alpha")))
        #expect(session.info.share?.offInGuest == true)
        let list = try await client.listDistributions()
        #expect(
            list.distributions == [
                DistributionEntry(
                    name: Self.name("Alpha"), state: .running,
                    offInGuest: [.automount, .interop, .browser]),
                DistributionEntry(name: Self.name("Zeta"), state: .stopped),
            ])
        #expect(list.switches == .interopOn([Self.name("Alpha"), Self.name("Zeta")]))
    }
}
