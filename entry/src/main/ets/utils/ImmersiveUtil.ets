/**
 * 沉浸光感兼容工具
 *
 * 核心思路：
 *   运行时通过 deviceInfo.sdkApiVersion 检测系统 API 版本，
 *   API 26+ → uiMaterial.ImmersiveMaterial + systemMaterial（沉浸光感材质）
 *   API 10+ → backgroundBlurStyle（毛玻璃模糊）降级
 *
 * ⚠️ 兼容性关键点：uiMaterial 模块起始版本为 API 26，API 23 设备上不存在。
 *    若顶层静态 import，模块加载阶段即崩溃（运行时 if 分支守卫无法生效）。
 *    因此本文件通过动态 import（常量表达式）懒加载该模块：
 *    - API 26+：加载成功预创建材质实例，并写入 AppStorage 加载信号
 *    - API 23-：import 返回 rejected Promise，catch 后静默走 blur 降级
 *    页面通过 @StorageProp('immersiveMaterialLoaded') 订阅加载信号；
 *    API、用户开关与材质可用性统一由本工具判断。
 */

import { deviceInfo } from '@kit.BasicServicesKit';
import {
  DividerShowType,
  hdsMaterial,
  HdsNavigationTitleBarOptions,
  HdsNavigationTitleBarStyle,
  IconStyleMode,
  ScrollEffectType,
  TitleSize
} from '@kit.UIDesignKit';
// 仅类型导入（import type）：编译期擦除，运行时不会加载 uiMaterial 模块
import type uiMaterial from '@ohos.arkui.uiMaterial';

/**
 * AppStorage 键：状态栏高度（vp）
 * EntryAbility 在开启沉浸式布局后写入实际高度，页面通过 @StorageProp('statusBarHeight') 读取
 * 注意：@StorageProp 装饰器参数需字符串字面量，页面侧直接写同名字符串
 */
export const KEY_STATUS_BAR_HEIGHT: string = 'statusBarHeight';

/** AppStorage 键：底部导航条高度（vp） */
export const KEY_NAV_BAR_HEIGHT: string = 'navBarHeight';

/** AppStorage 键：横屏左侧挖孔避让宽度（vp），无人像/挖孔时为 0。 */
export const KEY_CUTOUT_LEFT_VP: string = 'cutoutLeftVp';

/** AppStorage 键：横屏右侧挖孔避让宽度（vp），无人像/挖孔时为 0。 */
export const KEY_CUTOUT_RIGHT_VP: string = 'cutoutRightVp';

/** 底部 Tab 上沿与滚动内容、悬浮按钮之间保留的视觉间隔。 */
const BOTTOM_TAB_CONTENT_GAP: number = 8;

/** 侧边导航没有底部 Tab 时，内容底部保留与页面边缘一致的安全间距。 */
const SIDE_NAV_BOTTOM_CONTENT_GAP: number = 16;

/** 手机矮横屏进入侧边导航的窗口宽度下限。 */
const COMPACT_LANDSCAPE_MIN_WIDTH: number = 700;

/** 手机矮横屏的高度上限；超过该高度仍按普通竖向空间处理。 */
const COMPACT_LANDSCAPE_MAX_HEIGHT: number = 500;

/** 矮横屏独立页面标题栏与圆角屏幕顶部之间保留的间距。 */
const COMPACT_LANDSCAPE_PAGE_TOP_INSET: number = 12;

/** 判断当前窗口是否属于手机矮横屏；宽屏断点由主页传入，独立页面使用默认 1440vp。 */
export function isCompactLandscapeWindow(widthVp: number, heightVp: number, wideScreenMinWidth: number = 1440): boolean {
  return widthVp >= COMPACT_LANDSCAPE_MIN_WIDTH && widthVp < wideScreenMinWidth &&
    heightVp > 0 && heightVp <= COMPACT_LANDSCAPE_MAX_HEIGHT && widthVp > heightVp;
}

