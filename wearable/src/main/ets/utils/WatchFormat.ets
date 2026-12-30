import { WatchMessage } from '../services/WatchSyncProtocol';

function padTwo(value: number): string {
  return value < 10 ? `0${value}` : `${value}`;
}

/** 列表时间：当天只显示时刻，更早通知显示月日，节省小屏宽度。 */
export function formatWatchShortTime(timestamp: number, now: number = Date.now()): string {
  const date: Date = new Date(timestamp);
  const current: Date = new Date(now);
  if (date.getFullYear() === current.getFullYear() && date.getMonth() === current.getMonth() &&
    date.getDate() === current.getDate()) {
    return `${padTwo(date.getHours())}:${padTwo(date.getMinutes())}`;
  }
  return `${date.getMonth() + 1}/${date.getDate()}`;
}

/** 详情页完整日期，使用无语言歧义的数字格式。 */
export function formatWatchFullTime(timestamp: number): string {
  const date: Date = new Date(timestamp);
  return `${date.getFullYear()}/${padTwo(date.getMonth() + 1)}/${padTwo(date.getDate())} ` +
    `${padTwo(date.getHours())}:${padTwo(date.getMinutes())}`;
}

/** 六位纯数字验证码按三三分组，其他字母数字保持原样。 */
export function formatVerificationCode(code: string): string {
  if (/^\d{6}$/.test(code)) {
    return `${code.slice(0, 3)} ${code.slice(3)}`;
  }
  return code;
}

/** 卡片标题为空时回退到副标题或正文首行，避免出现空白卡片。 */
export function watchMessageTitle(message: WatchMessage): string {
  if (message.title.trim().length > 0) {
    return message.title.trim();
  }
  if (message.subtitle.trim().length > 0) {
    return message.subtitle.trim();
  }
  const lines: string[] = message.body.split('\n');
  for (let index: number = 0; index < lines.length; index++) {
    const line: string = lines[index].trim();
    if (line.length > 0) {
      return line;
    }
  }
  return ' ';
}

/** 选择主要预览文字，避免标题与副标题重复。 */
export function watchMessagePreview(message: WatchMessage): string {
  const title: string = message.title.trim();
  const subtitle: string = message.subtitle.trim();
  const body: string = message.body.replace(/\s+/g, ' ').trim();
  if (subtitle.length > 0 && subtitle !== title) {
    return subtitle;
  }
  if (body.length > 0 && body !== title && body !== subtitle) {
    return body;
  }
  return '';
}
