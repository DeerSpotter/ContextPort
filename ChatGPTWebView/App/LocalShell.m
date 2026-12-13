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
#import <stdlib.h>

// Volatile stores preserve the stack-buffer wipe in optimized builds without
// depending on explicit_bzero, which is unavailable in the target iOS SDK.
// This clears this temporary buffer, not other NSString or OS-owned copies.
static void CPWipeTemporaryBytes(void *buffer, size_t length) {
    volatile unsigned char *bytes = (volatile unsigned char *)buffer;
    while (length > 0) {
        *bytes++ = 0;
        --length;
    }
}

static NSDictionary *CPShellError(NSString *stage, int code) {
    return @{@"error": [NSString stringWithFormat:@"%@: %s (errno %d)", stage, strerror(code), code],
        @"failure_stage": stage, @"errno": @(code), @"subprocess_started": @NO};
}

// No persona override, privileged helper or network endpoint. sudo is a distinct OS-authenticated path.
// mode: 0 = ordinary command; 1 = sudo validation only; 2 = already authenticated sudo command; 3 = invalidate sudo validation cache.
static NSDictionary<NSString *, id> *CPRunShell(NSString *command, NSString *directory, NSString *interpreter, NSString *runtime, int mode, NSString *password) {
    BOOL fish = [interpreter isEqualToString:@"fish"];
    NSArray<NSString *> *paths;
    if (mode) paths = @[@"/var/jb/usr/bin/sudo"];
    else if (fish && runtime.length) paths = @[[runtime stringByAppendingPathComponent:@"bin/fish"]];
    else if ([interpreter isEqualToString:@"zsh"]) paths = @[@"/var/jb/usr/bin/zsh", @"/var/jb/bin/zsh"];
    else if ([interpreter isEqualToString:@"sh"]) paths = @[@"/bin/sh", @"/var/jb/bin/sh", @"/var/jb/usr/bin/sh"];
    else return CPShellError(@"Unknown or unavailable interpreter", EINVAL);
    if (!command.length || ![directory hasPrefix:@"/"]) return CPShellError(@"Invalid command or directory", EINVAL);
    if (mode == 1 && (!password.length || [password lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 1024 || [password rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound)) return CPShellError(@"Invalid local sudo credential", EINVAL);
    int out[2];
    if (pipe(out) != 0) return CPShellError(@"pipe", errno);
    if (fcntl(out[0], F_SETFL, O_NONBLOCK) < 0 ||
        fcntl(out[0], F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(out[1], F_SETFD, FD_CLOEXEC) < 0) {
        int code = errno; close(out[0]); close(out[1]); return CPShellError(@"configure output pipe", code);
    }
    int input[2] = {-1, -1};
    if (mode == 1) {
        if (pipe(input) != 0) { int code = errno; close(out[0]); close(out[1]); return CPShellError(@"sudo authentication pipe", code); }
        if (input[0] <= STDERR_FILENO || input[1] <= STDERR_FILENO ||
            fcntl(input[0], F_SETFD, FD_CLOEXEC) < 0 || fcntl(input[1], F_SETFD, FD_CLOEXEC) < 0 ||
            fcntl(input[1], F_SETFL, O_NONBLOCK) < 0) {
            int code = errno ?: EINVAL; close(input[0]); close(input[1]); close(out[0]); close(out[1]); return CPShellError(@"configure sudo authentication pipe", code);
        }
        // The password enters only the validation process, never the command subprocess.
        char bytes[1026] = {0};
        if (![password getCString:bytes maxLength:sizeof(bytes)-1 encoding:NSUTF8StringEncoding]) {
            CPWipeTemporaryBytes(bytes, sizeof(bytes)); close(input[0]); close(input[1]); close(out[0]); close(out[1]); return CPShellError(@"encode sudo credential", EINVAL);
        }
        size_t length = strlen(bytes); bytes[length++] = '\n';
        size_t sent = 0; int writeError = 0;
        while (sent < length) {
            ssize_t n = write(input[1], bytes + sent, length - sent);
            if (n > 0) { sent += (size_t)n; continue; }
            if (n < 0 && errno == EINTR) continue;
            writeError = n < 0 ? errno : EIO; break;
        }
        CPWipeTemporaryBytes(bytes, sizeof(bytes));
        close(input[1]); input[1] = -1;
        if (writeError) { close(input[0]); close(out[0]); close(out[1]); return CPShellError(@"write sudo authentication input", writeError); }
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    int rc = posix_spawn_file_actions_init(&actions);
    if (rc) { if (input[0] >= 0) close(input[0]); close(out[0]); close(out[1]); return CPShellError(@"spawn actions", rc); }
    rc = posix_spawnattr_init(&attr);
    if (rc) { posix_spawn_file_actions_destroy(&actions); if (input[0] >= 0) close(input[0]); close(out[0]); close(out[1]); return CPShellError(@"spawn attributes", rc); }
    short flags = POSIX_SPAWN_SETPGROUP;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    rc = posix_spawnattr_setflags(&attr, flags);
    if (!rc) rc = posix_spawnattr_setpgroup(&attr, 0);
    if (!rc) rc = mode == 1 ? posix_spawn_file_actions_adddup2(&actions, input[0], STDIN_FILENO) : posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (!rc && input[0] >= 0) rc = posix_spawn_file_actions_addclose(&actions, input[0]);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, out[1], STDERR_FILENO);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, out[0]);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, out[1]);
    // The directory is data, never shell source. Run the command in the
    // first process so a successful launch cannot trigger a second attempt.
    NSString *prefix = fish ? @"cd -- \"$CP_WORKDIR\"; or exit 125; set -e CP_WORKDIR\n"
                            : @"cd \"$CP_WORKDIR\" || exit 125; unset CP_WORKDIR\n";
    NSString *script = [prefix stringByAppendingString:command];
    if (mode == 2) {
        // Directory is a positional argument, not interpolated into shell source.
        script = [@"export PATH=/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/var/jb/sbin:/usr/bin:/bin:/usr/sbin:/sbin\n"
                   @"if [ \"$(/var/jb/usr/bin/id -u)\" != 0 ]; then echo \"sudo did not establish UID 0\" >&2; exit 126; fi\n"
                   @"cd -- \"$1\" || exit 125; shift\n" stringByAppendingString:command];
    }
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
    NSMutableArray *attempts = [NSMutableArray array];
    if (!rc) {
        for (NSString *path in paths) {
            char *shell = (char *)path.fileSystemRepresentation;
            char *args[] = {shell, "-c", (char *)script.UTF8String, NULL};
            char *validateArgs[] = {shell, "-S", "-v", NULL};
            char *invalidateArgs[] = {shell, "-k", NULL};
            char *sudoArgs[] = {shell, "-n", "-u", "root", "--", "/var/jb/usr/bin/zsh", "-f", "-c", (char *)script.UTF8String, "contextport", (char *)directory.UTF8String, NULL};
            rc = posix_spawn(&pid, shell, &actions, &attr, mode == 1 ? validateArgs : mode == 2 ? sudoArgs : mode == 3 ? invalidateArgs : args, env);
            [attempts addObject:@{@"executable":path, @"posix_spawn_result":@(rc),
                @"message": rc ? [NSString stringWithUTF8String:strerror(rc)] : @"spawn accepted"}];
            if (!rc) { selected = path; break; }
            [failures addObject:[NSString stringWithFormat:@"posix_spawn %@: %s (errno %d)",path,strerror(rc),rc]];
            if (rc != ENOENT && rc != EACCES && rc != EPERM && rc != ENOTDIR) break;
        }
    }
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (input[0] >= 0) close(input[0]);
    close(out[1]);
    if (rc) {
        close(out[0]);
        if (!failures.count) return CPShellError(@"Configure command spawn", rc);
        return @{@"error":[failures componentsJoinedByString:@"; "], @"failure_stage":@"posix_spawn",
            @"errno":@(rc), @"subprocess_started":@NO, @"launch_attempts":attempts,
            @"parent_uid":@(getuid()), @"parent_euid":@(geteuid()),
            @"interpreter":interpreter,
            @"cause_status":@"OS returned this error; the specific policy or signature cause is not established"};
    }

    NSMutableData *captured = [NSMutableData data];
    BOOL truncated = NO, timedOut = NO, exited = NO;
    int status = 0, readError = 0, waitError = 0, terminationError = 0;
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
                if (keep && mode != 1) [captured appendBytes:buffer length:keep];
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
            if (kill(-pid, SIGKILL) != 0 && kill(pid, SIGKILL) != 0 && errno != ESRCH) terminationError = errno;
            // A sudo-owned child may reject signals. Never block indefinitely or replay it.
            NSTimeInterval reapDeadline = NSProcessInfo.processInfo.systemUptime + 0.5;
            do {
                result = waitpid(pid, &status, WNOHANG);
                if (result == pid) { exited = YES; break; }
                if (result < 0 && errno != EINTR) { waitError = errno; break; }
                usleep(10000);
            } while (NSProcessInfo.processInfo.systemUptime < reapDeadline);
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
        if (keep && mode != 1) [captured appendBytes:buffer length:keep];
        if (keep < (NSUInteger)count) truncated = YES;
    }
    close(out[0]);
    NSString *output = [[NSString alloc] initWithData:captured encoding:NSUTF8StringEncoding];
    if (!output) output = [[NSString alloc] initWithData:captured encoding:NSISOLatin1StringEncoding] ?: @"";
    NSMutableDictionary *report = [@{@"interpreter":interpreter, @"executable":selected, @"launch_errors":failures, @"launch_attempts":attempts, @"subprocess_started":@YES, @"parent_uid":@(getuid()), @"parent_euid":@(geteuid()), @"output":output, @"pid":@(pid), @"timed_out":@(timedOut), @"truncated":@(truncated)} mutableCopy];
    report[@"exit_confirmed"] = @(exited);
    if (exited && WIFEXITED(status)) report[@"exit_code"] = @(WEXITSTATUS(status));
    if (exited && WIFSIGNALED(status)) report[@"signal"] = @(WTERMSIG(status));
    if (readError || waitError) report[@"error"] = [NSString stringWithFormat:@"Output/wait error: %s (errno %d)", strerror(readError ?: waitError), readError ?: waitError];
    if (terminationError) report[@"termination_error"] = [NSString stringWithFormat:@"Signal failed: %s (errno %d)", strerror(terminationError), terminationError];
    if (!exited && !waitError) { report[@"execution_uncertain"] = @YES; report[@"error"] = @"Process exit unconfirmed; do not retry automatically."; }
    if (mode == 1) {
        report[@"authentication_output_private"] = @YES;
        if (!report[@"error"] && (!exited || !WIFEXITED(status) || WEXITSTATUS(status) != 0)) report[@"error"] = @"OS sudo validation did not succeed; the approved command was not started.";
    }
    if (mode == 2) report[@"requested_identity"] = @"root";
    return report;
}

NSDictionary<NSString *, id> *CPLocalShell(NSString *command, NSString *directory, NSString *interpreter, NSString *runtime) {
    return CPRunShell(command, directory, interpreter, runtime, 0, nil);
}

NSDictionary<NSString *, id> *CPSudoValidate(NSString *password) {
    return CPRunShell(@"validate", @"/", @"sudo-validation", @"", 1, password);
}

NSDictionary<NSString *, id> *CPSudoRunReviewed(NSString *command, NSString *directory) {
    return CPRunShell(command, directory, @"sudo-zsh", @"", 2, nil);
}

NSDictionary<NSString *, id> *CPSudoInvalidate(void) {
    return CPRunShell(@"invalidate", @"/", @"sudo-invalidate", @"", 3, nil);
}
