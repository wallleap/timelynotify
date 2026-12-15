/* 在独立内存 SQLite 执行真实来源/列表查询，页面仅提取控制方法，不访问应用数据。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const { DatabaseSync } = require('node:sqlite');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const root = path.join(__dirname, '../entry/src/main/ets');

/** 实际 ArkTS 转译后执行，系统 Context 和存储由隔离替身提供。 */
function evaluate(source, mocks = {}, globals = {}) {
  const context = { exports: {}, $r: id => ({ id }), ...globals, require: name => {
    assert.ok(name in mocks, `缺少替身 ${name}`); return mocks[name];
  } };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  return context.exports;
}
const read = file => fs.readFileSync(path.join(root, file), 'utf8');

/** 所有来源和通知均虚构；复用实际建表、模型和查询，仅 ResultSet 作适配。 */
function fixture(t) {
  const app = { AppContextStore: { getInstance: () => ({ getContext: () => null }) } };
  const identity = evaluate(read('utils/NotifyIdentity.ets'));
  const model = evaluate(read('model/NotifyMessage.ets'), { '../common/AppContextStore': app });
  const serverModel = evaluate(read('model/ServerEntry.ets'));
  const selection = evaluate(read('components/notify/NotifySelectionUtils.ets'), { '../../utils/NotifyIdentity': identity });
  const viewTypes = evaluate(read('components/notify/NotifyViewTypes.ets'), { '../../utils/NotifyIdentity': identity });
  const log = { info() {}, warn() {}, error() {} };
  const cache = evaluate(read('services/MessageCacheStore.ets') + '\nexport { SQL_CREATE_MSG };', {
    '@kit.ArkData': {}, '@kit.PerformanceAnalysisKit': { hilog: log }, '../common/AppContextStore': app,
    '../common/Constant': { DOMAIN: 0 }, '../model/NotifyMessage': model, '../utils/NotifyIdentity': identity
  });
  const db = new DatabaseSync(':memory:'); db.exec(cache.SQL_CREATE_MSG); t.after(() => db.close());
  const state = { closed: 0, transactions: 0, queries: [], fail: '', failSql: () => false, failKind: '', failAtRow: 0,
    queryHold: null, unavailable: false, sourceHold: null, notices: [],
    searchSchedules: 0, countRefreshes: 0, syncStarts: 0, syncEnds: 0,
    remoteCalls: [], remoteHandler: null, syncHold: null };
  cache.MessageCacheStore.getStore = async () => state.unavailable ? null : {
    querySql: async (sql, args = []) => {
      state.queries.push(sql);
      const isSource = sql.startsWith('SELECT DISTINCT device_key');
      if (isSource && state.sourceHold) await state.sourceHold;
      const failure = state.failSql(sql) ? state.failKind : isSource ? state.fail : '';
      if (state.queryHold?.match(sql)) await state.queryHold.promise;
      if (failure === 'query') throw new Error('query fixture');
      const rows = db.prepare(sql).all(...args); let index = 0;
      return {
        goToFirstRow: () => { if (failure === 'first') throw new Error('first fixture'); return rows.length > 0; },
        goToNextRow: () => { if (failure === 'next') throw new Error('next fixture'); return ++index < rows.length; },
        getColumnIndex: name => { if (failure === 'column') throw new Error('column fixture'); return name; },
        getString: name => {
          if (failure === 'field' && index >= state.failAtRow) throw new Error('field fixture');
          return rows[index][name];
        },
        getLong: name => {
          if (failure === 'field' && index >= state.failAtRow) throw new Error('field fixture');
          return rows[index][name];
        },
        close: () => { state.closed++; if (failure === 'close') throw new Error('close fixture'); }
      };
    },
    createTransaction: async () => {
      state.transactions++;
      db.exec('BEGIN'); return { execute: async (sql, args) => db.prepare(sql).run(...args),
        commit: async () => db.exec('COMMIT'), rollback: async () => db.exec('ROLLBACK') };
    }
  };
  const manager = {
    servers: [Object.assign(new serverModel.ServerEntry('active', 'Active', 'https://active.invalid', false, 'current', 'token-active'),
      { instanceId: 'active-instance', historyKeys: ['active', 'old-instance'] }),
      Object.assign(new serverModel.ServerEntry('no-key', '', 'https://b.invalid'), { historyKeys: ['no-key-history'] })],
    current: 0, getList() { return this.servers.slice(); }, getCurrentServer() { return this.servers[this.current]; },
    getHistoryKeysForServer: server => server.historyKeys.slice(), getLegacyUnknownKeys: () => ['unknown']
  };
  const viewSource = read('views/NotifyView.ets');
  const names = ['getAllDeviceKeys', 'getAllRegisteredServers', 'getCurrentHistoryKeys', 'getVisibleHistoryKeys',
    'refreshVisibleAfterSyncPage', 'fetchSearchPage', 'applySearchPage', 'parseDeletePairs',
    'deleteManualIdsWhileSyncPaused', 'updateSyncErrorPresentation', 'needGuideToConfig',
    'toggleAllSelection', 'canApplySelectionAction', 'setGroupSelection',
    'presentListReadFailure', 'loadMoreInGroup', 'handleContextAction', 'deleteManualIds', 'finishManualDeletion',
    'applySingleDeleteSnapshot',
    'captureManualDeleteRequest', 'isManualDeleteUiCurrent', 'isManualDeleteConfirmationCurrent',
    'orderedManualDeleteSandCandidates', 'prepareManualDeleteSandBatch', 'playManualDeleteSandBatch',
    'confirmDeleteAll', 'confirmDeleteGroup', 'confirmDeleteSelected', 'confirmDeleteOne', 'performDeleteOne',
    'toggleSelect', 'setSelected', 'enterEditMode', 'exitEditMode', 'openMessageDetail',
    'reconcileSelectedIdsAfterRefresh'];
  const methods = names.map(name => {
    const start = viewSource.indexOf(`  private ${name}(`) >= 0 ? viewSource.indexOf(`  private ${name}(`) :
      viewSource.indexOf(`  private async ${name}(`);
    assert.ok(start >= 0, name);
    return viewSource.slice(start, viewSource.indexOf('\n  }', start) + 4);
  }).join('\n');
  const { View } = evaluate(`class View { ${methods} }; exports.View=View;`, {}, {
    MessageCacheStore: cache.MessageCacheStore, ServerManager: { getInstance: () => manager },
    ...identity, ...selection, ServerEntry: serverModel.ServerEntry,
    buildNotifySections: viewTypes.buildNotifySections,
    MANUAL_DELETE_SAND_MAX_PARALLEL: 8, MANUAL_DELETE_SAND_STAGGER_MS: 60,
    setTimeout: fn => {
      // 详情面板里的真实布局定时器在 Node 替身中没有可用对象，不能同步执行；
      // 批量删除沙化接续的回调命名固定，测试可精确放行而不改变其它页面时序。
      if (typeof fn === 'function' && fn.name === 'runDeleteSand') fn();
      return 0;
    },
    showToast: (_ctx, res) => state.notices.push(res.id), SEARCH_PAGE_SIZE: 50,
    FLAT_PAGE_SIZE: 500, hilog: log, DOMAIN: 0, TAG: 'test',
    NotifyContextAction: { SelectGroup: 'select-group' },
    NotifySyncService: { getInstance: () => ({ getErrors: () => new Map(),
      beginManualDeletion: async () => { state.syncStarts++; if (state.syncHold) await state.syncHold; },
      endManualDeletion: () => { state.syncEnds++; } }) },
    NotifyMessageService: { getInstance: () => {
      state.remoteCalls.push('service');
      if (!state.remoteHandler) throw new Error('不得触发网络');
      return state.remoteHandler;
    } }
  });
  const view = new View(); Object.assign(view, {
    viewAll: true, storedHistoryKeys: [], historyScopeReady: false, historyScopeReadFailed: false,
    listReadFailed: false, groupLoadingMore: new Set(),
    loadSeq: 1, pageRefreshInFlight: false, pageRefreshPending: false, flatLoadedLimit: 2,
    syncRevision: 1, displayedSyncRevision: -1, groupEnabled: false, messages: [], groupTotals: new Map(),
    selectedIdentityRefreshGeneration: 0,
    selectionActionGeneration: 0, selectionAllGeneration: 0, selectionRequestSequence: 0,
    selectionGroupRequests: new Map(), selectedIds: [], isEditing: true,
    expandedGroups: [], selectedMessage: null, showDetail: false, detailPresentationGeneration: 0,
    contextActionGeneration: 0, contextAllowed: true,
    canRunContextAction() { return this.contextAllowed; },
    cancelContextSelection() { this.contextActionGeneration++; },
    holdingHandViewMounted: true, indexPageVisible: true, homeTabIndex: 0,
    searchActive: false, searchSeq: 1, searchQuery: 'history',
    searchResults: [], searchEntryPreview: false, searchTransitioning: false,
    totalCachedCount: 0, errorMsg: '', hasClientToken: false,
    getUIContext: () => ({}), resourceText: res => res.id,
    formatResourceText: res => res.id, invalidateSelectedGroupCounts() {},
    isSearchPreviewVisible() { return this.searchActive; },
    reconcileSelectedIdsAfterRefresh() {},
    refreshSelectedGroupCounts: () => { state.countRefreshes++; },
    scheduleSearch() { state.searchSchedules++; this.searchSeq++; }, finishSearchAutoScroll() {}
  });
  const insert = db.prepare('INSERT INTO notify_message (device_key,id,timestamp,title,body,group_key,expires_at) VALUES(?,?,?,?,?,?,?)');
  return { db, state, manager, view, model: model.NotifyMessage, cache: cache.MessageCacheStore,
    add: (key, id, timestamp = id, expires = 0, group = 'g') =>
      insert.run(key, id, timestamp, 'history', 'fictional body', group, expires) };
}

