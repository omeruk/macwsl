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

    /// The status a Linux shell reports for it.
    public var status: Int32 { self == .notFound ? 127 : 126 }
}
