# DeepSeek Harness Research and Porting Evaluation

> Status: Research draft, not implemented.  
> Date: 2026-12-11  
> Subject: `deepseek-ai/deepseek-harness` (repository `master`, root package version `0.3.0-alpha.1`; npm latest `0.2.2-rc.5`)  
> Conclusion first: **The whole thing cannot be moved into jarvis-phone; but its architecture can be split into 6–8 patterns and ported to bootstrap.js in batches. Prioritize porting "tool registry, loop guard, result spill, compaction strategy" — these correspond exactly to the pitfalls we have already hit.**

---

## 1. What DeepSeek Harness Is

DeepSeek's official open-source Agent harness (MIT), whose design principle is **everything is a plugin**, built on the Cordis plugin framework.

It is not "an agent loop" but a tree of replaceable plugins:

- **Profile / Bundle**: launch combinations such as `web`, `headless`, `sdk`, `sdk-minimal`, `acp`; the model, tools, session, sandbox, storage, Agent loop, and UI are all plugins.
- **Agent Loop**: turn/step state machine: model request → tool batch → request again; supports parallel tools, cancellation, retry, and resume.
- **Session Log**: append-only event log; `turn/*`, `step/*`, `assistant/message`, `tool/*` are all persistent events; "what the model can see must be reconstructable from the log".
- **Tool Registry**: `defineTool` declares parameters/output/timeout/parallel safety; the registry supports allow/deny/ask policy, per-Agent tool restrictions, and pre/post execution hooks.
- **Compaction**: automatically compacts under token pressure; first prunes oversized tool results, then summarizes old history; supports `/compact`, context overflow retry, and per-model policy override.
- **Guard**: repeated tool call reminders (3/5/8 times), tool timeout policy, preventing the model from spinning in place.
- **Spill**: oversized tool results are not stuffed directly into context, but stored in files, returning a head/tail preview + path so the model can read them when needed.
- **Subagent / Workflow**: sub-Agent delegation, scripted fan-out, background jobs, scheduled jobs.
- **PTC**: Programmatic Tool Calling; the model writes TypeScript programs to orchestrate tools.
- **CUA / Browser Use**: Computer Use abstraction: observe apps/windows, read accessibility trees, screenshot, click, type; per-app authorization; action tiers (background invoke → foreground activate → system mouse/keyboard).
- **Sandbox**: Linux bwrap/Landlock, macOS Seatbelt, Windows restricted token; read-only / workspace-write / danger-full-access.

It is powerful, but also heavy: the CLI package itself is 6.2MB with 91 direct dependencies, requires Node `^24.22.3 || >=26.13.1`, and also brings native addons, subprocess, PTY, LSP, shell, and Electron/Web UI. **This is a desktop/server-level harness, not an embedded runtime inside a phone App.**

---

## 2. Can the Whole Thing Be Moved into jarvis-phone

**No — at least not worth it.**

Reasons:

| Constraint | Description |
|---|---|
| Size | CLI package 6.2MB + 91 direct dependencies; full node_modules is far larger. rawfile size and startup time would noticeably worsen |
| Runtime | Our Node is embedded in the App, `--jitless`, single process; DSH depends on ESM/Cordis, dynamic import, worker, and native addons |
| System capabilities | DSH's shell / subprocess / PTY / LSP / sandbox backends have no counterpart in the HarmonyOS sandbox |
| UI | DSH's Web/Electron/TUI are unusable to us; we are ArkTS |
| Launch model | DSH requires a writable Harness home, package resolution, and profile/bundle assembly; we only have rawfile + workspace |
| Stability | DSH itself is a developer preview and explicitly subject to breaking changes; unsuitable as a core phone-side dependency |

**Feasible alternatives**:

1. **Run DSH on a PC / DGX**, using its SDK / ACP / JSON-RPC as a "remote heavy-work Agent"; the phone fan only handles local tools and light tasks. Suitable for complex research, long tasks, and browser automation, but depends on the network.
2. **Port only the patterns**, not the code. Upgrade bootstrap.js from "one loop + one switch" to a small harness of "registry + policy + event log + guard + compaction/spill".

