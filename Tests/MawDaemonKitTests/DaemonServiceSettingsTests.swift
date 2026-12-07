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
            reader = SettingsReader(file: file, displayName: "~/.mawconfig")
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
        let started = MawSettings.parse("[maw]\nprocessors = 2\n", file: "f", host: .current)
        let daemon = Daemon(
            factory: FakeFactory(startSettings: started), store: distros.store,
            settings: settings.reader)
        let client = try await daemon.connect()
        defer { client.close() }

        #expect(try await client.status().settings == SettingsStatus(file: "~/.mawconfig"))
        _ = try await client.openSession(on: .distribution(Self.name("Ubuntu-24.04")))
        #expect(
            try await client.status().settings
                == SettingsStatus(
                    file: "~/.mawconfig", olderSettings: [Self.name("Ubuntu-24.04")]))
        try settings.write("[maw]\nprocessors = 2\nunknown = 1\n")
        #expect(
            try await client.status().settings
                == SettingsStatus(
                    file: "~/.mawconfig",
                    warnings: [
                        "~/.mawconfig:3: maw has no setting \"unknown\"; it is ignored. Remove the "
                            + "line, or see README.md, \"Settings\"."
                    ]))
        try settings.write("[maw]\nprocessors = 0\n")
        let errors = try await client.status().settings?.errors ?? []
        #expect(errors.count == 1 && errors[0].hasPrefix("~/.mawconfig:2: \"0\""))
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
            "[maw]\nunknown = 1\n", file: "~/.mawconfig", host: .current)
        let daemon = Daemon(factory: FakeFactory(startSettings: started))
        let client = try await daemon.connect()
        defer { client.close() }
        let first = try await client.openSession(on: .initramfs)
        #expect(first.info.settingsWarnings == started.warnings)
        #expect(started.warnings.count == 1)
        let second = try await client.openSession(on: .initramfs)
        #expect(second.info.settingsWarnings == nil)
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
}
