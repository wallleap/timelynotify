import { WatchDeviceOption, WatchSyncService, WatchSyncState, WatchSyncStatus } from '../../services/WatchSyncService';
import { getDialogBackgroundOptions } from '../../utils/ImmersiveUtil';
import { SettingGroup } from '../settings/SettingGroup';
import { SettingCell } from '../settings/SettingCell';
import { SettingDivider } from '../settings/SettingDivider';
import showToast from '../showToast';

/** “我的”页手表同步入口：负责开关、发现目标与本地状态展示，通信由服务层处理。 */
@Component
export struct WatchSyncSection {
  @State syncEnabled: boolean = false;
  @State contentEnabled: boolean = false;
  @State contentBusy: boolean = false;
  @State loading: boolean = true;
  @State busy: boolean = false;
  @State status: WatchSyncStatus = new WatchSyncStatus();
  @State choices: WatchDeviceOption[] = [];
  @State discoveryFailed: boolean = false;
  private mounted: boolean = false;

  aboutToAppear(): void {
    this.mounted = true;
    WatchSyncService.setListener((status: WatchSyncStatus): void => {
      if (!this.mounted) {
        return;
      }
      this.status = status;
      if (!this.contentBusy) {
        this.contentEnabled = status.contentEnabled;
      }
      this.syncEnabled = status.state !== WatchSyncState.DISABLED;
    });
    this.loadState();
  }

  aboutToDisappear(): void {
    this.mounted = false;
    WatchSyncService.setListener(null);
  }

  private async loadState(): Promise<void> {
    const status: WatchSyncStatus = await WatchSyncService.getStatus();
    if (!this.mounted) {
      return;
    }
    this.status = status;
    this.contentEnabled = status.contentEnabled;
    this.syncEnabled = await WatchSyncService.isEnabled();
    this.loading = false;
  }

  private description(): Resource {
    switch (this.status.state) {
      case WatchSyncState.READY:
        return $r('app.string.watch_sync_ready', this.status.deviceName);
      case WatchSyncState.SENDING:
        return $r('app.string.watch_sync_sending', this.status.deviceName);
      case WatchSyncState.NO_DEVICE:
        return $r('app.string.watch_sync_no_device');
      case WatchSyncState.NO_APP:
        return $r('app.string.watch_sync_no_app');
      case WatchSyncState.ERROR:
        return $r('app.string.watch_sync_service_unavailable');
      case WatchSyncState.LOADING:
        return $r('app.string.watch_sync_loading');
      default:
        return $r('app.string.watch_sync_disabled');
    }
  }

  private async onToggle(next: boolean): Promise<void> {
    if (this.busy || this.loading || this.contentBusy) {
      return;
    }
    this.busy = true;
    this.discoveryFailed = false;
    this.choices = [];
    try {
      if (!next) {
        const disabled: boolean = await WatchSyncService.disable();
        if (this.mounted) {
          this.syncEnabled = !disabled;
          if (!disabled) {
            showToast(this.getUIContext(), $r('app.string.watch_sync_save_failed'));
          }
          this.status = await WatchSyncService.getStatus();
        }
        return;
      }
      const devices: WatchDeviceOption[] = await WatchSyncService.discoverDevices();
      if (!this.mounted) {
        return;
      }
      if (devices.length === 0) {
        showToast(this.getUIContext(), $r('app.string.watch_sync_no_device'));
        return;
      }
      if (devices.length > 1) {
        this.choices = devices;
        return;
      }
      const selected: boolean = await WatchSyncService.selectAndEnable(devices[0]);
      if (this.mounted) {
        this.syncEnabled = selected;
        this.status = await WatchSyncService.getStatus();
        if (!selected) {
          showToast(this.getUIContext(), $r('app.string.watch_sync_save_failed'));
        }
      }
    } catch (_error) {
      if (this.mounted) {
        this.discoveryFailed = true;
        showToast(this.getUIContext(), $r('app.string.watch_sync_service_unavailable'));
      }
    } finally {
      if (this.mounted) {
        this.busy = false;
      }
    }
  }

