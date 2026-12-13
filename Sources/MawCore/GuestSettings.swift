/// A feature that `/etc/maw.conf` can turn off in its distribution
/// (docs/decisions/0030-guest-settings-and-lifecycle.md). It can never turn on what the Mac has
/// turned off.
public enum GuestFeature: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// `[automount] enabled`: the share at `/mnt/mac`.
    case automount
    /// `[interop] enabled`: Mac programs, the clipboard, and opening on the Mac.
    case interop
    /// `[interop] rosetta`: x86_64 programs through Rosetta.
    case rosetta
    /// `[interop] browser`: maw's `BROWSER`.
    case browser

    /// The setting, keyed as `MawConf.values` is.
    public var key: String {
        switch self {
        case .automount: "automount.enabled"
        case .interop: "interop.enabled"
        case .rosetta: "interop.rosetta"
        case .browser: "interop.browser"
        }
    }
}

/// The arguments that the daemon adds to the kernel command line for the settings of pull
/// request C (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 4). The guest files
/// list those that they apply in `manifest.json`, as `bootArguments`.
public enum BootArgument: String, Equatable, Hashable, Sendable, CaseIterable {
    /// `maw.dns=off`: no DNS through the Mac.
    case dns = "maw.dns"
    /// `maw.swap=<MiB>`: a swap file of that size.
    case swap = "maw.swap"

    /// For the measurements only (`mawd serve --without-session-hold`): sessions do not wait for
    /// systemd-binfmt.
    public static let withoutSessionHold = "maw.hold=off"

    /// The argument's value in `commandLine`, or `nil`.
    public func value(in commandLine: String) -> String? {
        let prefix = "\(rawValue)="
        return commandLine.split(whereSeparator: { $0 == " " || $0 == "\n" })
            .last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }
}
