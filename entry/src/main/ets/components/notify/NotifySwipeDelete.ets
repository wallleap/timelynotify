import {
  SWIPE_DELETE_ACTION_WIDTH,
  swipeTrashLidAngle
} from './NotifySwipeDeleteState';

let swipeNodeSequence: number = 0;

/** 单行控制器把开盖进度和直删状态交给垃圾桶组件。 */
export class NotifySwipeDeleteController {
  readonly nodeId: string = `notify-swipe-row-${++swipeNodeSequence}`;
  private progress: number = 0;
  private deleting: boolean = false;
  private listener: ((progress: number, deleting: boolean) => void) | null = null;

  /** 操作区重新挂载时也沿用当前行状态。 */
  bind(listener: (progress: number, deleting: boolean) => void): void {
    this.listener = listener;
    listener(this.progress, this.deleting);
  }

  /** 组件销毁时解除订阅，避免列表重建后旧组件继续接收进度。 */
  unbind(listener: (progress: number, deleting: boolean) => void): void {
    if (this.listener === listener) {
      this.listener = null;
    }
  }

  /** 更新开盖进度；仅在数值变化时通知，减少无效重绘。 */
  setProgress(progress: number): void {
    const clamped: number = Math.max(0, Math.min(1, progress));
    if (clamped === this.progress) {
      return;
    }
    this.progress = clamped;
    this.listener?.(this.progress, this.deleting);
  }

  /** 两个原生长滑回调共用同一行门禁。 */
  beginDelete(): boolean {
    if (this.deleting) {
      return false;
    }
    this.deleting = true;
    this.listener?.(this.progress, this.deleting);
    return true;
  }

  /** 未删除的行复位后恢复短滑按钮。 */
  cancelDelete(): void {
    this.deleting = false;
    this.progress = 0;
    this.listener?.(this.progress, this.deleting);
  }

  /** 复位到合盖状态，供行复用或删除完成后的下一次滑动使用。 */
  reset(): void {
    this.setProgress(0);
  }
}

/** 通知列表左滑操作区的删除按钮：桶身固定，盖子随滑动逐渐打开。 */
@Component
export struct NotifySwipeDelete {
  controller: NotifySwipeDeleteController = new NotifySwipeDeleteController();
  onTap: () => void = () => {
  };
  @State private progress: number = 0;
  @State private deleting: boolean = false;

  private swipeListener: (progress: number, deleting: boolean) => void = (progress: number,
    deleting: boolean): void => {
    this.progress = progress;
    this.deleting = deleting;
  };

  aboutToAppear(): void {
    this.controller.bind(this.swipeListener);
  }

  aboutToDisappear(): void {
    this.controller.unbind(this.swipeListener);
    this.controller.reset();
  }

  build() {
    Row() {
      Stack({ alignContent: Alignment.Center }) {
        Image($r('app.media.notify_swipe_trash_body'))
          .width(22)
          .height(22)
          .objectFit(ImageFit.Contain)
          .fillColor($r('app.color.color_on_brand'))
          .draggable(false);
        Image($r('app.media.notify_swipe_trash_lid'))
          .width(22)
          .height(22)
          .objectFit(ImageFit.Contain)
          .fillColor($r('app.color.color_on_brand'))
          .draggable(false)
          .rotate({
            angle: swipeTrashLidAngle(this.progress),
            centerX: '88%',
            centerY: '30%'
          });
      }
      .width(44)
      .height(44)
      .borderRadius(22)
      .backgroundColor($r('app.color.color_error'))
      .scale({ x: 0.94 + this.progress * 0.06, y: 0.94 + this.progress * 0.06 })
      // 保留原生操作区的宽度，避免沙化期间重新布局侧滑位置。
      .opacity(this.deleting ? 0 : 1)
      .hitTestBehavior(this.deleting ? HitTestMode.None : HitTestMode.Default)
      .accessibilityLevel(this.deleting ? 'no-hide-descendants' : 'auto')
      .accessibilityText($r('app.string.common_delete'))
      .onClick(() => {
        if (!this.deleting) {
          this.onTap();
        }
      });
    }
    .width(SWIPE_DELETE_ACTION_WIDTH)
    .height('100%')
    .padding({ left: 12 })
    .justifyContent(FlexAlign.Start)
    .alignItems(VerticalAlign.Center);
  }
}
