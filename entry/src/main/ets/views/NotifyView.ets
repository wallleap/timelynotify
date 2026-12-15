import { hilog } from '@kit.PerformanceAnalysisKit';
import { curves, display, LengthMetrics, mediaquery, UIContext } from '@kit.ArkUI';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { common, Want } from '@kit.AbilityKit';
import { ServerEntry } from '../model/ServerEntry';
import { ServerManager } from '../services/ServerManager';
import { NotifyMessage } from '../model/NotifyMessage';
import { NotifyMessageService } from '../services/NotifyMessageService';
import { DeviceIdPair, MessageCacheStore } from '../services/MessageCacheStore';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { extractHost } from '../utils/ServerUrlUtil';
import { ServerSwitchDialog } from '../components/notify/ServerSwitchDialog';
import { ServerActionMenuDialog, ServerKeyDialog, ServerRenameDialog } from '../components/ServerActionDialogs';
import { ClientTokenDialog } from '../components/ClientTokenDialog';
import { DecryptionSettingsDialog } from '../components/DecryptionSettingsDialog';
import { DangerConfirmDialog } from '../components/DangerConfirmDialog';
import { EncryptionConfig } from '../model/EncryptionConfig';
import { EncryptionConfigService } from '../services/EncryptionConfigService';
import { MessageCryptoService } from '../services/MessageCryptoService';
import { DeviceRegisterService } from '../services/DeviceRegisterService';
import {
  getBottomContentClearance,
  getDialogBackgroundOptions,
  getDialogMaterial,
  getSheetTitleBar,
  hasSheetMaterial,
  IMMERSIVE_GROUP_TOGGLE_MODIFIER,
  IMMERSIVE_SEARCH_TITLE_MODIFIER,
  KEY_IMMERSIVE_LIGHT_ENABLED,
  KEY_MATERIAL_LOADED,
  resolveBlurStyle,
  shouldUseLoadedMaterialStyle,
  shouldUseSystemMaterialPath,
  withSheetAppearance
} from '../utils/ImmersiveUtil';
import {
  hdsMaterial,
  HdsNavigation,
  HdsNavigationMenuItemOptions,
  HdsNavigationTitleMode,
  IconStyleMode,
  ScrollEffectType,
  TextStyleMode
} from '@kit.UIDesignKit';
import {
  DOMAIN,
  KEY_HOME_TAB_INDEX,
  KEY_INDEX_PAGE_VISIBLE,
  KEY_NOTIFY_EDITING,
  KEY_NOTIFY_OPEN_REQUEST,
  KEY_NOTIFY_REFRESH_SIGNAL,
  KEY_NOTIFY_SEARCH_BACK_ACTIVE,
  KEY_NOTIFY_SEARCH_BACK_SIGNAL,
  KEY_NOTIFY_SYNC_FEEDBACK,
  KEY_NOTIFY_SYNC_PROGRESS,
  KEY_NOTIFY_SYNC_REVISION
} from '../common/Constant';
import { AppContextStore } from '../common/AppContextStore';
import { NotifySyncService } from '../services/NotifySyncService';
import { NotifyClickSettingsService } from '../services/NotifyClickSettingsService';
import showToast from '../components/showToast';
import { KEY_ANTI_PEEP_BLUR } from '../services/AntiPeepService';
import { NotifyContextAction, NotifyContextMenu, NotifyContextTarget } from '../components/notify/NotifyContextMenu';
import { buildNotifyCopyText, buildNotifySections, NotifySection } from '../components/notify/NotifyViewTypes';
import {
  areGroupMessagesSelected,
  hasSelectedMessage,
  retainExpandableGroups,
  setSelectedMessage,
  toggleSelectedMessage
} from '../components/notify/NotifySelectionUtils';
import { NotifyDetailSelectionController, NotifyMessageDetail } from '../components/notify/NotifyMessageDetail';
import { NotifyTitleBar } from '../components/notify/NotifyTitleBar';
import { NotifyEditActionBar } from '../components/notify/NotifyEditActionBar';
import { NotifyContentState } from '../components/notify/NotifyContentState';
import { NotifyRefreshHeader } from '../components/notify/NotifyRefreshHeader';
import { NotifyGroupStateUtils } from '../components/notify/NotifyGroupStateUtils';
import { NotifyMessageList } from '../components/notify/NotifyMessageList';
import { NotifyUndoSnackBar } from '../components/notify/NotifyUndoSnackBar';
import {
  SWIPE_UNDO_DURATION_MS,
  swipeUndoBatchActive
} from '../components/notify/NotifySwipeDeleteState';
import { NotifyListDataSource, NotifyListRow } from '../components/notify/NotifyListDataSource';
import { isWithinNotifyPrefetchRange, NotifyPageCard, NotifyPageEntrance } from '../components/notify/NotifyPagination';
import { NotifySandController, NotifySandRow, NotifySandSnapshot, NotifySandTarget } from
  '../components/notify/NotifySandRow';
import { NotifyMessageCard } from '../components/notify/NotifyMessageCard';
import { ListStatusFooter } from '../components/ListStatusFooter';
import { NotifyExportService } from '../services/NotifyExportService';
import { HoldingHandService } from '../services/HoldingHandService';
import {
  belongsToPushInstance,
  compareNotifyOrder,
  notifyIdentity,
  resolveCurrentRemoteServer
} from '../utils/NotifyIdentity';

const TAG: string = 'NotifyView';

// 底部 Tabs 与侧边导航互切会销毁并重建 NotifyView；模块级快照不依赖 AppStorage 对象传输。
let detailSnapshotForNavigationRebuild: NotifyMessage | null = null;

// 一多：窗口宽度 ≥750vp（双栏/三栏形态）时，通知详情以右侧面板内嵌呈现；
// 窄屏（<750vp）保持半模态 Sheet 形态。
// 折叠屏展开态宽度可能 <750vp，命中 FOLD_STATUS_EXPANDED 时同样进入内嵌双栏，
// 且两栏等宽（详情面板占 50%），避免固定宽面板把列表挤得过窄。
const DETAIL_INLINE_MEDIA_QUERY: string = '(min-width: 750vp)';
// 普通设备内嵌详情面板取实际内容区 45%，最多 480vp；折叠屏展开态除外（等宽 50%）
const DETAIL_INLINE_PANEL_MAX_WIDTH: number = 480;

// 失败服务器及其错误信息（用于点击 banner 精准弹修复弹窗）
interface ServerErrorInfo {
  server: ServerEntry;
  error: string;
}

interface ManualDeleteResult {
  deletedIds: string[];
  remoteFailed: number;
  localFailed: boolean;
}

/** 撤销写回结果：失败项只包含仍可按设备重试的消息。 */
interface SwipeUndoRestoreResult {
  failed: NotifyMessage[];
  restored: number;
  skipped: number;
}

/** 用户确认的删除目标及界面归属；仅存内存，不持久化或记录服务器凭据。 */
interface ManualDeleteRequest {
  ids: string[] | null;
  groupKey: string | null;
  scopeKeys: string[];
  readKeys: string[];
  viewAll: boolean;
  serverId: string;
  expectedCount: number;
  scopeReady: boolean;
  servers: ServerEntry[];
  contextGeneration: number;
  selectionSequence: number;
  selectedIds: string[];
  editing: boolean;
  detailGeneration: number;
  detailVisible: boolean;
}

/** 批量删除沙化的视觉候选；折叠分组的 identity 为合成卡片键，memberIds 记录代表内容。 */
interface ManualDeleteSandCandidate {
  identity: string;
  memberIds: string[];
}

/** 批量删除确认后登记的一个可见沙化目标；memberIds 只用于判断实际删除结果。 */
interface ManualDeleteSandEntry {
  rowKey: string;
  identity: string;
  memberIds: string[];
  target: NotifySandTarget;
  stopWaitingCue: () => void;
  snapshotPromise: Promise<NotifySandSnapshot | null>;
  snapshot: NotifySandSnapshot | null;
}

/** 入场期间先暂存空词首屏，待共享内容过渡结束后按原请求身份交接。 */
interface SearchEntryPage {
  seq: number;
  historyKeys: string;
  messages: NotifyMessage[] | null;
}

// 收缩错误胶囊与标题栏之间保留的呼吸间距。
const COMPACT_BANNER_TOP_GAP: number = 8;
// 平铺态先读取最近 500 条，触底后每次再从本地缓存读取 500 条。
const FLAT_PAGE_SIZE: number = 500;
// 搜索栏与标题栏之间的留白；沉浸布局激活时切到 HDS 标题栏，降级布局仍平移原输入框。
const SEARCH_BAR_HEIGHT: number = 44;
const SEARCH_BAR_GAP: number = 8;
// 降级布局已有独立的定位逻辑，收缩态只需补偿标题栏下方的呼吸间距。
const SEARCH_ACTIVE_BANNER_FALLBACK_LIFT: number = 8;
// 降级布局中搜索栏与服务异常 Banner 之间单独留白。
const SEARCH_BANNER_GAP: number = 8;
// 列表自身已有 16vp 顶部间距，此处不再重复留白。
const SEARCH_BAR_BOTTOM_GAP: number = 0;
const SEARCH_TRANSITION_DURATION: number = 240;
const SEARCH_PREVIEW_HANDOFF_DURATION: number = 48;
// 右侧小图标横向展开的距离更长，使用稍长时长避免宽度与文字同时突变。
const SEARCH_COMPACT_TRANSITION_DURATION: number = 320;
// 标题下方搜索入口与 MINI 标题栏搜索框的相对位置及宽度差。
const SEARCH_ENTRY_TOP_OFFSET: number = 68;
const SEARCH_TITLE_TOP_OFFSET: number = 16;
const SEARCH_TITLE_RIGHT_EXTRA: number = 52;
// 外层 Stack 与 HDS 标题栏的坐标原点相差约 8vp，补偿后图标与输入框共用同一中心线。
const SEARCH_COMPACT_HDS_TOP_CORRECTION: number = 8;
// 离开顶部与回顶使用不同阈值，避免手指回弹时搜索入口反复展开、收缩。
const SEARCH_COLLAPSE_OFFSET: number = 16;
const SEARCH_EXPAND_OFFSET: number = 2;
// 回顶最后一段随列表位置渐进展开；完整搜索栏仍只在真正到顶时接管。
const SEARCH_EXPAND_RANGE: number = 240;
const SEARCH_SCROLL_SAMPLE_MS: number = 16;
const SEARCH_PAGE_SIZE: number = 50;
const SEARCH_DEBOUNCE_MS: number = 250;
// 批量删除沙化同时播放的上限；超出上限的卡片不再截图，随收尾刷新直接补位。
const MANUAL_DELETE_SAND_MAX_PARALLEL: number = 8;
// 多张卡片依次起播的间隔，让整批像一阵风接续扫过而不堆在同一帧初始化 Canvas。
const MANUAL_DELETE_SAND_STAGGER_MS: number = 60;
// 搜索列表长距离跳底也只平滑滚动最后五项，避免遍历全部结果的长动画。
const SEARCH_BOTTOM_SMOOTH_RANGE: number = 5;


// 通知页 - 展示接收到的 HTTP 推送消息列表
@Component
export struct NotifyView {
  // 主页按底部或侧边导航形态传入状态视图的底部遮挡。
  @Prop statusBottomInset: number = 0;
  // 手机矮横屏由主页按整块屏幕算出详情半宽；0 表示沿用普通分栏比例。
  @Prop compactLandscapeDetailWidthVp: number = 0;
  @State title: string = '';
  // 智感握姿只控制操作区布局，首次或能力不可用时默认在右侧。
  @State holdingLeft: boolean = false;
  // 换侧时先淡出自绘操作区，再在新侧淡入；原生菜单另用连续位置进度。
  @State handOpacity: number = 1;
  // 标题等原生菜单到位后再淡入，避免移动过程中遮挡新标题。
  @State handTitleOpacity: number = 1;
  @State handMenuProgress: number = 0;
  @State handSwitching: boolean = false;
  @State @Watch('restoreVisibleExpandedGroups') messages: NotifyMessage[] = [];
  @State loading: boolean = false;
  // 全屏加载仅用于本地读盘；远端同步单独展示，飞行中门禁不依赖 UI 的 loading。
  @State syncing: boolean = false;
  @StorageProp(KEY_NOTIFY_SYNC_PROGRESS) syncProgressText: string = '';
  @StorageProp(KEY_NOTIFY_SYNC_FEEDBACK) syncFeedbackText: string = '';
  @StorageProp(KEY_NOTIFY_SYNC_REVISION) @Watch('onSyncRevisionChanged') syncRevision: number = 0;
  @State errorMsg: string = '';
  // 单服务或全部模式下 per-server 同步错误的非阻塞提示（列出失败的 server 及原因）
  @State @Watch('onServerErrorBannerChanged') serverErrorBanner: string = '';
  // 列表离开顶部后将完整错误提示收缩为可点击的小胶囊。
  @State serverErrorBannerCollapsed: boolean = false;
  // 固定 Banner 的实测高度，用于给下方列表预留等高安全区域。
  @State serverErrorBannerHeight: number = 0;
  @State refreshing: boolean = false;
  @State hasClientToken: boolean = false;
  // 点击查看的消息详情（窄屏为底部半模态面板，≥750vp 双栏/三栏形态为右侧内嵌面板）
  @State @Watch('publishDetailSnapshot') showDetail: boolean = false;
  @State @Watch('publishDetailSnapshot') selectedMessage: NotifyMessage | null = null;
  // 一多：窗口 ≥750vp 时详情内嵌右侧面板，不再弹出半模态 Sheet
  @State detailInlineMode: boolean = false;
  // 窗口宽度媒体查询命中（≥750vp）
  @State detailInlineWidthMatched: boolean = false;
  // 折叠屏展开态（FOLD_STATUS_EXPANDED）：即使宽度 <750vp 也进入内嵌双栏
  @State foldExpanded: boolean = false;
  private detailInlineListener: mediaquery.MediaQueryListener | undefined = undefined;
  // 折叠状态回调需持有引用，销毁时才能精确注销
  private foldStatusCallback: (event: display.FoldStatus) => void = (event: display.FoldStatus): void => {
    this.foldExpanded = event === display.FoldStatus.FOLD_STATUS_EXPANDED;
    this.updateDetailInlineMode();
  };
  @StorageLink(KEY_NOTIFY_EDITING) @Watch('onIsEditingChanged') isEditing: boolean = false;
  @State @Watch('onSelectedIdsChanged') selectedIds: string[] = [];
  // 每个 group_key 当前选中的缓存消息数，供 group 头部"已选 X / Y"显示真实选中数量
  @State selectedGroupCounts: Map<string, number> = new Map<string, number>();
  // 成功计数只对同一来源、选择和同步版本有效，未知状态不冒充零值。
  @State selectedGroupCountsKnown: boolean = false;
  private selectedGroupCountIds: string = '';
  private selectedGroupCountKeys: string = '';
  // 同步可能删除或改变已选通知；版本变化后旧计数不能继续作为当前结果。
  private selectedGroupCountRevision: number = -1;
  // 选择变化、退出多选及离页后，旧计数查询不能覆盖当前会话。
  private selectedGroupCountGeneration: number = 0;
  // 相同选择的连续列表刷新也只接收最新一次有效身份核验。
  private selectedIdentityRefreshGeneration: number = 0;
  // 会话边界及单条手动选择使在途批量选择失效；不同组可独立合并。
  private selectionActionGeneration: number = 0;
  // 较新的全选覆盖旧组操作，同组请求则仅交付最后一次明确意图。
  private selectionAllGeneration: number = 0;
  // 查询及直接选择意图共用序号；删除收尾不能清除等待期间产生的新选择。
  private selectionRequestSequence: number = 0;
  private selectionGroupRequests: Map<string, number> = new Map<string, number>();
  // 导出选中消息：防重复触发
  @State exportingSelected: boolean = false;
  @State expandedGroups: string[] = [];
  @State groupCardHeights: Map<string, number> = new Map<string, number>();
  // 每个 group_key 的真实总数（含未加载到内存的部分），用于徽标显示和"加载更多"按钮
  @State groupTotals: Map<string, number> = new Map<string, number>();
  // 当前可见 device_keys 的本地缓存消息总数，用于"全选"计数与判断
  @State totalCachedCount: number = 0;
  // 组内加载更多进行中的 group_key 集合，用于按钮显示 loading 态
  @State groupLoadingMore: Set<string> = new Set<string>();
  // 平铺态分页状态由页面持有，列表组件负责检测预加载距离和展示底栏。
  @State flatLoadingMore: boolean = false;
  @State flatPageFailed: boolean = false;
  // 是否启用分组显示（右下角浮动按钮切换，持久化到 Preferences）
  @State groupEnabled: boolean = true;
  @State searchActive: boolean = false;
  // 菜单绑定也依赖转场门禁，须可观察以便动画结束时重新启用长按。
  @State searchTransitioning: boolean = false;
  @State searchPreviewExiting: boolean = false;
  @State searchQuery: string = '';
  @State @Watch('syncSearchDataSource') searchResults: NotifyMessage[] = [];
  @State searchLoading: boolean = false;
  @State searchHasMore: boolean = false;
  @State searchError: boolean = false;
  // 普通浏览态离开列表顶部后，将搜索入口缩成标题栏右侧图标。
  @State searchCollapsed: boolean = false;
  // 标题下搜索栏与标题栏圆形搜索按钮之间的跨层过渡进度。
  @State searchCollapseTransitionVisible: boolean = false;
  @State searchCollapseProgress: number = 0;
  @State searchViewportWidth: number = 400;
  // 过渡期使用独立于 HDS 标题栏裁剪区域的临时搜索胶囊。
  @State searchTransitionVisible: boolean = false;
  @State searchTransitionProgress: number = 0;
  // 右侧搜索按钮展开到标题栏输入框时，使用外层临时胶囊保持位移和宽度连续。
  @State searchCompactTransitionVisible: boolean = false;
  @State searchCompactTransitionProgress: number = 0;
  // 点击半途胶囊时记录实际几何位置，避免下一段动画跳回右侧图标起点。
  @State searchCompactStartX: number = 0;
  @State searchCompactStartY: number = 0;
  @State searchCompactStartWidth: number = SEARCH_BAR_HEIGHT;
  @State searchCompactStartHeight: number = SEARCH_BAR_HEIGHT;
  @State searchCompactStartPadding: number = 10;
  @State searchCompactStartTextOpacity: number = 0;
  @State searchCompactStartIconSize: number = 24;
  // 视图模式：true=显示所有服务器的通知，false=只显示当前服务器
  @State viewAll: boolean = true;
  // 左滑直删的撤销批次：5 秒窗口内连续删除合并为一条撤销条。
  @State private undoSnackBarVisible: boolean = false;
  // 撤销条独立维护挂载与展开态，让入场和退场都走弹簧动画而不是直接增删节点。
  @State private undoSnackBarMounted: boolean = false;
  @State private undoSnackBarShown: boolean = false;
  @State private undoSnackBarCount: number = 0;
  private swipeUndoMessages: NotifyMessage[] = [];
  private swipeUndoDeadline: number = 0;
  private swipeUndoTimer: number = -1;
  private undoSnackBarEnterTimer: number = -1;
  private undoSnackBarExitTimer: number = -1;
  private swipeUndoRestoring: boolean = false;
  private swipeUndoRestoreToken: number = 0;
  private swipeDeleteInFlight: Set<string> = new Set<string>();
  // 左滑互斥：当前展开左滑的消息 ID（-1 表示无）
  @StorageProp('statusBarHeight') statusBarHeight: number = 36;
  @StorageProp('navBarHeight') navBarHeight: number = 0;
  @StorageProp(KEY_IMMERSIVE_LIGHT_ENABLED) immersiveLightEnabled: boolean = true;
  @StorageProp(KEY_MATERIAL_LOADED) immersiveMaterialLoaded: boolean = false;
  // 切回「通知」Tab（值为 0）时自动刷新列表
  @StorageProp(KEY_HOME_TAB_INDEX) @Watch('onHomeTabIndexChanged') homeTabIndex: number = 0;
  @StorageProp(KEY_NOTIFY_REFRESH_SIGNAL) @Watch('onRefreshSignalChanged') refreshSignal: number = 0;
  @StorageProp(KEY_NOTIFY_OPEN_REQUEST) @Watch('onOpenRequestChanged') openRequest: string = '';
  @StorageProp(KEY_ANTI_PEEP_BLUR) private antiPeepBlur: boolean = false;
  // 主页只发送退出请求，不直接修改 searchActive，以保留取消动画和列表位置恢复。
  @StorageProp(KEY_NOTIFY_SEARCH_BACK_SIGNAL) @Watch('handleSearchBack') searchBackSignal: number = 0;
  @StorageProp(KEY_INDEX_PAGE_VISIBLE) @Watch('onPageVisibleChanged') indexPageVisible: boolean = true;
  @State refreshState: RefreshStatus = RefreshStatus.Inactive;
  // 自绘标题栏底边与列表起点均使用窗口坐标；两者之差即实际遮挡距离。
  @State fallbackTitleBarBottom: number = -1;
  @State fallbackSearchBarBottom: number = -1;
  @State listTop: number = -1;
  // 状态页没有 List 节点，从 Refresh 容器读取自己的起点。
  @State private statusViewportTop: number = 0;
  // 「跳到底部」浮动按钮显隐：上滑离开首屏时显示，下滑、在首屏或到达底部时隐藏。
  @State showScrollToBottom: boolean = false;
  // 搜索层独立维护显隐，隐藏的普通列表回调不能改变当前搜索按钮。
  @State showSearchScrollToBottom: boolean = false;
  // 「跳到底部」触发信号：每次自增传给列表，列表 Watch 后执行两段式定位滚动。
  @State scrollToBottomSignal: number = 0;
  // 「切换通知服务」弹窗：点击时（材质必已就绪）才构造，以便 systemMaterial 读取到最新就绪态
  private dialogController: CustomDialogController | null = null;
  private holdingHandViewMounted: boolean = false;
  private handInitialized: boolean = false;
  // 代次使离页后的动画结束回调失效；单帧定时器只用于换侧后的布局提交。
  private handAnimationGeneration: number = 0;
  private handFrameTimer: number = -1;
  // 搜索转场期间暂存新握姿，转场结束后再交换布局，避免改变动画端点。
  private requestedHoldingLeft: boolean = false;
  private onChange: ((list: ServerEntry[], curId: string) => void) | null = null;
  private loadSeq: number = 0;
  // 最近一次完整读出的本地来源；配置删除或失效不移除数据库中的历史归属。
  private storedHistoryKeys: string[] = [];
  // 首次完整范围交付前，搜索等待同一读取链，不把配置来源当作完整历史。
  private historyScopeReady: boolean = false;
  // 来源读取失败保留已交付范围并提示，不用不完整配置列表伪装成全部通知。
  private historyScopeReadFailed: boolean = false;
  // 消息或计数读取失败与真正空库分开，远端同步成功不能清除本地读取错误。
  private listReadFailed: boolean = false;
  // 刷新时保持已浏览的平铺历史深度，避免同步新消息后把旧页截掉。
  private flatLoadedLimit: number = FLAT_PAGE_SIZE;
  private flatPageEntrance: NotifyPageEntrance = new NotifyPageEntrance();
  private sandController: NotifySandController = new NotifySandController();
  private loadQueued: boolean = false;
  private loadInFlight: boolean = false;
  private forceRefreshQueued: boolean = false;
  // Toggle 状态回调结束后再切换列表，避免同步清空消息时卸载正在响应事件的组件。
  private groupSwitchTimer: number = -1;
  // 「跳到底部」是单次动作：等待 Toggle 回调结束后执行，并忽略期间的连点。
  private scrollToBottomTimer: number = -1;
  // 防止前后台刷新和点击信号同时到达时重复同步、重复打开详情。
  private openingPushNotice: boolean = false;
  private scroller: ListScroller = new ListScroller();
  // 搜索内容独立滚动；空状态也保持 List 挂载，供 HDS 标题栏正确采样。
  private searchScroller: Scroller = new Scroller();
  private searchDataSource: NotifyListDataSource = new NotifyListDataSource();
  private searchPageEntrance: NotifyPageEntrance = new NotifyPageEntrance();
  private searchPreviewMounted: boolean = false;
  // 搜索列表的末项可视索引及两段式跳底状态；目标为 -1 时没有在途自动滚动。
  private searchVisibleEndIndex: number = 0;
  private searchAutoScrollTarget: number = -1;
  private searchAutoScrollSmoothing: boolean = false;
  private searchAutoScrollTimeout: number = -1;
  // 自动贴底后的回弹不重新显示按钮，须由真实触摸将搜索列表滚离底部。
  private suppressSearchBottomUntilUserScroll: boolean = false;
  private searchBottomUserTouchStarted: boolean = false;
  private searchSeq: number = 0;
  private searchTimer: number = -1;
  // 临时预览不能提供分页游标；完整首屏与入场动画都就绪后才解除加载状态。
  private searchEntryPreview: boolean = false;
  private pendingSearchEntryPage: SearchEntryPage | null = null;
  // 原列表在关键词搜索期间隐藏；记录首次隐藏前的偏移以便清空或取消时恢复。
  private searchBaseOffset: number = 0;
  private searchBaseOffsetSaved: boolean = false;
  // 返回发生在搜索/握姿动画中时合并等待，避免定时器叠加或交叉播放动画。
  private searchBackTimer: number = -1;
  // 菜单多选等搜索退场完成再提交，代次使离页和切服务后的异步结果失效。
  private contextActionGeneration: number = 0;
  private contextSelectionTimer: number = -1;
  // 滚动方向可能在动画中改变；结束时按列表实际位置校正一次。
  private searchCollapseTransitioning: boolean = false;
  // 收缩动画中点击胶囊时，等该动画收尾后继续进入搜索，避免点击无响应。
  private pendingSearchAfterCollapse: boolean = false;
  private searchCompactStartedFromScroll: boolean = false;
  // 系统状态栏回顶不一定逐帧发送 onDidScroll，滚动期间以 Scroller 实际偏移驱动过渡。
  private searchScrollSampleTimer: number = -1;
  private searchScrollLastOffset: number = -1;
  private searchScrollIdleSamples: number = 0;
  // 只用实际偏移变化判断方向；停在过渡区时保留当前位置，不回弹到图标。
  private searchMovingTowardTop: boolean = false;
  // 详情 Sheet 内部 List 的滚动控制器，与 Sheet 内 HdsNavigation.bindToScrollable 共享以驱动标题栏动态模糊。
  private detailScroller: Scroller = new Scroller();
  // Sheet 返回优先交给当前详情清除文字选择，下一次返回才关闭详情。
  private detailSelectionController: NotifyDetailSelectionController = new NotifyDetailSelectionController();
  // 每次打开详情都更新，含重新打开同一通知，防止旧删除关闭新的详情实例。
  private detailPresentationGeneration: number = 0;
  // 「跳到底部」程序滚动进行中：屏蔽 handleListScroll 的方向判断，避免动画期间 onDidScroll 让按钮重现。
  private isAutoScrolling: boolean = false;
  // 自动贴底后继续隐藏按钮，直到真实手势把列表带离底部。
  private suppressBottomButtonUntilUserScroll: boolean = false;
  private bottomButtonUserTouchStarted: boolean = false;
  // 当前列表对应的 device_key 快照；key 切换时需清空内存中的旧设备消息，即使处于“全部”模式。
  private visibleDeviceKeys: string = '';
  // 持久化的全局展开记录；仅在切换展开/收起时变更，避免切换服务器时误删不可见分组。
  private savedExpandedGroups: string[] = [];
  // Preferences 异步读取完成前不恢复，避免把默认空数组误写回磁盘。
  private expandedGroupsLoaded: boolean = false;
  // 页级刷新合并：多个服务器同时提交时避免并行查询造成旧快照覆盖新快照。
  private pageRefreshInFlight: boolean = false;
  private pageRefreshPending: boolean = false;
  // 只有列表已吸收当前同步版本时，删除刷新才可复用内存中的通知。
  private displayedSyncRevision: number = -1;
  // 应用级同步服务保存错误，页面只负责按当前视图展示。
  private syncErrors: Map<string, string> = new Map<string, string>();
  // 失败服务器修复弹窗 controller（必须由成员持有，局部变量会被回收导致 close 失效）
  private fixClientTokenController: CustomDialogController | null = null;
  private fixKeyController: CustomDialogController | null = null;
  private fixActionMenuController: CustomDialogController | null = null;
  private fixEncryptionController: CustomDialogController | null = null;
  private fixRenameController: CustomDialogController | null = null;

  // 跨导航形态恢复详情时延迟到首帧后再置 true，确保 bindSheet 能感知 false→true 变化。
  private restoreDetailTimer: number = -1;

  /** 详情开合实时同步到模块级快照，避免新旧实例销毁/创建顺序影响旋转交接。 */
  private publishDetailSnapshot(): void {
    detailSnapshotForNavigationRebuild = this.showDetail ? this.selectedMessage : null;
  }

  /** 底部 Tabs 与侧边导航互切会销毁 NotifyView；销毁前再补一次当前详情快照。 */
  private preserveDetailForNavigationRebuild(): void {
    if (this.restoreDetailTimer >= 0 && this.selectedMessage !== null) {
      detailSnapshotForNavigationRebuild = this.selectedMessage;
      return;
    }
    this.publishDetailSnapshot();
  }

  /** 只消费一次详情快照；用户已关闭或详情删除后的销毁不会恢复旧内容。 */
  private restoreDetailAfterNavigationRebuild(): void {
    const pendingDetail: NotifyMessage | null = detailSnapshotForNavigationRebuild;
    if (pendingDetail === null) {
      return;
    }
    this.detailPresentationGeneration++;
    this.selectedMessage = pendingDetail;
    this.restoreDetailTimer = setTimeout(() => {
      this.restoreDetailTimer = -1;
      if (this.selectedMessage === null || notifyIdentity(this.selectedMessage) !== notifyIdentity(pendingDetail)) {
        return;
      }
      this.showDetail = true;
      setTimeout(() => {
        this.detailScroller.scrollEdge(Edge.Top);
      }, 50);
    }, 0);
  }

