/* 独立切换回归：真实管理器，Preferences 整份缓存 flush 和注册为隔离替身。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');

/** 按真实模块边界转译，不加载系统网络或设备能力；凭据均虚构。 */
function evaluate(file, mocks = {}) {
  const source = fs.readFileSync(path.join(sourceRoot, file), 'utf8');
  const code = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const context = { exports: {}, $r: id => ({ id }), require: name => {
    assert.ok(name in mocks, `未声明依赖 ${name}`); return mocks[name];
  } };
  vm.runInNewContext(code, context);
  return context.exports;
}

/** 保留缓存/磁盘两份状态，模拟 flush 失败与重启；不操作应用 Preferences。 */
async function fixture() {
  const { ServerEntry } = evaluate('model/ServerEntry.ets');
  const initial = [
    ['server_list_json', JSON.stringify(['a', 'b'].map(id => ({ id, name: id, baseURL: `https://${id}.invalid`,
      isBuiltIn: false, deviceKey: `key-${id}`, clientToken: `token-${id}` })))],
    ['server_current_id', 'a'], ['server_builtin_device_keys', '{"builtin-prod":"key-builtin"}'],
    ['server_builtin_client_tokens', '{"builtin-prod":"token-builtin"}']
  ];
  const state = { memory: new Map(initial), disk: new Map(initial), failures: [], writes: [],
    events: [], registrations: [], onPut: null, failRegistration: false };
  async function makeManager() {
    const mocks = {
      '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
      '../model/ServerEntry': { ServerEntry }, '../config/ApiConfig': { ApiConfig: { PROD_BASE_URL: 'https://builtin.invalid' } },
      '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({
        resourceManager: { getStringSync: id => id }
      }) }) } },
      '../utils/PreferencesUtil': { PreferencesUtil: {
        KEY_SERVER_LIST_JSON: 'server_list_json', KEY_SERVER_CURRENT_ID: 'server_current_id',
        KEY_SERVER_VIEW_ALL_MODE: 'server_view_all_mode', KEY_CLIENT_TOKEN: 'client_token',
        getString: async (_ctx, key, fallback) => state.memory.get(key) ?? fallback,
        putString: async (_ctx, key, value) => {
          state.writes.push(key);
          const failure = state.failures[0]?.key === key ? state.failures.shift() : null;
          if (failure?.kind === 'put') return false;
          if (failure?.kind === 'throw') throw new Error('fixture put');
          state.memory.set(key, value);
          if (state.onPut) await state.onPut();
          if (failure?.kind === 'flush') return false;
          if (failure?.kind === 'flushThrow') throw new Error('fixture flush');
          state.disk = new Map(state.memory);
          return true;
        }, delete: async () => { throw new Error('unexpected delete'); }
      } },
      '../utils/HttpUtil': {}, '../common/Constant': { DOMAIN: 0 },
      './DeviceRegisterService': { DeviceRegisterService: { getInstance: () => ({
        syncKeyForServer: (_ctx, id, url, key) => {
          state.registrations.push({ id, url, key });
          if (state.failRegistration) throw new Error('fixture registration');
          return Promise.resolve(null);
        }
      }) } },
      './EncryptionConfigService': { EncryptionConfigService: { updateDeviceKey: async () => {} } }
    };
    const manager = evaluate('services/ServerManager.ets', mocks).ServerManager.getInstance();
    await manager.load(null);
    manager.addChangeListener((_list, id) => state.events.push(id));
    return manager;
  }
  return { state, manager: await makeManager(), async restart() {
    state.memory = new Map(state.disk); return makeManager();
  } };
}

for (const id of ['b', 'builtin-prod']) {
  test(`切到 ${id} 在保存前仍读旧选择，成功只写选中分区并绑定正确地址注册`, async () => {
    const f = await fixture();
    const before = JSON.stringify(f.manager.getList());
    const disk = new Map(f.state.disk);
    f.state.onPut = async () => {
      assert.equal(f.manager.getCurrentServer().id, 'a');
      assert.equal(f.state.disk.get('server_current_id'), 'a');
      assert.deepEqual(f.state.events, []);
      assert.deepEqual(f.state.registrations, []);
    };
    assert.equal(await f.manager.switchTo(null, id), true);
    assert.equal(f.manager.getCurrentServer().id, id);
    assert.equal(JSON.stringify(f.manager.getList()), before);
    assert.deepEqual(f.state.writes, ['server_current_id']);
    assert.deepEqual(f.state.events, [id]);
    assert.deepEqual(f.state.registrations, [{ id, url: id === 'b' ? 'https://b.invalid' : 'https://builtin.invalid',
      key: id === 'b' ? 'key-b' : 'key-builtin' }]);
    for (const [key, value] of disk) if (key !== 'server_current_id') assert.equal(f.state.disk.get(key), value);
    f.state.onPut = null;
    assert.equal((await f.restart()).getCurrentServer().id, id);
  });
}

