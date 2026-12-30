import { bundleManager, common } from '@kit.AbilityKit';
import { wearEngine } from '@kit.WearEngine';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppContextStore } from '../common/AppContextStore';
import { DOMAIN } from '../common/Constant';
import { NotifyMessage } from '../model/NotifyMessage';
import { ServerEntry } from '../model/ServerEntry';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { originalDeviceKey } from '../utils/NotifyIdentity';
import { MessageCacheStore } from './MessageCacheStore';
import { ServerManager } from './ServerManager';
import { parseNotifyTextSegments, NOTIFY_SEGMENT_CODE } from '../components/notify/NotifyViewTypes';
import {
  collapseWatchWhitespace,
  markdownToWatchText,
  truncateWatchText
} from './WatchContentFormatter';
import {
  WatchMessage,
  WatchProvisionEntry,
  WatchProvisioning,
  WatchSnapshot,
  WatchWirePacket,
  WATCH_MAX_BODY_CHARS,
  WATCH_MAX_MESSAGES,
  WATCH_MAX_PROVISIONS,
  WATCH_MAX_SOURCE_NAME,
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
  removeLoneSurrogates,
  splitWatchPayload,
  watchHash,
  watchMessageId,
  watchSourceId
} from './WatchSyncProtocol';

const TAG: string = 'WatchSync';
const BUNDLE_NAME: string = 'cn.oicode.timelynotify';
const TITLE_LIMIT: number = 160;
const SUBTITLE_LIMIT: number = 240;
const SEND_INTERVAL_MS: number = 16;

/** 手机端同步状态，供设置卡片展示；不代表手表一定已成功接收。 */
export enum WatchSyncState {
  DISABLED,
  LOADING,
  NO_DEVICE,
  NO_APP,
  READY,
  SENDING,
  ERROR
}

/** 已配对且可作为同步目标的手表选项。 */
export class WatchDeviceOption {
  randomId: string = '';
  name: string = '';
}

/** 当前同步状态与目标名称。 */
export class WatchSyncStatus {
  state: WatchSyncState = WatchSyncState.DISABLED;
  deviceName: string = '';
  contentEnabled: boolean = false;
  deviceId: string = '';
}

/** 授权只认设备 ID，断连时保留待清理目标，下次前台重试。 */
class WatchContentPolicy {
  granted: string = '';
  pending: string[] = [];
}

type WatchStatusListener = (status: WatchSyncStatus) => void;

function wait(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => resolve(), ms);
  });
}

/**
 * 手机伴侣同步服务。仅在手机前台、用户明确开启且选定目标后注册 P2P 接收器；
 * 手表主动请求时返回一份脱敏且不含鉴权凭据的只读快照。
 */
export class WatchSyncService {
  private static enabled: boolean = false;
  private static policy: WatchContentPolicy = new WatchContentPolicy();
  private static savingPolicy: boolean = false;
  private static policyRevision: number = 0;
  private static targetId: string = '';
  private static targetName: string = '';
  private static state: WatchSyncState = WatchSyncState.DISABLED;
  private static running: boolean = false;
  private static loading: Promise<void> | null = null;
  private static generation: number = 0;
  private static lifecycleGeneration: number = 0;
  private static busy: boolean = false;
  private static pendingNotify: boolean = false;
  private static appFingerprint: string = '';
  private static receiverDeviceId: string = '';
  private static receiverParam: wearEngine.P2pAppParam | null = null;
  private static receiverCallback: ((message: wearEngine.P2pMessage) => void) | null = null;
  private static listener: WatchStatusListener | null = null;

  /** 读取持久化设置；并发调用共享同一次恢复，避免未加载就启用。 */
  static async ensureLoaded(): Promise<void> {
    if (WatchSyncService.loading === null) {
      WatchSyncService.loading = WatchSyncService.loadSettings();
    }
    await WatchSyncService.loading;
  }

