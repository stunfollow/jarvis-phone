// 状态写 AppStorage，主界面、VoiceAbility、卡片共用。
import common from '@ohos.app.ability.common';
import { abilityAccessCtrl, Permissions, Want, wantAgent } from '@kit.AbilityKit';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import { WantAgent } from '@ohos.app.ability.wantAgent';
import hilog from '@ohos.hilog';
import fs from '@ohos.file.fs';
import { AsrService } from './AsrService';
import { TtsService } from './TtsService';
import { voiceprintGate } from './VoiceprintGate';
import { wakeWordService } from './WakeWordService';
import { hubClient, StreamToken, HubConversation } from './HubClient';
import { settingsStore } from './SettingsStore';
import { updateCards } from './CardBridge';
import { piPManager } from './PiPManager';
import { executePhoneCommand, parsePhoneBlock, isKnownApp } from './PhoneActions';
import promptAction from '@ohos.promptAction';
import { activeHub, AppSettings, HubConfig, SavedAgent, savedAgentsForHub, findSavedAgent, isLocalHub, activeAsrCloud, AsrConfig, wakeLabelOf } from '../model/AppSettings';

export const STATE_IDLE: string = 'idle';
export const STATE_LISTENING: string = 'listening';
export const STATE_THINKING: string = 'thinking';
export const STATE_SPEAKING: string = 'speaking';
export const STATE_ERROR: string = 'error';

// 手表桥接的回调出口（手机侧实现为 P2P 消息）
export interface WatchSink {
  onStatus(state: string): void;
  onPartial(text: string): void;
  onUser(text: string): void;
  onReply(text: string, done: boolean): void;
  onError(message: string): void;
}

export interface WatchAgentInfo {
  key: string;
  label: string;
  current: boolean;
}

const TAG: string = 'JarvisVoice';

class VoicePipeline {
  private asr: AsrService | null = null;
  private tts: TtsService | null = null;
  private ctx: common.Context | null = null;
  private stream: StreamToken | null = null;
  private userText: string = '';
  private replyText: string = '';
  private sentenceBuffer: string = '';
  private phoneBuf: string = '';
  private activeHub: HubConfig | null = null;
  private convId: string = '';
  // 语音跟随聊天页当前 Agent（true）还是用默认唤醒 Agent（false，卡片/独立语音页）
  private followChat: boolean = false;
  private boundAgentId: string = '';
  private fallbackTimer: number = -1;
  private silenceTimer: number = -1;
  private idleWatchTimer: number = -1;
  // 单一存活看门狗：连续失败计数 + 上次尝试时间（成功后清零）
  private recoverAttempt: number = 0;
  private recoverAt: number = 0;
  private audioRecovering: boolean = false;
  // 当前这句话已经确认的文字。引擎在停顿处会先给一次 final 并结束会话，
  // 连续模式下不能就此提交：把已识别的片段累计起来，重新开麦继续听，
  // 等我们自己的静音计时器到点再整体发给 Agent。
  private uttText: string = '';
  // 正在提交当前这句话：期间忽略 ASR 的迟到回调，避免重复发送
  private finishing: boolean = false;
  // 防止看门狗/引擎关闭回调并发重开麦克风
  private restarting: boolean = false;
  // 正在启动识别会话：串行保护，避免看门狗与正常重启并发调用 asr.start 撞出 busy
  private startingListen: boolean = false;
  private restartBurst: number = 0;
  private lastRestartAt: number = 0;
  // 最近一次开麦时间：看门狗据此判断「刚开麦还没起来」和「开麦后一直没运行」
  private lastListenAt: number = 0;
  private micModeApplied: string = '';
  private lastVoiceAt: number = 0;
  private heardAnything: boolean = false;
  private bgMode: string = '';
  private disarmed: boolean = false;
  // 常驻：App 只要在前台开过一次麦，进程就靠长时任务吊住，进后台也不停
  private resident: boolean = false;
  private lastToggleAt: number = 0;
  // 语音借用聊天运行时：如果这条话题原本在 TUI，回复结束后要把终端还回去
  private restoreTerminal: boolean = false;
  private restoreHub: HubConfig | null = null;
  private restoreConv: string = '';
  // 发送后等待首个响应/流式停顿的看门狗：网络黑洞时不能一直卡在思考态
  private sendTimer: number = -1;
  // 唤醒词：命中后正在拉起聆听，防止重复触发
  private wakeStarting: boolean = false;
  private lastWakeAt: number = 0;
  // 小卡片：回答文字结束 + 语音播报结束，再保留 10 秒文字，然后回待机显示 Agent 名。
  private answerDoneAt: number = 0;
  private streamDone: boolean = false;
  private idleTimer: number = -1;
  // 连续语音：卡片模式 60 秒无输入待命；正常页面一直连着
  private cardMode: boolean = false;
  private continuousTimer: number = -1;
  private bargeActive: boolean = false;
  private bargeTriggered: boolean = false;
  private bargeStopWord: boolean = false;
  private bargeLastPartial: string = '';
  // 这次打断是从 barge 尾巴接过来的：发送前要再核一次是不是回声，防止无限循环
  private bargeSeeded: boolean = false;
  // 打断频率限制：短时间内反复触发说明识别被回声带偏了，先停一会儿
  private bargeTriggers: number = 0;
  private bargeWindowAt: number = 0;
  // 打断时主动停止 TTS：TtsService.stopAll 会同步回调 onIdle，
  // 必须屏蔽这次回调，否则会把正在收用户话的 barge ASR 停掉并重新开麦
  private suppressTtsIdle: boolean = false;
  private ttsWatchdog: number = -1;
  // 文字模式：不播报、不自动续听，播放/暂停手动开麦/发送
  private textMode: boolean = false;
  private textClearTimer: number = -1;
  // 语音话题列表：当前一页的会话和翻页状态
  private topicList: HubConversation[] = [];
  private topicPage: number = 0;
  private topicListAt: number = 0;
  private topicClearTimer: number = -1;
  // 手表拥有麦克风期间：推送状态/识别/回复给 WatchBridge，手机不开麦、不打断
  private watchSink: WatchSink | null = null;
  private watchActive: boolean = false;
  private watchUtterance: boolean = false;
  private watchReplyTimer: number = -1;

  async init(ctx: common.Context): Promise<void> {
    this.ctx = ctx;
    await settingsStore.init(ctx);
    voiceprintGate.init(ctx);
    // 冷启动先从设置恢复唤醒 Agent 的显示名，桌面卡片不用等聊天页加载
    const wakeLabel: string = wakeLabelOf(settingsStore.get());
    if (wakeLabel.length > 0) {
      AppStorage.setOrCreate<string>('wakeLabel', wakeLabel);
      if (!AppStorage.get<string>('agentLabel')) {
        AppStorage.setOrCreate<string>('agentLabel', wakeLabel);
      }
    }
    if (!this.asr) {
      this.asr = new AsrService((tag: string, detail: string) => this.log(tag, detail));
    }
    const mm: string = settingsStore.get().micMode || 'smart';
    this.asr.setMicMode(mm);
    const ac: AsrConfig = settingsStore.get().asr;
    this.asr.setAsrConfig(ac.engine, activeAsrCloud(ac));
    this.micModeApplied = mm;
    if (!this.tts) {
      this.tts = new TtsService((tag: string, detail: string) => this.log(tag, detail));
      this.tts.setOnIdle(() => {
        this.onTtsIdle();
      });
    }
    // 唤醒词：复用 AsrService 常驻采集的 PCM，待机时本地检测
    wakeWordService.init(ctx, (tag: string, detail: string) => this.log(tag, detail));
    wakeWordService.setOnHit((kw: string) => {
      this.onWakeWordHit(kw);
    });
    this.asr.setFrameTap((buffer: ArrayBuffer) => {
      if (this.state() === STATE_IDLE && !this.disarmed) {
        wakeWordService.feed(buffer);
      }
    });
    wakeWordService.reload();
    wakeWordService.setActive(this.state() === STATE_IDLE && !this.disarmed);
    this.refreshHub();
    if (this.ctx) {
      updateCards(this.ctx, this.state(), '').catch(() => {});
    }
  }

  isReady(): boolean {
    return this.ctx !== null && this.asr !== null;
  }

  setWatchSink(sink: WatchSink | null): void {
    this.watchSink = sink;
  }

  // 手表进入连续对话：停掉手机自己的识别/播报，释放手机麦克风
  async watchSessionStart(): Promise<void> {
    if (this.watchActive) {
      return;
    }
    this.cancel();
    await this.releaseMic();
    this.watchUtterance = false;
    this.watchActive = true;
    this.log('watch.session', 'start');
  }

  async watchSessionEnd(): Promise<void> {
    if (!this.watchActive) {
      return;
    }
    this.watchUtterance = false;
    this.cancel();
    this.watchActive = false;
    this.log('watch.session', 'end');
  }

  // 手表开始说一句：用外部 PCM 流喂识别引擎（不碰手机麦克风）
  async watchAudioStart(): Promise<void> {
    if (!this.watchActive) {
      await this.watchSessionStart();
    }
    if (this.watchUtterance && this.asr) {
      this.asr.abort();
    }
    this.watchUtterance = true;
    this.setState(STATE_LISTENING);
    if (!this.asr) {
      return;
    }
    await this.asr.startExternal(
      (text: string) => {
        if (this.watchUtterance && this.watchSink) {
          this.watchSink.onPartial(text);
        }
      },
      (text: string) => {
        this.onWatchFinal(text);
      },
      () => {
        this.onWatchFinal('');
      }
    );
  }

  watchAudioChunk(data: Uint8Array): void {
    if (this.watchUtterance && this.asr) {
      this.asr.writeExternal(data);
    }
  }

  watchAudioEnd(): void {
    if (this.watchUtterance && this.asr) {
      this.asr.finishExternal();
    }
  }

  // 手表文字区 ESC：停当前回答/取消当前句，仍留在手表连续模式
  watchEsc(): void {
    if (!this.watchActive) {
      return;
    }
    this.watchUtterance = false;
    this.cancel();
    if (this.watchActive) {
      this.setState(STATE_LISTENING);
    }
  }

  private onWatchFinal(raw: string): void {
    if (!this.watchUtterance) {
      return;
    }
    this.watchUtterance = false;
    // 外部流收到 final 后要主动结束引擎会话，否则下一句会报 1002200006 busy
    if (this.asr) {
      this.asr.stop().catch((e: Error) => {
        this.log('asr.watch.stop', e.message);
      });
    }
    const text: string = (raw || '').trim();
    const meaningful: string = text.replace(/[。！？，、,.!?：:；;\s]/g, '');
    if (!text || meaningful.length === 0) {
      this.log('watch.empty', 'no speech');
      if (this.watchActive) {
        const rejectAt: number = AppStorage.get<number>('asrVpRejectAt') ?? 0;
        if (Date.now() - rejectAt < 2500) {
          const rejectMsg: string = AppStorage.get<string>('asrVpReject') ?? '声纹不匹配';
          if (this.watchSink) {
            this.watchSink.onError(rejectMsg);
          }
          this.setState(STATE_ERROR);
          setTimeout(() => {
            if (this.watchActive && this.state() === STATE_ERROR) {
              this.setState(STATE_IDLE);
            }
          }, 1200);
        } else {
          this.setState(STATE_IDLE);
        }
      }
      return;
    }
    this.log('watch.final', text);
    if (this.watchSink) {
      this.watchSink.onUser(text);
    }
    this.userText = text;
    AppStorage.setOrCreate<string>('voiceUser', text);
    AppStorage.setOrCreate<string>('voicePartial', '');
    AppStorage.setOrCreate<string>('voiceSentText', text);
    AppStorage.setOrCreate<number>('voiceSentSeq', Date.now());
    this.runWatchText(text);
  }

  // 手表这句话：先走语音指令（新话题/话题/Agent 等），不是指令才发给 Hub
  private async runWatchText(text: string): Promise<void> {
    this.refreshHub();
    this.ensureBg('audioPlayback');
    let handled: boolean = false;
    try {
      handled = await this.handleVoiceCommand(text);
    } catch (e) {
      this.log('watch.cmd.error', (e as Error).message);
    }
    if (handled) {
      this.log('watch.cmd', text);
      const st: string = this.state();
      if (this.watchActive && st !== STATE_SPEAKING && st !== STATE_IDLE) {
        this.setState(STATE_IDLE);
      }
      return;
    }
    this.setState(STATE_THINKING);
    this.send(text).catch((e: Error) => {
      this.fail(e.message);
    });
  }

  // 手表顶部显示用的当前默认 Agent（与手机默认唤醒 Agent 一致）
  getWatchAgentLabel(): string {
    const s: AppSettings = settingsStore.get();
    const wake: string = wakeLabelOf(s);
    if (wake.length > 0) {
      return wake;
    }
    this.refreshHub();
    const h: HubConfig | null = this.activeHub;
    if (!h) {
      return '';
    }
    return this.fullLabel(h, h.agentId);
  }

  getWatchAgentKey(): string {
    const s: AppSettings = settingsStore.get();
    const wake: string = (s.wakeAgentId || '').trim();
    if (wake.length > 0) {
      return wake;
    }
    this.refreshHub();
    const h: HubConfig | null = this.activeHub;
    if (!h) {
      return '';
    }
    return `${h.id}|${h.agentId}`;
  }

  private savedAgentLabel(hub: HubConfig | null, saved: SavedAgent): string {
    if (!hub || hub.name === '本地') {
      return saved.name || saved.agentId;
    }
    const id: string = saved.agentId;
    const uuidLike: boolean = id.length > 20 && id.indexOf('-') >= 0;
    let label: string = uuidLike && saved.name ? saved.name : id;
    if (label.indexOf('.') < 0) {
      label = `${hub.name}.${label}`;
    }
    return label;
  }

  private findHubById(s: AppSettings, hubId: string): HubConfig | null {
    for (const h of s.hubs) {
      if (h.id === hubId) {
        return h;
      }
    }
    return null;
  }

