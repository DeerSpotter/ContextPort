#pragma once
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>

// One operation per child process. Exit releases its path buffer and descriptors.
// Walk beneath the explicitly mounted directory inherited as stdin.
static int sendScopedFile(const char *path) {
    int fd = openat(STDIN_FILENO, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) return errno;
    char *cursor = strdup(path);
    if (!cursor) return ENOMEM;
    char *part;
    while ((part = strsep(&cursor, "/")) != NULL) {
        if (!*part) continue;
        if (!strcmp(part, ".") || !strcmp(part, "..")) return EINVAL;
        int next = openat(fd, part, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (next < 0) return errno;
        close(fd);
        fd = next;
    }
    struct stat info;
    if (fstat(fd, &info)) return errno;
    if (!S_ISDIR(info.st_mode) && !(S_ISREG(info.st_mode) && info.st_nlink == 1)) return EACCES;
    char byte = 1;
    struct iovec vector = { &byte, 1 };
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {0};
    msg.msg_iov = &vector;
    msg.msg_iovlen = 1;
    msg.msg_control = control.bytes;
    msg.msg_controllen = sizeof(control.bytes);
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header), &fd, sizeof(fd));
    return sendmsg(STDOUT_FILENO, &msg, 0) == 1 ? 0 : (errno ?: EIO);
}
