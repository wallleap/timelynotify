/* 提取真实通知页计数与生命周期方法；数据库用可控延迟替身，不加载 ArkUI。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/views/NotifyView.ets'), 'utf8');

/** 方法顶层结束符保持两格缩进；只转译实际方法，避免复制业务实现。 */
function method(name, optional = false) {
  const match = new RegExp(`^  (?:private )?(?:async )?${name}\\(`, 'm').exec(source);
  if (!match && optional) return '';
  assert.ok(match, `缺少真实方法 ${name}`);
  const end = source.indexOf('\n  }', match.index);
  assert.ok(end > match.index);
  return source.slice(match.index, end + 4);
}

/** 可控 resolve/reject 让新旧查询以任意顺序完成。 */
function fixture() {
  const pending = [];
  const identityPending = [];
  const barProps = [];
  const listState = { totals: new Map([['history', 2]]), messages: [], failed: false, hold: null, deferIdentities: false, allIds: [] };
  const names = ['refreshSelectedGroupCounts', 'onSelectedIdsChanged', 'onIsEditingChanged',
    'enterEditMode', 'exitEditMode', 'onPageVisibleChanged', 'preserveDetailForNavigationRebuild', 'aboutToDisappear', 'hasCurrentSelectedGroupCounts', 'refreshVisibleAfterSyncPage', 'presentListReadFailure', 'reconcileSelectedIdsAfterRefresh', 'editActionBar',
    'toggleAllSelection', 'canApplySelectionAction', 'areAllVisibleMessagesSelected'];
  const code = `class Harness { ${names.map(name => method(name)).join('\n')}
    ${method('invalidateSelectedGroupCounts', true)} }; exports.Harness = Harness;`;
  const module = { exports: {}, NotifyEditActionBar: props => barProps.push(props), MessageCacheStore: {
      getSelectedIdentities: (keys, ids) => listState.deferIdentities
        ? new Promise((resolve, reject) => identityPending.push({ keys, ids, resolve, reject })) : Promise.resolve(ids.slice()),
      getAllIdentities: async () => listState.allIds.slice(),
      getSelectedGroupCounts: (keys, ids) =>
    new Promise((resolve, reject) => { pending.push({ keys, ids, resolve, reject }); }),
      getAllGroupTotals: async () => { if (listState.hold) await listState.hold; return listState.failed ? null : listState.totals; },
      loadAllFlatLatest: async () => listState.messages,
      loadAllGroupedLatest: async () => { if (listState.hold) await listState.hold; return listState.failed ? null : listState; } },
    hilog: { warn() {} }, DOMAIN: 0, TAG: 'test', display: { off() {} },
    AppStorage: { setOrCreate() {} }, KEY_NOTIFY_SEARCH_BACK_ACTIVE: 'search', HoldingHandService: { stop() {} },
    clearTimeout() {}, showToast() {}, $r: name => name, compareNotifyOrder: () => 0 };
  vm.runInNewContext(ts.transpileModule(code, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, module);
  const view = new module.exports.Harness();
  Object.assign(view, { selectedIds: ['test-id-1'], selectedGroupCounts: new Map([['previous', 1]]),
    selectedGroupCountGeneration: 0, selectedIdentityRefreshGeneration: 0,
    selectionActionGeneration: 0, selectionAllGeneration: 0, selectionRequestSequence: 0,
    selectedGroupCountsKnown: false, selectedGroupCountIds: '', selectedGroupCountKeys: '',
    selectedGroupCountRevision: -1, syncRevision: 1, displayedSyncRevision: -1,
    viewAll: false, groupEnabled: false, pageRefreshInFlight: false, pageRefreshPending: false,
    flatLoadedLimit: 500, totalCachedCount: 0, messages: [], groupTotals: new Map(),
    listReadFailed: false, getUIContext: () => ({}), resourceText: value => value, holdingHandViewMounted: true, isEditing: true,
    indexPageVisible: true, homeTabIndex: 0, keys: ['test-source'], loadSeq: 0,
    getVisibleHistoryKeys() { return this.keys; }, updateHoldingHandSubscription() {}, onSyncRevisionChanged() {},
    cancelContextSelection() {}, cancelHoldingHandAnimation() {}, resetSearchBottomButton() {},
    cancelSwipeUndo() {},
    publishDetailSnapshot() {}, restoreDetailTimer: -1,
    stopSearchScrollSampling() {}, searchSeq: 0, searchBackTimer: -1, searchTimer: -1,
    groupSwitchTimer: -1, scrollToBottomTimer: -1 });
  return { view, pending, listState, identityPending, barProps, run: () => view.refreshSelectedGroupCounts() };
}

test('旧计数后返回时不能覆盖较新选择的结果', async () => {
  const f = fixture();
  const old = f.run();
  f.view.selectedIds = ['test-id-2'];
  const latest = f.run();
  f.pending[1].resolve(new Map([['new-group', 1]]));
  await latest;
  f.pending[0].resolve(new Map([['old-group', 1]]));
  await old;
  assert.deepEqual([...f.view.selectedGroupCounts], [['new-group', 1]]);
});

test('取消全部选择后迟到结果不能重新填充计数', async () => {
  const f = fixture();
  const old = f.run();
  f.view.selectedIds = [];
  await f.run();
  f.pending[0].resolve(new Map([['old-group', 1]]));
  await old;
  assert.equal(f.view.selectedGroupCounts.size, 0);
});

for (const change of ['selection', 'scope', 'editing', 'mounted', 'page', 'tab']) {
  test(`${change} 变化后，旧计数结果不得回写`, async () => {
    const f = fixture();
    const old = f.run();
    if (change === 'selection') f.view.selectedIds = ['test-id-2'];
    if (change === 'scope') f.view.keys = ['other-source'];
    if (change === 'editing') f.view.isEditing = false;
    if (change === 'mounted') f.view.holdingHandViewMounted = false;
    if (change === 'page') f.view.indexPageVisible = false;
    if (change === 'tab') f.view.homeTabIndex = 1;
    f.pending[0].resolve(new Map([['stale', 99]]));
    await old;
    assert.equal(f.view.selectedGroupCounts.has('stale'), false);
  });
}

test('没有可见来源时清空旧计数，不发查询', async () => {
  const f = fixture();
  f.view.keys = [];
  await f.run();
  assert.equal(f.view.selectedGroupCounts.size, 0);
  assert.equal(f.pending.length, 0);
});

test('退出再进入同一多选集合也不能接收旧会话计数', async () => {
  const f = fixture();
  const old = f.run();
  f.view.exitEditMode();
  f.view.enterEditMode();
  f.view.selectedIds = ['test-id-1'];
  f.pending[0].resolve(new Map([['stale-session', 1]]));
  await old;
  assert.equal(f.view.selectedGroupCounts.has('stale-session'), false);
});

test('页面隐藏再返回后重新查询，旧页结果不能越过新页结果', async () => {
  const f = fixture();
  const old = f.run();
  f.view.indexPageVisible = false;
  f.view.onPageVisibleChanged();
  f.view.indexPageVisible = true;
  f.view.onPageVisibleChanged();
  assert.equal(f.pending.length, 2);
  f.pending[1].resolve(new Map([['returned-page', 1]]));
  await Promise.resolve();
  f.pending[0].resolve(new Map([['hidden-page', 1]]));
  await old;
  assert.deepEqual([...f.view.selectedGroupCounts], [['returned-page', 1]]);
});

test('组件卸载再挂载后相同选择也不接收卸载前的结果', async () => {
  const f = fixture();
  const old = f.run();
  f.view.aboutToDisappear();
  f.view.holdingHandViewMounted = true;
  f.pending[0].resolve(new Map([['unmounted', 1]]));
  await old;
  assert.equal(f.view.selectedGroupCounts.has('unmounted'), false);
});

test('查询收到独立选择快照，原数组后续变化不污染查询输入', async () => {
  const f = fixture();
  const old = f.run();
  f.view.selectedIds.push('test-id-2');
  f.pending[0].resolve(new Map([['stale', 1]]));
  await old;
  assert.deepEqual(f.pending[0].ids, ['test-id-1']);
  assert.equal(f.view.selectedGroupCounts.has('stale'), false);
});

test('选择监听器发起的查询异常被处理，不覆盖后续成功计数', async () => {
  const f = fixture();
  const old = f.run();
  f.view.selectedIds = ['test-id-2'];
  f.view.onSelectedIdsChanged();
  f.pending[1].resolve(new Map([['latest', 1]]));
  await Promise.resolve();
  f.pending[0].reject(new Error('test-query-failed'));
  await old;
  assert.deepEqual([...f.view.selectedGroupCounts], [['latest', 1]]);
});

test('主页直接关闭编辑状态也立即清空计数并使旧查询失效', async () => {
  const f = fixture();
  const old = f.run();
  f.view.isEditing = false;
  f.view.onIsEditingChanged();
  assert.equal(f.view.selectedIds.length, 0);
  assert.equal(f.view.selectedGroupCounts.size, 0);
  f.view.isEditing = true;
  f.view.selectedIds = ['test-id-1'];
  f.pending[0].resolve(new Map([['old-edit', 1]]));
  await old;
  assert.equal(f.view.selectedGroupCounts.size, 0);
});

// 读取失败与真实零值分开：只有与当前来源、选择完全匹配的成功快照可保留。
for (const failure of ['null', 'throw']) {
  test(`首次计数 ${failure} 显示未知，重试成功恢复已知`, async () => {
    const f = fixture();
    const first = f.run();
    if (failure === 'null') f.pending[0].resolve(null);
    else f.pending[0].reject(new Error('test-failure'));
    await first;
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), false);
    assert.equal(f.view.selectedGroupCounts.size, 0);
    const retry = f.run();
    f.pending[1].resolve(new Map([['history', 501]]));
    await retry;
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
    assert.deepEqual([...f.view.selectedGroupCounts], [['history', 501]]);
  });

  test(`同一来源及选择刷新 ${failure} 保留成功计数`, async () => {
    const f = fixture();
    const first = f.run();
    f.pending[0].resolve(new Map([['history', 501]]));
    await first;
    const refresh = f.run();
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
    if (failure === 'null') f.pending[1].resolve(null);
    else f.pending[1].reject(new Error('test-failure'));
    await refresh;
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
    assert.deepEqual([...f.view.selectedGroupCounts], [['history', 501]]);
  });
}

