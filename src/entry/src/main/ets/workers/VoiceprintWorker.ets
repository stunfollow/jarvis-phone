// 声纹测试 worker：在独立线程里加载 CAM++ 说话人嵌入模型并计算 embedding，
// 避免 100ms 级的推理卡住 UI / 录音回调。
import worker, { ErrorEvent, MessageEvents, ThreadWorkerGlobalScope } from '@ohos.worker';
import {
  Samples,
  SpeakerEmbeddingExtractor,
  SpeakerEmbeddingExtractorConfig
} from 'sherpa_onnx';

const workerPort: ThreadWorkerGlobalScope = worker.workerPort;

let extractor: SpeakerEmbeddingExtractor | null = null;

function postError(message: string): void {
  console.error(`JarvisVoiceprint ${message}`);
  workerPort.postMessage({ msgType: 'error', message: message });
}

function errorText(err: Object): string {
  const e = err as Error;
  if (e && e.message && e.message.length > 0) {
    return e.message;
  }
  return `${err}`;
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
    if (extractor) {
      workerPort.postMessage({ msgType: 'ready', dim: extractor.dim });
      return;
    }
    try {
      const ctx: Context = e.data['context'] as Context;
      const config: SpeakerEmbeddingExtractorConfig = new SpeakerEmbeddingExtractorConfig();
      // 模型放在 entry/src/main/resources/rawfile/ 下
      config.model = 'campplus_zh_en.onnx';
      config.numThreads = 2;
      config.debug = false;
      extractor = new SpeakerEmbeddingExtractor(config, ctx.resourceManager);
      workerPort.postMessage({ msgType: 'ready', dim: extractor.dim });
    } catch (err) {
      postError(`模型初始化失败：${errorText(err as Object)}`);
    }
    return;
  }
  if (msgType === 'embed') {
    if (!extractor) {
      postError('模型尚未初始化');
      return;
    }
    try {
      const raw: Object = e.data['samples'] as Object;
      const samples: Float32Array = toFloat32(raw);
      const sampleRate: number = e.data['sampleRate'] as number;
      console.info(`JarvisVoiceprint embed samples=${samples.length} rate=${sampleRate}`);
      if (samples.length === 0) {
        postError('录音样本为空');
        return;
      }
      const stream = extractor.createStream();
      const s: Samples = { samples: samples, sampleRate: sampleRate };
      stream.acceptWaveform(s);
      // 第二个参数 false：让 NAPI 自己拷贝一份普通 Float32Array，
      // 不走外部 buffer 的析构回调，避免跨线程 postMessage 时失效。
      const v: Float32Array = extractor.compute(stream, false);
      const out: number[] = [];
      for (let i = 0; i < v.length; i++) {
        out.push(v[i]);
      }
      workerPort.postMessage({ msgType: 'embedding', embedding: out });
    } catch (err) {
      postError(`提取声纹失败：${errorText(err as Object)}`);
    }
  }
};

workerPort.onmessageerror = (_e: MessageEvents) => {
  postError('worker 消息解析失败');
};

workerPort.onerror = (e: ErrorEvent) => {
  postError(e.message || 'worker 异常');
};
