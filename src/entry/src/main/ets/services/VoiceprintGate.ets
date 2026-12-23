// 声纹门控：正式功能。按设置里的开关/阈值，对 ASR final 的音频做 1:N 声纹匹配。
// 模板由声纹页写入 Preferences（voiceprint_templates_v2，4 个距离槽位）；
// embedding 模型在独立 worker 里加载，避免阻塞主线程。
import worker, { ErrorEvent, MessageEvents } from '@ohos.worker';
import preferences from '@ohos.data.preferences';
import common from '@ohos.app.ability.common';
import { settingsStore } from './SettingsStore';

const STORE: string = 'jarvis_phone';
const KEY: string = 'voiceprint_templates_v2';
const SLOT_COUNT: number = 4;
const LABELS: string[] = ['近', '中', '远', '更远'];

export interface VoiceprintVerifyResult {
  passed: boolean;
  score: number;
  label: string;
}

interface PendingEmbed {
  resolve: (v: Float32Array) => void;
  reject: (e: Error) => void;
}

function cosine(a: Float32Array, b: Float32Array): number {
  const n: number = Math.min(a.length, b.length);
  let dot: number = 0;
  let na: number = 0;
  let nb: number = 0;
  for (let i = 0; i < n; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  if (na <= 0 || nb <= 0) {
    return 0;
  }
  return dot / Math.sqrt(na * nb);
}

class VoiceprintGate {
  private ctx: common.Context | null = null;
  private workerInstance: worker.ThreadWorker | null = null;
  private ready: boolean = false;
  private readyPromise: Promise<void> | null = null;
  private readyResolve: (() => void) | null = null;
  private readyReject: ((e: Error) => void) | null = null;
  private pending: PendingEmbed[] = [];

  init(ctx: common.Context): void {
    if (this.ctx === ctx) {
      return;
    }
    this.ctx = ctx;
    if (settingsStore.get().voiceprintEnabled) {
      this.ensureWorker().catch(() => {});
    }
  }

  enabled(): boolean {
    return settingsStore.get().voiceprintEnabled === true;
  }

  private onMessage(e: MessageEvents): void {
    const msgType: string = e.data['msgType'] as string;
    if (msgType === 'ready') {
      this.ready = true;
      if (this.readyResolve !== null) {
        this.readyResolve();
        this.readyResolve = null;
      }
      this.readyReject = null;
      return;
    }
    if (msgType === 'embedding') {
      const arr: number[] = e.data['embedding'] as number[];
      const item: PendingEmbed | undefined = this.pending.shift();
      if (!item) {
        return;
      }
      if (!arr || arr.length === 0) {
        item.reject(new Error('empty embedding'));
        return;
      }
      const v: Float32Array = new Float32Array(arr.length);
      for (let i = 0; i < arr.length; i++) {
        v[i] = arr[i];
      }
      item.resolve(v);
      return;
    }
    if (msgType === 'error') {
      const msg: string = e.data['message'] as string;
      this.fail(msg);
    }
  }

  private fail(msg: string): void {
    const err: Error = new Error(msg);
    this.ready = false;
    if (this.readyReject !== null) {
      this.readyReject(err);
      this.readyReject = null;
    }
    this.readyResolve = null;
    const workerRef = this.workerInstance;
    this.workerInstance = null;
    if (workerRef) {
      try { workerRef.terminate(); } catch (e) {}
    }
    while (this.pending.length > 0) {
      const item = this.pending.shift() as PendingEmbed;
      item.reject(err);
    }
  }

  private ensureWorker(): Promise<void> {
    if (this.ready && this.workerInstance) {
      return Promise.resolve();
    }
    if (this.readyPromise) {
      return this.readyPromise;
    }
    if (!this.ctx) {
      return Promise.reject(new Error('voiceprint gate 未初始化'));
    }
    try {
      const w = new worker.ThreadWorker('entry/ets/workers/VoiceprintWorker.ets', {
        name: 'vp-gate'
      });
      this.workerInstance = w;
      this.readyPromise = new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
        this.readyResolve = resolve;
        this.readyReject = reject;
      });
      w.onmessage = (e: MessageEvents) => {
        this.onMessage(e);
      };
      w.onerror = (e: ErrorEvent) => {
        this.fail(`worker: ${e.message}`);
      };
      w.postMessage({ msgType: 'init', context: this.ctx });
      return this.readyPromise;
    } catch (e) {
      this.readyPromise = null;
      return Promise.reject(e as Error);
    }
  }

  private async embed(samples: Float32Array): Promise<Float32Array> {
    await this.withTimeout(this.ensureWorker(), 6000, 'voiceprint init timeout');
    return await this.withTimeout(new Promise<Float32Array>((resolve: (v: Float32Array) => void,
      reject: (e: Error) => void) => {
      this.pending.push({ resolve: resolve, reject: reject });
      if (this.workerInstance) {
        this.workerInstance.postMessage({
          msgType: 'embed',
          samples: samples.buffer as ArrayBuffer,
          sampleRate: 16000
        });
      } else {
        const item = this.pending.shift();
        if (item) {
          item.reject(new Error('worker gone'));
        }
      }
    }), 4000, 'voiceprint embed timeout');
  }

  private async loadTemplates(): Promise<Float32Array[]> {
    const list: Float32Array[] = [];
    if (!this.ctx) {
      return list;
    }
    try {
      const prefs = await preferences.getPreferences(this.ctx, STORE);
      const raw = await prefs.get(KEY, '');
      if (typeof raw !== 'string' || raw.length === 0) {
        return list;
      }
      const arr: number[][] = JSON.parse(raw) as number[][];
      const n: number = Math.min(SLOT_COUNT, arr.length);
      for (let idx = 0; idx < n; idx++) {
        const row: number[] = arr[idx];
        if (row && row.length > 0) {
          const t: Float32Array = new Float32Array(row.length);
          for (let i = 0; i < row.length; i++) {
            t[i] = row[i];
          }
          list.push(t);
        }
      }
    } catch (e) {
      return list;
    }
    return list;
  }

  async verify(samples: Float32Array): Promise<VoiceprintVerifyResult> {
    const settings = settingsStore.get();
    if (!settings.voiceprintEnabled) {
      return { passed: true, score: -1, label: 'disabled' };
    }
    const templates: Float32Array[] = await this.loadTemplates();
    if (templates.length === 0) {
      return { passed: true, score: -1, label: 'no_template' };
    }
    try {
      const q: Float32Array = await this.embed(samples);
      let best: number = -1;
      let bestIdx: number = 0;
      for (let i = 0; i < templates.length; i++) {
        const s: number = cosine(q, templates[i]);
        if (s > best) {
          best = s;
          bestIdx = i;
        }
      }
      const threshold: number = typeof settings.voiceprintThreshold === 'number'
        ? settings.voiceprintThreshold : 0.6;
      const label: string = bestIdx < LABELS.length ? LABELS[bestIdx] : `#${bestIdx + 1}`;
      return { passed: best >= threshold, score: best, label: label };
    } catch (e) {
      // 模型异常/超时：放行，避免声纹故障让整个语音不可用；日志由调用方记录
      return { passed: true, score: -1, label: `error:${(e as Error).message}` };
    }
  }

  private withTimeout<T>(p: Promise<T>, ms: number, msg: string): Promise<T> {
    return new Promise<T>((resolve: (v: T) => void, reject: (e: Error) => void) => {
      let done: boolean = false;
      const timer: number = setTimeout(() => {
        if (!done) {
          done = true;
          reject(new Error(msg));
        }
      }, ms);
      p.then((v: T) => {
        if (!done) {
          done = true;
          clearTimeout(timer);
          resolve(v);
        }
      }).catch((e: Error) => {
        if (!done) {
          done = true;
          clearTimeout(timer);
          reject(e);
        }
      });
    });
  }
}

export const voiceprintGate: VoiceprintGate = new VoiceprintGate();
