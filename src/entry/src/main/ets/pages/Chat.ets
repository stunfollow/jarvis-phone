// 文字模式：消息列表 + 输入框 + 显示模式 + 权限档位。
// 后端兼容 dashboard-hub 与 Workbench 网关。
import common from '@ohos.app.ability.common';
import router from '@ohos.router';
import bundleManager from '@ohos.bundle.bundleManager';
import promptAction from '@ohos.promptAction';
import picker from '@ohos.file.picker';
import photoAccessHelper from '@ohos.file.photoAccessHelper';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import image from '@ohos.multimedia.image';
import fileUri from '@ohos.file.fileuri';
import { Want, wantConstant } from '@kit.AbilityKit';
import { hubClient, StreamToken, HubMessage, HubConversation, HubFile, HubAgent, NativeSession, HubResult, LocalModelOption, LocalModelInfo } from '../services/HubClient';
import { settingsStore } from '../services/SettingsStore';
import { AppSettings, HubConfig, QuickAction, QuickActionMap, SavedAgent, activeHub, savedAgentsForHub, findSavedAgent, defaultQuickActions, isLocalHub, wakeLabelOf } from '../model/AppSettings';
import { voicePipeline, STATE_IDLE, STATE_LISTENING, STATE_THINKING, STATE_SPEAKING, STATE_ERROR } from '../services/VoicePipeline';
import { updateCards } from '../services/CardBridge';
import { chatBackground, notifyBackgroundDone } from '../services/ChatBackground';
import { publishAppNotification } from '../services/AppNotify';
import { executePhoneCommand, parsePhoneBlock, extractPhoneBlocks, stripPhoneBlocks } from '../services/PhoneActions';
import { piPManager } from '../services/PiPManager';
import { systemBridge } from '../services/SystemBridgeManager';
import { AgentRuntime } from 'agentcore';

// 并行拉 Agent 列表的中间结果（ArkTS 不允许无类型的对象字面量）
interface HubAgentsFetch {
  h: HubConfig;
  list: HubAgent[] | null;
}

function voiceColor(s: string): string {
  if (s === STATE_LISTENING) {
    return '#00FF88';
  }
  if (s === STATE_THINKING) {
    return '#FF8800';
  }
  if (s === STATE_SPEAKING) {
    return '#A78BFA';
  }
  if (s === STATE_ERROR) {
    return '#FF5A6E';
  }
  return '#00F0FF';
}

function voiceLabel(s: string): string {
  if (s === STATE_LISTENING) {
    return '正在听…';
  }
  if (s === STATE_THINKING) {
    return '思考中…';
  }
  if (s === STATE_SPEAKING) {
    return '正在回答…';
  }
  if (s === STATE_ERROR) {
    return '出错了';
  }
  return '';
}

// 消息分块：普通文本 / Markdown 表格 / 终端等宽表格
interface MsgBlock {
  kind: string;
  text: string;
  headers: string[];
  rows: string[][];
  colWidths: number[];
}

function blockWidth(s: string): number {
  let w: number = 0;
  for (let i = 0; i < s.length; i++) {
    w += s.charCodeAt(i) > 255 ? 2 : 1;
  }
  return w;
}

function cleanCell(s: string): string {
  return s.replace(/\*\*/g, '').replace(/`/g, '').replace(/<br\s*\/?>/gi, ' ').replace(/\\\|/g, '|').trim();
}

function makeTextBlock(text: string): MsgBlock {
  const b: MsgBlock = { kind: 'text', text: text, headers: [], rows: [], colWidths: [] };
  return b;
}

function makeMonoBlock(text: string): MsgBlock {
  const b: MsgBlock = { kind: 'mono', text: text, headers: [], rows: [], colWidths: [] };
  return b;
}

function makeTableBlock(headers: string[], rows: string[][]): MsgBlock {
  const widths: number[] = [];
  for (let c = 0; c < headers.length; c++) {
    let maxW: number = blockWidth(headers[c] || '');
    for (const r of rows) {
      if (c < r.length && blockWidth(r[c]) > maxW) {
        maxW = blockWidth(r[c]);
      }
    }
    let w: number = maxW * 7 + 20;
    if (w < 76) {
      w = 76;
    }
    if (w > 220) {
      w = 220;
    }
    widths.push(w);
  }
  const b: MsgBlock = { kind: 'table', text: '', headers: headers, rows: rows, colWidths: widths };
  return b;
}

function splitMdRow(line: string): string[] {
  let t: string = line.trim();
  if (t.startsWith('|')) {
    t = t.slice(1);
  }
  if (t.endsWith('|')) {
    t = t.slice(0, t.length - 1);
  }
  return t.split('|');
}

function isMdTableSep(line: string): boolean {
  const cells: string[] = splitMdRow(line);
  if (cells.length < 2) {
    return false;
  }
  for (const c of cells) {
    if (!/^:?-{2,}:?$/.test(c.trim())) {
      return false;
    }
  }
  return true;
}

function isBoxBorder(line: string): boolean {
  const t: string = line.trim();
  if (t.length === 0) {
    return false;
  }
  if (/^[┌┬┐├┼┤└┴┘─═━╔╦╗╠╬╣╚╩╝║│].*[┐┤┘╗╣╝│]$/.test(t)) {
    return true;
  }
  if (/^\+[-=+]{3,}\+$/.test(t)) {
    return true;
  }
  return false;
}

function isBoxRow(line: string): boolean {
  const t: string = line.trim();
  if (t.length === 0) {
    return false;
  }
  return isBoxBorder(line) || t.indexOf('│') >= 0 || t.indexOf('|') >= 0;
}

function parseMessageBlocks(content: string): MsgBlock[] {
  const out: MsgBlock[] = [];
  const lines: string[] = (content || '').replace(/\r\n/g, '\n').split('\n');
  let textLines: string[] = [];
  const flushText = (): void => {
    if (textLines.length > 0) {
      out.push(makeTextBlock(textLines.join('\n')));
      textLines = [];
    }
  };
  let i: number = 0;
  while (i < lines.length) {
    const line: string = lines[i];
    const trim: string = line.trim();
    // 代码块：按等宽块渲染，保留缩进
    if (trim.startsWith('```') || trim.startsWith('~~~')) {
      const fence: string = trim.slice(0, 3);
      flushText();
      const code: string[] = [];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith(fence)) {
        code.push(lines[i]);
        i++;
      }
      if (i < lines.length) {
        i++;
      }
      out.push(makeMonoBlock(code.join('\n')));
      continue;
    }
    // Markdown 管道表格：表头 + 分隔行 + 数据行
    if (trim.indexOf('|') >= 0 && i + 1 < lines.length && isMdTableSep(lines[i + 1])) {
      flushText();
      const headers: string[] = splitMdRow(line).map((x: string) => cleanCell(x));
      const rows: string[][] = [];
      i += 2;
      while (i < lines.length) {
        const rowLine: string = lines[i].trim();
        if (rowLine.length === 0 || rowLine.indexOf('|') < 0) {
          break;
        }
        if (isMdTableSep(rowLine)) {
          i++;
          continue;
        }
        const cells: string[] = splitMdRow(rowLine).map((x: string) => cleanCell(x));
        while (cells.length < headers.length) {
          cells.push('');
        }
        rows.push(cells.slice(0, headers.length));
        i++;
      }
      out.push(makeTableBlock(headers, rows));
      continue;
    }
    // 终端框线 / ASCII 表格：整块按等宽字体 + 横向滚动
    if (isBoxBorder(line)) {
      flushText();
      const box: string[] = [];
      while (i < lines.length && isBoxRow(lines[i])) {
        box.push(lines[i]);
        i++;
      }
      out.push(makeMonoBlock(box.join('\n')));
      continue;
    }
    textLines.push(line);
    i++;
  }
  flushText();
  if (out.length === 0) {
    out.push(makeTextBlock(''));
  }
  return out;
}

@Component
struct SheetOption {
  label: string = '';
  @Prop active: boolean = false;
  action: () => void = () => {};

  build() {
    Row() {
      Text(this.label).fontSize(15).fontColor(this.active ? '#00F0FF' : '#E6EDF7')
      Blank()
      if (this.active) {
        Text('✓').fontSize(16).fontColor('#00F0FF')
      }
    }
    .width('100%')
    .height(50)
    .padding({ left: 18, right: 18 })
    .onClick(() => {
      this.action();
    })
  }
}

// 圆形图标按钮：图标统一用扁平 SVG，靠 fillColor 着色
@Component
struct IconButton {
  @Prop icon: Resource = $r('app.media.ic_plus');
  @Prop box: number = 38;
  @Prop iconRatio: number = 0.5;
  @Prop tint: string = '#C7D2E0';
  @Prop bg: string = '#151B26';
  action: () => void = () => {};

  build() {
    Stack() {
      Image(this.icon)
        .width(this.box * this.iconRatio)
        .height(this.box * this.iconRatio)
        .fillColor(this.tint)
        .draggable(false)
        .objectFit(ImageFit.Contain)
    }
    .width(this.box)
    .height(this.box)
    .backgroundColor(this.bg)
    .borderRadius(this.box / 2)
    .onClick(() => {
      this.action();
    })
  }
}

// 斜杠命令清单的一行
@Component
struct CmdRow {
  title: string = '';
  desc: string = '';
  icon: Resource = $r('app.media.ic_command');
  action: () => void = () => {};

  build() {
    Row() {
      Stack() {
        Image(this.icon).width(17).height(17).fillColor('#8FA3BD').draggable(false)
      }
      .width(36)
      .height(36)
      .backgroundColor('#1A2130')
      .borderRadius(10)
      Column() {
        Text(this.title).fontSize(15).fontColor('#E9EEF7')
        Text(this.desc).fontSize(11).fontColor('#6B7A90').margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ left: 12 })
      .layoutWeight(1)
    }
    .width('100%')
    .height(58)
    .padding({ left: 14, right: 14 })
    .onClick(() => {
      this.action();
    })
  }
}

// 常驻芯片：跨 Hub 聚合显示，记录它属于哪个 Hub
interface PendingUpload {
  uri: string;
  name: string;
}

interface PinnedRef {
  hubId: string;
  hubName: string;
  agent: HubAgent;
}

// 给桌面大卡片用的 tab 数据
interface PinnedTab {
  label: string;
  hubId: string;
  agentId: string;
}

interface MsgCache {
  title: string;
  messages: HubMessage[];
}

// 每个 Agent 独立的运行状态：切走不打断，切回来直接显示
interface AgentSession {
  key: string;
  hubId: string;
  baseUrl: string;
  hubName: string;
  agentId: string;
  agentName: string;
  convId: string;
  convTitle: string;
  messages: HubMessage[];
  partial: string;
  sending: boolean;
  queue: string[];
  stream: StreamToken | null;
  // 这一轮正在发的原文：回前台对账用，服务端没收到就补发
  pendingText: string;
  // 这一轮请求的幂等 id：失败重试时复用，服务端按它去重，避免重复落库/重复执行
  pendingMsgId: string;
  // SSE 在后台断了：改成轮询等结果，别让 sending 卡死
  streamDead: boolean;
  // 发送失败/超时：保留 pendingText，界面给可见提示和重试入口
  sendFailed: boolean;
}

@Entry
@Component
struct Chat {
  @State @Watch('onMessagesChanged') messages: HubMessage[] = [];
  @State input: string = '';
  @State sending: boolean = false;
  // 正在回答时继续发的 prompt 排队，当前轮结束自动发下一条
  @State queue: string[] = [];
  private escAt: number = 0;
  private advanceTimer: number = -1;
  // 常驻芯片长按拖动排序
  private dragFrom: number = -1;
  private dragOffset: number = 0;
  private dragStartX: number = 0;
  private dragTimer: number = -1;
  private dragMoved: boolean = false;
  // Agent 芯片状态点：working 绿点闪烁，跑完变橙点，点开该 Agent 清除
  @State workingKeys: string[] = [];
  @State doneKeys: string[] = [];
  @State blinkOn: boolean = false;
  private statusTimer: number = -1;
  private lastStatusAt: number = 0;
  // 标题不要每次都拉：同一话题 10 秒内只取一次
  private lastTitleAt: number = 0;
  private lastTitleFor: string = '';
  private outboxTimer: number = -1;
  private blinkTimer: number = -1;
  private prevWorking: Map<string, boolean> = new Map();
  @State partial: string = '';
  @State displayMode: string = 'medium';
  @State appVersion: string = '';
  @State approvalMode: string = 'auto';
  @State permission: string = 'write';
  @State hubName: string = '未配置';
  @StorageLink('convTitle') convTitle: string = '';
  @State agentName: string = '';
  @State currentAgentId: string = '';
  @State showAgents: boolean = false;
  @State nativeSessions: NativeSession[] = [];
  @State quickActions: QuickAction[] = [];
  @State loadingNative: boolean = false;
  // 0=原生会话 1=Workbench
  @State sessTab: number = 0;
  @State agentList: HubAgent[] = [];
  // 常驻在顶部的 Agent（跨 Hub 聚合，不限数量）
  @State pinned: PinnedRef[] = [];
  @State statusLine: string = '';
  // 当前 Agent 有发送失败/超时的消息：显示重试入口
  @State sendRetry: boolean = false;
  @State showDisplay: boolean = false;
  @State showPermission: boolean = false;
  @State showSessions: boolean = false;
  @State showRename: boolean = false;
  @State showEffort: boolean = false;
  @State showModel: boolean = false;
  @State modelOptions: LocalModelOption[] = [];
  @State modelLoading: boolean = false;
  @State showCommands: boolean = false;
  @State showAttach: boolean = false;
  @State showFiles: boolean = false;
  @State inbox: HubFile[] = [];
  @State outbox: HubFile[] = [];
  // Agent 发来的图片解码缓存（outVer 变化时重建 UI）
  private outPix: Map<string, image.PixelMap> = new Map();
  // 文件名对应的 尺寸|时间 指纹：同名文件覆盖后要重新解码
  private outPixSig: Map<string, string> = new Map();
  @State outVer: number = 0;
  @State previewName: string = '';
  @State previewOpen: boolean = false;
  @State previewText: string = '';
  @State fileBusy: string = '';
  @State sessions: HubConversation[] = [];
  @State loadingSessions: boolean = false;
  @State renameText: string = '';
  @State effort: string = 'low';
  @StorageLink('voiceMode') voiceMode: boolean = false;
  @StorageLink('pipActive') pipActive: boolean = false;
  @StorageLink('chatRoot') isRoot: boolean = false;
  @StorageLink('safeTopVp') safeTop: number = 32;
  @StorageLink('safeBottomVp') safeBottom: number = 16;
  @StorageLink('voiceState') @Watch('onVoiceState') voiceState: string = STATE_IDLE;
  // 设置被外部改了（调试参数/设置页保存）：重新读 pin 和快捷指令
  @StorageLink('prefsTick') @Watch('onPrefsTick') prefsTick: number = 0;
  @StorageLink('voicePartial') voicePartial: string = '';
  @StorageLink('voiceUser') voiceUser: string = '';
  @StorageLink('voiceReply') voiceReply: string = '';
  @StorageLink('voiceError') voiceError: string = '';
  // 语音一说完就把这句话落到消息列表：voiceSentSeq 变化即触发
  @StorageLink('voiceSentSeq') @Watch('onVoiceSent') voiceSentSeq: number = 0;
  @StorageLink('voiceSentText') voiceSentText: string = '';
  // 语音里说「新建话题」后，VoicePipeline 写这个通知聊天页切过去
  @StorageLink('voiceConvSeq') @Watch('onVoiceConvSwitch') voiceConvSeq: number = 0;
  @StorageLink('voiceConvId') voiceConvId: string = '';
  // 语音里说「切换到 X」后，VoicePipeline 写这个通知聊天页切 Agent
  @StorageLink('voiceAgentSeq') @Watch('onVoiceAgentSwitch') voiceAgentSeq: number = 0;
  @StorageLink('voiceAgentId') voiceAgentId: string = '';
  private handlingVoiceAgent: boolean = false;
  // 当前音频路线：手机内置/耳机/AEC，语音模式里直接显示，方便判断为什么没声音
  @StorageLink('voiceRoute') voiceRoute: string = '';
  // 已乐观展示、但服务端还没落库的语音输入；拉历史时先别把它冲掉
  private pendingVoiceText: string = '';
  private pendingVoiceAt: number = 0;
  private hub: HubConfig | null = null;
  // 会话 ID 绑定到「Hub + 地址」，换后端不会撞旧 ID
  private convKey(): string {
    // 每个 Agent 记住自己上一次的话题
    return this.hub ? `${this.hub.id}|${this.hub.baseUrl}|${this.hub.agentId}` : 'none';
  }

  private legacyConvKey(): string {
    return this.hub ? `${this.hub.id}|${this.hub.baseUrl}` : 'none';
  }

  private cacheKey(hubId: string, baseUrl: string, convId: string): string {
    return `${hubId}|${baseUrl}|${convId}`;
  }

  private putCache(key: string, title: string, messages: HubMessage[]): void {
    this.msgCache.set(key, { title: title, messages: messages.slice(-80) });
  }

  private sessionKeyOf(hubId: string, baseUrl: string, agentId: string): string {
    return `${hubId}|${baseUrl}|${agentId}`;
  }

  private activeSession(): AgentSession | null {
    if (this.activeKey.length === 0) {
      return null;
    }
    return this.agentSessions.get(this.activeKey) || null;
  }

  // 把当前页面状态写回这个 Agent 的独立 session（切走时调用）
  private saveActiveSession(): void {
    const s: AgentSession | null = this.activeSession();
    if (!s) {
      return;
    }
    s.convId = this.convId;
    s.convTitle = this.convTitle;
    s.agentName = this.agentName;
    s.messages = this.messages;
    s.partial = this.partial;
    s.sending = this.sending;
    s.queue = this.queue;
    s.stream = this.stream;
    s.sendFailed = this.sendRetry;
  }

  private applySession(s: AgentSession): void {
    this.activeKey = s.key;
    this.currentAgentId = s.agentId;
    this.agentName = s.agentName;
    this.convId = s.convId;
    this.convTitle = s.convTitle;
    this.messages = s.messages;
    this.partial = s.partial;
    this.sending = s.sending;
    this.queue = s.queue.slice();
    this.stream = s.stream;
    this.hubName = s.hubName;
    this.sendRetry = s.sendFailed;
  }

  private ensureActiveSession(): AgentSession | null {
    if (!this.hub) {
      return null;
    }
    const key: string = this.sessionKeyOf(this.hub.id, this.hub.baseUrl, this.currentAgentId);
    let s: AgentSession | null = this.agentSessions.get(key) || null;
    if (!s) {
      s = {
        key: key,
        hubId: this.hub.id,
        baseUrl: this.hub.baseUrl,
        hubName: this.hubName,
        agentId: this.currentAgentId,
        agentName: this.agentName,
        convId: this.convId,
        convTitle: this.convTitle,
        messages: this.messages,
        partial: this.partial,
        sending: this.sending,
        queue: this.queue.slice(),
        stream: this.stream,
        pendingText: '',
        pendingMsgId: '',
        streamDead: false,
        sendFailed: false
      };
      this.agentSessions.set(key, s);
    }
    this.activeKey = key;
    return s;
  }
  private convId: string = '';
  // 话题消息缓存：切回去先秒显，再后台刷新
  private msgCache: Map<string, MsgCache> = new Map<string, MsgCache>();
  // 消息分块缓存：按消息文本缓存解析结果，避免每次 build 重复解析表格
  private blockCache: Map<string, MsgBlock[]> = new Map<string, MsgBlock[]>();
  // 多 Agent 并行：每个 Agent 一条独立会话和 SSE
  private agentSessions: Map<string, AgentSession> = new Map<string, AgentSession>();
  private activeKey: string = '';
  private stream: StreamToken | null = null;
  // 2 秒增量轮询：TUI/其它端写入原生 transcript 后，手机聊天页也能跟上
  private pollTimer: number = -1;
  private pollBusy: boolean = false;
  private lastPollSig: string = '';
  // 语音模式下合并刷新的计时器
  private voiceRefreshTimer: number = -1;
  // 进后台的序号（EntryAbility.onBackground 写入）；回前台时变过说明后台过
  @StorageLink('bgTick') bgTick: number = 0;
  private seenBgTick: number = 0;
  // 本地 Agent 启动期间 onPageShow 会先跑；等 token 就绪再发请求，避免 401
  private localWaitTicks: number = 0;
  private scroller: Scroller = new Scroller();
  private pipController: XComponentController = new XComponentController();
  // 长按桌面图标 →「小窗」请求：记已处理的序号，避免重复触发
  private lastPipSeq: number = 0;
  // 是否停在消息最底部：用户手动往上滑后暂停自动跟随，点右下角按钮恢复
  @State private atBottom: boolean = true;
  // 用户停在历史位置时又来了新消息：回到底部按钮点亮提示
  @State private hasNewBelow: boolean = false;
  // 程序自己调 scrollEdge 时，不要被 onScrollStart 当成用户滚动
  private programmaticScroll: boolean = false;
  // 最近一次程序滚动的时间：滚动动画/布局回弹可能晚于标记结束，用时间窗口兜底
  private lastProgScrollAt: number = 0;
  // 还没执行的自动贴底定时器：用户一上手滑动要立刻取消，不然会把列表拽回去
  private scrollTimerA: number = -1;
  private scrollTimerB: number = -1;
  // 用户这次拖动的起点/是否正在拖：用总位移判断，不能拿单次事件位移比阈值
  private userScrolling: boolean = false;
  private userScrollFrom: number = 0;
  private lastScrollY: number = 0;