test('本地来源不依赖配置或注册：涵盖删除、无当前Key、旧实例和未知来源，排除仅过期来源', async t => {
  const f = fixture(t);
  for (const key of ['active', 'deleted', 'no-key-history', 'old-instance', 'unknown']) f.add(key, 1);
  f.add('deleted', 2); f.add('expired-only', 1, 1, 1);
  assert.deepEqual(Array.from(await f.cache.getStoredSourceKeys()),
    ['active', 'deleted', 'no-key-history', 'old-instance', 'unknown']);
  await f.view.refreshVisibleAfterSyncPage(1);
  assert.equal(f.view.totalCachedCount, 6);
  assert.ok(f.view.getVisibleHistoryKeys().includes('deleted'));
  // 远端候选仍只取现有且有 Key 的服务，不把旧本地历史当作连接目标。
  assert.deepEqual(Array.from(f.view.getAllRegisteredServers(), s => s.id), ['active']);
  f.manager.servers = f.manager.servers.filter(s => s.id !== 'active'); f.manager.current = 0;
  await f.view.refreshVisibleAfterSyncPage(1);
  assert.equal(f.view.totalCachedCount, 6);
  f.view.viewAll = false;
  assert.deepEqual(Array.from(f.view.getVisibleHistoryKeys()), ['no-key-history']);
  await f.view.refreshVisibleAfterSyncPage(1);
  assert.equal(f.view.totalCachedCount, 1);
});

test('全部范围的平铺/分组分页、搜索、计数、组选、全选及导出查询覆盖相同未过期历史', async t => {
  const f = fixture(t);
  for (const key of ['active', 'deleted', 'no-key-history']) {
    f.add(key, 1, 100); f.add(key, 2, 50); f.add(key, 3, 200, 1);
  }
  await f.view.refreshVisibleAfterSyncPage(1);
  const keys = f.view.getVisibleHistoryKeys();
  const rows = Array.from(f.view.messages);
  const older = await f.cache.loadAllFlatOlder(keys, rows[rows.length - 1], 99);
  const all = rows.concat(Array.from(older));
  const identities = new Set(all.map(m => JSON.stringify([m.deviceKey, m.id])));
  assert.equal(all.length, 6); assert.equal(identities.size, 6);
  assert.ok(all.every(m => m.id !== 3));
  assert.deepEqual(new Set(await f.cache.getAllIdentities(keys)), identities);
  assert.deepEqual(new Set(await f.cache.getGroupIdentities(keys, 'g')), identities);
  await f.view.toggleAllSelection();
  assert.deepEqual(new Set(f.view.selectedIds), identities);
  f.view.selectedIds = [];
  await f.view.setGroupSelection([all[0]], true);
  assert.deepEqual(new Set(f.view.selectedIds), identities);
  const searched = await f.cache.searchLocal(keys, 'history', null, 2);
  const rest = await f.cache.searchLocal(keys, 'history', searched[searched.length - 1], 99);
  assert.deepEqual(new Set([...searched, ...rest].map(m => JSON.stringify([m.deviceKey, m.id]))), identities);
  const grouped = await f.cache.loadAllGroupedLatest(keys, 2);
  const groupRest = await f.cache.loadAllGroupOlder(keys, 'g', grouped.messages[grouped.messages.length - 1], 99);
  assert.equal(grouped.totals.get('g'), 6);
  assert.deepEqual(new Set([...grouped.messages, ...groupRest].map(m => JSON.stringify([m.deviceKey, m.id]))), identities);
  assert.equal((await f.cache.getSelectedGroupCounts(keys, [...identities])).get('g'), 6);
  const exported = [];
  for (const key of keys) exported.push(...await f.cache.loadAllForExport(key));
  assert.deepEqual(new Set(exported.map(m => JSON.stringify([m.deviceKey, m.id]))), identities);
});

for (const fail of ['query', 'first', 'field', 'next', 'close']) {
  test(`来源读取 ${fail} 失败返回 null、释放结果集、保留页面快照并可重试`, async t => {
    const f = fixture(t); f.add('deleted', 1);
    await f.view.refreshVisibleAfterSyncPage(1);
    const before = f.view.messages; const scope = f.view.getVisibleHistoryKeys();
    f.state.fail = fail; const closed = f.state.closed;
    assert.equal(await f.cache.getStoredSourceKeys(), null);
    assert.equal(f.state.closed - closed, fail === 'query' ? 0 : 1);
    f.view.searchActive = true;
    await f.view.refreshVisibleAfterSyncPage(1);
    assert.equal(f.view.messages, before);
    assert.deepEqual(f.view.getVisibleHistoryKeys(), scope);
    assert.equal(f.view.searchError, true); assert.equal(f.view.searchLoading, false);
    f.view.updateSyncErrorPresentation();
    assert.equal(f.view.errorMsg, 'app.string.notify_load_failed');
    assert.equal(f.view.needGuideToConfig(), false);
    f.state.fail = '';
    await f.view.fetchSearchPage(f.view.searchSeq, null);
    assert.equal(f.view.historyScopeReadFailed, false);
    assert.equal(f.view.searchError, false);
    assert.equal(f.view.searchResults.length, 1);
  });
}

test('数据库不可用不假装空库；真正空库交付空列表', async t => {
  const f = fixture(t); f.state.unavailable = true;
  assert.equal(await f.cache.getStoredSourceKeys(), null);
  f.state.unavailable = false;
  assert.equal((await f.cache.getStoredSourceKeys()).length, 0);
});

test('首次来源失败不交付配置子集，搜索重试恢复后由新代次读取完整历史', async t => {
  const f = fixture(t); f.add('deleted', 1); f.state.fail = 'query';
  f.view.searchActive = true;
  await f.view.refreshVisibleAfterSyncPage(1);
  assert.equal(f.view.historyScopeReady, false);
  assert.equal(f.view.messages.length, 0);
  assert.equal(f.view.searchError, true);
  f.state.fail = '';
  await f.view.fetchSearchPage(f.view.searchSeq, null);
  assert.equal(f.view.historyScopeReady, true);
  await f.view.fetchSearchPage(f.view.searchSeq, null);
  assert.equal(f.view.searchError, false);
  assert.equal(f.view.searchResults[0].deviceKey, 'deleted');
});

test('全部来源不完整时拒绝整组/全部删除，保留数据库；明确单条仍可按复合身份删除', async t => {
  const f = fixture(t); f.add('deleted', 1); f.add('active', 1);
  for (const group of [null, 'g']) {
    const result = await f.view.deleteManualIdsWhileSyncPaused(null, group);
    assert.equal(result.localFailed, true);
    assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 2);
  }
  const result = await f.view.deleteManualIdsWhileSyncPaused(['["deleted",1]'], null);
  assert.equal(result.localFailed, false);
  assert.deepEqual(Array.from(result.deletedIds), ['["deleted",1]']);
  assert.equal(f.db.prepare('SELECT device_key FROM notify_message').get().device_key, 'active');
});

