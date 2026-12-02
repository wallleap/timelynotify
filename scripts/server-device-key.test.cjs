/* 转译实际 ArkTS 管理器与注册服务；全部凭据虚构，不联网、不安装依赖。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');

/** 隔离静态单例，同时保留真实服务之间的调用。 */
function load(file, mocks) {
  const source = fs.readFileSync(path.join(sourceRoot, file), 'utf8');
  const code = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const module = { exports: {}, require: name => {
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  }, setTimeout, clearTimeout, $r: id => ({ id }) };
  vm.runInNewContext(code, module);
  return module.exports;
}

/** flush 模拟整份 Preferences 落盘，捕获其它写入顺带保存失败 Key 的风险。 */
async function fixture() {
  const { ServerEntry } = load('model/ServerEntry.ets', {});
  const customs = ['a', 'b'].map(id => ({ id, name: id, baseURL: `https://${id}.invalid`,
    isBuiltIn: false, deviceKey: `old-${id}`, clientToken: '' }));
  const initial = [
    ['server_list_json', JSON.stringify(customs)], ['server_current_id', 'a'],
    ['server_builtin_device_keys', JSON.stringify({ 'builtin-prod': 'old-builtin' })],
    ['server_history_a', JSON.stringify({ instanceId: '', historyKeys: ['old-a'] })],
    ['server_history_b', JSON.stringify({ instanceId: '', historyKeys: ['old-b'] })],
    ['server_history_builtin-prod', JSON.stringify({ instanceId: '', historyKeys: ['old-builtin'] })],
    ['device_token', 'test-push-token'], ['device_key', 'old-global']
  ];
  const state = { memory: new Map(initial), disk: new Map(initial), failures: [], writes: [],
    events: 0, encrypted: [], posts: [], onPut: null, onPost: null, responseKey: 'new-test-key' };
  const context = { resourceManager: { getStringSync: id => id } };
  const prefs = {
    KEY_SERVER_LIST_JSON: 'server_list_json', KEY_SERVER_CURRENT_ID: 'server_current_id',
    KEY_SERVER_VIEW_ALL_MODE: 'server_view_all_mode', KEY_CLIENT_TOKEN: 'client_token',
    KEY_DEVICE_KEY: 'device_key', KEY_DEVICE_TOKEN: 'device_token',
    getString: async (_ctx, key, fallback) => state.memory.get(key) ?? fallback,
    putString: async (_ctx, key, value) => {
      state.writes.push({ key, value });
      const fail = state.failures[0];
      if (fail?.key === key) state.failures.shift();
      if (fail?.key === key && fail.kind === 'throw') throw new Error('injected');
      if (fail?.key === key && fail.kind === 'put') return false;
      state.memory.set(key, value);
      if (state.onPut) await state.onPut(key, value);
      if (fail?.key === key && fail.kind === 'flush') return false;
      state.disk = new Map(state.memory);
      return true;
    },
    delete: async (_ctx, key) => { state.memory.delete(key); state.disk = new Map(state.memory); }
  };
  const shared = {
    '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
    '../model/ServerEntry': { ServerEntry },
    '../config/ApiConfig': { ApiConfig: { PROD_BASE_URL: 'https://builtin.invalid', REGISTER_PATH: '/register', PLATFORM_HARMONY: 'harmony' } },
    '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => context }) } },
    '../utils/PreferencesUtil': { PreferencesUtil: prefs },
    '../utils/HttpUtil': { HttpUtil: {
      get: async () => ({ code: 200, result: { code: 200 } }),
      post: async (url, req) => {
        state.posts.push({ url, ...req });
        if (state.onPost) await state.onPost();
        return { code: 200, result: { code: 200, data: { device_key: state.responseKey } } };
      }
    } },
    '../common/Constant': { DOMAIN: 0 }
  };
  let registration;
  const managerModule = load('services/ServerManager.ets', { ...shared,
    './DeviceRegisterService': { DeviceRegisterService: { getInstance: () => registration } },
    './EncryptionConfigService': { EncryptionConfigService: {
      updateDeviceKey: async (_ctx, id, key) => { state.encrypted.push({ id, key }); }
    } }
  });
  const manager = managerModule.ServerManager.getInstance();
  registration = load('services/DeviceRegisterService.ets', { ...shared,
    './ServerManager': managerModule
  }).DeviceRegisterService.getInstance();
  await manager.load(context);
  manager.addChangeListener(() => { state.events++; });
  return { state, manager, registration, prefs, context };
}

