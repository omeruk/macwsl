import CMawSystem
import MawCore
import MawProtocol

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// The guest's side of a Mac program (docs/decisions/0025-mac-commands.md): the agent's binary
/// run as `mac <command>` or as `/run/maw/mac-exec`, the `binfmt_misc` interpreter of Mach-O
/// files. It runs as the calling user, asks the agent, receives one connection per stream, and
/// relays its own standard input, output, and error until the program ends, with its exit
/// status.
public enum MacClient {
    /// How the binary was started.
    public enum Mode: Sendable, Equatable {
        /// `mac <command> [<argument>…]`.
        case launcher
        /// `mac-exec <path> <argv[0]> [<argument>…]`, from `binfmt_misc` with `P` and `F`.
        case binfmt
        /// `pbcopy`: standard input to the Mac's clipboard
        /// (docs/decisions/0026-clipboard-and-open.md).
        case copy
        /// `pbpaste`: the Mac's clipboard to standard output.
        case paste
        /// `xdg-open <URL or file>`, also as `x-www-browser`: opens it on the Mac.
        case open
    }

    /// What the client knows about its process. `current()` gathers it; tests build their own.
    public struct Context: Sendable {
        /// The argument vector, or `nil` if an argument is not valid UTF-8.
        public var arguments: [String]?
        /// The environment's valid UTF-8 entries.
        public var environment: [String: String]
        /// Names whose value is not valid UTF-8.
        public var invalidEnvironmentNames: Set<String>
        public var workingDirectory: String?
        public var shareMounted: Bool
        public var realPath: @Sendable (String) -> String?
        /// Whether standard input, output, and error are terminals.
        public var terminals: (input: Bool, output: Bool, error: Bool)
        /// Whether standard output and standard error are the same open file.
        public var outputIsError: Bool
        public var windowSize: (rows: UInt16, columns: UInt16)?
        /// Whether the process group is the terminal's; a background job runs in pipe mode.
        public var isForeground: Bool

        public init(
            arguments: [String]?, environment: [String: String],
            invalidEnvironmentNames: Set<String> = [], workingDirectory: String?,
            shareMounted: Bool, realPath: @escaping @Sendable (String) -> String?,
            terminals: (input: Bool, output: Bool, error: Bool), outputIsError: Bool,
            windowSize: (rows: UInt16, columns: UInt16)?, isForeground: Bool = true
        ) {
            self.arguments = arguments
            self.environment = environment
            self.invalidEnvironmentNames = invalidEnvironmentNames
            self.workingDirectory = workingDirectory
            self.shareMounted = shareMounted
            self.realPath = realPath
            self.terminals = terminals
            self.outputIsError = outputIsError
            self.windowSize = windowSize
            self.isForeground = isForeground
        }
    }

    /// What the client does: send a request, after printing its notices, or fail at once.
    public enum Plan: Equatable, Sendable {
        case request(MacStart, notices: [String])
        case fail(status: Int32, message: String)
    }

    public static let usage =
        "usage: mac <command> [<argument>...]\n"
        + "Runs <command> on the Mac, as you, with this terminal and these streams.\n"

    /// Builds the request, or the failure, from `context`. A pure function.
    public static func plan(mode: Mode, context: Context) -> Plan {
        guard let argv = context.arguments else {
            let command = builtInName(mode, argv: [])
            return .fail(
                status: command == "mac" ? 126 : 1,
                message: message(
                    for: .notUTF8, program: command, command: command))
        }
        let program: MacProgram
        let arguments: [String]
        switch mode {
        case .copy, .paste, .open:
            return planBuiltIn(mode: mode, argv: argv, context: context)
        case .launcher:
            guard argv.count >= 2, !argv[1].isEmpty else {
                return .fail(status: 2, message: usage)
            }
            program = .named(argv[1])
            arguments = Array(argv.dropFirst())
        case .binfmt:
            guard argv.count >= 3 else {
                return .fail(status: 126, message: message(for: .invalidRequest, program: "mac"))
            }
            // The kernel passes the path as the caller gave it, relative or through a link.
            guard let real = context.realPath(argv[1]), context.shareMounted,
                MacShare.contains(linuxPath: real)
            else {
                return .fail(status: 126, message: message(for: .notShared, program: argv[1]))
            }
            program = .shared(real)
            arguments = Array(argv.dropFirst(2))
        }
        var notices: [String] = []
        let mawenv = context.environment["MAWENV"] ?? ""
        let named = mawenv.split(separator: ":").map(String.init)
        if named.contains(where: { context.invalidEnvironmentNames.contains($0) }) {
            return .fail(status: 126, message: message(for: .notUTF8, program: "mac"))
        }
        let variables: [String: String]
        do {
            let requested = try MacEnvironment.requested(
                mawenv: mawenv, guest: context.environment)
            variables = requested.variables
            for name in requested.ignored {
                notices.append("mac: MAWENV's \(name) is set by the Mac and is not passed on\n")
            }
        } catch {
            return .fail(status: 126, message: "mac: \(error.description)\n")
        }
        let directory = context.workingDirectory ?? "/"
        if !MacShare.contains(linuxPath: directory) || !context.shareMounted {
            notices.append(
                "mac: \(directory) is not shared with the Mac; starting in the Mac's home "
                    + "directory.\n")
        }
        var terminal: MacTerminal?
        if context.terminals.input && context.terminals.output && context.isForeground {
            let type = context.environment["TERM"].flatMap {
                MacEnvironment.isTerminalType($0) ? $0 : nil
            }
            let size = context.windowSize ?? (24, 80)
            terminal = MacTerminal(
                rows: max(size.rows, 1), columns: max(size.columns, 1), type: type,
                standardError: context.terminals.error)
        }
        let start = MacStart(
            program: program, arguments: arguments, environment: variables,
            workingDirectory: directory.hasPrefix("/") ? directory : "/", terminal: terminal,
            sharedOutput: terminal == nil && context.outputIsError)
        return .request(start, notices: notices)
    }