test('来源读取失败后批量选择不假装完成全选或组选', async t => {
  const f = fixture(t); f.add('deleted', 1);
  await f.view.refreshVisibleAfterSyncPage(1);
  f.view.historyScopeReadFailed = true;
  await f.view.toggleAllSelection();
  await f.view.setGroupSelection(f.view.messages, true);
  assert.equal(f.view.selectedIds.length, 0);
});

test('首次来源在途时搜索等待，完整范围交付后重查而不使用配置子集', async t => {
  const f = fixture(t); f.add('deleted', 1); let release;
  f.state.sourceHold = new Promise(resolve => { release = resolve; });
  const pending = f.view.refreshVisibleAfterSyncPage(1);
  f.view.searchActive = true; f.view.searchLoading = true;
  await f.view.fetchSearchPage(1, null);
  assert.equal(f.view.searchLoading, true);
  assert.ok(!f.state.queries.some(sql => sql.includes('LIKE')));
  release(); await pending;
  assert.equal(f.state.searchSchedules, 1);
  assert.equal(f.view.historyScopeReady, true);
  await f.view.fetchSearchPage(f.view.searchSeq, null);
  assert.equal(f.view.searchResults[0].deviceKey, 'deleted');
});

test('来源读取期间切到单服务并排队刷新，旧范围不回写且新范围仍能补读', async t => {
  const f = fixture(t); f.add('deleted', 1); f.add('no-key-history', 2); let release;
  f.state.sourceHold = new Promise(resolve => { release = resolve; });
  const old = f.view.refreshVisibleAfterSyncPage(1);
  f.view.viewAll = false; f.manager.current = 1; f.view.loadSeq++;
  await f.view.refreshVisibleAfterSyncPage(2);
  release(); await old;
  assert.deepEqual(Array.from(f.view.messages, m => m.deviceKey), ['no-key-history']);
  assert.equal(f.view.historyScopeReady, false);
  assert.equal(f.view.pageRefreshInFlight, false);
});

test('全部清空覆盖已删除服务的本地历史，单服务清空保留其它来源，均不调用网络', async t => {
  const f = fixture(t); f.add('deleted', 1); f.add('no-key-history', 1); f.add('active', 1);
  await f.view.refreshVisibleAfterSyncPage(1);
  f.view.viewAll = false; f.manager.current = 1;
  const single = await f.view.deleteManualIdsWhileSyncPaused(null, null);
  assert.equal(single.localFailed, false); assert.equal(single.deletedIds.length, 1);
  assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 2);
  f.view.viewAll = true;
  const all = await f.view.deleteManualIdsWhileSyncPaused(null, null);
  assert.equal(all.localFailed, false); assert.equal(all.deletedIds.length, 2);
  assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 0);
});

test('已删除服务的解密失败历史只清本地，不使用其它当前服务发远端请求', async t => {
  const f = fixture(t); f.add('deleted', 1);
  f.db.prepare('UPDATE notify_message SET encrypted=1,ciphertext=?,title=?,body=?').run(
    'fictional-ciphertext', f.model.encryptionTitleVariants()[0], f.model.decryptionBodyVariants()[0]);
  await f.view.refreshVisibleAfterSyncPage(1);
  const result = await f.view.deleteManualIdsWhileSyncPaused(null, null);
  assert.equal(result.localFailed, false);
  assert.equal(result.remoteFailed, 0);
  assert.equal(result.deletedIds.length, 1);
  assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 0);
});

// 独立命中真实 SQL 阶段，避免只测试第一条查询失败而漏掉部分结果的交付。
const groupKeysSql = sql => sql.startsWith('SELECT DISTINCT group_key');
const groupMessageSql = sql => sql.startsWith('SELECT *') && sql.includes('AND group_key=?') && !sql.includes('timestamp <');
const groupCountSql = sql => sql.startsWith('SELECT COUNT(*) AS cnt');
const totalsSql = sql => sql.startsWith('SELECT group_key, COUNT(*) AS cnt');
const olderSql = sql => sql.includes('AND group_key=?') && sql.includes('timestamp <');

for (const [stage, match, failures] of [
  ['分组枚举', groupKeysSql, ['query', 'first', 'field', 'next', 'close']],
  ['分组消息', groupMessageSql, ['query', 'first', 'field', 'next', 'close']],
  ['分组计数', groupCountSql, ['query', 'first', 'field', 'close']]
]) {
  for (const failKind of failures) {
    test(`${stage} ${failKind} 失败整份返回 null，已打开结果集均释放，重试正常`, async t => {
      const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2);
      f.state.failSql = match; f.state.failKind = failKind;
      assert.equal(await f.cache.loadAllGroupedLatest(['deleted'], 10), null);
      assert.equal(f.state.closed, f.state.queries.length - (failKind === 'query' ? 1 : 0));
      f.state.failKind = '';
      const result = await f.cache.loadAllGroupedLatest(['deleted'], 10);
      assert.equal(result.messages.length, 2); assert.equal(result.totals.get('g'), 2);
    });
  }
}

for (const [stage, match, run] of [
  ['全部计数', totalsSql, f => f.cache.getAllGroupTotals(['deleted'])],
  ['组内分页', olderSql, f => f.cache.loadAllGroupOlder(['deleted'], 'g',
    { id: 99, timestamp: 99, deviceKey: 'deleted' }, 10)]
]) {
  for (const failKind of ['query', 'first', 'field', 'next', 'close']) {
    test(`${stage} ${failKind} 不交付空或部分结果，并释放结果集`, async t => {
      const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2);
      f.state.failSql = match; f.state.failKind = failKind;
      assert.equal(await run(f), null);
      assert.equal(f.state.closed, failKind === 'query' ? 0 : 1);
      f.state.failKind = '';
      assert.ok(await run(f));
    });
  }
}

test('计数读到第二个组才失败也不返回第一个组的部分计数', async t => {
  const f = fixture(t); f.add('deleted', 1, 1, 0, 'a'); f.add('deleted', 2, 2, 0, 'b');
  f.state.failSql = totalsSql; f.state.failKind = 'field'; f.state.failAtRow = 1;
  assert.equal(await f.cache.getAllGroupTotals(['deleted']), null);
  assert.equal(f.state.closed, 1);
});

test('数据库不可用返回 null；明确空来源及真正无消息分别保留正常空结果', async t => {
  const f = fixture(t); f.state.unavailable = true;
  assert.equal(await f.cache.loadAllGroupedLatest(['deleted'], 10), null);
  assert.equal(await f.cache.getAllGroupTotals(['deleted']), null);
  assert.equal(await f.cache.loadAllGroupOlder(['deleted'], 'g', { id: 99 }, 10), null);
  assert.equal((await f.cache.loadAllGroupedLatest([], 10)).messages.length, 0);
  assert.equal((await f.cache.getAllGroupTotals([])).size, 0);
  assert.equal((await f.cache.loadAllGroupOlder([], 'g', { id: 99 }, 10)).length, 0);
  f.state.unavailable = false;
  assert.equal((await f.cache.loadAllGroupedLatest(['deleted'], 10)).messages.length, 0);
  assert.equal((await f.cache.getAllGroupTotals(['deleted'])).size, 0);
});

for (const grouped of [true, false]) {
  test(`${grouped ? '分组' : '平铺计数'}刷新失败保留快照，远端成功不清错误，重试及真正空库可提交`, async t => {
    const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2);
    f.view.groupEnabled = grouped;
    await f.view.refreshVisibleAfterSyncPage(1);
    const before = { messages: f.view.messages, totals: f.view.groupTotals,
      count: f.view.totalCachedCount, revision: f.view.displayedSyncRevision };
    f.state.failSql = grouped ? groupMessageSql : totalsSql; f.state.failKind = 'field';
    f.view.syncRevision++;
    await f.view.refreshVisibleAfterSyncPage(1);
    assert.equal(f.view.messages, before.messages); assert.equal(f.view.groupTotals, before.totals);
    assert.equal(f.view.totalCachedCount, before.count); assert.equal(f.view.displayedSyncRevision, before.revision);
    assert.equal(f.view.listReadFailed, true); assert.equal(f.view.pageRefreshInFlight, false);
    assert.deepEqual(f.state.notices, ['app.string.notify_load_failed_retry']);
    f.view.updateSyncErrorPresentation();
    assert.equal(f.view.errorMsg, 'app.string.notify_load_failed'); assert.equal(f.view.needGuideToConfig(), false);
    f.state.failKind = ''; f.add('deleted', 3);
    await f.view.refreshVisibleAfterSyncPage(1);
    assert.equal(f.view.listReadFailed, false); assert.equal(f.view.errorMsg, '');
    assert.equal(f.view.totalCachedCount, 3);
    f.db.exec('DELETE FROM notify_message'); await f.view.refreshVisibleAfterSyncPage(1);
    assert.equal(f.view.totalCachedCount, 0); assert.equal(f.view.messages.length, 0);
  });
}