for (const change of ['selection', 'scope']) {
  test(`${change} 改变在 Watch 前就作废显示，失败不沿用其它快照`, async () => {
    const f = fixture();
    const first = f.run();
    f.pending[0].resolve(new Map([['previous', 501]]));
    await first;
    if (change === 'selection') f.view.selectedIds = ['test-id-2'];
    else f.view.keys = ['other-source'];
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), false);
    const latest = f.run();
    f.pending[1].resolve(null);
    await latest;
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), false);
    assert.equal(f.view.selectedGroupCounts.size, 0);
  });
}

test('完整查询正常空结果为已知零值，取消全选立即已知为零', async () => {
  const f = fixture();
  const first = f.run();
  f.pending[0].resolve(new Map());
  await first;
  assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
  const refresh = f.run();
  f.pending[1].resolve(new Map([['history', 501]]));
  await refresh;
  f.view.selectedIds = [];
  // 不依赖 Watch 的调度即可明确空选择为零；渲染不能读到旧的 501。
  assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
  await f.run();
  assert.equal(f.view.selectedGroupCounts.size, 0);
  assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
});

for (const failure of ['null', 'throw']) {
  test(`旧请求迟到 ${failure} 不破坏新选择的已知计数`, async () => {
    const f = fixture();
    const old = f.run();
    f.view.selectedIds = ['test-id-2'];
    const latest = f.run();
    f.pending[1].resolve(new Map([['latest', 2]]));
    await latest;
    if (failure === 'null') f.pending[0].resolve(null);
    else f.pending[0].reject(new Error('test-stale'));
    await old;
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
    assert.deepEqual([...f.view.selectedGroupCounts], [['latest', 2]]);
  });
}

