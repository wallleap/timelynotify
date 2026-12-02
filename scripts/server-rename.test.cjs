/* 转译实际 ArkTS 管理器和两个页面的重命名回调；所有地址和凭据均为虚构值。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');
const defaultName = '默认服务测试';
function read(file) { return fs.readFileSync(path.join(sourceRoot, file), 'utf8'); }

/** 隔离真实服务模块的单例，不加载系统能力或网络。 */
function evaluate(source, mocks = {}, globals = {}) {
  const code = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const module = { exports: {}, $r: id => ({ id }), require: name => {
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  }, ...globals };
  vm.runInNewContext(code, module);
  return module.exports;
}

/** 分开保存内存和磁盘；一次 flush 提交全部 Preferences 缓存。 */
async function fixture({ builtin = false, namesRaw } = {}) {
  const { ServerEntry } = evaluate(read('model/ServerEntry.ets'));
  const id = builtin ? 'builtin-prod' : 'a';
  const partition = builtin ? 'server_builtin_names' : 'server_list_json';
  const initial = [
    ['server_list_json', JSON.stringify(['a', 'b'].map(key => ({ id: key, name: `original-${key}`,
      baseURL: `https://${key}.invalid`, isBuiltIn: false, deviceKey: `key-${key}`, clientToken: `test-token-${key}` })))],
    ['server_current_id', id], ['server_builtin_device_keys', '{"builtin-prod":"key-builtin"}'],
    ['server_builtin_client_tokens', '{"builtin-prod":"test-token-builtin"}']
  ];
  if (namesRaw !== undefined) initial.push(['server_builtin_names', namesRaw]);
  const state = { memory: new Map(initial), disk: new Map(initial), failures: [], writes: [],
    events: 0, onPut: null };
  async function makeManager() {
    const mocks = {
      '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
      '../model/ServerEntry': { ServerEntry },
      '../config/ApiConfig': { ApiConfig: { PROD_BASE_URL: 'https://builtin.invalid' } },
      '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({
        resourceManager: { getStringSync: resource => resource === 'app.string.srvstore_default_server_name' ? defaultName : resource }
      }) }) } },
      '../utils/PreferencesUtil': { PreferencesUtil: {
        KEY_SERVER_LIST_JSON: 'server_list_json', KEY_SERVER_CURRENT_ID: 'server_current_id',
        KEY_SERVER_VIEW_ALL_MODE: 'server_view_all_mode', KEY_CLIENT_TOKEN: 'client_token',
        getString: async (_ctx, key, fallback) => state.memory.get(key) ?? fallback,
        putString: async (_ctx, key, value) => {
          state.writes.push(key);
          const failure = state.failures[0];
          if (failure?.key === key) state.failures.shift();
          if (failure?.key === key && failure.kind === 'throw') throw new Error('injected');
          if (failure?.key === key && failure.kind === 'put') return false;
          state.memory.set(key, value);
          if (state.onPut) await state.onPut(key);
          if (failure?.key === key && failure.kind === 'flush') return false;
          state.disk = new Map(state.memory);
          return true;
        }, delete: async () => { throw new Error('unexpected delete'); }
      } },
      '../utils/HttpUtil': {}, '../common/Constant': { DOMAIN: 0 }, './DeviceRegisterService': {},
      './EncryptionConfigService': { EncryptionConfigService: { updateDeviceKey: async () => {} } }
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

/** 缺省内置覆盖使用默认名，显式空串必须保留。 */
function nameOnDisk(f, id = f.id) {
  if (id === 'builtin-prod') return JSON.parse(f.state.disk.get('server_builtin_names') || '{}')[id] ?? defaultName;
  return JSON.parse(f.state.disk.get('server_list_json')).find(s => s.id === id)?.name;
}

