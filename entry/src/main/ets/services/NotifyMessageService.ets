import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { ServerManager } from './ServerManager';
import { ServerEntry } from '../model/ServerEntry';
import { HttpGetCancellation, HttpResponse, HttpUtil } from '../utils/HttpUtil';
import { AppContextStore } from '../common/AppContextStore';
import { NotifyMessage } from '../model/NotifyMessage';
import { DOMAIN } from '../common/Constant';
import { EncryptionConfig } from '../model/EncryptionConfig';
import { EncryptionConfigService } from './EncryptionConfigService';
import { MessageCryptoService } from './MessageCryptoService';
import { MessageCacheStore } from './MessageCacheStore';
import { createTestPushPayload, TestPushPayload } from '../utils/TestPushExample';

const TAG: string = 'NotifyMsgSvc';

/** 读取当前语言的字符串资源（服务层原始 string 场景）；Context 未就绪时回退空串 */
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

// 内置默认客户端 Token（BASE64，运行时 decode 后使用）
// 用户未自定义时自动使用该 token 拉取消息
const DEFAULT_CLIENT_TOKEN_BASE64: string = 'OTkwMDgzODA0';

/** 解码默认 client token（失败返回空串） */
function decodeDefaultClientToken(): string {
  try {
    const bytes: Uint8Array = new util.Base64Helper().decodeSync(DEFAULT_CLIENT_TOKEN_BASE64);
    // 默认 token 为纯 ASCII 数字，逐字节转字符避免调用已弃用的 decodeWithStream
    let s: string = '';
    for (let i: number = 0; i < bytes.length; i++) {
      s += String.fromCharCode(bytes[i]);
    }
    return s;
  } catch (err) {
    hilog.error(DOMAIN, TAG, '默认 client token 解码失败：%{public}s',
      err instanceof Error ? err.message : String(err));
    return '';
  }
}

// POST /push 响应信封：{ code, message, timestamp }
class PushEnvelope extends Object {
  code: number = 0;
  message: string = '';
  timestamp: number = 0;
}

// 服务端响应格式（gotify 兼容）：{ paging, messages: [...] }
// 注意：message 接口不走服务端统一 envelope，顶层直接是 {paging, messages}
// 增量同步协议下额外返回 deletions（仅请求带 deletedSince 时出现）
class GotifyMessageResponse extends Object {
  paging: Object | null = null;
  messages: Object | null = null;
  deletions: Object | null = null;
  instanceId: string = '';
  instancePersistent: boolean = false;
}

/** 把 getMessages 失败的 errorMsg 映射为列表上展示的简短错误文案 */
export function toShortSyncError(error: string, client_token: string = ''): string {
  // 中英文错误文案都参与分类：中文匹配原文子串，英文匹配翻译中的稳定标记词。
  const e: string = error.toLowerCase();
  if (e.includes('token')) {
    if (e.includes('无效') || e.includes('过期') || e.includes('401') ||
      e.includes('invalid') || e.includes('expired')) {
      if (client_token === decodeDefaultClientToken()) {
        return tr($r('app.string.nfetch_token_pending'));
      }
      return tr($r('app.string.nfetch_token_error'));
    }
    return tr($r('app.string.nfetch_token_pending'));
  }
  if (e.includes('未注册') || e.includes('not registered')) {
    return tr($r('app.string.nfetch_key_unregistered'));
  }
  if (e.includes('不存在') || e.includes('not found')) {
    return tr($r('app.string.nfetch_key_not_found'));
  }
  // 服务列表的简短状态也保留连接类别，不能把详细诊断再次压成同一句连接失败。
  if (e.includes('域名解析') || e.includes('dns')) {
    return tr($r('app.string.nfetch_dns_failed'));
  }
  if (e.includes('安全连接') || e.includes('secure connection')) {
    return tr($r('app.string.nfetch_secure_failed'));
  }
  if (e.includes('超时') || e.includes('timeout') || e.includes('timed out')) {
    return tr($r('app.string.nfetch_timeout'));
  }
  if (e.includes('推送标识') || e.includes('push identifier')) {
    return tr($r('app.string.nfetch_push_not_ready'));
  }
  if (e.includes('设备注册') || e.includes('registration')) {
    return tr($r('app.string.nfetch_register_failed'));
  }
  return tr($r('app.string.nfetch_connect_failed'));
}

