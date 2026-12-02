/* 执行真实正文解析器，所有验证码均为虚构测试值，不保存用户登录凭据。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/notify/NotifyViewTypes.ets'), 'utf8');
const moduleContext = { exports: {}, require: name => {
  if (name === '../../utils/NotifyIdentity') return {};
  throw new Error(`解析器不应加载外部运行能力: ${name}`);
} };
vm.runInNewContext(ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
} }).outputText, moduleContext);
const { parseNotifyTextSegments, NOTIFY_SEGMENT_CODE, NOTIFY_SEGMENT_URL } = moduleContext.exports;

/** 比较高亮内容并保证分段后可无损还原原始短信。 */
function codes(text) {
  const segments = parseNotifyTextSegments(text);
  assert.equal(segments.map(s => s.text).join(''), text);
  return Array.from(segments.filter(s => s.type === NOTIFY_SEGMENT_CODE), s => s.text);
}

test('移动 APP 验证密码右括号前置句式只标记六位验证码', () => {
  const text = '(验证密码)123456，尊敬的用户，您正在登录中国移动 APP，该验证码5分钟内有效。' +
    '请勿泄露或转发他人，谨防被骗。【中国移动】\n——［10086910 2026-12-02 12:59:03］';
  assert.deepEqual(codes(text), ['123456']);
});

for (const text of ['（验证密码）123456', '(验证密码) 123456', '验证密码：123456',
  '（验证码）123456', '(验证码)A1b2C3', '验证密码为 123456']) {
  test(`识别前置验证语义及右括号变体 ${text}`, () => {
    assert.deepEqual(codes(text), [text.includes('A1b2C3') ? 'A1b2C3' : '123456']);
  });
}

for (const text of ['验证码为 123456，PIN7890', '123456（微博登录验证码）',
  '123456 快手验证码', '123456(登录验证码)', 'verification code: 123456', 'OTP: A1b2C3']) {
  test(`既有规则保持可用 ${text}`, () => {
    assert.deepEqual(codes(text), text.includes('PIN') ? ['123456', '7890'] :
      [text.includes('A1b2C3') ? 'A1b2C3' : '123456']);
  });
}

for (const text of ['(验证密码)12345678901', '(验证密码)Apple', '(验证密码)123',
  '(验证密码)，订单号123456', '验证密码稍后发送，10086910', '密码123456',
  '13800138000（登录验证码）', 'ABCD1234567890（登录验证码）',
  '123456，微博登录验证码稍后发送', '(验证密码)https://example.com/123456',
  'https://example.com/123456（登录验证码）', '123456@example.com（登录验证码）']) {
  test(`拒绝过长编码、普通密码、提示及链接内容 ${text}`, () => {
    assert.deepEqual(codes(text), []);
  });
}

test('链接仍优先于括号前置验证码', () => {
  const segments = parseNotifyTextSegments('https://example.com/?text=(验证密码)123456');
  assert.equal(segments.filter(s => s.type === NOTIFY_SEGMENT_URL).length, 1);
  assert.equal(segments.filter(s => s.type === NOTIFY_SEGMENT_CODE).length, 0);
});