test('首次分组读取失败显示本地错误，不当作空库或配置指南', async t => {
  const f = fixture(t); f.add('deleted', 1); f.view.groupEnabled = true;
  f.state.failSql = groupKeysSql; f.state.failKind = 'query';
  await f.view.refreshVisibleAfterSyncPage(1);
  assert.equal(f.view.messages.length, 0); assert.equal(f.view.listReadFailed, true);
  f.view.updateSyncErrorPresentation();
  assert.equal(f.view.errorMsg, 'app.string.notify_load_failed'); assert.equal(f.view.needGuideToConfig(), false);
});

test('刷新补回超过首屏的组历史失败，不截短原来已加载的历史', async t => {
  const f = fixture(t); for (let id = 1; id <= 501; id++) f.add('deleted', id);
  f.view.groupEnabled = true; await f.view.refreshVisibleAfterSyncPage(1);
  await f.view.loadMoreInGroup('g'); assert.equal(f.view.messages.length, 501);
  const before = f.view.messages;
  f.state.failSql = olderSql; f.state.failKind = 'next';
  await f.view.refreshVisibleAfterSyncPage(1);
  assert.equal(f.view.messages, before); assert.equal(f.view.messages.length, 501);
  assert.equal(f.view.totalCachedCount, 501); assert.equal(f.view.listReadFailed, true);
  f.state.failKind = ''; await f.view.refreshVisibleAfterSyncPage(1);
  assert.equal(f.view.messages.length, 501); assert.equal(f.view.listReadFailed, false);
});

test('组内加载更多失败保留原页并解除忙状态，重试可继续读历史', async t => {
  const f = fixture(t); for (let id = 1; id <= 501; id++) f.add('deleted', id);
  f.view.groupEnabled = true; await f.view.refreshVisibleAfterSyncPage(1);
  const before = f.view.messages; f.state.failSql = olderSql; f.state.failKind = 'field';
  await f.view.loadMoreInGroup('g');
  assert.equal(f.view.messages, before); assert.equal(f.view.groupLoadingMore.size, 0);
  assert.deepEqual(f.state.notices, ['app.string.notify_load_failed_retry']);
  f.state.failKind = ''; await f.view.loadMoreInGroup('g');
  assert.equal(f.view.messages.length, 501); assert.equal(f.view.groupLoadingMore.size, 0);
});

test('旧分组失败期间切换服务并排队，旧失败不提示且最新范围仍正常加载', async t => {
  const f = fixture(t); f.add('deleted', 1); f.add('no-key-history', 2); f.view.groupEnabled = true;
  let release, entered; const started = new Promise(resolve => { entered = resolve; });
  const hold = new Promise(resolve => { release = resolve; });
  f.state.failSql = groupMessageSql; f.state.failKind = 'query';
  f.state.queryHold = { match: sql => { if (!groupMessageSql(sql)) return false; entered(); return true; }, promise: hold };
  const pending = f.view.refreshVisibleAfterSyncPage(1); await started;
  f.view.loadSeq++; f.view.viewAll = false; f.manager.current = 1; f.view.groupEnabled = false;
  await f.view.refreshVisibleAfterSyncPage(2); release(); await pending;
  assert.deepEqual(Array.from(f.view.messages, m => m.deviceKey), ['no-key-history']);
  assert.equal(f.view.listReadFailed, false); assert.deepEqual(f.state.notices, []);
});

// 身份枚举是选择与删除的共同前置条件，不允许返回部分身份。
const identitySql = sql => sql.startsWith('SELECT device_key, id FROM');
for (const group of [null, 'g']) {
  for (const failKind of ['query', 'first', 'column', 'field', 'next', 'close']) {
    test(`${group === null ? '全部' : '分组'}身份 ${failKind} 失败返回 null 且释放结果集`, async t => {
      const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2);
      f.state.failSql = identitySql; f.state.failKind = failKind;
      const run = () => group === null ? f.cache.getAllIdentities(['deleted']) : f.cache.getGroupIdentities(['deleted'], group);
      assert.equal(await run(), null);
      assert.equal(f.state.closed, failKind === 'query' ? 0 : 1);
      f.state.failKind = '';
      assert.deepEqual(new Set(await run()), new Set(['["deleted",1]', '["deleted",2]']));
    });
  }
  test(`${group === null ? '全部' : '分组'}身份第二条读取失败，也不能交付第一条身份`, async t => {
    const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2);
    f.state.failSql = identitySql; f.state.failKind = 'field'; f.state.failAtRow = 1;
    const result = group === null ? await f.cache.getAllIdentities(['deleted']) :
      await f.cache.getGroupIdentities(['deleted'], group);
    assert.equal(result, null); assert.equal(f.state.closed, 1);
  });
  test(`${group === null ? '全部' : '整组'}删除枚举失败在任何删除前中止，重试才清理`, async t => {
    const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2);
    await f.view.refreshVisibleAfterSyncPage(1);
    f.state.failSql = identitySql; f.state.failKind = 'field'; f.state.failAtRow = 1;
    const beforeQueries = f.state.queries.length;
    const result = await f.view.deleteManualIdsWhileSyncPaused(null, group);
    assert.equal(result.localFailed, true); assert.equal(result.deletedIds.length, 0);
    assert.equal(f.state.transactions, 0);
    assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 2);
    assert.ok(f.state.queries.slice(beforeQueries).every(identitySql));
    f.state.failKind = '';
    const retry = await f.view.deleteManualIdsWhileSyncPaused(null, group);
    assert.equal(retry.localFailed, false); assert.equal(retry.deletedIds.length, 2);
    assert.equal(f.state.transactions, 1);
    assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 0);
  });
}

test('身份查询数据库不可用返回 null；明确空来源和正常空库返回空数组', async t => {
  const f = fixture(t); f.state.unavailable = true;
  assert.equal(await f.cache.getAllIdentities(['deleted']), null);
  assert.equal(await f.cache.getGroupIdentities(['deleted'], 'g'), null);
  assert.equal((await f.cache.getAllIdentities([])).length, 0);
  assert.equal((await f.cache.getGroupIdentities([], 'g')).length, 0);
  f.state.unavailable = false;
  assert.equal((await f.cache.getAllIdentities(['deleted'])).length, 0);
  assert.equal((await f.cache.getGroupIdentities(['deleted'], 'g')).length, 0);
});

for (const failure of ['null', 'throw']) {
  test(`长按多选分组 ${failure} 不进入多选、不改选择且可重试`, async t => {
    const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2);
    await f.view.refreshVisibleAfterSyncPage(1); f.view.groupEnabled = true; f.view.isEditing = false;
    f.view.selectedIds = ['old-selection']; const before = f.view.selectedIds;
    const original = f.cache.getGroupIdentities;
    f.cache.getGroupIdentities = async () => { if (failure === 'throw') throw new Error('fixture'); return null; };
    const target = { grouped: true, groupKey: 'g', groupTotal: 2, message: f.view.messages[0] };
    await f.view.handleContextAction('select-group', target);
    assert.equal(f.view.isEditing, false); assert.equal(f.view.selectedIds, before);
    assert.deepEqual(f.state.notices, ['app.string.notify_load_failed_retry']);
    f.cache.getGroupIdentities = original;
    await f.view.handleContextAction('select-group', target);
    assert.equal(f.view.isEditing, true);
    assert.deepEqual(new Set(f.view.selectedIds), new Set(['["deleted",1]', '["deleted",2]']));
  });
  for (const change of ['generation', 'scope', 'hidden', 'mode']) {
    test(`长按多选分组 ${change} 后迟到 ${failure} 不提示、不进入编辑`, async t => {
      const f = fixture(t); f.add('deleted', 1); await f.view.refreshVisibleAfterSyncPage(1);
      f.view.groupEnabled = true; f.view.isEditing = false;
      let resolve, reject, entered; const started = new Promise(res => { entered = res; });
      f.cache.getGroupIdentities = () => new Promise((res, rej) => { resolve = res; reject = rej; entered(); });
      const pending = f.view.handleContextAction('select-group',
        { grouped: true, groupKey: 'g', groupTotal: 1, message: f.view.messages[0] });
      await started;
      if (change === 'generation') f.view.cancelContextSelection();
      if (change === 'scope') { f.view.viewAll = false; f.manager.current = 1; }
      if (change === 'hidden') f.view.contextAllowed = false;
      if (change === 'mode') f.view.groupEnabled = false;
      if (failure === 'null') resolve(null); else reject(new Error('late-fixture'));
      await pending;
      assert.equal(f.view.isEditing, false); assert.deepEqual(f.state.notices, []);
    });
  }
}

