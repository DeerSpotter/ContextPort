#import "Embedded.h"
#import <TargetConditionals.h>
#include <dlfcn.h>
#include <errno.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <fcntl.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static _Thread_local const char *readerStage = "not checked";
static _Thread_local int readerSignal;
NSString *CPReaderStage(void) {
    if (readerSignal) return [NSString stringWithFormat:@"helper terminated by signal %d", readerSignal];
    return [NSString stringWithUTF8String:readerStage];
}

// Darwin spawn attributes and actions are opaque pointer handles. Resolve the
// device-only entry points at runtime so the simulator can report ENOTSUP.
static int runReader(NSString *path, const char *operation, int input, int output) {
    readerSignal = 0;
    readerStage = "device runtime";
#if TARGET_OS_SIMULATOR
    return ENOTSUP;
#else
    NSString *binary = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"helpers/ContextPortReader"];
#define RESOLVE(name, args) int (*name) args = dlsym(RTLD_DEFAULT, #name); if (!name) { readerStage = "resolve " #name; return ENOSYS; }
    RESOLVE(posix_spawnattr_init, (void **));
    RESOLVE(posix_spawnattr_destroy, (void **));
    RESOLVE(posix_spawnattr_set_persona_np, (void **, uid_t, unsigned));
    RESOLVE(posix_spawnattr_set_persona_uid_np, (void **, uid_t));
    RESOLVE(posix_spawnattr_set_persona_gid_np, (void **, gid_t));
    RESOLVE(posix_spawn_file_actions_init, (void **));
    RESOLVE(posix_spawn_file_actions_destroy, (void **));
    RESOLVE(posix_spawn_file_actions_adddup2, (void **, int, int));
    RESOLVE(posix_spawn, (pid_t *, const char *, void **, void **, char **, char **));
#undef RESOLVE
    void *attr = NULL, *actions = NULL;
    readerStage = "initialize spawn attributes";
    int rc = posix_spawnattr_init(&attr);
    if (rc) return rc;
    readerStage = "initialize file actions";
    rc = posix_spawn_file_actions_init(&actions);
    if (rc) { posix_spawnattr_destroy(&attr); return rc; }
    pid_t child = 0;
    char *args[] = {(char *)binary.fileSystemRepresentation, (char *)operation,
                    (char *)path.fileSystemRepresentation, NULL};
    char *env[] = {"PATH=/usr/bin:/bin", NULL};
    readerStage = "set persona";
    rc = posix_spawnattr_set_persona_np(&attr, 99, 1);
    if (!rc) { readerStage = "set UID"; rc = posix_spawnattr_set_persona_uid_np(&attr, 0); }
    if (!rc) { readerStage = "set GID"; rc = posix_spawnattr_set_persona_gid_np(&attr, 0); }
    if (!rc && input >= 0) { readerStage = "attach input"; rc = posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO); }
    if (!rc) { readerStage = "attach output"; rc = posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO); }
    if (!rc) { readerStage = "launch bundled executable (posix_spawn)"; rc = posix_spawn(&child, args[0], &actions, &attr, args, env); }
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    if (rc) return rc;
    readerStage = "wait for helper";
    int status;
    while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return errno;
    if (WIFSIGNALED(status)) { readerSignal = WTERMSIG(status); return EIO; }
    if (!WIFEXITED(status)) return EIO;
    if (WEXITSTATUS(status) == 200) { readerStage = "helper launched without effective UID 0"; return EPERM; }
    readerStage = !strcmp(operation, "list") ? "root helper directory listing" : "root helper file operation";
    return WEXITSTATUS(status);
#endif
}

int CPDeviceRead(NSString *path, BOOL listing, int output) {
    return runReader(path, listing ? "list" : "read", -1, output);
}

int CPScopedOpen(int root, NSString *path) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return -1;
    int rc = runReader(path, "open-scoped", root, pair[1]);
    close(pair[1]);
    int fd = -1;
    if (!rc) {
        char byte;
        struct iovec vector = { &byte, 1 };
        union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control = {0};
        struct msghdr msg = {0};
        msg.msg_iov = &vector;
        msg.msg_iovlen = 1;
        msg.msg_control = control.bytes;
        msg.msg_controllen = sizeof(control.bytes);
        ssize_t n = recvmsg(pair[0], &msg, MSG_DONTWAIT);
        struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
        if (n == 1 && header && header->cmsg_level == SOL_SOCKET &&
            header->cmsg_type == SCM_RIGHTS && header->cmsg_len == CMSG_LEN(sizeof(int))) {
            memcpy(&fd, CMSG_DATA(header), sizeof(fd));
            if (fcntl(fd, F_SETFD, FD_CLOEXEC)) { rc = errno; close(fd); fd = -1; }
        } else rc = n < 0 ? errno : EIO;
    }
    close(pair[0]);
    if (fd < 0) errno = rc;
    return fd;
}

#include "../../ios-mcp/native/ReviewedChange.h"

NSString *CPFileIdentity(int fd) {
    struct stat st;
    char identity[192];
    if (fstat(fd, &st) || cpIdentity(&st, identity)) return nil;
    return [NSString stringWithUTF8String:identity];
}

int CPReviewedChange(int parent, NSString *name, int payload, BOOL deleting) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![defaults boolForKey:@"device.protectedWrites"]) return EPERM;
    NSString *path = [@"/" stringByAppendingString:name];
    return runReader(path, deleting ? "approved-delete" : "approved-save", parent, payload);
}
