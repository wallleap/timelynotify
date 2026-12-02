/* 执行设备测试源码，回归负向断言不会把环境错误当作密码校验成功；不替代 Harmony 原生运行。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const crypto = require('node:crypto');
const assert = require('node:assert/strict');
const test = require('node:test');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');

/** Node 密码实现仅作测试套件的对照环境，验证向量及断言流程，不模拟原生测试通过。 */
function decrypt(config, encoded, iv, options) {
  if (options.unsupported) throw new Error('当前设备不支持端到端解密所需的加密能力');
  if (config.mode !== 'ECB' && Buffer.byteLength(iv) !== (config.mode === 'CBC' ? 16 : 12)) {
    throw new Error(options.wrongIvError ? 'unrelated failure' :
      `${config.mode} IV 必须为 ${config.mode === 'CBC' ? 16 : 12} 个 UTF-8 字节`);
  }
  const data = Buffer.from(encoded, 'base64');
  const decipher = crypto.createDecipheriv(`aes-${config.algorithm.slice(3)}-${config.mode.toLowerCase()}`,
    Buffer.from(config.key), config.mode === 'ECB' ? null : Buffer.from(iv));
  if (config.mode === 'GCM') decipher.setAuthTag(data.subarray(-16));
  try {
    return JSON.parse(Buffer.concat([decipher.update(config.mode === 'GCM' ? data.subarray(0, -16) : data),
      decipher.final()]).toString('utf8'));
  } catch (error) {
    if (options.acceptTamper && config.mode === 'GCM') return { title: 'T', body: 'B', inboxContent: ['1', '2'] };
    throw error;
  }
}

/** 注册真实设备测试源码中的钩子和用例；运行错误由 Node 断言如实抛出。 */
function suite(options = {}) {
  const hooks = [];
  const cases = new Map();
  const mocks = {
    '@ohos/hypium': {
      describe: (_name, fn) => fn(), beforeAll: fn => hooks.push(fn),
      it: (name, _flags, fn) => { assert.ok(!cases.has(name)); cases.set(name, fn); },
      expect: value => ({ assertTrue: () => assert.equal(value, true),
        assertFalse: () => assert.equal(value, false), assertEqual: expected => assert.equal(value, expected) })
    },
    '@kit.ArkTS': { util: { Base64Helper: class {
      decodeSync(value) { return new Uint8Array(Buffer.from(value, 'base64')); }
      encodeToStringSync(value) { return Buffer.from(value).toString('base64'); }
    } } },
    '../../../main/ets/model/EncryptionConfig': { EncryptionConfig: class {} },
    '../../../main/ets/services/EncryptionConfigService': { EncryptionConfigService: {
      expectedKeyBytes: algorithm => Number(algorithm.slice(3)) / 8,
      utf8Length: value => Buffer.byteLength(value),
      generateKey: algorithm => crypto.randomBytes(Number(algorithm.slice(3)) / 8).toString('base64url')
        .slice(0, Number(algorithm.slice(3)) / 8)
    } },
    '../../../main/ets/services/MessageCryptoService': { MessageCryptoService: {
      decrypt: async (config, encoded, iv) => decrypt(config, encoded, iv, options)
    } }
  };
  const source = fs.readFileSync(path.resolve(__dirname, '../entry/src/ohosTest/ets/test/Crypto.test.ets'), 'utf8');
  const code = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const context = { exports: {}, Uint8Array, Error, canIUse: () => options.capabilities !== false,
    require: name => { assert.ok(name in mocks, `未声明边界 ${name}`); return mocks[name]; } };
  vm.runInNewContext(code, context);
  context.exports.default();
  return { hooks, cases };
}

test('设备套件包含九组独立向量、随机密钥及三个负向用例，对照环境均执行通过', async () => {
  const { hooks, cases } = suite();
  assert.equal(cases.size, 13);
  for (const algorithm of ['AES128', 'AES192', 'AES256']) {
    for (const mode of ['CBC', 'ECB', 'GCM']) assert.ok(cases.has(`decrypts${algorithm}${mode}`));
  }
  for (const hook of hooks) await hook();
  for (const fn of cases.values()) await fn();
});

test('设备缺少能力时前置检查失败，不静默跳过', () => {
  for (const hook of suite({ capabilities: false }).hooks) assert.throws(hook);
});

test('即使能力报告正常，正常解密抛环境错误也不能使负向用例通过', async () => {
  const { cases } = suite({ unsupported: true });
  for (const name of ['rejectsInvalidCBCIv', 'rejectsInvalidGCMIv', 'rejectsTamperedGcmTag']) {
    await assert.rejects(cases.get(name), /不支持/);
  }
});

test('正常解密成功但 IV 路径报错原因无关时，精确断言失败', async () => {
  const { cases } = suite({ wrongIvError: true });
  for (const name of ['rejectsInvalidCBCIv', 'rejectsInvalidGCMIv']) await assert.rejects(cases.get(name));
});

test('篡改标签被错误接受时，设备负向用例必须失败', async () => {
  await assert.rejects(suite({ acceptTamper: true }).cases.get('rejectsTamperedGcmTag'));
});
