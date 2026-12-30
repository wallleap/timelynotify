/* 转译实际缓存与同步服务，使用隔离 RDB 和 HTTP 替身，不访问应用数据库。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');

/** 每次加载均隔离静态单例，保留两个服务之间真实的删除调用。 */
function load(file, mocks, globals = {}) {
  const code = ts.transpileModule(fs.readFileSync(path.join(sourceRoot, file), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const context = { exports: {}, $r: id => ({ id }), require: name => {
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  }, ...globals };
  vm.runInNewContext(code, context);
  return context.exports;
}

/** 固定虚构来源与数据；查询、游标读取和 DELETE 可分别注入故障。 */
function fixture() {
  const sourceKey = 'test-instance:test-server:test-key';
  const server = { id: 'test-server', name: 'test', baseURL: 'https://test.invalid', isBuiltIn: false,
    deviceKey: 'test-key', clientToken: '', instanceId: 'test-instance', historyKeys: [sourceKey] };
  const state = {
    rows: [ { source: sourceKey, id: 1, extraId: 7 }, { source: sourceKey, id: 2, extraId: 7 },
      { source: sourceKey, id: 3, extraId: 8 }, { source: 'other-source', id: 1, extraId: 7 } ],
    fail: '', unavailable: false, queries: [], deletes: [], closes: 0, cursor: 10, maxId: 3,
    saved: [], requests: [], upserts: 0, remoteDeletes: 0, revisions: 0, finished: 0, failMeta: false,
    getPage: null
  };
  const hilog = { info() {}, warn() {}, error() {} };
  const cacheModule = load('services/MessageCacheStore.ets', {
    '@kit.ArkData': { relationalStore: {} }, '@kit.PerformanceAnalysisKit': { hilog },
    '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => null }) } },
    '../common/Constant': { DOMAIN: 0 }, '../model/NotifyMessage': { NotifyMessage: class {} },
    '../utils/NotifyIdentity': { compareNotifyOrder: () => 0 }
  });
  const cache = cacheModule.MessageCacheStore;
  const db = {
    querySql: async (sql, args) => {
      state.queries.push({ sql, args: [...args] });
      if (state.fail === 'query') throw new Error('injected-query');
      const matches = state.rows.filter(row => row.source === args[0] && args.slice(1).includes(row.extraId));
      let index = -1;
      return {
        goToFirstRow() { index = 0; return matches.length > 0; },
        goToNextRow() { index++; return index < matches.length; },
        getColumnIndex: name => { assert.equal(name, 'id'); return 0; },
        getLong: () => {
          if (state.fail === 'read' || (state.fail === 'partial-read' && index === 1)) throw new Error('injected-read');
          return matches[index].id;
        },
        close: () => { state.closes++; if (state.fail === 'close') throw new Error('injected-close'); }
      };
    },
    executeSql: async (sql, args) => {
      state.deletes.push({ sql, args: [...args] });
      if (state.fail === 'delete') throw new Error('injected-delete');
      state.rows = state.rows.filter(row => !(row.source === args[0] && args.slice(1).includes(row.extraId)));
    }
  };
  // 仅替换连接获取及非本项的数据库方法，deleteByExtraIds 始终执行真实源码。
  cache.getStore = async () => state.unavailable ? null : db;
  cache.getMeta = async () => ({ maxId: state.maxId, delCursor: state.cursor, historyCursor: 0, historyComplete: true });
  cache.saveMeta = async (key, maxId, cursor) => {
    state.saved.push({ key, maxId, cursor });
    if (state.failMeta) return false;
    state.maxId = maxId;
    state.cursor = cursor;
    return true;
  };
  cache.upsertMessages = async () => { state.upserts++; return true; };
  cache.purgeExpired = async () => 0;
  const round = { firstSync: true };
  const storage = new Map();
  const syncModule = load('services/NotifySyncService.ets', {
    '@kit.PerformanceAnalysisKit': { hilog },
    '../common/Constant': { DOMAIN: 0, KEY_NOTIFY_SYNC_REVISION: 'revision',
      KEY_NOTIFY_SYNC_FEEDBACK: 'feedback', KEY_NOTIFY_SYNC_PROGRESS: 'progress' },
    '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({
      resourceManager: { getStringSync: resource => resource }
    }) }) } },
    '../model/ServerEntry': { ServerEntry: class {
      constructor(id, name, baseURL, isBuiltIn, deviceKey, clientToken) {
        Object.assign(this, { id, name, baseURL, isBuiltIn, deviceKey, clientToken });
      }
    } },
    '../utils/NotifyIdentity': { notifySourceKey: (instance, id, key) => `${instance}:${id}:${key}` },
    './AutoCopyService': { AutoCopyService: {
      beginSyncRound: async () => round, collectPage() {}, finishSyncRound: async () => { state.finished++; }
    } },
    './DecryptedNotificationService': { DecryptedNotificationService: { publish: async () => true } },
    './EncryptedNotificationResendService': { EncryptedNotificationResendService: { isEnabled: async () => false } },
    './MessageCacheStore': cacheModule,
    './NotifyMessageService': { NotifyMessageService: { getInstance: () => ({
      getMessages: async (_ctx, _since, limit, after, cursor, _server, _includeAfter, cancellation) => {
        state.requests.push({ limit, after, cursor });
        return state.getPage ? state.getPage(limit, cursor, cancellation) : page();
      },
      deleteMessage: async () => {
        state.remoteDeletes++;
        return state.deleteRemote ? state.deleteRemote() : '';
      }
    }) } },
    './ServerManager': { ServerManager: { getInstance: () => ({
      ensureLoaded: async () => {}, getList: () => [server], rememberHistory: async () => true
    }) } },
    './DeviceRegisterService': {},
    './WatchSyncService': { WatchSyncService: { notifyLocalDataChanged() {} } }
  }, {
    AppStorage: { get: key => storage.get(key), setOrCreate: (key, value) => {
      storage.set(key, value); if (key === 'revision') state.revisions++;
    } },
    setTimeout: () => 1, clearTimeout() {}
  });
  const sync = syncModule.NotifySyncService.getInstance();
  sync.foreground = true;
  sync.schedulePoll = () => {};
  return { state, cache, sync, sourceKey, run: () => sync.syncServer(server, 0, round, 0) };
}

