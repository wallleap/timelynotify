import { NotifyView } from '../views/NotifyView';
import { MineView } from '../views/MineView';
import { ServerView } from '../views/ServerView';
import {
  KEY_CUTOUT_LEFT_VP,
  KEY_CUTOUT_RIGHT_VP,
  KEY_IMMERSIVE_LIGHT_ENABLED,
  resolveBlurStyle,
  shouldUseSystemMaterialPath
} from '../utils/ImmersiveUtil';
import { hdsMaterial, HdsTabs, HdsTabsController } from '@kit.UIDesignKit';
import { mediaquery } from '@kit.ArkUI';
import {
  KEY_HOME_TAB_INDEX,
  KEY_INDEX_PAGE_VISIBLE,
  KEY_LANGUAGE_REFRESH_SIGNAL,
  KEY_NOTIFY_EDITING,
  KEY_NOTIFY_SEARCH_BACK_ACTIVE,
  KEY_NOTIFY_SEARCH_BACK_SIGNAL,
  KEY_NOTIFY_SYNC_PROGRESS,
  KEY_WINDOW_HEIGHT_VP,
  KEY_WINDOW_WIDTH_VP
} from '../common/Constant';
import { NotifySyncService } from '../services/NotifySyncService';
import { AntiPeepService } from '../services/AntiPeepService';

// 重叠式导航栏高度用于通知状态的可见区域避让。
const STANDARD_TAB_BAR_HEIGHT: number = 56;
const FLOATING_TAB_BAR_HEIGHT: number = 64;
// 无导航指示条时对应悬浮导航栏的 padding_level8 底距。
const FLOATING_TAB_BAR_DEFAULT_MARGIN: number = 16;
// 手机横屏高度成为主要约束：700vp 已足够容纳侧栏和列表，矮窗口改用侧栏释放底部空间。
// Pura X View 横屏约 744vp，虽未达到 750vp 详情断点，仍应使用同一紧凑导航形态。
const COMPACT_LANDSCAPE_MIN_WIDTH: number = 700;
const COMPACT_LANDSCAPE_MAX_HEIGHT: number = 500;
const COMPACT_LANDSCAPE_TITLE_TOP_INSET: number = 12;
const WIDE_SCREEN_MIN_WIDTH: number = 1440;

// 底部 Tab 项定义
interface TabItem {
  title: string | Resource;
  icon: Resource;
  iconActive: Resource;
}

