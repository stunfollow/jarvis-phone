// 跨进程共享配置：entry 的设置页写，sysbridge 模块每次请求前读。
// preferences 按模块隔离，跨进程不可靠；这里统一用 application filesDir 下的 JSON，
// 原子写（tmp -> rename），避免进程被杀时截断。
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { SysBridgeConfig, defaultConfig, defaultCaps, CAPS } from './SysBridgeConfig';

export const CONFIG_FILE: string = 'sysbridge-config.json';

export class SysBridgeStore {
  static path(ctx: common.Context): string {
    return ctx.getApplicationContext().filesDir + '/' + CONFIG_FILE;
  }

  static read(ctx: common.Context): SysBridgeConfig {
    const def: SysBridgeConfig = defaultConfig();
    try {
      const p: string = SysBridgeStore.path(ctx);
      if (!fileIo.accessSync(p)) {
        return def;
      }
      const raw: string = fileIo.readTextSync(p);
      if (raw.length === 0) {
        return def;
      }
      const j: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const out: SysBridgeConfig = {
        enabled: j['enabled'] === true,
        port: typeof j['port'] === 'number' ? j['port'] as number : 0,
        token: typeof j['token'] === 'string' ? j['token'] as string : '',
        caps: defaultCaps(),
        hdcdPort: typeof j['hdcdPort'] === 'number' ? j['hdcdPort'] as number : 0,
        updatedAt: typeof j['updatedAt'] === 'number' ? j['updatedAt'] as number : Date.now()
      };
      const caps: Object | undefined = j['caps'];
      if (caps !== undefined && typeof caps === 'object') {
        const cm: Record<string, Object> = caps as Record<string, Object>;
        for (let i = 0; i < CAPS.length; i++) {
          const k: string = CAPS[i].key;
          if (cm[k] !== undefined) {
            out.caps[k] = cm[k] === true;
          }
        }
      }
      return out;
    } catch (e) {
      return def;
    }
  }

  static write(ctx: common.Context, cfg: SysBridgeConfig): void {
    let tmp: string = '';
    try {
      cfg.updatedAt = Date.now();
      const p: string = SysBridgeStore.path(ctx);
      tmp = p + '.tmp-' + String(Date.now()) + '-' + String(Math.floor(Math.random() * 100000));
      const f: fileIo.File = fileIo.openSync(tmp,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, JSON.stringify(cfg));
      } finally {
        fileIo.closeSync(f);
      }
      fileIo.renameSync(tmp, p);
      tmp = '';
    } catch (e) {
      if (tmp.length > 0) {
        try { fileIo.unlinkSync(tmp); } catch (e2) { /* ignore */ }
      }
    }
  }

  static setEnabled(ctx: common.Context, on: boolean): SysBridgeConfig {
    const cfg: SysBridgeConfig = SysBridgeStore.read(ctx);
    cfg.enabled = on;
    SysBridgeStore.write(ctx, cfg);
    return cfg;
  }

  static setCap(ctx: common.Context, key: string, on: boolean): SysBridgeConfig {
    const cfg: SysBridgeConfig = SysBridgeStore.read(ctx);
    cfg.caps[key] = on;
    SysBridgeStore.write(ctx, cfg);
    return cfg;
  }

  static setCaps(ctx: common.Context, caps: Record<string, boolean>): SysBridgeConfig {
    const cfg: SysBridgeConfig = SysBridgeStore.read(ctx);
    for (let i = 0; i < CAPS.length; i++) {
      const k: string = CAPS[i].key;
      if (caps[k] !== undefined) {
        cfg.caps[k] = caps[k];
      }
    }
    SysBridgeStore.write(ctx, cfg);
    return cfg;
  }

  static setAllCaps(ctx: common.Context, on: boolean): SysBridgeConfig {
    const cfg: SysBridgeConfig = SysBridgeStore.read(ctx);
    for (let i = 0; i < CAPS.length; i++) {
      cfg.caps[CAPS[i].key] = on;
    }
    SysBridgeStore.write(ctx, cfg);
    return cfg;
  }

  // 模块启动时确保有端口/token；不改 entry 已保存的能力开关。
  static ensureIdentity(ctx: common.Context, port: number, token: string): SysBridgeConfig {
    const cfg: SysBridgeConfig = SysBridgeStore.read(ctx);
    let changed: boolean = false;
    if (cfg.port <= 0) {
      cfg.port = port;
      changed = true;
    }
    if (cfg.token.length === 0) {
      cfg.token = token;
      changed = true;
    }
    if (changed) {
      SysBridgeStore.write(ctx, cfg);
    }
    return cfg;
  }

  static agentBase(cfg: SysBridgeConfig): string {
    return cfg.port > 0 ? 'http://127.0.0.1:' + String(cfg.port) : '';
  }
}