/** 默认是带删除信封的消息终页；单条样本用于确认删除失败不继续迁移远端消息。 */
function page(overrides = {}) {
  return { ok: true, instanceId: 'test-instance', messages: [], hasMore: false, hasDeletions: true,
    deletionExtraIds: [7], delCursor: 20, delHasMore: false, reset: false, ...overrides };
}
function message() {
  return { id: 4, encrypted: false, migrationReady: true, needsDecryptedNotification: () => false };
}

function deferred() {
  let resolve;
  const promise = new Promise(accept => { resolve = accept; });
  return { promise, resolve };
}

for (const limitToInterrupt of [100, 0]) {
  test(`手动删除打断 limit=${limitToInterrupt} 同步 GET，迟到页不写入、不推进游标`, { timeout: 5000 }, async () => {
    const f = fixture();
    const entered = deferred();
    let cancellations = 0;
    const startCursor = limitToInterrupt === 0 ? 12 : 10;
    f.state.getPage = (limit, _cursor, cancellation) => {
      if (limit !== limitToInterrupt) {
        return page({ deletionExtraIds: [], delCursor: 12, delHasMore: true });
      }
      return new Promise(resolve => {
        cancellation.subscribe(() => {
          cancellations++;
          // 模拟取消时仍交付旧页，只有同步层的门禁能拦截它。
          resolve(page({ messages: [message()] }));
        });
        entered.resolve();
      });
    };
    f.sync.stateFor('test-server').nextRetryAt = Date.now() + 60_000;
    const round = f.sync.requestSync(true);
    await entered.promise;
    const first = f.sync.beginManualDeletion();
    const second = f.sync.beginManualDeletion();
    await Promise.all([round, first, second]);
    assert.equal(cancellations, 1);
    assert.equal(f.state.cursor, startCursor);
    assert.equal(f.state.upserts, 0);
    assert.equal(f.state.deletes.length, 0);
    assert.equal(f.sync.getErrors().size, 0);
    assert.equal(f.sync.stateFor('test-server').completedVersion, -1);
    assert.equal(f.state.finished, 0);
    const beforeResume = f.state.requests.length;
    f.sync.endManualDeletion();
    await f.sync.requestSync();
    assert.equal(f.state.requests.length, beforeResume);
    f.state.getPage = () => page({ deletionExtraIds: [] });
    f.sync.endManualDeletion();
    await f.sync.running;
    assert.equal(f.state.requests[beforeResume].cursor, startCursor);
    assert.equal(f.state.cursor, 20);
  });
}

