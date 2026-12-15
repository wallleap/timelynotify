import { AnimatorResult, ColorMetrics } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { DOMAIN } from '../../common/Constant';
import { KEY_ANTI_PEEP_BLUR } from '../../services/AntiPeepService';
import {
  NOTIFY_SAND_COLLAPSE_MS,
  NOTIFY_SAND_ALPHA_STEPS,
  NOTIFY_SAND_FLIGHT_MS,
  NOTIFY_SAND_SWEEP_MS,
  NotifySandParticle,
  createNotifySand,
  notifySandAlphaBand,
  notifySandSweepOffset
} from './NotifySandParticles';

const SAND_DURATION_MS: number = NOTIFY_SAND_SWEEP_MS + NOTIFY_SAND_FLIGHT_MS;
const SAND_MARGIN: number = 116;
const SNAPSHOT_WAIT_MS: number = 220;
const SWIPE_SNAPSHOT_DELAY_MS: number = 280;
const PRIMED_SNAPSHOT_TTL_MS: number = 5000;
const SAND_TAG: string = 'NotifySand';
let sandNodeSequence: number = 0;

/** 仅在内存中持有擦除所需的卡片缩小快照以及粒子坐标。 */
export class NotifySandSnapshot {
  bitmap: image.PixelMap;
  particles: NotifySandParticle[];
  width: number;
  height: number;

  constructor(bitmap: image.PixelMap, particles: NotifySandParticle[], width: number, height: number) {
    this.bitmap = bitmap;
    this.particles = particles;
    this.width = width;
    this.height = height;
  }

  release(): void {
    this.bitmap.release().catch(() => {});
  }
}

export interface NotifySandTarget {
  beginPending: () => () => void;
  capture: () => Promise<NotifySandSnapshot | null>;
  primeSwipeCapture?: () => void;
  takeSwipeCapture?: () => Promise<NotifySandSnapshot | null>;
  restore?: () => void;
  play: (snapshot: NotifySandSnapshot, allowDetached?: boolean) => Promise<void>;
  cancel: () => void;
}

/** 主列表和搜索层可能同时持有同一身份的节点，按表面分开登记。 */
export class NotifySandController {
  private visibleRows: Map<string, NotifySandTarget> = new Map<string, NotifySandTarget>();
  private activeTargets: Set<NotifySandTarget> = new Set<NotifySandTarget>();

  update(key: string, target: NotifySandTarget, visible: boolean): void {
    if (visible) {
      this.visibleRows.set(key, target);
    } else if (this.visibleRows.get(key) === target) {
      this.visibleRows.delete(key);
    }
  }

  find(key: string): NotifySandTarget | undefined {
    return this.visibleRows.get(key);
  }

  isPlaying(): boolean {
    return this.activeTargets.size > 0;
  }

  cancel(): void {
    const active: NotifySandTarget[] = Array.from(this.activeTargets);
    active.forEach((target: NotifySandTarget) => target.cancel());
    this.visibleRows.forEach((target: NotifySandTarget) => target.cancel());
  }

  async play(key: string, target: NotifySandTarget, snapshot: NotifySandSnapshot,
    allowDetached: boolean = false): Promise<void> {
    if (this.activeTargets.has(target) || (!allowDetached && this.find(key) !== target)) {
      snapshot.release();
      return;
    }
    this.activeTargets.add(target);
    try {
      await target.play(snapshot, allowDetached);
    } finally {
      this.activeTargets.delete(target);
    }
  }
}

