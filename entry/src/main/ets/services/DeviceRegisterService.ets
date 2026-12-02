import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ApiConfig } from '../config/ApiConfig';
import { ServerManager } from './ServerManager';
import { ServerEntry } from '../model/ServerEntry';
import { HttpResponse, HttpUtil } from '../utils/HttpUtil';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { AppContextStore } from '../common/AppContextStore';
import { DOMAIN } from '../common/Constant';

const TAG: string = 'DeviceRegister';
// Token 缓存只表示获取结果；每个目标的成功回执独立保存，失败不能被缓存命中掩盖。
const KEY_DEVICE_TOKEN_BINDINGS: string = 'device_token_bindings';

/** 成功回执绑定完整目标；地址或 Key 变化后必须重新确认。 */
class DeviceTokenBinding extends Object {
  serverId: string = '';
  baseURL: string = '';
  deviceKey: string = '';
  token: string = '';
}

/** 读取当前语言的字符串资源（注册错误文案）；Context 未就绪时回退空串 */
function tr(res: Resource, arg1?: string | number, arg2?: string | number): string {
  const ctx: common.Context | null = AppContextStore.getInstance().getContext();
  if (ctx === null) {
    return '';
  }
  if (arg1 === undefined) {
    return ctx.resourceManager.getStringSync(res.id);
  }
  if (arg2 === undefined) {
    return ctx.resourceManager.getStringSync(res.id, arg1);
  }
  return ctx.resourceManager.getStringSync(res.id, arg1, arg2);
}

// 服务端统一返回格式：{code, message, data, timestamp}
export class RegisterPayload extends Object {
  device_token: string = '';
  platform: string = '';
  key: string = '';
  device_key: string = '';
}

export class RegisterEnvelope extends Object {
  code: number = 0;
  message: string = '';
  data: RegisterPayload | null = null;
  timestamp: number = 0;
}

// 注册请求体（首次：仅 device_token + platform；还原：带 device_key）
export class RegisterRequest extends Object {
  device_token: string = '';
  platform: string = '';
  device_key?: string;
}

// 华为 Push Token 获取回调类型
export type DeviceTokenProvider = () => Promise<string>;

export class DeviceRegisterService {
  private static instance: DeviceRegisterService | null = null;
  private tokenProvider: DeviceTokenProvider = async (): Promise<string> => {
    hilog.warn(DOMAIN, TAG, '未注入真实的 Push Token Provider，使用占位 token，请接入华为 Push Kit 后替换');
    return 'placeholder-device-token-pending-pushkit';
  };
  // 当前正在进行的注册任务（null = 无任务在跑）。并发调用 ensureRegistered 共享同一 promise，
  // 避免重复触发 PushKit getToken 与注册接口；UI 可通过 whenRegistrationSettled() 等待完成。
  private pendingPromise: Promise<string | null> | null = null;
  // 同一服务器/地址/旧 Key 的启动注册与后台重试共享任务，避免生成多个新 Key。
  private registrationTasks: Map<string, Promise<string | null>> = new Map<string, Promise<string | null>>();
  private registrationErrors: Map<string, string> = new Map<string, string>();
  // Push Kit 没有 HTTP 超时参数，单独限制获取 Token 的等待并合并并发调用。
  private tokenPromise: Promise<string> | null = null;
  private tokenError: string = '';
  // 启动检查的并发调用共用完整重绑轮次，不只合并 getToken。
  private tokenRefreshPromise: Promise<boolean> | null = null;

  static getInstance(): DeviceRegisterService {
    if (!DeviceRegisterService.instance) {
      DeviceRegisterService.instance = new DeviceRegisterService();
    }
    return DeviceRegisterService.instance;
  }

  setDeviceTokenProvider(provider: DeviceTokenProvider): void {
    this.tokenProvider = provider;
  }

