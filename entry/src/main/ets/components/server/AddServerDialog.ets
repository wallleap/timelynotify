import { hilog } from '@kit.PerformanceAnalysisKit';
import { display, window } from '@kit.ArkUI';
import { ServerEntry } from '../../model/ServerEntry';
import { ServerManager } from '../../services/ServerManager';
import { KEY_ANTI_PEEP_BLUR } from '../../services/AntiPeepService';
import showToast from '../showToast';
import { DOMAIN } from '../../common/Constant';
import { AppContextStore } from '../../common/AppContextStore';

const TAG: string = 'AddServerDlg';

@Builder
function emptyBuilder(): void {
}

// 添加服务器弹窗：URL + 名称 + 客户端 Token，校验后调用 ServerManager.addServer
@CustomDialog
export struct AddServerDialog {
  @StorageProp(KEY_ANTI_PEEP_BLUR) antiPeepBlur: boolean = false;
  controller: CustomDialogController = new CustomDialogController({
    builder: emptyBuilder(),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    offset: { dx: 0, dy: 0 },
  });
  @State inputURL: string = '';
  @State inputName: string = '';
  @State inputToken: string = '';
  @State adding: boolean = false;
  // 手机横屏配键盘时可用高度很短；仅在键盘真正弹出且窗口较矮时压缩表单。
  @State private compactLandscape: boolean = false;
  @State private compactDialogHeight: number = 220;
  private keyboardHeightPx: number = 0;
  private currentWindow: window.Window | null = null;
  private dialogMounted: boolean = false;
  private keyboardHeightCallback: (height: number) => void = (height: number): void => {
    this.keyboardHeightPx = height;
    this.updateCompactLandscape();
  };
  private displayChangeCallback: () => void = (): void => {
    this.updateCompactLandscape();
  };
  // 添加成功回调（可选，用于外层刷新等）
  onAdded: (entry: ServerEntry | null) => void = (_e: ServerEntry | null) => {
  };

  aboutToAppear(): void {
    this.dialogMounted = true;
    const context = AppContextStore.getInstance().getContext();
    if (context) {
      window.getLastWindow(context).then((win: window.Window) => {
        // 弹窗可能在窗口查找期间关闭；过期 Promise 不能再持有窗口监听。
        if (!this.dialogMounted) {
          return;
        }
        this.currentWindow = win;
        win.on('keyboardHeightChange', this.keyboardHeightCallback);
      }).catch(() => {
        hilog.warn(DOMAIN, TAG, '监听键盘高度失败');
      });
    }
    try {
      display.on('change', this.displayChangeCallback);
    } catch (_err) {
      hilog.warn(DOMAIN, TAG, '监听显示变化失败');
    }
  }

  aboutToDisappear(): void {
    this.dialogMounted = false;
    if (this.currentWindow) {
      try {
        this.currentWindow.off('keyboardHeightChange', this.keyboardHeightCallback);
      } catch (_err) {
        hilog.warn(DOMAIN, TAG, '注销键盘高度监听失败');
      }
      this.currentWindow = null;
    }
    try {
      display.off('change', this.displayChangeCallback);
    } catch (_err) {
      hilog.warn(DOMAIN, TAG, '注销显示变化监听失败');
    }
  }

  /** 键盘弹出且纵向空间不足时切换到紧凑高度；键盘收起后恢复自然表单。 */
  private updateCompactLandscape(): void {
    try {
      const currentDisplay: display.Display = display.getDefaultDisplaySync();
      const density: number = currentDisplay.densityPixels > 0 ? currentDisplay.densityPixels : 1;
      const heightVp: number = currentDisplay.height / density;
      const keyboardVp: number = this.keyboardHeightPx / density;
      // 预留键盘间隔和顶部安全边距；至少保留一个输入项与固定按钮所需的高度。
      const availableVp: number = heightVp - keyboardVp - 32;
      this.compactDialogHeight = Math.max(160, Math.min(220, availableVp));
      this.compactLandscape = this.keyboardHeightPx > 0 && heightVp <= 700;
    } catch (_err) {
      this.compactLandscape = this.keyboardHeightPx > 0;
    }
  }

  // 带标题标签的输入项
  @Builder
  labeledInput(label: ResourceStr, placeholder: ResourceStr, value: string, onChanged: (v: string) => void,
    sensitiveAddress: boolean = false) {
    Column({ space: 6 }) {
      Text(label)
        .fontSize(13)
        .fontColor($r('app.color.color_text_secondary'))
        .width('100%');

      // 背板独立绘制，防窥仅模糊透明输入控件中的地址，保持输入槽轮廓清晰。
      Stack() {
        TextInput({ placeholder: placeholder, text: value })
          .width('100%')
          .height(this.compactLandscape ? 38 : 42)
          .backgroundColor(Color.Transparent)
          .borderRadius(8)
          .padding({ left: 12, right: 12 })
          .blur(sensitiveAddress && this.antiPeepBlur ? 22 : 0)
          .enabled(!this.adding && !(sensitiveAddress && this.antiPeepBlur))
          .copyOption(sensitiveAddress && this.antiPeepBlur ? CopyOptions.None : CopyOptions.LocalDevice)
          .selectionMenuHidden(sensitiveAddress && this.antiPeepBlur)
          .accessibilityLevel(sensitiveAddress && this.antiPeepBlur ? 'no-hide-descendants' : 'auto')
          .onChange((val: string) => {
            onChanged(val);
          });
      }
      .width('100%').height(this.compactLandscape ? 38 : 42).borderRadius(8)
      .backgroundColor($r('app.color.color_bg_input_glass'));
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start);
  }

