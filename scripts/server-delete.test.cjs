/* 删除服务器回归：执行真实管理器和两个 UI 删除回调，存储、注册与密钥清理均隔离。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');
function read(file) { return fs.readFileSync(path.join(sourceRoot, file), 'utf8'); }

/** 转译被测源码，拒绝未声明依赖，不加载真实系统能力。 */
function evaluate(source, mocks = {}, globals = {}) {
  const code = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const context = { exports: {}, $r: id => ({ id }), require: name => {
    assert.ok(name in mocks, `未声明依赖 ${name}`); return mocks[name];
  }, ...globals };
  vm.runInNewContext(code, context);
  return context.exports;
}

/** put 与 flush 分开；每次成功 flush 写入整个缓存，保留模拟重启能力。 */
async function fixture(current = 'a', customIds = ['a', 'b']) {
  const { ServerEntry } = evaluate(read('model/ServerEntry.ets'));
  const initial = [
    ['server_list_json', JSON.stringify(customIds.map(id => ({ id, name: id, baseURL: `https://${id}.invalid`,
      isBuiltIn: false, deviceKey: `key-${id}`, clientToken: `token-${id}` })))],
    ['server_current_id', current], ['server_builtin_device_keys', '{"builtin-prod":"key-builtin"}'],
    ['server_builtin_client_tokens', '{"builtin-prod":"token-builtin"}'],
    ['server_builtin_names', '{"builtin-prod":"builtin fixture"}'], ['server_deleted_builtin', '[]'],
    ...['builtin-prod', ...customIds].map(id => [`server_history_${id}`,
      JSON.stringify({ instanceId: `instance-${id}`, historyKeys: [`history-${id}`] })])
  ];
  const state = { memory: new Map(initial), disk: new Map(initial), writes: [], failures: [], onPut: null,
    events: 0, registrations: 0, cleared: [], configs: new Map(['builtin-prod', ...customIds].map(id => [id, 'fixture-key'])) };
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
          if (failure?.kind === 'throw') throw new Error('injected put');
          state.memory.set(key, value);
          if (state.onPut) await state.onPut(key);
          if (failure?.kind === 'flush') return false;
          if (failure?.kind === 'flushThrow') throw new Error('injected flush');
          state.disk = new Map(state.memory);
          return true;
        }, delete: async () => { throw new Error('unexpected preference deletion'); }
      } },
      '../utils/HttpUtil': {}, '../common/Constant': { DOMAIN: 0 },
      './DeviceRegisterService': { DeviceRegisterService: { getInstance: () => ({
        syncKeyForServer: async () => { state.registrations++; return null; }
      }) } },
      './EncryptionConfigService': { EncryptionConfigService: { updateDeviceKey: async () => {} } }
    };
    const manager = evaluate(read('services/ServerManager.ets'), mocks).ServerManager.getInstance();
    await manager.load(null);
    manager.addChangeListener(() => { state.events++; });
    return manager;
  }
  return { state, manager: await makeManager(), async restart() {
    state.memory = new Map(state.disk); return makeManager();
  } };
}

function snapshot(manager) {
  return JSON.stringify({ list: manager.getList(), current: manager.getCurrentServer()?.id });
}

for (const [id, current] of [['a', 'a'], ['b', 'a'], ['builtin-prod', 'a'], ['builtin-prod', 'builtin-prod']]) {
  test(`删除 ${id}（当前 ${current}）写盘前保持列表和选中项，成功重启不复现，不丢历史`, async () => {
    const f = await fixture(current);
    const before = snapshot(f.manager);
    const histories = [...f.state.disk].filter(([key]) => key.startsWith('server_history_'));
    f.state.onPut = async () => { assert.equal(snapshot(f.manager), before); assert.equal(f.state.events, 0); };
    assert.equal(await f.manager.deleteServer(null, id), true);
    assert.equal(f.state.events, 1);
    assert.equal(f.manager.getList().some(entry => entry.id === id), false);
    assert.notEqual(f.manager.getCurrentServer().id, id);
    assert.equal(f.state.registrations, 0);
    assert.deepEqual([...f.state.disk].filter(([key]) => key.startsWith('server_history_')), histories);
    assert.equal(f.state.disk.get('server_builtin_names'), '{"builtin-prod":"builtin fixture"}');
    if (id === 'builtin-prod') {
      assert.deepEqual(JSON.parse(f.state.disk.get('server_deleted_builtin')), [id]);
      assert.deepEqual(JSON.parse(f.state.disk.get('server_builtin_device_keys')), {});
      assert.deepEqual(JSON.parse(f.state.disk.get('server_builtin_client_tokens')), {});
    } else {
      assert.deepEqual(JSON.parse(f.state.disk.get('server_deleted_builtin')), []);
      assert.equal(f.state.disk.get('server_builtin_device_keys'), '{"builtin-prod":"key-builtin"}');
    }
    f.state.onPut = null;
    assert.equal(snapshot(await f.restart()), snapshot(f.manager));
  });
}

