/* 执行真实弹窗和服务页控制方法；确认框、ArkUI 与存储接口为隔离替身，不使用真实密钥。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const EncryptionKeyState = { READY: 0, MISSING: 1, BLOCKED: 2 };
class EncryptionConfig {
  constructor() { Object.assign(this, { enabled: true, algorithm: 'AES128', mode: 'CBC', padding: 'PKCS7', key: '' }); }
}

/** 只移除组件壳，保留实际方法控制流；提取边界不存在则立即失败。 */
function segment(source, begin, end) {
  const first = source.indexOf(begin), last = source.indexOf(end, first + begin.length);
  assert.ok(first >= 0 && last > first);
  return source.slice(first, last);
}
function harness(body, globals) {
  const context = { exports: {}, $r: id => ({ id }), EncryptionConfig, EncryptionKeyState,
    DOMAIN: 0, TAG: 'test', hilog: { warn() {} }, ...globals };
  const code = ts.transpileModule(`class Harness { getUIContext() { return {}; } ${body} }
    exports.Harness = Harness;`, { compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  } }).outputText;
  vm.runInNewContext(code, context);
  return new context.exports.Harness();
}
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

/** 校验服务使用可观察替身；完整字节与模式校验另由真实服务测试覆盖。 */
function dialogFixture(keyState = EncryptionKeyState.MISSING) {
  const source = fs.readFileSync(path.join(root, 'components/DecryptionSettingsDialog.ets'), 'utf8');
  const state = { confirmed: true, closes: 0, notices: [], calls: [], confirmations: [], saved: true };
  const body = segment(source, '  private async loadConfigDisplay()', '  @Builder') +
    segment(source, '  private buildConfig()', '  private async confirmDanger(') +
    source.slice(source.indexOf('  private async clear():'));
  // 最后一段含组件闭括号，用类壳自身的闭括号替代。
  const dialog = harness(body.slice(0, body.lastIndexOf('}')), {
    showToast: (_ui, res) => state.notices.push(typeof res === 'string' ? res : res.id),
    EncryptionConfigService: { validate: config => config.enabled && Buffer.byteLength(config.key) !== 16 ? 'invalid' : '' }
  });
  Object.assign(dialog, { active: true, configLoaded: true, saving: false, keyState,
    recoverySnapshot: 'target-snapshot', isEncryptionEnabled: true, algorithm: 'AES128', mode: 'CBC',
    paddingValue: 'PKCS7', keyText: 'aaaaaaaaaaaaaaaa', originalKey: '', originalAlgorithm: 'AES128', originalMode: 'CBC',
    controller: { close: () => state.closes++ },
    confirmDanger: async (...args) => { state.confirmations.push(args); return state.confirmed; },
    onRecover: async (...args) => { state.calls.push(['recover', ...args]); return state.saved; },
    onSave: async (...args) => { state.calls.push(['save', ...args]); return state.saved; },
    onClearMissing: async (...args) => { state.calls.push(['clearMissing', ...args]); return state.saved; },
    onClear: async (...args) => { state.calls.push(['clear', ...args]); return state.saved; }
  });
  return { dialog, state };
}

test('缺失恢复即使原 Key 空也先确认，并提交快照及原关闭状态', async () => {
  const { dialog, state } = dialogFixture();
  dialog.isEncryptionEnabled = false;
  await dialog.save();
  assert.equal(state.confirmations.length, 1);
  assert.equal(state.confirmations[0][0].id, 'app.string.decrypt_recover_title');
  assert.equal(state.calls[0][0], 'recover');
  assert.equal(state.calls[0][1].enabled, false);
  assert.equal(state.calls[0][2], 'target-snapshot');
  assert.equal(state.closes, 1);
});

for (const action of ['save', 'clear']) {
  for (const cancelled of [false, true]) {
    test(`${action} 确认等待期间阻止重复，取消或关闭后不提交 ${cancelled}`, async () => {
      const { dialog, state } = dialogFixture();
      const gate = deferred();
      let confirms = 0;
      dialog.confirmDanger = () => { confirms++; return gate.promise; };
      const pending = dialog[action]();
      await dialog.save(); await dialog.clear();
      assert.equal(confirms, 1);
      assert.equal(dialog.saving, true);
      if (!cancelled) dialog.active = false;
      gate.resolve(!cancelled);
      await pending;
      assert.deepEqual(state.calls, []);
      assert.equal(state.closes, 0);
      assert.equal(dialog.saving, false);
    });
  }
}

test('缺失清除使用专用确认及回调；失败保留输入，成功可重试关闭', async () => {
  const { dialog, state } = dialogFixture();
  state.saved = false;
  await dialog.clear();
  assert.equal(state.confirmations[0][1].id, 'app.string.decrypt_missing_clear_message');
  assert.deepEqual(state.calls[0], ['clearMissing', 'target-snapshot']);
  assert.equal(state.closes, 0);
  assert.equal(dialog.keyText, 'aaaaaaaaaaaaaaaa');
  state.saved = true;
  await dialog.clear();
  assert.equal(state.closes, 1);
});

