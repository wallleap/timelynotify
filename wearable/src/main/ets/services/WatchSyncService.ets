import { bundleManager, common } from '@kit.AbilityKit';
import { wearEngine } from '@kit.WearEngine';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { WatchCacheCipher } from './WatchCacheCipher';
import { WatchCacheStore } from './WatchCacheStore';
import { WatchProvisioningService } from './WatchProvisioningService';
import {
  WatchMessage,
  WatchSnapshot,
  WatchWirePacket,
  WATCH_MAX_MESSAGES,
  WATCH_PACKET_ACK,
  WATCH_PACKET_CHUNK,
  WATCH_PACKET_CLEAR,
  WATCH_PACKET_END,
  WATCH_PACKET_NOTIFY,
  WATCH_PACKET_PROVISION_CHUNK,
  WATCH_PACKET_PROVISION_END,
  WATCH_PACKET_PROVISION_START,
  WATCH_PACKET_REQUEST,
  WATCH_PACKET_REVOKE,
  WATCH_PROTECTED_CACHE,
  WATCH_PACKET_START,
  WATCH_PROTOCOL_VERSION,
  decodeWatchPacket,
  encodeWatchPacket,
  watchHash
} from './WatchSyncProtocol';

const TAG: string = 'WatchSync';
const BUNDLE_NAME: string = 'cn.oicode.timelynotify';
const REQUEST_TIMEOUT_MS: number = 15000;
const MAX_CHUNKS: number = 4096;

/** 手表端连接与快照状态。 */
export enum WatchSyncState {
  NO_DEVICE,
  SYNCING,
  READY,
  OFFLINE,
  UNAVAILABLE,
  ERROR
}

class IncomingTransfer {
  id: string = '';
  total: number = 0;
  chunks: string[] = [];
  received: number = 0;
}

type WatchDataListener = () => void;

/**
 * 手表端同步服务：前台注册接收器并主动请求快照，所有分包到齐并校验成功后才替换缓存。
 * 退出前台后停止通信，已有快照继续从私有文件读取。
 */
export class WatchSyncService {
  private static context: common.Context | null = null;
  private static snapshot: WatchSnapshot = new WatchSnapshot();
  private static loaded: boolean = false;
  private static state: WatchSyncState = WatchSyncState.NO_DEVICE;
  private static running: boolean = false;
  private static generation: number = 0;
  private static deviceId: string = '';
  private static param: wearEngine.P2pAppParam | null = null;
  private static callback: ((message: wearEngine.P2pMessage) => void) | null = null;
  private static transfer: IncomingTransfer | null = null;
  private static requestTimer: number = -1;
  private static requesting: boolean = false;
  // 只有声明安全缓存能力的本次请求可以接收解密数据，撤销后旧包不能恢复内容。
  private static protectedRequestId: string = '';
  private static listener: WatchDataListener | null = null;

  /** 在 Ability 创建阶段初始化私有缓存并恢复上一次完整快照。 */
  static initialize(context: common.Context): void {
    WatchSyncService.context = context;
    WatchCacheStore.initialize(context);
    if (!WatchSyncService.loaded) {
      const cached: WatchSnapshot | null = WatchCacheStore.load();
      WatchSyncService.snapshot = cached === null ? new WatchSnapshot() : cached;
      WatchSyncService.loaded = true;
    }
  }

  /** 页面出现时订阅数据及连接状态变化。 */
  static setListener(listener: WatchDataListener | null): void {
    WatchSyncService.listener = listener;
  }

  /** 独立推送注册或权限状态变化时，只刷新页面状态，不改动通知缓存。 */
  static notifyExternalChange(): void {
    WatchSyncService.publish();
  }

  private static publish(): void {
    if (WatchSyncService.listener !== null) {
      WatchSyncService.listener();
    }
  }

  private static setState(state: WatchSyncState): void {
    WatchSyncService.state = state;
    WatchSyncService.publish();
  }

