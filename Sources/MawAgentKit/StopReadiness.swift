import CMawSystem
import MawProtocol

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// What the agent looks at to say whether a stop would interrupt work that the guest does by
/// itself, and what it runs to find unfinished packages
/// (docs/decisions/0031-stopping-a-busy-guest.md). Tests supply their own files and answers.
public struct StopReadiness: Sendable {
    /// Why the agent cannot tell. The daemon counts that as busy.
    public struct Failure: Error, Equatable, Sendable {
        public var reason: String
        public init(_ reason: String) { self.reason = reason }
    }

    /// The paths of `unattended-upgrade`, the second a link to the first. Between two steps it
    /// can hold no lock.
    static let upgradePrograms: Set<String> = [
        "/usr/bin/unattended-upgrade", "/usr/bin/unattended-upgrades",
    ]

    /// dpkg's directory, with its two locks.
    public var packageDirectory: String
    /// `/proc`.
    public var processDirectory: String
    /// logind's inhibitors as `busctl --json=short` prints them.
    public var inhibitors: @Sendable () throws(Failure) -> [UInt8]
    /// What `dpkg --audit` prints, or `nil` where there is no dpkg.
    public var audit: @Sendable () throws(Failure) -> [UInt8]?

    public init(
        packageDirectory: String = "/var/lib/dpkg", processDirectory: String = "/proc",
        inhibitors: @escaping @Sendable () throws(Failure) -> [UInt8],
        audit: @escaping @Sendable () throws(Failure) -> [UInt8]?
    ) {
        self.packageDirectory = packageDirectory
        self.processDirectory = processDirectory
        self.inhibitors = inhibitors
        self.audit = audit
    }

    /// The guest's own files and programs.
    public static let live = StopReadiness(
        inhibitors: { () throws(Failure) -> [UInt8] in
            try AgentProgram.output(
                of: [
                    "busctl", "--json=short", "call", "org.freedesktop.login1",
                    "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "ListInhibitors",
                ], within: .milliseconds(400))
        },
        audit: { () throws(Failure) -> [UInt8]? in
            guard access("/usr/bin/dpkg", X_OK) == 0 else { return nil }
            return try AgentProgram.output(of: ["/usr/bin/dpkg", "--audit"], within: .seconds(30))
        })

    // MARK: The answers

    /// What a stop would interrupt, or `nil` if nothing. The cheapest question comes first, so
    /// that under an upgrade's load the answer needs no other program.
    public func obstacle() throws(Failure) -> StopObstacle? {
        if let lock = try heldLock() { return .packageLock(path: lock) }
        let programs = try runningPrograms()
        if !programs.isDisjoint(with: Self.upgradePrograms) { return .unattendedUpgrade }
        // Without logind, as where it is masked, nothing is inhibited, and there is no one to
        // ask. Its directories in /run do not tell: systemd-tmpfiles creates them as well.
        guard programs.contains(where: { $0.hasSuffix("/systemd-logind") }) else { return nil }
        return try Self.blockingInhibitor(in: try inhibitors())
    }

    /// The unfinished packages, or `nil` while a package operation runs: dpkg would name those
    /// that the operation is working on.
    public func unfinishedPackages() throws(Failure) -> PackageAudit? {
        guard try heldLock() == nil else { return nil }
        guard let text = try audit() else { return PackageAudit(packages: []) }
        // An operation can have started while dpkg read its database.
        guard try heldLock() == nil else { return nil }
        let lines = String(decoding: text, as: UTF8.self).split(whereSeparator: \.isNewline)
        // A package's line is a space, its name, and its description; the text between the
        // lists starts in the first column.
        let names = lines.filter { $0.hasPrefix(" ") }
            .compactMap { $0.split(separator: " ").first.map(String.init) }
        let found = PackageAudit(packages: names)
        guard found.count > 0 || lines.isEmpty else {
            throw Failure("dpkg --audit printed text that names no package")
        }
        return found
    }

    // MARK: What it looks at

    private func heldLock() throws(Failure) -> StopObstacle.PackageLock? {
        for lock in StopObstacle.PackageLock.allCases {
            let name = lock.rawValue.split(separator: "/").last ?? ""
            let result = maw_is_locked("\(packageDirectory)/\(name)")
            guard result >= 0 else {
                throw Failure("\(lock.rawValue): \(SystemError.message(for: -result))")
            }
            if result == 1 { return lock }
        }
        return nil
    }