  @Builder
  private dialogBody() {
    Text($r('app.string.srvadd_title'))
      .fontSize(17)
      .fontWeight(FontWeight.Bold)
      .width('100%')
      .textAlign(TextAlign.Center);

    // 表单内容区：可滚动，底部按钮固定在 Scroll 外
    Scroll() {
      Column({ space: 12 }) {
        this.labeledInput($r('app.string.srvadd_label_url'), $r('app.string.srvadd_hint_url'), this.inputURL,
          (v: string) => { this.inputURL = v; }, true);

        this.labeledInput($r('app.string.srvadd_label_name'), $r('app.string.srvadd_hint_name'), this.inputName,
          (v: string) => { this.inputName = v; });

        this.labeledInput($r('app.string.srvadd_label_token'), $r('app.string.srvadd_hint_token'), this.inputToken,
          (v: string) => { this.inputToken = v; });
      }
      .width('100%');
    }
    .width('100%')
    // 短横屏根高度固定，滚动区通过权重压缩；竖屏保持自然高度和原有最大比例。
    // 紧凑模式不能再给 Scroll 大 maxHeight，否则它会占满 Column 并把固定按钮挤出可视区。
    .layoutWeight(this.compactLandscape ? 1 : 0)
    .constraintSize(this.compactLandscape ? {} : { maxHeight: '60%' })
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring);

    Row({ space: 8 }) {
      Button($r('app.string.common_cancel'))
        .layoutWeight(1)
        .height(this.compactLandscape ? 36 : 40)
        .fontSize(14)
        .backgroundColor(Color.Transparent)
        .fontColor($r('app.color.color_text_secondary'))
        .borderRadius(8)
        .enabled(!this.adding)
        .onClick(() => {
          this.close();
        });

      Button(this.adding ? $r('app.string.srvadd_adding') : $r('app.string.srvadd_add'))
        .layoutWeight(1)
        .height(this.compactLandscape ? 36 : 40)
        .fontSize(14)
        .backgroundColor($r('app.color.color_brand'))
        .borderRadius(8)
        .enabled(!this.adding)
        .onClick(() => {
          this.confirm();
        });
    }
    .width('100%');
  }

  build() {
    if (this.compactLandscape) {
      Column({ space: 8 }) {
        this.dialogBody();
      }
      .padding({ left: 18, right: 18, top: 12, bottom: 12 })
      .width('100%')
      .height(this.compactDialogHeight)
      .backgroundColor(Color.Transparent)
      .borderRadius(14)
      .clip(true);
    } else {
      Column({ space: 12 }) {
        this.dialogBody();
      }
      .padding(18)
      .constraintSize({ maxHeight: '90%' })
      .backgroundColor(Color.Transparent)
      .borderRadius(14)
      .clip(true);
    }
  }

  private close(): void {
    try {
      this.controller.close();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'close add server 失败');
    }
  }

  private async confirm(): Promise<void> {
    if (this.adding) return;
    const url: string = this.inputURL.trim();
    if (!url) {
      showToast(this.getUIContext(), $r('app.string.srvadd_toast_input_url'));
      return;
    }
    // 固定本次输入，等待校验或保存时不读取后续修改的表单值。
    const name: string = this.inputName.trim();
    const token: string = this.inputToken.trim();
    this.adding = true;
    let entry: ServerEntry | null = null;
    try {
      const mgr: ServerManager = ServerManager.getInstance();
      const errMsg: string = await mgr.validateAndPing(url);
      if (errMsg.length > 0) {
        showToast(this.getUIContext(), errMsg);
        return;
      }
      // Token 随条目一起交给管理器保存，首次同步不能先读取到默认 Token。
      entry = await mgr.addServer(null, url, name, token);
    } catch (_err) {
      // 不输出表单、鉴权或异常正文；保留输入供用户重试。
      hilog.warn(DOMAIN, TAG, '添加服务器校验或保存失败');
      showToast(this.getUIContext(), $r('app.string.srvadd_toast_add_failed'));
      return;
    } finally {
      this.adding = false;
    }
    if (entry) {
      showToast(this.getUIContext(), $r('app.string.srvadd_toast_added'), 1200);
      this.close();
      this.onAdded(entry);
    } else {
      showToast(this.getUIContext(), $r('app.string.srvadd_toast_add_failed'));
    }
  }
}
