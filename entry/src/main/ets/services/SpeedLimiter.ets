/**
 * 限速器（原创实现）
 * 对应原 1DM 的限速：全局限速 + 按站点限速。
 *
 * 3.1.80 起改成“全局令牌桶”：
 * - 原来的实现按 taskId 各开一个 1 秒窗口，所以设置 100 KB/s 时开 3 个任务实际能跑到 300 KB/s，
 *   和“全局限速”这个名称不符。现在全局限速共用一个桶，所有任务一起受限。
 * - 按站点限速仍然按站点各用一个桶（域名维度），优先级高于全局。
 * - 下载引擎在有速度限制时会缩小分段粒度，让每块的数据量对应约 3 秒的额度，
 *   这样桶是平滑消耗的，暂停响应也更快（不需要等 4 MB 下完）。
 */
import { SettingsStore } from './SettingsStore';
import { hostOf } from '../utils/UrlUtils';

const GLOBAL_KEY: string = 'global';
/** 单段等待上限：超长等待分段睡至额度到期，避免单次 setTimeout 过长 */
const MAX_WAIT_MS: number = 10000;

export class SpeedLimiter {
  private static instance: SpeedLimiter | null = null;
  /** 各桶的下一个可用时间点（毫秒时间戳）：实现“平均速度不超过限额” */
  private nextAt: Map<string, number> = new Map<string, number>();
  /** r491：单任务限速覆盖表（taskId → KB/s，>0 才有项）；引擎在启动任务时按
   * 任务记录写入、任务收尾时随 clear() 一并摘除。优先级：单任务 > 站点 > 全局 */
  private taskLimits: Map<string, number> = new Map<string, number>();
  /** Phase 4：活跃任务优先级登记（taskId → priority，1=极速优先）。
   * 引擎 startTask 登记、任务退出（finally）摘除；setTaskPriority 运行时改。 */
  private taskPriorities: Map<string, number> = new Map<string, number>();

  static getInstance(): SpeedLimiter {
    if (!SpeedLimiter.instance) {
      SpeedLimiter.instance = new SpeedLimiter();
    }
    return SpeedLimiter.instance;
  }

  /** r491：登记/清除某任务的单任务限速（KB/s，<=0 表示清除覆盖） */
  setTaskLimit(taskId: string, kbps: number): void {
    if (kbps > 0) {
      this.taskLimits.set(taskId, kbps);
    } else {
      // 只清单任务限速，不动独立的优先级登记（极速任务取消限速仍保持优先配额）
      this.taskLimits.delete(taskId);
    }
  }

  /** Phase 4：登记/摘除活跃任务优先级（active=false 摘除）。 */
  setTaskPriority(taskId: string, priority: number, active: boolean): void {
    if (active) {
      this.taskPriorities.set(taskId, priority);
    } else {
      this.taskPriorities.delete(taskId);
    }
  }

  /** Phase 4：当前是否有极速优先任务在活跃（配额模式是否开启）。 */
  hasActivePriority(): boolean {
    let found: boolean = false;
    this.taskPriorities.forEach((v: number) => {
      if (v === 1) {
        found = true;
      }
    });
    return found;
  }

  /**
   * 某任务本轮下载了 bytes 字节后按限额等待。
   * 全局限速与站点限速共用同一套桶逻辑，只是 key 不同。
   * r491：单任务限速优先（每任务独立桶），未设置时才走站点/全局口径。
   */
  async throttle(taskId: string, url: string, bytes: number): Promise<void> {
    if (bytes <= 0) {
      return;
    }
    const taskLimit: number = this.taskLimits.get(taskId) ?? 0;
    if (taskLimit > 0) {
      await this.consume(`task:${taskId}`, taskLimit * 1024, bytes);
      return;
    }
    const settings: SettingsStore = SettingsStore.getInstance();
    const siteLimit: number = settings.getSiteSpeedLimitForUrl(url);
    if (siteLimit > 0) {
      const host: string = hostOf(url);
      await this.consume(`site:${host.length > 0 ? host : url}`, siteLimit * 1024, bytes);
      return;
    }
    const globalLimit: number = settings.speedLimitKBps;
    if (globalLimit > 0) {
      // Phase 4 优先级配额：有极速任务活跃时，极速任务共用 80% 全局配额桶、
      // 普通任务共用剩余 20% 桶（保连接存活）；无极速任务时回落单一全局桶。
      // 单任务/站点限速仍优先于配额（上方已 return）。未设全局限速时配额不生效。
      if (this.hasActivePriority()) {
        const globalBytes: number = globalLimit * 1024;
        if (globalBytes < 2) {
          // 总额度不足 2B/s 无法拆两桶（各至少 1B/s 会超额），回落单一全局桶
          await this.consume(GLOBAL_KEY, globalBytes, bytes);
          return;
        }
        // 先换算字节/秒再分配：优先桶取 80%（夹在 [1, 总额-1]），普通桶用剩余额度，两桶之和恰为总额
        const prioBytes: number = Math.max(1, Math.min(globalBytes - 1, Math.round(globalBytes * 0.8)));
        const mine: number = this.taskPriorities.get(taskId) ?? 0;
        if (mine === 1) {
          await this.consume('prio80', prioBytes, bytes);
        } else {
          await this.consume('normal20', globalBytes - prioBytes, bytes);
        }
        return;
      }
      await this.consume(GLOBAL_KEY, globalLimit * 1024, bytes);
    }
  }

  /** 从桶里“预支” bytes 字节的额度，不够就等 */
  private async consume(key: string, limitBytesPerSec: number, bytes: number): Promise<void> {
    if (limitBytesPerSec <= 0) {
      return;
    }
    const now: number = Date.now();
    const stored: number = this.nextAt.get(key) ?? 0;
    const start: number = Math.max(now, stored);
    const cost: number = (bytes / limitBytesPerSec) * 1000;
    const finish: number = start + cost;
    // 预订时一次性更新 nextAt，等待恢复后不再回写共享桶（不覆盖并发任务预订的更晚时间）
    this.nextAt.set(key, finish);
    let wait: number = finish - Date.now();
    while (wait > 0) {
      // 分段等待至额度到期（单段上限 MAX_WAIT_MS），超长等待也实际等完，不提前放行突破限速
      await SpeedLimiter.sleep(Math.min(wait, MAX_WAIT_MS));
      wait = finish - Date.now();
    }
  }

  /** 任务结束/取消时清掉它占用的桶（全局桶保留，避免每次重新攒额度导致突发） */
  clear(taskId: string): void {
    // r491：单任务限速覆盖随任务收尾摘除（引擎下次启动会按任务记录重新登记）
    this.taskLimits.delete(taskId);
    this.nextAt.delete(`task:${taskId}`);
    // 全局/站点桶与任务无关，这里只做兜底：把明显过期的桶清掉，防止 Map 无限增长
    const now: number = Date.now();
    const expired: string[] = [];
    this.nextAt.forEach((v: number, k: string) => {
      if (v + 60000 < now) {
        expired.push(k);
      }
    });
    for (const key of expired) {
      this.nextAt.delete(key);
    }
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }
}
