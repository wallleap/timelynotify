/* 对照真实 workflow 命令执行隔离的 Hvigor 替身，验证退出码及报告失效边界。 */
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { validateReport } = require('../.github/scripts/check-hypium-result.cjs');
const root = path.resolve(__dirname, '..');
const reportPath = 'entry/.test/default/intermediates/test/coverage_data/test_result.txt';
const successful = 'class=fixture\ntest=passes\nresult=Success\n' +
  'Tests run: 1, Failure: 0, Error: 0, Pass: 1, Ignore: 0\n';

/** 只读取指定步骤，并执行其实际 run 内容，避免回归只覆盖脱离 workflow 的副本。 */
function workflowStep() {
  const workflow = fs.readFileSync(path.join(root, '.github/workflows/build-check.yml'), 'utf8');
  const block = workflow.split('      - name: 运行本地单元测试（Hypium）\n')[1]?.split('\n      - name:')[0];
  assert.ok(block, 'Hypium 步骤必须存在');
  assert.match(block, /^        if: matrix\.build_mode == 'debug'$/m);
  assert.match(block, /^        timeout-minutes: 10$/m);
  assert.doesNotMatch(block, /continue-on-error/);
  const command = /^        run: (.+)$/m.exec(block)?.[1];
  assert.ok(command, '步骤必须调用可测试脚本');
  return command;
}

/** 临时仓库与假报告均不接触应用库或真实构建输出；路径含空格以验证引用。 */
function runStep({ result = successful, exitCode = 0, declaration = 'root', stale = false, platform = 'Darwin' } = {}) {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'hypium ci '));
  try {
    fs.mkdirSync(path.join(fixture, '.github/scripts'), { recursive: true });
    fs.mkdirSync(path.join(fixture, 'entry'), { recursive: true });
    for (const file of ['run-hypium-tests.sh', 'check-hypium-result.cjs']) {
      fs.copyFileSync(path.join(root, '.github/scripts', file), path.join(fixture, '.github/scripts', file));
    }
    if (declaration !== 'none') {
      fs.writeFileSync(path.join(fixture, declaration === 'root' ? 'oh-package.json5' : 'entry/oh-package.json5'),
        '{ "devDependencies": { "@ohos/hypium": "1.0.25" } }');
    }
    if (stale) {
      fs.mkdirSync(path.dirname(path.join(fixture, reportPath)), { recursive: true });
      fs.writeFileSync(path.join(fixture, reportPath), successful);
    }
    if (platform) {
      fs.writeFileSync(path.join(fixture, 'uname'), `#!/bin/sh\nprintf '%s\\n' ${platform}\n`, { mode: 0o700 });
    }
    const hvigor = path.join(fixture, 'fake hvigor');
    fs.writeFileSync(hvigor, `#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');
require('node:assert/strict').deepEqual(process.argv.slice(2),
  ['test', '--mode', 'module', '-p', 'product=default', '-p', 'module=entry@default', '--no-daemon']);
fs.writeFileSync('was-called', 'yes');
if (process.env.FIXTURE_RESULT !== 'MISSING') {
  const file = ${JSON.stringify(reportPath)};
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, process.env.FIXTURE_RESULT);
}
process.exit(Number(process.env.FIXTURE_EXIT));
`, { mode: 0o700 });
    const completed = spawnSync('bash', ['-e', '-o', 'pipefail', '-c', workflowStep()], {
      cwd: fixture, encoding: 'utf8', timeout: 10000,
      env: { ...process.env, PATH: `${fixture}${path.delimiter}${process.env.PATH}`,
        HVIGORW: hvigor, FIXTURE_RESULT: result === null ? 'MISSING' : result,
        FIXTURE_EXIT: String(exitCode) }
    });
    assert.ifError(completed.error);
    return { status: completed.status, output: completed.stdout + completed.stderr,
      called: fs.existsSync(path.join(fixture, 'was-called')) };
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
}

test('成功报告逐项及汇总一致，支持 CRLF 和多个套件', () => {
  assert.equal(validateReport(successful.replaceAll('\n', '\r\n')), 1);
  const combined = successful.split('Tests run:')[0] +
    'class=second\ntest=passes\nresult=Success\nTests run: 2, Failure: 0, Error: 0, Pass: 2, Ignore: 0';
  assert.equal(validateReport(combined), 2);
});

// 这些报告必须被拒绝，包含伪装成构建成功的失败、空报告及截断／未知版本状态。
const invalidReports = {
  empty: '',
  zeroTests: 'Tests run: 0, Failure: 0, Error: 0, Pass: 0, Ignore: 0',
  failure: 'class=f\ntest=x\nError in x\n    at fixture:1\nresult=Failure\nTests run: 1, Failure: 1, Error: 0, Pass: 0, Ignore: 0',
  error: successful.replace('result=Success', 'result=Error').replace('Error: 0, Pass: 1', 'Error: 1, Pass: 0'),
  ignore: successful.replace('result=Success', 'result=Ignore').replace('Pass: 1, Ignore: 0', 'Pass: 0, Ignore: 1'),
  unknownStatus: successful.replace('result=Success', 'result=Skipped'),
  missingSummary: successful.split('Tests run:')[0],
  missingResult: successful.replace('result=Success\n', ''),
  countMismatch: successful.replace('Tests run: 1', 'Tests run: 2'),
  summaryHidesFailure: successful.replace('result=Success', 'result=Failure'),
  resultWithoutCase: successful.replace('test=passes\n', ''),
  duplicateCase: successful.replace('Tests run:', 'test=passes\nresult=Success\nTests run:'),
  contentAfterSummary: successful + 'test=unfinished\n',
  caseWithoutSuite: successful.replace('class=fixture\n', '')
};
for (const [name, report] of Object.entries(invalidReports)) {
  test(`拒绝无效报告：${name}`, () => assert.throws(() => validateReport(report)));
}

test('真实 workflow 步骤对根目录或 entry 的依赖声明执行测试并验证成功', () => {
  for (const declaration of ['root', 'entry']) {
    const result = runStep({ declaration });
    assert.equal(result.status, 0, result.output);
    assert.equal(result.called, true);
    assert.match(result.output, /1\/1 项成功/);
  }
});

test('Hvigor 非零退出即使写了成功报告也保持原失败退出码', () => {
  const result = runStep({ exitCode: 23 });
  assert.equal(result.status, 23, result.output);
});

test('Hvigor 零退出但报告失败，真实 workflow 步骤必须失败', () => {
  const result = runStep({ result: invalidReports.failure });
  assert.equal(result.status, 1, result.output);
  assert.match(result.output, /结果校验失败/);
});

test('零退出但空报告、无报告或截断报告均失败，不能复用旧报告', () => {
  for (const result of ['', null, invalidReports.missingSummary]) {
    const actual = runStep({ result, stale: true });
    assert.equal(actual.status, 1, actual.output);
    assert.equal(actual.called, true);
  }
});

test('Linux 平台按官方限制明确跳过，不调用 Hvigor', () => {
  const result = runStep({ platform: 'Linux' });
  assert.equal(result.status, 0, result.output);
  assert.equal(result.called, false);
  assert.match(result.output, /暂不支持 Linux/);
});

test('缺少 Hypium 声明保留跳过，不调用 Hvigor', () => {
  const result = runStep({ declaration: 'none' });
  assert.equal(result.status, 0, result.output);
  assert.equal(result.called, false);
  assert.match(result.output, /跳过单元测试/);
});
