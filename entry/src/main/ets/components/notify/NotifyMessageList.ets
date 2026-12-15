import { NotifyMessage } from '../../model/NotifyMessage';
import { notifyIdentity } from '../../utils/NotifyIdentity';
import { buildNotifySections, NotifySection } from './NotifyViewTypes';
import { NotifyContextAction, NotifyContextMenu, NotifyContextTarget } from './NotifyContextMenu';
import { NotifyMessageCard } from './NotifyMessageCard';
import { NotifyGroupCard } from './NotifyGroupCard';
import { NotifyGroupExpandedHeader } from './NotifyGroupExpandedHeader';
import { NotifyGroupMessageRow } from './NotifyGroupMessageRow';
import { NotifySwipeDelete, NotifySwipeDeleteController } from './NotifySwipeDelete';
import {
  SWIPE_DELETE_TRIGGER_DISTANCE,
  swipeDeleteProgress
} from './NotifySwipeDeleteState';
import { ListStatusFooter } from '../ListStatusFooter';
import { isWithinNotifyPrefetchRange, NotifyPageCard, NotifyPageEntrance } from './NotifyPagination';
import { NotifySandController, NotifySandRow } from './NotifySandRow';
import {
  buildNotifyListRows,
  NOTIFY_LIST_ROW_GROUP_CARD,
  NOTIFY_LIST_ROW_GROUP_HEADER,
  NOTIFY_LIST_ROW_GROUP_MESSAGE,
  NOTIFY_LIST_ROW_GROUP_MORE,
  NOTIFY_LIST_ROW_MESSAGE,
  NotifyListDataSource,
  NotifyListRow
} from './NotifyListDataSource';

// 「跳到底部」长距离穿越时，先无动画定位到距末项多少个 ListItem 的位置，再做这一小段平滑滚动。
const SCROLL_TO_BOTTOM_SMOOTH_RANGE: number = 5;
// 列表左右内边距；两种标题栏布局下方均沿用同一间距，保持卡片四周留白一致。
const LIST_EDGE_SPACING: number = 16;

// 「跳到底部」自动滚动状态机：idle=无进行中的自动滚动；jumping=已无动画瞬跳到末段附近，
// 等待 onScrollIndex 确认后再平滑收尾；smoothing=正在执行最终短程平滑滚动，onScrollStop 后结束。
const AUTO_SCROLL_IDLE: number = 0;
const AUTO_SCROLL_JUMPING: number = 1;
const AUTO_SCROLL_SMOOTHING: number = 2;

