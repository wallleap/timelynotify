/* 使用现有 TypeScript 转译实际服务，隔离验证 Token 重绑，不联网或安装依赖。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const test = require('node:test');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/services/DeviceRegisterService.ets'), 'utf8');
const code = ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
} }).outputText;
const receiptKey = 'device_token_bindings';

/** 所有地址、Token 和 Key 均为虚构测试值；分开模拟 Preferences 内存和磁盘。 */
function fixture() {
  const state = {
    servers: ['A', 'B'].map(id => ({ id, baseURL: `https://${id.toLowerCase()}.invalid`, deviceKey: `key-${id}` })),
    token: 'new-test-token', fetches: 0, posts: [], failed: new Set(), failures: [],
    memory: new Map([['device_token', 'old-test-token']]),
    disk: new Map([['device_token', 'old-test-token']]),
    onPost: null, onFetch: null
  };
  function makeService() {
    const context = {};
    const mocks = {
      '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
      '../config/ApiConfig': { ApiConfig: { REGISTER_PATH: '/register', PLATFORM_HARMONY: 'harmony' } },
      './ServerManager': { ServerManager: { getInstance: () => ({
        ensureLoaded: async () => {}, getList: () => state.servers
      }) } },
      '../utils/HttpUtil': { HttpUtil: { post: async (url, req) => {
        state.posts.push({ url, ...req });
        if (state.onPost) return state.onPost(url, req);
        if (state.failed.has(req.device_key)) return { code: 503, message: 'test-unavailable' };
        return success(req);
      } } },
      '../utils/PreferencesUtil': { PreferencesUtil: {
        KEY_DEVICE_KEY: 'device_key', KEY_DEVICE_TOKEN: 'device_token',
        getString: async (_ctx, key, fallback) => state.memory.get(key) ?? fallback,
        putString: async (_ctx, key, value) => {
          const fail = state.failures[0];
          if (fail?.key === key) state.failures.shift();
          if (fail?.key === key && fail.kind === 'put') return false;
          state.memory.set(key, value);
          if (fail?.key === key && fail.kind === 'flush') return false;
          state.disk.set(key, value);
          return true;
        },
        delete: async (_ctx, key) => { state.memory.delete(key); state.disk.delete(key); }
      } },
      '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => context }) } },
      '../common/Constant': { DOMAIN: 0 }
    };
    const module = { exports: {}, require: name => {
      if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
      return mocks[name];
    }, setTimeout, clearTimeout, $r: id => ({ id }) };
    vm.runInNewContext(code, module);
    const service = module.exports.DeviceRegisterService.getInstance();
    service.setDeviceTokenProvider(async () => {
      state.fetches++;
      return state.onFetch ? state.onFetch() : state.token;
    });
    return service;
  }
  return { state, service: makeService(), restart() {
    state.memory = new Map(state.disk);
    return makeService();
  } };
}

/** 模拟服务端按原 Key 更新绑定，不生成另一个身份。 */
function success(req) {
  return { code: 200, result: { code: 200, data: { device_key: req.device_key } } };
}

test('升级前缓存 Token 相同但没有成功回执，仍为已有服务补绑一次', async () => {
  const f = fixture();
  f.state.token = 'old-test-token';
  assert.equal(await f.service.refreshTokenIfNeeded(), false);
  assert.equal(f.state.posts.length, 2);
  assert.equal(JSON.parse(f.state.disk.get(receiptKey)).length, 2);
  await f.service.refreshTokenIfNeeded();
  assert.equal(f.state.posts.length, 2);
});

test('部分服务器失败后同 Token 继续补试；重启保留成功进度', async () => {
  const f = fixture();
  f.state.failed.add('key-B');
  assert.equal(await f.service.refreshTokenIfNeeded(), true);
  assert.equal(f.state.disk.get('device_token'), f.state.token);
  assert.equal(JSON.parse(f.state.disk.get(receiptKey)).length, 1);
  await f.service.refreshTokenIfNeeded();
  assert.deepEqual(f.state.posts.map(p => p.device_key), ['key-A', 'key-B', 'key-B']);
  f.state.failed.clear();
  await f.restart().refreshTokenIfNeeded();
  assert.deepEqual(f.state.posts.map(p => p.device_key), ['key-A', 'key-B', 'key-B', 'key-B']);
  await f.restart().refreshTokenIfNeeded();
  assert.equal(f.state.posts.length, 4);
});

test('Token 再次改变时每个服务重新确认，使用当前轮次 Token', async () => {
  const f = fixture();
  await f.service.refreshTokenIfNeeded();
  f.state.token = 'another-test-token';
  assert.equal(await f.service.refreshTokenIfNeeded(), true);
  assert.deepEqual(f.state.posts.slice(2).map(p => p.device_token), [f.state.token, f.state.token]);
  assert.ok(JSON.parse(f.state.disk.get(receiptKey)).every(r => r.token === f.state.token));
});

test('并发调用合并整个重绑轮次，下一轮可继续执行', async () => {
  const f = fixture();
  const results = await Promise.all(Array.from({ length: 8 }, () => f.service.refreshTokenIfNeeded()));
  assert.ok(results.every(Boolean));
  assert.equal(f.state.fetches, 1);
  assert.equal(f.state.posts.length, 2);
  await f.service.refreshTokenIfNeeded();
  assert.equal(f.state.fetches, 2);
  assert.equal(f.state.posts.length, 2);
});

