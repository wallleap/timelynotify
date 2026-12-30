import { ArcList, ArcListItem, ArcScrollBar, curves, display, LengthMetrics } from '@kit.ArkUI';
import { WatchMessage, WatchSnapshot } from '../services/WatchSyncProtocol';
import { WatchClipboardService } from '../services/WatchClipboardService';
import { WatchNavigation } from '../services/WatchNavigation';
import { WatchPushService, WatchPushState } from '../services/WatchPushService';
import { WatchSyncService, WatchSyncState } from '../services/WatchSyncService';
import { formatWatchShortTime, watchMessagePreview, watchMessageTitle } from '../utils/WatchFormat';

class WatchSourceChoice {
  id: string = '';
  name: string = '';
}

/** 手表详情路由参数；使用显式类以满足 ArkTS 对路由对象字面量的限制。 */
class WatchDetailParams extends Object {
  id: string = '';

  constructor(id: string) {
    super();
    this.id = id;
  }
}

// 即使刷新立即失败，也保留足够长的可见反馈，避免状态切换快于一帧而看似无响应。
const WATCH_REFRESH_FEEDBACK_MS: number = 900;
const WATCH_REFRESH_SPIN_MS: number = 760;
const WATCH_COPY_FEEDBACK_MS: number = 1600;
const WATCH_COPY_NONE: number = 0;
const WATCH_COPY_SUCCESS: number = 1;
const WATCH_COPY_FAILED: number = 2;
// 独立推送连续手动重试仍未成功时，转为提示改用手机查看通知。
const WATCH_PUSH_PHONE_HINT_RETRIES: number = 3;

/** 手表通知首页：首页与来源列表的标题栏随滚动方向弹性收放，清除确认保持固定。 */
@Entry
@Component
struct WatchIndex {
  @State snapshot: WatchSnapshot = new WatchSnapshot();
  @State syncState: WatchSyncState = WatchSyncState.NO_DEVICE;
  @State pushState: WatchPushState = WatchPushState.UNCONFIGURED;
  @State pushTotal: number = 0;
  @State pushPermission: boolean = true;
  @State defaultLinkAvailable: boolean = false;
  // 独立推送失败达到重试上限后显示手机查看提示。
  @State pushPhoneHintVisible: boolean = false;
  @State copyFeedback: number = WATCH_COPY_NONE;
  @State selectedSourceId: string = '';
  @State pickerVisible: boolean = false;
  @State clearConfirmVisible: boolean = false;
  @State isRound: boolean = true;
  @State headerHidden: boolean = false;
  @State refreshPressed: boolean = false;
  @State refreshFeedback: boolean = false;
  @State refreshAngle: number = 0;
  // 根据状态文案的实际行数收回整个标题区，含圆屏上方安全留白。
  @State headerHeight: number = 0;
  // 仅累计当前方向的主动滚动距离（vp），不让每帧位移触发重绘。
  private headerTravel: number = 0;
  private listScroller: Scroller = new Scroller();
  private actionScroller: Scroller = new Scroller();
  private refreshSpinning: boolean = false;
  private refreshFeedbackTimer: number = -1;
  private copyFeedbackTimer: number = -1;
  private tickTimer: number = -1;
  // 当前失败周期内已手动重试独立推送的次数。
  private pushRetryCount: number = 0;
  private mounted: boolean = false;
  private visible: boolean = false;

  aboutToAppear(): void {
    this.mounted = true;
    try {
      this.isRound = display.getDefaultDisplaySync().screenShape === display.ScreenShape.ROUND;
    } catch (_error) {
      this.isRound = true;
    }
    WatchNavigation.setListener((messageId: string): void => {
      this.openDetailById(messageId);
    });
    this.syncFromService();
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.visible = false;
    this.clearRefreshFeedbackTimer();
    this.resetCopyFeedback();
    this.refreshFeedback = false;
    this.stopTimer();
    WatchSyncService.setListener(null);
    WatchNavigation.setListener(null);
  }

  onPageShow(): void {
    this.visible = true;
    this.resetHeader();
    WatchSyncService.setListener((): void => {
      this.syncFromService();
    });
    this.syncFromService();
    this.startTimer();
    const pendingId: string = WatchNavigation.takePending();
    if (pendingId.length > 0) {
      this.openDetailById(pendingId);
    }
    if (this.syncState === WatchSyncState.NO_DEVICE || this.syncState === WatchSyncState.OFFLINE ||
      this.syncState === WatchSyncState.ERROR) {
      WatchSyncService.refresh().catch(() => undefined);
    }
  }

