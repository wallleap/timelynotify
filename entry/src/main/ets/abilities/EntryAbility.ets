import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { display, window } from '@kit.ArkUI';
import { pushService } from '@kit.PushKit';
import { notificationManager } from '@kit.NotificationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppContextStore } from '../common/AppContextStore';
import { DeviceRegisterService } from '../services/DeviceRegisterService';
import { ServerManager } from '../services/ServerManager';
import { NotifySyncService } from '../services/NotifySyncService';
import { WatchSyncService } from '../services/WatchSyncService';
import { AppUpdateService } from '../services/AppUpdateService';
import { DonationService } from '../services/DonationService';
import { LanguageService } from '../services/LanguageService';
import { NotifyClickSettingsService } from '../services/NotifyClickSettingsService';
import {
  ensureImmersiveMaterial,
  KEY_CUTOUT_LEFT_VP,
  KEY_CUTOUT_RIGHT_VP,
  KEY_IMMERSIVE_LIGHT_ENABLED,
  KEY_NAV_BAR_HEIGHT,
  KEY_STATUS_BAR_HEIGHT
} from '../utils/ImmersiveUtil';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import {
  DOMAIN,
  KEY_HOME_TAB_INDEX,
  KEY_KEYBOARD_HEIGHT_VP,
  KEY_NOTIFY_OPEN_REQUEST,
  KEY_NOTIFY_REFRESH_SIGNAL,
  KEY_WINDOW_HEIGHT_VP,
  KEY_WINDOW_WIDTH_VP
} from '../common/Constant';