for (const builtin of [false, true]) {
  for (const kind of ['put', 'flush']) {
    test(`${builtin ? '内置' : '自定义'} 名称 ${kind} 失败保留原名，成功重试后可跨重启读取`, async () => {
      const f = await fixture({ builtin });
      const before = f.manager.getCurrentServer().name;
      f.state.failures.push({ key: f.partition, kind });
      assert.equal(await f.manager.renameServer(null, f.id, '候选名称'), false);
      assert.equal(f.manager.getCurrentServer().name, before);
      assert.equal(nameOnDisk(f), before);
      assert.equal(f.state.events, 0);
      assert.equal((await f.restart()).getCurrentServer().name, before);
      assert.equal(await f.manager.renameServer(null, f.id, '  新名称  '), true);
      assert.equal(f.manager.getCurrentServer().name, '新名称');
      assert.equal(nameOnDisk(f), '新名称');
      assert.equal((await f.restart()).getCurrentServer().name, '新名称');
    });
  }
  test(`${builtin ? '内置' : '自定义'} 清空名称跨重启保持空串，写盘之前不提前改变名称`, async () => {
    const f = await fixture({ builtin });
    const before = f.manager.getCurrentServer().name;
    f.state.onPut = async key => {
      if (key === f.partition) {
        assert.equal(f.manager.getCurrentServer().name, before);
        assert.equal(nameOnDisk(f), before);
        assert.equal(f.state.events, 0);
      }
    };
    assert.equal(await f.manager.renameServer(null, f.id, '  '), true);
    f.state.onPut = null;
    assert.equal(f.manager.getCurrentServer().name, '');
    assert.equal(nameOnDisk(f), '');
    assert.equal((await f.restart()).getCurrentServer().name, '');
  });
}

test('内置名称只写独立映射，地址、设备 Key、Token 和自定义名称保持不变', async () => {
  const f = await fixture({ builtin: true });
  const before = new Map(f.state.disk);
  assert.equal(await f.manager.renameServer(null, f.id, '我的默认服务'), true);
  assert.deepEqual(f.state.writes, ['server_builtin_names']);
  for (const [key, value] of before) assert.equal(f.state.disk.get(key), value);
  assert.equal(f.manager.getCurrentBaseURL(), 'https://builtin.invalid');
  assert.equal(f.manager.getCurrentServer().deviceKey, 'key-builtin');
  assert.equal(f.manager.getCurrentClientToken(), 'test-token-builtin');
});

test('旧安装无映射仍用默认名，已有覆盖可恢复；无效映射安全回退', async () => {
  const legacy = await fixture({ builtin: true });
  assert.equal(legacy.manager.getCurrentServer().name, defaultName);
  assert.equal(legacy.state.writes.length, 0);
  const saved = await fixture({ builtin: true, namesRaw: '{"builtin-prod":"已有名称"}' });
  assert.equal(saved.manager.getCurrentServer().name, '已有名称');
  for (const namesRaw of ['null', '[]', '3', '{broken', '{"builtin-prod":false}', '{"unknown":"忽略"}']) {
    const f = await fixture({ builtin: true, namesRaw });
    assert.equal(f.manager.getCurrentServer().name, defaultName);
  }
});

test('相同名称也检查写盘，目标不存在或异常时返回 false，队列仍可重试', async () => {
  const f = await fixture();
  f.state.failures.push({ key: f.partition, kind: 'put' });
  assert.equal(await f.manager.renameServer(null, 'a', 'original-a'), false);
  assert.equal(await f.manager.renameServer(null, 'missing', '新名称'), false);
  f.state.failures.push({ key: f.partition, kind: 'throw' });
  assert.equal(await f.manager.renameServer(null, 'a', '新名称'), false);
  assert.equal(await f.manager.renameServer(null, 'a', 'original-a'), true);
  assert.equal(f.state.events, 0);
});

