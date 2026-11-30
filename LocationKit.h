#ifndef LOCATIONKIT_H
#define LOCATIONKIT_H

#include <mach/mach.h>

// 白名单 bundle id：默认绑定测试 app，可在 apelin-project.json 的
// configurations.<X>.defines 里用 LKS_BOUND_BUNDLE_ID 覆盖。
#ifndef LKS_BOUND_BUNDLE_ID
#define LKS_BOUND_BUNDLE_ID "com.ketty.locationkit.test"
#endif

// Mach 服务名由白名单 bundle id 派生：<白名单id>.locationkit。
// 不同开发者绑定不同 app，服务名自动不同，避免同设备冲突。
#define LKS_MACH_SERVICE_SUFFIX ".locationkit"
#define LKS_MACH_SERVICE_NAME  LKS_BOUND_BUNDLE_ID LKS_MACH_SERVICE_SUFFIX

#define LKS_CMD_ENABLE  1
#define LKS_CMD_DISABLE 2
#define LKS_CMD_TOGGLE  3

typedef struct {
    mach_msg_header_t header;
    int command;
    int seq;
} LKSRequest;

typedef struct {
    mach_msg_header_t header;
    int command;
    int seq;
    int ok;
    int enabled;
} LKSReply;

#endif
