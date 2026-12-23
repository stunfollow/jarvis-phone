import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import http from '@ohos.net.http';
import { AgentRuntime } from './AgentRuntime';

interface AgentItem {
  id: string;
  name: string;
  model: string;
  effort: string;
  dir: string;
}

interface ProviderItem {
  id: string;
  name: string;
  models: string[];
  base: string;
  keySet: boolean;
  keyMask: string;
  defaultModel: string;
  modelEffort: Record<string, string>;
}

interface SkillItem {
  id: string;
  name: string;
  description: string;
}

interface FileItem {
  name: string;
  type: string;
  size: number;
}

@Component
struct Chip2 {
  @Prop label: string = '';
  @Prop active: boolean = false;
  onTap: () => void = () => {};

  build() {
    Text(this.label)
      .fontSize(13)
      .fontColor(this.active ? '#0B0D12' : '#C7D2E0')
      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
      .backgroundColor(this.active ? '#00F0FF' : '#141A24')
      .borderRadius(16)
      .onClick(() => {
        this.onTap();
      })
  }
}

/**
 * 本地 Agent 设置面板。
 * 作为 jarvis 设置页的一个整屏子视图使用：onClose 返回设置页。
 */
@Component
export struct AgentPanel {
  onClose: () => void = () => {};
  @Prop mode: string = 'local';
  @Prop embedded: boolean = false;

  @State view: string = 'main';
  @State currentAgent: string = '';
  @State agentName: string = '';
  @State model: string = '';
  @State effort: string = 'none';
  @State provider: string = '';
  @State agents: AgentItem[] = [];
  @State providers: ProviderItem[] = [];
  @State memory: string[] = [];
  @State skills: SkillItem[] = [];
  @State files: FileItem[] = [];
  @State root: string = '';
  @State newName: string = '';
  @State newDir: string = '';
  @State curDir: string = '';
  @State dirDraft: string = '';
  @State renameTo: string = '';
  @State error: string = '';
  @State note: string = '';
  @State busy: boolean = false;
  @State nodeReady: boolean = false;
  @State workdir: string = '';

  @State pvId: string = '';
  @State pvName: string = '';
  @State pvBase: string = '';
  @State pvKey: string = '';
  @State pvModels: string = '';
  @State pvNew: boolean = false;
  @State pvTesting: boolean = false;
  @State pvTestResult: string = '';
  @State pvDefaultModel: string = '';
  @State pvModelList: string[] = [];
  @State pvEfforts: string[] = [];

  @State feishuAuthorized: boolean = false;
  @State feishuEnabled: boolean = true;
  @State feishuState: string = 'idle';
  @State vaultReady: boolean = false;
  @State vaultSyncing: boolean = false;
  @State vaultStale: boolean = false;
  @State vaultFiles: number = 0;
  @State vaultBytes: number = 0;
  @State vaultSyncedAt: number = 0;
  @State vaultError: string = '';
  @State feishuCode: string = '';
  @State feishuUrl: string = '';
  private feishuTimer: number = -1;

  @State dir: string = '';
  @State fileEditing: boolean = false;
  @State filePath: string = '';
  @State fileContent: string = '';
  @State newFileName: string = '';

