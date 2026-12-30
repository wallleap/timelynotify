import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppContextStore } from '../common/AppContextStore';
import { DOMAIN } from '../common/Constant';

const TAG: string = 'PrefsUtil';

function formatError(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  if (typeof err === 'object') {
    const anyErr = err as Record<string, Object>;
    const parts: string[] = [];
    if (anyErr['code'] !== undefined && anyErr['code'] !== null) {
      parts.push(`code=${String(anyErr['code'])}`);
    }
    if (anyErr['message'] !== undefined && anyErr['message'] !== null) {
      parts.push(`message=${String(anyErr['message'])}`);
    }
    if (parts.length > 0) {
      const all: string = parts.join(' ');
      return all;
    }
    try {
      return JSON.stringify(err);
    } catch (_ignore) {
      return String(err);
    }
  }
  return String(err);
}

// 解析 context：优先入参（组件传入时最准），否则回退全局 AppContextStore
function resolveContext(ctx: common.Context | null): common.Context | null {
  if (ctx) {
    return ctx;
  }
  return AppContextStore.getInstance().getContext();
}

export class PreferencesUtil {
  static readonly KEY_DEVICE_KEY: string = 'device_key';
  static readonly KEY_DEVICE_TOKEN: string = 'device_token';
  static readonly KEY_CLIENT_TOKEN: string = 'client_token';
  static readonly KEY_SERVER_LIST_JSON: string = 'server_list_json';
  static readonly KEY_SERVER_CURRENT_ID: string = 'server_current_id';
  /** 通知视图范围：'true' 为聚合全部服务器，'false' 为仅当前服务器；缺失时默认聚合。 */
  static readonly KEY_SERVER_VIEW_ALL_MODE: string = 'server_view_all_mode';
  static readonly KEY_NOTIFY_ENABLED: string = 'notify_enabled';
  /** 首次空列表点击查看指南的确认标记；Preferences 存字符串，AppStorage 用布尔值同步当前会话。 */
  static readonly KEY_FIRST_USE_GUIDE_ACKNOWLEDGED: string = 'first_use_guide_acknowledged';
  /** 归档加密通知解密后是否也重发本地通知；缺失时关闭，不影响 isArchive 留存策略。 */
  static readonly KEY_ENCRYPTED_NOTIFICATION_RESEND: string = 'encrypted_notification_resend';
  /** 点击系统通知是否优先跳转携带的 URL；缺失时开启，关闭后按详情或首页处理。 */
  static readonly KEY_NOTIFY_CLICK_OPEN_URL: string = 'notify_click_open_url';
  /** 主题颜色模式：'system'（跟随系统）/ 'light'（浅色）/ 'dark'（深色） */
  static readonly KEY_COLOR_MODE: string = 'color_mode';
  /** 沉浸光感开关：'true'（开启，默认）/ 'false'（关闭，走 blur 降级）。仅 API 26+ 生效 */
  static readonly KEY_IMMERSIVE_LIGHT_ENABLED: string = 'immersive_light_enabled';
  /** 智感握姿开关：缺失时开启，关闭后首页操作区固定在右侧。 */
  static readonly KEY_HOLDING_HAND_ENABLED: string = 'holding_hand_enabled';
  /** 防窥开关和模式的 JSON 配置，缺失时关闭并默认选择模糊通知。 */
  static readonly KEY_ANTI_PEEP_SETTINGS: string = 'anti_peep_settings';
  /** 通知列表是否按 group 分组显示：'true'（分组，默认）/ 'false'（平铺不分组） */
  static readonly KEY_GROUP_ENABLED: string = 'group_enabled';
  /** 手机是否允许向前台手表发送本地通知快照。 */
  static readonly KEY_WATCH_SYNC_ENABLED: string = 'watch_sync_enabled';
  /** 用户选定的 Wear Engine 手表随机标识与显示名称，仅保存在手机本地。 */
  static readonly KEY_WATCH_TARGET_ID: string = 'watch_target_id';
  static readonly KEY_WATCH_TARGET_NAME: string = 'watch_target_name';
  /** 记录手表解密内容的设备授权及离线待撤销目标，不存放密钥。 */
  static readonly KEY_WATCH_CONTENT_POLICY: string = 'watch_content_policy';
  /** 用户主动展开的通知分组 group_key 列表，JSON 字符串；同名分组跨服务器共用展开状态。 */
  static readonly KEY_NOTIFY_EXPANDED_GROUPS: string = 'notify_expanded_groups';
  private static readonly STORE_NAME: string = 'timelynotify_prefs';
  private static instance: preferences.Preferences | null = null;

  static async putString(context: common.Context | null, key: string, value: string): Promise<boolean> {
    const store = await PreferencesUtil.getStore(context);
    if (!store) {
      return false;
    }
    try {
      await store.put(key, value);
      await store.flush();
      return true;
    } catch (err) {
      const msg: string = formatError(err);
      hilog.error(DOMAIN, TAG, 'putString 失败 key=%{public}s：%{public}s', key, msg);
      return false;
    }
  }

  static async getString(
    context: common.Context | null,
    key: string,
    defaultValue: string = ''
  ): Promise<string> {
    const store = await PreferencesUtil.getStore(context);
    if (!store) {
      return defaultValue;
    }
    try {
      const value: Object = await store.get(key, defaultValue);
      if (typeof value === 'string') {
        return value;
      }
      return String(value);
    } catch (err) {
      const msg: string = formatError(err);
      hilog.error(DOMAIN, TAG, 'getString 失败 key=%{public}s：%{public}s', key, msg);
      return defaultValue;
    }
  }

  static async has(context: common.Context | null, key: string): Promise<boolean> {
    const store = await PreferencesUtil.getStore(context);
    if (!store) {
      return false;
    }
    try {
      return await store.has(key);
    } catch (err) {
      const msg: string = formatError(err);
      hilog.error(DOMAIN, TAG, 'has 失败 key=%{public}s：%{public}s', key, msg);
      return false;
    }
  }

  static async delete(context: common.Context | null, key: string): Promise<void> {
    const store = await PreferencesUtil.getStore(context);
    if (!store) {
      return;
    }
    try {
      await store.delete(key);
      await store.flush();
    } catch (err) {
      const msg: string = formatError(err);
      hilog.error(DOMAIN, TAG, 'delete 失败 key=%{public}s：%{public}s', key, msg);
    }
  }

  private static async getStore(context: common.Context | null): Promise<preferences.Preferences | null> {
    const ctx: common.Context | null = resolveContext(context);
    if (!ctx) {
      hilog.error(DOMAIN, TAG, 'getStore 无法获取 context');
      return null;
    }
    if (!PreferencesUtil.instance) {
      try {
        PreferencesUtil.instance = await preferences.getPreferences(ctx, PreferencesUtil.STORE_NAME);
      } catch (err) {
        const msg: string = formatError(err);
        hilog.error(DOMAIN, TAG, 'getPreferences 失败：%{public}s', msg);
        return null;
      }
    }
    return PreferencesUtil.instance;
  }
}
