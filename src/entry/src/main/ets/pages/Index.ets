// 主界面：一个大圆环，点一下开始说话；下面是最近一轮对话和聊天/设置入口。
import common from '@ohos.app.ability.common';
import router from '@ohos.router';
import { voicePipeline, STATE_IDLE, STATE_LISTENING, STATE_THINKING, STATE_SPEAKING, STATE_ERROR } from '../services/VoicePipeline';

function stateColor(s: string): string {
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

function stateLabel(s: string): string {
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
  return '点一下，开始说话';
}

@Component
struct VoiceOrb {
  @Prop state: string = STATE_IDLE;
  @State angle: number = 0;
  @State pulse: number = 1;

  aboutToAppear(): void {
    animateTo({ duration: 2600, curve: Curve.Linear, iterations: -1 }, () => {
      this.angle = 360;
    });
    animateTo({ duration: 1100, curve: Curve.EaseInOut, iterations: -1, playMode: PlayMode.Alternate }, () => {
      this.pulse = 1.05;
    });
  }

  build() {
    Stack() {
      // 外发光
      Circle()
        .width(230)
        .height(230)
        .fill(stateColor(this.state))
        .opacity(0.10)
        .scale({ x: this.pulse, y: this.pulse })
        .blur(18)
      // 主环
      Circle()
        .width(196)
        .height(196)
        .fill(Color.Transparent)
        .stroke(stateColor(this.state))
        .strokeWidth(9)
        .scale({ x: this.pulse, y: this.pulse })
      // 内环
      Circle()
        .width(150)
        .height(150)
        .fill(Color.Transparent)
        .stroke(stateColor(this.state))
        .strokeWidth(2)
        .opacity(0.35)
      // 旋转的扫描点
      Stack() {
        Circle()
          .width(12)
          .height(12)
          .fill('#FFFFFF')
          .shadow({ radius: 10, color: stateColor(this.state), offsetX: 0, offsetY: 0 })
      }
      .width(196)
      .height(196)
      .alignContent(Alignment.Top)
      .rotate({ angle: this.angle })
      // 中心状态点
      Circle()
        .width(54)
        .height(54)
        .fill(stateColor(this.state))
        .opacity(0.18)
      Circle()
        .width(14)
        .height(14)
        .fill(stateColor(this.state))
    }
    .width(240)
    .height(240)
  }
}

@Entry
@Component
struct Index {
  @StorageLink('voiceState') voiceState: string = STATE_IDLE;
  @StorageLink('voicePartial') partial: string = '';
  @StorageLink('voiceUser') userText: string = '';
  @StorageLink('voiceReply') reply: string = '';
  @StorageLink('voiceError') errorText: string = '';
  @StorageLink('hubName') hubName: string = '未配置';

  aboutToAppear(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    voicePipeline.init(ctx).catch((e: Error) => {
      this.errorText = e.message;
    });
  }

  private onOrbTap(): void {
    voicePipeline.toggle();
  }

  build() {
    Column() {
      // 顶部
      Row() {
        Text('JARVIS').fontSize(20).fontWeight(FontWeight.Bold).fontColor('#E6EDF7')
        Blank()
        Row() {
          Circle().width(8).height(8).fill(this.hubName === '未配置' ? '#FF5A6E' : '#00FF88')
          Text(this.hubName).fontSize(12).fontColor('#9FB0C7').margin({ left: 6 })
        }
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .backgroundColor('#121722')
        .borderRadius(14)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 14 })

      // 中间圆环
      Column() {
        Stack() {
          VoiceOrb({ state: this.voiceState })
        }
        .onClick(() => {
          this.onOrbTap();
        })
        Text(stateLabel(this.voiceState))
          .fontSize(15)
          .fontColor('#9FB0C7')
          .margin({ top: 18 })
        if (this.voiceState === STATE_LISTENING && this.partial.length > 0) {
          Text(this.partial)
            .fontSize(14)
            .fontColor('#00FF88')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 10, left: 30, right: 30 })
            .textAlign(TextAlign.Center)
        }
        if (this.voiceState === STATE_ERROR && this.errorText.length > 0) {
          Text(this.errorText)
            .fontSize(13)
            .fontColor('#FF5A6E')
            .margin({ top: 10, left: 30, right: 30 })
            .textAlign(TextAlign.Center)
        }
      }
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)

      // 最近一轮
      Column() {
        if (this.userText.length > 0) {
          Text(`你：${this.userText}`)
            .fontSize(13)
            .fontColor('#7C8AA0')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ bottom: 6 })
        }
        if (this.reply.length > 0) {
          Text(this.reply)
            .fontSize(14)
            .fontColor('#E6EDF7')
            .maxLines(4)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .width('100%')
      .padding({ left: 24, right: 24, bottom: 16 })
      .alignItems(HorizontalAlign.Start)

      // 底部入口
      Row() {
        Button('聊天')
          .layoutWeight(1)
          .height(46)
          .fontSize(15)
          .backgroundColor('#121722')
          .fontColor('#E6EDF7')
          .onClick(() => {
            router.pushUrl({ url: 'pages/Chat' });
          })
        Button('设置')
          .layoutWeight(1)
          .height(46)
          .fontSize(15)
          .backgroundColor('#121722')
          .fontColor('#E6EDF7')
          .margin({ left: 12 })
          .onClick(() => {
            router.pushUrl({ url: 'pages/Settings' });
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B0D12')
  }
}