/** 独立路由页在矮横屏状态栏隐藏时保留顶部间距，避免标题栏贴近圆角屏幕边缘。 */
export function getCompactLandscapePageTopInset(widthVp: number, heightVp: number, statusBarHeight: number): number {
  return isCompactLandscapeWindow(widthVp, heightVp) && statusBarHeight === 0 ?
    COMPACT_LANDSCAPE_PAGE_TOP_INSET : 0;
}

/** 横屏隐藏状态栏时，为仍贴近屏幕顶部的降级标题栏内容补充少量内部上间距。 */
export function getHiddenStatusBarLandscapeTitleInset(widthVp: number, heightVp: number, statusBarHeight: number): number {
  return widthVp > 0 && heightVp > 0 && widthVp > heightVp && statusBarHeight === 0 ? 4 : 0;
}

/**
 * 计算滚动内容末尾和悬浮按钮的底部留白。
 * bottomInset 是主页按实际导航形态传入的底部遮挡总高；不大于手势条高度时表示没有底部 Tab。
 */
export function getBottomContentClearance(bottomInset: number, navBarHeight: number): number {
  if (bottomInset <= navBarHeight) {
    return navBarHeight + SIDE_NAV_BOTTOM_CONTENT_GAP;
  }
  return bottomInset + BOTTOM_TAB_CONTENT_GAP;
}

/**
 * AppStorage 键：uiMaterial 模块已加载、材质实例已预创建。
 * 仅表示实例可用；设备支持程度由系统处理，不参与组件分支判断。
 */
export const KEY_MATERIAL_LOADED: string = 'immersiveMaterialLoaded';

/**
 * AppStorage 键：沉浸光感用户开关（API 26+ 生效）。
 * 默认 true（开启）；用户在 MineView「外观」板块可关闭，关闭后所有页面走 blur 降级分支。
 * EntryAbility.onCreate 读取 Preferences 写入此键；Toggle 切换经弹窗确认重启应用后生效。
 */
export const KEY_IMMERSIVE_LIGHT_ENABLED: string = 'immersiveLightEnabled';

/** 当前设备 SDK API 版本（缓存） */
const CURRENT_SDK_VERSION: number = deviceInfo.sdkApiVersion;

/** 判断是否支持 ImmersiveMaterial（API 26+） */
const SUPPORTS_IMMERSIVE_MATERIAL: boolean = CURRENT_SDK_VERSION >= 26;

/** 沉浸光感设置入口是否可用；仅依据系统 API，和用户当前是否开启无关。 */
export function supportsImmersiveMaterial(): boolean {
  return SUPPORTS_IMMERSIVE_MATERIAL;
}

/** 判断是否支持 backgroundBlurStyle（API 10+） */
const SUPPORTS_BACKGROUND_BLUR: boolean = CURRENT_SDK_VERSION >= 10;

/**
 * 是否走系统材质容器路径：仅判断 API 与用户开关，不要求设备实际支持或模块已加载。
 * 这只是布局路径判断；材质实例是否可用应调用 getEnabledSystemMaterial()。
 */
export function shouldUseSystemMaterialPath(immersiveLightEnabled: boolean =
  AppStorage.get<boolean>(KEY_IMMERSIVE_LIGHT_ENABLED) !== false): boolean {
  return SUPPORTS_IMMERSIVE_MATERIAL && immersiveLightEnabled;
}

/** 内容层玻璃化需要材质模块已加载；不要求设备实际支持材质效果。 */
export function shouldUseLoadedMaterialStyle(immersiveLightEnabled: boolean, materialLoaded: boolean): boolean {
  return shouldUseSystemMaterialPath(immersiveLightEnabled) && materialLoaded;
}

/** 预创建的材质实例缓存（surface → Material），动态 import 成功后填充。 */
const materialCache: Record<string, uiMaterial.Material> = {};

/**
 * 异步动态加载 uiMaterial 模块（幂等，可重复调用）。
 * API 26+：加载成功并完成结构校验/实例预创建后写入 AppStorage 加载信号；
 * API 23-：模块不存在，reject 被捕获，静默走 backgroundBlurStyle 降级分支。
 * ⚠️ 全路径防御：结构异常/实例创建失败均不写加载信号，页面继续走 blur 分支，保证不闪退。
 * 建议 EntryAbility.onCreate 中调用一次（无需 await）。
 */
