import AppKit
import MawClient
import MawCore
import MawProtocol
import MawXPC

/// Why a clipboard write of a pane's program is refused, as the pane's border says it.
struct EscapeRefusal: Error, Equatable {
    var reason: String

    init(_ reason: String) {
        self.reason = reason
    }

    init(_ refusal: MacRefusal) {
        reason =
            switch refusal {
            case .switchedOff: "Mac programs are off for this distribution"
            case .switchedOffInGuest: "interop is off in this distribution's /etc/maw.conf"
            case .machineStopping: "the distribution does not run"
            case .sessionLocked: "the screen is locked"
            case .notOnConsole: "your session is not on the screen"
            case .clipboardTooLarge: "the text is larger than 16 MiB"
            case .clipboardNotUTF8: "the text is not valid UTF-8"
            default: "the distribution cannot reach the Mac now"
            }
    }
}

/// What the escape sequences of a pane can reach on the Mac, and by which rules
/// (docs/decisions/0033-terminal-escape-policy.md). Tests replace each part.
struct MacReach: Sendable {
    /// Asks the daemon whether a distribution may use the Mac now.
    var access: @Sendable (DistroName) async throws(MawError) -> MacAccess = {
        name async throws(MawError) in
        try await DaemonClient.macAccess(
            of: .distribution(name), over: XPCConnection(machService: DaemonInterface.label()),
            within: .seconds(5), clock: ContinuousClock())
    }
    /// Replaces the clipboard with a text, or empties it; false if macOS did not take it.
    var writeClipboard: @MainActor @Sendable (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return text.isEmpty || NSPasteboard.general.setString(text, forType: .string)
    }
    var now: @MainActor @Sendable () -> ContinuousClock.Instant = { .now }
    /// Returns once a notice has been shown long enough.
    var noticeTime: @MainActor @Sendable () async -> Void = {
        try? await Task.sleep(for: .seconds(4))
    }

    /// What `origin`'s rules share: `nil` in a local pane, which the daemon's rules do not
    /// concern. A distribution that may not use the Mac now, or is not known yet, is refused.
    func share(for origin: SessionOrigin) async throws(EscapeRefusal) -> MacShareScope? {
        guard case .distribution(let name) = origin else { return nil }
        guard let name else { throw EscapeRefusal("the distribution has not opened yet") }
        let answer: MacAccess
        do throws(MawError) {
            answer = try await access(name)
        } catch {
            throw EscapeRefusal("maw's daemon could not be asked")
        }
        switch answer {
        case .allowed(let home, let folders): return MacShareScope(home: home, folders: folders)
        case .refused(let refusal): throw EscapeRefusal(refusal)
        }
    }
}