/** Canvas 只负责绘制；原行独立收起，列表自然重新布局。 */
@Component
export struct NotifySandRow {
  @State private pendingCue: boolean = false;
  @State private showingSand: boolean = false;
  @State private hideCard: boolean = false;
  @State private reservedHeight: number = -1;
  @StorageProp(KEY_ANTI_PEEP_BLUR) @Watch('onPrivacyChanged') private privacyBlur: boolean = false;
  rowKey: string = '';
  spaceAfter: number = 0;
  controller: NotifySandController = new NotifySandController();
  @BuilderParam content: () => void = this.emptyContent;
  private nodeId: string = `notify-sand-card-${++sandNodeSequence}`;
  private widthVp: number = 0;
  private heightVp: number = 0;
  private particleColor: string = '';
  private playbackRequestedAt: number = 0;
  private lastFrameAt: number = 0;
  private maxFrameGap: number = 0;
  private drawnFrames: number = 0;
  private visible: boolean = false;
  private pendingGeneration: number = 0;
  private primedSnapshot: NotifySandSnapshot | null = null;
  private primedGeneration: number = 0;
  private primedReleaseTimer: number = -1;
  private snapshot: NotifySandSnapshot | null = null;
  private animator: AnimatorResult | null = null;
  private watchdog: number = -1;
  private resolvePlayback: (() => void) | null = null;
  private canvas: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private target: NotifySandTarget = {
    beginPending: () => this.beginPendingCue(),
    capture: () => this.captureSnapshot(),
    primeSwipeCapture: () => this.primeSwipeSnapshot(),
    takeSwipeCapture: () => this.takePrimedSnapshot(),
    play: (snapshot: NotifySandSnapshot, allowDetached: boolean = false) =>
      this.playSnapshot(snapshot, allowDetached),
    restore: () => this.restoreCard(),
    cancel: () => {
      this.pendingCue = false;
      this.releasePrimedSnapshot();
      this.finishPlayback();
    }
  };

  @Builder
  private emptyContent() {
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.controller.update(this.rowKey, this.target, false);
    this.target.cancel();
  }

  private onPrivacyChanged(): void {
    if (this.privacyBlur) {
      this.target.cancel();
    }
  }

  /** 确认后先从左侧扬起少量沙粒，数据库结果只控制后续擦除。 */
  private beginPendingCue(): () => void {
    const generation: number = ++this.pendingGeneration;
    this.pendingCue = this.visible && !this.privacyBlur && !this.showingSand;
    return (): void => {
      if (generation === this.pendingGeneration) {
        this.pendingCue = false;
      }
    };
  }

  /** 仅截取当前可见卡片，超时后立即交回原删除流程。 */
  private async captureSnapshot(): Promise<NotifySandSnapshot | null> {
    if (!this.visible || this.privacyBlur || this.widthVp <= 0 || this.heightVp <= 0) {
      return null;
    }
    let timeout: number = -1;
    let expired: boolean = false;
    const deadline: Promise<null> = new Promise<null>((resolve: (value: null) => void) => {
      timeout = setTimeout(() => {
        expired = true;
        resolve(null);
      }, SNAPSHOT_WAIT_MS);
    });
    const width: number = this.widthVp;
    const height: number = this.heightVp;
    const started: number = Date.now();
    const capture: Promise<NotifySandSnapshot | null> = this.readSnapshot(width, height).then(snapshot => {
      if (expired || !this.visible || this.privacyBlur) {
        snapshot?.release();
        return null;
      }
      return snapshot;
    });
    const snapshot: NotifySandSnapshot | null = await Promise.race([deadline, capture]);
    clearTimeout(timeout);
    hilog.debug(DOMAIN, SAND_TAG, 'snapshot_ready=%{public}s elapsed_ms=%{public}d',
      String(snapshot !== null), Date.now() - started);
    return snapshot;
  }

  /** 原生滑动操作区收起后再截帧，避免组件快照在滑动事务中一直等待。 */
  private async captureSnapshotAfterSwipe(): Promise<NotifySandSnapshot | null> {
    await new Promise<void>((resolve: () => void) => setTimeout(resolve, SWIPE_SNAPSHOT_DELAY_MS));
    return this.captureSnapshot();
  }

