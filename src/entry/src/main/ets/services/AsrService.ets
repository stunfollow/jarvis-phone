// Core Speech Kit 语音识别封装（M0 验证用）
// 关键点：
// 1. 系统只支持中文、离线模式、16k / 单声道 / 16bit PCM
// 2. 音频要自己采（AudioCapturer）或自己喂（PCM 文件），按 640 / 1280 字节 writeAudio
// 3. 引擎本身随系统提供；模拟器可能没有这个 syscap，必须实测
import { speechRecognizer } from '@kit.CoreSpeechKit';
import { audio } from '@kit.AudioKit';
import promptAction from '@ohos.promptAction';
import { AsrCloudClient } from './AsrCloudClient';
import { AsrCloudProvider } from '../model/AppSettings';
import { voiceprintGate, VoiceprintVerifyResult } from './VoiceprintGate';

export type LogFn = (tag: string, detail: string) => void;

const CHUNK_SIZE: number = 1280; // 官方只接受 640 / 1280
const CHUNK_MS: number = 40;     // 1280 字节约等于 40ms 音频，按实时节奏喂

export class AsrService {
  private engine: speechRecognizer.SpeechRecognitionEngine | null = null;
  private capturer: audio.AudioCapturer | null = null;
  private sessionId: string = '';
  private carry: Uint8Array = new Uint8Array(0);
  private ready: boolean = false;
  private running: boolean = false;
  private lastText: string = '';
  private finalEmitted: boolean = false;
  private sessionDone: boolean = false;
  private keepAlive: boolean = false;
  // 当前采集是否启用了系统 3A/AEC（VOICE_COMMUNICATION 源）
  private aec: boolean = false;
  // phone=只用手机麦克风；bluetooth=蓝牙耳机；auto=AEC 优先（车机通道）
  private micMode: string = 'phone';
  // 语音识别后端：local=系统离线识别；cloud=云端流式。云端失败会自动回退本地。
  private asrEngine: string = 'local';
  private cloudProvider: AsrCloudProvider | null = null;
  private cloud: AsrCloudClient | null = null;
  // 云端音频攒包；豆包 200ms、千问 100ms 各按官方建议
  private cloudBuf: Uint8Array = new Uint8Array(0);
  // 云端连续失败时，冷却期内直接用本地，避免每轮都卡在连接上
  private cloudBrokenUntil: number = 0;
  // 云端会话代际：stop/abort/重建后旧 WebSocket 的迟到回调一律忽略，避免污染新会话
  private cloudGen: number = 0;
  private dataAt: number = Date.now();
  // 本轮识别什么时候开始、写音频失败了几次：
  // 引擎 startListening 后迟迟不 onStart（或 writeAudio 连续失败）说明这一会话已经废了，
  // 长跑几十分钟后系统识别引擎偶尔会进入这种状态，必须让上层重建引擎。
  private startedAt: number = 0;
  private writeFail: number = 0;
  // 引擎累计开了多少个识别会话。系统识别引擎长跑很多轮后偶尔会不再响应，
  // 上层据此在到一个阈值时主动重建，避免「用久了就收不到声音」。
  private sessions: number = 0;
  // 上次收到识别结果的时间：长时间没有任何结果说明会话可能静默失效
  private lastResultAt: number = Date.now();
  // 最近 1.2 秒的采集峰值 RMS：区分「用户真的在说话」和「喇叭回声」
  private rmsPeak: number = 0;
  private rmsPeakAt: number = 0;
  // 最近一次检测到有效声音的时间：车机/蓝牙可能持续送静音帧，
  // 只看「有没有音频帧」发现不了麦克风被让成哑音。
  private loudAt: number = 0;
  // 上次主动结束会话的时间：finish/cancel 是异步的，紧接着 start 新会话容易撞车
  private closedAt: number = 0;
  // 看门狗重建采集的并发保护
  private rebuilding: boolean = false;
  // 声纹门控：保留最近 8 秒 16k/mono/s16le PCM，final 时取出来做主人声纹校验
  private vpBuf: Uint8Array = new Uint8Array(16000 * 2 * 8);
  private vpLen: number = 0;
  private vpSeq: number = 0;
  // 外部 PCM 流（手表音频）：只喂引擎，不碰手机麦克风
  private extRunning: boolean = false;
  private log: LogFn;
  // 采集帧旁路：唤醒词在待机时复用这根常驻麦克风，不另开采集
  private frameTap: ((buffer: ArrayBuffer) => void) | null = null;
  private onPartial: (text: string) => void = (_text: string) => {};
  private onFinal: (text: string) => void = (_text: string) => {};
  // 引擎自己结束了一轮（长时间静音 VAD 收尾、或出错），且没有识别出文字：
  // 上层据此重新开麦，否则界面还显示「正在听」但引擎已经停了，说话没反应
  private onClosed: () => void = () => {};
  // final 被声纹门控丢弃时通知上层清理本轮累计状态，避免静音看门狗拿空文本空转
  private onRejected: () => void = () => {};

  constructor(log: LogFn) {
    this.log = log;
  }

  isRunning(): boolean {
    return this.running;
  }

  setFrameTap(tap: ((buffer: ArrayBuffer) => void) | null): void {
    this.frameTap = tap;
  }

  usesAec(): boolean {
    return this.aec;
  }

  // 距离上一次收到音频帧的毫秒数；车机/USB 抢占麦克风时会一直涨
  lastDataAge(): number {
    return Date.now() - this.dataAt;
  }

  resetDataClock(): void {
    this.dataAt = Date.now();
  }

  // 引擎是否已经 onStart 并可以写音频
  engineReady(): boolean {
    if (this.asrEngine === 'cloud') {
      // 云端建连/等 task-started 期间也算「已就绪」：
      // 否则 VoicePipeline 的 4 秒看门狗会把它当成卡死的本地引擎反复重启。
      return this.cloud !== null;
    }
    return this.ready;
  }

  isCloud(): boolean {
    return this.asrEngine === 'cloud';
  }

  // 本轮 startListening 已经过去多久：一直不 ready 就说明引擎卡住了
  startAgeMs(): number {
    return this.startedAt > 0 ? Date.now() - this.startedAt : 0;
  }

  // 距离上一次识别结果多久：用来发现「会话还在但不出字」
  lastResultAge(): number {
    return Date.now() - this.lastResultAt;
  }

  // 最近 1.2 秒的采集峰值（16bit PCM RMS）
  peakRms(): number {
    return (Date.now() - this.rmsPeakAt > 1200) ? 0 : this.rmsPeak;
  }

