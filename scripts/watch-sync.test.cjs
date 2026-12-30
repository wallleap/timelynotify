/* 执行真实协议、格式化和手机快照构造代码；原生 Wear Engine 与文件系统使用隔离替身。 */
const fs = require('node:fs');
const crypto = require('node:crypto');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const { TextDecoder: NodeTextDecoder } = require('node:util');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');

const root = path.join(__dirname, '..');
const arkit = {
  util: {
    Base64Helper: class {
      encodeToStringSync(value) { return Buffer.from(value).toString('base64'); }
      decodeSync(value) { return new Uint8Array(Buffer.from(value, 'base64')); }
    },
    TextEncoder: { create: () => ({ encodeInto: value => new Uint8Array(Buffer.from(value, 'utf8')) }) },
    TextDecoder: { create: () => ({ decodeToString: value => new NodeTextDecoder('utf-8', { fatal: true }).decode(value) }) },
    generateRandomUUID: (() => {
      let next = 0;
      return () => `00000000-0000-4000-8000-${String(++next).padStart(12, '0')}`;
    })()
  }
};

function evaluate(file, mocks = {}, globals = {}) {
  const source = fs.readFileSync(file, 'utf8');
  const context = {
    exports: {},
    require(name) {
      if (!(name in mocks)) throw new Error(`missing mock ${name}`);
      return mocks[name];
    },
    console,
    Uint8Array,
    setTimeout,
    clearTimeout,
    setInterval,
    clearInterval,
    ...globals
  };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020,
    module: ts.ModuleKind.CommonJS
  } }).outputText, context, { filename: file });
  return context.exports;
}

const protocolPath = name => path.join(root, name, 'src/main/ets/services/WatchSyncProtocol.ets');
const protocolMocks = { '@kit.ArkTS': arkit };

test('手机与手表协议源码完全一致，信封和快照往返保留数据', () => {
  assert.equal(fs.readFileSync(protocolPath('entry'), 'utf8'), fs.readFileSync(protocolPath('wearable'), 'utf8'));
  const p = evaluate(protocolPath('entry'), protocolMocks);
  const snapshot = new p.WatchSnapshot();
  snapshot.snapshotId = 'snapshot-1';
  snapshot.generatedAt = 123456;
  const message = new p.WatchMessage();
  Object.assign(message, {
    id: 'm1', sourceId: 's1', sourceName: 'CI', title: '构建完成', subtitle: 'main', body: '第一行\n第二行',
    timestamp: 123000, expiresAt: 9999999999999, isEncrypted: false, hasVerificationCode: true,
    verificationCode: '826391', bodyTruncated: false
  });
  snapshot.messages.push(message);
  const restored = p.WatchSnapshot.fromRaw(JSON.parse(JSON.stringify(snapshot)));
  assert.equal(restored.messages.length, 1);
  assert.equal(restored.messages[0].body, '第一行\n第二行');
  assert.equal(restored.messages[0].verificationCode, '826391');
  const packet = p.decodeWatchPacket(p.encodeWatchPacket({ v: 1, kind: 'request', id: 'r1' }));
  assert.deepEqual({ ...packet }, { v: 1, kind: 'request', id: 'r1', index: -1, total: -1, data: '', sha: '', count: -1 });
  assert.equal(p.decodeWatchPacket(new Uint8Array(Buffer.from('{"v":2,"kind":"request"}'))), null);
  assert.equal(p.decodeWatchPacket(new Uint8Array([0xff, 0xff])), null);
  assert.equal(p.watchSourceId('device-key'), 'src-10f8e1b1a4627a7c');
  assert.equal(p.watchSourceId('watch-device-key'), 'src-8998c7b72e72fabf');
  assert.equal(p.watchSourceId('手表设备Key'), 'src-e992f194a8c7360b');
  const provision = new p.WatchProvisioning();
  const entry = new p.WatchProvisionEntry();
  Object.assign(entry, {
    baseURL: ' https://notify.example.invalid/ ', deviceKey: 'device-key', sourceName: '  CI  通知 '
  });
  provision.entries.push(p.WatchProvisionEntry.fromRaw(entry));
  provision.defaultEntry = p.WatchProvisionEntry.fromRaw(entry);
  provision.defaultRegistrationState = p.WATCH_DEFAULT_REGISTRATION_REGISTERED;
  const restoredProvision = p.WatchProvisioning.fromRaw(JSON.parse(JSON.stringify(provision)));
  assert.equal(restoredProvision.entries[0].baseURL, 'https://notify.example.invalid');
  assert.equal(restoredProvision.entries[0].sourceName, 'CI 通知');
  assert.equal(restoredProvision.entries[0].sourceId(), 'src-10f8e1b1a4627a7c');
  assert.equal(restoredProvision.defaultRegistrationState, p.WATCH_DEFAULT_REGISTRATION_REGISTERED);
  assert.equal(restoredProvision.defaultEntry.deviceKey, 'device-key');
  const legacy = p.WatchProvisioning.fromRaw({ version: 1, entries: [{
    baseURL: 'https://notify.example.invalid', deviceKey: 'legacy-key'
  }] });
  assert.equal(legacy.defaultRegistrationState, p.WATCH_DEFAULT_REGISTRATION_SKIPPED);
  assert.equal(p.WatchProvisioning.fromRaw({ version: 1, entries: [] }).defaultRegistrationState,
    p.WATCH_DEFAULT_REGISTRATION_SKIPPED);
  assert.equal(p.WatchProvisioning.fromRaw({ version: 1, entries: [],
    defaultRegistrationState: 'unknown' }), null);
  assert.equal(p.WatchProvisioning.fromRaw({ version: 1, entries: [],
    defaultRegistrationState: p.WATCH_DEFAULT_REGISTRATION_REGISTERED }), null);
  assert.equal(p.WatchProvisioning.fromRaw({ version: 1, entries: [{ baseURL: 'file:///x', deviceKey: 'k' }] }), null);
  assert.equal(p.WatchProvisionEntry.fromRaw({ baseURL: 'https://x.invalid', deviceKey: '' }), null);
});

test('分包不拆代理对，每个协议包 UTF-8 均小于 4096 字节并可无损重组', () => {
  const p = evaluate(protocolPath('entry'), protocolMocks);
  const payload = JSON.stringify({ text: '中文😀e\u0301'.repeat(430) + '尾' });
  const chunks = p.splitWatchPayload(payload);
  assert.ok(chunks.length > 1);
  assert.equal(chunks.join(''), payload);
  for (let index = 0; index < chunks.length; index++) {
    assert.equal(chunks[index].isWellFormed(), true);
    const bytes = p.encodeWatchPacket({
      v: 1, kind: 'chunk', id: '00000000-0000-4000-8000-000000000001', index,
      total: chunks.length, data: chunks[index]
    });
    assert.ok(bytes.length < 4096, `packet ${index} is ${bytes.length} bytes`);
  }
  assert.equal(p.removeLoneSurrogates('a\uD83D\uDE00b\uD800c\uDC00'), 'a😀bc');
  assert.equal(p.watchHash('same'), p.watchHash('same'));
  assert.notEqual(p.watchHash('same'), p.watchHash('other'));
});

test('独立推送点击复用手机快照消息 ID，加密推送只生成无敏感信息的占位', () => {
  const protocol = evaluate(protocolPath('wearable'), protocolMocks);
  const formatter = evaluate(path.join(root, 'wearable/src/main/ets/utils/WatchContentFormatter.ets'));
  const payload = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchPushPayload.ets'), {
    './WatchSyncProtocol': protocol,
    '../utils/WatchContentFormatter': formatter
  });
  const labels = Object.assign(new payload.WatchPushLabels(), {
    defaultSource: 'TimelyNotify', encryptedSource: '加密通知', encryptedTitle: '加密通知',
    encryptedNote: '请在手机上查看'
  });
  const sourceId = protocol.watchSourceId('watch-device-key');
  const normal = payload.parseWatchPushClick({
    tn_source_id: sourceId, tn_message_id: '42', tn_action: 'alert', tn_title: '  构建完成 ',
    tn_md: '# 构建完成\n\n- **通过**\n- [日志](https://example.invalid/log)'
  }, 'CI 来源', labels, 123456);
  assert.equal(normal.action, 'alert');
  assert.equal(normal.message.id, protocol.watchMessageId(sourceId, '42'));
  assert.equal(normal.message.sourceId, sourceId);
  assert.equal(normal.message.sourceName, 'CI 来源');
  assert.equal(normal.message.title, '构建完成');
  assert.match(normal.message.body, /• 通过/);
  assert.match(normal.message.body, /日志（https:\/\/example\.invalid\/log）/);
  assert.equal(normal.message.directDelivery, true);
  assert.equal(normal.message.timestamp, 123456);

  const encrypted = payload.parseWatchPushClick({
    tn_source_id: sourceId, tn_message_id: '43', tn_action: 'none',
    tn_ct: 'private-cipher-fixture', tn_iv: 'private-iv', tn_title: '不应出现的标题',
    tn_body: '不应出现的正文'
  }, 'CI 来源', labels, 654321);
  assert.equal(encrypted.action, 'none');
  assert.equal(encrypted.message.id, protocol.watchMessageId(sourceId, '43'));
  assert.equal(encrypted.message.sourceId, 'encrypted');
  assert.equal(encrypted.message.sourceName, '加密通知');
  assert.equal(encrypted.message.title, '加密通知');
  assert.equal(encrypted.message.body, '');
  assert.equal(encrypted.message.isEncrypted, true);
  assert.equal(encrypted.message.readable, false);
  assert.equal(encrypted.message.directDelivery, true);
  const serialized = JSON.stringify(encrypted);
  for (const secret of ['private-cipher-fixture', 'private-iv', '不应出现的标题', '不应出现的正文', 'CI 来源']) {
    assert.equal(serialized.includes(secret), false, `leaked ${secret}`);
  }
});

