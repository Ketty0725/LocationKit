// SPDX-License-Identifier: MIT
//
// LocationKit —— 注入 SpringBoard 的系统「定位服务」总开关。

#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <notify.h>
#import <os/log.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <unistd.h>

#import "LocationKitClient.h"

#ifndef KIT_PACKAGE_ID
#define KIT_PACKAGE_ID "com.ketty.locationkit"
#endif
#ifndef APELIN_BUILD_ID
#define APELIN_BUILD_ID "dev-build"
#endif

// 状态轮询：每 50ms 读一次，最多 6 次（300ms）。
#define LK_POLL_INTERVAL_US 50000
#define LK_POLL_MAX_TRIES   6

static os_log_t TweakLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create(KIT_PACKAGE_ID, "tweak");
    });
    return log;
}

@interface CLLocationManager (LocationKitPrivate)
+ (BOOL)locationServicesEnabled;
+ (void)setLocationServicesEnabled:(BOOL)enabled;
@end

static BOOL LKPrivateAPIAvailable(void) {
    Class manager = objc_getClass("CLLocationManager");
    if (manager == Nil) {
        return NO;
    }
    return [manager respondsToSelector:@selector(setLocationServicesEnabled:)];
}

static dispatch_queue_t gCommandQueue;

static void LKApply(BOOL target) {
    const char *name = target ? "on" : "off";

    if (!LKPrivateAPIAvailable()) {
        os_log_error(TweakLog(), "LocationKit unavailable: private API missing on this iOS");
        return;
    }

    BOOL before = [CLLocationManager locationServicesEnabled];
    if (before == target) {
        os_log(TweakLog(), "LocationKit already %{public}s", name);
        return;
    }

    [CLLocationManager setLocationServicesEnabled:target];

    // setter 内部同步等 locationd 的 XPC reply，返回时状态基本已变；
    // 这里仍做短轮询兜底（最多 300ms），一变即发回执。
    BOOL after = before;
    int waitedMs = 0;
    for (int i = 0; i < LK_POLL_MAX_TRIES; i++) {
        usleep(LK_POLL_INTERVAL_US);
        waitedMs += LK_POLL_INTERVAL_US / 1000;
        after = [CLLocationManager locationServicesEnabled];
        if (after == target) {
            break;
        }
    }

    if (after == target) {
        os_log(TweakLog(), "LocationKit set %{public}s: %d -> %d (waited %d ms)",
               name, before, after, waitedMs);
        notify_post(LK_NOTIFICATION_STATE_CHANGED);
    } else {
        os_log_error(TweakLog(), "LocationKit set %{public}s failed: %d -> %d (waited %d ms)",
                     name, before, after, waitedMs);
    }
}

static void LKRunCommand(NSString *command) {
    if ([command isEqualToString:@LK_NOTIFICATION_ENABLE]) {
        LKApply(YES);
    } else if ([command isEqualToString:@LK_NOTIFICATION_DISABLE]) {
        LKApply(NO);
    } else if ([command isEqualToString:@LK_NOTIFICATION_TOGGLE]) {
        LKApply(![CLLocationManager locationServicesEnabled]);
    }
}

static void LKRegisterCommandNotification(const char *name, NSString *command) {
    int token = 0;

    uint32_t status = notify_register_dispatch(name, &token, gCommandQueue, ^(int tokenIgnored) {
        (void)tokenIgnored;
        LKRunCommand(command);
    });

    if (status == NOTIFY_STATUS_OK) {
        os_log(TweakLog(), "LocationKit registered %{public}s (token=%d)", name, token);
    } else {
        os_log_error(TweakLog(), "LocationKit register failed %{public}s (status=%u)", name, status);
    }
}

__attribute__((constructor)) static void TweakInitialize(void) {
    @autoreleasepool {
        os_log(TweakLog(), "ApelinLoaded %{public}s in %{public}s", APELIN_BUILD_ID, getprogname());

        if (LKPrivateAPIAvailable()) {
            os_log(TweakLog(), "LocationKit: private API available");
        } else {
            os_log_error(TweakLog(), "LocationKit: private API not available on this iOS");
        }

        gCommandQueue = dispatch_queue_create("com.ketty.locationkit.commands", DISPATCH_QUEUE_SERIAL);

        LKRegisterCommandNotification(LK_NOTIFICATION_ENABLE, @LK_NOTIFICATION_ENABLE);
        LKRegisterCommandNotification(LK_NOTIFICATION_DISABLE, @LK_NOTIFICATION_DISABLE);
        LKRegisterCommandNotification(LK_NOTIFICATION_TOGGLE, @LK_NOTIFICATION_TOGGLE);

        os_log(TweakLog(), "LocationKit listening: enable/disable/toggle");
    }
}
