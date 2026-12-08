#if os(macOS)
    import MawCore

    /// The Mac paths that a machine's guest may reach through Mac programs and `open`: those
    /// of the share that the machine started with (docs/decisions/0029-settings.md, decision 13).
    public struct MacShareScope: Equatable, Sendable {
        /// The shared home directory, or `nil` when the machine has no share.
        public var home: String?
        /// Under `macShare = folders`, the shared folders directly in `home`; `nil` for all of
        /// it.
        public var folders: [String]?

        public init(home: String?, folders: [String]? = nil) {
            self.home = home
            self.folders = folders
        }

        /// Why a guest path has no Mac path: `reason` is `nil` for a path outside `/mnt/mac`.
        public struct Refusal: Error, Equatable {
            public var reason: String?
        }

        static let offReason =
            "the Mac share is off for this distribution (macShare = off in ~/.mawconfig on the "
            + "Mac), so no Linux path has a Mac path"
        static let foldersReason =
            "the Mac shares only the folders that macShareFolders names in ~/.mawconfig on the Mac"

        /// The Mac path of `guestPath` under the share, or why it has none.
        public func macPath(forGuestPath guestPath: String) -> Result<String, Refusal> {
            guard let home else { return .failure(Refusal(reason: Self.offReason)) }
            guard let macPath = MacPath(home: home)?.macPath(forGuestPath: guestPath) else {
                return .failure(Refusal(reason: nil))
            }
            guard folders == nil || contains(realPath: macPath, realHome: home) else {
                return .failure(Refusal(reason: Self.foldersReason))
            }
            return .success(macPath)
        }

        /// Whether `realPath`, resolved, lies in what is shared, with `realHome` the home
        /// directory resolved: under `folders`, in one of the folders, never the home itself.
        public func contains(realPath: String, realHome: String) -> Bool {
            guard home != nil else { return false }
            let roots = folders.map { $0.map { realHome + "/" + $0 } } ?? [realHome]
            return roots.contains { realPath == $0 || realPath.hasPrefix($0 + "/") }
        }
    }
#endif
