/* 执行真实弹窗控制方法；管理器为可控异步替身，不加载 ArkUI 或修改服务器配置。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');

/** 一次性提取生命周期、选择及关闭方法，保留实际代次与忙状态分支。 */
function fixture({ viewAll = true, save = async () => true } = {}) {
  const source = fs.readFileSync(path.resolve(__dirname,
    '../entry/src/main/ets/components/notify/ServerSwitchDialog.ets'), 'utf8');
  const start = source.indexOf('  aboutToAppear(): void {');
  const end = source.indexOf('  private dialogHeight(): number {', start);
  assert.ok(start > 0 && end > start);
  const state = { currentId: 'a', viewAll, calls: [], ranges: [], closed: 0, notices: [], closeThrows: false,
    listeners: new Set(), servers: [{ id: 'a', baseURL: 'https://a.invalid' }, { id: 'b', baseURL: 'https://b.invalid' }] };
  const manager = {
    getList: () => state.servers.slice(), getCurrentServer: () => state.servers.find(s => s.id === state.currentId),
    getViewAllMode: () => state.viewAll,
    setViewAllMode: value => { state.viewAll = value; state.ranges.push(value); manager.emit(); },
    addChangeListener: fn => state.listeners.add(fn), removeChangeListener: fn => state.listeners.delete(fn),
    emit: () => { for (const listener of state.listeners) listener(state.servers, state.currentId); },
    switchTo: async (_ctx, id) => {
      state.calls.push(id);
      const saved = await save(id);
      if (saved) { state.currentId = id; manager.emit(); }
      return saved;
    }
  };
  const code = ts.transpileModule(`class Harness {
    constructor() {
      this.serverList = []; this.currentId = ''; this.viewAll = true; this.switching = false;
      this.dialogActive = false; this.selectionGeneration = 0; this.onChange = null;
      this.controller = { close: () => { state.closed++; if (state.closeThrows) throw new Error('close fixture'); } };
    }
    getUIContext() { return {}; }
    ${source.slice(start, end)}
  }
  exports.Harness = Harness;`, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const context = { exports: {}, state, ServerManager: { getInstance: () => manager }, $r: id => ({ id }),
    showToast: (_ctx, resource) => state.notices.push(resource.id) };
  vm.runInNewContext(code, context);
  const dialog = new context.exports.Harness();
  dialog.aboutToAppear();
  return { dialog, state, manager, server: state.servers[1] };
}

/** 可控完成点用于复现等待、关闭与重新打开后的乱序结果。 */
function deferred() {
  let resolve, reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

for (const viewAll of [true, false]) {
  for (const outcome of ['false', 'throw']) {
    test(`${viewAll ? '全部' : '单服务'} 视图切换 ${outcome} 保留范围和弹窗，释放忙状态后能重试`, async () => {
      let fail = true;
      const f = fixture({ viewAll, save: async () => {
        if (fail && outcome === 'throw') throw new Error('private fixture error');
        return !fail;
      } });
      await f.dialog.selectServer(f.server);
      assert.equal(f.state.currentId, 'a');
      assert.equal(f.state.viewAll, viewAll);
      assert.deepEqual(f.state.ranges, []);
      assert.equal(f.state.closed, 0);
      assert.equal(f.dialog.switching, false);
      assert.deepEqual(f.state.notices, ['app.string.notify_operation_failed']);
      fail = false;
      await f.dialog.selectServer(f.server);
      assert.equal(f.state.currentId, 'b');
      assert.equal(f.state.viewAll, false);
      assert.equal(f.state.closed, 1);
      assert.equal(f.dialog.switching, false);
    });
  }
}

test('完成前不改变范围或关窗，连点其它服务和全部选项不发起第二次操作', async () => {
  const done = deferred();
  const f = fixture({ save: () => done.promise });
  const pending = f.dialog.selectServer(f.server);
  assert.equal(f.dialog.switching, true);
  await f.dialog.selectServer(f.state.servers[0]);
  f.dialog.selectAll();
  assert.deepEqual(f.state.calls, ['b']);
  assert.deepEqual(f.state.ranges, []);
  assert.equal(f.state.closed, 0);
  assert.equal(f.state.currentId, 'a');
  done.resolve(true); await pending;
  assert.deepEqual(f.state.ranges, [false]);
  assert.equal(f.state.closed, 1);
});

test('聚合视图选择同一个当前服务也等待管理器确认，失败不提前切范围', async () => {
  const f = fixture({ save: async () => false });
  await f.dialog.selectServer(f.state.servers[0]);
  assert.deepEqual(f.state.calls, ['a']);
  assert.equal(f.state.viewAll, true);
  assert.equal(f.state.closed, 0);
  assert.equal(f.dialog.switching, false);
});

for (const result of ['success', 'failure', 'throw']) {
  test(`等待中手动关闭，迟到 ${result} 不改显示范围、不提示或再次关窗`, async () => {
    const done = deferred();
    const f = fixture({ save: () => done.promise });
    const pending = f.dialog.selectServer(f.server);
    f.dialog.close();
    f.dialog.aboutToDisappear();
    if (result === 'throw') done.reject(new Error('private fixture error'));
    else done.resolve(result === 'success');
    await pending;
    assert.deepEqual(f.state.ranges, []);
    assert.deepEqual(f.state.notices, []);
    assert.equal(f.state.closed, 1);
    assert.equal(f.state.listeners.size, 0);
    assert.equal(f.dialog.dialogActive, false);
    // 这里只废弃 UI 后续动作，管理器已受理的成功保存不会被伪装成可取消。
    assert.equal(f.state.currentId, result === 'success' ? 'b' : 'a');
  });
}

test('离场后重新打开，旧 finally 不能清除新请求忙状态或关闭新弹窗', async () => {
  const first = deferred(); const second = deferred();
  let calls = 0;
  const f = fixture({ save: () => (++calls === 1 ? first.promise : second.promise) });
  const old = f.dialog.selectServer(f.server);
  f.dialog.aboutToDisappear();
  f.dialog.aboutToAppear();
  const current = f.dialog.selectServer(f.server);
  first.resolve(false); await old;
  assert.equal(f.dialog.switching, true);
  assert.equal(f.state.closed, 0);
  assert.deepEqual(f.state.notices, []);
  second.resolve(true); await current;
  assert.equal(f.dialog.switching, false);
  assert.equal(f.state.closed, 1);
});

test('保存虽返回成功但当前目标已变化，不替其它目标关闭聚合或弹窗', async () => {
  const f = fixture();
  f.manager.switchTo = async () => true;
  await f.dialog.selectServer(f.server);
  assert.equal(f.state.currentId, 'a');
  assert.equal(f.state.viewAll, true);
  assert.equal(f.state.closed, 0);
  assert.deepEqual(f.state.notices, ['app.string.notify_operation_failed']);
});

test('关闭控制器抛错时保留可操作状态，仍能再次选择', async () => {
  const f = fixture();
  f.state.closeThrows = true;
  f.dialog.close();
  assert.equal(f.dialog.dialogActive, true);
  assert.equal(f.dialog.switching, false);
  f.state.closeThrows = false;
  await f.dialog.selectServer(f.server);
  assert.equal(f.state.closed, 2);
});

test('全部通知保持原行为，无待处理请求时切范围并关闭', () => {
  const f = fixture({ viewAll: false });
  f.dialog.selectAll();
  assert.deepEqual(f.state.ranges, [true]);
  assert.equal(f.state.closed, 1);
  assert.deepEqual(f.state.calls, []);
});
