import { common, UIAbility } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { pushService } from '@kit.PushKit';
import { WatchProvisionEntry, WatchProvisioning } from './WatchSyncProtocol';
import { WatchProvisioningService } from './WatchProvisioningService';

const TAG: string = 'WatchPush';
const REQUEST_TIMEOUT_MS: number = 10000;

/** 手表独立推送状态；通知权限单独记录，避免把系统权限误报为网络失败。 */
export enum WatchPushState {
  UNCONFIGURED,
  DISABLED,
  STARTING,
  REGISTERING,
  ACTIVE,
  PARTIAL,
  TOKEN_UNAVAILABLE,
  NETWORK_ERROR
}

/** 首页顶部状态栏使用的只读快照。 */
export class WatchPushStatus {
  state: WatchPushState = WatchPushState.UNCONFIGURED;
  registeredCount: number = 0;
  totalCount: number = 0;
  notificationEnabled: boolean = true;
  tokenAvailable: boolean = false;
  errorCode: number = 0;
}

class PushRegisterRequest extends Object {
  device_key: string = '';
  device_token: string = '';
  platform: string = 'wearable';
}

class PushUnregisterRequest extends Object {
  device_key: string = '';
  device_token?: string;
  platform: string = 'wearable';
}

class PushEnvelope extends Object {
  code: number = 0;
}

class PushHttpResult {
  ok: boolean = false;
  statusCode: number = 0;
  errorCode: number = 0;
}

type PushStatusListener = () => void;

/**
 * 手表独立 Push Kit 服务。手表使用自己的 Token 和共享 device_key，
 * 以 platform=wearable 注册，手机离线时仍由华为通道直接投递。
 */
export class WatchPushService {
  private static ability: UIAbility | null = null;
  private static context: common.UIAbilityContext | null = null;
  private static status: WatchPushStatus = new WatchPushStatus();
  private static listener: PushStatusListener | null = null;
  private static tokenUpdateCallback: ((token: string) => void) | null = null;
  private static token: string = '';
  private static pending: boolean = false;
  private static draining: Promise<void> | null = null;
  private static initialized: boolean = false;

  /** Ability 创建阶段初始化 Token 监听与配置变化订阅。 */
  static initialize(ability: UIAbility, context: common.UIAbilityContext, listener: PushStatusListener): void {
    WatchPushService.ability = ability;
    WatchPushService.context = context;
    WatchPushService.listener = listener;
    WatchProvisioningService.setListener((): void => {
      WatchPushService.scheduleRerun();
    });
    const callback: (token: string) => void = (token: string): void => {
      WatchPushService.onTokenUpdate(token);
    };
    WatchPushService.tokenUpdateCallback = callback;
    try {
      pushService.on('tokenUpdate', ability, callback);
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      hilog.warn(0x0000, TAG, 'Token 更新监听注册失败 code=%{public}d', err.code);
    }
    WatchPushService.initialized = true;
    WatchPushService.refreshStatusFromProvisioning();
  }

  /** Ability 销毁时解除 Token 监听；配置与缓存继续留在本机。 */
  static stop(): void {
    if (WatchPushService.tokenUpdateCallback !== null) {
      try {
        pushService.off('tokenUpdate', WatchPushService.tokenUpdateCallback);
      } catch (_error) {
      }
    }
    WatchPushService.tokenUpdateCallback = null;
    WatchProvisioningService.setListener(null);
    WatchPushService.ability = null;
    WatchPushService.context = null;
    WatchPushService.listener = null;
    WatchPushService.initialized = false;
  }

  /** 返回可渲染状态；页面只读取，不直接修改。 */
  static getStatus(): WatchPushStatus {
    return WatchPushService.status;
  }

  private static publish(): void {
    if (WatchPushService.listener !== null) {
      WatchPushService.listener();
    }
  }

  private static refreshStatusFromProvisioning(): void {
    const config: WatchProvisioning = WatchProvisioningService.getCurrent();
    WatchPushService.status.totalCount = config.entries.length;
    if (config.disabled) {
      WatchPushService.status.state = WatchPushState.DISABLED;
    } else if (config.entries.length === 0) {
      WatchPushService.status.state = WatchPushState.UNCONFIGURED;
      WatchPushService.status.registeredCount = 0;
    }
    WatchPushService.publish();
  }