for (const phase of ['本地事务', '远端删除批次']) {
  test(`已开始的${phase}收完才给手动删除让出`, { timeout: 5000 }, async () => {
    const f = fixture();
    const entered = deferred();
    const hold = deferred();
    f.state.getPage = () => page({ messages: [message()], deletionExtraIds: [] });
    if (phase === '本地事务') {
      f.cache.upsertMessages = async () => {
        f.state.upserts++;
        entered.resolve();
        await hold.promise;
        return true;
      };
    } else {
      f.state.deleteRemote = async () => {
        entered.resolve();
        await hold.promise;
        return '';
      };
    }
    const round = f.sync.requestSync();
    await entered.promise;
    let granted = false;
    const deleteReady = f.sync.beginManualDeletion().then(() => { granted = true; });
    await new Promise(setImmediate);
    assert.equal(granted, false);
    hold.resolve();
    await Promise.all([deleteReady, round]);
    assert.equal(f.state.saved.length, 0);
    assert.equal(f.state.remoteDeletes, phase === '本地事务' ? 0 : 1);
    assert.equal(f.state.revisions, 1);
  });
}

for (const fail of ['query', 'read', 'partial-read', 'close', 'delete']) {
  test(`缓存 ${fail} 失败必须拒绝，不能返回已查到的 ID 冒充删除成功`, async () => {
    const f = fixture();
    f.state.fail = fail;
    await assert.rejects(f.cache.deleteByExtraIds(f.sourceKey, [7]));
    assert.equal(f.state.rows.length, 4);
    if (fail !== 'query') assert.equal(f.state.closes, 1);
  });
}

test('缓存不可用时非空墓碑必须失败；空墓碑无需数据库操作', async () => {
  const f = fixture();
  f.state.unavailable = true;
  await assert.rejects(f.cache.deleteByExtraIds(f.sourceKey, [7]));
  assert.equal((await f.cache.deleteByExtraIds(f.sourceKey, [])).length, 0);
  assert.equal(f.state.queries.length, 0);
});

test('成功只删除当前来源匹配 extra_id 的记录，并返回对应消息 ID', async () => {
  const f = fixture();
  assert.deepEqual(Array.from(await f.cache.deleteByExtraIds(f.sourceKey, [7, 7])), [1, 2]);
  assert.equal(f.state.rows.length, 2);
  assert.ok(f.state.rows.some(row => row.source === 'other-source' && row.id === 1));
  assert.ok(f.state.rows.some(row => row.source === f.sourceKey && row.id === 3));
  assert.equal(f.state.closes, 1);
});

test('没有匹配记录是幂等成功，不执行 DELETE', async () => {
  const f = fixture();
  assert.equal((await f.cache.deleteByExtraIds(f.sourceKey, [999])).length, 0);
  assert.equal(f.state.deletes.length, 0);
  assert.equal(f.state.closes, 1);
});

