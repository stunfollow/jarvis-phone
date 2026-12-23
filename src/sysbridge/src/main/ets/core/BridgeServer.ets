import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import fs from '@ohos.file.fs';
import hilog from '@ohos.hilog';
import { SysBridgeConfig, SysBridgeStore, CAPS } from 'sysbridge-common';
import { LocalHdc } from './LocalHdc';

const TAG: string = 'SysBridgeServer';
const BASE: string = '/storage/media/100/local/files/Docs';
const PHOTO_ROOT: string = '/storage/media/100/local/files/Photo';
const MAX_BODY: number = 1024 * 1024;

interface HttpReply {
  status: number;
  body: string;
}

interface ListBody {
  path?: string;
}

interface PhotoListBody {
  bucket?: string;
}

interface PhotoReadBody {
  path?: string;
  cache?: string;
  maxBytes?: number;
}

interface PhotoRecentBody {
  limit?: number;
}

interface PhotoItem {
  bucket: string;
  path: string;
  name: string;
  size: number;
  mtime: string;
  cache?: string;
}

interface ReadBody {
  path?: string;
  encoding?: string;
  maxBytes?: number;
}

interface ScreenActionBody {
  action?: string;
  nodeId?: string;
  x?: number;
  y?: number;
  x1?: number;
  y1?: number;
  x2?: number;
  y2?: number;
  duration?: number;
  key?: string;
  text?: string;
}

interface AppsBody {
  bundle?: string;
  ability?: string;
}

interface ProcessBody {
  pid?: number;
}

interface LogsBody {
  n?: number;
  type?: string;
  id?: string;
}

interface ScreenNode {
  id: string;
  text: string;
  type: string;
  bounds: string;
  clickable: boolean;
}

function q(s: string): string {
  return "'" + s.split("'").join("'\\''") + "'";
}

function rootOf(root: string): string {
  if (root === 'download') { return BASE + '/Download'; }
  if (root === 'documents') { return BASE + '/Documents'; }
  if (root === 'desktop') { return BASE + '/Desktop'; }
  return '';
}

interface SplitPath {
  root: string;
  rel: string;
}

function splitLogical(p: string): SplitPath {
  const s: string = String(p || '').replace(/\\/g, '/');
  const parts: string[] = s.split('/');
  const root: string = parts.length > 0 ? parts[0] : '';
  const relParts: string[] = [];
  for (let i = 1; i < parts.length; i++) {
    const x: string = parts[i];
    if (x.length === 0 || x === '.') { continue; }
    if (x === '..') { throw new Error('路径越界'); }
    if (x.indexOf('\u0000') >= 0 || x.indexOf('\n') >= 0 || x.indexOf('\r') >= 0) {
      throw new Error('路径含非法字符');
    }
    relParts.push(x);
  }
  return { root: root, rel: relParts.join('/') };
}

function resolveLogical(p: string): string {
  const sp: SplitPath = splitLogical(p);
  const base: string = rootOf(sp.root);
  if (base.length === 0) {
    throw new Error('未知根目录：' + sp.root);
  }
  const abs: string = sp.rel.length > 0 ? (base + '/' + sp.rel) : base;
  if (abs !== base && abs.indexOf(base + '/') !== 0) {
    throw new Error('路径越界');
  }
  return abs;
}

function hex(bytes: Uint8Array): string {
  const h: string = '0123456789abcdef';
  let out: string = '';
  for (let i = 0; i < bytes.length; i++) {
    const b: number = bytes[i];
    out += h.charAt((b >> 4) & 0x0f);
    out += h.charAt(b & 0x0f);
  }
  return out;
}

function newToken(): string {
  const rnd: cryptoFramework.Random = cryptoFramework.createRandom();
  const blob: cryptoFramework.DataBlob = rnd.generateRandomSync(16);
  return hex(blob.data);
}

export class BridgeServer {
  private static inst: BridgeServer | null = null;
  private srv: socket.TCPSocketServer | null = null;
  private token: string = '';
  private ctx: common.Context | null = null;
  private running: boolean = false;
  private port: number = 0;
  private currentPath: string = '';
  private hdcdReady: boolean = false;
  private hdcdAt: number = 0;
  private hdcdPromise: Promise<boolean> | null = null;
  private starting: Promise<boolean> | null = null;

  static get(): BridgeServer {
    if (BridgeServer.inst === null) {
      BridgeServer.inst = new BridgeServer();
    }
    return BridgeServer.inst;
  }

  async start(ctx: common.Context): Promise<boolean> {
    if (this.running) {
      return true;
    }
    if (this.starting !== null) {
      return await this.starting;
    }
    this.starting = this.doStart(ctx);
    try {
      return await this.starting;
    } finally {
      this.starting = null;
    }
  }

  private async doStart(ctx: common.Context): Promise<boolean> {
    this.ctx = ctx;
    let cfg: SysBridgeConfig = SysBridgeStore.read(ctx);
    const token: string = cfg.token.length >= 32 ? cfg.token : newToken();
    if (cfg.hdcdPort > 0) {
      await LocalHdc.setManualPort(ctx, cfg.hdcdPort).catch(() => false);
    }
    // 先挑一个端口；失败就换，最终把实际端口写回共享配置，entry 读同一个文件。
    for (let i = 0; i < 12; i++) {
      const p: number = i === 0 && cfg.port > 0 ? cfg.port : (20000 + Math.floor(Math.random() * 20000));
      try {
        const s: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
        s.on('connect', (conn: socket.TCPSocketConnection) => {
          this.serve(conn);
        });
        await s.listen({ address: '127.0.0.1', port: p });
        this.srv = s;
        this.port = p;
        this.token = token;
        this.running = true;
        cfg = SysBridgeStore.ensureIdentity(ctx, p, token);
        // 记录实际端口（ensureIdentity 只在空时写；这里强制更新一次）
        if (cfg.port !== p || cfg.token !== token) {
          cfg.port = p;
          cfg.token = token;
          SysBridgeStore.write(ctx, cfg);
        }
        hilog.info(0x0000, TAG, 'listen 127.0.0.1:%{public}d', p);
        this.warmHdcd();
        return true;
      } catch (e) {
        hilog.warn(0x0000, TAG, 'listen %{public}d failed: %{public}s', p, (e as Error).message);
      }
    }
    this.srv = null;
    this.running = false;
    return false;
  }

