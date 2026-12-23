// PiP 悬浮脸：全双工显示眼睛/嘴巴 + 底部文字；文字模式显示「文字」角标、话题列表和回复。
// 听写时只显示 ASR，播报时只显示 TTS；全双工播报结束 5 秒后文字消失，文字模式保留到下一次操作。
import { BuilderNode, NodeController, FrameNode, UIContext } from '@kit.ArkUI';

export interface FaceParams {
  mode: string;
  state: string;
  user: string;
  reply: string;
  partial: string;
  topics: string;
  topicPage: number;
  agent: string;
  history: string;
}

@Builder
function faceBuilder(params: FaceParams) {
  FaceView({
    mode: params.mode,
    state: params.state,
    user: params.user,
    reply: params.reply,
    partial: params.partial,
    topics: params.topics,
    topicPage: params.topicPage,
    agent: params.agent,
    history: params.history
  })
}

const FACE_WRAP = wrapBuilder(faceBuilder);

@Component
struct FaceView {
  @Prop @Watch('onMode') mode: string = 'duplex';
  @Prop @Watch('onState') state: string = 'idle';
  @Prop user: string = '';
  @Prop @Watch('onReply') reply: string = '';
  @Prop @Watch('onPartial') partial: string = '';
  @Prop topics: string = '';
  @Prop topicPage: number = 0;
  @Prop agent: string = '';
  @Prop @Watch('onHistory') history: string = '';
  @State blink: boolean = false;
  @State mouth: number = 0;
  @State @Watch('onText') text: string = '';
  private blinkTimer: number = -1;
  private mouthTimer: number = -1;
  private clearTimer: number = -1;
  private textScroller: Scroller = new Scroller();

  aboutToAppear(): void {
    this.blinkTimer = setInterval(() => {
      if (this.state === 'idle' || this.state === 'listening') {
        this.blink = true;
        setTimeout(() => {
          this.blink = false;
        }, 140);
      }
    }, 3600);
    this.mouthTimer = setInterval(() => {
      if (this.state === 'speaking') {
        this.mouth = this.mouth === 0 ? 1 : 0;
      } else {
        this.mouth = 0;
      }
    }, 220);
    this.scrollBottom();
  }

  aboutToDisappear(): void {
    if (this.blinkTimer >= 0) {
      clearInterval(this.blinkTimer);
    }
    if (this.mouthTimer >= 0) {
      clearInterval(this.mouthTimer);
    }
    this.cancelClear();
  }

  // 文字区默认贴底：上下文在上、当前 ASR/回复在下；内容更新后延迟一拍再滚，
  // 等布局把新文本算完，否则 scrollEdge 会滚到旧高度。
  private scrollBottom(): void {
    setTimeout(() => {
      try {
        this.textScroller.scrollEdge(Edge.Bottom);
      } catch (e) {
        // PiP 内容区偶尔还没完成布局，下一次更新再滚
      }
    }, 40);
  }

  private onText(): void {
    this.scrollBottom();
  }

  private onHistory(): void {
    this.scrollBottom();
  }

  private cancelClear(): void {
    if (this.clearTimer >= 0) {
      clearTimeout(this.clearTimer);
      this.clearTimer = -1;
    }
  }

  private scheduleClear(): void {
    // 文字模式保留回复，直到下一次说话/切模式
    if (this.mode === 'text') {
      return;
    }
    this.cancelClear();
    this.clearTimer = setTimeout(() => {
      this.clearTimer = -1;
      this.text = '';
    }, 5000);
  }

  private onMode(): void {
    if (this.mode === 'text') {
      this.cancelClear();
      if (this.reply.length > 0 && this.text.length === 0) {
        this.text = this.reply;
      }
      this.scrollBottom();
      return;
    }
    if (this.text.length === 0 && this.reply.length > 0) {
      this.text = this.reply;
    }
    this.scheduleClear();
    this.scrollBottom();
  }

