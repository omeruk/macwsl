import MawClient
import MawCore
import Testing
import os

/// The notes of `--terminate` and `--shutdown` about a stop that takes long.
@Suite(.timeLimit(.minutes(2))) struct StopProgressTests {
    @Test func saysAfterFiveSecondsAndThenEveryTen() async throws {
        let waits = OSAllocatedUnfairLock(initialState: [Duration]())
        let (notes, sink) = AsyncStream.makeStream(of: String.self)
        let result = try await StopProgress.reporting(
            StopProgress.stopping("Ubuntu-24.04"),
            sleep: { duration in
                let count = waits.withLock {
                    $0.append(duration)
                    return $0.count
                }
                // The fourth wait lasts until the stop has ended and cancels it.
                if count > 3 { try await Task.sleep(for: .seconds(1 << 30)) }
            }, write: { sink.yield($0) },
            while: {
                var seen: [String] = []
                for await note in notes {
                    seen.append(note)
                    if seen.count == 3 { break }
                }
                return seen
            })
        #expect(
            result == [
                "Waiting for Ubuntu-24.04 to shut down. After 100 seconds it is stopped by force.\n",
                "Still waiting after 15 seconds.\n", "Still waiting after 25 seconds.\n",
            ])
        #expect(waits.withLock { $0.prefix(3) } == [.seconds(5), .seconds(10), .seconds(10)])
    }

    /// A stop without `--force` may be refused, and its note says so.
    @Test func saysThatABusyGuestIsNotStopped() {
        #expect(
            StopProgress.stopping("each distribution", "if none is busy")
                == "Waiting for each distribution to shut down, if none is busy. After 100 "
                + "seconds it is stopped by force.")
    }

    @Test func passesAnErrorOn() async {
        await #expect(throws: MawError.noDistributionInstalled) {
            try await StopProgress.reporting(
                "x", write: { _ in }, while: { throw MawError.noDistributionInstalled })
        }
    }
}
