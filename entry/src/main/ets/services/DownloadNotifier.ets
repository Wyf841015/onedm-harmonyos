/**
 * 下载通知（原创实现）
 * 对应原 1DM 的下载通知（进度 + 完成/失败通知 + 常驻）。
 *
 * 3.1.80 起的两处关键修正：
 * - 换掉已废弃的 @ohos.notification，改用 @ohos.notificationManager，不带 slot 字段（见 publish 处注释）；
 * - 首次使用前主动检查/申请通知授权（requestEnableNotification）。之前全工程没有任何申请入口，
 *   新装设备上通知发不出来，错误还被日志吞掉，用户和开发者都看不到原因。
 */
import notificationManager from '@ohos.notificationManager';
import vibrator from '@ohos.vibrator';
import wantAgent from '@ohos.app.ability.wantAgent';
import common from '@ohos.app.ability.common';
import { SettingsStore } from './SettingsStore';
import { BackgroundRunner } from './BackgroundRunner';
import { NotificationOptOutStore, NotificationType } from './NotificationOptOutStore';
import { formatSize } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';

/** 通知 ID 段：1000 起按任务序号分 */
const NOTIFICATION_ID_BASE = 1000;

/** r920：合并等待期间暂存的进度参数 */
class PendingProgress {
  fileName: string = '';
  downloaded: number = 0;
  total: number = -1;
  speed: number = 0;
  percentOverride: number = -1;
  segmentText: string = '';
  stageText: string = '下载中';
  since: number = 0;
}

export class DownloadNotifier {
  private static instance: DownloadNotifier | null = null;
  /** 上次更新通知的时间（任务 ID → 毫秒），用于节流 */
  private lastUpdate: Map<string, number> = new Map<string, number>();
  /** r574：上次已发进度百分比，用于 ≥1% 变化提前更新 */
  private lastPercent: Map<string, number> = new Map<string, number>();
  /** 任务 ID → 通知 ID */
  private notificationIds: Map<string, number> = new Map<string, number>();
  private nextId: number = NOTIFICATION_ID_BASE;
  /** 发布代次（任务 ID → 最新发布序号）：cancel 删除代次，publish 在异步
   * 创建 WantAgent 后校验代次仍为自己才真正发布，防旧进度通知复活 */
  private publishGenerations: Map<string, number> = new Map<string, number>();
  private publishSeq: number = 0;
  /** 通知授权状态：null = 还没查过 */
  private authorized: boolean | null = null;
  /** 已经提示过“通知没授权”的用户，避免每次下载都弹 */
  private warned: boolean = false;
  /** r580：系统实况窗发布模式（0 全量/1 无模板/2 最小参数），成功后记住 */
  private liveViewMode: number = 0;
  /** r580：实况窗连续全模式失败次数与下次重试时刻（退避防刷屏） */
  private liveViewFailStreak: number = 0;
  private liveViewNextRetryAt: number = 0;
  /** r592：首次 Invalid parameter 后本会话停发实况窗进度更新（防刷屏）；
   * 长时任务保活/释放走 BackgroundRunner，不受影响。 */
  private liveViewDisabledThisSession: boolean = false;
  /** r769：实况窗已成功发布过的任务（更新失败时旧实况窗仍在，不退回自有防双条） */
  private liveViewActiveTasks: Set<string> = new Set<string>();
  /** r920：长时任务申请在途时暂存的最新进度（等系统通知 id 到手合并发布，
   * 不先发自有通知，避免与系统通用条双条并存） */
  private pendingProgress: Map<string, PendingProgress> = new Map<string, PendingProgress>();
  private pendingTimer: number = -1;
  static getInstance(): DownloadNotifier {
    if (!DownloadNotifier.instance) {
      DownloadNotifier.instance = new DownloadNotifier();
    }
    return DownloadNotifier.instance;
  }

