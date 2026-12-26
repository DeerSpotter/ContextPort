#import "Embedded.h"
#import <mach/mach.h>
#import <mach/mach_error.h>
#import <mach/mach_time.h>
#import <sys/socket.h>
#import <sys/sysctl.h>
#import <sys/proc.h>
#import <netdb.h>
#import <arpa/inet.h>
#import <sys/un.h>
#import <fcntl.h>
#import <dlfcn.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>
#if __has_include(<sys/proc_info.h>)
#import <sys/proc_info.h>
#define CP_HAS_PROC_INFO 1
#else
#define CP_HAS_PROC_INFO 0
#endif

// Stable Darwin libproc ABI prefixes documented in XNU proc_info.h. The
// symbols are present in CocoaTop_TS.ipa. Resolve at runtime on iOS; require
// exact returned lengths. No task attachment or access-policy modification.
typedef int (*CPPidInfo)(int, int, uint64_t, void *, int);
typedef int (*CPFdInfo)(int, int, int, void *, int);
typedef int (*CPUsage)(int, int, void *);
typedef struct {
    uint64_t virtualSize, residentSize, user, system, threadsUser, threadsSystem;
    int32_t policy, faults, pageins, cowFaults, messagesSent, messagesReceived;
    int32_t machCalls, unixCalls, switches, threadCount, running, priority;
} CPTaskInfo;
typedef struct {
    uint64_t user, system;
    int32_t cpu, policy, state, flags, sleepTime, currentPriority, priority, maxPriority;
    char name[64];
} CPThreadInfo;
typedef struct { int32_t fd; uint32_t type; } CPFD;
typedef struct {
    uint8_t uuid[16];
    uint64_t user, system, packageWakeups, interruptWakeups, pageins, wired;
    uint64_t resident, footprint, start, exit;
    uint64_t childUser, childSystem, childPackageWakeups, childInterruptWakeups;
    uint64_t childPageins, childElapsed, diskRead, diskWrite;
} CPUsageV2;
_Static_assert(sizeof(CPTaskInfo) == 96, "Darwin taskinfo ABI");
_Static_assert(sizeof(CPThreadInfo) == 112, "Darwin threadinfo ABI");
_Static_assert(sizeof(CPFD) == 8, "Darwin descriptor ABI");
_Static_assert(sizeof(CPUsageV2) == 160, "Darwin rusage v2 ABI");

