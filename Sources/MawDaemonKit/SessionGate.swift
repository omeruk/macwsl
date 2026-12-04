#if os(macOS)
    import CoreGraphics
    import Foundation
    import MawProtocol
    import os

    /// One reading of the owner's session: whether the screen is locked, by the undocumented
    /// key `CGSSessionScreenIsLocked`, and whether the session is on the console, by
    /// `kCGSessionOnConsoleKey`, `nil` when the dictionary does not have it.
    public struct SessionReading: Sendable, Equatable {
        public var screenLocked: Bool
        public var onConsole: Bool?

        public init(screenLocked: Bool, onConsole: Bool?) {
            self.screenLocked = screenLocked
            self.onConsole = onConsole
        }
    }

    /// Reads the owner's session; `nil` when there is no session dictionary.
    public protocol SessionReader: Sendable {
        func read() -> SessionReading?
    }

    /// Decides whether a clipboard or open request may go ahead while the owner's session is
    /// as read (docs/decisions/0026-clipboard-and-open.md, decision 5): refused when the key or
    /// the lock notifications say locked, or when the session is not on the console or cannot
    /// be read. A pure type: the readings, the notifications, and the time come from outside.
    public struct SessionGate: Sendable {
        /// How long the key and the notifications may disagree before the log says so.
        public static let disagreementLimit = Duration.seconds(5)

        /// The lock state that the notifications last gave, or the key's at the start.
        public private(set) var notifiedLocked: Bool
        /// The later of the last notification and the last request at which the two agreed.
        private var agreedAt: ContinuousClock.Instant
        /// Whether the current disagreement was logged.
        private var logged = false
        /// Whether lock notifications arrive; without them, as in the test daemon, only the
        /// readings decide.
        private let followsNotifications: Bool

        public init(
            initial: SessionReading?, now: ContinuousClock.Instant,
            followsNotifications: Bool = true
        ) {
            self.followsNotifications = followsNotifications
            notifiedLocked = followsNotifications ? initial?.screenLocked ?? false : false
            agreedAt = now
        }

        /// A lock or unlock notification arrived.
        public mutating func notified(locked: Bool, now: ContinuousClock.Instant) {
            notifiedLocked = locked
            agreedAt = now
            logged = false
        }

        /// The refusal for a request now, if any, and a line for the log when the key and the
        /// notifications have disagreed for `disagreementLimit` or more, once per disagreement.
        public mutating func decide(_ reading: SessionReading?, now: ContinuousClock.Instant)
            -> (refusal: MacRefusal?, logLine: String?)
        {
            guard let reading else { return (.notOnConsole, nil) }
            guard followsNotifications else {
                if reading.screenLocked { return (.sessionLocked, nil) }
                return (reading.onConsole == true ? nil : .notOnConsole, nil)
            }
            var line: String?
            if reading.screenLocked == notifiedLocked {
                agreedAt = now
                logged = false
            } else if !logged, now - agreedAt >= Self.disagreementLimit {
                logged = true
                line =
                    reading.screenLocked
                    ? "the screen lock key says locked, but the last lock notification said "
                        + "unlocked; clipboard and open requests are refused"
                    : "the lock notifications say locked, but the screen lock key is absent; "
                        + "clipboard and open requests are refused"
            }
            if reading.screenLocked || notifiedLocked { return (.sessionLocked, line) }
            guard reading.onConsole == true else { return (.notOnConsole, line) }
            return (nil, line)
        }
    }

    /// The owner's session as macOS reports it, through `CGSessionCopyCurrentDictionary`.
    public struct CGSessionReader: SessionReader {
        public init() {}

        public func read() -> SessionReading? {
            guard let dictionary = CGSessionCopyCurrentDictionary() as? [String: Any] else {
                return nil
            }
            return SessionReading(
                screenLocked: (dictionary["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue
                    ?? false,
                onConsole: (dictionary[kCGSessionOnConsoleKey as String] as? NSNumber)?.boolValue)
        }
    }

    /// The test daemon's session (`mawd serve --session-state-file`): the file's word,
    /// `unlocked`, `locked`, or `notOnConsole`, read for every request. A missing or unreadable
    /// file, or another word, is no session, which refuses.
    public struct SessionStateFileReader: SessionReader {
        public let path: String

        public init(path: String) {
            self.path = path
        }

        public func read() -> SessionReading? {
            guard let data = FileManager.default.contents(atPath: path), data.count <= 64 else {
                return nil
            }
            switch String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            {
            case "unlocked": return SessionReading(screenLocked: false, onConsole: true)
            case "locked": return SessionReading(screenLocked: true, onConsole: true)
            case "notOnConsole": return SessionReading(screenLocked: false, onConsole: false)
            default: return nil
            }
        }
    }

    /// The owner's session for the daemon's clipboard and open requests: a `SessionGate`, fed
    /// by the lock notifications and by a reading per request.
    public final class MacSession: Sendable {
        private let reader: any SessionReader
        private let now: @Sendable () -> ContinuousClock.Instant
        private let log: DaemonLog
        private let gate: OSAllocatedUnfairLock<SessionGate>

        /// `followsNotifications` is false when no `ScreenLockMonitor` feeds the session, as for
        /// the test daemon's state file: each reading then decides alone.
        public init(
            reader: any SessionReader, log: DaemonLog, followsNotifications: Bool = true,
            now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
        ) {
            self.reader = reader
            self.now = now
            self.log = log
            gate = OSAllocatedUnfairLock(
                initialState: SessionGate(
                    initial: reader.read(), now: now(), followsNotifications: followsNotifications))
        }

        /// A lock (`true`) or unlock notification.
        public func notified(locked: Bool) {
            let instant = now()
            gate.withLock { $0.notified(locked: locked, now: instant) }
        }

        /// The refusal for a clipboard or open request now, if any.
        public func check() -> MacRefusal? {
            let reading = reader.read()
            let instant = now()
            let (refusal, line) = gate.withLock { $0.decide(reading, now: instant) }
            if let line { log.notice(line) }
            return refusal
        }
    }

    /// Observes the distributed lock and unlock notifications on the main run loop, which
    /// `mawd`'s main thread runs, for as long as it lives. Tests give names of their own and
    /// never post the real ones, which other applications would see.
    public final class ScreenLockMonitor: Sendable {
        public static let lockedName = "com.apple.screenIsLocked"
        public static let unlockedName = "com.apple.screenIsUnlocked"

        private let observers: OSAllocatedUnfairLock<[NSObjectProtocol]>

        /// Registers the observers. Distributed notifications arrive through the run loop of
        /// the thread that registers them, which must therefore run it: `mawd`'s main thread.
        /// `queue` runs the handler; the main queue unless a test gives its own.
        public init(
            lockedName: String = lockedName, unlockedName: String = unlockedName,
            queue: OperationQueue = .main, notified: @escaping @Sendable (Bool) -> Void
        ) {
            let center = DistributedNotificationCenter.default()
            let locked = center.addObserver(
                forName: Notification.Name(lockedName), object: nil, queue: queue
            ) { _ in notified(true) }
            let unlocked = center.addObserver(
                forName: Notification.Name(unlockedName), object: nil, queue: queue
            ) { _ in notified(false) }
            observers = OSAllocatedUnfairLock(uncheckedState: [locked, unlocked])
        }

        deinit {
            let center = DistributedNotificationCenter.default()
            observers.withLock { observers in
                for observer in observers { center.removeObserver(observer) }
            }
        }
    }
#endif
