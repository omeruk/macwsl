import CMawSystem
import Darwin
import Foundation
import MawCore
import MawVirtualization
import Testing
import os

@testable import MawDaemonKit
@testable import MawProtocol

/// The daemon's side of the clipboard and open requests
/// (docs/decisions/0026-clipboard-and-open.md), with a real `DialBackGate` and the test playing
/// the agent, and a clipboard, an opener, and a session of the test's own: nothing touches the
/// owner's clipboard or opens anything. In a suite named `Load` (decision record 0018): its
/// tests wait in blocking reads.
enum MacBuiltInTests {
    @Suite(.serialized, .timeLimit(.minutes(2))) struct Load {
        typealias FakeAgent = MacProgramHostTests.Load.FakeAgent

        final class FakeClipboard: MacClipboard, @unchecked Sendable {
            let lock = OSAllocatedUnfairLock()
            var copies: [[UInt8]] = []
            var pasted: ClipboardPaste = .text([])
            var copyRefusal: (MacRefusal, reason: String?)?
            /// The clipboard's reads, and the steps in which a test holds a call: while it waits
            /// for its turn, as for the main thread, and once the clipboard has it.
            var reads = 0
            var waiting: HeldStep?
            var copying: HeldStep?
            var pasting: HeldStep?

            func copy(
                _ bytes: [UInt8], unless refusal: @escaping @Sendable () -> MacRefusal?
            ) async -> (MacRefusal, reason: String?)? {
                if let step = lock.withLock({ waiting }) {
                    await runOnDedicatedThread { step.pass() }
                }
                if let refusal = refusal() { return (refusal, nil) }
                if let step = lock.withLock({ copying }) {
                    await runOnDedicatedThread { step.pass() }
                }
                return lock.withLock {
                    if let refusal = copyRefusal { return refusal }
                    if let refusal = ClipboardRules.copyRefusal(bytes) { return (refusal, nil) }
                    copies.append(bytes)
                    return nil
                }
            }

            /// While set, a paste waits until the test releases it.
            var heldPaste: AsyncStream<Void>?

            func paste(
                unless refusal: @escaping @Sendable () -> MacRefusal?
            ) async -> ClipboardPaste {
                if let step = lock.withLock({ waiting }) {
                    await runOnDedicatedThread { step.pass() }
                }
                if let refusal = refusal() { return .refused(refusal, reason: nil) }
                lock.withLock { reads += 1 }
                if let step = lock.withLock({ pasting }) {
                    await runOnDedicatedThread { step.pass() }
                }
                if let held = lock.withLock({ heldPaste }) {
                    for await _ in held { break }
                }
                return lock.withLock { pasted }
            }
        }

        final class FakeOpener: MacOpener, @unchecked Sendable {
            let lock = OSAllocatedUnfairLock()
            var opened: [OpenItem] = []
            var failure: String?
            /// While set, an open waits until the test releases it.
            var held: AsyncStream<Void>?
            var opening: HeldStep?

            func open(_ item: OpenItem) async -> String? {
                if let step = lock.withLock({ opening }) {
                    await runOnDedicatedThread { step.pass() }
                }
                if let held = lock.withLock({ held }) {
                    for await _ in held { break }
                }
                return lock.withLock {
                    opened.append(item)
                    return failure
                }
            }
        }

        final class Reader: SessionReader, @unchecked Sendable {
            let lock = OSAllocatedUnfairLock()
            var reading: SessionReading? = SessionReading(screenLocked: false, onConsole: true)
            func read() -> SessionReading? { lock.withLock { reading } }
            func set(_ value: SessionReading?) { lock.withLock { reading = value } }
        }

        /// Takes the work of each request in place of the step that starts it: the test
        /// carries it out, and so knows when it has ended.
        final class HeldWork: Sendable {
            typealias Work = @Sendable () async -> Void
            private let (works, continuation) = AsyncStream.makeStream(of: Work.self)

            var steps: MacProgramHost.BuiltInSteps {
                MacProgramHost.BuiltInSteps(start: { [continuation] in continuation.yield($0) })
            }

            /// The next request's work, once the host has taken the request.
            func next() async throws -> Work {
                for await work in works { return work }
                throw CancellationError()
            }

            /// Starts the next request's work; the task ends with it.
            func start() async throws -> Task<Void, Never> {
                let work = try await next()
                return Task { await work() }
            }
        }

        struct Fixture {
            let agent = FakeAgent()
            let clipboard = FakeClipboard()
            let opener = FakeOpener()
            let reader = Reader()
            let lines: LogLines
            let deadline: AsyncStream<Void>
            let fireDeadline: AsyncStream<Void>.Continuation
            let host: MacProgramHost

            /// `slowLog` makes each log line take 50 ms to arrive, as a busy machine can.
            init(
                home: String = NSHomeDirectory(), lines: LogLines = LogLines(),
                slowLog: Bool = false, share: MacShareScope? = nil,
                interop: MacProgramHostTests.Load.Switch = .init(),
                steps: MacProgramHost.BuiltInSteps = MacProgramHost.BuiltInSteps()
            ) {
                self.lines = lines
                (deadline, fireDeadline) = AsyncStream.makeStream(of: Void.self)
                let deadline = deadline
                let services = MacServices(
                    clipboard: clipboard, opener: opener,
                    session: MacSession(reader: reader, log: lines.log),
                    openDeadline: {
                        for await _ in deadline { return }
                    })
                host = MacProgramHost(
                    .distribution(try! DistroName("Test")),
                    environment: MacProgramHost.Environment(
                        openChannel: agent.openChannel, gate: agent.gate, home: home,
                        daemonEnvironment: ["HOME": home], isEnabled: { interop.isOn },
                        programGuard: MacProgramGuardLink(
                            launch: MacProgramGuardTests.inProcessGuard),
                        endGrace: .milliseconds(500), services: services, share: share),
                    log: slowLog ? lines.slowLog : lines.log, steps: steps)
            }

            /// Switches interop off: every request in progress is gone at once.
            func switchOff() async {
                await host.switchedOff()
                #expect(await host.programCount == 0)
            }

            /// The request's refusal arrived and was logged, once.
            func expectSwitchedOff(_ kind: String) throws {
                #expect(
                    try agent.next() == .macRefused(id: 1, refusal: .switchedOff, reason: nil))
                #expect(lines.count(containing: ": \(kind) uid 1000 ran ") == 1)
                #expect(lines.count(containing: "switchedOff") == 1)
            }
        }

