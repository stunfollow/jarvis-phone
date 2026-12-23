# jarvis-phone

JARVIS mobile version: a native HarmonyOS (ArkTS / ArkUI) personal assistant App that supports connecting to a remote Hub and running a local Agent inside the App (embedded Node runtime).

Related repositories: [jarvis-backend](https://github.com/stunfollow/jarvis-backend) (desktop / server-side Hub gateway and remote lan-agent) · [jarvis-watch](https://github.com/stunfollow/jarvis-watch) (watch App) · [Jarvis-mac](https://github.com/stunfollow/Jarvis-mac) (macOS desktop version)

- bundleName: `com.ronnie.jarvisphone`
- Current version: **2.10.5**
- Form: HarmonyOS 7 / API 26 native application, portrait mobile

## Feature Overview

- **Chat / Terminal dual mode**: The chat UI and terminal TUI share the same session; supports both local Agent and remote Hub (SSE streaming output).
- **Local Agent (agentcore HAR)**: Embedded Node runtime and OpenAI-compatible model interface, supporting multiple Providers, multiple Agents, tool calls, skill packs, context compaction, and automatic retry on failure; all configuration and sessions are stored in the app sandbox.
- **Voice capabilities**: Local offline voice wake (sherpa-onnx KWS), voiceprint gating, cloud streaming ASR (Doubao / Qwen, with automatic fallback to local on failure), TTS playback, and car / headset audio routing handling.
- **System capability bridge (sysbridge)**: Provides system capabilities such as screen, apps, and files through a local restricted service, authorized individually by feature switch; the model never touches underlying credentials.
- **Desktop card / voice card / small window**: Supports a desktop card showing the current Agent and a voice entry.

For detailed feature categories and module descriptions, see [docs/FEATURES.md](docs/FEATURES.md):
- **Basic features**: Chat, tools, system capabilities, terminal, etc. usable with just the phone's local Agent
- **Extended features**: Connecting to an Agent on a computer / server (Hub module) and local Agent remote tools
- **Advanced features**: Voice section (wake, voiceprint, ASR, TTS, in-car audio routing) and watch section

## Prerequisites

Prepare according to your scope of use; basic features only need the first two items:

| Item | Required | How to obtain / where to put |
|---|---|---|
| HarmonyOS build environment | Required for building the App | Install DevEco Studio (with API 26 SDK) or HarmonyOS command-line tools; default path `~/command-line-tools`, can be specified with `CLI_TOOLS` |
| Signing | Required for installing on real device/emulator | Open `src/` in DevEco Studio to complete automatic signing, then run `node tools/signing.mjs extract` to generate `signing.local.json` (do not commit) |
| Model Provider | Required for local Agent chat | Choose one: ① Cloud OpenAI-compatible service (e.g. DeepSeek; apply for an API Key in the provider console and set Base URL to `https://api.deepseek.com`); ② Local / LAN model service (oMLX, Ollama, LM Studio, vLLM, etc.; set Base URL to the service address such as `http://127.0.0.1:8008`) |
| Model name | Required for local Agent chat | Fill in the model ID actually returned by the Provider; for local services you can check with `curl http://<host>:<port>/v1/models`; the name must match exactly |
| Wake word / voiceprint model | Built in | The repository's `src/entry/src/main/resources/rawfile/` already includes KWS and voiceprint models; no extra download needed |
| Cloud ASR Key | Optional | If not configured, system local recognition is used; to use Doubao/Qwen, apply for a Key on the corresponding cloud vendor console and fill it in under "Settings → Voice → Speech Recognition" in the App |
| Remote Hub gateway | Optional (extended features) | This repository contains only the phone client; for the computer / server-side Hub gateway see [jarvis-backend](https://github.com/stunfollow/jarvis-backend). After starting it with the corresponding deployment method (local Hub or remote lan-agent), enter the Hub address and Token in App settings |
| Watch AGC info | Needed only for watch features | Create your own app in AppGallery Connect, create `wear.local.json` in the root directory (gitignored) and fill in `clientId`, `watchAppId`; `./build.sh` will automatically inject them temporarily into `module.json5` and `WatchBridge.ets`; you can also replace the placeholders manually (see [docs/FEATURES.md](docs/FEATURES.md)) |
| Optional external tool configuration | Optional | Feishu, search, Vault, SSH and other configs go in files such as `.feishu.json`, `.search.json`, `.config/vault.json`, `.config/ssh.json` in the app sandbox workspace; see [docs/FEATURES.md](docs/FEATURES.md#configuration-quick-reference) for examples |

On first run, the local Agent automatically creates the working directory and `config.json` in the app sandbox; follow the prompts to add a Provider and model on the App settings page to start chatting. All Keys are stored only locally on the phone and never exist in the repository.

## Directory Structure

```
src/
  entry/          Main HAP module (pages, voice, services, resources)
  agentcore/      Reusable local Agent core HAR (Node runtime + Hub protocol + tools/skills)
  sysbridge/      System capability bridge main module HAR
  sysbridge-common/ System capability bridge shared config and client
  AppScope/       App global config (package name, version, icon)
assets/           Icon generation scripts, bundled ssh2
docs/             Technical docs (AgentCore integration, system bridge, phone control, architecture evaluation)
tools/signing.mjs Local signing injection/restoration script
tools/wear.mjs    Watch AGC identifier injection/restoration script
build.sh          Command-line build script
```

## Build

Requirements:

- DevEco Studio or HarmonyOS command-line tools (including API 26 SDK, hvigor, Node, hdc)
- Default paths: `~/command-line-tools`, `/Applications/DevEco-Studio.app`; can be overridden via `CLI_TOOLS`, `JAVA_HOME` environment variables

Signing configuration (**do not commit to the repository**):

1. Open `src/` in DevEco Studio, configure your own automatic signing or debug signing, and Sync.
2. Run `node tools/signing.mjs extract`; the signing materials will be extracted to `signing.local.json` in the root directory (already in `.gitignore`).
3. After that, `./build.sh` will temporarily inject the signing and automatically restore `src/build-profile.json5` when the build finishes.

Build and install:

```bash
./build.sh                 # build debug HAP
HARMONY_SERIAL=<device serial> ./build.sh install   # build and install (confirm the device with hdc list targets first)
```

Output: `src/entry/build/default/outputs/default/entry-default-signed.hap`

> The package name `com.ronnie.jarvisphone` is retained so existing installations can be upgraded in place; if distributing yourself or renaming, also update `src/AppScope/app.json5`, `module.json5`, `shortcuts_config.json` and the bundleName constants in the code.

Watch AGC configuration (optional, **do not commit**):

Create `wear.local.json` in the root directory:

```json
{ "clientId": "<AGC Client ID>", "watchAppId": "<Watch App ID>" }
```

`./build.sh` temporarily injects `client_id` in `module.json5` and `WATCH_APP_ID` in `WatchBridge.ets`, and automatically restores them to placeholders when the build finishes; if not configured, the App's other features are unaffected.

## Local Agent Configuration

After first launch, the local Agent creates the working directory and configuration in the app sandbox; the model Provider is filled in on the App's Provider settings page:

- Any OpenAI-compatible interface: Base URL (service root address, e.g. `https://api.deepseek.com` or `http://<host>:8008`; the program requests `<Base>/v1/chat/completions`) + API Key + model name
- Fill in the model name with the actual ID returned by the service's `/v1/models`; the API Key for local model services can be left empty or filled with the placeholder value required by the service
- Environment variables can provide initial values for the factory default configuration: `QWEN_BASE`, `QWEN_KEY`, `QWEN_MODEL`, `DEEPSEEK_KEY`
- API Keys are stored only in local app data; `/agent/*` local endpoints use a randomly generated token created on each launch for authentication (stored in sandbox `.agent-token`), and the token is never written to logs or pages

## Permissions and Privacy

All permissions the App requests are used for local features: network, microphone, Bluetooth, location (assists Bluetooth / audio routing), background keep-alive, screen capture, writing to the download directory, etc. Voice wake and voiceprint inference are performed entirely on-device; cloud ASR sends audio to the selected vendor only after you enable and configure it.

> To be compatible with self-hosted Hub and local model services in LAN / personal mesh networks, `network_config.json` allows plaintext HTTP. Use only on trusted networks; for public deployments use HTTPS / a reverse proxy.

## License

This project is open source under the MIT License, see [LICENSE](LICENSE). For third-party components and model licenses, see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
