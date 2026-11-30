# LocationKit

注入 SpringBoard 的系统「定位服务」总开关 tweak，带白名单鉴权。通过 Mach IPC 供绑定的 app 调用，只有白名单内的 app 才能切换系统定位开关。

- 兼容：iOS 15 及以上（已在 iOS 15.1 / 16.6 / 17.3.1，roothide / arm64e 实测）
- 形态：`LocationKit.dylib` + filter plist，注入 `com.apple.springboard`
- 通信：Mach IPC（非 Darwin 通知）
- 鉴权：audit token → bundle id 白名单
- 依赖：`mobilesubstrate`（或等价的 tweak 注入器）

## 原理

CoreLocation 提供两个类方法：

```objc
+ (BOOL)locationServicesEnabled;                    // 公开 API：读状态
+ (void)setLocationServicesEnabled:(BOOL)enabled;   // 私有 API：写状态
```

只有自带 entitlement `com.apple.locationd.authorizeapplications` 的进程调用 setter 才会生效（SpringBoard 自带该权限），因此本 dylib 必须注入 SpringBoard。普通 app 直接调用 setter 不会改变状态。

> **注意：LocationKit 必须构建成独立的 dylib 并注入 SpringBoard 才能生效。**
> 不要只把 `LocationKitClient.h/.m` 放进自己的 app 里直接调用——普通 app 进程没有 `com.apple.locationd.authorizeapplications` entitlement，直接调用 setter 时状态不会改变。

## 鉴权机制

LocationKit 不采用 Darwin 通知（通知是匿名的，接收方拿不到发送者身份），而是通过 Mach IPC 提供身份可验证的调用：

1. tweak 注入 SpringBoard 后注册一个 Mach 服务端口；
2. 绑定的 app 通过 `LocationKitClient` 发 Mach 消息调用；
3. tweak 从消息附带的 audit token 提取 pid → 可执行文件路径 → `.app/Info.plist` 的 `CFBundleIdentifier`；
4. 与白名单 `LKS_BOUND_BUNDLE_ID` 比对，匹配才执行切换，否则拒绝。

因此每个开发者编译时只需指定**一个**白名单 bundle id，即可做到「自己的 tweak 只认自己的 app」，不同开发者的 tweak 互不串扰。

## 白名单配置

白名单 bundle id 通过编译宏 `LKS_BOUND_BUNDLE_ID` 指定，默认值是 `com.ketty.locationkit.test`（见 `LocationKit.h`）。

Theos 里在 Makefile 指定：

```make
LocationKit_CFLAGS = -DLKS_BOUND_BUNDLE_ID=\"com.yourcompany.yourapp\"
```

Apelin 里在 `apelin-project.json` 的 `configurations.<Debug|Release>.defines` 指定：

```json
"defines": {
  "LKS_BOUND_BUNDLE_ID": "\"com.yourcompany.yourapp\""
}
```

Mach 服务名会自动由白名单 id 派生为 `<白名单id>.locationkit`，不同开发者绑定不同 app 时服务名不同，同设备装多个也不冲突。

## 客户端集成

把 `LocationKitClient.h` / `LocationKitClient.m` / `LocationKit.h` 三个文件加入你的 app 项目，然后：

```objc
#import "LocationKitClient.h"

LocationKitClient *lk = [LocationKitClient new];

// 打开定位
[lk setEnabled:YES completion:^(BOOL ok, BOOL state, NSError *e) {
    // ok=YES 表示鉴权通过且已切换，state 是切换后的状态
}];

// 取反
[lk toggleWithCompletion:^(BOOL ok, BOOL state, NSError *e) {
    // ...
}];

// 同步读当前状态（公开 API，任何进程可读）
BOOL on = [LocationKitClient currentState];
```

客户端无需了解 Mach 细节，lookup、消息构造、端口权、接收缓冲、超时、错误处理均已封装。

## 文件说明

| 文件 | 作用 |
|---|---|
| `LocationKit.m` | tweak 服务端：Mach 鉴权 + 切换定位，注入 SpringBoard |
| `LocationKit.h` | 共享协议：消息结构、白名单宏、服务名派生 |
| `LocationKit.plist` | substrate filter，注入 `com.apple.springboard` |
| `LocationKitClient.h` / `.m` | 客户端库，供 app 集成调用 |

## 日志

全部日志走 `os_log`，subsystem 为 `com.ketty.locationkit`，分类 `tweak`。

| 日志 | 含义 |
|---|---|
| `ApelinLoaded <build> in <process>` | 插件已加载 |
| `Mach service registered: <name>` | Mach 服务注册成功 |
| `mach request ... authorized=1/0` | 收到请求及鉴权结果 |
| `LocationKit already on/off` | 目标状态与当前相同 |

## 许可

MIT
