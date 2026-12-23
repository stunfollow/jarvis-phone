// 手机端设置模型。默认值只放非敏感信息，Token 由主人自己在设置页填。
export interface HubConfig {
  id: string;
  name: string;
  baseUrl: string;
  token: string;
  agentId: string;
  agentDir: string; // 自定义 agent 目录；为空时用 agentId
  kind?: string; // 'local' = 内置本地 Hub
}

// 输入框上方的自定义快捷指令：action 语法见 Chat.runQuick
export interface QuickAction {
  label: string;
  action: string; // /斜杠命令 | 普通文本 | new | sessions | settings | agent:<id>
  agents?: string[]; // 适用 Agent（hubId|agentId）；空 = 全部 Agent
}

export type QuickActionMap = Record<string, QuickAction[]>;

export interface SiliconFlowConfig {
  baseUrl: string;
  apiKey: string;
  model: string;
  voice: string;
}

// 云端 ASR 供应商。kind: 'doubao'（火山豆包流式）| 'qwen'（阿里百炼 Qwen-Audio 流式）。
// 多个供应商可同时保存，activeCloudId 指向当前使用的那一个。
export interface AsrCloudProvider {
  id: string;
  name: string;
  kind: string;
  endpoint: string;
  apiKey: string;
  resourceId: string;
  model: string;
  hotwords: string; // 逗号/换行分隔的热词，空 = 不传
}

export interface AsrConfig {
  engine: string; // 'local' = 系统本地识别；'cloud' = 云端流式
  activeCloudId: string;
  clouds: AsrCloudProvider[];
}

// 手机自己添加的 Agent：不从 Hub 自动同步，只存用户手动选中的那几个。
// key 统一为 hubId|agentId，pinnedAgents / wakeAgentId 都引用它。
export interface SavedAgent {
  hubId: string;
  agentId: string;
  name: string;
  framework: string;
  dir: string;
}

export interface AppSettings {
  hubs: HubConfig[];
  activeHubId: string;
  ttsProvider: string; // 'system' | 'siliconflow'
  siliconflow: SiliconFlowConfig;
  silenceMs: number;
  autoFailover: boolean;
  displayMode: string;   // 'full' | 'medium' | 'simple'
  approvalMode: string;  // 'manual' | 'auto' | 'yolo'
  permission: string;    // 'read' | 'write'
  effort: string;        // 'low' | 'medium' | 'high' | 'xhigh' | 'max'
  voiceMode: boolean;    // 全局语音模式：所有 Agent 共用，进入后连续语音对话
  allowPhoneActions: boolean; // 允许 Agent 通过 [[phone:...]] 操作手机
  micMode: string; // 语音麦克风：phone=手机/蓝牙耳机，bluetooth=蓝牙，auto=自动(AEC)
  asr: AsrConfig;  // 语音识别：本地系统识别 / 云端流式（可存多个供应商）
  voiceprintEnabled: boolean; // 启用声纹门控：ASR final 需匹配主人声纹才放行
  voiceprintThreshold: number; // 声纹阈值（cosine），默认 0.60
  wakeWordEnabled: boolean; // 启用语音唤醒（本地 KWS）
  wakeWord: string; // 唤醒词（默认 jarvis同学，可在设置页修改）
  ttsPerson: number;     // 系统 TTS 音色：13=凌霄姗(女) 21=凌霄飞哲(男) 8=英文Laura 0=默认
  agents: SavedAgent[];   // 手机自己添加的 Agent；空 = 一个都不显示
  pinnedAgents: string[]; // 常驻聊天页顶部的 Agent key（hubId|agentId），不限数量，可横向滑动和拖动排序
  wakeAgentId: string;    // 卡片/语音唤醒默认走的 Agent key；空 = 用当前 Hub 的 agentId
  quickActionsByAgent: QuickActionMap; // 快捷指令按 Agent 存
}

export function defaultQuickActions(): QuickAction[] {
  return [
    { label: '新话题', action: 'new' },
    { label: '会话', action: 'sessions' },
    { label: '设置', action: 'settings' },
    { label: '打开 Covis', action: 'agent:covis' }
  ];
}

export function defaultQuickMap(): QuickActionMap {
  const m: QuickActionMap = {};
  m['default'] = defaultQuickActions();
  return m;
}

