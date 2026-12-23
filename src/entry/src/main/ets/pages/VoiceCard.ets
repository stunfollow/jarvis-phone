// 1×2 桌面卡片：一个圆环 + 状态。点击开始/停止语音。
// 卡片不能放 Dock（系统限制），放桌面第一屏。
import { cardLabel } from '../services/CardBridge';

function colorOf(state: string): string {
  if (state === 'listening') {
    return '#00FF88';
  }
  if (state === 'thinking') {
    return '#FF8800';
  }
  if (state === 'speaking') {
    return '#A78BFA';
  }
  if (state === 'error') {
    return '#FF5A6E';
  }
  return '#00F0FF';
}

function hintOf(state: string): string {
  if (state === 'listening') {
    return '再点一下，结束并发送';
  }
  if (state === 'thinking') {
    return '再点一下，取消';
  }
  if (state === 'speaking') {
    return '再点一下，停止播报';
  }
  return '点一下，开始说话';
}

@Entry
@Component
struct VoiceCard {
  @LocalStorageProp('state') state: string = 'idle';
  @LocalStorageProp('label') label: string = '待机';
  @LocalStorageProp('text') text: string = 'Jarvis';
  @State angle: number = 0;
  @State pulse: number = 1;
  @State ripple: number = 0;

  // 没有文字时回到 Jarvis
  private textLine(): string {
    return this.text.length > 0 ? this.text : 'Jarvis';
  }

  aboutToAppear(): void {
    animateTo({ duration: 2600, curve: Curve.Linear, iterations: -1 }, () => {
      this.angle = 360;
    });
    animateTo({ duration: 1500, curve: Curve.EaseInOut, iterations: -1, playMode: PlayMode.Alternate }, () => {
      this.pulse = 1.1;
    });
    // 涟漪：0 → 1 循环扩散
    animateTo({ duration: 1800, curve: Curve.Linear, iterations: -1 }, () => {
      this.ripple = 1;
    });
  }

  build() {
    Row() {
      // 左：状态图形（卡片不支持连续动画，用形状+颜色区分四种状态）
      Stack() {
        if (this.state === 'listening') {
          // 聆听：实心圆 + 外环
          Circle().width(20).height(20).fill('#00FF88')
          Circle()
            .width(38)
            .height(38)
            .fill(Color.Transparent)
            .stroke('#00FF88')
            .strokeWidth(2)
        } else if (this.state === 'thinking') {
          // 思考：三个点
          Row() {
            Circle().width(7).height(7).fill('#FF8800')
            Circle().width(7).height(7).fill('#FF8800').opacity(0.75).margin({ left: 5 })
            Circle().width(7).height(7).fill('#FF8800').opacity(0.5).margin({ left: 5 })
          }
        } else if (this.state === 'speaking') {
          // 输出：三根声波
          Row() {
            Column().width(5).height(16).borderRadius(2.5).backgroundColor('#A78BFA')
            Column().width(5).height(28).borderRadius(2.5).backgroundColor('#A78BFA').margin({ left: 5 })
            Column().width(5).height(20).borderRadius(2.5).backgroundColor('#A78BFA').margin({ left: 5 })
          }
        } else if (this.state === 'error') {
          // 出错：三角加叹号用红色圆点代替
          Circle().width(18).height(18).fill('#FF5A6E')
        } else {
          // 待机：空心细环
          Circle()
            .width(34)
            .height(34)
            .fill(Color.Transparent)
            .stroke('#00F0FF')
            .strokeWidth(2)
        }
      }
      .width(58)
      .height('100%')
      .onClick(() => {
        postCardAction(this, {
          action: 'message',
          params: { 'from': 'card', 'open': 'voice' }
        });
      })

      // 右：文字区，默认 Jarvis；点一下进 App
      Column() {
        Text(this.textLine())
          .fontSize(12)
          .fontColor('#D5DEEA')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Start)
          .width('100%')
      }
      .layoutWeight(1)
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .padding({ left: 4 })
      .onClick(() => {
        // 说话/思考/播报中：点卡片任意位置都当作打断；待机才进 App
        if (this.state !== 'idle') {
          postCardAction(this, {
            action: 'message',
            params: { 'from': 'card', 'open': 'voice' }
          });
          return;
        }
        postCardAction(this, {
          action: 'router',
          abilityName: 'EntryAbility',
          params: { 'open': 'chat', 'from': 'card' }
        });
      })
    }
    .width('100%')
    .height('100%')
    .padding({ left: 12, right: 12 })
    .linearGradient({ angle: 160, colors: [['#233250', 0], ['#0A0E15', 1]] })
    .borderRadius(14)
  }
}