export function ensureImmersiveMaterial(): Promise<void> {
  if (!SUPPORTS_IMMERSIVE_MATERIAL) {
    return Promise.resolve();
  }
  return import('@ohos.arkui.uiMaterial').then((ns: ESObject) => {
    // 兼容两种导出结构：系统模块将整个命名空间作为 default 导出（静态 import uiMaterial from ... 的对象），
    // 动态 import 返回的命名空间中成员挂在 ns.default 下，取不到再回退 ns 本身
    const mod: ESObject = (ns as ESObject).default ?? ns;
    // 结构校验：确认 ImmersiveMaterial 构造器与 ImmersiveStyle 枚举真实存在
    if (mod && typeof mod.ImmersiveMaterial === 'function' && mod.ImmersiveStyle) {
      try {
        // 预创建各表面材质实例（材质配置对象不可变，可安全复用）
        // module.json5 全局为 ENABLE；组件级关闭必须传 Material.empty，undefined 会恢复默认材质。
        if (mod.Material && mod.Material.empty) {
          materialCache['empty'] = mod.Material.empty;
        }
        materialCache['bar'] = new mod.ImmersiveMaterial({ style: mod.ImmersiveStyle.ULTRA_THIN });
        materialCache['body'] = new mod.ImmersiveMaterial({ style: mod.ImmersiveStyle.ULTRA_THIN });
        materialCache['card'] = new mod.ImmersiveMaterial({ style: mod.ImmersiveStyle.ULTRA_THIN });
        // 标题栏搜索框需要与相邻 HDS 按钮一样响应光感，不复用静态 card 背板。
        const searchLightEffect: uiMaterial.LightEffectOptions = {};
        materialCache['search'] = new mod.ImmersiveMaterial({
          style: mod.ImmersiveStyle.ULTRA_THIN,
          interactive: true,
          lightEffect: searchLightEffect
        });
        // 分组/平铺为双状态操作，可由全页面支持沉浸光感的 Toggle.Button 承载。
        // 半透明赋色在低算力设备上也能保留可辨认的圆形背板。
        const groupToggleLightEffect: uiMaterial.LightEffectOptions = {};
        materialCache['groupToggle'] = new mod.ImmersiveMaterial({
          style: mod.ImmersiveStyle.ULTRA_THIN,
          materialColor: $r('app.color.color_bg_glass_control'),
          interactive: true,
          lightEffect: groupToggleLightEffect
        });
        // 浮动操作按钮：官方「纯色 + 质感」组合——
        // materialColor 用不透明控件纯色（color_bg_action，亮浅灰/暗深灰蓝，随主题切换），
        // 提供在卡片上清晰可辨的背板；不透明色会遮住材质滤镜（无模糊透出），
        // 但保留质感部分：交互形变 + 点光源 + 默认阴影。
        // 不要用 backgroundColor 叠色（材质生效时会被还原为透明，且会覆盖光感）。
        const actionLightEffect: uiMaterial.LightEffectOptions = {};
        materialCache['action'] = new mod.ImmersiveMaterial({
          style: mod.ImmersiveStyle.ULTRA_THIN,
          materialColor: $r('app.color.color_bg_action'),
          interactive: true,
          lightEffect: actionLightEffect
        });
        materialCache['toast'] = new mod.ImmersiveMaterial({ style: mod.ImmersiveStyle.ULTRA_THIN });
        // 弹窗包含 CustomDialog 与系统确认框。
        materialCache['dialog'] = new mod.ImmersiveMaterial({ style: mod.ImmersiveStyle.THICK });
        // 菜单（bindMenu/Menu）：挂在 ContextMenuOptions.systemMaterial（MenuOptions 继承），
        // 不是 Menu 组件通用属性。
        materialCache['menu'] = new mod.ImmersiveMaterial({ style: mod.ImmersiveStyle.ULTRA_THIN });
        // Sheet 与其它表面一样交由系统渲染，设备能力查询仅用于诊断。
        try {
          materialCache['sheet'] = new mod.ImmersiveMaterial({
            style: mod.ImmersiveStyle.THICK,
            applyShadow: true,
            interactive: true
          });
        } catch (e) {
          console.warn('[ImmersiveUtil] Sheet 材质创建失败，使用主题底色');
        }
        let supported: boolean | undefined = undefined;
        let level: number = -1;
        try {
          if (typeof mod.isImmersiveMaterialSupported === 'function') {
            supported = mod.isImmersiveMaterialSupported();
          }
          if (typeof mod.getGlobalMaterialLevel === 'function') {
            level = mod.getGlobalMaterialLevel();
          }
        } catch (e) {
          console.warn(`[ImmersiveUtil] 材质能力诊断失败: ${JSON.stringify(e)}`);
        }
        console.info(`[ImmersiveUtil] materialLevel=${level} supported=${supported} sdk=${CURRENT_SDK_VERSION}`);
        // 组件订阅加载信号；Sheet 还需检查独立的材质实例。
        AppStorage.setOrCreate(KEY_MATERIAL_LOADED, true);
      } catch (err) {
        console.warn(`[ImmersiveUtil] ImmersiveMaterial 实例创建失败，降级 blur: ${JSON.stringify(err)}`);
      }
    } else {
      console.warn('[ImmersiveUtil] uiMaterial 模块结构异常（未找到 ImmersiveMaterial），降级 blur');
    }
  }).catch((err: ESObject) => {
    // 模块不存在（API 23 及以下设备）或加载异常：静默降级为 blur 分支
    console.warn(`[ImmersiveUtil] uiMaterial 模块加载失败，降级 backgroundBlurStyle: ${JSON.stringify(err)}`);
  });
}

