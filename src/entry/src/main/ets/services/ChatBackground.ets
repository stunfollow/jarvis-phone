// 聊天发送期间的常驻后台：手机切后台时不让网络请求被系统挂起
import common from '@ohos.app.ability.common';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import wantAgent from '@ohos.app.ability.wantAgent';
import hilog from '@ohos.hilog';
import { publishAppNotification } from './AppNotify';

const TAG = 'JarvisChatBg';

class ChatBackground {
  private running: boolean = false;

  async start(ctx: common.UIAbilityContext): Promise<void> {
    if (this.running) {
      return;
    }
    try {
      const want: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: 'com.ronnie.jarvisphone', abilityName: 'EntryAbility' }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 20,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent = await wantAgent.getWantAgent(want);
      await backgroundTaskManager.startBackgroundRunning(ctx, ['dataTransfer'], agent);
      this.running = true;
      hilog.info(0x0000, TAG, 'background start');
    } catch (e) {
      hilog.warn(0x0000, TAG, 'background start failed: %{public}s', (e as Error).message);
    }
  }

  async stop(ctx: common.UIAbilityContext | null): Promise<void> {
    if (!this.running || !ctx) {
      this.running = false;
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
      hilog.info(0x0000, TAG, 'background stop');
    } catch (e) {
      hilog.warn(0x0000, TAG, 'background stop failed: %{public}s', (e as Error).message);
    }
    this.running = false;
  }
}

export const chatBackground: ChatBackground = new ChatBackground();

// 后台完成通知；通知权限在 EntryAbility 启动时申请
export async function notifyBackgroundDone(title: string, text: string): Promise<void> {
  // 统一走 AppNotify：社交通讯渠道，带横幅 + 声音
  await publishAppNotification(title || 'Jarvis', text || '回答完成', 1001);
}
