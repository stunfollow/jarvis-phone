// 语音唤醒服务：本地 sherpa-onnx KWS，复用 AsrService 常驻采集的 PCM 帧。
// 待机时把 16k/mono/S16LE 转 float32 喂给 worker；命中后回调 VoicePipeline 进入聆听。
import worker, { ErrorEvent, MessageEvents } from '@ohos.worker';
import common from '@ohos.app.ability.common';
import util from '@ohos.util';
import { settingsStore } from './SettingsStore';

export const DEFAULT_WAKE_WORD: string = 'jarvis同学';
const SAMPLE_RATE: number = 16000;
const THRESHOLD: number = 0.25;

export type WakeLogFn = (tag: string, detail: string) => void;

// 读取 rawfile 里的汉字 ppinyin 表
export function loadWakePinyin(ctx: common.Context): Record<string, string> {
  try {
    const raw: Uint8Array = ctx.resourceManager.getRawFileContentSync('kws_pinyin.json');
    const text: string = util.TextDecoder.create('utf-8', { ignoreBOM: true }).decodeToString(raw);
    return JSON.parse(text) as Record<string, string>;
  } catch (e) {
    return {};
  }
}

// 读取 zh-en 模型自带的 CMU 发音词典（只用于英文单词 → ARPAbet 音素）
export function loadWakeEnPhone(ctx: common.Context): string {
  try {
    const raw: Uint8Array = ctx.resourceManager.getRawFileContentSync('kws/en.phone');
    return util.TextDecoder.create('utf-8', { ignoreBOM: true }).decodeToString(raw);
  } catch (e) {
    return '';
  }
}

function lookupEnWord(word: string, enPhoneText: string): string {
  if (!word || !enPhoneText) {
    return '';
  }
  const key: string = word.toUpperCase();
  const needle: string = '\n' + key + ' ';
  let idx: number = enPhoneText.indexOf(needle);
  let start: number = 0;
  if (idx >= 0) {
    start = idx + 1;
  } else if (enPhoneText.indexOf(key + ' ') === 0) {
    start = 0;
  } else {
    return '';
  }
  const end: number = enPhoneText.indexOf('\n', start);
  const line: string = end >= 0 ? enPhoneText.slice(start, end) : enPhoneText.slice(start);
  const sp: number = line.indexOf(' ');
  if (sp <= 0) {
    return '';
  }
  return line.slice(sp + 1).trim();
}

// 把唤醒词转成 KWS keyword tokens：中文查 ppinyin 表，英文单词查 en.phone 词典
export function buildWakeKeywordTokens(word: string, pinyin: Record<string, string>, enPhoneText: string): string {
  const trimmed: string = (word || '').trim();
  if (trimmed.length === 0) {
    return '';
  }
  const parts: string[] = [];
  let clean: string = '';
  let i: number = 0;
  while (i < trimmed.length) {
    const ch: string = trimmed.charAt(i);
    if (ch === ' ' || ch === '\t' || ch === '　' || ch === '-' || ch === '_') {
      i++;
      continue;
    }
    if (/[A-Za-z]/.test(ch)) {
      let w: string = '';
      while (i < trimmed.length && /[A-Za-z]/.test(trimmed.charAt(i))) {
        w += trimmed.charAt(i);
        i++;
      }
      const phones: string = lookupEnWord(w, enPhoneText);
      if (!phones) {
        return '';
      }
      const arr: string[] = phones.split(' ');
      for (let k = 0; k < arr.length; k++) {
        if (arr[k].length > 0) {
          parts.push(arr[k]);
        }
      }
      clean += w.toLowerCase();
    } else {
      const tok: string = pinyin[ch];
      if (!tok || tok.length === 0) {
        return '';
      }
      const arr: string[] = tok.split(' ');
      for (let k = 0; k < arr.length; k++) {
        if (arr[k].length > 0) {
          parts.push(arr[k]);
        }
      }
      clean += ch;
      i++;
    }
  }
  if (parts.length === 0) {
    return '';
  }
  return `${parts.join(' ')} @${clean}`;
}

class WakeWordService {
  private ctx: common.Context | null = null;
  private worker: worker.ThreadWorker | null = null;
  private pinyin: Record<string, string> = {};
  private enPhone: string = '';
  private mapsLoaded: boolean = false;
  private inited: boolean = false;
  private appliedWord: string = '';
  private enabled: boolean = false;
  private active: boolean = false;
  private ready: boolean = false;
  private hitCb: (kw: string) => void = (_kw: string) => {};
  private logFn: WakeLogFn = (_tag: string, _detail: string) => {};