  onPageHide(): void {
    this.visible = false;
    this.clearRefreshFeedbackTimer();
    this.resetCopyFeedback();
    this.refreshFeedback = false;
    this.refreshPressed = false;
    this.stopTimer();
    WatchSyncService.setListener(null);
  }

  onBackPress(): boolean {
    if (this.clearConfirmVisible) {
      this.clearConfirmVisible = false;
      this.resetCopyFeedback();
      this.resetHeader();
      return true;
    }
    if (this.pickerVisible) {
      this.pickerVisible = false;
      this.resetCopyFeedback();
      this.resetHeader();
      return true;
    }
    return false;
  }

  private startTimer(): void {
    this.stopTimer();
    this.tickTimer = setInterval((): void => {
      if (this.visible) {
        this.syncFromService();
      }
    }, 30000);
  }

  private stopTimer(): void {
    if (this.tickTimer >= 0) {
      clearInterval(this.tickTimer);
      this.tickTimer = -1;
    }
  }

  private syncFromService(): void {
    if (!this.mounted) {
      return;
    }
    this.snapshot = WatchSyncService.getSnapshot();
    this.syncState = WatchSyncService.getState();
    const pushStatus = WatchPushService.getStatus();
    this.pushState = pushStatus.state;
    this.pushTotal = pushStatus.totalCount;
    this.pushPermission = pushStatus.notificationEnabled;
    this.defaultLinkAvailable = pushStatus.defaultLinkAvailable === true;
    if (pushStatus.state === WatchPushState.ACTIVE || pushStatus.state === WatchPushState.PARTIAL ||
      pushStatus.state === WatchPushState.DISABLED || pushStatus.state === WatchPushState.UNCONFIGURED ||
      pushStatus.totalCount === 0) {
      this.resetPushPhoneHint();
    }
    if (this.selectedSourceId.length > 0) {
      const sources: WatchSourceChoice[] = this.sources();
      let exists: boolean = false;
      for (let index: number = 0; index < sources.length; index++) {
        if (sources[index].id === this.selectedSourceId) {
          exists = true;
          break;
        }
      }
      if (!exists) {
        this.selectedSourceId = '';
        this.showHeader();
      }
    }
    // 过期或撤销后列表可能不再能滚动，确保来源和刷新入口仍可用。
    if (this.headerHidden && this.messages().length < 2) {
      this.showHeader();
    }
    // 来源变化可能让列表不再可滚动，此时直接恢复唯一可见的返回入口。
    if (this.pickerVisible && this.headerHidden && this.sources().length <= 4) {
      this.resetHeader();
    }
    this.syncRefreshMotion();
  }

  /** 绑定成功或不再需要独立推送时，清除手动重试计数与手机提示。 */
  private resetPushPhoneHint(): void {
    this.pushRetryCount = 0;
    this.pushPhoneHintVisible = false;
  }

  /** 独立推送处于失败或绑定中时，手动刷新才计入重试次数。 */
  private countsAsPushRetry(): boolean {
    if (this.pushTotal <= 0 || !this.pushPermission) {
      return false;
    }
    return this.pushState === WatchPushState.TOKEN_UNAVAILABLE ||
      this.pushState === WatchPushState.NETWORK_ERROR ||
      this.pushState === WatchPushState.STARTING ||
      this.pushState === WatchPushState.REGISTERING;
  }

  /** 达到重试上限且仍处于失败态时，用手机查看提示替代普通重试引导。 */
  private shouldSuggestPhone(): boolean {
    return this.pushPhoneHintVisible && this.pushTotal > 0 && this.pushPermission &&
      (this.pushState === WatchPushState.TOKEN_UNAVAILABLE ||
        this.pushState === WatchPushState.NETWORK_ERROR);
  }

  private messages(): WatchMessage[] {
    const now: number = Date.now();
    const result: WatchMessage[] = [];
    for (let index: number = 0; index < this.snapshot.messages.length; index++) {
      const message: WatchMessage = this.snapshot.messages[index];
      if (message.isExpired(now)) {
        continue;
      }
      if (this.selectedSourceId.length === 0 || message.sourceId === this.selectedSourceId) {
        result.push(message);
      }
    }
    return result;
  }

