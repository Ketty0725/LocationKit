// SPDX-License-Identifier: MIT
//
// LocationKitClient.h —— 供越狱 app 调用的接口定义。
//
// 用法（app 侧不需要任何私有 API，也不需要 entitlement）：
//   1. 用 notify_post() 发下面任一命令通知，插件会在 SpringBoard 里执行；
//   2. 用公开 API [CLLocationManager locationServicesEnabled] 读当前状态。
//
// 前提：本 app 必须随包安装 LocationKit 插件（注入 SpringBoard），
//       否则命令不会被执行——普通 app 进程没有修改定位服务开关的权限。
//
// 兼容 iOS 15+；已在 iOS 15.1 / 16.6 / 17.3.1（roothide / arm64e）实测。

#ifndef LOCATIONKIT_CLIENT_H
#define LOCATIONKIT_CLIENT_H

#include <notify.h>

// 命令：打开定位服务
#define LK_NOTIFICATION_ENABLE        "com.ketty.locationkit.enable"
// 命令：关闭定位服务
#define LK_NOTIFICATION_DISABLE       "com.ketty.locationkit.disable"
// 命令：取反
#define LK_NOTIFICATION_TOGGLE        "com.ketty.locationkit.toggle"
// 回执：状态确实改变后，由插件发出（只在真的变化时发，未变化不发）
#define LK_NOTIFICATION_STATE_CHANGED "com.ketty.locationkit.stateChanged"

/*
 集成示例：

 #import <notify.h>
 #import <CoreLocation/CoreLocation.h>
 #import "LocationKitClient.h"

 // 打开 / 关闭 / 取反
 notify_post(LK_NOTIFICATION_ENABLE);
 notify_post(LK_NOTIFICATION_DISABLE);
 notify_post(LK_NOTIFICATION_TOGGLE);

 // 读取当前状态（公开 API，任何进程都能读）
 BOOL enabled = [CLLocationManager locationServicesEnabled];

 // 可选：监听回执后刷新界面
 int token = 0;
 notify_register_dispatch(LK_NOTIFICATION_STATE_CHANGED, &token,
                          dispatch_get_main_queue(), ^(int t) {
     BOOL on = [CLLocationManager locationServicesEnabled];
     // 更新 UI
 });
 */

#endif /* LOCATIONKIT_CLIENT_H */
