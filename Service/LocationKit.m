// SPDX-License-Identifier: MIT
//
// LocationKit —— 带 Mach 鉴权的定位服务开关。

#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <os/log.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <pthread.h>
#import <sys/proc.h>
#import <stdlib.h>
#import <time.h>
#import <unistd.h>

#import "LocationKit.h"

#define LK_POLL_INTERVAL_US 50000
#define LK_POLL_MAX_TRIES   6

#ifndef PROC_PIDPATHINFO_MAXSIZE
#define PROC_PIDPATHINFO_MAXSIZE 4096
#endif

extern kern_return_t bootstrap_register(mach_port_t bp, const char *name, mach_port_t sp);
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
extern int csops_audittoken(pid_t pid, uint32_t ops, void *addr, size_t size, audit_token_t *audittoken);

// bsd/sys/codesign.h 中的 CS_OPS_STATUS。
#define LK_CS_OPS_STATUS 0

static os_log_t TweakLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create(LK_BOUND_BUNDLE_ID, "tweak");
    });
    return log;
}

@interface CLLocationManager (LKPrivate)
+ (BOOL)locationServicesEnabled;
+ (void)setLocationServicesEnabled:(BOOL)enabled;
@end

static BOOL LKTypeIsBOOL(const char *type) {
    return type != NULL && (type[0] == 'B' || type[0] == 'c');
}

// 校验类方法的参数数量与类型编码：getter 为 + (BOOL)locationServicesEnabled，
// setter 为 + (void)setLocationServicesEnabled:(BOOL)。
// 注意 method_getNumberOfArguments 的计数包含 self 与 _cmd。
static BOOL LKValidateClassMethod(Method method, BOOL isSetter) {
    if (method == NULL) return NO;

    char type[16] = {0};
    method_getReturnType(method, type, sizeof(type));

    if (isSetter) {
        if (type[0] != 'v') return NO;
        if (method_getNumberOfArguments(method) != 3) return NO;
        char argType[16] = {0};
        method_getArgumentType(method, 2, argType, sizeof(argType));
        return LKTypeIsBOOL(argType);
    } else {
        if (!LKTypeIsBOOL(type)) return NO;
        return method_getNumberOfArguments(method) == 2;
    }
}

// CLLocationManager 私有 API 可用性检查：类方法存在性 + 方法签名校验。
// 结果在进程生命周期内缓存，避免每次请求重复检查。
static BOOL LKPrivateAPIAvailable(void) {
    static BOOL available = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class manager = objc_getClass("CLLocationManager");
        if (manager == Nil) {
            os_log_error(TweakLog(), "LocationKit: CLLocationManager class not found");
            return;
        }

        SEL getter = @selector(locationServicesEnabled);
        SEL setter = @selector(setLocationServicesEnabled:);
        if (![manager respondsToSelector:getter]) {
            os_log_error(TweakLog(), "LocationKit: +locationServicesEnabled not available");
            return;
        }
        if (![manager respondsToSelector:setter]) {
            os_log_error(TweakLog(), "LocationKit: +setLocationServicesEnabled: not available");
            return;
        }

        Method getMethod = class_getClassMethod(manager, getter);
        Method setMethod = class_getClassMethod(manager, setter);
        if (!LKValidateClassMethod(getMethod, NO) || !LKValidateClassMethod(setMethod, YES)) {
            os_log_error(TweakLog(), "LocationKit: private API signature mismatch");
            return;
        }

        available = YES;
    });
    return available;
}

// 从 audit token 解析出调用方 bundle id。
// 返回 malloc 的 C 字符串，调用方 free；失败返回 NULL。
static char *LKBundleIDFromAuditToken(audit_token_t token) {
    pid_t pid = (pid_t)token.val[5];
    if (pid <= 0) return NULL;

    char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, pathbuf, sizeof(pathbuf)) <= 0) return NULL;

    // 用 audit token 校验 pid 自收到消息后未被复用：内核会比较 token 中的
    // pid（val[5]）与 pidversion（val[7]），任一不匹配即返回 ESRCH。
    uint32_t csFlags = 0;
    if (csops_audittoken(pid, LK_CS_OPS_STATUS, &csFlags, sizeof(csFlags), &token) != 0) return NULL;

    NSString *path = [NSString stringWithUTF8String:pathbuf];
    if (!path) return NULL;

    NSString *appDir = nil;
    if ([path hasSuffix:@".app"]) {
        appDir = path;
    } else {
        NSRange r = [path rangeOfString:@".app/" options:NSBackwardsSearch];
        if (r.location != NSNotFound) {
            appDir = [path substringToIndex:r.location + 4];
        }
    }
    if (!appDir) return NULL;

    NSString *infoPath = [appDir stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    NSString *bid = info[@"CFBundleIdentifier"];
    if (!bid) return NULL;

    return strdup([bid UTF8String]);
}