const failureTargets = [
  ['a', 'a', 'server_list_json'], ['a', 'a', 'server_current_id'],
  ['builtin-prod', 'builtin-prod', 'server_deleted_builtin'],
  ['builtin-prod', 'builtin-prod', 'server_builtin_device_keys'],
  ['builtin-prod', 'builtin-prod', 'server_builtin_client_tokens'],
  ['builtin-prod', 'builtin-prod', 'server_current_id']
];
for (const [id, current, key] of failureTargets) {
  for (const kind of ['put', 'flush', 'throw', 'flushThrow']) {
    test(`删除 ${id} 的 ${key} ${kind} 失败返回 false，恢复原值并允许重试`, async () => {
      const f = await fixture(current);
      const before = snapshot(f.manager);
      const disk = new Map(f.state.disk);
      f.state.failures.push({ key, kind });
      assert.equal(await f.manager.deleteServer(null, id), false);
      assert.equal(snapshot(f.manager), before);
      assert.deepEqual(f.state.disk, disk);
      assert.equal(f.state.events, 0);
      assert.equal(snapshot(await f.restart()), before);
      assert.equal(await f.manager.deleteServer(null, id), true);
      assert.equal((await f.restart()).getList().some(entry => entry.id === id), false);
    });
  }
}

test('恢复失败时不发布删除且门禁阻止后续添加，补试成功后能重新删除', async () => {
  const f = await fixture();
  const before = snapshot(f.manager);
  f.state.failures.push({ key: 'server_list_json', kind: 'flush' }, { key: 'server_list_json', kind: 'put' });
  assert.equal(await f.manager.deleteServer(null, 'a'), false);
  f.state.failures.push({ key: 'server_list_json', kind: 'put' });
  assert.equal(await f.manager.addServer(null, 'https://new.invalid', '', ''), null);
  assert.equal(snapshot(f.manager), before);
  assert.equal(f.state.events, 0);
  assert.equal(await f.manager.deleteServer(null, 'a'), true);
  assert.equal(f.manager.getList().some(entry => entry.baseURL === 'https://new.invalid'), false);
});

test('相同目标并发删除只有一次成功，删除不存在条目不写盘', async () => {
  const f = await fixture();
  assert.deepEqual(await Promise.all([f.manager.deleteServer(null, 'a'), f.manager.deleteServer(null, 'a')]), [true, false]);
  assert.equal(f.state.events, 1);
  const writes = f.state.writes.length;
  assert.equal(await f.manager.deleteServer(null, 'missing'), false);
  assert.equal(f.state.writes.length, writes);
});

test('至少保留一个的检查在队列执行时生效，并发请求不能删到零', async () => {
  const f = await fixture('a', ['a']);
  assert.deepEqual(await Promise.all([f.manager.deleteServer(null, 'a'), f.manager.deleteServer(null, 'builtin-prod')]), [true, false]);
  assert.equal(f.manager.getList().length, 1);
  assert.equal((await f.restart()).getList().length, 1);
});

