import ArgumentParser
import MawCore
import Testing

@testable import maw

/// Parses `arguments` exactly as `Maw.main()` does and returns the resolved action.
func action(_ arguments: String...) throws -> Action {
    try Maw.parse(ArgumentNormalizer.normalize(arguments)).resolveAction()
}

func distro(_ name: String) throws -> DistroName {
    try DistroName(name)
}

@Suite struct ParsingTests {
    // MARK: Shell and commands

    @Test func opensAShellWithNoArguments() throws {
        #expect(try action() == .shell(Session()))
    }

    @Test func opensAShellWithSessionOptions() throws {
        #expect(
            try action("-d", "Ubuntu", "-u", "root", "--cd", "~")
                == .shell(Session(distro: distro("Ubuntu"), user: "root", directory: "~")))
        #expect(
            try action("--distribution", "Ubuntu", "--user", "root")
                == .shell(Session(distro: distro("Ubuntu"), user: "root")))
    }

    @Test func runsACommandAfterTheTerminator() throws {
        #expect(try action("--", "ls", "-la") == .run(["ls", "-la"], Session()))
    }

    @Test func runsABareCommand() throws {
        #expect(try action("ls", "-la") == .run(["ls", "-la"], Session()))
    }

    @Test func runsABareCommandWithSessionOptions() throws {
        #expect(
            try action("-d", "Ubuntu", "-u", "root", "ls", "-la")
                == .run(["ls", "-la"], Session(distro: distro("Ubuntu"), user: "root")))
    }

    @Test func passesOptionLikeArgumentsToBareCommands() throws {
        #expect(
            try action("ls", "--shutdown", "-v") == .run(["ls", "--shutdown", "-v"], Session()))
    }

    @Test func execsACommandWithoutAShell() throws {
        #expect(try action("-e", "uname", "-a") == .exec(["uname", "-a"], Session()))
        #expect(try action("--exec", "uname") == .exec(["uname"], Session()))
    }

    @Test func keepsDashVAsAnArgumentToExec() throws {
        #expect(try action("-e", "grep", "-v", "foo") == .exec(["grep", "-v", "foo"], Session()))
    }

    @Test func keepsTerminatorsInsideAnExecCommand() throws {
        #expect(try action("-e", "ls", "--", "-x") == .exec(["ls", "--", "-x"], Session()))
        #expect(try action("-e", "--", "ls") == .exec(["ls"], Session()))
    }

    @Test func execsWithSessionOptions() throws {
        #expect(
            try action("-d", "Ubuntu", "--cd", "/tmp", "-e", "pwd")
                == .exec(["pwd"], Session(distro: distro("Ubuntu"), directory: "/tmp")))
    }

    // MARK: Install

    @Test func installsTheRecommendedDistribution() throws {
        #expect(try action("--install") == .install(InstallOptions()))
    }

    @Test func installsANamedDistribution() throws {
        #expect(
            try action("--install", "Ubuntu-24.04")
                == .install(InstallOptions(distro: distro("Ubuntu-24.04"))))
        #expect(
            try action("--install", "-d", "Ubuntu")
                == .install(InstallOptions(distro: distro("Ubuntu"))))
        #expect(
            try action("-d", "Ubuntu", "--install")
                == .install(InstallOptions(distro: distro("Ubuntu"))))
    }

    @Test func installsUnderAnotherNameForAGivenUser() throws {
        #expect(
            try action("--install", "Ubuntu", "--name", "Work", "-u", "ayse")
                == .install(
                    InstallOptions(distro: distro("Ubuntu"), name: distro("Work"), user: "ayse")))
    }

    // MARK: List

    @Test(arguments: [["-l"], ["--list"]])
    func lists(_ arguments: [String]) throws {
        #expect(try action(arguments) == .list(.installed(ListOptions())))
    }

    @Test(arguments: [["-l", "-v"], ["--list", "--verbose"], ["-l", "--verbose"], ["-lv"]])
    func listsVerbosely(_ arguments: [String]) throws {
        #expect(try action(arguments) == .list(.installed(ListOptions(verbose: true))))
    }

    @Test(arguments: [["-l", "--running"], ["--list", "--running"], ["--running", "-l"]])
    func listsTheRunningDistributions(_ arguments: [String]) throws {
        #expect(try action(arguments) == .list(.installed(ListOptions(running: true))))
    }

    @Test(arguments: [["-l", "-q"], ["--list", "--quiet"], ["-lq"], ["-q", "-l"], ["-ql"]])
    func listsNamesOnly(_ arguments: [String]) throws {
        #expect(try action(arguments) == .list(.installed(ListOptions(quiet: true))))
    }

    @Test(arguments: [
        ["-l", "--running", "-v"], ["-l", "--running", "--verbose"], ["-lv", "--running"],
        ["--running", "-l", "-v"], ["-l", "-v", "--running"],
    ])
    func listsTheRunningDistributionsVerbosely(_ arguments: [String]) throws {
        #expect(
            try action(arguments) == .list(.installed(ListOptions(verbose: true, running: true))))
    }

    @Test(arguments: [
        ["-l", "--running", "-q"], ["-l", "--running", "--quiet"], ["-lq", "--running"],
        ["--running", "-q", "-l"],
    ])
    func listsTheNamesOfTheRunningDistributions(_ arguments: [String]) throws {
        #expect(
            try action(arguments) == .list(.installed(ListOptions(running: true, quiet: true))))
    }

    @Test(arguments: [["-l", "-o"], ["--list", "--online"]])
    func listsOnline(_ arguments: [String]) throws {
        #expect(try action(arguments) == .list(.online))
    }

    @Test func namesEachListingAsItWasRequested() {
        #expect(ListOptions().displayName == "--list")
        #expect(ListOptions(verbose: true).displayName == "--list --verbose")
        #expect(
            ListOptions(running: true, quiet: true).displayName == "--list --running --quiet")
        #expect(
            ListOptions(verbose: true, running: true).displayName == "--list --running --verbose")
    }

    // MARK: Management

    @Test func setsTheDefault() throws {
        #expect(try action("-s", "Ubuntu") == .setDefault(distro("Ubuntu")))
        #expect(try action("--set-default", "Ubuntu") == .setDefault(distro("Ubuntu")))
        #expect(try action("--set-default=Ubuntu") == .setDefault(distro("Ubuntu")))
    }

    @Test func terminates() throws {
        #expect(try action("-t", "Ubuntu") == .terminate(distro("Ubuntu")))
        #expect(try action("--terminate", "Ubuntu") == .terminate(distro("Ubuntu")))
        #expect(try action("--terminate=Ubuntu") == .terminate(distro("Ubuntu")))
    }

    /// The value of `-s` and `-t` is a name, even when it is spelled like an option.
    @Test func readsTheNameAfterSetDefaultAndTerminateUnexamined() throws {
        #expect(try action("-t", "q") == .terminate(distro("q")))
        #expect(try action("-s", "v") == .setDefault(distro("v")))
    }

    @Test func shutsDown() throws {
        #expect(try action("--shutdown") == .shutdown(force: false))
    }

    /// `--force` stops a busy distribution, before or after the action.
    @Test func stopsByForce() throws {
        #expect(try action("--shutdown", "--force") == .shutdown(force: true))
        #expect(try action("--force", "--shutdown") == .shutdown(force: true))
        #expect(try action("-t", "Ubuntu", "--force") == .terminate(distro("Ubuntu"), force: true))
        #expect(
            try action("--force", "--terminate", "Ubuntu")
                == .terminate(distro("Ubuntu"), force: true))
        #expect(try action("-t", "Ubuntu") == .terminate(distro("Ubuntu"), force: false))
    }

    @Test func exports() throws {
        #expect(
            try action("--export", "Ubuntu", "ubuntu.tar")
                == .export(distro("Ubuntu"), file: "ubuntu.tar", format: .tar))
        #expect(
            try action("--export", "Ubuntu", "-")
                == .export(distro("Ubuntu"), file: "-", format: .tar))
    }

    /// Without --format, the file's name chooses, as tar -a does; a --format that is given wins,
    /// before or after the operands.
    @Test func choosesTheFormatOfAnExport() throws {
        #expect(
            try action("--export", "Ubuntu", "u.TGZ")
                == .export(distro("Ubuntu"), file: "u.TGZ", format: .tarGzip))
        #expect(
            try action("--export", "Ubuntu", "u.xz")
                == .export(distro("Ubuntu"), file: "u.xz", format: .tarXz))
        #expect(
            try action("--export", "Ubuntu", "u.tar.gz", "--format", "tar")
                == .export(distro("Ubuntu"), file: "u.tar.gz", format: .tar))
        #expect(
            try action("--format", "tar.xz", "--export", "Ubuntu", "-")
                == .export(distro("Ubuntu"), file: "-", format: .tarXz))
        #expect(
            try action("--export", "Ubuntu", "u.tar", "--format=tar.gz")
                == .export(distro("Ubuntu"), file: "u.tar", format: .tarGzip))
    }

    @Test func imports() throws {
        #expect(
            try action("--import", "Ubuntu", "ubuntu.tar")
                == .importDistro(distro("Ubuntu"), file: "ubuntu.tar", user: nil))
        #expect(
            try action("--import", "Copy", "-", "-u", "ayse")
                == .importDistro(distro("Copy"), file: "-", user: "ayse"))
        #expect(
            try action("-u", "root", "--import", "Copy", "u.tar.xz")
                == .importDistro(distro("Copy"), file: "u.tar.xz", user: "root"))
    }

    @Test func unregisters() throws {
        #expect(try action("--unregister", "Ubuntu") == .unregister(distro("Ubuntu"), yes: false))
        #expect(
            try action("--unregister", "Ubuntu", "--yes")
                == .unregister(distro("Ubuntu"), yes: true))
        #expect(
            try action("--yes", "--unregister", "Ubuntu")
                == .unregister(distro("Ubuntu"), yes: true))
    }

    // MARK: General

    @Test func showsStatus() throws {
        #expect(try action("--status") == .status)
    }

    @Test(arguments: [["--version"], ["-v"]])
    func showsTheVersion(_ arguments: [String]) throws {
        #expect(try action(arguments) == .version)
    }

}

private func action(_ arguments: [String]) throws -> Action {
    try Maw.parse(ArgumentNormalizer.normalize(arguments)).resolveAction()
}
