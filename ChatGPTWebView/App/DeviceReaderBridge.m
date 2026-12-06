#import "Embedded.h"
#import <TargetConditionals.h>
#include <dlfcn.h>
#include <errno.h>
#include <sys/wait.h>
#include <unistd.h>

// Darwin spawn attributes and actions are opaque pointer handles. Resolve the
// device-only entry points at runtime so the simulator can report ENOTSUP.
int CPDeviceRead(NSString *path, BOOL listing, int output) {
#if TARGET_OS_SIMULATOR
    return ENOTSUP;
#else
    NSString *binary = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"helpers/ContextPortReader"];
    if (access(binary.fileSystemRepresentation, X_OK)) return errno;
#define RESOLVE(name, args) int (*name) args = dlsym(RTLD_DEFAULT, #name); if (!name) return ENOSYS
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
    int rc = posix_spawnattr_init(&attr);
    if (rc) return rc;
    rc = posix_spawn_file_actions_init(&actions);
    if (rc) { posix_spawnattr_destroy(&attr); return rc; }
    pid_t child = 0;
    char *args[] = {(char *)binary.fileSystemRepresentation, listing ? "list" : "read",
                    (char *)path.fileSystemRepresentation, NULL};
    char *env[] = {"PATH=/usr/bin:/bin", NULL};
    rc = posix_spawnattr_set_persona_np(&attr, 99, 1);
    if (!rc) rc = posix_spawnattr_set_persona_uid_np(&attr, 0);
    if (!rc) rc = posix_spawnattr_set_persona_gid_np(&attr, 0);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO);
    if (!rc) rc = posix_spawn(&child, args[0], &actions, &attr, args, env);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    if (rc) return rc;
    int status;
    while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return errno;
    return WIFEXITED(status) ? WEXITSTATUS(status) : EIO;
#endif
}
