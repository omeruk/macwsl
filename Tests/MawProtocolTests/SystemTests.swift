import CMawSystem
import Testing

@testable import MawProtocol

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

@Suite struct SystemTests {
    /// A session's descriptor must not reach a program that the daemon starts, such as `tar`
    /// during an install, which would keep the connection open and could read its bytes.
    @Test func duplicatesADescriptorThatIsClosedOnExec() throws {
        var fds: [Int32] = [-1, -1]
        try #require(pipe(&fds) == 0)
        defer {
            close(fds[0])
            close(fds[1])
        }
        try #require(fcntl(fds[1], F_GETFD) & FD_CLOEXEC == 0)

        let duplicate = duplicateClosingOnExec(fds[1])
        try #require(duplicate >= 0)
        defer { close(duplicate) }
        #expect(fcntl(duplicate, F_GETFD) & FD_CLOEXEC != 0)
        // The original's flag is unchanged, and both refer to the same pipe.
        #expect(fcntl(fds[1], F_GETFD) & FD_CLOEXEC == 0)
        let text = Array("ping".utf8)
        #expect(write(duplicate, text, text.count) == text.count)
        var buffer = [UInt8](repeating: 0, count: 4)
        #expect(read(fds[0], &buffer, buffer.count) == 4)
        #expect(buffer == text)
    }

    @Test func reportsADescriptorThatCannotBeDuplicated() {
        #expect(duplicateClosingOnExec(-1) == -1)
        #expect(errno == EBADF)
    }

    #if os(macOS)
        /// Whether the socket's peer has closed in every process. A program that another test
        /// starts holds a copy of every descriptor between its fork and its exec, so a peer can
        /// stay open for a moment after its own has been closed.
        static func losesItsPeer(_ socket: Int32) -> Bool {
            ByteRelayTests.eventually {
                var request = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
                return poll(&request, 1, 0) == 1 && request.revents & Int16(POLLHUP) != 0
            }
        }

        /// `maw_suppress_sigpipe` reports whether writes to a socket whose peer has closed are
        /// safe: macOS refuses `SO_NOSIGPIPE` once the peer has closed, and a socket that
        /// suppressed SIGPIPE before the close still does.
        @Test func reportsWhetherWritesAreSafeOnceThePeerHasClosed() throws {
            var late: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &late) == 0)
            defer { close(late[0]) }
            close(late[1])
            // Not with `maw_suppress_sigpipe`: before the peer has closed, it sets the option.
            try #require(Self.losesItsPeer(late[0]))
            #expect(maw_suppress_sigpipe(late[0]) == EINVAL)

            var early: [Int32] = [-1, -1]
            try #require(maw_socketpair(&early) == 0)
            defer { close(early[0]) }
            close(early[1])
            try #require(Self.losesItsPeer(early[0]))
            #expect(maw_suppress_sigpipe(early[0]) == 0)
        }
    #endif
}
