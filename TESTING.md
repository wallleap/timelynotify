# 测试运行说明

## 本地 Hypium 逻辑测试

`entry/src/test/List.test.ets` 注册通知逻辑、推送示例和 Markdown 消息测试，不执行原生加密集成用例。使用已安装的 DevEco 工具链运行，无需连接设备：

```bash
hvigorw test --mode module -p product=default -p module=entry@default --no-daemon
```

本地测试通过 Previewer 执行。它的 Context、字符串资源、UTF-8 编码及部分系统接口是模拟实现。资源分类与配置校验测试使用明确的替身，并在退出时恢复原方法；TTL 比较资源身份及格式化参数。真实 UTF-8 字节校验由 `scripts/encryption-config.test.cjs` 使用宿主编码执行实际服务代码补充验证。

如果卡在 `GenerateUnitTestResult`，先检查 Previewer 本地通信、沙箱限制及日志，不要据此判断业务断言失败。结果文件位于 `entry/.test/default/intermediates/test/coverage_data/test_result.txt`，HTML 报告位于 `entry/.test/default/outputs/test/reports/index.html`。当前已实测的本机工具链即使用例失败也可能返回退出码 0 并显示 `BUILD SUCCESSFUL`，因此必须检查结果内容。

构建检查仅在 debug 矩阵执行本地 Hypium，步骤限时 10 分钟。`.github/scripts/run-hypium-tests.sh` 使用严格 Bash 退出规则，运行前只删除固定路径的旧结果文件；Hvigor 非零退出立即失败，零退出后仍由 `check-hypium-result.cjs` 核对逐项状态与末尾汇总。失败、错误、忽略、未知状态、零用例、缺失／空／截断报告及计数不一致均阻断检查，不再容错为成功；缺少 Hypium 依赖声明时保留原跳过规则。工具链报告格式变化时会明确失败，应核对新格式后更新解析器。CI 不自动运行需要设备的原生密码套件。

`scripts/hypium-ci.test.cjs` 在隔离临时仓库执行真实 workflow 步骤，覆盖进程失败、零退出但断言失败、旧报告失效及依赖缺省，并检查解析器的失败关闭行为。CI 的 debug 矩阵在执行 Hypium 前运行该回归。无需新增依赖，可运行 `node --test scripts/hypium-ci.test.cjs`；本地也可在设置工具链 `HVIGORW` 后运行 `bash .github/scripts/run-hypium-tests.sh` 复现相同门禁。

## 原生密码设备测试

`entry/src/ohosTest/ets/test/Crypto.test.ets` 由设备侧 `List.test.ets` 注册，套件名为 `NativeCryptoTest`，包含 13 项测试：

- AES128、AES192、AES256 的可打印随机 Key 长度与字符集。
- 三种算法各自的 CBC、ECB、GCM 解密向量，9 组独立报告。
- CBC、GCM 的无效 IV 精确错误检查。
- GCM 认证标签字节篡改拒绝检查。

这些测试使用固定虚构密钥，不读取用户服务器配置或通知，不保存密钥。套件不模拟 `canIUse`、编码、随机数或原生加密实现；缺少能力时明确失败，不跳过。每项负向用例先成功解密原始向量，避免将“不支持设备”误判成 IV／标签保护通过。篡改操作翻转认证标签的一个比特并重新编码为有效 Base64，不破坏密文主体。

按[华为测试框架指南](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides-V13/arkxtest-guidelines-V13/)，Instrument Test 在设备或模拟器运行。可在 DevEco Studio 连接设备后运行 `Crypto.test.ets`，也可以使用本地工具链：

```bash
# 仅编译设备测试包，编译成功不等于原生测试执行通过。
hvigorw assembleHap --mode module -p product=default -p module=entry@ohosTest -p buildMode=debug --no-daemon

# 先确认设备列表；目标设备需有匹配包名、兼容签名的被测应用。
hdc list targets
HDC_TARGET=127.0.0.1:5555

# 只安装／更新测试模块，不卸载主应用或清除用户数据。
hdc -t "$HDC_TARGET" install -r entry/build/default/outputs/ohosTest/entry-ohosTest-signed.hap
hdc -t "$HDC_TARGET" shell aa test -b cn.oicode.timelynotify -m entry_test \
  -s unittest OpenHarmonyTestRunner -s class NativeCryptoTest -s timeout 15000
```

`HDC_TARGET` 须按实际连接标识调整。签名、设备权限或原生能力不满足时应如实报告，不删除权限、模拟原生成功或把未执行写成通过。判断结果须检查 `OHOS_REPORT_RESULT` 的运行数量、Failure、Error、Pass 和 Ignore，以及 `TestFinished-ResultCode`。

## 防止测试自身误判的回归

`scripts/crypto-instrument.test.cjs` 转译并执行设备测试源码，用 Node 密码实现检查固定向量及断言流程，并注入能力缺失、解密环境错误、无关 IV 错误和错误接受篡改标签的情况。它验证这些故障会让用例失败，不代表 Harmony 原生密码测试已执行。

无需新增依赖；使用已有 TypeScript，按本机安装位置设置入口：

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/crypto-instrument.test.cjs scripts/encryption-config.test.cjs
```

测试产物、设备日志和报告不纳入提交。报告应分别说明本地逻辑、设备测试编译、模拟器原生执行与真机验证结果。
