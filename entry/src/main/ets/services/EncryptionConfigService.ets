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
}

/** 读取可继续使用旧 Key，但只有完整迁移并清理成功后才允许覆盖配置。 */
class LoadedEncryptionConfigs {
  configs: Record<string, EncryptionConfig> = {};
  canWrite: boolean = false;
}

// 加密配置单独持久化，避免密钥混入服务器列表、复制地址或其它导出路径。
export class EncryptionConfigService {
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
    const configs: Record<string, EncryptionConfig> = (await EncryptionConfigService.load(context)).configs;
    return configs[serverId] || new EncryptionConfig();
  }

  static async findByDeviceKey(context: common.Context | null, deviceKey: string): Promise<EncryptionConfig | null> {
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
    const error: string = EncryptionConfigService.validate(config);
    if (error.length > 0) {
      return false;
    }
    // 先读取并完成旧版明文 Key 迁移，再写入用户本次提交的 Key，避免迁移值覆盖新值。
    const loaded: LoadedEncryptionConfigs = await EncryptionConfigService.load(context);
    // 其它服务器仍有未迁移 Key 时，不能保存纯元数据并删除其唯一的旧 Key。
    if (!loaded.canWrite) return false;
    const configs: Record<string, EncryptionConfig> = loaded.configs;
    if (config.key.length > 0 && !await EncryptionKeyStoreService.put(serverId, config.key)) {
      return false;
    }
    configs[serverId] = config;
    return EncryptionConfigService.persistMetadata(context, configs);
  }

  static async remove(context: common.Context | null, serverId: string): Promise<boolean> {
    // 必须先读取配置；否则旧版 Preferences 中的明文 Key 会在删除安全资产后被迁移回来。
    const loaded: LoadedEncryptionConfigs = await EncryptionConfigService.load(context);
    if (!loaded.canWrite) return false;
    const configs: Record<string, EncryptionConfig> = loaded.configs;
    if (!await EncryptionKeyStoreService.remove(serverId)) {
      return false;
    }
    const remaining: Record<string, EncryptionConfig> = {};
    const ids: string[] = Object.keys(configs);
    for (let i: number = 0; i < ids.length; i++) {
      if (ids[i] !== serverId) {
        remaining[ids[i]] = configs[ids[i]];
      }
    }
    return EncryptionConfigService.persistMetadata(context, remaining);
  }

  static async updateDeviceKey(context: common.Context | null, serverId: string, deviceKey: string): Promise<void> {
    const loaded: LoadedEncryptionConfigs = await EncryptionConfigService.load(context);
    if (!loaded.canWrite) return;
    const configs: Record<string, EncryptionConfig> = loaded.configs;
    const config: EncryptionConfig | undefined = configs[serverId];
    if (!config || !config.enabled || config.deviceKey === deviceKey) {
      return;
    }
    config.deviceKey = deviceKey;
    await EncryptionConfigService.persistMetadata(context, configs);
  }

  private static async load(context: common.Context | null): Promise<LoadedEncryptionConfigs> {
    const loaded: LoadedEncryptionConfigs = new LoadedEncryptionConfigs();
    const result: Record<string, EncryptionConfig> = loaded.configs;
    const json: string = await PreferencesUtil.getString(context, KEY_SERVER_ENCRYPTION_CONFIGS, '{}');
    try {
      const raw = JSON.parse(json) as Record<string, Object>;
      const ids: string[] = Object.keys(raw);
      let hasLegacyKey: boolean = false;
      let migrationSucceeded: boolean = true;
      for (let i: number = 0; i < ids.length; i++) {
        const value: Object | undefined = raw[ids[i]];
        if (value && typeof value === 'object') {
          const rawConfig: Record<string, Object> = value as Record<string, Object>;
          const config: EncryptionConfig = EncryptionConfig.fromRaw(rawConfig);
          const legacyKey: Object | undefined = rawConfig['key'];
          if (typeof legacyKey === 'string' && legacyKey.length > 0) {
            hasLegacyKey = true;
            config.key = legacyKey;
            if (!await EncryptionKeyStoreService.put(ids[i], legacyKey)) {
              migrationSucceeded = false;
            }
          } else {
            const secureKey: string | null = await EncryptionKeyStoreService.get(ids[i]);
            config.key = secureKey ?? '';
          }
          result[ids[i]] = config;
        }
      }
      // 仅当所有旧 Key 都已安全写入后，才重写 Preferences 清除其中的明文 Key。
      if (hasLegacyKey) {
        // 清理旧明文也必须成功，否则后续读取可能再次用旧 Key 覆盖本次新保存的 Key。
        loaded.canWrite = migrationSucceeded && await EncryptionConfigService.persistMetadata(context, result);
      } else {
        loaded.canWrite = true;
      }
    } catch (_err) {
      // 读取异常仍返回已读取配置，但禁止把不完整快照写回覆盖原配置。
    }
    return loaded;
  }

  private static async persistMetadata(context: common.Context | null,
    configs: Record<string, EncryptionConfig>): Promise<boolean> {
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
      stored[ids[i]] = value;
    }
    return PreferencesUtil.putString(context, KEY_SERVER_ENCRYPTION_CONFIGS, JSON.stringify(stored));
  }
}
