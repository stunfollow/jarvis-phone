# DeepSeek Harness 研究与移植评估

> 状态：研究稿，未实施。  
> 日期：2026-12-11  
> 对象：`deepseek-ai/deepseek-harness`（仓库 `master`，根 package 版本 `0.3.0-alpha.1`；npm 最新 `0.2.2-rc.5`）  
> 结论先说：**整套搬不进 jarvis-phone；但它的架构可以拆成 6–8 个模式，分批移植到 bootstrap.js。优先搬“工具注册表、循环守卫、结果溢出、压缩策略”，这几项正好对着我们已经踩过的坑。**

---

## 1. DeepSeek Harness 是什么

DeepSeek 官方的开源 Agent harness（MIT），设计原则是 **everything is a plugin**，底层是 Cordis 插件框架。

它的组成不是“一个 agent 循环”，而是一棵可替换的插件树：

- **Profile / Bundle**：`web`、`headless`、`sdk`、`sdk-minimal`、`acp` 等启动组合；模型、工具、会话、沙箱、存储、Agent 循环、UI 都是插件。
- **Agent Loop**：turn/step 状态机，模型请求 → 工具批 → 再请求；支持并行工具、取消、重试、恢复。
- **Session Log**：追加式事件日志，`turn/*`、`step/*`、`assistant/message`、`tool/*` 都是持久事件；“模型能看到的，必须能从日志重建”。
- **Tool Registry**：`defineTool` 声明参数/输出/超时/并行安全；注册表支持 allow/deny/ask 策略、按 Agent 限制工具、pre/post 执行钩子。
- **Compaction**：按 token 压力自动压缩；先修剪超大工具结果，再摘要旧历史；支持 `/compact`、上下文溢出重试、按模型覆盖策略。
- **Guard**：重复工具调用提醒（3/5/8 次）、工具超时策略，防止模型原地打转。
- **Spill**：超大工具结果不直接塞进上下文，而是存文件，返回头尾预览 + 路径，模型需要时再读。
- **Subagent / Workflow**：子 Agent 委派、脚本化 fan-out、后台任务、定时任务。
- **PTC**：Programmatic Tool Calling，模型写 TypeScript 程序编排工具。
- **CUA / Browser Use**：Computer Use 抽象，观察应用/窗口、读无障碍树、截图、点击、输入；按应用授权；动作分级（后台 invoke → 前台 activate → 系统鼠标键盘）。
- **Sandbox**：Linux bwrap/Landlock、macOS Seatbelt、Windows restricted token；只读 / workspace-write / danger-full-access。

它很强，但也很重：CLI 包本身 6.2MB、91 个直接依赖，要求 Node `^24.22.3 || >=26.13.1`，还带 native addon、subprocess、PTY、LSP、shell、Electron/Web UI。**这是一个桌面/服务器级 harness，不是手机 App 内嵌 runtime。**

---

## 2. 能不能整套搬进 jarvis-phone

**不能，至少不值得。**

原因：

| 约束 | 说明 |
|---|---|
| 体积 | CLI 包 6.2MB + 91 个直接依赖，完整 node_modules 远大于此；rawfile 和启动时间都会明显变差 |
| 运行时 | 我们的 Node 是 App 内嵌、`--jitless`、单进程；DSH 依赖 ESM/Cordis、动态导入、worker、native addon |
| 系统能力 | DSH 的 shell / subprocess / PTY / LSP / sandbox 后端在鸿蒙沙箱里没有对应物 |
| UI | DSH 的 Web/Electron/TUI 用不上，我们是 ArkTS |
| 启动模型 | DSH 需要可写的 Harness home、包解析、profile/bundle 装配；我们只有 rawfile + workspace |
| 稳定性 | DSH 自己是 developer preview，明确会 breaking change；不适合作为手机端核心依赖 |

**可行的替代**：

1. **在 PC / DGX 上跑 DSH**，通过它的 SDK / ACP / JSON-RPC 当“远程重活 Agent”；手机 fan 只负责本地工具和轻任务。适合复杂研究、长任务、浏览器自动化，但依赖网络。
2. **只移植模式**，不移植代码。把 bootstrap.js 从“一个循环 + 一个 switch”升级成“注册表 + 策略 + 事件日志 + 守卫 + 压缩/溢出”的小型 harness。

