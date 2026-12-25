#define _GNU_SOURCE
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif

#include "CMawSystem.h"

#include <errno.h>
#include <stddef.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>

#if defined(__linux__)
#include <stdio.h>
#include <sys/mount.h>
#include <sys/timex.h>
#include <sys/swap.h>
#include <sys/syscall.h>
#include <linux/vm_sockets.h>
// musl does not wrap these system calls; their numbers are the same on every architecture.
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif
#ifndef SYS_close_range
#define SYS_close_range 436
#endif
#ifndef CLOSE_RANGE_CLOEXEC
#define CLOSE_RANGE_CLOEXEC (1U << 2)
#endif
#endif

#if defined(__APPLE__)
#include <spawn.h>
#include <sys/event.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#endif

// MARK: Descriptors

static int set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags < 0 || fcntl(fd, F_SETFD, flags | FD_CLOEXEC) < 0) {
        return errno;
    }
    return 0;
}

int maw_set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        return errno;
    }
    return 0;
}

int maw_set_blocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) < 0) {
        return errno;
    }
    return 0;
}

int maw_duplicate(int fd) {
    return fcntl(fd, F_DUPFD_CLOEXEC, 0);
}

int maw_suppress_sigpipe(int fd) {
#if defined(__APPLE__)
    int on = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) == 0) {
        return 0;
    }
    if (fcntl(fd, F_SETNOSIGPIPE, 1) == 0) {
        return 0;
    }
    int error = errno;
    // Once a socket's peer has closed, both calls fail with EINVAL, but the flag can still be
    // read: a socket that suppressed SIGPIPE before the close still does.
    if (fcntl(fd, F_GETNOSIGPIPE) == 1) {
        return 0;
    }
    return error;
#else
    (void)fd;
    return 0;
#endif
}

int maw_pipe(int fds[2]) {
#if defined(__linux__)
    return pipe2(fds, O_CLOEXEC) == 0 ? 0 : errno;
#else
    if (pipe(fds) != 0) {
        return errno;
    }
    int error = set_cloexec(fds[0]);
    if (error == 0) {
        error = set_cloexec(fds[1]);
    }
    if (error != 0) {
        close(fds[0]);
        close(fds[1]);
    }
    return error;
#endif
}

int maw_socketpair(int fds[2]) {
#if defined(__linux__)
    return socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, fds) == 0 ? 0 : errno;
#else
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        return errno;
    }
    int error = 0;
    for (int i = 0; i < 2 && error == 0; i++) {
        error = set_cloexec(fds[i]);
        if (error == 0) {
            error = maw_suppress_sigpipe(fds[i]);
        }
    }
    if (error != 0) {
        close(fds[0]);
        close(fds[1]);
    }
    return error;
#endif
}

ssize_t maw_send(int fd, const void *buffer, size_t count) {
#if defined(__linux__)
    ssize_t sent = send(fd, buffer, count, MSG_NOSIGNAL);
    if (sent < 0 && errno == ENOTSOCK) {
        sent = write(fd, buffer, count);
    }
    return sent;
#else
    return write(fd, buffer, count);
#endif
}

// MARK: Terminals

#if defined(__APPLE__)
// The kernel's EREDRIVEOPEN, which its headers keep from programs.
#define REDRIVE_OPEN (-6)

// The kernel chooses the number of a new terminal, and takes it only later, with no lock held in
// between (ptmx_clone and ptmx_get_ioctl in bsd/kern/tty_ptmx.c). It refuses the opening with
// REDRIVE_OPEN, after tries of its own, when another one has taken the number meanwhile, and with
// ENXIO when it chose the number after a full table that, after a close, no longer has to grow.
// ENXIO is its answer at the Mac's limit of terminals too.
int maw_open_ptmx(int flags, int (*open_ptmx)(int flags)) {
    for (int refusals = 1;; refusals++) {
        int primary = open_ptmx(flags);
        if (primary >= 0 || (errno != REDRIVE_OPEN && errno != ENXIO) || refusals == 5) {
            return primary;
        }
    }
}

int maw_open_pty(int *primary, int *secondary, uint16_t rows, uint16_t columns) {
    return maw_open_pty_with(posix_openpt, primary, secondary, rows, columns);
}

