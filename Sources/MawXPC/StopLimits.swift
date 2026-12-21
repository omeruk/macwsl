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
        /// distributions: longer than a start in progress (up to 50 s with a failed one's stop),
        /// a start that begins meanwhile (40 s), the questions, and one stop (100 s) together.
        /// Decision 10 of the record gives the sum; it is not part of the chain above.
        public static let daemonAnswer = Duration.seconds(210)
    }
#endif
