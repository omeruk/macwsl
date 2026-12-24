#if os(macOS)
    import CMawSystem
    import Darwin
    import Testing
    import os

    /// macOS chooses the number of a new pseudo-terminal before it takes it. An opening that meets
    /// another one, or a close, in between is now and then refused, with -6, an error of the
    /// kernel's own, or with ENXIO. `maw_open_pty`, with which the daemon opens the terminal of a
    /// Mac program, asks again at once, and gives up at the fifth refusal.
    @Suite(.serialized) struct OpenTerminalTests {
        /// What is left to refuse, and how often the function for opening was called.
        private static let opening = OSAllocatedUnfairLock<
            (refusals: ArraySlice<Int32>, calls: Int)
        >(initialState: ([], 0))

        /// Opens a pair with a function that fails with each of `refusals` in turn and then opens
        /// a terminal. Returns the error, and how often the function was called.
        private static func open(refusing refusals: [Int32]) -> [Int] {
            opening.withLock { $0 = (refusals[...], 0) }
            var primary: Int32 = -1
            var secondary: Int32 = -1
            let error = maw_open_pty_with(
                { flags in
                    let refusal = OpenTerminalTests.opening.withLock { opening in
                        opening.calls += 1
                        return opening.refusals.popFirst()
                    }
                    // A refusal that this opening really meets is not the test's to count.
                    guard let refusal else { return maw_open_ptmx(flags, posix_openpt) }
                    errno = refusal
                    return -1
                }, &primary, &secondary, 24, 80)
            #expect((isatty(secondary) == 1) == (error == 0))
            for descriptor in [primary, secondary] where descriptor >= 0 { close(descriptor) }
            return [Int(error), opening.withLock { $0.calls }]
        }

        @Test func asksAgainAfterARefusal() {
            #expect(Self.open(refusing: []) == [0, 1])
            #expect(Self.open(refusing: [-6]) == [0, 2])
            #expect(Self.open(refusing: [ENXIO]) == [0, 2])
            #expect(Self.open(refusing: [-6, ENXIO, ENXIO, -6]) == [0, 5])
        }

        @Test(arguments: [-6, ENXIO]) func reportsTheFifthRefusal(_ refusal: Int32) {
            let refusals = [Int32](repeating: refusal, count: 9)
            #expect(Self.open(refusing: refusals) == [Int(refusal), 5])
        }

        @Test func reportsAnotherErrorAtOnce() {
            #expect(Self.open(refusing: [EMFILE]) == [Int(EMFILE), 1])
            #expect(Self.open(refusing: [ENXIO, EMFILE]) == [Int(EMFILE), 2])
        }
    }
#endif
