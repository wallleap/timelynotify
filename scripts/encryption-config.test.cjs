/* 隔离验证实际 ArkTS 服务；TYPESCRIPT_PATH 指向现有 DevEco/OHPM 的 TypeScript 入口，不安装依赖。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const test = require('node:test');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sourceRoot = path.resolve(__dirname, '../entry/src/main/ets');

/** 每个实例均创建新的服务模块，模拟进程重启并隔离静态队列。 */
function loadModule(file, mocks = {}, globals = {}) {
  const source = fs.readFileSync(path.join(sourceRoot, file), 'utf8');
  const code = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS, experimentalDecorators: true
  } }).outputText;
  const context = { exports: {}, require: name => {
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  }, $r: id => ({ id }), ...globals };
  vm.runInNewContext(code, context);
  return context.exports;
}

const { EncryptionConfig } = loadModule('model/EncryptionConfig.ets');
const oldKey = 'aaaaaaaaaaaaaaaa';
const newKey = 'bbbbbbbbbbbbbbbb';

/** 测试值均为固定虚构 Key；metadata 的内存副本和磁盘副本分别模拟 put/flush。 */
function fixture(existing) {
  const initial = existing || { A: {
    enabled: true, algorithm: 'AES128', mode: 'CBC', padding: 'PKCS7', deviceKey: 'device-a'
  } };
  const state = {
    memory: JSON.stringify(initial), disk: JSON.stringify(initial), keys: new Map([['A:', oldKey]]),
    failures: [], writes: [], removes: [], creates: [], failCreate: false, failRemove: false,
    failLegacy: false, failRead: false, gate: null, beforeFlush: null, counter: 0
  };
  function restart() {
    state.memory = state.disk;
    return service();
  }
  function service() {
    const mocks = {
      '@kit.AbilityKit': {}, '@kit.CryptoArchitectureKit': {},
      '@kit.ArkTS': { util: { TextEncoder: { create: () => ({ encodeInto: value => Buffer.from(value) }) } } },
      '../model/EncryptionConfig': { EncryptionConfig },
      '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({
        resourceManager: { getStringSync: id => id }
      }) }) } },
      '../utils/PreferencesUtil': { PreferencesUtil: {
        getString: async () => state.memory,
        putString: async (_context, _key, value) => {
          state.writes.push(value);
          const failure = state.failures.shift();
          if (failure === 'put') return false;
          state.memory = value;
          if (state.beforeFlush) await state.beforeFlush(value);
          if (failure === 'flush') return false;
          state.disk = value;
          return true;
        }
      } },
      './EncryptionKeyStoreService': { EncryptionKeyStoreService: {
        get: async (id, ref = '') => state.failRead ? null : state.keys.get(`${id}:${ref}`) || '',
        put: async (id, key) => {
          if (state.failLegacy) return false;
          state.keys.set(`${id}:`, key);
          return true;
        },
        create: async (id, key) => {
          if (state.failCreate) return null;
          const ref = `version-${++state.counter}`;
          state.keys.set(`${id}:${ref}`, key);
          state.creates.push(ref);
          if (state.gate) await state.gate;
          return ref;
        },
        remove: async (id, ref = '') => {
          state.removes.push(`${id}:${ref}`);
          if (state.failRemove) return false;
          state.keys.delete(`${id}:${ref}`);
          return true;
        }
      } }
    };
    return loadModule('services/EncryptionConfigService.ets', mocks).EncryptionConfigService;
  }
  const next = new EncryptionConfig();
  Object.assign(next, { enabled: true, key: newKey, mode: 'GCM', padding: 'NoPadding', deviceKey: 'device-a' });
  return { state, next, service: service(), restart };
}

test('真实服务按 UTF-8 字节校验模式、Padding 和中文密钥，不依赖 Previewer 空编码实现', () => {
  // Buffer 使用宿主真实 UTF-8 编码；不模拟 utf8Length 或 validate，覆盖 Previewer 中替身的边界。
  const { service } = fixture();
  const config = new EncryptionConfig();
  Object.assign(config, { enabled: true, algorithm: 'AES128', mode: 'GCM', padding: 'PKCS7', key: '1234567890abcdef' });
  assert.equal(service.utf8Length(config.key), 16);
  assert.equal(service.validate(config), 'app.string.encconf_padding');
  config.padding = 'NoPadding';
  config.key = '密钥1234567890';
  assert.equal(config.key.length, 12);
  assert.equal(service.utf8Length(config.key), 16);
  assert.equal(service.validate(config), '');
  config.key = '密钥123456789';
  assert.equal(service.utf8Length(config.key), 15);
  assert.equal(service.validate(config), 'app.string.encconf_key_bytes');
});