int maw_open_pty_with(
    int (*open_ptmx)(int flags), int *primary, int *secondary, uint16_t rows, uint16_t columns) {
    int p = maw_open_ptmx(O_RDWR | O_NOCTTY, open_ptmx);
#else
int maw_open_pty(int *primary, int *secondary, uint16_t rows, uint16_t columns) {
    int p = posix_openpt(O_RDWR | O_NOCTTY);
#endif
    if (p < 0) {
        return errno;
    }
    char name[128];
    int error = set_cloexec(p);
    if (error == 0 && (grantpt(p) != 0 || unlockpt(p) != 0)) {
        error = errno;
    }
    if (error == 0) {
        error = ptsname_r(p, name, sizeof name);
        // Some C libraries return -1 and set errno rather than returning the error.
        if (error == -1) {
            error = errno;
        }
    }
    int s = -1;
    if (error == 0) {
        s = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
        if (s < 0) {
            error = errno;
        }
    }
    if (error == 0) {
        error = maw_set_window_size(s, rows, columns);
    }
    if (error != 0) {
        if (s >= 0) {
            close(s);
        }
        close(p);
        return error;
    }
    *primary = p;
    *secondary = s;
    return 0;
}

int maw_set_window_size(int fd, uint16_t rows, uint16_t columns) {
    struct winsize size;
    memset(&size, 0, sizeof size);
    size.ws_row = rows;
    size.ws_col = columns;
    return ioctl(fd, TIOCSWINSZ, &size) == 0 ? 0 : errno;
}

int maw_get_window_size(int fd, uint16_t *rows, uint16_t *columns) {
    struct winsize size;
    if (ioctl(fd, TIOCGWINSZ, &size) != 0) {
        return errno;
    }
    *rows = size.ws_row;
    *columns = size.ws_col;
    return 0;
}

int maw_terminal_eof_character(int fd) {
    struct termios attributes;
    if (tcgetattr(fd, &attributes) != 0) {
        return -1;
    }
    return attributes.c_cc[VEOF];
}

// MARK: Spawning

struct spawn_failure {
    int stage;
    int error;
};

// The stage of a record that the child writes when it entered `fallback_directory`, after
// which it goes on. It is not a `maw_spawn_stage`, because it is not a failure.
#define SPAWN_RECORD_FELL_BACK 100
// The record of the monitor, whose error field is the program's process ID.
#define SPAWN_RECORD_PROGRAM 101

#if defined(__APPLE__)
// The monitor of `monitored_program`, with every signal blocked: async-signal-safe calls only.
// It never stops with its program: macOS wakes only a parent that is not stopped itself, for
// each stop of its child and for its end.
__attribute__((noreturn)) static void monitor_program(pid_t program, int stops, int report,
                                                      int limit) {
    struct spawn_failure record = {SPAWN_RECORD_PROGRAM, (int)program};
    while (write(report, &record, sizeof record) < 0 && errno == EINTR) {
    }
    for (int fd = 0; fd < limit; fd++) {
        if (fd != stops) {
            close(fd);
        }
    }
    maw_set_nonblocking(stops);
    siginfo_t info;
    for (;;) {
        if (waitid(P_PID, (id_t)program, &info, WEXITED | WSTOPPED) < 0) {
            if (errno != EINTR) {
                _exit(255);
            }
        } else if (info.si_code == CLD_STOPPED) {
            (void)write(stops, "", 1); // a pipe that is full or has no reader takes nothing
        } else if (info.si_code == CLD_EXITED) {
            _exit(info.si_status);
        } else if (info.si_code != CLD_CONTINUED) {
            struct rlimit none = {0, 0};
            setrlimit(RLIMIT_CORE, &none);
            sigset_t only;
            sigemptyset(&only);
            sigaddset(&only, info.si_status);
            sigprocmask(SIG_UNBLOCK, &only, NULL);
            kill(getpid(), info.si_status);
            _exit(128 + info.si_status);
        }
    }
}
#endif

// Runs in the child between fork and execve: async-signal-safe calls only.
__attribute__((noreturn)) static void spawn_child(const maw_spawn_options *options,
                                                  int report, int descriptor_limit) {
    struct spawn_failure failure = {MAW_SPAWN_STAGE_SESSION, 0};

    // The parent may ignore signals (the agent ignores SIGPIPE) or handle them; a new program
    // starts with default dispositions. SIGKILL and SIGSTOP fail harmlessly.
    struct sigaction default_action;
    memset(&default_action, 0, sizeof default_action);
    default_action.sa_handler = SIG_DFL;
    sigemptyset(&default_action.sa_mask);
    for (int signal = 1; signal < NSIG; signal++) {
        sigaction(signal, &default_action, NULL);
    }

    if (options->controlling_terminal) {
        if (setsid() < 0 || ioctl(options->stdin_fd, TIOCSCTTY, 0) < 0) {
            goto fail;
        }
#if defined(__APPLE__)
        if (options->monitored_program != NULL) {
            pid_t program = fork();
            if (program < 0) {
                goto fail;
            }
            if (program > 0) {
                monitor_program(program, options->monitored_program->stops, report,
                                descriptor_limit);
            }
            // SIGTTOU is blocked, so the group takes the foreground from the background.
            if (setpgid(0, 0) < 0 || tcsetpgrp(options->stdin_fd, getpid()) < 0) {
                goto fail;
            }
        }
#endif
    } else if (setpgid(0, 0) < 0) {
        goto fail;
    }

    failure.stage = MAW_SPAWN_STAGE_DESCRIPTORS;
    // Move the three descriptors above 2 first, so that installing one cannot overwrite
    // another that is still to be installed.
    int sources[3] = {options->stdin_fd, options->stdout_fd, options->stderr_fd};
    for (int i = 0; i < 3; i++) {
        sources[i] = fcntl(sources[i], F_DUPFD_CLOEXEC, 3);
        if (sources[i] < 0) {
            goto fail;
        }
    }
    for (int i = 0; i < 3; i++) {
        if (dup2(sources[i], i) < 0) {
            goto fail;
        }
    }
#if defined(__linux__)
    // Descriptors that another thread opened without O_CLOEXEC must not leak into the child.
    // CLOSE_RANGE_CLOEXEC keeps the report pipe open until execve succeeds.
    syscall(SYS_close_range, 3U, ~0U, CLOSE_RANGE_CLOEXEC);
#else
    for (int fd = 3; fd < descriptor_limit; fd++) {
        if (fd != report) {
            int flags = fcntl(fd, F_GETFD);
            if (flags >= 0) {
                fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
            }
        }
    }
#endif
    // The one descriptor that survives execve, as descriptor 3. The report pipe moves out of
    // its way first; dup2 clears close-on-exec on the copy.
    if (options->inherited_fd >= 0) {
        if (report == 3) {
            int moved = fcntl(report, F_DUPFD_CLOEXEC, 4);
            if (moved < 0) {
                goto fail;
            }
            report = moved;
        }
        if (options->inherited_fd == 3) {
            if (fcntl(3, F_SETFD, 0) < 0) {
                goto fail;
            }
        } else if (dup2(options->inherited_fd, 3) < 0) {
            goto fail;
        }
    }

    // Groups first, then the group, then the user: once the user ID is not root, the other
    // two can no longer be changed. The working directory is entered as the new user, so
    // that its permissions apply.
    if (options->set_credentials) {
        failure.stage = MAW_SPAWN_STAGE_CREDENTIALS;
#if defined(__linux__)
        size_t group_count = options->group_count;
#else
        // macOS takes the count as an int. A count that does not fit is refused rather than
        // truncated; the kernel refuses any count above NGROUPS_MAX with EINVAL as well.
        if (options->group_count > INT_MAX) {
            errno = EINVAL;
            goto fail;
        }
        int group_count = (int)options->group_count;
#endif
        if (setgroups(group_count, options->groups) < 0 || setgid(options->gid) < 0 ||
            setuid(options->uid) < 0) {
            goto fail;
        }
    }

    failure.stage = MAW_SPAWN_STAGE_WORKING_DIRECTORY;
    if (options->working_directory != NULL && chdir(options->working_directory) < 0) {
        if (options->fallback_directory == NULL) {
            goto fail;
        }
        struct spawn_failure fell_back = {SPAWN_RECORD_FELL_BACK, errno};
        if (chdir(options->fallback_directory) < 0) {
            goto fail;
        }
        while (write(report, &fell_back, sizeof fell_back) < 0 && errno == EINTR) {
        }
    }

    sigset_t empty;
    sigemptyset(&empty);
    sigprocmask(SIG_SETMASK, &empty, NULL);

    failure.stage = MAW_SPAWN_STAGE_EXEC;
    execve(options->path, options->argv, options->envp);

fail:
    failure.error = errno;
    while (write(report, &failure, sizeof failure) < 0 && errno == EINTR) {
    }
    _exit(127);
}

int maw_spawn(const maw_spawn_options *options, pid_t *pid, maw_spawn_stage *stage,
              int *fallback_error) {
    *stage = MAW_SPAWN_STAGE_FORK;
    *fallback_error = 0;
    int report[2];
    int error = maw_pipe(report);
    if (error != 0) {
        return error;
    }

    // Computed before fork: the child may only make async-signal-safe calls.
    int descriptor_limit = maw_descriptor_limit();

    // Block every signal across fork, so that the child cannot run one of the parent's
    // handlers before it has reset them.
    sigset_t all, previous;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &previous);
    pid_t child = fork();
    if (child == 0) {
        close(report[0]);
        spawn_child(options, report[1], descriptor_limit);
    }
    int fork_error = errno;
    pthread_sigmask(SIG_SETMASK, &previous, NULL);
    close(report[1]);
    if (child < 0) {
        close(report[0]);
        return fork_error;
    }

    // The report pipe closes on a successful execve, so reading it returns end-of-file. A
    // record of the fallback directory may come first.
    struct spawn_failure failure;
    ssize_t count;
    for (;;) {
        do {
            count = read(report[0], &failure, sizeof failure);
        } while (count < 0 && errno == EINTR);
        if (count == (ssize_t)sizeof failure && failure.stage == SPAWN_RECORD_FELL_BACK) {
            *fallback_error = failure.error != 0 ? failure.error : EIO;
            continue;
        }
        if (count == (ssize_t)sizeof failure && failure.stage == SPAWN_RECORD_PROGRAM) {
            if (options->monitored_program != NULL) {
                options->monitored_program->pid = (pid_t)failure.error;
            }
            continue;
        }
        break;
    }
    close(report[0]);
    if (count == (ssize_t)sizeof failure) {
        while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {
        }
        *stage = (maw_spawn_stage)failure.stage;
        return failure.error != 0 ? failure.error : EIO;
    }
    *pid = child;
    return 0;
}

