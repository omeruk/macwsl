// System calls that Swift cannot make directly, or cannot make safely.
//
// - Variadic C functions (`ioctl`, `fcntl`, `syscall`) are not imported into Swift.
// - The child side of `fork` may only make async-signal-safe calls. Swift code allocates and
//   takes runtime locks, so the child runs here, in C, until `execve`.
// - Linux-only interfaces (vsock, `pidfd_open`) need kernel headers and syscall numbers.
//
// docs/decisions/0006-system-call-helpers-in-c.md records the design. Every function returns
// 0 on success or an errno value on failure, unless stated otherwise.

#ifndef CMAWSYSTEM_H
#define CMAWSYSTEM_H

#include <stdint.h>
#include <sys/socket.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/// macOS: a program that `maw_spawn` starts with a monitor.
typedef struct maw_monitored_program {
    /// Set by `maw_spawn`: the program's process ID.
    pid_t pid;
    /// The write end of a pipe, into which the monitor writes one byte each time the program
    /// stops. The monitor makes it nonblocking, so that a full pipe does not hold it up.
    int stops;
} maw_monitored_program;

/// What `maw_spawn` does in the child before `execve`.
typedef struct maw_spawn_options {
    /// The executable's path. The caller has already searched PATH.
    const char *path;
    /// NULL-terminated argument vector.
    char *const *argv;
    /// NULL-terminated environment, `NAME=value` strings.
    char *const *envp;
    /// The working directory, or NULL to inherit the parent's.
    const char *working_directory;
    /// Descriptors that become the child's standard input, output, and error.
    int stdin_fd;
    int stdout_fd;
    int stderr_fd;
    /// Nonzero: start a new session and make `stdin_fd`, a terminal, its controlling terminal.
    /// Zero: start a new process group, so that signals can be sent to the whole group.
    int controlling_terminal;
    /// Nonzero: set the supplementary groups to `groups`, then the group ID to `gid`, then the
    /// user ID to `uid`, before changing the working directory.
    int set_credentials;
    uid_t uid;
    gid_t gid;
    const gid_t *groups;
    size_t group_count;
    /// When `working_directory` cannot be entered: NULL to fail, or a directory to enter
    /// instead, which `*fallback_error` then reports.
    const char *fallback_directory;
    /// A descriptor that the child gets as descriptor 3, not close-on-exec, or -1 for none.
    /// Every other descriptor above 2 is closed on exec.
    int inherited_fd;
    /// macOS, with `controlling_terminal`: NULL, or a program to monitor. The session's leader
    /// then stays as its monitor, and the program is its child, leading a process group of its
    /// own in the terminal's foreground: a group that is not orphaned, so that the terminal's
    /// stop signals reach it. The monitor holds only `stops`, never stops, and ends as the
    /// program ends.
    maw_monitored_program *monitored_program;
} maw_spawn_options;

/// The step at which a failed `maw_spawn` stopped.
typedef enum maw_spawn_stage {
    MAW_SPAWN_STAGE_FORK = 0,
    MAW_SPAWN_STAGE_SESSION = 1,
    MAW_SPAWN_STAGE_DESCRIPTORS = 2,
    MAW_SPAWN_STAGE_WORKING_DIRECTORY = 3,
    MAW_SPAWN_STAGE_EXEC = 4,
    MAW_SPAWN_STAGE_CREDENTIALS = 5,
} maw_spawn_stage;

/// Starts a child process. In the child, every signal disposition is reset to its default and
/// the signal mask is cleared, then the session or process group is set up, the standard
/// descriptors are installed, every other descriptor is closed on exec, the working directory
/// is changed, and `path` is executed.
///
/// Returns once the child has executed `path`, or has failed to. On failure, the child has
/// already been reaped, and `*stage` names the step that failed. `*fallback_error` is 0, or
/// the errno value with which `working_directory` could not be entered when the child entered
/// `fallback_directory` instead.
int maw_spawn(const maw_spawn_options *options, pid_t *pid, maw_spawn_stage *stage,
              int *fallback_error);

/// The descriptors that a spawned child must consider: the soft `RLIMIT_NOFILE`, capped at
/// `kern.maxfilesperproc` on macOS, and at least 4,096.
int maw_descriptor_limit(void);

/// macOS: starts `path` with `posix_spawn`, with every signal disposition reset to its default
/// (`POSIX_SPAWN_SETSIGDEF` with a full set), an empty signal mask, only the three given
/// descriptors as standard input, output, and error (`POSIX_SPAWN_CLOEXEC_DEFAULT`), and
/// `working_directory` entered, if it is not NULL. The child leads a new process group, or a new
/// session if `new_session` is nonzero. Returns 0 or an errno value, such as ENOENT or EACCES.
/// Elsewhere: ENOSYS.
int maw_spawn_program(const char *path, char *const argv[], char *const envp[],
                      const char *working_directory, int stdin_fd, int stdout_fd, int stderr_fd,
                      int new_session, pid_t *pid);

