# fan Phone Control: StarPivot / Shizuku Approach Discussion

> Status: Discussion draft, not implemented.  
> Date: 2026-12-11  
> Goal: Give local fan the ability to "see the screen, tap, type, launch Apps" without breaking the existing Agent architecture and security boundaries.

---

## 1. What StarPivot Is

In one sentence: **Shizuku for HarmonyOS**. It uses the local `hdcd` loopback channel under developer mode to obtain `uid=2000(shell)`, then wraps it as a local HTTP interface.

- Address: `http://127.0.0.1:18790/v1/*`
- Auth: `X-StarPivot-Token`, 24 hex digits, single token, no scope
- Capabilities:
  - Screenshot (JPEG base64)
  - Tap / swipe / key / text input
  - UI tree exported by `uitest dumpLayout`
  - Process, file, app start/stop / uninstall
  - Arbitrary shell (disabled by default, high-risk switch)
- Activation: developer mode + USB debugging; the App connects directly to `hdcd` (RSA-3072 handshake), or run `pc-broker` on a computer
- Background: independent worker process (`entry_test`, `process: ":worker"`) + launched via `aa test` + `appRecovery` + 15-second watchdog; still stops after reboot or manual clear
- Boundary: not root; cannot read `/data/app` or modify system partitions; cannot remotely unlock the lock screen

Its key design is not "getting a shell", but **narrowing the shell into a set of callable actions**.

---

## 2. Shizuku's Pattern

On Android, Shizuku uses `adb`/root to start an `app_process` running as the shell identity, then exposes system APIs to ordinary Apps via **binder**; Apps apply for permissions one by one and can call only after user authorization.

Comparison with StarPivot:

| | Shizuku (Android) | StarPivot (HarmonyOS) |
|---|---|---|
| Permission source | adb/root launches a shell process | Developer mode + local hdcd handshake |
| Capability distribution | binder + per-app authorization | HTTP + single token |
| Capability focus | System APIs (package management, Activity, etc.) | UI automation + shell |
| Keep-alive | Independent service process | Test framework worker process |
| After reboot | Usually needs reactivation | Needs reactivation |

Commonality: **user actively enables the debug channel → privileged process → narrow interface → ordinary App calls**. This structure can be borrowed directly.

---

## 3. Points Most Useful for fan

1. **Do not expose `/v1/shell` to the model**
   Give fan narrow tools such as `phone_ui`, `phone_tap`, `phone_swipe`, `phone_text`, `phone_key`, `phone_app_start`; shell stays only in the manual terminal.

2. **UI dump first, screenshot as fallback**
   `uitest dumpLayout` returns a node tree with `text/type/bounds/clickable`, compressed into dozens of nodes for the model, which saves tokens compared with screenshots and gives accurate coordinates. Whether current `Qwen4` / `deepseek-flash` support vision must be confirmed on the provider side; if not, use the UI tree only.

3. **Tap by node ID, do not let the model report coordinates**
   `phone_ui` returns a node list (`id/text/type/bounds/clickable`), `phone_tap` accepts a node id, and the tool layer converts cached bounds into physical pixels. This greatly reduces mis-taps.

4. **Serial queue**
   Inside StarPivot all requests are serial because hdcd has only one session. fan should also be serial; do not fire concurrently; one action → re-dump → decide the next step.

5. **Token does not enter the model context**
   Port and token go in local settings or environment variables and are held by the tool layer; redacted in logs, SSE, and facts. The model only sees "phone action succeeded/failed", never the token.

6. **Permission tiers + app allowlist + audit**
   Default read-only (dump/screenshot/app list); tap and input require explicit user enablement; payment, banking, uninstall, sending messages, and deletion must require second confirmation; every action writes an audit log. StarPivot's `/v1/shell` high-risk switch follows this idea.

7. **Health check and capability discovery**
   First check `/v1/ping` to see whether `broker` is true, then `/v1/capabilities`; if unreachable, prompt the user to open StarPivot and activate it, don't guess.

8. **Process isolation keep-alive**
   StarPivot puts the gateway in an independent worker process, so the gateway stays alive even when the main UI is swiped away. This idea also applies to fan: if fan's Node keeps running in jarvis's main process, then when operating other Apps jarvis goes to the background and Node may be frozen. **This is the biggest engineering difficulty of "letting fan control the phone", not an interface issue.**

---

## 4. How fan Connects Specifically (Design)

Add a `phone` tool module on the Node side, with configuration:

```
base: http://127.0.0.1:18790
token: copied by the user on StarPivot's "Interfaces" page
```

First make a minimal viable tool set:

- `phone_status` → ping/capabilities
- `phone_ui` → dumpLayout, compressed into a node list
- `phone_tap` / `phone_swipe` / `phone_key` / `phone_text`
- `phone_apps` → app list/launch
- `phone_screen` → screenshot, only when a vision model is needed or the UI tree cannot obtain content

Give the Agent a separate prompt:

> Observe first, then act; only one step at a time; re-dump to verify after each action; do not guess coordinates; if the target cannot be found, fall back or ask the owner; must stop and confirm when sending, paying, deleting, or uninstalling.

Task mode gets its own step budget (20–30 steps), not mixed with the Feishu task's 12 steps.

**Priority**: if it can be solved with the Feishu API, system Intent, or deep link, do not use UI automation. UI automation is only for Apps without APIs; it is slow, fragile, and high-risk.

---

## 5. What Can / Cannot Be Done

**Can**: open Apps, read the screen, tap, swipe, type, back/home, launch apps, read the current UI structure.

**Cannot**:

- Bypass login or verification codes
- Operate bank/payment security windows
- Read other Apps' private data
- Unlock the lock screen (unless the PIN is stored in StarPivot, not recommended)
- Auto-recover after reboot
- Guarantee not being killed by the system in the background

---

## 6. Risks

- **Developer mode + USB debugging is a whole-device security downgrade.** StarPivot's token only protects its own gateway and does not change `hdcd`'s permission surface. The local loopback handshake has no user confirmation, meaning that after debugging is enabled, theoretically other local Apps can also take a similar path; whether this is true on all models needs real testing. Do not leave debugging enabled long-term on your primary phone.
- **Single token = all capabilities.** Getting the token means screenshot, tap, and read files. Must be isolated inside fan; do not pass it to the model or third-party pages.
- **CORS is `*`.** Web pages on the device can also call it if they obtain the token; fan does not need this, so do not put the token in a WebView.
- **System updates may break it.** This exploits the debug channel, not a stable platform API; StarPivot may become unavailable at any time after HarmonyOS tightens it.
- **Misoperation is costly.** Wrong messages, accidental payments, and accidental data deletion can all happen; an allowlist + second confirmation are necessary.
- **StarPivot's worker background is a test framework hack.** It works, but is fragile; do not treat it as a system-level persistent solution.

---

## 7. Other Routes and Why They Are Inferior to StarPivot

- **Accessibility**: docs say third parties can implement it, but HarmonyOS 5/6/7 actually disabled node queries and simulated operations, and settings has no third-party service entry; auto-clicker-style Apps are basically unusable on stock HarmonyOS.
- **TestKit UI Driver**: a test framework, suitable for development debugging, not production.
- **Intents Kit**: can only invoke declared intents, with narrow coverage; suitable for fixed actions like "open navigation / create calendar event / make a call", not arbitrary interfaces.
- **PC hdc + uitest**: usable for development debugging now, but not autonomous on the phone.
- **HID hardware injection**: can bypass accessibility, but requires external hardware, which is excessive.

---

## 8. Recommendations

Treat StarPivot as an **experimental add-on**, not jarvis's core architecture:

1. **Step 0**: install StarPivot on a backup phone, enable debugging, confirm `/v1/ping` returns `broker:true`; do not leave it enabled long-term on your primary phone.
2. **Step 1**: only implement read-only `phone_ui` + `phone_apps`, letting fan "understand the screen" without tapping.
3. **Step 2**: allowlist 3–5 Apps, enable tap/input, confirm each action, and record audits.
4. **Step 3**: if it proves valuable, then consider moving fan's Node to an independent worker process to solve "jarvis is frozen once it goes to the background"; this step depends on StarPivot's shell, is a hack, and is not recommended to do at the start.
5. **Never do**: expose shell to the model, store the lock screen PIN, operate payments/banking, leave USB debugging enabled long-term on the primary phone.

One-sentence summary: **StarPivot provides the "hands" and "eyes", Shizuku provides the "privileged proxy + per-app authorization" paradigm; what fan really lacks is not interfaces, but background survival, the observe-action loop, and security boundaries.**

---

## References

- [StarPivot GitHub](https://github.com/XiotenStellar67/StarPivot)
- [Shizuku Official Documentation](https://shizuku.rikka.app/guide/setup/)
- [Shizuku Principle Introduction](https://shizuku.rikka.app/introduction.html)
- [Huawei Developer Q&A: Accessibility capabilities no longer open to third parties](https://developer.huawei.com/consumer/cn/forum/topic/0208228069329996334)
- [Huawei Developer Q&A: Implementing auto-click on HarmonyOS](https://developer.huawei.com/consumer/cn/forum/topic/0204195833936622612)
- [HarmonyOS 7 accessibility extension has no enable entry](https://developer.huawei.com/consumer/cn/forum/topic/0207229634565939019)