  // 距离上一次检测到有效声音多久；有音频帧但一直是静音时会持续增长
  quietAgeMs(): number {
    return this.loudAt > 0 ? Date.now() - this.loudAt : 0;
  }

  private trackRms(buf: Uint8Array): void {
    const n: number = Math.floor(buf.length / 2);
    if (n <= 0) {
      return;
    }
    let sum: number = 0;
    for (let i = 0; i < n; i++) {
      const lo: number = buf[i * 2];
      const hi: number = buf[i * 2 + 1];
      let v: number = (hi << 8) | lo;
      if (v >= 32768) {
        v -= 65536;
      }
      sum += v * v;
    }
    const rms: number = Math.sqrt(sum / n);
    const now: number = Date.now();
    // 300 是 16bit PCM 的经验阈值：正常说话远高于它，静音/哑音远低于它
    if (rms >= 300) {
      this.loudAt = now;
    }
    if (now - this.rmsPeakAt > 1200) {
      this.rmsPeak = rms;
      this.rmsPeakAt = now;
    } else if (rms > this.rmsPeak) {
      this.rmsPeak = rms;
    }
  }

  // 本次引擎已经开了多少个识别会话
  sessionsSinceRecycle(): number {
    if (this.asrEngine === 'cloud') {
      return 0;
    }
    return this.sessions;
  }

  // 重建识别引擎（保留常驻采集）。连续语音跑到后面引擎不响应时，靠这一步恢复，
  // 用户不用退出 App。sessionId 一起清掉，旧会话迟到的回调不会污染新会话。
  recycleEngine(): void {
    if (this.asrEngine === 'cloud') {
      return;
    }
    this.running = false;
    this.ready = false;
    this.startedAt = 0;
    this.sessions = 0;
    this.sessionId = '';
    this.log('asr.engine', 'recycle');
    this.destroy();
  }

  // 看门狗专用：保持常驻标记重建当前采集（不换源、不动引擎会话）
  isRebuildingCapture(): boolean {
    return this.rebuilding;
  }

  async rebuildCaptureKeepAlive(): Promise<void> {
    if (this.rebuilding || !this.keepAlive) {
      return;
    }
    this.rebuilding = true;
    const old: audio.AudioCapturer | null = this.capturer;
    this.capturer = null;
    if (old) {
      try { await old.stop(); } catch (e) {}
      try { await old.release(); } catch (e) {}
    }
    try {
      await this.ensureCapture();
      this.log('asr.mic.rebuild', `mic=${this.micMode} keepAlive=${this.keepAlive}`);
    } catch (e) {
      this.log('asr.mic.rebuild.error', (e as Error).message);
    }
    this.rebuilding = false;
  }

  setMicMode(mode: string): void {
    const m: string = mode === 'phone' || mode === 'bluetooth' || mode === 'smart' ? mode : 'auto';
    if (this.micMode === m) {
      return;
    }
    this.micMode = m;
  }

  // 设置页保存后调用：选择本地或云端供应商。
  // Key 为空时仍按本地跑，避免用户选了云端但没填 Key 直接没声音。
  setAsrConfig(engine: string, provider: AsrCloudProvider | null): void {
    const wantCloud: boolean = engine === 'cloud';
    if (!wantCloud) {
      this.asrEngine = 'local';
      this.cloudProvider = provider;
      return;
    }
    if (!provider || (provider.apiKey || '').length === 0) {
      this.asrEngine = 'local';
      this.cloudProvider = provider;
      this.log('asr.cloud', '未配置 Key，使用本地识别');
      return;
    }
    this.asrEngine = 'cloud';
    this.cloudProvider = provider;
  }

  private useCloud(): boolean {
    return this.asrEngine === 'cloud' && this.cloudProvider !== null &&
      (this.cloudProvider.apiKey || '').length > 0 && Date.now() >= this.cloudBrokenUntil;
  }

  // 创建引擎（只创建一次），并挂好回调
  private async ensureEngine(): Promise<void> {
    if (this.engine) {
      return;
    }
    this.log('asr.engine', 'createEngine …');
    this.engine = await speechRecognizer.createEngine({
      language: 'zh-CN',
      online: 1,
      extraParams: {
        'locate': 'CN',
        // short 模式单会话最多 60 秒，连续语音跑久了会报 1002200003；
        // long 模式官方支持 8 小时，适合常驻聆听
        'recognizerMode': 'long'
      }
    });
    this.engine.setListener({
      onStart: (sessionId: string, eventMessage: string) => {
        if (sessionId && sessionId !== this.sessionId) {
          return;
        }
        this.log('asr.start', `${sessionId} ${eventMessage}`);
        this.ready = true;
      },
      onEvent: (sessionId: string, eventCode: number, eventMessage: string) => {
        this.log('asr.event', `${eventCode} ${eventMessage}`);
      },
      onResult: (sessionId: string, result: speechRecognizer.SpeechRecognitionResult) => {
        // 上一轮的迟到回调别污染新会话
        if (sessionId && sessionId !== this.sessionId) {
          return;
        }
        this.lastResultAt = Date.now();
        this.log('asr.result', `final=${result.isFinal} last=${result.isLast} ${result.result}`);
        if (result.result) {
          this.lastText = result.result;
        }
        if (result.isFinal) {
          this.emitFinal(result.result);
        } else {
          this.onPartial(result.result);
        }
      },
      onComplete: (sessionId: string, eventMessage: string) => {
        if (sessionId && sessionId !== this.sessionId) {
          return;
        }
        this.log('asr.complete', eventMessage);
        this.sessionDone = true;
        this.ready = false;
        // 引擎正常收尾时不一定再给 final=true，用最后一次增量兜底
        this.emitFinal(this.lastText);
        // 没有识别结果就结束了（静音超时/引擎自停）：通知上层重开
        this.closeSession();
      },
      onError: (sessionId: string, errorCode: number, errorMessage: string) => {
        if (sessionId && sessionId !== this.sessionId) {
          return;
        }
        this.log('asr.error', `${errorCode} ${errorMessage}`);
        this.sessionDone = true;
        this.ready = false;
        // 音频喂完后引擎自己停了再喂会报 1002200010；已有识别结果就照常交付
        this.emitFinal(this.lastText);
        this.closeSession();
        // 1002200006 busy：说明并发/残留会话占着引擎，必须销毁重建，否则后续一直 busy
        if (errorCode === 1002200006) {
          this.recycleEngine();
        }
      }
    });
  }

  // 会话被动结束（不是 stop/abort 主动收的）时回调一次
  private closeSession(): void {
    if (!this.running) {
      return;
    }
    this.running = false;
    try {
      this.onClosed();
    } catch (e) {
      this.log('asr.warn', `onClosed: ${(e as Error).message}`);
    }
  }