/// macOS: the start time of process `pid`, from `sysctl` `KERN_PROC_PID`, so that a process ID
/// that was reused can be told apart. Returns 0, ESRCH, or another errno value. Elsewhere:
/// ENOSYS.
int maw_process_start_time(pid_t pid, uint64_t *seconds, uint64_t *microseconds);

/// The most descriptors that one message passes with `SCM_RIGHTS`.
#define MAW_MAXIMUM_PASSED_DESCRIPTORS 4

/// Listens on a Unix stream socket at `path` with mode `mode`, replacing a socket file left
/// there, but nothing else. The descriptor is close-on-exec. Returns 0 or an errno value.
int maw_unix_listen(const char *path, unsigned int mode, int backlog, int *fd);

/// Connects to the Unix stream socket at `path`. Returns 0 or an errno value.
int maw_unix_connect(const char *path, int *fd);

/// Linux: the process ID and user ID of a Unix socket's peer when it connected
/// (`SO_PEERCRED`). Returns 0 or an errno value; ENOSYS elsewhere.
int maw_peer_credentials(int fd, pid_t *pid, uid_t *uid);

/// Linux: a pidfd for a Unix socket's peer (`SO_PEERPIDFD`), or -1 with errno set.
int maw_peer_pidfd(int fd);

/// Linux: 0 while the process that `pidfd` names lives, otherwise an errno value (ESRCH).
int maw_pidfd_is_alive(int pidfd);

/// Sends `count` bytes, at least one, with up to `MAW_MAXIMUM_PASSED_DESCRIPTORS` descriptors
/// (`SCM_RIGHTS`). Returns the bytes sent, or -1 with errno set.
ssize_t maw_send_with_descriptors(int fd, const void *buffer, size_t count, const int *descriptors,
                                  size_t descriptor_count);

/// Receives up to `count` bytes and the descriptors that came with them, close-on-exec, into
/// `descriptors`, which has room for `MAW_MAXIMUM_PASSED_DESCRIPTORS`. Returns the bytes
/// received, 0 at the end, or -1 with errno set; EMSGSIZE when descriptors were lost.
ssize_t maw_receive_with_descriptors(int fd, void *buffer, size_t count, int *descriptors,
                                     size_t *descriptor_count);

/// The process's environment, `NAME=value` strings ending with NULL.
char *const *maw_environment(void);

#if defined(__APPLE__)
/// Opens the primary side of a new pseudo-terminal with `open_ptmx(flags)`, such as
/// `posix_openpt`. Returns the descriptor, or -1 with errno set. macOS now and then refuses an
/// opening only because it meets another one, or a close, with ENXIO or with -6, an error of
/// the kernel's own: such a refusal is followed by another try, until the fifth is reported.
int maw_open_ptmx(int flags, int (*open_ptmx)(int flags));

/// `maw_open_pty`, whose primary side `open_ptmx` opens.
int maw_open_pty_with(
    int (*open_ptmx)(int flags), int *primary, int *secondary, uint16_t rows, uint16_t columns);
#endif

/// Opens a pseudo-terminal pair with the given window size. Both descriptors are close-on-exec,
/// and neither becomes the caller's controlling terminal.
int maw_open_pty(int *primary, int *secondary, uint16_t rows, uint16_t columns);

/// Sets a terminal's window size, which sends SIGWINCH to its foreground process group.
int maw_set_window_size(int fd, uint16_t rows, uint16_t columns);

/// Reads a terminal's window size.
int maw_get_window_size(int fd, uint16_t *rows, uint16_t *columns);

/// The terminal's end-of-file character (VEOF), or -1 with errno set.
int maw_terminal_eof_character(int fd);

/// Makes a descriptor non-blocking.
int maw_set_nonblocking(int fd);

/// Duplicates a descriptor with close-on-exec set on the duplicate (`F_DUPFD_CLOEXEC`), unlike
/// `dup`. Returns the duplicate, or -1 with errno set.
int maw_duplicate(int fd);

/// Stops writes to a socket or pipe whose reader has gone from raising SIGPIPE, where the
/// platform allows that per descriptor (Darwin). Elsewhere, use `maw_send` for sockets.
/// Returns 0 if writes to `fd` no longer raise SIGPIPE, or an errno value if they still can:
/// on Darwin, a socket whose peer has closed refuses the change (EINVAL) unless it already
/// suppressed SIGPIPE.
int maw_suppress_sigpipe(int fd);

/// Creates a pipe whose two descriptors are close-on-exec.
int maw_pipe(int fds[2]);

