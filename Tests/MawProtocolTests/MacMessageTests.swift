import Testing

@testable import MawProtocol

/// The interop channel's messages (docs/protocol.md, "Interop"), with the clipboard and open
/// requests of docs/decisions/0026-clipboard-and-open.md.
@Suite struct MacMessageTests {
    static let nonce = DialBackNonce(bytes: Array(repeating: 0x2A, count: 32))!

    static let everyMessage: [ControlMessage] = [
        .macStart(
            MacStart(
                id: 3, caller: .defaultUser, user: 1000, program: .named("sw_vers"),
                arguments: ["sw_vers", "-productVersion"], environment: ["A": "b"],
                workingDirectory: "/mnt/mac/Projects",
                terminal: MacTerminal(rows: 24, columns: 80, type: "xterm", standardError: true))),
        .macStart(
            MacStart(
                program: .shared("/mnt/mac/bin/true"), arguments: ["true"],
                workingDirectory: "/", sharedOutput: true)),
        .macStart(
            MacStart(
                id: 4, caller: .root, user: 0, program: .clipboard(.copy), arguments: ["pbcopy"],
                workingDirectory: "/root")),
        .macStart(
            MacStart(program: .clipboard(.paste), arguments: ["pbpaste"], workingDirectory: "/")),
        .macStart(
            MacStart(
                program: .open("https://example.com/ğ?q=1"), arguments: ["xdg-open"],
                workingDirectory: "/tmp")),
        .macStart(
            MacStart(
                program: .open("/mnt/mac/Documents/a b.txt"), arguments: ["xdg-open"],
                workingDirectory: "/tmp")),
        .macAccepted(id: 1, nonces: []),
        .macAccepted(id: 1, nonces: [nonce]),
        .macAccepted(id: 1, nonces: [nonce, nonce, nonce]),
        .macRefused(id: 2, refusal: .clipboardConcealed, reason: nil),
        .macRefused(id: 2, refusal: .openTypeRefused, reason: OpenRefusedKind.bundle.rawValue),
        .macStreams(count: 0),
        .macStreams(count: 3),
        .macStarted(id: 4),
        .macStopped(id: 4),
        .macExited(id: 4, exit: .code(0)),
        .macExited(id: 4, exit: .signal(.int)),
        .macSignal(id: 4, signal: .term),
        .macResize(id: 4, size: TerminalSize(rows: 40, columns: 120)),
        .macEnd(id: 4),
    ]

    @Test(arguments: everyMessage)
    func roundTrips(_ message: ControlMessage) throws {
        #expect(try ControlMessage(json: message.encodedJSON()) == message)
        #expect(try Frame.control(message).controlMessage() == message)
    }

    @Test(arguments: MacRefusal.allCases)
    func roundTripsEveryRefusal(_ refusal: MacRefusal) throws {
        let message = ControlMessage.macRefused(id: 9, refusal: refusal, reason: "r")
        #expect(try ControlMessage(json: message.encodedJSON()) == message)
    }

