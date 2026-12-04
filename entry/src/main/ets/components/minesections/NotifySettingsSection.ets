import { hilog } from '@kit.PerformanceAnalysisKit';
import { promptAction, UIContext } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { PreferencesUtil } from '../../utils/PreferencesUtil';
import { NotifyExportService } from '../../services/NotifyExportService';
import { ThemeService } from '../../services/ThemeService';
import showToast from '../showToast';
import { getDialogMaterial } from '../../utils/ImmersiveUtil';
import { DOMAIN, KEY_HOME_TAB_INDEX, KEY_INDEX_PAGE_VISIBLE } from '../../common/Constant';
import { SettingGroup } from '../settings/SettingGroup';
import { SettingCell } from '../settings/SettingCell';
import { SettingArrow } from '../settings/SettingArrow';

const TAG: string = 'NotifySettingsSec';

/**
 * 「通知设置」板块：应用内订阅开关、导出通知与个性化设置。
 * 全自治：自身管理 notifyEnabled/exporting 状态，业务下沉到各 Service。
 */
@Component
export struct NotifySettingsSection {
  // 应用内订阅通知偏好；系统通知权限由 MineView 顶部卡片单独管理。
  @State notifyEnabled: boolean = false;
  // Toggle 视觉值与已保存状态分开，等待确认或写盘时不提前发布说明状态。
  @State notifyToggleValue: boolean = false;
  @State notifyLoading: boolean = true;
  @State notifyBusy: boolean = false;
  private notifyReadGeneration: number = 0;
  private notifyPreferenceValue: string = '';
  // 写入失败可能留下 Preferences 内存候选，恢复完成前不接收新的候选保存。
  private notifyRestorePending: boolean = false;
  private notifyRestoreValue: string = '';
  // 是否正在执行通知导出（读取本地缓存 + 保存全程置 true，防止重复触发）
  @State exporting: boolean = false;
  // 复用主页可见状态，不由父页面维护第二套导出生命周期。
  @StorageProp(KEY_HOME_TAB_INDEX) @Watch('onExportVisibilityChanged') homeTabIndex: number = 0;
  @StorageProp(KEY_INDEX_PAGE_VISIBLE) @Watch('onExportVisibilityChanged') indexPageVisible: boolean = true;
  private exportViewMounted: boolean = false;
  // 离页后即使回到同一 Tab，也不能接收离开前的导出提示。
  private exportPresentationGeneration: number = 0;

  aboutToAppear() {
    this.exportViewMounted = true;
    this.exportPresentationGeneration++;
    this.refreshNotifyEnabled();
  }

  aboutToDisappear() {
    this.exportViewMounted = false;
    this.exportPresentationGeneration++;
    this.notifyReadGeneration++;
  }

  /** 隐藏或离开“我的”使旧提示失效，不取消文件保存或提前解除忙状态。 */
  private onExportVisibilityChanged(): void {
    if (!this.indexPageVisible || this.homeTabIndex !== 2) this.exportPresentationGeneration++;
  }

  /** 结果提示仅交付发起时的可见组件会话；普通数据同步不影响此代次。 */
  private canPresentExportResult(generation: number): boolean {
    return this.exportViewMounted && this.indexPageVisible && this.homeTabIndex === 2 &&
      generation === this.exportPresentationGeneration;
  }