test('删除与添加、Key 和重命名排队，不复活删除条目或覆盖其它修改', async () => {
  const f = await fixture();
  const [deleted, added, renamed, updated] = await Promise.all([
    f.manager.deleteServer(null, 'a'), f.manager.addServer(null, 'https://new.invalid', '', 'new-token'),
    f.manager.renameServer(null, 'b', 'renamed-b'), f.manager.updateServerDeviceKey(null, 'b', 'updated-key-b')
  ]);
  assert.equal(deleted, true); assert.ok(added); assert.equal(renamed, true); assert.equal(updated, true);
  const restarted = await f.restart();
  assert.equal(restarted.getList().some(entry => entry.id === 'a'), false);
  assert.equal(restarted.getList().find(entry => entry.id === 'b').name, 'renamed-b');
  assert.equal(restarted.getList().find(entry => entry.id === 'b').deviceKey, 'updated-key-b');
  assert.equal(restarted.getCurrentClientToken(), 'new-token');
});

test('删除先完成，后发切换排队执行；已删条目不复活且最终选择持久化', async () => {
  const f = await fixture();
  let release, started;
  const waiting = new Promise(resolve => { started = resolve; });
  const gate = new Promise(resolve => { release = resolve; });
  let first = true;
  f.state.onPut = async () => { if (first) { first = false; started(); await gate; } };
  const deletion = f.manager.deleteServer(null, 'a');
  await waiting;
  const switching = f.manager.switchTo(null, 'b');
  release();
  assert.equal(await deletion, true);
  assert.equal(await switching, true);
  assert.equal(f.manager.getList().length, 2);
  assert.equal(f.manager.getList().some(entry => entry.id === 'a'), false);
  assert.equal(f.manager.getCurrentServer().id, 'b');
  assert.equal((await f.restart()).getCurrentServer().id, 'b');
  assert.equal(await f.manager.switchTo(null, 'a'), false);
  assert.equal(f.manager.getCurrentServer().id, 'b');
});

/** 提取实际删除回调验证 false 不触发密钥清理；不模拟页面布局。 */
function pageHarness(f, notify) {
  const file = notify ? 'views/NotifyView.ets' : 'components/server/ServerList.ets';
  const signature = notify ? '  private async confirmDeleteServer(' : '  private async handleDelete(';
  const source = read(file);
  const start = source.indexOf(signature);
  const end = source.indexOf('\n  private ', start + signature.length);
  assert.ok(start > 0 && end > start);
  const notices = [];
  const { Harness } = evaluate(`class Harness {
    getUIContext() { return {}; }
    async confirmDialog() { return true; }
    async confirmDanger() { return true; }
    findConfiguredServer(id) { return ServerManager.getInstance().getList().find(entry => entry.id === id); }
    ${source.slice(start, end)}
  }
  exports.Harness = Harness;`, {}, {
    ServerManager: { getInstance: () => f.manager },
    EncryptionConfigService: { remove: async (_ctx, id) => { f.state.cleared.push(id); f.state.configs.delete(id); return true; } },
    showToast: (_ctx, resource) => notices.push(resource.id), hilog: { warn() {} }, DOMAIN: 0, TAG: 'fixture'
  });
  const page = new Harness();
  return { notices, async remove() {
    if (notify) await page.confirmDeleteServer(f.manager.getList().find(entry => entry.id === 'a'));
    else await page.handleDelete('a');
  } };
}

for (const notify of [false, true]) {
  test(`${notify ? '通知页' : '服务页'} 真实删除回调保存失败不清理解密配置，重试成功才清理`, async () => {
    const f = await fixture();
    const page = pageHarness(f, notify);
    f.state.failures.push({ key: 'server_list_json', kind: 'flush' });
    await page.remove();
    assert.deepEqual(f.state.cleared, []);
    assert.equal(f.state.configs.has('a'), true);
    assert.equal(f.manager.getList().length, 3);
    assert.equal(page.notices[0], notify ? 'app.string.notify_delete_failed' : 'app.string.srvlist_toast_delete_failed');
    await page.remove();
    assert.deepEqual(f.state.cleared, ['a']);
    assert.equal(f.state.configs.has('a'), false);
    assert.equal(page.notices[1], notify ? 'app.string.notify_deleted' : 'app.string.srvlist_toast_deleted');
  });
}
