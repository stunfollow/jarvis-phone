# agentcore 接入指南

`agentcore` 是一个可复用的鸿蒙 HAR：在 App 进程内拉起内嵌 Node，跑本地 Agent，对外提供与云端 Hub 一致的 `/agent/*` 协议。聊天、语音、TUI 都通过这套协议接进来，运行时和界面解耦。

> 版本：1.1.0  
> 依赖：`@fellow99/node-bridge@0.2.0`、`@fellow99/node-runtime@26.13.0`  
> 平台：HarmonyOS / OpenHarmony，Stage 模型

---

## 1. 接入步骤

### 1.1 引入模块

把 `agentcore` 目录放进宿主工程（或发布成 HAR），在宿主 `oh-package.json5` 里加依赖：

```json5
{
  "dependencies": {
    "agentcore": "file:../agentcore"
  }
}
```

宿主 `build-profile.json5` 的 `modules` 里加入：

```json5
{
  "name": "agentcore",
  "srcPath": "./agentcore"
}
```

### 1.2 在 EntryAbility 启动

```ts
import { common } from '@kit.AbilityKit';
import { AgentRuntime } from 'agentcore';

export default class EntryAbility extends UIAbility {
  onCreate(): void {
    const options: AgentCoreOptions = {
      appName: 'MyApp',
      agentId: 'assistant',
      agentName: '助手',
      port: 15579,                       // 每个 App 用不同端口
      devicePort: 15580,                 // 设备桥端口，默认 port+1
      workdir: this.context.filesDir,    // Agent 数据在 <workdir>/workspace/
      systemPrompt: '你是 MyApp 的本地助手。',
      features: {
        feishu: false,                   // 不需要飞书就关掉
        webSearch: true,
        webFetch: true,
        scripts: true,
        http: true,
        remember: true,
        skills: true,
        seedSkills: true,
        location: true,                   // 只读位置
        camera: true,                     // 系统相机拍一张
        photos: true,                     // 系统选图
        vault: true,                       // Obsidian 网关（需 .config/vault.json）
        tasks: true,                      // 公司任务看板
        phone: true,                      // 后台动作 + 白名单前台动作
        a11y: true,                       // 无障碍读屏/代点
        document: true,                   // 系统文档选择器
        screenshot: true,                 // 截屏（需 CUSTOM_SCREEN_CAPTURE）
        share: true                       // 分享收件箱
      },
      maxSteps: 24
    };
    AgentRuntime.get().ensureStarted(this.context, options).then((ok: boolean) => {
      if (ok) {
        const base: string = AgentRuntime.get().baseUrl();
        const token: string = AgentRuntime.get().token();
        // 把 base / token 交给你的聊天、语音、TUI 客户端
      }
    });
  }
}
```

`ensureStarted(ctx)` 不传 options 时使用 jarvis 默认配置（`fan`、15578、飞书/搜索/脚本全开），方便 jarvis 继续用。

### 1.3 用 Hub 协议接聊天

本地服务默认监听 `127.0.0.1:<port>`，协议与云端 Hub 一致：

```
GET  /agent/agents
GET  /agent/conversations
POST /agent/conversations
GET  /agent/conversations/:id/messages
POST /agent/conversations/:id/messages   // SSE: delta / tool / done / error
GET  /agent/sessions
POST /agent/sessions/resume
GET  /health                              // 免 token
```

请求头：

```
X-Agent-Token: <AgentRuntime.get().token()>
```

`/health` 免鉴权；其余接口在启动时生成了 token 的情况下都会校验。token 存在 `<workdir>/.agent-token`，并写入 `AppStorage['localAgentToken']`，宿主 UI 可以直接取。

---

## 2. 宿主配置字段

```ts
interface AgentCoreOptions {
  appName?: string;          // 系统提示里的 App 名
  agentId?: string;          // 默认 Agent id
  agentName?: string;        // 默认 Agent 显示名
  systemPrompt?: string;     // 追加到系统提示末尾的宿主指令
  port?: number;             // 默认 15578
  devicePort?: number;       // 设备桥端口，默认 port+1
  workdir?: string;          // 默认 ctx.filesDir
  features?: AgentFeatureOptions;
  tools?: { allow?: string[]; deny?: string[] };
  maxSteps?: number;         // 默认 24
  providers?: AgentProviderOptions[];
  agents?: Record<string, AgentDefinitionOptions>;
}
```

### Provider

```ts
interface AgentProviderOptions {
  id: string;
  name?: string;
  base: string;
  key?: string;
  models: string[];
  defaultModel?: string;
  modelEffort?: Record<string, string>;
  contextWindow?: number;
  autoCompactTokens?: number;
  compactThresholdRatio?: number;
  compactRetainRatio?: number;
  compactHeadroomTokens?: number;
  maxOutputTokens?: number;
  compactMaxTokens?: number;
}
```

不传 `providers` 时使用默认的 DeepSeek + 本地 Qwen 配置，并从环境变量 `DEEPSEEK_KEY` / `QWEN_KEY` 读取 key。

### Agent

