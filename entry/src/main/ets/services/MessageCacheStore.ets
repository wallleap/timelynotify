import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppContextStore } from '../common/AppContextStore';
import { DOMAIN } from '../common/Constant';
import { NotifyMessage } from '../model/NotifyMessage';
import { compareNotifyOrder } from '../utils/NotifyIdentity';

const TAG: string = 'MsgCache';
const DB_NAME: string = 'timelynotify_msg.db';
const TABLE_MSG: string = 'notify_message';
const TABLE_META: string = 'sync_meta';

// 消息表：按 (device_key, id) 主键；timestamp 索引支持按时间倒序分页
const SQL_CREATE_MSG: string =
  `CREATE TABLE IF NOT EXISTS ${TABLE_MSG} (` +
  'device_key TEXT NOT NULL, ' +
  'id INTEGER NOT NULL, ' +
  'appid INTEGER NOT NULL DEFAULT 0, ' +
  'title TEXT NOT NULL DEFAULT \'\', ' +
  'body TEXT NOT NULL DEFAULT \'\', ' +
  // Markdown 原文与纯文本正文分开落库，详情重开不依赖已清理的远端副本。
  'markdown TEXT NOT NULL DEFAULT \'\', ' +
  'subtitle TEXT NOT NULL DEFAULT \'\', ' +
  'priority INTEGER NOT NULL DEFAULT 0, ' +
  'date TEXT NOT NULL DEFAULT \'\', ' +
  'created_at TEXT NOT NULL DEFAULT \'\', ' +
  'timestamp INTEGER NOT NULL DEFAULT 0, ' +
  'icon TEXT NOT NULL DEFAULT \'\', ' +
  'image TEXT NOT NULL DEFAULT \'\', ' +
  // inboxContent 序列化为 JSON 字符串存储
  'inbox_content TEXT NOT NULL DEFAULT \'\', ' +
  // 通知分组标识（对应 NotifyMessage.group；不能用 group 命名，SQL 保留字）
  'group_key TEXT NOT NULL DEFAULT \'\', ' +
  // 点击跳转 URL（对应 NotifyMessage.url，来自 extras.url）
  'url TEXT NOT NULL DEFAULT \'\', ' +
  // 待复制文本（对应 NotifyMessage.copy，来自 extras.copy 或加密载荷 copy）
  'copy TEXT NOT NULL DEFAULT \'\', ' +
  // 是否自动复制（对应 NotifyMessage.autoCopy，来自 extras.autocopy 或加密载荷 autoCopy）
  'auto_copy INTEGER NOT NULL DEFAULT 0, ' +
  // 保存加密标记与原始密文，便于远程历史删除后仍可在本地更换 Key 重新解密。
  'encrypted INTEGER NOT NULL DEFAULT 0, ' +
  'ciphertext TEXT NOT NULL DEFAULT \'\', ' +
  'iv TEXT NOT NULL DEFAULT \'\', ' +
  // Bark id（extras.id）：服务端 delete=1 删除流水的 extraIds 墓碑按它定位本地副本
  'extra_id INTEGER NOT NULL DEFAULT 0, ' +
  // Bark 归档策略及 ttl 的绝对过期时间；旧记录默认继续保留且永不过期。
  'archive INTEGER NOT NULL DEFAULT 1, ' +
  'expires_at INTEGER NOT NULL DEFAULT 0, ' +
  'PRIMARY KEY (device_key, id)' +
  ')';

const SQL_CREATE_MSG_INDEX: string =
  `CREATE INDEX IF NOT EXISTS idx_msg_dev_ts ON ${TABLE_MSG}(device_key, timestamp DESC)`;
const SQL_CREATE_EXTRA_ID_INDEX: string =
  `CREATE INDEX IF NOT EXISTS idx_msg_dev_extra ON ${TABLE_MSG}(device_key, extra_id)`;

// 同步元信息：每设备的最大消息 id、删除流水游标与一次性历史播种进度
const SQL_CREATE_META: string =
  `CREATE TABLE IF NOT EXISTS ${TABLE_META} (` +
  'device_key TEXT PRIMARY KEY, ' +
  'max_id INTEGER NOT NULL DEFAULT 0, ' +
  'del_cursor INTEGER NOT NULL DEFAULT 0, ' +
  'history_cursor INTEGER NOT NULL DEFAULT 0, ' +
  'history_complete INTEGER NOT NULL DEFAULT 0, ' +
  'last_sync_at INTEGER NOT NULL DEFAULT 0' +
  ')';

/**
 * 同步元信息：
 * - maxId：已写入本地的最大消息 id，历史播种完成后用于增量同步；
 * - delCursor：服务端删除流水游标；
 * - historyCursor：首次历史播种已安全落盘的最后一条 id；
 * - historyComplete：服务端明确返回历史末尾后才置为 true。
 */
export class SyncMeta {
  maxId: number = 0;
  delCursor: number = 0;
  historyCursor: number = 0;
  historyComplete: boolean = false;
}

/** 撤销删除的安全写回结果；已存在的新记录不会被旧快照覆盖。 */
export interface RestoreMessagesResult {
  ok: boolean;
  restored: number;
  skipped: number;
}

/** 分组加载结果：合并后的消息列表 + 每个 group_key 的真实总数 */
export interface GroupedLoadResult {
  messages: NotifyMessage[];
  totals: Map<string, number>;
}

/** (deviceKey, id) 对，用于跨服务器精确删除（不同服务器 id 空间独立） */
export interface DeviceIdPair {
  deviceKey: string;
  id: number;
}

function formatError(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  return String(err);
}

// 将 NotifyMessage 转为 RDB 行（ValuesBucket）
function toBucket(deviceKey: string, m: NotifyMessage): relationalStore.ValuesBucket {
  const bucket: relationalStore.ValuesBucket = {
    'device_key': deviceKey,
    'id': m.id,
    'appid': m.appid,
    'title': m.title,
    'body': m.body,
    'markdown': m.markdown,
    'subtitle': m.subtitle,
    'priority': m.priority,
    'date': m.date,
    'created_at': m.createdAt,
    'timestamp': m.timestamp,
    'icon': m.icon,
    'image': m.image,
    'inbox_content': JSON.stringify(m.inboxContent),
    'group_key': m.group,
    'url': m.url,
    'copy': m.copy,
    'auto_copy': m.autoCopy ? 1 : 0,
    'encrypted': m.encrypted ? 1 : 0,
    'ciphertext': m.ciphertext,
    'iv': m.iv,
    'extra_id': m.extraId,
    'archive': m.archive ? 1 : 0,
    'expires_at': m.expiresAt,
  };
  return bucket;
}

