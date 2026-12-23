// 语音入口的极简页面：只显示状态，VoiceAbility 会在片刻后最小化。
import common from '@ohos.app.ability.common';
import router from '@ohos.router';
import { voicePipeline, STATE_IDLE, STATE_LISTENING, STATE_THINKING, STATE_SPEAKING, STATE_ERROR } from '../services/VoicePipeline';

function colorOf(s: string): string {
  if (s === STATE_LISTENING) {
    return '#00FF88';
  }
  if (s === STATE_THINKING) {
    return '#FF8800';
  }
  if (s === STATE_SPEAKING) {
    return '#A78BFA';
  }
  if (s === STATE_ERROR) {
    return '#FF5A6E';
  }
  return '#00F0FF';
}

function labelOf(s: string): string {
  if (s === STATE_LISTENING) {
    return '正在听…';
  }
  if (s === STATE_THINKING) {
    return '思考中…';
  }
  if (s === STATE_SPEAKING) {
    return '正在回答…';
  }
  if (s === STATE_ERROR) {
    return '出错了';
  }
  return 'JARVIS';
}

@Entry
@Component
struct Voice {
  @StorageLink('voiceState') state: string = STATE_IDLE;
  // 从桌面图标点进来（整页语音）时为 true；VoiceAbility 悬浮面板进来时是 false
  @StorageLink('voiceFull') voiceFull: boolean = false;
  @StorageLink('voicePartial') partial: string = '';
  @State angle: number = 0;
  @State pulse: number = 1;

  aboutToAppear(): void {
    animateTo({ duration: 2400, curve: Curve.Linear, iterations: -1 }, () => {
      this.angle = 360;
    });
    animateTo({ duration: 1000, curve: Curve.EaseInOut, iterations: -1, playMode: PlayMode.Alternate }, () => {
      this.pulse = 1.06;
    });
    if (this.voiceFull) {
      this.startVoice();
    }
  }

  // 点图标进来的整页语音：进来就开始听
  private async startVoice(): Promise<void> {
    await voicePipeline.init(getContext(this) as common.UIAbilityContext);
    // 独立语音页没有聊天上下文：用默认唤醒 Agent（和卡片一致）
    voicePipeline.useDefaultAgent();
    if (this.state === STATE_IDLE) {
      await voicePipeline.startListening();
    }
  }

  build() {
    Column() {
      Stack() {
        Circle()
          .width(210)
          .height(210)
          .fill(colorOf(this.state))
          .opacity(0.10)
          .blur(20)
          .scale({ x: this.pulse, y: this.pulse })
        Circle()
          .width(180)
          .height(180)
          .fill(Color.Transparent)
          .stroke(colorOf(this.state))
          .strokeWidth(8)
          .scale({ x: this.pulse, y: this.pulse })
        Stack() {
          Circle()
            .width(10)
            .height(10)
            .fill('#FFFFFF')
        }
        .width(180)
        .height(180)
        .alignContent(Alignment.Top)
        .rotate({ angle: this.angle })
      }
      .width(220)
      .height(220)

      Text(labelOf(this.state))
        .fontSize(15)
        .fontColor('#9FB0C7')
        .margin({ top: 14 })
      if (this.partial.length > 0) {
        Text(this.partial)
          .fontSize(13)
          .fontColor('#00FF88')
          .margin({ top: 8, left: 30, right: 30 })
          .maxLines(2)
          .textAlign(TextAlign.Center)
      }
      if (this.voiceFull) {
        Row() {
          Image($r('app.media.ic_chat')).width(16).height(16).fillColor('#8FA3BD').draggable(false)
          Text('聊天').fontSize(14).fontColor('#C7D2E0').margin({ left: 8 })
        }
        .padding({ left: 18, right: 18, top: 10, bottom: 10 })
        .backgroundColor('#141A24')
        .borderRadius(22)
        .margin({ top: 44 })
        .onClick(() => {
          this.voiceFull = false;
          voicePipeline.cancel();
          router.replaceUrl({ url: 'pages/Chat' });
        })
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#0B0D12')
  }
}
