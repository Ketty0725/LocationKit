// SPDX-License-Identifier: MIT

#import "LocationKitClient.h"
#import <CoreLocation/CoreLocation.h>
#import <mach/mach.h>
#import <mach/mig.h>
#include <unistd.h>
// 客户端不参与插件白名单配置，服务名在运行时由 App 的 CFBundleIdentifier 推导。
#define LK_CLIENT_ONLY 1
#import "LocationKit.h"

extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *name, mach_port_t *sp);

// 单次命令的超时时间。
static const NSTimeInterval kLKTimeout = 2.0;
// 插件服务重建/重新注册窗口很短，首次 bootstrap_look_up 失败后等待约 150ms 重试一次。
static const useconds_t kLKLookupRetryDelayUS = 150 * 1000;

static NSString * const LKErrorDomain = @"LocationKitClient";

// 把插件回复的 errCode 转为对调用方有意义的 NSError。
static NSError *LKServerErrorForCode(int errCode) {
    NSInteger code;
    NSString *message;
    switch (errCode) {
        case LK_REPLY_ERR_APPLY_FAILED:
            code = LKClientErrorApplyFailed;
            message = @"切换定位失败（私有 API 调用后状态未变为目标值）";
            break;
        case LK_REPLY_ERR_BAD_REQUEST:
            code = LKClientErrorBadRequest;
            message = @"请求被 LocationKit 拒绝（协议或参数错误）";
            break;
        case LK_REPLY_ERR_DENIED:
            code = LKClientErrorDenied;
            message = @"鉴权拒绝（调用方 bundle id 与插件白名单不一致）";
            break;
        default:
            code = LKClientErrorDenied;
            message = [NSString stringWithFormat:@"LocationKit 返回未知错误码（%d）", errCode];
            break;
    }
    return [NSError errorWithDomain:LKErrorDomain code:code
        userInfo:@{NSLocalizedDescriptionKey: message}];
}

// 客户端实际查找的 Mach 服务名：<当前 App 的 CFBundleIdentifier>.locationkit。
static NSString *LKClientServiceName(void) {
    NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
    if (bundleID.length == 0) return nil;
    return [bundleID stringByAppendingString:[NSString stringWithUTF8String:LK_MACH_SERVICE_SUFFIX]];
}