// 调用结果
export class MessageListResult {
  ok: boolean = false;
  messages: NotifyMessage[] = [];
  errorMsg: string = '';
  instanceId: string = '';
  instancePersistent: boolean = false;
  // ====== 增量同步协议字段（after + deletedSince）======
  // after 翻页是否还有更新的消息
  hasMore: boolean = false;
  // 本次响应的删除事件：被删消息 id 列表
  deletionIds: number[] = [];
  // 本次响应的 Bark id 墓碑：delete=1 推送删除携带的 extras.id，客户端据此删除本地对应副本
  deletionExtraIds: number[] = [];
  // 本次响应的清空事件：ceiling 列表（本地删除 id <= ceiling 的所有消息）
  purges: number[] = [];
  // 删除流水当前游标（下次请求作为 deletedSince）
  delCursor: number = 0;
  // 删除事件是否还有下一页
  delHasMore: boolean = false;
  // 游标已落在流水保留期缺口内：客户端应清空本地缓存并重新播种
  reset: boolean = false;
  // 响应是否携带 deletions 信封（用于区分"无信封，保持原游标"与"cursor=0"）
  hasDeletions: boolean = false;
}

function resolveContext(ctx: common.Context | null): common.Context | null {
  if (ctx) {
    return ctx;
  }
  return AppContextStore.getInstance().getContext();
}

export class NotifyMessageService {
  private static instance: NotifyMessageService | null = null;

  static getInstance(): NotifyMessageService {
    if (!NotifyMessageService.instance) {
      NotifyMessageService.instance = new NotifyMessageService();
    }
    return NotifyMessageService.instance;
  }

  // 3) 顶层是单条对象（有 id/message 等字段）→ 当作单条解析
  private static extractMessages(data: Object | null): NotifyMessage[] {
    const list: NotifyMessage[] = [];
    if (!data) {
      return list;
    }

    // 情况 1：顶层是数组
    if (data instanceof Array) {
      const arr: Object[] = data as Object[];
      for (let i = 0; i < arr.length; i++) {
        const item = arr[i] as Record<string, Object>;
        if (item) {
          list.push(NotifyMessage.fromRaw(item));
        }
      }
      return list;
    }

    const raw = data as Record<string, Object>;
    // 情况 2：顶层 messages 是数组（标准格式）
    const messagesVal: Object | undefined = raw['messages'];
    if (messagesVal instanceof Array) {
      const arr: Object[] = messagesVal as Object[];
      for (let i = 0; i < arr.length; i++) {
        const item = arr[i] as Record<string, Object>;
        if (item) {
          list.push(NotifyMessage.fromRaw(item));
        }
      }
      return list;
    }

    // 情况 3：顶层本身像单条消息
    if (raw['id'] !== undefined || raw['message'] !== undefined || raw['body'] !== undefined) {
      list.push(NotifyMessage.fromRaw(raw));
    }
    return list;
  }

  // 获取指定 server 用户手动配置的 client token（不含内置默认；返回空 = 用户没填）。

  // 安全把任意值转成 number（非数字返回 0）
  private static asNumber(v: Object | undefined): number {
    if (typeof v === 'number') {
      return v;
    }
    if (typeof v === 'string') {
      const n: number = Number(v);
      return isNaN(n) ? 0 : n;
    }
    return 0;
  }

  // 安全把任意值转成 boolean
  private static asBoolean(v: Object | undefined): boolean {
    return typeof v === 'boolean' ? v : false;
  }

  // server 为空时取当前 server。
  async getClientToken(context: common.Context | null = null, server: ServerEntry | null = null): Promise<string> {
    await ServerManager.getInstance().ensureLoaded();
    if (server) {
      return server.clientToken;
    }
    return ServerManager.getInstance().getCurrentClientToken();
  }

  /**
   * 实际生效的 client token：
   *   - 指定 server 有自定义（非空 trim 后）→ 返回用户值
   *   - 指定 server 未自定义 → 返回内置默认 token（BASE64 decode 后）
   * server 为空时取当前 server。
   */
  async getEffectiveClientToken(context: common.Context | null = null,
    server: ServerEntry | null = null): Promise<string> {
    const saved: string = await this.getClientToken(context, server);
    const trimmed: string = saved ? saved.trim() : '';
    if (trimmed.length > 0) {
      return trimmed;
    }
    const fallback: string = decodeDefaultClientToken();
    hilog.info(DOMAIN, TAG, 'server 未配置 client token，使用内置默认值');
    return fallback;
  }

