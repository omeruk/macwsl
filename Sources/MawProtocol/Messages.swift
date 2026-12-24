import MawCore

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// The messages that control frames carry. docs/protocol.md specifies each one.
///
/// On the wire each message is a JSON object with a single key, the message's name, whose value
/// holds its fields: `{"signal":{"name":"INT"}}`. Messages without fields have an empty object.
public enum ControlMessage: Equatable, Sendable {
    // Requests: the first control message on a connection, host to guest.

    /// Runs a command. The connection then carries the session.
    case exec(ExecRequest)
    /// Asks for `agentInfo`.
    case info
    /// Asks the guest to power off. The agent replies with `shutdownAcknowledged`.
    case shutdown
    /// Asks the agent to open a connection to the host's `AgentProtocol.dialBackPort` and to
    /// send this nonce first on it. The agent replies with `dialedBack`, and serves the dialed
    /// connection as a new one: its first request may be `exec`, `info`, or `shutdown`.
    /// Accepted only on a connection that the host opened.
    case dialBack(DialBackNonce)
    /// Asks for `sampled`: the guest's memory figures and its IPv4 address.
    case sample
    /// Tells the agent the Mac's time, in nanoseconds since 1970, which it sets the guest's clock
    /// to if they differ by more than `AgentProtocol.clockThreshold`. The agent replies with
    /// `clockSet`.
    case setClock(nanoseconds: Int64)
    /// Asks whether a stop would interrupt work that the guest does by itself. The agent replies
    /// with `stopReady`.
    case stopReadiness
    /// Asks for `packagesAudited`: the packages that an interrupted package operation left
    /// unfinished.
    case packageAudit
    /// Host to guest, as the request of a connection that the agent dialed: makes it the
    /// machine's forwarding channel (docs/protocol.md, "Forwarding").
    case forwarding
    /// Host to guest, on the forwarding channel: connect to the guest's listener on `port` over
    /// `family`'s loopback address, then dial `AgentProtocol.forwardingPort` with `nonce`.
    case connect(ForwardingConnect)
    /// Host to guest, as the request of a connection that the agent dialed: makes it the
    /// machine's DNS channel, which carries `dnsQuery` and `dnsAnswer` frames
    /// (docs/protocol.md, "DNS").
    case dns
    /// Makes a connection that the agent dialed the machine's interop channel, which carries
    /// requests to run Mac programs (docs/protocol.md, "Interop").
    case interop
    /// Interop: a request to run a Mac program; from the client to the agent, and from the
    /// agent to the host.
    case macStart(MacStart)
    /// Interop, host to guest: the request may start; one nonce per stream, in the order of
    /// `MacStart.streams`, for the agent to dial `AgentProtocol.interopStreamPort` with.
    case macAccepted(id: UInt32, nonces: [DialBackNonce])
    /// Interop: the request was refused, or the program did not start. `reason` is the Mac's
    /// reason for a failed spawn, at most 256 bytes, and nothing else.
    case macRefused(id: UInt32, refusal: MacRefusal, reason: String?)
    /// Interop, guest-local, agent to client: `count` stream connections come with this frame,
    /// as descriptors (`SCM_RIGHTS`), in the order of `MacStart.streams`.
    case macStreams(count: UInt8)
    /// Interop, host to guest: the program has started.
    case macStarted(id: UInt32)
    /// Interop, host to guest: the program has stopped, as by Ctrl-Z; the client stops too.
    case macStopped(id: UInt32)
    /// Interop, host to guest: the program has ended; the last message about it.
    case macExited(id: UInt32, exit: MacExit)
    /// Interop, guest to host: a signal that the client received, for the program.
    case macSignal(id: UInt32, signal: Signal)
    /// Interop, guest to host: the client's terminal has a new size.
    case macResize(id: UInt32, size: TerminalSize)
    /// Interop, guest to host: the client has ended; the program receives SIGHUP, and SIGKILL
    /// 2 seconds later.
    case macEnd(id: UInt32)

    // During an exec session, host to guest.

    /// No more standard input. In terminal mode, the terminal's end-of-file character is sent.
    case stdinEOF
    /// Delivers a signal: to the process group in pipe mode, to the terminal's foreground
    /// process group in terminal mode.
    case signal(Signal)
    /// Changes the terminal's window size. Ignored in pipe mode.
    case resize(TerminalSize)
    /// Asks which program runs in the foreground of the session's terminal. The agent answers
    /// with `foregroundProgram` and the same `id`, a counter of the host's, so that a late
    /// reply to a query that the host stopped waiting for never answers a later one.
    case foregroundQuery(id: UInt32)

    // Guest to host.

