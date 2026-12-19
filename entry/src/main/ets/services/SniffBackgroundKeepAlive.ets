/**
 * r522：旁听会话的后台保活（媒体后台播放正门，华为官方 FAQ/最佳实践口径）。
 *
 * 背景：旁听靠宿主 WebView 里的播放器持续取片，应用一进后台播放器就被
 * 系统强制暂停（2026-12-05 12:57 真机：onBackground 后心跳转 paused）。
 * 官方口径：音视频退后台被暂停是因没接 AVSession + 没申请 AUDIO_PLAYBACK
 * 长时任务——正门三件套：module.json5 声明 backgroundModes audioPlayback
 * （已补）、激活的 AVSession、AUDIO_PLAYBACK 长时任务。本服务只管后两件，
 * 且只在旁听会话期间持有，会话结束（CdpPassiveSniffer.endSession 统一
 * 出口）成对释放，不长期占用。
 *
 * 要点：
 * - AVSession 实例由本类的静态字段长驻持有——官方 FAQ 明示本地变量持有
 *   会被系统回收、会话随之失效并强制暂停；
 * - 类型 video 必须显式 setBackgroundPlayMode(ENABLE_BACKGROUND_PLAY)
 *   （video 会话默认 DISENABLE，SDK 注释明示），并上报 PLAY 播放态；
 * - 长时任务同应用同时只许一条（r524 修正，r522 口径已被真机证伪）：
 *   r522 曾在 BackgroundRunner 的 DATA_TRANSFER 在持时另行申请 AUDIO_PLAYBACK，
 *   真机回 9800005「应用已申请长时任务」。r524 改单任务多模式：先
 *   getAllContinuousTasks 查在持任务，有（通常是 BackgroundRunner 的
 *   dataTransfer）就 updateBackgroundRunning 原地升级为
 *   [dataTransfer, audioPlayback]（零空窗、任务不中断）；没有才
 *   startBackgroundRunning(['dataTransfer','audioPlayback']) 新建。释放
 *   对称：升级来的任务只降级回 ['dataTransfer'] 交还 BackgroundRunner
 *   （绝不按 id 停、那会误杀普通下载的保活）；自建任务在 BackgroundRunner
 *   仍需保活时同样降级交还、无人需要时才按 id 停；
 * - 尊重设置里的「后台保活」开关（与 BackgroundRunner 同口径）：关了不申请；
 * - 全部失败只记日志降级（前台可下、后台暂停，回到 r521 行为），绝不让
 *   旁听会话本身因此失败——acquire/release 经静态串行队列执行且不抛错。
 *
 * 已知风险（留真机判读，本轮不预判）：官方未明说该套机制覆盖 WebView 内
 * 的媒体播放；播放器是静音播（旁听口径），系统对 AUDIO_PLAYBACK 的一致性
 * 检查是否认「静音的 video 会话」未知——判读靠旁听心跳：切后台/锁屏数
 * 分钟后覆盖仍涨、播放器仍 playing 即通；转 paused 即此路不通，如实记录。
 */
import common from '@ohos.app.ability.common';
import { BusinessError } from '@ohos.base';
import avSession from '@ohos.multimedia.avsession';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import wantAgent from '@ohos.app.ability.wantAgent';
import { SettingsStore } from './SettingsStore';
import { BackgroundRunner } from './BackgroundRunner';
import { logInfo, logWarn } from '../utils/Logger';

