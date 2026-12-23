// 唤醒词测试页（实验）：本地 sherpa-onnx KeywordSpotter，支持编辑中文唤醒词。
import router from '@ohos.router';
import worker, { ErrorEvent, MessageEvents } from '@ohos.worker';
import { audio } from '@kit.AudioKit';
import common from '@ohos.app.ability.common';
import { voicePipeline } from '../services/VoicePipeline';
import { settingsStore } from '../services/SettingsStore';
import { buildWakeKeywordTokens, loadWakePinyin, loadWakeEnPhone, DEFAULT_WAKE_WORD } from '../services/WakeWordService';

const DEFAULT_KEYWORD: string = DEFAULT_WAKE_WORD;
const SAMPLE_RATE: number = 16000;

@Entry
@Component
struct WakeWordTest {
  @State modelStatus: string = '模型加载中…';
  @State keyword: string = DEFAULT_KEYWORD;
  @State appliedKeyword: string = '';
  @State appliedTokens: string = '';
  @State listening: boolean = false;
  @State status: string = '先编辑唤醒词，再点「开始监听」。';
  @State hitCount: number = 0;
  @State hits: string[] = [];

  private workerInstance: worker.ThreadWorker | null = null;
  private pinyinMap: Record<string, string> = {};
  private enPhoneText: string = '';
  private capturer: audio.AudioCapturer | null = null;
  private disposed: boolean = false;
  private pipelineReleased: boolean = false;
  private modelReady: boolean = false;

  aboutToAppear(): void {
    voicePipeline.cancel();
    voicePipeline.releaseMic().then(() => {
      this.pipelineReleased = true;
    }).catch((_e: Error) => {
      this.pipelineReleased = true;
    });
    this.loadPinyinAndStart();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.stopCapture();
    if (this.workerInstance) {
      this.workerInstance.terminate();
      this.workerInstance = null;
    }
    if (this.pipelineReleased) {
      voicePipeline.arm().catch((_e: Error) => {});
    }
  }