  build() {
    Column({ space: 12 }) {
      SettingGroup() {
        // 开启应用订阅通知（开关）
        SettingCell({
          title: $r('app.string.mine_notifyset_enable_title'),
          description: this.notifyEnabled ? $r('app.string.mine_notifyset_enabled') : $r('app.string.mine_notifyset_disabled'),
          icon: $r('app.media.bell_dot'),
          descriptionColor: this.notifyEnabled ? $r('app.color.color_brand') : $r('app.color.color_text_hint')
        }) {
          Toggle({ type: ToggleType.Switch, isOn: this.notifyToggleValue })
            .enabled(!this.notifyLoading && !this.notifyBusy)
            .selectedColor($r('app.color.color_brand'))
            .onChange((isOn: boolean) => {
              this.onNotifyToggle(isOn);
            });
        }
      }

      // 独立的导出通知卡片（导出所有来源的本地未过期通知为 txt 文件，内容为 JSON 数组）
      SettingGroup() {
        SettingCell({
          title: $r('app.string.mine_notifyset_export_title'),
          icon: $r('app.media.book_up'),
          description: this.exporting ? $r('app.string.mine_notifyset_exporting') : $r('app.string.mine_notifyset_export_desc'),
          clickable: true,
          onActivate: () => this.exportMessages()
        }) {
          // 导出中显示加载指示器，否则显示箭头。
          if (this.exporting) {
            LoadingProgress().width(24).height(24).color($r('app.color.color_brand'));
          } else {
            SettingArrow();
          }
        }
      }

      // 个性化设置入口紧随导出卡片；可用设置项随系统能力变化。
      SettingGroup() {
        SettingCell({
          title: $r('app.string.mine_notifyset_personalization'),
          icon: $r('app.media.paintbrush_vertical'),
          description: $r('app.string.mine_notifyset_personalization_desc'),
          clickable: true,
          onActivate: () => this.openPersonalizationSettings()
        }) {
          SettingArrow();
        }
      }
    }
    .width('100%');
  }