export class SniffBackgroundKeepAlive {
  /** 应用上下文（DownloadEngine.init 时绑定，与 BackgroundRunner 同一个） */
  private static context: common.Context | null = null;
  /** AVSession 实例的长驻持有（静态字段，防本地变量回收连带会话被回收） */
  private static session: avSession.AVSession | null = null;
  /** 合并长时任务 id（升级在持任务时为该任务的 id；新建时为新任务的 id） */
  private static taskId: number = -1;
  /** 合并长时任务是否已生效（升级或新建成功过，释放口径用） */
  private static taskHeld: boolean = false;
  /** true = 把在持任务（BackgroundRunner 的）原地升级了：释放只能降级、不能停；
   *  false = 本会话新建的合并任务：释放时按 BackgroundRunner 状态降级交还或按 id 停 */
  private static taskUpgraded: boolean = false;
  private static held: boolean = false;
  /** AVSession 是否已激活 / 是否完成初始化（创建失败保留引用时两者为 false，
   * 下次 acquire 先销毁未初始化的、或重新激活已初始化的，不盲目复用） */
  private static sessionActive: boolean = false;
  private static sessionReady: boolean = false;
  /** 合并任务状态未知（释放/降级失败保留）：下次 acquire 须先向系统核实再复用/重申请 */
  private static taskUncertain: boolean = false;
  /** acquire/release 串行队列：会话极速失败时 release 紧跟 acquire，两者不许交错 */
  private static tail: Promise<void> = Promise.resolve();
  /** 释放合并（grace）：会话结束后延后 20 秒才真释放 AVSession/合并
   * 长时任务；窗口内新会话 acquire 直接复用，不再创建→释放→创建
   * 与升级→降级→升级抖动。代次防旧定时器误杀新持有。 */
  private static releaseTimer: number = -1;
  private static holdGen: number = 0;
  /** 持有引用计数：多会话并发 acquire 时，最后一个 release 才真释放 */
  private static holdCount: number = 0;
  private static readonly RELEASE_GRACE_MS: number = 20000;
  private static releaseRetryCount: number = 0;
  private static readonly RELEASE_RETRY_MAX: number = 10;
  private static readonly RELEASE_RETRY_DELAY_MS: number = 15000;

  static bindContext(context: common.Context): void {
    SniffBackgroundKeepAlive.context = context;
  }

  /** 旁听会话建立成功后调（fire-and-forget，内部不抛错）。 */
  static acquire(): void {
    SniffBackgroundKeepAlive.holdCount++;
    SniffBackgroundKeepAlive.holdGen++;
    SniffBackgroundKeepAlive.releaseRetryCount = 0;
    if (SniffBackgroundKeepAlive.releaseTimer >= 0) {
      clearTimeout(SniffBackgroundKeepAlive.releaseTimer);
      SniffBackgroundKeepAlive.releaseTimer = -1;
      logInfo('后台保活：新会话在释放合并窗口内接上，复用在持 AVSession/合并长时任务');
    }
    SniffBackgroundKeepAlive.enqueue(async (): Promise<void> => {
      await SniffBackgroundKeepAlive.acquireLocked();
    });
  }

  /** 旁听会话结束时调（endSession 统一出口，fire-and-forget，内部不抛错）。
   * 引用计数归零后延后 RELEASE_GRACE_MS 真释放，窗口内新会话复用。 */
  static release(): void {
    if (SniffBackgroundKeepAlive.holdCount <= 0) {
      return;
    }
    SniffBackgroundKeepAlive.holdCount--;
    if (SniffBackgroundKeepAlive.holdCount > 0) {
      return;
    }
    const gen: number = ++SniffBackgroundKeepAlive.holdGen;
    if (SniffBackgroundKeepAlive.releaseTimer >= 0) {
      clearTimeout(SniffBackgroundKeepAlive.releaseTimer);
    }
    SniffBackgroundKeepAlive.releaseTimer = setTimeout((): void => {
      SniffBackgroundKeepAlive.releaseTimer = -1;
      if (gen !== SniffBackgroundKeepAlive.holdGen) {
        return;
      }
      SniffBackgroundKeepAlive.enqueueRelease(gen);
    }, SniffBackgroundKeepAlive.RELEASE_GRACE_MS);
  }

  private static enqueue(fn: () => Promise<void>): void {
    SniffBackgroundKeepAlive.tail = SniffBackgroundKeepAlive.tail
      .then(fn)
      .catch((e: Error) => {
        logWarn(`后台保活：队列执行异常: ${e.message}`);
      });
  }

  private static enqueueRelease(gen: number): void {
    SniffBackgroundKeepAlive.enqueue(async (): Promise<void> => {
      await SniffBackgroundKeepAlive.releaseLocked(gen);
    });
  }