test('新 Key 独立保存；提交元数据之前旧配置及旧 Key 均完整', async () => {
  const f = fixture();
  let observed = false;
  f.state.beforeFlush = async value => {
    const ref = JSON.parse(value).A.keyRef;
    assert.ok(ref);
    assert.equal(f.state.keys.get(`A:${ref}`), newKey);
    assert.equal(f.state.keys.get('A:'), oldKey);
    assert.equal(JSON.parse(f.state.disk).A.mode, 'CBC');
    observed = true;
  };
  assert.equal(await f.service.save(null, 'A', f.next), true);
  assert.equal(observed, true);
  assert.equal(f.state.keys.has('A:'), false);
  f.state.beforeFlush = null;
  const read = await f.restart().get(null, 'A');
  assert.equal(read.key, newKey);
  assert.equal(read.mode, 'GCM');
});

test('Key 创建失败完全保留旧配置', async () => {
  const f = fixture();
  f.state.failCreate = true;
  assert.equal(await f.service.save(null, 'A', f.next), false);
  assert.equal(f.state.writes.length, 0);
  assert.equal((await f.service.get(null, 'A')).key, oldKey);
});

for (const failure of ['put', 'flush']) {
  test(`元数据 ${failure} 失败恢复旧配置，重启仍能读取`, async () => {
    const f = fixture();
    f.state.failures = [failure];
    assert.equal(await f.service.save(null, 'A', f.next), false);
    assert.equal(f.state.keys.get('A:'), oldKey);
    const read = await f.restart().get(null, 'A');
    assert.equal(read.key, oldKey);
    assert.equal(read.mode, 'CBC');
    assert.equal(f.state.keys.size, 1);
  });
}

test('恢复写入也失败时保留两份 Key，后续读取旧快照并阻止新保存', async () => {
  const f = fixture();
  f.state.failures = ['flush', 'put'];
  assert.equal(await f.service.save(null, 'A', f.next), false);
  assert.equal(f.state.keys.size, 2);
  f.state.failures = ['put'];
  assert.equal((await f.service.get(null, 'A')).key, oldKey);
  f.state.failures = ['put'];
  assert.equal(await f.service.save(null, 'A', f.next), false);
  assert.equal(f.state.creates.length, 1);
  assert.equal(await f.service.save(null, 'A', f.next), true);
});

test('失败期间磁盘若保存了新引用，重启也不会出现新模式配旧 Key', async () => {
  const f = fixture();
  f.state.beforeFlush = async value => {
    if (JSON.parse(value).A.keyRef) f.state.disk = value;
  };
  f.state.failures = ['flush', 'put'];
  assert.equal(await f.service.save(null, 'A', f.next), false);
  f.state.beforeFlush = null;
  const read = await f.restart().get(null, 'A');
  assert.equal(read.mode, 'GCM');
  assert.equal(read.key, newKey);
});

test('清除先保存元数据；元数据失败不能删 Key', async () => {
  const f = fixture();
  f.state.failures = ['flush'];
  assert.equal(await f.service.remove(null, 'A'), false);
  assert.equal(f.state.removes.length, 0);
  assert.equal((await f.restart().get(null, 'A')).key, oldKey);
});

test('清除后密钥清理失败只留下无引用资产，不恢复配置', async () => {
  const f = fixture();
  f.state.failRemove = true;
  assert.equal(await f.service.remove(null, 'A'), true);
  assert.equal(JSON.parse(f.state.disk).A, undefined);
  assert.equal((await f.restart().get(null, 'A')).enabled, false);
  assert.equal(f.state.keys.get('A:'), oldKey);
});

test('更换 Key 后旧资产清理失败，新配置仍可重启读取', async () => {
  const f = fixture();
  f.state.failRemove = true;
  assert.equal(await f.service.save(null, 'A', f.next), true);
  assert.equal(f.state.keys.size, 2);
  assert.equal((await f.restart().get(null, 'A')).key, newKey);
});

test('并发保存两个服务器与更新设备 Key 不丢配置；排队输入保持快照', async () => {
  const f = fixture();
  const second = new EncryptionConfig();
  Object.assign(second, f.next, { deviceKey: 'device-b' });
  const savedA = f.service.save(null, 'A', f.next);
  const savedB = f.service.save(null, 'B', second);
  second.key = 'changed-after-enqueue';
  const updated = f.service.updateDeviceKey(null, 'A', 'new-device-a');
  const read = f.service.get(null, 'A');
  assert.equal(await savedA, true);
  assert.equal(await savedB, true);
  await updated;
  assert.equal((await read).deviceKey, 'new-device-a');
  assert.equal((await f.service.get(null, 'B')).key, newKey);
  assert.equal((await f.service.findByDeviceKey(null, 'device-b')).key, newKey);
});

test('并发清除和保存按队列顺序完成；异常不阻塞队列', async () => {
  const f = fixture();
  assert.equal(await f.service.save(null, 'A', f.next), true);
  const removed = f.service.remove(null, 'A');
  const saved = f.service.save(null, 'A', f.next);
  assert.equal(await removed, true);
  assert.equal(await saved, true);
  f.state.beforeFlush = () => { throw new Error('injected'); };
  await assert.rejects(f.service.updateDeviceKey(null, 'A', 'changed'));
  f.state.beforeFlush = null;
  assert.equal((await f.service.get(null, 'A')).key, newKey);
});

