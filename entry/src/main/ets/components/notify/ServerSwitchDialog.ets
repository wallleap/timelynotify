import { hdsMaterial, HdsNavigation, HdsNavigationTitleMode, IconStyleMode } from '@kit.UIDesignKit';
import { AppContextStore } from '../../common/AppContextStore';
import { ServerEntry } from '../../model/ServerEntry';
import { ServerManager } from '../../services/ServerManager';
import showToast from '../showToast';
import { extractHost } from '../../utils/ServerUrlUtil';
import { KEY_IMMERSIVE_LIGHT_ENABLED, KEY_MATERIAL_LOADED, shouldUseLoadedMaterialStyle,
  shouldUseSystemMaterialPath } from '../../utils/ImmersiveUtil';

// 空 builder 占位（controller 字段默认值，避免 SDK 注入前的空引用崩溃）
@Builder
function emptySwitchDialogBuilder(): void {
}

// 弹窗内容左右内边距：普通列表行不再自带内缩，由滚动容器统一叠加，标题左右边缘与列表行对齐
const CONTENT_SIDE_INSET: number = 20;
// 列表行内容左右内边距（文字与单选指示器到行边缘的距离）
const ROW_CONTENT_PADDING: number = 16;
// 双行行高（收紧到 68vp）
const ROW_HEIGHT: number = 68;
// 列表最大高度：超出后列表内部上下滚动（与服务器设置弹窗一致，约 4 行）
const LIST_MAX_HEIGHT: number = 280;

/**
 * 「切换通知服务」弹窗（首页标题点击进入）。
 * 仅承载视图范围单选：首项「全部通知」=聚合所有服务器，其后为各服务器（选中=只看该服务器）。
 * 列表行为普通 Row，不使用 HDS 卡片，所有分支统一降级样式：
 * 未选中 color_bg_card_glass（深色为比面板亮一档的抬升色，避免与弹窗面板同基色 alpha 合成后
 * 糊在一起）+ color_border_default 描边，选中 color_bg_selected_glass + 品牌色描边与主标题，
 * 透出弹窗背板；单选指示为自绘圆环（选中=品牌色圆环+实心内点，未选中=描边圆环）。
 * 背板在 API 26+ 且开关开启时与 Sheet 一样通过统一工具传入 THICK 材质，设备最终效果由系统决定。
 * 降级时面板本身再加 1px color_border_subtle 细描边，深色下勾出面板轮廓。
 * API 26+ 沉浸分支使用 HDS 半模态标题栏及其内置关闭菜单，滚动区与标题栏绑定；
 * 标题栏模糊使用 MODAL 默认样式，避免额外叠加自定义渐变层。
 * 降级分支保留普通固定标题与关闭图标。服务器的增删/Token/加密等管理在「服务」页。
 */
@CustomDialog
export struct ServerSwitchDialog {
  // controller 由 SDK 自动注入；占位实例作默认值，避免未初始化 NPE
  controller: CustomDialogController = new CustomDialogController({
    builder: emptySwitchDialogBuilder(),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    offset: { dx: 0, dy: 0 },
  });
  @State serverList: ServerEntry[] = [];
  @State currentId: string = '';
  @State viewAll: boolean = true;
  @State private switching: boolean = false;
  @StorageProp(KEY_IMMERSIVE_LIGHT_ENABLED) private immersiveLightEnabled: boolean = true;
  @StorageProp(KEY_MATERIAL_LOADED) private immersiveMaterialLoaded: boolean = false;
  private listScroller: Scroller = new Scroller();
  private onChange: ((list: ServerEntry[], curId: string) => void) | null = null;
  // 关闭或离场使等待中的 UI 回调失效；已进入管理器的持久化请求不在此取消。
  private dialogActive: boolean = false;
  private selectionGeneration: number = 0;

  aboutToAppear(): void {
    this.dialogActive = true;
    this.selectionGeneration++;
    this.switching = false;
    this.refresh();
    const mgr: ServerManager = ServerManager.getInstance();
    // 服务器列表/当前选中在弹窗开启期间被其它链路变更时保持回显一致
    this.onChange = (_list: ServerEntry[], _curId: string): void => {
      if (this.dialogActive) this.refresh();
    };
    mgr.addChangeListener(this.onChange);
  }

  aboutToDisappear(): void {
    this.dialogActive = false;
    this.selectionGeneration++;
    this.switching = false;
    if (this.onChange) {
      ServerManager.getInstance().removeChangeListener(this.onChange);
      this.onChange = null;
    }
  }

  private refresh(): void {
    const mgr: ServerManager = ServerManager.getInstance();
    this.serverList = mgr.getList();
    const cur: ServerEntry | null = mgr.getCurrentServer();
    this.currentId = cur ? cur.id : '';
    this.viewAll = mgr.getViewAllMode();
  }