// 失败项检查必须完整成功，之后才允许检查服务器实例或删除任何本地/远端记录。
const failureSql = sql => sql.startsWith('SELECT *') && sql.includes("encrypted=1 AND ciphertext<>''");
const pairFailureSql = sql => sql.startsWith('SELECT *') && sql.includes('device_key=? AND id IN');

/** 将虚构通知标为缺密钥占位，使用实际模型的历史文案而非依赖当前界面语言。 */
function markEncrypted(f) {
  f.db.prepare('UPDATE notify_message SET encrypted=1,ciphertext=?,title=?,body=?').run(
    'fictional-ciphertext', f.model.encryptionTitleVariants()[0], f.model.decryptionBodyVariants()[0]);
}

for (const group of [null, 'g']) {
  for (const failKind of ['query', 'first', 'column', 'field', 'next', 'close']) {
    test(`${group === null ? '全部' : '整组'}失败项 ${failKind} 拒绝而非交付部分结果，释放后可重试`, async t => {
      const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2); markEncrypted(f);
      f.state.failSql = failureSql; f.state.failKind = failKind;
      await assert.rejects(f.cache.loadDecryptionFailures(['deleted'], group));
      assert.equal(f.state.closed, failKind === 'query' ? 0 : 1);
      f.state.failKind = '';
      assert.equal((await f.cache.loadDecryptionFailures(['deleted'], group)).length, 2);
    });
  }

  test(`${group === null ? '全部' : '整组'}身份读完后数据库不可用，中止删除、提示重试并释放同步门禁`, async t => {
    const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2); markEncrypted(f);
    await f.view.refreshVisibleAfterSyncPage(1);
    const getStore = f.cache.getStore; let calls = 0;
    f.cache.getStore = async () => ++calls === 2 ? null : getStore();
    const result = await f.view.deleteManualIds(null, group);
    assert.equal(result.localFailed, true); assert.equal(result.deletedIds.length, 0);
    assert.equal(f.state.syncStarts, 1); assert.equal(f.state.syncEnds, 1);
    assert.equal(f.state.transactions, 0); assert.deepEqual(f.state.remoteCalls, []);
    assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 2);
    await f.view.finishManualDeletion(result, {});
    assert.deepEqual(f.state.notices, ['app.string.notify_delete_failed_retry']);
    f.cache.getStore = getStore;
    const retry = await f.view.deleteManualIds(null, group);
    assert.equal(retry.localFailed, false); assert.equal(retry.deletedIds.length, 2);
    assert.equal(f.state.syncStarts, 2); assert.equal(f.state.syncEnds, 2);
  });

  test(`${group === null ? '全部' : '整组'}失败项第二条才损坏，也不删除已读出的第一条`, async t => {
    const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2); markEncrypted(f);
    await f.view.refreshVisibleAfterSyncPage(1);
    f.state.failSql = failureSql; f.state.failKind = 'field'; f.state.failAtRow = 1;
    const closed = f.state.closed;
    const result = await f.view.deleteManualIds(null, group);
    assert.equal(result.localFailed, true); assert.equal(result.deletedIds.length, 0);
    assert.equal(f.state.closed - closed, 2); // 身份枚举及失败项结果集均释放。
    assert.equal(f.state.transactions, 0); assert.deepEqual(f.state.remoteCalls, []);
    assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 2);
  });
}

test('失败项查询区分数据库不可用、明确空来源和正常无匹配记录', async t => {
  const f = fixture(t); f.state.unavailable = true;
  await assert.rejects(f.cache.loadDecryptionFailures(['deleted']));
  assert.equal((await f.cache.loadDecryptionFailures([])).length, 0);
  f.state.unavailable = false; f.add('deleted', 1);
  assert.equal((await f.cache.loadDecryptionFailures(['deleted'])).length, 0);
});

test('单条/多选检查保持原有失败拒绝规则，跨第二批失败不交付前500条', async t => {
  const f = fixture(t);
  for (let id = 1; id <= 501; id++) f.add('deleted', id);
  markEncrypted(f);
  let batch = 0; f.state.failSql = sql => pairFailureSql(sql) && ++batch === 2;
  f.state.failKind = 'field';
  await assert.rejects(f.cache.loadDecryptionFailuresByPairs(['deleted'],
    Array.from({ length: 501 }, (_, i) => ({ deviceKey: 'deleted', id: i + 1 }))));
  assert.equal(f.state.closed, 2); assert.equal(f.state.transactions, 0);
  f.state.unavailable = true;
  await assert.rejects(f.cache.loadDecryptionFailuresByPairs(['deleted'], [{ deviceKey: 'deleted', id: 1 }]));
});

test('当前实例失败项检查失败不触发远端请求，重试成功后仍先验实例再删远端和本地', async t => {
  const f = fixture(t); const key = '["db:active-instance","current"]';
  f.manager.servers[0].historyKeys = [key]; f.add(key, 1); markEncrypted(f);
  await f.view.refreshVisibleAfterSyncPage(1);
  f.state.remoteHandler = {
    getMessages: async () => { f.state.remoteCalls.push('probe'); return { ok: true, instancePersistent: true, instanceId: 'active-instance' }; },
    deleteMessage: async id => { f.state.remoteCalls.push(`delete:${id}`); return ''; }
  };
  f.state.failSql = failureSql; f.state.failKind = 'next';
  const failure = await f.view.deleteManualIds(null, null);
  assert.equal(failure.localFailed, true); assert.deepEqual(f.state.remoteCalls, []);
  assert.equal(f.state.transactions, 0);
  f.state.failKind = '';
  const result = await f.view.deleteManualIds(null, null);
  assert.equal(result.localFailed, false); assert.equal(result.remoteFailed, 0); assert.equal(result.deletedIds.length, 1);
  assert.deepEqual(f.state.remoteCalls, ['service', 'probe', 'service', 'delete:1']);
  assert.equal(f.state.transactions, 1);
});

