/* 真实全量导出与设置页结果处理；文件和系统能力均为替身，不读写用户文件。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const root = path.join(__dirname, '../entry/src/main/ets');
const serviceSource = fs.readFileSync(path.join(root, 'services/NotifyExportService.ets'), 'utf8');
const viewSource = fs.readFileSync(path.join(root, 'components/minesections/NotifySettingsSection.ets'), 'utf8');

function evaluate(source, globals) {
  const context = { exports: {}, ...globals };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  return context.exports;
}

/** 全量读取覆盖任意来源；以中文和 emoji 验证字节长度而非 JS 字符数。 */
function fixture() {
  const message = id => ({ id, appid: 0, title: '测试通知🔔', body: '正文', markdown: '**md**',
    priority: 0, date: '', createdAt: '2026-01-01', deviceKey: 'unknown-test-source',
    icon: '', image: '', group: '', inboxContent: [], ciphertext: '', iv: '', archive: true,
    expiresAt: 0, subtitle: '', url: '', copy: '', autoCopy: false });
  const state = { messages: [message(1), message(2)], readError: false, saveError: false, openError: false,
    writeError: false, closeError: false, shortWrite: false, zeroWrite: false, uris: ['test://all.txt'],
    reads: 0, saves: 0, opens: 0, writes: 0, closes: 0, mode: 0, text: '', toasts: [], saveHold: null, onSaveStarted: null };
  const { NotifyExportService } = evaluate(serviceSource, { $r: id => ({ id }), require: name => {
    const mocks = {
      '@kit.ArkTS': { util: { TextEncoder: { create: () => ({ encodeInto: text => new TextEncoder().encode(text) }) } } },
      '@kit.CoreFileKit': { fileIo: { OpenMode: { READ_WRITE: 2, TRUNC: 512 },
        openSync: (_uri, mode) => { state.opens++; state.mode = mode; if (state.openError) throw new Error('test-open'); return { fd: 10 }; },
        writeSync: (_fd, text) => { state.writes++; if (state.writeError) throw new Error('test-write'); state.text = text;
          return state.zeroWrite ? 0 : Buffer.byteLength(text, 'utf8') - (state.shortWrite ? 1 : 0); },
        closeSync: () => { state.closes++; if (state.closeError) throw new Error('test-close'); }
      }, picker: { DocumentSaveOptions: class {}, DocumentViewPicker: class {
        async save() {
          state.saves++; state.onSaveStarted?.();
          if (state.saveHold) await state.saveHold;
          if (state.saveError) throw new Error('test-save'); return state.uris;
        }
      } } }, '@kit.PerformanceAnalysisKit': { hilog: { warn() {}, info() {} } },
      '../model/NotifyMessage': {}, '../utils/NotifyIdentity': { compareNotifyOrder: (a, b) => b.id - a.id,
        originalDeviceKey: key => key }, './ServerManager': {},
      './MessageCacheStore': { MessageCacheStore: { loadEveryStoredForExport: async () => {
        state.reads++; if (state.readError) throw new Error('test-read'); return state.messages;
      } } }, '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({
        resourceManager: { getStringSync: id => id }
      }) }) } }, '../common/Constant': { DOMAIN: 0 }
    };
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  } });
  // 提取真实设置页成功、失败、取消分支与 finally，不复制结果判断。
  const readMethod = name => {
    const match = new RegExp(`^  (?:private )?(?:async )?${name}\\(`, 'm').exec(viewSource);
    return match ? viewSource.slice(match.index, viewSource.indexOf('\n  }', match.index) + 4) : '';
  };
  const method = ['exportMessages', 'aboutToAppear', 'aboutToDisappear', 'onExportVisibilityChanged',
    'canPresentExportResult'].map(readMethod).join('\n');
  const { View } = evaluate(`class View { ${method} }; exports.View=View;`, {
    NotifyExportService, ThemeService: { getAbilityContext: () => ({}) }, $r: (id, count) => ({ id, count }),
    showToast: (_ctx, value) => state.toasts.push(value)
  });
  const makeView = () => {
    const view = new View();
    Object.assign(view, { exporting: false, homeTabIndex: 2, indexPageVisible: true,
      exportViewMounted: false, exportPresentationGeneration: 0,
      getUIContext: () => ({}), refreshNotifyEnabled: async () => {} });
    view.aboutToAppear(); return view;
  };
  const view = makeView();
  return { state, view, makeView, run: () => NotifyExportService.exportAll({}) };
}