    /// The command started with this process ID. `workingDirectoryFallback` says why the
    /// session started in the home directory instead of the request's `workingDirectory`, when
    /// the request allowed that (`fallsBackToHome`).
    case started(pid: Int32, workingDirectoryFallback: WorkingDirectoryFallback? = nil)
    /// The command ended. The last message of an exec session.
    case exited(ExitStatus)
    /// The reply to `info`.
    case agentInfo(AgentInfo)
    /// The reply to `shutdown`: the guest is powering off.
    case shutdownAcknowledged
    /// The reply to `dialBack`: the agent has connected to the host and queued the nonce on
    /// that connection.
    case dialedBack
    /// The reply to `foregroundQuery` with the same `id`. `program` is `nil` when no program
    /// other than the session's shell is in the foreground, which is always the case in pipe
    /// mode and after the process has exited.
    case foregroundProgram(id: UInt32, program: ForegroundProcess?)
    /// The reply to `sample`.
    case sampled(GuestSample)
    /// The reply to `setClock`.
    case clockSet(ClockAdjustment)
    /// The reply to `stopReadiness`: what a stop would interrupt, or `nil` if nothing.
    case stopReady(obstacle: StopObstacle?)
    /// The reply to `packageAudit`, or `nil` while a package operation runs, when dpkg's own
    /// answer would name the packages that it is working on.
    case packagesAudited(PackageAudit?)
    /// Guest to host, on the forwarding channel: the guest's listeners on a wildcard or a
    /// loopback address, all of them, whenever they change and once when the channel opens.
    case listeners([GuestListener])
    /// Guest to host, on the forwarding channel: `connect` with `id` failed, before any dial.
    case connectFailed(id: UInt32, reason: String)
    /// A request failed, or the connection is being closed because of a protocol error.
    case error(AgentError)

    /// The message's key on the wire.
    public var name: String {
        switch self {
        case .exec: "exec"
        case .info: "info"
        case .shutdown: "shutdown"
        case .dialBack: "dialBack"
        case .sample: "sample"
        case .stdinEOF: "stdinEOF"
        case .signal: "signal"
        case .resize: "resize"
        case .foregroundQuery: "foregroundQuery"
        case .started: "started"
        case .exited: "exited"
        case .agentInfo: "agentInfo"
        case .shutdownAcknowledged: "shutdownAcknowledged"
        case .dialedBack: "dialedBack"
        case .foregroundProgram: "foregroundProgram"
        case .sampled: "sampled"
        case .setClock: "setClock"
        case .clockSet: "clockSet"
        case .stopReadiness: "stopReadiness"
        case .stopReady: "stopReady"
        case .packageAudit: "packageAudit"
        case .packagesAudited: "packagesAudited"
        case .forwarding: "forwarding"
        case .dns: "dns"
        case .interop: "interop"
        case .macStart: "macStart"
        case .macAccepted: "macAccepted"
        case .macRefused: "macRefused"
        case .macStreams: "macStreams"
        case .macStarted: "macStarted"
        case .macStopped: "macStopped"
        case .macExited: "macExited"
        case .macSignal: "macSignal"
        case .macResize: "macResize"
        case .macEnd: "macEnd"
        case .connect: "connect"
        case .listeners: "listeners"
        case .connectFailed: "connectFailed"
        case .error: "error"
        }
    }
}

/// What an exec session runs.
public enum ExecProgram: Equatable, Sendable {
    /// A program and its arguments, run as they are. A program name without a slash is
    /// searched for in the session's PATH.
    case argv([String])
    /// A command line, run by the user's shell from `/etc/passwd` as `<shell> -c <command>`.
    case shellCommand(String)
    /// The user's shell from `/etc/passwd`, as a login shell.
    case loginShell
}

extension ExecProgram: CustomStringConvertible {
    /// The command as a person would type it, for messages: `ls -l`, the shell's command line,
    /// or `the login shell`.
    public var description: String {
        switch self {
        case .argv(let argv): argv.joined(separator: " ")
        case .shellCommand(let command): command
        case .loginShell: "the login shell"
        }
    }
}

extension ExecProgram: Codable {
    private enum CodingKeys: String, CodingKey {
        case argv, shellCommand, loginShell
    }

    private struct Empty: Codable {}

    /// One key, as in control messages: `{"argv":[...]}`, `{"shellCommand":"..."}`, or
    /// `{"loginShell":{}}`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "a program has exactly one of argv, shellCommand, loginShell")
            )
        }
        switch key {
        case .argv:
            self = .argv(try container.decode([String].self, forKey: .argv))
        case .shellCommand:
            self = .shellCommand(try container.decode(String.self, forKey: .shellCommand))
        case .loginShell:
            _ = try container.decode(Empty.self, forKey: .loginShell)
            self = .loginShell
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .argv(let argv): try container.encode(argv, forKey: .argv)
        case .shellCommand(let command): try container.encode(command, forKey: .shellCommand)
        case .loginShell: try container.encode(Empty(), forKey: .loginShell)
        }
    }
}

/// A command to run in the guest.
public struct ExecRequest: Codable, Equatable, Sendable {
    public var program: ExecProgram
    /// The user to run as. `nil` means the distribution's default user, `[user] default` in
    /// `/etc/maw.conf`, or root if it names none.
    public var user: String?
    /// The locale the host prefers, such as `tr_TR.UTF-8`. The session's `LANG` is this locale
    /// if the guest has it, and `C.UTF-8` otherwise.
    public var locale: String?
    /// Environment variables, applied on top of the session's login environment.
    public var environment: [String: String]
    /// The working directory. `nil` means the user's home directory; `~` and `~/<path>` are
    /// the home directory and a path under it.
    public var workingDirectory: String?
    /// Whether the session starts in the user's home directory when it cannot enter
    /// `workingDirectory`, rather than failing. The host sets it only for a directory that it
    /// chose itself, never for one that the user named.
    public var fallsBackToHome: Bool
    /// The initial window size of a pseudo-terminal, or `nil` for separate pipes.
    public var terminal: TerminalSize?

