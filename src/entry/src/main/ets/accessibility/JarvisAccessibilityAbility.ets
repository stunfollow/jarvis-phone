// 无障碍扩展：让 JARVIS 读屏 + 代点。
// 能力通过系统「设置 → 辅助功能 → JARVIS 屏幕助手」由用户手动开启。
// 读屏结果写到应用沙箱 filesDir/a11y_screen.json，主进程按需读取；
// 点按通过公共事件驱动：A11Y_CLICK（text=要点的文字），结果回 A11Y_RESULT。
import { AccessibilityExtensionAbility, AccessibilityEvent, AccessibilityElement, GesturePath, GesturePoint } from '@kit.AccessibilityKit';
import commonEventManager from '@ohos.commonEventManager';
import hilog from '@ohos.hilog';
import fs from '@ohos.file.fs';

const TAG: string = 'JarvisA11y';
const CLICK_EVENT: string = 'com.ronnie.jarvisphone.A11Y_CLICK';
const DUMP_EVENT: string = 'com.ronnie.jarvisphone.A11Y_DUMP';
const RESULT_EVENT: string = 'com.ronnie.jarvisphone.A11Y_RESULT';
const SCREEN_FILE: string = 'a11y_screen.json';
const MAX_NODES: number = 200;

interface A11yNode {
  text: string;
  type: string;
  clickable: boolean;
}

interface ScreenDump {
  time: number;
  bundle: string;
  nodes: A11yNode[];
}

interface ProbeWindow {
  bundle: string;
  texts: string[];
}

interface NotifProbe {
  time: number;
  eventType: string;
  windows: ProbeWindow[];
}

class JarvisAccessibilityAbility extends AccessibilityExtensionAbility {
  private sub: commonEventManager.CommonEventSubscriber | null = null;
  private dumping: boolean = false;
  private lastDump: number = 0;

  onConnect(): void {
    hilog.info(0x0000, TAG, 'connected');
    this.subscribe();
    this.dump();
  }

  onDisconnect(): void {
    hilog.info(0x0000, TAG, 'disconnected');
    if (this.sub) {
      commonEventManager.unsubscribe(this.sub);
      this.sub = null;
    }
  }

  onAccessibilityEvent(event: AccessibilityEvent): void {
    const et: string = String(event.eventType);
    if (et.toLowerCase().indexOf('notification') >= 0) {
      this.probeNotification(et);
    }
    // 界面变化后稍等再读，避免读到大半截
    const now: number = Date.now();
    if (now - this.lastDump < 700) {
      return;
    }
    this.lastDump = now;
    setTimeout(() => {
      this.dump();
    }, 300);
  }

