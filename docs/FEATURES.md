# 功能说明

本文按使用门槛把 jarvis-phone 的功能分为三类：

| 分类 | 含义 | 是否必需外部组件 |
|---|---|---|
| 基础功能 | 只装手机 App，在手机上即可使用的本地 Agent 与系统能力 | 只需一个可用的 OpenAI 兼容模型接口（本地或云端均可） |
| 拓展功能 | 连接自己的电脑、其他电脑或服务器上的 Agent / 服务 | 需要部署或已有兼容的 Hub 网关 / 远程服务 |
| 进阶功能 | 语音板块与手表板块 | 语音本地能力开箱可用；云端 ASR 与手表需要额外配置 |

---

## 一、基础功能（手机本地 Agent 即可使用）

对应代码模块：`src/entry`（主 App）、`src/agentcore`（本地 Agent 内核）、`src/sysbridge`（系统能力桥）。

### 1.1 本地 Agent 内核（agentcore）

App 内嵌 Node 运行时（`@fellow99/node-bridge` + `node-runtime`），在应用沙箱内运行 `bootstrap.js`，对 App 暴露本机 HTTP API（默认 `127.0.0.1:15578`，启动时生成随机 token 鉴权）：

- **多 Provider**：任意 OpenAI 兼容的 `/v1/chat/completions` 接口；在 App 的 Provider 设置页配置名称、Base URL、API Key、模型列表、默认模型、上下文窗口和每个模型的思考强度（`low / medium / high / xhigh / max`）。
- **多 Agent**：每个 Agent 有独立工作目录、系统提示、模型/Provider、思考强度和工具开关；默认内置一个本地 Agent（`fan`）。
- **会话管理**：创建/切换/重命名/删除会话，按 Agent 隔离上下文；消息与工具调用记录持久化到沙箱。
- **流式对话**：SSE 输出 `delta / tool / status / done / error`；支持工具调用循环（默认最多 24 步）。
- **上下文管理**：按 token 压力自动压缩、上下文溢出重试、`/compact` 手动压缩、工具结果截断与重复调用守卫。
- **稳定性**：模型请求超时 120 秒、建连超时 10 秒；网络抖动类错误（建连失败、连接重置、不可达、DNS 瞬时错误、HTTP 502/503/504）自动等待 3 秒重试，最多 2 次，并把重试状态推给 UI；4xx 等确定性错误不重试。
- **运行状态**：本地 Hub 暴露每个 Agent 的 `working` 状态，供顶部 Agent 芯片显示绿点/橙点。

内置工具（按功能开关 `features` 控制，可在设置里逐项关闭）：

| 类别 | 工具 | 说明 |
|---|---|---|
| 工作区文件 | `list_files`、`read_file`、`write_file` | 读写 Agent 工作目录与下载目录 |
| 记忆与技能 | `remember`、`list_skills`、`use_skill` / `skill` | 本地记忆、技能包加载（`SKILL.md` + 工具定义） |
| 基础能力 | `get_time`、`web_search`、`web_fetch` | 当前时间、搜索（Bing / 可选 Tavily）、抓取公网 HTTPS 网页 |
| 手机动作 | `phone_action` | 白名单动作：剪贴板、通知、音量、手电筒、Toast、打开应用/链接、拨号、短信、闹钟、导航、搜索；切前台动作需确认 |
| 位置与多模态 | `location`、`camera_look`、`photo_look`、`image_look` | 定位、调用系统相机/选图、图片理解或 OCR |
| 文档与文件 | `document_read`、`document_pick`、`document_save`、`screen_capture`、`send_file`、`share_inbox` | 读取文档、选取/保存文件、截屏、分享文件与收件箱 |
| 脚本与 HTTP | `run_script`、`http_request` | 在沙箱内运行脚本工具、受控 HTTP 请求（仅 HTTPS 公网，禁内网/元数据） |
| 系统能力桥 | `sys_status`、`sys_files`、`sys_photos`、`sys_screen`、`sys_apps`、`sys_process`、`sys_logs` | 通过 `sysbridge` 访问系统能力，未开启时明确报“未开启” |
| 无障碍 | `phone_screen`、`phone_click` | 读屏文字/DOM dump 与代点（需用户在系统里开启屏幕助手） |
| 外部集成 | `feishu_api`、`calendar`、`calendar_delete`、`todo`、`vault_*`、`tasks_*`、`ssh_exec` | 默认存在但需各自配置后才可用，见「拓展功能」 |

