import MawCore
import MawProtocol
import Testing

@testable import MawDaemonKit

@Suite struct InteropPolicyTests {
    func request(
        caller: MacCaller? = .defaultUser, arguments: [String] = ["/usr/bin/true"],
        variables: [String: String] = [:], terminalType: String? = nil
    ) -> InteropPolicy.Request {
        InteropPolicy.Request(
            caller: caller, arguments: arguments, variables: variables, terminalType: terminalType)
    }

    @Test func allowsRootAndTheDefaultUser() {
        var policy = InteropPolicy()
        for caller in [MacCaller.root, .defaultUser] {
            #expect(
                policy.decide(
                    request(caller: caller), interopEnabled: true, machineRunning: true, running: 0)
                    == nil)
        }
    }

    @Test func refusesASwitchedOffDistributionFirst() {
        var policy = InteropPolicy()
        #expect(
            policy.decide(request(), interopEnabled: false, machineRunning: true, running: 0)
                == .switchedOff)
        #expect(
            policy.decide(
                request(caller: nil), interopEnabled: false, machineRunning: false, running: 99)
                == .switchedOff)
    }

    @Test func refusesAStoppingMachineAndAnUnknownCaller() {
        var policy = InteropPolicy()
        #expect(
            policy.decide(request(), interopEnabled: true, machineRunning: false, running: 0)
                == .machineStopping)
        #expect(
            policy.decide(
                request(caller: nil), interopEnabled: true, machineRunning: true, running: 0)
                == .userNotAllowed)
    }

    @Test func refusesArgumentVectorsBeyondTheirLimits() {
        var policy = InteropPolicy()
        let limits = policy.limits
        let many = Array(repeating: "a", count: limits.maximumArguments + 1)
        #expect(
            policy.decide(
                request(arguments: many), interopEnabled: true, machineRunning: true, running: 0)
                == .argumentsTooLarge)
        let exactly = Array(repeating: "a", count: limits.maximumArguments)
        #expect(
            policy.decide(
                request(arguments: exactly), interopEnabled: true, machineRunning: true, running: 0)
                == nil)
        let large = [String(repeating: "x", count: limits.maximumArgumentBytes)]
        #expect(
            policy.decide(
                request(arguments: large), interopEnabled: true, machineRunning: true, running: 0)
                == .argumentsTooLarge)
        #expect(
            policy.decide(
                request(arguments: []), interopEnabled: true, machineRunning: true, running: 0)
                == .invalidRequest)
        #expect(
            policy.decide(
                request(arguments: ["a\u{0}b"]), interopEnabled: true, machineRunning: true,
                running: 0)
                == .invalidRequest)
    }

    @Test func refusesAnEnvironmentThatMawenvCouldNotHaveNamed() {
        var policy = InteropPolicy()
        #expect(
            policy.decide(
                request(variables: ["PATH": "/evil"]), interopEnabled: true, machineRunning: true,
                running: 0) == .invalidEnvironment)
        #expect(
            policy.decide(
                request(terminalType: "xterm\u{1b}"), interopEnabled: true, machineRunning: true,
                running: 0) == .invalidEnvironment)
        #expect(
            policy.decide(
                request(variables: ["FOO": "bar"], terminalType: "xterm-256color"),
                interopEnabled: true, machineRunning: true, running: 0) == nil)
    }

    @Test func refusesBeyondTheProgramsThatMayRun() {
        var policy = InteropPolicy()
        #expect(
            policy.decide(request(), interopEnabled: true, machineRunning: true, running: 64)
                == .tooManyPrograms)
        #expect(
            policy.decide(request(), interopEnabled: true, machineRunning: true, running: 63) == nil
        )
    }

    @Test func limitsTheRateOfStartsAndRefillsIt() {
        var policy = InteropPolicy()
        let start = ContinuousClock.now
        for _ in 0..<200 {
            #expect(
                policy.decide(
                    request(), interopEnabled: true, machineRunning: true, running: 0, now: start)
                    == nil)
        }
        #expect(
            policy.decide(
                request(), interopEnabled: true, machineRunning: true, running: 0, now: start)
                == .tooManyStarts)
        // 100 starts per second: 10 ms gives one more.
        let later = start + .milliseconds(10)
        #expect(
            policy.decide(
                request(), interopEnabled: true, machineRunning: true, running: 0, now: later)
                == nil)
        #expect(
            policy.decide(
                request(), interopEnabled: true, machineRunning: true, running: 0, now: later)
                == .tooManyStarts)
    }

    @Test func aRefusedRequestTakesNoStart() {
        var policy = InteropPolicy()
        let now = ContinuousClock.now
        for _ in 0..<500 {
            _ = policy.decide(
                request(), interopEnabled: false, machineRunning: true, running: 0, now: now)
        }
        #expect(
            policy.decide(
                request(), interopEnabled: true, machineRunning: true, running: 0, now: now)
                == nil)
    }
}