static BOOL LKApply(BOOL target) {
    if (!LKPrivateAPIAvailable()) return NO;
    BOOL before = [CLLocationManager locationServicesEnabled];
    if (before == target) return YES;
    [CLLocationManager setLocationServicesEnabled:target];
    for (int i = 0; i < LK_POLL_MAX_TRIES; i++) {
        usleep(LK_POLL_INTERVAL_US);
        if ([CLLocationManager locationServicesEnabled] == target) return YES;
    }
    return ([CLLocationManager locationServicesEnabled] == target);
}

// 接收缓冲区：请求头 + LKRequest 两个字段 + audit trailer。
typedef struct {
    mach_msg_header_t header;
    int command;
    int seq;
    mach_msg_audit_trailer_t trailer;
} LKIncomingRequest;

// 单个超大消息允许被读取并丢弃的最大尺寸；超过时销毁端口重建，避免分配过大内存。
#define LK_MAX_DRAIN_SIZE (256 * 1024)
#define LK_REBUILD_BACKOFF_MIN_US 100000
#define LK_REBUILD_BACKOFF_MAX_US 5000000

static void LKSleepMicroseconds(unsigned int us) {
    struct timespec ts;
    ts.tv_sec = (time_t)(us / 1000000);
    ts.tv_nsec = (long)(us % 1000000) * 1000L;
    nanosleep(&ts, NULL);
}

// 分配 receive 端口、插入 send right 并注册 bootstrap 服务名；失败返回 MACH_PORT_NULL。
static mach_port_t LKCreateAndRegisterServerPort(void) {
    mach_port_t task = mach_task_self();
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &port);
    if (kr != KERN_SUCCESS) {
        os_log_error(TweakLog(), "mach_port_allocate fail %d", kr);
        return MACH_PORT_NULL;
    }

    kr = mach_port_insert_right(task, port, port, MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS) {
        os_log_error(TweakLog(), "mach_port_insert_right fail %d", kr);
        mach_port_destruct(task, port, 0, MACH_PORT_TYPE_RECEIVE);
        return MACH_PORT_NULL;
    }

    kr = bootstrap_register(bootstrap_port, LK_MACH_SERVICE_NAME, port);
    if (kr != KERN_SUCCESS) {
        os_log_error(TweakLog(), "bootstrap_register fail %d (%{public}s)", kr, mach_error_string(kr));
        // 释放插入的 send right 与 receive right。
        mach_port_mod_refs(task, port, MACH_PORT_RIGHT_SEND, -1);
        mach_port_mod_refs(task, port, MACH_PORT_RIGHT_RECEIVE, -1);
        return MACH_PORT_NULL;
    }

    os_log(TweakLog(), "Mach service registered: %{public}s", LK_MACH_SERVICE_NAME);
    return port;
}

// 释放本进程持有的 send/receive 端口权；端口销毁后同名 bootstrap 服务可重新注册。
static void LKDestroyServerPort(mach_port_t port) {
    if (port == MACH_PORT_NULL) return;
    mach_port_t task = mach_task_self();
    kern_return_t kr = mach_port_mod_refs(task, port, MACH_PORT_RIGHT_SEND, -1);
    if (kr != KERN_SUCCESS) {
        os_log_error(TweakLog(), "mach_port_mod_refs(SEND,-1) fail %d", kr);
    }
    kr = mach_port_mod_refs(task, port, MACH_PORT_RIGHT_RECEIVE, -1);
    if (kr != KERN_SUCCESS) {
        os_log_error(TweakLog(), "mach_port_mod_refs(RECEIVE,-1) fail %d", kr);
    }
}

