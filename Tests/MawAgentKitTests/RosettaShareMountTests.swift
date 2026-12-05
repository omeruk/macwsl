import Foundation
import MawCore
import Testing

@testable import MawAgentKit

/// The mount of Rosetta's share from the initramfs (docs/decisions/0028-rosetta.md, decision
/// 4), against a root laid out in a temporary directory, with a fake mount call.
@Suite(.timeLimit(.minutes(2))) struct RosettaShareMountTests {
    final class Calls: @unchecked Sendable {
        var tags: [String] = []
        var options: [String] = []
        var directories: [String] = []
    }

    /// Mounts with a fake that records its arguments and the directory it was given, by the
    /// inode that the descriptor names, and returns `result`.
    func mount(_ root: RootFixture, tag: String = Rosetta.tag, result: Int32 = 0)
        -> (mounted: Bool, lines: [String], calls: Calls)
    {
        let calls = Calls()
        let outcome = RosettaShareMount.run(root: root.directory, tag: tag) {
            tag, directory, options in
            calls.tags.append(tag)
            calls.options.append(options)
            var status = stat()
            if fstat(directory, &status) == 0 {
                calls.directories.append("\(status.st_ino)")
            }
            return result
        }
        return (outcome.mounted, outcome.lines, calls)
    }

    @Test func mountsAtRunMawRosettaWithRootAsOwner() throws {
        let root = try RootFixture()
        try root.makeDirectory("run/maw")
        let result = mount(root)
        #expect(result.mounted)
        #expect(
            result.lines == [
                "maw-initramfs: /run/maw/rosetta: mounted the share maw-rosetta, read-only"
            ])
        #expect(result.calls.tags == ["maw-rosetta"])
        #expect(result.calls.options == ["uid=0,gid=0"])
        #expect(try root.kind("run/maw/rosetta") == .directory(0o755))
        #expect(result.calls.directories == ["\(try root.inode("run/maw/rosetta"))"])
    }

    @Test func refusesAnotherTag() throws {
        let root = try RootFixture()
        let result = mount(root, tag: "maw-mac")
        #expect(!result.mounted)
        #expect(result.calls.tags.isEmpty)
        #expect(result.lines.first?.contains("the share maw-mac is unknown") == true)
    }

    @Test func followsNoLink() throws {
        let root = try RootFixture()
        try root.makeDirectory("elsewhere")
        try root.makeDirectory("run")
        try root.link("run/maw", to: "/elsewhere")
        let result = mount(root)
        #expect(!result.mounted)
        #expect(result.calls.tags.isEmpty)
        #expect(result.lines.first?.contains("/run/maw is a symbolic link") == true)

        let second = try RootFixture()
        try second.makeDirectory("run/maw")
        try second.link("run/maw/rosetta", to: "/run")
        let linked = mount(second)
        #expect(!linked.mounted)
        #expect(linked.lines.first?.contains("/run/maw/rosetta is a symbolic link") == true)
    }

    @Test func reportsAFailedMount() throws {
        let root = try RootFixture()
        try root.makeDirectory("run/maw")
        let result = mount(root, result: ENOENT)
        #expect(!result.mounted)
        #expect(result.lines.first?.contains("mounting the share maw-rosetta failed") == true)
    }
}