  async aboutToAppear(): Promise<void> {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVersion = info.versionName;
    } catch (e) { this.appVersion = ''; }
    if (AppStorage.get<boolean>('openSettingsPage') === true) {
      AppStorage.setOrCreate<boolean>('openSettingsPage', false);
      router.pushUrl({ url: 'pages/Settings' });
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    await settingsStore.init(ctx);
    // 语音引擎（ASR/TTS）初始化慢，不阻塞首屏；后台并行预热，用户点麦克风前通常已就绪
    voicePipeline.init(ctx).catch(() => {});
    piPManager.setComponent(this.pipController);
    piPManager.setResumeHandler(() => {
      this.resumeVoiceFromPip();
    });
    piPManager.setPauseHandler(() => {
      if (this.voiceMode) {
        this.toggleVoiceMode();
      }
    });
    piPManager.setToggleHandler(() => {
      if (AppStorage.get<string>('voiceModeKind') === 'text') {
        voicePipeline.textPlayPause();
        return;
      }
      if (!this.voiceMode) {
        this.resumeVoiceFromPip();
        return;
      }
      // 全双工：播放/暂停只暂停/恢复收音，不退出语音模式
      const st: string = AppStorage.get<string>('voiceState') ?? 'idle';
      if (st === 'listening') {
        voicePipeline.cancel();
      } else {
        voicePipeline.ensureVoiceListening();
      }
    });
    piPManager.setPreviousHandler(() => {
      // 文字模式：上一个 = 回全双工；全双工：重新开麦
      if (AppStorage.get<string>('voiceModeKind') === 'text') {
        voicePipeline.exitTextMode();
      } else {
        voicePipeline.ensureVoiceListening();
      }
    });
    piPManager.setNextHandler(() => {
      // 全双工：下一个 = 进文字模式；文字模式：下一个 = 换 Agent
      if (AppStorage.get<string>('voiceModeKind') === 'text') {
        this.switchAgentByStep(1).catch(() => {});
      } else {
        voicePipeline.enterTextMode();
      }
    });
    const s = settingsStore.get();
    this.displayMode = s.displayMode;
    this.approvalMode = s.approvalMode;
    this.permission = s.permission;
    this.effort = s.effort;
    this.voiceMode = s.voiceMode === true;
    this.hub = activeHub(s);
    this.hubName = this.hub ? this.hub.name : '未配置';
    this.quickActions = this.quickFor(s);
    this.currentAgentId = this.hub ? this.hub.agentId : '';
    // 本地 Agent 的 token 是 Node 启动后才生成的；先等它启动，否则首屏请求会 401
    if (this.hub && isLocalHub(this.hub)) {
      const ok: boolean = await AgentRuntime.get().ensureStarted(ctx);
      if (!ok) {
        this.statusLine = '本地 Agent 未启动：' + AgentRuntime.get().lastErr();
      }
    }
    this.loadAgentName();
    this.loadPinned();
    this.startAgentStatus();
    if (!this.hub || (!this.hub.token && !isLocalHub(this.hub))) {
      this.statusLine = '请先到设置里填 Hub Token';
      return;
    }
    this.convId = await settingsStore.getConversationId(this.convKey());
    if (!this.convId) {
      // 兼容旧版本按 hub 存的会话 id
      const legacy = await settingsStore.getConversationId(this.legacyConvKey());
      if (legacy) {
        this.convId = legacy;
        await settingsStore.setConversationId(this.convKey(), legacy);
      }
    }
    if (this.convId) {
      // 标题和消息并行拉，别串行
      this.loadTitle();
      try {
        this.messages = await this.listMessagesRetry(this.hub as HubConfig, this.convId, 3);
        this.scrollBottom();
      } catch (e) {
        // 冷启动时网络（Tailscale）常常还没就绪：别把 timeout 直接甩到界面上，
        // 先显示「连接中…」，由后台小重试和轮询自己恢复
        this.statusLine = '连接中…';
        this.retryHistory(this.convId, 0);
      }
    }
    this.scheduleOutboxRefresh();
    this.startPolling();
    this.consumePipShortcut();
  }

  // 从设置页回来时重新读一遍配置（可能换了 Hub 或 Agent）
  onPageShow(): void {
    // 只有真的进过后台才需要和 Hub 对账（只是跳去设置页回来不算）
    const wasBackgrounded: boolean = this.bgTick > this.seenBgTick;
    this.seenBgTick = this.bgTick;
    const s = settingsStore.get();
    const bootHub: HubConfig | null = activeHub(s);
    const bootToken: string | undefined = AppStorage.get<string>('localAgentToken');
    if (bootHub && isLocalHub(bootHub) && (bootToken === undefined || bootToken.length === 0)) {
      if (this.localWaitTicks < 20) {
        this.localWaitTicks++;
        setTimeout(() => { this.onPageShow(); }, 500);
      } else {
        this.statusLine = '本地 Agent 未启动：' + AgentRuntime.get().lastErr();
      }
      return;
    }
    this.localWaitTicks = 0;
    // 身份要连地址和 Agent 一起比：只比 hub.id 的话，改了 baseUrl/agentId 后
    // 会继续用旧会话 ID 去新地址发消息
    const prevKey: string = this.hub ? `${this.hub.id}|${this.hub.baseUrl}|${this.hub.agentId}` : '';
    this.hub = activeHub(s);
    this.hubName = this.hub ? this.hub.name : '未配置';
    this.displayMode = s.displayMode;
    this.permission = s.permission;
    this.approvalMode = s.approvalMode;
    this.effort = s.effort;
    this.voiceMode = s.voiceMode === true;
    // 选中态跟着当前 Hub 的 agentId 走，别切完就丢高亮
    this.currentAgentId = this.hub ? this.hub.agentId : '';
    this.quickActions = this.quickFor(s);
    const nowKey: string = this.hub ? `${this.hub.id}|${this.hub.baseUrl}|${this.hub.agentId}` : '';
    if (prevKey !== nowKey) {
      // 换了 Hub / 地址 / Agent：清掉旧会话，按新身份恢复它自己的上次会话
      if (this.stream) {
        this.stream.cancel();
        this.stream = null;
      }
      this.sending = false;
      this.partial = '';
      this.queue = [];
      this.messages = [];
      this.convId = '';
      this.convTitle = '';
      this.clearOutbox();
      this.refreshConversation();
    } else if (this.convId) {
      this.loadTitle();
    } else {
      this.loadAgentName();
    }
    this.loadPinned();
    this.startAgentStatus();
    this.startPolling();
    this.reloadMessages().then(() => {
      this.startPolling();
      // 后台待过：SSE 多半已经断了，先按服务端实际情况收尾/补发
      if (wasBackgrounded) {
        this.reconcileSend();
      }
    }).catch(() => {});
    this.consumePendingAction();
    if (this.voiceMode) {
      // 回前台继续语音：列表直接落到最新一条
      this.atBottom = true;
      this.scrollBottom(true);
      voicePipeline.bindConversation(this.hub, this.convId);
      voicePipeline.resumeVoiceMode().catch(() => {});
    }
  }

  onPageHide(): void {
    this.stopPolling();
    this.stopAgentStatus();
    if (this.voiceRefreshTimer >= 0) {
      clearTimeout(this.voiceRefreshTimer);
      this.voiceRefreshTimer = -1;
    }
  }

  // 语音模式开启/关闭
  private async toggleVoiceMode(): Promise<void> {
    const s: AppSettings = settingsStore.get();
    s.voiceMode = !this.voiceMode;
    await settingsStore.save(s);
    this.voiceMode = s.voiceMode;
    AppStorage.setOrCreate<boolean>('voiceMode', s.voiceMode);
    if (s.voiceMode) {
      // 语音模式下消息列表始终贴底
      this.atBottom = true;
      this.scrollBottom(true);
      voicePipeline.bindConversation(this.hub, this.convId);
      await voicePipeline.startListening(false);
    } else {
      voicePipeline.cancel();
      voicePipeline.resetMode();
    }
  }

  // PiP 自带的播放/暂停按钮：恢复连续语音，不用打开 App
  private async resumeVoiceFromPip(): Promise<void> {
    if (!this.voiceMode) {
      await this.toggleVoiceMode();
      return;
    }
    await voicePipeline.ensureVoiceListening();
  }

