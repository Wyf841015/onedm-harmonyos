/**
 * 定时下载（原创实现）
 * 对应原 1DM 的定时任务：到指定时间自动开始下载（支持一次/每天重复）。
 * 鸿蒙无 Android 的 AlarmManager 等价物，定时靠应用启动时检查 + 前台运行时每分钟轮询；
 * 配合“启动时自动继续未完成下载”，能覆盖大多数定时场景。
 * 定时任务存在偏好里，应用重启也不丢。
 */
import preferences from '@ohos.data.preferences';
import { DownloadEngine } from './DownloadEngine';
import { logInfo, logWarn } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_scheduler';

/** 一条定时任务 */
export class ScheduledTask {
  id: string = '';
  url: string = '';
  fileName: string = '';
  /** 执行时间（毫秒时间戳） */
  runAt: number = 0;
  /** 重复：once 一次，daily 每天 */
  repeat: string = 'once';
  enabled: boolean = true;
  /** 593修复(3A)：到期已触发、下载任务尚未确认建成的待执行标记（落库）。
   * 进程在建任务前退出时靠它下轮重试，不再先删队列丢一次性任务。 */
  pending: boolean = false;

  constructor(url: string, fileName: string, runAt: number, repeat: string = 'once') {
    this.id = `${Date.now()}_${Math.floor(Math.random() * 100000)}`;
    this.url = url;
    this.fileName = fileName;
    this.runAt = runAt;
    this.repeat = repeat;
  }
}

export class Scheduler {
  private static instance: Scheduler | null = null;
  private prefs: preferences.Preferences | null = null;
  // r692子任务C C-H29/C-H30：共享初始化任务，区分加载成功与读取失败
  private initPromise: Promise<void> | null = null;
  private loaded: boolean = false;
  private tasks: ScheduledTask[] = [];
  /** Batch 优化第一轮：不再自起 60 秒表，注册进 DownloadEngine 的
   * 30 秒常驻调度表每隔一拍执行（粒度仍 60 秒）；字段存同一函数
   * 引用供注销。null = 未注册。 */
  private poller: (() => void) | null = null;
  /** r892：startPolling 意图标记；无启用定时任务时不注册进调度表 */
  private pollingWanted: boolean = false;
  /** 正在检查中的标志：setInterval 不等待上一轮，没这个锁会重复建任务重复下载 */
  private checking: boolean = false;

  static getInstance(): Scheduler {
    if (!Scheduler.instance) {
      Scheduler.instance = new Scheduler();
    }
    return Scheduler.instance;
  }

  async init(context: Context): Promise<void> {
    // r692子任务C C-H29：并发调用等待同一任务，失败后允许重试
    if (this.loaded) {
      return;
    }
    if (this.initPromise) {
      await this.initPromise;
      return;
    }
    this.initPromise = this.load(context);
    try {
      await this.initPromise;
    } finally {
      this.initPromise = null;
    }
  }

