/* 执行真实更新服务，以可控 AppGallery Kit 和时钟替身验证复查，不联网或打开应用市场。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/services/AppUpdateService.ets'), 'utf8');
const turn = () => new Promise(setImmediate);
const deferred = () => { let resolve; const promise = new Promise(res => { resolve = res; }); return { promise, resolve }; };

/** 每例在独立 VM 中加载完整服务，私有状态不共享；SDK 只记录调用并返回安排的结果。 */
function fixture() {
  const state = { calls: 0, active: 0, maxActive: 0, replies: [], now: 1800000000000, available: false };
  class Clock extends Date { static now() { return state.now; } }
  const context = { exports: {}, Date: Clock, AppStorage: { setOrCreate: (_key, value) => { state.available = value; } },
    require: name => {
      const mocks = { '@kit.AbilityKit': {}, '@kit.PerformanceAnalysisKit': { hilog: { warn() {} } },
        '../common/Constant': { DOMAIN: 0, KEY_APP_UPDATE_AVAILABLE: 'test-update' },
        '@kit.AppGalleryKit': { updateManager: { UpdateAvailableCode: { LATER_VERSION_EXIST: 1, LATER_VERSION_NOT_EXIST: 2 },
          checkAppUpdate: async () => {
            state.calls++; state.active++; state.maxActive = Math.max(state.maxActive, state.active);
            try {
              const reply = state.replies.length ? await state.replies.shift() : 1;
              if (reply instanceof Error) throw reply;
              return { updateAvailable: reply };
            } finally { state.active--; }
          }
        } } };
      assert.ok(name in mocks, `缺少替身 ${name}`); return mocks[name];
    } };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const service = context.exports.AppUpdateService;
  return { state, service, foreground: async () => { service.onForeground({}); await turn(); },
    manual: () => service.checkManually({}) };
}

for (const failure of [new Error('test-unavailable'), 99]) {
  test(`市场返回复查${failure instanceof Error ? '失败' : '未知'}后，下次前台绕过旧成功节流重试`, async () => {
    const f = fixture(); assert.equal(await f.manual(), 1);
    f.service.markMarketOpened(); f.state.replies.push(failure); await f.foreground();
    assert.equal(f.state.calls, 2); assert.equal(f.state.available, true);
    f.state.replies.push(2); await f.foreground();
    assert.equal(f.state.calls, 3); assert.equal(f.state.available, false);
    await f.foreground(); assert.equal(f.state.calls, 3);
  });
}

test('旧复查成功不消费等待期间新产生的市场复查标记', async () => {
  const f = fixture(); await f.manual();
  const old = deferred(); f.state.replies.push(old.promise);
  f.service.markMarketOpened(); await f.foreground();
  f.service.markMarketOpened(); old.resolve(1); await turn();
  await f.foreground(); assert.equal(f.state.calls, 3);
  await f.foreground(); assert.equal(f.state.calls, 3);
});

test('跳转失败撤销标记后，旧复查失败也不能重新激活强制重试', async () => {
  const f = fixture(); await f.manual();
  const old = deferred(); f.state.replies.push(old.promise);
  f.service.markMarketOpened(); await f.foreground();
  f.service.cancelMarketRecheck(); old.resolve(new Error('old-failure')); await turn();
  await f.foreground(); assert.equal(f.state.calls, 2);
});

test('同一代次的并发前台复查共享SDK请求，成功后恢复节流', async () => {
  const f = fixture(); await f.manual();
  const request = deferred(); f.state.replies.push(request.promise);
  f.service.markMarketOpened(); f.service.onForeground({}); f.service.onForeground({});
  await turn(); assert.equal(f.state.calls, 2); assert.equal(f.state.maxActive, 1);
  request.resolve(2); await turn();
  await f.foreground(); assert.equal(f.state.calls, 2); assert.equal(f.state.available, false);
});

test('市场标记产生前的在途检测不能代替市场返回复查，等待后再查且不并发SDK', async () => {
  const f = fixture(); await f.manual();
  const beforeMarket = deferred(); const afterMarket = deferred();
  f.state.replies.push(beforeMarket.promise, afterMarket.promise);
  const manual = f.manual(); await turn();
  f.service.markMarketOpened(); await f.foreground();
  assert.equal(f.state.calls, 2);
  beforeMarket.resolve(1); await manual; await turn();
  assert.equal(f.state.calls, 3);
  assert.equal(f.state.maxActive, 1);
  afterMarket.resolve(2); await turn();
  await f.foreground(); assert.equal(f.state.calls, 3); assert.equal(f.state.available, false);
});

test('等待旧检测期间撤销市场标记，不再额外发起返回复查', async () => {
  const f = fixture(); await f.manual(); const old = deferred();
  f.state.replies.push(old.promise); const manual = f.manual(); await turn();
  f.service.markMarketOpened(); await f.foreground(); f.service.cancelMarketRecheck();
  old.resolve(1); await manual; await turn();
  assert.equal(f.state.calls, 2); await f.foreground(); assert.equal(f.state.calls, 2);
});

test('普通自动检测仍按成功结果六小时节流，手动检测始终可绕过', async () => {
  const f = fixture(); await f.foreground(); assert.equal(f.state.calls, 1);
  f.state.now += 6 * 60 * 60 * 1000 - 1; await f.foreground(); assert.equal(f.state.calls, 1);
  f.state.now++; await f.foreground(); assert.equal(f.state.calls, 2);
  await f.manual(); assert.equal(f.state.calls, 3);
});

test('首次检测失败没有成功节流，普通下一次前台可重新检测', async () => {
  const f = fixture(); f.state.replies.push(new Error('first-failure'));
  await f.foreground(); assert.equal(f.state.calls, 1);
  await f.foreground(); assert.equal(f.state.calls, 2);
});
