import CMawSystem
import Darwin
import Testing
import os

@testable import MawTerminalKit

/// A local shell opens its pseudo-terminal as the daemon does, with `maw_open_ptmx`: when macOS
/// refuses the opening because it met another one, the app asks again at once. Both runs of CI in
/// which `LocalShellSessionTests` failed with "Device not configured" met such a refusal.
@Suite(.serialized) struct OpenTerminalTests {
    /// What is left to refuse, and how often the function for opening was called.
    private static let opening = OSAllocatedUnfairLock<(refusals: ArraySlice<Int32>, calls: Int)>(
        initialState: ([], 0))

    /// Starts `/usr/bin/true` with a function for opening that fails with each of `refusals` in
    /// turn and then opens a terminal. Returns how it ended, or the failure's reason.
    private static func start(refusing refusals: [Int32]) async -> String {
        opening.withLock { $0 = (refusals[...], 0) }
        let output = OutputPump<TerminationStatus>()
        do throws(TerminalSessionError) {
            let process = try PseudoTerminalProcess(
                executable: "/usr/bin/true", argv0: "true", environment: [], directory: "/",
                size: winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0), output: output,
                openTerminal: { flags in
                    let refusal = OpenTerminalTests.opening.withLock { opening in
                        opening.calls += 1
                        return opening.refusals.popFirst()
                    }
                    if let refusal {
                        errno = refusal
                        return -1
                    }
                    // A refusal that this opening really meets is not the test's to count.
                    return maw_open_ptmx(flags) { open("/dev/ptmx", $0) }
                })
            let status = await output.deliver { _ in }
            withExtendedLifetime(process) {}
            return status == .exited(0) ? "started" : "ended with \(String(describing: status))"
        } catch {
            guard case .startFailed(let reason) = error else { return "\(error)" }
            return reason
        }
    }

    private static var calls: Int { opening.withLock { $0.calls } }

    @Test(arguments: [-6, ENXIO]) func asksAgainAfterARefusal(_ refusal: Int32) async {
        #expect(await Self.start(refusing: [refusal]) == "started")
        #expect(Self.calls == 2)
    }

    @Test func reportsTheFifthRefusal() async {
        #expect(
            await Self.start(refusing: [Int32](repeating: ENXIO, count: 9))
                == "no pseudo-terminal is available: Device not configured")
        #expect(Self.calls == 5)
    }

    @Test func reportsAnotherErrorAtOnce() async {
        #expect(
            await Self.start(refusing: [EMFILE])
                == "no pseudo-terminal is available: Too many open files")
        #expect(Self.calls == 1)
    }
}
