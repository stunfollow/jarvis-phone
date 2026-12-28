// Core Speech Kit 语音合成，带串行队列。
// 流式回答按句入队，一句播完再播下一句；队列空闲时回调 onIdle。
import { textToSpeech } from '@kit.CoreSpeechKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { settingsStore } from './SettingsStore';

export type LogFn = (tag: string, detail: string) => void;

interface SpeechItem {
  text: string;
  background: boolean;
}

export class TtsService {
  private engine: textToSpeech.TextToSpeechEngine | null = null;
  private log: LogFn;
  private queue: SpeechItem[] = [];
  private busy: boolean = false;
  private seq: number = 0;
  private idleCb: () => void = () => {};
  private background: boolean = false;
  private creating: boolean = false;
  // 引擎代际：销毁/重建后旧引擎迟到的回调一律忽略
  private engineGen: number = 0;
  // 试听时临时指定的音色（设置还没保存也能生效）
  private personOverride: number = 0;
  // 正在试听：播完要把临时音色复位并回收试听引擎
  private previewing: boolean = false;
  // 当前正在播的句子：语音打断时用它和识别结果做比对，判断是不是自己的回声
  private current: string = '';
  // 最近播过的文字（滚动窗口），处理「回声跨句」的情况
  private recent: string = '';

  constructor(log: LogFn) {
    this.log = log;
  }

  setOnIdle(cb: () => void): void {
    this.idleCb = cb;
  }

  isSpeaking(): boolean {
    return this.busy || this.queue.length > 0;
  }

  // 当前正在播的句子（没有在播时为空）
  currentText(): string {
    return this.current;
  }

  // 最近播过的内容（约最后 300 字）：回声可能跨了两句话，比对时需要这个窗口
  recentText(): string {
    return this.recent;
  }

  private async ensureEngine(): Promise<void> {
    if (this.engine) {
      return;
    }
    let person = 13;
    try {
      const p = this.personOverride > 0 ? this.personOverride : settingsStore.get().ttsPerson;
      if (p && p > 0) {
        person = p;
      }
    } catch (e) {
      // 设置还没读出来就用默认音色
    }
    // 英文音色要用 en-US 建引擎，其它用 zh-CN
    let language: string = person === 8 ? 'en-US' : 'zh-CN';
    this.log('tts.engine', `createEngine person=${person} lang=${language} …`);
    try {
      this.engine = await textToSpeech.createEngine({
        language: language,
        person: person,
        online: 1
      });
    } catch (e) {
      // 设备不支持这个音色：退回默认女声，别让整段播报丢掉
      this.log('tts.engine.fallback', `${(e as Error).message}`);
      person = 13;
      language = 'zh-CN';
      this.engine = await textToSpeech.createEngine({
        language: language,
        person: person,
        online: 1
      });
    }
    const myGen: number = this.engineGen;
    this.engine.setListener({
      onStart: (requestId: string, response: textToSpeech.StartResponse) => {
        if (myGen !== this.engineGen) { return; }
        this.log('tts.start', `${requestId} ${response.audioType}/${response.sampleRate}`);
      },
      onComplete: (requestId: string, response: textToSpeech.CompleteResponse) => {
        if (myGen !== this.engineGen) { return; }
        this.log('tts.complete', `${requestId} type=${response.type}`);
        // 只要引擎回调「本轮完成」就清忙态并继续队列：车机/蓝牙路由下 type 不一定是 1，
        // 卡在 busy 会让状态永远停在 speaking，后续语音不再被处理
        this.current = '';
        this.busy = false;
        this.pump();
      },
      onStop: (requestId: string, response: textToSpeech.StopResponse) => {
        if (myGen !== this.engineGen) { return; }
        this.log('tts.stop', `${requestId} type=${response.type}`);
        this.current = '';
        this.busy = false;
        this.pump();
      },
      onError: (requestId: string, errorCode: number, errorMessage: string) => {
        if (myGen !== this.engineGen) { return; }
        this.log('tts.error', `${requestId} ${errorCode} ${errorMessage}`);
        this.current = '';
        this.busy = false;
        this.pump();
      }
    });
  }

  // 入队一句。background=true 时允许后台播放（需要 audioPlayback 长时任务）
  enqueue(text: string, background: boolean = false): void {
    const t = text.trim();
    if (!t) {
      return;
    }
    // 新一轮回答的第一句：清掉上一轮的回声窗口，避免误伤用户的新话
    if (!this.busy && this.queue.length === 0) {
      this.recent = '';
    }
    this.queue.push({ text: t, background: background });
    this.log('tts.enqueue', t);
    this.pump();
  }

  // 一次性播报，保留给验证页
  async speak(text: string, background: boolean): Promise<string> {
    await this.ensureEngine();
    this.enqueue(text, background);
    return `r${Date.now()}`;
  }

