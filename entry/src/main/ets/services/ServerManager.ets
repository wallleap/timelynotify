import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ServerEntry } from '../model/ServerEntry';
import { ApiConfig } from '../config/ApiConfig';
import { AppContextStore } from '../common/AppContextStore';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { HttpResponse, HttpUtil } from '../utils/HttpUtil';
import { DeviceRegisterService } from './DeviceRegisterService';
import { EncryptionConfigService } from './EncryptionConfigService';
import { DOMAIN } from '../common/Constant';

const TAG: string = 'ServerMgr';

/** 读取当前语言的字符串资源（校验/诊断文案）；Context 未就绪时回退空串 */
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

// 解析 context：优先入参，否则回退全局
function resolveContext(ctx: common.Context | null): common.Context | null {
  if (ctx) {
    return ctx;
  }
  return AppContextStore.getInstance().getContext();
}

// 服务器列表序列化中间结构（JSON 友好）
class ServerEntryJson extends Object {
  id: string = '';
  name: string = '';
  baseURL: string = '';
  isBuiltIn: boolean = false;
  deviceKey: string = '';
  clientToken: string = '';
}

type ServerChangeListener = (list: ServerEntry[], currentId: string) => void;

function genId(): string {
  // 生成 12 位短 id（时间戳 + 随机）
  const ts: string = Date.now().toString(36);
  const rnd: string = Math.floor(Math.random() * 0xFFFFFF).toString(36).padStart(6, '0');
  return `${ts}${rnd}`;
}

function normalizeBaseURL(url: string): string {
  let u: string = url.trim();
  if (u.length === 0) {
    return '';
  }
  // 去末尾斜杠
  while (u.length > 0 && u[u.length - 1] === '/') {
    u = u.substring(0, u.length - 1);
  }
  // 缺少协议头时默认补 http://
  if (u.indexOf('://') < 0) {
    u = `http://${u}`;
  }
  return u;
}

