import { util } from '@kit.ArkTS';

/** 手机与手表之间同步协议版本。 */
export const WATCH_PROTOCOL_VERSION: number = 1;
/** 一次快照最多携带的未过期通知数。 */
export const WATCH_MAX_MESSAGES: number = 50;
/** 单个分包允许的最大 UTF-16 单元数，确保最坏 UTF-8 编码仍小于 4096 字节。 */
export const WATCH_CHUNK_UNITS: number = 700;
/** 单条通知正文在手表端保留的最大字符数。 */
export const WATCH_MAX_BODY_CHARS: number = 8000;

/** 请求手机生成新快照。 */
export const WATCH_PACKET_REQUEST: string = 'request';
/** 快照传输开始。 */
export const WATCH_PACKET_START: string = 'start';
/** 快照正文分包。 */
export const WATCH_PACKET_CHUNK: string = 'chunk';
/** 快照传输完成并携带校验值。 */
export const WATCH_PACKET_END: string = 'end';
/** 手表确认已完整接收。 */
export const WATCH_PACKET_ACK: string = 'ack';
/** 手机要求手表清除本地缓存。 */
export const WATCH_PACKET_CLEAR: string = 'clear';
/** 只移除已解密副本，不影响普通通知。 */
export const WATCH_PACKET_REVOKE: string = 'revoke';
/** 旧手表没有加密缓存能力。只有新手表主动声明且携带请求 ID 时才允许回传解密内容。 */
export const WATCH_PROTECTED_CACHE: string = 'protected-cache-v1';
/** 手机提示手表数据已变化，由手表发起完整刷新。 */
export const WATCH_PACKET_NOTIFY: string = 'notify';
/** 手机向手表下发独立推送所需的服务器配置分包。 */
export const WATCH_PACKET_PROVISION_START: string = 'provision-start';
/** 服务器配置正文分包。 */
export const WATCH_PACKET_PROVISION_CHUNK: string = 'provision-chunk';
/** 服务器配置传输完成并携带校验值。 */
export const WATCH_PACKET_PROVISION_END: string = 'provision-end';
/** 手表最多保存的推送配置条数。 */
export const WATCH_MAX_PROVISIONS: number = 32;
/** 单个来源名称允许保留的最大字符数。 */
export const WATCH_MAX_SOURCE_NAME: number = 80;
/** 手表首次安装后尚未尝试默认服务器自动注册。 */
export const WATCH_DEFAULT_REGISTRATION_PENDING: string = 'pending';
/** 已持久化一次自动注册尝试，进程中断后不再静默创建新设备。 */
export const WATCH_DEFAULT_REGISTRATION_ATTEMPTING: string = 'attempting';
/** 默认服务器已经返回并保存 device_key。 */
export const WATCH_DEFAULT_REGISTRATION_REGISTERED: string = 'registered';
/** 首次自动注册失败，等待用户点击刷新或重试。 */
export const WATCH_DEFAULT_REGISTRATION_FAILED: string = 'failed';
/** 旧版本已有配置，升级后不自动创建新的默认设备。 */
export const WATCH_DEFAULT_REGISTRATION_SKIPPED: string = 'skipped';

/** 手表展示所需的通知快照；不包含任何服务器鉴权信息。 */
export class WatchMessage {
  id: string = '';
  sourceId: string = '';
  sourceName: string = '';
  title: string = '';
  subtitle: string = '';
  body: string = '';
  timestamp: number = 0;
  expiresAt: number = 0;
  isEncrypted: boolean = false;
  /** 保留原加密标识，只有手机确认解密成功且用户授权时才为 true。 */
  readable: boolean = false;
  decryptionFailed: boolean = false;
  hasVerificationCode: boolean = false;
  verificationCode: string = '';
  bodyTruncated: boolean = false;
  /** 仅在点击独立推送时写入；手机完整快照中的同身份消息会覆盖它。 */
  directDelivery: boolean = false;

  /** 判断消息是否已经超过有效期。 */
  isExpired(now: number = Date.now()): boolean {
    return this.expiresAt > 0 && this.expiresAt <= now;
  }