    public init(
        program: ExecProgram, user: String? = nil, locale: String? = nil,
        environment: [String: String] = [:], workingDirectory: String? = nil,
        fallsBackToHome: Bool = false, terminal: TerminalSize? = nil
    ) {
        self.program = program
        self.user = user
        self.locale = locale
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.fallsBackToHome = fallsBackToHome
        self.terminal = terminal
    }

    /// Runs `argv` as root, as `mawd debug-boot` does on the initramfs machine.
    public init(
        argv: [String], environment: [String: String] = [:], workingDirectory: String? = nil,
        terminal: TerminalSize? = nil
    ) {
        self.init(
            program: .argv(argv), environment: environment, workingDirectory: workingDirectory,
            terminal: terminal)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        program = try container.decode(ExecProgram.self, forKey: .program)
        user = try container.decodeIfPresent(String.self, forKey: .user)
        locale = try container.decodeIfPresent(String.self, forKey: .locale)
        environment =
            try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        fallsBackToHome =
            try container.decodeIfPresent(Bool.self, forKey: .fallsBackToHome) ?? false
        terminal = try container.decodeIfPresent(TerminalSize.self, forKey: .terminal)
    }

    private enum CodingKeys: String, CodingKey {
        case program, user, locale, environment, workingDirectory, fallsBackToHome, terminal
    }

    /// Absent optional fields are left out, and `fallsBackToHome` is written only when it is
    /// true, so that a request without the fallback reads as before.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(program, forKey: .program)
        try container.encodeIfPresent(user, forKey: .user)
        try container.encodeIfPresent(locale, forKey: .locale)
        try container.encode(environment, forKey: .environment)
        try container.encodeIfPresent(workingDirectory, forKey: .workingDirectory)
        if fallsBackToHome {
            try container.encode(true, forKey: .fallsBackToHome)
        }
        try container.encodeIfPresent(terminal, forKey: .terminal)
    }
}

/// Why a session that was allowed to fall back (`ExecRequest.fallsBackToHome`) started in the
/// user's home directory. The host words the message itself; nothing from the guest is shown.
public enum WorkingDirectoryFallback: String, Codable, Equatable, Sendable {
    /// The directory is under `/mnt/mac`, and the Mac's home directory is not mounted there.
    case shareNotMounted
    /// The directory does not exist.
    case notFound
    /// The user may not enter the directory.
    case permissionDenied
    /// A component of the path is not a directory.
    case notADirectory
    /// Another error.
    case other
}

/// A terminal's window size in character cells.
public struct TerminalSize: Codable, Equatable, Sendable {
    public var rows: UInt16
    public var columns: UInt16

    public init(rows: UInt16, columns: UInt16) {
        self.rows = rows
        self.columns = columns
    }
}

/// The program in the foreground of a session's terminal, other than the session's shell: the
/// terminal's foreground process group.
public struct ForegroundProcess: Equatable, Sendable {
    /// The foreground process group's ID in the guest.
    public var processGroup: Int32
    /// The command name of the group's leader, as `/proc/<pid>/comm` shows it: at most 15
    /// bytes. `nil` when the leader has exited, as it may have in a pipeline. It comes from the
    /// guest; a host sanitizes it before showing it (`ForegroundAnswer`).
    public var name: String?

    public init(processGroup: Int32, name: String?) {
        self.processGroup = processGroup
        self.name = name
    }
}

/// How a process ended.
public enum ExitStatus: Equatable, Sendable, CustomStringConvertible {
    /// It exited with this code (0 to 255).
    case exited(code: Int32)
    /// A signal ended it. The number is Linux's, whatever the host's numbering.
    case signaled(signal: Int32)

    /// The status a shell (and ssh) reports: the exit code, or 128 plus the signal number.
    public var shellStatus: Int32 {
        switch self {
        case .exited(let code): code
        case .signaled(let signal): 128 + signal
        }
    }

    public var description: String {
        switch self {
        case .exited(let code):
            "exited with code \(code)"
        case .signaled(let number):
            if let signal = Signal(linuxNumber: number) {
                "ended by SIG\(signal.rawValue)"
            } else {
                "ended by signal \(number)"
            }
        }
    }
}

/// What `info` returns.
public struct AgentInfo: Codable, Equatable, Sendable {
    public var agentVersion: String
    public var protocolVersion: UInt32
    /// `uname -r`, for example `6.18.2-maw`.
    public var kernelRelease: String
    /// Time since the guest kernel booted.
    public var uptimeMilliseconds: UInt64
    /// Whether `/proc/self/mountinfo` shows the Mac's home directory mounted at `/mnt/mac`
    /// (protocol version 6). It comes from the guest, so the host only displays it.
    public var macShareMounted: Bool
    /// The features that the distribution's `/etc/maw.conf` turned off at this start (protocol
    /// version 13), in the order of `GuestFeature`. For display only, like every field here.
    public var featuresOff: [GuestFeature]
    /// Whether the swap file of `maw.swap` is in use (protocol version 13).
    public var swapActive: Bool