/** 通知列表渲染层：只接收状态快照并通过回调将用户操作交还页面。 */
@Component
export struct NotifyMessageList {
  @Prop @Watch('reloadDataSource') messages: NotifyMessage[] = [];
  @Prop isEditing: boolean = false;
  // 搜索或页面转场期间，隐藏的底层列表不响应长按。
  @Prop contextMenuDisabled: boolean = false;
  // 多选、搜索转场、握姿切换或防窥期间禁用左滑直删，避免误触或泄露内容。
  @Prop swipeDisabled: boolean = false;
  @Prop contextMenuScope: string = '';
  @Prop @Watch('reloadDataSource') selectedIds: string[] = [];
  @Prop @Watch('reloadDataSource') expandedGroups: string[] = [];
  @Prop groupCardHeights: Map<string, number> = new Map<string, number>();
  @Prop @Watch('reloadDataSource') groupTotals: Map<string, number> = new Map<string, number>();
  // 每个 group_key 当前选中的缓存消息数（由页面异步查询数据库后传入）
  @Prop @Watch('reloadDataSource') selectedGroupCounts: Map<string, number> = new Map<string, number>();
  // 未取得当前选择的完整计数时，由分组组件展示未知占位。
  @Prop @Watch('reloadDataSource') selectedGroupCountsKnown: boolean = false;
  @Prop groupLoadingMore: Set<string> = new Set<string>();
  // 是否启用分组显示（false 时所有消息平铺）
  @Prop @Watch('reloadDataSource') groupEnabled: boolean = true;
  // 平铺态的本地历史分页状态；分组态继续使用组内「加载更多」。
  @Prop flatHasMore: boolean = false;
  @Prop flatLoadingMore: boolean = false;
  @Prop flatPageFailed: boolean = false;
  @Prop statusBarHeight: number = 0;
  @Prop navBarHeight: number = 0;
  // 页面按底部导航形态计算出的列表末尾占位，避免侧边导航继续预留 Tab 高度。
  @Prop bottomSpacerHeight: number = 0;
  @Prop topInset: number = 0;
  // 「跳到底部」触发信号：页面每次自增，Watch 到变化后执行两段式定位滚动。
  @Prop @Watch('onScrollToBottomRequested') scrollToBottomSignal: number = 0;
  listScroller: ListScroller = new ListScroller();
  pageEntrance: NotifyPageEntrance = new NotifyPageEntrance();
  sandController: NotifySandController = new NotifySandController();
  // 主 List 唯一的数据源；分组内消息删除时可直接发送 onDataDelete。
  private dataSource: NotifyListDataSource = new NotifyListDataSource();
  // 每个可见消息行独立持有开盖控制器，避免滑动时刷新整张列表。
  private swipeControllers: Map<string, NotifySwipeDeleteController> =
    new Map<string, NotifySwipeDeleteController>();
  // 当前可视区最后一个 ListItem 的绝对索引（由 onScrollIndex 维护），用于估算距末尾的剩余行数。
  private visibleEndIndex: number = 0;
  // 「跳到底部」自动滚动当前阶段；见顶部 AUTO_SCROLL_* 常量的状态机说明。
  private autoScrollState: number = AUTO_SCROLL_IDLE;
  // 本次自动滚动请求的目标末项绝对索引，供状态机判断瞬跳是否到位。
  private autoScrollTargetIndex: number = -1;
  // 平滑滚动兜底定时器：无位移时 onScrollStop 可能不触发，到期强制收尾，避免标记卡死。
  private autoScrollTimeoutId: number = -1;

  onContextAction: (action: NotifyContextAction, target: NotifyContextTarget) => void = () => {};

  onListTopChange: (top: number) => void = (_top: number) => {
  };

  onLoadMoreInGroup: (groupKey: string) => void = (_groupKey: string) => {
  };
  onLoadMoreFlat: () => void = () => {
  };
  onToggleSelect: (id: string) => void = (_id: string) => {
  };
  onSetSelected: (id: string, selected: boolean) => void = (_id: string, _selected: boolean) => {
  };
  onToggleGroupSelection: (messages: NotifyMessage[]) => void = (_messages: NotifyMessage[]) => {
  };
  onSetGroupSelection: (messages: NotifyMessage[], selected: boolean) => void =
    (_messages: NotifyMessage[], _selected: boolean) => {
    };
  onToggleGroupExpanded: (groupKey: string) => void = (_groupKey: string) => {
  };
  onOpenMessage: (message: NotifyMessage) => void = (_message: NotifyMessage) => {
  };
  onOpenGroup: (section: NotifySection) => void = (_section: NotifySection) => {
  };
  onHeightChange: (groupKey: string, height: number) => void = (_groupKey: string, _height: number) => {
  };
  onDeleteOne: (message: NotifyMessage) => void = (_message: NotifyMessage) => {
  };
  // 成功后由数据源移除该行；拒绝或失败时还原原生侧滑位置。
  onSwipeDelete: (message: NotifyMessage) => Promise<boolean> = (_message: NotifyMessage) => Promise.resolve(false);
  onOpenUrl: (url: string) => void = (_url: string) => {
  };
  onCopyCode: (code: string) => void = (_code: string) => {
  };
  onCopyUrl: (url: string) => void = (_url: string) => {
  };
  // 列表滚动事件回调：把 scrollOffset 与 scrollState 交还页面，由页面决定「跳到底部」按钮显隐。
  // scrollOffset > 0 表示列表向上滚动（手指上滑），< 0 表示列表向下滚动（手指下滑）。
  onListScroll: (scrollOffset: number, scrollState: ScrollState) => void =
    (_scrollOffset: number, _scrollState: ScrollState) => {
    };
  // 系统状态栏回顶可能不逐帧发送 onDidScroll；滚动开始时通知页面采样 Scroller 实际位置。
  onListScrollStart: () => void = () => {
  };
  // 真实手指按下列表；页面借此区分用户滚动与自动贴底后的回弹事件。
  onListTouchDown: () => void = () => {
  };
  onListScrollStop: () => void = () => {
  };
  // 列表到达起点（顶部）回调：双击状态栏等编程式滚动回到顶部时 onDidScroll 可能不触发，
  // 通过 onReachStart 兜底确保「跳到底部」按钮隐藏。
  onListReachStart: () => void = () => {
  };
  // 到达列表底部时通知页面隐藏「跳到底部」按钮，避免滚动停止后的回弹回调使其重现。
  onListReachEnd: () => void = () => {
  };
  // 一次自动定位滚动（含两段式的最终平滑段）真正结束时回调，供页面解除 isAutoScrolling 屏蔽。
  // 普通手指滚动停止同样会触发，页面侧仅幂等清标记，无副作用。
  onAutoScrollEnd: () => void = () => {
  };

