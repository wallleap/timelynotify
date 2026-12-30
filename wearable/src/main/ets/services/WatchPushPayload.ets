import { WatchMessage, WATCH_MAX_BODY_CHARS, removeLoneSurrogates, watchHash, watchMessageId }
  from './WatchSyncProtocol';
import { collapseWatchWhitespace, markdownToWatchText, truncateWatchText } from '../utils/WatchContentFormatter';

const TITLE_LIMIT: number = 160;
const FALLBACK_SOURCE_ID: string = 'push';

/** 推送点击页需要的本地化文案，由 Ability 从模块资源读取后注入。 */
export class WatchPushLabels {
  defaultSource: string = '';
  encryptedSource: string = '';
  encryptedTitle: string = '';
  encryptedNote: string = '';
}

/** 一次推送点击解析结果；action 为 none 时只缓存消息并回到首页。 */
export class WatchPushClick {
  message: WatchMessage | null = null;
  action: string = 'alert';
}

function textValue(params: Record<string, Object>, key: string): string {
  const value: Object | undefined = params[key];
  return typeof value === 'string' ? value as string : '';
}

function safeSourceId(value: string): string {
  return /^src-[0-9a-f]{16}$/.test(value) ? value : '';
}

/**
 * 将华为 Push clickAction.data 转换为手表本地消息。
 * 加密快照只保留占位信息，不保存密文、IV 或任何未授权明文。
 */
export function parseWatchPushClick(params: Record<string, Object> | undefined,
  sourceName: string, labels: WatchPushLabels, now: number = Date.now()): WatchPushClick {
  const result: WatchPushClick = new WatchPushClick();
  if (!params) {
    return result;
  }
  result.action = textValue(params, 'tn_action') === 'none' ? 'none' : 'alert';
  const sourceId: string = safeSourceId(textValue(params, 'tn_source_id'));
  const rawMessageId: string = textValue(params, 'tn_message_id');
  const messageId: string = /^[0-9]{1,20}$/.test(rawMessageId) ? rawMessageId : '';
  const encrypted: boolean = textValue(params, 'tn_ct').length > 0 || textValue(params, 'tn_iv').length > 0;
  if (encrypted) {
    const message: WatchMessage = new WatchMessage();
    message.id = sourceId.length > 0 && messageId.length > 0
      ? watchMessageId(sourceId, messageId)
      : watchHash(JSON.stringify(['encrypted', sourceId, messageId, now, textValue(params, 'tn_ct')]));
    message.sourceId = 'encrypted';
    message.sourceName = labels.encryptedSource;
    message.title = labels.encryptedTitle;
    message.subtitle = labels.encryptedNote;
    message.timestamp = now;
    message.isEncrypted = true;
    message.readable = false;
    message.directDelivery = true;
    result.message = message;
    return result;
  }
  const rawTitle: string = textValue(params, 'tn_title');
  const rawMarkdown: string = textValue(params, 'tn_md');
  const rawBody: string = textValue(params, 'tn_body');
  const title: string = truncateWatchText(
    collapseWatchWhitespace(removeLoneSurrogates(rawTitle)), TITLE_LIMIT);
  const cleaned: string = removeLoneSurrogates(rawMarkdown.length > 0
    ? markdownToWatchText(rawMarkdown) : rawBody);
  if (title.length === 0 && cleaned.trim().length === 0) {
    return result;
  }
  const message: WatchMessage = new WatchMessage();
  message.sourceId = sourceId.length > 0 ? sourceId : FALLBACK_SOURCE_ID;
  message.id = sourceId.length > 0 && messageId.length > 0
    ? watchMessageId(sourceId, messageId)
    : watchHash(JSON.stringify([message.sourceId, messageId, now, title, cleaned]));
  message.sourceName = sourceName.length > 0 ? sourceName : labels.defaultSource;
  message.title = title;
  message.body = truncateWatchText(cleaned, WATCH_MAX_BODY_CHARS);
  message.bodyTruncated = cleaned.length > WATCH_MAX_BODY_CHARS;
  message.timestamp = now;
  message.directDelivery = true;
  result.message = message;
  return result;
}