for (const failure of ['open', 'write', 'close', 'shortWrite', 'zeroWrite']) {
  test(`全量导出 ${failure} 失败不报成功，并正确释放文件及页面忙状态`, async () => {
    const f = fixture();
    if (failure === 'shortWrite' || failure === 'zeroWrite') f.state[failure] = true;
    else f.state[`${failure}Error`] = true;
    const result = await f.run();
    assert.equal(result.ok, false); assert.equal(result.count, 0); assert.equal(result.cancelled, false);
    assert.equal(result.errorMsg, 'app.string.nexport_failed');
    assert.equal(f.state.closes, failure === 'open' ? 0 : 1);
    await f.view.exportMessages();
    assert.deepEqual(f.state.toasts, ['app.string.nexport_failed']);
    assert.equal(f.view.exporting, false);
  });
}

test('完整 UTF-8 内容写入且关闭后成功，保留全量范围、排序和 Markdown 格式', async () => {
  const f = fixture();
  const result = await f.run();
  assert.equal(result.ok, true); assert.equal(result.count, 2); assert.equal(result.cancelled, false);
  assert.equal(f.state.mode, 2 | 512); assert.equal(f.state.closes, 1);
  const rows = JSON.parse(f.state.text);
  assert.deepEqual(rows.map(row => row.id), [2, 1]);
  assert.equal(rows[0].title, '测试通知🔔'); assert.equal(rows[0].extras.markdown, '**md**');
  assert.equal(rows[0].extras.device_key, 'unknown-test-source');
  await f.view.exportMessages();
  assert.equal(f.state.toasts[0].id, 'app.string.mine_notifyset_exported');
  assert.equal(f.state.toasts[0].count, 2); assert.equal(f.view.exporting, false);
});

test('取消保存保持静默，不打开文件，并释放忙状态', async () => {
  const f = fixture(); f.state.uris = [];
  const result = await f.run();
  assert.equal(result.cancelled, true); assert.equal(result.ok, false); assert.equal(result.count, 0);
  await f.view.exportMessages();
  assert.equal(f.state.toasts.length, 0); assert.equal(f.state.opens, 0); assert.equal(f.view.exporting, false);
});

for (const failure of ['null', 'throw', 'empty', 'picker']) {
  test(`全量导出 ${failure} 保留既有失败提示及无文件写入行为`, async () => {
    const f = fixture();
    if (failure === 'null') f.state.messages = null;
    if (failure === 'throw') f.state.readError = true;
    if (failure === 'empty') f.state.messages = [];
    if (failure === 'picker') f.state.saveError = true;
    const result = await f.run();
    assert.equal(result.ok, false); assert.equal(result.cancelled, false);
    assert.equal(result.errorMsg, failure === 'null' ? 'app.string.nexport_read_failed' :
      failure === 'empty' ? 'app.string.nexport_none' : 'app.string.nexport_failed');
    assert.equal(f.state.opens, 0); assert.equal(f.state.writes, 0);
  });
}

test('短写失败后允许重新导出，成功提示只在重试完整写入后出现', async () => {
  const f = fixture(); f.state.shortWrite = true;
  await f.view.exportMessages(); f.state.shortWrite = false;
  await f.view.exportMessages();
  assert.equal(f.state.toasts[0], 'app.string.nexport_failed');
  assert.equal(f.state.toasts[1].id, 'app.string.mine_notifyset_exported');
  assert.equal(f.view.exporting, false);
});


