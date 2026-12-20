#if os(macOS)
    /// The time limits of a stop. Each covers the one before it
    /// (docs/decisions/0031-stopping-a-busy-guest.md).
    public enum StopLimits {
        /// How long a distribution may take to power off before its machine is stopped by
        /// force: longer than the 90 seconds that systemd gives a service by default.
        public static let distribution = Duration.seconds(100)
        /// How long launchd gives the daemon to exit after SIGTERM (`ExitTimeOut`), while it
        /// stops every distribution at the same time.
        public static let daemonExit = Duration.seconds(110)
        /// How long `mawd install` and `mawd uninstall` wait for the running daemon to stop its
        /// distributions. It is not part of the chain above.
        public static let daemonAnswer = Duration.seconds(210)
    }
#endif