推荐第 2 条；第 1 条作为可选外挂。

---

## 3. 值得移植的模式（按优先级）

### P0：先解决已经踩过的坑

| DSH 模式 | 我们现在的状态 | 移植动作 |
|---|---|---|
| **Tool Registry + `defineTool`** | `TOOLS` 是硬编码数组，`execTool` 是一个大 switch；没有超时、风险级别、并行标记 | 把每个工具改成定义对象：`name/description/parameters/execute/timeoutMs/risk/parallelSafe`；注册表统一校验参数、执行、记录；按 Agent 做 allow/deny |
| **Repeat-tool-reminder** | 只有 `MAX_STEPS = 12`，超了直接停；模型会重复翻页/重复调用 | 对 `tool + 参数` 做 canonical hash；第 3/5/8 次注入提醒“换个方法或收尾”；新用户消息清零；保留硬上限作兜底（可提到 20–30） |
| **Timeout-policy** | 工具靠外部超时，挂住就占着整轮 | 每个工具声明超时；超时返回明确错误给模型，不拖死会话 |
| **Tool-result pruner** | 超过 4000 字直接 `truncateMiddle`，飞书大 JSON 会被截断成坏 JSON | 超过阈值时保留 head 4096 + tail 1024，中间标记“已修剪”；完整原文留在 session log |
| **Spill** | 没有；大结果只能截断或压缩 | 超大结果写 `sessions/<id>/spill/<tool>-<ts>.txt`，返回头尾预览 + 路径 + “用 read_file 读全文”；完整内容可审计 |
| **Compaction 策略** | `BUDGET_TOKENS=8000`、`KEEP_RECENT=16`，比较粗 | 按 provider 的 `contextWindow` 算阈值：`min(W×0.8, W−O−65536)`；保留最近 16%；摘要用当前模型；上下文溢出重试一次；按模型覆盖 |

这几项做完，`超过最大步数`、`飞书大 JSON 截断`、`上下文压缩过早/过晚` 会一起改善。

### P1：把 Agent 骨架做稳

| DSH 模式 | 价值 | 移植动作 |
|---|---|---|
| **Session 事件日志** | 现在 `msg` + `summary` 的 `dropBefore` 是索引式，恢复/压缩容易错位 | 增加 `turn/start`、`step/start`、`tool/call`、`tool/result`、`step/end`、`turn/end`；消息从事件派生；每次工具副作用前落 checkpoint |
| **Tool policy allow/deny/ask** | 现在只有代码里的路径检查 | 给工具标 `risk: read/write/dangerous`；`dangerous` 需要用户确认；按 Agent 限制工具集；审计每次调用 |
| **CUA 的观察/动作抽象** | 手机控制还没有统一抽象 | 定义 `phone` capability：`observe`（UI dump/截图）、`invoke`（按节点默认动作）、`click/type/key/scroll`；按应用授权；动作分级；截图坐标映射 |
| **Skill catalog + loader** | 已有 `list_skills` / `use_skill`，方向是对的 | 对齐 DSH：系统提示只放目录，完整说明按需加载；技能带适用条件/触发词/版本 |
| **Provider/model seam** | 现在 provider 配置和 postChat 耦合 | 把 provider、model、effort、contextWindow、compaction 策略收进一个 adapter 接口；换模型不影响循环 |

### P2：有余力再做

| DSH 模式 | 价值 | 风险 |
|---|---|---|
| **Subagent** | 子任务并行、隔离上下文、返回摘要 | token/CPU 翻倍；手机端要限制并发数 |
| **Jobs** | 长任务后台跑，完成通知 | 鸿蒙后台限制；Node 进程可能被冻结 |
| **Schedule** | 定时任务/提醒 | 同样受后台限制；只能做“下次打开时补跑” |
| **PTC / `run_code`** | 模型写代码编排多步工具，省 token、表达力强 | 安全风险高；必须先有工具策略和沙箱；不建议现在做 |
| **MCP client** | 接外部工具生态 | stdio 需要子进程；HTTP MCP 可行但生态在手机端有限 |

---

## 4. 目标架构（轻量版）

