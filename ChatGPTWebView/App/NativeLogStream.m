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
@end
typedef void *CPStream;
typedef bool (^CPEntryBlock)(CPStreamEntry *, int);
typedef void (^CPEventBlock)(CPStream, uint32_t);
typedef CPStream (*CPCreateStream)(pid_t, uint32_t, CPEntryBlock);
typedef void (*CPStreamAction)(CPStream);
typedef void (*CPSetHandler)(CPStream, CPEventBlock);

@interface CPLogBuffer : NSObject
@property(nonatomic) BOOL accepting, started, truncated;
@property(nonatomic) NSUInteger inspected, bytes, dropped;
@property(nonatomic) pid_t pid;
@property(nonatomic, copy) NSString *filter;
@property(nonatomic, copy) NSString *failure;
@property(nonatomic, strong) NSMutableArray<NSString *> *lines;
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

NSDictionary<NSString *, id> *CPLogStreamStart(NSString *filter) {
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
    buffer.pid = getpid();
    buffer.filter = filter;
    buffer.lines = [NSMutableArray array];
    // PROCESS_ONLY | NO_SENSITIVE | INFO | DEBUG. No historical replay,
    // system-wide capture, promiscuous flags or raw private payload decoding.
    const uint32_t flags = 0x1 | 0x80 | 0x100 | 0x20;
    CPStream stream = create(buffer.pid, flags, ^bool(CPStreamEntry *entry, int error) {
        @autoreleasepool {
            @synchronized (buffer) {
                if (!buffer.accepting) return true;
                if (error) {
                    buffer.failure = [NSString stringWithFormat:@"Activity stream callback error %d", error];
                    buffer.accepting = NO;
                    return true;
                }
                if (!entry || entry->pid != buffer.pid || entry->type != 0x0400) return true;
                buffer.inspected++;
                if (buffer.inspected > 4000 || buffer.lines.count >= 200 || buffer.bytes >= 12000) {
                    buffer.truncated = YES;
                    buffer.dropped++;
                    return true;
                }
                // Decode while the callback owns the entry pointer; retain
                // only bounded text, not the event object or any raw payload.
                NSString *line;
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
                    line = [NSString stringWithFormat:@"%.6f | pid %d | %@ | %@ | %@ | %@ | %@ | thread %llu | trace %llu | activity %llu | %@",
                        event.timestamp.timeIntervalSince1970, entry->pid, event.process ?: @"",
                        event.sender ?: @"", event.subsystem ?: @"", event.category ?: @"",
                        level, (unsigned long long)event.threadID, (unsigned long long)event.traceID,
                        (unsigned long long)event.activityID, body];
                } @catch (NSException *exception) {
                    buffer.failure = [NSString stringWithFormat:@"OSActivityLogMessageEvent failed: %@", exception.name];
                    buffer.accepting = NO;
                    return true;
                }
                if (buffer.filter.length && [line rangeOfString:buffer.filter options:NSCaseInsensitiveSearch].location == NSNotFound)
                    return true;
                NSUInteger size = [line lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                if (size > 12000 - buffer.bytes) {
                    buffer.truncated = YES;
                    buffer.dropped++;
                    return true;
                }
                [buffer.lines addObject:line];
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

NSDictionary<NSString *, id> *CPLogStreamStop(BOOL discard) {
    CPLogBuffer *buffer = currentBuffer;
    CPStream stream = currentStream;
    CPStreamAction cancel = cancelStream;
    if (!buffer || !stream || !cancel) return @{@"error": @"No native stream is active"};
    currentBuffer = nil;
    currentStream = NULL;
    cancelStream = NULL;
    NSDictionary *result;
    @synchronized (buffer) {
        buffer.accepting = NO;
        if (discard) {
            result = @{@"state": @"discarded"};
        } else {
            NSMutableDictionary *payload = [@{
                @"backend": @"LoggingSupport.activity_stream",
                @"pid": @(buffer.pid),
                @"stream_started": @(buffer.started),
                @"logs": [buffer.lines copy],
                @"inspected_entries": @(buffer.inspected),
                @"returned_entries": @(buffer.lines.count),
                @"dropped_entries": @(buffer.dropped),
                @"truncated": @(buffer.truncated)
            } mutableCopy];
            if (buffer.failure) payload[@"error"] = buffer.failure;
            else if (!buffer.started && buffer.inspected == 0)
                payload[@"error"] = @"No stream-start event or log entries were received";
            result = [payload copy];
        }
        [buffer.lines removeAllObjects];
        buffer.filter = @"";
    }
    cancel(stream);
    return result;
}
