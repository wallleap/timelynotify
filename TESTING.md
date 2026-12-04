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

## 添加服务器的保存边界

添加服务器时，新列表及当前选中 ID 全部保存确认后，才更新运行时列表、发布变更和启动注册。添加已有地址时，非空 Token 与选中项同样先保存；留空不清除旧 Token，不改变已有名称和设备 Key。失败返回空结果，不显示成功、不启动注册；添加弹窗保留输入并释放忙状态，可重试，重复点击不会并发提交。

添加与删除、切换、Key、Token、重命名共用保存队列，候选基于队列执行时的最新状态；失败时恢复已尝试的原分区，恢复未完成则沿用待恢复门禁，后续保存先补试恢复。添加与切换按请求顺序执行，已确认的新条目不会被后发切换撤销，最终选中项以最后成功提交为准。该保护为进程内补偿，不是跨多个 Preferences 写入的崩溃原子事务；恢复也失败时若进程中断或其它写入刷盘，磁盘仍可能保留部分候选。不改存储格式、迁移历史数据或保证其它服务的 Preferences 写入互斥。

`scripts/server-add.test.cjs` 转译真实管理器并提取实际弹窗确认方法，用整份缓存 flush 的内存／磁盘替身注入 put、flush、异常及恢复失败，覆盖重试、已有地址 Token、并发去重、与 Key／名称更新排队及切换期间的旧结果隔离。地址和凭据均为虚构，不访问真实服务器或应用库，不替代真机存储故障和弹窗交互验证：

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/server-add.test.cjs
```

## 删除服务器的保存边界

删除在保存队列执行时重新核对目标及“至少保留一个”约束。自定义服务先保存候选列表；内置服务先保存删除标记，再保存移除目标后的 Key／Token 映射；删除当前服务时还需确认回退的选中 ID。全部保存确认后才移除运行时条目、发布变更并返回 `true`，不启动额外注册。内置名称覆盖和本地历史命名空间保持原样，不删除本地通知库。

任一步 put／flush 失败或抛错，删除返回 `false`，保留原运行时条目并恢复已尝试的分区；恢复未完成时后续保存先补试恢复。服务页和通知页沿用现有布尔判断，失败时不继续清理解密配置，成功后才进入原清理流程。该保护同样只作进程内补偿，不保证多分区崩溃原子性；解密配置清理本身的失败反馈不在本次修改范围。

`scripts/server-delete.test.cjs` 覆盖各分区写入失败、异常、恢复、重启、并发删除及与添加／Key／名称更新排队，并提取两个页面的实际回调验证失败不清密钥、重试成功才清理。原有 Key 和重命名竞态回归按新顺序检查“先提交，再执行后发删除”，同时保留删除后拒绝迟到更新的断言；注册 HTTP 响应迟到时也不能恢复已删服务。测试使用整份缓存 flush 的存储替身和虚构凭据，不访问真实数据或验证真机存储故障。

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/server-delete.test.cjs scripts/server-device-key.test.cjs scripts/server-rename.test.cjs
```

## 切换服务器的保存边界

`ServerManager.switchTo()` 等待初始化并与增删、鉴权配置排队，只写当前选中 ID。写盘确认前仍返回原当前服务，不发布变更、不启动注册；保存失败或抛异常时返回 `false` 并恢复原选中分区，恢复未完成时先补试恢复。选择已确认的当前项不重复写盘或注册，但也不能绕过待恢复门禁。保存成功后才更新运行时选择并发出事件，后续注册失败不推翻已保存的选择。

快速切换按调用顺序处理，最后一次失败时保留上一项成功选择；目标在排队期间已删除时返回 `false`，不注册已删服务。回归同时覆盖“切换后删除”的回退及“添加后切换”的最终列表与选中项。保护仍为进程内补偿，不保证其它 Preferences 写入互斥或中断恢复的原子性。

`ServerManager.setViewAllMode()` 返回 `Promise<boolean>`，等待初始化并复用服务器配置的保存／恢复队列，只写显示范围分区；写盘成功后才更新运行时范围和发布事件。put／flush 失败或异常返回 `false` 并补偿原值，恢复未完成则阻止后续保存，相同范围请求也不能绕过门禁。缺省仍为全部通知，不改变存储键或格式。