  aboutToAppear(): void {
    this.reloadDataSource();
  }

  aboutToDisappear(): void {
    this.swipeControllers.clear();
  }

  build() {
    List({ space: 0, scroller: this.listScroller }) {
      // 顶部占位：避让标题栏与覆盖在列表上层的错误 Banner，再留出与列表左右边距相同的间距。
      ListItem() {
        Row()
          .width('100%')
          .height(this.topInset + LIST_EDGE_SPACING);
      }

      LazyForEach(this.dataSource, (row: NotifyListRow) => {
        if (row.type === NOTIFY_LIST_ROW_MESSAGE && row.message !== null) {
          ListItem() {
            NotifySandRow({
              rowKey: `list:${notifyIdentity(row.message!)}`,
              spaceAfter: row.spaceAfter,
              controller: this.sandController,
              content: (): void => { this.pagedFlatRow(row); }
            });
          }
          .id(this.swipeController(this.rowSwipeKey(row.message!)).nodeId)
          .swipeAction({
            end: {
              builder: () => { this.deleteOne(row.message!, this.rowSwipeKey(row.message!)); },
              actionAreaDistance: SWIPE_DELETE_TRIGGER_DISTANCE,
              onAction: () => { this.handleSwipeAction(row.message!); },
              onStateChange: (state: SwipeActionState) => {
                if (state === SwipeActionState.ACTIONING) {
                  this.handleSwipeAction(row.message!);
                }
              }
            },
            onOffsetChange: (offset: number) => {
              this.swipeController(this.rowSwipeKey(row.message!)).setProgress(swipeDeleteProgress(offset));
            }
          });
        } else if (row.type === NOTIFY_LIST_ROW_GROUP_CARD && row.section !== null) {
          ListItem() {
            NotifySandRow({
              // 折叠分组卡独立登记；整组或组内消息全部删除时可复用同一沙化擦除。
              rowKey: `list:${row.key}`,
              spaceAfter: row.spaceAfter,
              controller: this.sandController,
              content: (): void => { this.groupCardContent(row); }
            });
          }
        } else if (row.type === NOTIFY_LIST_ROW_GROUP_HEADER && row.section !== null) {
          ListItem() {
            this.expandedHeader(row.section);
          }.margin({ bottom: row.spaceAfter })
        } else if (row.type === NOTIFY_LIST_ROW_GROUP_MESSAGE && row.message !== null && row.section !== null) {
          ListItem() {
            NotifySandRow({
              rowKey: `list:${notifyIdentity(row.message!)}`,
              spaceAfter: row.spaceAfter,
              controller: this.sandController,
              content: (): void => { this.expandedMessageContent(row); }
            });
            // 外层 ListItem 不绘制卡片背景，避免复用后旧的方角背景遮住新末条的圆角；
            // NotifyGroupMessageRow 自身依据 isLast 负责背景、裁剪和圆角。
          }
          .id(this.swipeController(this.rowSwipeKey(row.message!)).nodeId)
          .swipeAction({
            end: {
              builder: () => { this.deleteOne(row.message!, this.rowSwipeKey(row.message!)); },
              actionAreaDistance: SWIPE_DELETE_TRIGGER_DISTANCE,
              onAction: () => { this.handleSwipeAction(row.message!); },
              onStateChange: (state: SwipeActionState) => {
                if (state === SwipeActionState.ACTIONING) {
                  this.handleSwipeAction(row.message!);
                }
              }
            },
            onOffsetChange: (offset: number) => {
              this.swipeController(this.rowSwipeKey(row.message!)).setProgress(swipeDeleteProgress(offset));
            }
          });
        } else if (row.type === NOTIFY_LIST_ROW_GROUP_MORE && row.section !== null) {
          ListItem() {
            this.groupLoadMoreFooter(row.section);
          }
          .backgroundColor($r('app.color.color_bg_surface'))
          .borderRadius({
            topLeft: 0,
            topRight: 0,
            bottomLeft: 12,
            bottomRight: 12
          })
          .clip(true)
          .margin({ bottom: row.spaceAfter })
          .onClick(() => {
            if (!this.groupLoading(row.section!)) {
              this.onLoadMoreInGroup(row.section!.groupKey);
            }
          });
        }
      }, (row: NotifyListRow) => row.key);
      ListItem() {
        ListStatusFooter({
          loading: !this.groupEnabled && this.flatLoadingMore,
          hasMore: !this.groupEnabled && this.flatHasMore,
          failed: !this.groupEnabled && this.flatPageFailed,
          paging: !this.groupEnabled
        });
      }.onClick(() => {
        if (!this.groupEnabled && (this.flatHasMore || this.flatPageFailed) && !this.flatLoadingMore) {
          this.onLoadMoreFlat();
        }
      });

      ListItem() {
        Row()
          .width('100%')
          .height(this.bottomSpacerHeight);
      }
    }
    .width('100%')
    .height('100%')
    .cachedCount(3)
    .padding({ left: LIST_EDGE_SPACING, right: LIST_EDGE_SPACING })
    .align(Alignment.Top)
    .clip(false)
    // 不足一屏也给手势回弹反馈。
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
    .onAreaChange((_old: Area, area: Area) => {
      this.onListTopChange(area.globalPosition.y as number);
    })
    .onDidScroll((scrollOffset: number, scrollState: ScrollState) => {
      this.onListScroll(scrollOffset, scrollState);
    })
    .onScrollStart(() => {
      this.onListScrollStart();
    })
    .onReachStart(() => {
      this.onListReachStart();
    })
    .onReachEnd(() => {
      this.onListReachEnd();
      this.prefetchFlatPage();
    })
    .onTouch((event: TouchEvent) => {
      // onScrollStart 也会在 Scroller 发起的带动画滚动开始时触发，不能识别用户输入；
      // 用 onTouch 的 Down 事件：仅真实手指按下时中断自动滚动，避免第二段 scrollToIndex(true)
      // 启动瞬间被误判为用户手势而提前清状态。
      if (event.type === TouchType.Down) {
        this.interruptAutoScroll();
        this.onListTouchDown();
      }
    })
    .onScrollIndex((firstVisibleIndex: number, lastVisibleIndex: number, _centerIndex: number) => {
      // 记录可视区末尾 ListItem 绝对索引，供「跳到底部」判断剩余行数与驱动瞬跳后的第二段。
      this.visibleEndIndex = lastVisibleIndex;
      this.advanceAutoScrollAfterJump(lastVisibleIndex);
      if (isWithinNotifyPrefetchRange(this.dataSource.totalCount(), firstVisibleIndex, lastVisibleIndex)) {
        this.prefetchFlatPage();
      }
      // 若系统回顶不派发 onScrollStart/onDidScroll，索引变化仍可启动位置采样。
      this.onListScrollStart();
    })
    .onScrollStop(() => {
      this.onListScrollStop();
      // 仅平滑滚动态（smoothing）结束后清除；瞬跳态（jumping）的 stop 事件不可靠，
      // 统一忽略，由 onScrollIndex 驱动下一阶段，避免依赖定时器或吞事件。
      if (this.autoScrollState === AUTO_SCROLL_SMOOTHING) {
        this.finishAutoScroll();
      }
    });
  }