  // 拉取消息列表。device_key 来自 DeviceRegisterService，client token 来自持久化
  // 返回 MessageListResult：ok=false 时 errorMsg 含原因（未注册/未配置 token/网络失败/认证失败）
  // since > 0 时拼接 ?since=N，用于触底分页加载更老的消息（gotify 协议：返回 ID <= since 的消息）

  /** 当前 server 是否使用内置默认 token（per-server 配置为空或只含空白 = 默认） */
  async isClientTokenDefault(context: common.Context | null = null): Promise<boolean> {
    const saved: string = await this.getClientToken(context);
    return !(saved && saved.trim().length > 0);
  }

  // 从响应体解析消息列表，容错多种结构：
  // 1) 顶层是 {messages: [...]} → 解析 messages（gotify/timelynotify 标准格式）
  // 2) 顶层直接是数组 → 直接解析

  // limit 默认 100，控制单次返回条数；客户端据此判断是否到底（返回 < limit 视为到底）
  // limit=0 为合法值：服务端返回空消息页，配合 deletedSince 用于只拉取删除流水
  // since > 0：向后翻页（返回 id < since），用于触底加载更老消息
  // after > 0：向前增量（返回 id > after，升序），用于拉取本地没有的新消息（与 since 互斥）

  /**
   * 是否已经有可用的 client token（自定义 or 内置默认）。
   * 用于 NotifyView 判断要不要展示"未配置"引导。
   */
  async hasEffectiveClientToken(context: common.Context | null = null): Promise<boolean> {
    const eff: string = await this.getEffectiveClientToken(context);
    // 显式返回布尔，避免 ArkTS 推断出 string | boolean 类型
    return eff.length > 0;
  }

  // 设置当前 server 的 client token（per-server）。空串/纯空白 = 清除自定义，恢复到内置默认
  async setClientToken(context: common.Context | null, token: string): Promise<boolean> {
    await ServerManager.getInstance().ensureLoaded();
    const cur: ServerEntry | null = ServerManager.getInstance().getCurrentServer();
    if (!cur) {
      return false;
    }
    const v: string = token ? token.trim() : '';
    await ServerManager.getInstance().updateServerClientToken(context, cur.id, v);
    return true;
  }

