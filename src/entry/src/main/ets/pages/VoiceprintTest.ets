// 声纹识别最小验证页（实验）：只做「分距离录入主人声纹」和「相似度测试」，
// 不接入 VoicePipeline / ASR 主流程。近/中/远各自独立录音、独立重录。
import router from '@ohos.router';
import worker, { ErrorEvent, MessageEvents } from '@ohos.worker';
import { audio } from '@kit.AudioKit';
import preferences from '@ohos.data.preferences';
import common from '@ohos.app.ability.common';
import { voicePipeline } from '../services/VoicePipeline';
import { settingsStore } from '../services/SettingsStore';

const STORE: string = 'jarvis_phone';
const KEY: string = 'voiceprint_templates_v2';
const SAMPLE_RATE: number = 16000;
// 最长录 8 秒；检测到有效语音 + 尾部静音后自动停，首尾静音自动裁掉
const MAX_RECORD_SECONDS: number = 8;
const ENROLL_MIN_VOICED: number = 2.0;
const TEST_MIN_VOICED: number = 0.8;
const VOICE_RMS: number = 280;
const TRIM_ABS: number = 150;
const SILENCE_STOP_SECONDS: number = 0.9;
const DIST_LABELS: string[] = [
  '近（10–20cm）', '中（30–50cm）', '远（80cm 以上）', '更远（1.5m 以上）'
];
const SLOT_COUNT: number = 4;
const THRESHOLD_OPTIONS: string[] = ['0.40', '0.50', '0.60', '0.70'];
// 每个距离一个建议词库，每次点录入/重录随机抽一句，避免每次念同一句
const SLOT_PROMPT_POOLS: string[][] = [
  [
    '今天天气不错，我们下午三点在会议室讨论一下新项目的方案。',
    '请帮我查一下明天上午去上海的高铁票，最好九点以后出发。',
    '把刚才的会议纪要整理好发给我，重点标出需要跟进的事项。',
    '晚上我想吃点清淡的，你帮我推荐一家附近评价不错的餐厅。',
    '明天早上八点提醒我开项目例会，顺便把上周的数据准备好。',
    '这份报告我看完了，下午我们再约个时间讨论一下细节和预算。'
  ],
  [
    '麻烦帮我看一下今天有哪些未读消息，重要的单独列出来。',
    '帮我订一张周五下午去杭州的车票，尽量靠窗的位置。',
    '把明天的日程按时间顺序念一遍，有冲突的地方提醒我。',
    '上周的销售数据整理好了吗，整理好之后发我一份看看。',
    '记得提醒我下班前给张伟打个电话，问一下合同的事情。',
    '这个方案还需要再改一版，重点看一下预算和交付时间。'
  ],
  [
    '小贾，把刚才的会议纪要整理好发到我的邮箱，谢谢。',
    '请帮我查一下从上海到北京今天最晚的一班航班还有没有票。',
    '今天的工作安排有点多，先帮我把最紧急的几项待办列出来。',
    '刚才那个问题再帮我确认一下，千万别把时间和地点弄错了。',
    '明天下午三点我在会议室见客户，提前半小时提醒我准备材料。',
    '把最近三天的天气情况简单说一下，特别是明天会不会下雨。'
  ],
  [
    '小贾，请帮我看看今天接下来的日程安排，有没有需要提前准备的事情。',
    '麻烦帮我查一下明天下午从上海到杭州的高铁票，还有没有座位。',
    '把今天收到的几条重要消息整理一下，按先后顺序念给我听听。',
    '晚上回家之前提醒我给家里打个电话，顺便买一点水果带回去。',
    '刚才开会定下来的几件事，帮我按负责人和时间列一个清单出来。',
    '这周的工作重点是什么，帮我把最需要先处理的三件事情说一下。'
  ]
];
const TEST_PROMPT_POOL: string[] = [
  '麻烦把明天的日程安排念给我听，有变动的地方提醒一下。',
  '帮我看看今天还有哪些事情没有完成，按优先级列出来。',
  '请把刚才那段话再重复一遍，我刚才没有听清楚。',
  '今天有点累，帮我放一首轻松一点的歌，音量小一点。',
  '查一下附近有没有二十四小时营业的药店，离我这里最近的。',
  '把下周的会议时间都列出来给我看看，最好按日期排好。'
];