  /** 释放失败延时重试（AVSession 销毁/合并任务降级或停止失败时保留状态重试） */
  private static scheduleReleaseRetry(gen: number): void {
    if (gen !== SniffBackgroundKeepAlive.holdGen ||
      SniffBackgroundKeepAlive.releaseTimer >= 0 ||
      SniffBackgroundKeepAlive.releaseRetryCount >= SniffBackgroundKeepAlive.RELEASE_RETRY_MAX) {
      return;
    }
    SniffBackgroundKeepAlive.releaseRetryCount++;
    SniffBackgroundKeepAlive.releaseTimer = setTimeout((): void => {
      SniffBackgroundKeepAlive.releaseTimer = -1;
      if (gen === SniffBackgroundKeepAlive.holdGen) {
        SniffBackgroundKeepAlive.enqueueRelease(gen);
      }
    }, SniffBackgroundKeepAlive.RELEASE_RETRY_DELAY_MS);
  }

  private static clearTaskState(): void {
    SniffBackgroundKeepAlive.taskId = -1;
    SniffBackgroundKeepAlive.taskUpgraded = false;
    SniffBackgroundKeepAlive.taskHeld = false;
    SniffBackgroundKeepAlive.taskUncertain = false;
  }

  /** 错误是否表示系统已无在持长时任务（9800005，含 code 字段与消息两种形态） */
  private static isTaskGone(e: Error): boolean {
    const code: number = (e as BusinessError).code ?? 0;
    return code === 9800005 || /(^|\D)9800005(\D|$)/.test(e.message ?? '');
  }

  private static async acquireLocked(): Promise<void> {
    if (!SettingsStore.getInstance().backgroundKeepAlive) {
      logInfo('后台保活：设置里的后台保活已关，本会话不申请（切后台会被暂停）');
      if (SniffBackgroundKeepAlive.session !== null || SniffBackgroundKeepAlive.taskHeld) {
        await SniffBackgroundKeepAlive.releaseLocked(SniffBackgroundKeepAlive.holdGen);
      }
      return;
    }
    // 两类资源都确实在持才直接复用；任一缺失/状态未知都走下面的补申请，
    // 不再因 held=true 跳过（申请全失败时 held 不置位，见函数尾）
    if (SniffBackgroundKeepAlive.held && SniffBackgroundKeepAlive.session !== null &&
      SniffBackgroundKeepAlive.sessionActive && SniffBackgroundKeepAlive.taskHeld &&
      !SniffBackgroundKeepAlive.taskUncertain) {
      return;
    }
    const ctx: common.Context | null = SniffBackgroundKeepAlive.context;
    if (!ctx) {
      logWarn('后台保活：应用上下文未绑定，跳过申请（降级为前台运行）');
      return;
    }
    // ① AVSession（video + 显式后台播放 + PLAY 态 + 激活）
    const retained: avSession.AVSession | null = SniffBackgroundKeepAlive.session;
    if (retained !== null && !SniffBackgroundKeepAlive.sessionActive) {
      if (!SniffBackgroundKeepAlive.sessionReady) {
        // 上次初始化未完成保留的引用：先销毁再重建，销毁仍失败则保留待下次
        try {
          await retained.destroy();
          SniffBackgroundKeepAlive.session = null;
          logInfo('后台保活：初始化未完成的保留 AVSession 已销毁，可重建');
        } catch (e) {
          logWarn(`后台保活：保留的未初始化 AVSession 销毁仍失败，保留引用待下次处理: ${(e as Error).message}`);
        }
      } else {
        // 已初始化但已停用（释放窗口/销毁失败保留）：重新激活复用
        try {
          await retained.setBackgroundPlayMode(avSession.BackgroundPlayMode.ENABLE_BACKGROUND_PLAY);
          await retained.setAVPlaybackState({ state: avSession.PlaybackState.PLAYBACK_STATE_PLAY });
          await retained.activate();
          SniffBackgroundKeepAlive.sessionActive = true;
          logInfo('后台保活：复用保留的 AVSession 并重新激活');
        } catch (e) {
          logWarn(`后台保活：保留的 AVSession 重新激活失败，销毁重建: ${(e as Error).message}`);
          SniffBackgroundKeepAlive.sessionActive = false;
          try {
            await retained.destroy();
            SniffBackgroundKeepAlive.session = null;
            SniffBackgroundKeepAlive.sessionReady = false;
          } catch (err) {
            SniffBackgroundKeepAlive.sessionReady = false;
            logWarn(`后台保活：保留的 AVSession 销毁仍失败，保留引用待下次处理: ${(err as Error).message}`);
          }
        }
      }
    }
    if (SniffBackgroundKeepAlive.session === null) {
      try {
        const s: avSession.AVSession = await avSession.createAVSession(ctx, 'onedm-sniff', 'video');
        SniffBackgroundKeepAlive.session = s;
        await s.setAVMetadata({ assetId: 'onedm-sniff', title: 'OneDM 后台下载' });
        await s.setBackgroundPlayMode(avSession.BackgroundPlayMode.ENABLE_BACKGROUND_PLAY);
        await s.setAVPlaybackState({ state: avSession.PlaybackState.PLAYBACK_STATE_PLAY });
        await s.activate();
        SniffBackgroundKeepAlive.sessionActive = true;
        SniffBackgroundKeepAlive.sessionReady = true;
        logInfo('后台保活：AVSession 已创建并激活（video + ENABLE_BACKGROUND_PLAY）');
      } catch (e) {
        logWarn(`后台保活：AVSession 创建/激活失败（降级，不影响会话）: ${(e as Error).message}`);
        const s: avSession.AVSession | null = SniffBackgroundKeepAlive.session;
        SniffBackgroundKeepAlive.sessionActive = false;
        SniffBackgroundKeepAlive.sessionReady = false;
        if (s) {
          try {
            await s.destroy();
            SniffBackgroundKeepAlive.session = null;
          } catch (err) {
            logWarn(`后台保活：初始化失败的 AVSession 销毁也失败，保留引用待下次处理: ${(err as Error).message}`);
          }
        }
      }
    }
    // ② 合并长时任务：与 BackgroundRunner 启停同一串行队列，避免交错
    await BackgroundRunner.runExclusive(async (): Promise<void> => {
      await SniffBackgroundKeepAlive.acquireTaskLocked(ctx);
    });
    SniffBackgroundKeepAlive.held =
      SniffBackgroundKeepAlive.session !== null || SniffBackgroundKeepAlive.taskHeld;
  }

