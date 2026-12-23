// 手表桥接（手机侧）：Wear Engine P2P 服务端。
// M2：手表音频流 → 手机 ASR → 手机 TTS，状态/识别/回复实时推回手表。
import { wearEngine } from '@kit.WearEngine';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { voicePipeline, WatchSink, WatchAgentInfo } from './VoicePipeline';

const TAG: string = 'WatchBridge';

// 对端：手表 jarvis-watch（P2P 路由使用签名 profile 的 app-identifier）
const WATCH_BUNDLE: string = 'com.ronnie.jarviswatch';
const WATCH_APP_ID: string = 'REPLACE_WITH_YOUR_WATCH_APP_ID';

const MAX_MESSAGE_BYTES: number = 4096;

interface BridgeMessage {
  v?: number;
  type: string;
  device?: string;
  bundle?: string;
  seq?: number;
  ts?: number;
  state?: string;
  agent?: string;
  topic?: string;
  message?: string;
  code?: string;
  text?: string;
  pcm?: string;
  sampleRate?: number;
  channels?: number;
  format?: string;
  reason?: string;
  count?: number;
  uttId?: number;
  key?: string;
  current?: string;
  agents?: WatchAgentInfo[];
}

type BridgeSendFn = (msg: BridgeMessage) => Promise<boolean>;

// VoicePipeline 的回调出口 → P2P 推给手表
class WatchSinkImpl implements WatchSink {
  private sendFn: BridgeSendFn;

  constructor(sendFn: BridgeSendFn) {
    this.sendFn = sendFn;
  }

  onStatus(state: string): void {
    this.sendFn({
      v: 1,
      type: 'status',
      state: state,
      agent: voicePipeline.getWatchAgentLabel(),
      topic: AppStorage.get<string>('convTitle') ?? '',
      ts: Date.now()
    });
  }

  onPartial(text: string): void {
    this.sendFn({ v: 1, type: 'asrPartial', text: text, ts: Date.now() });
  }

  onUser(text: string): void {
    this.sendFn({ v: 1, type: 'asrFinal', text: text, ts: Date.now() });
  }

  onReply(text: string, done: boolean): void {
    this.sendFn({ v: 1, type: done ? 'replyDone' : 'reply', text: text, ts: Date.now() });
  }

  onError(message: string): void {
    this.sendFn({ v: 1, type: 'error', message: message, ts: Date.now() });
  }
}

class WatchBridge {
  private ctx: common.UIAbilityContext | null = null;
  private deviceClient: wearEngine.DeviceClient | null = null;
  private p2pClient: wearEngine.P2pClient | null = null;
  private device: wearEngine.Device | null = null;
  private appParam: wearEngine.P2pAppParam | null = null;
  private encoder: util.TextEncoder = new util.TextEncoder();
  private decoder: util.TextDecoder = new util.TextDecoder();
  private b64: util.Base64Helper = new util.Base64Helper();

  private started: boolean = false;
  private registered: boolean = false;
  private connecting: boolean = false;
  private retryTimer: number = -1;

  // 控制消息串行执行
  private ctrlChain: Promise<void> = Promise.resolve();
  // 手表音频按 uttId + seq 重排后再喂 ASR（并发发送可能乱序到达）
  private audioReady: boolean = false;
  private audioGen: number = 0;
  private curUttId: number = 0;
  private nextSeq: number = 0;
  private chunkMap: Map<number, Uint8Array> = new Map();
  private endPending: boolean = false;
  private endUttId: number = 0;
  private endCount: number = -1;
  private endTimer: number = -1;

  private msgCallback: Callback<wearEngine.P2pMessage> = (message: wearEngine.P2pMessage) => {
    this.handleMessage(message);
  };

  private sink: WatchSink = new WatchSinkImpl((msg: BridgeMessage) => this.send(msg));