本地 Agent 的所有配置（`config.json`）、会话、工作区文件、API Key、访问 token 都只保存在应用沙箱 `/data/app/.../files/` 下，不进入代码仓库、不离开本机（除非模型请求本身发往你配置的 Provider）。

### 1.2 聊天页面

`src/entry/src/main/ets/pages/Chat.ets`：

- 顶部 Agent 芯片：选择/切换当前 Agent、置顶常用 Agent、展示工作中闪烁绿点、跑完橙色提示点、离线红点；支持拖动排序。
- 消息流：用户/助手气泡、Markdown 渲染、代码块、表格、工具调用记录（`tool` 元信息）、复制、长按操作。
- 发送控制：发送/排队（当前回答未结束时消息自动排队，支持“提前发”）、停止（ESC / 双击手势）、错误提示与手动重试、失败自动对账/补发。
- 历史会话：新建、切换、重命名、删除、恢复；保留当前 Agent 上次使用的会话与模式。
- 文件：聊天页上传附件到 `inbox/<会话ID>/`，下载/查看 `outbox` 文件，支持文档与图片预览。
- 命令：`/new`、`/resume`、`/rename`、`/compact`、`/model`、`/effort`、`/status`、`/help` 等。
- 通知：回答完成或失败时发系统通知（含后台/前台判断）。
- 后台保活：回答期间启用聊天后台任务，避免退到后台后连接断开。
- 语音模式入口：文字模式下可切换语音输入/播报（详见「进阶功能 · 语音」）。

### 1.3 终端 TUI 页面

`src/entry/src/main/ets/pages/Terminal.ets` + `resources/rawfile/term/`（xterm.js）：

- 在 App 内打开终端视图，与聊天共用同一个会话（通过 Hub 的 `switch-runtime` 切换）。
- 终端通过 WebSocket（`/agent/conversations/:id/terminal/ws`）连接，支持前后台重连与多 Hub 会话。
- 是否需要终端取决于所连接的 Hub 是否实现了终端协议；本地 Agent 的终端能力以实际启动的 Hub 版本为准。

### 1.4 设置与配置页

`Settings.ets` / `AgentPanel.ets` / `VaultPanel.ets`：

- Hub 管理：添加/编辑/删除 Hub、切换当前 Hub、保存 token；内置本地 Hub（`http://127.0.0.1:15578`，免手工填 token）。
- Provider / 模型管理：新增、编辑、删除 Provider；拉取模型列表、设置每个模型的默认思考强度、API Key 掩码显示。
- Agent 管理：新增/编辑 Agent、选择 Provider 与模型、工作目录、能力开关、权限/审批档位。
- 显示与权限：显示模式、审批模式、权限档位、思考强度、快捷指令（按 Agent 配置）、唤醒 Agent。
- 语音/AI 配置：见语音章节；密钥类配置仅本地保存。

### 1.5 系统能力桥（sysbridge）

`src/sysbridge` + `src/sysbridge-common`：

- 独立 HAR 模块，运行本机受限 HTTP 服务，对本地 Agent 提供屏幕、应用、文件、相册、进程、日志等系统能力；Agent 不直接接触系统凭据。
- 连接方式通过本机 HDC / 设备桥建立，能力按开关逐项开启；接口使用每次生成的随机 token 鉴权（token 只在本地配置与 Node 环境变量中，不进入 prompt、不写日志）。
- 主 App 侧 `SystemBridgeManager.ets` 负责服务生命周期与状态检查；设置页提供能力开关与审计记录。
- 无障碍服务（`JarvisAccessibilityAbility.ets`）提供读屏与点击能力，需用户在系统设置中开启屏幕助手后生效。

### 1.6 桌面卡片与快捷入口

- 桌面卡片（`VoiceCard` / `VoiceCardLarge`，`form_config.json`）：显示当前唤醒 Agent 与语音状态，冷启动/重装后按已保存的唤醒 Agent 恢复。
- 快捷方式与通知入口（`shortcuts_config.json`）：从桌面快捷方式/Solid 通知直接进入对话或语音。

---

## 二、拓展功能（连接电脑 / 其他电脑 / 服务器上的 Agent）

对应代码模块：`src/entry/src/main/ets/services/HubClient.ets` + `model/AppSettings.ets` 的 Hub 配置 + `Chat.ets` 的云端会话流程。这个模块与本地 Agent 解耦：本地 Agent 只是其中一个“本地 Hub”，云端 Hub 遵循同一套协议。

### 2.1 远端 Hub 模块（独立模块）