  // 手表 Agent 选择页：手机端 pinnedAgents（与手机顶部 pin 的列表一致）
  getWatchAgents(): WatchAgentInfo[] {
    const s: AppSettings = settingsStore.get();
    const cur: string = this.getWatchAgentKey();
    const ids: string[] = s.pinnedAgents || [];
    const out: WatchAgentInfo[] = [];
    const seen: string[] = [];
    for (const raw of ids) {
      const bar: number = raw.indexOf('|');
      let hubId: string = bar > 0 ? raw.slice(0, bar) : s.activeHubId;
      const agentId: string = bar > 0 ? raw.slice(bar + 1) : raw;
      let saved: SavedAgent | null = findSavedAgent(s, hubId, agentId);
      if (!saved && bar < 0) {
        for (const a of s.agents || []) {
          if (a.agentId === agentId) {
            saved = a;
            break;
          }
        }
      }
      if (!saved) {
        continue;
      }
      const key: string = `${saved.hubId}|${saved.agentId}`;
      if (seen.indexOf(key) >= 0) {
        continue;
      }
      seen.push(key);
      const hub: HubConfig | null = this.findHubById(s, saved.hubId);
      out.push({ key: key, label: this.savedAgentLabel(hub, saved), current: key === cur });
    }
    if (out.length === 0 && cur.length > 0) {
      out.push({ key: cur, label: this.getWatchAgentLabel(), current: true });
    }
    return out;
  }

  // 手表选择 Agent：写入手机端设置，并找回它最近一条会话
  async selectWatchAgent(key: string): Promise<boolean> {
    const bar: number = key.indexOf('|');
    if (bar <= 0) {
      return false;
    }
    const hubId: string = key.slice(0, bar);
    const agentId: string = key.slice(bar + 1);
    const s: AppSettings = settingsStore.get();
    let target: HubConfig | null = this.findHubById(s, hubId);
    if (!target) {
      return false;
    }
    s.activeHubId = hubId;
    target.agentId = agentId;
    s.wakeAgentId = key;
    await settingsStore.save(s);
    this.refreshHub();
    this.log('watch.agent', key);
    const label: string = this.getWatchAgentLabel();
    AppStorage.setOrCreate<string>('agentLabel', label);
    AppStorage.setOrCreate<string>('wakeLabel', label);
    this.convId = '';
    let topic: string = '';
    try {
      const list: HubConversation[] = await hubClient.listConversations(target);
      let last: HubConversation | null = null;
      for (const c of list) {
        if (c.agentId === agentId && (!last || (c.updatedAt || '') > (last.updatedAt || ''))) {
          last = c;
        }
      }
      if (last) {
        this.convId = last.id;
        await settingsStore.setConversationId(this.convKey(target, agentId), last.id);
        topic = last.title || '';
      }
    } catch (e) {
      // 读不到就留空
    }
    AppStorage.setOrCreate<string>('convTitle', topic);
    return true;
  }

  private watchClip(t: string): string {
    // Wear Engine 单条消息 ≤ 4096 字节；按字符保守截断
    return t.length > 850 ? t.slice(0, 850) + '…' : t;
  }

  private pushWatchReply(done: boolean): void {
    if (!this.watchActive || !this.watchSink) {
      return;
    }
    if (done) {
      if (this.watchReplyTimer >= 0) {
        clearTimeout(this.watchReplyTimer);
        this.watchReplyTimer = -1;
      }
      this.watchSink.onReply(this.watchClip(this.replyText), true);
      return;
    }
    if (this.watchReplyTimer >= 0) {
      return;
    }
    this.watchReplyTimer = setTimeout(() => {
      this.watchReplyTimer = -1;
      if (this.watchActive && this.watchSink) {
        this.watchSink.onReply(this.watchClip(this.replyText), false);
      }
    }, 200);
  }

  // 进后台：停识别、释放麦克风、停长时任务
  async releaseMic(): Promise<void> {
    this.disarmed = true;
    this.resident = false;
    this.uttText = '';
    this.finishing = false;
    this.heardAnything = false;
    this.clearFallback();
    this.clearSilenceWatch();
    this.clearContinuousTimer();
    this.clearTtsWatchdog();
    this.stopBargeListening();
    if (this.tts) {
      this.tts.stopAll();
    }
    wakeWordService.setActive(false);
    if (this.asr) {
      await this.asr.releaseCapture();
    }
    this.setState(STATE_IDLE);
  }

  // 预热：建好识别引擎但不录音
  // 回到前台：允许重新开麦并预热
  async arm(): Promise<void> {
    this.disarmed = false;
    await this.warmUp();
    wakeWordService.reload();
    wakeWordService.setActive(this.state() === STATE_IDLE && !this.disarmed);
  }

  async warmUp(): Promise<void> {
    if (this.disarmed) {
      // 已经进后台释放过了，别再悄悄把麦克风起来
      return;
    }
    if (this.asr) {
      await this.asr.warm();
      // 采集常驻需要长时任务撑着
      this.resident = true;
      this.ensureBg('audioRecording');
    }
  }

  private log(tag: string, detail: string): void {
    hilog.info(0x0000, TAG, '%{public}s %{public}s', tag, detail);
    this.logToFile(tag, detail);
  }

  // 语音链路日志同时落盘（app files/voice-pipeline.log，超过 1MB 轮转一份 .prev）：
  // 车内失声等只在车上复现的问题，下次上车前不用连电脑抓 hilog，事后直接取文件。
  private logToFile(tag: string, detail: string): void {
    if (!this.ctx) {
      return;
    }
    try {
      const d = new Date();
      const p2 = (n: number): string => n < 10 ? `0${n}` : `${n}`;
      const p3 = (n: number): string => n < 10 ? `00${n}` : (n < 100 ? `0${n}` : `${n}`);
      const ts: string = `${d.getFullYear()}-${p2(d.getMonth() + 1)}-${p2(d.getDate())} ${p2(d.getHours())}:${p2(d.getMinutes())}:${p2(d.getSeconds())}.${p3(d.getMilliseconds())}`;
      const file: string = `${this.ctx.filesDir}/voice-pipeline.log`;
      try {
        const st = fs.statSync(file);
        if (st.size > 1024 * 1024) {
          const prev: string = `${file}.prev`;
          try { fs.unlinkSync(prev); } catch (e) { /* ignore */ }
          fs.renameSync(file, prev);
        }
      } catch (e) {
        // 文件还不存在
      }
      const f = fs.openSync(file, fs.OpenMode.APPEND | fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, `${ts} ${tag} ${detail}\n`);
      fs.closeSync(f);
    } catch (e) {
      // 写日志失败不影响语音主链路
    }
  }

  private state(): string {
    return AppStorage.get<string>('voiceState') ?? STATE_IDLE;
  }

  // 文字模式下不算连续语音：不自动续听、TTS 待机回调也不重新开麦
  private isContinuous(): boolean {
    if (this.watchActive) {
      return false;
    }
    return !this.textMode && (this.cardMode || settingsStore.get().voiceMode);
  }

  private setState(s: string): void {
    const prev: string = this.state();
    if (prev !== s) {
      // 状态机关键日志：排查「第二轮卡死」时看状态有没有真的回到 listening
      this.log('state', `${prev} -> ${s}`);
      if (this.watchActive && this.watchSink) {
        try {
          this.watchSink.onStatus(s);
        } catch (e) {
          // P2P 推送失败不影响手机侧状态机
        }
      }
    }
    AppStorage.setOrCreate<string>('voiceState', s);
    wakeWordService.setActive(s === STATE_IDLE && !this.disarmed);
    piPManager.update();
    const active: boolean = this.textMode
      ? s === STATE_LISTENING
      : (s === STATE_LISTENING || s === STATE_SPEAKING || s === STATE_THINKING);
    piPManager.setPlayState(active);
    if (this.ctx) {
      updateCards(this.ctx, s, this.cardText(s)).catch(() => {});
    }
    if (s === STATE_IDLE) {
      if (this.resident) {
        // 常驻模式：回到音频长时任务，别把进程放走
        this.ensureBg('audioRecording');
      } else {
        this.stopBg();
      }
    }
  }

  // 小卡片待机计时：文字回答和 TTS 都结束后才开始算 10 秒。
  // 不是从“开始播报”算，也不是从“文字流结束”算；TTS 还在播就一直等。
  private clearIdleTimer(): void {
    if (this.idleTimer >= 0) {
      clearTimeout(this.idleTimer);
      this.idleTimer = -1;
    }
  }

  // 文字流和 TTS 都结束 → 从现在开始 10 秒倒计时
  private armCardIdle(): void {
    if (!this.streamDone || this.stream) {
      return;
    }
    if (this.tts && this.tts.isSpeaking()) {
      // TTS 播完时 onIdle 会再调一次
      return;
    }
    if (this.answerDoneAt > 0) {
      return; // 已经在倒计时
    }
    this.answerDoneAt = Date.now();
    this.clearIdleTimer();
    this.idleTimer = setTimeout(() => {
      this.idleTimer = -1;
      this.finishCardIdle();
    }, 10000);
  }

  private finishCardIdle(): void {
    if (!this.streamDone || this.stream) {
      return;
    }
    // 倒计时途中 TTS 又开始了（极端情况）：等它播完重新倒计时
    if (this.tts && this.tts.isSpeaking()) {
      this.answerDoneAt = 0;
      return;
    }
    const s = this.state();
    this.answerDoneAt = 0;
    this.streamDone = false;
    this.clearIdleTimer();
    if (s === STATE_SPEAKING) {
      this.setState(STATE_IDLE);
    }
  }

  // 卡片右侧显示什么
  private cardText(s: string): string {
    if (s === STATE_LISTENING) {
      // 小卡片只显示当前这一侧：我在说话就只显示我的识别文字
      const partial = AppStorage.get<string>('voicePartial') ?? '';
      if (partial.length > 0) {
        return partial;
      }
      return '正在听…';
    }
    if (s === STATE_THINKING) {
      // 打断后先显示我刚说的话，等回复开始再切到 Agent 的输出
      const u = AppStorage.get<string>('voiceUser') ?? '';
      return u.length > 0 ? `你：${u.slice(0, 60)}` : '思考中…';
    }
    if (s === STATE_SPEAKING) {
      // 输出时只显示 Agent 的回复，不再把“你：…”带进来
      return this.replyText.length > 0 ? this.replyText : '正在回答…';
    }
    if (s === STATE_ERROR) {
      return AppStorage.get<string>('voiceError') ?? '出错了';
    }
    // 待机交给 CardBridge 用完整的唤醒 Agent 名（如 M1.jarvis），不要再写死 Jarvis
    return '';
  }

  // 流式文字节流回刷卡片，别每次都发
  private cardTick: boolean = false;
  private pushCard(): void {
    if (!this.ctx || this.cardTick) {
      return;
    }
    this.cardTick = true;
    const ctx = this.ctx;
    setTimeout(() => {
      this.cardTick = false;
      const s = this.state();
      updateCards(ctx, s, this.cardText(s)).catch(() => {});
      piPManager.update();
    }, 250);
  }