int maw_descriptor_limit(void) {
#if defined(__APPLE__)
    // The soft limit, capped at kern.maxfilesperproc, above which the kernel hands out no
    // descriptor; a soft limit of RLIM_INFINITY would otherwise make the loop endless.
    int limit = 4096;
    struct rlimit rlimit;
    if (getrlimit(RLIMIT_NOFILE, &rlimit) == 0 && rlimit.rlim_cur != RLIM_INFINITY &&
        rlimit.rlim_cur < (rlim_t)INT_MAX) {
        limit = (int)rlimit.rlim_cur;
    }
    int maximum = 0;
    size_t size = sizeof maximum;
    if (sysctlbyname("kern.maxfilesperproc", &maximum, &size, NULL, 0) == 0 && maximum > 0 &&
        (limit > maximum || limit <= 0)) {
        limit = maximum;
    }
    return limit < 4096 ? 4096 : limit;
#else
    return 4096;
#endif
}

int maw_spawn_program(const char *path, char *const argv[], char *const envp[],
                      const char *working_directory, int stdin_fd, int stdout_fd, int stderr_fd,
                      int new_session, pid_t *pid) {
#if defined(__APPLE__)
    posix_spawnattr_t attributes;
    int error = posix_spawnattr_init(&attributes);
    if (error != 0) {
        return error;
    }
    // Every disposition to its default and an empty mask: the daemon ignores SIGTERM, SIGINT,
    // and SIGHUP, which a Mac program would otherwise inherit (decision record 0025).
    sigset_t all, none;
    sigfillset(&all);
    sigemptyset(&none);
    short flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT |
                  (new_session ? POSIX_SPAWN_SETSID : POSIX_SPAWN_SETPGROUP);
    error = posix_spawnattr_setflags(&attributes, flags);
    if (error == 0) {
        error = posix_spawnattr_setsigdefault(&attributes, &all);
    }
    if (error == 0) {
        error = posix_spawnattr_setsigmask(&attributes, &none);
    }
    if (error == 0 && !new_session) {
        error = posix_spawnattr_setpgroup(&attributes, 0);
    }
    posix_spawn_file_actions_t actions;
    int actions_ready = 0;
    if (error == 0) {
        error = posix_spawn_file_actions_init(&actions);
        actions_ready = error == 0;
    }
    // With POSIX_SPAWN_CLOEXEC_DEFAULT, only the three installed here survive the exec.
    int sources[3] = {stdin_fd, stdout_fd, stderr_fd};
    for (int i = 0; error == 0 && i < 3; i++) {
        error = posix_spawn_file_actions_adddup2(&actions, sources[i], i);
    }
    if (error == 0 && working_directory != NULL) {
        error = posix_spawn_file_actions_addchdir_np(&actions, working_directory);
    }
    if (error == 0) {
        error = posix_spawn(pid, path, &actions, &attributes, argv, envp);
    }
    if (actions_ready) {
        posix_spawn_file_actions_destroy(&actions);
    }
    posix_spawnattr_destroy(&attributes);
    return error;
#else
    (void)path;
    (void)argv;
    (void)envp;
    (void)working_directory;
    (void)stdin_fd;
    (void)stdout_fd;
    (void)stderr_fd;
    (void)new_session;
    (void)pid;
    return ENOSYS;
#endif
}

int maw_process_start_time(pid_t pid, uint64_t *seconds, uint64_t *microseconds) {
#if defined(__APPLE__)
    struct kinfo_proc info;
    size_t size = sizeof info;
    int name[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    if (sysctl(name, 4, &info, &size, NULL, 0) < 0) {
        return errno;
    }
    if (size == 0) {
        return ESRCH;
    }
    *seconds = (uint64_t)info.kp_proc.p_starttime.tv_sec;
    *microseconds = (uint64_t)info.kp_proc.p_starttime.tv_usec;
    return 0;
#else
    (void)pid;
    (void)seconds;
    (void)microseconds;
    return ENOSYS;
#endif
}

// MARK: Unix sockets, peers, and descriptor passing

#include <sys/stat.h>
#include <sys/un.h>
#if defined(__linux__)
#ifndef SO_PEERPIDFD
#define SO_PEERPIDFD 77
#endif
#ifndef SYS_pidfd_send_signal
#define SYS_pidfd_send_signal 424
#endif
#endif

static int unix_address(const char *path, struct sockaddr_un *address, socklen_t *length) {
    memset(address, 0, sizeof *address);
    address->sun_family = AF_UNIX;
    size_t size = strlen(path);
    if (size == 0 || size >= sizeof address->sun_path) {
        return ENAMETOOLONG;
    }
    memcpy(address->sun_path, path, size);
    *length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + size + 1);
    return 0;
}

