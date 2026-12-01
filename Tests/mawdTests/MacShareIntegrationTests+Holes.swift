import CryptoKit
import Darwin
import Foundation
import Testing

/// Where a file's data is, through /mnt/mac (docs/decisions/0027-compressed-files-on-the-share.md).
///
/// macOS answers `SEEK_DATA` and `SEEK_HOLE` on an APFS-compressed file with `ENXIO` at every
/// offset, and Virtualization.framework's virtiofs server passes the answer on. Without maw's
/// kernel patch (`Guest/kernel/patches/0002-fuse-lseek-unknown-holes.patch`), programs that ask
/// where the data is, such as GNU `cp`, took the whole file for a hole and wrote zeros. Files
/// with real holes must keep them.
extension MacShareIntegrationTests {
    /// The programs that each test copies with, as `copy.sh` names them. `mv` runs only on files
    /// that have an `mv-` copy.
    static let copyPrograms = [
        "cp", "cp-sparse-never", "cp-sparse-always", "cp-into-share", "install", "tar",
        "tar-sparse", "dd", "rsync", "rsync-sparse", "shutil-copyfile",
    ]

    /// Copies each named file in `$1` with every program in `copyPrograms`, into a directory
    /// under /var/tmp (Ubuntu empties /tmp early in a boot), and prints one line per copy:
    /// `<program> <file> <sha256> <512-byte blocks>`, or `<program> <file> failed <error>`.
    static let copyScript = """
        set -u
        d=$1; shift
        t=$(mktemp -d -p /var/tmp) || exit 1
        trap 'rm -rf "$t"' EXIT
        # dash has no local variables: run's names differ from the loop's.
        run() {
            program=$1; file=$2; copy=$3; shift 3
            if "$@" 2> "$t/err" && [ -f "$copy" ]; then
                echo "$program $file $(sha256sum < "$copy" | cut -d ' ' -f 1) $(stat -c %b "$copy")"
            else
                echo "$program $file failed $(head -c 200 "$t/err" | tr '\\n' ' ')"
            fi
        }
        for f in "$@"; do
            s=$d/$f; o=$t/$f
            mkdir "$o"
            run cp "$f" "$o/cp" cp "$s" "$o/cp"
            run cp-sparse-never "$f" "$o/never" cp --sparse=never "$s" "$o/never"
            run cp-sparse-always "$f" "$o/always" cp --sparse=always "$s" "$o/always"
            run cp-into-share "$f" "$d/out-$f" cp "$s" "$d/out-$f"
            rm -f "$d/out-$f"
            run install "$f" "$o/install" install -m 644 "$s" "$o/install"
            run tar "$f" "$o/tar/$f" sh -c \\
                'mkdir "$3" && tar -cf "$3.tar" -C "$1" "$2" && tar -xf "$3.tar" -C "$3"' \\
                - "$d" "$f" "$o/tar"
            run tar-sparse "$f" "$o/tar-sparse/$f" sh -c \\
                'mkdir "$3" && tar -S -cf "$3.tar" -C "$1" "$2" && tar -xf "$3.tar" -C "$3"' \\
                - "$d" "$f" "$o/tar-sparse"
            run dd "$f" "$o/dd" dd if="$s" of="$o/dd" bs=1M status=none
            run rsync "$f" "$o/rsync" rsync "$s" "$o/rsync"
            run rsync-sparse "$f" "$o/rsync-sparse" rsync --sparse "$s" "$o/rsync-sparse"
            run shutil-copyfile "$f" "$o/shutil" python3 -c \\
                'import shutil, sys; shutil.copyfile(sys.argv[1], sys.argv[2])' "$s" "$o/shutil"
            if [ -e "$d/mv-$f" ]; then
                run mv "$f" "$o/mv" mv "$d/mv-$f" "$o/mv"
            fi
            rm -rf "$o"
        done
        """

    /// Prints `<DATA|HOLE>@<offset>=<result or errno name>` for each offset after the file.
    static let seekScript = """
        import errno, os, sys
        fd = os.open(sys.argv[1], os.O_RDONLY)
        for offset in map(int, sys.argv[2:]):
            for name, whence in (("DATA", os.SEEK_DATA), ("HOLE", os.SEEK_HOLE)):
                try:
                    answer = str(os.lseek(fd, offset, whence))
                except OSError as error:
                    answer = errno.errorcode[error.errno]
                print(f"{name}@{offset}={answer}")

        """