@Entry
@Component
struct Index {
  @StorageProp('navBarHeight') navBarHeight: number = 0;
  @StorageProp('statusBarHeight') statusBarHeight: number = 0;
  // 横屏左右挖孔宽度由 EntryAbility 同步；普通设备为 0，不影响既有布局。
  @StorageProp(KEY_CUTOUT_LEFT_VP) cutoutLeftVp: number = 0;
  @StorageProp(KEY_CUTOUT_RIGHT_VP) cutoutRightVp: number = 0;
  // 主窗口尺寸由 EntryAbility 同步；矮横屏在 1440vp 前也切换侧边导航，避免底部 Tab 挤占正文。
  @StorageProp(KEY_WINDOW_WIDTH_VP) windowWidthVp: number = 0;
  @StorageProp(KEY_WINDOW_HEIGHT_VP) windowHeightVp: number = 0;
  // 沉浸光感用户开关（API 26+ 生效；MineView Toggle 切换后经 AppStorage 同步，此处自动重渲染切换分支）
  @StorageProp(KEY_IMMERSIVE_LIGHT_ENABLED) immersiveLightEnabled: boolean = true;
  // 当前选中 Tab：经 @StorageLink 双向同步到 AppStorage，NotifyView 通过 @Watch 监听以在切走时退出多选模式
  @StorageLink(KEY_HOME_TAB_INDEX) @Watch('onTabRequested') currentIndex: number = 0;
  // 底栏视觉选中态提前跟随 HdsTabs 动画；业务状态仍在切换完成后同步。
  @State barSelectedIndex: number = 0;
  // 通知页多选编辑态（NotifyView 经 @StorageLink 写入）：onBackPress 据此拦截系统返回
  @StorageLink(KEY_NOTIFY_EDITING) notifyIsEditing: boolean = false;
  // 语言切换信号（LanguageService 切换成功后自增）：翻转重建纪元，强制主页整树重挂载
  @StorageLink(KEY_LANGUAGE_REFRESH_SIGNAL) @Watch('onLanguageRefreshed') languageRefreshSignal: number = 0;
  // 重建纪元：build 内 if/else 按奇偶互切，达成整树销毁重建；Tab 索引等状态经 AppStorage 保留
  @State languageEpoch: number = 0;
  // 包含搜索入场和退场，防止动画期间再次返回直接退出应用。
  @StorageProp(KEY_NOTIFY_SEARCH_BACK_ACTIVE) notifySearchBackActive: boolean = false;
  @StorageProp(KEY_NOTIFY_SYNC_PROGRESS) syncProgress: string = '';
  // ─── 一多适配三形态：窗口断点经 mediaquery 监听实时刷新 ───
  // <750vp 单栏：默认底部 Tabs，手机矮横屏也会改用侧边导航，详情为半模态 Sheet；
  // 750~1440vp 双栏：默认底部 Tabs，手机矮横屏改用侧边导航释放纵向空间；
  // ≥1440vp 三栏：左侧侧边导航栏，内容占剩余宽度（详情面板仍在 NotifyView 内最右）
  @State isWideScreen: boolean = false;
  private wideScreenListener: mediaquery.MediaQueryListener | undefined = undefined;
  private hdsController: HdsTabsController = new HdsTabsController();
  private hdsSelectedIndex: number = 0;
  // 独立路由覆盖主页时不启用防窥；Sheet/弹窗不离开主页，继续跟随当前 Tab。
  private pageVisible: boolean = false;
  // Tab 数据
  private tabs: TabItem[] = [
    {
      title: $r('app.string.index_tab_notify'),
      icon: $r('app.media.notify'),
      iconActive: $r('app.media.notify_active')
    },
    {
      title: $r('app.string.index_tab_server'),
      icon: $r('app.media.server'),
      iconActive: $r('app.media.server_active')
    },
    {
      title: $r('app.string.index_tab_mine'),
      icon: $r('app.media.mine'),
      iconActive: $r('app.media.mine_active')
    },
  ];

