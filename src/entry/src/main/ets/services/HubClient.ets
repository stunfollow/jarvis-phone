// dashboard-hub / Workbench 网关 兼容客户端。
// 两边都提供 /agent/conversations，SSE 事件为 delta / tool / done / error。
import http from '@ohos.net.http';
import util from '@ohos.util';
import { HubConfig, isLocalHub } from '../model/AppSettings';

export interface HubResult {
  ok: boolean;
  status: number;
  body: string;
  elapsedMs: number;
}

export interface HubMessageMeta {
  kind?: string;
  name?: string;
  detail?: string;
}

export interface HubMessage {
  id: string;
  role: string;
  content: string;
  ts: number;
  meta?: HubMessageMeta;
}

// hub 上配置的 Agent（Jarvis / Covis 等）
export interface HubAgent {
  id: string;
  name: string;
  framework?: string;
  dir?: string;
  online?: boolean; // 远端 Agent 掉线时为 false；本机 Agent 恒为 true
  remote?: boolean; // 是否远端（LAN bridge）Agent
  working?: boolean; // 是否正在跑一轮（顶部芯片绿点）
  aliases?: string[]; // Agent 别名（旧 id / phone_id 等），用于按别名匹配工作状态
}

export interface LocalModelOption {
  provider: string;
  providerName: string;
  model: string;
  current: boolean;
}

export interface LocalModelInfo {
  provider: string;
  model: string;
  models: string[];
  options: LocalModelOption[];
}

interface AgentsResponse {
  agents?: HubAgent[];
}

// GET /agent/conversations/:id/terminal 的返回：info 为空说明终端已经不在了
interface TerminalProbe {
  terminal?: object;
  info?: TerminalInfo | null;
}

// 终端探活只看有没有活的进程：
// herdr 的 terminal.get 对已退出的终端仍返回 info（带 finished_ms / exit_code），
// 只判断 info 真假会把「终端已结束」当成还活着，WebSocket 就会无限重连旧 id。
interface TerminalInfo {
  finished_ms?: number;
  exit_code?: number;
}

export interface HubConversation {
  id: string;
  title?: string;
  agentName?: string;
  agentId?: string;
  updatedAt?: string;
  messageCount?: number;
  // 跨 Hub 聚合时标记来源
  hubId?: string;
  hubName?: string;
}

// 原生会话（claude / codex 自己的历史）
export interface NativeSession {
  id: string;
  title: string;
  agentId: string;
  updatedAt: string;
  source: string;
  framework?: string;
  lastMessage?: string;
  messageCount?: number;
}

export interface StreamHandlers {
  onDelta: (text: string) => void;
  onTool: (name: string, detail: string) => void;
  onStatus?: (text: string) => void;
  onDone: () => void;
  onError: (message: string) => void;
}

interface SseDelta {
  text?: string;
}

interface SseTool {
  name?: string;
  detail?: string;
}

interface SseError {
  message?: string;
  error?: string;
}

interface SseStatus {
  text?: string;
}

interface MessagesResponse {
  messages?: HubMessage[];
}

interface CreateConversationBody {
  title: string;
  agentId?: string;
  agentDir?: string;
  framework?: string;
  permission?: string;
}

interface ConversationPatch {
  title?: string;
  displayMode?: string;
  approvalMode?: string;
  permission?: string;
  effort?: string;
}

interface SendBody {
  text: string;
  effort?: string;
  clientMsgId?: string;
}

// hub 的文件工作区：inbox 手机传上去，outbox 是给手机下载的
export interface HubFile {
  name: string;
  size: number;
  mtime?: string;
}

export interface HubFiles {
  workspace?: string;
  inbox: HubFile[];
  outbox: HubFile[];
}

interface FileListResponse {
  workspace?: string;
  inbox?: HubFile[];
  outbox?: HubFile[];
}

interface UploadBody {
  scope: string;
  name: string;
  data: string;
}

interface FileContent {
  name: string;
  size: number;
  data: string;
}

