// SPDX-License-Identifier: MIT

#import "LocationKitClient.h"
#import <CoreLocation/CoreLocation.h>
#import <mach/mach.h>
#import <mach/mig.h>
#import "LocationKit.h"

extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *name, mach_port_t *sp);

// 单次命令的超时时间。
static const NSTimeInterval kLKTimeout = 2.0;

static NSString * const LKErrorDomain = @"LocationKitClient";

// 内部把一次 Mach 往返包成同步函数，成功返回 YES 并把结果写回 reply。
static BOOL LKSendCommandSync(int command, int *outOk, int *outState, NSError **error) {
    mach_port_t port;
    kern_return_t kr = bootstrap_look_up(bootstrap_port, LKS_MACH_SERVICE_NAME, &port);
    if (kr != KERN_SUCCESS) {
        if (error) {
            *error = [NSError errorWithDomain:LKErrorDomain code:kr
                userInfo:@{NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"无法连接 LocationKit 服务: %s", mach_error_string(kr)]}];
        }
        return NO;
    }

    LKSRequest req;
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
    LKSReply *reply = (LKSReply *)buf;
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

    // 校验回复序号与请求一致，防止服务端错乱。
    if (reply->seq != req.seq) {
        if (error) {
            *error = [NSError errorWithDomain:LKErrorDomain code:-2
                userInfo:@{NSLocalizedDescriptionKey:@"回复序号不匹配"}];
        }
        return NO;
    }

    if (outOk) *outOk = reply->ok;
    if (outState) *outState = reply->enabled;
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
    int command = enabled ? LKS_CMD_ENABLE : LKS_CMD_DISABLE;
    [self sendCommand:command completion:completion];
}

- (void)toggleWithCompletion:(LocationKitCompletion)completion {
    [self sendCommand:LKS_CMD_TOGGLE completion:completion];
}

- (BOOL)setEnabledSync:(BOOL)enabled error:(NSError * _Nullable * _Nullable)error {
    int command = enabled ? LKS_CMD_ENABLE : LKS_CMD_DISABLE;
    int ok = 0, state = 0;
    if (!LKSendCommandSync(command, &ok, &state, error)) return NO;
    if (!ok) {
        if (error) {
            *error = [NSError errorWithDomain:LKErrorDomain code:-1
                userInfo:@{NSLocalizedDescriptionKey:@"鉴权拒绝（bundle id 不在白名单）"}];
        }
        return NO;
    }
    return YES;
}

- (BOOL)toggleSyncWithError:(NSError * _Nullable * _Nullable)error {
    int ok = 0, state = 0;
    if (!LKSendCommandSync(LKS_CMD_TOGGLE, &ok, &state, error)) return NO;
    if (!ok) {
        if (error) {
            *error = [NSError errorWithDomain:LKErrorDomain code:-1
                userInfo:@{NSLocalizedDescriptionKey:@"鉴权拒绝（bundle id 不在白名单）"}];
        }
        return NO;
    }
    return YES;
}

- (void)sendCommand:(int)command completion:(LocationKitCompletion)completion {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int ok = 0, state = 0;
        NSError *err = nil;
        BOOL sent = LKSendCommandSync(command, &ok, &state, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!sent) {
                if (completion) completion(NO, [self.class currentState], err);
            } else if (ok) {
                if (completion) completion(YES, state != 0, nil);
            } else {
                NSError *denied = [NSError errorWithDomain:LKErrorDomain code:-1
                    userInfo:@{NSLocalizedDescriptionKey:@"鉴权拒绝（bundle id 不在白名单）"}];
                if (completion) completion(NO, state != 0, denied);
            }
        });
    });
}

@end