  private static async acquireTaskLocked(ctx: common.Context): Promise<void> {
    if (SniffBackgroundKeepAlive.taskHeld && !SniffBackgroundKeepAlive.taskUncertain) {
      logInfo('后台保活：复用仍在持的合并长时任务（上次释放失败保留）');
      return;
    }
    // 合并长时任务（单任务多模式：dataTransfer + audioPlayback 一次到位）。
    // 同应用同时只许一条长时任务：在持时再 start 必撞 9800005，故先查在持
    // 任务——有就 updateBackgroundRunning 原地升级，全程零空窗；一条都没有
    // 才新建。状态未知（上次释放失败）时必须先核实系统实情再决定复用/重申请。
    try {
      let existing: backgroundTaskManager.ContinuousTaskInfo[] = [];
      let queryOk: boolean = true;
      try {
        existing = await backgroundTaskManager.getAllContinuousTasks(ctx);
      } catch (qe) {
        queryOk = false;
        logWarn(`后台保活：查询在持长时任务失败，改按 BackgroundRunner 状态判断: ${(qe as Error).message}`);
      }
      if (SniffBackgroundKeepAlive.taskUncertain) {
        if (!queryOk) {
          logWarn('后台保活：合并任务状态未知且查询失败，本会话不盲目复用（降级为前台运行，下次 acquire 再核实）');
          return;
        }
        if (existing.length === 0) {
          logInfo('后台保活：核实系统已无在持任务，清除未知状态后重新申请');
          SniffBackgroundKeepAlive.clearTaskState();
        } else if (existing.some((info: backgroundTaskManager.ContinuousTaskInfo): boolean =>
          info.backgroundModes.includes('audioPlayback'))) {
          SniffBackgroundKeepAlive.taskUncertain = false;
          logInfo('后台保活：核实合并任务仍在持（含 audioPlayback），复用');
          return;
        } else {
          logInfo('后台保活：核实在持任务已无 audioPlayback（降级其实已生效），重新升级');
        }
      }
      const hasExisting: boolean = queryOk ? existing.length > 0 : BackgroundRunner.isRunning();
      if (hasExisting) {
        const notif: backgroundTaskManager.ContinuousTaskNotification =
          await backgroundTaskManager.updateBackgroundRunning(ctx, ['dataTransfer', 'audioPlayback']);
        SniffBackgroundKeepAlive.taskId = notif.continuousTaskId === undefined
          ? (queryOk && existing.length > 0 ? existing[0].continuousTaskId : -1)
          : notif.continuousTaskId;
        SniffBackgroundKeepAlive.taskUpgraded = true;
        SniffBackgroundKeepAlive.taskHeld = true;
        SniffBackgroundKeepAlive.taskUncertain = false;
        BackgroundRunner.setNotificationId(notif.notificationId);
        logInfo(`后台保活：合并长时任务已生效（dataTransfer + audioPlayback，在持任务原地升级，任务 id=${SniffBackgroundKeepAlive.taskId}，系统通知 id=${notif.notificationId}）`);
      } else {
        const agent = await wantAgent.getWantAgent({
          wants: [{
            bundleName: ctx.applicationInfo.name,
            abilityName: 'EntryAbility'
          }],
          operationType: wantAgent.OperationType.START_ABILITY,
          requestCode: 0,
          wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
        });
        const notif: backgroundTaskManager.ContinuousTaskNotification =
          await backgroundTaskManager.startBackgroundRunning(ctx, ['dataTransfer', 'audioPlayback'], agent);
        SniffBackgroundKeepAlive.taskId =
          notif.continuousTaskId === undefined ? -1 : notif.continuousTaskId;
        SniffBackgroundKeepAlive.taskUpgraded = false;
        SniffBackgroundKeepAlive.taskHeld = true;
        SniffBackgroundKeepAlive.taskUncertain = false;
        BackgroundRunner.setNotificationId(notif.notificationId);
        logInfo(`后台保活：合并长时任务已生效（dataTransfer + audioPlayback，本会话新建，任务 id=${SniffBackgroundKeepAlive.taskId}，系统通知 id=${notif.notificationId}）`);
      }
    } catch (e) {
      logWarn(`后台保活：合并长时任务申请失败（降级，不影响会话）: ${(e as Error).message}`);
    }
  }