// 可取消的流：语音/文字切换时直接 destroy 请求
export class StreamToken {
  cancelled: boolean = false;
  private cancelFn: () => void = () => {};

  attach(fn: () => void): void {
    this.cancelFn = fn;
  }

  cancel(): void {
    if (this.cancelled) {
      return;
    }
    this.cancelled = true;
    this.cancelFn();
  }
}

function authToken(hub: HubConfig): string {
  if (isLocalHub(hub)) {
    const t: string | undefined = AppStorage.get<string>('localAgentToken');
    if (t !== undefined && t.length > 0) {
      return t;
    }
  }
  return hub.token;
}

function authHeaders(hub: HubConfig, accept: string): Record<string, string> {
  const t: string = authToken(hub);
  return {
    'Authorization': `Bearer ${t}`,
    'X-Agent-Token': t,
    'Accept': accept,
    'Content-Type': 'application/json'
  };
}

function base(hub: HubConfig): string {
  return hub.baseUrl.replace(/\/+$/, '');
}

function sendBody(text: string, effort: string, clientMsgId: string = ''): SendBody {
  const body: SendBody = { text: text };
  if (effort) {
    body.effort = effort;
  }
  // 幂等 id：重试同一条 prompt 时复用同一个 id，服务端据此不重复落库/重复执行
  if (clientMsgId) {
    body.clientMsgId = clientMsgId;
  }
  return body;
}

