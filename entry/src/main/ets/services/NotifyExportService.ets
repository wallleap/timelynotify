import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NotifyMessage } from '../model/NotifyMessage';
import { compareNotifyOrder, notifyIdentity, originalDeviceKey } from '../utils/NotifyIdentity';
import { MessageCacheStore } from './MessageCacheStore';
import { ServerManager } from './ServerManager';
import { AppContextStore } from '../common/AppContextStore';
import { DOMAIN } from '../common/Constant';

const EXPORT_TAG: string = 'NotifyExportSvc';

/** 读取当前语言的字符串资源（导出结果文案）；Context 未就绪时回退空串 */
function tr(res: Resource, arg1?: string | number, arg2?: string | number): string {
  const ctx: common.Context | null = AppContextStore.getInstance().getContext();
  if (ctx === null) {
    return '';
  }
  if (arg1 === undefined) {
    return ctx.resourceManager.getStringSync(res.id);
  }
  if (arg2 === undefined) {
    return ctx.resourceManager.getStringSync(res.id, arg1);
  }
  return ctx.resourceManager.getStringSync(res.id, arg1, arg2);
}

/** 导出文件中通知 extras 的显式类型，满足 ArkTS 对对象字面量的约束。 */
class NotifyExportExtras {
  device_key: string = '';
  subtitle: string = '';
  // 与服务端 extras.markdown 一致，导出保留可再次渲染的原文。
  markdown: string = '';
  icon: string = '';
  image: string = '';
  group: string = '';
  inboxcontent: string[] = [];
  ciphertext: string = '';
  iv: string = '';
  isarchive: string = '1';
  expires_at: number = 0;
  // 点击跳转 URL（对应通知 extras.url）
  url: string = '';
  // 待复制文本（对应通知 extras.copy）
  copy: string = '';
  // 是否自动复制（对应通知 extras.autocopy，真值 "1"/"0"）
  autocopy: string = '0';
}

/** 导出文件中单条通知的显式结构。 */
class NotifyExportMessage {
  id: number = 0;
  appid: number = 0;
  title: string = '';
  message: string = '';
  priority: number = 0;
  date: string = '';
  extras: NotifyExportExtras = new NotifyExportExtras();
}

/** 全部本地通知导出结果：UI 层据此展示 Toast。 */
export class ExportAllResult {
  // 是否成功写入文件
  ok: boolean = false;
  // 写入的通知条数（成功时 > 0）
  count: number = 0;
  // 用户在系统保存对话框中取消（静默结束，不弹 Toast）
  cancelled: boolean = false;
  // 失败时的错误文案（UI 层展示）
  errorMsg: string = '';
}

