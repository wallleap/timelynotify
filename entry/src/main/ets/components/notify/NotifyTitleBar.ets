import { getEnabledSystemMaterial, resolveBlurStyle, withImmersiveMenuMaterial } from '../../utils/ImmersiveUtil';

/** 通知页标题栏；页面通过回调接管服务器设置、多选和删除操作。 */
@Component
export struct NotifyTitleBar {
  @Prop title: string = '';
  @Prop isEditing: boolean = false;
  @Prop statusBarHeight: number = 0;
  @Prop useHdsLayout: boolean = false;
  // 仅交换标题与操作区的布局侧，标题文字仍按从左到右阅读。
  @Prop holdingLeft: boolean = false;
  // 通知列表离开顶部时，为标题栏右侧的搜索图标按钮预留位置。
  @Prop searchCollapsed: boolean = false;
  // 手机矮横屏把多选入口压缩为图标，为服务器标题保留更多横向空间。
  @Prop compactActions: boolean = false;
  onOpenSettings: () => void = () => {
  };
  onToggleSelection: () => void = () => {
  };
  onDelete: () => void = () => {
  };
  onSearch: () => void = () => {
  };

  build() {
    if (this.useHdsLayout) {
      Row({ space: this.compactActions ? 4 : 8 }) {
        if (this.compactActions) {
          this.compactTitleContent();
          this.compactSelectionPill();
          this.compactOverflowPill();
          if (this.searchCollapsed && !this.isEditing) {
            this.searchPill();
          }
        } else {
          this.titleContent(true);
        }
      }
      .width('100%')
      .direction(this.holdingLeft ? Direction.Rtl : Direction.Ltr)
      .padding({
        left: this.compactActions ? 12 : 16,
        right: this.compactActions ? 12 : 16,
        top: 16,
        bottom: 16
      })
      .alignItems(VerticalAlign.Center);
    } else {
      Row({ space: this.compactActions ? 4 : 8 }) {
        if (this.compactActions) {
          this.compactTitleContent();
        } else {
          Row() {
            this.titleContent(false);
          }
          .layoutWeight(1).width(0)
          .padding({ left: this.holdingLeft ? 48 : 0, right: this.holdingLeft ? 0 : 48 })
          .alignItems(VerticalAlign.Center);
        }

        if (this.compactActions) {
          this.compactSelectionPill();
          this.compactOverflowPill();
        } else {
          this.selectionPill();
          this.deletePill();
        }
        if (this.searchCollapsed && !this.isEditing) {
          this.searchPill();
        }
      }
      .width('100%')
      .direction(this.holdingLeft ? Direction.Rtl : Direction.Ltr)
      .padding({
        left: this.compactActions ? 12 : 16,
        right: this.compactActions ? 12 : 16,
        top: 16 + this.statusBarHeight,
        bottom: 16
      })
      .alignItems(VerticalAlign.Center)
      .backgroundBlurStyle(resolveBlurStyle('bar')!)
      .backgroundColor($r('app.color.color_bg_glass'));
    }
  }

  @Builder
  private compactTitleContent() {
    Row({ space: 2 }) {
      Text(this.title)
        .fontSize(24)
        .fontColor($r('app.color.color_text_primary'))
        .fontWeight(FontWeight.Bold)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(1)
        .onClick(() => this.onOpenSettings());
      Image($r('app.media.select_more'))
        .width(20)
        .height(20)
        .objectFit(ImageFit.Contain)
        .draggable(false)
        .fillColor($r('app.color.color_text_primary'))
        .flexShrink(0)
        .onClick(() => this.onOpenSettings());
    }
    .layoutWeight(1)
    .width(0)
    .alignItems(VerticalAlign.Center)
    .direction(Direction.Ltr)
    .justifyContent(this.holdingLeft ? FlexAlign.End : FlexAlign.Start)
    .onClick(() => this.onOpenSettings());
  }

  @Builder
  private selectionPill() {
    Row() {
      Text(this.isEditing ? $r('app.string.common_cancel') : $r('app.string.ntf_multi_select'))
        .fontSize(16).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.color_text_primary'));
    }
    .height(38)
    .padding({ left: 14, right: 14 })
    .borderRadius(38)
    .alignItems(VerticalAlign.Center)
    .border({ width: 1, color: $r('app.color.color_border_glass') })
    .backgroundBlurStyle(resolveBlurStyle('card')!)
    .backgroundColor($r('app.color.color_bg_glass_control'))
    .onClick(() => this.onToggleSelection());
  }

