import { describe, beforeAll, it, expect } from '@ohos/hypium';
import { util } from '@kit.ArkTS';
import { EncryptionConfig } from '../../../main/ets/model/EncryptionConfig';
import { EncryptionConfigService } from '../../../main/ets/services/EncryptionConfigService';
import { MessageCryptoService } from '../../../main/ets/services/MessageCryptoService';

/** 固定虚构 Key 和跨端加密向量；只在具备真实原生密码能力的设备环境执行。 */
class CryptoVector extends Object {
  algorithm: string = '';
  mode: string = '';
  key: string = '';
  iv: string = '';
  ciphertext: string = '';
}

/** 构建独立测试向量，不读取用户密钥或持久化配置。 */
function vector(algorithm: string, mode: string, key: string, iv: string, ciphertext: string): CryptoVector {
  const value = new CryptoVector();
  value.algorithm = algorithm;
  value.mode = mode;
  value.key = key;
  value.iv = iv;
  value.ciphertext = ciphertext;
  return value;
}

const CRYPTO_VECTORS: CryptoVector[] = [
  vector('AES128', 'CBC', '1234567890abcdef', '1234567890abcdef',
    '1cjTdELyfXqJx2T3vcw9+Oo16aTSTPhRELD+39mUCgdJK3LcsHKwg4KoiCdC/eXwDbIZrLa9JQ9eu/CGcNDB2AAed8OaT3b1+JQ1gHofj1pVDSOZyP2S71RnqDS8QR2P/JMga78kLEySIbIopfNDow=='),
  vector('AES128', 'ECB', '1234567890abcdef', '',
    '8a9XmNz43e4Nn4GVehzS4xE+KAK6H5ww/BThWr69x3bmp0aFH63z2Fm+jzRx+o+sotEuOgjMTZ64tfl9uGKW98upP44ZKPiYG31A4BP14cBZadQB4LPLCfYe1Br7ZESAi+ljX1pRpKmhG8bEUuAdVA=='),
  vector('AES128', 'GCM', '1234567890abcdef', '123456789012',
    'GYf6XJIgEN9vbgfKt02YkEgOYME0uZg8PrXaoR9XiWlv2JZmwyBc+sXssJjb3Ra2+dqPFzo9BPolHj/eJXjxhTpAU398c/JxNo16ItwedjbkJj/47WGG0DGuDGkDbX5wcT9pGCX+67D0NbVKl+I/x5AbbKzNMBBW'),
  vector('AES192', 'CBC', '1234567890abcdefghijklmn', '1234567890abcdef',
    '6Z5sLPJemKPAcuiM+Kd25BhrhBugNNwE8RpR7EZmY9/rAnke6CDkR8bti8Easir9E/7zAMspW1TgfvYcpQK9ICMCSa5iwCjapBfJUbZZ16VGIgo7V+KJCd1vqob5uNNqyDT0t+un9RrwSAtt6GoaWw=='),
  vector('AES192', 'ECB', '1234567890abcdefghijklmn', '',
    'ZJT1xax1NrzU+OhahfIEevkH/m1EVaU/ZujGOPHh160fR4Rgqz1lRwNlWJ/FXpi7W0+jpu7vfsbUQm6NVGADLSDMwWA+2YyxatZ+dmqREmIpRyv+fu2A6ZPfuxVIX4UKcQvzNuysS/Bd1aSC7djCFA=='),
  vector('AES192', 'GCM', '1234567890abcdefghijklmn', '123456789012',
    '/sDg37KhA/LUjYGw9SZnTnyAaoZW81Bj8uzgl3C7JkFbFx0vNS/7AZ0cY3XEUeqB44BKmqcjg5VlHKG5KfAMv48Mi2pkXcmWMKYk2HKuJv965WcV1dwUMKMGPDGgT2hnkmhexdp2CGd2193dSgTiI7HandYThFS4'),
  vector('AES256', 'CBC', '1234567890abcdefghijklmnopqrstuv', '1234567890abcdef',
    'xP3OO+FzTIhsawNFJaQPHobgfjZH8tcxesY6L0tZUoAtwxcSsHkwWOpPhlJUJWm8I2W5ySe1ePDRBTVONbES9HTroZgIkREeI1uKaubBpxJwsmH4Md1pTewBx8FUketIDX34LyRubVRnrM5OJ7DplA=='),
  vector('AES256', 'ECB', '1234567890abcdefghijklmnopqrstuv', '',
    'hYaYGOdgy9E/VdfE11T1shz4XUNTOy3ltmFq9uG8U8EWpZwtiiBAizBa/gDdfnH8TWWJ5DajZSGZ08J86R3atZebBAGiOkyr7vRarv/NEX1AKMIPX8X7wzexkSNHdO/ebVMpgbt6tdd6e3c+08X5gA=='),
  vector('AES256', 'GCM', '1234567890abcdefghijklmnopqrstuv', '123456789012',
    'XNc7nm5EyCS3WU8RVz3bcmJF+DLU5cLu4hGZe0YlykWOYY+NY5/DU6czsdEp3togBhprXh5ab+8BCuKjHqd+/WUTwIyzyBtSz75pWbhsMkVRhY1v0yhJiBdpKvEDEeoiPyEgfHDNPaxlkQfhvBxNnjB6Mi/jQ2pA'),
];

