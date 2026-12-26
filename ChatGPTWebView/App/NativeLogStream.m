#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/time.h>

// Minimal log-message ABI from LLVM ActivityStreamSPI, also used by Antoine.
// No raw private payload decoding. Private framework is loaded only on Start.
// The published stream header starts with event type and process ID.
// Let LoggingSupport's own event class decode the remaining entry ABI.
typedef struct {
    uint32_t type;
    pid_t pid;
} CPStreamEntry;
@protocol CPLogMessageEvent <NSObject>
- (instancetype)initWithEntry:(CPStreamEntry *)entry;
- (NSString *)eventMessage;
- (NSString *)subsystem;
- (NSString *)category;
- (NSString *)process;
- (NSString *)sender;
- (NSDate *)timestamp;
- (uint8_t)messageType;
- (uint64_t)threadID;
- (uint64_t)traceID;
- (uint64_t)activityID;
- (uint64_t)machTimestamp;
- (uint64_t)parentActivityID;
- (uint64_t)processUniqueID;
- (BOOL)persisted;
- (NSString *)processImagePath;
- (NSString *)senderImagePath;
- (NSUUID *)processImageUUID;
@end
typedef void *CPStream;
typedef bool (^CPEntryBlock)(CPStreamEntry *, int);
typedef void (^CPEventBlock)(CPStream, uint32_t);
typedef CPStream (*CPCreateStream)(pid_t, uint32_t, CPEntryBlock);
typedef void (*CPStreamAction)(CPStream);
typedef void (*CPSetHandler)(CPStream, CPEventBlock);

@interface CPLogBuffer : NSObject
@property(nonatomic) BOOL accepting, started, truncated;
@property(nonatomic) NSUInteger inspected, bytes, dropped, filtered, evicted, rateCount;
@property(nonatomic) NSTimeInterval rateWindow;
@property(nonatomic) pid_t pid;
@property(nonatomic, copy) NSString *token;
@property(nonatomic, copy) NSDictionary *options;
@property(nonatomic, copy) NSString *failure;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *records;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *sizes;
@end
@implementation CPLogBuffer
@end

// Lifecycle is serialized on the Swift main actor. Callback data is protected
// by its own lock. Cancel never runs while holding the callback lock.
static CPStream currentStream;
static CPLogBuffer *currentBuffer;
static CPStreamAction cancelStream;
static NSString *CPString(const char *value) {
    if (!value) return @"";
    size_t length = strnlen(value, 4096);
    return [[NSString alloc] initWithBytes:value length:length encoding:NSUTF8StringEncoding] ?: @"[Invalid UTF-8]";
}

static BOOL CPMatches(NSString *value, NSDictionary *rule) {
    NSString *text = rule[@"value"];
    if (!text.length) return YES;
    NSString *mode = rule[@"match"];
    value = value ?: @"";
    if ([mode isEqualToString:@"equals"]) return [value caseInsensitiveCompare:text] == NSOrderedSame;
    if ([mode isEqualToString:@"notEquals"]) return [value caseInsensitiveCompare:text] != NSOrderedSame;
    if ([mode isEqualToString:@"prefix"]) return [value rangeOfString:text options:NSCaseInsensitiveSearch | NSAnchoredSearch].location != NSNotFound;
    if ([mode isEqualToString:@"suffix"]) return [value rangeOfString:text options:NSCaseInsensitiveSearch | NSAnchoredSearch | NSBackwardsSearch].location != NSNotFound;
    BOOL found = [value rangeOfString:text options:NSCaseInsensitiveSearch].location != NSNotFound;
    return [mode isEqualToString:@"notContains"] ? !found : found;
}

static NSDictionary *CPSnapshot(CPLogBuffer *buffer, BOOL records) {
    NSMutableDictionary *payload = [@{
        @"backend": @"LoggingSupport.activity_stream",
        @"pid": @(buffer.pid),
        @"stream_started": @(buffer.started),
        @"accepting": @(buffer.accepting),
        @"inspected_entries": @(buffer.inspected),
        @"returned_entries": @(buffer.records.count),
        @"filtered_entries": @(buffer.filtered),
        @"dropped_entries": @(buffer.dropped),
        @"evicted_entries": @(buffer.evicted),
        @"truncated": @(buffer.truncated)
    } mutableCopy];
    if (records) payload[@"logs"] = [buffer.records copy];
    if (buffer.failure) payload[@"error"] = buffer.failure;
    return [payload copy];
}