        static func request(_ program: MacProgram, id: UInt32 = 1) -> ControlMessage {
            .macStart(
                MacStart(
                    id: id, caller: .defaultUser, user: 1000, program: program,
                    arguments: ["x"], workingDirectory: "/tmp"))
        }

        /// Sends `bytes` as `streamData` frames, then the end unless `ends` is false.
        static func send(_ bytes: [UInt8], to descriptor: OwnedDescriptor, ends: Bool = true) throws
        {
            var offset = 0
            while offset < bytes.count {
                let chunk = bytes[offset..<min(offset + AgentProtocol.streamChunkSize, bytes.count)]
                try writeAll(
                    Frame.header(type: .streamData, payloadSize: chunk.count) + chunk,
                    to: descriptor.rawValue)
                offset += chunk.count
            }
            if ends { try writeAll(FramedStream.endFrame, to: descriptor.rawValue) }
        }

        /// A host without the services, as in a test daemon without its test options, refuses
        /// every clipboard and open request and touches nothing.
        @Test func refusesEveryRequestWithoutServices() async throws {
            let agent = FakeAgent()
            let host = MacProgramHostTests.Load.host(agent)
            await host.start()
            defer { Task { await host.stop() } }
            try agent.send(Self.request(.clipboard(.paste), id: 1))
            #expect(
                try agent.next()
                    == .macRefused(
                        id: 1, refusal: .clipboardUnavailable,
                        reason: "this daemon does not use the Mac's clipboard"))
            try agent.send(Self.request(.open("https://example.com"), id: 2))
            #expect(
                try agent.next()
                    == .macRefused(
                        id: 2, refusal: .openFailed, reason: "this daemon opens nothing on the Mac")
            )
        }

        @Test func copiesTheGuestsTextUnchanged() async throws {
            let fixture = Fixture()
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            #expect(nonces.count == 1)
            let stream = try #require(try fixture.agent.dial(nonces).first)
            let text = Array("ğüşıöç\r\nmaw-check\u{0}\u{FEFF}".utf8)
            // `drain` sends the guest's end after the text.
            try Self.send(text, to: stream, ends: false)
            // Nothing comes back: the direction to the guest ends at once.
            #expect(try MacProgramHostTests.Load.drain(stream).isEmpty)
            #expect(try fixture.agent.next() == .macExited(id: 1, exit: .code(0)))
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies } == [text])
        }

        @Test func pastesTheClipboardsText() async throws {
            let fixture = Fixture()
            let text = Array("ğüşıöç\n".utf8)
            fixture.clipboard.lock.withLock { fixture.clipboard.pasted = .text(text) }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.paste)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            #expect(try MacProgramHostTests.Load.drain(stream) == text)
            #expect(try fixture.agent.next() == .macExited(id: 1, exit: .code(0)))
        }

        /// 16 MiB pass, unchanged.
        @Test func pastesTheLargestText() async throws {
            let fixture = Fixture()
            let text = [UInt8](repeating: UInt8(ascii: "m"), count: ClipboardText.maximumSize)
            fixture.clipboard.lock.withLock { fixture.clipboard.pasted = .text(text) }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.paste)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            #expect(try MacProgramHostTests.Load.drain(stream) == text)
            #expect(try fixture.agent.next() == .macExited(id: 1, exit: .code(0)))
        }

        @Test func refusesAConcealedItemBeforeAnyStream() async throws {
            let fixture = Fixture()
            fixture.clipboard.lock.withLock {
                fixture.clipboard.pasted = .refused(.clipboardConcealed, reason: nil)
            }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.paste)))
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .clipboardConcealed, reason: nil))
            #expect(await fixture.host.programCount == 0)
        }

        /// Nothing is cut: one byte beyond 16 MiB refuses the whole text, and the clipboard is
        /// unchanged.
        @Test func refusesACopyBeyond16MiB() async throws {
            let fixture = Fixture()
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            let text = [UInt8](repeating: UInt8(ascii: "a"), count: ClipboardText.maximumSize + 1)
            // The daemon resets the stream once it has more than it takes.
            _ = startDetachedThread { try? Self.send(text, to: stream) }
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .clipboardTooLarge, reason: nil))
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
        }

        @Test func refusesACopyThatIsNotUTF8() async throws {
            let fixture = Fixture()
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            try Self.send([0x6D, 0x61, 0x77, 0xFF, 0xFE, 0x21], to: stream, ends: false)
            _ = try MacProgramHostTests.Load.drain(stream)
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .clipboardNotUTF8, reason: nil))
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
        }

        /// A stream that ends without its end, as when the client is killed, changes nothing.
        @Test func leavesTheClipboardWhenTheStreamBreaks() async throws {
            let fixture = Fixture()
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            try Self.send(Array("half".utf8), to: stream, ends: false)
            stream.close()
            #expect(
                try fixture.agent.next() == .macRefused(id: 1, refusal: .unreachable, reason: nil))
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
        }

        /// The guest's end while the clipboard is read, before the stream's connection is
        /// awaited: the request is gone afterwards, and does not count against the limit.
        @Test func forgetsAPasteThatTheGuestEndedEarly() async throws {
            let fixture = Fixture()
            let (held, release) = AsyncStream.makeStream(of: Void.self)
            fixture.clipboard.lock.withLock {
                fixture.clipboard.pasted = .text(Array("x".utf8))
                fixture.clipboard.heldPaste = held
            }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.paste), id: 1))
            try fixture.agent.send(.macEnd(id: 1))
            // The end has been handled once a later request is answered.
            try fixture.agent.send(Self.request(.open("https://example.com"), id: 2))
            #expect(try fixture.agent.next() == .macAccepted(id: 2, nonces: []))
            #expect(try fixture.agent.next() == .macExited(id: 2, exit: .code(0)))
            release.yield()
            release.finish()
            // The paste resumes and ends; a third request is answered after it.
            let deadline = ContinuousClock.now + .seconds(20)
            while await fixture.host.programCount > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await fixture.host.programCount == 0)
            #expect(fixture.lines.count(containing: "clipboard: paste uid 1000") == 1)
        }

        /// The guest's end while the text arrives: no message follows, nothing is copied, and
        /// the request is gone.
        @Test func endsACopyWhenTheGuestEnds() async throws {
            let fixture = Fixture()
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            try Self.send(Array("partial".utf8), to: stream, ends: false)
            try fixture.agent.send(.macEnd(id: 1))
            // The next request is answered first: nothing about the first one came before it.
            try fixture.agent.send(Self.request(.open("https://example.com"), id: 2))
            #expect(try fixture.agent.next() == .macAccepted(id: 2, nonces: []))
            #expect(try fixture.agent.next() == .macExited(id: 2, exit: .code(0)))
            // The request ends once its stream, which the end reset, has wound down on its
            // own threads, after the answer above: the test waits for that state, within a
            // limit, rather than look at once.
            let deadline = ContinuousClock.now + .seconds(20)
            while await fixture.host.programCount > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await fixture.host.programCount == 0)
            #expect(fixture.lines.count(containing: "clipboard: copy uid 1000") == 1)
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
        }

        @Test(
            arguments: [
                (SessionReading(screenLocked: true, onConsole: true), MacRefusal.sessionLocked),
                (SessionReading(screenLocked: false, onConsole: false), .notOnConsole),
                (nil, .notOnConsole),
            ] as [(SessionReading?, MacRefusal)])
        func refusesEveryRequestWhileTheSessionIsAway(
            _ reading: SessionReading?, _ refusal: MacRefusal
        ) async throws {
            let fixture = Fixture()
            fixture.reader.set(reading)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            for (id, program) in [
                MacProgram.clipboard(.copy), .clipboard(.paste), .open("https://example.com"),
            ].enumerated() {
                try fixture.agent.send(Self.request(program, id: UInt32(id + 1)))
                #expect(
                    try fixture.agent.next()
                        == .macRefused(id: UInt32(id + 1), refusal: refusal, reason: nil))
            }
            #expect(fixture.opener.lock.withLock { fixture.opener.opened }.isEmpty)
        }

        /// Whether the distribution may use the Mac now is checked in the order of a request:
        /// with interop off, the answer does not say that the screen is locked too.
        @Test func macAccessRefusesWithInteropOff() async {
            let interop = MacProgramHostTests.Load.Switch()
            interop.on = false
            let fixture = Fixture(interop: interop)
            fixture.reader.set(SessionReading(screenLocked: true, onConsole: true))
            #expect(await fixture.host.access() == .refused(.switchedOff))
        }

        @Test(
            arguments: [
                (SessionReading(screenLocked: true, onConsole: true), MacRefusal.sessionLocked),
                (SessionReading(screenLocked: false, onConsole: false), .notOnConsole),
                (nil, .notOnConsole),
            ] as [(SessionReading?, MacRefusal)])
        func macAccessRefusesWhileTheScreenIsLocked(
            _ reading: SessionReading?, _ refusal: MacRefusal
        ) async {
            let fixture = Fixture()
            fixture.reader.set(reading)
            #expect(await fixture.host.access() == .refused(refusal))
        }

        /// The answer holds the share with which the machine started, for the app's own check of
        /// a path.
        @Test(arguments: [
            MacShareScope(home: "/Users/ayse"),
            MacShareScope(home: "/Users/ayse", folders: ["src", "Desktop"]),
            MacShareScope(home: nil),
        ])
        func macAccessGivesTheMachinesShare(_ share: MacShareScope) async {
            let fixture = Fixture(share: share)
            #expect(
                await fixture.host.access() == .allowed(home: share.home, folders: share.folders))
        }

        /// A machine that stops, and a daemon that reaches neither the clipboard nor the screen's
        /// lock, as a test daemon without its test options.
        @Test func macAccessRefusesAStoppedHostAndOneWithoutServices() async {
            let fixture = Fixture()
            await fixture.host.start()
            await fixture.host.stop()
            #expect(await fixture.host.access() == .refused(.machineStopping))
            let host = MacProgramHostTests.Load.host(FakeAgent())
            #expect(await host.access() == .refused(.unreachable))
        }

        /// The screen locked while the text was typed: refused at the end, unchanged.
        @Test func checksTheSessionAgainBeforeItCopies() async throws {
            let fixture = Fixture()
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            fixture.reader.set(SessionReading(screenLocked: true, onConsole: true))
            try Self.send(Array("typed".utf8), to: stream, ends: false)
            _ = try MacProgramHostTests.Load.drain(stream)
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .sessionLocked, reason: nil))
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
        }

        /// The machine stops, and lets go of the host, before a request's work has begun: the
        /// request is still logged.
        @Test func logsARequestThatEndsAfterItsMachineStopped() async throws {
            let work = HeldWork()
            let lines = LogLines()
            func stopAHost() async throws -> HeldWork.Work {
                let fixture = Fixture(lines: lines, steps: work.steps)
                await fixture.host.start()
                try fixture.agent.send(Self.request(.clipboard(.paste)))
                let paste = try await work.next()
                await fixture.host.stop()
                // The channel's task may hold the host a little longer, so it living on tells
                // nothing.
                #expect(await fixture.host.selfWhileBusy != nil)
                return paste
            }
            let paste = try await stopAHost()
            await paste()
            #expect(lines.count(containing: "clipboard: paste uid 1000 ran ") == 1)
        }

        // MARK: The switch

        /// A copy waits for its text when interop is switched off, whether the agent has dialed
        /// its stream or not: it is refused at once, and its stream ends.
        @Test(arguments: [false, true])
        func refusesACopyThatWaitsForItsTextWhenInteropIsSwitchedOff(isDialed: Bool) async throws {
            let work = HeldWork()
            let fixture = Fixture(steps: work.steps)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            let copy = try await work.start()
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = isDialed ? try fixture.agent.dial(nonces).first : nil
            if let stream { try Self.send(Array("typed".utf8), to: stream, ends: false) }
            await fixture.switchOff()
            try fixture.expectSwitchedOff("clipboard: copy")
            if let stream {
                #expect(Self.connectionEnds(stream))
                stream.close()
            }
            await copy.value
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
        }

        /// Whether the daemon ends `stream`'s connection, whatever it sent before.
        static func connectionEnds(_ stream: OwnedDescriptor) -> Bool {
            let deadline = ContinuousClock.now + MacProgramHostTests.Load.patience
            var buffer = [UInt8](repeating: 0, count: 4096)
            while ContinuousClock.now < deadline {
                var request = pollfd(fd: stream.rawValue, events: Int16(POLLIN), revents: 0)
                guard poll(&request, 1, 100) > 0 else { continue }
                if read(stream.rawValue, &buffer, buffer.count) <= 0 { return true }
            }
            return false
        }

        /// A copy's text has arrived in full when interop is switched off: nothing is written.
        @Test func copiesNothingAfterInteropIsSwitchedOff() async throws {
            let work = HeldWork()
            let read = HeldStep()
            defer { read.release() }
            var steps = work.steps
            let readText = steps.readText
            steps.readText = { descriptor in
                let text = readText(descriptor)
                read.pass()
                return text
            }
            let fixture = Fixture(steps: steps)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            let copy = try await work.start()
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            try Self.send(Array("typed".utf8), to: stream)
            await read.reached()
            await fixture.switchOff()
            read.release()
            await copy.value
            try fixture.expectSwitchedOff("clipboard: copy")
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
        }

        /// Interop is switched off before a paste's work has begun: the clipboard is not read.
        @Test func readsNoClipboardAfterInteropIsSwitchedOff() async throws {
            let work = HeldWork()
            let fixture = Fixture(steps: work.steps)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.paste)))
            let paste = try await work.next()
            await fixture.switchOff()
            await paste()
            try fixture.expectSwitchedOff("clipboard: paste")
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.reads } == 0)
        }

        /// Interop is switched off before the work of a request to open a file has begun: the
        /// file is not looked at.
        @Test func checksNoFileAfterInteropIsSwitchedOff() async throws {
            let work = HeldWork()
            let checks = OSAllocatedUnfairLock(initialState: 0)
            var steps = work.steps
            steps.checkFile = { _, _ in
                checks.withLock { $0 += 1 }
                return .failure(OpenRefusal(.openFailed))
            }
            let fixture = Fixture(steps: steps)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.open("/mnt/mac/note.txt")))
            let open = try await work.next()
            await fixture.switchOff()
            await open()
            try fixture.expectSwitchedOff("open: request")
            #expect(checks.withLock { $0 } == 0)
        }

        /// Interop is switched off while a request waits for the main thread, on which the
        /// clipboard is used: it is neither written nor read.
        @Test(arguments: [ClipboardOperation.copy, .paste])
        func leavesTheClipboardAloneWhenInteropIsSwitchedOffBeforeItsTurn(
            _ operation: ClipboardOperation
        ) async throws {
            let work = HeldWork()
            let waiting = HeldStep()
            defer { waiting.release() }
            let fixture = Fixture(steps: work.steps)
            fixture.clipboard.lock.withLock { fixture.clipboard.waiting = waiting }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(operation)))
            let request = try await work.start()
            var stream: OwnedDescriptor?
            if operation == .copy {
                guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                    Issue.record("expected macAccepted")
                    return
                }
                stream = try fixture.agent.dial(nonces).first
                try Self.send(Array("typed".utf8), to: try #require(stream))
            }
            await waiting.reached()
            await fixture.switchOff()
            waiting.release()
            await request.value
            try fixture.expectSwitchedOff("clipboard: \(operation.rawValue)")
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.reads } == 0)
            withExtendedLifetime(stream) {}
        }

        /// A number belongs to one program or request at a time. A second one that got it would
        /// take the first off the list, out of the reach of the switch and of the limit of 64.
        @Test(arguments: [MacProgram.named("/bin/cat"), .clipboard(.copy)])
        func refusesANumberThatIsInUse(_ first: MacProgram) async throws {
            let work = HeldWork()
            let fixture = Fixture(steps: work.steps)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(first))
            // A request waits for its held work, and a program for its streams.
            if !first.isBuiltIn {
                guard case .macAccepted(1, _) = try fixture.agent.next() else {
                    Issue.record("expected macAccepted")
                    return
                }
            }
            for second in [MacProgram.named("/usr/bin/true"), .clipboard(.paste)] {
                try fixture.agent.send(Self.request(second))
                try #require(
                    try fixture.agent.next()
                        == .macRefused(id: 1, refusal: .invalidRequest, reason: nil))
            }
            #expect(await fixture.host.programCount == 1)
            await fixture.switchOff()
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .switchedOff, reason: nil))
        }

        /// Another agent may use a number again once its request was refused. The first one's
        /// work, which ends only then, must not take the second one off the list, where the next
        /// switch-off finds it: its text would reach the clipboard after all.
        @Test func refusesACopyThatHasTheNumberOfAnEarlierRequest() async throws {
            let work = HeldWork()
            let waiting = HeldStep()
            defer { waiting.release() }
            let fixture = Fixture(steps: work.steps)
            fixture.clipboard.lock.withLock { fixture.clipboard.waiting = waiting }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.paste)))
            let paste = try await work.start()
            await waiting.reached()
            await fixture.switchOff()
            try fixture.expectSwitchedOff("clipboard: paste")
            // Interop is on again: the host reads the switch for every request.
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            let copy = try await work.start()
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            waiting.release()
            await paste.value
            let listed = await fixture.host.programCount
            try #require(listed == 1)
            await fixture.switchOff()
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .switchedOff, reason: nil))
            #expect(Self.connectionEnds(stream))
            await copy.value
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
        }

        /// The screen is locked while a request waits for the main thread: the clipboard is
        /// neither written nor read behind it.
        @Test(arguments: [ClipboardOperation.copy, .paste])
        func leavesTheClipboardAloneWhenTheScreenIsLockedBeforeItsTurn(
            _ operation: ClipboardOperation
        ) async throws {
            let work = HeldWork()
            let waiting = HeldStep()
            defer { waiting.release() }
            let fixture = Fixture(steps: work.steps)
            fixture.clipboard.lock.withLock { fixture.clipboard.waiting = waiting }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(operation)))
            let request = try await work.start()
            var stream: OwnedDescriptor?
            if operation == .copy {
                guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                    Issue.record("expected macAccepted")
                    return
                }
                stream = try fixture.agent.dial(nonces).first
                try Self.send(Array("typed".utf8), to: try #require(stream))
            }
            await waiting.reached()
            fixture.reader.set(SessionReading(screenLocked: true, onConsole: true))
            waiting.release()
            // A paste that still read the clipboard would wait for its stream.
            let answer = try fixture.agent.next()
            #expect(answer == .macRefused(id: 1, refusal: .sessionLocked, reason: nil))
            if case .macAccepted(_, let nonces) = answer { _ = try fixture.agent.dial(nonces) }
            await request.value
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.copies }.isEmpty)
            #expect(fixture.clipboard.lock.withLock { fixture.clipboard.reads } == 0)
            withExtendedLifetime(stream) {}
        }

        /// The screen is locked while the file of a request is checked: nothing is opened.
        @Test func opensNothingWhenTheScreenIsLockedDuringTheCheck() async throws {
            let work = HeldWork()
            let checking = HeldStep()
            defer { checking.release() }
            var steps = work.steps
            steps.checkFile = { _, path in
                checking.pass()
                return .success(.file(path, isDirectory: false))
            }
            let fixture = Fixture(steps: steps)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.open("/mnt/mac/notes.txt")))
            let request = try await work.start()
            await checking.reached()
            fixture.reader.set(SessionReading(screenLocked: true, onConsole: true))
            checking.release()
            await request.value
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .sessionLocked, reason: nil))
            #expect(fixture.opener.lock.withLock { fixture.opener.opened }.isEmpty)
        }

        /// Interop is switched off while a paste reads the clipboard: its text is not offered.
        @Test func offersNoTextAfterInteropIsSwitchedOff() async throws {
            let work = HeldWork()
            let pasting = HeldStep()
            defer { pasting.release() }
            let fixture = Fixture(steps: work.steps)
            fixture.clipboard.lock.withLock {
                fixture.clipboard.pasted = .text(Array("secret".utf8))
                fixture.clipboard.pasting = pasting
            }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.paste)))
            let paste = try await work.start()
            await pasting.reached()
            await fixture.switchOff()
            pasting.release()
            await paste.value
            try fixture.expectSwitchedOff("clipboard: paste")
            // The work has ended: the next message is about the next request.
            try fixture.agent.send(Self.request(.open("ftp://example.com"), id: 2))
            await (try await work.start()).value
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 2, refusal: .openSchemeRefused, reason: nil))
        }

        /// Interop is switched off while a paste's text, more than the stream's sockets hold,
        /// waits for its reader: the rest never comes.
        @Test func sendsNoMoreTextAfterInteropIsSwitchedOff() async throws {
            let work = HeldWork()
            let fixture = Fixture(steps: work.steps)
            let text = [UInt8](repeating: UInt8(ascii: "m"), count: ClipboardText.maximumSize)
            fixture.clipboard.lock.withLock { fixture.clipboard.pasted = .text(text) }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.paste)))
            let paste = try await work.start()
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            // Some of the text has arrived.
            var request = pollfd(fd: stream.rawValue, events: Int16(POLLIN), revents: 0)
            try #require(poll(&request, 1, 20_000) == 1)
            await fixture.switchOff()
            let output = try MacProgramHostTests.Load.readOutput(stream) { _ in false }
            #expect(output.ended && output.bytes.count < text.count)
            try fixture.expectSwitchedOff("clipboard: paste")
            stream.close()
            await paste.value
        }

        /// Interop is switched off while a file is checked: it is not opened.
        @Test func opensNothingAfterInteropIsSwitchedOff() async throws {
            let home = FileManager.default.temporaryDirectory.appending(
                path: "maw-builtin-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            try Data("x".utf8).write(to: home.appending(path: "note.txt"))
            let work = HeldWork()
            let check = HeldStep()
            defer { check.release() }
            var steps = work.steps
            let checkFile = steps.checkFile
            steps.checkFile = { fileCheck, path in
                let result = checkFile(fileCheck, path)
                check.pass()
                return result
            }
            let fixture = Fixture(home: home.path, steps: steps)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.open("/mnt/mac/note.txt")))
            let open = try await work.start()
            await check.reached()
            await fixture.switchOff()
            check.release()
            await open.value
            try fixture.expectSwitchedOff("open: file")
            #expect(fixture.opener.lock.withLock { fixture.opener.opened }.isEmpty)
        }

        /// A copy that the clipboard has already, and an item that Launch Services has already,
        /// report their own outcome.
        @Test func reportsTheOutcomeOfWhatWasHandedOverBeforeTheSwitchOff() async throws {
            let copying = HeldStep()
            let opening = HeldStep()
            defer {
                copying.release()
                opening.release()
            }
            let fixture = Fixture()
            fixture.clipboard.lock.withLock { fixture.clipboard.copying = copying }
            fixture.opener.lock.withLock { fixture.opener.opening = opening }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.clipboard(.copy)))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let stream = try #require(try fixture.agent.dial(nonces).first)
            try Self.send(Array("typed".utf8), to: stream)
            try fixture.agent.send(Self.request(.open("https://example.com"), id: 2))
            await copying.reached()
            await opening.reached()
            await fixture.host.switchedOff()
            copying.release()
            #expect(try fixture.agent.next() == .macExited(id: 1, exit: .code(0)))
            opening.release()
            #expect(try fixture.agent.next() == .macAccepted(id: 2, nonces: []))
            #expect(try fixture.agent.next() == .macExited(id: 2, exit: .code(0)))
            #expect(
                fixture.clipboard.lock.withLock { fixture.clipboard.copies }
                    == [Array("typed".utf8)])
            #expect(fixture.opener.lock.withLock { fixture.opener.opened.count } == 1)
        }

        // MARK: Opening

        @Test func opensAURL() async throws {
            let fixture = Fixture()
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.open("https://example.com/ğ")))
            #expect(try fixture.agent.next() == .macAccepted(id: 1, nonces: []))
            #expect(try fixture.agent.next() == .macExited(id: 1, exit: .code(0)))
            #expect(
                fixture.opener.lock.withLock { fixture.opener.opened }
                    == [.url("https://example.com/%C4%9F")])
        }

        @Test(arguments: ["ftp://example.com", "javascript:alert(1)", "https://"])
        func refusesAURLOfAnotherScheme(_ target: String) async throws {
            let fixture = Fixture()
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.open(target)))
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .openSchemeRefused, reason: nil))
            #expect(fixture.opener.lock.withLock { fixture.opener.opened }.isEmpty)
        }

        @Test func opensAFileUnderTheHomeDirectoryAndRefusesARefusedOne() async throws {
            let home = URL(fileURLWithPath: NSTemporaryDirectory()).appending(
                path: "maw-builtin-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            try Data("x".utf8).write(to: home.appending(path: "a b.txt"))
            try Data("x".utf8).write(to: home.appending(path: "run.command"))
            let fixture = Fixture(home: home.path)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.open("/mnt/mac/a b.txt")))
            #expect(try fixture.agent.next() == .macAccepted(id: 1, nonces: []))
            #expect(try fixture.agent.next() == .macExited(id: 1, exit: .code(0)))
            try fixture.agent.send(Self.request(.open("/mnt/mac/run.command"), id: 2))
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 2, refusal: .openTypeRefused, reason: "terminalFile"))
            guard
                case .file(let path, false)? = fixture.opener.lock.withLock({
                    fixture.opener.opened.first
                })
            else {
                Issue.record("expected one file")
                return
            }
            #expect(path.hasSuffix("/a b.txt"))
            #expect(fixture.opener.lock.withLock { fixture.opener.opened.count } == 1)
        }

        /// The test fires the deadline: no real time passes.
        @Test func reportsAnOpenThatDoesNotReturn() async throws {
            let fixture = Fixture()
            let (held, release) = AsyncStream.makeStream(of: Void.self)
            fixture.opener.lock.withLock { fixture.opener.held = held }
            await fixture.host.start()
            defer {
                release.finish()
                Task { await fixture.host.stop() }
            }
            try fixture.agent.send(Self.request(.open("https://example.com")))
            fixture.fireDeadline.yield()
            guard case .macRefused(1, .openFailed, let reason?) = try fixture.agent.next() else {
                Issue.record("expected openFailed")
                return
            }
            #expect(reason.contains("did not answer"))
        }

        @Test func reportsLaunchServicesFailure() async throws {
            let fixture = Fixture()
            fixture.opener.lock.withLock { fixture.opener.failure = "no application" }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.open("mailto:a@b.c")))
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 1, refusal: .openFailed, reason: "no application"))
        }

        /// Each request's line is in the log before its outcome reaches the agent, however
        /// slowly the log takes it, so that a reader of the log after the outcome finds it.
        @Test func logsARequestBeforeItReportsIt() async throws {
            let fixture = Fixture(slowLog: true)
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }
            try fixture.agent.send(Self.request(.open("https://example.com"), id: 1))
            #expect(try fixture.agent.next() == .macAccepted(id: 1, nonces: []))
            #expect(try fixture.agent.next() == .macExited(id: 1, exit: .code(0)))
            #expect(fixture.lines.count(containing: "open: url uid 1000") == 1)
            try fixture.agent.send(Self.request(.open("ftp://example.com"), id: 2))
            #expect(
                try fixture.agent.next()
                    == .macRefused(id: 2, refusal: .openSchemeRefused, reason: nil))
            #expect(fixture.lines.count(containing: "openSchemeRefused") == 1)
        }

        /// Decision 11: the log names each request's kind and outcome, and never its text,
        /// URL, scheme, or path.
        @Test func logsNoTextURLSchemeOrPath() async throws {
            let home = URL(fileURLWithPath: NSTemporaryDirectory()).appending(
                path: "maw-builtin-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            try Data("x".utf8).write(to: home.appending(path: "secret-name.txt"))
            let fixture = Fixture(home: home.path)
            fixture.clipboard.lock.withLock {
                fixture.clipboard.pasted = .text(Array("pasted-secret".utf8))
            }
            await fixture.host.start()
            defer { Task { await fixture.host.stop() } }

            try fixture.agent.send(Self.request(.clipboard(.copy), id: 1))
            guard case .macAccepted(1, let nonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let copy = try #require(try fixture.agent.dial(nonces).first)
            try Self.send(Array("copied-secret".utf8), to: copy, ends: false)
            _ = try MacProgramHostTests.Load.drain(copy)
            #expect(try fixture.agent.next() == .macExited(id: 1, exit: .code(0)))

            try fixture.agent.send(Self.request(.clipboard(.paste), id: 2))
            guard case .macAccepted(2, let pasteNonces) = try fixture.agent.next() else {
                Issue.record("expected macAccepted")
                return
            }
            let paste = try #require(try fixture.agent.dial(pasteNonces).first)
            _ = try MacProgramHostTests.Load.drain(paste)
            #expect(try fixture.agent.next() == .macExited(id: 2, exit: .code(0)))

            for (id, target) in [
                (3, "https://secret-host.example/secret-path"), (4, "secret-scheme://x"),
                (5, "/mnt/mac/secret-name.txt"),
            ] {
                try fixture.agent.send(Self.request(.open(target), id: UInt32(id)))
                _ = try fixture.agent.next()
                if id != 4 { _ = try fixture.agent.next() }
            }
            let log = fixture.lines.all.joined(separator: "\n")
            for secret in [
                "copied-secret", "pasted-secret", "secret-host", "secret-path", "secret-scheme",
                "https", "secret-name", home.path,
            ] {
                #expect(!log.contains(secret), "\(secret) in the log:\n\(log)")
            }
            for kind in [
                "clipboard: copy uid 1000", "clipboard: paste uid 1000", "open: url uid 1000",
                "open: file uid 1000", "openSchemeRefused",
            ] {
                #expect(log.contains(kind), "\(kind) not in the log:\n\(log)")
            }
        }
    }
}