  @State rulesScope: string = 'agent';
  @State rulesText: string = '';

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    AgentRuntime.get().ensureStarted(ctx).then((ok: boolean) => {
      this.nodeReady = ok;
      this.workdir = AgentRuntime.get().workdir() + '/workspace';
      this.feishuEnabled = AgentRuntime.get().feature('feishu');
      if (ok) {
        this.load();
      } else {
        this.error = '本地 Node 启动失败：' + AgentRuntime.get().lastErr();
      }
    });
  }

  aboutToDisappear(): void {
    if (this.feishuTimer >= 0) {
      clearInterval(this.feishuTimer);
      this.feishuTimer = -1;
    }
  }

  private get(path: string): Promise<Record<string, Object>> {
    const req = http.createHttp();
    return new Promise<Record<string, Object>>((resolve, reject) => {
      req.request(AgentRuntime.get().baseUrl() + path, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        header: { 'X-Agent-Token': AgentRuntime.get().token() },
        connectTimeout: 3000,
        readTimeout: 20000
      }).then((resp: http.HttpResponse) => {
        const body: string = resp.result as string;
        req.destroy();
        try { resolve(JSON.parse(body) as Record<string, Object>); } catch (e) { reject(new Error('解析失败')); }
      }).catch((e: Error) => { req.destroy(); reject(e); });
    });
  }

  private post(path: string, data: string): Promise<Record<string, Object>> {
    const req = http.createHttp();
    return new Promise<Record<string, Object>>((resolve, reject) => {
      req.request(AgentRuntime.get().baseUrl() + path, {
        method: http.RequestMethod.POST,
        expectDataType: http.HttpDataType.STRING,
        header: { 'Content-Type': 'application/json', 'X-Agent-Token': AgentRuntime.get().token() },
        extraData: data,
        connectTimeout: 3000,
        readTimeout: 20000
      }).then((resp: http.HttpResponse) => {
        const body: string = resp.result as string;
        req.destroy();
        try { resolve(JSON.parse(body) as Record<string, Object>); } catch (e) { reject(new Error('解析失败')); }
      }).catch((e: Error) => { req.destroy(); reject(e); });
    });
  }

  private async load(): Promise<void> {
    try {
      const d: Record<string, Object> = await this.get('/config');
      const c: Record<string, Object> = d['config'] as Record<string, Object>;
      this.currentAgent = c['currentAgent'] as string;
      this.agentName = c['agentName'] as string;
      this.model = c['model'] as string;
      this.effort = c['effort'] as string;
      this.provider = c['provider'] as string;
      this.curDir = c['agentDir'] as string;
      this.dirDraft = this.curDir;
      const ctx0 = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.workdir = ctx0.filesDir + '/workspace/' + this.curDir;

      const rawA: Object[] = c['agents'] as Object[];
      const aa: AgentItem[] = [];
      for (let i = 0; i < rawA.length; i++) {
        const r: Record<string, Object> = rawA[i] as Record<string, Object>;
        aa.push({ id: r['id'] as string, name: r['name'] as string,
          model: r['model'] as string, effort: r['effort'] as string,
          dir: (r['dir'] === undefined ? '' : r['dir']) as string });
      }
      this.agents = aa;

      const rawP: Object[] = c['providers'] as Object[];
      const pp: ProviderItem[] = [];
      for (let i = 0; i < rawP.length; i++) {
        const r: Record<string, Object> = rawP[i] as Record<string, Object>;
        const me: Record<string, Object> = (r['modelEffort'] === undefined ? {} : r['modelEffort']) as Record<string, Object>;
        const meStr: Record<string, string> = {};
        for (const k of Object.keys(me)) { meStr[k] = String(me[k]); }
        pp.push({ id: r['id'] as string, name: r['name'] as string, models: r['models'] as string[],
          base: r['base'] as string, keySet: r['keySet'] as boolean, keyMask: r['keyMask'] as string,
          defaultModel: (r['defaultModel'] === undefined ? '' : r['defaultModel']) as string, modelEffort: meStr });
      }
      this.providers = pp;

      const rawM: string[] = c['memory'] as string[];
      this.memory = rawM === undefined ? [] : rawM;

      const rawS: Object[] = c['skills'] as Object[];
      const ss: SkillItem[] = [];
      for (let i = 0; i < rawS.length; i++) {
        const r: Record<string, Object> = rawS[i] as Record<string, Object>;
        ss.push({ id: r['id'] as string, name: r['name'] as string, description: r['description'] as string });
      }
      this.skills = ss;
      this.error = '';

      if (!this.pvNew) {
        for (let i = 0; i < pp.length; i++) {
          if (pp[i].id === this.provider) {
            this.pvId = pp[i].id;
            this.pvName = pp[i].name;
            this.pvBase = pp[i].base;
            this.pvKey = '';
            this.pvModels = pp[i].models.join(', ');
            this.pvDefaultModel = pp[i].defaultModel;
            this.refreshModelList(pp[i].models, pp[i].modelEffort);
          }
        }
      }
      if (this.feishuEnabled) {
        await this.loadFeishu();
      }
      await this.loadDir(this.dir);
    } catch (e) {
      this.error = 'Node 未就绪：' + (e as Error).message;
    }
  }

  private applyVaultStatus(d: Record<string, Object>): void {
    this.vaultReady = d['ready'] === true;
    this.vaultSyncing = d['syncing'] === true;
    this.vaultStale = d['stale'] === true;
    this.vaultFiles = Number(d['files'] || 0);
    this.vaultBytes = Number(d['bytes'] || 0);
    this.vaultSyncedAt = Number(d['syncedAt'] || 0);
    this.vaultError = String(d['lastError'] || '');
  }

  private async loadVaultCache(): Promise<void> {
    try {
      const d: Record<string, Object> = await this.get('/vault/cache/status');
      this.applyVaultStatus(d);
    } catch (e) { /* ignore */ }
  }

  private vaultSizeText(): string {
    if (!this.vaultReady) { return '未缓存'; }
    const mb: number = this.vaultBytes / (1024 * 1024);
    return this.vaultFiles + ' 个文件 / ' + mb.toFixed(1) + ' MB';
  }

  private vaultTimeText(): string {
    if (!this.vaultSyncedAt) { return ''; }
    const d = new Date(this.vaultSyncedAt);
    const p = (n: number): string => (n < 10 ? '0' : '') + n;
    return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' +
      p(d.getHours()) + ':' + p(d.getMinutes());
  }

  private async syncVaultCache(): Promise<void> {
    if (this.vaultSyncing) { return; }
    this.vaultSyncing = true;
    this.vaultError = '';
    try {
      const d: Record<string, Object> = await this.post('/vault/cache/sync', '{}');
      this.applyVaultStatus(d);
      for (let i = 0; i < 300; i++) {
        await new Promise<void>((resolve) => { setTimeout(() => { resolve(); }, 1000); });
        const s: Record<string, Object> = await this.get('/vault/cache/status');
        this.applyVaultStatus(s);
        if (!this.vaultSyncing) { break; }
      }
      if (this.vaultError.length > 0) { this.error = 'Vault 同步失败：' + this.vaultError; }
    } catch (e) {
      this.vaultSyncing = false;
      this.error = 'Vault 同步失败：' + (e as Error).message;
    }
  }

  private async clearVaultCache(): Promise<void> {
    try {
      const d: Record<string, Object> = await this.post('/vault/cache/clear', '{}');
      this.applyVaultStatus(d);
    } catch (e) {
      this.error = '清空 Vault 缓存失败：' + (e as Error).message;
    }
  }

  private async act(path: string, okText: string): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const r: Record<string, Object> = await this.get(path);
      const ok: boolean = r['ok'] as boolean;
      this.note = ok ? okText : ((r['error'] as string) || '操作失败');
      await this.load();
    } catch (e) {
      this.error = '操作失败：' + (e as Error).message;
    }
    this.busy = false;
  }

  private modelsOfCurrent(): string[] {
    for (let i = 0; i < this.providers.length; i++) {
      if (this.providers[i].id === this.provider) {
        return this.providers[i].models;
      }
    }
    return [];
  }

  private effortLabel(e: string): string {
    if (e === 'none') { return '关'; }
    if (e === 'low') { return '低'; }
    if (e === 'medium') { return '中'; }
    if (e === 'high') { return '高'; }
    return e;
  }

  private refreshModelList(listIn: string[] | null, effortIn: Record<string, string> | null): void {
    let list: string[] = listIn === null ? this.pvModels.split(',') : listIn;
    list = list.map((x: string) => x.trim()).filter((x: string) => x.length > 0);
    const old: string[] = this.pvModelList;
    const oldE: string[] = this.pvEfforts;
    const efforts: string[] = [];
    for (const m of list) {
      let e: string = '';
      if (effortIn !== null && effortIn[m]) {
        e = effortIn[m];
      } else {
        const idx: number = old.indexOf(m);
        e = idx >= 0 ? oldE[idx] : 'high';
      }
      efforts.push(e);
    }
    this.pvModelList = list;
    this.pvEfforts = efforts;
    if (this.pvDefaultModel.length === 0 || list.indexOf(this.pvDefaultModel) < 0) {
      this.pvDefaultModel = list.length > 0 ? list[0] : '';
    }
  }

  private setModelEffort(i: number, level: string): void {
    const arr: string[] = this.pvEfforts.slice();
    arr[i] = level;
    this.pvEfforts = arr;
  }

  private saveProvider(): void {
    if (this.pvBase.trim().length === 0 || this.pvModels.trim().length === 0) {
      this.note = 'base 和 models 不能为空';
      return;
    }
    const id: string = this.pvNew ? this.pvId.trim() : this.pvId;
    if (id.length === 0) {
      this.note = '请填 Provider id';
      return;
    }
    const map: Record<string, string> = {};
    for (let i = 0; i < this.pvModelList.length; i++) { map[this.pvModelList[i]] = this.pvEfforts[i] || 'high'; }
    const path: string = (this.pvNew ? '/provider/add' : '/provider/update') +
      '?id=' + encodeURIComponent(id) +
      '&name=' + encodeURIComponent(this.pvName || id) +
      '&base=' + encodeURIComponent(this.pvBase.trim()) +
      '&key=' + encodeURIComponent(this.pvKey.trim()) +
      '&models=' + encodeURIComponent(this.pvModels.trim()) +
      '&defaultModel=' + encodeURIComponent(this.pvDefaultModel) +
      '&effortMap=' + encodeURIComponent(JSON.stringify(map));
    this.act(path, 'Provider 已保存').then(() => {
      this.pvNew = false;
      this.pvKey = '';
    });
  }

  private async testProvider(): Promise<void> {
    if (this.pvTesting) { return; }
    this.pvTesting = true;
    this.pvTestResult = '';
    try {
      const id: string = this.pvNew ? '' : this.pvId;
      const r: Record<string, Object> = await this.get('/provider/test?id=' + encodeURIComponent(id));
      const ok: boolean = r['ok'] as boolean;
      const ms: number = (r['ms'] === undefined ? 0 : r['ms']) as number;
      const model: string = (r['model'] === undefined ? '' : r['model']) as string;
      const text: string = (r['text'] === undefined ? '' : r['text']) as string;
      const err: string = (r['error'] === undefined ? '' : r['error']) as string;
      this.pvTestResult = ok ? ('OK · ' + ms + 'ms · ' + model + (text ? ' · ' + text : '')) :
        ('失败 · ' + ms + 'ms · ' + (err || ('HTTP ' + String(r['status']))));
    } catch (e) {
      this.pvTestResult = '失败：' + (e as Error).message;
    }
    this.pvTesting = false;
  }

  private startNewProvider(): void {
    this.pvNew = true;
    this.pvId = '';
    this.pvName = '';
    this.pvBase = '';
    this.pvKey = '';
    this.pvModels = '';
    this.note = '';
  }

  // ── 飞书授权 ──────────────────────────────────────────────────────────────
  private async loadFeishu(): Promise<void> {
    try {
      const r: Record<string, Object> = await this.get('/feishu/login/status');
      this.feishuAuthorized = r['authorized'] as boolean;
      this.feishuState = r['state'] as string;
      if (!this.feishuAuthorized && (r['state'] as string) === 'pending') {
        this.feishuCode = r['user_code'] as string;
        this.feishuUrl = r['verification_uri'] as string;
      }
    } catch (e) {
      // ignore
    }
  }

  private openUrl(u: string): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.workdir = ctx.filesDir + '/workspace';
      ctx.openLink(u).catch(() => {});
    } catch (e) {
      // ignore
    }
  }

  private async startFeishu(): Promise<void> {
    try {
      const r: Record<string, Object> = await this.post('/feishu/login/start', '{}');
      if (!(r['ok'] as boolean)) {
        this.note = '发起授权失败：' + (r['error'] as string);
        return;
      }
      this.feishuCode = r['user_code'] as string;
      this.feishuUrl = r['verification_uri'] as string;
      this.feishuState = 'pending';
      this.feishuAuthorized = false;
      this.note = '';
      this.openUrl(this.feishuUrl);
      this.pollFeishu();
    } catch (e) {
      this.note = '发起授权失败：' + (e as Error).message;
    }
  }

  private pollFeishu(): void {
    if (this.feishuTimer >= 0) {
      clearInterval(this.feishuTimer);
    }
    this.feishuTimer = setInterval(async () => {
      try {
        const r: Record<string, Object> = await this.get('/feishu/login/status');
        this.feishuState = r['state'] as string;
        if (r['authorized'] as boolean) {
          this.feishuAuthorized = true;
          this.note = '飞书授权成功';
          if (this.feishuTimer >= 0) {
            clearInterval(this.feishuTimer);
            this.feishuTimer = -1;
          }
        } else if ((r['state'] as string) === 'error' || (r['state'] as string) === 'expired') {
          this.note = '授权失败：' + (r['error'] as string);
          if (this.feishuTimer >= 0) {
            clearInterval(this.feishuTimer);
            this.feishuTimer = -1;
          }
        }
      } catch (e) {
        // ignore
      }
    }, 2500);
  }

  // ── 文件 ──────────────────────────────────────────────────────────────────
  private async loadDir(d: string): Promise<void> {
    try {
      const r: Record<string, Object> = await this.get('/files?dir=' + encodeURIComponent(d));
      this.dir = d;
      this.root = r['root'] as string;
      const raw: Object[] = r['entries'] as Object[];
      const arr: FileItem[] = [];
      for (let i = 0; i < raw.length; i++) {
        const e: Record<string, Object> = raw[i] as Record<string, Object>;
        arr.push({ name: e['name'] as string, type: e['type'] as string, size: e['size'] as number });
      }
      this.files = arr;
      this.fileEditing = false;
    } catch (e) {
      // ignore
    }
  }

  private async openFile(p: string): Promise<void> {
    try {
      const r: Record<string, Object> = await this.get('/file?path=' + encodeURIComponent(p));
      this.filePath = p;
      this.fileContent = r['content'] as string;
      this.fileEditing = true;
      this.note = '';
    } catch (e) {
      this.note = '打开失败：' + (e as Error).message;
    }
  }

  private async saveFile(): Promise<void> {
    try {
      const r: Record<string, Object> = await this.post('/file/put',
        JSON.stringify({ path: this.filePath, content: this.fileContent }));
      this.note = (r['ok'] as boolean) ? '已保存 · ' + this.fileContent.length + ' 字' : ((r['error'] as string) || '保存失败');
    } catch (e) {
      this.note = '保存失败：' + (e as Error).message;
    }
  }

  private async createFile(): Promise<void> {
    const n: string = this.newFileName.trim();
    if (n.length === 0) {
      return;
    }
    const p: string = this.dir.length > 0 ? this.dir + '/' + n : n;
    try {
      await this.post('/file/put', JSON.stringify({ path: p, content: '' }));
      this.newFileName = '';
      await this.openFile(p);
    } catch (e) {
      this.note = '新建失败：' + (e as Error).message;
    }
  }

  private parentDir(): string {
    const i: number = this.dir.lastIndexOf('/');
    return i <= 0 ? '' : this.dir.substring(0, i);
  }

  // ── 规则编辑 ──────────────────────────────────────────────────────────────
  private async openRules(scope: string): Promise<void> {
    this.view = 'rules';
    this.rulesScope = scope;
    await this.loadRules();
  }

  private async loadRules(): Promise<void> {
    const rel: string = this.rulesScope === 'memory'
      ? this.curDir + '/MEMORY.md'
      : this.curDir + '/AGENTS.md';
    try {
      const r: Record<string, Object> = await this.get('/file?path=' + encodeURIComponent(rel));
      this.rulesText = r['content'] as string;
    } catch (e) {
      this.rulesText = '';
    }
  }

  private async saveRules(): Promise<void> {
    const rel: string = this.rulesScope === 'memory'
      ? this.curDir + '/MEMORY.md'
      : this.curDir + '/AGENTS.md';
    try {
      await this.post('/file/put', JSON.stringify({ path: rel, content: this.rulesText }));
      this.note = this.rulesScope === 'memory' ? 'MEMORY.md 已保存' : 'AGENTS.md 已保存';
    } catch (e) {
      this.note = '保存失败：' + (e as Error).message;
    }
  }

  private back(): void {
    if (this.view === 'files' && this.fileEditing) {
      this.fileEditing = false;
      this.note = '';
      return;
    }
    if (this.view !== 'main') {
      this.view = 'main';
      this.note = '';
      return;
    }
    this.onClose();
  }

  private title(): string {
    if (this.view === 'files') { return this.fileEditing ? this.filePath : ('文件 · /' + this.dir); }
    if (this.view === 'rules') { return this.rulesScope === 'memory' ? 'MEMORY.md' : 'AGENTS.md'; }
    return '本地 Agent';
  }

  @Builder
  providerSection() {
    Column({ space: 8 }) {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.providers, (p: ProviderItem) => {
                Row() {
                  Chip2({ label: p.name, active: p.id === this.provider, onTap: () => {
                    this.act('/provider?id=' + encodeURIComponent(p.id), '已切换 Provider');
                  } })
                }.margin({ right: 6, bottom: 6 })
              }, (p: ProviderItem) => p.id)
            }.width('100%')

            Row({ space: 8 }) {
              Button('新建 Provider').fontSize(12).height(32).backgroundColor('#141A24')
                .fontColor('#C7D2E0').onClick(() => { this.startNewProvider(); })
              if (this.pvId.length > 0 && !this.pvNew) {
                Button('删除').fontSize(12).height(32).backgroundColor('#2A1418').fontColor('#FF5A6E')
                  .onClick(() => {
                    this.act('/provider/del?id=' + encodeURIComponent(this.pvId), '已删除 Provider');
                  })
              }
            }.width('100%')

            TextInput({ text: this.pvId, placeholder: 'Provider id（英文）' })
              .height(36).fontSize(12).width('100%').enabled(this.pvNew)
              .backgroundColor('#141A24').fontColor('#FFFFFF').placeholderColor('#5A6A80')
              .onChange((v: string) => { this.pvId = v; })
            TextInput({ text: this.pvName, placeholder: '显示名' })
              .height(36).fontSize(12).width('100%').backgroundColor('#141A24')
              .fontColor('#FFFFFF').placeholderColor('#5A6A80')
              .onChange((v: string) => { this.pvName = v; })
            TextInput({ text: this.pvBase, placeholder: 'Base URL' })
              .height(36).fontSize(12).width('100%').backgroundColor('#141A24')
              .fontColor('#FFFFFF').placeholderColor('#5A6A80')
              .onChange((v: string) => { this.pvBase = v; })
            TextInput({ text: this.pvKey, placeholder: 'API Key（留空表示不改）' })
              .height(36).fontSize(12).width('100%').type(InputType.Password)
              .backgroundColor('#141A24').fontColor('#FFFFFF').placeholderColor('#5A6A80')
              .onChange((v: string) => { this.pvKey = v; })
            TextInput({ text: this.pvModels, placeholder: '模型列表，逗号分隔' })
              .height(36).fontSize(12).width('100%').backgroundColor('#141A24')
              .fontColor('#FFFFFF').placeholderColor('#5A6A80')
              .onChange((v: string) => { this.pvModels = v; this.refreshModelList(null, null); })

            Text('默认模型').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 6 })
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.pvModelList, (m: string) => {
                Row() {
                  Chip2({ label: m, active: m === this.pvDefaultModel, onTap: () => {
                    this.pvDefaultModel = m;
                  } })
                }.margin({ right: 6, bottom: 6 })
              }, (m: string) => 'd-' + m)
            }.width('100%')

            Text('每个模型的默认思考强度').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 6 })
            ForEach(this.pvModelList, (m: string, i: number) => {
              Column({ space: 4 }) {
                Text(m).fontSize(11).fontColor('#C7D2E0').width('100%')
                Row({ space: 6 }) {
                  Chip2({ label: '关', active: this.pvEfforts[i] === 'none', onTap: () => { this.setModelEffort(i, 'none'); } })
                  Chip2({ label: '低', active: this.pvEfforts[i] === 'low', onTap: () => { this.setModelEffort(i, 'low'); } })
                  Chip2({ label: '中', active: this.pvEfforts[i] === 'medium', onTap: () => { this.setModelEffort(i, 'medium'); } })
                  Chip2({ label: '高', active: this.pvEfforts[i] === 'high', onTap: () => { this.setModelEffort(i, 'high'); } })
                }.width('100%')
              }
              .width('100%')
              .padding({ top: 4, bottom: 4 })
            }, (m: string, i: number) => 'e-' + m + i)
            Row({ space: 10 }) {
              Button(this.pvNew ? '添加 Provider' : '保存 Provider')
                .fontSize(13).height(36).onClick(() => { this.saveProvider(); })
              Button(this.pvTesting ? '测试中…' : '测试当前 Provider')
                .fontSize(13).height(36)
                .enabled(!this.pvTesting)
                .onClick(() => { this.testProvider(); })
            }.width('100%')
            if (this.pvTestResult.length > 0) {
              Text(this.pvTestResult).fontSize(11)
                .fontColor(this.pvTestResult.indexOf('OK') >= 0 ? '#00F0FF' : '#FF5A6E')
                .width('100%')
            }

    }
    .width('100%')
  }

  @Builder
  label(t: string) {
    Text(t).fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
  }

  build() {
    Column({ space: 8 }) {
      if (this.mode === 'provider') {
        Text('Provider').fontSize(18).fontWeight(FontWeight.Bold).fontColor('#FFFFFF').width('100%')
        Text('本地 Agent 的模型来源。填 Base URL、Key 和模型列表；与云端 Hub 的 Token 无关。')
          .fontSize(11).fontColor('#7C8AA0').width('100%')
        Scroll() {
          Column() { this.providerSection() }
            .width('100%')
            .padding({ bottom: 24 })
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
      } else {
      if (!this.embedded) {
      Row({ space: 10 }) {
        Text('‹ 返回')
          .fontSize(15)
          .fontColor('#8FA3BD')
          .onClick(() => {
            this.back();
          })
        Text(this.title())
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.view === 'files' && this.fileEditing) {
          Button('保存').fontSize(14).height(34).onClick(() => { this.saveFile(); })
        } else if (this.view === 'rules') {
          Button('保存').fontSize(14).height(34).onClick(() => { this.saveRules(); })
        } else if (this.view === 'files' && this.dir.length > 0) {
          Text('上一级').fontSize(13).fontColor('#8FA3BD').onClick(() => { this.loadDir(this.parentDir()); })
        }
      }
      .width('100%')
      }

      if (!this.nodeReady) {
        Text('Node 启动中…').fontSize(12).fontColor('#FFB020').width('100%')
      }
      Text('工作目录：' + this.workdir).fontSize(11).fontColor('#5A6A80').width('100%')
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.error.length > 0) {
        Text(this.error).fontSize(12).fontColor('#FF5A6E').width('100%')
      }
      if (this.note.length > 0) {
        Text(this.note).fontSize(12).fontColor('#00F0FF').width('100%')
      }

      if (this.view === 'files') {
        if (this.fileEditing) {
          TextArea({ text: this.fileContent, placeholder: '文件内容…' })
            .layoutWeight(1).width('100%').fontSize(13).fontColor('#E6EDF7')
            .placeholderColor('#5A6A80').backgroundColor('#10151E').borderRadius(8).padding(12)
            .onChange((v: string) => { this.fileContent = v; })
        } else {
          Text(this.root).fontSize(10).fontColor('#5A6A80').width('100%').maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Row({ space: 8 }) {
            TextInput({ text: this.newFileName, placeholder: '新文件名，如 .feishu.json' })
              .layoutWeight(1).height(36).fontSize(12).backgroundColor('#141A24')
              .fontColor('#FFFFFF').placeholderColor('#5A6A80')
              .onChange((v: string) => { this.newFileName = v; })
            Button('新建').fontSize(12).height(36)
              .enabled(this.newFileName.trim().length > 0)
              .onClick(() => { this.createFile(); })
          }.width('100%')
          List({ space: 6 }) {
            ForEach(this.files, (f: FileItem) => {
              ListItem() {
                Row({ space: 8 }) {
                  Text(f.type === 'dir' ? '目录' : '文件').fontSize(10).fontColor('#5A6A80').width(30)
                  Text(f.name).fontSize(14).fontColor('#E6EDF7').layoutWeight(1)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (f.type !== 'dir') {
                    Text(String(Math.max(1, Math.floor(f.size / 1024))) + ' KB')
                      .fontSize(10).fontColor('#5A6A80')
                  }
                }
                .width('100%').padding(10).backgroundColor('#10151E').borderRadius(8)
                .onClick(() => {
                  if (f.type === 'dir') {
                    this.loadDir(this.dir.length > 0 ? this.dir + '/' + f.name : f.name);
                  } else {
                    this.openFile(this.dir.length > 0 ? this.dir + '/' + f.name : f.name);
                  }
                })
              }
            }, (f: FileItem) => f.name)
          }.layoutWeight(1).width('100%').scrollBar(BarState.Off)
        }
      } else if (this.view === 'rules') {
        Row({ space: 8 }) {
          Chip2({ label: 'AGENTS.md', active: this.rulesScope === 'agent',
            onTap: () => { this.rulesScope = 'agent'; this.loadRules(); } })
          Chip2({ label: 'MEMORY.md', active: this.rulesScope === 'memory',
            onTap: () => { this.rulesScope = 'memory'; this.loadRules(); } })
        }.width('100%')
        TextArea({ text: this.rulesText, placeholder: '写规则或记忆…' })
          .layoutWeight(1).width('100%').fontSize(13).fontColor('#E6EDF7')
          .placeholderColor('#5A6A80').backgroundColor('#10151E').borderRadius(8).padding(12)
          .onChange((v: string) => { this.rulesText = v; })
      } else {
        Scroll() {
          Column({ space: 8 }) {
            Text('Agent（当前：' + this.agentName + '）').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.agents, (a: AgentItem) => {
                Row() {
                  Chip2({ label: a.name, active: a.id === this.currentAgent, onTap: () => {
                    this.act('/agent/switch?id=' + encodeURIComponent(a.id), '已切换 Agent');
                  } })
                }.margin({ right: 6, bottom: 6 })
              }, (a: AgentItem) => a.id)
            }.width('100%')

            Row({ space: 8 }) {
              TextInput({ text: this.renameTo, placeholder: '重命名当前 Agent' })
                .layoutWeight(1).height(38).fontSize(13).backgroundColor('#141A24')
                .fontColor('#FFFFFF').placeholderColor('#5A6A80')
                .onChange((v: string) => { this.renameTo = v; })
              Button('改名').fontSize(13).height(38)
                .enabled(this.renameTo.trim().length > 0 && !this.busy)
                .onClick(() => {
                  const n: string = this.renameTo.trim();
                  if (n.length > 0) {
                    this.renameTo = '';
                    this.act('/agent/rename?id=' + encodeURIComponent(this.currentAgent) +
                      '&name=' + encodeURIComponent(n), '已改名');
                  }
                })
            }.width('100%')

            Row({ space: 8 }) {
              TextInput({ text: this.newName, placeholder: '新 Agent 名字' })
                .layoutWeight(1).height(38).fontSize(13).backgroundColor('#141A24')
                .fontColor('#FFFFFF').placeholderColor('#5A6A80')
                .onChange((v: string) => { this.newName = v; })
              TextInput({ text: this.newDir, placeholder: '目录（可空，默认 agents/<id>）' })
                .layoutWeight(1).height(38).fontSize(12).backgroundColor('#141A24')
                .fontColor('#FFFFFF').placeholderColor('#5A6A80')
                .onChange((v: string) => { this.newDir = v; })
              Button('新建').fontSize(13).height(38)
                .enabled(this.newName.trim().length > 0 && !this.busy)
                .onClick(() => {
                  const n: string = this.newName.trim();
                  const d: string = this.newDir.trim();
                  if (n.length > 0) {
                    this.newName = '';
                    this.newDir = '';
                    this.act('/agent/new?name=' + encodeURIComponent(n) + '&dir=' + encodeURIComponent(d), '已新建 Agent');
                  }
                })
            }.width('100%')

            Text('目录（当前 Agent 的工作目录，workspace 下的子目录）').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
            Row({ space: 8 }) {
              TextInput({ text: this.dirDraft, placeholder: '例如 agents/default' })
                .layoutWeight(1).height(38).fontSize(12).backgroundColor('#141A24')
                .fontColor('#FFFFFF').placeholderColor('#5A6A80')
                .onChange((v: string) => { this.dirDraft = v; })
              Button('保存目录').fontSize(12).height(38)
                .enabled(this.dirDraft.trim().length > 0 && !this.busy)
                .onClick(() => {
                  this.act('/agent/setdir?id=' + encodeURIComponent(this.currentAgent) +
                    '&dir=' + encodeURIComponent(this.dirDraft.trim()), '目录已更新');
                })
            }.width('100%')
            Text('根目录是 App 默认 workspace；这里填子目录，文件、技能、规则都会落在该目录下。')
              .fontSize(10).fontColor('#4E5A6B').width('100%')

            Text('Provider（当前：' + this.provider + '）').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.providers, (p: ProviderItem) => {
                Row() {
                  Chip2({ label: p.name, active: p.id === this.provider, onTap: () => {
                    this.act('/provider?id=' + encodeURIComponent(p.id), '已切换 Provider');
                  } })
                }.margin({ right: 6, bottom: 6 })
              }, (p: ProviderItem) => 'local-' + p.id)
            }.width('100%')
            Text('Provider 的地址、Key、默认模型在 Provider 页编辑；这里只选当前 Agent 用哪个。')
              .fontSize(10).fontColor('#4E5A6B').width('100%')

            Text('默认模型（provider：' + this.provider + '）').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.modelsOfCurrent(), (m: string) => {
                Row() {
                  Chip2({ label: m, active: m === this.model, onTap: () => {
                    this.act('/model?name=' + encodeURIComponent(m), '模型已切换');
                  } })
                }.margin({ right: 6, bottom: 6 })
              }, (m: string) => m)
            }.width('100%')

            Text('思考强度（当前：' + this.effortLabel(this.effort) + '）').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
            Row({ space: 8 }) {
              Chip2({ label: '关', active: this.effort === 'none', onTap: () => { this.act('/think?level=none', '已设置'); } })
              Chip2({ label: '低', active: this.effort === 'low', onTap: () => { this.act('/think?level=low', '已设置'); } })
              Chip2({ label: '中', active: this.effort === 'medium', onTap: () => { this.act('/think?level=medium', '已设置'); } })
              Chip2({ label: '高', active: this.effort === 'high', onTap: () => { this.act('/think?level=high', '已设置'); } })
            }.width('100%')

            Row({ space: 12 }) {
              Text('长期记忆（' + this.memory.length + ' 条）')
                .fontSize(12).fontColor('#7C8AA0').layoutWeight(1).margin({ top: 10 })
              Text('编辑').fontSize(12).fontColor('#00F0FF')
                .onClick(() => { this.openRules('memory'); })
              Text('清空').fontSize(12).fontColor('#FF5A6E')
                .onClick(() => { this.act('/memory?op=clear', '已清空'); })
            }.width('100%')
            if (this.memory.length > 0) {
              ForEach(this.memory, (m: string, i: number) => {
                Text('· ' + m).fontSize(12).fontColor('#C7D2E0').width('100%')
              }, (m: string, i: number) => String(i))
            }

            Text('技能（' + this.skills.length + '）').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
            ForEach(this.skills, (s: SkillItem) => {
              Row({ space: 8 }) {
                Text(s.name + '：' + s.description).fontSize(12).fontColor('#C7D2E0').layoutWeight(1)
                Text('编辑').fontSize(11).fontColor('#00F0FF')
              }
              .width('100%')
              .padding({ top: 3, bottom: 3 })
              .onClick(() => {
                this.view = 'files';
                this.openFile(this.curDir + '/skills/' + s.id + '/SKILL.md');
              })
            }, (s: SkillItem) => s.id)

            Text('规则与记忆').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
            Row({ space: 12 }) {
              Text('AGENTS.md / MEMORY.md').fontSize(12).fontColor('#5A6A80').layoutWeight(1)
              Text('编辑').fontSize(12).fontColor('#00F0FF')
                .onClick(() => { this.openRules('agent'); })
            }.width('100%')

            Text('文件（workspace）').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
            Row({ space: 12 }) {
              Text(this.workdir).fontSize(10).fontColor('#5A6A80').layoutWeight(1)
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text('打开').fontSize(12).fontColor('#00F0FF')
                .onClick(() => {
                  this.view = 'files';
                  this.loadDir(this.curDir.length > 0 ? this.curDir : '');
                })
            }.width('100%')

            if (this.feishuEnabled) {
              Text('飞书授权（' + (this.feishuAuthorized ? '已授权，user 身份' : '未授权') + '）').fontSize(12).fontColor('#7C8AA0').width('100%').margin({ top: 10 })
              Row({ space: 12 }) {
                Button(this.feishuAuthorized ? '重新授权' : '授权')
                  .fontSize(12).height(32).onClick(() => { this.startFeishu(); })
                if (this.feishuState === 'pending' && this.feishuCode.length > 0) {
                  Text('用户码：' + this.feishuCode).fontSize(12).fontColor('#00F0FF')
                }
              }.width('100%')
            }
          }
          .width('100%')
          .padding({ bottom: 24 })
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
      }
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 12 })
    .backgroundColor('#0B0D12')
  }
}