    private func runningPrograms() throws(Failure) -> Set<String> {
        let entries = directoryEntries(processDirectory)
        guard !entries.isEmpty else { throw Failure("\(processDirectory) cannot be read") }
        let programs = entries.lazy
            .filter { $0.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } }
            .compactMap { entry in
                Self.program(
                    ofCommandLine: readStart("\(processDirectory)/\(entry)/cmdline", count: 4096))
            }
        return Set(programs)
    }

    /// The program that a process runs, from the start of its `cmdline`: the first argument, or
    /// the script that follows it if the first is Python. The kernel's name of the process does
    /// not do: it cuts `unattended-upgrade` and `unattended-upgrade-shutdown` to the same 15
    /// characters.
    static func program(ofCommandLine line: [UInt8]) -> String? {
        let arguments = line.split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard let first = arguments.first, !first.isEmpty else { return nil }
        guard first.split(separator: "/").last?.hasPrefix("python") == true else { return first }
        guard let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }),
            !arguments.prefix(while: { $0 != script }).contains(where: { $0 == "-c" || $0 == "-m" })
        else { return nil }
        return script
    }

    private struct InhibitorList: Decodable {
        /// One of logind's `(ssssuu)`: what, who, why, mode, user ID, and process ID.
        struct Entry: Decodable {
            var what: String
            var who: String
            var why: String
            var mode: String

            init(from decoder: any Decoder) throws {
                var fields = try decoder.unkeyedContainer()
                what = try fields.decode(String.self)
                who = try fields.decode(String.self)
                why = try fields.decode(String.self)
                mode = try fields.decode(String.self)
            }
        }

        /// The method's one result.
        var data: [[Entry]]
    }

    /// The first inhibitor that blocks a shutdown or idle's actions. One in `delay` mode does
    /// not count: Ubuntu's `unattended-upgrade-shutdown` holds one for as long as it runs.
    static func blockingInhibitor(in list: [UInt8]) throws(Failure) -> StopObstacle? {
        let entries: [InhibitorList.Entry]
        do {
            entries = try JSONDecoder().decode(InhibitorList.self, from: Data(list)).data
                .flatMap { $0 }
        } catch {
            throw Failure("busctl printed no list of inhibitors")
        }
        let blocking = entries.first { entry in
            ["block", "block-weak"].contains(entry.mode)
                && entry.what.split(separator: ":").contains { $0 == "shutdown" || $0 == "idle" }
        }
        return blocking.map {
            .inhibitor(
                who: StopObstacle.displayable($0.who), why: StopObstacle.displayable($0.why))
        }
    }
}

/// A program that the agent runs for itself, with a limit of time and output.
public enum AgentProgram {
    public struct Outcome: Sendable {
        public var output: [UInt8] = []
        /// The start of its standard error.
        public var errors: [UInt8] = []
        public var status = ExitStatus.exited(code: 0)
    }

    /// The standard output of a program that must succeed.
    static func output(of argv: [String], within limit: Duration) throws(StopReadiness.Failure)
        -> [UInt8]
    {
        let outcome = try run(argv, within: limit)
        guard outcome.status == .exited(code: 0) else {
            let errors = DisplayableText.make(
                String(decoding: outcome.errors, as: UTF8.self), replacement: " ", byteLimit: 200)
            throw .init("\(argv[0]) \(outcome.status): \(errors)")
        }
        return outcome.output
    }

    /// Runs `argv` in the C locale with no input, and kills it if it has not ended within
    /// `limit` or prints more than `outputLimit` bytes.
    public static func run(
        _ argv: [String], within limit: Duration, outputLimit: Int = 256 << 10
    ) throws(StopReadiness.Failure) -> Outcome {
        let deadline = ContinuousClock.now + limit
        let child: ChildProcess
        do {
            child = try ChildProcess.spawn(
                SpawnPlan(
                    argv: argv,
                    environment: [
                        "PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C",
                    ], workingDirectory: "/", waitsForSystemBus: false), terminal: nil)
        } catch {
            throw .init(error.message)
        }
        child.closeInput()
        defer {
            child.terminate()
            while !child.outputs.isEmpty { child.closeOutput(at: 0) }
        }
        var outcome = Outcome()
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            // Asked once in each turn, so that an exit between two looks cannot leave a wait for
            // nothing. Once reaped, the exit watch stays readable; only the outputs matter.
            let hasExited = child.reap()
            if hasExited, child.outputs.isEmpty { break }
            let exitWatch = hasExited ? nil : child.exitWatch
            var requests = (child.outputs.map(\.descriptor) + (exitWatch.map { [$0] } ?? [])).map {
                pollfd(fd: $0.rawValue, events: Int16(POLLIN), revents: 0)
            }
            guard ContinuousClock.now < deadline else {
                throw .init("\(argv[0]) did not end within \(limit.milliseconds) ms")
            }
            // Without an exit watch, the process is looked at again every 20 ms.
            let next = exitWatch == nil ? min(deadline, .now + .milliseconds(20)) : deadline
            do {
                _ = try pollDescriptors(&requests, timeout: pollTimeout(until: next))
            } catch {
                throw .init("\(argv[0]): \(error)")
            }
            for index in child.outputs.indices.reversed() where requests[index].revents != 0 {
                let (descriptor, stream) = child.outputs[index]
                let count = read(descriptor.rawValue, &buffer, buffer.count)
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else {
                    child.closeOutput(at: index)
                    continue
                }
                if stream == .stdout {
                    outcome.output += buffer[..<count]
                } else if outcome.errors.count < 1024 {
                    outcome.errors += buffer[..<count]
                }
                guard outcome.output.count <= outputLimit else {
                    throw .init("\(argv[0]) printed more than \(outputLimit) bytes")
                }
            }
        }
        outcome.status = child.exitStatus ?? .exited(code: 255)
        return outcome
    }
}

/// The first `count` bytes of a file, or fewer; none if it cannot be read.
private func readStart(_ path: String, count: Int) -> [UInt8] {
    let descriptor = open(path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { return [] }
    defer { close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: count)
    let size = read(descriptor, &buffer, count)
    return size > 0 ? Array(buffer[..<size]) : []
}