  /** 触底保留兜底，失败后只从底栏发起重试。 */
  private prefetchFlatPage(): void {
    if (!this.groupEnabled && this.flatHasMore && !this.flatLoadingMore && !this.flatPageFailed) {
      this.onLoadMoreFlat();
    }
  }

  @Builder
  private pagedFlatRow(row: NotifyListRow) {
    NotifyPageCard({
      messageId: notifyIdentity(row.message!),
      entrance: this.pageEntrance,
      content: (): void => { this.flatRowContent(row); }
    });
  }

  @Builder
  private expandedMessageContent(row: NotifyListRow) {
    NotifyContextMenu({
      message: row.message!,
      scope: this.contextMenuScope,
      disabled: this.isEditing || this.contextMenuDisabled,
      onAction: (action: NotifyContextAction, target: NotifyContextTarget) => this.onContextAction(action, target),
      content: (): void => { this.contextGroupRow(row); }
    });
  }

  @Builder
  private flatRowContent(row: NotifyListRow) {
    NotifyContextMenu({
      message: row.message!,
      scope: this.contextMenuScope,
      disabled: this.isEditing || this.contextMenuDisabled,
      onAction: (action: NotifyContextAction, target: NotifyContextTarget) => this.onContextAction(action, target),
      content: (): void => { this.contextMessageCard(row); }
    });
  }

