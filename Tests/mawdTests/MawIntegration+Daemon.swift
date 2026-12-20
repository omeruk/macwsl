import Foundation
import MawDaemonKit
import MawXPC
import Testing

/// Registering the test daemon again, for the measurements that need `mawd serve` options which
/// `mawd install` does not accept. Both act only on the test daemon's label, which `MawIntegration`
/// requires to differ from `dev.maw.mawd`.
extension MawIntegration {
    /// Registers the test daemon again with `mawd serve` options that `mawd install` does not
    /// accept: the plist that `mawd install` would write, with `options` added. The daemon
    /// restarts. Without `machineIdleTimeout`, the settings file's `vmIdleTimeout` applies.
    /// `allowsSimulatedSleep` is false only for the test of the refusal.
    func registerDaemon(
        _ options: [String], machineIdleTimeout: Int?? = .none, allowsSimulatedSleep: Bool = true,
        clockCheckInterval: Int? = nil
    ) async throws {
        let mawd = try #require(Self.environment["MAWD_PATH"])
        let agent = LaunchAgent(
            label: label, program: mawd, logDirectory: logDirectory,
            machineIdleTimeout: machineIdleTimeout ?? self.machineIdleTimeout,
            imageCacheDirectory: imageCache, settingsFile: settingsFile,
            kernelDirectory: Self.testKernelDirectory, allowsSimulatedSleep: allowsSimulatedSleep,
            clockCheckInterval: clockCheckInterval)
        var list = agent.propertyList
        // Always with the test pasteboard, the recording opener, and the session file, so that
        // no registration of the test daemon reaches the owner's clipboard or opens anything
        // (docs/decisions/0026-clipboard-and-open.md, decision 8).
        list["ProgramArguments"] = agent.arguments + options + builtInOptions
        let plist = paths.launchAgentFile(label: label)
        try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
            .write(to: plist, options: .atomic)
        try Launchctl.bootout(label)
        try await Launchctl.waitUntilRemoved(label)
        try Launchctl.bootstrap(plist)
    }

    /// Where scripts/integration-test.sh found the guest files for this run
    /// (`MAW_TEST_KERNEL_DIRECTORY`), or `nil` for the installed ones.
    static var testKernelDirectory: URL? {
        environment["MAW_TEST_KERNEL_DIRECTORY"].flatMap {
            $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory)
        }
    }

    /// The guest files that the test daemon uses.
    var kernelDirectory: URL { Self.testKernelDirectory ?? paths.kernelDirectory }

    /// `option`, `--kernel-directory` for `mawd install` and `--kernel-dir` for
    /// `mawd debug-boot`, with that directory; nothing for the installed files.
    static func kernelDirectoryOptions(_ option: String) -> [String] {
        testKernelDirectory.map { [option, $0.path(percentEncoded: false)] } ?? []
    }

    /// The test daemon's settings file, in place of `~/.mawconfig`, in the run's log directory
    /// (docs/decisions/0029-settings.md, decision 9).
    var settingsFile: URL { logDirectory.appending(path: "settings") }

    /// The test daemon's pasteboard, of a name of this run's own.
    var pasteboardName: String { "dev.maw.integration-test.\(prefix)" }
    /// Where the test daemon records what it is asked to open; in the run's log directory.
    var openerRecord: URL { logDirectory.appending(path: "opener-record.jsonl") }
    /// The word that the test daemon reads as the owner's session.
    var sessionStateFile: URL { logDirectory.appending(path: "session-state") }

    var builtInOptions: [String] {
        [
            "--pasteboard-name", pasteboardName,
            "--opener-record", openerRecord.path(percentEncoded: false),
            "--session-state-file", sessionStateFile.path(percentEncoded: false),
        ]
    }

    /// The arguments of `mawd install` with which scripts/integration-test.sh registers the
    /// test daemon, under its label, given explicitly, without the script's `--force`.
    var installArguments: [String] {
        [
            "install", "--label", label, "--log-directory",
            logDirectory.path(percentEncoded: false), "--machine-idle-timeout",
            String(machineIdleTimeout), "--image-cache-directory",
            imageCache.path(percentEncoded: false), "--settings-file",
            settingsFile.path(percentEncoded: false), "--allow-simulated-sleep",
        ] + Self.kernelDirectoryOptions("--kernel-directory")
    }

    /// Registers the test daemon again as scripts/integration-test.sh does.
    func reinstallDaemon() throws {
        let install = Process()
        install.executableURL = URL(filePath: try #require(Self.environment["MAWD_PATH"]))
        install.arguments = installArguments + ["--force"]
        try install.run()
        install.waitUntilExit()
        try #require(install.terminationStatus == 0, "mawd install failed")
    }
}