// 从 ResultSet 当前行构造 NotifyMessage
// ResultSet.getXxx / getColumnIndex 等方法可能抛异常（列缺失/类型不匹配/游标失效），
// 包裹整个读取过程：异常时记录日志并抛出，让调用方感知数据损坏而非静默返回半截对象
function rowToMessage(rs: relationalStore.ResultSet): NotifyMessage {
  const m: NotifyMessage = new NotifyMessage();
  try {
    m.id = rs.getLong(rs.getColumnIndex('id'));
    m.appid = rs.getLong(rs.getColumnIndex('appid'));
    m.title = rs.getString(rs.getColumnIndex('title'));
    m.body = rs.getString(rs.getColumnIndex('body'));
    m.markdown = rs.getString(rs.getColumnIndex('markdown'));
    m.subtitle = rs.getString(rs.getColumnIndex('subtitle'));
    m.priority = rs.getLong(rs.getColumnIndex('priority'));
    m.date = rs.getString(rs.getColumnIndex('date'));
    m.createdAt = rs.getString(rs.getColumnIndex('created_at'));
    m.timestamp = rs.getLong(rs.getColumnIndex('timestamp'));
    m.icon = rs.getString(rs.getColumnIndex('icon'));
    m.image = rs.getString(rs.getColumnIndex('image'));
    m.group = rs.getString(rs.getColumnIndex('group_key'));
    m.url = rs.getString(rs.getColumnIndex('url'));
    m.copy = rs.getString(rs.getColumnIndex('copy'));
    m.autoCopy = rs.getLong(rs.getColumnIndex('auto_copy')) === 1;
    m.encrypted = rs.getLong(rs.getColumnIndex('encrypted')) === 1;
    m.ciphertext = rs.getString(rs.getColumnIndex('ciphertext'));
    m.iv = rs.getString(rs.getColumnIndex('iv'));
    m.extraId = rs.getLong(rs.getColumnIndex('extra_id'));
    m.archive = rs.getLong(rs.getColumnIndex('archive')) === 1;
    m.expiresAt = rs.getLong(rs.getColumnIndex('expires_at'));
    m.deviceKey = rs.getString(rs.getColumnIndex('device_key'));
    const inboxStr: string = rs.getString(rs.getColumnIndex('inbox_content'));
    if (inboxStr && inboxStr.length > 0) {
      try {
        const parsed: Object = JSON.parse(inboxStr);
        if (parsed instanceof Array) {
          const parsedArr: Object[] = parsed as Object[];
          const arr: string[] = [];
          for (let i = 0; i < parsedArr.length; i++) {
            if (typeof parsedArr[i] === 'string') {
              arr.push(parsedArr[i] as string);
            }
          }
          m.inboxContent = arr;
        }
      } catch (_ignore) {
        m.inboxContent = [];
      }
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    hilog.error(DOMAIN, TAG, 'rowToMessage 读取失败：%{public}s', msg);
    // arkts-limited-throw：仅允许 throw Error 实例
    throw err instanceof Error ? err : new Error(msg);
  }
  // 占位文案以落库时语言持久化；读取时按当前语言重物化，避免切换语言后列表残留旧语言
  m.rematerializePlaceholderText();
  return m;
}

/**
 * 消息本地缓存（关系型数据库 SQLite）。
 * 按 device_key 隔离，缓存优先于网络渲染；远程通知迁移完成后由本地缓存承载历史展示。
 * 单例 + 静态方法风格，与项目其它服务层一致。
 */
export class MessageCacheStore {
  private static store: relationalStore.RdbStore | null = null;
  // 首次并发读取共享建表与迁移任务，避免在同一数据库上重复初始化。
  private static opening: Promise<relationalStore.RdbStore | null> | null = null;

  /**
   * 旧库结构迁移。
   * v1 建表时漏了分组标识列，导致从缓存读出的消息 group 恒为空、列表分组失效；
   * v2 补充跳转链接 url 列；v3 为同步元信息增加一次性历史播种进度；
   * v4 补充加密状态 encrypted 列，供解密后的消息显示状态标签；
   * v5 补充 ciphertext/iv 列，使远程记录迁移删除后仍可在本地重新解密；
   * v6 补充 archive/expires_at，接入 Bark isArchive 与 ttl，旧记录默认永久保留。
   * v7 拆分 icon/image；旧版 image 实际保存的是远程 icon，迁移到新 icon 列。
   * v8 补充 extra_id 列（Bark id），供删除流水 extraIds 墓碑按 extras.id 定位本地副本。
   * v9 仅补充 markdown 原文列；旧行默认为空，保留全部历史和同步游标。
   * 检测到缺失列时逐列补齐：
   * - group_key 缺失：旧行分组无法回填，清空消息与元信息，让下次同步走 after=0 全量重新播种；
   * - url 缺失：仅补列即可，旧行本无 url（历史事实），无需清库重播种。
   * - encrypted 缺失：旧行无法判断原始消息是否携带密文，清空消息与元信息后重新播种。
   */
  private static async migrateSchema(db: relationalStore.RdbStore): Promise<void> {
    try {
      const rs: relationalStore.ResultSet =
        await db.querySql(`PRAGMA table_info(${TABLE_MSG})`);
      let hasGroupKey: boolean = false;
      let hasUrl: boolean = false;
      let hasCopy: boolean = false;
      let hasAutoCopy: boolean = false;
      let hasEncrypted: boolean = false;
      let hasCiphertext: boolean = false;
      let hasIv: boolean = false;
      let hasArchive: boolean = false;
      let hasExpiresAt: boolean = false;
      let hasIcon: boolean = false;
      let hasExtraId: boolean = false;
      let hasMarkdown: boolean = false;
      if (rs.goToFirstRow()) {
        const nameIndex: number = rs.getColumnIndex('name');
        do {
          const col: string = rs.getString(nameIndex);
          if (col === 'group_key') {
            hasGroupKey = true;
          } else if (col === 'url') {
            hasUrl = true;
          } else if (col === 'copy') {
            hasCopy = true;
          } else if (col === 'auto_copy') {
            hasAutoCopy = true;
          } else if (col === 'encrypted') {
            hasEncrypted = true;
          } else if (col === 'ciphertext') {
            hasCiphertext = true;
          } else if (col === 'iv') {
            hasIv = true;
          } else if (col === 'archive') {
            hasArchive = true;
          } else if (col === 'expires_at') {
            hasExpiresAt = true;
          } else if (col === 'icon') {
            hasIcon = true;
          } else if (col === 'extra_id') {
            hasExtraId = true;
          } else if (col === 'markdown') {
            hasMarkdown = true;
          }
        } while (rs.goToNextRow());
      }
      rs.close();
      // group_key 缺失：清空本地缓存重新播种（元信息一并清空，等价于一次 forceFull）
      if (!hasGroupKey) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 group_key 列并清空旧缓存');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN group_key TEXT NOT NULL DEFAULT ''`);
        await db.executeSql(`DELETE FROM ${TABLE_MSG}`);
        await db.executeSql(`DELETE FROM ${TABLE_META}`);
      }
      // url 缺失：仅补列，保留已有数据
      if (!hasUrl) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 url 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN url TEXT NOT NULL DEFAULT ''`);
      }
      if (!hasCopy) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 copy 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN copy TEXT NOT NULL DEFAULT ''`);
      }
      if (!hasAutoCopy) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 auto_copy 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN auto_copy INTEGER NOT NULL DEFAULT 0`);
      }
      if (!hasEncrypted) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 encrypted 列并清空旧缓存');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN encrypted INTEGER NOT NULL DEFAULT 0`);
        await db.executeSql(`DELETE FROM ${TABLE_MSG}`);
        await db.executeSql(`DELETE FROM ${TABLE_META}`);
      }
      if (!hasCiphertext) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 ciphertext 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN ciphertext TEXT NOT NULL DEFAULT ''`);
      }
      if (!hasIv) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 iv 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN iv TEXT NOT NULL DEFAULT ''`);
      }
      if (!hasArchive) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 archive 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN archive INTEGER NOT NULL DEFAULT 1`);
      }
      if (!hasExpiresAt) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 expires_at 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN expires_at INTEGER NOT NULL DEFAULT 0`);
      }
      if (!hasIcon) {
        hilog.info(DOMAIN, TAG, '迁移：拆分 notify_message icon/image 字段');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN icon TEXT NOT NULL DEFAULT ''`);
        // 旧客户端把 extras.icon 写入 image；迁移后恢复为 icon，避免被误当作正文大图。
        await db.executeSql(
          `UPDATE ${TABLE_MSG} SET icon=image, image='' WHERE icon='' AND image<>''`);
      }
      // extra_id 缺失：仅补列即可。旧行的 Bark id 无从回填（历史事实），重新同步落库后会自动写入；
      // 残留影响是补列前已落库的消息无法被后续的 extras.id 墓碑命中删除，可接受，无需清库。
      if (!hasExtraId) {
        hilog.info(DOMAIN, TAG, '迁移：notify_message 补充 extra_id 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN extra_id INTEGER NOT NULL DEFAULT 0`);
      }

      // Markdown 缺失仅补列；旧通知原文无法凭正文推断，不清库或重置同步游标。
      if (!hasMarkdown) {
        await db.executeSql(
          `ALTER TABLE ${TABLE_MSG} ADD COLUMN markdown TEXT NOT NULL DEFAULT ''`);
      }

      // 旧版本的 max_id 只代表“已拉到的最新消息”，不能证明历史已完整。
      // 因此迁移后默认 history_complete=0，保留缓存并从 id=0 补齐一次完整历史。
      const metaRs: relationalStore.ResultSet =
        await db.querySql(`PRAGMA table_info(${TABLE_META})`);
      let hasHistoryCursor: boolean = false;
      let hasHistoryComplete: boolean = false;
      if (metaRs.goToFirstRow()) {
        const nameIndex: number = metaRs.getColumnIndex('name');
        do {
          const col: string = metaRs.getString(nameIndex);
          if (col === 'history_cursor') {
            hasHistoryCursor = true;
          } else if (col === 'history_complete') {
            hasHistoryComplete = true;
          }
        } while (metaRs.goToNextRow());
      }
      metaRs.close();
      if (!hasHistoryCursor) {
        hilog.info(DOMAIN, TAG, '迁移：sync_meta 补充 history_cursor 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_META} ADD COLUMN history_cursor INTEGER NOT NULL DEFAULT 0`);
      }
      if (!hasHistoryComplete) {
        hilog.info(DOMAIN, TAG, '迁移：sync_meta 补充 history_complete 列');
        await db.executeSql(
          `ALTER TABLE ${TABLE_META} ADD COLUMN history_complete INTEGER NOT NULL DEFAULT 0`);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'migrateSchema 失败：%{public}s', formatError(err));
      // 迁移未完成的连接不能交给业务查询，交由初始化入口清理并允许后续重试。
      throw err instanceof Error ? err : new Error(formatError(err));
    }
  }

  private static async getStore(): Promise<relationalStore.RdbStore | null> {
    if (MessageCacheStore.store) {
      return MessageCacheStore.store;
    }
    if (!MessageCacheStore.opening) {
      MessageCacheStore.opening = MessageCacheStore.openStore();
    }
    const pending: Promise<relationalStore.RdbStore | null> = MessageCacheStore.opening;
    try {
      return await pending;
    } finally {
      // 多个等待者陆续返回时，不清除后来新建的重试任务。
      if (MessageCacheStore.opening === pending) {
        MessageCacheStore.opening = null;
      }
    }
  }

  /** 初始化全部成功后才发布实例；失败连接释放后返回 null，保留现有调用方的错误处理。 */
  private static async openStore(): Promise<relationalStore.RdbStore | null> {
    const ctx = AppContextStore.getInstance().getContext();
    if (!ctx) {
      hilog.error(DOMAIN, TAG, 'getStore 无法获取 context');
      return null;
    }
    let db: relationalStore.RdbStore | null = null;
    try {
      const config: relationalStore.StoreConfig = {
        name: DB_NAME,
        securityLevel: relationalStore.SecurityLevel.S1,
      };
      db = await relationalStore.getRdbStore(ctx, config);
      await db.executeSql(SQL_CREATE_MSG);
      await db.executeSql(SQL_CREATE_MSG_INDEX);
      await db.executeSql(SQL_CREATE_META);
      await MessageCacheStore.migrateSchema(db);
      // extra_id 索引须在 migrateSchema 之后创建：旧库由迁移补列，提前创建会因列不存在而失败。
      await db.executeSql(SQL_CREATE_EXTRA_ID_INDEX);
      MessageCacheStore.store = db;
      return db;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'getRdbStore 失败：%{public}s', formatError(err));
      if (db) {
        try {
          await db.close();
        } catch (closeErr) {
          hilog.warn(DOMAIN, TAG, '关闭初始化失败的数据库失败：%{public}s', formatError(closeErr));
        }
      }
      return null;
    }
  }

  // 加载某设备最新 N 条消息（按 timestamp 倒序，新→旧），用于冷启动首屏
  static async loadLatest(deviceKey: string, limit: number): Promise<NotifyMessage[]> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return [];
    }
    const list: NotifyMessage[] = [];
    try {
      const sql: string =
        `SELECT * FROM ${TABLE_MSG} WHERE device_key=? ORDER BY timestamp DESC, id DESC LIMIT ?`;
      const rs: relationalStore.ResultSet = await db.querySql(sql, [deviceKey, limit]);
      if (rs.goToFirstRow()) {
        do {
          list.push(rowToMessage(rs));
        } while (rs.goToNextRow());
      }
      rs.close();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadLatest 失败：%{public}s', formatError(err));
    }
    return list;
  }

  /** 按完整本地来源键及数字 ID 查找未过期的通知，不受列表分页限制。 */
  static async loadByDeviceAndId(deviceKey: string, id: number): Promise<NotifyMessage | null> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return null;
    }
    try {
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT * FROM ${TABLE_MSG} WHERE device_key=? AND id=? ` +
        `AND (expires_at=0 OR expires_at>?) LIMIT 1`, [deviceKey, id, Date.now()]);
      try {
        return rs.goToFirstRow() ? rowToMessage(rs) : null;
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadByDeviceAndId 失败：%{public}s', formatError(err));
      return null;
    }
  }

  /** 不传 ID 时读取来源内全部未过期历史；传入时只读已选 ID，空数组不能退化为全量。 */
  static async loadAllForExport(deviceKey: string, selectedIds?: number[]): Promise<NotifyMessage[] | null> {
    // 在首次 await 前固定去重后的有效 ID，避免外部数组变化扩大读取范围。
    const ids: number[] | undefined = selectedIds === undefined ? undefined :
      Array.from(new Set<number>(selectedIds.filter((id: number) => Number.isSafeInteger(id))));
    if (ids !== undefined && ids.length === 0) return [];
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return null;
    }
    try {
      const messages: NotifyMessage[] = [];
      // 各批使用同一过期判断时刻；不额外开启跨批事务或修改数据库结构。
      const now: number = Date.now();
      const batches: number[][] = [];
      if (ids === undefined) {
        batches.push([]);
      } else {
        for (let offset: number = 0; offset < ids.length; offset += 500) {
          batches.push(ids.slice(offset, offset + 500));
        }
      }
      for (const batch of batches) {
        const idClause: string = ids === undefined ? '' : `AND id IN (${batch.map(() => '?').join(',')}) `;
        const args: Array<string | number> = [deviceKey, ...batch, now];
        const sql: string = `SELECT * FROM ${TABLE_MSG} WHERE device_key=? ` + idClause +
          `AND (expires_at=0 OR expires_at>?) ORDER BY timestamp DESC, id DESC`;
        const rs: relationalStore.ResultSet = await db.querySql(sql, args);
        try {
          if (rs.goToFirstRow()) {
            do {
              messages.push(rowToMessage(rs));
            } while (rs.goToNextRow());
          }
        } finally {
          rs.close();
        }
      }
      // 输入顺序和批次边界不改变原有来源内的时间、ID 倒序。
      messages.sort(compareNotifyOrder);
      return messages;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadAllForExport 失败：%{public}s', formatError(err));
      return null;
    }
  }

  /** 全部视图按本地消息发现来源，不依赖仍有效的服务器配置；失败不能冒充空库。 */
  static async getStoredSourceKeys(): Promise<string[] | null> {
    const db = await MessageCacheStore.getStore();
    if (!db) return null;
    try {
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT DISTINCT device_key FROM ${TABLE_MSG} WHERE expires_at=0 OR expires_at>? ` +
        `ORDER BY device_key ASC`, [Date.now()]);
      const keys: string[] = [];
      try {
        if (rs.goToFirstRow()) {
          const index: number = rs.getColumnIndex('device_key');
          do {
            keys.push(rs.getString(index));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
      return keys;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getStoredSourceKeys 失败：%{public}s', formatError(err));
      return null;
    }
  }

  /** 导出数据库中所有来源的未过期通知，包括当前已不在服务器列表中的历史。 */
  static async loadEveryStoredForExport(): Promise<NotifyMessage[] | null> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return null;
    }
    try {
      const sql: string = `SELECT * FROM ${TABLE_MSG} ` +
        `WHERE expires_at=0 OR expires_at>? ORDER BY timestamp DESC, id DESC, device_key DESC`;
      const rs: relationalStore.ResultSet = await db.querySql(sql, [Date.now()]);
      const messages: NotifyMessage[] = [];
      try {
        if (rs.goToFirstRow()) {
          do {
            messages.push(rowToMessage(rs));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
      return messages;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadEveryStoredForExport 失败：%{public}s', formatError(err));
      return null;
    }
  }

  /**
   * 分组加载：每个 group_key 取最新 perGroupLimit 条，合并按 timestamp DESC 排序。
   * 同时返回每个 group_key 的真实总数，用于徽标显示。
   * 无 group_key（空串）的消息也按 perGroupLimit 截断，作为单条 section 展示。
   */
  static async loadGroupedLatest(deviceKey: string, perGroupLimit: number): Promise<GroupedLoadResult> {
    const db = await MessageCacheStore.getStore();
    const emptyResult: GroupedLoadResult = {
      messages: [] as NotifyMessage[],
      totals: new Map<string, number>(),
    };
    if (!db) {
      return emptyResult;
    }
    try {
      // 1) 查询所有 distinct group_key（含空串代表无分组）
      const keys: string[] = [];
      const rsKeys: relationalStore.ResultSet = await db.querySql(
        `SELECT DISTINCT group_key FROM ${TABLE_MSG} WHERE device_key=?`, [deviceKey]);
      if (rsKeys.goToFirstRow()) {
        const idx: number = rsKeys.getColumnIndex('group_key');
        do {
          keys.push(rsKeys.getString(idx));
        } while (rsKeys.goToNextRow());
      }
      rsKeys.close();
      if (keys.length === 0) {
        return emptyResult;
      }

      // 2) 对每个 group_key 查询最新 perGroupLimit 条 + 总数
      const totals: Map<string, number> = new Map<string, number>();
      const all: NotifyMessage[] = [];
      for (let i = 0; i < keys.length; i++) {
        const gk: string = keys[i];
        // 最新 perGroupLimit 条
        const rs: relationalStore.ResultSet = await db.querySql(
          `SELECT * FROM ${TABLE_MSG} WHERE device_key=? AND group_key=? ` +
          `ORDER BY timestamp DESC, id DESC LIMIT ?`,
          [deviceKey, gk, perGroupLimit]);
        if (rs.goToFirstRow()) {
          do {
            all.push(rowToMessage(rs));
          } while (rs.goToNextRow());
        }
        rs.close();
        // 该 group_key 总数
        const rsCnt: relationalStore.ResultSet = await db.querySql(
          `SELECT COUNT(*) AS cnt FROM ${TABLE_MSG} WHERE device_key=? AND group_key=?`,
          [deviceKey, gk]);
        let cnt: number = 0;
        if (rsCnt.goToFirstRow()) {
          cnt = rsCnt.getLong(rsCnt.getColumnIndex('cnt'));
        }
        rsCnt.close();
        totals.set(gk, cnt);
      }

      // 3) 合并后按 timestamp DESC（新→旧）整体排序
      all.sort(compareNotifyOrder);
      const result: GroupedLoadResult = { messages: all, totals };
      return result;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadGroupedLatest 失败：%{public}s', formatError(err));
      return emptyResult;
    }
  }

  /**
   * 加载某 group_key 下比 beforeId 更老的 N 条（id < beforeId，按 id 倒序）。
   * 用于组内"加载更多"按钮。
   */
  static async loadGroupOlder(deviceKey: string, groupKey: string,
    beforeId: number, limit: number): Promise<NotifyMessage[]> {
    const db = await MessageCacheStore.getStore();
    if (!db || beforeId <= 0) {
      return [];
    }
    const list: NotifyMessage[] = [];
    try {
      const sql: string =
        `SELECT * FROM ${TABLE_MSG} WHERE device_key=? AND group_key=? AND id < ? ` +
        `ORDER BY id DESC LIMIT ?`;
      const rs: relationalStore.ResultSet =
        await db.querySql(sql, [deviceKey, groupKey, beforeId, limit]);
      if (rs.goToFirstRow()) {
        do {
          list.push(rowToMessage(rs));
        } while (rs.goToNextRow());
      }
      rs.close();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadGroupOlder 失败：%{public}s', formatError(err));
    }
    return list;
  }

  /**
   * 查询某设备所有 group_key 的真实总数（含空串代表无分组）。
   * 用于增量同步后刷新 groupTotals，而不重拉消息。
   */
  static async getGroupTotals(deviceKey: string): Promise<Map<string, number>> {
    const totals: Map<string, number> = new Map<string, number>();
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return totals;
    }
    try {
      const sql: string =
        `SELECT group_key, COUNT(*) AS cnt FROM ${TABLE_MSG} WHERE device_key=? GROUP BY group_key`;
      const rs: relationalStore.ResultSet = await db.querySql(sql, [deviceKey]);
      if (rs.goToFirstRow()) {
        const keyIdx: number = rs.getColumnIndex('group_key');
        const cntIdx: number = rs.getColumnIndex('cnt');
        do {
          totals.set(rs.getString(keyIdx), rs.getLong(cntIdx));
        } while (rs.goToNextRow());
      }
      rs.close();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getGroupTotals 失败：%{public}s', formatError(err));
    }
    return totals;
  }

  // 批量写入消息（主键冲突时替换，upsert 语义）
  // 注：batchInsert 不支持冲突解决参数，故用 insert 循环 + ON_CONFLICT_REPLACE
  static async upsertMessages(deviceKey: string, messages: NotifyMessage[]): Promise<boolean> {
    if (!messages || messages.length === 0) {
      return true;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return false;
    }
    let transaction: relationalStore.Transaction | null = null;
    try {
      // 整页原子落库：只有提交成功后调用方才可确认并删除远端副本。
      transaction = await db.createTransaction();
      const now: number = Date.now();
      for (let i = 0; i < messages.length; i++) {
        const message: NotifyMessage = messages[i];
        if (!message.archive || message.isExpired(now)) {
          // 非归档或已过期消息可能已有旧缓存，必须同步移除以保证重解密后策略生效。
          await transaction.execute(
            `DELETE FROM ${TABLE_MSG} WHERE device_key=? AND id=?`, [deviceKey, message.id]);
          continue;
        }
        const bucket: relationalStore.ValuesBucket = toBucket(deviceKey, message);
        await transaction.insert(TABLE_MSG, bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
      }
      await transaction.commit();
      return true;
    } catch (err) {
      if (transaction) {
        try {
          await transaction.rollback();
        } catch (rollbackErr) {
          hilog.warn(DOMAIN, TAG, 'upsertMessages 回滚失败：%{public}s', formatError(rollbackErr));
        }
      }
      hilog.warn(DOMAIN, TAG, 'upsertMessages 失败：%{public}s', formatError(err));
      return false;
    }
  }

  /**
   * 撤销删除时只补回当前缺失的记录，绝不覆盖同步链路刚写入的新版本。
   * 已过期或非归档消息不再恢复；返回整体事务状态与可展示的恢复/跳过数量。
   */
  static async restoreMessagesIfAbsent(deviceKey: string,
    messages: NotifyMessage[]): Promise<RestoreMessagesResult> {
    const result: RestoreMessagesResult = { ok: true, restored: 0, skipped: 0 };
    if (!messages || messages.length === 0) {
      return result;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) {
      result.ok = false;
      return result;
    }
    let transaction: relationalStore.Transaction | null = null;
    try {
      transaction = await db.createTransaction();
      const now: number = Date.now();
      for (let i = 0; i < messages.length; i++) {
        const message: NotifyMessage = messages[i];
        if (!message.archive || message.isExpired(now)) {
          result.skipped++;
          continue;
        }
        const bucket: relationalStore.ValuesBucket = toBucket(deviceKey, message);
        await transaction.insert(TABLE_MSG, bucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE);
        result.restored++;
      }
      await transaction.commit();
      return result;
    } catch (err) {
      if (transaction) {
        try {
          await transaction.rollback();
        } catch (rollbackErr) {
          hilog.warn(DOMAIN, TAG, 'restoreMessagesIfAbsent 回滚失败：%{public}s', formatError(rollbackErr));
        }
      }
      hilog.warn(DOMAIN, TAG, 'restoreMessagesIfAbsent 失败：%{public}s', formatError(err));
      return { ok: false, restored: 0, skipped: 0 };
    }
  }

  /** 清理所有设备中已经达到 ttl 的本地历史，返回实际删除条数。 */
  static async purgeExpired(now: number = Date.now()): Promise<number> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return 0;
    }
    try {
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT COUNT(*) AS cnt FROM ${TABLE_MSG} WHERE expires_at>0 AND expires_at<=?`, [now]);
      let count: number = 0;
      if (rs.goToFirstRow()) {
        count = rs.getLong(rs.getColumnIndex('cnt'));
      }
      rs.close();
      if (count > 0) {
        await db.executeSql(
          `DELETE FROM ${TABLE_MSG} WHERE expires_at>0 AND expires_at<=?`, [now]);
      }
      return count;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'purgeExpired 失败：%{public}s', formatError(err));
      return -1;
    }
  }

  /** 读取某设备全部仍保留原始密文的通知，供 Key 或算法变更后在本地重新解密。 */
  static async loadEncryptedMessages(deviceKey: string): Promise<NotifyMessage[]> {
    const db = await MessageCacheStore.getStore();
    const messages: NotifyMessage[] = [];
    if (!db) {
      return messages;
    }
    try {
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT * FROM ${TABLE_MSG} WHERE device_key=? AND ciphertext<>'' ORDER BY id ASC`, [deviceKey]);
      if (rs.goToFirstRow()) {
        do {
          messages.push(rowToMessage(rs));
        } while (rs.goToNextRow());
      }
      rs.close();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadEncryptedMessages 失败：%{public}s', formatError(err));
    }
    return messages;
  }

  /** 单条及多选删除按复合主键检查失败项，避免读取当前视图的全部失败历史。 */
  static async loadDecryptionFailuresByPairs(deviceKeys: string[], pairs: DeviceIdPair[]): Promise<NotifyMessage[]> {
    const messages: NotifyMessage[] = [];
    const visible: Set<string> = new Set<string>(deviceKeys);
    const idsByDevice: Map<string, Set<number>> = new Map<string, Set<number>>();
    for (const pair of pairs) {
      if (visible.has(pair.deviceKey)) {
        const ids: Set<number> = idsByDevice.get(pair.deviceKey) ?? new Set<number>();
        ids.add(pair.id);
        idsByDevice.set(pair.deviceKey, ids);
      }
    }
    if (idsByDevice.size === 0) {
      return messages;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) {
      throw new Error('无法读取待删除通知');
    }
    // 每批最多 500 个 ID，避免多选数千条时超过 SQL 绑定参数限制。
    const batchSize: number = 500;
    const keys: string[] = Array.from(idsByDevice.keys());
    for (const deviceKey of keys) {
      const ids: number[] = Array.from(idsByDevice.get(deviceKey)!);
      for (let offset: number = 0; offset < ids.length; offset += batchSize) {
        const batch: number[] = ids.slice(offset, offset + batchSize);
        const placeholders: string = batch.map(() => '?').join(',');
        const args: Array<string | number> = [deviceKey, ...batch];
        const rs: relationalStore.ResultSet = await db.querySql(
          `SELECT * FROM ${TABLE_MSG} WHERE device_key=? AND id IN (${placeholders})`, args);
        try {
          if (rs.goToFirstRow()) {
            do {
              const message: NotifyMessage = rowToMessage(rs);
              if (message.isDecryptionFailed()) {
                messages.push(message);
              }
            } while (rs.goToNextRow());
          }
        } finally {
          rs.close();
        }
      }
    }
    return messages;
  }

  /** 整组及全部删除读取失败项；数据库不可用或读取失败必须拒绝，避免跳过远端检查。 */
  static async loadDecryptionFailures(deviceKeys: string[], groupKey: string | null = null): Promise<NotifyMessage[]> {
    const messages: NotifyMessage[] = [];
    if (deviceKeys.length === 0) {
      return messages;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) {
      throw new Error('无法读取待删除通知');
    }
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      // 占位文案按语言变体匹配：同时命中历史中文行与当前语言写入的行
      const titleVariants: string[] = NotifyMessage.encryptionTitleVariants();
      const bodyVariants: string[] = NotifyMessage.decryptionBodyVariants();
      const titleHolders: string = titleVariants.map(() => '?').join(',');
      const bodyHolders: string = bodyVariants.map(() => '?').join(',');
      const args: string[] = [...deviceKeys, ...titleVariants, ...bodyVariants];
      let sql: string = `SELECT * FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) ` +
        `AND encrypted=1 AND ciphertext<>'' AND title IN (${titleHolders}) AND body IN (${bodyHolders})`;
      if (groupKey !== null) {
        sql += ' AND group_key=?';
        args.push(groupKey);
      }
      const rs: relationalStore.ResultSet = await db.querySql(sql, args);
      try {
        if (rs.goToFirstRow()) {
          do {
            const message: NotifyMessage = rowToMessage(rs);
            if (message.isDecryptionFailed()) {
              messages.push(message);
            }
          } while (rs.goToNextRow());
        }
      } finally {
        // 失败项未完整读出时，页面中止删除；异常路径也必须释放结果集。
        rs.close();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadDecryptionFailures 失败：%{public}s', formatError(err));
      throw err instanceof Error ? err : new Error(formatError(err));
    }
    return messages;
  }

  /** 删除一个或多个设备中指定分组的全部本地通知，返回实际删除条数。 */
  static async deleteGroup(deviceKeys: string[], groupKey: string): Promise<number> {
    const db = await MessageCacheStore.getStore();
    if (!db || deviceKeys.length === 0) {
      return 0;
    }
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      const args: string[] = deviceKeys.slice();
      args.push(groupKey);
      const where: string = `device_key IN (${placeholders}) AND group_key=?`;
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT COUNT(*) AS cnt FROM ${TABLE_MSG} WHERE ${where}`, args);
      let count: number = 0;
      if (rs.goToFirstRow()) {
        count = rs.getLong(rs.getColumnIndex('cnt'));
      }
      rs.close();
      await db.executeSql(`DELETE FROM ${TABLE_MSG} WHERE ${where}`, args);
      return count;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'deleteGroup 失败：%{public}s', formatError(err));
      return -1;
    }
  }

  // 按消息 id 列表删除（跨端删除事件 / 本端删除后落库）
  static async deleteByIds(deviceKey: string, ids: number[]): Promise<void> {
    if (!ids || ids.length === 0) {
      return;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return;
    }
    try {
      const placeholders: string[] = [];
      for (let i = 0; i < ids.length; i++) {
        placeholders.push('?');
      }
      const args: Array<number | string> = [deviceKey];
      for (let i = 0; i < ids.length; i++) {
        args.push(ids[i]);
      }
      const sql: string =
        `DELETE FROM ${TABLE_MSG} WHERE device_key=? AND id IN (${placeholders.join(',')})`;
      await db.executeSql(sql, args);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'deleteByIds 失败：%{public}s', formatError(err));
    }
  }

  // 按 Bark extras.id 删除本地消息（服务端 delete=1 删除流水的 extraIds 墓碑）。
  // 仅删除成功后返回命中 ID；失败必须上抛，防止同步层将未完成的墓碑游标确认落盘。
  static async deleteByExtraIds(deviceKey: string, extraIds: number[]): Promise<number[]> {
    const removed: number[] = [];
    if (!extraIds || extraIds.length === 0) {
      return removed;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) {
      throw new Error('无法应用通知删除流水');
    }
    try {
      const placeholders: string[] = [];
      const args: Array<number | string> = [deviceKey];
      for (let i = 0; i < extraIds.length; i++) {
        placeholders.push('?');
        args.push(extraIds[i]);
      }
      const where: string = `device_key=? AND extra_id IN (${placeholders.join(',')})`;
      const rs: relationalStore.ResultSet =
        await db.querySql(`SELECT id FROM ${TABLE_MSG} WHERE ${where}`, args);
      try {
        if (rs.goToFirstRow()) {
          const idIdx: number = rs.getColumnIndex('id');
          do {
            removed.push(rs.getLong(idIdx));
          } while (rs.goToNextRow());
        }
      } finally {
        // 读取失败也释放结果集，失败页保留旧游标，后续重试仍可重新查询。
        rs.close();
      }
      if (removed.length > 0) {
        await db.executeSql(`DELETE FROM ${TABLE_MSG} WHERE ${where}`, args);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'deleteByExtraIds 失败：%{public}s', formatError(err));
      throw err instanceof Error ? err : new Error(formatError(err));
    }
    return removed;
  }

  // 清空本地该设备 id <= ceiling 的所有消息（服务端清空全部的 purge 语义）
  static async purgeBefore(deviceKey: string, ceiling: number): Promise<void> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return;
    }
    try {
      const sql: string = `DELETE FROM ${TABLE_MSG} WHERE device_key=? AND id <= ?`;
      await db.executeSql(sql, [deviceKey, ceiling]);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'purgeBefore 失败：%{public}s', formatError(err));
    }
  }

  // 清空某设备的全部缓存与元信息（reset 重建 / 切换设备清理）
  static async clearDevice(deviceKey: string): Promise<void> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return;
    }
    try {
      await db.executeSql(`DELETE FROM ${TABLE_MSG} WHERE device_key=?`, [deviceKey]);
      await db.executeSql(`DELETE FROM ${TABLE_META} WHERE device_key=?`, [deviceKey]);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'clearDevice 失败：%{public}s', formatError(err));
    }
  }

  // 只有成功查询且无记录时才返回初始零值；读取失败不能冒充 deletedSince=0 基线。
  static async getMeta(deviceKey: string): Promise<SyncMeta> {
    const meta: SyncMeta = new SyncMeta();
    const db = await MessageCacheStore.getStore();
    if (!db) {
      throw new Error('无法读取通知同步元数据');
    }
    try {
      const sql: string =
        `SELECT max_id, del_cursor, history_cursor, history_complete FROM ${TABLE_META} WHERE device_key=?`;
      const rs: relationalStore.ResultSet = await db.querySql(sql, [deviceKey]);
      try {
        if (rs.goToFirstRow()) {
          meta.maxId = rs.getLong(rs.getColumnIndex('max_id'));
          meta.delCursor = rs.getLong(rs.getColumnIndex('del_cursor'));
          meta.historyCursor = rs.getLong(rs.getColumnIndex('history_cursor'));
          meta.historyComplete = rs.getLong(rs.getColumnIndex('history_complete')) === 1;
        }
      } finally {
        // 字段读取异常也释放结果集，整份元数据成功读取后才允许同步继续。
        rs.close();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getMeta 失败：%{public}s', formatError(err));
      throw err instanceof Error ? err : new Error(formatError(err));
    }
    return meta;
  }

  /**
   * 写入某设备的同步元信息；仅在当前页消息已落库后推进 historyCursor，
   * 从而在应用退出或网络中断后可以安全地从上次成功页继续。
   */
  static async saveMeta(deviceKey: string, maxId: number, delCursor: number,
    historyCursor: number, historyComplete: boolean): Promise<boolean> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return false;
    }
    try {
      const bucket: relationalStore.ValuesBucket = {
        'device_key': deviceKey,
        'max_id': maxId,
        'del_cursor': delCursor,
        'history_cursor': historyCursor,
        'history_complete': historyComplete ? 1 : 0,
        'last_sync_at': Date.now(),
      };
      await db.insert(TABLE_META, bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'saveMeta 失败：%{public}s', formatError(err));
      return false;
    }
  }

  // 获取某设备本地缓存中的最大消息 id（用于初始同步基线）
  static async getMaxId(deviceKey: string): Promise<number> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return 0;
    }
    try {
      const sql: string = `SELECT COALESCE(MAX(id), 0) AS max_id FROM ${TABLE_MSG} WHERE device_key=?`;
      const rs: relationalStore.ResultSet = await db.querySql(sql, [deviceKey]);
      let maxId: number = 0;
      if (rs.goToFirstRow()) {
        maxId = rs.getLong(rs.getColumnIndex('max_id'));
      }
      rs.close();
      return maxId;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getMaxId 失败：%{public}s', formatError(err));
      return 0;
    }
  }

  /**
   * 跨多个 device_key 分组加载（"全部"视图模式）。
   * 与 loadGroupedLatest 逻辑一致，但 device_key 用 IN (...) 匹配多个服务器。
   * 不同服务器的相同 group_key 会被聚合到同一分组（UI 不标注来源）。
   * null 表示数据库或任一读取阶段失败，不交付部分分组；正常空库返回空快照。
   */
  static async loadAllGroupedLatest(deviceKeys: string[], perGroupLimit: number): Promise<GroupedLoadResult | null> {
    const emptyResult: GroupedLoadResult = {
      messages: [] as NotifyMessage[],
      totals: new Map<string, number>(),
    };
    if (deviceKeys.length === 0) {
      return emptyResult;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) return null;
    try {
      // 一次分组快照使用同一过期时刻，消息与计数不能在 TTL 边界采用不同条件。
      const now: number = Date.now();
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      const args: Array<string | number> = [...deviceKeys, now];

      // 1) 查询所有 distinct group_key（含空串代表无分组）
      const keys: string[] = [];
      const rsKeys: relationalStore.ResultSet = await db.querySql(
        `SELECT DISTINCT group_key FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?)`, args);
      try {
        if (rsKeys.goToFirstRow()) {
          const idx: number = rsKeys.getColumnIndex('group_key');
          do {
            keys.push(rsKeys.getString(idx));
          } while (rsKeys.goToNextRow());
        }
      } finally {
        // 分组枚举失败也释放；任何阶段失败都不交付部分消息/计数。
        rsKeys.close();
      }
      if (keys.length === 0) {
        return emptyResult;
      }

      // 2) 对每个 group_key 查询最新 perGroupLimit 条 + 总数（跨所有 device_key）
      const totals: Map<string, number> = new Map<string, number>();
      const all: NotifyMessage[] = [];
      for (let i = 0; i < keys.length; i++) {
        const gk: string = keys[i];
        const msgArgs: Array<string | number> = [...deviceKeys, now];
        msgArgs.push(gk);
        msgArgs.push(perGroupLimit);
        const rs: relationalStore.ResultSet = await db.querySql(
          `SELECT * FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?) AND group_key=? ` +
          `ORDER BY timestamp DESC, id DESC, device_key DESC LIMIT ?`,
          msgArgs);
        try {
          if (rs.goToFirstRow()) {
            do {
              all.push(rowToMessage(rs));
            } while (rs.goToNextRow());
          }
        } finally {
          rs.close();
        }
        // 该 group_key 总数（跨所有 device_key）
        const cntArgs: Array<string | number> = [...deviceKeys, now];
        cntArgs.push(gk);
        const rsCnt: relationalStore.ResultSet = await db.querySql(
          `SELECT COUNT(*) AS cnt FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?) AND group_key=?`,
          cntArgs);
        let cnt: number = 0;
        try {
          if (rsCnt.goToFirstRow()) {
            cnt = rsCnt.getLong(rsCnt.getColumnIndex('cnt'));
          }
        } finally {
          rsCnt.close();
        }
        totals.set(gk, cnt);
      }

      // 3) 合并后按 timestamp DESC（新→旧）整体排序
      all.sort((a: NotifyMessage, b: NotifyMessage) => {
        if (b.timestamp !== a.timestamp) {
          return b.timestamp - a.timestamp;
        }
        return b.id - a.id;
      });
      return { messages: all, totals };
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadAllGroupedLatest 失败：%{public}s', formatError(err));
      return null;
    }
  }

  /** 跨来源真实计数；读取失败返回 null，不能把零计数或部分组计数当作成功。 */
  static async getAllGroupTotals(deviceKeys: string[]): Promise<Map<string, number> | null> {
    const totals: Map<string, number> = new Map<string, number>();
    if (deviceKeys.length === 0) {
      return totals;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) return null;
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      const sql: string =
        `SELECT group_key, COUNT(*) AS cnt FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?) GROUP BY group_key`;
      const rs: relationalStore.ResultSet = await db.querySql(sql, [...deviceKeys, Date.now()]);
      try {
        if (rs.goToFirstRow()) {
          const keyIdx: number = rs.getColumnIndex('group_key');
          const cntIdx: number = rs.getColumnIndex('cnt');
          do {
            totals.set(rs.getString(keyIdx), rs.getLong(cntIdx));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getAllGroupTotals 失败：%{public}s', formatError(err));
      return null;
    }
    return totals;
  }

  /** 平铺态首屏：跨所有可见来源按同一全序取最新消息，避免「每组 500 条」造成分页跳项。 */
  static async loadAllFlatLatest(deviceKeys: string[], limit: number): Promise<NotifyMessage[] | null> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return null;
    }
    if (deviceKeys.length === 0) {
      return [];
    }
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      const args: Array<string | number> = [...deviceKeys, Date.now()];
      args.push(limit);
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT * FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?) ` +
        `ORDER BY timestamp DESC, id DESC, device_key DESC LIMIT ?`, args);
      const messages: NotifyMessage[] = [];
      try {
        if (rs.goToFirstRow()) {
          do {
            messages.push(rowToMessage(rs));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
      return messages;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadAllFlatLatest 失败：%{public}s', formatError(err));
      return null;
    }
  }

  /** 平铺态下一页：用时间、ID、来源键组成游标，避免跨服务器同时间/ID 时遗漏通知。 */
  static async loadAllFlatOlder(deviceKeys: string[], before: NotifyMessage,
    limit: number): Promise<NotifyMessage[] | null> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return null;
    }
    if (deviceKeys.length === 0) {
      return [];
    }
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      const args: Array<string | number> = [...deviceKeys, Date.now()];
      args.push(before.timestamp, before.timestamp, before.id,
        before.timestamp, before.id, before.deviceKey, limit);
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT * FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?) AND ` +
        `(timestamp < ? OR (timestamp = ? AND id < ?) OR ` +
        `(timestamp = ? AND id = ? AND device_key < ?)) ` +
        `ORDER BY timestamp DESC, id DESC, device_key DESC LIMIT ?`, args);
      const messages: NotifyMessage[] = [];
      try {
        if (rs.goToFirstRow()) {
          do {
            messages.push(rowToMessage(rs));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
      return messages;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadAllFlatOlder 失败：%{public}s', formatError(err));
      return null;
    }
  }

  /** 在可见来源的全部未过期本地历史中搜索；使用全序游标，避免一次性加载整库。 */
  static async searchLocal(deviceKeys: string[], keyword: string, before: NotifyMessage | null,
    limit: number): Promise<NotifyMessage[] | null> {
    if (deviceKeys.length === 0 || keyword.trim().length === 0 || limit <= 0) {
      return [];
    }
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return null;
    }
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      // 使用 ! 转义 LIKE 元字符，使用户输入的 %、_、! 都按字面量匹配。
      const pattern: string = `%${keyword.trim().replace(/!/g, '!!').replace(/%/g, '!%').replace(/_/g, '!_')}%`;
      const args: Array<string | number> = deviceKeys.slice();
      args.push(Date.now(), pattern, pattern, pattern, pattern);
      let cursorSql: string = '';
      if (before) {
        cursorSql = ` AND (timestamp < ? OR (timestamp = ? AND id < ?) OR ` +
          `(timestamp = ? AND id = ? AND device_key < ?))`;
        args.push(before.timestamp, before.timestamp, before.id,
          before.timestamp, before.id, before.deviceKey);
      }
      args.push(limit);
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT * FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) ` +
        `AND (expires_at=0 OR expires_at>?) AND ` +
        `(title LIKE ? ESCAPE '!' OR body LIKE ? ESCAPE '!' OR ` +
        `subtitle LIKE ? ESCAPE '!' OR group_key LIKE ? ESCAPE '!')` + cursorSql +
        ` ORDER BY timestamp DESC, id DESC, device_key DESC LIMIT ?`, args);
      const messages: NotifyMessage[] = [];
      try {
        if (rs.goToFirstRow()) {
          do {
            messages.push(rowToMessage(rs));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
      return messages;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'searchLocal 失败：%{public}s', formatError(err));
      return null;
    }
  }

  /**
   * 获取指定 device_keys 下所有消息的身份字符串（JSON.stringify([deviceKey, id])）。
   * 用于"全选"时选中全部本地缓存消息，不受列表分页加载数量限制。
   * 只查询 device_key 和 id 两列，避免加载完整消息对象造成内存压力。
   * null 表示读取失败，不能把已读出的部分身份交给选择或删除流程。
   */
  static async getAllIdentities(deviceKeys: string[]): Promise<string[] | null> {
    const identities: string[] = [];
    if (deviceKeys.length === 0) {
      return identities;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) return null;
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT device_key, id FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?)`, [...deviceKeys, Date.now()]);
      try {
        if (rs.goToFirstRow()) {
          const dkIdx: number = rs.getColumnIndex('device_key');
          const idIdx: number = rs.getColumnIndex('id');
          do {
            identities.push(JSON.stringify([rs.getString(dkIdx), rs.getLong(idIdx)]));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getAllIdentities 失败：%{public}s', formatError(err));
      return null;
    }
    return identities;
  }

  /**
   * 按明确选择核验仍存在且未过期的身份，不扫描未选历史或加载消息正文。
   * 正常无有效选择返回空数组；任何批次失败返回 null，不交付部分有效身份。
   */
  static async getSelectedIdentities(deviceKeys: string[], selectedIds: string[]): Promise<string[] | null> {
    // 调用方后续修改原数组不能改变本次核验目标或返回顺序。
    const selected: string[] = Array.from(new Set<string>(selectedIds));
    const visible: Set<string> = new Set<string>(deviceKeys);
    const idsByDevice: Map<string, Set<number>> = new Map<string, Set<number>>();
    for (const identity of selected) {
      try {
        const parsed: Object = JSON.parse(identity);
        // 只接受规范复合身份；非法和不可见身份不能扩大查询范围。
        if (!(parsed instanceof Array) || parsed.length !== 2 || typeof parsed[0] !== 'string' ||
          typeof parsed[1] !== 'number' || !Number.isSafeInteger(parsed[1] as number) ||
          JSON.stringify(parsed) !== identity || !visible.has(parsed[0] as string)) continue;
        const deviceKey: string = parsed[0] as string;
        const ids: Set<number> = idsByDevice.get(deviceKey) ?? new Set<number>();
        ids.add(parsed[1] as number);
        idsByDevice.set(deviceKey, ids);
      } catch (_ignore) {
        // 非规范身份视为无效选择，不拼接进入 SQL。
      }
    }
    if (idsByDevice.size === 0) return [];
    // 本次所有来源和批次采用同一过期时间点。
    const now: number = Date.now();
    const db = await MessageCacheStore.getStore();
    if (!db) return null;
    const valid: Set<string> = new Set<string>();
    try {
      for (const deviceKey of Array.from(idsByDevice.keys())) {
        const ids: number[] = Array.from(idsByDevice.get(deviceKey)!);
        for (let offset: number = 0; offset < ids.length; offset += 500) {
          const batch: number[] = ids.slice(offset, offset + 500);
          const placeholders: string = batch.map(() => '?').join(',');
          const rs: relationalStore.ResultSet = await db.querySql(
            `SELECT id FROM ${TABLE_MSG} WHERE device_key=? AND id IN (${placeholders}) ` +
            `AND (expires_at=0 OR expires_at>?)`, [deviceKey, ...batch, now]);
          try {
            if (rs.goToFirstRow()) {
              const idIdx: number = rs.getColumnIndex('id');
              do {
                valid.add(JSON.stringify([deviceKey, rs.getLong(idIdx)]));
              } while (rs.goToNextRow());
            }
          } finally {
            rs.close();
          }
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getSelectedIdentities 失败：%{public}s', formatError(err));
      return null;
    }
    // 保持用户原选择顺序并去重，不把数据库枚举顺序带回 UI。
    return selected.filter((identity: string) => valid.has(identity));
  }

  /**
   * 统计指定 device_keys 下，每个 group_key 中被选中的消息数量。
   * selectedIds 为 JSON.stringify([deviceKey, id]) 格式的身份字符串数组。
   * 按来源及已选 ID 命中复合主键，每批只返回 SQL 分组计数，避免扫描未选历史。
   * 与列表一致只统计未过期通知；null 表示读取失败，正常无匹配返回空 Map，不交付部分计数。
   */
  static async getSelectedGroupCounts(deviceKeys: string[], selectedIds: string[]): Promise<Map<string, number> | null> {
    const counts: Map<string, number> = new Map<string, number>();
    const visible: Set<string> = new Set<string>(deviceKeys);
    const idsByDevice: Map<string, Set<number>> = new Map<string, Set<number>>();
    for (const identity of selectedIds) {
      try {
        const parsed: Object = JSON.parse(identity);
        // 仍按 notifyIdentity 的规范字符串精确匹配，不能把非法或非规范身份转成另一条通知。
        if (!(parsed instanceof Array) || parsed.length !== 2 || typeof parsed[0] !== 'string' ||
          typeof parsed[1] !== 'number' || !Number.isSafeInteger(parsed[1] as number) ||
          JSON.stringify(parsed) !== identity || !visible.has(parsed[0] as string)) continue;
        const deviceKey: string = parsed[0] as string;
        const ids: Set<number> = idsByDevice.get(deviceKey) ?? new Set<number>();
        ids.add(parsed[1] as number);
        idsByDevice.set(deviceKey, ids);
      } catch (_ignore) {
        // 无效选择只跳过当前项，不生成放宽范围的 SQL。
      }
    }
    if (idsByDevice.size === 0) return counts;
    // 所有来源和批次共用本次调用的过期时间点，避免分批期间统计口径变化。
    const now: number = Date.now();
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return null;
    }
    try {
      // 每批仍为 500 个 ID，另绑定来源及统一过期时间点。
      const batchSize: number = 500;
      for (const deviceKey of Array.from(idsByDevice.keys())) {
        const ids: number[] = Array.from(idsByDevice.get(deviceKey)!);
        for (let offset: number = 0; offset < ids.length; offset += batchSize) {
          const batch: number[] = ids.slice(offset, offset + batchSize);
          const placeholders: string = batch.map(() => '?').join(',');
          const args: Array<string | number> = [deviceKey, ...batch, now];
          const rs: relationalStore.ResultSet = await db.querySql(
            `SELECT group_key, COUNT(*) AS cnt FROM ${TABLE_MSG} ` +
            `WHERE device_key=? AND id IN (${placeholders}) AND (expires_at=0 OR expires_at>?) GROUP BY group_key`, args);
          try {
            if (rs.goToFirstRow()) {
              const gkIdx: number = rs.getColumnIndex('group_key');
              const countIdx: number = rs.getColumnIndex('cnt');
              do {
                const groupKey: string = rs.getString(gkIdx);
                counts.set(groupKey, (counts.get(groupKey) ?? 0) + rs.getLong(countIdx));
              } while (rs.goToNextRow());
            }
          } finally {
            rs.close();
          }
        }
      }
    } catch (err) {
      // 任一批次失败都不能把部分分组计数当作完整结果交付。
      hilog.warn(DOMAIN, TAG, 'getSelectedGroupCounts 失败：%{public}s', formatError(err));
      return null;
    }
    return counts;
  }

  /**
   * 获取指定 device_keys 下某个 group_key 的所有消息身份字符串。
   * 用于 group 勾选时覆盖该组全部本地缓存消息（含未加载到列表内存的历史消息）。
   * null 与正常空组分开，读取失败不交付部分身份。
   */
  static async getGroupIdentities(deviceKeys: string[], groupKey: string): Promise<string[] | null> {
    const identities: string[] = [];
    if (deviceKeys.length === 0) {
      return identities;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) return null;
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      const args: Array<string | number> = [...deviceKeys, Date.now()];
      args.push(groupKey);
      const rs: relationalStore.ResultSet = await db.querySql(
        `SELECT device_key, id FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?) AND group_key=?`, args);
      try {
        if (rs.goToFirstRow()) {
          const dkIdx: number = rs.getColumnIndex('device_key');
          const idIdx: number = rs.getColumnIndex('id');
          do {
            identities.push(JSON.stringify([rs.getString(dkIdx), rs.getLong(idIdx)]));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getGroupIdentities 失败：%{public}s', formatError(err));
      return null;
    }
    return identities;
  }

  /**
   * 跨多个历史命名空间按 (timestamp,id,device_key) 全序加载更旧的组内通知。
   * 单独用 id 作游标会漏掉其它服务器上数字 id 相同或更大的旧通知。
   * null 表示读取失败；正常没有更旧消息时返回空数组。
   */
  static async loadAllGroupOlder(deviceKeys: string[], groupKey: string,
    before: NotifyMessage, limit: number): Promise<NotifyMessage[] | null> {
    if (deviceKeys.length === 0 || before.id <= 0) {
      return [];
    }
    const db = await MessageCacheStore.getStore();
    if (!db) return null;
    const list: NotifyMessage[] = [];
    try {
      const placeholders: string = deviceKeys.map(() => '?').join(',');
      const args: Array<string | number> = [...deviceKeys, Date.now()];
      args.push(groupKey);
      args.push(before.timestamp);
      args.push(before.timestamp);
      args.push(before.id);
      args.push(before.timestamp);
      args.push(before.id);
      args.push(before.deviceKey);
      args.push(limit);
      const sql: string =
        `SELECT * FROM ${TABLE_MSG} WHERE device_key IN (${placeholders}) AND (expires_at=0 OR expires_at>?) AND group_key=? AND ` +
        `(timestamp < ? OR (timestamp = ? AND id < ?) OR ` +
        `(timestamp = ? AND id = ? AND device_key < ?)) ` +
        `ORDER BY timestamp DESC, id DESC, device_key DESC LIMIT ?`;
      const rs: relationalStore.ResultSet = await db.querySql(sql, args);
      try {
        if (rs.goToFirstRow()) {
          do {
            list.push(rowToMessage(rs));
          } while (rs.goToNextRow());
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadAllGroupOlder 失败：%{public}s', formatError(err));
      return null;
    }
    return list;
  }

  /** 按 (deviceKey, id) 对列表删除（跨服务器多选删除用，避免不同服务器同 id 误删） */
  static async deleteByDeviceIdPairs(pairs: DeviceIdPair[]): Promise<boolean> {
    if (!pairs || pairs.length === 0) {
      return true;
    }
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return false;
    }
    let transaction: relationalStore.Transaction | null = null;
    try {
      // 按来源去重，避免不同服务器的相同数字 ID 被合并或重复执行删除。
      const idsByDevice: Map<string, Set<number>> = new Map<string, Set<number>>();
      for (const pair of pairs) {
        const ids: Set<number> = idsByDevice.get(pair.deviceKey) ?? new Set<number>();
        ids.add(pair.id);
        idsByDevice.set(pair.deviceKey, ids);
      }
      // 所有来源和批次共用一个事务，任一批失败时整批回滚。
      transaction = await db.createTransaction();
      const batchSize: number = 500;
      const keys: string[] = Array.from(idsByDevice.keys());
      for (const deviceKey of keys) {
        const ids: number[] = Array.from(idsByDevice.get(deviceKey)!);
        for (let offset: number = 0; offset < ids.length; offset += batchSize) {
          // 限制绑定参数数量，兼容数千条多选；值仍全部使用参数绑定。
          const batch: number[] = ids.slice(offset, offset + batchSize);
          const placeholders: string = batch.map(() => '?').join(',');
          const args: Array<string | number> = [deviceKey, ...batch];
          await transaction.execute(
            `DELETE FROM ${TABLE_MSG} WHERE device_key=? AND id IN (${placeholders})`, args);
        }
      }
      await transaction.commit();
      return true;
    } catch (err) {
      if (transaction) {
        try {
          await transaction.rollback();
        } catch (rollbackErr) {
          hilog.warn(DOMAIN, TAG, 'deleteByDeviceIdPairs 回滚失败：%{public}s', formatError(rollbackErr));
        }
      }
      hilog.warn(DOMAIN, TAG, 'deleteByDeviceIdPairs 失败：%{public}s', formatError(err));
      return false;
    }
  }

  /** 清空所有设备的缓存与元信息（"全部"视图模式下清空全部消息用） */
  static async clearAllDevices(): Promise<void> {
    const db = await MessageCacheStore.getStore();
    if (!db) {
      return;
    }
    try {
      await db.executeSql(`DELETE FROM ${TABLE_MSG}`);
      await db.executeSql(`DELETE FROM ${TABLE_META}`);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'clearAllDevices 失败：%{public}s', formatError(err));
    }
  }
}