    /// The Mac's answers, in the form of `seekScript`.
    static func macSeekAnswers(_ file: URL, at offsets: [Int]) throws -> [String] {
        let fd = open(file.path(percentEncoded: false), O_RDONLY)
        try #require(fd >= 0, "open \(file.lastPathComponent): errno \(errno)")
        defer { close(fd) }
        var answers: [String] = []
        for offset in offsets {
            for (name, whence) in [("DATA", SEEK_DATA), ("HOLE", SEEK_HOLE)] {
                let answer = lseek(fd, off_t(offset), whence)
                let error = errno
                try #require(answer >= 0 || error == ENXIO, "lseek: errno \(error)")
                answers.append("\(name)@\(offset)=" + (answer >= 0 ? "\(answer)" : "ENXIO"))
            }
        }
        return answers
    }

    /// The guest's answers through /mnt/mac.
    func guestSeekAnswers(_ linux: String, _ name: String, at offsets: [Int]) async throws
        -> [String]
    {
        let answers = try await guest(
            "python3 '\(linux)/seek.py' '\(linux)/\(name)' "
                + offsets.map(String.init).joined(separator: " "))
        try #require(answers.status == 0, "\(answers.output)\(answers.standardError)")
        return answers.lines.filter { !$0.isEmpty }
    }

    /// Copies `names` in the guest with every program, and returns each copy's line by program,
    /// for each file.
    func copyInGuest(_ linux: String, _ names: [String], hasMove: Bool) async throws
        -> [String: [String: [String]]]
    {
        let copies = try await guest(
            "sh '\(linux)/copy.sh' '\(linux)' " + names.map { "'\($0)'" }.joined(separator: " "),
            timeout: .seconds(600))
        try #require(copies.status == 0, "\(copies.output)\(copies.standardError)")
        var byFile: [String: [String: [String]]] = [:]
        for line in copies.lines where !line.isEmpty {
            let fields = line.split(separator: " ", maxSplits: 3).map(String.init)
            try #require(fields.count >= 3, "unexpected line: \(line)")
            byFile[fields[1], default: [:]][fields[0]] = Array(fields.dropFirst(2))
        }
        let expected = Set(Self.copyPrograms + (hasMove ? ["mv"] : []))
        for name in names {
            #expect(Set(byFile[name, default: [:]].keys) == expected, "\(name): \(copies.output)")
        }
        return byFile
    }