/** 每次创建配置，避免某条负向测试修改其它用例的输入。 */
function configFor(item: CryptoVector): EncryptionConfig {
  const config = new EncryptionConfig();
  config.enabled = true;
  config.algorithm = item.algorithm;
  config.mode = item.mode;
  config.padding = item.mode === 'GCM' ? 'NoPadding' : 'PKCS7';
  config.key = item.key;
  return config;
}

/** 负向测试先证明同配置正常密文能解密，环境错误不能冒充拒绝攻击。 */
async function assertDecrypted(item: CryptoVector): Promise<void> {
  const clear: Record<string, Object> = await MessageCryptoService.decrypt(configFor(item), item.ciphertext, item.iv);
  expect(clear['title'] as string).assertEqual('T');
  expect(clear['body'] as string).assertEqual('B');
  expect((clear['inboxContent'] as Object[]).length).assertEqual(2);
}

/** 原生集成套件：不 mock 加密、随机数、编码或 canIUse，不以 skip 掩盖设备能力缺失。 */
export default function cryptoTest() {
  describe('NativeCryptoTest', () => {
    beforeAll(() => {
      expect(canIUse('SystemCapability.Security.CryptoFramework.Rand')).assertTrue();
      expect(canIUse('SystemCapability.Security.CryptoFramework.Key.SymKey')).assertTrue();
      expect(canIUse('SystemCapability.Security.CryptoFramework.Cipher')).assertTrue();
    });
    it('generatesPrintableKeysForAllAesAlgorithms', 0, () => {
      const algorithms: string[] = ['AES128', 'AES192', 'AES256'];
      for (let i: number = 0; i < algorithms.length; i++) {
        const generated: string = EncryptionConfigService.generateKey(algorithms[i]);
        expect(EncryptionConfigService.utf8Length(generated))
          .assertEqual(EncryptionConfigService.expectedKeyBytes(algorithms[i]));
        expect(/^[A-Za-z0-9_-]+$/.test(generated)).assertTrue();
      }
    });
    // 各算法模式独立报告，某个模式失败不会阻止其它向量获得执行结果。
    for (let i: number = 0; i < CRYPTO_VECTORS.length; i++) {
      const item: CryptoVector = CRYPTO_VECTORS[i];
      it(`decrypts${item.algorithm}${item.mode}`, 0, async () => {
        await assertDecrypted(item);
      });
    }
    // CBC 和 GCM 的 IV 检查分别验证，必须命中明确的字节长度错误。
    const ivVectors: CryptoVector[] = [CRYPTO_VECTORS[0], CRYPTO_VECTORS[2]];
    for (let i: number = 0; i < ivVectors.length; i++) {
      const item: CryptoVector = ivVectors[i];
      it(`rejectsInvalid${item.mode}Iv`, 0, async () => {
        await assertDecrypted(item);
        let errorMessage: string = '';
        try {
          await MessageCryptoService.decrypt(configFor(item), item.ciphertext, 'short');
        } catch (err) {
          errorMessage = err instanceof Error ? err.message : String(err);
        }
        const expectedBytes: number = item.mode === 'CBC' ? 16 : 12;
        expect(errorMessage).assertEqual(`${item.mode} IV 必须为 ${expectedBytes} 个 UTF-8 字节`);
      });
    }
    it('rejectsTamperedGcmTag', 0, async () => {
      const item: CryptoVector = CRYPTO_VECTORS[2];
      await assertDecrypted(item);
      const base64 = new util.Base64Helper();
      const bytes: Uint8Array = base64.decodeSync(item.ciphertext);
      // 翻转认证标签的最后一位再编码，保证 Base64 有效且密文主体完全不变。
      bytes[bytes.length - 1] ^= 1;
      const tampered: string = base64.encodeToStringSync(bytes);
      expect(tampered === item.ciphertext).assertFalse();
      let rejected: boolean = false;
      try {
        await MessageCryptoService.decrypt(configFor(item), tampered, item.iv);
      } catch (err) {
        const errorMessage: string = err instanceof Error ? err.message : String(err);
        // 即使运行中能力变化，也不能将不支持环境当作认证拒绝。
        expect(errorMessage.includes('不支持')).assertFalse();
        rejected = true;
      }
      expect(rejected).assertTrue();
    });
  });
}
