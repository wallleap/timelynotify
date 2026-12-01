/* 使用现有 TypeScript 验证实际管理器和弹窗保存方法，所有 Token 均为虚构值。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');

/** 转译真实 ArkTS 逻辑，拒绝未声明的依赖，避免意外使用系统或网络。 */
function evaluate(source, mocks = {}, globals = {}) {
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
function read(file) { return fs.readFileSync(path.join(sourceRoot, file), 'utf8'); }

/** 每份管理器持有独立单例；Preferences flush 按整个内存副本写盘。 */
async function fixture(builtin = false) {
  const { ServerEntry } = evaluate(read('model/ServerEntry.ets'));
  const id = builtin ? 'builtin-prod' : 'a';
  const partition = builtin ? 'server_builtin_client_tokens' : 'server_list_json';
  const initial = [
    ['server_list_json', JSON.stringify(['a', 'b'].map(key => ({ id: key, name: key,
      baseURL: `https://${key}.invalid`, isBuiltIn: false, deviceKey: `key-${key}`, clientToken: `original-${key}` })))],
    ['server_current_id', id], ['server_builtin_client_tokens', '{"builtin-prod":"original-builtin"}'],
    ['server_builtin_device_keys', '{"builtin-prod":"key-builtin"}']
  ];
  const state = { memory: new Map(initial), disk: new Map(initial), failures: [], events: 0,
    writes: [], onPut: null };
  async function makeManager() {
    const mocks = {
      '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
      '../model/ServerEntry': { ServerEntry },
      '../config/ApiConfig': { ApiConfig: { PROD_BASE_URL: 'https://builtin.invalid' } },
      '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({
        resourceManager: { getStringSync: value => value }
      }) }) } },
      '../utils/PreferencesUtil': { PreferencesUtil: {
        KEY_SERVER_LIST_JSON: 'server_list_json', KEY_SERVER_CURRENT_ID: 'server_current_id',
        KEY_SERVER_VIEW_ALL_MODE: 'server_view_all_mode', KEY_CLIENT_TOKEN: 'client_token',
        getString: async (_ctx, key, fallback) => state.memory.get(key) ?? fallback,
        putString: async (_ctx, key, value) => {
          state.writes.push(key);
          const fail = state.failures[0];
          if (fail?.key === key) state.failures.shift();
          if (fail?.key === key && fail.kind === 'put') return false;
          state.memory.set(key, value);
          if (state.onPut) await state.onPut(key);
          if (fail?.key === key && fail.kind === 'flush') return false;
          state.disk = new Map(state.memory);
          return true;
        }, delete: async () => { throw new Error('unexpected delete'); }
      } },
      '../utils/HttpUtil': {}, '../common/Constant': { DOMAIN: 0 },
      './DeviceRegisterService': {}, './EncryptionConfigService': { EncryptionConfigService: { updateDeviceKey: async () => {} } }
    };
    const manager = evaluate(read('services/ServerManager.ets'), mocks).ServerManager.getInstance();
    await manager.load(null);
    manager.addChangeListener(() => { state.events++; });
    return manager;
  }
  return { state, id, partition, manager: await makeManager(), async restart() {
    state.memory = new Map(state.disk);
    return makeManager();
  } };
}

/** 和实际 load 一样，内置缺省项表示未配置 Token。 */
function tokenOnDisk(f, id = f.id) {
  return id === 'builtin-prod' ? JSON.parse(f.state.disk.get('server_builtin_client_tokens'))[id] ?? '' :
    JSON.parse(f.state.disk.get('server_list_json')).find(s => s.id === id)?.clientToken;
}

