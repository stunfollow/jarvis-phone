// 云端流式 ASR 客户端：豆包（火山 sauc）与千问（百炼 Qwen-Audio streaming）。
// 只负责 WebSocket 协议，不碰麦克风；麦克风仍由 AsrService 统一采集，
// 这样本地/云端共用同一套 AEC、路由和静音恢复逻辑。
import { webSocket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import util from '@ohos.util';
import { AsrCloudProvider } from '../model/AppSettings';

export type CloudLogFn = (tag: string, detail: string) => void;

export interface CloudAsrCallbacks {
  onPartial: (text: string) => void;
  onFinal: (text: string) => void;
  onError: (msg: string) => void;
  onReady: () => void;
}

interface DoubaoUtterance {
  text?: string;
  definite?: boolean;
}

interface DoubaoResult {
  text?: string;
  utterances?: DoubaoUtterance[];
}

interface DoubaoResponse {
  result?: DoubaoResult;
}

interface QwenSentence {
  text?: string;
  sentence_end?: boolean;
}

interface QwenOutput {
  sentence?: QwenSentence;
}

interface QwenPayload {
  output?: QwenOutput;
}

interface QwenEvent {
  header?: Record<string, Object>;
  payload?: QwenPayload;
}

function bytesToText(buf: Uint8Array): string {
  if (buf.length === 0) {
    return '';
  }
  return util.TextDecoder.create('utf-8', { ignoreBOM: true }).decodeToString(buf);
}

function textToBytes(s: string): Uint8Array {
  return new util.TextEncoder().encodeInto(s);
}

export class AsrCloudClient {
  private provider: AsrCloudProvider;
  private cb: CloudAsrCallbacks;
  private log: CloudLogFn;
  private ws: webSocket.WebSocket | null = null;
  private ready: boolean = false;
  private closed: boolean = false;
  private finalEmitted: boolean = false;
  private lastText: string = '';
  private pending: Uint8Array[] = [];
  private pendingBytes: number = 0;
  private taskId: string = '';
  private qwenFinal: string = '';
  private qwenCur: string = '';
  private startedResolve: (() => void) | null = null;
  private startedReject: ((e: Error) => void) | null = null;
  private startedPromise: Promise<void> | null = null;
  private openResolve: (() => void) | null = null;
  private openReject: ((e: Error) => void) | null = null;
  private openPromise: Promise<void> | null = null;
  private initResolve: (() => void) | null = null;
  private initReject: ((e: Error) => void) | null = null;
  private initPromise: Promise<void> | null = null;
  private finishedResolve: (() => void) | null = null;
  private finishedPromise: Promise<void> | null = null;
  private finalResolve: (() => void) | null = null;

  constructor(provider: AsrCloudProvider, cb: CloudAsrCallbacks, log: CloudLogFn) {
    this.provider = provider;
    this.cb = cb;
    this.log = log;
  }

  isReady(): boolean {
    return this.ready && !this.closed;
  }

  private isQwen(): boolean {
    return this.provider.kind === 'qwen';
  }

  private uuid(): string {
    return util.generateRandomUUID(false);
  }

  // ---------- 连接 ----------

  async connect(): Promise<void> {
    if (this.ws) {
      return;
    }
    this.closed = false;
    this.finalEmitted = false;
    this.lastText = '';
    this.qwenFinal = '';
    this.qwenCur = '';
    this.pending = [];
    this.pendingBytes = 0;
    this.taskId = this.uuid().replace(/-/g, '').slice(0, 32);
    const ws = webSocket.createWebSocket();
    this.ws = ws;
    this.openPromise = new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
      this.openResolve = resolve;
      this.openReject = reject;
    });
    ws.on('open', (err: BusinessError, _value: Object) => {
      if (err) {
        if (this.openReject !== null) {
          this.openReject(new Error(err.message));
          this.openReject = null;
        }
        this.fail(`open: ${err.message}`);
        return;
      }
      if (this.openResolve !== null) {
        this.openResolve();
        this.openResolve = null;
      }
      this.log('asr.cloud.open', `${this.provider.kind} ${this.provider.name}`);
    });
    ws.on('message', (err: BusinessError, value: string | ArrayBuffer) => {
      if (err) {
        this.fail(`message: ${err.message}`);
        return;
      }
      this.onMessage(value);
    });
    ws.on('close', (err: BusinessError, _value: webSocket.CloseResult) => {
      if (!this.closed) {
        this.log('asr.cloud.close', err ? err.message : 'closed');
      }
      this.closed = true;
      this.ready = false;
    });
    ws.on('error', (err: BusinessError) => {
      this.fail(`ws: ${err.message}`);
    });
    const headers: Record<string, string> = this.headers();
    try {
      const ok: boolean = await ws.connect(this.provider.endpoint, { header: headers });
      if (!ok) {
        throw new Error('WebSocket connect returned false');
      }
      // HarmonyOS 的 connect() 可能在 open 事件之前就 resolve；必须等 open 再发首包，
      // 否则 run-task/init 会在握手完成前被丢掉，服务端一直不回 task-started。
      await this.withTimeout(this.openPromise, 5000, 'open timeout');
      this.log('asr.cloud.connected', this.provider.endpoint);
      if (this.isQwen()) {
        this.startedPromise = new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
          this.startedResolve = resolve;
          this.startedReject = reject;
        });
        this.log('asr.cloud.send', 'run-task');
        await ws.send(this.qwenRunTask());
        await this.withTimeout(this.startedPromise, 10000, 'task-started timeout');
      } else {
        this.initPromise = new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
          this.initResolve = resolve;
          this.initReject = reject;
        });
        await ws.send(this.doubaoInit());
        // 等到服务端回第一包，确认鉴权和 init 都被接受，再开始送音频
        await this.withTimeout(this.initPromise, 3000, 'init ack timeout');
      }
      this.ready = true;
      this.flush();
      this.cb.onReady();
    } catch (e) {
      this.fail(`connect: ${(e as Error).message}`);
      throw e as Error;
    }
  }

  private headers(): Record<string, string> {
    if (this.isQwen()) {
      return {
        'Authorization': `bearer ${this.provider.apiKey}`,
        'user-agent': 'jarvis-phone'
      };
    }
    const h: Record<string, string> = {
      'X-Api-Key': this.provider.apiKey,
      'X-Api-Resource-Id': this.provider.resourceId || 'volc.seedasr.sauc.duration',
      'X-Api-Request-Id': this.uuid(),
      'X-Api-Sequence': '-1'
    };
    return h;
  }

  // ---------- 请求体 ----------

  private doubaoInit(): ArrayBuffer {
    const request: Record<string, Object> = {
      'model_name': this.provider.model || 'bigmodel',
      'enable_itn': true,
      'enable_punc': true,
      'enable_ddc': true,
      'show_utterances': true,
      'result_type': 'full',
      'end_window_size': 400
    };
    const hot: string = (this.provider.hotwords || '').trim();
    if (hot.length > 0) {
      // 豆包流式上下文的人名/术语提示；100 token 以内效果最好
      request['context'] = hot.replace(/[\n，,]+/g, ' ');
    }
    const body: Record<string, Object> = {
      'user': { 'uid': 'jarvis-phone' } as Record<string, Object>,
      'audio': {
        'format': 'pcm',
        'codec': 'raw',
        'rate': 16000,
        'bits': 16,
        'channel': 1
      } as Record<string, Object>,
      'request': request
    };
    return this.frame(1, 0, 1, 0, textToBytes(JSON.stringify(body)));
  }

  private qwenRunTask(): string {
    const params: Record<string, Object> = {
      'sample_rate': 16000,
      'format': 'pcm'
    };
    const vocab: Record<string, number> | null = this.vocabulary();
    if (vocab !== null) {
      params['vocabulary'] = vocab;
    }
    const body: Record<string, Object> = {
      'header': {
        'action': 'run-task',
        'task_id': this.taskId,
        'streaming': 'duplex'
      } as Record<string, Object>,
      'payload': {
        'task_group': 'audio',
        'task': 'asr',
        'function': 'recognition',
        'model': this.provider.model || 'qwen-audio-3.1-asr-flash-streaming',
        'parameters': params,
        'input': {} as Record<string, Object>
      } as Record<string, Object>
    };
    return JSON.stringify(body);
  }

  private qwenFinishTask(): string {
    const body: Record<string, Object> = {
      'header': {
        'action': 'finish-task',
        'task_id': this.taskId,
        'streaming': 'duplex'
      } as Record<string, Object>,
      'payload': {
        'input': {} as Record<string, Object>
      } as Record<string, Object>
    };
    return JSON.stringify(body);
  }

  private vocabulary(): Record<string, number> | null {
    const raw: string = (this.provider.hotwords || '').trim();
    if (raw.length === 0) {
      return null;
    }
    const out: Record<string, number> = {};
    const parts: string[] = raw.split(/[\n，,]+/);
    for (const p of parts) {
      const w: string = p.trim();
      if (w.length > 0) {
        // 4 字以上给更高权重；50 是官方“超级热词”，这里不默认拉满
        out[w] = w.length >= 4 ? 8 : 5;
      }
    }
    return out;
  }

  // ---------- 音频 ----------

  sendPcm(data: Uint8Array): void {
    if (this.closed || !this.ws) {
      return;
    }
    if (!this.ready) {
      // 连接/任务启动期间先缓存，最多 3 秒，避免开头丢字
      if (this.pendingBytes + data.length <= 96000) {
        this.pending.push(data.slice());
        this.pendingBytes += data.length;
      }
      return;
    }
    this.sendNow(data);
  }

  private flush(): void {
    const list: Uint8Array[] = this.pending;
    this.pending = [];
    this.pendingBytes = 0;
    for (const b of list) {
      this.sendNow(b);
    }
  }

  private sendNow(data: Uint8Array): void {
    if (!this.ws || data.length === 0) {
      return;
    }
    let packet: ArrayBuffer;
    if (this.isQwen()) {
      packet = data.slice().buffer as ArrayBuffer;
    } else {
      packet = this.frame(2, 0, 0, 0, data);
    }
    this.ws.send(packet).catch((e: Error) => {
      this.fail(`send: ${e.message}`);
    });
  }

  // ---------- 结束 ----------

  async finish(): Promise<void> {
    if (!this.ws || this.closed) {
      this.emitFinal(this.lastText);
      return;
    }
    this.finishedPromise = new Promise<void>((resolve: () => void) => {
      this.finishedResolve = resolve;
    });
    try {
      if (this.isQwen()) {
        await this.ws.send(this.qwenFinishTask());
        await this.withTimeout(this.finishedPromise, 2500, 'task-finished timeout');
      } else {
        await this.ws.send(this.frame(2, 2, 0, 0, new Uint8Array(0)));
        // 准确优先端点要等 15s 或负包后才出结果，给它更长的收尾时间
        const waitMs: number = this.provider.endpoint.indexOf('nostream') >= 0 ? 3000 : 900;
        await this.sleep(waitMs);
      }
    } catch (e) {
      this.log('asr.cloud.finish', (e as Error).message);
    }
    if (this.isQwen()) {
      this.emitFinal(this.qwenFinal + this.qwenCur);
    } else {
      this.emitFinal(this.lastText);
    }
    await this.close();
  }

  abort(): void {
    this.closed = true;
    this.ready = false;
    this.pending = [];
    this.pendingBytes = 0;
    const ws = this.ws;
    this.ws = null;
    if (ws) {
      ws.close().catch((_e: Error) => {});
    }
  }

  private async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.ready = false;
    const ws = this.ws;
    this.ws = null;
    if (ws) {
      try {
        await ws.close();
      } catch (e) {
        this.log('asr.cloud.close', (e as Error).message);
      }
    }
  }

  private emitFinal(text: string): void {
    if (this.finalEmitted) {
      return;
    }
    const t: string = (text || '').trim();
    if (t.length === 0) {
      return;
    }
    this.finalEmitted = true;
    this.cb.onFinal(t);
    if (this.finalResolve !== null) {
      this.finalResolve();
    }
  }

  private fail(msg: string): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.ready = false;
    this.log('asr.cloud.error', msg);
    const ws = this.ws;
    this.ws = null;
    if (ws) {
      ws.close().catch((_e: Error) => {});
    }
    if (this.openReject !== null) {
      this.openReject(new Error(msg));
      this.openReject = null;
    }
    if (this.startedReject !== null) {
      this.startedReject(new Error(msg));
      this.startedReject = null;
    }
    if (this.initReject !== null) {
      this.initReject(new Error(msg));
      this.initReject = null;
    }
    this.cb.onError(msg);
  }

  // ---------- 收包 ----------

  private onMessage(value: string | ArrayBuffer): void {
    if (this.closed) {
      return;
    }
    if (typeof value === 'string') {
      this.onJson(value);
      return;
    }
    // 千问的事件是 JSON 文本；部分系统/版本会把文本帧也回调成 ArrayBuffer，
    // 这里先按 UTF-8 解一次，确认是 JSON 事件再走事件解析，否则才按豆包二进制头解析。
    if (this.isQwen()) {
      const u: Uint8Array = new Uint8Array(value);
      const s: string = bytesToText(u);
      if (s.length > 0 && s.charAt(0) === '{') {
        this.onJson(s);
        return;
      }
      this.log('asr.cloud.raw', `len=${u.length} head=${u.length > 3 ? `${u[0]},${u[1]},${u[2]},${u[3]}` : ''} text=${s.slice(0, 80)}`);
    }
    this.onBinary(value);
  }

  private onBinary(data: ArrayBuffer): void {
    const b: Uint8Array = new Uint8Array(data);
    if (b.length < 4) {
      return;
    }
    const hsize: number = b[0] & 0x0f;
    const mtype: number = b[1] >> 4;
    const flags: number = b[1] & 0x0f;
    const comp: number = b[2] & 0x0f;
    let pos: number = hsize * 4;
    if ((flags & 0x01) !== 0) {
      pos += 4;
    }
    if (b.length < pos + 4) {
      return;
    }
    const size: number = ((b[pos] << 24) | (b[pos + 1] << 16) | (b[pos + 2] << 8) | b[pos + 3]) >>> 0;
    pos += 4;
    if (size <= 0 || b.length < pos + size) {
      return;
    }
    if (mtype === 15) {
      this.fail(`server error: ${bytesToText(b.slice(pos, pos + size))}`);
      return;
    }
    if (comp !== 0) {
      this.fail(`unsupported compression ${comp}`);
      return;
    }
    this.onJson(bytesToText(b.slice(pos, pos + size)));
  }

  private onJson(text: string): void {
    if (text.length === 0) {
      return;
    }
    if (this.isQwen()) {
      this.onQwenEvent(text);
    } else {
      this.onDoubaoEvent(text);
    }
  }

  private onDoubaoEvent(text: string): void {
    let obj: DoubaoResponse;
    try {
      obj = JSON.parse(text) as DoubaoResponse;
    } catch (e) {
      this.log('asr.cloud.json', text.slice(0, 120));
      return;
    }
    if (this.initResolve !== null) {
      this.initResolve();
      this.initResolve = null;
    }
    const result: DoubaoResult | undefined = obj.result;
    if (!result) {
      return;
    }
    let t: string = result.text || '';
    let definite: boolean = false;
    const us: DoubaoUtterance[] | undefined = result.utterances;
    if (us && us.length > 0) {
      let all: boolean = true;
      if (t.length === 0) {
        for (const u of us) {
          t += u.text || '';
        }
      }
      for (const u of us) {
        if (u.definite !== true) {
          all = false;
        }
      }
      definite = all;
    }
    if (t.length > 0 && t !== this.lastText) {
      this.lastText = t;
      this.cb.onPartial(t);
    }
    if (definite) {
      this.emitFinal(this.lastText);
    }
  }

  private onQwenEvent(text: string): void {
    let obj: QwenEvent;
    try {
      obj = JSON.parse(text) as QwenEvent;
    } catch (e) {
      this.log('asr.cloud.json', text.slice(0, 120));
      return;
    }
    const header: Record<string, Object> | undefined = obj.header;
    const event: string = header && typeof header['event'] === 'string' ? header['event'] as string : '';
    if (event === 'task-started') {
      this.log('asr.cloud.started', this.provider.model);
      if (this.startedResolve !== null) {
        this.startedResolve();
        this.startedResolve = null;
      }
      return;
    }
    if (event === 'task-failed') {
      const msg: string = header && typeof header['error_message'] === 'string'
        ? header['error_message'] as string : 'task-failed';
      this.fail(msg);
      return;
    }
    if (event === 'task-finished') {
      this.emitFinal(this.qwenFinal + this.qwenCur);
      if (this.finishedResolve !== null) {
        this.finishedResolve();
        this.finishedResolve = null;
      }
      return;
    }
    if (event !== 'result-generated') {
      this.log('asr.cloud.event', event || text.slice(0, 80));
      return;
    }
    const payload: QwenPayload | undefined = obj.payload;
    const output: QwenOutput | undefined = payload ? payload.output : undefined;
    const sentence: QwenSentence | undefined = output ? output.sentence : undefined;
    if (!sentence) {
      return;
    }
    const t: string = sentence.text || '';
    const end: boolean = sentence.sentence_end === true;
    if (end) {
      if (t.length > 0) {
        this.qwenFinal += t;
      }
      this.qwenCur = '';
    } else {
      this.qwenCur = t;
    }
    const shown: string = this.qwenFinal + this.qwenCur;
    if (shown.length > 0) {
      this.cb.onPartial(shown);
    }
  }

  // ---------- 工具 ----------

  private frame(mtype: number, flags: number, ser: number, comp: number, payload: Uint8Array): ArrayBuffer {
    const out: Uint8Array = new Uint8Array(8 + payload.length);
    out[0] = 0x11;
    out[1] = ((mtype & 0x0f) << 4) | (flags & 0x0f);
    out[2] = ((ser & 0x0f) << 4) | (comp & 0x0f);
    out[3] = 0;
    const n: number = payload.length;
    out[4] = (n >>> 24) & 0xff;
    out[5] = (n >>> 16) & 0xff;
    out[6] = (n >>> 8) & 0xff;
    out[7] = n & 0xff;
    out.set(payload, 8);
    return out.buffer as ArrayBuffer;
  }

  private sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  private async withTimeout(p: Promise<void>, ms: number, msg: string): Promise<void> {
    let timer: number = -1;
    const timeout: Promise<void> = new Promise<void>((_resolve: () => void, reject: (e: Error) => void) => {
      timer = setTimeout(() => {
        reject(new Error(msg));
      }, ms);
    });
    try {
      await Promise.race([p, timeout]);
    } finally {
      if (timer >= 0) {
        clearTimeout(timer);
      }
    }
  }
}
