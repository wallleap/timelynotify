import { common, UIAbility } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { pushService } from '@kit.PushKit';
import { WatchApiConfig } from '../config/WatchApiConfig';
import {
  WatchProvisionEntry,
  WatchProvisioning,
  WATCH_DEFAULT_REGISTRATION_ATTEMPTING,
  WATCH_DEFAULT_REGISTRATION_FAILED,
  WATCH_DEFAULT_REGISTRATION_PENDING
} from './WatchSyncProtocol';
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
  /** 默认服务器已生成可复制的 device_key 时置为 true，界面不展示原始地址。 */
  defaultLinkAvailable: boolean = false;
  errorCode: number = 0;
}

class PushRegisterRequest extends Object {
  device_key: string = '';
  device_token: string = '';
  platform: string = WatchApiConfig.PLATFORM_WEARABLE;
}

class DefaultPushRegisterRequest extends Object {
  device_token: string = '';
  platform: string = WatchApiConfig.PLATFORM_WEARABLE;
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
  /** 仅在内存中解析注册响应，不写日志。 */
  responseText: string = '';
}

class DefaultRegistrationResult extends Object {
  ok: boolean = false;
  deviceKey: string = '';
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
  /** 下一次排队的校准是否来自用户主动点击刷新。 */
  private static retryDefaultRegistration: boolean = false;
  /** 服务自身保存注册状态时抑制重复排队，手机配置变化仍会正常触发校准。 */
  private static internalProvisioningWrite: boolean = false;

  /** Ability 创建阶段初始化 Token 监听与配置变化订阅。 */
  static initialize(ability: UIAbility, context: common.UIAbilityContext, listener: PushStatusListener): void {
    WatchPushService.ability = ability;
    WatchPushService.context = context;
    WatchPushService.listener = listener;
    WatchProvisioningService.setListener((): void => {
      if (!WatchPushService.internalProvisioningWrite) {
        WatchPushService.scheduleRerun();
      }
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
    WatchPushService.retryDefaultRegistration = false;
    WatchPushService.internalProvisioningWrite = false;
  }

  /** 返回可渲染状态；页面只读取，不直接修改。 */
  static getStatus(): WatchPushStatus {
    return WatchPushService.status;
  }

  /** 返回默认服务器注册后生成的推送链接；未注册时为空串，调用方不得记录该值。 */
  static getDefaultLink(): string {
    return WatchProvisioningService.defaultLink();
  }

  private static publish(): void {
    if (WatchPushService.listener !== null) {
      WatchPushService.listener();
    }
  }

  private static refreshStatusFromProvisioning(): void {
    const config: WatchProvisioning = WatchProvisioningService.getCurrent();
    const defaultIncluded: boolean = WatchPushService.defaultIncluded(config);
    const total: number = (config.disabled ? 0 : config.entries.length) + (defaultIncluded ? 1 : 0);
    WatchPushService.status.defaultLinkAvailable = config.defaultEntry !== null;
    WatchPushService.status.registeredCount = 0;
    WatchPushService.status.totalCount = total;
    if (total > 0) {
      WatchPushService.status.state = WatchPushState.STARTING;
    } else if (config.disabled && config.entries.length > 0) {
      WatchPushService.status.state = WatchPushState.DISABLED;
      WatchPushService.status.totalCount = config.entries.length;
    } else {
      WatchPushService.status.state = WatchPushState.UNCONFIGURED;
    }
    WatchPushService.publish();
  }

  /** 判断默认服务器注册是否需要继续处理；旧版已有配置的跳过状态不计入。 */
  private static defaultIncluded(config: WatchProvisioning): boolean {
    if (config.defaultEntry !== null) {
      return true;
    }
    const state: string = config.defaultRegistrationState;
    return state === WATCH_DEFAULT_REGISTRATION_PENDING ||
      state === WATCH_DEFAULT_REGISTRATION_ATTEMPTING ||
      state === WATCH_DEFAULT_REGISTRATION_FAILED;
  }

  /** 仅比较手机管理部分，避免服务自身保存默认注册状态时误判为外部替换。 */
  private static phoneConfigChanged(original: WatchProvisioning,
    current: WatchProvisioning): boolean {
    return original.entries !== current.entries || original.disabled !== current.disabled;
  }

  /** 应用回到前台时获取 Token、检查通知权限，并幂等重绑所有配置来源。 */
  static start(retryDefaultRegistration: boolean = false): Promise<void> {
    if (retryDefaultRegistration) {
      WatchPushService.retryDefaultRegistration = true;
    }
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
        const retryDefaultRegistration: boolean = WatchPushService.retryDefaultRegistration;
        WatchPushService.retryDefaultRegistration = false;
        await WatchPushService.reconcile(retryDefaultRegistration);
      }
    } finally {
      WatchPushService.draining = null;
    }
  }