  /**
   * 确保通知可用：没授权就向用户申请一次（系统弹窗）。
   * 在 EntryAbility 启动时调用；申请被拒也不影响下载，只是没有通知。
   */
  async ensureEnabled(context: common.UIAbilityContext): Promise<boolean> {
    try {
      let enabled: boolean = await notificationManager.isNotificationEnabled();
      if (!enabled) {
        await notificationManager.requestEnableNotification(context);
        enabled = await notificationManager.isNotificationEnabled();
      }
      this.authorized = enabled;
      if (!enabled) {
        logWarn('通知未授权：下载通知将不可用（用户可在系统设置里开启）');
      }
      return enabled;
    } catch (e) {
      this.authorized = false;
      logWarn(`检查/申请通知授权失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 下载进度通知（每秒最多更新一次） */
  async notifyProgress(taskId: string, fileName: string, downloaded: number, total: number,
    speed: number = 0, percentOverride: number = -1, segmentText: string = '',
    stageText: string = '下载中', forceUpdate: boolean = false,
    allowOwn: boolean = false): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled || !settings.showPersistentNotification) {
      return;
    }
    // r575：进度合并进系统长时任务通知（同 id 实况窗发布原地更新），
    // 通知中心只留一条；保活未开/系统通知 id 未知时才退回应用自有通知。
    // r920：长时任务已申请但系统通知 id 还没到手时暂存最新进度等合并，
    // 不先发自有通知——此前自有进度条与系统「正在运行数据传输任务」
    // 通用条双条并存约 2 秒。申请失败/超时 3 秒由 flush 退回自有。
    if (!allowOwn && BackgroundRunner.notificationId() <= 0 &&
      BackgroundRunner.isDesired()) {
      const prev: PendingProgress | undefined = this.pendingProgress.get(taskId);
      const pend: PendingProgress = new PendingProgress();
      pend.fileName = fileName;
      pend.downloaded = downloaded;
      pend.total = total;
      pend.speed = speed;
      pend.percentOverride = percentOverride;
      pend.segmentText = segmentText;
      pend.stageText = stageText;
      pend.since = prev !== undefined ? prev.since : Date.now();
      this.pendingProgress.set(taskId, pend);
      this.schedulePendingFlush();
      return;
    }
    const now: number = Date.now();
    const last: number = this.lastUpdate.get(taskId) ?? 0;
    let percent: number = percentOverride >= 0 ? Math.min(99, Math.floor(percentOverride))
      : (total > 0 ? Math.min(99, Math.floor((downloaded / total) * 100)) : -1);
    const lastPct: number = this.lastPercent.get(taskId) ?? -1;
    // 单调钳位（第二道防线，引擎 notifyBasis 是第一道）：同阶段内
    // 百分比不回退；整任务重下由引擎调 resetProgressFloor 清地板。
    // 转码阶段 lastPercent 已被完成通知清掉，从 0 起不被下载高位钉住。
    if (percent >= 0 && lastPct > percent) {
      percent = lastPct;
    }
    // 节流：1 秒一次，或百分比变化 ≥1% 且距上次 ≥500ms（r920 恢复托管前平滑口径）
    if (!forceUpdate && now - last < 1000 && !(percent - lastPct >= 1 && now - last >= 500)) {
      return;
    }
    this.lastUpdate.set(taskId, now);
    this.lastPercent.set(taskId, percent);
    const speedText: string = speed > 0 ? ` · ${formatSize(speed)}/s` : '';
    const segText: string = segmentText.length > 0 ? ` · ${segmentText}` : '';
    const text: string = percent >= 0
      ? (total > 0
        ? `${stageText} ${percent}% · ${formatSize(downloaded)}/${formatSize(total)}${segText}${speedText}`
        : `${stageText} ${percent}% · ${formatSize(downloaded)}${segText}${speedText}`)
      : `${stageText} · ${formatSize(downloaded)}${segText}${speedText}`;
    const sysId: number = BackgroundRunner.notificationId();
    if (sysId > 0) {
      const liveOk: boolean = await this.publishSystemLiveView(
        sysId, fileName, text, percent, downloaded, total);
      if (liveOk) {
        // 实况窗成功才撤自有进度通知，避免双条；cancel 清节流，撤后回填
        if (this.notificationIds.has(taskId)) {
          await this.cancel(taskId);
          this.lastUpdate.set(taskId, now);
          this.lastPercent.set(taskId, percent);
        }
        this.liveViewActiveTasks.add(taskId);
        return;
      }
      if (this.liveViewActiveTasks.has(taskId)) {
        return;
      }
      // r769：实况窗从未发成功（百分比未知/退避/被系统拒）退回自有进度通知，
      // 不再通知中心只有长时任务一条；实况窗恢复后上行撤自有防双条
    }
    await this.publish(taskId, fileName, text, true, false, 'openHome', percent);
  }

  /** r920：合并等待轮询——系统 id 到手即以最新进度合并发布；
   * 申请失败（desired 取消）或等待超 3 秒退回自有通知，不丢进度。 */
  private schedulePendingFlush(): void {
    if (this.pendingTimer >= 0) {
      return;
    }
    this.pendingTimer = setTimeout((): void => {
      this.pendingTimer = -1;
      const entries: Array<[string, PendingProgress]> =
        Array.from(this.pendingProgress.entries());
      for (const entry of entries) {
        const taskId: string = entry[0];
        const pend: PendingProgress = entry[1];
        const sysReady: boolean = BackgroundRunner.notificationId() > 0;
        const giveUp: boolean = !BackgroundRunner.isDesired() ||
          Date.now() - pend.since > 3000;
        if (sysReady || giveUp) {
          this.pendingProgress.delete(taskId);
          this.notifyProgress(taskId, pend.fileName, pend.downloaded, pend.total,
            pend.speed, pend.percentOverride, pend.segmentText, pend.stageText,
            true, giveUp && !sysReady).catch((): void => {});
        }
      }
      if (this.pendingProgress.size > 0) {
        this.schedulePendingFlush();
      }
    }, 200);
  }

  /** 整任务重下重置时清单调地板（引擎 notifyBasis 判读到进度单位变小
   * 时调）；不清 lastUpdate，节流节奏不变。 */
  resetProgressFloor(taskId: string): void {
    this.lastPercent.delete(taskId);
  }

  /** 下载完成通知 */
  async notifyComplete(taskId: string, fileName: string): Promise<void> {
    // Phase 7 防僵尸：先撤常驻进度通知再看开关——此前通知关闭/退订时
    // 直接 return，进度通知永远挂着成僵尸。清理与是否发结果通知解耦。
    this.lastUpdate.delete(taskId);
    await this.cancel(taskId);
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled) {
      return;
    }
    if (NotificationOptOutStore.getInstance().isOptedOut(NotificationType.DOWNLOAD_COMPLETE)) {
      return;
    }
    // r194：接线 playSoundOnComplete / vibrateOnComplete（原 1DM 的完成提醒）。
    // 提示音走通知槽 SERVICE_INFORMATION（LEVEL_HIGH，带系统默认提示音 + 横幅）；
    // 震动直接调 vibrator（通知槽的震动开关本版 API 改不了，只能走这个）。
    await this.publish(taskId, fileName, '下载完成', false, settings.playSoundOnComplete, 'openFile');
    if (settings.vibrateOnComplete) {
      try {
        await vibrator.startVibration({ type: 'time', duration: 200 }, { usage: 'notification' });
      } catch (e) {
        // 忽略：无振动马达或振动不可用
      }
    }
    this.notificationIds.delete(taskId);
  }

  /** r491：定时任务到点自动开始的提醒（点击进任务详情，口径同失败通知） */
  async notifyScheduledStart(taskId: string, fileName: string): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled) {
      return;
    }
    await this.publish(taskId, fileName, '定时下载已开始', false, false, 'openDetails');
    this.notificationIds.delete(taskId);
  }

  /** 下载失败通知 */
  async notifyFailed(taskId: string, fileName: string, reason: string): Promise<void> {
    // Phase 7 防僵尸：同 notifyComplete，先撤进度通知再看开关
    this.lastUpdate.delete(taskId);
    await this.cancel(taskId);
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled) {
      return;
    }
    if (NotificationOptOutStore.getInstance().isOptedOut(NotificationType.DOWNLOAD_FAILED)) {
      return;
    }
    await this.publish(taskId, fileName, `下载失败：${reason}`, false, false, 'openDetails');
    this.notificationIds.delete(taskId);
  }

  /** r574：暂停时把常驻进度通知更新为“已暂停”（非 ongoing，可划掉） */
  async notifyPaused(taskId: string, fileName: string, downloaded: number, total: number,
    percentOverride: number = -1): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled || !settings.showPersistentNotification) {
      await this.cancel(taskId);
      return;
    }
    if (!this.notificationIds.has(taskId)) {
      // r575：合并口径下进度在系统通知里；暂停后无活动任务时长时任务释放、
      // 系统通知随之撤下，不另发暂停通知（保持一条）。仍有其他任务在下时
      // 系统通知继续显示那个任务的进度。
      this.lastUpdate.delete(taskId);
      this.lastPercent.delete(taskId);
      return;
    }
    this.lastUpdate.delete(taskId);
    this.lastPercent.delete(taskId);
    const percent: number = percentOverride >= 0 ? Math.min(99, Math.floor(percentOverride))
      : (total > 0 ? Math.min(99, Math.floor((downloaded / total) * 100)) : -1);
    const text: string = percent >= 0
      ? (total > 0
        ? `已暂停 ${percent}% · ${formatSize(downloaded)}/${formatSize(total)}`
        : `已暂停 ${percent}% · ${formatSize(downloaded)}`)
      : `已暂停 · ${formatSize(downloaded)}`;
    await this.publish(taskId, fileName, text, false, false, 'openHome', percent);
  }

  /** 取消某任务的通知 */
  async cancel(taskId: string): Promise<void> {
    const id: number | undefined = this.notificationIds.get(taskId);
    // 先删发布代次：在途 publish 异步返回后校验不过，不会把已取消的通知再发出来
    this.publishGenerations.delete(taskId);
    this.pendingProgress.delete(taskId);
    this.liveViewActiveTasks.delete(taskId);
    this.notificationIds.delete(taskId);
    this.lastUpdate.delete(taskId);
    this.lastPercent.delete(taskId);
    if (id === undefined) {
      return;
    }
    try {
      await notificationManager.cancel(id);
    } catch (e) {
      // 忽略：通知可能已被系统清掉
    }
  }

  /**
   * Phase 7 防僵尸启动对账：进程被杀/异常退出后，上个进程发的 ongoing
   * 进度通知可能残留在通知中心（新进程 notificationIds 为空、按 id
   * 撤不掉）。启动时查系统活跃通知，撤掉本应用全部 ongoing 条目
   * （进度类）；完成/失败等非 ongoing 结果通知保留给用户看。
   * 失败静默降级，不影响启动与下载。
   */
  async cleanupStaleOngoing(): Promise<void> {
    try {
      const active: notificationManager.NotificationRequest[] =
        await notificationManager.getActiveNotifications();
      let removed: number = 0;
      for (const req of active) {
        if (req.isOngoing === true && req.id !== undefined && req.id > 0) {
          try {
            await notificationManager.cancel(req.id);
            removed++;
          } catch (e) {
            // 单条撤失败忽略，继续清其余
          }
        }
      }
      if (removed > 0) {
        logInfo(`防僵尸清理：启动对账撤掉 ${removed} 条残留进度通知`);
      }
    } catch (e) {
      logWarn(`防僵尸清理：查活跃通知失败（忽略）: ${(e as Error).message}`);
    }
    this.notificationIds.clear();
    this.lastUpdate.clear();
    this.lastPercent.clear();
  }

  /**
   * r575：同 id 更新系统长时任务实况窗通知（官方口径：三方不能直接建
   * 实况窗，系统代理创建后同 id 发布更新指定内容；数据传输进度更新必须
   * 为实况窗）。typeCode 8 = 数据传输场景（官方示例口径），title/text
   * 必填非空，进度条走 downloadTemplate（title/fileName/progressValue）。
   * 发布失败只留痕，下轮进度再试，不退回双条。
   */
  /** r590：百分比归一化——NaN/Infinity/负数/小数/current>total 全部钳位。
   * 总量未知/非法时返回 0（降级口径，不传越界百分比）。 */
  private static normalizePercent(percent: number, current: number, total: number): number {
    let raw: number = percent;
    if (!Number.isFinite(raw) && Number.isFinite(current) && Number.isFinite(total) && total > 0) {
      raw = (Math.max(0, current) / total) * 100;
    }
    if (!Number.isFinite(raw)) {
      return 0;
    }
    return Math.min(99, Math.max(0, Math.floor(raw)));
  }

  private async publishSystemLiveView(sysId: number, title: string, text: string,
    percent: number, currentBytes: number = -1, totalBytes: number = -1): Promise<boolean> {
    // r580：真机 Aria2 单文件任务（总量未知 percent=-1、长中文文件名）每轮
    // Invalid parameter 刷屏。参数合法化：标题/文本截断、百分比钳制、
    // 总量未知也给 progress 0（不再传 undefined 字段）；失败按模式降级
    // （全量→无模板→最小参数）逐级试，成功记住模式；全模式连续失败
    // 3 次后退避 60 秒且只记一行，不再每 2 秒刷日志。
    // r590：入参全归一化——sysId 正整数校验、percent 取整钳 [0,99]
    // （NaN 时 Math.max(0,NaN)=NaN 曾直传系统）、title/text 空兜底；
    // 首次失败打字段快照；异常全吞不外抛，与下载链路完全解耦。
    const now: number = Date.now();
    if (this.liveViewDisabledThisSession || now < this.liveViewNextRetryAt) {
      return false;
    }
    if (!Number.isFinite(sysId) || sysId <= 0 || Math.floor(sysId) !== sysId) {
      return false;
    }
    const titleOrFallback: string = title.trim().length > 0 ? title : 'OneDM';
    const textOrFallback: string = text.trim().length > 0 ? text : '下载中';
    const safeTitle: string = titleOrFallback.length > 60
      ? `${titleOrFallback.substring(0, 57)}…` : titleOrFallback;
    const safeText: string = textOrFallback.length > 120
      ? `${textOrFallback.substring(0, 117)}…` : textOrFallback;
    const pct: number = DownloadNotifier.normalizePercent(percent, currentBytes, totalBytes);
    // r592：字节进度须 total>0、current>=0 且均有限才算有效钳位；
    // 分片百分比（percentOverride）无字节总量时仍有效。
    const byteProgressValid: boolean = Number.isFinite(totalBytes) && totalBytes > 0 &&
      Number.isFinite(currentBytes) && currentBytes >= 0;
    const hasPercent: boolean = Number.isFinite(percent) && percent >= 0 &&
      (totalBytes <= 0 || byteProgressValid);
    // r592：真机三轮证据——总量未知时带 progress{100,0} 被拒（r590）、
    // 不带 progress 也被拒（r591 快照 total=-1/mode=2/title=OneDM/
    // textLen=9，title/text 均在 SDK 上限 1024/3072B 内），而百分比
    // 已知的 HLS 任务同路径全程正常。结论：typeCode 8 数据传输实况窗
    // 实际要求有效进度，百分比未知无合法 payload。此时不发布实况窗
    // 更新（系统长时任务通知本身仍在），总量一已知下轮自动恢复。
    if (!hasPercent) {
      return false;
    }
    for (let mode: number = this.liveViewMode; mode <= 2; mode++) {
      // r591：真机快照 total=-1/pct=0/mode=2 仍 Invalid parameter，而总量
      // 已知任务全程正常——总量未知时 progress{100,0,true} 本身被系统拒。
      // SDK 中 NotificationSystemLiveViewContent.progress 为可选字段
      // （notificationContent.d.ts），未知总量时整段不带 progress，
      // 只发 typeCode/title/text；已知总量保持原样。
      const liveView: notificationManager.NotificationSystemLiveViewContent = {
        typeCode: 8,
        title: mode >= 2 ? 'OneDM' : safeTitle,
        text: safeText
      };
      if (hasPercent) {
        liveView.progress = { maxValue: 100, currentValue: pct, isPercentage: true };
      }
      const request: notificationManager.NotificationRequest = {
        id: sysId,
        notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: liveView
        },
        isOngoing: true
      };
      if (mode === 0 && hasPercent) {
        request.template = {
          name: 'downloadTemplate',
          data: {
            title: safeTitle,
            fileName: safeText,
            progressValue: pct
          }
        };
      }
      try {
        await notificationManager.publish(request);
        if (mode !== this.liveViewMode) {
          logInfo(`系统长时任务通知进度已降级模式 ${mode} 发布成功`);
          this.liveViewMode = mode;
        }
        this.liveViewFailStreak = 0;
        this.liveViewNextRetryAt = 0;
        return true;
      } catch (e) {
        if (mode === 2) {
          // r590：每轮退避周期首次全模式失败打字段快照，便于定位
          // Invalid parameter 到底是哪个字段越界（只打长度不打原文）。
          if (this.liveViewFailStreak === 0) {
            logWarn(`系统长时任务通知首次失败快照: id=${sysId} current=${currentBytes} ` +
              `total=${totalBytes} pct=${pct} mode=${mode} titleLen=${safeTitle.length} ` +
              `textLen=${safeText.length} err=${(e as Error).message}`);
            // r592：payload 实际值诊断（无敏感信息），下次一锤定音
            logWarn(`系统长时任务通知失败payload: slot=LIVE_VIEW typeCode=8 ` +
              `title=${liveView.title.substring(0, 20)} text=${liveView.text} ` +
              `progress=${liveView.progress ? `${liveView.progress.currentValue}/${liveView.progress.maxValue}` : '无'} ` +
              `isOngoing=true template=${request.template ? '有' : '无'}`);
          }
          // 只有确定不可恢复的参数错误才本会话停发；临时系统故障递增
          // 失败计数并指数退避重试（60s 起、封顶 300s），不永久停发。
          this.liveViewFailStreak++;
          const backoffMs: number = Math.min(300000,
            60000 * Math.pow(2, Math.min(this.liveViewFailStreak - 1, 3)));
          this.liveViewNextRetryAt = Date.now() + backoffMs;
          const errMsg: string = (e as Error).message ?? '';
          if (/\binvalid\s+parameters?\b/i.test(errMsg)) {
            this.liveViewDisabledThisSession = true;
            logWarn(`更新系统长时任务通知进度参数无效，本会话停发进度更新（保活不受影响）: ${errMsg}`);
          } else {
            logWarn(`更新系统长时任务通知进度失败，${backoffMs / 1000}秒后重试: ${errMsg}`);
          }
        }
      }
    }
    return false;
  }

  private async publish(taskId: string, title: string, text: string, ongoing: boolean,
    playSound: boolean = false, action: string = '', progressPercent: number = -1): Promise<void> {
    const generation: number = ++this.publishSeq;
    this.publishGenerations.set(taskId, generation);
    let id: number | undefined = this.notificationIds.get(taskId);
    if (id === undefined) {
      id = this.nextId++;
      this.notificationIds.set(taskId, id);
    }
    // r194：要提示音时用 SERVICE_INFORMATION 槽（LEVEL_HIGH，系统默认提示音 + 横幅）；
    // 不用提示音时不指定槽（默认安静）。先确保该槽已创建（已存在会抛错，忽略）。
    // 注意用 notificationManager.SlotType，不要用 @ohos.notification 的 SlotType（两套枚举类型对不上，见旧注释）。
    let slotType: notificationManager.SlotType | undefined = undefined;
    if (playSound) {
      slotType = notificationManager.SlotType.SERVICE_INFORMATION;
      try {
        await notificationManager.addSlot(slotType);
      } catch (e) {
        // 忽略：槽已存在
      }
    }
    // r590：标题/正文非空兜底（系统对空串同样报 Invalid parameter）
    const safeTitle: string = title.trim().length > 0 ? title : 'OneDM';
    const safeText: string = text.trim().length > 0 ? text : '下载中';
    const request: notificationManager.NotificationRequest = {
      id: id,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: safeTitle,
          text: safeText,
          additionalText: '1DM'
        }
      },
      // r194：notificationSlotType 只在要提示音时才写（上面已按需赋值）。
      // 注意：这里用的是 notificationManager.SlotType，不要用 @ohos.notification 的
      // SlotType——两套枚举类型对不上，旧版就是在这里报
      // Type 'SlotType.SERVICE_INFORMATION' is not assignable to type 'SlotType'。
      // 不带槽时用系统默认（安静）；3.1.79 起的发布逻辑就是不带槽，能编能跑。
      isOngoing: ongoing
    };
    if (slotType !== undefined) {
      request.notificationSlotType = slotType;
    }
    // r574：官方下载进度模板（Notification Kit downloadTemplate，API 8 起；
    // SDK notificationTemplate.d.ts：name 固定 downloadTemplate，data 含
    // title/fileName/progressValue 0-100，系统渲染进度条/进度环）。
    // 总量未知（progressPercent<0）时不挂模板，只发文本。
    if (Number.isFinite(progressPercent) && progressPercent >= 0) {
      request.template = {
        name: 'downloadTemplate',
        data: {
          title: safeTitle,
          fileName: safeText,
          progressValue: DownloadNotifier.normalizePercent(progressPercent, -1, -1)
        }
      };
    }
    // r382：终态通知（完成/失败）挂 WantAgent——此前 request 完全没带 wantAgent，
    // 点通知毫无反应（用户 2026-11-26 报）。点完成通知应打开已下载文件、点失败
    // 通知应进任务详情：Want 只带 notifyAction + taskId 两个参数回 EntryAbility，
    // 由 EntryAbility 暂存、首页消费（见 EntryAbility.captureNotifyAction 与
    // HomeTab.consumePendingNotifyAction）。进度通知 action 为空，不挂，保持原样。
    // 创建失败只降级为“通知照发、点击无动作”，不能让通知本身发不出去。
    if (action.length > 0) {
      try {
        const params: Record<string, Object> = {};
        if (action !== 'openHome') {
          params['notifyAction'] = action;
          params['taskId'] = taskId;
        }
        request.wantAgent = await wantAgent.getWantAgent({
          wants: [{
            bundleName: 'com.example.onedm.lite',
            abilityName: 'EntryAbility',
            parameters: params
          }],
          operationType: wantAgent.OperationType.START_ABILITY,
          requestCode: id,
          wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
        });
      } catch (e) {
        logWarn(`创建通知 WantAgent 失败（通知照发，点击将无动作）: ${(e as Error).message}`);
      }
    }
    // 异步创建 WantAgent 期间任务可能已完成并取消通知：代次或通知 id
    // 已变说明本次发布已过期，丢弃，避免常驻通知无法撤销地复活
    if (this.publishGenerations.get(taskId) !== generation ||
      this.notificationIds.get(taskId) !== id) {
      return;
    }
    try {
      await notificationManager.publish(request);
      this.authorized = true;
    } catch (e) {
      this.authorized = false;
      logWarn(`发送下载通知失败: ${(e as Error).message}`);
      if (!this.warned) {
        this.warned = true;
        logInfo('通知发送失败通常是没有通知权限：可在系统设置 → 通知里开启本应用');
      }
    }
  }
}
