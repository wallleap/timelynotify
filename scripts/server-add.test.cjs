/* 转译真实管理器及添加弹窗方法，隔离 Preferences 内存/磁盘和设备注册；地址、Token 均虚构。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');
function read(file) { return fs.readFileSync(path.join(sourceRoot, file), 'utf8'); }

/** 每次求值均有独立服务单例，不加载原生模块或访问真实网络。 */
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

/** flush 提交整个缓存，能复现 put 后 flush 失败被后续分区写入带上磁盘的情况。 */
async function fixture() {
  const { ServerEntry } = evaluate(read('model/ServerEntry.ets'));
  const initial = [
    ['server_list_json', JSON.stringify(['a', 'b'].map(id => ({ id, name: id,
      baseURL: `https://${id}.invalid`, isBuiltIn: false, deviceKey: `key-${id}`, clientToken: `token-${id}` })))],
    ['server_current_id', 'a'], ['server_builtin_device_keys', '{"builtin-prod":"key-builtin"}'],
    ['server_builtin_client_tokens', '{"builtin-prod":"token-builtin"}']
  ];
  const state = { memory: new Map(initial), disk: new Map(initial), failures: [], writes: [],
    events: 0, registrations: [], onPut: null };
  async function makeManager() {
    let manager;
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
        }, delete: async () => { throw new Error('unexpected delete'); }
      } },
      '../utils/HttpUtil': {}, '../common/Constant': { DOMAIN: 0 },
      './DeviceRegisterService': { DeviceRegisterService: { getInstance: () => ({
        syncKeyForServer: async (_ctx, id, baseURL, key) => {
          state.registrations.push({ id, baseURL, key,
            token: manager.getList().find(entry => entry.id === id)?.clientToken });
          return null;
        }
      }) } },
      './EncryptionConfigService': { EncryptionConfigService: { updateDeviceKey: async () => {} } }
    };
    manager = evaluate(read('services/ServerManager.ets'), mocks).ServerManager.getInstance();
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
function add(manager) { return manager.addServer(null, ' https://new.invalid/ ', ' New ', ' new-token '); }

test('新增在两个分区确认前保持原内存和事件，注册只能看到已保存 Token', async () => {
  const f = await fixture();
  const before = snapshot(f.manager);
  f.state.onPut = async () => {
    assert.equal(snapshot(f.manager), before);
    assert.equal(f.state.events, 0);
    assert.equal(f.state.registrations.length, 0);
  };
  const entry = await add(f.manager);
  assert.ok(entry);
  assert.equal(entry.baseURL, 'https://new.invalid');
  assert.equal(entry.name, 'New');
  assert.equal(entry.clientToken, 'new-token');
  assert.deepEqual(f.state.writes, ['server_list_json', 'server_current_id']);
  assert.equal(f.state.events, 1);
  assert.deepEqual(f.state.registrations, [{ id: entry.id, baseURL: entry.baseURL, key: '', token: 'new-token' }]);
  f.state.onPut = null;
  assert.equal(snapshot(await f.restart()), snapshot(f.manager));
});

for (const key of ['server_list_json', 'server_current_id']) {
  for (const kind of ['put', 'flush', 'throw', 'flushThrow']) {
    test(`新增 ${key} ${kind} 失败返回空，恢复旧内存和磁盘，无事件和注册，允许重试`, async () => {
      const f = await fixture();
      const before = snapshot(f.manager);
      const disk = new Map(f.state.disk);
      f.state.failures.push({ key, kind });
      assert.equal(await add(f.manager), null);
      assert.equal(snapshot(f.manager), before);
      assert.deepEqual(f.state.disk, disk);
      assert.equal(f.state.events, 0);
      assert.equal(f.state.registrations.length, 0);
      assert.equal(snapshot(await f.restart()), before);
      assert.ok(await add(f.manager));
    });
  }
}

