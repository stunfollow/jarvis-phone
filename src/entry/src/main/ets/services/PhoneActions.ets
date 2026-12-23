// 手机动作桥：解析 Agent 回复里的 [[phone:{...}]]，在手机上执行系统动作。
// 只接受白名单动作；不执行任意脚本，不模拟点击第三方 App 内部按钮。
import common from '@ohos.app.ability.common';
import { audio } from '@kit.AudioKit';
import { camera } from '@kit.CameraKit';
import pasteboard from '@ohos.pasteboard';
import promptAction from '@ohos.promptAction';
import hilog from '@ohos.hilog';
import { settingsStore } from './SettingsStore';
import { publishAppNotification } from './AppNotify';
import { systemBridge } from './SystemBridgeManager';
import { SysBridgeClient } from 'sysbridge-common';

const TAG: string = 'JarvisPhoneAction';

export interface PhoneCommand {
  action: string;
  target?: string;
  url?: string;
  number?: string;
  body?: string;
  title?: string;
  text?: string;
  level?: number;
  on?: boolean;
  hour?: number;
  minute?: number;
  lat?: number;
  lon?: number;
  destination?: string;
  query?: string;
}

export interface PhoneResult {
  ok: boolean;
  message: string;
}

interface AppTarget {
  bundle: string;
  ability: string;
}

