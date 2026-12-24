import Darwin
import Foundation
import MawCore
import MawProtocol
import MawTerminalIO
import MawTestSupport
import Testing

@Suite struct TerminalTests {
    @Test func requiresATerminalOnStandardInput() throws {
        let pipe = Pipe()
        #expect(throws: MawError.notATerminal(option: "--shell", stream: "standard input")) {
            try Terminal.requireTerminals(
                for: "--shell", input: pipe.fileHandleForReading.fileDescriptor,
                output: pipe.fileHandleForWriting.fileDescriptor)
        }
    }

    @Test func requiresATerminalOnStandardOutput() throws {
        let (primary, secondary) = try openTerminalPair()
        defer {
            close(primary)
            close(secondary)
        }
        let pipe = Pipe()
        #expect(
            throws: MawError.notATerminal(option: "--interactive", stream: "standard output")
        ) {
            try Terminal.requireTerminals(
                for: "--interactive", input: secondary,
                output: pipe.fileHandleForWriting.fileDescriptor)
        }
        #expect(throws: Never.self) {
            try Terminal.requireTerminals(for: "--shell", input: secondary, output: secondary)
        }
    }

    @Test func readsTheWindowSize() throws {
        let (primary, secondary) = try openTerminalPair(rows: 33, columns: 101)
        defer {
            close(primary)
            close(secondary)
        }
        #expect(Terminal.windowSize(of: secondary) == TerminalSize(rows: 33, columns: 101))
        let pipe = Pipe()
        #expect(Terminal.windowSize(of: pipe.fileHandleForWriting.fileDescriptor) == nil)
    }
}
