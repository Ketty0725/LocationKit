# LocationKit

注入 SpringBoard 的系统「定位服务」总开关插件，带白名单鉴权。通过 Mach IPC 供绑定的 app 调用，只有绑定的 app 才能切换系统定位开关。

- 兼容：iOS 15 及以上（已在 iOS 15.1 / 16.6 / 17.3.1，roothide / arm64e 实测）
- 形态：`LocationKit.dylib` + filter plist，注入 `com.apple.springboard`
- 通信：Mach IPC
- 鉴权：audit token → bundle id 白名单
- 依赖：`mobilesubstrate`

## 原理

CoreLocation 提供两个类方法：

```objc
+ (BOOL)locationServicesEnabled;                    // 公开 API：读状态
+ (void)setLocationServicesEnabled:(BOOL)enabled;   // 私有 API：写状态
```

只有自带 entitlement `com.apple.locationd.authorizeapplications` 的进程调用 setter 才会生效（SpringBoard 自带该权限），因此插件必须注入 SpringBoard。普通 app 直接调用 setter 不会改变状态。

> **注意：LocationKit 必须构建成独立的 dylib 并注入 SpringBoard 才能生效。**

## 鉴权机制

LocationKit 通过 Mach IPC 提供身份可验证的调用：

1. 插件注入 SpringBoard 后注册一个 Mach 服务端口；
2. 绑定的 app 通过 `LocationKitClient` 发 Mach 消息调用；
3. 插件从消息附带的 audit token 提取 pid → 可执行文件路径 → `.app/Info.plist` 的 `CFBundleIdentifier`；
4. 与白名单 `LK_BOUND_BUNDLE_ID` 比对，匹配才执行切换，否则拒绝。

因此编译时只需指定**一个**白名单 bundle id，即可做到「自己的插件只认自己的 app」，不同开发者的插件互不串扰。

## 白名单配置

白名单 bundle id 必须显式指定：插件端编译时通过 `make BUNDLE_ID=<bundle id>`（即编译宏 `LK_BOUND_BUNDLE_ID`）传入。`Service/LocationKit.h` 在未定义该宏时会直接 `#error`，`Makefile` 未传 `BUNDLE_ID` 也会报错，不再提供默认值。它必须与宿主 App `Info.plist` 的 `CFBundleIdentifier` 完全一致。

Mach 服务名会自动由白名单 id 派生为 `<白名单id>.locationkit`，绑定不同 app 时服务名不同，同设备装多个也不冲突。客户端无需传入该宏，运行时直接读取当前 App 的 `CFBundleIdentifier` 拼接 `.locationkit`。

## 编译

白名单 bundle id 作为参数传入：

```sh
make BUNDLE_ID=com.yourcompany.yourapp FINALPACKAGE=1
```

产物在 `dist/` 目录：

```
dist/
├── com.yourcompany.yourapp.LocationKit.dylib
└── com.yourcompany.yourapp.LocationKit.plist
```

### 与自己的 app 合并打包（app + dylib 目录结构）

```
你的包.deb
├── DEBIAN/
│   └── control
├── Applications/
│   └── YourApp.app/
│       ├── YourApp
│       ├── Info.plist
│       └── ...
└── Library/
    └── MobileSubstrate/
        └── DynamicLibraries/
            ├── com.yourcompany.yourapp.LocationKit.dylib
            └── com.yourcompany.yourapp.LocationKit.plist
```

## 客户端集成

把 `Client/LocationKitClient.h` / `Client/LocationKitClient.m` / `Service/LocationKit.h` 放到自己的项目中，然后：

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

