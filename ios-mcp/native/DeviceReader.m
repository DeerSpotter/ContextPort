#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <errno.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int emit(const void *bytes, size_t length) {
    const char *cursor = bytes;
    while (length) {
        ssize_t count = write(STDOUT_FILENO, cursor, length);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return errno ?: EIO;
        cursor += count;
        length -= count;
    }
    return 0;
}

#include "ScopedReader.h"
#include "ReviewedChange.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3 || argv[2][0] != '/') return EINVAL;
        if (geteuid() != 0) return 200; // Distinguish a non-root launch from a filesystem EPERM.
        if (!strcmp(argv[1], "approved-save") || !strcmp(argv[1], "approved-delete"))
            return cpApply(STDIN_FILENO, STDOUT_FILENO, argv[2] + 1, !strcmp(argv[1], "approved-delete"));
        if (!strcmp(argv[1], "open-scoped")) return sendScopedFile(argv[2]);
        if (!strcmp(argv[1], "list")) {
            NSString *path = [NSString stringWithUTF8String:argv[2]];
            if (!path) return EINVAL;
            NSError *error = nil;
            NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:path error:&error];
            if (!names) {
                NSError *cause = error.userInfo[NSUnderlyingErrorKey];
                return [cause.domain isEqualToString:NSPOSIXErrorDomain] ? (int)cause.code : EACCES;
            }
            NSMutableArray *items = [NSMutableArray array];
            for (NSString *name in [names sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
                struct stat st;
                if (stat([path stringByAppendingPathComponent:name].fileSystemRepresentation, &st)) continue;
                if (S_ISDIR(st.st_mode) || S_ISREG(st.st_mode))
                    [items addObject:@{@"name":name, @"directory":@(S_ISDIR(st.st_mode) != 0)}];
            }
            NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"uid":@(geteuid()), @"items":items} options:0 error:&error];
            return data ? emit(data.bytes, data.length) : EIO;
        }
        if (strcmp(argv[1], "read")) return EINVAL;
        int fd = open(argv[2], O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
        if (fd < 0) return errno;
        struct stat st;
        if (fstat(fd, &st)) return errno;
        if (!S_ISREG(st.st_mode)) return EINVAL;
        char buffer[65536];
        for (;;) {
            ssize_t count = read(fd, buffer, sizeof(buffer));
            if (count < 0 && errno == EINTR) continue;
            if (count < 0) return errno;
            if (!count) return 0;
            int result = emit(buffer, count);
            if (result) return result;
        }
    }
}