for (const fail of ['unavailable', 'query', 'partial-read', 'delete']) {
  test(`消息页本地删除 ${fail} 失败不推进游标，不落新消息或删远端；恢复后从原游标补试`, async () => {
    const f = fixture();
    f.state.getPage = () => page({ messages: [message()] });
    if (fail === 'unavailable') f.state.unavailable = true;
    else f.state.fail = fail;
    await assert.rejects(f.run());
    assert.equal(f.state.cursor, 10);
    assert.equal(f.state.saved.length, 0);
    assert.equal(f.state.upserts, 0);
    assert.equal(f.state.remoteDeletes, 0);
    assert.equal(f.state.revisions, 0);
    f.state.fail = '';
    f.state.unavailable = false;
    assert.equal(await f.run(), '');
    assert.deepEqual(f.state.requests.map(req => req.cursor), [10, 10]);
    assert.equal(f.state.cursor, 20);
    assert.equal(f.state.upserts, 1);
    assert.equal(f.state.remoteDeletes, 1);
  });
}

for (const fail of ['query', 'delete']) {
  test(`limit=0 删除续页 ${fail} 失败保留最后成功页游标，恢复后重放失败页`, async () => {
    const f = fixture();
    f.state.getPage = limit => limit > 0 ? page({ deletionExtraIds: [], delCursor: 12, delHasMore: true }) : page();
    f.state.fail = fail;
    await assert.rejects(f.run());
    assert.equal(f.state.cursor, 12);
    assert.deepEqual(f.state.saved.map(meta => meta.cursor), [12]);
    f.state.fail = '';
    assert.equal(await f.run(), '');
    assert.equal(f.state.cursor, 20);
    assert.deepEqual(f.state.requests.filter(req => req.limit === 0).map(req => req.cursor), [12, 12]);
  });
}

test('无命中、空墓碑及不带删除信封的响应保持原有游标规则', async () => {
  for (const mode of ['missing', 'empty', 'no-envelope']) {
    const f = fixture();
    f.state.getPage = () => page({ deletionExtraIds: mode === 'missing' ? [999] : [], hasDeletions: mode !== 'no-envelope' });
    assert.equal(await f.run(), '');
    assert.equal(f.state.cursor, mode === 'no-envelope' ? 10 : 20);
    assert.equal(f.state.rows.length, 4);
    assert.equal(f.state.revisions, 0);
  }
});

test('仍只消费 extraIds，不消费 ids、purges 或因 reset 清库', async () => {
  const f = fixture();
  f.state.getPage = () => page({ deletionExtraIds: [], deletionIds: [1, 2, 3], deletionPurges: [100], reset: true });
  assert.equal(await f.run(), '');
  assert.equal(f.state.rows.length, 4);
  assert.equal(f.state.cursor, 20);
  assert.equal(f.state.queries.length, 0);
});

test('删除成功而游标保存失败时，下一轮幂等重放后才能确认游标', async () => {
  const f = fixture();
  f.state.failMeta = true;
  assert.notEqual(await f.run(), '');
  assert.equal(f.state.rows.length, 2);
  assert.equal(f.state.cursor, 10);
  f.state.failMeta = false;
  assert.equal(await f.run(), '');
  assert.equal(f.state.cursor, 20);
  assert.equal(f.state.deletes.length, 1);
  assert.deepEqual(f.state.requests.map(req => req.cursor), [10, 10]);
});

test('完整同步轮次记录本地删除异常并退避，失败不完成首次播种，恢复后可完成', async () => {
  const f = fixture();
  f.state.fail = 'delete';
  await f.sync.runRound(false);
  assert.equal(f.state.cursor, 10);
  assert.equal(f.sync.getErrors().size, 1);
  assert.equal(f.sync.stateFor('test-server').failures, 1);
  assert.ok(f.sync.stateFor('test-server').nextRetryAt > Date.now());
  assert.equal(f.state.finished, 0);
  f.state.fail = '';
  await f.sync.runRound(true);
  assert.equal(f.state.cursor, 20);
  assert.equal(f.sync.getErrors().size, 0);
  assert.equal(f.state.finished, 1);
});