    @Test func usesTheDocumentedShapesForTheBuiltInRequests() {
        func json(_ program: MacProgram, _ name: String) -> String {
            String(
                decoding: ControlMessage.macStart(
                    MacStart(program: program, arguments: [name], workingDirectory: "/")
                ).encodedJSON(), as: UTF8.self)
        }
        #expect(
            json(.clipboard(.copy), "pbcopy")
                == #"{"macStart":{"arguments":["pbcopy"],"environment":{},"id":0,"program":{"clipboard":"copy"},"workingDirectory":"/"}}"#
        )
        #expect(
            json(.clipboard(.paste), "pbpaste")
                == #"{"macStart":{"arguments":["pbpaste"],"environment":{},"id":0,"program":{"clipboard":"paste"},"workingDirectory":"/"}}"#
        )
        #expect(
            json(.open("mailto:a@b.c"), "xdg-open")
                == #"{"macStart":{"arguments":["xdg-open"],"environment":{},"id":0,"program":{"open":"mailto:a@b.c"},"workingDirectory":"/"}}"#
        )
    }

    @Test func givesEachBuiltInRequestItsStreams() {
        func streams(_ program: MacProgram) -> [MacStream] {
            MacStart(program: program, arguments: ["x"], workingDirectory: "/").streams
        }
        #expect(streams(.clipboard(.copy)) == [.input])
        #expect(streams(.clipboard(.paste)) == [.output])
        #expect(streams(.open("https://example.com")) == [])
        #expect(streams(.named("true")) == [.input, .output, .error])
        #expect(MacProgram.clipboard(.copy).isBuiltIn && MacProgram.open("x").isBuiltIn)
        #expect(!MacProgram.named("x").isBuiltIn && !MacProgram.shared("/mnt/mac/x").isBuiltIn)
    }

    @Test(arguments: [
        // Two programs, or none.
        #"{"macStart":{"arguments":["x"],"environment":{},"id":0,"program":{"clipboard":"copy","open":"x"},"workingDirectory":"/"}}"#,
        #"{"macStart":{"arguments":["x"],"environment":{},"id":0,"program":{"named":"x","open":"x"},"workingDirectory":"/"}}"#,
        #"{"macStart":{"arguments":["x"],"environment":{},"id":0,"program":{},"workingDirectory":"/"}}"#,
        // An unknown operation, and an empty target.
        #"{"macStart":{"arguments":["x"],"environment":{},"id":0,"program":{"clipboard":"cut"},"workingDirectory":"/"}}"#,
        #"{"macStart":{"arguments":["x"],"environment":{},"id":0,"program":{"open":""},"workingDirectory":"/"}}"#,
        // A built-in request with a terminal or a shared output.
        #"{"macStart":{"arguments":["x"],"environment":{},"id":0,"program":{"clipboard":"paste"},"terminal":{"columns":80,"rows":24,"standardError":true},"workingDirectory":"/"}}"#,
        #"{"macStart":{"arguments":["x"],"environment":{},"id":0,"program":{"open":"x"},"sharedOutput":true,"workingDirectory":"/"}}"#,
        // Too many nonces or streams.
        #"{"macAccepted":{"id":1,"nonces":["2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a","2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a","2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a","2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a"]}}"#,
        #"{"macStreams":{"count":4}}"#,
        // An unknown refusal code.
        #"{"macRefused":{"id":1,"refusal":"clipboardStolen"}}"#,
    ])
    func refusesMalformedMessages(_ text: String) {
        #expect(throws: FrameError.self) { try ControlMessage(json: Array(text.utf8)) }
    }

    /// Each kind of a refused file travels as `openTypeRefused`'s reason.
    @Test(arguments: OpenRefusedKind.allCases)
    func carriesEveryRefusedKind(_ kind: OpenRefusedKind) throws {
        let message = ControlMessage.macRefused(
            id: 1, refusal: .openTypeRefused, reason: kind.rawValue)
        #expect(try ControlMessage(json: message.encodedJSON()) == message)
        #expect(OpenRefusedKind(rawValue: kind.rawValue) == kind)
    }

    @Test func namesEveryRefusedKind() {
        #expect(
            OpenRefusedKind.allCases.map(\.rawValue) == [
                "executable", "bundle", "terminalFile", "installer", "diskImage", "locationFile",
                "profile", "shortcut", "walletPass", "certificate", "font", "calendar", "contact",
                "book", "special",
            ])
    }

    /// docs/decisions/0026-clipboard-and-open.md, decision 6.
    @Test func mapsEachRefusalToTheCommandsStatus() {
        let copy = MacProgram.clipboard(.copy)
        let paste = MacProgram.clipboard(.paste)
        let open = MacProgram.open("https://example.com")
        for refusal: MacRefusal in [
            .sessionLocked, .notOnConsole, .clipboardConcealed, .clipboardTooLarge,
            .clipboardNotUTF8, .clipboardUnavailable,
        ] {
            #expect(refusal.status(for: copy) == 1)
            #expect(refusal.status(for: paste) == 1)
        }
        #expect(MacRefusal.openNotFound.status(for: open) == 2)
        for refusal: MacRefusal in [
            .sessionLocked, .notOnConsole, .openSchemeRefused, .openTypeRefused,
            .openOutsideHome, .openFailed, .notShared,
        ] {
            #expect(refusal.status(for: open) == 4)
        }
        for refusal: MacRefusal in [
            .switchedOff, .userNotAllowed, .otherNamespace, .unreachable, .machineStopping,
            .tooManyPrograms, .tooManyStarts, .busy, .invalidRequest,
        ] {
            #expect(refusal.status(for: copy) == 126)
            #expect(refusal.status(for: paste) == 126)
            #expect(refusal.status(for: open) == 126)
            #expect(refusal.status(for: .named("x")) == 126)
        }
        #expect(MacRefusal.notFound.status(for: .named("x")) == 127)
    }
}
