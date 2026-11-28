/// A `binfmt_misc` entry that maw registers in a distribution
/// (docs/decisions/0025-mac-commands.md, decision 5). The initramfs has the agent write
/// `entries` into a file under `/run/binfmt.d`, which the distribution's systemd-binfmt
/// registers at boot and at every start. Phase 10 adds Rosetta's entry to the same list.
///
/// maw never sets the `C` flag, never writes to `register` or `status`, and never removes an
/// entry that it did not register.
public struct BinfmtEntry: Equatable, Sendable {
    /// The entry's name, beginning with `maw-`.
    public var name: String
    /// The bytes the file must begin with, after `mask` is applied.
    public var magic: [UInt8]
    /// The mask applied to the file's first bytes, or `nil` for all ones.
    public var mask: [UInt8]?
    /// The interpreter's path in the guest.
    public var interpreter: String
    /// The flags, never containing `C`.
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

    /// Every entry that maw registers, in the order of the file.
    public static let entries = [machOArm64, machOUniversal]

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