static NSString *CPDiagnosticError(NSString *operation, int code) {
    return [NSString stringWithFormat:@"%@: %s (errno %d)", operation, strerror(code), code];
}
static NSString *CPText(const char *s, size_t n) {
    return [[NSString alloc] initWithBytes:s length:strnlen(s,n) encoding:NSUTF8StringEncoding] ?: @"[invalid UTF-8]";
}
static NSString *CPFDKind(uint32_t type) {
    switch (type) {
        case 0: return @"AppleTalk";
        case 1: return @"vnode";
        case 2: return @"socket";
        case 3: return @"shared memory";
        case 4: return @"semaphore";
        case 5: return @"kqueue";
        case 6: return @"pipe";
        case 7: return @"filesystem events";
        case 9: return @"network policy";
        default: return [NSString stringWithFormat:@"type %u",type];
    }
}
static NSString *CPSocketAddress(int fd, BOOL peer) {
    struct sockaddr_storage address;
    socklen_t length = sizeof(address);
    int result = peer ? getpeername(fd, (struct sockaddr *)&address, &length) :
                        getsockname(fd, (struct sockaddr *)&address, &length);
    if (result != 0) return nil;
    if (address.ss_family == AF_UNIX) return @"UNIX socket";
    char host[NI_MAXHOST], service[NI_MAXSERV];
    if (getnameinfo((struct sockaddr *)&address, length, host, sizeof(host), service, sizeof(service),
                    NI_NUMERICHOST | NI_NUMERICSERV) != 0) return nil;
    return [NSString stringWithFormat:@"%s:%s",host,service];
}
#if CP_HAS_PROC_INFO
static void CPDescribeSocket(struct socket_info *sock, NSMutableDictionary *row) {
    row[@"family"] = @(sock->soi_family);
    row[@"protocol"] = @(sock->soi_protocol);
    row[@"socket_type"] = @(sock->soi_type);
    row[@"socket_kind"] = @(sock->soi_kind);
    const struct in_sockinfo *ip = NULL;
    if (sock->soi_kind == SOCKINFO_TCP) {
        ip = &sock->soi_proto.pri_tcp.tcpsi_ini;
        row[@"tcp_state"] = @(sock->soi_proto.pri_tcp.tcpsi_state);
    } else if (sock->soi_kind == SOCKINFO_IN) {
        ip = &sock->soi_proto.pri_in;
    }
    if (ip) {
        char local[INET6_ADDRSTRLEN], peer[INET6_ADDRSTRLEN];
        int family = (ip->insi_vflag & INI_IPV6) && !(ip->insi_vflag & INI_IPV4) ? AF_INET6 : AF_INET;
        const void *l = family == AF_INET6 ? (const void *)&ip->insi_laddr.ina_6 : (const void *)&ip->insi_laddr.ina_46.i46a_addr4;
        const void *p = family == AF_INET6 ? (const void *)&ip->insi_faddr.ina_6 : (const void *)&ip->insi_faddr.ina_46.i46a_addr4;
        if (inet_ntop(family,l,local,sizeof(local))) row[@"local"] = [NSString stringWithFormat:@"%s:%u",local,ntohs((uint16_t)ip->insi_lport)];
        if (inet_ntop(family,p,peer,sizeof(peer))) row[@"peer"] = [NSString stringWithFormat:@"%s:%u",peer,ntohs((uint16_t)ip->insi_fport)];
    } else if (sock->soi_kind == SOCKINFO_UN) {
        row[@"local"] = CPText(sock->soi_proto.pri_un.unsi_addr.ua_sun.sun_path,sizeof(sock->soi_proto.pri_un.unsi_addr.ua_sun.sun_path));
        row[@"peer"] = CPText(sock->soi_proto.pri_un.unsi_caddr.ua_sun.sun_path,sizeof(sock->soi_proto.pri_un.unsi_caddr.ua_sun.sun_path));
    } else if (sock->soi_kind == SOCKINFO_KERN_CTL) {
        row[@"kernel_control"] = CPText(sock->soi_proto.pri_kern_ctl.kcsi_name,sizeof(sock->soi_proto.pri_kern_ctl.kcsi_name));
    }
}
#endif
static NSDictionary *CPSelfPorts(void) {
    mach_port_name_array_t names = NULL;
    mach_port_type_array_t types = NULL;
    mach_msg_type_number_t count = 0, typeCount = 0;
    kern_return_t result = mach_port_names(mach_task_self(), &names, &count, &types, &typeCount);
    if (result != KERN_SUCCESS)
        return @{@"error": [NSString stringWithFormat:@"mach_port_names: %s (%d)",mach_error_string(result),result]};
    NSMutableArray *ports = [NSMutableArray array];
    for (mach_msg_type_number_t i = 0; i < MIN(MIN(count,typeCount),2048); i++) {
        mach_port_type_t t = types[i];
        NSMutableArray *rights = [NSMutableArray array];
        if (t & MACH_PORT_TYPE_SEND) [rights addObject:@"send"];
        if (t & MACH_PORT_TYPE_RECEIVE) [rights addObject:@"receive"];
        if (t & MACH_PORT_TYPE_SEND_ONCE) [rights addObject:@"send-once"];
        if (t & MACH_PORT_TYPE_PORT_SET) [rights addObject:@"port-set"];
        if (t & MACH_PORT_TYPE_DEAD_NAME) [rights addObject:@"dead-name"];
        [ports addObject:@{@"name": @(names[i]), @"rights": [rights componentsJoinedByString:@", "]}];
    }
    if (names) vm_deallocate(mach_task_self(), (vm_address_t)names, count * sizeof(*names));
    if (types) vm_deallocate(mach_task_self(), (vm_address_t)types, typeCount * sizeof(*types));
    return @{@"entries": ports, @"count": @(count), @"truncated": @(count > 2048 || count != typeCount),
        @"evidence": @"ContextPort's own Mach namespace. Names are task-local; matching names do not identify service clients."};
}

