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

/// Mounts Rosetta's share at `/run/maw/rosetta` in a distribution, from the initramfs before
/// `binfmt-entries` (docs/decisions/0028-rosetta.md, decision 4). `/init` runs it as
/// `maw-agent mount-rosetta-share <root> <tag>` when the kernel command line carries
/// `maw.rosetta=<tag>`.
///
/// `<root>/run` is the tmpfs that `/init` mounted and `<root>/run/maw` the directory that it made,
/// so nothing of the distribution's disk is on the path; each component is still examined
/// without following links and opened with `O_NOFOLLOW`, and the mount is made on the opened
/// directory itself. The mount is read-only, with `nosuid` and `nodev`, and its files show as
/// root's (`uid=0,gid=0`, maw's kernel patch 0001). A failure never stops the boot: the result
/// is a line on the console, and `binfmt-entries` then writes the entry that stands in for
/// Rosetta's.
public enum RosettaShareMount {
    /// The mount data: every file shows root as its owner and group.
    static let options = "uid=0,gid=0"

    public static func mount(root: String, tag: String) -> (mounted: Bool, lines: [String]) {
        run(root: root, tag: tag)
    }

    /// `mount(root:tag:)`, with the mount call given: it mounts on an open directory and returns
    /// 0 or an errno value. Tests pass a fake.
    static func run(
        root: String, tag: String,
        mount: (_ tag: String, _ directory: Int32, _ options: String) -> Int32 = {
            maw_mount_virtiofs_read_only($0, $1, $2)
        }
    ) -> (mounted: Bool, lines: [String]) {
        let prefix = "maw-initramfs: \(Rosetta.mountPoint)"
        guard tag == Rosetta.tag else {
            return (
                false,
                ["\(prefix) is not mounted: the share \(MacShareMount.printable(tag)) is unknown"]
            )
        }
        var rootDescriptor: Int32 = -1
        let error = maw_openat(AT_FDCWD, root, O_RDONLY | O_DIRECTORY | O_CLOEXEC, &rootDescriptor)
        guard error == 0 else {
            let reason = "\(MacShareMount.printable(root)) cannot be opened"
            return (
                false, ["\(prefix) is not mounted: \(reason) (\(MacShareMount.describe(error)))"]
            )
        }
        let rootDirectory = OwnedDescriptor(rootDescriptor)
        defer { rootDirectory.close() }
        var parent = rootDirectory.rawValue
        var opened: [OwnedDescriptor] = []
        defer { for directory in opened { directory.close() } }
        for (name, path) in [("run", "/run"), ("maw", "/run/maw"), ("rosetta", Rosetta.mountPoint)]
        {
            switch MountPoint.component(name, path: path, in: parent) {
            case .success(let directory):
                opened.append(directory)
                parent = directory.rawValue
            case .failure(let refusal):
                return (false, ["\(prefix) is not mounted: \(refusal.reason)"])
            }
        }
        let result = mount(tag, parent, options)
        guard result == 0 else {
            return (
                false,
                [
                    "\(prefix) is not mounted: mounting the share \(tag) failed"
                        + " (\(MacShareMount.describe(result)))"
                ]
            )
        }
        return (true, ["\(prefix): mounted the share \(tag), read-only"])
    }
}