  /** 长按容器复用原卡片，Builder 单独声明以保留 ArkUI 编译语义。 */
  @Builder
  private contextMessageCard(row: NotifyListRow) {
    NotifyMessageCard({
      message: row.message!,
      isEditing: this.isEditing,
      selected: this.isSelected(notifyIdentity(row.message!)),
      onSelect: (id: string) => this.onToggleSelect(id),
      // 过滤 select 属性回显触发的 onChange（如全选后属性同步），避免误操作
      onSelectionChange: (id: string, selected: boolean) => {
        if (selected === this.isSelected(id)) return;
        this.onSetSelected(id, selected);
      },
      onOpen: (message: NotifyMessage) => this.onOpenMessage(message),
      onOpenUrl: (url: string) => this.onOpenUrl(url),
      onCopyCode: (code: string) => this.onCopyCode(code),
      onCopyUrl: (url: string) => this.onCopyUrl(url)
    });
  }

  /** 长按容器复用原卡片，Builder 单独声明以保留 ArkUI 编译语义。 */
  @Builder
  private contextGroupCard(row: NotifyListRow) {
    NotifyGroupCard({
      section: row.section!,
      isEditing: this.isEditing,
      groupSelected: this.groupSelected(row.section!.messages),
      selectedCount: this.groupSelectedCount(row.section!),
      selectedCountKnown: this.selectedGroupCountsKnown,
      cardHeight: this.groupCardHeights.get(row.section!.groupKey) ?? 0,
      onToggleSelection: () => this.onToggleGroupSelection(row.section!.messages),
      // 过滤 select 属性回显触发的 onChange：目标状态与当前 group 选中态一致时不处理，
      // 避免取消组内单条后 groupSelected 变 false 又回调取消整组
      onSelectionChange: (selected: boolean) => {
        if (selected === this.groupSelected(row.section!.messages)) return;
        this.onSetGroupSelection(row.section!.messages, selected);
      },
      onOpen: () => this.onOpenGroup(row.section!),
      onHeightChange: (height: number) => this.onHeightChange(row.section!.groupKey, height),
      onOpenUrl: (url: string) => this.onOpenUrl(url),
      onCopyCode: (code: string) => this.onCopyCode(code)
    });
  }

