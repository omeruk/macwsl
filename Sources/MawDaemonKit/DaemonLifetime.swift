#if os(macOS)
    /// Decides when the daemon exits: after `idleTimeout` with no connected client and no
    /// active machine. launchd starts it again on the next connection, so an idle daemon
    /// costs nothing.
    public actor DaemonLifetime<C: Clock> where C.Duration == Duration {
        /// Sleeps for the timer, on `idleClock` if one was given.
        private let sleepWhileIdle: @Sendable (Duration) async throws -> Void
        private let idleTimeout: @Sendable () -> Duration
        private let onIdle: @Sendable (Duration) -> Void
        private var clients = 0
        private var machinesActive = false
        private var timer: Task<Void, Never>?
        private var hasExpired = false

        /// `onIdle` runs once, when the timeout expires.
        public init(
            clock: C, idleTimeout: Duration = DaemonTimeouts.daemonIdle,
            onIdle: @escaping @Sendable () -> Void
        ) {
            self.init(clock: clock, readIdleTimeout: { idleTimeout }, onIdle: { _ in onIdle() })
        }

        /// `readIdleTimeout` is asked each time the daemon becomes idle, so that a change of
        /// `daemonIdleTimeout` applies from the next idle period; `onIdle` runs once, with the
        /// timeout that expired. `idleClock`, if given, runs the timer in place of `clock`.
        public init(
            clock: C, idleClock: (any Clock<Duration>)? = nil,
            readIdleTimeout: @escaping @Sendable () -> Duration,
            onIdle: @escaping @Sendable (Duration) -> Void
        ) {
            if let idleClock {
                sleepWhileIdle = { @Sendable in try await idleClock.sleep(for: $0) }
            } else {
                sleepWhileIdle = { @Sendable in try await clock.sleep(for: $0) }
            }
            self.idleTimeout = readIdleTimeout
            self.onIdle = onIdle
        }

        /// Starts the first timer. launchd starts the daemon for a connection that usually
        /// arrives at once, which cancels it.
        public func begin() {
            update()
        }

        public func clientConnected() {
            clients += 1
            update()
        }

        public func clientDisconnected() {
            clients = max(0, clients - 1)
            update()
        }

        public func setMachinesActive(_ active: Bool) {
            machinesActive = active
            update()
        }

        public var isIdle: Bool {
            clients == 0 && !machinesActive
        }

        private func update() {
            guard !hasExpired else { return }
            guard isIdle else {
                timer?.cancel()
                timer = nil
                return
            }
            guard timer == nil else { return }
            let timeout = idleTimeout()
            timer = Task { [sleepWhileIdle] in
                do {
                    try await sleepWhileIdle(timeout)
                } catch {
                    return
                }
                expire(after: timeout)
            }
        }

        private func expire(after timeout: Duration) {
            guard isIdle, !hasExpired else { return }
            hasExpired = true
            onIdle(timeout)
        }
    }
#endif