  // 悬浮脸：打开 PiP + 连续语音；再点关闭并退出语音
  private async togglePiP(): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    if (this.pipActive) {
      await piPManager.close();
      voicePipeline.resetMode();
      if (this.voiceMode) {
        await this.toggleVoiceMode();
      }
      return;
    }
    voicePipeline.resetMode();
    const ok: boolean = await piPManager.open(ctx);
    if (!ok) {
      promptAction.showToast({ message: 'PiP 打开失败' });
      return;
    }
    this.syncCardContext();
    this.syncPiPContext();
    systemBridge.ensureStarted(ctx).catch(() => {});
    if (!this.voiceMode) {
      await this.toggleVoiceMode();
    } else {
      await voicePipeline.ensureVoiceListening();
    }
  }

  // 桌面长按图标 →「小窗」：页面就绪后打开 PiP，再把整页退到后台，只留悬浮脸
  private consumePipShortcut(): void {
    const seq: number = AppStorage.get<number>('pipOpenSeq') ?? 0;
    if (seq <= this.lastPipSeq) {
      return;
    }
    this.lastPipSeq = seq;
    AppStorage.setOrCreate<number>('pipOpenSeq', 0);
    setTimeout(() => {
      this.openPipFromShortcut();
    }, 300);
  }

  private async openPipFromShortcut(): Promise<void> {
    if (!this.pipActive) {
      const ctx = getContext(this) as common.UIAbilityContext;
      voicePipeline.resetMode();
      const ok: boolean = await piPManager.open(ctx);
      if (!ok) {
        promptAction.showToast({ message: '小窗打开失败' });
        return;
      }
      this.syncCardContext();
      this.syncPiPContext();
      systemBridge.ensureStarted(ctx).catch(() => {});
    }
    if (!this.voiceMode) {
      await this.toggleVoiceMode();
    } else {
      await voicePipeline.ensureVoiceListening();
    }
    // 用户要的就是悬浮小窗：稍等 PiP 稳定后把整页退到后台
    await new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, 900);
    });
    try {
      await (getContext(this) as common.UIAbilityContext).moveAbilityToBackground();
    } catch (e) {
      // 退后台失败就停在页面上，不影响小窗
    }
  }

  private async refreshAll(): Promise<void> {
    promptAction.showToast({ message: '刷新中…' });
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await settingsStore.init(ctx);
      const s: AppSettings = settingsStore.get();
      const hub: HubConfig | null = activeHub(s);
      this.hub = hub;
      this.hubName = hub ? hub.name : '未配置';
      if (!hub || (!hub.token && !isLocalHub(hub))) {
        this.statusLine = '请先到设置里填 Hub Token';
        return;
      }
      this.displayMode = s.displayMode;
      this.approvalMode = s.approvalMode;
      this.permission = s.permission;
      this.effort = s.effort;
    this.voiceMode = s.voiceMode === true;
      this.quickActions = this.quickFor(s);
      let health: HubResult = await hubClient.health(hub);
      if (!health.ok) {
        // 直连/Tailscale 偶发抖动：再试一次，别一次超时就报错
        health = await hubClient.health(hub);
      }
      // 当前会话按最新的 Agent 重新取一次 ID 和内容（reloadMessages 会校验会话是否还在）
      this.currentAgentId = hub.agentId;
      this.loadAgentName();
      this.loadPinned();
      await this.reloadMessages();
      this.syncCardContext();
      AppStorage.setOrCreate<number>('prefsTick', Date.now());
      if (health.ok) {
        this.statusLine = '';
      } else {
        const low: string = health.body.toLowerCase();
        this.statusLine = (low.indexOf('timeout') >= 0 || health.body.indexOf('超时') >= 0)
          ? '连接超时（已重试），本地已刷新'
          : `连接失败 ${health.status}${health.body.length > 0 ? ' · ' + health.body.slice(0, 60) : ''}`;
      }
      promptAction.showToast({ message: health.ok ? `已刷新 · ${health.elapsedMs}ms` : '连接超时，本地已刷新' });
    } catch (e) {
      this.statusLine = `刷新失败：${(e as Error).message}`;
    }
  }

  // 换 Hub 后按新的会话 key 找回会话
  private async refreshConversation(): Promise<void> {    if (!this.hub) {
      return;
    }
    const id = await settingsStore.getConversationId(this.convKey());
    if (id) {
      this.convId = id;
      this.reloadMessages();
    } else {
      this.loadAgentName();
    }
  }

  // 从终端页点图标回来时，顺带把对应的面板打开
  private async consumePendingAction(): Promise<void> {
    const action: string = AppStorage.get<string>('pendingChatAction') || '';
    if (action.length === 0) {
      return;
    }
    AppStorage.setOrCreate<string>('pendingChatAction', '');
    if (action === 'sessions') {
      this.loadSessions();
    } else if (action === 'display') {
      this.showDisplay = true;
    } else if (action === 'permission') {
      this.showPermission = true;
    } else if (action === 'settings') {
      router.pushUrl({ url: 'pages/Settings' });
    } else if (action === 'new') {
      await this.newSession();
    } else if (action === 'rename') {
      // 从终端页返回触发：用当前话题名初始化，别带上次残留
      this.renameText = this.convTitle;
      this.showRename = true;
    } else if (action.indexOf('agent:') === 0) {
      const raw: string = action.slice(6);
      const bar: number = raw.indexOf('|');
      if (bar > 0) {
        // 跨 Hub 芯片：hubId|agentId
        const hubId: string = raw.slice(0, bar);
        const agentId: string = raw.slice(bar + 1);
        await this.loadPinned();
        let hit: boolean = false;
        for (const r of this.pinned) {
          if (r.hubId === hubId && r.agent.id === agentId) {
            await this.switchToRef(r);
            hit = true;
            break;
          }
        }
        if (!hit) {
          const st = settingsStore.get();
          for (const h of st.hubs) {
            if (h.id === hubId) {
              st.activeHubId = h.id;
              h.agentId = agentId;
              await settingsStore.save(st);
              this.hub = activeHub(settingsStore.get());
              this.hubName = this.hub ? this.hub.name : this.hubName;
              this.currentAgentId = agentId;
              await this.loadPinned();
              await this.reloadMessages();
              break;
            }
          }
        }
      } else {
        const id: string = raw;
        await this.loadPinned();
        for (const a of this.agentList) {
          if (a.id === id) {
            await this.switchAgentQuick(a);
            break;
          }
        }
      }
    }
  }

  aboutToDisappear(): void {
    this.stopPolling();
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
  }

  // 设置被外部改了：重新拉 pin 和快捷指令
  private onPrefsTick(): void {
    const s = settingsStore.get();
    this.quickActions = this.quickFor(s);
    this.loadPinned();
  }

  // 语音里切了 Agent：聊天页跟着切，避免回前台还显示旧 Agent
  private onVoiceAgentSwitch(): void {
    const id: string = this.voiceAgentId;
    if (id.length === 0 || id === this.currentAgentId || !this.hub || this.handlingVoiceAgent) {
      return;
    }
    this.handlingVoiceAgent = true;
    const st: AppSettings = settingsStore.get();
    const saved: SavedAgent[] = savedAgentsForHub(st, this.hub.id);
    let name: string = id;
    for (const s of saved) {
      if (s.agentId === id) {
        name = s.name || id;
        break;
      }
    }
    const a: HubAgent = { id: id, name: name, framework: 'local', dir: '', online: true };
    this.switchAgent(a).catch(() => {}).finally(() => {
      this.handlingVoiceAgent = false;
    });
  }

  // 语音指令新建了话题：UI 立刻切过去，清空消息并重新拉新话题
  private onVoiceConvSwitch(): void {    const id: string = this.voiceConvId;
    if (id.length === 0 || id === this.convId) {
      return;
    }
    const s: AppSettings = settingsStore.get();
    const hub: HubConfig | null = activeHub(s);
    if (hub) {
      this.hub = hub;
      this.hubName = hub.name;
      this.currentAgentId = hub.agentId;
    }
    this.stopPolling();
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
    this.sending = false;
    this.partial = '';
    this.queue = [];
    this.convId = id;
    this.convTitle = AppStorage.get<string>('convTitle') ?? '';
    this.messages = [];
    this.clearOutbox();
    const sess: AgentSession | null = this.ensureActiveSession();
    if (sess) {
      sess.convId = id;
      sess.messages = [];
      sess.convTitle = this.convTitle;
      sess.sending = false;
      sess.partial = '';
      sess.stream = null;
      sess.pendingText = '';
      sess.streamDead = false;
    }
    this.atBottom = true;
    this.scrollBottom(true);
    this.reloadMessages().then(() => {
      this.startPolling();
    }).catch(() => {});
    this.loadAgentName();
    // 让语音管线跟着切到新话题
    this.syncCardContext();
  }

  // 语音说完、准备发给 Agent 的瞬间：先把「我」这句话放进消息列表，
  // 然后再显示思考中。服务端落库前的轮询/刷新不要把它冲掉。
  private onVoiceSent(): void {
    if (!this.voiceMode) {
      return;
    }
    const t: string = (this.voiceSentText || '').trim();
    if (t.length === 0) {
      return;
    }
    this.pendingVoiceText = t;
    this.pendingVoiceAt = Date.now();
    const last: HubMessage | null = this.messages.length > 0 ? this.messages[this.messages.length - 1] : null;
    if (last && last.role === 'user' && (last.content || '').trim() === t) {
      return;
    }
    const msg: HubMessage = {
      id: `v${Date.now()}`,
      role: 'user',
      content: t,
      ts: Date.now()
    };
    this.messages = this.messages.concat([msg]);
    const cur: AgentSession | null = this.activeSession();
    if (cur) {
      cur.messages = this.messages;
    }
    this.atBottom = true;
    this.scrollBottom(true);
  }

  // 语音轮次结束后刷新消息，让聊天区看到刚才的语音问答
  private onVoiceState(prop: string): void {
    if (this.voiceMode) {
      // 语音模式：状态每变一次就补拉消息；是否跟随底部由 atBottom 决定，
      // 用户上翻查看历史时不能把他拽回底部
      this.scheduleVoiceRefresh();
      return;
    }
    if (this.voiceState === STATE_IDLE || this.voiceState === STATE_ERROR) {
      this.reloadMessages();
    }
  }

  // 语音状态变化很密（听→想→说→听），合并成一次请求
  private scheduleVoiceRefresh(): void {
    if (this.voiceRefreshTimer >= 0) {
      return;
    }
    this.voiceRefreshTimer = setTimeout(() => {
      this.voiceRefreshTimer = -1;
      this.refreshMessagesNow();
    }, 300);
  }

  private refreshMessagesNow(): void {
    const hub: HubConfig | null = this.hub;
    const id: string = this.convId;
    // 本地 Hub 的 token 为空；这里必须放行 isLocalHub，否则连续语音只显示用户 prompt。
    if (!hub || (!hub.token && !isLocalHub(hub)) || id.length === 0) {
      return;
    }
    hubClient.listMessages(hub, id).then((all: HubMessage[]) => {
      if (this.convId !== id) {
        return;
      }
      if (all.length === 0 && this.messages.length > 0) {
        return;
      }
      if (this.keepPendingVoice(all)) {
        return;
      }
      this.messages = all;
      const cur: AgentSession | null = this.activeSession();
      if (cur && cur.convId === id) {
        cur.messages = all;
      }
      if (!this.atBottom) {
        this.hasNewBelow = true;
      }
      // 只有本来就在底部才跟随；用户上翻查看历史时保持当前位置
      this.followBottom();
    }).catch(() => {});
  }

  // 服务端列表里还没有我刚说的那句：先保留本地乐观展示，别把它冲掉。
  // 超过 10 秒还没落库就不再等（避免发送失败时永远拦着刷新）。
  private keepPendingVoice(all: HubMessage[]): boolean {
    if (this.pendingVoiceText.length === 0) {
      return false;
    }
    if (Date.now() - this.pendingVoiceAt > 10000) {
      this.pendingVoiceText = '';
      return false;
    }
    for (const m of all) {
      if (m.role === 'user' && (m.content || '').trim() === this.pendingVoiceText) {
        this.pendingVoiceText = '';
        return false;
      }
    }
    return true;
  }

  // 顶栏点 Agent 名：只列手机里自己添加过的 Agent
  private async openAgentSheet(): Promise<void> {
    if (!this.hub) {
      return;
    }
    const st: AppSettings = settingsStore.get();
    const list: HubAgent[] = [];
    for (const a of savedAgentsForHub(st, this.hub.id)) {
      list.push(this.toHubAgent(a));
    }
    this.agentList = list;
    if (this.agentList.length === 0) {
      promptAction.showToast({ message: '还没有添加 Agent，先到设置里加一个' });
      return;
    }
    this.showAgents = true;
  }

  private toHubAgent(a: SavedAgent): HubAgent {
    return {
      id: a.agentId,
      name: a.name || a.agentId,
      framework: a.framework,
      dir: a.dir,
      online: true
    };
  }

  private async switchAgent(a: HubAgent): Promise<void> {
    this.showAgents = false;
    this.lastStatusAt = 0;
    this.refreshAgentStatus();
    if (!this.hub) {
      return;
    }
    // 先把旧 Agent 的页面状态存起来（partial/stream/queue 都还在跑）
    this.saveActiveSession();
    const st = settingsStore.get();
    for (const h of st.hubs) {
      if (h.id === this.hub.id) {
        h.agentId = a.id;
        h.agentDir = '';
      }
    }
    await settingsStore.save(st);
    const hub: HubConfig = this.hub;
    hub.agentId = a.id;
    hub.agentDir = '';
    this.agentName = a.name;
    this.currentAgentId = a.id;
    this.syncCardContext();

    // 快速路径：内存里已有该 Agent 的状态就直接秒切，不再拉会话列表
    const key: string = this.sessionKeyOf(hub.id, hub.baseUrl, a.id);
    const existing: AgentSession | undefined = this.agentSessions.get(key);
    if (existing) {
      this.applySession(existing);
      this.clearOutbox();
      this.statusLine = '';
      this.scrollBottom();
      this.startPolling();
      this.syncCardContext();
      return;
    }
    // 其次用它上一次绑定的话题直接加载，避免 listConversations 全量扫描
    const savedConvId: string = await settingsStore.getConversationId(key);
    if (savedConvId.length > 0) {
      const sess: AgentSession = {
        key: key,
        hubId: hub.id,
        baseUrl: hub.baseUrl,
        hubName: hub.name,
        agentId: a.id,
        agentName: a.name,
        convId: savedConvId,
        convTitle: '',
        messages: [],
        partial: '',
        sending: false,
        queue: [],
        stream: null,
        pendingText: '',
        pendingMsgId: '',
        streamDead: false,
        sendFailed: false
      };
      this.agentSessions.set(key, sess);
      this.applySession(sess);
      this.clearOutbox();
      this.statusLine = '';
      const cached: MsgCache | undefined = this.msgCache.get(this.cacheKey(hub.id, hub.baseUrl, savedConvId));
      if (cached) {
        this.messages = cached.messages;
        this.convTitle = cached.title || '';
        sess.messages = this.messages;
        sess.convTitle = this.convTitle;
        this.scrollBottom();
      }
      this.openConversationFast(hub, savedConvId, this.convTitle).catch(() => {});
      this.startPolling();
      this.syncCardContext();
      return;
    }
    // 没有绑定过话题：才需要拉列表找它最近一条
    await this.openLastForAgent(a.id);
  }

  // 小窗「下切」：在当前 Hub 已保存的 Agent 里循环切下一个。
  // 只有一个 Agent 时明确提示，不静默。
  private async switchAgentByStep(step: number): Promise<void> {
    if (!this.hub) {
      return;
    }
    const st: AppSettings = settingsStore.get();
    const saved: SavedAgent[] = savedAgentsForHub(st, this.hub.id);
    if (saved.length <= 1) {
      voicePipeline.announce('当前只有一个 Agent');
      return;
    }
    let idx: number = -1;
    for (let i = 0; i < saved.length; i++) {
      if (saved[i].agentId === this.hub.agentId) {
        idx = i;
        break;
      }
    }
    if (idx < 0) {
      idx = 0;
    }
    const next: SavedAgent = saved[(idx + step + saved.length) % saved.length];
    if (!next || next.agentId === this.hub.agentId) {
      voicePipeline.announce('当前只有一个 Agent');
      return;
    }
    // 切 Agent 前停掉当前这轮收音/播报，避免半句话发给旧 Agent
    voicePipeline.cancel();
    AppStorage.setOrCreate<string>('voiceUser', '');
    AppStorage.setOrCreate<string>('voicePartial', '');
    AppStorage.setOrCreate<string>('voiceReply', '');
    const a: HubAgent = {
      id: next.agentId,
      name: next.name || next.agentId,
      framework: 'local',
      dir: '',
      online: true
    };
    const label: string = this.agentLabelIn(this.hubName, a);
    voicePipeline.announce(`已切换到${label}`);
    await this.switchAgent(a);
    voicePipeline.bindConversation(this.hub, this.convId);
    this.syncPiPContext();
    piPManager.update();
  }

  // 切 Agent 默认进它上一次的话题；没有才新建
  // 当前 Agent 的快捷指令；没配过就用 default
  private quickFor(s: AppSettings): QuickAction[] {
    // 一张总表，按 agents 适配当前 Agent；agents 为空 = 全部 Agent 可用
    const map: QuickActionMap = s.quickActionsByAgent || {};
    const master: QuickAction[] = map['default'] || [];
    if (!this.hub) {
      return master;
    }
    const key: string = `${this.hub.id}|${this.hub.agentId}`;
    const out: QuickAction[] = [];
    for (const q of master) {
      const list: string[] = q.agents || [];
      if (list.length === 0 || list.indexOf(key) >= 0 || list.indexOf(this.hub.agentId) >= 0) {
        out.push(q);
      }
    }
    return out;
  }

  // 输入框上方的自定义快捷指令
  private async runQuick(action: string): Promise<void> {
    if (action === 'new') {
      await this.newSession();
    } else if (action === 'sessions') {
      await this.loadSessions();
    } else if (action === 'settings') {
      router.pushUrl({ url: 'pages/Settings' });
    } else if (action.indexOf('agent:') === 0) {
      const id: string = action.slice(6);
      await this.loadPinned();
      for (const a of this.agentList) {
        if (a.id === id) {
          await this.switchAgentQuick(a);
          return;
        }
      }
      promptAction.showToast({ message: '没找到这个 Agent' });
    } else if (action.indexOf('send:') === 0) {
      this.input = action.slice(5);
      await this.send();
    } else if (action.charAt(0) === '/') {
      // 直接当斜杠命令发出去（/compact、/new …）
      this.input = action;
      await this.send();
    } else {
      // 普通中文指令：当一条消息发出去
      this.input = action;
      await this.send();
    }
  }

  private async openLastForAgent(agentId: string): Promise<void> {
    if (!this.hub) {
      return;
    }
    try {
      const list: HubConversation[] = await hubClient.listConversations(this.hub);
      let latest: HubConversation | null = null;
      for (const c of list) {
        if (c.agentId && c.agentId !== agentId) {
          continue;
        }
        if (latest === null || (c.updatedAt || '') > (latest.updatedAt || '')) {
          latest = c;
        }
      }
      if (latest !== null) {
        await this.switchSession(latest);
        promptAction.showToast({ message: '已切到上一次的话题' });
        return;
      }
    } catch (e) {
      // 读不到就退回新建
    }
    await this.newSession();
  }

  // 常驻 Agent：优先用设置里 pin 的；没 pin 就取 hub 上前 4 个
  // 切到 TUI：同一会话换成终端运行时，手机里打开 xterm 页面
  private async openTerminal(): Promise<void> {
    if (!this.hub || (!this.hub.token && !isLocalHub(this.hub))) {
      promptAction.showToast({ message: '先配置 Hub' });
      return;
    }
    if (!this.convId) {
      // 还没有话题时直接进 TUI：先建一个，别让用户必须先说一句话
      if (!await this.ensureConversation()) {
        return;
      }
    }
    try {
      this.statusLine = '切换终端…';
      if (this.stream) {
        this.stream.cancel();
        this.stream = null;
      }
      // 会话可能已经在别处删掉（或后端重启后不存在）：先确认还在，
      // 不在就原地新建一个，免得 TUI 一直连到死终端报「no terminal」
      try {
        const list: HubConversation[] = await hubClient.listConversations(this.hub);
        let alive: boolean = false;
        for (const c of list) {
          if (c.id === this.convId) {
            alive = true;
            break;
          }
        }
        if (!alive) {
          const title = this.phoneTitle('话题');
          const conv: HubConversation = await hubClient.createConversation(this.hub, title, this.currentAgentId);
          this.convId = conv.id;
          this.convTitle = conv.title || title;
          await settingsStore.setConversationId(this.convKey(), conv.id);
        }
      } catch (e2) {
        // 列表拉不到就按原会话继续，不阻塞进终端
      }
      // 进 TUI 前先停掉聊天 worker，避免 Claude/Codex 同一个原生会话被两个 writer 占用
      await hubClient.stop(this.hub, this.convId).catch(() => {});
      // TUI 的 effort 也按手机设置落盘（Claude Code 默认 high）
      await hubClient.patchConversation(this.hub, this.convId, { 'effort': this.effort }).catch(() => {});
      await hubClient.switchRuntime(this.hub, this.convId, 'terminal');
      // 记住这个 Agent 上次用的是 TUI，下次冷启动直接回到这里
      await settingsStore.setMode(this.convKey(), 'terminal');
      this.statusLine = '';
      this.stopPolling();
      router.pushUrl({
        url: 'pages/Terminal',
        params: { convId: this.convId, title: this.convTitle, agentId: this.currentAgentId }
      });
    } catch (e) {
      this.statusLine = `切换终端失败：${(e as Error).message}`;
    }
  }

  private refKey(r: PinnedRef): string {
    return `${r.hubId}|${r.agent.id}`;
  }

  // 本 App 正在跑这个 Agent 的一轮（切换 Agent 后旧会话的流仍在跑）：不用等服务端轮询
  private isRefLocalSending(r: PinnedRef): boolean {
    for (const s of this.agentSessions.values()) {
      if (s.hubId === r.hubId && s.agentId === r.agent.id && s.sending) {
        return true;
      }
    }
    return false;
  }

  private isRefWorking(r: PinnedRef): boolean {
    if (r.agent.online === false) {
      return false;
    }
    if (this.workingKeys.indexOf(this.refKey(r)) >= 0) {
      return true;
    }
    if (this.isRefLocalSending(r)) {
      return true;
    }
    // 当前 Agent 正在发消息：不用等轮询
    return this.isRefCurrent(r) && this.sending;
  }

  private newClientMsgId(): string {
    return `c${Date.now().toString(36)}-${Math.floor(Math.random() * 1000000).toString(36)}`;
  }

  // 闪烁计时器按「有没有任何 Agent 在工作中」开关，包括本 App 正在跑但已切走的会话
  private syncBlink(): void {
    let active: boolean = this.workingKeys.length > 0;
    if (!active) {
      for (const s of this.agentSessions.values()) {
        if (s.sending) {
          active = true;
          break;
        }
      }
    }
    this.updateBlink(active);
  }

  // 按 id / 别名 / 名字把服务端 Agent 对到 pin 的 Agent 上（旧保存的 id 可能和服务端当前 id 不一致）
  private findAgentForRef(list: HubAgent[], r: PinnedRef): HubAgent | null {
    const id: string = r.agent.id;
    const name: string = r.agent.name || id;
    for (const a of list) {
      if (a.id === id) {
        return a;
      }
    }
    for (const a of list) {
      if (a.aliases && (a.aliases.indexOf(id) >= 0 || a.aliases.indexOf(name) >= 0)) {
        return a;
      }
      if (a.name && (a.name === id || a.name === name)) {
        return a;
      }
    }
    return null;
  }

  private isRefDone(r: PinnedRef): boolean {
    return this.doneKeys.indexOf(this.refKey(r)) >= 0;
  }

  private clearDone(r: PinnedRef): void {
    const key: string = this.refKey(r);
    const i: number = this.doneKeys.indexOf(key);
    if (i >= 0) {
      const arr: string[] = this.doneKeys.slice();
      arr.splice(i, 1);
      this.doneKeys = arr;
    }
  }

  private startAgentStatus(): void {
    if (this.statusTimer >= 0) {
      return;
    }
    this.refreshAgentStatus();
    // 3 秒一次太密：配合消息轮询叠加后请求量很大，容易把连接挤到超时
    this.statusTimer = setInterval(() => {
      this.refreshAgentStatus();
    }, 6000);
  }

  // 只有真的有 Agent 在跑时才开 500ms 闪烁定时器；
  // 之前无论有没有工作都每 500ms 改一次状态，整页一直在重建，白白卡顿
  private updateBlink(active: boolean): void {
    if (active) {
      if (this.blinkTimer < 0) {
        this.blinkTimer = setInterval(() => {
          this.blinkOn = !this.blinkOn;
        }, 500);
      }
    } else {
      if (this.blinkTimer >= 0) {
        clearInterval(this.blinkTimer);
        this.blinkTimer = -1;
      }
      if (this.blinkOn) {
        this.blinkOn = false;
      }
    }
  }

  private stopAgentStatus(): void {
    if (this.statusTimer >= 0) {
      clearInterval(this.statusTimer);
      this.statusTimer = -1;
    }
    if (this.blinkTimer >= 0) {
      clearInterval(this.blinkTimer);
      this.blinkTimer = -1;
      this.blinkOn = false;
    }
  }

  // 轮询 pin 过的 Hub，拿每个 Agent 的 working 状态；working → idle 记成橙点
  private async refreshAgentStatus(): Promise<void> {
    // 页面刚显示时 startAgentStatus 会立即拉一次；切页/回前台可能重复触发，
    // 4 秒内只拉一次，别把请求挤在一起
    const nowAt: number = Date.now();
    if (nowAt - this.lastStatusAt < 4000) {
      return;
    }
    this.lastStatusAt = nowAt;
    const st: AppSettings = settingsStore.get();
    const hubs: HubConfig[] = [];
    for (const h of st.hubs) {
      // 本地 Hub 的 token 是运行期动态读取的，配置里为空；这里不能因为空 token 就跳过，
      // 否则本地 Agent 只有选中时靠 sending 兜底显示绿点，切走后就没有工作状态
      if (!h.token && !isLocalHub(h)) {
        continue;
      }
      let used: boolean = false;
      for (const r of this.pinned) {
        if (r.hubId === h.id) {
          used = true;
          break;
        }
      }
      if (used) {
        hubs.push(h);
      }
    }
    const working: string[] = [];
    const done: string[] = this.doneKeys.slice();
    const seen: string[] = [];
    // 多个 Hub 并行拉，别一个等一个
    const tasks: Promise<HubAgent[]>[] = [];
    for (const h of hubs) {
      tasks.push(hubClient.listAgents(h).catch(() => [] as HubAgent[]));
    }
    let results: HubAgent[][] = [];
    try {
      results = await Promise.all(tasks);
    } catch (e) {
      results = [];
    }
    for (let i = 0; i < hubs.length; i++) {
      const h: HubConfig = hubs[i];
      const list: HubAgent[] = i < results.length ? results[i] : [];
      for (const a of list) {
        const key: string = `${h.id}|${a.id}`;
        seen.push(key);
        const w: boolean = a.working === true;
        if (w) {
          working.push(key);
        }
        const prev: boolean | undefined = this.prevWorking.get(key);
        if (prev === true && !w && done.indexOf(key) < 0) {
          done.push(key);
          this.notifyAgentDone(h.name, a.name || a.id);
        }
        this.prevWorking.set(key, w);
      }
      // 精确 id 对不上的 pin（旧保存的 id / 别名）：按别名或名字兜底匹配，状态记到 pin 自己的 key 上
      for (const r of this.pinned) {
        if (r.hubId !== h.id) {
          continue;
        }
        const key: string = this.refKey(r);
        if (seen.indexOf(key) >= 0) {
          continue;
        }
        const a: HubAgent | null = this.findAgentForRef(list, r);
        if (!a) {
          continue;
        }
        const w: boolean = a.working === true;
        if (w) {
          working.push(key);
        }
        const prev: boolean | undefined = this.prevWorking.get(key);
        if (prev === true && !w && done.indexOf(key) < 0) {
          done.push(key);
          this.notifyAgentDone(h.name, a.name || a.id);
        }
        this.prevWorking.set(key, w);
      }
    }
    for (const key of this.workingKeys) {
      if (seen.indexOf(key) < 0 && working.indexOf(key) < 0) {
        working.push(key);
      }
    }
    this.workingKeys = working;
    this.doneKeys = done;
    // 没有 Agent 在跑就停掉 500ms 闪烁计时器
    this.syncBlink();
  }

  // Agent 跑完发系统通知；只在 App 不在前台时发，前台有橙点就够了
  private notifyAgentDone(hubName: string, agentName: string): void {
    const fg: boolean = AppStorage.get<boolean>('appForeground') === true;
    if (fg) {
      return;
    }
    // 统一走 AppNotify，保证带社交通讯渠道（横幅 + 声音）
    publishAppNotification(`${hubName}.${agentName} 已完成任务`, '点开 JARVIS 查看结果');
  }

  private chipTouch(index: number, event: TouchEvent): void {
    const t = event.touches && event.touches.length > 0 ? event.touches[0] : null;
    const x: number = t ? t.windowX : 0;
    if (event.type === TouchType.Down) {
      this.dragStartX = x;
      this.dragMoved = false;
      this.dragFrom = -1;
      if (this.dragTimer >= 0) {
        clearTimeout(this.dragTimer);
      }
      this.dragTimer = setTimeout(() => {
        this.dragFrom = index;
        this.dragOffset = 0;
        this.dragTimer = -1;
      }, 380);
      return;
    }
    if (event.type === TouchType.Move) {
      const dx: number = x - this.dragStartX;
      if (this.dragFrom < 0) {
        if (Math.abs(dx) > 10 && this.dragTimer >= 0) {
          clearTimeout(this.dragTimer);
          this.dragTimer = -1;
        }
        return;
      }
      if (Math.abs(dx) > 6) {
        this.dragMoved = true;
      }
      this.dragOffset = dx;
      return;
    }
    if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      if (this.dragTimer >= 0) {
        clearTimeout(this.dragTimer);
        this.dragTimer = -1;
      }
      if (this.dragFrom === index && this.dragMoved) {
        this.reorderPinned(index, x - this.dragStartX);
      }
      this.dragFrom = -1;
      this.dragOffset = 0;
    }
  }

  private reorderPinned(from: number, dx: number): void {
    if (this.pinned.length < 2) {
      return;
    }
    const step: number = 108;
    let to: number = from + Math.round(dx / step);
    if (to < 0) {
      to = 0;
    }
    if (to >= this.pinned.length) {
      to = this.pinned.length - 1;
    }
    if (to === from) {
      return;
    }
    const arr: PinnedRef[] = this.pinned.slice();
    const item: PinnedRef = arr.splice(from, 1)[0];
    arr.splice(to, 0, item);
    this.pinned = arr;
    const s: AppSettings = settingsStore.get();
    const keys: string[] = [];
    for (const r of arr) {
      keys.push(`${r.hubId}|${r.agent.id}`);
    }
    s.pinnedAgents = keys;
    settingsStore.save(s).catch(() => {});
    this.loadPinned();
  }

  private async loadPinned(): Promise<void> {
    const st: AppSettings = settingsStore.get();
    const ids: string[] = st.pinnedAgents || [];
    const activeId: string = st.activeHubId;
    const refs: PinnedRef[] = [];
    // 手机只显示自己添加过的 Agent，不再自动拉 Hub 全量清单
    const activeSaved: SavedAgent[] = savedAgentsForHub(st, activeId);
    const activeList: HubAgent[] = [];
    for (const a of activeSaved) {
      activeList.push(this.toHubAgent(a));
    }
    this.agentList = activeList;
    const hubName = (hubId: string): string => {
      for (const h of st.hubs) {
        if (h.id === hubId) {
          return h.name;
        }
      }
      return hubId;
    };
    for (const raw of ids) {
      const bar: number = raw.indexOf('|');
      let hubId: string = bar > 0 ? raw.slice(0, bar) : '';
      const agentId: string = bar > 0 ? raw.slice(bar + 1) : raw;
      if (hubId.length === 0) {
        // 旧格式裸 id：只在本机已添加的 Agent 里找，当前 Hub 优先
        hubId = activeId;
      }
      const saved: SavedAgent | null = findSavedAgent(st, hubId, agentId);
      if (saved) {
        refs.push({ hubId: saved.hubId, hubName: hubName(saved.hubId), agent: this.toHubAgent(saved) });
      } else if (bar < 0) {
        // 旧裸 id 在当前 Hub 没找到，再到所有已添加的 Agent 里找一次
        for (const a of st.agents || []) {
          if (a.agentId === agentId) {
            refs.push({ hubId: a.hubId, hubName: hubName(a.hubId), agent: this.toHubAgent(a) });
            break;
          }
        }
      }
    }
    // 顶部只展示用户 pin 过、且已经添加到手机的 Agent，不再自动补位
    this.pinned = refs;
    // 2×4 卡片的 Agent tab：标签 + 归属
    const tabs: PinnedTab[] = [];
    for (const r of this.pinned) {
      tabs.push({ label: this.agentLabelIn(r.hubName, r.agent), hubId: r.hubId, agentId: r.agent.id });
    }
    AppStorage.setOrCreate<string>('pinnedJson', JSON.stringify(tabs));
    // tab 数据变了，重新推一次卡片
    this.syncCardContext();
    // 小卡片固定走唤醒 Agent，把它的名字也同步过去
    const wake = st.wakeAgentId || '';
    for (const r of this.pinned) {
      const key = `${r.hubId}|${r.agent.id}`;
      if (key === wake || (wake === r.agent.id && r.hubId === activeId)) {
        AppStorage.setOrCreate<string>('wakeLabel', this.agentLabelIn(r.hubName, r.agent));
        break;
      }
    }
    if (wake.length > 0) {
      const wl: string = wakeLabelOf(st);
      if (wl.length > 0) {
        AppStorage.setOrCreate<string>('wakeLabel', wl);
      }
    }
    // 还没有选中 Agent：优先用 pin 的第一个，否则用当前 Hub 添加的第一个
    if (this.hub && (!this.hub.agentId || this.currentAgentId.length === 0)) {
      let first: PinnedRef | null = this.pinned.length > 0 ? this.pinned[0] : null;
      if (!first && activeSaved.length > 0) {
        const a: SavedAgent = activeSaved[0];
        first = { hubId: a.hubId, hubName: hubName(a.hubId), agent: this.toHubAgent(a) };
      }
      if (first) {
        this.currentAgentId = first.agent.id;
        this.agentName = first.agent.name;
        this.hub.agentId = first.agent.id;
        for (const h of st.hubs) {
          if (h.id === this.hub.id) {
            h.agentId = first.agent.id;
            h.agentDir = '';
          }
        }
        await settingsStore.save(st);
        const id = await settingsStore.getConversationId(this.convKey());
        if (id && id !== this.convId) {
          this.convId = id;
          try {
            this.messages = await hubClient.listMessages(this.hub, id);
            this.scrollBottom();
            this.loadTitle();
          } catch (e2) {
            // 读不到就留空
          }
        }
      }
    }
  }

  private frameworkIcon(a: HubAgent): Resource {
    const f: string = a.framework || '';
    if (f.indexOf('local') >= 0) { return $r('app.media.ic_local_agent'); }
    return f.indexOf('codex') >= 0 ? $r('app.media.ic_fw_codex') : $r('app.media.ic_fw_claude');
  }

  // Agent 显示名：UUID 型 id 用 name（dashboard-hub），其余用短 id；没有设备前缀就补 Hub 名
  private agentLabel(a: HubAgent): string {
    return this.agentLabelIn(this.hubName, a);
  }

  // Agent 显示名：UUID 型 id 用 name（dashboard-hub），其余用短 id；没有设备前缀就补 Hub 名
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

  // 顶部常驻芯片：切到该 Agent（换 Agent 就开新会话）
  private async switchAgentQuick(a: HubAgent): Promise<void> {
    if (!this.hub) {
      return;
    }
    if (this.hub.agentId === a.id) {
      return;
    }
    await this.switchAgent(a);
  }

  // 芯片是否是当前选中的 Agent（Hub + Agent 都一致）
  private isRefCurrent(r: PinnedRef): boolean {
    return !!this.hub && this.hub.id === r.hubId && this.currentAgentId === r.agent.id;
  }

  // 点跨 Hub 的芯片：立即切到该 Agent 的独立状态，不打断它后台运行
  private async switchToRef(r: PinnedRef): Promise<void> {
    // 点开这个 Agent：清掉「完成未看」的橙点；顺手刷新一次各 Agent 工作状态
    this.clearDone(r);
    this.lastStatusAt = 0;
    this.refreshAgentStatus();
    // 先把当前 Agent 的页面状态存起来（包括还在跑的 stream）
    this.saveActiveSession();
    const s: AppSettings = settingsStore.get();
    s.activeHubId = r.hubId;
    let targetHub: HubConfig | null = null;
    for (const h of s.hubs) {
      if (h.id === r.hubId) {
        h.agentId = r.agent.id;
        h.agentDir = '';
        targetHub = h;
      }
    }
    await settingsStore.save(s);
    if (!targetHub) {
      return;
    }
    this.hub = targetHub;
    this.hubName = targetHub.name;
    this.currentAgentId = r.agent.id;
    this.agentName = r.agent.name;
    this.quickActions = this.quickFor(s);
    const key: string = this.sessionKeyOf(targetHub.id, targetHub.baseUrl, r.agent.id);
    const existing: AgentSession | undefined = this.agentSessions.get(key);
    if (existing) {
      // 秒切：消息、partial、排队、运行状态都在内存里，不重新加载
      this.applySession(existing);
      this.clearOutbox();
      this.statusLine = '';
      this.scrollBottom();
      this.syncCardContext();
      this.loadPinned();
      this.startPolling();
      return;
    }
    // 第一次切到这个 Agent：建独立 session，先显示本地缓存/历史
    const sess: AgentSession = {
      key: key,
      hubId: targetHub.id,
      baseUrl: targetHub.baseUrl,
      hubName: targetHub.name,
      agentId: r.agent.id,
      agentName: r.agent.name,
      convId: '',
      convTitle: '新对话',
      messages: [],
      partial: '',
      sending: false,
      queue: [],
      stream: null,
      pendingText: '',
      pendingMsgId: '',
      streamDead: false,
      sendFailed: false
    };
    this.agentSessions.set(key, sess);
    this.applySession(sess);
    this.clearOutbox();
    const savedConvId: string = await settingsStore.getConversationId(key);
    this.statusLine = savedConvId.length > 0 ? '' : '切换中…';
    if (savedConvId.length > 0) {
      const cached: MsgCache | undefined = this.msgCache.get(this.cacheKey(targetHub.id, targetHub.baseUrl, savedConvId));
      if (cached) {
        this.messages = cached.messages;
        this.convTitle = cached.title || this.convTitle;
        sess.messages = this.messages;
        sess.convTitle = this.convTitle;
      }
      this.convId = savedConvId;
      sess.convId = savedConvId;
      this.openConversationFast(targetHub, savedConvId, this.convTitle).catch(() => {});
    } else {
      this.convId = '';
      this.statusLine = '';
    }
    this.syncCardContext();
    this.loadPinned();
  }

  // 先显示缓存，再按 id 拉详情和消息；不再为了切一个话题拉整张列表
  private async openConversationFast(hub: HubConfig, convId: string, title: string): Promise<boolean> {
    const key: string = this.cacheKey(hub.id, hub.baseUrl, convId);
    this.convId = convId;
    this.convTitle = title || this.convTitle;
    const cached: MsgCache | undefined = this.msgCache.get(key);
    if (cached) {
      this.messages = cached.messages;
      this.convTitle = cached.title || title || this.convTitle;
      this.scrollBottom();
    } else {
      this.statusLine = '切换中…';
    }
    try {
      // 两个请求并行：消息先到就先显示，不再等会话详情
      const convP: Promise<HubConversation | null> = hubClient.getConversation(hub, convId).catch(() => null);
      const msgs: HubMessage[] = await hubClient.listMessages(hub, convId);
      const conv: HubConversation | null = await convP;
      const t: string = (conv ? (conv.title || '') : '') || title || '新对话';
      this.convId = convId;
      this.convTitle = t;
      this.messages = msgs;
      // 同步给当前 Agent 的内存会话，发送时才能带着完整历史继续
      const act: AgentSession | null = this.activeSession();
      if (act && act.convId === convId) {
        act.messages = msgs;
        act.convTitle = t;
      }
      this.putCache(key, t, msgs);
      await settingsStore.setConversationId(this.convKey(), convId);
      this.statusLine = '';
      this.scrollBottom();
      this.scheduleOutboxRefresh();
      return true;
    } catch (e) {
      return false;
    }
  }

  private async loadAgentName(): Promise<void> {
    if (!this.hub) {
      return;
    }
    const saved: SavedAgent | null = findSavedAgent(settingsStore.get(), this.hub.id, this.hub.agentId);
    if (saved) {
      this.agentName = saved.name || saved.agentId;
      this.currentAgentId = saved.agentId;
    }
  }

  // 从会话列表里找当前会话的标题
  private async loadTitle(): Promise<void> {
    if (!this.hub || !this.convId) {
      return;
    }
    // 同一话题 10 秒内只拉一次标题，减少和消息轮询叠加的请求量
    if (this.lastTitleFor === this.convId && Date.now() - this.lastTitleAt < 10000) {
      return;
    }
    this.lastTitleFor = this.convId;
    this.lastTitleAt = Date.now();
    const conv: HubConversation | null = await hubClient.getConversation(this.hub, this.convId);
    if (conv) {
      this.convTitle = conv.title || this.convTitle || '新对话';
      if (conv.agentName && conv.agentName.length > 0) {
        this.agentName = conv.agentName;
      }
      this.syncCardContext();
    }
  }

  // 桌面大卡片要上下文：话题名 + 当前 Agent 显示名
  private syncCardContext(): void {
    AppStorage.setOrCreate<string>('convTitle', this.convTitle || '');
    AppStorage.setOrCreate<string>('voiceConvId', this.convId || '');
    if (this.voiceMode) {
      voicePipeline.bindConversation(this.hub, this.convId);
    }
    let label: string = this.agentName || this.currentAgentId;
    for (const r of this.pinned) {
      if (this.isRefCurrent(r)) {
        label = this.agentLabelIn(r.hubName, r.agent);
        break;
      }
    }
    AppStorage.setOrCreate<string>('agentLabel', label);
    if (this.pipActive) {
      piPManager.update();
    }
    // 顺手把新上下文推给桌面卡片
    const ctx = getContext(this) as common.Context;
    updateCards(ctx, AppStorage.get<string>('voiceState') || 'idle', '').catch(() => {});
  }

  private onMessagesChanged(): void {
    if (this.pipActive) {
      this.syncPiPContext();
    }
  }

  // 文字小窗的上下文：取最近 4 条用户/Agent 消息，去掉工具消息和当前这轮回复，
  // 避免和 voiceReply 重复；当前 ASR/回复仍由 PiPFace 单独显示在最下方。
  private syncPiPContext(): void {
    const lines: string[] = [];
    const vr: string = (AppStorage.get<string>('voiceReply') ?? '').trim();
    const list: HubMessage[] = this.messages.filter((m: HubMessage) => {
      if (m.role !== 'user' && m.role !== 'assistant') {
        return false;
      }
      if (m.meta !== undefined && m.meta.kind === 'tool') {
        return false;
      }
      return (m.content || '').trim().length > 0;
    });
    if (vr.length > 0) {
      for (let i = list.length - 1; i >= 0; i--) {
        if (list[i].role === 'assistant' && (list[i].content || '').trim() === vr) {
          list.splice(i, 1);
          break;
        }
      }
    }
    const start: number = Math.max(0, list.length - 4);
    for (let i = start; i < list.length; i++) {
      let c: string = stripPhoneBlocks(list[i].content || '').replace(/\s+/g, ' ').trim();
      if (c.length === 0) {
        continue;
      }
      if (c.length > 90) {
        c = c.slice(0, 90) + '…';
      }
      lines.push((list[i].role === 'user' ? '你：' : '') + c);
    }
    AppStorage.setOrCreate<string>('voiceContext', lines.join('\n'));
    if (this.pipActive) {
      piPManager.update();
    }
  }

  private async reloadMessages(): Promise<void> {
    if (!this.hub || (!this.hub.token && !isLocalHub(this.hub))) {
      return;
    }
    const id = await settingsStore.getConversationId(this.convKey());
    if (!id) {
      // 换了身份（改了 Hub 地址/Agent）后新 key 还没绑定：别继续显示/使用旧会话
      this.stopPolling();
      if (this.convId.length > 0) {
        this.convId = '';
        this.convTitle = '';
        this.messages = [];
        this.clearOutbox();
        this.loadAgentName();
      }
      return;
    }
    this.convId = id;
    const key: string = this.cacheKey(this.hub.id, this.hub.baseUrl, id);
    const cached: MsgCache | undefined = this.msgCache.get(key);
    if (cached) {
      this.messages = cached.messages;
      this.convTitle = cached.title || this.convTitle;
      this.scrollBottom();
    }
    const hub: HubConfig = this.hub;
    // 直接拉消息（一个 RTT）；标题后台补，别让「会话详情」挡在消息前面。
    // 之前先 getConversationRetry（失败还重试 3 次）再拉消息，冷启动/网络抖动时很慢。
    try {
      const msgs: HubMessage[] = await hubClient.listMessages(hub, id);
      if (this.convId !== id) {
        return; // 请求期间已切走
      }
      this.messages = msgs;
      const cur: AgentSession | null = this.activeSession();
      if (cur && cur.convId === id) {
        cur.messages = msgs;
      }
      this.putCache(key, this.convTitle, msgs);
      this.scrollBottom();
      this.scheduleOutboxRefresh();
      this.startPolling();
      // 标题/Agent 名后台更新，不阻塞消息显示
      this.loadTitle();
    } catch (e) {
      // 拉不到消息：确认是会话被删还是网络没就绪
      if (await this.convMissing(hub, id)) {
        this.stopPolling();
        this.convId = '';
        this.convTitle = '';
        this.messages = [];
        this.clearOutbox();
        await settingsStore.setConversationId(this.convKey(), '');
        this.loadAgentName();
      }
      // 网络没就绪：保留缓存和绑定，等轮询再拉
    }
  }

  // 长时间后台后网络/Tailscale 还没就绪：历史消息多试几次，别一上来就报超时
  private async listMessagesRetry(hub: HubConfig, convId: string, attempts: number): Promise<HubMessage[]> {
    let last: Error = new Error('timeout');
    for (let i = 0; i < attempts; i++) {
      try {
        return await hubClient.listMessages(hub, convId);
      } catch (e) {
        last = e as Error;
        if (i < attempts - 1) {
          await new Promise<void>((resolve: () => void) => {
            setTimeout(resolve, 1200);
          });
        }
      }
    }
    throw last;
  }

  private async getConversationRetry(hub: HubConfig, convId: string, attempts: number): Promise<HubConversation | null> {
    let last: Error = new Error('timeout');
    for (let i = 0; i < attempts; i++) {
      try {
        return await hubClient.getConversationStrict(hub, convId);
      } catch (e) {
        last = e as Error;
        if (i < attempts - 1) {
          await new Promise<void>((resolve: () => void) => {
            setTimeout(resolve, 1200);
          });
        }
      }
    }
    throw last;
  }

  // 拉历史时网络还没就绪：安静重试，拿到就清掉「连接中…」
  private retryHistory(convId: string, attempt: number): void {
    setTimeout(() => {
      const hub: HubConfig | null = this.hub;
      if (!hub || (!hub.token && !isLocalHub(hub)) || convId !== this.convId) {
        return;
      }
      this.listMessagesRetry(hub, convId, 1).then((msgs: HubMessage[]) => {
        if (convId !== this.convId) {
          return;
        }
        this.messages = msgs;
        if (this.statusLine === '连接中…') {
          this.statusLine = '';
        }
        this.followBottom();
        this.loadTitle();
      }).catch(() => {
        if (attempt < 40) {
          this.retryHistory(convId, attempt + 1);
        }
      });
    }, 1500);
  }

  private startPolling(): void {
    if (this.pollTimer >= 0) {
      return;
    }
    if (!this.hub || (!this.hub.token && !isLocalHub(this.hub)) || this.convId.length === 0) {
      return;
    }
    this.lastPollSig = this.messageSignature(this.messages);
    this.pollTimer = setInterval(() => {
      this.pollMessages();
    }, 2000);
  }

  private stopPolling(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private messageSignature(msgs: HubMessage[]): string {
    if (msgs.length === 0) {
      return '0';
    }
    const last: HubMessage = msgs[msgs.length - 1];
    return `${msgs.length}|${last.id}|${last.content.length}|${last.ts}`;
  }

  // 只拉消息，不重复拉会话列表；TUI/另一台设备写入后，Hub hydrate 会带上新消息。
  private async pollMessages(): Promise<void> {
    const hub: HubConfig | null = this.hub;
    const act: AgentSession | null = this.activeSession();
    const deadStream: boolean = !!act && act.sending && act.streamDead;
    // 正常发送时以 SSE 为准；后台把 SSE 弄断了（streamDead）才用轮询盯结果
    if (this.pollBusy || (this.sending && !deadStream) || !hub || (!hub.token && !isLocalHub(hub)) || this.convId.length === 0) {
      return;
    }
    this.pollBusy = true;
    try {
      const all: HubMessage[] = await hubClient.listMessages(hub, this.convId);
      // 轮询能拿到消息就说明网络通了：清掉冷启动/手动刷新留下的连接提示
      if (this.statusLine === '连接中…' || this.statusLine.indexOf('连接失败') === 0 ||
        this.statusLine.indexOf('连接超时') === 0) {
        this.statusLine = '';
      }
      // 网络抖动/404 都返回 []；已有消息时不要因为一次空结果把界面清空
      if (all.length === 0 && this.messages.length > 0) {
        return;
      }
      const sig: string = this.messageSignature(all);
      if (sig !== this.lastPollSig) {
        if (this.keepPendingVoice(all)) {
          // 服务端还没落库刚说的那句：这轮先保留本地乐观展示
          return;
        }
        this.lastPollSig = sig;
        this.messages = all;
        // 同步给当前 Agent 会话，否则下一次发送会用旧的消息数组覆盖掉轮询到的新历史
        const cur: AgentSession | null = this.activeSession();
        if (cur && cur.convId === this.convId) {
          cur.messages = all;
        }
        if (!this.atBottom) {
          this.hasNewBelow = true;
        }
        this.followBottom();
      }
      // 断流恢复模式：用服务端状态决定补发 / 收尾 / 继续盯
      if (deadStream && act) {
        await this.settleDeadStream(hub, act, all);
      }
    } catch (e) {
      // 轮询失败不打扰用户，下一轮再试
    } finally {
      this.pollBusy = false;
    }
  }

  // 后台回来：本地还挂着「发送中」，但 SSE 已经断了。
  // 用服务端消息判断这一条到底发出去没有：没发出去就补发，发出去了就等收尾。
  private async reconcileSend(attempt: number = 1): Promise<void> {
    const hub: HubConfig | null = this.hub;
    const sess: AgentSession | null = this.activeSession();
    if (!hub || (!hub.token && !isLocalHub(hub)) || !sess || !sess.sending || sess.convId.length === 0) {
      return;
    }
    let serverMsgs: HubMessage[] = [];
    try {
      serverMsgs = await hubClient.listMessages(hub, sess.convId);
    } catch (e) {
      // 网络还没恢复（Tailscale 回连要几秒）：隔一会儿再对一次
      if (attempt < 5) {
        setTimeout(() => {
          this.reconcileSend(attempt + 1);
        }, 2000);
      } else {
        // 连续对不上：给主人明确提示 + 重试入口；轮询仍会在网络恢复后自动补齐
        sess.sendFailed = true;
        if (this.activeKey === sess.key) {
          this.sendRetry = true;
          this.statusLine = '发送超时：网络不可用，点重试重新发送';
        }
      }
      return;
    }
    await this.settleDeadStream(hub, sess, serverMsgs);
  }

  // 发送失败/超时后的手动重试：恢复 pendingText，不重复插入本地气泡
  private retryFailedSend(): void {
    const sess: AgentSession | null = this.activeSession();
    const hub: HubConfig | null = this.hub;
    if (!sess || !hub || !sess.sendFailed) {
      return;
    }
    const text: string = (sess.pendingText || '').trim();
    sess.sendFailed = false;
    this.sendRetry = false;
    if (sess.sending && sess.streamDead) {
      // SSE 断了还在等结果：立刻和服务端对一次账（未送达会自动补发）
      this.statusLine = '正在重试发送…';
      this.reconcileSend(1);
      return;
    }
    if (text.length === 0) {
      this.statusLine = '';
      return;
    }
    this.statusLine = '';
    this.dispatchFor(sess, text, true, sess.pendingMsgId);
  }

  // 断流后按服务端实际状态收尾：没送达就补发，跑完就收尾，还在跑就继续盯
  private async settleDeadStream(hub: HubConfig, sess: AgentSession, serverMsgs: HubMessage[]): Promise<void> {
    const pendingTrim: string = (sess.pendingText || '').trim();
    let lastUser: string = '';
    for (let i = serverMsgs.length - 1; i >= 0; i--) {
      if (serverMsgs[i].role === 'user') {
        lastUser = (serverMsgs[i].content || '').trim();
        break;
      }
    }
    // 服务端可能给消息加了文件工作区前缀，用「结尾匹配」判断是不是同一条
    const delivered: boolean = pendingTrim.length === 0 || lastUser.endsWith(pendingTrim);
    if (!delivered) {
      // Hub 根本没收到：请求没发出去，清掉卡住的状态原样补发（沿用同一幂等 id）
      const text: string = sess.pendingText;
      const msgId: string = sess.pendingMsgId;
      this.abortSending(sess);
      if (this.activeKey === sess.key) {
        this.statusLine = '发送未送达，正在补发…';
      }
      await this.dispatchFor(sess, text, true, msgId);
      return;
    }
    const working: boolean = await this.agentWorking(hub, sess.agentId);
    if (!working) {
      // 已经跑完（或失败）：按服务端落盘的消息收尾
      sess.sendFailed = false;
      this.abortSending(sess);
      if (this.activeKey === sess.key) {
        this.sendRetry = false;
        this.statusLine = '';
      }
      await this.reloadMessages();
      await this.pumpQueueFor(sess);
      return;
    }
    // 还在跑：SSE 回不来了，改成轮询盯结果（旧连接直接放弃，免得和轮询重复刷）
    try {
      if (sess.stream) {
        sess.stream.cancel();
      }
    } catch (e) {
      // ignore
    }
    sess.stream = null;
    sess.streamDead = true;
    sess.sendFailed = false;
    if (this.activeKey === sess.key) {
      this.stream = null;
      this.sendRetry = false;
      this.statusLine = '任务继续执行中…';
    }
  }

  private abortSending(sess: AgentSession): void {
    try {
      if (sess.stream) {
        sess.stream.cancel();
      }
    } catch (e) {
      // ignore
    }
    sess.stream = null;
    sess.sending = false;
    sess.partial = '';
    sess.streamDead = false;
    sess.pendingText = '';
    sess.pendingMsgId = '';
    sess.sendFailed = false;
    if (this.activeKey === sess.key) {
      this.sending = false;
      this.partial = '';
      this.stream = null;
      this.sendRetry = false;
    }
    this.syncBlink();
    this.stopChatBackgroundIfIdle();
  }

  // 真正的回答出错：清状态并提示；保留 pendingText 给重试入口
  private failSend(sess: AgentSession, key: string, message: string): void {
    sess.partial = '';
    sess.sending = false;
    sess.stream = null;
    sess.streamDead = false;
    sess.sendFailed = true;
    if (this.activeKey === key) {
      this.statusLine = `发送失败：${message}，点重试重新发送`;
      this.partial = '';
      this.sending = false;
      this.stream = null;
      this.sendRetry = true;
    }
    this.syncBlink();
    this.notifySessionDone(sess, `出错：${message}`);
    this.stopChatBackgroundIfIdle();
  }

  // 会话在别处被删了：清掉绑定，新建会话后把这条重发一次
  private async recoverMissingConv(sess: AgentSession, key: string, errText: string): Promise<void> {
    const hub: HubConfig | null = this.hub;
    const text: string = sess.pendingText;
    if (!hub || sess.convId.length === 0 || !(await this.convMissing(hub, sess.convId))) {
      this.failSend(sess, key, errText);
      return;
    }
    this.abortSending(sess);
    sess.convId = '';
    sess.convTitle = '';
    if (this.activeKey === key) {
      this.convId = '';
    }
    await settingsStore.setConversationId(key, '');
    if (text.trim().length > 0) {
      await this.dispatchFor(sess, text);
    }
  }

  // 会话是否真的不存在了：网关对已删除会话回 500，只能拉列表确认
  private async convMissing(hub: HubConfig, convId: string): Promise<boolean> {
    try {
      const list: HubConversation[] = await hubClient.listConversations(hub);
      for (const c of list) {
        if (c.id === convId) {
          return false;
        }
      }
      return true;
    } catch (e) {
      // 列表也拉不到：当网络问题，别误删绑定
      return false;
    }
  }

  // 问 Hub：这个 Agent 现在是不是在跑一轮
  private async agentWorking(hub: HubConfig, agentId: string): Promise<boolean> {
    try {
      const list: HubAgent[] = await hubClient.listAgents(hub);
      for (const a of list) {
        if (a.id === agentId) {
          return a.working === true;
        }
      }
    } catch (e) {
      // 查不到就当不在跑，避免永远卡在「发送中」
    }
    return false;
  }

  private clearScrollTimers(): void {
    if (this.scrollTimerA >= 0) {
      clearTimeout(this.scrollTimerA);
      this.scrollTimerA = -1;
    }
    if (this.scrollTimerB >= 0) {
      clearTimeout(this.scrollTimerB);
      this.scrollTimerB = -1;
    }
  }

  private scrollBottom(force: boolean = true): void {
    if (!force && !this.atBottom) {
      return;
    }
    if (force) {
      this.hasNewBelow = false;
    }
    this.atBottom = true;
    const run = (): void => {
      try {
        this.programmaticScroll = true;
        this.lastProgScrollAt = Date.now();
        this.scroller.scrollEdge(Edge.Bottom);
        setTimeout(() => {
          this.programmaticScroll = false;
        }, 300);
      } catch (e) {
        this.programmaticScroll = false;
      }
    };
    // 60ms 后再滚：等这一帧的布局完成；240ms 再补一次，
    // 防止图片/折行把内容高度晚一点才撑开，结果还差一截没到底
    this.clearScrollTimers();
    this.scrollTimerA = setTimeout(run, 60);
    this.scrollTimerB = setTimeout(run, 240);
  }

  // 流式输出/轮询：只有用户本来就在底部才跟随。
  // 语音模式也一样——用户主动上翻查看历史后，不要把他拽回底部。
  // 用户正在拖动时一律不自动滚：第一下拖动的前 12vp 里 atBottom 还没翻，
  // 内容恰好变化就可能把列表弹回去。
  private followBottom(): void {
    if (this.userScrolling) {
      return;
    }
    this.scrollBottom(false);
  }

  private async ensureConversation(): Promise<boolean> {
    if (!this.hub) {
      return false;
    }
    if (this.convId) {
      return true;
    }
    try {
      const title = this.phoneTitle('对话');
      const conv: HubConversation = await hubClient.createConversation(this.hub, title);
      this.convId = conv.id;
      // 用服务端返回的名字（带 WB- 前缀），保证各端一致
      this.convTitle = conv.title || title;
      // 首次建会话时 Agent 清单可能还没加载（比如后端刚起），补一次
      if (this.pinned.length === 0) {
        this.loadPinned();
      }
      await settingsStore.setConversationId(this.convKey(), conv.id);
      await this.applyModes();
      return true;
    } catch (e) {
      this.statusLine = `创建会话失败：${(e as Error).message}`;
      return false;
    }
  }

  private async applyModes(): Promise<void> {
    await this.applyModesFor(this.convId);
  }

  // 按指定会话套用权限/审批/显示档位（新建会话时 convId 可能不是页面当前那条）
  private async applyModesFor(convId: string): Promise<void> {
    if (!this.hub || !convId) {
      return;
    }
    try {
      await hubClient.patchConversation(this.hub, convId, {
        'displayMode': this.displayMode,
        'approvalMode': this.approvalMode,
        'permission': this.permission,
        'effort': this.effort
      });
    } catch (e) {
      // 网关可能不支持 PATCH 全部字段，忽略
    }
  }

  private appendSystem(text: string): void {
    const msg: HubMessage = {
      id: `s${Date.now()}-${Math.floor(Math.random() * 1000)}`,
      role: 'assistant',
      content: text,
      ts: Date.now()
    };
    this.messages = this.messages.concat([msg]);
    this.scrollBottom();
  }

  private async loadSessions(resetTab: boolean = true): Promise<void> {
    const st: AppSettings = settingsStore.get();
    this.loadingSessions = true;
    this.showSessions = true;
    // 只有打开面板时回到默认「原生会话」；删除/改名后的刷新保持当前 tab
    if (resetTab) {
      this.sessTab = 0;
    }
    this.loadingNative = true;
    const all: HubConversation[] = [];
    // 跨 Hub 聚合：所有话题都要能看到
    for (const h of st.hubs) {
      // 本地 Hub 的 token 是运行期动态读取的，配置里为空；这里不能因为空 token 就跳过，
      // 否则本地 Agent 只有选中时靠 sending 兜底显示绿点，切走后就没有工作状态
      if (!h.token && !isLocalHub(h)) {
        continue;
      }
      try {
        const list: HubConversation[] = await hubClient.listConversations(h);
        for (const c of list) {
          c.hubId = h.id;
          c.hubName = h.name;
          all.push(c);
        }
      } catch (e) {
        // 这个 Hub 连不上就跳过
      }
    }
    all.sort((a: HubConversation, b: HubConversation) => {
      return (b.updatedAt || '').localeCompare(a.updatedAt || '');
    });
    this.sessions = all;
    this.loadingSessions = false;
    if (this.hub) {
      try {
        this.nativeSessions = await hubClient.listNativeSessions(this.hub, this.hub.agentId);
      } catch (e) {
        this.nativeSessions = [];
      }
    } else {
      this.nativeSessions = [];
    }
    this.loadingNative = false;
  }

  // 点原生会话：恢复成一个 talk 再打开
  private async resumeNative(s: NativeSession): Promise<void> {
    if (!this.hub) {
      return;
    }
    this.statusLine = '恢复会话…';
    try {
      const conv: HubConversation = await hubClient.resumeNativeSession(this.hub, s.agentId || this.hub.agentId, s.id, s.title);
      this.showSessions = false;
      this.statusLine = '';
      await this.switchSession(conv);
    } catch (e) {
      this.statusLine = `恢复失败：${(e as Error).message}`;
    }
  }

  // 会话列表是跨 Hub 聚合的：ID 撞车时要连 Hub 一起比
  private isCurrentConv(c: HubConversation): boolean {
    if (c.id !== this.convId) {
      return false;
    }
    if (c.hubId && this.hub && c.hubId !== this.hub.id) {
      return false;
    }
    return true;
  }

  // 清空「Agent 发来的文件」区域，切会话/删会话时统一调用
  private clearOutbox(): void {
    this.outbox = [];
    this.outPix.clear();
    this.outPixSig.clear();
    this.outVer++;
  }

  private async switchSession(c: HubConversation): Promise<void> {
    // 切话题前先把当前页面的状态写回当前 Agent 的内存会话
    this.saveActiveSession();
    // 先停掉上一条流，否则旧回复会继续写进新会话
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
    this.sending = false;
    this.partial = '';
    const st: AppSettings = settingsStore.get();
    // 话题可能属于别的 Hub / Agent：先切过去
    if (c.hubId && st.activeHubId !== c.hubId) {
      st.activeHubId = c.hubId;
      await settingsStore.save(st);
      const nh: HubConfig | null = activeHub(st);
      if (nh) {
        this.hub = nh;
      }
      this.hubName = this.hub ? this.hub.name : '未配置';
      this.messages = [];
    }
    if (!this.hub) {
      return;
    }
    if (c.agentId && c.agentId.length > 0) {
      this.currentAgentId = c.agentId;
      this.hub.agentId = c.agentId;
      for (const h of st.hubs) {
        if (h.id === this.hub.id) {
          h.agentId = c.agentId;
          h.agentDir = '';
        }
      }
      await settingsStore.save(st);
      // 换 Agent 后快捷指令要按新 Agent 过滤
      this.quickActions = this.quickFor(settingsStore.get());
    }
    this.convId = c.id;
    this.convTitle = c.title || '新对话';
    this.clearOutbox();
    this.queue = [];
    if (c.agentName && c.agentName.length > 0) {
      this.agentName = c.agentName;
    }
    await settingsStore.setConversationId(this.convKey(), c.id);
    this.showSessions = false;
    const key: string = this.cacheKey(this.hub.id, this.hub.baseUrl, c.id);
    const cached: MsgCache | undefined = this.msgCache.get(key);
    if (cached) {
      this.messages = cached.messages;
      this.convTitle = cached.title || this.convTitle;
    } else {
      this.messages = [];
      this.statusLine = '切换中…';
    }
    // 关键：当前 Agent 的内存会话也要切到这条话题。
    // 否则发送时会拿旧话题（甚至空）的 sess.messages 覆盖屏幕，表现为历史消息消失。
    const sess: AgentSession | null = this.ensureActiveSession();
    if (sess) {
      sess.convId = c.id;
      sess.convTitle = this.convTitle;
      sess.messages = this.messages;
      sess.partial = '';
      sess.sending = false;
      sess.queue = [];
      sess.stream = null;
    }
    const ok: boolean = await this.openConversationFast(this.hub, c.id, c.title || '');
    if (!ok) {
      this.statusLine = '切换失败：话题不可用';
    }
    this.scrollBottom();
    this.scheduleOutboxRefresh();
    this.syncCardContext();
    this.loadPinned();
  }

  // 手机端新建的会话由 HubClient 统一加 MB- 前缀；这里只拼时间
  private phoneTitle(base: string): string {
    const d = new Date();
    const p2 = (n: number): string => n < 10 ? `0${n}` : `${n}`;
    return `${base}-${p2(d.getHours())}${p2(d.getMinutes())}`;
  }

  private async newSession(): Promise<void> {
    if (!this.hub) {
      return;
    }
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
    this.sending = false;
    this.partial = '';
    this.queue = [];
    try {
      const title = this.phoneTitle('话题');
      const conv = await hubClient.createConversation(this.hub, title);
      this.convId = conv.id;
      this.convTitle = conv.title || title;
      await settingsStore.setConversationId(this.convKey(), conv.id);
      this.messages = [];
      // 新话题的 outbox 是空的，别把上一个话题的文件带过来
      this.clearOutbox();
      this.showSessions = false;
      this.statusLine = '';
      await this.applyModes();
      promptAction.showToast({ message: '已新建会话' });
    } catch (e) {
      this.statusLine = `新建会话失败：${(e as Error).message}`;
    }
  }

  private async renameCurrent(name: string): Promise<void> {
    let title = name.replace(/\s+/g, ' ').trim();
    if (!this.hub || !this.convId || !title) {
      return;
    }
    // 手机端改名：保留已有 WB · / MBP · 前缀，没有就补 MBP ·
    // （手机创建或改名的话题都带手机标识；PC 名字只在手机不介入时原样保留）
    if (!/^(WB|MB|MBP)\s*·\s*/.test(title)) {
      title = `MBP · ${title.slice(0, 60)}`;
    }
    try {
      await hubClient.patchConversation(this.hub, this.convId, { title: title });
      this.convTitle = title;
      this.statusLine = '';
      promptAction.showToast({ message: '已改名' });
      this.showRename = false;
      if (this.showSessions) {
        await this.loadSessions(false);
      }
    } catch (e) {
      this.statusLine = `改名失败：${(e as Error).message}`;
    }
  }

  private async deleteSession(c: HubConversation): Promise<void> {
    if (!this.hub) {
      return;
    }
    const res = await promptAction.showDialog({
      title: '删除会话',
      message: `确定删除「${c.title || '新对话'}」？`,
      buttons: [
        { text: '取消', color: '#9FB0C7' },
        { text: '删除', color: '#FF5A6E' }
      ]
    });
    if (res.index !== 1) {
      return;
    }
    try {
      // 会话列表是跨 Hub 聚合的：删除必须发到它自己的 Hub，不能用当前 Hub
      let target: HubConfig | null = this.hub;
      if (c.hubId && this.hub && c.hubId !== this.hub.id) {
        for (const h of settingsStore.get().hubs) {
          if (h.id === c.hubId) {
            target = h;
            break;
          }
        }
      }
      if (!target) {
        this.statusLine = '删除失败：找不到该会话所在的 Hub';
        return;
      }
      await hubClient.deleteConversation(target, c.id);
      if (this.convId === c.id) {
        // 删的是当前话题：回到「新话题」状态，等下一条消息再建会话，不额外造空话题
        if (this.stream) {
          this.stream.cancel();
          this.stream = null;
        }
        this.sending = false;
        this.partial = '';
        this.queue = [];
        this.convId = '';
        this.convTitle = '';
        this.messages = [];
        this.clearOutbox();
        await settingsStore.setConversationId(this.convKey(), '');
        this.loadAgentName();
        this.syncCardContext();
      }
      await this.loadSessions(false);
    } catch (e) {
      this.statusLine = `删除失败：${(e as Error).message}`;
    }
  }

  private async compact(): Promise<void> {
    if (!this.hub || !this.convId) {
      this.statusLine = '先发一条消息建立会话';
      return;
    }
    this.statusLine = '压缩中…';
    try {
      await hubClient.compact(this.hub, this.convId);
      this.statusLine = '已压缩上下文';
      promptAction.showToast({ message: '已压缩上下文' });
    } catch (e) {
      this.statusLine = `压缩失败：${(e as Error).message}`;
    }
  }

  // 打开模型选择器：列出所有 Provider 下的模型，点一下直接切
  private async openModelPicker(): Promise<void> {
    if (!this.hub) {
      return;
    }
    this.modelOptions = [];
    this.modelLoading = true;
    this.showModel = true;
    try {
      const info: LocalModelInfo = await hubClient.getLocalModel(this.hub);
      this.modelOptions = info.options;
    } catch (e) {
      this.showModel = false;
      this.appendSystem(`读取模型失败：${(e as Error).message}`);
    }
    this.modelLoading = false;
  }

  private async pickModel(o: LocalModelOption): Promise<void> {
    if (!this.hub) {
      return;
    }
    this.showModel = false;
    try {
      await hubClient.setLocalModel(this.hub, o.model);
      const info: LocalModelInfo = await hubClient.getLocalModel(this.hub);
      this.appendSystem(`模型已切换：${info.model}（provider ${info.provider}）`);
    } catch (e) {
      this.appendSystem(`切换失败：${(e as Error).message}`);
    }
  }

  private setEffort(v: string): void {
    this.effort = v;
    const s = settingsStore.get();
    s.effort = v;
    settingsStore.save(s).catch(() => {});
    this.showEffort = false;
  }

  private async handleCommand(text: string): Promise<boolean> {
    if (!text.startsWith('/')) {
      return false;
    }
    const parts = text.split(' ');
    const cmd = parts[0].toLowerCase();
    const rest = text.slice(cmd.length).trim();
    if (cmd === '/new' || cmd === '/clear') {
      await this.newSession();
      return true;
    }
    if (cmd === '/resume' || cmd === '/sessions') {
      await this.loadSessions();
      return true;
    }
    if (cmd === '/rename') {
      if (rest.length > 0) {
        await this.renameCurrent(rest);
      } else {
        this.renameText = '';
        this.showRename = true;
      }
      return true;
    }
    if (cmd === '/compact') {
      await this.compact();
      return true;
    }
    if (cmd === '/effort') {
      if (['low', 'medium', 'high', 'xhigh', 'max'].indexOf(rest) >= 0) {
        this.setEffort(rest);
      } else {
        this.showEffort = true;
      }
      return true;
    }
    if (cmd === '/model') {
      if (!this.hub || !isLocalHub(this.hub)) {
        this.appendSystem('模型切换只支持本地 Agent；云端 Hub 的模型请在对应网关设置。');
        return true;
      }
      if (rest.length > 0) {
        try {
          await hubClient.setLocalModel(this.hub, rest);
          const info: LocalModelInfo = await hubClient.getLocalModel(this.hub);
          this.appendSystem(`模型已切换：${info.model}（provider ${info.provider}）`);
        } catch (e) {
          this.appendSystem(`模型操作失败：${(e as Error).message}`);
        }
      } else {
        await this.openModelPicker();
      }
      return true;
    }
    if (cmd === '/say') {
      voicePipeline.simulateFinal(rest).catch(() => {});
      return true;
    }
    if (cmd === '/pcmtest') {
      voicePipeline.testPcm().catch((e: Error) => {
        this.appendSystem(`PCM 测试失败：${e.message}`);
      });
      return true;
    }
    if (cmd === '/status') {
      let extra: string = '';
      if (this.hub && isLocalHub(this.hub)) {
        try {
          const info = await hubClient.getLocalModel(this.hub);
          extra = `\n模型：${info.model} @ ${info.provider}`;
        } catch (e) {
          extra = '';
        }
      }
      this.appendSystem(`Hub：${this.hubName}${extra}\n会话：${this.convId || '未建立'}\n权限：${this.permissionLabel()} · 显示：${this.displayLabel()} · 强度：${this.effort}`);
      return true;
    }
    if (cmd === '/help') {
      this.appendSystem('可用命令：\n/new 新会话\n/resume 会话列表\n/rename 名字\n/compact 压缩上下文\n/model [模型名] 切换本地模型\n/effort low|medium|high|xhigh|max\n/status 当前状态');
      return true;
    }
    this.appendSystem(`不支持的命令：${cmd}\n输入 /help 查看可用命令`);
    return true;
  }

  private async send(): Promise<void> {
    const text = this.input.trim();
    if (!text || !this.hub) {
      return;
    }
    const sess: AgentSession | null = this.ensureActiveSession();
    if (!sess) {
      return;
    }
    // 以页面当前话题为准回填内存会话：resume/切话题后如果这里的 convId 或消息
    // 还是旧的，发送时会把屏幕上的历史消息覆盖掉
    if (this.activeKey === sess.key) {
      sess.convId = this.convId;
      sess.convTitle = this.convTitle;
      sess.messages = this.messages;
    }
    // 正在回答：先排队，当前轮结束后自动发
    if (sess.sending) {
      if (text.charAt(0) === '/') {
        this.statusLine = '正在回答，命令等本轮结束后再发';
        return;
      }
      sess.queue = sess.queue.concat([text]);
      this.queue = sess.queue.slice();
      this.input = '';
      this.statusLine = sess.sendFailed
        ? `上一条发送失败，点重试优先重发（新消息已排队 ${sess.queue.length} 条）`
        : `已排队 ${sess.queue.length} 条，等当前回答结束自动发送`;
      return;
    }
    if (await this.handleCommand(text)) {
      this.input = '';
      return;
    }
    if (!this.hub.token && !isLocalHub(this.hub)) {
      this.statusLine = '请先到设置里填 Hub Token';
      return;
    }
    this.input = '';
    this.statusLine = '';
    await this.dispatchFor(sess, text);
  }

  private async dispatchFor(sess: AgentSession, text: string, skipEcho: boolean = false, clientMsgId: string = ''): Promise<void> {
    const hub: HubConfig | null = this.hub;
    if (!hub || sess.sending) {
      return;
    }
    if (!sess.convId) {
      try {
        const title = this.phoneTitle('对话');
        const conv: HubConversation = await hubClient.createConversation(hub, title, sess.agentId);
        sess.convId = conv.id;
        sess.convTitle = conv.title || title;
        if (this.activeKey === sess.key) {
          this.convId = sess.convId;
          this.convTitle = sess.convTitle;
        }
        await settingsStore.setConversationId(sess.key, sess.convId);
        // 新建的会话也要套用当前权限档位，否则第一条消息会按默认 auto 跑
        await this.applyModesFor(sess.convId);
      } catch (e) {
        if (this.activeKey === sess.key) {
          this.statusLine = `创建会话失败：${(e as Error).message}`;
        }
        return;
      }
    }
    sess.sending = true;
    sess.partial = '';
    sess.pendingText = text;
    sess.pendingMsgId = clientMsgId.length > 0 ? clientMsgId : this.newClientMsgId();
    sess.streamDead = false;
    sess.sendFailed = false;
    if (this.activeKey === sess.key) {
      this.sending = true;
      this.partial = '';
      this.sendRetry = false;
      this.statusLine = '';
    }
    this.syncBlink();
    this.startChatBackground();
    const userMsg: HubMessage = {
      id: `u${Date.now()}`,
      role: 'user',
      content: text,
      ts: Date.now()
    };
    if (!skipEcho) {
      sess.messages = sess.messages.concat([userMsg]);
      if (this.activeKey === sess.key) {
        this.messages = sess.messages;
        this.scrollBottom();
      }
    }
    const key: string = sess.key;
    const token: StreamToken = hubClient.streamSend(hub, sess.convId, text, {
      onDelta: (delta: string) => {
        sess.partial += delta;
        if (this.activeKey === key) {
          this.partial = sess.partial;
          if (this.statusLine.startsWith('网络不稳定') || this.statusLine === '正在重试连接模型服务…') {
            this.statusLine = '';
          }
          this.followBottom();
        }
      },
      onStatus: (text: string) => {
        if (this.activeKey === key) {
          this.statusLine = text;
        }
      },
      onTool: (name: string, detail: string) => {
        const toolMsg: HubMessage = {
          id: `t${Date.now()}-${Math.floor(Math.random() * 1000)}`,
          role: 'assistant',
          content: '',
          ts: Date.now(),
          meta: { kind: 'tool', name: name, detail: detail }
        };
        sess.messages = sess.messages.concat([toolMsg]);
        if (this.activeKey === key) {
          this.messages = sess.messages;
          this.followBottom();
        }
      },
      onDone: () => {
        const raw: string = sess.partial;
        const blocks: string[] = extractPhoneBlocks(raw);
        if (settingsStore.get().allowPhoneActions && blocks.length > 0) {
          const ctx = getContext(this) as common.UIAbilityContext;
          for (const b of blocks) {
            const cmd = parsePhoneBlock(b);
            if (cmd) {
              executePhoneCommand(ctx, cmd).then((r) => {
                promptAction.showToast({ message: r.message });
              }).catch(() => {});
            }
          }
        }
        const replyText: string = stripPhoneBlocks(raw).trim();
        if (replyText.length > 0) {
          const reply: HubMessage = {
            id: `a${Date.now()}`,
            role: 'assistant',
            content: replyText,
            ts: Date.now()
          };
          sess.messages = sess.messages.concat([reply]);
        }
        sess.partial = '';
        sess.sending = false;
        sess.stream = null;
        sess.pendingText = '';
        sess.pendingMsgId = '';
        sess.streamDead = false;
        sess.sendFailed = false;
        if (this.activeKey === key) {
          this.messages = sess.messages;
          this.partial = '';
          this.sending = false;
          this.stream = null;
          this.sendRetry = false;
          if (this.statusLine.startsWith('网络不稳定') || this.statusLine === '正在重试连接模型服务…') {
            this.statusLine = '';
          }
          this.refreshOutbox();
          this.followBottom();
        }
        this.syncBlink();
        this.notifySessionDone(sess, replyText.length > 0 ? replyText : '回答完成');
        this.pumpQueueFor(sess);
        this.stopChatBackgroundIfIdle();
      },
      onError: (message: string) => {
        // 本地 Agent（127.0.0.1）：请求失败/超时直接可见提示 + 重试，不进入云端 Hub 的断线对账流程
        if (this.hub && isLocalHub(this.hub)) {
          const localMsg: string = message.indexOf('timeout') >= 0 ? '模型响应超时' : message;
          this.failSend(sess, key, localMsg);
          return;
        }
        // 断网/超时不算「回答出错」：任务还在 Hub 上跑，或者根本没发出去。
        // 先按连接丢失处理，立刻和服务端对账（补发 / 等结果），别甩一条「超时」误导人
        const low: string = message.toLowerCase();
        const connLost: boolean = low.indexOf('timeout') >= 0 || message.indexOf('超时') >= 0 ||
          low.indexOf('connect') >= 0 || low.indexOf('network') >= 0 ||
          low.indexOf('econn') >= 0 || low.indexOf('reset') >= 0 || message.indexOf('断开') >= 0;
        const fg: boolean = AppStorage.get<boolean>('appForeground') ?? true;
        if (!fg || connLost) {
          sess.stream = null;
          sess.streamDead = true;
          if (this.activeKey === key) {
            this.stream = null;
            this.statusLine = '连接中断，正在重试发送…';
          }
          this.reconcileSend();
          return;
        }
        // 会话在别处被删了：网关对已删除会话回 500/404，确认后换新会话重发
        const codeErr: number = message.startsWith('HTTP ') ? Number(message.slice(5)) : 0;
        if (codeErr === 404 || codeErr === 500) {
          this.recoverMissingConv(sess, key, message);
          return;
        }
        this.failSend(sess, key, message);
      }
    }, this.effort, sess.pendingMsgId);
    sess.stream = token;
    if (this.activeKey === key) {
      this.stream = token;
    }
  }

  private notifySessionDone(sess: AgentSession, text: string): void {
    const fg: boolean = AppStorage.get<boolean>('appForeground') ?? true;
    if (fg && this.activeKey === sess.key) {
      return;
    }
    const who: string = sess.agentName.length > 0 ? sess.agentName : sess.agentId;
    const topic: string = sess.convTitle.length > 0 ? ` · ${sess.convTitle}` : '';
    notifyBackgroundDone(`Jarvis · ${who}`, (text || '回答完成') + topic).catch(() => {});
  }

  private async pumpQueueFor(sess: AgentSession): Promise<void> {
    if (sess.sending || sess.queue.length === 0) {
      return;
    }
    const next: string = sess.queue[0];
    sess.queue = sess.queue.slice(1);
    if (this.activeKey === sess.key) {
      this.queue = sess.queue.slice();
    }
    await this.dispatchFor(sess, next);
  }

  private stopChatBackgroundIfIdle(): void {
    for (const s of this.agentSessions.values()) {
      if (s.sending) {
        return;
      }
    }
    this.stopChatBackground();
  }

  private startChatBackground(): void {
    try {
      chatBackground.start(getContext(this) as common.UIAbilityContext).catch(() => {});
    } catch (e) {
      // 后台任务失败不阻塞发送
    }
  }

  private stopChatBackground(): void {
    try {
      chatBackground.stop(getContext(this) as common.UIAbilityContext).catch(() => {});
    } catch (e) {
      // ignore
    }
  }

  private notifyIfBackground(text: string): void {
    const fg: boolean = AppStorage.get<boolean>('appForeground') ?? true;
    if (fg) {
      return;
    }
    const who: string = this.agentName.length > 0 ? this.agentName : (this.currentAgentId || 'Jarvis');
    const topic: string = this.convTitle.length > 0 ? ` · ${this.convTitle}` : '';
    notifyBackgroundDone(`Jarvis · ${who}`, (text || '回答完成') + topic).catch(() => {});
  }

  // 停止当前回答：断 SSE + 通知后端 kill worker + 清排队；保留已收到的部分文字
  private async stopSending(): Promise<void> {
    if (this.advanceTimer >= 0) {
      clearTimeout(this.advanceTimer);
      this.advanceTimer = -1;
    }
    const sess: AgentSession | null = this.activeSession();
    if (!sess) {
      return;
    }
    const hub: HubConfig | null = this.hub;
    const id: string = sess.convId;
    if (sess.stream) {
      sess.stream.cancel();
      sess.stream = null;
    }
    if (sess.partial.trim().length > 0) {
      sess.messages = sess.messages.concat([{
        id: `a${Date.now()}`,
        role: 'assistant',
        content: sess.partial,
        ts: Date.now()
      }]);
    }
    sess.partial = '';
    sess.sending = false;
    sess.pendingText = '';
    sess.pendingMsgId = '';
    sess.queue = [];
    this.messages = sess.messages;
    this.partial = '';
    this.sending = false;
    this.stream = null;
    this.queue = [];
    this.escAt = 0;
    this.statusLine = '已停止';
    this.syncBlink();
    this.stopChatBackgroundIfIdle();
    this.scrollBottom();
    if (hub && id.length > 0) {
      try {
        await hubClient.stop(hub, id);
      } catch (e) {
        // 后端可能已经结束，忽略
      }
      setTimeout(() => {
        this.openConversationFast(hub, id, sess.convTitle).catch(() => {});
      }, 400);
    }
  }

  // ESC：一下把排队下一条提前发；连按两下停止并清空排队
  private onEsc(): void {
    const sess: AgentSession | null = this.activeSession();
    if (!sess || !sess.sending) {
      return;
    }
    const now: number = Date.now();
    if (now - this.escAt < 700) {
      this.escAt = 0;
      this.stopSending();
      return;
    }
    this.escAt = now;
    if (sess.queue.length > 0) {
      this.advanceQueue();
    } else {
      this.statusLine = '再按一次 ESC 停止';
      setTimeout(() => {
        if (this.sending && Date.now() - this.escAt >= 700) {
          this.statusLine = '';
        }
      }, 800);
    }
  }

  // 中断当前轮，保留排队，随后立刻发下一条
  private async advanceQueue(): Promise<void> {
    const sess: AgentSession | null = this.activeSession();
    if (!sess || !sess.sending || sess.queue.length === 0) {
      return;
    }
    const hub: HubConfig | null = this.hub;
    const id: string = sess.convId;
    if (sess.stream) {
      sess.stream.cancel();
      sess.stream = null;
    }
    if (sess.partial.trim().length > 0) {
      sess.messages = sess.messages.concat([{
        id: `a${Date.now()}`,
        role: 'assistant',
        content: sess.partial,
        ts: Date.now()
      }]);
    }
    sess.partial = '';
    sess.sending = false;
    this.messages = sess.messages;
    this.partial = '';
    this.sending = false;
    this.stream = null;
    this.statusLine = '排队消息提前发送';
    if (hub && id.length > 0) {
      try {
        await hubClient.stop(hub, id);
      } catch (e) {
        // 忽略
      }
    }
    if (this.advanceTimer >= 0) {
      clearTimeout(this.advanceTimer);
    }
    this.advanceTimer = setTimeout(() => {
      this.advanceTimer = -1;
      this.pumpQueueFor(sess);
    }, 350);
  }

  private displayLabel(): string {
    if (this.displayMode === 'full') {
      return '完整';
    }
    if (this.displayMode === 'simple') {
      return '精简';
    }
    return '适中';
  }

  private permissionLabel(): string {
    if (this.permission === 'read') {
      return '只读';
    }
    if (this.approvalMode === 'yolo') {
      return '完全';
    }
    return '自动';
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
    this.showPermission = false;
    // 权限档位要持久化，否则切页/重启后被 onPageShow 用旧值覆盖回去
    const s = settingsStore.get();
    s.permission = this.permission;
    s.approvalMode = this.approvalMode;
    settingsStore.save(s).catch(() => {});
    this.applyModes();
  }

  private sizeLabel(n: number): string {
    if (n > 1024 * 1024) {
      return `${(n / 1024 / 1024).toFixed(1)}MB`;
    }
    if (n > 1024) {
      return `${Math.round(n / 1024)}KB`;
    }
    return `${n}B`;
  }

  // ---- 文件传输（hub 的会话工作区：inbox 上传，outbox 下载）----
  // 选择器返回的 uri 末段可能是 percent-encoding，这里还原成可读文件名，
  // 保证上传后的名字和聊天里写的路径一致。
  private nameFromUri(uri: string): string {
    let name: string = uri;
    const slash: number = name.lastIndexOf('/');
    if (slash >= 0) { name = name.slice(slash + 1); }
    try { name = decodeURIComponent(name); } catch (e) { /* 保持原样 */ }
    return name;
  }

  private async pickAndUpload(): Promise<void> {
    this.showAttach = false;
    if (!this.hub) {
      return;
    }
    try {
      const p = new picker.DocumentViewPicker(getContext(this) as common.UIAbilityContext);
      const uris = await p.select({ maxSelectNumber: 9 });
      if (!uris || uris.length === 0) {
        return;
      }
      const items: PendingUpload[] = [];
      for (const uri of uris) {
        items.push({ uri: uri, name: this.nameFromUri(uri) });
      }
      await this.uploadMany(items, false);
    } catch (e) {
      this.fileBusy = '';
      this.statusLine = `上传失败：${(e as Error).message}`;
    }
  }

  private async pickAndUploadImage(): Promise<void> {
    this.showAttach = false;
    if (!this.hub) {
      return;
    }
    try {
      const p = new photoAccessHelper.PhotoViewPicker();
      const options: photoAccessHelper.PhotoSelectOptions = {
        MIMEType: photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE,
        maxSelectNumber: 9
      };
      const result: photoAccessHelper.PhotoSelectResult = await p.select(options);
      if (!result.photoUris || result.photoUris.length === 0) {
        return;
      }
      const items: PendingUpload[] = [];
      for (const uri of result.photoUris) {
        let name: string = this.nameFromUri(uri);
        if (!/\.(png|jpe?g|gif|webp|bmp|heic|heif)$/i.test(name)) {
          name = 'photo-' + String(Date.now()) + '-' + String(items.length + 1) + '.jpg';
        }
        items.push({ uri: uri, name: name });
      }
      await this.uploadMany(items, true);
    } catch (e) {
      this.fileBusy = '';
      this.statusLine = `上传图片失败：${(e as Error).message}`;
    }
  }

  private async uploadMany(items: PendingUpload[], isImage: boolean): Promise<void> {
    if (items.length === 0) {
      return;
    }
    if (!await this.ensureConversation()) {
      return;
    }
    let ok: number = 0;
    let fail: number = 0;
    const names: string[] = [];
    for (let i = 0; i < items.length; i++) {
      this.fileBusy = `上传 ${i + 1}/${items.length}：${items[i].name}…`;
      const good: boolean = await this.uploadOne(items[i].uri, items[i].name, isImage);
      if (good) {
        ok++;
        names.push(items[i].name);
      } else {
        fail++;
      }
    }
    this.fileBusy = '';
    if (fail > 0) {
      promptAction.showToast({ message: `已上传 ${ok} 个，失败 ${fail} 个` });
    } else {
      promptAction.showToast({ message: `已上传 ${ok} 个` });
    }
    if (ok > 0) {
      // 本地 Hub 的会话文件固定落在 fan/inbox/<会话ID>/；把准确路径写进消息，
      // fan 不用再翻目录，也能直接对图片调用 image_look 做 OCR。
      const local: boolean = this.hub !== null && isLocalHub(this.hub);
      const paths: string[] = [];
      if (local && this.convId.length > 0) {
        for (let i = 0; i < names.length; i++) {
          paths.push(`inbox/${this.convId}/${names[i]}`);
        }
      }
      const pathLine: string = paths.length > 0 ? `\n路径：${paths.join('、')}` : '';
      this.input = isImage
        ? `我上传了 ${ok} 张图片：${names.join('、')}${pathLine}\n帮我看看，图片里的文字请做 OCR`
        : `我上传了 ${ok} 个文件：${names.join('、')}${pathLine}\n帮我处理这些文件`;
    }
  }

  private async uploadOne(uri: string, name: string, isImage: boolean): Promise<boolean> {
    let file: fs.File | null = null;
    try {
      file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const stat = fs.statSync(file.fd);
      if (stat.size > 100 * 1024 * 1024) {
        fs.closeSync(file);
        file = null;
        promptAction.showToast({ message: `${name} 超过 100MB，已跳过` });
        return false;
      }
      const buf = new ArrayBuffer(stat.size);
      const read = fs.readSync(file.fd, buf);
      fs.closeSync(file);
      file = null;
      if (read !== stat.size) {
        promptAction.showToast({ message: `${name} 读取不完整，已跳过` });
        return false;
      }
      const helper = new util.Base64Helper();
      const b64 = helper.encodeToStringSync(new Uint8Array(buf));
      await hubClient.uploadFile(this.hub as HubConfig, this.convId, name, b64);
      return true;
    } catch (e) {
      if (file) {
        try { fs.closeSync(file); } catch (e2) { /* ignore */ }
      }
      promptAction.showToast({ message: `${name} 上传失败：${(e as Error).message}` });
      return false;
    }
  }

  private async openFiles(): Promise<void> {
    this.showAttach = false;
    if (!this.hub || !this.convId) {
      this.statusLine = '先发一条消息建立会话';
      return;
    }
    this.showFiles = true;
    this.fileBusy = '读取中…';
    try {
      const f = await hubClient.listFiles(this.hub, this.convId);
      this.inbox = f.inbox;
      this.outbox = f.outbox;
    } catch (e) {
      this.statusLine = `读取文件失败：${(e as Error).message}`;
    }
    this.fileBusy = '';
  }

  private isImage(name: string): boolean {
    return /\.(png|jpe?g|gif|webp|bmp)$/i.test(name);
  }

  // 文件名来自服务端：去掉路径分隔符，避免写到应用目录之外
  private safeName(name: string): string {
    const n = String(name || '').replace(/[\\/]/g, '_').replace(/^\.+/, '');
    return n.length > 0 ? n : 'file';
  }

  // 拉当前会话 outbox，并把图片解码成 PixelMap，直接显示在聊天里
  // 切话题/回页面时别和消息、标题、状态请求挤在一起：晚 400ms 再拉文件
  private scheduleOutboxRefresh(): void {
    if (this.outboxTimer >= 0) {
      clearTimeout(this.outboxTimer);
    }
    this.outboxTimer = setTimeout(() => {
      this.outboxTimer = -1;
      this.refreshOutbox();
    }, 400);
  }

  private async refreshOutbox(): Promise<void> {
    if (!this.hub || !this.convId) {
      return;
    }
    // 会话随时可能被切走：固定住本次请求身份，返回后不一致就丢弃
    const hub = this.hub;
    const cid = this.convId;
    try {
      const f = await hubClient.listFiles(hub, cid);
      if (this.hub !== hub || this.convId !== cid) {
        return;
      }
      this.outbox = f.outbox;
      const seen = new Set<string>();
      for (const file of this.outbox) {
        if (!this.isImage(file.name)) {
          continue;
        }
        seen.add(file.name);
        // 同名文件被覆盖（尺寸/时间变了）就丢掉旧图重新解码
        const sig = `${file.size}|${file.mtime || ''}`;
        if (this.outPixSig.get(file.name) !== sig) {
          this.outPix.delete(file.name);
          this.outPixSig.set(file.name, sig);
        }
        if (this.outPix.has(file.name)) {
          continue;
        }
        try {
          const c = await hubClient.downloadFile(hub, cid, 'outbox', file.name);
          const bytes = new util.Base64Helper().decodeSync(c.data);
          const src = image.createImageSource(bytes.buffer as ArrayBuffer);
          const pm = await src.createPixelMap();
          src.release();
          if (this.hub !== hub || this.convId !== cid) {
            return;
          }
          this.outPix.set(file.name, pm);
        } catch (e) {
          // 单张解码失败不影响其它文件
        }
      }
      // 已经不存在的文件不留在缓存里
      for (const k of Array.from(this.outPix.keys())) {
        if (!seen.has(k)) {
          this.outPix.delete(k);
          this.outPixSig.delete(k);
        }
      }
      this.outVer++;
    } catch (e) {
      // outbox 读不到就算了
    }
  }

  private mimeOf(ext: string): string {
    if (ext === 'pdf') return 'application/pdf';
    if (ext === 'doc') return 'application/msword';
    if (ext === 'docx') return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    if (ext === 'xls') return 'application/vnd.ms-excel';
    if (ext === 'xlsx') return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    if (ext === 'ppt') return 'application/vnd.ms-powerpoint';
    if (ext === 'pptx') return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
    if (ext === 'md') return 'text/markdown';
    if (ext === 'csv') return 'text/csv';
    if (ext === 'json') return 'application/json';
    return 'text/plain';
  }

  // 调系统/第三方应用打开（优先 WPS，接不住再用系统查看器）
  private async openWithApp(path: string, name: string): Promise<boolean> {
    const dot = name.lastIndexOf('.');
    const ext = dot >= 0 ? name.slice(dot + 1).toLowerCase() : '';
    const ctx = getContext(this) as common.UIAbilityContext;
    const uri = fileUri.getUriFromPath(path);
    // 1. 指定 WPS
    try {
      const wantWps: Want = {
        action: 'ohos.want.action.viewData',
        uri: uri,
        type: this.mimeOf(ext),
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
        bundleName: 'cn.wps.mobileoffice.hap'
      };
      await ctx.startAbility(wantWps);
      return true;
    } catch (e) {
      // WPS 没装或不支持这个类型
    }
    // 2. 交给系统挑一个能打开的应用
    try {
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: uri,
        type: this.mimeOf(ext),
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION
      };
      await ctx.startAbility(want);
      return true;
    } catch (e) {
      return false;
    }
  }

  // 点文件先预览；长按才下载
  private async previewFile(f: HubFile): Promise<void> {
    if (!this.hub) {
      return;
    }
    if (this.isImage(f.name) && this.outPix.has(f.name)) {
      this.previewText = '';
      this.previewName = f.name;
      this.previewOpen = true;
      return;
    }
    const dot = f.name.lastIndexOf('.');
    const ext = dot >= 0 ? f.name.slice(dot + 1).toLowerCase() : '';
    try {
      const c = await hubClient.downloadFile(this.hub, this.convId, 'outbox', f.name);
      const bytes = new util.Base64Helper().decodeSync(c.data);
      const ctx = getContext(this) as common.UIAbilityContext;
      const path = `${ctx.cacheDir}/${this.safeName(f.name)}`;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, bytes.buffer);
      fs.closeSync(file);
      // 优先交给 WPS / 系统应用打开；没有应用能接再退回内置预览
      if (await this.openWithApp(path, f.name)) {
        return;
      }
      // 纯文本类直接内置预览
      if (['txt', 'md', 'json', 'csv', 'log', 'yaml', 'yml', 'xml'].indexOf(ext) >= 0) {
        try {
          const dec = util.TextDecoder.create('utf-8');
          this.previewText = dec.decodeToString(new Uint8Array(bytes.buffer));
        } catch (e2) {
          this.previewText = '(无法解码，长按可下载)';
        }
        this.previewName = f.name;
        this.previewOpen = true;
        return;
      }
      // 其它格式：内置展示信息（系统查看器读不到沙箱缓存，容易“预览失败”）
      this.previewText = `文件：${f.name}\n大小：${f.size} B\n\n该格式暂不支持内置预览，长按可下载。`;
      this.previewName = f.name;
      this.previewOpen = true;
    } catch (e) {
      promptAction.showToast({ message: '预览失败，长按可下载' });
    }
  }

  private async download(f: HubFile, scope: string): Promise<void> {
    if (!this.hub) {
      return;
    }
    this.fileBusy = `下载 ${f.name}…`;
    try {
      const c = await hubClient.downloadFile(this.hub, this.convId, scope, f.name);
      const bytes = new util.Base64Helper().decodeSync(c.data);
      const ctx = getContext(this) as common.UIAbilityContext;
      const path = `${ctx.filesDir}/${this.safeName(f.name)}`;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, bytes.buffer);
      fs.closeSync(file);
      this.fileBusy = '';
      promptAction.showToast({ message: `已存到应用目录：${f.name}` });
    } catch (e) {
      this.fileBusy = '';
      this.statusLine = `下载失败：${(e as Error).message}`;
    }
  }

  // 命令清单里点一条，关掉清单再执行
  private runCommand(cmd: string): void {
    this.showCommands = false;
    this.handleCommand(cmd).catch((e: Error) => {
      this.statusLine = `命令失败：${e.message}`;
    });
  }

  private setDisplay(mode: string): void {    this.displayMode = mode;
    this.showDisplay = false;
    const s = settingsStore.get();
    s.displayMode = mode;
    settingsStore.save(s);
    this.applyModes();
  }

  private fmtTime(ts: number): string {
    const d = new Date(ts || Date.now());
    const p2 = (n: number): string => n < 10 ? `0${n}` : `${n}`;
    return `${p2(d.getHours())}:${p2(d.getMinutes())}`;
  }

  // 只在间隔超过 10 分钟时显示一次时间，基本不占空间
  private showTime(m: HubMessage, index: number): boolean {
    if (index === 0) {
      return true;
    }
    const prev = this.messages[index - 1];
    if (!prev || !prev.ts || !m.ts) {
      return false;
    }
    return Math.abs(m.ts - prev.ts) >= 10 * 60 * 1000;
  }

  // 轻量去 markdown 标记，手机上看着干净些
  private plainText(t: string): string {
    // Agent 的手机动作块不展示
    t = stripPhoneBlocks(t);
    // 附件/图片的 base64 不要直接铺满屏
    if (t.indexOf('data:image/') >= 0) {
      return '［图片］';
    }
    if (t.length > 400 && !/\s\S*\s/.test(t.trim()) && /^[A-Za-z0-9+/=\s]+$/.test(t)) {
      return '［附件］';
    }
    return t.replace(/\*\*/g, '').replace(/`/g, '').replace(/^#{1,6}\s*/gm, '');
  }

  private blocksOf(content: string): MsgBlock[] {
    const key: string = content || '';
    const hit: MsgBlock[] | undefined = this.blockCache.get(key);
    if (hit) {
      return hit;
    }
    const parsed: MsgBlock[] = parseMessageBlocks(key);
    if (this.blockCache.size > 80) {
      this.blockCache.clear();
    }
    this.blockCache.set(key, parsed);
    return parsed;
  }

  // 从工具参数里捞出绝对路径，用来显示「在哪儿跑的」
  private toolWhere(detail: string): string {
    const m = detail.match(/["'](\/[^"']+)["']/);
    return m ? m[1] : '';
  }

  // 从消息里提取 http(s) 链接，供点击直接打开
  private linksOf(t: string): string[] {
    const out: string[] = [];
    const re: RegExp = /https?:\/\/[^\s<>"'）)】\]]+/g;
    let m: RegExpExecArray | null = re.exec(t || '');
    while (m !== null) {
      let u: string = m[0];
      while (u.length > 0 && '。，、；：！？.,;:!?)]}'.indexOf(u.charAt(u.length - 1)) >= 0) {
        u = u.slice(0, u.length - 1);
      }
      if (u.length > 8 && out.indexOf(u) < 0) {
        out.push(u);
      }
      if (out.length >= 4) {
        break;
      }
      m = re.exec(t || '');
    }
    return out;
  }

  private openLink(url: string): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    ctx.startAbility({ action: 'ohos.want.action.viewData', uri: url }).catch(() => {
      promptAction.showToast({ message: '打开链接失败' });
    });
  }

  @Builder
  linkRow(url: string) {
    Row() {
      Text(url)
        .fontSize(12)
        .fontColor('#6FBEFF')
        .decoration({ type: TextDecorationType.Underline, color: '#336FBEFF' })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor('#0F141D')
    .borderRadius(10)
    .onClick(() => {
      this.openLink(url);
    })
  }

  @Builder
  linkList(t: string) {
    if (this.linksOf(t).length > 0) {
      Column() {
        ForEach(this.linksOf(t), (u: string) => {
          this.linkRow(u)
        }, (u: string) => u)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .margin({ top: 4 })
    }
  }

  @Builder
  monoView(text: string) {
    Scroll() {
      Column() {
        ForEach(text.split('\n'), (ln: string, idx: number) => {
          Text(ln.length > 0 ? ln : ' ')
            .fontSize(11)
            .fontFamily('monospace')
            .fontColor('#C9D7E8')
            .lineHeight(16)
            .maxLines(1)
        }, (ln: string, idx: number) => `${idx}-${ln.length}-${ln.slice(0, 8)}`)
      }
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Auto)
    .backgroundColor('#0B1018')
    .borderRadius(8)
    .margin({ top: 6, bottom: 6 })
    .width('100%')
  }

  @Builder
  tableView(b: MsgBlock) {
    Scroll() {
      Column() {
        Row() {
          ForEach(b.headers, (h: string, ci: number) => {
            Text(h)
              .fontSize(12)
              .fontWeight(FontWeight.Bold)
              .fontColor('#D8F7FF')
              .padding({ left: 8, right: 8, top: 7, bottom: 7 })
              .width(ci < b.colWidths.length ? b.colWidths[ci] : 90)
              .backgroundColor('#16283A')
              .border({ width: { right: 1, bottom: 1 }, color: '#26384A' })
          }, (h: string, ci: number) => `h-${ci}-${h}`)
        }
        .alignItems(VerticalAlign.Top)
        ForEach(b.rows, (row: string[], ri: number) => {
          Row() {
            ForEach(row, (cell: string, ci: number) => {
              Text(cell)
                .fontSize(11)
                .fontColor('#C9D7E8')
                .lineHeight(16)
                .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                .width(ci < b.colWidths.length ? b.colWidths[ci] : 90)
                .backgroundColor(ri % 2 === 0 ? '#101722' : '#0D131C')
                .border({ width: { right: 1, bottom: 1 }, color: '#1E2A3A' })
            }, (cell: string, ci: number) => `r-${ri}-${ci}-${cell}`)
          }
          .alignItems(VerticalAlign.Top)
        }, (row: string[], ri: number) => `row-${ri}`)
      }
      .border({ width: 1, color: '#26384A' })
      .borderRadius(8)
      .clip(true)
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Auto)
    .margin({ top: 6, bottom: 6 })
    .width('100%')
  }

  @Builder
  messageRow(m: HubMessage, index: number) {
    if (this.showTime(m, index)) {
      Text(this.fmtTime(m.ts))
        .fontSize(10)
        .fontColor('#44505F')
        .width('100%')
        .textAlign(TextAlign.Center)
        .margin({ top: 6, bottom: 6 })
    }
    if (m.meta && m.meta.kind === 'tool') {
      if (this.displayMode !== 'simple') {
        Row() {
          Image($r('app.media.ic_tool'))
            .width(14)
            .height(14)
            .fillColor('#6FBEFF')
            .draggable(false)
            .margin({ top: 2 })
          Column() {
            Text(m.meta.name || '工具')
              .fontSize(12)
              .fontColor('#A8B6C9')
              .width('100%')
            if (this.displayMode === 'full' && m.meta.detail && m.meta.detail.length > 0) {
              Text(m.meta.detail)
                .fontSize(11)
                .fontColor('#71809A')
                .width('100%')
                .margin({ top: 4 })
                .copyOption(CopyOptions.LocalDevice)
              if (this.toolWhere(m.meta.detail).length > 0) {
                Text(`位置 · ${this.toolWhere(m.meta.detail)}`)
                  .fontSize(11)
                  .fontColor('#5C6A7D')
                  .width('100%')
                  .margin({ top: 3 })
              }
            } else if (m.meta.detail && m.meta.detail.length > 0) {
              Text(m.meta.detail.replace(/\s+/g, ' '))
                .fontSize(11)
                .fontColor('#71809A')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
                .margin({ top: 3 })
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          .margin({ left: 8 })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 10, bottom: 10 })
        .backgroundColor('#0F141D')
        .borderRadius(12)
        .margin({ bottom: 10 })
      }
    } else if (m.role === 'user') {
      Row() {
        Blank()
        Text(m.content)
          .fontSize(15)
          .fontColor('#FFFFFF')
          .lineHeight(22)
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .backgroundColor('#2563EB')
          .borderRadius({ topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 6 })
          .constraintSize({ maxWidth: '78%' })
          .copyOption(CopyOptions.LocalDevice)
      }
      .width('100%')
      .margin({ bottom: 10 })
    } else {
      Row() {
        Column() {
          Column() {
            ForEach(this.blocksOf(m.content), (b: MsgBlock, bi: number) => {
              if (b.kind === 'table') {
                this.tableView(b)
              } else if (b.kind === 'mono') {
                this.monoView(b.text)
              } else {
                Text(this.plainText(b.text))
                  .fontSize(15)
                  .fontColor('#E6EDF7')
                  .lineHeight(22)
                  .copyOption(CopyOptions.LocalDevice)
              }
            }, (b: MsgBlock, bi: number) => `${bi}-${b.kind}-${b.text.length}-${b.rows.length}`)
          }
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .backgroundColor('#141A24')
          .borderRadius({ topLeft: 18, topRight: 18, bottomLeft: 6, bottomRight: 18 })
          .constraintSize({ maxWidth: '100%' })
          // 消息里的链接：点一下直接用浏览器打开
          this.linkList(this.plainText(m.content))
        }
        .alignItems(HorizontalAlign.Start)
        .constraintSize({ maxWidth: '84%' })
        Blank()
      }
      .width('100%')
      .margin({ bottom: 10 })
    }
  }

  build() {
    Stack() {
      // PiP 需要一个真实 XComponent 的 surface；1x1 隐藏，只作承载
      XComponent({ id: 'pipSurface', type: XComponentType.SURFACE, controller: this.pipController })
        .width(1)
        .height(1)
        .opacity(0.01)
      Column() {
        // 顶部两行：第一行 历史 + 会话名 + 功能图标；第二行 常驻 Agent 芯片占满整行
        Column() {
          Row() {
            IconButton({
              icon: $r('app.media.ic_history'),
              box: 28,
              iconRatio: 0.57,
              tint: '#B4C2D4',
              bg: '#00000000',
              action: () => {
                this.loadSessions();
              }
            })
            Text(this.convTitle.length > 0 ? this.convTitle : '新对话')
              .fontSize(14)
              .fontColor('#EDF2FA')
              .fontWeight(FontWeight.Medium)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
              .margin({ left: 4 })
            IconButton({
              icon: $r('app.media.ic_plus'),
              box: 28,
              iconRatio: 0.57,
              tint: '#B4C2D4',
              bg: '#00000000',
              action: () => {
                this.newSession();
              }
            })
            IconButton({
              icon: $r('app.media.ic_terminal'),
              box: 28,
              iconRatio: 0.57,
              tint: '#00E5FF',
              bg: '#10222A',
              action: () => {
                this.openTerminal();
              }
            })
            IconButton({
              icon: $r('app.media.ic_layout'),
              box: 28,
              iconRatio: 0.57,
              tint: '#B4C2D4',
              bg: '#00000000',
              action: () => {
                this.showDisplay = true;
              }
            })
            IconButton({
              icon: $r('app.media.ic_shield'),
              box: 28,
              iconRatio: 0.57,
              tint: '#B4C2D4',
              bg: '#00000000',
              action: () => {
                this.showPermission = true;
              }
            })
            if (this.isRoot) {
              IconButton({
                icon: $r('app.media.ic_face'),
                box: 28,
                iconRatio: 0.57,
                tint: this.pipActive ? '#04222A' : '#B4C2D4',
                bg: this.pipActive ? '#00E5FF' : '#00000000',
                action: () => {
                  this.togglePiP();
                }
              })
              IconButton({
                icon: $r('app.media.ic_voice_mode'),
                box: 28,
                iconRatio: 0.57,
                tint: this.voiceMode ? '#04222A' : '#B4C2D4',
                bg: this.voiceMode ? '#00E5FF' : '#00000000',
                action: () => {
                  this.toggleVoiceMode();
                }
              })
              // 手动刷新：重连 Hub + 重拉当前页面
              IconButton({
                icon: $r('app.media.ic_refresh'),
                box: 28,
                iconRatio: 0.57,
                tint: '#B4C2D4',
                bg: '#00000000',
                action: () => {
                  this.refreshAll();
                }
              })
              IconButton({
                icon: $r('app.media.ic_settings'),
                box: 28,
                iconRatio: 0.57,
                tint: '#B4C2D4',
                bg: '#00000000',
                action: () => {
                  router.pushUrl({ url: 'pages/Settings' });
                }
              })
            }
          }
          .width('100%')

          Row() {
            Scroll() {
              Row() {
                ForEach(this.pinned, (r: PinnedRef, index: number) => {
                  Row() {
                    Image(this.frameworkIcon(r.agent)).width(12).height(12)
                    // 设备前缀（M5./M1.）跟着 Agent 所属 Hub 走
                    Text(this.agentLabelIn(r.hubName, r.agent))
                      .fontSize(10)
                      .fontColor(this.isRefCurrent(r) ? '#04222A' : '#9FB0C7')
                      .fontWeight(this.isRefCurrent(r) ? FontWeight.Medium : FontWeight.Normal)
                      .margin({ left: 4 })
                    // 工作中：绿点闪烁；跑完未看：橙点；点开该 Agent 后清除
                    if (this.isRefWorking(r)) {
                      Circle()
                        .width(5)
                        .height(5)
                        .fill('#00FF88')
                        .opacity(this.blinkOn ? 1 : 0.2)
                        .margin({ left: 5 })
                    } else if (this.isRefDone(r)) {
                      Circle()
                        .width(5)
                        .height(5)
                        .fill('#FFA028')
                        .margin({ left: 5 })
                    }
                    // 远端 Agent 掉线：红点提示，芯片整体压暗
                    if (r.agent.online === false) {
                      Circle()
                        .width(5)
                        .height(5)
                        .fill('#FF5A6E')
                        .margin({ left: 5 })
                    }
                  }
                  .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                  .backgroundColor(this.isRefCurrent(r) ? '#00E5FF' : '#151B26')
                  .borderRadius(11)
                  .margin({ right: 6 })
                  .opacity(r.agent.online === false ? 0.6 : 1)
                  .translate({ x: this.dragFrom === index ? this.dragOffset : 0 })
                  .zIndex(this.dragFrom === index ? 10 : 0)
                  .scale({ x: this.dragFrom === index ? 1.04 : 1, y: this.dragFrom === index ? 1.04 : 1 })
                  .onTouch((event: TouchEvent) => {
                    this.chipTouch(index, event);
                  })
                  .onClick(() => {
                    if (this.dragMoved) {
                      this.dragMoved = false;
                      return;
                    }
                    this.clearDone(r);
                    this.switchToRef(r);
                  })
                }, (r: PinnedRef) => `${r.hubId}|${r.agent.id}|${this.isRefCurrent(r) ? 'on' : 'off'}|w${this.isRefWorking(r) ? '1' : '0'}|d${this.isRefDone(r) ? '1' : '0'}|o${r.agent.online === false ? '0' : '1'}|b${this.blinkOn ? '1' : '0'}`)
              }
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .layoutWeight(1)
            // Agent 管理走设置页，顶部不再放入口
          }
          .width('100%')
          .margin({ top: 6 })
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: this.safeTop + 8, bottom: 8 })

        if (this.statusLine.length > 0) {
          Row() {
            Text(this.statusLine)
              .fontSize(12)
              .fontColor('#FF7A8A')
              .layoutWeight(1)
            if (this.sendRetry) {
              Text('重试')
                .fontSize(12)
                .fontColor('#00E5FF')
                .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                .backgroundColor('#15222E')
                .borderRadius(8)
                .margin({ left: 8 })
                .onClick(() => {
                  this.retryFailedSend();
                })
            }
          }
          .width('100%')
          .padding({ left: 18, right: 18, bottom: 6 })
          .alignItems(VerticalAlign.Center)
        }

        // 消息
        Stack({ alignContent: Alignment.BottomEnd }) {
        Scroll(this.scroller) {
          Column() {
            if (this.messages.length === 0 && !this.sending) {
              Text('说点什么，或点右下角麦克风直接说话。')
                .fontSize(13)
                .fontColor('#5C6A7D')
                .margin({ top: 80 })
            }
            ForEach(this.messages, (m: HubMessage, index: number) => {
              this.messageRow(m, index)
            }, (m: HubMessage, index: number) => `${m.id}-${index}`)
            if (this.partial.length > 0) {
              Row() {
                Text(this.plainText(this.partial))
                  .fontSize(15)
                  .fontColor('#E6EDF7')
                  .lineHeight(22)
                  .padding({ left: 14, right: 14, top: 10, bottom: 10 })
                  .backgroundColor('#141A24')
                  .borderRadius({ topLeft: 18, topRight: 18, bottomLeft: 6, bottomRight: 18 })
                  .constraintSize({ maxWidth: '84%' })
                Blank()
              }
              .width('100%')
              .margin({ bottom: 10 })
            } else if (this.sending) {
              Row() {
                LoadingProgress().width(18).height(18).color('#5C6A7D')
                Text('思考中…')
                  .fontSize(13)
                  .fontColor('#5C6A7D')
                  .margin({ left: 8 })
                Blank()
              }
              .width('100%')
              .margin({ bottom: 10 })
            }
            // Agent 发到 outbox 的文件：图片直接显示，其它文件可点下载
            if (this.outbox.length > 0) {
              Column() {
                Text('来自 Agent 的文件').fontSize(11).fontColor('#7C8AA0').width('100%').margin({ bottom: 6 })
                ForEach(this.outbox, (f: HubFile) => {
                  if (this.isImage(f.name) && this.outPix.has(f.name)) {
                    Image(this.outPix.get(f.name))
                      .width(180)
                      .height(180)
                      .objectFit(ImageFit.Contain)
                      .borderRadius(12)
                      .margin({ bottom: 8 })
                      .onClick(() => {
                        // 图片预览：清掉上一次文本预览的内容，否则会显示旧文本
                        this.previewText = '';
                        this.previewName = f.name;
                        this.previewOpen = true;
                      })
                  } else {
                    Row() {
                      Image($r('app.media.ic_tool')).width(14).height(14).fillColor('#6FBEFF')
                      Text(f.name).fontSize(12).fontColor('#C7D2E0').margin({ left: 8 }).layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(f.size < 1024 ? `${f.size} B` : `${Math.round(f.size / 1024)} KB`).fontSize(10).fontColor('#5C6A7D')
                    }
                    .width('100%')
                    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
                    .backgroundColor('#0F141D')
                    .borderRadius(10)
                    .margin({ bottom: 6 })
                    .onClick(() => {
                      this.previewFile(f);
                    })
                    .gesture(LongPressGesture().onAction(() => {
                      this.download(f, 'outbox');
                    }))
                  }
                }, (f: HubFile) => `${f.name}-${this.outVer}`)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 10 })
            }
            Blank().height(8)
          }
          .width('100%')
          .constraintSize({ minHeight: '100%' })
          .padding({ left: 14, right: 14 })
          .onAreaChange((oldArea: Area, newArea: Area) => {
            // 内容高度变化（新消息/流式输出）时，只有本来在底部才继续贴底；
            // 语音模式永远贴底。
            // 注意：这里不能直接 scrollEdge——滚动过程会触发 onScrollStart，
            // 没标成程序滚动就会被当成用户上滑，把 atBottom 置 false，之后再也不跟随。
            if (this.atBottom) {
              this.followBottom();
            }
          })
        }
        .width('100%')
        .height('100%')
        .align(Alignment.TopStart)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.None)
        .onAreaChange((oldA: Area, newA: Area) => {
          // 视口变化（键盘弹出/收起、语音栏出现）后也要重新贴底，
          // 否则原来在底部的内容会被挤出屏幕
          if (this.atBottom) {
            this.followBottom();
          }
        })
        .onScrollStart(() => {
          const prog: boolean = this.programmaticScroll || (Date.now() - this.lastProgScrollAt < 600);
          if (!prog) {
            // 用户真的上手滑了：立刻取消还没执行的自动贴底，记录起点
            this.clearScrollTimers();
            this.userScrolling = true;
            this.userScrollFrom = this.scroller.currentOffset().yOffset;
          } else {
            this.userScrolling = false;
          }
        })
        .onScroll(() => {
          const cur: number = this.scroller.currentOffset().yOffset;
          // 用「这次拖动的总位移」判断，不能拿单次滚动事件位移比阈值：
          // 慢慢滑的时候每次只动几 vp，永远到不了 60。
          const prog: boolean = this.programmaticScroll || (Date.now() - this.lastProgScrollAt < 600);
          if (!prog) {
            if (this.userScrolling && cur < this.userScrollFrom - 12) {
              this.atBottom = false;
            } else if (!this.userScrolling && cur < this.lastScrollY - 12) {
              this.atBottom = false;
            }
          }
          this.lastScrollY = cur;
        })
        .onScrollStop(() => {
          this.userScrolling = false;
        })
        .onReachEnd(() => {
          this.atBottom = true;
          this.hasNewBelow = false;
        })
        if (!this.atBottom) {
          Button() {
            Image($r('app.media.ic_double_down'))
              .width(18)
              .height(18)
              .fillColor(this.hasNewBelow ? '#FFB35C' : '#E6EDF7')
          }
          .width(40)
          .height(40)
          .borderRadius(20)
          .backgroundColor(this.hasNewBelow ? '#2A1D12' : '#1B2432')
          .margin({ right: 14, bottom: 12 })
          .onClick(() => {
            this.atBottom = true;
            this.hasNewBelow = false;
            this.scrollBottom(true);
          })
        }
        }
        .width('100%')
        .layoutWeight(1)

        // 语音状态条
        if (this.voiceState !== STATE_IDLE) {
          Row() {
            Circle().width(8).height(8).fill(voiceColor(this.voiceState))
            Text(voiceLabel(this.voiceState))
              .fontSize(12)
              .fontColor(voiceColor(this.voiceState))
              .margin({ left: 8 })
            Text(this.voicePartial.length > 0 ? this.voicePartial : this.voiceReply)
              .fontSize(12)
              .fontColor('#8FA3BD')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
              .margin({ left: 8 })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 4, bottom: 8 })
        }

        // 自定义快捷指令（可配置，默认：新话题/会话/设置/打开 Covis）
        if (this.quickActions.length > 0) {
          Row() {
            ForEach(this.quickActions, (q: QuickAction) => {
              Text(q.label)
                .fontSize(11)
                .fontColor('#9FB0C7')
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .backgroundColor('#151B26')
                .borderRadius(10)
                .margin({ right: 6 })
                .onClick(() => {
                  this.runQuick(q.action);
                })
            }, (q: QuickAction) => `${q.label}-${q.action}`)
          }
          .width('100%')
          .padding({ left: 14, right: 14, bottom: 6 })
        }

        if (!this.voiceMode) {
        // 排队中的 prompt：当前回答结束后自动发
        if (this.queue.length > 0) {
          Row() {
            Text(`排队 ${this.queue.length} 条`)
              .fontSize(11)
              .fontColor('#00E5FF')
            Text(this.queue[0])
              .fontSize(11)
              .fontColor('#8FA3BD')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
              .margin({ left: 8 })
            Text('清空')
              .fontSize(11)
              .fontColor('#9FB0C7')
              .onClick(() => {
                this.queue = [];
                this.statusLine = '';
              })
          }
          .width('100%')
          .padding({ left: 18, right: 18, bottom: 4 })
        }

        // 输入区：附件 / 输入框 / 命令 / 语音 / 发送
        Row() {
          Row() {
            IconButton({
              icon: $r('app.media.ic_plus'),
              box: 34,
              iconRatio: 0.52,
              tint: '#8FA3BD',
              bg: '#00000000',
              action: () => {
                this.showAttach = true;
              }
            })
            TextInput({ text: this.input, placeholder: '发消息…' })
              .layoutWeight(1)
              .height(40)
              .fontSize(15)
              .backgroundColor('#00000000')
              .fontColor('#EDF2FA')
              .placeholderColor('#5C6A7D')
              .padding({ left: 2, right: 2 })
              .onChange((v: string) => {
                this.input = v;
              })
              .onSubmit(() => {
                this.send();
              })
          }
          .layoutWeight(1)
          .height(44)
          .backgroundColor('#151B26')
          .borderRadius(22)
          .padding({ left: 6, right: 6 })

          if (this.voiceState === STATE_LISTENING) {
            IconButton({
              icon: $r('app.media.ic_stop'),
              box: 40,
              iconRatio: 0.42,
              tint: '#04110A',
              bg: '#00FF88',
              action: () => {
                // 语音跟着当前聊天页的 Agent/话题，不用默认唤醒 Agent
                voicePipeline.bindConversation(this.hub, this.convId);
                voicePipeline.toggle();
              }
            })
            .margin({ left: 8 })
          } else {
            IconButton({
              icon: $r('app.media.ic_mic'),
              box: 40,
              iconRatio: 0.5,
              tint: '#C7D2E0',
              bg: '#1B2230',
              action: () => {
                // 语音跟着当前聊天页的 Agent/话题，不用默认唤醒 Agent
                voicePipeline.bindConversation(this.hub, this.convId);
                voicePipeline.toggle();
              }
            })
            .margin({ left: 8 })
          }

          IconButton({
            icon: $r('app.media.ic_send'),
            box: 40,
            iconRatio: 0.5,
            tint: '#FFFFFF',
            bg: '#2563EB',
            action: () => {
              this.send();
            }
          })
          .margin({ left: 8 })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 6, bottom: 2 })

        // 底部空白区：和 TUI 一样放 / 和 ESC，位置靠左
        Row() {
          Text('/')
            .fontSize(14)
            .fontColor('#8FA3BD')
            .width(40)
            .height(28)
            .textAlign(TextAlign.Center)
            .backgroundColor('#151B26')
            .border({ width: 1, color: '#2A3444' })
            .borderRadius(8)
            .onClick(() => {
              this.showCommands = true;
            })
          Text('ESC')
            .fontSize(12)
            .fontColor(this.sending ? '#FF8A9A' : '#7C8AA0')
            .width(64)
            .height(28)
            .textAlign(TextAlign.Center)
            .backgroundColor(this.sending ? '#2A141A' : '#151B26')
            .border({ width: 1, color: this.sending ? '#5A2A34' : '#2A3444' })
            .borderRadius(8)
            .margin({ left: 8 })
            .onClick(() => {
              this.onEsc();
            })
          Blank()
          Text(this.appVersion.length > 0 ? ('v' + this.appVersion) : '')
            .fontSize(10)
            .fontColor('#5C6A7D')
            .margin({ right: 4 })
          if (this.sending && this.queue.length > 0) {
            Text(`排队 ${this.queue.length} 条 · 按一下提前发`)
              .fontSize(10)
              .fontColor('#5C6A7D')
              .margin({ left: 10 })
          }
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 2, bottom: this.safeBottom > 20 ? this.safeBottom - 20 : 4 })
        .justifyContent(FlexAlign.Start)
        } else {
          Column() {
            Text(this.voiceState === STATE_LISTENING ? '正在听…' : (this.voiceState === STATE_THINKING ? '思考中…' : (this.voiceState === STATE_SPEAKING ? '正在回答…' : (this.voiceState === STATE_ERROR ? '出错了' : '语音模式'))))
              .fontSize(16)
              .fontColor('#00E5FF')
              .width('100%')
              .textAlign(TextAlign.Center)
            if (this.voiceState === STATE_ERROR && this.voiceError.length > 0) {
              Text(this.voiceError)
                .fontSize(11)
                .fontColor('#FF5A6E')
                .width('100%')
                .textAlign(TextAlign.Center)
                .margin({ top: 6 })
            }
            if (this.voiceUser.length > 0) {
              Text(`你：${this.voiceUser}`)
                .fontSize(12)
                .fontColor('#8FA3BD')
                .width('100%')
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 8 })
            }
            if (this.voiceReply.length > 0) {
              Text(this.voiceReply)
                .fontSize(12)
                .fontColor('#E6EDF7')
                .width('100%')
                .maxLines(3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 4 })
            }
            Button('退出语音模式')
              .width('100%')
              .height(40)
              .fontSize(13)
              .backgroundColor('#263244')
              .margin({ top: 10 })
              .onClick(() => {
                this.toggleVoiceMode();
              })
            if (this.voiceRoute.length > 0) {
              Text(`麦克风：${this.voiceRoute}`)
                .fontSize(10)
                .fontColor('#5C6A7D')
                .width('100%')
                .textAlign(TextAlign.Center)
                .margin({ top: 8 })
            }
          }
          .width('100%')
          .padding({ left: 18, right: 18, top: 8, bottom: this.safeBottom + 12 })
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#0B0D12')

      // 显示模式 sheet
      if (this.showDisplay) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showDisplay = false;
            })
          Column() {
            Text('显示模式').fontSize(13).fontColor('#7C8AA0').margin({ top: 16, bottom: 6 })
            SheetOption({
              label: '完整：每次工具调用展开',
              active: this.displayMode === 'full',
              action: () => {
                this.setDisplay('full');
              }
            })
            SheetOption({
              label: '适中：工具调用折叠',
              active: this.displayMode === 'medium',
              action: () => {
                this.setDisplay('medium');
              }
            })
            SheetOption({
              label: '精简：只留一行摘要',
              active: this.displayMode === 'simple',
              action: () => {
                this.setDisplay('simple');
              }
            })
            Blank().height(20)
          }
          .width('100%')
          .backgroundColor('#121722')
          .borderRadius({ topLeft: 18, topRight: 18 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }

      // 权限 sheet
      if (this.showPermission) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showPermission = false;
            })
          Column() {
            Text('权限').fontSize(13).fontColor('#7C8AA0').margin({ top: 16, bottom: 6 })
            SheetOption({
              label: '只读：不写文件',
              active: this.permission === 'read',
              action: () => {
                this.setPermission('read');
              }
            })
            SheetOption({
              label: '自动：文件编辑自动通过',
              active: this.permission === 'write' && this.approvalMode !== 'yolo',
              action: () => {
                this.setPermission('auto');
              }
            })
            SheetOption({
              label: '完全：跳过所有确认',
              active: this.approvalMode === 'yolo',
              action: () => {
                this.setPermission('yolo');
              }
            })
            Blank().height(20)
          }
          .width('100%')
          .backgroundColor('#121722')
          .borderRadius({ topLeft: 18, topRight: 18 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }
      // 会话列表
      if (this.showSessions) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showSessions = false;
            })
          Column() {
            Row() {
              Text('会话').fontSize(16).fontColor('#E6EDF7').fontWeight(FontWeight.Medium)
              Blank()
              Text('+ 新对话').fontSize(13).fontColor('#00F0FF').onClick(() => {
                this.newSession();
              })
            }
            .width('100%')
            .padding({ left: 18, right: 18, top: 16, bottom: 10 })
            if (this.loadingSessions) {
              Text('加载中…').fontSize(12).fontColor('#7C8AA0').margin({ left: 18, bottom: 12 })
            }
            Scroll() {
              Column() {
                // 两个 tab：原生会话（默认） / Workbench 会话
                Row() {
                  Text('原生会话')
                    .fontSize(12)
                    .fontColor(this.sessTab === 0 ? '#00E5FF' : '#7C8AA0')
                    .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                    .backgroundColor(this.sessTab === 0 ? '#14212B' : '#00000000')
                    .borderRadius(9)
                    .onClick(() => {
                      this.sessTab = 0;
                    })
                  Text('Workbench')
                    .fontSize(12)
                    .fontColor(this.sessTab === 1 ? '#00E5FF' : '#7C8AA0')
                    .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                    .backgroundColor(this.sessTab === 1 ? '#14212B' : '#00000000')
                    .borderRadius(9)
                    .margin({ left: 6 })
                    .onClick(() => {
                      this.sessTab = 1;
                    })
                  if (this.loadingNative) {
                    Text('读取中…').fontSize(11).fontColor('#4E5A6B').margin({ left: 8 })
                  }
                }
                .width('100%')
                .padding({ left: 18, right: 18, top: 8, bottom: 6 })
                if (this.sessTab === 0) {
                  ForEach(this.nativeSessions, (s: NativeSession) => {
                  Row() {
                    Column() {
                      Text(s.title || '(无标题会话)')
                        .fontSize(14)
                        .fontColor('#C7D2E0')
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(`${s.source === 'local' ? '本地' : (s.source === 'codex' ? 'codex' : 'cc')} · ${(s.updatedAt || '').slice(0, 10)}${s.messageCount ? ' · ' + s.messageCount + ' 条' : ''}`)
                        .fontSize(11)
                        .fontColor('#5C6A7D')
                        .margin({ top: 2 })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                  }
                  .width('100%')
                  .padding({ left: 18, right: 18, top: 10, bottom: 10 })
                  .onClick(() => {
                    this.resumeNative(s);
                  })
                  }, (s: NativeSession) => `${s.source}-${s.id}`)
                }
                if (this.sessTab === 1) {
                  ForEach(this.sessions, (c: HubConversation) => {
                  Row() {
                    Column() {
                      Text(c.title || '新对话')
                        .fontSize(14)
                        .fontColor(this.isCurrentConv(c) ? '#00F0FF' : '#E6EDF7')
                      Text(`${c.hubName ? c.hubName + ' · ' : ''}${c.agentName || c.agentId || ''}${c.agentName || c.agentId ? ' · ' : ''}${c.messageCount || 0} 条`).fontSize(11).fontColor('#7C8AA0').margin({ top: 2 })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                    .onClick(() => {
                      this.switchSession(c);
                    })
                    if (this.isCurrentConv(c)) {
                      Image($r('app.media.ic_edit'))
                        .width(16)
                        .height(16)
                        .fillColor('#9FB0C7')
                        .margin({ left: 10 })
                        .onClick(() => {
                          this.renameText = c.title || '';
                          this.showRename = true;
                        })
                    }
                    Image($r('app.media.ic_close'))
                      .width(16)
                      .height(16)
                      .fillColor('#FF5A6E')
                      .margin({ left: 14 })
                      .onClick(() => {
                        this.deleteSession(c);
                      })
                  }
                  .width('100%')
                  .padding({ left: 18, right: 18, top: 10, bottom: 10 })
                  }, (c: HubConversation) => `${c.hubId || ''}|${c.id}`)
                }
                Blank().height(20)
              }
              .width('100%')
            }
            .constraintSize({ maxHeight: 460 })
          }
          .width('100%')
          .backgroundColor('#121722')
          .borderRadius({ topLeft: 18, topRight: 18 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }

      // 图片预览
      if (this.previewOpen) {
        Stack({ alignContent: Alignment.Center }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#E6000000')
            .onClick(() => {
              this.previewOpen = false;
            })
          if (this.previewText.length > 0) {
            Scroll() {
              Text(this.previewText)
                .fontSize(12)
                .fontColor('#D5DEEA')
                .width('100%')
            }
            .width('92%')
            .constraintSize({ maxHeight: '70%' })
            .backgroundColor('#121722')
            .borderRadius(12)
            .padding(14)
            .onClick(() => {
              this.previewOpen = false;
            })
          } else if (this.outPix.has(this.previewName)) {
            Image(this.outPix.get(this.previewName))
              .width('92%')
              .objectFit(ImageFit.Contain)
              .borderRadius(12)
              .onClick(() => {
                this.previewOpen = false;
              })
          }
        }
        .width('100%')
        .height('100%')
      }

      // 重命名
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
            Text('重命名会话').fontSize(14).fontColor('#E6EDF7').margin({ top: 16, bottom: 10 })
            TextInput({ text: this.renameText, placeholder: '会话名' })
              .height(42)
              .fontSize(14)
              .backgroundColor('#0B0F17')
              .fontColor('#E6EDF7')
              .onChange((v: string) => {
                this.renameText = v;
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
                  this.renameCurrent(this.renameText);
                })
            }
            .width('100%')
            .margin({ top: 12 })
            Blank().height(20)
          }
          .width('100%')
          .padding({ left: 18, right: 18 })
          .backgroundColor('#121722')
          .borderRadius({ topLeft: 18, topRight: 18 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }

      // 思考强度
      if (this.showEffort) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showEffort = false;
            })
          Column() {
            Text('思考强度').fontSize(13).fontColor('#7C8AA0').margin({ top: 16, bottom: 6 })
            ForEach(['low', 'medium', 'high', 'xhigh', 'max'], (v: string) => {
              SheetOption({
                label: v,
                active: this.effort === v,
                action: () => {
                  this.setEffort(v);
                }
              })
            }, (v: string) => v)
            Blank().height(20)
          }
          .width('100%')
          .backgroundColor('#121722')
          .borderRadius({ topLeft: 18, topRight: 18 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }

      // 模型选择器
      if (this.showModel) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showModel = false;
            })
          Column() {
            Text('选择模型').fontSize(13).fontColor('#7C8AA0').margin({ top: 16, bottom: 6 })
            if (this.modelLoading) {
              Text('读取中…').fontSize(12).fontColor('#5C6A7D')
                .width('100%').padding({ left: 18, top: 12, bottom: 12 })
            }
            ForEach(this.modelOptions, (o: LocalModelOption) => {
              Row() {
                Column() {
                  Text(o.model)
                    .fontSize(14)
                    .fontColor(o.current ? '#00F0FF' : '#E6EDF7')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(o.providerName || o.provider)
                    .fontSize(11)
                    .fontColor('#5C6A7D')
                    .margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                if (o.current) {
                  Text('✓').fontSize(16).fontColor('#00F0FF').margin({ left: 8 })
                }
              }
              .width('100%')
              .padding({ left: 18, right: 18, top: 12, bottom: 12 })
              .onClick(() => {
                this.pickModel(o);
              })
            }, (o: LocalModelOption) => `${o.provider}/${o.model}`)
            if (!this.modelLoading && this.modelOptions.length === 0) {
              Text('没有可用模型').fontSize(12).fontColor('#5C6A7D')
                .width('100%').padding({ left: 18, top: 12, bottom: 12 })
            }
            Blank().height(20)
          }
          .width('100%')
          .backgroundColor('#121722')
          .borderRadius({ topLeft: 18, topRight: 18 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }

      // 附件菜单
      if (this.showAttach) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showAttach = false;
            })
          Column() {
            Row() {
              Text('文件').fontSize(13).fontColor('#6B7A90').layoutWeight(1)
              IconButton({
                icon: $r('app.media.ic_close'),
                box: 32,
                iconRatio: 0.5,
                tint: '#8FA3BD',
                bg: '#1A2130',
                action: () => {
                  this.showAttach = false;
                }
              })
            }
            .width('100%')
            .padding({ left: 18, right: 14, top: 14, bottom: 6 })
            CmdRow({
              title: '上传文件',
              desc: '从手机选文件，放进会话 inbox',
              icon: $r('app.media.ic_plus'),
              action: () => {
                this.pickAndUpload();
              }
            })
            CmdRow({
              title: '上传图片',
              desc: '从相册选一张图片，放进会话 inbox',
              icon: $r('app.media.ic_image'),
              action: () => {
                this.pickAndUploadImage();
              }
            })
            CmdRow({
              title: '会话文件',
              desc: '看已上传的和我收到的文件',
              icon: $r('app.media.ic_tool'),
              action: () => {
                this.openFiles();
              }
            })
            Blank().height(this.safeBottom + 10)
          }
          .width('100%')
          .backgroundColor('#141A24')
          .borderRadius({ topLeft: 20, topRight: 20 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }

      // 会话文件列表
      if (this.showFiles) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showFiles = false;
            })
          Column() {
            Row() {
              Text('会话文件').fontSize(15).fontColor('#E9EEF7').layoutWeight(1)
              IconButton({
                icon: $r('app.media.ic_close'),
                box: 32,
                iconRatio: 0.5,
                tint: '#8FA3BD',
                bg: '#1A2130',
                action: () => {
                  this.showFiles = false;
                }
              })
            }
            .width('100%')
            .padding({ left: 18, right: 14, top: 14, bottom: 6 })
            if (this.fileBusy.length > 0) {
              Text(this.fileBusy).fontSize(11).fontColor('#8FA3BD').width('100%').padding({ left: 18, bottom: 6 })
            }
            Scroll() {
              Column() {
                Text('我上传的').fontSize(11).fontColor('#6B7A90').width('100%').padding({ left: 18, top: 6, bottom: 2 })
                if (this.inbox.length === 0) {
                  Text('暂无').fontSize(12).fontColor('#4E5A6B').width('100%').padding({ left: 18, top: 4, bottom: 8 })
                }
                ForEach(this.inbox, (f: HubFile) => {
                  Row() {
                    Image($r('app.media.ic_tool')).width(14).height(14).fillColor('#8FA3BD').draggable(false)
                    Text(f.name)
                      .fontSize(14)
                      .fontColor('#E9EEF7')
                      .layoutWeight(1)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .margin({ left: 10 })
                    Text(this.sizeLabel(f.size)).fontSize(11).fontColor('#6B7A90')
                  }
                  .width('100%')
                  .height(46)
                  .padding({ left: 18, right: 18 })
                  .onClick(() => {
                    this.download(f, 'inbox');
                  })
                }, (f: HubFile) => `in-${f.name}-${f.size}`)
                Text('我收到的').fontSize(11).fontColor('#6B7A90').width('100%').padding({ left: 18, top: 10, bottom: 2 })
                if (this.outbox.length === 0) {
                  Text('暂无').fontSize(12).fontColor('#4E5A6B').width('100%').padding({ left: 18, top: 4, bottom: 8 })
                }
                ForEach(this.outbox, (f: HubFile) => {
                  Row() {
                    Image($r('app.media.ic_tool')).width(14).height(14).fillColor('#6FBEFF').draggable(false)
                    Text(f.name)
                      .fontSize(14)
                      .fontColor('#E9EEF7')
                      .layoutWeight(1)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .margin({ left: 10 })
                    Text(this.sizeLabel(f.size)).fontSize(11).fontColor('#6B7A90')
                  }
                  .width('100%')
                  .height(46)
                  .padding({ left: 18, right: 18 })
                  .onClick(() => {
                    this.download(f, 'outbox');
                  })
                }, (f: HubFile) => `out-${f.name}-${f.size}`)
                Blank().height(this.safeBottom + 16)
              }
              .width('100%')
            }
            .constraintSize({ maxHeight: 420 })
            .scrollBar(BarState.Off)
          }
          .width('100%')
          .backgroundColor('#141A24')
          .borderRadius({ topLeft: 20, topRight: 20 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }

      // Agent 快速切换
      if (this.showAgents) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showAgents = false;
            })
          Column() {
            Row() {
              Text('切换 Agent').fontSize(13).fontColor('#6B7A90').layoutWeight(1)
              IconButton({
                icon: $r('app.media.ic_close'),
                box: 32,
                iconRatio: 0.5,
                tint: '#8FA3BD',
                bg: '#1A2130',
                action: () => {
                  this.showAgents = false;
                }
              })
            }
            .width('100%')
            .padding({ left: 18, right: 14, top: 14, bottom: 6 })
            ForEach(this.agentList, (a: HubAgent) => {
              Row() {
                Circle()
                  .width(14)
                  .height(14)
                  .fill(Color.Transparent)
                  .stroke(this.agentName === a.name ? '#00F0FF' : '#7C8AA0')
                  .strokeWidth(2)
                Column() {
                  Text(a.name).fontSize(15).fontColor('#E9EEF7')
                  Text(`${a.framework || 'claude'}${a.dir ? ' · ' + a.dir : ''}`)
                    .fontSize(10)
                    .fontColor('#5C6A7D')
                    .margin({ top: 2 })
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                .margin({ left: 12 })
              }
              .width('100%')
              .height(58)
              .padding({ left: 18, right: 18 })
              .onClick(() => {
                this.switchAgent(a);
              })
            }, (a: HubAgent) => a.id)
            Text('切 Agent 会新建一个会话，原会话保留。')
              .fontSize(10)
              .fontColor('#4E5A6B')
              .width('100%')
              .padding({ left: 18, top: 6, bottom: this.safeBottom + 12 })
          }
          .width('100%')
          .backgroundColor('#141A24')
          .borderRadius({ topLeft: 20, topRight: 20 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }

      // 斜杠命令清单
      if (this.showCommands) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#99000000')
            .onClick(() => {
              this.showCommands = false;
            })
          Column() {
            Row() {
              Text('命令').fontSize(13).fontColor('#6B7A90').layoutWeight(1)
              IconButton({
                icon: $r('app.media.ic_close'),
                box: 32,
                iconRatio: 0.5,
                tint: '#8FA3BD',
                bg: '#1A2130',
                action: () => {
                  this.showCommands = false;
                }
              })
            }
            .width('100%')
            .padding({ left: 18, right: 14, top: 14, bottom: 6 })
            CmdRow({
              title: '/new',
              desc: '新建会话',
              icon: $r('app.media.ic_plus'),
              action: () => {
                this.runCommand('/new');
              }
            })
            CmdRow({
              title: '/resume',
              desc: '会话列表',
              icon: $r('app.media.ic_history'),
              action: () => {
                this.runCommand('/resume');
              }
            })
            CmdRow({
              title: '/rename',
              desc: '重命名当前会话',
              icon: $r('app.media.ic_edit'),
              action: () => {
                this.runCommand('/rename');
              }
            })
            CmdRow({
              title: '/compact',
              desc: '压缩上下文',
              icon: $r('app.media.ic_compress'),
              action: () => {
                this.runCommand('/compact');
              }
            })
            CmdRow({
              title: '/effort',
              desc: '思考强度',
              icon: $r('app.media.ic_bolt'),
              action: () => {
                this.runCommand('/effort');
              }
            })
            CmdRow({
              title: '/model',
              desc: '切换本地模型',
              icon: $r('app.media.ic_tool'),
              action: () => {
                this.runCommand('/model');
              }
            })
            CmdRow({
              title: '/status',
              desc: '当前状态',
              icon: $r('app.media.ic_shield'),
              action: () => {
                this.runCommand('/status');
              }
            })
            Blank().height(this.safeBottom + 10)
          }
          .width('100%')
          .backgroundColor('#141A24')
          .borderRadius({ topLeft: 20, topRight: 20 })
          .onClick(() => {})
        }
        .width('100%')
        .height('100%')
      }
    }
    .width('100%')
    .height('100%')
  }
}
