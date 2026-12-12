#import "Embedded.h"
#import <sys/sysctl.h>
#import <sys/proc.h>
#import <unistd.h>
#import <errno.h>
#import <stdlib.h>
#import <string.h>
#import <sys/resource.h>

static NSDictionary *CPProcessError(int code) {
    return @{@"backend": @"sysctl(KERN_PROC_ALL)", @"effective_uid": @(geteuid()),
             @"error": [NSString stringWithFormat:@"%s (errno %d)", strerror(code), code],
             @"errno": @(code)};
}

NSDictionary<NSString *, id> *CPProcessSnapshot(void) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    // The table can grow between the size and data calls. Bound memory and retries.
    for (int attempt = 0; attempt < 3; ++attempt) {
        size_t size = 0;
        if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0) return CPProcessError(errno);
        if (size > 8 * 1024 * 1024 - 64 * sizeof(struct kinfo_proc)) return CPProcessError(EOVERFLOW);
        size += 64 * sizeof(struct kinfo_proc);
        struct kinfo_proc *table = malloc(size);
        if (!table) return CPProcessError(ENOMEM);
        if (sysctl(mib, 4, table, &size, NULL, 0) != 0) {
            int code = errno; free(table);
            if (code == ENOMEM) continue;
            return CPProcessError(code);
        }
        if (size % sizeof(*table) != 0) { free(table); return CPProcessError(EIO); }
        NSMutableArray *entries = [NSMutableArray array];
        size_t count = size / sizeof(*table);
        for (size_t i = 0; i < count; ++i) {
            struct kinfo_proc *p = &table[i];
            if (p->kp_proc.p_pid <= 0) continue;
            NSString *name = [[NSString alloc] initWithBytes:p->kp_proc.p_comm
                length:strnlen(p->kp_proc.p_comm, sizeof(p->kp_proc.p_comm)) encoding:NSUTF8StringEncoding];
            if (!name) name = @"[unavailable name]";
            [entries addObject:@{@"pid": @(p->kp_proc.p_pid), @"parent_pid": @(p->kp_eproc.e_ppid),
                @"uid": @(p->kp_eproc.e_ucred.cr_uid), @"name": name, @"state_code": @(p->kp_proc.p_stat)}];
        }
        free(table);
        [entries sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"pid" ascending:YES]]];
        NSMutableDictionary *result = [@{@"backend": @"sysctl(KERN_PROC_ALL)", @"effective_uid": @(geteuid()),
            @"self_pid": @(getpid()), @"visible_count": @(entries.count), @"entries": entries,
            @"coverage": @"OS-visible process table only; unrestricted visibility not verified",
            @"unavailable_fields": @[@"other-process CPU utilization", @"other-process memory", @"executable path", @"thread count", @"uptime"]} mutableCopy];
        struct rusage usage;
        if (getrusage(RUSAGE_SELF, &usage) == 0) {
            result[@"self_cpu_seconds"] = @((double)usage.ru_utime.tv_sec + usage.ru_utime.tv_usec / 1000000.0 +
                (double)usage.ru_stime.tv_sec + usage.ru_stime.tv_usec / 1000000.0);
            result[@"self_peak_rss_bytes"] = @(usage.ru_maxrss);
        }
        return result;
    }
    return CPProcessError(ENOMEM);
}
