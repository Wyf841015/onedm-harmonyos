/**
 * 后台下载常驻任务（原创实现）
 * 对应原 1DM 的后台下载：下载进行时向系统申请 DATA_TRANSFER 常驻任务，
 * 应用退到后台后进程不被回收，下载继续跑；没有活动下载时释放。
 * 注意系统规则：数据传输常驻任务要求持续更新进度，超过 10 分钟无进度
 * 会被回收——本应用下载时每秒都在发进度通知，正常下载不会触发；
 * 若网络卡住长时间没进度被回收，回来后应用会自动续传。
 */
import common from '@ohos.app.ability.common';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import notificationManager from '@ohos.notificationManager';
import wantAgent from '@ohos.app.ability.wantAgent';
import promptAction from '@ohos.promptAction';
import { SettingsStore } from './SettingsStore';
import { logInfo, logWarn } from '../utils/Logger';

export class BackgroundRunner {
  private static running: boolean = false;
  /** r575：系统长时任务通知 id（实况窗）。进度更新同 id 发布即原地刷新
   *  系统那条通知，不再另发应用进度通知，通知中心只留一条。-1=未知。 */
  private static notifId: number = -1;
  /** 是否仍有活动下载需要 dataTransfer 保活（refreshBackgroundState
   * 经 start/stop 表达意图）。旁听保活延后释放时据此判读：仍需要就
   * 降级交还、不再需要就整条停掉，不留僵尸长时任务。 */
  private static desired: boolean = false;
  /** 启停串行队列尾：start/stop/markStopped/reconcileStale 全部排队执行，
   * 避免并发申请、stop 等待查询期间 start 提前返回后被旧 stop 释放等问题 */
  private static tail: Promise<void> = Promise.resolve();
  private static stopRetryTimer: number = -1;
  private static stopRetryCount: number = 0;
  private static readonly STOP_RETRY_MAX: number = 5;
  private static readonly STOP_RETRY_DELAY_MS: number = 5000;

  private static enqueue(op: () => Promise<void>): Promise<void> {
    BackgroundRunner.tail = BackgroundRunner.tail.then(op).catch((): void => {});
    return BackgroundRunner.tail;
  }

  /** 供旁听保活把合并任务的启停与本侧启停串行化（同一队列） */
  static runExclusive(op: () => Promise<void>): Promise<void> {
    return BackgroundRunner.enqueue(op);
  }

  /** 释放失败延时重试：到期时仍不需要保活、仍在持且通知 id 未变才重试 */
  private static scheduleStopRetry(context: common.Context, expectedNotifId: number): void {
    if (BackgroundRunner.stopRetryTimer >= 0 ||
      BackgroundRunner.stopRetryCount >= BackgroundRunner.STOP_RETRY_MAX) {
      return;
    }
    BackgroundRunner.stopRetryCount++;
    BackgroundRunner.stopRetryTimer = setTimeout((): void => {
      BackgroundRunner.stopRetryTimer = -1;
      if (!BackgroundRunner.desired && BackgroundRunner.running &&
        (expectedNotifId <= 0 || BackgroundRunner.notifId === expectedNotifId)) {
        BackgroundRunner.enqueue(async (): Promise<void> => {
          await BackgroundRunner.stopLocked(context);
        }).catch((): void => {});
      }
    }, BackgroundRunner.STOP_RETRY_DELAY_MS);
  }

  static isDesired(): boolean {
    return BackgroundRunner.desired;
  }

  /** 合并长时任务已被旁听保活整条停掉时同步标志并撤实况窗通知；
   * 若仍有下载需要保活（desired），随即重新申请 dataTransfer 交还本侧 */
  static async markStopped(context: common.Context): Promise<void> {
    await BackgroundRunner.enqueue(async (): Promise<void> => {
      await BackgroundRunner.markStoppedLocked(context);
    });
  }

  /** 供旁听保活在 runExclusive 队列内直接调用（已在队列中，不再入队防死锁） */
  static async markStoppedLocked(context: common.Context): Promise<void> {
    const staleNotifId: number = BackgroundRunner.notifId;
    BackgroundRunner.running = false;
    BackgroundRunner.notifId = -1;
    BackgroundRunner.stopRetryCount = 0;
    if (staleNotifId > 0) {
      try {
        await notificationManager.cancel(staleNotifId);
      } catch (e) {
        // 忽略：可能已被系统随任务释放级联撤掉
      }
    }
    if (BackgroundRunner.desired) {
      await BackgroundRunner.startLocked(context);
    }
  }

  static notificationId(): number {
    return BackgroundRunner.notifId;
  }

  /** 旁听合并任务升级/新建/降级后同步最新通知 id（dataTransfer 那条） */
  static setNotificationId(id: number): void {
    if (id > 0) {
      BackgroundRunner.notifId = id;
    }
  }

