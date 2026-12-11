/* 执行实际分页工具和数据源，ArkUI 行组件由设备验收覆盖。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');

function loadLogic(file, context = {}) {
  const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/notify', file), 'utf8');
  const sandbox = {
    exports: {},
    require(name) {
      assert.equal(name, '../../utils/NotifyIdentity');
      return { notifyIdentity: message => `${message.source}:${message.id}` };
    },
    ...context
  };
  // ArkUI build 块由 Hvigor 编译。这里仅执行普通 ArkTS 分页逻辑。
  const logic = source.split('/** 外层按正常尺寸报告可见性')[0];
  vm.runInNewContext(ts.transpileModule(logic, {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText, sandbox);
  return sandbox.exports;
}

const { isWithinNotifyPrefetchRange } = loadLogic('NotifyPagination.ets');
const { NotifyListDataSource } = loadLogic('NotifyListDataSource.ets');
const first = { source: 'a', id: 1 };
const second = { source: 'b', id: 1 };
const third = { source: 'b', id: 2 };

test('按当前可视卡片数提前一屏加载，忽略首尾占位及空列表', () => {
  assert.equal(isWithinNotifyPrefetchRange(50, 39, 44), true);
  assert.equal(isWithinNotifyPrefetchRange(50, 38, 43), false);
  assert.equal(isWithinNotifyPrefetchRange(50, 45, 47), true);
  assert.equal(isWithinNotifyPrefetchRange(3, 0, 5), true);
  assert.equal(isWithinNotifyPrefetchRange(0, 0, 1), false);
  assert.equal(isWithinNotifyPrefetchRange(50, 0, 0), false);
});

test('按复合身份错开入场，回滚时不重播，清空分页状态后独立计时', () => {
  let now = 1000;
  const { NotifyPageEntrance } = loadLogic('NotifyPagination.ets', { Date: { now: () => now } });
  const entrance = new NotifyPageEntrance();
  entrance.add([first, second, third]);
  assert.equal(entrance.takeDelay('a:1'), 0);
  assert.equal(entrance.takeDelay('b:1'), 50);
  assert.equal(entrance.takeDelay('a:1'), -1);
  now += 80;
  assert.equal(entrance.takeDelay('b:2'), 20);
  entrance.clear();
  entrance.add([third]);
  assert.equal(entrance.takeDelay('b:2'), 0);
});

test('追加页只发末尾新增事件，并拒绝首部换序或未标记为分页的数据', () => {
  const { NotifyPageEntrance } = loadLogic('NotifyPagination.ets');
  const entrance = new NotifyPageEntrance();
  const source = new NotifyListDataSource();
  source.syncFlatMessages([first], entrance);
  const priorRow = source.getData(0);
  const events = [];
  source.registerDataChangeListener({
    onDataAdd: index => events.push(['add', index, source.getData(index).key]),
    onDataChange: index => events.push(['change', index]),
    onDataDelete: index => events.push(['delete', index]),
    onDataReloaded: () => events.push(['reload'])
  });
  assert.equal(source.tryAppendFlatPage([first, second], entrance), false);
  entrance.add([second, third]);
  assert.equal(source.tryAppendFlatPage([second, first, third], entrance), false);
  source.syncFlatMessages([{ ...first }, second, third], entrance);
  assert.equal(source.getData(0), priorRow);
  assert.deepEqual(events, [['add', 1, 'message:b:1'], ['add', 2, 'message:b:2']]);
});