通知服务弹窗选择单服务时，先等待 `switchTo()` 保存确认并复核目标，再等待范围保存，全部成功才关窗；选择“全部通知”也等待范围确认。失败或异常复用中英文“操作失败”提示并留窗重试，等待期间禁用选项连点。ID 成功而范围失败时保留已确认 ID 和原显示范围，不回退成功保存；两步不构成原子事务。

主动关闭或离场会废弃旧 UI 回调，不再由迟到结果提示、发起下一阶段保存或再次关窗；重新打开后，旧请求也不能清除新请求的忙状态。该机制不取消已进入管理器的保存，关闭后已受理的 ID 或范围仍可能保存完成并生效。补偿仅在进程内生效，不保证与其它服务 Preferences 写入互斥或崩溃原子性。

`scripts/server-switch.test.cjs` 转译真实管理器，使用内存／磁盘 Preferences 和注册替身，验证 put、flush、异常、恢复失败、快速切换、删除排队及注册启动时机。无需联网或真实凭据，不验证设备存储故障及弹窗交互：

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/server-switch.test.cjs scripts/server-add.test.cjs scripts/server-delete.test.cjs
```

`scripts/server-view-mode.test.cjs` 转译真实管理器，用 Preferences 内存／磁盘替身覆盖范围独立分区、保存失败恢复、重启、恢复门禁和与服务器选择共用队列；不验证真实设备存储故障。`scripts/server-switch-dialog.test.cjs` 提取实际弹窗生命周期、选择及关闭方法，以可控管理器替身覆盖 ID 与范围两阶段失败保留、连点、当前项确认、关闭／重开后的迟到结果和重试。不加载 ArkUI，不替代设备上的弹窗和禁用状态视觉验证：

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/server-view-mode.test.cjs scripts/server-switch-dialog.test.cjs
```

## 全部通知的本地历史范围

“全部通知”从本地数据库发现所有仍有未过期消息的来源，并合并配置中保留的历史键与来源不明的旧键。服务离线、鉴权失效、被删除或当前没有 deviceKey，都不隐藏已经保存的通知。单服务视图仍按原服务的历史归属筛选；旧来源不会自动成为远端同步或注册目标。

平铺与分组分页、关键词搜索、计数、全选、组选及选中导出使用同一范围，查询时过滤过期通知；“清空全部”及整组删除也包含已删除服务的本地历史，保留现有危险操作确认。删除仍按来源与消息 ID 定位；旧实例或不存在的服务仅清本地，不猜测远端地址。选中导出不再以当前服务注册成功为前提，使用通知自己的来源，避免读取 Key 时触发网络注册；文件完成校验规则不变。

来源读取失败返回 `null`，不把部分来源当作完整范围；页面保留上一份列表和来源快照并提示失败，搜索可重试，范围未就绪或读取失败时不执行全选、组选及全部／整组删除。明确选择的单条仍可按复合身份处理。首次来源读取完成前搜索等待；读取期间切换服务、离页或有新刷新排队时，旧结果不能覆盖新范围。没有迁移、重写历史数据或修改数据库结构。

`scripts/notify-history-scope.test.cjs` 在独立内存 SQLite 上执行真实建表、模型及来源/列表查询，并提取页面刷新、搜索、选择和删除方法。覆盖删除服务、无 Key、旧实例、未知来源、跨来源同 ID、过期过滤、分页、失败重试、读取期间切换及本地清空；同时验证远端候选仍只取现有配置。所有数据虚构，不打开应用数据库，不替代 HarmonyOS RDB 真机耗时或 ArkUI 视觉验证。

页面使用的 `loadAllGroupedLatest()`、`getAllGroupTotals()` 和 `loadAllGroupOlder()` 在数据库不可用、查询、字段读取、游标移动或结果集关闭失败时返回 `null`，不交付空或部分消息／计数；明确空来源及正常无消息仍返回空结果。各已打开结果集在 `finally` 中释放。分组首屏、平铺计数或刷新补回任一组历史失败时，页面保留原消息、计数、分页深度及已吸收的同步版本，显示本地读取错误；远端同步成功不清除此错误，整份快照重试成功才恢复。组内加载更多失败保留原页、提示重试并解除忙状态；旧代次、范围或模式的失败不污染新列表，排队的新刷新仍会执行。测试按真实 SQL 阶段注入上述故障，覆盖第二组计数失败及 501 条组历史的刷新／分页保护。旧的未使用单来源查询未在本项调整。