    public init(
        agentVersion: String, protocolVersion: UInt32, kernelRelease: String,
        uptimeMilliseconds: UInt64, macShareMounted: Bool, featuresOff: [GuestFeature] = [],
        swapActive: Bool = false
    ) {
        self.featuresOff = featuresOff
        self.swapActive = swapActive
        self.agentVersion = agentVersion
        self.protocolVersion = protocolVersion
        self.kernelRelease = kernelRelease
        self.uptimeMilliseconds = uptimeMilliseconds
        self.macShareMounted = macShareMounted
    }
}

/// What `sample` returns: figures that only the guest knows. They come from the guest, which
/// can report anything for its own machine, so they are only displayed.
public struct GuestSample: Equatable, Sendable {
    /// `MemTotal` from `/proc/meminfo`.
    public var memoryTotalBytes: UInt64
    /// `MemAvailable` from `/proc/meminfo`; never more than `memoryTotalBytes`.
    public var memoryAvailableBytes: UInt64
    /// The IPv4 address of the interface of the default route, in dotted decimal, or `nil`
    /// without a default route or an address on its interface.
    public var ipv4Address: String?
    /// The user that sessions run as by default now (protocol version 13): `[user] default` of
    /// `/etc/maw.conf` if that user exists, and otherwise root.
    public var defaultUser: String

    public init(
        memoryTotalBytes: UInt64, memoryAvailableBytes: UInt64, ipv4Address: String?,
        defaultUser: String
    ) {
        self.defaultUser = defaultUser
        self.memoryTotalBytes = memoryTotalBytes
        self.memoryAvailableBytes = memoryAvailableBytes
        self.ipv4Address = ipv4Address
    }

    /// Memory in use: `MemTotal` minus `MemAvailable`, which `free` reports as used.
    public var memoryUsedBytes: UInt64 { memoryTotalBytes - memoryAvailableBytes }

    /// Whether `text` is an IPv4 address in dotted decimal: four numbers from 0 to 255, each
    /// of one to three digits.
    public static func isIPv4Address(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4
            && parts.allSatisfy { part in
                (1...3).contains(part.count) && part.allSatisfy { $0.isASCII && $0.isNumber }
                    && Int(part).map { $0 <= 255 } == true
            }
    }
}

/// What the agent did with the Mac's time.
public struct ClockAdjustment: Codable, Equatable, Sendable {
    /// The Mac's time less the guest's, before any change.
    public var offsetNanoseconds: Int64
    /// Whether the agent set the guest's clock.
    public var adjusted: Bool

    public init(offsetNanoseconds: Int64, adjusted: Bool) {
        self.offsetNanoseconds = offsetNanoseconds
        self.adjusted = adjusted
    }
}

/// The host's request, on the forwarding channel, for one forwarded connection
/// (docs/protocol.md, "Forwarding").
public struct ForwardingConnect: Equatable, Sendable {
    /// Which of the guest's loopback addresses the agent connects to: 127.0.0.1 or ::1.
    public enum Family: String, Codable, Equatable, Sendable {
        case ipv4
        case ipv6
    }

    /// The longest `connectFailed` reason either side accepts, in UTF-8 bytes.
    public static let maximumReasonSize = 256

    /// Chosen by the host; `connectFailed` names it.
    public var id: UInt32
    public var port: UInt16
    public var family: Family
    /// The first frame of the connection that the agent dials to
    /// `AgentProtocol.forwardingPort`.
    public var nonce: DialBackNonce

    public init(id: UInt32, port: UInt16, family: Family, nonce: DialBackNonce) {
        self.id = id
        self.port = port
        self.family = family
        self.nonce = nonce
    }
}

/// An error the agent reports.
public struct AgentError: Codable, Equatable, Sendable, CustomStringConvertible {
    public enum Code: String, Codable, Equatable, Sendable, CaseIterable {
        /// The two sides speak different protocol versions; `hostVersion` and `guestVersion`
        /// name them.
        case versionMismatch
        /// A frame was malformed, oversized, truncated, of an unknown type, or out of place.
        case protocolViolation
        /// The program was not found in PATH, or the path does not exist. Shells report 127.
        case commandNotFound
        /// The program exists but cannot be executed. Shells report 126.
        case permissionDenied
        /// The process could not be started for another reason, such as a missing working
        /// directory.
        case spawnFailed
        /// The guest could not be asked to power off.
        case shutdownFailed
        /// The agent is serving as many connections as it allows.
        case busy
        /// The requested user, or the default user that `/etc/maw.conf` names, does not exist.
        case userNotFound
        /// The agent could not connect to the host in reply to `dialBack`: no source port
        /// below 1024 was free, or the connection failed or timed out.
        case dialBackFailed
        /// The agent could not read its memory figures for `sample`, for example because
        /// `/proc/meminfo` has no `MemAvailable`.
        case sampleFailed
        /// The agent could not set the guest's clock for `setClock`.
        case clockFailed
        /// The agent could not tell whether a stop would interrupt work (`stopReadiness`).
        case readinessFailed
        /// The agent could not run dpkg for `packageAudit`.
        case auditFailed
    }

    public var code: Code
    public var message: String
    public var hostVersion: UInt32?
    public var guestVersion: UInt32?
    /// With `userNotFound`: the user that does not exist.
    public var user: String?