  // 检查当前 server 的 per-server deviceKey（权威数据源），有则直接返回；无则触发注册。
  // 不再读全局 KEY_DEVICE_KEY 缓存——换机备份恢复后全局缓存会残留旧 server 的 key，
  // 导致新加的 server 跳过注册（device_key 与 server 对不上，推送和消息拉取都失效）。
  // 并发调用会共享同一个 pendingPromise，避免重复触发 PushKit getToken 和注册接口
  async ensureRegistered(context: common.Context | null = null): Promise<string | null> {
    const ctx: common.Context | null = this.resolveContext(context);
    if (!ctx) {
      return null;
    }
    // 优先检查当前 server 的 per-server deviceKey，而非全局缓存
    await ServerManager.getInstance().ensureLoaded();
    const cur: ServerEntry | null = ServerManager.getInstance().getCurrentServer();
    if (cur && cur.deviceKey && cur.deviceKey.length > 0) {
      hilog.info(DOMAIN, TAG, '已注册，per-server device_key 命中缓存：%{public}s', cur.deviceKey);
      return cur.deviceKey;
    }
    if (this.pendingPromise) {
      hilog.info(DOMAIN, TAG, '注册任务进行中，复用 pending promise');
      return this.pendingPromise;
    }
    if (!cur) return null;
    this.pendingPromise = this.syncKeyForServer(ctx, cur.id, cur.baseURL, cur.deviceKey);
    try {
      return await this.pendingPromise;
    } finally {
      this.pendingPromise = null;
    }
  }

  // 已注册（当前 server 有 per-server deviceKey）则直接返回；否则注册。context 可传 null

