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

/// The swap file of `swap` in `~/.mawconfig`
/// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 6), which the initramfs
/// creates and enables before systemd starts. The root file system may come from an archive that
/// someone else made, so no component of the path may be a link, every directory must be root's
/// alone to write, and a file that is there already is used or deleted only if it is a regular
/// file with one link, root's, with mode 600.
enum SwapFile {
    static let path = "/var/lib/maw/swap"
    private static let name = "swap"

    /// What applying the setting needs from the system; tests supply their own.
    struct System: Sendable {
        /// The user whose files these must be: root.
        var owner: UInt32
        var pageSize: Int
        /// Reserves the bytes of an empty file, and returns 0 or an errno value.
        var allocate: @Sendable (_ file: Int32, _ size: Int64) -> Int32
        /// Starts swapping to the file, and returns 0 or an errno value.
        var enable: @Sendable (_ file: Int32) -> Int32

        static let live = System(
            owner: 0, pageSize: Int(sysconf(Int32(_SC_PAGESIZE))),
            allocate: { maw_allocate($0, $1) }, enable: { maw_swap_on($0) })
    }

    /// Makes a swap file of `mebibytes` and enables it, or deletes one that is no longer wanted.
    /// Returns whether swapping is on, and a line for the console. A failure never stops the
    /// boot.
    static func apply(inRoot root: Int32, mebibytes: UInt64, system: System = .live)
        -> (active: Bool, line: String?)
    {
        func off(_ reason: String) -> (Bool, String?) { (false, "no swap: \(reason)") }
        let directory: OwnedDescriptor
        switch open(inRoot: root, creating: mebibytes > 0, system: system) {
        case .success(let opened?): directory = opened
        case .success(nil): return (false, nil)
        case .failure(let problem):
            return mebibytes > 0 ? off(problem.reason) : (false, nil)
        }
        defer { directory.close() }

        var status = stat()
        var exists = fstatat(directory.rawValue, name, &status, AT_SYMLINK_NOFOLLOW) == 0
        if exists, let problem = problem(with: status, system: system) {
            return mebibytes > 0
                ? off("\(path) \(problem)")
                : (false, "\(path) \(problem), so it is left as it is")
        }
        guard mebibytes > 0, mebibytes <= 1 << 20 else {
            if exists { unlinkat(directory.rawValue, name, 0) }
            return (false, mebibytes > 0 ? "no swap: the size is not valid" : nil)
        }
        let size = Int64(mebibytes) << 20
        if exists, Int64(status.st_size) == size {
            var descriptor: Int32 = -1
            if maw_openat(
                directory.rawValue, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, &descriptor)
                == 0
            {
                let file = OwnedDescriptor(descriptor)
                defer { file.close() }
                if fstat(file.rawValue, &status) == 0, problem(with: status, system: system) == nil,
                    enable(file.rawValue, size: size, system: system) == 0
                {
                    return (true, on(mebibytes))
                }
            }
            // For example a file with holes, as an archive stores it: made anew below.
        }
        if exists {
            exists = unlinkat(directory.rawValue, name, 0) != 0
            if exists { return off("\(path) cannot be replaced (\(describe(errno)))") }
        }
        var descriptor: Int32 = -1
        var error = maw_create_at(directory.rawValue, name, 0o600, &descriptor)
        guard error == 0 else { return off("\(path) cannot be created (\(describe(error)))") }
        let file = OwnedDescriptor(descriptor)
        defer { file.close() }
        error = system.allocate(file.rawValue, size)
        if error == 0 { error = enable(file.rawValue, size: size, system: system) }
        guard error == 0 else {
            unlinkat(directory.rawValue, name, 0)
            return off("\(path) of \(mebibytes) MiB cannot be used (\(describe(error)))")
        }
        return (true, on(mebibytes))
    }

    private static func on(_ mebibytes: UInt64) -> String {
        "swapping to \(path), \(mebibytes) MiB"
    }

    /// Why a path cannot be used, in the words of the console line.
    struct Problem: Error, Equatable { var reason: String }

    /// Opens `/var/lib/maw`, without following links; `nil` when it does not exist and is not to
    /// be created.
    private static func open(inRoot root: Int32, creating: Bool, system: System)
        -> Result<OwnedDescriptor?, Problem>
    {
        var parent = root
        var opened: [OwnedDescriptor] = []
        defer { for directory in opened { directory.close() } }
        for (name, path) in [("var", "/var"), ("lib", "/var/lib"), ("maw", "/var/lib/maw")] {
            var status = stat()
            if !creating, fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) != 0 {
                return .success(nil)
            }
            switch MountPoint.component(name, path: path, in: parent) {
            case .failure(let refusal): return .failure(Problem(reason: refusal.reason))
            case .success(let directory):
                opened.append(directory)
                parent = directory.rawValue
            }
            guard fstat(parent, &status) == 0, status.st_uid == system.owner,
                status.st_mode & 0o022 == 0
            else {
                return .failure(Problem(reason: "\(path) is not a directory only root can write"))
            }
        }
        return .success(opened.popLast())
    }

    private static func problem(with status: stat, system: System) -> String? {
        if status.st_mode & mode_t(S_IFMT) != mode_t(S_IFREG) { return "is not a regular file" }
        if status.st_uid != system.owner { return "does not belong to root" }
        if status.st_mode & 0o7777 != 0o600 { return "does not have mode 600" }
        if status.st_nlink != 1 { return "has more than one link" }
        return nil
    }

    private static func enable(_ file: Int32, size: Int64, system: System) -> Int32 {
        let header = header(size: size, pageSize: system.pageSize)
        guard lseek(file, 0, SEEK_SET) == 0 else { return errno }
        do throws(SystemError) {
            try writeAll(header, to: file)
        } catch {
            return error.code
        }
        return system.enable(file)
    }

    /// The first page of a swap area, as `mkswap` writes it: from byte 1,024 the version 1 and
    /// the number of the last page, then the label, and the signature at the page's end.
    static func header(size: Int64, pageSize: Int) -> [UInt8] {
        var page = [UInt8](repeating: 0, count: pageSize)
        func put(_ value: UInt32, at offset: Int) {
            for byte in 0..<4 {
                page[offset + byte] = UInt8(truncatingIfNeeded: value >> (8 * byte))
            }
        }
        put(1, at: 1024)
        put(UInt32(size / Int64(pageSize) - 1), at: 1028)
        page.replaceSubrange(1052..<1060, with: Array("maw-swap".utf8))
        page.replaceSubrange((pageSize - 10)..., with: Array("SWAPSPACE2".utf8))
        return page
    }

    private static func describe(_ error: Int32) -> String { MacShareMount.describe(error) }
}