  private static async reconcile(forceDefaultRetry: boolean): Promise<void> {
    const original: WatchProvisioning = WatchProvisioningService.getCurrent();
    const hasDefaultEntry: boolean = original.defaultEntry !== null;
    const defaultIncluded: boolean = WatchPushService.defaultIncluded(original);
    const requestDefault: boolean = !hasDefaultEntry &&
      (original.defaultRegistrationState === WATCH_DEFAULT_REGISTRATION_PENDING ||
        (forceDefaultRetry &&
          (original.defaultRegistrationState === WATCH_DEFAULT_REGISTRATION_FAILED ||
            original.defaultRegistrationState === WATCH_DEFAULT_REGISTRATION_ATTEMPTING)));
    const activePhoneCount: number = original.disabled ? 0 : original.entries.length;
    const expectedTotal: number = activePhoneCount + (defaultIncluded ? 1 : 0);
    const needToken: boolean = activePhoneCount > 0 || requestDefault || hasDefaultEntry;
    const hasDisabledWork: boolean = original.disabled && original.entries.length > 0;
    WatchPushService.status.defaultLinkAvailable = hasDefaultEntry;
    WatchPushService.status.errorCode = 0;
    WatchPushService.status.totalCount = expectedTotal;
    if (!needToken && !hasDisabledWork) {
      WatchPushService.status.registeredCount = 0;
      if (defaultIncluded) {
        WatchPushService.status.state = WatchPushState.NETWORK_ERROR;
        WatchPushService.status.totalCount = 1;
      } else if (original.disabled) {
        WatchPushService.status.state = WatchPushState.DISABLED;
      } else {
        WatchPushService.status.state = WatchPushState.UNCONFIGURED;
      }
      WatchPushService.publish();
      return;
    }
    let token: string = '';
    if (needToken) {
      WatchPushService.status.state = WatchPushState.STARTING;
      WatchPushService.publish();
      await WatchPushService.refreshPermission();
      token = await WatchPushService.ensureToken();
      if (token.length === 0) {
        WatchPushService.status.state = WatchPushState.TOKEN_UNAVAILABLE;
        WatchPushService.status.tokenAvailable = false;
        WatchPushService.status.registeredCount = 0;
        WatchPushService.status.totalCount = expectedTotal;
        WatchPushService.publish();
        return;
      }
      WatchPushService.status.tokenAvailable = true;
      WatchPushService.status.errorCode = 0;
      WatchPushService.status.state = WatchPushState.REGISTERING;
      WatchPushService.publish();
    }

    let defaultRegistered: number = 0;
    let phoneRegistered: number = 0;
    let lastError: number = 0;
    let autoRegisteredThisRound: boolean = false;
    if (requestDefault) {
      let begun: boolean = false;
      WatchPushService.internalProvisioningWrite = true;
      try {
        begun = WatchProvisioningService.beginDefaultRegistration(forceDefaultRetry);
      } finally {
        WatchPushService.internalProvisioningWrite = false;
      }
      if (begun) {
        const registration: DefaultRegistrationResult = await WatchPushService.registerDefault(token);
        if (registration.ok) {
          let saved: boolean = false;
          WatchPushService.internalProvisioningWrite = true;
          try {
            saved = WatchProvisioningService.completeDefaultRegistration(
              WatchApiConfig.DEFAULT_BASE_URL, registration.deviceKey,
              WatchApiConfig.DEFAULT_SOURCE_NAME);
          } finally {
            WatchPushService.internalProvisioningWrite = false;
          }
          if (saved) {
            defaultRegistered = 1;
            autoRegisteredThisRound = true;
          } else {
            lastError = -1;
            WatchPushService.markDefaultRegistrationFailed();
          }
        } else {
          lastError = registration.errorCode;
          WatchPushService.markDefaultRegistrationFailed();
        }
      } else {
        lastError = -1;
      }
    }

    let config: WatchProvisioning = WatchProvisioningService.getCurrent();
    if (WatchPushService.phoneConfigChanged(original, config)) {
      WatchPushService.pending = true;
      return;
    }
    if (config.defaultEntry !== null && !autoRegisteredThisRound) {
      const result: PushHttpResult = await WatchPushService.register(config.defaultEntry, token);
      if (result.ok) {
        defaultRegistered = 1;
      } else {
        lastError = result.errorCode > 0 ? result.errorCode : result.statusCode;
      }
    }

    config = WatchProvisioningService.getCurrent();
    if (WatchPushService.phoneConfigChanged(original, config)) {
      WatchPushService.pending = true;
      return;
    }
    let clearedPhoneEntries: boolean = false;
    if (!config.disabled) {
      for (let index: number = 0; index < config.entries.length; index++) {
        const result: PushHttpResult =
          await WatchPushService.register(config.entries[index], token);
        if (result.ok) {
          phoneRegistered++;
        } else {
          lastError = result.errorCode > 0 ? result.errorCode : result.statusCode;
        }
      }
    } else {
      let allRemoved: boolean = true;
      for (let index: number = 0; index < config.entries.length; index++) {
        const result: PushHttpResult = await WatchPushService.unregister(config.entries[index]);
        if (!result.ok) {
          allRemoved = false;
          lastError = result.errorCode > 0 ? result.errorCode : result.statusCode;
        }
      }
      config = WatchProvisioningService.getCurrent();
      if (WatchPushService.phoneConfigChanged(original, config)) {
        WatchPushService.pending = true;
        return;
      }
      // 解绑完成后只要仍处于禁用标记就复位，来源为空时也不能残留旧状态。
      if (allRemoved && config.disabled) {
        WatchPushService.internalProvisioningWrite = true;
        try {
          clearedPhoneEntries = WatchProvisioningService.clearPhoneEntries();
        } finally {
          WatchPushService.internalProvisioningWrite = false;
        }
        if (!clearedPhoneEntries) {
          lastError = -1;
        }
      }
    }

    const finalConfig: WatchProvisioning = WatchProvisioningService.getCurrent();
    if (!clearedPhoneEntries && WatchPushService.phoneConfigChanged(original, finalConfig)) {
      WatchPushService.pending = true;
      return;
    }
    const finalDefaultIncluded: boolean = WatchPushService.defaultIncluded(finalConfig);
    const finalPhoneCount: number = finalConfig.disabled ? 0 : finalConfig.entries.length;
    const finalTotal: number = finalPhoneCount + (finalDefaultIncluded ? 1 : 0);
    WatchPushService.status.defaultLinkAvailable = finalConfig.defaultEntry !== null;
    if (finalConfig.disabled && finalConfig.entries.length > 0 && !finalDefaultIncluded) {
      WatchPushService.status.state = WatchPushState.DISABLED;
      WatchPushService.status.registeredCount = 0;
      WatchPushService.status.totalCount = finalConfig.entries.length;
      WatchPushService.status.errorCode = lastError;
      WatchPushService.publish();
      return;
    }
    if (finalTotal === 0) {
      WatchPushService.status.state = WatchPushState.UNCONFIGURED;
      WatchPushService.status.registeredCount = 0;
      WatchPushService.status.totalCount = 0;
      WatchPushService.status.errorCode = 0;
      WatchPushService.publish();
      return;
    }
    let registered: number = defaultRegistered + phoneRegistered;
    if (registered > finalTotal) {
      registered = finalTotal;
    }
    WatchPushService.status.totalCount = finalTotal;
    WatchPushService.status.registeredCount = registered;
    if (registered === finalTotal) {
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

  /** 保存自动注册失败状态时避免配置监听器把当前校准重复排队。 */
  private static markDefaultRegistrationFailed(): void {
    WatchPushService.internalProvisioningWrite = true;
    try {
      WatchProvisioningService.markDefaultRegistrationFailed();
    } finally {
      WatchPushService.internalProvisioningWrite = false;
    }
  }

  /** 首次安装时向默认服务器注册手表自己的 Token，由服务端生成并返回 device_key。 */
  private static async registerDefault(token: string): Promise<DefaultRegistrationResult> {
    const result: DefaultRegistrationResult = new DefaultRegistrationResult();
    const request: DefaultPushRegisterRequest = new DefaultPushRegisterRequest();
    request.device_token = token;
    const response: PushHttpResult = await WatchPushService.request(
      `${WatchApiConfig.DEFAULT_BASE_URL}${WatchApiConfig.REGISTER_PATH}`,
      http.RequestMethod.POST, request);
    if (!response.ok) {
      result.errorCode = response.errorCode > 0 ? response.errorCode : response.statusCode;
      return result;
    }
    const deviceKey: string = WatchPushService.extractDeviceKey(response.responseText);
    if (deviceKey.length === 0) {
      result.errorCode = -1;
      return result;
    }
    result.ok = true;
    result.deviceKey = deviceKey;
    return result;
  }

  /** 从注册响应中提取并校验 device_key，兼容新字段和旧版 key 字段。 */
  private static extractDeviceKey(responseText: string): string {
    try {
      const raw: Record<string, Object> = JSON.parse(responseText) as Record<string, Object>;
      const dataValue: Object | undefined = raw['data'];
      if (dataValue === undefined || dataValue === null || typeof dataValue !== 'object') {
        return '';
      }
      const data: Record<string, Object> = dataValue as Record<string, Object>;
      const current: Object | undefined = data['device_key'];
      const legacy: Object | undefined = data['key'];
      let value: string = '';
      if (typeof current === 'string') {
        value = (current as string).trim();
      } else if (typeof legacy === 'string') {
        value = (legacy as string).trim();
      }
      return /^[A-Za-z0-9._~-]{1,160}$/.test(value) ? value : '';
    } catch (_error) {
      return '';
    }
  }

  private static async register(entry: WatchProvisionEntry, token: string): Promise<PushHttpResult> {
    const request: PushRegisterRequest = new PushRegisterRequest();
    request.device_key = entry.deviceKey;
    request.device_token = token;
    return WatchPushService.request(`${entry.baseURL}${WatchApiConfig.REGISTER_PATH}`,
      http.RequestMethod.POST, request);
  }

  private static async unregister(entry: WatchProvisionEntry): Promise<PushHttpResult> {
    const request: PushUnregisterRequest = new PushUnregisterRequest();
    request.device_key = entry.deviceKey;
    const result: PushHttpResult =
      await WatchPushService.request(`${entry.baseURL}${WatchApiConfig.REGISTER_PATH}`,
        http.RequestMethod.DELETE, request);
    return result;
  }

  /** 单次 JSON 请求返回状态码和内存响应文本，不记录 URL、Key 或 Token。 */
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
          result.responseText = response.result;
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