// Mach 接收循环，跑在独立线程；致命错误时自动销毁旧端口并在退避后重建服务。
static void *LKMachLoop(void *arg) {
    mach_port_t serverPort = (mach_port_t)(intptr_t)arg;

    for (;;) { // 服务生命周期循环：接收直到致命错误，然后重建端口继续
        for (;;) { // 接收循环
            LKIncomingRequest req;
            memset(&req, 0, sizeof(req));

            kern_return_t kr = mach_msg(&req.header,
                MACH_RCV_MSG | MACH_RCV_LARGE | MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
                0, sizeof(req), serverPort, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);

            if (kr == MACH_RCV_TOO_LARGE) {
                mach_msg_size_t need = req.header.msgh_size;
                BOOL drained = NO;
                if (need > 0 && need <= LK_MAX_DRAIN_SIZE) {
                    size_t bufSize = (size_t)need + sizeof(mach_msg_audit_trailer_t);
                    void *big = malloc(bufSize);
                    if (big != NULL) {
                        memset(big, 0, bufSize);
                        kr = mach_msg((mach_msg_header_t *)big,
                            MACH_RCV_MSG | MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
                            0, (mach_msg_size_t)bufSize, serverPort,
                            MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
                        free(big);
                        if (kr == KERN_SUCCESS) {
                            os_log_error(TweakLog(), "dropped oversized Mach request (size=%u)", need);
                            drained = YES;
                        } else {
                            os_log_error(TweakLog(), "drain oversized Mach request fail: %d %{public}s", kr, mach_error_string(kr));
                        }
                    } else {
                        os_log_error(TweakLog(), "oversized Mach request (%u) malloc fail", need);
                    }
                } else {
                    os_log_error(TweakLog(), "oversized Mach request too large (%u > %u)", need, (unsigned)LK_MAX_DRAIN_SIZE);
                }
                if (drained) continue;
                // 无法丢弃（超限或内存不足）：退出循环并重建端口，队列中的超大消息随旧端口销毁。
                break;
            }

            if (kr != KERN_SUCCESS) {
                os_log_error(TweakLog(), "mach rcv fail: %d %{public}s", kr, mach_error_string(kr));
                // 仅可恢复错误（被信号打断、接收超时）继续重试；
                // 端口失效（MACH_RCV_INVALID_NAME 等）等其余错误退出循环后重建端口。
                if (kr == MACH_RCV_INTERRUPTED || kr == MACH_RCV_TIMED_OUT) {
                    continue;
                }
                os_log_error(TweakLog(), "mach rcv fatal (%d), rebuilding service", kr);
                break;
            }

        // 校验消息体大小：请求应是 mach_msg_header_t + 两个 int。
        if (req.header.msgh_size != sizeof(LKRequest)) {
            os_log_error(TweakLog(), "bad request size: %u (expected %zu)",
                         req.header.msgh_size, sizeof(LKRequest));
            LKReply bad;
            memset(&bad, 0, sizeof(bad));
            bad.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
            bad.header.msgh_remote_port = req.header.msgh_remote_port;
            bad.header.msgh_local_port = MACH_PORT_NULL;
            bad.header.msgh_size = sizeof(bad);
            bad.header.msgh_id = 1;
            bad.command = -1;
            bad.seq = req.seq;
            bad.ok = 0;
            bad.enabled = [CLLocationManager locationServicesEnabled];
            bad.errCode = LK_REPLY_ERR_BAD_REQUEST;
            kr = mach_msg(&bad.header, MACH_SEND_MSG, sizeof(bad), 0,
                          MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
            if (kr != KERN_SUCCESS) {
                os_log_error(TweakLog(), "mach bad-size-reply fail: %d %{public}s", kr, mach_error_string(kr));
            }
            continue;
        }

        // 校验命令合法性。
        BOOL validCommand = (req.command == LK_CMD_ENABLE ||
                             req.command == LK_CMD_DISABLE ||
                             req.command == LK_CMD_TOGGLE);
        if (!validCommand) {
            os_log_error(TweakLog(), "bad command: %d", req.command);
            LKReply bad;
            memset(&bad, 0, sizeof(bad));
            bad.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
            bad.header.msgh_remote_port = req.header.msgh_remote_port;
            bad.header.msgh_local_port = MACH_PORT_NULL;
            bad.header.msgh_size = sizeof(bad);
            bad.header.msgh_id = 1;
            bad.command = req.command;
            bad.seq = req.seq;
            bad.ok = 0;
            bad.enabled = [CLLocationManager locationServicesEnabled];
            bad.errCode = LK_REPLY_ERR_BAD_REQUEST;
            kr = mach_msg(&bad.header, MACH_SEND_MSG, sizeof(bad), 0,
                          MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
            if (kr != KERN_SUCCESS) {
                os_log_error(TweakLog(), "mach bad-reply fail: %d %{public}s", kr, mach_error_string(kr));
            }
            continue;
        }

        char *bid = LKBundleIDFromAuditToken(req.trailer.msgh_audit);
        BOOL authorized = NO;
        if (bid && strcmp(bid, LK_BOUND_BUNDLE_ID) == 0) {
            authorized = YES;
        }
        os_log(TweakLog(), "mach request cmd=%d seq=%d pid=%d bundle=%{public}s authorized=%d",
               req.command, req.seq, (int)req.trailer.msgh_audit.val[5],
               bid ? bid : "(null)", authorized);
        if (bid) free(bid);

        int ok = 0;
        int enabled = [CLLocationManager locationServicesEnabled];
        int errCode = LK_REPLY_ERR_DENIED;
        if (authorized) {
            BOOL target;
            if (req.command == LK_CMD_ENABLE) target = YES;
            else if (req.command == LK_CMD_DISABLE) target = NO;
            else target = !enabled;
            if (LKApply(target)) {
                ok = 1;
                errCode = LK_REPLY_OK;
                enabled = [CLLocationManager locationServicesEnabled];
            } else {
                errCode = LK_REPLY_ERR_APPLY_FAILED;
            }
        }

        LKReply reply;
        memset(&reply, 0, sizeof(reply));
        reply.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
        reply.header.msgh_remote_port = req.header.msgh_remote_port;
        reply.header.msgh_local_port = MACH_PORT_NULL;
        reply.header.msgh_size = sizeof(reply);
        reply.header.msgh_id = 1;
        reply.command = req.command;
        reply.seq = req.seq;
        reply.ok = ok;
        reply.enabled = enabled;
        reply.errCode = errCode;
        kr = mach_msg(&reply.header, MACH_SEND_MSG, sizeof(reply), 0,
                      MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        if (kr != KERN_SUCCESS) {
            os_log_error(TweakLog(), "mach reply fail: %d %{public}s", kr, mach_error_string(kr));
        }
        } // 接收循环

        // 致命错误后：销毁旧端口并按指数退避重建同名服务。
        LKDestroyServerPort(serverPort);
        serverPort = MACH_PORT_NULL;

        unsigned int backoff_us = LK_REBUILD_BACKOFF_MIN_US;
        while (serverPort == MACH_PORT_NULL) {
            LKSleepMicroseconds(backoff_us);
            serverPort = LKCreateAndRegisterServerPort();
            if (serverPort == MACH_PORT_NULL) {
                backoff_us *= 2;
                if (backoff_us > LK_REBUILD_BACKOFF_MAX_US) backoff_us = LK_REBUILD_BACKOFF_MAX_US;
            }
        }
        os_log(TweakLog(), "Mach service recovered, resuming receive loop");
    } // 服务生命周期循环
    return NULL;
}

__attribute__((constructor)) static void LKInitialize(void) {
    @autoreleasepool {
        os_log(TweakLog(), "LocationKit loaded in %{public}s", getprogname());
        if (!LKPrivateAPIAvailable()) {
            os_log_error(TweakLog(), "LocationKit: private API not available");
            return;
        }

        mach_port_t port = LKCreateAndRegisterServerPort();
        if (port == MACH_PORT_NULL) return;

        pthread_t th;
        if (pthread_create(&th, NULL, LKMachLoop, (void *)(intptr_t)port) != 0) {
            os_log_error(TweakLog(), "pthread_create fail");
            LKDestroyServerPort(port);
            return;
        }
        pthread_detach(th);
    }
}
