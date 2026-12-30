import { common } from '@kit.AbilityKit';
import { WatchProvisionStore } from './WatchProvisionStore';
import {
  WatchProvisionEntry,
  WatchProvisioning,
  WatchWirePacket,
  WATCH_MAX_PROVISIONS,
  WATCH_PACKET_PROVISION_CHUNK,
  WATCH_PACKET_PROVISION_END,
  WATCH_PACKET_PROVISION_START,
  WATCH_DEFAULT_REGISTRATION_ATTEMPTING,
  WATCH_DEFAULT_REGISTRATION_FAILED,
  WATCH_DEFAULT_REGISTRATION_PENDING,
  WATCH_DEFAULT_REGISTRATION_REGISTERED,
  watchHash
} from './WatchSyncProtocol';

const MAX_CHUNKS: number = 4096;

type ProvisionListener = () => void;

/** 正在接收的一份配置分包；未通过总数与哈希校验前不替换现有配置。 */
class IncomingProvision {
  id: string = '';
  total: number = 0;
  chunks: string[] = [];
  received: number = 0;
}

/** 手表端配置生命周期：装配式接收手机配置、加密落盘并通知推送服务更新绑定。 */
export class WatchProvisioningService {
  private static current: WatchProvisioning = new WatchProvisioning();
  private static loaded: boolean = false;
  private static transfer: IncomingProvision | null = null;
  private static listener: ProvisionListener | null = null;

  /** 恢复上次加密保存的配置；配置损坏时按未配置处理。 */
  static initialize(context: common.Context): void {
    WatchProvisionStore.initialize(context);
    if (!WatchProvisioningService.loaded) {
      const stored: WatchProvisioning | null = WatchProvisionStore.load();
      WatchProvisioningService.current = stored === null ? new WatchProvisioning() : stored;
      WatchProvisioningService.loaded = true;
    }
  }

  /** 推送服务订阅配置变化；同一时刻只保留一个内部监听者。 */
  static setListener(listener: ProvisionListener | null): void {
    WatchProvisioningService.listener = listener;
  }

  private static publish(): void {
    if (WatchProvisioningService.listener !== null) {
      WatchProvisioningService.listener();
    }
  }

  /** 复制当前配置骨架；手机来源数组沿用引用，便于推送服务识别中途替换。 */
  private static copyCurrent(current: WatchProvisioning): WatchProvisioning {
    const next: WatchProvisioning = new WatchProvisioning();
    next.version = current.version;
    next.entries = current.entries;
    next.disabled = current.disabled;
    next.defaultRegistrationState = current.defaultRegistrationState;
    next.defaultEntry = current.defaultEntry;
    return next;
  }

  /** 原子保存后再切换内存配置并通知订阅者，写盘失败时保持原状态。 */
  private static commit(next: WatchProvisioning): boolean {
    if (!WatchProvisionStore.save(next)) {
      return false;
    }
    WatchProvisioningService.current = next;
    WatchProvisioningService.publish();
    return true;
  }

  /** 返回当前完整配置；调用方不得修改返回对象。 */
  static getCurrent(): WatchProvisioning {
    return WatchProvisioningService.current;
  }

  /** 根据推送点击中的不透明来源标识查找配置的名称。 */
  static sourceName(sourceId: string): string {
    const entries: WatchProvisionEntry[] = WatchProvisioningService.current.entries;
    for (let index: number = 0; index < entries.length; index++) {
      if (entries[index].sourceId() === sourceId && entries[index].sourceName.length > 0) {
        return entries[index].sourceName;
      }
    }
    const defaultEntry: WatchProvisionEntry | null = WatchProvisioningService.current.defaultEntry;
    if (defaultEntry !== null && defaultEntry.sourceId() === sourceId &&
      defaultEntry.sourceName.length > 0) {
      return defaultEntry.sourceName;
    }
    return '';
  }

  /** 返回默认服务器注册成功后可供用户复制的推送地址；尚未注册时为空串。 */
  static defaultLink(): string {
    const entry: WatchProvisionEntry | null = WatchProvisioningService.current.defaultEntry;
    if (entry === null || entry.baseURL.length === 0 || entry.deviceKey.length === 0) {
      return '';
    }
    return `${entry.baseURL}/${entry.deviceKey}`;
  }

  /** 持久化首次自动注册尝试；失败或崩溃后只有用户主动重试才能再次发起。 */
  static beginDefaultRegistration(allowRetry: boolean = false): boolean {
    const current: WatchProvisioning = WatchProvisioningService.current;
    if (current.defaultEntry !== null ||
      current.defaultRegistrationState === WATCH_DEFAULT_REGISTRATION_REGISTERED) {
      return false;
    }
    const retryable: boolean = current.defaultRegistrationState === WATCH_DEFAULT_REGISTRATION_FAILED ||
      current.defaultRegistrationState === WATCH_DEFAULT_REGISTRATION_ATTEMPTING;
    if (current.defaultRegistrationState !== WATCH_DEFAULT_REGISTRATION_PENDING &&
      !(allowRetry && retryable)) {
      return false;
    }
    const next: WatchProvisioning = WatchProvisioningService.copyCurrent(current);
    next.defaultRegistrationState = WATCH_DEFAULT_REGISTRATION_ATTEMPTING;
    return WatchProvisioningService.commit(next);
  }

  /** 记录首次自动注册失败，后续普通启动不得静默创建新的 device_key。 */
  static markDefaultRegistrationFailed(): boolean {
    const current: WatchProvisioning = WatchProvisioningService.current;
    if (current.defaultRegistrationState !== WATCH_DEFAULT_REGISTRATION_ATTEMPTING) {
      return false;
    }
    const next: WatchProvisioning = WatchProvisioningService.copyCurrent(current);
    next.defaultRegistrationState = WATCH_DEFAULT_REGISTRATION_FAILED;
    return WatchProvisioningService.commit(next);
  }

