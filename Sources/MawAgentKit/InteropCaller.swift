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

/// Decides who may ask the agent to run a Mac program (docs/decisions/0025-mac-commands.md,
/// decision 7): user ID 0 or the default user's, and only in every namespace of the agent's
/// own. The agent checks a client as soon as it accepts the connection, before it reads a
/// byte.
///
/// `SO_PEERCRED` alone is not enough: a user namespace that the default user made reports user
/// ID 1000, and a container of root's reports 0. So the peer's namespaces, read for its process
/// ID, are compared with the agent's; then the peer's pidfd (`SO_PEERPIDFD`) must still name a
/// live process, so that a process ID that was reused in between cannot pass.
public struct InteropCallerCheck: Sendable {
    /// The namespaces compared, as named under `/proc/<pid>/ns`.
    public static let namespaces = ["user", "mnt", "pid", "net", "cgroup", "uts", "ipc", "time"]

    /// What the check needs from the guest. `live()` is the real one; tests supply their own.
    public struct System: Sendable {
        /// The peer's process ID and user ID, or `nil` if they cannot be read.
        public var peer: @Sendable (_ connection: Int32) -> (pid: Int32, uid: UInt32)?
        /// Whether the peer's pidfd still names a live process after the namespaces were read;
        /// false if there is no pidfd.
        public var peerStillLives: @Sendable (_ connection: Int32) -> Bool
        /// The identity of namespace `name` of process `pid` (`self` for the agent), such as
        /// `user:[4026531837]`.
        public var namespace: @Sendable (_ pid: String, _ name: String) -> Namespace
        /// The default user's ID, from `/etc/maw.conf` and `/etc/passwd`, or `nil`.
        public var defaultUserID: @Sendable () -> UInt32?

        public init(
            peer: @escaping @Sendable (Int32) -> (pid: Int32, uid: UInt32)?,
            peerStillLives: @escaping @Sendable (Int32) -> Bool,
            namespace: @escaping @Sendable (String, String) -> Namespace,
            defaultUserID: @escaping @Sendable () -> UInt32?
        ) {
            self.peer = peer
            self.peerStillLives = peerStillLives
            self.namespace = namespace
            self.defaultUserID = defaultUserID
        }

        /// The guest's: `SO_PEERCRED`, `SO_PEERPIDFD`, `/proc`, and the session planner's
        /// default user.
        public static func live(guest: GuestSystem) -> System {
            System(
                peer: { connection in
                    var pid: pid_t = 0
                    var uid: uid_t = 0
                    guard maw_peer_credentials(connection, &pid, &uid) == 0, pid > 0 else {
                        return nil
                    }
                    return (Int32(pid), UInt32(uid))
                },
                peerStillLives: { connection in
                    let pidfd = maw_peer_pidfd(connection)
                    guard pidfd >= 0 else { return false }
                    defer { close(pidfd) }
                    return maw_pidfd_is_alive(pidfd) == 0
                },
                namespace: { pid, name in
                    var buffer = [CChar](repeating: 0, count: 128)
                    let count = readlink("/proc/\(pid)/ns/\(name)", &buffer, buffer.count - 1)
                    guard count > 0 else {
                        return count < 0 && errno == ENOENT ? .absent : .unreadable
                    }
                    return .identity(
                        String(
                            decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self
                        ))
                },
                defaultUserID: {
                    // As sessions use it: `[user] default` in `/etc/maw.conf`.
                    guard
                        let name = guest.readFile("/etc/maw.conf").flatMap({
                            MawConf(parsing: $0).defaultUser
                        }),
                        let account = UserDatabase.account(
                            named: name, passwd: guest.readFile("/etc/passwd") ?? "", group: "")
                    else { return nil }
                    return account.uid
                })
        }
    }

    /// A namespace as read under `/proc/<pid>/ns`.
    public enum Namespace: Equatable, Sendable {
        case identity(String)
        /// The kernel does not have it (`ENOENT`), as `time` without `CONFIG_TIME_NS`.
        case absent
        /// It exists or may exist, but cannot be read.
        case unreadable
    }

    public let system: System

    public init(system: System) {
        self.system = system
    }

    /// The caller of `connection`, with its user ID, or why it is refused.
    public func check(_ connection: Int32) -> (uid: UInt32?, result: Result<MacCaller, MacRefusal>)
    {
        guard let peer = system.peer(connection) else { return (nil, .failure(.userNotAllowed)) }
        // The namespaces first, so that a container's root, which reports user ID 0, is named
        // for what it is.
        for name in Self.namespaces {
            switch system.namespace("self", name) {
            case .absent:
                // A namespace that the agent's own kernel does not have cannot differ.
                continue
            case .unreadable:
                // Without the agent's own, nothing shows that the caller shares it.
                return (peer.uid, .failure(.otherNamespace))
            case .identity(let own):
                guard system.namespace(String(peer.pid), name) == .identity(own) else {
                    return (peer.uid, .failure(.otherNamespace))
                }
            }
        }
        guard system.peerStillLives(connection) else {
            return (peer.uid, .failure(.otherNamespace))
        }
        if peer.uid == 0 { return (peer.uid, .success(.root)) }
        if let defaultUser = system.defaultUserID(), defaultUser == peer.uid {
            return (peer.uid, .success(.defaultUser))
        }
        return (peer.uid, .failure(.userNotAllowed))
    }
}
