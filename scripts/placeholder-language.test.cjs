/* 转译真实消息模型及缓存查询；语言资源取自仓库，不访问设备数据库。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const root = path.join(__dirname, '../entry/src/main');
const resources = Object.fromEntries(['base', 'en_US'].map(locale => [locale,
  Object.fromEntries(JSON.parse(fs.readFileSync(path.join(root, 'resources', locale, 'element/string.json'), 'utf8'))
    .string.map(item => [item.name, item.value]))]));

/** 独立模型上下文允许在同一实例中切换资源语言和模拟冷启动。 */
function fixture() {
  const state = { locale: 'base', context: true, failResource: false };
  const context = { resourceManager: { getStringSync: id => {
    if (state.failResource) throw new Error('test-resource-unavailable');
    return resources[state.locale][id];
  } } };
  const app = { AppContextStore: { getInstance: () => ({ getContext: () => state.context ? context : null }) } };
  function load(file, mocks) {
    const code = ts.transpileModule(fs.readFileSync(path.join(root, 'ets', file), 'utf8'), {
      compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
    }).outputText;
    const module = { exports: {}, $r: id => ({ id: id.replace('app.string.', '') }), require: name => {
      if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
      return mocks[name];
    } };
    vm.runInNewContext(code, module);
    return module.exports;
  }
  const model = load('model/NotifyMessage.ets', { '../common/AppContextStore': app });
  function message(locale, kind) {
    const m = new model.NotifyMessage();
    Object.assign(m, { encrypted: true, ciphertext: 'test-ciphertext',
      title: resources[locale].nmsg_encryption_title, body: resources[locale][kind], markdown: '**test**' });
    return m;
  }
  return { state, app, load, model, message };
}

for (const source of ['base', 'en_US']) {
  for (const target of ['base', 'en_US']) {
    for (const kind of ['nmsg_missing_key_body', 'nmsg_decryption_failed_body']) {
      test(`${source} 占位切换为 ${target} 后仍识别且保留 ${kind} 原因`, () => {
        const f = fixture();
        const m = f.message(source, kind);
        f.state.locale = target;
        assert.equal(m.isDecryptionFailed(), true);
        assert.equal(m.hasMarkdown(), false);
        m.rematerializePlaceholderText();
        assert.equal(m.title, resources[target].nmsg_encryption_title);
        assert.equal(m.body, resources[target][kind]);
        assert.equal(m.isDecryptionFailed(), true);
        f.state.locale = source;
        m.rematerializePlaceholderText();
        assert.equal(m.body, resources[source][kind]);
      });
    }
  }
}

for (const failure of ['context', 'resource']) {
  test(`英文历史占位在 ${failure} 不可用时仍识别并正确回退中文`, () => {
    const f = fixture();
    f.state.context = failure !== 'context';
    f.state.failResource = failure === 'resource';
    for (const kind of ['nmsg_missing_key_body', 'nmsg_decryption_failed_body']) {
      const m = f.message('en_US', kind);
      assert.equal(m.isDecryptionFailed(), true);
      m.rematerializePlaceholderText();
      assert.equal(m.title, resources.base.nmsg_encryption_title);
      assert.equal(m.body, resources.base[kind]);
    }
  });
}

test('普通正文、无密文及已解密消息不因相似文案被改写', () => {
  const f = fixture();
  for (const change of [{ encrypted: false }, { ciphertext: '' }, { title: 'real title' }, { body: 'real body' }]) {
    const m = Object.assign(f.message('en_US', 'nmsg_missing_key_body'), change);
    const before = { title: m.title, body: m.body, markdown: m.markdown };
    assert.equal(m.isDecryptionFailed(), false);
    m.rematerializePlaceholderText();
    assert.deepEqual({ title: m.title, body: m.body, markdown: m.markdown }, before);
    assert.equal(m.hasMarkdown(), true);
  }
});

test('缓存失败项查询在中文下同时匹配中英文历史并按当前语言返回', async () => {
  const f = fixture();
  const cache = f.load('services/MessageCacheStore.ets', {
    '@kit.ArkData': { relationalStore: {} }, '@kit.PerformanceAnalysisKit': { hilog: { warn() {}, error() {} } },
    '../common/AppContextStore': f.app, '../common/Constant': { DOMAIN: 0 },
    '../model/NotifyMessage': f.model, '../utils/NotifyIdentity': {}
  }).MessageCacheStore;
  const rows = ['base', 'en_US'].flatMap(locale => ['nmsg_missing_key_body', 'nmsg_decryption_failed_body'].map(kind => ({
    title: resources[locale].nmsg_encryption_title, body: resources[locale][kind], kind,
    encrypted: 1, ciphertext: 'test-ciphertext', device_key: 'test-source', archive: 1
  })));
  let closed = false;
  cache.getStore = async () => ({ querySql: async (sql, args) => {
    // 执行真实方法生成的参数化筛选，明确验证 SQL 与模型使用同一完整变体集合。
    assert.match(sql, /encrypted=1 AND ciphertext<>'' AND title IN/);
    assert.equal((sql.match(/\?/g) || []).length, args.length);
    for (const row of rows) { assert.ok(args.includes(row.title)); assert.ok(args.includes(row.body)); }
    assert.equal(args[0], 'test-source');
    assert.equal(args[args.length - 1], 'test-group');
    let index = 0;
    return { goToFirstRow: () => true, goToNextRow: () => ++index < rows.length,
      getColumnIndex: name => name, getLong: name => rows[index][name] || 0,
      getString: name => rows[index][name] || '', close: () => { closed = true; } };
  } });
  const result = await cache.loadDecryptionFailures(['test-source'], 'test-group');
  assert.equal(result.length, 4);
  assert.equal(closed, true);
  result.forEach((m, index) => {
    assert.equal(m.title, resources.base.nmsg_encryption_title);
    assert.equal(m.body, resources.base[rows[index].kind]);
    assert.equal(m.isDecryptionFailed(), true);
  });
});