  // deletedSince：删除流水游标，响应顶层附带 deletions 信封；0 为首同步基线（空墓碑 + 当前最大游标）
  async getMessages(context: common.Context | null = null, since: number = 0,
    limit: number = 100, after: number = 0, deletedSince: number = 0,
    server: ServerEntry | null = null, includeAfterCursor: boolean = false,
    cancellation?: HttpGetCancellation): Promise<MessageListResult> {
    const result = new MessageListResult();

    if (cancellation?.isCancelled()) return result;
    await ServerManager.getInstance().ensureLoaded();
    if (cancellation?.isCancelled()) return result;
    let deviceKey: string = '';
    let baseURL: string = '';
    let activeServer: ServerEntry | null = server;
    if (server) {
      deviceKey = server.deviceKey;
      baseURL = server.baseURL;
    } else {
      deviceKey = await ServerManager.getInstance().getCurrentDeviceKey(context);
      baseURL = ServerManager.getInstance().getCurrentBaseURL();
      activeServer = ServerManager.getInstance().getCurrentServer();
    }
    if (!deviceKey || deviceKey.length === 0) {
      result.errorMsg = tr($r('app.string.nfetch_device_not_registered'));
      return result;
    }

    const clientToken: string = await this.getEffectiveClientToken(context, server);
    if (cancellation?.isCancelled()) return result;
    if (!clientToken || clientToken.length === 0) {
      result.errorMsg = tr($r('app.string.nfetch_token_unset_hint'));
      return result;
    }

    // 拼接 URL：指定 server 时用其 baseURL，否则用当前 server
    let fullURL: string = baseURL;
    const path: string = `/${deviceKey}/message`;
    if (fullURL.length > 0 && fullURL[fullURL.length - 1] === '/') {
      fullURL = fullURL.substring(0, fullURL.length - 1);
    }
    fullURL += path;
    const params: string[] = [];
    if (since > 0) {
      params.push(`since=${since}`);
    }
    // after=0 也必须能显式传给服务端：它代表从最早消息开始的完整历史播种，
    // 与不传 after（服务端默认返回最新一页）语义不同。
    if (after > 0 || includeAfterCursor) {
      params.push(`after=${after}`);
    }
    // deletedSince=0 也必须能显式传给服务端：它代表删除流水首同步基线
    // （返回空墓碑 + 当前最大游标），与不传 deletedSince（无 deletions 信封）语义不同。
    if (deletedSince > 0 || includeAfterCursor) {
      params.push(`deletedSince=${deletedSince}`);
    }
    // limit=0 是服务端的合法值（空消息页，只取 deletions 信封），必须显式传递。
    if (limit >= 0) {
      params.push(`limit=${limit}`);
    }
    if (params.length > 0) {
      fullURL += `?${params.join('&')}`;
    }
    hilog.info(DOMAIN, TAG, '拉取消息：GET %{public}s', fullURL);

    const headers: Record<string, string> = {
      'X-Gotify-Key': clientToken,
    };
    const resp: HttpResponse<GotifyMessageResponse> =
      await HttpUtil.get<GotifyMessageResponse>(fullURL, headers, undefined, cancellation);
    if (resp.cancelled || cancellation?.isCancelled()) return result;

    if (resp.code === 401) {
      result.errorMsg = tr($r('app.string.nfetch_token_invalid_hint'));
      return result;
    }
    if (resp.code === 404) {
      result.errorMsg = tr($r('app.string.nfetch_device_missing'));
      return result;
    }
    if (resp.code < 200 || resp.code >= 300) {
      // 连接层保留统一封装的分类文案和错误码，便于定位部分设备的失败原因。
      result.errorMsg = resp.code === 0
        ? resp.message
        : tr($r('app.string.nfetch_http_error'), resp.code);
      return result;
    }
    if (!resp.result) {
      result.errorMsg = tr($r('app.string.nfetch_empty_response'));
      return result;
    }

    // 顶层直接是 {paging, messages}，不走服务端统一 envelope
    const raw = resp.result as Object as Record<string, Object>;
    const instanceValue: Object | undefined = raw['instanceId'];
    result.instanceId = typeof instanceValue === 'string' ? instanceValue as string : '';
    result.instancePersistent = raw['instancePersistent'] === true;
    result.messages = NotifyMessageService.extractMessages(resp.result as Object);
    if (activeServer) {
      const encryption: EncryptionConfig = await EncryptionConfigService.get(context, activeServer.id);
      for (let i: number = 0; i < result.messages.length; i++) {
        // 让出后不再起下一条解密；调用方会丢弃本次页结果。
        if (cancellation?.isCancelled()) return result;
        const message: NotifyMessage = result.messages[i];
        message.deviceKey = deviceKey;
        if (message.ciphertext.length === 0) {
          continue;
        }
        if (!encryption.enabled) {
          // 占位文案按当前语言写入；isDecryptionFailed 同时匹配历史中文与当前语言变体
          message.title = NotifyMessage.localizedEncryptionTitle();
          message.body = NotifyMessage.localizedMissingKeyBody();
          continue;
        }
        try {
          const decrypted: Record<string, Object> = await MessageCryptoService.decrypt(
            encryption, message.ciphertext, message.iv);
          message.applyDecrypted(decrypted);
        } catch (err) {
          // 不记录密钥、IV 或密文，仅记录无敏感信息的失败原因。
          hilog.warn(DOMAIN, TAG, '消息解密失败：%{public}s',
            err instanceof Error ? err.message : String(err));
          message.title = NotifyMessage.localizedEncryptionTitle();
          message.body = NotifyMessage.localizedDecryptionFailedBody();
        }
      }
    }

    if (cancellation?.isCancelled()) return result;
    // 解析 paging.hasMore（after 增量翻页用）
    const pagingVal: Object | undefined = raw['paging'];
    if (pagingVal && typeof pagingVal === 'object') {
      const paging = pagingVal as Record<string, Object>;
      const hasMoreVal: Object | undefined = paging['hasMore'];
      result.hasMore = typeof hasMoreVal === 'boolean' ? hasMoreVal : false;
    }

    // 解析 deletions 信封（仅请求带 deletedSince 时服务端返回）
    const delVal: Object | undefined = raw['deletions'];
    if (delVal && typeof delVal === 'object') {
      result.hasDeletions = true;
      const del = delVal as Record<string, Object>;
      result.delCursor = NotifyMessageService.asNumber(del['cursor']);
      result.delHasMore = NotifyMessageService.asBoolean(del['hasMore']);
      result.reset = NotifyMessageService.asBoolean(del['reset']);
      const idsVal: Object | undefined = del['ids'];
      if (idsVal instanceof Array) {
        for (let i = 0; i < idsVal.length; i++) {
          const id: number = NotifyMessageService.asNumber(idsVal[i]);
          if (id > 0) {
            result.deletionIds.push(id);
          }
        }
      }
      const extraIdsVal: Object | undefined = del['extraIds'];
      if (extraIdsVal instanceof Array) {
        for (let i = 0; i < extraIdsVal.length; i++) {
          const eid: number = NotifyMessageService.asNumber(extraIdsVal[i]);
          if (eid > 0) {
            result.deletionExtraIds.push(eid);
          }
        }
      }
      const purgesVal: Object | undefined = del['purges'];
      if (purgesVal instanceof Array) {
        for (let i = 0; i < purgesVal.length; i++) {
          const c: number = NotifyMessageService.asNumber(purgesVal[i]);
          if (c > 0) {
            result.purges.push(c);
          }
        }
      }
    }

    result.ok = true;
    hilog.info(DOMAIN, TAG,
      '拉取成功，消息 %{public}d 条，删除 %{public}d 条，extraIds %{public}d，purge %{public}d，reset=%{public}s',
      result.messages.length, result.deletionIds.length, result.deletionExtraIds.length,
      result.purges.length, result.reset ? 'true' : 'false');
    return result;
  }

