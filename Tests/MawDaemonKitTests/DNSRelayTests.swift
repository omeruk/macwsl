import CMawSystem
import Darwin
import MawCore
import MawProtocol
import Testing
import os

@testable import MawDaemonKit

/// The daemon's side of the DNS channel, with the test as the guest agent at the other end of
/// a socket pair and a resolver that answers from a table.
///
/// The tests' own waits do not depend on how long CI leaves the test process without running
/// it. `eventually` and `FakeAgent.answer()` give up after a number of short waits, not at a
/// deadline, so that a delay of the process uses up one wait, however long it is; the fake
/// agent's version exchange and the relay's answer deadline and count line, on the real clock,
/// are set to an hour, beyond any delay within a CI job. Before, both waits ended 10 seconds
/// after they began: when CI delayed the test past that, `waitForChannel` returned false
/// although the channel was open (CI 47640798794 and 47652063393, first attempts).
///
/// Three waits remain on the real clock: the suite's time limit; the relay's own limit of
/// 5 seconds for its side of the version exchange (`DNSRelay.channelOpenTimeout`), which
/// these tests cannot set, so that a delay of more than 5 seconds inside that exchange can
/// make the relay close the channel that the fake agent has just taken
/// (`docs/known-limitations.md`); and the limit of the fake agent's writes, which a socket
/// pair's buffer takes at once.
@Suite(.serialized, .timeLimit(.minutes(2))) struct DNSRelayTests {
    /// The limit of the fake agent's writes, which a socket pair's buffer always takes at once.
    static let patience = Duration.seconds(10)

    /// The limit of the fake agent's version exchange: an hour, twice CI's job limit.
    static let exchangeLimit = Duration.seconds(3_600)

    /// How many times `eventually` checks its condition, and `FakeAgent.answer()` waits for
    /// a frame, 5 ms apart: at least 10 seconds of the test's own running.
    static let checks = 2_000

    /// The agent's side: it accepts the channel and lets the test send queries on it.
    final class FakeAgent: @unchecked Sendable {
        let lock = ConditionLock()
        var channel: FrameConnection?
        var channelsOpened = 0

        var openChannel: @Sendable () async throws(MawError) -> OwnedDescriptor {
            { () throws(MawError) -> OwnedDescriptor in
                var fds: [Int32] = [-1, -1]
                guard maw_socketpair(&fds) == 0 else {
                    throw .guestAgentUnavailable(reason: "socketpair")
                }
                let agentSide = OwnedDescriptor(fds[1])
                _ = startDetachedThread { self.accept(agentSide) }
                return OwnedDescriptor(fds[0])
            }
        }

        /// Takes the relay's side of the version exchange within `exchangeLimit`, beyond any
        /// delay of the test: the relay either sends its version and request at once or
        /// closes the connection when its own exchange fails, which ends these waits sooner.
        private func accept(_ descriptor: OwnedDescriptor) {
            let deadline = ContinuousClock.now + DNSRelayTests.exchangeLimit
            guard let connection = try? FrameConnection(descriptor),
                (try? connection.exchangeVersions(until: deadline)) != nil,
                (try? connection.receiveControl(until: deadline, expecting: "")) == .dns
            else { return }
            lock.withLock {
                channel = connection
                channelsOpened += 1
            }
        }

        func waitForChannel() async -> Bool {
            await DNSRelayTests.eventually { self.lock.withLock { self.channel != nil } }
        }

        func send(_ frame: Frame) {
            lock.withLock {
                channel?.enqueue(frame)
                try? channel?.flush(until: .now + DNSRelayTests.patience)
            }
        }

        func query(_ query: DNSQuery, tag: UInt32) {
            send(.dns(.dnsQuery, tag: tag, message: query.encoded))
        }

        /// The next answer on the channel, waited for in up to `checks` waits of 5 ms: a delay
        /// of the test uses up one wait, and the wait after it still reads an answer that came
        /// meanwhile.
        func answer() -> (tag: UInt32, response: [UInt8])? {
            guard let channel = lock.withLock({ channel }) else { return nil }
            for _ in 0..<DNSRelayTests.checks {
                let frame: Frame
                do {
                    frame = try channel.receiveFrame(until: .now + .milliseconds(5))
                } catch .timedOut {
                    continue
                } catch {
                    return nil
                }
                guard frame.type == .dnsAnswer, let (tag, message) = try? frame.dnsMessage()
                else { return nil }
                return (tag, message)
            }
            return nil
        }

        func close() {
            lock.withLock {
                channel?.descriptor.close()
                channel = nil
            }
        }
    }

    /// Whether `condition` holds within `checks` checks, 5 ms apart. A number of checks, not a
    /// deadline: a delay of the test uses up one check, and the check after it still sees what
    /// happened meanwhile.
    static func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<checks {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    final class Lines: @unchecked Sendable {
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        var all: [String] { lines.withLock { $0 } }
    }

    static func relay(
        _ agent: FakeAgent, resolver: FakeResolver, lines: Lines = Lines(),
        _ configure: (inout DNSRelay.Environment) -> Void = { _ in }
    ) throws -> DNSRelay {
        // The answer deadline and the count line run on the real clock: an hour, twice CI's
        // job limit, keeps a delay of the test from passing either. A test that needs the
        // deadline passes its own, as must a test whose resolver never answers, since
        // `stop()` does not end an answer that is still waiting.
        var environment = DNSRelay.Environment(
            openChannel: agent.openChannel, resolver: resolver, reopenDelay: .milliseconds(20),
            reportInterval: .seconds(3_600),
            answerDeadline: { _ in try? await Task.sleep(for: .seconds(3_600)) })
        configure(&environment)
        return DNSRelay(
            machine: .distribution(try DistroName("Test")), environment: environment,
            log: DaemonLog(), console: { line in lines.lines.withLock { $0.append(line) } })
    }

    static func query(_ name: String, _ type: UInt16 = DNSRecordType.a, id: UInt16 = 9) -> DNSQuery
    {
        DNSQuery(id: id, name: DNSName(presentation: name)!, type: type, ednsPayloadSize: 1_232)
    }

    @Test func answersAQueryWithTheMacsRecords() async throws {
        let agent = FakeAgent()
        let resolver = FakeResolver()
        let record = DNSRecord(
            name: DNSName(presentation: "github.com")!, type: DNSRecordType.a, timeToLive: 60,
            data: [140, 82, 121, 3])
        resolver.set("github.com", DNSRecordType.a, DNSLookup(.found, records: [record]))
        let relay = try Self.relay(agent, resolver: resolver)
        await relay.start()
        #expect(await agent.waitForChannel())
        let query = Self.query("github.com")
        agent.query(query, tag: 41)
        let (tag, response) = try #require(agent.answer())
        #expect(tag == 41)
        #expect(response == DNSResponse.encode(query, code: .noError, answers: [record]))
        await relay.stop()
    }

    @Test func answersAMalformedQueryFORMERR() async throws {
        let agent = FakeAgent()
        let relay = try Self.relay(agent, resolver: FakeResolver())
        await relay.start()
        #expect(await agent.waitForChannel())
        var two = Self.query("x.example").encoded
        two[5] = 2
        agent.send(.dns(.dnsQuery, tag: 3, message: two))
        let (tag, response) = try #require(agent.answer())
        #expect(tag == 3)
        #expect(DNSResponse.code(of: response) == .formatError)
        await relay.stop()
    }

    /// The relay's clock, which stands still until the test moves it.
    final class RelayClock: Sendable {
        private let instant = OSAllocatedUnfairLock(initialState: ContinuousClock.now)

        var now: ContinuousClock.Instant { instant.withLock { $0 } }

        func advance(by duration: Duration) {
            instant.withLock { $0 += duration }
        }
    }

    @Test func refusesQueriesBeyondTheRate() async throws {
        let agent = FakeAgent()
        let resolver = FakeResolver()
        resolver.set("x.example", DNSRecordType.a, DNSLookup(.noSuchName))
        let clock = RelayClock()
        let relay = try Self.relay(agent, resolver: resolver) {
            $0.rate = 1
            $0.burst = 2
            $0.now = { clock.now }
        }
        await relay.start()
        #expect(await agent.waitForChannel())
        var codes: [DNSResponseCode?] = []
        func ask(_ tag: UInt32) {
            agent.query(Self.query("x.example"), tag: tag)
            codes.append(agent.answer().flatMap { DNSResponse.code(of: $0.response) })
        }
        // The burst, then one query beyond it.
        for tag: UInt32 in 1...3 { ask(tag) }
        // A second at the rate of one per second refills one query, and only one.
        clock.advance(by: .seconds(1))
        for tag: UInt32 in 4...5 { ask(tag) }
        #expect(codes == [.nameError, .nameError, .refused, .nameError, .refused])
        await relay.stop()
    }

    /// The answer deadline, which passes only when the test says so. It serves one query's
    /// wait: the waits share one stream, which a cancelled wait or `pass()` ends for all.
    final class Deadline: Sendable {
        private let waited = OSAllocatedUnfairLock(initialState: [Duration]())
        private let passes: AsyncStream<Void>
        private let continuation: AsyncStream<Void>.Continuation

        init() {
            (passes, continuation) = AsyncStream.makeStream(of: Void.self)
        }

        /// The timeouts waited for so far.
        var timeouts: [Duration] { waited.withLock { $0 } }

        /// Waits until `pass()`, or until the task is cancelled.
        func wait(_ timeout: Duration) async {
            waited.withLock { $0.append(timeout) }
            for await _ in passes { return }
        }

        func pass() {
            continuation.finish()
        }
    }

    @Test func refusesQueriesBeyondTheLimitInFlightAndAnswersSERVFAILAfterTheDeadline()
        async throws
    {
        let agent = FakeAgent()
        let deadline = Deadline()
        let relay = try Self.relay(agent, resolver: FakeResolver(hangs: true)) {
            $0.maximumInFlight = 1
            $0.answerTimeout = .milliseconds(300)
            $0.answerDeadline = { await deadline.wait($0) }
        }
        // Ends the wait even when an expectation below fails, so that no answer task outlives
        // the test.
        defer { deadline.pass() }
        await relay.start()
        #expect(await agent.waitForChannel())
        agent.query(Self.query("slow.example"), tag: 1)
        #expect(await Self.eventually { await relay.queriesInFlight == 1 })
        agent.query(Self.query("other.example"), tag: 2)
        let first = try #require(agent.answer())
        #expect(first.tag == 2)
        #expect(DNSResponse.code(of: first.response) == .refused)
        #expect(await Self.eventually { deadline.timeouts == [.milliseconds(300)] })
        deadline.pass()
        let second = try #require(agent.answer())
        #expect(second.tag == 1)
        #expect(DNSResponse.code(of: second.response) == .serverFailure)
        #expect(await Self.eventually { await relay.queriesInFlight == 0 })
        await relay.stop()
    }

    @Test func opensTheChannelAgainAfterItEnds() async throws {
        let agent = FakeAgent()
        let relay = try Self.relay(agent, resolver: FakeResolver())
        await relay.start()
        #expect(await agent.waitForChannel())
        agent.close()
        #expect(await Self.eventually { agent.lock.withLock { agent.channelsOpened == 2 } })
        await relay.stop()
    }

    @Test func closesTheChannelOnAFrameThatIsNotAQuery() async throws {
        let agent = FakeAgent()
        let relay = try Self.relay(agent, resolver: FakeResolver())
        await relay.start()
        #expect(await agent.waitForChannel())
        agent.send(.control(.info))
        #expect(await Self.eventually { agent.lock.withLock { agent.channelsOpened == 2 } })
        await relay.stop()
    }

    @Test func countsTheAnswersWithoutNames() async throws {
        let agent = FakeAgent()
        let resolver = FakeResolver()
        resolver.set(
            "a.example", DNSRecordType.a,
            DNSLookup(
                .found,
                records: [
                    DNSRecord(
                        name: DNSName(presentation: "a.example")!, type: DNSRecordType.a,
                        timeToLive: 1, data: [1, 2, 3, 4])
                ]))
        resolver.set("gone.example", DNSRecordType.a, DNSLookup(.noSuchName))
        let lines = Lines()
        let relay = try Self.relay(agent, resolver: resolver, lines: lines)
        await relay.start()
        #expect(await agent.waitForChannel())
        agent.query(Self.query("a.example"), tag: 1)
        _ = agent.answer()
        agent.query(Self.query("gone.example"), tag: 2)
        _ = agent.answer()
        agent.query(Self.query("a.example", 257), tag: 3)
        _ = agent.answer()
        await relay.stop()
        let line = try #require(lines.all.last)
        #expect(line.hasPrefix("dns: answered 3 queries in the last "))
        #expect(
            line.hasSuffix(
                "before the machine stopped: 1 with records, 0 NODATA, 1 NXDOMAIN, 0 SERVFAIL, "
                    + "1 refused, not supported, or malformed"))
        #expect(!line.contains("example"))
    }

    @Test func writesTheCountLineEveryInterval() {
        var counts = DNSRelay.Counts()
        #expect(counts.total == 0)
        counts.count(DNSResponse.encode(Self.query("x.example"), code: .noError))
        counts.count(DNSResponse.encode(Self.query("x.example"), code: .serverFailure))
        #expect(
            counts.line(seconds: 60, stopping: false)
                == "dns: answered 2 queries in 60 s: 0 with records, 1 NODATA, 0 NXDOMAIN, "
                + "1 SERVFAIL, 0 refused, not supported, or malformed")
    }
}
