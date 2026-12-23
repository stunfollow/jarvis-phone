# Feature Description

This document divides jarvis-phone features into three categories by barrier to use:

| Category | Meaning | Required external components |
|---|---|---|
| Basic features | Local Agent and system capabilities usable on the phone with only the phone App installed | Only a working OpenAI-compatible model interface (local or cloud) |
| Extended features | Connect to the Agent / services on your own computer, other computers, or servers | Need to deploy or already have a compatible Hub gateway / remote service |
| Advanced features | Voice section and watch section | Local voice capabilities work out of the box; cloud ASR and watch require extra configuration |

---

## I. Basic Features (usable with the phone's local Agent alone)

Corresponding code modules: `src/entry` (main App), `src/agentcore` (local Agent core), `src/sysbridge` (system capability bridge).

### 1.1 Local Agent Core (agentcore)

The App embeds a Node runtime (`@fellow99/node-bridge` + `node-runtime`), runs `bootstrap.js` in the app sandbox, and exposes a local HTTP API to the App (default `127.0.0.1:15578`, random token generated at startup for authentication):

- **Multiple Providers**: any OpenAI-compatible `/v1/chat/completions` interface; configure name, Base URL, API Key, model list, default model, context window, and per-model thinking effort (`low / medium / high / xhigh / max`) on the App's Provider settings page.
- **Multiple Agents**: each Agent has its own working directory, system prompt, model/Provider, thinking effort, and tool switches; one local Agent (`fan`) is built in by default.
- **Session management**: create/switch/rename/delete sessions, with context isolated per Agent; messages and tool call records are persisted to the sandbox.
- **Streaming chat**: SSE outputs `delta / tool / status / done / error`; supports a tool call loop (default max 24 steps).
- **Context management**: auto compaction under token pressure, context overflow retry, `/compact` manual compaction, tool result truncation, and repeated call guard.
- **Stability**: model request timeout 120 seconds, connection timeout 10 seconds; network jitter errors (connection failure, connection reset, unreachable, transient DNS errors, HTTP 502/503/504) automatically wait 3 seconds and retry, up to 2 times, and push retry status to the UI; deterministic errors such as 4xx are not retried.
- **Running status**: the local Hub exposes each Agent's `working` status for the top Agent chip to display a green/orange dot.

Built-in tools (controlled by feature switches `features`, can be turned off individually in settings):

| Category | Tools | Description |
|---|---|---|
| Workspace files | `list_files`, `read_file`, `write_file` | Read/write the Agent working directory and download directory |
| Memory and skills | `remember`, `list_skills`, `use_skill` / `skill` | Local memory, skill pack loading (`SKILL.md` + tool definitions) |
| Basic capabilities | `get_time`, `web_search`, `web_fetch` | Current time, search (Bing / optional Tavily), fetching public HTTPS web pages |
| Phone actions | `phone_action` | Allowlisted actions: clipboard, notification, volume, flashlight, Toast, open app/link, dial, SMS, alarm, navigate, search; foreground-switching actions require confirmation |
| Location and multimodal | `location`, `camera_look`, `photo_look`, `image_look` | Location, system camera/photo picker, image understanding or OCR |
| Documents and files | `document_read`, `document_pick`, `document_save`, `screen_capture`, `send_file`, `share_inbox` | Read documents, pick/save files, screenshot, share files and inbox |
| Scripts and HTTP | `run_script`, `http_request` | Run script tools in the sandbox, controlled HTTP requests (public HTTPS only, intranet/metadata forbidden) |
| System capability bridge | `sys_status`, `sys_files`, `sys_photos`, `sys_screen`, `sys_apps`, `sys_process`, `sys_logs` | Access system capabilities through `sysbridge`; reports "not enabled" clearly when disabled |
| Accessibility | `phone_screen`, `phone_click` | Read screen text/DOM dump and tap on behalf (requires the user to enable the screen assistant in system settings) |
| External integrations | `feishu_api`, `calendar`, `calendar_delete`, `todo`, `vault_*`, `tasks_*`, `ssh_exec` | Present by default but require individual configuration to be usable; see "Extended Features" |

All local Agent configuration (`config.json`), sessions, workspace files, API Keys, and access tokens are stored only under the app sandbox `/data/app/.../files/`; they do not enter the code repository and do not leave the device (unless the model request itself is sent to the Provider you configured).