```ts
interface AgentDefinitionOptions {
  name?: string;
  provider: string;
  model: string;
  effort?: string;
  dir?: string;              // 默认 agents/<id>
  maxSteps?: number;
  toolsAllow?: string[];
  toolsDeny?: string[];
}
```

---

## 3. 工具注册表

内置工具不再是一个大 switch，而是带元数据的定义：

| 工具 | 风险 | 说明 |
|---|---|---|
| `list_files` / `read_file` / `write_file` | read / read / write | 限制在 Agent 工作目录 |
| `remember` | write | 写 `MEMORY.md` |
| `list_skills` / `use_skill` / `skill` | read | 技能目录 + 按需加载 |
| `get_time` | read | 当前时间和今天/明天/后天 0 点秒数 |
| `feishu_api` | write | 飞书 OpenAPI，可关 |
| `calendar` | read | 只读飞书日历：list_calendars / events / today / tomorrow |
| `todo` | write | 飞书个人待办：list / get / create / complete / uncomplete；写操作需 confirm=true |
| `location` | read | 只读当前位置；ArkTS `DeviceBridge` 提供 `/location` |
| `camera_look` | read | 系统相机拍一张，交给视觉模型 |
| `photo_look` | read | 系统选图，用户选中后交给视觉模型 |
| `vault_search` / `vault_read` / `vault_list` | read | Obsidian 网关只读 |
| `vault_capture` | write | 只写 `Capture/fan`，七列单行 |
| `tasks_*` | read/write | 公司任务看板；写只允许 `Todolist_System` |
| `phone_action` | write | 白名单手机动作；切前台动作必须 `foreground=true` |
| `phone_screen` / `phone_click` | read/write | 无障碍读屏 / 按文字点击 |
| `document_pick` | read | 系统文档选择器；文本类返回正文 |
| `screen_capture` | read | 截屏；需 `CUSTOM_SCREEN_CAPTURE` |
| `share_inbox` | read | 其他 App 分享给 Jarvis 的内容 |
| `web_search` | read | 联网搜索，可关 |
| `web_fetch` | read | 任意公网 HTTPS；禁止内网；HTML→文本，JSON 格式化 |
| `run_script` | dangerous | 跑 `scripts/*.js`，可关 |
| `http_request` | write | HTTPS 白名单，可关 |

每个工具声明 `timeoutMs`、`risk`、`parallelSafe`、可选 `feature`。执行管线统一做：

- 参数 JSON 解析 + required/type 校验
- 超时（默认 30s，工具可覆盖）
- 审计（`facts.toolAudit`，最近 100 条）
- 结果溢出：超过 8000 字符写 `spill/<session>/<tool>-<ts>.txt`，模型只看到头 4096 + 尾 1024 + 路径
- 按 Agent / 宿主配置做 allow/deny

`GET /tools` 可以看到当前 Agent 实际可见的工具和风险级别。

### 设备桥

设备能力由 ArkTS 的 `DeviceBridge` 提供（Node 不直接调系统 API）：

- 监听 `127.0.0.1:<devicePort>`（默认 `port+1`），`GET /health`
- `GET /location?precise=1|0`：定位
- `GET /camera/pick` / `GET /photo/pick`：相机/相册
- `GET /document/pick?max=N`：系统文档选择器
- `GET /screen/capture`：截屏（需 `ohos.permission.CUSTOM_SCREEN_CAPTURE`）
- `GET /a11y/current?refresh=1|0` / `GET /a11y/click?text=...`：读屏 / 按文字点击
- `POST /phone/action`：JSON 手机动作；通过公共事件交给宿主 `PhoneActions` 执行并回传结果
- Node 通过环境变量 `AGENT_DEVICE_BASE` 访问
- 只要 location/camera/photos/phone/a11y/document/screenshot 任一开启，设备桥就会启动
- 宿主需要在 `module.json5` 声明对应权限和 reason

### 手机动作/分享

- `phone_action` 后台动作：clipboard / notify / volume / torch / toast
- 切前台动作：open_app / open_url / dial / sms / alarm / navigate / search；必须 `foreground=true`
- 宿主 `EntryAbility` 订阅 `com.ronnie.jarvisphone.PHONE_ACTION`，调用 `PhoneActions` 后发 `PHONE_RESULT`
- 分享目标：`skills` 增加 `ohos.want.action.sendData`；收到的文本/链接/文件写 `<workdir>/workspace/share-inbox/`
- 第三方 App 没有公开的个人账号后台接口；无障碍只能在目标 App 前台时操作

### 相机/相册

- `GET /camera/pick`：`cameraPicker.pick` 打开系统相机，拍一张存到 `<workdir>/workspace/camera/`
- `GET /photo/pick`：`PhotoViewPicker` 打开系统选图，用户选中后复制到同一目录
- 两者都不需要 `CAMERA` / `READ_IMAGEVIDEO` 权限；不会后台偷拍或自动翻相册
- 必须在 UIAbility 前台调用，picker 才能弹出
- Node 侧 `camera_look` / `photo_look` 读取图片并以 `image_url` 调视觉模型

### web_fetch