for (const field of ['baseURL', 'deviceKey']) {
  test(`请求中 ${field} 改变，旧响应不能确认新目标`, async () => {
    const f = fixture();
    f.state.onPost = async (_url, req) => {
      if (req.device_key === 'key-A') f.state.servers[0][field] = field === 'baseURL' ? 'https://changed.invalid' : 'changed-key';
      return success(req);
    };
    await f.service.refreshTokenIfNeeded();
    assert.ok(JSON.parse(f.state.disk.get(receiptKey)).every(r => r.serverId !== 'A'));
    f.state.onPost = null;
    await f.service.refreshTokenIfNeeded();
    assert.equal(f.state.posts.length, 3);
    assert.equal(f.state.posts[2].url, `${f.state.servers[0].baseURL}/register`);
    assert.equal(f.state.posts[2].device_key, f.state.servers[0].deviceKey);
  });
}

test('本轮尚未发送的服务被删除后不再请求；无 Key 的服务注册后再补绑', async () => {
  const f = fixture();
  f.state.onPost = async (_url, req) => { f.state.servers.pop(); return success(req); };
  await f.service.refreshTokenIfNeeded();
  assert.equal(f.state.posts.length, 1);
  f.state.onPost = null;
  f.state.servers.push({ id: 'C', baseURL: 'https://c.invalid', deviceKey: '' });
  await f.service.refreshTokenIfNeeded();
  assert.equal(f.state.posts.length, 1);
  f.state.servers[1].deviceKey = 'key-C';
  await f.service.refreshTokenIfNeeded();
  assert.equal(f.state.posts.length, 2);
});

for (const response of [
  { code: 503 }, { code: 200, result: { code: 500 } },
  { code: 200, result: { code: 200, data: {} } },
  { code: 200, result: { code: 200, data: { device_key: 'unexpected-key' } } }, 'throw'
]) {
  test(`失败／不匹配响应不能记录成功：${JSON.stringify(response)}`, async () => {
    const f = fixture();
    f.state.onPost = async () => { if (response === 'throw') throw new Error('injected'); return response; };
    await f.service.refreshTokenIfNeeded();
    assert.equal(f.state.disk.has(receiptKey), false);
    f.state.onPost = null;
    await f.service.refreshTokenIfNeeded();
    assert.equal(f.state.posts.length, 4);
  });
}

test('Token 缓存写入失败不重绑，恢复后可以重试', async () => {
  const f = fixture();
  f.state.failures.push({ key: 'device_token', kind: 'put' });
  assert.equal(await f.service.refreshTokenIfNeeded(), false);
  assert.equal(f.state.posts.length, 0);
  await f.service.refreshTokenIfNeeded();
  assert.equal(f.state.posts.length, 2);
});

test('成功回执写盘失败最多重复重绑，不把失败目标确认成功', async () => {
  const f = fixture();
  f.state.failed.add('key-B');
  f.state.failures.push({ key: receiptKey, kind: 'flush' });
  await f.service.refreshTokenIfNeeded();
  assert.equal(f.state.disk.has(receiptKey), false);
  f.state.failed.clear();
  await f.restart().refreshTokenIfNeeded();
  assert.deepEqual(f.state.posts.map(p => p.device_key), ['key-A', 'key-B', 'key-A', 'key-B']);
});

test('空 Token 或获取异常不改缓存与回执，后续调用仍可重试', async () => {
  const f = fixture();
  for (const token of ['', null]) {
    f.state.onFetch = async () => { if (token === null) throw new Error('injected'); return token; };
    assert.equal(await f.service.refreshTokenIfNeeded(), false);
    assert.equal(f.state.posts.length, 0);
    assert.equal(f.state.memory.get('device_token'), 'old-test-token');
  }
  f.state.onFetch = null;
  await f.service.refreshTokenIfNeeded();
  assert.equal(f.state.posts.length, 2);
});

test('回执损坏安全回退为未确认；清除注册信息同时清理回执', async () => {
  for (const invalid of ['null', '{}', '{invalid', '[null,3,{"serverId":5}]']) {
    const f = fixture();
    f.state.memory.set(receiptKey, invalid);
    await f.service.refreshTokenIfNeeded();
    assert.equal(f.state.posts.length, 2);
    await f.service.clearRegistration();
    assert.equal(f.state.disk.has(receiptKey), false);
    assert.equal(f.state.disk.has('device_token'), false);
    await f.restart().refreshTokenIfNeeded();
    assert.equal(f.state.posts.length, 4);
  }
});

test('缓存中途变化时仍发送本轮 Token，而非从缓存重新取值', async () => {
  const f = fixture();
  f.state.onPost = async (_url, req) => {
    f.state.memory.set('device_token', 'unrelated-cache-value');
    return success(req);
  };
  await f.service.refreshTokenIfNeeded();
  assert.ok(f.state.posts.every(p => p.device_token === f.state.token && p.platform === 'harmony'));
});