// 手机已安装的常用 App。别名按小写匹配；更具体的名字放在前面。
function appTarget(name: string): AppTarget | null {
  const n: string = (name || '').trim().toLowerCase();
  if (n.length === 0) {
    return null;
  }
  if (n.indexOf('微信读书') >= 0 || n.indexOf('weread') >= 0) {
    return { bundle: 'com.tencent.weread.hmos', ability: 'EntryAbility' };
  }
  if (n.indexOf('企业微信') >= 0 || n.indexOf('workbuddy') >= 0) {
    return { bundle: 'com.tencent.workbuddyohos', ability: 'EntryAbility' };
  }
  if (n.indexOf('微信') >= 0 || n.indexOf('wechat') >= 0) {
    return { bundle: 'com.tencent.wechat', ability: 'EntryAbility' };
  }
  if (n.indexOf('百度网盘') >= 0 || n.indexOf('网盘') >= 0 || n.indexOf('netdisk') >= 0) {
    return { bundle: 'com.baidu.netdisk.hmos', ability: 'EntryAbility' };
  }
  if (n.indexOf('百度') >= 0 || n.indexOf('baidu') >= 0) {
    return { bundle: 'com.baidu.baiduapp', ability: 'EntryAbility' };
  }
  if (n.indexOf('qq音乐') >= 0 || n.indexOf('qqmusic') >= 0) {
    return { bundle: 'com.tencent.hm.qqmusic', ability: 'EntryAbility' };
  }
  if (n.indexOf('腾讯视频') >= 0 || n.indexOf('tencentvideo') >= 0) {
    return { bundle: 'com.tencent.videohm', ability: 'AppAbility' };
  }
  if (n.indexOf('腾讯会议') >= 0 || n.indexOf('meeting') >= 0) {
    return { bundle: 'com.tencent.meeting.app', ability: 'NXHostUIAbility' };
  }
  if (n === 'qq' || n.indexOf('qq ') === 0 || n.indexOf('qq聊天') >= 0) {
    return { bundle: 'com.tencent.mqq', ability: 'EntryAbility' };
  }
  if (n.indexOf('淘宝') >= 0 || n.indexOf('taobao') >= 0) {
    return { bundle: 'com.taobao.taobao4hmos', ability: 'Taobao_mainAbility' };
  }
  if (n.indexOf('京东') >= 0 || n.indexOf('jd') >= 0) {
    return { bundle: 'com.jd.hm.mall', ability: 'EntryAbility' };
  }
  if (n.indexOf('支付宝') >= 0 || n.indexOf('alipay') >= 0) {
    return { bundle: 'com.alipay.mobile.client', ability: 'EntryAbility' };
  }
  if (n.indexOf('高德') >= 0 || n.indexOf('amap') >= 0 || n.indexOf('导航') >= 0) {
    return { bundle: 'com.amap.hmapp', ability: 'EntryAbility' };
  }
  if (n.indexOf('地图') >= 0 || n.indexOf('maps') >= 0) {
    return { bundle: 'com.huawei.hmos.maps.app', ability: 'EntryAbility' };
  }
  if (n.indexOf('12306') >= 0 || n.indexOf('铁路') >= 0 || n.indexOf('火车票') >= 0) {
    return { bundle: 'com.chinarailway.ticketingHM', ability: 'EntryAbility' };
  }
  if (n.indexOf('携程') >= 0 || n.indexOf('ctrip') >= 0) {
    return { bundle: 'com.ctrip.harmonynext', ability: 'EntryAbility' };
  }
  if (n.indexOf('钉钉') >= 0 || n.indexOf('dingtalk') >= 0) {
    return { bundle: 'com.dingtalk.hmos', ability: '' };
  }
  if (n.indexOf('网易云') >= 0 || n.indexOf('cloudmusic') >= 0) {
    return { bundle: 'com.netease.cloudmusic.hm', ability: 'EntryAbility' };
  }
  if (n.indexOf('爱奇艺') >= 0 || n.indexOf('iqiyi') >= 0) {
    return { bundle: 'com.qiyi.video.hmy', ability: 'EntryAbility' };
  }
  if (n.indexOf('大众点评') >= 0 || n.indexOf('点评') >= 0 || n.indexOf('dianping') >= 0) {
    return { bundle: 'com.sankuai.dianping', ability: 'EntryAbility' };
  }
  if (n.indexOf('飞书') >= 0 || n.indexOf('feishu') >= 0 || n.indexOf('lark') >= 0) {
    return { bundle: 'com.ss.feishu', ability: 'EntryAbility' };
  }
  if (n.indexOf('星巴克') >= 0 || n.indexOf('starbucks') >= 0) {
    return { bundle: 'com.starbuckschina.mystarbucksmoments', ability: 'ShellAbility' };
  }
  if (n.indexOf('闲鱼') >= 0 || n.indexOf('idlefish') >= 0) {
    return { bundle: 'com.taobao.idlefish4ohos', ability: 'EntryAbility' };
  }
  if (n.indexOf('小红书') >= 0 || n.indexOf('xhs') >= 0 || n.indexOf('redbook') >= 0) {
    return { bundle: 'com.xingin.xhs_hos', ability: 'EntryAbility' };
  }
  if (n.indexOf('浏览器') >= 0 || n.indexOf('browser') >= 0) {
    return { bundle: 'com.huawei.hmos.browser', ability: 'MainAbility' };
  }
  if (n.indexOf('设置') >= 0 || n.indexOf('settings') >= 0) {
    return { bundle: 'com.huawei.hmos.settings', ability: 'com.huawei.hmos.settings.MainAbility' };
  }
  if (n.indexOf('相机') >= 0 || n.indexOf('camera') >= 0) {
    return { bundle: 'com.huawei.hmos.camera', ability: 'com.huawei.hmos.camera.MainAbility' };
  }
  if (n.indexOf('时钟') >= 0 || n.indexOf('clock') >= 0) {
    return { bundle: 'com.huawei.hmos.clock', ability: 'EntryAbility' };
  }
  if (n.indexOf('音乐') >= 0 || n.indexOf('music') >= 0) {
    return { bundle: 'com.huawei.hmsapp.music', ability: 'MainAbility' };
  }
  if (n.indexOf('短信') >= 0 || n.indexOf('信息') >= 0 || n.indexOf('mms') >= 0) {
    return { bundle: 'com.ohos.mms', ability: 'com.ohos.mms.MainAbility' };
  }
  return null;
}

export function isKnownApp(name: string): boolean {
  return appTarget(name) !== null;
}