  /** 返回当前完整快照；不会向调用方交付半包或过期内容。 */
  static getSnapshot(): WatchSnapshot {
    const now: number = Date.now();
    const current: WatchMessage[] = [];
    for (let index: number = 0; index < WatchSyncService.snapshot.messages.length; index++) {
      if (!WatchSyncService.snapshot.messages[index].isExpired(now)) {
        current.push(WatchSyncService.snapshot.messages[index]);
      }
    }
    const result: WatchSnapshot = new WatchSnapshot();
    result.snapshotId = WatchSyncService.snapshot.snapshotId;
    result.generatedAt = WatchSyncService.snapshot.generatedAt;
    result.messages = current;
    return result;
  }

  /** 当前连接或错误状态，空数据是否展示由页面结合快照判断。 */
  static getState(): WatchSyncState {
    return WatchSyncService.state;
  }

  /** 根据稳定消息标识查找详情，过期消息视为不存在。 */
  static findMessage(id: string): WatchMessage | null {
    const snapshot: WatchSnapshot = WatchSyncService.getSnapshot();
    for (let index: number = 0; index < snapshot.messages.length; index++) {
      if (snapshot.messages[index].id === id) {
        return snapshot.messages[index];
      }
    }
    return null;
  }

  /**
   * 合并独立推送点击带来的消息。手机同步得到的可读加密副本优先，
   * 迟到的加密占位不能覆盖已经由用户授权解密的正文。
   */
  static mergeDeliveredMessage(incoming: WatchMessage): WatchMessage {
    const current: WatchSnapshot = WatchSyncService.getSnapshot();
    let replaced: boolean = false;
    let retained: WatchMessage | null = null;
    for (let index: number = 0; index < current.messages.length; index++) {
      const existing: WatchMessage = current.messages[index];
      if (existing.id !== incoming.id) {
        continue;
      }
      if (existing.readable && incoming.isEncrypted && !incoming.readable) {
        retained = existing;
        replaced = true;
      } else {
        current.messages[index] = incoming;
        retained = incoming;
        replaced = true;
      }
      break;
    }
    if (!replaced) {
      current.messages.push(incoming);
      retained = incoming;
    }
    current.messages = WatchSyncService.sortAndLimit(current.messages);
    current.snapshotId = util.generateRandomUUID();
    current.generatedAt = Math.max(current.generatedAt, incoming.timestamp);
    WatchSyncService.snapshot = current;
    WatchCacheStore.save(current);
    WatchSyncService.publish();
    return retained === null ? incoming : retained;
  }

  /** 将手机完整快照与手机离线期间直接点击得到的消息合并，同身份由手机版本覆盖。 */
  private static mergeSnapshot(incoming: WatchSnapshot): WatchSnapshot {
    const existing: WatchMessage[] = WatchSyncService.getSnapshot().messages;
    const byId: Record<string, WatchMessage> = {};
    for (let index: number = 0; index < existing.length; index++) {
      byId[existing[index].id] = existing[index];
    }
    const merged: WatchMessage[] = [];
    const incomingIds: Record<string, boolean> = {};
    for (let index: number = 0; index < incoming.messages.length; index++) {
      const next: WatchMessage = incoming.messages[index];
      incomingIds[next.id] = true;
      const previous: WatchMessage | undefined = byId[next.id];
      if (previous !== undefined && previous.readable && next.isEncrypted && !next.readable) {
        merged.push(previous);
      } else {
        merged.push(next);
      }
    }
    for (let index: number = 0; index < existing.length; index++) {
      const previous: WatchMessage = existing[index];
      if (incomingIds[previous.id] !== true && previous.directDelivery) {
        merged.push(previous);
      }
    }
    const result: WatchSnapshot = new WatchSnapshot();
    result.snapshotId = incoming.snapshotId;
    result.generatedAt = incoming.generatedAt;
    result.messages = WatchSyncService.sortAndLimit(merged);
    return result;
  }

  /** 通知统一按时间倒序、同时间按稳定 ID 排序，并限制本机缓存条目数。 */
  private static sortAndLimit(messages: WatchMessage[]): WatchMessage[] {
    messages.sort((left: WatchMessage, right: WatchMessage): number => {
      if (left.timestamp !== right.timestamp) {
        return right.timestamp - left.timestamp;
      }
      return left.id.localeCompare(right.id);
    });
    return messages.slice(0, WATCH_MAX_MESSAGES);
  }

