# fan 操作手机：StarPivot / Shizuku 方案讨论

> 状态：讨论稿，未实施。  
> 日期：2026-12-11  
> 目标：让本地 fan 具备“看屏幕、点按、输入、启动 App”的能力，同时不破坏现有 Agent 架构和安全边界。

---

## 1. StarPivot 是什么

一句话：**鸿蒙版 Shizuku**。它利用开发者模式下的本机 `hdcd` 回环通道，拿到 `uid=2000(shell)`，再包装成本机 HTTP 接口。

- 地址：`http://127.0.0.1:18790/v1/*`
- 鉴权：`X-StarPivot-Token`，24 位十六进制，单 token、无 scope
- 能力：
  - 截屏（JPEG base64）
  - 点击 / 滑动 / 按键 / 文本输入
  - `uitest dumpLayout` 导出的 UI 树
  - 进程、文件、应用启停 / 卸载
  - 任意 shell（默认关闭，高危开关）
- 激活：开发者模式 + USB 调试；App 内直连 `hdcd`（RSA-3072 握手），或电脑跑 `pc-broker`
- 后台：独立 worker 进程（`entry_test`，`process: ":worker"`）+ `aa test` 拉起 + `appRecovery` + 15 秒看门狗；重启或手动清除后仍会停
- 边界：不是 root，读不到 `/data/app`、改不了系统分区；锁屏不能远程解锁

它的关键设计不是“拿 shell”，而是**把 shell 收窄成一组可调用的动作**。

---

## 2. Shizuku 的模式

Android 上 Shizuku 用 `adb`/root 起一个 `app_process`，以 shell 身份运行，再通过 **binder** 把系统 API 暴露给普通 App；App 逐个申请权限，用户授权后才能调用。

和 StarPivot 对比：

| | Shizuku（Android） | StarPivot（鸿蒙） |
|---|---|---|
| 权限来源 | adb/root 拉起 shell 进程 | 开发者模式 + 本机 hdcd 握手 |
| 能力分发 | binder + 每应用授权 | HTTP + 单 token |
| 能力侧重 | 系统 API（包管理、Activity 等） | UI 自动化 + shell |
| 保活 | 独立服务进程 | 测试框架 worker 进程 |
| 重启后 | 通常要重新激活 | 要重新激活 |

两者的共同点：**用户主动开调试通道 → 特权进程 → 窄接口 → 普通 App 调用**。这套结构可以直接借。

---

## 3. 对 fan 最有用的几个点

1. **不要把 `/v1/shell` 暴露给模型**
   给 fan 的是 `phone_ui`、`phone_tap`、`phone_swipe`、`phone_text`、`phone_key`、`phone_app_start` 这类窄工具，shell 只留在人工终端里。

2. **UI dump 优先，截图兜底**
   `uitest dumpLayout` 返回带 `text/type/bounds/clickable` 的节点树，压缩成几十个节点给模型，比截图省 token、坐标也准。当前 `Qwen4` / `deepseek-flash` 是否支持视觉要在 provider 侧确认；不支持就纯 UI 树。

3. **按节点编号点击，不让模型报坐标**
   `phone_ui` 返回节点列表（`id/text/type/bounds/clickable`），`phone_tap` 接受节点 id，工具层用缓存 bounds 换算成物理像素。这样能大幅减少点错。

4. **串行队列**
   StarPivot 内部因为 hdcd 只有一条会话，所有请求串行。fan 也要串行，不要并发刷；一次动作 → 重新 dump → 再决定下一步。

5. **token 不进模型上下文**
   端口和 token 放本地 settings 或环境变量，工具层持有；日志、SSE、facts 里都脱敏。模型只看到“手机操作成功/失败”，看不到 token。

6. **权限分层 + 应用白名单 + 审计**
   默认只读（dump/截图/应用列表）；点击和输入要用户显式开启；支付、银行、卸载、发消息、删除必须二次确认；每个动作写审计日志。StarPivot 的 `/v1/shell` 高危开关就是这个思路。

7. **健康检查和能力发现**
   先 `/v1/ping` 看 `broker` 是否 true，再 `/v1/capabilities`；不通就提示用户打开 StarPivot 激活，不要瞎试。

8. **进程隔离保活**
   StarPivot 把网关放进独立 worker 进程，主界面被划掉网关还在。这个思路对 fan 也成立：如果 fan 的 Node 一直跑在 jarvis 主进程里，操作别的 App 时 jarvis 进后台，Node 可能被冻结。**这是“让 fan 操作手机”最大的工程难点，不是接口问题。**

---

## 4. fan 具体怎么接（设计）

在 Node 侧加一个 `phone` 工具模块，配置：

```
base: http://127.0.0.1:18790
token: 用户在 StarPivot「接口」页复制
```