  /** 折叠分组卡仍包长按菜单；沙化行只负责截图和擦除，不改变菜单层级。 */
  @Builder
  private groupCardContent(row: NotifyListRow) {
    NotifyContextMenu({
      message: row.section!.messages[0], grouped: true,
      groupKey: row.section!.groupKey, groupTotal: row.section!.total,
      scope: this.contextMenuScope,
      disabled: this.isEditing || this.contextMenuDisabled,
      onAction: (action: NotifyContextAction, target: NotifyContextTarget) => this.onContextAction(action, target),
      content: (): void => { this.contextGroupCard(row); }
    });
  }

  /** 长按容器复用原卡片，Builder 单独声明以保留 ArkUI 编译语义。 */
  @Builder
  private contextGroupRow(row: NotifyListRow) {
    NotifyGroupMessageRow({
      message: row.message!,
      isLast: row.indexInGroup === row.section!.messages.length - 1 && !this.groupHasMore(row.section!),
      isEditing: this.isEditing,
      selected: this.isSelected(notifyIdentity(row.message!)),
      contentTransitionId: row.indexInGroup === 0 ? `gmc:${row.section!.groupKey}` : '',
      onSelect: (id: string) => this.onToggleSelect(id),
      // 过滤 select 属性回显触发的 onChange，避免全选/组选后属性同步误操作
      onSelectionChange: (id: string, selected: boolean) => {
        if (selected === this.isSelected(id)) return;
        this.onSetSelected(id, selected);
      },
      onOpen: (item: NotifyMessage) => this.onOpenMessage(item),
      onOpenUrl: (url: string) => this.onOpenUrl(url),
      onCopyCode: (code: string) => this.onCopyCode(code),
      onCopyUrl: (url: string) => this.onCopyUrl(url)
    });
  }

  /**
   * 执行「跳到底部」：按剩余行数进入状态机的 jumping 或 smoothing 阶段。
   * - 剩余行数 ≤ SCROLL_TO_BOTTOM_SMOOTH_RANGE：直接进入平滑滚动贴底（smoothing）；
   * - 剩余行数更远：先无动画瞬跳到末段前几行（jumping），由 onScrollIndex 确认到位后再平滑收尾。
   * 无论距离多近，最终都发起 scrollToIndex(lastIndex, true, END) 由 List 精确对齐到真实末尾；
   * 不依赖“末项可见”这类部分可见的近似判断，避免占位项只露一角时未真正贴底。
   * List 内绝对索引：0=顶部占位；1..dataCount=数据行；dataCount+1=“没有更多了”；dataCount+2=底部占位。
   */
  private onScrollToBottomRequested(): void {
    if (this.scrollToBottomSignal <= 0) {
      return;
    }
    const dataCount: number = this.dataSource.totalCount();
    if (dataCount <= 0) {
      this.finishAutoScroll();
      return;
    }
    const lastIndex: number = dataCount + 2;
    this.autoScrollTargetIndex = lastIndex;
    const remaining: number = lastIndex - this.visibleEndIndex;
    if (remaining <= SCROLL_TO_BOTTOM_SMOOTH_RANGE) {
      this.startSmoothing(lastIndex);
      return;
    }
    // 长距离：先无动画瞬跳到末段起点，交给 onScrollIndex 驱动下一阶段。
    this.autoScrollState = AUTO_SCROLL_JUMPING;
    this.listScroller.scrollToIndex(lastIndex - SCROLL_TO_BOTTOM_SMOOTH_RANGE, false, ScrollAlign.END);
  }

