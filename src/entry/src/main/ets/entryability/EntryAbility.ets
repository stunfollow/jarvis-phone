// 主入口 Ability：App 状态下直接进聊天框。
// 语音入口走「语音」快捷方式 / 1×2 卡片 / 聊天页麦克风。
import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import display from '@ohos.display';
import AbilityConstant from '@ohos.app.ability.AbilityConstant';
import Want from '@ohos.app.ability.Want';
import hilog from '@ohos.hilog';
import commonEventManager from '@ohos.commonEventManager';
import router from '@ohos.router';
import notificationManager from '@ohos.notificationManager';
import fs from '@ohos.file.fs';
import { voicePipeline } from '../services/VoicePipeline';
import { settingsStore } from '../services/SettingsStore';
import { activeHub, AppSettings, QuickActionMap, AsrCloudProvider } from '../model/AppSettings';
import { executePhoneCommand, PhoneCommand } from '../services/PhoneActions';
import { publishAppNotification } from '../services/AppNotify';
import { systemBridge } from '../services/SystemBridgeManager';
import { watchBridge } from '../services/WatchBridge';
import { AgentRuntime } from 'agentcore';

const TAG: string = 'JarvisEntry';
const VOICE_EVENT: string = 'com.ronnie.jarvisphone.VOICE_TOGGLE';
const AGENT_EVENT: string = 'com.ronnie.jarvisphone.AGENT_SELECT';
const PHONE_ACTION_EVENT: string = 'com.ronnie.jarvisphone.PHONE_ACTION';
const PHONE_RESULT_EVENT: string = 'com.ronnie.jarvisphone.PHONE_RESULT';

interface ShareFile {
  name: string;
  path: string;
}

interface ShareRecord {
  at: number;
  app: string;
  text: string;
  uri: string;
  files: ShareFile[];
}

