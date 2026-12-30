import { pasteboard } from '@kit.BasicServicesKit';

/** 手表端剪贴板写入服务：只复制用户主动触发的纯文本，不读取剪贴板。 */
export class WatchClipboardService {
  /** 写入系统剪贴板并返回是否成功，设备或系统拒绝时静默失败交给界面反馈。 */
  static async copyText(text: string): Promise<boolean> {
    if (text.length === 0) {
      return false;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const system: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      await system.setData(data);
      return true;
    } catch (_error) {
      return false;
    }
  }
}
