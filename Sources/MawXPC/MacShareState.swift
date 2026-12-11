#if os(macOS)
    import MawCore

    /// What a machine has of the Mac's home directory: the share it started with
    /// (docs/decisions/0029-settings.md, decision 10). Interface version 13.
    public struct MacShareState: Codable, Equatable, Sendable {
        public var mode: MacShare.Mode
        /// Under `folders`, the shared folders directly in the home directory.
        public var folders: [String]
        /// In a session's reply, whether the distribution's `/etc/maw.conf` left `/mnt/mac`
        /// unmounted at this start; `nil` when it did not. Interface version 14.
        public var offInGuest: Bool?

        public init(mode: MacShare.Mode, folders: [String] = []) {
            self.mode = mode
            self.folders = folders
        }

        /// Whether a guest can write files of the home directory through it.
        public var isWritable: Bool { mode == .readWrite || mode == .folders }
    }

    /// Whether the switches (`~/.mawconfig`, each `distro.json`) hold against the guests
    /// (docs/decisions/0029-settings.md, decision 12; question 6 (a)). Interface version 13.
    public enum SwitchesState: Codable, Equatable, Sendable {
        /// No machine can write the home directory: `macShare` is `readOnly` or `off` for every
        /// running machine and for the next starts.
        case hold
        /// `macShare` is `readOnly` or `off`, but these running machines started with a share
        /// that they can write.
        case holdFromNextStart([DistroName])
        /// `macShare` is `readOnly` or `off`, but these distributions may run Mac programs, which
        /// run as the owner and can change every switch without the share.
        case interopOn([DistroName])
        /// `macShare = readWrite`.
        case doNotHold
        /// `macShare = folders`: maw cannot tell what the folders hold. `risky` names the shared
        /// folders that are `Library` or hold the running `mawd`.
        case notGuaranteed(risky: [RiskyFolder])
    }

    /// A shared folder that lets a guest run programs as the owner, and what it holds.
    public struct RiskyFolder: Codable, Equatable, Sendable {
        public var folder: String
        /// `~/Library/LaunchAgents`, or `the folder of mawd`.
        public var holds: String

        public init(folder: String, holds: String) {
            self.folder = folder
            self.holds = holds
        }
    }
#endif