// 同步版（仅后台线程）：返回是否成功，并直接拿到执行后的状态
BOOL state = NO;
NSError *err = nil;
BOOL ok = [lk toggleSyncWithResultingState:&state error:&err];
```

### 错误码与重建窗口重试

- 插件回复中的 `errCode` 明确区分失败原因，客户端会转换为 `LocationKitClient` 域下的 `NSError`：

| 错误码 | 含义 |
|---|---|
| `-1` `LKClientErrorDenied` | 鉴权拒绝（调用方 bundle id 与插件白名单不一致） |
| `-2` `LKClientErrorReplyInvalid` | 插件回复校验失败（尺寸/命令/序号不匹配） |
| `-3` `LKClientErrorBundleIDUnavailable` | 无法获取 App 的 `CFBundleIdentifier` |
| `-4` `LKClientErrorApplyFailed` | 插件执行切换失败（状态未变为目标值） |
| `-5` `LKClientErrorBadRequest` | 请求被拒绝（协议或参数错误） |

- 插件因 Mach 接收致命错误重建端口并重新注册时会有短暂窗口：客户端首次 `bootstrap_look_up` 失败会等待约 150ms 重试一次，仍失败才返回错误。

### 白名单 id 必须与宿主 App 的 bundle id 一致（必需）

- **插件端**：`BUNDLE_ID` 必须显式传入，它是唯一配置源：
  1. 插件只允许该 bundle id 的 App 通过鉴权；
  2. 插件以 `<BUNDLE_ID>.locationkit` 注册 Mach 服务；
  3. 日志 subsystem 与 `dist/` 产物文件名均来自它。

  ```sh
  make BUNDLE_ID=com.yourcompany.yourapp FINALPACKAGE=1
  ```

  未传 `BUNDLE_ID` 时 `Makefile` 直接报错；直接编译 `Service/LocationKit.h` 未定义 `LK_BOUND_BUNDLE_ID` 也会 `#error`。

- **客户端**：无需传入 `-DLK_BOUND_BUNDLE_ID`。`LocationKitClient` 运行时读取 `[NSBundle mainBundle].bundleIdentifier`，拼接 `.locationkit` 作为 Mach 服务名；`LocationKitClient.m` 以 `LK_CLIENT_ONLY` 引入 `LocationKit.h`，不会触发插件的宏检查。若读取不到 App bundle id，会返回明确错误（错误码 `-3`）。
- 若宿主 App 的其他代码需要直接 `#import "LocationKit.h"`（例如只使用 `LKRequest` / `LK_CMD_*` 定义），必须在 `#import` 前 `#define LK_CLIENT_ONLY 1`，否则会因缺少 `LK_BOUND_BUNDLE_ID` 触发 `#error`；一般业务代码只需包含 `LocationKitClient.h`。

- **唯一要求**：插件的 `BUNDLE_ID` 必须等于宿主 App 的 `CFBundleIdentifier`。如果 App 的 bundle id 发生变化，需要同步用新的 `BUNDLE_ID` 重新构建插件，并更新沙盒 entitlement 中的服务名（见下一节）。

- **构建期校验**：测试工程 `LocationKitTest/Makefile` 的 `before-package` 会检查 `Resources/Info.plist` 的 `CFBundleIdentifier` 与 `layout/.../` 中插件 dylib 文件名前缀一致，且 dylib 内包含 `<bundleid>.locationkit`，不一致会直接中断打包。

客户端无需了解 Mach 细节，lookup、消息构造、端口权、接收缓冲、超时、错误处理均已封装。

### 沙盒 App 所需 entitlement（必需）

LocationKit 通过 Mach 服务通信。若宿主 app 运行在沙盒中（例如 RootHide 环境下的普通 app），必须在 app 的 entitlements 中为服务名声明 Mach 查找例外，否则 `bootstrap_look_up` 会失败，客户端报「无法连接 LocationKit 服务」：

```xml
<key>com.apple.security.exception.mach-lookup.global-name</key>
<array>
	<string>com.yourcompany.yourapp.locationkit</string>
</array>
```

把服务名替换为实际的 `<App 的 CFBundleIdentifier>.locationkit`。Theos 工程在签名时注入该 entitlements：

```make
XXX_CODESIGN_FLAGS = -Sentitlements.plist
```

如果 app 还需要以系统应用权限运行，可同时加入 `platform-application` 与 `com.apple.private.security.no-container`（可参考测试工程 LocationKitTest 的 `entitlements.plist`）。

## 文件说明

| 文件 | 作用 |
|---|---|
| `Service/LocationKit.m` | 插件服务端：Mach 鉴权 + 切换定位，注入 SpringBoard |
| `Service/LocationKit.h` | 共享协议：消息结构、白名单宏、服务名派生 |
| `Client/LocationKitClient.h` / `.m` | 客户端库，供 app 集成调用 |

## 日志

全部日志走 `os_log`，subsystem 为白名单 bundle id（即 `LK_BOUND_BUNDLE_ID`），分类 `tweak`。

| 日志 | 含义 |
|---|---|
| `LocationKit loaded in <process>` | 插件已加载 |
| `Mach service registered: <name>` | Mach 服务注册成功 |
| `mach request ... authorized=1/0` | 收到请求及鉴权结果 |
| `LocationKit already on/off` | 目标状态与当前相同 |

## 许可

[MIT](LICENSE)
