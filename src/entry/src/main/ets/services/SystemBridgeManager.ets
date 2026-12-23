// entry 侧的系统权限桥生命周期。sysbridge 现在是主进程 HAR：
// 服务随 App 前台/PiP 存活，不再有独立 UIAbility 被系统销毁的问题。
import common from '@ohos.app.ability.common';
import { BridgeServer } from 'sysbridge';
import { SysBridgeConfig, SysBridgeStatus, SysBridgeStore, SysBridgeClient } from 'sysbridge-common';

class SystemBridgeManager {
  private starting: Promise<boolean> | null = null;

  enabled(ctx: common.Context): boolean {
    return SysBridgeStore.read(ctx).enabled;
  }

  async status(ctx: common.Context, timeoutMs: number = 1500): Promise<SysBridgeStatus> {
    return await SysBridgeClient.status(ctx, timeoutMs);
  }

  // 已开启总开关时才启动；设置页的“启动”可以 force=true。
  async ensureStarted(ctx: common.Context, force: boolean = false): Promise<boolean> {
    if (!force && !this.enabled(ctx)) {
      return false;
    }
    const st: SysBridgeStatus = await SysBridgeClient.status(ctx, 500);
    if (st.ok) {
      return true;
    }
    if (this.starting !== null) {
      return await this.starting;
    }
    this.starting = BridgeServer.get().start(ctx);
    try {
      return await this.starting;
    } finally {
      this.starting = null;
    }
  }

  async stop(ctx: common.Context): Promise<boolean> {
    await BridgeServer.get().stop();
    return true;
  }

  async restart(ctx: common.Context): Promise<boolean> {
    await BridgeServer.get().stop();
    return await BridgeServer.get().start(ctx);
  }

  // 给 Node Agent 的环境变量：base + token 每次启动时读取。
  env(ctx: common.Context): Record<string, string> {
    const out: Record<string, string> = {};
    const cfg: SysBridgeConfig = SysBridgeStore.read(ctx);
    if (cfg.enabled && cfg.port > 0 && cfg.token.length >= 32) {
      out['AGENT_SYSBRIDGE_BASE'] = 'http://127.0.0.1:' + String(cfg.port);
      out['AGENT_SYSBRIDGE_TOKEN'] = cfg.token;
    }
    return out;
  }
}

export const systemBridge: SystemBridgeManager = new SystemBridgeManager();