  private emitFinal(text: string): void {
    if (this.finalEmitted || !text) {
      return;
    }
    this.finalEmitted = true;
    // 手表麦克风音频不做声纹门控：模板是在手机麦上录的，设备不同分数会偏低
    if (!voiceprintGate.enabled() || this.extRunning) {
      this.vpLen = 0;
      this.onFinal(text);
      return;
    }
    const seq: number = this.vpSeq;
    const rejected: () => void = this.onRejected;
    const samples: Float32Array = this.extractVpSamples();
    this.vpLen = 0;
    if (samples.length < 8000) {
      this.log('asr.vp.skip', `short=${samples.length}`);
      this.onFinal(text);
      return;
    }
    voiceprintGate.verify(samples).then((r: VoiceprintVerifyResult) => {
      if (seq !== this.vpSeq) {
        this.log('asr.vp.stale', r.label);
        return;
      }
      if (r.label === 'disabled' || r.label === 'no_template' || r.label.startsWith('error')) {
        this.log('asr.vp.pass', `${r.label} score=${r.score.toFixed(3)}`);
        this.onFinal(text);
        return;
      }
      if (r.passed) {
        this.log('asr.vp.pass', `score=${r.score.toFixed(3)} label=${r.label}`);
        this.onFinal(text);
      } else {
        this.log('asr.vp.reject', `score=${r.score.toFixed(3)} label=${r.label}`);
        AppStorage.setOrCreate<string>('asrVpReject', `声纹不匹配（${r.score.toFixed(2)}），已忽略`);
        AppStorage.setOrCreate<number>('asrVpRejectAt', Date.now());
        try {
          promptAction.showToast({ message: '声纹不匹配，已忽略', duration: 2000 });
        } catch (e) {}
        // 通知上层清掉本轮累计的识别状态，避免静音看门狗把空文本当正式输入反复发送
        try {
          rejected();
        } catch (e) {
          this.log('asr.warn', `onRejected: ${(e as Error).message}`);
        }
        // 被声纹拒掉也要收尾会话，否则手表外部会话一直停在「正在听」
        this.sessionDone = true;
        this.closedAt = Date.now();
        if (this.asrEngine === 'cloud' && this.cloud) {
          try {
            this.cloud.abort();
          } catch (e) {}
          this.cloud = null;
        } else if (this.engine && this.sessionId.length > 0) {
          try {
            this.engine.cancel(this.sessionId);
          } catch (e) {}
        }
        this.closeSession();
      }
    }).catch((e: Error) => {
      if (seq !== this.vpSeq) {
        return;
      }
      this.log('asr.vp.error', e.message);
      this.onFinal(text);
    });
  }

  private appendVpAudio(incoming: Uint8Array): void {
    const cap: number = this.vpBuf.length;
    if (incoming.length >= cap) {
      this.vpBuf.set(incoming.subarray(incoming.length - cap));
      this.vpLen = cap;
      return;
    }
    const need: number = this.vpLen + incoming.length;
    if (need > cap) {
      const drop: number = need - cap;
      for (let i = drop; i < this.vpLen; i++) {
        this.vpBuf[i - drop] = this.vpBuf[i];
      }
      this.vpLen -= drop;
    }
    this.vpBuf.set(incoming, this.vpLen);
    this.vpLen += incoming.length;
  }

  private extractVpSamples(): Float32Array {
    const len: number = Math.floor(this.vpLen / 2) * 2;
    if (len < 2) {
      return new Float32Array(0);
    }
    const total: number = len / 2;
    let first: number = -1;
    let last: number = -1;
    for (let i = 0; i < total; i++) {
      let v: number = this.vpBuf[i * 2] | (this.vpBuf[i * 2 + 1] << 8);
      if (v >= 32768) {
        v -= 65536;
      }
      if (v < 0) {
        v = -v;
      }
      if (v >= 150) {
        if (first < 0) {
          first = i;
        }
        last = i;
      }
    }
    if (first < 0) {
      return new Float32Array(0);
    }
    const pad: number = 1600;
    const s: number = Math.max(0, first - pad);
    const e: number = Math.min(total, last + 1 + pad);
    let peak: number = 0;
    for (let i = s; i < e; i++) {
      let v: number = this.vpBuf[i * 2] | (this.vpBuf[i * 2 + 1] << 8);
      if (v >= 32768) {
        v -= 65536;
      }
      if (v < 0) {
        v = -v;
      }
      if (v > peak) {
        peak = v;
      }
    }
    const gain: number = peak > 0 ? (0.9 * 32768) / peak : 1;
    const out: Float32Array = new Float32Array(e - s);
    for (let i = s; i < e; i++) {
      let v: number = this.vpBuf[i * 2] | (this.vpBuf[i * 2 + 1] << 8);
      if (v >= 32768) {
        v -= 65536;
      }
      let x: number = (v * gain) / 32768;
      if (x > 0.99) {
        x = 0.99;
      } else if (x < -0.99) {
        x = -0.99;
      }
      out[i - s] = x;
    }
    return out;
  }

  private startListening(): void {
    this.sessionId = `s${Date.now()}`;
    this.ready = false;
    this.lastText = '';
    this.finalEmitted = false;
    this.sessionDone = false;
    this.startedAt = Date.now();
    this.writeFail = 0;
    this.sessions++;
    this.lastResultAt = Date.now();
    this.loudAt = Date.now();
    if (!this.engine) {
      return;
    }
    const startExtra: Record<string, Object> = {
      // 1 = 应用自己 writeAudio 喂流
      'recognitionMode': 1,
      // 默认只有 20000ms，超过就报 1002200003；长语音模式给到 8 小时
      'maxAudioDuration': 28800000
    };
    this.engine.startListening({
      sessionId: this.sessionId,
      audioInfo: {
        audioType: 'pcm',
        sampleRate: 16000,
        soundChannel: 1,
        sampleBit: 16
      },
      extraParams: startExtra
    });
  }

  // 真实麦克风模式
  // 在前台把引擎和麦克风采集都建好并保持，之后在后台点卡片就能直接开始识别
  async warm(): Promise<void> {
    this.keepAlive = true;
    if (!this.useCloud()) {
      await this.ensureEngine();
    }
    await this.ensureCapture();
  }