  /** 有下载在跑就申请常驻任务（重复调用无副作用） */
  /** 当前是否持有后台常驻任务（通知栏那条系统“数据传输任务”通知就是它带来的） */
  static isRunning(): boolean {
    return BackgroundRunner.running;
  }

  static async start(context: common.Context): Promise<void> {
    if (!SettingsStore.getInstance().backgroundKeepAlive) {
      BackgroundRunner.desired = false;
      await BackgroundRunner.enqueue(async (): Promise<void> => {
        await BackgroundRunner.stopLocked(context);
      });
      return;
    }
    BackgroundRunner.desired = true;
    await BackgroundRunner.enqueue(async (): Promise<void> => {
      await BackgroundRunner.startLocked(context);
    });
  }

  private static async startLocked(context: common.Context): Promise<void> {
    if (!BackgroundRunner.desired || BackgroundRunner.running) {
      return;
    }
    // 用户关掉“后台保活”就不申请长时任务：通知栏不会出现系统那条，
    // 代价是切后台一段时间后系统可能冻结进程（回前台会自动续传）
    try {
      const agent = await wantAgent.getWantAgent({
        wants: [{
          bundleName: context.applicationInfo.name,
          abilityName: 'EntryAbility'
        }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      if (!BackgroundRunner.desired) {
        return;
      }
      // r575：数组形式申请才回 ContinuousTaskNotification（含通知 id），
      // 进度靠同 id 实况窗发布更新系统通知（官方口径：数据传输进度更新
      // 通知类型必须为实况窗；SlotType.LIVE_VIEW 同 id 发布即更新）。
      const notif: backgroundTaskManager.ContinuousTaskNotification =
        await backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], agent);
      BackgroundRunner.notifId = notif.notificationId;
      BackgroundRunner.running = true;
      BackgroundRunner.stopRetryCount = 0;
      logInfo(`已申请后台数据传输常驻任务（系统通知 id=${notif.notificationId}，进度合并进该条）`);
    } catch (e) {
      // r524：申请失败先查实情——旁听会话的合并长时任务（dataTransfer +
      // audioPlayback）在持时，本侧再申请必撞 9800005，但数据传输保活其实
      // 已被合并任务覆盖：查到在持任务含 dataTransfer 即视为已申请，
      // 置标志、不报警、不弹 Toast（合并任务的释放/降级由保活侧负责）。
      let covered: boolean = false;
      try {
        const infos: backgroundTaskManager.ContinuousTaskInfo[] =
          await backgroundTaskManager.getAllContinuousTasks(context);
        const hit: backgroundTaskManager.ContinuousTaskInfo | undefined = infos.find(
          (info: backgroundTaskManager.ContinuousTaskInfo) =>
            info.backgroundModes.includes('dataTransfer'));
        covered = hit !== undefined;
        if (hit !== undefined) {
          BackgroundRunner.notifId = hit.notificationId;
        }
      } catch (qe) {
        covered = false;
      }
      if (covered) {
        BackgroundRunner.running = true;
        BackgroundRunner.stopRetryCount = 0;
        logInfo('后台常驻：已有合并长时任务覆盖数据传输（旁听保活在持），视为已申请');
        return;
      }
      // 申请失败必须让用户看见（之前只写日志，失败了也看不出来，后台一退就停下载）
      const msg: string = (e as Error).message;
      logWarn(`申请后台常驻任务失败: ${msg}`);
      promptAction.showToast({ message: `后台下载保活失败: ${msg}` });
    }
  }

  /**
   * Phase 7 防僵尸启动对账：进程被杀/异常退出后，系统长时任务与其实况窗
   * 通知可能残留（新进程 running=false，stop() 会直接返回、清不掉）。
   * 启动时（尚无活跃下载）查系统在持任务：含 audioPlayback 说明旁听
   * 合并任务在持，不动；只有 dataTransfer 残留则释放并撤其实况窗通知。
   * 全程 best-effort，失败静默降级不影响启动。
   */
  static async reconcileStale(context: common.Context): Promise<void> {
    await BackgroundRunner.enqueue(async (): Promise<void> => {
      await BackgroundRunner.reconcileStaleLocked(context);
    });
  }

  private static async reconcileStaleLocked(context: common.Context): Promise<void> {
    if (BackgroundRunner.running || BackgroundRunner.desired) {
      return;
    }
    try {
      const infos: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(context);
      if (infos.length === 0) {
        return;
      }
      const sniffHeld: boolean = infos.some((info: backgroundTaskManager.ContinuousTaskInfo) =>
        info.backgroundModes.includes('audioPlayback'));
      if (sniffHeld) {
        return;
      }
      const staleIds: number[] = infos
        .filter((info: backgroundTaskManager.ContinuousTaskInfo) =>
          info.backgroundModes.includes('dataTransfer'))
        .map((info: backgroundTaskManager.ContinuousTaskInfo) => info.notificationId);
      if (staleIds.length === 0) {
        return;
      }
      if (BackgroundRunner.running || BackgroundRunner.desired) {
        return;
      }
      try {
        await backgroundTaskManager.stopBackgroundRunning(context);
      } catch (e) {
        if (!(e as Error).message.includes('9800005')) {
          // 释放失败保留通知与状态，下次对账重试，不假装已清理
          logWarn(`防僵尸清理：释放残留长时任务失败（保留通知，下次对账重试）: ${(e as Error).message}`);
          return;
        }
      }
      for (const id of staleIds) {
        if (id > 0) {
          try {
            await notificationManager.cancel(id);
          } catch (e) {
            // 忽略：可能已被系统级联撤掉
          }
        }
      }
      BackgroundRunner.notifId = -1;
      logInfo(`防僵尸清理：启动对账释放 ${staleIds.length} 个残留长时任务并撤实况窗`);
    } catch (e) {
      logWarn(`防僵尸清理：启动对账失败（忽略）: ${(e as Error).message}`);
    }
  }

  /** 没有活动下载就释放常驻任务 */
  static async stop(context: common.Context): Promise<void> {
    // 先记意图：旁听合并任务在持时本函数会暂缓释放，延后释放的
    // 保活侧靠 desired 判读是降级交还还是整条停掉。
    BackgroundRunner.desired = false;
    BackgroundRunner.stopRetryCount = 0;
    await BackgroundRunner.enqueue(async (): Promise<void> => {
      await BackgroundRunner.stopLocked(context);
    });
  }

  private static async stopLocked(context: common.Context): Promise<void> {
    if (BackgroundRunner.desired || !BackgroundRunner.running) {
      return;
    }
    // r524：无 id 形式会把本应用全部长时任务一并停掉——若在持任务模式含
    // audioPlayback，说明旁听会话的合并任务正靠它保活：暂缓释放、标志保留，
    // 待会话结束由保活侧降级/释放后，下一次 stop 再收口。
    // 查询失败不盲目释放（可能误停旁听合并任务），保留状态延时重试。
    try {
      const infos: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(context);
      const sniffHeld: boolean = infos.some((info: backgroundTaskManager.ContinuousTaskInfo): boolean =>
        info.backgroundModes.includes('audioPlayback'));
      if (sniffHeld) {
        logInfo('暂缓释放后台常驻任务：旁听合并任务（audioPlayback）在持，会话结束时由保活侧处理');
        return;
      }
    } catch (qe) {
      logWarn(`查询长时任务失败，暂缓释放后台常驻任务，防止误停旁听合并任务（保留状态待重试）: ${(qe as Error).message}`);
      BackgroundRunner.scheduleStopRetry(context, BackgroundRunner.notifId);
      return;
    }
    if (BackgroundRunner.desired) {
      return;
    }
    const staleNotifId: number = BackgroundRunner.notifId;
    let released: boolean = false;
    try {
      await backgroundTaskManager.stopBackgroundRunning(context);
      released = true;
      logInfo('已释放后台常驻任务');
    } catch (e) {
      const msg: string = (e as Error).message;
      if (msg.includes('9800005')) {
        // 系统侧已无在持任务（被回收/保活侧已停），幂等视为已释放
        released = true;
        logInfo('释放后台常驻任务：系统已无在持任务（9800005），视为已释放');
      } else {
        // 停止报错再查实情：系统确认已无在持任务才视为已释放，
        // 否则保留 running/notifId 并安排重试，后续 stop 仍能释放
        try {
          const infos: backgroundTaskManager.ContinuousTaskInfo[] =
            await backgroundTaskManager.getAllContinuousTasks(context);
          if (infos.length === 0) {
            released = true;
            logInfo('释放后台常驻任务：停止报错但系统确认已无在持任务，视为已释放');
          }
        } catch (qe) {
          // 查询也失败：按未释放处理
        }
        if (!released) {
          logWarn(`释放后台常驻任务失败（保留状态待重试）: ${msg}`);
          BackgroundRunner.scheduleStopRetry(context, staleNotifId);
        }
      }
    }
    if (!released) {
      return;
    }
    BackgroundRunner.running = false;
    BackgroundRunner.notifId = -1;
    BackgroundRunner.stopRetryCount = 0;
    // 主动撤掉系统实况窗进度通知，避免停在「下载中 99%」与完成通知并存；
    // best-effort：可能已被系统随任务释放级联撤掉，cancel 幂等、失败忽略。
    if (staleNotifId > 0) {
      try {
        await notificationManager.cancel(staleNotifId);
        logInfo(`已撤销系统实况窗进度通知（id=${staleNotifId}），避免与完成通知并存`);
      } catch (e) {
        // 忽略：通知可能已被系统撤掉
      }
    }
  }
}