export class HubClient {
  async health(hub: HubConfig): Promise<HubResult> {
    const started = Date.now();
    const request = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 8000,
        readTimeout: 8000,
        expectDataType: http.HttpDataType.STRING
      };
      const response = await request.request(base(hub) + '/health', options);
      return {
        ok: response.responseCode === 200,
        status: response.responseCode,
        body: typeof response.result === 'string' ? response.result : JSON.stringify(response.result),
        elapsedMs: Date.now() - started
      };
    } catch (e) {
      return { ok: false, status: 0, body: (e as Error).message, elapsedMs: Date.now() - started };
    } finally {
      request.destroy();
    }
  }

  async listAgents(hub: HubConfig): Promise<HubAgent[]> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + '/agent/agents', {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      const data = JSON.parse(text) as AgentsResponse;
      return data.agents || [];
    } catch (e) {
      throw e as Error;
    } finally {
      request.destroy();
    }
  }

  async listConversations(hub: HubConfig): Promise<HubConversation[]> {
    const request = http.createHttp();
    try {
      // limit 给大一点，别让 Hub 默认截断历史
      const response = await request.request(base(hub) + '/agent/conversations?limit=1000', {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const text = typeof response.result === 'string' ? response.result : '[]';
      return JSON.parse(text) as HubConversation[];
    } finally {
      request.destroy();
    }
  }

  // 手机 App 建的会话统一 `MBP · ` 前缀，和 PC Workbench 的 `WB · ` 区分
  // 结束终端：切回 UI 前必须停掉 PTY，否则 Codex 的 TUI 仍是 active writer
  async stopTerminal(hub: HubConfig, convId: string): Promise<void> {
    const request = http.createHttp();
    try {
      await request.request(base(hub) + `/agent/conversations/${convId}/terminal/kill`, {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 5000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
    } catch (e) {
      // 终端本来就不在也无所谓
    } finally {
      request.destroy();
    }
  }

  // 单个话题详情：切话题时别再拉整张列表，直接按 id 校验
  async getConversation(hub: HubConfig, convId: string): Promise<HubConversation | null> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}`, {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        return null;
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      return JSON.parse(text) as HubConversation;
    } catch (e) {
      return null;
    } finally {
      request.destroy();
    }
  }

  // 和 getConversation 一样，但网络/超时会抛出（只有 404 才返回 null）。
  // 用来区分「会话被删了」和「长时间后台后网络还没就绪」。
  async getConversationStrict(hub: HubConfig, convId: string): Promise<HubConversation | null> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}`, {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode === 404) {
        return null;
      }
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      return JSON.parse(text) as HubConversation;
    } finally {
      request.destroy();
    }
  }

  private phoneName(title: string): string {
    let body: string = (title && title.length > 0 ? title : '会话').trim();
    // 去掉已有的来源前缀，避免叠两层
    if (body.indexOf('MBP · ') === 0) {
      body = body.slice(6);
    } else if (body.indexOf('WB · ') === 0) {
      body = body.slice(5);
    } else if (body.indexOf('MB · ') === 0) {
      body = body.slice(5);
    } else if (body.indexOf('WB-') === 0) {
      body = body.slice(3);
    } else if (body.indexOf('手机app-') === 0) {
      body = body.slice(4);
    }
    return `MBP · ${body.slice(0, 60)}`;
  }
  // agentIdOverride：语音唤醒时可以临时指定 Agent，不改 Hub 配置
  async createConversation(hub: HubConfig, title: string, agentIdOverride?: string): Promise<HubConversation> {
    const request = http.createHttp();
    try {
      const name: string = this.phoneName(title);
      const body: CreateConversationBody = { title: name };
      if (agentIdOverride && agentIdOverride.length > 0) {
        body.agentId = agentIdOverride;
      } else if (hub.agentDir) {
        body.agentDir = hub.agentDir;
        body.framework = 'claude';
        body.permission = 'write';
      } else if (hub.agentId) {
        body.agentId = hub.agentId;
      }
      const response = await request.request(base(hub) + '/agent/conversations', {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        extraData: JSON.stringify(body),
        connectTimeout: 8000,
        readTimeout: 15000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        const t = typeof response.result === 'string' ? response.result : '';
        throw new Error(`创建会话失败 HTTP ${response.responseCode} ${t.slice(0, 120)}`);
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      return JSON.parse(text) as HubConversation;
    } finally {
      request.destroy();
    }
  }

  async patchConversation(hub: HubConfig, convId: string, patch: ConversationPatch): Promise<void> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}`, {
        method: http.RequestMethod.PATCH,
        header: authHeaders(hub, 'application/json'),
        extraData: JSON.stringify(patch),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      // 不能假成功：会话被删/网关拒绝时要把错误抛出去
      if (response.responseCode < 200 || response.responseCode >= 300) {
        const t = typeof response.result === 'string' ? response.result : '';
        throw new Error(`HTTP ${response.responseCode} ${t.slice(0, 120)}`);
      }
    } finally {
      request.destroy();
    }
  }

  async listMessages(hub: HubConfig, convId: string, after: string = ''): Promise<HubMessage[]> {
    const request = http.createHttp();
    try {
      const suffix = after ? `?after=${encodeURIComponent(after)}` : '';
      const response = await request.request(base(hub) + `/agent/conversations/${convId}/messages${suffix}`, {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 15000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        return [];
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      const data = JSON.parse(text) as MessagesResponse;
      return data.messages || [];
    } finally {
      request.destroy();
    }
  }

  // 发消息并按 SSE 流式回调。返回可取消的 token。
  streamSend(hub: HubConfig, convId: string, text: string, handlers: StreamHandlers, effort: string = '', clientMsgId: string = ''): StreamToken {
    const token = new StreamToken();
    const request = http.createHttp();
    token.attach(() => {
      try {
        request.destroy();
      } catch (e) {
        // ignore
      }
    });

    const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
    let buffer = '';
    let finished = false;

    const finish = () => {
      if (finished || token.cancelled) {
        return;
      }
      finished = true;
      handlers.onDone();
    };

    const handleFrame = (frame: string) => {
      let event = 'message';
      let dataStr = '';
      for (const line of frame.split('\n')) {
        if (line.startsWith('event:')) {
          event = line.slice(6).trim();
        } else if (line.startsWith('data:')) {
          dataStr += line.slice(5).trim();
        }
      }
      if (!dataStr) {
        return;
      }
      try {
        if (event === 'delta') {
          const p = JSON.parse(dataStr) as SseDelta;
          if (p.text) {
            handlers.onDelta(p.text);
          }
        } else if (event === 'tool') {
          const p = JSON.parse(dataStr) as SseTool;
          handlers.onTool(p.name || '工具', p.detail || '');
        } else if (event === 'status') {
          const p = JSON.parse(dataStr) as SseStatus;
          if (p.text && handlers.onStatus) {
            handlers.onStatus(p.text);
          }
        } else if (event === 'done') {
          finish();
        } else if (event === 'error') {
          const p = JSON.parse(dataStr) as SseError;
          finished = true;
          handlers.onError(p.message || p.error || '后端错误');
        }
      } catch (e) {
        // 单帧解析失败不影响后续
      }
    };

    request.on('dataReceive', (data: ArrayBuffer) => {
      if (token.cancelled) {
        return;
      }
      buffer += decoder.decodeToString(new Uint8Array(data), { stream: true });
      let idx = buffer.indexOf('\n\n');
      while (idx >= 0) {
        const frame = buffer.slice(0, idx);
        buffer = buffer.slice(idx + 2);
        if (frame.trim().length > 0) {
          handleFrame(frame);
        }
        idx = buffer.indexOf('\n\n');
      }
    });
    request.on('dataEnd', () => {
      finish();
    });

    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: authHeaders(hub, 'text/event-stream'),
      extraData: JSON.stringify(sendBody(text, effort, clientMsgId)),
      connectTimeout: 8000,
      readTimeout: 180000,
      expectDataType: http.HttpDataType.STRING
    };

    request.requestInStream(base(hub) + `/agent/conversations/${convId}/messages`, options)
      .then((code: number) => {
        if (code >= 400 && !token.cancelled) {
          handlers.onError(`HTTP ${code}`);
        }
      })
      .catch((e: Error) => {
        if (!token.cancelled) {
          handlers.onError(e.message);
        }
      });

    return token;
  }

  // 本地 Agent：当前模型与可选模型
  async getLocalModel(hub: HubConfig): Promise<LocalModelInfo> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + '/model', {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      const text = typeof response.result === 'string' ? response.result : '{}';
      if (response.responseCode !== 200) {
        throw new Error(`读取模型失败 HTTP ${response.responseCode} ${text.slice(0, 120)}`);
      }
      const d = JSON.parse(text) as Record<string, Object>;
      const raw = d['models'];
      const rawOpts = d['options'];
      const opts: LocalModelOption[] = [];
      if (rawOpts !== undefined) {
        const arr = rawOpts as Object[];
        for (let i = 0; i < arr.length; i++) {
          const o = arr[i] as Record<string, Object>;
          opts.push({
            provider: o['provider'] === undefined ? '' : o['provider'] as string,
            providerName: o['providerName'] === undefined ? '' : o['providerName'] as string,
            model: o['model'] === undefined ? '' : o['model'] as string,
            current: o['current'] === true
          });
        }
      }
      return {
        provider: d['provider'] === undefined ? '' : d['provider'] as string,
        model: d['model'] === undefined ? '' : d['model'] as string,
        models: raw === undefined ? [] : raw as string[],
        options: opts
      };
    } finally {
      request.destroy();
    }
  }

  async setLocalModel(hub: HubConfig, name: string): Promise<void> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + '/model?name=' + encodeURIComponent(name), {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      const text = typeof response.result === 'string' ? response.result : '';
      if (response.responseCode !== 200) {
        throw new Error(`切换模型失败 HTTP ${response.responseCode} ${text.slice(0, 120)}`);
      }
    } finally {
      request.destroy();
    }
  }

  // 原生会话列表：网关直接扫 claude/codex 的会话文件
  async listNativeSessions(hub: HubConfig, agentId: string): Promise<NativeSession[]> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/sessions?agentId=${encodeURIComponent(agentId)}&limit=300`, {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 8000,
        readTimeout: 20000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        throw new Error(`读取原生会话失败 HTTP ${response.responseCode}`);
      }
      const text = typeof response.result === 'string' ? response.result : '[]';
      // 两种返回都兼容：网关是 {sessions:[]}，dashboard-hub 是裸数组
      const out: NativeSession[] = [];
      if (text.trimStart().charAt(0) === '[') {
        const arr = JSON.parse(text) as Record<string, Object>[];
        for (const it of arr) {
          const nativeId = typeof it['nativeSessionId'] === 'string' ? it['nativeSessionId'] as string : (it['id'] as string);
          let ttl = typeof it['title'] === 'string' ? it['title'] as string : '';
          const last = typeof it['lastMessage'] === 'string' ? it['lastMessage'] as string : '';
          // Codex 的标题通常是 AGENTS.md 注入头，换成最后一句更好认
          if ((ttl.length === 0 || ttl.indexOf('AGENTS.md') >= 0) && last.length > 0) {
            ttl = last.replace(/\s+/g, ' ').slice(0, 60);
          }
          out.push({
            id: nativeId,
            title: ttl,
            agentId: agentId,
            updatedAt: typeof it['updatedAt'] === 'string' ? it['updatedAt'] as string : '',
            source: typeof it['framework'] === 'string' ? it['framework'] as string : (it['source'] as string),
            framework: typeof it['framework'] === 'string' ? it['framework'] as string : '',
            lastMessage: typeof it['lastMessage'] === 'string' ? it['lastMessage'] as string : '',
            messageCount: typeof it['messageCount'] === 'number' ? it['messageCount'] as number : 0
          });
        }
        return out;
      }
      const parsed: Record<string, NativeSession[]> = JSON.parse(text);
      return parsed.sessions || [];
    } finally {
      request.destroy();
    }
  }

  // 恢复原生会话：建一个绑定 agent_session_id 的 talk
  async resumeNativeSession(hub: HubConfig, agentId: string, sessionId: string, title: string): Promise<HubConversation> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + '/agent/sessions/resume', {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        extraData: JSON.stringify({ agentId: agentId, sessionId: sessionId, title: title }),
        connectTimeout: 8000,
        readTimeout: 20000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode === 404) {
        // dashboard-hub 没有 resume 接口：直接建一个绑定原生 sessionId 的会话
        return this.createFromNative(hub, agentId, sessionId, title);
      }
      if (response.responseCode !== 200) {
        const t = typeof response.result === 'string' ? response.result : '';
        throw new Error(`恢复会话失败 HTTP ${response.responseCode} ${t.slice(0, 120)}`);
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      return JSON.parse(text) as HubConversation;
    } finally {
      request.destroy();
    }
  }

  private async createFromNative(hub: HubConfig, agentId: string, sessionId: string, title: string): Promise<HubConversation> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + '/agent/conversations', {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        extraData: JSON.stringify({
          title: this.phoneName(title || '恢复的会话'),
          agentId: agentId,
          nativeSessionId: sessionId
        }),
        connectTimeout: 8000,
        readTimeout: 20000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        const t = typeof response.result === 'string' ? response.result : '';
        throw new Error(`恢复会话失败 HTTP ${response.responseCode} ${t.slice(0, 120)}`);
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      return JSON.parse(text) as HubConversation;
    } finally {
      request.destroy();
    }
  }

  // 切运行模式：terminal(TUI) / structured(聊天 UI)
  async switchRuntime(hub: HubConfig, convId: string, runtime: string): Promise<void> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}/switch-runtime`, {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        extraData: JSON.stringify({ runtime: runtime }),
        connectTimeout: 8000,
        readTimeout: 30000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        const t = typeof response.result === 'string' ? response.result : '';
        throw new Error(`切换失败 HTTP ${response.responseCode} ${t.slice(0, 160)}`);
      }
    } finally {
      request.destroy();
    }
  }

  // 确保终端已启动（即使 runtime 已经是 terminal，也重新拉一个，避免 attach 到已结束的旧终端）
  async startTerminal(hub: HubConfig, convId: string): Promise<void> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}/terminal`, {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        extraData: JSON.stringify({ cols: 100, rows: 32 }),
        connectTimeout: 8000,
        readTimeout: 30000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        const t = typeof response.result === 'string' ? response.result : '';
        throw new Error(`启动终端失败 HTTP ${response.responseCode} ${t.slice(0, 160)}`);
      }
    } finally {
      request.destroy();
    }
  }

  // 探一下会话当前的终端还活着没有（hc 里还能查到 info 才算活着）。
  // 进入 TUI 时先探再决定要不要 startTerminal：
  // switch-runtime 已经起过终端，再 POST 一次会撞「a live terminal is already named」。
  async terminalAlive(hub: HubConfig, convId: string): Promise<boolean> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}/terminal`, {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        return false;
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      const data = JSON.parse(text) as TerminalProbe;
      return !!data.info && !data.info.finished_ms;
    } catch (e) {
      return false;
    } finally {
      request.destroy();
    }
  }

  async stop(hub: HubConfig, convId: string): Promise<void> {
    const request = http.createHttp();
    try {
      await request.request(base(hub) + `/agent/conversations/${convId}/stop`, {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        extraData: '{}',
        connectTimeout: 5000,
        readTimeout: 8000,
        expectDataType: http.HttpDataType.STRING
      });
    } finally {
      request.destroy();
    }
  }

  // 压缩上下文（dashboard-hub 支持；Workbench 网关暂未实现时返回 404）
  async compact(hub: HubConfig, convId: string): Promise<string> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}/compact`, {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        extraData: '{}',
        connectTimeout: 10000,
        readTimeout: 60000,
        expectDataType: http.HttpDataType.STRING
      });
      const text = typeof response.result === 'string' ? response.result : '';
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      return text;
    } finally {
      request.destroy();
    }
  }

  // 文件工作区：列 inbox / outbox
  async listFiles(hub: HubConfig, convId: string): Promise<HubFiles> {
    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}/files`, {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 15000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      const data = JSON.parse(text) as FileListResponse;
      return { workspace: data.workspace, inbox: data.inbox || [], outbox: data.outbox || [] };
    } finally {
      request.destroy();
    }
  }

  // 上传到会话 inbox，base64 走 JSON
  async uploadFile(hub: HubConfig, convId: string, name: string, base64: string): Promise<string> {
    const request = http.createHttp();
    try {
      const body: UploadBody = { scope: 'inbox', name: name, data: base64 };
      const response = await request.request(base(hub) + `/agent/conversations/${convId}/files`, {
        method: http.RequestMethod.POST,
        header: authHeaders(hub, 'application/json'),
        extraData: JSON.stringify(body),
        connectTimeout: 10000,
        readTimeout: 60000,
        expectDataType: http.HttpDataType.STRING
      });
      const text = typeof response.result === 'string' ? response.result : '';
      if (response.responseCode !== 200) {
        throw new Error(`上传失败 HTTP ${response.responseCode} ${text.slice(0, 100)}`);
      }
      return text;
    } finally {
      request.destroy();
    }
  }

  // 下载会话文件，返回 base64
  async downloadFile(hub: HubConfig, convId: string, scope: string, name: string): Promise<FileContent> {
    const request = http.createHttp();
    try {
      const url = base(hub) + `/agent/conversations/${convId}/files/${scope}/${encodeURIComponent(name)}`;
      const response = await request.request(url, {
        method: http.RequestMethod.GET,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 60000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode !== 200) {
        throw new Error(`下载失败 HTTP ${response.responseCode}`);
      }
      const text = typeof response.result === 'string' ? response.result : '{}';
      return JSON.parse(text) as FileContent;
    } finally {
      request.destroy();
    }
  }

  async deleteConversation(hub: HubConfig, convId: string): Promise<void> {    const request = http.createHttp();
    try {
      const response = await request.request(base(hub) + `/agent/conversations/${convId}`, {
        method: http.RequestMethod.DELETE,
        header: authHeaders(hub, 'application/json'),
        connectTimeout: 6000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode < 200 || response.responseCode >= 300) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
    } finally {
      request.destroy();
    }
  }
}

export const hubClient: HubClient = new HubClient();