  private sources(): WatchSourceChoice[] {
    const result: WatchSourceChoice[] = [];
    const seen: Record<string, boolean> = {};
    for (let index: number = 0; index < this.snapshot.messages.length; index++) {
      const message: WatchMessage = this.snapshot.messages[index];
      if (message.isExpired() || seen[message.sourceId] === true) {
        continue;
      }
      seen[message.sourceId] = true;
      const choice: WatchSourceChoice = new WatchSourceChoice();
      choice.id = message.sourceId;
      choice.name = message.sourceName.length > 0 ? message.sourceName : 'TimelyNotify';
      result.push(choice);
    }
    return result;
  }

  private selectedSourceName(): string {
    const list: WatchSourceChoice[] = this.sources();
    for (let index: number = 0; index < list.length; index++) {
      if (list[index].id === this.selectedSourceId) {
        return list[index].name;
      }
    }
    return '';
  }

  private statusText(): Resource {
    if (this.refreshFeedback) {
      return $r('app.string.watch_syncing');
    }
    if (this.pushTotal > 0) {
      if (!this.pushPermission) {
        return $r('app.string.watch_notification_disabled');
      }
      if (this.shouldSuggestPhone()) {
        return $r('app.string.watch_push_use_phone');
      }
      switch (this.pushState) {
        case WatchPushState.ACTIVE:
          return $r('app.string.watch_push_active');
        case WatchPushState.STARTING:
        case WatchPushState.REGISTERING:
          return $r('app.string.watch_push_connecting');
        case WatchPushState.PARTIAL:
          return $r('app.string.watch_push_partial');
        case WatchPushState.TOKEN_UNAVAILABLE:
          return $r('app.string.watch_push_unavailable');
        case WatchPushState.NETWORK_ERROR:
          return $r('app.string.watch_push_bind_failed');
        case WatchPushState.DISABLED:
          return $r('app.string.watch_push_disabled');
        default:
          break;
      }
    }
    switch (this.syncState) {
      case WatchSyncState.SYNCING:
        return $r('app.string.watch_syncing');
      case WatchSyncState.READY:
        return $r('app.string.watch_updated_at',
          this.snapshot.generatedAt > 0 ? formatWatchShortTime(this.snapshot.generatedAt) : '--:--');
      case WatchSyncState.UNAVAILABLE:
        return $r('app.string.watch_unavailable');
      case WatchSyncState.ERROR:
        return $r('app.string.watch_sync_failed');
      case WatchSyncState.OFFLINE:
        return $r('app.string.watch_not_configured');
      default:
        return $r('app.string.watch_not_configured');
    }
  }

  /** 推送状态错误使用警示色，绑定中或独立推送就绪使用强调色。 */
  private statusColor(): Resource {
    if (this.refreshFeedback) {
      return $r('app.color.watch_accent');
    }
    if (this.pushTotal > 0) {
      if (!this.pushPermission || this.pushState === WatchPushState.TOKEN_UNAVAILABLE ||
        this.pushState === WatchPushState.NETWORK_ERROR || this.pushState === WatchPushState.PARTIAL) {
        return $r('app.color.watch_danger');
      }
      if (this.pushState === WatchPushState.ACTIVE || this.pushState === WatchPushState.STARTING ||
        this.pushState === WatchPushState.REGISTERING) {
        return $r('app.color.watch_accent');
      }
      return $r('app.color.watch_text_tertiary');
    }
    if (this.syncState === WatchSyncState.ERROR || this.syncState === WatchSyncState.UNAVAILABLE) {
      return $r('app.color.watch_danger');
    }
    if (this.syncState === WatchSyncState.SYNCING) {
      return $r('app.color.watch_accent');
    }
    return $r('app.color.watch_text_tertiary');
  }

  private emptyDescription(): Resource {
    if (this.pushTotal > 0 && this.pushState === WatchPushState.ACTIVE) {
      return $r('app.string.watch_empty_active_desc');
    }
    if (this.shouldSuggestPhone()) {
      return $r('app.string.watch_empty_use_phone');
    }
    if (this.pushTotal > 0) {
      return $r('app.string.watch_empty_default_waiting');
    }
    return $r('app.string.watch_empty_desc');
  }

