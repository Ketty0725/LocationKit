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
#import <unistd.h>

#import "LocationKit.h"

#ifndef APELIN_BUILD_ID
#define APELIN_BUILD_ID "dev-build"
#endif

#define LKS_POLL_INTERVAL_US 50000
#define LKS_POLL_MAX_TRIES   6

#ifndef PROC_PIDPATHINFO_MAXSIZE
#define PROC_PIDPATHINFO_MAXSIZE 4096
#endif

extern kern_return_t bootstrap_register(mach_port_t bp, const char *name, mach_port_t sp);
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

static os_log_t TweakLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create("com.ketty.locationkit", "tweak");
    });
    return log;
}

@interface CLLocationManager (LKSPrivate)
+ (BOOL)locationServicesEnabled;
+ (void)setLocationServicesEnabled:(BOOL)enabled;
@end

static BOOL LKSPrivateAPIAvailable(void) {
    Class manager = objc_getClass("CLLocationManager");
    if (manager == Nil) return NO;
    return [manager respondsToSelector:@selector(setLocationServicesEnabled:)];
}

// 从 audit token 解析出调用方 bundle id。
// 返回 malloc 的 C 字符串，调用方 free；失败返回 NULL。
static char *LKSBundleIDFromAuditToken(audit_token_t token) {
    pid_t pid = (pid_t)token.val[5];
    if (pid <= 0) return NULL;

    char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, pathbuf, sizeof(pathbuf)) <= 0) return NULL;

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

static BOOL LKSApply(BOOL target) {
    if (!LKSPrivateAPIAvailable()) return NO;
    BOOL before = [CLLocationManager locationServicesEnabled];
    if (before == target) return YES;
    [CLLocationManager setLocationServicesEnabled:target];
    for (int i = 0; i < LKS_POLL_MAX_TRIES; i++) {
        usleep(LKS_POLL_INTERVAL_US);
        if ([CLLocationManager locationServicesEnabled] == target) return YES;
    }
    return ([CLLocationManager locationServicesEnabled] == target);
}

// Mach 接收循环，跑在独立线程。
static void *LKSMachLoop(void *arg) {
    mach_port_t serverPort = (mach_port_t)(intptr_t)arg;
    for (;;) {
        struct {
            mach_msg_header_t header;
            int command;
            int seq;
            mach_msg_audit_trailer_t trailer;
        } req;
        memset(&req, 0, sizeof(req));

        kern_return_t kr = mach_msg(&req.header,
            MACH_RCV_MSG | MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
            0, sizeof(req), serverPort, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        if (kr != KERN_SUCCESS) {
            os_log_error(TweakLog(), "mach rcv fail: %d %{public}s", kr, mach_error_string(kr));
            continue;
        }

        // 校验消息体大小：请求应是 mach_msg_header_t + 两个 int。
        if (req.header.msgh_size != sizeof(LKSRequest)) {
            os_log_error(TweakLog(), "bad request size: %u (expected %zu)",
                         req.header.msgh_size, sizeof(LKSRequest));
            LKSReply bad;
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
            kr = mach_msg(&bad.header, MACH_SEND_MSG, sizeof(bad), 0,
                          MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
            if (kr != KERN_SUCCESS) {
                os_log_error(TweakLog(), "mach bad-size-reply fail: %d %{public}s", kr, mach_error_string(kr));
            }
            continue;
        }

        // 校验命令合法性。
        BOOL validCommand = (req.command == LKS_CMD_ENABLE ||
                             req.command == LKS_CMD_DISABLE ||
                             req.command == LKS_CMD_TOGGLE);
        if (!validCommand) {
            os_log_error(TweakLog(), "bad command: %d", req.command);
            LKSReply bad;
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
            kr = mach_msg(&bad.header, MACH_SEND_MSG, sizeof(bad), 0,
                          MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
            if (kr != KERN_SUCCESS) {
                os_log_error(TweakLog(), "mach bad-reply fail: %d %{public}s", kr, mach_error_string(kr));
            }
            continue;
        }

        char *bid = LKSBundleIDFromAuditToken(req.trailer.msgh_audit);
        BOOL authorized = NO;
        if (bid && strcmp(bid, LKS_BOUND_BUNDLE_ID) == 0) {
            authorized = YES;
        }
        os_log(TweakLog(), "mach request cmd=%d seq=%d pid=%d bundle=%{public}s authorized=%d",
               req.command, req.seq, (int)req.trailer.msgh_audit.val[5],
               bid ? bid : "(null)", authorized);
        if (bid) free(bid);

        int ok = 0;
        int enabled = [CLLocationManager locationServicesEnabled];
        if (authorized) {
            BOOL target;
            if (req.command == LKS_CMD_ENABLE) target = YES;
            else if (req.command == LKS_CMD_DISABLE) target = NO;
            else target = !enabled;
            if (LKSApply(target)) {
                ok = 1;
                enabled = [CLLocationManager locationServicesEnabled];
            }
        }

        LKSReply reply;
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
        kr = mach_msg(&reply.header, MACH_SEND_MSG, sizeof(reply), 0,
                      MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        if (kr != KERN_SUCCESS) {
            os_log_error(TweakLog(), "mach reply fail: %d %{public}s", kr, mach_error_string(kr));
        }
    }
    return NULL;
}

__attribute__((constructor)) static void LKSInitialize(void) {
    @autoreleasepool {
        os_log(TweakLog(), "ApelinLoaded %{public}s in %{public}s", APELIN_BUILD_ID, getprogname());
        if (!LKSPrivateAPIAvailable()) {
            os_log_error(TweakLog(), "LocationKit: private API not available");
            return;
        }

        mach_port_t task = mach_task_self();
        mach_port_t port = MACH_PORT_NULL;
        kern_return_t kr = mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &port);
        if (kr != KERN_SUCCESS) { os_log_error(TweakLog(), "mach_port_allocate fail %d", kr); return; }

        kr = mach_port_insert_right(task, port, port, MACH_MSG_TYPE_MAKE_SEND);
        if (kr != KERN_SUCCESS) {
            os_log_error(TweakLog(), "mach_port_insert_right fail %d", kr);
            mach_port_destruct(task, port, 0, MACH_PORT_TYPE_RECEIVE);
            return;
        }

        kr = bootstrap_register(bootstrap_port, LKS_MACH_SERVICE_NAME, port);
        if (kr != KERN_SUCCESS) {
            os_log_error(TweakLog(), "bootstrap_register fail %d (%{public}s)", kr, mach_error_string(kr));
            mach_port_deallocate(task, port);
            mach_port_destruct(task, port, 0, MACH_PORT_TYPE_RECEIVE);
            return;
        }
        os_log(TweakLog(), "Mach service registered: %{public}s", LKS_MACH_SERVICE_NAME);

        pthread_t th;
        pthread_create(&th, NULL, LKSMachLoop, (void *)(intptr_t)port);
        pthread_detach(th);
    }
}