`getAllIdentities()` 与 `getGroupIdentities()` 同样以 `null` 表示数据库、查询、列／字段、游标或关闭失败，不交付已读出的部分身份；正常空库、空组和明确空来源仍返回空数组。全选、组选及长按“多选分组”失败时保留原选择、提示重试；退出会话、切换来源、较新选择操作或菜单失效后的迟到失败不提示。全部／整组删除拿不到完整身份时，在读取解密失败项、发远端删除或执行本地删除事务前中止，返回现有失败结果。`notify-history-scope.test.cjs` 用真实身份 SQL 注入各阶段故障并检查无删除副作用；`selection-actions.test.cjs` 用可控延迟覆盖空失败／意外异常、重试及旧会话隔离。不改变已知正常身份的删除规则。

删除前的解密失败项检查继续使用原有异常契约：`loadDecryptionFailures()` 对非空来源在数据库不可用或查询、读取、关闭失败时抛错，不把失败当成没有失败项；明确空来源及正常无匹配记录仍返回空数组。结果集统一在 `finally` 释放。页面已有 catch 在任何删除前中止，并通过原失败提示允许重试，同步删除门禁由原 finally 释放；正常当前实例仍先验证实例再删远端，旧来源仍只清本地。`notify-history-scope.test.cjs` 验证身份读取后数据库不可用、部分失败项读取中断、无远端／本地删除副作用、重试顺序及门禁释放，并对已有 `loadDecryptionFailuresByPairs()` 的第二批失败保护作回归。不修改返回类型或删除规则，不验证真实网络和设备存储故障。

四个删除确认入口在打开确认框时记录来源、全部／单服务模式、已选身份或分组，以及服务器配置的值副本。确认前页面会话、范围、选择或远端配置已变化时，旧确认不启动删除；确认后已受理的请求固定原目标，在等待同步暂停、身份查询、失败项读取及远端校验期间都不重新选择当前页面来源。单条／多选按明确身份中的来源检查，不因目标已不在当前视图而跳过失败项。服务器副本只在内存使用，不持久化或记录凭据；仍须探测实际实例，不匹配则保留失败通知。

删除完成可刷新当前可见列表，但旧请求不清除后来产生的选择、不退出新多选会话、不显示旧结果提示，也不关闭后来打开的详情；重新打开同一通知同样算新详情。查询意图及直接选择操作共用递增序号，详情另记录打开代次；收尾刷新等待后再次校验 UI 归属。本次删除使本地来源集合减少时，原操作仍能正常收尾。已发出的删除不能撤销，切换页面不会取消已确认的原目标操作。`notify-history-scope.test.cjs` 以可控确认、同步暂停、真实 SQLite 查询和远端替身验证同 ID 双来源、确认过期、数组／配置变更、实例不匹配及收尾隔离；不加载原生弹窗，不代表真机并发交互已验证。

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/notify-history-scope.test.cjs scripts/selection-actions.test.cjs scripts/selected-export.test.cjs
```

## 已选分组计数的失败状态

`getSelectedGroupCounts()` 与列表、分组总数一致，只统计 `expires_at=0` 或严格晚于本次调用时间点的已选通知；恰好到期即排除，所有来源及每批 500 个 ID 共用同一个时间点，下一次调用重新取时。不修改数据库结构、不清理实际通知或改写选择。正常无匹配返回空 Map，数据库不可用或任一批次查询、字段、游标、关闭失败返回 `null`，不交付部分计数。页面只保留同一来源、同一选择及当前会话的成功计数；无有效快照时，折叠与展开分组均显示“已选 — / 总数”，不退回只统计已加载通知的局部结果。完整查询成功但没有该组时显示真实零值，取消全部选择也立即显示零值。来源或选择变化后，即使 Watch 尚未执行，旧快照也不可用于显示；退出、离页或卸载继续作废在途查询。成功计数额外绑定同步版本：同步发布新版本后，旧值立即不可用于显示，旧版本查询结果也不交付；列表完整刷新成功后补查当前已选计数，来源未变也会重查。列表读取失败不发起该补查，旧版本列表完成时不为新版本发查询；计数失败不撤销成功列表快照，后续成功刷新可重试。非多选、无选择或页面不活跃时不执行计数 SQL。此项不改变勾选、导出或删除行为，不新增后台重试计时器。

`scripts/selected-group-query.test.cjs` 使用内存 SQLite 保留五万条历史、主键计划和 500 ID 分批验证，注入第二批各阶段故障并验证释放、失败与正常空结果及重试；固定隔离时钟覆盖永久／过期／恰好到期／未来到期，跨来源及跨批次推进时钟，验证单次时间点不变、下次重新取时，并对照真实分组总数且检查没有删除数据。`scripts/selection-counts.test.cjs` 执行实际页面方法，以延迟查询验证失败保值、未知、快照隔离和恢复，以及平铺／分组同步后的重查、版本变化和读取失败；执行实际折叠／展开 Builder 的计数与属性传递，并检查中英文占位参数。Text 与组件边界仅记录传参，不代表原生 Watch 调度或真机视觉已经验证。

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/selected-group-query.test.cjs scripts/selection-counts.test.cjs
```

