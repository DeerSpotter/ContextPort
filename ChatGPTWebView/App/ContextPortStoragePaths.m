#import "Embedded.h"
#import <dlfcn.h>
#import <TargetConditionals.h>

NSString *CPContextPortApplicationSupportPath(void) {
    return @"/var/mobile/Library/Application Support/ContextPort";
}

NSString *CPContextPortDocumentsPath(void) {
    return @"/var/mobile/Documents/ContextPort";
}

NSString *CPContextPortCachesPath(void) {
    return @"/var/mobile/Library/Caches/ContextPort";
}

NSString *CPContextPortTemporaryPath(void) {
    return @"/var/mobile/Library/Caches/ContextPort/Temporary";
}

// Inspect only the installed app identity. If the optional entitlement API
// is unavailable, use the system home location to choose a WebKit store.
// A simulator has its normal app data container.
BOOL CPContextPortIsContainerFree(void) {
#if TARGET_OS_SIMULATOR
#if DEBUG
    if ([[NSProcessInfo processInfo].arguments containsObject:@"-ContextPortForceContainerFree"]) {
        return YES;
    }
#endif
    return NO;
#else
    typedef CFTypeRef (*CPCreateTask)(CFAllocatorRef);
    typedef CFTypeRef (*CPCopyEntitlement)(CFTypeRef, CFStringRef, CFErrorRef *);
    CPCreateTask create = (CPCreateTask)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
    CPCopyEntitlement copy = (CPCopyEntitlement)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    if (create && copy) {
        CFTypeRef task = create(kCFAllocatorDefault);
        if (task) {
            CFErrorRef error = NULL;
            CFTypeRef value = copy(task, CFSTR("com.apple.private.security.no-container"), &error);
            BOOL present = value && CFGetTypeID(value) == CFBooleanGetTypeID()
                && CFBooleanGetValue((CFBooleanRef)value);
            if (value) CFRelease(value);
            if (error) CFRelease(error);
            CFRelease(task);
            if (present) return YES;
        }
    }
    return [NSHomeDirectory() rangeOfString:@"/Containers/Data/Application/"].location == NSNotFound;
#endif
}