  init(ctx: common.Context, log: WakeLogFn): void {
    this.logFn = log;
    if (this.inited) {
      return;
    }
    this.ctx = ctx;
    this.inited = true;
    try {
      this.pinyin = loadWakePinyin(ctx);
      this.enPhone = loadWakeEnPhone(ctx);
      this.mapsLoaded = true;
    } catch (e) {
      this.mapsLoaded = false;
      this.logFn('wake.map.error', (e as Error).message);
    }
    this.reload();
  }

  setOnHit(cb: (kw: string) => void): void {
    this.hitCb = cb;
  }

  // 设置改动后调用：同步开关与唤醒词；词变了就重建 worker
  reload(): void {
    if (!this.inited || !this.ctx) {
      return;
    }
    const s = settingsStore.get();
    const on: boolean = s.wakeWordEnabled !== false;
    const rawWord: string = (s.wakeWord || '').trim();
    const word: string = rawWord.length > 0 ? rawWord : DEFAULT_WAKE_WORD;
    this.enabled = on;
    if (!on) {
      this.active = false;
      return;
    }
    if (this.worker && this.appliedWord === word) {
      return;
    }
    if (!this.mapsLoaded) {
      this.logFn('wake.init.skip', 'maps not loaded');
      return;
    }
    const tokens: string = buildWakeKeywordTokens(word, this.pinyin, this.enPhone);
    if (tokens.length === 0) {
      this.logFn('wake.init.invalid', word);
      this.terminateWorker();
      this.appliedWord = '';
      return;
    }
    this.terminateWorker();
    this.appliedWord = word;
    this.ready = false;
    try {
      const w: worker.ThreadWorker = new worker.ThreadWorker('entry/ets/workers/KwsWorker.ets', {
        name: 'kws-main'
      });
      this.worker = w;
      w.onmessage = (e: MessageEvents) => {
        this.onWorkerMessage(e);
      };
      w.onerror = (e: ErrorEvent) => {
        this.ready = false;
        this.logFn('wake.worker.error', e.message || 'worker error');
      };
      w.postMessage({
        msgType: 'init',
        context: this.ctx,
        keyword: tokens,
        threshold: THRESHOLD
      });
      this.logFn('wake.init', `${word} tokens=${tokens}`);
    } catch (e) {
      this.worker = null;
      this.ready = false;
      this.logFn('wake.worker.start.error', (e as Error).message);
    }
  }

  private terminateWorker(): void {
    this.ready = false;
    const w: worker.ThreadWorker | null = this.worker;
    this.worker = null;
    if (w) {
      try {
        w.terminate();
      } catch (e) {
        // ignore
      }
    }
  }

  private onWorkerMessage(e: MessageEvents): void {
    const msgType: string = e.data['msgType'] as string;
    if (msgType === 'ready') {
      this.ready = true;
      this.logFn('wake.ready', this.appliedWord);
      return;
    }
    if (msgType === 'hit') {
      const kwRaw: string = e.data['keyword'] as string;
      const kw: string = kwRaw && kwRaw.length > 0 ? kwRaw : this.appliedWord;
      this.logFn('wake.detect', kw);
      try {
        this.hitCb(kw);
      } catch (err) {
        // ignore
      }
      return;
    }
    if (msgType === 'error') {
      this.logFn('wake.error', String(e.data['message'] || ''));
    }
  }

  // 语音管线状态切换：只有待机状态才真正喂音频
  setActive(active: boolean): void {
    const want: boolean = active && this.enabled;
    if (this.active === want) {
      return;
    }
    this.active = want;
    if (this.worker) {
      try {
        this.worker.postMessage({ msgType: 'reset' });
      } catch (e) {
        // ignore
      }
    }
    this.logFn('wake.active', want ? 'on' : 'off');
  }

  // 由 AsrService 常驻采集的 readData 回调喂原始 PCM（S16LE）
  feed(buffer: ArrayBuffer): void {
    if (!this.active || !this.enabled || !this.ready || !this.worker) {
      return;
    }
    if (buffer.byteLength < 2) {
      return;
    }
    const i16: Int16Array = new Int16Array(buffer);
    const f32: Float32Array = new Float32Array(i16.length);
    for (let i = 0; i < i16.length; i++) {
      f32[i] = i16[i] / 32768;
    }
    try {
      this.worker.postMessage({
        msgType: 'audio',
        samples: f32.buffer as ArrayBuffer,
        sampleRate: SAMPLE_RATE
      });
    } catch (e) {
      // 单帧失败不影响后续
    }
  }
}

export const wakeWordService: WakeWordService = new WakeWordService();