test('旧明文迁移失败仍可读取，阻止保存、清除和设备 Key 更新', async () => {
  for (const action of ['save', 'remove', 'updateDeviceKey']) {
    const f = fixture({ A: { enabled: true, key: oldKey, deviceKey: 'device-a' } });
    f.state.failLegacy = true;
    const before = f.state.disk;
    const result = action === 'save' ? await f.service.save(null, 'A', f.next) :
      action === 'remove' ? await f.service.remove(null, 'A') :
        await f.service.updateDeviceKey(null, 'A', 'changed');
    if (action !== 'updateDeviceKey') assert.equal(result, false);
    assert.equal(f.state.disk, before);
    assert.equal(f.state.removes.length, 0);
    assert.equal((await f.service.get(null, 'A')).key, oldKey);
  }
});

test('旧明文清理失败阻止新 Key；恢复后迁移和版本化保存可重启读取', async () => {
  const f = fixture({ A: { enabled: true, key: oldKey, deviceKey: 'device-a' } });
  f.state.failures = ['flush'];
  assert.equal(await f.service.save(null, 'A', f.next), false);
  assert.equal(f.state.creates.length, 0);
  assert.equal(await f.service.save(null, 'A', f.next), true);
  assert.equal(JSON.parse(f.state.disk).A.key, undefined);
  assert.equal((await f.restart().get(null, 'A')).key, newKey);
});

test('旧固定别名可读；相同 Key 仅改模式不重复创建资产', async () => {
  const f = fixture();
  f.next.key = oldKey;
  assert.equal(await f.service.save(null, 'A', f.next), true);
  assert.equal(f.state.creates.length, 0);
  assert.equal((await f.restart().get(null, 'A')).key, oldKey);
});

test('安全存储暂不可读、版本化 Key 缺失或元数据损坏时不覆盖配置', async () => {
  for (const failure of ['read', 'missing', 'json', 'array']) {
    const f = fixture();
    if (failure === 'read') f.state.failRead = true;
    if (failure === 'missing') f.state.memory = f.state.disk = JSON.stringify({ A: { keyRef: 'missing' } });
    if (failure === 'json') f.state.memory = f.state.disk = '{invalid';
    if (failure === 'array') f.state.memory = f.state.disk = '[]';
    const before = f.state.disk;
    assert.equal(await f.service.save(null, 'A', f.next), false);
    assert.equal(f.state.disk, before);
    assert.equal(f.state.creates.length, 0);
  }
});

test('实际 KeyStore 使用独立别名且拒绝覆盖，保留禁止同步和首次解锁策略', async () => {
  const records = new Map();
  const Tag = { ALIAS: 1, RETURN_TYPE: 2, SECRET: 3, ACCESSIBILITY: 4, SYNC_TYPE: 5, CONFLICT_RESOLUTION: 6 };
  const asset = { Tag, ReturnType: { ALL: 1 }, Accessibility: { DEVICE_FIRST_UNLOCKED: 1 },
    SyncType: { NEVER: 0 }, ConflictResolution: { OVERWRITE: 0, THROW_ERROR: 1 },
    add: async attributes => {
      const alias = Buffer.from(attributes.get(Tag.ALIAS)).toString();
      if (records.has(alias) && attributes.get(Tag.CONFLICT_RESOLUTION) === 1) throw { code: 24000003 };
      records.set(alias, attributes);
    },
    query: async query => { const record = records.get(Buffer.from(query.get(Tag.ALIAS)).toString());
      return record ? [record] : []; },
    remove: async query => { records.delete(Buffer.from(query.get(Tag.ALIAS)).toString()); }
  };
  const { EncryptionKeyStoreService: store } = loadModule('services/EncryptionKeyStoreService.ets', {
    '@kit.AssetStoreKit': { asset },
    '@kit.BasicServicesKit': { SuppressWarnings: () => target => target, SuppressWarningsType: { SYSCAP: 1 } },
    '@kit.ArkTS': { util: { generateRandomUUID: () => 'same-uuid',
      TextEncoder: { create: () => ({ encodeInto: value => new Uint8Array(Buffer.from(value)) }) },
      TextDecoder: { create: () => ({ decodeToString: value => Buffer.from(value).toString() }) } } },
    '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
    '../common/Constant': { DOMAIN: 0 }
  }, { canIUse: () => true, Uint8Array });
  assert.equal(await store.put('A', oldKey), true);
  const ref = await store.create('A', newKey);
  assert.equal(ref, 'same-uuid');
  assert.equal(await store.create('A', oldKey), null);
  assert.equal(await store.get('A', ref), newKey);
  assert.equal(await store.get('A'), oldKey);
  for (const record of records.values()) {
    assert.equal(record.get(Tag.SYNC_TYPE), 0);
    assert.equal(record.get(Tag.ACCESSIBILITY), 1);
  }
  await store.remove('A', ref);
  assert.equal(await store.get('A'), oldKey);
});
