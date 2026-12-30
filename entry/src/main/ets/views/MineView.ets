import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { ThemeService } from '../services/ThemeService';
import { DonationService } from '../services/DonationService';
import { HoldingHandService } from '../services/HoldingHandService';
import { DOMAIN, KEY_HOME_TAB_INDEX, KEY_INDEX_PAGE_VISIBLE } from '../common/Constant';
import {
  getBottomContentClearance,
  KEY_IMMERSIVE_LIGHT_ENABLED,
  resolveBlurStyle,
  shouldUseSystemMaterialPath,
  supportsImmersiveMaterial
} from '../utils/ImmersiveUtil';
import { hdsMaterial, HdsNavigation, HdsNavigationTitleMode, ScrollEffectType } from '@kit.UIDesignKit';
import { NotifySettingsSection } from '../components/minesections/NotifySettingsSection';
import { WatchSyncSection } from '../components/minesections/WatchSyncSection';
import { AppInfoSection } from '../components/minesections/AppInfoSection';
import { AboutSection } from '../components/minesections/AboutSection';
import { AboutFooter } from '../components/minesections/AboutFooter';
import { DonationSection } from '../components/minesections/DonationSection';
import { SettingArrow } from '../components/settings/SettingArrow';
import showToast from '../components/showToast';

// 捐赠功能总开关：关闭后不检测 IAP 环境也不渲染入口；开启后在支持 IAP 的环境才展示捐赠板块。
const DONATION_ENABLED: boolean = true;

// 系统通知权限读取状态；本地订阅开关不参与判断。
enum NotificationPermissionStatus {
  LOADING,
  ENABLED,
  DISABLED,
  ERROR
}

// 我的页 - 展示个人设置入口
@Component
export struct MineView {
  // 主页按底部或侧边导航形态传入的底部遮挡。
  @Prop statusBottomInset: number = 0;
  // 握姿只交换标题与主题切换器的位置，不改变主题选项顺序。
  @State holdingLeft: boolean = false;
  // 换侧时先淡出标题与主题切换器，再在新侧淡入。
  @State handOpacity: number = 1;
  @State handSwitching: boolean = false;
  @State fallbackTitleBarBottom: number = -1;
  @State scrollTop: number = -1;
  // 顶部卡片展示的系统通知权限状态。
  @State notificationPermissionStatus: NotificationPermissionStatus = NotificationPermissionStatus.LOADING;
  // 页面或 Tab 重新可见时刷新权限，避免从系统设置返回后展示旧状态。
  @StorageProp(KEY_HOME_TAB_INDEX) @Watch('onHomeTabIndexChanged') homeTabIndex: number = 0;
  @StorageProp(KEY_INDEX_PAGE_VISIBLE) @Watch('onIndexPageVisibleChanged') indexPageVisible: boolean = true;
  // 状态栏/导航条高度（vp），EntryAbility 沉浸式布局初始化时写入 AppStorage（键值见 ImmersiveUtil）
  @StorageProp('statusBarHeight') statusBarHeight: number = 36;
  @StorageProp('navBarHeight') navBarHeight: number = 0;
  // 沉浸光感开关值（API 26+ 生效；EntryAbility 启动时从 Preferences 写入 AppStorage）：
  // 入口行状态文本与各页面渲染分支均读此权威值；切换走 Dialog → 重启确认 → 重启应用生效
  @StorageProp(KEY_IMMERSIVE_LIGHT_ENABLED) immersiveLightEnabled: boolean = true;
  // 与“个性化设置”的 Select 共用页面状态；持久化仍由 ThemeService 负责。
  @StorageLink('color_mode') colorModeKey: string = 'system';
  // 主题三选项的 Symbol 图标（顺序与 COLOR_MODE_KEYS 一致）
  private readonly COLOR_MODE_ICONS: Resource[] = [
    $r('sys.symbol.moon_fill'),
    $r('sys.symbol.sun_max_fill'),
    $r('sys.symbol.circle_lefthalf_inset_filled'),
  ];
  // 主题三选项的持久化键值（顺序与 COLOR_MODE_ICONS 一致）
  private readonly COLOR_MODE_KEYS: string[] = ['dark', 'light', 'system'];
  // 官方结构：Scroll 绑定自己的 Scroller 实例，供 HdsNavigation.bindToScrollable 用
  private scroller: Scroller = new Scroller();
  // 多次刷新并发时只采纳最后一次结果，避免旧查询覆盖从设置页返回后的新状态。
  private permissionQueryId: number = 0;
  // 防止重复点击权限卡片同时拉起多个系统设置窗口。
  private notificationSettingsOpening: boolean = false;
  private holdingHandViewMounted: boolean = false;
  private requestedHoldingLeft: boolean = false;
  private handInitialized: boolean = false;
  // 捐赠板块是否可用（华为 IAP 环境检查结果）
  @State donationSupported: boolean = false;
  // 代次使离页后的动画结束回调失效；单帧定时器只用于换侧后的布局提交。
  private handAnimationGeneration: number = 0;
  private handFrameTimer: number = -1;

