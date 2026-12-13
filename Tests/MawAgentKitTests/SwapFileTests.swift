import CMawSystem
import Foundation
import Testing

@testable import MawAgentKit

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The swap file (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 6) in a root
/// laid out in a temporary directory, whose owner stands in for root, with a fake `swapon`.
@Suite(.timeLimit(.minutes(2))) struct SwapFileTests {
    final class Calls: @unchecked Sendable {
        var headers: [[UInt8]] = []
        var inodes: [ino_t] = []
        /// What each `swapon` returns; 0 once there are none left.
        var results: [Int32] = []
    }

    static let file = "var/lib/maw/swap"

    func apply(
        _ root: RootFixture, _ mebibytes: UInt64, calls: Calls = Calls(), owner: UInt32? = nil
    )
        -> (active: Bool, line: String?)
    {
        let descriptor = open(root.directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { close(descriptor) }
        return SwapFile.apply(
            inRoot: descriptor, mebibytes: mebibytes,
            system: .init(
                owner: owner ?? getuid(), pageSize: 4096,
                allocate: { ftruncate($0, off_t($1)) == 0 ? 0 : errno },
                enable: { file in
                    var page = [UInt8](repeating: 0, count: 4096)
                    #expect(pread(file, &page, page.count, 0) == page.count)
                    var status = stat()
                    #expect(fstat(file, &status) == 0)
                    calls.headers.append(page)
                    calls.inodes.append(status.st_ino)
                    return calls.results.isEmpty ? 0 : calls.results.removeFirst()
                }))
    }

    func size(_ root: RootFixture) -> Int64? {
        var status = stat()
        return lstat(root.path(Self.file), &status) == 0 ? Int64(status.st_size) : nil
    }

    @Test func createsTheFileOnceAndUsesItAgain() throws {
        let root = try RootFixture()
        let calls = Calls()
        let first = apply(root, 2, calls: calls)
        #expect(first.active && first.line == "swapping to /var/lib/maw/swap, 2 MiB")
        var status = stat()
        #expect(lstat(root.path(Self.file), &status) == 0)
        #expect(status.st_mode & 0o7777 == 0o600 && status.st_size == 2 << 20)
        #expect(apply(root, 2, calls: calls).active)
        #expect(calls.inodes.count == 2 && calls.inodes[0] == calls.inodes[1])
        // As mkswap writes it: version 1, the last page, and the signature.
        let header = calls.headers[0]
        #expect(Array(header[1024..<1032]) == [1, 0, 0, 0, 255, 1, 0, 0])
        #expect(header.suffix(10) == Array("SWAPSPACE2".utf8)[...])
    }

    @Test func makesAnotherFileForAnotherSizeAndForOneThatCannotBeUsed() throws {
        let root = try RootFixture()
        #expect(apply(root, 2).active)
        #expect(apply(root, 3).active && size(root) == 3 << 20)
        let calls = Calls()
        calls.results = [EINVAL]
        #expect(apply(root, 3, calls: calls).active)
        #expect(calls.headers.count == 2, "a file with holes is made anew")
    }

    @Test func deletesTheFileWithoutSwap() throws {
        let root = try RootFixture()
        #expect(apply(root, 1).active)
        let off = apply(root, 0)
        #expect(!off.active && off.line == nil && size(root) == nil)
        // Nothing is created for it.
        let bare = try RootFixture()
        #expect(apply(bare, 0).line == nil)
        #expect(!FileManager.default.fileExists(atPath: bare.path("var")))
    }

    @Test func leavesNoFileBehindAfterAFailure() throws {
        let root = try RootFixture()
        let calls = Calls()
        calls.results = [EPERM]
        let failed = apply(root, 1, calls: calls)
        #expect(!failed.active && size(root) == nil)
        #expect(
            failed.line?.hasPrefix("no swap: /var/lib/maw/swap of 1 MiB cannot be used") == true)
        #expect(!apply(root, 1 << 21).active && size(root) == nil)
    }

    /// A file that is not maw's is neither used nor deleted, whatever the setting.
    @Test func touchesNoFileThatFailsTheChecks() throws {
        let cases: [(String, (RootFixture) throws -> Void)] = [
            ("is not a regular file", { try $0.link(Self.file, to: "/etc/shadow") }),
            ("is not a regular file", { try $0.makeDirectory(Self.file) }),
            ("does not have mode 600", { try $0.write(Self.file, "x") }),
            (
                "has more than one link",
                {
                    try $0.write("etc/shadow", "secret")
                    try $0.makeDirectory("var/lib/maw")
                    try #require(chmod($0.path("etc/shadow"), 0o600) == 0)
                    try #require(link($0.path("etc/shadow"), $0.path(Self.file)) == 0)
                }
            ),
        ]
        for (reason, lay) in cases {
            let root = try RootFixture()
            try root.write("etc/shadow", "secret")
            try lay(root)
            let on = apply(root, 1)
            #expect(!on.active && on.line == "no swap: /var/lib/maw/swap \(reason)")
            #expect(
                apply(root, 0).line == "/var/lib/maw/swap \(reason), so it is left as it is")
            #expect(try root.kind(Self.file) != .other || size(root) != nil)
            #expect(
                try String(contentsOfFile: root.path("etc/shadow"), encoding: .utf8) == "secret")
        }
    }

    @Test func followsNoLinkAndTrustsNoOneElsesDirectory() throws {
        let root = try RootFixture()
        try root.makeDirectory("elsewhere")
        try root.makeDirectory("var/lib")
        try root.link("var/lib/maw", to: "/elsewhere")
        #expect(apply(root, 1).line == "no swap: /var/lib/maw is a symbolic link")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path("elsewhere")) == [])

        let open = try RootFixture()
        try open.makeDirectory("var/lib/maw")
        try #require(chmod(open.path("var/lib/maw"), 0o777) == 0)
        #expect(
            apply(open, 1).line == "no swap: /var/lib/maw is not a directory only root can write")
        let foreign = try RootFixture()
        try foreign.makeDirectory("var")
        #expect(!apply(foreign, 1, owner: getuid() + 1).active)
        #expect(size(foreign) == nil)
    }
}