    /// The name that messages begin with: the built-in command's own, as it was called, or
    /// `mac`.
    static func builtInName(_ mode: Mode, argv: [String]) -> String {
        switch mode {
        case .launcher, .binfmt: return "mac"
        case .copy: return "pbcopy"
        case .paste: return "pbpaste"
        case .open:
            let called = argv.first.flatMap { $0.split(separator: "/").last.map(String.init) }
            return called == AgentCommand.browserName ? AgentCommand.browserName : "xdg-open"
        }
    }

    /// `pbcopy`, `pbpaste`, and `xdg-open` (docs/decisions/0026-clipboard-and-open.md). Their
    /// usage errors give status 1, and xdg-open's refusals its own statuses.
    static func planBuiltIn(mode: Mode, argv: [String], context: Context) -> Plan {
        let command = builtInName(mode, argv: argv)
        let operands = Array(argv.dropFirst())
        let directory = context.workingDirectory.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/"
        func request(_ program: MacProgram) -> Plan {
            .request(
                MacStart(program: program, arguments: [command], workingDirectory: directory),
                notices: [])
        }
        switch mode {
        case .copy, .paste:
            let usage =
                mode == .copy
                ? "usage: pbcopy\nCopies its standard input, UTF-8 text of at most 16 MiB, to "
                    + "the Mac's clipboard.\n"
                : "usage: pbpaste\nPrints the text on the Mac's clipboard.\n"
            if operands == ["-h"] || operands == ["--help"] {
                return .fail(status: 0, message: usage)
            }
            guard operands.isEmpty else { return .fail(status: 1, message: usage) }
            return request(.clipboard(mode == .copy ? .copy : .paste))
        default:
            let usage =
                "usage: \(command) { <URL> | <file> | <folder> }\nOpens an http, https, or "
                + "mailto URL, or a file or folder under /mnt/mac, on the Mac.\n"
            if operands == ["--help"] { return .fail(status: 0, message: usage) }
            if operands == ["--version"] {
                return .fail(status: 0, message: "\(command) (maw \(MawVersion.current))\n")
            }
            guard operands.count == 1, !operands[0].hasPrefix("-") else {
                return .fail(status: 1, message: usage)
            }
            let argument = operands[0]
            let target: OpenTarget
            do throws(OpenTarget.Problem) {
                target = try OpenTarget.classify(argument)
            } catch {
                let refusal: MacRefusal =
                    error == .schemeRefused ? .openSchemeRefused : .invalidRequest
                let text =
                    error == .tooLong
                    ? "\(command): the URL is longer than 64 KiB\n"
                    : error == .invalid
                        ? "\(command): \(DisplayableText.make(argument, replacement: "?", byteLimit: 256)) "
                            + "is not a valid URL or path\n"
                        : message(for: refusal, program: argument, command: command)
                return .fail(status: 4, message: text)
            }
            switch target {
            case .url(let url):
                return request(.open(url))
            case .path(let path):
                guard let shared = sharedPath(path, in: directory, context: context) else {
                    return .fail(
                        status: 4,
                        message: message(for: .notShared, program: path, command: command))
                }
                return request(.open(shared))
            }
        }
    }