## 刷新后的有效选择核验

列表快照成功交付且同步版本仍为当前版本后，通知页用 `getSelectedIdentities()` 按已选来源、ID 核验仍存在且未过期的通知，剔除失效选择。操作栏继续使用实际选择数组，因此导出／删除数量及全选判断同步恢复；未加载的有效历史仍保留，正常空结果只清选择，不退出多选。核验不扫描未选历史、不加载正文、不删除数据，每来源每批 500 IDs，单次固定过期时间点并保持原选择顺序、去重。

任何批次读取失败返回 `null`，页面保留原选择；查询、字段、游标及关闭失败不交付部分身份，已取得结果集统一释放。核验与分组计数独立，不阻塞已成功的列表交付；核验是异步的，完成前或失败时仍保留原选择数量。列表读取失败不触发核验。结果仅能更新相同选择、来源、同步版本、列表代次和可见多选会话；新选择意图、同快照的较新核验、退出／离页使旧结果失效。自动修正递增选择意图与代次，阻止旧批量操作及旧删除 UI 收尾覆盖修正后的选择；已确认删除仍执行原目标快照，不被取消或替换。

`selected-group-query.test.cjs` 在独立 SQLite 上执行真实有效身份 SQL，覆盖五万行少量选择的主键计划、跨来源、500 条边界、固定时点、规范身份、故障释放、失败重试和无删除副作用。`selection-counts.test.cjs` 执行实际刷新、核验和操作栏 Builder，以可控 Promise 验证成功修正、失败保留、乱序和会话保护，以及修正后全选不误走取消分支；`notify-history-scope.test.cjs` 继续验证已确认删除目标和 UI 收尾隔离。系统存储、UI、网络仍为替身，未证明设备真实 Watch 调度及交互。

## 全选切换的身份集合判断

点击“全选／取消全选”时，先使用 `getAllIdentities()` 读取当前来源的有效身份集合；只有非空全集中的每个身份都已选中，才取消选择，否则替换为完整有效集合。原选择的顺序、残留失效 ID、原始数量及旧列表总数都不再决定取消分支；正常空库清空残留选择，保留多选模式。取消全选也先读库，失败时保留原选择并提示重试，不把失败当作空库。沿用已有的来源、会话、选择快照和较新请求检查，迟到结果不覆盖新选择。

操作栏由通知页提供 `allSelected`，不再自行比较原始数量。只有当前来源、选择、同步版本的有效分组计数完整，列表版本一致、读取无失败且非空时，有效已选数与总数相等才显示“取消全选”；未知、旧快照或空库显示“全选”。这只是当前快照文案，点击仍以新读取的身份集合裁决；导出和删除数量沿用实际选择数组，不改变其动作。

`selection-actions.test.cjs` 覆盖数量相等但身份不同、旧总数、完整全集附带残留 ID、取消读取失败重试及空库；既有乱序、组选与全选互斥回归保留。`selection-counts.test.cjs` 执行实际页面参数传递和操作栏 Text 条件，覆盖有效计数、旧同步版本、未知、选择／来源变化、空库和读取失败的文案。UI 与查询边界仍为替身，不证明原生 Watch 调度或真机交互。

## 批量选择的同步版本隔离

全选（含取消全选）、组选（含整组取消）及长按“多选分组”在发起身份查询时记录 `syncRevision`。等待期间同步换版后，无论旧请求成功、返回 `null` 或抛异常，都不修改当前选择、不弹迟到失败提示；长按入口也不进入多选。查询期间版本变化不自动重试，需要用户重新点击。现有来源、可见会话、选择意图与请求顺序保护保留，同版本的异组操作仍可合并；旧组请求 finally 只清理自己的标记，不影响较新的同组请求。