/** 延迟真实全量导出服务的选择器替身，保留后续真实序列化和文件完成判断。 */
function holdSave(f) {
  let release, entered;
  f.state.saveHold = new Promise(resolve => { release = resolve; });
  const started = new Promise(resolve => { entered = resolve; });
  f.state.onSaveStarted = entered;
  return { release, started };
}

for (const outcome of ['success', 'failure']) {
  for (const change of ['hidden', 'hidden-return', 'tab', 'tab-return', 'unmount', 'remount']) {
    test(`全部导出等待中${change}，迟到${outcome}不提示且原操作结束后才解忙`, async () => {
      const f = fixture(); const hold = holdSave(f);
      const exporting = f.view.exportMessages(); await hold.started;
      if (change === 'hidden' || change === 'hidden-return') {
        f.view.indexPageVisible = false; f.view.onExportVisibilityChanged?.();
        if (change === 'hidden-return') { f.view.indexPageVisible = true; f.view.onExportVisibilityChanged?.(); }
      }
      if (change === 'tab' || change === 'tab-return') {
        f.view.homeTabIndex = 0; f.view.onExportVisibilityChanged?.();
        if (change === 'tab-return') { f.view.homeTabIndex = 2; f.view.onExportVisibilityChanged?.(); }
      }
      if (change === 'unmount' || change === 'remount') {
        f.view.aboutToDisappear?.();
        if (change === 'remount') f.view.aboutToAppear();
      }
      assert.equal(f.view.exporting, true);
      await f.view.exportMessages(); assert.equal(f.state.saves, 1);
      f.state.saveError = outcome === 'failure'; hold.release(); await exporting;
      assert.deepEqual(f.state.toasts, []);
      assert.equal(f.view.exporting, false);
      if (outcome === 'success') {
        assert.equal(JSON.parse(f.state.text).length, 2);
        assert.equal(f.state.closes, 1);
      } else assert.equal(f.state.opens, 0);
    });
  }
}

test('隐藏后返回的新会话在旧导出结束后可正常再次导出', async () => {
  const f = fixture(); const hold = holdSave(f);
  const old = f.view.exportMessages(); await hold.started;
  f.view.indexPageVisible = false; f.view.onExportVisibilityChanged?.();
  f.view.indexPageVisible = true; f.view.onExportVisibilityChanged?.();
  hold.release(); await old;
  assert.deepEqual(f.state.toasts, []);
  f.state.saveHold = null;
  await f.view.exportMessages();
  assert.equal(f.state.saves, 2);
  assert.equal(f.state.toasts[0].id, 'app.string.mine_notifyset_exported');
  assert.equal(f.view.exporting, false);
});

test('组件重建后旧导出不提示且不清除新组件实际导出的忙状态', async () => {
  const f = fixture(); const first = holdSave(f);
  const old = f.view.exportMessages(); await first.started;
  f.view.aboutToDisappear?.();
  const next = f.makeView(); const second = holdSave(f);
  const latest = next.exportMessages(); await second.started;
  first.release(); await old;
  assert.deepEqual(f.state.toasts, []);
  assert.equal(f.view.exporting, false); assert.equal(next.exporting, true);
  second.release(); await latest;
  assert.equal(f.state.toasts.length, 1);
  assert.equal(f.state.toasts[0].id, 'app.string.mine_notifyset_exported');
  assert.equal(next.exporting, false);
});

