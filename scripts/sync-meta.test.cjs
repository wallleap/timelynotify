/* 真实 ArkTS 元数据读取与同步流程的隔离回归，不连接设备数据库或网络。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');

/** 每次加载重建静态单例，所有外部依赖必须显式提供。 */
function load(file, mocks, globals = {}) {
  const source = fs.readFileSync(path.join(sourceRoot, file), 'utf8');
  const code = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const context = { exports: {}, $r: id => ({ id }), require: name => {
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  }, ...globals };
  vm.runInNewContext(code, context);
  return context.exports;
}

/** 只模拟 RDB 边界，getMeta、saveMeta 和同步服务仍执行真实源码。 */
function fixture() {
  const sourceKey = 'old-instance:test-server:test-key';
  const newSource = 'new-instance:test-server:test-key';
  const initial = { max_id: 25, del_cursor: 73, history_cursor: 12, history_complete: 1 };
  const state = { meta: new Map([[sourceKey, { ...initial }],
    [newSource, { max_id: 99, del_cursor: 150, history_cursor: 30, history_complete: 0 }]]),
    fail: '', failSource: sourceKey, unavailable: false, queries: [], closes: 0, writes: [], requests: [],
    responseInstance: 'old-instance', onRequest: null, finished: 0, remembered: 0, messageWrites: 0, remoteDeletes: 0 };
  const hilog = { info() {}, warn() {}, error() {} };
  const cacheModule = load('services/MessageCacheStore.ets', {
    '@kit.ArkData': { relationalStore: { ConflictResolution: { ON_CONFLICT_REPLACE: 1 } } },
    '@kit.PerformanceAnalysisKit': { hilog },
    '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => null }) } },
    '../common/Constant': { DOMAIN: 0 }, '../model/NotifyMessage': { NotifyMessage: class {} },
    '../utils/NotifyIdentity': { compareNotifyOrder: () => 0 }
  });
  const cache = cacheModule.MessageCacheStore;
  const db = {
    querySql: async (sql, args) => {
      assert.match(sql, /^SELECT max_id, del_cursor, history_cursor, history_complete FROM sync_meta WHERE device_key=\?$/);
      state.queries.push({ sql, args: [...args] });
      const failure = args[0] === state.failSource ? state.fail : '';
      if (failure === 'query') throw new Error('injected-query');
      const row = state.meta.get(args[0]);
      return {
        goToFirstRow: () => { if (failure === 'first') throw new Error('injected-first'); return !!row; },
        getColumnIndex: name => { if (failure === 'column' && name === 'del_cursor') throw new Error('injected-column'); return name; },
        getLong: name => {
          if ((failure === 'read' && name === 'del_cursor') || (failure === 'late-read' && name === 'history_complete')) {
            throw new Error('injected-read');
          }
          return row[name];
        },
        close: () => { state.closes++; if (failure === 'close') throw new Error('injected-close'); }
      };
    },
    insert: async (table, bucket) => {
      assert.equal(table, 'sync_meta');
      state.writes.push({ ...bucket });
      state.meta.set(bucket.device_key, { ...bucket });
      return 1;
    }
  };
  cache.getStore = async () => state.unavailable ? null : db;
  cache.purgeExpired = async () => 0;
  cache.upsertMessages = async () => { state.messageWrites++; return true; };
  const server = { id: 'test-server', name: 'test', baseURL: 'https://test.invalid', isBuiltIn: false,
    deviceKey: 'test-key', clientToken: '', instanceId: 'old-instance', historyKeys: [sourceKey] };
  const round = { firstSync: true };
  const storage = new Map();
  const sync = load('services/NotifySyncService.ets', {
    '@kit.PerformanceAnalysisKit': { hilog },
    '../common/Constant': { DOMAIN: 0, KEY_NOTIFY_SYNC_REVISION: 'revision', KEY_NOTIFY_SYNC_FEEDBACK: 'feedback', KEY_NOTIFY_SYNC_PROGRESS: 'progress' },
    '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({
      resourceManager: { getStringSync: resource => resource }
    }) }) } },
    '../model/ServerEntry': { ServerEntry: class {
      constructor(id, name, baseURL, isBuiltIn, deviceKey, clientToken) {
        Object.assign(this, { id, name, baseURL, isBuiltIn, deviceKey, clientToken });
      }
    } },
    '../utils/NotifyIdentity': { notifySourceKey: (instance, id, key) => `${instance}:${id}:${key}` },
    './AutoCopyService': { AutoCopyService: { beginSyncRound: async () => round, collectPage() {},
      finishSyncRound: async () => { state.finished++; } } },
    './DecryptedNotificationService': { DecryptedNotificationService: { publish: async () => true } },
    './EncryptedNotificationResendService': { EncryptedNotificationResendService: { isEnabled: async () => false } },
    './MessageCacheStore': cacheModule,
    './NotifyMessageService': { NotifyMessageService: { getInstance: () => ({
      getMessages: async (_ctx, _since, limit, after, cursor) => {
        state.requests.push({ limit, after, cursor });
        if (state.onRequest) state.onRequest();
        return { ok: true, instanceId: state.responseInstance, messages: [], hasMore: false,
          hasDeletions: true, deletionExtraIds: [], delCursor: 200, delHasMore: false, reset: false };
      }, deleteMessage: async () => { state.remoteDeletes++; return ''; }
    }) } },
    './ServerManager': { ServerManager: { getInstance: () => ({ ensureLoaded: async () => {},
      getList: () => [server], rememberHistory: async () => { state.remembered++; return true; } }) } },
    './DeviceRegisterService': {},
    './WatchSyncService': { WatchSyncService: { notifyLocalDataChanged() {} } }
  }, { AppStorage: { get: key => storage.get(key), setOrCreate: (key, value) => storage.set(key, value) },
    setTimeout: () => 1, clearTimeout() {} }).NotifySyncService.getInstance();
  sync.foreground = true;
  sync.schedulePoll = () => {};
  return { state, cache, sync, sourceKey, newSource, initial,
    run: () => sync.syncServer(server, 0, round, 0) };
}