/** 可控异步点用于验证确认、暂停同步、查库与远端校验之间的范围变化。 */
function deferred() {
  let resolve, reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

/** 两个当前实例拥有相同数字 ID，所有远端交互仅由可断言的替身记录。 */
async function snapshotFixture(t) {
  const f = fixture(t);
  const a = '["db:active-instance","current"]'; const b = '["db:b-instance","b-key"]';
  f.manager.servers[0].historyKeys = [a];
  Object.assign(f.manager.servers[1], { deviceKey: 'b-key', instanceId: 'b-instance', clientToken: 'token-b', historyKeys: [b] });
  f.add(a, 1); f.add(b, 1); markEncrypted(f);
  f.view.viewAll = false; await f.view.refreshVisibleAfterSyncPage(1);
  const calls = [];
  f.state.remoteHandler = {
    getMessages: async (_ctx, _after, _before, _limit, _deleted, server) => {
      calls.push(['probe', server.id, server.baseURL, server.deviceKey, server.clientToken, server.instanceId]);
      return { ok: true, instancePersistent: true, instanceId: server.instanceId };
    },
    deleteMessage: async (id, _ctx, server) => {
      calls.push(['delete', server.id, server.baseURL, server.deviceKey, server.clientToken, server.instanceId, id]); return '';
    }
  };
  return { ...f, a, b, calls, aIdentity: JSON.stringify([a, 1]), bIdentity: JSON.stringify([b, 1]) };
}

for (const mode of ['all', 'group', 'selected']) {
  for (const stage of ['sync-pause', 'identity-query']) {
    test(`${mode} ${stage} 等待期间切换到同ID的服务B，仍只检查并删除已确认的A`, async t => {
      const f = await snapshotFixture(t); const hold = deferred(); const entered = deferred();
      if (stage === 'sync-pause') f.state.syncHold = hold.promise;
      else f.state.queryHold = { match: sql => {
        const matches = mode === 'selected' ? pairFailureSql(sql) : identitySql(sql);
        if (matches) entered.resolve(); return matches;
      }, promise: hold.promise };
      const pending = f.view.deleteManualIds(mode === 'selected' ? [f.aIdentity] : null, mode === 'group' ? 'g' : null);
      if (stage === 'identity-query') await entered.promise;
      f.manager.current = 1; f.view.loadSeq++; f.view.contextActionGeneration++;
      hold.resolve(); const result = await pending;
      assert.equal(result.localFailed, false); assert.equal(result.remoteFailed, 0);
      assert.deepEqual(Array.from(result.deletedIds), [f.aIdentity]);
      assert.deepEqual(f.calls.map(call => [call[0], call[1]]), [['probe', 'active'], ['delete', 'active']]);
      assert.equal(f.db.prepare('SELECT device_key FROM notify_message').get().device_key, f.b);
      assert.equal(f.state.syncStarts, 1); assert.equal(f.state.syncEnds, 1);
    });
  }
}

test('已确认全部模式在切到单服务后仍只按原聚合快照执行，不重选当前范围', async t => {
  const f = await snapshotFixture(t); f.view.viewAll = true;
  await f.view.refreshVisibleAfterSyncPage(1);
  const hold = deferred(); f.state.syncHold = hold.promise;
  const pending = f.view.deleteManualIds(null);
  f.view.viewAll = false; f.manager.current = 1; hold.resolve();
  const result = await pending;
  assert.deepEqual(new Set(result.deletedIds), new Set([f.aIdentity, f.bIdentity]));
  assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 0);
});

test('等待暂停同步时外部修改传入ID数组，不扩大已受理的多选删除', async t => {
  const f = await snapshotFixture(t); const hold = deferred(); f.state.syncHold = hold.promise;
  const ids = [f.aIdentity]; const pending = f.view.deleteManualIds(ids);
  ids.push(f.bIdentity); hold.resolve(); const result = await pending;
  assert.deepEqual(Array.from(result.deletedIds), [f.aIdentity]);
  assert.equal(f.db.prepare('SELECT device_key FROM notify_message').get().device_key, f.b);
});

test('显式单条来源不在当前视图时，仍按目标来源检查失败项，不跳过远端校验', async t => {
  const f = await snapshotFixture(t); f.manager.current = 1;
  const result = await f.view.deleteManualIds([f.aIdentity]);
  assert.deepEqual(Array.from(result.deletedIds), [f.aIdentity]);
  assert.deepEqual(f.calls.map(call => call[1]), ['active', 'active']);
});

test('远端实例校验等待中修改原服务器对象，后续删除仍使用同一值副本', async t => {
  const f = await snapshotFixture(t); const entered = deferred(); const hold = deferred();
  const original = f.state.remoteHandler.getMessages;
  f.state.remoteHandler.getMessages = async (...args) => { const result = await original(...args); entered.resolve(); await hold.promise; return result; };
  const pending = f.view.deleteManualIds([f.aIdentity]); await entered.promise;
  Object.assign(f.manager.servers[0], { baseURL: 'https://changed.invalid', deviceKey: 'changed-key',
    clientToken: 'changed-token', instanceId: 'changed-instance' });
  f.manager.servers[0].historyKeys.push('changed-history');
  hold.resolve(); const result = await pending;
  assert.equal(result.remoteFailed, 0);
  assert.deepEqual(f.calls[0], ['probe', 'active', 'https://active.invalid', 'current', 'token-active', 'active-instance']);
  assert.deepEqual(f.calls[1], ['delete', 'active', 'https://active.invalid', 'current', 'token-active', 'active-instance', 1]);
});

test('值副本不绕过实例校验：服务实际实例不匹配仍保留本地失败通知', async t => {
  const f = await snapshotFixture(t);
  f.state.remoteHandler.getMessages = async () => ({ ok: true, instancePersistent: true, instanceId: 'rebuilt-instance' });
  const result = await f.view.deleteManualIds([f.aIdentity]);
  assert.equal(result.remoteFailed, 1); assert.equal(result.deletedIds.length, 0);
  assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 2);
  assert.equal(f.calls.length, 0);
});

/** 四个确认入口共用实际确认校验；原生弹窗用可控确认结果代替。 */
function openDeleteConfirmation(f, kind) {
  const answer = deferred(); f.view.confirmDanger = () => answer.promise;
  f.view.selectedIds = [f.aIdentity];
  if (kind === 'all') f.view.confirmDeleteAll();
  if (kind === 'group') f.view.confirmDeleteGroup({ groupKey: 'g', total: 1 });
  if (kind === 'selected') f.view.confirmDeleteSelected();
  if (kind === 'one') f.view.confirmDeleteOne(f.view.messages[0], true);
  return answer;
}

for (const kind of ['all', 'group', 'selected', 'one']) {
  for (const change of ['scope', 'selection', 'config', 'hidden']) {
    test(`${kind}确认前${change}变化，旧确认不启动任何删除`, async t => {
      const f = await snapshotFixture(t); const answer = openDeleteConfirmation(f, kind);
      if (change === 'scope') f.manager.current = 1;
      if (change === 'selection') { f.view.toggleSelect('new-id'); f.view.toggleSelect('new-id'); }
      if (change === 'config') f.manager.servers[0].clientToken = 'changed-token';
      if (change === 'hidden') { f.view.contextActionGeneration++; f.view.indexPageVisible = false; }
      answer.resolve(true); await new Promise(setImmediate);
      assert.equal(f.state.syncStarts, 0); assert.equal(f.state.transactions, 0);
      assert.deepEqual(f.state.remoteCalls, []);
      assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 2);
    });
  }
}

for (const kind of ['all', 'group', 'selected', 'one']) {
  test(`${kind}正常确认固定目标并完成原界面收尾`, async t => {
    const f = await snapshotFixture(t); const answer = openDeleteConfirmation(f, kind);
    answer.resolve(true); await new Promise(setImmediate);
    assert.equal(f.state.syncEnds, 1);
    assert.equal(f.db.prepare('SELECT device_key FROM notify_message').get().device_key, f.b);
    assert.equal(f.view.selectedIds.length, 0); assert.equal(f.view.isEditing, false);
    assert.equal(f.state.notices.at(-1), 'app.string.notify_deleted_count');
  });
}

test('组对象在确认期间被外部修改，不把原g组删除改成后来h组', async t => {
  const f = await snapshotFixture(t); const answer = deferred(); f.view.confirmDanger = () => answer.promise;
  const section = { groupKey: 'g', total: 1 }; f.view.confirmDeleteGroup(section); section.groupKey = 'h';
  answer.resolve(true); await new Promise(setImmediate);
  assert.equal(f.db.prepare('SELECT device_key FROM notify_message').get().device_key, f.b);
});

test('搜索单删等待同步时先显示起势，事务成功后才擦除并移除结果', async t => {
  const f = await snapshotFixture(t);
  const animation = deferred();
  const entered = deferred();
  const sync = deferred();
  f.state.syncHold = sync.promise;
  f.view.searchActive = true;
  f.view.searchResults = [f.view.messages[0]];
  const snapshot = { release() { assert.fail('已播放的快照由动效释放'); } };
  let cueVisible = false;
  const target = {
    beginPending: () => {
      cueVisible = true;
      return () => { cueVisible = false; };
    },
    capture: async () => snapshot
  };
  f.view.sandController = {
    isPlaying: () => false,
    find: () => target,
    play: async (key, row, image) => {
      assert.equal(key, 'search:' + f.aIdentity);
      assert.equal(row, target);
      assert.equal(image, snapshot);
      assert.equal(cueVisible, false);
      assert.equal(f.db.prepare('SELECT device_key FROM notify_message').get().device_key, f.b);
      entered.resolve();
      await animation.promise;
    }
  };
  const answer = openDeleteConfirmation(f, 'one');
  answer.resolve(true);
  await new Promise(setImmediate);
  assert.equal(cueVisible, true);
  assert.equal(f.state.transactions, 0);
  assert.equal(f.view.searchResults.length, 1);
  sync.resolve();
  await entered.promise;
  assert.equal(f.view.searchResults.length, 1);
  animation.resolve();
  await new Promise(setImmediate);
  assert.equal(f.view.searchResults.length, 0);
});