/** 按统一闸门获取指定表面材质；未加载时返回 undefined，由调用方走降级样式。 */
export function getEnabledSystemMaterial(
  surface: 'bar' | 'body' | 'card' | 'search' | 'groupToggle' | 'action' | 'sheet' | 'toast' | 'dialog' | 'menu',
  immersiveLightEnabled: boolean = AppStorage.get<boolean>(KEY_IMMERSIVE_LIGHT_ENABLED) !== false
): uiMaterial.Material | undefined {
  if (!shouldUseSystemMaterialPath(immersiveLightEnabled) || AppStorage.get<boolean>(KEY_MATERIAL_LOADED) !== true) {
    return undefined;
  }
  return materialCache[surface];
}

/** Sheet 的标题栏与外壳使用同一份材质可用性判断。 */
export function hasSheetMaterial(enabled: boolean, loaded: boolean): boolean {
  return loaded && getEnabledSystemMaterial('sheet', enabled) !== undefined;
}

/** 光感外壳只设材质，降级外壳用亮暗主题表面色。 */
export function withSheetAppearance(options: SheetOptions, enabled: boolean, loaded: boolean): SheetOptions {
  if (deviceInfo.apiAvailable('26.0.0')) {
    const material = loaded ? getEnabledSystemMaterial('sheet', enabled) : undefined;
    if (material !== undefined) {
      options.systemMaterial = material;
      return options;
    }
  }
  options.backgroundColor = $r('app.color.color_bg_surface');
  options.maskColor = '#33000000';
  return options;
}

/**
 * Sheet/内嵌详情标题及关闭按钮随实际正文 Scroller 启用渐变模糊。
 * avoidStatusBar：内嵌分栏详情直接铺到窗口顶部，需由标题栏整体下移避让状态栏；Sheet 浮层自带避让，保持默认 false。
 */
