import { util } from '@kit.ArkTS';
import { asset } from '@kit.AssetStoreKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

const ALIAS: string = 'timelynotify.watch.cache.v1';
const NONCE_BYTES: number = 12;
const TAG_BYTES: number = 16;

/** 本机缓存专用密钥只存入手表 Asset Store，禁止同步或覆盖，不接收手机的解密密钥。 */
export class WatchCacheCipher {
  private static attributes(alias: string): asset.AssetMap {
    const attrs: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    attrs.set(asset.Tag.ALIAS, util.TextEncoder.create('utf-8').encodeInto(alias));
    return attrs;
  }

  /** 仅明确不存在时才创建，读取旧文件时不生成替代密钥。 */
  private static key(alias: string, create: boolean): cryptoFramework.SymKey {
    if (!canIUse('SystemCapability.Security.Asset') || !canIUse('SystemCapability.Security.CryptoFramework.Cipher') ||
      !canIUse('SystemCapability.Security.CryptoFramework.Key.SymKey') ||
      !canIUse('SystemCapability.Security.CryptoFramework.Rand')) {
      throw new Error('Protected watch cache unavailable');
    }
    const query = WatchCacheCipher.attributes(alias);
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    let bytes: Uint8Array;
    try {
      const results = asset.querySync(query);
      const secret = results[0]?.get(asset.Tag.SECRET);
      if (!(secret instanceof Uint8Array) || secret.length !== 32) {
        throw new Error('Invalid watch cache key');
      }
      bytes = secret;
    } catch (error) {
      if (!create || (error as BusinessError).code !== asset.ErrorCode.NOT_FOUND) {
        throw new Error('Watch cache key unavailable');
      }
      bytes = cryptoFramework.createRandom().generateRandomSync(32).data;
      const attrs = WatchCacheCipher.attributes(alias);
      attrs.set(asset.Tag.SECRET, bytes);
      attrs.set(asset.Tag.SYNC_TYPE, asset.SyncType.NEVER);
      attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
      attrs.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.THROW_ERROR);
      asset.addSync(attrs);
    }
    try {
      return cryptoFramework.createSymKeyGenerator('AES256').convertKeySync({ data: bytes });
    } finally {
      bytes.fill(0);
    }
  }

  /** 请求前实际检查密钥是否可用。缺能力、设备锁定或存储异常时不请求解密内容。 */
  static available(): boolean {
    return WatchCacheCipher.availableAlias(ALIAS);
  }

  /** 配置存储使用独立别名，清理通知缓存不会销毁推送配置密钥。 */
  static availableAlias(alias: string): boolean {
    try {
      WatchCacheCipher.key(alias, true).clearMem();
      return true;
    } catch (_error) {
      return false;
    }
  }

  /** 清除或撤销时同时失效旧文件的解密密钥。 */
  static forget(): void {
    WatchCacheCipher.forgetAlias(ALIAS);
  }

  /** 仅销毁指定保护别名的密钥，用于互不影响的缓存与配置存储。 */
  static forgetAlias(alias: string): void {
    try {
      asset.removeSync(WatchCacheCipher.attributes(alias));
    } catch (_error) {
      // 资产不存在或暂时不可用时仍需由调用方清理文件。
    }
  }

  /** 每次保存使用新随机 IV，输出 Base64(IV || 密文 || GCM 认证标签)。 */
  static seal(text: string): string {
    return WatchCacheCipher.sealAlias(ALIAS, text);
  }

  /** 使用指定别名加密文本；别名同时进入 GCM 附加认证数据。 */
  static sealAlias(alias: string, text: string): string {
    const nonce = cryptoFramework.createRandom().generateRandomSync(NONCE_BYTES).data;
    const bytes = util.TextEncoder.create('utf-8').encodeInto(text);
    const encrypted = WatchCacheCipher.transform(alias, bytes, nonce, new Uint8Array(TAG_BYTES), true);
    if (encrypted.length !== bytes.length + TAG_BYTES) {
      throw new Error('Incomplete watch cache ciphertext');
    }
    const result = new Uint8Array(NONCE_BYTES + encrypted.length);
    result.set(nonce);
    result.set(encrypted, NONCE_BYTES);
    return new util.Base64Helper().encodeToStringSync(result);
  }

  /** 解密和认证全部成功后才向缓存层交付 UTF-8 正文。 */
  static open(value: string): string {
    return WatchCacheCipher.openAlias(ALIAS, value);
  }

  /** 使用指定别名解密文本；密钥、别名或认证标签任一不符都会失败。 */
  static openAlias(alias: string, value: string): string {
    const bytes = new util.Base64Helper().decodeSync(value);
    const end = bytes.length - TAG_BYTES;
    if (end <= NONCE_BYTES) {
      throw new Error('Incomplete watch cache');
    }
    const plain = WatchCacheCipher.transform(alias, bytes.slice(NONCE_BYTES, end),
      bytes.slice(0, NONCE_BYTES), bytes.slice(end), false);
    return util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true }).decodeToString(plain);
  }

  private static transform(alias: string, bytes: Uint8Array, nonce: Uint8Array, tag: Uint8Array,
    encrypt: boolean): Uint8Array {
    const params: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec', iv: { data: nonce }, authTag: { data: tag },
      aad: { data: util.TextEncoder.create('utf-8').encodeInto(alias) }
    };
    const key = WatchCacheCipher.key(alias, encrypt);
    try {
      const cipher = cryptoFramework.createCipher('AES256|GCM');
      cipher.initSync(encrypt ? cryptoFramework.CryptoMode.ENCRYPT_MODE : cryptoFramework.CryptoMode.DECRYPT_MODE,
        key, params);
      return cipher.doFinalSync({ data: bytes }).data;
    } finally {
      key.clearMem();
    }
  }
}