/** 仅检查设备身份；其它配置操作的错误返回语义不属于本项。 */
function keyOnDisk(state, id) {
  return id === 'builtin-prod' ? JSON.parse(state.disk.get('server_builtin_device_keys'))[id] || '' :
    JSON.parse(state.disk.get('server_list_json')).find(s => s.id === id)?.deviceKey;
}

for (const id of ['a', 'builtin-prod']) {
  const storageKey = id === 'a' ? 'server_list_json' : 'server_builtin_device_keys';
  for (const failure of ['put', 'flush']) {
    test(`${id} 的 ${failure} 失败不发布新 Key，恢复后可重试`, async () => {
      const f = await fixture();
      const before = f.manager.getList().find(s => s.id === id).deviceKey;
      f.state.failures.push({ key: storageKey, kind: failure });
      assert.equal(await f.manager.updateServerDeviceKey(null, id, 'candidate-key'), false);
      assert.equal(f.manager.getList().find(s => s.id === id).deviceKey, before);
      assert.equal(keyOnDisk(f.state, id), before);
      assert.equal(f.state.events, 0);
      assert.equal(f.state.encrypted.length, 0);
      assert.equal(await f.manager.updateServerDeviceKey(null, id, 'candidate-key'), true);
      assert.equal(keyOnDisk(f.state, id), 'candidate-key');
      assert.equal(f.state.events, 1);
      assert.equal(f.state.encrypted.length, 1);
    });
  }
}

test('写盘完成前始终读取旧 Key，成功后才发布身份与关联', async () => {
  const f = await fixture();
  f.state.onPut = async key => {
    if (key === 'server_list_json') {
      assert.equal(f.manager.getCurrentServer().deviceKey, 'old-a');
      assert.equal(keyOnDisk(f.state, 'a'), 'old-a');
      assert.equal(f.state.events, 0);
      assert.equal(f.state.encrypted.length, 0);
    }
  };
  assert.equal(await f.manager.updateServerDeviceKey(null, 'a', 'candidate-key'), true);
  assert.equal(f.manager.getCurrentServer().deviceKey, 'candidate-key');
});

test('旧历史归属保存失败不尝试更换 Key；成功后保留旧 Key 历史', async () => {
  const f = await fixture();
  f.manager.getCurrentServer().historyKeys = [];
  f.state.failures.push({ key: 'server_history_a', kind: 'flush' });
  assert.equal(await f.manager.updateServerDeviceKey(null, 'a', 'candidate-key'), false);
  assert.equal(f.state.writes.some(w => w.key === 'server_list_json'), false);
  assert.equal(f.manager.getCurrentServer().deviceKey, 'old-a');
  assert.equal(await f.manager.updateServerDeviceKey(null, 'a', 'candidate-key'), true);
  assert.ok(f.manager.getCurrentServer().historyKeys.includes('old-a'));
});

test('失败恢复未成功时阻止下一次配置写入，恢复后队列可继续', async () => {
  const f = await fixture();
  f.state.failures.push({ key: 'server_list_json', kind: 'flush' }, { key: 'server_list_json', kind: 'put' });
  assert.equal(await f.manager.updateServerDeviceKey(null, 'a', 'candidate-key'), false);
  f.state.failures.push({ key: 'server_list_json', kind: 'put' });
  assert.equal(await f.manager.updateServerDeviceKey(null, 'b', 'another-key'), false);
  assert.equal(f.manager.getList().find(s => s.id === 'b').deviceKey, 'old-b');
  assert.equal(await f.manager.updateServerDeviceKey(null, 'b', 'another-key'), true);
  assert.equal(keyOnDisk(f.state, 'a'), 'old-a');
  assert.equal(keyOnDisk(f.state, 'b'), 'another-key');
});

test('两个服务并发保存不丢失任一 Key', async () => {
  const f = await fixture();
  assert.deepEqual(await Promise.all([
    f.manager.updateServerDeviceKey(null, 'a', 'new-a'),
    f.manager.updateServerDeviceKey(null, 'b', 'new-b')
  ]), [true, true]);
  assert.equal(keyOnDisk(f.state, 'a'), 'new-a');
  assert.equal(keyOnDisk(f.state, 'b'), 'new-b');
});

test('排队中的普通配置保存使用已提交的新 Key，不写回旧快照', async () => {
  const f = await fixture();
  let release, entered;
  const gate = new Promise(resolve => { release = resolve; });
  const started = new Promise(resolve => { entered = resolve; });
  let first = true;
  f.state.onPut = async key => {
    if (key === 'server_list_json' && first) { first = false; entered(); await gate; }
  };
  const save = f.manager.updateServerDeviceKey(null, 'a', 'new-a');
  await started;
  const rename = f.manager.renameServer(null, 'a', 'renamed');
  release();
  assert.equal(await save, true);
  assert.equal(await rename, true);
  assert.equal(keyOnDisk(f.state, 'a'), 'new-a');
  assert.equal(JSON.parse(f.state.disk.get('server_list_json')).find(s => s.id === 'a').name, 'renamed');
});

