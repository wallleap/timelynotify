import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { WatchCacheCipher } from './WatchCacheCipher';
import { WatchMessage, WatchSnapshot } from './WatchSyncProtocol';

const PROTECTED_PREFIX: string = 'TN-GCM-1:';
const CACHE_FILE: string = 'watch_notifications.json';

/** 手表私有缓存文件：先写临时文件，再替换正式文件，中断时保留上一份完整快照。 */
export class WatchCacheStore {
  private static filesDir: string = '';

  /** 由 Ability 在创建阶段注入模块私有目录。 */
  static initialize(context: common.Context): void {
    WatchCacheStore.filesDir = context.filesDir;
  }

  private static cachePath(): string {
    return `${WatchCacheStore.filesDir}/${CACHE_FILE}`;
  }

  private static temporaryPath(): string {
    return `${WatchCacheStore.filesDir}/${CACHE_FILE}.tmp`;
  }

  /** 快照有可读加密项时保护整个文件，包括来源、验证码和过期时间。 */
  private static needsProtection(snapshot: WatchSnapshot): boolean {
    return snapshot.messages.some((message: WatchMessage) => message.readable);
  }

  /** 读取缓存并剔除已经过期的通知；文件缺失或损坏均返回 null。 */
  static load(): WatchSnapshot | null {
    if (WatchCacheStore.filesDir.length === 0) {
      return null;
    }
    try {
      const path: string = WatchCacheStore.cachePath();
      if (!fs.accessSync(path)) {
        return null;
      }
      const stored = fs.readTextSync(path);
      const sealed = stored.startsWith(PROTECTED_PREFIX);
      const json = sealed ? WatchCacheCipher.open(stored.slice(PROTECTED_PREFIX.length)) : stored;
      const raw = JSON.parse(json) as Record<string, Object>;
      const snapshot: WatchSnapshot | null = WatchSnapshot.fromRaw(raw);
      // 旧版明文缓存仅允许普通通知与占位，禁止明文伪装成已授权的离线副本。
      if (snapshot === null || (!sealed && WatchCacheStore.needsProtection(snapshot))) {
        return null;
      }
      const now: number = Date.now();
      const valid: WatchMessage[] = [];
      for (let index: number = 0; index < snapshot.messages.length; index++) {
        if (!snapshot.messages[index].isExpired(now)) {
          valid.push(snapshot.messages[index]);
        }
      }
      snapshot.messages = valid;
      return snapshot;
    } catch (_error) {
      return null;
    }
  }

  /** 原子替换缓存；任一步失败都清理临时文件并由调用方保留旧快照。 */
  static save(snapshot: WatchSnapshot): boolean {
    if (WatchCacheStore.filesDir.length === 0) {
      return false;
    }
    const temporary: string = WatchCacheStore.temporaryPath();
    let file: fs.File | null = null;
    try {
      const json = JSON.stringify(snapshot);
      const stored = WatchCacheStore.needsProtection(snapshot) ? PROTECTED_PREFIX + WatchCacheCipher.seal(json) : json;
      file = fs.openSync(temporary, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      if (fs.writeSync(file.fd, stored) !== util.TextEncoder.create('utf-8').encodeInto(stored).length) {
        throw new Error('Incomplete watch cache write');
      }
      fs.closeSync(file);
      file = null;
      fs.renameSync(temporary, WatchCacheStore.cachePath());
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

  /** 冷启动时若因锁定、损坏等原因未能加载原缓存，仍需在撤销时销毁磁盘上的加密副本。 */
  static discardProtected(): void {
    if (!WatchCacheStore.filesDir) {
      return;
    }
    try {
      const path = WatchCacheStore.cachePath();
      if (fs.accessSync(path) && fs.readTextSync(path).startsWith(PROTECTED_PREFIX)) {
        WatchCacheStore.clear();
      }
    } catch (_error) {
      WatchCacheCipher.forget();
    }
  }

  /** 清除本机通知快照与可能残留的临时文件。 */
  static clear(): void {
    if (WatchCacheStore.filesDir.length === 0) {
      return;
    }
    WatchCacheCipher.forget();
    const paths: string[] = [WatchCacheStore.cachePath(), WatchCacheStore.temporaryPath()];
    for (let index: number = 0; index < paths.length; index++) {
      try {
        if (fs.accessSync(paths[index])) {
          fs.unlinkSync(paths[index]);
        }
      } catch (_error) {
      }
    }
  }
}