  // 删除单条消息（服务端 API）：DELETE /{device_key}/message/{id}

  // 返回 '' 表示成功（含服务端已不存在的幂等删除）；非空是错误描述。server 为空时操作当前服务器。
  async deleteMessage(messageId: number, context: common.Context | null = null,
    server: ServerEntry | null = null): Promise<string> {
    if (messageId <= 0) {
      return tr($r('app.string.nfetch_invalid_message_id'));
    }
    const ctx: common.Context | null = resolveContext(context);
    await ServerManager.getInstance().ensureLoaded();
    let deviceKey: string = '';
    let baseURL: string = '';
    if (server) {
      deviceKey = server.deviceKey;
      baseURL = server.baseURL;
    } else {
      deviceKey = await ServerManager.getInstance().getCurrentDeviceKey(ctx);
      baseURL = ServerManager.getInstance().getCurrentBaseURL();
    }
    if (!deviceKey || deviceKey.length === 0) {
      return tr($r('app.string.nfetch_device_not_registered'));
    }
    const clientToken: string = await this.getEffectiveClientToken(ctx, server);
    if (!clientToken || clientToken.length === 0) {
      return tr($r('app.string.nfetch_token_unset'));
    }
    if (baseURL.length > 0 && baseURL[baseURL.length - 1] === '/') {
      baseURL = baseURL.substring(0, baseURL.length - 1);
    }
    const fullURL: string = `${baseURL}/${deviceKey}/message/${messageId}`;
    const headers: Record<string, string> = { 'X-Gotify-Key': clientToken };
    hilog.info(DOMAIN, TAG, '删除消息：DELETE %{public}s', fullURL);
    try {
      const resp = await HttpUtil.delete<Object>(fullURL, headers);
      if (resp.code === 401) {
        return tr($r('app.string.nfetch_token_invalid'));
      }
      if (resp.code === 404) {
        // 记录可能已被其他终端或删除流水清除；DELETE 在此按幂等成功处理，
        // 让调用方继续移除本地缓存，避免遗留无法删除的陈旧通知。
        hilog.info(DOMAIN, TAG, '消息 %{public}d 已不存在，按删除成功处理', messageId);
        return '';
      }
      if (resp.code < 200 || resp.code >= 300) {
        return resp.code === 0
          ? resp.message
          : tr($r('app.string.nfetch_delete_http_error'), resp.code);
      }
      hilog.info(DOMAIN, TAG, '消息 %{public}d 删除成功', messageId);
      return '';
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '删除消息异常：%{public}s', msg);
      return tr($r('app.string.nfetch_delete_failed'), msg);
    }
  }

  /**
   * 使用服务器当前配置重新解密本地密文。只在成功时覆盖明文，错误配置不会破坏已保存内容。
   */
  async redecryptCachedMessages(server: ServerEntry,
    context: common.Context | null = null): Promise<number> {
    if (!server.deviceKey || server.deviceKey.length === 0) {
      return 0;
    }
    const encryption: EncryptionConfig = await EncryptionConfigService.get(context, server.id);
    if (!encryption.enabled) {
      return 0;
    }
    let successCount: number = 0;
    const keys: string[] = ServerManager.getInstance().getHistoryKeysForServer(server);
    for (let k: number = 0; k < keys.length; k++) {
      const messages: NotifyMessage[] = await MessageCacheStore.loadEncryptedMessages(keys[k]);
      for (let i: number = 0; i < messages.length; i++) {
        try {
          const decrypted: Record<string, Object> = await MessageCryptoService.decrypt(
            encryption, messages[i].ciphertext, messages[i].iv);
          messages[i].applyDecrypted(decrypted);
          if (await MessageCacheStore.upsertMessages(keys[k], [messages[i]])) {
            successCount++;
          }
        } catch (_err) {
          // 保留已有明文和原始密文；可能属于旧 Key，不能用失败占位内容覆盖。
        }
      }
    }
    return successCount;
  }

  // 删除全部消息（服务端 API）：DELETE /{device_key}/message。server 为空时操作当前服务器。
  async deleteAllMessages(context: common.Context | null = null,
    server: ServerEntry | null = null): Promise<string> {
    const ctx: common.Context | null = resolveContext(context);
    await ServerManager.getInstance().ensureLoaded();
    let deviceKey: string = '';
    let baseURL: string = '';
    if (server) {
      deviceKey = server.deviceKey;
      baseURL = server.baseURL;
    } else {
      deviceKey = await ServerManager.getInstance().getCurrentDeviceKey(ctx);
      baseURL = ServerManager.getInstance().getCurrentBaseURL();
    }
    if (!deviceKey || deviceKey.length === 0) {
      return tr($r('app.string.nfetch_device_not_registered'));
    }
    const clientToken: string = await this.getEffectiveClientToken(ctx, server);
    if (!clientToken || clientToken.length === 0) {
      return tr($r('app.string.nfetch_token_unset'));
    }
    if (baseURL.length > 0 && baseURL[baseURL.length - 1] === '/') {
      baseURL = baseURL.substring(0, baseURL.length - 1);
    }
    const fullURL: string = `${baseURL}/${deviceKey}/message`;
    const headers: Record<string, string> = { 'X-Gotify-Key': clientToken };
    hilog.info(DOMAIN, TAG, '删除全部消息：DELETE %{public}s', fullURL);
    try {
      const resp = await HttpUtil.delete<Object>(fullURL, headers);
      if (resp.code === 401) {
        return tr($r('app.string.nfetch_token_invalid'));
      }
      if (resp.code < 200 || resp.code >= 300) {
        return resp.code === 0
          ? resp.message
          : tr($r('app.string.nfetch_clear_http_error'), resp.code);
      }
      hilog.info(DOMAIN, TAG, '全部消息清空成功');
      return '';
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '清空消息异常：%{public}s', msg);
      return tr($r('app.string.nfetch_clear_failed'), msg);
    }
  }

  // 发送通知测试卡片选中服务器的推送；不切换全局当前服务器或通知列表范围。
  // 请求体与卡片 GET/POST 示例共用参数；返回 '' 表示成功，非空为错误描述。
  async sendTestPush(server: ServerEntry, deviceKey: string): Promise<string> {
    if (!deviceKey || deviceKey.length === 0) {
      return tr($r('app.string.nfetch_device_not_registered'));
    }

    const req: TestPushPayload = createTestPushPayload(deviceKey);
    const fullURL: string = `${server.baseURL.replace(/\/+$/, '')}/push`;
    hilog.info(DOMAIN, TAG, '测试推送：POST %{public}s', fullURL);
    try {
      const resp: HttpResponse<PushEnvelope> = await HttpUtil.post<PushEnvelope, TestPushPayload>(fullURL, req);
      if (resp.code < 200 || resp.code >= 300) {
        // 连接层沿用统一分类文案，不丢弃系统错误码。
        return resp.code === 0
          ? resp.message
          : tr($r('app.string.nfetch_push_http_error'), resp.code);
      }
      if (!resp.result) {
        return tr($r('app.string.nfetch_empty_response'));
      }
      // 服务端信封 code 非 200 时透出原因（正常应与 HTTP 状态一致）
      if (resp.result.code !== 200 && resp.result.message.length > 0) {
        return resp.result.message;
      }
      hilog.info(DOMAIN, TAG, '测试推送成功：serverId=%{public}s', server.id);
      return '';
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '测试推送异常：%{public}s', msg);
      return tr($r('app.string.nfetch_push_failed'), msg);
    }
  }
}
