/* 真实选中导出服务和通知页结果处理；所有通知、URI 与凭据为虚构值，不写真实文件。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const root = path.join(__dirname, '../entry/src/main/ets');
const serviceSource = fs.readFileSync(path.join(root, 'services/NotifyExportService.ets'), 'utf8');
const viewSource = fs.readFileSync(path.join(root, 'views/NotifyView.ets'), 'utf8');

/** 保留完整导出源码，系统文件及存储边界由替身记录调用。 */
function fixture() {
  const message = (key, id) => ({ deviceKey: key, id, appid: 0, title: '虚构通知🔔', body: '正文',
    markdown: '**Markdown**', priority: 0, date: '', createdAt: '2026-01-01', icon: '', image: '',
    group: '', inboxContent: [], ciphertext: '', iv: '', archive: true, expiresAt: 0,
    subtitle: '', url: 'https://test.invalid', copy: 'test-copy', autoCopy: false });
  const state = { portions: new Map([['a', [message('a', 1)]], ['b', [message('b', 2)]]]), reads: [], requests: [],
    key: 'test-key', saveCalls: 0, uris: ['test://selected.txt'], saveError: false,
    openError: false, writeError: false, closeError: false, shortWrite: false,
    opens: 0, closes: 0, writes: 0, openMode: 0, savedText: '', ensureHold: null, toasts: [] };
  const identity = m => JSON.stringify([m.deviceKey, m.id]);
  const module = { exports: {}, $r: id => ({ id }), require: name => {
    const mocks = {
      '@kit.ArkTS': { util: { TextEncoder: { create: () => ({ encodeInto: text => new TextEncoder().encode(text) }) } } },
      '@kit.CoreFileKit': { fileIo: { OpenMode: { READ_WRITE: 2, TRUNC: 512 },
        openSync: (_uri, mode) => { state.opens++; state.openMode = mode; if (state.openError) throw new Error('test-open'); return { fd: 10 }; },
        writeSync: (_fd, text) => {
          state.writes++; if (state.writeError) throw new Error('test-write');
          state.savedText = text;
          return Buffer.byteLength(text, 'utf8') - (state.shortWrite ? 1 : 0);
        }, closeSync: () => { state.closes++; if (state.closeError) throw new Error('test-close'); }
      }, picker: { DocumentSaveOptions: class {}, DocumentViewPicker: class {
        async save() { state.saveCalls++; if (state.saveError) throw new Error('test-picker'); return state.uris; }
      } } },
      '@kit.PerformanceAnalysisKit': { hilog: { warn() {}, info() {} } },
      '../model/NotifyMessage': {}, '../utils/NotifyIdentity': { notifyIdentity: identity,
        originalDeviceKey: key => key, compareNotifyOrder: (a, b) => b.id - a.id },
      './MessageCacheStore': { MessageCacheStore: { loadAllForExport: async (key, ids) => {
        state.requests.push({ key, ids: ids === undefined ? undefined : [...ids] });
        state.reads.push(key); const value = state.portions.get(key); if (value instanceof Error) throw value;
        return value === null || value === undefined ? null :
          ids === undefined ? value : value.filter(message => ids.includes(message.id));
      } } },
      './ServerManager': { ServerManager: { getInstance: () => ({ ensureLoaded: async () => {
        if (state.ensureHold) await state.ensureHold;
      }, getCurrentServer: () => ({ deviceKey: state.key }) }) } },
      '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({
        resourceManager: { getStringSync: id => id }
      }) }) } }, '../common/Constant': { DOMAIN: 0 }
    };
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  } };
  vm.runInNewContext(ts.transpileModule(serviceSource, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, module);
  const service = module.exports.NotifyExportService;
  // 页面保留真实结果分支和 finally，验证异常会提示失败而取消保持静默。
  const start = viewSource.indexOf('  private async exportSelectedMessages(');
  const method = viewSource.slice(start, viewSource.indexOf('\n  }', start) + 4);
  const viewModule = { exports: {}, NotifyExportService: service, $r: (id, value) => ({ id, value }),
    showToast: (_ctx, resource) => state.toasts.push(resource), hilog: { warn() {} }, DOMAIN: 0, TAG: 'test' };
  vm.runInNewContext(ts.transpileModule(`class View { ${method} }; exports.View=View;`, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, viewModule);
  const view = new viewModule.exports.View();
  Object.assign(view, { exportingSelected: false, selectedIds: ['["a",1]', '["b",2]'],
    getUIContext: () => ({}), getAbilityContext: () => ({}), getVisibleHistoryKeys: () => ['a', 'b'] });
  return { state, service, view, run: (keys = ['a', 'b'], ids = ['["a",1]', '["b",2]']) => service.exportSelected({}, keys, ids) };
}

for (const failure of ['null', 'throw']) {
  test(`任一来源 ${failure} 读取失败中止整个导出，不保存部分来源`, async () => {
    const f = fixture(); f.state.portions.set('b', failure === 'null' ? null : new Error('test-read'));
    await assert.rejects(f.run());
    assert.equal(f.state.saveCalls, 0); assert.equal(f.state.opens, 0);
  });
}

for (const failure of ['open', 'write', 'close', 'shortWrite']) {
  test(`${failure} 失败进入页面失败提示，不能静默取消或报告成功`, async () => {
    const f = fixture();
    if (failure === 'shortWrite') f.state.shortWrite = true; else f.state[`${failure}Error`] = true;
    await f.view.exportSelectedMessages();
    assert.deepEqual(f.state.toasts.map(item => item.id), ['app.string.notify_export_failed']);
    assert.equal(f.state.closes, failure === 'open' ? 0 : 1);
    assert.equal(f.view.exportingSelected, false);
  });
}

test('系统保存返回空 URI 才静默取消，不打开文件并释放页面忙状态', async () => {
  const f = fixture(); f.state.uris = [];
  await f.view.exportSelectedMessages();
  assert.equal(f.state.opens, 0); assert.equal(f.state.toasts.length, 0);
  assert.equal(f.view.exportingSelected, false);
});

test('保存选择器异常提示失败，允许再次重试', async () => {
  const f = fixture(); f.state.saveError = true;
  await f.view.exportSelectedMessages();
  assert.equal(f.state.toasts[0].id, 'app.string.notify_export_failed');
  f.state.saveError = false;
  await f.view.exportSelectedMessages();
  assert.equal(f.state.toasts[1].id, 'app.string.notify_exported_count');
  assert.equal(f.view.exportingSelected, false);
});

test('没有可导出选中通知时报告失败，不静默结束或打开选择器', async () => {
  const f = fixture(); f.state.portions.set('a', []); f.state.portions.set('b', []);
  await f.view.exportSelectedMessages();
  assert.equal(f.state.saveCalls, 0);
  assert.equal(f.state.toasts[0].id, 'app.string.notify_export_failed');
});

test('完整写入中文及 emoji 后才报告正确条数，并覆盖原文件避免残留尾部', async () => {
  const f = fixture();
  assert.equal(await f.run(), 2);
  assert.equal(f.state.openMode, 2 | 512); assert.equal(f.state.closes, 1);
  const rows = JSON.parse(f.state.savedText);
  assert.equal(rows.length, 2); assert.equal(rows[0].title, '虚构通知🔔');
  assert.equal(rows[0].extras.markdown, '**Markdown**'); assert.equal(rows[0].extras.copy, 'test-copy');
  assert.equal(rows[0].extras.device_key, 'a');
});

test('初始化等待期间来源和选择变化不改变本次导出快照', async () => {
  const f = fixture(); let release;
  f.state.ensureHold = new Promise(resolve => { release = resolve; });
  const keys = ['a']; const ids = ['["a",1]'];
  const result = f.run(keys, ids);
  keys.push('b'); ids.push('["b",2]'); release();
  assert.equal(await result, 1); assert.deepEqual(f.state.reads, ['a']);
});

test('重复来源及重复选择不重复导出，同数字 ID 的不同来源不混淆', async () => {
  const f = fixture();
  f.state.portions.get('b')[0].id = 1;
  const count = await f.run(['a', 'b', 'a'], ['["a",1]', '["a",1]']);
  assert.equal(count, 1); assert.deepEqual(f.state.reads, ['a']);
  assert.deepEqual(f.state.requests, [{ key: 'a', ids: [1] }]);
});

test('只读取可见来源内规范已选身份，不访问未选来源或使用无界读取', async () => {
  const f = fixture(); f.state.portions.set('b', new Error('unselected-source-must-not-read'));
  assert.equal(await f.run(['a', 'b'], ['["a",1]', '["hidden",1]', 'bad-json', '[ "a",1 ]']), 1);
  assert.deepEqual(f.state.requests, [{ key: 'a', ids: [1] }]);
});

test('跨来源同 ID 分别传递，保留原来源顺序和读取失败中止规则', async () => {
  const f = fixture(); f.state.portions.get('b')[0].id = 1;
  assert.equal(await f.run(['b', 'a'], ['["a",1]', '["b",1]']), 2);
  assert.deepEqual(f.state.requests, [{ key: 'b', ids: [1] }, { key: 'a', ids: [1] }]);
  assert.deepEqual(JSON.parse(f.state.savedText).map(m => m.extras.device_key), ['b', 'a']);
});

test('当前服务无 Key 仍可导出已有来源的本地历史，不依赖注册', async () => {
  const f = fixture(); f.state.key = '';
  assert.equal(await f.run(), 2);
  await f.view.exportSelectedMessages();
  assert.equal(f.state.toasts[0].id, 'app.string.notify_exported_count');
  assert.equal(f.state.saveCalls, 2);
  assert.deepEqual(JSON.parse(f.state.savedText).map(m => m.extras.device_key), ['a', 'b']);
});
