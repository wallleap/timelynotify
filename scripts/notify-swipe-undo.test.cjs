/* 验证左滑开盖进度、删除阈值与撤销条倒计时比例，无需设备截图。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/components/notify/NotifySwipeDeleteState.ets'), 'utf8');
const sandbox = { exports: {} };
vm.runInNewContext(ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
}).outputText, sandbox);
const {
  SWIPE_DELETE_ACTION_WIDTH,
  SWIPE_DELETE_TRIGGER_DISTANCE,
  SWIPE_DELETE_TOTAL_TRAVEL,
  SWIPE_TRASH_LID_MAX_ANGLE,
  SWIPE_UNDO_DURATION_MS,
  swipeDeleteProgress,
  swipeTrashLidAngle,
  swipeUndoRemainingRatio,
  swipeUndoBatchActive
} = sandbox.exports;
const viewSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/views/NotifyView.ets'), 'utf8');
const cacheSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/services/MessageCacheStore.ets'), 'utf8');
const listSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/components/notify/NotifyMessageList.ets'), 'utf8');
const snackBarSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/components/notify/NotifyUndoSnackBar.ets'), 'utf8');

/** 只提取真实撤销批次方法；页面状态、缓存和计时器使用隔离替身。 */
function method(name) {
  const start = viewSource.indexOf(`  private ${name}(`) >= 0 ? viewSource.indexOf(`  private ${name}(`) :
    viewSource.indexOf(`  private async ${name}(`);
  assert.ok(start >= 0, `缺少方法 ${name}`);
  return viewSource.slice(start, viewSource.indexOf('\n  }', start) + 4);
}