  private static async loadSettings(): Promise<void> {
    WatchSyncService.enabled =
      await PreferencesUtil.getString(null, PreferencesUtil.KEY_WATCH_SYNC_ENABLED, 'false') === 'true';
    WatchSyncService.targetId = await PreferencesUtil.getString(null, PreferencesUtil.KEY_WATCH_TARGET_ID, '');
    WatchSyncService.targetName = await PreferencesUtil.getString(null, PreferencesUtil.KEY_WATCH_TARGET_NAME, '');
    const saved = await PreferencesUtil.getString(null, PreferencesUtil.KEY_WATCH_CONTENT_POLICY, '');
    if (saved.length > 0) {
      try {
        const raw = JSON.parse(saved) as WatchContentPolicy;
        if (Array.isArray(raw.pending)) {
          WatchSyncService.policy.pending = raw.pending.filter((id: string) => typeof id === 'string' && id.length > 0);
        }
        if (WatchSyncService.enabled && raw.granted === WatchSyncService.targetId &&
          !WatchSyncService.policy.pending.includes(raw.granted)) {
          WatchSyncService.policy.granted = raw.granted;
        }
      } catch (_error) {
        // 损坏或缺失的授权不能放行解密内容。
      }
    }
    WatchSyncService.state = WatchSyncService.enabled ? WatchSyncState.LOADING : WatchSyncState.DISABLED;
  }

  /** 订阅设置卡片状态变化；组件离页时必须解除。 */
  static setListener(listener: WatchStatusListener | null): void {
    WatchSyncService.listener = listener;
  }

  private static currentStatus(): WatchSyncStatus {
    const status: WatchSyncStatus = new WatchSyncStatus();
    status.state = WatchSyncService.state;
    status.deviceName = WatchSyncService.targetName;
    status.deviceId = WatchSyncService.targetId;
    status.contentEnabled = WatchSyncService.allowsContent(WatchSyncService.targetId);
    return status;
  }

  private static publish(): void {
    if (WatchSyncService.listener !== null) {
      WatchSyncService.listener(WatchSyncService.currentStatus());
    }
  }

  private static setState(state: WatchSyncState): void {
    WatchSyncService.state = state;
    WatchSyncService.publish();
  }

  /** 返回当前设置与运行状态。 */
  static async getStatus(): Promise<WatchSyncStatus> {
    await WatchSyncService.ensureLoaded();
    return WatchSyncService.currentStatus();
  }

  /** 同名重配、切换目标或未保存的授权均不得用于发送。 */
  private static allowsContent(deviceId: string): boolean {
    return WatchSyncService.enabled && deviceId.length > 0 && deviceId === WatchSyncService.targetId &&
      deviceId === WatchSyncService.policy.granted;
  }

  /** 保存失败时补写旧值，避免其它偏好 flush 把未确认的授权一并持久化。 */
  private static async savePolicy(next: WatchContentPolicy): Promise<boolean> {
    if (WatchSyncService.savingPolicy) {
      return false;
    }
    WatchSyncService.savingPolicy = true;
    try {
      const key = PreferencesUtil.KEY_WATCH_CONTENT_POLICY;
      if (!(await PreferencesUtil.putString(null, key, JSON.stringify(next)))) {
        await PreferencesUtil.putString(null, key, JSON.stringify(WatchSyncService.policy));
        return false;
      }
      WatchSyncService.policy = next;
      return true;
    } finally {
      WatchSyncService.savingPolicy = false;
    }
  }

  /** 确认框绑定打开时的目标。变更授权使正在构建或分包发送的旧快照立即失效。 */
  static async setContentEnabled(enabled: boolean, deviceId: string): Promise<boolean> {
    await WatchSyncService.ensureLoaded();
    if (!WatchSyncService.enabled || !deviceId || deviceId !== WatchSyncService.targetId ||
      WatchSyncService.savingPolicy) {
      return false;
    }
    if (enabled === WatchSyncService.allowsContent(deviceId)) {
      return true;
    }
    const next = new WatchContentPolicy();
    next.granted = enabled ? deviceId : '';
    next.pending = WatchSyncService.policy.pending.filter((id: string) => id !== deviceId);
    if (!enabled) {
      next.pending.push(deviceId);
    }
    if (!await WatchSyncService.savePolicy(next)) {
      return false;
    }
    WatchSyncService.policyRevision++;
    WatchSyncService.publish();
    if (!enabled) {
      await WatchSyncService.retryRevocations();
    }
    WatchSyncService.notifyLocalDataChanged();
    return true;
  }

