#import "Embedded.h"
#import <stdlib.h>
#import <fcntl.h>
#import <unistd.h>
#import <spawn.h>
#import <sys/ioctl.h>
#import <termios.h>
#import <errno.h>
#import <string.h>

static NSDictionary *CPPTYError(NSString *stage, int code) {
    return @{@"error": [NSString stringWithFormat:@"%@: %s (errno %d)", stage, strerror(code), code]};
}

int CPResizeFishTerminal(int fd, int cols, int rows) {
    struct winsize size = {0};
    size.ws_col = (unsigned short)MAX(1, MIN(cols, 1024));
    size.ws_row = (unsigned short)MAX(1, MIN(rows, 1024));
    return ioctl(fd, TIOCSWINSZ, &size) == 0 ? 0 : errno;
}

NSDictionary<NSString *, id> *CPStartFishTerminal(NSString *root, NSString *home, int cols, int rows) {
    NSString *fish = [root stringByAppendingPathComponent:@"bin/fish"];
    if (access(fish.fileSystemRepresentation, X_OK) != 0) return CPPTYError(@"Fish executable access", errno);
    int master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master < 0) return CPPTYError(@"posix_openpt", errno);
    if (grantpt(master) < 0 || unlockpt(master) < 0) {
        int code = errno; close(master); return CPPTYError(@"grantpt/unlockpt", code);
    }
    char *slaveName = ptsname(master);
    if (!slaveName) { int code = errno ?: EIO; close(master); return CPPTYError(@"ptsname", code); }
    NSString *slavePath = [NSString stringWithUTF8String:slaveName];
    if (!slavePath) { close(master); return CPPTYError(@"PTY slave path", EINVAL); }
    int slave = open(slavePath.fileSystemRepresentation, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave < 0) { int code = errno; close(master); return CPPTYError(@"open PTY slave", code); }
    int rc = CPResizeFishTerminal(slave, cols, rows);
    if (!rc && fcntl(master, F_SETFL, O_NONBLOCK) < 0) rc = errno;
    if (rc) { close(slave); close(master); return CPPTYError(@"configure PTY", rc); }

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    rc = posix_spawn_file_actions_init(&actions);
    if (rc) { close(slave); close(master); return CPPTYError(@"spawn actions", rc); }
    rc = posix_spawnattr_init(&attr);
    if (rc) {
        posix_spawn_file_actions_destroy(&actions); close(slave); close(master);
        return CPPTYError(@"spawn attributes", rc);
    }
    // Ordinary process launch, with an independent session when supported.
    // No persona attributes, private entitlements, fork, or privileged service.
#ifdef POSIX_SPAWN_SETSID
    rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);
#else
    rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    if (!rc) rc = posix_spawnattr_setpgroup(&attr, 0);
#endif
    if (!rc) rc = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, slavePath.fileSystemRepresentation, O_RDWR, 0);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, master);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, slave);

    NSString *path = [NSString stringWithFormat:@"PATH=%@/bin:%@/usr/bin:%@/usr/sbin:/usr/bin:/bin", root, root, root];
    NSString *homeEnv = [@"HOME=" stringByAppendingString:home];
    NSString *tmpEnv = [@"TMPDIR=" stringByAppendingString:NSTemporaryDirectory()];
    NSString *termInfo = [@"TERMINFO=" stringByAppendingString:[root stringByAppendingPathComponent:@"share/terminfo"]];
    char *args[] = {(char *)fish.fileSystemRepresentation, "-i", "-C", "cd \"$HOME\"", NULL};
    char *env[] = {(char *)path.UTF8String, (char *)homeEnv.UTF8String, (char *)tmpEnv.UTF8String, (char *)termInfo.UTF8String,
                   "TERM=xterm-256color", "LANG=en_US.UTF-8", NULL};
    pid_t child = -1;
    if (!rc) rc = posix_spawn(&child, fish.fileSystemRepresentation, &actions, &attr, args, env);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close(slave);
    if (rc) { close(master); return CPPTYError(@"Fish posix_spawn", rc); }
    return @{@"fd": @(master), @"pid": @(child)};
}