function undoFixture() {
  const state = { writes: [], notices: [], refreshed: 0, handlers: [], timers: new Map(), timerSequence: 0 };
  const context = {
    exports: {}, $r: id => ({ id }),
    showToast: (_ctx, res) => state.notices.push(res.id),
    MessageCacheStore: { restoreMessagesIfAbsent: (deviceKey, messages) =>
      new Promise((resolve, reject) => state.handlers.push({ deviceKey, messages: messages.slice(), resolve, reject })) },
    notifyIdentity: message => JSON.stringify([message.deviceKey, message.id]),
    ServerManager: { getInstance: () => ({ getCurrentServer: () => ({ id: 'a' }) }) },
    swipeUndoBatchActive,
    SWIPE_UNDO_DURATION_MS,
    setTimeout: fn => {
      const id = ++state.timerSequence;
      state.timers.set(id, fn);
      return id;
    },
    clearTimeout: id => state.timers.delete(id),
    hilog: { warn() {} }, DOMAIN: 0, TAG: 'test',
    curves: { springCurve: () => ({}) }
  };
  const names = ['enqueueSwipeUndo', 'enqueueSwipeUndoMessages', 'scheduleSwipeUndoTimer',
    'extendSwipeUndoWindow', 'clearSwipeUndoBatch', 'requeueFailedSwipeUndo', 'cancelSwipeUndo',
    'presentSwipeUndoSnackBar', 'animateSwipeUndoSnackBarIn', 'dismissSwipeUndoSnackBar',
    'hideSwipeUndoSnackBarImmediately', 'restoreSwipeUndoMessages', 'undoSwipeDeletes',
    'isSwipeUndoUiCurrent'];
  vm.runInNewContext(ts.transpileModule(`class UndoHarness { ${names.map(method).join('\n')} }
    exports.UndoHarness = UndoHarness;`, {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText, context);
  const view = new context.exports.UndoHarness();
  Object.assign(view, {
    swipeUndoMessages: [], swipeUndoDeadline: 0, swipeUndoTimer: -1, swipeUndoRestoring: false,
    swipeUndoRestoreToken: 0, undoSnackBarCount: 0, undoSnackBarVisible: false,
    undoSnackBarMounted: false, undoSnackBarShown: false,
    undoSnackBarEnterTimer: -1, undoSnackBarExitTimer: -1,
    holdingHandViewMounted: true, indexPageVisible: true, homeTabIndex: 0,
    viewAll: true, contextActionGeneration: 0, selectionRequestSequence: 0, isEditing: false,
    selectedIds: [], detailPresentationGeneration: 0, showDetail: false,
    getUIContext: () => ({ animateTo: (_options, action) => action() }),
    refreshVisibleAfterSyncPage: async () => { state.refreshed++; }
  });
  return { view, state, message: (key, id) => ({ deviceKey: key, id }) };
}
const flush = () => new Promise(resolve => setImmediate(resolve));

test('删除阈值等于操作区宽度加额外左滑距离', () => {
  assert.equal(SWIPE_DELETE_TOTAL_TRAVEL, SWIPE_DELETE_ACTION_WIDTH + SWIPE_DELETE_TRIGGER_DISTANCE);
  assert.equal(SWIPE_DELETE_TOTAL_TRAVEL, 112);
});

test('滑动进度按绝对位移线性增长并在阈值处封顶', () => {
  assert.equal(swipeDeleteProgress(0), 0);
  assert.equal(swipeDeleteProgress(-56), 0.5);
  assert.equal(swipeDeleteProgress(SWIPE_DELETE_ACTION_WIDTH), 68 / 112);
  assert.equal(swipeDeleteProgress(-SWIPE_DELETE_TOTAL_TRAVEL), 1);
  assert.equal(swipeDeleteProgress(-400), 1);
  assert.equal(swipeDeleteProgress(Number.NaN), 0);
});

test('垃圾桶出现后盖子仍闭合，进入删除区才逐步打开', () => {
  assert.equal(swipeTrashLidAngle(0), 0);
  assert.equal(swipeTrashLidAngle(0.1), 0);
  const actionOnly = SWIPE_DELETE_ACTION_WIDTH / SWIPE_DELETE_TOTAL_TRAVEL;
  assert.equal(swipeTrashLidAngle(actionOnly), 0);
  assert.ok(Math.abs(swipeTrashLidAngle((actionOnly + 1) / 2) - SWIPE_TRASH_LID_MAX_ANGLE * 0.5) < 1e-9);
  assert.equal(swipeTrashLidAngle(1), SWIPE_TRASH_LID_MAX_ANGLE);
  assert.equal(swipeTrashLidAngle(2), SWIPE_TRASH_LID_MAX_ANGLE);
  assert.equal(swipeTrashLidAngle(-1), 0);
  assert.ok(SWIPE_TRASH_LID_MAX_ANGLE > 0);
});

test('撤销条整块背景色随 5 秒窗口线性收缩', () => {
  assert.equal(SWIPE_UNDO_DURATION_MS, 5000);
  assert.equal(swipeUndoRemainingRatio(5000, 0), 1);
  assert.equal(swipeUndoRemainingRatio(5000, 2500), 0.5);
  assert.equal(swipeUndoRemainingRatio(5000, 5000), 0);
  assert.equal(swipeUndoRemainingRatio(5000, 6000), 0);
  assert.equal(swipeUndoRemainingRatio(0, 100), 0);
});

test('撤销批次仅在截止时间之前保持可追加', () => {
  assert.equal(swipeUndoBatchActive(5000, 4999), true);
  assert.equal(swipeUndoBatchActive(5000, 5000), false);
  assert.equal(swipeUndoBatchActive(0, 0), false);
});

test('撤销资格忽略列表刷新推进的选择会话，但仍校验页面与范围', () => {
  const f = undoFixture();
  f.view.selectionRequestSequence = 2;
  f.view.isEditing = true;
  f.view.showDetail = true;
  const request = { viewAll: true, serverId: '' };
  assert.equal(f.view.isSwipeUndoUiCurrent(request), true);
  f.view.homeTabIndex = 1;
  assert.equal(f.view.isSwipeUndoUiCurrent(request), false);
  f.view.homeTabIndex = 0;
  f.view.viewAll = false;
  assert.equal(f.view.isSwipeUndoUiCurrent(request), false);
});

test('连续删除合并数量并重新开始五秒窗口', () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  f.view.swipeUndoDeadline = Date.now() + 1000;
  const deadline = f.view.swipeUndoDeadline;
  f.view.enqueueSwipeUndo(f.message('a', 2));
  const resetDeadline = f.view.swipeUndoDeadline;
  assert.ok(resetDeadline > deadline);
  assert.ok(resetDeadline > Date.now() + 4000);
  f.view.enqueueSwipeUndo(f.message('b', 3));
  f.view.enqueueSwipeUndo(f.message('a', 2));
  assert.ok(f.view.swipeUndoDeadline >= resetDeadline);
  assert.equal(f.view.undoSnackBarCount, 3);
  assert.equal(f.view.undoSnackBarVisible, true);
  assert.deepEqual(Array.from(f.view.swipeUndoMessages, message => message.id), [1, 3, 2]);
});

test('新左滑受理时先续期旧窗口，动画结束后仍能合并为两条', () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  f.view.swipeUndoDeadline = Date.now() + 100;
  const nearExpiry = f.view.swipeUndoDeadline;
  f.view.extendSwipeUndoWindow();
  assert.ok(f.view.swipeUndoDeadline > nearExpiry);
  assert.ok(f.view.swipeUndoDeadline > Date.now() + 4000);
  f.view.enqueueSwipeUndo(f.message('a', 2));
  assert.equal(f.view.undoSnackBarCount, 2);
  assert.deepEqual(Array.from(f.view.swipeUndoMessages, message => message.id), [1, 2]);
});

