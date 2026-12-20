import Foundation
import MawClient

extension StopProgress {
    /// Runs `work`, and says on standard error that it waits once it takes long.
    static func reporting<Result: Sendable>(
        _ note: String, while work: () async throws -> Result
    ) async throws -> Result {
        try await reporting(note, write: writeToStandardError, while: work)
    }

    static let writeToStandardError: @Sendable (String) -> Void = {
        FileHandle.standardError.write(Data($0.utf8))
    }
}