test('恢复也失败时保留原运行时状态并阻止后续保存，恢复成功才允许添加', async () => {
  const f = await fixture();
  const before = snapshot(f.manager);
  f.state.failures.push({ key: 'server_list_json', kind: 'flush' }, { key: 'server_list_json', kind: 'put' });
  assert.equal(await add(f.manager), null);
  f.state.failures.push({ key: 'server_list_json', kind: 'put' });
  assert.equal(await f.manager.addServer(null, 'https://second.invalid', '', ''), null);
  assert.equal(snapshot(f.manager), before);
  assert.equal(f.state.events, 0);
  assert.equal(f.state.registrations.length, 0);
  const saved = await f.manager.addServer(null, 'https://second.invalid', '', '');
  assert.ok(saved);
  assert.equal(f.manager.getList().some(entry => entry.baseURL === 'https://new.invalid'), false);
  assert.equal((await f.restart()).getCurrentServer().id, saved.id);
});

for (const id of ['a', 'b', 'builtin-prod']) {
  const url = id === 'builtin-prod' ? 'https://builtin.invalid' : `https://${id}.invalid`;
  const partition = id === 'builtin-prod' ? 'server_builtin_client_tokens' : 'server_list_json';
  for (const kind of ['put', 'flush']) {
    test(`已有地址 ${id} Token ${kind} 失败不改鉴权或选中项`, async () => {
      const f = await fixture();
      const before = snapshot(f.manager);
      const disk = new Map(f.state.disk);
      f.state.failures.push({ key: partition, kind });
      assert.equal(await f.manager.addServer(null, url, 'ignored-name', 'candidate-token'), null);
      assert.equal(snapshot(f.manager), before);
      assert.deepEqual(f.state.disk, disk);
      assert.equal(f.state.events, 0);
      assert.equal(f.state.registrations.length, 0);
      assert.equal(snapshot(await f.restart()), before);
    });
  }
  test(`已有地址 ${id} 空 Token 不清旧值，名称和 Key 不受影响`, async () => {
    const f = await fixture();
    const before = f.manager.getList().find(entry => entry.id === id);
    const old = JSON.stringify(before);
    const saved = await f.manager.addServer(null, url, 'ignored-name', '   ');
    assert.equal(saved, before);
    assert.equal(JSON.stringify(saved), old);
    assert.equal(f.manager.getList().length, 3);
    assert.equal(f.manager.getCurrentServer().id, id);
    assert.deepEqual(f.state.writes, id === 'a' ? [] : ['server_current_id']);
    assert.equal((await f.restart()).getCurrentServer().id, id);
  });
}

for (const id of ['b', 'builtin-prod']) {
  test(`已有地址 ${id} Token 已写但选中项失败时一起恢复，不提前交付`, async () => {
    const f = await fixture();
    const before = snapshot(f.manager);
    const disk = new Map(f.state.disk);
    f.state.failures.push({ key: 'server_current_id', kind: 'flush' });
    const url = id === 'b' ? 'https://b.invalid' : 'https://builtin.invalid';
    assert.equal(await f.manager.addServer(null, url, '', 'candidate-token'), null);
    assert.equal(snapshot(f.manager), before);
    assert.deepEqual(f.state.disk, disk);
    assert.equal(f.state.events, 0);
    assert.equal(f.state.registrations.length, 0);
    const saved = await f.manager.addServer(null, url, '', 'candidate-token');
    assert.equal(saved.clientToken, 'candidate-token');
    assert.equal((await f.restart()).getCurrentClientToken(), 'candidate-token');
  });
}

test('并发添加相同地址不重复创建，后来的 Token 覆盖；与 Key/重命名队列互不丢配置', async () => {
  const f = await fixture();
  const [first, second] = await Promise.all([
    add(f.manager), f.manager.addServer(null, 'https://new.invalid', 'ignored', 'later-token'),
    f.manager.renameServer(null, 'a', 'renamed-a'),
    f.manager.updateServerDeviceKey(null, 'b', 'new-key-b')
  ]);
  assert.equal(first.id, second.id);
  assert.equal(second.clientToken, 'later-token');
  assert.equal(f.manager.getList().length, 4);
  const restarted = await f.restart();
  assert.equal(restarted.getCurrentClientToken(), 'later-token');
  assert.equal(restarted.getList().find(entry => entry.id === 'a').name, 'renamed-a');
  assert.equal(restarted.getList().find(entry => entry.id === 'b').deviceKey, 'new-key-b');
});

