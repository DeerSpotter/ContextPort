#import "Embedded.h"
#import <mach/mach.h>
#import <sys/resource.h>
#import <errno.h>
#import <string.h>

// Public process APIs only: no process enumeration, no elevated helper.
NSDictionary<NSString *, id> *CPPerformanceProcessSample(void) {
    NSMutableDictionary *sample = [NSMutableDictionary dictionary];
    struct rusage usage = {0};
    if (getrusage(RUSAGE_SELF, &usage) == 0) {
        double user = usage.ru_utime.tv_sec + usage.ru_utime.tv_usec / 1000000.0;
        double sys = usage.ru_stime.tv_sec + usage.ru_stime.tv_usec / 1000000.0;
        sample[@"cpu_seconds"] = @(user + sys);
        sample[@"cpu_user_seconds"] = @(user);
        sample[@"cpu_system_seconds"] = @(sys);
        sample[@"minor_page_faults"] = @(usage.ru_minflt);
        sample[@"major_page_faults"] = @(usage.ru_majflt);
    } else {
        sample[@"cpu_error"] = [NSString stringWithFormat:@"getrusage: %s (errno %d)", strerror(errno), errno];
    }
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t rc = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    if (rc == KERN_SUCCESS && count >= TASK_VM_INFO_REV1_COUNT) {
        sample[@"resident_bytes"] = @(info.resident_size);
        sample[@"physical_footprint_bytes"] = @(info.phys_footprint);
        sample[@"virtual_bytes"] = @(info.virtual_size);
    } else {
        sample[@"memory_error"] = [NSString stringWithFormat:@"task_info TASK_VM_INFO: %d (count %u)", rc, count];
    }
    return sample;
}