int maw_unix_listen(const char *path, unsigned int mode, int backlog, int *fd) {
    struct sockaddr_un address;
    socklen_t length;
    int error = unix_address(path, &address, &length);
    if (error != 0) {
        return error;
    }
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0) {
        return errno;
    }
    if (set_cloexec(listener) < 0) {
        error = errno;
        close(listener);
        return error;
    }
    // A socket file left by an earlier agent of this boot; anything else at the path stays.
    struct stat existing;
    if (lstat(path, &existing) == 0 && S_ISSOCK(existing.st_mode)) {
        unlink(path);
    }
    if (bind(listener, (struct sockaddr *)&address, length) < 0 || chmod(path, (mode_t)mode) < 0 ||
        listen(listener, backlog) < 0) {
        error = errno;
        close(listener);
        return error;
    }
    *fd = listener;
    return 0;
}

int maw_unix_connect(const char *path, int *fd) {
    struct sockaddr_un address;
    socklen_t length;
    int error = unix_address(path, &address, &length);
    if (error != 0) {
        return error;
    }
    int connection = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connection < 0) {
        return errno;
    }
    if (set_cloexec(connection) < 0) {
        error = errno;
        close(connection);
        return error;
    }
    while (connect(connection, (struct sockaddr *)&address, length) < 0) {
        if (errno == EINTR) {
            continue;
        }
        error = errno;
        close(connection);
        return error;
    }
    *fd = connection;
    return 0;
}

int maw_peer_credentials(int fd, pid_t *pid, uid_t *uid) {
#if defined(__linux__)
    struct ucred credentials;
    socklen_t size = sizeof credentials;
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) < 0) {
        return errno;
    }
    *pid = credentials.pid;
    *uid = credentials.uid;
    return 0;
#else
    (void)fd;
    (void)pid;
    (void)uid;
    return ENOSYS;
#endif
}

int maw_peer_pidfd(int fd) {
#if defined(__linux__)
    int pidfd = -1;
    socklen_t size = sizeof pidfd;
    if (getsockopt(fd, SOL_SOCKET, SO_PEERPIDFD, &pidfd, &size) < 0) {
        return -1;
    }
    return pidfd;
#else
    (void)fd;
    errno = ENOSYS;
    return -1;
#endif
}

int maw_pidfd_is_alive(int pidfd) {
#if defined(__linux__)
    return syscall(SYS_pidfd_send_signal, pidfd, 0, NULL, 0) == 0 ? 0 : errno;
#else
    (void)pidfd;
    return ENOSYS;
#endif
}

ssize_t maw_send_with_descriptors(int fd, const void *buffer, size_t count, const int *descriptors,
                                  size_t descriptor_count) {
    if (descriptor_count > MAW_MAXIMUM_PASSED_DESCRIPTORS || count == 0) {
        errno = EINVAL;
        return -1;
    }
    struct iovec vector = {(void *)buffer, count};
    union {
        char bytes[CMSG_SPACE(sizeof(int) * MAW_MAXIMUM_PASSED_DESCRIPTORS)];
        struct cmsghdr alignment;
    } control;
    memset(&control, 0, sizeof control);
    struct msghdr message;
    memset(&message, 0, sizeof message);
    message.msg_iov = &vector;
    message.msg_iovlen = 1;
    if (descriptor_count > 0) {
        message.msg_control = control.bytes;
        message.msg_controllen = (socklen_t)CMSG_SPACE(sizeof(int) * descriptor_count);
        struct cmsghdr *header = CMSG_FIRSTHDR(&message);
        header->cmsg_level = SOL_SOCKET;
        header->cmsg_type = SCM_RIGHTS;
        header->cmsg_len = (socklen_t)CMSG_LEN(sizeof(int) * descriptor_count);
        memcpy(CMSG_DATA(header), descriptors, sizeof(int) * descriptor_count);
    }
    ssize_t sent;
    do {
#if defined(__linux__)
        sent = sendmsg(fd, &message, MSG_NOSIGNAL);
#else
        sent = sendmsg(fd, &message, 0);
#endif
    } while (sent < 0 && errno == EINTR);
    return sent;
}

ssize_t maw_receive_with_descriptors(int fd, void *buffer, size_t count, int *descriptors,
                                     size_t *descriptor_count) {
    struct iovec vector = {buffer, count};
    union {
        char bytes[CMSG_SPACE(sizeof(int) * MAW_MAXIMUM_PASSED_DESCRIPTORS)];
        struct cmsghdr alignment;
    } control;
    struct msghdr message;
    memset(&message, 0, sizeof message);
    message.msg_iov = &vector;
    message.msg_iovlen = 1;
    message.msg_control = control.bytes;
    message.msg_controllen = sizeof control.bytes;
    *descriptor_count = 0;
    ssize_t received;
    do {
#if defined(__linux__)
        received = recvmsg(fd, &message, MSG_CMSG_CLOEXEC);
#else
        received = recvmsg(fd, &message, 0);
#endif
    } while (received < 0 && errno == EINTR);
    if (received < 0) {
        return received;
    }
    for (struct cmsghdr *header = CMSG_FIRSTHDR(&message); header != NULL;
         header = CMSG_NXTHDR(&message, header)) {
        if (header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS) {
            continue;
        }
        size_t arrived = (header->cmsg_len - CMSG_LEN(0)) / sizeof(int);
        int *passed = (int *)CMSG_DATA(header);
        for (size_t i = 0; i < arrived; i++) {
            if (*descriptor_count < MAW_MAXIMUM_PASSED_DESCRIPTORS) {
#if !defined(__linux__)
                set_cloexec(passed[i]);
#endif
                descriptors[(*descriptor_count)++] = passed[i];
            } else {
                close(passed[i]);
            }
        }
    }
    // A truncated control message lost descriptors; the caller treats that as an error.
    if (message.msg_flags & MSG_CTRUNC) {
        for (size_t i = 0; i < *descriptor_count; i++) {
            close(descriptors[i]);
        }
        *descriptor_count = 0;
        errno = EMSGSIZE;
        return -1;
    }
    return received;
}