test('恢复失败阻止后续候选提交，恢复后不会把失败名称顺带保存', async () => {
  const f = await fixture();
  f.state.failures.push({ key: f.partition, kind: 'flush' }, { key: f.partition, kind: 'put' });
  assert.equal(await f.manager.renameServer(null, 'a', '未确认名称'), false);
  f.state.failures.push({ key: f.partition, kind: 'put' });
  assert.equal(await f.manager.renameServer(null, 'b', '服务乙'), false);
  assert.equal(await f.manager.renameServer(null, 'b', '服务乙'), true);
  assert.equal(nameOnDisk(f, 'a'), 'original-a');
  assert.equal(nameOnDisk(f, 'b'), '服务乙');
});

test('并发重命名与 Key、Token 更新均保留，原有整份保存不会写回旧名称', async () => {
  const f = await fixture();
  await Promise.all([
    f.manager.renameServer(null, 'a', '服务甲'),
    f.manager.renameServer(null, 'b', '服务乙'),
    f.manager.updateServerDeviceKey(null, 'a', 'new-test-key'),
    f.manager.updateServerClientToken(null, 'a', 'new-test-token')
  ]);
  await f.manager.persist(null);
  const entry = JSON.parse(f.state.disk.get('server_list_json')).find(s => s.id === 'a');
  assert.equal(entry.name, '服务甲');
  assert.equal(entry.deviceKey, 'new-test-key');
  assert.equal(entry.clientToken, 'new-test-token');
  assert.equal(nameOnDisk(f, 'b'), '服务乙');
});

test('重命名先提交，后发删除排队执行；删除后再次重命名不能恢复条目', async () => {
  const f = await fixture();
  let deletion;
  f.state.onPut = async key => {
    if (key === f.partition && !deletion) deletion = f.manager.deleteServer(null, 'a');
  };
  assert.equal(await f.manager.renameServer(null, 'a', '新名称'), true);
  assert.equal(await deletion, true);
  assert.equal(nameOnDisk(f), undefined);
  assert.equal(await f.manager.renameServer(null, 'a', '迟到名称'), false);
  assert.equal(nameOnDisk(f), undefined);
});

/** 提取页面现有回调验证布尔失败传播，不把 UI 渲染替换成测试结论。 */
function pageCallback(f, page) {
  const servicePage = page === 'service';
  const source = read(servicePage ? 'components/server/ServerList.ets' : 'views/NotifyView.ets');
  const start = source.indexOf(servicePage ? '  private async handleRename(' : '  private async renameServerFor(');
  const end = source.indexOf(servicePage ? '  private async handleResetOrRestore(' : '  private async confirmDeleteServer(', start);
  assert.ok(start > 0 && end > start);
  const notices = [];
  const { Harness } = evaluate(`class Harness {
    constructor() { this.targetId = '${f.id}'; }
    getUIContext() { return {}; }
    findConfiguredServer(id) { return manager.getList().find(s => s.id === id); }
    ${source.slice(start, end)}
  }
  exports.Harness = Harness;`, {}, {
    manager: f.manager, ServerManager: { getInstance: () => f.manager },
    showToast: (_ctx, value) => notices.push(value.id), hilog: { warn() {} }, DOMAIN: 0, TAG: 'test'
  });
  const instance = new Harness();
  return { notices, run: name => servicePage ? instance.handleRename(name) : instance.renameServerFor(f.id, name) };
}

for (const page of ['service', 'notify']) {
  test(`${page} 页面现有回调按保存结果提示失败或成功`, async () => {
    const f = await fixture();
    const callback = pageCallback(f, page);
    f.state.failures.push({ key: f.partition, kind: 'put' });
    await callback.run('新名称');
    assert.equal(f.manager.getCurrentServer().name, 'original-a');
    assert.equal(callback.notices[0], page === 'service' ? 'app.string.srvlist_toast_rename_failed' : 'app.string.notify_rename_failed');
    await callback.run('新名称');
    assert.equal(callback.notices[1], page === 'service' ? 'app.string.srvlist_toast_renamed' : 'app.string.notify_renamed');
  });
}