/// Creates a connected pair of stream sockets, both close-on-exec and without SIGPIPE.
int maw_socketpair(int fds[2]);

/// `send` without SIGPIPE. Returns the number of bytes sent, or -1 with errno set. Falls back
/// to `write` for descriptors that are not sockets.
ssize_t maw_send(int fd, const void *buffer, size_t count);

/// Opens a descriptor that becomes readable when the child `pid` exits: a pidfd on Linux, a
/// kqueue on Darwin. Returns the descriptor, or -1 with errno set.
int maw_open_exit_watch(pid_t pid);

/// Opens a listening vsock stream socket on `port` for any context ID. Returns the descriptor,
/// or -1 with errno set (ENOSYS outside Linux).
int maw_vsock_listen(uint32_t port, int backlog);

/// Accepts a vsock connection only if it comes from the host (context ID 2). A connection from
/// any other context, such as a process inside the guest through the loopback transport, is
/// closed: it returns -1 with errno set to EPERM and the peer's context ID in `peer_cid`.
/// The new descriptor is close-on-exec. ENOSYS outside Linux.
int maw_vsock_accept_host(int fd, uint32_t *peer_cid);

/// Opens a non-blocking, close-on-exec vsock stream socket. Returns the descriptor, or -1 with
/// errno set (ENOSYS outside Linux).
int maw_vsock_socket(void);

/// Binds a vsock socket to `port` for any context ID. Ports up to 1023 need
/// CAP_NET_BIND_SERVICE in the initial user namespace; without it the result is EACCES.
int maw_vsock_bind(int fd, uint32_t port);

/// Connects a vsock socket to `port` of context `cid`. On a non-blocking socket the result is
/// EINPROGRESS while the connection is being made; `maw_socket_error` then gives its outcome
/// once the socket is writable.
int maw_vsock_connect(int fd, uint32_t cid, uint32_t port);

/// Clears O_NONBLOCK.
int maw_set_blocking(int fd);

/// Opens a TCP socket that listens on the loopback address of one family (127.0.0.1, or ::1
/// with IPV6_V6ONLY) and `port`, close-on-exec and non-blocking. It sets SO_REUSEADDR only when
/// `reuse_address` is nonzero, and never SO_REUSEPORT. Returns 0 and sets `*fd`, or returns an
/// errno value: EADDRINUSE when another socket holds the port, EACCES for a port below 1024 on
/// macOS.
int maw_tcp_listen_loopback(int ipv6, uint16_t port, int backlog, int reuse_address, int *fd);

/// Accepts a connection on a listening TCP socket, retried on EINTR, and makes it blocking,
/// close-on-exec, and TCP_NODELAY (and SO_NOSIGPIPE on Darwin). Returns 0 and sets `*fd`, or
/// returns an errno value, EAGAIN when no connection waits.
int maw_tcp_accept(int listener, int *fd);

/// Connects a TCP socket to the loopback address of one family and `port`, waiting at most
/// `timeout_milliseconds`. The socket is blocking, close-on-exec, and TCP_NODELAY once
/// connected. Returns 0 and sets `*fd`, or returns an errno value (ETIMEDOUT on the timeout).
int maw_tcp_connect_loopback(int ipv6, uint16_t port, int timeout_milliseconds, int *fd);

/// Connects to the loopback address of one family and `port`, waiting at most
/// `timeout_milliseconds`, and closes the connection at once without sending anything. Returns
/// 0 when a listener accepted it, or the errno value of the attempt: ECONNREFUSED when nothing
/// listens there, ETIMEDOUT on the timeout.
int maw_tcp_probe_loopback(int ipv6, uint16_t port, int timeout_milliseconds);

/// Sets SO_LINGER to zero, so that closing the socket resets the connection.
int maw_set_reset_on_close(int fd);

/// Reads an integer socket option. Returns 0 and sets `*value`, or returns an errno value.
int maw_socket_option(int fd, int level, int name, int *value);

/// The bytes that a socket has queued and not yet sent (`SIOCOUTQ`), which a framed byte
/// stream watches while it waits for the host's close. Returns the count, or -1 with errno set
/// (ENOTSUP outside Linux).
int maw_unsent_bytes(int fd);

/// The bytes that wait to be read from a pipe (`FIONREAD`, which Swift does not import on macOS).
/// Returns the count, or -1 with errno set.
int maw_readable_bytes(int fd);

/// Opens a close-on-exec netlink socket for NETLINK_SOCK_DIAG, which lists the guest's sockets
/// for `localhost` forwarding. Returns the descriptor, or -1 with errno set (ENOSYS outside
/// Linux).
int maw_socket_diagnostics_open(void);

/// Sends one netlink request to the kernel on a NETLINK_SOCK_DIAG socket. Returns 0 or an
/// errno value (ENOSYS outside Linux).
int maw_socket_diagnostics_send(int fd, const void *request, size_t count);