### 1.2 Chat Page

`src/entry/src/main/ets/pages/Chat.ets`:

- Top Agent chip: select/switch the current Agent, pin frequently used Agents, show a blinking green dot while working, an orange notification dot when finished, and a red offline dot; supports drag to reorder.
- Message stream: user/assistant bubbles, Markdown rendering, code blocks, tables, tool call records (`tool` metadata), copy, long-press actions.
- Send control: send/queue (messages are auto-queued while the current answer is not finished, with support for "send early"), stop (ESC / double-tap gesture), error prompt and manual retry, automatic reconciliation/resend on failure.
- History sessions: new, switch, rename, delete, resume; retains the last used session and mode of the current Agent.
- Files: the chat page uploads attachments to `inbox/<session ID>/`, downloads/views `outbox` files, and supports document and image preview.
- Commands: `/new`, `/resume`, `/rename`, `/compact`, `/model`, `/effort`, `/status`, `/help`, etc.
- Notifications: sends a system notification when an answer completes or fails (including foreground/background determination).
- Background keep-alive: enables a chat background task while answering, avoiding connection drops after moving to the background.
- Voice mode entry: in text mode you can switch voice input/playback (see "Advanced Features · Voice").

### 1.3 Terminal TUI Page

`src/entry/src/main/ets/pages/Terminal.ets` + `resources/rawfile/term/` (xterm.js):

