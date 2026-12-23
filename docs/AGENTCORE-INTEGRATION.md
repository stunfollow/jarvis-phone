# agentcore Integration Guide

`agentcore` is a reusable HarmonyOS HAR: it starts an embedded Node inside the App process, runs a local Agent, and exposes the same `/agent/*` protocol as the cloud Hub. Chat, voice, and TUI all connect through this protocol, decoupling the runtime from the UI.

> Version: 1.1.0  
> Dependencies: `@fellow99/node-bridge@0.2.0`, `@fellow99/node-runtime@26.13.0`  
> Platform: HarmonyOS / OpenHarmony, Stage model

---

## 1. Integration Steps

### 1.1 Import the Module

Place the `agentcore` directory in the host project (or publish it as a HAR), and add the dependency in the host's `oh-package.json5`:

```json5
{
  "dependencies": {
    "agentcore": "file:../agentcore"
  }
}
```

Add it to `modules` in the host's `build-profile.json5`:

```json5
{
  "name": "agentcore",
  "srcPath": "./agentcore"
}
```

### 1.2 Start in EntryAbility

```ts
import { common } from '@kit.AbilityKit';
import { AgentRuntime } from 'agentcore';

export default class EntryAbility extends UIAbility {
  onCreate(): void {
    const options: AgentCoreOptions = {
      appName: 'MyApp',
      agentId: 'assistant',
      agentName: 'Assistant',
      port: 15579,                       // use a different port for each App
      devicePort: 15580,                 // device bridge port, defaults to port+1
      workdir: this.context.filesDir,    // Agent data lives in <workdir>/workspace/
      systemPrompt: 'You are the local assistant of MyApp.',
      features: {
        feishu: false,                   // turn off if Feishu is not needed
        webSearch: true,
        webFetch: true,
        scripts: true,
        http: true,
        remember: true,
        skills: true,
        seedSkills: true,
        location: true,                   // read-only location
        camera: true,                     // take one photo with the system camera
        photos: true,                     // system photo picker
        vault: true,                       // Obsidian gateway (requires .config/vault.json)
        tasks: true,                      // company task board
        phone: true,                      // background actions + allowlisted foreground actions
        a11y: true,                       // accessibility screen reading / tap on behalf
        document: true,                   // system document picker
        screenshot: true,                 // screenshot (requires CUSTOM_SCREEN_CAPTURE)
        share: true                       // share inbox
      },
      maxSteps: 24
    };
    AgentRuntime.get().ensureStarted(this.context, options).then((ok: boolean) => {
      if (ok) {
        const base: string = AgentRuntime.get().baseUrl();
        const token: string = AgentRuntime.get().token();
        // hand base / token to your chat, voice, and TUI clients
      }
    });
  }
}
```

When `ensureStarted(ctx)` is called without options, it uses the jarvis default configuration (`fan`, 15578, Feishu/search/scripts all enabled), so jarvis can keep using it as before.

### 1.3 Connect Chat with the Hub Protocol

The local service listens on `127.0.0.1:<port>` by default, with the same protocol as the cloud Hub:

```
GET  /agent/agents
GET  /agent/conversations
POST /agent/conversations
GET  /agent/conversations/:id/messages
POST /agent/conversations/:id/messages   // SSE: delta / tool / done / error
GET  /agent/sessions
POST /agent/sessions/resume
GET  /health                              // no token required
```

Request header:

```
X-Agent-Token: <AgentRuntime.get().token()>
```

`/health` requires no authentication; all other endpoints validate the token when one was generated at startup. The token is stored at `<workdir>/.agent-token` and also written to `AppStorage['localAgentToken']`, so host UI can read it directly.

---

## 2. Host Configuration Fields