  private isAllSelected(): boolean {
    return this.viewAll;
  }

  private isServerSelected(id: string): boolean {
    return !this.viewAll && id === this.currentId;
  }

  /** 选择「全部通知」也等待范围保存，失败保留弹窗和原范围。 */
  private async selectAll(): Promise<void> {
    if (!this.dialogActive || this.switching) return;
    this.switching = true;
    const generation: number = ++this.selectionGeneration;
    try {
      const mgr: ServerManager = ServerManager.getInstance();
      const saved: boolean = await mgr.setViewAllMode(true);
      if (!this.dialogActive || generation !== this.selectionGeneration) return;
      if (!saved || !mgr.getViewAllMode()) {
        showToast(this.getUIContext(), $r('app.string.notify_operation_failed'));
        return;
      }
      this.close();
    } catch (_err) {
      if (this.dialogActive && generation === this.selectionGeneration) {
        showToast(this.getUIContext(), $r('app.string.notify_operation_failed'));
      }
    } finally {
      if (generation === this.selectionGeneration) this.switching = false;
    }
  }

  /** 等待选中项保存成功再关闭聚合；失败保留弹窗及原显示范围供重试。 */
  private async selectServer(server: ServerEntry): Promise<void> {
    if (!this.dialogActive || this.switching) return;
    this.switching = true;
    const generation: number = ++this.selectionGeneration;
    try {
      const mgr: ServerManager = ServerManager.getInstance();
      // 当前项也调用管理器，不能绕过待恢复分区的确认。
      const saved: boolean = await mgr.switchTo(null, server.id);
      if (!this.dialogActive || generation !== this.selectionGeneration) return;
      if (!saved || mgr.getCurrentServer()?.id !== server.id) {
        showToast(this.getUIContext(), $r('app.string.notify_operation_failed'));
        return;
      }
      // ID 与范围分步确认；范围失败保留已确认 ID，显示范围维持原样，留窗供重试。
      const rangeSaved: boolean = await mgr.setViewAllMode(false);
      if (!this.dialogActive || generation !== this.selectionGeneration) return;
      if (!rangeSaved || mgr.getViewAllMode() || mgr.getCurrentServer()?.id !== server.id) {
        showToast(this.getUIContext(), $r('app.string.notify_operation_failed'));
        return;
      }
      this.close();
    } catch (_err) {
      // 不显示异常正文，避免服务器地址、Token 等内容进入提示。
      if (this.dialogActive && generation === this.selectionGeneration) {
        showToast(this.getUIContext(), $r('app.string.notify_operation_failed'));
      }
    } finally {
      // 老请求不能清除重新打开后的新请求忙状态。
      if (generation === this.selectionGeneration) this.switching = false;
    }
  }

  private close(): void {
    const wasActive: boolean = this.dialogActive;
    this.dialogActive = false;
    const generation: number = ++this.selectionGeneration;
    this.switching = false;
    try {
      this.controller.close();
    } catch (_err) {
      // 关闭失败且组件仍在时允许继续操作，已失效的旧回调仍不得回写。
      if (generation === this.selectionGeneration) this.dialogActive = wasActive;
    }
  }

  private dialogHeight(): number {
    return 64 + Math.min((this.serverList.length + 1) * (ROW_HEIGHT + 8), LIST_MAX_HEIGHT) + 24;
  }

  /** HDS 标题栏 mainTitle 按当前语言同步取回资源文案。 */
  private localizedTitle(): string {
    const context = AppContextStore.getInstance().getContext();
    return context ? context.resourceManager.getStringSync($r('app.string.ntf_switch_service_title').id) : '';
  }

  // 单选指示器：选中=品牌色圆环+实心内点，未选中=描边圆环（仅展示，点击由整行 onClick 承接）
  @Builder
  private radioIndicator(selected: boolean) {
    Stack({ alignContent: Alignment.Center }) {
      Row()
        .width(20)
        .height(20)
        .borderRadius(10)
        .border({
          width: 2,
          color: selected ? $r('app.color.color_brand') : $r('app.color.color_border_default')
        });
      if (selected) {
        Row()
          .width(10)
          .height(10)
          .borderRadius(5)
          .backgroundColor($r('app.color.color_brand'));
      }
    }
    .width(20)
    .height(20);
  }

