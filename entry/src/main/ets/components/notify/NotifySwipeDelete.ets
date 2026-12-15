import {
  SWIPE_DELETE_ACTION_WIDTH,
  swipeTrashLidAngle
} from './NotifySwipeDeleteState';

/** 单行左滑删除图标的外部控制器，按滑动位移推送开盖进度。 */
export class NotifySwipeDeleteController {
  private progress: number = 0;
  private listener: ((progress: number) => void) | null = null;

  /** 订阅进度；组件出现时绑定，出现前已到达的进度会立即回放。 */
  bind(listener: (progress: number) => void): void {
    this.listener = listener;
    listener(this.progress);
  }

  /** 组件销毁时解除订阅，避免列表重建后旧组件继续接收进度。 */
  unbind(listener: (progress: number) => void): void {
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
    if (this.listener) {
      this.listener(clamped);
    }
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

  private progressListener: (progress: number) => void = (progress: number): void => {
    this.progress = progress;
  };

  aboutToAppear(): void {
    this.controller.bind(this.progressListener);
  }

  aboutToDisappear(): void {
    this.controller.unbind(this.progressListener);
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
      .accessibilityText($r('app.string.common_delete'))
      .onClick(() => this.onTap());
    }
    .width(SWIPE_DELETE_ACTION_WIDTH)
    .height('100%')
    .padding({ left: 12 })
    .justifyContent(FlexAlign.Start)
    .alignItems(VerticalAlign.Center);
  }
}
