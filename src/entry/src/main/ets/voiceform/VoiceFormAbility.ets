// 卡片扩展：注册/移除卡片时记录 formId，供 App 回刷状态。
import FormExtensionAbility from '@ohos.app.form.FormExtensionAbility';
import formBindingData from '@ohos.app.form.formBindingData';
import Want from '@ohos.app.ability.Want';
import hilog from '@ohos.hilog';
import formProvider from '@ohos.app.form.formProvider';
import { saveFormId, removeFormId, cardLabel } from '../services/CardBridge';
import commonEventManager from '@ohos.commonEventManager';
import { settingsStore } from '../services/SettingsStore';
import { wakeLabelOf } from '../model/AppSettings';

const TAG: string = 'JarvisForm';
const FORM_ID_KEY: string = 'ohos.extra.param.key.form_identity';
const EVENT_VOICE: string = 'com.ronnie.jarvisphone.VOICE_TOGGLE';
const EVENT_AGENT: string = 'com.ronnie.jarvisphone.AGENT_SELECT';

export default class VoiceFormAbility extends FormExtensionAbility {
  onAddForm(want: Want): formBindingData.FormBindingData {
    const params = want.parameters;
    const formId = params && typeof params[FORM_ID_KEY] === 'string' ? params[FORM_ID_KEY] as string : '';
    hilog.info(0x0000, TAG, 'onAddForm %{public}s', formId);
    saveFormId(this.context, formId).catch((e: Error) => {
      hilog.error(0x0000, TAG, 'saveFormId: %{public}s', e.message);
    });
    // 卡片添加到桌面后异步按已保存的唤醒 Agent 回刷一次，避免表单进程冷启动只能先显示 Jarvis
    if (formId.length > 0) {
      const ctx = this.context;
      settingsStore.init(ctx).then(() => {
        const label: string = wakeLabelOf(settingsStore.get());
        if (label.length > 0) {
          const data = formBindingData.createFormBindingData({
            state: 'idle',
            label: cardLabel('idle'),
            text: label,
            agent: label,
            hub: '',
            topic: '',
            user: '',
            reply: '',
            hint: '点一下说话'
          });
          formProvider.updateForm(formId, data).catch((e: Error) => {
            hilog.error(0x0000, TAG, 'updateForm failed: %{public}s', e.message);
          });
        }
      }).catch((e: Error) => {
        hilog.error(0x0000, TAG, 'refresh wake label failed: %{public}s', e.message);
      });
    }
    return formBindingData.createFormBindingData({
      state: 'idle',
      label: cardLabel('idle'),
      text: 'Jarvis',
      agent: 'Jarvis',
      hub: '',
      topic: '',
      user: '',
      reply: '',
      hint: '点一下说话'
    });
  }

  onRemoveForm(formId: string): void {
    hilog.info(0x0000, TAG, 'onRemoveForm %{public}s', formId);
    removeFormId(this.context, formId).catch((e: Error) => {
      hilog.error(0x0000, TAG, 'removeFormId: %{public}s', e.message);
    });
  }

  onFormEvent(formId: string, message: string): void {
    hilog.info(0x0000, TAG, 'onFormEvent %{public}s', message);
    // 大卡片的 Agent tab：切 Agent，不拉起页面
    try {
      const p = JSON.parse(message) as Record<string, Object>;
      if (p && p['switchAgent'] === true) {
        const hubId = typeof p['hubId'] === 'string' ? p['hubId'] as string : '';
        const agentId = typeof p['agentId'] === 'string' ? p['agentId'] as string : '';
        commonEventManager.publish(EVENT_AGENT, { parameters: { 'hubId': hubId, 'agentId': agentId } }, (err) => {
          if (err && err.code) {
            hilog.error(0x0000, TAG, 'publish agent event failed: %{public}s', err.message);
          }
        });
        return;
      }
    } catch (e) {
      // 不是 JSON：按语音事件处理
    }
    if (message.indexOf('voice') < 0) {
      return;
    }
    // 卡片左侧：发公共事件，让常驻的语音 Ability 切换监听
    commonEventManager.publish(EVENT_VOICE, { parameters: { 'from': 'card' } }, (err) => {
      if (err && err.code) {
        hilog.error(0x0000, TAG, 'publish voice event failed: %{public}s', err.message);
      }
    });
  }
}
