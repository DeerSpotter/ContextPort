#import "Embedded.h"
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/fat.h>
#import <libkern/OSByteOrder.h>
#import <dlfcn.h>
#import <unistd.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <errno.h>
#import <string.h>

// Read-only metadata. Never obtain a task port, inspect foreign address
// spaces, attach a debugger, start a service, or change process privileges.
static NSString *CPDependencyError(int code) {
    return [NSString stringWithFormat:@"%s (errno %d)", strerror(code), code];
}
static BOOL CPReadAt(int fd, void *buffer, size_t length, uint64_t offset, uint64_t fileSize) {
    if (offset > fileSize || length > fileSize - offset || offset > INT64_MAX) return NO;
    return pread(fd, buffer, length, (off_t)offset) == (ssize_t)length;
}

static NSDictionary *CPLinkedImages(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return @{@"error": CPDependencyError(errno)};
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 4) {
        close(fd); return @{@"error": @"Executable is not a readable regular Mach-O file"};
    }
    uint64_t fileSize = (uint64_t)st.st_size, base = 0, sliceSize = fileSize;
    uint32_t magic = 0;
    if (!CPReadAt(fd, &magic, sizeof(magic), 0, fileSize)) {
        close(fd); return @{@"error": @"Cannot read executable header"};
    }
    if (magic == FAT_CIGAM || magic == FAT_MAGIC || magic == FAT_CIGAM_64 || magic == FAT_MAGIC_64) {
        BOOL swap = magic == FAT_CIGAM || magic == FAT_CIGAM_64;
        BOOL wide = magic == FAT_CIGAM_64 || magic == FAT_MAGIC_64;
        struct fat_header fh;
        if (!CPReadAt(fd, &fh, sizeof(fh), 0, fileSize)) {
            close(fd); return @{@"error": @"Invalid universal Mach-O header"};
        }
        uint32_t count = swap ? OSSwapInt32(fh.nfat_arch) : fh.nfat_arch;
        BOOL found = NO;
        if (count <= 64) for (uint32_t i = 0; i < count; i++) {
            uint32_t cpu; uint64_t off, size;
            if (wide) {
                struct fat_arch_64 arch;
                if (!CPReadAt(fd, &arch, sizeof(arch), sizeof(fh) + i * sizeof(arch), fileSize)) break;
                cpu = swap ? OSSwapInt32((uint32_t)arch.cputype) : (uint32_t)arch.cputype;
                off = swap ? OSSwapInt64(arch.offset) : arch.offset;
                size = swap ? OSSwapInt64(arch.size) : arch.size;
            } else {
                struct fat_arch arch;
                if (!CPReadAt(fd, &arch, sizeof(arch), sizeof(fh) + i * sizeof(arch), fileSize)) break;
                cpu = swap ? OSSwapInt32((uint32_t)arch.cputype) : (uint32_t)arch.cputype;
                off = swap ? OSSwapInt32(arch.offset) : arch.offset;
                size = swap ? OSSwapInt32(arch.size) : arch.size;
            }
            if (cpu == CPU_TYPE_ARM64 && off <= fileSize && size <= fileSize - off) {
                base = off; sliceSize = size; found = YES; break;
            }
        }
        if (!found) { close(fd); return @{@"error": @"No readable ARM64 slice found"}; }
    }
    struct mach_header_64 header;
    if (sliceSize < sizeof(header) || !CPReadAt(fd, &header, sizeof(header), base, fileSize) ||
        header.magic != MH_MAGIC_64 || header.cputype != CPU_TYPE_ARM64 ||
        header.ncmds > 16384 || header.sizeofcmds > 4 * 1024 * 1024 ||
        header.sizeofcmds > sliceSize - sizeof(header)) {
        close(fd); return @{@"error": @"Unsupported or malformed ARM64 Mach-O load commands"};
    }
    NSMutableData *commands = [NSMutableData dataWithLength:header.sizeofcmds];
    BOOL read = CPReadAt(fd, commands.mutableBytes, commands.length, base + sizeof(header), fileSize);
    close(fd);
    if (!read) return @{@"error": @"Cannot read Mach-O load commands"};
    const uint8_t *bytes = commands.bytes;
    NSMutableArray *items = [NSMutableArray array];
    NSUInteger offset = 0;
    BOOL limited = NO;
    for (uint32_t i = 0; i < header.ncmds; i++) {
        struct load_command command;
        if (offset > commands.length || commands.length - offset < sizeof(command))
            return @{@"error": @"Truncated Mach-O load command"};
        memcpy(&command, bytes + offset, sizeof(command));
        if (command.cmdsize < sizeof(command) || command.cmdsize > commands.length - offset)
            return @{@"error": @"Invalid Mach-O load command length"};
        NSString *kind = nil;
        switch (command.cmd) {
            case LC_LOAD_DYLIB: kind = @"linked"; break;
            case LC_LOAD_WEAK_DYLIB: kind = @"weak"; break;
            case LC_REEXPORT_DYLIB: kind = @"re-export"; break;
            case LC_LOAD_UPWARD_DYLIB: kind = @"upward"; break;
            case LC_LAZY_LOAD_DYLIB: kind = @"lazy"; break;
        }
        if (kind) {
            struct dylib_command dylib;
            if (command.cmdsize < sizeof(dylib)) return @{@"error": @"Truncated dylib command"};
            memcpy(&dylib, bytes + offset, sizeof(dylib));
            uint32_t nameOffset = dylib.dylib.name.offset;
            if (nameOffset < sizeof(dylib) || nameOffset >= command.cmdsize)
                return @{@"error": @"Invalid dylib name offset"};
            const char *name = (const char *)(bytes + offset + nameOffset);
            size_t max = command.cmdsize - nameOffset;
            size_t length = strnlen(name, max);
            if (length == max) return @{@"error": @"Unterminated dylib name"};
            NSString *value = [[NSString alloc] initWithBytes:name length:length encoding:NSUTF8StringEncoding];
            if (!value) return @{@"error": @"Invalid dylib name encoding"};
            if (items.count < 512) {
                uint32_t version = dylib.dylib.current_version;
                [items addObject:@{@"path": value, @"kind": kind,
                    @"version": [NSString stringWithFormat:@"%u.%u.%u", version >> 16, (version >> 8) & 255, version & 255]}];
            } else limited = YES;
        }
        offset += command.cmdsize;
    }
    return @{@"entries": items, @"truncated": @(limited), @"evidence": @"ARM64 executable load commands; not runtime load state"};
}