export default class EntryAbility extends UIAbility {
  // 点图标进来默认语音；从快捷菜单「聊天」或桌面卡片进来才是聊天
  private wantChat: boolean = false;
  private openSettings: boolean = false;
  private stage: window.WindowStage | null = null;
  private win: window.Window | null = null;
  private voiceStarted: boolean = false;
  private subscriber: commonEventManager.CommonEventSubscriber | null = null;
  private agentSubscriber: commonEventManager.CommonEventSubscriber | null = null;
  private phoneSubscriber: commonEventManager.CommonEventSubscriber | null = null;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'onCreate');
    AppStorage.setOrCreate<boolean>('appForeground', true);
    AppStorage.setOrCreate<boolean>('chatRoot', true);
    this.wantChat = this.isChatWant(want);
    this.readParams(want);
    this.handleShare(want);
    this.checkPipWant(want);
    this.subscribeVoiceEvent();
    this.subscribeAgentEvent();
    this.subscribePhoneAction();
    this.maybeStartLocalAgent();
    this.maybeStartSystemBridge();
    // 手表桥接：监听 Wear Engine P2P 消息
    watchBridge.start(this.context);
  }

  // 系统权限桥：总开关开着时，App 稳定后预热，避免和本地 Agent 的首次 HTTP 初始化抢同一时刻。
  private maybeStartSystemBridge(): void {
    setTimeout(() => {
      systemBridge.ensureStarted(this.context).then((ok: boolean) => {
        hilog.info(0x0000, TAG, 'sysbridge prewarm ok=%{public}s', String(ok));
      }).catch((e: Error) => {
        hilog.warn(0x0000, TAG, 'sysbridge prewarm failed: %{public}s', e.message);
      });
    }, 2500);
  }

  // 有本地 Agent 被 pin 或设为唤醒目标时，开机即在后台拉起 Node
  private maybeStartLocalAgent(): void {
    settingsStore.init(this.context).then(() => {
      const s: AppSettings = settingsStore.get();
      const pins: string[] = s.pinnedAgents || [];
      const wake: string = s.wakeAgentId || '';
      let need: boolean = wake.indexOf('local|') === 0;
      for (const k of pins) {
        if (k.indexOf('local|') === 0) {
          need = true;
        }
      }
      if (need) {
        AgentRuntime.get().ensureStarted(this.context).catch((e: Error) => {
          hilog.error(0x0000, TAG, 'agentcore start failed: %{public}s', e.message);
        });
      }
    }).catch((e: Error) => {
      hilog.error(0x0000, TAG, 'settings init failed: %{public}s', e.message);
    });
  }

  // 卡片点击发公共事件过来：本 Ability 直接处理，不再拉起另一个 Ability（拉起会抢前台）
  private subscribeVoiceEvent(): void {
    if (this.subscriber) {
      return;
    }
    const info: commonEventManager.CommonEventSubscribeInfo = { events: [VOICE_EVENT] };
    commonEventManager.createSubscriber(info, (err, sub) => {
      if (err && err.code) {
        hilog.error(0x0000, TAG, 'createSubscriber failed: %{public}s', err.message);
        return;
      }
      this.subscriber = sub;
      commonEventManager.subscribe(sub, () => {
        hilog.info(0x0000, TAG, 'voice event -> cardTap');
        voicePipeline.cardTap().catch((error: Error) => {
          hilog.error(0x0000, TAG, 'toggle failed: %{public}s', error.message);
        });
      });
    });
  }

  // 大卡片上点 Agent tab：只切 Agent，不拉起页面
  private subscribeAgentEvent(): void {
    if (this.agentSubscriber) {
      return;
    }
    const info: commonEventManager.CommonEventSubscribeInfo = { events: [AGENT_EVENT] };
    commonEventManager.createSubscriber(info, (err, sub) => {
      if (err && err.code) {
        hilog.error(0x0000, TAG, 'createSubscriber(agent) failed: %{public}s', err.message);
        return;
      }
      this.agentSubscriber = sub;
      commonEventManager.subscribe(sub, (err, data) => {
        if (err && err.code) {
          return;
        }
        const p = data.parameters;
        if (!p) {
          return;
        }
        const hubId = typeof p['hubId'] === 'string' ? p['hubId'] as string : '';
        const agentId = typeof p['agentId'] === 'string' ? p['agentId'] as string : '';
        hilog.info(0x0000, TAG, 'agent select %{public}s/%{public}s', hubId, agentId);
        voicePipeline.init(this.context).then(() => {
          return voicePipeline.selectAgent(hubId, agentId);
        }).catch((error: Error) => {
          hilog.error(0x0000, TAG, 'selectAgent failed: %{public}s', error.message);
        });
      });
    });
  }

  // 本地 Agent 通过设备桥发来的手机动作：复用 PhoneActions 的白名单，结果再发回去
  private subscribePhoneAction(): void {
    if (this.phoneSubscriber) {
      return;
    }
    const info: commonEventManager.CommonEventSubscribeInfo = { events: [PHONE_ACTION_EVENT] };
    commonEventManager.createSubscriber(info, (err, sub) => {
      if (err && err.code) {
        hilog.error(0x0000, TAG, 'createSubscriber(phone) failed: %{public}s', err.message);
        return;
      }
      this.phoneSubscriber = sub;
      commonEventManager.subscribe(sub, (e, data) => {
        if (e && e.code) {
          return;
        }
        const p = data.parameters;
        if (!p) {
          return;
        }
        const id: string = typeof p['id'] === 'string' ? p['id'] as string : '';
        const raw: string = typeof p['data'] === 'string' ? p['data'] as string : '';
        let cmd: PhoneCommand | null = null;
        try { cmd = JSON.parse(raw) as PhoneCommand; } catch (error) { cmd = null; }
        if (!cmd || !cmd.action) {
          commonEventManager.publish(PHONE_RESULT_EVENT,
            { parameters: { 'id': id, 'ok': false, 'message': '手机动作格式不合法' } }, () => {});
          return;
        }
        executePhoneCommand(this.context, cmd).then((r) => {
          commonEventManager.publish(PHONE_RESULT_EVENT,
            { parameters: { 'id': id, 'ok': r.ok, 'message': r.message } }, () => {});
        }).catch((error: Error) => {
          commonEventManager.publish(PHONE_RESULT_EVENT,
            { parameters: { 'id': id, 'ok': false, 'message': '执行失败：' + error.message } }, () => {});
        });
      });
    });
  }

  // 其他 App 分享文本/链接/文件给 Jarvis：落到 workspace/share-inbox，fan 用 share_inbox 读取
  private handleShare(want: Want): void {
    const action: string = want.action || '';
    const params = want.parameters;
    const stream = params ? params['ability.params.stream'] : undefined;
    const hasStream: boolean = Array.isArray(stream) && (stream as Array<string>).length > 0;
    if (action !== 'ohos.want.action.sendData' && !want.uri && !hasStream) {
      return;
    }
    try {
      const root: string = this.context.filesDir + '/workspace/share-inbox';
      const fileDir: string = root + '/files';
      if (!fs.accessSync(root)) { fs.mkdirSync(root, true); }
      if (!fs.accessSync(fileDir)) { fs.mkdirSync(fileDir, true); }
      const files: ShareFile[] = [];
      if (hasStream) {
        const list: Array<string> = stream as Array<string>;
        for (let i = 0; i < list.length; i++) {
          const f: ShareFile | null = this.copyShareFile(list[i], fileDir, i);
          if (f !== null) { files.push(f); }
        }
      }
      if (want.uri && want.uri.indexOf('file://') === 0) {
        const f: ShareFile | null = this.copyShareFile(want.uri, fileDir, files.length);
        if (f !== null) { files.push(f); }
      }
      let text: string = '';
      let uri: string = want.uri || '';
      if (params) {
        const keys: string[] = Object.keys(params);
        for (let i = 0; i < keys.length; i++) {
          const k: string = keys[i];
          const v: Object = params[k];
          if (typeof v !== 'string') { continue; }
          const s: string = v as string;
          if (s.length === 0 || s.length > 20000) { continue; }
          const low: string = k.toLowerCase();
          if (low.indexOf('stream') >= 0) { continue; }
          if (low.indexOf('text') >= 0 || low.indexOf('content') >= 0 ||
            low.indexOf('description') >= 0 || low.indexOf('summary') >= 0) {
            text = text.length > 0 ? text + '\n' + s : s;
          } else if (low.indexOf('url') >= 0 || low.indexOf('link') >= 0 || low.indexOf('uri') >= 0) {
            if (uri.length === 0) { uri = s; }
          }
        }
      }
      if (text.length === 0 && uri.length === 0 && files.length === 0) {
        return;
      }
      let caller: string = '';
      if (params) {
        const c: Object = params['ohos.aafwk.param.callerBundleName'];
        if (typeof c === 'string') { caller = c as string; }
      }
      const rec: ShareRecord = {
        at: Date.now(),
        app: caller.length > 0 ? caller : '其他 App',
        text: text,
        uri: uri,
        files: files
      };
      const path: string = root + '/share-' + String(Date.now()) + '.json';
      const fh = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(fh.fd, JSON.stringify(rec, null, 2));
      } finally {
        fs.closeSync(fh);
      }
      AppStorage.setOrCreate<number>('shareInboxTick', Date.now());
      hilog.info(0x0000, TAG, 'share saved: text=%{public}d files=%{public}d',
        text.length, files.length);
      publishAppNotification('已分享给 Jarvis',
        text.length > 0 ? text.slice(0, 80) : ('收到 ' + String(files.length) + ' 个文件'));
    } catch (e) {
      hilog.error(0x0000, TAG, 'share save failed: %{public}s', (e as Error).message);
    }
  }

  private copyShareFile(uri: string, dir: string, idx: number): ShareFile | null {
    try {
      let name: string = uri;
      const slash: number = name.lastIndexOf('/');
      if (slash >= 0) { name = name.slice(slash + 1); }
      try { name = decodeURIComponent(name); } catch (e) { /* keep */ }
      name = name.replace(/[\\/:*?"<>|]/g, '_').trim();
      if (name.length === 0) { name = 'shared-' + String(idx); }
      const path: string = dir + '/' + String(Date.now()) + '-' + String(idx) + '-' + name;
      const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const dst = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.copyFileSync(src.fd, dst.fd);
      } finally {
        fs.closeSync(src);
        fs.closeSync(dst);
      }
      const f: ShareFile = { name: name, path: path };
      return f;
    } catch (e) {
      hilog.warn(0x0000, TAG, 'copy shared file failed: %{public}s', (e as Error).message);
      return null;
    }
  }

  private isChatWant(want: Want): boolean {
    const params = want.parameters;
    if (!params) {
      return false;
    }
    return params['open'] === 'chat' || params['shortcutId'] === 'chat';
  }

  // 桌面长按图标 →「小窗」：记一个序号，Chat 页面加载后自己打开 PiP 再退到后台
  private checkPipWant(want: Want): void {
    const params = want.parameters;
    if (!params || params['pip'] !== '1') {
      return;
    }
    hilog.info(0x0000, TAG, 'pip shortcut');
    AppStorage.setOrCreate<number>('pipOpenSeq', Date.now());
  }

  // 自动验证参数：--ps auto 1 --ps token <hub-token>
  private readParams(want: Want): void {
    const params = want.parameters;
    if (!params) {
      return;
    }
    if (params['open'] === 'settings') {
      AppStorage.setOrCreate<boolean>('openSettingsPage', true);
    }
    const auto = params['auto'];
    if (typeof auto === 'string') {
      AppStorage.setOrCreate<string>('wantAuto', auto);
    }
    const token = params['token'];
    if (typeof token === 'string') {
      AppStorage.setOrCreate<string>('wantToken', token);
    }
    // 调试参数：--ps huburl ... --ps hubtoken ... --ps hub2url ... --ps hub2token ...
    //          --ps pin a,b --ps wake a --ps effort high
    // 一次落盘，避免多路 save 互相覆盖
    const hubUrl = params['huburl'];
    const hubToken = params['hubtoken'];
    const hub2Url = params['hub2url'];
    const hub2Token = params['hub2token'];
    const hub2Name = params['hub2name'];
    const hub2Agent = params['hub2agent'];
    const pin = params['pin'];
    const wake = params['wake'];
    const effort = params['effort'];
    hilog.info(0x0000, TAG, 'params pin=%{public}s wake=%{public}s effort=%{public}s',
      typeof pin === 'string' ? pin as string : '-', typeof wake === 'string' ? wake as string : '-',
      typeof effort === 'string' ? effort as string : '-');
    if (typeof hubUrl === 'string' || typeof hubToken === 'string' ||
      typeof hub2Url === 'string' || typeof hub2Token === 'string' ||
      typeof hub2Name === 'string' || typeof hub2Agent === 'string' ||
      typeof pin === 'string' || typeof wake === 'string' || typeof effort === 'string') {
      this.applyDebugSettings(hubUrl, hubToken, hub2Url, hub2Token, hub2Name, hub2Agent, pin, wake, effort);
    }
    // 调试：清空所有快捷指令（--ps clearquick 1）
    const clearQuick = params['clearquick'];
    if (typeof clearQuick === 'string' && (clearQuick as string) === '1') {
      settingsStore.init(this.context).then(async () => {
        const s: AppSettings = settingsStore.get();
        const m: QuickActionMap = {};
        m['default'] = [];
        s.quickActionsByAgent = m;
        await settingsStore.save(s);
        AppStorage.setOrCreate<number>('prefsTick', Date.now());
        hilog.info(0x0000, TAG, 'quick commands cleared');
      }).catch(() => {});
    }
    const sim = params['sim'];
    if (typeof sim === 'string' && sim.length > 0) {
      voicePipeline.init(this.context).then(() => {
        voicePipeline.simulateFinal(sim);
      }).catch(() => {});
    }
    // 调试：直接本地播一句（--ps tts "文本"），用于排查 TTS 无声
    const ttsText = params['tts'];
    if (typeof ttsText === 'string' && ttsText.length > 0) {
      voicePipeline.init(this.context).then(() => {
        voicePipeline.debugSpeak(ttsText);
      }).catch(() => {});
    }
    // 调试：小窗直接切文字模式（--ps piptext 1），用于验证字号/布局
    const pipText = params['piptext'];
    if (typeof pipText === 'string' && pipText === '1') {
      voicePipeline.init(this.context).then(() => {
        voicePipeline.enterTextMode();
      }).catch(() => {});
    }
    // 调试：模拟一次打断（--ps barge "...")
    const barge = params['barge'];
    if (typeof barge === 'string' && barge.length > 0) {
      voicePipeline.init(this.context).then(() => {
        voicePipeline.simulateBarge(barge);
      }).catch(() => {});
    }
    // 调试：设置语音麦克风模式（--ps micmode smart|phone|bluetooth|auto）
    const micmode = params['micmode'];
    if (typeof micmode === 'string' && micmode.length > 0) {
      settingsStore.init(this.context).then(async () => {
        const s: AppSettings = settingsStore.get();
        s.micMode = micmode as string;
        await settingsStore.save(s);
        hilog.info(0x0000, TAG, 'micmode -> %{public}s', micmode as string);
      }).catch(() => {});
    }
    // 调试：写入云端 ASR Key（--ps asrkind doubao|qwen --ps asrkey <key>）。
    // 只写本机设置，不打印 Key；正式使用也可以在设置页手动填。
    const asrkey = params['asrkey'];
    if (typeof asrkey === 'string' && asrkey.length > 0) {
      const kindRaw: string = typeof params['asrkind'] === 'string'
        ? params['asrkind'] as string : 'doubao';
      const kind: string = kindRaw === 'qwen' ? 'qwen' : 'doubao';
      settingsStore.init(this.context).then(async () => {
        const s: AppSettings = settingsStore.get();
        const clouds: AsrCloudProvider[] = [];
        for (const p of s.asr.clouds) {
          const c: AsrCloudProvider = {
            id: p.id, name: p.name, kind: p.kind, endpoint: p.endpoint,
            apiKey: p.apiKey, resourceId: p.resourceId, model: p.model, hotwords: p.hotwords
          };
          clouds.push(c);
        }
        let active: string = '';
        let found: boolean = false;
        for (let i = 0; i < clouds.length; i++) {
          if (clouds[i].kind === kind) {
            clouds[i].apiKey = asrkey as string;
            active = clouds[i].id;
            found = true;
          }
        }
        if (!found) {
          const id: string = `asr${Date.now()}`;
          const p: AsrCloudProvider = {
            id: id,
            name: kind === 'qwen' ? '千问' : '豆包',
            kind: kind,
            endpoint: kind === 'qwen'
              ? 'wss://dashscope.aliyuncs.com/api-ws/v1/inference'
              : 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async',
            apiKey: asrkey as string,
            resourceId: kind === 'qwen' ? '' : 'volc.seedasr.sauc.duration',
            model: kind === 'qwen' ? 'qwen-audio-3.1-asr-flash-streaming' : 'bigmodel',
            hotwords: ''
          };
          clouds.push(p);
          active = id;
        }
        s.asr.engine = 'cloud';
        s.asr.activeCloudId = active;
        s.asr.clouds = clouds;
        await settingsStore.save(s);
        voicePipeline.onSettingsChanged();
        hilog.info(0x0000, TAG, 'asrkey set kind=%{public}s', kind);
      }).catch(() => {});
    }
    // 调试：直接执行手机动作（--ps phoneapp 高德 / --ps phonecopy 文本）
    const phoneapp = params['phoneapp'];
    if (typeof phoneapp === 'string' && phoneapp.length > 0) {
      executePhoneCommand(this.context, { action: 'open_app', target: phoneapp }).then((r) => {
        hilog.info(0x0000, TAG, 'phoneapp %{public}s -> %{public}s %{public}s', phoneapp as string, String(r.ok), r.message);
      }).catch(() => {});
    }
    const phonecopy = params['phonecopy'];
    if (typeof phonecopy === 'string' && phonecopy.length > 0) {
      executePhoneCommand(this.context, { action: 'clipboard', text: phonecopy }).then((r) => {
        hilog.info(0x0000, TAG, 'phonecopy -> %{public}s %{public}s', String(r.ok), r.message);
      }).catch(() => {});
    }
    // 调试：模拟卡片点击（--ps cardtap 1）
    const cardtap = params['cardtap'];
    if (typeof cardtap === 'string' && cardtap === '1') {
      voicePipeline.init(this.context).then(() => {
        voicePipeline.cardTap();
      }).catch(() => {});
    }
    const hub = params['hub'];
    if (typeof hub === 'string') {
      AppStorage.setOrCreate<string>('wantHub', hub);
    }
  }

  // 调试参数统一落盘（hub 地址/Token、pin、唤醒、思考强度）
  private applyDebugSettings(hubUrl: Object, hubToken: Object, hub2Url: Object, hub2Token: Object,
    hub2Name: Object, hub2Agent: Object, pin: Object, wake: Object, effort: Object): void {
    settingsStore.init(this.context).then(async () => {
      const s: AppSettings = settingsStore.get();
      if (typeof hubUrl === 'string' && hubUrl.length > 0) {
        let hub = activeHub(s);
        if (!hub) {
          // 全新安装还没有 Hub：调试参数直接把第一个 Hub 建出来，省得先去设置里手动加
          hub = { id: 'dbg', name: 'Hub', baseUrl: hubUrl as string, token: '', agentId: '', agentDir: '' };
          s.hubs = [hub];
          s.activeHubId = hub.id;
          hilog.info(0x0000, TAG, 'debug hub created -> %{public}s', hubUrl as string);
        }
        hub.baseUrl = hubUrl as string;
        if (typeof hubToken === 'string' && (hubToken as string).length > 0) {
          hub.token = hubToken as string;
        }
        hilog.info(0x0000, TAG, 'hub override -> %{public}s', hubUrl as string);
      }
      // 第二个 Hub（M1），id 固定 m1
      if (typeof hub2Url === 'string' || typeof hub2Token === 'string' ||
        typeof hub2Name === 'string' || typeof hub2Agent === 'string') {
        for (const h of s.hubs) {
          if (h.id === 'm1') {
            if (typeof hub2Url === 'string' && (hub2Url as string).length > 0) {
              h.baseUrl = hub2Url as string;
            }
            if (typeof hub2Token === 'string' && (hub2Token as string).length > 0) {
              h.token = hub2Token as string;
            }
            if (typeof hub2Name === 'string' && (hub2Name as string).length > 0) {
              h.name = hub2Name as string;
            }
            if (typeof hub2Agent === 'string' && (hub2Agent as string).length > 0) {
              h.agentId = hub2Agent as string;
            }
            hilog.info(0x0000, TAG, 'hub2 override -> %{public}s', h.baseUrl);
          }
        }
      }
      const ensureSaved = (key: string): void => {
        const bar: number = key.indexOf('|');
        if (bar <= 0) {
          return;
        }
        const hubId: string = key.slice(0, bar);
        const agentId: string = key.slice(bar + 1);
        for (const a of s.agents || []) {
          if (a.hubId === hubId && a.agentId === agentId) {
            return;
          }
        }
        const lower: string = agentId.toLowerCase();
        s.agents = (s.agents || []).concat([{
          hubId: hubId,
          agentId: agentId,
          name: agentId,
          framework: lower.indexOf('covis') >= 0 || lower.indexOf('codex') >= 0 ? 'codex' : 'claude-code',
          dir: ''
        }]);
      };
      if (typeof pin === 'string') {
        const list: string[] = [];
        for (const x of (pin as string).split(',')) {
          // aa 的 --ps 不允许带 |，调试参数用 : 代替，内部仍存 hubId|agentId
          const v = x.trim().replace(':', '|');
          if (v.length > 0) {
            list.push(v);
            ensureSaved(v);
          }
        }
        s.pinnedAgents = list;
      }
      if (typeof wake === 'string' && (wake as string).length > 0) {
        s.wakeAgentId = (wake as string).replace(':', '|');
        ensureSaved(s.wakeAgentId);
      }
      if (typeof effort === 'string' && (effort as string).length > 0) {
        s.effort = effort as string;
      }
      await settingsStore.save(s);
      hilog.info(0x0000, TAG, 'debug prefs applied');
      // 通知聊天页重新读 pin / 设置（页面可能已经先启动了）
      AppStorage.setOrCreate<number>('prefsTick', Date.now());
    }).catch((error: Error) => {
      hilog.error(0x0000, TAG, 'debug prefs failed: %{public}s', error.message);
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(0x0000, TAG, 'onWindowStageCreate chat=%{public}s', String(this.wantChat));
    notificationManager.requestEnableNotification(this.context).catch((e: Error) => {
      hilog.warn(0x0000, TAG, 'request notification failed: %{public}s', e.message);
    });
    try {
      const win = windowStage.getMainWindowSync();
      // 铺满全屏：内容画到状态栏和底部导航条下面，再把安全区高度给页面自己留白
      const density = display.getDefaultDisplaySync().densityPixels;
      const sysArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const navArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      AppStorage.setOrCreate<number>('safeTopVp', Math.round(sysArea.topRect.height / density));
      AppStorage.setOrCreate<number>('safeBottomVp', Math.round(navArea.bottomRect.height / density));
      win.setWindowLayoutFullScreen(true);
      win.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: '#E6EDF7',
        navigationBarContentColor: '#E6EDF7'
      });
    } catch (error) {
      hilog.error(0x0000, TAG, 'window setup failed: %{public}s', (error as Error).message);
    }
    this.stage = windowStage;
    AppStorage.setOrCreate<boolean>('voiceFull', false);
    windowStage.loadContent('pages/Chat', (err) => {
      if (err.code) {
        hilog.error(0x0000, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      // 前台把识别引擎和麦克风采集提前建好并挂长时任务：
      // 这样 App 退到后台不会被冻结，点卡片能立即开麦（后台才建采集会被系统拒绝）
      this.armVoice(0);
      if (this.openSettings) {
        this.openSettings = false;
        router.pushUrl({ url: 'pages/Settings' }).catch((e: Error) => {
          hilog.error(0x0000, TAG, 'open settings failed: %{public}s', e.message);
        });
      }
    });
  }

  // 真机/模拟器上第一次建采集偶尔会 system error（启动动画期间音频服务还没就绪），重试两次
  private armVoice(attempt: number): void {
    voicePipeline.init(this.context).then(() => {
      return voicePipeline.arm();
    }).catch((error: Error) => {
      hilog.error(0x0000, TAG, 'arm failed(attempt %{public}s): %{public}s', String(attempt), error.message);
      if (attempt < 2) {
        setTimeout(() => {
          this.armVoice(attempt + 1);
        }, 1500);
      }
    });
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'onNewWant');
    this.readParams(want);
    this.handleShare(want);
    this.checkPipWant(want);
    if (!this.stage) {
      return;
    }
    // 只有明确要「打开聊天页」时才重置页面栈；普通回前台/卡片语音不能把
    // 停在终端（TUI）的页面顶掉，否则又跳回 UI 模式
    if (!this.isChatWant(want)) {
      return;
    }
    this.stage.loadContent('pages/Chat', (err) => {
      if (err.code) {
        hilog.error(0x0000, TAG, 'switch to chat failed: %{public}s', JSON.stringify(err));
      }
    });
  }

  onForeground(): void {
    AppStorage.setOrCreate<boolean>('appForeground', true);
    // 全局语音模式还开着：回前台恢复聆听
    voicePipeline.resumeVoiceMode().catch(() => {});
    this.maybeStartSystemBridge();
    watchBridge.ensureStarted(this.context);
    hilog.info(0x0000, TAG, 'onForeground');
  }

  onBackground(): void {
    // 后台保持麦克风常驻，点卡片才能直接说话；关掉 App 时才释放
    AppStorage.setOrCreate<boolean>('appForeground', false);
    // 记一次进后台的时间：聊天页回前台时据此判断「SSE 可能已经断了」
    AppStorage.setOrCreate<number>('bgTick', Date.now());
    hilog.info(0x0000, TAG, 'onBackground -> keep mic');
  }

  onDestroy(): void {
    hilog.info(0x0000, TAG, 'onDestroy -> release mic');
    watchBridge.stop();
    if (this.subscriber) {
      commonEventManager.unsubscribe(this.subscriber);
      this.subscriber = null;
    }
    if (this.phoneSubscriber) {
      commonEventManager.unsubscribe(this.phoneSubscriber);
      this.phoneSubscriber = null;
    }
    voicePipeline.releaseMic().catch((error: Error) => {
      hilog.error(0x0000, TAG, 'releaseMic failed: %{public}s', error.message);
    });
  }
}
