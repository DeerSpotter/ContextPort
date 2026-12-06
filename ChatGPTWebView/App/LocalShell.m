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

// Invoked by the native user-operated terminal only. No persona attributes,
// root helper, network endpoint or chat command dispatch.
NSDictionary<NSString *, id> *CPLocalShell(NSString *command, NSString *directory) {
    const char *shell = "/bin/sh";
    if (access(shell, X_OK) != 0) shell = "/var/jb/bin/sh";
    if (access(shell, X_OK) != 0) return CPShellError(@"No executable shell available", errno);
    if (command.length == 0 || directory.length == 0) return CPShellError(@"Empty command or directory", EINVAL);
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
    rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    if (!rc) rc = posix_spawnattr_setpgroup(&attr, 0);
    if (!rc) rc = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, out[1], STDERR_FILENO);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, out[0]);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, out[1]);
    // Positional arguments preserve the exact user-entered command and working directory.
    char *args[] = {(char *)shell, "-c", "cd \"$1\" || exit 125; shift; exec \"$0\" -c \"$1\"",
                    (char *)shell, (char *)directory.fileSystemRepresentation, (char *)command.UTF8String, NULL};
    char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin:/var/jb/usr/bin:/var/jb/bin",
                   "LANG=C.UTF-8", "TERM=dumb", NULL};
    pid_t pid = -1;
    if (!rc) rc = posix_spawn(&pid, shell, &actions, &attr, args, env);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(out[1]);
    if (rc) { close(out[0]); return CPShellError(@"posix_spawn", rc); }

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
    NSMutableDictionary *report = [@{@"output":output, @"pid":@(pid), @"timed_out":@(timedOut), @"truncated":@(truncated)} mutableCopy];
    if (exited && WIFEXITED(status)) report[@"exit_code"] = @(WEXITSTATUS(status));
    if (exited && WIFSIGNALED(status)) report[@"signal"] = @(WTERMSIG(status));
    if (readError || waitError) report[@"error"] = [NSString stringWithFormat:@"Output/wait error: %s (errno %d)", strerror(readError ?: waitError), readError ?: waitError];
    return report;
}