  /** 只向原设备投递撤销指令。离线或发送失败保留记录，主开关已关时也能在前台补发。 */
  private static async retryRevocations(): Promise<void> {
    const policy = WatchSyncService.policy;
    if (!WatchSyncService.running || policy.pending.length === 0) {
      return;
    }
    try {
      const client = WatchSyncService.getP2pClient();
      const fingerprint = await WatchSyncService.readAppFingerprint();
      if (!client || !fingerprint) {
        return;
      }
      const param: wearEngine.P2pAppParam = {
        remoteApp: { bundleName: BUNDLE_NAME, fingerprint: fingerprint }, transformLocalAppInfo: false
      };
      const next = new WatchContentPolicy();
      next.granted = policy.granted;
      for (const id of policy.pending) {
        if (!WatchSyncService.running || WatchSyncService.policy !== policy) {
          return;
        }
        try {
          const result = await client.sendMessage(id, param, { content: encodeWatchPacket({
            v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_REVOKE
          }) });
          if (result.code !== wearEngine.P2pResultCode.COMMUNICATION_SUCCESS) {
            next.pending.push(id);
          }
        } catch (_error) {
          next.pending.push(id);
        }
      }
      if (policy === WatchSyncService.policy && next.pending.length < policy.pending.length) {
        await WatchSyncService.savePolicy(next);
      }
    } catch (_error) {
      // 暂时不可用时等待下次前台。未授权的后续快照请求也会触发清理。
    }
  }

  /** 当前是否已得到用户授权并选定设备。 */
  static async isEnabled(): Promise<boolean> {
    await WatchSyncService.ensureLoaded();
    return WatchSyncService.enabled && WatchSyncService.targetId.length > 0;
  }

  private static getContext(context: common.Context | null = null): common.Context | null {
    if (context !== null) {
      return context;
    }
    return AppContextStore.getInstance().getContext();
  }

  /** 发现已配对并安装及时通知的手表；服务未开通时抛出原生错误由界面展示。 */
  static async discoverDevices(context: common.Context | null = null): Promise<WatchDeviceOption[]> {
    const ctx: common.Context | null = WatchSyncService.getContext(context);
    if (ctx === null) {
      throw new Error('context unavailable');
    }
    const deviceClient: wearEngine.DeviceClient = wearEngine.getDeviceClient(ctx);
    const p2pClient: wearEngine.P2pClient = wearEngine.getP2pClient(ctx);
    const devices: wearEngine.Device[] = await deviceClient.getConnectedDevices();
    const result: WatchDeviceOption[] = [];
    for (let index: number = 0; index < devices.length; index++) {
      const device: wearEngine.Device = devices[index];
      const isWatch: boolean = device.isSmartWatch === true ||
        device.category === wearEngine.DeviceCategory.WATCH;
      if (!isWatch || (device.osCategory !== undefined && device.osCategory !== wearEngine.OsCategory.HARMONYOS)) {
        continue;
      }
      let installed: boolean = false;
      try {
        installed = await p2pClient.isRemoteAppInstalled(device.randomId, BUNDLE_NAME);
      } catch (error) {
        const err: BusinessError = error as BusinessError;
        hilog.warn(DOMAIN, TAG, '查询手表应用失败 code=%{public}d', err.code);
      }
      if (!installed) {
        continue;
      }
      const option: WatchDeviceOption = new WatchDeviceOption();
      option.randomId = device.randomId;
      option.name = device.name && device.name.length > 0 ? device.name : 'HarmonyOS Watch';
      result.push(option);
    }
    return result;
  }

  /** 选择目标并启用；三项偏好均写盘成功才接受运行态，失败时补偿已写项。 */
  static async selectAndEnable(option: WatchDeviceOption): Promise<boolean> {
    await WatchSyncService.ensureLoaded();
    const previousEnabled: boolean = WatchSyncService.enabled;
    const previousId: string = WatchSyncService.targetId;
    const previousName: string = WatchSyncService.targetName;
    if (previousId !== option.randomId && WatchSyncService.allowsContent(previousId) &&
      !await WatchSyncService.setContentEnabled(false, previousId)) {
      return false;
    }
    const savedId: boolean = await PreferencesUtil.putString(
      null, PreferencesUtil.KEY_WATCH_TARGET_ID, option.randomId);
    if (!savedId) {
      return false;
    }
    const savedName: boolean = await PreferencesUtil.putString(
      null, PreferencesUtil.KEY_WATCH_TARGET_NAME, option.name);
    if (!savedName) {
      await PreferencesUtil.putString(null, PreferencesUtil.KEY_WATCH_TARGET_ID, previousId);
      return false;
    }
    const savedEnabled: boolean = await PreferencesUtil.putString(
      null, PreferencesUtil.KEY_WATCH_SYNC_ENABLED, 'true');
    if (!savedEnabled) {
      await PreferencesUtil.putString(null, PreferencesUtil.KEY_WATCH_TARGET_NAME, previousName);
      await PreferencesUtil.putString(null, PreferencesUtil.KEY_WATCH_TARGET_ID, previousId);
      if (!previousEnabled) {
        await PreferencesUtil.putString(null, PreferencesUtil.KEY_WATCH_SYNC_ENABLED, 'false');
      }
      return false;
    }
    WatchSyncService.targetId = option.randomId;
    WatchSyncService.targetName = option.name;
    WatchSyncService.enabled = true;
    const ctx: common.Context | null = WatchSyncService.getContext();
    if (ctx !== null && WatchSyncService.running) {
      await WatchSyncService.registerReceiver(ctx);
    }
    return true;
  }