/** 选中通知的系统文件导出服务，保持页面只负责触发与提示。 */
export class NotifyExportService {
  /** 正数为成功条数，0 仅表示取消，-1 保留未注册语义；读取及文件失败拒绝，由页面提示。 */
  static async exportSelected(context: common.UIAbilityContext, deviceKeys: string[], selectedIds: string[]): Promise<number> {
    // 导出固定调用时的来源和选择；初始化、查库及系统选择器等待期间不跟随页面变化。
    const keys: string[] = Array.from(new Set<string>(deviceKeys));
    const ids: Set<string> = new Set<string>(selectedIds);
    const visible: Set<string> = new Set<string>(keys);
    const idsByDevice: Map<string, number[]> = new Map<string, number[]>();
    // 仅接受 notifyIdentity 的规范复合身份，不合并不同来源的相同数字 ID。
    for (const identity of Array.from(ids)) {
      try {
        const parsed: Object = JSON.parse(identity);
        if (!(parsed instanceof Array) || parsed.length !== 2 || typeof parsed[0] !== 'string' ||
          typeof parsed[1] !== 'number' || !Number.isSafeInteger(parsed[1] as number) ||
          JSON.stringify(parsed) !== identity || !visible.has(parsed[0] as string)) continue;
        const sourceKey: string = parsed[0] as string;
        const sourceIds: number[] = idsByDevice.get(sourceKey) ?? [];
        sourceIds.push(parsed[1] as number);
        idsByDevice.set(sourceKey, sourceIds);
      } catch (_ignore) {
        // 非法选择不会扩大到整来源或其它来源查询。
      }
    }
    await ServerManager.getInstance().ensureLoaded();
    const deviceKey: string = await ServerManager.getInstance().getCurrentDeviceKey(null);
    if (!deviceKey || deviceKey.length === 0) {
      return -1;
    }
    // 按原来源顺序读取已选身份，覆盖未加载历史，但跳过没有选中项的来源。
    const all: NotifyMessage[] = [];
    for (let i = 0; i < keys.length; i++) {
      const sourceIds: number[] | undefined = idsByDevice.get(keys[i]);
      if (sourceIds === undefined) continue;
      const portion: NotifyMessage[] | null = await MessageCacheStore.loadAllForExport(keys[i], sourceIds);
      if (portion === null) throw new Error(tr($r('app.string.nexport_read_failed')));
      all.push(...portion);
    }
    const selected: NotifyMessage[] = all.filter((message: NotifyMessage) => ids.has(notifyIdentity(message)));
    if (selected.length === 0) {
      throw new Error(tr($r('app.string.nexport_none')));
    }
    // 保存选择器打开前完成序列化；UTF-8 字节长度用于判断实际写入是否完整。
    const text: string = NotifyExportService.serializeMessages(selected, deviceKey);
    const expectedBytes: number = util.TextEncoder.create('utf-8').encodeInto(text).length;
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [`timelynotify_selected_${NotifyExportService.fileTime(new Date())}.txt`];
    options.fileSuffixChoices = [tr($r('app.string.nexport_txt_file_type'))];
    const uris: string[] = await new picker.DocumentViewPicker(context).save(options);
    if (uris.length === 0) {
      return 0;
    }
    // Picker 已交付用户选定的目标；覆盖时截断旧尾部。失败不伪装成取消，也不删除目标文件。
    const file: fileIo.File = fileIo.openSync(uris[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
    try {
      const written: number = fileIo.writeSync(file.fd, text);
      if (written !== expectedBytes) throw new Error(tr($r('app.string.nexport_failed')));
    } finally {
      // 写入异常也关闭；关闭失败同样拒绝，不能在文件未确认完成时提示成功。
      fileIo.closeSync(file);
    }
    return selected.length;
  }

  /**
   * 导出本地数据库中所有来源的未过期通知为 txt 文件（JSON 数组格式，2 空格缩进）。
   * 完整流程：
   *  1. 从本地数据库读取全部未过期通知，不受当前服务器及列表分页限制
   *  2. DocumentViewPicker 拉起系统保存对话框（无需权限），用户选择位置后写入 txt
   *  3. 返回 ExportAllResult 供 UI 层展示 Toast
   *
   * @param context UIAbilityContext（DocumentViewPicker 需要）
   * @returns ExportAllResult：ok / count / cancelled / errorMsg
   */
  static async exportAll(context: common.UIAbilityContext): Promise<ExportAllResult> {
    const result: ExportAllResult = new ExportAllResult();
    try {
      const messages: NotifyMessage[] | null = await MessageCacheStore.loadEveryStoredForExport();
      if (messages === null) {
        result.errorMsg = tr($r('app.string.nexport_read_failed'));
        return result;
      }
      messages.sort(compareNotifyOrder);
      if (messages.length === 0) {
        result.errorMsg = tr($r('app.string.nexport_none'));
        return result;
      }
      const text: string = NotifyExportService.serializeMessages(messages, '');
      // 与选中导出一致，按 UTF-8 字节数判断完整写入，不能用 JS 字符串长度。
      const expectedBytes: number = util.TextEncoder.create('utf-8').encodeInto(text).length;

      // 系统保存对话框：预设文件名 + txt 过滤；Picker 保存无需申请权限
      const saveOptions = new picker.DocumentSaveOptions();
      saveOptions.newFileNames = [`timelynotify_export_${NotifyExportService.fileTime(new Date())}.txt`];
      saveOptions.fileSuffixChoices = [tr($r('app.string.nexport_txt_file_type'))];
      const docPicker = new picker.DocumentViewPicker(context);
      const uris: string[] = await docPicker.save(saveOptions);
      if (uris.length === 0) {
        result.cancelled = true;
        return result;
      }

      // 覆盖用户选定的文件时截断旧尾部；文件操作失败统一交给外层返回失败结果。
      const file = fileIo.openSync(uris[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        const written: number = fileIo.writeSync(file.fd, text);
        if (written !== expectedBytes) throw new Error(tr($r('app.string.nexport_failed')));
      } finally {
        // 写入异常也关闭；关闭失败不能被吞掉后继续报告导出成功。
        fileIo.closeSync(file);
      }

      result.ok = true;
      result.count = messages.length;
      hilog.info(DOMAIN, EXPORT_TAG, '通知导出完成：count=%{public}d', result.count);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      hilog.warn(DOMAIN, EXPORT_TAG, '导出通知失败：%{public}s', msg);
      result.errorMsg = tr($r('app.string.nexport_failed'));
    }
    return result;
  }

  private static fileTime(date: Date): string {
    const pad = (value: number): string => value < 10 ? `0${value}` : String(value);
    return `${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())}_${pad(date.getHours())}${pad(date.getMinutes())}${pad(date.getSeconds())}`;
  }

  /** 将本地通知转换为兼容既有 Gotify 导出格式的 JSON 数组。 */
  static serializeMessages(messages: NotifyMessage[], deviceKey: string): string {
    const raw: NotifyExportMessage[] = messages.map((message: NotifyMessage) =>
      NotifyExportService.toRaw(message, deviceKey));
    return JSON.stringify(raw, null, 2);
  }

  private static toRaw(message: NotifyMessage, deviceKey: string): NotifyExportMessage {
    const raw: NotifyExportMessage = new NotifyExportMessage();
    raw.id = message.id;
    raw.appid = message.appid;
    raw.title = message.title;
    raw.message = message.body;
    raw.priority = message.priority;
    raw.date = message.date.length > 0 ? message.date : message.createdAt;
    raw.extras.device_key = message.deviceKey.length > 0 ? originalDeviceKey(message.deviceKey) : deviceKey;
    raw.extras.icon = message.icon;
    raw.extras.markdown = message.markdown;
    raw.extras.image = message.image;
    raw.extras.group = message.group;
    raw.extras.inboxcontent = message.inboxContent;
    raw.extras.ciphertext = message.ciphertext;
    raw.extras.iv = message.iv;
    raw.extras.isarchive = message.archive ? '1' : '0';
    raw.extras.expires_at = message.expiresAt;
    if (message.subtitle.length > 0) {
      raw.extras.subtitle = message.subtitle;
    }
    if (message.url.length > 0) {
      raw.extras.url = message.url;
    }
    if (message.copy.length > 0) {
      raw.extras.copy = message.copy;
    }
    if (message.autoCopy) {
      raw.extras.autocopy = '1';
    }
    return raw;
  }
}