  // r692子任务C C-H30：全部读取、解析和校验成功后才提交内存
  private async load(context: Context): Promise<void> {
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(context, PREFS_NAME);
      const text: preferences.ValueType = await prefs.get('tasks', '[]');
      if (typeof text !== 'string') {
        throw new Error('定时任务存储类型异常');
      }
      const arr: ScheduledTask[] = JSON.parse(text) as ScheduledTask[];
      if (!Array.isArray(arr)) {
        throw new Error('定时任务不是数组');
      }
      const tasks: ScheduledTask[] = [];
      for (const o of arr) {
        if (o === null || typeof o !== 'object' || Array.isArray(o) ||
          typeof o.url !== 'string' ||
          !Number.isFinite(o.runAt) ||
          (o.fileName !== undefined && typeof o.fileName !== 'string') ||
          (o.repeat !== undefined && typeof o.repeat !== 'string') ||
          (o.id !== undefined && typeof o.id !== 'string') ||
          (o.enabled !== undefined && typeof o.enabled !== 'boolean') ||
          (o.pending !== undefined && typeof o.pending !== 'boolean')) {
          throw new Error('定时任务条目类型异常');
        }
        const t: ScheduledTask = new ScheduledTask(o.url, o.fileName ?? '', o.runAt, o.repeat ?? 'once');
        t.id = o.id ?? t.id;
        t.enabled = o.enabled ?? true;
        t.pending = o.pending ?? false;
        tasks.push(t);
      }
      this.tasks = tasks;
      this.prefs = prefs;
      this.loaded = true;
    } catch (e) {
      logWarn(`Scheduler 初始化失败，保留原有数据: ${(e as Error).message}`);
      return;
    }
    logInfo(`Scheduler 初始化完成，${this.tasks.length} 条定时任务`);
  }

  private async save(): Promise<void> {
    // r692子任务C C-H30：未加载成功时禁止覆盖存量任务
    if (!this.loaded || !this.prefs) {
      return;
    }
    await this.prefs.put('tasks', JSON.stringify(this.tasks));
    await this.prefs.flush();
  }

  /** 新建一条定时任务 */
  async addTask(url: string, fileName: string, runAt: number, repeat: string = 'once'): Promise<ScheduledTask> {
    // r692子任务C C-H29/C-H30：等待初始化；r751：读取失败时抛错，
    // 不再返回没落盘的游离任务让调用方误以为创建成功
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      throw new Error('定时任务尚未加载成功，无法创建任务');
    }
    const task: ScheduledTask = new ScheduledTask(url, fileName, runAt, repeat);
    this.tasks.push(task);
    await this.save();
    this.syncPolling();
    return task;
  }

  async removeTask(id: string): Promise<void> {
    // r692子任务C C-H29/C-H30：等待初始化，读取失败时不删除
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.tasks = this.tasks.filter((t) => t.id !== id);
    await this.save();
    this.syncPolling();
  }

  async setEnabled(id: string, enabled: boolean): Promise<void> {
    // r692子任务C C-H29/C-H30：等待初始化，读取失败时不修改状态
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const t: ScheduledTask | undefined = this.tasks.find((x) => x.id === id);
    if (t) {
      t.enabled = enabled;
      await this.save();
      this.syncPolling();
    }
  }

  getAllTasks(): ScheduledTask[] {
    return this.tasks.slice().sort((a, b) => a.runAt - b.runAt);
  }

  /** 启动轮询：每 60 秒检查一次到期的定时任务。Batch 优化第一轮
   * 改挂 DownloadEngine 常驻调度表（每隔一拍），不再自起定时器；
   * 首次检查在注册后 30–60 秒内（旧口径恰 60 秒），只会更准时。 */
  startPolling(): void {
    this.pollingWanted = true;
    this.syncPolling();
  }

  /** r892：有启用定时任务才注册轮询；删完/禁用完即注销，
   * 无定时任务时调度表整表停转，不再每 30 秒唤醒。 */
  private syncPolling(): void {
    const needed: boolean = this.pollingWanted &&
      this.tasks.some((t: ScheduledTask) => t.enabled);
    if (needed && !this.poller) {
      const poller = (): void => {
        this.checkDue().catch((e: Error) => {
          logWarn(`定时检查失败: ${e.message}`);
        });
      };
      this.poller = poller;
      DownloadEngine.getInstance().registerSchedulePoller(poller);
    } else if (!needed && this.poller) {
      DownloadEngine.getInstance().unregisterSchedulePoller(this.poller);
      this.poller = null;
    }
  }

  stopPolling(): void {
    this.pollingWanted = false;
    this.syncPolling();
  }

  /**
   * 检查并执行到期的定时任务（启动时也要调一次）。
   * 关键：不 await startTask——一个任务要下几十分钟，await 会把整个检查卡住，
   * 而在下载期间（每 60 秒一次的）下一轮检查又会跑一遍，把同一个定时任务重复建出来。
   * 现在的做法是：先把到期的任务从待执行集合里摘掉并落库，再异步启动下载。
   */
  async checkDue(): Promise<number> {
    if (this.checking) {
      return 0;
    }
    this.checking = true;
    try {
      const now: number = Date.now();
      const engine: DownloadEngine = DownloadEngine.getInstance();
      let started = 0;
      // 593修复(3A)：到期任务先标 pending 落库再建下载任务，建成后才
      // 确认移除（once）/推进周期（daily）。旧口径先从队列移除并推进
      // daily 再建任务：进程中途退出丢一次性任务；daily 建失败又把原
      // 任务 push 回来与已推进的下一周期同 ID 重复、重试持续累积。
      // pending 残留（崩溃/建失败）下轮重试；addTask 成功与确认落库
      // 之间崩溃可能重复建一条（引擎入队去重兜底），好过永久丢失。
      const dueNow: ScheduledTask[] = [];
      for (const task of this.tasks) {
        if (task.enabled && (task.pending || task.runAt <= now)) {
          dueNow.push(task);
        }
      }
      if (dueNow.length > 0) {
        // r751：记下每条原 pending，落库失败按 id 回滚（await 期间
        // 队列可能被增删，按当前 tasks 逐条恢复而非整表快照）
        const pendingBefore: Map<string, boolean> = new Map<string, boolean>();
        for (const task of dueNow) {
          pendingBefore.set(task.id, task.pending);
          task.pending = true;
        }
        try {
          await this.save();
        } catch (e) {
          for (const task of this.tasks) {
            const before: boolean | undefined = pendingBefore.get(task.id);
            if (before !== undefined) {
              task.pending = before;
            }
          }
          throw e instanceof Error ? e : new Error(`${e}`);
        }
      }
      for (const task of dueNow) {
        // r751：派发前复查——标记 pending 落库期间任务可能已被删除/禁用
        const current: ScheduledTask | undefined =
          this.tasks.find((t) => t.id === task.id);
        if (!current || !current.enabled) {
          logInfo(`定时任务已删除或禁用，跳过派发: ${task.url}`);
          continue;
        }
        let dispatched: boolean = false;
        let removedOnce: boolean = false;
        try {
          const dl = await engine.addTask(task.url, task.fileName);
          dispatched = true;
          engine.startTask(dl.id).catch((e: Error) => {
            logWarn(`定时任务下载失败: ${e.message}`);
          });
          started++;
          logInfo(`定时任务已开始: ${task.url}`);
          // 建成后确认：once 移除；daily 推进到下一个未来时刻（过期
          // 多天一次追平，不逐日补跑），清 pending 后落库
          if (task.repeat === 'daily') {
            let nextAt: number = task.runAt;
            const dayMs: number = 24 * 60 * 60 * 1000;
            while (nextAt <= now) {
              nextAt += dayMs;
            }
            task.runAt = nextAt;
            task.pending = false;
          } else {
            const beforeLen: number = this.tasks.length;
            this.tasks = this.tasks.filter((t) => t.id !== task.id);
            removedOnce = this.tasks.length < beforeLen;
          }
          await this.save();
        } catch (e) {
          if (dispatched) {
            // r751：下载已派发、只是确认落库失败——本轮不重复派发，
            // prefs 里 pending 仍在，重启后靠它重试
            logWarn(`定时任务已派发但确认落库失败（本轮不重复派发）: ${task.url}: ${(e as Error).message}`);
            continue;
          }
          // 建任务失败：保留 pending，下轮重试同一条（不重复追加）；
          // once 已从内存移除但落库失败时放回，避免本会话内丢失；
          // 任务已被用户删除则不再恢复
          const still: ScheduledTask | undefined =
            this.tasks.find((t) => t.id === task.id);
          if (removedOnce && still === undefined) {
            task.pending = true;
            this.tasks.push(task);
          } else if (still !== undefined) {
            still.pending = true;
          } else {
            logInfo(`定时任务已删除，不再恢复: ${task.url}`);
            continue;
          }
          logWarn(`定时任务启动失败（保留待执行，下轮重试）: ${(e as Error).message}`);
        }
      }
      return started;
    } finally {
      this.checking = false;
      this.syncPolling();
    }
  }
}
