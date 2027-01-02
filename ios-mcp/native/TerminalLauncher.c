#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

#include "TerminalLaunchProtocol.h"

#define CP_MAX_CANDIDATES 16

static int write_status(int fd, CPTerminalLaunchStatus status) {
    const unsigned char *bytes = (const unsigned char *)&status;
    size_t remaining = sizeof(status);
    while (remaining) {
        ssize_t count = write(fd, bytes, remaining);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return errno ? errno : EIO;
        bytes += count;
        remaining -= (size_t)count;
    }
    return 0;
}

static int failure(int status_fd, int stage, int code, int candidate_index) {
    CPTerminalLaunchStatus status = {
        .stage = stage, .error = code, .candidate_index = candidate_index
    };
    if (status_fd >= 0) (void)write_status(status_fd, status);
    fprintf(stderr, "ContextPort terminal: %s: %s (errno %d)\n",
            CPTerminalLaunchStageName(stage), strerror(code), code);
    return 127;
}

static int parse_integer(const char *text, int minimum, int maximum, int *value) {
    if (!text || !*text) return EINVAL;
    errno = 0;
    char *end = NULL;
    long parsed = strtol(text, &end, 10);
    if (errno || !end || *end || parsed < minimum || parsed > maximum) return EINVAL;
    *value = (int)parsed;
    return 0;
}

static int execute(char *directory, int status_fd, char **candidates, int candidate_count,
                   char **arguments, int interactive) {
    if (status_fd >= 0 && fcntl(status_fd, F_SETFD, FD_CLOEXEC) < 0)
        return failure(status_fd, CP_TL_STAGE_STATUS_FD, errno, -1);
    if (interactive) {
        if (!isatty(STDIN_FILENO))
            return failure(status_fd, CP_TL_STAGE_PROTOCOL, ENOTTY, -1);
        if (setsid() < 0)
            return failure(status_fd, CP_TL_STAGE_SESSION, errno, -1);
        if (ioctl(STDIN_FILENO, TIOCSCTTY, 0) < 0)
            return failure(status_fd, CP_TL_STAGE_CONTROLLING_TTY, errno, -1);
        if (tcsetpgrp(STDIN_FILENO, getpgrp()) < 0)
            return failure(status_fd, CP_TL_STAGE_FOREGROUND_TTY, errno, -1);
    }
    if (chdir(directory) != 0)
        return failure(status_fd, CP_TL_STAGE_CHDIR, errno, -1);

    for (int index = 0; index < candidate_count; ++index) {
        CPTerminalLaunchStatus attempt = {
            .stage = CP_TL_STAGE_EXEC_ATTEMPT, .error = 0, .candidate_index = index
        };
        int status_error = status_fd >= 0 ? write_status(status_fd, attempt) : 0;
        if (status_error)
            return failure(status_fd, CP_TL_STAGE_STATUS_FD, status_error, index);
        arguments[0] = candidates[index];
        execv(candidates[index], arguments);
        int code = errno ? errno : EIO;
        fprintf(stderr, "ContextPort terminal: execv %s: %s (errno %d)\n",
                candidates[index], strerror(code), code);
        CPTerminalLaunchStatus failed = {
            .stage = CP_TL_STAGE_EXEC, .error = code, .candidate_index = index
        };
        status_error = status_fd >= 0 ? write_status(status_fd, failed) : 0;
        if (status_error)
            return failure(status_fd, CP_TL_STAGE_STATUS_FD, status_error, index);
    }
    return 127;
}

int main(int argc, char **argv) {
    if (argc >= 5 && strcmp(argv[1], "--exec-search") == 0) {
        int status_fd = -1, candidate_count = 0;
        if (parse_integer(argv[3], 3, INT_MAX, &status_fd) ||
            parse_integer(argv[4], 1, CP_MAX_CANDIDATES, &candidate_count)) {
            fprintf(stderr, "ContextPort terminal: invalid launcher arguments\n");
            return 64;
        }
        int separator = 5 + candidate_count;
        if (separator + 1 >= argc || strcmp(argv[separator], "--") != 0) {
            (void)failure(status_fd, CP_TL_STAGE_PROTOCOL, EINVAL, -1);
            return 64;
        }
        char *candidates[CP_MAX_CANDIDATES];
        for (int i = 0; i < candidate_count; ++i) candidates[i] = argv[5 + i];
        return execute(argv[2], status_fd, candidates, candidate_count,
                       &argv[separator + 1], 0);
    }
    if (argc >= 6 && strcmp(argv[1], "--pty") == 0) {
        int status_fd = -1;
        if (parse_integer(argv[3], 3, INT_MAX, &status_fd)) {
            fprintf(stderr, "ContextPort terminal: invalid PTY launcher arguments\n");
            return 64;
        }
        char *candidate[] = {argv[4]};
        return execute(argv[2], status_fd, candidate, 1, &argv[5], 1);
    }
    // Preserve the original PTY invocation used by existing callers:
    // ContextPortTerminal <working-directory> <program> [arguments...].
    if (argc >= 3 && argv[1][0] == '/' && argv[2][0] == '/') {
        char *candidate[] = {argv[2]};
        return execute(argv[1], -1, candidate, 1, &argv[2], 1);
    }
    fprintf(stderr, "ContextPort terminal: invalid launcher mode\n");
    return 64;
}