  /** 从不可信 JSON 对象恢复消息，字段不合法时返回 null。 */
  static fromRaw(raw: Record<string, Object>): WatchMessage | null {
    const id: Object | undefined = raw['id'];
    const sourceId: Object | undefined = raw['sourceId'];
    const timestamp: Object | undefined = raw['timestamp'];
    if (typeof id !== 'string' || id.length === 0 || typeof sourceId !== 'string' ||
      typeof timestamp !== 'number' || !isFinite(timestamp)) {
      return null;
    }
    const message: WatchMessage = new WatchMessage();
    message.id = id;
    message.sourceId = sourceId;
    message.sourceName = typeof raw['sourceName'] === 'string' ? raw['sourceName'] as string : '';
    message.title = typeof raw['title'] === 'string' ? raw['title'] as string : '';
    message.subtitle = typeof raw['subtitle'] === 'string' ? raw['subtitle'] as string : '';
    message.body = typeof raw['body'] === 'string' ? raw['body'] as string : '';
    message.timestamp = timestamp;
    message.expiresAt = typeof raw['expiresAt'] === 'number' && isFinite(raw['expiresAt'] as number)
      ? raw['expiresAt'] as number : 0;
    message.isEncrypted = raw['isEncrypted'] === true;
    message.readable = message.isEncrypted && raw['readable'] === true;
    message.decryptionFailed = message.isEncrypted && raw['decryptionFailed'] === true;
    message.directDelivery = raw['directDelivery'] === true;
    if (message.readable && message.decryptionFailed) {
      return null;
    }
    // 占位消息不接受附带的正文或验证码。
    if (message.isEncrypted && !message.readable) {
      message.body = '';
      return message;
    }
    message.hasVerificationCode = raw['hasVerificationCode'] === true;
    message.verificationCode = typeof raw['verificationCode'] === 'string'
      ? raw['verificationCode'] as string : '';
    message.bodyTruncated = raw['bodyTruncated'] === true;
    return message;
  }
}

/**
 * 一条手表独立推送配置。deviceKey 是注册 Push Token 所需的设备凭证，
 * 只通过手机 P2P 下发并以手表本机 Asset Store 密钥加密保存。
 */
export class WatchProvisionEntry {
  baseURL: string = '';
  deviceKey: string = '';
  sourceName: string = '';

  /** 返回与推送点击数据 tn_source_id 对齐的稳定来源标识。 */
  sourceId(): string {
    return watchSourceId(this.deviceKey);
  }

  /** 从不可信对象恢复配置；地址、Key 或名称越界时拒绝整条记录。 */
  static fromRaw(raw: Record<string, Object>): WatchProvisionEntry | null {
    if (typeof raw['baseURL'] !== 'string' || typeof raw['deviceKey'] !== 'string') {
      return null;
    }
    let baseURL: string = (raw['baseURL'] as string).trim();
    while (baseURL.endsWith('/')) {
      baseURL = baseURL.slice(0, -1);
    }
    const deviceKey: string = (raw['deviceKey'] as string).trim();
    const sourceName: string = typeof raw['sourceName'] === 'string'
      ? (raw['sourceName'] as string).replace(/\s+/g, ' ').trim() : '';
    if (baseURL.length === 0 || baseURL.length > 512 || !/^https?:\/\/[^\s]+$/i.test(baseURL) ||
      deviceKey.length === 0 || deviceKey.length > 160 ||
      sourceName.length > WATCH_MAX_SOURCE_NAME * 4) {
      return null;
    }
    const entry: WatchProvisionEntry = new WatchProvisionEntry();
    entry.baseURL = baseURL;
    entry.deviceKey = deviceKey;
    entry.sourceName = sourceName.slice(0, WATCH_MAX_SOURCE_NAME);
    return entry;
  }
}

/** 手机下发给手表的完整独立推送配置；不包含 Client Token 或解密密钥。 */
export class WatchProvisioning {
  version: number = WATCH_PROTOCOL_VERSION;
  entries: WatchProvisionEntry[] = [];
  /** 手机关闭手表同步后置为 true；手表成功解绑并清理前不会重新注册。 */
  disabled: boolean = false;
  /** 默认服务器的一次性自注册状态；与手机下发来源相互独立。 */
  defaultRegistrationState: string = WATCH_DEFAULT_REGISTRATION_PENDING;
  /** 手表直接向默认服务器注册后保存的入口，仅存于手表本机加密配置。 */
  defaultEntry: WatchProvisionEntry | null = null;

