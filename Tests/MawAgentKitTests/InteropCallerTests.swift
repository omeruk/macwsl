import MawProtocol
import Testing

@testable import MawAgentKit

/// The cases that phase 09's Part 1 measured with `unshare` (decision record 0025, "What the
/// platform does", "Callers"), as fixtures.
@Suite struct InteropCallerTests {
    static let agent: [String: String] = Dictionary(
        uniqueKeysWithValues: InteropCallerCheck.namespaces.map {
            ($0, "\($0):[40265318\($0.count)]")
        })

    static func check(
        uid: UInt32, namespaces: [String: String] = agent, alive: Bool = true,
        defaultUser: UInt32? = 1000, ownNamespaces: [String: String] = agent,
        unreadable: Set<String> = []
    ) -> (uid: UInt32?, result: Result<MacCaller, MacRefusal>) {
        let system = InteropCallerCheck.System(
            peer: { _ in (pid: 4242, uid: uid) },
            peerStillLives: { _ in alive },
            namespace: { pid, name in
                if pid == "self", unreadable.contains(name) { return .unreadable }
                let identity = pid == "self" ? ownNamespaces[name] : namespaces[name]
                return identity.map { .identity($0) } ?? .absent
            },
            defaultUserID: { defaultUser })
        return InteropCallerCheck(system: system).check(7)
    }

    static func differing(_ names: [String]) -> [String: String] {
        var result = agent
        for name in names { result[name] = "\(name):[1]" }
        return result
    }

    @Test func admitsRootAndTheDefaultUserInTheAgentsNamespaces() {
        #expect(Self.check(uid: 0).result == .success(.root))
        #expect(Self.check(uid: 1000).result == .success(.defaultUser))
    }

    @Test func refusesAnotherUser() {
        #expect(Self.check(uid: 65534).result == .failure(.userNotAllowed))
        #expect(Self.check(uid: 1000, defaultUser: nil).result == .failure(.userNotAllowed))
    }

    @Test func refusesAUserNamespaceThatTheDefaultUserMade() {
        // `unshare --user --map-root-user`: root inside, user ID 1000 outside.
        #expect(
            Self.check(uid: 1000, namespaces: Self.differing(["user"])).result
                == .failure(.otherNamespace))
    }

    @Test func refusesAUserNamespaceThatRootMade() {
        #expect(
            Self.check(uid: 0, namespaces: Self.differing(["user"])).result
                == .failure(.otherNamespace))
    }

    @Test func refusesAContainerOfRootsInTheInitialUserNamespace() {
        // `unshare --mount --pid --net --uts --ipc --cgroup --fork --mount-proc` as root.
        let container = Self.differing(["mnt", "pid", "net", "uts", "ipc", "cgroup"])
        #expect(Self.check(uid: 0, namespaces: container).result == .failure(.otherNamespace))
    }

    @Test func refusesARootlessContainer() {
        let container = Self.differing(["user", "mnt", "pid", "net"])
        #expect(Self.check(uid: 1000, namespaces: container).result == .failure(.otherNamespace))
    }

    @Test(arguments: InteropCallerCheck.namespaces)
    func refusesAnyOneDifferingNamespace(_ name: String) {
        #expect(
            Self.check(uid: 0, namespaces: Self.differing([name])).result
                == .failure(.otherNamespace))
    }

    @Test func refusesAPeerWhoseNamespacesCannotBeRead() {
        #expect(Self.check(uid: 0, namespaces: [:]).result == .failure(.otherNamespace))
    }

    @Test func refusesAPeerThatNoLongerLives() {
        // Its process ID may belong to another process by the time its namespaces were read.
        #expect(Self.check(uid: 0, alive: false).result == .failure(.otherNamespace))
    }

    @Test func ignoresANamespaceThatTheAgentsKernelDoesNotHave() {
        var own = Self.agent
        own["time"] = nil
        #expect(Self.check(uid: 0, ownNamespaces: own).result == .success(.root))
    }

    @Test func reportsTheUserIDForTheLog() {
        #expect(Self.check(uid: 65534).uid == 65534)
    }

    /// Only a namespace that the kernel lacks is skipped: one that the agent cannot read for
    /// another reason shows nothing about the caller.
    @Test func refusesWhenTheAgentCannotReadItsOwnNamespace() {
        #expect(Self.check(uid: 0, unreadable: ["mnt"]).result == .failure(.otherNamespace))
    }
}