  private onState(): void {
    if (this.mode === 'text') {
      if (this.state === 'listening') {
        this.text = this.partial.length > 0 ? this.partial : '正在听…';
        return;
      }
      if (this.state === 'thinking') {
        this.text = '思考中…';
        return;
      }
      if (this.reply.length > 0) {
        this.text = this.reply;
      }
      return;
    }
    if (this.state === 'speaking') {
      this.cancelClear();
      if (this.reply.length > 0) {
        this.text = this.reply;
      }
      return;
    }
    if (this.state === 'listening') {
      if (this.partial.length > 0) {
        this.cancelClear();
        this.text = this.partial;
      } else {
        this.scheduleClear();
      }
      return;
    }
    if (this.state === 'thinking') {
      return;
    }
    this.scheduleClear();
  }

  private onReply(): void {
    if (this.mode === 'text' || this.state === 'speaking') {
      if (this.reply.length > 0) {
        this.cancelClear();
        this.text = this.reply;
      }
    }
  }

  private onPartial(): void {
    if (this.state === 'listening' && this.partial.length > 0) {
      this.cancelClear();
      this.text = this.partial;
    }
  }

  private eyeColor(): string {
    if (this.state === 'thinking') {
      return '#FFB020';
    }
    if (this.state === 'speaking') {
      return '#A78BFA';
    }
    if (this.state === 'listening') {
      return '#00FF88';
    }
    return '#00F0FF';
  }

  private glowColor(alpha: string): string {
    return alpha + this.eyeColor().substring(1);
  }

  private eyeHeight(): number {
    if (this.blink) {
      return 14;
    }
    if (this.state === 'listening') {
      return 120;
    }
    if (this.state === 'thinking') {
      return 96;
    }
    return 132;
  }

  private smallEyeHeight(): number {
    if (this.blink) {
      return 5;
    }
    if (this.state === 'listening') {
      return 26;
    }
    if (this.state === 'thinking') {
      return 18;
    }
    return 20;
  }

  private mouthHeight(): number {
    if (this.state === 'speaking') {
      return this.mouth === 0 ? 18 : 52;
    }
    if (this.state === 'listening') {
      return 12;
    }
    return 14;
  }

  private mouthWidth(): number {
    if (this.state === 'speaking') {
      return this.mouth === 0 ? 112 : 76;
    }
    if (this.state === 'listening') {
      return 52;
    }
    return 84;
  }