  /** 从完整配置 JSON 恢复；重复地址和 Key 仅保留首条。 */
  static fromRaw(raw: Record<string, Object>): WatchProvisioning | null {
    if (raw['version'] !== WATCH_PROTOCOL_VERSION || !Array.isArray(raw['entries'])) {
      return null;
    }
    const list: Object[] = raw['entries'] as Object[];
    if (list.length > WATCH_MAX_PROVISIONS) {
      return null;
    }
    const provisioning: WatchProvisioning = new WatchProvisioning();
    provisioning.disabled = raw['disabled'] === true;
    const seen: Record<string, boolean> = {};
    for (let index: number = 0; index < list.length; index++) {
      const item: Object | null = list[index];
      if (item === null || typeof item !== 'object') {
        return null;
      }
      const entry: WatchProvisionEntry | null =
        WatchProvisionEntry.fromRaw(item as Record<string, Object>);
      if (entry === null) {
        return null;
      }
      const key: string = entry.baseURL + '\n' + entry.deviceKey;
      if (seen[key] === true) {
        continue;
      }
      seen[key] = true;
      provisioning.entries.push(entry);
    }
    const stateValue: Object | undefined = raw['defaultRegistrationState'];
    if (stateValue === undefined) {
      // 旧版配置缺少该字段时一律视为已完成初始化，避免升级后静默注册新设备。
      provisioning.defaultRegistrationState = WATCH_DEFAULT_REGISTRATION_SKIPPED;
    } else {
      if (typeof stateValue !== 'string' || !WatchProvisioning.validRegistrationState(stateValue)) {
        return null;
      }
      provisioning.defaultRegistrationState = stateValue as string;
    }
    const defaultValue: Object | undefined = raw['defaultEntry'];
    if (defaultValue !== undefined && defaultValue !== null) {
      if (typeof defaultValue !== 'object') {
        return null;
      }
      const defaultEntry: WatchProvisionEntry | null =
        WatchProvisionEntry.fromRaw(defaultValue as Record<string, Object>);
      if (defaultEntry === null) {
        return null;
      }
      provisioning.defaultEntry = defaultEntry;
    }
    if (provisioning.defaultRegistrationState === WATCH_DEFAULT_REGISTRATION_REGISTERED &&
      provisioning.defaultEntry === null) {
      return null;
    }
    if (provisioning.defaultEntry !== null &&
      provisioning.defaultRegistrationState !== WATCH_DEFAULT_REGISTRATION_REGISTERED) {
      return null;
    }
    return provisioning;
  }

  /** 只接受已知默认注册状态，避免损坏或被替换的配置进入运行态。 */
  private static validRegistrationState(value: string): boolean {
    return value === WATCH_DEFAULT_REGISTRATION_PENDING ||
      value === WATCH_DEFAULT_REGISTRATION_ATTEMPTING ||
      value === WATCH_DEFAULT_REGISTRATION_REGISTERED ||
      value === WATCH_DEFAULT_REGISTRATION_FAILED ||
      value === WATCH_DEFAULT_REGISTRATION_SKIPPED;
  }
}

/** 一次完整同步批次，手表仅在收齐并校验后替换旧快照。 */
export class WatchSnapshot {
  version: number = WATCH_PROTOCOL_VERSION;
  snapshotId: string = '';
  generatedAt: number = 0;
  messages: WatchMessage[] = [];

  /** 从完整快照 JSON 恢复，任意字段异常都会拒绝整批数据。 */
  static fromRaw(raw: Record<string, Object>): WatchSnapshot | null {
    if (raw['version'] !== WATCH_PROTOCOL_VERSION || typeof raw['snapshotId'] !== 'string' ||
      typeof raw['generatedAt'] !== 'number' || !isFinite(raw['generatedAt'] as number) ||
      !Array.isArray(raw['messages'])) {
      return null;
    }
    const snapshot: WatchSnapshot = new WatchSnapshot();
    snapshot.snapshotId = raw['snapshotId'] as string;
    snapshot.generatedAt = raw['generatedAt'] as number;
    const list: Object[] = raw['messages'] as Object[];
    for (let index: number = 0; index < list.length; index++) {
      const item: Object | null = list[index];
      if (item === null || typeof item !== 'object') {
        return null;
      }
      const message: WatchMessage | null = WatchMessage.fromRaw(item as Record<string, Object>);
      if (message === null) {
        return null;
      }
      snapshot.messages.push(message);
    }
    return snapshot;
  }
}

/** P2P 文本数据包；分包正文使用字符串切片，解码后再拼回 UTF-8 文本。 */
export interface WatchWirePacket {
  v: number;
  kind: string;
  id?: string;
  index?: number;
  total?: number;
  data?: string;
  sha?: string;
  count?: number;
}