/** 执行两个实际 Builder 的计数与属性传递，Text 链仅记录资源，不模拟原生绘制。 */
function groupRenderFixture() {
  const root = path.join(__dirname, '../entry/src/main/ets/components/notify');
  const readMethod = (file, name) => {
    const text = fs.readFileSync(path.join(root, file), 'utf8');
    const start = new RegExp(`^  private ${name}\\(`, 'm').exec(text).index;
    return text.slice(start, text.indexOf('\n  }', start) + 4);
  };
  const labels = [];
  const props = [];
  let chain;
  chain = new Proxy({}, { get: () => () => chain });
  const context = { exports: {}, FontWeight: { Medium: 'medium' },
    $r: (name, ...args) => ({ name, args }),
    Text: value => { labels.push(value); return chain; },
    NotifyGroupCountBadge: value => labels.push({ total: value.count }),
    NotifyGroupCard: value => props.push(value), NotifyGroupExpandedHeader: value => props.push(value) };
  const code = `class Card { ${readMethod('NotifyGroupCard.ets', 'groupCount')} }
    class Header { ${readMethod('NotifyGroupExpandedHeader.ets', 'groupCount')} }
    class List { ${['contextGroupCard', 'expandedHeader', 'groupSelectedCount'].map(name =>
      readMethod('NotifyMessageList.ets', name)).join('\n')} }
    exports.Card = Card; exports.Header = Header; exports.List = List;`;
  vm.runInNewContext(ts.transpileModule(code, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  return { ...context.exports, labels, props };
}

for (const expanded of [false, true]) {
  test(`${expanded ? '展开' : '折叠'}分组区分未知、真实零值、完整历史计数及非编辑总数`, () => {
    const f = groupRenderFixture();
    const list = new f.List();
    const section = { groupKey: 'history', messages: [{ id: 1 }], total: 501 };
    Object.assign(list, { isEditing: true, selectedIds: ['selected-id'], selectedGroupCounts: new Map(),
      selectedGroupCountsKnown: false, groupCardHeights: new Map(), groupSelected: () => false });
    const render = () => {
      if (expanded) list.expandedHeader(section);
      else list.contextGroupCard({ section });
      const group = new (expanded ? f.Header : f.Card)();
      Object.assign(group, f.props.at(-1));
      group.groupCount();
      return f.labels.at(-1);
    };
    assert.equal(render().name, 'app.string.ntf_selected_progress_unknown');
    assert.deepEqual(Array.from(f.labels.at(-1).args), [501]);
    list.selectedGroupCountsKnown = true;
    assert.equal(render().name, 'app.string.ntf_selected_progress');
    assert.deepEqual(Array.from(f.labels.at(-1).args), [0, 501]);
    list.selectedGroupCounts = new Map([['history', 501]]);
    assert.deepEqual(Array.from(render().args), [501, 501]);
    list.selectedIds = [];
    assert.deepEqual(Array.from(render().args), [0, 501]);
    list.isEditing = false;
    assert.equal(render().total, 501);
  });
}

test('中英文未知计数文案均仅接受总数参数，资源名无重复', () => {
  for (const [locale, value] of [['base', '已选 — / %d'], ['en_US', 'Selected — / %d']]) {
    const strings = JSON.parse(fs.readFileSync(path.join(__dirname,
      `../entry/src/main/resources/${locale}/element/string.json`), 'utf8')).string;
    assert.equal(new Set(strings.map(item => item.name)).size, strings.length);
    assert.equal(strings.find(item => item.name === 'ntf_selected_progress_unknown').value, value);
  }
});


/** 让 fire-and-forget 的实际计数方法完成其 Promise 微任务，不等待设备计时器。 */
async function settleCount() {
  await Promise.resolve();
  await Promise.resolve();
}

for (const grouped of [false, true]) {
  test(`${grouped ? '分组' : '平铺'}同步刷新成功后，即使来源和选择不变也重查已选计数`, async () => {
    const f = fixture(); f.view.groupEnabled = grouped;
    const first = f.run();
    f.pending[0].resolve(new Map([['history', 2]])); await first;
    f.view.syncRevision++;
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), false);
    f.listState.totals = new Map([['history', 1]]);
    await f.view.refreshVisibleAfterSyncPage(0);
    assert.equal(f.pending.length, 2);
    assert.equal(f.view.totalCachedCount, 1);
    f.pending[1].resolve(new Map([['history', 1]])); await settleCount();
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
    assert.deepEqual([...f.view.selectedGroupCounts], [['history', 1]]);
    assert.deepEqual(f.view.selectedIds, ['test-id-1']);
  });
}

