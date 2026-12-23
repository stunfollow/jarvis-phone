// 设置：英文 Tab 分区（Hub / Agents / Provider / Local / Vault / Voice / Behavior / System / About）。
import common from '@ohos.app.ability.common';
import router from '@ohos.router';
import promptAction from '@ohos.promptAction';
import bundleManager from '@ohos.bundle.bundleManager';
import notificationManager from '@ohos.notificationManager';
import { settingsStore } from '../services/SettingsStore';
import { voicePipeline } from '../services/VoicePipeline';
import { buildWakeKeywordTokens, loadWakePinyin, loadWakeEnPhone, DEFAULT_WAKE_WORD } from '../services/WakeWordService';
import { hubClient, HubAgent } from '../services/HubClient';
import { updateCards, getCardState } from '../services/CardBridge';
import { AgentPanel, VaultPanel } from 'agentcore';
import { SysBridgeConfig, SysBridgeStatus, SysBridgeCap, CAPS, SCENES, defaultConfig, SysBridgeStore, SysBridgeClient, sceneCaps } from 'sysbridge-common';
import { systemBridge } from '../services/SystemBridgeManager';
import { AppSettings, HubConfig, QuickAction, QuickActionMap, SavedAgent, defaultSettings, defaultQuickActions, defaultQuickMap, activeHub, savedAgentKey, findSavedAgent, isLocalHub, AsrCloudProvider, AsrConfig, defaultAsrClouds, asrModelSupported, asrModelCategory } from '../model/AppSettings';
import { AsrCloudClient } from '../services/AsrCloudClient';

@Component
struct TabItem {
  label: string = '';
  index: number = 0;
  @Prop current: number = 0;
  action: (i: number) => void = (_i: number) => {};

  build() {
    Column() {
      Text(this.label)
        .fontSize(10)
        .maxLines(1)
        .fontColor(this.current === this.index ? '#E6EDF7' : '#7C8AA0')
        .fontWeight(this.current === this.index ? FontWeight.Medium : FontWeight.Normal)
      Divider()
        .strokeWidth(2)
        .color(this.current === this.index ? '#00F0FF' : Color.Transparent)
        .width(24)
        .margin({ top: 6 })
    }
    .layoutWeight(1)
    .onClick(() => {
      this.action(this.index);
    })
  }
}

// 设置页的 Agent 行：带所属 Hub
interface AgentRow {
  hubId: string;
  hubName: string;
  agent: HubAgent;
}

@Entry
@Component
struct Settings {
  @State settings: AppSettings = defaultSettings();
  @State hubs: HubConfig[] = [];
  @State activeId: string = '';
  @State name: string = '';
  @State baseUrl: string = '';
  @State token: string = '';
  @State agentId: string = '';
  @State agentDir: string = '';
  @State ttsProvider: string = 'system';
  @State sfUrl: string = '';
  @State sfKey: string = '';
  @State sfModel: string = '';
  @State sfVoice: string = '';
  @State silenceMs: string = '2500';
  @State autoFailover: boolean = false;
  @State allowPhoneActions: boolean = true;
  @State micMode: string = 'smart';
  // ASR：本地 / 云端；云端可存多个供应商
  @State asrEngine: string = 'local';
  @State asrClouds: AsrCloudProvider[] = [];
  @State asrActiveId: string = '';
  @State asrEditorOpen: boolean = false;
  @State asrEditingId: string = '';
  @State asrEditName: string = '';
  @State asrEditKind: string = 'doubao';
  @State asrEditKey: string = '';
  @State asrEditEndpoint: string = '';
  @State asrEditResourceId: string = '';
  @State asrEditModel: string = '';
  @State asrEditHotwords: string = '';
  @State asrTestMsg: string = '';
  @State displayMode: string = 'medium';
  @State approvalMode: string = 'auto';
  @State permission: string = 'write';
  @State effort: string = 'low';
  @State testStatus: string = '';
  @State tab: number = 0;
  @State voiceSubTab: number = 0; // Voice 页子 tab：0=语音识别/TTS，1=声纹
  @State voiceprintEnabled: boolean = true;
  @State voiceprintThreshold: number = 0.6;
  @State wakeWordEnabled: boolean = true;
  @State wakeWord: string = DEFAULT_WAKE_WORD;
  @State appVersion: string = '';
  @State agents: HubAgent[] = [];
  // 手机自己保存的 Agent（只显示这些，不自动拉 Hub 全量）
  @State savedAgents: SavedAgent[] = [];
  // 添加 Agent 面板
  @State addOpen: boolean = false;
  @State pickHubId: string = '';
  @State pickList: HubAgent[] = [];
  @State pickStatus: string = '';
  @State pickLoading: boolean = false;
  @State manualId: string = '';
  @State manualName: string = '';
  @State manualCwd: string = '';
  @State manualFramework: string = 'claude-code';
  // 编辑已添加的 Agent
  @State editKey: string = '';
  @State editName: string = '';
  @State editCwd: string = '';
  @State editFramework: string = 'claude-code';
  // 跨 Hub 的 Agent 行（设置页统一列出，方便任意 pin）
  @State agentRows: AgentRow[] = [];
  @State agentStatus: string = '';
  @State pinnedIds: string[] = [];
  @State qaLabel: string = '';
  @State quickList: QuickAction[] = [];
  // 新快捷指令适用的 Agent（hubId|agentId），空 = 全部
  @State qaAgents: string[] = [];
  @State ttsPerson: number = 13;
  @State qaAction: string = 'new';
  @State wakeAgentId: string = '';
  @State sysCfg: SysBridgeConfig = defaultConfig();
  @State sysStatus: SysBridgeStatus = {
    ok: false, service: false, hdcd: false, port: 0, caps: {}, msg: ''
  };
  @State sysBusy: boolean = false;
  @State sysMsg: string = '';
  @State sysAudit: string = '';
  @StorageLink('safeTopVp') safeTop: number = 32;
  @StorageLink('safeBottomVp') safeBottom: number = 16;