  @Builder
  tabBuilder(item: TabItem, index: number) {
    Column({ space: 4 }) {
      Stack({ alignContent: Alignment.TopEnd }) {
        Image(this.barSelectedIndex === index ? item.iconActive : item.icon)
          .width(24)
          .height(24)
          .fillColor(
            this.barSelectedIndex === index ? $r('app.color.color_brand') : $r('app.color.color_text_hint'))
          .draggable(false);
        if (index === 0 && this.syncProgress.length > 0) {
          LoadingProgress()
            .width(9)
            .height(9)
            .color($r('app.color.color_brand'));
        }
      }
      .width(24)
      .height(24);
      Text(item.title)
        .fontSize(12)
        .fontColor(
          this.barSelectedIndex === index ? $r('app.color.color_brand') : $r('app.color.color_text_hint'));
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  tabsContent(bottomInset: number) {
    TabContent() {
      NotifyView({ statusBottomInset: bottomInset });
    }
    .tabBar(this.tabBuilder(this.tabs[0], 0));

    TabContent() {
      ServerView()
    }
    .tabBar(this.tabBuilder(this.tabs[1], 1));

    TabContent() {
      MineView()
    }
    .tabBar(this.tabBuilder(this.tabs[2], 2))
  }

  // ─── 宽屏侧边导航项：图标 + 标题纵排（与底部 Tab 栏样式一致），停靠在窄栏底部便于触达 ───
  @Builder
  sideNavItem(item: TabItem, index: number) {
    Column({ space: 4 }) {
      Stack({ alignContent: Alignment.TopEnd }) {
        Image(this.currentIndex === index ? item.iconActive : item.icon)
          .width(24)
          .height(24)
          .fillColor(
            this.currentIndex === index ? $r('app.color.color_brand') : $r('app.color.color_text_hint'))
          .draggable(false);
        if (index === 0 && this.syncProgress.length > 0) {
          LoadingProgress()
            .width(9)
            .height(9)
            .color($r('app.color.color_brand'));
        }
      }
      .width(24)
      .height(24);
      Text(item.title)
        .fontSize(12)
        .fontColor(
          this.currentIndex === index ? $r('app.color.color_brand') : $r('app.color.color_text_hint'));
    }
    .width('100%')
    .height(56)
    .justifyContent(FlexAlign.Center)
    .borderRadius(20)
    .backgroundColor(this.currentIndex === index ? $r('app.color.color_bg_selected_glass') : Color.Transparent)
    .onClick(() => {
      this.selectSideTab(index);
    })
  }

  // ─── 宽屏分栏布局：窄侧边栏（导航项沉底，方便手够到）+ 右侧内容区 ───
  @Builder
  wideScreenLayout() {
    Row() {
      Column({ space: 8 }) {
        this.sideNavItem(this.tabs[0], 0);
        this.sideNavItem(this.tabs[1], 1);
        this.sideNavItem(this.tabs[2], 2);
      }
      // 侧栏背景延伸进挖孔区，同时按挖孔宽度外扩轨道；扣除左右 padding 后导航项仍保持 72vp 宽。
      .width(96 + this.cutoutLeftVp)
      .height('100%')
      .padding({ left: 12 + this.cutoutLeftVp, right: 12, bottom: 16 + this.navBarHeight })
      .justifyContent(FlexAlign.End)
      .backgroundColor($r('app.color.color_bg_navigation'))

      // 内容区：复用窄屏三个视图，占满剩余宽度
      //（通知 Tab 的详情面板由 NotifyView 内部再分栏，贴最右侧）
      Column() {
        if (this.currentIndex === 0) {
          NotifyView({
            statusBottomInset: this.navBarHeight,
            compactLandscapeDetailWidthVp: this.compactLandscapeDetailWidth()
          });
        } else if (this.currentIndex === 1) {
          ServerView()
        } else {
          MineView()
        }
      }
      .layoutWeight(1)
      .height('100%')
      .padding({ right: this.cutoutRightVp })
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.compactLandscapeTopInset() })
    .backgroundColor($r('app.color.color_bg_page'))
  }

  aboutToAppear(): void {
    AntiPeepService.start();
    this.barSelectedIndex = this.currentIndex;
    NotifySyncService.getInstance().setTabIndex(this.currentIndex);
    // 一多：≥1440vp（对齐官方 xl 断点）进入三栏形态：左侧侧边导航 + 内容占剩余宽度；
    // 750~1440vp 双栏形态默认沿用底部 Tabs；矮横屏由 useSideNavigation 额外切换侧边导航，
    // 700~750vp 的窄横屏仍保持单栏详情，但同样使用侧边导航释放高度。
    // 使用 UIContext.getMediaQuery()，顶层 mediaquery.matchMediaSync 已弃用
    this.wideScreenListener = this.getUIContext().getMediaQuery()
      .matchMediaSync(`(min-width: ${WIDE_SCREEN_MIN_WIDTH}vp)`);
    this.isWideScreen = this.wideScreenListener.matches;
    this.wideScreenListener.on('change', (result: mediaquery.MediaQueryResult) => {
      this.isWideScreen = result.matches;
    });
  }

  /** 根页面销毁时释放应用生命周期，独立路由显隐通过页面范围暂停防窥。 */
  aboutToDisappear(): void {
    this.pageVisible = false;
    AppStorage.setOrCreate(KEY_NOTIFY_SEARCH_BACK_ACTIVE, false);
    this.wideScreenListener?.off('change');
    AntiPeepService.stop();
  }

  // 页面显隐：router 跳转其它页面（如服务器设置页）/应用退后台时触发 onPageHide，
  // 返回/回前台时触发 onPageShow。Tab 内子组件感知不到页面级显隐（不会触发 aboutToDisappear），
  // 经 AppStorage 同步给 NotifyView 用于刷新可见数据；同步本身由 Ability 生命周期管理。
  onPageShow(): void {
    this.pageVisible = true;
    this.updateAntiPeepScope(this.currentIndex);
    AppStorage.setOrCreate(KEY_INDEX_PAGE_VISIBLE, true);
  }

  onPageHide(): void {
    this.pageVisible = false;
    this.updateAntiPeepScope(this.currentIndex);
    AppStorage.setOrCreate(KEY_INDEX_PAGE_VISIBLE, false);
  }

  /** AppStorage 外部切换 Tab 时同步 HdsTabs 的控制器，降级 Tabs 则由 index 属性响应。 */
  private onTabRequested(): void {
    this.barSelectedIndex = this.currentIndex;
    this.updateAntiPeepScope(this.currentIndex);
    NotifySyncService.getInstance().setTabIndex(this.currentIndex);
    if (shouldUseSystemMaterialPath(this.immersiveLightEnabled) && this.hdsSelectedIndex !== this.currentIndex) {
      this.hdsSelectedIndex = this.currentIndex;
      this.hdsController.changeIndex(this.currentIndex);
    }
  }

  /** 应用内语言切换后整树重建：$r 引用与 NotifyView 等物化字符串统一按新语言重新计算。 */
  private onLanguageRefreshed(): void {
    this.languageEpoch++;
  }

  /** 仅通知和服务 Tab 启用防窥；我的、设置及 SharePage 均排除。 */
  private updateAntiPeepScope(index: number): void {
    AntiPeepService.setPageActive(this.pageVisible && (index === 0 || index === 1));
  }

  /** 横屏根内容统一避开左右挖孔；背景仍延伸到屏边，只有交互内容内收。 */
  private horizontalCutoutPadding(): Padding {
    return { left: this.cutoutLeftVp, right: this.cutoutRightVp };
  }

  /** 宽屏侧边导航切换 Tab：先同步 hdsSelectedIndex，避免 @Watch 回调对未挂载的 HdsTabs 控制器调用 changeIndex。 */
  private selectSideTab(index: number): void {
    if (index === this.currentIndex) {
      return;
    }
    this.hdsSelectedIndex = index;
    this.currentIndex = index;
  }

  // 系统返回拦截：通知页先退出搜索或多选，搜索动画期间继续消费返回；
  // 返回 true 表示事件已消费，false 走默认返回行为（退出应用）
  onBackPress(): boolean {
    if (this.currentIndex === 0 && this.notifySearchBackActive) {
      const signal: number = AppStorage.get<number>(KEY_NOTIFY_SEARCH_BACK_SIGNAL) ?? 0;
      AppStorage.setOrCreate(KEY_NOTIFY_SEARCH_BACK_SIGNAL, signal + 1);
      return true;
    }
    if (this.currentIndex === 0 && this.notifyIsEditing) {
      // 置 false 后经 @StorageLink 同步回 NotifyView，等价于 exitEditMode
      this.notifyIsEditing = false;
      return true;
    }
    return false;
  }

  /** 手机横屏的短窗口：宽度已够双栏但高度不足时，侧边导航比底部 Tab 更能保留正文空间。 */
  private isCompactLandscape(): boolean {
    return this.windowWidthVp >= COMPACT_LANDSCAPE_MIN_WIDTH &&
      this.windowWidthVp < WIDE_SCREEN_MIN_WIDTH &&
      this.windowHeightVp > 0 &&
      this.windowHeightVp <= COMPACT_LANDSCAPE_MAX_HEIGHT &&
      this.windowWidthVp > this.windowHeightVp;
  }

  /** 宽屏 breakpoint 与手机矮横屏共用同一套侧边导航实现。 */
  private useSideNavigation(): boolean {
    return this.isWideScreen || this.isCompactLandscape();
  }

  /** 手机横屏隐藏状态栏后仍保留一级标题的上边距；降级标题栏自身贴顶，不再外移。 */
  private compactLandscapeTopInset(): number {
    return this.isCompactLandscape() && this.statusBarHeight === 0 &&
      shouldUseSystemMaterialPath(this.immersiveLightEnabled) ? COMPACT_LANDSCAPE_TITLE_TOP_INSET : 0;
  }

  /** 矮横屏分栏边界按整块屏幕半宽；右侧挖孔预留条从详情半宽内扣除。 */
  private compactLandscapeDetailWidth(): number {
    if (!this.isCompactLandscape()) {
      return 0;
    }
    return Math.max(0, this.windowWidthVp / 2 - this.cutoutRightVp);
  }

  build() {
    // 语言切换后翻转 if/else 分支销毁重建整棵视图树，
    // 保证底栏标签、页面文案及物化字符串全部切到新语言（无残留、无需重启应用）
    if (this.languageEpoch % 2 === 0) {
      this.mainContent();
    } else {
      this.mainContent();
    }
  }

  /** 主内容三种形态：侧边导航 / HdsTabs 悬浮胶囊 / 标准 Tabs 降级。 */
  @Builder
  private mainContent() {
    if (this.useSideNavigation()) {
      // ─── 宽屏或手机矮横屏：侧边导航 + 内容区分栏 ───
      this.wideScreenLayout();
    } else if (shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
      // ─── API 26+: HdsTabs 悬浮胶囊 + systemMaterialEffect 沉浸光感 ───
      Column() {
        HdsTabs({ controller: this.hdsController }) {
          this.tabsContent(FLOATING_TAB_BAR_HEIGHT +
            (this.navBarHeight > 0 ? this.navBarHeight : FLOATING_TAB_BAR_DEFAULT_MARGIN));
        }
        // 语言或 1440vp 导航形态重建后恢复用户所在 Tab。HdsTabs 不接受 index 初始值，
        // 新实例内部总是先落在第一项，因此不能仅凭 hdsSelectedIndex 与 currentIndex 相同就跳过恢复。
        .onAppear(() => {
          this.hdsSelectedIndex = this.currentIndex;
          if (this.currentIndex !== 0) {
            this.hdsController.changeIndex(this.currentIndex);
          }
        })
        .barOverlap(true)
        .barPosition(BarPosition.End)
        .barFloatingStyle({
          // 官方最佳实践：无手势条设备（navBarHeight=0）兜底 padding_level8，避免悬浮胶囊贴底
          barBottomMargin: this.navBarHeight > 0 ? this.navBarHeight : $r('sys.float.padding_level8'),
          systemMaterialEffect: {
            materialType: hdsMaterial.MaterialType.ADAPTIVE,
            materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
          }
        })
        .onSelected((index: number) => {
          // 手势确定目标后即更新底栏；不提前触发通知同步等业务状态切换。
          this.barSelectedIndex = index;
          // 视觉切向“我的”时就暂停，避免等待 Tab 动画期间仍弹出蒙层。
          this.updateAntiPeepScope(index);
        })
        .onChange((index: number) => {
          this.hdsSelectedIndex = index;
          this.barSelectedIndex = index;
          this.updateAntiPeepScope(index);
          this.currentIndex = index;
          NotifySyncService.getInstance().setTabIndex(index);
        })
      }
      .padding(this.horizontalCutoutPadding())
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.color_bg_page'))
    } else {
      // ─── API < 26: 标准 Tabs + 自定义顶栏（barBackgroundBlurStyle 降级）───
      Column() {
        Tabs({ barPosition: BarPosition.End, index: this.currentIndex }) {
          this.tabsContent(STANDARD_TAB_BAR_HEIGHT + this.navBarHeight);
        }
        .barMode(BarMode.Fixed)
        .barWidth('100%')
        .barHeight(STANDARD_TAB_BAR_HEIGHT + this.navBarHeight)
        .animationDuration(300)
        .barOverlap(true)
        .barBackgroundBlurStyle(resolveBlurStyle('bar')!)
        .barBackgroundColor($r('app.color.color_bg_glass'))
        .onChange((index: number) => {
          this.barSelectedIndex = index;
          this.updateAntiPeepScope(index);
          this.currentIndex = index;
          NotifySyncService.getInstance().setTabIndex(index);
        })
      }
      .padding(this.horizontalCutoutPadding())
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.color_bg_navigation'))
    }
  }
}
