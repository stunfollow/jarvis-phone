# Jarvis System Permission Bridge (sysbridge)

> Status: Phase 1 launched (2.8.0). The original standalone Phone Bridge App was migrated into Jarvis and is no longer installed separately.
> Corresponding ticket: `I-20261213-dev.m5-009`

## Positioning

Jarvis itself holds system permissions (hdcd / uid=2000 shell), but **the Agent only calls narrow tools** and does not get shell directly.

24/7 persistence of a standalone Phone Bridge is not achievable on HarmonyOS 7; and since Jarvis is the only consumer, it was merged into Jarvis:

- One App, one signing
- The service runs in the main-process HAR (not a standalone UIAbility; real-world testing shows background UIAbility without a UI gets destroyed by the system)
- Stays alive with the App's foreground/PiP; wakes on demand when the App is frozen
- Capabilities are executed server-side by group switch, controlled from the settings page

## Modules

```text
src/sysbridge-common/   Shared HAR: config, capability keys, status, HTTP client
src/sysbridge/          Main process HAR: BridgeServer, LocalHdc, files/gallery/read screen/apps/process/logs
src/entry/              Settings System Tab, SystemBridgeManager, PhoneActions
src/agentcore/          bootstrap sys_* tools, DeviceBridge /sysbridge/wake
```

## Configuration

`<app filesDir>/sysbridge-config.json` (shared by entry and sysbridge, atomic write):

```json
{
  "enabled": true,
  "port": 30129,
  "token": "<32-byte hex, not printed>",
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

- `port` is randomly selected by the service at startup and written back
- `token` exists only in local configuration and Node environment variables; not written to prompts, not printed
- `hdcdPort=0` means automatic; can be specified manually for emulator testing

## HTTP Interface

Listens only on `127.0.0.1:<port>`; everything except `/v1/status` requires `X-SysBridge-Token`.

| Method | Path | Capability |
|---|---|---|
| GET | `/v1/status` | No token required; returns module/hdcd/port/capabilities |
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

## Agent Tools

`sys_status` / `sys_files` / `sys_photos` / `sys_screen` / `sys_apps` / `sys_process` / `sys_logs`

- Run `sys_status` first to see the module and enabled capabilities
- Disabled capabilities return `cap_disabled`
- When a tool call fails, Node requests DeviceBridge `/sysbridge/wake` to bring the service up and retries once
- Screen operations dump first to find the node, one action at a time; sensitive actions require confirmation first
- Logs may contain private information; do not write to memory, do not send externally

## Settings Page

`Settings → System`:

- Master switch
- Module/hdcd/port status; start/stop/restart/re-authorize hdcd
- Capability group switches; all on/off
- Scenarios: read-only / daily / download / operate / all on
- Recent call audit (time, path, HTTP status)
- Boundary explanation

## Verification Limitations

- On a real device, **Developer Options → Wireless Debugging** must be enabled; when hdcd only exposes a Unix socket (USB mode), the App cannot connect over TCP, and the status shows "hdcd not connected / all candidate ports unavailable".
- The emulator's hdcd is `/dev/unix/socket/hdcd`; the App cannot connect over TCP, so the emulator can only verify UI, settings, tool registration, and error codes
- Real data for files/gallery/read screen/apps/process/logs must be verified on a real device
- First use of hdcd on a real device pops up "Trust this device"; allow `JARVIS-SYSBRIDGE`

## Security Boundary

- Read-only public directories; no writing, no install/uninstall, no clearing data, no unlocking
- No arbitrary shell endpoint
- `LocalHdc` is used only inside the sysbridge HAR and is not exported to the Agent
- The service runs in the main process; process isolation has been abandoned, which is a tradeoff for stable availability on HarmonyOS
