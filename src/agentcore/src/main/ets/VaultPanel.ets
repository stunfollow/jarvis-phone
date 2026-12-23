import { common } from '@kit.AbilityKit';
import http from '@ohos.net.http';
import { AgentRuntime } from './AgentRuntime';

/**
 * 设置里的独立 Vault 页：只负责本地缓存状态和手动同步。
 * 不自动同步；点一次「立即同步」就是全量更新。
 */
@Component
export struct VaultPanel {
  @State ready: boolean = false;
  @State syncing: boolean = false;
  @State stale: boolean = false;
  @State files: number = 0;
  @State bytes: number = 0;
  @State syncedAt: number = 0;
  @State error: string = '';
  @State note: string = '';
  @State lastSummary: string = '';

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    AgentRuntime.get().ensureStarted(ctx).then((ok: boolean) => {
      if (ok) {
        this.load();
      } else {
        this.error = '本地 Node 未启动：' + AgentRuntime.get().lastErr();
      }
    });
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
        const body = resp.result as string;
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
        const body = resp.result as string;
        req.destroy();
        try { resolve(JSON.parse(body) as Record<string, Object>); } catch (e) { reject(new Error('解析失败')); }
      }).catch((e: Error) => { req.destroy(); reject(e); });
    });
  }

  private apply(d: Record<string, Object>): void {
    this.ready = d['ready'] === true;
    this.syncing = d['syncing'] === true;
    this.stale = d['stale'] === true;
    this.files = Number(d['files'] || 0);
    this.bytes = Number(d['bytes'] || 0);
    this.syncedAt = Number(d['syncedAt'] || 0);
    this.error = String(d['lastError'] || '');
    const ls = d['lastSummary'];
    if (ls !== undefined && ls !== null && typeof ls === 'object') {
      const o = ls as Record<string, Object>;
      const mode = String(o['mode'] || '');
      this.lastSummary = (mode === 'incremental' ? '增量' : '全量') + '：新增 ' + Number(o['added'] || 0) +
        ' / 更新 ' + Number(o['updated'] || 0) + ' / 删除 ' + Number(o['deleted'] || 0) +
        ' / 跳过 ' + Number(o['skipped'] || 0) + '，' + Math.round(Number(o['ms'] || 0) / 1000) + ' 秒' +
        (o['cancelled'] === true ? '（已取消）' : '');
    } else {
      this.lastSummary = '';
    }
  }

  private async load(): Promise<void> {
    try {
      this.apply(await this.get('/vault/cache/status'));
    } catch (e) {
      this.error = (e as Error).message;
    }
  }

  private sizeText(): string {
    if (!this.ready) { return '未缓存'; }
    return this.files + ' 个文件 / ' + (this.bytes / (1024 * 1024)).toFixed(1) + ' MB';
  }

  private timeText(): string {
    if (!this.syncedAt) { return ''; }
    const d = new Date(this.syncedAt);
    const p = (n: number): string => (n < 10 ? '0' : '') + n;
    return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' +
      p(d.getHours()) + ':' + p(d.getMinutes());
  }

  private async sync(mode: string): Promise<void> {
    if (this.syncing) { return; }
    this.syncing = true;
    this.note = '';
    this.error = '';
    try {
      this.apply(await this.post('/vault/cache/sync', JSON.stringify({ mode: mode })));
      for (let i = 0; i < 300; i++) {
        await new Promise<void>((resolve) => { setTimeout(() => { resolve(); }, 1000); });
        await this.load();
        if (!this.syncing) { break; }
      }
      if (this.error.length === 0) { this.note = mode === 'incremental' ? '增量同步完成' : '全量同步完成'; }
    } catch (e) {
      this.syncing = false;
      this.error = (e as Error).message;
    }
  }

  private async cancel(): Promise<void> {
    try {
      this.apply(await this.post('/vault/cache/cancel', '{}'));
      this.note = '正在取消…';
    } catch (e) {
      this.error = (e as Error).message;
    }
  }

  private async clear(): Promise<void> {
    try {
      this.apply(await this.post('/vault/cache/clear', '{}'));
      this.note = '缓存已清空';
    } catch (e) {
      this.error = (e as Error).message;
    }
  }

  build() {
    Scroll() {
      Column() {
        Text('Vault 缓存').fontSize(16).fontColor('#E6EDF7').fontWeight(FontWeight.Medium)
          .width('100%').margin({ bottom: 6 })
        Text('把 Obsidian 的 Wiki、Capture、RAW、A2A-Box 缓存到手机。全量适合首次或重建，增量只传有变化的文件。')
          .fontSize(12).fontColor('#7C8AA0').width('100%').margin({ bottom: 14 })

        Column() {
          Text(this.syncing ? '同步中…' : this.sizeText())
            .fontSize(15).fontColor('#E6EDF7').width('100%')
          if (this.syncedAt > 0) {
            Text('上次同步：' + this.timeText() + (this.stale ? '（有新的 Capture 或工单，需重新同步）' : ''))
              .fontSize(11).fontColor('#7C8AA0').width('100%').margin({ top: 4 })
          }
          if (this.error.length > 0) {
            Text(this.error).fontSize(11).fontColor('#FF6B6B').width('100%').margin({ top: 6 })
          }
          if (this.note.length > 0) {
            Text(this.note).fontSize(11).fontColor('#7BE495').width('100%').margin({ top: 6 })
          }
          if (this.lastSummary.length > 0) {
            Text(this.lastSummary).fontSize(11).fontColor('#9FB0C6').width('100%').margin({ top: 6 })
          }
          // 三个按钮固定一行：增量 / 全量 / 清除缓存（最右，警示色）。
          // 同步中「清除缓存」本来不可用，原位换成「取消」，保持仍是三个按钮不换行。
          Row({ space: 8 }) {
            Button(this.syncing ? '同步中…' : '增量同步')
              .layoutWeight(1).fontSize(13).height(36).padding({ left: 0, right: 0 })
              .enabled(!this.syncing)
              .onClick(() => { this.sync('incremental'); })
            Button('全量同步')
              .layoutWeight(1).fontSize(13).height(36).padding({ left: 0, right: 0 })
              .enabled(!this.syncing)
              .onClick(() => { this.sync('full'); })
            if (this.syncing) {
              Button('取消')
                .layoutWeight(1).fontSize(13).height(36).padding({ left: 0, right: 0 })
                .fontColor('#6FBEFF').backgroundColor('#13222F')
                .onClick(() => { this.cancel(); })
            } else {
              Button('清除缓存')
                .layoutWeight(1).fontSize(13).height(36).padding({ left: 0, right: 0 })
                .fontColor('#FF8A8A').backgroundColor('#2A1A1E')
                .enabled(this.ready)
                .onClick(() => { this.clear(); })
            }
          }.width('100%').margin({ top: 14 })
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#11161F')
        .borderRadius(12)
        .border({ width: 1, color: '#202838' })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 14, bottom: 24 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
    .backgroundColor('#0B0D12')
  }
}
