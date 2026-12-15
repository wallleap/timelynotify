import {
  SWIPE_DELETE_ACTION_WIDTH,
  SWIPE_DELETE_TOTAL_TRAVEL,
  notifySwipeOffset,
  notifySwipeRestingOffset,
  swipeDeleteProgress,
  swipeTrashLidAngle
} from './NotifySwipeDeleteState';

/** 通知列表左滑操作区的删除按钮：桶身固定，盖子随滑动逐渐打开。 */
@Component
struct NotifySwipeDelete {
  @Prop progress: number = 0;
  onTap: () => void = () => {
  };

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
    .padding({ left: 12 })
    .justifyContent(FlexAlign.Start)
    .alignItems(VerticalAlign.Center);
  }
}

/** 横向手势只移动这一行，卡片和粒子共享同一份松手位移。 */
@Component
export struct NotifySwipeRow {
  @Prop @Watch('closeInactiveSwipe') activeRowKey: string = '';
  @Prop @Watch('closeInactiveSwipe') disabled: boolean = false;
  @State private swipeOffsetX: number = 0;
  @State private deleting: boolean = false;
  rowKey: string = '';
  onActivate: (rowKey: string) => void = (_rowKey: string) => {};
  onConfirmDelete: () => void = () => {};
  onSwipeDelete: () => Promise<boolean> = () => Promise.resolve(false);
  @BuilderParam content: () => void = this.emptyContent;
  private rowWidth: number = 0;
  private startOffset: number = 0;
  private dragging: boolean = false;
  private mounted: boolean = false;

  @Builder
  private emptyContent() {
  }

  aboutToAppear(): void {
    this.mounted = true;
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.dragging = false;
  }

  build() {
    Stack({ alignContent: Alignment.End }) {
      Stack() {
        this.content();
      }
      .width('100%')
      .translate({ x: this.swipeOffsetX })
      .clip(false);

      if (this.swipeOffsetX < 0 && !this.deleting && !this.disabled) {
        Row() {
          NotifySwipeDelete({
            progress: swipeDeleteProgress(this.swipeOffsetX),
            onTap: () => this.confirmDelete()
          });
        }
        .width(-this.swipeOffsetX)
        .clip(true);
      }
    }
    .width('100%')
    .clip(false)
    .onSizeChange((_oldSize: SizeOptions, size: SizeOptions) => {
      this.rowWidth = size.width as number;
    })
    .onGestureJudgeBegin((info: GestureInfo) => {
      return info.type === GestureControl.GestureType.PAN_GESTURE && (this.disabled || this.deleting)
        ? GestureJudgeResult.REJECT : GestureJudgeResult.CONTINUE;
    })
    .gesture(PanGesture({ direction: PanDirection.Horizontal })
      .onActionStart((event: GestureEvent) => this.startSwipe(event.offsetX))
      .onActionUpdate((event: GestureEvent) => this.updateSwipe(event.offsetX))
      .onActionEnd((event: GestureEvent) => { this.finishSwipe(event.offsetX); })
      .onActionCancel(() => this.cancelSwipe()));
  }

  /** 新开一行或禁用侧滑时只收起空闲行，删除中的位置保持冻结。 */
  private closeInactiveSwipe(): void {
    if (!this.deleting && (this.disabled || this.activeRowKey !== this.rowKey)) {
      this.dragging = false;
      this.settleSwipe(0);
    }
  }

  private startSwipe(dragOffset: number): void {
    if (this.disabled || this.deleting) {
      return;
    }
    this.startOffset = this.swipeOffsetX;
    this.dragging = true;
    this.onActivate(this.rowKey);
    this.updateSwipe(dragOffset);
  }

  private updateSwipe(dragOffset: number): void {
    if (this.dragging) {
      this.swipeOffsetX = notifySwipeOffset(this.startOffset, dragOffset, this.rowWidth);
    }
  }

  /** 取松手时的最后位移；过线后到删除结果返回之前不再移动卡片。 */
  private async finishSwipe(dragOffset: number): Promise<void> {
    if (!this.dragging) {
      return;
    }
    this.updateSwipe(dragOffset);
    this.dragging = false;
    if (this.disabled || this.swipeOffsetX > -SWIPE_DELETE_TOTAL_TRAVEL) {
      const restOffset: number = this.disabled ? 0 : notifySwipeRestingOffset(this.swipeOffsetX);
      this.settleSwipe(notifySwipeOffset(restOffset, 0, this.rowWidth));
      return;
    }
    this.deleting = true;
    let deleted: boolean = false;
    try {
      deleted = await this.onSwipeDelete();
    } catch (_err) {
      // 页面负责报错，行只负责恢复手势位置。
    } finally {
      if (!deleted && this.mounted) {
        this.settleSwipe(0);
        this.deleting = false;
      }
    }
  }

  private cancelSwipe(): void {
    if (this.dragging) {
      this.dragging = false;
      this.settleSwipe(this.disabled ? 0 : notifySwipeRestingOffset(this.startOffset));
    }
  }

  private confirmDelete(): void {
    if (!this.disabled && !this.deleting) {
      this.onConfirmDelete();
    }
  }

  private settleSwipe(offset: number): void {
    if (this.swipeOffsetX !== offset) {
      this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
        this.swipeOffsetX = offset;
      });
    }
  }
}