/** 订阅偏好使用独立内存／磁盘替身，模拟 put 后 flush 失败，不触碰用户偏好。 */
function subscriptionFixture(initial = 'false') {
  const state = { memory: initial, disk: initial, reads: 0, writes: [], actions: [], dialogs: [], toasts: [], readHold: null };
  const names = ['refreshNotifyEnabled', 'onNotifyToggle', 'restoreNotifyPreference', 'writeNotifyPreference', 'aboutToDisappear'];
  const methods = names.map(name => {
    const match = new RegExp(`^  (?:private )?(?:async )?${name}\\(`, 'm').exec(viewSource);
    return match ? viewSource.slice(match.index, viewSource.indexOf('\n  }', match.index) + 4) : '';
  }).join('\n');
  const { View } = evaluate(`class View { ${methods} }; exports.View=View;`, {
    DOMAIN: 0, TAG: 'test', hilog: { warn() {} }, getDialogMaterial: () => undefined,
    $r: id => ({ id }), showToast: (_ctx, value) => state.toasts.push(value.id),
    PreferencesUtil: { KEY_NOTIFY_ENABLED: 'notify_enabled',
      getString: async () => { state.reads++; const value = state.memory; if (state.readHold) await state.readHold; return value; },
      putString: async (_ctx, _key, value) => {
        state.writes.push(value); const action = state.actions.shift() || {};
        if (action.hold) await action.hold;
        if (action.fail === 'before') return false;
        state.memory = value;
        if (action.fail === 'put') return false;
        if (action.fail === 'throw') throw new Error('test-flush');
        state.disk = state.memory;
        return action.fail !== 'after-flush';
      }
    }
  });
  const view = new View();
  Object.assign(view, { notifyEnabled: false, notifyToggleValue: false, notifyLoading: true, notifyBusy: false,
    notifyReadGeneration: 0, notifyPreferenceValue: '', notifyRestorePending: false, notifyRestoreValue: '',
    exportViewMounted: true, exportPresentationGeneration: 0,
    getUIContext: () => ({ getPromptAction: () => ({ showDialog: (options, callback) => {
      state.dialogs.push({ options, callback });
    } }) }) });
  const answer = async (index = 1, error = null) => {
    await tick();
    assert.ok(state.dialogs.length > 0, '等待真实确认流程打开弹窗');
    state.dialogs.at(-1).callback(error, { index });
  };
  return { view, state, answer, load: () => view.refreshNotifyEnabled() };
}
// 等待当前任务的 Promise 队列完成，允许恢复写入先于确认框执行。
const tick = () => new Promise(setImmediate);

for (const initial of ['false', 'true', '']) {
  test(`订阅偏好从${initial || '缺省'}切换时，保存确认后才更新说明状态`, async () => {
    const f = subscriptionFixture(initial); await f.load();
    let release; f.state.actions.push({ hold: new Promise(resolve => { release = resolve; }) });
    const target = initial !== 'true';
    const operation = f.view.onNotifyToggle(target); await f.answer(); await tick();
    assert.equal(f.view.notifyEnabled, !target);
    release(); await operation; await tick();
    assert.equal(f.view.notifyEnabled, target);
    assert.equal(f.view.notifyToggleValue, target);
    assert.equal(f.state.disk, String(target));
    assert.equal(f.view.notifyBusy, false);
  });
}

for (const fail of ['before', 'put', 'throw', 'after-flush']) {
  test(`订阅保存${fail}失败恢复原内存和磁盘，界面保留旧值并提示，可重试`, async () => {
    const f = subscriptionFixture(); await f.load();
    f.state.actions.push({ fail });
    const operation = f.view.onNotifyToggle(true); await f.answer(); await operation; await tick();
    assert.equal(f.view.notifyEnabled, false);
    assert.equal(f.view.notifyToggleValue, false);
    assert.equal(f.state.memory, 'false'); assert.equal(f.state.disk, 'false');
    assert.deepEqual(f.state.writes, ['true', 'false']);
    assert.deepEqual(f.state.toasts, ['app.string.notify_save_failed']);
    assert.equal(f.view.notifyRestorePending, false);
    const retry = f.view.onNotifyToggle(true); await f.answer(); await retry;
    assert.equal(f.state.disk, 'true'); assert.equal(f.view.notifyEnabled, true);
  });
}