for (const failure of ['unavailable', 'query', 'first', 'column', 'read', 'late-read', 'close']) {
  test(`元数据 ${failure} 失败必须拒绝，不返回零值或半截快照`, async () => {
    const f = fixture();
    if (failure === 'unavailable') f.state.unavailable = true;
    else f.state.fail = failure;
    await assert.rejects(f.cache.getMeta(f.sourceKey));
    assert.deepEqual(f.state.meta.get(f.sourceKey), f.initial);
    assert.equal(f.state.writes.length, 0);
    assert.equal(f.state.closes, ['unavailable', 'query'].includes(failure) ? 0 : 1);
  });
}

test('查询成功且无记录才返回完整初始元数据，同时释放结果集', async () => {
  const f = fixture();
  const meta = await f.cache.getMeta('absent-source');
  assert.equal(meta.maxId, 0);
  assert.equal(meta.delCursor, 0);
  assert.equal(meta.historyCursor, 0);
  assert.equal(meta.historyComplete, false);
  assert.equal(f.state.closes, 1);
  assert.deepEqual(f.state.queries[0].args, ['absent-source']);
});

test('已有元数据完整读取，按来源绑定查询，不改变历史标志或其它来源', async () => {
  const f = fixture();
  const meta = await f.cache.getMeta(f.sourceKey);
  assert.equal(meta.maxId, 25);
  assert.equal(meta.delCursor, 73);
  assert.equal(meta.historyCursor, 12);
  assert.equal(meta.historyComplete, true);
  assert.deepEqual(f.state.queries[0].args, [f.sourceKey]);
  assert.equal(f.state.writes.length, 0);
  const other = await f.cache.getMeta(f.newSource);
  assert.equal(other.delCursor, 150);
  assert.equal(other.historyComplete, false);
});

for (const failure of ['unavailable', 'query', 'read', 'late-read']) {
  test(`启动读取 ${failure} 失败不发请求或确认同步，恢复后携带原游标`, async () => {
    const f = fixture();
    if (failure === 'unavailable') f.state.unavailable = true;
    else f.state.fail = failure;
    await assert.rejects(f.run());
    assert.equal(f.state.requests.length, 0);
    assert.equal(f.state.writes.length, 0);
    assert.equal(f.state.messageWrites, 0);
    assert.equal(f.state.remoteDeletes, 0);
    assert.deepEqual(f.state.meta.get(f.sourceKey), f.initial);
    f.state.unavailable = false;
    f.state.fail = '';
    assert.equal(await f.run(), '');
    assert.deepEqual(f.state.requests.map(req => req.cursor), [73]);
    assert.equal(f.state.meta.get(f.sourceKey).del_cursor, 200);
  });
}

for (const failure of ['query', 'read', 'unavailable']) {
  test(`实例切换后读取 ${failure} 失败不拿零游标继续请求，恢复后使用新来源原游标`, async () => {
    const f = fixture();
    f.state.responseInstance = 'new-instance';
    f.state.failSource = f.newSource;
    if (failure === 'unavailable') f.state.onRequest = () => { f.state.unavailable = true; };
    else f.state.fail = failure;
    await assert.rejects(f.run());
    assert.deepEqual(f.state.requests.map(req => req.cursor), [73]);
    assert.equal(f.state.writes.length, 0);
    assert.equal(f.state.remembered, 0);
    assert.equal(f.state.meta.get(f.newSource).del_cursor, 150);
    f.state.fail = '';
    f.state.unavailable = false;
    f.state.onRequest = null;
    assert.equal(await f.run(), '');
    assert.deepEqual(f.state.requests.map(req => req.cursor), [73, 73, 150]);
    assert.equal(f.state.meta.get(f.newSource).del_cursor, 200);
    assert.deepEqual(f.state.meta.get(f.sourceKey), f.initial);
  });
}

test('新实例确实没有元数据时允许零基线，不覆盖旧来源游标', async () => {
  const f = fixture();
  f.state.meta.delete(f.newSource);
  f.state.responseInstance = 'new-instance';
  assert.equal(await f.run(), '');
  assert.deepEqual(f.state.requests.map(req => req.cursor), [73, 0]);
  assert.equal(f.state.meta.get(f.newSource).del_cursor, 200);
  assert.deepEqual(f.state.meta.get(f.sourceKey), f.initial);
});

test('首次安装没有元数据仍可正常建立基线', async () => {
  const f = fixture();
  f.state.meta.delete(f.sourceKey);
  assert.equal(await f.run(), '');
  assert.deepEqual(f.state.requests.map(req => req.cursor), [0]);
  assert.equal(f.state.meta.get(f.sourceKey).del_cursor, 200);
});

test('整轮读取失败记录同步错误并退避，不完成首次播种；恢复后重试成功', async () => {
  const f = fixture();
  f.state.fail = 'query';
  await f.sync.runRound(false);
  assert.equal(f.sync.getErrors().size, 1);
  assert.equal(f.sync.stateFor('test-server').failures, 1);
  assert.ok(f.sync.stateFor('test-server').nextRetryAt > Date.now());
  assert.equal(f.state.finished, 0);
  assert.equal(f.state.requests.length, 0);
  assert.equal(f.state.writes.length, 0);
  f.state.fail = '';
  await f.sync.runRound(true);
  assert.equal(f.sync.getErrors().size, 0);
  assert.equal(f.state.finished, 1);
  assert.deepEqual(f.state.requests.map(req => req.cursor), [73]);
});