    /// The real path of `path` under `/mnt/mac`, resolved in the guest; when it cannot be
    /// resolved, as for a Mac link with an absolute Mac target, the resolved parent and the
    /// last component, which the Mac resolves. `nil` outside the share.
    static func sharedPath(_ path: String, in directory: String, context: Context) -> String? {
        guard context.shareMounted else { return nil }
        let absolute = path.hasPrefix("/") ? path : directory + "/" + path
        if let real = context.realPath(absolute), MacShare.contains(linuxPath: real) {
            return real
        }
        let components = absolute.split(separator: "/", omittingEmptySubsequences: true)
        guard let last = components.last, last != ".", last != ".." else { return nil }
        let parent = "/" + components.dropLast().joined(separator: "/")
        guard let real = context.realPath(parent), MacShare.contains(linuxPath: real) else {
            return nil
        }
        return (real == "/" ? "" : real) + "/" + last
    }

    /// The line that the client prints for `refusal`, after `command`'s name: `mac`, or
    /// `pbcopy`, `pbpaste`, or `xdg-open` for the built-in requests, whose `program` is the
    /// target that `xdg-open` was given.
    public static func message(
        for refusal: MacRefusal, reason: String? = nil, program: String, command: String = "mac"
    ) -> String {
        let text: String
        switch refusal {
        case .switchedOff:
            text =
                "Mac programs are switched off for this distribution on the Mac; to switch them "
                + "on, run maw --manage <distro> --set-interop true on the Mac"
        case .switchedOffInGuest:
            text =
                "Mac programs are switched off in this distribution's /etc/maw.conf; remove "
                + "\"enabled = false\" under [interop], then run maw --terminate <distro> on the "
                + "Mac"
        case .userNotAllowed:
            text = "only root and the distribution's default user may run Mac programs"
        case .otherNamespace:
            text = "Mac programs cannot be started from a container or another namespace"
        case .unreachable:
            text = "the Mac cannot be reached from this distribution right now; try again"
        case .machineStopping:
            text = "the virtual machine is stopping"
        case .tooManyPrograms:
            text = "64 Mac programs already run in this distribution; wait for one to end"
        case .tooManyStarts:
            text = "Mac programs are started too fast; wait a moment and try again"
        case .busy:
            text = "too many Mac programs are starting at once; try again"
        case .argumentsTooLarge:
            text = "the arguments are too long for the Mac: at most 4,096 arguments and 256 KiB"
        case .notUTF8:
            text =
                "an argument or a variable that MAWENV names is not valid UTF-8, which the "
                + "Mac needs"
        case .invalidEnvironment:
            text = "the variables that MAWENV names, or TERM, cannot be passed to the Mac"
        case .notShared where reason != nil:
            // The Mac's reason, under `macShare = off` or `folders`
            // (docs/decisions/0029-settings.md, decision 13).
            text = "\(program): \(reason ?? "")"
        case .notShared
        where command == AgentCommand.openName || command == AgentCommand.browserName:
            text = "\(program) is not under /mnt/mac, so the Mac cannot open it"
        case .notShared:
            text = "\(program) is outside /mnt/mac; only Mac programs under /mnt/mac run on the Mac"
        case .notFound:
            text = "\(program): not found on the Mac"
        case .notExecutable:
            text = "\(program): \(reason ?? "cannot be run on the Mac")"
        case .invalidRequest:
            text = "the request was refused as malformed"
        case .sessionLocked:
            text =
                "the Mac's screen is locked; the clipboard and opening on the Mac are refused "
                + "until it is unlocked"
        case .notOnConsole:
            text =
                "the owner's session is not the one at the Mac's screen; the clipboard and "
                + "opening on the Mac are refused until it is"
        case .clipboardConcealed:
            text =
                "the clipboard holds an item marked concealed or transient, as password "
                + "managers mark theirs; it is not given to Linux"
        case .clipboardTooLarge:
            text =
                command == "pbcopy"
                ? "the text is larger than 16 MiB; the clipboard is unchanged"
                : "the clipboard's text is larger than 16 MiB; nothing was printed"
        case .clipboardNotUTF8:
            text =
                command == "pbcopy"
                ? "the text is not valid UTF-8; the clipboard is unchanged"
                : "the clipboard's text cannot be given as valid UTF-8; nothing was printed"
        case .clipboardUnavailable:
            text = "the Mac's clipboard is not available: \(reason ?? "macOS refused it")"
        case .openSchemeRefused:
            text = "only http, https, and mailto URLs are opened on the Mac"
        case .openTypeRefused:
            text =
                "\(program) is \(describe(reason.flatMap(OpenRefusedKind.init(rawValue:))))"
                + "; it is not opened on the Mac"
        case .openOutsideHome:
            text =
                "\(program) resolves outside the Mac's home directory; only files and folders "
                + "under it are opened"
        case .openNotFound:
            text = "\(program): no such file or folder on the Mac"
        case .openFailed:
            text = "the Mac could not open \(program): \(reason ?? "Launch Services refused it")"
        }
        return command + ": " + DisplayableText.make(text, replacement: "?", byteLimit: 512) + "\n"
    }

