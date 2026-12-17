#ifndef CONTEXTPORT_TERMINAL_LAUNCH_PROTOCOL_H
#define CONTEXTPORT_TERMINAL_LAUNCH_PROTOCOL_H

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>

typedef enum {
    CP_TL_STAGE_NONE = 0,
    CP_TL_STAGE_EXEC_ATTEMPT = 1,
    CP_TL_STAGE_PROTOCOL = 2,
    CP_TL_STAGE_SESSION = 3,
    CP_TL_STAGE_CONTROLLING_TTY = 4,
    CP_TL_STAGE_FOREGROUND_TTY = 5,
    CP_TL_STAGE_CHDIR = 6,
    CP_TL_STAGE_EXEC = 7,
    CP_TL_STAGE_STATUS_FD = 8
} CPTerminalLaunchStage;

typedef struct {
    int32_t stage;
    int32_t error;
    int32_t candidate_index;
} CPTerminalLaunchStatus;

static inline const char *CPTerminalLaunchStageName(int stage) {
    switch (stage) {
        case CP_TL_STAGE_EXEC_ATTEMPT: return "exec attempt";
        case CP_TL_STAGE_PROTOCOL: return "launcher arguments";
        case CP_TL_STAGE_SESSION: return "setsid";
        case CP_TL_STAGE_CONTROLLING_TTY: return "TIOCSCTTY";
        case CP_TL_STAGE_FOREGROUND_TTY: return "tcsetpgrp";
        case CP_TL_STAGE_CHDIR: return "chdir";
        case CP_TL_STAGE_EXEC: return "execv";
        case CP_TL_STAGE_STATUS_FD: return "launch status pipe";
        default: return "launch status";
    }
}

static inline int CPCreateTerminalLaunchPipe(int fds[2], int *child_fd,
                                             const int *other_fds, size_t other_count) {
    fds[0] = fds[1] = -1;
    if (pipe(fds) != 0) return errno;
    int rc = 0;
    if (fcntl(fds[0], F_SETFL, O_NONBLOCK) < 0 ||
        fcntl(fds[0], F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(fds[1], F_SETFD, FD_CLOEXEC) < 0) {
        rc = errno;
    }
    int maximum = STDERR_FILENO;
    for (size_t i = 0; !rc && i < other_count; ++i)
        if (other_fds[i] > maximum) maximum = other_fds[i];
    if (!rc) {
        if (fds[0] > maximum) maximum = fds[0];
        if (fds[1] > maximum) maximum = fds[1];
        long limit = sysconf(_SC_OPEN_MAX);
        if (maximum >= INT32_MAX - 1 || (limit > 0 && maximum + 1 >= limit))
            rc = EMFILE;
        else
            *child_fd = maximum + 1;
    }
    if (rc) {
        close(fds[0]);
        close(fds[1]);
        fds[0] = fds[1] = -1;
    }
    return rc;
}

static inline int CPReadTerminalLaunchStatus(int fd, CPTerminalLaunchStatus *result,
                                              int timeout_ms) {
    unsigned char partial[sizeof(CPTerminalLaunchStatus)];
    size_t partial_length = 0;
    int have_status = 0;
    memset(result, 0, sizeof(*result));
    struct pollfd descriptor = {.fd = fd, .events = POLLIN | POLLHUP | POLLERR, .revents = 0};
    for (;;) {
        int ready;
        do {
            ready = poll(&descriptor, 1, timeout_ms);
        } while (ready < 0 && errno == EINTR);
        if (ready == 0) return ETIMEDOUT;
        if (ready < 0) return errno;
        unsigned char buffer[128];
        for (;;) {
            ssize_t count = read(fd, buffer, sizeof(buffer));
            if (count > 0) {
                for (ssize_t i = 0; i < count; ++i) {
                    partial[partial_length++] = buffer[i];
                    if (partial_length == sizeof(*result)) {
                        memcpy(result, partial, sizeof(*result));
                        partial_length = 0;
                        have_status = 1;
                    }
                }
                continue;
            }
            if (count == 0) {
                if (partial_length || !have_status) return EPROTO;
                if (result->stage == CP_TL_STAGE_EXEC_ATTEMPT && result->error == 0)
                    return 0;
                return result->error > 0 ? result->error : EPROTO;
            }
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            return errno;
        }
    }
}

#endif
