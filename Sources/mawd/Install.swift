import ArgumentParser
import Foundation
import MawClient
import MawCore
import MawDaemonKit
import MawVirtualization
import MawXPC

/// `mawd install`: registers the daemon with launchd, for development builds.
/// docs/decisions/0011-launchctl-registration.md explains why this is not `SMAppService` yet.
struct Install: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Register this mawd with launchd as the maw daemon.",
        discussion: """
            Writes ~/Library/LaunchAgents/dev.maw.mawd.plist, which runs this executable with \
            "serve" when maw connects, and loads it with launchctl bootstrap. If the agent is \
            already loaded, it is replaced and the daemon restarts, so that a rebuilt mawd takes \
            effect. The daemon's output goes to ~/Library/Logs/maw/mawd.log.

            Sign the build with scripts/sign-dev.sh first: the daemon needs the virtualization \
            entitlement, and maw must be signed for the daemon to accept it.
            """
    )

    @OptionGroup var settings: DaemonSettings

    @Flag(
        help: ArgumentHelp(
            "Replace a running daemon even if a distribution is busy or the daemon cannot be "
                + "asked.",
            discussion: "Its distributions are stopped, which can leave packages half-installed."))
    var force = false

    func run() async throws {
        guard let program = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw MawError.launchAgentFailed(reason: "the path of this executable is unknown")
        }
        let agent = LaunchAgent(
            label: settings.label, program: program.path(percentEncoded: false),
            logDirectory: settings.logDirectoryURL,
            machineIdleTimeout: settings.machineIdleTimeout,
            daemonIdleTimeout: settings.daemonIdleTimeout,
            imageCacheDirectory: settings.imageCacheDirectoryOverride,
            settingsFile: settings.settingsFileURL, macShareHome: settings.macShareHomeURL,
            kernelDirectory: settings.kernelDirectoryOverride,
            allowsSimulatedSleep: settings.allowSimulatedSleep,
            clockCheckInterval: settings.clockCheckInterval)
        let replaced = try await DaemonRegistration(label: settings.label, paths: MawPaths())
            .install(agent, force: force)

        print(
            replaced
                ? "Replaced \(settings.label); the daemon restarts when maw next connects."
                : "Registered \(settings.label); launchd starts the daemon when maw connects.")
        print("Program: \(program.path(percentEncoded: false)) serve")
        print("Log: \(agent.logFile.path(percentEncoded: false))")
        if !VirtualizationErrors.processHasEntitlement() {
            print(
                "warning: this mawd is not signed with the virtualization entitlement, so "
                    + "sessions will fail. Run scripts/sign-dev.sh, then mawd install again.")
        }
    }
}

/// `mawd uninstall`: stops the daemon's machines and removes its LaunchAgent.
struct Uninstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Stop the maw daemon and remove it from launchd.",
        discussion: """
            Stops every virtual machine cleanly, unloads the LaunchAgent with launchctl \
            bootout, and removes its plist and the daemon's lock file. The logs in \
            ~/Library/Logs/maw are kept.
            """
    )

    @Option(help: .hidden)
    var label = DaemonInterface.defaultLabel

    @Flag(
        help: ArgumentHelp(
            "Remove a running daemon even if a distribution is busy or the daemon cannot be "
                + "asked.",
            discussion: "Its distributions are stopped, which can leave packages half-installed."))
    var force = false

    func run() async throws {
        try await DaemonRegistration(label: label, paths: MawPaths()).uninstall(force: force)
    }
}