  /** 关闭同步；连接可用时先请手表清除缓存，再移除本机接收器。 */
  static async disable(): Promise<boolean> {
    await WatchSyncService.ensureLoaded();
    if (WatchSyncService.allowsContent(WatchSyncService.targetId) &&
      !await WatchSyncService.setContentEnabled(false, WatchSyncService.targetId)) {
      return false;
    }
    const saved: boolean = await PreferencesUtil.putString(
      null, PreferencesUtil.KEY_WATCH_SYNC_ENABLED, 'false');
    if (!saved) {
      return false;
    }
    WatchSyncService.enabled = false;
    WatchSyncService.policyRevision++;
    if (WatchSyncService.running) {
      await WatchSyncService.sendClear();
    }
    await WatchSyncService.unregisterReceiver();
    WatchSyncService.setState(WatchSyncState.DISABLED);
    return true;
  }

  /** 手机回到前台时尝试恢复连接，仅已授权且选定设备时注册。 */
  static async start(context: common.Context): Promise<void> {
    const lifecycle: number = ++WatchSyncService.lifecycleGeneration;
    WatchSyncService.running = true;
    await WatchSyncService.ensureLoaded();
    if (lifecycle !== WatchSyncService.lifecycleGeneration || !WatchSyncService.running) {
      return;
    }
    WatchSyncService.retryRevocations().catch(() => undefined);
    if (!WatchSyncService.enabled || WatchSyncService.targetId.length === 0) {
      WatchSyncService.setState(WatchSyncState.DISABLED);
      return;
    }
    await WatchSyncService.registerReceiver(context);
  }

  /** 手机离开前台立即注销接收器，迟到发送结果不得重新打开连接。 */
  static async stop(): Promise<void> {
    WatchSyncService.running = false;
    WatchSyncService.lifecycleGeneration++;
    WatchSyncService.pendingNotify = false;
    await WatchSyncService.unregisterReceiver();
    if (WatchSyncService.enabled) {
      WatchSyncService.setState(WatchSyncState.LOADING);
    }
  }

  /** 本地通知变更后向已连接手表发送刷新提示；未连接时静默忽略。 */
  static notifyLocalDataChanged(): void {
    if (!WatchSyncService.enabled || !WatchSyncService.running ||
      WatchSyncService.receiverDeviceId.length === 0) {
      return;
    }
    if (WatchSyncService.busy) {
      WatchSyncService.pendingNotify = true;
      return;
    }
    if (WatchSyncService.state !== WatchSyncState.READY) {
      return;
    }
    const p2pClient: wearEngine.P2pClient | null = WatchSyncService.getP2pClient();
    if (p2pClient === null) {
      return;
    }
    const packet: WatchWirePacket = {
      v: WATCH_PROTOCOL_VERSION,
      kind: WATCH_PACKET_NOTIFY
    };
    const param: wearEngine.P2pAppParam | null = WatchSyncService.receiverParam;
    if (param !== null) {
      p2pClient.sendMessage(WatchSyncService.receiverDeviceId, param,
        { content: encodeWatchPacket(packet) }).catch(() => undefined);
    }
  }

  private static getP2pClient(): wearEngine.P2pClient | null {
    const ctx: common.Context | null = WatchSyncService.getContext();
    return ctx === null ? null : wearEngine.getP2pClient(ctx);
  }

