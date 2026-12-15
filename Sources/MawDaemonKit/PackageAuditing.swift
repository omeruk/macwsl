#if os(macOS)
    import MawCore
    import MawProtocol

    /// Asks a distribution once after its start which packages an interrupted package operation
    /// left unfinished (docs/decisions/0031-stopping-a-busy-guest.md).
    enum PackageAuditing {
        /// How long after the start the first question comes, so that the session that started
        /// the distribution does not compete with it.
        static let delay = Duration.seconds(2)
        /// How long the next question waits while a package operation runs.
        static let interval = Duration.seconds(60)
        /// How often the daemon asks before it gives up until the next start.
        static let questions = 60

        /// The unfinished packages, or `nil` if a package operation ran at every question or the
        /// task was cancelled.
        static func result(
            clock: some Clock<Duration>,
            ask: () async throws(MawError) -> PackageAudit?
        ) async throws(MawError) -> PackageAudit? {
            for question in 0..<questions {
                do {
                    try await clock.sleep(for: question == 0 ? delay : interval)
                } catch {
                    return nil
                }
                if let audit = try await ask() { return audit }
            }
            return nil
        }
    }
#endif
