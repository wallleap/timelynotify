/* 执行通知页真实全选／组选方法；身份及历史来源虚构，查询可控延迟且不访问数据库。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/views/NotifyView.ets'), 'utf8');

/** 只提取真实方法，UI、状态初始化及外部能力使用隔离测试壳。 */
function method(name, optional = false) {
  const match = new RegExp(`^  (?:private )?(?:async )?${name}\\(`, 'm').exec(source);
  if (!match && optional) return '';
  assert.ok(match, `缺少方法 ${name}`);
  return source.slice(match.index, source.indexOf('\n  }', match.index) + 4);
}

function fixture() {
  const pending = [];
  const notices = [];
  const names = ['toggleAllSelection', 'toggleGroupSelection', 'setGroupSelection', 'toggleSelect', 'setSelected',
    'enterEditMode', 'exitEditMode', 'onIsEditingChanged', 'onPageVisibleChanged', 'aboutToDisappear'];
  const context = { exports: {}, $r: id => ({ id }), showToast: (_ctx, res) => notices.push(res.id), MessageCacheStore: {
    getAllIdentities: keys => new Promise((resolve, reject) => pending.push({ keys: [...keys], resolve, reject })),
    getGroupIdentities: (keys, group) => new Promise((resolve, reject) => pending.push({ keys: [...keys], group, resolve, reject }))
  }, areGroupMessagesSelected: (ids, messages) => messages.every(m => ids.includes(m.identity)),
  toggleSelectedMessage: (ids, id) => ids.includes(id) ? ids.filter(value => value !== id) : [...ids, id],
  setSelectedMessage: (ids, id, selected) => ids.includes(id) === selected ? ids :
    selected ? [...ids, id] : ids.filter(value => value !== id),
  hilog: { warn() {} }, DOMAIN: 0, TAG: 'test', display: { off() {} },
  AppStorage: { setOrCreate() {} }, KEY_NOTIFY_SEARCH_BACK_ACTIVE: 'search', HoldingHandService: { stop() {} },
  clearTimeout() {} };
  const code = `class Harness { ${names.map(name => method(name)).join('\n')}
    ${method('canApplySelectionAction', true)} }; exports.Harness = Harness;`;
  vm.runInNewContext(ts.transpileModule(code, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const view = new context.exports.Harness();
  Object.assign(view, { selectedIds: [], syncRevision: 1, totalCachedCount: 10, keys: ['test-source'], isEditing: true,
    viewAll: true, historyScopeReady: true, historyScopeReadFailed: false, getUIContext: () => ({}),
    holdingHandViewMounted: true, indexPageVisible: true, homeTabIndex: 0,
    selectionActionGeneration: 0, selectionAllGeneration: 0, selectionRequestSequence: 0,
    selectionGroupRequests: new Map(), getVisibleHistoryKeys() { return this.keys; },
    invalidateSelectedGroupCounts() {}, updateHoldingHandSubscription() {}, refreshSelectedGroupCounts() {},
    onSyncRevisionChanged() {}, cancelContextSelection() {}, cancelHoldingHandAnimation() {},
    cancelSwipeUndo() {}, preserveDetailForNavigationRebuild() {},
    resetSearchBottomButton() {}, stopSearchScrollSampling() {},
    searchSeq: 0, loadSeq: 0, searchBackTimer: -1, searchTimer: -1, groupSwitchTimer: -1, scrollToBottomTimer: -1 });
  return { view, pending, notices, group: key => [{ group: key, identity: `${key}-loaded` }] };
}

for (const mode of ['all', 'group']) {
  for (const change of ['exit-reenter', 'scope', 'hidden-return', 'unmount-remount', 'single']) {
    test(`${mode} 查询期间 ${change} 后，旧身份不得回写`, async () => {
      const f = fixture();
      const pending = mode === 'all' ? f.view.toggleAllSelection() : f.view.setGroupSelection(f.group('g'), true);
      if (change === 'exit-reenter') { f.view.exitEditMode(); f.view.enterEditMode(); }
      if (change === 'scope') f.view.keys = ['other-source'];
      if (change === 'hidden-return') {
        f.view.indexPageVisible = false; f.view.onPageVisibleChanged();
        f.view.indexPageVisible = true; f.view.onPageVisibleChanged();
      }
      if (change === 'unmount-remount') { f.view.aboutToDisappear(); f.view.holdingHandViewMounted = true; }
      if (change === 'single') f.view.toggleSelect('single-id');
      f.pending[0].resolve(['stale-id']);
      await pending;
      assert.equal(f.view.selectedIds.includes('stale-id'), false);
    });
  }
}

test('同组先勾选后取消，倒序返回仍以最后一次操作为准', async () => {
  const f = fixture();
  const first = f.view.setGroupSelection(f.group('g'), true);
  const second = f.view.setGroupSelection(f.group('g'), false);
  f.pending[1].resolve(['g-loaded', 'g-history']); await second;
  f.pending[0].resolve(['g-loaded', 'g-history']); await first;
  assert.equal(f.view.selectedIds.length, 0);
});

test('不同组的并发选择合并，覆盖未加载历史且不丢另一组选择', async () => {
  const f = fixture();
  const first = f.view.setGroupSelection(f.group('a'), true);
  const second = f.view.setGroupSelection(f.group('b'), true);
  f.pending[1].resolve(['b-loaded', 'b-history']); await second;
  f.pending[0].resolve(['a-loaded', 'a-history']); await first;
  assert.deepEqual(Array.from(f.view.selectedIds).sort(), ['a-history', 'a-loaded', 'b-history', 'b-loaded']);
});

test('全选作为较新操作时使之前的整组取消失效', async () => {
  const f = fixture(); f.view.selectedIds = ['g-loaded'];
  const group = f.view.setGroupSelection(f.group('g'), false);
  const all = f.view.toggleAllSelection();
  f.pending[1].resolve(['g-loaded', 'g-history', 'other']); await all;
  f.pending[0].resolve(['g-loaded', 'g-history']); await group;
  assert.deepEqual(Array.from(f.view.selectedIds), ['g-loaded', 'g-history', 'other']);
});

test('全选查询期间较新的组选已提交时，旧全选不能覆盖它', async () => {
  const f = fixture();
  const all = f.view.toggleAllSelection();
  const group = f.view.setGroupSelection(f.group('g'), true);
  f.pending[1].resolve(['g-loaded']); await group;
  f.pending[0].resolve(['g-loaded', 'other']); await all;
  assert.deepEqual(Array.from(f.view.selectedIds), ['g-loaded']);
});

test('组选切换的目标在查询前确定，不因迟到时的选择变化反转', async () => {
  const f = fixture();
  const group = f.view.toggleGroupSelection(f.group('g'));
  f.view.selectedIds = ['g-loaded'];
  f.pending[0].resolve(['g-loaded', 'g-history']); await group;
  assert.deepEqual(Array.from(f.view.selectedIds), ['g-loaded', 'g-history']);
});

test('单条状态回显不变时不作废正常的组查询', async () => {
  const f = fixture(); f.view.selectedIds = ['single-id'];
  const group = f.view.setGroupSelection(f.group('g'), true);
  f.view.setSelected('single-id', true);
  f.pending[0].resolve(['g-loaded']); await group;
  assert.deepEqual(Array.from(f.view.selectedIds), ['single-id', 'g-loaded']);
});

test('查询异常收口后可再次组选，不遗留飞行中的请求身份', async () => {
  const f = fixture();
  const first = f.view.setGroupSelection(f.group('g'), true);
  f.pending[0].reject(new Error('test-query')); await first;
  assert.equal(f.view.selectionGroupRequests.size, 0);
  const retry = f.view.setGroupSelection(f.group('g'), true);
  f.pending[1].resolve(['g-loaded']); await retry;
  assert.deepEqual(Array.from(f.view.selectedIds), ['g-loaded']);
  assert.equal(f.view.selectionGroupRequests.size, 0);
});

test('后来的整组取消即使没有改变数组，也取消仍未交付的旧全选', async () => {
  const f = fixture();
  const all = f.view.toggleAllSelection();
  const group = f.view.setGroupSelection(f.group('g'), false);
  f.pending[1].resolve(['g-loaded']); await group;
  f.pending[0].resolve(['g-loaded', 'other']); await all;
  assert.equal(f.view.selectedIds.length, 0);
});

test('连续两次全选查询逆序返回时，只接受较新的结果', async () => {
  const f = fixture();
  const first = f.view.toggleAllSelection();
  const second = f.view.toggleAllSelection();
  f.pending[1].resolve(['latest']); await second;
  f.pending[0].resolve(['old']); await first;
  assert.deepEqual(Array.from(f.view.selectedIds), ['latest']);
});

test('较新组请求结束时旧请求仍未结束，不允许旧请求覆盖或清除它', async () => {
  const f = fixture();
  const first = f.view.setGroupSelection(f.group('g'), true);
  const second = f.view.setGroupSelection(f.group('g'), false);
  f.pending[0].resolve(['g-loaded']); await first;
  assert.equal(f.view.selectionGroupRequests.size, 1);
  f.pending[1].resolve(['g-loaded']); await second;
  assert.equal(f.view.selectedIds.length, 0);
  assert.equal(f.view.selectionGroupRequests.size, 0);
});

for (const mode of ['all', 'select-group', 'deselect-group']) {
  for (const failure of ['null', 'throw']) {
    test(`${mode} ${failure} 保留原选择并提示，可重新发起完整查询`, async () => {
      const f = fixture(); f.view.selectedIds = ['existing-id', 'g-loaded'];
      const before = f.view.selectedIds;
      const run = () => mode === 'all' ? f.view.toggleAllSelection() :
        f.view.setGroupSelection(f.group('g'), mode === 'select-group');
      const first = run();
      if (failure === 'null') f.pending[0].resolve(null); else f.pending[0].reject(new Error('fixture-query'));
      await first;
      assert.equal(f.view.selectedIds, before);
      assert.deepEqual(f.notices, ['app.string.notify_load_failed_retry']);
      assert.equal(f.view.selectionGroupRequests.size, 0);
      const retry = run(); f.pending[1].resolve(['g-loaded', 'g-history']); await retry;
      const expected = mode === 'all' ? ['g-loaded', 'g-history'] :
        mode === 'select-group' ? ['existing-id', 'g-loaded', 'g-history'] : ['existing-id'];
      assert.deepEqual(Array.from(f.view.selectedIds), expected);
    });
  }
}

for (const mode of ['all', 'group']) {
  for (const failure of ['null', 'throw']) {
    for (const change of ['scope', 'exit-reenter', 'single', 'hidden-return']) {
      test(`${mode} ${change} 后迟到 ${failure} 不提示、不改新选择`, async () => {
        const f = fixture();
        const pending = mode === 'all' ? f.view.toggleAllSelection() : f.view.setGroupSelection(f.group('g'), true);
        if (change === 'scope') f.view.keys = ['other-source'];
        if (change === 'exit-reenter') { f.view.exitEditMode(); f.view.enterEditMode(); }
        if (change === 'single') f.view.toggleSelect('new-selection');
        if (change === 'hidden-return') {
          f.view.indexPageVisible = false; f.view.onPageVisibleChanged();
          f.view.indexPageVisible = true; f.view.onPageVisibleChanged();
        }
        const before = f.view.selectedIds;
        if (failure === 'null') f.pending[0].resolve(null); else f.pending[0].reject(new Error('late-fixture'));
        await pending;
        assert.equal(f.view.selectedIds, before); assert.deepEqual(f.notices, []);
      });
    }
  }
}

for (const staleTotal of [1, 2]) {
  test(`原始选择数量达到旧总数${staleTotal}但缺少有效身份时，应补全而非取消`, async () => {
    const f = fixture(); f.view.totalCachedCount = staleTotal; f.view.selectedIds = ['a', 'expired-c'];
    const pending = f.view.toggleAllSelection();
    assert.equal(f.pending.length, 1, '必须读取实际身份，不能按数量直接取消');
    f.pending[0].resolve(['a', 'b']); await pending;
    assert.deepEqual(Array.from(f.view.selectedIds), ['a', 'b']);
  });
}

test('有效身份全部已选才取消，忽略顺序、残留身份及过时总数', async () => {
  const f = fixture(); f.view.totalCachedCount = 100;
  f.view.selectedIds = ['b', 'a', 'deleted'];
  const pending = f.view.toggleAllSelection();
  f.pending[0].resolve(['a', 'b']); await pending;
  assert.equal(f.view.selectedIds.length, 0);
});

for (const failure of ['null', 'throw']) {
  test(`原先看似全部已选时${failure}仍保留选择并提示，重试成功才取消`, async () => {
    const f = fixture(); f.view.totalCachedCount = 2; f.view.selectedIds = ['a', 'b'];
    const before = f.view.selectedIds;
    const first = f.view.toggleAllSelection();
    assert.equal(f.pending.length, 1);
    if (failure === 'null') f.pending[0].resolve(null);
    else f.pending[0].reject(new Error('test-read-failed'));
    await first;
    assert.equal(f.view.selectedIds, before);
    assert.deepEqual(f.notices, ['app.string.notify_load_failed_retry']);
    const retry = f.view.toggleAllSelection();
    f.pending[1].resolve(['a', 'b']); await retry;
    assert.equal(f.view.selectedIds.length, 0);
  });
}

test('当前库为空时清理残留选择，不退出多选', async () => {
  const f = fixture(); f.view.selectedIds = ['deleted']; f.view.totalCachedCount = 0;
  const pending = f.view.toggleAllSelection(); f.pending[0].resolve([]); await pending;
  assert.equal(f.view.selectedIds.length, 0);
  assert.equal(f.view.isEditing, true);
});


for (const mode of ['all', 'select-group', 'deselect-group']) {
  for (const result of ['success', 'null', 'throw']) {
    test(`${mode} 同步版本变化后迟到${result}保留选择且不提示，当前版本重试可生效`, async () => {
      const f = fixture(); f.view.selectedIds = ['existing', 'g-loaded'];
      const before = f.view.selectedIds;
      const run = () => mode === 'all' ? f.view.toggleAllSelection() :
        f.view.setGroupSelection(f.group('g'), mode === 'select-group');
      const old = run(); f.view.syncRevision++;
      if (result === 'success') f.pending[0].resolve(['g-loaded', 'old-history']);
      else if (result === 'null') f.pending[0].resolve(null);
      else f.pending[0].reject(new Error('old-version-query'));
      await old;
      assert.equal(f.view.selectedIds, before);
      assert.deepEqual(f.notices, []);
      assert.equal(f.view.selectionGroupRequests.size, 0);
      const retry = run(); f.pending[1].resolve(['g-loaded', 'new-history']); await retry;
      const expected = mode === 'all' ? ['g-loaded', 'new-history'] :
        mode === 'select-group' ? ['existing', 'g-loaded', 'new-history'] : ['existing'];
      assert.deepEqual(Array.from(f.view.selectedIds), expected);
    });
  }
}

test('旧版本同组请求收尾不能清理新版本请求标记', async () => {
  const f = fixture();
  const old = f.view.setGroupSelection(f.group('g'), true);
  f.view.syncRevision++;
  const latest = f.view.setGroupSelection(f.group('g'), false);
  const request = f.view.selectionGroupRequests.get('g');
  f.pending[0].resolve(['g-loaded']); await old;
  assert.equal(f.view.selectionGroupRequests.get('g'), request);
  assert.equal(f.view.selectedIds.length, 0);
  f.pending[1].resolve(['g-loaded']); await latest;
  assert.equal(f.view.selectionGroupRequests.size, 0);
});