  aboutToAppear() {
    this.holdingHandViewMounted = true;
    this.updateHoldingHandSubscription();
    this.refreshColorMode();
    this.refreshNotificationPermission();
    if (DONATION_ENABLED) {
      this.refreshDonationSupported();
    }
  }

  // 捐赠板块依赖华为 IAP 环境（目前仅中国大陆），不支持时整块不渲染，避免留下空白间距。
  private async refreshDonationSupported(): Promise<void> {
    const ctx: common.UIAbilityContext | null = ThemeService.getAbilityContext(this.getUIContext());
    if (!ctx) {
      this.donationSupported = false;
      return;
    }
    this.donationSupported = await DonationService.isEnvironmentSupported(ctx);
  }

  aboutToDisappear(): void {
    this.holdingHandViewMounted = false;
    this.cancelHoldingHandAnimation();
    HoldingHandService.stop('mine');
  }

  /** 我的 Tab 可见时注册，关闭其它页面的监听不会影响当前消费者。 */
  private updateHoldingHandSubscription(): void {
    if (!this.holdingHandViewMounted || !this.indexPageVisible || this.homeTabIndex !== 2) {
      this.cancelHoldingHandAnimation();
      HoldingHandService.stop('mine');
      return;
    }
    HoldingHandService.start((left: boolean): void => { this.receiveHoldingHand(left); }, 'mine');
  }

  /** 初次订阅直接同步；只有可见期间真正的握姿变化才播放换侧动画。 */
  private receiveHoldingHand(left: boolean): void {
    this.requestedHoldingLeft = left;
    if (!this.handInitialized) {
      this.handInitialized = true;
      this.holdingLeft = left;
      return;
    }
    this.applyHoldingHandSide();
  }