NSDictionary<NSString *, id> *CPProcessExecutableMetadata(int pid) {
    if (pid <= 0) return @{@"path_error": @"Invalid process ID"};
    NSString *path = nil;
    if (pid == getpid()) {
        path = NSBundle.mainBundle.executablePath;
    } else {
        typedef int (*CPPathFn)(int, void *, uint32_t);
        CPPathFn resolve = (CPPathFn)dlsym(RTLD_DEFAULT, "proc_pidpath");
        if (!resolve) return @{@"path_error": @"proc_pidpath unavailable"};
        char buffer[4096] = {0};
        errno = 0;
        int length = resolve(pid, buffer, sizeof(buffer));
        if (length <= 0 || !memchr(buffer, 0, sizeof(buffer)))
            return @{@"path_error": CPDependencyError(errno ? errno : EIO)};
        path = [NSString stringWithUTF8String:buffer];
    }
    if (path.length && [path hasPrefix:@"/"]) return @{@"executable": path};
    return @{@"path_error": @"Executable path unavailable"};
}

NSDictionary<NSString *, id> *CPProcessDependencies(int pid) {
    if (pid <= 0) return @{@"error": @"Invalid process ID"};
    NSMutableDictionary *out = [CPProcessExecutableMetadata(pid) mutableCopy];
    out[@"pid"] = @(pid);
    out[@"self"] = @(pid == getpid());
    if (pid == getpid()) {
        NSMutableArray *loaded = [NSMutableArray array];
        uint32_t count = _dyld_image_count();
        for (uint32_t i = 0; i < count && i < 2048; i++) {
            const char *name = _dyld_get_image_name(i);
            if (name) {
                NSString *value = [NSString stringWithUTF8String:name];
                if (value) [loaded addObject:value];
            }
        }
        out[@"loaded_images"] = loaded;
        out[@"loaded_truncated"] = @(count > 2048);
        out[@"loaded_evidence"] = @"Current process dyld image snapshot; may change during capture";
    } else {
        out[@"loaded_evidence"] = @"Other-process runtime loaded images unavailable; no task attachment";
    }
    NSString *path = out[@"executable"];
    if (path) out[@"linked"] = CPLinkedImages(path);
    return out;
}