export function defaultAsrClouds(): AsrCloudProvider[] {
  return [
    {
      id: 'doubao_async',
      name: '豆包 · 流式 2.0（推荐）',
      kind: 'doubao',
      endpoint: 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async',
      apiKey: '',
      resourceId: 'volc.seedasr.sauc.duration',
      model: 'bigmodel_async',
      hotwords: ''
    },
    {
      id: 'doubao_bigmodel',
      name: '豆包 · 流式 2.0（逐包）',
      kind: 'doubao',
      endpoint: 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel',
      apiKey: '',
      resourceId: 'volc.seedasr.sauc.duration',
      model: 'bigmodel',
      hotwords: ''
    },
    {
      id: 'doubao_nostream',
      name: '豆包 · 流式 2.0（准确优先）',
      kind: 'doubao',
      endpoint: 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_nostream',
      apiKey: '',
      resourceId: 'volc.seedasr.sauc.duration',
      model: 'bigmodel_nostream',
      hotwords: ''
    },
    {
      id: 'qwen_streaming',
      name: '千问 · ASR 流式',
      kind: 'qwen',
      endpoint: 'wss://dashscope.aliyuncs.com/api-ws/v1/inference',
      apiKey: '',
      resourceId: '',
      model: 'qwen-audio-3.1-asr-flash-streaming',
      hotwords: ''
    },
    {
      id: 'qwen_asr_flash',
      name: '千问 · ASR 非流式',
      kind: 'qwen',
      endpoint: 'https://dashscope.aliyuncs.com',
      apiKey: '',
      resourceId: '',
      model: 'qwen-audio-3.1-asr-flash',
      hotwords: ''
    },
    {
      id: 'qwen_realtime',
      name: '千问 · Realtime Flash',
      kind: 'qwen',
      endpoint: 'wss://dashscope.aliyuncs.com/api-ws/v1/realtime',
      apiKey: '',
      resourceId: '',
      model: 'qwen-audio-3.1-realtime-flash',
      hotwords: ''
    },
    {
      id: 'qwen_omni',
      name: '千问 · Omni Realtime',
      kind: 'qwen',
      endpoint: 'wss://dashscope.aliyuncs.com/api-ws/v1/realtime',
      apiKey: '',
      resourceId: '',
      model: 'qwen3.8-omni-flash-realtime',
      hotwords: ''
    }
  ];
}

export function asrModelSupported(p: AsrCloudProvider): boolean {
  if (p.kind === 'doubao') {
    return p.model === 'bigmodel' || p.model === 'bigmodel_async' || p.model === 'bigmodel_nostream';
  }
  if (p.kind === 'qwen') {
    return p.model === 'qwen-audio-3.1-asr-flash-streaming';
  }
  return false;
}

export function asrModelCategory(p: AsrCloudProvider): string {
  if (p.kind === 'doubao') {
    return p.model === 'bigmodel_nostream' ? '非流式输出' : '流式 ASR';
  }
  if (p.kind === 'qwen') {
    if (p.model === 'qwen-audio-3.1-asr-flash-streaming') {
      return '流式 ASR';
    }
    if (p.model === 'qwen-audio-3.1-asr-flash') {
      return '非流式 ASR';
    }
    if (p.model === 'qwen-audio-3.1-realtime-flash') {
      return '实时对话';
    }
    if (p.model === 'qwen3.8-omni-flash-realtime') {
      return 'Omni 实时对话';
    }
  }
  return '未知类型';
}

export function defaultAsrConfig(): AsrConfig {
  return {
    engine: 'local',
    activeCloudId: '',
    clouds: defaultAsrClouds()
  };
}

export function defaultSettings(): AppSettings {
  return {
    hubs: [],
    activeHubId: '',
    ttsProvider: 'system',
    siliconflow: {
      baseUrl: 'https://api.siliconflow.cn/v1/audio/speech',
      apiKey: '',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: ''
    },
    // 1.7.6 起默认 2.5 秒：1 秒左右就把「想一下再说」的停顿截成两句话，车里更明显
    silenceMs: 2500,
    autoFailover: false,
    displayMode: 'medium',
    approvalMode: 'auto',
    permission: 'write',
    effort: 'high',
    voiceMode: false,
    allowPhoneActions: true,
    // 自动：认出蓝牙耳机就走耳机麦，否则手机内置麦；不会自动选车机通道
    micMode: 'smart',
    asr: defaultAsrConfig(),
    voiceprintEnabled: true,
    voiceprintThreshold: 0.6,
    wakeWordEnabled: true,
    wakeWord: 'jarvis同学',
    ttsPerson: 13,
    agents: [],
    pinnedAgents: [],
    wakeAgentId: '',
    quickActionsByAgent: defaultQuickMap()
  };
}

