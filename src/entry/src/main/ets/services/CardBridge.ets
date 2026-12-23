// 1×2 卡片桥：记录 formId，语音状态变化时回刷卡片。
import common from '@ohos.app.ability.common';
import preferences from '@ohos.data.preferences';
import formProvider from '@ohos.app.form.formProvider';
import formBindingData from '@ohos.app.form.formBindingData';
import hilog from '@ohos.hilog';

const STORE = 'jarvis_phone';
const IDS_KEY = 'form_ids';
const STATE_KEY = 'card_state';

function labelOf(state: string): string {
  if (state === 'listening') {
    return '正在听…';
  }
  if (state === 'thinking') {
    return '思考中…';
  }
  if (state === 'speaking') {
    return '正在回答…';
  }
  if (state === 'error') {
    return '出错了';
  }
  return '待机';
}

function hintOf(state: string): string {
  if (state === 'listening') {
    return '再点一下，结束发送';
  }
  if (state === 'thinking') {
    return '再点一下，取消';
  }
  if (state === 'speaking') {
    return '再点一下，停播';
  }
  if (state === 'error') {
    return '点一下重试';
  }
  return '点一下说话';
}

async function getPrefs(ctx: common.Context): Promise<preferences.Preferences> {
  return preferences.getPreferences(ctx, STORE);
}

export async function saveFormId(ctx: common.Context, formId: string): Promise<void> {
  if (!formId) {
    return;
  }
  const prefs = await getPrefs(ctx);
  const raw = await prefs.get(IDS_KEY, '[]');
  let ids: string[] = [];
  if (typeof raw === 'string' && raw.length > 0) {
    try {
      ids = JSON.parse(raw) as string[];
    } catch (e) {
      ids = [];
    }
  }
  if (ids.indexOf(formId) < 0) {
    ids.push(formId);
    await prefs.put(IDS_KEY, JSON.stringify(ids));
    await prefs.flush();
  }
}

export async function removeFormId(ctx: common.Context, formId: string): Promise<void> {
  const prefs = await getPrefs(ctx);
  const raw = await prefs.get(IDS_KEY, '[]');
  let ids: string[] = [];
  if (typeof raw === 'string' && raw.length > 0) {
    try {
      ids = JSON.parse(raw) as string[];
    } catch (e) {
      ids = [];
    }
  }
  const next = ids.filter((id: string) => id !== formId);
  await prefs.put(IDS_KEY, JSON.stringify(next));
  await prefs.flush();
}

// state：语音状态；text：右侧要显示的文字（待机时是 Jarvis）
export async function updateCards(ctx: common.Context, state: string, text: string = ''): Promise<void> {
  const prefs = await getPrefs(ctx);
  await prefs.put(STATE_KEY, state);
  await prefs.flush();
  const raw = await prefs.get(IDS_KEY, '[]');
  let ids: string[] = [];
  if (typeof raw === 'string' && raw.length > 0) {
    try {
      ids = JSON.parse(raw) as string[];
    } catch (e) {
      ids = [];
    }
  }
  // 2×4 大卡片要的上下文：Agent、Hub、话题、上一条问答
  const agentName: string = AppStorage.get<string>('agentLabel') || 'Jarvis';
  const hubName: string = AppStorage.get<string>('hubName') || '';
  const topic: string = AppStorage.get<string>('convTitle') || '';
  const lastUser: string = AppStorage.get<string>('voiceUser') || '';
  const lastReply: string = AppStorage.get<string>('voiceReply') || '';
  // 2×4 卡片的 Agent tab（JSON 字符串，卡片自己解析）
  const tabs: string = AppStorage.get<string>('pinnedJson') || '[]';
  // 小卡片固定显示默认唤醒的 Agent
  const wakeLabel: string = AppStorage.get<string>('wakeLabel') || '';
  // 1×2 卡片待机时显示完整的唤醒 Agent 名（带 Hub 前缀，如 M1.jarvis），
  // 否则只写 “jarvis” 分不清是 M5 还是 M1；没有配置才退到 Jarvis。
  const idleText: string = wakeLabel.length > 0 ? wakeLabel : (agentName.length > 0 ? agentName : 'Jarvis');
  const data = formBindingData.createFormBindingData({
    state: state,
    label: labelOf(state),
    // 1×2 卡片的文字：进行中优先显示实时内容；待机优先显示唤醒 Agent
    text: text.length > 0 ? text : (state === 'idle' ? idleText : (lastReply.length > 0 ? lastReply : idleText)),
    agent: agentName,
    hub: hubName,
    topic: topic,
    user: lastUser,
    reply: lastReply,
    hint: hintOf(state),
    tabs: tabs
  });
  hilog.info(0x0000, 'JarvisCard', 'update state=%{public}s text=%{public}s ids=%{public}d', state, text, ids.length);
  for (const id of ids) {
    try {
      await formProvider.updateForm(id, data);
    } catch (e) {
      hilog.error(0x0000, 'JarvisCard', 'update failed: %{public}s', (e as Error).message);
    }
  }
}

export async function getCardState(ctx: common.Context): Promise<string> {
  const prefs = await getPrefs(ctx);
  const v = await prefs.get(STATE_KEY, 'idle');
  return typeof v === 'string' ? v : 'idle';
}

export function cardLabel(state: string): string {
  return labelOf(state);
}
