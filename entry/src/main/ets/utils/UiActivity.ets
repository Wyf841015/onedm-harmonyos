/**
 * 界面交互活跃度（Batch 优化第一轮新增）。
 * Batch 0 真机实测：启动后 30 秒 FilterSource 空闲加载与用户滑文件
 * 列表重合，主线程被规则加载占用出现 566ms severe 掉帧。空闲类
 * 后台重活（规则源解析、编译缓存加载）触发前先查这里：用户正在
 * 滑动（或刚停稳 1.5 秒内）就延后重试，不与交互抢主线程；真正
 * 需要规则时走 ensureLoaded 立即加载，不受此避让影响。
 * 接线点：首页任务列表、文件列表的 onScrollStart/onScrollStop
 * 。
 */
export class UiActivity {
  private static scrollingCount: number = 0;
  private static lastScrollEndMs: number = 0;
  /** 应用前台标记（EntryAbility onForeground/onBackground 维护，冷启动默认前台）。
   * 空闲类重活到点时若在后台，挂起等回前台再排，不在后台耗电跑完。 */
  private static foreground: boolean = true;

  static setForeground(foreground: boolean): void {
    UiActivity.foreground = foreground;
  }

  static isForeground(): boolean {
    return UiActivity.foreground;
  }

  static noteScrollStart(): void {
    UiActivity.scrollingCount++;
  }

  static noteScrollStop(): void {
    if (UiActivity.scrollingCount > 0) {
      UiActivity.scrollingCount--;
    }
    UiActivity.lastScrollEndMs = Date.now();
  }

  /** 正在滑动，或停稳不足 1.5 秒（惯性/连滑间隙都算交互中） */
  static isInteracting(): boolean {
    if (UiActivity.scrollingCount > 0) {
      return true;
    }
    return Date.now() - UiActivity.lastScrollEndMs < 1500;
  }
}