  // 用于 UI（如 MineView）在首次显示前等待 PushKit token 写盘完成。
  async whenRegistrationSettled(): Promise<void> {
    if (!this.pendingPromise) {
      return;
    }
    try {
      await this.pendingPromise;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, 'whenRegistrationSettled 等待异常：%{public}s', msg);
    }
  }

  // 等待当前注册任务完成（如有）。无任务在跑时立即返回；不会主动触发注册。

  // 读取已持久化的 device_key（仅读缓存，不触发注册；未注册时返回空串）
  async getDeviceKey(context: common.Context | null = null): Promise<string> {
    const ctx: common.Context | null = this.resolveContext(context);
    if (!ctx) {
      return '';
    }
    return PreferencesUtil.getString(ctx, PreferencesUtil.KEY_DEVICE_KEY, '');
  }

  // 读取已持久化的 device_token（Push 推送 token；未取到时返回空串）
  async getDeviceToken(context: common.Context | null = null): Promise<string> {
    const ctx: common.Context | null = this.resolveContext(context);
    if (!ctx) {
      return '';
    }
    return PreferencesUtil.getString(ctx, PreferencesUtil.KEY_DEVICE_TOKEN, '');
  }

  // 强制重新注册。deviceKey 为空 = 重置（生成新 key）；有值 = 还原（关联已有 device_key）。context 可传 null
  async register(context: common.Context | null, deviceKey?: string): Promise<string | null> {
    const ctx: common.Context | null = this.resolveContext(context);
    if (!ctx) {
      return null;
    }
    return this.doRegister(ctx, deviceKey);
  }

  // 返回 true 表示 Token 变化；Token 相同仍会补试没有成功回执的服务器。
  async refreshTokenIfNeeded(context: common.Context | null = null): Promise<boolean> {
    if (this.tokenRefreshPromise) return this.tokenRefreshPromise;
    this.tokenRefreshPromise = this.refreshTokenBindings(context);
    try {
      return await this.tokenRefreshPromise;
    } finally {
      this.tokenRefreshPromise = null;
    }
  }

  /** 仅服务器明确成功且目标仍一致时记录回执，下次启动补试其余目标。 */
  private async refreshTokenBindings(context: common.Context | null): Promise<boolean> {
    const ctx: common.Context | null = this.resolveContext(context);
    if (!ctx) {
      return false;
    }
    let freshToken: string = '';
    try {
      freshToken = await this.fetchDeviceToken();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'refreshTokenIfNeeded：获取最新 token 异常：%{public}s', String(err));
      return false;
    }
    if (!freshToken || freshToken.length === 0) {
      hilog.warn(DOMAIN, TAG, 'refreshTokenIfNeeded：最新 token 为空，跳过检测');
      return false;
    }
    const cached: string = await PreferencesUtil.getString(ctx, PreferencesUtil.KEY_DEVICE_TOKEN, '');
    const changed: boolean = freshToken !== cached;
    // 普通注册仍读取该缓存；写入失败时不发起重绑，防止其它注册继续使用旧 Token。
    if (changed && !await PreferencesUtil.putString(ctx, PreferencesUtil.KEY_DEVICE_TOKEN, freshToken)) {
      hilog.warn(DOMAIN, TAG, 'refreshTokenIfNeeded：Token 缓存保存失败，保留重绑待办');
      return false;
    }

    // 对所有已保存 deviceKey 的 server 逐个还原（新 token + 旧 device_key）
    try {
      await ServerManager.getInstance().ensureLoaded();
      // 复制字符串快照，不能持有可能被设置页原地修改的 ServerEntry。
      const servers: DeviceTokenBinding[] = ServerManager.getInstance().getList().map((s: ServerEntry) => {
        const target: DeviceTokenBinding = new DeviceTokenBinding();
        target.serverId = s.id;
        target.baseURL = s.baseURL;
        target.deviceKey = s.deviceKey;
        target.token = freshToken;
        return target;
      });
      let bindings: DeviceTokenBinding[] = await this.loadTokenBindings(ctx);
      for (let i = 0; i < servers.length; i++) {
        const s: DeviceTokenBinding = servers[i];
        if (!s.deviceKey || s.deviceKey.length === 0) {
          continue;
        }
        if (!this.isCurrentTokenTarget(s) || bindings.some((binding: DeviceTokenBinding) =>
          this.sameTokenTarget(binding, s) && binding.token === freshToken)) continue;
        try {
          // 固定本轮 Token，不因请求期间缓存变化而错误确认另一个 Token。
          const k: string | null = await this.doRegisterWithBaseURL(s.baseURL, s.deviceKey, '', freshToken);
          if (k === s.deviceKey && this.isCurrentTokenTarget(s)) {
            bindings = bindings.filter((binding: DeviceTokenBinding) =>
              this.isCurrentTokenTarget(binding) && !this.sameTokenTarget(binding, s));
            bindings.push(s);
            // 每成功一个就保存，后续服务器失败或进程退出不丢已完成进度。
            if (!await PreferencesUtil.putString(ctx, KEY_DEVICE_TOKEN_BINDINGS, JSON.stringify(bindings))) {
              hilog.warn(DOMAIN, TAG, 'refreshTokenIfNeeded：重绑回执保存失败，下次可能重复确认');
            }
          }
          hilog.info(
            DOMAIN, TAG,
            'refreshTokenIfNeeded：重绑 server=%{public}s 结果=%{public}s',
            s.baseURL, k === s.deviceKey && this.isCurrentTokenTarget(s) ? '成功' : '失败或目标已变化'
          );
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'refreshTokenIfNeeded：重绑 server=%{public}s 异常：%{public}s', s.baseURL,
            String(err));
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'refreshTokenIfNeeded：重绑流程异常：%{public}s', String(err));
    }
    return changed;
  }

  /** 损坏或旧版缺省回执按未确认处理，不能由 Token 缓存推断成功。 */
  private async loadTokenBindings(context: common.Context): Promise<DeviceTokenBinding[]> {
    try {
      const raw: Object[] = JSON.parse(await PreferencesUtil.getString(context, KEY_DEVICE_TOKEN_BINDINGS, '[]')) as Object[];
      if (!(raw instanceof Array)) return [];
      const bindings: DeviceTokenBinding[] = [];
      for (let i: number = 0; i < raw.length; i++) {
        const value: Object = raw[i];
        if (!value || typeof value !== 'object' || value instanceof Array) continue;
        const record: Record<string, Object> = value as Record<string, Object>;
        if (typeof record['serverId'] !== 'string' || typeof record['baseURL'] !== 'string' ||
          typeof record['deviceKey'] !== 'string' || typeof record['token'] !== 'string') continue;
        const binding: DeviceTokenBinding = new DeviceTokenBinding();
        binding.serverId = record['serverId'] as string;
        binding.baseURL = record['baseURL'] as string;
        binding.deviceKey = record['deviceKey'] as string;
        binding.token = record['token'] as string;
        bindings.push(binding);
      }
      return bindings;
    } catch (_err) {
      return [];
    }
  }

  /** 成功回执不能跨服务地址、设备 Key 或服务器条目复用。 */
  private sameTokenTarget(left: DeviceTokenBinding, right: DeviceTokenBinding): boolean {
    return left.serverId === right.serverId && left.baseURL === right.baseURL && left.deviceKey === right.deviceKey;
  }

  /** 请求前后均检查当前目标，防止迟到响应确认已被修改／删除的服务。 */
  private isCurrentTokenTarget(binding: DeviceTokenBinding): boolean {
    return ServerManager.getInstance().getList().some((server: ServerEntry) =>
      server.id === binding.serverId && server.baseURL === binding.baseURL && server.deviceKey === binding.deviceKey);
  }

  /** 失败原因按目标快照隔离，旧服务器或旧 Key 的结果不能覆盖当前诊断。 */
  getRegistrationError(serverId: string, baseURL: string, savedDeviceKey: string): string {
    const target: ServerEntry | undefined = ServerManager.getInstance().getList()
      .find((server: ServerEntry) => server.id === serverId);
    // 查询入口供普通同步使用；旧地址或已删除目标不能交付历史诊断。
    if (!target || target.baseURL !== baseURL) return tr($r('app.string.devreg_register_incomplete'));
    const taskKey: string = this.registrationTaskKey(serverId, baseURL, savedDeviceKey, target.deviceKey, false);
    return this.registrationErrors.get(taskKey) ??
      tr($r('app.string.devreg_register_incomplete'));
  }

  /** 任务去重与错误读写共用完整目标身份，普通同步与强制重绑不能混用。 */
  private registrationTaskKey(serverId: string, baseURL: string, savedDeviceKey: string,
    expectedCurrentKey: string, rebindExisting: boolean): string {
    return JSON.stringify([serverId, baseURL, savedDeviceKey, expectedCurrentKey, rebindExisting]);
  }

  /** 同一目标只允许一次注册；下次重试在前一次任务结束后重新发起。 */
  async syncKeyForServer(context: common.Context | null, serverId: string, baseURL: string,
    savedDeviceKey: string, rebindExisting: boolean = false): Promise<string | null> {
    // 输入 Key 是本次希望验证/还原的目标，不一定等于当前 Key（手动重置/还原入口）。
    const target: ServerEntry | undefined = ServerManager.getInstance().getList()
      .find((server: ServerEntry) => server.id === serverId);
    const expectedCurrentKey: string = target?.deviceKey ?? '';
    const taskKey: string = this.registrationTaskKey(serverId, baseURL, savedDeviceKey, expectedCurrentKey, rebindExisting);
    const existing: Promise<string | null> | undefined = this.registrationTasks.get(taskKey);
    if (existing) return existing;
    this.registrationErrors.delete(taskKey);
    const task: Promise<string | null> = this.syncServerRegistration(
      context, serverId, baseURL, savedDeviceKey, expectedCurrentKey, taskKey, rebindExisting);
    this.registrationTasks.set(taskKey, task);
    try {
      return await task;
    } finally {
      this.registrationTasks.delete(taskKey);
    }
  }

  /** 验证/还原失败保留旧 Key；地址或 Key 已被用户更改时不提交过时结果。 */
  private async syncServerRegistration(context: common.Context | null, serverId: string, baseURL: string,
    savedDeviceKey: string, expectedCurrentKey: string, taskKey: string,
    rebindExisting: boolean): Promise<string | null> {
    const ctx: common.Context | null = this.resolveContext(context);
    let finalKey: string | null = null;

    if (savedDeviceKey && savedDeviceKey.length > 0) {
      // 1) 先验证保存的 key 是否有效
      const valid: boolean | null = await this.verifyKey(baseURL, savedDeviceKey, taskKey);
      // 无法连接不等于 Key 不存在，不再紧接着发一轮还原请求拉长等待。
      if (valid === null) return null;
      if (valid) {
        if (rebindExisting) {
          // 手动还原必须提交当前设备的 Push Token；GET 校验只证明 Key 存在。
          finalKey = await this.doRegisterWithBaseURL(baseURL, savedDeviceKey, taskKey);
        } else {
          finalKey = savedDeviceKey;
          hilog.info(DOMAIN, TAG, 'syncKeyForServer：保存的 key 有效，直接使用，无需调接口');
        }
      } else {
        // 2) 无效 → 还原（三参数：device_token + platform + device_key）
        hilog.info(DOMAIN, TAG, 'syncKeyForServer：保存的 key 无效，尝试还原');
        finalKey = await this.doRegisterWithBaseURL(baseURL, savedDeviceKey, taskKey);
        if (!finalKey) {
          hilog.warn(DOMAIN, TAG, 'syncKeyForServer：还原失败，保留原 key 不再重置');
        }
      }
    } else {
      // 3) 没有保存的 key → 重置（不传 device_key，让服务端生成新的）
      hilog.info(DOMAIN, TAG, 'syncKeyForServer：该 server 无保存 key，重置生成新的');
      finalKey = await this.doRegisterWithBaseURL(baseURL, undefined, taskKey);
    }

    // 无论哪个分支拿到 key，都回写到 ServerManager 持久化
    if (finalKey && finalKey.length > 0) {
      const target: ServerEntry | undefined = ServerManager.getInstance().getList()
        .find((server: ServerEntry) => server.id === serverId);
      if (!target || target.baseURL !== baseURL || target.deviceKey !== expectedCurrentKey) {
        return null;
      }
      this.registrationErrors.delete(taskKey);
      try {
        const committed: boolean = await ServerManager.getInstance().updateServerDeviceKey(ctx, serverId, finalKey);
        // 本地身份保存失败时不能把新 Key 交给同步层迁移通知。
        const saved: ServerEntry | undefined = ServerManager.getInstance().getList()
          .find((server: ServerEntry) => server.id === serverId);
        if (!committed || !saved || saved.baseURL !== baseURL || saved.deviceKey !== finalKey) {
          this.registrationErrors.set(taskKey, tr($r('app.string.devreg_save_info_failed')));
          return null;
        }
      } catch (err) {
        this.registrationErrors.set(taskKey, tr($r('app.string.devreg_save_info_failed')));
        hilog.warn(DOMAIN, TAG, 'syncKeyForServer：回写 per-server deviceKey 失败：%{public}s', String(err));
        return null;
      }
      // 同步写全局缓存（向后兼容 getCurrentDeviceKey 的全局兜底）
      if (ctx) {
        await PreferencesUtil.putString(ctx, PreferencesUtil.KEY_DEVICE_KEY, finalKey);
      }
    }
    return finalKey;
  }

  /** Token 获取总等待 10 秒；迟到的原生返回值不会写回缓存或发起注册。 */
  private async fetchDeviceToken(): Promise<string> {
    if (this.tokenPromise) return this.tokenPromise;
    this.tokenPromise = this.fetchDeviceTokenWithDeadline();
    try {
      return await this.tokenPromise;
    } finally {
      this.tokenPromise = null;
    }
  }

  private async fetchDeviceTokenWithDeadline(): Promise<string> {
    let timer: number = -1;
    this.tokenError = '';
    try {
      const deadline: Promise<string> = new Promise<string>((resolve) => {
        timer = setTimeout(() => {
          this.tokenError = tr($r('app.string.devreg_push_token_timeout'));
          resolve('');
        }, 10000);
      });
      const token: string = await Promise.race([this.tokenProvider(), deadline]);
      if (!token && !this.tokenError) this.tokenError = tr($r('app.string.devreg_push_token_failed'));
      return token;
    } catch (_err) {
      this.tokenError = tr($r('app.string.devreg_push_token_failed'));
      return '';
    } finally {
      if (timer >= 0) clearTimeout(timer);
    }
  }

  async clearRegistration(context: common.Context | null = null): Promise<void> {
    const ctx: common.Context | null = this.resolveContext(context);
    if (!ctx) {
      return;
    }
    await PreferencesUtil.delete(ctx, PreferencesUtil.KEY_DEVICE_KEY);
    await PreferencesUtil.delete(ctx, PreferencesUtil.KEY_DEVICE_TOKEN);
    await PreferencesUtil.delete(ctx, KEY_DEVICE_TOKEN_BINDINGS);
    hilog.info(DOMAIN, TAG, '本地注册信息已清除');
  }

  // 启动时检测 Push token 是否变更：
  // 每次启动都调用 tokenProvider 获取最新 token，与缓存比对。
  // 逐个确认当前 Token 与已有 device_key 的成功回执；失败目标在下次启动重试。

  // 解析 context：优先入参，否则回退全局 AppContextStore（与 ServerManager 一致）
  private resolveContext(ctx: common.Context | null): common.Context | null {
    if (ctx) {
      return ctx;
    }
    return AppContextStore.getInstance().getContext();
  }

  // 同步指定 server 的 device_key：
  // 1) 有 per-server 保存的 deviceKey → 先验证，有效则用；无效则还原（三参数）
  // 2) 没有保存的 deviceKey → 重新注册（不传 device_key）

  private async doRegister(ctx: common.Context, deviceKey?: string): Promise<string | null> {
    try {
      // device_token：优先用缓存，否则从 provider 获取并落盘
      let deviceToken: string = await PreferencesUtil.getString(ctx, PreferencesUtil.KEY_DEVICE_TOKEN, '');
      if (!deviceToken || deviceToken.length === 0) {
        deviceToken = await this.fetchDeviceToken();
        if (deviceToken && deviceToken.length > 0) {
          await PreferencesUtil.putString(ctx, PreferencesUtil.KEY_DEVICE_TOKEN, deviceToken);
        }
      }
      if (!deviceToken || deviceToken.length === 0) {
        hilog.error(DOMAIN, TAG, 'device_token 为空，中止注册');
        return null;
      }

      const req = new RegisterRequest();
      req.device_token = deviceToken;
      req.platform = ApiConfig.PLATFORM_HARMONY;
      if (deviceKey && deviceKey.length > 0) {
        req.device_key = deviceKey;
      }

      // 保证 ServerManager 初始化完成再拼 URL，避免读到兜底生产 URL
      const mgr: ServerManager = ServerManager.getInstance();
      await mgr.ensureLoaded();
      const target: ServerEntry | null = mgr.getCurrentServer();
      if (!target) return null;
      // 固定请求目标；等待响应期间切换当前服务不能把 Key 写到另一台服务上。
      const serverId: string = target.id;
      const baseURL: string = target.baseURL;
      const previousKey: string = target.deviceKey;
      const fullURL: string = mgr.resolveURL(ApiConfig.REGISTER_PATH);
      hilog.info(DOMAIN, TAG, '开始注册：POST %{public}s', fullURL);
      const resp: HttpResponse<RegisterEnvelope> = await HttpUtil.post<RegisterEnvelope, RegisterRequest>(
        fullURL,
        req,
      );

      // 第一层：网络/HTTP 层是否成功
      if (!(resp.code >= 200 && resp.code < 300)) {
        hilog.error(DOMAIN, TAG, '注册失败（HTTP 层）：httpCode=%{public}d msg=%{public}s', resp.code, resp.message);
        return null;
      }
      if (!resp.result) {
        hilog.error(DOMAIN, TAG, '注册失败（HTTP 200 但响应体为空）');
        return null;
      }

      const envelope: RegisterEnvelope = resp.result;

      // 第二层：业务层 code 是否成功
      if (envelope.code !== 200) {
        hilog.error(
          DOMAIN,
          TAG,
          '注册失败（业务层）：bizCode=%{public}d bizMsg=%{public}s',
          envelope.code,
          envelope.message,
        );
        return null;
      }
      if (!envelope.data) {
        hilog.warn(DOMAIN, TAG, '注册响应业务成功但 data 为空');
        return null;
      }

      const payload: RegisterPayload = envelope.data;
      // 服务端同时返回 device_key 与 key（同名同义），优先取 device_key，兼容取 key
      const newDeviceKey: string = payload.device_key && payload.device_key.length > 0
        ? payload.device_key
        : payload.key;

      if (deviceKey && deviceKey.length > 0) {
        hilog.info(DOMAIN, TAG, '还原 key 已提交，服务端返回 device_key=%{public}s', newDeviceKey);
      } else {
        hilog.info(DOMAIN, TAG, '重置完成，新 device_key=%{public}s', newDeviceKey);
      }

      if (newDeviceKey && newDeviceKey.length > 0) {
        const current: ServerEntry | undefined = mgr.getList().find((server: ServerEntry) => server.id === serverId);
        if (!current || current.baseURL !== baseURL || current.deviceKey !== previousKey) return null;
        // per-server 是权威来源，保存失败不能更新全局兼容缓存或返回新 Key。
        if (!await mgr.updateServerDeviceKey(ctx, serverId, newDeviceKey)) return null;
        const saved: ServerEntry | undefined = mgr.getList().find((server: ServerEntry) => server.id === serverId);
        if (!saved || saved.baseURL !== baseURL || saved.deviceKey !== newDeviceKey) return null;
        await PreferencesUtil.putString(ctx, PreferencesUtil.KEY_DEVICE_KEY, newDeviceKey);
        return newDeviceKey;
      } else {
        hilog.warn(DOMAIN, TAG, '注册响应业务成功但 data 中 device_key/key 均为空');
        return null;
      }
    } catch (err) {
      if (err instanceof Error) {
        hilog.error(DOMAIN, TAG, '注册异常：%{public}s', err.message);
      } else {
        hilog.error(DOMAIN, TAG, '注册异常：%{public}s', String(err));
      }
      return null;
    }
  }

  // 验证指定 device_key 在给定 baseURL 的服务器上是否有效
  private async verifyKey(baseURL: string, deviceKey: string, taskKey: string): Promise<boolean | null> {
    if (!deviceKey || deviceKey.length === 0) {
      return false;
    }
    const verifyURL: string = `${baseURL}/register/${deviceKey}`;
    try {
      const resp: HttpResponse<RegisterEnvelope> = await HttpUtil.get<RegisterEnvelope>(verifyURL);
      // HTTP 200 且业务 code 200 → key 存在
      if (resp.code === 200 && resp.result && resp.result.code === 200) {
        hilog.info(DOMAIN, TAG, 'device_key 验证通过：%{public}s', deviceKey);
        return true;
      }
      // SERVER_API 约定非空 Key 不存在返回 400，同时兼容旧服务的 404。
      if (resp.code === 400 || resp.code === 404 ||
        (resp.code === 200 && resp.result && (resp.result.code === 400 || resp.result.code === 404))) return false;
      this.registrationErrors.set(taskKey, resp.code === 0 ? resp.message :
        tr($r('app.string.devreg_verify_http_failed'), resp.code));
      hilog.warn(
        DOMAIN, TAG,
        'device_key 验证失败：httpCode=%{public}d bizCode=%{public}d',
        resp.code, resp.result ? resp.result.code : -1
      );
      return null;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'device_key 验证异常：%{public}s', String(err));
      this.registrationErrors.set(taskKey, tr($r('app.string.devreg_verify_failed')));
      return null;
    }
  }

  // 带指定 baseURL 的注册（原 doRegister 硬编码用 ServerManager 全局 URL，这里直接用入参）
  private async doRegisterWithBaseURL(baseURL: string, deviceKey?: string, taskKey: string = '',
    tokenOverride: string = ''): Promise<string | null> {
    try {
      let deviceToken: string = tokenOverride || await PreferencesUtil.getString(
        this.resolveContext(null) as common.Context, PreferencesUtil.KEY_DEVICE_TOKEN, ''
      );
      if (!deviceToken || deviceToken.length === 0) {
        deviceToken = await this.fetchDeviceToken();
        if (deviceToken && deviceToken.length > 0) {
          await PreferencesUtil.putString(
            this.resolveContext(null) as common.Context, PreferencesUtil.KEY_DEVICE_TOKEN, deviceToken
          );
        }
      }
      if (!deviceToken || deviceToken.length === 0) {
        this.registrationErrors.set(taskKey, this.tokenError || tr($r('app.string.devreg_push_token_failed')));
        hilog.error(DOMAIN, TAG, 'doRegisterWithBaseURL：device_token 为空，中止注册');
        return null;
      }

      const req = new RegisterRequest();
      req.device_token = deviceToken;
      req.platform = ApiConfig.PLATFORM_HARMONY;
      if (deviceKey && deviceKey.length > 0) {
        req.device_key = deviceKey;
      }

      const fullURL: string = `${baseURL}${ApiConfig.REGISTER_PATH}`;
      hilog.info(DOMAIN, TAG, 'doRegisterWithBaseURL：POST %{public}s', fullURL);
      const resp: HttpResponse<RegisterEnvelope> = await HttpUtil.post<RegisterEnvelope, RegisterRequest>(
        fullURL, req
      );

      if (!(resp.code >= 200 && resp.code < 300) || !resp.result || resp.result.code !== 200 || !resp.result.data) {
        this.registrationErrors.set(taskKey, resp.code === 0 ? resp.message :
          tr($r('app.string.devreg_register_http_failed'), resp.code));
        hilog.error(DOMAIN, TAG, '设备注册失败：httpCode=%{public}d networkCode=%{public}d',
          resp.code, resp.networkErrorCode);
        return null;
      }

      const payload: RegisterPayload = resp.result.data;
      const newDeviceKey: string = payload.device_key && payload.device_key.length > 0
        ? payload.device_key : payload.key;
      if (newDeviceKey && newDeviceKey.length > 0) {
        // 不再写全局 KEY_DEVICE_KEY，由调用方 syncKeyForServer 回写 per-server
        hilog.info(DOMAIN, TAG, 'doRegisterWithBaseURL：完成，device_key=%{public}s', newDeviceKey);
        return newDeviceKey;
      }
      this.registrationErrors.set(taskKey, tr($r('app.string.devreg_missing_device_id')));
      return null;
    } catch (err) {
      this.registrationErrors.set(taskKey, tr($r('app.string.devreg_register_failed')));
      hilog.error(DOMAIN, TAG, 'doRegisterWithBaseURL 异常：%{public}s', String(err));
      return null;
    }
  }
}
