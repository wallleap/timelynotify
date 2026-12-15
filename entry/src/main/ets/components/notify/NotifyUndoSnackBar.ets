import { swipeUndoRemainingRatio } from './NotifySwipeDeleteState';

/** 左滑直删后的撤销条：整块背景色随剩余时间收缩。 */
@Component
export struct NotifyUndoSnackBar {
  @Prop count: number = 0;
  @Prop deadline: number = 0;
  @Prop bottomOffset: number = 0;
  onUndo: () => void = () => {
  };
  @State private remainingRatio: number = 1;
  private tickTimer: number = -1;

  aboutToAppear(): void {
    this.refreshRatio();
    this.tickTimer = setInterval(() => this.refreshRatio(), 50);
  }

  aboutToDisappear(): void {
    if (this.tickTimer >= 0) {
      clearInterval(this.tickTimer);
      this.tickTimer = -1;
    }
  }

  private refreshRatio(): void {
    this.remainingRatio = swipeUndoRemainingRatio(this.deadline, Date.now());
  }

  build() {
    Row() {
      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width(`${Math.round(this.remainingRatio * 100)}%`)
          .height('100%')
          .backgroundColor($r('app.color.color_snackbar_progress'));

        Row() {
          Text($r('app.string.notify_deleted_count', this.count))
            .fontSize(15)
            .fontColor($r('app.color.color_snackbar_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1);
          Text($r('app.string.common_undo'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.color_undo_action'))
            .padding({ left: 16, right: 4, top: 8, bottom: 8 })
            .onClick(() => this.onUndo());
        }
        .width('100%')
        .height('100%')
        .padding({ left: 16, right: 12 })
        .alignItems(VerticalAlign.Center);
      }
      .width('100%')
      .height(56)
      .borderRadius(16)
      .clip(true)
      .backgroundColor($r('app.color.color_snackbar_surface'));
    }
    .width('100%')
    .padding({ left: 16, right: 16 })
    .margin({ bottom: this.bottomOffset });
  }
}
