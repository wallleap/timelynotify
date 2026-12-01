import { common } from '@kit.AbilityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { EncryptionConfig } from '../model/EncryptionConfig';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { AppContextStore } from '../common/AppContextStore';
import { EncryptionKeyStoreService } from './EncryptionKeyStoreService';

const KEY_SERVER_ENCRYPTION_CONFIGS: string = 'server_encryption_configs';

/** 读取当前语言的字符串资源（配置校验文案）；Context 未就绪时回退空串 */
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
// 64 个单字节可打印字符，随机字节取低 6 位时分布均匀，生成结果便于复制到发送端。
const GENERATED_KEY_CHARACTERS: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';

class StoredEncryptionConfig extends Object {
  enabled: boolean = false;
  algorithm: string = 'AES128';
  mode: string = 'CBC';
  padding: string = 'PKCS7';
  deviceKey: string = '';
  // 引用安全存储中的不可变 Key；空串兼容历史固定别名。
  keyRef: string = '';
}

/** 读取可继续使用旧 Key，但只有完整迁移并清理成功后才允许覆盖配置。 */
class LoadedEncryptionConfigs {
  configs: Record<string, EncryptionConfig> = {};
  keyRefs: Record<string, string> = {};
  originalJson: string = '{}';
  canWrite: boolean = false;
}

// 加密配置单独持久化，避免密钥混入服务器列表、复制地址或其它导出路径。
export class EncryptionConfigService {
  // 读取也可能迁移旧 Key，因此所有配置操作共用队列，防止读改写覆盖其它服务器配置。
  private static operationQueue: Promise<void> = Promise.resolve();
  // flush 失败可能留下新内存值；恢复成功前始终读取旧快照并阻止后续写入。
  private static recoveryJson: string | null = null;

  /** 一个失败操作不能阻塞后续重试；队列内不得递归调用公开配置方法。 */
  private static serialize<T>(operation: () => Promise<T>): Promise<T> {
    const result: Promise<T> = EncryptionConfigService.operationQueue.then(operation);
    EncryptionConfigService.operationQueue = result.then(() => {}, () => {});
    return result;
  }

  static expectedKeyBytes(algorithm: string): number {
    if (algorithm === 'AES192') {
      return 24;
    }
    if (algorithm === 'AES256') {
      return 32;
    }
    return 16;
  }

  static utf8Length(value: string): number {
    return util.TextEncoder.create('utf-8').encodeInto(value).length;
  }

  /** 使用系统密码学安全随机数生成与当前 AES 算法长度匹配的可打印 Key。 */
  static generateKey(algorithm: string): string {
    if (!canIUse('SystemCapability.Security.CryptoFramework.Rand')) {
      throw new Error('当前设备不支持安全随机数生成');
    }
    const length: number = EncryptionConfigService.expectedKeyBytes(algorithm);
    try {
      // @SuppressWarnings syscap
      const random: cryptoFramework.Random = cryptoFramework.createRandom();
      // @SuppressWarnings syscap
      const randomBytes: Uint8Array = random.generateRandomSync(length).data;
      let result: string = '';
      for (let i: number = 0; i < randomBytes.length; i++) {
        result += GENERATED_KEY_CHARACTERS.charAt(randomBytes[i] & 63);
      }
      return result;
    } catch (_err) {
      throw new Error('安全随机 Key 生成失败');
    }
  }

  static validate(config: EncryptionConfig): string {
    if (!config.enabled) {
      return '';
    }
    if (config.algorithm !== 'AES128' && config.algorithm !== 'AES192' && config.algorithm !== 'AES256') {
      return tr($r('app.string.encconf_unsupported_algorithm'));
    }
    if (config.mode !== 'CBC' && config.mode !== 'ECB' && config.mode !== 'GCM') {
      return tr($r('app.string.encconf_unsupported_mode'));
    }
    const expected: number = EncryptionConfigService.expectedKeyBytes(config.algorithm);
    if (EncryptionConfigService.utf8Length(config.key) !== expected) {
      return tr($r('app.string.encconf_key_bytes'), expected);
    }
    const expectedPadding: string = config.mode === 'GCM' ? 'NoPadding' : 'PKCS7';
    if (config.padding !== expectedPadding) {
      return tr($r('app.string.encconf_padding'), config.mode, expectedPadding);
    }
    return '';
  }

  static async get(context: common.Context | null, serverId: string): Promise<EncryptionConfig> {
    return EncryptionConfigService.serialize(async (): Promise<EncryptionConfig> => {
      const configs: Record<string, EncryptionConfig> = (await EncryptionConfigService.load(context)).configs;
      return configs[serverId] || new EncryptionConfig();
    });
  }

  static async findByDeviceKey(context: common.Context | null, deviceKey: string): Promise<EncryptionConfig | null> {
    return EncryptionConfigService.serialize(() => EncryptionConfigService.findByDeviceKeyInternal(context, deviceKey));
  }