const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  // 主窗口引用：沉浸式配置与深浅色切换时复用，避免重复查询
  private mainWindow: window.Window | null = null;
  // 沉浸式布局是否开启成功；失败（如自由窗口场景）时保持默认布局，页面不做额外避让
  private immersiveEnabled: boolean = false;
  // 旋转、分屏和折叠变化时系统逐个类型推送避让区；任一相关类型变化后重新读取完整状态栏/手势条高度。
  private avoidAreaChangeCallback: (options: window.AvoidAreaOptions) => void =
    (options: window.AvoidAreaOptions): void => {
      if (!this.immersiveEnabled) {
        return;
      }
      if (options.type === window.AvoidAreaType.TYPE_SYSTEM ||
        options.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR ||
        options.type === window.AvoidAreaType.TYPE_CUTOUT) {
        this.refreshSafeAreaStorage();
      }
    };
  // 键盘高度按主窗口全局同步；居中表单只在键盘真正弹出时压缩，不依赖横竖屏媒体查询。
  private keyboardHeightChangeCallback: (height: number) => void = (height: number): void => {
    AppStorage.setOrCreate(KEY_KEYBOARD_HEIGHT_VP, this.pxToVp(height));
  };
  // 旋转、分屏和自由窗口拖拽都会改变窗口实际尺寸；表单高度必须使用窗口尺寸而非整屏尺寸。
  private windowSizeChangeCallback: (size: window.Size) => void = (size: window.Size): void => {
    this.writeWindowSizeVp(size.width, size.height);
  };
  // 冷启动读偏好时也可能收到下一条点击；只交付最新 Want 的跳转结果。
  private pushClickSequence: number = 0;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      // 先应用默认跟随系统（避免深色偏好用户冷启动闪浅色），随后异步读盘覆盖
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
    // 最早拿到 UIAbilityContext 的时机，注入全局存储，之后组件/dialog/持久化都可以用
    AppContextStore.getInstance().setContext(this.context);
    // 恢复用户语言偏好（跟随系统/中文/English），保证界面资源与设置一致
    LanguageService.applySavedLanguage();
    // 读取用户主题偏好（跟随系统/浅色/深色）并应用
    this.applySavedColorMode();
    hilog.info(DOMAIN, TAG, 'Ability onCreate');
    // 预加载 uiMaterial 沉浸光感材质模块（API 26+ 生效；API 23 无此模块，内部静默降级 blur）
    ensureImmersiveMaterial();
    // 读取用户沉浸光感开关偏好并写入 AppStorage（默认开启；API 26+ 页面据此选择沉浸/blur 分支）
    this.applyImmersiveLightPreference();
    // 预热通知点击跳转偏好缓存，避免冷启动后首次点击详情时再等待磁盘读取
    NotifyClickSettingsService.isUrlEnabled().catch(() => undefined);
    // 在首个前台周期前恢复手表同步设置，通信接收器仍只在前台注册。
    WatchSyncService.ensureLoaded().catch(() => undefined);
    // 立刻触发 ServerManager 异步加载（与页面渲染/窗口创建并行），
    // 但任何消费 currentId/baseURL 的路径都必须先 await ensureLoaded()
    this.bootstrapServerManager();
    // 在 onCreate 中触发无感注册（Push Kit 文档推荐时机），内部会 await ServerManager.ensureLoaded()
    // 然后调用 pushService.getToken() 拿 token 并写入服务端
    this.silentRegister();
    // 点击系统通知冷启动：先读取用户偏好，再决定跳链接或定位通知详情。
    this.handlePushClick(want);
    // 启动时补发货：查询已付款但未确认发货的捐赠订单，避免用户已支付却未完成流程。
    DonationService.replenishUnfinished(this.context).catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, '捐赠补发货失败：%{public}s', err.message);
    });
  }

  onDestroy(): void {
    this.pushClickSequence++;
    this.unregisterAvoidAreaChange();
    NotifySyncService.getInstance().pause();
    WatchSyncService.stop().catch(() => undefined);
    hilog.info(DOMAIN, TAG, 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, 'Ability onWindowStageCreate');

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'Succeeded in loading the content.');
      // 方式一：开启沉浸式布局（内容延伸到状态栏/导航条区域）
      this.setupImmersiveWindow(windowStage);
      // 启动时请求通知权限（首次会弹系统授权窗；已授权/拒绝过则不弹）
      this.requestNotificationPermission();
    });
  }

  // 系统配置变化（深浅色切换/旋转/折叠等）：仅沉浸式布局生效时同步状态栏样式与安全区高度
  onConfigurationUpdate(newConfig: Configuration): void {
    if (!this.immersiveEnabled) {
      return;
    }
    this.refreshSystemBarStyle();
    this.refreshSafeAreaStorage();
  }

  onWindowStageDestroy(): void {
    this.unregisterAvoidAreaChange();
    this.mainWindow = null;
    this.immersiveEnabled = false;
    hilog.info(DOMAIN, TAG, 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, 'Ability onForeground');
    NotifySyncService.getInstance().startForeground();
    WatchSyncService.start(this.context).catch(() => undefined);
    // 启动或回前台时静默检测更新；短时间内重复进入由服务层节流。
    AppUpdateService.onForeground(this.context);
    // 回前台自动刷新通知列表（后台→前台切换场景）
    this.bumpNotifyRefreshSignal();
    // 打开应用后未读角标已无意义，清除桌面图标角标
    this.clearBadgeNumber();
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, 'Ability onBackground');
    NotifySyncService.getInstance().pause();
    // 手机离开前台后不再提供通知快照；抬腕提醒继续由系统通知转发承担。
    WatchSyncService.stop().catch(() => undefined);
    // 离开前台即清理桌面图标角标；后续新推送仍可重新产生角标。
    this.clearBadgeNumber();
  }

  // 温启动：Ability 存活时被再次拉起（如点击通知、recent 任务切换）。
  // 应用已在前台时点击通知只会走这里（onForeground 不重复触发），借此覆盖"前台点通知也要刷新"
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'Ability onNewWant');
    NotifySyncService.getInstance().requestSync();
    this.bumpNotifyRefreshSignal();
    // 应用已在前台时点击通知只走这里，同样清除桌面图标角标
    this.clearBadgeNumber();
    // 点击系统通知温启动：与冷启动共用最新的点击跳转偏好。
    this.handlePushClick(want);
  }

  /**
   * 处理系统通知点击透传数据：开关开启时 url 优先，关闭时按详情或首页路由。
   * Huawei clickAction.data 随 want.parameters 透传，详情查找交由通知页完成。
   */
  private async handlePushClick(want: Want): Promise<void> {
    const sequence: number = ++this.pushClickSequence;
    try {
      const params: Record<string, Object> | undefined = want.parameters;
      if (!params) {
        return;
      }
      const urlVal: Object | undefined = params['url'];
      const hasUrl: boolean = typeof urlVal === 'string' && urlVal.length > 0;
      const action: Object | undefined = params['tn_action'];
      if (!hasUrl && action !== 'alert' && action !== 'none') return;
      // 新点击先使尚在查库的旧目标失效，不能等偏好读完后旧详情已经弹出。
      AppStorage.setOrCreate(KEY_NOTIFY_OPEN_REQUEST, '');
      const openUrl: boolean = hasUrl && await NotifyClickSettingsService.isUrlEnabled();
      if (sequence !== this.pushClickSequence) return;
      if (openUrl) {
        const openWant: Want = {
          action: 'ohos.want.action.viewData',
          uri: urlVal as string,
        };
        this.context.startAbility(openWant).catch((err: BusinessError) => {
          hilog.warn(DOMAIN, TAG, '打开推送链接失败：code=%{public}d msg=%{public}s', err.code, err.message);
        });
        return;
      }
      // none 只回通知首页；关闭链接跳转时，旧推送缺少 action 也可尝试按归档身份定位。
      AppStorage.setOrCreate(KEY_HOME_TAB_INDEX, 0);
      if (action === 'none') {
        AppStorage.setOrCreate(KEY_NOTIFY_OPEN_REQUEST,
          JSON.stringify(['', '', `${Date.now()}-${Math.random()}`, 'none']));
        return;
      }
      const instanceId: Object | undefined = params['tn_instance_id'];
      const messageId: Object | undefined = params['tn_message_id'];
      if (typeof instanceId === 'string' && typeof messageId === 'string') {
        AppStorage.setOrCreate(KEY_NOTIFY_OPEN_REQUEST,
          JSON.stringify([instanceId, messageId, `${Date.now()}-${Math.random()}`,
            undefined, EntryAbility.extractSnapshot(params)]));
      } else {
        // 无归档历史 ID 的 alert 仍须进入首页，由通知页给出无法打开详情的提示。
        AppStorage.setOrCreate(KEY_NOTIFY_OPEN_REQUEST,
          JSON.stringify(['', '', `${Date.now()}-${Math.random()}`]));
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, 'handlePushClick 异常：%{public}s', msg);
    }
  }

  /**
   * 提取服务端随 clickAction data 下发的内容快照（明文标题/正文或加密密文），
   * 供通知页在查库/同步完成前即时渲染详情；无任何快照字段时返回 undefined。
   */
  private static extractSnapshot(params: Record<string, Object>): Record<string, string> | undefined {
    const snapshot: Record<string, string> = {};
    const keys: string[] = ['tn_title', 'tn_body', 'tn_md', 'tn_ct', 'tn_iv'];
    let has = false;
    for (const key of keys) {
      const value: Object | undefined = params[key];
      if (typeof value === 'string' && value.length > 0) {
        snapshot[key] = value;
        has = true;
      }
    }
    return has ? snapshot : undefined;
  }

  /** 自增通知列表刷新信号：NotifyView 通过 @StorageProp + @Watch 监听变化后拉取最新消息 */
  private bumpNotifyRefreshSignal(): void {
    const cur: number = AppStorage.get<number>(KEY_NOTIFY_REFRESH_SIGNAL) ?? 0;
    AppStorage.setOrCreate(KEY_NOTIFY_REFRESH_SIGNAL, cur + 1);
  }

  /** 清除桌面图标角标：进入或离开前台时设 0 清除（官方约定 ≤0 为清除）。 */
  private clearBadgeNumber(): void {
    notificationManager.setBadgeNumber(0).then(() => {
      hilog.info(DOMAIN, TAG, '已清除桌面角标');
    }).catch((err: BusinessError) => {
      // 角标开关被系统设置关闭等场景会失败，仅记录日志不影响功能
      hilog.warn(DOMAIN, TAG, '清除桌面角标失败：code=%{public}d msg=%{public}s', err.code, err.message);
    });
  }

  /**
   * 开启窗口沉浸式布局（方式一），并完成状态栏样式与安全区高度初始化。
   * 页面层通过 @StorageProp 读取安全区高度做避让（方式二辅助：背景延伸由布局本身完成）。
   * 失败场景（自由窗口等不支持全屏布局的形态）回退默认布局，安全区高度写 0。
   */
  private setupImmersiveWindow(windowStage: window.WindowStage): void {
    let win: window.Window;
    try {
      win = windowStage.getMainWindowSync();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.error(DOMAIN, TAG, '获取主窗口失败：%{public}s', msg);
      return;
    }
    this.mainWindow = win;
    // 窗口尺寸与键盘状态和沉浸布局是否成功无关；先写入初始值并监听后续变化。
    AppStorage.setOrCreate(KEY_KEYBOARD_HEIGHT_VP, 0);
    this.refreshWindowSizeStorage(win);
    this.registerWindowEvents(win);
    win.setWindowLayoutFullScreen(true).then(() => {
      this.immersiveEnabled = true;
      hilog.info(DOMAIN, TAG, '沉浸式布局已开启');
      // 状态栏透明背景 + 文字颜色跟随当前深浅色
      this.refreshSystemBarStyle();
      // 先读取初始避让区；后续由已注册的窗口事件在旋转、分屏、折叠时更新。
      this.refreshSafeAreaStorage();
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, '沉浸式布局开启失败 code=%{public}d msg=%{public}s，回退默认布局',
        err.code, err.message);
      // 回退默认布局：系统自动避让，页面侧避让量归零
      AppStorage.setOrCreate(KEY_STATUS_BAR_HEIGHT, 0);
      AppStorage.setOrCreate(KEY_NAV_BAR_HEIGHT, 0);
      AppStorage.setOrCreate(KEY_CUTOUT_LEFT_VP, 0);
      AppStorage.setOrCreate(KEY_CUTOUT_RIGHT_VP, 0);
    });
  }

  /** 注册主窗口避让区、尺寸和键盘监听；单项失败不影响其余事件继续注册。 */
  private registerWindowEvents(win: window.Window): void {
    try {
      win.on('avoidAreaChange', this.avoidAreaChangeCallback);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '注册避让区监听失败：%{public}s', msg);
    }
    try {
      win.on('windowSizeChange', this.windowSizeChangeCallback);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '注册窗口尺寸监听失败：%{public}s', msg);
    }
    try {
      win.on('keyboardHeightChange', this.keyboardHeightChangeCallback);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '注册键盘高度监听失败：%{public}s', msg);
    }
  }

  /** 窗口销毁或 Ability 销毁时注销监听，避免向已销毁窗口交付回调。 */
  private unregisterAvoidAreaChange(): void {
    if (!this.mainWindow) {
      return;
    }
    try {
      this.mainWindow.off('avoidAreaChange', this.avoidAreaChangeCallback);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '注销避让区监听失败：%{public}s', msg);
    }
    try {
      this.mainWindow.off('windowSizeChange', this.windowSizeChangeCallback);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '注销窗口尺寸监听失败：%{public}s', msg);
    }
    try {
      this.mainWindow.off('keyboardHeightChange', this.keyboardHeightChangeCallback);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '注销键盘高度监听失败：%{public}s', msg);
    }
  }

  /** 读取主窗口实际尺寸并写入 AppStorage；智慧多窗下不能使用整屏尺寸替代。 */
  private refreshWindowSizeStorage(win: window.Window): void {
    try {
      const rect = win.getWindowProperties().windowRect;
      this.writeWindowSizeVp(rect.width, rect.height);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '读取主窗口尺寸失败：%{public}s', msg);
    }
  }

  /** 窗口事件统一按当前密度换算为 vp，UI 侧直接使用响应式值。 */
  private writeWindowSizeVp(widthPx: number, heightPx: number): void {
    AppStorage.setOrCreate(KEY_WINDOW_WIDTH_VP, this.pxToVp(widthPx));
    AppStorage.setOrCreate(KEY_WINDOW_HEIGHT_VP, this.pxToVp(heightPx));
  }

  /** 当前密度不可用时按 1 处理，避免初始化异常把尺寸写成 NaN。 */
  private pxToVp(px: number): number {
    try {
      const density: number = display.getDefaultDisplaySync().densityPixels;
      return density > 0 ? px / density : px;
    } catch (_err) {
      return px;
    }
  }

  /** 按当前深浅色模式设置状态栏样式：背景透明，文字颜色黑/白自适应 */
  private refreshSystemBarStyle(): void {
    if (!this.mainWindow) {
      return;
    }
    try {
      // 从 ResourceManager 读取当前系统实际深浅色（应用自身为 COLOR_MODE_NOT_SET 跟随系统）
      // 两个模块的 ColorMode 枚举类型不同但数值一致，统一转 number 比较
      const config = this.context.resourceManager.getConfigurationSync();
      const isDark: boolean =
        (config.colorMode as number) === (ConfigurationConstant.ColorMode.COLOR_MODE_DARK as number);
      this.mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: isDark ? '#FFFFFF' : '#000000',
      });
      hilog.info(DOMAIN, TAG, '状态栏样式已刷新：isDark=%{public}s', String(isDark));
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '设置状态栏样式失败：%{public}s', msg);
    }
  }

  /** 左侧避让宽度按官方口径取矩形右边界；无左侧矩形时归零。 */
  private avoidAreaLeftPx(area: window.AvoidArea): number {
    return area.leftRect.width > 0 ? area.leftRect.left + area.leftRect.width : 0;
  }

  /** 右侧避让宽度必须按窗口右边界反推；rightRect.width 本身不是到屏幕边缘的避让宽度。 */
  private avoidAreaRightPx(area: window.AvoidArea, windowWidthPx: number): number {
    return area.rightRect.width > 0 ? Math.max(0, windowWidthPx - area.rightRect.left) : 0;
  }

  /** 计算状态栏/导航条避让高度（px → vp）写入 AppStorage，页面通过 @StorageProp 读取 */
  private refreshSafeAreaStorage(): void {
    if (!this.mainWindow) {
      return;
    }
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      const density: number = d.densityPixels;
      // 顶部：状态栏避让区
      const sysArea: window.AvoidArea =
        this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      // 底部：手势指示条避让区
      const indicator: window.AvoidArea =
        this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      // 横屏左右：摄像头挖孔避让区。部分设备同时把侧边宽度反映在系统避让区，取两者较大值。
      const cutout: window.AvoidArea =
        this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const windowWidthPx: number = this.mainWindow.getWindowProperties().windowRect.width;
      const topVp: number = sysArea.topRect.height / density;
      const bottomVp: number = indicator.bottomRect.height / density;
      const cutoutLeftVp: number =
        Math.max(this.avoidAreaLeftPx(sysArea), this.avoidAreaLeftPx(cutout)) / density;
      const cutoutRightVp: number =
        Math.max(this.avoidAreaRightPx(sysArea, windowWidthPx), this.avoidAreaRightPx(cutout, windowWidthPx)) / density;
      AppStorage.setOrCreate(KEY_STATUS_BAR_HEIGHT, topVp);
      AppStorage.setOrCreate(KEY_NAV_BAR_HEIGHT, bottomVp);
      AppStorage.setOrCreate(KEY_CUTOUT_LEFT_VP, cutoutLeftVp);
      AppStorage.setOrCreate(KEY_CUTOUT_RIGHT_VP, cutoutRightVp);
      hilog.info(DOMAIN, TAG,
        '安全区：状态栏=%{public}s vp 导航条=%{public}s vp 左挖孔=%{public}s vp 右挖孔=%{public}s vp',
        String(topVp), String(bottomVp), String(cutoutLeftVp), String(cutoutRightVp));
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '获取避让区高度失败：%{public}s', msg);
    }
  }

  /** 读取用户主题偏好并应用：'light'→浅色 / 'dark'→深色 / 其余（含未设置）→跟随系统 */
  private async applySavedColorMode(): Promise<void> {
    try {
      const v: string = await PreferencesUtil.getString(this.context, PreferencesUtil.KEY_COLOR_MODE, 'system');
      const mode: ConfigurationConstant.ColorMode = v === 'light'
        ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
        : v === 'dark' ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
          : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
      this.context.getApplicationContext().setColorMode(mode);
      hilog.info(DOMAIN, TAG, '主题模式已应用：%{public}s', v);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.error(DOMAIN, TAG, '应用主题模式失败：%{public}s，保持跟随系统', msg);
    }
  }

  /**
   * 读取用户沉浸光感开关偏好并写入 AppStorage。
   * 未设置时默认 true（开启）；用户在 MineView「外观」板块可关闭。
   * AppStorage 键 KEY_IMMERSIVE_LIGHT_ENABLED 供各页面 @StorageProp 订阅，
   * 关闭后页面走 backgroundBlurStyle 降级分支（即便设备为 API 26+）。
   */
  private async applyImmersiveLightPreference(): Promise<void> {
    try {
      const v: string =
        await PreferencesUtil.getString(this.context, PreferencesUtil.KEY_IMMERSIVE_LIGHT_ENABLED, 'true');
      const enabled: boolean = v !== 'false'; // 默认 true；仅 'false' 视为关闭
      AppStorage.setOrCreate(KEY_IMMERSIVE_LIGHT_ENABLED, enabled);
      hilog.info(DOMAIN, TAG, '沉浸光感开关已加载：%{public}s', String(enabled));
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '加载沉浸光感开关失败：%{public}s，保持默认开启', msg);
      AppStorage.setOrCreate(KEY_IMMERSIVE_LIGHT_ENABLED, true);
    }
  }

  private async bootstrapServerManager(): Promise<void> {
    try {
      await ServerManager.getInstance().load(this.context);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.error(DOMAIN, TAG, 'ServerManager 加载异常：%{public}s', msg);
    }
  }

  private async silentRegister(): Promise<void> {
    try {
      const service = DeviceRegisterService.getInstance();
      // 注入华为 Push Kit 真实 token 获取逻辑
      service.setDeviceTokenProvider(async (): Promise<string> => {
        try {
          const token: string = await pushService.getToken();
          hilog.info(DOMAIN, TAG, 'Succeeded in getting push token.');
          return token;
        } catch (err) {
          const e: BusinessError = err as BusinessError;
          hilog.error(DOMAIN, TAG, 'Failed to get push token: %{public}d %{public}s', e.code, e.message);
          // 失败返回空，DeviceRegisterService 会因 token 为空中止注册并下次重试
          return '';
        }
      });
      // 启动时检测 Push token 是否变更；变更则重绑所有已注册 server
      const tokenChanged: boolean = await service.refreshTokenIfNeeded(this.context);
      if (tokenChanged) {
        hilog.info(DOMAIN, TAG, 'device_token 已更新并触发各 server 重绑');
      }
      const deviceKey = await service.ensureRegistered(this.context);
      if (deviceKey) {
        hilog.info(DOMAIN, TAG, '无感注册完成，device_key=%{public}s', deviceKey);
      } else {
        hilog.warn(DOMAIN, TAG, '无感注册未返回 device_key，后续启动会重试');
      }
      // 启动后异步验证/还原当前 server 的 per-server device_key
      this.syncCurrentServerKey();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.error(DOMAIN, TAG, '无感注册异常：%{public}s', msg);
    }
  }

  private async syncCurrentServerKey(): Promise<void> {
    const mgr: ServerManager = ServerManager.getInstance();
    // 必须先等加载完成，否则冷启动时 servers 为空，getCurrentServer 返回 null 会跳过 sync
    await mgr.ensureLoaded();
    const cur = mgr.getCurrentServer();
    if (!cur) {
      return;
    }
    const baseURL: string = mgr.getCurrentBaseURL();
    DeviceRegisterService.getInstance().syncKeyForServer(
      this.context, cur.id, baseURL, cur.deviceKey
    ).then((key: string | null) => {
      hilog.info(DOMAIN, TAG, '启动 syncKeyForServer 完成：key=%{public}s', key ?? 'null');
    }).catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, '启动 syncKeyForServer 异常：%{public}s', err.message);
    });
  }

  // 启动时请求通知权限：首次安装会弹系统授权窗，之后不再弹
  private requestNotificationPermission(): void {
    notificationManager.requestEnableNotification(this.context).then(() => {
      hilog.info(DOMAIN, TAG, '通知权限已授权');
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, '通知权限未授权：code=%{public}d msg=%{public}s', err.code, err.message);
    });
  }
}
