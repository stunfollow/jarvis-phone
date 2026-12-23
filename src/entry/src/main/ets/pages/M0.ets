// M0 验证包主界面。
// 只做验证，不做正式 UI。每个按钮对应产品文档里的一条待验证项，
// 结果同时写到页面日志和系统 hilog（tag=JarvisM0），方便 hdc 侧自动取结果。
import common from '@ohos.app.ability.common';
import { abilityAccessCtrl, Permissions, Want, wantAgent } from '@kit.AbilityKit';
import window from '@ohos.window';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import deviceInfo from '@ohos.deviceInfo';
import hilog from '@ohos.hilog';
import { AsrService } from '../services/AsrService';
import { TtsService } from '../services/TtsService';
import { HubClient, HubResult } from '../services/HubClient';
import { HubConfig } from '../model/AppSettings';

const BUNDLE: string = 'com.ronnie.jarvisphone';

// 注意：这里用 @Component 而不是 @Builder 传回调。
// ArkUI 的 @Builder 对函数参数绑定不稳，实测按钮点不动；@Component 的普通成员回调可靠。
@Component
struct TestRow {
  title: string = '';
  desc: string = '';
  button: string = '';
  @Prop status: string = '';
  action: () => void = () => {};

  build() {
    Column() {
      Row() {
        Column() {
          Text(this.title).fontSize(16).fontColor('#E6EDF7').fontWeight(FontWeight.Medium)
          Text(this.desc).fontSize(12).fontColor('#7C8AA0').margin({ top: 4 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Button(this.button)
          .fontSize(13)
          .height(36)
          .backgroundColor('#1E88E5')
          .onClick(() => {
            this.action();
          })
      }
      .width('100%')
      Text(`状态：${this.status}`).fontSize(12).fontColor('#9FB0C7').margin({ top: 8 })
    }
    .width('100%')
    .padding(14)
    .borderRadius(12)
    .backgroundColor('#121722')
    .margin({ bottom: 10 })
  }
}

// M0 验证页：保留下来做回归，入口在设置页
@Entry
@Component
struct M0 {
  @State logs: string[] = [];
  @State asrRunning: boolean = false;
  @State asrPartial: string = '';
  @State asrFinal: string = '';
  @State asrStatus: string = '待测';
  @State ttsStatus: string = '待测';
  @State hubUrl: string = 'http://127.0.0.1:3930';
  @State hubToken: string = '';
  @State hubStatus: string = '待测';
  @State hubBody: string = '';
  @State minimizeStatus: string = '待测';
  @State bgStatus: string = '待测';
  @State bgRunning: boolean = false;
  @State envStatus: string = '待测';
  private asr: AsrService | null = null;
  private tts: TtsService | null = null;
  private hub: HubClient = new HubClient();
  private scroller: Scroller = new Scroller();

  aboutToAppear(): void {
    this.asr = new AsrService((tag: string, detail: string) => this.log(tag, detail));
    this.tts = new TtsService((tag: string, detail: string) => this.log(tag, detail));
    this.log('boot', `device=${deviceInfo.productModel} os=${deviceInfo.osFullName}`);
    const auto = AppStorage.get<string>('wantAuto');
    const hub = AppStorage.get<string>('wantHub');
    if (hub) {
      this.hubUrl = hub;
    }
    if (auto === '1') {
      const token = AppStorage.get<string>('wantToken') ?? '';
      setTimeout(() => {
        this.runAuto(token, auto);
      }, 800);
    } else if (auto === '2' || auto === '3' || auto === '4') {
      setTimeout(() => {
        this.runAuto('', auto);
      }, 800);
    }
  }

  aboutToDisappear(): void {
    if (this.asr) {
      this.asr.stop();
    }
  }

  log(tag: string, detail: string): void {
    const now = new Date();
    const hh = now.getHours().toString().padStart(2, '0');
    const mm = now.getMinutes().toString().padStart(2, '0');
    const ss = now.getSeconds().toString().padStart(2, '0');
    const line = `${hh}:${mm}:${ss} [${tag}] ${detail}`;
    this.logs = this.logs.concat([line]);
    hilog.info(0x0000, 'JarvisM0', '%{public}s', line);
  }

  private ctx(): common.UIAbilityContext {
    return getContext(this) as common.UIAbilityContext;
  }

  private async ensureMic(): Promise<boolean> {
    const at = abilityAccessCtrl.createAtManager();
    const perms: Permissions[] = ['ohos.permission.MICROPHONE'];
    const result = await at.requestPermissionsFromUser(this.ctx(), perms);
    const granted = result.authResults.length > 0 && result.authResults[0] === 0;
    this.log('perm', `MICROPHONE granted=${granted}`);
    return granted;
  }

  // 自动跑批入口：--ps auto 1|2|3|4
  private async runAuto(token: string, mode: string): Promise<void> {
    this.log('auto', `开始自动验证 mode=${mode}`);
    if (mode === '2') {
      await this.runAsrFile();
      this.log('auto', '文件识别流程已发起');
      return;
    }
    if (mode === '3') {
      await this.runBackgroundRecording();
      return;
    }
    if (mode === '4') {
      await this.runBackgroundTts();
      return;
    }
    await this.runEnvCheck();
    await this.runTts();
    await this.runHubWithToken(token);
    this.log('auto', '开始 ASR（会弹权限）');
    await this.runAsr();
    this.log('auto', '自动验证结束');
  }

  private async runHubWithToken(token: string): Promise<void> {
    this.hubToken = token;
    await this.runHub();
  }

  // 1. 环境检查：Core Speech Kit 是否可用，靠 createEngine 实际试出来
  private async runEnvCheck(): Promise<void> {
    this.envStatus = '检查中…';
    this.log('env', '开始检查');
    try {
      const t = new TtsService((tag: string, detail: string) => this.log(tag, detail));
      await t.speak('环境检查', false);
      t.stopAll();
      t.destroy();
      this.envStatus = 'TTS 引擎可用';
    } catch (e) {
      this.envStatus = `TTS 不可用：${(e as Error).message}`;
      this.log('env.error', (e as Error).message);
    }
  }

  // 2. 语音识别：8 秒后自动停止
  private async runAsr(): Promise<void> {
    if (this.asrRunning) {
      return;
    }
    this.asrPartial = '';
    this.asrFinal = '';
    this.asrStatus = '请求麦克风权限…';
    const granted = await this.ensureMic();
    if (!granted) {
      this.asrStatus = '麦克风被拒绝';
      return;
    }
    try {
      this.asrStatus = '识别中（8 秒）…';
      this.asrRunning = true;
      await this.asr?.start(
        (text: string) => {
          this.asrPartial = text;
        },
        (text: string) => {
          this.asrFinal = text;
          this.log('asr.final', text);
        }
      );
      setTimeout(() => {
        this.stopAsr();
      }, 8000);
    } catch (e) {
      this.asrRunning = false;
      this.asrStatus = `启动失败：${(e as Error).message}`;
      this.log('asr.error', (e as Error).message);
    }
  }

  private async stopAsr(): Promise<void> {
    if (!this.asrRunning) {
      return;
    }
    this.asrRunning = false;
    this.asrStatus = '已停止';
    await this.asr?.stop();
  }

  // 用打包进 rawfile 的 16k 中文 PCM 跑一遍识别，验证识别闭环
  private async runAsrFile(): Promise<void> {
    this.asrPartial = '';
    this.asrFinal = '';
    this.asrStatus = '文件识别中…';
    this.log('asr.file', '读取 rawfile/asr_test.pcm');
    try {
      const bytes = await this.ctx().resourceManager.getRawFileContent('asr_test.pcm');
      this.log('asr.file', `读到 ${bytes.length} 字节`);
      await this.asr?.recognizePcm(bytes,
        (text: string) => {
          this.asrPartial = text;
        },
        (text: string) => {
          this.asrFinal = text;
          this.log('asr.file.final', text);
        });
      this.asrStatus = 'PCM 已喂完，等最终结果';
    } catch (e) {
      this.asrStatus = `失败：${(e as Error).message}`;
      this.log('asr.file.error', (e as Error).message);
    }
  }

  // 3. TTS 播报
  private async runTts(): Promise<void> {
    this.ttsStatus = '播报中…';
    try {
      await this.tts?.speak('你好，我是 JARVIS。这是一条语音合成测试。', false);
      this.ttsStatus = '已发起播报';
    } catch (e) {
      this.ttsStatus = `失败：${(e as Error).message}`;
      this.log('tts.error', (e as Error).message);
    }
  }

  // 4. Hub 连接
  private async runHub(): Promise<void> {
    this.hubStatus = '请求中…';
    this.hubBody = '';
    const hubCfg: HubConfig = {
      id: 'm0',
      name: 'M0',
      baseUrl: this.hubUrl,
      token: this.hubToken,
      agentId: '',
      agentDir: ''
    };
    const result: HubResult = await this.hub.health(hubCfg);
    this.hubStatus = result.ok ? `OK ${result.status} · ${result.elapsedMs}ms` : `失败 ${result.status} · ${result.elapsedMs}ms`;
    this.hubBody = result.body.slice(0, 600);
    this.log('hub', `${this.hubUrl} -> ${result.status} ${result.elapsedMs}ms`);
  }

  // 5. 窗口最小化
  private async runMinimize(): Promise<void> {
    this.minimizeStatus = '调用 minimize() …';
    this.log('window', '准备最小化');
    try {
      const win = await window.getLastWindow(this.ctx());
      await win.minimize();
      this.minimizeStatus = 'minimize() 已返回';
      this.log('window', 'minimize() 返回成功');
    } catch (e) {
      this.minimizeStatus = `失败：${(e as Error).message}`;
      this.log('window.error', (e as Error).message);
    }
  }

  private async startContinuousTask(mode: string, requestCode: number): Promise<void> {
    const want: Want = { bundleName: BUNDLE, abilityName: 'EntryAbility' };
    const info: wantAgent.WantAgentInfo = {
      wants: [want],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: requestCode,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    const agent = await wantAgent.getWantAgent(info);
    await backgroundTaskManager.startBackgroundRunning(this.ctx(), [mode], agent);
    this.bgRunning = true;
    this.log('bg', `${mode} 长时任务已启动`);
  }

  // 6. 后台录音：长时任务 + ASR + 最小化
  private async runBackgroundRecording(): Promise<void> {
    this.bgStatus = '启动长时任务…';
    try {
      const granted = await this.ensureMic();
      if (!granted) {
        this.bgStatus = '麦克风被拒绝';
        return;
      }
      await this.startContinuousTask('audioRecording', 0);

      await this.asr?.start(
        (text: string) => {
          this.asrPartial = text;
        },
        (text: string) => {
          this.asrFinal = text;
          this.log('asr.final', text);
        }
      );
      this.asrRunning = true;
      this.bgStatus = '录音中，即将最小化';
      setTimeout(() => {
        this.stopBackgroundRecording();
      }, 15000);
      await this.runMinimize();
    } catch (e) {
      this.bgStatus = `失败：${(e as Error).message}`;
      this.log('bg.error', (e as Error).message);
    }
  }

  private async stopBackgroundRecording(): Promise<void> {
    this.log('bg', '15 秒到，停止');
    await this.stopAsr();
    if (this.bgRunning) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(this.ctx());
      } catch (e) {
        this.log('bg.warn', (e as Error).message);
      }
      this.bgRunning = false;
    }
    this.bgStatus = '已停止';
  }

  // 7. 后台播报：audioPlayback 长时任务 + isBackStage
  private async runBackgroundTts(): Promise<void> {
    this.bgStatus = '启动 audioPlayback…';
    try {
      await this.startContinuousTask('audioPlayback', 1);
      await this.tts?.speak('这是后台播报测试。如果你退到桌面之后还能听到这句话，说明后台 TTS 可用。', true);
      this.bgStatus = '播报中，即将最小化';
      await this.runMinimize();
    } catch (e) {
      this.bgStatus = `失败：${(e as Error).message}`;
      this.log('bg.error', (e as Error).message);
    }
  }

  private async stopBackground(): Promise<void> {
    if (this.bgRunning) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(this.ctx());
      } catch (e) {
        this.log('bg.warn', (e as Error).message);
      }
      this.bgRunning = false;
    }
    this.tts?.stopAll();
    this.bgStatus = '已停止';
  }

