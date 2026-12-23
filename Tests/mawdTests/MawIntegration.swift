import Darwin
import Foundation
import MawCore
import MawProtocol
import MawTestSupport
import Testing
import os

/// What scripts/integration-test.sh sets up for the tests that run `maw`: a daemon of its own,
/// an image cache of its own, and a test distribution installed from the cached image.
///
/// | Variable | Content |
/// |----------|---------|
/// | `MAW_PATH` | the signed `maw` |
/// | `MAW_INTEGRATION_PROBE_PATH` | the signed integration probe (`Tests/maw-integration-probe`) |
/// | `MAW_DAEMON_LABEL` | the test daemon's label, never `dev.maw.mawd` |
/// | `MAW_TEST_LOG_DIRECTORY` | the test daemon's logs |
/// | `MAW_TEST_MACHINE_IDLE_TIMEOUT` | its machine idle timeout, in seconds |
/// | `MAW_TEST_DISTRIBUTION` | the installed test distribution |
/// | `MAW_TEST_USER`, `MAW_TEST_PASSWORD` | its user and that user's password |
/// | `MAW_TEST_IMAGE_CACHE` | the test daemon's image cache |
/// | `MAW_TEST_PREFIX` | the prefix of every distribution this run may create; the script removes them all at the end |
/// | `MAW_TEST_EXPORT_DIRECTORY` | where the tests write archives; each test deletes its own, and the script fails the run if any is left |
struct MawIntegration: Sendable {
    static let environment = ProcessInfo.processInfo.environment
    static let isEnabled = environment["MAW_INTEGRATION"] == "1"

    let maw: URL
    let label: String
    let logDirectory: URL
    let machineIdleTimeout: Int
    let distribution: String
    let user: String
    let password: String
    let imageCache: URL
    let prefix: String
    let exportDirectory: URL
    let paths = MawPaths()

