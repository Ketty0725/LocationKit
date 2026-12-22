// SPDX-License-Identifier: MIT
//
// LocationKitClient.h —— 连接 app 与 LocationKit tweak 的中间层。
// 开发者引入本文件与 LocationKitClient.m 即可调用，无需了解 Mach 细节。
// 注意：客户端运行时使用当前 App 的 CFBundleIdentifier 拼接 ".locationkit" 作为
// Mach 服务名，无需传入 -DLK_BOUND_BUNDLE_ID；插件端必须使用与该 bundle id 相同的
// BUNDLE_ID 构建，否则查找服务或鉴权会失败。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 命令完成回调。
/// @param ok        YES=鉴权通过且命令已执行；NO=拒绝或失败
/// @param state     执行后的定位服务状态（0=关，1=开）
/// @param error     失败原因；成功时为 nil
typedef void (^LocationKitCompletion)(BOOL ok, BOOL state, NSError * _Nullable error);

/// NSError domain: LocationKitClient 的错误码。
typedef NS_ENUM(NSInteger, LKClientErrorCode) {
    LKClientErrorDenied = -1,              // 鉴权拒绝（调用方 bundle id 与插件白名单不一致）
    LKClientErrorReplyInvalid = -2,        // 插件回复校验失败（尺寸/命令/序号不匹配）
    LKClientErrorBundleIDUnavailable = -3, // 无法获取当前 App 的 CFBundleIdentifier
    LKClientErrorApplyFailed = -4,         // 插件执行定位切换失败（状态未变为目标值）
    LKClientErrorBadRequest = -5,          // 请求被插件拒绝（协议或参数错误）
};

@interface LocationKitClient : NSObject

/// 同步读取当前定位服务状态（走公开 API，不经过 tweak）。
+ (BOOL)currentState;

/// 打开定位服务。
- (void)setEnabled:(BOOL)enabled completion:(LocationKitCompletion)completion;

/// 取反定位服务。
- (void)toggleWithCompletion:(LocationKitCompletion)completion;

/// 同步版（带输出状态）：打开/关闭，成功返回 YES。阻塞当前线程（最长约 2 秒），仅建议在后台线程用。
/// 只要收到插件回复（含鉴权拒绝），*resultingState 都会写入执行后的定位状态（0=关，1=开），
/// 避免调用方返回后再读 currentState 产生短暂不一致窗口。可传 NULL。
- (BOOL)setEnabledSync:(BOOL)enabled resultingState:(BOOL * _Nullable)resultingState error:(NSError * _Nullable * _Nullable)error;

/// 同步版（带输出状态）：取反，成功返回 YES，状态输出语义同上。可传 NULL。
- (BOOL)toggleSyncWithResultingState:(BOOL * _Nullable)resultingState error:(NSError * _Nullable * _Nullable)error;

/// 旧同步接口（不返回执行后状态）：阻塞当前线程（最长约 2 秒），仅建议在后台线程用。
/// 需要精确的执行后状态请使用带 resultingState 的版本。
- (BOOL)setEnabledSync:(BOOL)enabled error:(NSError * _Nullable * _Nullable)error;
- (BOOL)toggleSyncWithError:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
