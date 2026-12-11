#import "Embedded.h"
#import <stdlib.h>
#import <fcntl.h>
#import <unistd.h>
#import <spawn.h>
#import <signal.h>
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

static NSDictionary<NSString *, id> *CPStartLocalPTY(NSString *root, NSString *home, NSString *shell, BOOL fish, int cols, int rows) {
    if (access(shell.fileSystemRepresentation, X_OK) != 0) return CPPTYError([@"Shell access: " stringByAppendingString:shell], errno);
    NSString *launcher = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"helpers/ContextPortTerminal"];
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
    // The launcher must not already lead a process group when it calls setsid.
    sigset_t empty, defaults;
    sigemptyset(&empty);
    sigfillset(&defaults);
    sigdelset(&defaults, SIGKILL);
    sigdelset(&defaults, SIGSTOP);
    rc = posix_spawnattr_setsigmask(&attr, &empty);
    if (!rc) rc = posix_spawnattr_setsigdefault(&attr, &defaults);
    short flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    if (!rc) rc = posix_spawnattr_setflags(&attr, flags);
    for (int fd = 0; !rc && fd <= STDERR_FILENO; ++fd)
        rc = posix_spawn_file_actions_adddup2(&actions, slave, fd);
    if (!rc && slave > STDERR_FILENO) rc = posix_spawn_file_actions_addclose(&actions, slave);
    if (!rc && master > STDERR_FILENO) rc = posix_spawn_file_actions_addclose(&actions, master);

    NSString *path = fish ? [NSString stringWithFormat:@"PATH=%@/bin:%@/usr/bin:%@/usr/sbin:/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin", root, root, root] : @"PATH=/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/var/jb/sbin:/usr/bin:/bin:/usr/sbin:/sbin";
    NSString *homeEnv = [@"HOME=" stringByAppendingString:home];
    NSString *tmpEnv = [@"TMPDIR=" stringByAppendingString:NSTemporaryDirectory()];
    NSString *termInfo = [@"TERMINFO=" stringByAppendingString:[root stringByAppendingPathComponent:@"share/terminfo"]];
    NSString *shellEnv = [@"SHELL=" stringByAppendingString:shell];
    char *args[] = {(char *)launcher.fileSystemRepresentation, (char *)home.fileSystemRepresentation,
                    (char *)shell.fileSystemRepresentation, NULL};
    char *env[] = {(char *)path.UTF8String, (char *)homeEnv.UTF8String, (char *)tmpEnv.UTF8String, (char *)shellEnv.UTF8String,
                   "TERM=xterm-256color", "LANG=en_US.UTF-8", fish ? (char *)termInfo.UTF8String : NULL, NULL};
    pid_t child = -1;
    NSString *stage = @"Configure PTY spawn attributes or file actions";
    if (!rc) {
        stage = [NSString stringWithFormat:@"Spawn %@ for %@", launcher, shell];
        rc = posix_spawn(&child, launcher.fileSystemRepresentation, &actions, &attr, args, env);
    }
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close(slave);
    if (rc) { close(master); return CPPTYError(stage, rc); }
    return @{@"fd": @(master), @"pid": @(child)};
}

NSDictionary<NSString *, id> *CPStartFishTerminal(NSString *root, NSString *home, int cols, int rows) {
    return CPStartLocalPTY(root, home, [root stringByAppendingPathComponent:@"bin/fish"], YES, cols, rows);
}

// A locally selected ordinary ZSH session; authentication remains in the terminal.
NSDictionary<NSString *, id> *CPStartRootlessZshTerminal(int cols, int rows) {
    return CPStartLocalPTY(@"/var/jb", @"/var/jb/var/mobile", @"/var/jb/usr/bin/zsh", NO, cols, rows);
}
