#ifndef LOCATIONKIT_H
#define LOCATIONKIT_H

#include <mach/mach.h>

// Mach 服务名后缀：插件侧由白名单 id 拼接后注册；
// 客户端运行时用当前 App 的 CFBundleIdentifier 拼接同一后缀查找服务。
#define LK_MACH_SERVICE_SUFFIX ".locationkit"

// 插件端（服务端）专用配置：
// 白名单 bundle id 必须显式传入，例如：
//   make BUNDLE_ID=com.yourcompany.yourapp FINALPACKAGE=1
// 或编译参数 -DLK_BOUND_BUNDLE_ID=\"com.yourcompany.yourapp\"。
// 未定义时直接编译报错，避免静默使用占位值。
// 客户端（LocationKitClient.m）在包含本头文件前定义 LK_CLIENT_ONLY，
// 因为客户端服务名来自运行时读取的 App bundle id，不使用该宏。
#ifndef LK_CLIENT_ONLY
#ifndef LK_BOUND_BUNDLE_ID
#error "LK_BOUND_BUNDLE_ID 未定义：编译插件时必须显式传入 -DLK_BOUND_BUNDLE_ID=\\\"<bundle id>\\\"（Theos 请使用 make BUNDLE_ID=<bundle id>）"
#endif
#define LK_MACH_SERVICE_NAME  LK_BOUND_BUNDLE_ID LK_MACH_SERVICE_SUFFIX
#endif

#define LK_CMD_ENABLE  1
#define LK_CMD_DISABLE 2
#define LK_CMD_TOGGLE  3

// LKReply.errCode：0=成功；非 0 为失败原因。
#define LK_REPLY_OK               0
#define LK_REPLY_ERR_DENIED       1
#define LK_REPLY_ERR_APPLY_FAILED 2
#define LK_REPLY_ERR_BAD_REQUEST  3

typedef struct {
    mach_msg_header_t header;
    int command;
    int seq;
} LKRequest;

typedef struct {
    mach_msg_header_t header;
    int command;
    int seq;
    int ok;
    int enabled;
    int errCode; // 追加在末尾，兼容只读取前 5 个字段的旧客户端
} LKReply;

#endif