NSDictionary<NSString *, id> *CPProcessResources(int pid, BOOL details) {
    if (pid <= 0) return @{@"error": @"Invalid PID"};
    NSMutableDictionary *out = [@{@"pid": @(pid), @"sample_uptime": @(NSProcessInfo.processInfo.systemUptime),
        @"backend": @"Darwin libproc (existing process permissions)"} mutableCopy];
    CPPidInfo info = (CPPidInfo)dlsym(RTLD_DEFAULT,"proc_pidinfo");
    CPUsage usage = (CPUsage)dlsym(RTLD_DEFAULT,"proc_pid_rusage");
    if (usage) {
        CPUsageV2 r = {0};
        errno = 0;
        if (usage(pid,2,&r) == 0) {
            out[@"usage"] = @{@"user_ns": @(r.user), @"system_ns": @(r.system),
                @"resident_bytes": @(r.resident), @"footprint_bytes": @(r.footprint),
                @"wired_bytes": @(r.wired), @"pageins": @(r.pageins),
                @"interrupt_wakeups": @(r.interruptWakeups), @"idle_wakeups": @(r.packageWakeups),
                @"disk_read_bytes": @(r.diskRead), @"disk_written_bytes": @(r.diskWrite),
                @"start_token": [NSString stringWithFormat:@"%llu",(unsigned long long)r.start]};
        } else out[@"usage_error"] = CPDiagnosticError(@"proc_pid_rusage",errno ?: EIO);
    } else out[@"usage_error"] = @"proc_pid_rusage symbol unavailable";
    if (details && pid == getpid()) out[@"ports"] = CPSelfPorts();
    if (!info) { out[@"task_error"] = @"proc_pidinfo symbol unavailable"; return out; }
    CPTaskInfo t = {0};
    errno = 0;
    int size = info(pid,4,0,&t,sizeof(t));
    if (size == sizeof(t)) {
        out[@"task"] = @{@"resident_bytes": @(t.residentSize), @"virtual_bytes": @(t.virtualSize),
            @"threads": @(t.threadCount), @"running_threads": @(t.running), @"priority": @(t.priority),
            @"faults": @(t.faults), @"pageins": @(t.pageins), @"cow_faults": @(t.cowFaults),
            @"messages_sent": @(t.messagesSent), @"messages_received": @(t.messagesReceived),
            @"mach_syscalls": @(t.machCalls), @"unix_syscalls": @(t.unixCalls), @"context_switches": @(t.switches)};
    } else out[@"task_error"] = CPDiagnosticError(@"PROC_PIDTASKINFO",errno ?: EIO);
    if (!details) return out;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 3;
    uint64_t threadIDs[2048] = {0};
    errno = 0;
    size = info(pid,6,0,threadIDs,sizeof(threadIDs));
    if (size > 0 && size <= sizeof(threadIDs) && size % sizeof(uint64_t) == 0) {
        NSMutableArray *threads = [NSMutableArray array];
        for (int i = 0; i < size / sizeof(uint64_t); i++) {
            if (NSProcessInfo.processInfo.systemUptime >= deadline) break;
            CPThreadInfo th = {0};
            NSMutableDictionary *row = [@{@"id": [NSString stringWithFormat:@"%llu",(unsigned long long)threadIDs[i]]} mutableCopy];
            errno = 0;
            int n = info(pid,15,threadIDs[i],&th,sizeof(th));
            if (n == sizeof(th)) {
                [row addEntriesFromDictionary:@{@"name": CPText(th.name,sizeof(th.name)), @"state": @(th.state),
                    @"cpu_percent": @(th.cpu / 10.0), @"priority": @(th.currentPriority),
                    @"user_time_raw": @(th.user), @"system_time_raw": @(th.system)}];
            } else row[@"error"] = CPDiagnosticError(@"PROC_PIDTHREADID64INFO",errno ?: EIO);
            [threads addObject:row];
        }
        out[@"threads"] = threads;
        out[@"threads_truncated"] = @(size == sizeof(threadIDs) || threads.count < size / sizeof(uint64_t));
    } else out[@"threads_error"] = CPDiagnosticError(@"PROC_PIDLISTTHREADS",errno ?: EIO);
    CPFD fds[2048] = {0};
    errno = 0;
    size = info(pid,1,0,fds,sizeof(fds));
    if (size > 0 && size <= sizeof(fds) && size % sizeof(CPFD) == 0) {
        NSMutableArray *entries = [NSMutableArray array];
#if CP_HAS_PROC_INFO
        CPFdInfo fdinfo = (CPFdInfo)dlsym(RTLD_DEFAULT,"proc_pidfdinfo");
#endif
        for (int i = 0; i < size / sizeof(CPFD); i++) {
            if (NSProcessInfo.processInfo.systemUptime >= deadline) break;
            int fd = fds[i].fd;
            NSMutableDictionary *row = [@{@"fd": @(fd), @"kind": CPFDKind(fds[i].type)} mutableCopy];
            if (pid == getpid()) {
                if (fds[i].type == 1) {
                    char path[4096] = {0};
                    if (fcntl(fd,F_GETPATH,path) == 0) row[@"path"] = CPText(path,sizeof(path));
                    else row[@"error"] = CPDiagnosticError(@"F_GETPATH",errno);
                } else if (fds[i].type == 2) {
                    int kind = 0; socklen_t len = sizeof(kind);
                    if (getsockopt(fd,SOL_SOCKET,SO_TYPE,&kind,&len) == 0) row[@"socket_type"] = @(kind);
                    NSString *local = CPSocketAddress(fd,NO), *peer = CPSocketAddress(fd,YES);
                    if (local) row[@"local"] = local;
                    if (peer) row[@"peer"] = peer;
                }
            } else {
#if CP_HAS_PROC_INFO
                if (fdinfo && fds[i].type == 1) {
                    struct vnode_fdinfowithpath v = {0};
                    errno = 0;
                    int n = fdinfo(pid,fd,PROC_PIDFDVNODEPATHINFO,&v,sizeof(v));
                    if (n == sizeof(v)) row[@"path"] = CPText(v.pvip.vip_path,sizeof(v.pvip.vip_path));
                    else row[@"error"] = CPDiagnosticError(@"PROC_PIDFDVNODEPATHINFO",errno ?: EIO);
                } else if (fdinfo && fds[i].type == 2) {
                    struct socket_fdinfo sock = {0};
                    errno = 0;
                    int n = fdinfo(pid,fd,PROC_PIDFDSOCKETINFO,&sock,sizeof(sock));
                    if (n == sizeof(sock)) {
                        CPDescribeSocket(&sock.psi,row);
                    } else row[@"error"] = CPDiagnosticError(@"PROC_PIDFDSOCKETINFO",errno ?: EIO);
                } else if (fds[i].type == 1 || fds[i].type == 2) row[@"error"] = @"proc_pidfdinfo unavailable";
#else
                if (fds[i].type == 1 || fds[i].type == 2) row[@"error"] = @"SDK does not expose descriptor detail ABI";
#endif
            }
            [entries addObject:row];
        }
        out[@"descriptors"] = entries;
        out[@"descriptors_truncated"] = @(size == sizeof(fds) || entries.count < size / sizeof(CPFD));
    } else out[@"descriptors_error"] = CPDiagnosticError(@"PROC_PIDLISTFDS",errno ?: EIO);
    if (pid != getpid()) out[@"ports"] = @{@"error": @"For foreign Mach rights, use the explicit runtime metadata inspection button."};
    return out;
}