test('Markdown 转纯文本、验证码分组与安全截断保留可读内容', () => {
  const formatter = evaluate(path.join(root, 'entry/src/main/ets/services/WatchContentFormatter.ets'));
  const text = formatter.markdownToWatchText(
    '# 标题\n\n- 第一项\n- **第二项**\n\n[详情](https://example.invalid/a)\n\n```ts\nconst n = 1;\n```\n\n> 引用'
  );
  assert.match(text, /^标题/);
  assert.match(text, /• 第一项/);
  assert.match(text, /• 第二项/);
  assert.match(text, /详情（https:\/\/example\.invalid\/a）/);
  assert.match(text, /const n = 1;/);
  assert.doesNotMatch(text, /\*|```|^#/m);
  assert.equal(formatter.truncateWatchText('a😀b', 2), 'a…');
  assert.equal(formatter.truncateWatchText('短文本', 10), '短文本');
  const watchFormat = evaluate(path.join(root, 'wearable/src/main/ets/utils/WatchFormat.ets'), {
    '../services/WatchSyncProtocol': { WatchMessage: class WatchMessage {} }
  });
  assert.equal(watchFormat.formatVerificationCode('826391'), '826 391');
  assert.equal(watchFormat.formatVerificationCode('A8B9C0'), 'A8B9C0');
  const message = { title: '', subtitle: '', body: '\n  正文首行  \n第二行' };
  assert.equal(watchFormat.watchMessageTitle(message), '正文首行');
});

// 资产服务用内存替身，AES-GCM 用 Node 原生实现对照 ArkTS 的 IV、AAD、标签和密钥生命周期。
function cacheFixture() {
  const secrets = new Map();
  const state = { failRename: false, shortWrite: false, locked: false };
  const aliasOf = attrs => Buffer.from(attrs.get(1)).toString('utf8');
  const asset = {
    Tag: { ALIAS: 1, RETURN_TYPE: 2, SECRET: 3, SYNC_TYPE: 4, ACCESSIBILITY: 5, CONFLICT_RESOLUTION: 6 },
    ErrorCode: { NOT_FOUND: 24000002 }, ReturnType: { ALL: 1 }, SyncType: { NEVER: 0 },
    Accessibility: { DEVICE_UNLOCKED: 2 }, ConflictResolution: { THROW_ERROR: 1 },
    querySync(query) {
      const alias = aliasOf(query);
      if (!secrets.has(alias)) throw Object.assign(new Error('missing'), { code: 24000002 });
      return [new Map([[3, secrets.get(alias).slice()]])];
    },
    addSync(attrs) {
      assert.equal(attrs.get(4), 0);
      assert.equal(attrs.get(5), 2);
      const alias = aliasOf(attrs);
      assert.equal(secrets.has(alias), false);
      secrets.set(alias, attrs.get(3).slice());
    },
    removeSync(attrs) { secrets.delete(aliasOf(attrs)); }
  };
  const cryptoFramework = {
    createRandom: () => ({ generateRandomSync: n => ({ data: new Uint8Array(crypto.randomBytes(n)) }) }),
    createSymKeyGenerator: () => ({
      convertKeySync: ({ data }) => ({ key: Buffer.from(data), clearMem() { this.key.fill(0); } })
    }),
    CryptoMode: { ENCRYPT_MODE: 1, DECRYPT_MODE: 2 },
    createCipher(name) {
      assert.equal(name, 'AES256|GCM');
      return {
        initSync(mode, { key }, params) {
          this.encrypt = mode === 1;
          this.c = (this.encrypt ? crypto.createCipheriv : crypto.createDecipheriv)('aes-256-gcm', key, params.iv.data);
          this.c.setAAD(params.aad.data);
          if (!this.encrypt) this.c.setAuthTag(params.authTag.data);
        },
        doFinalSync({ data }) {
          const body = Buffer.concat([this.c.update(data), this.c.final()]);
          return { data: this.encrypt ? Buffer.concat([body, this.c.getAuthTag()]) : body };
        }
      };
    }
  };
  const cipher = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchCacheCipher.ets'), {
    '@kit.ArkTS': arkit, '@kit.AssetStoreKit': { asset }, '@kit.CryptoArchitectureKit': { cryptoFramework }
  }, { canIUse: () => !state.locked }).WatchCacheCipher;
  const p = evaluate(protocolPath('wearable'), protocolMocks);
  const files = new Map();
  const mockFs = {
    OpenMode: { READ_WRITE: 2, CREATE: 64, TRUNC: 512 },
    accessSync: target => files.has(target),
    openSync: target => ({ fd: target }),
    writeSync(target, value) {
      files.set(target, value);
      return state.shortWrite ? 1 : Buffer.byteLength(value);
    },
    closeSync: () => {},
    readTextSync: target => files.get(target),
    renameSync: (from, to) => {
      if (state.failRename) throw new Error('rename fixture');
      files.set(to, files.get(from));
      files.delete(from);
    },
    unlinkSync: target => { files.delete(target); }
  };
  const cache = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchCacheStore.ets'), {
    '@kit.CoreFileKit': { fileIo: mockFs },
    '@kit.ArkTS': arkit,
    './WatchCacheCipher': { WatchCacheCipher: cipher },
    '@kit.AbilityKit': { common: {} },
    './WatchSyncProtocol': p
  }).WatchCacheStore;
  cache.initialize({ filesDir: '/watch' });
  const provisionStore = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchProvisionStore.ets'), {
    '@kit.CoreFileKit': { fileIo: mockFs },
    '@kit.ArkTS': arkit,
    '@kit.AbilityKit': { common: {} },
    './WatchCacheCipher': { WatchCacheCipher: cipher },
    './WatchSyncProtocol': p
  }).WatchProvisionStore;
  provisionStore.initialize({ filesDir: '/watch' });
  return { cache, provisionStore, files, state, cipher, p, asset };
}

test('缓存写入失败保留旧快照，读取过滤过期通知且清缓存删除临时文件', () => {
  const { cache, files, state, p } = cacheFixture();
  assert.equal(cache.load(), null);
  const old = new p.WatchSnapshot();
  old.snapshotId = 'old';
  old.generatedAt = 10;
  const visible = new p.WatchMessage();
  Object.assign(visible, { id: 'visible', sourceId: 's', title: 'ok', timestamp: 1, expiresAt: 0 });
  const expired = new p.WatchMessage();
  Object.assign(expired, { id: 'expired', sourceId: 's', title: 'old', timestamp: 1, expiresAt: 1 });
  old.messages = [visible, expired];
  assert.equal(cache.save(old), true);
  assert.deepEqual(Array.from(cache.load().messages, item => item.id), ['visible']);
  const replacement = new p.WatchSnapshot();
  replacement.snapshotId = 'new';
  state.failRename = true;
  assert.equal(cache.save(replacement), false);
  assert.equal(cache.load().snapshotId, 'old');
  assert.equal(files.has('/watch/watch_notifications.json.tmp'), false);
  cache.clear();
  assert.equal(cache.load(), null);
});

test('推送配置使用独立加密存储，清通知缓存不丢配置，清配置也不影响缓存密钥', () => {
  const { cache, provisionStore, files, cipher, p } = cacheFixture();
  const snapshot = new p.WatchSnapshot();
  snapshot.snapshotId = 'cache-only';
  snapshot.generatedAt = 10;
  assert.equal(cache.save(snapshot), true);
  const provisioning = new p.WatchProvisioning();
  const entry = new p.WatchProvisionEntry();
  Object.assign(entry, {
    baseURL: 'https://notify.example.invalid', deviceKey: 'watch-device-key', sourceName: '私有来源'
  });
  provisioning.entries = [entry];
  assert.equal(provisionStore.save(provisioning), true);
  const location = '/watch/watch_provisioning.json';
  assert.match(files.get(location), /^TN-CFG-1:/);
  assert.doesNotMatch(files.get(location), /watch-device-key|notify\.example\.invalid|私有来源/);
  cache.clear();
  assert.equal(cache.load(), null);
  assert.equal(provisionStore.load().entries[0].deviceKey, 'watch-device-key');
  assert.equal(cache.save(snapshot), true);
  provisionStore.clear();
  assert.equal(provisionStore.load(), null);
  assert.equal(cache.load().snapshotId, 'cache-only');
  cipher.forgetAlias('timelynotify.watch.provision.v1');
});

test('手表完整校验推送配置后才原子替换，缺包、冲突包和错误哈希均保留旧配置', () => {
  const fixture = cacheFixture();
  const { p } = fixture;
  const listener = { count: 0 };
  const evaluated = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchProvisioningService.ets'), {
    '@kit.AbilityKit': { common: {} },
    './WatchProvisionStore': { WatchProvisionStore: fixture.provisionStore },
    './WatchSyncProtocol': p
  });
  const service = evaluated.WatchProvisioningService;
  service.initialize({ filesDir: '/watch' });
  service.setListener(() => { listener.count++; });
  const send = packet => service.onPacket(p.decodeWatchPacket(p.encodeWatchPacket({ v: 1, ...packet })));
  const provisioning = new p.WatchProvisioning();
  const entry = new p.WatchProvisionEntry();
  Object.assign(entry, {
    baseURL: 'https://notify.example.invalid/', deviceKey: 'watch-device-key', sourceName: 'CI 手表'
  });
  provisioning.entries = [entry];
  const payload = JSON.stringify(provisioning);
  const split = Math.floor(payload.length / 2);
  const chunks = [payload.slice(0, split), payload.slice(split)];
  // 两包未齐就结束，不能替换旧配置。
  send({ kind: 'provision-start', id: 'incomplete', total: 2, count: 1 });
  send({ kind: 'provision-chunk', id: 'incomplete', index: 0, total: 2, data: chunks[0] });
  send({ kind: 'provision-end', id: 'incomplete', total: 2, count: 1, sha: p.watchHash(payload) });
  assert.equal(service.getCurrent().entries.length, 0);
  // 完整传输校验成功后替换，并写入独立加密文件。
  send({ kind: 'provision-start', id: 'complete', total: 2, count: 1 });
  send({ kind: 'provision-chunk', id: 'complete', index: 0, total: 2, data: chunks[0] });
  send({ kind: 'provision-chunk', id: 'complete', index: 1, total: 2, data: chunks[1] });
  send({ kind: 'provision-end', id: 'complete', total: 2, count: 1, sha: p.watchHash(payload) });
  assert.equal(service.getCurrent().entries.length, 1);
  assert.equal(service.getCurrent().entries[0].baseURL, 'https://notify.example.invalid');
  assert.equal(service.sourceName('src-8998c7b72e72fabf'), 'CI 手表');
  assert.equal(listener.count, 1);
  const fileText = fixture.files.get('/watch/watch_provisioning.json');
  assert.match(fileText, /^TN-CFG-1:/);
  assert.doesNotMatch(fileText, /watch-device-key|CI 手表/);
  // 新进程从密文恢复同一份配置。
  const restarted = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchProvisioningService.ets'), {
    '@kit.AbilityKit': { common: {} },
    './WatchProvisionStore': { WatchProvisionStore: fixture.provisionStore },
    './WatchSyncProtocol': p
  }).WatchProvisioningService;
  restarted.initialize({ filesDir: '/watch' });
  assert.equal(restarted.getCurrent().entries[0].sourceName, 'CI 手表');
  // 哈希错误和重复索引值冲突均拒绝替换。
  const replacement = JSON.parse(payload);
  replacement.entries[0].sourceName = '被篡改';
  const changed = JSON.stringify(replacement);
  send({ kind: 'provision-start', id: 'bad-hash', total: 1, count: 1 });
  send({ kind: 'provision-chunk', id: 'bad-hash', index: 0, total: 1, data: changed });
  send({ kind: 'provision-end', id: 'bad-hash', total: 1, count: 1, sha: p.watchHash(payload) });
  assert.equal(service.getCurrent().entries[0].sourceName, 'CI 手表');
  send({ kind: 'provision-start', id: 'conflict', total: 2, count: 1 });
  send({ kind: 'provision-chunk', id: 'conflict', index: 0, total: 2, data: chunks[0] });
  send({ kind: 'provision-chunk', id: 'conflict', index: 0, total: 2, data: changed.slice(0, split) });
  send({ kind: 'provision-chunk', id: 'conflict', index: 1, total: 2, data: chunks[1] });
  send({ kind: 'provision-end', id: 'conflict', total: 2, count: 1, sha: p.watchHash(changed) });
  assert.equal(service.getCurrent().entries[0].sourceName, 'CI 手表');
});

test('手表首次自注册独立于手机来源，状态加密保存且失败后仅主动重试', () => {
  const fixture = cacheFixture();
  const { p } = fixture;
  const makeService = () => evaluate(
    path.join(root, 'wearable/src/main/ets/services/WatchProvisioningService.ets'), {
      '@kit.AbilityKit': { common: {} },
      './WatchProvisionStore': { WatchProvisionStore: fixture.provisionStore },
      './WatchSyncProtocol': p
    }).WatchProvisioningService;
  const service = makeService();
  service.initialize({ filesDir: '/watch' });
  assert.equal(service.getCurrent().defaultRegistrationState, p.WATCH_DEFAULT_REGISTRATION_PENDING);
  assert.equal(service.defaultLink(), '');
  assert.equal(service.beginDefaultRegistration(false), true);
  assert.equal(service.getCurrent().defaultRegistrationState, p.WATCH_DEFAULT_REGISTRATION_ATTEMPTING);
  assert.equal(service.beginDefaultRegistration(false), false);
  assert.equal(service.completeDefaultRegistration(
    'https://timelynotify.oicode.cn/', 'auto-key', 'TimelyNotify'), true);
  assert.equal(service.getCurrent().defaultRegistrationState, p.WATCH_DEFAULT_REGISTRATION_REGISTERED);
  assert.equal(service.defaultLink(), 'https://timelynotify.oicode.cn/auto-key');
  assert.equal(service.sourceName(p.watchSourceId('auto-key')), 'TimelyNotify');
  const stored = fixture.files.get('/watch/watch_provisioning.json');
  assert.match(stored, /^TN-CFG-1:/);
  assert.doesNotMatch(stored, /auto-key|timelynotify\.oicode\.cn|TimelyNotify/);

  // 手机后续下发的来源只替换 entries，不能覆盖手表自己的默认入口。
  const phone = new p.WatchProvisioning();
  const phoneEntry = new p.WatchProvisionEntry();
  Object.assign(phoneEntry, {
    baseURL: 'https://phone.example.invalid', deviceKey: 'phone-key', sourceName: '手机来源'
  });
  phone.entries = [phoneEntry];
  const payload = JSON.stringify(phone);
  const send = packet => service.onPacket(p.decodeWatchPacket(p.encodeWatchPacket({ v: 1, ...packet })));
  send({ kind: 'provision-start', id: 'phone-update', total: 1, count: 1 });
  send({ kind: 'provision-chunk', id: 'phone-update', index: 0, total: 1, data: payload });
  send({ kind: 'provision-end', id: 'phone-update', total: 1, count: 1, sha: p.watchHash(payload) });
  assert.equal(service.getCurrent().entries.length, 1);
  assert.equal(service.getCurrent().defaultEntry.deviceKey, 'auto-key');
  assert.equal(service.disable(), true);
  assert.equal(service.clearPhoneEntries(), true);
  assert.equal(service.getCurrent().entries.length, 0);
  assert.equal(service.getCurrent().disabled, false);
  assert.equal(service.defaultLink(), 'https://timelynotify.oicode.cn/auto-key');

  const restarted = makeService();
  restarted.initialize({ filesDir: '/watch' });
  assert.equal(restarted.getCurrent().defaultEntry.deviceKey, 'auto-key');
  assert.equal(restarted.defaultLink(), 'https://timelynotify.oicode.cn/auto-key');

  // 自动尝试一旦失败，普通初始化不会再次发起；显式重试可把状态改回 attempting。
  const failedFixture = cacheFixture();
  const failedService = evaluate(
    path.join(root, 'wearable/src/main/ets/services/WatchProvisioningService.ets'), {
      '@kit.AbilityKit': { common: {} },
      './WatchProvisionStore': { WatchProvisionStore: failedFixture.provisionStore },
      './WatchSyncProtocol': failedFixture.p
    }).WatchProvisioningService;
  failedService.initialize({ filesDir: '/watch' });
  assert.equal(failedService.beginDefaultRegistration(false), true);
  assert.equal(failedService.markDefaultRegistrationFailed(), true);
  assert.equal(failedService.getCurrent().defaultRegistrationState,
    failedFixture.p.WATCH_DEFAULT_REGISTRATION_FAILED);
  assert.equal(failedService.beginDefaultRegistration(false), false);
  assert.equal(failedService.beginDefaultRegistration(true), true);
  assert.equal(failedService.getCurrent().defaultRegistrationState,
    failedFixture.p.WATCH_DEFAULT_REGISTRATION_ATTEMPTING);
});

test('手表先按手机原始条数校验快照，再过滤传输期间到期的通知', () => {
  const p = evaluate(protocolPath('wearable'), protocolMocks);
  const service = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchSyncService.ets'), {
    '@kit.AbilityKit': { bundleManager: {}, common: {} },
    '@kit.WearEngine': { wearEngine: {} },
    '@kit.ArkTS': arkit,
    '@kit.BasicServicesKit': {},
    '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
    './WatchCacheStore': { WatchCacheStore: {} },
    './WatchCacheCipher': { WatchCacheCipher: {} },
    './WatchProvisioningService': { WatchProvisioningService: { disable() {}, onPacket() {} } },
    './WatchSyncProtocol': p
  }, { Date: class extends Date { static now() { return 2000000; } } }).WatchSyncService;
  const snapshot = new p.WatchSnapshot();
  snapshot.snapshotId = 'count-check';
  snapshot.generatedAt = 1999999;
  const active = new p.WatchMessage();
  Object.assign(active, { id: 'active', sourceId: 's', timestamp: 1, expiresAt: 0 });
  const expiring = new p.WatchMessage();
  Object.assign(expiring, { id: 'expiring', sourceId: 's', timestamp: 1, expiresAt: 1999999 });
  snapshot.messages = [active, expiring];
  const payload = JSON.stringify(snapshot);
  const accepted = service.parseSnapshot(payload, 2);
  assert.ok(accepted);
  assert.deepEqual(Array.from(accepted.messages, item => item.id), ['active']);
  assert.equal(service.parseSnapshot(payload, 1), null);
});

function phoneSnapshotFixture(messages, preferencesOverride = null, wearEngine = {}) {
  const identity = evaluate(path.join(root, 'entry/src/main/ets/utils/NotifyIdentity.ets'), {
    '../model/NotifyMessage': { NotifyMessage: class NotifyMessage {} },
    '../model/ServerEntry': { ServerEntry: class ServerEntry {} }
  });
  const viewTypes = evaluate(path.join(root, 'entry/src/main/ets/components/notify/NotifyViewTypes.ets'), {
    '../../model/NotifyMessage': { NotifyMessage: class NotifyMessage {} },
    '../../utils/NotifyIdentity': identity
  }, { $r: key => ({ id: key }) });
  const formatter = evaluate(path.join(root, 'entry/src/main/ets/services/WatchContentFormatter.ets'));
  const protocol = evaluate(protocolPath('entry'), protocolMocks);
  const resources = { resourceManager: { getStringSync: id => id } };
  const servers = [{ id: 'private-server-uuid', name: 'CI', baseURL: 'https://secret.invalid', clientToken: 'client-secret',
    deviceKey: 'device-secret', historyKeys: ['stored-device-key'] }];
  const manager = {
    ensureLoaded: async () => {},
    getList: () => servers,
    getHistoryKeysForServer: server => server.historyKeys
  };
  const storage = {
    sourceKeys: ['stored-device-key'],
    loaded: messages,
    getStoredSourceKeys: async () => storage.sourceKeys,
    loadAllFlatLatest: async () => storage.loaded
  };
  const preferences = preferencesOverride || { KEY_WATCH_SYNC_ENABLED: 'e', KEY_WATCH_TARGET_ID: 't',
    KEY_WATCH_TARGET_NAME: 'n', getString: async (_ctx, _key, fallback) => fallback, putString: async () => true };
  const service = evaluate(path.join(root, 'entry/src/main/ets/services/WatchSyncService.ets'), {
    '@kit.AbilityKit': { bundleManager: {}, common: {} },
    '@kit.WearEngine': { wearEngine },
    '@kit.ArkTS': arkit,
    '@kit.BasicServicesKit': {},
    '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
    '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({ resourceManager: resources.resourceManager }) }) } },
    '../common/Constant': { DOMAIN: 0 },
    '../model/NotifyMessage': { NotifyMessage: class NotifyMessage {} },
    '../model/ServerEntry': { ServerEntry: class ServerEntry {} },
    '../utils/PreferencesUtil': { PreferencesUtil: preferences },
    '../utils/NotifyIdentity': identity,
    './MessageCacheStore': { MessageCacheStore: storage },
    './ServerManager': { ServerManager: { getInstance: () => manager } },
    '../components/notify/NotifyViewTypes': viewTypes,
    './WatchContentFormatter': formatter,
    './WatchSyncProtocol': protocol
  }, { $r: key => ({ id: key }), Date: class extends Date { static now() { return 2000000; } } });
  return { service: service.WatchSyncService, protocol, storage, preferences };
}

function phoneMessage(overrides = {}) {
  return Object.assign({
    id: 7, deviceKey: '["db:instance","stored-device-key"]', title: '登录提醒', subtitle: '验证码',
    body: '', markdown: '# 登录提醒\n\n您的验证码是 **826391**，[查看详情](https://example.invalid/help)',
    timestamp: 1999000, expiresAt: 0, encrypted: false, archive: true
  }, overrides);
}

test('手机快照只发送展示字段，转换 Markdown 并识别验证码', async () => {
  const fixture = phoneSnapshotFixture([phoneMessage()]);
  const built = await fixture.service.buildSnapshot();
  const message = built.messages[0];
  assert.equal(message.sourceName, 'CI');
  const expectedSourceId = fixture.protocol.watchSourceId('stored-device-key');
  assert.match(expectedSourceId, /^src-[0-9a-f]{16}$/);
  assert.equal(message.sourceId, expectedSourceId);
  assert.equal(message.id, fixture.protocol.watchMessageId(expectedSourceId, '7'));
  assert.equal(message.hasVerificationCode, true);
  assert.equal(message.verificationCode, '826391');
  assert.match(message.body, /登录提醒/);
  assert.match(message.body, /查看详情（https:\/\/example\.invalid\/help）/);
  const serialized = JSON.stringify(built);
  for (const secret of ['stored-device-key', 'private-server-uuid', 'secret.invalid', 'client-secret', 'device-secret']) {
    assert.equal(serialized.includes(secret), false, `leaked ${secret}`);
  }
});

test('加密通知不传原始标题正文来源或验证码', async () => {
  const fixture = phoneSnapshotFixture([phoneMessage({
    title: '银行动态码 882211', subtitle: '账户尾号 1234',
    markdown: '余额 999999，验证码 882211，来自 Secret Bank', encrypted: true
  })]);
  const built = await fixture.service.buildSnapshot();
  const message = built.messages[0];
  assert.equal(message.isEncrypted, true);
  assert.equal(message.sourceId, 'encrypted');
  assert.equal(message.sourceName, 'app.string.watch_encrypted_source');
  assert.equal(message.title, 'app.string.watch_encrypted_title');
  assert.equal(message.subtitle, 'app.string.watch_encrypted_subtitle');
  assert.equal(message.body, '');
  assert.equal(message.hasVerificationCode, false);
  assert.equal(message.verificationCode, '');
  const serialized = JSON.stringify(built);
  for (const secret of ['银行动态码', '882211', '999999', '1234', 'Secret Bank', 'CI']) {
    assert.equal(serialized.includes(secret), false, `leaked ${secret}`);
  }
  assert.equal(message.id,
    fixture.protocol.watchMessageId(fixture.protocol.watchSourceId('stored-device-key'), '7'));
});

test('快照限制 50 条，过滤过期和非归档，过长正文带截断标记', async () => {
  const messages = [];
  for (let index = 0; index < 55; index++) {
    messages.push(phoneMessage({ id: 100 + index, timestamp: 1999000 - index,
      markdown: index === 0 ? '长'.repeat(9000) : `正文 ${index}` }));
  }
  messages[1].expiresAt = 1999999;
  messages[2].archive = false;
  const fixture = phoneSnapshotFixture(messages);
  const built = await fixture.service.buildSnapshot();
  assert.equal(built.messages.length, 50);
  assert.equal(built.messages[0].bodyTruncated, true);
  assert.equal(built.messages[0].body.endsWith('…'), true);
  assert.equal(JSON.stringify(built).includes('"archive"'), false);
  assert.equal(new Set(built.messages.map(item => item.id)).size, 50);
});

test('手机先下发独立推送配置，仅包含地址、共享 Key 和来源名', async () => {
  const { service, packets, protocol } = pairedPhone([phoneMessage()]);
  await service.ensureLoaded();
  service.running = true;
  await service.sendSnapshot('watch-A', {}, 0, '');
  const kinds = packets.map(item => item.packet.kind);
  assert.deepEqual(kinds.slice(0, 3), ['provision-start', 'provision-chunk', 'provision-end']);
  assert.ok(kinds.indexOf('provision-end') < kinds.indexOf('start'));
  const provision = packets.filter(item => item.packet.kind === 'provision-chunk')
    .map(item => item.packet.data).join('');
  const parsed = JSON.parse(provision);
  assert.deepEqual(Object.keys(parsed.entries[0]).sort(), ['baseURL', 'deviceKey', 'sourceName']);
  const restored = protocol.WatchProvisioning.fromRaw(parsed);
  assert.equal(restored.entries.length, 1);
  assert.equal(restored.entries[0].baseURL, 'https://secret.invalid');
  assert.equal(restored.entries[0].deviceKey, 'device-secret');
  assert.equal(restored.entries[0].sourceName, 'CI');
  assert.equal(restored.entries[0].sourceId(), protocol.watchSourceId('device-secret'));
  for (const secret of ['client-secret', 'private-server-uuid', 'stored-device-key']) {
    assert.equal(provision.includes(secret), false, `leaked ${secret}`);
  }
});

function watchPushFixture(entryCount, options = {}) {
  const protocol = evaluate(protocolPath('wearable'), protocolMocks);
  const watchConfig = evaluate(path.join(root, 'wearable/src/main/ets/config/WatchApiConfig.ets')).WatchApiConfig;
  const state = {
    token: options.token || 'watch-push-token',
    tokenError: options.tokenError || null,
    notificationEnabled: options.notificationEnabled !== false,
    generatedDeviceKey: options.generatedDeviceKey || 'generated-device-key',
    rejectDefaultRegistration: options.rejectDefaultRegistration === true,
    failDeviceKey: '',
    rejectDeviceKey: '',
    rejectAll: false,
    requests: [],
    http(url, method, body) {
      if (method === 'POST' && body && body.device_key === undefined) {
        return {
          responseCode: 200,
          result: JSON.stringify({
            code: 200,
            data: { device_key: state.generatedDeviceKey, platform: 'wearable' }
          })
        };
      }
      return { responseCode: 200, result: JSON.stringify({ code: 200 }) };
    }
  };
  const push = {
    calls: 0,
    tokenListeners: [],
    async getToken() {
      this.calls++;
      if (state.tokenError) throw state.tokenError;
      return state.token;
    },
    on(type, ability, callback) {
      assert.equal(type, 'tokenUpdate');
      assert.ok(ability);
      this.tokenListeners.push(callback);
    },
    off(type, callback) {
      assert.equal(type, 'tokenUpdate');
      this.tokenListeners = this.tokenListeners.filter(item => item !== callback);
    },
    fireToken(token) {
      this.tokenListeners.forEach(callback => callback(token));
    }
  };
  const notification = {
    permissionRequests: 0,
    async isNotificationEnabled() { return state.notificationEnabled; },
    async requestEnableNotification(ctx) {
      assert.ok(ctx && ctx.resourceManager);
      this.permissionRequests++;
      state.notificationEnabled = true;
    }
  };
  const httpMock = {
    RequestMethod: { POST: 'POST', DELETE: 'DELETE' },
    HttpDataType: { STRING: 1 },
    createHttp() {
      return {
        async request(url, requestOptions) {
          const body = requestOptions.extraData ? JSON.parse(requestOptions.extraData) : null;
          const deviceKey = body && typeof body.device_key === 'string' ? body.device_key : '';
          const defaultRegister = requestOptions.method === 'POST' && deviceKey.length === 0;
          state.requests.push({ url, method: requestOptions.method, body, headers: requestOptions.header });
          if (state.rejectAll || (defaultRegister && state.rejectDefaultRegistration) ||
            (state.rejectDeviceKey && deviceKey === state.rejectDeviceKey)) {
            throw { code: 901 };
          }
          if (state.failDeviceKey && deviceKey === state.failDeviceKey) {
            return { responseCode: 200, result: JSON.stringify({ code: 404 }) };
          }
          return state.http(url, requestOptions.method, body);
        },
        destroy() {}
      };
    }
  };
  const provisioning = protocol.WatchProvisioning;
  const current = new provisioning();
  for (let index = 0; index < entryCount; index++) {
    const entry = new protocol.WatchProvisionEntry();
    Object.assign(entry, {
      baseURL: 'https://notify.example.invalid', deviceKey: `key-${index}`, sourceName: `来源 ${index}`
    });
    current.entries.push(entry);
  }
  current.defaultRegistrationState = options.defaultState ||
    (entryCount > 0 ? protocol.WATCH_DEFAULT_REGISTRATION_SKIPPED :
      protocol.WATCH_DEFAULT_REGISTRATION_PENDING);
  if (options.registeredDefaultKey) {
    const defaultEntry = new protocol.WatchProvisionEntry();
    Object.assign(defaultEntry, {
      baseURL: watchConfig.DEFAULT_BASE_URL,
      deviceKey: options.registeredDefaultKey,
      sourceName: watchConfig.DEFAULT_SOURCE_NAME
    });
    current.defaultEntry = defaultEntry;
    current.defaultRegistrationState = protocol.WATCH_DEFAULT_REGISTRATION_REGISTERED;
  }
  const provisioningService = {
    current,
    listener: null,
    clearCalls: 0,
    setListener(listener) {
      this.listener = listener;
    },
    getCurrent() {
      return this.current;
    },
    beginDefaultRegistration(allowRetry) {
      if (this.current.defaultEntry !== null ||
        this.current.defaultRegistrationState === protocol.WATCH_DEFAULT_REGISTRATION_REGISTERED) {
        return false;
      }
      const state = this.current.defaultRegistrationState;
      const retryable = state === protocol.WATCH_DEFAULT_REGISTRATION_FAILED ||
        state === protocol.WATCH_DEFAULT_REGISTRATION_ATTEMPTING;
      if (state !== protocol.WATCH_DEFAULT_REGISTRATION_PENDING && !(allowRetry && retryable)) {
        return false;
      }
      this.current.defaultRegistrationState = protocol.WATCH_DEFAULT_REGISTRATION_ATTEMPTING;
      if (this.listener) this.listener();
      return true;
    },
    markDefaultRegistrationFailed() {
      if (this.current.defaultRegistrationState !== protocol.WATCH_DEFAULT_REGISTRATION_ATTEMPTING) {
        return false;
      }
      this.current.defaultRegistrationState = protocol.WATCH_DEFAULT_REGISTRATION_FAILED;
      if (this.listener) this.listener();
      return true;
    },
    completeDefaultRegistration(baseURL, deviceKey, sourceName) {
      if (this.current.defaultRegistrationState !== protocol.WATCH_DEFAULT_REGISTRATION_ATTEMPTING) {
        return false;
      }
      const entry = new protocol.WatchProvisionEntry();
      Object.assign(entry, { baseURL, deviceKey, sourceName });
      this.current.defaultEntry = entry;
      this.current.defaultRegistrationState = protocol.WATCH_DEFAULT_REGISTRATION_REGISTERED;
      if (this.listener) this.listener();
      return true;
    },
    defaultLink() {
      return this.current.defaultEntry === null ? '' :
        `${this.current.defaultEntry.baseURL}/${this.current.defaultEntry.deviceKey}`;
    },
    clearPhoneEntries() {
      this.clearCalls++;
      this.current.entries = [];
      this.current.disabled = false;
      if (this.listener) this.listener();
      return true;
    },
    clear() {
      this.clearCalls++;
      this.current = new provisioning();
      if (this.listener) this.listener();
    }
  };
  const abilityContext = { resourceManager: { getStringSync: () => '' } };
  const exported = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchPushService.ets'), {
    '@kit.AbilityKit': { common: {}, UIAbility: class {} },
    '@kit.BasicServicesKit': {},
    '@kit.NetworkKit': { http: httpMock },
    '@kit.NotificationKit': { notificationManager: notification },
    '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
    '@kit.PushKit': { pushService: push },
    '../config/WatchApiConfig': { WatchApiConfig: watchConfig },
    './WatchSyncProtocol': protocol,
    './WatchProvisioningService': { WatchProvisioningService: provisioningService }
  });
  const changes = { count: 0 };
  exported.WatchPushService.initialize({}, abilityContext, () => { changes.count++; });
  return {
    exported, service: exported.WatchPushService, state, push, notification, provisioningService, changes, protocol
  };
}

test('手表获取自己的 Push Token，绑定全部来源并在 Token 更新后重绑', async () => {
  const fixture = watchPushFixture(2);
  const { exported, service, state, push, notification } = fixture;
  await service.start();
  assert.equal(push.calls, 1);
  assert.equal(service.getStatus().state, exported.WatchPushState.ACTIVE);
  assert.equal(service.getStatus().registeredCount, 2);
  assert.equal(service.getStatus().totalCount, 2);
  assert.equal(state.requests.length, 2);
  for (const request of state.requests) {
    assert.equal(request.url, 'https://notify.example.invalid/register');
    assert.equal(request.method, 'POST');
    assert.equal(request.body.platform, 'wearable');
    assert.equal(request.body.device_token, 'watch-push-token');
    assert.deepEqual(Object.keys(request.body).sort(), ['device_key', 'device_token', 'platform']);
    assert.deepEqual({ ...request.headers }, { Accept: 'application/json', 'Content-Type': 'application/json' });
  }
  assert.deepEqual(state.requests.map(item => item.body.device_key), ['key-0', 'key-1']);
  state.notificationEnabled = false;
  await service.requestNotificationPermission();
  assert.equal(notification.permissionRequests, 1);
  assert.equal(service.getStatus().notificationEnabled, true);
  state.token = 'watch-push-token-2';
  push.fireToken('watch-push-token-2');
  await service.start();
  assert.equal(state.requests.length, 4);
  assert.deepEqual(state.requests.slice(2).map(item => item.body.device_token),
    ['watch-push-token-2', 'watch-push-token-2']);
});

test('手表首次启动自动注册默认服务器，仅生成一次 device_key 并重绑同一入口', async () => {
  const fixture = watchPushFixture(0);
  const { exported, service, state, push, provisioningService } = fixture;
  assert.equal(service.getStatus().defaultLinkAvailable, false);
  assert.equal(service.getDefaultLink(), '');
  await service.start();
  assert.equal(state.requests.length, 1);
  const first = state.requests[0];
  assert.equal(first.url, 'https://timelynotify.oicode.cn/register');
  assert.equal(first.method, 'POST');
  assert.equal(first.body.device_token, 'watch-push-token');
  assert.equal(first.body.platform, 'wearable');
  assert.deepEqual(Object.keys(first.body).sort(), ['device_token', 'platform']);
  assert.equal(service.getStatus().state, exported.WatchPushState.ACTIVE);
  assert.equal(service.getStatus().registeredCount, 1);
  assert.equal(service.getStatus().totalCount, 1);
  assert.equal(service.getStatus().defaultLinkAvailable, true);
  assert.equal(service.getDefaultLink(), 'https://timelynotify.oicode.cn/generated-device-key');
  assert.equal(provisioningService.current.defaultRegistrationState,
    fixture.protocol.WATCH_DEFAULT_REGISTRATION_REGISTERED);

  // 后续前台校准和 Token 更新只重绑已保存的 device_key，不再请求服务端生成新设备。
  await service.start();
  assert.equal(state.requests.length, 2);
  assert.equal(state.requests[1].body.device_key, 'generated-device-key');
  assert.deepEqual(Object.keys(state.requests[1].body).sort(), ['device_key', 'device_token', 'platform']);
  state.token = 'watch-push-token-2';
  push.fireToken('watch-push-token-2');
  await service.start();
  assert.equal(state.requests.length, 3);
  assert.equal(state.requests[2].body.device_key, 'generated-device-key');
  assert.equal(state.requests[2].body.device_token, 'watch-push-token-2');
});

test('手表默认自动注册失败后不静默重复请求，主动刷新可重试', async () => {
  const fixture = watchPushFixture(0, { rejectDefaultRegistration: true });
  const { exported, service, state, provisioningService } = fixture;
  await service.start();
  assert.equal(state.requests.length, 1);
  assert.equal(service.getStatus().state, exported.WatchPushState.NETWORK_ERROR);
  assert.equal(service.getStatus().totalCount, 1);
  assert.equal(service.getStatus().registeredCount, 0);
  assert.equal(service.getStatus().defaultLinkAvailable, false);
  assert.equal(service.getStatus().errorCode, 901);
  assert.equal(provisioningService.current.defaultRegistrationState,
    fixture.protocol.WATCH_DEFAULT_REGISTRATION_FAILED);

  await service.start();
  assert.equal(state.requests.length, 1);
  await service.start(true);
  assert.equal(state.requests.length, 2);
  state.rejectDefaultRegistration = false;
  await service.start(true);
  assert.equal(state.requests.length, 3);
  assert.equal(service.getStatus().state, exported.WatchPushState.ACTIVE);
  assert.equal(service.getStatus().defaultLinkAvailable, true);
  assert.equal(service.getDefaultLink(), 'https://timelynotify.oicode.cn/generated-device-key');
});

test('手机关闭手表同步只解绑手机来源，保留手表自己的默认注册', async () => {
  const fixture = watchPushFixture(1, { registeredDefaultKey: 'watch-auto-key' });
  fixture.provisioningService.current.disabled = true;
  await fixture.service.start();
  assert.equal(fixture.provisioningService.clearCalls, 1);
  assert.equal(fixture.provisioningService.current.entries.length, 0);
  assert.equal(fixture.provisioningService.current.disabled, false);
  assert.equal(fixture.provisioningService.current.defaultEntry.deviceKey, 'watch-auto-key');
  assert.equal(fixture.state.requests.some(item =>
    item.method === 'POST' && item.url === 'https://timelynotify.oicode.cn/register' &&
    item.body.device_key === 'watch-auto-key'), true);
  assert.equal(fixture.state.requests.some(item =>
    item.method === 'DELETE' && item.url === 'https://notify.example.invalid/register' &&
    item.body.device_key === 'key-0'), true);
  assert.equal(fixture.service.getStatus().state, fixture.exported.WatchPushState.ACTIVE);
  assert.equal(fixture.service.getStatus().totalCount, 1);
  assert.equal(fixture.service.getStatus().registeredCount, 1);
  assert.equal(fixture.service.getDefaultLink(), 'https://timelynotify.oicode.cn/watch-auto-key');

  // 来源数组已为空但残留禁用标记时，也要在解绑成功后复位，避免反复进入禁用分支。
  const emptyFixture = watchPushFixture(0, { registeredDefaultKey: 'watch-auto-key' });
  emptyFixture.provisioningService.current.disabled = true;
  await emptyFixture.service.start();
  assert.equal(emptyFixture.provisioningService.clearCalls, 1);
  assert.equal(emptyFixture.provisioningService.current.disabled, false);
  assert.equal(emptyFixture.provisioningService.current.entries.length, 0);
  assert.equal(emptyFixture.service.getStatus().state, emptyFixture.exported.WatchPushState.ACTIVE);
  assert.equal(emptyFixture.service.getStatus().totalCount, 1);
  assert.equal(emptyFixture.service.getStatus().registeredCount, 1);
});

test('手表推送绑定区分部分失败、网络失败和 Token 不可用', async () => {
  const partial = watchPushFixture(2);
  partial.state.failDeviceKey = 'key-1';
  await partial.service.start();
  assert.equal(partial.service.getStatus().state, partial.exported.WatchPushState.PARTIAL);
  assert.equal(partial.service.getStatus().registeredCount, 1);
  assert.equal(partial.service.getStatus().errorCode, 404);

  const network = watchPushFixture(2);
  network.state.rejectAll = true;
  await network.service.start();
  assert.equal(network.service.getStatus().state, network.exported.WatchPushState.NETWORK_ERROR);
  assert.equal(network.service.getStatus().registeredCount, 0);
  assert.equal(network.service.getStatus().errorCode, 901);

  const unavailable = watchPushFixture(2, { tokenError: { code: 1000900012 } });
  await unavailable.service.start();
  assert.equal(unavailable.service.getStatus().state, unavailable.exported.WatchPushState.TOKEN_UNAVAILABLE);
  assert.equal(unavailable.service.getStatus().tokenAvailable, false);
  assert.equal(unavailable.service.getStatus().errorCode, 1000900012);
  assert.equal(unavailable.state.requests.length, 0);
});

test('手机关闭手表同步时仅全部解绑成功后才删除本机推送配置', async () => {
  const fixture = watchPushFixture(2);
  fixture.provisioningService.current.disabled = true;
  fixture.state.failDeviceKey = 'key-1';
  await fixture.service.start();
  assert.equal(fixture.service.getStatus().state, fixture.exported.WatchPushState.DISABLED);
  assert.equal(fixture.provisioningService.clearCalls, 0);
  assert.deepEqual(fixture.state.requests.map(item => item.method), ['DELETE', 'DELETE']);
  assert.equal(fixture.push.calls, 0);
  fixture.state.failDeviceKey = '';
  await fixture.service.start();
  assert.equal(fixture.provisioningService.clearCalls, 1);
  assert.equal(fixture.service.getStatus().state, fixture.exported.WatchPushState.UNCONFIGURED);
  assert.equal(fixture.service.getStatus().totalCount, 0);
  assert.equal(fixture.state.requests.slice(2).every(item =>
    item.method === 'DELETE' && item.body.platform === 'wearable' && item.body.device_token === undefined), true);
});

test('手机保存手表目标失败时恢复原目标且不误报启用', async () => {
  const keys = {
    KEY_WATCH_SYNC_ENABLED: 'enabled',
    KEY_WATCH_TARGET_ID: 'target-id',
    KEY_WATCH_TARGET_NAME: 'target-name'
  };
  const values = new Map([
    [keys.KEY_WATCH_SYNC_ENABLED, 'false'],
    [keys.KEY_WATCH_TARGET_ID, 'old-id'],
    [keys.KEY_WATCH_TARGET_NAME, '旧手表']
  ]);
  let rejectKey = keys.KEY_WATCH_TARGET_NAME;
  const preferences = {
    ...keys,
    getString: async (_ctx, key, fallback) => values.has(key) ? values.get(key) : fallback,
    putString: async (_ctx, key, value) => {
      if (key === rejectKey) return false;
      values.set(key, value);
      return true;
    }
  };
  const fixture = phoneSnapshotFixture([], preferences);
  const option = { randomId: 'new-id', name: '新手表' };
  assert.equal(await fixture.service.selectAndEnable(option), false);
  assert.equal(values.get(keys.KEY_WATCH_TARGET_ID), 'old-id');
  assert.equal(values.get(keys.KEY_WATCH_TARGET_NAME), '旧手表');
  assert.equal(values.get(keys.KEY_WATCH_SYNC_ENABLED), 'false');
  rejectKey = '';
  assert.equal(await fixture.service.selectAndEnable(option), true);
  assert.equal(values.get(keys.KEY_WATCH_TARGET_ID), 'new-id');
  assert.equal(values.get(keys.KEY_WATCH_TARGET_NAME), '新手表');
  assert.equal(values.get(keys.KEY_WATCH_SYNC_ENABLED), 'true');
  assert.equal((await fixture.service.getStatus()).deviceName, '新手表');
  const starting = fixture.service.start({});
  const stopping = fixture.service.stop();
  await Promise.all([starting, stopping]);
  assert.equal(fixture.service.running, false);
});

// 手机只接收已授权目标发出的安全缓存请求。旧版请求仍能正常收到占位快照。
function pairedPhone(messages, values = new Map([['enabled', 'true'], ['target', 'watch-A']])) {
  const preferences = {
    KEY_WATCH_SYNC_ENABLED: 'enabled', KEY_WATCH_TARGET_ID: 'target', KEY_WATCH_TARGET_NAME: 'name',
    KEY_WATCH_CONTENT_POLICY: 'policy',
    getString: async (_, key, fallback) => values.get(key) ?? fallback,
    putString: async (_, key, value) => {
      values.set(key, value);
      return true;
    }
  };
  const packets = [];
  const client = {
    async sendMessage(id, _param, message) {
      packets.push({ id, packet: fixture.protocol.decodeWatchPacket(message.content) });
      return { code: 0 };
    }
  };
  const fixture = phoneSnapshotFixture(messages, preferences, {
    getP2pClient: () => client, P2pResultCode: { COMMUNICATION_SUCCESS: 0 }
  });
  fixture.service.appFingerprint = 'fixture';
  return { ...fixture, packets, client, values };
}

test('解密内容须绑定确认过的设备及新版请求，保存失败、旧版与解密失败均不泄露', async () => {
  const encrypted = phoneMessage({ encrypted: true, ciphertext: 'cipher-fixture', isDecryptionFailed: () => false });
  const failed = phoneMessage({ id: 8, encrypted: true, ciphertext: 'private', isDecryptionFailed: () => true,
    title: '不应显示', markdown: '不可同步' });
  const { service, preferences, packets, values, protocol } = pairedPhone([encrypted, failed]);
  assert.equal((await service.getStatus()).contentEnabled, false);
  assert.equal(await service.setContentEnabled(true, 'watch-B'), false);
  const write = preferences.putString;
  preferences.putString = async (...args) => {
    await write(...args);
    return !JSON.parse(args[2]).granted;
  };
  assert.equal(await service.setContentEnabled(true, 'watch-A'), false);
  assert.equal((await pairedPhone([], values).service.getStatus()).contentEnabled, false);
  preferences.putString = write;
  assert.equal(await service.setContentEnabled(true, 'watch-A'), true);
  assert.equal((await pairedPhone([], values).service.getStatus()).contentEnabled, true);
  assert.equal((await pairedPhone([], new Map([...values, ['target', 'watch-B']])).service.getStatus()).contentEnabled, false);
  service.running = true;
  await service.sendSnapshot('watch-B', {}, 0, 'new');
  assert.equal(packets.length, 0);
  await service.sendSnapshot('watch-A', {}, 0, '');
  assert.doesNotMatch(JSON.stringify(packets), /826391|不应显示|不可同步/);
  packets.length = 0;
  await service.sendSnapshot('watch-A', {}, 0, 'request-1');
  const snapshotPackets = packets.filter(p => !p.packet.kind.startsWith('provision-'));
  const payload = snapshotPackets.filter(p => p.packet.kind === 'chunk').map(p => p.packet.data).join('');
  assert.equal(snapshotPackets[0].packet.id, 'request-1');
  assert.doesNotMatch(payload, /cipher-fixture|private|stored-device-key|不应显示|不可同步/);
  const [ok, hidden] = protocol.WatchSnapshot.fromRaw(JSON.parse(payload)).messages;
  assert.equal(ok.isEncrypted, true);
  assert.equal(ok.readable, true);
  assert.equal(ok.verificationCode, '826391');
  assert.equal(hidden.decryptionFailed, true);
  assert.equal(hidden.sourceId, 'encrypted');
  assert.equal(hidden.body, '');
  assert.equal(await service.setContentEnabled(false, 'watch-A'), true);
  assert.equal(packets.at(-1).packet.kind, 'revoke');
  assert.equal((await service.getStatus()).contentEnabled, false);
});

test('断连撤销随手机重启补发，关闭总开关也不恢复授权', async () => {
  const { service, values } = pairedPhone([]);
  await service.setContentEnabled(true, 'watch-A');
  assert.equal(await service.disable(), true);
  const next = pairedPhone([], values);
  assert.equal((await next.service.getStatus()).contentEnabled, false);
  next.service.running = true;
  await next.service.retryRevocations();
  assert.equal(next.packets[0].packet.kind, 'revoke');
  assert.equal(next.packets[0].id, 'watch-A');
  assert.deepEqual(JSON.parse(values.get('policy')).pending, []);
});

test('安全快照每次用不同 IV，拒绝认证失败、明文伪装和短写，缺少密钥不降级', () => {
  const { cache, files, state, cipher, p } = cacheFixture();
  const snapshot = new p.WatchSnapshot();
  snapshot.messages = [Object.assign(new p.WatchMessage(), { id: 'id', sourceId: 'id', timestamp: 1,
    isEncrypted: true, readable: true, title: '敏感标题', body: '测试正文', verificationCode: '826391' })];
  const location = '/watch/watch_notifications.json';
  assert.equal(cipher.available(), true);
  assert.equal(cache.save(snapshot), true);
  const first = files.get(location);
  assert.match(first, /^TN-GCM-1:/);
  assert.doesNotMatch(first, /敏感标题|测试正文|826391/);
  assert.equal(cache.save(snapshot), true);
  assert.notEqual(files.get(location), first);
  assert.equal(cache.load().messages[0].title, '敏感标题');
  files.set(location, first.slice(0, -8) + (first.at(-8) === 'A' ? 'B' : 'A') + first.slice(-7));
  assert.equal(cache.load(), null);
  files.set(location, JSON.stringify(snapshot));
  assert.equal(cache.load(), null);
  files.set(location, first);
  state.shortWrite = true;
  assert.equal(cache.save(snapshot), false);
  assert.equal(files.get(location), first);
  state.shortWrite = false;
  state.locked = true;
  assert.equal(cache.save(snapshot), false);
  assert.equal(files.get(location), first);
  assert.equal(cache.load(), null);
  state.locked = false;
  assert.equal(cache.load().messages[0].body, '测试正文');
  cipher.forget();
  assert.equal(cache.load(), null);
});

test('手表撤销即时清除可读项并保留普通通知，旧传输无法恢复解密内容', async () => {
  const { p, cache, cipher } = cacheFixture();
  const service = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchSyncService.ets'), {
    '@kit.ArkTS': arkit, '@kit.AbilityKit': {}, '@kit.WearEngine': {}, '@kit.PerformanceAnalysisKit': {},
    './WatchCacheStore': { WatchCacheStore: cache }, './WatchCacheCipher': { WatchCacheCipher: cipher },
    './WatchProvisioningService': { WatchProvisioningService: { disable() {}, onPacket() {} } },
    './WatchSyncProtocol': p
  }).WatchSyncService;
  const snapshot = new p.WatchSnapshot();
  snapshot.messages = [true, false].map((readable, i) => Object.assign(new p.WatchMessage(), {
    id: 'm' + i, sourceId: 's', timestamp: 1, isEncrypted: readable, readable, title: '测试'
  }));
  const payload = JSON.stringify(snapshot);
  service.running = true;
  service.requesting = true;
  service.protectedRequestId = 'test';
  const send = packet => service.onMessage({ content: p.encodeWatchPacket({ v: 1, ...packet }) }, 0);
  const replay = () => {
    send({ kind: 'start', id: 'test', total: 1 });
    send({ kind: 'chunk', id: 'test', total: 1, index: 0, data: payload });
    send({ kind: 'end', id: 'test', total: 1, count: 2, sha: p.watchHash(payload) });
  };
  replay();
  assert.equal(service.findMessage('m0').readable, true);
  send({ kind: 'revoke' });
  replay();
  assert.equal(service.findMessage('m0'), null);
  assert.equal(service.findMessage('m1').title, '测试');
  assert.deepEqual(Array.from(cache.load().messages, item => item.id), ['m1']);
});

test('手表按稳定来源和消息 ID 合并直接推送，手机快照去重且不覆盖已授权明文', () => {
  const fixture = cacheFixture();
  const { p, cache, cipher } = fixture;
  const provisioning = { disabled: 0, packets: 0, disable() { this.disabled++; }, onPacket() { this.packets++; } };
  const service = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchSyncService.ets'), {
    '@kit.AbilityKit': { bundleManager: {}, common: {} },
    '@kit.WearEngine': { wearEngine: {} },
    '@kit.ArkTS': arkit,
    '@kit.BasicServicesKit': {},
    '@kit.PerformanceAnalysisKit': { hilog: { info() {}, warn() {}, error() {} } },
    './WatchCacheStore': { WatchCacheStore: cache },
    './WatchCacheCipher': { WatchCacheCipher: cipher },
    './WatchProvisioningService': { WatchProvisioningService: provisioning },
    './WatchSyncProtocol': p
  }).WatchSyncService;
  service.initialize({ filesDir: '/watch' });
  const sourceId = p.watchSourceId('watch-device-key');
  const sharedId = p.watchMessageId(sourceId, '7');
  const direct = Object.assign(new p.WatchMessage(), {
    id: sharedId, sourceId, sourceName: 'CI', title: '直接推送', body: '先到内容',
    timestamp: 100, directDelivery: true
  });
  assert.equal(service.mergeDeliveredMessage(direct).id, sharedId);
  const directOnly = Object.assign(new p.WatchMessage(), {
    id: 'direct-only-id', sourceId, sourceName: 'CI', title: '离线期间点击', timestamp: 50, directDelivery: true
  });
  service.mergeDeliveredMessage(directOnly);
  const snapshot = new p.WatchSnapshot();
  snapshot.snapshotId = 'phone-snapshot';
  snapshot.generatedAt = 200;
  snapshot.messages = [Object.assign(new p.WatchMessage(), {
    id: sharedId, sourceId, sourceName: 'CI', title: '手机完整快照', body: '覆盖直接点击',
    timestamp: 90, directDelivery: false
  })];
  const merged = service.mergeSnapshot(snapshot);
  assert.equal(merged.messages.length, 2);
  assert.equal(merged.messages.find(item => item.id === sharedId).title, '手机完整快照');
  assert.equal(merged.messages.find(item => item.id === 'direct-only-id').title, '离线期间点击');

  // 手机同步授权的加密正文合并后，迟到的直接推送占位不能降级它。
  const encryptedId = p.watchMessageId(sourceId, '8');
  const readable = Object.assign(new p.WatchMessage(), {
    id: encryptedId, sourceId, sourceName: 'CI', title: '已授权正文', body: '仅本机可读',
    timestamp: 300, isEncrypted: true, readable: true
  });
  service.mergeDeliveredMessage(readable);
  const placeholder = Object.assign(new p.WatchMessage(), {
    id: encryptedId, sourceId: 'encrypted', sourceName: '加密通知', title: '加密通知',
    timestamp: 400, isEncrypted: true, readable: false, directDelivery: true
  });
  assert.equal(service.mergeDeliveredMessage(placeholder).title, '已授权正文');
  assert.equal(service.findMessage(encryptedId).readable, true);
  const placeholderSnapshot = new p.WatchSnapshot();
  placeholderSnapshot.snapshotId = 'placeholder-snapshot';
  placeholderSnapshot.generatedAt = 500;
  placeholderSnapshot.messages = [Object.assign(new p.WatchMessage(), {
    id: encryptedId, sourceId: 'encrypted', sourceName: '加密通知', title: '加密通知',
    timestamp: 500, isEncrypted: true, readable: false
  })];
  assert.equal(service.mergeSnapshot(placeholderSnapshot).messages[0].title, '已授权正文');
});

test('发送过程中撤销授权会中断剩余分包，不能发出旧快照结束包', async () => {
  const { service, client, packets } = pairedPhone([phoneMessage({
    encrypted: true, isDecryptionFailed: () => false, ciphertext: 'protected', markdown: '长内容'.repeat(1000)
  })]);
  await service.setContentEnabled(true, 'watch-A');
  service.running = true;
  const send = client.sendMessage;
  client.sendMessage = async (...args) => {
    const result = await send(...args);
    if (packets.at(-1).packet.kind === 'chunk') {
      await service.setContentEnabled(false, 'watch-A');
    }
    return result;
  };
  await service.sendSnapshot('watch-A', {}, 0, 'secure');
  const kinds = packets.map(p => p.packet.kind);
  assert.ok(kinds.includes('provision-start'));
  assert.ok(kinds.indexOf('provision-end') < kinds.indexOf('start'));
  assert.deepEqual(kinds.slice(kinds.indexOf('start')), ['start', 'chunk', 'revoke']);
  assert.equal(service.busy, false);
});

test('手表首页上滑收起整栏，下滑中途恢复，轻触、惯性、回弹和程序滚动不切换', () => {
  // 执行首页真实的滚动回调，模拟 ArkUI 调度，动画和列表可用高度另在模拟器检查。
  const file = path.join(root, 'wearable/src/main/ets/pages/Index.ets');
  const source = fs.readFileSync(file, 'utf8').split('  @Builder')[0]
    .replace(/^import .*$/gm, '').replace(/@Entry|@Component|@State/g, '')
    .replace('struct WatchIndex', 'export class WatchIndex') + '}';
  const ScrollSource = { DRAG: 0, FLING: 1, EDGE_EFFECT: 2, OTHER_USER_INPUT: 3, SCROLLER: 6 };
  const context = { exports: {}, ScrollSource, Scroller: class {}, WatchSnapshot: class {},
    WatchSyncState: {}, WatchPushState: { UNCONFIGURED: 0 }, WatchNavigation: { setListener() {} },
    WatchPushService: {}, curves: { springMotion: () => 'spring' } };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const view = new context.exports.WatchIndex();
  let animations = 0;
  view.getUIContext = () => ({ animateTo(options, run) {
    assert.equal(options.curve, 'spring');
    animations++;
    run();
  } });
  const scroll = (delta, source = ScrollSource.DRAG) => view.trackHeaderScroll(delta, source);
  for (const delta of [3, -2, 3, -2, 3]) scroll(delta);
  assert.equal(view.headerHidden, false);
  scroll(5);
  scroll(5);
  scroll(40);
  assert.equal(view.headerHidden, true);
  for (const source of [ScrollSource.FLING, ScrollSource.EDGE_EFFECT, ScrollSource.SCROLLER]) scroll(-30, source);
  assert.equal(animations, 1);
  scroll(-2);
  assert.equal(view.headerHidden, true);
  scroll(-6);
  assert.equal(view.headerHidden, false);
  assert.equal(animations, 2);
  scroll(22, ScrollSource.OTHER_USER_INPUT);
  assert.equal(view.headerHidden, true);
  view.showHeader();
  assert.equal(view.headerHidden, false);
});

test('手表刷新箭头按压回弹并旋转提示，快速失败保留反馈且同步态结束时归位', () => {
  // 执行首页真实反馈方法，以受控计时和动画记录器检查最短显示与清理，不模拟真实 Wear Engine。
  const file = path.join(root, 'wearable/src/main/ets/pages/Index.ets');
  const source = fs.readFileSync(file, 'utf8').split('  @Builder')[0]
    .replace(/^import .*$/gm, '').replace(/@Entry|@Component|@State/g, '')
    .replace('struct WatchIndex', 'export class WatchIndex') + '}';
  const WatchSyncState = { NO_DEVICE: 0, SYNCING: 1, READY: 2, OFFLINE: 3, UNAVAILABLE: 4, ERROR: 5 };
  const Curve = { EaseOut: 0, Linear: 1 };
  const timers = new Map();
  let timerId = 0;
  let refreshCalls = 0;
  let pushRefreshCalls = 0;
  const pushRetryArgs = [];
  const WatchPushState = {
    UNCONFIGURED: 0, DISABLED: 1, STARTING: 2, REGISTERING: 3, ACTIVE: 4, PARTIAL: 5,
    TOKEN_UNAVAILABLE: 6, NETWORK_ERROR: 7
  };
  const context = {
    exports: {}, Scroller: class {}, WatchSnapshot: class {}, WatchSyncState, Curve, Color: { Transparent: 0 },
    WatchPushState, WatchNavigation: { setListener() {} },
    curves: { springMotion: () => 'spring' },
    WatchSyncService: { refresh() { refreshCalls++; return Promise.resolve(); }, setListener() {} },
    WatchPushService: {
      getStatus: () => ({ state: WatchPushState.UNCONFIGURED, totalCount: 0, notificationEnabled: true }),
      start(retryDefaultRegistration = false) {
        pushRefreshCalls++;
        pushRetryArgs.push(retryDefaultRegistration);
        return Promise.resolve();
      }
    },
    setTimeout(handler, delay) { const id = ++timerId; timers.set(id, { handler, delay }); return id; },
    clearTimeout(id) { timers.delete(id); }
  };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const view = new context.exports.WatchIndex();
  const motions = [];
  view.getUIContext = () => ({ animateTo(options, run) { motions.push(options); run(); } });
  view.syncState = WatchSyncState.OFFLINE;
  view.setRefreshPressed(true);
  assert.equal(view.refreshPressed, true);
  assert.equal(motions.at(-1).duration, 70);
  view.setRefreshPressed(false);
  assert.equal(view.refreshPressed, false);
  assert.equal(motions.at(-1).duration, 170);
  view.triggerManualRefresh();
  assert.equal(refreshCalls, 1);
  assert.equal(pushRefreshCalls, 1);
  assert.deepEqual(pushRetryArgs, [true]);
  assert.equal(view.refreshFeedback, true);
  assert.equal(view.refreshSpinning, true);
  assert.equal(view.refreshAngle, 360);
  assert.equal(timers.size, 1);
  assert.equal(motions.at(-1).duration, 760);
  assert.equal(motions.at(-1).curve, Curve.Linear);
  assert.equal(motions.at(-1).iterations, -1);
  assert.equal([...timers.values()][0].delay, 900);
  view.triggerManualRefresh();
  assert.equal(timers.size, 1);
  assert.equal(refreshCalls, 2);
  assert.equal(pushRefreshCalls, 2);
  assert.deepEqual(pushRetryArgs, [true, true]);
  const fired = [...timers.entries()][0];
  timers.delete(fired[0]);
  fired[1].handler();
  assert.equal(view.refreshFeedback, false);
  assert.equal(view.refreshSpinning, false);
  assert.equal(view.refreshAngle, 0);
  assert.equal(motions.at(-1).duration, 0);
  view.syncState = WatchSyncState.SYNCING;
  view.syncRefreshMotion();
  assert.equal(view.refreshAngle, 360);
  view.syncState = WatchSyncState.READY;
  view.syncRefreshMotion();
  assert.equal(view.refreshAngle, 0);
  view.triggerManualRefresh();
  view.onPageHide();
  assert.equal(view.refreshFeedback, false);
  assert.equal(view.refreshPressed, false);
  assert.equal(timers.size, 0);
});

test('手表首页优先显示权限和独立推送状态，手机离线不掩盖已开启的直接推送', () => {
  const file = path.join(root, 'wearable/src/main/ets/pages/Index.ets');
  const source = fs.readFileSync(file, 'utf8').split('  @Builder')[0]
    .replace(/^import .*$/gm, '').replace(/@Entry|@Component|@State/g, '')
    .replace('struct WatchIndex', 'export class WatchIndex') + '}';
  const WatchSyncState = { NO_DEVICE: 0, SYNCING: 1, READY: 2, OFFLINE: 3, UNAVAILABLE: 4, ERROR: 5 };
  const WatchPushState = {
    UNCONFIGURED: 0, DISABLED: 1, STARTING: 2, REGISTERING: 3, ACTIVE: 4, PARTIAL: 5,
    TOKEN_UNAVAILABLE: 6, NETWORK_ERROR: 7
  };
  const context = {
    exports: {}, Scroller: class {}, WatchSnapshot: class {}, WatchSyncState, WatchPushState,
    WatchNavigation: { setListener() {} }, WatchSyncService: {}, WatchPushService: {},
    curves: { springMotion: () => 'spring' },
    formatWatchShortTime: () => '12:34',
    $r: (key, ...args) => args.length > 0 ? `${key}:${args[0]}` : key
  };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const view = new context.exports.WatchIndex();
  view.syncState = WatchSyncState.OFFLINE;
  view.pushTotal = 1;
  view.pushPermission = false;
  assert.equal(view.statusText(), 'app.string.watch_notification_disabled');
  view.pushPermission = true;
  view.pushState = WatchPushState.TOKEN_UNAVAILABLE;
  assert.equal(view.statusText(), 'app.string.watch_push_unavailable');
  view.pushState = WatchPushState.ACTIVE;
  assert.equal(view.statusText(), 'app.string.watch_push_active');
  assert.equal(view.emptyDescription(), 'app.string.watch_empty_active_desc');
  assert.equal(view.statusColor(), 'app.color.watch_accent');
  view.pushState = WatchPushState.PARTIAL;
  assert.equal(view.statusText(), 'app.string.watch_push_partial');
  assert.equal(view.statusColor(), 'app.color.watch_danger');
  view.pushState = WatchPushState.NETWORK_ERROR;
  assert.equal(view.statusText(), 'app.string.watch_push_bind_failed');
  assert.equal(view.emptyDescription(), 'app.string.watch_empty_default_waiting');
  view.pushState = WatchPushState.DISABLED;
  assert.equal(view.statusText(), 'app.string.watch_push_disabled');
  view.pushTotal = 0;
  view.pushState = WatchPushState.UNCONFIGURED;
  view.syncState = WatchSyncState.OFFLINE;
  assert.equal(view.statusText(), 'app.string.watch_not_configured');
  assert.equal(view.emptyDescription(), 'app.string.watch_empty_desc');
  view.syncState = WatchSyncState.READY;
  view.snapshot.generatedAt = 123000;
  assert.equal(view.statusText(), 'app.string.watch_updated_at:12:34');
  let stackIndex = 1;
  let pushes = 0;
  let replacements = 0;
  view.getUIContext = () => ({
    getRouter: () => ({
      getState: () => ({ index: stackIndex }),
      pushUrl: () => { pushes++; return Promise.resolve(); },
      replaceUrl: () => { replacements++; return Promise.resolve(); }
    })
  });
  view.openDetailById('from-home');
  stackIndex = 2;
  view.openDetailById('while-detail-open');
  assert.equal(pushes, 1);
  assert.equal(replacements, 1);
});

test('手表独立推送连续重试三次后提示改用手机，成功绑定后清除提示', () => {
  const file = path.join(root, 'wearable/src/main/ets/pages/Index.ets');
  const source = fs.readFileSync(file, 'utf8').split('  @Builder')[0]
    .replace(/^import .*$/gm, '').replace(/@Entry|@Component|@State/g, '')
    .replace('struct WatchIndex', 'export class WatchIndex') + '}';
  const WatchSyncState = { NO_DEVICE: 0, SYNCING: 1, READY: 2, OFFLINE: 3, UNAVAILABLE: 4, ERROR: 5 };
  const WatchPushState = {
    UNCONFIGURED: 0, DISABLED: 1, STARTING: 2, REGISTERING: 3, ACTIVE: 4, PARTIAL: 5,
    TOKEN_UNAVAILABLE: 6, NETWORK_ERROR: 7
  };
  const timers = new Map();
  let timerId = 0;
  let refreshCalls = 0;
  let pushRefreshCalls = 0;
  let pushState = WatchPushState.TOKEN_UNAVAILABLE;
  let pushPermission = true;
  const context = {
    exports: {}, Scroller: class {}, WatchSnapshot: class {}, WatchSyncState, WatchPushState,
    Curve: { EaseOut: 0, Linear: 1 }, Color: { Transparent: 0 },
    WatchNavigation: { setListener() {} },
    curves: { springMotion: () => 'spring' },
    WatchSyncService: {
      refresh() { refreshCalls++; return Promise.resolve(); },
      getSnapshot: () => ({ messages: [], generatedAt: 0 }),
      getState: () => WatchSyncState.OFFLINE,
      setListener() {}
    },
    WatchPushService: {
      getStatus: () => ({
        state: pushState, totalCount: 1, notificationEnabled: pushPermission, defaultLinkAvailable: false
      }),
      start(retryDefaultRegistration = false) {
        pushRefreshCalls++;
        assert.equal(retryDefaultRegistration, true);
        return Promise.resolve();
      }
    },
    $r: (key, ...args) => args.length > 0 ? `${key}:${args[0]}` : key,
    setTimeout(handler, delay) { const id = ++timerId; timers.set(id, { handler, delay }); return id; },
    clearTimeout(id) { timers.delete(id); }
  };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const view = new context.exports.WatchIndex();
  view.mounted = true;
  view.getUIContext = () => ({ animateTo(_options, run) { run(); } });
  view.syncFromService();
  assert.equal(view.statusText(), 'app.string.watch_push_unavailable');
  assert.equal(view.emptyDescription(), 'app.string.watch_empty_default_waiting');
  view.triggerManualRefresh();
  assert.equal(view.pushRetryCount, 1);
  assert.equal(view.pushPhoneHintVisible, false);
  view.triggerManualRefresh();
  assert.equal(view.pushRetryCount, 2);
  assert.equal(view.pushPhoneHintVisible, false);
  view.refreshFeedback = false;
  assert.equal(view.statusText(), 'app.string.watch_push_unavailable');
  view.triggerManualRefresh();
  assert.equal(view.pushRetryCount, 3);
  assert.equal(view.pushPhoneHintVisible, true);
  assert.equal(refreshCalls, 3);
  assert.equal(pushRefreshCalls, 3);
  view.refreshFeedback = false;
  assert.equal(view.statusText(), 'app.string.watch_push_use_phone');
  assert.equal(view.emptyDescription(), 'app.string.watch_empty_use_phone');
  pushState = WatchPushState.NETWORK_ERROR;
  view.syncFromService();
  assert.equal(view.statusText(), 'app.string.watch_push_use_phone');
  assert.equal(view.emptyDescription(), 'app.string.watch_empty_use_phone');

  // 成功绑定或后续部分成功后清除计数，后续故障重新累计三次。
  pushState = WatchPushState.ACTIVE;
  view.syncFromService();
  assert.equal(view.pushRetryCount, 0);
  assert.equal(view.pushPhoneHintVisible, false);
  assert.equal(view.statusText(), 'app.string.watch_push_active');
  assert.equal(view.emptyDescription(), 'app.string.watch_empty_active_desc');
  pushState = WatchPushState.TOKEN_UNAVAILABLE;
  pushPermission = false;
  view.syncFromService();
  view.triggerManualRefresh();
  assert.equal(view.pushRetryCount, 0);
  assert.equal(view.pushPhoneHintVisible, false);
  view.refreshFeedback = false;
  assert.equal(view.statusText(), 'app.string.watch_notification_disabled');
});

test('手表来源面板复制默认链接并给出成功或失败反馈', async () => {
  const file = path.join(root, 'wearable/src/main/ets/pages/Index.ets');
  const source = fs.readFileSync(file, 'utf8').split('  @Builder')[0]
    .replace(/^import .*$/gm, '').replace(/@Entry|@Component|@State/g, '')
    .replace('struct WatchIndex', 'export class WatchIndex') + '}';
  const timers = new Map();
  let timerId = 0;
  let clipboardSuccess = true;
  let copied = '';
  const WatchSyncState = { NO_DEVICE: 0, SYNCING: 1, READY: 2, OFFLINE: 3, UNAVAILABLE: 4, ERROR: 5 };
  const WatchPushState = {
    UNCONFIGURED: 0, DISABLED: 1, STARTING: 2, REGISTERING: 3, ACTIVE: 4, PARTIAL: 5,
    TOKEN_UNAVAILABLE: 6, NETWORK_ERROR: 7
  };
  const context = {
    exports: {}, Scroller: class {}, WatchSnapshot: class {}, WatchSyncState, WatchPushState,
    WatchNavigation: { setListener() {} },
    WatchSyncService: {},
    WatchPushService: {
      getDefaultLink: () => 'https://timelynotify.oicode.cn/auto-key'
    },
    WatchClipboardService: {
      async copyText(text) {
        copied = text;
        return clipboardSuccess;
      }
    },
    curves: { springMotion: () => 'spring' },
    $r: (key, ...args) => args.length > 0 ? `${key}:${args[0]}` : key,
    setTimeout(handler, delay) { const id = ++timerId; timers.set(id, { handler, delay }); return id; },
    clearTimeout(id) { timers.delete(id); }
  };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const view = new context.exports.WatchIndex();
  view.mounted = true;
  view.defaultLinkAvailable = false;
  assert.equal(view.copyLinkText(), 'app.string.watch_link_unavailable');
  view.defaultLinkAvailable = true;
  assert.equal(view.copyLinkText(), 'app.string.watch_copy_default_link');
  await view.copyDefaultLink();
  assert.equal(copied, 'https://timelynotify.oicode.cn/auto-key');
  assert.equal(view.copyFeedback, 1);
  assert.equal(view.copyLinkText(), 'app.string.watch_link_copied');
  assert.equal(timers.size, 1);
  assert.equal([...timers.values()][0].delay, 1600);
  const fired = [...timers.entries()][0];
  timers.delete(fired[0]);
  fired[1].handler();
  assert.equal(view.copyFeedback, 0);
  clipboardSuccess = false;
  await view.copyDefaultLink();
  assert.equal(view.copyFeedback, 2);
  assert.equal(view.copyLinkText(), 'app.string.watch_copy_link_failed');
  view.resetCopyFeedback();
  assert.equal(view.copyFeedback, 0);
  assert.equal(timers.size, 0);
});

test('手表推送导航保留冷启动目标并在前台直接交付详情', () => {
  const navigation = evaluate(path.join(root, 'wearable/src/main/ets/services/WatchNavigation.ets')).WatchNavigation;
  navigation.requestDetail('cold-start-id');
  assert.equal(navigation.takePending(), 'cold-start-id');
  assert.equal(navigation.takePending(), '');
  let delivered = '';
  navigation.setListener(id => { delivered = id; });
  navigation.requestDetail('warm-id');
  assert.equal(delivered, 'warm-id');
  assert.equal(navigation.takePending(), '');
  navigation.setListener(null);
});

test('手表详情页与首页同样弹性收放标题，通知失效或换版后直接恢复返回入口', () => {
  // 执行详情页真实的方向累计、弹簧切换及失效复位逻辑；原生视口变化另行编译和实机检查。
  const file = path.join(root, 'wearable/src/main/ets/pages/Detail.ets');
  const source = fs.readFileSync(file, 'utf8').split('  @Builder')[0]
    .replace(/^import .*$/gm, '').replace(/@Entry|@Component|@State/g, '')
    .replace('struct WatchDetail', 'export class WatchDetail') + '}';
  const ScrollSource = { DRAG: 0, FLING: 1, EDGE_EFFECT: 2, OTHER_USER_INPUT: 3, SCROLLER: 6 };
  const context = { exports: {}, ScrollSource, Scroller: class {}, curves: { springMotion: () => 'spring' },
    WatchSyncService: {}, display: {}, WatchMessage: { prototype: {} } };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const view = new context.exports.WatchDetail();
  let animations = 0;
  view.getUIContext = () => ({ animateTo(options, run) {
    assert.equal(options.curve, 'spring');
    animations++;
    run();
  } });
  const scroll = (delta, source = ScrollSource.DRAG) => view.trackHeaderScroll(delta, source);
  for (const delta of [3, -2, 3, -2, 8]) scroll(delta);
  assert.equal(view.headerHidden, false);
  scroll(1);
  scroll(11);
  assert.equal(view.headerHidden, true);
  for (const source of [ScrollSource.FLING, ScrollSource.EDGE_EFFECT, ScrollSource.SCROLLER]) scroll(-30, source);
  assert.equal(animations, 1);
  scroll(-2);
  assert.equal(view.headerHidden, true);
  scroll(-4);
  assert.equal(view.headerHidden, false);
  assert.equal(animations, 2);
  scroll(24, ScrollSource.OTHER_USER_INPUT);
  assert.equal(view.headerHidden, true);
  view.resetHeader();
  assert.equal(view.headerHidden, false);
  assert.equal(animations, 3);
});

test('圆屏原生断行保留空行和 Emoji，缩放只随距离变化，长文只渲染可见区域', () => {
  // 用模拟的原生行起点运行实际排版和缩放逻辑，设备排版与滚动另行验收。
  const file = path.join(root, 'wearable/src/main/ets/components/WatchReadingBody.ets');
  const source = fs.readFileSync(file, 'utf8').split('  build() {')[0]
    .replace('@Component', '').replace('export struct', 'export class')
    .replace(/@Prop|@State|@Watch\('resetLayout'\)/g, '') + '}';
  const context = { exports: {}, TextController: class {} };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  const { WatchReadingBody, readingScale } = context.exports;
  const view = new WatchReadingBody();
  const rows = ['中😀文', '', '编号 1', ...Array.from({ length: 600 }, (_, i) => '正文' + i)];
  view.body = rows.join('\n');
  view.viewportHeight = 180;
  const layout = {
    getLineCount: () => rows.length,
    getLineMetrics: i => ({ startIndex: rows.slice(0, i).join('\n').length + 1 })
  };
  view.controller = { getLayoutManager: () => layout };
  const measure = y => view.measure({ globalPosition: { y }, width: 185, height: rows.length * 26 });
  measure(0);
  assert.equal(view.lines.join('\n'), view.body);
  assert.equal(readingScale(0, 180), 1);
  assert.equal(readingScale(-80, 180), readingScale(80, 180));
  assert.ok(readingScale(80, 180) < readingScale(45, 180));
  assert.ok(view.visibleRows().length < 12);
  measure(180 - rows.length * 26);
  assert.equal(view.visibleRows().at(-1), rows.length - 1);
  assert.ok(view.visibleRows().length < 12);
  view.resetLayout();
  assert.equal(view.lines.length, 0);
});
