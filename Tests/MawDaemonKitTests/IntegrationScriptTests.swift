import Darwin
import Foundation
import MawTestSupport
import Testing

/// The parts of `scripts/integration-test.sh` that copy the owner's files into the run's
/// temporary folder. The test takes the functions out of the script and runs them in a directory
/// of its own, never on the owner's `state.json` or images.
///
/// Every night, macOS deletes the files in that folder that are older than 3 days, also while a
/// run is under way, so a copy must not keep the dates of its original.
struct IntegrationScriptTests {
    /// Ten days before now, for every date of an original.
    static let old = Date(timeIntervalSinceNow: -10 * 86_400)

    @Test func savesAndRestoresStateWithACopyThatIsNotOld() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        // With a permission that the usual umask of 022 takes from a new file.
        let state = try folder.makeOldFile("state.json", "{\"defaultDistro\": \"A\"}", mode: 0o664)
        let started = Date()
        try await folder.run(
            """
            save_state_file
            cp -p "$state_saved" "$HOME/copy"
            echo changed > "$state_file"
            chmod 600 "$state_file"
            restore_state_file
            """)
        #expect(try folder.dates("copy").allSatisfy { $0 > started.addingTimeInterval(-1) })
        #expect(try String(contentsOf: state, encoding: .utf8) == "{\"defaultDistro\": \"A\"}")
        #expect(try folder.mode("state.json") == 0o664)
    }

    /// Without a file before the run, none is left after it.
    @Test func removesAStateThatDidNotExistBefore() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        try await folder.run(
            "save_state_file; echo new > \"$state_file\"; restore_state_file")
        #expect(!FileManager.default.fileExists(atPath: folder.url("state.json").path))
    }

    @Test func copiesTheImagesSoThatTheyAreNotOld() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        try folder.makeOldFile("owner/a.tar.gz", "image", mode: 0o644)
        try folder.makeOldFile("owner/a.partial", "part", mode: 0o644)
        let started = Date()
        try await folder.run("copy_images")
        let copies = try FileManager.default.contentsOfDirectory(
            atPath: folder.url("images").path)
        #expect(copies == ["a.tar.gz"])
        #expect(
            try folder.dates("images/a.tar.gz").allSatisfy {
                $0 > started.addingTimeInterval(-1)
            })
        #expect(
            try String(contentsOf: folder.url("images/a.tar.gz"), encoding: .utf8) == "image")
    }

    /// The test's directory, which stands for the owner's folders and for the run's.
    struct Folder {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appending(path: "maw-script-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: root.appending(path: "owner"), withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func url(_ path: String) -> URL { root.appending(path: path) }

        @discardableResult
        func makeOldFile(_ path: String, _ text: String, mode: Int) throws -> URL {
            let file = url(path)
            try text.write(to: file, atomically: false, encoding: .utf8)
            let time = timespec(tv_sec: Int(old.timeIntervalSince1970), tv_nsec: 0)
            // Access and modification; the older modification moves the creation back as well.
            try #require(utimensat(AT_FDCWD, file.path, [time, time], 0) == 0)
            try #require(chmod(file.path, mode_t(mode)) == 0)
            try #require(try dates(path).allSatisfy { $0 < Date(timeIntervalSinceNow: -864_000) })
            return file
        }

        private func status(_ path: String) throws -> stat {
            var status = stat()
            try #require(lstat(url(path).path, &status) == 0, "\(path)")
            return status
        }

        /// The dates that a cleaner can go by: creation, modification, and access.
        func dates(_ path: String) throws -> [Date] {
            let status = try status(path)
            return [status.st_birthtimespec, status.st_mtimespec, status.st_atimespec].map {
                Date(timeIntervalSince1970: Double($0.tv_sec))
            }
        }

        func mode(_ path: String) throws -> Int { Int(try status(path).st_mode & 0o7777) }

        /// Runs `commands` after the script's functions, with its variables set to this folder.
        func run(_ commands: String) async throws {
            let script = FetchGuestScriptTests.repositoryRoot
                .appending(path: "scripts/integration-test.sh")
            var functions = ""
            for name in [
                "copy_with_new_dates", "save_state_file", "restore_state_file", "copy_images",
            ] {
                let text = try String(contentsOf: script, encoding: .utf8)
                let start = try #require(text.range(of: "\n\(name)() {\n"), "\(name)")
                let end = try #require(
                    text.range(of: "\n}\n", range: start.upperBound..<text.endIndex))
                functions += text[start.lowerBound..<end.upperBound]
            }
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = [
                "-c",
                """
                set -eu
                umask 022
                state_file=$HOME/state.json state_saved=$HOME/state.json.before state_before=""
                owner_cache=$HOME/owner image_cache=$HOME/images
                \(functions)
                \(commands)
                """,
            ]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
            try process.run()
            let finished = await process.waitForExit(within: .seconds(30))
            if !finished { process.terminate() }
            try #require(finished && process.terminationStatus == 0)
        }
    }
}