  /**
   * 由 onScrollIndex 驱动：瞬跳（jumping）到位后启动最终平滑段（smoothing）。
   * 不再以 lastVisibleIndex >= lastIndex 早退——瞬跳后即使已接近底部，仍交 List 平滑对齐到真实末尾。
   */
  private advanceAutoScrollAfterJump(lastVisibleIndex: number): void {
    if (this.autoScrollState !== AUTO_SCROLL_JUMPING) {
      return;
    }
    if (lastVisibleIndex < this.autoScrollTargetIndex - SCROLL_TO_BOTTOM_SMOOTH_RANGE) {
      return;
    }
    this.startSmoothing(this.autoScrollTargetIndex);
  }

  /** 进入最终平滑滚动段，并启动兜底定时器，确保无位移（onScrollStop 不触发）时也能收尾。 */
  private startSmoothing(lastIndex: number): void {
    this.autoScrollState = AUTO_SCROLL_SMOOTHING;
    this.clearAutoScrollTimeout();
    this.autoScrollTimeoutId = setTimeout(() => {
      // 安全网而非主驱动：无位移滚动不触发 onScrollStop 时，超时强制收尾。
      if (this.autoScrollState === AUTO_SCROLL_SMOOTHING) {
        this.finishAutoScroll();
      }
    }, 1200);
    this.listScroller.scrollToIndex(lastIndex, true, ScrollAlign.END);
  }

  /** 结束自动滚动：复位状态机、清除兜底定时器并通知页面解除 isAutoScrolling 屏蔽。 */
  private finishAutoScroll(): void {
    this.autoScrollState = AUTO_SCROLL_IDLE;
    this.autoScrollTargetIndex = -1;
    this.clearAutoScrollTimeout();
    this.onAutoScrollEnd();
  }

  private clearAutoScrollTimeout(): void {
    if (this.autoScrollTimeoutId >= 0) {
      clearTimeout(this.autoScrollTimeoutId);
      this.autoScrollTimeoutId = -1;
    }
  }

  /**
   * 中断进行中的自动滚动：用户物理触摸列表、或数据源结构变化时调用，
   * 使瞬跳/平滑阶段失效，避免两段之间强制拉底或目标索引失效。
   * 幂等：idle 状态下不做任何事，不额外回调页面。
   */
  private interruptAutoScroll(): void {
    if (this.autoScrollState !== AUTO_SCROLL_IDLE) {
      this.finishAutoScroll();
    }
  }

  private isSelected(id: string): boolean {
    return this.selectedIds.indexOf(id) >= 0;
  }

  private isExpanded(groupKey: string): boolean {
    return this.expandedGroups.indexOf(groupKey) >= 0;
  }

  private groupSelected(messages: NotifyMessage[]): boolean {
    return messages.length > 0 && messages.every((message: NotifyMessage) => this.isSelected(notifyIdentity(message)));
  }

  /** 完整查询缺少该组时为真实零值；未知状态由独立标记展示，不退回局部计数。 */
  private groupSelectedCount(section: NotifySection): number {
    return this.selectedIds.length === 0 ? 0 : (this.selectedGroupCounts.get(section.groupKey) ?? 0);
  }

  /** 组内是否还有更多未加载的消息（内存数量 < 真实总数）。 */
  private groupHasMore(section: NotifySection): boolean {
    return section.grouped && section.total > section.messages.length;
  }

  /** 组内是否正在加载更多。 */
  private groupLoading(section: NotifySection): boolean {
    return this.groupLoadingMore.has(section.groupKey);
  }

  /** 由输入状态生成主 List 的平铺行；展开/收起或刷新时完整重载。 */
  private reloadDataSource(): void {
    // 数据结构变化（删除、展开/收起、刷新）会使「跳到底部」的目标索引失效，先中断在途自动滚动。
    this.interruptAutoScroll();
    if (!this.groupEnabled && this.dataSource.tryAppendFlatPage(this.messages, this.pageEntrance)) {
      this.pruneSwipeControllers();
      return;
    }
    this.dataSource.sync(buildNotifyListRows(
      buildNotifySections(this.messages, this.groupTotals, this.groupEnabled), this.expandedGroups));
    this.pruneSwipeControllers();
  }