/** 只提取真实 save 方法；壳提供组件上下文和关闭观察，不模拟 ArkUI 布局。 */
function dialogHarness(defaultSave = async () => true) {
  const source = read('components/ClientTokenDialog.ets');
  const start = source.indexOf('  private async save(): Promise<void> {');
  const end = source.lastIndexOf('\n}');
  assert.ok(start > 0 && end > start, '实际弹窗保存方法必须存在');
  const notices = [];
  const { Harness } = evaluate(`class Harness {
    constructor() {
      this.inputToken = ' candidate-test-token '; this.saving = false; this.saveToken = null;
      this.closed = 0; this.saved = 0; this.onSaved = () => { this.saved++; };
    }
    close() { this.closed++; }
    getUIContext() { return {}; }
    ${source.slice(start, end)}
  }
  exports.Harness = Harness;`, {}, {
    NotifyMessageService: { getInstance: () => ({ setClientToken: defaultSave }) },
    hilog: { warn() {} }, DOMAIN: 0, TAG: 'test',
    showToast: (_ctx, resource) => { notices.push(resource.id); }
  });
  return { dialog: new Harness(), notices };
}

for (const builtin of [false, true]) {
  for (const failure of ['put', 'flush']) {
    test(`${builtin ? '内置' : '自定义'} Token ${failure} 失败拒绝保存，旧配置和重启读取保持不变`, async () => {
      const f = await fixture(builtin);
      const before = f.manager.getCurrentClientToken();
      f.state.failures.push({ key: f.partition, kind: failure });
      await assert.rejects(f.manager.updateServerClientToken(null, f.id, 'candidate-test-token'));
      assert.equal(f.manager.getCurrentClientToken(), before);
      assert.equal(tokenOnDisk(f), before);
      assert.equal(f.state.events, 0);
      assert.equal((await f.restart()).getCurrentClientToken(), before);
      await f.manager.updateServerClientToken(null, f.id, 'candidate-test-token');
      assert.equal(f.manager.getCurrentClientToken(), 'candidate-test-token');
      assert.equal(tokenOnDisk(f), 'candidate-test-token');
    });
  }
  test(`${builtin ? '内置' : '自定义'} 清除失败保留自定义，成功后才回退为空`, async () => {
    const f = await fixture(builtin);
    const before = f.manager.getCurrentClientToken();
    f.state.failures.push({ key: f.partition, kind: 'flush' });
    await assert.rejects(f.manager.updateServerClientToken(null, f.id, ''));
    assert.equal(f.manager.getCurrentClientToken(), before);
    await f.manager.updateServerClientToken(null, f.id, '');
    assert.equal(f.manager.getCurrentClientToken(), '');
    assert.equal(tokenOnDisk(f), '');
  });
}

test('写盘完成前不更新鉴权值，不发出成功变更；不改其它 Token 或设备 Key', async () => {
  const f = await fixture();
  f.state.onPut = async key => {
    if (key === f.partition) {
      assert.equal(f.manager.getCurrentClientToken(), 'original-a');
      assert.equal(tokenOnDisk(f), 'original-a');
      assert.equal(f.state.events, 0);
    }
  };
  await f.manager.updateServerClientToken(null, 'a', 'candidate-test-token');
  assert.equal(f.state.events, 1);
  assert.deepEqual(f.state.writes, ['server_list_json']);
  assert.equal(tokenOnDisk(f, 'b'), 'original-b');
  assert.equal(tokenOnDisk(f, 'builtin-prod'), 'original-builtin');
  assert.equal(JSON.parse(f.state.disk.get('server_list_json')).find(s => s.id === 'a').deviceKey, 'key-a');
});

test('相同 Token 的写盘失败也拒绝；目标不存在时不能假成功', async () => {
  const f = await fixture();
  f.state.failures.push({ key: f.partition, kind: 'put' });
  await assert.rejects(f.manager.updateServerClientToken(null, 'a', 'original-a'));
  await assert.rejects(f.manager.updateServerClientToken(null, 'missing', 'candidate-test-token'));
  assert.equal(f.state.events, 0);
});

