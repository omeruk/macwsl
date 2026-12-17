#if os(macOS)
    import Foundation
    import MawCore
    import MawXPC

    /// The per-user LaunchAgent that runs `mawd serve` on demand. `mawd install` writes it to
    /// `~/Library/LaunchAgents/<label>.plist` (docs/decisions/0011-launchctl-registration.md).
    public struct LaunchAgent: Equatable, Sendable {
        /// The launchd label, which also names the Mach service.
        public var label: String
        /// The absolute path of the `mawd` executable.
        public var program: String
        /// Where `mawd.log` and the console logs go.
        public var logDirectory: URL
        /// For the integration tests: a shorter machine idle timeout, in seconds.
        public var machineIdleTimeout: Int?
        /// For the integration tests: a shorter daemon idle timeout, in seconds.
        public var daemonIdleTimeout: Int?
        /// Another image cache, for the integration tests. `nil` is
        /// `~/Library/Caches/maw/images`.
        public var imageCacheDirectory: URL?
        /// The settings file of a test daemon (docs/decisions/0029-settings.md, decision 9).
        public var settingsFile: URL?
        /// The directory that a test daemon shares as the home directory (decision 14).
        public var macShareHome: URL?
        /// The guest files of a test daemon, in place of the installed ones
        /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 12).
        public var kernelDirectory: URL?
        /// For a test daemon: it carries out simulated sleeps
        /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 17).
        public var allowsSimulatedSleep: Bool
        /// For a test daemon: the seconds between the checks of the guests' clocks
        /// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 19).
        public var clockCheckInterval: Int?

        public init(
            label: String = DaemonInterface.defaultLabel, program: String,
            logDirectory: URL = MawPaths().logsDirectory, machineIdleTimeout: Int? = nil,
            daemonIdleTimeout: Int? = nil, imageCacheDirectory: URL? = nil,
            settingsFile: URL? = nil, macShareHome: URL? = nil, kernelDirectory: URL? = nil,
            allowsSimulatedSleep: Bool = false, clockCheckInterval: Int? = nil
        ) {
            self.clockCheckInterval = clockCheckInterval
            self.allowsSimulatedSleep = allowsSimulatedSleep
            self.kernelDirectory = kernelDirectory
            self.macShareHome = macShareHome
            self.label = label
            self.program = program
            self.logDirectory = logDirectory
            self.machineIdleTimeout = machineIdleTimeout
            self.daemonIdleTimeout = daemonIdleTimeout
            self.imageCacheDirectory = imageCacheDirectory
            self.settingsFile = settingsFile
        }

        /// `mawd serve`, with the options that differ from the defaults.
        public var arguments: [String] {
            var arguments = [program, "serve"]
            if label != DaemonInterface.defaultLabel {
                arguments += ["--label", label]
            }
            if logDirectory.standardizedFileURL != MawPaths().logsDirectory.standardizedFileURL {
                arguments += ["--log-directory", logDirectory.path(percentEncoded: false)]
            }
            if let machineIdleTimeout {
                arguments += ["--machine-idle-timeout", String(machineIdleTimeout)]
            }
            if let daemonIdleTimeout {
                arguments += ["--daemon-idle-timeout", String(daemonIdleTimeout)]
            }
            if let imageCacheDirectory {
                arguments += [
                    "--image-cache-directory", imageCacheDirectory.path(percentEncoded: false),
                ]
            }
            if let settingsFile {
                arguments += ["--settings-file", settingsFile.path(percentEncoded: false)]
            }
            if let macShareHome {
                arguments += ["--mac-share-home", macShareHome.path(percentEncoded: false)]
            }
            if let kernelDirectory {
                arguments += ["--kernel-directory", kernelDirectory.path(percentEncoded: false)]
            }
            if allowsSimulatedSleep {
                arguments.append("--allow-simulated-sleep")
            }
            if let clockCheckInterval {
                arguments += ["--clock-check-interval", String(clockCheckInterval)]
            }
            return arguments
        }

        public var logFile: URL {
            logDirectory.appending(
                path: "\(MawPaths.daemonLogName).log", directoryHint: .notDirectory)
        }

        /// The property list. launchd starts the program when a client connects to the Mach
        /// service, not at load (`RunAtLoad` is absent), and does not restart it when it exits
        /// (`KeepAlive` is absent): an idle daemon exits, and the next connection starts it.
        public var propertyList: [String: Any] {
            [
                "Label": label,
                "ProgramArguments": arguments,
                "MachServices": [label: true],
                "ProcessType": "Interactive",
                // Without it, launchd ends the daemon before a slow distribution has stopped.
                "ExitTimeOut": Int(StopLimits.daemonExit.components.seconds),
                "StandardOutPath": logFile.path(percentEncoded: false),
                "StandardErrorPath": logFile.path(percentEncoded: false),
            ]
        }

        /// The property list as XML, with keys in sorted order.
        public func propertyListData() throws(MawError) -> Data {
            do {
                return try PropertyListSerialization.data(
                    fromPropertyList: propertyList, format: .xml, options: 0)
            } catch {
                throw .launchAgentFailed(reason: "the property list could not be written: \(error)")
            }
        }
    }
#endif
