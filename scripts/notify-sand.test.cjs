/* 验证真实粒子分布及淡出分档，无需设备截图。 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const assert = require('node:assert/strict');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/components/notify/NotifySandParticles.ets'), 'utf8');
const sandbox = { exports: {}, Math: Object.assign(Object.create(Math), { random: () => 0.5 }) };
vm.runInNewContext(ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
}).outputText, sandbox);
const { createNotifySand, notifySandAlphaBand, notifySandSweepOffset, NOTIFY_SAND_ALPHA_STEPS,
  NOTIFY_SAND_SWEEP_MS, NOTIFY_SAND_FLIGHT_MS, NOTIFY_SAND_COLLAPSE_MS } = sandbox.exports;

test('约 1500 粒覆盖卡片并随横坐标从左往右启动', () => {
  const particles = createNotifySand(240, 80);
  assert.ok(particles.length >= 1450 && particles.length <= 1550);
  for (const particle of particles) {
    assert.ok(particle.y > 0 && particle.y < 80);
    assert.ok(particle.size >= 1.6 && particle.size <= 4);
    assert.ok(Math.abs(particle.start - particle.x / 240 * NOTIFY_SAND_SWEEP_MS) < 1e-9);
    assert.ok(particle.driftX > 0 && particle.driftY > 0);
  }
  assert.ok(particles[0].start < 20);
  assert.ok(particles.at(-1).start > 780);
  assert.deepEqual([NOTIFY_SAND_SWEEP_MS, NOTIFY_SAND_FLIGHT_MS, NOTIFY_SAND_COLLAPSE_MS], [800, 1000, 300]);
});

test('擦除前沿由左向右经过每粒沙开始散开的位置', () => {
  const width = 240;
  assert.equal(notifySandSweepOffset(width, -1), 0);
  assert.equal(notifySandSweepOffset(width, 0), 0);
  assert.equal(notifySandSweepOffset(width, 400), 120);
  assert.equal(notifySandSweepOffset(width, 800), width);
  assert.equal(notifySandSweepOffset(width, 1000), width);
  for (const particle of createNotifySand(width, 80)) {
    assert.ok(Math.abs(notifySandSweepOffset(width, particle.start) - particle.x) < 1e-9);
  }
});

test('沙粒先保持可见，再按透明度分档淡出', () => {
  assert.equal(notifySandAlphaBand(-0.01), -1);
  assert.equal(notifySandAlphaBand(0.22), NOTIFY_SAND_ALPHA_STEPS - 1);
  assert.ok(notifySandAlphaBand(0.7) < notifySandAlphaBand(0.4));
  assert.equal(notifySandAlphaBand(0.99), 0);
  assert.equal(notifySandAlphaBand(1), -1);
  assert.equal(createNotifySand(0, 80).length, 0);
});
