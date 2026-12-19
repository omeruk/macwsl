import Foundation
import Testing

@testable import MawProtocol

@Suite struct MessageTests {
    static let everyMessage: [ControlMessage] = [
        .exec(ExecRequest(argv: ["ls", "/"])),
        .exec(
            ExecRequest(
                program: .loginShell, user: "ayse", locale: "tr_TR.UTF-8",
                environment: ["TERM": "xterm-256color"], workingDirectory: "/tmp",
                terminal: TerminalSize(rows: 24, columns: 80))),
        .exec(ExecRequest(program: .shellCommand("uname -a | wc -c"), user: "root")),
        .exec(
            ExecRequest(
                program: .loginShell, workingDirectory: "/mnt/mac/My Projects",
                fallsBackToHome: true)),
        .info,
        .shutdown,
        .dialBack(DialBackNonce(bytes: Array(repeating: 0xA5, count: 32))!),
        .stdinEOF,
        .signal(.int),
        .resize(TerminalSize(rows: 50, columns: 132)),
        .foregroundQuery(id: 7),
        .foregroundQuery(id: UInt32.max),
        .started(pid: 42),
        .started(pid: 43, workingDirectoryFallback: .shareNotMounted),
        .started(pid: 44, workingDirectoryFallback: .permissionDenied),
        .exited(.exited(code: 3)),
        .exited(.signaled(signal: 9)),
        .agentInfo(
            AgentInfo(
                agentVersion: "0.1.0", protocolVersion: 1, kernelRelease: "6.18.2-maw",
                uptimeMilliseconds: 1_234, macShareMounted: true)),
        .agentInfo(
            AgentInfo(
                agentVersion: "0.1.0", protocolVersion: 6, kernelRelease: "6.18.57-maw",
                uptimeMilliseconds: 0, macShareMounted: false,
                featuresOff: [.automount, .interop, .rosetta, .browser], swapActive: true)),
        .setClock(nanoseconds: 1_800_000_000_123_456_789),
        .setClock(nanoseconds: .min),
        .clockSet(ClockAdjustment(offsetNanoseconds: -30_600_000, adjusted: true)),
        .stopReadiness,
        .stopReady(obstacle: nil),
        .stopReady(obstacle: .packageLock(path: .database)),
        .stopReady(obstacle: .unattendedUpgrade),
        .stopReady(obstacle: .inhibitor(who: "a \u{1B}[2J b", why: "")),
        .packageAudit,
        .packagesAudited(nil),
        .packagesAudited(PackageAudit(packages: [])),
        .packagesAudited(PackageAudit(packages: (1...40).map { "package-\($0):arm64" })),
        .shutdownAcknowledged,
        .dialedBack,
        .sample,
        .sampled(
            GuestSample(
                memoryTotalBytes: 2_093_694_976, memoryAvailableBytes: 1_984_000_000,
                ipv4Address: "192.168.64.3", defaultUser: "ayse")),
        .sampled(
            GuestSample(
                memoryTotalBytes: UInt64.max, memoryAvailableBytes: UInt64.max, ipv4Address: nil,
                defaultUser: "root")),
        .sampled(
            GuestSample(
                memoryTotalBytes: 0, memoryAvailableBytes: 0, ipv4Address: "0.0.0.0",
                defaultUser: "")),
        .foregroundProgram(id: 7, program: nil),
        .foregroundProgram(id: 7, program: ForegroundProcess(processGroup: 812, name: "sleep")),
        .foregroundProgram(id: 8, program: ForegroundProcess(processGroup: 812, name: nil)),
        .foregroundProgram(
            id: 9, program: ForegroundProcess(processGroup: 1, name: "a (b) c\u{1B}")),
        .forwarding,
        .dns,
        .connect(
            ForwardingConnect(
                id: 7, port: 8000, family: .ipv4,
                nonce: DialBackNonce(bytes: Array(repeating: 0x5A, count: 32))!)),
        .connect(
            ForwardingConnect(
                id: UInt32.max, port: 65535, family: .ipv6,
                nonce: DialBackNonce(bytes: Array(repeating: 0, count: 32))!)),
        .listeners([]),
        .listeners([
            GuestListener(port: 1, address: .anyIPv4),
            GuestListener(port: 8000, address: .anyIPv6),
            GuestListener(port: 8000, address: .loopbackIPv4),
            GuestListener(port: 65535, address: .loopbackIPv6),
        ]),
        .connectFailed(id: 3, reason: "connect: Connection refused"),
        .error(AgentError(.dialBackFailed, "no source port below 1024 is free")),
        .error(AgentError(.sampleFailed, "/proc/meminfo has no MemAvailable")),
        .error(AgentError(.readinessFailed, "busctl: no answer within 400 ms")),
        .error(AgentError(.auditFailed, "dpkg: exited with status 2")),
        .error(AgentError(.versionMismatch, "mismatch", hostVersion: 1, guestVersion: 2)),
        .error(AgentError(.commandNotFound, "nope: not found")),
        .error(AgentError(.userNotFound, "there is no user named 'bob'", user: "bob")),
    ]