test('计数读取期间同步版本变化，旧结果不能成为新版本有效值', async () => {
  const f = fixture();
  const old = f.run();
  f.view.syncRevision++;
  f.pending[0].resolve(new Map([['history', 2]])); await old;
  assert.equal(f.view.hasCurrentSelectedGroupCounts(), false);
  await f.view.refreshVisibleAfterSyncPage(0);
  f.pending[1].resolve(new Map([['history', 1]])); await settleCount();
  assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
  assert.deepEqual([...f.view.selectedGroupCounts], [['history', 1]]);
});

for (const failure of ['null', 'throw']) {
  test(`新版本计数 ${failure} 不沿用旧版本，下一次成功刷新可恢复`, async () => {
    const f = fixture();
    const first = f.run(); f.pending[0].resolve(new Map([['history', 2]])); await first;
    f.view.syncRevision++;
    await f.view.refreshVisibleAfterSyncPage(0);
    assert.equal(f.pending.length, 2);
    if (failure === 'null') f.pending[1].resolve(null);
    else f.pending[1].reject(new Error('test-version-query'));
    await settleCount();
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), false);
    assert.equal(f.view.selectedGroupCounts.size, 0);
    await f.view.refreshVisibleAfterSyncPage(0);
    f.pending[2].resolve(new Map()); await settleCount();
    assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
    assert.equal(f.view.selectedGroupCounts.size, 0);
  });
}

