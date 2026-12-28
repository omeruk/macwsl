import AppKit
import MawClient
import MawCore
import MawMacFiles
import MawProtocol
import MawXPC

/// Why a pane's clipboard write or link is refused, as the pane's border says it.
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
    /// The longest link that is opened, in bytes of the form in which it would be opened.
    static let maximumLinkSize = 2_048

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
    /// Checks a path of Linux under a share, or else one of the Mac, as `xdg-open`'s are.
    var examine: @Sendable (String, MacShareScope?) -> Result<OpenItem, OpenRefusal> = {
        path, share in
        share.map { OpenFileCheck(share: $0).check(guestPath: path) }
            ?? OpenFileCheck.check(macPath: path)
    }
    /// Opens a checked item. Returns macOS's reason if it did not.
    var open: @MainActor @Sendable (OpenItem) async -> String? = { item in
        guard let url = item.location else { return "the URL is not valid" }
        do {
            _ = try await NSWorkspace.shared.open(url, configuration: .init())
            return nil
        } catch {
            return error.localizedDescription
        }
    }
    var pause: @MainActor @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// What `origin`'s rules share: `nil` in a local pane, which the daemon's rules do not
    /// concern. A distribution that may not use the Mac now, or is not known yet, is refused.
    func share(for origin: SessionOrigin) async throws(EscapeRefusal) -> MacShareScope? {
        guard case .distribution(let name) = origin else { return nil }
        guard let name else { throw EscapeRefusal("the distribution has not opened yet") }
        switch try? await access(name) {
        case .allowed(let home, let folders): return MacShareScope(home: home, folders: folders)
        case .refused(let refusal): throw EscapeRefusal(refusal)
        case nil: throw EscapeRefusal("maw's daemon could not be asked")
        }
    }

    /// What `link` opens by the rules of `origin`, after every check.
    func item(for link: String, from origin: SessionOrigin) async throws(EscapeRefusal) -> OpenItem
    {
        let target: OpenTarget
        do throws(OpenTarget.Problem) {
            target = try OpenTarget.classify(link)
        } catch {
            throw EscapeRefusal(error.localizedDescription)
        }
        let share = try await share(for: origin)
        let item: OpenItem
        switch target {
        case .url(let text):
            // `URL` percent-encodes what a URL may not contain: the question shows what opens.
            guard let url = URL(string: text) else { throw EscapeRefusal("the URL is not valid") }
            item = .url(url.absoluteString)
        case .path(let given):
            let path = share == nil ? (given as NSString).expandingTildeInPath : given
            guard path.hasPrefix("/") else { throw EscapeRefusal("only absolute paths are opened") }
            // macOS can hold the opening of a file, for example while it asks the user.
            switch try await inTime({ await runOnDedicatedThread { file(path, in: share) } }) {
            case .success(let checked): item = checked
            case .failure(let refusal): throw EscapeRefusal(refusal.localizedDescription)
            }
        }
        guard item.name.utf8.count <= Self.maximumLinkSize else {
            throw EscapeRefusal("it is longer than \(Self.maximumLinkSize) bytes")
        }
        return item
    }

    /// What `step` returns, unless it takes longer than a minute, as for a file on a volume that is
    /// gone. It is then left to end on its own.
    func inTime<T: Sendable>(_ step: @escaping @Sendable () async -> T) async throws(EscapeRefusal)
        -> T
    {
        let (answers, answer) = AsyncStream.makeStream(of: T.self)
        Task { answer.yield(await step()) }
        let limit = Task {
            await pause(.seconds(60))
            answer.finish()
        }
        defer { limit.cancel() }
        for await first in answers { return first }
        throw EscapeRefusal("macOS did not answer in time")
    }

    /// Examines `path`. If no file has the whole name, a line number at its end, such as `:12` or
    /// `:12:4`, is left out.
    private func file(_ path: String, in share: MacShareScope?) -> Result<OpenItem, OpenRefusal> {
        let result = examine(path, share)
        guard case .failure(let refusal) = result, refusal.refusal == .openNotFound,
            let number = path.range(of: ":[0-9]+(:[0-9]+)?$", options: .regularExpression)
        else { return result }
        return examine(String(path[..<number.lowerBound]), share)
    }
}

extension OpenItem {
    /// The URL, or the file's full path on the Mac.
    var name: String {
        switch self {
        case .url(let name), .file(let name, _): name
        }
    }

    var location: URL? {
        switch self {
        case .url(let url): URL(string: url)
        case .file(let path, let isDirectory): URL(fileURLWithPath: path, isDirectory: isDirectory)
        }
    }
}
