#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/time.h>

// Minimal log-message ABI from LLVM ActivityStreamSPI, also used by Antoine.
// No raw private payload decoding. Private framework is loaded only on Start.
typedef struct {
    uint64_t traceID, timestamp, thread;
    const uint8_t *imageUUID;
    const char *imagePath;
    struct timeval time;
    struct timezone zone;
    uint32_t offset;
    const char *format;
    const uint8_t *buffer;
    size_t bufferSize;
    const uint8_t *privateData;
    size_t privateDataSize;
    const char *subsystem;
    const char *category;
    uint32_t oversizeID;
    uint8_t ttl;
    bool persisted;
} CPStreamLog;
typedef struct {
    uint32_t type;
    pid_t pid;
    uint64_t processID;
    const uint8_t *processUUID;
    const char *processPath;
    uint64_t activityID, parentID;
    CPStreamLog log;
} CPStreamEntry;
typedef void *CPStream;
typedef bool (^CPEntryBlock)(CPStreamEntry *, int);
typedef void (^CPEventBlock)(CPStream, uint32_t);
typedef CPStream (*CPCreateStream)(pid_t, uint32_t, CPEntryBlock);
typedef void (*CPStreamAction)(CPStream);
typedef void (*CPSetHandler)(CPStream, CPEventBlock);
typedef char *(*CPFormatMessage)(CPStreamLog *);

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
    CPFormatMessage format = (CPFormatMessage)dlsym(handle, "os_log_copy_formatted_message");
    if (!create || !resume || !cancel || !events || !format)
        return @{@"error": @"Required LoggingSupport stream or formatting symbols unavailable"};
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
                // Never access privateData. The OS formatter interprets the
                // public log message with the no-sensitive stream flag.
                char *message = format(&entry->log);
                if (!message) return true;
                NSString *body = CPString(message);
                free(message);
                NSString *line = [NSString stringWithFormat:@"%lld.%06d | pid %d | %@ | %@ | %@",
                    (long long)entry->log.time.tv_sec, (int)entry->log.time.tv_usec,
                    entry->pid, CPString(entry->log.subsystem), CPString(entry->log.category), body];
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
