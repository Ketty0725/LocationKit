// SPDX-License-Identifier: MIT
//
// LocationKitClient.h —— 连接 app 与 LocationKit tweak 的中间层。
// 开发者引入本文件与 LocationKitClient.m 即可调用，无需了解 Mach 细节。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 命令完成回调。
/// @param ok        YES=鉴权通过且命令已执行；NO=拒绝或失败
/// @param state     执行后的定位服务状态（0=关，1=开）
/// @param error     失败原因；成功时为 nil
typedef void (^LocationKitCompletion)(BOOL ok, BOOL state, NSError * _Nullable error);

@interface LocationKitClient : NSObject

/// 同步读取当前定位服务状态（走公开 API，不经过 tweak）。
+ (BOOL)currentState;

/// 打开定位服务。
- (void)setEnabled:(BOOL)enabled completion:(LocationKitCompletion)completion;

/// 取反定位服务。
- (void)toggleWithCompletion:(LocationKitCompletion)completion;

/// 同步版：打开/关闭，返回是否成功。阻塞当前线程（最长约 2 秒），仅建议在后台线程用。
- (BOOL)setEnabledSync:(BOOL)enabled error:(NSError * _Nullable * _Nullable)error;

/// 同步版：取反，返回是否成功。阻塞当前线程（最长约 2 秒），仅建议在后台线程用。
- (BOOL)toggleSyncWithError:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
