#import "Embedded.h"
#import <Security/Security.h>
#import <dlfcn.h>
#import <unistd.h>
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
    NSArray<NSString *> *keys = @[@"platform-application", @"com.apple.private.security.no-sandbox",
        @"com.apple.private.security.container-required", @"com.apple.private.security.no-container",
        @"proc_info-allow", @"com.apple.private.logging.stream", @"com.apple.private.network.statistics"];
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
    NSDictionary *process = CPProcessSnapshot();
    report[@"process_table"] = process[@"error"] ?
        @{@"error":process[@"error"], @"errno":process[@"errno"] ?: @0} :
        @{@"visible_count":process[@"visible_count"] ?: @0, @"coverage":process[@"coverage"] ?: @"unknown"};
    NSDictionary *selfResources = CPProcessResources(getpid(), NO);
    report[@"self_resource_probe"] = @{
        @"task_metadata":selfResources[@"task"] ? @"available" : (selfResources[@"task_error"] ?: @"unavailable"),
        @"usage_metadata":selfResources[@"usage"] ? @"available" : (selfResources[@"usage_error"] ?: @"unavailable")
    };
    report[@"logging_probe"] = @"not started; use approved diagnostic capture to verify actual event delivery";
    report[@"subprocess_probe"] = @"not executed; use reviewed terminal command to verify actual execution";
    return report;
}
