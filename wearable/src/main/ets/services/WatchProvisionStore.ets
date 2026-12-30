import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { WatchCacheCipher } from './WatchCacheCipher';
import { WatchProvisioning, WATCH_DEFAULT_REGISTRATION_SKIPPED } from './WatchSyncProtocol';

const CIPHER_ALIAS: string = 'timelynotify.watch.provision.v1';
const FILE_PREFIX: string = 'TN-CFG-1:';
const FILE_NAME: string = 'watch_provisioning.json';

/** 独立推送配置的加密文件；与通知缓存使用不同密钥，清缓存不会丢失推送绑定。 */
export class WatchProvisionStore {
  private static filesDir: string = '';

  /** 由 Ability 创建阶段注入模块私有目录。 */
  static initialize(context: common.Context): void {
    WatchProvisionStore.filesDir = context.filesDir;
  }

  private static filePath(): string {
    return `${WatchProvisionStore.filesDir}/${FILE_NAME}`;
  }

  private static temporaryPath(): string {
    return `${WatchProvisionStore.filesDir}/${FILE_NAME}.tmp`;
  }

  /** 读取并验证完整配置；缺失、认证失败或结构异常均返回 null。 */
  static load(): WatchProvisioning | null {
    if (WatchProvisionStore.filesDir.length === 0) {
      return null;
    }
    try {
      const path: string = WatchProvisionStore.filePath();
      if (!fs.accessSync(path)) {
        return null;
      }
      const stored: string = fs.readTextSync(path);
      if (!stored.startsWith(FILE_PREFIX)) {
        return null;
      }
      const json: string = WatchCacheCipher.openAlias(CIPHER_ALIAS, stored.slice(FILE_PREFIX.length));
      return WatchProvisioning.fromRaw(JSON.parse(json) as Record<string, Object>);
    } catch (_error) {
      return null;
    }
  }

  /** 原子替换配置；空配置视为清除，并同时销毁配置专用密钥。 */
  static save(provisioning: WatchProvisioning): boolean {
    if (WatchProvisionStore.filesDir.length === 0) {
      return false;
    }
    // 旧版已跳过自注册的空配置继续按清除处理；一次性注册状态和默认入口仍须加密保存。
    if (provisioning.entries.length === 0 && !provisioning.disabled &&
      provisioning.defaultEntry === null &&
      provisioning.defaultRegistrationState === WATCH_DEFAULT_REGISTRATION_SKIPPED) {
      WatchProvisionStore.clear();
      return true;
    }
    const temporary: string = WatchProvisionStore.temporaryPath();
    let file: fs.File | null = null;
    try {
      const json: string = JSON.stringify(provisioning);
      const stored: string = FILE_PREFIX + WatchCacheCipher.sealAlias(CIPHER_ALIAS, json);
      file = fs.openSync(temporary, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      if (fs.writeSync(file.fd, stored) !== util.TextEncoder.create('utf-8').encodeInto(stored).length) {
        throw new Error('Incomplete watch provisioning write');
      }
      fs.closeSync(file);
      file = null;
      fs.renameSync(temporary, WatchProvisionStore.filePath());
      return true;
    } catch (_error) {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (_closeError) {
        }
      }
      try {
        if (fs.accessSync(temporary)) {
          fs.unlinkSync(temporary);
        }
      } catch (_cleanupError) {
      }
      return false;
    }
  }

  /** 删除配置文件并销毁独立配置密钥；不触碰通知缓存及手机端设置。 */
  static clear(): void {
    if (WatchProvisionStore.filesDir.length > 0) {
      const paths: string[] = [WatchProvisionStore.filePath(), WatchProvisionStore.temporaryPath()];
      for (let index: number = 0; index < paths.length; index++) {
        try {
          if (fs.accessSync(paths[index])) {
            fs.unlinkSync(paths[index]);
          }
        } catch (_error) {
        }
      }
    }
    WatchCacheCipher.forgetAlias(CIPHER_ALIAS);
  }
}