for (const kind of ['put', 'flush', 'throw', 'flushThrow']) {
  test(`选中 ID ${kind} 失败保留旧选择与磁盘，无发布和注册，重试可成功`, async () => {
    const f = await fixture();
    const disk = new Map(f.state.disk);
    f.state.failures.push({ key: 'server_current_id', kind });
    assert.equal(await f.manager.switchTo(null, 'b'), false);
    assert.equal(f.manager.getCurrentServer().id, 'a');
    assert.deepEqual(f.state.disk, disk);
    assert.deepEqual(f.state.events, []);
    assert.deepEqual(f.state.registrations, []);
    assert.equal((await f.restart()).getCurrentServer().id, 'a');
    assert.equal(await f.manager.switchTo(null, 'b'), true);
    assert.equal((await f.restart()).getCurrentServer().id, 'b');
  });
}

test('恢复未完成时连当前项也不能假成功，恢复后才允许继续', async () => {
  const f = await fixture();
  f.state.failures.push({ key: 'server_current_id', kind: 'flush' }, { key: 'server_current_id', kind: 'put' });
  assert.equal(await f.manager.switchTo(null, 'b'), false);
  f.state.failures.push({ key: 'server_current_id', kind: 'put' });
  assert.equal(await f.manager.switchTo(null, 'a'), false);
  f.state.failures.push({ key: 'server_current_id', kind: 'put' });
  assert.equal(await f.manager.addServer(null, 'https://new.invalid', '', ''), null);
  assert.equal(f.manager.getCurrentServer().id, 'a');
  assert.deepEqual(f.state.events, []);
  assert.equal(await f.manager.switchTo(null, 'a'), true);
  assert.equal(f.state.disk.get('server_current_id'), 'a');
  assert.deepEqual(f.state.registrations, []);
});

test('同一目标并发切换只提交注册一次，不存在目标不写盘', async () => {
  const f = await fixture();
  assert.deepEqual(await Promise.all([f.manager.switchTo(null, 'b'), f.manager.switchTo(null, 'b')]), [true, true]);
  assert.deepEqual(f.state.writes, ['server_current_id']);
  assert.deepEqual(f.state.events, ['b']);
  assert.equal(f.state.registrations.length, 1);
  assert.equal(await f.manager.switchTo(null, 'missing'), false);
  assert.deepEqual(f.state.writes, ['server_current_id']);
});

test('快速切换按请求顺序提交，最后一次失败时保留上一次已确认目标', async () => {
  const f = await fixture();
  let calls = 0;
  f.state.onPut = async () => {
    if (++calls === 1) f.state.failures.push({ key: 'server_current_id', kind: 'flush' });
  };
  assert.deepEqual(await Promise.all([f.manager.switchTo(null, 'b'), f.manager.switchTo(null, 'builtin-prod')]), [true, false]);
  assert.equal(f.manager.getCurrentServer().id, 'b');
  assert.deepEqual(f.state.events, ['b']);
  assert.equal(f.state.registrations.length, 1);
  f.state.onPut = null;
  assert.equal((await f.restart()).getCurrentServer().id, 'b');
});

test('删除先提交后切换到该目标返回 false，不注册已删服务', async () => {
  const f = await fixture();
  assert.deepEqual(await Promise.all([f.manager.deleteServer(null, 'b'), f.manager.switchTo(null, 'b')]), [true, false]);
  assert.equal(f.state.registrations.length, 0);
  assert.equal(f.manager.getList().some(entry => entry.id === 'b'), false);
  assert.equal((await f.restart()).getCurrentServer().id, 'a');
});

test('切换成功后删除该目标按序回退，不残留已删的选中 ID', async () => {
  const f = await fixture();
  assert.deepEqual(await Promise.all([f.manager.switchTo(null, 'b'), f.manager.deleteServer(null, 'b')]), [true, true]);
  assert.equal(f.manager.getList().some(entry => entry.id === 'b'), false);
  assert.equal(f.manager.getCurrentServer().id, 'builtin-prod');
  assert.equal((await f.restart()).getCurrentServer().id, 'builtin-prod');
});

test('提交后的注册同步抛错不推翻已保存选择，后续配置队列仍可运行', async () => {
  const f = await fixture();
  f.state.failRegistration = true;
  assert.equal(await f.manager.switchTo(null, 'b'), true);
  assert.equal(f.manager.getCurrentServer().id, 'b');
  assert.equal(await f.manager.renameServer(null, 'a', 'renamed-a'), true);
  assert.equal((await f.restart()).getCurrentServer().id, 'b');
});
