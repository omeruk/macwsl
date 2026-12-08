import MawCore
import Testing

@testable import MawDaemonKit

/// The Mac paths that a machine's guest may reach (docs/decisions/0029-settings.md,
/// decision 13).
@Suite struct MacShareScopeTests {
    @Test func translatesUnderTheWholeHomeDirectory() {
        let scope = MacShareScope(home: "/Users/ayse")
        #expect(scope.macPath(forGuestPath: "/mnt/mac/a/b") == .success("/Users/ayse/a/b"))
        // A path that is not normalized is refused, as MacPath refuses it.
        #expect(scope.macPath(forGuestPath: "/mnt/mac/a/../b") == .failure(.init(reason: nil)))
        #expect(scope.macPath(forGuestPath: "/mnt/mac") == .success("/Users/ayse"))
        #expect(scope.macPath(forGuestPath: "/tmp/x") == .failure(.init(reason: nil)))
    }

    @Test func translatesNothingWithoutAShare() {
        let scope = MacShareScope(home: nil)
        #expect(
            scope.macPath(forGuestPath: "/mnt/mac/a")
                == .failure(.init(reason: MacShareScope.offReason)))
        #expect(!scope.contains(realPath: "/Users/ayse", realHome: "/Users/ayse"))
    }

    /// Only the folders, never the home directory itself or a folder whose name begins alike.
    @Test func translatesOnlyTheSharedFolders() {
        let scope = MacShareScope(home: "/Users/ayse", folders: ["src"])
        #expect(scope.macPath(forGuestPath: "/mnt/mac/src/app") == .success("/Users/ayse/src/app"))
        for path in ["/mnt/mac", "/mnt/mac/srcs", "/mnt/mac/Secret/src"] {
            #expect(
                scope.macPath(forGuestPath: path)
                    == .failure(.init(reason: MacShareScope.foldersReason)), "\(path)")
        }
        #expect(scope.contains(realPath: "/Users/ayse/src", realHome: "/Users/ayse"))
        #expect(!scope.contains(realPath: "/Users/ayse", realHome: "/Users/ayse"))
    }
}
