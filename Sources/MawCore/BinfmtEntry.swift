/// A `binfmt_misc` entry that maw registers in a distribution
/// (docs/decisions/0025-mac-commands.md, decision 5). The initramfs has the agent write
/// `entries` into a file under `/run/binfmt.d`, which the distribution's systemd-binfmt
/// registers at boot and at every start. Rosetta's entry, or the entry that stands in for it, is
/// written beside them, in a file of its own (docs/decisions/0028-rosetta.md, decision 4).
///
/// maw never sets the `C` flag, Rosetta's entry included, never writes to `register` or
/// `status`, and never writes `-1` to an entry.
public struct BinfmtEntry: Equatable, Sendable {
    /// The entry's name, beginning with `maw-`.
    public var name: String
    /// The bytes the file must begin with, after `mask` is applied.
    public var magic: [UInt8]
    /// The mask applied to the file's first bytes, or `nil` for all ones.
    public var mask: [UInt8]?
    /// The interpreter's path in the guest.
    public var interpreter: String
    /// The flags, never containing `C`, for any entry of maw's.
    public var flags: String

    /// The file under `/run/binfmt.d` that holds `entries`, so that systemd-binfmt registers
    /// them again at every start.
    public static let fileName = "maw-macos.conf"
    /// Where systemd-binfmt reads runtime entries.
    public static let directory = "/run/binfmt.d"
    /// The interpreter: the agent's binary, linked under this name by the initramfs.
    public static let macInterpreter = "/run/maw/mac-exec"

    /// Thin arm64 Mach-O executables: `MH_MAGIC_64` (`0xfeedfacf`, little-endian), then
    /// `CPU_TYPE_ARM64` (`0x0100000c`).
    public static let machOArm64 = BinfmtEntry(
        name: "maw-macho-arm64", magic: [0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01],
        mask: nil, interpreter: macInterpreter, flags: "PF")

    /// Universal Mach-O files: `FAT_MAGIC` (`0xcafebabe`, big-endian), then an architecture
    /// count below 32. A Java class file has the same magic, followed by its version, 45 or
    /// more, which the mask refuses.
    public static let machOUniversal = BinfmtEntry(
        name: "maw-macho-universal", magic: [0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x00],
        mask: [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xe0], interpreter: macInterpreter,
        flags: "PF")

    /// The Mach-O entries, in the order of `maw-macos.conf`.
    public static let entries = [machOArm64, machOUniversal]

    /// The file under `/run/binfmt.d` that holds Rosetta's entry or the one that stands in for
    /// it. Its name sorts after `maw-macos.conf`, so systemd-binfmt registers it after them.
    public static let rosettaFileName = "maw-rosetta.conf"

    /// x86_64 ELF executables and shared objects, as Apple's registration of Rosetta matches
    /// them ("Running Intel binaries in Linux VMs"): a 64-bit little-endian ELF header with
    /// `e_type` 2 or 3 and `e_machine` `EM_X86_64` (62).
    public static let x86_64Magic: [UInt8] = [
        0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x02, 0x00, 0x3e, 0x00,
    ]
    public static let x86_64Mask: [UInt8] = [
        0xff, 0xff, 0xff, 0xff, 0xff, 0xfe, 0xfe, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xfe, 0xff, 0xff, 0xff,
    ]

    /// Rosetta, for x86_64 ELF files, with `P` and `F` and not Apple's `C`
    /// (docs/decisions/0028-rosetta.md, decision 4).
    public static let rosetta = BinfmtEntry(
        name: "maw-rosetta", magic: x86_64Magic, mask: x86_64Mask,
        interpreter: Rosetta.interpreter, flags: "PF")

    /// The entry that stands in for Rosetta's when it is missing: the same name, magic, and
    /// mask, with the agent's binary as `rosetta-missing` (decision 5).
    public static let rosettaMissing = BinfmtEntry(
        name: "maw-rosetta", magic: x86_64Magic, mask: x86_64Mask,
        interpreter: Rosetta.missingInterpreter, flags: "PF")

    /// What `maw-rosetta.conf` holds, from the kernel command line and whether Rosetta's
    /// interpreter is mounted: Rosetta's entry when it is; the stand-in when the command line
    /// says that Rosetta is missing or names a share that is not mounted; nothing when the
    /// command line says nothing about Rosetta, as an older daemon's does.
    public static func rosettaEntry(commandLine: String, interpreterMounted: Bool)
        -> BinfmtEntry?
    {
        let parsed = Rosetta.CommandLine(commandLine)
        if parsed.shareTag == Rosetta.tag && interpreterMounted {
            return rosetta
        }
        return parsed.stubReason == nil ? nil : rosettaMissing
    }

    /// The contents of `maw-rosetta.conf` with `entry`.
    public static func rosettaFileContents(_ entry: BinfmtEntry) -> String {
        "# Written by maw at every boot. docs/distributions.md\n" + entry.registration + "\n"
    }

    /// The line that registers the entry, in the format of binfmt.d(5) and of the kernel's
    /// `register` file: `:name:M::magic:mask:interpreter:flags`, with every byte of the magic
    /// and the mask as `\xHH`.
    public var registration: String {
        ":\(name):M::\(Self.escaped(magic)):\(mask.map(Self.escaped) ?? ""):\(interpreter):\(flags)"
    }

    /// The file's contents: a comment and one line per entry.
    public static var fileContents: String {
        "# Written by maw at every boot. docs/distributions.md\n"
            + entries.map(\.registration).joined(separator: "\n") + "\n"
    }

    /// Whether a file that begins with `header` matches the entry, as the kernel decides it at
    /// offset 0.
    public func matches(header: [UInt8]) -> Bool {
        guard header.count >= magic.count else { return false }
        for index in magic.indices {
            let maskByte = mask?[index] ?? 0xff
            if header[index] & maskByte != magic[index] & maskByte { return false }
        }
        return true
    }

    private static func escaped(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef")
        return bytes.map { "\\x\(digits[Int($0 >> 4)])\(digits[Int($0 & 0x0f)])" }.joined()
    }
}