test('列表读取失败不发计数补查、不把旧版本计数重新标为已知，重试成功再查询', async () => {
  const f = fixture();
  const first = f.run(); f.pending[0].resolve(new Map([['history', 2]])); await first;
  f.view.syncRevision++; f.listState.failed = true;
  await f.view.refreshVisibleAfterSyncPage(0);
  assert.equal(f.pending.length, 1);
  assert.equal(f.view.hasCurrentSelectedGroupCounts(), false);
  f.listState.failed = false;
  await f.view.refreshVisibleAfterSyncPage(0);
  assert.equal(f.pending.length, 2);
  f.pending[1].resolve(new Map([['history', 1]])); await settleCount();
  assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
});

test('旧列表快照在新同步版本发布后完成时，不为新版本发起计数查询', async () => {
  const f = fixture(); let release;
  // grouped 路径在读取前已固定 revision，查询等待期间发布新版本。
  f.view.groupEnabled = true;
  f.listState.hold = new Promise(resolve => { release = resolve; });
  const old = f.view.refreshVisibleAfterSyncPage(0);
  f.view.syncRevision++;
  release(); await old;
  assert.equal(f.pending.length, 0);
  f.listState.hold = null;
  await f.view.refreshVisibleAfterSyncPage(0);
  assert.equal(f.pending.length, 1);
  f.pending[0].resolve(new Map()); await settleCount();
  assert.equal(f.view.hasCurrentSelectedGroupCounts(), true);
});

for (const inactive of ['editing', 'page', 'tab', 'mounted', 'selection']) {
  test(`列表刷新成功但 ${inactive} 不活跃时不执行已选计数 SQL`, async () => {
    const f = fixture();
    if (inactive === 'editing') f.view.isEditing = false;
    if (inactive === 'page') f.view.indexPageVisible = false;
    if (inactive === 'tab') f.view.homeTabIndex = 1;
    if (inactive === 'mounted') f.view.holdingHandViewMounted = false;
    if (inactive === 'selection') f.view.selectedIds = [];
    await f.view.refreshVisibleAfterSyncPage(0);
    assert.equal(f.pending.length, 0);
  });
}


