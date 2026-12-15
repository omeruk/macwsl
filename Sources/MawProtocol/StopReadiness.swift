/// Work that the guest does by itself and that a stop would interrupt, as the reply to
/// `stopReadiness` names it (docs/decisions/0031-stopping-a-busy-guest.md).
public enum StopObstacle: Codable, Equatable, Sendable, CustomStringConvertible {
    /// dpkg's locks, which every package operation holds. A guest can name no other file.
    public enum PackageLock: String, Codable, CaseIterable, Sendable {
        case frontend = "/var/lib/dpkg/lock-frontend"
        case database = "/var/lib/dpkg/lock"
    }

    /// A process holds the lock.
    case packageLock(path: PackageLock)
    /// `/usr/bin/unattended-upgrade` runs, which can be between two steps without a lock.
    case unattendedUpgrade
    /// A program holds a logind inhibitor in `block` or `block-weak` mode for `shutdown` or
    /// `idle`. Both texts are the program's own.
    case inhibitor(who: String, why: String)

    /// The reason for the daemon's log and for messages. An inhibitor's texts, which any program
    /// in the guest can choose, are made safe to show and cut short.
    public var description: String {
        switch self {
        case .packageLock(let path):
            return "a package operation is running (\(path.rawValue) is locked)"
        case .unattendedUpgrade:
            return "unattended-upgrade is running"
        case .inhibitor(let who, let why):
            return "\"\(Self.displayable(who))\" asks not to be stopped: "
                + "\"\(Self.displayable(why))\""
        }
    }

    /// An inhibitor's text without control characters, and at most 100 bytes of it.
    public static func displayable(_ text: String) -> String {
        DisplayableText.make(text, replacement: "?", byteLimit: 100)
    }
}

/// What `dpkg --audit` reports: the packages that an interrupted package operation left
/// unfinished. It comes from the guest, so decoding checks every part of it.
public struct PackageAudit: Codable, Equatable, Sendable {
    /// The most packages named; `count` counts the rest.
    public static let maximumNames = 16

    /// How many packages dpkg listed.
    public let count: Int
    /// The first of them, by name.
    public let packages: [String]

    /// Keeps the valid names of `packages`, each once, in order, and at most `maximumNames`.
    public init(packages: [String]) {
        let names = Set(packages.filter(Self.isPackageName)).sorted()
        count = names.count
        self.packages = Array(names.prefix(Self.maximumNames))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        count = try container.decode(Int.self, forKey: .count)
        packages = try container.decode([String].self, forKey: .packages)
        guard packages.count <= Self.maximumNames, count >= packages.count,
            count == 0 || !packages.isEmpty, packages.allSatisfy(Self.isPackageName)
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .packages, in: container,
                debugDescription: "an audit needs at most \(Self.maximumNames) package names, "
                    + "and a count of at least as many")
        }
    }

    /// What finishes the packages, for the messages about them.
    public static let remedy = "sudo dpkg --configure -a"

    /// The packages for a message: at most five names, and how many more there are.
    public var summary: String {
        let names = packages.prefix(5)
        let more = count - names.count
        return names.joined(separator: ", ") + (more > 0 ? ", and \(more) more" : "")
    }

    /// Whether `name` can be a Debian package's name, with its architecture after a colon.
    static func isPackageName(_ name: String) -> Bool {
        (1...128).contains(name.utf8.count)
            && name.utf8.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "a")...UInt8(ascii: "z"),
                    UInt8(ascii: "A")...UInt8(ascii: "Z"),
                    UInt8(ascii: "0")...UInt8(ascii: "9"),
                    UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: ":"):
                    true
                default: false
                }
            }
    }
}
