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

白名单 bundle id 通过编译宏 `LK_BOUND_BUNDLE_ID` 指定，默认值是 `com.yourcompany.yourapp`（见 `Service/LocationKit.h`）。构建时由 `build.sh` 脚本传入（见下方构建章节）。

Mach 服务名会自动由白名单 id 派生为 `<白名单id>.locationkit`，绑定不同 app 时服务名不同，同设备装多个也不冲突。

## 构建 dylib（build.sh）

本仓库源码分为两部分：`Service/` 下是**插件本体**（构建成 dylib），`Client/` 下是**客户端库**（放进你自己的 app 项目集成）。

### 哪些文件构建成 dylib

`Service/` 目录下的三个文件构成插件本体：

| 文件 | 作用 |
|---|---|
| `Service/LocationKit.m` | 插件服务端实现（Mach 鉴权 + 切换定位）|
| `Service/LocationKit.h` | 共享协议头（消息结构、白名单宏、服务名派生）|
| `Service/LocationKit.plist` | substrate filter，注入 `com.apple.springboard` |

### 哪些文件放进自己的项目

`Client/` 目录下的两个文件是给 app 用的客户端库，放进你自己的 app 项目里集成：

| 文件 | 作用 |
|---|---|
| `Client/LocationKitClient.h` | 客户端库头文件 |
| `Client/LocationKitClient.m` | 客户端库实现 |

此外 `Service/LocationKit.h` 是两端共用的协议头，编译客户端时也需要它（用于消息结构和服务名）。

### 构建步骤

用仓库自带的 `build.sh` 脚本直接编译出 dylib，白名单 bundle id 作为参数传入：

```sh
./build.sh com.yourcompany.yourapp
```

脚本会：

1. 编译 `Service/LocationKit.m` → `LocationKit.dylib`（默认 arm64e，部署目标 iOS 15.0）；
2. 把白名单 `com.yourcompany.yourapp` 通过 `-DLK_BOUND_BUNDLE_ID` 写进 dylib；
3. 用 `ldid` 签名；
4. 把 `LocationKit.dylib` 和 `Service/LocationKit.plist` 输出到 `dist/` 目录。

可选参数：

- 架构：`./build.sh com.yourcompany.yourapp arm64`（默认 `arm64e`，iPhone 8/X 等 A11 及更早设备用 `arm64`）。

产物在 `dist/` 目录：

```
dist/
├── LocationKit.dylib
└── LocationKit.plist
```

把这两个文件放入你自己 app 的 deb 里即可（见下方目录结构）。

### 与自己的 app 合并打包（app + dylib 目录结构）

把上面 `dist/` 产出的 dylib 和 plist，放进你自己 app 的 deb，最终目录结构如下：

```
你的包.deb
├── DEBIAN/
│   └── control
├── Applications/
│   └── YourApp.app/       ← 你自己的 app
│       ├── YourApp（可执行文件）
│       ├── Info.plist
│       └── ...
└── Library/
    └── MobileSubstrate/
        └── DynamicLibraries/
            ├── LocationKit.dylib      ← 插件本体
            └── LocationKit.plist      ← filter
```

- **dylib + plist** 作为独立文件放进 deb 的 `DynamicLibraries/`，运行时由 substrate 加载；
- **客户端库**（`Client/LocationKitClient.h` / `.m`）编译进你的 app 二进制，不单独部署；
- **共享头 `Service/LocationKit.h`** 两端编译时都用，不部署到设备。

## 客户端集成

把 `Client/LocationKitClient.h` / `Client/LocationKitClient.m` / `Service/LocationKit.h` 三个文件加入你的 app 项目，然后：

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
| `Service/LocationKit.m` | 插件服务端：Mach 鉴权 + 切换定位，注入 SpringBoard |
| `Service/LocationKit.h` | 共享协议：消息结构、白名单宏、服务名派生 |
| `Service/LocationKit.plist` | substrate filter，注入 `com.apple.springboard` |
| `Client/LocationKitClient.h` / `.m` | 客户端库，供 app 集成调用 |
| `build.sh` | 构建脚本：编译 dylib、注入白名单、签名 |

## 日志

全部日志走 `os_log`，subsystem 为白名单 bundle id（即 `LK_BOUND_BUNDLE_ID`），分类 `tweak`。

| 日志 | 含义 |
|---|---|
| `LocationKit loaded in <process>` | 插件已加载 |
| `Mach service registered: <name>` | Mach 服务注册成功 |
| `mach request ... authorized=1/0` | 收到请求及鉴权结果 |
| `LocationKit already on/off` | 目标状态与当前相同 |

## 许可

MIT
