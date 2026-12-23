// TUI 模式：ArkWeb 里跑 xterm.js，连 Workbench 终端（经手机网关的 WS 代理）。
// 顶部沿用聊天页的两行头：会话名 + 功能图标 + 常驻 Agent 芯片；再点终端图标切回 UI。
// 进入前由聊天页调 switch-runtime=terminal；退出时切回 structured，内容和聊天共用同一个 agent_session_id。
import common from '@ohos.app.ability.common';
import router from '@ohos.router';
import bundleManager from '@ohos.bundle.bundleManager';
import hilog from '@ohos.hilog';
import { webview } from '@kit.ArkWeb';
import { settingsStore } from '../services/SettingsStore';
import { activeHub, HubConfig, SavedAgent, savedAgentsForHub, findSavedAgent } from '../model/AppSettings';
import { hubClient, HubAgent, HubConversation, NativeSession } from '../services/HubClient';

const TAG: string = 'JarvisTerm';

interface TermParams {
  convId?: string;
  title?: string;
  agentId?: string;
}

// 跨 Hub 的常驻 Agent（和聊天页同一套）
interface TermPin {
  hubId: string;
  hubName: string;
  agent: HubAgent;
}

// 并行拉 Agent 列表的中间结果（ArkTS 不允许无类型的对象字面量）
interface TermAgentsFetch {
  h: HubConfig;
  list: HubAgent[] | null;
}

@Component
struct HeadIcon {
  icon: Resource = $r('app.media.ic_history');
  tint: string = '#B4C2D4';
  bg: string = '#00000000';
  action: () => void = () => {};

  build() {
    Stack() {
      Image(this.icon).width(17).height(17).fillColor(this.tint).draggable(false)
    }
    .width(32)
    .height(32)
    .borderRadius(16)
    .backgroundColor(this.bg)
    .onClick(() => {
      this.action();
    })
  }
}

@Entry
@Component
struct TerminalPage {
  controller: webview.WebviewController = new webview.WebviewController();
  @StorageLink('safeTopVp') safeTop: number = 32;
  @StorageLink('safeBottomVp') safeBottom: number = 16;
  @State status: string = '连接中…';
  @State appVersion: string = '';
  @State title: string = '会话';
  @State hubName: string = '';
  @State pins: TermPin[] = [];
  @State currentAgentId: string = '';
  @State currentHubId: string = '';
  // 当前 Agent 的框架名（claude* / codex*）。芯片没取到时要单独查，别默认按 Claude 处理
  @State curFw: string = '';
  @State showCmd: boolean = false;
  @State showSessions: boolean = false;
  @State showRename: boolean = false;
  @State renameText: string = '';
  @State sessions: NativeSession[] = [];
  @State loadingSessions: boolean = false;
  // 顶栏工作指示：当前 Agent 是否正在跑一轮（TUI 里也能一眼看出在思考）
  @State working: boolean = false;
  @State blinkOn: boolean = true;
  private workTimer: number = -1;
  private blinkTimer: number = -1;
  private convId: string = '';
  private inited: boolean = false;
  private hub: HubConfig | null = null;
  private switchedBack: boolean = false;

