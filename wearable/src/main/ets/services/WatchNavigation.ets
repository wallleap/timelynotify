type DetailListener = (messageId: string) => void;

/** 冷启动待跳转与前台重复点击的唯一入口，避免页面隐藏时丢失详情跳转。 */
export class WatchNavigation {
  private static pendingId: string = '';
  private static listener: DetailListener | null = null;

  /** 首页组件存活期间注册；隐藏到详情页时不注销，以便温启动再次点击生效。 */
  static setListener(listener: DetailListener | null): void {
    WatchNavigation.listener = listener;
  }

  /** 记录待打开消息；首页尚在冷启动时留到 onPageShow 再消费。 */
  static requestDetail(messageId: string): void {
    if (messageId.length === 0) {
      return;
    }
    WatchNavigation.pendingId = messageId;
    if (WatchNavigation.listener !== null) {
      const listener: DetailListener = WatchNavigation.listener;
      WatchNavigation.pendingId = '';
      listener(messageId);
    }
  }

  /** 首页真正可见时取走冷启动留存的唯一跳转目标。 */
  static takePending(): string {
    const id: string = WatchNavigation.pendingId;
    WatchNavigation.pendingId = '';
    return id;
  }
}
