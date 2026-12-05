import { hilog } from '@kit.PerformanceAnalysisKit';
import { NotifyMessageService } from '../services/NotifyMessageService';
import { ExternalLinkService } from '../services/ExternalLinkService';
import { AppContextStore } from '../common/AppContextStore';
import { DOMAIN, KEY_KEYBOARD_HEIGHT_VP, KEY_WINDOW_HEIGHT_VP } from '../common/Constant';
import showToast from './showToast';

const TAG: string = 'ClientTokenDlg';

// 自建服务部署文档（含 client_token 配置说明）
export const DEPLOY_DOCS_URL: string = 'https://docs.timelynotify.oicode.cn/deploy/#client-token';

@Builder
function emptyTokenBuilder(): void {
}

// 客户端 Token 配置弹窗（用于调用 GET /:device_key/message 的 X-Gotify-Key 认证）
@CustomDialog
export struct ClientTokenDialog {
  controller: CustomDialogController = new CustomDialogController({
    builder: emptyTokenBuilder(),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    offset: { dx: 0, dy: 0 },
  });
  @State inputToken: string = '';
  // 同一份输入只允许一个保存任务，失败后保留输入供用户重试。
  @State saving: boolean = false;
  // 主窗口尺寸和键盘高度由 EntryAbility 全局同步；短窗口弹键盘时压缩表单并固定按钮。
  @StorageProp(KEY_WINDOW_HEIGHT_VP) windowHeightVp: number = 0;
  @StorageProp(KEY_KEYBOARD_HEIGHT_VP) keyboardHeightVp: number = 0;

  // 拉取当前已保存的 token 预填
  getInitToken: () => string = () => '';
  // 自定义保存逻辑（可选）；不传则默认保存到「当前服务器」
  saveToken?: ((token: string) => Promise<boolean>) | null = null;
  onSaved: () => void = () => {
  };
  // 服务页可接管跳转以关闭详情 Sheet；通知页无 Sheet 时由弹窗直接打开文档。
  onOpenDocs?: (() => void) | null = null;

  aboutToAppear() {
    this.inputToken = this.getInitToken();
  }

  /** 键盘弹出且窗口较矮时压缩表单；键盘收起后恢复自然内容高度。 */
  private isCompactLandscape(): boolean {
    return this.keyboardHeightVp > 0 && this.windowHeightVp > 0 && this.windowHeightVp <= 700;
  }

  /** 可用高度减去键盘和系统避让间隔，保证取消/保存始终留在可视区。 */
  private compactDialogHeight(): number {
    const availableVp: number = this.windowHeightVp - this.keyboardHeightVp - 32;
    return Math.max(150, Math.min(200, availableVp));
  }

  @Builder
  private tokenFormFields() {
    Column({ space: 12 }) {
      Column({ space: 4 }) {
        Text($r('app.string.clitoken_hint_usage'))
          .fontSize(12)
          .fontColor($r('app.color.color_text_hint'))
          .width('100%');
        Row() {
          Text($r('app.string.clitoken_hint_docs'))
            .fontSize(12)
            .fontColor($r('app.color.color_text_hint'));
          // 点击跳转部署文档（内嵌 WebView，定位到 client_token 说明）
          Text($r('app.string.clitoken_docs_link'))
            .fontSize(12)
            .fontColor($r('app.color.color_brand'))
            .onClick(() => {
              this.openDocs();
            });
        }
        .width('100%');
      }
      .width('100%');

      // 密码样式输入框：全程掩码显示，无查看明文入口（与密码体验一致）
      TextInput({ placeholder: $r('app.string.clitoken_input_placeholder'), text: this.inputToken })
        .type(InputType.Password)
        .enabled(!this.saving)
        .width('100%')
        .height(this.isCompactLandscape() ? 38 : 42)
        .backgroundColor($r('app.color.color_bg_input_glass'))
        .borderRadius(8)
        .padding({ left: 12, right: 12 })
        .onChange((val: string) => {
          this.inputToken = val;
        });
    }
    .width('100%');
  }

  @Builder
  private dialogBody() {
    Text($r('app.string.clitoken_title'))
      .fontSize(17)
      .fontWeight(FontWeight.Bold)
      .width('100%')
      .textAlign(TextAlign.Center);

    if (this.isCompactLandscape()) {
      // 紧凑模式只滚动说明和输入框，标题与按钮固定，避免系统只保证输入框可见而遮住按钮。
      Scroll() {
        this.tokenFormFields();
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring);
    } else {
      this.tokenFormFields();
    }

    Row({ space: 8 }) {
      Button($r('app.string.common_cancel'))
        .layoutWeight(1)
        .height(this.isCompactLandscape() ? 36 : 40)
        .fontSize(14)
        .backgroundColor(Color.Transparent)
        .fontColor($r('app.color.color_text_secondary'))
        .borderRadius(8)
        .onClick(() => {
          this.close();
        });

      Button($r('app.string.common_save'))
        .layoutWeight(1)
        .height(this.isCompactLandscape() ? 36 : 40)
        .fontSize(14)
        .backgroundColor($r('app.color.color_brand'))
        .borderRadius(8)
        .enabled(!this.saving)
        .onClick(() => {
          this.save();
        });
    }
    .width('100%');
  }

  build() {
    if (this.isCompactLandscape()) {
      Column({ space: 8 }) {
        this.dialogBody();
      }
      .width('100%')
      .height(this.compactDialogHeight())
      .padding({ left: 18, right: 18, top: 12, bottom: 12 })
      .backgroundColor(Color.Transparent)
      .borderRadius(14)
      .clip(true);
    } else {
      Column({ space: 12 }) {
        this.dialogBody();
      }
      .width('100%')
      .padding(18)
      .backgroundColor(Color.Transparent)
      .borderRadius(14);
    }
  }

  private close(): void {
    try {
      this.controller.close();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'close 失败');
    }
  }

  // 先关 Token 弹窗；有父组件回调时由其处理 Sheet，否则直接打开文档。
  private openDocs(): void {
    this.close();
    if (this.onOpenDocs) {
      this.onOpenDocs();
      return;
    }
    ExternalLinkService.openSharePage(this.getUIContext(), DEPLOY_DOCS_URL,
      this.titleText($r('app.string.clitoken_docs_link')));
  }

  // 路由标题参数需要原始 string：资源经 resourceManager 还原为当前语言文案
  private titleText(res: Resource): string {
    const context = AppContextStore.getInstance().getContext();
    return context ? context.resourceManager.getStringSync(res.id) : '';
  }

  private async save(): Promise<void> {
    if (this.saving) return;
    const token: string = this.inputToken.trim();
    this.saving = true;
    let ok: boolean = false;
    try {
      ok = this.saveToken
        ? await this.saveToken(token)
        : await NotifyMessageService.getInstance().setClientToken(null, token);
    } catch (_err) {
      // 统一处理管理器拒绝和自定义回调异常，不输出可能包含 Token 的错误正文。
      hilog.warn(DOMAIN, TAG, 'Token 保存失败');
    } finally {
      this.saving = false;
    }
    if (!ok) {
      showToast(this.getUIContext(), $r('app.string.clitoken_toast_save_failed'));
      return;
    }
    this.close();
    showToast(this.getUIContext(), $r('app.string.clitoken_toast_saved'), 1200);
    this.onSaved();
  }
}