test('不可编辑、未加载和关闭时空 Key 的恢复不会提交或打开确认', async () => {
  for (const blocked of ['blocked', 'unloaded', 'empty']) {
    const { dialog, state } = dialogFixture();
    if (blocked === 'blocked') dialog.keyState = EncryptionKeyState.BLOCKED;
    if (blocked === 'unloaded') dialog.configLoaded = false;
    if (blocked === 'empty') { dialog.isEncryptionEnabled = false; dialog.keyText = ''; }
    await dialog.save();
    if (blocked !== 'empty') await dialog.clear();
    assert.deepEqual(state.calls, []);
    assert.deepEqual(state.confirmations, []);
  }
});

test('正常编辑沿用普通保存及清除，旧 Key 变化仍确认', async () => {
  const { dialog, state } = dialogFixture(EncryptionKeyState.READY);
  dialog.originalKey = 'bbbbbbbbbbbbbbbb';
  await dialog.save();
  assert.equal(state.confirmations[0][0].id, 'app.string.decrypt_confirm_change_title');
  assert.equal(state.calls[0][0], 'save');
  await dialog.clear();
  assert.equal(state.calls[1][0], 'clear');
});

test('异步加载交付配置与缺失快照，关闭后不交付旧结果', async () => {
  for (const active of [true, false]) {
    const { dialog } = dialogFixture();
    const gate = deferred();
    dialog.configLoaded = false;
    dialog.loadEditState = () => gate.promise;
    const pending = dialog.loadConfigDisplay();
    dialog.active = active;
    gate.resolve({ config: new EncryptionConfig(), keyState: EncryptionKeyState.MISSING, recoverySnapshot: 'latest' });
    await pending;
    assert.equal(dialog.configLoaded, active);
    if (active) { assert.equal(dialog.keyText, ''); assert.equal(dialog.recoverySnapshot, 'latest'); }
  }
});

/** 调用真实打开方法捕获组件参数，再改变当前详情，检查所有回调固定原 ID。 */
function serverFixture() {
  const source = fs.readFileSync(path.join(root, 'components/server/ServerList.ets'), 'utf8');
  const state = { servers: [{ id: 'A', deviceKey: 'device-a' }, { id: 'B', deviceKey: 'device-b' }],
    calls: [], retries: [], decrypted: [], notices: [], saved: true, props: null };
  const service = {};
  for (const method of ['getForEditing', 'save', 'remove', 'restoreMissingKey', 'clearMissingKey']) {
    service[method] = async (...args) => { state.calls.push([method, ...args]); return state.saved; };
  }
  const server = harness(segment(source, '  private async openEncryptionDialog()', '  private async handleCopy()'), {
    ServerManager: { getInstance: () => ({ getList: () => state.servers }) }, EncryptionConfigService: service,
    NotifySyncService: { getInstance: () => ({ retryServer: id => state.retries.push(id) }) },
    NotifyMessageService: { getInstance: () => ({ redecryptCachedMessages: async s => state.decrypted.push(s.id) }) },
    DecryptionSettingsDialog: props => { state.props = props; return props; },
    CustomDialogController: class { open() {} }, getDialogMaterial: () => undefined,
    DialogAlignment: { Center: 0 }, Color: { Transparent: 0 }, BlurStyle: { COMPONENT_ULTRA_THIN: 0 },
    AppStorage: { get: () => 0, setOrCreate() {} }, KEY_NOTIFY_REFRESH_SIGNAL: 'refresh',
    showToast: (_ui, resource) => state.notices.push(resource.id)
  });
  Object.assign(server, { targetId: 'A', targetName: 'A', findTarget: () =>
    state.servers.find(s => s.id === server.targetId), currentEncryptionConfig: 'keep' });
  return { server, state };
}

test('所有解密回调固定打开时的服务器，重解密和重试不受切换详情影响', async () => {
  const { server, state } = serverFixture();
  await server.openEncryptionDialog();
  server.targetId = 'B';
  const props = state.props;
  await props.loadEditState();
  await props.onSave(new EncryptionConfig());
  await props.onClear();
  await props.onRecover(new EncryptionConfig(), 'snapshot');
  await props.onClearMissing('snapshot');
  assert.deepEqual(state.calls.map(c => [c[0], c[2]]), [
    ['getForEditing', 'A'], ['save', 'A'], ['remove', 'A'], ['restoreMissingKey', 'A'], ['clearMissingKey', 'A']
  ]);
  assert.deepEqual(state.retries, ['A', 'A', 'A', 'A']);
  assert.deepEqual(state.decrypted, ['A', 'A', 'A', 'A']);
  assert.equal(server.currentEncryptionConfig, 'keep');
});

test('原服务器被移除或恢复失败时不刷新解密通知、不重试同步', async () => {
  for (const removed of [false, true]) {
    const { server, state } = serverFixture();
    await server.openEncryptionDialog();
    if (removed) state.servers = state.servers.filter(s => s.id !== 'A');
    state.saved = false;
    assert.equal(await state.props.onRecover(new EncryptionConfig(), 'snapshot'), false);
    assert.equal(await state.props.onClearMissing('snapshot'), false);
    assert.deepEqual(state.retries, []);
    assert.deepEqual(state.decrypted, []);
    assert.equal(server.currentEncryptionConfig, 'keep');
    if (removed) assert.deepEqual(state.calls, []);
  }
});
