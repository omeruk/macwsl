import Foundation
import MawClient
import MawCore
import MawDaemonKit
import MawXPC

/// What `mawd install` and `mawd uninstall` ask of launchd: `Launchctl` in the program.
protocol Launchd: Sendable {
    func isLoaded(_ label: String) throws(MawError) -> Bool
    func bootstrap(_ plist: URL) throws(MawError)
    func bootout(_ label: String) throws(MawError)
    func waitUntilRemoved(_ label: String) async throws(MawError)
}

/// The daemon that runs under a label: `DaemonClient` in the program.
protocol RunningDaemon: Sendable {
    /// Whether it runs, judged by its lock, without starting it.
    func isRunning(label: String, paths: MawPaths) -> Bool
    /// Connects and asks it to stop its distributions, within `StopLimits.daemonAnswer`.
    func shutDown(label: String, paths: MawPaths, force: Bool) async throws(MawError)
        -> ShutdownSummary
}

struct SystemLaunchd: Launchd {
    func isLoaded(_ label: String) throws(MawError) -> Bool { try Launchctl.isLoaded(label) }
    func bootstrap(_ plist: URL) throws(MawError) { try Launchctl.bootstrap(plist) }
    func bootout(_ label: String) throws(MawError) { try Launchctl.bootout(label) }
    func waitUntilRemoved(_ label: String) async throws(MawError) {
        try await Launchctl.waitUntilRemoved(label)
    }
}

struct ConnectedDaemon: RunningDaemon {
    func isRunning(label: String, paths: MawPaths) -> Bool {
        DaemonClient.isRunning(label: label, paths: paths)
    }

    func shutDown(label: String, paths: MawPaths, force: Bool) async throws(MawError)
        -> ShutdownSummary
    {
        try await DaemonClient.shutDown(
            label: label, paths: paths, force: force, within: StopLimits.daemonAnswer,
            clock: SuspendingClock(), notes: { FileHandle.standardError.write(Data($0.utf8)) })
    }
}

/// The steps of `mawd install` and `mawd uninstall`, with launchd, the running daemon, the
/// home directory, and the output given, so that the unit tests can run them.
struct DaemonRegistration: Sendable {
    let label: String
    let paths: MawPaths
    var launchd: any Launchd = SystemLaunchd()
    var daemon: any RunningDaemon = ConnectedDaemon()
    var print: @Sendable (String) -> Void = { Swift.print($0) }

    /// Writes the agent's plist and loads it, replacing a loaded one. Returns whether it
    /// replaced one. A loaded daemon that runs is asked first, before anything is written.
    func install(_ agent: LaunchAgent, force: Bool) async throws(MawError) -> Bool {
        let replaced = try launchd.isLoaded(label)
        var stopped = false
        if replaced,
            let summary = try await stopDistributions(command: "mawd install", force: force)
        {
            print(Self.describe(summary))
            stopped = true
        }
        let plist = paths.launchAgentFile(label: label)
        do {
            try FileManager.default.createDirectory(
                at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: agent.logDirectory, withIntermediateDirectories: true)
            try agent.propertyListData().write(to: plist, options: .atomic)
        } catch let error as MawError {
            // The running daemon has stopped its distributions by now; the error says so.
            guard stopped, case .launchAgentFailed(let reason) = error else { throw error }
            throw .launchAgentFailed(reason: reason + Self.stoppedNote)
        } catch {
            throw .launchAgentFailed(
                reason: "\(plist.path(percentEncoded: false)) could not be written: \(error)"
                    + (stopped ? Self.stoppedNote : ""))
        }

        if replaced {
            // The daemon receives SIGTERM and stops its machines cleanly first. launchd keeps
            // the job until the daemon has exited, and refuses to load it again before that.
            try launchd.bootout(label)
            try await launchd.waitUntilRemoved(label)
        }
        try launchd.bootstrap(plist)
        return replaced
    }

    /// Ends the error of a failed write after the running daemon's shutdown.
    static let stoppedNote = "; the running daemon had stopped its distributions"

    /// Stops the daemon's machines, unloads its agent, and removes its plist and lock file. A
    /// loaded daemon that runs is asked first, before anything changes.
    func uninstall(force: Bool) async throws(MawError) {
        let loaded = try launchd.isLoaded(label)
        if loaded,
            let summary = try await stopDistributions(command: "mawd uninstall", force: force)
        {
            print(Self.describe(summary))
        }
        let plist = paths.launchAgentFile(label: label)
        let exists = FileManager.default.fileExists(atPath: plist.path(percentEncoded: false))
        guard loaded || exists else {
            print("\(label) is not installed.")
            return
        }

        if loaded {
            try launchd.bootout(label)
            try await launchd.waitUntilRemoved(label)
        }
        // The kernel releases the lock when the daemon exits, which has happened by the time
        // launchd has removed the job.
        let lock = paths.daemonLockFile(label: label)
        let deadline = ContinuousClock.now + .seconds(5)
        while DaemonLock.isHeld(at: lock) && ContinuousClock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                break
            }
        }
        if !DaemonLock.isHeld(at: lock) {
            try? FileManager.default.removeItem(at: lock)
        }
        if exists {
            do {
                try FileManager.default.removeItem(at: plist)
            } catch {
                throw .launchAgentFailed(
                    reason: "\(plist.path(percentEncoded: false)) could not be removed: \(error)")
            }
        }
        print("Removed \(label).")
    }

    /// Asks the daemon, if it runs, to stop its distributions, as `maw --shutdown` does, and
    /// returns its answer; `nil` if it does not run. Its refusal, or without `force` any failure
    /// to ask it, ends the command before it writes a file or unloads the agent
    /// (docs/decisions/0031-stopping-a-busy-guest.md, decision 10). With `force`, a daemon that
    /// cannot be asked, or does not answer in time, is left to launchd's SIGTERM.
    private func stopDistributions(command: String, force: Bool) async throws(MawError)
        -> ShutdownSummary?
    {
        guard daemon.isRunning(label: label, paths: paths) else { return nil }
        do throws(MawError) {
            return try await daemon.shutDown(label: label, paths: paths, force: force)
        } catch {
            switch error {
            case .stopRefused:
                throw error
            case .clientSignatureRejected:
                // This mawd cannot ask: its own signature is the fix, not a forced stop.
                guard force else { throw error }
            case .daemonStopUnanswered, .daemonConnectionLost:
                // The daemon had the request and may have stopped distributions, or still be
                // stopping them, so the command does not claim that it could not ask.
                guard force else { throw error }
                print("The daemon did not answer its shutdown; launchd stops it.")
                return nil
            default:
                guard force else {
                    throw .daemonNotAsked(command: command, reason: error.description)
                }
            }
            print("The daemon could not be asked to stop its machines; launchd stops it.")
            return nil
        }
    }

    static func describe(_ summary: ShutdownSummary) -> String {
        switch summary.stoppedMachines.count {
        case 0: "No virtual machine was running."
        case 1: "Stopped 1 virtual machine."
        case let count: "Stopped \(count) virtual machines."
        }
    }
}
