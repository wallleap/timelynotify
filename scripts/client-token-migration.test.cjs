/* 使用现有 TypeScript 转译真实管理器；Token 全部为虚构测试值。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');

/** 重建模块实例模拟应用重启，不沿用管理器单例或恢复队列。 */
function load(file, mocks) {
  const code = ts.transpileModule(fs.readFileSync(path.join(sourceRoot, file), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const module = { exports: {}, $r: id => ({ id }), require: name => {
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  } };
  vm.runInNewContext(code, module);
  return module.exports;
}

/** flush 写整份缓存，分别检查新位置确认与旧值清理的先后次序。 */
function fixture({ builtin = false, existing = '', legacy = ' legacy-test-token ', empty = false } = {}) {
  const { ServerEntry } = load('model/ServerEntry.ets', {});
  const id = builtin ? 'builtin-prod' : 'a';
  const partition = builtin ? 'server_builtin_client_tokens' : 'server_list_json';
  const customs = empty ? [] : [
    { id: 'a', name: 'a', baseURL: 'https://a.invalid', isBuiltIn: false,
      deviceKey: 'test-key-a', clientToken: builtin ? '' : existing },
    { id: 'b', name: 'b', baseURL: 'https://b.invalid', isBuiltIn: false,
      deviceKey: 'test-key-b', clientToken: 'other-test-token' }
  ];
  const initial = [
    ['server_list_json', JSON.stringify(customs)], ['server_current_id', id],
    ['server_deleted_builtin', empty ? '["builtin-prod"]' : '[]'],
    ['server_builtin_device_keys', '{"builtin-prod":"test-key-builtin"}'],
    ['server_builtin_client_tokens', JSON.stringify({ 'builtin-prod': builtin ? existing : 'builtin-test-token' })],
    ['client_token', legacy]
  ];
  const state = { memory: new Map(initial), disk: new Map(initial), failures: [], writes: [], deletes: [],
    onPut: null, beforeDelete: null, failDelete: false };
  const context = { resourceManager: { getStringSync: value => value } };
  function makeManager() {
    const prefs = {
      KEY_SERVER_LIST_JSON: 'server_list_json', KEY_SERVER_CURRENT_ID: 'server_current_id',
      KEY_SERVER_VIEW_ALL_MODE: 'server_view_all_mode', KEY_CLIENT_TOKEN: 'client_token',
      getString: async (_ctx, key, fallback) => state.memory.get(key) ?? fallback,
      putString: async (_ctx, key, value) => {
        state.writes.push({ key, value });
        const failure = state.failures[0];
        if (failure?.key === key) state.failures.shift();
        if (failure?.key === key && failure.kind === 'put') return false;
        state.memory.set(key, value);
        if (state.onPut) await state.onPut(key, value);
        if (failure?.key === key && failure.kind === 'flush') return false;
        state.disk = new Map(state.memory);
        return true;
      },
      delete: async (_ctx, key) => {
        state.deletes.push(key);
        if (state.beforeDelete) await state.beforeDelete(key);
        if (state.failDelete) return;
        state.memory.delete(key);
        state.disk = new Map(state.memory);
      }
    };
    const mocks = {
      '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
      '../model/ServerEntry': { ServerEntry },
      '../config/ApiConfig': { ApiConfig: { PROD_BASE_URL: 'https://builtin.invalid' } },
      '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => context }) } },
      '../utils/PreferencesUtil': { PreferencesUtil: prefs },
      '../utils/HttpUtil': {}, '../common/Constant': { DOMAIN: 0 },
      './DeviceRegisterService': {}, './EncryptionConfigService': {}
    };
    return load('services/ServerManager.ets', mocks).ServerManager.getInstance();
  }
  return { state, id, partition, context, manager: makeManager(),
    restart() { state.memory = new Map(state.disk); return makeManager(); } };
}

/** 沿用真实分区结构读取目标，检查 Key 和其它 Token 不被迁移误改。 */
function tokenOnDisk(f) {
  // 内置映射只保存非空项，缺省与空字符串均表示未配置，和实际 load 行为一致。
  return f.id === 'builtin-prod' ? JSON.parse(f.state.disk.get(f.partition))[f.id] ?? '' :
    JSON.parse(f.state.disk.get(f.partition)).find(s => s.id === f.id)?.clientToken;
}

for (const builtin of [false, true]) {
  for (const failure of ['put', 'flush']) {
    test(`${builtin ? '内置' : '自定义'} Token ${failure} 失败保留旧值，重启后重试`, async () => {
      const f = fixture({ builtin });
      f.state.failures.push({ key: f.partition, kind: failure });
      await f.manager.load(f.context);
      assert.equal(f.state.disk.get('client_token'), ' legacy-test-token ');
      assert.equal(f.state.memory.get('client_token'), ' legacy-test-token ');
      assert.equal(f.state.deletes.length, 0);
      assert.equal(f.manager.getCurrentClientToken(), '');
      assert.equal(tokenOnDisk(f), '');
      const restarted = f.restart();
      await restarted.load(f.context);
      assert.equal(restarted.getCurrentClientToken(), 'legacy-test-token');
      assert.equal(tokenOnDisk(f), 'legacy-test-token');
      assert.equal(f.state.disk.has('client_token'), false);
    });
  }

  test(`${builtin ? '内置' : '自定义'} Token 写盘后才改变运行时配置和清理旧值`, async () => {
    const f = fixture({ builtin });
    f.state.onPut = async key => {
      if (key === f.partition) {
        assert.equal(f.manager.getCurrentClientToken(), '');
        assert.equal(tokenOnDisk(f), '');
        assert.equal(f.state.memory.has('client_token'), true);
      }
    };
    f.state.beforeDelete = async () => { assert.equal(tokenOnDisk(f), 'legacy-test-token'); };
    await f.manager.load(f.context);
    assert.equal(f.manager.getCurrentClientToken(), 'legacy-test-token');
    assert.deepEqual(f.state.writes.map(w => w.key), [f.partition]);
    const custom = JSON.parse(f.state.disk.get('server_list_json'));
    assert.equal(custom.find(s => s.id === 'b').clientToken, 'other-test-token');
    assert.equal(custom.find(s => s.id === 'a').deviceKey, 'test-key-a');
    assert.equal(JSON.parse(f.state.disk.get('server_builtin_device_keys'))['builtin-prod'], 'test-key-builtin');
    assert.deepEqual(f.state.deletes, ['client_token']);
  });

  test(`${builtin ? '内置' : '自定义'} 已有独立 Token 优先，不用旧值覆盖`, async () => {
    const f = fixture({ builtin, existing: 'preferred-test-token' });
    await f.manager.load(f.context);
    assert.equal(f.manager.getCurrentClientToken(), 'preferred-test-token');
    assert.equal(tokenOnDisk(f), 'preferred-test-token');
    assert.equal(f.state.writes.length, 0);
    assert.equal(f.state.disk.has('client_token'), false);
  });
}

test('没有当前服务器时保留旧 Token', async () => {
  const f = fixture({ empty: true });
  await f.manager.load(f.context);
  assert.equal(f.manager.getCurrentServer(), null);
  assert.equal(f.state.disk.get('client_token'), ' legacy-test-token ');
  assert.equal(f.state.deletes.length, 0);
});

test('空白旧 Token 不迁移；空白目标 Token 可由有效旧值补齐', async () => {
  const f = fixture({ legacy: '   ' });
  await f.manager.load(f.context);
  assert.equal(f.state.writes.length, 0);
  assert.equal(f.state.deletes.length, 0);
  const blankTarget = fixture({ existing: '   ' });
  await blankTarget.manager.load(blankTarget.context);
  assert.equal(blankTarget.manager.getCurrentClientToken(), 'legacy-test-token');
});

test('恢复写入也失败时旧值仍可保留，重启后仍有迁移源', async () => {
  const f = fixture();
  f.state.failures.push({ key: f.partition, kind: 'flush' }, { key: f.partition, kind: 'put' });
  await f.manager.load(f.context);
  assert.equal(f.state.deletes.length, 0);
  assert.equal(f.state.disk.has('client_token'), true);
  await f.restart().load(f.context);
  assert.equal(tokenOnDisk(f), 'legacy-test-token');
  assert.equal(f.state.disk.has('client_token'), false);
});

test('旧值清理失败后重启不覆盖新配置，可以再次清理', async () => {
  const f = fixture();
  f.state.failDelete = true;
  await f.manager.load(f.context);
  assert.equal(tokenOnDisk(f), 'legacy-test-token');
  assert.equal(f.state.disk.has('client_token'), true);
  const saved = JSON.parse(f.state.disk.get(f.partition));
  saved.find(s => s.id === 'a').clientToken = 'newer-test-token';
  f.state.disk.set(f.partition, JSON.stringify(saved));
  f.state.failDelete = false;
  const writes = f.state.writes.length;
  const restarted = f.restart();
  await restarted.load(f.context);
  assert.equal(restarted.getCurrentClientToken(), 'newer-test-token');
  assert.equal(f.state.writes.length, writes);
  assert.equal(f.state.disk.has('client_token'), false);
});

test('新位置提交后、清理前中断，下次启动沿用已提交配置', async () => {
  const f = fixture();
  f.state.beforeDelete = () => { throw new Error('simulated-process-interruption'); };
  await assert.rejects(f.manager.load(f.context));
  assert.equal(tokenOnDisk(f), 'legacy-test-token');
  assert.equal(f.state.disk.has('client_token'), true);
  f.state.beforeDelete = null;
  const writes = f.state.writes.length;
  await f.restart().load(f.context);
  assert.equal(f.state.writes.length, writes);
  assert.equal(f.state.disk.has('client_token'), false);
});

test('并发初始化只迁移一次，等待初始化者可正常完成', async () => {
  const f = fixture();
  await Promise.all([f.manager.load(f.context), f.manager.load(f.context), f.manager.ensureLoaded()]);
  assert.equal(f.state.writes.length, 1);
  assert.equal(f.state.deletes.length, 1);
  assert.equal(f.manager.getCurrentClientToken(), 'legacy-test-token');
});