  // 后台保活：听的时候 audioRecording，思考/播报的时候 audioPlayback。
  // 连续语音/常驻期间一次申请 dual（录 + 播）任务：退到小窗后台后不再来回 stop/start 切换，
  // 避免后台被系统拒绝重新起长时任务导致进程冻结、TTS 播完后再说话没反应。
  private async ensureBg(mode: string): Promise<void> {
    if (!this.ctx) {
      return;
    }
    const dual: boolean = (mode === 'audioRecording' || mode === 'audioPlayback') &&
      (this.isContinuous() || this.resident || this.cardMode);
    const key: string = dual ? 'audioRecording+audioPlayback' : mode;
    if (this.bgMode === key) {
      return;
    }
    await this.stopBg();
    const want: Want = { bundleName: 'com.ronnie.jarvisphone', abilityName: 'EntryAbility' };
    const info: wantAgent.WantAgentInfo = {
      wants: [want],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 10,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    let agent: WantAgent;
    try {
      agent = await wantAgent.getWantAgent(info);
    } catch (e) {
      this.log('bg.error', `wantAgent: ${(e as Error).message}`);
      return;
    }
    if (dual) {
      try {
        await backgroundTaskManager.startBackgroundRunning(this.ctx, ['audioRecording', 'audioPlayback'], agent);
        this.bgMode = key;
        this.log('bg', 'audioRecording+audioPlayback 长时任务已启动');
        return;
      } catch (e) {
        this.log('bg.error', `dual: ${(e as Error).message}`);
      }
    }
    try {
      await backgroundTaskManager.startBackgroundRunning(this.ctx, [mode], agent);
      this.bgMode = mode;
      this.log('bg', `${mode} 长时任务已启动`);
    } catch (e) {
      this.log('bg.error', (e as Error).message);
    }
  }

  private async stopBg(): Promise<void> {
    if (!this.bgMode || !this.ctx) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.ctx);
      this.log('bg', '长时任务已停止');
    } catch (e) {
      this.log('bg.warn', (e as Error).message);
    }
    this.bgMode = '';
  }

  // Agent 显示名统一带 Hub 前缀：M1.jarvis / M5.jarvis，卡片和语音提示都分得清
  private fullLabel(hub: HubConfig, name: string): string {
    const n: string = String(name || '').trim();
    if (n.length === 0) {
      return hub.name;
    }
    return n.indexOf('.') >= 0 ? n : `${hub.name}.${n}`;
  }

  // 大卡片点 Agent tab：切 Hub + Agent，并找回它最近一条会话
  async selectAgent(hubId: string, agentId: string): Promise<void> {
    if (hubId.length === 0 || agentId.length === 0) {
      return;
    }
    const s: AppSettings = settingsStore.get();
    let target: HubConfig | null = null;
    for (const h of s.hubs) {
      if (h.id === hubId) {
        target = h;
      }
    }
    if (!target) {
      return;
    }
    s.activeHubId = hubId;
    target.agentId = agentId;
    s.wakeAgentId = `${hubId}|${agentId}`;
    await settingsStore.save(s);
    // 大卡片选中谁就跟谁语音：把它同步成默认 Agent
    this.useDefaultAgent();
    const hub: HubConfig | null = this.activeHub;
    if (!hub) {
      return;
    }
    let label: string = this.fullLabel(hub, agentId);
    const saved: SavedAgent | null = findSavedAgent(s, hubId, agentId);
    if (saved) {
      label = this.fullLabel(hub, saved.name || saved.agentId);
    }
    AppStorage.setOrCreate<string>('agentLabel', label);
    AppStorage.setOrCreate<string>('wakeLabel', label);
    // 找回这个 Agent 最近一条会话
    let last: HubConversation | null = null;
    try {
      const list: HubConversation[] = await hubClient.listConversations(hub);
      for (const c of list) {
        if (c.agentId === agentId && (!last || (c.updatedAt || '') > (last.updatedAt || ''))) {
          last = c;
        }
      }
    } catch (e) {
      // 读不到就留空
    }
    if (last) {
      this.convId = last.id;
      await settingsStore.setConversationId(this.convKey(hub, agentId), last.id);
      AppStorage.setOrCreate<string>('convTitle', last.title || '');
    } else {
      this.convId = '';
      AppStorage.setOrCreate<string>('convTitle', '');
    }
    AppStorage.setOrCreate<string>('voiceUser', '');
    AppStorage.setOrCreate<string>('voiceReply', '');
    this.answerDoneAt = 0;
    this.streamDone = false;
    this.clearIdleTimer();
    if (this.ctx) {
      updateCards(this.ctx, this.state(), this.cardText(this.state())).catch(() => {});
    }
  }

  private refreshHub(): void {
    const settings = settingsStore.get();
    this.activeHub = activeHub(settings);
    AppStorage.setOrCreate<string>('hubName', this.activeHub ? this.activeHub.name : '未配置');
  }

  // 设置页保存后调用：Hub 地址/Token/Agent 可能变了，语音链路不能继续用旧缓存
  onSettingsChanged(): void {
    this.refreshHub();
    wakeWordService.reload();
    wakeWordService.setActive(this.state() === STATE_IDLE && !this.disarmed);
  }

  // 唤醒词命中：相当于替主人点了一下麦克风，进入现有聆听/对话链路
  private onWakeWordHit(kw: string): void {
    if (this.wakeStarting || this.disarmed || this.state() !== STATE_IDLE) {
      return;
    }
    const now: number = Date.now();
    if (now - this.lastWakeAt < 1500) {
      return;
    }
    this.lastWakeAt = now;
    this.wakeStarting = true;
    this.log('wake.hit', kw);
    AppStorage.setOrCreate<string>('wakeWordHit', `${kw}|${now}`);
    AppStorage.setOrCreate<number>('wakeWordHitSeq', now);
    try {
      promptAction.showToast({ message: `唤醒：${kw}`, duration: 1500 });
    } catch (e) {
      // 后台没有 UI 上下文时忽略
    }
    this.startListening(this.cardMode, false).then(() => {
      this.wakeStarting = false;
    }).catch((e: Error) => {
      this.wakeStarting = false;
      this.log('wake.start.error', e.message);
    });
  }

  async cardTap(): Promise<void> {
    // 小卡片/大卡片都不属于某个聊天页：用默认唤醒 Agent（大卡片选中的 tab 会同步成唤醒 Agent）
    this.useDefaultAgent();
    const s = this.state();
    // 卡片模式再点一下 = 退出交互模式（回待机），不是再发一次
    if (this.cardMode && (s === STATE_IDLE || s === STATE_LISTENING)) {
      await this.exitCardMode();
      return;
    }
    if (s === STATE_IDLE || s === STATE_ERROR) {
      await this.startListening(true);
    } else if (s === STATE_LISTENING) {
      await this.stopAndSend();
    } else {
      // 思考/播报中：点卡片 = 打断当前回答并立刻开麦，接着说话
      this.cardMode = true;
      this.stopTtsForBarge();
      if (this.stream) {
        this.stream.cancel();
        this.stream = null;
      }
      if (this.activeHub && this.convId) {
        hubClient.stop(this.activeHub, this.convId).catch(() => {});
      }
      await this.startListening(true, true);
    }
  }

  // 退出卡片交互模式：停采集、停播报、停流，回待机
  async exitCardMode(): Promise<void> {
    this.cardMode = false;
    this.clearContinuousTimer();
    this.clearSilenceWatch();
    if (this.asr) {
      this.asr.abort();
    }
    this.stopBargeListening();
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
    const s = settingsStore.get();
    s.voiceMode = false;
    settingsStore.save(s).catch(() => {});
    AppStorage.setOrCreate<boolean>('voiceMode', false);
    this.clearIdleWatch();
    this.speakLocal('待命');
  }

  // 回到前台：如果全局语音模式还开着，恢复聆听
  async resumeVoiceMode(): Promise<void> {
    if (!settingsStore.get().voiceMode) {
      return;
    }
    this.cardMode = false;
    const s = this.state();
    if (s === STATE_IDLE || s === STATE_ERROR) {
      await this.startListening(false, true);
    } else if (s === STATE_LISTENING && this.asr && !this.asr.isRunning()) {
      await this.startListening(false, true);
    }
  }

  // 确保在聆听：PiP 打开但语音模式在空闲时调用
  async ensureVoiceListening(): Promise<void> {
    if (!this.ctx) {
      return;
    }
    const st: string = this.state();
    if (st === STATE_LISTENING || st === STATE_SPEAKING || st === STATE_THINKING) {
      return;
    }
    await this.startListening(false, true);
  }

  // ── 文字模式 ──────────────────────────────────────────────────────────────
  // 进入文字模式：不播报、不自动续听，播放/暂停手动开麦/发送。
  async enterTextMode(): Promise<void> {
    if (this.textMode) {
      return;
    }
    this.textMode = true;
    AppStorage.setOrCreate<string>('voiceModeKind', 'text');
    this.clearIdleWatch();
    this.clearContinuousTimer();
    this.clearSilenceWatch();
    this.stopBargeListening();
    if (this.tts) {
      this.tts.stopAll();
    }
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
    if (this.asr && this.asr.isRunning()) {
      this.asr.abort();
    }
    this.finishing = false;
    this.restarting = false;
    this.resident = false;
    this.setState(STATE_IDLE);
    piPManager.setMode('text');
    piPManager.update();
    this.speakLocal('文字模式：点播放开始说话，再点停止发送');
  }

  // 回到全双工：恢复自动续听
  async exitTextMode(): Promise<void> {
    if (!this.textMode) {
      return;
    }
    this.textMode = false;
    AppStorage.setOrCreate<string>('voiceModeKind', 'duplex');
    this.clearTextClear();
    this.clearTopicList();
    if (this.asr && this.asr.isRunning()) {
      this.asr.abort();
    }
    this.finishing = false;
    this.restarting = false;
    this.resident = false;
    this.setState(STATE_IDLE);
    piPManager.setMode('duplex');
    piPManager.update();
    if (settingsStore.get().voiceMode) {
      await this.startListening(this.cardMode, true);
    }
    this.speakLocal('已回到全双工');
  }

  // 关闭语音/小窗时复位：不要把小窗的 textMode 留在语音管线里
  resetMode(): void {
    this.textMode = false;
    AppStorage.setOrCreate<string>('voiceModeKind', 'duplex');
    this.clearTextClear();
    this.clearTopicList();
    this.clearIdleWatch();
    this.clearContinuousTimer();
    piPManager.update();
  }

  // 文字模式的播放/暂停：第一次开麦，第二次停止并发送
  async textPlayPause(): Promise<void> {
    if (!this.textMode) {
      return;
    }
    const st: string = this.state();
    if (st === STATE_LISTENING) {
      await this.stopAndSend();
      return;
    }
    if (st === STATE_THINKING) {
      return;
    }
    await this.startListening(false, false);
  }

  // ── 语音话题列表 ──────────────────────────────────────────────────────────
  private shortTitle(title: string): string {
    let t: string = (title || '未命名').replace(/^(WB|MB|MBP)\s*·\s*/, '').trim();
    if (t.length === 0) {
      t = '未命名';
    }
    return t.length > 14 ? t.slice(0, 14) + '…' : t;
  }

  private clearTopicTimer(): void {
    if (this.topicClearTimer >= 0) {
      clearTimeout(this.topicClearTimer);
      this.topicClearTimer = -1;
    }
  }

  private clearTopicList(): void {
    this.clearTopicTimer();
    this.topicList = [];
    this.topicPage = 0;
    this.topicListAt = 0;
    AppStorage.setOrCreate<string[]>('voiceTopicList', []);
    AppStorage.setOrCreate<number>('voiceTopicPage', 0);
    piPManager.update();
  }

  private async listTopics(page: number): Promise<void> {
    const hub: HubConfig | null = this.activeHub || activeHub(settingsStore.get());
    if (!hub) {
      this.speakLocal('还没配置 Hub');
      return;
    }
    try {
      const all: HubConversation[] = await hubClient.listConversations(hub);
      const mine: HubConversation[] = all.filter((c: HubConversation) => {
        return !c.agentId || c.agentId === hub.agentId;
      });
      mine.sort((a: HubConversation, b: HubConversation) => {
        return (b.updatedAt || '').localeCompare(a.updatedAt || '');
      });
      const size: number = 10;
      const maxPage: number = Math.max(0, Math.ceil(mine.length / size) - 1);
      const p: number = Math.max(0, Math.min(page, maxPage));
      const slice: HubConversation[] = mine.slice(p * size, p * size + size);
      this.topicList = slice;
      this.topicPage = p;
      this.topicListAt = Date.now();
      const lines: string[] = [];
      for (let i = 0; i < slice.length; i++) {
        lines.push(`${p * size + i + 1}. ${this.shortTitle(slice[i].title || '')}`);
      }
      AppStorage.setOrCreate<string[]>('voiceTopicList', lines);
      AppStorage.setOrCreate<number>('voiceTopicPage', p);
      piPManager.update();
      this.clearTopicTimer();
      this.topicClearTimer = setTimeout(() => {
        this.topicClearTimer = -1;
        this.clearTopicList();
      }, 120000);
      if (slice.length === 0) {
        this.speakLocal('还没有话题');
        return;
      }
      if (this.textMode) {
        this.speakLocal(`第 ${p + 1} 页，共 ${mine.length} 个话题`);
      } else {
        const parts: string[] = [`第 ${p + 1} 页，共 ${mine.length} 个话题`];
        for (let i = 0; i < slice.length; i++) {
          parts.push(`第 ${p * size + i + 1} 个，${this.shortTitle(slice[i].title || '')}`);
        }
        this.speakLocal(parts.join('；'));
      }
    } catch (e) {
      this.speakLocal(`读取话题失败：${(e as Error).message}`);
    }
  }

  private async resumeTopic(n: number): Promise<void> {
    const idx: number = n - this.topicPage * 10 - 1;
    if (idx < 0 || idx >= this.topicList.length) {
      this.speakLocal(`没有第 ${n} 个话题`);
      return;
    }
    const hub: HubConfig | null = this.activeHub || activeHub(settingsStore.get());
    if (!hub) {
      this.speakLocal('还没配置 Hub');
      return;
    }
    const c: HubConversation = this.topicList[idx];
    this.convId = c.id;
    await settingsStore.setConversationId(this.convKey(hub, hub.agentId), c.id);
    AppStorage.setOrCreate<string>('voiceConvId', c.id);
    AppStorage.setOrCreate<number>('voiceConvSeq', Date.now());
    AppStorage.setOrCreate<string>('convTitle', c.title || '');
    const title: string = this.shortTitle(c.title || '');
    this.clearTopicList();
    this.speakLocal(`已回到：${title}`);
  }

  private speakCurrentTopic(): void {
    const title: string = AppStorage.get<string>('convTitle') || '';
    if (title.length > 0) {
      this.speakLocal(`当前话题：${this.shortTitle(title)}`);
    } else if (this.convId.length > 0) {
      this.speakLocal('当前话题还没有名字');
    } else {
      this.speakLocal('还没有打开话题');
    }
  }

  private parseCnNumber(s: string): number {
    if (/^\d+$/.test(s)) {
      return Number(s);
    }
    const map: Record<string, number> = {
      '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5,
      '六': 6, '七': 7, '八': 8, '九': 9, '十': 10
    };
    if (s === '十') {
      return 10;
    }
    if (s.length === 2 && s.charAt(0) === '十') {
      return 10 + (map[s.charAt(1)] || 0);
    }
    return map[s] || 0;
  }

  // 应用设置里的麦克风模式；正在听就重启一轮采集
  async applyMicMode(): Promise<void> {
    if (!this.asr) {
      return;
    }
    const mm: string = settingsStore.get().micMode || 'smart';
    this.micModeApplied = mm;
    this.asr.setMicMode(mm);
    await this.asr.releaseCapture();
    if (this.state() === STATE_LISTENING) {
      await this.startListening(this.cardMode, true);
    }
  }

  bindConversation(hub: HubConfig | null, convId: string): void {
    if (hub) {
      this.activeHub = hub;
      this.boundAgentId = hub.agentId;
      this.followChat = true;
    }
    if (convId && convId.length > 0) {
      this.convId = convId;
    }
  }

  // 卡片/独立语音页：没有聊天页上下文，回到默认唤醒 Agent
  useDefaultAgent(): void {
    this.followChat = false;
    this.boundAgentId = '';
    this.refreshHub();
  }

  async toggle(): Promise<void> {
    // EntryAbility 和 VoiceAbility 可能同时在线，同一次点击只当一次
    const now = Date.now();
    if (now - this.lastToggleAt < 500) {
      return;
    }
    this.lastToggleAt = now;
    const s = this.state();
    if (s === STATE_IDLE || s === STATE_ERROR) {
      await this.startListening();
    } else if (s === STATE_LISTENING) {
      await this.stopAndSend();
    } else {
      this.cancel();
    }
  }

  async startListening(card: boolean = false, preserve: boolean = false): Promise<void> {
    if (this.startingListen) {
      this.log('asr.start.skip', 'start already in flight');
      return;
    }
    this.startingListen = true;
    try {
      await this.startListeningInner(card, preserve);
    } finally {
      this.startingListen = false;
    }
  }

  private async startListeningInner(card: boolean = false, preserve: boolean = false): Promise<void> {
    if (!this.ctx || !this.asr) {
      return;
    }
    this.lastListenAt = Date.now();
    const mm: string = settingsStore.get().micMode || 'smart';
    if (this.micModeApplied !== mm) {
      this.micModeApplied = mm;
      await this.asr.releaseCapture();
      this.asr.setMicMode(mm);
    }
    const ac: AsrConfig = settingsStore.get().asr;
    this.asr.setAsrConfig(ac.engine, activeAsrCloud(ac));
    this.asr.resetDataClock();
    // 语音模式可能先于第一句话启动：把当前 Hub+Agent 已绑定的话题接上，
    // 这样“重命名话题”等本地指令不会因为 convId 为空而失败。
    if (!this.activeHub) {
      this.activeHub = activeHub(settingsStore.get());
    }
    if (this.activeHub && this.convId.length === 0) {
      const bound = await settingsStore.getConversationId(this.convKey(this.activeHub, this.activeHub.agentId));
      if (bound.length > 0) {
        this.convId = bound;
      } else {
        const fromUi = AppStorage.get<string>('voiceConvId') ?? '';
        if (fromUi.length > 0) {
          this.convId = fromUi;
        }
      }
    }
    // 新一轮：取消上一轮的回答倒计时
    this.answerDoneAt = 0;
    this.streamDone = false;
    this.clearIdleTimer();
    this.clearContinuousTimer();
    if (!preserve) {
      this.cardMode = card;
    }
    if (this.disarmed) {
      // 麦克风已为省电释放，后台起不来，给卡片一句提示就行
      const ctx = this.ctx;
      updateCards(ctx, STATE_IDLE, '先打开 App').catch(() => {});
      return;
    }
    if (!preserve && (this.state() === STATE_SPEAKING || this.state() === STATE_THINKING)) {
      this.cancel();
    }
    // 上一轮回复可能还在流式返回：开麦前一律掐掉，别让旧回复打断新录音
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
    this.clearFallback();
    const granted = await this.ensureMic();
    if (!granted) {
      this.fail('麦克风权限未授予');
      return;
    }
    this.sentenceBuffer = '';
    this.clearTextClear();
    AppStorage.setOrCreate<string>('voicePartial', '');
    if (!preserve) {
      this.userText = '';
      this.replyText = '';
      this.uttText = '';
      this.heardAnything = false;
      this.finishing = false;
      AppStorage.setOrCreate<string>('voiceUser', '');
      AppStorage.setOrCreate<string>('voiceReply', '');
    }
    AppStorage.setOrCreate<string>('voiceError', '');
    this.setState(STATE_LISTENING);
    if (this.isContinuous()) {
      this.startIdleWatch();
    }
    // 用户第一次点麦克风/卡片后才进常驻模式，App 关掉就释放
    this.resident = true;
    // 必须先等长时任务起来：后台点卡片时如果先开识别，
    // 系统会直接拒绝（识别引擎报 system error）
    await this.ensureBg('audioRecording');
    try {
      // preserve=true 是同一句话的中途重开（引擎停顿/音频恢复）：保留已经累计的文字，
      // 静音计时从上一段继续算，不要当新一句清空
      if (!preserve) {
        this.heardAnything = false;
        this.lastVoiceAt = Date.now();
      }
      this.startSilenceWatch();
      if (this.cardMode) {
        this.armContinuousIdle(60000);
      }
      // 长跑很多轮后主动重建一次识别引擎：系统引擎累计会话多了以后偶尔不再响应，
      // 主动换一个比等它卡死再恢复更稳
      if (this.asr.sessionsSinceRecycle() >= 80) {
        this.log('asr.recycle.prevent', `sessions=${this.asr.sessionsSinceRecycle()}`);
        this.asr.recycleEngine();
      }
      // 先彻底停掉 barge 的 ASR，否则 start 会因 running=true 直接返回，
      // 回调仍指向 barge（bargeActive 已 false），表现为麦克风亮着但不聆听。
      this.bargeActive = false;
      if (this.asr.isRunning()) {
        try { await this.asr.stop(); } catch (e) {}
      }
      await this.asr.start(
        (text: string) => {
          // 实时中间结果：一边说一边出字
          if (text.length > 0) {
            this.heardAnything = true;
            this.lastVoiceAt = Date.now();
            this.clearContinuousTimer();
          }
          AppStorage.setOrCreate<string>('voicePartial', text);
          this.pushCard();
        },
        (text: string) => {
          this.onSegmentFinal(text);
        },
        () => {
          this.onAsrClosed();
        },
        () => {
          // 声纹拒绝/丢弃本轮 final：清掉累计状态和静音计时基线，避免空文本 send 循环
          this.heardAnything = false;
          this.uttText = '';
          this.lastVoiceAt = Date.now();
          AppStorage.setOrCreate<string>('voicePartial', '');
          this.pushCard();
        }
      );
      // 单轮模式不再做 20 秒强制收音：长句/测试文本可以一直说，
      // 由 ASR final 或静音计时决定何时发送；连续模式本来就不强制。
      this.clearFallback();
    } catch (e) {
      // 启动识别失败：麦克风/长时任务要一起收掉，否则一直占着且下次开麦静默失败
      this.clearFallback();
      this.clearSilenceWatch();
      try {
        if (this.asr) {
          await this.asr.stop();
        }
      } catch (e2) {
        // ignore
      }
      await this.stopBg();
      this.fail(`启动识别失败：${(e as Error).message}`);
    }
  }

  // 联调用：把 rawfile 里的 PCM 按实时节奏喂进去，观察是否边放边出字
  async testPcm(): Promise<void> {
    if (!this.ctx || !this.asr) {
      return;
    }
    this.heardAnything = false;
    this.lastVoiceAt = Date.now();
    this.setState(STATE_LISTENING);
    const bytes = await this.ctx.resourceManager.getRawFileContent('asr_test.pcm');
    let lastLogged = '';
    await this.asr.recognizePcm(bytes,
      (text: string) => {
        if (text.length > 0) {
          this.heardAnything = true;
          this.lastVoiceAt = Date.now();
        }
        AppStorage.setOrCreate<string>('voicePartial', text);
        this.pushCard();
        if (text !== lastLogged) {
          lastLogged = text;
          this.log('asr.partial', text);
        }
      },
      (text: string) => {
        this.log('asr.final', text);
        this.onFinal(text);
      }
    );
  }

  // 单一存活看门狗：只在「正在听但已收不到音频帧 / 引擎一直没 ready / 会话不在跑」时触发。
  // 不再换源轮换：自动档选源是确定的；统一保持常驻地重建采集并重开会话，短时间反复失败退避并重建引擎。
  private recoverListening(reason: string): void {
    if (!this.asr || this.audioRecovering || this.restarting) {
      return;
    }
    const now: number = Date.now();
    if (now - this.recoverAt > 30000) {
      this.recoverAttempt = 0;
    }
    this.recoverAttempt++;
    this.recoverAt = now;
    const recycle: boolean = this.recoverAttempt % 3 === 0;
    const delay: number = this.recoverAttempt >= 4 ? 1500 : 0;
    this.log('asr.watchdog', `${reason} try=${this.recoverAttempt} recycle=${recycle} delay=${delay}`);
    this.audioRecovering = true;
    const go = (): void => {
      if (this.state() !== STATE_LISTENING || this.finishing || this.restarting || this.startingListen) {
        this.log('asr.watchdog.skip', `state=${this.state()} restarting=${this.restarting}`);
        this.audioRecovering = false;
        return;
      }
      if (recycle && this.asr) {
        this.asr.recycleEngine();
      }
      const rebuild = this.asr ? this.asr.rebuildCaptureKeepAlive() : Promise.resolve();
      rebuild.then(() => {
        // 重建期间状态可能已经进入思考/播报或已有新会话：不要再补启动，避免并发撞 busy
        if (this.state() !== STATE_LISTENING || this.finishing || this.restarting || this.startingListen) {
          this.log('asr.watchdog.skip', `state=${this.state()} restarting=${this.restarting}`);
          return;
        }
        return this.startListening(this.cardMode, true);
      }).then(() => {
        this.audioRecovering = false;
      }).catch((e: Error) => {
        this.audioRecovering = false;
        this.log('asr.watchdog.error', e.message);
      });
    };
    if (delay > 0) {
      setTimeout(go, delay);
    } else {
      go();
    }
  }

  // 静音检测：说完了自动收；一直没人说话就回待机
  private startSilenceWatch(): void {
    this.clearSilenceWatch();
    this.silenceTimer = setInterval(() => {
      if (this.state() !== STATE_LISTENING) {
        this.clearSilenceWatch();
        return;
      }
      const continuous: boolean = this.isContinuous();
      if (this.asr && !this.audioRecovering && !this.restarting) {
        // 只有这三类「假在听」才恢复：不是判断用户有没有说话（安静时音频帧照样在流）
        const noFrames: boolean = this.asr.lastDataAge() > 3000;
        const engineStuck: boolean = this.asr.isRunning() && !this.asr.engineReady() &&
          this.asr.startAgeMs() > 4000 && this.asr.lastResultAge() > 4000;
        const sessionDead: boolean = continuous && !this.asr.isRunning() &&
          Date.now() - this.lastListenAt > 3000;
        if (noFrames || engineStuck || sessionDead) {
          const why: string = noFrames ? 'no-audio' : (engineStuck ? 'engine' : 'dead');
          this.recoverListening(`reason=${why}`);
          return;
        }
        if (this.recoverAttempt > 0 && !noFrames && !engineStuck && !sessionDead) {
          this.recoverAttempt = 0;
          this.log('asr.watchdog.ok', 'audio back');
        }
      }
      const quiet = Date.now() - this.lastVoiceAt;
      // 「静音自动发送」毫秒数从设置读；默认 2500。
      // 1 秒左右就提交会把“想一下再说”的停顿截成两句话，车里尤其明显。
      const settingMs = settingsStore.get().silenceMs;
      const autoMs = settingMs && settingMs > 0 ? settingMs : 2500;
      // 连续模式没人说话时不要 8 秒退出：卡片由 60 秒待命计时器管，页面一直等
      const limit = this.heardAnything ? autoMs : (continuous ? 0 : 8000);
      if (limit > 0 && quiet >= limit) {
        this.log('asr.silence', `quiet=${quiet} heard=${this.heardAnything}`);
        this.clearSilenceWatch();
        if (this.heardAnything) {
          this.stopAndSend();
        } else {
          this.cancel();
        }
      }
    }, 400);
  }

  private clearSilenceWatch(): void {
    if (this.silenceTimer >= 0) {
      clearInterval(this.silenceTimer);
      this.silenceTimer = -1;
    }
  }

  // 页面连续语音：状态卡在 idle（既不在听也不在说）超过 3 秒，自动补开一轮
  private startIdleWatch(): void {
    if (this.idleWatchTimer >= 0) {
      return;
    }
    this.idleWatchTimer = setInterval(() => {
      if (!this.isContinuous()) {
        this.clearIdleWatch();
        return;
      }
      if (this.state() === STATE_IDLE && !this.restarting && !this.finishing &&
        Date.now() - this.lastListenAt > 3000) {
        this.log('voice.idle.watchdog', 'restart');
        this.restartSession('idle-watchdog');
      }
    }, 2000);
  }

  private clearIdleWatch(): void {
    if (this.idleWatchTimer >= 0) {
      clearInterval(this.idleWatchTimer);
      this.idleWatchTimer = -1;
    }
  }

  // 用户再点一下、静音计时到点，或单轮模式引擎给出 final
  async stopAndSend(): Promise<void> {
    this.clearFallback();
    this.clearSilenceWatch();
    const text: string = this.currentUtterance();
    const meaningful: string = text.replace(/[。！？，、,.!?：:；;\s]/g, '');
    const hasText: boolean = this.heardAnything || meaningful.length > 0;
    // 这次是从 barge 尾巴接过来的：真正发送前再核一次是不是回声。
    // 是回声就丢弃并继续听，避免把 TTS 最后几个字当成新 prompt 无限循环。
    if (this.bargeSeeded && this.looksLikeTailEcho(text)) {
      this.log('barge.echo.drop', text.slice(0, 40));
      this.bargeSeeded = false;
      this.finishing = false;
      this.uttText = '';
      this.heardAnything = false;
      AppStorage.setOrCreate<string>('voicePartial', '');
      if (this.isContinuous()) {
        this.restartSession('echo-drop');
      } else {
        this.setState(STATE_IDLE);
      }
      return;
    }
    this.bargeSeeded = false;
    if (meaningful.length === 0) {
      // 没有有效文本（声纹丢弃/只有标点/空收尾）：清掉"听到过"状态，
      // 不要先切 thinking 再重启，否则会在 thinking/listening 间空转
      this.finishing = false;
      this.heardAnything = false;
      this.uttText = '';
      AppStorage.setOrCreate<string>('voicePartial', '');
      this.pushCard();
      if (this.asr) {
        this.asr.abort();
      }
      if (this.isContinuous()) {
        this.restartSession('empty');
      } else {
        this.setState(STATE_IDLE);
      }
      return;
    }
    // 先给界面立即反馈，不等引擎收尾
    this.setState(hasText ? STATE_THINKING : STATE_IDLE);
    this.finishing = true;
    // 文字已经拿到了，用 abort 结束这一轮：引擎迟到的 final 不会再触发一次发送
    if (this.asr) {
      this.asr.abort();
    }
    this.uttText = '';
    AppStorage.setOrCreate<string>('voicePartial', '');
    await this.onFinal(text);
    // 兜底：引擎没回调 final 时别一直卡在思考态。
    // 只在本轮请求确实已经结束（没有进行中的流）时才回落，否则会把正在流式输出的状态误改回待机
    setTimeout(() => {
      if (this.state() === STATE_THINKING && this.replyText.length === 0 && this.stream === null) {
        this.setState(STATE_IDLE);
      }
    }, 1500);
  }

  private clearContinuousTimer(): void {
    if (this.continuousTimer >= 0) {
      clearTimeout(this.continuousTimer);
      this.continuousTimer = -1;
    }
  }

  private armContinuousIdle(ms: number): void {
    this.clearContinuousTimer();
    this.continuousTimer = setTimeout(() => {
      this.continuousTimer = -1;
      if (this.state() === STATE_LISTENING && !this.heardAnything) {
        this.cancel();
      }
    }, ms);
  }

  private clearFallback(): void {
    if (this.fallbackTimer >= 0) {
      clearTimeout(this.fallbackTimer);
      this.fallbackTimer = -1;
    }
  }

  // 联调用：直接喂一句“识别结果”，走和真语音一样的流程
  async simulateFinal(text: string): Promise<void> {
    await this.onFinal(text);
  }

  // 联调用：模拟 barge 的 partial+final，验证回声过滤和叫停
  async simulateBarge(text: string): Promise<void> {
    this.onBargePartial(text);
    if (this.bargeTriggered) {
      this.onBargeFinal(text);
    }
  }

  // 语音指令：这几类在本地处理，不发给 agent
  private async handleVoiceCommand(text: string): Promise<boolean> {
    if (!this.activeHub) {
      this.activeHub = activeHub(settingsStore.get());
    }
    if (this.convId.length === 0) {
      const ui = AppStorage.get<string>('voiceConvId') ?? '';
      if (ui.length > 0) {
        this.convId = ui;
      }
    }
    let t = text.replace(/[。！？，、,.!?\s]/g, '');
    // 口语开头/结尾的填充词：ASR 常带“嗯 / 呃 / 那个”，别让指令匹配失败
    t = t.replace(/^(嗯|呃|额|那个|就是|诶|唉|哎|嘿|好|啊|呀|哇|哦|噢)+/, '');
    t = t.replace(/(吧|啊|呀|嘛|呗|哦|噢|哈)+$/, '');
    // ASR 常见同音字纠偏（模拟器和车内都出现过）
    t = t.replace(/列(除|楚|初|触)/g, '列出');
    t = t.replace(/话提/g, '话题');
    t = t.replace(/下一(夜|叶)/g, '下一页');
    t = t.replace(/上一(夜|叶)/g, '上一页');
    // 文字模式 / 全双工切换（按钮之外也给语音留入口）
    if (/^(文字模式|切到文字模式|进入文字模式)$/.test(t)) {
      await this.enterTextMode();
      return true;
    }
    if (/^(全双工|回到全双工|语音模式|回到语音模式)$/.test(t)) {
      await this.exitTextMode();
      return true;
    }
    // 话题列表与恢复
    if (t === '话题列表' ||
      /^(列出|列一下|列个|看看|有哪些|显示)(一下)?(最近的?)?(话题|会话|对话)(列表)?$/.test(t)) {
      await this.listTopics(0);
      return true;
    }
    if (/^(下一页|下一组|翻页|往后翻)$/.test(t)) {
      if (this.topicList.length === 0) {
        await this.listTopics(0);
      } else {
        await this.listTopics(this.topicPage + 1);
      }
      return true;
    }
    if (/^(上一页|上一组|往前翻)$/.test(t)) {
      if (this.topicList.length === 0) {
        await this.listTopics(0);
      } else {
        await this.listTopics(Math.max(0, this.topicPage - 1));
      }
      return true;
    }
    if (/^(当前|现在|这个)(的)?(话题|会话|对话)(是什么|是哪个|叫什么|叫什么名字)?$/.test(t)) {
      this.speakCurrentTopic();
      return true;
    }
    const topicNth = t.match(/^(?:回到|打开|恢复|切换到?)?第([一二三四五六七八九十两0-9]+)(?:个|条)(?:话题|会话|对话)?$/);
    if (topicNth) {
      const n: number = this.parseCnNumber(topicNth[1]);
      if (n > 0) {
        if (this.topicList.length === 0) {
          await this.listTopics(Math.floor((n - 1) / 10));
        }
        await this.resumeTopic(n);
        return true;
      }
    }
    // 刚列过话题时，直接说「三」也能恢复
    if (this.topicList.length > 0 && Date.now() - this.topicListAt < 120000 &&
      /^[一二三四五六七八九十两0-9]+$/.test(t)) {
      const n: number = this.parseCnNumber(t);
      if (n > 0) {
        await this.resumeTopic(n);
        return true;
      }
    }
    // 小窗开关
    if (/^(打开|显示|弹出)(小窗|悬浮窗|悬浮球|窗口)$/.test(t)) {
      if (!this.ctx) {
        return true;
      }
      const ctx = this.ctx as common.UIAbilityContext;
      piPManager.open(ctx).then((ok: boolean) => {
        if (ok) {
          const s = settingsStore.get();
          s.voiceMode = true;
          settingsStore.save(s).catch(() => {});
          AppStorage.setOrCreate<boolean>('voiceMode', true);
          this.cardMode = false;
        }
        this.speakLocal(ok ? '小窗已打开' : '小窗打开失败');
      }).catch(() => {
        this.speakLocal('小窗打开失败');
      });
      return true;
    }
    if (/^(关闭|收起|隐藏)(小窗|悬浮窗|悬浮球|窗口)$/.test(t)) {
      piPManager.close().then(() => {
        // 关小窗同时退出语音模式/卡片模式
        const s = settingsStore.get();
        s.voiceMode = false;
        settingsStore.save(s).catch(() => {});
        AppStorage.setOrCreate<boolean>('voiceMode', false);
        this.cardMode = false;
        this.clearContinuousTimer();
        this.clearSilenceWatch();
        if (this.asr) {
          this.asr.abort();
        }
        this.stopBargeListening();
        if (this.stream) {
          this.stream.cancel();
          this.stream = null;
        }
        this.speakLocal('小窗已关闭');
      }).catch(() => {
        this.speakLocal('小窗关闭失败');
      });
      return true;
    }
    // 退出指令允许前面带寒暄/口头语，例如“啊非常好先退下吧”“啊退下吧”
    const exitTail: RegExp = /(待命|退下|退出|退出语音模式|结束对话|结束语音|关闭语音|关闭语音模式|下去吧|你退下|先这样|休息吧)$/;
    const isExit: boolean = /^(待命|退出|退出语音模式|结束对话|结束语音|关闭语音|关闭语音模式|退下|退下吧|下去吧|你退下|走吧|先这样|休息吧|结束)$/.test(t) ||
      (t.length <= 16 && exitTail.test(t));
    if (isExit) {
      const wasCard: boolean = this.cardMode;
      // 卡片模式说“待命/退下” = 结束这轮卡片对话，回待机，不再自动续听
      this.cardMode = false;
      this.clearContinuousTimer();
      this.clearSilenceWatch();
      // 把还在跑的 ASR 会话中止掉，否则它的空 final（“。”）会再触发一次发送
      if (this.asr) {
        this.asr.abort();
      }
      this.stopBargeListening();
      const s = settingsStore.get();
      s.voiceMode = false;
      settingsStore.save(s).catch(() => {});
      AppStorage.setOrCreate<boolean>('voiceMode', false);
      this.speakLocal(wasCard ? '待命' : '已退出语音模式');
      return true;
    }
    const isNewSession: boolean =
      /^(请|帮我|帮忙)?(新建|新开|开一个|开个|创建)(一个|个)?(新的?)?(会话|话题|对话)$/.test(t) ||
      /^(新)?(会话|话题|对话)$/.test(t);
    if (isNewSession) {
      const hub = this.activeHub;
      if (!hub || (!hub.token && !isLocalHub(hub))) {
        this.speakLocal('还没配置 Hub');
        return true;
      }
      try {
        const wakeId: string = await this.wakeAgentIdFor(hub);
        const realHub: HubConfig = this.activeHub || hub;
        const agentId: string = wakeId.length > 0 ? wakeId : realHub.agentId;
        const conv = await hubClient.createConversation(realHub, `新会话-${this.hhmm()}`, agentId);
        this.convId = conv.id;
        await settingsStore.setConversationId(this.convKey(realHub, agentId), conv.id);
        AppStorage.setOrCreate<string>('convTitle', conv.title || '');
        // 通知聊天页跟着切到新话题（否则语音说新建了，UI 还停在旧话题）
        AppStorage.setOrCreate<string>('voiceConvId', conv.id);
        AppStorage.setOrCreate<number>('voiceConvSeq', Date.now());
        if (conv.agentName && conv.agentName.length > 0) {
          AppStorage.setOrCreate<string>('agentLabel', this.fullLabel(realHub, conv.agentName));
        }
        this.speakLocal('好，已新建会话');
      } catch (e) {
        this.speakLocal(`新建会话失败：${(e as Error).message}`);
      }
      return true;
    }
    if (/压缩(上下文|一下|压缩)?/.test(t) && t.indexOf('压缩') === 0) {
      const hub = this.activeHub;
      if (!hub || !this.convId) {
        this.speakLocal('还没有会话可以压缩');
        return true;
      }
      try {
        await hubClient.compact(hub, this.convId);
        this.speakLocal('已压缩上下文');
      } catch (e) {
        this.speakLocal('压缩失败');
      }
      return true;
    }
    // 重命名：「重命名话题为明天出行」「把话题重命名为周报」「改名叫周报」
    const renameAt: number = t.indexOf('重命名') >= 0 ? t.indexOf('重命名') : t.indexOf('改名');
    if (renameAt >= 0) {
      const hub = this.activeHub;
      if (!hub || !this.convId) {
        this.speakLocal('还没有会话可以改名');
        return true;
      }
      let name = t.slice(renameAt + (t.indexOf('重命名') >= 0 ? 3 : 2));
      // 支持「把/这个/当前/该/话题/会话/对话/为/叫/成」等口语前后缀
      for (let i = 0; i < 6; i++) {
        const before = name;
        name = name.replace(/^(把|这个|当前|该|话题|会话|对话|为|叫|成)/, '');
        if (name === before) {
          break;
        }
      }
      if (name.length === 0) {
        this.speakLocal('要改成什么名字');
        return true;
      }
      // 和手动改名一致：没有 WB/MB/MBP 前缀就补 MBP ·
      let title = name.slice(0, 60);
      if (!/^(WB|MB|MBP)\s*·\s*/.test(title)) {
        title = `MBP · ${title}`;
      }
      try {
        await hubClient.patchConversation(hub, this.convId, { title: title });
        AppStorage.setOrCreate<string>('convTitle', title);
        this.speakLocal(`已改名为${title}`);
      } catch (e) {
        this.speakLocal('改名失败');
      }
      return true;
    }
    // 本地快速通道：打开已知手机 App 不依赖 agent 是否按协议输出
    if (t.indexOf('打开') === 0) {
      const rawTarget: string = t.slice(2).replace(/app$/i, '').trim();
      if (rawTarget.length > 0 && isKnownApp(rawTarget) && this.ctx) {
        const ctx = this.ctx as common.UIAbilityContext;
        executePhoneCommand(ctx, { action: 'open_app', target: rawTarget }).then((r) => {
          this.log('phone.local', `${rawTarget} ok=${r.ok} ${r.message}`);
        }).catch(() => {});
        this.speakLocal('好的');
        return true;
      }
    }
    // 切换 Agent：「切换到M1.Jarvis」「打开covis」
    if (t.indexOf('切换') === 0 || t.indexOf('打开') === 0 || t.indexOf('换成') === 0) {
      const hub = this.activeHub;
      if (!hub || (!hub.token && !isLocalHub(hub))) {
        return false;
      }
      let want: string = t.replace(/^(切换到|切换|打开|换成)/, '').toLowerCase();
      // ASR 常把英文 Agent 名 dev 听成 dad / 戴夫
      want = want.replace(/^(dad|戴夫|德夫|代夫)$/, 'dev');
      if (want.length === 0) {
        return false;
      }
      try {
        // 只在本机自己添加过的 Agent 里找，不拉 Hub 全量清单
        const st0: AppSettings = settingsStore.get();
        const saved: SavedAgent[] = savedAgentsForHub(st0, hub.id);
        let hit: SavedAgent | null = null;
        for (const a of saved) {
          const nm: string = (a.name || '').toLowerCase();
          const id: string = (a.agentId || '').toLowerCase();
          if (nm === want || id === want || (nm.length > 0 && nm.indexOf(want) >= 0)) {
            hit = a;
            break;
          }
        }
        if (!hit) {
          // “打开高德/打开微信”不是切 Agent，交给 agent 走手机动作
          if (t.indexOf('打开') === 0) {
            return false;
          }
          this.speakLocal('没找到这个 Agent');
          return true;
        }
        const st: AppSettings = settingsStore.get();
        // 统一存 hubId|agentId，和设置页唤醒的格式一致
        st.wakeAgentId = `${hub.id}|${hit.agentId}`;
        const h: HubConfig | null = activeHub(st);
        if (h) {
          h.agentId = hit.agentId;
        }
        await settingsStore.save(st);
        this.activeHub = activeHub(st);
        this.convId = '';
        const label: string = this.fullLabel(hub, hit.name || hit.agentId);
        AppStorage.setOrCreate<string>('agentLabel', label);
        AppStorage.setOrCreate<string>('wakeLabel', label);
        // 通知聊天页跟着切 Agent，否则回 App 还显示旧 Agent
        AppStorage.setOrCreate<string>('voiceAgentId', hit.agentId);
        AppStorage.setOrCreate<number>('voiceAgentSeq', Date.now());
        this.speakLocal(`已切换到${label}`);
        return true;
      } catch (e) {
        this.speakLocal('切换失败');
        return true;
      }
    }
    return false;
  }

  // 调试：直接本地播一句（走正常 TTS 路径，background=true）
  debugSpeak(text: string): void {
    this.speakLocal(text);
  }

  // 本地回一句（走同一套 TTS）
  private clearTextClear(): void {
    if (this.textClearTimer >= 0) {
      clearTimeout(this.textClearTimer);
      this.textClearTimer = -1;
    }
  }

  // 文字模式的本地提示：只显示 8 秒，不覆盖随后的 Agent 回复
  private scheduleTextClear(text: string): void {
    this.clearTextClear();
    this.textClearTimer = setTimeout(() => {
      this.textClearTimer = -1;
      if (this.textMode && AppStorage.get<string>('voiceReply') === text) {
        AppStorage.setOrCreate<string>('voiceReply', '');
        piPManager.update();
      }
    }, 8000);
  }

  // 小窗切 Agent / 只有一个 Agent 等本地提示：文字模式只显示，全双工照常播报
  announce(text: string): void {
    this.speakLocal(text);
  }

  private speakLocal(text: string): void {
    this.replyText = text;
    AppStorage.setOrCreate<string>('voiceReply', text);
    this.answerDoneAt = 0;
    this.streamDone = true;
    if (this.textMode && !this.watchActive) {
      // 文字模式：不播报，只显示；本地提示 8 秒后清掉
      this.setState(STATE_IDLE);
      this.scheduleTextClear(text);
      return;
    }
    if (this.watchActive && this.watchSink) {
      this.watchSink.onReply(this.watchClip(text), true);
    }
    this.setState(STATE_SPEAKING);
    if (this.tts) {
      this.tts.enqueue(this.ttsClean(text), true);
    }
    this.armCardIdle();
  }

  // 引擎在一次停顿后给出的 final。系统识别是短句模式，说话中间稍微停顿就会
  // 先 final 并结束这一轮；如果直接当用户说完发出去，就会「停顿稍长被截断」。
  // 连续语音里改成累计：把片段攒起来、立刻重开麦克风继续听，由静音计时决定何时提交。
  private onSegmentFinal(text: string): void {
    if (this.finishing) {
      return;
    }
    const t: string = (text || '').trim();
    const meaningful: string = t.replace(/[。！？，、,.!?：:；;\s]/g, '');
    if (meaningful.length > 0) {
      this.uttText = this.uttText.length > 0 ? `${this.uttText}${t}` : t;
      this.heardAnything = true;
      this.lastVoiceAt = Date.now();
      this.clearContinuousTimer();
      AppStorage.setOrCreate<string>('voicePartial', '');
      AppStorage.setOrCreate<string>('voiceUser', this.uttText);
      this.pushCard();
    }
    const continuous: boolean = this.isContinuous();
    if (!continuous) {
      // 单轮模式保持原来的行为：引擎 final 即提交
      if (meaningful.length > 0) {
        this.onFinal(this.uttText).catch(() => {});
      } else {
        this.setState(STATE_IDLE);
      }
      return;
    }
    // 连续模式：这一小段已累计，直接重开一轮采集继续听。
    // 不依赖引擎是否发 onComplete——只按 running 判断会漏掉「引擎给了 final
    // 但没关会话」的情况，表现为后面说话完全没反应。
    this.scheduleRestart();
  }

  private looseText(s: string): string {
    return (s || '').replace(/[\s，。！？、,.!?：:；;\-（）()“”"']/g, '').toLowerCase();
  }

  // 从云端累计 partial（TTS 回声 + 用户新说的话）里切掉回声前缀，只保留用户说的话。
  // 做法：把识别文本与 TTS 实际播过的文本做前缀对齐，回声部分每加一个字编辑距离基本不涨，
  // 用户新说的话开始后每个字都涨 1；从后往前找到抬高编辑距离的后缀起点即为用户话的开头。
  // 这样不管用户只说 1 个字还是 20 个字，都不会截断，也不会把前面的 TTS 带进来。
  private stripEchoPrefix(raw: string): string {
    const trimmed: string = (raw || '').trim();
    if (trimmed.length === 0) {
      return '';
    }
    const spoken: string = this.looseText(this.tts ? this.tts.recentText() : '');
    if (spoken.length === 0) {
      return trimmed;
    }
    const chars: string[] = [];
    const pos: number[] = [];
    for (let i = 0; i < trimmed.length; i++) {
      const ch: string = trimmed.charAt(i);
      if (this.looseText(ch).length > 0) {
        chars.push(ch.toLowerCase());
        pos.push(i);
      }
    }
    const n: number = chars.length;
    const m: number = Math.min(spoken.length, 600);
    if (n < 2 || m < 2) {
      return trimmed;
    }
    let prev: number[] = [];
    for (let j = 0; j <= m; j++) {
      prev.push(j);
    }
    const costs: number[] = [0];
    for (let i = 1; i <= n; i++) {
      const cur: number[] = [i];
      let best: number = i;
      for (let j = 1; j <= m; j++) {
        const cost: number = chars[i - 1] === spoken.charAt(j - 1) ? 0 : 1;
        const v: number = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost);
        cur.push(v);
        if (v < best) {
          best = v;
        }
      }
      prev = cur;
      costs.push(best);
    }
    // 从尾部找连续「每字都让编辑距离 +1」的后缀：那就是用户新说的话
    let boundary: number = n;
    while (boundary > 0 && costs[boundary] - costs[boundary - 1] >= 1) {
      boundary--;
    }
    if (boundary <= 0 || boundary >= n) {
      return trimmed;
    }
    // 至少有一个回声字符才算有前缀可切；避免用户短句恰好和回声对齐时把整句误切
    const rest: string = trimmed.slice(pos[boundary]).trim();
    return rest.length > 0 ? rest : trimmed;
  }

  // 当前这句话的完整文字 = 已确认片段 + 正在识别的中间结果
  private currentUtterance(): string {
    const partial: string = (AppStorage.get<string>('voicePartial') ?? '').trim();
    const acc: string = this.uttText.trim();
    if (acc.length === 0) {
      return partial;
    }
    if (partial.length === 0) {
      return acc;
    }
    // 打断时预置的文本可能和主识别刚收到的开头重叠，去掉重叠部分避免重复
    const maxOverlap: number = Math.min(acc.length, partial.length);
    for (let n = maxOverlap; n >= 2; n--) {
      if (acc.endsWith(partial.slice(0, n))) {
        return `${acc}${partial.slice(n)}`;
      }
    }
    return `${acc}${partial}`;
  }

  // final 后统一重开一轮采集：不管引擎会话是否已经关，都换一个新会话，
  // 避免「引擎给了 final 但没回 onComplete、此后不再出字」的静默死亡。
  private scheduleRestart(): void {
    setTimeout(() => {
      if (this.finishing || this.restarting) {
        return;
      }
      if (this.state() !== STATE_LISTENING) {
        return;
      }
      if (this.isContinuous()) {
        this.restartSession('final');
      }
      this.restartSession('final');
    }, 200);
  }

  // 统一的重开入口：短时间频繁重开说明引擎/采集卡住了，顺手把识别引擎重建一次；
  // 连续重启压不住时退避 1.5 秒，避免空转
  private restartSession(reason: string): void {
    if (this.restarting || !this.asr) {
      return;
    }
    const now: number = Date.now();
    this.restartBurst = (now - this.lastRestartAt < 5000) ? this.restartBurst + 1 : 0;
    this.lastRestartAt = now;
    const recycle: boolean = reason === 'engine' || (this.restartBurst > 0 && this.restartBurst % 3 === 0);
    const delay: number = this.restartBurst >= 6 ? 1500 : 0;
    this.log('asr.restart', `${reason} burst=${this.restartBurst} recycle=${recycle} delay=${delay}`);
    if (recycle) {
      this.asr.recycleEngine();
    }
    this.restarting = true;
    const go = (): void => {
      const st: string = this.state();
      if (this.finishing || st === STATE_THINKING || st === STATE_SPEAKING) {
        // 延迟重开的定时器不能把已进入思考/播报的状态重新拉回 listening，也不能打断回复流
        this.log('asr.restart.skip', `reason=${reason} state=${st}`);
        this.restarting = false;
        return;
      }
      this.startListening(this.cardMode, true).then(() => {
        this.restarting = false;
      }).catch((e: Error) => {
        this.restarting = false;
        this.log('asr.restart.error', e.message);
      });
    };
    if (delay > 0) {
      setTimeout(go, delay);
    } else {
      go();
    }
  }

  private async onFinal(text: string): Promise<void> {
    this.clearContinuousTimer();
    this.finishing = false;
    this.bargeSeeded = false;
    this.uttText = '';
    this.heardAnything = false;
    const finalText = (text || '').trim();
    // 只有标点/空白的 final（ASR 收尾常见）不要当成用户消息发给 agent
    const meaningful: string = finalText.replace(/[。！？，、,.!?：:；;\s]/g, '');
    if (!finalText || meaningful.length === 0) {
      // 连续模式：引擎空收尾后继续听；单轮模式回待机
      if (this.isContinuous()) {
        this.startListening(this.cardMode, true).catch((e: Error) => {
          this.log('asr.empty.restart.error', e.message);
        });
      } else {
        this.setState(STATE_IDLE);
      }
      return;
    }
    this.userText = finalText;
    AppStorage.setOrCreate<string>('voiceUser', finalText);
    AppStorage.setOrCreate<string>('voicePartial', '');
    if (this.asr) {
      this.asr.stop();
    }
    const handled = await this.handleVoiceCommand(finalText);
    if (handled) {
      if (this.textMode) {
        this.resident = false;
        this.setState(STATE_IDLE);
      }
      return;
    }
    // 先把「我这句话」推到消息列表，再进入思考中：
    // 用户的体感是「说完立刻看到自己的话」，而不是等 Agent 开口才出现
    AppStorage.setOrCreate<string>('voiceSentText', finalText);
    AppStorage.setOrCreate<number>('voiceSentSeq', Date.now());
    this.setState(STATE_THINKING);
    this.ensureBg('audioPlayback');
    await this.send(finalText);
    // 思考阶段也保持 ASR，用户可以直接插话取消
    this.startBargeListening();
  }

  // 系统识别引擎静音自停（约 10 秒没说话就 complete），而且没识别出任何文字。
  // 连续模式下立刻重开一轮；否则界面还写着「正在听」，实际上麦克风已不再进引擎。
  private onAsrClosed(): void {
    if (this.state() !== STATE_LISTENING || this.finishing) {
      return;
    }
    const continuous: boolean = this.isContinuous();
    if (!continuous) {
      this.log('asr.closed', 'non-continuous -> idle');
      this.setState(STATE_IDLE);
      return;
    }
    this.log('asr.closed', 'restart listening');
    this.restartSession('closed');
  }

  // 语音只是给聊天会话加了一层 ASR/TTS：永远用「Hub + Agent」对应的聊天话题，
  // 和聊天页共用同一个绑定。App 停在哪条话题，语音就接着聊那条。
  private convKey(hub: HubConfig, agentId: string): string {
    return `${hub.id}|${hub.baseUrl}|${agentId}`;
  }

  // 设置页试听：按选中的音色重建引擎再播一句
  previewTts(text: string, person: number): void {
    if (!this.tts) {
      return;
    }
    this.tts.previewWithVoice(text, person);
  }

  // 选音色前确保模型已下载（21 男声 / 8 英文需要联网下载一次）
  async prepareVoice(person: number): Promise<string> {
    if (!this.tts) {
      return '语音引擎未就绪';
    }
    return this.tts.prepareVoice(person);
  }

  // 卡片/语音唤醒默认走哪个 Agent：设置里 pin 的默认值优先，没设就用 Hub 的 agentId
  private hhmm(): string {
    const d = new Date();
    const p2 = (n: number): string => n < 10 ? `0${n}` : `${n}`;
    return `${p2(d.getHours())}${p2(d.getMinutes())}`;
  }

  private wakeAgentId(): string {
    return settingsStore.get().wakeAgentId || '';
  }

  // 唤醒 Agent 解析：唤醒是谁就永远走谁。
  // 新格式 hubId|agentId：Hub 不一致就把当前 Hub 切过去；旧裸 id 要在各 Hub 里找一次。
  private async wakeAgentIdFor(hub: HubConfig): Promise<string> {
    const raw: string = this.wakeAgentId();
    if (raw.length === 0) {
      return '';
    }
    const bar: number = raw.indexOf('|');
    if (bar > 0) {
      const hubId: string = raw.slice(0, bar);
      const agentId: string = raw.slice(bar + 1);
      const s: AppSettings = settingsStore.get();
      let changed: boolean = false;
      // 把目标 Hub 的默认 Agent 也对齐到唤醒 Agent，聊天页和语音才会落在同一个话题
      for (const h of s.hubs) {
        if (h.id === hubId && h.agentId !== agentId) {
          h.agentId = agentId;
          changed = true;
        }
      }
      if (hubId !== hub.id) {
        s.activeHubId = hubId;
        changed = true;
      }
      if (changed) {
        await settingsStore.save(s);
        this.refreshHub();
      }
      return agentId;
    }
    // 旧格式：只在手机自己添加过的 Agent 里找，当前 Hub 优先
    const s: AppSettings = settingsStore.get();
    const order: HubConfig[] = [];
    for (const h of s.hubs) {
      if (h.id === s.activeHubId) {
        order.push(h);
      }
    }
    for (const h of s.hubs) {
      if (h.id !== s.activeHubId) {
        order.push(h);
      }
    }
    for (const h of order) {
      const saved: SavedAgent | null = findSavedAgent(s, h.id, raw);
      if (!saved) {
        continue;
      }
      let changed: boolean = false;
      if (h.id !== s.activeHubId) {
        s.activeHubId = h.id;
        changed = true;
      }
      if (h.agentId !== raw) {
        h.agentId = raw;
        changed = true;
      }
      if (changed) {
        await settingsStore.save(s);
        this.refreshHub();
      }
      return raw;
    }
    return '';
  }

  private async ensureConversation(hub: HubConfig): Promise<string> {
    // 唤醒 Agent 可能在别的 Hub：先解析，解析完以最新的当前 Hub 为准
    let realHub: HubConfig = this.activeHub || hub;
    let agentId: string;
    if (this.followChat) {
      // 聊天页里开的连续语音：跟着当前选中的 Agent，不能用默认唤醒 Agent
      agentId = this.boundAgentId.length > 0 ? this.boundAgentId : realHub.agentId;
    } else {
      const wakeId: string = await this.wakeAgentIdFor(hub);
      // wakeAgentIdFor 可能把 activeHub 切走，取最新的
      realHub = this.activeHub || hub;
      agentId = wakeId.length > 0 ? wakeId : realHub.agentId;
    }
    const key: string = this.convKey(realHub, agentId);
    let id = await settingsStore.getConversationId(key);
    if (id) {
      try {
        const existing: HubConversation | null = await hubClient.getConversationStrict(realHub, id);
        if (existing) {
          AppStorage.setOrCreate<string>('convTitle', existing.title || '');
          if (existing.agentName && existing.agentName.length > 0) {
            AppStorage.setOrCreate<string>('agentLabel', this.fullLabel(realHub, existing.agentName));
          }
          return id;
        }
        // 本地 Agent 重启/会话被删后旧 id 会 404，重建一条
        this.log('conv.stale', id);
        id = '';
      } catch (e) {
        // 网络异常：沿用旧 id，让 send 报连接错误
        return id;
      }
    }
    const conv: HubConversation = await hubClient.createConversation(realHub, `语音-${this.hhmm()}`, agentId);
    id = conv.id;
    await settingsStore.setConversationId(key, id);
    // 语音建的会话也要套用设置里的权限/审批/显示档位
    try {
      const st = settingsStore.get();
      await hubClient.patchConversation(realHub, id, {
        permission: st.permission,
        approvalMode: st.approvalMode,
        displayMode: st.displayMode
      });
    } catch (e) {
      // 网关不支持就按默认档位跑
    }
    AppStorage.setOrCreate<string>('convTitle', conv.title || '');
    if (conv.agentName && conv.agentName.length > 0) {
      AppStorage.setOrCreate<string>('agentLabel', this.fullLabel(realHub, conv.agentName));
    }
    return id;
  }

  private async send(text: string): Promise<void> {
    // 聊天页里开的语音：用页面绑定的 Hub/Agent，不要被全局设置里的唤醒 Agent 覆盖
    if (!this.followChat) {
      this.refreshHub();
    }
    const hub = this.activeHub;
    if (!hub || (!hub.token && !isLocalHub(hub))) {
      this.fail('还没有配置 Hub 或 Token');
      return;
    }
    let id = '';
    try {
      id = await this.ensureConversation(hub);
    } catch (e) {
      this.fail(`连接 Hub 失败：${(e as Error).message}`);
      return;
    }
    // 唤醒 Agent 可能已经把 Hub 切走，这里用最新的
    const sendHub: HubConfig | null = this.activeHub;
    if (!sendHub || (!sendHub.token && !isLocalHub(sendHub))) {
      this.fail('还没有配置 Hub 或 Token');
      return;
    }
    this.convId = id;
    this.log('send.hub', `${sendHub.name} ${sendHub.baseUrl} conv=${id} agent=${sendHub.agentId}`);
    // 语音走的是聊天运行时：如果这条话题此刻还挂着终端（TUI），先切回聊天，
    // 否则同一个原生会话会被两个 worker 同时占用；回复结束后再把终端还回去
    this.restoreTerminal = false;
    this.restoreHub = sendHub;
    this.restoreConv = id;
    try {
      const wakeRaw: string = this.wakeAgentId();
      let aid: string = sendHub.agentId;
      if (wakeRaw.length > 0) {
        const bar: number = wakeRaw.indexOf('|');
        aid = bar > 0 ? wakeRaw.slice(bar + 1) : wakeRaw;
      }
      const mode: string = await settingsStore.getMode(`${sendHub.id}|${sendHub.baseUrl}|${aid}`);
      this.restoreTerminal = mode === 'terminal';
      await hubClient.switchRuntime(sendHub, this.convId, 'structured');
    } catch (e) {
      // 切不过去也继续发，错误由 send 自身暴露
    }
    this.replyText = '';
    this.sentenceBuffer = '';
    AppStorage.setOrCreate<string>('voiceReply', '');
    this.stream = hubClient.streamSend(sendHub, this.convId, text, {
      onDelta: (delta: string) => this.onDelta(delta),
      onTool: (name: string, detail: string) => {
        this.armSendTimer();
        this.log('tool', `${name} ${detail.slice(0, 120)}`);
        AppStorage.setOrCreate<string>('voiceTool', name);
      },
      onDone: () => {
        this.clearSendTimer();
        this.onStreamDone();
      },
      onError: (message: string) => {
        this.clearSendTimer();
        this.fail(message);
      }
    });
    this.armSendTimer();
  }

  // 发送后长时间没有任何响应（或流式停顿）：取消本次流并给出可见错误，
  // 连续语音里由 fail() 自动重建识别会话，不会一直停在「思考中」。
  private clearSendTimer(): void {
    if (this.sendTimer >= 0) {
      clearTimeout(this.sendTimer);
      this.sendTimer = -1;
    }
  }

  private armSendTimer(): void {
    this.clearSendTimer();
    this.sendTimer = setTimeout(() => {
      this.sendTimer = -1;
      if (this.state() !== STATE_THINKING) {
        return;
      }
      this.log('send.timeout', 'no response in 30s');
      if (this.stream) {
        try {
          this.stream.cancel();
        } catch (e) {
          // ignore
        }
        this.stream = null;
      }
      this.fail('连接超时，请重试');
    }, 30000);
  }

  private onDelta(delta: string): void {
    this.armSendTimer();
    // 边流边拆 [[phone:...]]：命令块不进正文、不进 TTS，完整后立即执行
    let s: string = this.phoneBuf + delta;
    this.phoneBuf = '';
    while (s.length > 0) {
      const start: number = s.indexOf('[[phone:');
      if (start < 0) {
        // 流式分片可能把 "[[phone:" 切成 "[" + "[phone:..."；先扣住尾部可能的标记前缀
        const hold: number = this.markerSuffixLen(s);
        if (hold > 0) {
          this.phoneBuf = s.slice(s.length - hold);
          s = s.slice(0, s.length - hold);
        }
        this.appendReply(s);
        break;
      }
      if (start > 0) {
        this.appendReply(s.slice(0, start));
      }
      const end: number = s.indexOf(']]', start);
      if (end < 0) {
        this.phoneBuf = s.slice(start);
        break;
      }
      this.execPhoneBlock(s.slice(start, end + 2));
      s = s.slice(end + 2);
    }
  }

  private markerSuffixLen(s: string): number {
    const marker: string = '[[phone:';
    const max: number = Math.min(marker.length - 1, s.length);
    for (let n = max; n >= 1; n--) {
      if (marker.startsWith(s.slice(s.length - n))) {
        return n;
      }
    }
    return 0;
  }

  private appendReply(t: string): void {
    if (t.length === 0) {
      return;
    }
    this.replyText += t;
    this.sentenceBuffer += t;
    AppStorage.setOrCreate<string>('voiceReply', this.replyText);
    this.pushCard();
    this.pushWatchReply(false);
    this.flushSentences(false);
  }

  private execPhoneBlock(block: string): void {
    const cmd = parsePhoneBlock(block);
    if (!cmd || !this.ctx) {
      return;
    }
    const ctx = this.ctx as common.UIAbilityContext;
    executePhoneCommand(ctx, cmd).then((r) => {
      this.log('phone.exec', `${cmd.action} ok=${r.ok} ${r.message}`);
      promptAction.showToast({ message: r.message });
    }).catch((e: Error) => {
      this.log('phone.exec.error', e.message);
    });
  }

  // TTS 只念自然语言，去掉 Markdown/代码块/链接符号，避免念出奇怪符号
  private ttsClean(t: string): string {
    return (t || '')
      .replace(/```[\s\S]*?```/g, '')
      .replace(/\[(.*?)\]\((.*?)\)/g, '$1')
      .replace(/\*\*/g, '')
      .replace(/`/g, '')
      .replace(/^#{1,6}\s*/gm, '')
      .replace(/^\s*[-*+]\s+/gm, '')
      .replace(/\s+/g, ' ')
      .trim();
  }

  private flushSentences(force: boolean): void {
    // 文字模式不播报：回复已经通过 appendReply 显示在 voiceReply（手表会话照常播报）
    if (this.textMode && !this.watchActive) {
      this.sentenceBuffer = '';
      return;
    }
    const punct = '。！？；\n';
    let cut = -1;
    for (let i = 0; i < this.sentenceBuffer.length; i++) {
      if (punct.indexOf(this.sentenceBuffer.charAt(i)) >= 0) {
        cut = i;
        break;
      }
    }
    while (cut >= 0) {
      const sentence = this.sentenceBuffer.slice(0, cut + 1).trim();
      this.sentenceBuffer = this.sentenceBuffer.slice(cut + 1);
      if (sentence.length > 0 && this.tts) {
        const speak: string = this.ttsClean(sentence);
        this.log('pipe.enqueue', speak);
        if (speak.length > 0) {
          this.tts.enqueue(speak, true);
        }
      } else if (sentence.length > 0) {
        this.log('pipe.enqueue.skip', 'tts null');
      }
      cut = -1;
      for (let i = 0; i < this.sentenceBuffer.length; i++) {
        if (punct.indexOf(this.sentenceBuffer.charAt(i)) >= 0) {
          cut = i;
          break;
        }
      }
    }
    if (force) {
      const rest = this.sentenceBuffer.trim();
      this.sentenceBuffer = '';
      if (rest.length > 0 && this.tts) {
        const speak: string = this.ttsClean(rest);
        if (speak.length > 0) {
          this.tts.enqueue(speak, true);
        }
      }
    }
  }

  private clearTtsWatchdog(): void {
    if (this.ttsWatchdog >= 0) {
      clearInterval(this.ttsWatchdog);
      this.ttsWatchdog = -1;
    }
  }

  private startTtsWatchdog(): void {
    this.clearTtsWatchdog();
    this.ttsWatchdog = setInterval(() => {
      if (this.state() !== STATE_SPEAKING) {
        this.clearTtsWatchdog();
        return;
      }
      // TTS 已静音但 idle 回调没来：兜底切回聆听
      if (this.tts && !this.tts.isSpeaking()) {
        this.log('tts.idle.watchdog', 'recover');
        this.onTtsIdle();
      }
    }, 1500);
  }

  private onTtsIdle(): void {
    this.clearTtsWatchdog();
    if (this.suppressTtsIdle) {
      this.log('tts.idle.suppressed', 'barge');
      return;
    }
    const st: string = this.state();
    if (st !== STATE_SPEAKING) {
      // 连续语音里状态可能已经被别的分支落回 idle（例如空回复）：
      // 播报结束后补一次开麦，不能让连续对话停在待机
      if (this.isContinuous() && st === STATE_IDLE) {
        this.log('tts.idle', 'idle -> resume listening');
        this.startListening(this.cardMode, true).catch((e: Error) => {
          this.log('continuous.listen.error', e.message);
        });
      }
      return;
    }
    this.stopBargeListening();
    if (!this.isContinuous()) {
      this.setState(STATE_IDLE);
      return;
    }
    // 连续对话：播完立刻恢复听；卡片模式 60 秒没开口才待命
    this.startListening(this.cardMode, true).catch((e: Error) => {
      this.log('continuous.listen.error', e.message);
    });
  }

  private startBargeListening(): void {
    if (this.bargeActive || !this.asr) {
      return;
    }
    // 文字模式不播报、不自动续听：不能起 barge，否则识别到残留/环境音会切回 listening 并取消回复流
    if (this.textMode) {
      return;
    }
    // 只有思考/播报阶段才需要 barge；聆听阶段起 barge 会顶掉主识别，
    // 表现为「正在听但后面说话没反应」
    const st0: string = this.state();
    if (st0 !== STATE_SPEAKING && st0 !== STATE_THINKING) {
      return;
    }
    this.bargeActive = true;
    this.bargeTriggered = false;
    this.bargeStopWord = false;
    this.bargeLastPartial = '';
    this.asr.start(
      (text: string) => {
        this.onBargePartial(text);
      },
      (text: string) => {
        this.onBargeFinal(text);
      },
      () => {
        // 引擎静音自停：只要还在播报/思考，就重开一轮，保证随时能插话
        if (!this.bargeActive) {
          return;
        }
        const st = this.state();
        if (st === STATE_SPEAKING || st === STATE_THINKING) {
          this.bargeActive = false;
          this.startBargeListening();
        }
      }
    ).catch((e: Error) => {
      this.bargeActive = false;
      this.log('barge.start.error', e.message);
    });
  }

  private stopBargeListening(): void {
    if (!this.bargeActive) {
      return;
    }
    this.bargeActive = false;
    if (this.asr) {
      this.asr.stop().catch(() => {});
    }
  }

  private normText(x: string): string {
    // 数字统一成 #：ASR 会把“12月”写成“十二”、把“2026”写成“二零二六”，
    // 字形差异很大，但语义位置相同，比对时不该算不同
    return (x || '')
      .replace(/[\s，。！？、,.!?：:；;\-（）()“”"']/g, '')
      .replace(/\d+/g, '#')
      .replace(/[零一二三四五六七八九十百千万亿两]+/g, '#')
      .toLowerCase();
  }

  // 判断识别文本是不是 TTS 自己的回声。
  // 不能只看「前缀完全相等」：ASR 会把“12月”听成“十”、漏字、同音，导致误判为用户插话。
  private isTtsEcho(raw: string): boolean {
    const said: string = this.normText(raw);
    const reply: string = this.normText(this.replyText);
    if (said.length === 0) {
      return true;
    }
    if (reply.length === 0) {
      return false;
    }
    if (reply.startsWith(said)) {
      return true;
    }
    if (said.length < 2) {
      return true;
    }
    // 长句只比对前 24 个字，控制开销；回声只要开头吻合就够判断
    const probe: string = said.length > 24 ? said.slice(0, 24) : said;
    let best: number = this.bestWindowSim(probe, reply, 0);
    // 不能只比整段回复的开头：TTS 播到第 2、3 句时，麦克风收到的回声
    // 是从当前句开头开始的，在整段回复里属于中段。
    // 用前两个字在回复里找候选位置，再逐窗口模糊比对。
    const key: string = probe.slice(0, Math.min(2, probe.length));
    let from: number = reply.indexOf(key);
    let tries: number = 0;
    while (from >= 0 && tries < 8) {
      const sim: number = this.bestWindowSim(probe, reply, from);
      if (sim > best) {
        best = sim;
      }
      if (best >= 0.65) {
        break;
      }
      from = reply.indexOf(key, from + 1);
      tries++;
    }
    return best >= 0.65;
  }

  // 更准的回声判断：优先只比对「TTS 正在播的这一句」。
  // partial 往往只有几个字，拿整段回复比很难比对；正在播的句子是确定的，
  // 短句也能通过滑动窗口的模糊匹配认出来。
  private isTtsEchoNow(raw: string): boolean {
    const said: string = this.normText(raw);
    if (said.length === 0) {
      return true;
    }
    const cur: string = this.normText(this.tts ? this.tts.currentText() : '');
    if (cur.length > 0 && said.length <= cur.length + 6) {
      let best: number = 0;
      const maxStart: number = Math.min(cur.length - 1, 40);
      for (let s = 0; s <= maxStart; s++) {
        const sim: number = this.bestWindowSim(said, cur, s);
        if (sim > best) {
          best = sim;
        }
        if (best >= 0.9) {
          break;
        }
      }
      // 短句容忍度更严，长句放宽一点：既挡回声，也别误伤真正的短插话
      const th: number = said.length <= 3 ? 0.72 : (said.length <= 6 ? 0.6 : 0.65);
      if (best >= th) {
        this.log('asr.echo.cur', `${best.toFixed(2)} ${said}`);
        return true;
      }
    }
    return this.isTtsEcho(raw);
  }

  private bestWindowSim(said: string, reply: string, start: number): number {
    let best: number = 0;
    for (let extra = -1; extra <= 2; extra++) {
      const len: number = said.length + extra;
      if (len < 1) {
        continue;
      }
      const window: string = reply.slice(start, Math.min(reply.length, start + len));
      if (window.length === 0) {
        continue;
      }
      const d: number = this.editDistance(said, window);
      const sim: number = 1 - d / Math.max(said.length, window.length);
      if (sim > best) {
        best = sim;
      }
    }
    return best;
  }

  private editDistance(a: string, b: string): number {
    let prev: number[] = [];
    for (let j = 0; j <= b.length; j++) {
      prev.push(j);
    }
    for (let i = 1; i <= a.length; i++) {
      const cur: number[] = [i];
      for (let j = 1; j <= b.length; j++) {
        const cost: number = a.charAt(i - 1) === b.charAt(j - 1) ? 0 : 1;
        cur.push(Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost));
      }
      prev = cur;
    }
    return prev[b.length];
  }

  private stopTtsForBarge(): void {
    if (!this.tts) {
      return;
    }
    this.suppressTtsIdle = true;
    try {
      // 打断时直接销毁 TTS 引擎（stop + shutdown），确保旧播报立即断掉，
      // 不等当前句子自然播完；下一条新答案入队时会懒加载重建引擎
      this.tts.abortPlayback();
    } finally {
      this.suppressTtsIdle = false;
    }
  }

  // 叫停后回到聆听：连续模式继续听，单轮模式回待机
  private resumeAfterBarge(): void {
    if (!this.isContinuous()) {
      this.setState(STATE_IDLE);
      return;
    }
    this.startListening(this.cardMode, true).catch((e: Error) => {
      this.log('barge.resume.error', e.message);
    });
  }

  private hasStopWord(text: string): boolean {
    const t: string = (text || '').replace(/[\s，。！？、,.!?：:；;\-]/g, '');
    // 单独一个「停」也算叫停；「停车」这类词不会被单字规则误伤
    return /(停下|停止|别说了|不要说了|别说|不要念|闭嘴|暂停|等一下|等下|等等|先停|停一下|别念了|打住|取消|算了|不用了|不要了|不用说了|先别说|别播了|不要播了|停止播报)/.test(t) ||
      t === '停';
  }

  // “我知道了 / 明白了 / 好的”整句：意思是别说了，停播报即可，不用再回给 agent
  private isAckOnly(text: string): boolean {
    const t: string = (text || '').replace(/[\s，。！？、,.!?：:；;]/g, '');
    return /^(我知道了|知道|知道了|明白了|明白|懂了|了解了|好的|好|行了|可以了)$/.test(t);
  }

  private onBargePartial(text: string): void {
    const st = this.state();
    if (!this.bargeActive || (st !== STATE_SPEAKING && st !== STATE_THINKING) || this.bargeTriggered) {
      return;
    }
    const said: string = (text || '').replace(/[\s，。！？、,.!?：:；;\-]/g, '').toLowerCase();
    if (said.length === 0) {
      return;
    }
    this.bargeLastPartial = said;
    const stopHit: boolean = this.hasStopWord(said) || this.isAckOnly(said);
    if (stopHit) {
      // 叫停词也可能是 TTS 自己念出来的：只看最新尾巴是否仍是回声，
      // 不能用整段（云端流式会累计前面的 TTS 内容，整段必判回声，导致叫停被吞）
      if (this.looksLikeTailEcho(text)) {
        return;
      }
      this.bargeStopWord = true;
      this.bargeTriggered = true;
      this.log('barge.stopword', said);
      this.stopTtsForBarge();
      if (this.stream) {
        this.stream.cancel();
        this.stream = null;
      }
      if (this.activeHub && this.convId) {
        hubClient.stop(this.activeHub, this.convId).catch(() => {});
      }
      // 立刻停掉 barge 会话并回到主识别，不等引擎 final
      this.stopBargeListening();
      this.resumeAfterBarge();
      this.log('barge.trigger', said);
      return;
    }
    // 全双工插话：不再拿整段话和 TTS 比（混合文本会被整段判成回声），
    // 只看最新的几个字。回声的尾巴必然和正在播的句子吻合；用户插话的尾巴不吻合。
    if (said.length < 4 || this.looksLikeTailEcho(text)) {
      if (said.length >= 4) {
        this.log('barge.echo.tail', text.slice(-24));
      }
      return;
    }
    // 播报中声音太小：很可能只是喇叭回声，先不打断（配合 AEC 兜底）
    const lvl: number = this.asr ? this.asr.peakRms() : 0;
    if (this.tts && this.tts.isSpeaking() && lvl < 600) {
      this.log('barge.quiet', `rms=${Math.round(lvl)}`);
      return;
    }
    // 30 秒内最多触发 4 次：反复触发说明识别被回声带偏了，先停下听，
    // 避免「把 TTS 最后几个字当 prompt」无限循环
    const now: number = Date.now();
    if (now - this.bargeWindowAt > 30000) {
      this.bargeWindowAt = now;
      this.bargeTriggers = 0;
    }
    if (this.bargeTriggers >= 4) {
      this.log('barge.ratelimit', `${this.bargeTriggers}`);
      return;
    }
    this.bargeTriggers++;
    this.bargeSeeded = true;
    this.bargeTriggered = true;
    // 保留完整的用户插话文本（不能只留最后几个字，否则无缝打断说的话会被截断）；
    // 如果云端累计文本前面混了上一段 TTS 回声，按句末标点剥掉回声前缀。
    const raw: string = (text || '').trim();
    this.uttText = this.stripEchoPrefix(raw);
    // 这句话已经有内容了：静音计时到点要整体提交，不能当成「还没开口」
    this.heardAnything = true;
    this.lastVoiceAt = Date.now();
    this.userText = this.uttText;
    AppStorage.setOrCreate<string>('voiceUser', this.uttText);
    AppStorage.setOrCreate<string>('voicePartial', '');
    this.pushCard();
    this.stopTtsForBarge();
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
    if (this.activeHub && this.convId) {
      hubClient.stop(this.activeHub, this.convId).catch(() => {});
    }
    // 停掉 barge，换主识别继续收用户这句话；说完由静音计时整体发送
    this.stopBargeListening();
    this.startListening(this.cardMode, true).catch((e: Error) => {
      this.log('barge.resume.error', e.message);
    });
    this.log('barge.trigger', `${said} rms=${Math.round(lvl)}`);
  }

  // 最新几个字是否仍像 TTS 回声：和「正在播的句子」「最近播过的内容」「整段回复」比，
  // 只要其中一处高相似，就认为是回声；都不像才放行。
  // 长度用原始字数判断：normText 会把「二十一」压成一个 #，短句会被误判成长度不够。
  private looksLikeTailEcho(text: string): boolean {
    const loose: string = (text || '').replace(/[\s，。！？、,.!?：:；;\-（）()“”"']/g, '').toLowerCase();
    if (loose.length === 0) {
      return true;
    }
    const tailLoose: string = loose.slice(-5);
    const tail: string = this.normText(tailLoose);
    if (tail.length === 0) {
      return true;
    }
    const cur: string = this.normText(this.tts ? this.tts.currentText() : '');
    const recent: string = this.normText(this.tts ? this.tts.recentText() : '');
    let best: number = 0;
    if (cur.length >= 2) {
      best = Math.max(best, this.bestMatchAnywhere(tail, cur));
    }
    if (recent.length >= 2) {
      // 只和「刚播出的这一小段」比：云端 partial 是累计文本，尾巴对应的永远是最近在播的内容；
      // 不能拿整段 replyText 全量匹配，否则用户新指令很容易碰巧命中回复里某处被误判回声
      const recentTail: string = recent.length > 120 ? recent.slice(-120) : recent;
      best = Math.max(best, this.bestMatchAnywhere(tail, recentTail));
    }
    return best >= 0.5;
  }

  private bestMatchAnywhere(probe: string, target: string): number {
    let best: number = 0;
    // 云端流式 partial 是整个回复的累计文本，尾巴可能落在任意位置；必须扫描完整 target，
    // 不能只看前 60 字，否则长回复后半段会被误判成用户插话
    const maxStart: number = Math.max(0, target.length - 1);
    for (let s = 0; s <= maxStart; s++) {
      const sim: number = this.bestWindowSim(probe, target, s);
      if (sim > best) {
        best = sim;
      }
      if (best >= 0.85) {
        break;
      }
    }
    return best;
  }

  private onBargeFinal(text: string): void {
    if (!this.bargeActive) {
      return;
    }
    this.bargeActive = false;
    const t: string = (text || '').trim();
    if (this.bargeTriggered) {
      const wasStop: boolean = this.bargeStopWord;
      this.bargeTriggered = false;
      this.bargeStopWord = false;
      if (wasStop) {
        this.resumeAfterBarge();
        return;
      }
      if (t.length === 0) {
        this.resumeAfterBarge();
        return;
      }
      if (this.looksLikeTailEcho(t)) {
        this.log('barge.echo.final', t);
        this.resumeAfterBarge();
        return;
      }
      // 用户插话的完整句子：走正常流程（停播报 → 思考 → 发送）
      this.onFinal(t).catch(() => {});
      return;
    }
    if (t.length === 0) {
      this.startBargeListening();
      return;
    }
    // 永远按文本过滤 TTS 回声：AEC 在手机外放/耳机下都不一定干净
    if (this.isTtsEchoNow(t) || this.looksLikeTailEcho(t)) {
      this.log('barge.echo.final', t);
      this.startBargeListening();
      return;
    }
    // 播报中的明确叫停：只停播报和当前回答，不把叫停的话发给 Agent
    if (this.state() === STATE_SPEAKING && (this.hasStopWord(t) || this.isAckOnly(t))) {
      this.stopTtsForBarge();
      if (this.stream) {
        this.stream.cancel();
        this.stream = null;
      }
      if (this.activeHub && this.convId) {
        hubClient.stop(this.activeHub, this.convId).catch(() => {});
      }
      this.log('barge.stop.final', t.slice(0, 60));
      this.resumeAfterBarge();
      return;
    }
    // 用户插话：立刻停播报、取消当前回答，按新指令重新开始
    this.stopTtsForBarge();
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
    }
    if (this.activeHub && this.convId) {
      hubClient.stop(this.activeHub, this.convId).catch(() => {});
    }
    this.onFinal(t).catch(() => {});
  }

  private onStreamDone(): void {
    this.stream = null;
    if (this.phoneBuf.length > 0) {
      const pending: string = this.phoneBuf;
      this.phoneBuf = '';
      if (parsePhoneBlock(pending) !== null) {
        this.execPhoneBlock(pending);
      } else {
        this.appendReply(pending);
      }
    }
    this.log('pipe.done', `reply=${this.replyText.length} buf=${this.sentenceBuffer.length} tts=${this.tts ? 1 : 0}`);
    this.flushSentences(true);
    if (this.textMode && !this.watchActive) {
      // 文字模式：回复已经显示在 voiceReply，不进 speaking、不重启聆听
      this.answerDoneAt = 0;
      this.streamDone = false;
      this.stopBargeListening();
      this.resident = false;
      this.setState(STATE_IDLE);
      this.restoreTerminalMode();
      return;
    }
    if (this.replyText.trim().length === 0) {
      this.answerDoneAt = 0;
      this.streamDone = false;
      if (this.isContinuous()) {
        // 连续语音：空回复（例如只执行了手机动作）也要继续听，
        // 否则状态落回待机、下一句永远收不到
        this.log('pipe.done.empty', 'continuous -> resume listening');
        this.stopBargeListening();
        this.restartSession('empty-reply');
      } else {
        this.setState(STATE_IDLE);
      }
    } else {
      this.streamDone = true;
      this.setState(STATE_SPEAKING);
      this.pushWatchReply(true);
      if (!this.watchActive) {
        this.startBargeListening();
      }
      this.startTtsWatchdog();
    }
    this.restoreTerminalMode();
  }

  // 语音借用完聊天运行时后，把原本在 TUI 的话题还回终端
  private restoreTerminalMode(): void {
    const hub = this.restoreHub;
    const conv = this.restoreConv;
    const want = this.restoreTerminal;
    this.restoreTerminal = false;
    this.restoreHub = null;
    this.restoreConv = '';
    if (want && hub && conv.length > 0) {
      hubClient.switchRuntime(hub, conv, 'terminal').catch(() => {});
    }
  }

  cancel(): void {
    this.clearFallback();
    this.clearSilenceWatch();
    this.answerDoneAt = 0;
    this.streamDone = false;
    this.uttText = '';
    this.finishing = false;
    this.bargeSeeded = false;
    this.heardAnything = false;
    this.clearIdleTimer();
    this.clearContinuousTimer();
    this.stopBargeListening();
    if (this.stream) {
      this.stream.cancel();
      this.stream = null;
      if (this.activeHub && this.convId) {
        hubClient.stop(this.activeHub, this.convId).catch(() => {});
      }
    }
    if (this.asr) {
      // 用 abort 而不是 stop(finish)：否则取消掉的半句话会被 onFinal 当成正式输入发出去
      this.asr.abort();
    }
    if (this.tts) {
      this.tts.stopAll();
    }
    this.restoreTerminalMode();
    if (this.textMode) {
      this.resident = false;
    }
    this.setState(STATE_IDLE);
  }

  private fail(message: string): void {
    this.clearSendTimer();
    if (this.stream) {
      try {
        this.stream.cancel();
      } catch (e) {
        // ignore
      }
      this.stream = null;
    }
    this.clearFallback();
    this.answerDoneAt = 0;
    this.streamDone = false;
    this.clearIdleTimer();
    const lowMsg: string = message.toLowerCase();
    const shown: string = (lowMsg.indexOf('timeout') >= 0 || lowMsg.indexOf('超时') >= 0 || lowMsg.indexOf('connect') >= 0)
      ? '连接失败，请重试' : message;
    this.log('error', message);
    AppStorage.setOrCreate<string>('voiceError', shown);
    if (this.watchActive && this.watchSink) {
      this.watchSink.onError(shown);
    }
    this.setState(STATE_ERROR);
    this.restoreTerminalMode();
    setTimeout(() => {
      if (this.state() === STATE_ERROR) {
        this.setState(STATE_IDLE);
      }
    }, 3000);
    // 连续语音里音频/麦克风出错不能永久停摆：几秒后重建引擎自己再试，
    // 不用用户退出 App 再进来（权限问题除外，反复弹窗更烦）
    if (this.isContinuous() && message.indexOf('权限') < 0) {
      setTimeout(() => {
        if (!this.isContinuous()) {
          return;
        }
        const st: string = this.state();
        if (st !== STATE_IDLE && st !== STATE_ERROR) {
          return;
        }
        if (this.asr) {
          this.asr.recycleEngine();
        }
        this.recoverAttempt = 0;
        this.restartSession('after-fail');
      }, 4000);
    }
  }

  private async ensureMic(): Promise<boolean> {
    if (!this.ctx) {
      return false;
    }
    const at = abilityAccessCtrl.createAtManager();
    const perms: Permissions[] = ['ohos.permission.MICROPHONE'];
    const result = await at.requestPermissionsFromUser(this.ctx, perms);
    return result.authResults.length > 0 && result.authResults[0] === 0;
  }
}

export const voicePipeline: VoicePipeline = new VoicePipeline();
