/** 沙粒的时间单位为毫秒，坐标和尺寸为 vp。 */
export const NOTIFY_SAND_SWEEP_MS: number = 800;
export const NOTIFY_SAND_FLIGHT_MS: number = 1000;
export const NOTIFY_SAND_COLLAPSE_MS: number = 300;
export const NOTIFY_SAND_ALPHA_STEPS: number = 6;
const TARGET_PARTICLES: number = 1500;

export class NotifySandParticle {
  x: number = 0;
  y: number = 0;
  start: number = 0;
  size: number = 1;
  driftX: number = 0;
  driftY: number = 0;
  phase: number = 0;
}

/** 分格撒样覆盖整张卡片。沙粒统一使用明暗主题的对比色。 */
export function createNotifySand(width: number, height: number): NotifySandParticle[] {
  if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) {
    return [];
  }
  const columns: number = Math.max(1, Math.round(Math.sqrt(TARGET_PARTICLES * width / height)));
  const rows: number = Math.max(1, Math.round(TARGET_PARTICLES / columns));
  const particles: NotifySandParticle[] = [];
  for (let column: number = 0; column < columns; column++) {
    for (let row: number = 0; row < rows; row++) {
      const x: number = (column + Math.random()) / columns;
      const y: number = (row + Math.random()) / rows;
      const particle: NotifySandParticle = new NotifySandParticle();
      particle.x = x * width;
      particle.y = y * height;
      particle.start = x * NOTIFY_SAND_SWEEP_MS;
      particle.size = 1.6 + Math.random() * 2.4;
      particle.driftX = 32 + Math.random() * 76;
      particle.driftY = 24 + Math.random() * 68;
      particle.phase = Math.random() * 2 * Math.PI;
      particles.push(particle);
    }
  }
  return particles;
}

/** 从卡片左缘量到擦除前沿，与沙粒的横向发射时刻使用同一个扫过时长。 */
export function notifySandSweepOffset(width: number, elapsed: number): number {
  return width * Math.min(1, Math.max(0, elapsed / NOTIFY_SAND_SWEEP_MS));
}

/** 前段保持可见，再逐渐落到较低透明度并在飞行结束时停止绘制。 */
export function notifySandAlphaBand(age: number): number {
  if (age < 0 || age >= 1) return -1;
  const fade: number = Math.max(0, (age - 0.22) / 0.78);
  return Math.max(0, NOTIFY_SAND_ALPHA_STEPS - 1 - Math.floor(fade * NOTIFY_SAND_ALPHA_STEPS));
}
