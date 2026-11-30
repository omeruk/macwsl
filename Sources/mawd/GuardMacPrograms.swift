import ArgumentParser
import Darwin
import MawDaemonKit

/// `mawd guard-mac-programs`: the guard that ends the daemon's Mac programs once the daemon
/// has exited, however it exited (docs/daemon.md, "Mac programs from Linux"). The daemon starts
/// it; it is not for people to run.
struct GuardMacPrograms: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: MacProgramGuard.subcommand,
        abstract: "Ends the daemon's Mac programs when the daemon exits (started by the daemon).",
        shouldDisplay: false
    )

    func run() throws {
        MacProgramGuard.run(input: STDIN_FILENO)
    }
}
