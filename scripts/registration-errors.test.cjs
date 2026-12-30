/* 转译真实注册服务与同步入口，验证诊断身份；地址、Token 和 Key 均为虚构值。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.join(__dirname, '../entry/src/main/ets');
const incomplete = 'app.string.devreg_register_incomplete';

/** 新模块隔离静态单例；未声明的外部能力直接拒绝加载。 */
function load(file, mocks, globals = {}) {
  const code = ts.transpileModule(fs.readFileSync(path.join(sourceRoot, file), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const context = { exports: {}, $r: id => ({ id }), require: name => {
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  }, ...globals };
  vm.runInNewContext(code, context);
  return context.exports;
}

/** 模拟注册失败与目标变更，始终通过真实公开方法写入和读取错误。 */
function fixture() {
  const state = { servers: [
    { id: 'a', name: 'a', baseURL: 'https://a.invalid', deviceKey: '', instanceId: '', historyKeys: [] },
    { id: 'b', name: 'b', baseURL: 'https://b.invalid', deviceKey: '', instanceId: '', historyKeys: [] }
  ], postReply: { code: 0, message: 'test-register-connection' },
  getReply: { code: 0, message: 'test-verify-connection' }, postCalls: 0, getCalls: 0,
  postHandler: null, getHandler: null, token: 'test-push-token', saveOK: true, saveThrows: false, finished: 0 };
  const ctx = { resourceManager: { getStringSync: (id, arg) => arg === undefined ? id : `${id}:${arg}` } };
  const hilog = { info() {}, warn() {}, error() {} };
  const manager = { ensureLoaded: async () => {}, getList: () => state.servers,
    updateServerDeviceKey: async (_ctx, id, key) => {
      if (state.saveThrows) throw new Error('test-save');
      if (!state.saveOK) return false;
      const target = state.servers.find(server => server.id === id);
      if (!target) return false;
      target.deviceKey = key;
      return true;
    } };
  const shared = {
    '@kit.PerformanceAnalysisKit': { hilog },
    '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ctx }) } },
    './ServerManager': { ServerManager: { getInstance: () => manager } }
  };
  const serviceModule = load('services/DeviceRegisterService.ets', { ...shared,
    '../config/ApiConfig': { ApiConfig: { REGISTER_PATH: '/register', PLATFORM_HARMONY: 'harmony' } },
    '../utils/HttpUtil': { HttpUtil: {
      post: async (url, req) => { state.postCalls++; return state.postHandler ? state.postHandler(url, req) : state.postReply; },
      get: async url => { state.getCalls++; return state.getHandler ? state.getHandler(url) : state.getReply; }
    } },
    '../utils/PreferencesUtil': { PreferencesUtil: {
      KEY_DEVICE_TOKEN: 'device_token', KEY_DEVICE_KEY: 'device_key',
      getString: async () => state.token, putString: async () => true
    } }, '../common/Constant': { DOMAIN: 0 }
  }, { setTimeout, clearTimeout });
  const service = serviceModule.DeviceRegisterService.getInstance();
  service.setDeviceTokenProvider(async () => '');
  return { state, service, shared, hilog, serviceModule, manager,
    invoke: (key = '', rebind = false) => service.syncKeyForServer(ctx, 'a', state.servers[0].baseURL, key, rebind),
    error: (key = '') => service.getRegistrationError('a', state.servers[0].baseURL, key) };
}

test('无 Key 注册失败能读到具体连接原因，而非通用未完成提示', async () => {
  const f = fixture();
  assert.equal(await f.invoke(), null);
  assert.equal(f.error(), 'test-register-connection');
});

test('已有 Key 验证失败返回具体原因，不转为重置或还原请求', async () => {
  const f = fixture();
  f.state.servers[0].deviceKey = 'existing-test-key';
  assert.equal(await f.invoke('existing-test-key'), null);
  assert.equal(f.error('existing-test-key'), 'test-verify-connection');
  assert.equal(f.state.postCalls, 0);
});

for (const type of ['http', 'token', 'missing-key', 'save-false', 'save-throw']) {
  test(`${type} 失败的真实诊断可以按相同目标读取`, async () => {
    const f = fixture();
    let expected;
    if (type === 'http') {
      f.state.postReply = { code: 503 };
      expected = 'app.string.devreg_register_http_failed:503';
    } else if (type === 'token') {
      f.state.token = '';
      expected = 'app.string.devreg_push_token_failed';
    } else if (type === 'missing-key') {
      f.state.postReply = { code: 200, result: { code: 200, data: {} } };
      expected = 'app.string.devreg_missing_device_id';
    } else {
      f.state.postReply = { code: 200, result: { code: 200, data: { device_key: 'new-test-key' } } };
      f.state.saveOK = false;
      f.state.saveThrows = type === 'save-throw';
      expected = 'app.string.devreg_save_info_failed';
    }
    assert.equal(await f.invoke(), null);
    assert.equal(f.error(), expected);
  });
}

test('不同服务器 ID 即使地址和 Key 相同，也不能读到对方错误', async () => {
  const f = fixture();
  f.state.servers[1].baseURL = f.state.servers[0].baseURL;
  await f.invoke();
  assert.equal(f.error(), 'test-register-connection');
  assert.equal(f.service.getRegistrationError('b', f.state.servers[1].baseURL, ''), incomplete);
});

test('请求 Key 与当前 Key 分别参与隔离，切 Key 后旧错误不能作为新诊断', async () => {
  const f = fixture();
  f.state.servers[0].deviceKey = 'current-test-key';
  await f.invoke('requested-test-key');
  assert.equal(f.error('requested-test-key'), 'test-verify-connection');
  assert.equal(f.error('current-test-key'), incomplete);
  f.state.servers[0].deviceKey = 'changed-test-key';
  assert.equal(f.error('requested-test-key'), incomplete);
});

test('普通同步和手动强制重绑的错误不混用', async () => {
  const f = fixture();
  f.state.servers[0].deviceKey = 'existing-test-key';
  f.state.getReply.message = 'ordinary-test-error';
  await f.invoke('existing-test-key');
  f.state.getReply.message = 'manual-test-error';
  await f.invoke('existing-test-key', true);
  assert.equal(f.error('existing-test-key'), 'ordinary-test-error');
  assert.equal(f.state.getCalls, 2);
});

test('地址变化或目标删除后旧错误不可见，即使查询方仍传旧地址', async () => {
  const f = fixture();
  const oldURL = f.state.servers[0].baseURL;
  await f.invoke();
  f.state.servers[0].baseURL = 'https://changed.invalid';
  assert.equal(f.service.getRegistrationError('a', oldURL, ''), incomplete);
  assert.equal(f.error(), incomplete);
  f.state.postReply.message = 'changed-target-error';
  await f.invoke();
  assert.equal(f.error(), 'changed-target-error');
  f.state.servers.shift();
  assert.equal(f.service.getRegistrationError('a', 'https://changed.invalid', ''), incomplete);
});

test('迟到的旧地址响应不覆盖新地址诊断', async () => {
  const f = fixture();
  const oldURL = f.state.servers[0].baseURL;
  let finishOld;
  f.state.postHandler = url => url === `${oldURL}/register` ? new Promise(resolve => { finishOld = resolve; }) :
    Promise.resolve({ code: 0, message: 'new-address-error' });
  const old = f.invoke();
  // 等真实注册方法完成异步 Token 读取并发出请求。
  for (let tick = 0; !finishOld && tick < 20; tick++) await Promise.resolve();
  assert.equal(typeof finishOld, 'function');
  f.state.servers[0].baseURL = 'https://new.invalid';
  await f.invoke();
  assert.equal(f.error(), 'new-address-error');
  finishOld({ code: 0, message: 'late-old-address-error' });
  await old;
  assert.equal(f.error(), 'new-address-error');
  assert.equal(f.service.getRegistrationError('a', oldURL, ''), incomplete);
});

test('同一目标并发注册仍共享任务并读到同一失败原因', async () => {
  const f = fixture();
  const results = await Promise.all([f.invoke(), f.invoke(), f.invoke()]);
  assert.ok(results.every(value => value === null));
  assert.equal(f.state.postCalls, 1);
  assert.equal(f.error(), 'test-register-connection');
});

test('开始重试清掉同目标旧诊断，成功后不残留旧失败原因', async () => {
  const f = fixture();
  f.state.servers[0].deviceKey = 'existing-test-key';
  await f.invoke('existing-test-key');
  assert.equal(f.error('existing-test-key'), 'test-verify-connection');
  f.state.getReply = { code: 200, result: { code: 200 } };
  const pending = f.invoke('existing-test-key');
  assert.equal(f.error('existing-test-key'), incomplete);
  assert.equal(await pending, 'existing-test-key');
  assert.equal(f.error('existing-test-key'), incomplete);
});

test('完整同步轮次对外保留注册的具体错误并按原规则退避', async () => {
  const f = fixture();
  const storage = new Map();
  const sync = load('services/NotifySyncService.ets', { ...f.shared,
    '../common/Constant': { DOMAIN: 0, KEY_NOTIFY_SYNC_REVISION: 'revision', KEY_NOTIFY_SYNC_FEEDBACK: 'feedback', KEY_NOTIFY_SYNC_PROGRESS: 'progress' },
    '../model/ServerEntry': { ServerEntry: class {
      constructor(id, name, baseURL, isBuiltIn, deviceKey, clientToken) {
        Object.assign(this, { id, name, baseURL, isBuiltIn, deviceKey, clientToken });
      }
    } },
    '../utils/NotifyIdentity': {},
    './AutoCopyService': { AutoCopyService: { beginSyncRound: async () => ({ firstSync: true }),
      finishSyncRound: async () => { f.state.finished++; } } },
    './DecryptedNotificationService': {}, './EncryptedNotificationResendService': {},
    './MessageCacheStore': { MessageCacheStore: { purgeExpired: async () => 0 } },
    './NotifyMessageService': {}, './DeviceRegisterService': f.serviceModule,
    './WatchSyncService': { WatchSyncService: { notifyLocalDataChanged() {} } }
  }, { AppStorage: { get: key => storage.get(key), setOrCreate: (key, value) => storage.set(key, value) },
    setTimeout: () => 1, clearTimeout() {} }).NotifySyncService.getInstance();
  sync.foreground = true;
  sync.schedulePoll = () => {};
  await sync.runRound(false);
  assert.equal(sync.getErrors().get('a'), 'test-register-connection');
  assert.equal(sync.getErrors().get('b'), 'test-register-connection');
  assert.equal(sync.stateFor('a').failures, 1);
  assert.ok(sync.stateFor('a').nextRetryAt > Date.now());
  assert.equal(f.state.finished, 0);
});