  /** 手指按下时立即开始截帧，避开原生滑动事务启动后快照无法完成的问题。 */
  private primeSwipeSnapshot(): void {
    if (!this.visible || this.privacyBlur || this.showingSand || this.hideCard) {
      return;
    }
    if (this.primedSnapshot || this.widthVp <= 0 || this.heightVp <= 0) {
      return;
    }
    let bitmap: image.PixelMap | null = null;
    try {
      bitmap = this.getUIContext().getComponentSnapshot().getSync(this.nodeId, { scale: 0.5 });
      const particles: NotifySandParticle[] = createNotifySand(this.widthVp, this.heightVp);
      if (particles.length === 0) {
        return;
      }
      this.primedSnapshot = new NotifySandSnapshot(bitmap, particles, this.widthVp, this.heightVp);
      bitmap = null;
      this.schedulePrimedSnapshotRelease(this.primedGeneration);
    } catch (_err) {
      // 组件尚未完成布局时跳过预抓，删除仍走普通截帧回退。
    } finally {
      bitmap?.release().catch(() => {});
    }
  }

  /** 消费按下时同步预抓的快照；没有预抓结果时回退到删除后的普通截帧。 */
  private async takePrimedSnapshot(): Promise<NotifySandSnapshot | null> {
    const ready: NotifySandSnapshot | null = this.primedSnapshot;
    if (ready) {
      this.clearPrimedSnapshotRelease();
      this.primedSnapshot = null;
      return ready;
    }
    return this.captureSnapshotAfterSwipe();
  }

  /** 未触发删除时主动释放预抓快照，避免触碰普通卡片后长期占用图像内存。 */
  private schedulePrimedSnapshotRelease(generation: number): void {
    this.clearPrimedSnapshotRelease();
    this.primedReleaseTimer = setTimeout(() => {
      this.primedReleaseTimer = -1;
      if (generation === this.primedGeneration) {
        this.releasePrimedSnapshot();
      }
    }, PRIMED_SNAPSHOT_TTL_MS);
  }

  private clearPrimedSnapshotRelease(): void {
    if (this.primedReleaseTimer >= 0) {
      clearTimeout(this.primedReleaseTimer);
      this.primedReleaseTimer = -1;
    }
  }

  private releasePrimedSnapshot(): void {
    this.primedGeneration++;
    this.clearPrimedSnapshotRelease();
    this.primedSnapshot?.release();
    this.primedSnapshot = null;
    this.controller.update(this.rowKey, this.target, this.visible);
  }

  private async readSnapshot(width: number, height: number): Promise<NotifySandSnapshot | null> {
    let bitmap: image.PixelMap | null = null;
    try {
      // 沙粒取主题色，快照只用于擦除残片，无需等渲染命令完成或读回像素。
      bitmap = await this.getUIContext().getComponentSnapshot().get(this.nodeId, { scale: 0.5 });
      const particles: NotifySandParticle[] = createNotifySand(width, height);
      if (particles.length > 0) {
        const snapshot: NotifySandSnapshot = new NotifySandSnapshot(bitmap, particles, width, height);
        bitmap = null;
        return snapshot;
      }
    } catch (_err) {
      // 节点已卸载或截图不可用时，删除照常交付。
    } finally {
      bitmap?.release().catch(() => {});
    }
    return null;
  }

  private playSnapshot(snapshot: NotifySandSnapshot, allowDetached: boolean): Promise<void> {
    if ((!this.visible && !allowDetached) || this.privacyBlur || Math.abs(snapshot.width - this.widthVp) > 1 ||
      Math.abs(snapshot.height - this.heightVp) > 1) {
      snapshot.release();
      return Promise.resolve();
    }
    if (allowDetached) {
      this.visible = true;
    }
    this.snapshot = snapshot;
    this.playbackRequestedAt = Date.now();
    this.lastFrameAt = 0;
    this.maxFrameGap = 0;
    this.drawnFrames = 0;
    this.reservedHeight = snapshot.height + this.spaceAfter;
    return new Promise<void>((resolve: () => void) => {
      this.resolvePlayback = resolve;
      this.watchdog = setTimeout(() => this.finishPlayback(), SAND_DURATION_MS + 250);
      this.showingSand = true;
    });
  }