@Suite struct MacProgramLogLineTests {
    @Test func namesOnlyTheExecutableAndTheFiguresOfDecision11() {
        let line = MacProgramLogLine.ended(
            machine: "Ubuntu-24.04", executable: "/Users/alice/secret-project/bin/tool",
            guestUser: 1000, pid: 4211, duration: .milliseconds(27), exit: .exited(code: 0))
        #expect(line == "Ubuntu-24.04: mac: tool uid 1000 pid 4211 ran 27 ms, exit 0")
        #expect(!line.contains("secret-project"))
        #expect(!line.contains("/Users"))
    }

    @Test func namesTheSignalByName() {
        let line = MacProgramLogLine.ended(
            machine: "d", executable: "sleep", guestUser: 0, pid: 1, duration: .seconds(2),
            exit: .signaled(.int, macNumber: 2))
        #expect(line == "d: mac: sleep uid 0 pid 1 ran 2000 ms, signal INT")
    }

    @Test func replacesControlCharactersInTheName() {
        #expect(MacProgramLogLine.executableName("/x/a\u{1b}[31mb") == "a?[31mb")
        #expect(
            MacProgramLogLine.executableName(String(repeating: "n", count: 100)).utf8.count <= 64)
    }

    /// A slash and a combining mark after it are one character in Swift; the line still names no
    /// folder.
    @Test func namesNoFolderBeforeANameThatBeginsWithACombiningMark() {
        #expect(
            MacProgramLogLine.executableName("/Users/alice/secret-project/\u{301}tool")
                == "\u{301}tool")
    }

    @Test func recordsARefusalByItsCode() {
        #expect(
            MacProgramLogLine.refused(machine: "d", guestUser: 1001, refusal: .switchedOff)
                == "d: mac: refused a request of uid 1001: switchedOff")
    }

    @Test func letsTwentyLinesThroughPerTenSecondsAndCountsTheRest() {
        var window = LogWindow()
        let start = ContinuousClock.now
        var logged: [String] = []
        for index in 0..<25 {
            logged += window.admit("line \(index)", now: start, prefix: "d")
        }
        #expect(logged.count == 20)
        let next = window.admit("after", now: start + .seconds(10), prefix: "d")
        #expect(next == ["d: 5 more lines about Mac programs were not logged", "after"])
    }

    /// The count is taken once, for a window that no later line follows.
    @Test func givesTheCountOfHeldBackLinesWithoutALaterLine() {
        var window = LogWindow(limit: 1, interval: .seconds(10))
        let start = ContinuousClock.now
        _ = window.admit("a", now: start, prefix: "d")
        #expect(!window.holdsBackLines)
        _ = window.admit("b", now: start, prefix: "d")
        #expect(window.holdsBackLines)
        #expect(
            window.takeHeldBack(prefix: "d")
                == ["d: 1 more lines about Mac programs were not logged"])
        #expect(window.takeHeldBack(prefix: "d").isEmpty)
        #expect(window.admit("c", now: start + .seconds(10), prefix: "d") == ["c"])
    }

    /// An agent that names no user is not logged as root.
    @Test func namesAnUnknownUserAsUnknown() {
        let line = MacProgramLogLine.ended(
            machine: "d", executable: "true", guestUser: nil, pid: 1, duration: .zero,
            exit: .exited(code: 0))
        #expect(line == "d: mac: true uid unknown pid 1 ran 0 ms, exit 0")
    }
}