    public init(
        _ code: Code, _ message: String, hostVersion: UInt32? = nil, guestVersion: UInt32? = nil,
        user: String? = nil
    ) {
        self.code = code
        self.message = message
        self.hostVersion = hostVersion
        self.guestVersion = guestVersion
        self.user = user
    }

    public var description: String { "\(code.rawValue): \(message)" }
}

/// A signal, named rather than numbered: macOS and Linux number several signals differently
/// (SIGUSR1, SIGCHLD, SIGSTOP, and others), so a number would be read differently on each
/// side.
public enum Signal: String, Codable, Equatable, Sendable, CaseIterable {
    case hup = "HUP"
    case int = "INT"
    case quit = "QUIT"
    case ill = "ILL"
    case trap = "TRAP"
    case abrt = "ABRT"
    case bus = "BUS"
    case fpe = "FPE"
    case kill = "KILL"
    case usr1 = "USR1"
    case segv = "SEGV"
    case usr2 = "USR2"
    case pipe = "PIPE"
    case alrm = "ALRM"
    case term = "TERM"
    case chld = "CHLD"
    case cont = "CONT"
    case stop = "STOP"
    case tstp = "TSTP"
    case ttin = "TTIN"
    case ttou = "TTOU"
    case urg = "URG"
    case xcpu = "XCPU"
    case xfsz = "XFSZ"
    case vtalrm = "VTALRM"
    case prof = "PROF"
    case winch = "WINCH"
    case io = "IO"
    case sys = "SYS"

    /// The signal's number on Linux (arm64 and x86_64 agree).
    public var linuxNumber: Int32 {
        switch self {
        case .hup: 1
        case .int: 2
        case .quit: 3
        case .ill: 4
        case .trap: 5
        case .abrt: 6
        case .bus: 7
        case .fpe: 8
        case .kill: 9
        case .usr1: 10
        case .segv: 11
        case .usr2: 12
        case .pipe: 13
        case .alrm: 14
        case .term: 15
        case .chld: 17
        case .cont: 18
        case .stop: 19
        case .tstp: 20
        case .ttin: 21
        case .ttou: 22
        case .urg: 23
        case .xcpu: 24
        case .xfsz: 25
        case .vtalrm: 26
        case .prof: 27
        case .winch: 28
        case .io: 29
        case .sys: 31
        }
    }

    public init?(linuxNumber: Int32) {
        guard let signal = Self.allCases.first(where: { $0.linuxNumber == linuxNumber }) else {
            return nil
        }
        self = signal
    }
}

// MARK: JSON