extern char **environ;

char *const *maw_environment(void) {
    return environ;
}

// MARK: Child exit

int maw_open_exit_watch(pid_t pid) {
#if defined(__linux__)
    return (int)syscall(SYS_pidfd_open, pid, 0);
#elif defined(__APPLE__)
    int queue = kqueue();
    if (queue < 0) {
        return -1;
    }
    struct kevent change;
    EV_SET(&change, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    if (kevent(queue, &change, 1, NULL, 0, NULL) < 0) {
        int error = errno;
        close(queue);
        errno = error;
        return -1;
    }
    return queue;
#else
    (void)pid;
    errno = ENOSYS;
    return -1;
#endif
}

// MARK: vsock

int maw_vsock_listen(uint32_t port, int backlog) {
#if defined(__linux__)
    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_vm address;
    memset(&address, 0, sizeof address);
    address.svm_family = AF_VSOCK;
    address.svm_port = port;
    address.svm_cid = VMADDR_CID_ANY;
    if (bind(fd, (struct sockaddr *)&address, sizeof address) < 0 || listen(fd, backlog) < 0) {
        int error = errno;
        close(fd);
        errno = error;
        return -1;
    }
    return fd;
#else
    (void)port;
    (void)backlog;
    errno = ENOSYS;
    return -1;
#endif
}

int maw_vsock_accept_host(int fd, uint32_t *peer_cid) {
#if defined(__linux__)
    struct sockaddr_vm address;
    socklen_t length = sizeof address;
    memset(&address, 0, sizeof address);
    int connection = accept4(fd, (struct sockaddr *)&address, &length, SOCK_CLOEXEC);
    if (connection < 0) {
        return -1;
    }
    *peer_cid = address.svm_cid;
    if (address.svm_family != AF_VSOCK || address.svm_cid != VMADDR_CID_HOST) {
        close(connection);
        errno = EPERM;
        return -1;
    }
    return connection;
#else
    (void)fd;
    *peer_cid = 0;
    errno = ENOSYS;
    return -1;
#endif
}

int maw_vsock_socket(void) {
#if defined(__linux__)
    return socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
#else
    errno = ENOSYS;
    return -1;
#endif
}

int maw_vsock_bind(int fd, uint32_t port) {
#if defined(__linux__)
    struct sockaddr_vm address;
    memset(&address, 0, sizeof address);
    address.svm_family = AF_VSOCK;
    address.svm_port = port;
    address.svm_cid = VMADDR_CID_ANY;
    return bind(fd, (struct sockaddr *)&address, sizeof address) == 0 ? 0 : errno;
#else
    (void)fd;
    (void)port;
    return ENOSYS;
#endif
}

int maw_vsock_connect(int fd, uint32_t cid, uint32_t port) {
#if defined(__linux__)
    struct sockaddr_vm address;
    memset(&address, 0, sizeof address);
    address.svm_family = AF_VSOCK;
    address.svm_port = port;
    address.svm_cid = cid;
    // Not retried on EINTR: a repeated connect would report EALREADY. The agent's sockets
    // are non-blocking, so connect does not wait and is not interrupted.
    return connect(fd, (struct sockaddr *)&address, sizeof address) == 0 ? 0 : errno;
#else
    (void)fd;
    (void)cid;
    (void)port;
    return ENOSYS;
#endif
}

// MARK: Loopback TCP

/// Fills `address` with the loopback address of the family and `port`; returns its length.
static socklen_t maw_loopback_address(int ipv6, uint16_t port, struct sockaddr_storage *address) {
    memset(address, 0, sizeof *address);
    if (ipv6) {
        struct sockaddr_in6 *in6 = (struct sockaddr_in6 *)address;
#if defined(__APPLE__)
        in6->sin6_len = sizeof *in6;
#endif
        in6->sin6_family = AF_INET6;
        in6->sin6_port = htons(port);
        in6->sin6_addr = in6addr_loopback;
        return sizeof *in6;
    }
    struct sockaddr_in *in = (struct sockaddr_in *)address;
#if defined(__APPLE__)
    in->sin_len = sizeof *in;
#endif
    in->sin_family = AF_INET;
    in->sin_port = htons(port);
    in->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    return sizeof *in;
}

static int maw_close_preserving_errno(int fd, int error) {
    close(fd);
    return error;
}

int maw_tcp_listen_loopback(int ipv6, uint16_t port, int backlog, int reuse_address, int *fd) {
    *fd = -1;
    int socket_fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0);
    if (socket_fd < 0) {
        return errno;
    }
    // Close-on-exec and non-blocking, for the acceptor's poll. SO_REUSEPORT is never set, and
    // SO_REUSEADDR only when the caller found nothing listening on the port: with either,
    // macOS lets a bind to 127.0.0.1 succeed beside a Mac program on the wildcard address and
    // take its loopback traffic (decision 0023).
    if (fcntl(socket_fd, F_SETFD, FD_CLOEXEC) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
    int error = maw_set_nonblocking(socket_fd);
    if (error != 0) {
        return maw_close_preserving_errno(socket_fd, error);
    }
#if defined(__APPLE__)
    int one = 1;
    if (setsockopt(socket_fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
#endif
    if (ipv6) {
        int only = 1;
        if (setsockopt(socket_fd, IPPROTO_IPV6, IPV6_V6ONLY, &only, sizeof only) < 0) {
            return maw_close_preserving_errno(socket_fd, errno);
        }
    }
    if (reuse_address) {
        int reuse = 1;
        if (setsockopt(socket_fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) < 0) {
            return maw_close_preserving_errno(socket_fd, errno);
        }
    }
    struct sockaddr_storage address;
    socklen_t length = maw_loopback_address(ipv6, port, &address);
    if (bind(socket_fd, (struct sockaddr *)&address, length) < 0 || listen(socket_fd, backlog) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
    *fd = socket_fd;
    return 0;
}

int maw_tcp_accept(int listener, int *fd) {
    *fd = -1;
    int connection;
    do {
#if defined(__linux__)
        // Atomically: the agent starts session processes from other threads meanwhile.
        connection = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
#else
        connection = accept(listener, NULL, NULL);
#endif
    } while (connection < 0 && errno == EINTR);
    if (connection < 0) {
        return errno;
    }
    if (fcntl(connection, F_SETFD, FD_CLOEXEC) < 0) {
        return maw_close_preserving_errno(connection, errno);
    }
    // Accepted sockets inherit O_NONBLOCK on macOS; the relay copies with blocking calls.
    int error = maw_set_blocking(connection);
    if (error != 0) {
        return maw_close_preserving_errno(connection, error);
    }
    int one = 1;
#if defined(__APPLE__)
    setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    setsockopt(connection, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    *fd = connection;
    return 0;
}

int maw_tcp_connect_loopback(int ipv6, uint16_t port, int timeout_milliseconds, int *fd) {
    *fd = -1;
    int socket_fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0);
    if (socket_fd < 0) {
        return errno;
    }
    if (fcntl(socket_fd, F_SETFD, FD_CLOEXEC) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
    int error = maw_set_nonblocking(socket_fd);
    if (error != 0) {
        return maw_close_preserving_errno(socket_fd, error);
    }
    int one = 1;
#if defined(__APPLE__)
    setsockopt(socket_fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    struct sockaddr_storage address;
    socklen_t length = maw_loopback_address(ipv6, port, &address);
    if (connect(socket_fd, (struct sockaddr *)&address, length) < 0) {
        if (errno != EINPROGRESS) {
            return maw_close_preserving_errno(socket_fd, errno);
        }
        struct pollfd request = {.fd = socket_fd, .events = POLLOUT, .revents = 0};
        int ready;
        do {
            ready = poll(&request, 1, timeout_milliseconds);
        } while (ready < 0 && errno == EINTR);
        if (ready < 0) {
            return maw_close_preserving_errno(socket_fd, errno);
        }
        if (ready == 0) {
            return maw_close_preserving_errno(socket_fd, ETIMEDOUT);
        }
        int pending = 0;
        socklen_t pending_length = sizeof pending;
        if (getsockopt(socket_fd, SOL_SOCKET, SO_ERROR, &pending, &pending_length) < 0) {
            return maw_close_preserving_errno(socket_fd, errno);
        }
        if (pending != 0) {
            return maw_close_preserving_errno(socket_fd, pending);
        }
    }
    error = maw_set_blocking(socket_fd);
    if (error != 0) {
        return maw_close_preserving_errno(socket_fd, error);
    }
    setsockopt(socket_fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    *fd = socket_fd;
    return 0;
}

int maw_tcp_probe_loopback(int ipv6, uint16_t port, int timeout_milliseconds) {
    int fd;
    int error = maw_tcp_connect_loopback(ipv6, port, timeout_milliseconds, &fd);
    if (error == 0) {
        close(fd);
    }
    return error;
}

int maw_set_reset_on_close(int fd) {
    struct linger linger = {.l_onoff = 1, .l_linger = 0};
    return setsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, sizeof linger) == 0 ? 0 : errno;
}

int maw_socket_option(int fd, int level, int name, int *value) {
    socklen_t length = sizeof *value;
    return getsockopt(fd, level, name, value, &length) == 0 ? 0 : errno;
}

int maw_unsent_bytes(int fd) {
#if defined(__linux__)
    // SIOCOUTQ has the value of TIOCOUTQ (linux/sockios.h), which <sys/ioctl.h> defines.
    int value = 0;
    return ioctl(fd, TIOCOUTQ, &value) == 0 ? value : -1;
#else
    (void)fd;
    errno = ENOTSUP;
    return -1;
#endif
}

int maw_readable_bytes(int fd) {
    int value = 0;
    return ioctl(fd, FIONREAD, &value) == 0 ? value : -1;
}

// MARK: Socket diagnostics

#if defined(__linux__)
// linux/netlink.h is not in the Static Linux SDK's sysroot; these are its stable values.
#ifndef AF_NETLINK
#define AF_NETLINK 16
#endif
#define MAW_NETLINK_SOCK_DIAG 4
struct maw_sockaddr_nl {
    unsigned short nl_family;
    unsigned short nl_pad;
    uint32_t nl_pid;
    uint32_t nl_groups;
};
#endif

int maw_socket_diagnostics_open(void) {
#if defined(__linux__)
    return socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC, MAW_NETLINK_SOCK_DIAG);
#else
    errno = ENOSYS;
    return -1;
#endif
}

int maw_socket_diagnostics_send(int fd, const void *request, size_t count) {
#if defined(__linux__)
    struct maw_sockaddr_nl kernel;
    memset(&kernel, 0, sizeof kernel);
    kernel.nl_family = AF_NETLINK;
    ssize_t sent;
    do {
        sent = sendto(fd, request, count, 0, (struct sockaddr *)&kernel, sizeof kernel);
    } while (sent < 0 && errno == EINTR);
    if (sent < 0) {
        return errno;
    }
    return (size_t)sent == count ? 0 : EMSGSIZE;
#else
    (void)fd;
    (void)request;
    (void)count;
    return ENOSYS;
#endif
}

int maw_socket_error(int fd, int *error) {
    socklen_t length = sizeof *error;
    return getsockopt(fd, SOL_SOCKET, SO_ERROR, error, &length) == 0 ? 0 : errno;
}

int maw_openat(int directory, const char *path, int flags, int *fd) {
    int result;
    do {
        result = openat(directory, path, flags);
    } while (result < 0 && errno == EINTR);
    if (result < 0) {
        return errno;
    }
    *fd = result;
    return 0;
}

int maw_create_at(int directory, const char *name, mode_t mode, int *fd) {
    int result;
    do {
        result = openat(directory, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode);
    } while (result < 0 && errno == EINTR);
    if (result < 0) {
        return errno;
    }
    *fd = result;
    return 0;
}

int maw_allocate(int fd, int64_t size) {
#if defined(__linux__)
    int result;
    do {
        result = fallocate(fd, 0, 0, size);
    } while (result < 0 && errno == EINTR);
    return result == 0 ? 0 : errno;
#else
    (void)fd;
    (void)size;
    return ENOSYS;
#endif
}

int maw_swap_on(int fd) {
#if defined(__linux__)
    char path[64];
    snprintf(path, sizeof path, "/proc/self/fd/%d", fd);
    return swapon(path, SWAP_FLAG_DISCARD) == 0 ? 0 : errno;
#else
    (void)fd;
    return ENOSYS;
#endif
}

int64_t maw_wall_clock(void) {
    struct timespec now = {0};
    clock_gettime(CLOCK_REALTIME, &now);
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

int maw_set_wall_clock(int64_t nanoseconds) {
    struct timespec time = {.tv_sec = nanoseconds / 1000000000,
                            .tv_nsec = nanoseconds % 1000000000};
    return clock_settime(CLOCK_REALTIME, &time) == 0 ? 0 : errno;
}

int maw_clear_clock_correction(void) {
#if defined(__linux__)
    struct timex adjustment = {
        .modes = ADJ_FREQUENCY | ADJ_OFFSET | ADJ_STATUS, .freq = 0, .offset = 0,
        .status = STA_UNSYNC};
    return adjtimex(&adjustment) == -1 ? errno : 0;
#else
    return ENOSYS;
#endif
}

int maw_is_locked(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        return errno == ENOENT ? 0 : -errno;
    }
    struct flock lock = {.l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = 0, .l_len = 0};
    int result = fcntl(fd, F_GETLK, &lock) == 0 ? lock.l_type != F_UNLCK : -errno;
    close(fd);
    return result;
}

static int mount_virtiofs(const char *tag, int directory, const char *options,
                          unsigned long flags) {
#if defined(__linux__)
    char target[64];
    int length = snprintf(target, sizeof target, "/proc/self/fd/%d", directory);
    if (length < 0 || (size_t)length >= sizeof target) {
        return EINVAL;
    }
    return mount(tag, target, "virtiofs", flags, options) == 0 ? 0 : errno;
#else
    (void)tag;
    (void)directory;
    (void)options;
    (void)flags;
    return ENOSYS;
#endif
}

int maw_mount_virtiofs(const char *tag, int directory, const char *options) {
#if defined(__linux__)
    return mount_virtiofs(tag, directory, options, MS_NOSUID | MS_NODEV);
#else
    return mount_virtiofs(tag, directory, options, 0);
#endif
}

int maw_mount_virtiofs_read_only(const char *tag, int directory, const char *options) {
#if defined(__linux__)
    return mount_virtiofs(tag, directory, options, MS_RDONLY | MS_NOSUID | MS_NODEV);
#else
    return mount_virtiofs(tag, directory, options, 0);
#endif
}

// MARK: DNS in the guest

#if defined(__linux__)
#include <net/if.h>
#include <spawn.h>
#include <sys/inotify.h>

// linux/rtnetlink.h is not in the sysroot either; these are its stable values and layouts.
#define MAW_NETLINK_ROUTE 0
#define MAW_RTM_NEWLINK 16
#define MAW_RTM_NEWADDR 20
#define MAW_NLMSG_ERROR 2
#define MAW_NLM_F_REQUEST 0x1
#define MAW_NLM_F_ACK 0x4
#define MAW_NLM_F_CREATE 0x400
#define MAW_NLM_F_EXCL 0x200
#define MAW_IFA_ADDRESS 1
#define MAW_IFA_LOCAL 2
#define MAW_RT_SCOPE_UNIVERSE 0
#define MAW_IFLA_IFNAME 3
#define MAW_IFLA_LINKINFO 18
#define MAW_IFLA_INFO_KIND 1
#define MAW_IFF_UP 0x1

struct maw_nlmsghdr {
    uint32_t nlmsg_len;
    uint16_t nlmsg_type;
    uint16_t nlmsg_flags;
    uint32_t nlmsg_seq;
    uint32_t nlmsg_pid;
};
struct maw_ifaddrmsg {
    uint8_t ifa_family;
    uint8_t ifa_prefixlen;
    uint8_t ifa_flags;
    uint8_t ifa_scope;
    uint32_t ifa_index;
};
struct maw_ifinfomsg {
    uint8_t ifi_family;
    uint8_t ifi_pad;
    uint16_t ifi_type;
    int32_t ifi_index;
    uint32_t ifi_flags;
    uint32_t ifi_change;
};
struct maw_rtattr {
    uint16_t rta_len;
    uint16_t rta_type;
};

/// Sends one rtnetlink request and reads its acknowledgement. Returns 0, also for EEXIST, or
/// an errno value.
static int maw_netlink_request(const void *request, size_t length) {
    int fd = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC, MAW_NETLINK_ROUTE);
    if (fd < 0) {
        return errno;
    }
    struct maw_sockaddr_nl kernel;
    memset(&kernel, 0, sizeof kernel);
    kernel.nl_family = AF_NETLINK;
    ssize_t sent;
    do {
        sent = sendto(fd, request, length, 0, (struct sockaddr *)&kernel, sizeof kernel);
    } while (sent < 0 && errno == EINTR);
    if (sent < 0) {
        return maw_close_preserving_errno(fd, errno);
    }
    // The acknowledgement: NLMSG_ERROR with 0, or with the negative errno value.
    union {
        struct maw_nlmsghdr header;
        uint8_t bytes[512];
    } reply;
    ssize_t received;
    do {
        received = recv(fd, &reply, sizeof reply, 0);
    } while (received < 0 && errno == EINTR);
    if (received < 0) {
        return maw_close_preserving_errno(fd, errno);
    }
    close(fd);
    if ((size_t)received < sizeof(struct maw_nlmsghdr) + sizeof(int32_t) ||
        reply.header.nlmsg_type != MAW_NLMSG_ERROR) {
        return EPROTO;
    }
    int32_t error;
    memcpy(&error, reply.bytes + sizeof(struct maw_nlmsghdr), sizeof error);
    return error == 0 || error == -EEXIST ? 0 : -error;
}
#endif

int maw_add_dummy_link_address(const char *name, const uint8_t address[4]) {
#if defined(__linux__)
    size_t name_length = strlen(name);
    if (name_length == 0 || name_length > 15) {
        return EINVAL;
    }
    // The link: created if it is missing, and up. A dummy link has carrier once it is up.
    struct {
        struct maw_nlmsghdr header;
        struct maw_ifinfomsg message;
        struct maw_rtattr name;
        char name_bytes[16];
        struct maw_rtattr info;
        struct maw_rtattr kind;
        char kind_bytes[8];
    } create;
    memset(&create, 0, sizeof create);
    create.header.nlmsg_len = sizeof create;
    create.header.nlmsg_type = MAW_RTM_NEWLINK;
    create.header.nlmsg_flags = MAW_NLM_F_REQUEST | MAW_NLM_F_ACK | MAW_NLM_F_CREATE;
    create.header.nlmsg_seq = 1;
    create.message.ifi_flags = MAW_IFF_UP;
    create.message.ifi_change = MAW_IFF_UP;
    create.name.rta_len = sizeof create.name + sizeof create.name_bytes;
    create.name.rta_type = MAW_IFLA_IFNAME;
    memcpy(create.name_bytes, name, name_length);
    create.info.rta_len = sizeof create.info + sizeof create.kind + sizeof create.kind_bytes;
    create.info.rta_type = MAW_IFLA_LINKINFO;
    create.kind.rta_len = sizeof create.kind + sizeof "dummy";
    create.kind.rta_type = MAW_IFLA_INFO_KIND;
    memcpy(create.kind_bytes, "dummy", sizeof "dummy");
    int error = maw_netlink_request(&create, sizeof create);
    if (error != 0) {
        return error;
    }
    unsigned index = if_nametoindex(name);
    if (index == 0) {
        return errno != 0 ? errno : ENODEV;
    }

    struct {
        struct maw_nlmsghdr header;
        struct maw_ifaddrmsg message;
        struct maw_rtattr local;
        uint8_t local_address[4];
        struct maw_rtattr address;
        uint8_t address_address[4];
    } add;
    memset(&add, 0, sizeof add);
    add.header.nlmsg_len = sizeof add;
    add.header.nlmsg_type = MAW_RTM_NEWADDR;
    add.header.nlmsg_flags = MAW_NLM_F_REQUEST | MAW_NLM_F_ACK | MAW_NLM_F_CREATE | MAW_NLM_F_EXCL;
    add.header.nlmsg_seq = 2;
    add.message.ifa_family = AF_INET;
    add.message.ifa_prefixlen = 32;
    // Global scope, `ip addr add`'s default: a container's network namespace reaches it, and
    // systemd-resolved counts the link as routable (docs/decisions/0024-dns-through-the-mac.md).
    add.message.ifa_scope = MAW_RT_SCOPE_UNIVERSE;
    add.message.ifa_index = index;
    add.local.rta_len = sizeof add.local + 4;
    add.local.rta_type = MAW_IFA_LOCAL;
    memcpy(add.local_address, address, 4);
    add.address.rta_len = sizeof add.address + 4;
    add.address.rta_type = MAW_IFA_ADDRESS;
    memcpy(add.address_address, address, 4);
    return maw_netlink_request(&add, sizeof add);
#else
    (void)name;
    (void)address;
    return ENOSYS;
#endif
}

int maw_inet4_bind(int stream, const uint8_t address[4], uint16_t port, int backlog, int *fd) {
    *fd = -1;
    int type = stream ? SOCK_STREAM : SOCK_DGRAM;
#if defined(__linux__)
    // Atomically: the agent starts session processes from other threads meanwhile.
    type |= SOCK_CLOEXEC;
#endif
    int socket_fd = socket(AF_INET, type, 0);
    if (socket_fd < 0) {
        return errno;
    }
    if (fcntl(socket_fd, F_SETFD, FD_CLOEXEC) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
    int error = maw_set_nonblocking(socket_fd);
    if (error != 0) {
        return maw_close_preserving_errno(socket_fd, error);
    }
    // SO_REUSEADDR, so that a restarted agent binds beside its earlier connections in
    // TIME_WAIT, and a program's UDP socket on the wildcard address with SO_REUSEADDR can
    // bind beside this one (docs/decisions/0024-dns-through-the-mac.md).
    int one = 1;
    if (setsockopt(socket_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
#if defined(__APPLE__)
    if (setsockopt(socket_fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
#endif
    struct sockaddr_in in;
    memset(&in, 0, sizeof in);
#if defined(__APPLE__)
    in.sin_len = sizeof in;
#endif
    in.sin_family = AF_INET;
    in.sin_port = htons(port);
    memcpy(&in.sin_addr, address, 4);
    if (bind(socket_fd, (struct sockaddr *)&in, sizeof in) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
    if (stream && listen(socket_fd, backlog) < 0) {
        return maw_close_preserving_errno(socket_fd, errno);
    }
    *fd = socket_fd;
    return 0;
}

ssize_t maw_datagram_receive(int fd, void *buffer, size_t size,
                             struct sockaddr_storage *peer, socklen_t *peer_length) {
    *peer_length = sizeof *peer;
    ssize_t received;
    do {
#if defined(__linux__)
        received = recvfrom(fd, buffer, size, MSG_TRUNC, (struct sockaddr *)peer, peer_length);
#else
        received = recvfrom(fd, buffer, size, 0, (struct sockaddr *)peer, peer_length);
#endif
    } while (received < 0 && errno == EINTR);
    return received;
}

ssize_t maw_datagram_send(int fd, const void *buffer, size_t size,
                          const struct sockaddr_storage *peer, socklen_t peer_length) {
    ssize_t sent;
    do {
        sent = sendto(fd, buffer, size, 0, (const struct sockaddr *)peer, peer_length);
    } while (sent < 0 && errno == EINTR);
    return sent;
}

int maw_inotify_open(void) {
#if defined(__linux__)
    return inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
#else
    errno = ENOSYS;
    return -1;
#endif
}

int maw_inotify_watch(int fd, const char *path) {
#if defined(__linux__)
    uint32_t mask = IN_CREATE | IN_CLOSE_WRITE | IN_MOVED_TO | IN_MOVED_FROM | IN_DELETE;
    return inotify_add_watch(fd, path, mask) < 0 ? errno : 0;
#else
    (void)fd;
    (void)path;
    return ENOSYS;
#endif
}

int maw_run_quietly(char *const argv[], int *status) {
#if defined(__linux__)
    posix_spawn_file_actions_t actions;
    int error = posix_spawn_file_actions_init(&actions);
    if (error != 0) {
        return error;
    }
    for (int stream = 0; stream <= 2; stream++) {
        error = posix_spawn_file_actions_addopen(
            &actions, stream, "/dev/null", stream == 0 ? O_RDONLY : O_WRONLY, 0);
        if (error != 0) {
            posix_spawn_file_actions_destroy(&actions);
            return error;
        }
    }
    char *environment[] = {NULL};
    pid_t pid;
    error = posix_spawn(&pid, argv[0], &actions, NULL, argv, environment);
    posix_spawn_file_actions_destroy(&actions);
    if (error != 0) {
        return error;
    }
    pid_t waited;
    do {
        waited = waitpid(pid, status, 0);
    } while (waited < 0 && errno == EINTR);
    return waited < 0 ? errno : 0;
#else
    (void)argv;
    (void)status;
    return ENOSYS;
#endif
}
