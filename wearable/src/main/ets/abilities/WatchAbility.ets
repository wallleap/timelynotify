import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { WatchMessage } from '../services/WatchSyncProtocol';
import { WatchNavigation } from '../services/WatchNavigation';
import { WatchProvisioningService } from '../services/WatchProvisioningService';
import { WatchPushClick, WatchPushLabels, parseWatchPushClick } from '../services/WatchPushPayload';
import { WatchPushService } from '../services/WatchPushService';
import { WatchSyncService } from '../services/WatchSyncService';

const DOMAIN: number = 0x0000;
const TAG: string = 'WatchAbility';

/** 手表端入口：恢复本机配置，连接手机同步快照，并接收华为直接推送。 */
export default class WatchAbility extends UIAbility {
  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    WatchProvisioningService.initialize(this.context);
    WatchSyncService.initialize(this.context);
    WatchPushService.initialize(this, this.context, (): void => {
      WatchSyncService.notifyExternalChange();
    });
    this.handleWatchPushClick(want);
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.handleWatchPushClick(want);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (error) => {
      if (error.code) {
        hilog.error(DOMAIN, TAG, '加载手表首页失败 code=%{public}d', error.code);
        return;
      }
      try {
        windowStage.getMainWindowSync().setWindowBackgroundColor('#000000');
      } catch (_error) {
      }
      WatchPushService.requestNotificationPermission().catch(() => undefined);
    });
  }

  onForeground(): void {
    WatchSyncService.resume().catch(() => undefined);
    WatchPushService.start().catch(() => undefined);
  }

  onBackground(): void {
    WatchSyncService.pause();
  }

  onDestroy(): void {
    WatchSyncService.pause();
    WatchPushService.stop();
  }

  /** 独立推送点击先写入本机通知，再跳转详情；action=none 只缓存并回到首页。 */
  private handleWatchPushClick(want: Want): void {
    try {
      const params: Record<string, Object> | undefined = want.parameters;
      if (!params) {
        return;
      }
      const sourceValue: Object | undefined = params['tn_source_id'];
      const sourceId: string = typeof sourceValue === 'string' ? sourceValue as string : '';
      const click: WatchPushClick = parseWatchPushClick(params,
        WatchProvisioningService.sourceName(sourceId), this.pushLabels());
      if (click.message === null) {
        return;
      }
      const retained: WatchMessage = WatchSyncService.mergeDeliveredMessage(click.message);
      if (click.action !== 'none') {
        WatchNavigation.requestDetail(retained.id);
      }
    } catch (_error) {
      // 来源应用传入的点击数据不可信；格式异常时保持首页可用。
    }
  }

  /** 从手表模块当前语言资源构造推送占位和回退来源文案。 */
  private pushLabels(): WatchPushLabels {
    const labels: WatchPushLabels = new WatchPushLabels();
    const manager = this.context.resourceManager;
    labels.defaultSource = manager.getStringSync($r('app.string.watch_default_source').id);
    labels.encryptedSource = manager.getStringSync($r('app.string.watch_encrypted_source').id);
    labels.encryptedTitle = manager.getStringSync($r('app.string.watch_encrypted_title').id);
    labels.encryptedNote = manager.getStringSync($r('app.string.watch_encrypted_note').id);
    return labels;
  }
}