  // 预热 hdcd：模块一起床就连，不等第一次文件请求才握手。
  private warmHdcd(): void {
    this.startHdcd(true).catch(() => false);
  }

  // 合并并发连接；失败后 30 秒内快速失败，避免每个请求都扫一遍端口。
  private startHdcd(fast: boolean): Promise<boolean> {
    if (this.hdcdPromise !== null) {
      return this.hdcdPromise;
    }
    if (this.ctx === null) {
      return Promise.resolve(false);
    }
    if (!fast && !this.hdcdReady && Date.now() - this.hdcdAt < 30000) {
      return Promise.resolve(false);
    }
    this.hdcdAt = Date.now();
    this.hdcdPromise = LocalHdc.connect(this.ctx, fast).then((ok: boolean) => {
      this.hdcdReady = ok;
      if (!ok && fast) {
        // 预热只试已知/缓存端口；失败时不要让 30 秒快速失败挡住后续完整扫描。
        this.hdcdAt = 0;
      }
      this.hdcdPromise = null;
      return ok;
    }).catch((e: Error) => {
      hilog.warn(0x0000, TAG, 'hdcd connect failed: %{public}s', e.message);
      this.hdcdReady = false;
      if (fast) {
        this.hdcdAt = 0;
      }
      this.hdcdPromise = null;
      return false;
    });
    return this.hdcdPromise;
  }

  async stop(): Promise<void> {
    const old: socket.TCPSocketServer | null = this.srv;
    this.srv = null;
    this.running = false;
    if (old !== null) {
      try { await old.close(); } catch (e) { /* ignore */ }
    }
    this.hdcdReady = false;
    this.hdcdAt = 0;
    this.hdcdPromise = null;
    LocalHdc.close();
  }

  isRunning(): boolean {
    return this.running;
  }

  getPort(): number {
    return this.port;
  }

  getToken(): string {
    return this.token;
  }

  private headerEnd(buf: Uint8Array): number {
    for (let i = 0; i + 3 < buf.length; i++) {
      if (buf[i] === 0x0d && buf[i + 1] === 0x0a && buf[i + 2] === 0x0d && buf[i + 3] === 0x0a) {
        return i;
      }
    }
    return -1;
  }

