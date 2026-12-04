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