    /// What a refused file is, in `openTypeRefused`'s message.
    static func describe(_ kind: OpenRefusedKind?) -> String {
        switch kind {
        case .executable: "an executable"
        case .bundle: "an application or another bundle"
        case .terminalFile: "a Terminal command or settings file"
        case .installer: "an installer package"
        case .diskImage: "a disk image"
        case .locationFile: "a location file"
        case .profile: "a configuration profile or a network setting"
        case .shortcut: "a Shortcuts file"
        case .walletPass: "a Wallet pass"
        case .certificate: "a certificate, a keychain, or a key store"
        case .font: "a font"
        case .calendar: "a calendar file"
        case .contact: "a contact card"
        case .book: "a book"
        case .special: "neither a regular file nor a folder"
        case nil: "of a type that is refused"
        }
    }

    /// Ends the process by `signal`, as the Mac program ended, so that the shell's `$?` is 128
    /// plus its Linux number and bash stops a loop at Ctrl-C, as sudo does: the signal's default
    /// disposition, unblocked, and no core file. A signal whose default does not end a process
    /// leaves the status instead.
    public static func end(by signal: Signal) -> Never {
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        #if canImport(Glibc)
            _ = setrlimit(__rlimit_resource_t(RLIMIT_CORE.rawValue), &limit)
        #else
            _ = setrlimit(RLIMIT_CORE, &limit)
        #endif
        let number = signal.localNumber
        #if canImport(Darwin)
            _ = Darwin.signal(number, SIG_DFL)
        #elseif canImport(Glibc)
            _ = Glibc.signal(number, SIG_DFL)
        #elseif canImport(Musl)
            _ = Musl.signal(number, SIG_DFL)
        #endif
        var set = sigset_t()
        sigemptyset(&set)
        sigaddset(&set, number)
        pthread_sigmask(SIG_UNBLOCK, &set, nil)
        raise(number)
        exit(128 + signal.linuxNumber)
    }

    /// A copy of `descriptor` for a relay, or `/dev/null` if the process does not have it
    /// open, as in `mac cat <&-`: the Mac program then reads its input's end at once, and its
    /// output is discarded, rather than waiting for input that never comes. Internal for tests.
    static func copy(of descriptor: Int32, writing: Bool) -> OwnedDescriptor {
        // A terminal or a pipe is read through a nonblocking open file description of its own,
        // which leaves the shell's flags alone: a byte that another reader, such as `less`, takes
        // first after poll(2) then makes read(2) return EAGAIN instead of blocking the client.
        var copy: Int32 = -1
        var info = stat()
        let shared = fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
        if !writing, isatty(descriptor) == 1 || shared {
            copy = open("/proc/self/fd/\(descriptor)", O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        }
        if copy < 0 { copy = dup(descriptor) }
        if copy >= 0 { return OwnedDescriptor(copy) }
        return OwnedDescriptor(open("/dev/null", (writing ? O_WRONLY : O_RDONLY) | O_CLOEXEC))
    }

    /// The signals that the client passes on to the Mac program by name.
    static let forwarded: [Signal] = [.hup, .int, .quit, .term, .usr1, .usr2, .alrm]

    /// Whether `descriptor` is a pipe or a socket whose reader has gone, which `poll(2)` reports
    /// as an error on a pipe's writing end.
    static func outputIsBroken(_ descriptor: Int32) -> Bool {
        var request = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        guard poll(&request, 1, 0) == 1 else { return false }
        return request.revents & Int16(POLLERR | POLLHUP) != 0
    }
}

#if os(Linux)
    extension MacClient {
        /// Gathers the context of this process.
        public static func current() -> Context {
            var arguments: [String]? = []
            for index in 0..<Int(CommandLine.argc) {
                guard let pointer = CommandLine.unsafeArgv[index],
                    let argument = String(validatingCString: pointer)
                else {
                    arguments = nil
                    break
                }
                arguments?.append(argument)
            }
            var environment: [String: String] = [:]
            var invalid: Set<String> = []
            var entry = maw_environment()!
            while let pointer = entry.pointee {
                let bytes = Array(UnsafeBufferPointer(start: pointer, count: strlen(pointer)))
                    .map { UInt8(bitPattern: $0) }
                if let equals = bytes.firstIndex(of: UInt8(ascii: "=")) {
                    let name = String(decoding: bytes[..<equals], as: UTF8.self)
                    if let value = String(validating: bytes[(equals + 1)...], as: UTF8.self) {
                        environment[name] = value
                    } else {
                        invalid.insert(name)
                    }
                }
                entry += 1
            }
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let directory = getcwd(&buffer, buffer.count).flatMap { String(validatingCString: $0) }
            var rows: UInt16 = 0
            var columns: UInt16 = 0
            let size =
                maw_get_window_size(STDOUT_FILENO, &rows, &columns) == 0 ? (rows, columns) : nil
            var output = stat()
            var error = stat()
            let sameFile =
                fstat(STDOUT_FILENO, &output) == 0 && fstat(STDERR_FILENO, &error) == 0
                && output.st_dev == error.st_dev && output.st_ino == error.st_ino
            return Context(
                arguments: arguments, environment: environment, invalidEnvironmentNames: invalid,
                workingDirectory: directory,
                shareMounted: readBytes("/proc/self/mountinfo", limit: 1 << 20).map {
                    MountTable.showsMacShare(mountinfo: String(decoding: $0, as: UTF8.self))
                } ?? true,
                realPath: { path in
                    guard let resolved = realpath(path, nil) else { return nil }
                    defer { free(resolved) }
                    return String(validatingCString: resolved)
                },
                terminals: (isatty(0) == 1, isatty(1) == 1, isatty(2) == 1),
                outputIsError: sameFile, windowSize: size.map { (rows: $0.0, columns: $0.1) },
                isForeground: tcgetpgrp(STDIN_FILENO) == getpgrp())
        }
    }
#endif

extension MacClient {
    /// Where a run's standard streams are; the process's own, or a test's.
    public struct Streams: Sendable {
        public var input: Int32
        public var output: Int32
        public var error: Int32

