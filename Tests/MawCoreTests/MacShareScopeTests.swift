import Testing

@testable import MawCore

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

    /// A name ends at the byte `/`, also before a combining mark, which makes one character of
    /// the two: in a shared folder, as a shared folder, and directly in the home directory.
    @Test func containsANameThatBeginsWithACombiningMark() {
        let folders = MacShareScope(home: "/Users/ayse", folders: ["src", "\u{301}x"])
        for name in ["src/\u{301}b", "\u{301}x", "\u{301}x/b"] {
            #expect(
                folders.macPath(forGuestPath: "/mnt/mac/" + name)
                    == .success("/Users/ayse/" + name), "\(name.unicodeScalars)")
        }
        let whole = MacShareScope(home: "/Users/ayse")
        #expect(whole.contains(realPath: "/Users/ayse/\u{301}b", realHome: "/Users/ayse"))
    }

    /// `~/.mawconfig` has a folder's name as its owner typed it, and the disk may hold the same
    /// name with its letters decomposed: both are the shared folder.
    @Test func containsASharedFolderWithDecomposedLetters() {
        let scope = MacShareScope(home: "/Users/ayse", folders: ["B\u{FC}cher"])
        for name in ["B\u{FC}cher", "Bu\u{308}cher"] {
            let path = "/Users/ayse/" + name
            #expect(scope.contains(realPath: path, realHome: "/Users/ayse"))
            #expect(scope.contains(realPath: path + "/a", realHome: "/Users/ayse"))
        }
    }

    /// An empty name, which `~/.mawconfig` cannot give, shares nothing.
    @Test func sharesNothingForAnEmptyName() {
        let scope = MacShareScope(home: "/Users/ayse", folders: [""])
        for path in ["/Users/ayse", "/Users/ayse/a"] {
            #expect(!scope.contains(realPath: path, realHome: "/Users/ayse"))
        }
    }

    /// A folder whose name only begins like a shared one is not shared, also when the rest
    /// begins with a combining mark.
    @Test func leavesOutAFolderWhoseNameOnlyBeginsLikeASharedOne() {
        let scope = MacShareScope(home: "/Users/ayse", folders: ["Bu"])
        for name in ["Buch", "Bu\u{308}cher", "Bu\u{308}"] {
            let path = "/Users/ayse/" + name
            #expect(!scope.contains(realPath: path, realHome: "/Users/ayse"))
            #expect(!scope.contains(realPath: path + "/a", realHome: "/Users/ayse"))
        }
    }
}
