#import "Embedded.h"
#import "../../ios-mcp/native/TerminalLaunchProtocol.h"
#import <stdlib.h>
#import <fcntl.h>
#import <unistd.h>
#import <spawn.h>
#import <signal.h>
#import <sys/ioctl.h>
#import <termios.h>
#import <errno.h>
#import <string.h>
#import <sys/wait.h>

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
    if (!shell.length || ![shell hasPrefix:@"/"] || !home.length || ![home hasPrefix:@"/"])
        return CPPTYError(@"Validate terminal path", EINVAL);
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

    int occupied[] = {master, slave};
    int launchStatus[2] = {-1, -1};
    int statusFD = -1;
    rc = CPCreateTerminalLaunchPipe(launchStatus, &statusFD, occupied,
                                    sizeof(occupied) / sizeof(occupied[0]));
    if (rc) { close(slave); close(master); return CPPTYError(@"create terminal launch-status pipe", rc); }

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    rc = posix_spawn_file_actions_init(&actions);
    if (rc) {
        close(launchStatus[0]); close(launchStatus[1]); close(slave); close(master);
        return CPPTYError(@"spawn actions", rc);
    }
    rc = posix_spawnattr_init(&attr);
    if (rc) {
        posix_spawn_file_actions_destroy(&actions);
        close(launchStatus[0]); close(launchStatus[1]); close(slave); close(master);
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
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, launchStatus[0]);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, launchStatus[1], statusFD);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, launchStatus[1]);

    NSString *path = fish ? [NSString stringWithFormat:@"PATH=%@/bin:%@/usr/bin:%@/usr/sbin:/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin", root, root, root] : @"PATH=/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/var/jb/sbin:/usr/bin:/bin:/usr/sbin:/sbin";
    NSString *homeEnv = [@"HOME=" stringByAppendingString:home];
    NSString *tmpEnv = [@"TMPDIR=" stringByAppendingString:CPContextPortTemporaryPath()];
    NSString *termInfo = [@"TERMINFO=" stringByAppendingString:[root stringByAppendingPathComponent:@"share/terminfo"]];
    NSString *shellEnv = [@"SHELL=" stringByAppendingString:shell];
    NSString *statusString = [NSString stringWithFormat:@"%d", statusFD];
    char *args[] = {(char *)launcher.fileSystemRepresentation, "--pty", (char *)home.fileSystemRepresentation,
                    (char *)statusString.UTF8String, (char *)shell.fileSystemRepresentation,
                    (char *)shell.fileSystemRepresentation, "-i", NULL};
    char *env[] = {(char *)path.UTF8String, (char *)homeEnv.UTF8String, (char *)tmpEnv.UTF8String, (char *)shellEnv.UTF8String,
                   "TERM=xterm-256color", "LANG=en_US.UTF-8", fish ? (char *)termInfo.UTF8String : NULL, NULL};
    pid_t child = -1;
    NSString *stage = @"Configure PTY helper spawn attributes or file actions";
    if (!rc) {
        stage = [NSString stringWithFormat:@"posix_spawn signed helper %@ for %@", launcher, shell];
        rc = posix_spawn(&child, launcher.fileSystemRepresentation, &actions, &attr, args, env);
    }
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close(slave);
    close(launchStatus[1]);
    if (rc) {
        close(launchStatus[0]); close(master);
        return CPPTYError(stage, rc);
    }

    CPTerminalLaunchStatus launchResult = {0};
    int launchError = CPReadTerminalLaunchStatus(launchStatus[0], &launchResult, 5000);
    close(launchStatus[0]);
    if (launchError) {
        NSString *launchStage = launchError == ETIMEDOUT || launchError == EPROTO ?
            @"exec confirmation" : (launchResult.stage > CP_TL_STAGE_NONE ?
            [NSString stringWithUTF8String:CPTerminalLaunchStageName(launchResult.stage)] : @"exec confirmation");
        int code = launchResult.error > 0 ? launchResult.error : launchError;
        NSString *detail = launchResult.candidate_index == 0 ?
            [NSString stringWithFormat:@"%@ %@", launchStage, shell] : launchStage;
        if (launchError == ETIMEDOUT) (void)kill(child, SIGKILL);
        int childStatus = 0;
        while (waitpid(child, &childStatus, 0) < 0 && errno == EINTR) {}
        close(master);
        return CPPTYError(detail, code);
    }
    return @{@"fd": @(master), @"pid": @(child), @"launcher":launcher, @"executable":shell};
}

NSDictionary<NSString *, id> *CPStartFishTerminal(NSString *root, NSString *home, int cols, int rows) {
    return CPStartLocalPTY(root, home, [root stringByAppendingPathComponent:@"bin/fish"], YES, cols, rows);
}

// A locally selected ordinary ZSH session; authentication remains in the terminal.
NSDictionary<NSString *, id> *CPStartRootlessZshTerminal(int cols, int rows) {
    return CPStartLocalPTY(@"/var/jb", @"/var/jb/var/mobile", @"/var/jb/usr/bin/zsh", NO, cols, rows);
}