export function getSheetTitleBar(
  title: ResourceStr, close: () => void, immersive: boolean, subtitle?: ResourceStr, avoidStatusBar: boolean = false
): HdsNavigationTitleBarOptions {
  const materialTypes = immersive ? hdsMaterial.getSystemMaterialTypes() : [];
  // 渐变模糊默认过渡会改变前景色；Sheet 始终沿用应用主题的标题与关闭图标颜色。
  const foreground: HdsNavigationTitleBarStyle = {
    contentStyle: {
      titleStyle: {
        mainTitleColor: $r('app.color.color_text_primary'),
        subTitleColor: $r('app.color.color_text_secondary')
      },
      menuStyle: { iconColor: $r('app.color.color_text_primary') }
    }
  };
  return {
    enableComponentSafeArea: true,
    avoidLayoutSafeArea: avoidStatusBar,
    content: {
      title: { mainTitle: title, subTitle: subtitle, mainTitleSize: TitleSize.TITLE_ML },
      divider: { showType: DividerShowType.OFF },
      menu: {
        value: [{
          content: {
            icon: $r('sys.symbol.xmark'),
            label: $r('app.string.common_close'),
            type: IconStyleMode.SMALL,
            action: close
          }
        }]
      }
    },
    style: {
      originalStyle: foreground,
      scrollEffectStyle: foreground,
      scrollEffectOpts: {
        enableScrollEffect: true,
        scrollEffectType: immersive ? ScrollEffectType.IMMERSIVE_GRADIENT_BLUR : ScrollEffectType.COMMON_BLUR
      },
      systemMaterialEffect: {
        materialType: immersive ? (materialTypes.includes(hdsMaterial.MaterialType.IMMERSIVE) ?
          hdsMaterial.MaterialType.IMMERSIVE : hdsMaterial.MaterialType.ADAPTIVE) : hdsMaterial.MaterialType.NONE,
        materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
      }
    }
  };
}

/**
 * 弹窗专用：材质实例可用时返回 dialog 材质（挂到 CustomDialogControllerOptions /
 * promptAction.showDialog 等 options 的 systemMaterial 字段），否则返回 undefined
 * （字段缺省即系统纯色弹窗）。可在组件字段初始化期安全调用：未就绪时返回 undefined。
 */
export function getDialogMaterial(immersiveLightEnabled: boolean =
  AppStorage.get<boolean>(KEY_IMMERSIVE_LIGHT_ENABLED) !== false): uiMaterial.Material | undefined {
  return getEnabledSystemMaterial('dialog', immersiveLightEnabled);
}

/**
 * 菜单专用：材质可用时返回 menu 材质，挂到 bindMenu 第二参
 * MenuOptions（继承自 ContextMenuOptions）的 systemMaterial 字段；未加载返回 undefined，
 * 由调用方保留原有的 Menu 降级样式。
 */
function getMenuMaterial(immersiveLightEnabled: boolean =
  AppStorage.get<boolean>(KEY_IMMERSIVE_LIGHT_ENABLED) !== false): uiMaterial.Material | undefined {
  return getEnabledSystemMaterial('menu', immersiveLightEnabled);
}

/** 构造 MenuOptions；API 26 属性赋值留在 util 内，兼顾低版本兼容与编译器检查。 */
export function withImmersiveMenuMaterial(options: MenuOptions): MenuOptions {
  if (deviceInfo.apiAvailable('26.0.0')) {
    const material = getMenuMaterial();
    if (material !== undefined) {
      options.systemMaterial = material;
    }
  }
  return options;
}

/** Select 下拉菜单的 API 26 材质与降级模糊统一在此设置，避免页面直接调用高版本接口。 */
export const IMMERSIVE_SELECT_MENU_MODIFIER: AttributeModifier<SelectAttribute> = {
  applyNormalAttribute(instance: SelectAttribute): void {
    const material = getMenuMaterial();
    if (deviceInfo.apiAvailable('26.0.0')) {
      instance.menuSystemMaterial(material);
    }
    instance.menuBackgroundBlurStyle(material ? BlurStyle.NONE : BlurStyle.COMPONENT_ULTRA_THICK);
  }
};