  private serve(conn: socket.TCPSocketConnection): void {
    let buf: Uint8Array = new Uint8Array(0);
    let done: boolean = false;
    const dec: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });

    const close = (): void => {
      try { conn.off('message'); } catch (e) { /* ignore */ }
      try { conn.off('close'); } catch (e) { /* ignore */ }
      try { conn.off('error'); } catch (e) { /* ignore */ }
      try { conn.close(); } catch (e) { /* ignore */ }
    };

    const timer: number = setTimeout(() => {
      if (!done) { done = true; close(); }
    }, 120000);

    conn.on('close', () => {
      done = true;
      clearTimeout(timer);
      close();
    });
    conn.on('error', () => {
      done = true;
      clearTimeout(timer);
      close();
    });
    conn.on('message', (info: socket.SocketMessageInfo) => {
      if (done) { return; }
      const chunk: Uint8Array = new Uint8Array(info.message);
      if (buf.length + chunk.length > MAX_BODY + 64 * 1024) {
        done = true;
        clearTimeout(timer);
        this.reply(conn, 413, '{"ok":false,"code":413,"error":"request too large"}');
        return;
      }
      const next: Uint8Array = new Uint8Array(buf.length + chunk.length);
      next.set(buf, 0);
      next.set(chunk, buf.length);
      buf = next;

      const he: number = this.headerEnd(buf);
      if (he < 0) {
        if (buf.length > 64 * 1024) {
          done = true;
          clearTimeout(timer);
          close();
        }
        return;
      }
      const head: string = dec.decodeToString(buf.subarray(0, he));
      const lines: string[] = head.split('\r\n');
      let method: string = 'GET';
      let path: string = '/';
      let token: string = '';
      let origin: string = '';
      let contentLength: number = 0;
      if (lines.length > 0) {
        const first: string[] = lines[0].split(' ');
        method = first.length > 0 ? first[0] : 'GET';
        path = first.length > 1 ? first[1] : '/';
      }
      for (let i = 1; i < lines.length; i++) {
        const p: number = lines[i].indexOf(':');
        if (p <= 0) { continue; }
        const k: string = lines[i].substring(0, p).trim().toLowerCase();
        const v: string = lines[i].substring(p + 1).trim();
        if (k === 'x-sysbridge-token') { token = v; }
        else if (k === 'origin') { origin = v; }
        else if (k === 'content-length') {
          const n: number = parseInt(v, 10);
          contentLength = isNaN(n) || n < 0 ? 0 : n;
        }
      }
      const bodyStart: number = he + 4;
      if (buf.length - bodyStart < contentLength) { return; }
      done = true;
      clearTimeout(timer);
      const body: string = contentLength > 0
        ? dec.decodeToString(buf.subarray(bodyStart, bodyStart + contentLength)) : '';
      this.handle(conn, method, path, token, origin, body);
    });
  }

  private audit(path: string, status: number): void {
    if (this.ctx === null || path.length === 0) {
      return;
    }
    try {
      const p: string = this.ctx.getApplicationContext().filesDir + '/sysbridge-audit.jsonl';
      if (fs.accessSync(p)) {
        const st = fs.statSync(p);
        if (st.size > 512 * 1024) {
          fs.unlinkSync(p);
        }
      }
      const line: string = JSON.stringify({ t: Date.now(), path: path, status: status }) + '\n';
      const f = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.APPEND);
      try {
        fs.writeSync(f.fd, line);
      } finally {
        fs.closeSync(f);
      }
    } catch (e) {
      // 审计失败不影响请求
    }
  }

  private reply(conn: socket.TCPSocketConnection, status: number, body: string): void {
    this.audit(this.currentPath, status);
    const reason: string = status === 200 ? 'OK'
      : status === 400 ? 'Bad Request'
        : status === 401 ? 'Unauthorized'
          : status === 403 ? 'Forbidden'
            : status === 404 ? 'Not Found'
              : status === 413 ? 'Payload Too Large'
                : status === 503 ? 'Service Unavailable' : 'Error';
    const head: string = 'HTTP/1.1 ' + status + ' ' + reason + '\r\n'
      + 'Content-Type: application/json; charset=utf-8\r\n'
      + 'Content-Length: ' + new util.TextEncoder().encodeInto(body).length + '\r\n'
      + 'Connection: close\r\n\r\n';
    try { conn.send({ data: head + body }).catch(() => { /* ignore */ }); } catch (e) { /* ignore */ }
    try { conn.off('message'); } catch (e) { /* ignore */ }
    setTimeout(() => { try { conn.close(); } catch (e) { /* ignore */ } }, 30);
  }

  private auth(token: string): boolean {
    return token.length > 0 && token === this.token;
  }

  private capsJson(): string {
    if (this.ctx === null) {
      return '{}';
    }
    const cfg: SysBridgeConfig = SysBridgeStore.read(this.ctx);
    const parts: string[] = [];
    for (let i = 0; i < CAPS.length; i++) {
      const k: string = CAPS[i].key;
      parts.push('"' + k + '":' + (cfg.caps[k] === true ? 'true' : 'false'));
    }
    return '{' + parts.join(',') + '}';
  }

  private cap(name: string): boolean {
    if (this.ctx === null) {
      return false;
    }
    const cfg: SysBridgeConfig = SysBridgeStore.read(this.ctx);
    return cfg.caps[name] === true;
  }

  private async handle(conn: socket.TCPSocketConnection, method: string, path: string,
                       token: string, origin: string, body: string): Promise<void> {
    this.currentPath = path;
    if (origin.length > 0) {
      this.reply(conn, 403, '{"ok":false,"code":403,"error":"origin not allowed"}');
      return;
    }
    if (method === 'OPTIONS') {
      this.reply(conn, 403, '{"ok":false,"code":403,"error":"cors disabled"}');
      return;
    }
    if (path === '/v1/status') {
      const hdcdMsg: string = LocalHdc.isAlive() ? ''
        : ((LocalHdc.lastError.length > 0 ? LocalHdc.lastError : 'hdcd 未连接')
          + '；请在开发者选项开启无线调试（hdcd 需要 TCP 端口）');
      this.reply(conn, 200, '{"ok":true,"service":true,"port":' + String(this.port)
        + ',"hdcd":' + (LocalHdc.isAlive() ? 'true' : 'false')
        + ',"caps":' + this.capsJson()
        + ',"msg":' + JSON.stringify(hdcdMsg) + '}');
      return;
    }
    if (!this.auth(token)) {
      this.reply(conn, 401, '{"ok":false,"code":401,"error":"unauthorized"}');
      return;
    }
    if (path === '/v1/control/shutdown') {
      this.reply(conn, 200, '{"ok":true}');
      setTimeout(() => {
        this.stop().then(() => {
          try { (this.ctx as common.UIAbilityContext).terminateSelf(); } catch (e) { /* ignore */ }
        }).catch(() => {});
      }, 50);
      return;
    }
    if (path === '/v1/audit/recent') {
      this.handleAuditRecent(conn);
      return;
    }
    if (path === '/v1/control/hdcd-reconnect') {
      if (this.ctx === null) {
        this.reply(conn, 503, '{"ok":false,"code":503,"error":"no context"}');
        return;
      }
      const ok: boolean = await LocalHdc.reconnect(this.ctx, false);
      this.reply(conn, ok ? 200 : 503, '{"ok":' + (ok ? 'true' : 'false')
        + ',"error":' + JSON.stringify(ok ? '' : LocalHdc.lastError) + '}');
      return;
    }
    if (path.indexOf('/v1/files/') === 0) {
      if (!this.cap('files_read')) {
        this.reply(conn, 403, '{"ok":false,"code":403,"error":"cap_disabled: files_read"}');
        return;
      }
      if (path === '/v1/files/list') { await this.handleList(conn, body); return; }
      if (path === '/v1/files/stat') { await this.handleStat(conn, body); return; }
      if (path === '/v1/files/read') { await this.handleRead(conn, body); return; }
    }
    if (path.indexOf('/v1/photos/') === 0) {
      if (!this.cap('photos_read')) {
        this.reply(conn, 403, '{"ok":false,"code":403,"error":"cap_disabled: photos_read"}');
        return;
      }
      if (path === '/v1/photos/list') { await this.handlePhotoList(conn, body); return; }
      if (path === '/v1/photos/recent') { await this.handlePhotoRecent(conn, body); return; }
      if (path === '/v1/photos/read') { await this.handlePhotoRead(conn, body); return; }
    }
    if (path.indexOf('/v1/screen/') === 0) {
      const need: string = path === '/v1/screen/dump' ? 'screen_read' : 'screen_control';
      if (!this.cap(need)) {
        this.reply(conn, 403, '{"ok":false,"code":403,"error":"cap_disabled: ' + need + '"}');
        return;
      }
      if (path === '/v1/screen/dump') { await this.handleScreenDump(conn, body); return; }
      if (path === '/v1/screen/action') { await this.handleScreenAction(conn, body); return; }
    }
    if (path.indexOf('/v1/apps/') === 0) {
      if (!this.cap('apps_read')) {
        this.reply(conn, 403, '{"ok":false,"code":403,"error":"cap_disabled: apps_read"}');
        return;
      }
      if (path === '/v1/apps/list') { await this.handleAppsList(conn, body); return; }
      if (path === '/v1/apps/detail') { await this.handleAppsDetail(conn, body); return; }
      if (path === '/v1/apps/start') {
        if (!this.cap('apps_launch')) {
          this.reply(conn, 403, '{"ok":false,"code":403,"error":"cap_disabled: apps_launch"}');
          return;
        }
        await this.handleAppsStart(conn, body);
        return;
      }
      if (path === '/v1/apps/stop') {
        if (!this.cap('apps_stop')) {
          this.reply(conn, 403, '{"ok":false,"code":403,"error":"cap_disabled: apps_stop"}');
          return;
        }
        await this.handleAppsStop(conn, body);
        return;
      }
    }
    if (path.indexOf('/v1/process/') === 0) {
      if (!this.cap('process_read')) {
        this.reply(conn, 403, '{"ok":false,"code":403,"error":"cap_disabled: process_read"}');
        return;
      }
      if (path === '/v1/process/list') { await this.handleProcessList(conn, body); return; }
      if (path === '/v1/process/detail') { await this.handleProcessDetail(conn, body); return; }
    }
    if (path.indexOf('/v1/logs/') === 0) {
      if (!this.cap('logs_read')) {
        this.reply(conn, 403, '{"ok":false,"code":403,"error":"cap_disabled: logs_read"}');
        return;
      }
      if (path === '/v1/logs/hilog') { await this.handleLogsHilog(conn, body); return; }
      if (path === '/v1/logs/events') { await this.handleLogsEvents(conn, body); return; }
      if (path === '/v1/logs/crash') { await this.handleLogsCrash(conn, body); return; }
    }
    this.reply(conn, 404, '{"ok":false,"code":404,"error":"not found"}');
  }

  private async ensureHdcd(): Promise<boolean> {
    if (LocalHdc.isAlive()) {
      this.hdcdReady = true;
      return true;
    }
    if (this.ctx === null) {
      return false;
    }
    return await this.startHdcd(false);
  }

  // 先 realpath 再操作，挡住 Download 里指向外部的软链接
  private async secureAbs(p: string): Promise<string> {
    const sp: SplitPath = splitLogical(p);
    const root: string = rootOf(sp.root);
    if (root.length === 0) { throw new Error('未知根目录：' + sp.root); }
    const abs: string = resolveLogical(p);
    if (!(await this.ensureHdcd())) { throw new Error('hdcd offline'); }
    const real: string = await LocalHdc.exec(this.ctx as common.Context,
      'realpath ' + q(abs) + ' 2>&1', 10000, '');
    const rp: string = real.trim();
    if (rp.length === 0 || (rp !== root && rp.indexOf(root + '/') !== 0)) {
      throw new Error('路径越界');
    }
    return rp;
  }

  private async handleList(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    let p: string = 'download';
    try {
      if (body.length > 0) {
        const b: ListBody = JSON.parse(body) as ListBody;
        if (b.path !== undefined) { p = String(b.path); }
      }
      const abs: string = await this.secureAbs(p);
      const r: string = await LocalHdc.exec(this.ctx as common.Context, 'ls -lA ' + q(abs), 30000, '');
      this.reply(conn, 200, '{"ok":true,"path":' + JSON.stringify(p)
        + ',"raw":' + JSON.stringify(r.slice(0, 12000)) + '}');
    } catch (e) {
      this.reply(conn, 403, '{"ok":false,"code":403,"error":' + JSON.stringify(String(e)) + '}');
    }
  }

  private async handleStat(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: ListBody = JSON.parse(body) as ListBody;
      const abs: string = await this.secureAbs(String(b.path || ''));
      const r: string = await LocalHdc.exec(this.ctx as common.Context,
        "stat -c '%F|%s|%Y' " + q(abs) + ' 2>&1', 20000, '');
      this.reply(conn, 200, '{"ok":true,"stat":' + JSON.stringify(r.trim()) + '}');
    } catch (e) {
      this.reply(conn, 403, '{"ok":false,"code":403,"error":' + JSON.stringify(String(e)) + '}');
    }
  }

  private async handlePhotoList(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      let bucket: string = '';
      if (body.length > 0) {
        const b: PhotoListBody = JSON.parse(body) as PhotoListBody;
        if (b.bucket !== undefined) { bucket = String(b.bucket); }
      }
      if (bucket.length > 0 && !/^[0-9]+$/.test(bucket)) {
        throw new Error('bucket 只能是数字');
      }
      const dir: string = bucket.length > 0 ? (PHOTO_ROOT + '/' + bucket) : PHOTO_ROOT;
      if (!(await this.ensureHdcd())) {
        this.reply(conn, 503, '{"ok":false,"code":503,"error":"hdcd offline"}');
        return;
      }
      // 相册在 media store 里，普通 ls 没权限；mediatool 才能列
      const r: string = await LocalHdc.exec(this.ctx as common.Context,
        'mediatool ls -l ' + q(dir), 30000, '');
      this.reply(conn, 200, '{"ok":true,"bucket":' + JSON.stringify(bucket)
        + ',"root":' + JSON.stringify(PHOTO_ROOT)
        + ',"raw":' + JSON.stringify(r.slice(0, 30000)) + '}');
    } catch (e) {
      this.reply(conn, 403, '{"ok":false,"code":403,"error":' + JSON.stringify(String(e)) + '}');
    }
  }

  private isMediaName(n: string): boolean {
    const l: string = n.toLowerCase();
    return l.endsWith('.jpg') || l.endsWith('.jpeg') || l.endsWith('.png') || l.endsWith('.heic')
      || l.endsWith('.heif') || l.endsWith('.gif') || l.endsWith('.webp')
      || l.endsWith('.mp4') || l.endsWith('.mov') || l.endsWith('.3gp');
  }

  private parsePhotoLines(bucket: string, raw: string, out: PhotoItem[]): void {
    const lines: string[] = raw.split('\n');
    for (let i = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (line.length === 0 || line.charAt(0) !== '-') { continue; }
      const parts: string[] = line.split(/\s+/);
      if (parts.length < 8) { continue; }
      const name: string = parts.slice(7).join(' ');
      if (!this.isMediaName(name)) { continue; }
      const size: number = Number(parts[4]) || 0;
      const mtime: string = parts[5] + ' ' + parts[6];
      out.push({
        bucket: bucket,
        path: PHOTO_ROOT + '/' + bucket + '/' + name,
        name: name,
        size: size,
        mtime: mtime
      });
    }
  }

  // 设备侧输出格式：<bucket> <ls -l 字段...>
  private parsePrefixedPhoto(line: string, out: PhotoItem[]): void {
    const parts: string[] = line.trim().split(/\s+/);
    if (parts.length < 9) { return; }
    const bucket: string = parts[0];
    if (!/^[0-9]+$/.test(bucket)) { return; }
    if (parts[1].charAt(0) !== '-') { return; }
    const name: string = parts.slice(8).join(' ');
    if (!this.isMediaName(name)) { return; }
    const size: number = Number(parts[5]) || 0;
    const mtime: string = parts[6] + ' ' + parts[7];
    out.push({
      bucket: bucket,
      path: PHOTO_ROOT + '/' + bucket + '/' + name,
      name: name,
      size: size,
      mtime: mtime
    });
  }

  private async photoReadableBatch(paths: string[]): Promise<string[]> {
    const caches: string[] = [];
    for (let i = 0; i < paths.length; i++) { caches.push(''); }
    if (paths.length === 0) { return caches; }
    const stamp: string = String(Date.now());
    let cmd: string = 'C=/data/local/tmp/pb-photo-cache; mkdir -p "$C"; chmod 700 "$C"; '
      + 'find "$C" -type f -mmin +120 -delete 2>/dev/null; ';
    for (let i = 0; i < paths.length; i++) {
      const cache: string = '/data/local/tmp/pb-photo-cache/' + stamp + '-' + String(i) + '.bin';
      // 并行试读；成功的文件留在 cache 里，read 直接读缓存，不再二次 recv
      cmd += '(timeout 3 mediatool recv ' + q(paths[i]) + ' ' + q(cache) + ' >/dev/null 2>&1; '
        + 'rc=$?; if [ $rc -eq 0 ] && [ -s ' + q(cache) + ' ]; then chmod 600 ' + q(cache) + '; echo OK:' + String(i) + '; '
        + 'else rm -f ' + q(cache) + '; fi) & ';
    }
    cmd += 'wait';
    try {
      const r: string = await LocalHdc.exec(this.ctx as common.Context, cmd, 120000, '');
      const lines: string[] = r.split('\n');
      for (let i = 0; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.indexOf('OK:') !== 0) { continue; }
        const idx: number = Number(line.substring(3));
        if (!isNaN(idx) && idx >= 0 && idx < caches.length) {
          caches[idx] = '/data/local/tmp/pb-photo-cache/' + stamp + '-' + String(idx) + '.bin';
        }
      }
    } catch (e) { /* ignore */ }
    return caches;
  }

  private async handlePhotoRecent(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      let limit: number = 30;
      if (body.length > 0) {
        const b: PhotoRecentBody = JSON.parse(body) as PhotoRecentBody;
        if (b.limit !== undefined) { limit = Number(b.limit) || 30; }
      }
      limit = Math.max(1, Math.min(200, limit));
      if (!(await this.ensureHdcd())) {
        this.reply(conn, 503, '{"ok":false,"code":503,"error":"hdcd offline"}');
        return;
      }
      const rootRaw: string = await LocalHdc.exec(this.ctx as common.Context,
        'mediatool ls -l ' + q(PHOTO_ROOT), 30000, '');
      const buckets: string[] = [];
      const rootLines: string[] = rootRaw.split('\n');
      for (let i = 0; i < rootLines.length; i++) {
        const line: string = rootLines[i].trim();
        if (line.length === 0 || line.charAt(0) !== 'd') { continue; }
        const parts: string[] = line.split(/\s+/);
        const last: string = parts[parts.length - 1];
        if (/^[0-9]+$/.test(last) && buckets.indexOf(last) < 0) { buckets.push(last); }
      }
      const items: PhotoItem[] = [];
      // 17 个 bucket 逐个 mediatool ls 要 20+ 秒。
      // 并行列到临时文件，再在设备侧用 sed 加 bucket 前缀、按日期排序、只回前 N 行；
      // 不把 1MB 的 ls 文本传回 App，避免 ArkTS 解析/传输再花 1-2 秒。
      if (buckets.length > 0) {
        const stamp: string = String(Date.now());
        const tmpDir: string = '/data/local/tmp/sysphoto-' + stamp;
        const headN: number = Math.min(200, Math.max(20, limit * 2));
        let cmd: string = 'D=' + q(tmpDir) + '; mkdir -p "$D"; ';
        for (let i = 0; i < buckets.length; i++) {
          const b: string = buckets[i];
          cmd += '(mediatool ls -l ' + q(PHOTO_ROOT + '/' + b) + ' > "$D/' + b + '.txt" 2>/dev/null) & ';
        }
        cmd += 'wait; { ';
        for (let i = 0; i < buckets.length; i++) {
          const b: string = buckets[i];
          cmd += 'sed "s/^/' + b + ' /" "$D/' + b + '.txt" 2>/dev/null; ';
        }
        cmd += '} | grep \'^[0-9][0-9]* -\' | sort -k7,8r | head -n ' + String(headN) + '; rm -rf "$D"';
        const allRaw: string = await LocalHdc.exec(this.ctx as common.Context, cmd, 60000, '');
        const lines: string[] = allRaw.split('\n');
        for (let i = 0; i < lines.length; i++) {
          this.parsePrefixedPhoto(lines[i], items);
        }
      }
      items.sort((a: PhotoItem, b: PhotoItem) => a.mtime < b.mtime ? 1 : (a.mtime > b.mtime ? -1 : 0));
      // 只返回最近的元数据，不再逐张 mediatool recv 试读；那会把 3 张照片拖到 25 秒。
      // 列表里可能混有云端占位，photos/read 失败时让 Agent 换下一张即可。
      const top: PhotoItem[] = items.slice(0, limit);
      this.reply(conn, 200, '{"ok":true,"buckets":' + String(buckets.length)
        + ',"items":' + JSON.stringify(top) + '}');
    } catch (e) {
      this.reply(conn, 403, '{"ok":false,"code":403,"error":' + JSON.stringify(String(e)) + '}');
    }
  }

  private photoPath(p: string): string {
    const s: string = String(p || '').replace(/\\/g, '/');
    if (s.indexOf(PHOTO_ROOT + '/') !== 0) {
      throw new Error('只能读相册目录');
    }
    const rel: string = s.substring(PHOTO_ROOT.length + 1);
    const parts: string[] = rel.split('/');
    for (let i = 0; i < parts.length; i++) {
      const x: string = parts[i];
      if (x.length === 0 || x === '.' || x === '..') {
        throw new Error('路径越界');
      }
      if (x.indexOf('\u0000') >= 0 || x.indexOf('\n') >= 0 || x.indexOf('\r') >= 0) {
        throw new Error('路径含非法字符');
      }
    }
    return PHOTO_ROOT + '/' + parts.join('/');
  }

  private async handlePhotoRead(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: PhotoReadBody = JSON.parse(body) as PhotoReadBody;
      const cache: string = String(b.cache || '');
      let p: string = '';
      if (cache.length > 0) {
        if (cache.indexOf('/data/local/tmp/pb-photo-cache/') !== 0 || cache.indexOf('..') >= 0
          || cache.indexOf('\n') >= 0 || cache.indexOf('\r') >= 0) {
          throw new Error('cache 路径不合法');
        }
      } else {
        p = this.photoPath(String(b.path || ''));
      }
      const maxBytes: number = Math.max(1, Math.min(20 * 1024 * 1024,
        Number(b.maxBytes || (4 * 1024 * 1024))));
      const maxOut: number = maxBytes * 2;
      if (!(await this.ensureHdcd())) {
        this.reply(conn, 503, '{"ok":false,"code":503,"error":"hdcd offline"}');
        return;
      }
      const tmp: string = '/data/local/tmp/pb-photo-' + String(Date.now()) + '-'
        + String(Math.floor(Math.random() * 1000000)) + '.bin';
      let cmd: string = '';
      if (cache.length > 0) {
        // recent 已经 recv 过的缓存，直接读，避免再次从云端拉
        cmd = 'D=' + q(cache) + '; '
          + 'S=$(stat -c %s "$D" 2>/dev/null || echo 0); '
          + 'if [ "$S" -gt 0 ]; then base64 -w 0 "$D" | head -c ' + String(maxOut + 1)
          + '; else echo __PB_PHOTO_ERR__; fi; '
          + 'printf \'\\n__PB_SIZE__%s\' "$S"';
      } else {
        cmd = 'D=' + q(tmp) + '; mediatool recv ' + q(p) + ' "$D" >/dev/null 2>&1; '
          + 'S=$(stat -c %s "$D" 2>/dev/null || echo 0); '
          + 'if [ "$S" -gt 0 ]; then base64 -w 0 "$D" | head -c ' + String(maxOut + 1)
          + '; else echo __PB_PHOTO_ERR__; fi; '
          + 'printf \'\\n__PB_SIZE__%s\' "$S"; rm -f "$D"';
      }
      const r: string = await LocalHdc.exec(this.ctx as common.Context, cmd, 120000, '');
      if (r.indexOf('__PB_PHOTO_ERR__') >= 0) {
        this.reply(conn, 404, '{"ok":false,"code":404,"error":"photo read failed"}');
        return;
      }
      const mark: string = '\n__PB_SIZE__';
      const mi: number = r.indexOf(mark);
      const data: string = mi >= 0 ? r.substring(0, mi) : r;
      const size: number = mi >= 0 ? Number(r.substring(mi + mark.length)) || 0 : 0;
      this.reply(conn, 200, '{"ok":true,"encoding":"base64","size":' + String(size)
        + ',"truncated":' + (size > maxBytes ? 'true' : 'false')
        + ',"data":' + JSON.stringify(data) + '}');
    } catch (e) {
      this.reply(conn, 403, '{"ok":false,"code":403,"error":' + JSON.stringify(String(e)) + '}');
    }
  }

  private async handleRead(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: ReadBody = JSON.parse(body) as ReadBody;
      const encoding: string = b.encoding === 'base64' ? 'base64' : 'text';
      const maxBytes: number = Math.max(1, Math.min(20 * 1024 * 1024, Number(b.maxBytes || (2 * 1024 * 1024))));
      const maxOut: number = encoding === 'base64' ? maxBytes * 2 : maxBytes;
      const abs: string = await this.secureAbs(String(b.path || ''));
      let cmd: string = '';
      if (encoding === 'base64') {
        cmd = 'base64 -w 0 ' + q(abs) + ' 2>&1 | head -c ' + String(maxOut + 1);
      } else {
        cmd = 'head -c ' + String(maxOut + 1) + ' ' + q(abs) + ' 2>&1';
      }
      const r: string = await LocalHdc.exec(this.ctx as common.Context, cmd, 60000, '');
      const truncated: boolean = r.length > maxOut;
      const out: string = truncated ? r.slice(0, maxOut) : r;
      this.reply(conn, 200, '{"ok":true,"encoding":' + JSON.stringify(encoding)
        + ',"truncated":' + (truncated ? 'true' : 'false')
        + ',"data":' + JSON.stringify(out) + '}');
    } catch (e) {
      this.reply(conn, 403, '{"ok":false,"code":403,"error":' + JSON.stringify(String(e)) + '}');
    }
  }

  private async shell(cmd: string, timeout: number, endMark: string = ''): Promise<string> {
    if (this.ctx === null) {
      throw new Error('模块上下文未就绪');
    }
    if (!(await this.ensureHdcd())) {
      throw new Error('hdcd offline: ' + LocalHdc.lastError);
    }
    return await LocalHdc.exec(this.ctx, cmd, timeout, endMark);
  }

  private handleAuditRecent(conn: socket.TCPSocketConnection): void {
    if (this.ctx === null) {
      this.reply(conn, 503, '{"ok":false,"code":503,"error":"no context"}');
      return;
    }
    try {
      const p: string = this.ctx.getApplicationContext().filesDir + '/sysbridge-audit.jsonl';
      if (!fs.accessSync(p)) {
        this.reply(conn, 200, '{"ok":true,"lines":[]}');
        return;
      }
      const raw: string = fs.readTextSync(p);
      const all: string[] = raw.split('\n').filter((x: string) => x.length > 0);
      const start: number = Math.max(0, all.length - 30);
      const out: string[] = all.slice(start);
      this.reply(conn, 200, '{"ok":true,"lines":' + JSON.stringify(out) + '}');
    } catch (e) {
      this.reply(conn, 503, '{"ok":false,"code":503,"error":' + JSON.stringify(String(e)) + '}');
    }
  }

  private replyErr(conn: socket.TCPSocketConnection, code: number, msg: string): void {
    this.reply(conn, code, '{"ok":false,"code":' + String(code)
      + ',"error":' + JSON.stringify(msg) + '}');
  }

  private parseScreen(raw: string): ScreenNode[] {
    const out: ScreenNode[] = [];
    try {
      const root: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      this.walkScreen(root, out);
    } catch (e) {
      // 不是合法 JSON 就返回空节点
    }
    return out;
  }

  private walkScreen(n: Record<string, Object>, out: ScreenNode[]): void {
    if (out.length >= 300) {
      return;
    }
    const a: Object | undefined = n['attributes'];
    if (a !== undefined && typeof a === 'object') {
      const at: Record<string, Object> = a as Record<string, Object>;
      const text: string = typeof at['text'] === 'string' ? at['text'] as string : '';
      const typ: string = typeof at['type'] === 'string' ? at['type'] as string : '';
      const bounds: string = typeof at['bounds'] === 'string' ? at['bounds'] as string : '';
      const id: string = typeof at['id'] === 'string' ? at['id'] as string : '';
      const clickable: boolean = at['clickable'] === true;
      if (text.length > 0 || id.length > 0 || clickable) {
        out.push({ id: id, text: text, type: typ, bounds: bounds, clickable: clickable });
      }
    }
    const ch: Object | undefined = n['children'];
    if (ch !== undefined && Array.isArray(ch)) {
      const arr: Object[] = ch as Object[];
      for (let i = 0; i < arr.length; i++) {
        if (arr[i] !== null && typeof arr[i] === 'object') {
          this.walkScreen(arr[i] as Record<string, Object>, out);
        }
      }
    }
  }

  private centerOf(bounds: string): number[] {
    const m: RegExpMatchArray | null = bounds.match(/\[(\d+),(\d+)\]\[(\d+),(\d+)\]/);
    if (m === null || m.length < 5) {
      return [];
    }
    const x1: number = Number(m[1]);
    const y1: number = Number(m[2]);
    const x2: number = Number(m[3]);
    const y2: number = Number(m[4]);
    return [Math.floor((x1 + x2) / 2), Math.floor((y1 + y2) / 2)];
  }

  private async dumpRaw(): Promise<string> {
    await this.shell('uitest dumpLayout -p /data/local/tmp/sysbridge-layout.json 2>&1', 20000, '');
    return await this.shell('cat /data/local/tmp/sysbridge-layout.json 2>&1', 20000, '');
  }

  private async handleScreenDump(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const raw: string = await this.dumpRaw();
      const nodes: ScreenNode[] = this.parseScreen(raw);
      this.reply(conn, 200, '{"ok":true,"nodes":' + JSON.stringify(nodes) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleScreenAction(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: ScreenActionBody = JSON.parse(body) as ScreenActionBody;
      const action: string = String(b.action || '').toLowerCase();
      let x: number = Number(b.x || 0);
      let y: number = Number(b.y || 0);
      const nodeId: string = String(b.nodeId || '');
      if (nodeId.length > 0 && (action === 'tap' || action === 'long' || action === 'double')) {
        const nodes: ScreenNode[] = this.parseScreen(await this.dumpRaw());
        let hit: ScreenNode | null = null;
        for (let i = 0; i < nodes.length; i++) {
          if (nodes[i].id === nodeId || nodes[i].text === nodeId) {
            hit = nodes[i];
            break;
          }
        }
        if (hit === null) {
          this.replyErr(conn, 404, '找不到节点：' + nodeId);
          return;
        }
        const c: number[] = this.centerOf(hit.bounds);
        if (c.length < 2) {
          this.replyErr(conn, 404, '节点没有可点击坐标');
          return;
        }
        x = c[0];
        y = c[1];
      }
      let cmd: string = '';
      if (action === 'tap') {
        cmd = 'uitest uiInput click ' + String(x) + ' ' + String(y);
      } else if (action === 'long') {
        cmd = 'uitest uiInput longClick ' + String(x) + ' ' + String(y);
      } else if (action === 'double') {
        cmd = 'uitest uiInput doubleClick ' + String(x) + ' ' + String(y);
      } else if (action === 'swipe') {
        cmd = 'uitest uiInput swipe ' + String(Number(b.x1 || 0)) + ' ' + String(Number(b.y1 || 0))
          + ' ' + String(Number(b.x2 || 0)) + ' ' + String(Number(b.y2 || 0))
          + ' ' + String(Math.max(100, Number(b.duration || 300)));
      } else if (action === 'key') {
        const key: string = String(b.key || '').replace(/[^A-Za-z0-9_]/g, '');
        if (key.length === 0) {
          this.replyErr(conn, 400, '缺少 key');
          return;
        }
        cmd = 'uitest uiInput keyEvent ' + key;
      } else if (action === 'text') {
        const text: string = String(b.text || '');
        if (text.length === 0) {
          this.replyErr(conn, 400, '缺少 text');
          return;
        }
        cmd = 'uitest uiInput inputText ' + q(text);
      } else {
        this.replyErr(conn, 400, '未知 action：' + action);
        return;
      }
      const out: string = await this.shell(cmd + ' 2>&1', 20000, '');
      this.reply(conn, 200, '{"ok":true,"output":' + JSON.stringify(out.slice(0, 2000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleAppsList(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const out: string = await this.shell('bm dump -a 2>&1', 30000, '');
      this.reply(conn, 200, '{"ok":true,"raw":' + JSON.stringify(out.slice(0, 30000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleAppsDetail(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: AppsBody = JSON.parse(body) as AppsBody;
      const bundle: string = String(b.bundle || '');
      if (!/^[A-Za-z0-9._]+$/.test(bundle)) {
        this.replyErr(conn, 400, 'bundle 不合法');
        return;
      }
      const out: string = await this.shell('bm dump -n ' + q(bundle) + ' 2>&1', 30000, '');
      this.reply(conn, 200, '{"ok":true,"raw":' + JSON.stringify(out.slice(0, 30000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleAppsStart(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: AppsBody = JSON.parse(body) as AppsBody;
      const bundle: string = String(b.bundle || '');
      const ability: string = String(b.ability || '');
      if (!/^[A-Za-z0-9._]+$/.test(bundle)) {
        this.replyErr(conn, 400, 'bundle 不合法');
        return;
      }
      if (ability.length > 0 && !/^[A-Za-z0-9._]+$/.test(ability)) {
        this.replyErr(conn, 400, 'ability 不合法');
        return;
      }
      const cmd: string = ability.length > 0
        ? 'aa start -b ' + q(bundle) + ' -a ' + q(ability)
        : 'aa start -b ' + q(bundle);
      const out: string = await this.shell(cmd + ' 2>&1', 20000, 'start ability successfully.');
      this.reply(conn, 200, '{"ok":true,"output":' + JSON.stringify(out.slice(0, 2000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleAppsStop(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: AppsBody = JSON.parse(body) as AppsBody;
      const bundle: string = String(b.bundle || '');
      if (!/^[A-Za-z0-9._]+$/.test(bundle)) {
        this.replyErr(conn, 400, 'bundle 不合法');
        return;
      }
      const out: string = await this.shell('aa force-stop ' + q(bundle) + ' 2>&1', 20000, '');
      this.reply(conn, 200, '{"ok":true,"output":' + JSON.stringify(out.slice(0, 2000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleProcessList(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const out: string = await this.shell('ps -ef 2>&1', 20000, '');
      this.reply(conn, 200, '{"ok":true,"raw":' + JSON.stringify(out.slice(0, 30000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleProcessDetail(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: ProcessBody = JSON.parse(body) as ProcessBody;
      const pid: number = Number(b.pid || 0);
      if (!(pid > 0)) {
        this.replyErr(conn, 400, 'pid 不合法');
        return;
      }
      const out: string = await this.shell('hidumper -p ' + String(pid) + ' 2>&1', 30000, '');
      this.reply(conn, 200, '{"ok":true,"raw":' + JSON.stringify(out.slice(0, 30000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleLogsHilog(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: LogsBody = JSON.parse(body) as LogsBody;
      const n: number = Math.max(1, Math.min(1000, Number(b.n || 200)));
      // 本机 hilog 不接受 -x 和 -z 组合；-z 直接取尾部 n 行。
      const out: string = await this.shell('hilog -z ' + String(n) + ' 2>&1', 30000, '');
      this.reply(conn, 200, '{"ok":true,"raw":' + JSON.stringify(out.slice(0, 30000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleLogsEvents(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: LogsBody = JSON.parse(body) as LogsBody;
      let type: string = String(b.type || 'BEHAVIOR').toUpperCase();
      if (type !== 'FAULT' && type !== 'STATISTIC' && type !== 'SECURITY' && type !== 'BEHAVIOR') {
        type = 'BEHAVIOR';
      }
      const n: number = Math.max(1, Math.min(1000, Number(b.n || 100)));
      const out: string = await this.shell('timeout 3 hisysevent -l -g ' + type + ' -m ' + String(n) + ' 2>&1',
        8000, '');
      const text: string = out.trim().length > 0 ? out
        : 'hisysevent 无返回：可能没有事件，或当前 shell 无权限读取该类型';
      this.reply(conn, 200, '{"ok":true,"type":' + JSON.stringify(type)
        + ',"raw":' + JSON.stringify(text.slice(0, 30000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }

  private async handleLogsCrash(conn: socket.TCPSocketConnection, body: string): Promise<void> {
    try {
      const b: LogsBody = JSON.parse(body) as LogsBody;
      const n: number = Math.max(1, Math.min(200, Number(b.n || 20)));
      // /data/log/faultlog/faultlogger 对 shell 不可读；改用 hisysevent 的 FAULT 事件，3 秒封顶。
      const out: string = await this.shell('timeout 3 hisysevent -l -g FAULT -m ' + String(n) + ' 2>&1',
        8000, '');
      const text: string = out.trim().length > 0 ? out
        : 'hisysevent FAULT 无返回：可能没有崩溃事件，或当前 shell 无权限';
      this.reply(conn, 200, '{"ok":true,"raw":' + JSON.stringify(text.slice(0, 30000)) + '}');
    } catch (e) {
      this.replyErr(conn, 503, String((e as Error).message));
    }
  }
}
