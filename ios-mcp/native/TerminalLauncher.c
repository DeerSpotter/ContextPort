#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

static int failure(const char *step) {
    int code = errno;
    fprintf(stderr, "ContextPort: %s: %s (errno %d)\n", step, strerror(code), code);
    return 127;
}

int main(int argc, char **argv) {
    if (argc != 3 || !isatty(STDIN_FILENO)) return 64;
    if (setsid() < 0) return failure("setsid");
    if (ioctl(STDIN_FILENO, TIOCSCTTY, 0) < 0) return failure("TIOCSCTTY");
    if (tcsetpgrp(STDIN_FILENO, getpgrp()) < 0) return failure("tcsetpgrp");
    if (chdir(argv[1]))
        return failure("chdir");
    char *args[] = {argv[2], "-i", NULL};
    execv(argv[2], args);
    return failure(argv[2]);
}
