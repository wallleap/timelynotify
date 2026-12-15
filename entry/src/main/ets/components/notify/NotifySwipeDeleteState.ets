/** 左滑删除操作区宽度（vp）。 */
export const SWIPE_DELETE_ACTION_WIDTH: number = 68;

/** 操作区完全露出后，继续左滑触发删除的额外距离（vp）。 */
export const SWIPE_DELETE_TRIGGER_DISTANCE: number = 44;

/** 左滑总行程：操作区宽度加删除阈值。 */
export const SWIPE_DELETE_TOTAL_TRAVEL: number = SWIPE_DELETE_ACTION_WIDTH + SWIPE_DELETE_TRIGGER_DISTANCE;

/** 垃圾桶盖子完全打开时的角度；正值使盖子左端向上抬起。 */
export const SWIPE_TRASH_LID_MAX_ANGLE: number = 52;

/** 左滑直删后的撤销窗口（毫秒）。 */
export const SWIPE_UNDO_DURATION_MS: number = 5000;

/** 将滑动位移换算为 0–1 的垃圾桶开盖进度。 */
export function swipeDeleteProgress(offset: number): number {
  const travel: number = Math.abs(offset);
  if (!Number.isFinite(travel) || travel <= 0) {
    return 0;
  }
  return Math.min(1, travel / SWIPE_DELETE_TOTAL_TRAVEL);
}

/** 操作区完全露出前盖子保持闭合，继续左滑进入删除区后才逐步打开。 */
export function swipeTrashLidAngle(progress: number): number {
  const clamped: number = Math.max(0, Math.min(1, progress));
  const openStart: number = SWIPE_DELETE_ACTION_WIDTH / SWIPE_DELETE_TOTAL_TRAVEL;
  const opening: number = Math.max(0, (clamped - openStart) / (1 - openStart));
  if (opening <= 0) {
    return 0;
  }
  return SWIPE_TRASH_LID_MAX_ANGLE * opening;
}

/** 计算撤销条剩余时间比例，供整条背景色进度使用。 */
export function swipeUndoRemainingRatio(deadline: number, now: number): number {
  if (!Number.isFinite(deadline) || deadline <= 0) {
    return 0;
  }
  const remaining: number = deadline - now;
  if (remaining <= 0) {
    return 0;
  }
  return Math.min(1, remaining / SWIPE_UNDO_DURATION_MS);
}

/** 撤销窗口是否仍处于同一批次。 */
export function swipeUndoBatchActive(deadline: number, now: number): boolean {
  return Number.isFinite(deadline) && deadline > now;
}