  // 麦克风采集常驻：前台建一次，之后一直活着；识别没开时数据直接丢
  private async ensureCapture(): Promise<void> {
    if (this.capturer) {
      return;
    }
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    // 优先用 VOICE_COMMUNICATION：系统支持时会对 TTS 播放做 AEC，
    // 播报中只留下人声，才能做真正的全双工打断
    let useAec: boolean = false;
    try {
      const sm: audio.AudioStreamManager = audio.getAudioManager().getStreamManager();
      useAec = sm.isAcousticEchoCancelerSupported(audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION);
      this.log('asr.aec', `vc=${useAec}` +
        ` vr=${sm.isAcousticEchoCancelerSupported(audio.SourceType.SOURCE_TYPE_VOICE_RECOGNITION)}`);
    } catch (e) {
      this.log('asr.aec', `check failed: ${(e as Error).message}`);
    }
    this.aec = false;
    // 连了蓝牙耳机时，耳机麦克风一般只能通过通话通道（VOICE_COMMUNICATION）取到；
    // 其他情况（车机免提/无蓝牙/外放/未知）一律手机内置麦 + VC + AEC。
    this.log('asr.devices', this.describeInputs());
    // 告诉系统「这次录音优先用蓝牙设备」，并显式选一下媒体输入设备。
    // 只靠 VOICE_COMMUNICATION 源，系统仍可能继续用内置麦（实测如此）。
    await this.applyRoutingPreference();
    // 自动档唯一判断：是不是真正的蓝牙耳机（SCO 带麦 + 名称命中耳机关键词）。
    // 车机/HiCar/免提/未知蓝牙都按「非耳机」处理，固定手机内置麦。
    const headsetName: string = this.bluetoothHeadsetName();
    this.log('asr.headset', headsetName.length > 0
      ? `yes "${headsetName}" -> 耳机麦(SCO)`
      : `no (${this.bluetoothInputName() || '无蓝牙'}) -> 手机内置麦 + AEC`);
    // 自动档二态：是蓝牙耳机走耳机麦(VC+SCO)，其余所有情况固定手机内置麦(MIC)；
    // 手动档按设置固定，不再做换源轮换或试错（useAec 仅用于日志说明）。
    let src: audio.SourceType;
    if (this.micMode === 'phone') {
      src = audio.SourceType.SOURCE_TYPE_MIC;
    } else if (this.micMode === 'bluetooth') {
      src = this.hasBluetoothSco()
        ? audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION
        : audio.SourceType.SOURCE_TYPE_MIC;
    } else {
      src = this.smartSource(useAec);
    }
    this.aec = src === audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION;
    this.log('asr.source', `mic=${this.micMode} source=${src} aec=${this.aec}`);
    // 把当前音频路线写出来，界面/日志都能看到走的哪条，不再「不录音也没提示」
    const btName: string = this.hasBluetoothInput() ? this.bluetoothInputName() : '';
    let route: string = '';
    if (src === audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION) {
      // 车机蓝牙只当输出：输入仍是手机内置麦时，不能标成「蓝牙耳机」
      route = headsetName.length > 0 ? `蓝牙耳机（${headsetName}）` : '手机麦克风（AEC）';
    } else if (src === audio.SourceType.SOURCE_TYPE_MIC) {
      route = btName.length > 0 ? `手机内置麦克风（蓝牙非耳机：${btName}）` : '手机内置麦克风';
    } else if (src === audio.SourceType.SOURCE_TYPE_VOICE_RECOGNITION) {
      route = '语音识别通道';
    } else {
      route = `音频源 ${src}`;
    }
    AppStorage.setOrCreate<string>('voiceRoute', route);
    this.log('asr.route.label', route);
    const capturerInfo: audio.AudioCapturerInfo = {
      source: src,
      capturerFlags: 0
    };
    // 后台/刚起来时音频服务可能还没就绪（-62980116），重试几次再放弃
    let lastMsg: string = '';
    for (let attempt = 0; attempt < 3; attempt++) {
      try {
        this.capturer = await audio.createAudioCapturer({
          streamInfo: streamInfo,
          capturerInfo: capturerInfo
        });
        break;
      } catch (e) {
        lastMsg = (e as Error).message;
        this.log('asr.warn', `createAudioCapturer 失败(${attempt + 1}/3): ${lastMsg}`);
        await new Promise<void>((resolve: () => void) => {
          setTimeout(resolve, 500);
        });
      }
    }
    if (!this.capturer) {
      throw new Error(lastMsg || '麦克风初始化失败');
    }
    this.capturer.on('readData', (buffer: ArrayBuffer) => {
      this.dataAt = Date.now();
      if (this.frameTap) {
        try {
          this.frameTap(buffer);
        } catch (e) {
          // 唤醒词检测失败不影响识别主链路
        }
      }
      if (this.running) {
        this.onAudio(buffer);
      }
    });
    await this.capturer.start();
    // 新采集源刚起时先给一个「有声」起点，避免恢复逻辑立刻又判定静音
    this.loudAt = Date.now();
    // 车机/HiCar 会把「默认麦克风」路由到车上的通道，而车上的麦克风实际取不到声音。
    // 手机档直接锁定本机麦克风，不再依赖系统默认路由；失败就按系统默认跑。
    await this.pinInputDevice();
    // 记一次系统实际选中的输入设备：界面标签按「意图」写会骗人，
    // 这条日志才是车里到底走手机麦还是车机麦的准绳。
    this.logActualInput();
    const cap: audio.AudioCapturer | null = this.capturer;
    setTimeout(() => {
      if (this.capturer === cap) {
        this.logActualInput();
      }
    }, 800);
    this.log('asr.mic', 'AudioCapturer 已常驻');
  }

  // 读系统当前真实输入设备，写日志并刷新界面标签
  private logActualInput(): void {
    if (!this.capturer) {
      return;
    }
    let deps: audio.AudioDeviceDescriptors;
    try {
      deps = this.capturer.getCurrentInputDevices();
    } catch (e) {
      this.log('asr.route.actual.warn', (e as Error).message);
      return;
    }
    if (!deps || deps.length === 0) {
      return;
    }
    const parts: string[] = [];
    for (const d of deps) {
      parts.push(`${d.deviceType}:${d.name || ''}`);
    }
    this.log('asr.route.actual', parts.join(' | '));
    const label: string = this.actualRouteLabel(deps[0]);
    if (label.length > 0) {
      AppStorage.setOrCreate<string>('voiceRoute', label);
      this.log('asr.route.label.actual', label);
    }
  }

  private actualRouteLabel(d: audio.AudioDeviceDescriptor): string {
    const name: string = d.name || '';
    if (d.deviceType === audio.DeviceType.MIC) {
      return '手机内置麦克风（实际）';
    }
    if (d.deviceType === audio.DeviceType.BLUETOOTH_SCO) {
      return `蓝牙耳机（${name}）`;
    }
    if (d.deviceType === audio.DeviceType.BLUETOOTH_A2DP) {
      return `车机/蓝牙输出（${name}）`;
    }
    return `音频设备 ${d.deviceType}（${name}）`;
  }

