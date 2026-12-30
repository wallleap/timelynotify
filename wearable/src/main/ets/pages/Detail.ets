import { curves, display } from '@kit.ArkUI';
import { WatchReadingBody } from '../components/WatchReadingBody';
import { WatchMessage } from '../services/WatchSyncProtocol';
import { WatchSyncService } from '../services/WatchSyncService';
import { formatVerificationCode, formatWatchFullTime } from '../utils/WatchFormat';

/** 通知详情：标题随正文滚动方向弹性收放，正文连续滚动，并允许表冠与触摸共同控制阅读位置。 */
@Entry
@Component
struct WatchDetail {
  @State message: WatchMessage | null = null;
  @State expired: boolean = false;
  // 无法获取形状时采用圆屏留白，确保返回入口始终在可见区域。
  @State isRound: boolean = true;
  @State viewportTop: number = 0;
  @State viewportHeight: number = 0;
  @State headerHidden: boolean = false;
  // 标题实测高度含圆屏上方避让留白，收起后全部让给正文。
  @State headerHeight: number = 0;
  // 仅记录当前方向主动滚动的累计距离（vp），不随惯性或回弹切换。
  private headerTravel: number = 0;
  private messageId: string = '';
  private scroller: Scroller = new Scroller();
  private expiryTimer: number = -1;

  aboutToAppear(): void {
    try {
      this.isRound = display.getDefaultDisplaySync().screenShape === display.ScreenShape.ROUND;
    } catch (_error) {
      this.isRound = true;
    }
    try {
      const params: Record<string, Object> | undefined =
        this.getUIContext().getRouter().getParams() as Record<string, Object> | undefined;
      if (params && typeof params['id'] === 'string') {
        this.messageId = params['id'] as string;
      }
    } catch (_error) {
      this.messageId = '';
    }
    this.loadMessage();
  }

  onPageShow(): void {
    // 收到撤销或新快照时立即替换屏幕内容，不等待下一次过期检查。
    WatchSyncService.setListener((): void => this.loadMessage());
    this.loadMessage();
    this.startExpiryTimer();
  }

  onPageHide(): void {
    WatchSyncService.setListener(null);
    this.stopExpiryTimer();
  }

  aboutToDisappear(): void {
    this.stopExpiryTimer();
  }

  private loadMessage(): void {
    const found: WatchMessage | null = WatchSyncService.findMessage(this.messageId);
    if (found === null) {
      this.resetHeader();
      this.message = null;
      this.expired = true;
      return;
    }
    // 同步替换正文可能缩短内容，先恢复返回入口再更新显示。
    if (found !== this.message) {
      this.resetHeader();
    }
    this.message = found;
    this.expired = false;
  }

  private startExpiryTimer(): void {
    this.stopExpiryTimer();
    this.expiryTimer = setInterval((): void => {
      this.loadMessage();
    }, 15000);
  }

  private stopExpiryTimer(): void {
    if (this.expiryTimer >= 0) {
      clearInterval(this.expiryTimer);
      this.expiryTimer = -1;
    }
  }

  private goBack(): void {
    this.getUIContext().getRouter().back();
  }

  /** 只响应用户拖动或表冠。上滑累计 12vp 收起，下滑 6vp 即弹回。 */
  private trackHeaderScroll(delta: number, source: ScrollSource): void {
    if (source !== ScrollSource.DRAG && source !== ScrollSource.OTHER_USER_INPUT) {
      return;
    }
    if (this.headerHidden) {
      this.headerTravel = Math.min(0, this.headerTravel + delta);
      if (this.headerTravel <= -6) {
        this.showHeader();
      }
    } else {
      this.headerTravel = Math.max(0, this.headerTravel + delta);
      if (this.headerTravel >= 12) {
        this.animateHeader(true);
      }
    }
  }

  /** 回到正文起点时恢复标题，覆盖短拖动后靠惯性回顶的情况。 */
  private showHeader(): void {
    this.animateHeader(false);
  }

  /** 通知过期或被替换时直接恢复标题，避免不可滚动的页面失去返回按钮。 */
  private resetHeader(): void {
    this.headerTravel = 0;
    this.headerHidden = false;
  }

  /** 弹簧同时控制标题位移、显隐和正文可用空间，反向切换沿用当前速度。 */
  private animateHeader(hidden: boolean): void {
    this.headerTravel = 0;
    if (hidden === this.headerHidden) {
      return;
    }
    this.getUIContext().animateTo({ curve: curves.springMotion(0.32, 0.82) }, () => {
      this.headerHidden = hidden;
    });
  }