- `web_fetch(url, maxChars?)` 抓任意**公网 HTTPS**，不受 `http_request` 白名单限制
- 禁止 `localhost`、内网、link-local、云元数据地址；只允许 `https://`
- 不执行 JS、不登录、不带 cookie；HTML 转纯文本，JSON 自动格式化
- 响应上限 2MB；结果过大由工具 spill 到 `spill/<session>/`
- GitHub API/raw 自动带 `workspace/.config/github.json` 里的 token（如果有）

### Obsidian vault

- 配置：`workspace/.config/vault.json` 或 `agents/<id>/.config/vault.json`
  ```json
  {"base":"http://<vault-gateway>:8790","token":"..."}
  ```
- 工具：`vault_search` / `vault_read` / `vault_list` / `vault_capture`
- 读 `Wiki` / `Capture` / `RAW`；写只有 `Capture/fan`
- `vault_capture` 要求单行七列，最多 2000 字
- `.config` 对模型文件工具屏蔽；工具内部读取 token
- 网关不可达时返回明确错误，不 fallback 到模型记忆

---

## 4. 技能包：SKILL.md + tools.json

技能不再只是提示词。一个技能目录可以带自己的工具：

```
skills/weather/
  SKILL.md
  tools.json
  tools/get.js
```

`SKILL.md`：

```markdown
---
name: 天气
description: 查询城市天气
when: 用户问天气、气温、降雨
triggers: 天气,气温,下雨
version: 1
---

# 天气

先确认城市；没有城市时先问用户。
```

`tools.json`：

```json
{
  "version": 1,
  "tools": [
    {
      "name": "get",
      "description": "查询城市天气",
      "parameters": {
        "type": "object",
        "properties": { "city": { "type": "string" } },
        "required": ["city"]
      },
      "entry": "tools/get.js",
      "risk": "read",
      "timeoutMs": 10000,
      "parallelSafe": true
    }
  ]
}
```

`tools/get.js`：

```js
module.exports = async function (args, ctx) {
  // args.city
  // ctx.agentId / ctx.sessionId / ctx.dir
  return { city: args.city, temp: 23 };
};
```

行为：

- 系统提示只列技能目录，不塞全文。
- 模型调用 `use_skill`（或 `skill`）加载全文，同时激活该技能声明的工具。
- 工具名默认变成 `<skillId>.<toolName>`，避免和内置工具冲突。
- 脚本在 `vm` 上下文里跑，禁用 `child_process` / `cluster`；超时由工具定义控制。
- 结果超过 8000 字符自动溢出到文件。

> 安全边界：技能包是本地工作区代码，等同于用户自己写的脚本。不要从不可信来源直接导入；后续会加权限声明、签名和审批。

---

## 5. 上下文与循环

- **压缩阈值**：`min(contextWindow × 0.8, contextWindow − maxOutput − headroom)`；可用 `autoCompactTokens` 直接指定，但会被 `W−O−2048` 夹住。
- **保留窗口**：`min(threshold × 0.5, (contextWindow − maxOutput) × 16%)`，按消息边界切；保证保留量小于阈值，不会出现 `cut=0`。
- **摘要模型**：当前模型；溢出错误会自动压缩后重试一次。
- **兜底**：摘要失败或单轮过长时，硬裁剪最老消息并写 `drop` 事件。
- **重复调用守卫**：同一工具 + 同一参数第 3/5/8 次注入提醒，第 10 次硬停。
- **硬上限**：`maxSteps`，默认 24。

---

## 6. 本地鉴权

- 启动时生成 32 位 token，存 `<workdir>/.agent-token`。
- 除 `/health` 外，所有接口要求 `X-Agent-Token` 或 `Authorization: Bearer <token>`。
- 只绑定 `127.0.0.1`，不做 LAN。
- token 同时写入 `AppStorage['localAgentToken']`，宿主 UI 可直接取。
- 不要打印 token；不要把它传给 WebView 或第三方页面。

---

## 7. 生命周期与限制

- 内嵌 Node 每进程只能启动一次；`configure()` 必须在第一次 `ensureStarted` 之前调用。
- Node 生命周期跟 App 进程；进程被杀后需重新进 App 启动。
- `libnode.so` 约 117MB，每个 App 各自打包一份。
- `--jitless` 下 WASM / `fetch` 不可用，脚本 HTTP 用 `http` / `https`。
- 每个 App 用不同端口；不要复用 jarvis 的包名或签名。
- 后台常驻受鸿蒙限制；`agentcore` 不承诺系统级常驻。

---

## 8. 最小检查清单

1. 宿主 `bundleName` / 签名独立，端口不撞。
2. `oh-package.json5` 引入 `agentcore`、`node-bridge`、`node-runtime`。
3. `build-profile.json5` 加模块。
4. EntryAbility 传 `AgentCoreOptions`。
5. 聊天/语音/TUI 用 `AgentRuntime.baseUrl()` + `token()`。
6. 不需要的能力在 `features` 里关掉。
7. 自带技能包放 `workspace/agents/<id>/skills/<skillId>/`。
8. 真机验证：`/health`、`/tools`、`/skills`、一次带工具的对话。