// 内部把一次 Mach 往返包成同步函数，成功返回 YES 并把结果写回 reply。
static BOOL LKSendCommandSync(int command, int *outOk, int *outState, int *outErrCode, NSError **error) {
    NSString *serviceName = LKClientServiceName();
    if (serviceName.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:LKErrorDomain code:LKClientErrorBundleIDUnavailable
                userInfo:@{NSLocalizedDescriptionKey:
                    @"无法获取当前 App 的 CFBundleIdentifier，无法推导 LocationKit 服务名"}];
        }
        return NO;
    }

    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = bootstrap_look_up(bootstrap_port, serviceName.UTF8String, &port);
    if (kr != KERN_SUCCESS) {
        // 插件因接收错误正在重建端口并重新注册时，lookup 会有短暂失败窗口：等待后重试一次。
        usleep(kLKLookupRetryDelayUS);
        port = MACH_PORT_NULL;
        kr = bootstrap_look_up(bootstrap_port, serviceName.UTF8String, &port);
    }
    if (kr != KERN_SUCCESS) {
        if (error) {
            *error = [NSError errorWithDomain:LKErrorDomain code:kr
                userInfo:@{NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"无法连接 LocationKit 服务 %@: %s", serviceName, mach_error_string(kr)]}];
        }
        return NO;
    }

    LKRequest req;
    memset(&req, 0, sizeof(req));
    req.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
    req.header.msgh_remote_port = port;
    req.header.msgh_local_port = mig_get_reply_port();
    req.header.msgh_size = sizeof(req);
    req.header.msgh_id = 1;
    req.command = command;
    req.seq = arc4random();

    kr = mach_msg(&req.header, MACH_SEND_MSG, sizeof(req), 0,
                  MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    // 消息已携带发送权副本，这里立即释放 bootstrap_look_up 返回的 send right，
    // 否则每次调用都会泄漏一个端口权（覆盖发送成功与失败两条路径）。
    mach_port_deallocate(mach_task_self(), port);
    if (kr != KERN_SUCCESS) {
        mig_dealloc_reply_port(req.header.msgh_local_port);
        if (error) {
            *error = [NSError errorWithDomain:LKErrorDomain code:kr
                userInfo:@{NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"发送失败: %s", mach_error_string(kr)]}];
        }
        return NO;
    }

    // 大缓冲接收：内核会附加 trailer，40 字节不够会 MACH_RCV_TOO_LARGE。
    uint8_t buf[512];
    memset(buf, 0, sizeof(buf));
    LKReply *reply = (LKReply *)buf;
    kr = mach_msg(&reply->header, MACH_RCV_MSG, 0, sizeof(buf),
                  req.header.msgh_local_port,
                  (mach_msg_timeout_t)(kLKTimeout * 1000.0),
                  MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) {
        mig_dealloc_reply_port(req.header.msgh_local_port);
        if (error) {
            NSString *msg = (kr == MACH_RCV_TIMED_OUT)
                ? @"等待回复超时"
                : [NSString stringWithFormat:@"接收回复失败: %s", mach_error_string(kr)];
            *error = [NSError errorWithDomain:LKErrorDomain code:kr
                userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }
    mig_dealloc_reply_port(req.header.msgh_local_port);

    // 校验回复完整性：尺寸、msgh_id、命令、序号都应与请求/协议一致，防止错乱回复被误接受。
    if (reply->header.msgh_size < sizeof(LKReply) ||
        reply->header.msgh_id != req.header.msgh_id ||
        reply->command != command ||
        reply->seq != req.seq) {
        if (error) {
            *error = [NSError errorWithDomain:LKErrorDomain code:LKClientErrorReplyInvalid
                userInfo:@{NSLocalizedDescriptionKey:@"回复校验失败（尺寸/命令/序号不匹配）"}];
        }
        return NO;
    }

    if (outOk) *outOk = reply->ok;
    if (outState) *outState = reply->enabled;
    if (outErrCode) *outErrCode = reply->errCode;
    return YES;
}

@interface LocationKitClient ()
- (void)sendCommand:(int)command completion:(LocationKitCompletion)completion;
@end

@implementation LocationKitClient

+ (BOOL)currentState {
    return [CLLocationManager locationServicesEnabled];
}

- (void)setEnabled:(BOOL)enabled completion:(LocationKitCompletion)completion {
    int command = enabled ? LK_CMD_ENABLE : LK_CMD_DISABLE;
    [self sendCommand:command completion:completion];
}

- (void)toggleWithCompletion:(LocationKitCompletion)completion {
    [self sendCommand:LK_CMD_TOGGLE completion:completion];
}

- (BOOL)setEnabledSync:(BOOL)enabled resultingState:(BOOL * _Nullable)resultingState error:(NSError * _Nullable * _Nullable)error {
    int command = enabled ? LK_CMD_ENABLE : LK_CMD_DISABLE;
    int ok = 0, state = 0, errCode = 0;
    if (!LKSendCommandSync(command, &ok, &state, &errCode, error)) return NO;

    // 只要收到插件回复（含鉴权拒绝、切换失败），都把回复中的当前状态回写给调用方。
    if (resultingState) *resultingState = (state != 0);

    if (!ok) {
        if (error) *error = LKServerErrorForCode(errCode);
        return NO;
    }
    return YES;
}

- (BOOL)toggleSyncWithResultingState:(BOOL * _Nullable)resultingState error:(NSError * _Nullable * _Nullable)error {
    int ok = 0, state = 0, errCode = 0;
    if (!LKSendCommandSync(LK_CMD_TOGGLE, &ok, &state, &errCode, error)) return NO;

    if (resultingState) *resultingState = (state != 0);

    if (!ok) {
        if (error) *error = LKServerErrorForCode(errCode);
        return NO;
    }
    return YES;
}

- (BOOL)setEnabledSync:(BOOL)enabled error:(NSError * _Nullable * _Nullable)error {
    return [self setEnabledSync:enabled resultingState:NULL error:error];
}

- (BOOL)toggleSyncWithError:(NSError * _Nullable * _Nullable)error {
    return [self toggleSyncWithResultingState:NULL error:error];
}

- (void)sendCommand:(int)command completion:(LocationKitCompletion)completion {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int ok = 0, state = 0, errCode = 0;
        NSError *err = nil;
        BOOL sent = LKSendCommandSync(command, &ok, &state, &errCode, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!sent) {
                if (completion) completion(NO, [self.class currentState], err);
            } else if (ok) {
                if (completion) completion(YES, state != 0, nil);
            } else {
                if (completion) completion(NO, state != 0, LKServerErrorForCode(errCode));
            }
        });
    });
}

@end