Option 2 is recommended; option 1 as an optional add-on.

---

## 3. Patterns Worth Porting (by Priority)

### P0: Fix Pitfalls Already Hit First

| DSH pattern | Our current state | Porting action |
|---|---|---|
| **Tool Registry + `defineTool`** | `TOOLS` is a hard-coded array, `execTool` is one big switch; no timeout, risk level, or parallel flag | Turn each tool into a definition object: `name/description/parameters/execute/timeoutMs/risk/parallelSafe`; registry uniformly validates parameters, executes, and records; allow/deny per Agent |
| **Repeat-tool-reminder** | Only `MAX_STEPS = 12`, stops directly when exceeded; the model repeats paging/calls | Compute a canonical hash for `tool + args`; on the 3rd/5th/8th occurrence inject a reminder to "try another approach or wrap up"; reset on a new user message; keep the hard limit as fallback (can raise to 20–30) |
| **Timeout-policy** | Tools rely on external timeouts; a hang occupies the whole turn | Each tool declares a timeout; on timeout return a clear error to the model without stalling the session |
| **Tool-result pruner** | Over 4000 characters directly `truncateMiddle`, so large Feishu JSON is truncated into broken JSON | Over the threshold keep head 4096 + tail 1024, mark the middle as "trimmed"; the full original stays in the session log |
| **Spill** | None; large results can only be truncated or compacted | Write oversized results to `sessions/<id>/spill/<tool>-<ts>.txt`, return head/tail preview + path + "use read_file to read the full text"; full content is auditable |
| **Compaction strategy** | `BUDGET_TOKENS=8000`, `KEEP_RECENT=16`, quite coarse | Compute the threshold from the provider's `contextWindow`: `min(W×0.8, W−O−65536)`; retain the latest 16%; summarize with the current model; retry once on context overflow; override per model |

With these done, "max steps exceeded", "large Feishu JSON truncation", and "context compaction too early/too late" will all improve together.

### P1: Make the Agent Skeleton Solid

| DSH pattern | Value | Porting action |
|---|---|---|
| **Session event log** | Currently `msg` + `summary`'s `dropBefore` is index-based, so resume/compaction easily becomes misaligned | Add `turn/start`, `step/start`, `tool/call`, `tool/result`, `step/end`, `turn/end`; derive messages from events; write a checkpoint before each tool side effect |
| **Tool policy allow/deny/ask** | Currently only path checks in code | Tag tools with `risk: read/write/dangerous`; `dangerous` requires user confirmation; restrict tool sets per Agent; audit every call |
| **CUA observation/action abstraction** | Phone control still has no unified abstraction | Define a `phone` capability: `observe` (UI dump/screenshot), `invoke` (default action by node), `click/type/key/scroll`; per-app authorization; action tiers; screenshot coordinate mapping |
| **Skill catalog + loader** | Already have `list_skills` / `use_skill`, the direction is right | Align with DSH: system prompt only contains the catalog, full instructions loaded on demand; skills carry applicability conditions/triggers/version |
| **Provider/model seam** | Provider configuration and postChat are currently coupled | Collect provider, model, effort, contextWindow, and compaction strategy into one adapter interface; changing models does not affect the loop |

### P2: If There Is Spare Capacity

| DSH pattern | Value | Risk |
|---|---|---|
| **Subagent** | Parallel subtasks, isolated context, return summary | token/CPU doubles; phone must limit concurrency |
| **Jobs** | Long tasks run in background with completion notification | HarmonyOS background restrictions; Node process may be frozen |
| **Schedule** | Scheduled tasks/reminders | Also subject to background limits; can only do "catch up on next open" |
| **PTC / `run_code`** | Model writes code to orchestrate multi-step tools, saves tokens, expressive | High security risk; requires tool policy and sandbox first; not recommended now |
| **MCP client** | Connect to external tool ecosystem | stdio requires subprocess; HTTP MCP is feasible but the ecosystem on phone is limited |

---

## 4. Target Architecture (Lightweight Version)

No Cordis, no plugin tree needed. A `~300–600` line lightweight layer is enough:

