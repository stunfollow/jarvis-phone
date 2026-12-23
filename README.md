# jarvis-phone

JARVIS 手机版：鸿蒙原生（ArkTS / ArkUI）个人助理 App，支持连接远端 Hub，也支持在 App 内运行本地 Agent（内嵌 Node 运行时）。

相关仓库：[jarvis-backend](https://github.com/stunfollow/jarvis-backend)（电脑 / 服务器端 Hub 网关与远端 lan-agent）· [jarvis-watch](https://github.com/stunfollow/jarvis-watch)（手表端 App）· [Jarvis-mac](https://github.com/stunfollow/Jarvis-mac)（macOS 桌面版）

- bundleName：`com.ronnie.jarvisphone`
- 当前版本：**2.10.5**
- 形态：HarmonyOS 7 / API 26 原生应用，竖屏移动端

## 功能概览

- **聊天 / 终端双模式**：聊天 UI 与终端 TUI 共用同一会话；支持本地 Agent 与远端 Hub（SSE 流式输出）。
- **本地 Agent（agentcore HAR）**：内嵌 Node 运行时与 OpenAI 兼容模型接口，支持多 Provider、多 Agent、工具调用、技能包、上下文压缩、失败自动重试；所有配置与会话保存在应用沙箱内。
- **语音能力**：本地离线语音唤醒（sherpa-onnx KWS）、声纹门控、云端流式 ASR（豆包 / 千问，失败自动回退本地）、TTS 播报与车载 / 耳机音频路由处理。
- **系统能力桥（sysbridge）**：通过本地受限服务提供屏幕、应用、文件等系统能力，按功能开关逐个授权，模型不接触底层凭据。
- **桌面卡片 / 语音卡片 / 小窗**：支持桌面卡片显示当前 Agent 与语音入口。

详细的功能分类与模块说明见 [docs/FEATURES.md](docs/FEATURES.md)：
- **基础功能**：手机本地 Agent 即可使用的聊天、工具、系统能力、终端等
- **拓展功能**：连接电脑 / 服务器上的 Agent（Hub 模块）及本地 Agent 远端工具
- **进阶功能**：语音板块（唤醒、声纹、ASR、TTS、车内音频路由）与手表板块

## 开始前需要准备什么

按使用范围准备，基础功能只需要前两项：

| 项目 | 是否必需 | 怎么获取 / 放在哪里 |
|---|---|---|
| HarmonyOS 构建环境 | 构建 App 必需 | 安装 DevEco Studio（含 API 26 SDK）或 HarmonyOS 命令行工具；默认路径 `~/command-line-tools`，可用 `CLI_TOOLS` 指定 |
| 签名 | 装真机/模拟器必需 | 在 DevEco Studio 打开 `src/` 完成自动签名，再执行 `node tools/signing.mjs extract` 生成 `signing.local.json`（不要提交） |
| 模型 Provider | 本地 Agent 对话必需 | 任选其一：① 云端 OpenAI 兼容服务（如 DeepSeek，在 provider 控制台申请 API Key，Base URL 填 `https://api.deepseek.com`）；② 本机/局域网模型服务（oMLX、Ollama、LM Studio、vLLM 等，Base URL 填服务地址如 `http://127.0.0.1:8008`） |
| 模型名 | 本地 Agent 对话必需 | 填 Provider 实际返回的模型 ID；本地服务可用 `curl http://<host>:<port>/v1/models` 查看，名称必须完全一致 |
| 唤醒词 / 声纹模型 | 已内置 | 仓库 `src/entry/src/main/resources/rawfile/` 已包含 KWS 与声纹模型，无需额外下载 |
| 云端 ASR Key | 可选 | 不配置则用系统本地识别；要用豆包/千问时到对应云厂商控制台申请 Key，在 App 的「设置 → Voice → 语音识别」里填写 |
| 远端 Hub 网关 | 可选（拓展功能） | 本仓库只包含手机客户端；电脑 / 服务器端的 Hub 网关见 [jarvis-backend](https://github.com/stunfollow/jarvis-backend)。按对应部署方式（本机 Hub 或远端 lan-agent）启动后，在 App 设置里填 Hub 地址与 Token |
| 手表 AGC 信息 | 仅手表功能需要 | 在 AppGallery Connect 创建自己的应用，在根目录创建 `wear.local.json`（已 gitignore）填入 `clientId`、`watchAppId`，`./build.sh` 会自动临时注入 `module.json5` 和 `WatchBridge.ets`；也可手动替换占位符（详见 [docs/FEATURES.md](docs/FEATURES.md)） |
| 可选外部工具配置 | 可选 | 飞书、搜索、Vault、SSH 等配置放在应用沙箱工作区的 `.feishu.json`、`.search.json`、`.config/vault.json`、`.config/ssh.json` 等文件里，示例见 [docs/FEATURES.md](docs/FEATURES.md#配置速查) |

首次运行本地 Agent 时会在应用沙箱自动生成工作目录和 `config.json`；按提示在 App 设置页添加 Provider 与模型即可开始聊天。所有 Key 只保存在手机本地，不存在于仓库中。

## 目录结构

```
src/
  entry/          主 HAP 模块（页面、语音、服务、资源）
  agentcore/      可复用的本地 Agent 内核 HAR（Node 运行时 + Hub 协议 + 工具/技能）
  sysbridge/      系统能力桥主模块 HAR
  sysbridge-common/ 系统能力桥共享配置与客户端
  AppScope/       App 全局配置（包名、版本、图标）
assets/           图标生成脚本、打包的 ssh2
docs/             技术说明（AgentCore 接入、系统桥、手机控制、架构评估）
tools/signing.mjs 本地签名注入/还原脚本
tools/wear.mjs    手表 AGC 标识注入/还原脚本
build.sh          命令行构建脚本
```

## 构建

环境要求：

- DevEco Studio 或 HarmonyOS 命令行工具（包含 API 26 SDK、hvigor、Node、hdc）
- 默认路径：`~/command-line-tools`、`/Applications/DevEco-Studio.app`；可通过 `CLI_TOOLS`、`JAVA_HOME` 环境变量覆盖

签名配置（**不要提交到仓库**）：

1. 在 DevEco Studio 中打开 `src/`，配置自己的自动签名或调试签名并 Sync。
2. 执行 `node tools/signing.mjs extract`，签名材料会抽取到根目录 `signing.local.json`（已在 `.gitignore` 中）。
3. 之后 `./build.sh` 会临时注入签名并在构建结束后自动还原 `src/build-profile.json5`。

构建与安装：

```bash
./build.sh                 # 生成 debug HAP
HARMONY_SERIAL=<设备序列号> ./build.sh install   # 构建并安装（需先 hdc list targets 确认设备）
```

产物：`src/entry/build/default/outputs/default/entry-default-signed.hap`

> 包名 `com.ronnie.jarvisphone` 为保持已有安装可覆盖升级而保留；自行分发或改名时请同步修改 `src/AppScope/app.json5`、`module.json5`、`shortcuts_config.json` 以及代码中的 bundleName 常量。

手表 AGC 配置（可选，**不要提交**）：

在根目录创建 `wear.local.json`：

```json
{ "clientId": "<AGC Client ID>", "watchAppId": "<手表 App ID>" }
```

`./build.sh` 会临时注入 `module.json5` 的 `client_id` 与 `WatchBridge.ets` 的 `WATCH_APP_ID`，构建结束后自动还原为占位符；未配置时 App 其余功能不受影响。

## 本地 Agent 配置

首次启动后，本地 Agent 在应用沙箱内生成工作目录与配置，模型 Provider 在 App 的 Provider 设置页中填写：

- 任意 OpenAI 兼容接口：Base URL（服务根地址，例如 `https://api.deepseek.com` 或 `http://<主机>:8008`；程序会请求 `<Base>/v1/chat/completions`）+ API Key + 模型名
- 模型名填该服务 `/v1/models` 返回的实际 ID；本地模型服务的 API Key 可留空或填服务要求的占位值
- 可通过环境变量为出厂默认配置提供初始值：`QWEN_BASE`、`QWEN_KEY`、`QWEN_MODEL`、`DEEPSEEK_KEY`
- API Key 仅保存在本机应用数据中；`/agent/*` 本地接口使用每次启动随机生成的 token 鉴权（保存在沙箱 `.agent-token`），不会写入日志或页面

## 权限与隐私

App 申请的权限都用于本机功能：网络、麦克风、蓝牙、定位（辅助蓝牙 / 音频路由）、后台保活、屏幕捕获、下载目录写入等。语音唤醒与声纹推理完全在本机完成；云端 ASR 仅在你启用并配置后才会把音频发送到所选厂商。

> 为兼容局域网 / 个人组网内的自建 Hub 与本地模型服务，`network_config.json` 允许明文 HTTP。请只在可信网络中使用，公网部署请使用 HTTPS / 反向代理。

## 许可

本项目以 MIT 许可开源，见 [LICENSE](LICENSE)。第三方组件与模型许可见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
