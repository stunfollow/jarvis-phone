// 2×4 桌面卡片：小聊天窗。卡片里不打字，整张卡就是一个语音按钮。
// 显示：当前 Agent / Hub / 话题 / 上一问 / 上一次回答；点哪里都开始说话。
import { cardLabel } from '../services/CardBridge';

function stateColor(state: string): string {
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

// 卡片上的 Agent tab
interface CardTab {
  label: string;
  hubId: string;
  agentId: string;
}

@Entry
@Component
struct VoiceCardLarge {
  @LocalStorageProp('state') state: string = 'idle';
  @LocalStorageProp('label') label: string = '待机';
  @LocalStorageProp('agent') agent: string = 'Jarvis';
  @LocalStorageProp('hub') hub: string = '';
  @LocalStorageProp('topic') topic: string = '';
  @LocalStorageProp('user') user: string = '';
  @LocalStorageProp('reply') reply: string = '';
  @LocalStorageProp('hint') hint: string = '点一下说话';
  @LocalStorageProp('tabs') tabsJson: string = '[]';

  // tabs 是 JSON 字符串，每次渲染现解析（卡片里 @Watch 不可靠）
  private tabs(): CardTab[] {
    try {
      return JSON.parse(this.tabsJson) as CardTab[];
    } catch (e) {
      return [];
    }
  }

  // 回答为空时给一句引导
  private bodyText(): string {
    if (this.reply.length > 0) {
      return this.reply;
    }
    if (this.state === 'listening') {
      return '在听…说完再点一下';
    }
    if (this.state === 'thinking') {
      return '思考中…';
    }
    if (this.state === 'pip') {
      return '语音在小窗';
    }
    return '点一下说话，我会直接回答。';
  }

  build() {
    Column() {
      // 顶部就是 Agent tab（没有 tab 时显示 Agent 名），右侧状态
      Row() {
        if (this.tabs().length > 0) {
          ForEach(this.tabs(), (t: CardTab) => {
            Text(t.label)
              .fontSize(10)
              .fontColor(this.agent === t.label ? '#04222A' : '#9FB0C7')
              .fontWeight(this.agent === t.label ? FontWeight.Medium : FontWeight.Normal)
              .maxLines(1)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .backgroundColor(this.agent === t.label ? '#00E5FF' : '#1A2230')
              .borderRadius(8)
              .margin({ right: 5 })
              .onClick(() => {
                postCardAction(this, {
                  action: 'message',
                  params: { 'switchAgent': true, 'hubId': t.hubId, 'agentId': t.agentId }
                });
              })
          }, (t: CardTab) => `${t.hubId}|${t.agentId}`)
        } else {
          Text(this.agent)
            .fontSize(13)
            .fontColor('#E6EDF7')
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
        }
        Blank()
        Circle().width(6).height(6).fill(stateColor(this.state)).margin({ right: 5 })
        Text(this.label).fontSize(10).fontColor(stateColor(this.state))
      }
      .width('100%')

      // 话题名挪到右下角，正文多留一行
      // 上一问
      if (this.user.length > 0) {
        Text(this.user)
          .fontSize(11)
          .fontColor('#8FA3BD')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 6 })
      }

      // 回答正文：占满中间
      Text(this.bodyText())
        .fontSize(12)
        .fontColor('#D5DEEA')
        .lineHeight(17)
        .maxLines(5)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .layoutWeight(1)
        .margin({ top: 4 })

      // 底部：左语音提示，右话题名
      Row() {
        Circle().width(5).height(5).fill(stateColor(this.state)).margin({ right: 6 })
        Text(this.hint).fontSize(10).fontColor(stateColor(this.state))
        Blank()
        if (this.topic.length > 0) {
          Text(this.topic)
            .fontSize(9)
            .fontColor('#4E5A6B')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: '55%' })
        }
      }
      .width('100%')
      .margin({ top: 4 })
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .linearGradient({ angle: 160, colors: [['#233250', 0], ['#0A0E15', 1]] })
    .borderRadius(16)
    .alignItems(HorizontalAlign.Start)
    .onClick(() => {
      // 整张卡：发公共事件切语音，不拉起页面
      postCardAction(this, {
        action: 'message',
        params: { 'from': 'card', 'open': 'voice' }
      });
    })
  }
}
