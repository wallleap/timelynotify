import { NotifyMessage } from '../../model/NotifyMessage';
import { notifyIdentity } from '../../utils/NotifyIdentity';

const CARD_STAGGER_MS: number = 50;
const CARD_DURATION_MS: number = 450;
const CARD_ENTRY_PX: number = 24;

/** 索引 0 为顶部占位；用当前一屏的卡片数估算距最后一张卡片的距离。 */
export function isWithinNotifyPrefetchRange(count: number, first: number, last: number): boolean {
  if (count <= 0 || first < 0 || last < 1 || last < first) {
    return false;
  }
  const visibleCards: number = Math.max(1, Math.min(count, last) - Math.max(1, first) + 1);
  return count - last <= visibleCards;
}

/** 只记录分页新增的身份；懒加载卸载后重新进屏也只播一次。 */
export class NotifyPageEntrance {
  private pending: Set<string> = new Set<string>();
  private nextStart: number = 0;

  add(messages: NotifyMessage[]): void {
    for (const message of messages) {
      this.pending.add(notifyIdentity(message));
    }
  }

  clear(): void {
    this.pending.clear();
    this.nextStart = 0;
  }

  has(id: string): boolean {
    return this.pending.has(id);
  }

  takeDelay(id: string): number {
    if (!this.pending.delete(id)) {
      return -1;
    }
    const now: number = Date.now();
    // 连续快滑时不把尚未看到的整页串成几秒的动画队列。
    const delay: number = Math.max(0, this.nextStart - now);
    if (delay >= CARD_DURATION_MS) {
      return -1;
    }
    this.nextStart = now + delay + CARD_STAGGER_MS;
    return delay;
  }
}

/** 外层按正常尺寸报告可见性，内层只改变合成属性。 */
@Component
export struct NotifyPageCard {
  @State private entered: boolean = true;
  messageId: string = '';
  entrance: NotifyPageEntrance = new NotifyPageEntrance();
  @BuilderParam content: () => void = this.emptyContent;

  @Builder
  private emptyContent() {
  }

  aboutToAppear(): void {
    this.entered = !this.entrance.has(this.messageId);
  }

  build() {
    Column() {
      Column() {
        this.content();
      }
      .width('100%')
      .translate({ y: this.entered ? 0 : this.getUIContext().px2vp(CARD_ENTRY_PX) })
      .opacity(this.entered ? 1 : 0);
    }
    .width('100%')
    .onVisibleAreaChange([0], (visible: boolean, ratio: number) => {
      if (!this.entered && visible && ratio > 0) {
        const delay: number = this.entrance.takeDelay(this.messageId);
        if (delay < 0) {
          this.entered = true;
          return;
        }
        this.getUIContext().animateTo({ duration: CARD_DURATION_MS, delay, curve: Curve.EaseOut }, () => {
          this.entered = true;
        });
      }
    });
  }
}
