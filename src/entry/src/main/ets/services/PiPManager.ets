// PiP 悬浮脸管理：主页面按钮开关，语音状态驱动表情。
import common from '@ohos.app.ability.common';
import { PiPWindow } from '@kit.ArkUI';
import hilog from '@ohos.hilog';
import { PiPFaceController } from './PiPFace';

const TAG: string = 'JarvisPiP';

class PiPManager {
  private pip: PiPWindow.PiPController | null = null;
  private face: PiPFaceController = new PiPFaceController();
  private controller: XComponentController | null = null;
  private active: boolean = false;
  private ctx: common.UIAbilityContext | null = null;
  private resumeCb: () => void = () => {};
  private pauseCb: () => void = () => {};
  private toggleCb: () => void = () => {};
  private previousCb: () => void = () => {};
  private nextCb: () => void = () => {};

  setComponent(c: XComponentController): void {
    this.controller = c;
  }

  setResumeHandler(cb: () => void): void {
    this.resumeCb = cb;
  }

  setPauseHandler(cb: () => void): void {
    this.pauseCb = cb;
  }

  setToggleHandler(cb: () => void): void {
    this.toggleCb = cb;
  }

  setPreviousHandler(cb: () => void): void {
    this.previousCb = cb;
  }

  setNextHandler(cb: () => void): void {
    this.nextCb = cb;
  }

  // 文字模式用 300x400，全双工保持 200x200；只改内容比例，实际窗口大小由系统决定
  setMode(mode: string): void {
    if (!this.pip) {
      return;
    }
    try {
      if (mode === 'text') {
        this.pip.updateContentSize(300, 400);
      } else {
        this.pip.updateContentSize(200, 200);
      }
    } catch (e) {
      hilog.warn(0x0000, TAG, 'update size failed: %{public}s', (e as Error).message);
    }
  }

  setPlayEnabled(on: boolean): void {
    if (!this.pip) {
      return;
    }
    try {
      this.pip.setPiPControlEnabled(PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE, on);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'set play enabled failed: %{public}s', (e as Error).message);
    }
  }

  setPlayState(on: boolean): void {
    if (this.pip) {
      try {
        this.pip.updatePiPControlStatus(PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
          on ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE);
      } catch (e) {
        hilog.warn(0x0000, TAG, 'update status failed: %{public}s', (e as Error).message);
      }
    }
  }

  isActive(): boolean {
    return this.active;
  }

  async open(ctx: common.UIAbilityContext): Promise<boolean> {
    if (this.active) {
      return true;
    }
    // 卡片模式下 Chat 页面可能还没执行 aboutToAppear，等 controller 最多 2 秒
    for (let i = 0; i < 20 && !this.controller; i++) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(resolve, 100);
      });
    }
    if (!this.controller) {
      hilog.warn(0x0000, TAG, 'no XComponent controller');
      return false;
    }
    // 快捷方式冷启动时 XComponent 可能还没创建 surface，直接建 PiP 会失败
    for (let i = 0; i < 20; i++) {
      try {
        if (this.controller.getXComponentSurfaceId().length > 0) {
          break;
        }
      } catch (e) {
        // surface 还没建好会抛异常，继续等
      }
      await new Promise<void>((resolve: () => void) => {
        setTimeout(resolve, 100);
      });
    }
    this.ctx = ctx;
    // 每次打开小窗默认全双工，清掉上一次的话题列表
    AppStorage.setOrCreate<string>('voiceModeKind', 'duplex');
    AppStorage.setOrCreate<string[]>('voiceTopicList', []);
    AppStorage.setOrCreate<number>('voiceTopicPage', 0);
    try {
      this.pip = await PiPWindow.create({
        context: ctx,
        componentController: this.controller,
        customUIController: this.face,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        controlGroups: [PiPWindow.VideoPlayControlGroup.VIDEO_PREVIOUS_NEXT],
        contentWidth: 200,
        contentHeight: 200,
        defaultWindowSizeType: 1
      });
      this.pip.on('stateChange', (state: PiPWindow.PiPState, reason: string) => {
        hilog.info(0x0000, TAG, 'state=%{public}d %{public}s', state, reason);
        if (state === PiPWindow.PiPState.STOPPED) {
          this.active = false;
          this.pip = null;
          AppStorage.setOrCreate<boolean>('pipActive', false);
        }
      });
      this.pip.on('controlEvent', (param: PiPWindow.ControlEventParam) => {
        hilog.info(0x0000, TAG, 'control type=%{public}d status=%{public}d', param.controlType, param.status ?? -1);
        if (param.controlType === PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE) {
          this.toggleCb();
        } else if (param.controlType === PiPWindow.PiPControlType.VIDEO_PREVIOUS) {
          this.previousCb();
        } else if (param.controlType === PiPWindow.PiPControlType.VIDEO_NEXT) {
          this.nextCb();
        }
      });
      await this.pip.startPiP();
      this.pip.updateContentSize(200, 200);
      try {
        this.pip.on('pipWindowSizeChange', (size: PiPWindow.PiPWindowSize) => {
          hilog.info(0x0000, TAG, 'window size %{public}dx%{public}d scale=%{public}f',
            size.width, size.height, size.scale);
        });
      } catch (e) {
        hilog.warn(0x0000, TAG, 'size listener failed: %{public}s', (e as Error).message);
      }
      this.active = true;
      AppStorage.setOrCreate<boolean>('pipActive', true);
      this.update();
      hilog.info(0x0000, TAG, 'open ok');
      return true;
    } catch (e) {
      hilog.error(0x0000, TAG, 'open failed: %{public}s', (e as Error).message);
      this.active = false;
      this.pip = null;
      AppStorage.setOrCreate<boolean>('pipActive', false);
      return false;
    }
  }

  async close(): Promise<void> {
    if (this.pip) {
      try {
        await this.pip.stopPiP();
      } catch (e) {
        hilog.warn(0x0000, TAG, 'stop failed: %{public}s', (e as Error).message);
      }
    }
    this.pip = null;
    this.active = false;
    AppStorage.setOrCreate<boolean>('pipActive', false);
    AppStorage.setOrCreate<string>('voiceModeKind', 'duplex');
    AppStorage.setOrCreate<string[]>('voiceTopicList', []);
    AppStorage.setOrCreate<number>('voiceTopicPage', 0);

  }

  update(): void {
    this.face.update(
      AppStorage.get<string>('voiceModeKind') ?? 'duplex',
      AppStorage.get<string>('voiceState') ?? 'idle',
      AppStorage.get<string>('voiceUser') ?? '',
      AppStorage.get<string>('voiceReply') ?? '',
      AppStorage.get<string>('voicePartial') ?? '',
      AppStorage.get<string[]>('voiceTopicList') ?? [],
      AppStorage.get<number>('voiceTopicPage') ?? 0,
      AppStorage.get<string>('agentLabel') ?? '',
      AppStorage.get<string>('voiceContext') ?? ''
    );
  }
}

export const piPManager = new PiPManager();