  /** 队列内查找，不再进入公开入口等待自身。 */
  private static async findByDeviceKeyInternal(context: common.Context | null,
    deviceKey: string): Promise<EncryptionConfig | null> {
    const configs: Record<string, EncryptionConfig> = (await EncryptionConfigService.load(context)).configs;
    const ids: string[] = Object.keys(configs);
    for (let i: number = 0; i < ids.length; i++) {
      const config: EncryptionConfig = configs[ids[i]];
      if (config.enabled && config.deviceKey === deviceKey) {
        return config;
      }
    }
    return null;
  }

  static async save(context: common.Context | null, serverId: string,
    config: EncryptionConfig): Promise<boolean> {
    // 排队前固定调用方输入，避免等待期间 UI 修改同一个对象。
    const snapshot: EncryptionConfig = EncryptionConfigService.copyConfig(config);
    return EncryptionConfigService.serialize(() => EncryptionConfigService.saveInternal(context, serverId, snapshot));
  }

  private static async saveInternal(context: common.Context | null, serverId: string,
    config: EncryptionConfig): Promise<boolean> {
    const error: string = EncryptionConfigService.validate(config);
    if (error.length > 0) {
      return false;
    }
    // 先读取并完成旧版明文 Key 迁移，再写入用户本次提交的 Key，避免迁移值覆盖新值。
    const loaded: LoadedEncryptionConfigs = await EncryptionConfigService.load(context);
    // 其它服务器仍有未迁移 Key 时，不能保存纯元数据并删除其唯一的旧 Key。
    if (!loaded.canWrite) return false;
    const configs: Record<string, EncryptionConfig> = loaded.configs;
    const previous: EncryptionConfig | undefined = configs[serverId];
    const previousRef: string = loaded.keyRefs[serverId] ?? '';
    let nextRef: string = previousRef;
    if (config.key.length > 0 && (!previous || config.key !== previous.key)) {
      const created: string | null = await EncryptionKeyStoreService.create(serverId, config.key);
      if (created === null) return false;
      nextRef = created;
    }
    // 关闭时留空仍保留原 Key，与原有关闭开关的行为一致。
    configs[serverId] = config;
    loaded.keyRefs[serverId] = nextRef;
    const saved: boolean = await EncryptionConfigService.persistMetadata(
      context, configs, loaded.keyRefs, loaded.originalJson);
    if (!saved) {
      // 恢复尚未确认时保留两份资产：Preferences 任何已写入版本都必须有可用 Key。
      if (nextRef !== previousRef && EncryptionConfigService.recoveryJson === null) {
        await EncryptionKeyStoreService.remove(serverId, nextRef);
      }
      return false;
    }
    if (previous && nextRef !== previousRef) {
      // 旧资产清理失败不回退已经提交的新配置，也不再覆盖原别名。
      await EncryptionKeyStoreService.remove(serverId, previousRef);
    }
    return true;
  }

  static async remove(context: common.Context | null, serverId: string): Promise<boolean> {
    return EncryptionConfigService.serialize(() => EncryptionConfigService.removeInternal(context, serverId));
  }

  private static async removeInternal(context: common.Context | null, serverId: string): Promise<boolean> {
    // 必须先读取配置；否则旧版 Preferences 中的明文 Key 会在删除安全资产后被迁移回来。
    const loaded: LoadedEncryptionConfigs = await EncryptionConfigService.load(context);
    if (!loaded.canWrite) return false;
    const configs: Record<string, EncryptionConfig> = loaded.configs;
    const remaining: Record<string, EncryptionConfig> = {};
    const ids: string[] = Object.keys(configs);
    for (let i: number = 0; i < ids.length; i++) {
      if (ids[i] !== serverId) {
        remaining[ids[i]] = configs[ids[i]];
      }
    }
    if (!(await EncryptionConfigService.persistMetadata(
      context, remaining, loaded.keyRefs, loaded.originalJson))) return false;
    // 先移除配置引用再删除 Key；删除失败只残留未引用资产，不产生缺 Key 的有效配置。
    await EncryptionKeyStoreService.remove(serverId, loaded.keyRefs[serverId] ?? '');
    return true;
  }

  static async updateDeviceKey(context: common.Context | null, serverId: string, deviceKey: string): Promise<void> {
    return EncryptionConfigService.serialize(() => EncryptionConfigService.updateDeviceKeyInternal(context, serverId, deviceKey));
  }

  private static async updateDeviceKeyInternal(context: common.Context | null,
    serverId: string, deviceKey: string): Promise<void> {
    const loaded: LoadedEncryptionConfigs = await EncryptionConfigService.load(context);
    if (!loaded.canWrite) return;
    const configs: Record<string, EncryptionConfig> = loaded.configs;
    const config: EncryptionConfig | undefined = configs[serverId];
    if (!config || !config.enabled || config.deviceKey === deviceKey) {
      return;
    }
    config.deviceKey = deviceKey;
    await EncryptionConfigService.persistMetadata(context, configs, loaded.keyRefs, loaded.originalJson);
  }