for (const grouped of [false, true]) {
  test(`${grouped ? '分组' : '平铺'}列表成功刷新后移除失效选择，实际底栏与全选恢复一致`, async () => {
    const f = fixture(); f.view.groupEnabled = grouped; f.listState.deferIdentities = true;
    f.view.selectedIds = ['kept', 'deleted', 'expired'];
    f.listState.totals = new Map([['history', 3]]);
    await f.view.refreshVisibleAfterSyncPage(0);
    assert.equal(f.identityPending.length, 1);
    f.identityPending[0].resolve(['kept']); await settleCount();
    assert.deepEqual(Array.from(f.view.selectedIds), ['kept']);
    assert.equal(f.view.isEditing, true);
    assert.equal(f.view.selectionActionGeneration, 1);
    assert.equal(f.view.selectionRequestSequence, 1);
    f.view.editActionBar();
    assert.equal(f.barProps.at(-1).selectedCount, 1);
    assert.equal(f.barProps.at(-1).allSelected, false);
    // 修正后原来的 3 个残留 ID 不再把“全选”误导为取消。
    f.listState.allIds = ['kept', 'new-2', 'new-3'];
    await f.view.toggleAllSelection();
    assert.deepEqual(Array.from(f.view.selectedIds), ['kept', 'new-2', 'new-3']);
    f.pending[0].resolve(new Map()); await settleCount();
  });
}

for (const failure of ['null', 'throw']) {
  test(`有效身份核验 ${failure} 保留全部原选择且支持重试`, async () => {
    const f = fixture(); f.listState.deferIdentities = true;
    f.view.selectedIds = ['kept', 'gone'];
    const first = f.view.reconcileSelectedIdsAfterRefresh();
    if (failure === 'null') f.identityPending[0].resolve(null);
    else f.identityPending[0].reject(new Error('test-read-failed'));
    await first;
    assert.deepEqual(f.view.selectedIds, ['kept', 'gone']);
    assert.equal(f.view.selectionRequestSequence, 0);
    const retry = f.view.reconcileSelectedIdsAfterRefresh();
    f.identityPending[1].resolve(['kept']); await retry;
    assert.deepEqual(Array.from(f.view.selectedIds), ['kept']);
  });
}

for (const change of ['ids', 'intent', 'scope', 'revision', 'load', 'session', 'page', 'tab', 'mounted']) {
  test(`核验等待期间 ${change} 改变时，旧结果不得清理选择`, async () => {
    const f = fixture(); f.listState.deferIdentities = true;
    const old = f.view.reconcileSelectedIdsAfterRefresh();
    if (change === 'ids') f.view.selectedIds = ['new-choice'];
    if (change === 'intent') f.view.selectionRequestSequence++;
    if (change === 'scope') f.view.keys = ['other-source'];
    if (change === 'revision') f.view.syncRevision++;
    if (change === 'load') f.view.loadSeq++;
    if (change === 'session') { f.view.exitEditMode(); f.view.enterEditMode(); f.view.selectedIds = ['test-id-1']; }
    if (change === 'page') { f.view.indexPageVisible = false; f.view.onPageVisibleChanged(); f.view.indexPageVisible = true; }
    if (change === 'tab') f.view.homeTabIndex = 1;
    if (change === 'mounted') f.view.aboutToDisappear();
    const before = f.view.selectedIds.slice();
    f.identityPending[0].resolve([]); await old;
    assert.deepEqual(Array.from(f.view.selectedIds), before);
    assert.deepEqual(f.identityPending[0].ids, ['test-id-1']);
  });
}

test('相同快照的核验也只交付最新请求，正常空结果保留多选模式', async () => {
  const f = fixture(); f.listState.deferIdentities = true;
  const old = f.view.reconcileSelectedIdsAfterRefresh();
  const latest = f.view.reconcileSelectedIdsAfterRefresh();
  f.identityPending[1].resolve(['test-id-1']); await latest;
  f.identityPending[0].resolve([]); await old;
  assert.deepEqual(Array.from(f.view.selectedIds), ['test-id-1']);
  const clear = f.view.reconcileSelectedIdsAfterRefresh();
  f.identityPending[2].resolve([]); await clear;
  assert.equal(f.view.selectedIds.length, 0);
  assert.equal(f.view.isEditing, true);
});