        public init(
            input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO, error: Int32 = STDERR_FILENO
        ) {
            self.input = input
            self.output = output
            self.error = error
        }
    }

    /// How a run ends: with a status, or, when the Mac program ended by a signal, by that
    /// signal, so that a shell sees its child end as it would see a Linux program end.
    public enum Ending: Equatable, Sendable {
        case status(Int32)
        case signal(Signal)
    }

    /// A stream of the Mac program's output that did not reach Linux in full.
    struct CutShort: Equatable, Sendable {
        enum Cause: Equatable, Sendable {
            /// A write to Linux failed with this `errno`.
            case write(Int32)
            /// The relay ended before the host's end of the stream arrived.
            case incomplete
            /// The stream could not be relayed at all.
            case notRelayed
        }

        let stream: MacStream
        let cause: Cause
    }

    /// How a run ends when the program ended with `exit` and `cut` of its output did not reach
    /// Linux, and the line that the client prints first, if any: SIGPIPE for a reader that has
    /// gone, else the line and `failure` (255 for `mac`, 1 for `pbpaste`) unless the program
    /// failed itself (docs/decisions/0025-mac-commands.md, "Correction of 2026-12-19").
    static func ending(after exit: MacExit, cut: CutShort?, command: String, failure: Int32)
        -> (ending: Ending, message: String?)
    {
        let own: Ending
        switch exit {
        case .code(let code): own = .status(code)
        case .signal(let signal): own = .signal(signal)
        }
        guard let cut else { return (own, nil) }
        // A program that a signal ended keeps it, so that Ctrl-C still stops a shell's loop
        // (decision 11).
        if cut.cause == .write(EPIPE) {
            if case .signal = exit { return (own, nil) }
            return (.signal(.pipe), nil)
        }
        let stream =
            switch cut.stream {
            case .output: "standard output"
            case .error: "standard error"
            case .terminal: "the terminal's output"
            case .input: "standard input"
            }
        let reason =
            switch cut.cause {
            case .write(let code): SystemError.message(for: code)
            case .incomplete: "not all of it arrived from the Mac"
            case .notRelayed: "it could not be relayed"
            }
        let message = "\(command): \(stream) was cut short: \(reason)\n"
        switch exit {
        // A program that still wrote when the client reset the stream ends by SIGPIPE: the cut,
        // not the program, failed.
        case .code(0), .signal(.pipe): return (.status(failure), message)
        default: return (own, message)
        }
    }

    /// A stream that carries the program's output to Linux: its relay, once started, and how
    /// the relay ended.
    // Sendable: `relay` and `ending` are read and written only under the session's lock.
    final class OutputRelay: @unchecked Sendable {
        let stream: MacStream
        var relay: ByteRelay?
        var ending: ByteRelay.Ending?

        init(stream: MacStream) {
            self.stream = stream
        }
    }

    /// Runs `start` through the agent's socket at `socketPath` and returns how the client is to
    /// end. With `handlesSignals`, it passes the process's signals on to the Mac program, which
    /// only the binary itself does: it blocks them in every thread.
    /// A built-in request (`pbcopy`, `pbpaste`, `xdg-open`) forwards no signal: the client
    /// keeps every default disposition, so that Ctrl-C ends it, its connection's end ends the
    /// request, and Ctrl-Z stops it with its stream. `handlesSignals` applies to Mac programs.
    public static func run(
        _ start: MacStart, notices: [String], socketPath: String = AgentProtocol.interopSocketPath,
        streams: Streams = Streams(), handlesSignals: Bool = true
    ) -> Ending {
        run(
            start, notices: notices, socketPath: socketPath, streams: streams,
            handlesSignals: handlesSignals, startRelay: startRelay)
    }

