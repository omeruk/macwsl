import Foundation
import MawXPC

/// Says that a stop, or a start that waits for one, takes long: the first time after 5 seconds,
/// and then every 10. What is quicker says nothing, as before. `maw`, and `mawd install` and
/// `mawd uninstall` while the running daemon stops its distributions, write it to standard error.
public enum StopProgress {
    /// The first note about the stop of `what`. `unlessBusy`, for a stop without `--force`
    /// that is refused if a guest is busy, says so, such as "if it is not busy".
    public static func stopping(_ what: String, _ unlessBusy: String? = nil) -> String {
        "Waiting for \(what) to shut down\(unlessBusy.map { ", \($0)" } ?? ""). After \(limit) "
            + "seconds it is stopped by force."
    }

    /// The first note about a session that has not opened.
    public static let opening =
        "Waiting for the distribution. If it was shutting down, that can take \(limit) seconds."

    private static let limit = StopLimits.distribution.components.seconds

    /// Runs `work`, and gives `write` the note and then the time once it takes long. The notes
    /// are a child task, which the end of `work` cancels and awaits.
    public static func reporting<Result: Sendable>(
        _ note: String,
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        write: @escaping @Sendable (String) -> Void,
        while work: () async throws -> Result
    ) async throws -> Result {
        try await withThrowingTaskGroup(of: Void.self, returning: Result.self) { group in
            group.addTask {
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
            defer { group.cancelAll() }
            return try await work()
        }
    }
}