test('列表读取失败不触发有效身份核验', async () => {
  const f = fixture(); f.listState.deferIdentities = true; f.listState.failed = true;
  await f.view.refreshVisibleAfterSyncPage(0);
  assert.equal(f.identityPending.length, 0);
  assert.deepEqual(f.view.selectedIds, ['test-id-1']);
});

/** 执行实际操作栏 Row 内的 Text 语句；仅去除 ArkUI Row 容器语法，保留资源和条件。 */
function actionBarLabels(props) {
  const text = fs.readFileSync(path.join(__dirname,
    '../entry/src/main/ets/components/notify/NotifyEditActionBar.ets'), 'utf8');
  const start = text.indexOf('    Row() {');
  const end = text.indexOf('\n    }\n    .width', start);
  assert.ok(start >= 0 && end > start);
  const body = text.slice(start + '    Row() {'.length, end);
  const labels = []; let chain;
  chain = new Proxy({}, { get: () => () => chain });
  const context = { exports: {}, Blank() {}, $r: (name, ...args) => ({ name, args }),
    Text: value => { labels.push(value); return chain; } };
  vm.runInNewContext(ts.transpileModule(`function render() { ${body} } exports.render=render;`, {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText, context);
  context.exports.render.call(props);
  return labels;
}

for (const effectiveCount of [1, 2]) {
  test(`操作栏依据有效计数${effectiveCount}显示切换文案，不由原始数量决定`, async () => {
    const f = fixture(); f.view.selectedIds = effectiveCount === 1 ? ['a', 'expired-c'] : ['a', 'b', 'expired-c'];
    f.view.totalCachedCount = 2; f.view.displayedSyncRevision = f.view.syncRevision;
    const query = f.run(); f.pending[0].resolve(new Map([['history', effectiveCount]])); await query;
    f.view.editActionBar(); const props = f.barProps.at(-1);
    assert.equal(props.allSelected, effectiveCount === 2);
    const labels = actionBarLabels(props);
    assert.equal(labels[1].name, effectiveCount === 2 ? 'app.string.ntf_deselect_all' : 'app.string.ntf_select_all');
    assert.equal(labels[2].args[0], f.view.selectedIds.length);
    assert.equal(labels[3].args[0], f.view.selectedIds.length);
  });
}

for (const change of ['unknown', 'version', 'list-version', 'selection', 'scope', 'empty', 'zero-total',
  'list-failed', 'scope-failed']) {
  test(`操作栏计数 ${change} 时只显示全选，不把未知或旧计数当作全选状态`, async () => {
    const f = fixture(); f.view.selectedIds = ['a', 'b'];
    f.view.totalCachedCount = 2; f.view.displayedSyncRevision = f.view.syncRevision;
    const query = f.run(); f.pending[0].resolve(new Map([['history', 2]])); await query;
    assert.equal(f.view.areAllVisibleMessagesSelected(), true);
    if (change === 'unknown') f.view.selectedGroupCountsKnown = false;
    if (change === 'version') f.view.syncRevision++;
    if (change === 'list-version') f.view.displayedSyncRevision--;
    if (change === 'selection') f.view.selectedIds = ['a', 'c'];
    if (change === 'scope') f.view.keys = ['other-source'];
    if (change === 'empty') f.view.selectedIds = [];
    if (change === 'zero-total') f.view.totalCachedCount = 0;
    if (change === 'list-failed') f.view.listReadFailed = true;
    if (change === 'scope-failed') { f.view.viewAll = true; f.view.historyScopeReady = true; f.view.historyScopeReadFailed = true; }
    f.view.editActionBar();
    assert.equal(f.barProps.at(-1).allSelected, false);
    assert.equal(actionBarLabels(f.barProps.at(-1))[1].name, 'app.string.ntf_select_all');
  });
}