`selection-actions.test.cjs` 使用可控延迟查询执行真实全选／组选方法，覆盖换版后的成功、空失败及异常、当前版本重新操作，以及旧组收尾不清新标记。`notify-history-scope.test.cjs` 执行实际长按入口，延迟分组身份查询并换版，验证旧结果不进入编辑、不提示，恢复真实身份 SQL 后可重试。无需网络或用户数据；替身验证不等于设备交互，也不保证版本信号发布前或查询完成后的数据库变化与选择具有原子性。

## 选中导出的结果提示归属

通知页发起选中导出时固定来源、选择及选择会话／意图。服务仍按原快照完成读取、选择器保存与文件写入，不因离页、换源、新选择或退出多选而取消。只有原来的可见通知页、多选会话、选择意图、来源和选择都未改变时，才显示成功或失败提示；离页后返回同一选择也因会话代次变化而不接收旧提示。普通同步版本变化本身不使提示失效；若同步导致选择被核验修正，则按新选择处理。

保留单次导出门禁：等待期间不提前清除 `exportingSelected`，也不允许新的保存流程并行；无论旧结果是否仍可提示，都在实际操作 finally 中释放忙状态。系统保存取消仍静默。原来源及选择不会被当前界面替换，不改文件格式、写入完整性检查或关闭失败规则。

`selected-export.test.cjs` 延迟真实服务的系统选择器替身，覆盖成功／失败时的选择、意图、来源、离页返回、Tab、多选重进及卸载变化；检查原文件快照仍写入、旧提示静默、单次门禁及新会话可再次导出。另验证仅普通同步换版时保留原成功／失败／取消规则。文件、系统 Context 与页面生命周期边界为替身，不写用户文件、不证明设备选择器及实际生命周期调度。

## “我的”页全部导出的提示会话

`NotifySettingsSection` 复用主页 Tab 与路由可见状态，组件出现时建立提示会话；离开“我的”、进入其它路由或组件卸载时使旧会话失效。全部导出的成功／失败提示仅交付原来的可见组件会话；离开再返回或卸载后重挂也不接收旧提示。普通数据同步不改变该会话。文件读取、保存和完整性检查继续完成，取消保存仍静默，不改导出内容与格式。

组件内单次导出门禁持续到实际操作 finally，离页不提前清忙；结果无论是否可提示都释放原组件的忙状态。此门禁不增加跨组件实例的全局锁；组件重建后旧实例只释放自身状态，不能清除新实例正在执行的导出。

`all-export.test.cjs` 延迟真实服务的选择器替身，验证隐藏／返回、Tab 切换／返回、卸载／重挂后的迟到成功失败静默、原文件仍完成保存、单次门禁和新会话重试；同时验证重建后旧操作不清新实例的忙状态。测试显式调用真实生命周期与可见状态处理方法，但未验证原生 StorageProp／Watch 调度或设备文档提供方，不读写用户文件。

## 应用订阅偏好的保存确认与恢复

`NotifySettingsSection` 的订阅偏好初始读取完成前禁止切换，确认框与保存／恢复期间共用组件内忙状态，程序化回显或重复事件不再启动新确认。Toggle 视觉值与已确认说明状态分开；保存返回 `true` 后才发布新说明及确认值，取消／弹窗错误／保存失败都恢复视觉值。已有确认文案和纯本地偏好含义不变，不更改系统通知权限或推送链路。

写入失败或拒绝时保留原确认值，并用原字符串执行补偿；原值为默认空字符串时写回空字符串，不删除键。这样避免 put 已修改 Preferences 内存而 flush 失败后，候选值被后续 flush 继续带出。补偿失败保留当前组件的恢复待办；下一次操作先补恢复，恢复仍失败则不打开新确认、不保存新候选，并提示现有“保存失败”。忙状态最终释放，允许后续再次补试。保存或恢复待办期间不重读内存候选；异步读取按代次交付，卸载后的旧读取不能覆盖状态。

此补偿仅存在于当前组件运行期间，不是跨组件实例或崩溃原子事务，不保证其它服务写入 Preferences 时互斥。进程中断、组件丢弃待办或其它写入先刷盘仍可能保留候选；没有修改通用 `PreferencesUtil`，读取失败与键缺省均回退默认值的现有限制保留。

`all-export.test.cjs` 另执行实际订阅读写与确认方法，以独立内存／磁盘替身注入写前、put 后、flush 后失败及异常，验证保存确认、原字符串恢复、恢复失败门禁、重试、初始读取乱序、卸载失效和重复确认。确认框和 Toggle 事件为替身，不验证原生视觉回退、禁用状态或真实 Preferences 故障，未写用户偏好。

