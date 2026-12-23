// 唤醒词（KWS）测试 worker：本地 sherpa-onnx KeywordSpotter，PCM 16k float32 流式检测。
import worker, { ErrorEvent, MessageEvents, ThreadWorkerGlobalScope } from '@ohos.worker';
import {
  KeywordSpotter,
  KeywordSpotterConfig,
  OnlineStream,
  Samples
} from 'sherpa_onnx';

const workerPort: ThreadWorkerGlobalScope = worker.workerPort;

let spotter: KeywordSpotter | null = null;
let stream: OnlineStream | null = null;
let ctxRef: Context | null = null;
let keywordTokens: string = '';
let threshold: number = 0.25;

function postError(message: string): void {
  console.error(`JarvisKws ${message}`);
  workerPort.postMessage({ msgType: 'error', message: message });
}

function errorText(err: Object): string {
  const e = err as Error;
  if (e && e.message && e.message.length > 0) {
    return e.message;
  }
  return `${err}`;
}

function createSpotter(ctx: Context, kw: string, thr: number): void {
  const config: KeywordSpotterConfig = new KeywordSpotterConfig();
  config.featConfig.sampleRate = 16000;
  config.featConfig.featureDim = 80;
  config.modelConfig.transducer.encoder = 'kws/encoder.int8.onnx';
  config.modelConfig.transducer.decoder = 'kws/decoder.onnx';
  config.modelConfig.transducer.joiner = 'kws/joiner.int8.onnx';
  config.modelConfig.tokens = 'kws/tokens.txt';
  config.modelConfig.numThreads = 2;
  config.modelConfig.provider = 'cpu';
  config.modelConfig.debug = false;
  config.maxActivePaths = 4;
  config.numTrailingBlanks = 1;
  config.keywordsScore = 1.0;
  config.keywordsThreshold = thr;
  config.keywordsFile = '';
  spotter = new KeywordSpotter(config, ctx.resourceManager);
  stream = spotter.createStream(kw);
}

function toFloat32(raw: Object): Float32Array {
  if (raw instanceof Float32Array) {
    return raw as Float32Array;
  }
  if (raw instanceof ArrayBuffer) {
    return new Float32Array(raw as ArrayBuffer);
  }
  return new Float32Array(0);
}

workerPort.onmessage = (e: MessageEvents) => {
  const msgType: string = e.data['msgType'] as string;
  if (msgType === 'init') {
    try {
      ctxRef = e.data['context'] as Context;
      keywordTokens = e.data['keyword'] as string;
      threshold = Number(e.data['threshold'] || 0.25);
      if (!keywordTokens || keywordTokens.length === 0) {
        postError('唤醒词为空');
        return;
      }
      createSpotter(ctxRef, keywordTokens, threshold);
      workerPort.postMessage({ msgType: 'ready' });
    } catch (err) {
      postError(`模型初始化失败：${errorText(err as Object)}`);
    }
    return;
  }
  if (msgType === 'setKeyword') {
    try {
      keywordTokens = e.data['keyword'] as string;
      if (e.data['threshold'] !== undefined) {
        threshold = Number(e.data['threshold']);
      }
      if (!keywordTokens || keywordTokens.length === 0) {
        postError('唤醒词为空');
        return;
      }
      if (!ctxRef) {
        postError('模型尚未初始化');
        return;
      }
      if (!spotter) {
        createSpotter(ctxRef, keywordTokens, threshold);
      } else {
        stream = spotter.createStream(keywordTokens);
      }
      workerPort.postMessage({ msgType: 'keywordApplied', keyword: keywordTokens });
    } catch (err) {
      postError(`设置唤醒词失败：${errorText(err as Object)}`);
    }
    return;
  }
  if (msgType === 'reset') {
    try {
      if (spotter && stream) {
        spotter.reset(stream);
      }
    } catch (err) {
      postError(`重置检测流失败：${errorText(err as Object)}`);
    }
    return;
  }
  if (msgType === 'audio') {
    if (!spotter || !stream) {
      return;
    }
    try {
      const raw: Object = e.data['samples'] as Object;
      const samples: Float32Array = toFloat32(raw);
      const sampleRate: number = Number(e.data['sampleRate'] || 16000);
      if (samples.length === 0) {
        return;
      }
      const s: Samples = { samples: samples, sampleRate: sampleRate };
      stream.acceptWaveform(s);
      let guard: number = 0;
      while (spotter.isReady(stream) && guard < 200) {
        guard++;
        spotter.decode(stream);
        const r = spotter.getResult(stream);
        if (r && r.keyword && r.keyword.length > 0) {
          workerPort.postMessage({ msgType: 'hit', keyword: r.keyword, json: r.json });
          spotter.reset(stream);
          break;
        }
      }
    } catch (err) {
      postError(`检测出错：${errorText(err as Object)}`);
    }
  }
};

workerPort.onmessageerror = (_e: MessageEvents) => {
  postError('worker 消息解析失败');
};

workerPort.onerror = (e: ErrorEvent) => {
  postError(e.message || 'worker 异常');
};
