/// Who asks to run a Mac program, as the agent found it (docs/decisions/0025-mac-commands.md,
/// decision 7).
public enum MacCaller: String, Codable, Equatable, Sendable {
    /// User ID 0 in the agent's namespaces.
    case root
    /// The distribution's default user, in the agent's namespaces.
    case defaultUser
}

/// Why a request to run a Mac program was refused before the program started. The guest's
/// client words the message from the code; no text from the Mac is shown, except the Mac's
/// reason for a failed spawn, which the daemon produces.
public enum MacRefusal: String, Codable, Equatable, Sendable, CaseIterable, Error {
    /// The distribution's switch on the Mac is off.
    case switchedOff
    /// `[interop] enabled = false` in the distribution's own `/etc/maw.conf`.
    case switchedOffInGuest
    /// A guest user other than root and the default user asked.
    case userNotAllowed
    /// A process in another namespace, as in a container, asked.
    case otherNamespace
    /// The daemon's channel is not open, so the Mac cannot be reached.
    case unreachable
    /// The machine is stopping.
    case machineStopping
    /// The distribution runs as many Mac programs as it may.
    case tooManyPrograms
    /// Programs are started faster than the daemon allows.
    case tooManyStarts
    /// Too many programs are starting at once, or the agent serves as many clients as it may.
    case busy
    /// The argument vector is beyond its limits.
    case argumentsTooLarge
    /// An argument or a variable is not valid UTF-8, which macOS needs.
    case notUTF8
    /// The environment that `MAWENV` names is beyond its limits, or `TERM` is not valid.
    case invalidEnvironment
    /// A Mach-O file outside `/mnt/mac`, or while the share is not mounted, has no Mac path.
    case notShared
    /// The program does not exist on the Mac: status 127.
    case notFound
    /// The program exists but could not be started: status 126, with the Mac's reason.
    case notExecutable
    /// The request is malformed.
    case invalidRequest
    /// Clipboard and open (docs/decisions/0026-clipboard-and-open.md, decision 5): the owner's
    /// screen is locked.
    case sessionLocked
    /// Clipboard and open: the owner's session is not on the console, as with fast user
    /// switching, or the daemon cannot read it.
    case notOnConsole
    /// Paste: the clipboard's item is marked concealed or transient.
    case clipboardConcealed
    /// Copy or paste: the text is larger than `ClipboardText.maximumSize`.
    case clipboardTooLarge
    /// Copy or paste: the text is not valid UTF-8, or cannot be given as UTF-8 without loss.
    case clipboardNotUTF8
    /// Copy or paste: macOS denies the daemon the clipboard, or the write failed.
    case clipboardUnavailable
    /// Open: a URL of a scheme other than `http`, `https`, and `mailto`, or one that is not
    /// valid.
    case openSchemeRefused
    /// Open: a file of a refused type; `reason` is an `OpenRefusedKind`.
    case openTypeRefused
    /// Open: the real path lies outside the Mac's home directory.
    case openOutsideHome
    /// Open: the file does not exist on the Mac.
    case openNotFound
    /// Open: Launch Services did not open it; `reason` is its text.
    case openFailed

    /// The status a Linux shell reports for it, for a Mac program.
    public var status: Int32 { self == .notFound ? 127 : 126 }

    /// The status for a request of `program`: a Mac program's, as `status`, or the built-in
    /// command's own (docs/decisions/0026-clipboard-and-open.md, decision 6).
    public func status(for program: MacProgram) -> Int32 {
        switch program {
        case .named, .shared:
            return status
        case .clipboard:
            switch self {
            case .sessionLocked, .notOnConsole, .clipboardConcealed, .clipboardTooLarge,
                .clipboardNotUTF8, .clipboardUnavailable:
                return 1
            default:
                return 126
            }
        case .open:
            switch self {
            case .openNotFound:
                return 2
            case .sessionLocked, .notOnConsole, .openSchemeRefused, .openTypeRefused,
                .openOutsideHome, .openFailed, .notShared:
                return 4
            default:
                return 126
            }
        }
    }
}

/// What the clipboard request does.
public enum ClipboardOperation: String, Codable, Equatable, Sendable {
    /// `pbcopy`: the guest's standard input replaces the clipboard.
    case copy
    /// `pbpaste`: the clipboard's text goes to the guest's standard output.
    case paste
}

/// Why a file is not opened, in `openTypeRefused`'s reason
/// (docs/decisions/0026-clipboard-and-open.md, decision 4).
public enum OpenRefusedKind: String, Equatable, Sendable, CaseIterable {
    case executable
    case bundle
    case terminalFile
    case installer
    case diskImage
    case locationFile
    case profile
    case shortcut
    case walletPass
    /// A certificate, a keychain, or a key store such as PKCS#12 or PKCS#7.
    case certificate
    case font
    case calendar
    case contact
    case book
    /// Neither a regular file nor a folder.
    case special
}