- Opens a terminal view inside the App, sharing the same session as chat (switched via the Hub's `switch-runtime`).
- The terminal connects via WebSocket (`/agent/conversations/:id/terminal/ws`), supporting foreground/background reconnect and multi-Hub sessions.
- Whether the terminal is needed depends on whether the connected Hub implements the terminal protocol; the local Agent's terminal capability depends on the Hub version actually running.

### 1.4 Settings and Configuration Pages

`Settings.ets` / `AgentPanel.ets` / `VaultPanel.ets`:

- Hub management: add/edit/delete Hubs, switch the current Hub, save tokens; built-in local Hub (`http://127.0.0.1:15578`, no need to manually enter a token).
- Provider / model management: add, edit, delete Providers; fetch the model list, set the default thinking effort per model, masked API Key display.
- Agent management: add/edit Agents, select Provider and model, working directory, capability switches, permission/approval level.
- Display and permissions: display mode, approval mode, permission level, thinking effort, quick commands (configured per Agent), wake Agent.
- Voice/AI configuration: see the voice section; secret-type configuration is stored locally only.

### 1.5 System Capability Bridge (sysbridge)

`src/sysbridge` + `src/sysbridge-common`:

- Independent HAR module running a local restricted HTTP service that provides the local Agent with system capabilities such as screen, apps, files, gallery, processes, and logs; the Agent does not directly touch system credentials.
- The connection is established via local HDC / device bridge, and capabilities are enabled item by item by switch; interfaces use a randomly generated per-start token for authentication (the token exists only in local configuration and Node environment variables, never enters prompts, and is never written to logs).
- On the main App side, `SystemBridgeManager.ets` handles service lifecycle and status checks; the settings page provides capability switches and audit records.
- The accessibility service (`JarvisAccessibilityAbility.ets`) provides screen reading and click capabilities, taking effect after the user enables the screen assistant in system settings.

### 1.6 Desktop Card and Quick Entry

- Desktop card (`VoiceCard` / `VoiceCardLarge`, `form_config.json`): shows the current wake Agent and voice status, and restores the saved wake Agent after cold start/reinstall.
- Shortcuts and notification entry (`shortcuts_config.json`): enter conversation or voice directly from the desktop shortcut / Solid notification.

---

## II. Extended Features (connecting to Agent on a computer / other computers / servers)

Corresponding code modules: `src/entry/src/main/ets/services/HubClient.ets` + Hub configuration in `model/AppSettings.ets` + cloud session flow in `Chat.ets`. This module is decoupled from the local Agent: the local Agent is just one of the "local Hubs", and cloud Hubs follow the same protocol.

### 2.1 Remote Hub Module (independent module)

- **Role**: a Hub is an Agent gateway running on your computer or server. The App connects to the Hub via HTTP/SSE and manages the Agents and sessions on that Hub; the Hub itself is responsible for invoking the local Claude Code / Codex / other Agent or model on its machine.
- **Configuration**: add multiple Hubs on the settings page (name, Base URL, Token) and switch the current Hub; supports cloud Hub and built-in local Hub coexisting.
- **Agent discovery**: `GET /agent/agents` gets the Agent list and online/working status; the top chip shows a red offline dot for remote Agents.
- **Session protocol**:
  - `GET /agent/conversations` list, `POST /agent/conversations` create, `PATCH /agent/conversations/:id` rename, `DELETE /agent/conversations/:id` delete;
  - `GET /agent/conversations/:id/messages` fetch history;
  - `POST /agent/conversations/:id/messages` send message; the response is an SSE stream: `event: delta / tool / status / done / error`;
  - `POST /agent/conversations/:id/compact` compact, `/stop` stop, `/switch-runtime` switch chat/terminal;
  - Terminal: `/agent/conversations/:id/terminal/ws` WebSocket passthrough.
- **Authentication**: except for the local Hub, all requests carry `Authorization: Bearer <token>` (also compatible with `X-Agent-Token`). The App does not store other credentials for remote servers.
- **Disconnect handling**: after an SSE disconnect or timeout, reconcile automatically (fetch server messages to determine whether they were delivered) and resend if not delivered; cloud failures show a prompt and retry; non-connection errors are reported directly.
- **Multi-Hub status**: `PinnedRef` distinguishes same-named Agents on different Hubs by `hubId|agentId`, and status polling requests run in parallel per Hub; the local Hub is not skipped because its token is empty.
- **Compatible targets**: any gateway implementing the above `/agent/*` HTTP+SSE protocol can connect (e.g. [jarvis-backend](https://github.com/stunfollow/jarvis-backend) or a self-hosted service); the server-side gateway is not in this repository and must be deployed according to the protocol.
- **Security advice**: when used across the public internet, configure an HTTPS reverse proxy for the Hub or access it only through trusted networking (such as Tailscale / LAN); `network_config.json` allows plaintext HTTP by default for compatibility with self-hosted services.

### 2.2 Remote Tools Callable by the Local Agent (extension points)

The following capabilities take effect only when the corresponding configuration file exists and the feature switch is on; configuration files are placed in the phone sandbox workspace or the Agent directory's `.config/`:

| Capability | Tools | Config | Description |
|---|---|---|---|
| SSH remote execution | `ssh_exec` | `.config/ssh.json` + `.config/ssh/fan_ed25519` | Pure JS `ssh2` (`assets/ssh2.bundle.v2.js`) connects to configured host aliases; write operations/reboots require user confirmation; command audit written to a local log |
| Obsidian Vault gateway | `vault_search`, `vault_read`, `vault_list`, `vault_capture`, `vault_write`, `vault_move`, `vault_sync` | `.config/vault.json` (base + token) | Connects to your deployed vault gateway, searches/reads/writes the knowledge base, syncs local cache, writes ticket files |
| Document extraction service | `document_read` | `.config/fan-tools.json` (base + token) | PDF/Office text extraction; self-hosted service |
| Feishu | `feishu_api`, `calendar`, `calendar_delete`, `todo` | `.feishu.json` (app_id/app_secret or user authorization) | Feishu OpenAPI; the tool layer handles token refresh and permission prompts |
| External tasks/calendar | `tasks_query`, `tasks_get`, `tasks_meta`, `tasks_create`, `tasks_update`, `tasks_progress`, `tasks_status`, `tasks_due` | Host/config file | Connects to your own task system or data source |
| GitHub helper | `http` / `web_fetch` related | `workspace/.config/github.json` (optional token) | Automatically carries the token when accessing api.github.com / raw; the token does not enter the model context |

These tools are all "narrow tools": they expose only explicit actions, with permissions and configuration controlled by the App settings page and local files.

#### Configuration Quick Reference

Configuration files are located in the app sandbox workspace directory (usually `/data/app/el2/100/base/com.ronnie.jarvisphone/haps/entry/files/workspace/`, writable via `hdc file send`; different Agent directories are determined by `dir` in `config.json`). Replace the values in the examples below with your own:

```jsonc
// workspace/.config/vault.json —— Obsidian Vault gateway
{ "base": "https://vault.example.com", "token": "<your vault gateway token>" }

// workspace/.config/github.json —— GitHub API optional token (also supports env var GITHUB_TOKEN)
{ "token": "<your GitHub personal access token>" }

// workspace/.search.json —— search config; defaults to Bing when not configured
// Optional Tavily: { "provider": "tavily", "key": "<Tavily API key>" }

// workspace/.feishu.json —— Feishu; App auto-generates an empty template on first launch
{ "app_id": "<Feishu App ID>", "app_secret": "<Feishu App Secret>", "allow": ["open.feishu.cn"] }

// <Agent directory>/.config/fan-tools.json —— PDF/Office document extraction service
{ "base": "https://docs.example.com", "token": "<document extraction service token>" }

// <Agent directory>/.config/ssh.json —— remote machines (ssh_exec)
{
  "defaults": { "port": 22, "timeoutMs": 30000, "maxOutput": 20000 },
  "hosts": {
    "my-pc": {
      "host": "100.64.0.1",              // your computer/server address (mesh network IP allowed)
      "user": "your-user",
      "port": 22,
      "key": ".config/ssh/my_ed25519",    // private key path relative to Agent directory, permissions 600
      "hostKeySha256": "SHA256:..."       // required: host public key fingerprint from ssh-keyscan/ssh-keygen
    }
  }
}
```

SSH also requires copying `assets/ssh2.bundle.v2.js` from the repository to `<Agent directory>/lib/ssh2.bundle.v2.js` (this file is not included in the App package; write it to the device as a local file). Private keys are recommended to be generated/stored only locally on the phone; do not commit them to the repository.

When external configs such as Feishu, Vault, SSH, and search are not filled in, the corresponding tools return a clear "not configured" prompt without affecting basic chat.

---

## III. Advanced Features

### 3.1 Voice Module

Corresponding code modules: `services/VoicePipeline.ets`, `AsrService.ets`, `AsrCloudClient.ets`, `WakeWordService.ets`, `KwsWorker.ets`, `VoiceprintGate.ets`, `VoiceprintWorker.ets`, `TtsService.ets`, `pages/Voice.ets`, etc.

**Overall state machine**: `idle → listening → thinking → speaking → error`; supports single-turn voice and continuous conversation modes; in continuous mode silence auto-sends.

#### Voice Wake (local offline KWS)

- Engine: `sherpa-onnx`'s `KeywordSpotter`, model `sherpa-onnx-kws-zipformer-zh-en-3M-2025-12-20` int8 (`rawfile/kws/`), pure local inference, audio is not uploaded.
- Wake word: settings page "Voice Wake" switch + wake word editing; default `jarvis同学`; supports Chinese (`kws_pinyin.json` Chinese characters→ppinyin) and English words (`kws/en.phone` pronunciation dictionary).
- Trigger: in standby it reuses the 16k/mono PCM frames persistently captured by `AsrService`, feeding `KwsWorker`; on a hit it enters listening and starts conversation automatically; paused during playback and recognition to avoid self-triggering; wake hit threshold `0.25`.
- Enabled by default; can be turned off on the settings page and the wake word customized.

#### Voiceprint Recognition (local)

- Model: CampsPlus voiceprint model (`rawfile/campplus_zh_en.onnx`), locally extracts embeddings in `VoiceprintWorker`.
- Gating: `VoiceprintGate` maintains a user voiceprint template (4-segment distance template, threshold 0.60) to avoid false triggers from bystanders / meeting sounds; after wake, or for recognition results, it still passes through voiceprint gating.
- Provides a "Voiceprint Test" page (near-field/mid-field/far-field); enabled by default, can be turned off in Voice settings.

#### Speech Recognition (ASR)

- **Local mode**: HarmonyOS Core Speech Kit local recognition, kept as fallback.
- **Cloud mode** (Settings → Voice → Speech Recognition):
  - Doubao streaming 2.0: `bigmodel_async` (recommended) / `bigmodel` / `bigmodel_nostream`;
  - Qwen: `qwen-audio-3.1-asr-flash-streaming`;
  - WebSocket streaming PCM chunking (Doubao 200ms, Qwen 100ms), partial / final callbacks;
  - Supports hot words; API Key stored locally only; cloud failure/offline automatically falls back to local with a prompt;
  - Continuous mode supports long text and silence auto-send.
- Local recognition and cloud recognition share `AsrService`'s persistent capture (16k mono S16LE); capture stays persistent (`keepAlive`), switching microphones/rebuilding capture does not lose state, and a 3-second no-frame watchdog auto-recovers, fixing the issue where voice stopped working after one sentence in the car.

#### Playback (TTS) and Interaction

- `TtsService` announces replies via system speech synthesis, using the `VOICE_ASSISTANT` audio stream (car/media volume may affect it; ensure that stream's volume is non-zero).
- Voice mode supports interrupting/stopping playback; the small window and desktop card have three buttons (play/pause speaking, return to full duplex, switch voice/text).
- Audio routing: `AsrService` selects the input source by `micMode` (auto/phone/bluetooth/smart); car Bluetooth/HiCar is output-only, and input prioritizes the phone's built-in microphone + AEC; only real Bluetooth headsets use SCO/HFP.
- Voice entries: chat page voice button, Voice page, desktop card, VoiceFormAbility, optional picture-in-picture small window (`PiPManager` / `PiPFace`).

### 3.2 Watch Module (independent module)

Corresponding code modules: `services/WatchBridge.ets` + the `WatchSink` callback in `VoicePipeline.ets` + Wear Engine configuration in `module.json5`.

- **Positioning**: the phone side acts as the Wear Engine P2P server, paired with the independent watch App (`com.ronnie.jarviswatch`); the watch does not directly access the computer/server, and all tasks are forwarded by the phone.
- **Communication**: sends/receives JSON messages via Wear Engine `P2pClient` (single message limit about 4KB), with fields including protocol version `v`, `type`, `device`, `bundle`, `seq`, `ts`, etc.
- **Message types**:
  - Phone → watch: `status` (status change), `asrPartial` / `asrFinal` (interim/final text), `reply` / `replyDone` (reply and completion), `error`, `agents` (available Agent list and current Agent).
  - Watch → phone: audio stream (PCM chunks, sent to phone ASR), control commands (start/stop, switch Agent, select topic, etc.).
- **Voice pipeline**: watch audio → phone ASR → phone local/remote Agent → phone TTS; status, recognized text, and replies are pushed back to the watch in real time.
- **Agent and topics**: the watch can view the available Agent list on the phone and switch the current Agent; the phone's current session title/Agent is pushed with status.
- **Configuration**:
  - `metadata.client_id` in `src/entry/src/main/module.json5`: the Client ID from AGC "Project Settings → General → App" (placeholder `REPLACE_WITH_YOUR_AGC_CLIENT_ID` in the repository);
  - `WATCH_APP_ID` in `src/entry/src/main/ets/services/WatchBridge.ets`: the watch app's App ID in AGC (placeholder `REPLACE_WITH_YOUR_WATCH_APP_ID` in the repository); `WATCH_BUNDLE` is the watch package name (default `com.ronnie.jarviswatch`);
  - For local builds, create `wear.local.json` in the root directory (gitignored): `{ "clientId": "<AGC Client ID>", "watchAppId": "<Watch App ID>" }`; `./build.sh` automatically injects it temporarily and restores it; you can also directly replace the two placeholders as prompted;
  - When using open source / redistributing, use the app information you created in AGC, ensure the phone and watch apps come from the same AGC project, and the app-identifier in the signing profile matches (see Wear Engine P2P pairing requirements for details).

---

## Appendix: Module and Category Mapping

| Directory/File | Category | Role |
|---|---|---|
| `src/agentcore/` | Basic | Local Agent core, Provider/Agent configuration, tools and skills, Node bridge |
| `src/entry/.../pages/Chat.ets` | Basic + Extended | Chat UI, local/remote Hub session interaction |
| `src/entry/.../services/HubClient.ets` | Extended | Remote Hub HTTP/SSE/terminal client (independent module) |
| `src/entry/.../pages/Terminal.ets` | Basic + Extended | Session terminal TUI (depends on Hub terminal protocol) |
| `src/sysbridge/`, `sysbridge-common/` | Basic | System capability bridge, accessibility/device capabilities |
| `src/entry/.../services/VoicePipeline.ets` and other voice files | Advanced · Voice | Wake, voiceprint, ASR, TTS, state machine and routing |
| `src/entry/.../services/WatchBridge.ets` | Advanced · Watch | Wear Engine P2P phone-side bridge |
| `assets/ssh2.bundle.v2.js` + `ssh_exec` tool | Extended | SSH remote execution dependency of the local Agent |