test('单删失败释放快照并保留原卡片', async t => {
  const f = await snapshotFixture(t);
  let released = 0;
  let stopped = 0;
  const target = {
    beginPending: () => () => stopped++,
    capture: async () => ({ release: () => released++ })
  };
  f.view.sandController = {
    isPlaying: () => false,
    find: () => target,
    play: () => assert.fail('删除失败不能播放')
  };
  f.view.deleteManualIds = async () => ({ deletedIds: [], remoteFailed: 0, localFailed: true });
  const answer = openDeleteConfirmation(f, 'one');
  answer.resolve(true);
  await new Promise(setImmediate);
  assert.equal(released, 1);
  assert.equal(stopped, 1);
  assert.equal(f.view.messages.length, 1);
  assert.equal(f.state.notices.at(-1), 'app.string.notify_delete_failed_retry');
});

/** 构造批量删除沙化替身；key 精确映射到独立目标，便于断言部分成功和播放并发。 */
function installBatchSand(f) {
  const targets = new Map();
  const records = [];
  const snapshots = new Map();
  const animations = new Map();
  f.view.sandController = {
    isPlaying: () => false,
    find: key => targets.get(key),
    play: (key, row, image) => {
      assert.equal(row, targets.get(key));
      assert.equal(image, snapshots.get(key));
      const record = records.find(item => item.key === key);
      record.played = true;
      record.cueVisibleAtPlay = record.cueVisible;
      const pending = deferred();
      animations.set(key, pending);
      return pending.promise;
    }
  };
  return {
    records,
    animations,
    add(key) {
      const snapshot = { release: () => { const record = records.find(item => item.key === key); record.released = true; } };
      snapshots.set(key, snapshot);
      const record = { key, cueVisible: false, stopped: false, released: false, played: false, cueVisibleAtPlay: null };
      records.push(record);
      targets.set(key, {
        beginPending: () => { record.cueVisible = true; return () => { record.cueVisible = false; record.stopped = true; }; },
        capture: async () => snapshot
      });
    },
    async finish() {
      animations.forEach(pending => pending.resolve());
      await new Promise(setImmediate); await new Promise(setImmediate);
      await new Promise(setImmediate); await new Promise(setImmediate);
    }
  };
}

test('多选删除部分远端失败时只播放成功卡片并释放失败快照', async t => {
  const f = await snapshotFixture(t);
  f.add(f.a, 2, 2); await f.view.refreshVisibleAfterSyncPage(1);
  const a2Identity = JSON.stringify([f.a, 2]);
  f.db.prepare('UPDATE notify_message SET encrypted=1,ciphertext=?,title=?,body=? WHERE id=2').run(
    'fictional-ciphertext', f.model.encryptionTitleVariants()[0], f.model.decryptionBodyVariants()[0]);
  f.state.remoteHandler.deleteMessage = async id => id === 1 ? '' : 'fictional remote failure';
  const sand = installBatchSand(f);
  sand.add(`list:${f.aIdentity}`); sand.add(`list:${a2Identity}`);
  const entries = f.view.prepareManualDeleteSandBatch([f.aIdentity, a2Identity], null);
  assert.equal(entries.length, 2);
  assert.equal(sand.records.every(item => item.cueVisible), true);
  const request = f.view.captureManualDeleteRequest([f.aIdentity, a2Identity], null, 2);
  const outcome = await f.view.deleteManualIds(request.ids, request.groupKey, request);
  assert.equal(outcome.remoteFailed, 1);
  assert.deepEqual(Array.from(outcome.deletedIds), [f.aIdentity]);
  const playing = f.view.playManualDeleteSandBatch(entries, outcome, request);
  await new Promise(setImmediate); await new Promise(setImmediate);
  const success = sand.records.find(item => item.key === `list:${f.aIdentity}`);
  const failed = sand.records.find(item => item.key === `list:${a2Identity}`);
  assert.equal(success.played, true);
  assert.equal(success.cueVisibleAtPlay, false);
  assert.equal(failed.played, false);
  assert.equal(failed.released, true);
  assert.equal(failed.stopped, true);
  let settled = false; playing.then(() => { settled = true; });
  await new Promise(setImmediate);
  assert.equal(settled, false);
  await sand.finish(); await playing;
  assert.equal(settled, true);
});

test('折叠分组卡按真实行键播放，成员部分失败时保持原卡片', async t => {
  const f = await snapshotFixture(t);
  f.add(f.a, 2, 2); f.view.groupEnabled = true; await f.view.refreshVisibleAfterSyncPage(1);
  const rowKey = 'list:group-card:g:2:2';
  const full = installBatchSand(f); full.add(rowKey);
  const request = f.view.captureManualDeleteRequest(null, 'g', 2);
  const entries = f.view.prepareManualDeleteSandBatch(null, 'g');
  assert.equal(entries.length, 1);
  assert.equal(entries[0].rowKey, rowKey);
  const outcome = await f.view.deleteManualIds(null, 'g', request);
  assert.equal(outcome.deletedIds.length, 2);
  const playing = f.view.playManualDeleteSandBatch(entries, outcome, request);
  await new Promise(setImmediate); await new Promise(setImmediate);
  assert.equal(full.records[0].played, true);
  await full.finish(); await playing;

  const f2 = await snapshotFixture(t);
  f2.add(f2.a, 2, 2); f2.view.groupEnabled = true; await f2.view.refreshVisibleAfterSyncPage(1);
  f2.db.prepare('UPDATE notify_message SET encrypted=1,ciphertext=?,title=?,body=? WHERE id=2').run(
    'fictional-ciphertext', f2.model.encryptionTitleVariants()[0], f2.model.decryptionBodyVariants()[0]);
  f2.state.remoteHandler.deleteMessage = async id => id === 1 ? '' : 'fictional remote failure';
  const partial = installBatchSand(f2); partial.add(rowKey);
  const request2 = f2.view.captureManualDeleteRequest(null, 'g', 2);
  const entries2 = f2.view.prepareManualDeleteSandBatch(null, 'g');
  const outcome2 = await f2.view.deleteManualIds(null, 'g', request2);
  assert.deepEqual(Array.from(outcome2.deletedIds), [f2.aIdentity]);
  await f2.view.playManualDeleteSandBatch(entries2, outcome2, request2);
  assert.equal(partial.records[0].played, false);
  assert.equal(partial.records[0].released, true);
  assert.equal(partial.records[0].stopped, true);
});

test('沙化控制器允许多个目标并发播放，结束后逐项目释放播放状态', async () => {
  const controllerSource = read('components/notify/NotifySandRow.ets');
  const start = controllerSource.indexOf('export class NotifySandController');
  const end = controllerSource.indexOf('/** Canvas 只负责绘制');
  const { NotifySandController } = evaluate(
    controllerSource.slice(start, end).replace('export class', 'class') + '\nexports.NotifySandController=NotifySandController;');
  const controller = new NotifySandController();
  let playingCount = 0; let maxCount = 0; const completions = [];
  for (const key of ['list:a', 'list:b', 'list:c']) {
    const gate = deferred();
    const target = {
      beginPending: () => () => {}, capture: async () => null,
      play: async () => { playingCount++; maxCount = Math.max(maxCount, playingCount); await gate.promise;
        playingCount--; completions.push(key); },
      cancel: () => {}
    };
    controller.update(key, target, true);
    const snapshot = { release: () => assert.fail('有效目标不能提前释放快照') };
    controller.play(key, target, snapshot);
    if (key === 'list:c') {
      await new Promise(setImmediate); await new Promise(setImmediate);
      assert.equal(maxCount, 3);
      assert.equal(controller.isPlaying(), true);
    }
    controller[`gate${key}`] = gate;
  }
  controller['gatelist:a'].resolve(); await new Promise(setImmediate);
  assert.deepEqual(completions, ['list:a']);
  assert.equal(controller.isPlaying(), true);
  controller['gatelist:b'].resolve(); controller['gatelist:c'].resolve();
  await new Promise(setImmediate); await new Promise(setImmediate);
  assert.equal(controller.isPlaying(), false);
  assert.deepEqual(new Set(completions), new Set(['list:a', 'list:b', 'list:c']));
});

