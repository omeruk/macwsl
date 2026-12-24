#if os(macOS)
    import CMawSystem
    import Darwin
    import Testing
    import os

    /// macOS chooses the number of a new pseudo-terminal before it takes it. An opening that meets
    /// another one, or a close, in between is now and then refused, with -6, an error of the
    /// kernel's own, or with ENXIO. `maw_open_ptmx`, through which the daemon (`maw_open_pty`) and
    /// the app open one, asks again at once, and gives up at the fifth refusal.
    @Suite struct OpenTerminalTests {
        /// What is left to refuse and how often it was called, by the flags of a test's opening.
        private static let openings = OSAllocatedUnfairLock<
            [Int32: (refusals: ArraySlice<Int32>, calls: Int)]
        >(initialState: [:])

        /// Opens with a function that fails with each of `refusals` in turn and then succeeds.
        /// `flags`, which the function gets unchanged, tells one test's opening from another's.
        private static func open(refusing refusals: [Int32], flags: Int32) -> [Int] {
            openings.withLock { $0[flags] = (refusals[...], 0) }
            let descriptor = maw_open_ptmx(flags) { flags in
                let refusal = OpenTerminalTests.openings.withLock { openings in
                    openings[flags]?.calls += 1
                    return openings[flags]?.refusals.popFirst()
                }
                guard let refusal else { return 1_000 }
                errno = refusal
                return -1
            }
            let error = descriptor < 0 ? errno : 0
            return [Int(error), openings.withLock { $0[flags]?.calls ?? 0 }]
        }

        @Test func asksAgainAfterARefusal() {
            #expect(Self.open(refusing: [], flags: 1) == [0, 1])
            #expect(Self.open(refusing: [-6], flags: 2) == [0, 2])
            #expect(Self.open(refusing: [ENXIO], flags: 3) == [0, 2])
            #expect(Self.open(refusing: [-6, ENXIO, ENXIO, -6], flags: 4) == [0, 5])
        }

        @Test func reportsTheFifthRefusal() {
            let refusals = { [Int32](repeating: $0, count: 9) }
            #expect(Self.open(refusing: refusals(-6), flags: 5) == [-6, 5])
            #expect(Self.open(refusing: refusals(ENXIO), flags: 6) == [Int(ENXIO), 5])
        }

        @Test func reportsAnotherErrorAtOnce() {
            #expect(Self.open(refusing: [EMFILE], flags: 7) == [Int(EMFILE), 1])
            #expect(Self.open(refusing: [ENXIO, EMFILE], flags: 8) == [Int(EMFILE), 2])
        }
    }
#endif