test('添加先完成，后发切换排队执行；新增条目和最终选择均可重启恢复', async () => {
  const f = await fixture();
  let release, started;
  const waiting = new Promise(resolve => { started = resolve; });
  const gate = new Promise(resolve => { release = resolve; });
  let once = true;
  f.state.onPut = async () => { if (once) { once = false; started(); await gate; } };
  const adding = add(f.manager);
  await waiting;
  const switching = f.manager.switchTo(null, 'b');
  release();
  assert.ok(await adding);
  assert.equal(await switching, true);
  assert.equal(f.manager.getCurrentServer().id, 'b');
  assert.equal(f.manager.getList().length, 4);
  const restarted = await f.restart();
  assert.equal(restarted.getCurrentServer().id, 'b');
  assert.equal(restarted.getList().some(entry => entry.baseURL === 'https://new.invalid'), true);
});

/** 提取实际 confirm 方法，UI 壳仅记录提示、关闭与成功回调。 */
function dialogHarness(manager) {
  const source = read('components/server/AddServerDialog.ets');
  const start = source.indexOf('  private async confirm(): Promise<void> {');
  assert.ok(start > 0);
  const notices = [];
  const { Harness } = evaluate(`class Harness {
    constructor() {
      this.inputURL = ' https://new.invalid '; this.inputName = ' New '; this.inputToken = ' token ';
      this.adding = false; this.closed = 0; this.added = 0; this.onAdded = () => { this.added++; };
    }
    close() { this.closed++; }
    getUIContext() { return {}; }
    ${source.slice(start, source.lastIndexOf('\n}'))}
  }
  exports.Harness = Harness;`, {}, {
    ServerManager: { getInstance: () => manager },
    showToast: (_ctx, resource) => notices.push(typeof resource === 'string' ? resource : resource.id),
    hilog: { warn() {} }, DOMAIN: 0, TAG: 'fixture'
  });
  return { dialog: new Harness(), notices };
}

for (const failure of ['validation-message', 'validation-throw', 'save-null', 'save-throw']) {
  test(`添加弹窗 ${failure} 保留表单、释放忙状态且可重试`, async () => {
    let fail = true;
    const manager = {
      validateAndPing: async () => {
        if (fail && failure === 'validation-throw') throw new Error('fixture');
        return fail && failure === 'validation-message' ? 'validation fixture' : '';
      },
      addServer: async () => {
        if (fail && failure === 'save-throw') throw new Error('fixture');
        return fail && failure === 'save-null' ? null : { id: 'saved' };
      }
    };
    const { dialog, notices } = dialogHarness(manager);
    await dialog.confirm();
    assert.equal(dialog.adding, false);
    assert.equal(dialog.closed, 0);
    assert.equal(dialog.added, 0);
    assert.equal(dialog.inputToken, ' token ');
    assert.equal(notices[0], failure === 'validation-message' ? 'validation fixture' : 'app.string.srvadd_toast_add_failed');
    fail = false;
    await dialog.confirm();
    assert.equal(dialog.closed, 1);
    assert.equal(dialog.added, 1);
  });
}

test('弹窗重复确认只发起一次，校验等待期间使用原输入快照', async () => {
  let release, calls = 0, savedArgs;
  const manager = {
    validateAndPing: () => { calls++; return new Promise(resolve => { release = resolve; }); },
    addServer: async (...args) => { savedArgs = args; return { id: 'saved' }; }
  };
  const { dialog } = dialogHarness(manager);
  const pending = dialog.confirm();
  await dialog.confirm();
  dialog.inputURL = 'https://changed.invalid'; dialog.inputName = 'changed'; dialog.inputToken = 'changed';
  release(''); await pending;
  assert.equal(calls, 1);
  assert.deepEqual(savedArgs, [null, 'https://new.invalid', 'New', 'token']);
  assert.equal(dialog.adding, false);
  assert.equal(dialog.closed, 1);
  assert.equal(dialog.added, 1);
});