  start(context: common.UIAbilityContext): void {
    if (this.started) {
      hilog.info(0x0000, TAG, 'start ignored: already started');
      return;
    }
    this.started = true;
    this.ctx = context;
    try {
      this.deviceClient = wearEngine.getDeviceClient(context);
      this.p2pClient = wearEngine.getP2pClient(context);
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0000, TAG, 'getClient failed code=%{public}d msg=%{public}s',
        err.code ?? -1, err.message ?? '');
      return;
    }
    this.appParam = {
      remoteApp: {
        bundleName: WATCH_BUNDLE,
        fingerprint: WATCH_APP_ID
      }
    };
    voicePipeline.setWatchSink(this.sink);
    hilog.info(0x0000, TAG, 'start');
    this.connect();
  }

  ensureStarted(context: common.UIAbilityContext): void {
    if (!this.started) {
      this.start(context);
      return;
    }
    if (!this.registered && !this.connecting) {
      this.connect();
    }
  }

  stop(): void {
    this.started = false;
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
    this.unregisterReceiver();
    this.registered = false;
    this.device = null;
    this.resetAudioState();
    voicePipeline.setWatchSink(null);
  }

  private async connect(): Promise<void> {
    if (this.connecting || !this.deviceClient || !this.p2pClient || !this.appParam) {
      return;
    }
    this.connecting = true;
    await this.unregisterReceiver();

    try {
      const devices: wearEngine.Device[] = await this.deviceClient.getConnectedDevices();
      hilog.info(0x0000, TAG, 'devices count=%{public}d', devices.length);
      if (devices.length === 0) {
        hilog.info(0x0000, TAG, 'no connected watch');
        this.scheduleRetry();
        return;
      }
      this.device = devices[0];
      hilog.info(0x0000, TAG, 'device randomId=%{public}s', this.device.randomId);

      await this.p2pClient.registerMessageReceiver(this.device.randomId, this.appParam, this.msgCallback);
      this.registered = true;
      hilog.info(0x0000, TAG, 'registerMessageReceiver ok');
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(0x0000, TAG, 'connect failed code=%{public}d msg=%{public}s',
        err.code ?? -1, err.message ?? '');
      this.registered = false;
      this.scheduleRetry();
    } finally {
      this.connecting = false;
    }
  }

  private scheduleRetry(): void {
    if (!this.started || this.retryTimer >= 0) {
      return;
    }
    this.retryTimer = setTimeout(() => {
      this.retryTimer = -1;
      if (this.started && !this.registered) {
        this.connect();
      }
    }, 5000);
  }

  private async unregisterReceiver(): Promise<void> {
    if (!this.registered || !this.p2pClient || !this.device || !this.appParam) {
      return;
    }
    const id: string = this.device.randomId;
    this.registered = false;
    try {
      await this.p2pClient.unregisterMessageReceiver(id, this.appParam, this.msgCallback);
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(0x0000, TAG, 'unregister failed code=%{public}d msg=%{public}s',
        err.code ?? -1, err.message ?? '');
    }
  }

  async send(msg: BridgeMessage): Promise<boolean> {
    if (!this.p2pClient || !this.device || !this.appParam) {
      return false;
    }
    const text: string = JSON.stringify(msg);
    const content: Uint8Array = this.encoder.encodeInto(text);
    if (content.byteLength >= MAX_MESSAGE_BYTES) {
      hilog.error(0x0000, TAG, 'send rejected: too large bytes=%{public}d type=%{public}s',
        content.byteLength, msg.type);
      return false;
    }
    try {
      const result: wearEngine.P2pResult = await this.p2pClient.sendMessage(
        this.device.randomId, this.appParam, { content: content });
      if (result.code === wearEngine.P2pResultCode.COMMUNICATION_SUCCESS) {
        return true;
      }
      hilog.warn(0x0000, TAG, 'send result code=%{public}d type=%{public}s', result.code ?? -1, msg.type);
      return false;
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0000, TAG, 'send error code=%{public}d msg=%{public}s type=%{public}s',
        err.code ?? -1, err.message ?? '', msg.type);
      return false;
    }
  }

  private enqueueCtrl(task: () => Promise<void>): void {
    this.ctrlChain = this.ctrlChain.then(() => task()).catch((e: Error) => {
      hilog.error(0x0000, TAG, 'ctrl error %{public}s', e.message);
      this.send({ v: 1, type: 'error', message: e.message, ts: Date.now() });
    });
  }

  private async ensureVoiceReady(): Promise<void> {
    if (!voicePipeline.isReady() && this.ctx) {
      hilog.info(0x0000, TAG, 'voicePipeline not ready, init now');
      await voicePipeline.init(this.ctx);
    }
  }

  private sendAgents(): void {
    if (!voicePipeline.isReady()) {
      this.send({ v: 1, type: 'agents', agents: [], current: '', ts: Date.now() });
      return;
    }
    const list: WatchAgentInfo[] = voicePipeline.getWatchAgents();
    this.send({
      v: 1,
      type: 'agents',
      agents: list,
      current: voicePipeline.getWatchAgentKey(),
      agent: voicePipeline.getWatchAgentLabel(),
      topic: AppStorage.get<string>('convTitle') ?? '',
      ts: Date.now()
    });
  }

  private resetAudioState(): void {
    this.audioGen++;
    this.audioReady = false;
    this.curUttId = 0;
    this.nextSeq = 0;
    this.chunkMap.clear();
    this.endPending = false;
    this.endUttId = 0;
    this.endCount = -1;
    if (this.endTimer >= 0) {
      clearTimeout(this.endTimer);
      this.endTimer = -1;
    }
  }

  private handleMessage(message: wearEngine.P2pMessage): void {
    let text: string = '';
    try {
      text = this.decoder.decodeToString(message.content);
    } catch (e) {
      hilog.error(0x0000, TAG, 'decode failed');
      return;
    }
    let msg: BridgeMessage | null = null;
    try {
      msg = JSON.parse(text) as BridgeMessage;
    } catch (e) {
      hilog.warn(0x0000, TAG, 'recv invalid json');
      return;
    }
    if (!msg) {
      return;
    }
    // audioChunk 很频繁，不逐条打日志
    if (msg.type !== 'audioChunk') {
      hilog.info(0x0000, TAG, 'recv %{public}s', text);
    }

    if (msg.type === 'hello') {
      this.send({
        v: 1,
        type: 'welcome',
        device: 'phone',
        bundle: 'com.ronnie.jarvisphone',
        agent: voicePipeline.isReady() ? voicePipeline.getWatchAgentLabel() : '',
        topic: AppStorage.get<string>('convTitle') ?? '',
        ts: Date.now()
      });
    } else if (msg.type === 'ping') {
      this.send({
        v: 1,
        type: 'pong',
        seq: msg.seq ?? 0,
        ts: Date.now()
      });
    } else if (msg.type === 'sessionStart') {
      this.enqueueCtrl(async () => {
        await this.ensureVoiceReady();
        await voicePipeline.watchSessionStart();
      });
    } else if (msg.type === 'listAgents') {
      this.enqueueCtrl(async () => {
        await this.ensureVoiceReady();
        this.sendAgents();
      });
    } else if (msg.type === 'switchAgent') {
      const key: string = msg.key ?? '';
      this.enqueueCtrl(async () => {
        await this.ensureVoiceReady();
        await voicePipeline.selectWatchAgent(key);
        this.sendAgents();
      });
    } else if (msg.type === 'audioStart') {
      this.onAudioStart(msg);
    } else if (msg.type === 'audioChunk') {
      this.onAudioChunk(msg);
    } else if (msg.type === 'audioEnd') {
      this.onAudioEnd(msg);
    } else if (msg.type === 'esc') {
      this.resetAudioState();
      this.enqueueCtrl(async () => {
        await this.ensureVoiceReady();
        voicePipeline.watchEsc();
      });
    } else if (msg.type === 'sessionEnd') {
      this.resetAudioState();
      this.enqueueCtrl(async () => {
        voicePipeline.watchSessionEnd();
      });
    }
  }

  private onAudioStart(msg: BridgeMessage): void {
    const uid: number = msg.uttId ?? 0;
    if (this.curUttId !== uid) {
      this.curUttId = uid;
      this.nextSeq = 0;
      this.chunkMap.clear();
    }
    this.endPending = false;
    if (this.endTimer >= 0) {
      clearTimeout(this.endTimer);
      this.endTimer = -1;
    }
    this.audioReady = false;
    const gen: number = ++this.audioGen;
    this.enqueueCtrl(async () => {
      if (gen !== this.audioGen) {
        return;
      }
      await this.ensureVoiceReady();
      await voicePipeline.watchAudioStart();
      if (gen !== this.audioGen) {
        return;
      }
      this.audioReady = true;
      this.tryFlushChunks();
    });
  }

  private onAudioChunk(msg: BridgeMessage): void {
    if (!msg.pcm || msg.pcm.length === 0) {
      return;
    }
    const uid: number = msg.uttId ?? 0;
    if (this.curUttId === 0) {
      this.curUttId = uid;
      this.nextSeq = 0;
    } else if (uid !== this.curUttId) {
      // 上一句还在路上的迟到分片
      return;
    }
    const seq: number = msg.seq ?? 0;
    let data: Uint8Array;
    try {
      data = this.b64.decodeSync(msg.pcm);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'pcm decode failed');
      return;
    }
    if (seq >= this.nextSeq && !this.chunkMap.has(seq)) {
      this.chunkMap.set(seq, data);
    }
    this.tryFlushChunks();
  }

  private tryFlushChunks(): void {
    if (!this.audioReady) {
      return;
    }
    let d: Uint8Array | undefined = this.chunkMap.get(this.nextSeq);
    while (d !== undefined) {
      this.chunkMap.delete(this.nextSeq);
      this.nextSeq++;
      voicePipeline.watchAudioChunk(d);
      d = this.chunkMap.get(this.nextSeq);
    }
    this.tryEnd();
  }

  private onAudioEnd(msg: BridgeMessage): void {
    const uid: number = msg.uttId ?? 0;
    this.endUttId = uid;
    this.endCount = msg.count ?? -1;
    this.endPending = true;
    // 兜底：分片丢了也要在 1.5 秒后收尾
    if (this.endTimer >= 0) {
      clearTimeout(this.endTimer);
    }
    this.endTimer = setTimeout(() => {
      this.endTimer = -1;
      this.forceEnd();
    }, 1500);
    this.enqueueCtrl(async () => {
      this.tryEnd();
    });
  }

  private tryEnd(): void {
    if (!this.endPending || !this.audioReady) {
      return;
    }
    if (this.endUttId !== 0 && this.endUttId !== this.curUttId) {
      this.endPending = false;
      return;
    }
    if (this.endCount >= 0 && this.nextSeq < this.endCount) {
      return;
    }
    this.finishAudio();
  }

  private forceEnd(): void {
    if (!this.endPending) {
      return;
    }
    this.finishAudio();
  }

  private finishAudio(): void {
    this.endPending = false;
    if (this.endTimer >= 0) {
      clearTimeout(this.endTimer);
      this.endTimer = -1;
    }
    this.enqueueCtrl(async () => {
      voicePipeline.watchAudioEnd();
    });
  }
}

export const watchBridge: WatchBridge = new WatchBridge();
