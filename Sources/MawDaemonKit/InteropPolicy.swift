import MawCore
import MawProtocol

/// Decides whether a distribution may start a Mac program now
/// (docs/decisions/0025-mac-commands.md, decision 6). A pure type: the daemon gives it the
/// distribution's switch, the machine's state, and the request, and keeps it per machine for
/// the rate limit.
public struct InteropPolicy: Sendable {
    /// The limits of decision record 0025, "Limits".
    public struct Limits: Sendable, Equatable {
        public var maximumRunning = 64
        public var startsPerSecond = 100.0
        public var startBurst = 200.0
        public var maximumArguments = 4_096
        public var maximumArgumentBytes = 256 * 1024
        public init() {}
    }

    /// What the policy needs to know about a request.
    public struct Request: Sendable, Equatable {
        /// The caller's class that the agent reports, or `nil` if it reported none.
        public var caller: MacCaller?
        public var arguments: [String]
        public var variables: [String: String]
        /// `TERM`, in terminal mode only.
        public var terminalType: String?

        public init(
            caller: MacCaller?, arguments: [String], variables: [String: String],
            terminalType: String?
        ) {
            self.caller = caller
            self.arguments = arguments
            self.variables = variables
            self.terminalType = terminalType
        }
    }

    public let limits: Limits
    private var tokens: Double
    private var refilledAt: ContinuousClock.Instant?

    public init(limits: Limits = Limits()) {
        self.limits = limits
        tokens = limits.startBurst
    }

    /// Returns why the request is refused, or `nil` if it may start. A request that is allowed
    /// takes one start from the rate limit.
    public mutating func decide(
        _ request: Request, interopEnabled: Bool, machineRunning: Bool, running: Int,
        now: ContinuousClock.Instant = .now
    ) -> MacRefusal? {
        guard interopEnabled else { return .switchedOff }
        guard machineRunning else { return .machineStopping }
        // The agent refuses other callers; an agent that guest root replaced may not.
        guard request.caller != nil else { return .userNotAllowed }
        guard !request.arguments.isEmpty,
            request.arguments.count <= limits.maximumArguments,
            request.arguments.reduce(0, { $0 + $1.utf8.count + 1 }) <= limits.maximumArgumentBytes
        else { return request.arguments.isEmpty ? .invalidRequest : .argumentsTooLarge }
        guard !request.arguments.contains(where: { $0.utf8.contains(0) }) else {
            return .invalidRequest
        }
        do {
            try MacEnvironment.validate(request.variables)
        } catch {
            return .invalidEnvironment
        }
        if let type = request.terminalType, !MacEnvironment.isTerminalType(type) {
            return .invalidEnvironment
        }
        guard running < limits.maximumRunning else { return .tooManyPrograms }
        refill(now)
        guard tokens >= 1 else { return .tooManyStarts }
        tokens -= 1
        return nil
    }

    private mutating func refill(_ now: ContinuousClock.Instant) {
        if let last = refilledAt {
            let elapsed = now - last
            let seconds =
                Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            tokens = min(limits.startBurst, tokens + seconds * limits.startsPerSecond)
        }
        refilledAt = now
    }
}

/// The line that `mawd.log` records for a Mac program (decision 11 of decision record 0025):
/// the executable's name, the guest user ID, the Mac process ID, the duration, and the exit
/// status. Arguments, the environment, the working directory, the full path, and the bytes
/// are never part of it.
public enum MacProgramLogLine {
    /// The last component of `path`, with control and format characters replaced, at most 64
    /// bytes. It is split at the byte `/`: as a character, a slash includes the combining marks
    /// after it.
    public static func executableName(_ path: String) -> String {
        let last =
            path.utf8.split(separator: UInt8(ascii: "/")).last.map { String(Substring($0)) }
            ?? path
        return DisplayableText.make(last, replacement: "?", byteLimit: 64)
    }

    public static func ended(
        machine: String, executable: String, guestUser: UInt32?, pid: Int32,
        duration: Duration, exit: MacProgramExit
    ) -> String {
        let milliseconds =
            duration.components.seconds * 1_000 + duration.components.attoseconds
            / 1_000_000_000_000_000
        // An agent that names no user is not taken for root.
        let user = guestUser.map(String.init) ?? "unknown"
        return "\(machine): mac: \(executableName(executable)) uid \(user) pid \(pid) "
            + "ran \(milliseconds) ms, \(exit)"
    }

    /// The line for a clipboard or open request (docs/decisions/0026-clipboard-and-open.md,
    /// decision 7): its kind, such as `clipboard: copy` or `open: url`, the guest user ID, the
    /// duration once it ran, and `done` or the refusal's code; never the text, the URL, its
    /// scheme, or the path.
    public static func builtIn(
        machine: String, kind: String, guestUser: UInt32?, duration: Duration?, outcome: String
    ) -> String {
        let user = guestUser.map(String.init) ?? "unknown"
        let ran =
            duration.map {
                " ran \($0.components.seconds * 1_000 + $0.components.attoseconds / 1_000_000_000_000_000) ms,"
            } ?? ""
        return "\(machine): \(kind) uid \(user)\(ran) \(outcome)"
    }

    public static func refused(machine: String, guestUser: UInt32?, refusal: MacRefusal) -> String {
        let user = guestUser.map { "uid \($0)" } ?? "an unknown user"
        return "\(machine): mac: refused a request of \(user): \(refusal.rawValue)"
    }
}

/// Lets at most `limit` lines through per `interval`, and reports how many it held back.
public struct LogWindow: Sendable {
    public let limit: Int
    public let interval: Duration
    private var start: ContinuousClock.Instant?
    private var lines = 0
    private var suppressed = 0

    public init(limit: Int = 20, interval: Duration = .seconds(10)) {
        self.limit = limit
        self.interval = interval
    }

    /// The lines to log now: `line`, if the window has room, preceded by a count of the lines
    /// held back in the window that has just ended.
    public mutating func admit(
        _ line: String, now: ContinuousClock.Instant = .now, prefix: String
    ) -> [String] {
        var result: [String] = []
        if start == nil || now - start! >= interval {
            if suppressed > 0 {
                result.append(
                    "\(prefix): \(suppressed) more lines about Mac programs were not logged")
            }
            start = now
            lines = 0
            suppressed = 0
        }
        if lines < limit {
            lines += 1
            result.append(line)
        } else {
            suppressed += 1
        }
        return result
    }

    /// Whether lines of the current window are held back.
    public var holdsBackLines: Bool { suppressed > 0 }

    /// The count of the lines held back, if any, which is then not reported again: for the
    /// end of a window that no later line follows, and for the host's stop.
    public mutating func takeHeldBack(prefix: String) -> [String] {
        guard suppressed > 0 else { return [] }
        defer { suppressed = 0 }
        return ["\(prefix): \(suppressed) more lines about Mac programs were not logged"]
    }
}