```ts
interface AgentCoreOptions {
  appName?: string;          // App name in the system prompt
  agentId?: string;          // default Agent id
  agentName?: string;        // default Agent display name
  systemPrompt?: string;     // host instructions appended to the end of the system prompt
  port?: number;             // default 15578
  devicePort?: number;       // device bridge port, defaults to port+1
  workdir?: string;          // default ctx.filesDir
  features?: AgentFeatureOptions;
  tools?: { allow?: string[]; deny?: string[] };
  maxSteps?: number;         // default 24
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

When `providers` is not passed, the default DeepSeek + local Qwen configuration is used, and keys are read from the environment variables `DEEPSEEK_KEY` / `QWEN_KEY`.

### Agent

```ts
interface AgentDefinitionOptions {
  name?: string;
  provider: string;
  model: string;
  effort?: string;
  dir?: string;              // default agents/<id>
  maxSteps?: number;
  toolsAllow?: string[];
  toolsDeny?: string[];
}
```

---

## 3. Tool Registry

Built-in tools are no longer a big switch, but definitions with metadata:

| Tool | Risk | Description |
|---|---|---|
| `list_files` / `read_file` / `write_file` | read / read / write | Restricted to the Agent working directory |
| `remember` | write | Writes `MEMORY.md` |
| `list_skills` / `use_skill` / `skill` | read | Skill catalog + on-demand loading |
| `get_time` | read | Current time and the 0:00 timestamp for today/tomorrow/the day after tomorrow |
| `feishu_api` | write | Feishu OpenAPI, can be disabled |
| `calendar` | read | Read-only Feishu calendar: list_calendars / events / today / tomorrow |
| `todo` | write | Feishu personal todos: list / get / create / complete / uncomplete; write operations require confirm=true |
| `location` | read | Read-only current location; ArkTS `DeviceBridge` provides `/location` |
| `camera_look` | read | Take one photo with the system camera and hand it to the vision model |
| `photo_look` | read | System photo picker; after the user selects, hand it to the vision model |
| `vault_search` / `vault_read` / `vault_list` | read | Obsidian gateway read-only |
| `vault_capture` | write | Write-only `Capture/fan`, seven columns single line |
| `tasks_*` | read/write | Company task board; writes allowed only to `Todolist_System` |
| `phone_action` | write | Allowlisted phone actions; foreground-switching actions must set `foreground=true` |
| `phone_screen` / `phone_click` | read/write | Accessibility read screen / tap by text |
| `document_pick` | read | System document picker; returns body text for text types |
| `screen_capture` | read | Screenshot; requires `CUSTOM_SCREEN_CAPTURE` |
| `share_inbox` | read | Content shared by other Apps to Jarvis |
| `web_search` | read | Web search, can be disabled |
| `web_fetch` | read | Any public HTTPS; intranet forbidden; HTML→text, JSON formatted |
| `run_script` | dangerous | Runs `scripts/*.js`, can be disabled |
| `http_request` | write | HTTPS allowlist, can be disabled |

Each tool declares `timeoutMs`, `risk`, `parallelSafe`, and optional `feature`. The execution pipeline uniformly handles:

- Argument JSON parsing + required/type validation
- Timeout (default 30s, overridable by the tool)
- Audit (`facts.toolAudit`, latest 100 entries)
- Result overflow: over 8000 characters writes to `spill/<session>/<tool>-<ts>.txt`; the model only sees head 4096 + tail 1024 + path
- Allow/deny according to Agent / host configuration

`GET /tools` shows the tools actually visible to the current Agent and their risk levels.

### Device Bridge

Device capabilities are provided by ArkTS `DeviceBridge` (Node does not call system APIs directly):

- Listens on `127.0.0.1:<devicePort>` (default `port+1`), `GET /health`
- `GET /location?precise=1|0`: location
- `GET /camera/pick` / `GET /photo/pick`: camera / gallery
- `GET /document/pick?max=N`: system document picker
- `GET /screen/capture`: screenshot (requires `ohos.permission.CUSTOM_SCREEN_CAPTURE`)
- `GET /a11y/current?refresh=1|0` / `GET /a11y/click?text=...`: read screen / tap by text
- `POST /phone/action`: JSON phone action; delivered to host `PhoneActions` via common event for execution and result returned
- Node accesses it via the environment variable `AGENT_DEVICE_BASE`
- The device bridge starts whenever any of location/camera/photos/phone/a11y/document/screenshot is enabled
- The host must declare the corresponding permissions and reason in `module.json5`

### Phone Actions / Sharing

- `phone_action` background actions: clipboard / notify / volume / torch / toast
- Foreground-switching actions: open_app / open_url / dial / sms / alarm / navigate / search; must have `foreground=true`
- Host `EntryAbility` subscribes to `com.ronnie.jarvisphone.PHONE_ACTION`, calls `PhoneActions`, then sends `PHONE_RESULT`
- Share target: add `ohos.want.action.sendData` to `skills`; received text/link/file is written to `<workdir>/workspace/share-inbox/`
- Third-party Apps have no public personal-account backend interface; accessibility can only operate while the target App is in the foreground

### Camera / Gallery

- `GET /camera/pick`: `cameraPicker.pick` opens the system camera, takes one photo and saves it to `<workdir>/workspace/camera/`
- `GET /photo/pick`: `PhotoViewPicker` opens the system photo picker; after the user selects, copies it to the same directory
- Neither requires `CAMERA` / `READ_IMAGEVIDEO` permissions; no covert background capture or automatic gallery browsing
- Must be called while UIAbility is in the foreground for the picker to appear
- Node-side `camera_look` / `photo_look` read the image and call the vision model with `image_url`

### web_fetch

- `web_fetch(url, maxChars?)` fetches any **public HTTPS**, not restricted by the `http_request` allowlist
- Forbids `localhost`, intranet, link-local, and cloud metadata addresses; only `https://` is allowed
- Does not execute JS, log in, or send cookies; HTML is converted to plain text, JSON is auto-formatted
- Response limit 2MB; oversized results are spilled by the tool to `spill/<session>/`
- GitHub API/raw automatically carries the token from `workspace/.config/github.json` (if present)

### Obsidian Vault

- Configuration: `workspace/.config/vault.json` or `agents/<id>/.config/vault.json`
  ```json
  {"base":"http://<vault-gateway>:8790","token":"..."}
  ```
- Tools: `vault_search` / `vault_read` / `vault_list` / `vault_capture`
- Reads `Wiki` / `Capture` / `RAW`; writes only to `Capture/fan`
- `vault_capture` requires a single line with seven columns, at most 2000 characters
- `.config` is hidden from the model's file tools; the tool reads the token internally
- Returns a clear error when the gateway is unreachable, without falling back to model memory

---

## 4. Skill Packs: SKILL.md + tools.json

Skills are no longer just prompts. A skill directory can carry its own tools:

```
skills/weather/
  SKILL.md
  tools.json
  tools/get.js
```

`SKILL.md`:

```markdown
---
name: weather
description: Query city weather
when: User asks about weather, temperature, rain
triggers: weather,temperature,rain
version: 1
---

# Weather

Confirm the city first; if no city is given, ask the user first.
```

`tools.json`:

```json
{
  "version": 1,
  "tools": [
    {
      "name": "get",
      "description": "Query city weather",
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

`tools/get.js`:

```js
module.exports = async function (args, ctx) {
  // args.city
  // ctx.agentId / ctx.sessionId / ctx.dir
  return { city: args.city, temp: 23 };
};
```

Behavior:

- The system prompt only lists the skill catalog, not the full text.
- The model calls `use_skill` (or `skill`) to load the full text, which also activates the tools declared by that skill.
- Tool names become `<skillId>.<toolName>` by default, avoiding conflicts with built-in tools.
- Scripts run in a `vm` context with `child_process` / `cluster` disabled; timeout is controlled by the tool definition.
- Results over 8000 characters automatically spill to a file.

> Security boundary: skill packs are local workspace code, equivalent to scripts written by the user. Do not import directly from untrusted sources; permission declarations, signing, and approval will be added later.

---

## 5. Context and Loop

- **Compaction threshold**: `min(contextWindow × 0.8, contextWindow − maxOutput − headroom)`; can be specified directly with `autoCompactTokens`, but will be clamped to `W−O−2048`.
- **Retention window**: `min(threshold × 0.5, (contextWindow − maxOutput) × 16%)`, split at message boundaries; guarantees the retained amount is less than the threshold, so `cut=0` never occurs.
- **Summary model**: current model; overflow errors automatically compact and retry once.
- **Fallback**: when summarization fails or a single turn is too long, hard-trim the oldest messages and write a `drop` event.
- **Repeated-call guard**: for the same tool + same arguments, inject a reminder on the 3rd/5th/8th call, hard stop on the 10th.
- **Hard limit**: `maxSteps`, default 24.

---

## 6. Local Authentication

- Generates a 32-character token at startup and stores it in `<workdir>/.agent-token`.
- Except `/health`, all endpoints require `X-Agent-Token` or `Authorization: Bearer <token>`.
- Binds only to `127.0.0.1`, no LAN.
- The token is also written to `AppStorage['localAgentToken']`, so host UI can read it directly.
- Do not print the token; do not pass it to a WebView or third-party page.

---

## 7. Lifecycle and Limitations

- Embedded Node can only be started once per process; `configure()` must be called before the first `ensureStarted`.
- Node's lifecycle follows the App process; after the process is killed, reopening the App restarts it.
- `libnode.so` is about 117MB, and each App packages its own copy.
- Under `--jitless`, WASM / `fetch` are unavailable; scripts use `http` / `https` for HTTP.
- Each App uses a different port; do not reuse jarvis's package name or signing.
- Background persistence is subject to HarmonyOS restrictions; `agentcore` does not promise system-level persistence.

---

## 8. Minimal Checklist

1. Host `bundleName` / signing are independent and ports do not clash.
2. `oh-package.json5` includes `agentcore`, `node-bridge`, `node-runtime`.
3. `build-profile.json5` adds the module.
4. EntryAbility passes `AgentCoreOptions`.
5. Chat/voice/TUI use `AgentRuntime.baseUrl()` + `token()`.
6. Disable unneeded capabilities in `features`.
7. Put your own skill packs in `workspace/agents/<id>/skills/<skillId>/`.
8. Real-device verification: `/health`, `/tools`, `/skills`, and one conversation with a tool.
