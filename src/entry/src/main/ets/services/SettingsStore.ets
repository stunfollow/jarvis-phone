// 设置持久化：Preferences 存非敏感字段；Token / Key 先随设置一起存，
// 后续接 Asset Store Kit 再迁。所有 key 带项目前缀。
import preferences from '@ohos.data.preferences';
import common from '@ohos.app.ability.common';
import { AppSettings, defaultSettings, mergeSettings } from '../model/AppSettings';

const STORE = 'jarvis_phone';
const KEY = 'settings_v1';

export class SettingsStore {
  private prefs: preferences.Preferences | null = null;
  private initPromise: Promise<void> | null = null;
  private cache: AppSettings = defaultSettings();

  // 初始化只做一次；并发调用共用同一个 Promise。
  // 之前 `if (this.prefs) return` 会在“prefs 已拿到、reload 还没读完”时提前返回，
  // 调用方读到默认设置（空 Token、默认快捷指令）——冷启动偶发“请先设置 Hub Token”的根因。
  async init(ctx: common.Context): Promise<void> {
    if (this.initPromise) {
      return this.initPromise;
    }
    if (this.prefs) {
      return;
    }
    this.initPromise = (async () => {
      this.prefs = await preferences.getPreferences(ctx, STORE);
      await this.reload();
    })();
    try {
      await this.initPromise;
    } catch (e) {
      this.initPromise = null;
      this.prefs = null;
      throw e as Error;
    }
  }

  private async reload(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    const raw = await this.prefs.get(KEY, '');
    if (typeof raw === 'string' && raw.length > 0) {
      try {
        this.cache = mergeSettings(JSON.parse(raw) as AppSettings);
      } catch (e) {
        this.cache = defaultSettings();
      }
    }
    await this.migrateVoice();
  }

  // 1.7.6：车机麦克风取不到声音，默认改为手机内置麦克风；
  // 同时把过短的静音阈值抬到 2.5 秒。只迁一次，之后用户改的值不再覆盖。
  // 1.7.8：默认改成「自动（手机/耳机）」，认出耳机才走耳机麦。
  private async migrateVoice(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    let changed: boolean = false;
    const done176 = await this.prefs.get('migrate_voice_v176', false);
    if (done176 !== true) {
      if (this.cache.micMode !== 'smart') {
        this.cache.micMode = 'phone';
      }
      if (!(typeof this.cache.silenceMs === 'number') || this.cache.silenceMs < 2500) {
        this.cache.silenceMs = 2500;
      }
      await this.prefs.put('migrate_voice_v176', true);
      changed = true;
    }
    const done177 = await this.prefs.get('migrate_voice_v177', false);
    if (done177 !== true) {
      // 用户明确要「不想手动设置」：默认自动选手机/耳机
      this.cache.micMode = 'smart';
      await this.prefs.put('migrate_voice_v177', true);
      changed = true;
    }
    // 2.10.3：按主人要求默认启用声纹门控与语音唤醒；只迁一次，之后仍可在设置里自行关闭
    const done2103 = await this.prefs.get('migrate_voice_v2103', false);
    if (done2103 !== true) {
      this.cache.voiceprintEnabled = true;
      this.cache.wakeWordEnabled = true;
      if (!this.cache.wakeWord || this.cache.wakeWord.trim().length === 0) {
        this.cache.wakeWord = 'jarvis同学';
      }
      await this.prefs.put('migrate_voice_v2103', true);
      changed = true;
    }
    if (changed) {
      await this.prefs.put(KEY, JSON.stringify(this.cache));
      await this.prefs.flush();
    }
  }

  get(): AppSettings {
    return this.cache;
  }

  async save(next: AppSettings): Promise<void> {
    this.cache = next;
    if (!this.prefs) {
      return;
    }
    await this.prefs.put(KEY, JSON.stringify(next));
    await this.prefs.flush();
  }

  // 每个 Hub 记一个会话 id，语音和文字模式共用
  async getConversationId(hubId: string): Promise<string> {
    if (!this.prefs) {
      return '';
    }
    const v = await this.prefs.get(`conv_${hubId}`, '');
    return typeof v === 'string' ? v : '';
  }

  async setConversationId(hubId: string, id: string): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put(`conv_${hubId}`, id);
    await this.prefs.flush();
  }

  // 每个 Agent 上次用的模式：structured(聊天 UI) / terminal(TUI)，冷启动时恢复
  async getMode(key: string): Promise<string> {
    if (!this.prefs) {
      return '';
    }
    const v = await this.prefs.get(`mode_${key}`, '');
    return typeof v === 'string' ? v : '';
  }

  async setMode(key: string, mode: string): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put(`mode_${key}`, mode);
    await this.prefs.flush();
  }
}

export const settingsStore: SettingsStore = new SettingsStore();
