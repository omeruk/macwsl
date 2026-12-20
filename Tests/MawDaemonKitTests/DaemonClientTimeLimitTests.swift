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
    /// Answers `hello` and keeps every other request unanswered. `requests` gets each one.
    final class SilentDaemon: Sendable {
        let listener = XPCServiceListener.anonymous()
        let requests: AsyncStream<DaemonRequest>
        private let task: Task<Void, Never>

        init() {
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
                                if case .hello = request,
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

    @Test func aShutdownThatIsNotAnsweredEndsAtItsLimit() async throws {
        let daemon = SilentDaemon()
        let clock = TestClock()
        let connection = XPCConnection(endpoint: daemon.listener.endpoint)
        let shutdown = Task { () async -> Result<ShutdownSummary, MawError> in
            do throws(MawError) {
                return .success(
                    try await DaemonClient.shutDown(
                        over: connection, label: "test", paths: MawPaths(), force: false,
                        within: StopLimits.daemonAnswer, clock: clock))
            } catch {
                return .failure(error)
            }
        }
        var requests = daemon.requests.makeAsyncIterator()
        #expect(await requests.next() == .shutdown(force: false))
        clock.advance(by: StopLimits.daemonAnswer)

        let expected = MawError.daemonUnreachable(
            reason: "it did not answer within 210 seconds and may still be stopping its "
                + "distributions")
        // Should the request not end, the suite's time limit cancels this test, and the
        // connection's cancellation ends the request, so that the run goes on.
        let result = await withTaskCancellationHandler {
            await shutdown.value
        } onCancel: {
            connection.cancel()
        }
        #expect(throws: expected) { try result.get() }
    }
}