test('没有可见撤销批次时新左滑不创建空窗口', () => {
  const f = undoFixture();
  f.view.extendSwipeUndoWindow();
  assert.equal(f.view.swipeUndoDeadline, 0);
  assert.equal(f.view.undoSnackBarVisible, false);
});

test('撤销按来源整批写回并在成功后关闭条目', async () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  f.view.enqueueSwipeUndo(f.message('b', 2));
  const pending = f.view.undoSwipeDeletes();
  await flush();
  f.state.handlers[0].resolve({ ok: true, restored: 1, skipped: 0 });
  await flush();
  assert.deepEqual(f.state.handlers.map(item => item.deviceKey), ['a', 'b']);
  f.state.handlers[1].resolve({ ok: true, restored: 1, skipped: 0 });
  await pending;
  assert.equal(f.state.refreshed, 1);
  assert.equal(f.view.swipeUndoMessages.length, 0);
  assert.equal(f.view.undoSnackBarVisible, false);
  assert.deepEqual(f.state.notices, []);
});

test('部分来源写回失败只重排失败来源，不重复成功项', async () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  f.view.enqueueSwipeUndo(f.message('b', 2));
  const pending = f.view.undoSwipeDeletes();
  await flush();
  f.state.handlers[0].resolve({ ok: true, restored: 1, skipped: 0 });
  await flush();
  f.state.handlers[1].resolve({ ok: false, restored: 0, skipped: 0 });
  await pending;
  assert.deepEqual(f.state.notices, ['app.string.notify_undo_failed']);
  assert.deepEqual(Array.from(f.view.swipeUndoMessages, message => message.id), [2]);
  assert.equal(f.view.undoSnackBarCount, 1);
  assert.equal(f.view.undoSnackBarVisible, true);
});

test('撤销点击防重入，同一批只发起一次写回', async () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  const first = f.view.undoSwipeDeletes();
  const second = f.view.undoSwipeDeletes();
  assert.equal(f.state.handlers.length, 1);
  f.state.handlers[0].resolve({ ok: true, restored: 1, skipped: 0 });
  await Promise.all([first, second]);
  assert.equal(f.state.handlers.length, 1);
  assert.equal(f.state.refreshed, 1);
});

test('截止后点击撤销不再写回或刷新', async () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  f.view.swipeUndoDeadline = Date.now() - 1;
  await f.view.undoSwipeDeletes();
  assert.equal(f.state.handlers.length, 0);
  assert.equal(f.state.refreshed, 0);
  assert.equal(f.view.undoSnackBarVisible, false);
});

test('撤销期间新增删除进入独立批次，旧批次完成不得覆盖新条目', async () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  const pending = f.view.undoSwipeDeletes();
  f.view.enqueueSwipeUndo(f.message('b', 2));
  assert.equal(f.view.undoSnackBarCount, 1);
  f.state.handlers[0].resolve({ ok: true, restored: 1, skipped: 0 });
  await pending;
  assert.deepEqual(Array.from(f.view.swipeUndoMessages, message => message.id), [2]);
  assert.equal(f.view.undoSnackBarVisible, true);
});