  @Builder
  topBar() {
    Row() {
      Image($r('app.media.ic_back'))
        .width(40)
        .height(40)
        .padding(8)
        .fillColor($r('app.color.watch_text_primary'))
        .draggable(false)
        .accessibilityText($r('app.string.watch_back'))
        .onClick(() => {
          this.goBack();
        });
      if (this.message !== null) {
        if (this.message.readable) {
          Image($r('app.media.ic_lock'))
            .width(13)
            .height(13)
            .fillColor($r('app.color.watch_accent'))
            .margin({ right: 3 });
        }
        Text(this.message.sourceName)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.watch_accent'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1);
      }
    }
    .width(this.isRound ? '64%' : '100%')
    .height(this.isRound ? 60 : 48)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 6, right: 18, top: this.isRound ? 20 : 4 })
    .onSizeChange((_oldSize: SizeOptions, size: SizeOptions) => {
      this.headerHeight = Number(size.height);
    })
    .margin({ top: this.headerHidden ? -this.headerHeight : 0 })
    .opacity(this.headerHidden ? 0 : 1)
    .hitTestBehavior(this.headerHidden ? HitTestMode.BLOCK_DESCENDANTS : HitTestMode.Default)
    .accessibilityLevel(this.headerHidden ? 'no-hide-descendants' : 'auto');
  }

  @Builder
  statePanel(title: Resource, description: Resource) {
    Column({ space: 10 }) {
      Text(title)
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.watch_text_primary'))
        .textAlign(TextAlign.Center);
      Text(description)
        .fontSize(14)
        .fontColor($r('app.color.watch_text_secondary'))
        .textAlign(TextAlign.Center)
        .lineHeight(19);
      Button($r('app.string.watch_back'), { type: ButtonType.Capsule })
        .height(40)
        .fontSize(15)
        .fontColor($r('app.color.watch_bg'))
        .backgroundColor($r('app.color.watch_accent'))
        .onClick(() => {
          this.goBack();
        });
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
    .padding({ left: 26, right: 26, bottom: 36 });
  }

  @Builder
  messageContent(message: WatchMessage) {
    Column({ space: 6 }) {
      Text(formatWatchFullTime(message.timestamp))
        .fontSize(12)
        .fontColor($r('app.color.watch_text_tertiary'));

      if (message.isEncrypted && !message.readable) {
        Image($r('app.media.ic_lock'))
          .width(32)
          .height(32)
          .fillColor($r('app.color.watch_text_secondary'))
          .draggable(false)
          .margin({ top: 4 });
        Text(message.title)
          .fontSize(21)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.watch_text_primary'))
          .textAlign(TextAlign.Center);
        Text(message.decryptionFailed ? message.subtitle : $r('app.string.watch_encrypted_note'))
          .fontSize(14)
          .fontColor($r('app.color.watch_text_secondary'))
          .textAlign(TextAlign.Center)
          .lineHeight(21);
      } else {
        if (message.hasVerificationCode) {
          Column({ space: 4 }) {
            Text($r('app.string.watch_code_label'))
              .fontSize(13)
              .fontColor($r('app.color.watch_text_secondary'));
            Text(formatVerificationCode(message.verificationCode))
              .fontSize(message.verificationCode.length > 6 ? 26 : 34)
              .maxLines(1)
              .minFontSize(14)
              .maxFontSize(message.verificationCode.length > 6 ? 26 : 34)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.watch_code'))
              .fontFeature('"tnum" on')
              .letterSpacing(1.5)
              .textAlign(TextAlign.Center);
          }
          .width('100%')
          .padding({ top: 8, bottom: 10 });
        }
        if (message.title.length > 0) {
          Text(message.title)
            .fontSize(21)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.watch_text_primary'))
            .textAlign(TextAlign.Center)
            .lineHeight(27)
            .width('100%');
        }
        if (message.subtitle.length > 0) {
          Text(message.subtitle)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.watch_text_secondary'))
            .textAlign(TextAlign.Center)
            .lineHeight(20)
            .width('100%');
        }
        if (message.body.length > 0 && this.isRound) {
          WatchReadingBody({
            body: message.body,
            viewportTop: this.viewportTop,
            viewportHeight: this.viewportHeight
          }).margin({ top: 6 });
        } else if (message.body.length > 0) {
          Text(message.body)
            .fontSize(16)
            .fontColor($r('app.color.watch_text_primary'))
            .lineHeight(24)
            .textAlign(TextAlign.Start)
            .copyOption(CopyOptions.None)
            .width('100%')
            .margin({ top: 6 });
        }
        if (message.bodyTruncated) {
          Text($r('app.string.watch_truncated'))
            .fontSize(12)
            .fontColor($r('app.color.watch_text_tertiary'))
            .textAlign(TextAlign.Start)
            .lineHeight(17)
            .width('100%')
            .padding({ top: 8, bottom: 10 });
        }
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .padding({ left: 24, right: 24, top: 2, bottom: this.isRound ? 70 : 20 });
  }

  build() {
    Column() {
      this.topBar();
      if (this.message !== null && !this.expired) {
        Scroll(this.scroller) {
          this.messageContent(this.message);
        }
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .onWillScroll((_xOffset: number, yOffset: number, _state: ScrollState, source: ScrollSource) => {
          this.trackHeaderScroll(yOffset, source);
        })
        .onScrollStop(() => { this.headerTravel = 0; })
        .onReachStart(() => { this.showHeader(); })
        .focusable(true)
        .defaultFocus(true)
        .width('100%')
        .layoutWeight(1)
        .onAreaChange((_old: Area, area: Area) => {
          this.viewportTop = Number(area.globalPosition.y);
          this.viewportHeight = Number(area.height);
        })
        .onDigitalCrown((event: CrownEvent): void => {
          this.scroller.scrollBy(0, event.degree);
          event.stopPropagation();
        });
      } else {
        this.statePanel(this.expired && this.messageId.length > 0 ? $r('app.string.watch_expired_title') :
          $r('app.string.watch_no_message'),
          this.expired && this.messageId.length > 0 ? $r('app.string.watch_expired_desc') :
            $r('app.string.watch_empty_desc'));
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.watch_bg'));
  }
}