  /** 手表回到前台时注册接收器并请求最新快照。 */
  static async resume(): Promise<void> {
    const context: common.Context | null = WatchSyncService.context;
    if (context === null) {
      return;
    }
    if (!canIUse('SystemCapability.Health.WearEngine')) {
      WatchSyncService.setState(WatchSyncState.UNAVAILABLE);
      return;
    }
    WatchSyncService.running = true;
    const generation: number = ++WatchSyncService.generation;
    await WatchSyncService.unregister();
    if (generation !== WatchSyncService.generation || !WatchSyncService.running) {
      return;
    }
    try {
      const deviceClient: wearEngine.DeviceClient = wearEngine.getDeviceClient(context);
      const devices: wearEngine.Device[] = await deviceClient.getConnectedDevices();
      // 手表侧该接口返回已连接的手机侧对端，直接选择首个可用对端。
      const phone: wearEngine.Device | null = devices.length > 0 ? devices[0] : null;
      if (phone === null) {
        if (generation === WatchSyncService.generation) {
          WatchSyncService.setState(WatchSyncState.NO_DEVICE);
        }
        return;
      }
      const fingerprint: string = await WatchSyncService.readAppFingerprint();
      if (fingerprint.length === 0) {
        if (generation === WatchSyncService.generation) {
          WatchSyncService.setState(WatchSyncState.UNAVAILABLE);
        }
        return;
      }
      const param: wearEngine.P2pAppParam = {
        remoteApp: { bundleName: BUNDLE_NAME, fingerprint: fingerprint },
        transformLocalAppInfo: false
      };
      const callback: (message: wearEngine.P2pMessage) => void =
        (message: wearEngine.P2pMessage): void => {
          WatchSyncService.onMessage(message, generation);
        };
      const p2pClient: wearEngine.P2pClient = wearEngine.getP2pClient(context);
      await p2pClient.registerMessageReceiver(phone.randomId, param, callback);
      if (generation !== WatchSyncService.generation || !WatchSyncService.running) {
        await p2pClient.unregisterMessageReceiver(phone.randomId, param, callback);
        return;
      }
      WatchSyncService.deviceId = phone.randomId;
      WatchSyncService.param = param;
      WatchSyncService.callback = callback;
      await WatchSyncService.requestSnapshot(phone.randomId, param, generation);
    } catch (error) {
      if (generation === WatchSyncService.generation) {
        const err: BusinessError = error as BusinessError;
        hilog.warn(0x0000, TAG, '连接手机失败 code=%{public}d msg=%{public}s', err.code, err.message);
        WatchSyncService.setState(err.code === 1008500004 || err.code === 801
          ? WatchSyncState.UNAVAILABLE : WatchSyncState.NO_DEVICE);
      }
    }
  }

  /** 离开前台立即注销回调、取消超时器并丢弃未完成传输。 */
  static pause(): void {
    WatchSyncService.running = false;
    WatchSyncService.generation++;
    WatchSyncService.clearTimer();
    WatchSyncService.requesting = false;
    WatchSyncService.protectedRequestId = '';
    WatchSyncService.transfer = null;
    WatchSyncService.unregister().catch(() => undefined);
  }

  /** 清除本机缓存；仅影响手表副本，不删除手机或服务器通知。 */
  static clearCache(): void {
    WatchSyncService.clearTimer();
    WatchSyncService.transfer = null;
    WatchSyncService.requesting = false;
    WatchSyncService.protectedRequestId = '';
    WatchCacheStore.clear();
    WatchSyncService.snapshot = new WatchSnapshot();
    WatchSyncService.setState(WatchSyncState.OFFLINE);
  }

