import { resolveBlurStyle, shouldUseSystemMaterialPath } from '../../utils/ImmersiveUtil';

/** 通知多选模式底部操作栏；选择状态与实际动作均由 NotifyView 管理。 */
@Component
export struct NotifyEditActionBar {
  @Prop selectedCount: number = 0;
  // 页面依据当前版本的有效选择计数提供状态，不能用原始数量相等推断全选。
  @Prop allSelected: boolean = false;
  @Prop exporting: boolean = false;
  @Prop navBarHeight: number = 0;
  // 底部导航或侧边导航形态下首页传入的底部遮挡；等于手势条高度时表示没有底部 Tab。
  @Prop bottomInset: number = 0;
  // 手机矮横屏垂直空间紧张，手势指示条上方只保留紧凑间距。
  @Prop compactLandscape: boolean = false;
  @Prop immersiveLightEnabled: boolean = true;
  onCancel: () => void = () => {};
  onToggleAll: () => void = () => {};
  onExport: () => void = () => {};
  onDelete: () => void = () => {};

  private actionBarBottomPadding(): number {
    if (this.compactLandscape) {
      return this.navBarHeight + 4;
    }
    if (this.bottomInset <= this.navBarHeight) {
      return this.navBarHeight + 12;
    }
    return shouldUseSystemMaterialPath(this.immersiveLightEnabled) ? this.navBarHeight + 72 : this.navBarHeight + 64;
  }

  build() {
    Row() {
      Text($r('app.string.common_cancel')).fontSize(15)
        .fontColor($r('app.color.color_text_tertiary')).onClick(() => this.onCancel());
      Blank();
      Text(this.allSelected ? $r('app.string.ntf_deselect_all') :
        $r('app.string.ntf_select_all')).fontSize(15)
        .fontColor($r('app.color.color_text_tertiary')).padding({ right: 16 }).onClick(() => this.onToggleAll());
      Text(this.exporting ? $r('app.string.ntf_exporting') :
        $r('app.string.ntf_export_count', this.selectedCount)).fontSize(15)
        .fontColor(this.selectedCount > 0 && !this.exporting ? $r('app.color.color_brand') : $r('app.color.color_text_hint'))
        .padding({ right: 16 }).onClick(() => this.onExport());
      Text($r('app.string.ntf_delete_count', this.selectedCount)).fontSize(15)
        .fontColor(this.selectedCount > 0 ? $r('app.color.color_error') : $r('app.color.color_text_hint'))
        .onClick(() => this.onDelete());
    }
    .width('100%').padding({ left: 16, right: 16, top: 12,
      bottom: this.actionBarBottomPadding() })
    .backgroundBlurStyle(resolveBlurStyle('bar')!).backgroundColor($r('app.color.color_bg_glass'));
  }
}