  /** 消息行的稳定滑动键，与沙化行使用同一复合身份。 */
  private rowSwipeKey(message: NotifyMessage): string {
    return `list:${notifyIdentity(message)}`;
  }

  /** 获取或创建指定消息行的开盖控制器。 */
  private swipeController(rowKey: string): NotifySwipeDeleteController {
    let controller: NotifySwipeDeleteController | undefined = this.swipeControllers.get(rowKey);
    if (!controller) {
      controller = new NotifySwipeDeleteController();
      this.swipeControllers.set(rowKey, controller);
    }
    return controller;
  }

  /** 保持松手位置播放沙化；只有未删成的行才需要收起原生操作区。 */
  private async handleSwipeAction(message: NotifyMessage): Promise<void> {
    const rowKey: string = this.rowSwipeKey(message);
    const controller: NotifySwipeDeleteController = this.swipeController(rowKey);
    if (!controller.beginDelete()) {
      return;
    }
    let deleted: boolean = false;
    try {
      // 即使当前禁止删除，也等原生长滑回调返回后再复位。
      deleted = await (this.swipeDisabled ? Promise.resolve(false) : this.onSwipeDelete(message));
    } catch (_err) {
      // 页面已处理删除错误，列表只负责还原手势状态。
    } finally {
      if (!deleted && this.swipeControllers.get(rowKey) === controller) {
        this.restoreSwipeAction(controller);
      }
    }
  }

  /** 只复位失败的列表项，避免其他行正在播放的删除动画回弹。 */
  private restoreSwipeAction(controller: NotifySwipeDeleteController): void {
    try {
      const rowNode = this.getUIContext().getFrameNodeById(controller.nodeId);
      if (rowNode) {
        ListItemSwipeActionManager.collapse(rowNode);
      }
    } catch (_err) {
      // 行可能已离屏或被原生列表回收，仍须清理按钮状态。
    } finally {
      controller.cancelDelete();
    }
  }

  /** 列表数据变化后丢弃已不可见行对应的控制器，避免长期运行累积。 */
  private pruneSwipeControllers(): void {
    const valid: Set<string> = new Set<string>();
    for (let i: number = 0; i < this.dataSource.totalCount(); i++) {
      const row: NotifyListRow = this.dataSource.getData(i);
      if (row.message !== null) {
        valid.add(this.rowSwipeKey(row.message));
      }
    }
    const stale: string[] = [];
    this.swipeControllers.forEach((_controller: NotifySwipeDeleteController, key: string) => {
      if (!valid.has(key)) {
        stale.push(key);
      }
    });
    for (let i: number = 0; i < stale.length; i++) {
      this.swipeControllers.delete(stale[i]);
    }
  }

  @Builder
  private deleteOne(message: NotifyMessage, rowKey: string) {
    NotifySwipeDelete({
      controller: this.swipeController(rowKey),
      onTap: () => {
        if (!this.swipeDisabled) {
          this.onDeleteOne(message);
        }
      }
    });
  }

  @Builder
  private groupLoadMoreFooter(section: NotifySection) {
    // 组内保留原有 44vp 高度，其余视觉规则统一复用分页状态组件。
    ListStatusFooter({ loading: this.groupLoading(section), hasMore: true, rowHeight: 44 });
  }

  @Builder
  private expandedHeader(section: NotifySection) {
    NotifyGroupExpandedHeader({
      section: section,
      isEditing: this.isEditing,
      groupSelected: this.groupSelected(section.messages),
      selectedCount: this.groupSelectedCount(section),
      selectedCountKnown: this.selectedGroupCountsKnown,
      onToggle: () => this.isEditing ? this.onToggleGroupSelection(section.messages) :
        this.onToggleGroupExpanded(section.groupKey),
      // 过滤 select 属性回显触发的 onChange，避免取消组内单条后误取消整组
      onSelectionChange: (selected: boolean) => {
        if (selected === this.groupSelected(section.messages)) return;
        this.onSetGroupSelection(section.messages, selected);
      }
    });
  }
}
