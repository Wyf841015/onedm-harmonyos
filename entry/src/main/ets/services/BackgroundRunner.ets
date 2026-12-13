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
    if (BackgroundRunner.running) {
      return;
    }
    // 用户关掉“后台保活”就不申请长时任务：通知栏不会出现系统那条，
    // 代价是切后台一段时间后系统可能冻结进程（回前台会自动续传）
    if (!SettingsStore.getInstance().backgroundKeepAlive) {
      return;
    }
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
      // r575：数组形式申请才回 ContinuousTaskNotification（含通知 id），
      // 进度靠同 id 实况窗发布更新系统通知（官方口径：数据传输进度更新
      // 通知类型必须为实况窗；SlotType.LIVE_VIEW 同 id 发布即更新）。
      const notif: backgroundTaskManager.ContinuousTaskNotification =
        await backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], agent);
      BackgroundRunner.notifId = notif.notificationId;
      BackgroundRunner.running = true;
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
        logInfo('后台常驻：已有合并长时任务覆盖数据传输（旁听保活在持），视为已申请');
        return;
      }
      // 申请失败必须让用户看见（之前只写日志，失败了也看不出来，后台一退就停下载）
      const msg: string = (e as Error).message;
      logWarn(`申请后台常驻任务失败: ${msg}`);
      promptAction.showToast({ message: `后台下载保活失败: ${msg}` });
    }
  }

  /** 没有活动下载就释放常驻任务 */
  static async stop(context: common.Context): Promise<void> {
    if (!BackgroundRunner.running) {
      return;
    }
    // r524（已知边界窗口收口）：无 id 形式会把本应用全部长时任务一并停掉——
    // 若在持任务模式含 audioPlayback，说明旁听会话的合并任务正靠它保活：
    // 暂缓释放、标志保留，待会话结束由保活侧降级/释放后，下一次 stop 再收口。
    // 查询失败不拦原有释放口径。
    try {
      const infos: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(context);
      const sniffHeld: boolean = infos.some((info: backgroundTaskManager.ContinuousTaskInfo) =>
        info.backgroundModes.includes('audioPlayback'));
      if (sniffHeld) {
        logInfo('暂缓释放后台常驻任务：旁听合并任务（audioPlayback）在持，会话结束时由保活侧处理');
        return;
      }
    } catch (qe) {
      // 查询失败照旧释放
    }
    const staleNotifId: number = BackgroundRunner.notifId;
    try {
      await backgroundTaskManager.stopBackgroundRunning(context);
      logInfo('已释放后台常驻任务');
    } catch (e) {
      logWarn(`释放后台常驻任务失败: ${(e as Error).message}`);
    } finally {
      // 释放失败也把标志清掉，否则下次 start() 以为还在运行直接返回，后台就再也保不住了
      BackgroundRunner.running = false;
      BackgroundRunner.notifId = -1;
      // r711：无论 stopBackgroundRunning 成败（含旁听合并任务在持导致的 9800005
      // 「未申请」），都主动撤掉系统实况窗进度通知。否则它停在「下载中 99%」
      // 不消失，与随后发出的「下载完成」通知并存——用户看到两条矛盾通知。
      // best-effort：通知可能已被系统随任务释放级联撤掉，cancel 幂等、失败忽略。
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
}
