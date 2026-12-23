// entry 侧访问 sysbridge 的小客户端：状态、停止、重启前关闭。
import { common } from '@kit.AbilityKit';
import http from '@ohos.net.http';
import { SysBridgeStatus } from './SysBridgeConfig';
import { SysBridgeStore } from './SysBridgeStore';

export class SysBridgeClient {
  private static async request(ctx: common.Context, method: http.RequestMethod, path: string,
                               body: string, timeoutMs: number): Promise<http.HttpResponse> {
    const cfg = SysBridgeStore.read(ctx);
    const port: number = cfg.port > 0 ? cfg.port : 0;
    if (port <= 0) {
      throw new Error('sysbridge 尚未分配端口');
    }
    const req: http.HttpRequest = http.createHttp();
    try {
      const headers: Record<string, string> = { 'Content-Type': 'application/json' };
      if (cfg.token.length > 0) {
        headers['X-SysBridge-Token'] = cfg.token;
      }
      return await req.request('http://127.0.0.1:' + String(port) + path, {
        method: method,
        header: headers,
        extraData: body.length > 0 ? body : undefined,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
        expectDataType: http.HttpDataType.STRING
      });
    } finally {
      req.destroy();
    }
  }

  static async status(ctx: common.Context, timeoutMs: number = 1500): Promise<SysBridgeStatus> {
    try {
      const resp: http.HttpResponse = await SysBridgeClient.request(ctx, http.RequestMethod.GET,
        '/v1/status', '', timeoutMs);
      const raw: string = resp.result as string;
      const j: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const caps: Record<string, boolean> = {};
      const c: Object | undefined = j['caps'];
      if (c !== undefined && typeof c === 'object') {
        const cm: Record<string, Object> = c as Record<string, Object>;
        const keys: string[] = Object.keys(cm);
        for (let i = 0; i < keys.length; i++) {
          caps[keys[i]] = cm[keys[i]] === true;
        }
      }
      return {
        ok: j['ok'] === true,
        service: j['service'] === true,
        hdcd: j['hdcd'] === true,
        port: typeof j['port'] === 'number' ? j['port'] as number : 0,
        caps: caps,
        msg: typeof j['msg'] === 'string' ? j['msg'] as string : ''
      };
    } catch (e) {
      return {
        ok: false,
        service: false,
        hdcd: false,
        port: 0,
        caps: {},
        msg: (e as Error).message
      };
    }
  }

  static async shutdown(ctx: common.Context): Promise<boolean> {
    try {
      const resp: http.HttpResponse = await SysBridgeClient.request(ctx, http.RequestMethod.POST,
        '/v1/control/shutdown', '{}', 2000);
      return resp.responseCode === 200;
    } catch (e) {
      return false;
    }
  }

  // 通用 POST：设置页控制模块用；调用方自己解释返回。
  static async post(ctx: common.Context, path: string, body: string,
                    timeoutMs: number = 10000): Promise<Record<string, Object> | null> {
    try {
      const resp: http.HttpResponse = await SysBridgeClient.request(ctx, http.RequestMethod.POST,
        path, body, timeoutMs);
      if (resp.responseCode !== 200) {
        return null;
      }
      return JSON.parse(resp.result as string) as Record<string, Object>;
    } catch (e) {
      return null;
    }
  }

  // 小窗打开 App：走 sysbridge 的 apps/start，受 apps_launch 开关约束。
  static async startApp(ctx: common.Context, bundle: string, ability: string): Promise<boolean> {
    try {
      const body: string = JSON.stringify({ bundle: bundle, ability: ability });
      const resp: http.HttpResponse = await SysBridgeClient.request(ctx, http.RequestMethod.POST,
        '/v1/apps/start', body, 3000);
      if (resp.responseCode !== 200) {
        return false;
      }
      const raw: string = resp.result as string;
      const j: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      return j['ok'] === true;
    } catch (e) {
      return false;
    }
  }
}