  private pump(): void {
    if (this.busy) {
      return;
    }
    if (this.queue.length === 0) {
      this.current = '';
      // 试听结束：临时音色复位，并回收试听引擎（系统最多 3 个实例，泄漏会让后续播报全部失败）
      if (this.previewing) {
        this.previewing = false;
        this.personOverride = 0;
        this.dropEngine();
      }
      this.idleCb();
      return;
    }
    if (!this.engine) {
      // 引擎还没建：懒加载一次，建好再继续播（以前这里直接 return，句子就丢了）
      if (this.creating) {
        return;
      }
      this.creating = true;
      this.ensureEngine().then(() => {
        this.creating = false;
        this.pump();
      }).catch((e: Error) => {
        this.creating = false;
        this.log('tts.error', `createEngine failed: ${e.message}`);
        this.queue = [];
        this.idleCb();
      });
      return;
    }
    const item = this.queue.shift() as SpeechItem;
    this.busy = true;
    this.current = item.text;
    // 回声比对/剥离需要覆盖整段回复，窗口太小会导致长回复后半段回声漏判
    this.recent = (this.recent + ' ' + item.text).slice(-1200);
    this.background = item.background;
    this.seq += 1;
    const requestId = `r${Date.now()}${this.seq}`;
    try {
      this.engine.speak(item.text, {
        requestId: requestId,
        extraParams: {
          'style': 'interaction-broadcast',
          'locate': 'CN',
          'isBackStage': item.background
        }
      });
    } catch (e) {
      this.log('tts.error', (e as Error).message);
      this.busy = false;
    }
  }

  // 试听音色：清空队列，播一句示例
  async preview(text: string): Promise<void> {
    this.queue = [];
    this.busy = false;
    this.recreateEngine();
    this.enqueue(text, false);
  }

  // 试听模板：先停掉当前播放，按指定音色重建引擎再播
  previewWithVoice(text: string, person: number): void {
    this.personOverride = person;
    this.previewing = true;
    this.stopAll();
    // 丢引用前先 shutdown，否则引擎实例一直占着额度
    this.dropEngine();
    this.enqueue(text, false);
  }

  // 男声(21)/英文(8) 首次使用要先下载音色模型；已下载会返回 1002300010
  async prepareVoice(person: number): Promise<string> {
    if (person === 13 || person === 0) {
      return '';
    }
    try {
      const voices: textToSpeech.VoiceInfo[] = await textToSpeech.listVoices({
        requestId: `q${Date.now()}`,
        online: 1
      });
      let hit: textToSpeech.VoiceInfo | null = null;
      for (const v of voices) {
        if (v.person === person) {
          hit = v;
          break;
        }
      }
      const language: string = hit ? hit.language : (person === 8 ? 'en-US' : 'zh-CN');
      const style: string = hit ? hit.style : 'interaction-broadcast';
      await this.downloadVoice(language, person, style);
      return '';
    } catch (e) {
      return (e as Error).message;
    }
  }

  private downloadVoice(language: string, person: number, style: string): Promise<void> {
    return new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
      // 用户取消/下载卡住时不能让 Promise 永远不返回
      let settled: boolean = false;
      const finish = (ok: boolean, msg: string): void => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimeout(timer);
        if (ok) {
          resolve();
        } else {
          reject(new Error(msg));
        }
      };
      const timer = setTimeout(() => {
        finish(false, '音色下载超时或已取消');
      }, 20000);
      textToSpeech.downloadVoice({
        requestId: `d${Date.now()}`,
        language: language,
        person: person,
        style: style
      }, (err: BusinessError, resp: textToSpeech.DownloadResponse) => {
        if (err && err.code) {
          // 1002300010：已经下载过
          if (err.code === 1002300010) {
            finish(true, '');
            return;
          }
          this.log('tts.download.error', `${err.code} ${err.message}`);
          finish(false, `${err.code} ${err.message}`);
          return;
        }
        resp.on('complete', () => {
          this.log('tts.download', `person=${person} 完成`);
          finish(true, '');
        });
        resp.on('error', (e: BusinessError) => {
          this.log('tts.download.error', `${e.code} ${e.message}`);
          finish(false, `${e.code} ${e.message}`);
        });
        resp.on('cancel', () => {
          this.log('tts.download', `person=${person} 已取消`);
          finish(false, '已取消下载');
        });
      });
    });
  }

  // 换音色后要重建引擎
  recreateEngine(): void {
    this.stopAll();
    this.dropEngine();
  }

  // 回收引擎（先 shutdown 再丢引用，避免占满系统的引擎实例额度）
  private dropEngine(): void {
    this.engineGen++;
    const old = this.engine;
    this.engine = null;
    if (old) {
      try {
        old.shutdown();
      } catch (e) {
        // ignore
      }
    }
  }

  // 语音打断：立即停掉当前播报并销毁引擎，不等旧音频自然播完；
  // 下一条新答案入队时会懒加载重建引擎。
  abortPlayback(): void {
    this.queue = [];
    this.busy = false;
    this.current = '';
    this.recent = '';
    if (this.engine) {
      try {
        this.engine.stop();
      } catch (e) {
        // ignore
      }
    }
    this.dropEngine();
    this.idleCb();
  }

  // 立即停止并清空队列（用户插话/退出时）
  stopAll(): void {
    this.queue = [];
    this.busy = false;
    this.current = '';
    if (this.engine) {
      try {
        this.engine.stop();
      } catch (e) {
        // ignore
      }
    }
    this.idleCb();
  }

  destroy(): void {
    this.queue = [];
    this.busy = false;
    this.previewing = false;
    this.personOverride = 0;
    this.dropEngine();
  }
}
