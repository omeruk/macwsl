import AppKit
import Foundation
import MawXPC
import Testing

/// What the clipboard and open tests use (docs/decisions/0026-clipboard-and-open.md): the test
/// daemon registered with a pasteboard of the run's own name, a recording opener, and a session
/// file, all in the run's own places. Nothing here touches the owner's general pasteboard or
/// opens anything on the Mac.
extension MawIntegration {
    /// The word in every text, URL, and path that the tests send, which no log may contain;
    /// scripts/integration-test.sh checks the test daemon's log for it after the run.
    static let privateMarker = "maw-private-"

    /// Runs `body` with the test daemon registered with the test options and the session
    /// unlocked, and registers it again as scripts/integration-test.sh does afterwards, also
    /// when `body` throws. The test pasteboard is released at the end.
    func withClipboardAndOpener<T>(_ body: () async throws -> T) async throws -> T {
        try setSession("unlocked")
        try? FileManager.default.removeItem(at: openerRecord)
        try await registerDaemon([])
        defer {
            try? reinstallDaemon()
            Task { @MainActor [pasteboardName] in
                NSPasteboard(name: NSPasteboard.Name(pasteboardName)).releaseGlobally()
            }
        }
        return try await body()
    }

    /// The word that the test daemon reads as the owner's session; `nil` removes the file.
    func setSession(_ word: String?) throws {
        if let word {
            try Data(word.utf8).write(to: sessionStateFile, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: sessionStateFile)
        }
    }

    // MARK: The test pasteboard

    @MainActor var testPasteboard: NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name(pasteboardName))
    }

    /// The first item's `public.utf8-plain-text` bytes, or `nil` without them.
    func pasteboardBytes() async -> [UInt8]? {
        await MainActor.run { testPasteboard.data(forType: .string).map { Array($0) } }
    }

    /// Replaces the test pasteboard's content with `text`, marked with `markers` as a password
    /// manager marks its items.
    func setPasteboard(_ text: String, markers: [String] = []) async {
        await MainActor.run {
            let pasteboard = testPasteboard
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            for marker in markers {
                item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
            }
            pasteboard.writeObjects([item])
        }
    }

    func clearPasteboard() async {
        await MainActor.run { _ = testPasteboard.clearContents() }
    }

    // MARK: The terminal app's question

    /// The test daemon's answer to `macAccess` for the test distribution, through the probe.
    func macAccess() async throws -> MacAccess {
        let probe = try IntegrationProbe(maw: self, arguments: ["--mac-access", distribution])
        defer { probe.stop() }
        let line = try #require(await probe.result(1), "\(probe.transcript)")
        try #require(line.hasPrefix("access "), "\(probe.transcript)")
        return try JSONDecoder().decode(MacAccess.self, from: Data(line.dropFirst(7).utf8))
    }

    // MARK: The recording opener

    struct OpenRecord: Decodable, Equatable {
        var kind: String
        var value: String
    }

    /// What the test daemon was asked to open, in order.
    func openRecords() throws -> [OpenRecord] {
        guard
            let data = FileManager.default.contents(
                atPath: openerRecord.path(percentEncoded: false))
        else { return [] }
        return try data.split(separator: UInt8(ascii: "\n")).map {
            try JSONDecoder().decode(OpenRecord.self, from: Data($0))
        }
    }
}
