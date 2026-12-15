import Foundation
import MawXPC

/// Says on standard error that a stop takes long: the first time after 5 seconds, and then
/// every 10. A stop that is quicker prints nothing, as before.
enum StopProgress {
    /// Runs `stop`, reporting on it as the stop of `what`.
    static func reporting<Result: Sendable>(
        _ what: String,
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        write: @escaping @Sendable (String) -> Void = {
            FileHandle.standardError.write(Data($0.utf8))
        },
        while stop: () async throws -> Result
    ) async throws -> Result {
        let notes = Task {
            do {
                try await sleep(.seconds(5))
                write(
                    "Waiting for \(what) to shut down. After \(StopLimits.distribution.components.seconds) "
                        + "seconds it is stopped by force.\n")
                for seconds in stride(from: 15, to: 600, by: 10) {
                    try await sleep(.seconds(10))
                    write("Still waiting after \(seconds) seconds.\n")
                }
            } catch {
                // The stop has ended.
            }
        }
        defer { notes.cancel() }
        return try await stop()
    }
}
