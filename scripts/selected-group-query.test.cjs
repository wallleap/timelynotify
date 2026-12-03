/* 真实 ArkTS 查询在独立内存 SQLite 上执行，不打开应用数据库、不安装依赖。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const { DatabaseSync } = require('node:sqlite');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/services/MessageCacheStore.ets'), 'utf8');

/** 只替换 RDB ResultSet 边界，SQL、参数、分批与计数均来自实际服务。 */
function fixture(t) {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  db.exec('CREATE TABLE notify_message (device_key TEXT NOT NULL, id INTEGER NOT NULL, group_key TEXT NOT NULL, PRIMARY KEY(device_key,id))');
  const state = { queries: [], returned: 0, closed: 0, opened: 0, fail: '', failQuery: 1, unavailable: false };
  const module = { exports: {}, require: name => {
    const mocks = { '@kit.ArkData': { relationalStore: {} }, '@kit.PerformanceAnalysisKit': { hilog: { warn() {} } },
      '../common/AppContextStore': {}, '../common/Constant': { DOMAIN: 0 }, '../model/NotifyMessage': {},
      '../utils/NotifyIdentity': {} };
    if (!(name in mocks)) throw new Error(`缺少 Mock: ${name}`);
    return mocks[name];
  } };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText, module);
  const cache = module.exports.MessageCacheStore;
  cache.getStore = async () => {
    state.opened++;
    return state.unavailable ? null : { querySql: async (sql, args) => {
      assert.match(sql, /^SELECT /);
      const plans = db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...args).map(row => row.detail);
      state.queries.push({ sql, args: [...args], plans });
      const fail = state.queries.length === state.failQuery ? state.fail : '';
      if (fail === 'query') throw new Error('test-query');
      const rows = db.prepare(sql).all(...args);
      state.returned += rows.length;
      let index = 0;
      return { goToFirstRow: () => { if (fail === 'first') throw new Error('test-first'); return rows.length > 0; },
        goToNextRow: () => { if (fail === 'next') throw new Error('test-next'); return ++index < rows.length; },
        getColumnIndex: name => { if (fail === 'column') throw new Error('test-column'); return name; },
        getString: name => { if (fail === 'group' && name === 'group_key') throw new Error('test-group'); return rows[index][name]; },
        getLong: name => { if (fail === 'count' && name === 'cnt') throw new Error('test-count'); return rows[index][name]; },
        close: () => { state.closed++; if (fail === 'close') throw new Error('test-close'); } };
    } };
  };
  const insert = db.prepare('INSERT INTO notify_message VALUES(?,?,?)');
  return { db, state, cache, add: (key, id, group) => insert.run(key, id, group),
    run: (keys, ids) => cache.getSelectedGroupCounts(keys, ids) };
}
const identity = (key, id) => JSON.stringify([key, id]);
// VM 的 Map entry 数组属于另一 JS realm，转为宿主数组后比较实际键和值。
const entries = map => Array.from(map, ([key, value]) => [key, value]).sort(([a], [b]) => a.localeCompare(b));

test('跨来源同 ID 保持隔离，同名组跨来源合计，重复选择只计一次', async t => {
  const f = fixture(t);
  f.add('a', 1, 'shared'); f.add('b', 1, 'shared'); f.add('b', 2, 'other'); f.add('hidden', 1, 'hidden');
  const result = await f.run(['a', 'b', 'a'], [identity('a', 1), identity('b', 1), identity('b', 2),
    identity('hidden', 1), identity('a', 1), identity('a', 999)]);
  assert.deepEqual(entries(result), [['other', 1], ['shared', 2]]);
  assert.equal(f.state.queries.length, 2);
  assert.equal(f.state.closed, 2);
});

test('五万条历史只选两条时按复合主键查找，返回分组计数而不是历史行', async t => {
  const f = fixture(t);
  f.db.exec('BEGIN');
  for (let id = 1; id <= 50000; id++) f.add('a', id, id % 2 ? 'odd' : 'even');
  f.db.exec('COMMIT');
  const result = await f.run(['a'], [identity('a', 1), identity('a', 50000)]);
  assert.deepEqual(entries(result), [['even', 1], ['odd', 1]]);
  assert.equal(f.state.returned, 2);
  assert.equal(f.state.queries.length, 1);
  assert.match(f.state.queries[0].sql, /COUNT\(\*\).*GROUP BY group_key/);
  assert.ok(f.state.queries[0].plans.some(plan => /SEARCH.*device_key=\?.*id=\?/.test(plan)));
  assert.ok(f.state.queries[0].plans.every(plan => !/SCAN notify_message/.test(plan)));
});

for (const count of [499, 500, 501, 1001]) {
  test(`${count} 条已选身份按每来源最多500个ID分批且跨批累加`, async t => {
    const f = fixture(t);
    const selected = [];
    for (let id = 1; id <= count; id++) { f.add('a', id, 'same'); selected.push(identity('a', id)); }
    const result = await f.run(['a'], selected);
    assert.deepEqual(entries(result), [['same', count]]);
    assert.equal(f.state.queries.length, Math.ceil(count / 500));
    assert.equal(f.state.closed, Math.ceil(count / 500));
    assert.ok(f.state.queries.every(query => query.args.length <= 501));
    assert.equal(f.state.returned, Math.ceil(count / 500));
  });
}

test('空组、已删除身份、带引号及SQL片段的来源均使用原值参数匹配', async t => {
  const f = fixture(t); const key = 'source\' OR 1=1 --';
  f.add(key, 1, ''); f.add('other', 1, 'must-not-count');
  assert.deepEqual(entries(await f.run([key], [identity(key, 1), identity(key, 2)])), [['', 1]]);
  assert.ok(f.state.queries.every(query => !query.sql.includes(key)));
});

test('无效、非规范及不可见身份不打开数据库或生成无界查询', async t => {
  const f = fixture(t);
  const ids = ['bad-json', '{}', '["a"]', '["a","1"]', '["a",1,2]', '["a",1.5]',
    '["a",9007199254740992]', '[ "a",1 ]', identity('hidden', 1)];
  assert.equal((await f.run(['a'], ids)).size, 0);
  assert.equal((await f.run([], [identity('a', 1)])).size, 0);
  assert.equal((await f.run(['a'], [])).size, 0);
  assert.equal(f.state.opened, 0);
});

for (const fail of ['query', 'first', 'column', 'group', 'count', 'next', 'close']) {
  test(`第二批 ${fail} 失败不返回部分计数，并释放已取得的结果集`, async t => {
    const f = fixture(t); const ids = [];
    for (let id = 1; id <= 501; id++) { f.add('a', id, 'same'); ids.push(identity('a', id)); }
    f.state.fail = fail; f.state.failQuery = 2;
    assert.equal(await f.run(['a'], ids), null);
    assert.equal(f.state.closed, fail === 'query' ? 1 : 2);
    f.state.fail = '';
    assert.deepEqual(entries(await f.run(['a'], ids)), [['same', 501]]);
  });
}

test('存储不可用返回失败，正常无匹配返回空计数', async t => {
  const f = fixture(t); f.state.unavailable = true;
  assert.equal(await f.run(['a'], [identity('a', 1)]), null);
  assert.equal(f.state.queries.length, 0);
  f.state.unavailable = false;
  assert.deepEqual(entries(await f.run(['a'], [identity('a', 1)])), []);
  assert.equal(f.state.closed, 1);
});