  /** 收到撤销先失效旧请求并刷新可见页，再等待新的占位快照。普通通知继续离线可读。 */
  private static revokeContent(): void {
    WatchSyncService.protectedRequestId = '';
    WatchSyncService.transfer = null;
    const current = WatchSyncService.getSnapshot();
    if (!WatchSyncService.snapshot.messages.some((message: WatchMessage) => message.readable)) {
      WatchCacheStore.discardProtected();
      return;
    }
    current.messages = current.messages.filter((message: WatchMessage) => !message.readable);
    WatchSyncService.snapshot = current;
    WatchCacheStore.clear();
    if (current.messages.length > 0) {
      WatchCacheStore.save(current);
    }
    WatchSyncService.publish();
  }

  /** 用户下拉或点击刷新时重新请求，若已不在前台则保持本地缓存。 */
  static async refresh(): Promise<void> {
    if (!WatchSyncService.running || WatchSyncService.deviceId.length === 0 || WatchSyncService.param === null) {
      if (WatchSyncService.context !== null) {
        await WatchSyncService.resume();
      }
      return;
    }
    await WatchSyncService.requestSnapshot(WatchSyncService.deviceId, WatchSyncService.param,
      WatchSyncService.generation);
  }

  private static async readAppFingerprint(): Promise<string> {
    const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_SIGNATURE_INFO);
    const fingerprint: string = info.signatureInfo ? info.signatureInfo.fingerprint : '';
    return fingerprint.replace(/:/g, '').toLowerCase();
  }

  private static async unregister(): Promise<void> {
    const context: common.Context | null = WatchSyncService.context;
    const deviceId: string = WatchSyncService.deviceId;
    const param: wearEngine.P2pAppParam | null = WatchSyncService.param;
    const callback: ((message: wearEngine.P2pMessage) => void) | null = WatchSyncService.callback;
    WatchSyncService.deviceId = '';
    WatchSyncService.param = null;
    WatchSyncService.callback = null;
    if (context === null || deviceId.length === 0 || param === null || callback === null) {
      return;
    }
    try {
      await wearEngine.getP2pClient(context).unregisterMessageReceiver(deviceId, param, callback);
    } catch (_error) {
    }
  }

  private static clearTimer(): void {
    if (WatchSyncService.requestTimer >= 0) {
      clearTimeout(WatchSyncService.requestTimer);
      WatchSyncService.requestTimer = -1;
    }
  }

  private static async send(packet: WatchWirePacket, deviceId: string, param: wearEngine.P2pAppParam): Promise<void> {
    const context: common.Context | null = WatchSyncService.context;
    if (context === null) {
      throw new Error('context unavailable');
    }
    const result: wearEngine.P2pResult = await wearEngine.getP2pClient(context).sendMessage(deviceId, param,
      { content: encodeWatchPacket(packet) });
    if (result.code !== undefined && result.code !== wearEngine.P2pResultCode.COMMUNICATION_SUCCESS) {
      throw new Error(`p2p result ${result.code}`);
    }
  }

  private static async requestSnapshot(deviceId: string, param: wearEngine.P2pAppParam,
    generation: number): Promise<void> {
    if (WatchSyncService.requesting || generation !== WatchSyncService.generation) {
      return;
    }
    WatchSyncService.requesting = true;
    WatchSyncService.clearTimer();
    WatchSyncService.setState(WatchSyncState.SYNCING);
    try {
      const id = util.generateRandomUUID();
      const secure = WatchCacheCipher.available();
      WatchSyncService.protectedRequestId = secure ? id : '';
      await WatchSyncService.send(
        { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_REQUEST, id: id,
          data: secure ? WATCH_PROTECTED_CACHE : '' }, deviceId, param);
      if (generation === WatchSyncService.generation && WatchSyncService.requesting &&
        WatchSyncService.transfer === null) {
        WatchSyncService.requestTimer = setTimeout(() => {
          WatchSyncService.requestTimer = -1;
          if (generation === WatchSyncService.generation && WatchSyncService.running &&
            WatchSyncService.transfer === null) {
            WatchSyncService.requesting = false;
            WatchSyncService.setState(WatchSyncState.OFFLINE);
          }
        }, REQUEST_TIMEOUT_MS);
      }
    } catch (error) {
      WatchSyncService.requesting = false;
      if (generation === WatchSyncService.generation) {
        const err: BusinessError = error as BusinessError;
        WatchSyncService.setState(err.code === 1008500004 ? WatchSyncState.UNAVAILABLE :
          WatchSyncState.NO_DEVICE);
      }
    }
  }

  private static onMessage(message: wearEngine.P2pMessage, generation: number): void {
    if (generation !== WatchSyncService.generation || !WatchSyncService.running) {
      return;
    }
    const packet: WatchWirePacket | null = decodeWatchPacket(message.content);
    if (packet === null) {
      return;
    }
    if (packet.kind === WATCH_PACKET_NOTIFY) {
      const deviceId: string = WatchSyncService.deviceId;
      const param: wearEngine.P2pAppParam | null = WatchSyncService.param;
      WatchSyncService.clearTimer();
      WatchSyncService.transfer = null;
      WatchSyncService.requesting = false;
      if (deviceId.length > 0 && param !== null) {
        WatchSyncService.requestSnapshot(deviceId, param, generation).catch(() => undefined);
      }
      return;
    }
    if (packet.kind === WATCH_PACKET_REVOKE) {
      if (packet.id && packet.id !== WatchSyncService.protectedRequestId) {
        return;
      }
      if (!packet.id) {
        WatchSyncService.clearTimer();
        WatchSyncService.requesting = false;
      }
      WatchSyncService.revokeContent();
      if (!packet.id) {
        WatchSyncService.setState(WatchSyncState.OFFLINE);
      }
      return;
    }
    if (packet.kind === WATCH_PACKET_CLEAR) {
      WatchSyncService.clearCache();
      WatchProvisioningService.disable();
      return;
    }
    if (packet.kind === WATCH_PACKET_PROVISION_START ||
      packet.kind === WATCH_PACKET_PROVISION_CHUNK ||
      packet.kind === WATCH_PACKET_PROVISION_END) {
      WatchProvisioningService.onPacket(packet);
      return;
    }
    if (packet.kind === WATCH_PACKET_START) {
      WatchSyncService.beginTransfer(packet, generation);
      return;
    }
    if (packet.kind === WATCH_PACKET_CHUNK) {
      WatchSyncService.appendChunk(packet, generation);
      return;
    }
    if (packet.kind === WATCH_PACKET_END) {
      WatchSyncService.finishTransfer(packet, generation).catch(() => undefined);
    }
  }

  private static beginTransfer(packet: WatchWirePacket, generation: number): void {
    const id: string = packet.id === undefined ? '' : packet.id;
    const total: number = packet.total === undefined ? 0 : packet.total;
    if (id.length === 0 || total < 1 || total > MAX_CHUNKS ||
      !Number.isInteger(total)) {
      WatchSyncService.transfer = null;
      WatchSyncService.requesting = false;
      WatchSyncService.clearTimer();
      WatchSyncService.setState(WatchSyncState.ERROR);
      return;
    }
    const transfer: IncomingTransfer = new IncomingTransfer();
    transfer.id = id;
    transfer.total = total;
    for (let index: number = 0; index < total; index++) {
      transfer.chunks.push('');
    }
    WatchSyncService.transfer = transfer;
    WatchSyncService.clearTimer();
    WatchSyncService.setState(WatchSyncState.SYNCING);
    WatchSyncService.armTransferTimeout(generation);
  }

  private static appendChunk(packet: WatchWirePacket, generation: number): void {
    const transfer: IncomingTransfer | null = WatchSyncService.transfer;
    if (transfer === null || packet.id !== transfer.id || packet.index === undefined ||
      packet.index < 0 || packet.index >= transfer.total || packet.total !== transfer.total ||
      packet.data === undefined || packet.data.length === 0) {
      WatchSyncService.transfer = null;
      WatchSyncService.requesting = false;
      WatchSyncService.clearTimer();
      WatchSyncService.setState(WatchSyncState.ERROR);
      return;
    }
    if (transfer.chunks[packet.index].length > 0) {
      if (transfer.chunks[packet.index] !== packet.data) {
        WatchSyncService.transfer = null;
        WatchSyncService.requesting = false;
        WatchSyncService.clearTimer();
        WatchSyncService.setState(WatchSyncState.ERROR);
      }
      return;
    }
    transfer.chunks[packet.index] = packet.data;
    transfer.received++;
    WatchSyncService.armTransferTimeout(generation);
  }

  /** 分包长时间无进展时退出同步态，保留上一份完整缓存并允许用户重试。 */
  private static armTransferTimeout(generation: number): void {
    WatchSyncService.clearTimer();
    WatchSyncService.requestTimer = setTimeout(() => {
      WatchSyncService.requestTimer = -1;
      if (generation === WatchSyncService.generation && WatchSyncService.running &&
        WatchSyncService.transfer !== null) {
        WatchSyncService.transfer = null;
        WatchSyncService.requesting = false;
        WatchSyncService.setState(WatchSyncState.ERROR);
      }
    }, REQUEST_TIMEOUT_MS);
  }

  private static async finishTransfer(packet: WatchWirePacket, generation: number): Promise<void> {
    const transfer: IncomingTransfer | null = WatchSyncService.transfer;
    const deviceId: string = WatchSyncService.deviceId;
    const param: wearEngine.P2pAppParam | null = WatchSyncService.param;
    let accepted: boolean = false;
    if (transfer !== null && packet.id === transfer.id && packet.total === transfer.total &&
      transfer.received === transfer.total && packet.sha !== undefined && packet.sha.length > 0 &&
      packet.count !== undefined && packet.count >= 0 && packet.count <= WATCH_MAX_MESSAGES) {
      const payload: string = transfer.chunks.join('');
      if (watchHash(payload) === packet.sha) {
        const snapshot: WatchSnapshot | null = WatchSyncService.parseSnapshot(payload, packet.count);
        const authorized = WatchSyncService.requesting && WatchSyncService.protectedRequestId.length > 0 &&
          WatchSyncService.protectedRequestId === transfer.id;
        if (snapshot !== null && (authorized || !snapshot.messages.some((item: WatchMessage) => item.readable))) {
          const merged: WatchSnapshot = WatchSyncService.mergeSnapshot(snapshot);
          if (WatchCacheStore.save(merged)) {
            WatchSyncService.snapshot = merged;
            WatchSyncService.publish();
            accepted = true;
          }
        }
      }
    }
    WatchSyncService.transfer = null;
    WatchSyncService.requesting = false;
    WatchSyncService.protectedRequestId = '';
    WatchSyncService.clearTimer();
    if (deviceId.length > 0 && param !== null && generation === WatchSyncService.generation) {
      try {
        await WatchSyncService.send(
          { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_ACK, id: packet.id, count: accepted ? 1 : 0 },
          deviceId, param);
      } catch (_error) {
      }
    }
    if (generation === WatchSyncService.generation) {
      WatchSyncService.setState(accepted ? WatchSyncState.READY : WatchSyncState.ERROR);
    }
  }

  /** 先按手机发送的原始条数校验完整性，再过滤传输期间到期或重复的通知。 */
  private static parseSnapshot(payload: string, expectedCount: number): WatchSnapshot | null {
    try {
      const raw: Record<string, Object> = JSON.parse(payload) as Record<string, Object>;
      const snapshot: WatchSnapshot | null = WatchSnapshot.fromRaw(raw);
      if (snapshot === null || snapshot.messages.length !== expectedCount ||
        snapshot.messages.length > WATCH_MAX_MESSAGES) {
        return null;
      }
      const now: number = Date.now();
      const ids: Record<string, boolean> = {};
      const valid: WatchMessage[] = [];
      for (let index: number = 0; index < snapshot.messages.length; index++) {
        const message: WatchMessage = snapshot.messages[index];
        if (message.isExpired(now) || ids[message.id] === true) {
          continue;
        }
        ids[message.id] = true;
        valid.push(message);
      }
      snapshot.messages = valid;
      return snapshot;
    } catch (_error) {
      return null;
    }
  }
}