test('恢复未成时下次先补恢复，恢复仍失败不打开新确认或写入新候选', async () => {
  const f = subscriptionFixture(); await f.load();
  f.state.actions.push({ fail: 'put' }, { fail: 'before' });
  const first = f.view.onNotifyToggle(true); await f.answer(); await first; await tick();
  assert.equal(f.view.notifyRestorePending, true);
  f.state.actions.push({ fail: 'before' });
  await f.view.onNotifyToggle(true);
  assert.equal(f.state.dialogs.length, 1);
  assert.deepEqual(f.state.writes, ['true', 'false', 'false']);
  const retry = f.view.onNotifyToggle(true); await tick();
  assert.equal(f.state.memory, 'false'); assert.equal(f.state.disk, 'false');
  assert.equal(f.state.dialogs.length, 2);
  await f.answer(); await retry;
  assert.equal(f.view.notifyEnabled, true); assert.equal(f.view.notifyRestorePending, false);
});

for (const answer of ['cancel', 'error']) {
  test(`订阅确认${answer}不写偏好，视觉恢复且释放忙状态`, async () => {
    const f = subscriptionFixture(); await f.load();
    const operation = f.view.onNotifyToggle(true);
    await f.answer(0, answer === 'error' ? { message: 'test-dialog' } : null); await operation;
    assert.deepEqual(f.state.writes, []); assert.equal(f.view.notifyEnabled, false);
    assert.equal(f.view.notifyToggleValue, false); assert.equal(f.view.notifyBusy, false);
  });
}

test('订阅读取未完成前不允许弹窗，较旧读取不能覆盖较新快照', async () => {
  const f = subscriptionFixture('true'); let release;
  f.state.readHold = new Promise(resolve => { release = resolve; });
  const old = f.load();
  await f.view.onNotifyToggle(true);
  assert.equal(f.state.dialogs.length, 0);
  f.state.readHold = null; f.state.memory = 'false'; await f.load();
  release(); await old;
  assert.equal(f.view.notifyEnabled, false); assert.equal(f.view.notifyLoading, false);
});

test('订阅确认和保存期间的重复事件只产生一次弹窗及写入', async () => {
  const f = subscriptionFixture(); await f.load();
  let release; f.state.actions.push({ hold: new Promise(resolve => { release = resolve; }) });
  const first = f.view.onNotifyToggle(true);
  await f.view.onNotifyToggle(true); assert.equal(f.state.dialogs.length, 1);
  await f.answer(); await tick();
  await f.view.onNotifyToggle(true); assert.deepEqual(f.state.writes, ['true']);
  // 保存中重读不能吸收尚未确认的 Preferences 内存候选。
  await f.load(); assert.equal(f.state.reads, 1);
  release(); await first;
  assert.equal(f.view.notifyEnabled, true); assert.equal(f.view.notifyBusy, false);
});

for (const initial of ['true', '']) {
  test(`保存失败补偿保留原字符串${initial || '空串'}，不把缺省或关闭方向改成其它值`, async () => {
    const f = subscriptionFixture(initial); await f.load();
    f.state.actions.push({ fail: 'put' });
    const target = initial !== 'true'; const operation = f.view.onNotifyToggle(target);
    await f.answer(); await operation;
    assert.equal(f.view.notifyEnabled, !target); assert.equal(f.view.notifyToggleValue, !target);
    assert.equal(f.state.memory, initial); assert.equal(f.state.disk, initial);
    assert.deepEqual(f.state.writes, [String(target), initial]);
  });
}

test('恢复待办期间重读不吸收失败写入的内存候选，卸载使旧读取失效', async () => {
  const f = subscriptionFixture(); await f.load();
  f.state.actions.push({ fail: 'put' }, { fail: 'before' });
  const operation = f.view.onNotifyToggle(true); await f.answer(); await operation;
  assert.equal(f.state.memory, 'true'); assert.equal(f.view.notifyRestorePending, true);
  await f.load();
  assert.equal(f.state.reads, 1); assert.equal(f.view.notifyEnabled, false);
  const other = subscriptionFixture('true'); let release;
  other.state.readHold = new Promise(resolve => { release = resolve; });
  const read = other.load(); other.view.aboutToDisappear(); release(); await read;
  assert.equal(other.view.notifyEnabled, false);
});