工具集先做最小可用：

- `phone_status` → ping/capabilities
- `phone_ui` → dumpLayout，压缩成节点列表
- `phone_tap` / `phone_swipe` / `phone_key` / `phone_text`
- `phone_apps` → 应用列表/启动
- `phone_screen` → 截图，仅在需要视觉模型或 UI 树拿不到内容时用

Agent prompt 单独一套：

> 先观察再动作；每次只做一步；动作后重新 dump 验证；不要猜坐标；找不到目标就回退或问主人；涉及发送、支付、删除、卸载必须停下来确认。

任务模式单独给步数预算（20–30 步），不要和飞书任务的 12 步混在一起。

**优先级**：能用飞书 API、系统 Intent、深链解决的，不要用 UI 自动化。UI 自动化只用于没有 API 的 App，慢、脆、风险高。

---

## 5. 能做到 / 做不到

**能**：打开 App、读屏、点按、滑动、输入、返回/主页、启动应用、读当前界面结构。

**不能**：

- 绕过登录、验证码
- 操作银行/支付的安全窗口
- 读其他 App 的私有数据
- 锁屏解锁（除非把 PIN 存进 StarPivot，不建议）
- 重启后自动恢复
- 保证后台不被系统杀

---

## 6. 风险

- **开发者模式 + USB 调试是整机安全降级。** StarPivot 的 token 只保护它自己的网关，不改变 `hdcd` 的权限面。本机回环握手不做用户确认，意味着开了调试后，理论上本机其他 App 也能走类似路径；具体是否所有机型都如此要实测。不要把主力机长期开着调试。
- **单 token = 全部能力。** 拿到 token 就能截屏、点按、读文件。fan 里要隔离，不要传给模型或第三方页面。
- **CORS 是 `*`。** 设备上的 Web 页面如果拿到 token 也能调；fan 不需要这个，别把 token 放进 WebView。
- **系统更新可能失效。** 这是利用调试通道，不是稳定平台 API；鸿蒙收紧后 StarPivot 可能随时不可用。
- **误操作代价高。** 发错消息、误支付、误删数据都可能发生；白名单 + 二次确认是必须的。
- **StarPivot 的 worker 后台是测试框架 hack。** 能跑，但脆弱；不要把它当系统级常驻方案。

---

## 7. 其他路线，为什么不如 StarPivot

- **无障碍**：文档写三方可实现，但 HarmonyOS 5/6/7 实际关闭了节点查询和模拟操作，设置里也没有第三方服务入口；连点器类 App 在纯血鸿蒙上基本不可用。
- **TestKit UI Driver**：测试框架，适合开发调试，不适合生产运行。
- **Intents Kit**：只能调已声明的意图，覆盖窄；适合“打开导航/建日程/打电话”这类固定动作，不适合任意界面。
- **PC hdc + uitest**：现在开发调试可用，但不是手机自主。
- **HID 硬件注入**：能绕过无障碍，但要外接设备，过度。

---

## 8. 建议

把 StarPivot 当**实验性外挂**，不是 jarvis 的核心架构：

1. **第 0 步**：备用机装 StarPivot，开调试，确认 `/v1/ping` 的 `broker:true`；主力机先别长期开。
2. **第 1 步**：只做只读 `phone_ui` + `phone_apps`，让 fan 能“看懂屏幕”，不点。
3. **第 2 步**：白名单 3–5 个 App，开点击/输入，逐动作确认，记录审计。
4. **第 3 步**：如果确实有价值，再考虑把 fan 的 Node 搬到独立 worker 进程，解决“jarvis 进后台就被冻结”的问题；这一步依赖 StarPivot 的 shell，属于 hack，不建议一开始就做。
5. **永远不做**：把 shell 暴露给模型、存锁屏 PIN、操作支付/银行、在主力机长期开 USB 调试。

一句话总结：**StarPivot 提供了“手”和“眼”，Shizuku 提供了“特权代理 + 按应用授权”的范式；fan 真正缺的不是接口，而是后台存活、观察-动作循环和安全边界。**

---

## 参考

- [StarPivot GitHub](https://github.com/XiotenStellar67/StarPivot)
- [Shizuku 官方文档](https://shizuku.rikka.app/guide/setup/)
- [Shizuku 原理介绍](https://shizuku.rikka.app/introduction.html)
- [华为开发者问答：无障碍能力不再对三方开放](https://developer.huawei.com/consumer/cn/forum/topic/0208228069329996334)
- [华为开发者问答：鸿蒙自动点击实现](https://developer.huawei.com/consumer/cn/forum/topic/0204195833936622612)
- [HarmonyOS 7 无障碍扩展无启用入口](https://developer.huawei.com/consumer/cn/forum/topic/0207229634565939019)