  /** 校验并保存默认服务器返回的 device_key，同时生成稳定的默认推送入口。 */
  static completeDefaultRegistration(baseURL: string, deviceKey: string, sourceName: string): boolean {
    const current: WatchProvisioning = WatchProvisioningService.current;
    if (current.defaultRegistrationState !== WATCH_DEFAULT_REGISTRATION_ATTEMPTING) {
      return false;
    }
    let normalizedURL: string = baseURL.trim();
    while (normalizedURL.endsWith('/')) {
      normalizedURL = normalizedURL.slice(0, -1);
    }
    const raw: Record<string, Object> = {};
    raw['baseURL'] = normalizedURL;
    raw['deviceKey'] = deviceKey.trim();
    raw['sourceName'] = sourceName;
    const entry: WatchProvisionEntry | null = WatchProvisionEntry.fromRaw(raw);
    if (entry === null || entry.deviceKey.length === 0) {
      return false;
    }
    const next: WatchProvisioning = WatchProvisioningService.copyCurrent(current);
    next.defaultEntry = entry;
    next.defaultRegistrationState = WATCH_DEFAULT_REGISTRATION_REGISTERED;
    return WatchProvisioningService.commit(next);
  }

  /** 接收手机发来的配置分包；只有完整校验通过后才原子替换旧配置。 */
  static onPacket(packet: WatchWirePacket): void {
    if (packet.kind === WATCH_PACKET_PROVISION_START) {
      WatchProvisioningService.begin(packet);
      return;
    }
    if (packet.kind === WATCH_PACKET_PROVISION_CHUNK) {
      WatchProvisioningService.append(packet);
      return;
    }
    if (packet.kind === WATCH_PACKET_PROVISION_END) {
      WatchProvisioningService.finish(packet);
    }
  }

  private static begin(packet: WatchWirePacket): void {
    const id: string = packet.id === undefined ? '' : packet.id;
    const total: number = packet.total === undefined ? 0 : packet.total;
    if (id.length === 0 || total < 1 || total > MAX_CHUNKS || !Number.isInteger(total)) {
      WatchProvisioningService.transfer = null;
      return;
    }
    const transfer: IncomingProvision = new IncomingProvision();
    transfer.id = id;
    transfer.total = total;
    for (let index: number = 0; index < total; index++) {
      transfer.chunks.push('');
    }
    WatchProvisioningService.transfer = transfer;
  }

  private static append(packet: WatchWirePacket): void {
    const transfer: IncomingProvision | null = WatchProvisioningService.transfer;
    if (transfer === null || packet.id !== transfer.id || packet.index === undefined ||
      packet.index < 0 || packet.index >= transfer.total || packet.total !== transfer.total ||
      packet.data === undefined || packet.data.length === 0) {
      WatchProvisioningService.transfer = null;
      return;
    }
    if (transfer.chunks[packet.index].length > 0) {
      if (transfer.chunks[packet.index] !== packet.data) {
        WatchProvisioningService.transfer = null;
      }
      return;
    }
    transfer.chunks[packet.index] = packet.data;
    transfer.received++;
  }

  private static finish(packet: WatchWirePacket): void {
    const transfer: IncomingProvision | null = WatchProvisioningService.transfer;
    WatchProvisioningService.transfer = null;
    if (transfer === null || packet.id !== transfer.id || packet.total !== transfer.total ||
      packet.sha === undefined || packet.sha.length === 0 || packet.count === undefined ||
      packet.count < 0 || packet.count > WATCH_MAX_PROVISIONS ||
      transfer.received !== transfer.total) {
      return;
    }
    const payload: string = transfer.chunks.join('');
    if (watchHash(payload) !== packet.sha) {
      return;
    }
    try {
      const raw: Record<string, Object> = JSON.parse(payload) as Record<string, Object>;
      const provisioning: WatchProvisioning | null = WatchProvisioning.fromRaw(raw);
      if (provisioning === null || provisioning.entries.length !== packet.count) {
        return;
      }
      // 手机只管理自己的来源；手表的一次性默认注册状态与入口必须原样保留。
      provisioning.defaultRegistrationState =
        WatchProvisioningService.current.defaultRegistrationState;
      provisioning.defaultEntry = WatchProvisioningService.current.defaultEntry;
      if (!WatchProvisionStore.save(provisioning)) {
        return;
      }
      WatchProvisioningService.current = provisioning;
      WatchProvisioningService.publish();
    } catch (_error) {
      // 损坏或伪造的配置不覆盖当前可用配置。
    }
  }

  /** 手机关闭手表同步时先持久化 disabled，待全部解绑成功后再清除配置。 */
  static disable(): boolean {
    const next: WatchProvisioning =
      WatchProvisioningService.copyCurrent(WatchProvisioningService.current);
    next.disabled = true;
    return WatchProvisioningService.commit(next);
  }

  /** 手机管理的来源全部解绑后仅移除这些来源，保留手表自己的默认注册入口。 */
  static clearPhoneEntries(): boolean {
    const current: WatchProvisioning = WatchProvisioningService.current;
    if (current.entries.length === 0 && !current.disabled) {
      return true;
    }
    const next: WatchProvisioning = WatchProvisioningService.copyCurrent(current);
    next.entries = [];
    next.disabled = false;
    return WatchProvisioningService.commit(next);
  }

  /** 服务端解绑完成后删除本机凭证；后续不会继续独立接收推送。 */
  static clear(): void {
    WatchProvisionStore.clear();
    WatchProvisioningService.current = new WatchProvisioning();
    WatchProvisioningService.transfer = null;
    WatchProvisioningService.publish();
  }
}
