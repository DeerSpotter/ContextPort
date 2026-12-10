#import "Embedded.h"
#import <spawn.h>
#import <sys/wait.h>
#import <sys/types.h>
#import <signal.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>
#import <poll.h>

static NSDictionary *CPShellError(NSString *stage, int code) {
    return @{@"error": [NSString stringWithFormat:@"%@: %s (errno %d)", stage, strerror(code), code]};
}

// Invoked only after local review of an exact command. No persona attributes,
// root helper or network endpoint.
NSDictionary<NSString *, id> *CPLocalShell(NSString *command, NSString *directory, NSString *interpreter, NSString *runtime) {
    BOOL fish = [interpreter isEqualToString:@"fish"];
    NSArray<NSString *> *paths;
    if (fish && runtime.length) paths = @[[runtime stringByAppendingPathComponent:@"bin/fish"]];
    else if ([interpreter isEqualToString:@"zsh"]) paths = @[@"/var/jb/usr/bin/zsh", @"/var/jb/bin/zsh"];
    else if ([interpreter isEqualToString:@"sh"]) paths = @[@"/bin/sh", @"/var/jb/bin/sh", @"/var/jb/usr/bin/sh"];
    else return CPShellError(@"Unknown or unavailable interpreter", EINVAL);
    if (!command.length || ![directory hasPrefix:@"/"]) return CPShellError(@"Invalid command or directory", EINVAL);
    int out[2];
    if (pipe(out) != 0) return CPShellError(@"pipe", errno);
    if (fcntl(out[0], F_SETFL, O_NONBLOCK) < 0 ||
        fcntl(out[0], F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(out[1], F_SETFD, FD_CLOEXEC) < 0) {
        int code = errno; close(out[0]); close(out[1]); return CPShellError(@"configure output pipe", code);
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    int rc = posix_spawn_file_actions_init(&actions);
    if (rc) { close(out[0]); close(out[1]); return CPShellError(@"spawn actions", rc); }
    rc = posix_spawnattr_init(&attr);
    if (rc) { posix_spawn_file_actions_destroy(&actions); close(out[0]); close(out[1]); return CPShellError(@"spawn attributes", rc); }
    short flags = POSIX_SPAWN_SETPGROUP;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    rc = posix_spawnattr_setflags(&attr, flags);
    if (!rc) rc = posix_spawnattr_setpgroup(&attr, 0);
    if (!rc) rc = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, out[1], STDERR_FILENO);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, out[0]);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, out[1]);
    // The directory is data, never shell source. Run the command in the
    // first process so a successful launch cannot trigger a second attempt.
    NSString *prefix = fish ? @"cd -- \"$CP_WORKDIR\"; or exit 125; set -e CP_WORKDIR\n"
                            : @"cd \"$CP_WORKDIR\" || exit 125; unset CP_WORKDIR\n";
    NSString *script = [prefix stringByAppendingString:command];
    NSString *base = @"/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/usr/bin:/bin:/usr/sbin:/sbin";
    NSString *search = fish ? [NSString stringWithFormat:@"%@/bin:%@/usr/bin:%@/usr/sbin:%@",runtime,runtime,runtime,base] : base;
    NSString *pathEnv = [@"PATH=" stringByAppendingString:search];
    NSString *cwdEnv = [@"CP_WORKDIR=" stringByAppendingString:directory];
    NSString *homeEnv = [@"HOME=" stringByAppendingString:NSHomeDirectory()];
    NSString *tmpEnv = [@"TMPDIR=" stringByAppendingString:NSTemporaryDirectory()];
    char *env[] = {(char *)pathEnv.UTF8String, (char *)cwdEnv.UTF8String, (char *)homeEnv.UTF8String,
                   (char *)tmpEnv.UTF8String, "LANG=C.UTF-8", "TERM=dumb", NULL};
    pid_t pid = -1;
    NSString *selected = nil;
    NSMutableArray *failures = [NSMutableArray array];
    if (!rc) {
        for (NSString *path in paths) {
            char *shell = (char *)path.fileSystemRepresentation;
            char *args[] = {shell, "-c", (char *)script.UTF8String, NULL};
            rc = posix_spawn(&pid, shell, &actions, &attr, args, env);
            if (!rc) { selected = path; break; }
            [failures addObject:[NSString stringWithFormat:@"%@: %s (errno %d)",path,strerror(rc),rc]];
            if (rc != ENOENT && rc != EACCES && rc != EPERM && rc != ENOTDIR) break;
        }
    }
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(out[1]);
    if (rc) { close(out[0]); return failures.count ? @{@"error":[failures componentsJoinedByString:@"; "]} : CPShellError(@"Configure command spawn", rc); }

    NSMutableData *captured = [NSMutableData data];
    BOOL truncated = NO, timedOut = NO, exited = NO;
    int status = 0, readError = 0, waitError = 0;
    const NSUInteger cap = 65536;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 20;
    while (!exited) {
        char buffer[4096];
        // Drain bounded chunks each pass so even endless output reaches timeout.
        for (int n = 0; n < 32; ++n) {
            ssize_t count = read(out[0], buffer, sizeof(buffer));
            if (count > 0) {
                NSUInteger available = cap - captured.length;
                NSUInteger keep = MIN(available, (NSUInteger)count);
                if (keep) [captured appendBytes:buffer length:keep];
                if (keep < (NSUInteger)count) truncated = YES;
            } else {
                if (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) readError = errno;
                break;
            }
        }
        pid_t result = waitpid(pid, &status, WNOHANG);
        if (result == pid) { exited = YES; break; }
        if (result < 0 && errno != EINTR) { waitError = errno; break; }
        if (NSProcessInfo.processInfo.systemUptime >= deadline || readError) {
            timedOut = !readError;
            // This is the process group created above, not an unrelated phone process.
            if (kill(-pid, SIGKILL) != 0) kill(pid, SIGKILL);
            do { result = waitpid(pid, &status, 0); } while (result < 0 && errno == EINTR);
            if (result != pid) waitError = errno;
            else exited = YES;
            break;
        }
        struct pollfd pfd = {.fd = out[0], .events = POLLIN};
        if (poll(&pfd, 1, 50) > 0 && (pfd.revents & POLLHUP)) usleep(10000);
    }
    // Collect final bytes already in the pipe; don't wait for detached descendants.
    for (int n = 0; n < 32; ++n) {
        char buffer[4096];
        ssize_t count = read(out[0], buffer, sizeof(buffer));
        if (count <= 0) break;
        NSUInteger keep = MIN(cap - captured.length, (NSUInteger)count);
        if (keep) [captured appendBytes:buffer length:keep];
        if (keep < (NSUInteger)count) truncated = YES;
    }
    close(out[0]);
    NSString *output = [[NSString alloc] initWithData:captured encoding:NSUTF8StringEncoding];
    if (!output) output = [[NSString alloc] initWithData:captured encoding:NSISOLatin1StringEncoding] ?: @"";
    NSMutableDictionary *report = [@{@"interpreter":interpreter, @"executable":selected, @"launch_errors":failures, @"output":output, @"pid":@(pid), @"timed_out":@(timedOut), @"truncated":@(truncated)} mutableCopy];
    if (exited && WIFEXITED(status)) report[@"exit_code"] = @(WEXITSTATUS(status));
    if (exited && WIFSIGNALED(status)) report[@"signal"] = @(WTERMSIG(status));
    if (readError || waitError) report[@"error"] = [NSString stringWithFormat:@"Output/wait error: %s (errno %d)", strerror(readError ?: waitError), readError ?: waitError];
    return report;
}
