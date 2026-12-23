import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { Env, Logger, NodeRuntime, NodeRuntimeOptions, NodeStartResult } from '@fellow99/node-bridge';
import http from '@ohos.net.http';
import hilog from '@ohos.hilog';
import fs from '@ohos.file.fs';
import { deviceBridge } from './DeviceBridge';

const TAG: string = 'AgentRuntime';
const DEFAULT_PORT: number = 15578;

/** 宿主 App 可以按需打开的本地能力。默认全开，jarvis 不需要改配置。 */
export interface AgentFeatureOptions {
  feishu?: boolean;
  webSearch?: boolean;
  webFetch?: boolean;
  scripts?: boolean;
  http?: boolean;
  remember?: boolean;
  skills?: boolean;
  seedSkills?: boolean;
  location?: boolean;
  camera?: boolean;
  photos?: boolean;
  vault?: boolean;
  tasks?: boolean;
  phone?: boolean;
  a11y?: boolean;
  document?: boolean;
  screenshot?: boolean;
  share?: boolean;
}

export interface AgentProviderOptions {
  id: string;
  name?: string;
  base: string;
  key?: string;
  models: string[];
  defaultModel?: string;
  modelEffort?: Record<string, string>;
  contextWindow?: number;
  autoCompactTokens?: number;
  compactThresholdRatio?: number;
  compactRetainRatio?: number;
  compactHeadroomTokens?: number;
  maxOutputTokens?: number;
  compactMaxTokens?: number;
}

export interface AgentDefinitionOptions {
  name?: string;
  provider: string;
  model: string;
  effort?: string;
  dir?: string;
  maxSteps?: number;
  toolsAllow?: string[];
  toolsDeny?: string[];
}

export interface AgentToolsOptions {
  allow?: string[];
  deny?: string[];
}

/**
 * agentcore 的宿主配置。别的 App 只需要构造这个对象，传给 AgentRuntime.configure()
 * 或 ensureStarted(ctx, options)，不用改 bootstrap.js。
 */
export interface AgentCoreOptions {
  appName?: string;
  agentId?: string;
  agentName?: string;
  systemPrompt?: string;
  port?: number;
  /** 设备桥端口，默认 port+1；只读位置/设备上下文走这里。 */
  devicePort?: number;
  /** 数据根目录，默认 ctx.filesDir；Agent 数据在 <workdir>/workspace/。 */
  workdir?: string;
  features?: AgentFeatureOptions;
  tools?: AgentToolsOptions;
  maxSteps?: number;
  providers?: AgentProviderOptions[];
  agents?: Record<string, AgentDefinitionOptions>;
}

interface AgentFeatureMap {
  feishu: boolean;
  webSearch: boolean;
  webFetch: boolean;
  scripts: boolean;
  http: boolean;
  remember: boolean;
  skills: boolean;
  seedSkills: boolean;
  location: boolean;
  camera: boolean;
  photos: boolean;
  vault: boolean;
  tasks: boolean;
  phone: boolean;
  a11y: boolean;
  document: boolean;
  screenshot: boolean;
  share: boolean;
}

interface ResolvedOptions {
  appName: string;
  agentId: string;
  agentName: string;
  systemPrompt: string;
  port: number;
  devicePort: number;
  workdir: string;
  features: AgentFeatureMap;
  tools: AgentToolsOptions;
  maxSteps: number;
  providers: AgentProviderOptions[];
  agents: Record<string, AgentDefinitionOptions>;
}

function defaultFeatures(): AgentFeatureMap {
  return {
    feishu: true,
    webSearch: true,
    webFetch: true,
    scripts: true,
    http: true,
    remember: true,
    skills: true,
    seedSkills: true,
    location: true,
    camera: true,
    photos: true,
    vault: true,
    tasks: true,
    phone: true,
    a11y: true,
    document: true,
    screenshot: true,
    share: true
  };
}