  /** 乐观起沙后若删除失败，取消动画并把原卡片恢复到正常高度和可见状态。 */
  private restoreCard(): void {
    this.pendingCue = false;
    this.releasePrimedSnapshot();
    this.finishPlayback();
    this.hideCard = false;
    this.reservedHeight = -1;
    this.controller.update(this.rowKey, this.target, this.visible);
  }

  private startPlayback(): void {
    if (!this.snapshot || this.animator) return;
    try {
      this.particleColor = ColorMetrics.resourceColor($r('app.color.color_text_primary')).color;
      this.drawSand(this.snapshot, 0);
      hilog.debug(DOMAIN, SAND_TAG, 'first_frame_setup_ms=%{public}d', Date.now() - this.playbackRequestedAt);
      this.hideCard = true;
      const animator: AnimatorResult = this.getUIContext().createAnimator({
        duration: SAND_DURATION_MS, easing: 'linear', delay: 0, fill: 'forwards',
        direction: 'normal', iterations: 1, begin: 0, end: SAND_DURATION_MS
      });
      this.animator = animator;
      animator.onFrame = (elapsed: number) => {
        if (!this.snapshot || this.animator !== animator) return;
        const now: number = Date.now();
        if (this.lastFrameAt > 0) {
          this.maxFrameGap = Math.max(this.maxFrameGap, now - this.lastFrameAt);
        }
        this.lastFrameAt = now;
        this.drawnFrames++;
        try {
          this.drawSand(this.snapshot, elapsed);
        } catch (_err) {
          this.finishPlayback();
          return;
        }
        if (elapsed >= NOTIFY_SAND_SWEEP_MS && this.reservedHeight > 0) {
          this.getUIContext().animateTo({ duration: NOTIFY_SAND_COLLAPSE_MS, curve: Curve.EaseOut }, () => {
            this.reservedHeight = 0;
          });
        }
      };
      animator.onFinish = () => this.finishPlayback();
      animator.play();
    } catch (_err) {
      this.finishPlayback();
    }
  }

  private drawSand(snapshot: NotifySandSnapshot, elapsed: number): void {
    const canvas: CanvasRenderingContext2D = this.canvas;
    canvas.clearRect(0, 0, snapshot.width + SAND_MARGIN, snapshot.height + SAND_MARGIN);
    const sweptWidth: number = notifySandSweepOffset(snapshot.width, elapsed);
    const remainingWidth: number = snapshot.width - sweptWidth;
    if (remainingWidth > 0) {
      canvas.save();
      canvas.beginPath();
      // 只保留擦除前沿右侧的原画，粒子仍从原坐标扬起。
      canvas.rect(SAND_MARGIN + sweptWidth, SAND_MARGIN, remainingWidth, snapshot.height);
      canvas.clip();
      canvas.drawImage(snapshot.bitmap, SAND_MARGIN, SAND_MARGIN, snapshot.width, snapshot.height);
      canvas.restore();
    }
    const paths: Path2D[] = [];
    for (let band: number = 0; band < NOTIFY_SAND_ALPHA_STEPS; band++) {
      paths.push(new Path2D());
    }
    for (const particle of snapshot.particles) {
      const age: number = (elapsed - particle.start) / NOTIFY_SAND_FLIGHT_MS;
      const band: number = notifySandAlphaBand(age);
      if (band < 0) continue;
      const flight: number = age * (2 - age);
      const jitter: number = Math.sin(particle.phase + age * 19) * age * 3;
      const size: number = particle.size * (1 - age * 0.68);
      paths[band].rect(SAND_MARGIN + particle.x - particle.driftX * flight + jitter,
        SAND_MARGIN + particle.y - particle.driftY * flight + jitter, size, size);
    }
    // 同色沙粒按透明度合并绘制，每帧最多六次填充。
    canvas.fillStyle = this.particleColor;
    for (let band: number = 0; band < paths.length; band++) {
      canvas.globalAlpha = (band + 1) / NOTIFY_SAND_ALPHA_STEPS;
      canvas.fill(paths[band]);
    }
    canvas.globalAlpha = 1;
  }

