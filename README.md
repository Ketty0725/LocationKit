# LocationKit

注入 SpringBoard 的系统「定位服务」总开关 tweak。通过 CoreLocation 的私有类方法切换系统定位开关，并对外提供 Darwin 通知接口，任何越狱 app 都能用几行代码调用。

- 兼容：iOS 15 及以上（已在 iOS 15.1 / 16.6 / 17.3.1，roothide / arm64e 实测）
- 形态：`LocationKit.dylib` + filter plist，注入 `com.apple.springboard`
- 依赖：`mobilesubstrate`（或等价的 tweak 注入器）

## 原理

CoreLocation 提供两个类方法：

```objc
+ (BOOL)locationServicesEnabled;                    // 公开 API：读状态
+ (void)setLocationServicesEnabled:(BOOL)enabled;   // 私有 API：写状态
```

只有自带 entitlement `com.apple.locationd.authorizeapplications` 的进程调用 setter 才会生效（SpringBoard 自带该权限），因此本 dylib 必须注入 SpringBoard。getter 是公开 API，任何进程都能直接读状态。

> **注意：LocationKit 必须构建成独立的 dylib 并注入 SpringBoard 才能生效。**
> 不要只把 `LocationKit.h` 和 `LocationKit.plist` 放进自己的 app 里直接调用——普通 app 进程没有 `com.apple.locationd.authorizeapplications` entitlement，直接调用 setter 时状态不会改变（调用会返回，但开关不变）。

## 接口（Darwin 通知）

| 通知名 | 方向 | 含义 |
|---|---|---|
| `com.ketty.locationkit.enable` | app → 插件 | 打开定位服务 |
| `com.ketty.locationkit.disable` | app → 插件 | 关闭定位服务 |
| `com.ketty.locationkit.toggle` | app → 插件 | 取反 |
| `com.ketty.locationkit.stateChanged` | 插件 → app | 状态确实改变后发出 |

> 接口没有权限控制：`notify_post` 是全局广播，任何进程（含未越狱的 App Store app）都能触发切换。

## app 集成

导入 `LocationKit.h`（已内置 `#include <notify.h>`）：

```objc
#import <CoreLocation/CoreLocation.h>
#import "LocationKit.h"

// 发命令
notify_post(LK_NOTIFICATION_ENABLE);
notify_post(LK_NOTIFICATION_DISABLE);
notify_post(LK_NOTIFICATION_TOGGLE);

// 读状态（公开 API，任何进程可读）
BOOL enabled = [CLLocationManager locationServicesEnabled];

// 可选：监听回执刷新界面
int token = 0;
notify_register_dispatch(LK_NOTIFICATION_STATE_CHANGED, &token,
                         dispatch_get_main_queue(), ^(int t) {
    BOOL on = [CLLocationManager locationServicesEnabled];
    // 更新 UI
});
```

## 日志

全部日志走 `os_log`，subsystem 为 `com.ketty.locationkit`，分类 `tweak`。

| 日志 | 含义 |
|---|---|
| `ApelinLoaded <build> in <process>` | 插件已加载 |
| `private API available` / `not available` | 私有 setter 是否存在 |
| `registered <name> (token=…)` | 通知注册成功 |
| `LocationKit set on/off: 1 -> 0 (waited N ms)` | 切换成功 |
| `set … failed` | 300ms 内状态未改变 |
| `already on/off` | 目标状态与当前相同，未做任何事 |

## 许可

MIT
