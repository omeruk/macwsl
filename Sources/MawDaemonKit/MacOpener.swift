#if os(macOS)
    import AppKit
    import Darwin
    import MawCore
    import MawProtocol
    import os

    /// Opens a checked item on the Mac (docs/decisions/0026-clipboard-and-open.md, decision 4).
    /// Tests give one of their own.
    public protocol MacOpener: Sendable {
        /// `nil` once opened, or Launch Services' reason.
        func open(_ item: OpenItem) async -> String?
    }

    /// Opens through `NSWorkspace`, whose call needs no main thread.
    public struct WorkspaceOpener: MacOpener {
        public init() {}

        public func open(_ item: OpenItem) async -> String? {
            let url: URL
            switch item {
            case .url(let text):
                guard let parsed = URL(string: text) else { return "the URL is not valid" }
                url = parsed
            case .file(let path, let isDirectory):
                url = URL(fileURLWithPath: path, isDirectory: isDirectory)
            }
            do {
                _ = try await NSWorkspace.shared.open(
                    url, configuration: NSWorkspace.OpenConfiguration())
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    /// The test daemon's opener (`mawd serve --opener-record <file>`): appends one line of JSON
    /// per item to the file, `{"kind":"url","value":…}` or `{"kind":"file","value":…}`, and
    /// opens nothing.
    public struct RecordingOpener: MacOpener {
        public let path: String
        private let lock = OSAllocatedUnfairLock()

        public init(path: String) {
            self.path = path
        }

        private struct Record: Encodable {
            var kind: String
            var value: String
        }

        public func open(_ item: OpenItem) async -> String? {
            let record: Record
            switch item {
            case .url(let text): record = Record(kind: "url", value: text)
            case .file(let path, _): record = Record(kind: "file", value: path)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(record) else { return "cannot record" }
            let line = Array(data) + [0x0A]
            return lock.withLock { () -> String? in
                let descriptor = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
                guard descriptor >= 0 else {
                    return "cannot record: \(String(cString: strerror(errno)))"
                }
                defer { Darwin.close(descriptor) }
                let written = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                return written == line.count ? nil : "cannot record"
            }
        }
    }
#endif