  /** 释放前查系统实情。查询失败返回 true（照旧走降级/停止，
   * 不因查询抖动误判无任务）；查到为空才返回 false。 */
  private static async systemTaskExists(ctx: common.Context): Promise<boolean> {
    try {
      const infos: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(ctx);
      return infos.length > 0;
    } catch (e) {
      return true;
    }
  }

  private static async releaseLocked(gen: number): Promise<void> {
    if (gen !== SniffBackgroundKeepAlive.holdGen || SniffBackgroundKeepAlive.holdCount > 0) {
      return;
    }
    const ctx: common.Context | null = SniffBackgroundKeepAlive.context;
    const s: avSession.AVSession | null = SniffBackgroundKeepAlive.session;
    if (s) {
      try {
        await s.deactivate();
      } catch (e) {
        // 已失效的会话停用失败不阻塞销毁
      }
      SniffBackgroundKeepAlive.sessionActive = false;
      try {
        await s.destroy();
        SniffBackgroundKeepAlive.session = null;
        SniffBackgroundKeepAlive.sessionReady = false;
        logInfo('后台保活：AVSession 已释放');
      } catch (e) {
        // 销毁失败保留引用与状态，延时重试，不假装已释放
        logWarn(`后台保活：AVSession 释放失败（保留引用待重试）: ${(e as Error).message}`);
        SniffBackgroundKeepAlive.scheduleReleaseRetry(gen);
      }
    }
    SniffBackgroundKeepAlive.held =
      SniffBackgroundKeepAlive.session !== null || SniffBackgroundKeepAlive.taskHeld;
    if (SniffBackgroundKeepAlive.taskHeld) {
      if (!ctx) {
        logWarn('后台保活：应用上下文未绑定，保留合并长时任务状态待重试');
        SniffBackgroundKeepAlive.scheduleReleaseRetry(gen);
      } else {
        // 与 BackgroundRunner 启停同一串行队列；队列内直接调 markStoppedLocked
        await BackgroundRunner.runExclusive(async (): Promise<void> => {
          await SniffBackgroundKeepAlive.releaseTaskLocked(ctx, gen);
        });
      }
    }
    SniffBackgroundKeepAlive.held =
      SniffBackgroundKeepAlive.session !== null || SniffBackgroundKeepAlive.taskHeld;
  }