/** 标题栏搜索容器使用统一的可交互光感材质；旧系统或材质未就绪时保留普通毛玻璃。 */
export const IMMERSIVE_SEARCH_TITLE_MODIFIER: AttributeModifier<RowAttribute> = {
  applyNormalAttribute(instance: RowAttribute): void {
    const material = getEnabledSystemMaterial('search');
    if (deviceInfo.apiAvailable('26.0.0')) {
      instance.systemMaterial(material);
    }
    if (material === undefined) {
      instance.backgroundColor($r('app.color.color_bg_glass_control'));
      instance.backgroundBlurStyle(resolveBlurStyle('card'));
      instance.border({ width: 1, color: $r('app.color.color_border_glass') });
    }
  }
};

/** 通知页两个悬浮 Toggle 共用交互材质与两态底色，仅由图标区分分组状态。 */
export const IMMERSIVE_GROUP_TOGGLE_MODIFIER: AttributeModifier<ToggleAttribute> = {
  applyNormalAttribute(instance: ToggleAttribute): void {
    const material = getEnabledSystemMaterial('groupToggle');
    // 两态使用相同底色；先设置背景再应用材质，避免未选中态沿用系统默认填色。
    const backgroundColor: ResourceColor = material === undefined ?
      $r('app.color.color_bg_glass_control') : Color.Transparent;
    instance.backgroundColor(backgroundColor);
    instance.selectedColor(backgroundColor);
    if (deviceInfo.apiAvailable('26.0.0')) {
      instance.systemMaterial(material ?? materialCache['empty']);
    }
    if (material === undefined) {
      instance.backgroundBlurStyle(resolveBlurStyle('card'));
      instance.border({ width: 1, color: $r('app.color.color_border_glass') });
    }
  }
};

/**
 * 自定义弹窗（@CustomDialog）背板配置：取出返回值的三个字段分别赋给
 * CustomDialogControllerOptions 的同名字段（ArkTS 禁用对象展开，不能 ...spread）。
 *
 * 关键：模糊必须挂在 controller options（系统 dialog 容器，与 bindSheet/promptAction 同渲染路径）
 * 上，低算力设备/模拟器才有真实高斯模糊；挂在 @CustomDialog 内容根节点上无效——
 * dialog 内容子树采样不到下层页面，只会看到 BlurStyle 自带的不透明 tint 白底。
 *
 * - 沉浸材质可用：统一材质背板 + 内容透明
 * - 降级（旧系统/模块未加载/开关关闭）：系统容器 COMPONENT_THICK 模糊 + 80% 弹窗底色保证可读性
 */
export interface DialogBackgroundOptions {
  systemMaterial: uiMaterial.Material | undefined;
  backgroundColor: ResourceColor;
  backgroundBlurStyle: BlurStyle | undefined;
}

export function getDialogBackgroundOptions(): DialogBackgroundOptions {
  const dialogMaterial = getDialogMaterial();
  if (dialogMaterial !== undefined) {
    return {
      systemMaterial: dialogMaterial,
      backgroundColor: Color.Transparent,
      backgroundBlurStyle: undefined,
    };
  }
  return {
    systemMaterial: undefined,
    backgroundColor: $r('app.color.color_bg_dialog_glass'),
    backgroundBlurStyle: BlurStyle.COMPONENT_THICK,
  };
}

/** 表面类型 → BlurStyle 映射（用于 backgroundBlurStyle 降级分支） */
const BLUR_STYLE_MAP: Record<string, BlurStyle> = {
  'bar': BlurStyle.Thin,
  'body': BlurStyle.Regular,
  'card': BlurStyle.Thin,
};

/**
 * 返回对应的 BlurStyle，用于 backgroundBlurStyle 降级。
 * API 10+ 返回有效值，更低版本返回 undefined（纯色回退）。
 */
export function resolveBlurStyle(surface: 'bar' | 'body' | 'card'): BlurStyle | undefined {
  if (SUPPORTS_BACKGROUND_BLUR) {
    return BLUR_STYLE_MAP[surface] ?? BlurStyle.Regular;
  }
  return undefined;
}
