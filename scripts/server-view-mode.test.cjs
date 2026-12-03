/* 显示范围保存回归：真实管理器，Preferences 整份缓存 flush 和注册为隔离替身。 */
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
async function fixture(viewAll = true) {
  const { ServerEntry } = evaluate('model/ServerEntry.ets');
  const initial = [
    ['server_list_json', JSON.stringify(['a', 'b'].map(id => ({ id, name: id, baseURL: `https://${id}.invalid`,
      isBuiltIn: false, deviceKey: `key-${id}`, clientToken: `token-${id}` })))],
    ['server_view_all_mode', String(viewAll)], ['server_current_id', 'a'], ['server_builtin_device_keys', '{"builtin-prod":"key-builtin"}'],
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

for (const initial of [true, false]) {
  test(`范围 ${initial} 保存确认前不发布，成功只写范围分区并可重启恢复`, async () => {
    const f = await fixture(initial);
    const disk = new Map(f.state.disk);
    f.state.onPut = async () => {
      assert.equal(f.manager.getViewAllMode(), initial);
      assert.deepEqual(f.state.events, []);
      assert.equal(f.state.disk.get('server_view_all_mode'), String(initial));
    };
    assert.equal(await f.manager.setViewAllMode(!initial), true);
    assert.equal(f.manager.getViewAllMode(), !initial);
    assert.deepEqual(f.state.writes, ['server_view_all_mode']);
    assert.deepEqual(f.state.events, ['a']);
    assert.deepEqual(f.state.registrations, []);
    for (const [key, value] of disk) if (key !== 'server_view_all_mode') assert.equal(f.state.disk.get(key), value);
    f.state.onPut = null;
    assert.equal((await f.restart()).getViewAllMode(), !initial);
  });
  for (const kind of ['put', 'flush', 'throw', 'flushThrow']) {
    test(`范围 ${initial} 的 ${kind} 失败不发布，恢复旧盘值并允许重试`, async () => {
      const f = await fixture(initial);
      const disk = new Map(f.state.disk);
      f.state.failures.push({ key: 'server_view_all_mode', kind });
      assert.equal(await f.manager.setViewAllMode(!initial), false);
      assert.equal(f.manager.getViewAllMode(), initial);
      assert.deepEqual(f.state.events, []);
      assert.deepEqual(f.state.disk, disk);
      assert.equal((await f.restart()).getViewAllMode(), initial);
      assert.equal(await f.manager.setViewAllMode(!initial), true);
      assert.equal((await f.restart()).getViewAllMode(), !initial);
    });
  }
}

test('恢复失败时相同范围和其它配置也不绕过门禁，补试成功才继续', async () => {
  const f = await fixture();
  f.state.failures.push({ key: 'server_view_all_mode', kind: 'flush' },
    { key: 'server_view_all_mode', kind: 'put' });
  assert.equal(await f.manager.setViewAllMode(false), false);
  f.state.failures.push({ key: 'server_view_all_mode', kind: 'put' });
  assert.equal(await f.manager.setViewAllMode(true), false);
  f.state.failures.push({ key: 'server_view_all_mode', kind: 'put' });
  assert.equal(await f.manager.addServer(null, 'https://new.invalid', '', ''), null);
  assert.deepEqual(f.state.events, []);
  assert.ok(f.state.writes.every(key => key === 'server_view_all_mode'));
  assert.equal(await f.manager.setViewAllMode(true), true);
  assert.equal(f.state.disk.get('server_view_all_mode'), 'true');
  assert.equal(await f.manager.renameServer(null, 'a', 'renamed'), true);
  assert.equal((await f.restart()).getViewAllMode(), true);
});

test('快速范围请求按顺序确认，后一个失败保留前一个成功结果', async () => {
  const f = await fixture();
  let writes = 0;
  f.state.onPut = async () => {
    if (++writes === 1) f.state.failures.push({ key: 'server_view_all_mode', kind: 'flush' });
  };
  assert.deepEqual(await Promise.all([f.manager.setViewAllMode(false), f.manager.setViewAllMode(true)]), [true, false]);
  assert.equal(f.manager.getViewAllMode(), false);
  assert.deepEqual(f.state.events, ['a']);
  f.state.onPut = null;
  assert.equal((await f.restart()).getViewAllMode(), false);
});

test('范围与服务器选择共享队列，不覆写彼此的已确认分区', async () => {
  const f = await fixture();
  assert.deepEqual(await Promise.all([f.manager.setViewAllMode(false), f.manager.switchTo(null, 'b')]), [true, true]);
  assert.deepEqual(f.state.writes, ['server_view_all_mode', 'server_current_id']);
  const restarted = await f.restart();
  assert.equal(restarted.getViewAllMode(), false);
  assert.equal(restarted.getCurrentServer().id, 'b');
});

test('缺省范围沿用全部通知，相同已确认范围不重复写盘或发布', async () => {
  const f = await fixture();
  f.state.disk.delete('server_view_all_mode');
  const manager = await f.restart();
  assert.equal(manager.getViewAllMode(), true);
  assert.equal(await manager.setViewAllMode(true), true);
  assert.deepEqual(f.state.writes, []);
  assert.deepEqual(f.state.events, []);
});