```
HTTP /agent/... 
  -> AgentLoop (turn/step)
     -> ToolRegistry
        -> validate(args)
        -> policy(agent, tool, risk)
        -> timeout
        -> execute
        -> spill/prune
        -> audit
     -> LLM adapter (provider/model/effort/contextWindow)
     -> Guard (repeat / timeout / budget)
     -> Compaction (threshold / retain / summary / overflow retry)
     -> SessionLog (append-only events, replayable)
     -> Capabilities
        -> fs / script / web / feishu / phone
```

Mapped to existing code:

- `TOOLS` + `execTool` → `ToolRegistry`
- `runAgent`'s `for (turn...)` → `AgentLoop` (keep, but split out step events)
- `maybeCompact` → `Compaction`
- `appendEvent/loadSession` → `SessionLog` (add event types, keep compatible with old JSONL)
- `postChat` → `LLM adapter`
- provider/agent in `config.json` → `Profile` (different Agents have different tool sets)

---

## 5. Suggested Implementation Order

**Batch 1 (minimal changes, immediate effect)**

1. Objectify tool definitions + timeout + `risk`
2. Repeated call reminder (3/5/8)
3. Tool result pruner + spill to file
4. Compaction threshold computed from `contextWindow`, retain the latest 16%

**Batch 2 (structural upgrade)**

5. Complete session events + replay + `/trajectory`
6. Tool policy allow/deny/ask + audit
7. `phone` capability (connect to StarPivot, see `docs/PHONE-CONTROL.md`)

**Batch 3 (optional)**

8. Lightweight subagent (single layer, max 2 concurrent, returns summary)
9. Jobs / Schedule (accept the "catch up on open" limitation)
10. PTC (only after tool policy and sandbox mature)

---

## 6. Things Not Recommended to Port

- The Cordis plugin framework itself: good concept, but over-engineering for a 1900-line bootstrap.
- Electron / Web UI / TUI: we are ArkTS.
- shell / subprocess / PTY / LSP / sandbox backends: no counterpart in the HarmonyOS sandbox; use StarPivot when needed.
- native addons: no compile/load capability in the App.
- The full DSH package: size, startup, dependencies, and stability are all unsuitable.
- PTC for now: the model writing code to execute has more risk than benefit.

---

## 7. Risks

- **DSH is a developer preview**: APIs and session formats will change; borrow only patterns, do not track versions.
- **Compaction is not lossless**: summaries lose detail; important facts must be written to MEMORY.md / files, not rely on summaries alone.
- **Spill files take up space**: need a cleanup policy (by session, by days, by size).
- **Guard is only a reminder**: repeated-call reminders cannot guarantee the model corrects itself; hard limits and user interruption remain the fallback.
- **Subagents / PTC amplify tokens and misoperations**: do not enable before the policy layer exists.
- **Phone CPU/memory is limited**: parallel tools default to 1; only read-only tools explicitly marked `parallelSafe` run in parallel.

---

## 8. One-Sentence Conclusion

**DeepSeek Harness cannot be moved into the phone wholesale, but it is a very good "architectural reference implementation".**  
We don't need its framework; we need its four habits:

1. Tools are registry entries with policy and timeout, not a switch.
2. What the model can see must be reconstructable from the log.
3. Large results spill to files first, then decide whether to prune or summarize.
4. The loop relies on guards and budget management, not a hard-coded `MAX_STEPS`.

---

## References

- [DeepSeek Harness GitHub](https://github.com/deepseek-ai/deepseek-harness)
- [DeepSeek Harness Documentation](https://deepseek-harness.github.io/deepseek-harness/)
- [Architecture](https://github.com/deepseek-ai/deepseek-harness/blob/master/docs/architecture.md)
- [Agent Loop](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/core/agent-loop/README.md)
- [Tools](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/core/tools/README.md)
- [Compaction](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/compaction/README.md)
- [Guard](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/guard/README.md)
- [Spill](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/spill/README.md)
- [Subagent](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/subagent/README.md)
- [Superagent prototype](https://github.com/deepseek-ai/dsh-superagent-prototype)