test('旧撤销失败不并入撤销期间产生的更新批次，也不重启旧窗口', async () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  f.view.swipeUndoDeadline = Date.now() + 1000;
  const oldDeadline = f.view.swipeUndoDeadline;
  const pending = f.view.undoSwipeDeletes();
  f.view.enqueueSwipeUndo(f.message('b', 2));
  const newDeadline = f.view.swipeUndoDeadline;
  f.state.handlers[0].resolve({ ok: false, restored: 0, skipped: 0 });
  await pending;
  assert.notEqual(oldDeadline, newDeadline);
  assert.equal(f.view.swipeUndoDeadline, newDeadline);
  assert.deepEqual(Array.from(f.view.swipeUndoMessages, message => message.id), [2]);
  assert.equal(f.view.undoSnackBarCount, 1);
});

test('撤销删除使用不覆盖现有记录的写回接口', () => {
  assert.match(viewSource, /MessageCacheStore\.restoreMessagesIfAbsent/);
  assert.match(cacheSource, /restoreMessagesIfAbsent[\s\S]*ON_CONFLICT_IGNORE/);
  assert.match(cacheSource, /restoreMessagesIfAbsent[\s\S]*!message\.archive/);
});

test('撤销条覆盖层使用透明命中，按钮点击不穿透到底层列表', () => {
  const start = viewSource.indexOf('if (this.undoSnackBarMounted)');
  assert.ok(start >= 0);
  const overlay = viewSource.slice(start, viewSource.indexOf('\n      }', start) + 8);
  assert.match(overlay,
    /hitTestBehavior\(this\.undoSnackBarShown \? HitTestMode\.Transparent : HitTestMode\.None\)/);
});

test('撤销条入场退场使用弹簧动画并延迟卸载', () => {
  assert.match(viewSource, /animateSwipeUndoSnackBarIn[\s\S]*curves\.springCurve/);
  assert.match(viewSource, /dismissSwipeUndoSnackBar[\s\S]*curves\.springCurve/);
  assert.match(viewSource,
    /dismissSwipeUndoSnackBar[\s\S]*setTimeout[\s\S]*this\.undoSnackBarMounted = false/);
  assert.match(viewSource,
    /\.translate\(\{ y: this\.undoSnackBarShown \? 0 : 22 \}\)[\s\S]*\.opacity\(this\.undoSnackBarShown \? 1 : 0\)/);
  assert.doesNotMatch(snackBarSource, /\.transition\(/);
});

test('左滑直删先起沙再等待删除事务，失败时恢复卡片', () => {
  const start = viewSource.indexOf('  private async performDeleteOne(');
  assert.ok(start >= 0);
  const methodBody = viewSource.slice(start, viewSource.indexOf('\n  }', start) + 4);
  const deletePromise = methodBody.indexOf('const deletePromise');
  const play = methodBody.indexOf('this.sandController.play(rowKey, target, snapshot, true)');
  const awaitDelete = methodBody.indexOf('outcome = await deletePromise');
  assert.ok(deletePromise >= 0 && play > deletePromise && awaitDelete > play);
  assert.match(methodBody, /target\?\.restore\?\.\(\)/);
});

test('直删受理后立即隐藏垃圾桶内容，原生操作区不会停留到沙化结束', () => {
  const firstAction = listSource.indexOf('closeSwipeActions(this.rowSwipeKey(row.message!));');
  const firstDelete = listSource.indexOf('this.onSwipeDelete(row.message!);');
  assert.ok(firstAction >= 0 && firstDelete > firstAction);
  assert.match(listSource,
    /hideSwipeActionContent[\s\S]*hiddenSwipeKeys = \[\.\.\.this\.hiddenSwipeKeys, rowKey\][\s\S]*hiddenSwipeTimers\.set/);
  assert.match(listSource,
    /if \(this\.hiddenSwipeKeys\.indexOf\(rowKey\) >= 0\)[\s\S]*Row\(\)\.width\(SWIPE_DELETE_ACTION_WIDTH\)/);
});

test('离页作废在途撤销，迟到写回不刷新当前界面', async () => {
  const f = undoFixture();
  f.view.enqueueSwipeUndo(f.message('a', 1));
  const pending = f.view.undoSwipeDeletes();
  f.view.cancelSwipeUndo();
  f.state.handlers[0].resolve({ ok: true, restored: 1, skipped: 0 });
  await pending;
  assert.equal(f.state.refreshed, 0);
  assert.equal(f.view.undoSnackBarVisible, false);
});