  @Builder
  private compactSelectionPill() {
    Row() {
      Image(this.isEditing ? $r('app.media.close') : $r('app.media.multi_select'))
        .width(24)
        .height(24)
        .objectFit(ImageFit.Contain)
        .draggable(false)
        .fillColor($r('app.color.color_text_primary'));
    }
    .height(38)
    .width(38)
    .borderRadius(38)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .border({ width: 1, color: $r('app.color.color_border_glass') })
    .backgroundBlurStyle(resolveBlurStyle('card')!)
    .backgroundColor($r('app.color.color_bg_glass_control'))
    .onClick(() => this.onToggleSelection());
  }

  @Builder
  private compactOverflowPill() {
    Row() {
      Image($r('app.media.more'))
        .width(24)
        .height(24)
        .objectFit(ImageFit.Contain)
        .draggable(false)
        .fillColor($r('app.color.color_text_primary'));
    }
    .height(38)
    .width(38)
    .borderRadius(38)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .border({ width: 1, color: $r('app.color.color_border_glass') })
    .backgroundBlurStyle(resolveBlurStyle('card')!)
    .backgroundColor($r('app.color.color_bg_glass_control'))
    .bindMenu(this.compactActionsMenu(),
      withImmersiveMenuMaterial({ placement: Placement.BottomRight, showInSubWindow: true }));
  }

  @Builder
  private compactActionsMenu() {
    Menu() {
      MenuItem({ content: this.isEditing ? $r('app.string.common_delete') : $r('app.string.notify_delete_all_button') })
        .contentFontColor($r('app.color.color_error'))
        .onClick(() => this.onDelete());
    }
    .backgroundBlurStyle(getEnabledSystemMaterial('menu') ? BlurStyle.NONE : BlurStyle.COMPONENT_THICK)
    .backgroundColor(getEnabledSystemMaterial('menu') ? Color.Transparent :
      $r('app.color.color_bg_dialog_glass'));
  }

  @Builder
  private deletePill() {
    Row() {
      Image($r('app.media.trash'))
        .width(24)
        .height(24)
        .objectFit(ImageFit.Contain)
        .draggable(false)
        .fillColor($r('app.color.color_text_primary'));
    }
    .height(38)
    .width(38)
    .borderRadius(38)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .border({ width: 1, color: $r('app.color.color_border_glass') })
    .backgroundBlurStyle(resolveBlurStyle('card')!)
    .backgroundColor($r('app.color.color_bg_glass_control'))
    .onClick(() => this.onDelete());
  }

  @Builder
  private searchPill() {
    Row() {
      Image($r('app.media.search'))
        .width(24)
        .height(24)
        .objectFit(ImageFit.Contain)
        .draggable(false)
        .fillColor($r('app.color.color_text_primary'));
    }
    .height(38)
    .width(38)
    .borderRadius(38)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .border({ width: 1, color: $r('app.color.color_border_glass') })
    .backgroundBlurStyle(resolveBlurStyle('card')!)
    .backgroundColor($r('app.color.color_bg_glass_control'))
    .onClick(() => this.onSearch());
  }

  @Builder
  private titleContent(reserveMenuSpace: boolean) {
    Row({ space: 8 }) {
      Row({ space: 2 }) {
        Text(this.title)
          .fontSize(24)
          .fontColor($r('app.color.color_text_primary'))
          .fontWeight(FontWeight.Bold)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
          .onClick(() => this.onOpenSettings());
        Image($r('app.media.select_more'))
          .width(24)
          .height(24)
          .objectFit(ImageFit.Contain)
          .draggable(false)
          .fillColor($r('app.color.color_text_primary'))
          .flexShrink(0)
          .onClick(() => this.onOpenSettings());
      }
      .layoutWeight(1)
      .width(0)
      .alignItems(VerticalAlign.Center)
      .direction(Direction.Ltr)
      .justifyContent(this.holdingLeft ? FlexAlign.End : FlexAlign.Start)
      .onClick(() => this.onOpenSettings())
      .hitTestBehavior(reserveMenuSpace ? HitTestMode.None : HitTestMode.Default);

      if (reserveMenuSpace) {
        Row()
          .width(this.searchCollapsed ? 168 : 116)
          .height(1)
          .hitTestBehavior(HitTestMode.None);
      }
    }
    .width('100%').alignItems(VerticalAlign.Center)
    .direction(this.holdingLeft ? Direction.Rtl : Direction.Ltr);
  }
}
