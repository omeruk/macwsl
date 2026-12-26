import Foundation
import MawClient
import MawCore
import MawXPC
import Testing

/// `mawd install` and `mawd uninstall` wait for the running daemon's answer for
/// `StopLimits.daemonAnswer` of awake time at most. An anonymous listener in this process
/// plays a daemon that greets and then never answers; no Mach service is registered, and the
/// limit passes on a test clock.
@Suite(.timeLimit(.minutes(1))) struct DaemonClientTimeLimitTests {
    /// Answers `hello`, unless `greets` is false, and keeps every other request unanswered.
    /// `requests` gets each request that it does not answer.
    final class SilentDaemon: Sendable {
        let listener = XPCServiceListener.anonymous()
        let requests: AsyncStream<DaemonRequest>
        private let task: Task<Void, Never>

        init(greets: Bool = true) {
            let (requests, continuation) = AsyncStream.makeStream(of: DaemonRequest.self)
            self.requests = requests
            let info = DaemonInfo(
                version: MawVersion.current, processID: getpid(),
                interfaceVersion: DaemonInterface.version)
            task = Task { [listener] in
                await withDiscardingTaskGroup { group in
                    for await peer in listener.peers {
                        group.addTask {
                            // Held, so that no reply is ever sent for them.
                            var unanswered: [XPCObject] = []
                            for await case .message(let message) in peer.events {
                                guard
                                    let request = try? InterfaceCoding.decode(
                                        DaemonRequest.self, from: message, as: .daemon)
                                else { continue }
                                if greets, case .hello = request,
                                    let reply = try? InterfaceCoding.encodeReply(
                                        to: message, DaemonReply.welcome(info))
                                {
                                    peer.send(reply)
                                } else {
                                    unanswered.append(message)
                                    continuation.yield(request)
                                }
                            }
                            _ = unanswered
                        }
                    }
                }
            }
            listener.activate()
        }

        deinit {
            listener.cancel()
            task.cancel()
        }
    }

    /// A home without a LaunchAgents folder, so that a connection that ends never makes the
    /// client ask launchd about the label.
    static let emptyHome = MawPaths(
        homeDirectory: FileManager.default.temporaryDirectory.appending(
            path: "maw-no-home-\(UUID().uuidString)"))

    @Test func aShutdownThatIsNotAnsweredEndsAtItsLimit() async throws {
        let daemon = SilentDaemon()
        let clock = TestClock()
        let connection = XPCConnection(endpoint: daemon.listener.endpoint)
        let shutdown = Task { () async -> Result<ShutdownSummary, MawError> in
            do throws(MawError) {
                return .success(
                    try await DaemonClient.shutDown(
                        over: connection, label: "test", paths: Self.emptyHome, force: false,
                        within: StopLimits.daemonAnswer, clock: clock))
            } catch {
                return .failure(error)
            }
        }
        var requests = daemon.requests.makeAsyncIterator()
        #expect(await requests.next() == .shutdown(force: false))
        clock.advance(by: StopLimits.daemonAnswer)

        let expected = MawError.daemonStopUnanswered(seconds: 210)
        // Should the request not end, the suite's time limit cancels this test, which ends the
        // wait and cancels the connection.
        let result = try await value(of: shutdown) { connection.cancel() }
        #expect(throws: expected) { try result.get() }
    }

    /// The terminal app asks before each clipboard write and each link of a Linux pane: a daemon
    /// that hangs, before or after its greeting, must not hold up the pane's next one.
    @Test(arguments: [true, false])
    func macAccessThatIsNotAnsweredEndsAtItsLimit(greets: Bool) async throws {
        let daemon = SilentDaemon(greets: greets)
        let clock = TestClock()
        let connection = XPCConnection(endpoint: daemon.listener.endpoint)
        let asking = Task { () async -> Result<MacAccess, MawError> in
            do throws(MawError) {
                return .success(
                    try await DaemonClient.macAccess(
                        of: .initramfs, over: connection, label: "test", paths: Self.emptyHome,
                        within: .seconds(5), clock: clock))
            } catch {
                return .failure(error)
            }
        }
        var requests = daemon.requests.makeAsyncIterator()
        let request = await requests.next()
        #expect((request == .macAccess(.initramfs)) == greets)
        clock.advance(by: .seconds(5))

        let result = try await value(of: asking) { connection.cancel() }
        #expect(
            throws: MawError.daemonUnreachable(reason: "it did not answer within 5 seconds")
        ) {
            try result.get()
        }
    }

    /// A daemon that never greets did not have the shutdown: the expiry says that it did not
    /// answer, not that it may still be stopping its distributions.
    @Test func aGreetingThatIsNotAnsweredIsNotAnUnansweredShutdown() async throws {
        let daemon = SilentDaemon(greets: false)
        let clock = TestClock()
        let connection = XPCConnection(endpoint: daemon.listener.endpoint)
        let shutdown = Task { () async -> Result<ShutdownSummary, MawError> in
            do throws(MawError) {
                return .success(
                    try await DaemonClient.shutDown(
                        over: connection, label: "test", paths: Self.emptyHome, force: false,
                        within: StopLimits.daemonAnswer, clock: clock))
            } catch {
                return .failure(error)
            }
        }
        var requests = daemon.requests.makeAsyncIterator()
        let first = await requests.next()
        #expect(first.map { if case .hello = $0 { true } else { false } } == true)
        clock.advance(by: StopLimits.daemonAnswer)

        let result = try await value(of: shutdown) { connection.cancel() }
        #expect(
            throws: MawError.daemonUnreachable(reason: "it did not answer hello within 210 seconds")
        ) {
            try result.get()
        }
    }
}