    /// Starts one stream's relay, or returns `nil` with its descriptors closed.
    typealias StartRelay =
        @Sendable (
            ByteRelay.Plain, OwnedDescriptor, @escaping @Sendable (ByteRelay.Ending) -> Void
        ) -> ByteRelay?

    static let startRelay: StartRelay = { plain, stream, finished in
        ByteRelay.start(
            plain, stream: stream,
            role: .guest(closeWaitLimit: AgentProtocol.streamCloseWaitLimit), finished: finished)
    }

    /// `run` with the function that starts each relay, so that a test can make one fail.
    static func run(
        _ start: MacStart, notices: [String], socketPath: String, streams: Streams,
        handlesSignals: Bool, startRelay: @escaping StartRelay
    ) -> Ending {
        for notice in notices { try? writeAll(Array(notice.utf8), to: streams.error) }
        let name = programName(start)
        let command = start.program.isBuiltIn ? start.arguments.first ?? "mac" : "mac"
        var descriptor: Int32 = -1
        guard maw_unix_connect(socketPath, &descriptor) == 0 else {
            report(.unreachable, program: name, command: command, to: streams.error)
            return .status(MacRefusal.unreachable.status(for: start.program))
        }
        let session = Session(
            agent: OwnedDescriptor(descriptor), start: start, streams: streams, name: name,
            command: command, startRelay: startRelay)
        if handlesSignals && !start.program.isBuiltIn { session.handleSignals() }
        return session.run()
    }

    static func programName(_ start: MacStart) -> String {
        switch start.program {
        case .named(let name): name
        case .shared(let path): path
        case .clipboard(.copy): "pbcopy"
        case .clipboard(.paste): "pbpaste"
        case .open(let target): target
        }
    }

    static func report(
        _ refusal: MacRefusal, reason: String? = nil, program: String, command: String = "mac",
        to descriptor: Int32
    ) {
        try? writeAll(
            Array(message(for: refusal, reason: reason, program: program, command: command).utf8),
            to: descriptor)
    }

    /// One run: the conversation with the agent, the relays, and the terminal.
    final class Session: @unchecked Sendable {
        let agent: OwnedDescriptor
        let start: MacStart
        let streams: Streams
        let name: String
        /// The name that messages begin with: `mac`, `pbcopy`, `pbpaste`, or `xdg-open`.
        let command: String
        private let startRelay: StartRelay
        private let lock = ConditionLock()
        private let writeLock = ConditionLock()
        private var started = false
        private var pendingSignals: [Signal] = []
        private var relays: [ByteRelay] = []
        private var readers: [ByteRelay] = []
        /// The streams that carry the program's output to Linux, in the order of `streams`.
        private var outputs: [OutputRelay] = []
        private var openRelays = 0
        private var savedTerminal: termios?
        private var raw = false
        private var ended = false

        init(
            agent: OwnedDescriptor, start: MacStart, streams: Streams, name: String,
            command: String, startRelay: @escaping StartRelay
        ) {
            self.agent = agent
            self.start = start
            self.streams = streams
            self.name = name
            self.command = command
            self.startRelay = startRelay
        }

        func run() -> Ending {
            signal(SIGPIPE, SIG_IGN)
            send(.macStart(start))
            let ending = converse()
            lock.withLock { ended = true }
            restoreTerminal()
            return ending
        }

        private func send(_ message: ControlMessage) {
            writeLock.withLock {
                try? writeAll(Frame.control(message).encoded, to: agent.rawValue)
            }
        }

