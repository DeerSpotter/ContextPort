#import "Embedded.h"
#import <mach/mach.h>
#import <mach/mach_error.h>
#import <dlfcn.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>
#if __has_include(<mach_debug/ipc_info.h>)
#import <mach_debug/ipc_info.h>
#define CP_HAS_IPC_INFO 1
#else
#define CP_HAS_IPC_INFO 0
#endif

// Explicit local diagnostic only. Ask the OS for a read-only task handle;
// never fall back to task_for_pid, acquire control rights, change signing,
// read arbitrary memory, or expose Mach/kernel object addresses.
typedef int (*CPTaskRead)(mach_port_t,int,mach_port_t *);
typedef void *(*CPDyldCreate)(mach_port_t,uint64_t,kern_return_t *);
typedef void (*CPDyldEach)(void *,void (^)(uint64_t,const unsigned char *,const char *));
typedef void (*CPDyldRelease)(void *);

static NSString *CPMachError(NSString *op,kern_return_t code) {
    return [NSString stringWithFormat:@"%@: %s (%d)",op,mach_error_string(code),code];
}

NSDictionary<NSString *,id> *CPProcessRuntimeMetadata(int pid) {
    if (pid <= 0) return @{@"error":@"Invalid PID"};
    mach_port_t handle = MACH_PORT_NULL;
    BOOL own = pid == getpid();
    if (own) handle = mach_task_self();
    else {
        CPTaskRead request = (CPTaskRead)dlsym(RTLD_DEFAULT,"task_read_for_pid");
        if (!request) return @{@"error":@"OS read-only task inspection API unavailable"};
        errno = 0;
        int result = request(mach_task_self(),pid,&handle);
        if (result != 0 || !MACH_PORT_VALID(handle)) {
            if (MACH_PORT_VALID(handle)) mach_port_deallocate(mach_task_self(),handle);
            return @{@"error":[NSString stringWithFormat:@"OS denied or could not provide read-only task handle: result %d, errno %d (%s)",result,errno,strerror(errno)]};
        }
    }
    NSMutableDictionary *out = [@{@"pid":@(pid),@"evidence":@"OS-authorized read-only task metadata"} mutableCopy];
    CPDyldCreate create = (CPDyldCreate)dlsym(RTLD_DEFAULT,"_dyld_process_info_create");
    CPDyldEach each = (CPDyldEach)dlsym(RTLD_DEFAULT,"_dyld_process_info_for_each_image");
    CPDyldRelease release = (CPDyldRelease)dlsym(RTLD_DEFAULT,"_dyld_process_info_release");
    if (create && each && release) {
        kern_return_t kr = KERN_SUCCESS;
        void *info = create(handle,0,&kr);
        if (info) {
            NSMutableArray *images = [NSMutableArray array];
            __block NSUInteger total = 0;
            each(info,^(uint64_t address,const unsigned char *uuid,const char *path) {
                (void)address; (void)uuid;
                total++;
                if (!path || images.count >= 2048) return;
                NSString *name = [[NSString alloc] initWithBytes:path length:strnlen(path,4096) encoding:NSUTF8StringEncoding];
                if (name) [images addObject:@{@"path":name}];
            });
            release(info);
            out[@"loaded_images"] = images;
            out[@"loaded_count"] = @(total);
            out[@"loaded_truncated"] = @(total > images.count);
        } else out[@"loaded_error"] = CPMachError(@"dyld process metadata",kr);
    } else out[@"loaded_error"] = @"dyld metadata APIs unavailable";
#if CP_HAS_IPC_INFO
    typedef kern_return_t (*CPSpaceInfo)(mach_port_t,ipc_info_space_t *,ipc_info_name_array_t *,mach_msg_type_number_t *,ipc_info_tree_name_array_t *,mach_msg_type_number_t *);
    CPSpaceInfo spaceInfo = (CPSpaceInfo)dlsym(RTLD_DEFAULT,"mach_port_space_info");
    if (spaceInfo) {
        ipc_info_space_t space = {0};
        ipc_info_name_array_t table = NULL;
        ipc_info_tree_name_array_t tree = NULL;
        mach_msg_type_number_t count = 0, trees = 0;
        kern_return_t kr = spaceInfo(handle,&space,&table,&count,&tree,&trees);
        if (kr == KERN_SUCCESS) {
            NSMutableArray *ports = [NSMutableArray array];
            NSUInteger total = 0;
            for (mach_msg_type_number_t i=0;i<count;i++) {
                mach_port_type_t t = table[i].iin_type;
                NSMutableArray *rights = [NSMutableArray array];
                if (t & MACH_PORT_TYPE_SEND) [rights addObject:@"send"];
                if (t & MACH_PORT_TYPE_RECEIVE) [rights addObject:@"receive"];
                if (t & MACH_PORT_TYPE_SEND_ONCE) [rights addObject:@"send-once"];
                if (t & MACH_PORT_TYPE_PORT_SET) [rights addObject:@"port-set"];
                if (t & MACH_PORT_TYPE_DEAD_NAME) [rights addObject:@"dead-name"];
                if (!rights.count) continue;
                total++;
                if (ports.count < 2048) [ports addObject:@{@"name":@(table[i].iin_name),@"rights":[rights componentsJoinedByString:@", "],@"references":@(table[i].iin_urefs)}];
            }
            out[@"ports"] = ports;
            out[@"ports_count"] = @(total);
            out[@"ports_truncated"] = @(total > ports.count);
        } else out[@"ports_error"] = CPMachError(@"mach_port_space_info",kr);
        if (table) vm_deallocate(mach_task_self(),(vm_address_t)table,count*sizeof(*table));
        if (tree) vm_deallocate(mach_task_self(),(vm_address_t)tree,trees*sizeof(*tree));
    } else out[@"ports_error"] = @"Mach space metadata API unavailable";
#else
    out[@"ports_error"] = @"SDK does not expose IPC space metadata declarations";
#endif
    if (!own) mach_port_deallocate(mach_task_self(),handle);
    return out;
}