    init() throws {
        let environment = Self.environment
        maw = URL(
            filePath: try #require(
                environment["MAW_PATH"], "MAW_PATH must point to the signed maw."))
        label = try #require(environment["MAW_DAEMON_LABEL"])
        try #require(
            label != "dev.maw.mawd", "The integration tests must not use the installed daemon.")
        logDirectory = URL(
            filePath: try #require(environment["MAW_TEST_LOG_DIRECTORY"]),
            directoryHint: .isDirectory)
        machineIdleTimeout = Int(environment["MAW_TEST_MACHINE_IDLE_TIMEOUT"] ?? "") ?? 3
        distribution = try #require(environment["MAW_TEST_DISTRIBUTION"])
        user = try #require(environment["MAW_TEST_USER"])
        password = try #require(environment["MAW_TEST_PASSWORD"])
        imageCache = URL(
            filePath: try #require(environment["MAW_TEST_IMAGE_CACHE"]), directoryHint: .isDirectory
        )
        prefix = try #require(environment["MAW_TEST_PREFIX"])
        try #require(
            Self.isRunPrefix(prefix), "MAW_TEST_PREFIX must have the form maw-it-<seconds>.")
        exportDirectory = URL(
            filePath: try #require(environment["MAW_TEST_EXPORT_DIRECTORY"]),
            directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: exportDirectory, withIntermediateDirectories: true)
    }

    /// The host name the distribution has, as the installer derives it from its name.
    func hostname(of distribution: String) -> String {
        distribution.lowercased().replacing(/[^a-z0-9]+/, with: "-")
    }

    // MARK: Running maw

    /// The test runner's environment without its `DYLD_*` variables. `swift test` points them
    /// at Xcode's frameworks, and dyld would search those for every maw process, which slows
    /// each launch by over a hundred milliseconds and is not what users run.
    var mawEnvironment: [String: String] {
        Self.environment.filter { !$0.key.hasPrefix("DYLD_") }
    }

    func start(_ arguments: [String], standardInput: Data? = nil) throws -> DebugBootProcess {
        try DebugBootProcess(
            executable: maw, arguments: arguments, standardInput: standardInput,
            separateStandardError: true, environment: mawEnvironment)
    }

    /// Runs maw with standard error collected separately and waits for it to exit.
    func run(
        _ arguments: [String], standardInput: Data? = nil, timeout: Duration = .seconds(60)
    ) async throws -> DebugBootProcess.Result {
        try await start(arguments, standardInput: standardInput).waitForExit(timeout: timeout)
    }

    /// `maw -d <distribution> <arguments>`, by default in the test distribution.
    func session(
        _ arguments: [String], in distribution: String? = nil, standardInput: Data? = nil
    ) async throws -> DebugBootProcess.Result {
        try await run(
            ["-d", distribution ?? self.distribution] + arguments, standardInput: standardInput)
    }

    /// A command line run as root through `sudo`, with the password on its standard input.
    func sudo(_ command: String, in distribution: String? = nil) async throws
        -> DebugBootProcess.Result
    {
        try await run(
            ["-d", distribution ?? self.distribution, "--", "sudo -S -p '' sh -c \"\(command)\""],
            standardInput: Data("\(password)\n".utf8), timeout: .seconds(300))
    }

    /// maw on a pseudo-terminal, as a user at a keyboard runs it.
    func interactive(
        _ arguments: [String], rows: UInt16 = 24, columns: UInt16 = 80,
        collectsOutput: Bool = true
    ) throws -> InteractiveSession {
        try InteractiveSession(
            executable: maw, arguments: arguments, environment: mawEnvironment, rows: rows,
            columns: columns, collectsOutput: collectsOutput)
    }

    /// Installs a distribution under `name` for the test user, without a terminal. A name under
    /// `prefix` that is not installed yet becomes one that this process created, which
    /// `unregister` may remove.
    func install(_ name: String) throws -> DebugBootProcess {
        try willCreate(name)
        return try start(
            ["--install", "--name", name, "-u", user], standardInput: Data("\(password)\n".utf8))
    }

    /// Records `name` as one that this process creates, if it is under `prefix` and not
    /// installed yet, so that `unregister` may remove it. An installation and an import call it
    /// before they start.
    func willCreate(_ name: String) throws {
        let directory = paths.distroDirectory(for: try DistroName(name))
        if name.hasPrefix("\(prefix)-"), name != distribution,
            !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false))
        {
            Self.created.insert(name)
        }
    }

    /// Starts `maw --import <name> <file>`, with `-u <user>` if given, for a name under
    /// `prefix`, which `willCreate` records.
    func startImport(_ name: String, from file: String, user: String? = nil) throws
        -> DebugBootProcess
    {
        try willCreate(name)
        return try start(["--import", name, file] + (user.map { ["-u", $0] } ?? []))
    }

    /// `startImport`, waited for.
    func importArchive(
        _ name: String, from file: String, user: String? = nil, timeout: Duration = .seconds(600)
    ) async throws -> DebugBootProcess.Result {
        await (try startImport(name, from: file, user: user)).waitForExit(timeout: timeout)
    }

    /// Imports `\(prefix)-<suffix>` from `file`, requires the import to succeed, runs `body`
    /// with its name and maw's result, and removes it afterwards, also when `body` throws.
    func withImported(
        _ suffix: String, from file: String, user: String? = nil,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ body: (_ name: String, _ result: DebugBootProcess.Result) async throws -> Void
    ) async throws {
        let name = "\(prefix)-\(suffix)"
        let result = try await importArchive(name, from: file, user: user)
        do {
            try #require(
                result.status == 0, "\(result.output)\(result.standardError)",
                sourceLocation: sourceLocation)
            try await body(name, result)
        } catch {
            do {
                try await remove(name)
            } catch let removal {
                Issue.record(removal, "removing \(name) after the failure above")
            }
            throw error
        }
        try await remove(name)
    }

    // MARK: Removing distributions

    /// The names that this process installed under `prefix`, the only ones that `unregister`
    /// and `remove` act on. The test daemon shares the owner's `distros/` directory, so a wrong
    /// name in an `--unregister` would delete one of the owner's distributions.
    static let created = CreatedNames()

    final class CreatedNames: Sendable {
        private let names = OSAllocatedUnfairLock(initialState: Set<String>())

        func insert(_ name: String) {
            names.withLock { _ = $0.insert(name) }
        }

        var all: Set<String> { names.withLock { $0 } }
    }

    /// Whether `prefix` has the form that scripts/integration-test.sh gives it,
    /// `maw-it-<seconds>`, which no name the owner chose is expected to start with.
    static func isRunPrefix(_ prefix: String) -> Bool {
        prefix.wholeMatch(of: /maw-it-[0-9]+/) != nil
    }

    /// Why `name` may not be unregistered, or `nil` if it may: it must start with `prefix` and
    /// a hyphen, exactly, and be one of `created`. The shared test distribution, which the
    /// script installs, is not one of them.
    static func unregisterRefusal(
        of name: String, prefix: String, created: Set<String>
    ) -> String? {
        guard isRunPrefix(prefix) else {
            return "the run's prefix \(prefix) does not have the form maw-it-<seconds>"
        }
        guard name.hasPrefix("\(prefix)-"), name.count > prefix.count + 1 else {
            return "\(name) does not start with the run's prefix \(prefix)-"
        }
        guard created.contains(name) else {
            return "\(name) was not installed by this test process"
        }
        return nil
    }

    /// Fails the test, without running anything, unless this process created `name`.
    func requireMayUnregister(
        _ name: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let refusal = Self.unregisterRefusal(of: name, prefix: prefix, created: Self.created.all)
        try #require(
            refusal == nil, "Refused to unregister: \(refusal ?? "")",
            sourceLocation: sourceLocation)
    }

    /// `maw --unregister <name>`, with `--yes` if `yes`, for a distribution that this process
    /// created, and nothing for any other name. Its console logs are copied first into
    /// `unregistered/` in the log directory, where scripts/integration-test.sh still counts the
    /// agent's starts, because the removal deletes them.
    func unregister(
        _ name: String, yes: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> DebugBootProcess.Result {
        try requireMayUnregister(name, sourceLocation: sourceLocation)
        try keepConsoleLogs(of: name)
        return try await run(["--unregister", name] + (yes ? ["--yes"] : []))
    }

    /// `unregister`, timed as `timed` times a command.
    func timedUnregister(_ name: String) async throws -> (status: Int32, milliseconds: Double) {
        try requireMayUnregister(name)
        try keepConsoleLogs(of: name)
        return try await timed(["--unregister", name, "--yes"])
    }

    /// Copies the distribution's console logs, those that exist, into `unregistered/`.
    private func keepConsoleLogs(of name: String) throws {
        let kept = logDirectory.appending(path: "unregistered", directoryHint: .isDirectory)
        for log in MawPaths.distributionLogFiles(for: try DistroName(name), in: logDirectory) {
            guard FileManager.default.fileExists(atPath: log.path(percentEncoded: false)) else {
                continue
            }
            let relative = String(
                log.path(percentEncoded: false).dropFirst(
                    logDirectory.path(percentEncoded: false).count))
            let copy = kept.appending(path: relative)
            try FileManager.default.createDirectory(
                at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: log, to: copy)
        }
    }

    /// Removes a distribution that this process created, with `maw --unregister --yes`. If that
    /// fails, the failure is recorded as an issue and the distribution is removed the old way:
    /// `maw --terminate`, and then only its directory in `distros/`. Its logs stay where the test
    /// daemon wrote them, in the run's log directory, which the script keeps after a failure.
    func remove(_ name: String) async throws {
        let directory = paths.distroDirectory(for: try DistroName(name))
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else {
            return
        }
        try requireMayUnregister(name)
        let result = try await unregister(name, yes: true)
        guard result.status != 0 else { return }
        let failure =
            "maw --unregister \(name) failed with status \(result.status): "
            + "\(result.standardError)Removing its directory instead."
        Issue.record(Comment(rawValue: failure))
        let terminate = try await run(["--terminate", name, "--force"])
        try #require(terminate.status == 0, "\(terminate.standardError)")
        // Checked again right before the deletion, which is the step that cannot be undone.
        try requireMayUnregister(name)
        try #require(directory.lastPathComponent == name)
        if FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// Installs `\(prefix)-<suffix>` and requires the installation to succeed.
    func installed(
        _ suffix: String, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> String {
        let name = "\(prefix)-\(suffix)"
        let install = await (try install(name)).waitForExit(timeout: .seconds(300))
        try #require(
            install.status == 0, "\(install.output)\(install.standardError)",
            sourceLocation: sourceLocation)
        return name
    }

    // MARK: Export files

    /// Runs `body` with a new directory under `exportDirectory` for its archives, and deletes
    /// the directory and everything in it afterwards, also when `body` throws.
    func withExportDirectory<T>(_ body: (_ directory: URL) async throws -> T) async throws -> T {
        let directory = exportDirectory.appending(
            path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await body(directory)
    }

    /// Installs `\(prefix)-<suffix>` from the cached image, runs `body` with its name, and
    /// removes it afterwards, also when `body` throws. When the removal after a failure fails
    /// too, it is recorded as an issue of its own and the original error is thrown, so that the
    /// first failure is the one reported.
    func withDistribution(
        _ suffix: String, _ body: (_ name: String) async throws -> Void
    ) async throws {
        let name = "\(prefix)-\(suffix)"
        let install = await (try install(name)).waitForExit(timeout: .seconds(300))
        do {
            try #require(install.status == 0, "\(install.output)\(install.standardError)")
            try await body(name)
        } catch {
            do {
                try await remove(name)
            } catch let removal {
                Issue.record(removal, "removing \(name) after the failure above")
            }
            throw error
        }
        try await remove(name)
    }

    // MARK: Directories shared through /mnt/mac

    /// Where the tests' directories for /mnt/mac are: `~/Library/Caches/maw` of the owner, whose
    /// home directory the test daemon shares.
    static let macDirectoryParent = FileManager.default.homeDirectoryForCurrentUser.appending(
        path: "Library/Caches/maw", directoryHint: .isDirectory)

    /// Runs `body` with a new directory under `~/Library/Caches/maw`, named
    /// `<prefix>-<UUID>`, and its path in the guest, under /mnt/mac, and removes the directory
    /// afterwards, also when `body` throws. The test daemon shares the owner's real home
    /// directory, so a test writes, renames, and deletes through /mnt/mac only inside such a
    /// directory; scripts/integration-test.sh fails a run that leaves one behind.
    func withMacDirectory<T>(
        _ body: (_ mac: URL, _ linux: String) async throws -> T
    ) async throws -> T {
        let name = "\(prefix)-\(UUID().uuidString)"
        let mac = Self.macDirectoryParent.appending(path: name, directoryHint: .isDirectory)
        // mkdir, not createDirectory: it fails if anything has the name already.
        try #require(
            mkdir(mac.path(percentEncoded: false), 0o755) == 0,
            "mkdir \(mac.path(percentEncoded: false)) failed with errno \(errno)")
        defer { Self.removeMacDirectory(mac, prefix: prefix) }
        return try await body(mac, "\(MacShare.linuxPath)/Library/Caches/maw/\(name)")
    }

    /// Runs `body` with `directory` as this process's current directory, which every maw it
    /// starts inherits, and changes back afterwards, also when `body` throws. The integration
    /// tests run one at a time (`--no-parallel`), so no other test sees the change.
    func inDirectory<T>(_ directory: String, _ body: () async throws -> T) async throws -> T {
        let previous = FileManager.default.currentDirectoryPath
        try #require(
            FileManager.default.changeCurrentDirectoryPath(directory),
            "cannot change to \(directory)")
        defer { _ = FileManager.default.changeCurrentDirectoryPath(previous) }
        return try await body()
    }

    /// Removes a directory that `withMacDirectory` created, after making everything in it
    /// writable by the owner, because a test may have changed modes from the guest. Links in it
    /// are not followed.
    private static func removeMacDirectory(_ directory: URL, prefix: String) {
        let path = directory.path(percentEncoded: false)
        guard
            directory.deletingLastPathComponent().standardizedFileURL
                == macDirectoryParent.standardizedFileURL,
            directory.lastPathComponent.hasPrefix("\(prefix)-")
        else {
            Issue.record("Refused to remove \(path), which withMacDirectory did not create.")
            return
        }
        let chmod = Process()
        chmod.executableURL = URL(filePath: "/bin/chmod")
        chmod.arguments = ["-R", "-P", "u+rwX", path]
        if (try? chmod.run()) != nil {
            chmod.waitUntilExit()
        }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Issue.record(error, "removing \(path)")
        }
    }

    // MARK: The owner's default

    /// Runs `body` and then puts `state.json` back as it was: the same bytes, or no file if
    /// there was none. The test daemon shares the owner's `state.json`, which names the
    /// owner's default distribution, so every test that changes the default runs in this.
    /// scripts/integration-test.sh restores the file once more on exit, for a run that is
    /// interrupted.
    func withStateFileRestored(_ body: () async throws -> Void) async throws {
        let stateFile = paths.stateFile
        let saved: Data?
        if FileManager.default.fileExists(atPath: stateFile.path(percentEncoded: false)) {
            saved = try Data(contentsOf: stateFile)
        } else {
            saved = nil
        }
        defer {
            if let saved {
                try? saved.write(to: stateFile, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: stateFile)
            }
        }
        try await body()
    }

    // MARK: The listing

    /// A row of `maw --list` or `maw --list --verbose`.
    struct ListedDistribution: Equatable, CustomStringConvertible {
        var name: String
        var isDefault: Bool
        /// The `STATE` column, which only `--verbose` shows.
        var state: String?

        var description: String {
            "\(isDefault ? "* " : "")\(name)\(state.map { " \($0)" } ?? "")"
        }
    }

    /// The header of `maw --list` and `maw --list --verbose`.
    static let listHeader =
        "The installed distributions. * marks the default, which maw opens without -d."

    /// The rows of `maw <arguments>` for distributions under `MAW_TEST_PREFIX`, in the order
    /// listed. The owner's distributions are also installed, so every other row is ignored.
    func listed(
        _ arguments: [String] = ["--list", "--verbose"],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> [ListedDistribution] {
        let result = try await run(arguments)
        try #require(
            result.status == 0, "maw \(arguments): \(result.standardError)",
            sourceLocation: sourceLocation)
        #expect(
            result.lines.first == Self.listHeader, "\(result.output)",
            sourceLocation: sourceLocation)
        return result.lines.compactMap { line in
            // With `--verbose`, the state and the switches for Mac programs and Rosetta follow
            // the name.
            let rows = #/  ([* ]) (\S+)(?: +(\S+)(?: +(?:on|off|\(off in /etc/maw.conf\)))*)?/#
            guard let row = line.wholeMatch(of: rows),
                row.2.hasPrefix("\(prefix)-")
            else { return nil }
            return ListedDistribution(
                name: String(row.2), isDefault: row.1 == "*", state: row.3.map(String.init))
        }
    }

    /// The names that `maw <arguments>` prints one per line, such as `--list --quiet`, under
    /// `MAW_TEST_PREFIX`.
    func listedNames(
        _ arguments: [String], sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> [String] {
        let result = try await run(arguments)
        try #require(
            result.status == 0, "maw \(arguments): \(result.standardError)",
            sourceLocation: sourceLocation)
        return result.lines.filter { $0.hasPrefix("\(prefix)-") }
    }

    // MARK: The daemon and its machines

    /// The test daemon's process ID, from the first line of `--status`.
    func daemonProcessID() async throws -> pid_t {
        let line = try #require(try await run(["--status"]).lines.first)
        let match = try #require(line.firstMatch(of: /process (\d+)/), "\(line)")
        return try #require(pid_t(match.1))
    }

    /// The tags of each `maw-initramfs: virtiofs tags:` line, as a set, since a distribution's
    /// machine lists the share of the home directory and Rosetta's in the kernel's order
    /// (docs/decisions/0028-rosetta.md).
    static func virtiofsTags(_ lines: [String]) -> [Set<String>] {
        let prefix = "maw-initramfs: virtiofs tags: "
        return lines.filter { $0.hasPrefix(prefix) }.map {
            Set($0.dropFirst(prefix.count).split(separator: " ").map(String.init))
        }
    }

    /// The lines of the console log of `name`, or none if it has not booted in this run.
    func consoleLogLines(of name: String) -> [String] {
        let log = try? String(
            contentsOf: logDirectory.appending(path: "\(name).log"), encoding: .utf8)
        return log.map(DebugBootProcess.lines(of:)) ?? []
    }

    /// The lines in which the test daemon noted a boot of `name`'s machine, which
    /// scripts/integration-test.sh also counts.
    func bootLines(of name: String) -> [String] {
        consoleLogLines(of: name).filter { $0.firstMatch(of: #/^\[mawd\] \S+ starting /#) != nil }
    }

    /// The lines in which the test daemon noted how a machine of `name` shut down, one per
    /// shutdown. A shutdown that falls back from the guest agent first notes why ("shutdown:
    /// the agent was not used: ..."); only its outcome, clean or forced, is counted.
    func shutdownLines(of name: String) -> [String] {
        consoleLogLines(of: name).filter {
            $0.firstMatch(of: #/^\[mawd\] \S+ shutdown: (clean|forced) /#) != nil
        }
    }

    /// The distribution directory of `name` and the test daemon's staging directories for it,
    /// as paths relative to the distributions directory.
    func traces(of name: String) -> [String] {
        func entries(_ url: URL) -> [String] {
            (try? FileManager.default.contentsOfDirectory(
                atPath: url.path(percentEncoded: false))) ?? []
        }
        let staging = "\(MawPaths.stagingRootName)/\(label)"
        return entries(paths.distrosDirectory).filter { $0 == name }
            + entries(paths.distrosDirectory.appending(path: staging))
            .filter { $0.hasPrefix("\(name)-") }.map { "\(staging)/\($0)" }
    }

    /// The test daemon's log: `mawd.log.1`, if the log has been full once, and then `mawd.log`.
    func daemonLog() throws -> String {
        let log = MawPaths.daemonLogFile(in: logDirectory)
        let older = (try? Data(contentsOf: MawPaths.olderLogFile(of: log))) ?? Data()
        return String(decoding: older + (try Data(contentsOf: log)), as: UTF8.self)
    }

    /// The lines of the test daemon's log from the last one that contains `marker` on.
    func daemonLogLines(since marker: String) throws -> [String] {
        let lines = try daemonLog().split(separator: "\n").map(String.init)
        guard let start = lines.lastIndex(where: { $0.contains(marker) }) else { return [] }
        return Array(lines[start...])
    }

    /// The row in `--status` of the machine of `name`, by default the test distribution, or an
    /// empty string.
    func machineRow(of name: String? = nil) async throws -> String {
        let status = try await run(["--status"])
        return status.lines.first { $0.hasPrefix("  \(name ?? distribution) ") } ?? ""
    }

    /// The SESSIONS column of a `--status` row, which SHARE follows; `nil` for no row.
    static func sessions(inRow row: String) -> Int? {
        let fields = row.split(separator: " ")
        return fields.count >= 2 ? Int(fields[fields.count - 2]) : nil
    }

    /// Waits until `--status` shows `count` sessions on the machine of `name`, by default the
    /// test distribution.
    func waitForSessions(
        _ count: Int, in name: String? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let reached = await eventually(within: .seconds(30)) {
            (try? await machineRow(of: name)).flatMap(Self.sessions(inRow:)) == count
        }
        try #require(
            reached, "--status never showed \(count) sessions on \(name ?? distribution).",
            sourceLocation: sourceLocation)
    }

    func eventually(within timeout: Duration, _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return await condition()
    }

    /// Runs maw with its output discarded and returns its status and the wall-clock time
    /// from starting it to its exit, in milliseconds. Kills it after `timeout`.
    ///
    /// `posix_spawn` and a kqueue rather than `Process`: `Process.waitUntilExit()` waits on a
    /// run loop and adds tens of milliseconds, more than the latency being measured. The wait
    /// runs on a thread of its own, which also measures the time.
    func timed(_ arguments: [String], timeout: Duration = .seconds(60)) async throws
        -> (status: Int32, milliseconds: Double)
    {
        let argv = [maw.path(percentEncoded: false)] + arguments
        let environment = mawEnvironment.map { "\($0.key)=\($0.value)" }
        let (error, status, elapsed) = await runOnDedicatedThread {
            () -> (Int32, Int32?, Duration) in
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
                posix_spawn_file_actions_addopen(
                    &actions, descriptor, "/dev/null",
                    descriptor == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0)
            }
            let cArgv = argv.map { strdup($0) } + [nil]
            let envp = environment.map { strdup($0) } + [nil]
            defer {
                for string in cArgv + envp {
                    free(string)
                }
            }
            var pid: pid_t = 0
            let start = ContinuousClock.now
            let error = posix_spawn(&pid, cArgv[0], &actions, nil, cArgv, envp)
            guard error == 0 else { return (error, nil, .zero) }
            let status = Self.reap(pid, within: timeout)
            return (0, status, ContinuousClock.now - start)
        }
        try #require(error == 0, "posix_spawn failed with error \(error)")
        let exited = try #require(status, "maw \(arguments) did not exit within \(timeout).")
        // WEXITSTATUS, which Swift does not import.
        return ((exited >> 8) & 0xFF, elapsed.fractionalMilliseconds)
    }

    /// Waits for the child `pid` to exit, at most `timeout`, and returns its wait status. After
    /// `timeout`, kills it and returns `nil`.
    static func reap(_ pid: pid_t, within timeout: Duration) -> Int32? {
        let queue = kqueue()
        defer { close(queue) }
        var change = kevent(
            ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: NOTE_EXIT, data: 0, udata: nil)
        var event = kevent()
        var limit = timespec(
            tv_sec: Int(timeout.components.seconds),
            tv_nsec: Int(timeout.components.attoseconds / 1_000_000_000))
        // A child that has already exited makes the registration fail, which also returns.
        var ready: Int32
        repeat {
            ready = kevent(queue, &change, 1, &event, 1, &limit)
        } while ready < 0 && errno == EINTR
        if ready == 0 {
            kill(pid, SIGKILL)
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return ready == 0 ? nil : status
    }

    /// `measurement: <what>, 5 runs: 1, 2, 3, 4, 5 ms; median 3 ms, slowest 5 ms`, which the
    /// pull request quotes. For a figure where more is faster, such as a throughput, pass
    /// `higherIsFaster`, so that the slowest run is the lowest figure. Returns the median, or
    /// infinity if no run succeeded.
    @discardableResult
    static func report(
        _ what: String, _ times: [Double], unit: String = "ms", higherIsFaster: Bool = false
    ) -> Double {
        let (line, median) = reportLine(what, times, unit: unit, higherIsFaster: higherIsFaster)
        print(line)
        return median
    }

    /// The line that `report` prints, and the median.
    static func reportLine(
        _ what: String, _ times: [Double], unit: String = "ms", higherIsFaster: Bool = false
    ) -> (line: String, median: Double) {
        guard !times.isEmpty else {
            return ("measurement: \(what), no successful runs", .infinity)
        }
        let sorted = times.sorted()
        let median =
            sorted.count % 2 == 1
            ? sorted[sorted.count / 2]
            : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        let slowest = (higherIsFaster ? sorted.first : sorted.last) ?? 0
        let line =
            "measurement: \(what), \(times.count) runs: "
            + times.map { String(format: "%.0f", $0) }.joined(separator: ", ")
            + " \(unit); median "
            + String(format: "%.0f %@, slowest %.0f %@", median, unit, slowest, unit)
        return (line, median)
    }
}

extension Duration {
    var fractionalMilliseconds: Double {
        Double(components.seconds) * 1e3 + Double(components.attoseconds) / 1e15
    }
}

extension InteractiveSession {
    /// The output without terminal escape sequences, such as the colors of Ubuntu's prompt and
    /// the window title it sets.
    var plainOutput: String {
        output.replacing(/\u{1B}\[[0-9;?]*[A-Za-z]/, with: "")
            .replacing(/\u{1B}\][^\u{07}]*\u{07}/, with: "")
    }

    /// Waits until the shell prompt of `user` on `host` has appeared `count` times.
    func waitForPrompt(
        user: String, host: String, count: Int = 1, timeout: Duration = .seconds(30)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if promptCount(user: user, host: host) >= count {
                return true
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// How often the shell prompt of `user` on `host` has appeared so far. Readline draws the
    /// prompt again when the window size changes, so a count taken before an action is a
    /// better reference for the next prompt than a fixed number.
    func promptCount(user: String, host: String) -> Int {
        plainOutput.components(separatedBy: "\(user)@\(host):").dropFirst()
            .filter { $0.firstMatch(of: #/^\S*\$ /#) != nil }.count
    }
}

/// The entries of a pax archive, as `/usr/bin/tar -cf - --format pax @<image>` writes it from
/// a distribution image: each entry's path, type, owner, group, and file capabilities.
struct PaxEntry: Equatable {
    var path: String
    var type: UInt8
    var uid: Int
    var gid: Int
    /// The raw `security.capability` attribute, if the entry has one.
    var capability: Data?

    var isRegularFile: Bool { type == UInt8(ascii: "0") || type == 0 }

    /// Reads every entry of `image` through `/usr/bin/tar`.
    static func read(image: URL) throws -> [PaxEntry] {
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = [
            "-c", "-f", "-", "--format", "pax", "@" + image.path(percentEncoded: false),
        ]
        let output = Pipe()
        tar.standardOutput = output
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        let watchdog = tar.terminate(after: .seconds(300))
        defer { watchdog.cancel() }
        let reader = BlockReader(output.fileHandleForReading)
        var entries: [PaxEntry] = []
        var pending: [String: Data] = [:]
        while let header = try reader.block(), header.contains(where: { $0 != 0 }) {
            let size = octal(header[124..<136])
            let type = header[156]
            let data = try reader.bytes(size)
            switch type {
            case UInt8(ascii: "x"):
                pending = records(data)
            case UInt8(ascii: "g"):
                continue
            default:
                let name = string(header[0..<100])
                let prefix = string(header[345..<500])
                let headerPath = prefix.isEmpty ? name : "\(prefix)/\(name)"
                var capability = pending["SCHILY.xattr.security.capability"]
                if capability == nil, let encoded = pending["LIBARCHIVE.xattr.security.capability"]
                {
                    // libarchive writes base64 without padding.
                    let text = String(decoding: encoded, as: UTF8.self)
                    capability = Data(
                        base64Encoded: text
                            + String(repeating: "=", count: (4 - text.count % 4) % 4))
                }
                entries.append(
                    PaxEntry(
                        path: pending["path"].map { String(decoding: $0, as: UTF8.self) }
                            ?? headerPath,
                        type: type,
                        uid: pending["uid"].flatMap { Int(String(decoding: $0, as: UTF8.self)) }
                            ?? octal(header[108..<116]),
                        gid: pending["gid"].flatMap { Int(String(decoding: $0, as: UTF8.self)) }
                            ?? octal(header[116..<124]),
                        capability: capability))
                pending = [:]
            }
        }
        tar.terminate()
        tar.waitForExitSynchronously(within: .seconds(10))
        return entries
    }

    /// Pax records, `<length> <key>=<value>\n`, whose values may be binary.
    private static func records(_ data: Data) -> [String: Data] {
        var records: [String: Data] = [:]
        var index = data.startIndex
        while index < data.endIndex {
            guard let space = data[index...].firstIndex(of: UInt8(ascii: " ")),
                let length = Int(String(decoding: data[index..<space], as: UTF8.self)),
                length > 0, index + length <= data.endIndex
            else { break }
            let record = data[(space + 1)..<(index + length - 1)]
            if let equals = record.firstIndex(of: UInt8(ascii: "=")) {
                records[String(decoding: record[record.startIndex..<equals], as: UTF8.self)] =
                    Data(record[(equals + 1)...])
            }
            index += length
        }
        return records
    }

    private static func octal(_ bytes: Data) -> Int {
        Int(string(bytes).trimmingCharacters(in: .whitespaces), radix: 8) ?? 0
    }

    private static func string(_ bytes: Data) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Reads 512-byte blocks from a pipe.
    private final class BlockReader {
        private let handle: FileHandle
        private var buffer = Data()

        init(_ handle: FileHandle) {
            self.handle = handle
        }

        func block() throws -> Data? {
            try fill(512) ? take(512) : nil
        }

        /// `count` bytes of content, and the padding to the next block.
        func bytes(_ count: Int) throws -> Data {
            let padded = (count + 511) / 512 * 512
            guard try fill(padded) else { return Data() }
            return take(padded).prefix(count)
        }

        private func fill(_ count: Int) throws -> Bool {
            while buffer.count < count {
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else {
                    return false
                }
                buffer.append(chunk)
            }
            return true
        }

        private func take(_ count: Int) -> Data {
            let taken = Data(buffer.prefix(count))
            buffer.removeFirst(count)
            return taken
        }
    }
}
