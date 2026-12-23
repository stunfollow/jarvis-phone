# Jarvis 系统权限桥（sysbridge）

> 状态：第一期已上线（2.8.0）。原独立 Phone Bridge App 迁移进 Jarvis，不再单独安装。
> 对应工单：`I-20261213-dev.m5-009`

## 定位

Jarvis 自己持有系统权限（hdcd / uid=2000 shell），但 **Agent 只通过窄工具调用**，不直接拿 shell。

独立 Phone Bridge 的 24 小时常驻在 HarmonyOS 7 上做不到；且只有 Jarvis 一个消费者，因此并入 Jarvis：

- 一个 App、一套签名
- 服务跑在主进程 HAR（不是独立 UIAbility；实测无界面 UIAbility 后台会被系统销毁）
- 随 App 前台/PiP 存活；App 冻结时按需唤醒
- 能力在服务端按分组开关执行，设置页控制

## 模块

```text
src/sysbridge-common/   共享 HAR：配置、能力键、状态、HTTP 客户端
src/sysbridge/          主进程 HAR：BridgeServer、LocalHdc、文件/相册/读屏/应用/进程/日志
src/entry/              Settings System Tab、SystemBridgeManager、PhoneActions
src/agentcore/          bootstrap sys_* 工具、DeviceBridge /sysbridge/wake
```

## 配置

`<app filesDir>/sysbridge-config.json`（entry 与 sysbridge 共享，原子写）：

```json
{
  "enabled": true,
  "port": 30129,
  "token": "<32 字节 hex，不打印>",
  "caps": {
    "files_read": true,
    "photos_read": true,
    "screen_read": true,
    "screen_control": false,
    "apps_read": true,
    "apps_launch": true,
    "apps_stop": false,
    "process_read": true,
    "logs_read": false
  },
  "hdcdPort": 0,
  "updatedAt": 0
}
```

- `port` 由服务启动时随机选择并写回
- `token` 只在本机配置和 Node 环境变量里，不写 prompt、不打印
- `hdcdPort=0` 自动；模拟器测试可手动指定

## HTTP 接口

只监听 `127.0.0.1:<port>`，除 `/v1/status` 外都要 `X-SysBridge-Token`。

| 方法 | 路径 | 能力 |
|---|---|---|
| GET | `/v1/status` | 免 token；返回模块/hdcd/端口/能力 |
| POST | `/v1/files/list` | files_read |
| POST | `/v1/files/stat` | files_read |
| POST | `/v1/files/read` | files_read |
| POST | `/v1/photos/recent` | photos_read |
| POST | `/v1/photos/list` | photos_read |
| POST | `/v1/photos/read` | photos_read |
| POST | `/v1/screen/dump` | screen_read |
| POST | `/v1/screen/action` | screen_control |
| POST | `/v1/apps/list` | apps_read |
| POST | `/v1/apps/detail` | apps_read |
| POST | `/v1/apps/start` | apps_launch |
| POST | `/v1/apps/stop` | apps_stop |
| POST | `/v1/process/list` | process_read |
| POST | `/v1/process/detail` | process_read |
| POST | `/v1/logs/hilog` | logs_read |
| POST | `/v1/logs/events` | logs_read |
| POST | `/v1/logs/crash` | logs_read |
| POST | `/v1/audit/recent` | token |
| POST | `/v1/control/shutdown` | token |
| POST | `/v1/control/hdcd-reconnect` | token |

## Agent 工具

`sys_status` / `sys_files` / `sys_photos` / `sys_screen` / `sys_apps` / `sys_process` / `sys_logs`

- 先 `sys_status` 看模块和已开启能力
- 关闭的能力返回 `cap_disabled`
- 工具调用失败时，Node 会请求 DeviceBridge `/sysbridge/wake` 拉起服务并重试一次
- 屏幕操作先 dump 找节点，一次一个动作；敏感动作先确认
- 日志可能含隐私，不写记忆、不外发

## 设置页

`Settings → System`：

- 总开关
- 模块/hdcd/端口状态；启动/停止/重启/重新授权 hdcd
- 能力分组开关；全部开/关
- 情景：只读 / 日常 / 下载 / 操作 / 全开
- 最近调用审计（时间、路径、HTTP 状态）
- 边界说明

## 验证限制

- 真机需要 **开发者选项 → 无线调试** 开启；hdcd 只暴露 Unix socket（USB 模式）时，App 连不上 TCP，状态会显示「hdcd 未连接 / 候选端口均不可用」。
- 模拟器 hdcd 是 `/dev/unix/socket/hdcd`，App 连不上 TCP；模拟器只能验 UI、设置、工具注册、错误码
- 文件/相册/读屏/应用/进程/日志的真实数据必须真机验证
- 真机首次使用 hdcd 会弹「信任此设备」，需允许 `JARVIS-SYSBRIDGE`

## 安全边界

- 只读公共目录；不写、不安装/卸载、不清数据、不解锁
- 不提供任意 shell 端点
- `LocalHdc` 只在 sysbridge HAR 内使用，不导出给 Agent
- 服务在主进程，进程隔离已放弃；这是为了在鸿蒙上稳定可用的取舍