  private pinInputDeviceBounded(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      let done: boolean = false;
      const finish = (tag: string): void => {
        if (done) {
          return;
        }
        done = true;
        this.log('asr.pin', tag);
        resolve();
      };
      setTimeout(() => { finish('timeout'); }, 800);
      this.pinInputDevice().then(() => { finish('done'); }).catch((e: Error) => { finish('error ' + e.message); });
    });
  }

  // 强制选择采集设备：phone=内置麦克风，bluetooth=蓝牙耳机麦克风（没有就内置）。
  // 只有系统支持增强路由时生效，不支持时静默跳过。
  private async pinInputDevice(): Promise<void> {
    if (!this.capturer || this.micMode === 'auto') {
      return;
    }
    try {
      const mgr: audio.AudioManager = audio.getAudioManager();
      const enhance: audio.AudioDeviceEnhanceManager = mgr.getDeviceEnhanceManager();
      if (!enhance || !enhance.isEnhancedRoutingSupported()) {
        this.log('asr.route', 'enhanced routing not supported');
        return;
      }
      const deps: audio.AudioDeviceDescriptors =
        mgr.getRoutingManager().getAvailableDevices(audio.DeviceUsage.MEDIA_INPUT_DEVICES);
      if (!deps || deps.length === 0) {
        return;
      }
      let want: audio.AudioDeviceDescriptor | null = null;
      // 只有真正的蓝牙耳机才把输入设备选到 SCO；
      // 车机/HiCar/免提只当输出，输入必须留在手机内置麦，
      // 否则会选到取不到声音的车机麦（自动档被误判成耳机时正好走错）。
      const preferBt: boolean = this.micMode === 'bluetooth'
        ? this.hasBluetoothSco()
        : (this.micMode === 'smart' && this.bluetoothHeadsetName().length > 0);
      if (preferBt) {
        for (const d of deps) {
          if (d.deviceType === audio.DeviceType.BLUETOOTH_SCO) {
            want = d;
          }
        }
      }
      if (!want) {
        for (const d of deps) {
          if (d.deviceType === audio.DeviceType.MIC) {
            want = d;
          }
        }
      }
      if (!want) {
        return;
      }
      await enhance.selectInputDeviceForAudioCapturer(this.capturer, want);
      this.log('asr.route', `input=${want.deviceType} ${want.name || ''}`);
    } catch (e) {
      this.log('asr.route.warn', (e as Error).message);
    }
  }

  private inputDevices(): audio.AudioDeviceDescriptors {
    try {
      return audio.getAudioManager().getRoutingManager()
        .getAvailableDevices(audio.DeviceUsage.MEDIA_INPUT_DEVICES);
    } catch (e) {
      this.log('asr.devices.warn', (e as Error).message);
      return [];
    }
  }

  private hasBluetoothInput(): boolean {
    const deps: audio.AudioDeviceDescriptors = this.inputDevices();
    for (const d of deps) {
      // A2DP 只有媒体输出；SCO 才带麦克风。两者都算「蓝牙在场」，
      // 但只有 SCO 才可能是耳机麦克风。
      if (d.deviceType === audio.DeviceType.BLUETOOTH_SCO ||
        d.deviceType === audio.DeviceType.BLUETOOTH_A2DP) {
        return true;
      }
    }
    return false;
  }

  private hasBluetoothSco(): boolean {
    const deps: audio.AudioDeviceDescriptors = this.inputDevices();
    for (const d of deps) {
      if (d.deviceType === audio.DeviceType.BLUETOOTH_SCO) {
        return true;
      }
    }
    return false;
  }

  // 自动档唯一的「耳机」判定：
  // 必须有带麦克风的 SCO 输入，且设备名称命中耳机关键词；
  // 车机/HiCar/免提/未知蓝牙一律返回空串（走手机内置麦）。
  private bluetoothHeadsetName(): string {
    let hasSco: boolean = false;
    let name: string = '';
    const deps: audio.AudioDeviceDescriptors = this.inputDevices();
    for (const d of deps) {
      if (d.deviceType === audio.DeviceType.BLUETOOTH_SCO) {
        hasSco = true;
        if (name.length === 0) {
          name = d.name || '';
        }
      }
    }
    if (hasSco && this.looksLikeHeadset(name)) {
      return name;
    }
    return '';
  }

  private describeInputs(): string {
    const parts: string[] = [];
    const deps: audio.AudioDeviceDescriptors = this.inputDevices();
    for (const d of deps) {
      parts.push(`${d.deviceType}:${d.name || ''}`);
    }
    return parts.length > 0 ? parts.slice(0, 8).join(' | ') : '(none)';
  }

  // 蓝牙输入设备的名字（需要 ohos.permission.USE_BLUETOOTH）
  private bluetoothInputName(): string {
    let sco: string = '';
    let any: string = '';
    const deps: audio.AudioDeviceDescriptors = this.inputDevices();
    for (const d of deps) {
      if (d.deviceType === audio.DeviceType.BLUETOOTH_SCO && sco.length === 0) {
        sco = d.name || '';
      } else if (d.deviceType === audio.DeviceType.BLUETOOTH_A2DP && any.length === 0) {
        any = d.name || '';
      }
    }
    return sco || any;
  }

  private looksLikeHeadset(name: string): boolean {
    const n: string = (name || '').toLowerCase();
    if (n.length === 0) {
      return false;
    }
    // 车机/HiCar/免提即使名字里带「蓝牙」也不算耳机
    if (/(车机|车载|hicar|hi-car|carplay|car audio|汽车)/.test(n)) {
      return false;
    }
    return /(耳机|耳麦|headset|headphone|earbud|earphone|airpods|freebuds|buds|pods|wh-|wf-|quietcomfort|soundcore|enco|bullets|jabra|plantronics)/.test(n);
  }

  // 自动档（二态，不做试错）：
  // - 真正的蓝牙耳机（SCO 带麦 + 名称命中耳机）→ 耳机麦（VC，pin 选 SCO）
  // - 其他所有情况（车机免提、HiCar、无蓝牙、外放、未知设备）→ 手机内置麦（SOURCE_TYPE_MIC）
  //   2026-12-15 车内实测：VC 在车机上自动/手动两档都不收音，必须用 MIC。
  private smartSource(useAec: boolean): audio.SourceType {
    const hs: string = this.bluetoothHeadsetName();
    if (hs.length > 0) {
      this.log('asr.smart', `headset "${hs}" -> vc (sco)`);
      return audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION;
    }
    this.log('asr.smart', `not headset -> mic (aec=${useAec})`);
    return audio.SourceType.SOURCE_TYPE_MIC;
  }

  private wantsBluetooth(): boolean {
    if (this.micMode === 'bluetooth') {
      return this.hasBluetoothSco();
    }
    if (this.micMode === 'smart') {
      // 只有真正的蓝牙耳机才选 SCO；车机/HiCar 不算
      return this.bluetoothHeadsetName().length > 0;
    }
    return false;
  }

  // 系统录音路由偏好：要用耳机就告诉系统「优先蓝牙录音」，并显式选一下媒体输入设备。
  // 只切 VOICE_COMMUNICATION 源不够——实测仍会落在内置麦（deviceType=15）。
  private async applyRoutingPreference(): Promise<void> {
    const preferBt: boolean = this.wantsBluetooth();
    try {
      const am: audio.AudioManager = audio.getAudioManager();
      const sm: audio.AudioSessionManager = am.getSessionManager();
      const cat: audio.BluetoothAndNearlinkPreferredRecordCategory = preferBt
        ? audio.BluetoothAndNearlinkPreferredRecordCategory.PREFERRED_DEFAULT
        : audio.BluetoothAndNearlinkPreferredRecordCategory.PREFERRED_NONE;
      await sm.setBluetoothAndNearlinkPreferredRecordCategory(cat);
      let picked: string = '';
      if (preferBt) {
        const deps: audio.AudioDeviceDescriptors = this.inputDevices();
        for (const d of deps) {
          if (d.deviceType === audio.DeviceType.BLUETOOTH_SCO) {
            try {
              await sm.selectMediaInputDevice(d);
              picked = d.name || '(sco)';
            } catch (e) {
              this.log('asr.route.pref.warn', `select: ${(e as Error).message}`);
            }
            break;
          }
        }
      } else {
        try {
          await sm.clearSelectedMediaInputDevice();
        } catch (e) {
          // 不支持就算了，保持系统默认
        }
      }
      this.log('asr.route.pref', `bt=${preferBt} picked=${picked}`);
    } catch (e) {
      this.log('asr.route.pref.warn', (e as Error).message);
    }
  }

  async start(onPartial: (text: string) => void, onFinal: (text: string) => void,
    onClosed?: () => void, onRejected?: () => void): Promise<void> {
    if (this.running) {
      return;
    }
    // 上一轮刚 finish/cancel 完：引擎结束会话是异步的，太紧接会撞车
    const gap: number = Date.now() - this.closedAt;
    if (this.closedAt > 0 && gap < 150) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(resolve, 150 - gap);
      });
    }
    // 进入正式识别即保持采集常驻（与 warm() 一致）：
    // 中途 release/recreate 或麦克风档位切换后，本轮结束的 stop() 不能释放常驻麦克风。
    this.keepAlive = true;
    this.onPartial = onPartial;
    this.onFinal = onFinal;
    this.onClosed = onClosed ? onClosed : () => {};
    this.onRejected = onRejected ? onRejected : () => {};
    this.carry = new Uint8Array(0);
    this.cloudBuf = new Uint8Array(0);
    this.vpLen = 0;
    this.vpSeq++;
    this.finalEmitted = false;
    this.sessionDone = false;
    const cloud: boolean = this.useCloud();
    if (!cloud) {
      // 云端冷却/不可用时本轮实际走本地引擎，必须把 asrEngine 置回 local：
      // 否则 engineReady() 永远返回 false，看门狗会误判卡死并并发启动出 busy。
      this.asrEngine = 'local';
      await this.ensureEngine();
    }
    await this.ensureCapture();
    // 每轮开始识别前重新钉一次输入设备：车机 TTS 播报/音频路由切换后，
    // 系统可能把默认录音输入切到取不到声音的车机通道；手机麦档/非耳机自动档要拉回内置麦。
    // 限时 800ms，音频服务在车机路由切换中偶发阻塞时不能卡死新一轮识别启动。
    await this.pinInputDeviceBounded();
    this.running = true;
    this.ready = false;
    this.startedAt = Date.now();
    this.lastResultAt = Date.now();
    if (cloud) {
      try {
        await this.startCloud();
        this.log('asr.cloud', `开始识别（${this.cloudProvider ? this.cloudProvider.name : 'cloud'}）`);
        return;
      } catch (e) {
        // 云端连不上：本轮立刻回退本地，并冷却一分钟，避免每轮都卡一次
        this.log('asr.cloud.fallback', (e as Error).message);
        this.cloudBrokenUntil = Date.now() + 60000;
        this.notifyFallback('云端连接失败，已切本地识别');
        this.cloudGen++;
        this.cloud = null;
        this.asrEngine = 'local';
        this.running = true;
        this.finalEmitted = false;
        this.sessionDone = false;
        await this.ensureEngine();
      }
    }
    try {
      this.startListening();
    } catch (e) {
      // 启动失败必须回滚 running，否则下一次开麦会被当成「已在运行」直接返回
      this.running = false;
      try {
        if (this.engine) {
          this.engine.cancel(this.sessionId);
        }
      } catch (e2) {
        // ignore
      }
      throw new Error(`识别引擎启动失败：${(e as Error).message}`);
    }
    this.log('asr.mic', '开始识别（复用常驻采集）');
  }

  private async startCloud(): Promise<void> {
    const p: AsrCloudProvider | null = this.cloudProvider;
    if (!p) {
      throw new Error('未选择云端供应商');
    }
    const gen: number = ++this.cloudGen;
    const client: AsrCloudClient = new AsrCloudClient(p, {
      onPartial: (text: string) => {
        if (gen !== this.cloudGen || !this.running || this.asrEngine !== 'cloud') {
          return;
        }
        this.lastResultAt = Date.now();
        this.lastText = text;
        this.onPartial(text);
      },
      onFinal: (text: string) => {
        if (gen !== this.cloudGen || this.asrEngine !== 'cloud') {
          return;
        }
        this.lastResultAt = Date.now();
        this.emitFinal(text);
      },
      onError: (msg: string) => {
        if (gen !== this.cloudGen) {
          return;
        }
        this.onCloudError(msg);
      },
      onReady: () => {
        if (gen !== this.cloudGen) {
          return;
        }
        this.ready = true;
        this.startedAt = Date.now();
        this.log('asr.cloud.ready', `${p.kind} ${p.model}`);
      }
    }, this.log);
    const old: AsrCloudClient | null = this.cloud;
    this.cloud = client;
    if (old) {
      try { old.abort(); } catch (e) {}
    }
    await client.connect();
    this.ready = client.isReady();
  }

  private notifyFallback(msg: string): void {
    AppStorage.setOrCreate<string>('asrFallback', msg);
    try {
      promptAction.showToast({ message: msg, duration: 2000 });
    } catch (e) {
      // 后台没有 UI 上下文时只留 AppStorage/日志
    }
  }

  private onCloudError(msg: string): void {
    if (this.asrEngine !== 'cloud') {
      return;
    }
    const wasReady: boolean = this.ready;
    this.log('asr.cloud.fail', msg);
    this.cloudBrokenUntil = Date.now() + 60000;
    this.notifyFallback('云端识别异常，已切本地');
    this.asrEngine = 'local';
    this.ready = false;
    this.cloudGen++;
    this.cloud = null;
    // 连接阶段失败交给 start() 的 catch 做同轮回退；已经跑起来再失败才通知上层重开
    if (wasReady) {
      this.closeSession();
    }
  }

  // 中止本轮识别：不发 final，不把取消掉的半句话交给上层
  abort(): void {
    this.running = false;
    this.closedAt = Date.now();
    this.vpLen = 0;
    this.vpSeq++;
    this.finalEmitted = true;
    this.sessionDone = true;
    this.lastText = '';
    this.startedAt = 0;
    this.extRunning = false;
    this.cloudGen++;
    if (this.cloud) {
      this.cloud.abort();
      this.cloud = null;
    }
    this.cloudBuf = new Uint8Array(0);
    const sid: string = this.sessionId;
    // 清掉会话 id：取消后引擎迟到的 partial/final 一律过滤掉，
    // 否则会被当成新一句话再发一次
    this.sessionId = '';
    if (this.engine && sid.length > 0) {
      try {
        this.engine.cancel(sid);
      } catch (e) {
        this.log('asr.warn', `cancel: ${(e as Error).message}`);
      }
    }
  }

  // 外部 PCM 流：手表把 16k/mono/s16le 音频按分片发过来，边收边喂识别引擎。
  // 不创建 AudioCapturer，手机麦克风保持释放。
  async startExternal(onPartial: (text: string) => void, onFinal: (text: string) => void,
    onClosed?: () => void): Promise<void> {
    if (this.extRunning) {
      return;
    }
    const gap: number = Date.now() - this.closedAt;
    if (this.closedAt > 0 && gap < 150) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(resolve, 150 - gap);
      });
    }
    this.extRunning = true;
    const partialFn = onPartial;
    const finalFn = onFinal;
    const closedFn = onClosed ? onClosed : () => {};
    this.onPartial = (text: string) => {
      if (this.extRunning) {
        partialFn(text);
      }
    };
    this.onFinal = (text: string) => {
      this.extRunning = false;
      finalFn(text);
    };
    this.onClosed = () => {
      this.extRunning = false;
      closedFn();
    };
    this.carry = new Uint8Array(0);
    this.vpLen = 0;
    this.vpSeq++;
    this.finalEmitted = false;
    this.sessionDone = false;
    this.lastText = '';
    this.writeFail = 0;
    this.running = true;
    // 跟手机设置走：手机设云端就用云端，否则本地系统识别
    if (this.useCloud()) {
      try {
        await this.startCloud();
        this.log('asr.ext', '开始外部 PCM 流（手表·云端）');
        return;
      } catch (e) {
        this.log('asr.cloud.fallback', (e as Error).message);
        this.cloudBrokenUntil = Date.now() + 60000;
        this.notifyFallback('云端连接失败，已切本地识别');
        this.asrEngine = 'local';
        this.cloud = null;
        this.running = true;
        this.finalEmitted = false;
        this.sessionDone = false;
      }
    }
    await this.ensureEngine();
    this.startListening();
    this.log('asr.ext', '开始外部 PCM 流（手表）');
  }

  private concatBytes(a: Uint8Array, b: Uint8Array): Uint8Array {
    if (a.length === 0) {
      return b;
    }
    const out = new Uint8Array(a.length + b.length);
    out.set(a, 0);
    out.set(b, a.length);
    return out;
  }

  writeExternal(data: Uint8Array): void {
    if (!this.extRunning || this.sessionDone) {
      return;
    }
    if (this.asrEngine === 'cloud' && this.cloud) {
      this.onCloudAudio(data);
      return;
    }
    if (!this.engine) {
      return;
    }
    this.carry = this.concatBytes(this.carry, data);
    this.drainExternal();
  }

  private drainExternal(): void {
    if (!this.extRunning || !this.engine || !this.ready || this.sessionDone) {
      return;
    }
    let offset = 0;
    while (this.carry.length - offset >= CHUNK_SIZE) {
      try {
        this.engine.writeAudio(this.sessionId, this.carry.slice(offset, offset + CHUNK_SIZE));
        this.writeFail = 0;
      } catch (e) {
        this.writeFail++;
        this.log('asr.ext.write.fail', (e as Error).message);
        if (this.writeFail >= 3) {
          this.sessionDone = true;
          this.ready = false;
          this.emitFinal(this.lastText);
          this.closeSession();
          return;
        }
      }
      offset += CHUNK_SIZE;
    }
    if (offset > 0) {
      this.carry = this.carry.slice(offset);
    }
  }

  // 手表说完了：把剩余不足 1280 字节的音频补齐后喂完，再调用引擎 finish
  finishExternal(): void {
    if (!this.extRunning) {
      return;
    }
    if (this.asrEngine === 'cloud' && this.cloud) {
      const c: AsrCloudClient = this.cloud;
      if (this.cloudBuf.length > 0) {
        c.sendPcm(this.cloudBuf);
        this.cloudBuf = new Uint8Array(0);
      }
      c.finish().catch((e: Error) => {
        this.log('asr.ext.cloud.finish', e.message);
      });
      return;
    }
    const finishStep = (left: number): void => {
      if (!this.extRunning) {
        return;
      }
      this.drainExternal();
      if (left <= 0) {
        if (this.engine && !this.sessionDone) {
          try {
            this.engine.finish(this.sessionId);
          } catch (e) {
            this.log('asr.ext.finish.error', (e as Error).message);
          }
        }
        return;
      }
      setTimeout(() => finishStep(left - 1), 40);
    };
    finishStep(50);
  }

  // 文件模式：把一段 16k/mono/s16le 的裸 PCM 按实时节奏喂给引擎。
  // 用来在模拟器（没有真实麦克风）上验证识别闭流。
  async recognizePcm(data: Uint8Array, onPartial: (text: string) => void, onFinal: (text: string) => void): Promise<void> {
    this.onPartial = onPartial;
    this.onFinal = onFinal;
    await this.ensureEngine();
    this.startListening();
    this.log('asr.pcm', `开始喂 ${data.length} 字节 PCM`);

    let offset = 0;
    const timer = setInterval(() => {
      if (!this.engine || this.sessionDone) {
        clearInterval(timer);
        return;
      }
      if (!this.ready) {
        return;
      }
      if (offset >= data.length) {
        clearInterval(timer);
        this.log('asr.pcm', 'PCM 喂完，等待最终结果');
        setTimeout(() => {
          if (this.engine && !this.sessionDone) {
            this.engine.finish(this.sessionId);
          }
        }, 400);
        return;
      }
      const end = Math.min(offset + CHUNK_SIZE, data.length);
      try {
        this.engine.writeAudio(this.sessionId, data.slice(offset, end));
        offset = end;
      } catch (e) {
        clearInterval(timer);
        this.log('asr.pcm', `writeAudio 结束：${(e as Error).message}`);
        this.emitFinal(this.lastText);
      }
    }, CHUNK_MS);
  }

  // 把 AudioCapturer 给的任意长度数据切成 1280 字节喂给引擎
  private onAudio(buffer: ArrayBuffer): void {
    const incoming = new Uint8Array(buffer);
    this.trackRms(incoming);
    this.appendVpAudio(incoming);
    if (this.asrEngine === 'cloud' && this.cloud) {
      this.onCloudAudio(incoming);
      return;
    }
    let merged: Uint8Array;
    if (this.carry.length === 0) {
      merged = incoming;
    } else {
      merged = new Uint8Array(this.carry.length + incoming.length);
      merged.set(this.carry, 0);
      merged.set(incoming, this.carry.length);
    }
    let offset = 0;
    while (merged.length - offset >= CHUNK_SIZE) {
      if (this.ready && this.engine) {
        try {
          this.engine.writeAudio(this.sessionId, merged.slice(offset, offset + CHUNK_SIZE));
          this.writeFail = 0;
        } catch (e) {
          // 会话废了还继续写只会一直报错：连续失败就当引擎自己结束，交给上层重开/重建
          this.writeFail++;
          if (this.writeFail >= 3) {
            this.log('asr.write.fail', (e as Error).message);
            this.sessionDone = true;
            this.ready = false;
            this.emitFinal(this.lastText);
            this.closeSession();
            return;
          }
        }
      }
      offset += CHUNK_SIZE;
    }
    this.carry = merged.slice(offset);
  }

  private onCloudAudio(incoming: Uint8Array): void {
    if (!this.cloud) {
      return;
    }
    // 豆包官方建议 200ms 一包；千问示例 100ms 一包
    const chunk: number = this.cloudProvider && this.cloudProvider.kind === 'qwen' ? 3200 : 6400;
    let merged: Uint8Array;
    if (this.cloudBuf.length === 0) {
      merged = incoming;
    } else {
      merged = new Uint8Array(this.cloudBuf.length + incoming.length);
      merged.set(this.cloudBuf, 0);
      merged.set(incoming, this.cloudBuf.length);
    }
    let offset: number = 0;
    while (merged.length - offset >= chunk) {
      this.cloud.sendPcm(merged.slice(offset, offset + chunk));
      offset += chunk;
    }
    this.cloudBuf = merged.slice(offset);
  }

  // 结束识别并释放麦克风（可以重复调用）
  // 释放常驻采集：进后台就调用，避免麦克风一直开着耗电
  async releaseCapture(): Promise<void> {
    this.keepAlive = false;
    this.running = false;
    this.ready = false;
    this.startedAt = 0;
    this.sessionId = '';
    this.extRunning = false;
    this.vpLen = 0;
    this.vpSeq++;
    if (this.cloud) {
      this.cloud.abort();
      this.cloud = null;
    }
    this.cloudBuf = new Uint8Array(0);
    if (!this.capturer) {
      return;
    }
    try {
      await this.capturer.stop();
    } catch (e) {
      this.log('asr.warn', `capturer.stop: ${(e as Error).message}`);
    }
    try {
      await this.capturer.release();
    } catch (e) {
      this.log('asr.warn', `capturer.release: ${(e as Error).message}`);
    }
    this.capturer = null;
    this.log('asr.mic', '采集已释放');
  }

  async stop(): Promise<void> {
    if (this.cloud) {
      const wasCloud: boolean = this.running;
      this.running = false;
      this.closedAt = Date.now();
      this.cloudGen++;
      const c: AsrCloudClient | null = this.cloud;
      this.cloud = null;
      if (c) {
        try {
          c.abort();
        } catch (e) {
          this.log('asr.cloud.finish', (e as Error).message);
        }
      }
      this.cloudBuf = new Uint8Array(0);
      this.ready = false;
      if (this.capturer && !this.keepAlive) {
        try {
          await this.capturer.stop();
        } catch (e) {
          this.log('asr.warn', `capturer.stop: ${(e as Error).message}`);
        }
        try {
          await this.capturer.release();
        } catch (e) {
          this.log('asr.warn', `capturer.release: ${(e as Error).message}`);
        }
        this.capturer = null;
      }
      if (wasCloud) {
        this.log('asr.stop', '云端已停止');
      }
      return;
    }
    const wasRunning: boolean = this.running;
    this.running = false;
    this.closedAt = Date.now();
    if (this.capturer && !this.keepAlive) {
      try {
        await this.capturer.stop();
      } catch (e) {
        this.log('asr.warn', `capturer.stop: ${(e as Error).message}`);
      }
      try {
        await this.capturer.release();
      } catch (e) {
        this.log('asr.warn', `capturer.release: ${(e as Error).message}`);
      }
      this.capturer = null;
    } else if (this.capturer) {
      this.log('asr.mic', '采集常驻，不释放');
    }
    if (this.engine && wasRunning) {
      try {
        this.engine.finish(this.sessionId);
      } catch (e) {
        this.log('asr.warn', `finish: ${(e as Error).message}`);
      }
    }
    this.log('asr.stop', '已停止');
  }

  // 真正销毁引擎。下次会重新 createEngine
  destroy(): void {
    if (this.cloud) {
      this.cloud.abort();
      this.cloud = null;
    }
    this.cloudBuf = new Uint8Array(0);
    if (this.engine) {
      try {
        this.engine.shutdown();
      } catch (e) {
        this.log('asr.warn', `shutdown: ${(e as Error).message}`);
      }
      this.engine = null;
    }
  }
}