test('Key 先提交，后发删除排队执行；删除后不再交付 Key 或恢复服务', async () => {
  const f = await fixture();
  let deletion;
  f.state.onPut = async key => {
    if (key === 'server_list_json' && !deletion) deletion = f.manager.deleteServer(null, 'a');
  };
  assert.equal(await f.manager.updateServerDeviceKey(null, 'a', 'new-a'), true);
  assert.equal(await deletion, true);
  assert.equal(keyOnDisk(f.state, 'a'), undefined);
  assert.equal(f.state.encrypted.length, 1);
  assert.equal(await f.manager.updateServerDeviceKey(null, 'a', 'late-key'), false);
  assert.equal(keyOnDisk(f.state, 'a'), undefined);
  assert.equal(f.state.encrypted.length, 1);
});

test('注册 HTTP 响应回来前删除已提交，迟到注册不得保存 Key 或更新关联', async () => {
  const f = await fixture();
  f.state.onPost = async () => { assert.equal(await f.manager.deleteServer(null, 'a'), true); };
  assert.equal(await f.registration.syncKeyForServer(f.context, 'a', 'https://a.invalid', 'old-a', true), null);
  assert.equal(keyOnDisk(f.state, 'a'), undefined);
  assert.equal(f.state.encrypted.length, 0);
});

test('同 Key 也确认写盘；不存在目标返回失败；异常不毒化保存队列', async () => {
  const f = await fixture();
  f.state.failures.push({ key: 'server_list_json', kind: 'put' });
  assert.equal(await f.manager.updateServerDeviceKey(null, 'a', 'old-a'), false);
  assert.equal(await f.manager.updateServerDeviceKey(null, 'missing', 'new-key'), false);
  f.state.failures.push({ key: 'server_list_json', kind: 'throw' });
  await assert.rejects(f.manager.updateServerDeviceKey(null, 'a', 'new-key'));
  assert.equal(await f.manager.updateServerDeviceKey(null, 'a', 'old-a'), true);
  assert.equal(f.state.events, 0);
  assert.equal(f.state.encrypted.length, 1);
});

for (const entry of ['sync', 'direct']) {
  test(`${entry} 注册入口：HTTP 成功但 Key 保存失败，不返回新 Key 或更新全局缓存`, async () => {
    const f = await fixture();
    f.state.failures.push({ key: 'server_list_json', kind: 'flush' });
    const invoke = () => entry === 'sync' ?
      f.registration.syncKeyForServer(f.context, 'a', 'https://a.invalid', 'old-a', true) :
      f.registration.register(f.context, 'old-a');
    assert.equal(await invoke(), null);
    assert.equal(f.manager.getCurrentServer().deviceKey, 'old-a');
    assert.equal(f.state.memory.get('device_key'), 'old-global');
    assert.equal(await invoke(), 'new-test-key');
    assert.equal(keyOnDisk(f.state, 'a'), 'new-test-key');
    assert.equal(f.state.disk.get('device_key'), 'new-test-key');
  });
  test(`${entry} 注册入口：同 Key 的写盘确认失败也不能仅凭内存相同返回成功`, async () => {
    const f = await fixture();
    f.state.responseKey = 'old-a';
    f.state.failures.push({ key: 'server_list_json', kind: 'put' });
    const result = entry === 'sync' ?
      await f.registration.syncKeyForServer(f.context, 'a', 'https://a.invalid', 'old-a') :
      await f.registration.register(f.context, 'old-a');
    assert.equal(result, null);
    assert.equal(f.state.memory.get('device_key'), 'old-global');
  });
}

test('内置 Key 仅提交既有 Key 映射，不连带保存其它配置分区', async () => {
  const f = await fixture();
  assert.equal(await f.manager.updateServerDeviceKey(null, 'builtin-prod', 'new-builtin'), true);
  assert.deepEqual(f.state.writes.map(w => w.key), ['server_builtin_device_keys']);
  assert.equal(keyOnDisk(f.state, 'a'), 'old-a');
});

test('直接注册等待响应期间切换当前服务，仍只向原目标保存 Key', async () => {
  const f = await fixture();
  f.state.onPost = async () => { f.manager.currentId = 'b'; };
  assert.equal(await f.registration.register(f.context, 'old-a'), 'new-test-key');
  assert.equal(keyOnDisk(f.state, 'a'), 'new-test-key');
  assert.equal(keyOnDisk(f.state, 'b'), 'old-b');
});