  private static async load(context: common.Context | null): Promise<LoadedEncryptionConfigs> {
    const loaded: LoadedEncryptionConfigs = new LoadedEncryptionConfigs();
    const result: Record<string, EncryptionConfig> = loaded.configs;
    let recovered: boolean = true;
    if (EncryptionConfigService.recoveryJson !== null) {
      recovered = await PreferencesUtil.putString(context, KEY_SERVER_ENCRYPTION_CONFIGS,
        EncryptionConfigService.recoveryJson);
      if (recovered) EncryptionConfigService.recoveryJson = null;
    }
    const json: string = EncryptionConfigService.recoveryJson ??
      await PreferencesUtil.getString(context, KEY_SERVER_ENCRYPTION_CONFIGS, '{}');
    loaded.originalJson = json;
    try {
      // 非对象及不完整项不能当成空配置覆盖。
      const raw = JSON.parse(json) as Record<string, Object>;
      if (!raw || typeof raw !== 'object' || raw instanceof Array) return loaded;
      const ids: string[] = Object.keys(raw);
      let hasLegacyKey: boolean = false;
      let migrationSucceeded: boolean = true;
      for (let i: number = 0; i < ids.length; i++) {
        const value: Object | undefined = raw[ids[i]];
        if (value && typeof value === 'object' && !(value instanceof Array)) {
          const rawConfig: Record<string, Object> = value as Record<string, Object>;
          const config: EncryptionConfig = EncryptionConfig.fromRaw(rawConfig);
          const keyRef: Object | undefined = rawConfig['keyRef'];
          if (keyRef !== undefined && typeof keyRef !== 'string') return loaded;
          loaded.keyRefs[ids[i]] = typeof keyRef === 'string' ? keyRef : '';
          const legacyKey: Object | undefined = rawConfig['key'];
          if (typeof legacyKey === 'string' && legacyKey.length > 0) {
            hasLegacyKey = true;
            config.key = legacyKey;
            loaded.keyRefs[ids[i]] = '';
            if (!recovered || !await EncryptionKeyStoreService.put(ids[i], legacyKey)) {
              migrationSucceeded = false;
            }
          } else {
            const secureKey: string | null = await EncryptionKeyStoreService.get(ids[i], loaded.keyRefs[ids[i]]);
            config.key = secureKey ?? '';
            if (secureKey === null || (loaded.keyRefs[ids[i]].length > 0 && secureKey.length === 0)) {
              migrationSucceeded = false;
            }
          }
          result[ids[i]] = config;
        } else {
          return loaded;
        }
      }
      // 仅当所有旧 Key 都已安全写入后，才重写 Preferences 清除其中的明文 Key。
      if (hasLegacyKey) {
        // 清理旧明文也必须成功，否则后续读取可能再次用旧 Key 覆盖本次新保存的 Key。
        loaded.canWrite = migrationSucceeded && recovered && await EncryptionConfigService.persistMetadata(
          context, result, loaded.keyRefs, json);
        if (loaded.canWrite) {
          loaded.originalJson = EncryptionConfigService.metadataJson(result, loaded.keyRefs);
        }
      } else {
        loaded.canWrite = migrationSucceeded && recovered;
      }
    } catch (_err) {
      // 读取异常仍返回已读取配置，但禁止把不完整快照写回覆盖原配置。
    }
    return loaded;
  }

  private static async persistMetadata(context: common.Context | null,
    configs: Record<string, EncryptionConfig>, keyRefs: Record<string, string>, previousJson: string): Promise<boolean> {
    const json: string = EncryptionConfigService.metadataJson(configs, keyRefs);
    if (await PreferencesUtil.putString(context, KEY_SERVER_ENCRYPTION_CONFIGS, json)) return true;
    // put 已改变内存而 flush 失败时，不能让后续读取误用未确认的新引用。
    EncryptionConfigService.recoveryJson = previousJson;
    if (await PreferencesUtil.putString(context, KEY_SERVER_ENCRYPTION_CONFIGS, previousJson)) {
      EncryptionConfigService.recoveryJson = null;
    }
    return false;
  }

  /** Key 永远留在 Asset Store；整份非敏感元数据一次切换引用。 */
  private static metadataJson(configs: Record<string, EncryptionConfig>, keyRefs: Record<string, string>): string {
    const stored: Record<string, StoredEncryptionConfig> = {};
    const ids: string[] = Object.keys(configs);
    for (let i: number = 0; i < ids.length; i++) {
      const config: EncryptionConfig = configs[ids[i]];
      const value = new StoredEncryptionConfig();
      value.enabled = config.enabled;
      value.algorithm = config.algorithm;
      value.mode = config.mode;
      value.padding = config.mode === 'GCM' ? 'NoPadding' : 'PKCS7';
      value.deviceKey = config.deviceKey;
      value.keyRef = keyRefs[ids[i]] ?? '';
      stored[ids[i]] = value;
    }
    return JSON.stringify(stored);
  }

  /** 仅复制业务配置，不接受调用方指定安全资产引用。 */
  private static copyConfig(config: EncryptionConfig): EncryptionConfig {
    const copy: EncryptionConfig = new EncryptionConfig();
    copy.enabled = config.enabled;
    copy.algorithm = config.algorithm;
    copy.mode = config.mode;
    copy.padding = config.padding;
    copy.deviceKey = config.deviceKey;
    copy.key = config.key;
    return copy;
  }
}
