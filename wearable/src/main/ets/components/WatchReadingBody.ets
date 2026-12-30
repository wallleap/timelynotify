/** 行中心靠近阅读区中线时放大，靠近上下边缘时缩小。只改变绘制比例，不改变排版。 */
export function readingScale(distance: number, height: number): number {
  const ratio = Math.min(1, Math.abs(distance) / Math.max(1, height / 2));
  return 1 - 0.32 * ratio * ratio;
}

/** 圆屏正文用系统实际断行位置分段。保留原 Text 的高度、无障碍语义和测量失败时的正常显示。 */
@Component
export struct WatchReadingBody {
  @Prop @Watch('resetLayout') body: string = '';
  @Prop viewportTop: number = 0;
  @Prop viewportHeight: number = 0;
  @State lines: string[] = [];
  @State rowHeight: number = 26;
  @State top: number = 0;
  private controller: TextController = new TextController();
  private measuredWidth: number = 0;
  private measuredHeight: number = 0;

  /** 相同高度的新正文也必须废弃旧行，避免同步后残留旧内容。 */
  private resetLayout(): void {
    this.lines = [];
    this.measuredHeight = 0;
  }

  /** 只在布局尺寸改变时测量，按下一行起点保留标点、换行和空白段落。 */
  private measure(area: Area): void {
    this.top = Number(area.globalPosition.y);
    const width = Number(area.width);
    const height = Number(area.height);
    if (this.measuredWidth === width && this.measuredHeight === height) {
      return;
    }
    this.measuredWidth = width;
    this.measuredHeight = height;
    this.lines = [];
    try {
      const manager = this.controller.getLayoutManager();
      const count = manager.getLineCount();
      if (count <= 1 || height <= 0) {
        return;
      }
      const rows: string[] = [];
      let start = 0;
      for (let i = 1; i <= count; i++) {
        const end = i === count ? this.body.length : manager.getLineMetrics(i).startIndex;
        if (end < start || end > this.body.length) {
          return;
        }
        rows.push(this.body.slice(start, end).replace(/\r?\n$/, ''));
        start = end;
      }
      this.rowHeight = height / count;
      this.lines = rows;
    } catch (_error) {
      // 布局尚未就绪时继续使用原生正文。
    }
  }

  /** 长文仅绘制可视范围及前后各一行，避免滚动时更新数百个 Text。 */
  private visibleRows(): number[] {
    const first = Math.max(0, Math.floor((this.viewportTop - this.top) / this.rowHeight) - 1);
    const end = Math.min(this.lines.length,
      Math.ceil((this.viewportTop + this.viewportHeight - this.top) / this.rowHeight) + 1);
    const result: number[] = [];
    for (let i = first; i < end; i++) {
      result.push(i);
    }
    return result;
  }

  private scaleAt(index: number): number {
    const center = this.top + this.rowHeight * (index + 0.5);
    return readingScale(center - this.viewportTop - this.viewportHeight / 2, this.viewportHeight);
  }

  /** 上缘由阅读区起点淡出，标题收起后正文可延伸至顶部；下缘在圆弧收窄前淡出，避免半行。 */
  private opacityAt(index: number): number {
    const center = this.top + this.rowHeight * (index + 0.5) - this.viewportTop;
    const bottom = this.viewportHeight - center;
    return Math.max(0, Math.min(1, center / 19, (bottom - 12) / 24));
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Text(this.body, { controller: this.controller })
        .fontSize(18)
        .lineHeight(26)
        .lineBreakStrategy(LineBreakStrategy.BALANCED)
        .textAlign(TextAlign.Center)
        .fontColor($r('app.color.watch_text_primary'))
        .copyOption(CopyOptions.None)
        .width('100%')
        .opacity(this.lines.length > 0 && this.viewportHeight > 0 ? 0 : 1)
        .onAreaChange((_previous: Area, area: Area) => {
          this.measure(area);
        });
      if (this.lines.length > 0 && this.viewportHeight > 0) {
        ForEach(this.visibleRows(), (index: number) => {
          Text(this.lines[index])
            .fontSize(18)
            .fontColor($r('app.color.watch_text_primary'))
            .textAlign(TextAlign.Center)
            .maxLines(1)
            .height(this.rowHeight)
            .width('100%')
            .position({ x: 0, y: this.rowHeight * index })
            .scale({ x: this.scaleAt(index), y: this.scaleAt(index) })
            .opacity(this.opacityAt(index))
            .hitTestBehavior(HitTestMode.None)
            .accessibilityLevel('no');
        }, (index: number) => index.toString() + '-' + this.measuredWidth);
      }
    }
    .width('100%');
  }
}