  private openDetailById(messageId: string): void {
    if (messageId.length === 0) {
      return;
    }
    const router = this.getUIContext().getRouter();
    const params: WatchDetailParams = new WatchDetailParams(messageId);
    let detailOnTop: boolean = false;
    try {
      // 根页面栈索引从 1 开始；详情已在栈顶时替换它，避免连续点击推送堆叠多个详情。
      detailOnTop = router.getState().index > 1;
    } catch (_error) {
      detailOnTop = false;
    }
    if (detailOnTop) {
      router.replaceUrl({ url: 'pages/Detail', params: params }).catch(() => undefined);
      return;
    }
    router.pushUrl({
      url: 'pages/Detail',
      params: params
    }).catch(() => undefined);
  }

  private openDetail(message: WatchMessage): void {
    this.openDetailById(message.id);
  }

  private chooseSource(id: string): void {
    this.resetHeader();
    this.resetCopyFeedback();
    this.selectedSourceId = id;
    this.pickerVisible = false;
    this.listScroller.scrollTo({ xOffset: 0, yOffset: 0 });
  }

  /** 只接受拖动和表冠等主动输入。上滑累计 12vp 收起，反向 6vp 即可唤回。 */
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

  /** 回到列表起点时也恢复标题，覆盖小幅拖动后靠惯性回顶的情况。 */
  private showHeader(): void {
    this.animateHeader(false);
  }

  /** 首页、来源与清除确认互换时直接恢复标题，不在新页面沿用上一页的隐藏位移。 */
  private resetHeader(): void {
    this.headerTravel = 0;
    this.headerHidden = false;
  }

  /** 同一次弹簧动画驱动标题位移、淡入淡出及列表空间变化，反向时沿用当前速度。 */
  private animateHeader(hidden: boolean): void {
    this.headerTravel = 0;
    if (hidden === this.headerHidden) {
      return;
    }
    this.getUIContext().animateTo({ curve: curves.springMotion(0.32, 0.82) }, () => {
      this.headerHidden = hidden;
    });
  }

  /** 手指按下缩小并提亮圆形底，抬起回弹；离开或取消触摸也恢复，避免卡在按下态。 */
  private setRefreshPressed(pressed: boolean): void {
    if (pressed === this.refreshPressed) {
      return;
    }
    this.getUIContext().animateTo({ duration: pressed ? 70 : 170, curve: Curve.EaseOut }, () => {
      this.refreshPressed = pressed;
    });
  }

  /** 手动刷新立即给出按压与进度反馈；快速失败仍展示最短反馈窗口，结果随后由同步状态接管。 */
  private triggerManualRefresh(): void {
    if (this.countsAsPushRetry() && this.pushRetryCount < WATCH_PUSH_PHONE_HINT_RETRIES) {
      this.pushRetryCount++;
      if (this.pushRetryCount >= WATCH_PUSH_PHONE_HINT_RETRIES) {
        this.pushPhoneHintVisible = true;
      }
    }
    this.resetHeader();
    this.refreshFeedback = true;
    this.clearRefreshFeedbackTimer();
    this.refreshFeedbackTimer = setTimeout(() => {
      this.refreshFeedbackTimer = -1;
      this.refreshFeedback = false;
      this.syncRefreshMotion();
    }, WATCH_REFRESH_FEEDBACK_MS);
    this.syncRefreshMotion();
    WatchSyncService.refresh().catch(() => undefined);
    WatchPushService.start(true).catch(() => undefined);
  }

  /** 默认服务器已经返回 device_key 时写入系统剪贴板，并用当前页内文案反馈结果。 */
  private async copyDefaultLink(): Promise<void> {
    const link: string = WatchPushService.getDefaultLink();
    if (link.length === 0) {
      this.defaultLinkAvailable = false;
      this.showCopyFeedback(false);
      return;
    }
    const copied: boolean = await WatchClipboardService.copyText(link);
    if (this.mounted) {
      this.showCopyFeedback(copied);
    }
  }