  /** 淡出后换侧，并合并快速连续握姿，始终收敛到最新一侧。 */
  private applyHoldingHandSide(): void {
    if (!this.holdingHandViewMounted || !this.indexPageVisible || this.homeTabIndex !== 2 ||
      this.handSwitching || this.holdingLeft === this.requestedHoldingLeft) {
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
        this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut, onFinish: () => {
          if (generation !== this.handAnimationGeneration) return;
          this.handSwitching = false;
          this.applyHoldingHandSide();
        } }, () => {
          this.handOpacity = 1;
        });
      }, 16);
    } }, () => { this.handOpacity = 0; });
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
  }

  // 系统通知权限卡片：点击整张卡片进入系统设置。
  @Builder
  notificationPermissionCard() {
    Row({ space: 14 }) {
      // 只给铃铛提供状态色底座，整张卡片仍保持与设置项一致的中性玻璃背景。
      Row() {
        Image(this.notificationPermissionStatus === NotificationPermissionStatus.ENABLED
          ? $r('app.media.bell_check') : $r('app.media.bell_off'))
          .width(24)
          .height(24)
          .fillColor(this.notificationPermissionStatus === NotificationPermissionStatus.ENABLED
            ? $r('app.color.color_success') : this.notificationPermissionStatus === NotificationPermissionStatus.DISABLED
              ? $r('app.color.color_error') : $r('app.color.color_warning'));
      }
      .width(44)
      .height(44)
      .justifyContent(FlexAlign.Center)
      .borderRadius(22)
      .backgroundColor(this.notificationPermissionStatus === NotificationPermissionStatus.ENABLED
        ? $r('app.color.color_success_bg') : this.notificationPermissionStatus === NotificationPermissionStatus.DISABLED
          ? $r('app.color.color_notification_permission_error_bg') : Color.Transparent);
      Column({ space: 4 }) {
        Text(this.notificationPermissionStatus === NotificationPermissionStatus.ENABLED
          ? $r('app.string.mineview_permission_enabled') :
          this.notificationPermissionStatus === NotificationPermissionStatus.DISABLED
            ? $r('app.string.mineview_permission_disabled') :
            this.notificationPermissionStatus === NotificationPermissionStatus.ERROR
              ? $r('app.string.mineview_permission_error') : $r('app.string.mineview_permission_loading'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.notificationPermissionStatus === NotificationPermissionStatus.ENABLED
            ? $r('app.color.color_success') : this.notificationPermissionStatus === NotificationPermissionStatus.DISABLED
              ? $r('app.color.color_error') : $r('app.color.color_warning'));
        Text(this.notificationPermissionStatus === NotificationPermissionStatus.ENABLED
          ? $r('app.string.mineview_permission_enabled_desc')
          : this.notificationPermissionStatus === NotificationPermissionStatus.DISABLED
            ? $r('app.string.mineview_permission_disabled_desc')
            : this.notificationPermissionStatus === NotificationPermissionStatus.ERROR
              ? $r('app.string.mineview_permission_error_desc')
              : $r('app.string.mineview_permission_loading_desc'))
          .fontSize(13)
          .fontColor($r('app.color.color_text_secondary'));
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1);
      SettingArrow();
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding(16)
    .backgroundBlurStyle(resolveBlurStyle('bar')!)
    .backgroundColor($r('app.color.color_bg_surface_glass'))
    .borderRadius(12)
    .onClick(() => this.openNotificationSettings());
  }

  // 降级顶栏：低版本 SDK 手工 Stack 叠层，blurStyle + 半透明底色实现毛玻璃
  @Builder
  fallbackTitleBar() {
    Row() {
      // 标题居左
      Text($r('app.string.mineview_title')).fontSize(24).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.color_text_primary'));
      Blank();
      // 右侧主题切换器（跟随系统/浅色/深色）
      this.colorModeSelector();
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .direction(this.holdingLeft ? Direction.Rtl : Direction.Ltr)
    .opacity(this.handOpacity)
    .hitTestBehavior(this.handSwitching ? HitTestMode.None : HitTestMode.Default)
    .padding({
      left: 16,
      right: 16,
      top: 16 + this.statusBarHeight,
      bottom: 16
    })
    // blurStyle 只做模糊不调色 → 必须叠加半透明底色才看得到毛玻璃
    .backgroundBlurStyle(resolveBlurStyle('bar')!)
    .backgroundColor($r('app.color.color_bg_glass'))
    .onAreaChange((_old: Area, area: Area) => {
      const bottom: number = (area.globalPosition.y as number) + (area.height as number);
      if (bottom >= 0 && bottom !== this.fallbackTitleBarBottom) {
        this.fallbackTitleBarBottom = bottom;
      }
    });
  }

  // 顶栏右侧主题切换器：三段纯图标（跟随系统/浅色/深色），选中项圆形高亮底
  @Builder
  colorModeSelector() {
    Row({ space: 4 }) {
      ForEach(this.COLOR_MODE_ICONS, (icon: Resource, idx: number) => {
        Row() {
          SymbolGlyph(icon)
            .fontSize(18)
            .fontColor([this.COLOR_MODE_KEYS[idx] === this.colorModeKey ? $r('app.color.color_brand') :
              $r('app.color.color_text_tertiary')])
        }
        .width(32)
        .height(32)
        .borderRadius(16)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.COLOR_MODE_KEYS[idx] === this.colorModeKey ? $r('app.color.color_state_brand_selected') :
          Color.Transparent)
        .onClick(() => {
          const key: string = this.COLOR_MODE_KEYS[idx];
          this.colorModeKey = key;
          ThemeService.applyColorMode(key, this.getUIContext());
        })
      }, (_icon: Resource, idx: number) => `color_mode_${idx}`)
    }
    .alignItems(VerticalAlign.Center)
    // 容器换侧时仍保持深色、浅色、跟随系统的原有排列。
    .direction(Direction.Ltr)
  }

  // HDS 顶栏自定义内容（塞入 HdsNavigation.titleBar.content.stackBuilder）。
  // 状态栏避让由 titleBar 级 avoidLayoutSafeArea: true 负责（系统将内容整体下移 statusBarHeight）；
  // 此处 padding 只留纯视觉余量，不得再叠加 statusBarHeight（titleBar 高度固定，会溢出裁剪 → 文字消失）。
  @Builder
  customTitleContent() {
    Row() {
      // 标题居左
      Text($r('app.string.mineview_title'))
        .fontSize(24)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.color_text_primary'));
      Blank();
      // 右侧主题切换器（跟随系统/浅色/深色）
      this.colorModeSelector();
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .direction(this.holdingLeft ? Direction.Rtl : Direction.Ltr)
    .opacity(this.handOpacity)
    .hitTestBehavior(this.handSwitching ? HitTestMode.None : HitTestMode.Default)
    .padding({
      left: 16,
      right: 16,
      top: 16,
      bottom: 16
    });
  }

  // MineView 滚动内容主体（卡片列表），两条渲染路径共用
  @Builder
  scrollBody() {
    Scroll(this.scroller) {
      Column({ space: 16 }) {
        // HDS 自动避让标题栏；自绘叠层按实测重叠距离占位，Column 的 space 提供视觉间距。
        Row()
          .width('100%')
          .height(shouldUseSystemMaterialPath(this.immersiveLightEnabled) ? 0 :
            (this.fallbackTitleBarBottom >= 0 && this.scrollTop >= 0
              ? Math.max(0, this.fallbackTitleBarBottom - this.scrollTop) : 0));

        // 顶部直接展示系统通知权限状态，不混入应用内订阅偏好。
        this.notificationPermissionCard();

        // 手表仅在用户明确授权后接收脱敏的本地通知快照。
        WatchSyncSection();

        // 通知设置板块：应用内订阅开关独立于顶部系统权限卡片，导出通知单独成卡片
        NotifySettingsSection();

        // 信息板块（构建信息 + 推送 Token）
        AppInfoSection();

        // 关于板块（检测更新 / 开源代码 / 隐私协议 / 反馈问题）
        AboutSection();

        // 捐赠板块（一次性捐赠 / 持续支持）
        if (DONATION_ENABLED && this.donationSupported) {
          DonationSection();
        }

        // 底部版本与备案信息
        AboutFooter();

        // 底部占位随内容一起滚动，并按实际导航形态计算；侧边导航不再预留底部 Tab 高度。
        Row().width('100%').height(getBottomContentClearance(this.statusBottomInset, this.navBarHeight));
      }.width('100%') // 左右避让边距（顶/底避让由首尾占位实现）
      .padding({ left: 16, right: 16 });
    }
    .align(Alignment.TopStart)
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .width('100%')
    .onAreaChange((_old: Area, area: Area) => {
      const top: number = area.globalPosition.y as number;
      if (top !== this.scrollTop) {
        this.scrollTop = top;
      }
    })
    // ⚠️ 官方 HDS 动态模糊必配：Scroll 不裁剪溢出，卡片才能向上穿出至 titleBar 背面被材质采样
    .clip(false);
  }

  build() {
    if (shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
      // ─── API 26+: HdsNavigation 原生沉浸光感（titleBar 内置 systemMaterialEffect）───
      HdsNavigation() {
        this.scrollBody();
      }
      .titleBar({
        enableComponentSafeArea: true,
        // ⚠️ stackBuilder 全自定义区域系统不做状态栏避让（系统 mainTitle 槽位才自带避让），
        // 必须显式开启 avoidLayoutSafeArea，titleBar 内容整体下移 statusBarHeight，总高自动变为 statusBarHeight+56；
        // stackBuilder 内部不要再手工加 statusBarHeight（titleBar 高度固定会溢出裁剪）
        avoidLayoutSafeArea: true,
        content: {
          // 自定义整段标题区：居左 24vp「我的」大字 + 右侧主题切换器
          stackBuilder: (): void => {
            this.customTitleContent();
          },
        },
        style: {
          // 滚动到顶栏下方时触发 GradientBlur 渐变模糊：采样下层内容做动态光感模糊
          scrollEffectOpts: {
            enableScrollEffect: true,
            scrollEffectType: ScrollEffectType.GRADIENT_BLUR
          },
          systemMaterialEffect: {
            materialType: hdsMaterial.MaterialType.ADAPTIVE,
            // 官方推荐 ADAPTIVE：系统按设备算力自适应档位，避免低端机卡顿/发热
            //（EXQUISITE 需 getSystemMaterialTypes() 检测支持后才可硬编码）
            materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
          },
        }
      })
      .hideBackButton(true)
      .titleMode(HdsNavigationTitleMode.MINI)
      // 强制单栏 Stack：容器 ≥600vp 时 Auto 模式会切 Split（navBar 240vp + 空白内容区），平板必现异常
      .mode(NavigationMode.Stack)
      // 官方：绑定 Scroll 滚动 → scrollEffectOpts 才会根据滚动偏移激活 GradientBlur 渐变模糊
      .bindToScrollable([this.scroller])
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.color_bg_page'));
    } else {
      // ─── API < 26: Stack + 手工顶栏叠层（backgroundBlurStyle 降级）───
      Column() {
        Stack({ alignContent: Alignment.Top }) {
          this.scrollBody();
          // 顶栏层（上层）：blurStyle + 半透明底色糊住下层滚动内容
          this.fallbackTitleBar();
        }.width('100%').layoutWeight(1);
      }
      .width('100%').height('100%')
      .backgroundColor($r('app.color.color_bg_page'));
    }
  }

  // 读取持久化的主题偏好并回填共享状态（EntryAbility 启动时已应用过一次，此处仅同步 UI）。
  private async refreshColorMode(): Promise<void> {
    const v: string = await PreferencesUtil.getString(null, PreferencesUtil.KEY_COLOR_MODE, 'system');
    this.colorModeKey = this.COLOR_MODE_KEYS.includes(v) ? v : 'system';
  }

  // 切回“我的”Tab 时重新查询系统权限。
  private onHomeTabIndexChanged(): void {
    this.updateHoldingHandSubscription();
    if (this.homeTabIndex === 2 && this.indexPageVisible) {
      this.refreshNotificationPermission();
    }
  }

  // 从系统设置或其他页面回到应用时重新查询系统权限。
  private onIndexPageVisibleChanged(): void {
    this.updateHoldingHandSubscription();
    if (this.indexPageVisible && this.homeTabIndex === 2) {
      this.refreshNotificationPermission();
    }
  }

  // 系统状态未知时不误显示为“未开启”；异常仅影响提示卡片。
  private async refreshNotificationPermission(): Promise<void> {
    const queryId: number = ++this.permissionQueryId;
    try {
      const enabled: boolean = await notificationManager.isNotificationEnabled();
      if (queryId === this.permissionQueryId) {
        this.notificationPermissionStatus = enabled
          ? NotificationPermissionStatus.ENABLED : NotificationPermissionStatus.DISABLED;
      }
    } catch (err) {
      const message: string = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, 'MineView', '读取通知权限失败：%{public}s', message);
      if (queryId === this.permissionQueryId) {
        this.notificationPermissionStatus = NotificationPermissionStatus.ERROR;
      }
    }
  }

  // 通过顶部卡片打开系统通知设置；API 26+ 窗口关闭后立即刷新权限状态。
  private async openNotificationSettings(): Promise<void> {
    if (this.notificationSettingsOpening) {
      return;
    }
    const ctx: common.UIAbilityContext | null = ThemeService.getAbilityContext(this.getUIContext());
    if (!ctx) {
      showToast(this.getUIContext(), $r('app.string.mineview_context_failed'));
      return;
    }
    this.notificationSettingsOpening = true;
    try {
      // supportsImmersiveMaterial 仅判断 API 26+，不受用户光感开关或材质加载状态影响。
      if (supportsImmersiveMaterial()) {
        await notificationManager.openNotificationSettingsWithResult(ctx);
      } else {
        // 旧系统保留原有设置入口；页面恢复可见时仍会再次刷新状态。
        await notificationManager.openNotificationSettings(ctx);
      }
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.warn(DOMAIN, 'MineView', 'openNotificationSettings 失败：code=%{public}d msg=%{public}s',
        e.code, e.message);
      showToast(this.getUIContext(), $r('app.string.mineview_open_settings_failed'));
    } finally {
      this.notificationSettingsOpening = false;
      this.refreshNotificationPermission();
    }
  }
}