- **角色**：Hub 是运行在你的电脑或服务器上的 Agent 网关。App 通过 HTTP/SSE 连接 Hub，管理该 Hub 上的 Agent 与会话；Hub 自己负责调用本机的 Claude Code / Codex / 其他 Agent 或模型。
- **配置**：在设置页添加多个 Hub（名称、Base URL、Token），切换当前 Hub；支持云端 Hub 与内置本地 Hub 并存。
- **Agent 发现**：`GET /agent/agents` 获取 Agent 列表与在线/工作中状态；顶部芯片展示远端 Agent 的离线红点。
- **会话协议**：
  - `GET /agent/conversations` 列表、`POST /agent/conversations` 新建、`PATCH /agent/conversations/:id` 改名、`DELETE /agent/conversations/:id` 删除；
  - `GET /agent/conversations/:id/messages` 拉取历史；
  - `POST /agent/conversations/:id/messages` 发送消息，响应为 SSE 流：`event: delta / tool / status / done / error`；
  - `POST /agent/conversations/:id/compact` 压缩、`/stop` 停止、`/switch-runtime` 切换聊天/终端；
  - 终端：`/agent/conversations/:id/terminal/ws` WebSocket 透传。
- **鉴权**：除本地 Hub 外，所有请求带 `Authorization: Bearer <token>`（同时兼容 `X-Agent-Token`）。App 不保存远端服务器的其他凭据。
- **断线处理**：SSE 断开或超时后自动对账（拉取服务端消息判断是否已送达），未送达则补发；云端失败可见提示与重试；非连接类错误直接报错。
- **多 Hub 状态**：`PinnedRef` 以 `hubId|agentId` 区分不同 Hub 的同名 Agent，状态轮询按 Hub 并行请求；本地 Hub 不因 token 为空被跳过。
- **兼容对象**：任何实现上述 `/agent/*` HTTP+SSE 协议的网关都可以接入（例如 [jarvis-backend](https://github.com/stunfollow/jarvis-backend) 或自建服务）；服务端网关不在本仓库内，需按协议自行部署。
- **安全建议**：跨公网使用时请为 Hub 配置 HTTPS 反向代理或仅通过可信组网（如 Tailscale / 局域网）访问；`network_config.json` 为兼容自建服务默认允许明文 HTTP。

### 2.2 本地 Agent 可调用的远端工具（扩展点）

以下能力只有在对应配置文件存在且功能开关打开时才生效，配置文件都放在手机沙箱工作区或 Agent 目录的 `.config/` 下：

| 能力 | 工具 | 配置 | 说明 |
|---|---|---|---|
| SSH 远程执行 | `ssh_exec` | `.config/ssh.json` + `.config/ssh/fan_ed25519` | 纯 JS `ssh2`（`assets/ssh2.bundle.v2.js`）连接已配置的主机别名；写操作/重启前需用户确认；命令审计写入本地日志 |
| Obsidian Vault 网关 | `vault_search`、`vault_read`、`vault_list`、`vault_capture`、`vault_write`、`vault_move`、`vault_sync` | `.config/vault.json`（base + token） | 连接你部署的 vault 网关，搜索/读写知识库、同步本地缓存、写工单文件 |
| 文档提取服务 | `document_read` | `.config/fan-tools.json`（base + token） | PDF/Office 提取文本；服务端自建 |
| 飞书 | `feishu_api`、`calendar`、`calendar_delete`、`todo` | `.feishu.json`（app_id/app_secret 或用户授权） | 飞书 OpenAPI，由工具层处理 token 刷新与权限提示 |
| 外部任务/日历 | `tasks_query`、`tasks_get`、`tasks_meta`、`tasks_create`、`tasks_update`、`tasks_progress`、`tasks_status`、`tasks_due` | 宿主/配置文件 | 对接你自己的任务系统或数据源 |
| GitHub 辅助 | `http` / `web_fetch` 相关 | `workspace/.config/github.json`（可选 token） | 访问 api.github.com / raw 时自动带 token，token 不进模型上下文 |

这些工具都是“窄工具”：只暴露明确动作，权限与配置由 App 设置页和本地文件控制。

#### 配置速查

配置文件位于应用沙箱的工作区目录（通常 `/data/app/el2/100/base/com.ronnie.jarvisphone/haps/entry/files/workspace/`，可通过 `hdc file send` 写入；不同 Agent 的目录以 `config.json` 里的 `dir` 为准）。以下示例中的值请替换成你自己的：

```jsonc
// workspace/.config/vault.json —— Obsidian Vault 网关
{ "base": "https://vault.example.com", "token": "<你的 vault 网关 token>" }

// workspace/.config/github.json —— GitHub API 可选 token（也支持环境变量 GITHUB_TOKEN）
{ "token": "<你的 GitHub personal access token>" }

// workspace/.search.json —— 搜索配置；不配置时默认用 Bing
// 可选 Tavily：{ "provider": "tavily", "key": "<Tavily API key>" }

// workspace/.feishu.json —— 飞书；App 首次启动会自动生成空模板
{ "app_id": "<飞书应用 App ID>", "app_secret": "<飞书应用 App Secret>", "allow": ["open.feishu.cn"] }

// <Agent 目录>/.config/fan-tools.json —— PDF/Office 文档提取服务
{ "base": "https://docs.example.com", "token": "<文档提取服务 token>" }

// <Agent 目录>/.config/ssh.json —— 远程机台（ssh_exec）
{
  "defaults": { "port": 22, "timeoutMs": 30000, "maxOutput": 20000 },
  "hosts": {
    "my-pc": {
      "host": "100.64.0.1",              // 你的电脑/服务器地址（可用组网 IP）
      "user": "your-user",
      "port": 22,
      "key": ".config/ssh/my_ed25519",    // 相对 Agent 目录的私钥路径，权限 600
      "hostKeySha256": "SHA256:..."       // 必填：ssh-keyscan/ssh-keygen 得到的主机公钥指纹
    }
  }
}
```

SSH 还需要把仓库里的 `assets/ssh2.bundle.v2.js` 复制到 `<Agent 目录>/lib/ssh2.bundle.v2.js`（该文件不进 App 包，通过本地文件写入设备）。私钥建议只在手机本地生成/保存，不要提交到仓库。

飞书、Vault、SSH、搜索等外部配置未填写时，对应工具会返回明确的“未配置”提示，不影响基础聊天。

---

## 三、进阶功能

### 3.1 语音模块

对应代码模块：`services/VoicePipeline.ets`、`AsrService.ets`、`AsrCloudClient.ets`、`WakeWordService.ets`、`KwsWorker.ets`、`VoiceprintGate.ets`、`VoiceprintWorker.ets`、`TtsService.ets`、`pages/Voice.ets` 等。

**整体状态机**：`idle（待机）→ listening（聆听）→ thinking（思考）→ speaking（播报）→ error`；支持单轮语音与连续对话模式，连续模式下静音自动发送。

#### 语音唤醒（本地离线 KWS）

- 引擎：`sherpa-onnx` 的 `KeywordSpotter`，模型 `sherpa-onnx-kws-zipformer-zh-en-3M-2025-12-20` int8（`rawfile/kws/`），纯本地推理，音频不上传。
- 唤醒词：设置页「语音唤醒」开关 + 唤醒词编辑；默认 `jarvis同学`；支持中文（`kws_pinyin.json` 汉字→ppinyin）与英文单词（`kws/en.phone` 发音词典）。
- 触发方式：待机时复用 `AsrService` 常驻采集的 16k/mono PCM 帧喂 `KwsWorker`；命中后进入聆听并自动对话；播报与识别期间暂停，避免自触发；唤醒命中阈值 `0.25`。
- 默认开启，可在设置页关闭并自定义唤醒词。

#### 声纹识别（本地）

- 模型：CampsPlus 声纹模型（`rawfile/campplus_zh_en.onnx`），在 `VoiceprintWorker` 中本地提取 embedding。
- 门控：`VoiceprintGate` 维护用户声纹模板（4 段距离模板，阈值 0.60），用于避免旁人/会议声音误触发；唤醒后或识别结果仍过声纹门控。
- 提供「声纹测试」页（近场/中场/远场）；默认启用，可在 Voice 设置关闭。

#### 语音识别（ASR）

- **本地模式**：HarmonyOS Core Speech Kit 本地识别，保留为兜底。
- **云端模式**（设置 → Voice → 语音识别）：
  - 豆包流式 2.0：`bigmodel_async`（推荐）/ `bigmodel` / `bigmodel_nostream`；
  - 千问：`qwen-audio-3.1-asr-flash-streaming`；
  - WebSocket 流式 PCM 分包（豆包 200ms、千问 100ms），partial / final 回调；
  - 支持热词、API Key 仅本机存储；云端失败/断网自动回退本地并提示；
  - 连续模式支持长文本与静音自动发送。
- 本地识别与云端识别共用 `AsrService` 常驻采集（16k 单声道 S16LE）；采集保持常驻（`keepAlive`），切换麦克风/重建采集不丢失状态，并由 3 秒无帧看门狗自动恢复，修复车内说一句话后失效的问题。

#### 播报（TTS）与交互

- `TtsService` 通过系统语音合成播报回复，走 `VOICE_ASSISTANT` 音频流（车机/媒体音量可能影响；需保证该流音量非零）。
- 语音模式下支持打断/停止播报；小窗与桌面卡片三按钮（播放/暂停说话、回全双工、切换语音/文字）。
- 音频路由：`AsrService` 按 `micMode`（auto/phone/bluetooth/smart）选择输入源；车机蓝牙/HiCar 只作为输出，输入优先手机内置麦克风 + AEC；只有真蓝牙耳机才走 SCO/HFP。
- 语音入口：聊天页语音按钮、Voice 页面、桌面卡片、VoiceFormAbility、可选画中画小窗（`PiPManager` / `PiPFace`）。

### 3.2 手表模块（独立模块）

对应代码模块：`services/WatchBridge.ets` + `VoicePipeline.ets` 中的 `WatchSink` 回调 + `module.json5` 的 Wear Engine 配置。

- **定位**：手机侧作为 Wear Engine P2P 服务端，与手表端独立 App（`com.ronnie.jarviswatch`）配对；手表不直接访问电脑/服务器，所有任务由手机转发。
- **通信**：通过 Wear Engine `P2pClient` 收发 JSON 消息（单条上限约 4KB），字段包含协议版本 `v`、`type`、`device`、`bundle`、`seq`、`ts` 等。
- **消息类型**：
  - 手机 → 手表：`status`（状态变化）、`asrPartial` / `asrFinal`（识别中/最终文本）、`reply` / `replyDone`（回复与完成）、`error`、`agents`（可用 Agent 列表与当前 Agent）。
  - 手表 → 手机：音频流（PCM 分片，交手机 ASR）、控制命令（开始/停止、切换 Agent、选择话题等）。
- **语音链路**：手表音频 → 手机 ASR → 手机本地/远端 Agent → 手机 TTS；状态、识别文本、回复实时推回手表。
- **Agent 与话题**：手表可查看手机端可用 Agent 列表、切换当前 Agent；手机端当前会话标题/Agent 随状态推送。
- **配置**：
  - `src/entry/src/main/module.json5` 的 `metadata.client_id`：AGC「项目设置 → 常规 → 应用」的 Client ID（仓库中为占位符 `REPLACE_WITH_YOUR_AGC_CLIENT_ID`）；
  - `src/entry/src/main/ets/services/WatchBridge.ets` 的 `WATCH_APP_ID`：手表应用在 AGC 的 App ID（仓库中为占位符 `REPLACE_WITH_YOUR_WATCH_APP_ID`），`WATCH_BUNDLE` 为手表包名（默认 `com.ronnie.jarviswatch`）；
  - 本地构建时在根目录创建 `wear.local.json`（已 gitignore）：`{ "clientId": "<AGC Client ID>", "watchAppId": "<手表 App ID>" }`，`./build.sh` 会自动临时注入并还原；也可以按提示直接替换两个占位符；
  - 开源使用/二次分发时请使用你在 AGC 创建的应用信息，并保证手机与手表应用来自同一 AGC 项目，签名 profile 中 app-identifier 匹配（详见 Wear Engine P2P 配对要求）。

---

## 附录：模块与分类对照

| 目录/文件 | 所属分类 | 作用 |
|---|---|---|
| `src/agentcore/` | 基础 | 本地 Agent 内核、Provider/Agent 配置、工具与技能、Node 桥 |
| `src/entry/.../pages/Chat.ets` | 基础 + 拓展 | 聊天 UI、本地/远端 Hub 会话交互 |
| `src/entry/.../services/HubClient.ets` | 拓展 | 远端 Hub HTTP/SSE/终端客户端（独立模块） |
| `src/entry/.../pages/Terminal.ets` | 基础 + 拓展 | 会话终端 TUI（依赖 Hub 终端协议） |
| `src/sysbridge/`、`sysbridge-common/` | 基础 | 系统能力桥、无障碍/设备能力 |
| `src/entry/.../services/VoicePipeline.ets` 等语音文件 | 进阶 · 语音 | 唤醒、声纹、ASR、TTS、状态机与路由 |
| `src/entry/.../services/WatchBridge.ets` | 进阶 · 手表 | Wear Engine P2P 手机侧桥接 |
| `assets/ssh2.bundle.v2.js` + `ssh_exec` 工具 | 拓展 | 本地 Agent 的 SSH 远程执行依赖 |
