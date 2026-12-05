#!/usr/bin/env bash
# 保留缺少 Hypium 声明时的跳过规则；执行后同时校验进程和真实报告。
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

if [ "$(uname -s)" = "Linux" ]; then
  message='Hypium 本地单元测试暂不支持 Linux，已在 CI 跳过；请在 macOS、Windows 或本地桌面环境执行。'
  echo "$message"
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "::warning file=.github/workflows/build-check.yml::$message"
  fi
  exit 0
fi

if ! grep -q '@ohos/hypium' entry/oh-package.json5 2>/dev/null \
   && ! grep -q '@ohos/hypium' oh-package.json5 2>/dev/null; then
  echo '未检测到 Hypium 依赖，跳过单元测试'
  exit 0
fi

: "${HVIGORW:?缺少 HVIGORW}"
# 仅删除本步骤将生成的固定结果文件，禁止复用自托管 Runner 上的历史成功报告。
result_file='entry/.test/default/intermediates/test/coverage_data/test_result.txt'
rm -f "$result_file"
echo '=== 执行 Hypium 本地逻辑测试 ==='
"$HVIGORW" test --mode module -p product=default -p module=entry@default --no-daemon 2>&1 | tail -40
node .github/scripts/check-hypium-result.cjs "$result_file"
