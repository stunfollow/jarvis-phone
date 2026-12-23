// 语音入口 Ability。
// 第一次拉起：初始化语音闭环并开始听，然后自动最小化。
// 再次拉起：toggle（听 -> 停并发送；思考/播报 -> 取消）；如果回到 idle 就退出。
import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import AbilityConstant from '@ohos.app.ability.AbilityConstant';
import Want from '@ohos.app.ability.Want';
import hilog from '@ohos.hilog';
import commonEventManager from '@ohos.commonEventManager';
import { voicePipeline, STATE_IDLE } from '../services/VoicePipeline';

const TAG: string = 'JarvisVoiceAbility';

export default class VoiceAbility extends UIAbility {
  private win: window.Window | null = null;
  private subscriber: commonEventManager.CommonEventSubscriber | null = null;
  private armOnly: boolean = false;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'onCreate');
    const params = want.parameters;
    this.armOnly = !!params && params['arm'] === 'chat';
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    try {
      this.win = windowStage.getMainWindowSync();
    } catch (error) {
      hilog.error(0x0000, TAG, 'getMainWindow failed: %{public}s', (error as Error).message);
    }
    AppStorage.setOrCreate<boolean>('voiceFull', false);
    this.subscribeEvent();
    // 不加载任何页面：直接起语音，然后立刻收起窗口，屏幕上什么也不出现
    setTimeout(() => {
      this.hideToBackground();
    }, 60);
    if (this.armOnly) {
      // 待命：在前台把识别引擎建好（不录音），这样之后从卡片进来能直接开麦
      voicePipeline.init(this.context).then(() => {
        voicePipeline.warmUp();
      }).catch((e: Error) => {
        hilog.error(0x0000, TAG, 'warm failed: %{public}s', e.message);
      });
      return;
    }
    voicePipeline.init(this.context).then(() => {
      const s = AppStorage.get<string>('voiceState') ?? STATE_IDLE;
      if (s === STATE_IDLE) {
        voicePipeline.startListening();
      }
    }).catch((e: Error) => {
      hilog.error(0x0000, TAG, 'init failed: %{public}s', e.message);
    });
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'onNewWant -> toggle');
    voicePipeline.toggle().then(() => {
      const s = AppStorage.get<string>('voiceState') ?? STATE_IDLE;
      if (s === STATE_IDLE) {
        // 已经取消/结束，直接退出
        setTimeout(() => {
          this.context.terminateSelf((err) => {
            if (err.code) {
              hilog.error(0x0000, TAG, 'terminateSelf: %{public}s', JSON.stringify(err));
            }
          });
        }, 300);
      } else {
        this.hideToBackground();
      }
    }).catch((e: Error) => {
      hilog.error(0x0000, TAG, 'toggle failed: %{public}s', e.message);
    });
  }

  onDestroy(): void {
    hilog.info(0x0000, TAG, 'onDestroy');
    if (this.subscriber) {
      commonEventManager.unsubscribe(this.subscriber);
      this.subscriber = null;
    }
    voicePipeline.cancel();
  }

  // 卡片点击通过公共事件进来：直接切换监听，不经过任何页面
  private subscribeEvent(): void {
    if (this.subscriber) {
      return;
    }
    const info: commonEventManager.CommonEventSubscribeInfo = { events: ['com.ronnie.jarvisphone.VOICE_TOGGLE'] };
    commonEventManager.createSubscriber(info, (err, sub) => {
      if (err && err.code) {
        hilog.error(0x0000, TAG, 'createSubscriber failed: %{public}s', err.message);
        return;
      }
      this.subscriber = sub;
      commonEventManager.subscribe(sub, (e) => {
        hilog.info(0x0000, TAG, 'voice event received -> cardTap');
        voicePipeline.cardTap().catch((error: Error) => {
          hilog.error(0x0000, TAG, 'toggle failed: %{public}s', error.message);
        });
      });
    });
  }

  private hideToBackground(): void {
    if (!this.win) {
      return;
    }
    this.win.minimize().then(() => {
      hilog.info(0x0000, TAG, 'minimize ok');
    }).catch((error: Error) => {
      hilog.error(0x0000, TAG, 'minimize failed: %{public}s', error.message);
    });
  }
}