function mergeFeatures(f: AgentFeatureOptions | undefined): AgentFeatureMap {
  const out: AgentFeatureMap = defaultFeatures();
  if (f !== undefined) {
    if (f.feishu !== undefined) { out.feishu = f.feishu; }
    if (f.webSearch !== undefined) { out.webSearch = f.webSearch; }
    if (f.webFetch !== undefined) { out.webFetch = f.webFetch; }
    if (f.scripts !== undefined) { out.scripts = f.scripts; }
    if (f.http !== undefined) { out.http = f.http; }
    if (f.remember !== undefined) { out.remember = f.remember; }
    if (f.skills !== undefined) { out.skills = f.skills; }
    if (f.seedSkills !== undefined) { out.seedSkills = f.seedSkills; }
    if (f.location !== undefined) { out.location = f.location; }
    if (f.camera !== undefined) { out.camera = f.camera; }
    if (f.photos !== undefined) { out.photos = f.photos; }
    if (f.vault !== undefined) { out.vault = f.vault; }
    if (f.tasks !== undefined) { out.tasks = f.tasks; }
    if (f.phone !== undefined) { out.phone = f.phone; }
    if (f.a11y !== undefined) { out.a11y = f.a11y; }
    if (f.document !== undefined) { out.document = f.document; }
    if (f.screenshot !== undefined) { out.screenshot = f.screenshot; }
    if (f.share !== undefined) { out.share = f.share; }
  }
  return out;
}

function resolveOptions(o: AgentCoreOptions, fallbackWorkdir: string): ResolvedOptions {
  const port: number = o.port !== undefined && o.port > 0 ? o.port : DEFAULT_PORT;
  const devicePort: number = o.devicePort !== undefined && o.devicePort > 0 ? o.devicePort : port + 1;
  return {
    appName: o.appName !== undefined && o.appName.length > 0 ? o.appName : 'Jarvis',
    agentId: o.agentId !== undefined && o.agentId.length > 0 ? o.agentId : 'fan',
    agentName: o.agentName !== undefined && o.agentName.length > 0 ? o.agentName : 'fan',
    systemPrompt: o.systemPrompt !== undefined ? o.systemPrompt : '',
    port: port,
    devicePort: devicePort,
    workdir: o.workdir !== undefined && o.workdir.length > 0 ? o.workdir : fallbackWorkdir,
    features: mergeFeatures(o.features),
    tools: o.tools !== undefined ? o.tools : {},
    maxSteps: o.maxSteps !== undefined && o.maxSteps > 0 ? o.maxSteps : 24,
    providers: o.providers !== undefined ? o.providers : [],
    agents: o.agents !== undefined ? o.agents : {}
  };
}

/**
 * 本地 Agent 运行时：按需拉起内嵌 Node，提供 Hub 兼容的本地 HTTP 服务。
 *
 * 单例、每进程只能启动一次 Node。宿主 App 必须在第一次 ensureStarted 之前
 * 调用 configure()，或者在 ensureStarted 的第二个参数里传 options。
 */
export class AgentRuntime {
  private static inst: AgentRuntime | null = null;

  static get(): AgentRuntime {
    if (AgentRuntime.inst === null) {
      AgentRuntime.inst = new AgentRuntime();
    }
    return AgentRuntime.inst;
  }

  private options: AgentCoreOptions = {};
  private resolved: ResolvedOptions | null = null;
  private started: boolean = false;
  private ready: boolean = false;
  private lastError: string = '';
  private starting: Promise<boolean> | null = null;
  private tokenValue: string = '';

  configure(options: AgentCoreOptions): void {
    if (this.started) {
      Logger.error('[agentcore] Node 已启动，configure() 被忽略；请在 ensureStarted 之前配置');
      return;
    }
    this.options = options;
  }

  lastErr(): string {
    return this.lastError;
  }

  isReady(): boolean {
    return this.ready;
  }

  baseUrl(): string {
    const port: number = this.resolved !== null ? this.resolved.port : DEFAULT_PORT;
    return 'http://127.0.0.1:' + port;
  }

  port(): number {
    return this.resolved !== null ? this.resolved.port : DEFAULT_PORT;
  }

  workdir(): string {
    return this.resolved !== null ? this.resolved.workdir : '';
  }

  agentId(): string {
    return this.resolved !== null ? this.resolved.agentId : 'fan';
  }

  appName(): string {
    return this.resolved !== null ? this.resolved.appName : 'Jarvis';
  }