export function isLocalHub(h: HubConfig | null): boolean {
  if (!h) { return false; }
  return h.kind === 'local' || h.id === 'local' || (h.baseUrl || '').indexOf('127.0.0.1:15578') >= 0;
}

export function activeAsrCloud(cfg: AsrConfig): AsrCloudProvider | null {
  for (const p of cfg.clouds) {
    if (p.id === cfg.activeCloudId) {
      return p;
    }
  }
  return cfg.clouds.length > 0 ? cfg.clouds[0] : null;
}

function normalizeAsr(raw: AsrConfig | undefined): AsrConfig {
  const base = defaultAsrConfig();
  if (!raw) {
    return base;
  }
  const clouds: AsrCloudProvider[] = [];
  if (Array.isArray(raw.clouds)) {
    for (const p of raw.clouds) {
      if (!p || !p.id) {
        continue;
      }
      const kind: string = p.kind === 'qwen' ? 'qwen' : 'doubao';
      clouds.push({
        id: p.id,
        name: p.name || (kind === 'qwen' ? '千问' : '豆包'),
        kind: kind,
        endpoint: p.endpoint || (kind === 'qwen'
          ? 'wss://dashscope.aliyuncs.com/api-ws/v1/inference'
          : 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async'),
        apiKey: p.apiKey || '',
        resourceId: p.resourceId || (kind === 'qwen' ? '' : 'volc.seedasr.sauc.duration'),
        model: p.model || (kind === 'qwen' ? 'qwen-audio-3.1-asr-flash-streaming' : 'bigmodel'),
        hotwords: p.hotwords || ''
      });
    }
  } else {
    for (const p of base.clouds) {
      clouds.push(p);
    }
  }
  // 2.8.2 早期只有「豆包 / 千问」两个条目；升级到「每家多个模型」时，
  // 把旧 Key 复制到同厂商的各个模型条目，并把当前选中项映射到默认模型。
  let oldOnly: boolean = clouds.length > 0;
  for (const p of clouds) {
    if (p.id !== 'doubao' && p.id !== 'qwen') {
      oldOnly = false;
    }
  }
  let migratedActive: string = '';
  if (oldOnly) {
    const keys: Record<string, string> = {};
    for (const p of clouds) {
      if ((p.apiKey || '').length > 0) {
        keys[p.kind] = p.apiKey;
      }
      if (p.id === raw.activeCloudId) {
        migratedActive = p.kind === 'qwen' ? 'qwen_streaming' : 'doubao_async';
      }
    }
    clouds.splice(0, clouds.length);
    for (const p of defaultAsrClouds()) {
      if (keys[p.kind]) {
        p.apiKey = keys[p.kind];
      }
      clouds.push(p);
    }
  }
  let active: string = migratedActive.length > 0 ? migratedActive : (raw.activeCloudId || '');
  let found: boolean = false;
  for (const p of clouds) {
    if (p.id === active) {
      found = true;
    }
  }
  if (!found) {
    active = '';
  }
  return {
    engine: raw.engine === 'cloud' ? 'cloud' : 'local',
    activeCloudId: active,
    clouds: clouds
  };
}

export function mergeSettings(raw: AppSettings | null): AppSettings {
  const base = defaultSettings();
  if (!raw) {
    return base;
  }
  // 已有安装保留自己的 Hub；新安装默认空白，由用户手动添加
  const hubs = Array.isArray(raw.hubs) ? raw.hubs : [];
  // 内置本地 Hub：Node agent 以 Hub 协议挂进来
  hubs.forEach((h: HubConfig) => { if (h.id === 'local') { h.kind = 'local'; } });
  if (!hubs.some((h: HubConfig) => h.id === 'local')) {
    hubs.push({ id: 'local', name: '本地', baseUrl: 'http://127.0.0.1:15578', token: '',
      agentId: 'fan', agentDir: '', kind: 'local' });
  }
  const firstCloud: HubConfig | undefined = hubs.filter((h: HubConfig) => h.id !== 'local')[0];
  // 快捷指令从「按 Agent 分桶」迁到「一张总表 + agents 适配」
  const map: QuickActionMap = raw.quickActionsByAgent ? raw.quickActionsByAgent : defaultQuickMap();
  const master: QuickAction[] = [];
  if (map['default']) {
    // 有总表就以总表为准，旧的分 Agent 桶不再合并（否则删掉的会复活）
    for (const q of map['default']) {
      master.push({ label: q.label, action: q.action, agents: q.agents ? q.agents.slice() : [] });
    }
  } else {
    for (const key of Object.keys(map)) {
      for (const q of map[key]) {
        const agents: string[] = q.agents ? q.agents.slice() : [];
        if (agents.indexOf(key) < 0) {
          agents.push(key);
        }
        master.push({ label: q.label, action: q.action, agents: agents });
      }
    }
  }
  const migrated: QuickActionMap = {};
  migrated['default'] = master;
  let pinnedAgents: string[] = Array.isArray(raw.pinnedAgents) ? raw.pinnedAgents.slice() : [];
  let wakeAgentId: string = raw.wakeAgentId || '';
  // 本地默认 Agent 从 default 改为 fan
  pinnedAgents = pinnedAgents.map((k: string) => k === 'local|default' ? 'local|fan' : k);
  if (wakeAgentId === 'local|default') { wakeAgentId = 'local|fan'; }
  const fixedAgents: SavedAgent[] = repairSavedAgents(migrateSavedAgents(raw, hubs, pinnedAgents, wakeAgentId), hubs)
    .map((a: SavedAgent) => {
      if (a.hubId !== 'local') { return a; }
      const agentId: string = a.agentId === 'default' ? 'fan' : a.agentId;
      let name: string = a.name;
      if (name === '小饭' || name.indexOf('小范') >= 0) { name = 'fan'; }
      return { hubId: a.hubId, agentId: agentId, name: name, framework: 'local', dir: a.dir };
    });
  return {
    hubs: hubs,
    activeHubId: raw.activeHubId || (firstCloud ? firstCloud.id : ''),
    ttsProvider: raw.ttsProvider || base.ttsProvider,
    siliconflow: raw.siliconflow || base.siliconflow,
    // 0 是合法值（默认音色），不能用 || 当成空值
    silenceMs: typeof raw.silenceMs === 'number' ? raw.silenceMs : base.silenceMs,
    autoFailover: raw.autoFailover === true,
    displayMode: raw.displayMode || base.displayMode,
    approvalMode: raw.approvalMode || base.approvalMode,
    permission: raw.permission || base.permission,
    effort: raw.effort || base.effort,
    voiceMode: raw.voiceMode === true,
    allowPhoneActions: raw.allowPhoneActions !== false,
    micMode: raw.micMode || base.micMode,
    asr: normalizeAsr(raw.asr),
    voiceprintEnabled: raw.voiceprintEnabled !== false,
    voiceprintThreshold: typeof raw.voiceprintThreshold === 'number' ? raw.voiceprintThreshold : base.voiceprintThreshold,
    wakeWordEnabled: raw.wakeWordEnabled !== false,
    wakeWord: (typeof raw.wakeWord === 'string' && raw.wakeWord.trim().length > 0) ? raw.wakeWord.trim() : base.wakeWord,
    ttsPerson: typeof raw.ttsPerson === 'number' ? raw.ttsPerson : base.ttsPerson,
    agents: fixedAgents,
    pinnedAgents: pinnedAgents,
    wakeAgentId: wakeAgentId,
    quickActionsByAgent: migrated
  };
}

// "M1.Jarvis" / "M5.jarvis"：按点号前缀匹配 Hub 的 name 或 id
function hubIdByPrefix(agentId: string, hubs: HubConfig[]): string {
  const dot: number = agentId.indexOf('.');
  if (dot <= 0) {
    return '';
  }
  const prefix: string = agentId.slice(0, dot).toLowerCase();
  for (const h of hubs) {
    if ((h.name || '').toLowerCase() === prefix || (h.id || '').toLowerCase() === prefix) {
      return h.id;
    }
  }
  return '';
}

// 修一次历史迁移：旧版本裸 id 可能被暂时归到了当前 Hub，按名字前缀归位
function repairSavedAgents(list: SavedAgent[], hubs: HubConfig[]): SavedAgent[] {
  const out: SavedAgent[] = [];
  const seen: Set<string> = new Set<string>();
  for (const a of list) {
    const byPrefix: string = hubIdByPrefix(a.agentId, hubs);
    const next: SavedAgent = (byPrefix.length > 0 && byPrefix !== a.hubId)
      ? { hubId: byPrefix, agentId: a.agentId, name: a.name, framework: a.framework, dir: a.dir }
      : a;
    const key: string = `${next.hubId}|${next.agentId}`;
    if (seen.has(key)) {
      continue;
    }
    seen.add(key);
    out.push(next);
  }
  return out;
}

// 老版本没有 agents 字段：把用户明确 pin / 唤醒过的 Agent 迁进来，避免升级后列表突然空了。
// 只迁用户选过的，不主动拉 Hub 清单。
function migrateSavedAgents(raw: AppSettings, hubs: HubConfig[], pinned: string[], wake: string): SavedAgent[] {
  if (Array.isArray(raw.agents)) {
    return raw.agents.filter((a: SavedAgent) => a && a.hubId && a.agentId);
  }
  const out: SavedAgent[] = [];
  const seen: Set<string> = new Set<string>();
  const add = (hubId: string, agentId: string, name: string, framework: string, dir: string): void => {
    if (!hubId || !agentId) {
      return;
    }
    const key: string = `${hubId}|${agentId}`;
    if (seen.has(key)) {
      return;
    }
    seen.add(key);
    out.push({ hubId: hubId, agentId: agentId, name: name || agentId, framework: framework || '', dir: dir || '' });
  };
  const lookupHub = (id: string): HubConfig | null => {
    for (const h of hubs) {
      if (h.id === id) {
        return h;
      }
    }
    return null;
  };
  const addKey = (rawKey: string): void => {
    const bar: number = rawKey.indexOf('|');
    const agentId: string = bar > 0 ? rawKey.slice(bar + 1) : rawKey;
    let hubId: string = bar > 0 ? rawKey.slice(0, bar) : '';
    if (hubId.length === 0) {
      // 旧格式裸 id：先按 "M1.Jarvis" 这种前缀找 Hub，找不到再用当前 Hub
      hubId = hubIdByPrefix(agentId, hubs);
      if (hubId.length === 0) {
        hubId = raw.activeHubId || (hubs.length > 0 ? hubs[0].id : '');
      }
    }
    const h: HubConfig | null = lookupHub(hubId);
    if (!h) {
      return;
    }
    add(h.id, agentId, agentId, '', h.agentId === agentId ? h.agentDir : '');
  };
  for (const key of pinned) {
    addKey(key);
  }
  if (wake) {
    addKey(wake);
  }
  // 当前 Hub 正在用的 Agent 也算用户选过的，否则升级后聊天页会找不到当前身份
  for (const h of hubs) {
    if (h.agentId) {
      add(h.id, h.agentId, h.agentId, '', h.agentDir || '');
    }
  }
  return out;
}

export function savedAgentKey(hubId: string, agentId: string): string {
  return `${hubId}|${agentId}`;
}

// 唤醒 Agent 的显示名（与聊天页 agentLabelIn 规则一致），冷启动时直接由设置推导，不依赖页面先加载
export function wakeLabelOf(s: AppSettings): string {
  const raw: string = (s.wakeAgentId || '').trim();
  if (raw.length === 0) {
    return '';
  }
  const bar: number = raw.indexOf('|');
  const hubId: string = bar > 0 ? raw.slice(0, bar) : '';
  const agentId: string = bar > 0 ? raw.slice(bar + 1) : raw;
  let hub: HubConfig | null = null;
  for (const h of s.hubs) {
    if (h.id === hubId || (bar <= 0 && h.id === s.activeHubId)) {
      hub = h;
      break;
    }
  }
  if (!hub && s.hubs.length > 0) {
    hub = s.hubs[0];
  }
  if (!hub) {
    return '';
  }
  const saved: SavedAgent | null = findSavedAgent(s, hub.id, agentId);
  const name: string = (saved && saved.name) ? saved.name : '';
  if (hub.name === '本地') {
    return name.length > 0 ? name : agentId;
  }
  const uuidLike: boolean = agentId.length > 20 && agentId.indexOf('-') >= 0;
  let label: string = uuidLike && name.length > 0 ? name : agentId;
  if (label.indexOf('.') < 0) {
    label = `${hub.name}.${label}`;
  }
  return label;
}

export function findSavedAgent(s: AppSettings, hubId: string, agentId: string): SavedAgent | null {
  for (const a of s.agents || []) {
    if (a.hubId === hubId && a.agentId === agentId) {
      return a;
    }
  }
  return null;
}

export function savedAgentsForHub(s: AppSettings, hubId: string): SavedAgent[] {
  const out: SavedAgent[] = [];
  for (const a of s.agents || []) {
    if (a.hubId === hubId) {
      out.push(a);
    }
  }
  return out;
}

export function findHub(settings: AppSettings, id: string): HubConfig | null {
  for (const h of settings.hubs) {
    if (h.id === id) {
      return h;
    }
  }
  return settings.hubs.length > 0 ? settings.hubs[0] : null;
}

export function activeHub(settings: AppSettings): HubConfig | null {
  return findHub(settings, settings.activeHubId);
}