  /** 结束后保留零高占位，直到页面提交删除后的数据快照。 */
  private finishPlayback(): void {
    const resolve: (() => void) | null = this.resolvePlayback;
    if (!resolve) return;
    this.resolvePlayback = null;
    clearTimeout(this.watchdog);
    const animator: AnimatorResult | null = this.animator;
    this.animator = null;
    hilog.debug(DOMAIN, SAND_TAG, 'frames=%{public}d max_frame_gap_ms=%{public}d',
      this.drawnFrames, this.maxFrameGap);
    try {
      animator?.cancel();
    } catch (_err) {
      // 动画已经失效时仍须释放画面并交付删除。
    }
    this.showingSand = false;
    this.hideCard = true;
    this.reservedHeight = 0;
    this.snapshot?.release();
    this.snapshot = null;
    resolve();
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        Column() {
          this.content();
        }
        .width('100%')
        .id(this.nodeId)
        .opacity(this.hideCard ? 0 : 1)
        .onAreaChange((_old: Area, area: Area) => {
          this.widthVp = area.width as number;
          this.heightVp = area.height as number;
        });
      }
      .width('100%')
      .padding({ bottom: this.spaceAfter })
      .hitTestBehavior(this.showingSand || this.hideCard ? HitTestMode.None : HitTestMode.Default)
      .accessibilityLevel(this.showingSand || this.hideCard ? 'no-hide-descendants' : 'auto');
      if (this.pendingCue && !this.privacyBlur) {
        Stack() {
          ForEach([0, 1, 2, 3, 4, 5], (index: number) => {
            NotifySandWaitingGrain({ slot: index })
              .position({ x: (index % 3) * 7 + 2, y: Math.floor(index / 3) * 8 + 5 });
          }, (index: number) => String(index));
        }
        .width(26)
        .height(24)
        .position({ x: 3, y: Math.max(0, this.heightVp * 0.45) })
        .clip(false)
        .hitTestBehavior(HitTestMode.None)
        .accessibilityLevel('no-hide-descendants');
      }
      if (this.showingSand) {
        Canvas(this.canvas)
          .width((this.snapshot?.width ?? 0) + SAND_MARGIN)
          .height((this.snapshot?.height ?? 0) + SAND_MARGIN)
          .position({ x: -SAND_MARGIN, y: -SAND_MARGIN })
          .hitTestBehavior(HitTestMode.None)
          .onReady(() => this.startPlayback());
      }
    }
    .width('100%')
    .height(this.reservedHeight >= 0 ? this.reservedHeight : 'auto')
    .clip(false)
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.primeSwipeSnapshot();
      }
    })
    .onVisibleAreaChange([0], (visible: boolean, ratio: number) => {
      this.visible = visible && ratio > 0;
      // 原生滑动会暂时上报不可见；预抓快照或播放期间仍须保留目标供直删消费。
      const retainForSwipe: boolean = this.primedSnapshot !== null || this.showingSand;
      this.controller.update(this.rowKey, this.target, this.visible || retainForSwipe);
      if (!this.visible) this.pendingCue = false;
    }, false);
  }
}

/** 等待期间只合成六个轻量图形，首帧无需截图或初始化 Canvas。 */
@Component
struct NotifySandWaitingGrain {
  @State private drift: number = 0;
  @State private grainOpacity: number = 0.86;
  slot: number = 0;

  build() {
    Circle({ width: 2.8 + this.slot % 3, height: 2.8 + this.slot % 3 })
      .fill($r('app.color.color_text_primary'))
      .opacity(this.grainOpacity)
      .translate({ x: -this.drift, y: -this.drift * 0.72 })
      .onAppear(() => {
        this.getUIContext().keyframeAnimateTo({ iterations: -1, delay: this.slot * 45 }, [
          { duration: 530, curve: Curve.EaseOut, event: () => { this.drift = 19; this.grainOpacity = 0; } },
          { duration: 1, event: () => { this.drift = 0; } },
          { duration: 110, curve: Curve.EaseIn, event: () => { this.grainOpacity = 0.86; } }
        ]);
      });
  }
}
