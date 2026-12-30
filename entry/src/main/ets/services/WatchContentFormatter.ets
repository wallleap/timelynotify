/** 手表正文内容整理：保留可读文字，不携带手机端复杂渲染布局。 */

/** 去除多余空白，适合标题和来源名称。 */
export function collapseWatchWhitespace(text: string): string {
  return text.replace(/\s+/g, ' ').trim();
}

/** 将有限的 Markdown 转为手表可读纯文本，保留段落、换行、列表和链接地址。 */
export function markdownToWatchText(source: string): string {
  const normalized: string = source.replace(/\r\n?/g, '\n');
  const lines: string[] = normalized.split('\n');
  const output: string[] = [];
  let inFence: boolean = false;
  for (let index: number = 0; index < lines.length; index++) {
    let line: string = lines[index];
    if (/^\s*```/.test(line)) {
      inFence = !inFence;
      continue;
    }
    if (inFence) {
      output.push(line);
      continue;
    }
    if (/^\s*(?:[-*_]\s*){3,}$/.test(line)) {
      output.push('');
      continue;
    }
    line = line.replace(/^\s{0,3}#{1,6}\s+/, '');
    line = line.replace(/^\s*>\s?/, '');
    line = line.replace(/^\s*[-+*]\s+/, '• ');
    line = line.replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1');
    line = line.replace(/\[([^\]]+)\]\(([^)]+)\)/g, '$1（$2）');
    line = line.replace(/<\/?[a-zA-Z][^>]*>/g, '');
    line = line.replace(/[*_~`]/g, '');
    line = line.replace(/\\\\([\\`*{}\[\]()#+\-.!_>])/g, '$1');
    line = line.replace(/\|/g, ' ');
    output.push(line.replace(/\s+$/, ''));
  }
  return output.join('\n').replace(/\n{3,}/g, '\n\n').trim();
}

/** 按字符数截断且不拆开 Emoji 代理对。 */
export function truncateWatchText(text: string, limit: number): string {
  if (text.length <= limit) {
    return text;
  }
  let end: number = Math.max(0, limit);
  if (end > 0) {
    const previous: number = text.charCodeAt(end - 1);
    if (previous >= 0xd800 && previous <= 0xdbff) {
      end--;
    }
  }
  return text.slice(0, end).trimEnd() + '…';
}