test('单删后可信快照只扣原行和对应组计数，一般无需回查全部分组', async t => {
  const f = await snapshotFixture(t);
  f.view.groupEnabled = true;
  const removed = f.view.messages[0];
  f.view.messages.push(f.model.fromRaw({ id: 2, group: removed.group, date: new Date().toISOString() }));
  f.view.groupTotals = new Map([[removed.group, 2], ['untouched', 160]]);
  f.view.totalCachedCount = 162;
  f.view.displayedSyncRevision = f.view.syncRevision;
  const request = f.view.captureManualDeleteRequest([f.aIdentity], null, 1);
  assert.equal(f.view.applySingleDeleteSnapshot(removed, request, f.view.syncRevision - 1, true), false);
  assert.equal(f.view.totalCachedCount, 162);
  assert.equal(f.view.applySingleDeleteSnapshot(removed, request, f.view.syncRevision, true), true);
  assert.equal(f.view.groupTotals.get(removed.group), 1);
  assert.equal(f.view.groupTotals.get('untouched'), 160);
  assert.equal(f.view.totalCachedCount, 161);
  assert.equal(f.view.messages.length, 1);
  assert.equal(f.view.applySingleDeleteSnapshot(removed, request, f.view.syncRevision, true), false);
  f.view.refreshVisibleAfterSyncPage = () => assert.fail('已局部交付无需重查全部分组');
  await f.view.finishManualDeletion({ deletedIds: [f.aIdentity], remoteFailed: 0, localFailed: false }, {}, request, true);
});

for (const change of ['selection', 'detail', 'scope', 'hidden']) {
  test(`旧删除完成时已有新${change}，不退出新编辑或关闭新详情`, async t => {
    const f = await snapshotFixture(t); f.view.selectedIds = [f.aIdentity];
    const request = f.view.captureManualDeleteRequest([f.aIdentity], null, 1);
    const result = await f.view.deleteManualIds(request.ids, null, request);
    if (change === 'selection') f.view.toggleSelect(f.bIdentity);
    if (change === 'detail') f.view.openMessageDetail(f.view.messages[0]);
    if (change === 'scope') { f.manager.current = 1; f.view.contextActionGeneration++; }
    if (change === 'hidden') { f.view.indexPageVisible = false; f.view.contextActionGeneration++; }
    const selected = f.view.selectedIds; const detail = f.view.showDetail;
    await f.view.finishManualDeletion(result, {}, request);
    assert.equal(f.view.selectedIds, selected); assert.equal(f.view.isEditing, true);
    assert.equal(f.view.showDetail, detail); assert.deepEqual(f.state.notices, []);
  });
}

test('收尾刷新等待期间产生新选择，也不能被旧删除退出编辑', async t => {
  const f = await snapshotFixture(t); f.view.selectedIds = [f.aIdentity];
  const request = f.view.captureManualDeleteRequest([f.aIdentity], null, 1);
  const result = await f.view.deleteManualIds(request.ids, null, request);
  const hold = deferred(); const entered = deferred();
  f.state.queryHold = { match: sql => { if (!totalsSql(sql)) return false; entered.resolve(); return true; }, promise: hold.promise };
  const finishing = f.view.finishManualDeletion(result, {}, request); await entered.promise;
  f.view.toggleSelect(f.bIdentity); const selected = f.view.selectedIds;
  hold.resolve(); await finishing;
  assert.equal(f.view.selectedIds, selected); assert.equal(f.view.isEditing, true);
  assert.deepEqual(f.state.notices, []);
});

for (const reopened of [false, true]) {
  test(`详情删除完成${reopened ? '不关闭重新打开的同一详情' : '关闭原详情'}`, async t => {
    const f = await snapshotFixture(t); const message = f.view.messages[0];
    f.view.isEditing = false; f.view.openMessageDetail(message);
    const hold = deferred(); f.state.syncHold = hold.promise;
    const answer = openDeleteConfirmation(f, 'one'); answer.resolve(true); await new Promise(setImmediate);
    if (reopened) { f.view.showDetail = false; f.view.openMessageDetail(message); }
    hold.resolve(); await new Promise(setImmediate);
    assert.equal(f.view.showDetail, reopened);
    assert.equal(f.db.prepare('SELECT device_key FROM notify_message').get().device_key, f.b);
  });
}


test('真实身份核验修正选择后，旧的未确认删除不能启动', async t => {
  const f = await snapshotFixture(t);
  f.view.selectedIds = [f.aIdentity];
  const answer = openDeleteConfirmation(f, 'selected');
  f.db.prepare('UPDATE notify_message SET expires_at=1 WHERE device_key=?').run(f.a);
  f.view.reconcileSelectedIdsAfterRefresh = Object.getPrototypeOf(f.view).reconcileSelectedIdsAfterRefresh;
  await f.view.reconcileSelectedIdsAfterRefresh();
  assert.equal(f.view.selectedIds.length, 0);
  answer.resolve(true); await new Promise(setImmediate);
  assert.equal(f.state.syncStarts, 0);
  assert.deepEqual(f.calls, []);
  assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM notify_message').get().n, 2);
});

test('真实核验在已确认删除等待期间修正选择，不改变原目标且旧收尾不退出编辑', async t => {
  const f = await snapshotFixture(t); f.view.selectedIds = [f.aIdentity];
  const request = f.view.captureManualDeleteRequest([f.aIdentity], null, 1);
  const hold = deferred(); f.state.syncHold = hold.promise;
  const deleting = f.view.deleteManualIds(request.ids, null, request);
  assert.equal(f.state.syncStarts, 1);
  f.db.prepare('UPDATE notify_message SET expires_at=1 WHERE device_key=?').run(f.a);
  f.view.reconcileSelectedIdsAfterRefresh = Object.getPrototypeOf(f.view).reconcileSelectedIdsAfterRefresh;
  await f.view.refreshVisibleAfterSyncPage(f.view.loadSeq); await new Promise(setImmediate);
  assert.equal(f.view.selectedIds.length, 0);
  assert.deepEqual(Array.from(request.ids), [f.aIdentity]);
  hold.resolve(); const result = await deleting;
  assert.ok(f.calls.some(call => call[0] === 'delete' && call[1] === 'active'));
  assert.equal(f.db.prepare('SELECT device_key FROM notify_message').get().device_key, f.b);
  await f.view.finishManualDeletion(result, {}, request);
  assert.equal(f.view.isEditing, true);
  assert.equal(f.view.selectedIds.length, 0);
  assert.deepEqual(f.state.notices, []);
});


for (const result of ['success', 'null', 'throw']) {
  test(`长按多选分组同步换版后迟到${result}不进入编辑、不提示，当前版本重试可用`, async t => {
    const f = fixture(t); f.add('deleted', 1); f.add('deleted', 2);
    await f.view.refreshVisibleAfterSyncPage(1);
    f.view.groupEnabled = true; f.view.isEditing = false; f.view.selectedIds = ['old-selection'];
    const before = f.view.selectedIds; const original = f.cache.getGroupIdentities;
    const response = deferred(); const entered = deferred();
    f.cache.getGroupIdentities = () => { entered.resolve(); return response.promise; };
    const target = { grouped: true, groupKey: 'g', groupTotal: 2, message: f.view.messages[0] };
    const old = f.view.handleContextAction('select-group', target); await entered.promise;
    f.view.syncRevision++;
    if (result === 'success') response.resolve(['["deleted",1]']);
    else if (result === 'null') response.resolve(null);
    else response.reject(new Error('old-version-group'));
    await old;
    assert.equal(f.view.isEditing, false);
    assert.equal(f.view.selectedIds, before);
    assert.deepEqual(f.state.notices, []);
    f.cache.getGroupIdentities = original;
    await f.view.handleContextAction('select-group', target);
    assert.equal(f.view.isEditing, true);
    assert.deepEqual(new Set(f.view.selectedIds), new Set(['["deleted",1]', '["deleted",2]']));
  });
}
