import { KEY_ANTI_PEEP_BLUR } from '../../services/AntiPeepService';
import { displayGroupTitle, NotifySection } from './NotifyViewTypes';
import { NotifyGroupCountBadge } from './NotifyGroupVisuals';

/** 展开态分组头；选择与收起行为由 NotifyView 回调处理。 */
@Component
export struct NotifyGroupExpandedHeader {
  @StorageProp(KEY_ANTI_PEEP_BLUR) antiPeepBlur: boolean = false;
  @Prop section: NotifySection = { key: '', groupKey: '', messages: [], grouped: false, total: 0 };
  @Prop isEditing: boolean = false;
  @Prop groupSelected: boolean = false;
  // 完整查询的已选数量；读取未知时不能将缺省值显示为真实零值。
  @Prop selectedCount: number = 0;
  @Prop selectedCountKnown: boolean = false;
  onToggle: () => void = () => {};
  onSelectionChange: (selected: boolean) => void = (_selected: boolean) => {};

  /** 多选时展示完整计数或未知占位，不影响实际勾选操作。 */
  @Builder
  private groupCount() {
    if (this.isEditing) {
      Text(this.selectedCountKnown
        ? $r('app.string.ntf_selected_progress', this.selectedCount, this.section.total)
        : $r('app.string.ntf_selected_progress_unknown', this.section.total))
        .fontSize(10).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.color_text_badge')).padding({ left: 8, right: 8, top: 2, bottom: 2 })
        .borderRadius(10).backgroundColor($r('app.color.color_bg_badge'));
    } else {
      NotifyGroupCountBadge({ count: this.section.total });
    }
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        if (this.isEditing) {
          Checkbox().select(this.groupSelected).selectedColor($r('app.color.color_brand')).shape(CheckBoxShape.CIRCLE)
            .onChange((selected: boolean) => this.onSelectionChange(selected));
        } else if (this.section.messages[0].icon.length > 0) {
          Image(this.section.messages[0].icon).width(24).height(24).borderRadius(6).objectFit(ImageFit.Cover).alt($r('app.media.app_icon'));
        } else {
          Image($r('app.media.app_icon')).width(24).height(24).borderRadius(6).objectFit(ImageFit.Cover).draggable(false);
        }
        Text(displayGroupTitle(this.section.groupKey)).blur(this.antiPeepBlur ? 22 : 0).fontSize(15).fontWeight(FontWeight.Bold).fontColor($r('app.color.color_text_primary'))
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1);
        Row() { this.groupCount(); }
          .flexShrink(0).geometryTransition(`gmb:${this.section.groupKey}`)
          .transition(TransitionEffect.OPACITY.animation({ duration: 200 }));
        Image($r('app.media.arrow_right')).width(20).height(20).fillColor($r('app.color.color_text_hint')).draggable(false)
          .rotate({ angle: -90 }).padding({ left: 4, top: 2, bottom: 2 });
      }.width('100%').padding(12).alignItems(VerticalAlign.Center);
      Divider().color($r('app.color.color_border_subtle')).strokeWidth(0.5).margin({ left: 14, right: 14 });
    }
    .width('100%').backgroundColor($r('app.color.color_bg_surface'))
    .borderRadius({ topLeft: 12, topRight: 12, bottomLeft: 0, bottomRight: 0 })
    // Transparent：自己消费触发 onClick，同时事件继续向上传递到 List 让滚动手势识别生效。
    // Block 会拦截 touchmove，导致 header 上无法上下/左右滑动 List。
    .hitTestBehavior(HitTestMode.Transparent).onClick(() => this.onToggle())
    .transition(TransitionEffect.OPACITY.animation({ duration: 200 }))
    // 各文本独立模糊，卡片和图片保持清晰；保护期间禁用操作及无障碍朗读。
    .enabled(!this.antiPeepBlur)
    .accessibilityLevel(this.antiPeepBlur ? 'no-hide-descendants' : 'auto');
  }
}