function pickPrompt(pool: string[], current: string): string {
  if (pool.length === 0) {
    return '';
  }
  if (pool.length === 1) {
    return pool[0];
  }
  for (let i = 0; i < 8; i++) {
    const idx: number = Math.floor(Math.random() * pool.length);
    if (pool[idx] !== current) {
      return pool[idx];
    }
  }
  return pool[Math.floor(Math.random() * pool.length)];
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

@Entry
@Component
struct VoiceprintTest {
  @State modelStatus: string = '模型加载中…';
  @State dim: number = 0;
  @State slotDone: boolean[] = [false, false, false, false];
  @State doneCount: number = 0;
  @State recording: boolean = false;
  @State recordingSlot: number = -1;
  @State status: string = '按近/中/远/更远分别点按钮录入，每段最长 8 秒，页面会给建议录入词。';
  @State score: number = 0;
  @State verdict: string = '';
  @State bestLabel: string = '';
  @State scoreDetail: string = '';
  @State threshold: number = 0.60;
  @State history: string[] = [];
  @State slotPrompt: string[] = [
    SLOT_PROMPT_POOLS[0][0], SLOT_PROMPT_POOLS[1][0], SLOT_PROMPT_POOLS[2][0], SLOT_PROMPT_POOLS[3][0]
  ];
  @State testPrompt: string = TEST_PROMPT_POOL[0];

  private workerInstance: worker.ThreadWorker | null = null;
  // 固定 4 个槽位：0 近 / 1 中 / 2 远 / 3 更远；空数组表示该距离还没录
  private templates: Float32Array[] = [
    new Float32Array(0), new Float32Array(0), new Float32Array(0), new Float32Array(0)
  ];
  private pendingAction: string = '';
  private pendingSlot: number = -1;
  private capturer: audio.AudioCapturer | null = null;
  private disposed: boolean = false;
  private pipelineReleased: boolean = false;

  aboutToAppear(): void {
    // 语音管线的采集器是常驻的：先 cancel 再释放麦克风，避免两个采集器抢麦。
    // 离开页面时再 arm 回来。
    voicePipeline.cancel();
    voicePipeline.releaseMic().then(() => {
      this.pipelineReleased = true;
    }).catch((_e: Error) => {
      this.pipelineReleased = true;
    });
    this.initWorker();
    this.loadTemplate();
    this.rollPrompts();
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      settingsStore.init(ctx).then(() => {
        const t = settingsStore.get().voiceprintThreshold;
        if (typeof t === 'number' && t > 0) {
          this.threshold = t;
        }
      }).catch(() => {});
    } catch (e) {}
  }

  private changeThreshold(v: number): void {
    this.threshold = v;
    try {
      const s = settingsStore.get();
      s.voiceprintThreshold = v;
      settingsStore.save(s).catch(() => {});
    } catch (e) {}
  }

  private rollPrompts(): void {
    const next: string[] = [];
    for (let i = 0; i < SLOT_COUNT; i++) {
      next.push(pickPrompt(SLOT_PROMPT_POOLS[i], this.slotPrompt[i]));
    }
    this.slotPrompt = next;
    this.testPrompt = pickPrompt(TEST_PROMPT_POOL, this.testPrompt);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.stopCapturer();
    if (this.workerInstance) {
      this.workerInstance.terminate();
      this.workerInstance = null;
    }
    if (this.pipelineReleased) {
      voicePipeline.arm().catch((_e: Error) => {});
    }
  }

  private initWorker(): void {
    try {
      this.workerInstance = new worker.ThreadWorker('entry/ets/workers/VoiceprintWorker.ets', {
        name: 'voiceprint'
      });
      this.workerInstance.onmessage = (e: MessageEvents) => {
        this.onWorkerMessage(e);
      };
      this.workerInstance.onerror = (e: ErrorEvent) => {
        this.modelStatus = `模型线程异常：${e.message}`;
      };
      const ctx = getContext(this) as common.UIAbilityContext;
      this.workerInstance.postMessage({ msgType: 'init', context: ctx });
    } catch (e) {
      this.modelStatus = `模型线程启动失败：${(e as Error).message}`;
    }
  }

  private async loadTemplate(): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const prefs = await preferences.getPreferences(ctx, STORE);
      const raw = await prefs.get(KEY, '');
      if (typeof raw === 'string' && raw.length > 0) {
        const arr: number[][] = JSON.parse(raw) as number[][];
        const list: Float32Array[] = [
          new Float32Array(0), new Float32Array(0), new Float32Array(0), new Float32Array(0)
        ];
        const done: boolean[] = [false, false, false, false];
        let cnt: number = 0;
        for (let idx = 0; idx < SLOT_COUNT && idx < arr.length; idx++) {
          const row: number[] = arr[idx];
          if (row && row.length > 0) {
            const t: Float32Array = new Float32Array(row.length);
            for (let i = 0; i < row.length; i++) {
              t[i] = row[i];
            }
            list[idx] = t;
            done[idx] = true;
            cnt++;
          }
        }
        this.templates = list;
        this.slotDone = done;
        this.doneCount = cnt;
        if (cnt > 0) {
          this.status = `已读取已存声纹：${cnt}/${SLOT_COUNT} 个距离。`;
        }
      }
    } catch (e) {
      this.status = `读取已存声纹失败：${(e as Error).message}`;
    }
  }

  private async saveTemplates(): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const prefs = await preferences.getPreferences(ctx, STORE);
      const all: number[][] = [];
      for (let idx = 0; idx < SLOT_COUNT; idx++) {
        const v: Float32Array = this.templates[idx];
        const arr: number[] = [];
        if (v && v.length > 0) {
          for (let i = 0; i < v.length; i++) {
            arr.push(v[i]);
          }
        }
        all.push(arr);
      }
      await prefs.put(KEY, JSON.stringify(all));
      await prefs.flush();
    } catch (e) {
      this.status = `保存声纹失败：${(e as Error).message}`;
    }
  }

  private onWorkerMessage(e: MessageEvents): void {
    const msgType: string = e.data['msgType'] as string;
    if (msgType === 'ready') {
      this.dim = e.data['dim'] as number;
      this.modelStatus = `模型就绪（${this.dim} 维）`;
      return;
    }
    if (msgType === 'error') {
      this.status = `出错：${e.data['message'] as string}`;
      this.recording = false;
      this.recordingSlot = -1;
      this.pendingAction = '';
      this.pendingSlot = -1;
      return;
    }
    if (msgType === 'embedding') {
      const arr: number[] = e.data['embedding'] as number[];
      if (!arr || arr.length === 0) {
        this.status = '提取声纹失败：模型返回空向量';
        this.recording = false;
        this.recordingSlot = -1;
        return;
      }
      const v: Float32Array = new Float32Array(arr.length);
      for (let i = 0; i < arr.length; i++) {
        v[i] = arr[i];
      }
      this.onEmbedding(v);
    }
  }

  private onEmbedding(v: Float32Array): void {
    this.recording = false;
    this.recordingSlot = -1;
    if (this.pendingAction === 'enroll') {
      const slot: number = this.pendingSlot;
      if (slot < 0 || slot >= SLOT_COUNT) {
        this.status = '录音槽位无效，请重试。';
        this.pendingAction = '';
        this.pendingSlot = -1;
        return;
      }
      this.templates[slot] = v;
      const done: boolean[] = this.slotDone.slice();
      done[slot] = true;
      this.slotDone = done;
      let cnt: number = 0;
      for (const d of done) {
        if (d) {
          cnt++;
        }
      }
      this.doneCount = cnt;
      this.saveTemplates();
      this.status = `已录入：${DIST_LABELS[slot]}（${v.length} 维）。`;
      this.pendingAction = '';
      this.pendingSlot = -1;
      return;
    }
    if (this.pendingAction === 'test') {
      let best: number = -1;
      let bestIdx: number = 0;
      const parts: string[] = [];
      for (let i = 0; i < SLOT_COUNT; i++) {
        const t: Float32Array = this.templates[i];
        if (!t || t.length === 0) {
          continue;
        }
        const s: number = cosine(v, t);
        parts.push(`${DIST_LABELS[i]} ${s.toFixed(3)}`);
        if (s > best) {
          best = s;
          bestIdx = i;
        }
      }
      if (best < 0) {
        this.status = '还没有已录入的声纹，请先点近/中/远按钮录入。';
        this.pendingAction = '';
        return;
      }
      const bestLabel: string = DIST_LABELS[bestIdx];
      this.score = best;
      this.bestLabel = bestLabel;
      this.scoreDetail = parts.join(' / ');
      this.verdict = best >= this.threshold ? '通过（像主人）' : '拒绝（不像主人）';
      this.status = `最高相似度 ${best.toFixed(3)}（${bestLabel}）· ${this.verdict}`;
      const line: string = `${best.toFixed(3)}  ${bestLabel}  ${this.verdict}`;
      const next: string[] = [line];
      for (let i = 0; i < this.history.length && next.length < 8; i++) {
        next.push(this.history[i]);
      }
      this.history = next;
      this.pendingAction = '';
    }
  }

  private startEnroll(slot: number): void {
    if (this.recording) {
      return;
    }
    if (!this.pipelineReleased) {
      this.status = '正在释放语音麦克风，请稍等。';
      return;
    }
    if (this.dim <= 0) {
      this.status = '模型还在加载，请稍等。';
      return;
    }
    const nextPrompts: string[] = this.slotPrompt.slice();
    nextPrompts[slot] = pickPrompt(SLOT_PROMPT_POOLS[slot], this.slotPrompt[slot]);
    this.slotPrompt = nextPrompts;
    this.pendingAction = 'enroll';
    this.pendingSlot = slot;
    this.recordingSlot = slot;
    this.record();
  }

  private startTest(): void {
    if (this.recording) {
      return;
    }
    if (!this.pipelineReleased) {
      this.status = '正在释放语音麦克风，请稍等。';
      return;
    }
    if (this.dim <= 0) {
      this.status = '模型还在加载，请稍等。';
      return;
    }
    if (this.doneCount === 0) {
      this.status = '还没有录入任何距离的声纹，请先点近/中/远按钮录入。';
      return;
    }
    this.testPrompt = pickPrompt(TEST_PROMPT_POOL, this.testPrompt);
    this.pendingAction = 'test';
    this.pendingSlot = -1;
    this.recordingSlot = -1;
    this.record();
  }

  private async record(): Promise<void> {
    if (this.recording || !this.workerInstance) {
      return;
    }
    this.recording = true;
    this.score = 0;
    this.verdict = '';
    if (this.pendingAction === 'enroll' && this.pendingSlot >= 0) {
      this.status = `录音中… 请念：${this.slotPrompt[this.pendingSlot]}`;
    } else {
      this.status = `录音中… 请念：${this.testPrompt}`;
    }
    try {
      const minVoiced: number = this.pendingAction === 'enroll' ? ENROLL_MIN_VOICED : TEST_MIN_VOICED;
      const samples: Float32Array = await this.captureSamples(MAX_RECORD_SECONDS, minVoiced);
      if (this.disposed) {
        return;
      }
      this.status = '计算声纹…';
      this.workerInstance.postMessage({
        msgType: 'embed',
        samples: samples.buffer as ArrayBuffer,
        sampleRate: SAMPLE_RATE
      });
    } catch (e) {
      this.recording = false;
      this.recordingSlot = -1;
      this.status = `录音失败：${(e as Error).message}`;
      this.pendingAction = '';
      this.pendingSlot = -1;
    }
  }

  private stopCapturer(): void {
    const cap = this.capturer;
    this.capturer = null;
    if (cap) {
      try { cap.off('readData'); } catch (e) {}
      cap.stop().catch((_e: Error) => {});
      cap.release().catch((_e: Error) => {});
    }
  }

  private async releaseCapturer(cap: audio.AudioCapturer): Promise<void> {
    try { cap.off('readData'); } catch (e) {}
    try { await cap.stop(); } catch (e) {}
    try { await cap.release(); } catch (e) {}
  }

  private trimAndConvert(raw: Int16Array, len: number): Float32Array {
    let first: number = -1;
    let last: number = -1;
    for (let i = 0; i < len; i++) {
      let v: number = raw[i];
      if (v < 0) {
        v = -v;
      }
      if (v >= TRIM_ABS) {
        if (first < 0) {
          first = i;
        }
        last = i;
      }
    }
    if (first < 0) {
      return new Float32Array(0);
    }
    const pad: number = Math.floor(SAMPLE_RATE * 0.1);
    const s: number = Math.max(0, first - pad);
    const e: number = Math.min(len, last + 1 + pad);
    let peak: number = 0;
    for (let i = s; i < e; i++) {
      let v: number = raw[i];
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
      let x: number = (raw[i] * gain) / 32768;
      if (x > 0.99) {
        x = 0.99;
      } else if (x < -0.99) {
        x = -0.99;
      }
      out[i - s] = x;
    }
    return out;
  }

  private async captureSamples(maxSeconds: number, minVoicedSec: number): Promise<Float32Array> {
    const maxSamples: number = SAMPLE_RATE * maxSeconds;
    const minVoiced: number = Math.floor(SAMPLE_RATE * minVoicedSec);
    const silenceStop: number = Math.floor(SAMPLE_RATE * SILENCE_STOP_SECONDS);
    const raw: Int16Array = new Int16Array(maxSamples);
    let rawPos: number = 0;
    let voiced: number = 0;
    let silentRun: number = 0;
    let speechStarted: boolean = false;
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    const capturerInfo: audio.AudioCapturerInfo = {
      source: audio.SourceType.SOURCE_TYPE_MIC,
      capturerFlags: 0
    };
    const cap: audio.AudioCapturer = await audio.createAudioCapturer({
      streamInfo: streamInfo,
      capturerInfo: capturerInfo
    });
    this.capturer = cap;
    try {
      return await new Promise<Float32Array>((resolve: (v: Float32Array) => void,
        reject: (e: Error) => void) => {
        let finished: boolean = false;
        let timer: number = -1;
        const finish = (err: Error | null): void => {
          if (finished) {
            return;
          }
          finished = true;
          if (timer >= 0) {
            clearTimeout(timer);
          }
          this.releaseCapturer(cap).then(() => {
            if (this.capturer === cap) {
              this.capturer = null;
            }
            if (err) {
              reject(err);
              return;
            }
            if (voiced < minVoiced) {
              reject(new Error(`有效语音不足，请至少说 ${minVoicedSec.toFixed(1)} 秒`));
              return;
            }
            const out: Float32Array = this.trimAndConvert(raw, rawPos);
            if (out.length < Math.floor(SAMPLE_RATE * 0.5)) {
              reject(new Error('没检测到清楚的人声，请靠近一点再试'));
              return;
            }
            resolve(out);
          });
        };
        cap.on('readData', (buffer: ArrayBuffer) => {
          if (finished) {
            return;
          }
          const i16: Int16Array = new Int16Array(buffer);
          const n: number = Math.min(i16.length, maxSamples - rawPos);
          if (n <= 0) {
            finish(null);
            return;
          }
          let sum: number = 0;
          for (let i = 0; i < n; i++) {
            const v: number = i16[i];
            raw[rawPos + i] = v;
            sum += v * v;
          }
          rawPos += n;
          const rms: number = Math.sqrt(sum / n);
          if (rms >= VOICE_RMS) {
            voiced += n;
            silentRun = 0;
            speechStarted = true;
          } else if (speechStarted) {
            silentRun += n;
          }
          const enough: boolean = speechStarted && voiced >= minVoiced && silentRun >= silenceStop;
          if (enough || rawPos >= maxSamples) {
            finish(null);
          }
        });
        timer = setTimeout(() => {
          finish(new Error('录音超时'));
        }, maxSeconds * 1000 + 3000);
        cap.start().catch((e: Error) => {
          finish(e);
        });
      });
    } catch (e) {
      await this.releaseCapturer(cap);
      if (this.capturer === cap) {
        this.capturer = null;
      }
      throw e as Error;
    }
  }

  private clearTemplate(): void {
    this.templates = [
      new Float32Array(0), new Float32Array(0), new Float32Array(0), new Float32Array(0)
    ];
    this.slotDone = [false, false, false, false];
    this.doneCount = 0;
    this.score = 0;
    this.verdict = '';
    this.bestLabel = '';
    this.scoreDetail = '';
    this.history = [];
    this.status = '已清除全部声纹，请重新录入。';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      preferences.getPreferences(ctx, STORE).then((prefs: preferences.Preferences) => {
        prefs.delete(KEY).then(() => {
          prefs.flush();
        });
      });
    } catch (e) {}
  }

  @Builder
  pill(text: string, active: boolean, onTap: () => void) {
    Text(text)
      .fontSize(12)
      .fontColor(active ? '#04110A' : '#9FB0C7')
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(active ? '#00F0FF' : '#121722')
      .borderRadius(10)
      .margin({ right: 8 })
      .onClick(onTap)
  }

  @Builder
  slotRow(idx: number) {
    Row() {
      Column() {
        Text(DIST_LABELS[idx])
          .fontSize(13)
          .fontColor('#E6EDF7')
        Text(this.slotDone[idx] ? '已录入' : '未录入')
          .fontSize(11)
          .fontColor(this.slotDone[idx] ? '#35D07F' : '#7C8AA0')
          .margin({ top: 2 })
        Text(`请念：${this.slotPrompt[idx]}`)
          .fontSize(12)
          .fontColor('#9FB0C7')
          .lineHeight(18)
          .margin({ top: 6 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Text(this.recording && this.pendingAction === 'enroll' && this.recordingSlot === idx
        ? '录音中…'
        : (this.slotDone[idx] ? '重录' : '录入'))
        .fontSize(12)
        .fontColor(this.recording && this.recordingSlot === idx
          ? '#E6EDF7'
          : (this.slotDone[idx] ? '#00F0FF' : '#04110A'))
        .padding({ left: 14, right: 14, top: 9, bottom: 9 })
        .backgroundColor(this.recording && this.recordingSlot === idx
          ? '#3A4B5C'
          : (this.slotDone[idx] ? '#1B2A3A' : '#00F0FF'))
        .borderRadius(10)
        .margin({ left: 10 })
        .onClick(() => {
          this.startEnroll(idx);
        })
    }
    .alignItems(VerticalAlign.Top)
    .width('100%')
    .padding({ top: 10, bottom: 10 })
    .border({ width: { bottom: 1 }, color: '#1B2230' })
  }

  build() {
    Column() {
      Row() {
        Text('返回')
          .fontSize(16)
          .fontColor('#00F0FF')
          .onClick(() => {
            router.back();
          })
        Text('声纹识别')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .margin({ left: 16 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })

      Scroll() {
        Column() {
          Text('录入后可在 设置 → Voice → 声纹 里开关和调阈值')
            .fontSize(12)
            .fontColor('#7C8AA0')
            .width('100%')
          Text(this.modelStatus)
            .fontSize(13)
            .fontColor(this.modelStatus.indexOf('就绪') >= 0 ? '#35D07F' : '#FFB74D')
            .width('100%')
            .margin({ top: 6 })

          // 录入：三个距离各自独立按钮，可单独重录
          Column() {
            Text('1. 录入主人声纹')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#E6EDF7')
              .width('100%')
            Text(`已录入 ${this.doneCount}/${SLOT_COUNT} 个距离${this.dim > 0 ? `（${this.dim} 维）` : ''}`)
              .fontSize(12)
              .fontColor(this.doneCount === SLOT_COUNT ? '#35D07F' : '#9FB0C7')
              .width('100%')
              .margin({ top: 6 })
            Text('每个距离录一段：最长 8 秒，说完会自动停，首尾静音自动裁掉。想换哪个距离，点那一行「重录」即可。')
              .fontSize(11)
              .fontColor('#5C6A7D')
              .width('100%')
              .margin({ top: 4, bottom: 4 })
            this.slotRow(0)
            this.slotRow(1)
            this.slotRow(2)
            this.slotRow(3)
            Text('清除全部声纹')
              .fontSize(12)
              .fontColor('#FF6B6B')
              .padding({ left: 12, right: 12, top: 8, bottom: 8 })
              .backgroundColor('#1A1215')
              .borderRadius(10)
              .margin({ top: 12 })
              .onClick(() => {
                if (!this.recording) {
                  this.clearTemplate();
                }
              })
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(14)
          .backgroundColor('#0F141D')
          .borderRadius(14)
          .margin({ top: 14 })

          // 测试
          Column() {
            Text('2. 测试相似度')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#E6EDF7')
              .width('100%')
            Text('阈值')
              .fontSize(12)
              .fontColor('#7C8AA0')
              .width('100%')
              .margin({ top: 10 })
            Row() {
              ForEach(THRESHOLD_OPTIONS, (opt: string) => {
                Text(opt)
                  .fontSize(12)
                  .fontColor(Math.abs(this.threshold - Number(opt)) < 0.001 ? '#04110A' : '#9FB0C7')
                  .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                  .backgroundColor(Math.abs(this.threshold - Number(opt)) < 0.001 ? '#00F0FF' : '#121722')
                  .borderRadius(10)
                  .margin({ right: 8 })
                  .onClick(() => {
                    this.changeThreshold(Number(opt));
                  })
              }, (opt: string) => opt)
            }
            .width('100%')
            .margin({ top: 6 })

            Text('建议测试词')
              .fontSize(12)
              .fontColor('#7C8AA0')
              .width('100%')
              .margin({ top: 12 })
            Text(`请念：${this.testPrompt}`)
              .fontSize(13)
              .fontColor('#E6EDF7')
              .lineHeight(20)
              .width('100%')
              .padding({ left: 10, right: 10, top: 8, bottom: 8 })
              .backgroundColor('#121722')
              .borderRadius(8)
              .margin({ top: 4 })

            Text(this.recording && this.pendingAction === 'test' ? '录音中…' : '测试')
              .fontSize(13)
              .fontColor('#04110A')
              .padding({ left: 14, right: 14, top: 9, bottom: 9 })
              .backgroundColor(this.recording ? '#3A4B5C' : '#00F0FF')
              .borderRadius(10)
              .margin({ top: 12 })
              .onClick(() => {
                this.startTest();
              })

            if (this.verdict.length > 0) {
              Text(this.score.toFixed(3))
                .fontSize(42)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.score >= this.threshold ? '#35D07F' : '#FF6B6B')
                .margin({ top: 10 })
              Text(`最像：${this.bestLabel}`)
                .fontSize(13)
                .fontColor('#9FB0C7')
                .margin({ top: 2 })
              Text(this.verdict)
                .fontSize(14)
                .fontColor(this.score >= this.threshold ? '#35D07F' : '#FF6B6B')
                .margin({ top: 2 })
              Text(this.scoreDetail)
                .fontSize(10)
                .fontColor('#5C6A7D')
                .margin({ top: 6 })
                .textAlign(TextAlign.Center)
            }
            if (this.history.length > 0) {
              Column() {
                ForEach(this.history, (line: string, idx: number) => {
                  Text(line)
                    .fontSize(11)
                    .fontColor('#9FB0C7')
                    .width('100%')
                }, (line: string, idx: number) => `${idx}-${line}`)
              }
              .width('100%')
              .margin({ top: 10 })
            }
          }
          .width('100%')
          .padding(14)
          .backgroundColor('#0F141D')
          .borderRadius(14)
          .margin({ top: 12 })

          Text(this.status)
            .fontSize(13)
            .fontColor('#E6EDF7')
            .width('100%')
            .margin({ top: 14 })
          Text('测试方法：按近/中/远三个距离各录一段；测试时用同样距离说话，分数会明显更高。再让同事/隔壁会议声测试负样本。声纹用于防误触，不是安全级认证；开启后不匹配的语音会被忽略。')
            .fontSize(11)
            .fontColor('#5C6A7D')
            .width('100%')
            .margin({ top: 10, bottom: 24 })
        }
        .width('100%')
        .padding({ left: 16, right: 16 })
      }
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#070A0F')
  }
}
