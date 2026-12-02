/* 转译真实语言服务，模拟 Preferences 内存／磁盘和系统语言，不改变宿主语言。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/services/LanguageService.ets'), 'utf8');

/** 写失败可发生在 put 后或 flush 后，覆盖失败不代表存储完全未变的边界。 */
function fixture() {
  const state = { memory: 'zh-Hans', disk: 'zh-Hans', runtime: 'zh-Hans', system: 'en-US',
    writes: [], applies: [], signal: 0, failures: [], applyFails: false, hold: null, readCount: 0 };
  const service = { exports: {}, require: name => {
    const mocks = {
      '@kit.LocalizationKit': { i18n: { System: {
        setAppPreferredLanguage: language => {
          state.applies.push(language);
          if (state.applyFails) throw new Error('test-apply');
          state.runtime = language;
        }, getSystemLanguage: () => state.system
      } } }, '@kit.PerformanceAnalysisKit': { hilog: { warn() {} } },
      '../utils/PreferencesUtil': { PreferencesUtil: {
        getString: async () => { state.readCount++; return state.memory; },
        putString: async (_ctx, key, value) => {
          assert.equal(key, 'app_language');
          state.writes.push(value);
          state.memory = value;
          if (state.hold) await state.hold;
          const failure = state.failures.shift();
          if (failure === 'throw') throw new Error('test-write');
          if (failure !== 'before-flush') state.disk = value;
          return !failure;
        }
      } }, '../common/AppContextStore': { AppContextStore: { getInstance: () => ({ getContext: () => ({}) }) } },
      '../common/Constant': { DOMAIN: 0, KEY_LANGUAGE_REFRESH_SIGNAL: 'language-signal' }
    };
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  }, AppStorage: { get: () => state.signal, setOrCreate: (_key, value) => { state.signal = value; } } };
  const code = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  vm.runInNewContext(code, service);
  return { state, language: service.exports.LanguageService };
}

for (const failure of ['before-flush', 'after-flush', 'throw']) {
  test(`写入 ${failure} 失败时保持运行语言、恢复旧偏好且不发刷新信号`, async () => {
    const f = fixture();
    f.state.failures = [failure];
    assert.equal(await f.language.setLanguage('en-US'), false);
    assert.equal(f.state.runtime, 'zh-Hans');
    assert.equal(f.state.memory, 'zh-Hans');
    assert.equal(f.state.disk, 'zh-Hans');
    assert.equal(f.state.signal, 0);
    assert.equal(f.state.applies.length, 0);
    assert.deepEqual(f.state.writes, ['en-US', 'zh-Hans']);
  });
}

test('写盘完成前不调用系统切换，成功后仅刷新一次', async () => {
  const f = fixture();
  let release;
  f.state.hold = new Promise(resolve => { release = resolve; });
  const pending = f.language.setLanguage('en-US');
  for (let tick = 0; !f.state.writes.length && tick < 20; tick++) await Promise.resolve();
  assert.equal(f.state.writes.length, 1);
  assert.equal(f.state.runtime, 'zh-Hans');
  assert.equal(f.state.signal, 0);
  release();
  assert.equal(await pending, true);
  assert.equal(f.state.disk, 'en-US');
  assert.equal(f.state.runtime, 'en-US');
  assert.equal(f.state.signal, 1);
});

test('跟随系统保存 default，再立即应用系统语言；重启仍读取 default', async () => {
  const f = fixture();
  assert.equal(await f.language.setLanguage('default'), true);
  assert.equal(f.state.disk, 'default');
  assert.equal(f.state.runtime, 'en-US');
  assert.deepEqual(f.state.applies, ['default', 'en-US']);
  assert.equal(await f.language.getSavedLanguage(), 'default');
  await f.language.applySavedLanguage();
  assert.equal(f.state.runtime, 'default');
});

test('系统拒绝切换时恢复旧偏好，不发成功刷新信号', async () => {
  const f = fixture();
  f.state.applyFails = true;
  assert.equal(await f.language.setLanguage('en-US'), false);
  assert.equal(f.state.disk, 'zh-Hans');
  assert.equal(f.state.memory, 'zh-Hans');
  assert.equal(f.state.runtime, 'zh-Hans');
  assert.equal(f.state.signal, 0);
});

test('跟随系统写入失败时不清除运行偏好，也不应用系统语言', async () => {
  const f = fixture();
  f.state.failures = ['after-flush'];
  assert.equal(await f.language.setLanguage('default'), false);
  assert.equal(f.state.runtime, 'zh-Hans');
  assert.equal(f.state.disk, 'zh-Hans');
  assert.equal(f.state.applies.length, 0);
  assert.equal(f.state.signal, 0);
});

test('系统切换及恢复失败后，下次先恢复旧偏好再应用新选择', async () => {
  const f = fixture();
  f.state.applyFails = true;
  f.state.failures = [undefined, 'before-flush'];
  assert.equal(await f.language.setLanguage('en-US'), false);
  assert.equal(f.state.disk, 'en-US');
  assert.equal(f.state.runtime, 'zh-Hans');
  f.state.applyFails = false;
  assert.equal(await f.language.setLanguage('default'), true);
  assert.deepEqual(f.state.writes, ['en-US', 'zh-Hans', 'zh-Hans', 'default']);
  assert.equal(f.state.disk, 'default');
  assert.equal(f.state.signal, 1);
});

test('恢复也失败时禁止新切换，恢复成功后才保存后续选择', async () => {
  const f = fixture();
  f.state.failures = ['after-flush', 'before-flush', 'before-flush'];
  assert.equal(await f.language.setLanguage('en-US'), false);
  assert.equal(f.state.disk, 'en-US');
  assert.equal(await f.language.setLanguage('default'), false);
  assert.deepEqual(f.state.writes, ['en-US', 'zh-Hans', 'zh-Hans']);
  assert.equal(f.state.runtime, 'zh-Hans');
  assert.equal(f.state.signal, 0);
  assert.equal(await f.language.setLanguage('default'), true);
  assert.deepEqual(f.state.writes, ['en-US', 'zh-Hans', 'zh-Hans', 'zh-Hans', 'default']);
  assert.equal(f.state.disk, 'default');
  assert.equal(f.state.runtime, 'en-US');
  assert.equal(f.state.signal, 1);
});

test('保存期间的并发切换返回失败，不插入第二次写入或过时回滚', async () => {
  const f = fixture();
  let release;
  f.state.hold = new Promise(resolve => { release = resolve; });
  const first = f.language.setLanguage('en-US');
  for (let tick = 0; !f.state.writes.length && tick < 20; tick++) await Promise.resolve();
  assert.equal(await f.language.setLanguage('default'), false);
  assert.equal(f.state.writes.length, 1);
  release();
  assert.equal(await first, true);
  assert.equal(f.state.disk, 'en-US');
  assert.equal(f.state.runtime, 'en-US');
  assert.equal(f.state.signal, 1);
});

test('非法语言不触碰系统或存储，失败后可继续合法切换', async () => {
  const f = fixture();
  assert.equal(await f.language.setLanguage('invalid-test-language'), false);
  assert.equal(f.state.writes.length, 0);
  assert.equal(f.state.applies.length, 0);
  assert.equal(await f.language.setLanguage('en-US'), true);
});