extension ControlMessage: Codable {
    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init(_ name: String) {
            stringValue = name
        }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            nil
        }
    }

    private struct Empty: Codable {}

    private struct SignalFields: Codable {
        var name: Signal
    }

    private struct DialBackFields: Codable {
        var nonce: String
    }

    private struct StartedFields: Codable {
        var pid: Int32
        var workingDirectoryFallback: WorkingDirectoryFallback?
    }

    private struct ExitedFields: Codable {
        var code: Int32?
        var signal: Int32?
    }

    private struct ForegroundQueryFields: Codable {
        var id: UInt32
    }

    private struct ForegroundProgramFields: Codable {
        var id: UInt32
        var processGroup: Int32?
        var name: String?
    }

    private struct SampledFields: Codable {
        var memoryTotalBytes: UInt64
        var memoryAvailableBytes: UInt64
        var ipv4Address: String?
        var defaultUser: String
    }

    private struct SetClockFields: Codable {
        var nanoseconds: Int64
    }

    private struct StopReadyFields: Codable {
        var obstacle: StopObstacle?
    }

    private struct PackagesAuditedFields: Codable {
        var audit: PackageAudit?
    }

    private struct ConnectFields: Codable {
        var id: UInt32
        var port: UInt16
        var family: ForwardingConnect.Family
        var nonce: String
    }

    private struct ListenersFields: Codable {
        var listeners: [GuestListener]
    }

    private struct ConnectFailedFields: Codable {
        var id: UInt32
        var reason: String
    }

    private struct MacProgramFields: Codable {
        var named: String?
        var shared: String?
        var clipboard: ClipboardOperation?
        var open: String?
    }

    private struct MacStartFields: Codable {
        var id: UInt32
        var caller: MacCaller?
        var user: UInt32?
        var program: MacProgramFields
        var arguments: [String]
        var environment: [String: String]
        var workingDirectory: String
        var terminal: MacTerminal?
        var sharedOutput: Bool?
    }

    private struct MacAcceptedFields: Codable {
        var id: UInt32
        var nonces: [String]
    }

    private struct MacRefusedFields: Codable {
        var id: UInt32
        var refusal: MacRefusal
        var reason: String?
    }

    private struct MacStreamsFields: Codable {
        var count: UInt8
    }

    private struct MacIDFields: Codable {
        var id: UInt32
    }

    private struct MacExitedFields: Codable {
        var id: UInt32
        var code: Int32?
        var signal: Signal?
    }

    private struct MacSignalFields: Codable {
        var id: UInt32
        var name: Signal
    }

    private struct MacResizeFields: Codable {
        var id: UInt32
        var rows: UInt16
        var columns: UInt16
    }

    /// The most bytes of a `macRefused` reason, the Mac's `strerror`.
    public static let maximumMacReasonSize = 256

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        let key = Key(name)
        switch self {
        case .exec(let request):
            try container.encode(request, forKey: key)
        case .info, .shutdown, .sample, .stdinEOF, .shutdownAcknowledged, .dialedBack,
            .forwarding, .dns, .interop, .stopReadiness, .packageAudit:
            try container.encode(Empty(), forKey: key)
        case .macStart(let start):
            let program: MacProgramFields
            switch start.program {
            case .named(let name): program = MacProgramFields(named: name)
            case .shared(let path): program = MacProgramFields(shared: path)
            case .clipboard(let operation): program = MacProgramFields(clipboard: operation)
            case .open(let target): program = MacProgramFields(open: target)
            }
            try container.encode(
                MacStartFields(
                    id: start.id, caller: start.caller, user: start.user, program: program,
                    arguments: start.arguments, environment: start.environment,
                    workingDirectory: start.workingDirectory, terminal: start.terminal,
                    sharedOutput: start.sharedOutput ? true : nil), forKey: key)
        case .macAccepted(let id, let nonces):
            try container.encode(
                MacAcceptedFields(id: id, nonces: nonces.map(\.hexadecimal)), forKey: key)
        case .macRefused(let id, let refusal, let reason):
            try container.encode(
                MacRefusedFields(id: id, refusal: refusal, reason: reason), forKey: key)
        case .macStreams(let count):
            try container.encode(MacStreamsFields(count: count), forKey: key)
        case .macStarted(let id), .macStopped(let id), .macEnd(let id):
            try container.encode(MacIDFields(id: id), forKey: key)
        case .macExited(let id, .code(let code)):
            try container.encode(MacExitedFields(id: id, code: code), forKey: key)
        case .macExited(let id, .signal(let signal)):
            try container.encode(MacExitedFields(id: id, signal: signal), forKey: key)
        case .macSignal(let id, let signal):
            try container.encode(MacSignalFields(id: id, name: signal), forKey: key)
        case .macResize(let id, let size):
            try container.encode(
                MacResizeFields(id: id, rows: size.rows, columns: size.columns), forKey: key)
        case .dialBack(let nonce):
            try container.encode(DialBackFields(nonce: nonce.hexadecimal), forKey: key)
        case .signal(let signal):
            try container.encode(SignalFields(name: signal), forKey: key)
        case .resize(let size):
            try container.encode(size, forKey: key)
        case .foregroundQuery(let id):
            try container.encode(ForegroundQueryFields(id: id), forKey: key)
        case .foregroundProgram(let id, let program):
            try container.encode(
                ForegroundProgramFields(
                    id: id, processGroup: program?.processGroup, name: program?.name),
                forKey: key)
        case .started(let pid, let fallback):
            try container.encode(
                StartedFields(pid: pid, workingDirectoryFallback: fallback), forKey: key)
        case .exited(.exited(let code)):
            try container.encode(ExitedFields(code: code), forKey: key)
        case .exited(.signaled(let signal)):
            try container.encode(ExitedFields(signal: signal), forKey: key)
        case .agentInfo(let info):
            try container.encode(info, forKey: key)
        case .sampled(let sample):
            try container.encode(
                SampledFields(
                    memoryTotalBytes: sample.memoryTotalBytes,
                    memoryAvailableBytes: sample.memoryAvailableBytes,
                    ipv4Address: sample.ipv4Address, defaultUser: sample.defaultUser),
                forKey: key)
        case .setClock(let nanoseconds):
            try container.encode(SetClockFields(nanoseconds: nanoseconds), forKey: key)
        case .clockSet(let adjustment):
            try container.encode(adjustment, forKey: key)
        case .stopReady(let obstacle):
            try container.encode(StopReadyFields(obstacle: obstacle), forKey: key)
        case .packagesAudited(let audit):
            try container.encode(PackagesAuditedFields(audit: audit), forKey: key)
        case .connect(let request):
            try container.encode(
                ConnectFields(
                    id: request.id, port: request.port, family: request.family,
                    nonce: request.nonce.hexadecimal), forKey: key)
        case .listeners(let listeners):
            try container.encode(ListenersFields(listeners: listeners), forKey: key)
        case .connectFailed(let id, let reason):
            try container.encode(ConnectFailedFields(id: id, reason: reason), forKey: key)
        case .error(let error):
            try container.encode(error, forKey: key)
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "a control message must have exactly one key"))
        }
        switch key.stringValue {
        case "exec":
            self = .exec(try container.decode(ExecRequest.self, forKey: key))
        case "info":
            _ = try container.decode(Empty.self, forKey: key)
            self = .info
        case "shutdown":
            _ = try container.decode(Empty.self, forKey: key)
            self = .shutdown
        case "dialBack":
            let text = try container.decode(DialBackFields.self, forKey: key).nonce
            guard let nonce = DialBackNonce(hexadecimal: text) else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath + [key],
                        debugDescription: "the nonce is not "
                            + "\(AgentProtocol.dialBackNonceSize * 2) lowercase hexadecimal digits"
                    ))
            }
            self = .dialBack(nonce)
        case "dialedBack":
            _ = try container.decode(Empty.self, forKey: key)
            self = .dialedBack
        case "sample":
            _ = try container.decode(Empty.self, forKey: key)
            self = .sample
        case "sampled":
            self = .sampled(try Self.sample(container.decode(SampledFields.self, forKey: key)))
        case "setClock":
            self = .setClock(
                nanoseconds: try container.decode(SetClockFields.self, forKey: key).nanoseconds)
        case "clockSet":
            self = .clockSet(try container.decode(ClockAdjustment.self, forKey: key))
        case "stopReadiness":
            _ = try container.decode(Empty.self, forKey: key)
            self = .stopReadiness
        case "stopReady":
            self = .stopReady(
                obstacle: try container.decode(StopReadyFields.self, forKey: key).obstacle)
        case "packageAudit":
            _ = try container.decode(Empty.self, forKey: key)
            self = .packageAudit
        case "packagesAudited":
            self = .packagesAudited(
                try container.decode(PackagesAuditedFields.self, forKey: key).audit)
        case "stdinEOF":
            _ = try container.decode(Empty.self, forKey: key)
            self = .stdinEOF
        case "signal":
            self = .signal(try container.decode(SignalFields.self, forKey: key).name)
        case "resize":
            self = .resize(try container.decode(TerminalSize.self, forKey: key))
        case "foregroundQuery":
            self = .foregroundQuery(
                id: try container.decode(ForegroundQueryFields.self, forKey: key).id)
        case "foregroundProgram":
            let fields = try container.decode(ForegroundProgramFields.self, forKey: key)
            switch (fields.processGroup, fields.name) {
            case (nil, nil):
                self = .foregroundProgram(id: fields.id, program: nil)
            case (let group?, let name):
                self = .foregroundProgram(
                    id: fields.id, program: ForegroundProcess(processGroup: group, name: name))
            case (nil, _?):
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath + [key],
                        debugDescription: "foregroundProgram has a name without a processGroup"))
            }
        case "started":
            let fields = try container.decode(StartedFields.self, forKey: key)
            self = .started(
                pid: fields.pid, workingDirectoryFallback: fields.workingDirectoryFallback)
        case "exited":
            let fields = try container.decode(ExitedFields.self, forKey: key)
            switch (fields.code, fields.signal) {
            case (let code?, nil):
                self = .exited(.exited(code: code))
            case (nil, let signal?):
                self = .exited(.signaled(signal: signal))
            default:
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath + [key],
                        debugDescription: "exited needs exactly one of code and signal"))
            }
        case "agentInfo":
            self = .agentInfo(try container.decode(AgentInfo.self, forKey: key))
        case "shutdownAcknowledged":
            _ = try container.decode(Empty.self, forKey: key)
            self = .shutdownAcknowledged
        case "forwarding":
            _ = try container.decode(Empty.self, forKey: key)
            self = .forwarding
        case "dns":
            _ = try container.decode(Empty.self, forKey: key)
            self = .dns
        case "interop":
            _ = try container.decode(Empty.self, forKey: key)
            self = .interop
        case "macStart":
            self = .macStart(try Self.macStart(container.decode(MacStartFields.self, forKey: key)))
        case "macAccepted":
            let fields = try container.decode(MacAcceptedFields.self, forKey: key)
            let nonces = fields.nonces.compactMap(DialBackNonce.init(hexadecimal:))
            guard nonces.count == fields.nonces.count, (0...3).contains(nonces.count) else {
                throw Self.corrupted("macAccepted needs 0 to 3 nonces of 64 hexadecimal digits")
            }
            self = .macAccepted(id: fields.id, nonces: nonces)
        case "macRefused":
            let fields = try container.decode(MacRefusedFields.self, forKey: key)
            guard (fields.reason?.utf8.count ?? 0) <= Self.maximumMacReasonSize else {
                throw Self.corrupted(
                    "macRefused has a reason longer than \(Self.maximumMacReasonSize) bytes")
            }
            self = .macRefused(id: fields.id, refusal: fields.refusal, reason: fields.reason)
        case "macStreams":
            let count = try container.decode(MacStreamsFields.self, forKey: key).count
            guard (0...3).contains(count) else {
                throw Self.corrupted("macStreams needs 0 to 3 streams")
            }
            self = .macStreams(count: count)
        case "macStarted":
            self = .macStarted(id: try container.decode(MacIDFields.self, forKey: key).id)
        case "macStopped":
            self = .macStopped(id: try container.decode(MacIDFields.self, forKey: key).id)
        case "macEnd":
            self = .macEnd(id: try container.decode(MacIDFields.self, forKey: key).id)
        case "macExited":
            let fields = try container.decode(MacExitedFields.self, forKey: key)
            switch (fields.code, fields.signal) {
            case (let code?, nil): self = .macExited(id: fields.id, exit: .code(code))
            case (nil, let signal?): self = .macExited(id: fields.id, exit: .signal(signal))
            default: throw Self.corrupted("macExited needs exactly one of code and signal")
            }
        case "macSignal":
            let fields = try container.decode(MacSignalFields.self, forKey: key)
            self = .macSignal(id: fields.id, signal: fields.name)
        case "macResize":
            let fields = try container.decode(MacResizeFields.self, forKey: key)
            guard fields.rows > 0, fields.columns > 0 else {
                throw Self.corrupted("macResize needs 1 to 65535 rows and columns")
            }
            self = .macResize(
                id: fields.id, size: TerminalSize(rows: fields.rows, columns: fields.columns))
        case "connect":
            let fields = try container.decode(ConnectFields.self, forKey: key)
            guard fields.port != 0, let nonce = DialBackNonce(hexadecimal: fields.nonce) else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath + [key],
                        debugDescription: "connect needs a port from 1 to 65535 and a nonce of "
                            + "\(AgentProtocol.dialBackNonceSize * 2) lowercase hexadecimal digits"
                    ))
            }
            self = .connect(
                ForwardingConnect(
                    id: fields.id, port: fields.port, family: fields.family, nonce: nonce))
        case "listeners":
            let listeners = try container.decode(ListenersFields.self, forKey: key).listeners
            guard listeners.count <= AgentProtocol.maximumListeners,
                listeners.allSatisfy({ $0.port != 0 }),
                Set(listeners).count == listeners.count
            else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath + [key],
                        debugDescription: "listeners must be at most "
                            + "\(AgentProtocol.maximumListeners) distinct listeners on ports from "
                            + "1 to 65535"))
            }
            self = .listeners(listeners)
        case "connectFailed":
            let fields = try container.decode(ConnectFailedFields.self, forKey: key)
            guard fields.reason.utf8.count <= ForwardingConnect.maximumReasonSize else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath + [key],
                        debugDescription: "connectFailed has a reason longer than "
                            + "\(ForwardingConnect.maximumReasonSize) bytes"))
            }
            self = .connectFailed(id: fields.id, reason: fields.reason)
        case "error":
            self = .error(try container.decode(AgentError.self, forKey: key))
        default:
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "unknown control message '\(key.stringValue)'"))
        }
    }

    private static func corrupted(_ description: String) -> DecodingError {
        .dataCorrupted(.init(codingPath: [], debugDescription: description))
    }

    /// Checks a `macStart` request, which comes from the guest: exactly one program, a
    /// non-empty argument vector, an absolute working directory, and a terminal with a size.
    private static func macStart(_ fields: MacStartFields) throws -> MacStart {
        let program: MacProgram
        let given = fields.program
        switch (given.named, given.shared, given.clipboard, given.open) {
        case (let name?, nil, nil, nil) where !name.isEmpty: program = .named(name)
        case (nil, let path?, nil, nil) where path.hasPrefix("/"): program = .shared(path)
        case (nil, nil, let operation?, nil): program = .clipboard(operation)
        case (nil, nil, nil, let target?) where !target.isEmpty: program = .open(target)
        default:
            throw corrupted("macStart needs exactly one program: named, shared, clipboard, or open")
        }
        if program.isBuiltIn, fields.terminal != nil || fields.sharedOutput == true {
            throw corrupted("a clipboard or open request has no terminal and no shared output")
        }
        guard !fields.arguments.isEmpty, fields.workingDirectory.hasPrefix("/") else {
            throw corrupted("macStart needs arguments and an absolute working directory")
        }
        if let terminal = fields.terminal, terminal.rows == 0 || terminal.columns == 0 {
            throw corrupted("macStart's terminal needs 1 to 65535 rows and columns")
        }
        return MacStart(
            id: fields.id, caller: fields.caller, user: fields.user, program: program,
            arguments: fields.arguments, environment: fields.environment,
            workingDirectory: fields.workingDirectory, terminal: fields.terminal,
            sharedOutput: fields.sharedOutput ?? false)
    }

    /// Checks a `sampled` reply, which comes from the guest: available memory within the total,
    /// and an address only in dotted decimal.
    private static func sample(_ fields: SampledFields) throws -> GuestSample {
        guard fields.memoryAvailableBytes <= fields.memoryTotalBytes else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: [Key("sampled")],
                    debugDescription: "sampled has more available memory than its total"))
        }
        if let address = fields.ipv4Address, !GuestSample.isIPv4Address(address) {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: [Key("sampled")],
                    debugDescription: "sampled has an ipv4Address that is not an IPv4 address"))
        }
        return GuestSample(
            memoryTotalBytes: fields.memoryTotalBytes,
            memoryAvailableBytes: fields.memoryAvailableBytes, ipv4Address: fields.ipv4Address,
            defaultUser: fields.defaultUser)
    }

    /// The message as JSON with sorted keys.
    public func encodedJSON() -> [UInt8] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return Array(try encoder.encode(self))
        } catch {
            // Every field is a string, an integer, or a container of those, all of which
            // JSONEncoder always encodes.
            preconditionFailure("encoding \(name) failed: \(error)")
        }
    }

    /// Decodes a message from JSON. Any failure is a `FrameError.malformedControl`.
    public init(json: [UInt8]) throws(FrameError) {
        do {
            self = try JSONDecoder().decode(ControlMessage.self, from: Data(json))
        } catch let error as DecodingError {
            throw .malformedControl(Self.describe(error))
        } catch {
            throw .malformedControl("\(error)")
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        let context: DecodingError.Context
        switch error {
        case .dataCorrupted(let c), .keyNotFound(_, let c), .typeMismatch(_, let c),
            .valueNotFound(_, let c):
            context = c
        @unknown default:
            return "\(error)"
        }
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
    }
}
