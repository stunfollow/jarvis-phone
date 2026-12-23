// 系统权限桥的共享定义：能力键、默认值、情景、状态结构。
// entry 的设置页和 sysbridge 模块都 import 这一份，避免两边对不上。

export interface SysBridgeCap {
  key: string;
  label: string;
  desc: string;
  def: boolean;
}

export const CAPS: SysBridgeCap[] = [
  { key: 'files_read', label: '文件读取', desc: 'Download / Documents / Desktop 列表与读取', def: true },
  { key: 'photos_read', label: '相册照片', desc: '列/读系统相册（media store）', def: true },
  { key: 'screen_read', label: '读屏', desc: 'UI dump，读取当前界面', def: true },
  { key: 'screen_control', label: '操作屏幕', desc: '点击/长按/双击/滑动/按键/输入', def: false },
  { key: 'apps_read', label: '应用读取', desc: '应用列表、详情、权限', def: true },
  { key: 'apps_launch', label: '启动 App', desc: '按白名单启动 App（含小窗语音打开）', def: true },
  { key: 'apps_stop', label: '强停 App', desc: '强制停止应用，可能丢未保存数据', def: false },
  { key: 'process_read', label: '进程', desc: '进程列表、详情', def: true },
  { key: 'logs_read', label: '日志', desc: 'hilog、系统事件、崩溃记录', def: false }
];

export const SCENES: string[] = ['只读', '日常', '下载', '操作', '全开'];

export interface SysBridgeConfig {
  enabled: boolean;
  port: number;
  token: string;
  caps: Record<string, boolean>;
  hdcdPort: number;
  updatedAt: number;
}

export interface SysBridgeStatus {
  ok: boolean;
  service: boolean;
  hdcd: boolean;
  port: number;
  caps: Record<string, boolean>;
  msg: string;
}

export function defaultCaps(): Record<string, boolean> {
  const out: Record<string, boolean> = {};
  for (let i = 0; i < CAPS.length; i++) {
    out[CAPS[i].key] = CAPS[i].def;
  }
  return out;
}

export function defaultConfig(): SysBridgeConfig {
  return {
    enabled: false,
    port: 0,
    token: '',
    caps: defaultCaps(),
    hdcdPort: 0,
    updatedAt: Date.now()
  };
}

export function capLabel(key: string): string {
  for (let i = 0; i < CAPS.length; i++) {
    if (CAPS[i].key === key) {
      return CAPS[i].label;
    }
  }
  return key;
}

function allCaps(on: boolean): Record<string, boolean> {
  const out: Record<string, boolean> = {};
  for (let i = 0; i < CAPS.length; i++) {
    out[CAPS[i].key] = on;
  }
  return out;
}

export function sceneCaps(scene: string): Record<string, boolean> {
  const out: Record<string, boolean> = allCaps(false);
  if (scene === '全开') {
    return allCaps(true);
  }
  if (scene === '只读') {
    out['files_read'] = true;
    out['photos_read'] = true;
    out['screen_read'] = true;
    out['apps_read'] = true;
    out['process_read'] = true;
    return out;
  }
  if (scene === '下载') {
    out['files_read'] = true;
    out['photos_read'] = true;
    return out;
  }
  if (scene === '操作') {
    out['files_read'] = true;
    out['screen_read'] = true;
    out['screen_control'] = true;
    out['apps_read'] = true;
    out['apps_launch'] = true;
    out['apps_stop'] = true;
    out['process_read'] = true;
    return out;
  }
  // 日常
  out['files_read'] = true;
  out['photos_read'] = true;
  out['screen_read'] = true;
  out['apps_read'] = true;
  out['apps_launch'] = true;
  out['process_read'] = true;
  return out;
}