  aboutToAppear() {
    // 手机矮横屏纵向空间紧张，搜索入口默认收成标题栏图标；转回竖屏重建后恢复完整入口。
    if (this.useCompactSearchEntry()) {
      this.searchCollapsed = true;
      this.searchCollapseProgress = 1;
    }
    this.restoreDetailAfterNavigationRebuild();
    // 一多：≥750vp（双栏/三栏形态）时详情切换为右侧内嵌面板，窄屏保持半模态 Sheet
    this.detailInlineListener = this.getUIContext().getMediaQuery().matchMediaSync(DETAIL_INLINE_MEDIA_QUERY);
    this.detailInlineWidthMatched = this.detailInlineListener.matches;
    this.detailInlineListener.on('change', (result: mediaquery.MediaQueryResult) => {
      this.detailInlineWidthMatched = result.matches;
      this.updateDetailInlineMode();
    });
    // 折叠屏展开态（部分机型展开宽度 <750vp）同样进入内嵌双栏
    this.foldExpanded = display.getFoldStatus() === display.FoldStatus.FOLD_STATUS_EXPANDED;
    display.on('foldStatusChange', this.foldStatusCallback);
    this.updateDetailInlineMode();
    this.holdingHandViewMounted = true;
    this.publishSearchBackState();
    this.updateHoldingHandSubscription();
    this.initAfterServerManagerReady();
    // 读取分组显示开关（默认开启分组）
    PreferencesUtil.getString(null, PreferencesUtil.KEY_GROUP_ENABLED, 'true')
      .then((value: string) => {
        const enabled: boolean = value === 'true';
        if (enabled !== this.groupEnabled) {
          this.groupEnabled = enabled;
          this.flatLoadedLimit = FLAT_PAGE_SIZE;
          this.messages = [];
          this.refreshVisibleAfterSyncPage(-1);
        }
      });
    this.loadExpandedGroups();
    this.onChange = (_list: ServerEntry[], _curId: string): void => {
      this.sandController.cancel();
      this.cancelSwipeUndo();
      this.cancelContextSelection();
      this.resetSearchBottomButton();
      this.suppressBottomButtonUntilUserScroll = false;
      this.bottomButtonUserTouchStarted = false;
      this.exitEditMode();
      // 从 ServerManager 同步视图模式（ServerSwitchDialog 切换全部/单服务器时触发）
      const newViewAll: boolean = ServerManager.getInstance().getViewAllMode();
      const viewModeChanged: boolean = this.viewAll !== newViewAll;
      this.viewAll = newViewAll;
      const nextDeviceKeys: string = this.getAllDeviceKeys().join('|');
      const deviceKeysChanged: boolean = nextDeviceKeys !== this.visibleDeviceKeys;
      this.visibleDeviceKeys = nextDeviceKeys;
      this.refresh();
      // 视图模式变化、单服务器切换或 device_key 变更时，清空内存中的旧数据后重建。
      if (viewModeChanged || !this.viewAll || deviceKeysChanged) {
        this.flatLoadedLimit = FLAT_PAGE_SIZE;
        this.flatPageFailed = false;
        this.flatPageEntrance.clear();
        this.messages = [];
        this.expandedGroups = [];
        this.groupCardHeights = new Map<string, number>();
        this.groupTotals = new Map<string, number>();
        this.totalCachedCount = 0;
        this.groupLoadingMore = new Set<string>();
      }
      this.loadSeq++;
      if (this.isSearchPreviewVisible()) {
        this.scheduleSearch();
      }
      this.loadMessages();
    };
    ServerManager.getInstance().addChangeListener(this.onChange);
  }

  aboutToDisappear() {
    this.sandController?.cancel();
    this.cancelSwipeUndo();
    this.preserveDetailForNavigationRebuild();
    if (this.restoreDetailTimer >= 0) {
      clearTimeout(this.restoreDetailTimer);
      this.restoreDetailTimer = -1;
    }
    this.detailInlineListener?.off('change');
    display.off('foldStatusChange', this.foldStatusCallback);
    this.holdingHandViewMounted = false;
    this.invalidateSelectedGroupCounts();
    this.selectionActionGeneration++;
    this.cancelContextSelection();
    if (this.searchBackTimer >= 0) {
      clearTimeout(this.searchBackTimer);
      this.searchBackTimer = -1;
    }
    AppStorage.setOrCreate(KEY_NOTIFY_SEARCH_BACK_ACTIVE, false);
    this.cancelHoldingHandAnimation();
    HoldingHandService.stop();
    this.resetSearchBottomButton();
    this.searchPreviewMounted = false;
    this.searchSeq++;
    this.pendingSearchEntryPage = null;
    this.searchEntryPreview = false;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.suppressBottomButtonUntilUserScroll = false;
    this.bottomButtonUserTouchStarted = false;
    if (this.groupSwitchTimer >= 0) {
      clearTimeout(this.groupSwitchTimer);
      this.groupSwitchTimer = -1;
    }
    if (this.scrollToBottomTimer >= 0) {
      clearTimeout(this.scrollToBottomTimer);
      this.scrollToBottomTimer = -1;
    }
    this.pendingSearchAfterCollapse = false;
    this.stopSearchScrollSampling();
    if (this.onChange) {
      ServerManager.getInstance().removeChangeListener(this.onChange);
    }
    this.loadSeq++;
  }

  /**
   * 统一计算内嵌详情模式：窗口宽度命中 ≥750vp 或折叠屏处于展开态即进入。
   * 折叠屏展开宽度可能 <750vp（如 Pura X 阔折叠），单独依赖宽度断点会漏掉这类设备。
   */
  private updateDetailInlineMode(): void {
    this.detailInlineMode = this.detailInlineWidthMatched || this.foldExpanded;
  }

  private useCompactSearchEntry(): boolean {
    return this.compactLandscapeDetailWidthVp > 0;
  }

  private useCompactTitleActions(): boolean {
    return this.useCompactSearchEntry() && this.detailInlineMode && this.showDetail;
  }

  @Builder
  fallbackTitleBar() {
    NotifyTitleBar({
      title: this.title,
      holdingLeft: this.holdingLeft,
      isEditing: this.isEditing,
      statusBarHeight: this.statusBarHeight,
      // 临时滚动胶囊接管搜索入口时，不再同时显示标题栏右侧的搜索图标。
      searchCollapsed: this.searchCollapsed && !this.searchCollapseTransitionVisible &&
        !this.searchCompactTransitionVisible,
      compactActions: this.useCompactTitleActions(),
      onOpenSettings: () => this.handleMoreClicked(),
      onToggleSelection: () => this.handleMultiSelectClicked(),
      onDelete: () => this.handleDeletePillClicked(),
      onSearch: () => this.enterSearch()
    })
      .opacity((this.searchActive ? 0 : this.searchCompactTransitionVisible ?
        1 - this.searchCompactTransitionProgress : 1) * this.handTitleOpacity)
      .hitTestBehavior(this.searchActive || this.searchCompactTransitionVisible || this.handSwitching ?
        HitTestMode.None : HitTestMode.Default)
      .onAreaChange((_old: Area, area: Area) => {
        const bottom: number = (area.globalPosition.y as number) + (area.height as number);
        if (bottom >= 0 && bottom !== this.fallbackTitleBarBottom) {
          this.fallbackTitleBarBottom = bottom;
        }
      });
  }

  @Builder
  customTitleContent() {
    if (this.searchActive) {
      this.searchTitleBar();
    } else {
      NotifyTitleBar({
        title: this.title,
        holdingLeft: this.holdingLeft,
        isEditing: this.isEditing,
        useHdsLayout: true,
        searchCollapsed: this.searchCollapsed,
        compactActions: this.useCompactTitleActions(),
        onOpenSettings: () => this.handleMoreClicked(),
        onToggleSelection: () => this.handleMultiSelectClicked(),
        onDelete: () => this.handleDeletePillClicked(),
        onSearch: () => this.enterSearch()
      })
        .opacity((this.searchTransitionVisible ? 0 : this.searchCompactTransitionVisible ?
          1 - this.searchCompactTransitionProgress : 1) * this.handTitleOpacity)
        .hitTestBehavior(this.handSwitching ? HitTestMode.None : HitTestMode.Default);
    }
  }

  /** 标题栏与普通入口共用字段结构，避免两套搜索内容和行为逐渐分叉。 */
  @Builder
  private searchField() {
    Row({ space: 4 }) {
      Image($r('app.media.search'))
        .width(20)
        .height(20)
        .objectFit(ImageFit.Contain)
        .fillColor($r('app.color.color_text_hint'))
        .draggable(false);
      TextInput({ placeholder: $r('app.string.notify_search_hint'), text: this.searchQuery })
        .id('notify_search_input')
        .layoutWeight(1)
        .height(SEARCH_BAR_HEIGHT)
        .fontSize(16)
        .fontColor($r('app.color.color_text_primary'))
        .placeholderColor($r('app.color.color_text_hint'))
        .backgroundColor(Color.Transparent)
        .padding({ left: 0, right: 0 })
        .enableKeyboardOnFocus(this.searchActive)
        .onClick(() => this.enterSearch())
        .onChange((value: string) => {
          // HDS 标题栏更新可能重复回调相同文本；只在真实输入变化时重新防抖查询。
          if (value === this.searchQuery) {
            return;
          }
          if (!this.searchBaseOffsetSaved && this.searchQuery.trim().length === 0 && value.trim().length > 0) {
            const offset = this.getListYOffset();
            if (offset !== undefined) {
              this.searchBaseOffset = Math.max(0, offset);
              this.searchBaseOffsetSaved = true;
            }
          }
          this.searchQuery = value;
          this.scheduleSearch();
          if (value.trim().length === 0) {
            this.restoreSearchBaseOffset();
          }
        });
    }
    .layoutWeight(1)
    .height(SEARCH_BAR_HEIGHT)
    .padding({ left: 14, right: 10 })
    .alignItems(VerticalAlign.Center);
  }

  /** 激活时让输入框真正成为 HDS 标题栏子节点，系统材质由 util 统一启用。 */
  @Builder
  private searchTitleBar() {
    Row({ space: 8 }) {
      Row() {
        this.searchField();
      }
      .layoutWeight(1)
      .height(SEARCH_BAR_HEIGHT)
      .borderRadius(22)
      .attributeModifier(IMMERSIVE_SEARCH_TITLE_MODIFIER);

      Text($r('app.string.common_cancel'))
        .fontSize(16)
        .fontColor($r('app.color.color_text_primary'))
        .height(SEARCH_BAR_HEIGHT)
        .padding({ left: 4, right: 4 })
        .align(Alignment.Center)
        .onClick(() => this.cancelSearch());
    }
    .width('100%')
    .height(SEARCH_BAR_HEIGHT)
    .padding({ left: 16, right: 16 })
    .direction(Direction.Ltr)
    .opacity(this.searchTransitionVisible || this.searchCompactTransitionVisible ? 0 : 1);
  }

  /** 默认入口展示为文本胶囊，避免点击时提前唤起键盘。 */
  @Builder
  private searchBottomBar() {
    Row() {
      Row() {
        Row({ space: 4 }) {
          Image($r('app.media.search'))
            .width(20)
            .height(20)
            .objectFit(ImageFit.Contain)
            .fillColor($r('app.color.color_text_hint'))
            .draggable(false);
          Text($r('app.string.notify_search_hint'))
            .fontSize(16)
            .fontColor($r('app.color.color_text_hint'));
        }
        .padding({ left: 14 });
      }
      .layoutWeight(1)
      .height(SEARCH_BAR_HEIGHT)
      .borderRadius(22)
      .attributeModifier(IMMERSIVE_SEARCH_TITLE_MODIFIER)
      .onClick(() => this.enterSearch());
    }
    .width('100%')
    .height(SEARCH_BAR_HEIGHT + SEARCH_BAR_GAP)
    .padding({ left: 16, right: 16, bottom: SEARCH_BAR_GAP })
    .direction(Direction.Ltr)
    .opacity(this.searchTransitionVisible || this.searchCollapseTransitionVisible ? 0 : 1)
    .hitTestBehavior(this.searchTransitionVisible || this.searchCollapseTransitionVisible ?
      HitTestMode.None : HitTestMode.Default);
  }

  /** 位于 HDS 外层的滚动收缩胶囊，避免跨标题栏时被 bottomBuilder 裁剪。 */
  @Builder
  private searchCollapseTransitionBar() {
    Row({ space: 4 }) {
      Image($r('app.media.search'))
        .width(20)
        .height(20)
        .objectFit(ImageFit.Contain)
        .fillColor($r('app.color.color_text_hint'))
        .draggable(false);
      Text($r('app.string.notify_search_hint'))
        .fontSize(16)
        .fontColor($r('app.color.color_text_hint'))
        .maxLines(1)
        .opacity(1 - this.searchCollapseProgress);
    }
    .width((this.searchViewportWidth - 32) * (1 - this.searchCollapseProgress) +
      (shouldUseSystemMaterialPath(this.immersiveLightEnabled) ? SEARCH_BAR_HEIGHT : 38) *
      this.searchCollapseProgress)
    .height(SEARCH_BAR_HEIGHT - (shouldUseSystemMaterialPath(this.immersiveLightEnabled) ? 0 : 6) *
      this.searchCollapseProgress)
    .padding({ left: 14 - 2 * this.searchCollapseProgress })
    .borderRadius(22)
    .clip(true)
    // 跨层移动期间系统材质不会连续绘制，临时层使用同主题毛玻璃兜底。
    .backgroundColor($r('app.color.color_bg_glass_control'))
    .backgroundBlurStyle(resolveBlurStyle('card')!)
    .border({ width: 1, color: $r('app.color.color_border_glass') })
    .position({ x: 16, y: shouldUseSystemMaterialPath(this.immersiveLightEnabled) ?
      this.statusBarHeight + SEARCH_ENTRY_TOP_OFFSET :
      Math.max(this.fallbackTitleBarBottom, this.statusBarHeight + 56) + SEARCH_BAR_GAP })
    .translate({
      x: (this.holdingLeft ? 0 : this.searchViewportWidth - 32 - (shouldUseSystemMaterialPath(this.immersiveLightEnabled) ?
        SEARCH_BAR_HEIGHT : 38)) * this.searchCollapseProgress,
      y: (this.statusBarHeight + SEARCH_TITLE_TOP_OFFSET -
        (shouldUseSystemMaterialPath(this.immersiveLightEnabled) ?
          this.statusBarHeight + SEARCH_ENTRY_TOP_OFFSET :
          Math.max(this.fallbackTitleBarBottom, this.statusBarHeight + 56) + SEARCH_BAR_GAP)) *
        this.searchCollapseProgress
    })
    .onClick(() => this.enterSearch());
  }

  /** 从标题栏右侧图标原位展开，结束后由真正的输入框接管焦点和系统材质。 */
  @Builder
  private searchCompactTransitionBar() {
    Row({ space: 4 }) {
      Image($r('app.media.search'))
        .width(this.searchCompactStartIconSize * (1 - this.searchCompactTransitionProgress) +
          20 * this.searchCompactTransitionProgress)
        .height(this.searchCompactStartIconSize * (1 - this.searchCompactTransitionProgress) +
          20 * this.searchCompactTransitionProgress)
        .objectFit(ImageFit.Contain)
        .fillColor(this.searchCompactStartedFromScroll ? $r('app.color.color_text_hint') :
          $r('app.color.color_text_primary'))
        .opacity(1 - 0.4 * this.searchCompactTransitionProgress)
        .draggable(false);
      Text($r('app.string.notify_search_hint'))
        .fontSize(16)
        .fontColor($r('app.color.color_text_hint'))
        .maxLines(1)
        .opacity(this.searchCompactStartTextOpacity * (1 - this.searchCompactTransitionProgress) +
          Math.max(0, (this.searchCompactTransitionProgress - 0.35) / 0.65));
    }
    .width(this.searchCompactStartWidth * (1 - this.searchCompactTransitionProgress) +
      (this.searchViewportWidth - 32 - SEARCH_TITLE_RIGHT_EXTRA) * this.searchCompactTransitionProgress)
    .height(this.searchCompactStartHeight * (1 - this.searchCompactTransitionProgress) +
      SEARCH_BAR_HEIGHT * this.searchCompactTransitionProgress)
    .padding({ left: this.searchCompactStartPadding * (1 - this.searchCompactTransitionProgress) +
      14 * this.searchCompactTransitionProgress })
    .borderRadius(22)
    .clip(true)
    .backgroundColor($r('app.color.color_bg_glass_control'))
    .backgroundBlurStyle(resolveBlurStyle('card')!)
    .border({ width: 1, color: $r('app.color.color_border_glass') })
    .position({ x: this.searchCompactStartX, y: this.searchCompactStartY })
    .translate({
      x: (16 - this.searchCompactStartX) * this.searchCompactTransitionProgress,
      y: (this.statusBarHeight + SEARCH_TITLE_TOP_OFFSET -
        (shouldUseSystemMaterialPath(this.immersiveLightEnabled) ? SEARCH_COMPACT_HDS_TOP_CORRECTION : 3) -
        this.searchCompactStartY) * this.searchCompactTransitionProgress
    });

    Text($r('app.string.common_cancel'))
      .fontSize(16)
      .fontColor($r('app.color.color_text_primary'))
      .width(SEARCH_TITLE_RIGHT_EXTRA - 8)
      .height(SEARCH_BAR_HEIGHT)
      .opacity(Math.max(0, (this.searchCompactTransitionProgress - 0.45) / 0.55))
      .align(Alignment.Center)
      .position({ x: this.searchViewportWidth - 16 - (SEARCH_TITLE_RIGHT_EXTRA - 8),
        y: this.statusBarHeight + SEARCH_TITLE_TOP_OFFSET -
          (shouldUseSystemMaterialPath(this.immersiveLightEnabled) ? SEARCH_COMPACT_HDS_TOP_CORRECTION : 3) });
  }

  /** 过渡胶囊位于外层 Stack，移动时不会被 HDS 的 bottomBuilder 裁剪。 */
  @Builder
  private searchTransitionBar() {
    Row({ space: 8 * this.searchTransitionProgress }) {
      Row({ space: 4 }) {
        Image($r('app.media.search'))
          .width(20)
          .height(20)
          .objectFit(ImageFit.Contain)
          .fillColor($r('app.color.color_text_hint'))
          .draggable(false);
        Text($r('app.string.notify_search_hint'))
          .fontSize(16)
          .fontColor($r('app.color.color_text_hint'));
      }
      .layoutWeight(1)
      .height(SEARCH_BAR_HEIGHT)
      .padding({ left: 14 })
      .borderRadius(22)
      // 移动中的跨层材质不会持续绘制，临时胶囊用轻量毛玻璃避免中途变成纯透明。
      .backgroundColor($r('app.color.color_bg_glass_control'))
      .backgroundBlurStyle(resolveBlurStyle('card')!)
      .border({ width: 1, color: $r('app.color.color_border_glass') });

      Text($r('app.string.common_cancel'))
        .fontSize(16)
        .fontColor($r('app.color.color_text_primary'))
        .width((SEARCH_TITLE_RIGHT_EXTRA - 8) * this.searchTransitionProgress)
        .height(SEARCH_BAR_HEIGHT)
        .opacity(this.searchTransitionProgress)
        .align(Alignment.Center);
    }
    .width('100%')
    .height(SEARCH_BAR_HEIGHT)
    .padding({ left: 16, right: 16 })
    .position({ x: 0, y: this.statusBarHeight + SEARCH_ENTRY_TOP_OFFSET })
    .translate({ y: (SEARCH_TITLE_TOP_OFFSET - SEARCH_ENTRY_TOP_OFFSET) * this.searchTransitionProgress });
  }

  /** 未激活时展示标题下的入口；降级布局仍在同一覆盖层内完成切换。 */
  @Builder
  private searchBar() {
    Row({ space: this.searchActive ? 8 : 0 }) {
      Row() {
        this.searchField();
      }
      .layoutWeight(1)
      .height(SEARCH_BAR_HEIGHT)
      .padding({ left: 14, right: 10 })
      .alignItems(VerticalAlign.Center)
      .borderRadius(22)
      .border({ width: 1, color: $r('app.color.color_border_glass') })
      .backgroundColor($r('app.color.color_bg_glass_control'))
      .backgroundBlurStyle(resolveBlurStyle('card')!)
      .onClick(() => this.enterSearch());

      if (this.searchActive) {
        Text($r('app.string.common_cancel'))
          .fontSize(16)
          .fontColor($r('app.color.color_text_primary'))
          .height(SEARCH_BAR_HEIGHT)
          .padding({ left: 4, right: 4 })
          .align(Alignment.Center)
          .onClick(() => this.cancelSearch());
      }
    }
    .width('100%')
    .height(SEARCH_BAR_HEIGHT)
    .padding({ left: 16, right: 16 })
    .position({ x: 0, y: this.searchActive ? this.statusBarHeight + 13 :
      (shouldUseSystemMaterialPath(this.immersiveLightEnabled) ? this.statusBarHeight + 56 :
        Math.max(this.fallbackTitleBarBottom, this.statusBarHeight + 56)) + SEARCH_BAR_GAP })
    .onAreaChange((_old: Area, area: Area) => {
      if (!this.searchActive) {
        return;
      }
      const bottom: number = (area.globalPosition.y as number) + (area.height as number);
      if (bottom >= 0 && bottom !== this.fallbackSearchBarBottom) {
        this.fallbackSearchBarBottom = bottom;
      }
    })
    .opacity(this.searchCollapseTransitionVisible || this.searchCompactTransitionVisible ? 0 : 1)
    .hitTestBehavior(this.searchCollapseTransitionVisible || this.searchCompactTransitionVisible ?
      HitTestMode.None : HitTestMode.Default)
    .zIndex(2);
  }

  /** 列表末尾与悬浮按钮共用的底部留白，由主页传入的实际底部遮挡决定。 */
  private contentBottomClearance(): number {
    return getBottomContentClearance(this.statusBottomInset, this.navBarHeight);
  }

