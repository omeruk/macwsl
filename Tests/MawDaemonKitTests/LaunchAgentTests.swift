import Foundation
import MawCore
import MawDaemonKit
import Testing

@Suite struct LaunchAgentTests {
    @Test func writesTheExpectedPropertyList() throws {
        let home = MawPaths().homeDirectory.path(percentEncoded: false)
        let agent = LaunchAgent(program: "/Users/me/maw/.build/debug/mawd")
        let expected = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
            \t<key>ExitTimeOut</key>
            \t<integer>110</integer>
            \t<key>Label</key>
            \t<string>dev.maw.mawd</string>
            \t<key>MachServices</key>
            \t<dict>
            \t\t<key>dev.maw.mawd</key>
            \t\t<true/>
            \t</dict>
            \t<key>ProcessType</key>
            \t<string>Interactive</string>
            \t<key>ProgramArguments</key>
            \t<array>
            \t\t<string>/Users/me/maw/.build/debug/mawd</string>
            \t\t<string>serve</string>
            \t</array>
            \t<key>StandardErrorPath</key>
            \t<string>\(home)Library/Logs/maw/mawd.log</string>
            \t<key>StandardOutPath</key>
            \t<string>\(home)Library/Logs/maw/mawd.log</string>
            </dict>
            </plist>

            """
        #expect(String(decoding: try agent.propertyListData(), as: UTF8.self) == expected)
    }

    @Test func passesNonDefaultSettingsToServe() {
        let agent = LaunchAgent(
            label: "dev.maw.mawd.integration-test", program: "/tmp/mawd",
            logDirectory: URL(filePath: "/tmp/logs", directoryHint: .isDirectory),
            machineIdleTimeout: 3, daemonIdleTimeout: 30,
            settingsFile: URL(filePath: "/tmp/logs/settings"),
            macShareHome: URL(filePath: "/tmp/logs/home"),
            kernelDirectory: URL(filePath: "/tmp/kernel", directoryHint: .isDirectory))
        #expect(
            agent.arguments == [
                "/tmp/mawd", "serve", "--label", "dev.maw.mawd.integration-test",
                "--log-directory", "/tmp/logs/", "--machine-idle-timeout", "3",
                "--daemon-idle-timeout", "30", "--settings-file", "/tmp/logs/settings",
                "--mac-share-home", "/tmp/logs/home", "--kernel-directory", "/tmp/kernel/",
            ])
        let services = agent.propertyList["MachServices"] as? [String: Bool]
        #expect(services == ["dev.maw.mawd.integration-test": true])
        #expect(agent.propertyList["StandardErrorPath"] as? String == "/tmp/logs/mawd.log")
    }

    /// A test daemon registered with `--allow-simulated-sleep` gets it in its arguments; no other
    /// daemon does.
    @Test func passesTheSimulatedSleepOnlyWhenAllowed() {
        let allowed = LaunchAgent(
            label: "dev.maw.mawd.integration-test", program: "/tmp/mawd",
            allowsSimulatedSleep: true)
        #expect(allowed.arguments.last == "--allow-simulated-sleep")
        let plain = LaunchAgent(label: "dev.maw.mawd.integration-test", program: "/tmp/mawd")
        #expect(!plain.arguments.contains("--allow-simulated-sleep"))
    }

    /// A test daemon registered with `--clock-check-interval` gets it in its arguments; no other
    /// daemon does.
    @Test func passesTheClockCheckIntervalOnlyWhenGiven() {
        let given = LaunchAgent(
            label: "dev.maw.mawd.integration-test", program: "/tmp/mawd", clockCheckInterval: 2)
        #expect(given.arguments.suffix(2) == ["--clock-check-interval", "2"])
        let plain = LaunchAgent(label: "dev.maw.mawd.integration-test", program: "/tmp/mawd")
        #expect(!plain.arguments.contains("--clock-check-interval"))
    }

    /// `--sample-interval-ms` and `--sample-with-info` are for the measurements only; no plist
    /// that `mawd install` writes carries them.
    @Test func neverPassesTheMeasurementOptions() {
        let agent = LaunchAgent(
            label: "dev.maw.mawd.integration-test", program: "/tmp/mawd",
            logDirectory: URL(filePath: "/tmp/logs", directoryHint: .isDirectory),
            machineIdleTimeout: 3, daemonIdleTimeout: 30,
            imageCacheDirectory: URL(filePath: "/tmp/images", directoryHint: .isDirectory))
        let arguments = agent.propertyList["ProgramArguments"] as? [String]
        #expect(arguments == agent.arguments)
        #expect(arguments?.contains { $0.hasPrefix("--sample") } == false)
    }

    @Test func neitherRunsAtLoadNorStaysAlive() {
        let list = LaunchAgent(program: "/tmp/mawd").propertyList
        #expect(list["RunAtLoad"] == nil)
        #expect(list["KeepAlive"] == nil)
    }
}