    @Test(arguments: everyMessage)
    func roundTrips(_ message: ControlMessage) throws {
        #expect(try ControlMessage(json: message.encodedJSON()) == message)
        #expect(try Frame.control(message).controlMessage() == message)
    }

    @Test(arguments: [
        ControlMessage.macStarted(id: 4), .macStopped(id: 4), .macExited(id: 4, exit: .code(1)),
    ])
    func roundTripsAProgramsState(_ message: ControlMessage) throws {
        #expect(try Frame.control(message).controlMessage() == message)
    }

    @Test func coversEveryMessageName() {
        let names = Set(Self.everyMessage.map(\.name))
        #expect(
            names == [
                "exec", "info", "shutdown", "stdinEOF", "signal", "resize", "started", "exited",
                "agentInfo", "shutdownAcknowledged", "error", "dialBack", "dialedBack",
                "foregroundQuery", "foregroundProgram", "sample", "sampled", "forwarding",
                "dns", "connect", "listeners", "connectFailed", "setClock", "clockSet",
                "stopReadiness", "stopReady", "packageAudit", "packagesAudited",
            ])
    }

    @Test func roundTripsEverySignal() throws {
        for signal in Signal.allCases {
            #expect(
                try ControlMessage(json: ControlMessage.signal(signal).encodedJSON())
                    == .signal(signal))
            #expect(Signal(linuxNumber: signal.linuxNumber) == signal)
            #expect(Signal(localNumber: signal.localNumber) == signal)
        }
    }

    @Test func usesTheDocumentedJSONShapes() {
        func json(_ message: ControlMessage) -> String {
            String(decoding: message.encodedJSON(), as: UTF8.self)
        }
        #expect(json(.info) == #"{"info":{}}"#)
        #expect(json(.signal(.int)) == #"{"signal":{"name":"INT"}}"#)
        #expect(
            json(.resize(TerminalSize(rows: 24, columns: 80)))
                == #"{"resize":{"columns":80,"rows":24}}"#)
        #expect(json(.started(pid: 7)) == #"{"started":{"pid":7}}"#)
        #expect(
            json(.started(pid: 7, workingDirectoryFallback: .notFound))
                == #"{"started":{"pid":7,"workingDirectoryFallback":"notFound"}}"#)
        let nonce = DialBackNonce(bytes: Array(0..<32))!
        #expect(
            json(.dialBack(nonce))
                == #"{"dialBack":{"nonce":"000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"}}"#
        )
        #expect(json(.dialedBack) == #"{"dialedBack":{}}"#)
        #expect(json(.forwarding) == #"{"forwarding":{}}"#)
        #expect(
            json(.connect(ForwardingConnect(id: 7, port: 8000, family: .ipv6, nonce: nonce)))
                == #"{"connect":{"family":"ipv6","id":7,"nonce":"000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f","port":8000}}"#
        )
        #expect(
            json(.listeners([GuestListener(port: 8000, address: .loopbackIPv4)]))
                == #"{"listeners":{"listeners":[{"address":"loopbackIPv4","port":8000}]}}"#)
        #expect(
            json(.connectFailed(id: 7, reason: "refused"))
                == #"{"connectFailed":{"id":7,"reason":"refused"}}"#)
        #expect(json(.sample) == #"{"sample":{}}"#)
        #expect(
            json(
                .sampled(
                    GuestSample(
                        memoryTotalBytes: 2_093_694_976, memoryAvailableBytes: 1_984_000_000,
                        ipv4Address: "192.168.64.3", defaultUser: "ayse")))
                == #"{"sampled":{"defaultUser":"ayse","ipv4Address":"192.168.64.3","memoryAvailableBytes":1984000000,"memoryTotalBytes":2093694976}}"#
        )
        #expect(
            json(
                .sampled(
                    GuestSample(
                        memoryTotalBytes: 2, memoryAvailableBytes: 1, ipv4Address: nil,
                        defaultUser: "root"))
            )
                == #"{"sampled":{"defaultUser":"root","memoryAvailableBytes":1,"memoryTotalBytes":2}}"#
        )
        #expect(json(.setClock(nanoseconds: 5)) == #"{"setClock":{"nanoseconds":5}}"#)
        #expect(
            json(.clockSet(ClockAdjustment(offsetNanoseconds: 7, adjusted: false)))
                == #"{"clockSet":{"adjusted":false,"offsetNanoseconds":7}}"#)
        #expect(json(.stopReadiness) == #"{"stopReadiness":{}}"#)
        #expect(json(.stopReady(obstacle: nil)) == #"{"stopReady":{}}"#)
        #expect(
            json(.stopReady(obstacle: .packageLock(path: .frontend)))
                == #"{"stopReady":{"obstacle":{"packageLock":{"path":"/var/lib/dpkg/lock-frontend"}}}}"#
        )
        #expect(
            json(.stopReady(obstacle: .unattendedUpgrade))
                == #"{"stopReady":{"obstacle":{"unattendedUpgrade":{}}}}"#)
        #expect(
            json(.stopReady(obstacle: .inhibitor(who: "backup", why: "Writing")))
                == #"{"stopReady":{"obstacle":{"inhibitor":{"who":"backup","why":"Writing"}}}}"#)
        #expect(json(.packageAudit) == #"{"packageAudit":{}}"#)
        #expect(json(.packagesAudited(nil)) == #"{"packagesAudited":{}}"#)
        #expect(
            json(.packagesAudited(PackageAudit(packages: ["b", "a"])))
                == #"{"packagesAudited":{"audit":{"count":2,"packages":["a","b"]}}}"#)
        #expect(json(.foregroundQuery(id: 7)) == #"{"foregroundQuery":{"id":7}}"#)
        #expect(json(.foregroundProgram(id: 7, program: nil)) == #"{"foregroundProgram":{"id":7}}"#)
        #expect(
            json(
                .foregroundProgram(
                    id: 7, program: ForegroundProcess(processGroup: 812, name: "sleep")))
                == #"{"foregroundProgram":{"id":7,"name":"sleep","processGroup":812}}"#)
        #expect(
            json(
                .foregroundProgram(id: 7, program: ForegroundProcess(processGroup: 812, name: nil)))
                == #"{"foregroundProgram":{"id":7,"processGroup":812}}"#)
        #expect(json(.exited(.exited(code: 3))) == #"{"exited":{"code":3}}"#)
        #expect(json(.exited(.signaled(signal: 2))) == #"{"exited":{"signal":2}}"#)
        #expect(
            json(.exec(ExecRequest(argv: ["true"])))
                == #"{"exec":{"environment":{},"program":{"argv":["true"]}}}"#)
        #expect(
            json(.exec(ExecRequest(program: .loginShell, user: "ayse", locale: "tr_TR.UTF-8")))
                == #"{"exec":{"environment":{},"locale":"tr_TR.UTF-8","program":{"loginShell":{}},"user":"ayse"}}"#
        )
        #expect(
            json(.exec(ExecRequest(program: .shellCommand("ls -l"))))
                == #"{"exec":{"environment":{},"program":{"shellCommand":"ls -l"}}}"#)
    }

    @Test func refusesMalformedForwardingMessages() {
        let nonce = String(repeating: "ab", count: 32)
        for text in [
            // Port 0, a short nonce, an unknown family.
            #"{"connect":{"family":"ipv4","id":1,"nonce":"\#(nonce)","port":0}}"#,
            #"{"connect":{"family":"ipv4","id":1,"nonce":"abcd","port":80}}"#,
            #"{"connect":{"family":"unix","id":1,"nonce":"\#(nonce)","port":80}}"#,
            #"{"connect":{"family":"ipv4","id":1,"nonce":"\#(nonce)","port":65536}}"#,
            // Port 0, a duplicate, an unknown address.
            #"{"listeners":{"listeners":[{"address":"anyIPv4","port":0}]}}"#,
            #"{"listeners":{"listeners":[{"address":"anyIPv4","port":1},{"address":"anyIPv4","port":1}]}}"#,
            #"{"listeners":{"listeners":[{"address":"bridge","port":1}]}}"#,
            #"{"connectFailed":{"id":1,"reason":"\#(String(repeating: "x", count: 257))"}}"#,
        ] {
            #expect(throws: FrameError.self) { try ControlMessage(json: Array(text.utf8)) }
        }
    }

    @Test func boundsTheListenersOfOneMessage() throws {
        let most = (1...UInt16(AgentProtocol.maximumListeners)).map {
            GuestListener(port: $0, address: .anyIPv4)
        }
        #expect(
            try ControlMessage(json: ControlMessage.listeners(most).encodedJSON())
                == .listeners(most))
        let tooMany = most + [GuestListener(port: 2000, address: .anyIPv6)]
        #expect(throws: FrameError.self) {
            try ControlMessage(json: ControlMessage.listeners(tooMany).encodedJSON())
        }
    }

    @Test func fillsInExecDefaults() throws {
        let message = try ControlMessage(
            json: Array(#"{"exec":{"program":{"argv":["true"]}}}"#.utf8))
        #expect(message == .exec(ExecRequest(argv: ["true"])))
        guard case .exec(let request) = message else { return }
        #expect(request.user == nil && request.locale == nil && request.workingDirectory == nil)
    }

    /// Version 5 adds `sample`, `sampled`, and `sampleFailed`; version 6 adds `agentInfo`'s
    /// `macShareMounted`; version 7 adds `exec`'s `fallsBackToHome` and `started`'s
    /// `workingDirectoryFallback`; version 8 adds the forwarding channel; version 9 adds the
    /// DNS channel: `dns`, `dnsQuery`, and `dnsAnswer`; version 10 carries forwarded
    /// connections as framed byte streams: `streamData` and `streamEnd`.
    @Test func speaksVersion10() {
        #expect(ProtocolVersion.current >= 10)
    }

    /// Version 11 adds the interop channel: `interop`, the `mac…` messages, and vsock port
    /// 19802 (docs/decisions/0025-mac-commands.md). Version 12 adds the clipboard and open
    /// requests (docs/decisions/0026-clipboard-and-open.md). Version 13 adds `setClock`, what
    /// `/etc/maw.conf` turned off, and the sample's default user
    /// (docs/decisions/0030-guest-settings-and-lifecycle.md). Version 14 adds `stopReadiness`
    /// and `packageAudit` (docs/decisions/0031-stopping-a-busy-guest.md). Version 15 changes no
    /// message: the guest's `mac` and `pbpaste` report output that did not reach Linux in full
    /// (docs/decisions/0025-mac-commands.md, "Correction of 2026-12-19").
    @Test func speaksVersion15() {
        #expect(ProtocolVersion.current == 15)
        #expect(AgentProtocol.interopStreamPort == 0x4D5A)
    }

    /// What comes from the guest about a stop is checked: only dpkg's locks can be named, an
    /// audit names packages only, and its count covers them.
    @Test(arguments: [
        #"{"stopReady":{"obstacle":{"packageLock":{"path":"/etc/passwd"}}}}"#,
        #"{"stopReady":{"obstacle":{"unknown":{}}}}"#,
        #"{"stopReady":{"obstacle":{}}}"#,
        #"{"stopReady":{"obstacle":{"inhibitor":{"who":"x"}}}}"#,
        #"{"packagesAudited":{"audit":{"count":1,"packages":["a b"]}}}"#,
        #"{"packagesAudited":{"audit":{"count":1,"packages":["\u001b[2J"]}}}"#,
        #"{"packagesAudited":{"audit":{"count":1,"packages":["a","b"]}}}"#,
        #"{"packagesAudited":{"audit":{"count":1,"packages":[]}}}"#,
        #"{"packagesAudited":{"audit":{"count":-1,"packages":[]}}}"#,
        #"{"packagesAudited":{"audit":{"count":17,"packages":["a","b","c","d","e","f","g","h","i","j","k","l","m","n","o","p","q"]}}}"#,
    ])
    func refusesAMalformedStopAnswer(_ json: String) {
        #expect(throws: FrameError.self) { try ControlMessage(json: Array(json.utf8)) }
    }

    /// An inhibitor's texts are any program's own: their control characters do not reach a
    /// terminal or the log, and they are cut short.
    @Test func makesAnInhibitorsTextsSafeToShow() {
        let obstacle = StopObstacle.inhibitor(
            who: "a\u{1B}[2J\nb", why: String(repeating: "x", count: 5_000))
        #expect(obstacle.description.contains(#""a?[2J?b" asks not to be stopped: "xxx"#))
        #expect(obstacle.description.utf8.count < 200)
    }

    @Test func countsThePackagesThatItDoesNotName() {
        let audit = PackageAudit(packages: (1...40).map { "p\(100 + $0)" } + ["p101", "a b", ""])
        #expect(audit.count == 40)
        #expect(audit.packages.count == PackageAudit.maximumNames)
        #expect(audit.packages.first == "p101")
    }

    @Test func writesTheFallbackOnlyWhenItIsAllowed() throws {
        func json(_ message: ControlMessage) -> String {
            String(decoding: message.encodedJSON(), as: UTF8.self)
        }
        #expect(
            json(
                .exec(
                    ExecRequest(
                        program: .argv(["pwd"]), workingDirectory: "/mnt/mac", fallsBackToHome: true
                    )))
                == #"{"exec":{"environment":{},"fallsBackToHome":true,"program":{"argv":["pwd"]},"workingDirectory":"/mnt/mac"}}"#
        )
        let message = try ControlMessage(
            json: Array(#"{"exec":{"program":{"argv":["pwd"]},"workingDirectory":"~/src"}}"#.utf8))
        guard case .exec(let request) = message else { return }
        #expect(!request.fallsBackToHome)
        #expect(request.workingDirectory == "~/src")
    }

    /// An `agentInfo` without `macShareMounted` comes from an agent of another version, and is
    /// a protocol violation.
    @Test func requiresWhetherTheShareIsMounted() throws {
        let complete =
            #"{"agentInfo":{"agentVersion":"1","featuresOff":["interop"],"#
            + #""kernelRelease":"6.18.57-maw","macShareMounted":true,"protocolVersion":6,"#
            + #""swapActive":false,"uptimeMilliseconds":5}}"#
        guard case .agentInfo(let info) = try ControlMessage(json: Array(complete.utf8)) else {
            Issue.record("not agentInfo")
            return
        }
        #expect(info.macShareMounted && info.featuresOff == [.interop])
        let without = complete.replacingOccurrences(of: #""macShareMounted":true,"#, with: "")
        #expect(throws: (any Error).self) {
            try ControlMessage(json: Array(without.utf8))
        }
    }

    /// A `sampled` reply comes from the guest; the host accepts it only within its limits.
    @Test(arguments: [
        // An agent reply without MemAvailable, and one without MemTotal.
        #"{"sampled":{"defaultUser":"a","memoryTotalBytes":2}}"#,
        #"{"sampled":{"defaultUser":"a","memoryAvailableBytes":1}}"#,
        #"{"sampled":{"memoryAvailableBytes":1,"memoryTotalBytes":2}}"#,
        #"{"sampled":{"defaultUser":"a","memoryAvailableBytes":3,"memoryTotalBytes":2}}"#,
        #"{"sampled":{"defaultUser":"a","memoryAvailableBytes":-1,"memoryTotalBytes":2}}"#,
        #"{"sampled":{"defaultUser":"a","memoryAvailableBytes":"1","memoryTotalBytes":2}}"#,
        #"{"sampled":{"defaultUser":"a","memoryAvailableBytes":1,"memoryTotalBytes":18446744073709551616}}"#,
        #"{"sampled":5}"#,
    ])
    func rejectsAnInvalidSample(_ text: String) {
        #expect {
            try ControlMessage(json: Array(text.utf8))
        } throws: { error in
            guard case .malformedControl = error as? FrameError else { return false }
            return true
        }
    }

    @Test(arguments: [
        "", "1.2.3", "1.2.3.4.5", "256.0.0.1", "1.2.3.-4", "1..3.4", "01234.1.1.1", " 1.2.3.4",
        "1.2.3.4\n", "::1", "fe80::1", "1.2.3.4/24", "a.b.c.d", "١.2.3.4", "1.2.3.4\u{1B}[31m",
    ])
    func rejectsAnAddressThatIsNotIPv4(_ address: String) {
        #expect(!GuestSample.isIPv4Address(address))
        let text =
            #"{"sampled":{"defaultUser":"a","ipv4Address":"\#(address)","memoryAvailableBytes":1,"memoryTotalBytes":2}}"#
        #expect(throws: FrameError.self) {
            try ControlMessage(json: Array(text.utf8))
        }
    }

    @Test(arguments: ["0.0.0.0", "192.168.64.3", "255.255.255.255", "10.0.2.15"])
    func acceptsAnIPv4Address(_ address: String) {
        #expect(GuestSample.isIPv4Address(address))
    }

    @Test func computesMemoryInUse() {
        let sample = GuestSample(
            memoryTotalBytes: 2_093_694_976, memoryAvailableBytes: 1_984_000_000, ipv4Address: nil,
            defaultUser: "root")
        #expect(sample.memoryUsedBytes == 109_694_976)
    }

    @Test(arguments: [
        "",
        "null",
        "[]",
        "{}",
        #"{"info":{},"shutdown":{}}"#,
        #"{"launch":{}}"#,
        #"{"exec":{}}"#,
        #"{"exec":{"argv":["ls"]}}"#,
        #"{"exec":{"program":{}}}"#,
        #"{"exec":{"program":{"argv":"ls"}}}"#,
        #"{"exec":{"program":{"argv":["ls"],"loginShell":{}}}}"#,
        #"{"exec":{"program":{"run":["ls"]}}}"#,
        #"{"signal":{"name":"NOPE"}}"#,
        #"{"exited":{}}"#,
        #"{"exited":{"code":1,"signal":2}}"#,
        #"{"resize":{"rows":-1,"columns":80}}"#,
        #"{"started":{"pid":"x"}}"#,
        #"{"dialBack":{}}"#,
        #"{"dialBack":{"nonce":""}}"#,
        #"{"dialBack":{"nonce":"00"}}"#,
        // 31 bytes, 33 bytes, uppercase, and a character that is not a digit.
        #"{"dialBack":{"nonce":"000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e"}}"#,
        #"{"dialBack":{"nonce":"000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"}}"#,
        #"{"dialBack":{"nonce":"000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F"}}"#,
        #"{"dialBack":{"nonce":"000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1g"}}"#,
        #"{"dialBack":{"nonce":5}}"#,
        #"{"foregroundQuery":{}}"#,
        #"{"foregroundQuery":{"id":-1}}"#,
        #"{"foregroundQuery":{"id":4294967296}}"#,
        #"{"foregroundProgram":{}}"#,
        #"{"foregroundProgram":{"name":"sleep"}}"#,
        #"{"foregroundProgram":{"id":7,"name":"sleep"}}"#,
        #"{"foregroundProgram":{"id":7,"processGroup":"812"}}"#,
        #"{"foregroundProgram":{"id":7,"processGroup":812,"name":5}}"#,
        "{\"info\":",
    ])
    func rejectsMalformedJSON(_ text: String) {
        #expect {
            try ControlMessage(json: Array(text.utf8))
        } throws: { error in
            guard case .malformedControl = error as? FrameError else { return false }
            return true
        }
    }

    @Test func computesShellExitStatuses() {
        #expect(ExitStatus.exited(code: 0).shellStatus == 0)
        #expect(ExitStatus.exited(code: 3).shellStatus == 3)
        #expect(ExitStatus.signaled(signal: Signal.int.linuxNumber).shellStatus == 130)
        #expect(ExitStatus.signaled(signal: Signal.kill.linuxNumber).shellStatus == 137)
        #expect(ExitStatus.signaled(signal: 2).description == "ended by SIGINT")
    }

    // MARK: Dial-back nonces

    @Test func readsAndWritesNoncesInHexadecimal() throws {
        let nonce = DialBackNonce.random()
        #expect(DialBackNonce(hexadecimal: nonce.hexadecimal) == nonce)
        #expect(nonce.hexadecimal.count == 64)
        #expect(DialBackNonce(bytes: Array(repeating: 0, count: 31)) == nil)
        #expect(DialBackNonce(bytes: Array(repeating: 0, count: 33)) == nil)
    }

    @Test func drawsADifferentNonceEachTime() {
        let nonces = Set((0..<1_000).map { _ in DialBackNonce.random() })
        #expect(nonces.count == 1_000)
    }

    /// The comparison looks at every byte: a difference in the first or the last byte alone
    /// is found.
    @Test func comparesEveryByte() throws {
        let bytes = (0..<32).map { UInt8($0 * 7) }
        let nonce = try #require(DialBackNonce(bytes: bytes))
        #expect(nonce == DialBackNonce(bytes: bytes))
        for index in [0, 15, 31] {
            var other = bytes
            other[index] ^= 0x01
            #expect(nonce != DialBackNonce(bytes: other))
        }
    }

    /// The comparison reads every byte of both nonces even when the first bytes differ, so that
    /// its duration does not depend on where the first difference is.
    @Test(arguments: [0, 1, 31])
    func readsEveryByteWhateverTheFirstDifference(differingAt index: Int) {
        let bytes = (0..<32).map { UInt8($0) }
        var other = bytes
        other[index] ^= 0xFF
        let left = CountingBytes(bytes)
        let right = CountingBytes(other)
        #expect(!DialBackNonce.constantTimeEqual(left, right))
        #expect(left.reads.value == 32)
        #expect(right.reads.value == 32)
    }

    @Test func findsByteSequencesOfDifferentLengthsUnequal() {
        #expect(!DialBackNonce.constantTimeEqual([1, 2, 3], [1, 2]))
        #expect(DialBackNonce.constantTimeEqual([1, 2, 3], [1, 2, 3]))
    }

    @Test func neverPrintsANonce() {
        let nonce = DialBackNonce.random()
        #expect("\(nonce)" == "<nonce>")
        #expect(!"\(ControlMessage.dialBack(nonce))".contains(nonce.hexadecimal))
    }
}

/// Bytes that count how often they are read.
private struct CountingBytes: RandomAccessCollection {
    final class Counter: @unchecked Sendable {
        var value = 0
    }

    let bytes: [UInt8]
    let reads = Counter()

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var startIndex: Int { bytes.startIndex }
    var endIndex: Int { bytes.endIndex }

    subscript(position: Int) -> UInt8 {
        reads.value += 1
        return bytes[position]
    }
}