        private func converse() -> Ending {
            var decoder = FrameDecoder()
            var passed: [Int32] = []
            var buffer = [UInt8](repeating: 0, count: 4096)
            var fds = [Int32](repeating: -1, count: Int(MAW_MAXIMUM_PASSED_DESCRIPTORS))
            while true {
                var count = 0
                let received = buffer.withUnsafeMutableBytes { bytes in
                    fds.withUnsafeMutableBufferPointer { fds in
                        maw_receive_with_descriptors(
                            agent.rawValue, bytes.baseAddress, bytes.count, fds.baseAddress, &count)
                    }
                }
                if received < 0, errno == EINTR { continue }
                passed += fds.prefix(count)
                guard received > 0 else {
                    // The agent ended the conversation without the program's end.
                    for descriptor in passed { close(descriptor) }
                    let wasStarted = lock.withLock { started }
                    if wasStarted {
                        try? writeAll(
                            Array("\(command): the connection to the Mac was lost\n".utf8),
                            to: streams.error)
                        return .status(255)
                    }
                    MacClient.report(
                        .unreachable, program: name, command: command, to: streams.error)
                    return .status(MacRefusal.unreachable.status(for: start.program))
                }
                decoder.append(buffer[..<received])
                while true {
                    let frame: Frame
                    do {
                        guard let next = try decoder.nextFrame() else { break }
                        frame = next
                    } catch {
                        return brokeTheProtocol(passed: passed)
                    }
                    switch try? frame.controlMessage() {
                    case .macRefused(_, let refusal, let reason):
                        for descriptor in passed { close(descriptor) }
                        // `pbpaste > /dev/full` with a long text: the daemon saw the reset of
                        // a relay whose write had failed, and the relay recorded the failure
                        // before it reset the stream, so it is known by now.
                        if refusal == .unreachable, let cut = cutShort(writesOnly: true) {
                            return end(after: .code(0), cut: cut)
                        }
                        // `pbpaste | head -c 1`: the reader went, and the daemon saw the
                        // stream reset. A Linux program would have ended by SIGPIPE.
                        if case .clipboard(.paste) = start.program, refusal == .unreachable,
                            MacClient.outputIsBroken(streams.output)
                        {
                            return .signal(.pipe)
                        }
                        MacClient.report(
                            refusal, reason: reason, program: name, command: command,
                            to: streams.error)
                        return .status(refusal.status(for: start.program))
                    case .macStreams(let streamCount):
                        // The agent passes exactly one descriptor per stream, with this frame.
                        guard passed.count == Int(streamCount),
                            Int(streamCount) == start.streams.count
                        else {
                            for descriptor in passed { close(descriptor) }
                            MacClient.report(
                                .unreachable, program: name, command: command, to: streams.error)
                            return .status(MacRefusal.unreachable.status(for: start.program))
                        }
                        let connections = Array(passed.prefix(Int(streamCount)))
                        passed.removeFirst(Int(streamCount))
                        if !connections.isEmpty { startRelays(connections) }
                    case .macStarted:
                        let queued = lock.withLock { () -> [Signal] in
                            started = true
                            defer { pendingSignals = [] }
                            return pendingSignals
                        }
                        for signal in queued { send(.macSignal(id: 0, signal: signal)) }
                    case .macStopped:
                        stopAsTheProgramDid()
                    case .macExited(_, let exit):
                        finish()
                        return end(after: exit, cut: cutShort(writesOnly: false))
                    default:
                        return brokeTheProtocol(passed: passed)
                    }
                }
            }
        }

        /// The agent sent a frame that cannot be decoded, or a message that it may not send:
        /// the descriptors that it passed and that no relay took are closed.
        private func brokeTheProtocol(passed: [Int32]) -> Ending {
            for descriptor in passed { close(descriptor) }
            try? writeAll(
                Array("\(command): the agent broke the protocol\n".utf8), to: streams.error)
            return .status(255)
        }

        /// Relays each stream's connection to this process's own descriptor, never made
        /// nonblocking (`ByteRelay.Plain.inherited`).
        private func startRelays(_ connections: [Int32]) {
            takeTerminal()
            // A terminal is read in the foreground only: in a background job the client would
            // stop by SIGTTIN at the shell's input, which poll(2) reports there too, although
            // the Mac program may never read.
            let input = streams.input
            let foreground: (@Sendable () -> Bool)? =
                isatty(input) == 1 ? { @Sendable in tcgetpgrp(input) == getpgrp() } : nil
            for (stream, connection) in zip(start.streams, connections) {
                let plain: ByteRelay.Plain
                switch stream {
                case .terminal:
                    plain = .inherited(
                        reader: MacClient.copy(of: streams.input, writing: false),
                        writer: MacClient.copy(of: streams.output, writing: true),
                        readsWhen: foreground)
                case .input:
                    plain = .inherited(
                        reader: MacClient.copy(of: streams.input, writing: false), writer: nil,
                        readsWhen: foreground)
                case .output:
                    plain = .inherited(
                        reader: nil, writer: MacClient.copy(of: streams.output, writing: true))
                case .error:
                    plain = .inherited(
                        reader: nil, writer: MacClient.copy(of: streams.error, writing: true))
                }
                // The daemon resets the input of a program that has gone: only the streams
                // that carry output count when the client decides how it ends.
                let output = stream == .input ? nil : OutputRelay(stream: stream)
                lock.withLock {
                    openRelays += 1
                    if let output { outputs.append(output) }
                }
                let relay = startRelay(plain, OwnedDescriptor(connection)) { [self] ending in
                    lock.withLock {
                        output?.ending = ending
                        openRelays -= 1
                        lock.broadcast()
                    }
                }
                guard let relay else {
                    lock.withLock {
                        openRelays -= 1
                        output?.ending = .aborted
                    }
                    continue
                }
                lock.withLock {
                    output?.relay = relay
                    relays.append(relay)
                    if stream == .terminal || stream == .input { readers.append(relay) }
                }
            }
        }