  /** 应用回到前台时获取 Token、检查通知权限，并幂等重绑所有配置来源。 */
  static start(): Promise<void> {
    if (WatchPushService.draining !== null) {
      return WatchPushService.draining;
    }
    WatchPushService.pending = true;
    WatchPushService.draining = WatchPushService.drain();
    return WatchPushService.draining;
  }

  /** 配置替换或 Token 更新发生在绑定过程中时，确保当前轮结束后再校准一次。 */
  private static scheduleRerun(): void {
    WatchPushService.pending = true;
    WatchPushService.start().catch(() => undefined);
  }

  private static async drain(): Promise<void> {
    try {
      while (WatchPushService.pending) {
        WatchPushService.pending = false;
        await WatchPushService.reconcile();
      }
    } finally {
      WatchPushService.draining = null;
    }
  }

  private static async reconcile(): Promise<void> {
    const config: WatchProvisioning = WatchProvisioningService.getCurrent();
    WatchPushService.status.totalCount = config.entries.length;
    if (config.disabled) {
      WatchPushService.status.state = WatchPushState.DISABLED;
      WatchPushService.status.registeredCount = 0;
      WatchPushService.publish();
      if (config.entries.length === 0) {
        WatchProvisioningService.clear();
        return;
      }
      let allRemoved: boolean = true;
      for (let index: number = 0; index < config.entries.length; index++) {
        const result: PushHttpResult = await WatchPushService.unregister(config.entries[index]);
        if (!result.ok) {
          allRemoved = false;
        }
      }
      if (allRemoved && WatchProvisioningService.getCurrent() === config) {
        WatchProvisioningService.clear();
      }
      return;
    }
    if (config.entries.length === 0) {
      WatchPushService.status.state = WatchPushState.UNCONFIGURED;
      WatchPushService.status.registeredCount = 0;
      WatchPushService.status.tokenAvailable = false;
      WatchPushService.publish();
      return;
    }
    WatchPushService.status.state = WatchPushState.STARTING;
    WatchPushService.publish();
    await WatchPushService.refreshPermission();
    const token: string = await WatchPushService.ensureToken();
    if (token.length === 0) {
      WatchPushService.status.state = WatchPushState.TOKEN_UNAVAILABLE;
      WatchPushService.status.tokenAvailable = false;
      WatchPushService.status.registeredCount = 0;
      WatchPushService.publish();
      return;
    }
    WatchPushService.status.tokenAvailable = true;
    WatchPushService.status.errorCode = 0;
    WatchPushService.status.state = WatchPushState.REGISTERING;
    WatchPushService.publish();
    let registered: number = 0;
    let lastError: number = 0;
    for (let index: number = 0; index < config.entries.length; index++) {
      const entry: WatchProvisionEntry = config.entries[index];
      const result: PushHttpResult = await WatchPushService.register(entry, token);
      if (result.ok) {
        registered++;
      } else {
        lastError = result.errorCode > 0 ? result.errorCode : result.statusCode;
      }
    }
    // 配置在请求期间被替换时，以新一轮校准结果为准。
    if (WatchProvisioningService.getCurrent() !== config) {
      WatchPushService.pending = true;
      return;
    }
    WatchPushService.status.registeredCount = registered;
    WatchPushService.status.totalCount = config.entries.length;
    if (registered === config.entries.length) {
      WatchPushService.status.state = WatchPushState.ACTIVE;
      WatchPushService.status.errorCode = 0;
    } else if (registered > 0) {
      WatchPushService.status.state = WatchPushState.PARTIAL;
      WatchPushService.status.errorCode = lastError;
    } else {
      WatchPushService.status.state = WatchPushState.NETWORK_ERROR;
      WatchPushService.status.errorCode = lastError;
    }
    WatchPushService.publish();
  }