  // 通用选项行：所有分支统一降级玻璃样式（选中=选中玻璃+品牌描边/主标题，未选中=抬升玻璃+默认描边）
  @Builder
  private optionRow(primary: ResourceStr, secondary: ResourceStr, selected: boolean, onTap: () => void) {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(primary)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(selected ? $r('app.color.color_brand') : $r('app.color.color_text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
        Text(secondary)
          .fontSize(13)
          .fontColor($r('app.color.color_text_hint'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start);

      this.radioIndicator(selected);
    }
    .width('100%')
    .height(ROW_HEIGHT)
    .padding({ left: ROW_CONTENT_PADDING, right: ROW_CONTENT_PADDING })
    .backgroundColor(selected ? $r('app.color.color_bg_selected_glass') : $r('app.color.color_bg_card_glass'))
    .borderRadius(10)
    .border({
      width: 1,
      // 深色下 color_border_subtle 与暗面板对比不足，未选中行用 default 勾边
      color: selected ? $r('app.color.color_brand') : $r('app.color.color_border_default')
    })
    .enabled(!this.switching)
    .onClick(() => {
      onTap();
    });
  }

  // 「全部通知」行
  @Builder
  private allRow(): void {
    this.optionRow($r('app.string.ntf_all_notifications'), $r('app.string.ntf_all_notifications_desc'),
      this.isAllSelected(), (): void => {
        this.selectAll();
      });
  }

  // 服务器行：主标题为名称（无名时取 host），副标题为 baseURL
  @Builder
  private serverRow(s: ServerEntry): void {
    this.optionRow(s.name && s.name.length > 0 ? s.name : extractHost(s.baseURL), s.baseURL,
      this.isServerSelected(s.id), (): void => {
        this.selectServer(s);
      });
  }

  @Builder
  private serverListScroll() {
    Scroll(this.listScroller) {
      Column({ space: 8 }) {
        this.allRow();
        ForEach(this.serverList, (s: ServerEntry) => {
          this.serverRow(s);
        }, (s: ServerEntry) => s.id)
      }
      .width('100%')
      // 普通行不再自带水平内缩，容器统一叠加左右内边距，与标题左右边缘对齐
      .padding({ left: CONTENT_SIDE_INSET, right: CONTENT_SIDE_INSET, top: 8, bottom: 16 });
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
    .clip(!shouldUseSystemMaterialPath(this.immersiveLightEnabled));
  }

  @Builder
  private fallbackTitle() {
    Row() {
      Text($r('app.string.ntf_switch_service_title'))
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.color_text_primary'))
        .layoutWeight(1);
      Image($r('app.media.close'))
        .width(24)
        .height(24)
        .objectFit(ImageFit.Contain)
        .fillColor($r('app.color.color_text_hint'))
        .padding(4)
        .draggable(false)
        .onClick(() => this.close());
    }
    .width('100%')
    .height(64)
    .padding({ left: CONTENT_SIDE_INSET, right: CONTENT_SIDE_INSET - 4 });
  }

  build() {
    if (shouldUseSystemMaterialPath(this.immersiveLightEnabled)) {
      HdsNavigation() {
        this.serverListScroll();
      }
      .titleBar({
        enableComponentSafeArea: true,
        content: {
          // HDS 标题栏主标题按当前语言同步取回字符串，兼容其 string 类型的标题字段。
          title: { mainTitle: this.localizedTitle() },
          // 关闭按钮交给 HDS 标题栏绘制，才能与标题栏材质和滚动模糊保持一致。
          menu: {
            value: [{
              content: {
                icon: $r('sys.symbol.xmark'),
                type: IconStyleMode.SMALL,
                action: (): void => this.close()
              }
            }]
          }
        },
        style: {
          // MODAL 默认状态和滚动后状态的图标色可能不同；明确指定颜色避免浅色材质上看不见关闭符号。
          originalStyle: {
            contentStyle: {
              menuStyle: { iconColor: $r('app.color.color_text_primary') }
            }
          },
          scrollEffectStyle: {
            contentStyle: {
              menuStyle: { iconColor: $r('app.color.color_text_primary') }
            }
          },
          systemMaterialEffect: {
            materialType: hdsMaterial.MaterialType.ADAPTIVE,
            materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
          }
        }
      })
      .titleMode(HdsNavigationTitleMode.MODAL)
      // 强制单栏 Stack：弹窗容器 ≥600vp 时 Auto 模式会切 Split，出现窄 navBar + 空白内容区
      .mode(NavigationMode.Stack)
      .bindToScrollable([this.listScroller])
      .width('100%')
      .height(this.dialogHeight())
      .backgroundColor(Color.Transparent)
      .borderRadius(14)
      .clip(true);
    } else {
      Column() {
        this.fallbackTitle();
        this.serverListScroll();
      }
      .width('100%')
      .height(this.dialogHeight())
      .backgroundColor(Color.Transparent)
      .borderRadius(14)
      .clip(true)
      .borderWidth(shouldUseLoadedMaterialStyle(this.immersiveLightEnabled, this.immersiveMaterialLoaded) ? 0 : 1)
      .borderColor($r('app.color.color_border_subtle'));
    }
  }
}