// 从一段完整/不完整文本里取出手机命令块
export function parsePhoneBlock(block: string): PhoneCommand | null {
  try {
    const start: number = block.indexOf('[[phone:');
    const end: number = block.lastIndexOf(']]');
    if (start < 0 || end <= start) {
      return null;
    }
    const json: string = block.slice(start + 8, end).trim();
    const cmd: PhoneCommand = JSON.parse(json) as PhoneCommand;
    if (!cmd || typeof cmd.action !== 'string' || cmd.action.length === 0) {
      return null;
    }
    return cmd;
  } catch (e) {
    hilog.warn(0x0000, TAG, 'parse failed: %{public}s', (e as Error).message);
    return null;
  }
}

// 从完整文本里取出所有命令块
export function extractPhoneBlocks(text: string): string[] {
  const out: string[] = [];
  const re: RegExp = /\[\[phone:[\s\S]*?\]\]/g;
  let m: RegExpExecArray | null = re.exec(text || '');
  while (m !== null) {
    out.push(m[0]);
    m = re.exec(text || '');
  }
  return out;
}

// 从展示文本里去掉完整/不完整的命令块
export function stripPhoneBlocks(text: string): string {
  return (text || '')
    .replace(/\[\[phone:[\s\S]*?\]\]/g, '')
    .replace(/\[\[phone:[\s\S]*$/, '')
    .trim();
}

async function fail(message: string): Promise<PhoneResult> {
  return { ok: false, message: message };
}

export async function executePhoneCommand(ctx: common.UIAbilityContext, cmd: PhoneCommand): Promise<PhoneResult> {
  if (!settingsStore.get().allowPhoneActions) {
    return fail('手机操作未开启');
  }
  const action: string = (cmd.action || '').toLowerCase();
  try {
    if (action === 'open_app' || action === 'openapp') {
      const t: AppTarget | null = appTarget(cmd.target || cmd.text || '');
      if (!t) {
        return fail(`还没配置 App：${cmd.target || ''}`);
      }
      // 小窗/PiP 不是前台 Ability，普通 startAbility 会被系统后台启动限制拦下；
      // 改为 sysbridge 独立进程里的 `aa start`，Jarvis 可以继续留在悬浮小窗。
      const pip: boolean = AppStorage.get<boolean>('pipActive') === true;
      if (pip) {
        await systemBridge.ensureStarted(ctx);
        const ok: boolean = await SysBridgeClient.startApp(ctx, t.bundle, t.ability);
        if (ok) {
          return { ok: true, message: `已打开${cmd.target || ''}` };
        }
      }
      try {
        if (t.ability.length > 0) {
          await ctx.startAbility({ bundleName: t.bundle, abilityName: t.ability });
        } else {
          await ctx.startAbility({ bundleName: t.bundle });
        }
        return { ok: true, message: `已打开${cmd.target || ''}` };
      } catch (e) {
        // 前台调用也可能因系统策略失败；再试一次 sysbridge，仍失败就明确报错
        if (!pip) {
          await systemBridge.ensureStarted(ctx);
          const ok: boolean = await SysBridgeClient.startApp(ctx, t.bundle, t.ability);
          if (ok) {
            return { ok: true, message: `已打开${cmd.target || ''}` };
          }
        }
        return fail(`打开${cmd.target || ''}失败${pip ? '（小窗走 sysbridge，请确认系统权限已开启）' : ''}：${(e as Error).message}`);
      }
    }

    if (action === 'open_url' || action === 'openurl') {
      const u: string = cmd.url || cmd.target || cmd.text || '';
      if (!/^https?:\/\//i.test(u)) {
        return fail('只允许打开 http/https 链接');
      }
      await ctx.startAbility({ action: 'ohos.want.action.viewData', uri: u });
      return { ok: true, message: '已打开链接' };
    }

    if (action === 'dial' || action === 'call') {
      const num: string = (cmd.number || cmd.target || '').replace(/[^\d+*#]/g, '');
      if (num.length === 0) {
        return fail('号码为空');
      }
      await ctx.startAbility({ action: 'ohos.want.action.dial', uri: `tel:${num}` });
      return { ok: true, message: `已打开拨号：${num}` };
    }

    if (action === 'sms') {
      const num: string = (cmd.number || cmd.target || '').replace(/[^\d+]/g, '');
      const body: string = cmd.body || cmd.text || '';
      try {
        await ctx.startAbility({
          action: 'ohos.want.action.sendSms',
          parameters: { 'sms_number': num, 'sms_body': body }
        });
        return { ok: true, message: '已打开短信编辑' };
      } catch (e) {
        await ctx.startAbility({
          bundleName: 'com.ohos.mms',
          abilityName: 'com.ohos.mms.MainAbility'
        });
        return { ok: false, message: '已打开短信，请手动填写' };
      }
    }

    if (action === 'clipboard' || action === 'copy') {
      const text: string = cmd.text || cmd.body || cmd.target || '';
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      return { ok: true, message: '已复制到剪贴板' };
    }

    if (action === 'notify') {
      // 首次通知可能弹系统授权框；不要卡住整个手机动作
      const sent: boolean = await Promise.race([
        publishAppNotification(cmd.title || 'Jarvis', cmd.text || cmd.body || '手机操作完成'),
        new Promise<boolean>((resolve) => { setTimeout(() => { resolve(false); }, 3000); })
      ]);
      return sent
        ? { ok: true, message: '已发送通知' }
        : { ok: false, message: '通知发送失败：检查系统通知权限是否已开启' };
    }

    if (action === 'volume') {
      const lv: number = typeof cmd.level === 'number' ? Math.max(0, Math.min(15, cmd.level)) : 8;
      const am: audio.AudioManager = audio.getAudioManager();
      await am.setVolume(audio.AudioVolumeType.MEDIA, lv);
      return { ok: true, message: `媒体音量调到 ${lv}` };
    }

    if (action === 'torch' || action === 'flashlight') {
      const on: boolean = cmd.on !== false;
      const cm: camera.CameraManager = camera.getCameraManager(ctx);
      cm.setTorchMode(on ? camera.TorchMode.ON : camera.TorchMode.OFF);
      return { ok: true, message: on ? '手电筒已打开' : '手电筒已关闭' };
    }

    if (action === 'set_alarm' || action === 'alarm') {
      const h: number = typeof cmd.hour === 'number' ? cmd.hour : -1;
      const mi: number = typeof cmd.minute === 'number' ? cmd.minute : -1;
      if (h < 0 || h > 23 || mi < 0 || mi > 59) {
        return fail('闹钟时间不合法');
      }
      await ctx.startAbility({
        action: 'ohos.want.action.setAlarm',
        parameters: {
          'hour': h,
          'minute': mi,
          'message': cmd.text || cmd.body || '闹钟'
        }
      });
      return { ok: true, message: `已打开闹钟设置 ${h}:${mi < 10 ? '0' + mi : mi}` };
    }

    if (action === 'navigate') {
      const name: string = cmd.destination || cmd.target || '';
      const lat: number = typeof cmd.lat === 'number' ? cmd.lat : 0;
      const lon: number = typeof cmd.lon === 'number' ? cmd.lon : 0;
      if (name.length === 0 && (lat === 0 || lon === 0)) {
        return fail('导航需要目的地名称或经纬度');
      }
      const uri: string = `amapuri://route/plan/?dlat=${lat}&dlon=${lon}` +
        `&dname=${encodeURIComponent(name)}&dev=0&t=0`;
      await ctx.startAbility({ action: 'ohos.want.action.viewData', uri: uri });
      return { ok: true, message: `已打开高德导航：${name || `${lat},${lon}`}` };
    }

    if (action === 'search') {
      const q: string = cmd.query || cmd.text || cmd.target || '';
      if (q.length === 0) {
        return fail('搜索词为空');
      }
      await ctx.startAbility({
        action: 'ohos.want.action.viewData',
        uri: `taobao://s.taobao.com/search?q=${encodeURIComponent(q)}`
      });
      return { ok: true, message: `已打开淘宝搜索：${q}` };
    }

    if (action === 'toast') {
      promptAction.showToast({ message: cmd.text || cmd.body || '好的' });
      return { ok: true, message: cmd.text || '好的' };
    }

    return fail(`不支持的动作：${cmd.action}`);
  } catch (e) {
    hilog.warn(0x0000, TAG, `${action} failed: %{public}s`, (e as Error).message);
    return fail(`${action} 失败：${(e as Error).message}`);
  }
}