/** 同时生成两个 32 位散列，用于稳定消息标识和传输完整性检查。 */
export function watchHash(text: string): string {
  let first: number = 0x811c9dc5;
  let second: number = 0x9e3779b9;
  for (let index: number = 0; index < text.length; index++) {
    const code: number = text.charCodeAt(index);
    first = Math.imul(first ^ code, 0x01000193) >>> 0;
    second = Math.imul(second ^ (code + index), 0x85ebca6b) >>> 0;
  }
  return first.toString(16).padStart(8, '0') + second.toString(16).padStart(8, '0');
}

/** 服务端与手表共用的不透明来源标识，不暴露原始 device_key。 */
export function watchSourceId(deviceKey: string): string {
  return deviceKey.length > 0 ? 'src-' + watchHash(deviceKey) : '';
}

/** 手机同步与直接推送共用的消息标识，通过来源与远端消息 ID 去重。 */
export function watchMessageId(sourceId: string, messageId: string): string {
  return watchHash(JSON.stringify([sourceId, messageId]));
}

/** 将协议对象序列化为 P2P 使用的 UTF-8 字节。 */
export function encodeWatchPacket(packet: WatchWirePacket): Uint8Array {
  return util.TextEncoder.create('utf-8').encodeInto(JSON.stringify(packet));
}

/** 解析并验证协议信封；未知版本或不认识的类型一律拒绝。 */
export function decodeWatchPacket(bytes: Uint8Array): WatchWirePacket | null {
  try {
    const text: string = util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true }).decodeToString(bytes);
    const raw: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    if (raw['v'] !== WATCH_PROTOCOL_VERSION || typeof raw['kind'] !== 'string') {
      return null;
    }
    const kind: string = raw['kind'] as string;
    if (kind !== WATCH_PACKET_REQUEST && kind !== WATCH_PACKET_START && kind !== WATCH_PACKET_CHUNK &&
      kind !== WATCH_PACKET_END && kind !== WATCH_PACKET_ACK && kind !== WATCH_PACKET_CLEAR &&
      kind !== WATCH_PACKET_REVOKE && kind !== WATCH_PACKET_NOTIFY &&
      kind !== WATCH_PACKET_PROVISION_START && kind !== WATCH_PACKET_PROVISION_CHUNK &&
      kind !== WATCH_PACKET_PROVISION_END) {
      return null;
    }
    const packet: WatchWirePacket = { v: WATCH_PROTOCOL_VERSION, kind: kind };
    packet.id = typeof raw['id'] === 'string' ? raw['id'] as string : '';
    packet.index = typeof raw['index'] === 'number' ? raw['index'] as number : -1;
    packet.total = typeof raw['total'] === 'number' ? raw['total'] as number : -1;
    packet.data = typeof raw['data'] === 'string' ? raw['data'] as string : '';
    packet.sha = typeof raw['sha'] === 'string' ? raw['sha'] as string : '';
    packet.count = typeof raw['count'] === 'number' ? raw['count'] as number : -1;
    return packet;
  } catch (_error) {
    return null;
  }
}

/** 按 UTF-16 安全边界切片，且不拆开代理对。 */
export function splitWatchPayload(payload: string): string[] {
  if (payload.length === 0) {
    return [''];
  }
  const chunks: string[] = [];
  let start: number = 0;
  while (start < payload.length) {
    let end: number = Math.min(start + WATCH_CHUNK_UNITS, payload.length);
    if (end < payload.length && end > start + 1) {
      const previous: number = payload.charCodeAt(end - 1);
      if (previous >= 0xd800 && previous <= 0xdbff) {
        end--;
      }
    }
    chunks.push(payload.slice(start, end));
    start = end;
  }
  return chunks;
}

/** 移除孤立代理项，防止外部通知破坏 UTF-8 JSON 序列化。 */
export function removeLoneSurrogates(text: string): string {
  let output: string = '';
  let index: number = 0;
  while (index < text.length) {
    const current: number = text.charCodeAt(index);
    if (current >= 0xd800 && current <= 0xdbff) {
      if (index + 1 < text.length) {
        const next: number = text.charCodeAt(index + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          output += text.slice(index, index + 2);
          index += 2;
          continue;
        }
      }
      index++;
      continue;
    }
    if (current >= 0xdc00 && current <= 0xdfff) {
      index++;
      continue;
    }
    output += text.charAt(index);
    index++;
  }
  return output;
}