  async aboutToAppear(): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    await settingsStore.init(ctx);
    this.applySettings(settingsStore.get());
    this.loadAgents();
    this.loadSystemBridge();
  }

  private async loadSystemBridge(): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.sysCfg = SysBridgeStore.read(ctx);
    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
    await this.loadSysAudit();
  }

  private async loadSysAudit(): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    const j = await SysBridgeClient.post(ctx, '/v1/audit/recent', '{}', 2000);
    if (j === null || j['ok'] !== true) {
      this.sysAudit = '';
      return;
    }
    const lines: Object | undefined = j['lines'];
    if (lines !== undefined && Array.isArray(lines)) {
      const arr: string[] = lines as string[];
      const out: string[] = [];
      for (let i = 0; i < arr.length; i++) {
        try {
          const x: Record<string, Object> = JSON.parse(arr[i]) as Record<string, Object>;
          const d = new Date(Number(x['t'] || 0));
          const pad = (n: number): string => n < 10 ? '0' + n : String(n);
          out.push(`${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())} ${String(x['path'])} → ${String(x['status'])}`);
        } catch (e) {
          out.push(arr[i]);
        }
      }
      this.sysAudit = out.join('\n');
    } else {
      this.sysAudit = '';
    }
  }

  private async setSysEnabled(on: boolean): Promise<void> {
    if (this.sysBusy) { return; }
    this.sysBusy = true;
    const ctx = getContext(this) as common.UIAbilityContext;
    this.sysCfg = SysBridgeStore.setEnabled(ctx, on);
    if (on) {
      const ok: boolean = await systemBridge.ensureStarted(ctx, true);
      this.sysMsg = ok ? '系统权限已开启' : '模块启动失败';
    } else {
      await systemBridge.stop(ctx);
      this.sysMsg = '系统权限已关闭';
    }
    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
    this.sysBusy = false;
  }

  private async setSysCap(key: string, on: boolean): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.sysCfg = SysBridgeStore.setCap(ctx, key, on);
    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
  }

  private async applySysScene(scene: string): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.sysCfg = SysBridgeStore.setCaps(ctx, sceneCaps(scene));
    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
    this.sysMsg = `已切换情景：${scene}`;
  }

  private async startSysBridge(): Promise<void> {
    this.sysBusy = true;
    const ctx = getContext(this) as common.UIAbilityContext;
    this.sysCfg = SysBridgeStore.setEnabled(ctx, true);
    const ok: boolean = await systemBridge.ensureStarted(ctx, true);
    this.sysMsg = ok ? '模块已启动' : '模块启动失败';
    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
    this.sysBusy = false;
  }

  private async stopSysBridge(): Promise<void> {
    this.sysBusy = true;
    const ctx = getContext(this) as common.UIAbilityContext;
    this.sysCfg = SysBridgeStore.setEnabled(ctx, false);
    await systemBridge.stop(ctx);
    this.sysMsg = '模块已停止';
    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
    this.sysBusy = false;
  }

  private async restartSysBridge(): Promise<void> {
    this.sysBusy = true;
    const ctx = getContext(this) as common.UIAbilityContext;
    this.sysCfg = SysBridgeStore.setEnabled(ctx, true);
    const ok: boolean = await systemBridge.restart(ctx);
    this.sysMsg = ok ? '模块已重启' : '模块重启失败';
    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
    this.sysBusy = false;
  }

  private async reconnectSysHdcd(): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    const j = await SysBridgeClient.post(ctx, '/v1/control/hdcd-reconnect', '{}', 15000);
    this.sysMsg = j !== null && j['ok'] === true ? 'hdcd 已重连' : 'hdcd 重连失败';
    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
  }

  private applySettings(s: AppSettings): void {
    this.settings = s;
    this.hubs = s.hubs.map((h: HubConfig) => h);
    this.activeId = s.activeHubId;
    const hub = activeHub(s);
    if (hub) {
      this.name = hub.name;
      this.baseUrl = hub.baseUrl;
      this.token = hub.token;
      this.agentId = hub.agentId;
      this.agentDir = hub.agentDir;
    }
    this.ttsProvider = s.ttsProvider;
    this.ttsPerson = s.ttsPerson || 13;
    this.sfUrl = s.siliconflow.baseUrl;
    this.sfKey = s.siliconflow.apiKey;
    this.sfModel = s.siliconflow.model;
    this.sfVoice = s.siliconflow.voice;
    this.silenceMs = String(s.silenceMs);
    this.autoFailover = s.autoFailover;
    this.allowPhoneActions = s.allowPhoneActions !== false;
    this.micMode = s.micMode || 'smart';
    this.asrEngine = s.asr.engine === 'cloud' ? 'cloud' : 'local';
    const asrClouds: AsrCloudProvider[] = [];
    for (const p of (s.asr.clouds || [])) {
      const c: AsrCloudProvider = {
        id: p.id, name: p.name, kind: p.kind, endpoint: p.endpoint,
        apiKey: p.apiKey, resourceId: p.resourceId, model: p.model, hotwords: p.hotwords
      };
      asrClouds.push(c);
    }
    this.asrClouds = asrClouds;
    this.asrActiveId = s.asr.activeCloudId || '';
    if (this.asrActiveId.length === 0 && this.asrClouds.length > 0) {
      this.asrActiveId = this.asrClouds[0].id;
    }
    this.voiceprintEnabled = s.voiceprintEnabled !== false;
    this.voiceprintThreshold = typeof s.voiceprintThreshold === 'number' ? s.voiceprintThreshold : 0.6;
    this.wakeWordEnabled = s.wakeWordEnabled !== false;
    this.wakeWord = (s.wakeWord && s.wakeWord.trim().length > 0) ? s.wakeWord.trim() : DEFAULT_WAKE_WORD;
    this.displayMode = s.displayMode;
    this.approvalMode = s.approvalMode;
    this.permission = s.permission;
    this.effort = s.effort;
    // pin 记录：新格式 hubId|agentId；旧裸 id 原样保留，由聊天页按各 Hub 解析
    this.pinnedIds = (s.pinnedAgents || []).slice();
    this.wakeAgentId = s.wakeAgentId || '';
    this.savedAgents = (s.agents || []).slice();
    this.pickHubId = this.activeId;
    this.quickList = this.quickForAgent(s, this.agentId);
  }

  // 常驻 Agent：不限数量，改完立即存
  private pinKey(r: AgentRow): string {
    return `${r.hubId}|${r.agent.id}`;
  }

  private isPinned(r: AgentRow): boolean {
    if (this.pinnedIds.indexOf(this.pinKey(r)) >= 0) {
      return true;
    }
    // 旧格式裸 id：只算当前 Hub 的
    return r.hubId === this.activeId && this.pinnedIds.indexOf(r.agent.id) >= 0;
  }

  private isWake(r: AgentRow): boolean {
    if (this.wakeAgentId === this.pinKey(r)) {
      return true;
    }
    return r.hubId === this.activeId && this.wakeAgentId === r.agent.id;
  }

  private async togglePin(r: AgentRow): Promise<void> {
    const key: string = this.pinKey(r);
    const list: string[] = this.pinnedIds.slice();
    const i: number = list.indexOf(key);
    if (i >= 0) {
      list.splice(i, 1);
    } else {
      // 旧裸 id 视作同一条，避免重复
      const legacy: number = r.hubId === this.activeId ? list.indexOf(r.agent.id) : -1;
      if (legacy >= 0) {
        list.splice(legacy, 1);
      } else {
        list.push(key);
      }
    }
    this.pinnedIds = list;
    const s = settingsStore.get();
    s.pinnedAgents = list;
    await settingsStore.save(s);
  }

  // 选中这个 Agent：同时把 Hub 切过去
  private pickAgent(r: AgentRow): void {
    if (r.hubId !== this.activeId) {
      this.activeId = r.hubId;
      const s = settingsStore.get();
      for (const h of s.hubs) {
        if (h.id === r.hubId) {
          this.name = h.name;
          this.baseUrl = h.baseUrl;
          this.token = h.token;
        }
      }
    }
    this.agentId = r.agent.id;
    this.agentDir = '';
    this.refreshQuick();
  }

  // 适用 Agent 的简短说明
  private applicableText(q: QuickAction): string {
    const list: string[] = q.agents || [];
    if (list.length === 0) {
      return '全部 Agent';
    }
    const names: string[] = [];
    for (const key of list) {
      names.push(this.labelByKey(key));
    }
    return names.join('、');
  }

  private labelByKey(key: string): string {
    const bar: number = key.indexOf('|');
    const hubId: string = bar > 0 ? key.slice(0, bar) : '';
    const agentId: string = bar > 0 ? key.slice(bar + 1) : key;
    for (const r of this.agentRows) {
      if (r.hubId === hubId && r.agent.id === agentId) {
        return this.agentLabelIn(r.hubName, r.agent);
      }
    }
    return agentId;
  }

  private toggleQaAgent(key: string): void {
    const list: string[] = this.qaAgents.slice();
    const i: number = list.indexOf(key);
    if (i >= 0) {
      list.splice(i, 1);
    } else {
      list.push(key);
    }
    this.qaAgents = list;
  }

  // 框架 logo：cc / codex
  private frameworkIcon(a: HubAgent): Resource {
    const f: string = a.framework || '';
    if (f.indexOf('local') >= 0) { return $r('app.media.ic_local_agent'); }
    return f.indexOf('codex') >= 0 ? $r('app.media.ic_fw_codex') : $r('app.media.ic_fw_claude');
  }

  // 选音色：先确保模型已下载，再按这个音色试听
  private async previewVoice(person: number): Promise<void> {
    this.ttsPerson = person;
    let err = '';
    if (person === 21 || person === 8) {
      promptAction.showToast({ message: '检查音色模型…' });
      err = await voicePipeline.prepareVoice(person);
    }
    if (err.length > 0) {
      promptAction.showToast({ message: `音色下载失败：${err}` });
      return;
    }
    voicePipeline.previewTts('你好，我是 Jarvis，这是当前音色。', person);
  }

  // 与聊天页一致：UUID 型 id 用 name，其余补 Hub 前缀
  private agentLabel(a: HubAgent): string {
    return this.agentLabelIn(this.name, a);
  }

  private agentLabelIn(hubName: string, a: HubAgent): string {
    if (hubName === '本地') { return a.name || a.id; }
    const id: string = a.id || '';
    const uuidLike: boolean = id.length > 20 && id.indexOf('-') >= 0;
    const name: string = a.name || id;
    if (uuidLike) {
      return name.indexOf('.') >= 0 ? name : `${hubName}.${name}`;
    }
    return id.indexOf('.') >= 0 ? id : `${hubName}.${id}`;
  }

  // 快捷指令总表（agents 为空 = 全部 Agent 可用）
  private quickForAgent(s: AppSettings, agentId: string): QuickAction[] {
    const map: QuickActionMap = s.quickActionsByAgent || defaultQuickMap();
    return map['default'] || defaultQuickActions();
  }

  private refreshQuick(): void {
    this.quickList = this.quickForAgent(this.settings, this.agentId);
  }

  // 快捷指令：一张总表，增删立即保存
  private async saveQuick(list: QuickAction[]): Promise<void> {
    const st = settingsStore.get();
    const map: QuickActionMap = defaultQuickMap();
    map['default'] = list.slice(0, 8);
    st.quickActionsByAgent = map;
    this.settings = st;
    this.quickList = list.slice(0, 8);
    await settingsStore.save(st);
  }

  private async addQuick(): Promise<void> {
    const label = this.qaLabel.trim();
    const action = this.qaAction.trim();
    if (label.length === 0 || action.length === 0) {
      promptAction.showToast({ message: '标签和动作都要填' });
      return;
    }
    const list: QuickAction[] = this.quickList.slice();
    list.push({ label: label, action: action, agents: this.qaAgents.slice() });
    await this.saveQuick(list);
    this.qaLabel = '';
    this.qaAction = '';
    this.qaAgents = [];
  }

  private async removeQuick(i: number): Promise<void> {
    const list: QuickAction[] = this.quickList.slice();
    list.splice(i, 1);
    await this.saveQuick(list);
  }

  // 卡片/语音唤醒默认走哪个 Agent（key = hubId|agentId）
  private async setWake(key: string, label: string): Promise<void> {
    this.wakeAgentId = this.wakeAgentId === key ? '' : key;
    const s = settingsStore.get();
    s.wakeAgentId = this.wakeAgentId;
    await settingsStore.save(s);
    AppStorage.setOrCreate<string>('wakeLabel', this.wakeAgentId.length > 0 ? label : '');
    // 立刻回刷桌面卡片：待机文字用完整的 Agent 名（M1.jarvis / M5.jarvis）
    const ctx = getContext(this) as common.Context;
    getCardState(ctx).then((state: string) => {
      updateCards(ctx, state, '');
    }).catch(() => {});
    promptAction.showToast({ message: this.wakeAgentId.length > 0 ? '已设为卡片唤醒 Agent' : '已取消卡片唤醒 Agent' });
  }

  // 当前 Hub + Agent 是否能对上清单里的名字
  private currentAgentName(): string {
    for (const r of this.agentRows) {
      if (r.hubId === this.activeId && r.agent.id === this.agentId) {
        return this.agentLabelIn(r.hubName, r.agent);
      }
    }
    return '';
  }

  // 切走前把当前 Hub 的未保存编辑写回列表，别切一圈回来就丢
  private stashDraft(): void {
    for (const h of this.hubs) {
      if (h.id === this.activeId) {
        h.name = this.name;
        h.baseUrl = this.baseUrl;
        h.token = this.token;
        h.agentId = this.agentId;
        h.agentDir = this.agentDir;
        return;
      }
    }
  }

  private selectHub(h: HubConfig): void {
    this.stashDraft();
    this.activeId = h.id;
    this.name = h.name;
    this.baseUrl = h.baseUrl;
    this.token = h.token;
    this.agentId = h.agentId;
    this.agentDir = h.agentDir;
    this.refreshQuick();
    this.testStatus = '';
    this.loadAgents();
  }

  // 只列手机自己添加过的 Agent，不再自动请求 Hub 全量
  private loadAgents(): void {
    const s = settingsStore.get();
    this.savedAgents = (s.agents || []).slice();
    const rows: AgentRow[] = [];
    for (const a of this.savedAgents) {
      let hubName: string = a.hubId;
      for (const h of s.hubs) {
        if (h.id === a.hubId) {
          hubName = h.name;
          break;
        }
      }
      rows.push({
        hubId: a.hubId,
        hubName: hubName,
        agent: {
          id: a.agentId,
          name: a.name || a.agentId,
          framework: a.framework,
          dir: a.dir
        }
      });
    }
    this.agentRows = rows;
    this.agents = [];
    for (const r of rows) {
      if (r.hubId === this.activeId) {
        this.agents.push(r.agent);
      }
    }
    this.agentStatus = rows.length > 0 ? '' : '还没有添加 Agent；点下方「添加 Agent」';
  }

  // 点「从 Hub 获取」才请求清单，避免每次进设置都自动拉一堆 Agent
  private async fetchAgentsForPick(): Promise<void> {
    if (this.pickHubId.length === 0) {
      this.pickStatus = '先选择一个 Hub';
      return;
    }
    let hub: HubConfig | null = null;
    for (const h of this.hubs) {
      if (h.id === this.pickHubId) {
        hub = h;
      }
    }
    if (!hub || (!hub.token && !isLocalHub(hub))) {
      this.pickStatus = '这个 Hub 还没有 Token';
      return;
    }
    this.pickLoading = true;
    this.pickStatus = '读取 Agent…';
    try {
      const list: HubAgent[] = await hubClient.listAgents(hub);
      const out: HubAgent[] = [];
      for (const a of list) {
        if (!findSavedAgent(settingsStore.get(), hub.id, a.id)) {
          out.push(a);
        }
      }
      this.pickList = out;
      this.pickStatus = out.length > 0 ? '' : 'Hub 没有更多可添加的 Agent';
    } catch (e) {
      this.pickList = [];
      this.pickStatus = `读取失败：${(e as Error).message}`;
    } finally {
      this.pickLoading = false;
    }
  }

  private async addSaved(hubId: string, agentId: string, name: string, framework: string, dir: string): Promise<void> {
    const s = settingsStore.get();
    // 当前 Hub 可能还没按“保存”，先把输入框里的地址/Token 同步进去
    const cur = this.currentHub();
    let found = false;
    for (const h of s.hubs) {
      if (h.id === cur.id) {
        h.name = cur.name;
        h.baseUrl = cur.baseUrl;
        h.token = cur.token;
        h.agentId = cur.agentId;
        h.agentDir = cur.agentDir;
        found = true;
      }
    }
    if (!found && cur.id.length > 0) {
      s.hubs.push(cur);
    }
    if (findSavedAgent(s, hubId, agentId)) {
      promptAction.showToast({ message: '这个 Agent 已经添加过了' });
      return;
    }
    s.agents = (s.agents || []).concat([{
      hubId: hubId,
      agentId: agentId,
      name: name || agentId,
      framework: framework || '',
      dir: dir || ''
    }]);
    await settingsStore.save(s);
    this.applySettings(s);
    this.loadAgents();
    promptAction.showToast({ message: `已添加 ${name || agentId}` });
  }

  private async addPicked(a: HubAgent): Promise<void> {
    await this.addSaved(this.pickHubId, a.id, a.name || a.id, a.framework || '', a.dir || '');
    this.pickList = this.pickList.filter((x: HubAgent) => x.id !== a.id);
  }

  private async addManual(): Promise<void> {
    const id: string = this.manualId.trim();
    if (id.length === 0) {
      promptAction.showToast({ message: '先填 Agent ID' });
      return;
    }
    await this.addSaved(this.pickHubId, id, this.manualName.trim() || id, this.manualFramework, this.manualCwd.trim());
    this.manualId = '';
    this.manualName = '';
    this.manualCwd = '';
  }

  private startEditAgent(r: AgentRow): void {
    this.editKey = this.pinKey(r);
    this.editName = r.agent.name || r.agent.id;
    this.editCwd = r.agent.dir || '';
    this.editFramework = r.agent.framework || 'claude-code';
  }

  private async saveEditAgent(): Promise<void> {
    if (this.editKey.length === 0) {
      return;
    }
    const s = settingsStore.get();
    for (const a of s.agents) {
      if (savedAgentKey(a.hubId, a.agentId) === this.editKey) {
        a.name = this.editName.trim() || a.agentId;
        a.dir = this.editCwd.trim();
        a.framework = this.editFramework;
        break;
      }
    }
    await settingsStore.save(s);
    this.applySettings(s);
    this.loadAgents();
    this.editKey = '';
    promptAction.showToast({ message: '已保存' });
  }

  private async removeSavedAgent(r: AgentRow): Promise<void> {
    const key: string = this.pinKey(r);
    const dialog = await promptAction.showDialog({
      title: '移除 Agent',
      message: `从手机移除「${this.agentLabelIn(r.hubName, r.agent)}」？\n只删手机里的配置，不动 Hub 上的 Agent 和历史。`,
      buttons: [
        { text: '取消', color: '#8FA3BD' },
        { text: '移除', color: '#FF5A6E' }
      ]
    });
    if (dialog.index !== 1) {
      return;
    }
    const s = settingsStore.get();
    s.agents = s.agents.filter((a: SavedAgent) => savedAgentKey(a.hubId, a.agentId) !== key);
    s.pinnedAgents = s.pinnedAgents.filter((x: string) => x !== key && x !== r.agent.id);
    if (s.wakeAgentId === key || (r.hubId === s.activeHubId && s.wakeAgentId === r.agent.id)) {
      s.wakeAgentId = '';
    }
    for (const h of s.hubs) {
      if (h.id === r.hubId && h.agentId === r.agent.id) {
        h.agentId = '';
        h.agentDir = '';
      }
    }
    await settingsStore.save(s);
    this.applySettings(s);
    this.loadAgents();
    promptAction.showToast({ message: '已移除' });
  }

  // 当前 Hub 下的 Agent（Agents 页只显示选中的那个 Hub）
  private rowsForActive(): AgentRow[] {
    return this.agentRows.filter((r: AgentRow) => r.hubId === this.activeId);
  }

  private rowForKey(key: string): AgentRow | null {
    for (const r of this.agentRows) {
      if (this.pinKey(r) === key) {
        return r;
      }
    }
    return null;
  }

  private countAgents(hubId: string): number {
    let n: number = 0;
    for (const r of this.agentRows) {
      if (r.hubId === hubId) {
        n++;
      }
    }
    return n;
  }

  private currentHub(): HubConfig {
    return {
      id: this.activeId,
      name: this.name || 'Hub',
      baseUrl: this.baseUrl,
      token: this.token,
      agentId: this.agentId,
      agentDir: this.agentDir
    };
  }

  // ---------- ASR 云端供应商 ----------

  private asrPreset(kind: string): AsrCloudProvider {
    const qwen: boolean = kind === 'qwen';
    return {
      id: '',
      name: qwen ? '千问 · ASR 流式' : '豆包 · 流式 2.0（推荐）',
      kind: qwen ? 'qwen' : 'doubao',
      endpoint: qwen ? 'wss://dashscope.aliyuncs.com/api-ws/v1/inference'
        : 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async',
      apiKey: '',
      resourceId: qwen ? '' : 'volc.seedasr.sauc.duration',
      model: qwen ? 'qwen-audio-3.1-asr-flash-streaming' : 'bigmodel_async',
      hotwords: ''
    };
  }

  private addAsrProvider(kind: string): void {
    const p: AsrCloudProvider = this.asrPreset(kind);
    this.asrEditingId = '';
    this.asrEditName = p.name;
    this.asrEditKind = p.kind;
    this.asrEditKey = '';
    this.asrEditEndpoint = p.endpoint;
    this.asrEditResourceId = p.resourceId;
    this.asrEditModel = p.model;
    this.asrEditHotwords = '';
    this.asrEditorOpen = true;
    this.asrTestMsg = '';
  }

  private editAsrProvider(p: AsrCloudProvider): void {
    this.asrEditingId = p.id;
    this.asrEditName = p.name;
    this.asrEditKind = p.kind;
    this.asrEditKey = p.apiKey;
    this.asrEditEndpoint = p.endpoint;
    this.asrEditResourceId = p.resourceId;
    this.asrEditModel = p.model;
    this.asrEditHotwords = p.hotwords;
    this.asrEditorOpen = true;
    this.asrTestMsg = '';
  }

  private cancelAsrEdit(): void {
    this.asrEditorOpen = false;
    this.asrEditingId = '';
    this.asrTestMsg = '';
  }

  private setAsrKind(kind: string): void {
    if (this.asrEditKind === kind) {
      return;
    }
    const old: AsrCloudProvider = this.asrPreset(this.asrEditKind);
    const p: AsrCloudProvider = this.asrPreset(kind);
    // 切换类型时只换端点/资源/模型，保留用户已填的名称和 Key
    this.asrEditKind = p.kind;
    if (this.asrEditName === '' || this.asrEditName === old.name) {
      this.asrEditName = p.name;
    }
    this.asrEditEndpoint = p.endpoint;
    this.asrEditResourceId = p.resourceId;
    this.asrEditModel = p.model;
  }

  private async saveAsrProvider(): Promise<void> {
    const name: string = this.asrEditName.trim();
    if (name.length === 0) {
      promptAction.showToast({ message: '先给这个供应商起个名字' });
      return;
    }
    const id: string = this.asrEditingId.length > 0 ? this.asrEditingId : `asr${Date.now()}`;
    const p: AsrCloudProvider = {
      id: id,
      name: name,
      kind: this.asrEditKind === 'qwen' ? 'qwen' : 'doubao',
      endpoint: this.asrEditEndpoint.trim(),
      apiKey: this.asrEditKey.trim(),
      resourceId: this.asrEditResourceId.trim(),
      model: this.asrEditModel.trim(),
      hotwords: this.asrEditHotwords.trim()
    };
    const list: AsrCloudProvider[] = this.asrClouds.slice();
    let found: boolean = false;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === id) {
        list[i] = p;
        found = true;
      }
    }
    if (!found) {
      list.push(p);
    }
    this.asrClouds = list;
    this.asrActiveId = id;
    this.asrEngine = 'cloud';
    this.asrEditorOpen = false;
    this.asrEditingId = '';
    await this.save();
  }

  private async removeAsrProvider(p: AsrCloudProvider): Promise<void> {
    const list: AsrCloudProvider[] = [];
    for (const x of this.asrClouds) {
      if (x.id !== p.id) {
        list.push(x);
      }
    }
    this.asrClouds = list;
    if (this.asrActiveId === p.id) {
      this.asrActiveId = list.length > 0 ? list[0].id : '';
    }
    if (list.length === 0) {
      this.asrEngine = 'local';
    }
    await this.save();
  }

  private async selectAsrProvider(p: AsrCloudProvider): Promise<void> {
    if (!asrModelSupported(p)) {
      promptAction.showToast({ message: `${asrModelCategory(p)}模型暂未接入，请选流式 ASR` });
      return;
    }
    this.asrActiveId = p.id;
    this.asrEngine = 'cloud';
    await this.save();
  }

  private async testAsrProvider(p: AsrCloudProvider): Promise<void> {
    if (!asrModelSupported(p)) {
      promptAction.showToast({ message: `${asrModelCategory(p)}模型暂未接入` });
      return;
    }
    if (p.apiKey.length === 0) {
      promptAction.showToast({ message: '先填 API Key' });
      return;
    }
    this.asrTestMsg = '连接中…';
    const client: AsrCloudClient = new AsrCloudClient(p, {
      onPartial: (_t: string) => {},
      onFinal: (_t: string) => {},
      onError: (_m: string) => {},
      onReady: () => {}
    }, (_tag: string, _d: string) => {});
    try {
      await client.connect();
      this.asrTestMsg = '连接成功';
      promptAction.showToast({ message: `${p.name} 连接成功` });
    } catch (e) {
      this.asrTestMsg = `失败：${(e as Error).message}`;
      promptAction.showToast({ message: `失败：${(e as Error).message}` });
    } finally {
      client.abort();
    }
  }

  private async testAsrEdit(): Promise<void> {
    const p: AsrCloudProvider = {
      id: this.asrEditingId || 'test',
      name: this.asrEditName || 'test',
      kind: this.asrEditKind === 'qwen' ? 'qwen' : 'doubao',
      endpoint: this.asrEditEndpoint.trim(),
      apiKey: this.asrEditKey.trim(),
      resourceId: this.asrEditResourceId.trim(),
      model: this.asrEditModel.trim(),
      hotwords: this.asrEditHotwords.trim()
    };
    await this.testAsrProvider(p);
  }

  private asrKindLabel(kind: string): string {
    return kind === 'qwen' ? '千问' : '豆包';
  }

  private async save(): Promise<void> {
    const hub = this.currentHub();
    const hubs: HubConfig[] = [];
    let found = false;
    for (const h of this.hubs) {
      if (h.id === hub.id) {
        hubs.push(hub);
        found = true;
      } else {
        hubs.push(h);
      }
    }
    if (!found) {
      hubs.push(hub);
    }
    const ms = Number(this.silenceMs);
    const asrClouds: AsrCloudProvider[] = [];
    for (const p of this.asrClouds) {
      const c: AsrCloudProvider = {
        id: p.id, name: p.name, kind: p.kind, endpoint: p.endpoint,
        apiKey: p.apiKey, resourceId: p.resourceId, model: p.model, hotwords: p.hotwords
      };
      asrClouds.push(c);
    }
    const asrCfg: AsrConfig = {
      engine: this.asrEngine === 'cloud' ? 'cloud' : 'local',
      activeCloudId: this.asrActiveId,
      clouds: asrClouds
    };
    const next: AppSettings = {
      hubs: hubs,
      activeHubId: hub.id,
      ttsProvider: this.ttsProvider,
      siliconflow: {
        baseUrl: this.sfUrl,
        apiKey: this.sfKey,
        model: this.sfModel,
        voice: this.sfVoice
      },
      silenceMs: Number.isFinite(ms) && ms > 200 ? ms : 2500,
      autoFailover: this.autoFailover,
      allowPhoneActions: this.allowPhoneActions,
      micMode: this.micMode,
      asr: asrCfg,
      voiceprintEnabled: this.voiceprintEnabled,
      voiceprintThreshold: this.voiceprintThreshold,
      wakeWordEnabled: this.wakeWordEnabled,
      wakeWord: this.wakeWord.trim().length > 0 ? this.wakeWord.trim() : DEFAULT_WAKE_WORD,
      displayMode: this.displayMode,
      approvalMode: this.approvalMode,
      permission: this.permission,
      effort: this.effort,
      voiceMode: this.settings.voiceMode === true,
      pinnedAgents: this.pinnedIds.slice(),
      wakeAgentId: this.wakeAgentId,
      quickActionsByAgent: this.settings.quickActionsByAgent || defaultQuickMap(),
      ttsPerson: this.ttsPerson,
      agents: (settingsStore.get().agents || []).slice()
    };
    await settingsStore.save(next);
    this.applySettings(next);
    // 语音链路缓存了 HubConfig，保存后要让它重新读
    voicePipeline.onSettingsChanged();
    AppStorage.setOrCreate<string>('hubName', hub.name);
    promptAction.showToast({ message: '已保存' });
  }

  // 声纹开关/阈值改动立即持久化，不等顶部「保存」，避免用户改完直接退出丢失
  private persistVoiceprint(): void {
    const s: AppSettings = settingsStore.get();
    s.voiceprintEnabled = this.voiceprintEnabled;
    s.voiceprintThreshold = this.voiceprintThreshold;
    settingsStore.save(s).catch(() => {});
  }

  // 语音唤醒开关/唤醒词改动立即生效并持久化
  private persistWakeWord(showToast: boolean): void {
    const word: string = this.wakeWord.trim();
    if (word.length === 0) {
      if (showToast) {
        promptAction.showToast({ message: '唤醒词不能为空' });
      }
      return;
    }
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const tokens: string = buildWakeKeywordTokens(word, loadWakePinyin(ctx), loadWakeEnPhone(ctx));
      if (tokens.length === 0) {
        promptAction.showToast({ message: '唤醒词无法转换：支持中文和英文单词（英文不要连写）' });
        return;
      }
    } catch (e) {
      promptAction.showToast({ message: `唤醒词校验失败：${(e as Error).message}` });
      return;
    }
    this.wakeWord = word;
    const s: AppSettings = settingsStore.get();
    s.wakeWordEnabled = this.wakeWordEnabled;
    s.wakeWord = word;
    settingsStore.save(s).then(() => {
      voicePipeline.onSettingsChanged();
      if (showToast) {
        promptAction.showToast({ message: `已应用唤醒词：${word}` });
      }
    }).catch(() => {});
  }

  private async test(): Promise<void> {
    this.testStatus = '测试中…';
    const result = await hubClient.health(this.currentHub());
    this.testStatus = result.ok ? `连接正常 ${result.status} · ${result.elapsedMs}ms` : `失败 ${result.status} · ${result.body.slice(0, 80)}`;
  }

  private addHub(): void {
    const id = `h${Date.now()}`;
    const h: HubConfig = { id: id, name: '新 Hub', baseUrl: 'http://', token: '', agentId: '', agentDir: '' };
    this.hubs = this.hubs.concat([h]);
    this.selectHub(h);
  }

  private setPermission(level: string): void {
    if (level === 'read') {
      this.permission = 'read';
      this.approvalMode = 'manual';
    } else if (level === 'yolo') {
      this.permission = 'write';
      this.approvalMode = 'yolo';
    } else {
      this.permission = 'write';
      this.approvalMode = 'auto';
    }
  }

  @Builder
  field(label: string) {
    Text(label).fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 10, bottom: 4 })
  }

  build() {
    Column() {
      Row() {
        Image($r('app.media.ic_back'))
          .width(20)
          .height(20)
          .fillColor('#B4C2D4')
          .draggable(false)
          .margin({ left: 6, right: 10 })
          .onClick(() => {
            router.back();
          })
        Text('Settings').fontSize(18).fontColor('#E6EDF7').fontWeight(FontWeight.Medium)
        Blank()
        Text('保存')
          .fontSize(14)
          .fontColor('#00F0FF')
          .onClick(() => {
            this.save();
          })
      }
      .width('100%')
      .padding({ left: 12, right: 18, top: this.safeTop + 8, bottom: 8 })

      Scroll() {
        Row() {
          TabItem({ label: 'Hub', index: 0, current: this.tab, action: (i: number) => { this.tab = i; } })
          TabItem({ label: 'Agents', index: 1, current: this.tab, action: (i: number) => { this.tab = i; } })
          TabItem({ label: 'Provider', index: 2, current: this.tab, action: (i: number) => { this.tab = i; } })
          TabItem({ label: 'Local', index: 3, current: this.tab, action: (i: number) => { this.tab = i; } })
          TabItem({ label: 'Vault', index: 4, current: this.tab, action: (i: number) => { this.tab = i; } })
          TabItem({ label: 'Voice', index: 5, current: this.tab, action: (i: number) => { this.tab = i; } })
          TabItem({ label: 'Behavior', index: 6, current: this.tab, action: (i: number) => { this.tab = i; } })
          TabItem({ label: 'System', index: 7, current: this.tab, action: (i: number) => { this.tab = i; } })
          TabItem({ label: 'About', index: 8, current: this.tab, action: (i: number) => { this.tab = i; } })
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .padding({ left: 8, right: 8, top: 6, bottom: 10 })

      if (this.tab === 2) {
        Column() {
          AgentPanel({ mode: 'provider', embedded: true, onClose: () => {} })
        }
        .layoutWeight(1)
        .width('100%')
      } else if (this.tab === 3) {
        Column() {
          AgentPanel({ mode: 'local', embedded: true, onClose: () => {} })
        }
        .layoutWeight(1)
        .width('100%')
      } else if (this.tab === 4) {
        Column() {
          VaultPanel()
        }
        .layoutWeight(1)
        .width('100%')
      } else {
      Scroll() {
        Column() {
          if (this.tab === 0) {
            ForEach(this.hubs, (h: HubConfig) => {
              Row() {
                Circle()
                  .width(14)
                  .height(14)
                  .fill(this.activeId === h.id ? '#00F0FF' : Color.Transparent)
                  .stroke(this.activeId === h.id ? '#00F0FF' : '#7C8AA0')
                  .strokeWidth(2)
                Column() {
                  Text(h.name).fontSize(14).fontColor('#E6EDF7')
                  Text(h.baseUrl).fontSize(11).fontColor('#7C8AA0').margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .margin({ left: 12 })
                .layoutWeight(1)
                if (this.activeId === h.id) {
                  Text('当前').fontSize(11).fontColor('#00F0FF')
                }
              }
              .width('100%')
              .padding(12)
              .backgroundColor('#121722')
              .borderRadius(10)
              .margin({ bottom: 8 })
              .onClick(() => {
                this.selectHub(h);
              })
            }, (h: HubConfig) => h.id)

            this.field('名称')
            TextInput({ text: this.name }).height(40).fontSize(13).backgroundColor('#121722').fontColor('#E6EDF7').onChange((v: string) => {
              this.name = v;
            })
            this.field('地址')
            TextInput({ text: this.baseUrl, placeholder: 'http://100.x.x.x:3930' }).height(40).fontSize(13).backgroundColor('#121722').fontColor('#E6EDF7').onChange((v: string) => {
              this.baseUrl = v;
            })
            this.field('Token')
            TextInput({ text: this.token, placeholder: 'Bearer token' }).type(InputType.Password).height(40).fontSize(13).backgroundColor('#121722').fontColor('#E6EDF7').onChange((v: string) => {
              this.token = v;
            })
            Row() {
              Button('测试连接')
                .layoutWeight(1)
                .height(40)
                .fontSize(13)
                .backgroundColor('#1E88E5')
                .onClick(() => {
                  this.test();
                })
              Button('新增 Hub')
                .layoutWeight(1)
                .height(40)
                .fontSize(13)
                .backgroundColor('#263244')
                .margin({ left: 10 })
                .onClick(() => {
                  this.addHub();
                })
            }
            .width('100%')
            .margin({ top: 12 })
            if (this.testStatus.length > 0) {
              Text(this.testStatus).fontSize(12).fontColor('#9FB0C7').width('100%').margin({ top: 8 })
            }
          }

          // ── Agents：按 Hub 分 tab，选中的 Hub 才显示它的 Agent ──
          if (this.tab === 1) {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.hubs, (h: HubConfig) => {
                Text(`${h.name} · ${this.countAgents(h.id)}`)
                  .fontSize(12)
                  .fontColor(this.activeId === h.id ? '#04222A' : '#9FB0C7')
                  .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                  .backgroundColor(this.activeId === h.id ? '#00E5FF' : '#121722')
                  .borderRadius(14)
                  .margin({ right: 8, bottom: 8 })
                  .onClick(() => {
                    this.selectHub(h);
                  })
              }, (h: HubConfig) => `${h.id}|${this.activeId === h.id ? 'on' : 'off'}`)
            }
            .width('100%')

            Text(`我的 Agent（只显示自己添加的）· 共 ${this.savedAgents.length}`)
              .fontSize(11)
              .fontColor('#7C8AA0')
              .width('100%')
              .margin({ top: 6, bottom: 6 })
            if (this.agentStatus.length > 0) {
              Text(this.agentStatus).fontSize(11).fontColor('#4E5A6B').width('100%').margin({ bottom: 6 })
            }
            ForEach(this.agentRows, (r: AgentRow) => {
              Row() {
                Circle()
                  .width(14)
                  .height(14)
                  .fill(Color.Transparent)
                  .stroke(this.agentId === r.agent.id && this.activeId === r.hubId ? '#00F0FF' : '#7C8AA0')
                  .strokeWidth(2)
                Image(this.frameworkIcon(r.agent))
                  .width(16)
                  .height(16)
                  .margin({ left: 10 })
                Column() {
                  Row() {
                    Text(this.agentLabelIn(r.hubName, r.agent)).fontSize(14).fontColor('#E6EDF7')
                    Text(r.hubName).fontSize(10).fontColor('#5C6A7D').margin({ left: 6 })
                  }
                  Text(`${r.agent.dir ? r.agent.dir : (r.agent.framework || '')}`)
                    .fontSize(10)
                    .fontColor('#5C6A7D')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .margin({ left: 12 })
                .layoutWeight(1)
                Text(this.isPinned(r) ? '常驻' : 'pin')
                  .fontSize(11)
                  .fontColor(this.isPinned(r) ? '#04222A' : '#8FA3BD')
                  .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                  .backgroundColor(this.isPinned(r) ? '#00E5FF' : '#1B2230')
                  .borderRadius(10)
                  .margin({ left: 8 })
                  .onClick(() => {
                    this.togglePin(r);
                  })
                Text(this.isWake(r) ? '唤醒' : '设唤醒')
                  .fontSize(11)
                  .fontColor(this.isWake(r) ? '#00E5FF' : '#8FA3BD')
                  .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                  .border({ width: 1, color: this.isWake(r) ? '#00E5FF' : '#2A3444' })
                  .borderRadius(10)
                  .margin({ left: 6 })
                  .onClick(() => {
                    this.setWake(`${r.hubId}|${r.agent.id}`, this.agentLabelIn(r.hubName, r.agent));
                  })
                Text(r.hubId === 'local' ? '本地设置' : '编辑')
                  .fontSize(11)
                  .fontColor('#9FB0C7')
                  .padding({ left: 7, right: 4, top: 4, bottom: 4 })
                  .margin({ left: 2 })
                  .onClick(() => {
                    if (r.hubId === 'local') {
                      this.tab = 3;
                    } else {
                      this.startEditAgent(r);
                    }
                  })
              }
              .width('100%')
              .padding(10)
              .backgroundColor('#121722')
              .borderRadius(10)
              .margin({ bottom: 6 })
              .onClick(() => {
                this.pickAgent(r);
              })
            }, (r: AgentRow) => `${r.hubId}|${r.agent.id}|${this.activeId === r.hubId && this.agentId === r.agent.id ? 'c' : ''}|${this.isPinned(r) ? 'p' : ''}|${this.isWake(r) ? 'w' : ''}`)

            Button(this.addOpen ? '收起添加' : '添加 Agent')
              .width('100%')
              .height(40)
              .fontSize(13)
              .backgroundColor(this.addOpen ? '#263244' : '#1E88E5')
              .margin({ top: 8 })
              .onClick(() => {
                this.addOpen = !this.addOpen;
                if (this.addOpen && this.pickHubId.length === 0 && this.hubs.length > 0) {
                  this.pickHubId = this.hubs[0].id;
                }
              })

            if (this.addOpen) {
              Column() {
                Text('选择 Hub').fontSize(12).fontColor('#8FA3BD').width('100%').margin({ bottom: 6 })
                Flex({ wrap: FlexWrap.Wrap }) {
                  ForEach(this.hubs, (h: HubConfig) => {
                    Text(h.name)
                      .fontSize(12)
                      .fontColor(this.pickHubId === h.id ? '#04222A' : '#9FB0C7')
                      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                      .backgroundColor(this.pickHubId === h.id ? '#00E5FF' : '#121722')
                      .borderRadius(14)
                      .margin({ right: 8, bottom: 8 })
                      .onClick(() => {
                        this.pickHubId = h.id;
                        this.pickList = [];
                        this.pickStatus = '';
                      })
                  }, (h: HubConfig) => h.id)
                }
                .width('100%')

                Button(this.pickLoading ? '读取中…' : '从 Hub 获取 Agent 清单')
                  .width('100%')
                  .height(38)
                  .fontSize(13)
                  .backgroundColor('#263244')
                  .enabled(!this.pickLoading)
                  .onClick(() => {
                    this.fetchAgentsForPick();
                  })
                if (this.pickStatus.length > 0) {
                  Text(this.pickStatus).fontSize(11).fontColor('#8FA3BD').width('100%').margin({ top: 6 })
                }
                ForEach(this.pickList, (a: HubAgent) => {
                  Row() {
                    Column() {
                      Text(a.name || a.id).fontSize(13).fontColor('#E6EDF7')
                      Text(`${a.framework || 'claude-code'}${a.dir ? ' · ' + a.dir : ''}`)
                        .fontSize(10).fontColor('#5C6A7D').maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis }).margin({ top: 2 })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                    Button('添加')
                      .height(28)
                      .fontSize(12)
                      .backgroundColor('#00E5FF')
                      .fontColor('#04222A')
                      .onClick(() => {
                        this.addPicked(a);
                      })
                  }
                  .width('100%')
                  .padding({ top: 8, bottom: 8 })
                  .border({ width: { bottom: 1 }, color: '#1B2230' })
                }, (a: HubAgent) => a.id)

                Text('手动添加').fontSize(12).fontColor('#8FA3BD').width('100%').margin({ top: 12, bottom: 4 })
                TextInput({ text: this.manualId, placeholder: 'Agent ID（必填）' })
                  .height(36).fontSize(12).backgroundColor('#121722').fontColor('#E6EDF7')
                  .onChange((v: string) => { this.manualId = v; })
                TextInput({ text: this.manualName, placeholder: '显示名（可选）' })
                  .height(36).fontSize(12).backgroundColor('#121722').fontColor('#E6EDF7').margin({ top: 6 })
                  .onChange((v: string) => { this.manualName = v; })
                TextInput({ text: this.manualCwd, placeholder: '工作目录（可选）' })
                  .height(36).fontSize(12).backgroundColor('#121722').fontColor('#E6EDF7').margin({ top: 6 })
                  .onChange((v: string) => { this.manualCwd = v; })
                Row() {
                  Text('框架').fontSize(12).fontColor('#8FA3BD').layoutWeight(1)
                  Text('Claude')
                    .fontSize(12)
                    .fontColor(this.manualFramework === 'claude-code' ? '#04222A' : '#9FB0C7')
                    .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                    .backgroundColor(this.manualFramework === 'claude-code' ? '#00E5FF' : '#1B2230')
                    .borderRadius(10)
                    .onClick(() => { this.manualFramework = 'claude-code'; })
                  Text('Codex')
                    .fontSize(12)
                    .fontColor(this.manualFramework === 'codex' ? '#04222A' : '#9FB0C7')
                    .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                    .backgroundColor(this.manualFramework === 'codex' ? '#00E5FF' : '#1B2230')
                    .borderRadius(10)
                    .margin({ left: 6 })
                    .onClick(() => { this.manualFramework = 'codex'; })
                }
                .width('100%')
                .margin({ top: 8 })
                Button('添加到手机')
                  .width('100%')
                  .height(38)
                  .fontSize(13)
                  .backgroundColor('#1E88E5')
                  .margin({ top: 8 })
                  .onClick(() => {
                    this.addManual();
                  })
              }
              .width('100%')
              .padding(12)
              .backgroundColor('#0E1420')
              .borderRadius(10)
              .margin({ top: 8 })
            }

            if (this.editKey.length > 0) {
              Column() {
                Text('编辑 Agent').fontSize(13).fontColor('#E6EDF7').width('100%').margin({ bottom: 6 })
                this.field('显示名')
                TextInput({ text: this.editName })
                  .height(40).fontSize(13).backgroundColor('#121722').fontColor('#E6EDF7')
                  .onChange((v: string) => { this.editName = v; })
                this.field('工作目录')
                TextInput({ text: this.editCwd, placeholder: '/Users/xxx/agent' })
                  .height(40).fontSize(13).backgroundColor('#121722').fontColor('#E6EDF7')
                  .onChange((v: string) => { this.editCwd = v; })
                Row() {
                  Text('框架').fontSize(12).fontColor('#8FA3BD').layoutWeight(1)
                  Text('Claude')
                    .fontSize(12)
                    .fontColor(this.editFramework === 'claude-code' ? '#04222A' : '#9FB0C7')
                    .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                    .backgroundColor(this.editFramework === 'claude-code' ? '#00E5FF' : '#1B2230')
                    .borderRadius(10)
                    .onClick(() => { this.editFramework = 'claude-code'; })
                  Text('Codex')
                    .fontSize(12)
                    .fontColor(this.editFramework === 'codex' ? '#04222A' : '#9FB0C7')
                    .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                    .backgroundColor(this.editFramework === 'codex' ? '#00E5FF' : '#1B2230')
                    .borderRadius(10)
                    .margin({ left: 6 })
                    .onClick(() => { this.editFramework = 'codex'; })
                }
                .width('100%')
                .margin({ top: 8 })
                Row() {
                  Button('保存')
                    .layoutWeight(1).height(38).fontSize(13).backgroundColor('#1E88E5')
                    .onClick(() => { this.saveEditAgent(); })
                  Button('移除')
                    .layoutWeight(1).height(38).fontSize(13).backgroundColor('#3A1F27').fontColor('#FF8A9A')
                    .margin({ left: 8 })
                    .onClick(() => {
                      const row = this.rowForKey(this.editKey);
                      if (row) {
                        this.removeSavedAgent(row);
                        this.editKey = '';
                      }
                    })
                  Button('取消')
                    .layoutWeight(1).height(38).fontSize(13).backgroundColor('#263244')
                    .margin({ left: 8 })
                    .onClick(() => { this.editKey = ''; })
                }
                .width('100%')
                .margin({ top: 10 })
              }
              .width('100%')
              .padding(12)
              .backgroundColor('#0E1420')
              .borderRadius(10)
              .margin({ top: 8 })
            }
            Text('只显示你自己添加的 Agent。换 Agent 不会丢历史，历史在各自 Hub 里。')
              .fontSize(11)
              .fontColor('#4E5A6B')
              .width('100%')
              .margin({ top: 12, bottom: 10 })
          }

          if (this.tab === 5) {
            Row() {
              Text('语音识别')
                .fontSize(12)
                .fontColor(this.voiceSubTab === 0 ? '#04110A' : '#9FB0C7')
                .padding({ left: 14, right: 14, top: 7, bottom: 7 })
                .backgroundColor(this.voiceSubTab === 0 ? '#00F0FF' : '#121722')
                .borderRadius(12)
                .margin({ right: 8 })
                .onClick(() => {
                  this.voiceSubTab = 0;
                })
              Text('声纹')
                .fontSize(12)
                .fontColor(this.voiceSubTab === 1 ? '#04110A' : '#9FB0C7')
                .padding({ left: 14, right: 14, top: 7, bottom: 7 })
                .backgroundColor(this.voiceSubTab === 1 ? '#00F0FF' : '#121722')
                .borderRadius(12)
                .onClick(() => {
                  this.voiceSubTab = 1;
                })
            }
            .width('100%')
            .margin({ top: 6, bottom: 10 })

            if (this.voiceSubTab === 0) {
            Text('语音识别（ASR）')
              .fontSize(16)
              .fontColor('#E6EDF7')
              .width('100%')
              .margin({ top: 6 })
            Text('本地识别不出设备；云端流式会把音频发到所选厂商。')
              .fontSize(11)
              .fontColor('#7C8AA0')
              .width('100%')
              .margin({ top: 4, bottom: 10 })
            Row() {
              Button('本地（系统）')
                .layoutWeight(1)
                .height(40)
                .fontSize(13)
                .backgroundColor(this.asrEngine === 'local' ? '#1E88E5' : '#263244')
                .onClick(() => {
                  this.asrEngine = 'local';
                })
              Button('云端（流式）')
                .layoutWeight(1)
                .height(40)
                .fontSize(13)
                .backgroundColor(this.asrEngine === 'cloud' ? '#1E88E5' : '#263244')
                .margin({ left: 10 })
                .onClick(() => {
                  this.asrEngine = 'cloud';
                })
            }
            .width('100%')

            if (this.asrEngine === 'cloud') {
              Column() {
                ForEach(this.asrClouds, (p: AsrCloudProvider) => {
                  Row() {
                    Text(p.id === this.asrActiveId ? '●' : '○')
                      .fontSize(14)
                      .fontColor(p.id === this.asrActiveId ? '#00E5FF'
                        : (asrModelSupported(p) ? '#5C6A7D' : '#3A4352'))
                      .width(22)
                      .onClick(() => {
                        this.selectAsrProvider(p);
                      })
                    Column() {
                      Text(p.name).fontSize(13).fontColor(asrModelSupported(p) ? '#E6EDF7' : '#7C8AA0')
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(`${this.asrKindLabel(p.kind)} · ${p.model}`)
                        .fontSize(10)
                        .fontColor('#7C8AA0')
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .margin({ top: 2 })
                      Text(`${asrModelCategory(p)} · ${p.apiKey.length > 0 ? '已配置 Key' : '未配置 Key'}${asrModelSupported(p) ? '' : ' · 未接入'}`)
                        .fontSize(10)
                        .fontColor(asrModelSupported(p)
                          ? (p.apiKey.length > 0 ? '#4CAF50' : '#FF9F43')
                          : '#FF9F43')
                        .margin({ top: 2 })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                    .onClick(() => {
                      this.selectAsrProvider(p);
                    })
                    Button('测试')
                      .height(28)
                      .fontSize(10)
                      .fontColor('#E6EDF7')
                      .backgroundColor('#263244')
                      .padding({ left: 8, right: 8 })
                      .onClick(() => {
                        this.testAsrProvider(p);
                      })
                    Text('编辑')
                      .fontSize(11)
                      .fontColor('#00E5FF')
                      .padding(6)
                      .onClick(() => {
                        this.editAsrProvider(p);
                      })
                    Text('删除')
                      .fontSize(11)
                      .fontColor('#FF5A6E')
                      .padding(6)
                      .onClick(() => {
                        this.removeAsrProvider(p);
                      })
                  }
                  .width('100%')
                  .padding({ top: 8, bottom: 8 })
                }, (p: AsrCloudProvider) => p.id)

                Row() {
                  Button('+ 豆包')
                    .layoutWeight(1)
                    .height(36)
                    .fontSize(12)
                    .backgroundColor('#263244')
                    .onClick(() => {
                      this.addAsrProvider('doubao');
                    })
                  Button('+ 千问')
                    .layoutWeight(1)
                    .height(36)
                    .fontSize(12)
                    .backgroundColor('#263244')
                    .margin({ left: 8 })
                    .onClick(() => {
                      this.addAsrProvider('qwen');
                    })
                }
                .width('100%')
                .margin({ top: 4, bottom: 6 })

                if (this.asrEditorOpen) {
                  this.field('名称')
                  TextInput({ text: this.asrEditName, placeholder: '例如：豆包 / 千问' })
                    .height(40)
                    .fontSize(12)
                    .backgroundColor('#121722')
                    .fontColor('#E6EDF7')
                    .onChange((v: string) => {
                      this.asrEditName = v;
                    })
                  Row() {
                    Button('豆包')
                      .layoutWeight(1)
                      .height(36)
                      .fontSize(12)
                      .backgroundColor(this.asrEditKind === 'doubao' ? '#1E88E5' : '#263244')
                      .onClick(() => {
                        this.setAsrKind('doubao');
                      })
                    Button('千问')
                      .layoutWeight(1)
                      .height(36)
                      .fontSize(12)
                      .backgroundColor(this.asrEditKind === 'qwen' ? '#1E88E5' : '#263244')
                      .margin({ left: 8 })
                      .onClick(() => {
                        this.setAsrKind('qwen');
                      })
                  }
                  .width('100%')
                  .margin({ top: 6 })

                  this.field('API Key')
                  TextInput({ text: this.asrEditKey, placeholder: '只存在本机，不会进代码库' })
                    .type(InputType.Password)
                    .height(40)
                    .fontSize(12)
                    .backgroundColor('#121722')
                    .fontColor('#E6EDF7')
                    .onChange((v: string) => {
                      this.asrEditKey = v;
                    })

                  this.field('WebSocket 地址')
                  TextInput({ text: this.asrEditEndpoint, placeholder: 'wss://…' })
                    .height(40)
                    .fontSize(11)
                    .backgroundColor('#121722')
                    .fontColor('#E6EDF7')
                    .onChange((v: string) => {
                      this.asrEditEndpoint = v;
                    })

                  this.field('Resource ID（豆包用）')
                  TextInput({ text: this.asrEditResourceId, placeholder: 'volc.seedasr.sauc.duration' })
                    .height(40)
                    .fontSize(11)
                    .backgroundColor('#121722')
                    .fontColor('#E6EDF7')
                    .onChange((v: string) => {
                      this.asrEditResourceId = v;
                    })

                  this.field('模型')
                  TextInput({ text: this.asrEditModel, placeholder: 'bigmodel / qwen-audio-3.1-asr-flash-streaming' })
                    .height(40)
                    .fontSize(11)
                    .backgroundColor('#121722')
                    .fontColor('#E6EDF7')
                    .onChange((v: string) => {
                      this.asrEditModel = v;
                    })

                  this.field('热词（逗号或换行分隔）')
                  TextInput({ text: this.asrEditHotwords, placeholder: '王总, 张伟, ROI, Mate 80 Pro' })
                    .height(40)
                    .fontSize(11)
                    .backgroundColor('#121722')
                    .fontColor('#E6EDF7')
                    .onChange((v: string) => {
                      this.asrEditHotwords = v;
                    })

                  Row() {
                    Button('测试连接')
                      .layoutWeight(1)
                      .height(38)
                      .fontSize(12)
                      .backgroundColor('#263244')
                      .onClick(() => {
                        this.testAsrEdit();
                      })
                    Button('保存')
                      .layoutWeight(1)
                      .height(38)
                      .fontSize(12)
                      .backgroundColor('#1E88E5')
                      .margin({ left: 8 })
                      .onClick(() => {
                        this.saveAsrProvider();
                      })
                    Button('取消')
                      .layoutWeight(1)
                      .height(38)
                      .fontSize(12)
                      .backgroundColor('#263244')
                      .margin({ left: 8 })
                      .onClick(() => {
                        this.cancelAsrEdit();
                      })
                  }
                  .width('100%')
                  .margin({ top: 8 })
                  if (this.asrTestMsg.length > 0) {
                    Text(this.asrTestMsg)
                      .fontSize(11)
                      .fontColor(this.asrTestMsg.indexOf('成功') >= 0 ? '#4CAF50' : '#FF9F43')
                      .width('100%')
                      .margin({ top: 6 })
                  }
                }

                Text('当前可用：豆包流式 ASR（async / 逐包）、豆包准确优先（非流式输出）、千问流式 ASR；非流式 / 实时对话模型暂未接入。')
                  .fontSize(10)
                  .fontColor('#5C6A7D')
                  .width('100%')
                  .margin({ top: 8 })
                Text('Key 只保存在本机设置里，不会写进代码或日志。云端不可用时会自动回退本地。')
                  .fontSize(10)
                  .fontColor('#5C6A7D')
                  .width('100%')
                  .margin({ top: 6 })
              }
              .width('100%')
              .padding(10)
              .backgroundColor('#0E131C')
              .borderRadius(12)
              .margin({ top: 8 })
            }

            Text('语音合成（TTS）')
              .fontSize(14)
              .fontColor('#E6EDF7')
              .width('100%')
              .margin({ top: 18, bottom: 8 })
            Row() {
              Button('系统 TTS')
                .layoutWeight(1)
                .height(40)
                .fontSize(13)
                .backgroundColor(this.ttsProvider === 'system' ? '#1E88E5' : '#263244')
                .onClick(() => {
                  this.ttsProvider = 'system';
                })
              Button('硅基流动')
                .layoutWeight(1)
                .height(40)
                .fontSize(13)
                .backgroundColor(this.ttsProvider === 'siliconflow' ? '#1E88E5' : '#263244')
                .margin({ left: 10 })
                .onClick(() => {
                  this.ttsProvider = 'siliconflow';
                })
            }
            .width('100%')
            if (this.ttsProvider === 'siliconflow') {
              this.field('API URL')
              TextInput({ text: this.sfUrl }).height(40).fontSize(12).backgroundColor('#121722').fontColor('#E6EDF7').onChange((v: string) => {
                this.sfUrl = v;
              })
              this.field('API Key')
              TextInput({ text: this.sfKey }).type(InputType.Password).height(40).fontSize(12).backgroundColor('#121722').fontColor('#E6EDF7').onChange((v: string) => {
                this.sfKey = v;
              })
              this.field('模型')
              TextInput({ text: this.sfModel }).height(40).fontSize(12).backgroundColor('#121722').fontColor('#E6EDF7').onChange((v: string) => {
                this.sfModel = v;
              })
              this.field('音色')
              TextInput({ text: this.sfVoice, placeholder: 'model:voice' }).height(40).fontSize(12).backgroundColor('#121722').fontColor('#E6EDF7').onChange((v: string) => {
                this.sfVoice = v;
              })
            }
            Row() {
              Text('音色').fontSize(11).fontColor('#7C8AA0')
              Blank()
              Text('试听').fontSize(12).fontColor('#00E5FF').onClick(() => {
                this.previewVoice(this.ttsPerson);
              })
            }
            .width('100%')
            .margin({ top: 16, bottom: 6 })
            Row() {
              ForEach([13, 21, 8, 0], (v: number) => {
                Text(v === 13 ? '女声' : (v === 21 ? '男声' : (v === 8 ? '英文' : '默认')))
                  .fontSize(11)
                  .fontColor(this.ttsPerson === v ? '#04110A' : '#9FB0C7')
                  .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                  .backgroundColor(this.ttsPerson === v ? '#00F0FF' : '#121722')
                  .borderRadius(10)
                  .margin({ right: 6 })
                  .onClick(() => {
                    this.previewVoice(v);
                  })
              }, (v: number) => String(v))
            }
            .width('100%')

            Text('当前版本先接系统 TTS；硅基流动字段已留好，接入后会在这里生效。')
              .fontSize(11)
              .fontColor('#4E5A6B')
              .width('100%')
              .margin({ top: 14 })

            Text('语音唤醒').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 18, bottom: 6 })
            Row() {
              Column() {
                Text('启用语音唤醒')
                  .fontSize(13)
                  .fontColor('#E6EDF7')
                Text('待机时说唤醒词自动开始聆听；本地离线检测，音频不上传')
                  .fontSize(10)
                  .fontColor('#7C8AA0')
                  .margin({ top: 2 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.wakeWordEnabled })
                .onChange((v: boolean) => {
                  this.wakeWordEnabled = v;
                  this.persistWakeWord(false);
                })
            }
            .width('100%')
            .padding({ left: 10, right: 10, top: 10, bottom: 10 })
            .backgroundColor('#121722')
            .borderRadius(10)
            .margin({ top: 2 })
            Text('唤醒词（默认：' + DEFAULT_WAKE_WORD + '）')
              .fontSize(11)
              .fontColor('#7C8AA0')
              .width('100%')
              .margin({ top: 10, bottom: 4 })
            TextInput({ text: this.wakeWord, placeholder: DEFAULT_WAKE_WORD })
              .height(40)
              .fontSize(14)
              .fontColor('#E6EDF7')
              .backgroundColor('#121722')
              .borderRadius(10)
              .onChange((v: string) => {
                this.wakeWord = v;
              })
            Text('支持中文，以及词库里的英文单词（英文和中文之间可加空格，如 jarvis 同学）。')
              .fontSize(10)
              .fontColor('#5C6A7D')
              .width('100%')
              .margin({ top: 4 })
            Text('应用唤醒词')
              .fontSize(13)
              .fontColor('#04110A')
              .padding({ left: 14, right: 14, top: 8, bottom: 8 })
              .backgroundColor('#00F0FF')
              .borderRadius(10)
              .margin({ top: 8 })
              .onClick(() => {
                this.persistWakeWord(true);
              })
            Row() {
              Column() {
                Text('唤醒词测试')
                  .fontSize(13)
                  .fontColor('#E6EDF7')
                Text('实时查看唤醒词命中情况')
                  .fontSize(10)
                  .fontColor('#7C8AA0')
                  .margin({ top: 2 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Text('进入')
                .fontSize(11)
                .fontColor('#00F0FF')
            }
            .width('100%')
            .padding({ left: 10, right: 10, top: 10, bottom: 10 })
            .backgroundColor('#121722')
            .borderRadius(10)
            .margin({ top: 12 })
            .onClick(() => {
              router.pushUrl({ url: 'pages/WakeWordTest' });
            })
            Text('只有 App 存活（前台或后台保活）时才检测；播报和对话期间自动暂停。')
              .fontSize(10)
              .fontColor('#5C6A7D')
              .width('100%')
              .margin({ top: 6 })
            }

            if (this.voiceSubTab === 1) {
              Text('声纹识别')
                .fontSize(16)
                .fontColor('#E6EDF7')
                .width('100%')
                .margin({ top: 6 })
              Text('开启后，语音识别结果只有匹配主人声纹才会发给 Agent；阈值越高越严格。')
                .fontSize(11)
                .fontColor('#7C8AA0')
                .width('100%')
                .margin({ top: 4, bottom: 10 })
              Row() {
                Column() {
                  Text('启用声纹识别').fontSize(14).fontColor('#E6EDF7')
                  Text(this.voiceprintEnabled ? '已开启：只允许主人声音触发' : '已关闭：任何人的声音都会触发')
                    .fontSize(11).fontColor('#7C8AA0').margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.voiceprintEnabled })
                  .selectedColor('#00F0FF')
                  .onChange((v: boolean) => {
                    this.voiceprintEnabled = v;
                    this.persistVoiceprint();
                  })
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 10, bottom: 10 })
              .backgroundColor('#121722')
              .borderRadius(10)

              Text('阈值').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 16, bottom: 6 })
              Row() {
                ForEach(['0.40', '0.50', '0.60', '0.70'], (opt: string) => {
                  Text(opt)
                    .fontSize(12)
                    .fontColor(Math.abs(this.voiceprintThreshold - Number(opt)) < 0.001 ? '#04110A' : '#9FB0C7')
                    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                    .backgroundColor(Math.abs(this.voiceprintThreshold - Number(opt)) < 0.001 ? '#00F0FF' : '#121722')
                    .borderRadius(10)
                    .margin({ right: 8 })
                    .onClick(() => {
                      this.voiceprintThreshold = Number(opt);
                      this.persistVoiceprint();
                    })
                }, (opt: string) => opt)
              }
              .width('100%')
              Text(`当前阈值：${this.voiceprintThreshold.toFixed(2)}（默认 0.60）`)
                .fontSize(11)
                .fontColor('#5C6A7D')
                .width('100%')
                .margin({ top: 6 })

              Text('录入 / 测试').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 16, bottom: 6 })
              Row() {
                Column() {
                  Text('声纹录入与测试').fontSize(13).fontColor('#E6EDF7')
                  Text('近 / 中 / 远 / 更远 四个距离模板，独立录入/重录与相似度测试')
                    .fontSize(10).fontColor('#7C8AA0').margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Text('进入').fontSize(11).fontColor('#00F0FF')
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 10, bottom: 10 })
              .backgroundColor('#121722')
              .borderRadius(10)
              .margin({ top: 2 })
              .onClick(() => {
                router.pushUrl({ url: 'pages/VoiceprintTest' });
              })
            }
          }

          if (this.tab === 6) {
            Text('快捷指令（可指定适用 Agent；留空 = 全部）').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 6, bottom: 6 })
            ForEach(this.quickList, (q: QuickAction, i: number) => {
              Column() {
                Row() {
                  Text(q.label).fontSize(13).fontColor('#E6EDF7')
                  Text(q.action).fontSize(11).fontColor('#5C6A7D').margin({ left: 8 }).layoutWeight(1)
                  Text('×').fontSize(16).fontColor('#FF5A6E').padding({ left: 8, right: 4 }).onClick(() => {
                    this.removeQuick(i);
                  })
                }
                .width('100%')
                Text(this.applicableText(q)).fontSize(10).fontColor('#4E5A6B').width('100%').margin({ top: 2 })
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding({ top: 6, bottom: 6 })
            }, (q: QuickAction, i: number) => `${i}-${q.label}`)
            Row() {
              TextInput({ text: this.qaLabel, placeholder: '标签，如 压缩' })
                .layoutWeight(1)
                .height(36)
                .fontSize(12)
                .backgroundColor('#121722')
                .fontColor('#E6EDF7')
                .onChange((v: string) => {
                  this.qaLabel = v;
                })
              TextInput({ text: this.qaAction, placeholder: '/compact 或 中文指令' })
                .layoutWeight(2)
                .height(36)
                .fontSize(11)
                .backgroundColor('#121722')
                .fontColor('#E6EDF7')
                .margin({ left: 8 })
                .onChange((v: string) => {
                  this.qaAction = v;
                })
              Button('添加')
                .height(36)
                .fontSize(12)
                .backgroundColor('#1E88E5')
                .margin({ left: 8 })
                .onClick(() => {
                  this.addQuick();
                })
            }
            .width('100%')
            .margin({ bottom: 6 })
            // 适用 Agent：不选 = 全部
            Text(this.qaAgents.length === 0 ? '适用：全部 Agent（点下面可限制）' : '适用：已选 ' + this.qaAgents.length + ' 个 Agent')
              .fontSize(10)
              .fontColor('#5C6A7D')
              .width('100%')
              .margin({ bottom: 4 })
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.agentRows, (r: AgentRow) => {
                Text(this.agentLabelIn(r.hubName, r.agent))
                  .fontSize(10)
                  .fontColor(this.qaAgents.indexOf(`${r.hubId}|${r.agent.id}`) >= 0 ? '#04222A' : '#9FB0C7')
                  .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                  .backgroundColor(this.qaAgents.indexOf(`${r.hubId}|${r.agent.id}`) >= 0 ? '#00E5FF' : '#1A2230')
                  .borderRadius(9)
                  .margin({ right: 6, bottom: 6 })
                  .onClick(() => {
                    this.toggleQaAgent(`${r.hubId}|${r.agent.id}`);
                  })
              }, (r: AgentRow) => `${r.hubId}|${r.agent.id}`)
            }
            .width('100%')
            .margin({ bottom: 6 })

            Text('显示模式').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 6, bottom: 6 })
            Row() {
              Button('完整')
                .layoutWeight(1)
                .height(38)
                .fontSize(12)
                .backgroundColor(this.displayMode === 'full' ? '#1E88E5' : '#263244')
                .onClick(() => {
                  this.displayMode = 'full';
                })
              Button('适中')
                .layoutWeight(1)
                .height(38)
                .fontSize(12)
                .backgroundColor(this.displayMode === 'medium' ? '#1E88E5' : '#263244')
                .margin({ left: 8 })
                .onClick(() => {
                  this.displayMode = 'medium';
                })
              Button('精简')
                .layoutWeight(1)
                .height(38)
                .fontSize(12)
                .backgroundColor(this.displayMode === 'simple' ? '#1E88E5' : '#263244')
                .margin({ left: 8 })
                .onClick(() => {
                  this.displayMode = 'simple';
                })
            }
            .width('100%')

            Text('权限').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 16, bottom: 6 })
            Row() {
              Button('只读')
                .layoutWeight(1)
                .height(38)
                .fontSize(12)
                .backgroundColor(this.permission === 'read' ? '#1E88E5' : '#263244')
                .onClick(() => {
                  this.setPermission('read');
                })
              Button('自动')
                .layoutWeight(1)
                .height(38)
                .fontSize(12)
                .backgroundColor(this.permission === 'write' && this.approvalMode !== 'yolo' ? '#1E88E5' : '#263244')
                .margin({ left: 8 })
                .onClick(() => {
                  this.setPermission('auto');
                })
              Button('完全')
                .layoutWeight(1)
                .height(38)
                .fontSize(12)
                .backgroundColor(this.approvalMode === 'yolo' ? '#1E88E5' : '#263244')
                .margin({ left: 8 })
                .onClick(() => {
                  this.setPermission('yolo');
                })
            }
            .width('100%')

            Text('思考强度').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 16, bottom: 6 })
            Row() {
              ForEach(['low', 'medium', 'high', 'xhigh', 'max'], (v: string) => {
                Text(v)
                  .fontSize(11)
                  .fontColor(this.effort === v ? '#04110A' : '#9FB0C7')
                  .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                  .backgroundColor(this.effort === v ? '#00F0FF' : '#121722')
                  .borderRadius(10)
                  .margin({ right: 6 })
                  .onClick(() => {
                    this.effort = v;
                  })
              }, (v: string) => v)
            }
            .width('100%')

            Row() {
              Column() {
                Text('自动切备机').fontSize(14).fontColor('#E6EDF7')
                Text('主 Hub 连不上时自动试下一个').fontSize(11).fontColor('#7C8AA0').margin({ top: 2 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.autoFailover })
                .selectedColor('#1E88E5')
                .onChange((v: boolean) => {
                  this.autoFailover = v;
                })
            }
            .width('100%')
            .margin({ top: 18 })

            Row() {
              Column() {
                Text('允许 Agent 操作手机').fontSize(14).fontColor('#E6EDF7')
                Text('回复里带 [[phone:...]] 时执行打开 App、拨号、剪贴板等动作').fontSize(11).fontColor('#7C8AA0').margin({ top: 2 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.allowPhoneActions })
                .selectedColor('#1E88E5')
                .onChange((v: boolean) => {
                  this.allowPhoneActions = v;
                })
            }
            .width('100%')
            .margin({ top: 18 })

            Text('语音麦克风').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 16, bottom: 6 })
            Row() {
              ForEach([['smart', '自动(手机/耳机)'], ['phone', '手机内置'], ['bluetooth', '蓝牙优先']], (item: string[]) => {
                Text(item[1])
                  .fontSize(10)
                  .fontColor(this.micMode === item[0] ? '#04110A' : '#9FB0C7')
                  .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                  .backgroundColor(this.micMode === item[0] ? '#00F0FF' : '#121722')
                  .borderRadius(10)
                  .margin({ right: 5 })
                  .onClick(() => {
                    this.micMode = item[0];
                  })
              }, (item: string[]) => item[0])
            }
            .width('100%')
            Text('自动：蓝牙耳机用耳机麦；车机/HiCar 用手机内置麦；其他用手机麦克风（AEC）')
              .fontSize(10)
              .fontColor('#5C6A7D')
              .width('100%')
              .margin({ top: 6 })

            this.field('静音自动发送（毫秒）')
            Row() {
              ForEach([['1500', '1.5 秒'], ['2500', '2.5 秒'], ['4000', '4 秒']], (item: string[]) => {
                Text(item[1])
                  .fontSize(11)
                  .fontColor(this.silenceMs === item[0] ? '#04110A' : '#9FB0C7')
                  .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                  .backgroundColor(this.silenceMs === item[0] ? '#00F0FF' : '#121722')
                  .borderRadius(10)
                  .margin({ right: 6 })
                  .onClick(() => {
                    this.silenceMs = item[0];
                  })
              }, (item: string[]) => item[0])
            }
            .width('100%')
            .margin({ bottom: 6 })
            TextInput({ text: this.silenceMs }).type(InputType.Number).height(40).fontSize(13).backgroundColor('#121722').fontColor('#E6EDF7').onChange((v: string) => {
              this.silenceMs = v;
            })
          }

          if (this.tab === 7) {
            Column() {
              Text('系统权限')
                .fontSize(16)
                .fontColor('#E6EDF7')
                .width('100%')
                .margin({ top: 6 })
              Text('Jarvis 本身持有系统权限，Agent 只通过窄工具调用；未开启的能力不会暴露。')
                .fontSize(11)
                .fontColor('#7C8AA0')
                .width('100%')
                .margin({ top: 6, bottom: 14 })

              Row() {
                Column() {
                  Text('允许 Jarvis 使用系统权限').fontSize(14).fontColor('#E6EDF7')
                  Text('关闭后模块停止，所有 sys_* 工具返回未开启').fontSize(10).fontColor('#7C8AA0').margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.sysCfg.enabled })
                  .onChange((v: boolean) => { this.setSysEnabled(v); })
              }
              .width('100%')
              .padding(12)
              .backgroundColor('#121722')
              .borderRadius(10)
              .margin({ bottom: 10 })

              Text(`模块：${this.sysStatus.ok ? '运行中' : '未运行'} · hdcd：${this.sysStatus.hdcd ? '已连接' : '未连接'} · 端口：${this.sysStatus.port > 0 ? this.sysStatus.port : '-'}`)
                .fontSize(11)
                .fontColor(this.sysStatus.ok ? '#00FF88' : '#FFB020')
                .width('100%')
                .margin({ bottom: 8 })
              if (this.sysStatus.msg.length > 0) {
                Text(this.sysStatus.msg).fontSize(10).fontColor('#FFB020').width('100%').margin({ bottom: 8 })
              }
              if (this.sysMsg.length > 0) {
                Text(this.sysMsg).fontSize(10).fontColor('#00E5FF').width('100%').margin({ bottom: 8 })
              }

              Row({ space: 8 }) {
                Button('启动').height(34).fontSize(12).layoutWeight(1).enabled(!this.sysBusy)
                  .backgroundColor('#1E88E5').onClick(() => { this.startSysBridge(); })
                Button('停止').height(34).fontSize(12).layoutWeight(1).enabled(!this.sysBusy)
                  .backgroundColor('#263244').onClick(() => { this.stopSysBridge(); })
                Button('重启').height(34).fontSize(12).layoutWeight(1).enabled(!this.sysBusy)
                  .backgroundColor('#263244').onClick(() => { this.restartSysBridge(); })
              }
              .width('100%')
              .margin({ bottom: 8 })
              Button('重新授权 hdcd').height(32).fontSize(12).width('100%')
                .backgroundColor('#263244').margin({ bottom: 16 })
                .onClick(() => { this.reconnectSysHdcd(); })

              Text('能力开关').fontSize(13).fontColor('#E6EDF7').width('100%').margin({ bottom: 6 })
              ForEach(CAPS, (c: SysBridgeCap) => {
                Row() {
                  Column() {
                    Text(c.label).fontSize(14).fontColor('#E6EDF7')
                    Text(c.desc).fontSize(10).fontColor('#7C8AA0').margin({ top: 2 })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  Toggle({ type: ToggleType.Switch, isOn: this.sysCfg.caps[c.key] === true })
                    .onChange((v: boolean) => { this.setSysCap(c.key, v); })
                }
                .width('100%')
                .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .backgroundColor('#121722')
                .borderRadius(10)
                .margin({ bottom: 6 })
              }, (c: SysBridgeCap) => c.key)

              Text('情景').fontSize(13).fontColor('#E6EDF7').width('100%').margin({ top: 8, bottom: 6 })
              Row({ space: 6 }) {
                ForEach(SCENES, (s: string) => {
                  Button(s).height(30).fontSize(11).layoutWeight(1)
                    .backgroundColor('#263244')
                    .onClick(() => { this.applySysScene(s); })
                }, (s: string) => s)
              }
              .width('100%')
              .margin({ bottom: 8 })
              Row({ space: 8 }) {
                Button('全部开').height(30).fontSize(11).layoutWeight(1).backgroundColor('#263244')
                  .onClick(async () => {
                    const ctx = getContext(this) as common.UIAbilityContext;
                    this.sysCfg = SysBridgeStore.setAllCaps(ctx, true);
                    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
                  })
                Button('全部关').height(30).fontSize(11).layoutWeight(1).backgroundColor('#263244')
                  .onClick(async () => {
                    const ctx = getContext(this) as common.UIAbilityContext;
                    this.sysCfg = SysBridgeStore.setAllCaps(ctx, false);
                    this.sysStatus = await SysBridgeClient.status(ctx, 1200);
                  })
              }
              .width('100%')
              .margin({ bottom: 16 })

              Text('最近调用').fontSize(13).fontColor('#E6EDF7').width('100%').margin({ bottom: 6 })
              Text(this.sysAudit.length > 0 ? this.sysAudit : '暂无记录')
                .fontSize(10)
                .fontColor('#7C8AA0')
                .width('100%')
                .lineHeight(15)
                .padding(10)
                .backgroundColor('#121722')
                .borderRadius(10)
                .margin({ bottom: 6 })
              Button('刷新审计').height(30).fontSize(11).width('100%').backgroundColor('#263244')
                .margin({ bottom: 16 })
                .onClick(() => { this.loadSysAudit(); })

              Text('边界')
                .fontSize(13).fontColor('#E6EDF7').width('100%').margin({ bottom: 6 })
              Text('只读公共目录；不写、不安装/卸载、不清数据、不解锁。屏幕操作、强停、日志默认关闭。模块在独立进程运行，崩溃不影响主界面。')
                .fontSize(10).fontColor('#5A6A80').width('100%').lineHeight(16)
                .margin({ bottom: 30 })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }

          if (this.tab === 8) {
            Text('JARVIS 手机版 1.9.7').fontSize(14).fontColor('#E6EDF7').width('100%').margin({ top: 6 })
            Text('纯 ArkTS · Core Speech Kit · dashboard-hub / Workbench 兼容')
              .fontSize(11)
              .fontColor('#7C8AA0')
              .width('100%')
              .margin({ top: 6 })
            Button('开启系统通知')
              .width('100%')
              .height(40)
              .fontSize(13)
              .backgroundColor('#1E88E5')
              .margin({ top: 18 })
              .onClick(async () => {
                const ctx = getContext(this) as common.UIAbilityContext;
                try {
                  const on: boolean = await notificationManager.isNotificationEnabled();
                  if (!on) {
                    await notificationManager.requestEnableNotification(ctx);
                  }
                  const now: boolean = await notificationManager.isNotificationEnabled();
                  if (!now) {
                    await notificationManager.openNotificationSettings(ctx);
                  } else {
                    promptAction.showToast({ message: '系统通知已开启' });
                  }
                } catch (e) {
                  promptAction.showToast({ message: `开启通知失败：${(e as Error).message}` });
                }
              })
            Button('M0 验证页')
              .width('100%')
              .height(40)
              .fontSize(13)
              .backgroundColor('#263244')
              .margin({ top: 10 })
              .onClick(() => {
                router.pushUrl({ url: 'pages/M0' });
              })
            Text('Token / Key 目前存在本机 Preferences，后续接系统凭据库。')
              .fontSize(11)
              .fontColor('#4E5A6B')
              .width('100%')
              .margin({ top: 14, bottom: 30 })
          }
        }
        .width('100%')
        .constraintSize({ minHeight: '100%' })
        .padding({ left: 16, right: 16, bottom: this.safeBottom + 16 })
      }
      .layoutWeight(1)
      .align(Alignment.TopStart)
      .scrollBar(BarState.Auto)
      }
      Row() {
        Blank()
        Text(this.appVersion.length > 0 ? ('v' + this.appVersion) : '')
          .fontSize(10)
          .fontColor('#4E5A6B')
      }
      .width('100%')
      .padding({ right: 6, bottom: 2 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B0D12')
  }
}
