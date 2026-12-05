export const DOMAIN: number = 0x0000;

/** AppStorage 键：主页当前选中 Tab 索引（Index 写入，NotifyView 监听以在切走时退出多选模式） */
export const KEY_HOME_TAB_INDEX: string = 'homeTabIndex';

/** AppStorage 键：通知页多选编辑态（NotifyView 持有并同步，Index onBackPress 读取以拦截返回退出编辑） */
export const KEY_NOTIFY_EDITING: string = 'notifyIsEditing';

/** 搜索及其转场期间由主页消费返回事件，退出操作仍交给 NotifyView 的取消流程。 */
export const KEY_NOTIFY_SEARCH_BACK_ACTIVE: string = 'notifySearchBackActive';
export const KEY_NOTIFY_SEARCH_BACK_SIGNAL: string = 'notifySearchBackSignal';

/** AppStorage 键：通知列表刷新信号（EntryAbility 回前台/点击通知拉起时自增，NotifyView 监听变化后刷新列表） */
export const KEY_NOTIFY_REFRESH_SIGNAL: string = 'notifyRefreshSignal';

/** 系统通知点击请求：[实例 ID, 消息 ID 字符串, 唯一序号]，none 另带第四项。 */
export const KEY_NOTIFY_OPEN_REQUEST: string = 'notifyOpenRequest';

/** AppStorage 键：主页页面可见状态（Index onPageShow/onPageHide 写入，NotifyView 监听以启停前台轮询） */
export const KEY_INDEX_PAGE_VISIBLE: string = 'indexPageVisible';

/** 应用级通知同步状态：任意页面均可观察进度，通知页按 revision 刷新本地列表。 */
export const KEY_NOTIFY_SYNC_PROGRESS: string = 'notifySyncProgress';
export const KEY_NOTIFY_SYNC_FEEDBACK: string = 'notifySyncFeedback';
export const KEY_NOTIFY_SYNC_REVISION: string = 'notifySyncRevision';

/** AppStorage 键：应用市场检测到新版本时为 true，供「检测更新」入口显示提示点。 */
export const KEY_APP_UPDATE_AVAILABLE: string = 'appUpdateAvailable';

/** AppStorage 键：应用内语言切换信号（LanguageService 切换成功后自增，Index 监听并整树重建） */
export const KEY_LANGUAGE_REFRESH_SIGNAL: string = 'languageRefreshSignal';

/** AppStorage 键：主窗口实际宽度（vp），旋转、分屏和自由窗口尺寸变化时由 EntryAbility 更新。 */
export const KEY_WINDOW_WIDTH_VP: string = 'windowWidthVp';

/** AppStorage 键：主窗口实际高度（vp），表单按窗口可用空间而不是整屏高度压缩。 */
export const KEY_WINDOW_HEIGHT_VP: string = 'windowHeightVp';

/** AppStorage 键：软键盘当前高度（vp），居中表单据此压缩固定高度并保留操作按钮。 */
export const KEY_KEYBOARD_HEIGHT_VP: string = 'keyboardHeightVp';
