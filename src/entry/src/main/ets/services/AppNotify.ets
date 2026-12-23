import notificationManager from '@ohos.notificationManager';
import notification from '@ohos.notification';
import wantAgent, { WantAgent } from '@ohos.app.ability.wantAgent';
import hilog from '@ohos.hilog';

const TAG: string = 'AppNotify';

// 统一走「社交通讯」渠道：系统定义该渠道默认 LEVEL_HIGH（状态栏图标 + 横幅 + 声音）。
// 不建渠道直接 publish 时，系统会落到 UNKNOWN_TYPE（65535）对应的 LEVEL_MIN，
// 只在下拉通知栏可见，表现为「静默通知」。
// addSlot 用 notificationManager 的枚举，NotificationRequest.slotType 用 notification 的枚举，
// 两者定义不同，不能混用。
const SLOT_FOR_ADD: notificationManager.SlotType = notificationManager.SlotType.SOCIAL_COMMUNICATION;
const SLOT_FOR_REQUEST: notification.SlotType = notification.SlotType.SOCIAL_COMMUNICATION;

let slotPromise: Promise<boolean> | null = null;
// 点击通知回到 Jarvis App 的 WantAgent，整个进程复用同一个
let clickAgentPromise: Promise<WantAgent | null> | null = null;

function getClickAgent(): Promise<WantAgent | null> {
  if (clickAgentPromise === null) {
    clickAgentPromise = (async (): Promise<WantAgent | null> => {
      try {
        const info: wantAgent.WantAgentInfo = {
          wants: [{ bundleName: 'com.ronnie.jarvisphone', abilityName: 'EntryAbility' }],
          actionType: wantAgent.OperationType.START_ABILITY,
          requestCode: 100,
          actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
        };
        return await wantAgent.getWantAgent(info);
      } catch (e) {
        hilog.warn(0x0000, TAG, 'getWantAgent failed: %{public}s', (e as Error).message);
        clickAgentPromise = null;
        return null;
      }
    })();
  }
  return clickAgentPromise;
}

// 创建渠道只需成功一次；失败时清空缓存，下条通知再试，避免一次失败永久静默。
function ensureSlot(): Promise<boolean> {
  if (slotPromise === null) {
    slotPromise = notificationManager.addSlot(SLOT_FOR_ADD).then(() => {
      return true;
    }).catch((e: Error) => {
      hilog.warn(0x0000, TAG, 'addSlot failed: %{public}s', e.message);
      slotPromise = null;
      return false;
    });
  }
  return slotPromise;
}

// 统一通知出口：所有系统通知都从这里发，避免某个入口漏掉 slotType 又变成静默通知。
// id 相同会覆盖同一条通知；不传则用时间戳生成。返回是否真正发出，便于调用方报告失败。
export async function publishAppNotification(title: string, text: string, id?: number): Promise<boolean> {
  await ensureSlot();
  const clickAgent: WantAgent | null = await getClickAgent();
  try {
    const req: notificationManager.NotificationRequest = {
      id: id !== undefined ? id : Date.now() % 100000,
      slotType: SLOT_FOR_REQUEST,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: text
        }
      },
      wantAgent: clickAgent !== null ? clickAgent : undefined
    };
    await notificationManager.publish(req);
    return true;
  } catch (e) {
    hilog.warn(0x0000, TAG, 'publish notification failed: %{public}s', (e as Error).message);
    return false;
  }
}