  @Builder
  glassBackground() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 165,
          colors: [['#26375A', 0.0], ['#1A2740', 0.42], ['#0E1523', 0.78], ['#090D14', 1.0]]
        })
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 35,
          colors: [['#14FFFFFF', 0.0], ['#06FFFFFF', 0.45], ['#00FFFFFF', 1.0]]
        })
      Column()
        .width('100%')
        .height('100%')
        .radialGradient({
          center: ['50%', '38%'],
          radius: 250,
          colors: [[this.glowColor('#22'), 0.0], ['#00000000', 1.0]]
        })
      Column()
        .width('100%')
        .height('100%')
        .backgroundImage($r('app.media.pip_grain'), ImageRepeat.XY)
      Column()
        .width('100%')
        .height('100%')
        .radialGradient({
          center: ['50%', '45%'],
          radius: 460,
          colors: [['#00000000', 0.0], ['#00000000', 0.55], ['#33000000', 1.0]]
        })
      Column()
        .width('100%')
        .height(12)
        .linearGradient({
          angle: 180,
          colors: [['#26FFFFFF', 0.0], ['#00FFFFFF', 1.0]]
        })
        .position({ x: 0, y: 0 })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  duplexLayout() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        Row() {
          Column()
            .width(112)
            .height(this.eyeHeight())
            .borderRadius(56)
            .backgroundColor(this.eyeColor())
            .shadow({ radius: 26, color: this.glowColor('#66') })
          Column()
            .width(112)
            .height(this.eyeHeight())
            .borderRadius(56)
            .backgroundColor(this.eyeColor())
            .shadow({ radius: 26, color: this.glowColor('#66') })
            .margin({ left: 48 })
        }
        .height(150)
        .alignItems(VerticalAlign.Center)

        Column()
          .width(this.mouthWidth())
          .height(this.mouthHeight())
          .borderRadius(this.mouthHeight() / 2)
          .backgroundColor(this.eyeColor())
          .shadow({ radius: 18, color: this.glowColor('#66') })
          .margin({ top: 16 })
          .opacity(0.9)
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .padding({ bottom: 110 })

      if (this.text.length > 0) {
        Text(this.text)
          .fontSize(36)
          .fontColor('#FFFFFF')
          .textAlign(TextAlign.Center)
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .padding({ left: 10, right: 10, top: 8, bottom: 14 })
          .backgroundColor('#99000000')
          .borderRadius(16)
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  smallFace() {
    Row({ space: 8 }) {
      Column()
        .width(18)
        .height(this.smallEyeHeight())
        .borderRadius(9)
        .backgroundColor(this.eyeColor())
        .shadow({ radius: 10, color: this.glowColor('#66') })
      Column()
        .width(18)
        .height(this.smallEyeHeight())
        .borderRadius(9)
        .backgroundColor(this.eyeColor())
        .shadow({ radius: 10, color: this.glowColor('#66') })
    }
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  textLayout() {
    Column() {
      Row({ space: 8 }) {
        this.smallFace()
        Text(this.agent.length > 0 ? this.agent : 'Jarvis')
          .fontSize(16)
          .fontColor('#E6EDF7')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text('文字')
          .fontSize(13)
          .fontColor('#04222A')
          .backgroundColor('#00E5FF')
          .borderRadius(10)
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      // 顶部只留系统按钮的高度；右侧 72 给关闭/放大按钮，避免重叠
      .padding({ left: 16, right: 72, top: 30, bottom: 8 })

      Divider()
        .color('#1EFFFFFF')
        .strokeWidth(1)
        .margin({ left: 12, right: 12 })

      if (this.topics.length > 0) {
        Column() {
          Text(this.topicPage > 0 ? `话题（第${this.topicPage + 1}页）` : '话题')
            .fontSize(13)
            .fontColor('#7C8AA0')
            .width('100%')
            .margin({ bottom: 4 })
          Text(this.topics)
            .fontSize(18)
            .fontColor('#E6EDF7')
            .lineHeight(26)
            .maxLines(12)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 16, right: 16, top: 10 })
      } else {
        Column() {
          Scroll(this.textScroller) {
            Column({ space: 8 }) {
              if (this.history.length > 0) {
                Text(this.history)
                  .fontSize(28)
                  .fontColor('#9FB0C6')
                  .lineHeight(38)
                  .width('100%')
              }
              if (this.text.length > 0) {
                Text(this.text)
                  .fontSize(28)
                  .fontColor('#FFFFFF')
                  .textAlign(TextAlign.Start)
                  .lineHeight(38)
                  .width('100%')
              } else if (this.history.length === 0) {
                Text('点播放开始说话')
                  .fontSize(20)
                  .fontColor('#7C8AA0')
                  .width('100%')
              }
            }
            .width('100%')
            .constraintSize({ minHeight: '100%' })
            .justifyContent(FlexAlign.End)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.None)
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 16, right: 16, top: 8, bottom: 4 })
      }

      Text('播放/暂停：说话/发送　上切：全双工　下切：换 Agent')
        .fontSize(11)
        .fontColor('#7C8AA0')
        .width('100%')
        .textAlign(TextAlign.Center)
        .lineHeight(16)
        .padding({ left: 8, right: 8, bottom: 10 })
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      this.glassBackground()
      if (this.mode === 'text') {
        this.textLayout()
      } else {
        this.duplexLayout()
      }
    }
    .width('100%')
    .height('100%')
    .border({ width: 1, color: '#1AFFFFFF' })
    .borderRadius(46)
    .clip(true)
  }
}

export class PiPFaceController extends NodeController {
  private builder: BuilderNode<[FaceParams]> | null = null;

  makeNode(uiContext: UIContext): FrameNode | null {
    this.builder = new BuilderNode<[FaceParams]>(uiContext);
    this.builder.build(FACE_WRAP, {
      mode: 'duplex',
      state: 'idle',
      user: '',
      reply: '',
      partial: '',
      topics: '',
      topicPage: 0,
      agent: '',
      history: ''
    });
    return this.builder.getFrameNode();
  }

  update(mode: string, state: string, user: string, reply: string, partial: string,
    topics: string[], topicPage: number, agent: string, history: string): void {
    if (this.builder) {
      this.builder.update({
        mode: mode,
        state: state,
        user: user,
        reply: reply,
        partial: partial,
        topics: topics.join('\n'),
        topicPage: topicPage,
        agent: agent,
        history: history
      });
    }
  }
}
