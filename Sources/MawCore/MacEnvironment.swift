/// The environment of a Mac program that a distribution starts
/// (docs/decisions/0025-mac-commands.md, decision 9): a fixed set from the daemon's own
/// environment, `TERM` from the guest with a pseudo-terminal only, and the variables that the
/// guest's `MAWENV` names.
public enum MacEnvironment {
    /// The Mac program's `PATH`, whatever the daemon's is.
    public static let path =
        "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    /// `LANG` when the daemon has none, as under launchd: without it, locale-dependent Mac
    /// programs such as `pbcopy` use the C locale and Mac OS Roman.
    public static let fallbackLanguage = "en_US.UTF-8"
    /// The variables taken from the daemon's environment.
    public static let inheritedNames = ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR"]
    /// Names that `MAWENV` can never set: the fixed set, `PATH`, `LANG`, and `TERM`.
    public static let reservedNames: Set<String> = Set(inheritedNames + ["PATH", "LANG", "TERM"])

    /// The most names `MAWENV` may list.
    public static let maximumNames = 64
    /// The most bytes the values of `MAWENV`'s variables may hold together.
    public static let maximumValueBytes = 64 * 1024
    /// The longest `TERM`.
    public static let maximumTerminalTypeBytes = 64

    /// Why the guest's environment cannot be passed on.
    public enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        /// `MAWENV` lists more than `maximumNames` names.
        case tooManyNames(Int)
        /// A name is not `[A-Za-z_][A-Za-z0-9_]*`, or carries a `WSLENV` flag such as `/p`.
        case invalidName(String)
        /// The values hold more than `maximumValueBytes` bytes.
        case valuesTooLarge(Int)
        /// `TERM` is longer than `maximumTerminalTypeBytes` or has other characters than
        /// `[A-Za-z0-9._+-]`.
        case invalidTerminalType

        public var description: String {
            switch self {
            case .tooManyNames(let count):
                "MAWENV names \(count) variables; at most \(maximumNames) are passed to the Mac"
            case .invalidName(let name) where name.contains("/"):
                "MAWENV's \(name) has a flag; paths in variables are not translated, so name "
                    + "the variable without one"
            case .invalidName(let name):
                "MAWENV's \(name) is not a variable name"
            case .valuesTooLarge(let bytes):
                "the variables that MAWENV names hold \(bytes) bytes; at most "
                    + "\(maximumValueBytes) are passed to the Mac"
            case .invalidTerminalType:
                "TERM is not a terminal type that the Mac can be given"
            }
        }
    }

    /// The variables that `mawenv`, the guest's `MAWENV`, names, with their values from
    /// `guest`, the guest process's environment. A name without a value in `guest` is left out.
    /// Reserved names are returned in `ignored` and not passed on.
    public static func requested(
        mawenv: String, guest: [String: String]
    ) throws(Refusal) -> (variables: [String: String], ignored: [String]) {
        let names = mawenv.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        guard names.count <= maximumNames else { throw .tooManyNames(names.count) }
        var variables: [String: String] = [:]
        var ignored: [String] = []
        var bytes = 0
        for name in names {
            guard isName(name) else { throw .invalidName(name) }
            if reservedNames.contains(name) {
                if !ignored.contains(name) { ignored.append(name) }
                continue
            }
            guard let value = guest[name], variables[name] == nil else { continue }
            bytes += value.utf8.count
            guard bytes <= maximumValueBytes else { throw .valuesTooLarge(bytes) }
            variables[name] = value
        }
        return (variables, ignored)
    }

    /// Checks variables that arrive from the guest, as `requested` would have produced them.
    public static func validate(_ variables: [String: String]) throws(Refusal) {
        guard variables.count <= maximumNames else { throw .tooManyNames(variables.count) }
        var bytes = 0
        for (name, value) in variables {
            guard isName(name), !reservedNames.contains(name), !value.utf8.contains(0) else {
                throw .invalidName(name)
            }
            bytes += value.utf8.count
        }
        guard bytes <= maximumValueBytes else { throw .valuesTooLarge(bytes) }
    }

    /// Whether `type` may be the Mac program's `TERM`.
    public static func isTerminalType(_ type: String) -> Bool {
        !type.isEmpty && type.utf8.count <= maximumTerminalTypeBytes
            && type.utf8.allSatisfy { byte in
                isAlphanumeric(byte) || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_")
                    || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-")
            }
    }

    /// The Mac program's whole environment, as `NAME=value` strings in a fixed order: the
    /// inherited variables that `daemon` has, `LANG`, `PATH`, `TERM` when `terminalType` is
    /// given, then `variables` sorted by name. Nothing else of `daemon` is passed on.
    public static func build(
        daemon: [String: String], variables: [String: String], terminalType: String?
    ) -> [String] {
        var entries: [String] = []
        for name in inheritedNames {
            if let value = daemon[name] { entries.append("\(name)=\(value)") }
        }
        let language = daemon["LANG"].flatMap { $0.isEmpty ? nil : $0 } ?? fallbackLanguage
        entries.append("LANG=\(language)")
        entries.append("PATH=\(path)")
        if let terminalType { entries.append("TERM=\(terminalType)") }
        for name in variables.keys.sorted() where !reservedNames.contains(name) {
            entries.append("\(name)=\(variables[name]!)")
        }
        return entries
    }

    static func isName(_ name: String) -> Bool {
        guard let first = name.utf8.first, !isDigit(first) else { return false }
        return name.utf8.allSatisfy { isAlphanumeric($0) || $0 == UInt8(ascii: "_") }
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        isDigit(byte) || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
    }
}
