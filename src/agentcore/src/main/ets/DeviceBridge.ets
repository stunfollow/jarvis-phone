import { common, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { Environment } from '@kit.CoreFileKit';
import socket from '@ohos.net.socket';
import geoLocationManager from '@ohos.geoLocationManager';
import cameraPicker from '@ohos.multimedia.cameraPicker';
import camera from '@ohos.multimedia.camera';
import photoAccessHelper from '@ohos.file.photoAccessHelper';
import fileUri from '@ohos.file.fileuri';
import fs from '@ohos.file.fs';
import picker from '@ohos.file.picker';
import screenshot from '@ohos.screenshot';
import image from '@ohos.multimedia.image';
import commonEventManager from '@ohos.commonEventManager';
import hilog from '@ohos.hilog';
import { BusinessError } from '@kit.BasicServicesKit';
import { BridgeServer } from 'sysbridge';

const TAG: string = 'AgentDeviceBridge';
const APPROX_LOCATION_PERMISSION: Permissions = 'ohos.permission.APPROXIMATELY_LOCATION';
const PRECISE_LOCATION_PERMISSION: Permissions = 'ohos.permission.LOCATION';
const SCREEN_CAPTURE_PERMISSION: Permissions = 'ohos.permission.CUSTOM_SCREEN_CAPTURE';
const DOWNLOAD_DIR_PERMISSION: Permissions = 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY';

const PHONE_ACTION_EVENT: string = 'com.ronnie.jarvisphone.PHONE_ACTION';
const PHONE_RESULT_EVENT: string = 'com.ronnie.jarvisphone.PHONE_RESULT';
const A11Y_CLICK_EVENT: string = 'com.ronnie.jarvisphone.A11Y_CLICK';
const A11Y_DUMP_EVENT: string = 'com.ronnie.jarvisphone.A11Y_DUMP';
const A11Y_RESULT_EVENT: string = 'com.ronnie.jarvisphone.A11Y_RESULT';
const A11Y_SCREEN_FILE: string = 'a11y_screen.json';

interface LocationPayload {
  ok: boolean;
  latitude?: number;
  longitude?: number;
  altitude?: number;
  accuracy?: number;
  time?: number;
  precision?: string;
  isMock?: boolean;
  warning?: string;
  detail?: string;
  error?: string;
}

interface BridgeReply {
  ok: boolean;
  service?: string;
  port?: number;
  error?: string;
}

interface PermResult {
  authResults: number[];
}

interface MediaPickPayload {
  ok: boolean;
  path?: string;
  error?: string;
}

interface DocumentFile {
  name: string;
  path: string;
  size: number;
}

interface DocumentPickPayload {
  ok: boolean;
  files?: DocumentFile[];
  error?: string;
}

interface DocumentSaveRequest {
  path: string;
  name?: string;
}

interface DocumentSavePayload {
  ok: boolean;
  uri?: string;
  error?: string;
}

interface DownloadDirPayload {
  ok: boolean;
  path?: string;
  error?: string;
}

interface A11yNode {
  text: string;
  type: string;
  clickable: boolean;
}

interface A11yScreenPayload {
  ok: boolean;
  bundle?: string;
  time?: number;
  nodes?: A11yNode[];
  error?: string;
}

interface ActionResult {
  ok: boolean;
  message?: string;
  error?: string;
}

interface PhoneActionPayload {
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
  foreground?: boolean;
}

interface ScreenCapturePayload {
  ok: boolean;
  path?: string;
  width?: number;
  height?: number;
  error?: string;
  detail?: string;
}

/**
 * 极简本机设备桥：只给内嵌 Node 提供只读设备上下文。
 * 当前只有 /location；以后可以加 /calendar、/notifications，全部只读。
 *
 * 只监听 127.0.0.1:<devicePort>，每个连接只处理一个请求。
 */
export class DeviceBridge {
  private static inst: DeviceBridge | null = null;

  static get(): DeviceBridge {
    if (DeviceBridge.inst === null) {
      DeviceBridge.inst = new DeviceBridge();
    }
    return DeviceBridge.inst;
  }

  private server: socket.TCPSocketServer | null = null;
  private ctx: common.UIAbilityContext | null = null;
  private port: number = 0;
  private token: string = '';
  private starting: boolean = false;

  async start(ctx: common.UIAbilityContext, port: number, token: string = ''): Promise<void> {
    if (this.server !== null || this.starting) {
      return;
    }
    this.starting = true;
    this.ctx = ctx;
    this.port = port;
    this.token = token;
    try {
      const srv: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
      srv.on('connect', (conn: socket.TCPSocketConnection) => {
        this.handleConnection(conn);
      });
      await srv.listen({ address: '127.0.0.1', port: port });
      this.server = srv;
      hilog.info(0x0000, TAG, 'listening on 127.0.0.1:%{public}d', port);
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0000, TAG, 'listen failed: %{public}s', String(err.message));
    } finally {
      this.starting = false;
    }
  }

  private handleConnection(conn: socket.TCPSocketConnection): void {
    let buf: string = '';
    let handled: boolean = false;
    conn.on('message', (info: socket.SocketMessageInfo) => {
      if (handled) {
        return;
      }
      try {
        const dec = util.TextDecoder.create('utf-8');
        buf += dec.decodeToString(new Uint8Array(info.message));
      } catch (e) {
        return;
      }
      const headerEnd: number = buf.indexOf('\r\n\r\n');
      if (headerEnd < 0) {
        return;
      }
      const head: string = buf.slice(0, headerEnd);
      const lines: string[] = head.split('\r\n');
      const line: string = lines.length > 0 ? lines[0] : '';
      const parts: string[] = line.split(' ');
      const method: string = parts.length > 0 ? parts[0] : '';
      const path: string = parts.length > 1 ? parts[1] : '';
      let reqToken: string = '';
      for (let i = 0; i < lines.length; i++) {
        const low: string = lines[i].toLowerCase();
        if (low.indexOf('x-agent-token:') === 0) {
          reqToken = lines[i].slice(14).trim();
        }
      }
      if (path !== '/health' && (this.token.length === 0 || reqToken !== this.token)) {
        handled = true;
        const r: BridgeReply = { ok: false, error: 'unauthorized' };
        this.reply(conn, 401, r).catch(() => {});
        return;
      }
      if (method === 'GET') {
        handled = true;
        this.route(conn, method, path, '');
        return;
      }
      let contentLength: number = 0;
      for (let i = 0; i < lines.length; i++) {
        const low: string = lines[i].toLowerCase();
        if (low.indexOf('content-length:') === 0) {
          contentLength = Number(lines[i].slice(15).trim()) || 0;
        }
      }
      const body: string = buf.slice(headerEnd + 4);
      const bodyBytes: number = new util.TextEncoder().encodeInto(body).length;
      if (bodyBytes < contentLength) {
        return;
      }
      handled = true;
      this.route(conn, method, path, body);
    });
    conn.on('error', () => {
      try { conn.close(); } catch (e) { /* ignore */ }
    });
  }

  private queryValue(path: string, name: string): string {
    const q: number = path.indexOf('?');
    if (q < 0) {
      return '';
    }
    const pairs: string[] = path.slice(q + 1).split('&');
    for (let i = 0; i < pairs.length; i++) {
      const eq: number = pairs[i].indexOf('=');
      const k: string = eq >= 0 ? pairs[i].slice(0, eq) : pairs[i];
      if (k === name) {
        const v: string = eq >= 0 ? pairs[i].slice(eq + 1) : '';
        try { return decodeURIComponent(v); } catch (e) { return v; }
      }
    }
    return '';
  }

  private async route(conn: socket.TCPSocketConnection, method: string, path: string, body: string): Promise<void> {
    if (method !== 'GET' && method !== 'POST') {
      const r: BridgeReply = { ok: false, error: 'method not allowed' };
      await this.reply(conn, 405, r);
      return;
    }
    if (path === '/health') {
      const r: BridgeReply = { ok: true, service: 'agentcore-device', port: this.port };
      await this.reply(conn, 200, r);
      return;
    }
    if (path === '/download/authorize') {
      const granted: boolean = await this.requestPermission(DOWNLOAD_DIR_PERMISSION);
      if (!granted) {
        const r: DownloadDirPayload = { ok: false, error: '未授权下载目录，请在系统弹窗里允许' };
        await this.reply(conn, 403, r);
        return;
      }
      try {
        const r: DownloadDirPayload = { ok: true, path: Environment.getUserDownloadDir() };
        await this.reply(conn, 200, r);
      } catch (e) {
        const err = e as BusinessError;
        const r: DownloadDirPayload = { ok: false, error: '读取下载目录失败：' + String(err.message) };
        await this.reply(conn, 503, r);
      }
      return;
    }
    if (path === '/sysbridge/wake') {
      const ok: boolean = await this.wakeSysBridge();
      const r: BridgeReply = { ok: ok, error: ok ? undefined : 'sysbridge 启动失败' };
      await this.reply(conn, ok ? 200 : 503, r);
      return;
    }
    if (path === '/download/dir') {
      try {
        const r: DownloadDirPayload = { ok: true, path: Environment.getUserDownloadDir() };
        await this.reply(conn, 200, r);
      } catch (e) {
        const err = e as BusinessError;
        const r: DownloadDirPayload = { ok: false, error: '下载目录未授权：' + String(err.message) };
        await this.reply(conn, 403, r);
      }
      return;
    }
    if (path === '/location' || path.indexOf('/location?') === 0) {
      const precise: boolean = path.indexOf('precise=0') < 0;
      const payload: LocationPayload = await this.currentLocation(precise);
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    if (path === '/camera/pick') {
      const payload: MediaPickPayload = await this.pickCamera();
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    if (path === '/photo/pick') {
      const payload: MediaPickPayload = await this.pickPhoto();
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    if (path === '/document/pick' || path.indexOf('/document/pick?') === 0) {
      const max: number = Number(this.queryValue(path, 'max')) || 1;
      const payload: DocumentPickPayload = await this.pickDocuments(max);
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    if (path === '/document/save') {
      if (method !== 'POST') {
        const r: DocumentSavePayload = { ok: false, error: 'document/save 需要 POST' };
        await this.reply(conn, 405, r);
        return;
      }
      let req: DocumentSaveRequest | null = null;
      try { req = JSON.parse(body) as DocumentSaveRequest; } catch (e) { req = null; }
      if (!req || !req.path) {
        const r: DocumentSavePayload = { ok: false, error: '缺少 path' };
        await this.reply(conn, 400, r);
        return;
      }
      const payload: DocumentSavePayload = await this.saveDocument(req);
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    if (path === '/screen/capture') {
      const payload: ScreenCapturePayload = await this.captureScreen();
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    if (path === '/a11y/current' || path.indexOf('/a11y/current?') === 0) {
      const refresh: boolean = this.queryValue(path, 'refresh') === '1';
      const payload: A11yScreenPayload = await this.a11yCurrent(refresh);
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    if (path === '/a11y/click' || path.indexOf('/a11y/click?') === 0) {
      const text: string = this.queryValue(path, 'text');
      const payload: ActionResult = await this.a11yClick(text);
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    if (path === '/phone/action') {
      if (method !== 'POST') {
        const r: BridgeReply = { ok: false, error: 'phone/action 需要 POST' };
        await this.reply(conn, 405, r);
        return;
      }
      let cmd: PhoneActionPayload | null = null;
      try { cmd = JSON.parse(body) as PhoneActionPayload; } catch (e) { cmd = null; }
      if (!cmd || !cmd.action) {
        const r: BridgeReply = { ok: false, error: '请求体不是合法的手机动作' };
        await this.reply(conn, 400, r);
        return;
      }
      const payload: ActionResult = await this.phoneAction(cmd);
      await this.reply(conn, payload.ok ? 200 : 503, payload);
      return;
    }
    const nf: BridgeReply = { ok: false, error: 'not found' };
    await this.reply(conn, 404, nf);
  }

  private payloadOf(loc: geoLocationManager.Location, precision: string, warning: string): LocationPayload {
    const payload: LocationPayload = {
      ok: true,
      latitude: loc.latitude,
      longitude: loc.longitude,
      altitude: loc.altitude,
      accuracy: loc.accuracy,
      time: loc.timeStamp,
      precision: precision,
      isMock: loc.isFromMock === true
    };
    if (warning.length > 0) { payload.warning = warning; }
    return payload;
  }

  private lastLocation(): geoLocationManager.Location | null {
    try {
      return geoLocationManager.getLastLocation();
    } catch (e) {
      return null;
    }
  }

  private async currentLocation(precise: boolean): Promise<LocationPayload> {
    if (this.ctx === null) {
      return { ok: false, error: 'device bridge 没有 UIAbilityContext' };
    }
    try {
      if (!geoLocationManager.isLocationEnabled()) {
        return { ok: false, error: '系统定位未开启' };
      }
      const last: geoLocationManager.Location | null = this.lastLocation();
      const at = abilityAccessCtrl.createAtManager();
      const perms: Permissions[] = precise
        ? [PRECISE_LOCATION_PERMISSION, APPROX_LOCATION_PERMISSION]
        : [APPROX_LOCATION_PERMISSION];
      let result: PermResult | null = null;
      try {
        result = await Promise.race([
          at.requestPermissionsFromUser(this.ctx, perms) as Promise<PermResult>,
          new Promise<PermResult | null>((resolve) => {
            setTimeout(() => { resolve(null); }, 7000);
          })
        ]);
      } catch (e) {
        result = null;
      }
      if (result === null) {
        if (last !== null) {
          return this.payloadOf(last, 'last', '等待定位权限确认超时，使用上次位置');
        }
        return { ok: false, error: '等待定位权限确认超时，请在系统弹窗里允许定位' };
      }
      const auth: number[] = result.authResults || [];
      let preciseGranted: boolean = false;
      let approxGranted: boolean = false;
      if (precise) {
        preciseGranted = auth.length > 0 && auth[0] === 0;
        approxGranted = auth.length > 1 && auth[1] === 0;
      } else {
        approxGranted = auth.length > 0 && auth[0] === 0;
      }
      if (!preciseGranted && !approxGranted) {
        return { ok: false, error: '未授权定位（需要 location / approximately location）' };
      }
      const usePrecise: boolean = preciseGranted;
      const req: geoLocationManager.CurrentLocationRequest = {
        priority: usePrecise
          ? geoLocationManager.LocationRequestPriority.ACCURACY
          : geoLocationManager.LocationRequestPriority.FIRST_FIX,
        scenario: usePrecise
          ? geoLocationManager.LocationRequestScenario.NAVIGATION
          : geoLocationManager.LocationRequestScenario.UNSET,
        maxAccuracy: usePrecise ? 50 : 100,
        timeoutMs: usePrecise ? 15000 : 8000
      };
      let loc: geoLocationManager.Location | null = null;
      let locErr: string = '';
      let locCode: string = '';
      try {
        loc = await Promise.race([
          geoLocationManager.getCurrentLocation(req),
          new Promise<geoLocationManager.Location | null>((resolve) => {
            setTimeout(() => { resolve(null); }, usePrecise ? 18000 : 11000);
          })
        ]);
      } catch (e) {
        const be = e as BusinessError;
        locCode = String(be.code || '');
        locErr = String(be.message || e);
        loc = null;
      }
      if (loc === null) {
        const detail = 'precision=' + (usePrecise ? 'precise' : 'coarse') +
          ', preciseGranted=' + String(preciseGranted) +
          ', approxGranted=' + String(approxGranted) +
          (locCode ? ', code=' + locCode : '') +
          (locErr ? ', err=' + locErr : ', timeout');
        if (last !== null) {
          const p = this.payloadOf(last, 'last', '当前定位失败，使用上次位置');
          p.detail = detail;
          return p;
        }
        return { ok: false, error: '定位失败：' + (locErr || '超时'), detail: detail };
      }
      let warning = '';
      if (!usePrecise) {
        warning = '精确位置权限未授予，当前是粗略定位';
      } else if (loc.accuracy > 500) {
        warning = '定位精度较低（' + Math.round(loc.accuracy) + 'm），可能来自网络/基站';
      }
      return this.payloadOf(loc, usePrecise ? 'precise' : 'coarse', warning);
    } catch (e) {
      const err = e as BusinessError;
      const last: geoLocationManager.Location | null = this.lastLocation();
      if (last !== null) {
        return this.payloadOf(last, 'last', '定位失败，使用上次位置：' + String(err.message));
      }
      return { ok: false, error: '定位失败：' + String(err.message) };
    }
  }

  private copyUriToPath(uri: string, dest: string): void {
    const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    const dst = fs.openSync(dest, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.copyFileSync(src.fd, dst.fd);
    } finally {
      fs.closeSync(src);
      fs.closeSync(dst);
    }
  }

  private ensureMediaDir(): string {
    const dir: string = (this.ctx as common.UIAbilityContext).filesDir + '/workspace/camera';
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    return dir;
  }

  private async pickCamera(): Promise<MediaPickPayload> {
    if (this.ctx === null) {
      return { ok: false, error: 'device bridge 没有 UIAbilityContext' };
    }
    try {
      const dir: string = this.ensureMediaDir();
      const path: string = dir + '/cam-' + String(Date.now()) + '.jpg';
      const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.closeSync(f);
      const profile: cameraPicker.PickerProfile = {
        cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK,
        saveUri: fileUri.getUriFromPath(path)
      };
      const result: cameraPicker.PickerResult = await cameraPicker.pick(
        this.ctx, [cameraPicker.PickerMediaType.PHOTO], profile);
      if (result.resultCode !== 0) {
        return { ok: false, error: '用户取消或拍照失败' };
      }
      let size: number = 0;
      try { size = fs.statSync(path).size; } catch (e) { size = 0; }
      if (size === 0 && result.resultUri && result.resultUri.length > 0) {
        this.copyUriToPath(result.resultUri, path);
      }
      return { ok: true, path: path };
    } catch (e) {
      const err = e as BusinessError;
      return { ok: false, error: '打开相机失败：' + String(err.message) };
    }
  }

  private async pickPhoto(): Promise<MediaPickPayload> {
    if (this.ctx === null) {
      return { ok: false, error: 'device bridge 没有 UIAbilityContext' };
    }
    try {
      const dir: string = this.ensureMediaDir();
      const picker = new photoAccessHelper.PhotoViewPicker();
      const options: photoAccessHelper.PhotoSelectOptions = {
        MIMEType: photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE,
        maxSelectNumber: 1
      };
      const result: photoAccessHelper.PhotoSelectResult = await picker.select(options);
      if (!result.photoUris || result.photoUris.length === 0) {
        return { ok: false, error: '用户没有选择图片' };
      }
      const path: string = dir + '/photo-' + String(Date.now()) + '.jpg';
      this.copyUriToPath(result.photoUris[0], path);
      return { ok: true, path: path };
    } catch (e) {
      const err = e as BusinessError;
      return { ok: false, error: '打开相册失败：' + String(err.message) };
    }
  }

  private ensureDir(name: string): string {
    const dir: string = (this.ctx as common.UIAbilityContext).filesDir + '/' + name;
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    return dir;
  }

  private baseName(uri: string): string {
    let name: string = uri;
    const q: number = name.indexOf('?');
    if (q >= 0) { name = name.slice(0, q); }
    const slash: number = name.lastIndexOf('/');
    if (slash >= 0) { name = name.slice(slash + 1); }
    try { name = decodeURIComponent(name); } catch (e) { /* keep */ }
    name = name.replace(/[\\/:*?"<>|]/g, '_').trim();
    if (name.length === 0) { name = 'document-' + String(Date.now()); }
    return name;
  }

  private async pickDocuments(max: number): Promise<DocumentPickPayload> {
    if (this.ctx === null) {
      return { ok: false, error: 'device bridge 没有 UIAbilityContext' };
    }
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = Math.max(1, Math.min(10, max));
      const p = new picker.DocumentViewPicker();
      const uris: string[] = await p.select(options);
      if (!uris || uris.length === 0) {
        return { ok: false, error: '用户没有选择文档' };
      }
      const dir: string = this.ensureDir('workspace/documents');
      const files: DocumentFile[] = [];
      for (let i = 0; i < uris.length; i++) {
        const name: string = this.baseName(uris[i]);
        const path: string = dir + '/' + String(Date.now()) + '-' + String(i) + '-' + name;
        this.copyUriToPath(uris[i], path);
        let size: number = 0;
        try { size = fs.statSync(path).size; } catch (e) { size = 0; }
        files.push({ name: name, path: path, size: size });
      }
      return { ok: true, files: files };
    } catch (e) {
      const err = e as BusinessError;
      return { ok: false, error: '打开文档选择器失败：' + String(err.message) };
    }
  }

  private async saveDocument(req: DocumentSaveRequest): Promise<DocumentSavePayload> {
    if (this.ctx === null) {
      return { ok: false, error: 'device bridge 没有 UIAbilityContext' };
    }
    const root: string = this.ctx.filesDir + '/workspace';
    let src: string = String(req.path || '');
    if (src.indexOf('/') !== 0) {
      src = root + '/' + src;
    }
    if (src.indexOf(root + '/') !== 0) {
      return { ok: false, error: '只能保存 workspace 内的文件' };
    }
    try {
      if (!fs.accessSync(src) || !fs.statSync(src).isFile()) {
        return { ok: false, error: '源文件不存在：' + src };
      }
    } catch (e) {
      return { ok: false, error: '源文件不可读：' + src };
    }
    const name: string = String(req.name || '').trim() || this.baseName(src);
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [name];
      options.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
      const p = new picker.DocumentViewPicker();
      const uris: string[] = await p.save(options);
      if (!uris || uris.length === 0) {
        return { ok: false, error: '用户取消了保存' };
      }
      this.copyUriToPath(src, uris[0]);
      return { ok: true, uri: uris[0] };
    } catch (e) {
      const err = e as BusinessError;
      return { ok: false, error: '保存文档失败：' + String(err.message) };
    }
  }

  private async requestPermission(perm: Permissions): Promise<boolean> {
    if (this.ctx === null) {
      return false;
    }
    const at = abilityAccessCtrl.createAtManager();
    try {
      const result: PermResult = await Promise.race([
        at.requestPermissionsFromUser(this.ctx, [perm]) as Promise<PermResult>,
        new Promise<PermResult>((resolve) => {
          setTimeout(() => { resolve({ authResults: [-1] }); }, 8000);
        })
      ]);
      const auth: number[] = result.authResults || [];
      return auth.length > 0 && auth[0] === 0;
    } catch (e) {
      return false;
    }
  }

  private async captureScreen(): Promise<ScreenCapturePayload> {
    if (this.ctx === null) {
      return { ok: false, error: 'device bridge 没有 UIAbilityContext' };
    }
    const granted: boolean = await this.requestPermission(SCREEN_CAPTURE_PERMISSION);
    if (!granted) {
      return { ok: false, error: '未授予截屏权限（ohos.permission.CUSTOM_SCREEN_CAPTURE）' };
    }
    try {
      const pix: image.PixelMap = await screenshot.capture();
      let width: number = 0;
      let height: number = 0;
      try {
        const info: image.ImageInfo = await pix.getImageInfo();
        width = info.size.width;
        height = info.size.height;
      } catch (e) { /* ignore */ }
      const packer: image.ImagePacker = image.createImagePacker();
      let buf: ArrayBuffer | null = null;
      try {
        buf = await packer.packing(pix, { format: 'image/jpeg', quality: 85 });
      } finally {
        try { packer.release(); } catch (e) { /* ignore */ }
        try { pix.release(); } catch (e) { /* ignore */ }
      }
      if (buf === null) {
        return { ok: false, error: '截屏编码失败' };
      }
      const dir: string = this.ensureDir('workspace/screenshots');
      const path: string = dir + '/screen-' + String(Date.now()) + '.jpg';
      const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, buf);
      } finally {
        fs.closeSync(f);
      }
      return { ok: true, path: path, width: width, height: height };
    } catch (e) {
      const err = e as BusinessError;
      return { ok: false, error: '截屏失败：' + String(err.message), detail: 'code=' + String(err.code || '') };
    }
  }

  private a11yCurrent(refresh: boolean): Promise<A11yScreenPayload> {
    if (this.ctx === null) {
      const noCtx: A11yScreenPayload = { ok: false, error: 'device bridge 没有 UIAbilityContext' };
      return Promise.resolve(noCtx);
    }
    const path: string = (this.ctx as common.UIAbilityContext).filesDir + '/' + A11Y_SCREEN_FILE;
    return new Promise<A11yScreenPayload>((resolve) => {
      const read = (): void => {
        try {
          if (!fs.accessSync(path)) {
            resolve({ ok: false, error: '读屏文件不存在：请确认系统设置里已开启 JARVIS 屏幕助手' });
            return;
          }
          const text: string = fs.readTextSync(path);
          const j = JSON.parse(text) as A11yScreenPayload;
          const nodes: A11yNode[] = j.nodes ? j.nodes : [];
          resolve({ ok: true, bundle: j.bundle || '', time: j.time || 0, nodes: nodes });
        } catch (e) {
          resolve({ ok: false, error: '读取屏幕节点失败：' + String((e as Error).message) });
        }
      };
      if (!refresh) {
        read();
        return;
      }
      commonEventManager.publish(A11Y_DUMP_EVENT, { parameters: {} }, (err) => {
        if (err && err.code) {
          resolve({ ok: false, error: '请求读屏失败：' + String(err.message) });
          return;
        }
        setTimeout(read, 1000);
      });
    });
  }

  private a11yClick(text: string): Promise<ActionResult> {
    if (text.trim().length === 0) {
      const missing: ActionResult = { ok: false, error: '缺少要点击的文字' };
      return Promise.resolve(missing);
    }
    return new Promise<ActionResult>((resolve) => {
      let sub: commonEventManager.CommonEventSubscriber | null = null;
      let finished: boolean = false;
      let timer: number = -1;
      const finish = (r: ActionResult): void => {
        if (finished) { return; }
        finished = true;
        if (timer >= 0) { clearTimeout(timer); }
        if (sub !== null) {
          commonEventManager.unsubscribe(sub);
          sub = null;
        }
        resolve(r);
      };
      timer = setTimeout(() => {
        finish({ ok: false, error: '点击超时：无障碍服务没有返回结果' });
      }, 6000);
      commonEventManager.createSubscriber({ events: [A11Y_RESULT_EVENT] },
        (err: BusinessError, s: commonEventManager.CommonEventSubscriber) => {
          if (err && err.code) {
            finish({ ok: false, error: '订阅点击结果失败：' + String(err.message) });
            return;
          }
          sub = s;
          commonEventManager.subscribe(s, (e, data) => {
            if (e && e.code) { return; }
            const p = data.parameters;
            if (!p) { return; }
            finish({ ok: p['ok'] === true, message: String(p['message'] || '') });
          });
          commonEventManager.publish(A11Y_CLICK_EVENT, { parameters: { 'text': text } }, (e2) => {
            if (e2 && e2.code) {
              finish({ ok: false, error: '发送点击请求失败：' + String(e2.message) });
            }
          });
        });
    });
  }

  private needsForeground(action: string): boolean {
    return action === 'open_app' || action === 'openapp' ||
      action === 'open_url' || action === 'openurl' ||
      action === 'dial' || action === 'call' ||
      action === 'sms' || action === 'set_alarm' || action === 'alarm' ||
      action === 'navigate' || action === 'search';
  }

  private async wakeSysBridge(): Promise<boolean> {
    if (this.ctx === null) {
      return false;
    }
    try {
      return await BridgeServer.get().start(this.ctx);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'wake sysbridge failed: %{public}s', (e as Error).message);
      return false;
    }
  }

  private phoneAction(cmd: PhoneActionPayload): Promise<ActionResult> {
    const action: string = String(cmd.action || '').toLowerCase();
    if (this.needsForeground(action) && cmd.foreground !== true) {
      const needFg: ActionResult = {
        ok: false,
        error: '动作「' + action + '」会把目标 App 切到前台。确认要切前台时传 foreground=true；' +
          '只想查信息就不要调用它，改用 web_search / web_fetch。'
      };
      return Promise.resolve(needFg);
    }
    const id: string = 'pa-' + String(Date.now()) + '-' + String(Math.floor(Math.random() * 100000));
    const payload: string = JSON.stringify(cmd);
    return new Promise<ActionResult>((resolve) => {
      let sub: commonEventManager.CommonEventSubscriber | null = null;
      let finished: boolean = false;
      let timer: number = -1;
      const finish = (r: ActionResult): void => {
        if (finished) { return; }
        finished = true;
        if (timer >= 0) { clearTimeout(timer); }
        if (sub !== null) {
          commonEventManager.unsubscribe(sub);
          sub = null;
        }
        resolve(r);
      };
      timer = setTimeout(() => {
        finish({ ok: false, error: '手机动作超时：主界面没有返回结果' });
      }, 40000);
      commonEventManager.createSubscriber({ events: [PHONE_RESULT_EVENT] },
        (err: BusinessError, s: commonEventManager.CommonEventSubscriber) => {
          if (err && err.code) {
            finish({ ok: false, error: '订阅动作结果失败：' + String(err.message) });
            return;
          }
          sub = s;
          commonEventManager.subscribe(s, (e, data) => {
            if (e && e.code) { return; }
            const p = data.parameters;
            if (!p || String(p['id']) !== id) { return; }
            const ok: boolean = p['ok'] === true;
            finish({ ok: ok, message: String(p['message'] || ''),
              error: ok ? undefined : String(p['message'] || '手机动作失败') });
          });
          commonEventManager.publish(PHONE_ACTION_EVENT,
            { parameters: { 'id': id, 'data': payload } }, (e2) => {
              if (e2 && e2.code) {
                finish({ ok: false, error: '发送手机动作失败：' + String(e2.message) });
              }
            });
        });
    });
  }

  private async reply(conn: socket.TCPSocketConnection, code: number, obj: Object): Promise<void> {
    const body: string = JSON.stringify(obj);
    const text: string = 'HTTP/1.1 ' + String(code) + ' OK\r\n' +
      'Content-Type: application/json; charset=utf-8\r\n' +
      'Content-Length: ' + String(new util.TextEncoder().encodeInto(body).length) + '\r\n' +
      'Connection: close\r\n' +
      '\r\n' + body;
    try {
      await conn.send({ data: text });
    } catch (e) {
      /* ignore */
    }
    try {
      await conn.close();
    } catch (e) {
      /* ignore */
    }
  }

  async stop(): Promise<void> {
    if (this.server !== null) {
      try { await this.server.close(); } catch (e) { /* ignore */ }
      this.server = null;
    }
  }
}

export const deviceBridge: DeviceBridge = DeviceBridge.get();
