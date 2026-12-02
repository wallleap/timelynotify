# 及时通知

TimelyNotify 是使用 ArkTS 开发的鸿蒙端通知 App，希望能尽量对齐 iOS 端的 Bark 功能。

**下载链接**：<https://appgallery.huawei.com/app/detail?id=cn.oicode.timelynotify>（在鸿蒙设备上打开链接）

![](https://cdn.wallleap.cn/img/pic/illustration/20261017112747515.png?imageSlim)

![](https://cdn.wallleap.cn/img/pic/illustration/20261017112714810.png?imageSlim)



服务器端 [timelynotify-server](https://github.com/wallleap/timelynotify-server) 修改自 Bark-server，因此可以只部署这个服务，实现一个
push 链接同时发送通知到 iOS 和 HarmonyOS

> 强烈建议自建服务，相关文档：<https://docs.timelynotify.oicode.cn/deploy/>

TODO:

- [ ] 多语言支持，主要是支持英文
- [ ] 一多开发，适配更多设备
    - [ ] 手机端横屏
    - [ ] 平板端
    - [ ] 手表
- [ ] 等 PushKit API 完善点，实现更多推送参数
    - 鸿蒙 Push Kit 通知点击使用 `actionType=0` 携带定位数据：`action=alert`（默认）同步后打开对应详情，
      单服务器视图会切到来源服务；`none` 只回通知首页，`url` 优先。通知中心的卡片不提供复制等操作按钮。
- [ ] 通知内容处理（详情已支持复制全文、复制链接/验证码，后续能力待完善）
- [ ] 能自己上传音频，传 `sound` 字段作为通知提示音
    - 目前鸿蒙 PushKit 还不能实现，只能在开发时内置到 `rawfile` 目录中（本地通知可以）
- [ ] 通知卡片展示 `image` 和 `icon`
    - 目前只能显示一个到右侧（华为 Push 的 `notification.image` 字段）
    - 左侧的（`overlayIcon`）目前只有语音通讯类能申请（有频次限制）
- [ ] 应用未启动接收消息能存本地数据库
- [ ] 客户端端到端解密（AES128/AES192/AES256，CBC/ECB/GCM，按服务器独立配置）
    - [x] 应用在前台时解密
    - [ ] 应用在未启动时解密，不再显示占位文字

> 目前只申请了 `SUBSCRIPTION` 订阅类权益，能实现的操作有限
>
> **应用未启动**的这两项无法完美实现，推送后台通知可以实现把通知存入数据库，但有频次限制；应用未启动解密这个，鸿蒙暂无 iOS 的`UNNotificationServiceExtension`（有一个推送语音播报消息 `RemoteNotificationExtensionAbility`，但也有限制）
>
> 希望华为后面能把这些放开一点限制，或学苹果的做法

## 功能说明

- 添加服务器时，地址、名称与客户端 Token 一起交给管理器保存，再发布变更并触发注册／同步，避免首次消息请求先使用内置默认 Token。填写已有地址时，非空 Token 会在切换前更新；留空则保留原 Token，新增服务留空时仍使用内置默认值。添加前的 `/ping` 只检查服务可达，添加成功不代表客户端 Token 已通过消息接口鉴权。

- 「我的 → 个性化设置 → 通知行为」提供“通知点击跳转链接”开关，默认开启，保存后立即生效。开启时，点击携带 URL 的系统通知优先跳转链接；关闭时优先打开通知详情，`action=none` 仍只回通知页，未归档、过期、缺少定位信息或来源不可用时回到通知页并按现有逻辑提示。普通推送及解密后补发的本地通知共用该偏好，冷启动会等待已保存的设置，保存失败恢复原开关。应用内列表卡片、长按“查看详情”及主动点击“访问链接”或正文链接不受影响；不修改消息中的 URL 或服务端推送参数。

- 首次进入通知页且本地没有通知时，显示“欢迎使用及时通知”“查看使用指南了解如何使用此应用”和唯一的“查看使用指南”按钮，在应用内打开现有使用指南。按钮下方以弱提示说明“点击上方按钮后将不再显示此提示，后续可点击下方「服务」在文档中查看使用指南”。欢迎提示不阻断同步，连接状态、配置提示和错误重试继续保留；本地加载期间不显示欢迎提示，已有缓存时直接展示通知。点击“查看使用指南”即保存已查看状态，保存成功后返回或重启都不再显示欢迎提示，之后仍可从“服务 → 使用指南”进入。保存失败仍打开指南，但保留欢迎提示供下次重试；小屏可滚动查看全部内容。

- 文字防窥触发时，已打开的通知详情顶部提供“临时显示”，仅解除当前通知文字模糊 30 秒，显示“恢复保护 · Ns”倒计时，可提前恢复。关闭详情、换通知、切 Tab、进入其它页面、进入后台或防窥状态变化时立即清除许可；临时状态不保存、不修改防窥总开关，也不影响其它通知、服务地址或全屏防窥。临时显示仅供阅读，复制、链接、删除与敏感内容朗读仍保持保护；Markdown 继续使用文本回退。

- 通知详情卡片底栏同时提供“复制 Copy 参数内容、复制链接、访问链接”时分两行：Copy 操作独占首行，两个链接操作在第二行等宽排列；只有 Copy 或只有链接时保持原有单行布局。正文与底栏以底色区分，不加顶部横线；两行操作之间使用左右各内缩 16vp 的细线，链接按钮间的竖线保持轻量。

- 通知详情支持显式 `markdown` 字符串正文，使用 `@luvi/lv-markdown-in` 3.4.7 原生渲染；不传、空白或非字符串参数时保持普通正文。Markdown 在详情中优先于 body/收件箱内容，列表、搜索及长按预览继续展示文本；服务器提供的纯文本正文保留用于检索和复制全文，仅有 Markdown 时以原文作为文本回退。支持普通消息与解密载荷，原文独立保存并随通知导出。旧库仅新增空字符串列，不清空历史或重置游标；升级前未保存的原文无法从已删除的远程副本恢复。渲染失败回退文本；防窥期间卸载富文本并仅模糊文本回退，保留卡片背景清晰。长按正文可跨段落选择，复制与链接由应用处理，返回先清选区；图片仅允许 HTTP/HTTPS 地址。HTML/JavaScript、Mermaid 网页预览及 Worker 加载关闭。该依赖按 MIT 协议使用，传递依赖和完整性记录见 `entry/oh-package-lock.json5`。

- 通知列表支持长按展开预览并显示操作菜单，覆盖平铺卡片、展开分组内单条通知和搜索结果。单条菜单首项为“查看详情”，并提供“多选、复制全文、删除”，携带 `copy` 时增加“复制 Copy 参数内容”，携带 `url` 时增加“复制链接、访问链接”；缺少对应参数时不显示操作。“查看详情”在预览退场后打开现有通知详情，关闭详情后保留搜索关键词与列表位置。折叠分组显示“展开分组、多选分组、删除分组”，组选和删除覆盖该组未加载的本地历史，删除仍须确认。预览水平居中、顶边固定在窗口中上部，不随长按的卡片位置或消息长度变化；从原卡片位置轻微放大并移动到固定位置，约 300 毫秒，菜单延后淡入；关闭时以约 220 毫秒反向收回。长正文在限高预览内滚动，操作区位于预览下方，小屏限制菜单高度；复制全文不受预览高度影响。点空白或系统返回先完成反向动画再关闭预览，列表位置保持；搜索结果中的多选先完成取消搜索过渡，再选中该通知。编辑态、文字防窥或离开通知页时关闭并禁用菜单；菜单退场后按通知复合身份重新核对本地记录，已过期或已删除的通知不继续操作。

- 首页三个 Tab 支持智感握姿：左手握持时通知页顶部操作区和分组/跳底悬浮按钮、服务页添加按钮、我的页主题切换器靠左，右手握持时靠右；标题避让操作区，正文、搜索输入及主题选项的阅读顺序不变。双手、未握持及未知状态保持最近一侧，初始默认右侧；设备不支持或订阅失败时降级为右侧。三个页面分别注册与释放消费者，共用一次系统握姿监听；仅在设备支持、开关开启、主页 Tab 可见、应用前台时监听，最后一个消费者离开后取消，不保存或上传传感器状态。需要系统授予的 `ohos.permission.DETECT_GESTURE` 权限，真实识别效果以支持设备的真机验证为准。
- 「我的 → 个性化设置 → 鸿蒙特性」仅在确认支持的设备上提供智感握姿开关卡片，默认开启，保存后立即生效且无需重启。系统能力缺失或握姿订阅返回 801 时隐藏握姿卡片；没有其它可用卡片时隐藏“鸿蒙特性”分组，首页操作区固定右侧，不覆盖已保存的开关偏好。能力确认复用已有订阅结果，必要时短暂订阅并立即取消；权限及临时服务错误不缓存为不支持，再次进入设置页可重试。开启时预览循环演示左右手布局，说明为“按钮随握姿左右切换，单手操作更顺手。”；关闭时停止握姿监听、操作区固定右侧，预览保持静态，说明为“按钮固定在右侧，不随握姿切换。”。预览只使用占位内容，不读取通知或真实握姿；离开页面、切到后台或卡片移出视口后暂停，保存失败恢复原状态。
- 「鸿蒙特性」新增隐私防窥卡片，默认关闭，首次默认选择“模糊通知”。开关下并排显示“模糊通知”和“全屏防窥”两张可选预览，选中模式立即保存并用于实际防窥。开启时循环演示正常与保护状态；关闭时两张预览置灰、不可选择且停止动画。说明分别为“有人窥视时，模糊通知文字。”和“有人窥视时，遮住整个应用。”。预览只使用示意内容，离页、后台或移出视口暂停，不修改系统感知状态。
- 防窥与握姿独立检测能力，只显示当前设备和权限允许使用的卡片，两项均不可用时隐藏整个“鸿蒙特性”分组。开启防窥前检查系统防窥开关，未开启时由系统引导用户开启，取消则不保存开启态。防窥仅在应用前台、主页可见且当前为“通知”或“服务”Tab，并且用户开启时订阅，读取当前状态并接收 HIDE/PASS：模糊通知模式对应用内平铺、折叠与展开分组、搜索结果和详情中的标题、副标题、正文、时间、识别结果及分组名逐个文本节点模糊，卡片背景、边框、图片和操作标签保持清晰；保护期间禁用内容操作和无障碍朗读；全屏模式仅调用系统防窥蒙层覆盖当前应用窗口，不叠加文字模糊，并对同一风险轮去重；等待系统状态或蒙层调用失败时也不模糊文字，失败仍显示运行错误。系统蒙层的展示、交互与解除由系统管理，不通过重置全局感知状态解除蒙层。开关与模式作为单个 JSON 配置原子保存；保存失败恢复原界面状态。系统能力缺失、801 或权限不可用不覆盖已保存偏好，不会让迁移来的开启偏好造成持续模糊；临时服务错误可在恢复前台时重试，运行异常在卡片中提示。
- 防窥范围仅包含通知页、服务页及其搜索、详情 Sheet 和弹窗；MineView、个性化设置、SharePage 等独立路由不触发文字保护或新的系统防窥蒙层。切出范围立即取消监听、清除模糊并废弃未完成的状态查询和窗口请求，返回后重新读取当前防窥状态。Hds Tab 在视觉切向“我的”时即暂停，不等待切换动画结束；设置中的模式预览独立运行，开启或切换模式只保存偏好，不在设置页触发真实防窥。已经交给系统展示的蒙层仍由系统管理解除。
- 防窥状态同样保护服务页的服务器 URL、无名称时回退显示的 host、详情地址、推送测试代码、切换服务菜单中的 host，以及添加地址输入框和重命名说明中的域名。仅模糊文字，卡片、输入槽背景和按钮保持清晰；保护期间停止相关复制和地址操作，屏蔽敏感文字的无障碍朗读，异步取 Key 后也会再次检查保护状态，避免迟到的复制泄露地址。自定义服务器名称保持显示。
- 握姿换侧带短过渡：标题与自绘操作区先淡出，在新侧淡入；通知页分组与跳底按钮在握姿切换时从原侧退出、从目标侧边缘进入。跳底按钮因普通滚动出现时从下方轻微上移并淡入，隐藏时向下淡出；通知列表和搜索列表共用此效果，左右手布局下方向一致，时长为 220 毫秒。沉浸分支保留 Hds 原生菜单，菜单沿顶栏移动到位后再显示新侧标题，避免重叠；我的页主题选项保持原顺序。切换中暂时屏蔽操作，快速连续握姿合并到最新侧；搜索入场/收起动画结束后才应用握姿变化，离页取消待执行回调，返回时直接同步最新侧。
- 底部「服务」页提供「使用指南」「推送参数」「常见问答」入口，均在应用内打开对应页面
- 「服务 → 推送测试」可单独选择目标服务器（不改变通知列表当前服务器），查看或复制含该服务器地址与设备 Key 的多行 GET/POST
  `curl` 命令（GET 以原文展示标题与正文、保留 `?参数&参数` URL 形式，执行时需要 `jq` 编码路径；POST 使用 JSON
  请求体）；示例与「发送通知」按钮共用 title、body、icon、group、ttl、sound 参数。卡片的分段按钮主区域复制设备 Key，右侧菜单可复制服务器地址或完整的推送地址（地址和 Key）
- 兼容 bark 的所有接口（`/register`、`/push` 等）
- 服务端暂存待同步的通知；客户端同步并写入本地历史后删除远程副本。通知列表和「导出通知」均读取本地历史。服务端 `delete=1`
  推送删除会写入 `extraIds` 墓碑，客户端按此同步清理本地已同步副本
- 应用非空 `extraIds` 墓碑时，只有本地查询与删除成功后才返回命中 ID；数据库不可用、查询、结果读取或删除失败均上抛，同步轮次记录错误并沿现有退避重试，不确认失败页的新 `deletedSince` 游标。普通消息页在本地删除失败后也不继续写入该页消息或清理远端副本；`limit=0` 的删除续页失败则保留最后成功页的游标。空墓碑或无匹配记录仍是成功的幂等处理；删除成功但游标保存失败时，下次从旧游标重放。客户端仍只消费 `extraIds`，忽略 `ids`、`purges`，`reset` 仅告警，不清空本地历史；不改表结构或删除范围。
- 同步元数据只有在查询成功且确实不存在记录时才返回初始零值；数据库不可用、查询或字段读取失败均抛出异常，不返回零游标或部分元数据。启动读取失败时不发消息请求；服务器实例变化后读取新来源失败时，不带默认零游标继续请求，也不确认同步进度或首次播种完成。恢复后重新读取对应来源持久化的原游标，复用现有错误提示和退避重试；结果集在读取异常时仍释放。首次安装或新实例确实没有记录时仍允许建立零基线。本次不自动回退旧版本已错误确认的历史游标，也不执行数据修复或表结构迁移。
- 大量待同步通知按每页最多 100 条拉取，并在本地数据库中整页事务提交；成功后才清理该页远端副本。每页提交后列表和「已处理 N 条」进度会更新；「全部」视图最多同时同步 2 个服务器。中断或写入失败时，尚未清理的远端通知会在下次进入或轮询时重试；密钥缺失、解密失败或解密后本地通知发布失败时保留远端密文并提示检查配置。手动删除解密失败的通知时，会先核对服务器当前持久化实例 ID，再清理其远端密文；无法确认实例或远端删除失败的条目留在本地供重试。自动复制只保留本轮最新候选，不缓存整批通知
- 加密失败占位识别同时兼容已发布的中文、英文文案及当前资源值，供消息模型与缓存失败项查询共用。切换语言或冷启动尚无 Context 时仍能识别旧占位；读取时按当前语言显示，并保留“未配置密钥”和“解密失败”的原因区别。普通内容不改写，失败占位不渲染 Markdown；不迁移表结构或批量重写历史。以后调整翻译须保留旧匹配值，增加语言时同步扩展历史兼容和测试。
- 同步由应用前台生命周期管理：离开通知页、切到「服务」「我的」或其它应用内页面时仍会完成当前同步；进入系统后台后暂停后续分页与轮询，回前台自动续拉。正常服务器在通知 Tab 约每 3 秒、其它 Tab 约每 15 秒轮询；失败服务器各自按 15 秒至 5 分钟退避自动重试，改动该服务器配置后立即重试，下拉刷新可主动重试全部。错误 Banner 保留到对应服务器同步成功或被删除；没有实际处理通知的连接探测不显示全局同步进度。同步失败的远端副本保留以待重试。
- 通知页的“加载中”仅覆盖本地初始化；本地数据读取完成后立即展示缓存，无缓存时单独提示“正在连接服务器”，不等待整轮同步才结束页面加载。首次未注册的服务也参加同步重试，注册或获取推送标识失败会显示可重试错误，不当作“暂无通知”；Ability 启动与同步注册共享目标任务。推送标识获取限等 10 秒；HTTP 请求默认总时限 10 秒，到限主动终止并释放请求，显式放宽读取时限时同步放宽总时限。域名解析、连接、超时、安全连接校验及 HTTP/2 错误保留分类和系统错误码，新增诊断日志仅记错误码与耗时。验证旧设备 Key 遇到连接失败时保留原 Key，只有明确不存在才尝试还原；注册期间改动地址或 Key 时丢弃旧结果。
- 启动时获取 Push Token，并按“服务器 ID＋地址＋设备 Key”检查成功重绑记录；Token 缓存相同也会补试没有成功记录的目标。POST 使用本轮获取的 Token，只有返回原设备 Key 且当前目标未变化时才记录成功；每个目标单独保存进度，失败不影响其它服务。下次启动只补试未确认目标，Token 再次变化后重新确认；首次升级因没有记录会为已有服务补做一次重绑，无设备 Key 的服务仍走原注册流程。并发启动检查合并为一轮；Token 缓存保存失败时本轮不重绑，成功回执保存失败最多导致重复确认。清除注册信息时同步清除回执。本次不增加轮询或回前台的重绑入口，失败目标在下次应用启动时重试；回执仅表示本机已成功请求，不检测其它设备随后还原同一 Key 的情况。
- 注册任务去重与错误诊断共用“服务器 ID＋地址＋请求 Key＋任务开始时的当前 Key＋重绑标记”五项身份。普通同步查询固定使用普通同步标记，可取到连接、Token、响应缺少 Key 或本地保存失败的具体原因；不混用手动强制重绑的诊断。地址变化、当前 Key 变化或目标已删除后，不交付旧目标的错误；迟到响应仍按原任务身份隔离。重试开始清理同目标旧错误，成功后不残留旧失败原因；同步仍沿原规则显示错误和退避，不改变网络请求或注册结果。
- 本地历史按服务端返回的数据库实例 ID、`device_key` 与数字消息 ID 共同标识；服务器重建数据库后即使数字 ID 重复，也不会覆盖旧通知或误打开另一条详情。旧版服务器没有实例 ID 时仍可同步，按服务器配置隔离新缓存。升级前已保存的旧通知继续保留；若同一个旧 `device_key` 曾属于多个服务器，来源无法判定的旧记录仅在「全部」视图显示，不误归入单服务器。
- 设备 Key 更新先保留旧历史归属，再保存候选身份；仅写盘成功后更新运行时 Key、发布变更并更新解密配置关联，保存方法返回明确结果。同 Key 也重新确认写盘；两个注册入口均检查结果，失败不交付新 Key、不更新全局兼容缓存。注册请求固定原目标，等待期间切换当前服务不会把响应 Key 保存到另一台服务。存储格式保持不变：内置 Key 单独保存，自定义 Key 仍随自定义列表保存。Key 提交与原有整份配置保存共用进程内队列，后续快照在执行时生成，避免写回旧 Key；失败会尝试恢复原分区，恢复未成功时队列内后续保存先重试恢复。本队列不控制其它服务对 Preferences 的写入，也不保证写入和恢复均失败后中断进程时磁盘已恢复旧值。添加与删除的失败返回语义另行处理。
- 旧版全局 `client_token` 仅在当前服务器没有独立 Token 时迁移：只写目标所属的原有分区，新位置写盘成功后才更新运行时 Token 并清理旧值；写入失败则尝试恢复原分区、保留旧值，等待下次应用启动重试。没有当前服务器时不清理迁移源；目标已有独立 Token 时以新配置为准，不用旧值覆盖。新位置提交后即使清理旧值失败或进程中断，下次启动也沿用新配置并再次清理旧值。迁移失败不会在本次已完成初始化后循环重试，当前会话可能仍需配置 Token 或重启应用；不新增存储格式、不改设备 Key 或其它服务器 Token。
- 手动修改或清除 Client Token 时，沿用既有存储分区和进程内保存队列，写盘成功后才更新运行时鉴权值及发布变更；失败尝试恢复原分区，保留旧配置。同 Token 也确认写盘，目标不存在或提交期间变化不能报告成功。`updateServerClientToken()` 保持 `Promise<void>` 接口，失败以拒绝返回；通知页、服务页及默认保存入口的异常由公共弹窗处理，显示已有失败提示，保留输入和弹窗以便重试，不执行成功回调。保存期间禁用输入及保存按钮，防止重复请求；成功后才关闭弹窗并刷新。输入仍会去除首尾空白，空串表示恢复内置默认 Token。
- 重命名服务器同样先写盘再更新名称并发布变更：自定义服务器沿用列表中的 `name`，内置服务器用独立 `server_builtin_names` 映射保存名称覆盖，重启后恢复；失败时保留原名称并返回 `false`，两个页面现有回调显示失败提示，不误报成功。名称去除首尾空白，显式空名称跨重启保留并显示域名；缺少内置名称覆盖时仍用本地化默认名称，损坏或非字符串映射回退默认。重命名与 Key、Token 保存共用进程内队列，不改服务器地址、设备 Key 或 Token。回退代码时旧版本忽略新映射；升级前未持久化的内置名称不能自动恢复。
- 加密配置按服务器分别保存在 Harmony 客户端；Key 可明文输入或点击重置图标安全随机生成，并使用 Asset Store 安全存储、禁止设备/云同步，普通
  Preferences 只保存非敏感配置。生成的新 Key 在保存前仅为候选值；保存变更过的 Key、算法或模式时会提醒先备份旧 Key
  并同步更新发送端，旧密文不保证继续可解密。服务器暂存 `ciphertext` 和 `iv` 供客户端同步，并向 Harmony 通知栏发送固定安全占位内容，不持有
  Key、不解密明文
- 更换解密 Key 时先创建独立的安全资产，再一次保存算法、模式与 `keyRef`，保存成功后才删除旧资产；清除配置也先删除引用再清理资产。配置写入失败会尝试恢复旧快照，恢复失败时在当前进程保留旧快照、阻止继续写入并保留两份 Key，直到恢复成功；即使此时重启，磁盘上的旧／新配置仍各有匹配的 Key。旧固定别名和旧明文配置仍可读取；旧明文迁移及清理未完成时禁止覆盖配置。配置读写与迁移在同一进程内串行执行，避免并发丢失其它服务器配置；不承诺跨进程事务。资产清理失败或中途退出可能留下未引用资产，不影响已提交配置的读取。回退代码时须保留 `keyRef` 读取能力，旧版本无法读取新引用格式。
- 通知原始数据携带 `ciphertext` 时，客户端先解密再落库：本地同时保存解密明文、原始 `ciphertext`/`iv`
  和“加密”状态标签，便于远程记录删除后仍可更换配置重新解密
- 支持 Bark `isArchive` 与 `ttl`：缺省或 `isArchive=1` 的通知保存到本地历史，显式关闭时同步完成后只清理远端、不落本地；正整数
  `ttl` 会按服务端通知时间计算本地过期时间，进入或刷新列表时自动清理
- TTL 展示保持轻量：剩余不足 1 小时时列表显示“即将过期”标签；详情页不足 1 小时显示约 N 分钟、1～24 小时显示约 N 小时、超过 24
  小时显示具体过期时间；不使用秒级倒计时
- 对“密文且不归档”的通知，客户端成功解密后会通过 Notification Kit 逐条发布真实内容。个性化设置中的“加密通知重发”开关默认关闭；开启后，新同步且成功解密的归档加密通知也会补发本地通知，但 `isArchive` 决定的本地历史留存不变，已迁移完成的旧通知不会追溯重发。点击已归档且来源实例可确认的重发通知会打开对应详情；点击未归档通知或来源实例缺失的通知只进入通知首页，因为无法可靠定位本地详情。需要补发的通知在点击目标创建并发布成功后才删除远程密文，失败则保留并在下次同步重试；同一消息使用稳定标识更新，不会因删除重试重复堆叠
- “个性化设置”依次按“外观”“通知行为”和“鸿蒙特性”分组：外观分组始终提供主题模式，仅支持沉浸材质的系统显示沉浸光感开关；通知行为分组提供加密通知重发；页面最下方的鸿蒙特性分组独立按能力显示智感握姿与隐私防窥卡片，两项均不可用时隐藏分组。入口提示使用通用文案，内容区可上下滚动，标题栏保持固定。
- 切换“加密通知重发”时会先弹出确认框：开启时说明打开 App 后解密并重新发送通知；关闭时说明只解密保存，但 `isArchive=0` 的加密通知为避免丢失仍会重新通知。取消不会保存新状态。
- 「我的」与「个性化设置」中的普通设置行共用 `components/settings/` 下的 SettingCell、SettingGroup、SettingGroupTitle、SettingArrow 和 SettingDivider；这些组件只负责分组标题、标题/描述、右侧内容槽和原有卡片样式，开关、选择器、弹窗及持久化仍由各页面管理。「推送 Token」保留独立布局。
- 「我的」页顶部卡片只查询系统通知权限，不把“开启应用订阅通知”的本地开关计入权限状态；已允许、未开启或读取失败分别给出状态提示，铃铛图标使用圆形半透明状态底色，卡片保持中性玻璃背景。整张卡片可点击进入系统通知设置，API 26+ 设置窗口关闭后立即重新查询；进入该页、切回该 Tab 或应用回前台时也会刷新。下方的应用内订阅开关独立控制。
- 首页使用 HdsTabs 时，底栏图标和文字在目标 Tab 选中、切换动画开始时更新；通知同步等业务状态仍待切换完成后更新，外部请求切换 Tab 时两种状态保持一致。
- 「我的 → 关于 → 检测更新」使用 AppGallery Kit 查询新版本；有更新时先弹出确认框，可选「暂不更新」或「前往应用市场更新」，仅确认后打开应用市场详情页；无更新时提示已是最新版本，检测或跳转失败会提示重试。版本号和备案号显示在设置项底部，点击版本号仍可复制版本与构建溯源信息；点击备案号会打开工信部备案管理系统，无法打开时提示重试。
- 应用进入前台后静默检查版本更新：冷启动必查，之后距上次成功检测满 6 小时再查；手动点击「检测更新」和从本应用打开应用市场后返回均立即复查。有更新时「检测更新」行右侧显示红点，确认无更新时隐藏；检测失败保留上次已知状态，不自动弹窗。
- 「我的」页新增独立「捐赠」版块（`DonationSection`，与「关于」「底部版本信息」拆分为三个组件），使用华为 IAP Kit（应用内支付服务）。进入页面时由 `MineView` 通过 `queryEnvironmentStatus` 检查环境，不支持（非中国大陆）时整块不渲染，避免留下空白间距。版块包含两行入口：「一次性捐赠 ￥6」（消耗型商品，可重复购买，点击直接拉起收银台）与「持续支持 ￥6/年」（自动续期订阅商品）。「持续支持」会先打开订阅详情面板，展示服务内容、续费周期与付款金额，并提供《自动续费服务协议》全文和「设置 → 华为账号 → 付款与账单 → 订阅 → 及时通知 → 取消订阅」的取消流程说明，用户点「确认订阅」后才拉起收银台；购买进行中会拦截重复点击。购买成功后本地解析 `purchaseData`（兼容 `jwsPurchaseOrder` 与 `data` 两种结构）并调用 `finishPurchase` 确认发货。应用冷启动时会查询未完成发货的订单并补发货，避免用户已付款却未完成流程。商品 ID 需在 AGC「应用内支付服务」中配置后替换 `DonationService.ets` 中的 `PRODUCT_ID_ONE_TIME` 与 `PRODUCT_ID_YEARLY`。
- 应用进入前台、点击通知拉起或离开前台时，会清零桌面图标角标；切到后台后的新推送仍可重新显示角标，不影响通知栏中的消息。
- 「我的」中的「开源代码」和「构建信息」（云端构建时）通过系统链接入口在应用外打开；「隐私协议」仍在应用内打开。本地构建没有云端构建记录，点击构建信息时保持提示。
- “主题模式”的 Select 下拉列表与其它 Menu 共用沉浸光感菜单材质；材质可用时不叠加默认厚模糊，不可用时保留系统降级效果。
- 「我的 → 导出通知」从本地数据库导出所有来源的未过期通知，包括其它服务器、来源归属不明的旧记录以及尚未加载到列表的历史；不依赖当前服务器的设备 Key，也不以已被同步清理的服务器历史作为导出来源。文件为
  JSON 数组，包含本地保存的解密正文、图片 URL、原始密文和过期时间；请妥善保管导出文件
- 通知列表多选时，点击单条或分组复选框均会同步更新已选数量及底部导出、删除数量；分组复选框仅作用于当前已加载的组内通知
- 平铺态通知列表先显示最近 500 条本地缓存，滑到底自动按时间顺序加载下一批；底部的「加载更多」也可手动点击。分组态仍由各分组内的「加载更多」分别读取历史。
- 通知页顶部提供「搜索通知」入口；列表离开顶部后入口收缩为标题栏右侧图标，回顶时随滚动位置展开，过渡胶囊出现时隐藏其它搜索入口。短列表已离顶并触底、但滚动距离不足完整过渡区间时，从当前进度平滑收成图标；不足一屏且仍在顶部时保持展开，普通滚动与回顶过渡不变。点按入口后输入框进入标题栏；未输入关键词时，已加载的通知临时按独立卡片平铺显示，不显示分组头，也不改变原有分组偏好。列表首条通知与折叠分组预览使用共享内容过渡，随搜索布局一起移动，而不对整张列表淡入。输入首字时保持输入框焦点与键盘，点击「取消」或在搜索时按系统返回，均退出搜索并保留退场过渡；搜索入场、退场与等待取消期间的连续返回会被消费，不会直接退出应用。退出时搜索层会短暂保留并与原列表直接交接；分组模式不重建原列表节点，原列表滚动位置会恢复。沉浸布局中的服务异常提示与搜索过渡胶囊共用外层坐标，始终按当前搜索控件底边定位；进入搜索时提示也收缩成胶囊，取消后按原列表滚动状态恢复。降级布局中的搜索栏下有页面色背板，服务异常提示与搜索栏保持间距，随列表滚动引起的搜索入口收缩、回顶展开而移动；从完整搜索栏或右侧图标进入搜索时，提示条随输入框上移到标题栏下方，取消时复位。列表首项按实际遮挡高度避让。服务异常提示展开时与通知卡片对齐并按实际文字高度占位，收缩后仍显示为胶囊。
- 通知列表右下角的分组/平铺切换与「跳到底部」使用 `ToggleType.Button`：API 26+ 且开启沉浸光感时采用可交互系统材质，旧系统或材质不可用时保留玻璃模糊外观。两个按钮都在状态回调结束后执行动作，并忽略待执行期间的连点；自动贴底后「跳到底部」保持隐藏，直到用户手动滚动离开底部。列表重建期间会停止滚动采样。
- 搜索直接按页查询本地数据库中的全部未过期通知，不限于列表当前已加载的消息：「全部通知」覆盖已配置服务及来源未明的旧记录，单服务视图仅查询当前服务。标题、正文、副标题和分组名按字面子串匹配；搜索结果使用与平铺列表相同的独立通知卡片，不按分组行展示。「正在搜索」「没有找到相关通知」和搜索失败重试提示统一在搜索框下方留出更多空间。切换关键词时搜索列表回到顶部，结果触底继续加载，所有结果加载完后底部显示「没有更多了」；降级布局的搜索结果首项避开标题栏输入框，即使只有一条结果也能完整显示。搜索结果不足一屏时仍支持手势拖动回弹。远端尚未同步的通知不在结果中，后台同步也不会自动刷新已完成的搜索结果。
- 分组模式进入搜索时，独立平铺层先用已加载通知的临时快照承接共享内容过渡，不先清空成“正在搜索”；同时立即查询空关键词的完整首屏，结果即使提前返回也等入场动画结束后再交接。临时快照不作为分页游标，完整首屏就绪后才允许触底加载更多。原分组列表保留节点与滚动位置；输入关键词后在同一层防抖查询并显示搜索状态。取消搜索只撤去平铺层，不重新装载分组行，以避免列表重建时闪白；取消、关键词变化、切换服务器或组件销毁后，旧首屏不能回写。
- 分组内已经点击加载的历史页在后台同步刷新后仍保持可见；切换服务器或显示模式时重新从首批通知加载。
- CBC 使用发送端携带的 16 字节 IV，GCM 使用 12 字节 IV，ECB 不使用 IV；GCM 密文格式为
  `Base64(ciphertext || 16-byte authTag)`，不使用 AAD
- 当前实际链路为：系统通知显示固定安全占位内容，用户打开 App 后拉取消息历史并在本地解密。RemoteNotification 扩展解密代码作为未来取得
  `push-type: 2` 权益后的预留能力保留，当前普通 `push-type: 0` 推送不会进入该扩展

## 应用流程

```text
┌─────────────────────────────────────────────────────────────────┐
│                        应用冷启动                                 │
└─────────────────────────────────────────────────────────────────┘
  EntryAbility.onCreate
    ├─ bootstrapServerManager()          ← ServerManager 异步 load（并行）
    └─ silentRegister()
         ├─ 注入 tokenProvider (pushService.getToken)
         ├─ ① refreshTokenIfNeeded()
         │     ├─ getToken() 与缓存 KEY_DEVICE_TOKEN 比对
         │     ├─ 变更 → 更新缓存（失败则本轮不重绑）
         │     └─ 无论是否变更 → 检查各目标的成功回执
         │            └─ 有 deviceKey 且未确认当前 token 的 server
         │                 └─ POST 重绑 → 核对原 key 和当前目标 → 保存成功回执
         │                      └─ 失败 → 下次启动继续补试
         ├─ ② ensureRegistered()
         │     ├─ 全局 KEY_DEVICE_KEY 有缓存 → 直接用
         │     └─ 无缓存 → doRegister()（无 key 注册）
         │            └─ 写全局 KEY_DEVICE_KEY + 同步当前 server per-server
         └─ ③ syncCurrentServerKey()
               └─ await ensureLoaded → 取当前 server
                     └─ syncKeyForServer()（见下）

┌─────────────────────────────────────────────────────────────────┐
│              syncKeyForServer（核心 key 同步）                    │
└─────────────────────────────────────────────────────────────────┘
  输入：serverId + baseURL + savedDeviceKey + rebindExisting（手动还原时为 true）
         │
         ├─ savedKey 非空？
         │     ├─ 是 → GET /register/:key 验证
         │     │     ├─ 有效 → 启动同步直接用；手动还原则 POST 绑定当前设备 Token
         │     │     └─ 无效 → POST 还原（token+platform+key）
         │     │           ├─ 成功 → 用还原的 key
         │     │           └─ 失败 → 保留原 key（不重置）
         │     └─ 否 → POST 重置（token+platform）→ 服务端生成新 key
         │
         └─ 拿到 key 后：
               ├─ updateServerDeviceKey → per-server 持久化
               │     ├─ 自定义 server → server_list_json
               │     └─ 内置 server → server_builtin_device_keys（id→key 映射）
               └─ 写全局 KEY_DEVICE_KEY（向后兼容）

┌─────────────────────────────────────────────────────────────────┐
│                    切换 Server                                    │
└─────────────────────────────────────────────────────────────────┘
  首页标题 →「切换通知服务」弹窗（ServerSwitchDialog，单选列表）
    ├─ 首项「全部通知」→ setViewAllMode(true)（聚合所有服务器）
    └─ 服务器项 → setViewAllMode(false) + switchTo(id)（只看该服务器）
  服务 → 服务器列表 ServerList → 选择服务器 → switchTo(id)
    ├─ currentId = id → persist → emitChange（UI 刷新标题）
    └─ 异步 syncKeyForServer（新 server 的 key 验证/还原/重置）
  服务页「服务器详情」Sheet 在标题下直接显示服务器名称和 URL；长文本截断以避免挤占下方操作列表。服务页客户端 Token 弹窗的「部署文档」入口会关闭弹窗、触发详情 Sheet 关闭并立即打开应用内文档页，不等待 Sheet 收起动画完成；通知页的客户端 Token 弹窗没有详情 Sheet，关闭弹窗后直接打开文档页。

┌─────────────────────────────────────────────────────────────────┐
│               迁移远程消息（NotifyMessageService）               │
└─────────────────────────────────────────────────────────────────┘
  getMessages
    └─ ServerManager.getCurrentDeviceKey()
          ├─ 当前 server 的 per-server deviceKey 非空 → 直接用
          └─ 为空（刚切换/首次）→ 内联 syncKeyForServer → 拿到 key
    └─ resolveURL(`/{key}/message...`) → 请求当前 server
          └─ 每页：解密 → 应用 isArchive/ttl
                ├─ 归档 → 明文+密文写入本地；开启“加密通知重发”时也补发本地通知
                └─ 密文且不归档 → Notification Kit 逐条发布真实内容
                     → 处理成功后删除对应远程记录
                └─ 远程删除失败 → 保留服务器副本，下次从 after=0 幂等重试

┌─────────────────────────────────────────────────────────────────┐
│              应用级通知同步（NotifySyncService）                │
└─────────────────────────────────────────────────────────────────┘
  后台迁移 getMessages（每次从远程待迁移队列 after=0 开始）：
    ├─ EntryAbility.onForeground 启动/续拉；onBackground 暂停后续分页
    ├─ 下拉刷新、服务器切换和点击系统通知可触发额外同步
    └─ 每页落库后通过 AppStorage revision 刷新可见通知列表

  前台轮询（不依赖 NotifyView 是否挂载）：
    ├─ 新消息写入本地后删除远程副本（不打断滚动/分页）
    └─ 正常服务器：通知 Tab 3 秒、其它 Tab 15 秒；失败服务器独立退避 15 秒至 5 分钟；系统后台停止

  同步错误 Banner：点击后按错误类型打开对应服务器的 Token、Key 或操作弹窗；
    操作弹窗中的解密设置、重命名、删除直接作用于该服务器，不仅切换到「服务」Tab
    设置服务器名称弹窗在标题下提示名称仅用于界面展示，留空时将显示当前服务器地址的域名。

  历史保留：
    ├─ isArchive 缺省/1 → 保存本地；其它值 → 不保存本地
    └─ ttl 正整数秒 → 保存绝对过期时间，进入/刷新列表时清理到期记录

  用户删除：已迁移通知仅删本地；解密失败通知先删当前实例的远端副本，失败则保留本地
    ├─ 删除服务器、删除通知、更换/清除解密配置和重置 Key 的危险确认统一使用带警示图标的弹窗；重置 Key 在输入留空时二次确认，填入 Key 的还原流程不变
    ├─ 单条/多选/清空均明确提示“删除后无法恢复”；详情 Sheet 底部将普通「删除」胶囊按钮与品牌色主按钮「复制全文」并排固定，按钮行最大宽度 420vp、宽屏居中，上滑收起、下滑或回到顶部时显示，带渐隐和位移动画；卡片下方居中提示“点按标题或内容，可分别复制”，复制全文包含标题、副标题和展示中的正文，确认删除成功后关闭详情；详情标题、副标题、正文及收件箱文字长按选择后，系统返回优先清除文字选择并保留详情，再次返回才关闭详情
    │  详情 Sheet 容器和内容统一由 ImmersiveUtil 判断：API 26+ 且开关开启时采用沉浸布局，材质实例预创建后经 getEnabledSystemMaterial('sheet') 提供系统背板；未加载时保留模糊降级。设备 supported 查询仅用于诊断，不再单独决定 Sheet、Dialog 或 Menu 的渲染分支。
    │  全部居中 CustomDialog 的材质由 ImmersiveUtil.getDialogMaterial() 统一获取，Menu 由 withImmersiveMenuMaterial() 构造 options，Toast 和 Sheet 由 getEnabledSystemMaterial() 获取；这些入口共用 API 版本、用户开关和实例加载判断。材质可用时透明背板、不叠 blur；不可用时使用原有模糊降级。「推送测试」的两个 Menu 也按此规则切换自身背景色与模糊。组件不直接查询 SDK 版本、设备 supported 状态或自行创建 ImmersiveMaterial。
    │  弹窗内部表面同步玻璃化（仅用于弹窗内部；背板效果取决于系统材质支持与降级路径）：TextInput/选择行用 color_bg_input_glass（85% 不透明，亮 #D9E4E8EE 加深灰蓝/暗 #D9141920 同色系深炭——内凹槽语义：亮背板压暗一档、暗背板再压深一档；暗色切忌比背板浅的偏蓝灰，会像浅蓝补丁显脏）、次级按钮（取消等）为透明幽灵按钮（Color.Transparent 无底，60% 玻璃灰叠白背板会显发白方块故弃用 color_bg_control_glass）、内嵌卡片/服务器行用 color_bg_surface_glass、选中态用 color_bg_selected_glass（20% 品牌橙，含算法/模式 Menu 选中行）；「切换通知服务」弹窗列表行不使用 HDS 卡片，全部分支统一为玻璃样式（未选中 color_bg_card_glass + 默认描边，选中 color_bg_selected_glass + 品牌色描边/主标题），单选指示为自绘圆环；主 CTA（添加/保存）保持实色品牌橙不变
    │  「解密设置」由 DecryptionSettingsDialog.ets 实现，为居中的 CustomDialog：沉浸分支使用 HdsNavigation MODAL 标题栏并将表单 Scroll 绑定到 GRADIENT_BLUR，非沉浸分支保留普通标题；取消/保存按钮固定在滚动区外。背板由 getDialogMaterial() 统一提供 THICK 材质，未加载或开关关闭时走原有组件模糊降级；弹窗打开后读取配置，校验、生成 Key、保存和清除配置沿用 EncryptionConfigService。
    │  「切换通知服务」弹窗在 API 26+ 沉浸分支按 HdsNavigation MODAL 半模态标题栏用法配置：标题栏 menu 内置小号关闭图标，滚动前后均明确使用主题主文字色以保证图标可见；服务器列表 Scroll 绑定标题栏，模糊使用 MODAL 默认样式，不再叠放自绘关闭按钮或覆盖默认样式的渐变配置。弹窗背板仍使用统一的 THICK 系统材质，列表可独立滚动且无底部操作区。降级分支保留左对齐普通固定标题与关闭图标，弹窗随列表项数增加至上限高度后内部滚动。
    │  通知页同步错误 Banner 遇到非 Token/设备类错误时打开的「服务器操作」弹窗，标题下显示当前目标服务器的名称与域名（无名称时只显示域名）；API 26+ 沉浸分支用 HdsNavigation MODAL 固定标题、绑定菜单 Scroll 呈现渐变模糊，降级分支也将普通标题固定在滚动区外。右上角关闭按钮使用透明背景、主题主文字色和 color_border_glass 描边；背板按 Sheet 的 API 26+ 与开关条件传材质参数，菜单行为不变。
    │  服务器操作弹窗与切换通知服务弹窗最早采用上述统一背板路径，客户端 Token、重置/还原 Key、解密设置、重命名、添加服务器等弹窗已全部与之对齐：API 26+ 且沉浸光感开关开启时，Dialog 和 Sheet 传入 THICK 材质参数，其它表面仍使用 ULTRA_THIN；不以设备 supported 结果拦截，设备不支持材质时实际视觉效果以系统渲染为准。旧系统或开关关闭时使用轻量组件模糊（COMPONENT_ULTRA_THIN），不叠加背景色。
    ├─ 删除分组按 group_key 一次删除数据库中的全部通知（含未加载部分）
    └─ 展开的分组删到真实总数只剩 1 条时自动收起回普通卡片
       （仍有未加载历史时保留展开，避免看不到“加载更多”入口）

┌─────────────────────────────────────────────────────────────────┐
│                         存储结构                                 │
└─────────────────────────────────────────────────────────────────┘
  Preferences (timelynotify_prefs)
    ├─ device_key                    全局 key（旧链路兼容，ensureRegistered 缓存）
    ├─ device_token                  Push token（refreshTokenIfNeeded 比对基准）
    ├─ device_token_bindings         [{serverId,baseURL,deviceKey,token}]（本机成功重绑回执）
    ├─ server_list_json              [{id,name,baseURL,isBuiltIn,deviceKey,clientToken}]（仅自定义）
    ├─ server_builtin_device_keys    {builtinId: deviceKey}（内置 key 专用）
    ├─ server_builtin_client_tokens  {builtinId: clientToken}（内置 token 专用）
    ├─ server_builtin_names          {builtinId: name}（内置名称覆盖；缺省默认名，空串显示域名）
    ├─ server_encryption_configs     {serverId: {enabled,algorithm,mode,padding,deviceKey,keyRef}}（不含 Key）
    ├─ server_current_id             当前选中 server
    ├─ server_deleted_builtin        已删除内置 id 列表
    ├─ color_mode                    主题颜色模式（system/light/dark；“我的”标题栏与“个性化设置”选择器实时同步）
    ├─ holding_hand_enabled          智感握姿开关（true/false，默认 true；关闭固定右侧）
    ├─ anti_peep_settings            防窥配置 JSON（enabled 默认 false；mode 为 blur/fullscreen，默认 blur）
    ├─ encrypted_notification_resend 归档加密通知重发开关（true/false，默认 false）
    ├─ notify_click_open_url         系统通知点击跳转链接（true/false，默认 true）
    ├─ notify_enabled                通知开关
    ├─ first_use_guide_acknowledged   首次空列表引导确认标记（点击“查看使用指南”后保存 true）
    └─ client_token                  旧版全局 token：迁移成功或目标已有独立 Token 后清理，失败保留

  Asset Store（关键资产安全存储，SYNC_TYPE.NEVER）
    ├─ timelynotify.encryption.{serverId}  旧配置固定别名（keyRef 缺省或空串）
    └─ timelynotify.encryption.version.{JSON.stringify([serverId,keyRef])}  新 Key 独立别名
```

解密配置、Token 重绑、设备 Key 保存、旧 Client Token 迁移、手动保存、重命名、删除游标、同步元数据读取与注册错误诊断的本地回归测试直接转译实际服务源码，模拟 Preferences 内存／磁盘、Asset Store、RDB 或 HTTP 响应，覆盖保存失败、恢复失败、重启、并发、迁移、清理、部分服务器重绑失败、注册结果交付、墓碑失败不确认游标、读取失败不使用零基线及诊断来源隔离；弹窗和页面回调测试提取实际方法，验证保存结果提示、失败重试和重复请求保护。使用现有 DevEco/OHPM 自带的 TypeScript，不另装依赖：

```bash
TYPESCRIPT_PATH=/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js \
  node --test scripts/encryption-config.test.cjs scripts/device-token-bindings.test.cjs \
    scripts/server-device-key.test.cjs scripts/client-token-migration.test.cjs \
    scripts/client-token-save.test.cjs scripts/server-rename.test.cjs \
    scripts/deletion-cursor.test.cjs scripts/sync-meta.test.cjs scripts/registration-errors.test.cjs \
    scripts/placeholder-language.test.cjs
```

其它环境将 `TYPESCRIPT_PATH` 指向已有 TypeScript 的入口。该测试不替代真机弹窗交互、Asset Store、设备锁定／解锁、实际存储故障及 Push Kit 端到端投递验证。

`placeholder-language.test.cjs` 另覆盖中英文占位往返切换、缺 Context／资源失败回退、非占位保护、Markdown 门禁及真实缓存查询生成的语言变体；资源文案直接取自仓库，RDB 使用隔离替身，不访问真实历史。

## 文档仓库

`docs-source/` 是 [`timelynotify-docs`](https://github.com/wallleap/timelynotify-docs) Git 子模块，固定到客户端仓库记录的文档提交。首次克隆后运行 `git submodule update --init docs-source`；更新文档版本时，先在文档仓库提交，再更新客户端记录的子模块指针。

应用内的使用指南、推送参数、常见问答、首次欢迎指南及客户端 Token 的部署文档入口，统一使用 `LocalDocumentPage` 和已有的 `@luvi/lv-markdown-in` 3.4.7 原生渲染。文档正文和引用的本地图片随安装包内置，阅读无需连接文档站点；远程图片显示“图片未内置”占位，不自动下载。文档内相对链接、本站链接及章节锚点在本地跳转，返回恢复阅读位置；未打包的文档不回退在线站点。只有主动点击外部 HTTP(S) 链接才打开网页，隐私协议等原有外部入口不变。渲染失败可阅读原文，资源读取失败提供重试。

文档阅读页沿用 `SharePage` 的沉浸布局：正文铺满窗口并滚入悬浮标题栏背后，API 26+ 保留系统材质按钮及透明悬浮顶栏，显式关闭 Scroll 绑定默认启用的 `COMMON_BLUR` 滚动背景，避免形成整块色带；其它情况使用叠层玻璃顶栏。下滑超过 64vp 隐藏标题，回到顶部附近恢复。正文和滚动容器不裁剪溢出，首屏按标题栏实际遮挡高度留白；章节定位避开标题栏，历史返回仍恢复实际滚动位置。

`entry/hvigorfile.ts` 在资源扫描前自动运行 `scripts/package-local-docs.cjs`，从子模块生成 `entry/src/main/resources/rawfile/local-docs/`（已忽略，不提交生成文件）。可手动执行 `node scripts/package-local-docs.cjs` 检查打包；脚本不联网，缺少子模块或本地图片时明确失败，不沿用旧资源。构建检查与发布构建的 checkout 拉取固定版本子模块，不执行文档站的 npm 构建或部署。新增文档需同步更新脚本中的打包清单；图片会增加安装包体积，实际增量以构建产物为准。

## 发版

沉浸光感的能力判断和原始材质创建集中在 `entry/src/main/ets/utils/ImmersiveUtil.ets`。开发时可运行
`bash .github/scripts/check-immersive-boundary.sh` 检查组件是否绕过该工具；PR 构建检查会自动执行。

隐私防窥声明 `ohos.permission.DLP_GET_HIDE_STATUS`，该权限要求签名具备对应 ACL 授权。调试时在 DevEco 自动签名中同意权限申请并重新生成授权的调试签名；正式发布前在 AppGallery Connect 申请该权限及 ACL，更新获授权的发布 profile。仅修改 `module.json5` 不会授予权限，缺少授权时安装可能报 `9568289 / grant request permissions failed`。不应删除权限声明绕过验证；设备安装、防窥状态和系统蒙层效果需使用获授权签名在支持设备上验证。参见[华为官方防窥接入指南](https://developer.huawei.com/consumer/en/doc/best-practices/bpta-antipeep-protection)。

版本号唯一来源是 git tag，构建时（CI/CD）自动注入 `AppScope/app.json5`，仓库文件保持占位值不变。

| 脚本                  | 用法                                                                    | 说明                                                                                                             |
|---------------------|-----------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------|
| `bin/build`         | `bin/build [[v]x.y.z[-beta.n]]`                                      | 本地构建：自动注入版本号 + 构建溯源信息（tag 或手动指定）→ hvigor 构建 → 自动还原 `app.json5` / `BuildInfo.ets`，产出 `entry-default-signed.hap` |
| `bin/release-check` | `bin/release-check [--with-build] [--with-ci] [--skip-net] [-q] [-y]` | **发版前一键环境预检**：工具链/Git 状态/凭证权限/Secrets 缺失/AGC 连通性，三态输出 ✅/⚠️/❌ + 修复建议，0 FAIL 才建议发版                               |
| `bin/release`       | `bin/release [--dry-run] [--bump major\|minor\|patch\|current] [--stage beta\|stable] [-y]` | 发版：从带目标版本号的菜单选择增量和阶段；不接受手填版本号 → 校验后打 annotated tag 并推送，触发 CI 构建与上传 AGC |

- 版本增量：major → `x+1.0.0`、minor → `x.y+1.0`、patch → `x.y.z+1`；最近 tag 是 beta 时还有 `current`，可继续发 `-beta.n+1` 或转正式版。minor/patch 满千自动进位。
- 阶段：beta 自动顺延序号 `1–98`，正式版不带后缀。例如 `1.2.0-beta.1` → `1.2.0-beta.2` → `1.2.0`。
- Git tag/Release 名称保留 `-beta.n`，但 AGC 包内 `versionName` 仅使用数字和点：`v1.2.0-beta.1` 对应 `1.2.0.1`，`v1.2.0-beta.2` 对应 `1.2.0.2`；正式版 `v1.2.0` 对应 `1.2.0`。不要直接把含 `-beta` 的名称写进 `app.json5`。
- versionCode = `(x*1000000 + y*1000 + z)*100 + slot`；beta 的 slot 为 `01–98`，正式版为 `99`，必须严格递增且不超过 31 位非负整数上限。旧版已发布包的编号不变，新版从双位 slot 规则继续。
- beta tag 在 AGC 使用 HarmonyOS 测试发布类型，在 GitHub 标记为预发布且不设为 latest；正式版使用 AGC 全量发布类型及 GitHub 正式 Release。手动触发 workflow 可覆盖 AGC 发布类型。
- 发版流程：PR 合并进 main → 任意分支执行 `bin/release`（结束后自动切回原分支）
- `--dry-run`：预览发版流程（版本号计算与各项校验结果），不切分支、不打 tag、不推送；仍会只读地 fetch 远端 tag。
- 非交互调用示例：`bin/release --bump minor --stage beta --dry-run -y`。`-y` 必须同时给出增量和阶段。
- CI 构建环境：托管 runner 使用自建镜像 `ghcr.io/wallleap/harmonyos-ci`（预装 DevEco Command Line Tools for Linux
  26.0.0.821 + JDK17——与项目 `targetSdkVersion 26.0.0` 配套，由 [docker-image.yml](.github/workflows/docker-image.yml)
  从 [docker/ci/Dockerfile](docker/ci/Dockerfile) 构建推送；首次推送后需在 GitHub → Packages 中将包可见性改为
  Public）。流水线定义：[release.yml](.github/workflows/release.yml)（tag 触发：构建 → 重签名 → 上传 AGC → GitHub
  Release）、[build-check.yml](.github/workflows/build-check.yml)（push/PR 构建检查）
- AGC 上传前会先查询版本列表：没有与发布类型匹配的草稿版本（`state=7`）时直接失败，并打印应用状态与全部版本，
  避免传完 40MB 才报 `204144743`（官方释义「未找到可修改的版本」）。Publishing API 没有新建版本接口，
  需在 AGC 控制台「版本信息 → 创建版本」生成草稿后重跑。

## 防伪校验

构建时（CI/本地 `bin/build`）自动生成 [BuildInfo.ets](entry/src/main/ets/generated/BuildInfo.ets)，App「我的 → 关于 →
构建信息」行展示
`Build #编号 · commit 前 7 位 · 指纹尾 8 位`，点击可打开云端构建记录页比对。

| 锚点         | 原理                                                        | 用户操作                                                    |
|------------|-----------------------------------------------------------|---------------------------------------------------------|
| **签名证书指纹** | 伪造包没有发布私钥，重签名必然换证书 → 指纹必变                                 | 比对 App 内指纹尾 8 位与下方公布的指纹                                 |
| **云端构建记录** | 伪造者可抄字符串，但无法在本仓库创建对应 Actions run                          | App「构建信息」行点击打开 run 页，核对编号/commit/tag                    |
| **文件校验和**  | 包被篡改即失配                                                   | `shasum -a 256 -c timelynotify-x.y.z-signed.hap.sha256` |
| **构建溯源证明** | GitHub 官方密钥签名的 SLSA provenance（`attest-build-provenance`） | `gh attestation verify <hap> -R wallleap/timelynotify`  |

**官方发布签名证书指纹（SHA-256）**——发布证书申请后从 Release 附件 `*-cert-fingerprint.txt` 获取并填入：

```
（待发布证书申请后填入：64 位十六进制，来源 GitHub Release 附件或 keytool -printcert -file release.cer）
```

> 注：本地 `bin/build` 使用调试证书签名，App 内指纹与上述发布指纹不同属正常现象；只有 CI 产出的正式包与 AGC 商店包指纹一致。

## color 色值

在 `color.json` 中定义半透明色值，需要使用 `ARGB` 格式（`#AARRGGBB`），其中前两位 `AA` 为透明度通道，取值范围 `00`（完全透明）到
`FF`（完全不透明），后六位 `RRGGBB` 为 RGB 颜色值。

<details>

<summary>透明度对照表</summary>

| 不透明度 | Alpha 值 | 示例（黑色）      | 说明          |
|------|---------|-------------|-------------|
| 100% | FF      | `#FF000000` | 完全不透明       |
| 90%  | E6      | `#E6000000` |             |
| 80%  | CC      | `#CC000000` |             |
| 70%  | B3      | `#B3000000` |             |
| 60%  | 99      | `#99000000` | 系统二级文本/图标色1 |
| 50%  | 80      | `#80000000` | 半透明         |
| 40%  | 66      | `#66000000` | 系统三级文本/图标色1 |
| 30%  | 4D      | `#4D000000` |             |
| 20%  | 33      | `#33000000` | 系统四级文本/图标色1 |
| 10%  | 1A      | `#1A000000` |             |
| 0%   | 00      | `#00000000` | 完全透明        |

</details>

## 参考文档

**消息 通知**

- [Push Kit Guide](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/push-kit-guide)
- [Notification Kit](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/notification-kit)
- [发送通知消息（点击消息动作）](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/push-send-alert)
- [场景化消息 API 参数（clickAction）](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/push-scenariozed-api-request-param)

**沉浸光感**

- [沉浸光感-最佳实践](https://developer.huawei.com/consumer/cn/doc/best-practices/bpta-spatiality-immersive#section1789710511464)
- [沉浸光感-指南](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/ui-design-hds-component-material)
- [Hds 组件 API](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ui-design-arkts-component)
- [HarmonyOS 7 沉浸光感深度实战](https://developer.huawei.com/consumer/cn/blog/topic/03221220048444078)
- [HarmonyOS下HdsNavigation与HdsTabs实现滚动模糊及沉浸光感材质效果的解决方案](https://developer.huawei.com/consumer/cn/doc/harmonyos-faqs/faqs-arkui-1095)

**CI/CD**

- [准备打包所需配置文件](https://developer.huawei.com/consumer/cn/doc/app/agc-help-internal-test-prepare-0000002262046566)
- [申请发布证书](https://developer.huawei.com/consumer/cn/doc/app/agc-help-release-cert-0000002283336729)
- [申请发布 Profile](https://developer.huawei.com/consumer/cn/doc/app/agc-help-release-profile-0000002248341090)
- [编译打包应用](https://developer.huawei.com/consumer/cn/doc/app/agc-help-internal-test-build-app-0000002295372093)
- [AGC 开放能力](https://developer.huawei.com/consumer/cn/doc/best-practices/bpta-spatiality-immersive#section1789710511464)
- [上架完整踩坑清单](https://developer.huawei.com/consumer/cn/blog/topic/03222785860809218)
- [鸿蒙上架避坑手册](https://developer.huawei.com/consumer/cn/blog/topic/03217070922107125)

CLT: <https://developer.huawei.com/consumer/cn/download/command-line-tools-for-hmos>

需要使用 CLT/DevEco Release 打包，不要用 Beta

**WebView**

- [CacheMode](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/arkts-basic-components-web-e#cachemode)

**其它**

- [智感握姿适配指南](https://developer.huawei.com/consumer/cn/doc/doccenter-multi-device/bpta-purax-guide)
- [握持手状态变化监听](https://developer.huawei.com/consumer/cn/doc/doccenter-references/api/js-apis-awareness-motion#motiononholdinghandchanged-20)
- [拉起指定类型的应用](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/specified-type-app-redirection)
- [基于 Service Account 开放鉴权](https://developer.huawei.com/consumer/cn/doc/HMSCore-Guides/open-platform-service-account-0000001053509221)