  // 进入个性化设置页；沉浸光感入口由页面按系统能力决定是否显示。
  private async openPersonalizationSettings(): Promise<void> {
    const uiCtx: UIContext = this.getUIContext();
    try {
      await uiCtx.getRouter().pushUrl({ url: 'pages/PersonalizationSettings' });
    } catch (err) {
      const message: string = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, TAG, '跳转个性化设置失败：%{public}s', message);
      showToast(uiCtx, $r('app.string.mine_notifyset_open_personal_failed'));
    }
  }

  /** 读取已保存偏好；旧读取或保存中的内存候选不能覆盖当前确认状态。 */
  private async refreshNotifyEnabled(): Promise<void> {
    const generation: number = ++this.notifyReadGeneration;
    if (this.notifyBusy || this.notifyRestorePending) {
      this.notifyLoading = false;
      return;
    }
    this.notifyLoading = true;
    try {
      const value: string = await PreferencesUtil.getString(null, PreferencesUtil.KEY_NOTIFY_ENABLED, '');
      if (generation !== this.notifyReadGeneration || this.notifyBusy || this.notifyRestorePending) return;
      this.notifyPreferenceValue = value;
      this.notifyEnabled = value === 'true';
      this.notifyToggleValue = this.notifyEnabled;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '读取订阅偏好失败：%{public}s', err instanceof Error ? err.message : String(err));
    } finally {
      if (generation === this.notifyReadGeneration) this.notifyLoading = false;
    }
  }

  /** 所有保存与恢复都检查布尔确认，意外拒绝也统一视为失败。 */
  private async writeNotifyPreference(value: string): Promise<boolean> {
    try {
      return await PreferencesUtil.putString(null, PreferencesUtil.KEY_NOTIFY_ENABLED, value);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '写入订阅偏好失败：%{public}s', err instanceof Error ? err.message : String(err));
      return false;
    }
  }

  /** 补偿原字符串值；失败保留待恢复门禁，仅当前组件运行期间有效。 */
  private async restoreNotifyPreference(): Promise<boolean> {
    if (!this.notifyRestorePending) return true;
    if (!(await this.writeNotifyPreference(this.notifyRestoreValue))) return false;
    this.notifyRestorePending = false;
    return true;
  }

  /** 仅更改本地订阅偏好；初始化、确认与保存期间禁重复，系统通知权限仍由 MineView 管理。 */
  private async onNotifyToggle(isOn: boolean): Promise<void> {
    if (this.notifyLoading || this.notifyBusy || isOn === this.notifyEnabled) return;
    const uiCtx: UIContext = this.getUIContext();
    this.notifyBusy = true;
    this.notifyToggleValue = isOn;
    try {
      if (!(await this.restoreNotifyPreference())) {
        showToast(uiCtx, $r('app.string.notify_save_failed'));
        return;
      }
      const confirmed: boolean = await new Promise<boolean>((resolve: (confirmed: boolean) => void) => {
        const onButtons: promptAction.Button[] = [
          { text: $r('app.string.mine_notifyset_reject'), color: $r('app.color.color_text_tertiary') },
          { text: $r('app.string.mine_notifyset_accept'), color: $r('app.color.color_brand') }];
        const offButtons: promptAction.Button[] = [
          { text: $r('app.string.mine_notifyset_keep'), color: $r('app.color.color_text_tertiary') },
          { text: $r('app.string.mine_notifyset_stop'), color: $r('app.color.color_brand') }];
        uiCtx.getPromptAction().showDialog({
          title: isOn ? $r('app.string.mine_notifyset_sub_on') : $r('app.string.mine_notifyset_sub_off'),
          message: isOn ? $r('app.string.mine_notifyset_sub_on_msg') : $r('app.string.mine_notifyset_sub_off_msg'),
          buttons: isOn ? onButtons : offButtons,
          systemMaterial: getDialogMaterial(),
        }, (err: BusinessError, result: promptAction.ShowDialogSuccessResponse) => {
          if (err) {
            hilog.warn(DOMAIN, TAG, 'showDialog 失败：%{public}s', err.message);
            resolve(false);
            return;
          }
          resolve(result.index === 1);
        });
      });
      if (!confirmed) return;
      // 写前保留原字符串，即使 put 成功而 flush 失败也必须恢复原值。
      this.notifyRestoreValue = this.notifyPreferenceValue;
      this.notifyRestorePending = true;
      if (!(await this.writeNotifyPreference(isOn ? 'true' : 'false'))) {
        await this.restoreNotifyPreference();
        showToast(uiCtx, $r('app.string.notify_save_failed'));
        return;
      }
      this.notifyPreferenceValue = isOn ? 'true' : 'false';
      this.notifyRestorePending = false;
      this.notifyEnabled = isOn;
    } catch (err) {
      // 包括系统确认框同步抛错；回调和保存拒绝均已在各自边界收口。
      hilog.warn(DOMAIN, TAG, '订阅确认失败：%{public}s', err instanceof Error ? err.message : String(err));
    } finally {
      this.notifyToggleValue = this.notifyEnabled;
      this.notifyBusy = false;
    }
  }

  // 导出所有来源的本地通知：调 NotifyExportService.exportAll（读取 + 保存 + 写文件）
  // 成功后展示条数；失败透出原因
  private async exportMessages(): Promise<void> {
    if (this.exporting) {
      return; // 防重复触发
    }
    const generation: number = this.exportPresentationGeneration;
    const uiCtx: UIContext = this.getUIContext();
    const ctx: common.UIAbilityContext | null = ThemeService.getAbilityContext(uiCtx);
    if (!ctx) {
      if (this.canPresentExportResult(generation)) {
        showToast(uiCtx, $r('app.string.mine_notifyset_ctx_failed'));
      }
      return;
    }
    this.exporting = true;
    try {
      const result = await NotifyExportService.exportAll(ctx);
      if (!this.canPresentExportResult(generation) || result.cancelled) {
        return; // 用户取消或原会话已离开，静默结束
      }
      if (!result.ok) {
        showToast(uiCtx, result.errorMsg.length > 0 ? result.errorMsg : $r('app.string.mine_notifyset_export_failed'));
        return;
      }
      showToast(uiCtx, $r('app.string.mine_notifyset_exported', result.count), 1500);
    } finally {
      // 门禁只属于本组件实例，实际导出完成后释放；离页期间仍防止本实例重复触发。
      this.exporting = false;
    }
  }
}
