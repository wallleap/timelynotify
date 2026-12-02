/* 使用真实建表 SQL、消息模型与查询代码，在独立内存 SQLite 中验证选中导出。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const { DatabaseSync } = require('node:sqlite');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const root = path.join(__dirname, '../entry/src/main/ets');

/** 仅给测试导出实际建表常量，不重写 SQL 或业务逻辑。 */
function load(file, mocks, suffix = '') {
  const source = fs.readFileSync(path.join(root, file), 'utf8') + suffix;
  const context = { exports: {}, require: name => {
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  } };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, context);
  return context.exports;
}

function fixture(t) {
  const app = { AppContextStore: { getInstance: () => ({ getContext: () => null }) } };
  const model = load('model/NotifyMessage.ets', { '../common/AppContextStore': app });
  const identity = load('utils/NotifyIdentity.ets', {});
  const module = load('services/MessageCacheStore.ets', {
    '@kit.ArkData': { relationalStore: {} }, '@kit.PerformanceAnalysisKit': { hilog: { warn() {}, error() {} } },
    '../common/AppContextStore': app, '../common/Constant': { DOMAIN: 0 },
    '../model/NotifyMessage': model, '../utils/NotifyIdentity': identity
  }, '\nexport { SQL_CREATE_MSG };');
  const db = new DatabaseSync(':memory:'); t.after(() => db.close()); db.exec(module.SQL_CREATE_MSG);
  const state = { queries: [], closed: 0, returned: 0, opened: 0, fail: '', failQuery: 1, unavailable: false, hold: null };
  module.MessageCacheStore.getStore = async () => {
    state.opened++; if (state.hold) await state.hold;
    return state.unavailable ? null : { querySql: async (sql, args) => {
      const plans = db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...args).map(row => row.detail);
      state.queries.push({ sql, args: [...args], plans });
      const fail = state.queries.length === state.failQuery ? state.fail : '';
      if (fail === 'query') throw new Error('test-query');
      const rows = db.prepare(sql).all(...args); state.returned += rows.length; let index = 0;
      return { goToFirstRow: () => { if (fail === 'first') throw new Error('test-first'); return rows.length > 0; },
        goToNextRow: () => { if (fail === 'next') throw new Error('test-next'); return ++index < rows.length; },
        getColumnIndex: name => name,
        getString: name => { if (fail === 'field' && name === 'markdown') throw new Error('test-field'); return rows[index][name]; },
        getLong: name => rows[index][name], close: () => { state.closed++; if (fail === 'close') throw new Error('test-close'); } };
    } };
  };
  const insert = db.prepare('INSERT INTO notify_message (device_key,id,timestamp,title,body,markdown,expires_at) VALUES(?,?,?,?,?,?,?)');
  return { db, state, add: (key, id, timestamp = id, expires = 0) => insert.run(key, id, timestamp,
    `test-${id}`, '测试正文🔔', '**Markdown**', expires),
    run: (key, ids) => module.MessageCacheStore.loadAllForExport(key, ids) };
}

test('五万条历史只选两条：只返回目标行并使用复合主键查找', async t => {
  const f = fixture(t); f.db.exec('BEGIN');
  for (let id = 1; id <= 50000; id++) f.add('a', id);
  f.db.exec('COMMIT');
  const rows = await f.run('a', [1, 50000]);
  assert.deepEqual(Array.from(rows, m => m.id), [50000, 1]);
  assert.equal(f.state.returned, 2); assert.equal(f.state.queries.length, 1);
  assert.ok(f.state.queries[0].plans.some(plan => /SEARCH.*device_key=\?.*id=\?/.test(plan)));
  assert.equal(rows[0].markdown, '**Markdown**'); assert.equal(rows[0].body, '测试正文🔔');
});

for (const count of [499, 500, 501, 1001]) {
  test(`${count} 个ID分批后仍按时间及ID排序，而非输入或批次顺序`, async t => {
    const f = fixture(t); const ids = [];
    for (let id = 1; id <= count; id++) { f.add('a', id, id % 3); ids.push(id); }
    const rows = await f.run('a', ids);
    const expected = ids.slice().sort((a, b) => (b % 3) - (a % 3) || b - a);
    assert.deepEqual(Array.from(rows, m => m.id), expected);
    assert.equal(f.state.queries.length, Math.ceil(count / 500));
    assert.equal(f.state.closed, Math.ceil(count / 500));
    assert.ok(f.state.queries.every(query => query.args.length <= 502));
  });
}

test('默认参数保留原有全来源内查询；显式空列表不退化为读取全部', async t => {
  const f = fixture(t); f.add('a', 1); f.add('a', 2); f.add('b', 1);
  assert.deepEqual(Array.from(await f.run('a'), m => m.id), [2, 1]);
  assert.equal((await f.run('a', [])).length, 0);
  assert.equal(f.state.queries.length, 1);
});

test('按来源隔离同ID、去重并排除已过期及已删除记录', async t => {
  const f = fixture(t); f.add('a', 1); f.add('a', 2, 2, 1); f.add('b', 1);
  const rows = await f.run('a', [1, 1, 2, 999]);
  assert.deepEqual(Array.from(rows, m => [m.deviceKey, m.id]), [['a', 1]]);
  assert.equal(f.state.returned, 1);
});

test('非法ID列表不生成无界查询，来源中的SQL片段保持参数值', async t => {
  const f = fixture(t); const key = "a' OR 1=1 --"; f.add(key, 1);
  assert.equal((await f.run('a', [NaN, Infinity, 1.5, 9007199254740992])).length, 0);
  assert.equal(f.state.opened, 0);
  assert.equal((await f.run(key, [1])).length, 1);
  assert.ok(!f.state.queries[0].sql.includes(key));
});

for (const fail of ['query', 'first', 'field', 'next', 'close']) {
  test(`第二批 ${fail} 失败返回 null 而非部分消息，并关闭结果集`, async t => {
    const f = fixture(t); const ids = [];
    for (let id = 1; id <= 501; id++) { f.add('a', id); ids.push(id); }
    f.state.fail = fail; f.state.failQuery = 2;
    assert.equal(await f.run('a', ids), null);
    assert.equal(f.state.closed, fail === 'query' ? 1 : 2);
    f.state.fail = '';
    assert.equal((await f.run('a', ids)).length, 501);
  });
}

test('等待存储初始化期间外部ID数组变化不改变查询快照', async t => {
  const f = fixture(t); f.add('a', 1); f.add('a', 2); let release;
  f.state.hold = new Promise(resolve => { release = resolve; });
  const ids = [1]; const pending = f.run('a', ids); ids.push(2); release();
  assert.deepEqual(Array.from(await pending, m => m.id), [1]);
});

test('数据库不可用仍返回 null，不伪装为没有通知', async t => {
  const f = fixture(t); f.state.unavailable = true;
  assert.equal(await f.run('a', [1]), null);
});