## 应用市场返回后的更新复查

`AppUpdateService` 在市场返回的强制检测确认 AVAILABLE 或 CURRENT 后，才消费对应复查标记；检测失败或状态未知时保留标记，下次回前台绕过旧成功结果的六小时节流继续复查，不增加定时重试或错误弹窗。失败仍保留原更新提示点；成功后普通前台检测继续按六小时节流，手动检测继续绕过间隔。

标记采用代次绑定，等待期间新产生的市场操作不被旧结果清除，主动取消标记也不会被旧失败重新激活。若已有检测在打开市场前发起，返回复查等待它结束后再查询，避免用市场操作前的结果替代返回确认；同一代次请求仍共享 SDK 检测，不并发调用。等待期间代次变化或取消后不补发旧代次复查。

`scripts/app-update.test.cjs` 在独立 VM 执行真实服务，使用可控 AppGallery Kit、AppStorage 和时钟替身，覆盖失败／未知重试、标记代次、取消、旧在途检测及同代次并发、节流和手动绕过。测试不联网、不开应用市场，不证明设备 SDK、真实市场结果或实际前后台事件调度。

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/app-update.test.cjs
```

## 防止测试自身误判的回归

`scripts/crypto-instrument.test.cjs` 转译并执行设备测试源码，用 Node 密码实现检查固定向量及断言流程，并注入能力缺失、解密环境错误、无关 IV 错误和错误接受篡改标签的情况。它验证这些故障会让用例失败，不代表 Harmony 原生密码测试已执行。

无需新增依赖；使用已有 TypeScript，按本机安装位置设置入口：

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/crypto-instrument.test.cjs scripts/encryption-config.test.cjs
```

测试产物、设备日志和报告不纳入提交。报告应分别说明本地逻辑、设备测试编译、模拟器原生执行与真机验证结果。

## 服务页解密 Key 缺失的受控恢复

只有已保存非空 `keyRef` 且 Asset Store 明确返回不存在时，服务页解密设置才提示重新输入，并允许二次确认后保存或清除。读取不可用、元数据损坏、旧明文迁移未完成或补偿未完成时不提供恢复；普通 `save/remove` 的保护保持原样。通知页保留既有弹窗加载接口，恢复入口在服务页。恢复时即使关闭解密也必须提供算法、模式、Padding 和 UTF-8 字节长度有效的非空 Key。应优先输入原 Key；不同 Key 无法解密原有密文，应用不能找回遗失的秘密。

回调固定打开时的服务器 ID；受控提交在原队列中处理，先完成待恢复元数据，再核验目标元数据快照和资产仍明确缺失。新资产创建后再次核验，只更新目标项并保留其它服务器最新原始字段；其它旧明文 Key 不在此路径中迁移。清除仅移除目标元数据，不删除旧资产或历史通知。配置变化、旧资产重新出现或读取不可用均拒绝提交，需重新打开检查。

替换先创建独立资产再提交引用。写入失败尝试恢复提交前最新元数据；补偿确认后清理新候选，补偿未确认则保留新资产并沿用进程内门禁。恢复的旧快照本来就缺 Key，不代表找回旧秘密；中断后只能按实际磁盘配置读取，不能保证旧快照已恢复。该机制不提供跨进程 CAS、跨 Asset Store/Preferences 的崩溃原子事务或真实备份恢复保证，不改备份策略、权限或数据结构。成功后沿用重解密与同步重试，失败不启动该成功链路，也不改写历史明文。

`scripts/encryption-config.test.cjs` 执行真实服务，以虚构 Key 和内存／磁盘存储替身覆盖状态区分、关闭时完整校验、过期快照、资产重新出现、并发目标变更、其它服务器字段保留、创建及 put/flush/异常失败、补偿门禁和重启读取。`scripts/encryption-recovery-dialog.test.cjs` 执行实际控制方法，验证二次确认、取消、确认期间连点、关闭后不提交、失败留窗重试及固定服务器回调。测试不读取真实凭据，不访问应用存储，不证明原生 Asset Store 错误、弹窗禁用视觉、沉浸滚动或备份恢复已在设备验证；仍需模拟器／真机检查亮暗主题与实际交互。

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/encryption-config.test.cjs scripts/encryption-recovery-dialog.test.cjs
```