  /** 复制结果定时回退，避免离开来源面板后仍残留成功或失败提示。 */
  private showCopyFeedback(success: boolean): void {
    this.clearCopyFeedbackTimer();
    this.copyFeedback = success ? WATCH_COPY_SUCCESS : WATCH_COPY_FAILED;
    this.copyFeedbackTimer = setTimeout((): void => {
      this.copyFeedbackTimer = -1;
      if (this.mounted) {
        this.copyFeedback = WATCH_COPY_NONE;
      }
    }, WATCH_COPY_FEEDBACK_MS);
  }

  private clearCopyFeedbackTimer(): void {
    if (this.copyFeedbackTimer >= 0) {
      clearTimeout(this.copyFeedbackTimer);
      this.copyFeedbackTimer = -1;
    }
  }

  private resetCopyFeedback(): void {
    this.clearCopyFeedbackTimer();
    this.copyFeedback = WATCH_COPY_NONE;
  }

  /** 来源面板只提示默认链接状态，不把包含 device_key 的地址直接显示在圆屏上。 */
  private copyLinkText(): Resource {
    if (this.copyFeedback === WATCH_COPY_SUCCESS) {
      return $r('app.string.watch_link_copied');
    }
    if (this.copyFeedback === WATCH_COPY_FAILED) {
      return $r('app.string.watch_copy_link_failed');
    }
    return this.defaultLinkAvailable ? $r('app.string.watch_copy_default_link') :
      $r('app.string.watch_link_unavailable');
  }

  private copyLinkColor(): Resource {
    if (this.copyFeedback === WATCH_COPY_FAILED) {
      return $r('app.color.watch_danger');
    }
    return this.defaultLinkAvailable ? $r('app.color.watch_accent') :
      $r('app.color.watch_text_tertiary');
  }

  private clearRefreshFeedbackTimer(): void {
    if (this.refreshFeedbackTimer >= 0) {
      clearTimeout(this.refreshFeedbackTimer);
      this.refreshFeedbackTimer = -1;
    }
  }

  /** 手动反馈或真实同步期间持续旋转；结束与开始都走同一处，避免箭头停在中途或定时器泄漏。 */
  private syncRefreshMotion(): void {
    const active: boolean = this.refreshFeedback || this.syncState === WatchSyncState.SYNCING;
    if (active === this.refreshSpinning) {
      return;
    }
    this.refreshSpinning = active;
    if (active) {
      this.refreshAngle = 0;
      this.getUIContext().animateTo({
        duration: WATCH_REFRESH_SPIN_MS,
        curve: Curve.Linear,
        iterations: -1
      }, () => {
        this.refreshAngle = 360;
      });
    } else {
      this.getUIContext().animateTo({ duration: 0 }, () => {
        this.refreshAngle = 0;
      });
    }
  }

