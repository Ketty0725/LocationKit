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

## 接口（Darwin 通知）

| 通知名 | 方向 | 含义 |
|---|---|---|
| `com.ketty.locationkit.enable` | app → 插件 | 打开定位服务 |
| `com.ketty.locationkit.disable` | app → 插件 | 关闭定位服务 |
| `com.ketty.locationkit.toggle` | app → 插件 | 取反 |
| `com.ketty.locationkit.stateChanged` | 插件 → app | 状态确实改变后发出 |

> 接口没有权限控制：`notify_post` 是全局广播，任何进程（含未越狱的 App Store app）都能触发切换。

## 构建 dylib

本仓库提供的是 tweak 的 dylib 源码，通常不单独作为 deb 发布，而是集成到你自己的 app 里一起分发。编译产物是 `LocationKit.dylib` 与 `LocationKit.plist`（filter），两者需一起放入 `/Library/MobileSubstrate/DynamicLibraries/`。

### 方式一：Apelin（设备上直接构建，推荐）

在越狱设备上用 Apelin 构建，通常把 dylib 作为 app 项目的第二个产品，与 app 打成同一个 deb：

1. 用 tweak 模板创建项目（注入 `com.apple.springboard`），或在你已有的 app 项目里新增一个 dylib 产品。
2. 把 `Tweak.m`、`LocationKit.h` 放入项目（例如 `Tweak/` 目录），`LocationKit.plist` 放项目根目录。
3. 在 `apelin-project.json` 里加一个 dylib 产品：
   ```json
   {
     "id": "tweak", "type": "dylib", "name": "LocationKit",
     "sources": ["Tweak/*.m"], "headerSearchPaths": ["Tweak"],
     "objcARC": true, "frameworks": ["Foundation", "CoreLocation"]
   }
   ```
   app 产品的 `headerSearchPaths` 也加上 `Tweak`，并 `#import "LocationKit.h"` 使用。
4. `package.layout` 里加：
   ```json
   { "path": "/Applications/YourApp.app", "product": "app" },
   { "path": "/Library/MobileSubstrate/DynamicLibraries/LocationKit.dylib", "product": "tweak" },
   { "path": "/Library/MobileSubstrate/DynamicLibraries/LocationKit.plist", "file": "LocationKit.plist" }
   ```
   `package.depends` 加 `mobilesubstrate`。
5. 构建即得到一个同时装 app 与 LocationKit 的 deb，用户只装一次。

### 方式二：Theos

```make
TWEAK_NAME = LocationKit
LocationKit_FILES = Tweak.m
LocationKit_FRAMEWORKS = Foundation CoreLocation
LocationKit_CFLAGS = -fobjc-arc
LocationKit_FILTERS = com.apple.springboard
ARCHS = arm64 arm64e
IPHONEOS_DEPLOYMENT_TARGET = 15.0
include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
```

- `LocationKit_FILTERS = com.apple.springboard` 让 Theos 自动生成 filter plist；也可以用本仓库提供的 `LocationKit.plist`。
- `Tweak.m` 通过 `#import "LocationKit.h"` 引用头文件，两者放同一目录即可。
- 编译出的 `LocationKit.dylib` 与 filter plist 一起放入你 app 的 deb 的 `/Library/MobileSubstrate/DynamicLibraries/` 即可。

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

## 排查

- **点了没反应**：确认 dylib 与 plist 装在同一目录、plist Filter 为 `com.apple.springboard`、已 respring、`mobilesubstrate` 已装。
- **状态不变**：普通进程直接调私有 setter 无效，必须由注入 SpringBoard 的插件执行。

## 许可

MIT