// 验证 URL 是否是合法的 http/https 链接或域名
// 返回空字符串 = 合法；返回非空 = 错误信息
function validateURL(input: string): string {
  const trimmed: string = input.trim();
  if (trimmed.length === 0) {
    return tr($r('app.string.srvstore_url_required'));
  }
  // 允许用户输入纯域名/IP/带端口/带路径，normalizeBaseURL 会补协议
  // 验证域名格式：支持 domain.com, IP, localhost, 带端口
  // 先去掉协议头再验证 host 部分
  let hostPart: string = trimmed;
  const protoEnd: number = hostPart.indexOf('://');
  if (protoEnd >= 0) {
    const proto: string = hostPart.substring(0, protoEnd);
    if (proto !== 'http' && proto !== 'https') {
      return tr($r('app.string.srvstore_scheme_unsupported'));
    }
    hostPart = hostPart.substring(protoEnd + 3);
  }
  // 去掉路径
  const slashIdx: number = hostPart.indexOf('/');
  if (slashIdx >= 0) {
    hostPart = hostPart.substring(0, slashIdx);
  }
  // 去掉端口
  const colonIdx: number = hostPart.lastIndexOf(':');
  if (colonIdx >= 0) {
    const portStr: string = hostPart.substring(colonIdx + 1);
    const portNum: number = parseInt(portStr);
    if (isNaN(portNum) || portNum < 1 || portNum > 65535) {
      return tr($r('app.string.srvstore_port_invalid'));
    }
    hostPart = hostPart.substring(0, colonIdx);
  }
  if (hostPart.length === 0) {
    return tr($r('app.string.srvstore_url_required'));
  }
  // 域名/IP 验证
  // 允许: 域名、IP、localhost
  const domainRegex = /^([a-zA-Z0-9]([a-zA-Z0-9\-]*[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$/;
  const ipRegex = /^(\d{1,3}\.){3}\d{1,3}$/;
  const localhostRegex = /^localhost$/;
  if (!domainRegex.test(hostPart) && !ipRegex.test(hostPart) && !localhostRegex.test(hostPart)) {
    return tr($r('app.string.srvstore_host_invalid'));
  }
  return '';
}

// Ping 响应结构
class PingResponse extends Object {
  code: number = 0;
  message: string = '';
  timestamp: number = 0;
}

export class ServerManager {
  private static instance: ServerManager | null = null;
  private static readonly KEY_DELETED_BUILTIN: string = 'server_deleted_builtin';
  // 内置 server 的 deviceKey 映射（id → key）。内置条目本身不持久化（跟随 ApiConfig 动态构造），
  // 但 deviceKey 必须跨启动保留，否则每次冷启动都会因 per-server key 为空而重置
  private static readonly KEY_BUILTIN_DEVICE_KEYS: string = 'server_builtin_device_keys';
  // 内置 server 的 clientToken 映射（id → token）。内置条目本身不持久化，
  // 但用户配置的 per-server client token 必须跨启动保留
  private static readonly KEY_BUILTIN_CLIENT_TOKENS: string = 'server_builtin_client_tokens';
  // 内置条目由工厂动态构造，用户名称单独保存；缺省走本地化默认名，空串表示显示域名。
  private static readonly KEY_BUILTIN_NAMES: string = 'server_builtin_names';
  private static readonly KEY_HISTORY_PREFIX: string = 'server_history_';
  private static readonly KEY_LEGACY_UNKNOWN: string = 'server_legacy_unknown_keys';
  private servers: ServerEntry[] = [];
  private legacyUnknownKeys: string[] = [];
  private currentId: string = '';
  // 视图模式：true=显示所有服务器通知，false=只显示当前服务器
  private viewAllMode: boolean = true;
  // 内置项：baseURL 不持久化、不缓存，每次获取都从 ApiConfig 动态取值，
  // 保证 ApiConfig.PROD_BASE_URL 修改后内置项地址立即跟随
  private deletedBuiltInIds: string[] = [];
  private builtinNames: Record<string, string> = {};
  private listeners: ServerChangeListener[] = [];
  // 初始化 Promise：所有需要读取当前 server/baseURL 的入口都应先 await ensureLoaded()，
  // 避免与 load() 竞态导致读到空 currentId 走兜底生产 URL
  private ready: Promise<void> | null = null;
  private readyResolver: (() => void) | null = null;
  private loadingPromise: Promise<void> | null = null;
  private hasLoaded: boolean = false;
  // Key 提交与整份配置保存共享队列；快照在执行时生成，避免后续保存覆写已确认的 Key。
  private persistenceQueue: Promise<void> = Promise.resolve();
  // put 后 flush 失败可能留下新内存值，恢复成功前阻止队列内的后续配置写入。
  private pendingPartitionRestores: Map<string, string> = new Map<string, string>();

  private constructor() {
    this.ready = new Promise<void>((resolve) => {
      this.readyResolver = resolve;
    });
  }

  static getInstance(): ServerManager {
    if (!ServerManager.instance) {
      ServerManager.instance = new ServerManager();
    }
    return ServerManager.instance;
  }

  /**
   * 等待 ServerManager 完成首次 load()。
   * 所有需要读取当前 server/baseURL/hostDisplay 等状态的入口，
   * 在调用前 await 这个方法，避免与初始化竞态读到兜底值。
   * 已初始化后立即 resolve，不会阻塞。
   */
  async ensureLoaded(): Promise<void> {
    if (this.hasLoaded) {
      return;
    }
    if (this.ready) {
      await this.ready;
    }
  }

  addChangeListener(listener: ServerChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  removeChangeListener(listener: ServerChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  // 启动时调用：合并剩余内置 + 持久化自定义，恢复当前选中。幂等，重复调用安全。
  async load(context: common.Context | null = null): Promise<void> {
    // 幂等保护：已完成初始化直接返回（或等待进行中的完成）
    if (this.loadingPromise !== null) {
      await this.loadingPromise;
      return;
    }
    if (this.hasLoaded) {
      return;
    }
    // 先占坑，避免并发重入
    let localResolve: (() => void) | null = null;
    this.loadingPromise = new Promise<void>((res) => {
      localResolve = res;
    });

    try {
      const ctx: common.Context | null = resolveContext(context);

      // 1) 读取已删除的内置 id 列表
      const deletedRaw: string = await PreferencesUtil.getString(ctx, ServerManager.KEY_DELETED_BUILTIN, '');
      if (deletedRaw && deletedRaw.length > 0) {
        try {
          const arr: Object = JSON.parse(deletedRaw);
          if (arr instanceof Array) {
            this.deletedBuiltInIds = [];
            for (let i = 0; i < arr.length; i++) {
              if (typeof arr[i] === 'string') {
                this.deletedBuiltInIds.push(String(arr[i]));
              }
            }
          }
        } catch (err) {
          this.deletedBuiltInIds = [];
        }
      }

      // 名称覆盖先于工厂恢复；仅接纳已知内置 ID 的字符串，空串也必须保留。
      const builtinNamesRaw: string = await PreferencesUtil.getString(ctx, ServerManager.KEY_BUILTIN_NAMES, '');
      if (builtinNamesRaw) {
        try {
          const rawNames: Object = JSON.parse(builtinNamesRaw) as Object;
          if (rawNames && typeof rawNames === 'object' && !(rawNames instanceof Array)) {
            const names: Record<string, Object> = rawNames as Record<string, Object>;
            const defaults: ServerEntry[] = this.getBuiltInServers();
            for (let i: number = 0; i < defaults.length; i++) {
              const name: Object | undefined = names[defaults[i].id];
              if (typeof name === 'string') this.builtinNames[defaults[i].id] = name;
            }
          }
        } catch (_err) {
          hilog.warn(DOMAIN, TAG, '内置 server 名称映射解析失败，使用默认名称');
        }
      }

      // 2) 剩余内置 + 自定义（内置每次都用 getBuiltInServers() 动态构造，保证跟随 ApiConfig 变更）
      const builtIn: ServerEntry[] = this.getBuiltInServers();
      // 读取内置 server 的 deviceKey 映射并回填（内置条目本身不持久化，key 单独存）
      const builtinKeysRaw: string = await PreferencesUtil.getString(ctx, ServerManager.KEY_BUILTIN_DEVICE_KEYS, '');
      if (builtinKeysRaw && builtinKeysRaw.length > 0) {
        try {
          const keyMap = JSON.parse(builtinKeysRaw) as Record<string, Object>;
          for (let i = 0; i < builtIn.length; i++) {
            const b: ServerEntry = builtIn[i];
            const k: Object | undefined = keyMap[b.id];
            if (k && typeof k === 'string' && String(k).length > 0) {
              b.deviceKey = String(k);
            }
          }
        } catch (err) {
          hilog.warn(DOMAIN, TAG, '内置 server deviceKey 映射解析失败，忽略');
        }
      }
      // 读取内置 server 的 clientToken 映射并回填（与 deviceKey 同理，单独持久化）
      const builtinTokensRaw: string =
        await PreferencesUtil.getString(ctx, ServerManager.KEY_BUILTIN_CLIENT_TOKENS, '');
      if (builtinTokensRaw && builtinTokensRaw.length > 0) {
        try {
          const tokenMap = JSON.parse(builtinTokensRaw) as Record<string, Object>;
          for (let i = 0; i < builtIn.length; i++) {
            const b: ServerEntry = builtIn[i];
            const t: Object | undefined = tokenMap[b.id];
            if (t && typeof t === 'string' && String(t).length > 0) {
              b.clientToken = String(t);
            }
          }
        } catch (err) {
          hilog.warn(DOMAIN, TAG, '内置 server clientToken 映射解析失败，忽略');
        }
      }
      const list: ServerEntry[] = [];
      for (let i = 0; i < builtIn.length; i++) {
        const b: ServerEntry = builtIn[i];
        if (!this.isDeletedBuiltInId(b.id)) {
          list.push(b);
        }
      }
      const raw: string = await PreferencesUtil.getString(ctx, PreferencesUtil.KEY_SERVER_LIST_JSON, '');
      if (raw && raw.length > 0) {
        try {
          const arr: Object = JSON.parse(raw);
          if (arr instanceof Array) {
            for (let i = 0; i < arr.length; i++) {
              const obj = arr[i] as Record<string, Object>;
              if (!obj) {
                continue;
              }
              const id: string = typeof obj['id'] === 'string' ? String(obj['id']) : '';
              const name: string = typeof obj['name'] === 'string' ? String(obj['name']) : '';
              const baseURL: string = typeof obj['baseURL'] === 'string' ? String(obj['baseURL']) : '';
              const savedDeviceKey: string = typeof obj['deviceKey'] === 'string' ? String(obj['deviceKey']) : '';
              const savedClientToken: string =
                typeof obj['clientToken'] === 'string' ? String(obj['clientToken']) : '';
              if (id && baseURL) {
                list.push(new ServerEntry(id, name, normalizeBaseURL(baseURL), false, savedDeviceKey,
                  savedClientToken));
              }
            }
          }
        } catch (err) {
          hilog.warn(DOMAIN, TAG, '服务器列表反序列化失败，使用内置列表');
        }
      }

      this.servers = list;
      // 历史命名空间单独按服务器 ID 保存，内置服务器重建对象后也能恢复；
      // 读取失败时不生成新实例 ID，等待下一次服务端同步确认。
      for (let i = 0; i < this.servers.length; i++) {
        const server: ServerEntry = this.servers[i];
        const saved: string = await PreferencesUtil.getString(ctx, ServerManager.KEY_HISTORY_PREFIX + server.id, '');
        if (!saved) {
          continue;
        }
        try {
          const state = JSON.parse(saved) as Record<string, Object>;
          server.instanceId = typeof state['instanceId'] === 'string' ? state['instanceId'] as string : '';
          const keys: Object | undefined = state['historyKeys'];
          if (keys instanceof Array) {
            server.historyKeys = (keys as Object[]).filter((key: Object) => typeof key === 'string') as string[];
          }
        } catch (_ignore) {
          hilog.warn(DOMAIN, TAG, '历史命名空间读取失败：serverId=%{public}s', server.id);
        }
      }
      const unknownRaw: string = await PreferencesUtil.getString(ctx, ServerManager.KEY_LEGACY_UNKNOWN, '');
      if (unknownRaw) {
        try {
          const saved = JSON.parse(unknownRaw) as Object;
          if (saved instanceof Array) {
            this.legacyUnknownKeys = (saved as Object[]).filter((key: Object) => typeof key === 'string') as string[];
          }
        } catch (_ignore) {
          hilog.warn(DOMAIN, TAG, '来源不明旧通知的命名空间读取失败');
        }
      }
      await this.refreshLegacyUnknownKeys(ctx);
      const savedId: string = await PreferencesUtil.getString(ctx, PreferencesUtil.KEY_SERVER_CURRENT_ID, '');
      if (savedId && this.findById(savedId)) {
        this.currentId = savedId;
      } else if (this.servers.length > 0) {
        this.currentId = this.servers[0].id;
      } else {
        this.currentId = '';
      }
      // 恢复通知视图范围；老版本未写入时维持原有默认（聚合全部服务器）。
      const savedViewAllMode: string = await PreferencesUtil.getString(
        ctx, PreferencesUtil.KEY_SERVER_VIEW_ALL_MODE, 'true');
      this.viewAllMode = savedViewAllMode !== 'false';
      // 迁移：旧版全局 client_token → 当前 server 的 per-server clientToken
      // 旧版所有 server 共享一个全局 token，迁移到当前 server（用户正在使用的那个）；
      // 其余 server 留空走内置默认。仅目标保存成功或已有独立 Token 时清理旧值。
      const legacyGlobalToken: string =
        await PreferencesUtil.getString(ctx, PreferencesUtil.KEY_CLIENT_TOKEN, '');
      if (legacyGlobalToken && legacyGlobalToken.trim().length > 0) {
        const cur: ServerEntry | null = this.findById(this.currentId);
        if (cur) {
          const canCleanup: boolean = cur.clientToken.trim().length > 0 ||
            await this.migrateLegacyClientToken(ctx, cur.id, legacyGlobalToken.trim());
          if (canCleanup) {
            await PreferencesUtil.delete(ctx, PreferencesUtil.KEY_CLIENT_TOKEN);
          } else {
            hilog.warn(DOMAIN, TAG, '旧版 client_token 迁移未保存，保留旧值供下次启动重试');
          }
        }
      }
      this.hasLoaded = true;
      hilog.info(
        DOMAIN,
        TAG,
        '服务器列表加载完成：总数=%{public}d 当前=%{public}s baseURL=%{public}s',
        this.servers.length,
        this.currentId,
        this.getCurrentBaseURL(),
      );
      this.emitChange();
    } finally {
      // resolve 两个 Promise：进行中的 load + ensureLoaded 等待者
      if (this.readyResolver) {
        this.readyResolver();
        this.readyResolver = null;
      }
      this.ready = null;
      if (localResolve) {
        localResolve();
      }
      this.loadingPromise = null;
    }
  }

  getList(): ServerEntry[] {
    return this.servers.slice();
  }

  getCurrentServer(): ServerEntry | null {
    return this.findById(this.currentId);
  }

  /** 包含旧实例的本地历史键；来源不明的旧键只属于“全部”视图。 */
  getHistoryKeysForServer(server: ServerEntry): string[] {
    const keys: string[] = server.historyKeys.filter((key: string) =>
      this.legacyUnknownKeys.indexOf(key) < 0);
    if (server.deviceKey && this.legacyUnknownKeys.indexOf(server.deviceKey) < 0 &&
      keys.indexOf(server.deviceKey) < 0) {
      keys.push(server.deviceKey);
    }
    return keys;
  }

  getLegacyUnknownKeys(): string[] { return [...this.legacyUnknownKeys]; }

  /** 同一个原始 device_key 曾属于多台服务器时，不把旧缓存误归给任何单台服务器。 */
  private async refreshLegacyUnknownKeys(context: common.Context | null): Promise<void> {
    const counts: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < this.servers.length; i++) {
      const server: ServerEntry = this.servers[i];
      const owned: string[] = [...server.historyKeys];
      if (server.deviceKey && owned.indexOf(server.deviceKey) < 0) {
        owned.push(server.deviceKey);
      }
      for (let j = 0; j < owned.length; j++) {
        const key: string = owned[j];
        if (key && !key.startsWith('["db:') && !key.startsWith('["server:')) {
          counts.set(key, (counts.get(key) ?? 0) + 1);
        }
      }
    }
    let changed: boolean = false;
    counts.forEach((count: number, key: string) => {
      if (count > 1 && this.legacyUnknownKeys.indexOf(key) < 0) {
        this.legacyUnknownKeys.push(key);
        changed = true;
      }
    });
    if (changed) {
      await PreferencesUtil.putString(context, ServerManager.KEY_LEGACY_UNKNOWN,
        JSON.stringify(this.legacyUnknownKeys));
    }
  }

  /** 同步确认后保存实例与本地历史命名空间；落盘失败时不改变运行时身份。 */
  async rememberHistory(serverId: string, instanceId: string, sourceKey: string): Promise<boolean> {
    const server: ServerEntry | null = this.findById(serverId);
    if (!server) {
      return false;
    }
    const keys: string[] = server.historyKeys.indexOf(sourceKey) >= 0
      ? [...server.historyKeys] : [...server.historyKeys, sourceKey];
    const saved: boolean = await PreferencesUtil.putString(null, ServerManager.KEY_HISTORY_PREFIX + serverId,
      JSON.stringify({ instanceId, historyKeys: keys }));
    if (!saved) {
      return false;
    }
    server.instanceId = instanceId;
    server.historyKeys = keys;
    return true;
  }

  /** 获取视图模式：true=全部服务器，false=仅当前服务器 */
  getViewAllMode(): boolean {
    return this.viewAllMode;
  }

  /** 显示范围写盘确认后才通知列表；返回 false 时保持原范围供调用方重试。 */
  async setViewAllMode(viewAll: boolean): Promise<boolean> {
    await this.ensureLoaded();
    try {
      return await this.serializePersistence(() => this.commitViewAllMode(resolveContext(null), viewAll));
    } catch (_err) {
      hilog.warn(DOMAIN, TAG, '显示范围保存失败');
      return false;
    }
  }

  /** 范围偏好独立分区，但与服务器配置共享保存/恢复队列，避免刷入未确认缓存。 */
  private async commitViewAllMode(ctx: common.Context | null, viewAll: boolean): Promise<boolean> {
    if (!await this.restorePendingPartitionWrites(ctx)) return false;
    if (this.viewAllMode === viewAll) return true;
    const previous: boolean = this.viewAllMode;
    const storageKey: string = PreferencesUtil.KEY_SERVER_VIEW_ALL_MODE;
    try {
      if (!await PreferencesUtil.putString(ctx, storageKey, viewAll ? 'true' : 'false') ||
        this.viewAllMode !== previous) {
        throw new Error('View mode not committed');
      }
    } catch (_err) {
      this.pendingPartitionRestores.set(storageKey, previous ? 'true' : 'false');
      await this.restorePendingPartitionWrites(ctx);
      return false;
    }
    this.viewAllMode = viewAll;
    this.emitChange();
    return true;
  }

  getCurrentBaseURL(): string {
    const cur = this.findById(this.currentId);
    if (cur) {
      // 内置项：强制用动态最新值，避免 ApiConfig 变更后持久化了的 old baseURL 被返回
      if (cur.isBuiltIn) {
        const fresh = this.getBuiltInServers().find((s) => s.id === cur.id);
        if (fresh) {
          return fresh.baseURL;
        }
      }
      return cur.baseURL;
    }
    // 兜底：生产（动态）
    const builtIn: ServerEntry[] = this.getBuiltInServers();
    return builtIn.length > 0 ? builtIn[0].baseURL : ApiConfig.PROD_BASE_URL;
  }

  // 则内联触发一次 syncKeyForServer 拿到 key 再返回。
  async getCurrentDeviceKey(context: common.Context | null = null): Promise<string> {
    await this.ensureLoaded();
    const cur: ServerEntry | null = this.getCurrentServer();
    if (!cur) {
      hilog.warn(DOMAIN, TAG, 'getCurrentDeviceKey：无当前 server');
      return '';
    }
    if (cur.deviceKey && cur.deviceKey.length > 0) {
      hilog.info(DOMAIN, TAG, 'getCurrentDeviceKey：使用 per-server key');
      return cur.deviceKey;
    }
    // per-server 为空：内联触发 syncKeyForServer（验证/还原/重置）
    hilog.info(DOMAIN, TAG, 'getCurrentDeviceKey：per-server key 为空，内联 syncKeyForServer');
    const baseURL: string = this.getCurrentBaseURL();
    const key: string | null = await DeviceRegisterService.getInstance().syncKeyForServer(
      context, cur.id, baseURL, cur.deviceKey
    );
    return key ?? '';
  }

  /** 只有设备 Key 写盘成功才更新运行时身份；失败不得交付给通知同步。 */
  async updateServerDeviceKey(context: common.Context | null, serverId: string, deviceKey: string): Promise<boolean> {
    return this.serializePersistence(() => this.commitServerDeviceKey(context, serverId, deviceKey));
  }

  /** 沿用原存储分区：内置 Key 单独映射，自定义 Key 仍随自定义条目列表保存。 */
  private async commitServerDeviceKey(context: common.Context | null, serverId: string,
    deviceKey: string): Promise<boolean> {
    const ctx: common.Context | null = resolveContext(context);
    if (!await this.restorePendingPartitionWrites(ctx)) return false;
    const entry: ServerEntry | null = this.findById(serverId);
    if (!entry) return false;
    const previousKey: string = entry.deviceKey;
    const baseURL: string = entry.baseURL;
    const changed: boolean = previousKey !== deviceKey;
    if (changed && previousKey && entry.historyKeys.indexOf(previousKey) < 0) {
      const remembered: boolean = await this.rememberHistory(serverId, entry.instanceId, previousKey);
      if (!remembered) {
        hilog.warn(DOMAIN, TAG, '旧 device_key 归属保存失败：serverId=%{public}s', serverId);
        return false;
      }
    }
    if (this.findById(serverId) !== entry || entry.baseURL !== baseURL || entry.deviceKey !== previousKey) return false;
    const storageKey: string = entry.isBuiltIn ? ServerManager.KEY_BUILTIN_DEVICE_KEYS : PreferencesUtil.KEY_SERVER_LIST_JSON;
    const previousJson: string = entry.isBuiltIn ? this.builtinDeviceKeysJson() : this.customServersJson();
    const candidateJson: string = entry.isBuiltIn ? this.builtinDeviceKeysJson(serverId, deviceKey) :
      this.customServersJson(serverId, deviceKey);
    if (!await PreferencesUtil.putString(ctx, storageKey, candidateJson)) {
      this.pendingPartitionRestores.set(storageKey, previousJson);
      await this.restorePendingPartitionWrites(ctx);
      return false;
    }
    // 设置页可能在写盘期间删除目标；这种迟到提交不能作为当前注册成功交付。
    if (this.findById(serverId) !== entry || entry.baseURL !== baseURL || entry.deviceKey !== previousKey) return false;
    entry.deviceKey = deviceKey;
    if (changed) {
      await this.refreshLegacyUnknownKeys(ctx);
      this.emitChange();
    }
    // 同 Key 也确认写盘并修复旧版或中断流程留下的解密配置索引。
    await EncryptionConfigService.updateDeviceKey(ctx, serverId, deviceKey);
    return true;
  }

  // 获取当前 server 用户配置的 client token（不含内置默认；空串 = 用户未配置，调用方应回退默认）
  getCurrentClientToken(): string {
    const cur: ServerEntry | null = this.findById(this.currentId);
    return cur ? cur.clientToken : '';
  }

  /** 旧 Token 迁移只提交所属分区；失败不改变运行时值，也不能删除唯一的旧配置。 */
  private async migrateLegacyClientToken(context: common.Context | null, serverId: string,
    clientToken: string): Promise<boolean> {
    return this.serializePersistence(async (): Promise<boolean> => {
      if (!await this.restorePendingPartitionWrites(context)) return false;
      const entry: ServerEntry | null = this.findById(serverId);
      if (!entry) return false;
      // 排队期间新配置已存在时保持用户配置优先，不用旧值覆盖。
      if (entry.clientToken.trim().length > 0) return true;
      const previousToken: string = entry.clientToken;
      const storageKey: string = entry.isBuiltIn ? ServerManager.KEY_BUILTIN_CLIENT_TOKENS :
        PreferencesUtil.KEY_SERVER_LIST_JSON;
      const previousJson: string = entry.isBuiltIn ? this.builtinClientTokensJson() : this.customServersJson();
      const candidateJson: string = entry.isBuiltIn ? this.builtinClientTokensJson(serverId, clientToken) :
        this.customServersJson(serverId, undefined, clientToken);
      if (!await PreferencesUtil.putString(context, storageKey, candidateJson)) {
        this.pendingPartitionRestores.set(storageKey, previousJson);
        await this.restorePendingPartitionWrites(context);
        return false;
      }
      // 目标被删除或 Token 已改变时，不把旧配置的迁移当作当前目标成功。
      if (this.findById(serverId) !== entry || entry.clientToken !== previousToken) return false;
      entry.clientToken = clientToken;
      return true;
    });
  }

  /** 保持原有 void 接口；写盘失败以异常返回，调用方不得继续报告成功。 */
  async updateServerClientToken(context: common.Context | null, serverId: string,
    clientToken: string): Promise<void> {
    const saved: boolean = await this.serializePersistence(() =>
      this.commitServerClientToken(context, serverId, clientToken));
    if (!saved) throw new Error('Client Token 保存失败');
  }

  /** 空串表示清除自定义 Token；保存确认前保留原运行时鉴权配置。 */
  private async commitServerClientToken(context: common.Context | null, serverId: string,
    clientToken: string): Promise<boolean> {
    const ctx: common.Context | null = resolveContext(context);
    if (!await this.restorePendingPartitionWrites(ctx)) return false;
    const entry: ServerEntry | null = this.findById(serverId);
    if (!entry) return false;
    const previousToken: string = entry.clientToken;
    const baseURL: string = entry.baseURL;
    const storageKey: string = entry.isBuiltIn ? ServerManager.KEY_BUILTIN_CLIENT_TOKENS :
      PreferencesUtil.KEY_SERVER_LIST_JSON;
    const previousJson: string = entry.isBuiltIn ? this.builtinClientTokensJson() : this.customServersJson();
    const candidateJson: string = entry.isBuiltIn ? this.builtinClientTokensJson(serverId, clientToken) :
      this.customServersJson(serverId, undefined, clientToken);
    if (!await PreferencesUtil.putString(ctx, storageKey, candidateJson)) {
      this.pendingPartitionRestores.set(storageKey, previousJson);
      await this.restorePendingPartitionWrites(ctx);
      return false;
    }
    if (this.findById(serverId) !== entry || entry.baseURL !== baseURL || entry.clientToken !== previousToken) return false;
    entry.clientToken = clientToken;
    if (previousToken !== clientToken) this.emitChange();
    return true;
  }

  // 给页面显示用：host[:port] 短名
  getCurrentHostDisplay(): string {
    const url: string = this.getCurrentBaseURL();
    let s: string = url;
    const protoEnd: number = s.indexOf('://');
    if (protoEnd >= 0) {
      s = s.substring(protoEnd + 3);
    }
    const slashIdx: number = s.indexOf('/');
    if (slashIdx >= 0) {
      s = s.substring(0, slashIdx);
    }
    return s;
  }

  // 拼接完整请求 URL（baseURL + path）
  resolveURL(path: string): string {
    const base: string = this.getCurrentBaseURL();
    if (!path || path.length === 0) {
      return base;
    }
    if (path.indexOf('://') >= 0) {
      return path;
    }
    const p: string = path[0] === '/' ? path : `/${path}`;
    return `${base}${p}`;
  }

  /** 选中 ID 保存确认后才发布切换；失败保持原选择并允许重试。 */
  async switchTo(context: common.Context | null, id: string): Promise<boolean> {
    await this.ensureLoaded();
    try {
      return await this.serializePersistence(() => this.commitServerSelection(resolveContext(context), id));
    } catch (_err) {
      hilog.warn(DOMAIN, TAG, '切换服务器保存失败');
      return false;
    }
  }

  /** 与增删及鉴权配置排队；不连带写入列表、Key、Token 等无关分区。 */
  private async commitServerSelection(ctx: common.Context | null, id: string): Promise<boolean> {
    if (!await this.restorePendingPartitionWrites(ctx)) return false;
    const server: ServerEntry | null = this.findById(id);
    if (!server) {
      hilog.warn(DOMAIN, TAG, '切换服务器目标不存在');
      return false;
    }
    if (this.currentId === id) return true;
    const previousId: string = this.currentId;
    const baseURL: string = server.baseURL;
    try {
      if (!await PreferencesUtil.putString(ctx, PreferencesUtil.KEY_SERVER_CURRENT_ID, id) ||
        this.currentId !== previousId || this.findById(id) !== server || server.baseURL !== baseURL) {
        throw new Error('Server selection not committed');
      }
    } catch (_err) {
      // flush 失败或抛错后恢复缓存；恢复未成则留在同一分区门禁，后续配置写入先补试。
      this.pendingPartitionRestores.set(PreferencesUtil.KEY_SERVER_CURRENT_ID, previousId);
      await this.restorePendingPartitionWrites(ctx);
      return false;
    }
    this.currentId = id;
    this.emitChange();
    // 只在提交后验证/还原设备 Key；注册失败沿原同步链路重试，不推翻已保存的选择。
    try {
      this.syncKeyForServerAsync(ctx, id);
    } catch (_err) {
      hilog.warn(DOMAIN, TAG, '切换后的注册未启动，等待同步重试');
    }
    return true;
  }

  // 验证 URL 并 ping 服务器。返回空字符串 = OK；返回非空 = 错误信息
  async validateAndPing(rawURL: string): Promise<string> {
    const errMsg: string = validateURL(rawURL);
    if (errMsg.length > 0) {
      return errMsg;
    }
    const normalized: string = normalizeBaseURL(rawURL);
    const pingURL: string = `${normalized}/ping`;
    hilog.info(DOMAIN, TAG, '正在 ping：%{public}s', pingURL);
    const resp: HttpResponse<PingResponse> = await HttpUtil.get<PingResponse>(pingURL);
    if (resp.code !== 200) {
      // code=0 为连接层异常（网络超时、DNS 失败、服务器无响应、地址错误等），
      // 用用户可理解的文案替代技术性的 "HTTP 0"
      return resp.code === 0
        ? tr($r('app.string.srvstore_ping_unreachable'))
        : tr($r('app.string.srvstore_ping_http_error'), resp.code);
    }
    if (!resp.result) {
      return tr($r('app.string.srvstore_ping_bad_format'));
    }
    const pingResp: PingResponse = resp.result as PingResponse;
    if (pingResp.code !== 200) {
      return tr($r('app.string.srvstore_ping_biz_error'), pingResp.code);
    }
    if (pingResp.message !== 'pong') {
      return tr($r('app.string.srvstore_ping_bad_message'), pingResp.message);
    }
    hilog.info(DOMAIN, TAG, 'ping 成功：%{public}s', pingURL);
    return '';
  }

  // 获取当前 server 应使用的 device_key：只认 per-server 保存的 deviceKey。
  // 若 per-server 为空，说明 syncKeyForServer 还没跑（如刚切 server 或首次使用），

  // 添加时携带 Token 完成首次保存，再发布变更和注册；已有地址留空不清除原 Token。
  async addServer(context: common.Context | null, rawURL: string, name: string,
    clientToken: string = ''): Promise<ServerEntry | null> {
    const normalized: string = normalizeBaseURL(rawURL);
    if (!normalized) return null;
    // 固定调用输入；排队期间仍须基于最新已确认列表构造候选。
    const token: string = clientToken.trim();
    const displayName: string = name.trim();
    await this.ensureLoaded();
    try {
      return await this.serializePersistence(() =>
        this.commitServerAddition(resolveContext(context), normalized, displayName, token));
    } catch (_err) {
      hilog.warn(DOMAIN, TAG, '添加服务器保存失败');
      return null;
    }
  }

  /** 添加及已有地址的 Token/选中项必须全部确认写盘后才对外发布。 */
  private async commitServerAddition(ctx: common.Context | null, normalized: string, name: string,
    token: string): Promise<ServerEntry | null> {
    if (!await this.restorePendingPartitionWrites(ctx)) return null;
    const existed: ServerEntry | null = this.findByBaseURL(normalized);
    const entry: ServerEntry = existed ?? new ServerEntry(genId(), name, normalized, false, '', token);
    const previousServers: ServerEntry[] = this.servers.slice();
    const previousId: string = this.currentId;
    const previousCustoms: string = this.customServersJson();
    const previousToken: string = entry.clientToken;
    const tokenChanged: boolean = existed !== null && token.length > 0 && token !== previousToken;
    const selectionChanged: boolean = previousId !== entry.id;
    const storageKeys: string[] = [];
    const previousValues: string[] = [];
    const candidateValues: string[] = [];
    if (!existed || tokenChanged) {
      const builtin: boolean = entry.isBuiltIn;
      storageKeys.push(builtin ? ServerManager.KEY_BUILTIN_CLIENT_TOKENS : PreferencesUtil.KEY_SERVER_LIST_JSON);
      previousValues.push(builtin ? this.builtinClientTokensJson() : previousCustoms);
      candidateValues.push(builtin ? this.builtinClientTokensJson(entry.id, token) :
        this.customServersJson(entry.id, undefined, token, undefined, existed ? previousServers : [...previousServers, entry]));
    }
    if (selectionChanged) {
      storageKeys.push(PreferencesUtil.KEY_SERVER_CURRENT_ID);
      previousValues.push(previousId);
      candidateValues.push(entry.id);
    }
    // 调用方可能持有条目引用；等待写盘时仍核对快照，避免外部变化被旧候选覆盖。
    const snapshotCurrent = (): boolean => {
      if (this.currentId !== previousId || this.servers.length !== previousServers.length ||
        this.customServersJson() !== previousCustoms || entry.clientToken !== previousToken) return false;
      for (let i: number = 0; i < previousServers.length; i++) {
        if (this.servers[i] !== previousServers[i]) return false;
      }
      return true;
    };
    let attempted: number = 0;
    try {
      for (let i: number = 0; i < storageKeys.length; i++) {
        attempted = i + 1;
        if (!await PreferencesUtil.putString(ctx, storageKeys[i], candidateValues[i]) || !snapshotCurrent()) {
          throw new Error('Server addition not committed');
        }
      }
    } catch (_err) {
      // flush 失败仍可能留下候选缓存；所有已尝试分区先恢复，失败项留在既有门禁中供下次重试。
      for (let i: number = 0; i < attempted; i++) {
        this.pendingPartitionRestores.set(storageKeys[i], previousValues[i]);
      }
      await this.restorePendingPartitionWrites(ctx);
      return null;
    }
    if (!existed) this.servers.push(entry);
    if (tokenChanged) entry.clientToken = token;
    this.currentId = entry.id;
    if (!existed || tokenChanged || selectionChanged) this.emitChange();
    if (!existed || selectionChanged) {
      // 使用已提交条目的地址，不依赖可能被监听回调切换的全局当前地址。
      try {
        DeviceRegisterService.getInstance().syncKeyForServer(ctx, entry.id, entry.baseURL, entry.deviceKey)
          .catch(() => { hilog.warn(DOMAIN, TAG, '添加服务器后的注册失败，等待同步重试'); });
      } catch (_err) {
        hilog.warn(DOMAIN, TAG, '添加服务器后的注册未启动，等待同步重试');
      }
    }
    return entry;
  }

  /** 删除确认写盘后才发布成功，调用方只能在 true 后清理解密配置。 */
  async deleteServer(context: common.Context | null, id: string): Promise<boolean> {
    await this.ensureLoaded();
    try {
      return await this.serializePersistence(() => this.commitServerDeletion(resolveContext(context), id));
    } catch (_err) {
      hilog.warn(DOMAIN, TAG, '删除服务器保存失败');
      return false;
    }
  }

  /** 与添加、Key、Token 和名称共享队列；目标和至少一项约束均在真正执行时重新判断。 */
  private async commitServerDeletion(ctx: common.Context | null, id: string): Promise<boolean> {
    if (!await this.restorePendingPartitionWrites(ctx)) return false;
    const target: ServerEntry | null = this.findById(id);
    if (!target) return false;
    if (this.servers.length <= 1) {
      hilog.warn(DOMAIN, TAG, '至少保留一个服务器，拒绝删除');
      return false;
    }
    const previousServers: ServerEntry[] = this.servers.slice();
    const remaining: ServerEntry[] = previousServers.filter((entry: ServerEntry) => entry.id !== id);
    const previousId: string = this.currentId;
    const nextId: string = previousId === id ? remaining[0].id : previousId;
    const previousCustoms: string = this.customServersJson();
    const previousKeys: string = this.builtinDeviceKeysJson();
    const previousTokens: string = this.builtinClientTokensJson();
    const previousDeleted: string = JSON.stringify(this.deletedBuiltInIds);
    const nextDeleted: string[] = target.isBuiltIn ? [...this.deletedBuiltInIds, id] : [...this.deletedBuiltInIds];
    const storageKeys: string[] = [];
    const previousValues: string[] = [];
    const candidateValues: string[] = [];
    if (target.isBuiltIn) {
      // 先确认隐藏标记，再清除旧映射；不改内置名称覆盖和历史通知命名空间。
      storageKeys.push(ServerManager.KEY_DELETED_BUILTIN, ServerManager.KEY_BUILTIN_DEVICE_KEYS,
        ServerManager.KEY_BUILTIN_CLIENT_TOKENS);
      previousValues.push(previousDeleted, previousKeys, previousTokens);
      candidateValues.push(JSON.stringify(nextDeleted), this.builtinDeviceKeysJson('', '', remaining),
        this.builtinClientTokensJson('', undefined, remaining));
    } else {
      storageKeys.push(PreferencesUtil.KEY_SERVER_LIST_JSON);
      previousValues.push(previousCustoms);
      candidateValues.push(this.customServersJson('', undefined, undefined, undefined, remaining));
    }
    if (nextId !== previousId) {
      storageKeys.push(PreferencesUtil.KEY_SERVER_CURRENT_ID);
      previousValues.push(previousId);
      candidateValues.push(nextId);
    }
    // 即使业务操作已排队，也复核外部持有的条目引用；变化时不覆盖新运行时状态。
    const snapshotCurrent = (): boolean => {
      if (this.currentId !== previousId || this.servers.length !== previousServers.length ||
        this.customServersJson() !== previousCustoms || this.builtinDeviceKeysJson() !== previousKeys ||
        this.builtinClientTokensJson() !== previousTokens || JSON.stringify(this.deletedBuiltInIds) !== previousDeleted) {
        return false;
      }
      for (let i: number = 0; i < previousServers.length; i++) {
        if (this.servers[i] !== previousServers[i]) return false;
      }
      return true;
    };
    let attempted: number = 0;
    try {
      for (let i: number = 0; i < storageKeys.length; i++) {
        attempted = i + 1;
        if (!await PreferencesUtil.putString(ctx, storageKeys[i], candidateValues[i]) || !snapshotCurrent()) {
          throw new Error('Server deletion not committed');
        }
      }
    } catch (_err) {
      // flush 失败或抛错都可能留下候选缓存；恢复失败时保留待办，后续保存先补试恢复。
      for (let i: number = 0; i < attempted; i++) {
        this.pendingPartitionRestores.set(storageKeys[i], previousValues[i]);
      }
      await this.restorePendingPartitionWrites(ctx);
      return false;
    }
    this.servers = remaining;
    this.deletedBuiltInIds = nextDeleted;
    this.currentId = nextId;
    this.emitChange();
    return true;
  }

  /** 重命名沿用布尔返回值：保存失败或目标变化时不发布候选名称。 */
  async renameServer(context: common.Context | null, id: string, newName: string): Promise<boolean> {
    const name: string = newName.trim();
    try {
      return await this.serializePersistence(() => this.commitServerName(context, id, name));
    } catch (_err) {
      // 服务页和通知页均按 false 显示已有失败提示，不输出用户输入的名称或错误正文。
      hilog.warn(DOMAIN, TAG, '服务器名称保存失败');
      return false;
    }
  }

  /** 自定义名称随原列表保存，内置名称只写显示覆盖，不改地址、Key 或 Token。 */
  private async commitServerName(context: common.Context | null, id: string, name: string): Promise<boolean> {
    const ctx: common.Context | null = resolveContext(context);
    if (!await this.restorePendingPartitionWrites(ctx)) return false;
    const target: ServerEntry | null = this.findById(id);
    if (!target) return false;
    const previousName: string = target.name;
    const baseURL: string = target.baseURL;
    const storageKey: string = target.isBuiltIn ? ServerManager.KEY_BUILTIN_NAMES : PreferencesUtil.KEY_SERVER_LIST_JSON;
    const previousJson: string = target.isBuiltIn ? this.builtinNamesJson() : this.customServersJson();
    const candidateJson: string = target.isBuiltIn ? this.builtinNamesJson(id, name) :
      this.customServersJson(id, undefined, undefined, name);
    if (!await PreferencesUtil.putString(ctx, storageKey, candidateJson)) {
      this.pendingPartitionRestores.set(storageKey, previousJson);
      await this.restorePendingPartitionWrites(ctx);
      return false;
    }
    if (this.findById(id) !== target || target.baseURL !== baseURL || target.name !== previousName) return false;
    if (target.isBuiltIn) this.builtinNames[id] = name;
    target.name = name;
    if (previousName !== name) this.emitChange();
    return true;
  }

  // 内置项定义与工厂：每次调用都用 ApiConfig 当前值，避免编译期固化
  private getBuiltInServers(): ServerEntry[] {
    const savedName: string | undefined = this.builtinNames['builtin-prod'];
    const prod = new ServerEntry(
      'builtin-prod',
      typeof savedName === 'string' ? savedName : tr($r('app.string.srvstore_default_server_name')),
      normalizeBaseURL(ApiConfig.PROD_BASE_URL),
      true,
    );
    return [prod];
  }

  private emitChange(): void {
    const snapshot: ServerEntry[] = this.getList();
    for (let i = 0; i < this.listeners.length; i++) {
      try {
        this.listeners[i](snapshot, this.currentId);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'listener 调用失败');
      }
    }
  }

  private isDeletedBuiltInId(id: string): boolean {
    for (let i = 0; i < this.deletedBuiltInIds.length; i++) {
      if (this.deletedBuiltInIds[i] === id) {
        return true;
      }
    }
    return false;
  }

  /** 失败不阻塞下一次恢复重试；队列内不得重新进入 persist。 */
  private serializePersistence<T>(operation: () => Promise<T>): Promise<T> {
    const result: Promise<T> = this.persistenceQueue.then(operation);
    this.persistenceQueue = result.then(() => {}, () => {});
    return result;
  }

  /** 队列内先恢复未确认值，再继续后续保存；其它服务的 Preferences 写入不受本队列控制。 */
  private async restorePendingPartitionWrites(context: common.Context | null): Promise<boolean> {
    const keys: string[] = Array.from(this.pendingPartitionRestores.keys());
    for (let i: number = 0; i < keys.length; i++) {
      const value: string | undefined = this.pendingPartitionRestores.get(keys[i]);
      if (value !== undefined) {
        if (!await PreferencesUtil.putString(context, keys[i], value)) return false;
        this.pendingPartitionRestores.delete(keys[i]);
      }
    }
    return true;
  }

  /** 构造候选 JSON，不修改外部正在读取的 ServerEntry。 */
  private customServersJson(serverId: string = '', deviceKey?: string, clientToken?: string, name?: string,
    servers: ServerEntry[] = this.servers): string {
    const customs: ServerEntryJson[] = [];
    for (let i = 0; i < servers.length; i++) {
      const s: ServerEntry = servers[i];
      if (!s.isBuiltIn) {
        const j = new ServerEntryJson();
        j.id = s.id;
        j.name = s.id === serverId && name !== undefined ? name : s.name;
        j.baseURL = s.baseURL;
        j.isBuiltIn = false;
        j.deviceKey = s.id === serverId && deviceKey !== undefined ? deviceKey : s.deviceKey;
        j.clientToken = s.id === serverId && clientToken !== undefined ? clientToken : s.clientToken;
        customs.push(j);
      }
    }
    return JSON.stringify(customs);
  }

  /** 内置 Key 仍保存在原有映射中，空候选 Key 从映射移除。 */
  private builtinDeviceKeysJson(serverId: string = '', deviceKey: string = '',
    servers: ServerEntry[] = this.servers): string {
    const builtinKeys: Record<string, string> = {};
    for (let i = 0; i < servers.length; i++) {
      const s: ServerEntry = servers[i];
      const key: string = s.id === serverId ? deviceKey : s.deviceKey;
      if (s.isBuiltIn && key.length > 0) {
        builtinKeys[s.id] = key;
      }
    }
    return JSON.stringify(builtinKeys);
  }

  private async persist(context: common.Context | null): Promise<void> {
    return this.serializePersistence(() => this.persistCurrentState(context));
  }

  /** 其它配置操作保留原契约，但与 Key 提交按序生成和写入当前快照。 */
  private async persistCurrentState(context: common.Context | null): Promise<void> {
    const ctx: common.Context | null = resolveContext(context);
    if (!await this.restorePendingPartitionWrites(ctx)) return;
    await PreferencesUtil.putString(ctx, PreferencesUtil.KEY_SERVER_LIST_JSON, this.customServersJson());
    await PreferencesUtil.putString(ctx, PreferencesUtil.KEY_SERVER_CURRENT_ID, this.currentId);
    await PreferencesUtil.putString(ctx, ServerManager.KEY_BUILTIN_DEVICE_KEYS, this.builtinDeviceKeysJson());
    await PreferencesUtil.putString(ctx, ServerManager.KEY_BUILTIN_CLIENT_TOKENS, this.builtinClientTokensJson());
    // 持久化已删除的内置 id 列表
    await PreferencesUtil.putString(ctx, ServerManager.KEY_DELETED_BUILTIN, JSON.stringify(this.deletedBuiltInIds));
  }

  /** 内置 Token 仍使用原映射；迁移候选不提前修改运行时条目。 */
  private builtinClientTokensJson(serverId: string = '', clientToken?: string,
    servers: ServerEntry[] = this.servers): string {
    const builtinTokens: Record<string, string> = {};
    for (let i = 0; i < servers.length; i++) {
      const s: ServerEntry = servers[i];
      const token: string = s.id === serverId && clientToken !== undefined ? clientToken : s.clientToken;
      if (s.isBuiltIn && token.length > 0) {
        builtinTokens[s.id] = token;
      }
    }
    return JSON.stringify(builtinTokens);
  }

  /** 只保存用户名称覆盖；缺省与显式空名称不同，不能过滤空串。 */
  private builtinNamesJson(serverId: string = '', name?: string): string {
    const names: Record<string, string> = {};
    const ids: string[] = Object.keys(this.builtinNames);
    for (let i: number = 0; i < ids.length; i++) names[ids[i]] = this.builtinNames[ids[i]];
    if (name !== undefined) names[serverId] = name;
    return JSON.stringify(names);
  }

  private findById(id: string): ServerEntry | null {
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].id === id) {
        return this.servers[i];
      }
    }
    return null;
  }

  private findByBaseURL(baseURL: string): ServerEntry | null {
    const normalized: string = normalizeBaseURL(baseURL);
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].baseURL === normalized) {
        return this.servers[i];
      }
    }
    return null;
  }

  private syncKeyForServerAsync(ctx: common.Context | null, serverId: string): void {
    const server: ServerEntry | null = this.findById(serverId);
    if (!server) {
      return;
    }
    DeviceRegisterService.getInstance().syncKeyForServer(
      ctx, serverId, this.getCurrentBaseURL(), server.deviceKey
    ).then((key: string | null) => {
      hilog.info(DOMAIN, TAG, 'switchTo syncKeyForServer 完成：key=%{public}s', key ?? 'null');
    }).catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'switchTo syncKeyForServer 异常：%{public}s', err.message);
    });
  }
}