/// What a request runs on the Mac: a program that `mac` names, as given, which the daemon
/// searches for in the Mac's fixed `PATH` if it has no `/`, or a Mach-O file under `/mnt/mac`,
/// by its guest path, which the daemon translates from its own home directory. The built-in
/// requests start no Mac program: the daemon itself reads or writes the clipboard, or opens a
/// URL or a path under `/mnt/mac` (docs/decisions/0026-clipboard-and-open.md).
public enum MacProgram: Equatable, Sendable {
    case named(String)
    case shared(String)
    case clipboard(ClipboardOperation)
    /// A URL, or an absolute guest path under `/mnt/mac`.
    case open(String)

    /// Whether the daemon carries out the request itself.
    public var isBuiltIn: Bool {
        switch self {
        case .named, .shared: false
        case .clipboard, .open: true
        }
    }
}

/// The pseudo-terminal of a Mac program in terminal mode
/// (docs/decisions/0025-mac-commands.md, decision 4).
public struct MacTerminal: Codable, Equatable, Sendable {
    public var rows: UInt16
    public var columns: UInt16
    /// The guest's `TERM`, or `nil` if it has none.
    public var type: String?
    /// Whether the program's standard error is the pseudo-terminal too, because the guest's is
    /// a terminal; otherwise it is a stream of its own.
    public var standardError: Bool

    public init(rows: UInt16, columns: UInt16, type: String?, standardError: Bool) {
        self.rows = rows
        self.columns = columns
        self.type = type
        self.standardError = standardError
    }
}

/// One connection that carries a Mac program's bytes, in the order of `MacStart.streams`.
public enum MacStream: String, Equatable, Sendable {
    /// Terminal mode: the pseudo-terminal's input and output.
    case terminal
    /// Pipe mode: standard input, guest to Mac.
    case input
    /// Pipe mode: standard output, Mac to guest, and standard error when they share it.
    case output
    /// Standard error, Mac to guest, when it is a stream of its own.
    case error
}

/// A request to run a Mac program: from the guest's client to the agent, which fills in
/// `caller` and `user`, and from the agent to the daemon on the interop channel.
public struct MacStart: Equatable, Sendable {
    /// The request's number on the channel, which the agent chooses; 0 from the client.
    public var id: UInt32
    /// The caller's class, which only the agent fills in.
    public var caller: MacCaller?
    /// The caller's guest user ID, which only the agent fills in, for the log.
    public var user: UInt32?
    public var program: MacProgram
    /// The argument vector, `argv[0]` included, passed unchanged.
    public var arguments: [String]
    /// The variables that the guest's `MAWENV` names, with their values.
    public var environment: [String: String]
    /// The guest's working directory, an absolute path.
    public var workingDirectory: String
    /// Present in terminal mode.
    public var terminal: MacTerminal?
    /// Pipe mode: standard output and standard error are the same open file in the guest, so
    /// that they share one stream and keep their order.
    public var sharedOutput: Bool

    public init(
        id: UInt32 = 0, caller: MacCaller? = nil, user: UInt32? = nil, program: MacProgram,
        arguments: [String], environment: [String: String] = [:], workingDirectory: String,
        terminal: MacTerminal? = nil, sharedOutput: Bool = false
    ) {
        self.id = id
        self.caller = caller
        self.user = user
        self.program = program
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.terminal = terminal
        self.sharedOutput = sharedOutput
    }

    /// The connections that carry the program's bytes, in the order of `macAccepted`'s nonces
    /// and of the descriptors that the client receives.
    public var streams: [MacStream] {
        switch program {
        case .clipboard(.copy): return [.input]
        case .clipboard(.paste): return [.output]
        case .open: return []
        case .named, .shared: break
        }
        if let terminal {
            return terminal.standardError ? [.terminal] : [.terminal, .error]
        }
        return sharedOutput ? [.input, .output] : [.input, .output, .error]
    }
}

/// How a Mac program ended, as the guest learns it: its exit code, or the signal that ended it,
/// by name. A Mac signal without a Linux name arrives as the code 128 plus its Mac number.
public enum MacExit: Equatable, Sendable {
    case code(Int32)
    case signal(Signal)

    /// The status that a Linux shell reports.
    public var status: Int32 {
        switch self {
        case .code(let code): code
        case .signal(let signal): 128 + signal.linuxNumber
        }
    }
}