  /** 标题与状态共用一列，给圆屏边缘和独立刷新热区留出空间。 */
  @Builder
  header() {
    Row() {
      Column({ space: 2 }) {
        Row({ space: 2 }) {
          Text(this.selectedSourceId.length > 0 ? this.selectedSourceName() : $r('app.string.watch_title'))
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.watch_text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1);
          Image($r('app.media.ic_chevron_down'))
            .width(16)
            .height(16)
            .fillColor($r('app.color.watch_text_secondary'))
            .draggable(false);
        }
        .width('100%');
        Text(this.statusText())
          .fontSize(11)
          .fontColor(this.statusColor())
          .maxLines(2)
          .textAlign(TextAlign.Center)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
      }
      .constraintSize({ minHeight: 40 })
      .justifyContent(FlexAlign.Center)
      .layoutWeight(1)
      .onClick(() => {
        this.pickerVisible = true;
        this.resetCopyFeedback();
        this.resetHeader();
      });
      Image($r('app.media.ic_refresh'))
        .width(40)
        .height(40)
        .padding(10)
        .rotate({ angle: this.refreshAngle })
        .scale({ x: this.refreshPressed ? 0.86 : 1, y: this.refreshPressed ? 0.86 : 1 })
        .fillColor(this.refreshPressed ? $r('app.color.watch_accent_pressed') : $r('app.color.watch_accent'))
        .backgroundColor(this.refreshPressed ? $r('app.color.watch_surface_high') : Color.Transparent)
        .borderRadius(20)
        .draggable(false)
        .accessibilityText($r('app.string.watch_refresh'))
        .onTouch((event: TouchEvent) => {
          if (event.type === TouchType.Down) {
            this.setRefreshPressed(true);
          } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
            this.setRefreshPressed(false);
          }
        })
        .onClick(() => {
          this.triggerManualRefresh();
        });
    }
    .padding({ top: this.isRound ? 20 : 8, bottom: 4 })
    .width(this.isRound ? '64%' : '90%')
    .onSizeChange((_oldSize: SizeOptions, size: SizeOptions) => {
      this.headerHeight = Number(size.height);
    })
    .margin({ top: this.headerHidden ? -this.headerHeight : 0 })
    .opacity(this.headerHidden ? 0 : 1)
    .hitTestBehavior(this.headerHidden ? HitTestMode.BLOCK_DESCENDANTS : HitTestMode.Default)
    .accessibilityLevel(this.headerHidden ? 'no-hide-descendants' : 'auto');
  }

  @Builder
  messageCard(message: WatchMessage) {
    Column({ space: 4 }) {
      Row({ space: 5 }) {
        if (message.isEncrypted) {
          Image($r('app.media.ic_lock'))
            .width(12)
            .height(12)
            .fillColor($r('app.color.watch_text_tertiary'))
            .draggable(false);
        }
        Text(message.sourceName)
          .fontSize(12)
          .fontColor($r('app.color.watch_text_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1);
        Text(formatWatchShortTime(message.timestamp))
          .fontSize(12)
          .fontColor($r('app.color.watch_text_tertiary'));
      }
      .width('100%');

      if (message.hasVerificationCode && (!message.isEncrypted || message.readable)) {
        // 掩码独占一行，避免系统字体把提示文字挤成单字换行。
        Column({ space: 2 }) {
          Text($r('app.string.watch_code_type'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.watch_text_primary'));
          Text('••• •••')
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.watch_code'));
          Text($r('app.string.watch_code_hidden'))
            .fontSize(12)
            .fontColor($r('app.color.watch_text_secondary'));
        }
        .width('100%');
      } else {
        Text(watchMessageTitle(message))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.watch_text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .lineHeight(21)
          .width('100%');
        if (watchMessagePreview(message).length > 0) {
          Text(watchMessagePreview(message))
            .fontSize(13)
            .fontColor($r('app.color.watch_text_secondary'))
            .maxLines(message.isEncrypted && !message.readable ? 1 : 2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .lineHeight(17)
            .width('100%');
        }
      }
    }
    .width(this.isRound ? '80%' : '100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 14, right: 14, top: 10, bottom: 11 })
    .backgroundColor($r('app.color.watch_surface'))
    .borderRadius(16)
    .onClick(() => {
      this.openDetail(message);
    });
  }

  @Builder
  roundMessageList() {
    ArcList({ scroller: this.listScroller }) {
      ForEach(this.messages(), (message: WatchMessage) => {
        ArcListItem() {
          this.messageCard(message);
        }
      }, (message: WatchMessage) => this.snapshot.snapshotId + message.id);
    }
    .space(LengthMetrics.vp(6))
    .digitalCrownSensitivity(CrownSensitivity.MEDIUM)
    .onWillScroll((delta: number, _state: ScrollState, source: ScrollSource) => {
      this.trackHeaderScroll(delta, source);
    })
    .onScrollStop(() => { this.headerTravel = 0; })
    .onReachStart(() => { this.showHeader(); })
    .scrollBar(BarState.Off)
    .width('100%')
    .layoutWeight(1);
    this.dialScrollBar(this.listScroller);
  }

  /** 标题收放时列表圆心会移动，滚动条始终按整屏定位，沿表盘内缘显示并让触摸穿透。 */
  @Builder
  dialScrollBar(controller: Scroller) {
    ArcScrollBar({ scroller: controller, state: BarState.Auto })
      .width('98%')
      .height('98%')
      .position({ x: '1%', y: '1%' })
      .hitTestBehavior(HitTestMode.None);
  }

  @Builder
  flatMessageList() {
    List({ space: 6, scroller: this.listScroller }) {
      ForEach(this.messages(), (message: WatchMessage) => {
        ListItem() {
          this.messageCard(message);
        }
      }, (message: WatchMessage) => this.snapshot.snapshotId + message.id);
    }
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
    .onWillScroll((delta: number, _state: ScrollState, source: ScrollSource) => {
      this.trackHeaderScroll(delta, source);
    })
    .onScrollStop(() => { this.headerTravel = 0; })
    .onReachStart(() => { this.showHeader(); })
    .padding({ left: 8, right: 8, bottom: 28 })
    .width('100%')
    .layoutWeight(1);
  }

  @Builder
  emptyState() {
    Scroll(this.actionScroller) {
      Column({ space: 6 }) {
        Text($r('app.string.watch_empty_title'))
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.watch_text_primary'));
        Text(this.emptyDescription())
          .fontSize(13)
          .fontColor($r('app.color.watch_text_secondary'))
          .textAlign(TextAlign.Center)
          .lineHeight(17);
        Button($r('app.string.watch_retry'), { type: ButtonType.Capsule })
          .height(40)
          .fontSize(15)
          .fontColor($r('app.color.watch_bg'))
          .backgroundColor($r('app.color.watch_accent'))
          .width('64%')
          .onClick(() => {
            this.triggerManualRefresh();
          });
      }
      .width('100%')
      .padding({ left: 24, right: 24, top: 8, bottom: 28 });
    }
    .scrollBar(BarState.Off)
    .focusable(true)
    .defaultFocus(true)
    .width('100%')
    .layoutWeight(1)
    .onDigitalCrown((event: CrownEvent): void => {
      this.actionScroller.scrollBy(0, event.degree);
      event.stopPropagation();
    });
  }

  @Builder
  sourceOption(id: string, name: ResourceStr, danger: boolean = false) {
    Row({ space: 8 }) {
      Text(name)
        .fontSize(16)
        .fontWeight(this.selectedSourceId === id && !danger ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(danger ? $r('app.color.watch_danger') :
          (this.selectedSourceId === id ? $r('app.color.watch_accent') : $r('app.color.watch_text_primary')))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1);
      if (this.selectedSourceId === id && !danger) {
        Text('✓')
          .fontSize(17)
          .fontColor($r('app.color.watch_accent'));
      }
    }
    .width(this.isRound ? '80%' : '100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .backgroundColor($r('app.color.watch_surface'))
    .borderRadius(14)
    .onClick(() => {
      if (danger) {
        this.clearConfirmVisible = true;
        this.pickerVisible = false;
        this.resetCopyFeedback();
        this.resetHeader();
      } else {
        this.chooseSource(id);
      }
    });
  }

  @Builder
  copyDefaultLinkOption() {
    Row({ space: 8 }) {
      Image($r('app.media.copy'))
        .width(16)
        .height(16)
        .fillColor(this.copyLinkColor())
        .draggable(false);
      Text(this.copyLinkText())
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.copyLinkColor())
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1);
    }
    .width(this.isRound ? '80%' : '100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .backgroundColor($r('app.color.watch_surface'))
    .borderRadius(14)
    .opacity(this.defaultLinkAvailable ? 1 : 0.64)
    .enabled(this.defaultLinkAvailable)
    .accessibilityText(this.copyLinkText())
    .onClick(() => {
      if (this.defaultLinkAvailable) {
        this.copyDefaultLink().catch(() => undefined);
      }
    });
  }

  @Builder
  pickerHeader() {
    Row({ space: 8 }) {
      Image($r('app.media.ic_back'))
        .width(40)
        .height(40)
        .padding(9)
        .fillColor($r('app.color.watch_text_primary'))
        .draggable(false)
        .accessibilityText($r('app.string.watch_back'))
        .onClick(() => {
          this.pickerVisible = false;
          this.resetCopyFeedback();
          this.resetHeader();
        });
      Text($r('app.string.watch_sources'))
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.watch_text_primary'))
        .maxLines(1);
    }
    .width(this.isRound ? '64%' : '100%')
    .constraintSize({ minHeight: 48 })
    .alignItems(VerticalAlign.Center)
    .padding({ left: 6, right: 6, top: this.isRound ? 20 : 4, bottom: 4 })
    .onSizeChange((_oldSize: SizeOptions, size: SizeOptions) => {
      this.headerHeight = Number(size.height);
    })
    .margin({ top: this.headerHidden ? -this.headerHeight : 0 })
    .opacity(this.headerHidden ? 0 : 1)
    .hitTestBehavior(this.headerHidden ? HitTestMode.BLOCK_DESCENDANTS : HitTestMode.Default)
    .accessibilityLevel(this.headerHidden ? 'no-hide-descendants' : 'auto');
  }

  @Builder
  roundSourcePicker() {
    ArcList({ scroller: this.actionScroller }) {
      ArcListItem() {
        this.sourceOption('', $r('app.string.watch_all'));
      }
      ForEach(this.sources(), (source: WatchSourceChoice) => {
        ArcListItem() {
          this.sourceOption(source.id, source.name);
        }
      }, (source: WatchSourceChoice) => source.id);
      ArcListItem() {
        this.copyDefaultLinkOption();
      }
      ArcListItem() {
        this.sourceOption('__clear__', $r('app.string.watch_clear_cache'), true);
      }
    }
    .space(LengthMetrics.vp(6))
    .digitalCrownSensitivity(CrownSensitivity.MEDIUM)
    .onWillScroll((delta: number, _state: ScrollState, source: ScrollSource) => {
      this.trackHeaderScroll(delta, source);
    })
    .onScrollStop(() => { this.headerTravel = 0; })
    .onReachStart(() => { this.showHeader(); })
    .scrollBar(BarState.Off)
    .width('100%')
    .layoutWeight(1);
    this.dialScrollBar(this.actionScroller);
  }

  @Builder
  flatSourcePicker() {
    List({ space: 6, scroller: this.actionScroller }) {
      ListItem() {
        this.sourceOption('', $r('app.string.watch_all'));
      }
      ForEach(this.sources(), (source: WatchSourceChoice) => {
        ListItem() {
          this.sourceOption(source.id, source.name);
        }
      }, (source: WatchSourceChoice) => source.id);
      ListItem() {
        this.copyDefaultLinkOption();
      }
      ListItem() {
        this.sourceOption('__clear__', $r('app.string.watch_clear_cache'), true);
      }
    }
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
    .onWillScroll((delta: number, _state: ScrollState, source: ScrollSource) => {
      this.trackHeaderScroll(delta, source);
    })
    .onScrollStop(() => { this.headerTravel = 0; })
    .onReachStart(() => { this.showHeader(); })
    .padding({ left: 8, right: 8, bottom: 28 })
    .width('100%')
    .layoutWeight(1);
  }

  @Builder
  clearConfirmation() {
    Scroll(this.actionScroller) {
      Column({ space: 6 }) {
        Text($r('app.string.watch_clear_title'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.watch_text_primary'))
          .textAlign(TextAlign.Center);
        Text($r('app.string.watch_clear_confirm'))
          .fontSize(13)
          .fontColor($r('app.color.watch_text_secondary'))
          .textAlign(TextAlign.Center)
          .lineHeight(17);
        Button($r('app.string.watch_clear_action'), { type: ButtonType.Capsule })
          .height(40)
          .width('64%')
          .fontSize(15)
          .fontColor($r('app.color.watch_bg'))
          .backgroundColor($r('app.color.watch_danger'))
          .onClick(() => {
            WatchSyncService.clearCache();
            this.clearConfirmVisible = false;
            this.resetHeader();
            this.selectedSourceId = '';
            this.syncFromService();
          });
        Button($r('app.string.watch_cancel'), { type: ButtonType.Capsule })
          .height(40)
          .width('64%')
          .fontSize(15)
          .fontColor($r('app.color.watch_text_primary'))
          .backgroundColor($r('app.color.watch_surface_high'))
          .onClick(() => {
            this.clearConfirmVisible = false;
            this.resetHeader();
          });
      }
      .width('100%')
      .padding({ left: 26, right: 26, top: 32, bottom: 26 });
    }
    .scrollBar(BarState.Off)
    .focusable(true)
    .defaultFocus(true)
    .width('100%')
    .height('100%')
    .onDigitalCrown((event: CrownEvent): void => {
      this.actionScroller.scrollBy(0, event.degree);
      event.stopPropagation();
    });
  }

  build() {
    Column() {
      if (this.clearConfirmVisible) {
        this.clearConfirmation();
      } else if (this.pickerVisible) {
        this.pickerHeader();
        if (this.isRound) {
          this.roundSourcePicker();
        } else {
          this.flatSourcePicker();
        }
      } else {
        this.header();
        if (this.messages().length === 0) {
          this.emptyState();
        } else if (this.isRound) {
          this.roundMessageList();
        } else {
          this.flatMessageList();
        }
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.watch_bg'));
  }
}