不需要 Cordis，不需要插件树。用一个 `~300–600` 行的轻量层就够：

```
HTTP /agent/... 
  -> AgentLoop（turn/step）
     -> ToolRegistry
        -> validate(args)
        -> policy(agent, tool, risk)
        -> timeout
        -> execute
        -> spill/prune
        -> audit
     -> LLM adapter（provider/model/effort/contextWindow）
     -> Guard（repeat / timeout / budget）
     -> Compaction（threshold / retain / summary / overflow retry）
     -> SessionLog（append-only events，可 replay）
     -> Capabilities
        -> fs / script / web / feishu / phone
```

对应到现有代码：

- `TOOLS` + `execTool` → `ToolRegistry`
- `runAgent` 的 `for (turn...)` → `AgentLoop`（保留，但拆出 step 事件）
- `maybeCompact` → `Compaction`
- `appendEvent/loadSession` → `SessionLog`（补事件类型，保留兼容旧 JSONL）
- `postChat` → `LLM adapter`
- `config.json` 的 provider/agent → `Profile`（不同 Agent 不同工具集）

---

## 5. 实施顺序建议

**第 1 批（最小改动，立刻见效）**

1. 工具定义对象化 + 超时 + `risk`
2. 重复调用提醒（3/5/8）
3. 工具结果 pruner + spill 到文件
4. 压缩阈值按 `contextWindow` 计算，保留最近 16%

**第 2 批（结构升级）**

5. Session 事件补全 + replay + `/trajectory`
6. 工具策略 allow/deny/ask + 审计
7. `phone` capability（对接 StarPivot，见 `docs/PHONE-CONTROL.md`）

**第 3 批（可选）**

8. 轻量 subagent（单层、最多 2 个并发、返回摘要）
9. Jobs / Schedule（接受“打开时补跑”的限制）
10. PTC（只在工具策略和沙箱成熟后）

---

## 6. 不建议搬的东西

- Cordis 插件框架本身：概念好，但对 1900 行的 bootstrap 是过度设计。
- Electron / Web UI / TUI：我们是 ArkTS。
- shell / subprocess / PTY / LSP / sandbox 后端：鸿蒙沙箱没有对应物；需要时走 StarPivot。
- native addon：App 内没有编译/加载条件。
- 完整 DSH 包：体积、启动、依赖、稳定性都不合适。
- PTC 先不做：模型写代码执行，风险高于收益。

---

## 7. 风险

- **DSH 是 developer preview**：API 和会话格式会变；只借模式，不跟版本。
- **压缩不是无损**：摘要会丢细节；重要事实要落 MEMORY.md / 文件，不要只靠摘要。
- **Spill 文件会占空间**：要加清理策略（按会话、按天数、按大小）。
- **Guard 只是提醒**：重复调用提醒不能保证模型改正；硬上限和用户中断仍是兜底。
- **子 Agent / PTC 会放大 token 和误操作**：没有策略层之前不要开。
- **手机端 CPU/内存有限**：并行工具默认 1；只有明确 `parallelSafe` 的只读工具才并行。

---

## 8. 一句话结论

**DeepSeek Harness 不能整套搬进手机，但它是很好的“架构参考实现”。**  
我们不需要它的框架，需要它的四个习惯：

1. 工具是带策略和超时的注册项，不是 switch。
2. 模型能看到的东西必须能从日志重建。
3. 大结果先溢出到文件，再决定是修剪还是摘要。
4. 循环靠守卫和预算管理，不靠一个硬编码的 `MAX_STEPS`。

---

## 参考

- [DeepSeek Harness GitHub](https://github.com/deepseek-ai/deepseek-harness)
- [DeepSeek Harness 文档](https://deepseek-harness.github.io/deepseek-harness/)
- [Architecture](https://github.com/deepseek-ai/deepseek-harness/blob/master/docs/architecture.md)
- [Agent Loop](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/core/agent-loop/README.md)
- [Tools](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/core/tools/README.md)
- [Compaction](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/compaction/README.md)
- [Guard](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/guard/README.md)
- [Spill](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/spill/README.md)
- [Subagent](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/subagent/README.md)
- [Superagent prototype](https://github.com/deepseek-ai/dsh-superagent-prototype)