  // 诊断探针：收到通知相关无障碍事件时，把当前所有窗口的文本写到沙箱文件，
  // 用来验证「无障碍通道能否抓到通知横幅」（工单 I-20261215-fan.mate-001）。
  private async probeNotification(eventType: string): Promise<void> {
    try {
      const roots: AccessibilityElement[] = await this.context.getWindows();
      const out: ProbeWindow[] = [];
      for (const root of roots) {
        const bundle: string = await this.strAttr(root, 'bundleName');
        const texts: string[] = [];
        const stack: AccessibilityElement[] = [root];
        let guard: number = 0;
        while (stack.length > 0 && texts.length < 40 && guard < 200) {
          guard++;
          const el: AccessibilityElement = stack.pop() as AccessibilityElement;
          const text: string = await this.labelOf(el);
          if (text.length > 0) {
            texts.push(text);
          }
          const kids: AccessibilityElement[] = await this.children(el);
          for (let i = kids.length - 1; i >= 0; i--) {
            stack.push(kids[i]);
          }
        }
        out.push({ bundle: bundle, texts: texts });
      }
      const payload: NotifProbe = { time: Date.now(), eventType: eventType, windows: out };
      const path: string = `${this.context.filesDir}/a11y_notif_probe.json`;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, JSON.stringify(payload));
      fs.closeSync(file);
      hilog.info(0x0000, TAG, 'probe %{public}s windows=%{public}d', eventType, out.length);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'probe failed: %{public}s', (e as Error).message);
    }
  }

  private subscribe(): void {
    if (this.sub) {
      return;
    }
    const info: commonEventManager.CommonEventSubscribeInfo = { events: [CLICK_EVENT, DUMP_EVENT] };
    commonEventManager.createSubscriber(info, (err, sub) => {
      if (err && err.code) {
        hilog.error(0x0000, TAG, 'createSubscriber failed: %{public}s', err.message);
        return;
      }
      this.sub = sub;
      commonEventManager.subscribe(sub, (e, data) => {
        if (e && e.code) {
          return;
        }
        const p = data.parameters;
        const text: string = p && typeof p['text'] === 'string' ? p['text'] as string : '';
        if (data.event === DUMP_EVENT || text.length === 0) {
          this.dump();
          return;
        }
        hilog.info(0x0000, TAG, 'click request: %{public}s', text);
        this.clickByText(text);
      });
    });
  }

  private reply(ok: boolean, message: string): void {
    commonEventManager.publish(RESULT_EVENT, { parameters: { 'ok': ok, 'message': message } },
      (err) => {
        if (err && err.code) {
          hilog.warn(0x0000, TAG, 'reply failed: %{public}s', err.message);
        }
      });
  }

  private async strAttr(el: AccessibilityElement, key: 'text' | 'hintText' | 'description' | 'componentType' | 'bundleName'): Promise<string> {
    try {
      const v: string = await el.attributeValue(key);
      return typeof v === 'string' ? v : '';
    } catch (e) {
      return '';
    }
  }

  private async boolAttr(el: AccessibilityElement, key: 'clickable'): Promise<boolean> {
    try {
      const v: boolean = await el.attributeValue(key);
      return v === true;
    } catch (e) {
      return false;
    }
  }

  private async children(el: AccessibilityElement): Promise<AccessibilityElement[]> {
    try {
      const list: AccessibilityElement[] = await el.attributeValue('children');
      return list ? list : [];
    } catch (e) {
      return [];
    }
  }

  private labelOf(el: AccessibilityElement): Promise<string> {
    return this.strAttr(el, 'text').then((text: string) => {
      if (text.length > 0) {
        return text;
      }
      return this.strAttr(el, 'hintText').then((hint: string) => {
        if (hint.length > 0) {
          return hint;
        }
        return this.strAttr(el, 'description');
      });
    });
  }

  private async dump(): Promise<void> {
    if (this.dumping) {
      return;
    }
    this.dumping = true;
    try {
      const root: AccessibilityElement = await this.context.getWindowRootElement();
      const nodes: A11yNode[] = [];
      const stack: AccessibilityElement[] = [root];
      let bundle: string = '';
      while (stack.length > 0 && nodes.length < MAX_NODES) {
        const el: AccessibilityElement = stack.pop() as AccessibilityElement;
        if (bundle.length === 0) {
          bundle = await this.strAttr(el, 'bundleName');
        }
        const text: string = await this.labelOf(el);
        if (text.length > 0) {
          nodes.push({
            text: text,
            type: await this.strAttr(el, 'componentType'),
            clickable: await this.boolAttr(el, 'clickable')
          });
        }
        const kids: AccessibilityElement[] = await this.children(el);
        for (let i = kids.length - 1; i >= 0; i--) {
          stack.push(kids[i]);
        }
      }
      const payload: ScreenDump = { time: Date.now(), bundle: bundle, nodes: nodes };
      this.writeScreen(payload);
      hilog.info(0x0000, TAG, 'dump %{public}s nodes=%{public}d', bundle, nodes.length);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'dump failed: %{public}s', (e as Error).message);
    } finally {
      this.dumping = false;
    }
  }

  private writeScreen(payload: ScreenDump): void {
    try {
      const path: string = `${this.context.filesDir}/${SCREEN_FILE}`;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, JSON.stringify(payload));
      fs.closeSync(file);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'write screen failed: %{public}s', (e as Error).message);
    }
  }

  // 按文字找元素：自身可点就点，否则沿 parent 往上找可点的祖先；
  // 再不行就按元素中心注入一次点按手势。
  private async clickByText(target: string): Promise<void> {
    try {
      const root: AccessibilityElement = await this.context.getWindowRootElement();
      const stack: AccessibilityElement[] = [root];
      while (stack.length > 0) {
        const el: AccessibilityElement = stack.pop() as AccessibilityElement;
        const label: string = await this.labelOf(el);
        if (label.length > 0 && label.indexOf(target) >= 0) {
          if (await this.clickElement(el)) {
            this.reply(true, `已点按：${label}`);
            return;
          }
        }
        const kids: AccessibilityElement[] = await this.children(el);
        for (let i = kids.length - 1; i >= 0; i--) {
          stack.push(kids[i]);
        }
      }
      this.reply(false, `没找到：${target}`);
    } catch (e) {
      this.reply(false, `点按失败：${(e as Error).message}`);
    }
  }

  private async clickElement(el: AccessibilityElement): Promise<boolean> {
    let cur: AccessibilityElement | null = el;
    for (let i = 0; i < 6 && cur !== null; i++) {
      if (await this.boolAttr(cur, 'clickable')) {
        try {
          await cur.performAction('click');
          return true;
        } catch (e) {
          break;
        }
      }
      try {
        cur = await cur.attributeValue('parent');
      } catch (e) {
        cur = null;
      }
    }
    // 没找到可点的祖先：按元素中心点一下
    try {
      const rect = await el.attributeValue('rect');
      const x: number = rect.left + rect.width / 2;
      const y: number = rect.top + rect.height / 2;
      const path: GesturePath = new GesturePath(100);
      const point: GesturePoint = new GesturePoint(x, y);
      path.points.push(point);
      this.context.injectGestureSync(path);
      return true;
    } catch (e) {
      return false;
    }
  }
}

export default JarvisAccessibilityAbility;