  feature(name: string): boolean {
    if (this.resolved === null) {
      return true;
    }
    const f: AgentFeatureMap = this.resolved.features;
    if (name === 'feishu') { return f.feishu; }
    if (name === 'webSearch') { return f.webSearch; }
    if (name === 'webFetch') { return f.webFetch; }
    if (name === 'scripts') { return f.scripts; }
    if (name === 'http') { return f.http; }
    if (name === 'remember') { return f.remember; }
    if (name === 'skills') { return f.skills; }
    if (name === 'seedSkills') { return f.seedSkills; }
    if (name === 'location') { return f.location; }
    if (name === 'camera') { return f.camera; }
    if (name === 'photos') { return f.photos; }
    if (name === 'vault') { return f.vault; }
    if (name === 'tasks') { return f.tasks; }
    if (name === 'phone') { return f.phone; }
    if (name === 'a11y') { return f.a11y; }
    if (name === 'document') { return f.document; }
    if (name === 'screenshot') { return f.screenshot; }
    if (name === 'share') { return f.share; }
    return true;
  }

  token(): string {
    return this.tokenValue;
  }

  ensureStarted(ctx: common.UIAbilityContext, options?: AgentCoreOptions): Promise<boolean> {
    if (options !== undefined) {
      this.configure(options);
    }
    if (this.ready) {
      return Promise.resolve(true);
    }
    if (this.starting !== null) {
      return this.starting;
    }
    this.starting = this.start(ctx);
    return this.starting;
  }

  private async start(ctx: common.UIAbilityContext): Promise<boolean> {
    try {
      Env.ensureRuntimeDirs(ctx);
      const resolved: ResolvedOptions = resolveOptions(this.options, ctx.filesDir);
      this.resolved = resolved;
      hilog.info(0x0000, TAG, 'dirs ok, filesDir=%{public}s, port=%{public}d', ctx.filesDir, resolved.port);

      const dir: string = resolved.workdir + '/agentcore';
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir);
      }
      const dest: string = dir + '/bootstrap.js';
      Env.materializeRawfile(ctx.resourceManager, 'bootstrap.js', dest);

      const tokenPath: string = resolved.workdir + '/.agent-token';
      if (fs.accessSync(tokenPath)) {
        this.tokenValue = this.readText(tokenPath).trim();
      }
      if (this.tokenValue.length === 0) {
        this.tokenValue = util.generateRandomUUID(true).replace(/-/g, '');
        this.writeText(tokenPath, this.tokenValue + '\n');
      }
      AppStorage.setOrCreate<string>('localAgentToken', this.tokenValue);
      AppStorage.setOrCreate<string>('localAgentBaseUrl', this.baseUrl());

      const cfgPath: string = resolved.workdir + '/agentcore.json';
      this.writeText(cfgPath, JSON.stringify(this.hostConfig(resolved), null, 2) + '\n');
      Logger.info('[agentcore] 配置已写入：' + cfgPath);