  /** 分组模式下用独立平铺层承载搜索；底层分组 List 始终保留节点和滚动位置。 */
  @Builder
  private searchPreview() {
    Column() {
      List({ space: 0, scroller: this.searchScroller }) {
        // 降级布局的 List 从页面顶端开始，首项必须避开标题栏中的搜索框。
        ListItem() {
          Row().width('100%').height(this.getSearchPreviewTopInset());
        }
        // 空关键词也从独立平铺分页读取，不能拼接各组快照后把末条当作全局分页游标。
        if (this.searchResults.length === 0) {
          ListItem() {
            // 空结果与分页底栏共用视觉，仅定制搜索文案及原有顶部留白。
            Column() {
              ListStatusFooter({
                loading: this.searchLoading,
                failed: this.searchError,
                loadingText: $r('app.string.notify_searching'),
                failureText: $r('app.string.notify_search_failed'),
                emptyText: $r('app.string.notify_search_empty')
              });
            }.width('100%').padding({ top: 40 });
          }.onClick(() => { if (this.searchError) this.scheduleSearch(); });
        } else {
          LazyForEach(this.searchDataSource, (row: NotifyListRow) => {
            ListItem() {
              NotifySandRow({
                rowKey: `search:${notifyIdentity(row.message!)}`,
                spaceAfter: row.spaceAfter,
                controller: this.sandController,
                content: (): void => { this.pagedSearchRow(row.message!); }
              });
            }
          }, (row: NotifyListRow) => row.key);
          ListItem() {
            ListStatusFooter({
              loading: this.searchLoading,
              hasMore: this.searchHasMore,
              failed: this.searchError,
              paging: true
            });
          }.onClick(() => this.loadMoreSearch());
        }
        ListItem() {
          Row().width('100%').height(this.contentBottomClearance());
        }
      }
      .width('100%')
      .layoutWeight(1)
      .cachedCount(3)
      .padding({ left: 16, right: 16 })
      .clip(false)
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      .onAppear(() => {
        this.searchPreviewMounted = true;
      })
      .onDisAppear(() => {
        this.searchPreviewMounted = false;
        this.resetSearchBottomButton();
      })
      .onDidScroll((scrollOffset: number, scrollState: ScrollState) => {
        this.handleSearchResultScroll(scrollOffset, scrollState);
      })
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down && this.isSearchPreviewVisible()) {
          this.finishSearchAutoScroll();
          this.searchBottomUserTouchStarted = true;
        }
      })
      .onScrollIndex((first: number, last: number) => {
        this.searchVisibleEndIndex = last;
        if (this.searchAutoScrollTarget >= 0 && !this.searchAutoScrollSmoothing &&
          last >= this.searchAutoScrollTarget - SEARCH_BOTTOM_SMOOTH_RANGE) {
          this.startSearchBottomSmoothing();
        }
        if (isWithinNotifyPrefetchRange(this.searchResults.length, first, last)) {
          this.prefetchSearchPage();
        }
      })
      .onScrollStop(() => {
        // 瞬跳阶段的 stop 不代表两段式定位结束；只在平滑收尾之后解除屏蔽。
        if (this.searchAutoScrollSmoothing) {
          this.finishSearchAutoScroll();
        }
      })
      .onReachStart(() => {
        this.showSearchScrollToBottom = false;
      })
      .onReachEnd(() => {
        this.showSearchScrollToBottom = false;
        this.prefetchSearchPage();
      });
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('app.color.color_bg_page'))
    // 分组时平铺层一直可见；非分组时仍只在有关键词时覆盖原列表。
    .visibility(this.groupEnabled || this.searchQuery.trim().length > 0 ? Visibility.Visible : Visibility.Hidden);
  }

  /** 使用稳定键向搜索的懒加载列表提交变更。 */
  private syncSearchDataSource(): void {
    this.searchDataSource.syncFlatMessages(this.searchResults, this.searchPageEntrance);
  }

  @Builder
  private pagedSearchRow(message: NotifyMessage) {
    NotifyPageCard({
      messageId: notifyIdentity(message),
      entrance: this.searchPageEntrance,
      content: (): void => { this.searchRowContent(message); }
    });
  }

  @Builder
  private searchRowContent(message: NotifyMessage) {
    NotifyContextMenu({
      message: message,
      scope: this.getVisibleHistoryKeys().join('|'),
      disabled: this.isEditing || this.searchTransitioning || this.searchPreviewExiting,
      onAction: (action: NotifyContextAction, target: NotifyContextTarget) => this.handleContextAction(action, target),
      content: (): void => { this.searchMessageCard(message); }
    });
  }

  /** 搜索卡片继续复用共享内容过渡，只在外层增加长按预览。 */
  @Builder
  private searchMessageCard(message: NotifyMessage) {
    NotifyMessageCard({
      message: message,
      // 保留分组空词预览首条的共享转场，底层分组数据源仍不改写。
      contentTransitionId: this.groupEnabled && this.searchQuery.trim().length === 0 &&
        this.messages.length > 0 && notifyIdentity(message) === notifyIdentity(this.messages[0]) ?
        `gmc:${message.group}` : '',
      onOpen: (item: NotifyMessage) => this.openMessageDetail(item),
      onOpenUrl: (url: string) => this.openUrl(url),
      onCopyCode: (code: string) => this.copyCode(code),
      onCopyUrl: (url: string) => this.copyUrl(url)
    });
  }

  /** 输入继续防抖；点击入口时立即准备快照与首屏查询，不在挂载结果层时清空动画目标。 */
  private scheduleSearch(preserveEntryPreview: boolean = false): void {
    this.sandController?.cancel();
    this.resetSearchBottomButton();
    // 平铺层可能已有滚动位置；输入首字或切换关键词都让结果从顶部开始。
    if (this.searchPreviewMounted && this.searchActive) {
      this.searchScroller.scrollEdge(Edge.Top);
    }
    this.searchSeq++;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.pendingSearchEntryPage = null;
    this.searchEntryPreview = preserveEntryPreview && this.groupEnabled && this.searchQuery.trim().length === 0;
    this.searchPageEntrance.clear();
    // 分组快照只供入场显示，完整首屏返回前不允许拿快照尾项翻页。
    this.searchResults = this.searchEntryPreview ? this.messages.slice(0, FLAT_PAGE_SIZE).sort(compareNotifyOrder) : [];
    this.searchHasMore = false;
    this.searchError = false;
    // 平铺空词继续使用原列表；分组空词预览需要独立查询完整历史。
    if (this.searchQuery.trim().length === 0 && !this.groupEnabled) {
      this.searchLoading = false;
      return;
    }
    this.searchLoading = true;
    const seq: number = this.searchSeq;
    this.searchTimer = setTimeout(() => {
      this.searchTimer = -1;
      this.fetchSearchPage(seq, null);
    }, preserveEntryPreview ? 0 : SEARCH_DEBOUNCE_MS);
  }

  private async fetchSearchPage(seq: number, before: NotifyMessage | null): Promise<void> {
    if (seq !== this.searchSeq || !this.searchActive) return;
    // 本地来源读取失败后的搜索重试先补读范围，不能悄悄检索一个缩小的子集。
    if (this.viewAll && (!this.historyScopeReady || this.historyScopeReadFailed)) {
      await this.refreshVisibleAfterSyncPage(this.loadSeq);
      if (seq !== this.searchSeq || !this.searchActive) return;
      if (this.historyScopeReadFailed) {
        this.applySearchPage(null, before, SEARCH_PAGE_SIZE);
        return;
      }
      // 已有刷新在途时由其首次范围交付重新调度搜索，继续保持加载态。
      if (!this.historyScopeReady) return;
    }
    const keys: string[] = this.getVisibleHistoryKeys();
    const query: string = this.searchQuery.trim();
    // 空词沿用普通平铺每页 500 条；多读一条判断是否还有下一页，不修改分组快照。
    const pageSize: number = query.length === 0 ? FLAT_PAGE_SIZE : SEARCH_PAGE_SIZE;
    const page: NotifyMessage[] | null = query.length === 0 ?
      (before ? await MessageCacheStore.loadAllFlatOlder(keys, before, pageSize + 1) :
        await MessageCacheStore.loadAllFlatLatest(keys, pageSize + 1)) :
      await MessageCacheStore.searchLocal(keys, query, before, pageSize + 1);
    if (seq !== this.searchSeq || !this.searchActive || query !== this.searchQuery.trim() ||
      keys.join('|') !== this.getVisibleHistoryKeys().join('|')) {
      return;
    }
    if (this.searchEntryPreview && this.searchTransitioning && before === null) {
      // 查询较快时也不能在共享节点移动途中替换整页数据。
      this.pendingSearchEntryPage = { seq, historyKeys: keys.join('|'), messages: page };
      return;
    }
    this.applySearchPage(page, before, pageSize);
  }

  /** 数据交接与分页共用提交逻辑；失败后撤下临时快照，重试从完整首屏开始。 */
  private applySearchPage(page: NotifyMessage[] | null, before: NotifyMessage | null, pageSize: number): void {
    const wasEntryPreview: boolean = this.searchEntryPreview;
    this.searchEntryPreview = false;
    if (page === null) {
      if (wasEntryPreview) {
        this.searchResults = [];
      }
      this.searchError = true;
      this.searchLoading = false;
      return;
    }
    this.searchError = false;
    this.searchHasMore = page.length > pageSize;
    const visible: NotifyMessage[] = page.slice(0, pageSize);
    // 新页改变末项索引，终止旧目标；保持贴底屏蔽，下一次真实滚动再允许显示按钮。
    this.finishSearchAutoScroll();
    if (before) {
      this.searchPageEntrance.add(visible);
    }
    this.searchResults = before ? this.searchResults.concat(visible) : visible;
    this.searchLoading = false;
  }

  /** 动画收尾时提交已到达的首屏；取消、输入或切换服务器后旧结果不得回写。 */
  private finishSearchEntryPreview(): void {
    const pending: SearchEntryPage | null = this.pendingSearchEntryPage;
    this.pendingSearchEntryPage = null;
    if (!pending || !this.searchActive || pending.seq !== this.searchSeq ||
      this.searchQuery.trim().length > 0 || pending.historyKeys !== this.getVisibleHistoryKeys().join('|')) {
      return;
    }
    this.applySearchPage(pending.messages, null, FLAT_PAGE_SIZE);
  }

  /** 失败后停下自动预取，点击底栏可显式重试。 */
  private prefetchSearchPage(): void {
    if (!this.searchError) {
      this.loadMoreSearch();
    }
  }

  private loadMoreSearch(): void {
    if (!this.indexPageVisible || this.homeTabIndex !== 0 || !this.isSearchPreviewVisible() ||
      this.searchTransitioning || this.searchLoading || (!this.searchHasMore && !this.searchError) ||
      this.searchResults.length === 0) {
      return;
    }
    this.searchLoading = true;
    this.searchError = false;
    this.fetchSearchPage(this.searchSeq, this.searchResults[this.searchResults.length - 1]);
  }

  /** 搜索层撤下后还原原列表的浏览位置，避免 HDS 切换滚动器时将其重置到顶部。 */
  private restoreSearchBaseOffset(): void {
    if (!this.searchBaseOffsetSaved) {
      return;
    }
    const offset: number = this.searchBaseOffset;
    this.searchBaseOffsetSaved = false;
    setTimeout((): void => {
      this.scroller.scrollTo({ xOffset: 0, yOffset: offset, animation: false });
    }, 32);
  }

  /** 记录搜索入口当下的位置，供进入与取消搜索共用同一动画端点。 */
  private prepareSearchCompactTransition(fromScroll: boolean): void {
    const materialPath: boolean = shouldUseSystemMaterialPath(this.immersiveLightEnabled);
    const compactSize: number = materialPath ? SEARCH_BAR_HEIGHT : 38;
    this.searchCompactStartedFromScroll = fromScroll;
    if (fromScroll) {
      const progress: number = this.searchCollapseProgress;
      const entryY: number = materialPath ? this.statusBarHeight + SEARCH_ENTRY_TOP_OFFSET :
        Math.max(this.fallbackTitleBarBottom, this.statusBarHeight + 56) + SEARCH_BAR_GAP;
      this.searchCompactStartX = 16 + (this.holdingLeft ? 0 : this.searchViewportWidth - 32 - compactSize) * progress;
      this.searchCompactStartY = entryY + (this.statusBarHeight + SEARCH_TITLE_TOP_OFFSET - entryY) * progress;
      this.searchCompactStartWidth = (this.searchViewportWidth - 32) * (1 - progress) + compactSize * progress;
      this.searchCompactStartHeight = SEARCH_BAR_HEIGHT - (materialPath ? 0 : 6) * progress;
      this.searchCompactStartPadding = 14 - 2 * progress;
      this.searchCompactStartTextOpacity = 1 - progress;
      this.searchCompactStartIconSize = 20;
      return;
    }
    this.searchCompactStartX = this.holdingLeft ? 16 : this.searchViewportWidth - 16 - compactSize;
    this.searchCompactStartY = this.statusBarHeight + SEARCH_TITLE_TOP_OFFSET -
      (materialPath ? SEARCH_COMPACT_HDS_TOP_CORRECTION : 0);
    this.searchCompactStartWidth = compactSize;
    this.searchCompactStartHeight = compactSize;
    this.searchCompactStartPadding = 10;
    this.searchCompactStartTextOpacity = 0;
    this.searchCompactStartIconSize = 24;
  }

  /** 搜索状态及其在途转场都拦截返回；离页后的旧回调不得重新发布状态。 */
  private publishSearchBackState(): void {
    if (!this.holdingHandViewMounted) {
      return;
    }
    // 本轮已经完全退出时撤销重复返回的等待回调，不得误取消紧接着打开的新搜索。
    if (!this.searchActive && !this.searchTransitioning && !this.pendingSearchAfterCollapse &&
      !this.searchCollapseTransitioning && !this.handSwitching && this.searchBackTimer >= 0) {
      clearTimeout(this.searchBackTimer);
      this.searchBackTimer = -1;
    }
    AppStorage.setOrCreate(KEY_NOTIFY_SEARCH_BACK_ACTIVE, this.searchActive || this.searchTransitioning ||
      this.pendingSearchAfterCollapse || this.searchBackTimer >= 0);
  }

  /** 连续返回合并为一次取消；当前动画完成后复用取消按钮的完整清理和恢复流程。 */
  private handleSearchBack(): void {
    if (!this.holdingHandViewMounted) {
      return;
    }
    this.pendingSearchAfterCollapse = false;
    if (this.searchTransitioning || this.searchCollapseTransitioning || this.handSwitching) {
      if (this.searchBackTimer < 0) {
        this.searchBackTimer = setTimeout(() => {
          this.searchBackTimer = -1;
          this.handleSearchBack();
        }, SEARCH_SCROLL_SAMPLE_MS);
      }
      this.publishSearchBackState();
      return;
    }
    if (this.searchActive) {
      this.cancelSearch();
    }
    this.publishSearchBackState();
  }

  /** 入场后才允许聚焦；返回已开始取消时，迟到的聚焦不得重新唤起键盘。 */
  private focusSearchInput(): void {
    if (this.holdingHandViewMounted && this.searchActive && !this.searchTransitioning && this.searchBackTimer < 0) {
      focusControl.requestFocus('notify_search_input');
    }
  }

  /** 外层胶囊先完成上移，之后才切换标题栏节点和聚焦输入框。 */
  private enterSearch(): void {
    if (this.searchActive || this.isEditing || this.searchTransitioning || this.handSwitching) {
      return;
    }
    if (this.searchCollapseTransitioning) {
      this.pendingSearchAfterCollapse = true;
      this.publishSearchBackState();
      return;
    }
    this.resetSearchBottomButton();
    this.searchPreviewExiting = false;
    const offset: number | undefined = this.getListYOffset();
    if (offset !== undefined) {
      this.searchBaseOffset = Math.max(0, offset);
      this.searchBaseOffsetSaved = true;
    }
    // 点击滚动过渡胶囊时先结束它的采样与绘制，避免输入框接管后旧胶囊仍叠在列表上。
    this.stopSearchScrollSampling();
    // 降级搜索栏上移前清除普通入口的旧坐标，首项占位先使用目标位置，随后再以实测底边校准。
    this.fallbackSearchBarBottom = -1;
    this.scheduleSearch(true);
    // 两种布局都持有入场门禁，首屏即使先返回也等动画结束后交接。
    this.searchTransitioning = true;
    this.publishSearchBackState();
    // 矮横屏高度紧张，搜索始终直接切换，不播放任何横跨标题区或列表区的过渡胶囊。
    if (this.useCompactSearchEntry()) {
      this.searchCollapsed = true;
      this.searchCollapseProgress = 1;
      this.searchCollapseTransitionVisible = false;
      this.searchTransitionVisible = false;
      this.searchCompactTransitionVisible = false;
      this.searchCompactTransitionProgress = 1;
      this.searchActive = true;
      this.searchTransitioning = false;
      this.publishSearchBackState();
      this.finishSearchEntryPreview();
      this.applyHoldingHandSide();
      setTimeout(() => this.focusSearchInput(), 32);
      return;
    }
    // 收起状态从右侧图标原位展开，结束后再挂载输入框和键盘。
    if (this.searchCollapsed) {
      this.prepareSearchCompactTransition(this.searchCollapseTransitionVisible);
      this.searchCompactTransitionProgress = 0;
      this.searchCollapseTransitionVisible = false;
      this.searchCompactTransitionVisible = true;
      this.getUIContext().animateTo({ duration: SEARCH_COMPACT_TRANSITION_DURATION, curve: Curve.EaseOut }, () => {
        this.searchCompactTransitionProgress = 1;
        this.searchActive = true;
      });
      setTimeout(() => {
        this.searchCompactTransitionVisible = false;
        this.searchTransitioning = false;
        this.publishSearchBackState();
        this.finishSearchEntryPreview();
        this.applyHoldingHandSide();
        setTimeout(() => this.focusSearchInput(), 64);
      }, SEARCH_COMPACT_TRANSITION_DURATION);
      return;
    }
    this.searchCollapseTransitionVisible = false;
    if (shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
      this.searchTransitionProgress = 0;
      this.searchTransitionVisible = true;
      this.getUIContext().animateTo({ duration: SEARCH_TRANSITION_DURATION, curve: Curve.EaseOut }, () => {
        this.searchTransitionProgress = 1;
        this.searchActive = true;
      });
      setTimeout(() => {
        this.searchTransitionVisible = false;
        this.searchTransitioning = false;
        this.publishSearchBackState();
        this.finishSearchEntryPreview();
        this.applyHoldingHandSide();
        setTimeout(() => this.focusSearchInput(), 32);
      }, SEARCH_TRANSITION_DURATION);
      return;
    }
    this.getUIContext().animateTo({ duration: SEARCH_TRANSITION_DURATION, curve: Curve.EaseOut }, () => {
      this.searchActive = true;
    });
    setTimeout(() => {
      this.searchTransitioning = false;
      this.publishSearchBackState();
      this.finishSearchEntryPreview();
      this.applyHoldingHandSide();
      this.focusSearchInput();
    }, SEARCH_TRANSITION_DURATION);
  }

  /** 取消搜索仅恢复 UI；原列表节点与滚动控制器始终保留。 */
  private cancelSearch(): void {
    if (!this.searchActive || this.searchTransitioning || this.handSwitching) {
      return;
    }
    this.resetSearchBottomButton();
    // 将焦点交回当前页面根节点，结束输入并收起键盘，无需额外创建文本控制器。
    this.getUIContext().getFocusController().clearFocus();
    this.searchSeq++;
    this.pendingSearchEntryPage = null;
    this.searchEntryPreview = false;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    const exitSeq: number = this.searchSeq;
    this.searchPreviewExiting = this.searchQuery.trim().length > 0 || this.groupEnabled;
    // 原分组列表没有被改写；短暂保留搜索层，等标题栏开始回收后直接交接。
    setTimeout(() => {
      if (this.searchActive || this.searchSeq !== exitSeq) {
        return;
      }
      this.searchQuery = '';
      this.searchPreviewExiting = false;
    }, SEARCH_PREVIEW_HANDOFF_DURATION);
    // 结果层退场后再清理旧内容，避免先闪出空状态。
    setTimeout(() => {
      if (this.searchActive || this.searchSeq !== exitSeq) {
        return;
      }
      this.searchResults = [];
      this.searchLoading = false;
      this.searchHasMore = false;
      this.searchError = false;
    }, SEARCH_PREVIEW_HANDOFF_DURATION + 16);
    this.restoreSearchBaseOffset();
    // 先持有返回门禁，再撤下搜索态；直到退出动画完成才恢复默认返回行为。
    this.searchTransitioning = true;
    // 只切换叠层可见性，不重建底层分组 List。
    this.searchActive = false;
    // 矮横屏取消搜索也直接恢复图标入口，不播放反向过渡胶囊。
    if (this.useCompactSearchEntry()) {
      this.searchCollapsed = true;
      this.searchCollapseProgress = 1;
      this.searchCollapseTransitionVisible = false;
      this.searchTransitionVisible = false;
      this.searchCompactTransitionVisible = false;
      this.searchCompactTransitionProgress = 0;
      this.searchTransitioning = false;
      this.publishSearchBackState();
      this.applyHoldingHandSide();
      this.finishSearchExpandAtTop();
      return;
    }
    // 从输入框反向收回右侧图标，保留进入搜索前的列表滚动位置。
    if (this.searchCollapsed) {
      this.searchTransitioning = true;
      this.searchCompactTransitionProgress = 1;
      this.searchCompactTransitionVisible = true;
      this.getUIContext().animateTo({ duration: SEARCH_COMPACT_TRANSITION_DURATION, curve: Curve.EaseInOut }, () => {
        this.searchCompactTransitionProgress = 0;
      });
      setTimeout(() => {
        this.searchCompactTransitionVisible = false;
        this.searchTransitioning = false;
        this.publishSearchBackState();
        this.applyHoldingHandSide();
        const currentOffset = this.getListYOffset();
        if (currentOffset === undefined) {
          return;
        }
        const offset: number = Math.max(0, currentOffset);
        if (offset <= SEARCH_EXPAND_OFFSET) {
          this.finishSearchExpandAtTop();
        } else if (this.searchCompactStartedFromScroll && offset < SEARCH_EXPAND_RANGE) {
          const ratio: number = offset / SEARCH_EXPAND_RANGE;
          this.searchCollapseProgress = ratio * ratio * (3 - 2 * ratio);
          this.searchCollapseTransitionVisible = true;
        }
        this.updateSearchCollapsedFromOffset();
      }, SEARCH_COMPACT_TRANSITION_DURATION);
      return;
    }
    if (shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
      this.searchTransitioning = true;
      this.searchTransitionProgress = 1;
      this.searchTransitionVisible = true;
      setTimeout(() => {
        this.getUIContext().animateTo({ duration: SEARCH_TRANSITION_DURATION, curve: Curve.EaseInOut }, () => {
          this.searchTransitionProgress = 0;
        });
        setTimeout(() => {
          this.searchTransitionVisible = false;
          this.searchTransitioning = false;
          this.publishSearchBackState();
          this.applyHoldingHandSide();
        }, SEARCH_TRANSITION_DURATION);
      }, 16);
      return;
    }
    // 降级搜索栏没有独立退场胶囊，也保留同样的返回门禁直到布局交接结束。
    setTimeout(() => {
      this.searchTransitioning = false;
      this.publishSearchBackState();
      this.applyHoldingHandSide();
    }, SEARCH_TRANSITION_DURATION);
  }

  // 单服务或全部模式下 per-server 错误的非阻塞提示条（点击打开对应修复入口）
  private getBannerSearchCollapseProgress(): number {
    if (this.isEditing) {
      return 0;
    }
    // 右侧图标展开为标题栏输入框不会恢复下方搜索栏；保留滚动收缩量。
    if (this.searchCollapsed && (this.searchCompactTransitionVisible || this.searchActive)) {
      const start: number = this.searchCompactStartedFromScroll ? this.searchCollapseProgress : 1;
      return Math.max(0, Math.min(1, start));
    }
    if (this.searchCollapseTransitionVisible) {
      return Math.max(0, Math.min(1, this.searchCollapseProgress));
    }
    return this.searchCollapsed ? 1 : 0;
  }

  private getBannerSearchActiveLiftProgress(): number {
    if (this.isEditing) {
      return 0;
    }
    if (this.searchCompactTransitionVisible) {
      return Math.max(0, Math.min(1, this.searchCompactTransitionProgress));
    }
    if (this.searchTransitionVisible) {
      return Math.max(0, Math.min(1, this.searchTransitionProgress));
    }
    return this.searchActive ? 1 : 0;
  }

  /** HDS 外层的 Banner 与搜索过渡胶囊共用屏幕坐标，不再依赖内容区起点。 */
  private getHdsBannerTop(): number {
    const titleY: number = this.statusBarHeight + SEARCH_TITLE_TOP_OFFSET;
    const entryY: number = this.statusBarHeight + SEARCH_ENTRY_TOP_OFFSET;
    let searchY: number = entryY;
    if (this.searchCompactTransitionVisible) {
      const progress: number = Math.max(0, Math.min(1, this.searchCompactTransitionProgress));
      searchY = this.searchCompactStartY + (titleY - SEARCH_COMPACT_HDS_TOP_CORRECTION -
        this.searchCompactStartY) * progress;
    } else if (this.searchTransitionVisible) {
      searchY = entryY + (titleY - entryY) * this.searchTransitionProgress;
    } else if (this.searchCollapseTransitionVisible) {
      searchY = entryY + (titleY - entryY) * this.searchCollapseProgress;
    } else if (this.searchActive || this.searchCollapsed || this.isEditing) {
      searchY = titleY;
    }
    return searchY + SEARCH_BAR_HEIGHT + SEARCH_BANNER_GAP;
  }

  /** 搜索期间只收起 Banner 外观；保留列表滚动状态供取消搜索时恢复。 */
  private isServerErrorBannerCompact(): boolean {
    return this.serverErrorBannerCollapsed || this.searchActive || this.searchTransitionVisible ||
      this.searchCompactTransitionVisible;
  }

  @Builder
  private serverErrorBannerContent() {
    Row() {
      Text(this.isServerErrorBannerCompact() ? $r('app.string.notify_server_error_compact') : this.serverErrorBanner)
        .fontSize(12)
        .fontColor($r('app.color.color_warning'))
        .maxLines(this.isServerErrorBannerCompact() ? 1 : 3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(this.isServerErrorBannerCompact() ? 0 : 1)
    }
    // 展开态跟通知卡片对齐；收缩态仍按文字宽度显示胶囊。
    .width(this.isServerErrorBannerCompact() ? 'auto' : '100%')
    .constraintSize({ maxWidth: '100%' })
    .padding(this.isServerErrorBannerCompact()
      ? {
        left: 12,
        right: 12,
        top: 7,
        bottom: 7
      }
      : {
        left: 16,
        right: 16,
        top: 6,
        bottom: 6
      })
    .backgroundColor($r('app.color.color_bg_warning'))
    .borderRadius(this.isServerErrorBannerCompact() ? 20 : 12)
    .animation({ duration: 180, curve: Curve.EaseOut })
    .onAreaChange((_old: Area, area: Area) => {
      const height: number = area.height as number;
      if (height > 0 && height !== this.serverErrorBannerHeight) {
        this.serverErrorBannerHeight = height;
      }
    })
    .onClick(() => {
      this.openFixDialogForFirstError();
    });
  }

  @Builder
  serverErrorBannerView() {
    Row() {
      this.serverErrorBannerContent();
    }
    .width('100%')
    .padding({ left: 16, right: this.isServerErrorBannerCompact() ? 0 : 16 })
    // 降级态按搜索框底边避让；沉浸态在外层 Stack 单独定位。
    .margin({
      top: (this.searchActive && !this.searchCollapsed ? this.getFallbackActiveSearchInset() :
        Math.max(0, this.fallbackTitleBarBottom) +
        (this.isEditing ? 0 : SEARCH_BAR_GAP + SEARCH_BAR_HEIGHT + SEARCH_BAR_BOTTOM_GAP)) +
        (this.isEditing ? 0 : SEARCH_BANNER_GAP) +
        (this.isServerErrorBannerCompact() ? COMPACT_BANNER_TOP_GAP : 0)
    })
    .translate({ y: -(SEARCH_BAR_GAP + SEARCH_BAR_HEIGHT) * this.getBannerSearchCollapseProgress() -
      (this.searchCollapsed ? SEARCH_ACTIVE_BANNER_FALLBACK_LIFT : 0) *
      this.getBannerSearchActiveLiftProgress() })
  }

  @Builder
  private hdsServerErrorBannerView() {
    Row() {
      this.serverErrorBannerContent();
    }
    .width('100%')
    .padding({ left: 16, right: this.isServerErrorBannerCompact() ? 0 : 16 })
    .position({ x: 0, y: this.getHdsBannerTop() });
  }

  @Builder
  refreshContentBody() {
    // 降级布局的 Banner 浮于列表上层；HDS Banner 改在外层与搜索控件共用坐标。
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        if (this.syncProgressText.length > 0 || this.syncFeedbackText.length > 0) {
          this.syncProgressView();
        }
        this.refreshListContent();
      }
      .width('100%')
      .height('100%')
      // 分组搜索始终隐藏但保留底层 List；平铺模式仅在有关键词时隐藏原列表。
      .visibility(this.searchActive && (this.groupEnabled || this.searchQuery.trim().length > 0) ?
        Visibility.Hidden : Visibility.Visible);

      if (this.serverErrorBanner.length > 0 && !shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
        this.serverErrorBannerView();
      }

      if (this.searchActive || this.searchPreviewExiting) {
        this.searchPreview();
      }
    }
    .width('100%')
    .height('100%');
  }

  /** 原生菜单按握姿排列；左侧时让搜索位于最外侧，与搜索动画端点一致。 */
  private getTitleMenuItems(): HdsNavigationMenuItemOptions[] {
    if (this.searchActive || this.searchTransitionVisible || this.searchCompactTransitionVisible) {
      return [];
    }
    const items: HdsNavigationMenuItemOptions[] = [];
    if (this.useCompactTitleActions()) {
      return items;
    }
    items.push({
      content: {
        label: this.isEditing ? $r('app.string.common_cancel') : $r('app.string.notify_multi_select'),
        isEnabled: !this.handSwitching,
        type: TextStyleMode.NORMAL,
        action: (): void => this.handleMultiSelectClicked()
      }
    });
    items.push({
      content: {
        icon: $r('app.media.trash'),
        isEnabled: !this.handSwitching,
        action: (): void => this.handleDeletePillClicked()
      }
    });
    if (this.searchCollapsed && !this.isEditing && !this.searchCollapseTransitionVisible) {
      items.push({ content: { icon: $r('app.media.search'), isEnabled: !this.handSwitching,
        action: (): void => this.enterSearch() } });
    }
    return this.holdingLeft ? items.reverse() : items;
  }

  /** 原生菜单图标 40vp、文字胶囊 64vp、项间隔 8vp；矮横屏详情改用自定义紧凑操作区。 */
  private getTitleMenuEndPadding(): LengthMetrics {
    if (this.useCompactTitleActions()) {
      return LengthMetrics.vp(16);
    }
    const hasSearch: boolean = this.searchCollapsed && !this.isEditing && !this.searchCollapseTransitionVisible;
    const menuWidth: number = 64 + 40 + 8 + (hasSearch ? 48 : 0);
    return LengthMetrics.vp(16 + Math.max(0, this.searchViewportWidth - 32 - menuWidth) * this.handMenuProgress);
  }

  @Builder
  viewportBody() {
    Column() {
      Stack({ alignContent: this.holdingLeft ? Alignment.BottomStart : Alignment.BottomEnd }) {
        Column() {
          this.refreshContentBody();
        }
        .width('100%')
        .layoutWeight(1);

        // 侧边"跳到底部"浮动按钮：上滑离开首屏时出现，固定在分组按钮下方。
        if (this.shouldShowScrollToBottom()) {
          this.scrollToBottomFab();
        }

        // 侧边"分组/平铺"模式切换浮动按钮
        // 仅在非编辑模式、有消息时显示
        if (!this.searchActive && !this.isEditing && this.messages.length > 0) {
          this.groupModeToggleFab();
        }
      }
      .width('100%')
      .layoutWeight(1);

      // 多选模式底部操作栏
      if (this.isEditing && this.messages.length > 0) {
        this.editActionBar();
      }
    }
    .width('100%')
    .height('100%')
    .direction(Direction.Ltr);
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 一多双栏/三栏形态：详情内嵌为右侧固定宽面板，左边主内容靠左占剩余宽度；
      // 窄屏（<750vp）无此分支，走 mainLayout 原生形态（详情由 bindSheet 弹出）
      if (this.detailInlineMode && this.showDetail && this.selectedMessage !== null) {
        Row() {
          Column() {
            this.mainLayout();
          }
          .layoutWeight(1)
          .height('100%')

          this.inlineDetailPanel();
        }
        .width('100%')
        .height('100%')
      } else {
        this.mainLayout();
      }

      if (this.undoSnackBarMounted) {
        Stack({ alignContent: Alignment.Bottom }) {
          NotifyUndoSnackBar({
            count: this.undoSnackBarCount,
            deadline: this.swipeUndoDeadline,
            bottomOffset: this.contentBottomClearance() + 12,
            onUndo: () => this.undoSwipeDeletes()
          })
            .scale({
              x: this.undoSnackBarShown ? 1 : 0.86,
              y: this.undoSnackBarShown ? 1 : 0.86
            })
            .translate({ y: this.undoSnackBarShown ? 0 : 22 })
            .opacity(this.undoSnackBarShown ? 1 : 0);
        }
        .width('100%')
        .height('100%')
        // 退场期间不拦截点击；稳定显示后透明命中只让撤销条自身接收点击。
        .hitTestBehavior(this.undoSnackBarShown ? HitTestMode.Transparent : HitTestMode.None);
      }
    }
    .width('100%')
    .height('100%');
  }

  /** 主布局（原 build 主体）：沉浸/降级两种形态，窄屏时半模态详情挂载于此。 */
  @Builder
  mainLayout() {
    if (shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
      Stack({ alignContent: Alignment.TopStart }) {
        HdsNavigation() {
          this.viewportBody();
        }
        .titleBar({
          // 原生菜单不响应外层 direction；用标题栏端侧留白定位，保留原生交互材质。
          padding: {
            start: LengthMetrics.vp(16),
            end: this.getTitleMenuEndPadding()
          },
          enableComponentSafeArea: true,
          avoidLayoutSafeArea: true,
          content: {
            stackBuilder: (): void => {
              this.customTitleContent();
            },
            bottomBuilder: {
              builder: (): void => {
                if (!this.searchActive && !this.isEditing &&
                  (!this.searchCollapsed || this.searchCollapseTransitionVisible)) {
                  this.searchBottomBar();
                }
              },
              // 回顶的临时胶囊在 HDS 外层绘制；收缩态过渡不逐帧改变标题栏高度，
              // 否则高度反过来改变 Scroller 偏移，形成滚动与展开互相驱动的抖动。
              height: this.searchActive || this.isEditing || this.searchCollapsed ? 0 :
                this.searchCollapseTransitionVisible ?
                (SEARCH_BAR_HEIGHT + SEARCH_BAR_GAP) * (1 - this.searchCollapseProgress) :
                SEARCH_BAR_HEIGHT + SEARCH_BAR_GAP
            },
            menu: {
              maxCount: 3,
              value: this.getTitleMenuItems()
            },
          },
          style: {
            scrollEffectOpts: {
              enableScrollEffect: true,
              scrollEffectType: ScrollEffectType.GRADIENT_BLUR
            },
            systemMaterialEffect: {
              materialType: hdsMaterial.MaterialType.ADAPTIVE,
              materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
            },
          },
        })
        .hideBackButton(true)
        .titleMode(HdsNavigationTitleMode.MINI)
        // 强制单栏 Stack：HdsNavigation 默认 NavigationMode.Auto，容器 ≥600vp 时自动切 Split
        // （navBar 收缩为默认 240vp + 系统分隔线 + 空白内容区），平板/宽屏主内容会被挤成窄条
        .mode(NavigationMode.Stack)
        .bindToScrollable([this.searchActive && !this.searchTransitioning ? this.searchScroller : this.scroller])
        .width('100%')
        .height('100%')
        .bindSheet(this.showDetail && !this.detailInlineMode, this.detailBuilder(),
          this.detailSheetOptions())
        .backgroundColor($r('app.color.color_bg_page'));

        if (this.serverErrorBanner.length > 0) {
          this.hdsServerErrorBannerView();
        }

        if (this.searchTransitionVisible && !this.useCompactSearchEntry()) {
          this.searchTransitionBar();
        }
        if (this.searchCollapseTransitionVisible && !this.searchActive &&
          !this.searchTransitionVisible && !this.searchCompactTransitionVisible && !this.useCompactSearchEntry()) {
          this.searchCollapseTransitionBar();
        }
        if (this.searchCompactTransitionVisible && !this.useCompactSearchEntry()) {
          this.searchCompactTransitionBar();
        }

      }
      .width('100%')
      .height('100%')
      .onAreaChange((_old: Area, area: Area) => {
        const width: number = area.width as number;
        if (width > 0 && width !== this.searchViewportWidth) {
          this.searchViewportWidth = width;
        }
      });
    } else {
      Column() {
        Stack({ alignContent: this.holdingLeft ? Alignment.BottomStart : Alignment.BottomEnd }) {
          Stack({ alignContent: Alignment.Top }) {
            this.refreshContentBody();
            this.fallbackTitleBar();
            if (this.searchActive) {
              // 降级搜索态隐藏了普通标题栏，补上不透出列表文字的标题区背板。
              Row()
                .width('100%')
                .height(this.statusBarHeight + 13 + SEARCH_BAR_HEIGHT + SEARCH_BAR_GAP)
                .backgroundColor($r('app.color.color_bg_page'))
                .hitTestBehavior(HitTestMode.None)
                .zIndex(1);
            }
            if (!this.isEditing && (this.searchActive ||
              (!this.useCompactSearchEntry() && (!this.searchCollapsed || this.searchCollapseTransitionVisible)))) {
              this.searchBar();
            }
          }
          .width('100%')
          .height('100%')

          if (this.searchCollapseTransitionVisible && !this.searchActive &&
            !this.searchTransitionVisible && !this.searchCompactTransitionVisible && !this.useCompactSearchEntry()) {
            this.searchCollapseTransitionBar();
          }
          if (this.searchCompactTransitionVisible && !this.useCompactSearchEntry()) {
            this.searchCompactTransitionBar();
          }

          // 非沉浸式分支的右下角「跳到底部」按钮
          if (this.shouldShowScrollToBottom()) {
            this.scrollToBottomFab();
          }

          // 非沉浸式分支的跟随握姿的分组模式切换按钮
          if (!this.searchActive && !this.isEditing && this.messages.length > 0) {
            this.groupModeToggleFab();
          }
        }
        .width('100%')
        .layoutWeight(1);

        // 多选模式底部操作栏
        if (this.isEditing && this.messages.length > 0) {
          this.editActionBar();
        }
      }
      .width('100%')
      .height('100%')
      .onAreaChange((_old: Area, area: Area) => {
        const width: number = area.width as number;
        if (width > 0 && width !== this.searchViewportWidth) {
          this.searchViewportWidth = width;
        }
      })
      .bindSheet(this.showDetail && !this.detailInlineMode, this.detailBuilder(),
        this.detailSheetOptions())
      .backgroundColor($r('app.color.color_bg_page'));
    }
  }

  @Builder
  refreshHeaderBuilder() {
    NotifyRefreshHeader({
      refreshState: this.refreshState,
      topInset: this.getListTopInset()
    });
  }

  @Builder
  listView() {
    NotifyMessageList({
      messages: this.messages,
      contextMenuScope: this.getVisibleHistoryKeys().join('|'),
      contextMenuDisabled: this.searchActive && this.isSearchPreviewVisible() || this.searchTransitioning,
      swipeDisabled: this.isEditing || this.searchActive || this.searchTransitioning ||
        this.searchCollapseTransitioning || this.handSwitching || this.antiPeepBlur,
      onContextAction: (action: NotifyContextAction, target: NotifyContextTarget) => this.handleContextAction(action, target),
      isEditing: this.isEditing,
      selectedIds: this.selectedIds,
      expandedGroups: this.expandedGroups,
      groupCardHeights: this.groupCardHeights,
      groupTotals: this.groupTotals,
      selectedGroupCounts: this.selectedGroupCounts,
      selectedGroupCountsKnown: this.hasCurrentSelectedGroupCounts(),
      groupLoadingMore: this.groupLoadingMore,
      groupEnabled: this.groupEnabled,
      flatHasMore: !this.groupEnabled && this.totalCachedCount > this.messages.length,
      flatLoadingMore: this.flatLoadingMore,
      flatPageFailed: this.flatPageFailed,
      pageEntrance: this.flatPageEntrance,
      sandController: this.sandController,
      statusBarHeight: this.statusBarHeight,
      navBarHeight: this.navBarHeight,
      bottomSpacerHeight: this.contentBottomClearance(),
      topInset: this.getListTopInset(),
      listScroller: this.scroller,
      scrollToBottomSignal: this.scrollToBottomSignal,
      onListTopChange: (top: number) => {
        // 下拉刷新会暂时移动列表；只记录静止时的布局起点，避免占位随手势抖动。
        if (!this.refreshing && this.refreshState === RefreshStatus.Inactive && top !== this.listTop) {
          this.listTop = top;
        }
      },
      onListScroll: (scrollOffset: number, scrollState: ScrollState) =>
      this.handleListScroll(scrollOffset, scrollState),
      onListScrollStart: () => this.handleSearchScrollStart(),
      onListTouchDown: () => {
        this.bottomButtonUserTouchStarted = true;
      },
      onListScrollStop: () => this.handleSearchScrollStop(),
      onListReachStart: () => {
        this.finishSearchExpandAtTop();
        if (this.showScrollToBottom) {
          this.showScrollToBottom = false;
        }
        this.setServerErrorBannerCollapsed(false);
      },
      onListReachEnd: () => {
        this.updateSearchCollapsedFromOffset();
        if (this.showScrollToBottom) {
          this.showScrollToBottom = false;
        }
      },
      onAutoScrollEnd: () => {
        this.handleAutoScrollEnd();
      },
      onLoadMoreInGroup: (groupKey: string) => this.loadMoreInGroup(groupKey),
      onLoadMoreFlat: () => this.loadMoreFlat(),
      onToggleSelect: (id: string) => this.toggleSelect(id),
      onSetSelected: (id: string, selected: boolean) => this.setSelected(id, selected),
      onToggleGroupSelection: (messages: NotifyMessage[]) => this.toggleGroupSelection(messages),
      onSetGroupSelection: (messages: NotifyMessage[], selected: boolean) => this.setGroupSelection(messages, selected),
      onToggleGroupExpanded: (groupKey: string) => this.toggleGroupExpanded(groupKey),
      onOpenMessage: (message: NotifyMessage) => this.openMessageDetail(message),
      onOpenGroup: (section: NotifySection) => this.handleGroupHeaderClick(section),
      onHeightChange: (groupKey: string, height: number) => this.updateGroupCardHeight(groupKey, height),
      onDeleteOne: (message: NotifyMessage) => this.confirmDeleteOne(message),
      onSwipeDelete: (message: NotifyMessage) => this.runSwipeDelete(message),
      onOpenUrl: (url: string) => this.openUrl(url),
      onCopyCode: (code: string) => this.copyCode(code),
      onCopyUrl: (url: string) => this.copyUrl(url)
    });
  }

  // 多选模式底部操作栏（需要加在 Refresh 外面）
  @Builder
  editActionBar() {
    NotifyEditActionBar({
      selectedCount: this.selectedIds.length,
      allSelected: this.areAllVisibleMessagesSelected(),
      exporting: this.exportingSelected,
      navBarHeight: this.navBarHeight,
      bottomInset: this.statusBottomInset,
      compactLandscape: this.compactLandscapeDetailWidthVp > 0,
      onCancel: () => this.exitEditMode(),
      onToggleAll: () => this.toggleAllSelection(),
      onExport: () => this.handleExportSelected(),
      onDelete: () => this.handleDeleteSelected()
    });
  }

  /** 详情正文；沉浸/降级两种 MODAL 标题栏样式共用同一内容。 */
  @Builder
  detailContent() {
    NotifyMessageDetail({
      message: this.selectedMessage,
      useImmersiveMaterial: this.detailInlineMode ?
        shouldUseLoadedMaterialStyle(this.immersiveLightEnabled, this.immersiveMaterialLoaded) :
        hasSheetMaterial(this.immersiveLightEnabled, this.immersiveMaterialLoaded),
      inSheet: !this.detailInlineMode,
      // 内嵌详情会被首页底部导航遮挡；Sheet 浮在导航上层，只避让系统手势区。
      contentBottomInset: this.detailInlineMode ? this.statusBottomInset : this.navBarHeight,
      compactLandscape: this.compactLandscapeDetailWidthVp > 0,
      clipToBounds: this.useCompactFallbackDetailTitleBar(),
      detailScroller: this.detailScroller,
      selectionController: this.detailSelectionController,
      onOpenUrl: (url: string) => {
        this.openUrl(url);
      },
      onCopyCode: (code: string) => {
        this.copyCode(code);
      },
      onCopyUrl: (url: string) => {
        this.copyUrl(url);
      },
      onCopyText: (text: string, label: ResourceStr) => {
        this.copyText(text, label);
      },
      onCopyContent: (text: string) => {
        this.copyContent(text);
      },
      onDelete: () => {
        if (this.selectedMessage) {
          this.confirmDeleteOne(this.selectedMessage, true);
        }
      }
    });
  }

  /** 只拦截有文字选择时的系统返回，其它弹窗关闭操作沿用系统行为。 */
  private handleDetailDismiss(action: DismissSheetAction): void {
    if (action.reason === DismissReason.PRESS_BACK && this.detailSelectionController.clearSelection()) {
      return;
    }
    action.dismiss();
  }

  // ====== 各弹窗打开方法（复用组件，指定目标服务器） ======

  /**
   * 一多双栏/三栏形态的内嵌详情面板：固定宽贴右侧，左边主内容靠左占剩余宽度。
   * 标题栏避让状态栏并承载标题与关闭按钮，正文与 Sheet 形态共用 detailContent。
   */
  private inlineDetailPanelWidth(): Length {
    if (this.foldExpanded) {
      return '50%';
    }
    if (this.compactLandscapeDetailWidthVp > 0) {
      return this.compactLandscapeDetailWidthVp;
    }
    return '45%';
  }

  private inlineDetailPanelMaxWidth(): Length {
    return this.foldExpanded || this.compactLandscapeDetailWidthVp > 0 ? '100%' : DETAIL_INLINE_PANEL_MAX_WIDTH;
  }

  private useCompactFallbackDetailTitleBar(): boolean {
    return this.detailInlineMode && this.compactLandscapeDetailWidthVp > 0 &&
      !hasSheetMaterial(this.immersiveLightEnabled, this.immersiveMaterialLoaded);
  }

  private closeDetail(): void {
    this.detailSelectionController.clearSelection();
    this.showDetail = false;
  }

  @Builder
  compactFallbackDetailContent() {
    Column() {
      Row() {
        Text($r('app.string.notify_detail_title'))
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.color_text_primary'))
          .lineHeight(32)
          .halfLeading(true)
          .baselineOffset(-1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1);
        Row() {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(18)
            .fontColor([$r('app.color.color_text_primary')]);
        }
        .width(40)
        .height(40)
        .borderRadius(20)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .backgroundColor($r('app.color.color_bg_badge'))
        .onClick(() => this.closeDetail());
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: 8 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor($r('app.color.color_bg_surface_muted'));

      Column() {
        this.detailContent();
      }
      .width('100%')
      .layoutWeight(1)
      .clip(true);
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.color_bg_page'));
  }

  @Builder
  inlineDetailPanel() {
    Column() {
      // 沉浸路径沿用 HDS 材质标题栏；矮横屏降级路径使用可控间距的紧凑标题栏。
      if (this.useCompactFallbackDetailTitleBar()) {
        this.compactFallbackDetailContent();
      } else {
        this.detailBuilder();
      }
    }
    // 普通分栏取父级内容区 45%；手机矮横屏改按整块屏幕半宽，折叠展开仍保留父级对半布局。
    .width(this.inlineDetailPanelWidth())
    .constraintSize({ maxWidth: this.inlineDetailPanelMaxWidth() })
    .height('100%')
    .backgroundColor($r('app.color.color_bg_page'))
    .border({ width: { left: 1 }, color: { left: $r('app.color.color_border_subtle') } });
  }

  /** 两种首页布局共用详情 Sheet 配置，跨断点时保留已打开的通知。 */
  private detailSheetOptions(): SheetOptions {
    return withSheetAppearance({
      height: SheetSize.LARGE,
      preferType: SheetType.BOTTOM,
      showClose: false,
      enableFloatingDragBar: true,
      onWillDismiss: (action: DismissSheetAction) => this.handleDetailDismiss(action),
      onDisappear: () => {
        if (!this.detailInlineMode) {
          this.showDetail = false;
        }
      }
    }, this.immersiveLightEnabled, this.immersiveMaterialLoaded);
  }

  /** 详情标题栏绑定正文 List，跟随列表滚动呈现渐变模糊。 */
  @Builder
  detailBuilder() {
    HdsNavigation() {
      this.detailContent();
    }
    .titleBar(getSheetTitleBar($r('app.string.notify_detail_title'), () => {
      this.closeDetail();
    }, hasSheetMaterial(this.immersiveLightEnabled, this.immersiveMaterialLoaded), undefined, this.detailInlineMode))
    .hideBackButton(true)
    // Sheet 使用 MODAL；内嵌详情是并列窗格，改用 MINI 与首页一级标题保持同一高度和基线。
    .titleMode(this.detailInlineMode ? HdsNavigationTitleMode.MINI : HdsNavigationTitleMode.MODAL)
    .mode(NavigationMode.Stack)
    .bindToScrollable([this.detailScroller])
    .width('100%')
    .height('100%');
  }

  /**
   * 切换视图模式（全部 / 单服务器）。
   * 通过 ServerManager 统一管理，onChange 回调会处理列表刷新。
   */
  setViewAll(viewAll: boolean): void {
    ServerManager.getInstance().setViewAllMode(viewAll);
  }

  /**
   * 生成可操作的服务器同步失败文案。提示条本身可点击，此处显式说明后续动作，
   * 避免用户误以为缓存列表仍在展示时错误状态已经恢复。
   */
  private buildServerErrorBannerMessage(server: ServerEntry, error: string): string {
    const name: string = server.name || server.baseURL;
    const context = AppContextStore.getInstance().getContext();
    // Banner 需以原始 string 存入状态，动态部分用 %s 资源格式化还原
    return context ?
      context.resourceManager.getStringSync($r('app.string.notify_server_error_banner').id, name, error) :
      name + '：' + error;
  }

  /** 将资源还原为当前语言字符串，供拼接、存储等需要原始 string 的场合使用。 */
  private resourceText(res: Resource): string {
    const context = AppContextStore.getInstance().getContext();
    return context ? context.resourceManager.getStringSync(res.id) : '';
  }

  /** 带一个字符串格式化参数的资源文本还原，用于 %s 占位资源。 */
  private formatResourceText(res: Resource, arg: string): string {
    const context = AppContextStore.getInstance().getContext();
    return context ? context.resourceManager.getStringSync(res.id, arg) : '';
  }

  /**
   * 根据单服务器同步结果呈现错误：有缓存时保留可用列表并显示非阻塞提示，
   * 没有缓存时保留原有的全屏错误页，防止空页面掩盖同步失败原因。
   */
  private updateSingleServerErrorPresentation(server: ServerEntry): void {
    const error: string | undefined = this.syncErrors.get(server.id);
    if (!error) {
      this.errorMsg = '';
      this.serverErrorBanner = '';
      return;
    }
    if (this.messages.length > 0) {
      this.errorMsg = '';
      this.serverErrorBanner = this.buildServerErrorBannerMessage(server, error);
      return;
    }
    this.errorMsg = error;
    this.serverErrorBanner = '';
  }

  /** 同步 Banner 出现/消失时重置视觉状态，避免下一次错误沿用旧滚动位置。 */
  private onServerErrorBannerChanged(): void {
    if (this.serverErrorBanner.length === 0) {
      this.serverErrorBannerCollapsed = false;
      this.serverErrorBannerHeight = 0;
      return;
    }
    this.serverErrorBannerCollapsed = (this.getListYOffset() ?? 0) > 0;
  }

  /** 搜索结果在降级布局中从页面顶端绘制，首项按输入框实测底边避让。 */
  private getSearchPreviewTopInset(): number {
    if (shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
      return 16;
    }
    const searchBottom: number = this.fallbackSearchBarBottom >= 0 ? this.fallbackSearchBarBottom :
      this.statusBarHeight + 13 + SEARCH_BAR_HEIGHT;
    return Math.max(16, searchBottom + SEARCH_BAR_GAP);
  }

  /** 降级搜索态按搜索栏底边计算避让，避免继续沿用隐藏标题栏的高度。 */
  private getFallbackActiveSearchInset(contentTop: number = this.listTop): number {
    // 搜索态的普通标题栏不可见，优先使用搜索框实测底边；首次布局前使用相同的目标位置。
    const searchBottom: number = this.fallbackSearchBarBottom >= 0 ? this.fallbackSearchBarBottom :
      this.statusBarHeight + 13 + SEARCH_BAR_HEIGHT;
    return Math.max(0, searchBottom - Math.max(0, contentTop)) + SEARCH_BAR_GAP;
  }

  /** Banner 覆盖列表时，为首项和下拉刷新指示器预留实际遮挡高度。 */
  private getListTopInset(contentTop: number = this.listTop): number {
    const fallbackActiveSearch: boolean = this.searchActive &&
      !shouldUseSystemMaterialPath(this.immersiveLightEnabled);
    const titleInset: number = fallbackActiveSearch ? this.getFallbackActiveSearchInset(contentTop) :
      this.fallbackTitleBarBottom >= 0 && contentTop >= 0
      ? Math.max(0, this.fallbackTitleBarBottom - contentTop) : 0;
    // 矮横屏搜索入口固定为标题栏图标且不会在回顶时恢复长条，不再为隐藏入口保留整行高度。
    const searchInset: number = fallbackActiveSearch || this.isEditing ||
      shouldUseSystemMaterialPath(this.immersiveLightEnabled) || this.useCompactSearchEntry() ? 0 :
      SEARCH_BAR_GAP + SEARCH_BAR_HEIGHT + SEARCH_BAR_BOTTOM_GAP;
    if (this.serverErrorBanner.length === 0) {
      return titleInset + searchInset;
    }
    const compact: boolean = this.isServerErrorBannerCompact();
    const bannerHeight: number = compact ? 32 : Math.max(this.serverErrorBannerHeight, 44);
    return titleInset + searchInset + bannerHeight +
      (!shouldUseSystemMaterialPath(this.immersiveLightEnabled) && !this.isEditing ? SEARCH_BANNER_GAP : 0) +
      (compact ? COMPACT_BANNER_TOP_GAP : 0);
  }

  /** 以轻量动画切换 Banner 的完整提示与收缩胶囊形态。 */
  private setServerErrorBannerCollapsed(collapsed: boolean): void {
    if (this.serverErrorBannerCollapsed === collapsed) {
      return;
    }
    this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
      this.serverErrorBannerCollapsed = collapsed;
    });
  }

  // 找到第一个失败的服务器及其错误信息
  private findFirstErrorServer(): ServerErrorInfo | null {
    const list: ServerEntry[] = ServerManager.getInstance().getList();
    for (let i = 0; i < list.length; i++) {
      const err: string | undefined = this.syncErrors.get(list[i].id);
      if (err) {
        const info: ServerErrorInfo = { server: list[i], error: err };
        return info;
      }
    }
    return null;
  }

  // 根据错误类型直接弹对应修复弹窗
  private openFixDialogForFirstError(): void {
    const found: ServerErrorInfo | null = this.findFirstErrorServer();
    if (!found) {
      return;
    }
    const server: ServerEntry = found.server;
    const error: string = found.error;

    if (error.includes('Token')) {
      this.openClientTokenDialogFor(server);
    } else if (error.includes('设备')) {
      this.openKeyDialogFor(server);
    } else {
      this.openActionMenuFor(server);
    }
  }

  private openClientTokenDialogFor(server: ServerEntry): void {
    try {
      // 背板与「服务器操作」「切换通知服务」弹窗统一：API 26+ 且开关开启即传 THICK 材质，
      // 不以设备 supported 结果拦截，材质分支透明；旧系统或开关关闭走系统容器轻量模糊。
      const dialogMaterial = getDialogMaterial(this.immersiveLightEnabled);
      this.fixClientTokenController = new CustomDialogController({
        builder: ClientTokenDialog({
          getInitToken: (): string => server.clientToken,
          saveToken: async (token: string): Promise<boolean> => {
            await ServerManager.getInstance().updateServerClientToken(null, server.id, token);
            return true;
          },
          onSaved: (): void => {
            this.loadMessages();
          },
        }),
        alignment: DialogAlignment.Center,
        autoCancel: true,
        offset: { dx: 0, dy: 0 },
        cornerRadius: 14,
        systemMaterial: dialogMaterial,
        backgroundColor: dialogMaterial ? Color.Transparent : undefined,
        backgroundBlurStyle: dialogMaterial ? undefined : BlurStyle.COMPONENT_ULTRA_THIN,
      });
      this.fixClientTokenController.open();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'client token dialog open 失败');
    }
  }

  private openKeyDialogFor(server: ServerEntry): void {
    try {
      // 背板与「服务器操作」「切换通知服务」弹窗统一：API 26+ 且开关开启即传 THICK 材质，
      // 不以设备 supported 结果拦截，材质分支透明；旧系统或开关关闭走系统容器轻量模糊。
      const dialogMaterial = getDialogMaterial(this.immersiveLightEnabled);
      this.fixKeyController = new CustomDialogController({
        builder: ServerKeyDialog({
          getCurrentKey: (): string => server.deviceKey,
          onConfirm: (inputKey: string): void => {
            this.handleResetKeyFor(server, inputKey);
          },
        }),
        alignment: DialogAlignment.Center,
        autoCancel: true,
        offset: { dx: 0, dy: 0 },
        cornerRadius: 14,
        systemMaterial: dialogMaterial,
        backgroundColor: dialogMaterial ? Color.Transparent : undefined,
        backgroundBlurStyle: dialogMaterial ? undefined : BlurStyle.COMPONENT_ULTRA_THIN,
      });
      this.fixKeyController.open();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'key dialog open 失败');
    }
  }

  private async handleResetKeyFor(server: ServerEntry, inputKey: string): Promise<void> {
    const key: string | null = await DeviceRegisterService.getInstance()
      .syncKeyForServer(null, server.id, server.baseURL, inputKey.length > 0 ? inputKey : '');
    if (key && key.length > 0) {
      showToast(this.getUIContext(), inputKey.length > 0 ? $r('app.string.notify_key_restored') :
        $r('app.string.notify_key_reset'));
      this.loadMessages();
    } else {
      showToast(this.getUIContext(), $r('app.string.notify_operation_failed'));
    }
  }

  private openActionMenuFor(server: ServerEntry): void {
    try {
      // 与 Sheet 一致：API 26+ 且用户开启时传材质，不以设备 supported 结果拦截。
      const dialogMaterial = getDialogMaterial(this.immersiveLightEnabled);
      const host: string = extractHost(server.baseURL);
      const name: string = server.name.trim();
      this.fixActionMenuController = new CustomDialogController({
        builder: ServerActionMenuDialog({
          serverLabel: name.length > 0 && name !== host ? `${name} · ${host}` : host,
          onCopy: () => {
            this.handleCopyServer(server);
          },
          onResetKey: () => {
            this.openKeyDialogFor(server);
          },
          onClientToken: () => {
            this.openClientTokenDialogFor(server);
          },
          onEncryption: () => {
            this.openEncryptionDialogFor(server);
          },
          onRename: () => {
            this.openRenameDialogFor(server);
          },
          onDelete: () => {
            this.confirmDeleteServer(server);
          },
        }),
        alignment: DialogAlignment.Center,
        autoCancel: true,
        offset: { dx: 0, dy: 0 },
        cornerRadius: 14,
        systemMaterial: dialogMaterial,
        backgroundColor: dialogMaterial ? Color.Transparent : undefined,
        backgroundBlurStyle: dialogMaterial ? undefined : BlurStyle.COMPONENT_ULTRA_THIN,
      });
      this.fixActionMenuController.open();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'action menu open 失败');
    }
  }

  private findConfiguredServer(id: string): ServerEntry | null {
    const server: ServerEntry | undefined = ServerManager.getInstance().getList()
      .find((item: ServerEntry) => item.id === id);
    return server ?? null;
  }

  private async openEncryptionDialogFor(server: ServerEntry): Promise<void> {
    const target: ServerEntry | null = this.findConfiguredServer(server.id);
    if (!target) {
      showToast(this.getUIContext(), $r('app.string.notify_server_info_missing'));
      return;
    }
    try {
      const dialogMaterial = getDialogMaterial(this.immersiveLightEnabled);
      this.fixEncryptionController = new CustomDialogController({
        builder: DecryptionSettingsDialog({
          serverLabel: target.name || target.baseURL,
          loadConfig: (): Promise<EncryptionConfig> => EncryptionConfigService.get(null, target.id),
          onSave: (config: EncryptionConfig): Promise<boolean> => this.saveEncryptionFor(target.id, config),
          onClear: (): Promise<boolean> => this.clearEncryptionFor(target.id),
        }),
        alignment: DialogAlignment.Center,
        autoCancel: true,
        offset: { dx: 0, dy: 0 },
        cornerRadius: 14,
        systemMaterial: dialogMaterial,
        backgroundColor: dialogMaterial ? Color.Transparent : undefined,
        backgroundBlurStyle: dialogMaterial ? undefined : BlurStyle.COMPONENT_ULTRA_THIN,
      });
      this.fixEncryptionController.open();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'encryption dialog open 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      showToast(this.getUIContext(), $r('app.string.notify_dialog_open_failed'));
    }
  }

  private async saveEncryptionFor(serverId: string, config: EncryptionConfig): Promise<boolean> {
    const server: ServerEntry | null = this.findConfiguredServer(serverId);
    if (!server) {
      showToast(this.getUIContext(), $r('app.string.notify_server_info_missing'));
      return false;
    }
    config.deviceKey = server.deviceKey;
    try {
      const ok: boolean = await EncryptionConfigService.save(null, serverId, config);
      if (ok) {
        try {
          await NotifyMessageService.getInstance().redecryptCachedMessages(server);
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'redecrypt cached messages 失败：%{public}s',
            err instanceof Error ? err.message : String(err));
        }
        try {
          NotifySyncService.getInstance().retryServer(serverId);
          this.loadMessages();
        } catch (err) {
          hilog.warn(DOMAIN, TAG, '保存后刷新通知失败：%{public}s',
            err instanceof Error ? err.message : String(err));
        }
      }
      showToast(this.getUIContext(), ok ? $r('app.string.notify_decryption_saved') :
        $r('app.string.notify_save_failed'));
      return ok;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'save encryption 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      showToast(this.getUIContext(), $r('app.string.notify_save_failed'));
      return false;
    }
  }

  private async clearEncryptionFor(serverId: string): Promise<boolean> {
    const server: ServerEntry | null = this.findConfiguredServer(serverId);
    if (!server) {
      showToast(this.getUIContext(), $r('app.string.notify_server_info_missing'));
      return false;
    }
    try {
      const ok: boolean = await EncryptionConfigService.remove(null, serverId);
      if (ok) {
        try {
          await NotifyMessageService.getInstance().redecryptCachedMessages(server);
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'redecrypt cached messages 失败：%{public}s',
            err instanceof Error ? err.message : String(err));
        }
        try {
          NotifySyncService.getInstance().retryServer(serverId);
          this.loadMessages();
        } catch (err) {
          hilog.warn(DOMAIN, TAG, '清除后刷新通知失败：%{public}s',
            err instanceof Error ? err.message : String(err));
        }
      }
      showToast(this.getUIContext(), ok ? $r('app.string.notify_decryption_cleared') :
        $r('app.string.notify_clear_failed'));
      return ok;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'clear encryption 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      showToast(this.getUIContext(), $r('app.string.notify_clear_failed'));
      return false;
    }
  }

  private openRenameDialogFor(server: ServerEntry): void {
    const target: ServerEntry | null = this.findConfiguredServer(server.id);
    if (!target) {
      showToast(this.getUIContext(), $r('app.string.notify_server_info_missing'));
      return;
    }
    try {
      // 背板与「服务器操作」「切换通知服务」弹窗统一：API 26+ 且开关开启即传 THICK 材质，
      // 不以设备 supported 结果拦截，材质分支透明；旧系统或开关关闭走系统容器轻量模糊。
      const dialogMaterial = getDialogMaterial(this.immersiveLightEnabled);
      this.fixRenameController = new CustomDialogController({
        builder: ServerRenameDialog({
          getInitName: (): string => this.findConfiguredServer(server.id)?.name ?? '',
          serverDomain: extractHost(target.baseURL),
          onConfirm: (name: string): void => {
            this.renameServerFor(server.id, name);
          },
        }),
        alignment: DialogAlignment.Center,
        autoCancel: true,
        offset: { dx: 0, dy: 0 },
        cornerRadius: 14,
        systemMaterial: dialogMaterial,
        backgroundColor: dialogMaterial ? Color.Transparent : undefined,
        backgroundBlurStyle: dialogMaterial ? undefined : BlurStyle.COMPONENT_ULTRA_THIN,
      });
      this.fixRenameController.open();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'rename dialog open 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      showToast(this.getUIContext(), $r('app.string.notify_dialog_open_failed'));
    }
  }

  private async renameServerFor(serverId: string, name: string): Promise<void> {
    if (!this.findConfiguredServer(serverId)) {
      showToast(this.getUIContext(), $r('app.string.notify_server_info_missing'));
      return;
    }
    try {
      const ok: boolean = await ServerManager.getInstance().renameServer(null, serverId, name);
      showToast(this.getUIContext(), ok ? $r('app.string.notify_renamed') : $r('app.string.notify_rename_failed'));
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'rename server 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      showToast(this.getUIContext(), $r('app.string.notify_rename_failed'));
    }
  }

  private async confirmDeleteServer(server: ServerEntry): Promise<void> {
    const manager: ServerManager = ServerManager.getInstance();
    if (!this.findConfiguredServer(server.id)) {
      showToast(this.getUIContext(), $r('app.string.notify_server_info_missing'));
      return;
    }
    if (manager.getList().length <= 1) {
      showToast(this.getUIContext(), $r('app.string.notify_keep_one_server'));
      return;
    }
    try {
      if (!await this.confirmDanger($r('app.string.notify_delete_server_title'),
        $r('app.string.notify_delete_server_message', server.name || server.baseURL),
        $r('app.string.common_confirm'))) {
        return;
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'delete server dialog 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      return;
    }
    try {
      const ok: boolean = await manager.deleteServer(null, server.id);
      if (ok) {
        try {
          await EncryptionConfigService.remove(null, server.id);
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'delete server encryption config 失败：%{public}s',
            err instanceof Error ? err.message : String(err));
        }
      }
      showToast(this.getUIContext(), ok ? $r('app.string.notify_deleted') :
        $r('app.string.notify_delete_failed'), ok ? 1200 : undefined);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'delete server 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      showToast(this.getUIContext(), $r('app.string.notify_delete_failed'));
    }
  }

  private async handleCopyServer(server: ServerEntry): Promise<void> {
    let key: string = server.deviceKey;
    if (!key || key.length === 0) {
      const fresh: string | null = await DeviceRegisterService.getInstance()
        .syncKeyForServer(null, server.id, server.baseURL, '');
      key = fresh && fresh.length > 0 ? fresh : '';
    }
    if (!key || key.length === 0) {
      showToast(this.getUIContext(), $r('app.string.notify_key_missing'));
      return;
    }
    const text: string = `${server.baseURL}/${key}`;
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const sys: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      await sys.setData(data);
      showToast(this.getUIContext(), $r('app.string.notify_copied_addr_key'), 1200);
    } catch (err) {
      showToast(this.getUIContext(), $r('app.string.notify_copy_failed'));
    }
  }

  /** 大批量历史迁移时给出已处理数量，不宣称总数或删除成功数。 */
  @Builder
  private syncProgressView() {
    Text(this.syncProgressText.length > 0 ? this.syncProgressText : this.syncFeedbackText)
      .fontSize(12)
      .fontColor($r('app.color.color_text_secondary'))
      .padding({
        left: 16,
        right: 16,
        top: 6,
        bottom: 6
      })
      .width('100%');
  }

  /** 所有无消息状态使用同一段可见高度，避开标题覆盖和底部导航。 */
  @Builder
  private notifyStatus(mode: string) {
    NotifyContentState({
      mode: mode,
      errorMsg: this.errorMsg,
      topInset: this.getListTopInset(this.statusViewportTop),
      bottomInset: this.statusBottomInset,
      onRetry: () => this.loadMessages(true)
    });
  }

  /** 通知列表与下拉刷新的公共内容层；由外层决定 Banner 是流式还是固定展示。 */
  @Builder
  private refreshListContent() {
    Refresh({ refreshing: this.refreshing, builder: this.refreshHeaderBuilder() }) {
      if (this.needGuideToConfig()) {
        this.notifyStatus('guide');
      } else if (this.loading && this.messages.length === 0) {
        this.notifyStatus('loading');
      } else if (this.errorMsg.length > 0 && this.messages.length === 0) {
        this.notifyStatus('error');
      } else if (this.syncing && this.messages.length === 0) {
        this.notifyStatus('connecting');
      } else if (this.messages.length === 0) {
        this.notifyStatus('empty');
      } else {
        this.listView();
      }
    }
    .clip(false)
    .width('100%')
    .layoutWeight(1)
    .onAreaChange((_old: Area, area: Area) => {
      const top = area.globalPosition.y as number;
      if (top !== this.statusViewportTop) {
        this.statusViewportTop = top;
      }
    })
    .onStateChange((state: RefreshStatus) => {
      // 同步刷新状态给自定义指示器，控制其显隐。
      this.refreshState = state === RefreshStatus.Done ? RefreshStatus.Inactive : state;
    })
    .onRefreshing(() => {
      this.refreshing = true;
      this.loadMessages(true);
    });
  }

  /**
   * 跟随握姿的分组模式切换按钮：
   * - 当前分组模式：显示 group_expand 图标，点击切为平铺
   * - 当前平铺模式：显示 group_collapse 图标，点击切为分组
   */
  @Builder
  private groupModeToggleFab() {
    Toggle({ type: ToggleType.Button, isOn: this.groupEnabled }) {
      Row() {
        Image(this.groupEnabled ? $r('app.media.group_expand') : $r('app.media.group_collapse'))
          .width(20)
          .height(20)
          .objectFit(ImageFit.Contain)
          .fillColor($r('app.color.color_text_primary'))
          .draggable(false);
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center);
    }
    .width(44)
    .height(44)
    .borderRadius(22)
    .selectedColor(Color.Transparent)
    .attributeModifier(IMMERSIVE_GROUP_TOGGLE_MODIFIER)
    // 分组切换固定在上方，与下方 44vp 的跳底按钮间隔 12vp；跳底隐藏时也不移动。
    .margin({ left: this.holdingLeft ? 16 : 0, right: this.holdingLeft ? 0 : 16,
      bottom: this.contentBottomClearance() + 44 + 12 })
    .opacity(this.handOpacity)
    .translate({ x: (this.holdingLeft ? -64 : 64) * (1 - this.handOpacity) })
    .hitTestBehavior(this.handSwitching ? HitTestMode.None : HitTestMode.Default)
    .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ x: this.holdingLeft ? -64 : 64 }))
      .animation({ duration: 220, curve: Curve.EaseOut }))
    .onChange((isOn: boolean) => {
      if (this.groupEnabled === isOn || this.groupSwitchTimer >= 0) {
        return;
      }
      this.groupSwitchTimer = setTimeout(() => {
        this.groupSwitchTimer = -1;
        if (this.groupEnabled !== isOn) {
          this.toggleGroupEnabled();
        }
      }, 0);
    });
  }

  /**
   * 跟随握姿的「跳到底部」浮动按钮：位于分组模式按钮下方，使用 select_more（向下箭头）图标。
   * 触发条件：上滑离开首屏时出现；下滑或回到首屏时隐藏。
   * 通过 if 条件渲染 + transition 实现淡入淡出 + 轻微上移的丝滑过渡。
   */
  @Builder
  private scrollToBottomFab() {
    Toggle({ type: ToggleType.Button, isOn: false }) {
      Row() {
        Image($r('app.media.select_more'))
          .width(20)
          .height(20)
          .objectFit(ImageFit.Contain)
          .fillColor($r('app.color.color_text_primary'))
          .draggable(false);
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center);
    }
    .width(44)
    .height(44)
    .borderRadius(22)
    .selectedColor(Color.Transparent)
    .attributeModifier(IMMERSIVE_GROUP_TOGGLE_MODIFIER)
    // 普通与搜索列表均使用下方固定位置，不随分组按钮显隐而移动。
    .margin({ left: this.holdingLeft ? 16 : 0, right: this.holdingLeft ? 0 : 16,
      bottom: this.contentBottomClearance() })
    .opacity(this.handOpacity)
    // 握姿换侧仍由 handOpacity 驱动横向退出/进入，与滚动显隐的纵向过渡独立。
    .translate({ x: (this.holdingLeft ? -64 : 64) * (1 - this.handOpacity) })
    .hitTestBehavior(this.handSwitching ? HitTestMode.None : HitTestMode.Default)
    .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 16 }))
      .animation({ duration: 220, curve: Curve.EaseOut }))
    .onChange((isOn: boolean) => {
      if (!isOn || this.isCurrentListAutoScrolling() || this.scrollToBottomTimer >= 0) {
        return;
      }
      this.scrollToBottomTimer = setTimeout(() => {
        this.scrollToBottomTimer = -1;
        if (this.shouldShowScrollToBottom() && !this.isCurrentListAutoScrolling()) {
          this.scrollToBottom();
        }
      }, 0);
    });
  }

  /**
   * 处理列表滚动事件，控制「跳到底部」按钮显隐。
   * - scrollOffset > 0：列表向上滚动（手指上滑），离开首屏后显示按钮；
   * - scrollOffset < 0：列表向下滚动（手指下滑），隐藏按钮；
   * - 在首屏（yOffset <= 0）或已到达底部：隐藏按钮。
   * 忽略 Idle 状态，避免静止时重复触发。
   * 「跳到底部」程序滚动期间整体屏蔽，否则动画产生的正向滚动会让按钮中途重现闪烁。
   */
  private handleListScroll(scrollOffset: number, scrollState: ScrollState): void {
    if (this.isSearchPreviewVisible()) {
      return;
    }
    if (scrollOffset < -0.5) {
      this.searchMovingTowardTop = true;
    } else if (scrollOffset > 0.5) {
      this.searchMovingTowardTop = false;
    }
    this.updateSearchCollapsedFromOffset();
    if (this.isAutoScrolling || scrollState === ScrollState.Idle) {
      return;
    }
    const offset = this.getListYOffset();
    if (offset === undefined) {
      return;
    }
    // 分页追加后，继续向旧消息方向滚动也会离开原来的底部；不能只允许反向滚动解除屏蔽。
    // 仍要求真实触摸、有效位移且已离开当前底部，避免自动贴底后的回弹重新显示按钮。
    const atEnd: boolean = this.scroller.isAtEnd();
    if (this.suppressBottomButtonUntilUserScroll && this.bottomButtonUserTouchStarted &&
      !atEnd && Math.abs(scrollOffset) > 0.5) {
      this.suppressBottomButtonUntilUserScroll = false;
      this.bottomButtonUserTouchStarted = false;
    }
    const atTop: boolean = offset <= 0;
    if (atTop) {
      if (this.showScrollToBottom) {
        this.showScrollToBottom = false;
      }
      this.setServerErrorBannerCollapsed(false);
      return;
    }
    if (atEnd) {
      if (this.showScrollToBottom) {
        this.showScrollToBottom = false;
      }
      return;
    }
    if (this.suppressBottomButtonUntilUserScroll) {
      return;
    }
    if (scrollOffset > 0) {
      this.setServerErrorBannerCollapsed(true);
      // 上滑离开首屏，显示
      if (!this.showScrollToBottom) {
        this.showScrollToBottom = true;
      }
    } else if (scrollOffset < 0) {
      // 下滑，隐藏
      if (this.showScrollToBottom) {
        this.showScrollToBottom = false;
      }
    }
  }

  /** 列表重建期间 Scroller 可能暂时解绑，此时 currentOffset() 没有返回值。 */
  private getListYOffset(): number | undefined {
    return this.scroller.currentOffset()?.yOffset;
  }

  /** 滚动偏移驱动回顶展开；离顶收缩仍沿用原动画。 */
  private updateSearchCollapsedFromOffset(): void {
    if (this.searchActive || this.isEditing || this.searchTransitioning ||
      this.searchCollapseTransitioning || this.messages.length === 0) {
      return;
    }
    // 矮横屏固定使用标题栏搜索图标，滚动回顶也不生成半途搜索胶囊。
    if (this.useCompactSearchEntry()) {
      this.searchCollapsed = true;
      this.searchCollapseProgress = 1;
      this.searchCollapseTransitionVisible = false;
      return;
    }
    const currentOffset = this.getListYOffset();
    if (currentOffset === undefined) {
      return;
    }
    const offset: number = Math.max(0, currentOffset);
    if (this.searchCollapsed && offset <= SEARCH_EXPAND_OFFSET) {
      this.finishSearchExpandAtTop();
      return;
    }
    // 短列表触底时可能仍在回顶插值区间；回弹不能让搜索入口停在半展开状态。
    // 必须实际离顶，避免不足一屏时首次触底回调把完整搜索栏收起。
    if (offset > SEARCH_EXPAND_OFFSET && offset < SEARCH_EXPAND_RANGE && this.scroller.isAtEnd()) {
      this.searchMovingTowardTop = false;
      this.setSearchCollapsed(true);
      return;
    }
    if (this.searchCollapsed && (this.searchMovingTowardTop || this.searchCollapseTransitionVisible) &&
      offset < SEARCH_EXPAND_RANGE) {
      const ratio: number = offset / SEARCH_EXPAND_RANGE;
      // 平滑插值避免进入/离开采样区间时速度突变；不启动额外的定时动画。
      const progress: number = ratio * ratio * (3 - 2 * ratio);
      if (!this.searchCollapseTransitionVisible) {
        this.searchCollapseTransitionVisible = true;
      }
      this.searchCollapseProgress = progress;
      return;
    }
    if (this.searchCollapsed && this.searchCollapseTransitionVisible) {
      this.searchCollapseTransitionVisible = false;
      this.searchCollapseProgress = 1;
    }
    if (!this.searchCollapsed && offset >= SEARCH_COLLAPSE_OFFSET) {
      this.setSearchCollapsed(true);
    }
  }

  /** 系统回顶与手势滚动共用实际偏移采样，不再按事件来源猜测动画时序。 */
  private handleSearchScrollStart(): void {
    this.startSearchScrollSampling();
  }

  /** 滚动停止后复核真实底部；普通半途位置继续保留滚动过渡。 */
  private handleSearchScrollStop(): void {
    this.stopSearchScrollSampling();
    this.updateSearchCollapsedFromOffset();
  }

  /** 从 List 的滚动开始事件持续采样；系统回顶缺少逐帧回调时也能在到顶前展开。 */
  private startSearchScrollSampling(): void {
    if (this.searchScrollSampleTimer >= 0 || this.searchActive || this.isEditing ||
      this.searchTransitioning || this.searchCollapseTransitioning ||
      this.messages.length === 0) {
      return;
    }
    const initialOffset = this.getListYOffset();
    if (initialOffset === undefined) {
      return;
    }
    this.searchScrollLastOffset = initialOffset;
    this.searchScrollIdleSamples = 0;
    this.searchScrollSampleTimer = setInterval(() => {
      const offset = this.getListYOffset();
      if (offset === undefined || this.searchActive || this.isEditing || this.messages.length === 0) {
        this.stopSearchScrollSampling();
        return;
      }
      if (offset < this.searchScrollLastOffset - 0.5) {
        this.searchMovingTowardTop = true;
      } else if (offset > this.searchScrollLastOffset + 0.5) {
        this.searchMovingTowardTop = false;
      }
      this.updateSearchCollapsedFromOffset();
      // onScrollIndex 也可能由数据更新触发；长时间无位移时释放兜底采样器。
      this.searchScrollIdleSamples = Math.abs(offset - this.searchScrollLastOffset) < 0.5 ?
        this.searchScrollIdleSamples + 1 : 0;
      this.searchScrollLastOffset = offset;
      if (offset <= SEARCH_EXPAND_OFFSET || this.searchScrollIdleSamples >= 120) {
        this.stopSearchScrollSampling();
      }
    }, SEARCH_SCROLL_SAMPLE_MS);
  }

  /** 停止采样；只有真正到顶才交接完整搜索栏，半途保留过渡胶囊。 */
  private stopSearchScrollSampling(): void {
    if (this.searchScrollSampleTimer >= 0) {
      clearInterval(this.searchScrollSampleTimer);
      this.searchScrollSampleTimer = -1;
    }
    const offset = this.getListYOffset();
    if (offset !== undefined && offset <= SEARCH_EXPAND_OFFSET) {
      this.finishSearchExpandAtTop();
    }
    this.searchMovingTowardTop = false;
  }

  /** 到顶时直接完成临时胶囊与 HDS 搜索栏的交接，不再额外播放 240ms 展开。 */
  private finishSearchExpandAtTop(): void {
    if (!this.searchCollapsed || this.searchActive || this.isEditing || this.searchTransitioning ||
      this.searchCollapseTransitioning) {
      return;
    }
    // 矮横屏不因回到列表顶部恢复长搜索条，始终保持图标入口以保留正文高度。
    if (this.useCompactSearchEntry()) {
      this.searchCollapseProgress = 1;
      this.searchCollapseTransitionVisible = false;
      return;
    }
    this.searchCollapseProgress = 0;
    this.searchMovingTowardTop = false;
    this.searchCollapsed = false;
    this.searchCollapseTransitionVisible = false;
  }

  /** 离顶收缩动画；短列表触底从当前胶囊进度续接，回顶仍由滚动位置连续驱动。 */
  private setSearchCollapsed(collapsed: boolean): void {
    // 矮横屏不收发滚动过渡；无论列表位置如何都保持图标入口。
    if (this.useCompactSearchEntry()) {
      this.searchCollapsed = true;
      this.searchCollapseProgress = 1;
      this.searchCollapseTransitionVisible = false;
      this.searchCollapseTransitioning = false;
      return;
    }
    const resumeCollapse: boolean = collapsed && this.searchCollapsed &&
      this.searchCollapseTransitionVisible && this.searchCollapseProgress < 1;
    if ((this.searchCollapsed === collapsed && !resumeCollapse) || this.searchActive || this.isEditing ||
      this.searchCollapseTransitioning) {
      return;
    }
    this.searchCollapseTransitioning = true;
    if (!resumeCollapse) {
      this.searchCollapseProgress = collapsed ? 0 : 1;
    }
    this.searchCollapseTransitionVisible = true;
    this.getUIContext().animateTo({ duration: SEARCH_TRANSITION_DURATION, curve: Curve.EaseInOut }, () => {
      this.searchCollapseProgress = collapsed ? 1 : 0;
    });
    setTimeout(() => {
      this.searchCollapsed = collapsed;
      // 收缩动画改变标题栏高度产生的偏移不能被误判成用户正在回顶。
      if (collapsed) {
        this.searchMovingTowardTop = false;
      }
      this.searchCollapseTransitionVisible = false;
      this.searchCollapseTransitioning = false;
      this.applyHoldingHandSide();
      this.updateSearchCollapsedFromOffset();
      if (this.pendingSearchAfterCollapse) {
        this.pendingSearchAfterCollapse = false;
        this.enterSearch();
      }
    }, SEARCH_TRANSITION_DURATION);
  }

  /**
   * 点击「跳到底部」按钮：隐藏按钮并置位自动滚动标记，通过信号交给列表执行两段式定位：
   * 短距离直接 smooth 滚动到末项；长距离先无动画瞬跳到末段附近，再短程 smooth 收尾。
   * 滚动结束（onScrollStop）后列表回调 onAutoScrollEnd 解除屏蔽。
   */
  private scrollToBottom(): void {
    if (this.isSearchPreviewVisible()) {
      this.scrollSearchToBottom();
      return;
    }
    this.showScrollToBottom = false;
    this.suppressBottomButtonUntilUserScroll = true;
    this.bottomButtonUserTouchStarted = false;
    this.isAutoScrolling = true;
    this.scrollToBottomSignal++;
  }

  /** 空关键词的平铺模式仍展示原列表；分组预览及有关键词的结果使用独立搜索层。 */
  private isSearchPreviewVisible(): boolean {
    return this.searchActive && (this.groupEnabled || this.searchQuery.trim().length > 0);
  }

  /** 搜索预览和命中结果共用按钮，空结果不沿用底层普通列表的按钮。 */
  private shouldShowScrollToBottom(): boolean {
    if (this.isEditing) {
      return false;
    }
    return this.isSearchPreviewVisible()
      ? this.showSearchScrollToBottom && this.getSearchMessageCount() > 0
      : this.showScrollToBottom && this.messages.length > 0;
  }

  /** 只检查当前可见列表的自动滚动，另一层的历史状态不拦截点击。 */
  private isCurrentListAutoScrolling(): boolean {
    return this.isSearchPreviewVisible() ? this.searchAutoScrollTarget >= 0 : this.isAutoScrolling;
  }

  /** 空词预览和关键词结果都由独立分页持有，只统计当前已加载的搜索层消息。 */
  private getSearchMessageCount(): number {
    return this.searchResults.length;
  }

  /** 搜索按钮沿用普通列表的方向规则，并允许分页后继续正向滚动解除贴底屏蔽。 */
  private handleSearchResultScroll(scrollOffset: number, scrollState: ScrollState): void {
    if (!this.isSearchPreviewVisible() || this.searchAutoScrollTarget >= 0 || scrollState === ScrollState.Idle) {
      return;
    }
    const offset: number | undefined = this.searchScroller.currentOffset()?.yOffset;
    if (offset === undefined) {
      return;
    }
    const atEnd: boolean = this.searchScroller.isAtEnd();
    if (this.suppressSearchBottomUntilUserScroll && this.searchBottomUserTouchStarted &&
      !atEnd && Math.abs(scrollOffset) > 0.5) {
      this.suppressSearchBottomUntilUserScroll = false;
      this.searchBottomUserTouchStarted = false;
    }
    if (offset <= 0 || atEnd) {
      this.showSearchScrollToBottom = false;
      return;
    }
    if (!this.suppressSearchBottomUntilUserScroll) {
      if (scrollOffset > 0) {
        this.showSearchScrollToBottom = true;
      } else if (scrollOffset < 0) {
        this.showSearchScrollToBottom = false;
      }
    }
  }

  /** 定位搜索 List 的底部占位项；空词与关键词列表均含一项顶部占位和分页提示。 */
  private scrollSearchToBottom(): void {
    const count: number = this.getSearchMessageCount();
    if (!this.searchPreviewMounted || count === 0) {
      return;
    }
    this.showSearchScrollToBottom = false;
    this.suppressSearchBottomUntilUserScroll = true;
    this.searchBottomUserTouchStarted = false;
    this.searchAutoScrollTarget = count + 2;
    // 无位移或布局中断时 stop 可能不触发；超时仅收尾状态，不再发起新的滚动。
    this.searchAutoScrollTimeout = setTimeout(() => this.finishSearchAutoScroll(), 1200);
    if (this.searchAutoScrollTarget - this.searchVisibleEndIndex <= SEARCH_BOTTOM_SMOOTH_RANGE) {
      this.startSearchBottomSmoothing();
    } else {
      this.searchScroller.scrollToIndex(this.searchAutoScrollTarget - SEARCH_BOTTOM_SMOOTH_RANGE,
        false, ScrollAlign.END);
    }
  }

  /** 长距离瞬跳到位后只平滑滚动末段，最后按底部占位项精确对齐。 */
  private startSearchBottomSmoothing(): void {
    this.searchAutoScrollSmoothing = true;
    this.searchScroller.scrollToIndex(this.searchAutoScrollTarget, true, ScrollAlign.END);
  }

  /** 用户触摸、结果变化或动画结束时，释放搜索自动滚动状态与兜底定时器。 */
  private finishSearchAutoScroll(): void {
    this.searchAutoScrollTarget = -1;
    this.searchAutoScrollSmoothing = false;
    if (this.searchAutoScrollTimeout >= 0) {
      clearTimeout(this.searchAutoScrollTimeout);
      this.searchAutoScrollTimeout = -1;
    }
  }

  /** 更换搜索内容或退出时清理旧按钮状态，防止旧回调滚动新结果或底层列表。 */
  private resetSearchBottomButton(): void {
    this.finishSearchAutoScroll();
    this.showSearchScrollToBottom = false;
    this.searchVisibleEndIndex = 0;
    this.suppressSearchBottomUntilUserScroll = false;
    this.searchBottomUserTouchStarted = false;
    if (this.scrollToBottomTimer >= 0) {
      clearTimeout(this.scrollToBottomTimer);
      this.scrollToBottomTimer = -1;
    }
  }

  /** 列表自动定位滚动结束（或用户手指滚动停止）回调：解除自动滚动屏蔽。 */
  private handleAutoScrollEnd(): void {
    this.isAutoScrolling = false;
  }

  /** 原生菜单已完全收起后执行；按来源和 ID 查库，避免通知过期或删除后仍操作旧快照。 */
  private async handleContextAction(action: NotifyContextAction, target: NotifyContextTarget): Promise<void> {
    if (!this.canRunContextAction() || this.isEditing ||
      this.getVisibleHistoryKeys().indexOf(target.message.deviceKey) < 0) return;
    this.cancelContextSelection();
    const generation: number = this.contextActionGeneration;
    const scope: string = this.getVisibleHistoryKeys().join('|');
    const message: NotifyMessage | null =
      await MessageCacheStore.loadByDeviceAndId(target.message.deviceKey, target.message.id);
    if (generation !== this.contextActionGeneration || !this.canRunContextAction() ||
      this.isEditing || scope !== this.getVisibleHistoryKeys().join('|')) return;
    if (!message || message.isExpired()) {
      showToast(this.getUIContext(), $r('app.string.notify_expired_or_deleted'));
      return;
    }
    if (target.grouped) {
      // 折叠分组只交付分组操作，不能悄悄降级成最新单条通知操作。
      if (!this.groupEnabled || message.group !== target.groupKey) return;
      const section: NotifySection = { key: target.groupKey, groupKey: target.groupKey,
        grouped: true, messages: [message], total: this.groupTotals.get(target.groupKey) ?? target.groupTotal };
      if (action === NotifyContextAction.ExpandGroup) {
        if (!this.isGroupExpanded(target.groupKey)) this.toggleGroupExpanded(target.groupKey);
      } else if (action === NotifyContextAction.SelectGroup) {
        // 与多选栏一致，分组身份只属于查询发起时的同步版本。
        const revision: number = this.syncRevision;
        let ids: string[] | null = null;
        try {
          ids = await MessageCacheStore.getGroupIdentities(this.getVisibleHistoryKeys(), target.groupKey);
        } catch (_err) {
          // 意外拒绝也按读取失败处理，先由下方会话门禁决定是否仍可提示。
        }
        if (revision !== this.syncRevision || generation !== this.contextActionGeneration ||
          !this.canRunContextAction() || this.isEditing || !this.groupEnabled ||
          scope !== this.getVisibleHistoryKeys().join('|')) return;
        if (ids === null) {
          showToast(this.getUIContext(), $r('app.string.notify_load_failed_retry'));
          return;
        }
        if (ids.length === 0) return;
        this.enterEditMode();
        this.selectedIds = ids;
      } else if (action === NotifyContextAction.DeleteGroup) {
        this.confirmDeleteGroup(section);
      }
      return;
    }
    if (action === NotifyContextAction.ViewDetail) {
      // 菜单退场并重新核对本地记录后复用详情入口，保留搜索状态与列表位置。
      this.openMessageDetail(message);
    } else if (action === NotifyContextAction.Select) {
      this.selectFromContext(message, generation, scope);
    } else if (action === NotifyContextAction.CopyAll) {
      this.copyText(buildNotifyCopyText(message), $r('app.string.notify_copy_label_all'));
    } else if (action === NotifyContextAction.CopyContent && message.copy.length > 0) {
      this.copyContent(message.copy);
    } else if (action === NotifyContextAction.CopyUrl && message.url.length > 0) {
      this.copyUrl(message.url);
    } else if (action === NotifyContextAction.OpenUrl && message.url.length > 0) {
      this.openUrl(message.url);
    } else if (action === NotifyContextAction.Delete) {
      this.confirmDeleteOne(message);
    }
  }

  /** 搜索多选沿用取消动画，等待退场和握姿布局交接后再进入编辑态。 */
  private selectFromContext(message: NotifyMessage, generation: number, scope: string): void {
    if (generation !== this.contextActionGeneration || !this.canRunContextAction() ||
      this.isEditing || scope !== this.getVisibleHistoryKeys().join('|') || message.isExpired()) return;
    if (this.searchActive || this.searchTransitioning || this.searchCollapseTransitioning || this.handSwitching) {
      if (this.searchActive) this.handleSearchBack();
      this.contextSelectionTimer = setTimeout(() => {
        this.contextSelectionTimer = -1;
        this.selectFromContext(message, generation, scope);
      }, SEARCH_SCROLL_SAMPLE_MS);
      return;
    }
    this.enterEditMode();
    this.setSelected(notifyIdentity(message), true);
  }

  /** 防窥或离开通知范围后，菜单退场及查库的迟到回调不得复制或打开内容。 */
  private canRunContextAction(): boolean {
    return this.holdingHandViewMounted && this.indexPageVisible && this.homeTabIndex === 0 &&
      AppStorage.get<boolean>(KEY_ANTI_PEEP_BLUR) !== true;
  }

  private cancelContextSelection(): void {
    this.contextActionGeneration++;
    if (this.contextSelectionTimer >= 0) {
      clearTimeout(this.contextSelectionTimer);
      this.contextSelectionTimer = -1;
    }
  }

  /** 打开消息详情，供列表卡片统一回调。 */
  private openMessageDetail(message: NotifyMessage): void {
    this.detailPresentationGeneration++;
    this.selectedMessage = message;
    this.showDetail = true;
    // detailScroller 跨次打开复用，待 Sheet 内 List 挂载后瞬时回到顶部，避免沿用上一条详情的滚动位置。
    setTimeout(() => {
      this.detailScroller.scrollEdge(Edge.Top);
    }, 50);
  }

  /** 切换当前列表的全选状态，供多选底栏回调使用。全选覆盖所有本地缓存消息，不受内存加载数量限制。 */
  private async toggleAllSelection(): Promise<void> {
    const generation: number = this.selectionActionGeneration;
    const allGeneration: number = ++this.selectionAllGeneration;
    const request: number = ++this.selectionRequestSequence;
    // 查询等待期间同步换版时，旧身份及失败提示都不得交付到新版本。
    const revision: number = this.syncRevision;
    const keys: string[] = this.getVisibleHistoryKeys().slice();
    if (!this.canApplySelectionAction(generation, allGeneration, keys)) return;
    // 从本地缓存查询所有消息身份，确保全选覆盖未加载到内存的历史消息
    const selectedSnapshot: string = JSON.stringify(this.selectedIds);
    try {
      const allIds: string[] | null = await MessageCacheStore.getAllIdentities(keys);
      if (revision !== this.syncRevision || !this.canApplySelectionAction(generation, allGeneration, keys) ||
        request !== this.selectionRequestSequence ||
        selectedSnapshot !== JSON.stringify(this.selectedIds)) return;
      if (allIds === null) {
        showToast(this.getUIContext(), $r('app.string.notify_load_failed_retry'));
        return;
      }
      // 数量相等不证明身份相同；以本次读取的有效全集判定，残留选择不能冒充全选。
      const selected: Set<string> = new Set<string>(this.selectedIds);
      const allSelected: boolean = allIds.length > 0 && allIds.every((id: string) => selected.has(id));
      this.selectedIds = allSelected ? [] : allIds;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'toggleAllSelection 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      if (revision === this.syncRevision && this.canApplySelectionAction(generation, allGeneration, keys) &&
        request === this.selectionRequestSequence && selectedSnapshot === JSON.stringify(this.selectedIds)) {
        showToast(this.getUIContext(), $r('app.string.notify_load_failed_retry'));
      }
    }
  }

  /** 处理导出入口，保留空选择和重复点击提示。 */
  private handleExportSelected(): void {
    if (this.exportingSelected) {
      return;
    }
    if (this.selectedIds.length === 0) {
      showToast(this.getUIContext(), $r('app.string.notify_select_export_first'));
      return;
    }
    this.exportSelectedMessages();
  }

  /** 处理删除入口，保留空选择提示。 */
  private handleDeleteSelected(): void {
    if (this.selectedIds.length === 0) {
      showToast(this.getUIContext(), $r('app.string.notify_select_delete_first'));
      return;
    }
    this.confirmDeleteSelected();
  }

  /** aboutToAppear 是同步签名，这里 fire-and-forget 初始化链 */
  private async initAfterServerManagerReady(): Promise<void> {
    // 冷启动点击通知时 openRequest 早于本组件订阅写入，@Watch 不会触发；
    // 详情处理只依赖 ServerManager 与本地库，与下方列表初始化并行即可。
    if (this.openRequest) {
      this.processPendingPushNotice();
    }
    this.loadInFlight = true;
    this.loading = true;
    this.syncing = true;
    try {
      await ServerManager.getInstance().ensureLoaded();
      this.viewAll = ServerManager.getInstance().getViewAllMode();
      this.visibleDeviceKeys = this.getAllDeviceKeys().join('|');
      this.refresh();
      await this.refreshVisibleAfterSyncPage(++this.loadSeq);
      this.hasClientToken = await NotifyMessageService.getInstance().hasEffectiveClientToken();
      this.updateSyncErrorPresentation();
      this.loading = false;
      await NotifySyncService.getInstance().requestSync();
      await this.refreshVisibleAfterSyncPage(this.loadSeq);
      this.updateSyncErrorPresentation();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '初始化失败：%{public}s', msg);
      this.errorMsg = this.resourceText($r('app.string.notify_init_failed'));
    } finally {
      this.loading = false;
      this.syncing = false;
      this.loadInFlight = false;
      if (this.loadQueued) {
        this.loadQueued = false;
        const queuedForce: boolean = this.forceRefreshQueued;
        this.forceRefreshQueued = false;
        this.loadMessages(queuedForce);
      } else {
        this.processPendingPushNotice();
      }
    }
  }

  private openUrl(url: string): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // 正文识别允许无协议域名和邮箱：前者补 HTTPS，后者交由系统邮件应用处理。
      const isEmail: boolean = /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(url);
      const targetUrl: string = isEmail ? `mailto:${url}` : (url.indexOf('://') >= 0 ? url : `https://${url}`);
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: targetUrl,
      };
      ctx.startAbility(want).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, '打开链接失败：code=%{public}d msg=%{public}s', err.code, err.message);
        showToast(this.getUIContext(), $r('app.string.notify_cannot_open_link'));
      });
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, 'openUrl 异常：%{public}s', msg);
      showToast(this.getUIContext(), $r('app.string.notify_cannot_open_link'));
    }
  }

  // ====== 正文富文本：验证码点击复制到剪贴板 ======
  private async copyCode(code: string): Promise<void> {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, code);
      const sys: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      await sys.setData(data);
      showToast(this.getUIContext(), $r('app.string.notify_label_copied', code), 1500);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '复制验证码失败：%{public}s', msg);
      showToast(this.getUIContext(), $r('app.string.notify_copy_failed'));
    }
  }

  /** 复制详情文字，并按点击区域提示所复制的内容类型。 */
  private async copyText(text: string, label: ResourceStr): Promise<void> {
    if (text.length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const sys: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      await sys.setData(data);
      // 标签可能是资源引用，先还原为当前语言文本再用 %s 资源拼接提示
      const labelText: string = typeof label === 'string' ? label : this.resourceText(label);
      showToast(this.getUIContext(), $r('app.string.notify_label_copied', labelText), 1500);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '复制普通文本失败：%{public}s', msg);
      showToast(this.getUIContext(), $r('app.string.notify_copy_failed'));
    }
  }

  /** 复制通知 extras.copy 指定的待复制文本，供详情页 action 区“复制”按钮使用。 */
  private async copyContent(text: string): Promise<void> {
    if (text.length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const sys: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      await sys.setData(data);
      // copy 文本可能是长内容，截断后展示，避免 Toast 撑满屏幕
      const display: string = text.length > 20 ? `${text.substring(0, 20)}…` : text;
      showToast(this.getUIContext(), $r('app.string.notify_label_copied', display), 1500);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '复制待复制文本失败：%{public}s', msg);
      showToast(this.getUIContext(), $r('app.string.notify_copy_failed'));
    }
  }

  /** 复制消息 extras.url 到剪贴板，供列表卡片链接 action 使用 */
  private async copyUrl(url: string): Promise<void> {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      const sys: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      await sys.setData(data);
      showToast(this.getUIContext(), $r('app.string.notify_link_copied'), 1500);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '复制链接失败：%{public}s', msg);
      showToast(this.getUIContext(), $r('app.string.notify_copy_failed'));
    }
  }

  private needGuideToConfig(): boolean {
    return !this.loading && !this.hasClientToken && this.errorMsg.length > 0 &&
      !(this.viewAll && this.historyScopeReadFailed) && !this.listReadFailed;
  }

  // ====== 多选模式控制 ======
  private enterEditMode(): void {
    this.selectionRequestSequence++;
    this.invalidateSelectedGroupCounts();
    this.selectionActionGeneration++;
    this.isEditing = true;
    this.selectedIds = [];
  }

  private exitEditMode(): void {
    this.selectionRequestSequence++;
    this.invalidateSelectedGroupCounts();
    this.selectionActionGeneration++;
    this.isEditing = false;
    this.selectedIds = [];
  }

  private onHomeTabIndexChanged(): void {
    if (this.homeTabIndex !== 0) {
      this.sandController?.cancel();
    }
    this.cancelContextSelection();
    this.updateHoldingHandSubscription();
    if (this.isEditing) {
      this.exitEditMode();
    }
    NotifySyncService.getInstance().setTabIndex(this.homeTabIndex);
    if (this.indexPageVisible && this.homeTabIndex === 0) {
      this.onSyncRevisionChanged();
    }
  }

  private onPageVisibleChanged(): void {
    if (!this.indexPageVisible) {
      this.sandController?.cancel();
      this.cancelContextSelection();
      this.invalidateSelectedGroupCounts();
      this.selectionActionGeneration++;
    }
    this.updateHoldingHandSubscription();
    if (this.indexPageVisible && this.homeTabIndex === 0) {
      this.refreshSelectedGroupCounts();
      this.onSyncRevisionChanged();
    }
  }

  /** 只在通知 Tab 位于主页栈顶时订阅；前后台门禁由服务统一管理。 */
  private updateHoldingHandSubscription(): void {
    if (!this.holdingHandViewMounted || !this.indexPageVisible || this.homeTabIndex !== 0) {
      this.cancelHoldingHandAnimation();
      HoldingHandService.stop();
      return;
    }
    HoldingHandService.start((left: boolean): void => {
      this.receiveHoldingHand(left);
    });
  }

  /** 初次订阅直接同步；只有可见期间真正的握姿变化才播放换侧动画。 */
  private receiveHoldingHand(left: boolean): void {
    this.requestedHoldingLeft = left;
    if (!this.handInitialized) {
      this.handInitialized = true;
      // 搜索入场/收起仍持有原端点时，交由其收尾回调应用暂存握姿。
      if (this.searchTransitioning || this.searchCollapseTransitioning) return;
      this.holdingLeft = left;
      this.handMenuProgress = left ? 1 : 0;
      return;
    }
    this.applyHoldingHandSide();
  }

  /** 淡出后换侧，并合并快速连续握姿；搜索转场期间由原有收尾回调继续。 */
  private applyHoldingHandSide(): void {
    if (!this.holdingHandViewMounted || !this.indexPageVisible || this.homeTabIndex !== 0 ||
      this.handSwitching || this.searchTransitioning || this.searchCollapseTransitioning || this.holdingLeft === this.requestedHoldingLeft) {
      return;
    }
    const generation: number = ++this.handAnimationGeneration;
    this.handSwitching = true;
    this.getUIContext().animateTo({ duration: 120, curve: Curve.EaseIn, onFinish: () => {
      if (generation !== this.handAnimationGeneration) return;
      this.holdingLeft = this.requestedHoldingLeft;
      // 先提交不可见的新侧布局，再播放进入，避免按钮从旧侧横穿正文。
      this.handFrameTimer = setTimeout(() => {
        this.handFrameTimer = -1;
        if (generation !== this.handAnimationGeneration) return;
        // 降级顶栏完全自绘，无需等待不存在的 Hds 原生菜单移动。
        if (!shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
          this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut, onFinish: () => {
            if (generation !== this.handAnimationGeneration) return;
            this.handSwitching = false;
            this.applyHoldingHandSide();
          } }, () => {
            this.handTitleOpacity = 1;
            this.handOpacity = 1;
            this.handMenuProgress = this.holdingLeft ? 1 : 0;
          });
          return;
        }
        this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut, onFinish: () => {
          if (generation !== this.handAnimationGeneration) return;
          // Hds 菜单的连续位移动画结束后，才显示新侧标题。
          this.getUIContext().animateTo({ duration: 100, curve: Curve.EaseOut, onFinish: () => {
            if (generation !== this.handAnimationGeneration) return;
            this.handSwitching = false;
            this.applyHoldingHandSide();
          } }, () => { this.handTitleOpacity = 1; });
        } }, () => {
          this.handOpacity = 1;
          this.handMenuProgress = this.holdingLeft ? 1 : 0;
        });
      }, 16);
    } }, () => {
      this.handOpacity = 0;
      this.handTitleOpacity = 0;
    });
  }

  /** 离页取消待提交布局并恢复可见性，旧回调不得修改返回后的页面。 */
  private cancelHoldingHandAnimation(): void {
    this.handAnimationGeneration++;
    if (this.handFrameTimer >= 0) {
      clearTimeout(this.handFrameTimer);
      this.handFrameTimer = -1;
    }
    this.handSwitching = false;
    // 返回页面时直接同步最新侧，不播放离页期间累积的变化。
    this.handInitialized = false;
    this.handOpacity = 1;
    this.handTitleOpacity = 1;
    this.handMenuProgress = this.holdingLeft ? 1 : 0;
  }

  private onSyncRevisionChanged(): void {
    if (!this.indexPageVisible || this.homeTabIndex !== 0) {
      return;
    }
    const seq: number = this.loadSeq;
    this.refreshVisibleAfterSyncPage(seq).then(() => {
      this.updateSyncErrorPresentation();
    });
  }

  private updateSyncErrorPresentation(): void {
    if (this.listReadFailed || this.viewAll && this.historyScopeReadFailed) {
      this.errorMsg = this.resourceText($r('app.string.notify_load_failed'));
      return;
    }
    this.syncErrors = NotifySyncService.getInstance().getErrors();
    if (!this.viewAll) {
      const current: ServerEntry | null = ServerManager.getInstance().getCurrentServer();
      if (current) {
        this.updateSingleServerErrorPresentation(current);
      }
      return;
    }
    // 未注册服务的连接/Token 获取失败也必须展示，不能被当成没有通知。
    const servers: ServerEntry[] = ServerManager.getInstance().getList();
    let errorText: string = '';
    let bannerText: string = '';
    let failed: number = 0;
    for (let i: number = 0; i < servers.length; i++) {
      const error: string | undefined = this.syncErrors.get(servers[i].id);
      if (!error) {
        continue;
      }
      failed++;
      errorText += (errorText.length > 0 ? '\n' : '') + (servers[i].name || servers[i].baseURL) + '：' + error;
      bannerText += (bannerText.length > 0 ? '\n' : '') + this.buildServerErrorBannerMessage(servers[i], error);
    }
    this.errorMsg = failed === servers.length && this.messages.length === 0 ? errorText : '';
    this.serverErrorBanner = this.errorMsg.length > 0 ? '' : bannerText;
  }

  private onRefreshSignalChanged(): void {
    this.loadMessages();
  }

  /**
   * 温启动点击通知可能发生在任意 Tab。详情查找不再依赖列表加载完成，
   * 立即消费目标（快照先行渲染）；列表刷新并行进行，只保证数据新鲜。
   */
  private onOpenRequestChanged(): void {
    if (this.openRequest.length === 0) {
      return;
    }
    // 先固定本次请求内容：处理链异步清空后不能再依赖 @StorageProp 的当前值。
    let isNoneAction: boolean = false;
    try {
      const values: Object = JSON.parse(this.openRequest);
      isNoneAction = values instanceof Array && values.length > 3 && values[3] === 'none';
    } catch (_ignore) {
    }
    this.processPendingPushNotice();
    if (!isNoneAction) {
      this.loadMessages();
    }
  }

  private onIsEditingChanged(): void {
    if (!this.isEditing) {
      this.selectionRequestSequence++;
      this.invalidateSelectedGroupCounts();
      this.selectionActionGeneration++;
      if (this.selectedIds.length > 0) this.selectedIds = [];
    }
  }

  /** 列表完整刷新后剔除失效选择；失败保留原值，新选择或新会话绝不被旧查询覆盖。 */
  private async reconcileSelectedIdsAfterRefresh(): Promise<void> {
    const readGeneration: number = ++this.selectedIdentityRefreshGeneration;
    if (!this.holdingHandViewMounted || !this.indexPageVisible || this.homeTabIndex !== 0 ||
      !this.isEditing || this.selectedIds.length === 0) return;
    const seq: number = this.loadSeq;
    const revision: number = this.syncRevision;
    const generation: number = this.selectionActionGeneration;
    const request: number = this.selectionRequestSequence;
    const ids: string[] = this.selectedIds.slice();
    const keys: string[] = this.getVisibleHistoryKeys().slice();
    try {
      const valid: string[] | null = await MessageCacheStore.getSelectedIdentities(keys, ids);
      if (valid === null || readGeneration !== this.selectedIdentityRefreshGeneration ||
        seq !== this.loadSeq || revision !== this.syncRevision || generation !== this.selectionActionGeneration ||
        request !== this.selectionRequestSequence || !this.holdingHandViewMounted ||
        !this.indexPageVisible || this.homeTabIndex !== 0 || !this.isEditing ||
        JSON.stringify(ids) !== JSON.stringify(this.selectedIds) ||
        JSON.stringify(keys) !== JSON.stringify(this.getVisibleHistoryKeys())) return;
      if (JSON.stringify(valid) === JSON.stringify(ids)) return;
      // 自动修正同样是选择变化，废弃此前批量选择与删除 UI 收尾；已确认的删除目标保持原快照。
      this.selectionActionGeneration++;
      this.selectionRequestSequence++;
      this.selectedIds = valid;
    } catch (err) {
      // 核验失败不等于全部失效；不得清空选择或交付部分身份。
      hilog.warn(DOMAIN, TAG, 'reconcileSelectedIdsAfterRefresh 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
    }
  }

  /** selectedIds 变化时异步刷新各 group 的真实选中计数。 */
  private onSelectedIdsChanged(): void {
    this.refreshSelectedGroupCounts();
  }

  /** 退出会话或隐藏页面时同步作废在途查询，即使随后恢复相同选择也不能复用旧结果。 */
  private invalidateSelectedGroupCounts(): void {
    this.selectedGroupCountGeneration++;
    this.selectedGroupCounts = new Map<string, number>();
    this.selectedGroupCountsKnown = false;
    this.selectedGroupCountIds = '';
    this.selectedGroupCountKeys = '';
    this.selectedGroupCountRevision = -1;
  }

  /** 操作栏只用当前完整有效计数判断全选；未知、空库或旧列表快照均显示“全选”。 */
  private areAllVisibleMessagesSelected(): boolean {
    if (this.selectedIds.length === 0 || this.totalCachedCount <= 0 || this.listReadFailed ||
      this.viewAll && (!this.historyScopeReady || this.historyScopeReadFailed) ||
      this.displayedSyncRevision !== this.syncRevision || !this.hasCurrentSelectedGroupCounts()) return false;
    let selectedCount: number = 0;
    this.selectedGroupCounts.forEach((count: number) => selectedCount += count);
    return selectedCount === this.totalCachedCount;
  }

  /** 渲染时直接核对快照，避免 Watch 尚未执行时展示另一份选择的计数。 */
  private hasCurrentSelectedGroupCounts(): boolean {
    if (this.selectedIds.length === 0) return true;
    return this.selectedGroupCountsKnown && this.selectedGroupCountRevision === this.syncRevision &&
      this.selectedGroupCountIds === JSON.stringify(this.selectedIds) &&
      this.selectedGroupCountKeys === JSON.stringify(this.getVisibleHistoryKeys());
  }

  /** 查询使用独立快照；只允许当前可见多选会话的最新结果写回。 */
  private async refreshSelectedGroupCounts(): Promise<void> {
    const generation: number = ++this.selectedGroupCountGeneration;
    const revision: number = this.syncRevision;
    const ids: string[] = this.selectedIds.slice();
    const keys: string[] = this.getVisibleHistoryKeys().slice();
    if (!this.holdingHandViewMounted || !this.indexPageVisible || this.homeTabIndex !== 0 ||
      !this.isEditing || ids.length === 0 || keys.length === 0) {
      this.invalidateSelectedGroupCounts();
      return;
    }
    // 同一快照刷新失败可保留有效旧值；换来源、选择或同步版本时先作废，等待成功结果。
    if (!this.hasCurrentSelectedGroupCounts()) {
      this.selectedGroupCountsKnown = false;
      this.selectedGroupCounts = new Map<string, number>();
      this.selectedGroupCountIds = '';
      this.selectedGroupCountKeys = '';
      this.selectedGroupCountRevision = -1;
    }
    try {
      const counts: Map<string, number> | null = await MessageCacheStore.getSelectedGroupCounts(keys, ids);
      // 同时核对实际状态，覆盖 @Watch 尚未执行但选择或来源已经变化的窗口。
      if (generation !== this.selectedGroupCountGeneration || revision !== this.syncRevision ||
        !this.holdingHandViewMounted ||
        !this.indexPageVisible || this.homeTabIndex !== 0 || !this.isEditing ||
        JSON.stringify(ids) !== JSON.stringify(this.selectedIds) ||
        JSON.stringify(keys) !== JSON.stringify(this.getVisibleHistoryKeys())) return;
      if (counts === null) return;
      this.selectedGroupCountIds = JSON.stringify(ids);
      this.selectedGroupCountKeys = JSON.stringify(keys);
      this.selectedGroupCountRevision = revision;
      this.selectedGroupCounts = counts;
      this.selectedGroupCountsKnown = true;
    } catch (err) {
      // Watch 与生命周期均为 fire-and-forget，意外查询异常必须在这里收口。
      hilog.warn(DOMAIN, TAG, 'refreshSelectedGroupCounts 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
    }
  }

  private handleMultiSelectClicked(): void {
    if (this.messages.length === 0) {
      showToast(this.getUIContext(), $r('app.string.notify_no_selectable'));
      return;
    }
    if (this.isEditing) {
      if (this.selectedIds.length > 0) {
        this.selectedIds = [];
      } else {
        this.exitEditMode();
      }
    } else {
      this.enterEditMode();
    }
  }

  private handleDeletePillClicked(): void {
    if (this.isEditing) {
      if (this.selectedIds.length > 0) {
        this.confirmDeleteSelected();
      } else {
        showToast(this.getUIContext(), $r('app.string.notify_select_delete_first'));
      }
    } else {
      this.confirmDeleteAll();
    }
  }

  private isSelected(id: string): boolean {
    return hasSelectedMessage(this.selectedIds, id);
  }

  private toggleSelect(id: string): void {
    this.selectionRequestSequence++;
    this.selectionActionGeneration++;
    this.selectedIds = toggleSelectedMessage(this.selectedIds, id);
  }

  // ====== group 分组展示 ======

  /** Checkbox 的 onChange 可能由状态回显触发，仅在目标状态不同的时候写入。 */
  private setSelected(id: string, selected: boolean): void {
    const next: string[] = setSelectedMessage(this.selectedIds, id, selected);
    if (next !== this.selectedIds) {
      this.selectionRequestSequence++;
      this.selectionActionGeneration++;
      this.selectedIds = next;
    }
  }

  private isGroupExpanded(groupKey: string): boolean {
    return NotifyGroupStateUtils.isExpanded(this.expandedGroups, groupKey);
  }

  private updateGroupCardHeight(groupKey: string, heightVp: number): void {
    if (heightVp <= 0) {
      return;
    }
    this.groupCardHeights = NotifyGroupStateUtils.updateCardHeight(this.groupCardHeights, groupKey, heightVp);
  }

  private setGroupExpanded(groupKey: string, expanded: boolean): void {
    if (this.isGroupExpanded(groupKey) === expanded) {
      return;
    }
    this.expandedGroups = NotifyGroupStateUtils.toggleExpanded(this.expandedGroups, groupKey);
    this.updateSavedExpandedGroups(groupKey, expanded);
  }

  // ====== 分组/平铺模式切换（右下角浮动按钮） ======

  private toggleGroupExpanded(groupKey: string): void {
    const nextExpanded: boolean = !this.isGroupExpanded(groupKey);
    this.getUIContext().animateTo({ duration: 280, curve: Curve.EaseInOut }, () => {
      this.setGroupExpanded(groupKey, nextExpanded);
    });
  }

  /**
   * 切换分组显示模式并持久化。
   * 切到平铺时清空展开状态（平铺没有分组可展开）；
   * 切回分组时也清空，让用户重新选择展开哪些组。
   */
  private toggleGroupEnabled(): void {
    this.sandController.cancel();
    this.stopSearchScrollSampling();
    this.suppressBottomButtonUntilUserScroll = false;
    this.bottomButtonUserTouchStarted = false;
    this.groupEnabled = !this.groupEnabled;
    this.flatLoadedLimit = FLAT_PAGE_SIZE;
    this.flatPageFailed = false;
    this.flatPageEntrance.clear();
    // 两种模式的首屏取数方式不同，先移除旧模式快照，避免其尾项被当作平铺态游标。
    this.messages = [];
    this.expandedGroups = [];
    PreferencesUtil.putString(null, PreferencesUtil.KEY_GROUP_ENABLED,
      this.groupEnabled ? 'true' : 'false');
    // 平铺模式不展示展开态；重新开启分组时投影已保存的全局展开记录。
    if (this.groupEnabled) {
      this.restoreVisibleExpandedGroups();
    }
    this.refreshVisibleAfterSyncPage(-1);
  }

  /** 从 Preferences 恢复全局展开记录；异常或旧格式均安全降级为空数组。 */
  private async loadExpandedGroups(): Promise<void> {
    const raw: string = await PreferencesUtil.getString(null, PreferencesUtil.KEY_NOTIFY_EXPANDED_GROUPS, '[]');
    const groups: string[] = [];
    try {
      const parsed: Object = JSON.parse(raw);
      if (parsed instanceof Array) {
        for (let i = 0; i < parsed.length; i++) {
          if (typeof parsed[i] === 'string' && groups.indexOf(String(parsed[i])) < 0) {
            groups.push(String(parsed[i]));
          }
        }
      }
    } catch (_err) {
      // 保留空数组，下一次用户展开/收起会用正确格式覆盖损坏的旧值。
    }
    this.savedExpandedGroups = groups;
    this.expandedGroupsLoaded = true;
    this.restoreVisibleExpandedGroups();
  }

  /** 将持久化记录投影为当前消息列表中真实存在的分组，避免不存在的分组影响渲染。 */
  private restoreVisibleExpandedGroups(): void {
    if (!this.expandedGroupsLoaded || !this.groupEnabled || this.messages.length === 0) {
      return;
    }
    const visibleGroups: string[] = [];
    for (let i = 0; i < this.messages.length; i++) {
      const groupKey: string = this.messages[i].group;
      if (this.savedExpandedGroups.indexOf(groupKey) >= 0 && visibleGroups.indexOf(groupKey) < 0) {
        visibleGroups.push(groupKey);
      }
    }
    this.expandedGroups = visibleGroups;
  }

  /** 仅用户主动展开/收起时更新全局记录，切换服务器和删除消息不会误清理同名分组状态。 */
  private updateSavedExpandedGroups(groupKey: string, expanded: boolean): void {
    const next: string[] = expanded
      ? (this.savedExpandedGroups.indexOf(groupKey) >= 0 ? this.savedExpandedGroups :
        [...this.savedExpandedGroups, groupKey])
      : this.savedExpandedGroups.filter((key: string) => key !== groupKey);
    this.savedExpandedGroups = next;
    PreferencesUtil.putString(null, PreferencesUtil.KEY_NOTIFY_EXPANDED_GROUPS, JSON.stringify(next));
  }

  private handleGroupHeaderClick(section: NotifySection): void {
    if (this.isEditing) {
      this.toggleGroupSelection(section.messages);
      return;
    }
    if (this.isGroupExpanded(section.groupKey)) {
      this.detailPresentationGeneration++;
      this.selectedMessage = section.messages[0];
      this.showDetail = true;
    } else {
      this.toggleGroupExpanded(section.groupKey);
    }
  }

  /**
   * 切换某 group 的选中状态。与"全选"一致，覆盖该组全部本地缓存消息
   * （含未加载到列表内存的历史消息），而非仅操作已加载的 section.messages。
   */
  private async toggleGroupSelection(groupMessages: NotifyMessage[]): Promise<void> {
    if (groupMessages.length === 0) {
      return;
    }
    // 点击当下确定意图；等待身份查询后再反转会受其它选择操作影响。
    await this.setGroupSelection(groupMessages, !areGroupMessagesSelected(this.selectedIds, groupMessages));
  }

  // ====== 删除确认与执行 ======

  /**
   * 按 Checkbox 目标状态设置某 group 的选中状态，覆盖该组全部本地缓存消息。
   */
  private async setGroupSelection(groupMessages: NotifyMessage[], selected: boolean): Promise<void> {
    if (groupMessages.length === 0) {
      return;
    }
    const groupKey: string = groupMessages[0].group;
    const generation: number = this.selectionActionGeneration;
    const allGeneration: number = this.selectionAllGeneration;
    // 查询等待期间同步换版时，旧身份及失败提示都不得交付到新版本。
    const revision: number = this.syncRevision;
    const keys: string[] = this.getVisibleHistoryKeys().slice();
    if (!this.canApplySelectionAction(generation, allGeneration, keys)) return;
    const request: number = ++this.selectionRequestSequence;
    this.selectionGroupRequests.set(groupKey, request);
    try {
      const groupIds: string[] | null = await MessageCacheStore.getGroupIdentities(keys, groupKey);
      if (revision !== this.syncRevision || !this.canApplySelectionAction(generation, allGeneration, keys) ||
        this.selectionGroupRequests.get(groupKey) !== request) return;
      if (groupIds === null) {
        showToast(this.getUIContext(), $r('app.string.notify_load_failed_retry'));
        return;
      }
      // 不同组的响应合并到提交时的选择集合，不能拿请求前快照覆盖另一组。
      if (selected) {
        const existing: Set<string> = new Set<string>(this.selectedIds);
        const next: string[] = [...this.selectedIds];
        for (let i = 0; i < groupIds.length; i++) {
          if (!existing.has(groupIds[i])) {
            next.push(groupIds[i]);
            existing.add(groupIds[i]);
          }
        }
        this.selectedIds = next;
      } else {
        const removeSet: Set<string> = new Set<string>(groupIds);
        this.selectedIds = this.selectedIds.filter((id: string) => !removeSet.has(id));
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setGroupSelection 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      if (revision === this.syncRevision && this.canApplySelectionAction(generation, allGeneration, keys) &&
        this.selectionGroupRequests.get(groupKey) === request) {
        showToast(this.getUIContext(), $r('app.string.notify_load_failed_retry'));
      }
    } finally {
      // 旧请求收尾不能删除该组更新请求的身份。
      if (this.selectionGroupRequests.get(groupKey) === request) this.selectionGroupRequests.delete(groupKey);
    }
  }

  /** 批量选择只交付给当前可见会话；JSON 编码避免来源键中的分隔符产生歧义。 */
  private canApplySelectionAction(generation: number, allGeneration: number, keys: string[]): boolean {
    return generation === this.selectionActionGeneration && allGeneration === this.selectionAllGeneration &&
      this.holdingHandViewMounted && this.indexPageVisible && this.homeTabIndex === 0 && this.isEditing &&
      !(this.viewAll && (!this.historyScopeReady || this.historyScopeReadFailed)) &&
      keys.length > 0 && JSON.stringify(keys) === JSON.stringify(this.getVisibleHistoryKeys());
  }

  private async confirmDanger(title: ResourceStr, message: ResourceStr, confirmText: ResourceStr): Promise<boolean> {
    try {
      const background = getDialogBackgroundOptions();
      return await new Promise<boolean>((resolve: (confirmed: boolean) => void) => {
        let controller: CustomDialogController | undefined;
        controller = new CustomDialogController({
          builder: DangerConfirmDialog({
            title: title,
            message: message,
            confirmText: confirmText,
            onResult: (confirmed: boolean): void => {
              controller?.close();
              resolve(confirmed);
            },
          }),
          alignment: DialogAlignment.Center,
          autoCancel: false,
          cornerRadius: 14,
          systemMaterial: background.systemMaterial,
          backgroundColor: background.backgroundColor,
          backgroundBlurStyle: background.backgroundBlurStyle,
        });
        controller.open();
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'danger dialog 失败：%{public}s',
        err instanceof Error ? err.message : String(err));
      return false;
    }
  }

  /** 解析本地身份；不把不同服务器的相同数字 id 合并。 */
  private parseDeletePairs(ids: string[]): DeviceIdPair[] {
    const pairs: DeviceIdPair[] = [];
    for (let i: number = 0; i < ids.length; i++) {
      try {
        const parsed: Object = JSON.parse(ids[i]);
        if (parsed instanceof Array && parsed.length === 2 &&
          typeof parsed[0] === 'string' && parsed[0].length > 0 &&
          typeof parsed[1] === 'number' && parsed[1] > 0) {
          pairs.push({ deviceKey: parsed[0] as string, id: parsed[1] as number });
        }
      } catch (_ignore) {
        // 非法身份不应触发任何远端或本地删除。
      }
    }
    return pairs;
  }

  /** 固定本地范围和服务器值副本，后续 await 不再从当前页面拼接删除目标。 */
  private captureManualDeleteRequest(ids: string[] | null, groupKey: string | null,
    expectedCount: number = this.totalCachedCount): ManualDeleteRequest {
    const scopeKeys: string[] = this.getVisibleHistoryKeys().slice();
    const snapshotIds: string[] | null = ids === null ? null : ids.slice();
    const readKeys: string[] = snapshotIds === null ? scopeKeys.slice() :
      Array.from(new Set<string>(this.parseDeletePairs(snapshotIds).map((pair: DeviceIdPair) => pair.deviceKey)));
    const servers: ServerEntry[] = ServerManager.getInstance().getList().map((server: ServerEntry) => {
      const snapshot: ServerEntry = new ServerEntry(server.id, server.name, server.baseURL, server.isBuiltIn,
        server.deviceKey, server.clientToken);
      snapshot.instanceId = server.instanceId;
      snapshot.historyKeys = server.historyKeys.slice();
      return snapshot;
    });
    return { ids: snapshotIds, groupKey, scopeKeys, readKeys, servers,
      viewAll: this.viewAll,
      serverId: this.viewAll ? '' : ServerManager.getInstance().getCurrentServer()?.id ?? '',
      expectedCount,
      scopeReady: !this.viewAll || this.historyScopeReady && !this.historyScopeReadFailed,
      contextGeneration: this.contextActionGeneration,
      selectionSequence: this.selectionRequestSequence,
      selectedIds: this.selectedIds.slice(), editing: this.isEditing,
      detailGeneration: this.detailPresentationGeneration, detailVisible: this.showDetail };
  }

  /** 原页面会话仍拥有收尾动作；来源集合会因本次删除变小，不能用它判断 UI 归属。 */
  private isManualDeleteUiCurrent(request: ManualDeleteRequest): boolean {
    return this.holdingHandViewMounted && this.indexPageVisible && this.homeTabIndex === 0 &&
      request.contextGeneration === this.contextActionGeneration && request.viewAll === this.viewAll &&
      (request.viewAll || request.serverId === (ServerManager.getInstance().getCurrentServer()?.id ?? '')) &&
      request.selectionSequence === this.selectionRequestSequence && request.editing === this.isEditing &&
      JSON.stringify(request.selectedIds) === JSON.stringify(this.selectedIds) &&
      request.detailGeneration === this.detailPresentationGeneration && request.detailVisible === this.showDetail;
  }

  /**
   * 撤销入口只关心删除发生时的页面、范围和服务器是否仍一致。
   * 列表刷新会推进选择会话，但不应因此吞掉已经完成的左滑删除撤销窗口。
   */
  private isSwipeUndoUiCurrent(request: ManualDeleteRequest): boolean {
    return this.holdingHandViewMounted && this.indexPageVisible && this.homeTabIndex === 0 &&
      request.viewAll === this.viewAll &&
      (request.viewAll || request.serverId === (ServerManager.getInstance().getCurrentServer()?.id ?? ''));
  }

  /** 确认前同时核对来源和远端配置，已变化的旧确认不启动删除。 */
  private isManualDeleteConfirmationCurrent(request: ManualDeleteRequest): boolean {
    const current: ServerEntry[] = ServerManager.getInstance().getList();
    const before: string = JSON.stringify(request.servers.map((server: ServerEntry) =>
      [server.id, server.baseURL, server.deviceKey, server.clientToken, server.instanceId]));
    const after: string = JSON.stringify(current.map((server: ServerEntry) =>
      [server.id, server.baseURL, server.deviceKey, server.clientToken, server.instanceId]));
    return this.isManualDeleteUiCurrent(request) && before === after &&
      JSON.stringify(request.scopeKeys) === JSON.stringify(this.getVisibleHistoryKeys());
  }

  /** 确认后的请求固定执行原目标；切换页面不取消已经受理的远端或本地删除。 */
  private async deleteManualIds(ids: string[] | null, groupKey: string | null = null,
    suppliedRequest?: ManualDeleteRequest): Promise<ManualDeleteResult> {
    const request: ManualDeleteRequest = suppliedRequest ?? this.captureManualDeleteRequest(ids, groupKey);
    const sync: NotifySyncService = NotifySyncService.getInstance();
    try {
      await sync.beginManualDeletion();
      const started: number = Date.now();
      try {
        return await this.deleteManualIdsWhileSyncPaused(request.ids, request.groupKey, request);
      } finally {
        hilog.info(DOMAIN, TAG, 'manual_delete_work_ms=%{public}d', Date.now() - started);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '手动删除通知失败：%{public}s', err instanceof Error ? err.message : String(err));
      return { deletedIds: [], remoteFailed: 0, localFailed: true };
    } finally {
      sync.endManualDeletion();
    }
  }

  private async deleteManualIdsWhileSyncPaused(ids: string[] | null,
    groupKey: string | null, suppliedRequest?: ManualDeleteRequest): Promise<ManualDeleteResult> {
    const request: ManualDeleteRequest = suppliedRequest ?? this.captureManualDeleteRequest(ids, groupKey);
    const result: ManualDeleteResult = { deletedIds: [], remoteFailed: 0, localFailed: false };
    // 全部/整组删除必须基于完整范围；读取失败时不能把部分清理报告为全部成功。
    if (request.ids === null && !request.scopeReady) {
      result.localFailed = true;
      return result;
    }
    const targetIds: string[] | null = request.ids ?? (request.groupKey === null
      ? await MessageCacheStore.getAllIdentities(request.readKeys)
      : await MessageCacheStore.getGroupIdentities(request.readKeys, request.groupKey));
    if (targetIds === null || targetIds.length === 0 && request.ids === null && request.expectedCount > 0) {
      result.localFailed = true;
      return result;
    }
    const pairs: DeviceIdPair[] = this.parseDeletePairs(targetIds);
    if (pairs.length !== targetIds.length) {
      result.localFailed = true;
      return result;
    }
    const selected: Set<string> = new Set<string>(targetIds);
    const failed: Set<string> = new Set<string>();
    let failures: NotifyMessage[];
    try {
      // 指定通知时只检查目标主键；整组及全部删除仍覆盖尚未加载的历史。
      failures = request.ids === null
        ? await MessageCacheStore.loadDecryptionFailures(request.readKeys, request.groupKey)
        : await MessageCacheStore.loadDecryptionFailuresByPairs(request.readKeys, pairs);
    } catch (_err) {
      result.localFailed = true;
      return result;
    }
    const servers: ServerEntry[] = request.servers;
    const remoteTargets: NotifyMessage[] = [];
    const remoteServers: ServerEntry[] = [];
    for (let i: number = 0; i < failures.length; i++) {
      const message: NotifyMessage = failures[i];
      if (!selected.has(notifyIdentity(message))) {
        continue;
      }
      const server: ServerEntry | null = resolveCurrentRemoteServer(message, servers);
      if (server) {
        remoteTargets.push(message);
        remoteServers.push(server);
      }
      // 旧实例或来源不明的本地历史不具备安全的远端目标，只清本地，不猜测当前服务器 ID。
    }
    // 配置中的实例 ID 可能因服务器重建而过时；删除前再读取当前实例，避免数字 id 撞上新数据库。
    const verified: Map<string, boolean> = new Map<string, boolean>();
    for (let i: number = 0; i < remoteTargets.length; i++) {
      const server: ServerEntry = remoteServers[i];
      if (verified.has(server.id)) {
        continue;
      }
      if (!server.instanceId) {
        verified.set(server.id, false);
        continue;
      }
      const probe = await NotifyMessageService.getInstance().getMessages(null, 0, 0, 0, 0, server);
      verified.set(server.id, probe.ok && probe.instancePersistent && probe.instanceId === server.instanceId);
    }
    const concurrency: number = 4;
    for (let offset: number = 0; offset < remoteTargets.length; offset += concurrency) {
      const tasks: Promise<string>[] = [];
      for (let i: number = offset; i < Math.min(offset + concurrency, remoteTargets.length); i++) {
        if (verified.get(remoteServers[i].id) === true) {
          tasks.push(NotifyMessageService.getInstance().deleteMessage(remoteTargets[i].id, null, remoteServers[i]));
        } else {
          tasks.push(Promise.resolve('无法确认服务器实例'));
        }
      }
      const errors: string[] = await Promise.all(tasks);
      for (let i: number = 0; i < errors.length; i++) {
        if (errors[i].length > 0) {
          failed.add(notifyIdentity(remoteTargets[offset + i]));
        }
      }
    }
    result.remoteFailed = failed.size;
    result.deletedIds = targetIds.filter((id: string) => !failed.has(id));
    if (!(await MessageCacheStore.deleteByDeviceIdPairs(this.parseDeletePairs(result.deletedIds)))) {
      result.deletedIds = [];
      result.localFailed = true;
    }
    return result;
  }

  private async finishManualDeletion(result: ManualDeleteResult, uiCtx: UIContext,
    request?: ManualDeleteRequest, updatedSingleSnapshot: boolean = false,
    suppressSuccessToast: boolean = false): Promise<void> {
    let ownsUi: boolean = request === undefined || this.isManualDeleteUiCurrent(request);
    if (result.deletedIds.length > 0 && (request === undefined ||
      this.holdingHandViewMounted && this.indexPageVisible && this.homeTabIndex === 0)) {
      // 新范围仍应读取最新缓存，但不能用旧范围的删除快照优化或清理新选择。
      if (!updatedSingleSnapshot) {
        await this.refreshVisibleAfterSyncPage(this.loadSeq, ownsUi ? result.deletedIds : null);
      }
      ownsUi = request === undefined || this.isManualDeleteUiCurrent(request);
      if (ownsUi) {
        this.expandedGroups = retainExpandableGroups(this.messages, this.expandedGroups, this.groupTotals);
        this.exitEditMode();
      }
    }
    if (!ownsUi) return;
    if (result.localFailed) {
      showToast(uiCtx, $r('app.string.notify_delete_failed_retry'));
    } else if (result.remoteFailed > 0) {
      showToast(uiCtx, $r('app.string.notify_deleted_partial', result.deletedIds.length, result.remoteFailed));
    } else if (!suppressSuccessToast) {
      showToast(uiCtx, $r('app.string.notify_deleted_count', result.deletedIds.length));
    }
  }

  /** 按当前列表视觉顺序生成批量删除候选身份；离屏或未加载项不截图，仍走原刷新收尾。 */
  private orderedManualDeleteSandCandidates(ids: string[] | null,
    groupKey: string | null): ManualDeleteSandCandidate[] {
    const searchSurface: boolean = this.isSearchPreviewVisible();
    const source: NotifyMessage[] = searchSurface ? this.searchResults.slice() : this.messages.slice();
    const sections: NotifySection[] = searchSurface || !this.groupEnabled ? [] :
      buildNotifySections(source, this.groupTotals, true);
    const candidates: ManualDeleteSandCandidate[] = [];
    const wantsMessage = (message: NotifyMessage): boolean => {
      const identity: string = notifyIdentity(message);
      if (ids !== null) {
        return ids.indexOf(identity) >= 0;
      }
      if (groupKey !== null) {
        return message.group === groupKey;
      }
      return true;
    };
    if (!searchSurface && this.groupEnabled) {
      for (let i: number = 0; i < sections.length; i++) {
        const section: NotifySection = sections[i];
        if (!section.grouped) {
          const identity: string = notifyIdentity(section.messages[0]);
          if (wantsMessage(section.messages[0])) {
            candidates.push({ identity, memberIds: [identity] });
          }
          continue;
        }
        if (groupKey !== null && section.groupKey !== groupKey) {
          continue;
        }
        if (this.expandedGroups.indexOf(section.groupKey) >= 0) {
          for (let j: number = 0; j < section.messages.length; j++) {
            const identity: string = notifyIdentity(section.messages[j]);
            if (wantsMessage(section.messages[j])) {
              candidates.push({ identity, memberIds: [identity] });
            }
          }
        } else {
          // 折叠卡片代表整组；只要至少一条已加载内容属于目标，就允许整张卡播放一次。
          const members: string[] = section.messages.filter((message: NotifyMessage) =>
            wantsMessage(message)).map((message: NotifyMessage) => notifyIdentity(message));
          if (members.length > 0) {
            candidates.push({ identity: `group:${section.groupKey}:${section.total}:${section.messages.length}`, memberIds: members });
          }
        }
      }
      return candidates;
    }
    for (let i: number = 0; i < source.length; i++) {
      const identity: string = notifyIdentity(source[i]);
      if (wantsMessage(source[i])) {
        candidates.push({ identity, memberIds: [identity] });
      }
    }
    return candidates;
  }

  /** 确认后先登记可见卡片并启动少量等待沙粒；截图与删除并行，不阻塞数据库事务。 */
  private prepareManualDeleteSandBatch(ids: string[] | null, groupKey: string | null): ManualDeleteSandEntry[] {
    const entries: ManualDeleteSandEntry[] = [];
    const searchSurface: boolean = this.isSearchPreviewVisible();
    const candidates: ManualDeleteSandCandidate[] = this.orderedManualDeleteSandCandidates(ids, groupKey);
    const registeredKeys: Set<string> = new Set<string>();
    for (let i: number = 0; i < candidates.length; i++) {
      const candidate: string = candidates[i].identity;
      const memberIds: string[] = candidates[i].memberIds;
      const isGroupCard: boolean = candidate.indexOf('group:') === 0;
      const rowKey: string = isGroupCard ? `list:group-card:${candidate.substring(6)}` :
        `${searchSurface ? 'search' : 'list'}:${candidate}`;
      if (registeredKeys.has(rowKey)) {
        continue;
      }
      registeredKeys.add(rowKey);
      const target: NotifySandTarget | undefined = this.sandController?.find(rowKey);
      if (!target) {
        continue;
      }
      const stopWaitingCue: (() => void) | undefined = target.beginPending();
      const snapshotPromise: Promise<NotifySandSnapshot | null> | undefined = target.capture();
      if (!stopWaitingCue || !snapshotPromise) {
        continue;
      }
      entries.push({ rowKey, identity: candidate, memberIds, target, stopWaitingCue, snapshotPromise, snapshot: null });
      // 批量目标可能覆盖整屏以外的大量历史，但截图和 Canvas 初始化只保留前几张可见卡片。
      if (entries.length >= MANUAL_DELETE_SAND_MAX_PARALLEL) {
        break;
      }
    }
    return entries;
  }

  /** 删除完成后只对实际成功且仍属于原界面的目标播放；失败或离屏卡片释放截图并保持原样。 */
  private async playManualDeleteSandBatch(entries: ManualDeleteSandEntry[], outcome: ManualDeleteResult,
    request: ManualDeleteRequest): Promise<void> {
    if (entries.length === 0) {
      return;
    }
    const deleted: Set<string> = new Set<string>(outcome.deletedIds);
    const uiCurrent: boolean = this.isManualDeleteUiCurrent(request);
    const playable: ManualDeleteSandEntry[] = [];
    for (let i: number = 0; i < entries.length; i++) {
      const entry: ManualDeleteSandEntry = entries[i];
      const snapshot: NotifySandSnapshot | null = await entry.snapshotPromise;
      entry.snapshot = snapshot;
      const succeeded: boolean = entry.memberIds.every((identity: string) => deleted.has(identity));
      // 折叠分组卡只在已加载代表内容全部删除成功时播放，避免部分失败后卡片先完整消失。
      if (uiCurrent && succeeded && snapshot) {
        playable.push(entry);
      } else {
        entry.stopWaitingCue();
        snapshot?.release();
      }
    }
    const plays: Promise<void>[] = [];
    for (let i: number = 0; i < playable.length; i++) {
      if (i >= MANUAL_DELETE_SAND_MAX_PARALLEL) {
        playable[i].stopWaitingCue();
        playable[i].snapshot?.release();
        playable[i].snapshot = null;
        continue;
      }
      const entry: ManualDeleteSandEntry = playable[i];
      entry.stopWaitingCue();
      const snapshot: NotifySandSnapshot | null = entry.snapshot;
      if (!snapshot) {
        continue;
      }
      entry.snapshot = null;
      plays.push(new Promise<void>((resolve: () => void) => {
        const runDeleteSand: () => void = () => {
          this.sandController.play(entry.rowKey, entry.target, snapshot).then(() => resolve(), () => resolve());
        };
        setTimeout(runDeleteSand, i * MANUAL_DELETE_SAND_STAGGER_MS);
      }));
    }
    await Promise.all(plays);
  }

  /** 只在当前完整快照仍可信时扣减已确认删除的一行和所在组的计数。 */
  private applySingleDeleteSnapshot(message: NotifyMessage, request: ManualDeleteRequest,
    revision: number, grouped: boolean): boolean {
    if (this.syncRevision !== revision || this.displayedSyncRevision !== revision ||
      this.groupEnabled !== grouped || this.pageRefreshInFlight || this.pageRefreshPending || this.listReadFailed ||
      this.historyScopeReadFailed || this.totalCachedCount <= 0 ||
      JSON.stringify(request.scopeKeys) !== JSON.stringify(this.getVisibleHistoryKeys())) {
      return false;
    }
    const identity: string = notifyIdentity(message);
    const removed: NotifyMessage | undefined = this.messages.find((item: NotifyMessage) =>
      notifyIdentity(item) === identity);
    if (!removed || removed.isExpired()) return false;
    const count: number = this.groupTotals.get(removed.group) ?? 0;
    if (count <= 0) return false;
    const retained: NotifyMessage[] = this.messages.filter((item: NotifyMessage) => notifyIdentity(item) !== identity);
    // 分组还有未加载历史，但现有卡片没有可用预览时，走刷新补出最新一条。
    if (grouped && count > 1 && !retained.some((item: NotifyMessage) => item.group === removed.group && !item.isExpired())) {
      return false;
    }
    const totals: Map<string, number> = new Map<string, number>(this.groupTotals);
    if (count === 1) {
      totals.delete(removed.group);
    } else {
      totals.set(removed.group, count - 1);
    }
    this.groupTotals = totals;
    this.totalCachedCount--;
    this.messages = retained;
    return true;
  }

  private confirmDeleteOne(m: NotifyMessage, closeDetailOnSuccess: boolean = false): void {
    const identity: string = notifyIdentity(m);
    const request: ManualDeleteRequest = this.captureManualDeleteRequest([identity], null, 1);
    // 正文按是否解密失败二选一；存在标题时以 %s 资源追加引用行后整体作为确认框消息
    const bodyText: string = this.resourceText(m.isDecryptionFailed() ?
      $r('app.string.notify_delete_failed_body') : $r('app.string.notify_delete_body'));
    const messageText: string = m.title && m.title.length > 0 ?
      bodyText + this.formatResourceText($r('app.string.notify_delete_title_quote'), m.title) : bodyText;
    this.confirmDanger(m.isDecryptionFailed() ? $r('app.string.notify_delete_decryption_failed_title') :
      $r('app.string.notify_delete_one_title'),
      messageText, $r('app.string.common_delete')).then(async (confirmed: boolean) => {
      if (!confirmed || !this.isManualDeleteConfirmationCurrent(request)) {
        return;
      }
      await this.performDeleteOne(m, request, closeDetailOnSuccess, false);
    });
  }

  /** 回传直删结果，让列表只复位失败的卡片；同一通知的在途删除只受理一次。 */
  private async runSwipeDelete(message: NotifyMessage): Promise<boolean> {
    const identity: string = notifyIdentity(message);
    if (this.swipeDeleteInFlight.has(identity)) {
      return false;
    }
    this.swipeDeleteInFlight.add(identity);
    try {
      // 新左滑先延长旧撤销窗口，避免慢删除把连续操作拆成两批。
      this.extendSwipeUndoWindow();
      const request: ManualDeleteRequest = this.captureManualDeleteRequest([identity], null, 1);
      return await this.performDeleteOne(message, request, false, true);
    } catch (err) {
      showToast(this.getUIContext(), $r('app.string.notify_delete_failed_retry'));
      hilog.warn(DOMAIN, TAG, '左滑删除通知失败：%{public}s', err instanceof Error ? err.message : String(err));
      return false;
    } finally {
      this.swipeDeleteInFlight.delete(identity);
    }
  }

  /** 确认删除与直删共用删除事务，返回目标是否已实际删除。 */
  private async performDeleteOne(message: NotifyMessage, request: ManualDeleteRequest,
    closeDetailOnSuccess: boolean, offerUndo: boolean): Promise<boolean> {
    const uiCtx: UIContext = this.getUIContext();
    const identity: string = notifyIdentity(message);
    const revision: number = this.syncRevision;
    const grouped: boolean = this.groupEnabled;
    const searchSeq: number = this.searchSeq;
    const searchSurface: boolean = this.isSearchPreviewVisible();
    const rowKey: string = `${searchSurface ? 'search' : 'list'}:${identity}`;
    const target: NotifySandTarget | undefined = this.sandController?.find(rowKey);
    // 先给可见行确认反馈，同步让出和本地事务不阻塞沙粒起势。
    const stopWaitingCue: (() => void) | undefined = target?.beginPending();
    const deleteStarted: number = Date.now();
    const pendingSnapshot: Promise<NotifySandSnapshot | null> | undefined =
      offerUndo && target?.takeSwipeCapture ? target.takeSwipeCapture() : target?.capture();
    let outcome: ManualDeleteResult;
    let snapshot: NotifySandSnapshot | null = null;
    let playback: Promise<void> | null = null;
    if (offerUndo && target?.takeSwipeCapture) {
      // 直删在释放后立即起沙，删除事务并行执行，避免原生操作区展开时出现空白停顿。
      const deletePromise: Promise<ManualDeleteResult> =
        this.deleteManualIds(request.ids, request.groupKey, request);
      snapshot = pendingSnapshot ? await pendingSnapshot.catch(() => null) : null;
      stopWaitingCue?.();
      const playbackUiCurrent: boolean = this.isSwipeUndoUiCurrent(request);
      const sameSurface: boolean = searchSurface === this.isSearchPreviewVisible() &&
        (!searchSurface || searchSeq === this.searchSeq);
      if (snapshot && playbackUiCurrent && sameSurface) {
        playback = this.sandController.play(rowKey, target, snapshot, true).catch(() => {
          hilog.warn(DOMAIN, TAG, '左滑沙化播放失败，继续处理删除结果');
        });
      } else {
        snapshot?.release();
      }
      snapshot = null;
      outcome = await deletePromise;
    } else {
      outcome = await this.deleteManualIds(request.ids, request.groupKey, request);
      const deletedBeforePlayback: boolean = outcome.deletedIds.indexOf(identity) >= 0;
      snapshot = pendingSnapshot ? await pendingSnapshot : null;
      stopWaitingCue?.();
      const playbackUiCurrent: boolean = this.isManualDeleteUiCurrent(request);
      if (snapshot) {
        if (target && deletedBeforePlayback && playbackUiCurrent &&
          searchSurface === this.isSearchPreviewVisible() && (!searchSurface || searchSeq === this.searchSeq)) {
          playback = this.sandController.play(rowKey, target, snapshot, false);
        } else {
          snapshot.release();
        }
      }
      snapshot = null;
    }
    const deleted: boolean = outcome.deletedIds.indexOf(identity) >= 0;
    hilog.info(DOMAIN, TAG, 'single_delete_ready_ms=%{public}d deleted=%{public}s',
      Date.now() - deleteStarted, String(deleted));
    if (playback !== null) {
      if (offerUndo && !deleted) {
        target?.restore?.();
      }
      await playback;
    }
    const refreshStarted: number = Date.now();
    let updatedSingleSnapshot: boolean = false;
    // 选择会话可能被同步刷新推进；同一列表仍应立即移除已删除的复合身份。
    if (deleted && (this.isManualDeleteUiCurrent(request) || offerUndo && this.isSwipeUndoUiCurrent(request))) {
      updatedSingleSnapshot = this.applySingleDeleteSnapshot(message, request, revision, grouped);
      if (!updatedSingleSnapshot) {
        // 快照已变时仍先移除已删除的行，再用真实数据校准范围和计数。
        this.messages = this.messages.filter((item: NotifyMessage) => notifyIdentity(item) !== identity);
      }
      if (searchSurface && searchSeq === this.searchSeq) {
        this.searchResults = this.searchResults.filter((item: NotifyMessage) => notifyIdentity(item) !== identity);
      }
    }
    await this.finishManualDeletion(outcome, uiCtx, request, updatedSingleSnapshot, offerUndo);
    if (deleted && offerUndo && this.isSwipeUndoUiCurrent(request)) {
      this.enqueueSwipeUndo(message);
    }
    if (deleted) {
      hilog.info(DOMAIN, TAG, 'single_delete_local_update=%{public}s list_update_ms=%{public}d',
        String(updatedSingleSnapshot), Date.now() - refreshStarted);
    }
    // 同一消息被重新打开也属于新的详情，不能被旧删除请求关闭。
    if (deleted && closeDetailOnSuccess &&
      request.detailVisible && this.showDetail && request.detailGeneration === this.detailPresentationGeneration &&
      request.contextGeneration === this.contextActionGeneration && this.holdingHandViewMounted &&
      request.viewAll === this.viewAll && (request.viewAll ||
        request.serverId === (ServerManager.getInstance().getCurrentServer()?.id ?? '')) &&
      this.indexPageVisible && this.homeTabIndex === 0 && this.selectedMessage !== null &&
      notifyIdentity(this.selectedMessage) === identity) {
      this.showDetail = false;
    }
    return deleted;
  }

  /** 新的左滑删除已受理时延长可见撤销窗口；成功后会由入队逻辑再次重新计时。 */
  private extendSwipeUndoWindow(): void {
    if (!this.undoSnackBarVisible || !swipeUndoBatchActive(this.swipeUndoDeadline, Date.now())) {
      return;
    }
    this.swipeUndoDeadline = Date.now() + SWIPE_UNDO_DURATION_MS;
    this.scheduleSwipeUndoTimer();
  }

  /** 将左滑删除加入当前撤销批次；首次删除开始固定 5 秒窗口，后续删除只累加数量。 */
  private enqueueSwipeUndo(message: NotifyMessage): void {
    this.enqueueSwipeUndoMessages([message]);
  }

  /** 批量加入撤销项；同一复合身份只保留一份，每次新删除都重新开始 5 秒窗口。 */
  private enqueueSwipeUndoMessages(messages: NotifyMessage[]): void {
    const now: number = Date.now();
    if (!swipeUndoBatchActive(this.swipeUndoDeadline, now)) {
      this.clearSwipeUndoBatch();
    }
    this.swipeUndoDeadline = now + SWIPE_UNDO_DURATION_MS;
    this.scheduleSwipeUndoTimer();
    for (let i: number = 0; i < messages.length; i++) {
      const identity: string = notifyIdentity(messages[i]);
      this.swipeUndoMessages = this.swipeUndoMessages.filter((item: NotifyMessage) =>
        notifyIdentity(item) !== identity);
      this.swipeUndoMessages.push(messages[i]);
    }
    this.undoSnackBarCount = this.swipeUndoMessages.length;
    this.undoSnackBarVisible = this.undoSnackBarCount > 0;
    if (this.undoSnackBarVisible) {
      this.presentSwipeUndoSnackBar();
    }
  }

  /** 按批次截止时间启动一次性收尾计时器；每次触发都重新核对 deadline。 */
  private scheduleSwipeUndoTimer(): void {
    if (this.swipeUndoTimer >= 0) {
      clearTimeout(this.swipeUndoTimer);
    }
    const remaining: number = Math.max(0, this.swipeUndoDeadline - Date.now());
    this.swipeUndoTimer = setTimeout(() => {
      this.swipeUndoTimer = -1;
      if (swipeUndoBatchActive(this.swipeUndoDeadline, Date.now())) {
        this.scheduleSwipeUndoTimer();
      } else {
        this.clearSwipeUndoBatch();
      }
    }, remaining);
  }

  /** 关闭撤销条并释放批次；服务端副本已由原删除链路移除，不再延时调用 DELETE。 */
  private clearSwipeUndoBatch(animated: boolean = true): void {
    if (this.swipeUndoTimer >= 0) {
      clearTimeout(this.swipeUndoTimer);
      this.swipeUndoTimer = -1;
    }
    this.swipeUndoMessages = [];
    this.swipeUndoDeadline = 0;
    this.undoSnackBarCount = 0;
    this.undoSnackBarVisible = false;
    if (animated) {
      this.dismissSwipeUndoSnackBar();
    } else {
      this.hideSwipeUndoSnackBarImmediately();
    }
  }

  /** 撤销条入场：先透明挂载，再在下一帧用弹簧曲线展开。 */
  private presentSwipeUndoSnackBar(): void {
    if (this.undoSnackBarExitTimer >= 0) {
      clearTimeout(this.undoSnackBarExitTimer);
      this.undoSnackBarExitTimer = -1;
    }
    if (!this.undoSnackBarMounted) {
      this.undoSnackBarShown = false;
      this.undoSnackBarMounted = true;
      if (this.undoSnackBarEnterTimer >= 0) {
        clearTimeout(this.undoSnackBarEnterTimer);
      }
      this.undoSnackBarEnterTimer = setTimeout(() => {
        this.undoSnackBarEnterTimer = -1;
        if (this.undoSnackBarMounted) {
          this.animateSwipeUndoSnackBarIn();
        }
      }, 16);
      return;
    }
    if (!this.undoSnackBarShown) {
      this.animateSwipeUndoSnackBarIn();
    }
  }

  /** 弹簧展开：缩放、位移和透明度同时收束，带轻微回弹。 */
  private animateSwipeUndoSnackBarIn(): void {
    this.getUIContext().animateTo({
      duration: 520,
      curve: curves.springCurve(0.9, 1, 300, 22)
    }, () => {
      this.undoSnackBarShown = true;
    });
  }

  /** 退场也保留回弹；动画结束后才真正卸载节点。 */
  private dismissSwipeUndoSnackBar(): void {
    if (!this.undoSnackBarMounted || !this.undoSnackBarShown) {
      return;
    }
    if (this.undoSnackBarExitTimer >= 0) {
      clearTimeout(this.undoSnackBarExitTimer);
    }
    this.getUIContext().animateTo({
      duration: 360,
      curve: curves.springCurve(0.9, 1, 320, 24)
    }, () => {
      this.undoSnackBarShown = false;
    });
    this.undoSnackBarExitTimer = setTimeout(() => {
      this.undoSnackBarExitTimer = -1;
      if (!this.undoSnackBarShown) {
        this.undoSnackBarMounted = false;
      }
    }, 380);
  }

  /** 离页或切换来源时立即卸载，不等待退场动画。 */
  private hideSwipeUndoSnackBarImmediately(): void {
    if (this.undoSnackBarEnterTimer >= 0) {
      clearTimeout(this.undoSnackBarEnterTimer);
      this.undoSnackBarEnterTimer = -1;
    }
    if (this.undoSnackBarExitTimer >= 0) {
      clearTimeout(this.undoSnackBarExitTimer);
      this.undoSnackBarExitTimer = -1;
    }
    this.undoSnackBarShown = false;
    this.undoSnackBarMounted = false;
  }

  /** 撤销写回失败时只在原 5 秒窗口内重排，不覆盖撤销期间产生的更新批次。 */
  private requeueFailedSwipeUndo(messages: NotifyMessage[], batchDeadline: number): void {
    if (messages.length === 0 || !swipeUndoBatchActive(batchDeadline, Date.now())) {
      return;
    }
    if (this.undoSnackBarVisible && this.swipeUndoDeadline !== batchDeadline) {
      return;
    }
    if (!this.undoSnackBarVisible) {
      this.swipeUndoDeadline = batchDeadline;
      this.scheduleSwipeUndoTimer();
    }
    for (let i: number = 0; i < messages.length; i++) {
      const identity: string = notifyIdentity(messages[i]);
      this.swipeUndoMessages = this.swipeUndoMessages.filter((item: NotifyMessage) =>
        notifyIdentity(item) !== identity);
      this.swipeUndoMessages.push(messages[i]);
    }
    this.undoSnackBarCount = this.swipeUndoMessages.length;
    this.undoSnackBarVisible = this.undoSnackBarCount > 0;
    if (this.undoSnackBarVisible) {
      this.presentSwipeUndoSnackBar();
    }
  }

  /** 离开页面或切换服务器时同时作废在途撤销，旧写回不得刷新新界面。 */
  private cancelSwipeUndo(): void {
    this.swipeUndoRestoreToken++;
    this.swipeUndoRestoring = false;
    this.clearSwipeUndoBatch(false);
  }

  /** 按设备分组写回本机缓存；单设备事务失败时只保留该组消息供重试。 */
  private async restoreSwipeUndoMessages(items: NotifyMessage[]): Promise<SwipeUndoRestoreResult> {
    const result: SwipeUndoRestoreResult = { failed: [], restored: 0, skipped: 0 };
    const byDevice: Map<string, NotifyMessage[]> = new Map<string, NotifyMessage[]>();
    for (let i: number = 0; i < items.length; i++) {
      const message: NotifyMessage = items[i];
      if (!message.deviceKey) {
        result.skipped++;
        continue;
      }
      const list: NotifyMessage[] = byDevice.get(message.deviceKey) ?? [];
      list.push(message);
      byDevice.set(message.deviceKey, list);
    }
    const keys: string[] = Array.from(byDevice.keys());
    for (let i: number = 0; i < keys.length; i++) {
      const batch: NotifyMessage[] = byDevice.get(keys[i]) ?? [];
      const written = await MessageCacheStore.restoreMessagesIfAbsent(keys[i], batch);
      if (!written.ok) {
        result.failed.push(...batch);
      } else {
        result.restored += written.restored;
        result.skipped += written.skipped;
      }
    }
    return result;
  }

  /** 撤销只恢复本机缓存；失败项只在原窗口内重试，已完成项不重复写回。 */
  private async undoSwipeDeletes(): Promise<void> {
    if (this.swipeUndoRestoring || this.swipeUndoMessages.length === 0) {
      return;
    }
    if (!swipeUndoBatchActive(this.swipeUndoDeadline, Date.now())) {
      this.clearSwipeUndoBatch();
      return;
    }
    const items: NotifyMessage[] = this.swipeUndoMessages.slice();
    const batchDeadline: number = this.swipeUndoDeadline;
    this.swipeUndoRestoring = true;
    const restoreToken: number = ++this.swipeUndoRestoreToken;
    // 立即关闭旧批次，撤销期间的新删除进入独立批次，避免两批身份互相覆盖。
    this.clearSwipeUndoBatch();
    try {
      const restored: SwipeUndoRestoreResult = await this.restoreSwipeUndoMessages(items);
      if (restoreToken !== this.swipeUndoRestoreToken) {
        return;
      }
      if (restored.failed.length > 0) {
        showToast(this.getUIContext(), $r('app.string.notify_undo_failed'));
        this.requeueFailedSwipeUndo(restored.failed, batchDeadline);
      } else if (restored.skipped > 0) {
        showToast(this.getUIContext(), $r('app.string.notify_undo_failed'));
      }
      if (restored.restored > 0 && this.holdingHandViewMounted && this.indexPageVisible &&
        this.homeTabIndex === 0) {
        await this.refreshVisibleAfterSyncPage(-1);
      }
    } finally {
      if (restoreToken === this.swipeUndoRestoreToken) {
        this.swipeUndoRestoring = false;
      }
    }
  }

  private confirmDeleteGroup(section: NotifySection): void {
    const uiCtx: UIContext = this.getUIContext();
    const count: number = section.total;
    const request: ManualDeleteRequest = this.captureManualDeleteRequest(null, section.groupKey, count);
    this.confirmDanger($r('app.string.notify_delete_group_title'),
      $r('app.string.notify_delete_group_message', count),
      $r('app.string.notify_delete_all_button')).then(async (confirmed: boolean) => {
      if (!confirmed || !this.isManualDeleteConfirmationCurrent(request)) {
        return;
      }
      showToast(uiCtx, $r('app.string.notify_deleting_count', count));
      const sandBatch: ManualDeleteSandEntry[] = this.prepareManualDeleteSandBatch(null, section.groupKey);
      const outcome: ManualDeleteResult = await this.deleteManualIds(request.ids, request.groupKey, request);
      await this.playManualDeleteSandBatch(sandBatch, outcome, request);
      await this.finishManualDeletion(outcome, uiCtx, request);
    });
  }

  /** 当前服务器的全部本地历史（含旧数据库实例）。 */
  private getCurrentHistoryKeys(): string[] {
    const cur: ServerEntry | null = ServerManager.getInstance().getCurrentServer();
    return cur ? ServerManager.getInstance().getHistoryKeysForServer(cur) : [];
  }

  private getVisibleHistoryKeys(): string[] {
    return this.viewAll ? this.getAllDeviceKeys() : this.getCurrentHistoryKeys();
  }

  private confirmDeleteSelected(): void {
    const uiCtx: UIContext = this.getUIContext();
    const count: number = this.selectedIds.length;
    const request: ManualDeleteRequest = this.captureManualDeleteRequest(this.selectedIds, null, count);
    this.confirmDanger($r('app.string.notify_delete_selected_title'),
      $r('app.string.notify_delete_selected_message', count),
      $r('app.string.notify_delete_all_button')).then(async (confirmed: boolean) => {
      if (!confirmed || !this.isManualDeleteConfirmationCurrent(request)) {
        return;
      }
      const sandBatch: ManualDeleteSandEntry[] = this.prepareManualDeleteSandBatch(request.ids, null);
      const outcome: ManualDeleteResult = await this.deleteManualIds(request.ids, request.groupKey, request);
      await this.playManualDeleteSandBatch(sandBatch, outcome, request);
      await this.finishManualDeletion(outcome, uiCtx, request);
    });
  }

  private confirmDeleteAll(): void {
    const uiCtx: UIContext = this.getUIContext();
    // 本地无消息时无需调用清空接口
    if (this.totalCachedCount === 0) {
      showToast(uiCtx, $r('app.string.notify_nothing_to_delete'));
      return;
    }
    const request: ManualDeleteRequest = this.captureManualDeleteRequest(null, null);
    this.confirmDanger($r('app.string.notify_clear_all_title'), this.viewAll
      ? $r('app.string.notify_clear_all_message')
      : $r('app.string.notify_clear_current_message'),
      $r('app.string.notify_delete_all_button')).then(async (confirmed: boolean) => {
      if (!confirmed || !this.isManualDeleteConfirmationCurrent(request)) {
        return;
      }
      showToast(uiCtx, $r('app.string.notify_deleting_count', request.expectedCount));
      const sandBatch: ManualDeleteSandEntry[] = this.prepareManualDeleteSandBatch(null, null);
      const outcome: ManualDeleteResult = await this.deleteManualIds(request.ids, request.groupKey, request);
      await this.playManualDeleteSandBatch(sandBatch, outcome, request);
      await this.finishManualDeletion(outcome, uiCtx, request);
    });
  }

  private refresh(): void {
    if (this.viewAll) {
      this.title = this.resourceText($r('app.string.notify_title_all'));
      return;
    }
    const cur: ServerEntry | null = ServerManager.getInstance().getCurrentServer();
    if (cur && cur.name && cur.name.length > 0) {
      this.title = cur.name;
    } else {
      this.title = ServerManager.getInstance().getCurrentHostDisplay();
    }
  }

  /** 获取当前有 deviceKey 的配置服务，仅用于推送定位及远端同步候选。 */
  private getAllRegisteredServers(): ServerEntry[] {
    const list: ServerEntry[] = ServerManager.getInstance().getList();
    const result: ServerEntry[] = [];
    for (let i = 0; i < list.length; i++) {
      if (list[i].deviceKey && list[i].deviceKey.length > 0) {
        result.push(list[i]);
      }
    }
    return result;
  }

  /** 全部本地来源并入配置历史；没有当前 Key 的服务也可拥有旧通知。 */
  private getAllDeviceKeys(): string[] {
    const servers: ServerEntry[] = ServerManager.getInstance().getList();
    const keys: string[] = [...this.storedHistoryKeys];
    for (let i = 0; i < servers.length; i++) {
      const owned: string[] = ServerManager.getInstance().getHistoryKeysForServer(servers[i]);
      for (let j = 0; j < owned.length; j++) {
        if (keys.indexOf(owned[j]) < 0) {
          keys.push(owned[j]);
        }
      }
    }
    const unknown: string[] = ServerManager.getInstance().getLegacyUnknownKeys();
    for (let i = 0; i < unknown.length; i++) {
      if (keys.indexOf(unknown[i]) < 0) {
        keys.push(unknown[i]);
      }
    }
    // 稳定顺序使范围快照不受 SQLite/配置枚举顺序影响。
    return Array.from(new Set<string>(keys)).sort();
  }

  /** 本地列表读取失败保留已交付快照，提示只属于当前代次、范围与展示模式。 */
  private presentListReadFailure(seq: number, grouped: boolean, keys: string[]): void {
    // 迟到的旧范围/旧模式失败不能污染当前列表或弹出旧提示。
    if (seq !== this.loadSeq || grouped !== this.groupEnabled ||
      JSON.stringify(keys) !== JSON.stringify(this.getVisibleHistoryKeys())) return;
    if (!this.listReadFailed && this.messages.length > 0) {
      showToast(this.getUIContext(), $r('app.string.notify_load_failed_retry'));
    }
    this.listReadFailed = true;
    this.errorMsg = this.resourceText($r('app.string.notify_load_failed'));
  }

  /** 完整消息和计数都成功后才替换页面快照；失败保留原列表及历史深度。 */
  private async refreshVisibleAfterSyncPage(expectedSeq: number, deletedIds: string[] | null = null): Promise<void> {
    if (this.pageRefreshInFlight) {
      this.pageRefreshPending = true;
      return;
    }
    this.pageRefreshInFlight = true;
    try {
      do {
        this.pageRefreshPending = false;
        const seq: number = this.loadSeq;
        if (expectedSeq >= 0 && expectedSeq !== seq) {
          return;
        }
        if (this.viewAll) {
          const storedKeys: string[] | null = await MessageCacheStore.getStoredSourceKeys();
          // 切换范围或离页后，不交付旧查询；已有排队刷新由原门禁接手。
          if (seq !== this.loadSeq) {
            if (this.pageRefreshPending) {
              expectedSeq = -1;
              continue;
            }
            return;
          }
          if (storedKeys === null) {
            if (!this.historyScopeReadFailed && this.messages.length > 0) {
              showToast(this.getUIContext(), $r('app.string.notify_load_failed_retry'));
            }
            this.historyScopeReadFailed = true;
            this.errorMsg = this.resourceText($r('app.string.notify_load_failed'));
            if (this.isSearchPreviewVisible()) {
              this.searchSeq++;
              this.pendingSearchEntryPage = null;
              this.searchEntryPreview = false;
              this.searchLoading = false;
              this.searchError = true;
            }
            return;
          }
          const previousKeys: string = JSON.stringify(this.getAllDeviceKeys());
          const wasReady: boolean = this.historyScopeReady;
          if (this.historyScopeReadFailed) this.errorMsg = '';
          this.historyScopeReadFailed = false;
          this.historyScopeReady = true;
          this.storedHistoryKeys = storedKeys;
          this.visibleDeviceKeys = this.getAllDeviceKeys().join('|');
          if (previousKeys !== JSON.stringify(this.getAllDeviceKeys())) {
            this.selectionActionGeneration++;
          }
          if ((!wasReady || previousKeys !== JSON.stringify(this.getAllDeviceKeys())) &&
            this.isSearchPreviewVisible()) this.scheduleSearch();
        }
        const keys: string[] = this.getVisibleHistoryKeys();
        const grouped: boolean = this.groupEnabled;
        const revision: number = this.syncRevision;
        // 删除成功后复用已加载的其余通知；并发刷新要求重查时，下一轮恢复完整查询。
        const deleted: Set<string> = new Set<string>(deletedIds ?? []);
        const retained: NotifyMessage[] | null = deletedIds === null || this.displayedSyncRevision !== revision ? null :
          this.messages.filter((message: NotifyMessage) => !deleted.has(notifyIdentity(message)) &&
            keys.indexOf(message.deviceKey) >= 0 && !message.isExpired());
        deletedIds = null;
        let totals: Map<string, number>;
        let messages: NotifyMessage[];
        let requestedFlatLimit: number = this.flatLoadedLimit;
        if (grouped) {
          // 先取每组最新 500 条，再补回用户已加载的组内历史深度；同步刷新不能把追加的页抹掉。
          // 删除刷新只读各组最新一条及真实总数，缺少的历史由下方分页查询补齐。
          const refreshed = await MessageCacheStore.loadAllGroupedLatest(keys, retained === null ? 500 : 1);
          if (refreshed === null) {
            if (this.pageRefreshPending) { expectedSeq = -1; continue; }
            this.presentListReadFailure(seq, grouped, keys);
            return;
          }
          totals = refreshed.totals;
          messages = refreshed.messages;
          if (retained !== null) {
            const existing: Set<string> = new Set<string>(messages.map((message: NotifyMessage) =>
              notifyIdentity(message)));
            messages = messages.concat(retained.filter((message: NotifyMessage) =>
              totals.has(message.group) && !existing.has(notifyIdentity(message))));
          }
          const loadedCounts: Map<string, number> = new Map<string, number>();
          for (let i = 0; i < this.messages.length; i++) {
            const groupKey: string = this.messages[i].group;
            loadedCounts.set(groupKey, (loadedCounts.get(groupKey) ?? 0) + 1);
          }
          const latestCounts: Map<string, number> = new Map<string, number>();
          const oldestByGroup: Map<string, NotifyMessage> = new Map<string, NotifyMessage>();
          for (let i = 0; i < messages.length; i++) {
            const message: NotifyMessage = messages[i];
            latestCounts.set(message.group, (latestCounts.get(message.group) ?? 0) + 1);
            const oldest: NotifyMessage | undefined = oldestByGroup.get(message.group);
            if (!oldest || compareNotifyOrder(oldest, message) < 0) {
              oldestByGroup.set(message.group, message);
            }
          }
          const loadedKeys: string[] = [];
          // 刷新补回任一组历史失败时，整份候选作废，不能缩短已经加载的列表。
          let historyFailed: boolean = false;
          loadedCounts.forEach((_count: number, groupKey: string) => loadedKeys.push(groupKey));
          for (let i = 0; i < loadedKeys.length; i++) {
            const groupKey: string = loadedKeys[i];
            const oldest: NotifyMessage | undefined = oldestByGroup.get(groupKey);
            if (!oldest) {
              continue;
            }
            const total: number = totals.get(groupKey) ?? 0;
            const previousTotal: number = this.groupTotals.get(groupKey) ?? total;
            const targetCount: number = Math.min(total,
              (loadedCounts.get(groupKey) ?? 0) + Math.max(0, total - previousTotal));
            const extraCount: number = targetCount - (latestCounts.get(groupKey) ?? 0);
            if (extraCount > 0) {
              const older: NotifyMessage[] | null =
                await MessageCacheStore.loadAllGroupOlder(keys, groupKey, oldest, extraCount);
              if (older === null) { historyFailed = true; break; }
              messages = messages.concat(older);
            }
          }
          if (historyFailed) {
            if (this.pageRefreshPending) { expectedSeq = -1; continue; }
            this.presentListReadFailure(seq, grouped, keys);
            return;
          }
          messages.sort(compareNotifyOrder);
        } else {
          const refreshedTotals: Map<string, number> | null = await MessageCacheStore.getAllGroupTotals(keys);
          if (refreshedTotals === null) {
            if (this.pageRefreshPending) { expectedSeq = -1; continue; }
            this.presentListReadFailure(seq, grouped, keys);
            return;
          }
          totals = refreshedTotals;
          let latestTotal: number = 0;
          totals.forEach((count: number) => latestTotal += count);
          // 新同步的通知位于顶部；增大读取深度以保住用户已经翻到的历史页。
          requestedFlatLimit = this.flatLoadedLimit + (this.messages.length > 0
            ? Math.max(0, latestTotal - this.totalCachedCount) : 0);
          // 平铺删除保留历史位置，只从剩余末项向后补足缺口；删空已加载页时重新取首屏。
          let flatMessages: NotifyMessage[] | null;
          if (retained !== null && retained.length > 0) {
            const missing: number = Math.max(0, Math.min(latestTotal, requestedFlatLimit) - retained.length);
            const older: NotifyMessage[] | null = missing > 0
              ? await MessageCacheStore.loadAllFlatOlder(keys, retained[retained.length - 1], missing) : [];
            flatMessages = older === null ? null : retained.concat(older);
          } else {
            flatMessages = await MessageCacheStore.loadAllFlatLatest(keys, requestedFlatLimit);
          }
          if (flatMessages === null) {
            if (this.pageRefreshPending) { expectedSeq = -1; continue; }
            this.presentListReadFailure(seq, grouped, keys);
            return;
          }
          messages = flatMessages;
        }
        // 加载更多在查询期间提交了新页时，跳过这份旧快照并按最新深度重查，避免列表闪回。
        if (this.pageRefreshPending) {
          continue;
        }
        // 动效收尾会重新读取最新快照；同步回调不能提前卸载正在收起的行。
        if (this.sandController?.isPlaying()) {
          return;
        }
        if (seq === this.loadSeq && grouped === this.groupEnabled) {
          if (this.listReadFailed) this.errorMsg = '';
          this.listReadFailed = false;
          this.displayedSyncRevision = revision;
          this.messages = messages;
          this.groupTotals = totals;
          // 统计所有可见 device_keys 的缓存消息总数，供"全选"计数使用。
          let total: number = 0;
          totals.forEach((count: number) => {
            total += count;
          });
          this.totalCachedCount = total;
          // 列表完整交付后才补查已选计数；旧版本刷新不能替新版本发起查询。
          // 计数查询独立于列表门禁，失败不撤销已成功的列表快照。
          if (revision === this.syncRevision) {
            this.reconcileSelectedIdsAfterRefresh();
            this.refreshSelectedGroupCounts();
          }
          if (!grouped) {
            // 若加载更多与刷新重叠，下一轮以较深的分页限额重新读取，防止旧快照覆盖新页。
            if (this.flatLoadedLimit > requestedFlatLimit) {
              this.pageRefreshPending = true;
            }
            this.flatLoadedLimit = Math.max(this.flatLoadedLimit, requestedFlatLimit);
          }
        } else if (seq === this.loadSeq && grouped !== this.groupEnabled) {
          this.pageRefreshPending = true;
        }
        // 新范围在旧查询期间排队时继续处理最新代次，不能让旧 expectedSeq 吃掉补读。
        if (seq !== this.loadSeq && this.pageRefreshPending) expectedSeq = -1;
      } while (this.pageRefreshPending);
    } finally {
      this.pageRefreshInFlight = false;
    }
  }

  private async loadMessages(forceAll: boolean = false): Promise<void> {
    if (this.loadInFlight) {
      this.refreshing = false;
      this.loadQueued = true;
      this.forceRefreshQueued = this.forceRefreshQueued || forceAll;
      return;
    }
    this.loading = true;
    this.loadInFlight = true;
    this.syncing = true;
    const seq: number = ++this.loadSeq;
    this.errorMsg = '';
    try {
      await ServerManager.getInstance().ensureLoaded();
      const expiredDeleted: number = await MessageCacheStore.purgeExpired();
      if (expiredDeleted > 0) {
        this.messages = [];
        this.groupTotals = new Map<string, number>();
      }
      await this.refreshVisibleAfterSyncPage(seq);
      this.hasClientToken = await NotifyMessageService.getInstance().hasEffectiveClientToken();
      this.loading = false;
      await NotifySyncService.getInstance().requestSync(forceAll);
      await this.refreshVisibleAfterSyncPage(seq);
      this.updateSyncErrorPresentation();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, 'loadMessages 异常：%{public}s', msg);
      if (seq === this.loadSeq) {
        this.errorMsg = this.resourceText($r('app.string.notify_load_failed'));
      }
    } finally {
      this.loading = false;
      this.syncing = false;
      this.loadInFlight = false;
      this.refreshing = false;
      if (this.loadQueued) {
        this.loadQueued = false;
        const queuedForce: boolean = this.forceRefreshQueued;
        this.forceRefreshQueued = false;
        this.loadMessages(queuedForce); // 补拉：消费排队期间产生的最新拉取需求
      } else {
        this.processPendingPushNotice();
      }
    }
  }

  /**
   * 点击目标未必属于当前单服务器；按实例身份先查本地，再同步候选服务器。
   * 详情查找只读本地库，与列表加载互不干扰，故意不被 loadInFlight 阻塞：
   * 冷启动点击若先等列表初始同步完成再处理，用户会感到明显迟钝。
   * 服务端随推送下发的内容快照（明文或密文）在查库前先即时渲染，
   * 本地消息查到后就地替换为完整版本；查不到时保留快照而非报错。
   */
  private async processPendingPushNotice(): Promise<void> {
    if (this.openingPushNotice || !this.openRequest) {
      return;
    }
    this.openingPushNotice = true;
    const request: string = this.openRequest;
    try {
      const values: Object = JSON.parse(request);
      if (values instanceof Array && values.length > 3 && values[3] === 'none') {
        this.showDetail = false;
        return;
      }
      if (!(values instanceof Array) || values.length < 2 ||
        typeof values[0] !== 'string' || typeof values[1] !== 'string') {
        showToast(this.getUIContext(), $r('app.string.notify_cannot_locate'));
        return;
      }
      const instanceId: string = values[0] as string;
      const idText: string = values[1] as string;
      const id: number = Number(idText);
      if (!instanceId || !/^\d+$/.test(idText) || !Number.isSafeInteger(id) || id <= 0) {
        showToast(this.getUIContext(), $r('app.string.notify_not_archived'));
        return;
      }
      const manager: ServerManager = ServerManager.getInstance();
      await manager.ensureLoaded();
      const servers: ServerEntry[] = this.getAllRegisteredServers();
      // 快照即时渲染：明文直接构建，密文用本地密钥解密，均不需要网络。
      // 快照是数组第 5 位（可为 null）；写入方与读取方同属一个应用版本，结构恒定。
      const arr: Object[] = values as Object[];
      let instant: NotifyMessage | null = null;
      if (arr.length > 4 && arr[4] !== null && arr[4] !== undefined) {
        instant = await this.buildPushSnapshotMessage(arr[4] as Record<string, Object>, instanceId, id, servers);
      }
      if (AppStorage.get<string>(KEY_NOTIFY_OPEN_REQUEST) !== request) {
        return;
      }
      if (instant) {
        // 加密快照解密出的 URL 与本地消息遵循同一点击跳转偏好。
        const instantLink: boolean = instant.url.length > 0 && await NotifyClickSettingsService.isUrlEnabled();
        if (AppStorage.get<string>(KEY_NOTIFY_OPEN_REQUEST) !== request) {
          return;
        }
        if (instantLink) {
          this.openUrl(instant.url);
          return;
        }
        this.openMessageDetail(instant);
      }
      let found: NotifyMessage | null = await this.findPushNotice(servers, instanceId, id);
      if (!found) {
        // 只同步当前实例匹配的服务；旧版尚未记录实例时也尝试同步确认身份。
        for (let i: number = 0; i < servers.length && !found; i++) {
          const server: ServerEntry = servers[i];
          if (server.instanceId && server.instanceId !== instanceId) {
            continue;
          }
          await NotifySyncService.getInstance().syncServerNow(server);
          found = await this.findPushNotice([server], instanceId, id);
        }
      }
      if (!found || found.isExpired()) {
        // 快照已展示时保留它兜底，不再用错误提示打断阅读。
        if (!instant) {
          showToast(this.getUIContext(), $r('app.string.notify_expired_or_unavailable'));
        }
        return;
      }
      if (AppStorage.get<string>(KEY_NOTIFY_OPEN_REQUEST) !== request) {
        return;
      }
      // 解密后本地通知也遵循同一偏好；关闭时保留 URL，供详情中的主动访问使用。
      const openLink: boolean = found.url.length > 0 && await NotifyClickSettingsService.isUrlEnabled();
      if (AppStorage.get<string>(KEY_NOTIFY_OPEN_REQUEST) !== request) return;
      if (openLink) {
        this.openUrl(found.url);
        return;
      }
      // 单服务器视图中，先切到消息的真实来源，避免详情关闭后落在错误的服务列表。
      if (!manager.getViewAllMode()) {
        const source: ServerEntry | null = this.findPushNoticeServer(servers, found.deviceKey, instanceId);
        if (!source || !(await manager.switchTo(null, source.id))) {
           showToast(this.getUIContext(), $r('app.string.notify_cannot_switch_source'));
          return;
        }
      }
      if (instant) {
        // 快照已在详情中：就地替换为本地完整消息（补齐 markdown、图标、附件等），
        // 用户已关闭或切换了详情内容时不再打扰。
        if (this.showDetail && this.selectedMessage === instant) {
          this.selectedMessage = found;
        }
      } else {
        this.openMessageDetail(found);
      }
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '打开推送详情失败：%{public}s', msg);
      showToast(this.getUIContext(), $r('app.string.notify_cannot_open_notice'));
    } finally {
      if (AppStorage.get<string>(KEY_NOTIFY_OPEN_REQUEST) === request) {
        AppStorage.setOrCreate(KEY_NOTIFY_OPEN_REQUEST, '');
      }
      this.openingPushNotice = false;
      if (this.openRequest && this.openRequest !== request) {
        this.processPendingPushNotice();
      }
    }
  }

  /**
   * 用推送快照构建即时详情消息。密文快照需按实例匹配服务器后取本地密钥解密，
   * 密钥未配置或解密失败时返回 null，走经典查库路径；时间戳取点击时刻的近似值，
   * 本地消息查到后会被准确值替换。
   */
  private async buildPushSnapshotMessage(snapshot: Record<string, Object>, instanceId: string,
    id: number, servers: ServerEntry[]): Promise<NotifyMessage | null> {
    const message: NotifyMessage = new NotifyMessage();
    message.id = id;
    message.timestamp = Date.now();
    const ctVal: Object | undefined = snapshot['tn_ct'];
    if (typeof ctVal === 'string' && ctVal.length > 0) {
      message.encrypted = true;
      message.ciphertext = ctVal;
      const ivVal: Object | undefined = snapshot['tn_iv'];
      message.iv = typeof ivVal === 'string' ? ivVal : '';
      let target: ServerEntry | null = null;
      for (let i: number = 0; i < servers.length; i++) {
        if (servers[i].instanceId && servers[i].instanceId !== instanceId) {
          continue;
        }
        target = servers[i];
        break;
      }
      if (!target) {
        return null;
      }
      const context = AppContextStore.getInstance().getContext();
      const config: EncryptionConfig = await EncryptionConfigService.get(context, target.id);
      if (!config.enabled) {
        return null;
      }
      try {
        const decrypted: Record<string, Object> = await MessageCryptoService.decrypt(config, ctVal, message.iv);
        message.applyDecrypted(decrypted);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, '快照解密失败：%{public}s', err instanceof Error ? err.message : String(err));
        return null;
      }
      return message;
    }
    const titleVal: Object | undefined = snapshot['tn_title'];
    const bodyVal: Object | undefined = snapshot['tn_body'];
    const title: string = typeof titleVal === 'string' ? titleVal : '';
    const body: string = typeof bodyVal === 'string' ? bodyVal : '';
    if (!title && !body) {
      return null;
    }
    message.title = title;
    message.body = body;
    if (snapshot['tn_md'] === '1') {
      message.markdown = body;
    }
    return message;
  }

  /** 从所有已归属的历史键精确查找，绝不只按数字 ID 匹配；各键独立 SQLite 查询并行执行。 */
  private async findPushNotice(servers: ServerEntry[], instanceId: string, id: number): Promise<NotifyMessage | null> {
    const candidates: string[] = [];
    for (let i: number = 0; i < servers.length; i++) {
      const keys: string[] = ServerManager.getInstance().getHistoryKeysForServer(servers[i]);
      for (let j: number = 0; j < keys.length; j++) {
        if (belongsToPushInstance(keys[j], instanceId)) {
          candidates.push(keys[j]);
        }
      }
    }
    const results: (NotifyMessage | null)[] = await Promise.all(
      candidates.map((key: string): Promise<NotifyMessage | null> => MessageCacheStore.loadByDeviceAndId(key, id)));
    for (let i: number = 0; i < results.length; i++) {
      if (results[i]) {
        return results[i];
      }
    }
    return null;
  }

  /** 找到本地来源键所属的配置服务；来源不明历史不得猜测归属。 */
  private findPushNoticeServer(servers: ServerEntry[], sourceKey: string, instanceId: string): ServerEntry | null {
    if (!belongsToPushInstance(sourceKey, instanceId)) {
      return null;
    }
    for (let i: number = 0; i < servers.length; i++) {
      if (ServerManager.getInstance().getHistoryKeysForServer(servers[i]).indexOf(sourceKey) >= 0) {
        return servers[i];
      }
    }
    return null;
  }

  /**
   * 组内"加载更多"：按时间、ID 和来源组成的全序加载更旧的 100 条。
   * 数据源为本地 DB（首次播种已拉取足够消息，组内分页只读本地）。
   * append 到 this.messages 末尾，buildNotifySections 会自动聚合到已有 section。
   */
  private async loadMoreInGroup(groupKey: string): Promise<void> {
    if (!this.groupEnabled || this.groupLoadingMore.has(groupKey)) {
      return;
    }
    const seq: number = this.loadSeq;
    const keys: string[] = this.getVisibleHistoryKeys();
    let oldest: NotifyMessage | null = null;
    for (let i = 0; i < this.messages.length; i++) {
      const message: NotifyMessage = this.messages[i];
      if (message.group === groupKey && (!oldest || compareNotifyOrder(oldest, message) < 0)) {
        oldest = message;
      }
    }
    if (!oldest) {
      return;
    }
    this.groupLoadingMore = new Set<string>(this.groupLoadingMore).add(groupKey);
    try {
      const PAGE_SIZE: number = 500;
      const older: NotifyMessage[] | null = await MessageCacheStore.loadAllGroupOlder(keys, groupKey, oldest, PAGE_SIZE);
      if (seq !== this.loadSeq || !this.groupEnabled || keys.join('|') !== this.getVisibleHistoryKeys().join('|')) {
        return;
      }
      if (older === null) {
        showToast(this.getUIContext(), $r('app.string.notify_load_failed_retry'));
        return;
      }
      if (older.length > 0) {
        // 去重后 append
        const existingIds: Set<string> = new Set<string>();
        for (let i = 0; i < this.messages.length; i++) {
          existingIds.add(notifyIdentity(this.messages[i]));
        }
        const deduped: NotifyMessage[] = [];
        for (let i = 0; i < older.length; i++) {
          const identity: string = notifyIdentity(older[i]);
          if (!existingIds.has(identity)) {
            deduped.push(older[i]);
            existingIds.add(identity);
          }
        }
        if (deduped.length > 0) {
          this.messages = this.messages.concat(deduped);
          // 若同步刷新正在查询，补读一次，避免旧快照覆盖刚追加的组内页。
          if (this.pageRefreshInFlight) {
            this.pageRefreshPending = true;
          }
        }
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, 'loadMoreInGroup 异常：%{public}s', msg);
    } finally {
      const next = new Set<string>(this.groupLoadingMore);
      next.delete(groupKey);
      this.groupLoadingMore = next;
    }
  }

  /** 平铺态接近底部时按全局时间顺序预读下一批本地历史。 */
  private async loadMoreFlat(): Promise<void> {
    if (!this.indexPageVisible || this.homeTabIndex !== 0 || this.isSearchPreviewVisible() ||
      this.groupEnabled || this.flatLoadingMore || this.messages.length === 0 ||
      this.messages.length >= this.totalCachedCount) {
      return;
    }
    const seq: number = this.loadSeq;
    const keys: string[] = this.getVisibleHistoryKeys();
    const oldest: NotifyMessage = this.messages[this.messages.length - 1];
    this.flatLoadingMore = true;
    this.flatPageFailed = false;
    try {
      const older: NotifyMessage[] | null =
        await MessageCacheStore.loadAllFlatOlder(keys, oldest, FLAT_PAGE_SIZE);
      if (seq !== this.loadSeq || this.groupEnabled || keys.join('|') !== this.getVisibleHistoryKeys().join('|')) {
        return;
      }
      if (older === null) {
        this.flatPageFailed = true;
        return;
      }
      const existing: Set<string> = new Set<string>(this.messages.map((message: NotifyMessage) =>
        notifyIdentity(message)));
      const deduped: NotifyMessage[] = older.filter((message: NotifyMessage) =>
        !existing.has(notifyIdentity(message)));
      if (deduped.length > 0) {
        this.flatPageEntrance.add(deduped);
        this.messages = this.messages.concat(deduped);
        this.flatLoadedLimit = Math.max(this.flatLoadedLimit, this.messages.length);
        if (this.pageRefreshInFlight) {
          this.pageRefreshPending = true;
        }
      } else {
        // 总数与列表不一致时重新查询真实缓存数量，避免错误显示“加载更多”。
        await this.refreshVisibleAfterSyncPage(-1);
        if (seq === this.loadSeq && !this.groupEnabled && this.messages.length < this.totalCachedCount &&
          keys.join('|') === this.getVisibleHistoryKeys().join('|')) {
          this.flatPageFailed = true;
        }
      }
    } catch (err) {
      if (seq === this.loadSeq && !this.groupEnabled && keys.join('|') === this.getVisibleHistoryKeys().join('|')) {
        this.flatPageFailed = true;
      }
      hilog.warn(DOMAIN, TAG, 'loadMoreFlat 异常：%{public}s', err instanceof Error ? err.message : String(err));
    } finally {
      this.flatLoadingMore = false;
    }
  }

  private handleMoreClicked(): void {
    try {
      // 「切换通知服务」弹窗：仅单选视图范围（全部通知/某服务器）。
      // 与详情 Sheet、服务器操作弹窗一致：API 26+ 且开关开启就传入统一的 THICK 材质。
      // 低算力设备即使材质 no-op，也保留系统弹窗的半透明背板；旧系统走轻量模糊。
      const dialogMaterial = getDialogMaterial(this.immersiveLightEnabled);
      this.dialogController = new CustomDialogController({
        builder: ServerSwitchDialog(),
        alignment: DialogAlignment.Center,
        autoCancel: true,
        offset: { dx: 0, dy: 0 },
        cornerRadius: 14,
        systemMaterial: dialogMaterial,
        backgroundColor: dialogMaterial ? Color.Transparent : undefined,
        backgroundBlurStyle: dialogMaterial ? undefined : BlurStyle.COMPONENT_ULTRA_THIN,
      });
      this.dialogController.open();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, 'dialog open 失败：%{public}s', msg);
      showToast(this.getUIContext(), $r('app.string.notify_dialog_open_failed'));
    }
  }

  // 获取 UIAbilityContext（DocumentViewPicker 需要）
  private getAbilityContext(): common.UIAbilityContext | null {
    try {
      const ctx = this.getUIContext().getHostContext();
      return ctx as common.UIAbilityContext;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, 'getHostContext 失败：%{public}s', msg);
      return null;
    }
  }

  /** 导出文件不随页面变化取消；结果提示只属于发起时的可见选择会话。 */
  private canPresentSelectedExportResult(generation: number, request: number, keys: string[], ids: string[]): boolean {
    return this.holdingHandViewMounted && this.indexPageVisible && this.homeTabIndex === 0 && this.isEditing &&
      generation === this.selectionActionGeneration && request === this.selectionRequestSequence &&
      JSON.stringify(keys) === JSON.stringify(this.getVisibleHistoryKeys()) &&
      JSON.stringify(ids) === JSON.stringify(this.selectedIds);
  }

  /** 导出选中消息：文件写入与序列化由 NotifyExportService 处理。 */
  private async exportSelectedMessages(): Promise<void> {
    if (this.exportingSelected || this.selectedIds.length === 0) {
      return;
    }
    // 来源和选择同时固定；普通同步版本更新不撤销本次已受理的导出提示。
    const generation: number = this.selectionActionGeneration;
    const request: number = this.selectionRequestSequence;
    const keys: string[] = this.getVisibleHistoryKeys().slice();
    const ids: string[] = this.selectedIds.slice();
    const uiContext: UIContext = this.getUIContext();
    this.exportingSelected = true;
    try {
      const abilityContext = this.getAbilityContext();
      if (!abilityContext) {
        if (this.canPresentSelectedExportResult(generation, request, keys, ids)) {
          showToast(uiContext, $r('app.string.notify_context_failed'));
        }
        return;
      }
      const count: number =
        await NotifyExportService.exportSelected(abilityContext, keys, ids);
      if (!this.canPresentSelectedExportResult(generation, request, keys, ids)) return;
      if (count < 0) {
        showToast(uiContext, $r('app.string.notify_device_unregistered'));
      } else if (count > 0) {
        showToast(uiContext, $r('app.string.notify_exported_count', count), 1500);
      }
    } catch (err) {
      const message: string = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '导出选中消息失败：%{public}s', message);
      if (this.canPresentSelectedExportResult(generation, request, keys, ids)) {
        showToast(uiContext, $r('app.string.notify_export_failed'));
      }
    } finally {
      // 单次导出持续到真实操作结束；离页不提前解锁，避免并发打开保存流程。
      this.exportingSelected = false;
    }
  }
}