  aboutToAppear(): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVersion = info.versionName;
    } catch (e) { this.appVersion = ''; }
    const p = router.getParams() as TermParams | undefined;
    this.convId = p && p.convId ? p.convId : '';
    this.title = p && p.title ? p.title : '会话';
    this.currentAgentId = p && p.agentId ? p.agentId : '';
  }

  aboutToDisappear(): void {
    this.stopWorkStatus();
    this.runJs('closeTerm()');
    // 注意：这里不把模式改成 structured。
    // 进程被杀 / 系统回收也会走这个生命周期，改了会让冷启动回不到 TUI；
    // 真正“返回聊天”只在 back() 和 onBackPress() 里记。
    // 手势返回/被系统杀掉也要把会话切回聊天运行时，不然聊天发不出消息。
    // 同时停掉 PTY：Codex TUI 不退会占着 active writer，切回 UI 发消息会报 active writer。
    if (!this.switchedBack && this.hub && this.convId.length > 0) {
      hubClient.stopTerminal(this.hub, this.convId).catch(() => {});
      hubClient.switchRuntime(this.hub, this.convId, 'structured').catch(() => {});
    }
  }

  // 系统返回键：用户明确离开 TUI，记回聊天模式
  onBackPress(): boolean {
    if (this.hub) {
      settingsStore.setMode(this.convKeyFor(this.hub, this.currentAgentId), 'structured');
    }
    return false;
  }

  // 从后台/别的页面回来：语音等操作可能把这条话题的运行时切走又切回，
  // 重新探活并接管终端，避免停在「终端已结束」
  onPageShow(): void {
    if (!this.inited || !this.hub || this.convId.length === 0) {
      return;
    }
    this.resumeTerminal();
  }

  private async resumeTerminal(attempt: number = 0): Promise<void> {
    const hub = this.hub;
    if (!hub) {
      return;
    }
    try {
      await this.ensureTerminal(hub, this.convId);
    } catch (e) {
      // 长时间后台回来网络还没恢复（Tailscale/局域网回连要几秒）：
      // 先安静重试，别一上来就报「终端恢复失败」让人以为掉线了
      if (attempt < 10) {
        this.status = attempt === 0 ? '' : '重新连接中…';
        setTimeout(() => {
          this.resumeTerminal(attempt + 1);
        }, 1500);
        return;
      }
      this.status = `终端恢复失败：${(e as Error).message}`;
      return;
    }
    this.status = '';
    // WebSocket 还活着就什么都不做：别为了「刷新」人为断开一次，用户会看到重连提示
    if (await this.probeWeb()) {
      this.runJs('focusTerm()');
      return;
    }
    this.runJs(`closeTerm(); initTerm(${this.termCfg(hub)})`);
  }

  // 问 Web 层：终端 WebSocket 是否还连着
  private async probeWeb(): Promise<boolean> {
    try {
      const result = await this.controller.runJavaScript('termConnected()');
      return String(result) === 'true';
    } catch (e) {
      return false;
    }
  }

  private async startTerm(): Promise<void> {
    if (this.inited || this.convId.length === 0) {
      return;
    }
    this.inited = true;
    const ctx = getContext(this) as common.UIAbilityContext;
    await settingsStore.init(ctx);
    const hub: HubConfig | null = activeHub(settingsStore.get());
    if (!hub || hub.token.length === 0) {
      this.status = '没有 Hub 配置';
      return;
    }
    this.hub = hub;
    this.hubName = hub.name;
    this.currentHubId = hub.id;
    if (this.currentAgentId.length === 0) {
      this.currentAgentId = hub.agentId;
    }
    this.startWorkStatus();
    this.loadPins();
    this.detectFramework(hub);
    // 记住这个 Agent 用的是 TUI 模式
    settingsStore.setMode(this.convKeyFor(hub, this.currentAgentId), 'terminal');

    // 终端可能已经由 switch-runtime 起好了；只有不在了才重新拉，
    // 否则二次 POST 会撞「a live terminal is already named」并把好的终端杀掉
    try {
      await this.ensureTerminal(hub, this.convId);
    } catch (e) {
      // 启动失败就把原因显示出来，别停在「连接中…」空转
      this.status = `终端启动失败：${(e as Error).message}`;
      this.inited = false;
      return;
    }

    this.runJs(`initTerm(${this.termCfg(hub)})`);
    this.status = '';
  }

  // 顶栏工作指示：问 Web 层 2 秒内有没有终端输出（TUI 思考时会一直刷）
  private startWorkStatus(): void {
    this.stopWorkStatus();
    this.refreshWork();
    this.workTimer = setInterval(() => {
      this.refreshWork();
    }, 1000);
    this.blinkTimer = setInterval(() => {
      this.blinkOn = !this.blinkOn;
    }, 500);
  }

  private stopWorkStatus(): void {
    if (this.workTimer >= 0) {
      clearInterval(this.workTimer);
      this.workTimer = -1;
    }
    if (this.blinkTimer >= 0) {
      clearInterval(this.blinkTimer);
      this.blinkTimer = -1;
    }
    this.working = false;
  }

  private async refreshWork(): Promise<void> {
    try {
      const result = await this.controller.runJavaScript('termBusy()');
      this.working = String(result) === 'true';
    } catch (e) {
      // 页面还没就绪就保持上一次状态
    }
  }

  // 查当前 Agent 的框架：只在手机自己添加的 Agent 里找
  private async detectFramework(hub: HubConfig): Promise<void> {
    const saved: SavedAgent | null = findSavedAgent(settingsStore.get(), hub.id, this.currentAgentId);
    if (saved) {
      this.curFw = saved.framework || '';
      return;
    }
    // 查不到就退回芯片里的框架
  }

  // 保证会话有活终端：有就直接用，没有才启动
  private async ensureTerminal(hub: HubConfig, convId: string): Promise<void> {
    try {
      if (await hubClient.terminalAlive(hub, convId)) {
        return;
      }
    } catch (e) {}
    try {
      await hubClient.startTerminal(hub, convId);
    } catch (e) {
      // 启动报错但已经有活终端（比如并发启动撞名）：照样 attach
      if (!(await hubClient.terminalAlive(hub, convId))) {
        throw new Error(`终端启动失败：${(e as Error).message}`);
      }
    }
  }

  // 当前会话的终端连接参数
  private termCfg(hub: HubConfig): string {
    const wsBase = hub.baseUrl.replace(/^http/, 'ws').replace(/\/+$/, '');
    const url = `${wsBase}/agent/conversations/${encodeURIComponent(this.convId)}/terminal/ws` +
      `?token=${encodeURIComponent(hub.token)}&cols=100&rows=32`;
    return JSON.stringify({
      wsUrl: url,
      fontSize: 11,
      padTop: 2,
      padBottom: 2
    });
  }

  private runJs(code: string): void {
    try {
      this.controller.runJavaScript(code).catch((e: Error) => {
        hilog.error(0x0000, TAG, 'runJavaScript failed: %{public}s', e.message);
      });
    } catch (e) {
      hilog.error(0x0000, TAG, 'runJavaScript throw: %{public}s', (e as Error).message);
    }
  }

  private frameworkIcon(a: HubAgent): Resource {
    const f: string = a.framework || '';
    if (f.indexOf('local') >= 0) { return $r('app.media.ic_local_agent'); }
    return f.indexOf('codex') >= 0 ? $r('app.media.ic_fw_codex') : $r('app.media.ic_fw_claude');
  }

  // 与聊天页同一套命名：UUID 型 id 用 name，其余补 Hub 前缀
  private agentLabel(a: HubAgent): string {
    const id: string = a.id || '';
    const uuidLike: boolean = id.length > 20 && id.indexOf('-') >= 0;
    const name: string = a.name || id;
    if (uuidLike) {
      return name.indexOf('.') >= 0 ? name : `${this.hubName}.${name}`;
    }
    return id.indexOf('.') >= 0 ? id : `${this.hubName}.${id}`;
  }

  private frameworkLabel(a: HubAgent): string {
    const f: string = a.framework || '';
    if (f.indexOf('codex') >= 0) {
      return 'codex';
    }
    if (f.indexOf('claude') >= 0) {
      return 'cc';
    }
    return f.length > 0 ? f : 'cc';
  }

  private seqPhone(label: string, seq: string): void {
    this.runJs(`sendKey(${JSON.stringify(seq)})`);
  }

  // 跨 Hub 常驻 Agent：只读取手机里自己添加过的 Agent
  private async loadPins(): Promise<void> {
    const st = settingsStore.get();
    const keys: string[] = (st.pinnedAgents || []).slice();
    const picked: TermPin[] = [];
    const hubName = (hubId: string): string => {
      for (const h of st.hubs) {
        if (h.id === hubId) {
          return h.name;
        }
      }
      return hubId;
    };
    for (const key of keys) {
      const bar: number = key.indexOf('|');
      const hubId: string = bar >= 0 ? key.slice(0, bar) : st.activeHubId;
      const agentId: string = bar >= 0 ? key.slice(bar + 1) : key;
      const saved: SavedAgent | null = findSavedAgent(st, hubId, agentId);
      if (!saved) {
        if (bar >= 0) {
          continue;
        }
        // 旧裸 id：在所有已添加的 Agent 里找一次
        for (const a of st.agents || []) {
          if (a.agentId === agentId) {
            picked.push({
              hubId: a.hubId,
              hubName: hubName(a.hubId),
              agent: { id: a.agentId, name: a.name || a.agentId, framework: a.framework, dir: a.dir }
            });
            break;
          }
        }
        continue;
      }
      picked.push({
        hubId: saved.hubId,
        hubName: hubName(saved.hubId),
        agent: {
          id: saved.agentId,
          name: saved.name || saved.agentId,
          framework: saved.framework,
          dir: saved.dir
        }
      });
    }
    // 只展示用户 pin 过、且已经添加到手机的 Agent，不再自动补位
    this.pins = picked;
  }

  private labelIn(hubName: string, a: HubAgent): string {
    const id: string = a.id || '';
    const uuidLike: boolean = id.length > 20 && id.indexOf('-') >= 0;
    const name: string = a.name || id;
    if (uuidLike) {
      return name.indexOf('.') >= 0 ? name : `${hubName}.${name}`;
    }
    return id.indexOf('.') >= 0 ? id : `${hubName}.${id}`;
  }

  private isPinCurrent(p: TermPin): boolean {
    return p.hubId === this.currentHubId && p.agent.id === this.currentAgentId;
  }

  // 当前 Agent 的框架，决定快捷指令用哪套
  private currentFramework(): string {
    if (this.curFw.length > 0) {
      return this.curFw;
    }
    for (const p of this.pins) {
      if (this.isPinCurrent(p)) {
        return p.agent.framework || '';
      }
    }
    return '';
  }

  private quickCommands(): string[] {
    if (this.currentFramework().indexOf('codex') >= 0) {
      // Codex TUI
      return ['/new', '/resume', '/compact', '/status', '/goal', '/init', '/clear'];
    }
    // Claude Code TUI
    return ['/new', '/resume', '/compact', '/context', '/status', '/goal', '/rename'];
  }

  // /new、/resume、/rename 交给 App 处理（要同步话题绑定），其余原样发进 TUI
  private runCommand(cmd: string): void {
    this.showCmd = false;
    if (cmd === '/new') {
      // 和右上角 + 一致：TUI 里新建话题就留在 TUI
      this.newHere();
      return;
    }
    if (cmd === '/rename') {
      // TUI 里原地改名，不跳回 UI
      this.openRename();
      return;
    }
    // /resume 用 App 自己的原生会话列表，resume 完仍留在 TUI
    if (cmd === '/resume') {
      this.loadSessionsHere();
      return;
    }
    this.runJs(`sendKey(${JSON.stringify(cmd + '\r')})`);
  }

  // 手机端改名：保留已有的 WB · / MBP · 前缀；没有就补 MBP ·
  // （手机创建或改名的话题都带手机标识，PC 原生会话只有手机主动改名时才变 MBP）
  private mbpTitle(raw: string): string {
    const t: string = raw.replace(/\s+/g, ' ').trim();
    if (/^(WB|MB|MBP)\s*·\s*/.test(t)) {
      return t.slice(0, 80);
    }
    return `MBP · ${t.slice(0, 60) || '会话'}`;
  }

  private openRename(): void {
    this.showCmd = false;
    this.renameText = this.title;
    this.showRename = true;
  }

  private async doRename(): Promise<void> {
    const hub = this.hub;
    const raw = this.renameText.trim();
    if (!hub || this.convId.length === 0 || raw.length === 0) {
      return;
    }
    const name = this.mbpTitle(raw);
    try {
      await hubClient.patchConversation(hub, this.convId, { title: name });
      this.title = name;
      this.showRename = false;
      this.status = '';
      // 话题名已改，但 Claude Code 自己那行标题是进程内缓存的：顺手把它的
      // /rename 也敲进去，让 TUI 底部那一行立即跟着刷新（Codex 没这个命令）
      if (this.currentFramework().indexOf('codex') < 0) {
        this.runJs(`sendKey(${JSON.stringify('/rename ' + name + '\r')})`);
      }
    } catch (e) {
      this.status = `改名失败：${(e as Error).message}`;
    }
  }

  private hhmm(): string {
    const d = new Date();
    const p2 = (n: number): string => n < 10 ? `0${n}` : `${n}`;
    return `${p2(d.getHours())}${p2(d.getMinutes())}`;
  }

  private convKeyFor(hub: HubConfig, agentId: string): string {
    return `${hub.id}|${hub.baseUrl}|${agentId}`;
  }

  // 在当前 TUI 里直接切到某个 talk（保持终端模式）
  private async openTalkInPlace(talkId: string, title: string): Promise<void> {
    const hub = this.hub;
    if (!hub || talkId.length === 0) {
      return;
    }
    try {
      // 新建/恢复的 talk 一般还没有终端；已有活终端就直接接
      await this.ensureTerminal(hub, talkId);
    } catch (e) {
      try {
        await hubClient.switchRuntime(hub, talkId, 'terminal');
      } catch (e2) {
        this.status = `切换失败：${(e as Error).message}`;
        return;
      }
    }
    await settingsStore.setConversationId(this.convKeyFor(hub, this.currentAgentId), talkId);
    await settingsStore.setMode(this.convKeyFor(hub, this.currentAgentId), 'terminal');
    this.convId = talkId;
    if (title && title.length > 0) {
      this.title = title;
    }
    this.showSessions = false;
    this.showCmd = false;
    this.status = '';
    // 不重载页面，直接在同一页里换 WS，避免重复 startTerminal 把刚起的终端换掉
    this.inited = true;
    this.runJs(`closeTerm(); initTerm(${this.termCfg(hub)})`);
  }

  // TUI 里新建话题：不跳回 UI
  private async newHere(): Promise<void> {
    const hub = this.hub;
    if (!hub) {
      return;
    }
    try {
      const conv = await hubClient.createConversation(hub, `话题-${this.hhmm()}`, this.currentAgentId);
      await this.openTalkInPlace(conv.id, conv.title || '新话题');
    } catch (e) {
      this.status = `新建失败：${(e as Error).message}`;
    }
  }

  // TUI 里切 Agent：保持 TUI，接回这个 Agent 上次的话题
  private async switchPinHere(p: TermPin): Promise<void> {
    const st = settingsStore.get();
    let idx: number = -1;
    for (let i = 0; i < st.hubs.length; i++) {
      if (st.hubs[i].id === p.hubId) {
        idx = i;
      }
    }
    if (idx < 0) {
      return;
    }
    st.hubs[idx].agentId = p.agent.id;
    st.activeHubId = p.hubId;
    await settingsStore.save(st);
    const hub: HubConfig | null = activeHub(settingsStore.get());
    if (!hub) {
      return;
    }
    this.hub = hub;
    this.hubName = hub.name;
    this.currentHubId = hub.id;
    this.currentAgentId = p.agent.id;
    this.curFw = p.agent.framework || '';
    this.startWorkStatus();
    this.loadPins();
    const last: string = await settingsStore.getConversationId(this.convKeyFor(hub, p.agent.id));
    if (last && last.length > 0) {
      // 别沿用上一个话题的标题：按会话列表取它自己的名字；
      // 找不到说明话题已被删除，直接新建，别 attach 到死话题上
      let t: string = '';
      let alive: boolean = false;
      try {
        const list: HubConversation[] = await hubClient.listConversations(hub);
        for (const c of list) {
          if (c.id === last) {
            t = c.title || '';
            alive = true;
            break;
          }
        }
      } catch (e) {
        // 列表拉不到就按原记录继续
        alive = true;
      }
      if (alive) {
        await this.openTalkInPlace(last, t);
      } else {
        await settingsStore.setConversationId(this.convKeyFor(hub, p.agent.id), '');
        await this.newHere();
      }
    } else {
      await this.newHere();
    }
  }

  // TUI 里的原生会话列表（resume 后仍留在 TUI）
  private async loadSessionsHere(): Promise<void> {
    this.showSessions = true;
    this.showCmd = false;
    this.loadingSessions = true;
    this.sessions = [];
    try {
      const hub = this.hub;
      if (hub && this.currentAgentId.length > 0) {
        this.sessions = await hubClient.listNativeSessions(hub, this.currentAgentId);
      }
    } catch (e) {}
    this.loadingSessions = false;
  }

  private async resumeHere(s: NativeSession): Promise<void> {
    const hub = this.hub;
    if (!hub) {
      return;
    }
    try {
      const conv = await hubClient.resumeNativeSession(hub, this.currentAgentId, s.id, s.title || '恢复的会话');
      await this.openTalkInPlace(conv.id, conv.title || this.title);
    } catch (e) {
      this.status = `恢复失败：${(e as Error).message}`;
    }
  }

  private sessionMeta(s: NativeSession): string {
    const when: string = s.updatedAt ? s.updatedAt.slice(5, 10) : '';
    const n: string = s.messageCount !== undefined && s.messageCount > 0 ? ` · ${s.messageCount} 条` : '';
    return `${when}${n}`;
  }

  // 手动重连终端
  private reconnect(): void {
    this.inited = false;
    this.status = '重连中…';
    try {
      this.controller.refresh();
    } catch (e) {}
    setTimeout(() => {
      if (!this.inited) {
        this.startTerm();
      }
    }, 900);
  }

  // 回 UI：可选带一个「回聊天后要做的事」
  private async back(pending?: string): Promise<void> {
    this.runJs('closeTerm()');
    this.switchedBack = true;
    // 用户明确点“回聊天”：记住下次冷启动停在 UI
    if (this.hub) {
      settingsStore.setMode(this.convKeyFor(this.hub, this.currentAgentId), 'structured');
    }
    if (pending && pending.length > 0) {
      AppStorage.setOrCreate<string>('pendingChatAction', pending);
    }
    try {
      const hub: HubConfig | null = this.hub || activeHub(settingsStore.get());
      if (hub && this.convId.length > 0) {
        // 先停 PTY，再切回聊天；否则 Codex TUI 还是 active writer
        await hubClient.stopTerminal(hub, this.convId).catch(() => {});
        await hubClient.switchRuntime(hub, this.convId, 'structured');
      }
    } catch (e) {
      hilog.error(0x0000, TAG, 'switch back failed: %{public}s', (e as Error).message);
    }
    router.back();
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
    Column() {
      // 顶部两行：与聊天页保持一致
      Row() {
        HeadIcon({
          icon: $r('app.media.ic_history'),
          action: () => {
            this.loadSessionsHere();
          }
        })
        // 工作指示：Agent 在跑时绿点闪烁（和聊天页芯片同色）
        Circle()
          .width(6)
          .height(6)
          .fill('#00FF88')
          .opacity(this.working ? (this.blinkOn ? 1 : 0.2) : 0)
          .margin({ left: 6 })
        Text(this.title)
          .fontSize(14)
          .fontColor('#EDF2FA')
          .fontWeight(FontWeight.Medium)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ left: 6 })
        HeadIcon({
          icon: $r('app.media.ic_plus'),
          action: () => {
            this.newHere();
          }
        })
        HeadIcon({
          icon: $r('app.media.ic_terminal'),
          tint: '#00E5FF',
          bg: '#10222A',
          action: () => {
            this.back();
          }
        })
        HeadIcon({
          icon: $r('app.media.ic_layout'),
          action: () => {
            this.back('display');
          }
        })
        HeadIcon({
          icon: $r('app.media.ic_shield'),
          action: () => {
            this.back('permission');
          }
        })
        HeadIcon({
          icon: $r('app.media.ic_settings'),
          action: () => {
            this.back('settings');
          }
        })
        HeadIcon({
          icon: $r('app.media.ic_refresh'),
          action: () => {
            this.reconnect();
          }
        })
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: this.safeTop + 8 })

      Row() {
        Scroll() {
          Row() {
            ForEach(this.pins, (p: TermPin) => {
              Row() {
                Image(this.frameworkIcon(p.agent)).width(12).height(12)
                Text(this.labelIn(p.hubName, p.agent))
                  .fontSize(10)
                  .fontColor(this.isPinCurrent(p) ? '#04222A' : '#9FB0C7')
                  .fontWeight(this.isPinCurrent(p) ? FontWeight.Medium : FontWeight.Normal)
                  .margin({ left: 4 })
                if (p.agent.online === false) {
                  Circle()
                    .width(5)
                    .height(5)
                    .fill('#FF5A6E')
                    .margin({ left: 5 })
                }
              }
              .padding({ left: 9, right: 9, top: 4, bottom: 4 })
              .backgroundColor(this.isPinCurrent(p) ? '#00E5FF' : '#151B26')
              .borderRadius(11)
              .margin({ right: 6 })
              .opacity(p.agent.online === false ? 0.6 : 1)
              .onClick(() => {
                // TUI 里切 Agent：直接在当前终端接上它上次的话题
                if (!this.isPinCurrent(p)) {
                  this.switchPinHere(p);
                }
              })
            }, (p: TermPin) => `${p.hubId}|${p.agent.id}|${this.isPinCurrent(p) ? 'on' : 'off'}`)
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 6, bottom: 6 })

      // 终端本体
      Stack() {
        Web({ src: $rawfile('term/index.html'), controller: this.controller })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .overScrollMode(OverScrollMode.NEVER)
          .backgroundColor('#0B0D12')
          .width('100%')
          .height('100%')
          .onPageEnd(() => {
            this.startTerm();
          })
        if (this.status.length > 0) {
          Text(this.status).fontSize(13).fontColor('#8FA3BD')
        }
      }
      .width('100%')
      .layoutWeight(1)

      // 快捷指令面板（/new /resume /compact …，按框架区分）
      if (this.showCmd) {
        Column() {
          Row() {
            Text('快捷指令').fontSize(12).fontColor('#9FB0C7')
            Blank()
            Text('×').fontSize(16).fontColor('#8FA3BD').padding({ left: 10, right: 4 }).onClick(() => {
              this.showCmd = false;
            })
          }
          .width('100%')
          .margin({ bottom: 8 })
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(this.quickCommands(), (cmd: string) => {
              Text(cmd)
                .fontSize(12)
                .fontColor('#C7D2E0')
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .backgroundColor('#1B2230')
                .borderRadius(9)
                .margin({ right: 8, bottom: 8 })
                .onClick(() => {
                  this.runCommand(cmd);
                })
            }, (cmd: string) => cmd)
          }
          .width('100%')
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 10, bottom: 2 })
        .backgroundColor('#141A24')
      }

      // 底部特殊键栏：压扁间距，多留终端行数
      Row() {
        // 快捷指令入口
        Row() {
          Image($r('app.media.ic_command')).width(14).height(14).fillColor('#00E5FF')
        }
        .width(34)
        .height(28)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.showCmd ? '#10222A' : '#1B2230')
        .borderRadius(7)
        .onClick(() => {
          this.showCmd = !this.showCmd;
        })
        // ESC 做得比其他键更醒目：这是「输错了退回」最常用的键
        Text('ESC')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFB4C0')
          .height(28)
          .padding({ left: 12, right: 12 })
          .backgroundColor('#3A1A22')
          .border({ width: 1, color: '#5A2A34' })
          .borderRadius(7)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.seqPhone('ESC', '\u001b');
          })
        this.keyChip('Tab', '\t')
        this.keyChip('^C', '\u0003')
        this.keyChip('⇧Tab', '\u001b[Z')
        this.keyChip('↑', '\u001b[A')
        this.keyChip('↓', '\u001b[B')
        this.keyChip('⏎', '\r')
        Blank()
        Text(this.appVersion.length > 0 ? ('v' + this.appVersion) : '')
          .fontSize(9)
          .fontColor('#5C6A7D')
          .margin({ left: 4 })
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceEvenly)
      .padding({ left: 4, right: 4, top: 4, bottom: this.safeBottom + 4 })
      .backgroundColor('#0B0D12')
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B0D12')

      // TUI 内部的原生会话列表：选中后原地 resume，不跳回 UI
      if (this.showSessions) {
        Column() {
          Row() {
            Text('原生会话').fontSize(15).fontColor('#E6EDF7').fontWeight(FontWeight.Medium)
            Blank()
            Text('关闭')
              .fontSize(12)
              .fontColor('#8FA3BD')
              .padding({ left: 10, right: 4, top: 4, bottom: 4 })
              .onClick(() => {
                this.showSessions = false;
              })
          }
          .width('100%')
          .margin({ bottom: 8 })
          if (this.loadingSessions) {
            Text('读取中…').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 8 })
          }
          List() {
            ForEach(this.sessions, (s: NativeSession) => {
              ListItem() {
                Column() {
                  Text(s.title && s.title.length > 0 ? s.title : '(无标题会话)')
                    .fontSize(13)
                    .fontColor('#E6EDF7')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                  Text(this.sessionMeta(s))
                    .fontSize(10)
                    .fontColor('#5C6A7D')
                    .width('100%')
                    .margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                .padding({ top: 10, bottom: 10 })
              }
              .onClick(() => {
                this.resumeHere(s);
              })
            }, (s: NativeSession) => s.id)
          }
          .layoutWeight(1)
          .width('100%')
        }
        .width('100%')
        .height('68%')
        .padding({ left: 16, right: 16, top: 14, bottom: this.safeBottom + 10 })
        .backgroundColor('#121722')
        .borderRadius({ topLeft: 16, topRight: 16 })
      }

      // TUI 内原地重命名：不跳回 UI
      if (this.showRename) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showRename = false;
            })
          Column() {
            Text('重命名话题').fontSize(14).fontColor('#E6EDF7').margin({ top: 16, bottom: 10 })
            TextInput({ text: this.renameText, placeholder: '话题名' })
              .height(42)
              .fontSize(14)
              .backgroundColor('#0B0F17')
              .fontColor('#E6EDF7')
              .onChange((v: string) => {
                this.renameText = v;
              })
              .onSubmit(() => {
                this.doRename();
              })
            Row() {
              Button('取消')
                .layoutWeight(1)
                .height(42)
                .fontSize(14)
                .backgroundColor('#263244')
                .onClick(() => {
                  this.showRename = false;
                })
              Button('确定')
                .layoutWeight(1)
                .height(42)
                .fontSize(14)
                .backgroundColor('#1E88E5')
                .margin({ left: 10 })
                .onClick(() => {
                  this.doRename();
                })
            }
            .width('100%')
            .margin({ top: 12 })
            Blank().height(20)
          }
          .width('100%')
          .padding({ left: 18, right: 18, bottom: this.safeBottom })
          .backgroundColor('#121722')
          .borderRadius({ topLeft: 18, topRight: 18 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B0D12')
  }

  @Builder
  keyChip(label: string, seq: string) {
    Text(label)
      .fontSize(11)
      .fontColor('#B4C2D4')
      .height(28)
      .padding({ left: 8, right: 8 })
      .backgroundColor('#1B2230')
      .borderRadius(7)
      .textAlign(TextAlign.Center)
      .onClick(() => {
        this.seqPhone(label, seq);
      })
  }
}