  private static async readAppFingerprint(): Promise<string> {
    if (WatchSyncService.appFingerprint.length > 0) {
      return WatchSyncService.appFingerprint;
    }
    const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_SIGNATURE_INFO);
    const fingerprint: string = info.signatureInfo ? info.signatureInfo.fingerprint : '';
    WatchSyncService.appFingerprint = fingerprint.replace(/:/g, '').toLowerCase();
    return WatchSyncService.appFingerprint;
  }

  private static async resolveTarget(ctx: common.Context): Promise<wearEngine.Device | null> {
    const deviceClient: wearEngine.DeviceClient = wearEngine.getDeviceClient(ctx);
    const devices: wearEngine.Device[] = await deviceClient.getConnectedDevices();
    let matched: wearEngine.Device | null = null;
    let sameName: wearEngine.Device | null = null;
    let sameNameCount: number = 0;
    for (let index: number = 0; index < devices.length; index++) {
      const device: wearEngine.Device = devices[index];
      const isWatch: boolean = device.isSmartWatch === true ||
        device.category === wearEngine.DeviceCategory.WATCH;
      if (!isWatch) {
        continue;
      }
      if (device.randomId === WatchSyncService.targetId) {
        matched = device;
      }
      if (WatchSyncService.targetName.length > 0 && device.name === WatchSyncService.targetName) {
        sameName = device;
        sameNameCount++;
      }
    }
    if (matched !== null) {
      return matched;
    }
    // 仅在名称唯一匹配时兼容重新配对后的设备标识变化，不自动改投另一台手表。
    if (sameName !== null && sameNameCount === 1 && !WatchSyncService.policy.granted &&
      !WatchSyncService.savingPolicy) {
      WatchSyncService.targetId = sameName.randomId;
      await PreferencesUtil.putString(null, PreferencesUtil.KEY_WATCH_TARGET_ID, sameName.randomId);
      return sameName;
    }
    return null;
  }

  private static async registerReceiver(ctx: common.Context): Promise<void> {
    await WatchSyncService.unregisterReceiver();
    const generation: number = ++WatchSyncService.generation;
    if (!WatchSyncService.running || !WatchSyncService.enabled) {
      return;
    }
    try {
      const device: wearEngine.Device | null = await WatchSyncService.resolveTarget(ctx);
      if (generation !== WatchSyncService.generation || !WatchSyncService.running) {
        return;
      }
      if (device === null) {
        WatchSyncService.setState(WatchSyncState.NO_DEVICE);
        return;
      }
      const p2pClient: wearEngine.P2pClient = wearEngine.getP2pClient(ctx);
      const installed: boolean = await p2pClient.isRemoteAppInstalled(device.randomId, BUNDLE_NAME);
      if (generation !== WatchSyncService.generation || !WatchSyncService.running) {
        return;
      }
      if (!installed) {
        WatchSyncService.setState(WatchSyncState.NO_APP);
        return;
      }
      const fingerprint: string = await WatchSyncService.readAppFingerprint();
      if (fingerprint.length === 0) {
        WatchSyncService.setState(WatchSyncState.ERROR);
        return;
      }
      const param: wearEngine.P2pAppParam = {
        remoteApp: { bundleName: BUNDLE_NAME, fingerprint: fingerprint },
        transformLocalAppInfo: false
      };
      const callback: (message: wearEngine.P2pMessage) => void =
        (message: wearEngine.P2pMessage): void => {
          WatchSyncService.onMessage(device.randomId, param, message, generation);
        };
      await p2pClient.registerMessageReceiver(device.randomId, param, callback);
      if (generation !== WatchSyncService.generation || !WatchSyncService.running) {
        await p2pClient.unregisterMessageReceiver(device.randomId, param, callback);
        return;
      }
      WatchSyncService.receiverDeviceId = device.randomId;
      WatchSyncService.receiverParam = param;
      WatchSyncService.receiverCallback = callback;
      WatchSyncService.setState(WatchSyncState.READY);
    } catch (error) {
      if (generation !== WatchSyncService.generation) {
        return;
      }
      const err: BusinessError = error as BusinessError;
      hilog.warn(DOMAIN, TAG, '注册手表同步失败 code=%{public}d msg=%{public}s', err.code, err.message);
      WatchSyncService.setState(err.code === 1008500004 ||
        err.code === 801 ? WatchSyncState.ERROR : WatchSyncState.NO_DEVICE);
    }
  }

  private static async unregisterReceiver(): Promise<void> {
    WatchSyncService.generation++;
    const ctx: common.Context | null = WatchSyncService.getContext();
    const deviceId: string = WatchSyncService.receiverDeviceId;
    const param: wearEngine.P2pAppParam | null = WatchSyncService.receiverParam;
    const callback: ((message: wearEngine.P2pMessage) => void) | null = WatchSyncService.receiverCallback;
    WatchSyncService.receiverDeviceId = '';
    WatchSyncService.receiverParam = null;
    WatchSyncService.receiverCallback = null;
    WatchSyncService.pendingNotify = false;
    if (ctx === null || deviceId.length === 0 || param === null || callback === null) {
      return;
    }
    try {
      await wearEngine.getP2pClient(ctx).unregisterMessageReceiver(deviceId, param, callback);
    } catch (_error) {
    }
  }

  private static onMessage(deviceId: string, param: wearEngine.P2pAppParam, message: wearEngine.P2pMessage,
    generation: number): void {
    if (generation !== WatchSyncService.generation || !WatchSyncService.running) {
      return;
    }
    const packet: WatchWirePacket | null = decodeWatchPacket(message.content);
    if (packet === null) {
      return;
    }
    if (packet.kind === WATCH_PACKET_REQUEST) {
      const requestId = packet.data === WATCH_PROTECTED_CACHE && packet.id ? packet.id : '';
      WatchSyncService.sendSnapshot(deviceId, param, generation, requestId).catch(() => undefined);
    }
  }

  private static async sendClear(): Promise<void> {
    const p2pClient: wearEngine.P2pClient | null = WatchSyncService.getP2pClient();
    if (p2pClient === null || WatchSyncService.receiverParam === null ||
      WatchSyncService.receiverDeviceId.length === 0) {
      return;
    }
    const packet: WatchWirePacket = {
      v: WATCH_PROTOCOL_VERSION,
      kind: WATCH_PACKET_CLEAR,
      id: util.generateRandomUUID()
    };
    try {
      await p2pClient.sendMessage(WatchSyncService.receiverDeviceId, WatchSyncService.receiverParam,
        { content: encodeWatchPacket(packet) });
    } catch (_error) {
    }
  }

  private static async sendSnapshot(deviceId: string, param: wearEngine.P2pAppParam,
    generation: number, requestId: string): Promise<void> {
    if (!WatchSyncService.enabled || deviceId !== WatchSyncService.targetId) {
      return;
    }
    if (WatchSyncService.busy) {
      WatchSyncService.pendingNotify = true;
      return;
    }
    const revision = WatchSyncService.policyRevision;
    // 每一包都重新检查会话和授权，防止在后台、换表或撤销后继续发送。
    const cancelled = (): boolean => revision !== WatchSyncService.policyRevision ||
      generation !== WatchSyncService.generation || !WatchSyncService.running ||
      !WatchSyncService.enabled || deviceId !== WatchSyncService.targetId;
    const allow = requestId.length > 0 && WatchSyncService.allowsContent(deviceId);
    WatchSyncService.busy = true;
    WatchSyncService.setState(WatchSyncState.SENDING);
    const ctx: common.Context | null = WatchSyncService.getContext();
    try {
      if (ctx === null) {
        throw new Error('context unavailable');
      }
      const p2pClient: wearEngine.P2pClient = wearEngine.getP2pClient(ctx);
      if (requestId && !allow) {
        // 即使后续数据库读取失败，也先撤销手表上次缓存中的解密内容。
        await WatchSyncService.sendPacket(p2pClient, deviceId, param, generation,
          { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_REVOKE, id: requestId });
      }
      // 独立推送所需配置优先于历史快照到达，确保手表尽早开始绑定自己的 Token。
      const provisioned: boolean =
        await WatchSyncService.sendProvisioning(p2pClient, deviceId, param, generation, cancelled);
      if (!provisioned || cancelled()) {
        return;
      }
      const snapshot: WatchSnapshot = await WatchSyncService.buildSnapshot(allow);
      if (cancelled()) {
        return;
      }
      const payload: string = JSON.stringify(snapshot);
      const sha: string = watchHash(payload);
      const chunks: string[] = splitWatchPayload(payload);
      const transferId: string = requestId || util.generateRandomUUID();
      await WatchSyncService.sendPacket(p2pClient, deviceId, param, generation,
        { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_START, id: transferId, total: chunks.length,
          count: snapshot.messages.length });
      for (let index: number = 0; index < chunks.length; index++) {
        if (cancelled()) {
          return;
        }
        await WatchSyncService.sendPacket(p2pClient, deviceId, param, generation,
          { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_CHUNK, id: transferId, index: index,
            total: chunks.length, data: chunks[index] });
        await wait(SEND_INTERVAL_MS);
      }
      if (cancelled()) {
        return;
      }
      await WatchSyncService.sendPacket(p2pClient, deviceId, param, generation,
        { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_END, id: transferId, total: chunks.length,
          count: snapshot.messages.length, sha: sha });
      if (generation === WatchSyncService.generation && WatchSyncService.running) {
        WatchSyncService.setState(WatchSyncState.READY);
      }
    } catch (error) {
      if (generation === WatchSyncService.generation) {
        const err: BusinessError = error as BusinessError;
        hilog.warn(DOMAIN, TAG, '发送手表快照失败 code=%{public}d msg=%{public}s', err.code, err.message);
        WatchSyncService.setState(WatchSyncState.ERROR);
      }
    } finally {
      WatchSyncService.busy = false;
      if (revision !== WatchSyncService.policyRevision && generation === WatchSyncService.generation &&
        WatchSyncService.running && WatchSyncService.enabled) {
        WatchSyncService.setState(WatchSyncState.READY);
      }
      if (WatchSyncService.pendingNotify) {
        WatchSyncService.pendingNotify = false;
        if (generation === WatchSyncService.generation && WatchSyncService.running) {
          WatchSyncService.notifyLocalDataChanged();
        }
      }
    }
  }

  /** 只发送推送绑定必需的三项信息，绝不把 Client Token 或解密配置复制到手表。 */
  private static async sendProvisioning(p2pClient: wearEngine.P2pClient, deviceId: string,
    param: wearEngine.P2pAppParam, generation: number, cancelled: () => boolean): Promise<boolean> {
    await ServerManager.getInstance().ensureLoaded();
    const provisioning: WatchProvisioning = new WatchProvisioning();
    const servers: ServerEntry[] = ServerManager.getInstance().getList();
    const seen: Record<string, boolean> = {};
    for (let index: number = 0; index < servers.length &&
      provisioning.entries.length < WATCH_MAX_PROVISIONS; index++) {
      const server: ServerEntry = servers[index];
      const entry: WatchProvisionEntry = new WatchProvisionEntry();
      entry.baseURL = server.baseURL.trim();
      while (entry.baseURL.endsWith('/')) {
        entry.baseURL = entry.baseURL.slice(0, -1);
      }
      entry.deviceKey = server.deviceKey.trim();
      entry.sourceName = server.name.replace(/\s+/g, ' ').trim().slice(0, WATCH_MAX_SOURCE_NAME);
      if (entry.baseURL.length === 0 || entry.deviceKey.length === 0 ||
        !/^https?:\/\/[^\s]+$/i.test(entry.baseURL)) {
        continue;
      }
      const identity: string = entry.baseURL + '\n' + entry.deviceKey;
      if (seen[identity] === true) {
        continue;
      }
      seen[identity] = true;
      provisioning.entries.push(entry);
    }
    const payload: string = JSON.stringify(provisioning);
    const sha: string = watchHash(payload);
    const chunks: string[] = splitWatchPayload(payload);
    const transferId: string = util.generateRandomUUID();
    await WatchSyncService.sendPacket(p2pClient, deviceId, param, generation,
      { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_PROVISION_START, id: transferId,
        total: chunks.length, count: provisioning.entries.length });
    for (let index: number = 0; index < chunks.length; index++) {
      if (cancelled()) {
        return false;
      }
      await WatchSyncService.sendPacket(p2pClient, deviceId, param, generation,
        { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_PROVISION_CHUNK, id: transferId,
          index: index, total: chunks.length, data: chunks[index] });
      await wait(SEND_INTERVAL_MS);
    }
    if (cancelled()) {
      return false;
    }
    await WatchSyncService.sendPacket(p2pClient, deviceId, param, generation,
      { v: WATCH_PROTOCOL_VERSION, kind: WATCH_PACKET_PROVISION_END, id: transferId,
        total: chunks.length, count: provisioning.entries.length, sha: sha });
    return true;
  }

  private static async sendPacket(p2pClient: wearEngine.P2pClient, deviceId: string,
    param: wearEngine.P2pAppParam, generation: number, packet: WatchWirePacket): Promise<void> {
    if (generation !== WatchSyncService.generation || !WatchSyncService.running || !WatchSyncService.enabled) {
      throw new Error('watch sync stopped');
    }
    const result: wearEngine.P2pResult = await p2pClient.sendMessage(deviceId, param,
      { content: encodeWatchPacket(packet) });
    if (result.code !== undefined && result.code !== wearEngine.P2pResultCode.COMMUNICATION_SUCCESS) {
      throw new Error(`p2p result ${result.code}`);
    }
  }

  private static getResource(resource: Resource): string {
    const ctx: common.Context | null = WatchSyncService.getContext();
    return ctx === null ? '' : ctx.resourceManager.getStringSync(resource.id);
  }

  private static findSource(message: NotifyMessage, servers: ServerEntry[]): ServerEntry | null {
    const rawKey: string = originalDeviceKey(message.deviceKey);
    for (let index: number = 0; index < servers.length; index++) {
      const server: ServerEntry = servers[index];
      if (ServerManager.getInstance().getHistoryKeysForServer(server).indexOf(rawKey) >= 0) {
        return server;
      }
    }
    return null;
  }

  private static detectCode(title: string, subtitle: string, plainBody: string): string {
    const source: string = [title, subtitle, plainBody].join('\n');
    const segments = parseNotifyTextSegments(source);
    for (let index: number = 0; index < segments.length; index++) {
      if (segments[index].type === NOTIFY_SEGMENT_CODE) {
        return segments[index].text;
      }
    }
    return '';
  }

  private static buildMessage(message: NotifyMessage, servers: ServerEntry[], allow: boolean): WatchMessage {
    const item: WatchMessage = new WatchMessage();
    const identitySourceId: string = watchSourceId(originalDeviceKey(message.deviceKey));
    item.id = watchMessageId(identitySourceId, String(message.id));
    const source: ServerEntry | null = WatchSyncService.findSource(message, servers);
    if (source !== null) {
      item.sourceId = identitySourceId;
      item.sourceName = source.name.trim().length > 0 ? source.name.trim() :
        WatchSyncService.getResource($r('app.string.watch_default_source'));
    } else {
      item.sourceId = identitySourceId;
      item.sourceName = WatchSyncService.getResource($r('app.string.watch_other_source'));
    }
    item.timestamp = message.timestamp;
    item.expiresAt = message.expiresAt;
    item.isEncrypted = message.encrypted;
    // 数据库不持久化 migrationReady。缺少原始密文的旧记录无法确认解密状态，保持占位。
    if (message.encrypted && allow) {
      item.decryptionFailed = !message.ciphertext || message.isDecryptionFailed();
      item.readable = !item.decryptionFailed;
    }
    if (message.encrypted && !item.readable) {
      item.sourceId = 'encrypted';
      item.sourceName = WatchSyncService.getResource($r('app.string.watch_encrypted_source'));
      item.title = WatchSyncService.getResource($r('app.string.watch_encrypted_title'));
      item.subtitle = WatchSyncService.getResource(item.decryptionFailed ?
        $r('app.string.watch_decrypt_failed') : $r('app.string.watch_encrypted_subtitle'));
      return item;
    }
    const originalTitle: string = collapseWatchWhitespace(message.title);
    const originalSubtitle: string = collapseWatchWhitespace(message.subtitle);
    const originalBody: string = message.markdown.length > 0 ? message.markdown : message.body;
    item.title = truncateWatchText(removeLoneSurrogates(originalTitle), TITLE_LIMIT);
    item.subtitle = truncateWatchText(removeLoneSurrogates(originalSubtitle), SUBTITLE_LIMIT);
    const plainBody: string = markdownToWatchText(originalBody);
    const cleanedBody: string = removeLoneSurrogates(plainBody);
    item.body = truncateWatchText(cleanedBody, WATCH_MAX_BODY_CHARS);
    item.bodyTruncated = cleanedBody.length > WATCH_MAX_BODY_CHARS;
    const code: string = WatchSyncService.detectCode(message.title, message.subtitle, cleanedBody);
    item.hasVerificationCode = code.length > 0;
    item.verificationCode = removeLoneSurrogates(code);
    return item;
  }

  /** 只读取手机本地已有历史，不触发额外网络拉取，也不修改现有消息和游标。 */
  private static async buildSnapshot(allow: boolean = false): Promise<WatchSnapshot> {
    await ServerManager.getInstance().ensureLoaded();
    const sourceKeys: string[] | null = await MessageCacheStore.getStoredSourceKeys();
    if (sourceKeys === null) {
      throw new Error('message store unavailable');
    }
    const loaded: NotifyMessage[] | null = await MessageCacheStore.loadAllFlatLatest(
      sourceKeys, WATCH_MAX_MESSAGES);
    if (loaded === null) {
      throw new Error('message read failed');
    }
    const servers: ServerEntry[] = ServerManager.getInstance().getList();
    const now: number = Date.now();
    const snapshot: WatchSnapshot = new WatchSnapshot();
    snapshot.snapshotId = util.generateRandomUUID();
    snapshot.generatedAt = now;
    for (let index: number = 0; index < loaded.length && snapshot.messages.length < WATCH_MAX_MESSAGES;
      index++) {
      const message: NotifyMessage = loaded[index];
      if (!message.archive || (message.expiresAt > 0 && message.expiresAt <= now)) {
        continue;
      }
      snapshot.messages.push(WatchSyncService.buildMessage(message, servers, allow));
    }
    return snapshot;
  }
}
