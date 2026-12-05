import Foundation
import MawCore
import MawVirtualization
import Testing

@testable import MawDaemonKit

/// Rosetta's share on a distribution's machine (docs/decisions/0028-rosetta.md).
@Suite struct RosettaMachineTests {
    struct FakePlatform: RosettaPlatform {
        var answer: Rosetta.Availability
        var translationIsPartOfMacOS: Bool
        func availability() -> Rosetta.Availability { answer }
    }

    static let name = try! DistroName("Ubuntu-24.04")
    static let machine = MachineID.distribution(name)

    // MARK: The arguments and the configuration

    @Test func tellsTheMachineWhatTheMacSays() {
        #expect(VirtualMachineHandle.rosettaArguments(nil) == nil)
        #expect(
            VirtualMachineHandle.rosettaArguments(
                FakePlatform(answer: .installed, translationIsPartOfMacOS: true)) == .shareAttached)
        #expect(
            VirtualMachineHandle.rosettaArguments(
                FakePlatform(answer: .notInstalled, translationIsPartOfMacOS: false))
                == .missing(.notInstalledCommand))
        #expect(
            VirtualMachineHandle.rosettaArguments(
                FakePlatform(answer: .notInstalled, translationIsPartOfMacOS: true))
                == .missing(.notInstalled))
        #expect(
            VirtualMachineHandle.rosettaArguments(
                FakePlatform(answer: .notSupported, translationIsPartOfMacOS: false))
                == .missing(.notSupported))
        // The hidden option: not installed, with the Mac's own macOS case.
        let platform = NotInstalledRosettaPlatform(
            base: FakePlatform(answer: .installed, translationIsPartOfMacOS: true))
        #expect(platform.availability() == .notInstalled)
        #expect(VirtualMachineHandle.rosettaArguments(platform) == .missing(.notInstalled))
    }

    @Test func attachesTheShareOnlyWithIt() {
        let base = MachineConfigurationTests.base
        let metadata = MachineConfigurationTests.metadata
        let attached = VirtualMachineHandle.distributionConfiguration(
            base, disk: URL(filePath: "/d"), metadata: metadata, macHome: nil,
            rosetta: .shareAttached)
        #expect(attached.rosettaShareTag == "maw-rosetta")
        #expect(attached.commandLine.contains(" maw.rosetta=maw-rosetta maw.distro=Ubuntu-24.04"))

        let missing = VirtualMachineHandle.distributionConfiguration(
            base, disk: URL(filePath: "/d"), metadata: metadata, macHome: nil,
            rosetta: .missing(.shareFailed))
        #expect(missing.rosettaShareTag == nil)
        #expect(missing.commandLine.contains(" maw.rosetta-missing=share-failed maw.distro="))
        #expect(!missing.commandLine.contains("maw.rosetta="))

        // mawd serve --without-rosetta, and every machine that is not a distribution's.
        let none = VirtualMachineHandle.distributionConfiguration(
            base, disk: URL(filePath: "/d"), metadata: metadata, macHome: nil)
        #expect(none.rosettaShareTag == nil)
        #expect(!none.commandLine.contains("maw.rosetta"))
        #expect(!none.commandLine.contains("maw.distro"))
        #expect(base.rosettaShareTag == nil)
    }

    // MARK: A start that fails with the share (decision 6)

    @Test func keepsTheShareWhenTheStartSucceeds() async throws {
        let failures = RosettaFailures()
        failures.record(Self.name)
        let withShare = FakeMachine(machine: Self.machine)
        let without = FakeMachine(machine: Self.machine)
        let handle = try RosettaFallbackHandle(
            machine: Self.machine, name: Self.name, withShare: { withShare },
            withoutShare: { without }, failures: failures, log: LogLines().log)
        try await handle.start()
        #expect(withShare.startCalls == 1)
        #expect(without.startCalls == 0)
        #expect(failures.all.isEmpty)
        #expect(handle.kernelRelease == "6.18.57-maw")
    }

    @Test func startsAgainWithoutTheShareAndRecordsIt() async throws {
        let failures = RosettaFailures()
        let lines = LogLines()
        let withShare = FakeMachine(
            machine: Self.machine, startError: .vmStartFailed(reason: "the Rosetta device"))
        let without = FakeMachine(machine: Self.machine)
        let handle = try RosettaFallbackHandle(
            machine: Self.machine, name: Self.name, withShare: { withShare },
            withoutShare: { without }, failures: failures, log: lines.log)
        try await handle.start()
        #expect(withShare.startCalls == 1)
        #expect(without.startCalls == 1)
        #expect(failures.all == [Self.name])
        #expect(lines.count(containing: "could not start with Rosetta's share") == 1)
        #expect(lines.count(containing: "started without Rosetta's share") == 1)
        _ = try await handle.openSessionConnection()
        #expect(without.connections == 1)
        #expect(withShare.connections == 0)
    }

    @Test func reportsBothErrorsAndRecordsNothingWhenBothStartsFail() async throws {
        let failures = RosettaFailures()
        let withShare = FakeMachine(
            machine: Self.machine, startError: .vmStartFailed(reason: "first"))
        let without = FakeMachine(
            machine: Self.machine, startError: .vmStartFailed(reason: "second"))
        let handle = try RosettaFallbackHandle(
            machine: Self.machine, name: Self.name, withShare: { withShare },
            withoutShare: { without }, failures: failures, log: LogLines().log)
        await #expect {
            try await handle.start()
        } throws: { error in
            let text = "\(error)"
            return text.contains("first") && text.contains("second")
        }
        #expect(failures.all.isEmpty)
    }

    /// The same failure with the share and without it, as of a disk that fails its check, is
    /// that error itself, with its message and suggested fix.
    @Test func reportsTheSameErrorOnceAndRecordsNothing() async throws {
        let failures = RosettaFailures()
        let error = MawError.vmStartFailed(reason: "the disk")
        let handle = try RosettaFallbackHandle(
            machine: Self.machine, name: Self.name,
            withShare: { FakeMachine(machine: Self.machine, startError: error) },
            withoutShare: { FakeMachine(machine: Self.machine, startError: error) },
            failures: failures, log: LogLines().log)
        await #expect(throws: error) {
            try await handle.start()
        }
        #expect(failures.all.isEmpty)
    }

    @Test func startsWithoutTheShareWhenItCannotBeConfigured() async throws {
        let failures = RosettaFailures()
        let without = FakeMachine(machine: Self.machine)
        let handle = try RosettaFallbackHandle(
            machine: Self.machine, name: Self.name,
            withShare: { () throws(MawError) in
                throw .invalidVMConfiguration(reason: "Rosetta's share cannot be created")
            },
            withoutShare: { without }, failures: failures, log: LogLines().log)
        #expect(handle.cpuCount == without.cpuCount)
        try await handle.start()
        #expect(without.startCalls == 1)
        #expect(failures.all == [Self.name])
    }

    @Test func throwsBothErrorsWhenNeitherCanBeConfigured() {
        #expect {
            _ = try RosettaFallbackHandle(
                machine: Self.machine, name: Self.name,
                withShare: { () throws(MawError) in throw .invalidVMConfiguration(reason: "first")
                },
                withoutShare: { () throws(MawError) in
                    throw .invalidVMConfiguration(reason: "second")
                },
                failures: RosettaFailures(), log: LogLines().log)
        } throws: { error in
            "\(error)".contains("first") && "\(error)".contains("second")
        }
    }
}