  private async loadPinyinAndStart(): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await settingsStore.init(ctx);
      this.pinyinMap = loadWakePinyin(ctx);
      this.enPhoneText = loadWakeEnPhone(ctx);
    } catch (e) {
      this.status = `读取音素表失败：${(e as Error).message}`;
      return;
    }
    let saved: string = DEFAULT_KEYWORD;
    const v: string = (settingsStore.get().wakeWord || '').trim();
    if (v.length > 0) {
      saved = v;
    }
    this.keyword = saved;
    this.initWorker(saved);
  }

  private buildKeywordTokens(word: string): string {
    return buildWakeKeywordTokens(word, this.pinyinMap, this.enPhoneText);
  }

  private initWorker(word: string): void {
    const tokens: string = this.buildKeywordTokens(word);
    if (tokens.length === 0) {
      this.modelStatus = '唤醒词无法转换（支持中文和英文单词）';
      return;
    }
    try {
      this.workerInstance = new worker.ThreadWorker('entry/ets/workers/KwsWorker.ets', {
        name: 'kws'
      });
      this.workerInstance.onmessage = (e: MessageEvents) => {
        this.onWorkerMessage(e);
      };
      this.workerInstance.onerror = (e: ErrorEvent) => {
        this.modelStatus = `模型线程异常：${e.message}`;
      };
      const ctx = getContext(this) as common.UIAbilityContext;
      this.appliedKeyword = word.trim();
      this.appliedTokens = tokens;
      this.workerInstance.postMessage({
        msgType: 'init',
        context: ctx,
        keyword: tokens,
        threshold: 0.25
      });
    } catch (e) {
      this.modelStatus = `模型线程启动失败：${(e as Error).message}`;
    }
  }

  private onWorkerMessage(e: MessageEvents): void {
    const msgType: string = e.data['msgType'] as string;
    if (msgType === 'ready') {
      this.modelReady = true;
      this.modelStatus = '模型就绪（zh-en 3M int8）';
      this.status = `当前唤醒词：${this.appliedKeyword}`;
      return;
    }
    if (msgType === 'keywordApplied') {
      this.status = `已应用唤醒词：${this.appliedKeyword}`;
      return;
    }
    if (msgType === 'hit') {
      const kw: string = e.data['keyword'] as string;
      this.hitCount++;
      const d = new Date();
      const p2 = (n: number): string => n < 10 ? `0${n}` : `${n}`;
      const line: string = `${p2(d.getHours())}:${p2(d.getMinutes())}:${p2(d.getSeconds())}  命中：${kw}`;
      const next: string[] = [line];
      for (let i = 0; i < this.hits.length && next.length < 10; i++) {
        next.push(this.hits[i]);
      }
      this.hits = next;
      this.status = `命中「${kw}」（第 ${this.hitCount} 次）`;
      return;
    }
    if (msgType === 'error') {
      this.status = `出错：${e.data['message'] as string}`;
    }
  }

  private async applyKeyword(): Promise<void> {
    const word: string = this.keyword.trim();
    if (word.length === 0) {
      this.status = '唤醒词不能为空。';
      return;
    }
    const tokens: string = this.buildKeywordTokens(word);
    if (tokens.length === 0) {
      this.status = '唤醒词无法转换：支持中文和英文单词（英文不要连写）。';
      return;
    }
    if (!this.workerInstance) {
      this.status = '模型尚未初始化。';
      return;
    }
    this.appliedKeyword = word;
    this.appliedTokens = tokens;
    this.workerInstance.postMessage({ msgType: 'setKeyword', keyword: tokens, threshold: 0.25 });
    const s = settingsStore.get();
    s.wakeWord = word;
    await settingsStore.save(s);
    voicePipeline.onSettingsChanged();
  }

  private async startCapture(): Promise<void> {
    if (this.listening || this.capturer) {
      return;
    }
    if (!this.pipelineReleased) {
      this.status = '正在释放语音麦克风，请稍等。';
      return;
    }
    if (!this.modelReady) {
      this.status = '模型还在加载，请稍等。';
      return;
    }
    try {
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
      if (this.disposed) {
        await cap.release();
        return;
      }
      this.capturer = cap;
      cap.on('readData', (buffer: ArrayBuffer) => {
        if (!this.listening || !this.workerInstance) {
          return;
        }
        const i16: Int16Array = new Int16Array(buffer);
        const f32: Float32Array = new Float32Array(i16.length);
        for (let i = 0; i < i16.length; i++) {
          f32[i] = i16[i] / 32768;
        }
        this.workerInstance.postMessage({
          msgType: 'audio',
          samples: f32.buffer as ArrayBuffer,
          sampleRate: SAMPLE_RATE
        });
      });
      await cap.start();
      this.listening = true;
      this.status = `监听中… 说「${this.appliedKeyword}」试试`;
    } catch (e) {
      this.listening = false;
      this.capturer = null;
      this.status = `打开麦克风失败：${(e as Error).message}`;
    }
  }

  private stopCapture(): void {
    this.listening = false;
    const cap = this.capturer;
    this.capturer = null;
    if (cap) {
      try { cap.off('readData'); } catch (e) {}
      cap.stop().catch((_e: Error) => {});
      cap.release().catch((_e: Error) => {});
    }
  }

  private toggleListen(): void {
    if (this.listening) {
      this.stopCapture();
      this.status = '已停止监听。';
    } else {
      this.startCapture();
    }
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
        Text('唤醒词测试')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .margin({ left: 16 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })

      Scroll() {
        Column() {
          Text('与正式语音唤醒共用唤醒词设置；本页只做命中测试')
            .fontSize(12)
            .fontColor('#7C8AA0')
            .width('100%')
          Text(this.modelStatus)
            .fontSize(13)
            .fontColor(this.modelReady ? '#35D07F' : '#FFB74D')
            .width('100%')
            .margin({ top: 6 })

          // 唤醒词编辑
          Column() {
            Text('1. 唤醒词（可编辑）')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#E6EDF7')
              .width('100%')
            TextInput({ text: this.keyword, placeholder: '例如：你好小贾' })
              .height(42)
              .fontSize(15)
              .fontColor('#E6EDF7')
              .backgroundColor('#121722')
              .borderRadius(10)
              .margin({ top: 10 })
              .onChange((v: string) => {
                this.keyword = v;
              })
            Text('支持中文和英文单词（英文与中文之间可加空格）；应用后立即生效并同步到设置。')
              .fontSize(11)
              .fontColor('#5C6A7D')
              .width('100%')
              .margin({ top: 6 })
            Text('应用唤醒词')
              .fontSize(13)
              .fontColor('#04110A')
              .padding({ left: 14, right: 14, top: 9, bottom: 9 })
              .backgroundColor('#00F0FF')
              .borderRadius(10)
              .margin({ top: 10 })
              .onClick(() => {
                this.applyKeyword();
              })
            if (this.appliedKeyword.length > 0) {
              Text(`当前：${this.appliedKeyword}`)
                .fontSize(12)
                .fontColor('#9FB0C7')
                .width('100%')
                .margin({ top: 10 })
              Text(this.appliedTokens)
                .fontSize(10)
                .fontColor('#5C6A7D')
                .width('100%')
                .margin({ top: 4 })
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(14)
          .backgroundColor('#0F141D')
          .borderRadius(14)
          .margin({ top: 14 })

          // 监听
          Column() {
            Text('2. 监听测试')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#E6EDF7')
              .width('100%')
            Text(this.listening ? '停止监听' : '开始监听')
              .fontSize(13)
              .fontColor(this.listening ? '#E6EDF7' : '#04110A')
              .padding({ left: 14, right: 14, top: 9, bottom: 9 })
              .backgroundColor(this.listening ? '#3A4B5C' : '#00F0FF')
              .borderRadius(10)
              .margin({ top: 12 })
              .onClick(() => {
                this.toggleListen();
              })
            Text(`命中次数：${this.hitCount}`)
              .fontSize(13)
              .fontColor('#E6EDF7')
              .width('100%')
              .margin({ top: 12 })
            if (this.hits.length > 0) {
              Column() {
                ForEach(this.hits, (line: string, idx: number) => {
                  Text(line)
                    .fontSize(11)
                    .fontColor('#9FB0C7')
                    .width('100%')
                }, (line: string, idx: number) => `${idx}-${line}`)
              }
              .width('100%')
              .margin({ top: 8 })
            }
          }
          .alignItems(HorizontalAlign.Start)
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
          Text('模型：sherpa-onnx KWS zh-en 3M（2025-12-20）int8，本地离线；测试时请靠近手机正常说话。只有 App 存活且开启监听时才检测。')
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