NSDictionary<NSString *, id> *CPLogStreamStart(NSDictionary *options, NSString *token) {
    if (currentStream || currentBuffer) return @{@"error": @"A native stream is already active"};
    static void *handle;
    if (!handle) handle = dlopen("/System/Library/PrivateFrameworks/LoggingSupport.framework/LoggingSupport", RTLD_NOW | RTLD_LOCAL);
    if (!handle) return @{@"error": CPString(dlerror())};
    CPCreateStream create = (CPCreateStream)dlsym(handle, "os_activity_stream_for_pid");
    CPStreamAction resume = (CPStreamAction)dlsym(handle, "os_activity_stream_resume");
    CPStreamAction cancel = (CPStreamAction)dlsym(handle, "os_activity_stream_cancel");
    CPSetHandler events = (CPSetHandler)dlsym(handle, "os_activity_stream_set_event_handler");
    // Antoine 1.3.1 imports this class and initializes it with the stream
    // entry pointer. Do not depend on an alternate formatting SPI.
    Class decoder = NSClassFromString(@"OSActivityLogMessageEvent");
    if (!create || !resume || !cancel || !events || !decoder)
        return @{@"error": @"Required LoggingSupport stream functions or OSActivityLogMessageEvent unavailable"};
    SEL required[] = {@selector(initWithEntry:), @selector(eventMessage),
        @selector(subsystem), @selector(category), @selector(process),
        @selector(sender), @selector(timestamp), @selector(messageType),
        @selector(threadID), @selector(traceID), @selector(activityID)};
    for (NSUInteger i = 0; i < sizeof(required) / sizeof(required[0]); i++) {
        if (!class_getInstanceMethod(decoder, required[i]))
            return @{@"error": [NSString stringWithFormat:@"Missing decoder selector %@", NSStringFromSelector(required[i])]};
    }
    CPLogBuffer *buffer = [CPLogBuffer new];
    buffer.accepting = YES;
    NSString *scope = options[@"scope"];
    if ([scope isEqualToString:@"current"]) buffer.pid = getpid();
    else if ([scope isEqualToString:@"pid"] && [options[@"pid"] intValue] > 0) buffer.pid = [options[@"pid"] intValue];
    else if ([scope isEqualToString:@"device"]) buffer.pid = -1;
    else return @{@"error": @"Invalid native stream scope"};
    buffer.token = token;
    buffer.options = [options copy];
    buffer.records = [NSMutableArray array];
    buffer.sizes = [NSMutableArray array];
    // NO_SENSITIVE is mandatory; no private-data, arbitrary flags, payload
    // or global diagnostic switches. PROCESS_ONLY scopes a selected PID.
    uint32_t flags = 0x80 | (buffer.pid > 0 ? 0x1 : 0);
    if ([options[@"includeInfo"] boolValue]) flags |= 0x100;
    if ([options[@"includeDebug"] boolValue]) flags |= 0x20;
    if ([options[@"historical"] boolValue]) flags |= 0x8;
    CPStream stream = create(buffer.pid, flags, ^bool(CPStreamEntry *entry, int error) {
        @autoreleasepool {
            @synchronized (buffer) {
                if (!buffer.accepting) return true;
                if (error) {
                    buffer.failure = [NSString stringWithFormat:@"Activity stream callback error %d", error];
                    buffer.accepting = NO;
                    return true;
                }
                if (!entry || (buffer.pid > 0 && entry->pid != buffer.pid) ||
                    (entry->type != 0x0400 && entry->type != 0x0480)) return true;
                buffer.inspected++;
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                if (now - buffer.rateWindow >= 1.0) { buffer.rateWindow = now; buffer.rateCount = 0; }
                if (++buffer.rateCount > 400) {
                    buffer.truncated = YES;
                    buffer.dropped++;
                    return true;
                }
                // Decode while the callback owns the entry pointer; retain
                // only bounded text, not the event object or any raw payload.
                NSDictionary *record;
                @try {
                    id<CPLogMessageEvent> event = [(id<CPLogMessageEvent>)[decoder alloc] initWithEntry:entry];
                    if (!event) {
                        buffer.dropped++;
                        buffer.truncated = YES;
                        return true;
                    }
                    NSString *body = event.eventMessage ?: @"";
                    if (body.length > 4096) {
                        body = [body substringWithRange:[body rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 4096)]];
                        buffer.truncated = YES;
                    }
                    NSString *level;
                    switch (event.messageType) {
                        case 0x00: level = @"default"; break;
                        case 0x01: level = @"info"; break;
                        case 0x02: level = @"debug"; break;
                        case 0x10: level = @"error"; break;
                        case 0x11: level = @"fault"; break;
                        default: level = [NSString stringWithFormat:@"type 0x%02x", event.messageType];
                    }
                    if (![buffer.options[@"levels"] containsObject:level] ||
                        !CPMatches(body, buffer.options[@"message"]) ||
                        !CPMatches(event.process, buffer.options[@"process"]) ||
                        !CPMatches(event.subsystem, buffer.options[@"subsystem"]) ||
                        !CPMatches(event.category, buffer.options[@"category"])) {
                        buffer.filtered++;
                        return true;
                    }
                    record = @{
                        @"timestamp": @(event.timestamp.timeIntervalSince1970),
                        @"processID": @(entry->pid), @"process": event.process ?: @"",
                        @"sender": event.sender ?: @"", @"subsystem": event.subsystem ?: @"",
                        @"category": event.category ?: @"", @"level": level,
                        @"messageType": @(event.messageType), @"eventType": @(entry->type),
                        @"threadID": [NSString stringWithFormat:@"%llu", (unsigned long long)event.threadID],
                        @"entryTraceID": [NSString stringWithFormat:@"%llu", (unsigned long long)event.traceID],
                        @"activityID": [NSString stringWithFormat:@"%llu", (unsigned long long)event.activityID],
                        @"eventMessage": body
                    };
                    // Optional fields from Antoine's CodableEntry schema.
                    // Missing selectors do not fabricate values or prevent
                    // basic streaming on another supported OS version.
                    NSMutableDictionary *full = [record mutableCopy];
                    if ([event respondsToSelector:@selector(machTimestamp)])
                        full[@"machTimestamp"] = [NSString stringWithFormat:@"%llu", (unsigned long long)event.machTimestamp];
                    if ([event respondsToSelector:@selector(parentActivityID)])
                        full[@"parentActivityID"] = [NSString stringWithFormat:@"%llu", (unsigned long long)event.parentActivityID];
                    if ([event respondsToSelector:@selector(processUniqueID)])
                        full[@"processUniqueID"] = [NSString stringWithFormat:@"%llu", (unsigned long long)event.processUniqueID];
                    if ([event respondsToSelector:@selector(persisted)]) full[@"persisted"] = @(event.persisted);
                    if ([event respondsToSelector:@selector(processImagePath)] && event.processImagePath)
                        full[@"processImagePath"] = event.processImagePath;
                    if ([event respondsToSelector:@selector(senderImagePath)] && event.senderImagePath)
                        full[@"senderImagePath"] = event.senderImagePath;
                    if ([event respondsToSelector:@selector(processImageUUID)] && event.processImageUUID)
                        full[@"processImageUUID"] = event.processImageUUID.UUIDString;
                    record = [full copy];
                } @catch (NSException *exception) {
                    buffer.failure = [NSString stringWithFormat:@"OSActivityLogMessageEvent failed: %@", exception.name];
                    buffer.accepting = NO;
                    return true;
                }
                NSError *encodingError = nil;
                NSData *encoded = [NSJSONSerialization dataWithJSONObject:record options:0 error:&encodingError];
                if (!encoded) {
                    buffer.failure = encodingError.localizedDescription ?: @"Cannot encode native log event";
                    buffer.accepting = NO;
                    return true;
                }
                NSUInteger size = encoded.length + 1;
                if (size > 12000) { buffer.truncated = YES; buffer.dropped++; return true; }
                // Keep the latest matching events for long sessions. Report
                // every eviction; the oldest records are not silently lost.
                while (buffer.records.count >= 200 || buffer.bytes + size > 12000) {
                    buffer.bytes -= buffer.sizes.firstObject.unsignedIntegerValue;
                    [buffer.sizes removeObjectAtIndex:0];
                    [buffer.records removeObjectAtIndex:0];
                    buffer.evicted++;
                    buffer.truncated = YES;
                }
                [buffer.records addObject:record];
                [buffer.sizes addObject:@(size)];
                buffer.bytes += size;
                return true;
            }
        }
    });
    if (!stream) return @{@"error": @"LoggingSupport refused to create the process stream"};
    events(stream, ^(CPStream ignored, uint32_t event) {
        @autoreleasepool {
            @synchronized (buffer) {
                if (!buffer.accepting) return;
                if (event == 1) buffer.started = YES;
                if (event == 2 || event == 3) {
                    buffer.failure = event == 3 ? @"LoggingSupport reported stream failure" : @"LoggingSupport stopped the stream unexpectedly";
                    buffer.accepting = NO;
                }
            }
        }
    });
    currentBuffer = buffer;
    currentStream = stream;
    cancelStream = cancel;
    resume(stream);
    return @{@"state": @"start_requested", @"pid": @(buffer.pid), @"backend": @"LoggingSupport.activity_stream"};
}