test('失败恢复未成功时拒绝后续保存，恢复后保留两台服务的配置', async () => {
  const f = await fixture();
  f.state.failures.push({ key: f.partition, kind: 'flush' }, { key: f.partition, kind: 'put' });
  await assert.rejects(f.manager.updateServerClientToken(null, 'a', 'candidate-a'));
  f.state.failures.push({ key: f.partition, kind: 'put' });
  await assert.rejects(f.manager.updateServerClientToken(null, 'b', 'candidate-b'));
  await f.manager.updateServerClientToken(null, 'b', 'candidate-b');
  assert.equal(tokenOnDisk(f, 'a'), 'original-a');
  assert.equal(tokenOnDisk(f, 'b'), 'candidate-b');
});

test('并发修改 Token 与设备 Key 不相互覆盖', async () => {
  const f = await fixture();
  await Promise.all([
    f.manager.updateServerClientToken(null, 'a', 'candidate-a'),
    f.manager.updateServerClientToken(null, 'b', 'candidate-b'),
    f.manager.updateServerDeviceKey(null, 'a', 'candidate-key')
  ]);
  assert.equal(tokenOnDisk(f, 'a'), 'candidate-a');
  assert.equal(tokenOnDisk(f, 'b'), 'candidate-b');
  assert.equal(JSON.parse(f.state.disk.get('server_list_json')).find(s => s.id === 'a').deviceKey, 'candidate-key');
});

for (const failure of ['false', 'throw']) {
  test(`弹窗保存 ${failure} 时保留输入和弹窗，不调用成功回调，可再次保存`, async () => {
    const { dialog, notices } = dialogHarness();
    dialog.saveToken = async () => { if (failure === 'throw') throw new Error('test'); return false; };
    await dialog.save();
    assert.equal(dialog.closed, 0);
    assert.equal(dialog.saved, 0);
    assert.equal(dialog.inputToken, ' candidate-test-token ');
    assert.equal(dialog.saving, false);
    assert.deepEqual(notices, ['app.string.clitoken_toast_save_failed']);
    let captured;
    dialog.saveToken = async token => { captured = token; return true; };
    await dialog.save();
    assert.equal(captured, 'candidate-test-token');
    assert.equal(dialog.closed, 1);
    assert.equal(dialog.saved, 1);
    assert.equal(notices[1], 'app.string.clitoken_toast_saved');
  });
}

test('默认保存入口的异常也显示失败，不关闭弹窗', async () => {
  const { dialog, notices } = dialogHarness(async () => { throw new Error('test'); });
  await dialog.save();
  assert.equal(dialog.closed, 0);
  assert.equal(dialog.saved, 0);
  assert.deepEqual(notices, ['app.string.clitoken_toast_save_failed']);
});

test('保存期间重复点击只发起一次请求，成功后只关闭和回调一次', async () => {
  const { dialog, notices } = dialogHarness();
  let finish, calls = 0;
  dialog.saveToken = () => { calls++; return new Promise(resolve => { finish = resolve; }); };
  const pending = dialog.save();
  assert.equal(dialog.saving, true);
  await dialog.save();
  assert.equal(calls, 1);
  finish(true);
  await pending;
  assert.equal(dialog.saving, false);
  assert.equal(dialog.closed, 1);
  assert.equal(dialog.saved, 1);
  assert.equal(notices.length, 1);
});

test('管理器保存失败沿现有 await 后返回 true 的页面回调传给弹窗，不误报成功', async () => {
  const f = await fixture();
  const { dialog, notices } = dialogHarness();
  dialog.saveToken = async token => { await f.manager.updateServerClientToken(null, 'a', token); return true; };
  f.state.failures.push({ key: f.partition, kind: 'flush' });
  await dialog.save();
  assert.equal(dialog.closed, 0);
  assert.equal(dialog.saved, 0);
  assert.equal(f.manager.getCurrentClientToken(), 'original-a');
  assert.deepEqual(notices, ['app.string.clitoken_toast_save_failed']);
});