        /// The program has ended: input is no longer taken, and the output's rest arrives.
        private func finish() {
            let readers = lock.withLock { self.readers }
            for reader in readers { reader.finishSending() }
            lock.withLock {
                while openRelays > 0 { lock.wait() }
            }
        }

        /// The first stream of the program's output that did not reach Linux in full, once the
        /// relays have ended: a failed write, whose cause is known, before a relay that aborted
        /// before the host's end of its stream arrived, or could not start. With `writesOnly`,
        /// only a failed write, which its relay records before it resets the stream.
        private func cutShort(writesOnly: Bool) -> CutShort? {
            let ended = lock.withLock { outputs.map { ($0.stream, $0.relay, $0.ending) } }
            for (stream, relay, _) in ended {
                if let error = relay?.plainWriteError {
                    return CutShort(stream: stream, cause: .write(error))
                }
            }
            if writesOnly { return nil }
            for (stream, relay, ending) in ended where ending == .aborted {
                guard let relay else { return CutShort(stream: stream, cause: .notRelayed) }
                if !relay.receivedEnd { return CutShort(stream: stream, cause: .incomplete) }
            }
            return nil
        }

        /// How the run ends, after the line that `MacClient.ending` asks for, if any.
        private func end(after exit: MacExit, cut: CutShort?) -> Ending {
            let (ending, message) = MacClient.ending(
                after: exit, cut: cut, command: command,
                failure: start.program.isBuiltIn ? 1 : 255)
            if let message { try? writeAll(Array(message.utf8), to: streams.error) }
            return ending
        }

        // MARK: The terminal

        private var isForeground: Bool { tcgetpgrp(streams.input) == getpgrp() }

        /// In terminal mode, makes the terminal raw, in the foreground only: a background job
        /// may not change it. After `bg`, a thread waits for `fg`, which sends it no SIGCONT.
        private func takeTerminal() {
            guard start.terminal != nil else { return }
            guard isForeground else {
                _ = startDetachedThread { [self] in
                    while !isForeground {
                        if lock.withLock({ ended }) { return }
                        usleep(100_000)
                    }
                    takeTerminal()
                    sendWindowSize()
                }
                return
            }
            var settings = termios()
            let first = lock.withLock { () -> Bool in
                guard !raw, !ended, tcgetattr(streams.input, &settings) == 0 else { return false }
                raw = true
                savedTerminal = settings
                return true
            }
            guard first else { return }
            cfmakeraw(&settings)
            _ = tcsetattr(streams.input, TCSANOW, &settings)
        }

        private func restoreTerminal() {
            let saved = lock.withLock { () -> termios? in
                defer { raw = false }
                return raw ? savedTerminal : nil
            }
            guard var settings = saved else { return }
            _ = tcsetattr(streams.input, TCSANOW, &settings)
        }

        /// The Mac program stopped: the client stops by SIGTSTP, as a Linux program at Ctrl-Z.
        private func stopAsTheProgramDid() {
            restoreTerminal()
            var set = sigset_t()
            sigemptyset(&set)
            sigaddset(&set, SIGTSTP)
            pthread_sigmask(SIG_UNBLOCK, &set, nil)
            raise(SIGTSTP)
            pthread_sigmask(SIG_BLOCK, &set, nil)
        }

        private func sendWindowSize() {
            var rows: UInt16 = 0
            var columns: UInt16 = 0
            guard start.terminal != nil,
                maw_get_window_size(streams.output, &rows, &columns) == 0, rows > 0, columns > 0
            else { return }
            send(.macResize(id: 0, size: TerminalSize(rows: rows, columns: columns)))
        }

        // MARK: Signals

        /// Blocks the signals that the client passes on, in every thread that it starts from
        /// now on, and waits for them on a thread of its own.
        func handleSignals() {
            var set = sigset_t()
            sigemptyset(&set)
            for signal in MacClient.forwarded + [.winch, .tstp, .cont] {
                sigaddset(&set, signal.localNumber)
            }
            pthread_sigmask(SIG_BLOCK, &set, nil)
            let blocked = set
            _ = startDetachedThread { [self] in
                var set = blocked
                while true {
                    var number: Int32 = 0
                    guard sigwait(&set, &number) == 0, let signal = Signal(localNumber: number)
                    else { continue }
                    received(signal)
                }
            }
        }

        private func received(_ signal: Signal) {
            switch signal {
            case .winch:
                sendWindowSize()
            case .cont:
                // `fg` gives the terminal back before SIGCONT; `bg` does not.
                takeTerminal()
                sendWindowSize()
                forward(.cont)
            default:
                forward(signal)
            }
        }

        private func forward(_ signal: Signal) {
            let now = lock.withLock { () -> Bool in
                if !started { pendingSignals.append(signal) }
                return started
            }
            if now { send(.macSignal(id: 0, signal: signal)) }
        }
    }
}
