#import "Embedded.h"
#import <Security/Security.h>
#import <dlfcn.h>
#import <unistd.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <errno.h>
#import <string.h>

// Inspect only our own effective signing metadata, not another app's secrets.
// These symbols are optional on iOS; unavailable is distinct from false.
NSDictionary<NSString *, id> *CPInstalledCapabilityReport(void) {
    NSMutableDictionary *report = [@{
        @"bundle_id": NSBundle.mainBundle.bundleIdentifier ?: @"unknown",
        @"uid": @(getuid()), @"euid": @(geteuid()),
        @"scope": @"installed ContextPort identity; entitlement presence is not authorization proof"
    } mutableCopy];
    typedef CFTypeRef (*CPCreateTask)(CFAllocatorRef);
    typedef CFTypeRef (*CPCopyEntitlement)(CFTypeRef, CFStringRef, CFErrorRef *);
    CPCreateTask create = (CPCreateTask)dlsym(RTLD_DEFAULT,"SecTaskCreateFromSelf");
    CPCopyEntitlement copy = (CPCopyEntitlement)dlsym(RTLD_DEFAULT,"SecTaskCopyValueForEntitlement");
    NSArray<NSString *> *keys = @[
        @"application-identifier", @"com.apple.developer.team-identifier",
        @"platform-application", @"com.apple.private.security.no-sandbox",
        @"com.apple.private.security.container-required", @"com.apple.private.security.no-container",
        @"com.apple.private.security.sandbox.debug-mode", @"com.apple.private.persona-mgmt",
        @"com.apple.private.debug_port", @"com.apple.private.logging.admin",
        @"com.apple.private.logging.diagnostic", @"com.apple.private.logging.stream",
        @"com.apple.private.network.statistics", @"com.apple.security.exception.files.absolute-path.read-write",
        @"com.apple.security.exception.process-info", @"com.apple.security.temporary-exception.sbpl",
        @"com.apple.system-task-ports", @"get-task-allow", @"proc_info-allow", @"task_for_pid-allow"
    ];
    if (create && copy) {
        CFTypeRef task = create(kCFAllocatorDefault);
        if (task) {
            NSMutableDictionary *values = [NSMutableDictionary dictionary];
            for (NSString *key in keys) {
                CFErrorRef error = NULL;
                CFTypeRef value = copy(task, (__bridge CFStringRef)key, &error);
                if (value) {
                    if (CFGetTypeID(value) == CFBooleanGetTypeID())
                        values[key] = @((BOOL)CFBooleanGetValue((CFBooleanRef)value));
                    else if (CFGetTypeID(value) == CFStringGetTypeID())
                        values[key] = (__bridge NSString *)value;
                    else values[key] = @"present (non-scalar)";
                    CFRelease(value);
                } else if (error) {
                    NSError *reason = (__bridge NSError *)error;
                    values[key] = @{@"error": reason.localizedDescription, @"code": @(reason.code)};
                } else values[key] = @"absent";
                if (error) CFRelease(error);
            }
            CFRelease(task);
            report[@"installed_entitlements"] = values;
        } else report[@"entitlement_error"] = @"SecTaskCreateFromSelf failed";
    } else report[@"entitlement_error"] = @"Self entitlement inspection API unavailable";
    NSMutableDictionary *symbols = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"proc_pidinfo", @"proc_pid_rusage", @"proc_pidfdinfo", @"proc_pidpath",
                             @"task_read_for_pid", @"mach_port_space_info"]) {
        symbols[name] = @(dlsym(RTLD_DEFAULT, name.UTF8String) != NULL);
    }
    report[@"native_symbols"] = symbols;
    NSString *storagePath = CPContextPortApplicationSupportPath();
    NSMutableDictionary *storage = [@{@"path":storagePath, @"probe":@"not_run"} mutableCopy];
    struct stat storageInfo;
    if (stat(storagePath.fileSystemRepresentation, &storageInfo) != 0) {
        storage[@"state"] = @"unavailable";
        storage[@"errno"] = @(errno);
    } else if (!S_ISDIR(storageInfo.st_mode)) {
        storage[@"state"] = @"not_a_directory";
    } else {
        storage[@"state"] = @"directory_available";
        NSString *probePath = [storagePath stringByAppendingPathComponent:
            [NSString stringWithFormat:@".write-probe-%@", NSUUID.UUID.UUIDString]];
        int descriptor = open(probePath.fileSystemRepresentation, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
        if (descriptor < 0) {
            storage[@"probe"] = @"write_failed";
            storage[@"errno"] = @(errno);
        } else {
            const char payload[] = "ContextPort";
            char returned[sizeof(payload)] = {0};
            BOOL ok = write(descriptor, payload, sizeof(payload)) == (ssize_t)sizeof(payload) &&
                      lseek(descriptor, 0, SEEK_SET) == 0 &&
                      read(descriptor, returned, sizeof(returned)) == (ssize_t)sizeof(returned) &&
                      memcmp(payload, returned, sizeof(payload)) == 0;
            int savedErrno = errno;
            close(descriptor);
            unlink(probePath.fileSystemRepresentation);
            storage[@"probe"] = ok ? @"passed" : @"read_write_failed";
            if (!ok) storage[@"errno"] = @(savedErrno);
        }
    }
    NSString *migrationPath = [storagePath stringByAppendingPathComponent:@"ContainerMigration-v1.json"];
    NSData *migrationData = [NSData dataWithContentsOfFile:migrationPath];
    NSDictionary *migration = migrationData ?
        [NSJSONSerialization JSONObjectWithData:migrationData options:0 error:nil] : nil;
    storage[@"migration"] = [migration isKindOfClass:NSDictionary.class] ?
        migration : @{@"state":@"status_unavailable"};
    report[@"container_free_storage"] = storage;
    NSDictionary *process = CPProcessSnapshot();
    report[@"process_table"] = process[@"error"] ?
        @{@"error":process[@"error"], @"errno":process[@"errno"] ?: @0} :
        @{@"visible_count":process[@"visible_count"] ?: @0, @"coverage":process[@"coverage"] ?: @"unknown"};
    NSDictionary *selfResources = CPProcessResources(getpid(), NO);
    report[@"self_resource_probe"] = @{
        @"task_metadata":selfResources[@"task"] ? @"available" : (selfResources[@"task_error"] ?: @"unavailable"),
        @"usage_metadata":selfResources[@"usage"] ? @"available" : (selfResources[@"usage_error"] ?: @"unavailable")
    };
    // This is a source-defined implementation contract, not a runtime test.
    // Never classify an absent implementation as a device permission failure.
    report[@"implementation_contract"] = @{
        @"network_byte_counters": @{@"state":@"not_implemented", @"reason":@"Signing declaration exists; no per-process NStat collection backend"},
        @"named_launchd_services": @{@"state":@"not_implemented", @"reason":@"No launchd-wide named port catalog"},
        @"cross_process_service_graph": @{@"state":@"not_implemented", @"reason":@"No cross-task IPC attribution backend"},
        @"foreign_runtime_metadata": @{@"state":@"conditional", @"reason":@"Read-only native inspection; requires OS authorization and compatible ABI"},
        @"process_control": @{@"state":@"intentionally_excluded", @"reason":@"No unrestricted foreign task control"},
        @"container_free_install": @{@"state":@"implemented_unverified", @"reason":@"No-container signing and legacy-data migration are implemented; installed signature and device storage must still be verified"},
        @"indefinite_background_capture": @{@"state":@"intentionally_excluded", @"reason":@"Finite OS background task only"},
        @"logging": @{@"state":@"implemented_unverified", @"reason":@"Native streaming backend exists; successful event delivery requires an actual capture"},
        @"external_terminal": @{@"state":@"implemented_unverified", @"reason":@"Native spawn path exists; in-process diagnostics do not prove subprocess execution"}
    };
    report[@"diagnostic_rule"] = @"Do not infer a missing entitlement or prescribe installation changes from EPERM alone. Distinguish missing implementation, policy exclusion, missing symbol, failed OS call and untested operation.";
    report[@"logging_probe"] = @"not started; use approved diagnostic capture to verify actual event delivery";
    report[@"subprocess_probe"] = @"not executed; use reviewed terminal command to verify actual execution";
    return report;
}