      const env: Record<string, string> = {
        'AGENT_PORT': String(resolved.port),
        'WORKDIR': resolved.workdir,
        'AGENTCORE_CONFIG': cfgPath,
        'AGENT_TOKEN': this.tokenValue
      };
      // 系统权限桥：总开关开着时把本机地址/token 传给 Node；token 不进 prompt。
      try {
        const sbPath: string = ctx.getApplicationContext().filesDir + '/sysbridge-config.json';
        if (fs.accessSync(sbPath)) {
          const sbRaw: string = fs.readTextSync(sbPath);
          const sb: Record<string, Object> = JSON.parse(sbRaw) as Record<string, Object>;
          const sbPort: number = typeof sb['port'] === 'number' ? sb['port'] as number : 0;
          const sbToken: string = typeof sb['token'] === 'string' ? sb['token'] as string : '';
          if (sb['enabled'] === true && sbPort > 0 && sbToken.length >= 32) {
            env['AGENT_SYSBRIDGE_BASE'] = 'http://127.0.0.1:' + String(sbPort);
            env['AGENT_SYSBRIDGE_TOKEN'] = sbToken;
          }
        }
      } catch (e) {
        // 配置还没写或格式不对：不注入，工具会返回未开启
      }
      if (resolved.features.location || resolved.features.camera || resolved.features.photos ||
        resolved.features.phone || resolved.features.a11y || resolved.features.document ||
        resolved.features.screenshot) {
        await deviceBridge.start(ctx, resolved.devicePort, this.tokenValue);
        env['AGENT_DEVICE_BASE'] = 'http://127.0.0.1:' + String(resolved.devicePort);
      }
      const options: NodeRuntimeOptions = {
        flags: '--jitless --no-verify-heap',
        scriptPath: dest,
        env: env
      };
      const result: NodeStartResult = NodeRuntime.getInstance().start(ctx, options);
      hilog.info(0x0000, TAG, 'start ok=%{public}s code=%{public}d msg=%{public}s', String(result.ok), result.code, result.message);
      if (!result.ok) {
        Logger.error('[agentcore] Node 启动失败：' + result.message);
        this.lastError = result.message;
        this.starting = null;
        return false;
      }
      this.started = true;
      this.ready = await this.waitHealth(15000);
      if (!this.ready) {
        this.lastError = 'Node 已启动但 /health 未就绪';
        try {
          const tail: string = Logger.tail(NodeRuntime.getInstance().getLogPath(), 6000);
          const lines: string[] = tail.split('\n');
          for (const line of lines) {
            hilog.info(0x0000, 'AgentNodeLog', '%{public}s', line);
          }
        } catch (le) {
          hilog.error(0x0000, TAG, 'tail failed: %{public}s', String(le));
        }
      }
      Logger.info('[agentcore] Node 就绪：' + this.ready + '，base=' + this.baseUrl());
      if (!this.ready) {
        this.starting = null;
      }
      return this.ready;
    } catch (e) {
      this.lastError = Logger.describeThrown(e as Object);
      Logger.error('[agentcore] 启动异常：' + this.lastError);
      hilog.error(0x0000, TAG, 'start exception: %{public}s', this.lastError);
      this.starting = null;
      return false;
    }
  }

  private hostConfig(r: ResolvedOptions): AgentCoreOptions {
    const c: AgentCoreOptions = {
      appName: r.appName,
      agentId: r.agentId,
      agentName: r.agentName,
      systemPrompt: r.systemPrompt,
      port: r.port,
      devicePort: r.devicePort,
      workdir: r.workdir,
      features: {
        feishu: r.features.feishu,
        webSearch: r.features.webSearch,
        webFetch: r.features.webFetch,
        scripts: r.features.scripts,
        http: r.features.http,
        remember: r.features.remember,
        skills: r.features.skills,
        seedSkills: r.features.seedSkills,
        location: r.features.location,
        camera: r.features.camera,
        photos: r.features.photos,
        vault: r.features.vault,
        tasks: r.features.tasks,
        phone: r.features.phone,
        a11y: r.features.a11y,
        document: r.features.document,
        screenshot: r.features.screenshot,
        share: r.features.share
      },
      tools: r.tools,
      maxSteps: r.maxSteps
    };
    if (r.providers.length > 0) {
      c.providers = r.providers;
    }
    if (Object.keys(r.agents).length > 0) {
      c.agents = r.agents;
    }
    return c;
  }

  private readText(p: string): string {
    try {
      const stat = fs.statSync(p);
      const file = fs.openSync(p, fs.OpenMode.READ_ONLY);
      const buf = new ArrayBuffer(stat.size);
      fs.readSync(file.fd, buf);
      fs.closeSync(file);
      return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf));
    } catch (e) {
      return '';
    }
  }

  private writeText(p: string, s: string): void {
    const file = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, s);
    fs.closeSync(file);
  }

  private async waitHealth(timeoutMs: number): Promise<boolean> {
    const deadline: number = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const ok: boolean = await this.ping();
      if (ok) {
        return true;
      }
      await this.sleep(500);
    }
    return false;
  }

  private ping(): Promise<boolean> {
    const req = http.createHttp();
    return new Promise<boolean>((resolve) => {
      req.request(this.baseUrl() + '/health', {
        method: http.RequestMethod.GET,
        connectTimeout: 1000,
        readTimeout: 2000,
        expectDataType: http.HttpDataType.STRING
      }).then((resp: http.HttpResponse) => {
        req.destroy();
        resolve(resp.responseCode === 200);
      }).catch(() => {
        req.destroy();
        resolve(false);
      });
    });
  }

  private sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }
}

export const agentRuntime: AgentRuntime = AgentRuntime.get();
