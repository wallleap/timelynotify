/* Hvigor 可能在用例失败时零退出；逐项记录与末尾汇总必须一致且全部成功。 */
const fs = require('node:fs');

/** 严格读取当前工具链的文本报告，缺记录、未知状态或截断均拒绝。 */
function validateReport(text) {
  const counts = { Success: 0, Failure: 0, Error: 0, Ignore: 0 };
  const identities = new Set();
  let suite = '';
  let pending = '';
  let summary = null;
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line) continue;
    if (summary) throw new Error('汇总后出现额外内容');
    const totals = /^Tests run: (\d+), Failure: (\d+), Error: (\d+), Pass: (\d+), Ignore: (\d+)$/.exec(line);
    if (totals) {
      if (pending) throw new Error('用例尚无结果');
      summary = totals.slice(1).map(Number);
    } else if (line.startsWith('class=')) {
      if (pending) throw new Error('切换套件时用例尚无结果');
      suite = line.slice(6).trim();
      if (!suite) throw new Error('套件名称为空');
    } else if (line.startsWith('test=')) {
      if (!suite || pending) throw new Error('用例缺少套件或上一项结果');
      pending = line.slice(5).trim();
      const identity = JSON.stringify([suite, pending]);
      if (!pending || identities.has(identity)) throw new Error('用例名称为空或记录重复');
      identities.add(identity);
    } else if (line.startsWith('result=')) {
      const result = line.slice(7);
      if (!pending || !Object.hasOwn(counts, result)) throw new Error('结果无对应用例或状态未知');
      counts[result]++;
      pending = '';
    } else if (!pending) {
      throw new Error('报告包含无法识别的记录');
    }
    // 用例与 result 之间可能有错误堆栈；不输出这些内容，最终由状态及汇总判定。
  }
  if (!summary || pending || !identities.size) throw new Error('报告为空、不完整或缺少汇总');
  const [total, failure, error, pass, ignore] = summary;
  if (total !== identities.size || failure !== counts.Failure || error !== counts.Error ||
    pass !== counts.Success || ignore !== counts.Ignore || total !== failure + error + pass + ignore) {
    throw new Error('逐项结果与汇总计数不一致');
  }
  if (failure || error || ignore) throw new Error(`测试未全部成功：失败 ${failure}，错误 ${error}，忽略 ${ignore}`);
  return total;
}

if (require.main === module) {
  try {
    const file = process.argv[2];
    if (!file) throw new Error('缺少结果文件参数');
    const total = validateReport(fs.readFileSync(file, 'utf8'));
    console.log(`Hypium 结果校验通过：${total}/${total} 项成功`);
  } catch (error) {
    console.error(`Hypium 结果校验失败：${error.message}`);
    process.exitCode = 1;
  }
}

module.exports = { validateReport };