/// The socket's pending error (SO_ERROR), which it also clears: 0 after a successful
/// non-blocking connect. Returns 0 and sets `*error`, or returns an errno value.
int maw_socket_error(int fd, int *error);

/// `openat(directory, path, flags)`, retried on EINTR, without a mode: it never creates a
/// file. Returns the new descriptor and sets `*fd`, or returns an errno value.
int maw_openat(int directory, const char *path, int flags, int *fd);

/// Mounts the virtiofs share `tag` on the directory that `directory` refers to, with
/// MS_NOSUID and MS_NODEV and the mount data `options` (such as "uid=1000,gid=1000"). The
/// mount is made on `/proc/self/fd/<directory>`, which names that directory itself, so that no
/// symbolic link in its path is followed. Linux only; ENOSYS elsewhere.
int maw_mount_virtiofs(const char *tag, int directory, const char *options);

/// As maw_mount_virtiofs, read-only as well (MS_RDONLY), for Rosetta's share
/// (docs/decisions/0028-rosetta.md).
int maw_mount_virtiofs_read_only(const char *tag, int directory, const char *options);

/// Creates the dummy link `name` (at most 15 bytes) unless it exists, sets it up, and adds the
/// IPv4 address `address` (4 bytes, network order) with prefix length 32 and global scope to
/// it, through rtnetlink. A link or an address that is there already counts as added. Returns
/// 0 or an errno value. Linux only; ENOSYS elsewhere.
int maw_add_dummy_link_address(const char *name, const uint8_t address[4]);

/// Opens a close-on-exec, non-blocking UDP socket, or a TCP socket if `stream` is nonzero,
/// with SO_REUSEADDR, bound to the IPv4 address `address` (4 bytes, network order) and `port`,
/// and listening with `backlog` if it is a TCP socket. Returns 0 and sets `*fd`, or returns an
/// errno value.
int maw_inet4_bind(int stream, const uint8_t address[4], uint16_t port, int backlog, int *fd);

/// Receives one datagram of at most `size` bytes and the sender's address. Returns the
/// datagram's full length, which exceeds `size` when it was cut off, or -1 with errno set.
ssize_t maw_datagram_receive(int fd, void *buffer, size_t size,
                             struct sockaddr_storage *peer, socklen_t *peer_length);

/// Sends one datagram to `peer`. Returns the bytes sent, or -1 with errno set.
ssize_t maw_datagram_send(int fd, const void *buffer, size_t size,
                          const struct sockaddr_storage *peer, socklen_t peer_length);

/// Opens a close-on-exec, non-blocking inotify instance. Returns the descriptor, or -1 with
/// errno set. Linux only; ENOSYS elsewhere.
int maw_inotify_open(void);

/// Watches `path` for files created, written, moved in, moved out, or deleted. Returns 0 or
/// an errno value. Linux only; ENOSYS elsewhere.
int maw_inotify_watch(int fd, const char *path);

/// Creates the regular file `name` in `directory` with `mode`, for reading and writing, with
/// O_EXCL, O_NOFOLLOW, and close-on-exec. Returns 0 and sets `*fd`, or returns an errno value.
int maw_create_at(int directory, const char *name, mode_t mode, int *fd);

/// Reserves the first `size` bytes of the file `fd` without writing them. Returns 0 or an errno
/// value. Linux only; ENOSYS elsewhere.
int maw_allocate(int fd, int64_t size);

/// Starts swapping to the open file `fd`, with discard, so that freed pages leave the disk
/// image. Returns 0 or an errno value. Linux only; ENOSYS elsewhere.
int maw_swap_on(int fd);

/// The wall clock, in nanoseconds since 1970.
int64_t maw_wall_clock(void);

/// Sets the wall clock to `nanoseconds` since 1970. Returns 0 or an errno value.
int maw_set_wall_clock(int64_t nanoseconds);

/// Clears the kernel's correction of the wall clock: sets its frequency correction, which an NTP
/// client may have changed and which setting the clock keeps, and its remaining offset to zero,
/// and marks the clock unsynchronized. Returns 0 or an errno value. Linux only; ENOSYS elsewhere.
int maw_clear_clock_correction(void);

/// Whether another process holds a POSIX record lock that conflicts with a write lock on the
/// whole file at `path`, as apt and dpkg lock their files. Returns 1 if so, 0 if not or if there
/// is no such file, or a negative errno value.
int maw_is_locked(const char *path);

/// Runs `argv[0]`, an absolute path, with `argv`, an empty environment, and its standard
/// streams on /dev/null, and waits for it. Returns 0 and sets `*status` to its wait status,
/// or returns an errno value.
int maw_run_quietly(char *const argv[], int *status);

#ifdef __cplusplus
}
#endif

#endif