NSDictionary<NSString *, id> *CPLogStreamSnapshot(NSString *token, BOOL includeRecords) {
    CPLogBuffer *buffer = currentBuffer;
    if (!buffer || ![buffer.token isEqualToString:token]) return @{@"error": @"No matching native stream"};
    @synchronized (buffer) { return CPSnapshot(buffer, includeRecords); }
}

NSDictionary<NSString *, id> *CPLogStreamStop(NSString *token, BOOL discard) {
    CPLogBuffer *buffer = currentBuffer;
    CPStream stream = currentStream;
    CPStreamAction cancel = cancelStream;
    if (!buffer || !stream || !cancel || ![buffer.token isEqualToString:token])
        return @{@"error": @"No matching native stream"};
    currentBuffer = nil;
    currentStream = NULL;
    cancelStream = NULL;
    NSDictionary *result;
    @synchronized (buffer) {
        buffer.accepting = NO;
        if (discard) {
            result = @{@"state": @"discarded"};
        } else {
            NSMutableDictionary *payload = [CPSnapshot(buffer, YES) mutableCopy];
            if (!buffer.failure && !buffer.started && buffer.inspected == 0)
                payload[@"error"] = @"No stream-start event or log entries were received";
            result = [payload copy];
        }
        [buffer.records removeAllObjects];
        [buffer.sizes removeAllObjects];
        buffer.options = @{};
        buffer.bytes = 0;
    }
    cancel(stream);
    return result;
}
