import Foundation
import MawXPC

/// Says on standard error that a stop, or a start that waits for one, takes long: the first time
/// after 5 seconds, and then every 10. What is quicker prints nothing, as before. `maw`, and
/// `mawd install` and `mawd uninstall` while the running daemon stops its distributions, use it.
public enum StopProgress {
    /// The first note about the stop of `what`.
    public static func stopping(_ what: String) -> String {
        "Waiting for \(what) to shut down. After \(limit) seconds it is stopped by force."
    }

    /// The first note about a session that has not opened.
    public static let opening =
        "Waiting for the distribution. If it was shutting down, that can take \(limit) seconds."

    private static let limit = StopLimits.distribution.components.seconds

    /// Runs `work`, and writes `note` and then the time once it takes long.
    public static func reporting<Result: Sendable>(
        _ note: String,
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        write: @escaping @Sendable (String) -> Void = {
            FileHandle.standardError.write(Data($0.utf8))
        },
        while work: () async throws -> Result
    ) async throws -> Result {
        let notes = Task {
            do {
                try await sleep(.seconds(5))
                write("\(note)\n")
                for seconds in stride(from: 15, to: 600, by: 10) {
                    try await sleep(.seconds(10))
                    write("Still waiting after \(seconds) seconds.\n")
                }
            } catch {
                // The work has ended.
            }
        }
        defer { notes.cancel() }
        return try await work()
    }
}