  /** 每次开启前明确确认可离线阅读的设备与风险，取消时恢复服务中的已保存值。 */
  private async toggleContent(next: boolean): Promise<void> {
    if (this.loading || this.busy || this.contentBusy || !this.syncEnabled || next === this.status.contentEnabled) {
      return;
    }
    const deviceId = this.status.deviceId;
    this.contentBusy = true;
    this.contentEnabled = next;
    try {
      if (next) {
        const background = getDialogBackgroundOptions();
        const result = await this.getUIContext().getPromptAction().showDialog({
          title: $r('app.string.watch_content_confirm', this.status.deviceName),
          message: $r('app.string.watch_content_warning'),
          buttons: [
            { text: $r('app.string.common_cancel'), color: $r('app.color.color_text_tertiary') },
            { text: $r('app.string.common_confirm'), color: $r('app.color.color_brand') }
          ],
          systemMaterial: background.systemMaterial,
          backgroundColor: background.backgroundColor,
          backgroundBlurStyle: background.backgroundBlurStyle
        });
        if (!this.mounted || result.index !== 1) {
          return;
        }
      }
      const saved = await WatchSyncService.setContentEnabled(next, deviceId);
      if (this.mounted && (!saved || !next)) {
        showToast(this.getUIContext(), saved ? $r('app.string.watch_content_off') :
          $r('app.string.watch_sync_save_failed'));
      }
    } catch (_error) {
      // 系统返回或关闭确认框时也需要恢复开关。
    } finally {
      const status = await WatchSyncService.getStatus();
      if (this.mounted) {
        this.status = status;
        this.contentEnabled = status.contentEnabled;
        this.contentBusy = false;
      }
    }
  }

  private async choose(option: WatchDeviceOption): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const selected: boolean = await WatchSyncService.selectAndEnable(option);
      if (!this.mounted) {
        return;
      }
      this.syncEnabled = selected;
      this.choices = [];
      this.status = await WatchSyncService.getStatus();
      if (!selected) {
        showToast(this.getUIContext(), $r('app.string.watch_sync_save_failed'));
      }
    } finally {
      if (this.mounted) {
        this.busy = false;
      }
    }
  }

  build() {
    SettingGroup() {
      SettingCell({
        title: $r('app.string.watch_sync_title'),
        description: this.busy ? $r('app.string.watch_sync_discovering') : this.description(),
        icon: $r('app.media.watch'),
        descriptionMaxLines: 4
      }) {
        Toggle({ type: ToggleType.Switch, isOn: this.syncEnabled })
          .enabled(!this.loading && !this.busy && !this.contentBusy)
          .selectedColor($r('app.color.color_brand'))
          .onChange((isOn: boolean): void => {
            this.onToggle(isOn);
          });
      }
      if (this.syncEnabled && this.status.deviceId.length > 0) {
        SettingDivider();
        SettingCell({
          title: $r('app.string.watch_content_title'),
          description: $r('app.string.watch_content_desc'),
          icon: $r('app.media.file_lock')
        }) {
          Toggle({ type: ToggleType.Switch, isOn: this.contentEnabled })
            .enabled(!this.loading && !this.busy && !this.contentBusy)
            .selectedColor($r('app.color.color_brand'))
            .onChange((next: boolean): void => {
              this.toggleContent(next);
            });
        }
      }
      if (this.choices.length > 0) {
        SettingDivider();
        ForEach(this.choices, (option: WatchDeviceOption) => {
          Column() {
            Row({ space: 12 }) {
              Text($r('app.string.watch_sync_choose_device'))
                .fontSize(12)
                .fontColor($r('app.color.color_text_hint'))
                .layoutWeight(1);
              Text(option.name)
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.color_brand'));
            }
            .width('100%')
            .height(52)
            .onClick(() => {
              this.choose(option);
            });
          }
          .padding({ left: 16, right: 16 });
        }, (option: WatchDeviceOption) => option.randomId);
      }
      if (this.discoveryFailed) {
        SettingDivider();
        Text($r('app.string.watch_sync_permission_hint'))
          .fontSize(12)
          .fontColor($r('app.color.color_text_hint'))
          .padding(16)
          .width('100%');
      }
    }
  }
}