    static func sha256(of file: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }
            .joined()
    }

    static func writeScripts(into mac: URL) throws {
        try Data(copyScript.utf8).write(to: mac.appending(path: "copy.sh"))
        try Data(seekScript.utf8).write(to: mac.appending(path: "seek.py"))
    }

    /// Copies of /usr/bin/true and /usr/bin/vim that APFS keeps compressed are copied intact by
    /// every program, and the guest learns that each is data from start to end.
    @Test func copiesACompressedFileIntact() async throws {
        try await maw.withMacDirectory { mac, linux in
            try Self.writeScripts(into: mac)
            let names = ["true", "vim"]
            var sizes: [String: Int] = [:]
            var digests: [String: String] = [:]
            for name in names {
                // FileManager.copyItem keeps a system file's compression, as the Finder does.
                for copy in [name, "mv-\(name)"] {
                    try FileManager.default.copyItem(
                        atPath: "/usr/bin/\(name)",
                        toPath: mac.appending(path: copy).path(percentEncoded: false))
                }
                var info = stat()
                let path = mac.appending(path: name).path(percentEncoded: false)
                try #require(lstat(path, &info) == 0, "lstat \(name): errno \(errno)")
                try #require(
                    info.st_flags & UInt32(UF_COMPRESSED) != 0,
                    "The copy of /usr/bin/\(name) is not compressed; the test needs one that is.")
                try #require(
                    Int(info.st_blocks) * 512 < Int(info.st_size),
                    "The copy of /usr/bin/\(name) does not look sparse, so cp would not ask.")
                sizes[name] = Int(info.st_size)
                digests[name] = try Self.sha256(of: mac.appending(path: name))
            }

            for name in names {
                let size = try #require(sizes[name])
                let middle = size / 2
                let answers = try await guestSeekAnswers(linux, name, at: [0, middle, size])
                #expect(
                    answers == [
                        "DATA@0=0", "HOLE@0=\(size)", "DATA@\(middle)=\(middle)",
                        "HOLE@\(middle)=\(size)", "DATA@\(size)=ENXIO", "HOLE@\(size)=ENXIO",
                    ], "\(name)")
            }

            let copies = try await copyInGuest(linux, names, hasMove: true)
            for name in names {
                for (program, fields) in copies[name, default: [:]] {
                    #expect(
                        fields.first == digests[name],
                        "\(program) copied \(name) as \(fields.joined(separator: " "))")
                }
            }
        }
    }

    /// Files with real holes keep them: the guest gives the Mac's answers inside each hole and
    /// at the end, every program copies the bytes intact, and the programs that make holes
    /// make them in the copy.
    @Test func keepsTheHolesOfSparseFiles() async throws {
        let mib = 1 << 20
        let chunk = 65_536
        // Name, size, and the holes, as offset and length.
        let files: [(String, Int, [(Int, Int)])] = [
            ("hole-at-end", 16 * mib, [(chunk, 16 * mib - chunk)]),
            ("hole-in-middle", 8 * mib + chunk, [(chunk, 8 * mib - chunk)]),
            ("all-hole", 4 * mib, [(0, 4 * mib)]),
        ]
        try await maw.withMacDirectory { mac, linux in
            try Self.writeScripts(into: mac)
            var digests: [String: String] = [:]
            for (name, size, holes) in files {
                let file = mac.appending(path: name)
                try Self.writeWithHoles(file, size: size, holes: holes)
                var info = stat()
                try #require(lstat(file.path(percentEncoded: false), &info) == 0)
                try #require(
                    Int(info.st_blocks) * 512 <= mib,
                    "APFS kept \(info.st_blocks) blocks of \(name); the holes were not made.")
                digests[name] = try Self.sha256(of: file)

                // At the start, inside each hole, in the data after it if any, and at the end.
                var offsets = [0]
                for (offset, length) in holes {
                    offsets.append(offset + length / 2)
                    if offset + length < size {
                        offsets.append(offset + length)
                    }
                }
                offsets.append(size)
                let answers = try await guestSeekAnswers(linux, name, at: offsets)
                #expect(answers == (try Self.macSeekAnswers(file, at: offsets)), "\(name)")
            }

            let names = files.map(\.0)
            let copies = try await copyInGuest(linux, names, hasMove: false)
            // A copy within the share loses a hole in the middle of a file
            // (docs/known-limitations.md), so cp-into-share is checked for its bytes only.
            let makingHoles = ["cp", "cp-sparse-always", "install", "tar-sparse", "rsync-sparse"]
            for name in names {
                for (program, fields) in copies[name, default: [:]] {
                    #expect(
                        fields.first == digests[name],
                        "\(program) copied \(name) as \(fields.joined(separator: " "))")
                    if makingHoles.contains(program) {
                        let blocks = fields.count > 1 ? Int(fields[1]) : nil
                        #expect(
                            blocks.map { $0 * 512 <= mib } == true,
                            "\(program) filled the holes of \(name): \(fields)")
                    }
                }
            }
        }
    }

    /// Writes `size` bytes of 0xAB to a new file, and then punches `holes` (offset, length) with
    /// `F_PUNCHHOLE`: APFS allocates what `pwrite` and `ftruncate` leave out.
    static func writeWithHoles(_ file: URL, size: Int, holes: [(Int, Int)]) throws {
        let fd = open(file.path(percentEncoded: false), O_RDWR | O_CREAT | O_EXCL, 0o644)
        try #require(fd >= 0, "open \(file.lastPathComponent): errno \(errno)")
        defer { close(fd) }
        let chunk = [UInt8](repeating: 0xAB, count: 65_536)
        var offset = 0
        while offset < size {
            let count = min(chunk.count, size - offset)
            try #require(pwrite(fd, chunk, count, off_t(offset)) == count, "errno \(errno)")
            offset += count
        }
        try #require(fsync(fd) == 0, "fsync: errno \(errno)")
        for (offset, length) in holes {
            var hole = fpunchhole_t(
                fp_flags: 0, reserved: 0, fp_offset: off_t(offset), fp_length: off_t(length))
            try #require(fcntl(fd, F_PUNCHHOLE, &hole) == 0, "F_PUNCHHOLE: errno \(errno)")
        }
    }
}