  /** 首次启动或 Token 更新后获取当前手表本应用实例的 Push Token。 */
  private static async ensureToken(): Promise<string> {
    if (WatchPushService.token.length > 0) {
      return WatchPushService.token;
    }
    try {
      const value: string = await pushService.getToken();
      WatchPushService.token = value.trim();
      if (WatchPushService.token.length === 0) {
        WatchPushService.status.errorCode = -1;
        return '';
      }
      WatchPushService.status.errorCode = 0;
      return WatchPushService.token;
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      WatchPushService.status.errorCode = err.code ? err.code : -1;
      hilog.warn(0x0000, TAG, '获取 Push Token 失败 code=%{public}d', WatchPushService.status.errorCode);
      return '';
    }
  }

  /** 国家或地区变化触发 Token 更新时立即重绑所有来源，不主动 deleteToken。 */
  private static onTokenUpdate(token: string): void {
    const next: string = token.trim();
    if (next.length === 0) {
      return;
    }
    WatchPushService.token = next;
    WatchPushService.status.tokenAvailable = true;
    WatchPushService.status.errorCode = 0;
    WatchPushService.scheduleRerun();
  }

  /** 读取系统通知总开关；切换后回前台会刷新状态。 */
  private static async refreshPermission(): Promise<void> {
    let enabled: boolean = true;
    try {
      enabled = await notificationManager.isNotificationEnabled();
    } catch (_error) {
      enabled = true;
    }
    if (WatchPushService.status.notificationEnabled !== enabled) {
      WatchPushService.status.notificationEnabled = enabled;
      WatchPushService.publish();
    }
  }

  /** 首次进入页面时请求系统通知授权；拒绝后服务仍可重试但状态显示权限缺失。 */
  static async requestNotificationPermission(): Promise<void> {
    const context: common.UIAbilityContext | null = WatchPushService.context;
    if (context === null) {
      return;
    }
    try {
      await notificationManager.requestEnableNotification(context);
    } catch (_error) {
    }
    await WatchPushService.refreshPermission();
  }

  private static async register(entry: WatchProvisionEntry, token: string): Promise<PushHttpResult> {
    const request: PushRegisterRequest = new PushRegisterRequest();
    request.device_key = entry.deviceKey;
    request.device_token = token;
    return WatchPushService.request(`${entry.baseURL}/register`, http.RequestMethod.POST, request);
  }

  private static async unregister(entry: WatchProvisionEntry): Promise<PushHttpResult> {
    const request: PushUnregisterRequest = new PushUnregisterRequest();
    request.device_key = entry.deviceKey;
    const result: PushHttpResult =
      await WatchPushService.request(`${entry.baseURL}/register`, http.RequestMethod.DELETE, request);
    return result;
  }

  /** 单次 JSON 请求只返回状态码，不记录 URL、Key 或 Token。 */
  private static async request(url: string, method: http.RequestMethod, body: Object): Promise<PushHttpResult> {
    const result: PushHttpResult = new PushHttpResult();
    const client: http.HttpRequest = http.createHttp();
    const headers: Record<string, string> = {
      'Accept': 'application/json',
      'Content-Type': 'application/json'
    };
    const options: http.HttpRequestOptions = {
      method: method,
      header: headers,
      extraData: JSON.stringify(body),
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: REQUEST_TIMEOUT_MS,
      readTimeout: REQUEST_TIMEOUT_MS
    };
    try {
      const response: http.HttpResponse = await client.request(url, options);
      result.statusCode = response.responseCode;
      if (response.responseCode >= 200 && response.responseCode < 300) {
        let code: number = response.responseCode;
        if (typeof response.result === 'string' && response.result.length > 0) {
          try {
            const envelope: PushEnvelope = JSON.parse(response.result) as PushEnvelope;
            if (typeof envelope.code === 'number') {
              code = envelope.code;
            }
          } catch (_parseError) {
          }
        }
        result.ok = code === 200;
        if (!result.ok) {
          result.errorCode = code;
        }
      }
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      result.errorCode = err.code ? err.code : -1;
      hilog.warn(0x0000, TAG, '推送绑定请求失败 code=%{public}d', result.errorCode);
    } finally {
      try {
        client.destroy();
      } catch (_destroyError) {
      }
    }
    return result;
  }
}