  // 8. 语音入口：拉起 VoiceAbility（它会自己最小化）
  private async openVoice(): Promise<void> {
    const want: Want = {
      bundleName: BUNDLE,
      abilityName: 'VoiceAbility',
      parameters: { 'from': 'm0' }
    };
    try {
      await this.ctx().startAbility(want);
      this.log('voice', 'VoiceAbility 已拉起');
    } catch (e) {
      this.log('voice.error', (e as Error).message);
    }
  }

  @Builder
  sectionTitle(text: string) {
    Text(text)
      .fontSize(13)
      .fontColor('#7C8AA0')
      .margin({ top: 18, bottom: 8 })
  }

  build() {
    Column() {
      Row() {
        Text('JARVIS · M0').fontSize(22).fontWeight(FontWeight.Bold).fontColor('#E6EDF7')
        Blank()
        Text('验证包').fontSize(12).fontColor('#7C8AA0')
      }
      .width('100%')
      .padding({ left: 18, right: 18, top: 14, bottom: 10 })

      Scroll(this.scroller) {
        Column() {
          this.sectionTitle('环境')
          TestRow({
            title: '能力检查',
            desc: '实际创建一次 TTS 引擎，确认 Core Speech Kit 可用',
            button: '检查',
            status: this.envStatus,
            action: () => {
              this.log('tap', '检查');
              this.runEnvCheck();
            }
          })

          this.sectionTitle('语音')
          TestRow({
            title: '语音识别 ASR',
            desc: '点一下开始，8 秒后自动停；说一句中文',
            button: this.asrRunning ? '识别中' : '开始',
            status: this.asrStatus,
            action: () => {
              this.log('tap', 'ASR');
              this.runAsr();
            }
          })
          if (this.asrPartial.length > 0) {
            Text(`实时：${this.asrPartial}`).fontSize(13).fontColor('#8BC34A').width('100%').margin({ bottom: 4 })
          }
          if (this.asrFinal.length > 0) {
            Text(`最终：${this.asrFinal}`).fontSize(13).fontColor('#FFD54F').width('100%').margin({ bottom: 8 })
          }
          TestRow({
            title: '语音合成 TTS',
            desc: '离线中文女声，播报一句测试语',
            button: '播报',
            status: this.ttsStatus,
            action: () => {
              this.log('tap', 'TTS');
              this.runTts();
            }
          })

          this.sectionTitle('连接')
          Column() {
            Text('Hub 地址').fontSize(12).fontColor('#7C8AA0').width('100%')
            TextInput({ text: this.hubUrl, placeholder: 'http://100.x.x.x:3930' })
              .height(42)
              .fontSize(13)
              .backgroundColor('#0B0F17')
              .fontColor('#E6EDF7')
              .margin({ top: 4, bottom: 10 })
              .onChange((v: string) => {
                this.hubUrl = v;
              })
            Text('Token').fontSize(12).fontColor('#7C8AA0').width('100%')
            TextInput({ text: this.hubToken, placeholder: 'Bearer token' })
              .type(InputType.Password)
              .height(42)
              .fontSize(13)
              .backgroundColor('#0B0F17')
              .fontColor('#E6EDF7')
              .margin({ top: 4, bottom: 10 })
              .onChange((v: string) => {
                this.hubToken = v;
              })
            TestRow({
              title: 'Hub /health',
              desc: '验证 Tailscale 连通性与 Bearer 鉴权',
              button: '测试',
              status: this.hubStatus,
              action: () => {
                this.log('tap', 'Hub');
                this.runHub();
              }
            })
            if (this.hubBody.length > 0) {
              Text(this.hubBody)
                .fontSize(11)
                .fontColor('#9FB0C7')
                .width('100%')
                .padding(8)
                .backgroundColor('#0B0F17')
                .borderRadius(8)
            }
          }
          .width('100%')

          this.sectionTitle('窗口与后台')
          TestRow({
            title: '窗口最小化',
            desc: '调用 window.minimize()，观察是否有闪屏',
            button: '执行',
            status: this.minimizeStatus,
            action: () => {
              this.log('tap', 'Minimize');
              this.runMinimize();
            }
          })
          TestRow({
            title: '后台录音',
            desc: '长时任务 audioRecording + ASR，启动后最小化，15 秒后自动停',
            button: '开始',
            status: this.bgStatus,
            action: () => {
              this.log('tap', 'BgRecording');
              this.runBackgroundRecording();
            }
          })
          TestRow({
            title: '后台播报',
            desc: '长时任务 audioPlayback + isBackStage，最小化后应仍能听到',
            button: '开始',
            status: this.bgStatus,
            action: () => {
              this.log('tap', 'BgTts');
              this.runBackgroundTts();
            }
          })
          Button('停止后台任务')
            .width('100%')
            .height(40)
            .fontSize(13)
            .backgroundColor('#263244')
            .margin({ bottom: 12 })
            .onClick(() => {
              this.stopBackground();
            })

          this.sectionTitle('语音入口')
          TestRow({
            title: 'VoiceAbility',
            desc: '拉起后 600ms 自动最小化，验证“点一下就开始听”的机制',
            button: '打开',
            status: '手动观察',
            action: () => {
              this.log('tap', 'VoiceAbility');
              this.openVoice();
            }
          })

          this.sectionTitle('日志')
          Column() {
            ForEach(this.logs, (line: string) => {
              Text(line).fontSize(11).fontColor('#9FB0C7').width('100%').margin({ bottom: 3 })
            }, (line: string, index: number) => `${index}-${line}`)
          }
          .width('100%')
          .padding(10)
          .backgroundColor('#080B11')
          .borderRadius(10)

          Row() {
            Button('清空日志')
              .fontSize(12)
              .height(34)
              .backgroundColor('#263244')
              .onClick(() => {
                this.logs = [];
              })
            Blank()
            Text(`${this.logs.length} 条`)
              .fontSize(12)
              .fontColor('#7C8AA0')
          }
          .width('100%')
          .margin({ top: 10, bottom: 30 })
        }
        .width('100%')
        .padding({ left: 14, right: 14 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B0D12')
  }
}
