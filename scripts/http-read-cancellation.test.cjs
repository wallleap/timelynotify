/* 转译实际 HTTP 请求封装并注入永不响应的 NetworkKit 替身。 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');

const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/utils/HttpUtil.ets'), 'utf8');
const code = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
}).outputText;

function fixture() {
  let resolveNetwork;
  let rejectNetwork;
  const network = new Promise((resolve, reject) => { resolveNetwork = resolve; rejectNetwork = reject; });
  const errors = [];
  const requests = [];
  let destroyed = 0;
  let timer;
  let cancelled = false;
  let cancelListener;
  const cancellation = {
    isCancelled: () => cancelled,
    subscribe(listener) {
      if (cancelled) listener();
      else cancelListener = listener;
      return () => { cancelListener = undefined; };
    }
  };
  const mocks = {
    '@kit.NetworkKit': { http: {
      RequestMethod: { GET: 'GET', POST: 'POST', DELETE: 'DELETE' },
      createHttp: () => ({
        request(url, options) { requests.push([url, options.method]); return network; },
        destroy() { destroyed++; }
      })
    } },
    '@kit.PerformanceAnalysisKit': { hilog: { warn() {}, error: (...args) => errors.push(args) } },
    '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => null }) } },
    '../common/Constant': { DOMAIN: 0 }
  };
  const sandbox = {
    exports: {}, $r: id => ({ id }),
    require(name) { assert.ok(name in mocks, name); return mocks[name]; },
    setTimeout(callback) { timer = callback; return 1; },
    clearTimeout() { timer = undefined; }
  };
  vm.runInNewContext(code, sandbox);
  const http = sandbox.exports.HttpUtil;
  const url = 'https://fixture.invalid/messages';
  return {
    http, url, cancellation, errors, requests, resolveNetwork, rejectNetwork,
    get: () => http.get(url, undefined, undefined, cancellation),
    expire: () => timer(),
    cancel: () => { cancelled = true; cancelListener?.(); },
    destroyed: () => destroyed,
    hasPendingCleanup: () => timer !== undefined || cancelListener !== undefined
  };
}

test('手动取消立即结束等待读取，忽略后到的成功响应，只释放一次', { timeout: 2000 }, async () => {
  const f = fixture();
  const pending = f.get();
  f.cancel();
  const result = await pending;
  assert.equal(result.cancelled, true);
  assert.equal(result.result, null);
  assert.equal(f.destroyed(), 1);
  assert.equal(f.hasPendingCleanup(), false);
  f.resolveNetwork({ responseCode: 200, result: '{"late":true}' });
  f.cancel();
  await new Promise(setImmediate);
  assert.equal(result.result, null);
  assert.equal(f.destroyed(), 1);
  assert.deepEqual(f.errors, []);
});

test('超时同时发生取消时保持取消语义，后到原生拒绝由原请求接住', async () => {
  const f = fixture();
  const pending = f.get();
  f.expire();
  f.cancel();
  const result = await pending;
  f.rejectNetwork(new Error('late native rejection'));
  await new Promise(setImmediate);
  assert.equal(result.cancelled, true);
  assert.equal(f.destroyed(), 1);
  assert.deepEqual(f.errors, []);
  assert.equal(f.hasPendingCleanup(), false);
});

test('没有手动取消的网络超时维持原诊断及单次释放', async () => {
  const f = fixture();
  const pending = f.get();
  f.expire();
  const result = await pending;
  assert.equal(result.cancelled, false);
  assert.equal(result.networkErrorCode, 2300028);
  assert.equal(f.errors.length, 1);
  assert.equal(f.destroyed(), 1);
  assert.equal(f.hasPendingCleanup(), false);
});

test('取消发生在发请求之前时不启动 GET，也不取消独立的 DELETE', async () => {
  const f = fixture();
  f.cancel();
  assert.equal((await f.get()).cancelled, true);
  assert.deepEqual(f.requests, []);
  assert.equal(f.destroyed(), 0);
  const deletion = f.http.delete(f.url);
  f.resolveNetwork({ responseCode: 204, result: '' });
  assert.equal((await deletion).code, 204);
  assert.deepEqual(f.requests, [[f.url, 'DELETE']]);
  assert.equal(f.destroyed(), 1);
});
