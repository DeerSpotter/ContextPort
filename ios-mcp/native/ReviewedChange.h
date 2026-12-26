#pragma once
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __APPLE__
#include <copyfile.h>
#define CP_MTIME st_mtimespec
#define CP_CTIME st_ctimespec
#else
#define CP_MTIME st_mtim
#define CP_CTIME st_ctim
#endif

static int cpIdentity(const struct stat *s, char out[192]) {
    if (!S_ISREG(s->st_mode) || s->st_nlink != 1) return EACCES;
    snprintf(out, 192, "%llu:%llu:%lld:%lld:%u",
        (unsigned long long)(uint32_t)s->st_dev, (unsigned long long)s->st_ino,
        (long long)s->CP_MTIME.tv_sec * 1000000000LL + s->CP_MTIME.tv_nsec,
        (long long)s->CP_CTIME.tv_sec * 1000000000LL + s->CP_CTIME.tv_nsec,
        (unsigned)s->st_mode);
    return 0;
}

static int cpCheck(int dir, const char *name, const char *expected) {
    struct stat st;
    if (fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW))
        return errno == ENOENT && !strcmp(expected, "new") ? 0 : errno;
    char actual[192];
    int rc = cpIdentity(&st, actual);
    return rc ? rc : (strcmp(actual, expected) ? ESTALE : 0);
}

// One invocation per locally confirmed change. The app passes an already-open
// parent directory and an unlinked input file containing identity, newline, bytes.
static int cpApply(int dir, int input, const char *name, int deleting) {
    if (!*name || strchr(name, '/') || !strcmp(name, ".") || !strcmp(name, "..")) return EINVAL;
    char expected[192], ch = 0;
    size_t count = 0;
    while (read(input, &ch, 1) == 1 && ch != '\n') {
        if (!ch || count == sizeof(expected)-1) return EINVAL;
        expected[count++] = ch;
    }
    if (!count || ch != '\n') return EINVAL;
    expected[count] = 0;
    int rc = cpCheck(dir, name, expected);
    if (rc) return rc;
    int creating = !strcmp(expected, "new");
    if (deleting) {
        if (creating) return EINVAL;
        return unlinkat(dir, name, 0) ? errno : 0;
    }
    int old = -1;
    struct stat before;
    if (!creating) {
        old = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (old < 0) return errno;
        if (fstat(old, &before)) return errno;
        char actual[192];
        if (cpIdentity(&before, actual) || strcmp(actual, expected)) return ESTALE;
        if (before.st_mode & (S_ISUID | S_ISGID)) return EPERM;
    }
    char tmp[64];
    snprintf(tmp, sizeof(tmp), ".contextport-%08x%08x%08x", arc4random(), arc4random(), arc4random());
    int fd = openat(dir, tmp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0600);
    if (fd < 0) return errno;
    char buffer[65536];
    for (;;) {
        ssize_t n = read(input, buffer, sizeof(buffer));
        if (!n) break;
        if (n < 0) { rc = errno; break; }
        for (ssize_t off = 0; off < n;) {
            ssize_t written = write(fd, buffer + off, n - off);
            if (written <= 0) { rc = errno ?: EIO; break; }
            off += written;
        }
        if (rc) break;
    }
    if (!rc && old >= 0) {
#ifdef __APPLE__
        if (fcopyfile(old, fd, NULL, COPYFILE_METADATA)) rc = errno;
#endif
        if (!rc && fchown(fd, before.st_uid, before.st_gid)) rc = errno;
        if (!rc && fchmod(fd, before.st_mode & 0777)) rc = errno;
    }
    if (!rc && fsync(fd)) rc = errno;
    if (close(fd) && !rc) rc = errno;
    if (!rc) rc = cpCheck(dir, name, expected);
    if (!rc && creating) {
        if (linkat(dir, tmp, dir, name, 0)) rc = errno;
    } else if (!rc && renameat(dir, tmp, dir, name)) rc = errno;
    if ((creating || rc) && unlinkat(dir, tmp, 0) && !rc) rc = errno;
    return rc;
}
