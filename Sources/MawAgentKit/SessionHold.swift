import Logging
import MawProtocol

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Holds the sessions of a machine that has only just started until systemd-binfmt has finished,
/// failed, or been skipped, so that the first command may be a Mac or an x86_64 program
/// (docs/decisions/0030-guest-settings-and-lifecycle.md, decision 8). `maw-session-hold.service`
/// then makes a file, and later sessions do not wait at all.
public final class SessionHold: @unchecked Sendable {
    /// How long after the agent is ready sessions are held at most.
    public static let limit = Duration.seconds(1)

    private let lock = ConditionLock()
    private var isOver = false
    private let isReleased: @Sendable () -> Bool
    private let deadline: ContinuousClock.Instant
    private let logger: Logger

    /// The agent becomes ready when it makes its hold.
    public init(
        limit: Duration = limit, logger: Logger = Logger(label: "dev.maw.agent"),
        isReleased: @escaping @Sendable () -> Bool = {
            access(BootPreparation.releasePath, F_OK) == 0
        }
    ) {
        self.isReleased = isReleased
        self.logger = logger
        deadline = .now + limit
    }

    /// Returns once sessions may start.
    public func wait() {
        while !lock.withLock({ isOver }) {
            let released = isReleased()
            guard released || ContinuousClock.now >= deadline else {
                usleep(2_000)
                continue
            }
            let first = lock.withLock {
                defer { isOver = true }
                return !isOver
            }
            if first, !released {
                logger.warning(
                    "systemd-binfmt has not finished; sessions start without waiting for it")
            }
        }
    }
}