  private static async releaseTaskLocked(ctx: common.Context, gen: number): Promise<void> {
    if (!SniffBackgroundKeepAlive.taskHeld) {
      return;
    }
    // 合并长时任务释放（与 acquire 对称）：升级来的、或普通下载仍需保活的，
    // 一律降级回 ['dataTransfer'] 交还 BackgroundRunner——按 id 停会误杀普通
    // 下载的保活；只有本会话新建且无人再需要时才按 id 停。降级/停止失败
    // 保留任务状态并延时重试，不清除 taskHeld 失去释放依据。
    if (!(await SniffBackgroundKeepAlive.systemTaskExists(ctx))) {
      logInfo('后台保活：系统已无在持长时任务（已被回收或已停），同步本地状态，不再降级/停止');
      SniffBackgroundKeepAlive.clearTaskState();
      await BackgroundRunner.markStoppedLocked(ctx);
      return;
    }
    if (BackgroundRunner.isDesired()) {
      try {
        const notif: backgroundTaskManager.ContinuousTaskNotification =
          await backgroundTaskManager.updateBackgroundRunning(ctx, ['dataTransfer']);
        BackgroundRunner.setNotificationId(notif.notificationId);
        SniffBackgroundKeepAlive.clearTaskState();
        logInfo(`后台保活：合并长时任务已降级回 dataTransfer（交还 BackgroundRunner，系统通知 id=${notif.notificationId}）`);
      } catch (e) {
        if (SniffBackgroundKeepAlive.isTaskGone(e as Error)) {
          logInfo('后台保活：降级时系统已无在持长时任务（9800005），同步本地状态并按需重申请');
          SniffBackgroundKeepAlive.clearTaskState();
          await BackgroundRunner.markStoppedLocked(ctx);
        } else {
          logWarn(`后台保活：合并长时任务降级失败（保留任务状态延时重试）: ${(e as Error).message}`);
          SniffBackgroundKeepAlive.taskUncertain = true;
          SniffBackgroundKeepAlive.scheduleReleaseRetry(gen);
        }
      }
      return;
    }
    const taskId: number = SniffBackgroundKeepAlive.taskId;
    let released: boolean = false;
    try {
      if (taskId >= 0) {
        await backgroundTaskManager.stopBackgroundRunning(ctx, taskId);
      } else {
        await backgroundTaskManager.stopBackgroundRunning(ctx);
      }
      released = true;
      logInfo('后台保活：合并长时任务已释放（无活动下载需要保活）');
    } catch (e) {
      if (SniffBackgroundKeepAlive.isTaskGone(e as Error)) {
        released = true;
        logInfo('后台保活：释放时系统已无在持长时任务（9800005），视为已释放');
      } else {
        logWarn(`后台保活：合并长时任务释放失败（保留任务状态延时重试）: ${(e as Error).message}`);
        SniffBackgroundKeepAlive.taskUncertain = true;
        SniffBackgroundKeepAlive.scheduleReleaseRetry(gen);
      }
    }
    if (released) {
      SniffBackgroundKeepAlive.clearTaskState();
      await BackgroundRunner.markStoppedLocked(ctx);
    }
  }
}
