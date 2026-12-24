/**
 * 下载引擎（原创实现）
 * 复刻原 1DM 的核心下载逻辑：多线程分段下载（Range）、断点续传、HLS 走 HlsDownloader、
 * 任务落库、进度/状态事件通知列表页。
 *
 * 关键（1DM 的做法）：新建任务时就把 Referer、Cookie、原请求头、清单正文一起存下来，
 * 下载时（清单、分片、密钥、普通分段）全部带上，认浏览器身份；建完任务立即发状态事件，
 * 列表页马上能看到；启动失败要变成“失败”并显示原因，不能无声地卡在“等待中”。
 *
 * 3.1.80 起的可靠性改动：
 * - 任务级排队：同时最多 maxParallelTasks 个任务在跑，其余排队（之前抓取 200 条链接会同时开跑）。
 * - 分段并发数读设置里的 maxThreads（之前写死 4，设置项是死的）。
 * - 每段写完前校验长度；整文件下完校验磁盘大小与 totalSize 一致，不符就判失败，
 *   不再“显示下载完成但文件是坏的”。
 * - 续传带 If-Range；远端文件变了自动重置分段重下一次。
 * - 服务器不支持 Range（分段请求返回 200）时自动降级为单次整文件下载，并给用户写明原因。
 * - 限速开启时自动缩小分段粒度，限速更平滑、暂停响应更快。
 */
import fs from '@ohos.file.fs';
import statfs from '@ohos.file.statvfs';
import http from '@ohos.net.http';
import connection from '@ohos.net.connection';
import { BusinessError } from '@ohos.base';
import { DownloadTaskInfo, ProgressEvent, SegmentInfo, SegmentStatus, TaskStatus, audioStageText, stageHlsPercent } from '../models/DownloadTask';
import { DownloadStore } from './DownloadStore';
import { HlsDownloader, ERR_HOST_BUSY } from './HlsDownloader';
import { DashDownloader } from './DashDownloader';
import { LiveRecorder, LiveRecordTask } from './LiveRecorder';
import { TempDirs } from './TempDirs';
import { isDashContentType, isMpdUrl, looksLikeMpdText } from './MpdParser';
import { SniffBackgroundKeepAlive } from './SniffBackgroundKeepAlive';
import { BrowserGateHosts } from './BrowserGateHosts';
import { SettingsStore } from './SettingsStore';
import { SpeedLimiter } from './SpeedLimiter';
import { DownloadNotifier } from './DownloadNotifier';
import { categoryOfFile, ensureDir, extOfFile, findUnsafeZipEntry, parentDirOf, uniqueDirPath, uniqueFilePath, unzipZipTo } from './FilePostProcess';
import { BackgroundRunner } from './BackgroundRunner';
import { CdpFetcher, CapturedPlaylist } from './CdpFetcher';
import { CdpPassiveSniffer } from './CdpPassiveSniffer';
import { MediaHelper } from './MediaHelper';
import { ThumbnailService } from './ThumbnailService';
import { MediaConverter } from './MediaConverter';
import promptAction from '@ohos.promptAction';
import webview from '@ohos.web.webview';
import { HttpClient, StreamResult, StreamStopDecision, ERR_RANGE_UNSUPPORTED, ERR_SHORT_READ, ERR_REMOTE_CHANGED, ERR_WEBVIEW_UNAVAILABLE, isWebViewUnavailableError, ERR_STREAM_PAUSED, ERR_STREAM_CANCELED, ERR_STREAM_RANGE_INVALID, StreamToFileOptions, FetchRangeHooks } from '../utils/HttpClient';
import { WebViewFetcher } from './WebViewFetcher';
import { guessFileName, sanitizeFileName, isM3u8ContentType, maskUrlPassword, resolveUrl, isHashLikeName, isGenericMediaName, fallbackMediaName, hostOf, originOf, formatSize } from '../utils/UrlUtils';
import { TaskMetricsStore, MetricEvent } from './TaskMetricsStore';
import { CapturedLinksStore } from './CapturedLinksStore';
import { logInfo, logWarn } from '../utils/Logger';
import { LOGIN_HINT_GENERIC, logLoginHint } from '../utils/LoginHints';
import { readFully } from '../utils/FsIo';
import { UiActivity } from '../utils/UiActivity';
import { PublicDownloadDir } from './PublicDownloadDir';
import { PikPakShare } from './PikPakShare';
import common from '@ohos.app.ability.common';
import preferences from '@ohos.data.preferences';
import util from '@ohos.util';

const MAX_RETRY = 3;
/** r432：直链任务探测到网页、且页面里一个媒体都没找到时的失败原因。
 * 原文写进任务的 errorMessage（用户在列表里直接能看到）；startTask / retryTask
 * 靠它（加内存集合）识别这类终局失败——不下载、不自动重试，重试也还是同一个网页。 */
const ERR_PAGE_NO_MEDIA: string = '这是网页，未找到可下载的媒体';
const SEGMENT_SIZE = 4 * 1024 * 1024;
const MIN_SEGMENT_SIZE = 256 * 1024;
const MAX_SEGMENTS = 16;
/** r814：PikPak 并行 Range 被拒（416/429）信号——不判任务失败，
 * runSegmented 收到后切单连接续传，单连接跑满预算再自动探多段。 */
const ERR_PIKPAK_PARALLEL_REJECTED: string = 'PIKPAK_PARALLEL_REJECTED';
/** r815：PikPak 固定偏移 416 终局判定——小步长探活/换对齐偏移/刷新
 * 直链全试过仍 416，判定服务端该文件区间损坏：明确文案、不进自动
 * 重试（此前每轮重复多段→单连接→刷新直链，耗尽 3 次才失败，
 * 2026-12-21 真机日志分段 9 固定偏移 416 实证）。手动重试不受限。 */
const ERR_PIKPAK_RANGE_DAMAGED: string =
  'PikPak 服务器该文件区间损坏（固定位置返回 416），已停止自动重试；' +
  '可稍后手动重试，或重新从分享链接添加该文件';
/** r814：PikPak 自适应状态（仅本轮运行内存态，不落库——
 * 下一个文件/下一轮运行重新先试多段）。 */
class PikPakAdaptiveState {
  /** 当前是否单连接模式 */
  single: boolean = false;
  /** 本轮已尝试的并行阶段次数（封顶后单连接跑完，不再反复被拒） */
  parallelAttempts: number = 0;
  /** 本阶段停止信号：并行被拒时叫停其它 worker（子块间停、进度已落盘），
   * 单连接预算跑满时停下来切回并行探活 */
  stopPhase: boolean = false;
  /** 本阶段是否发生过并行被拒 */
  rejected: boolean = false;
  /** 单连接阶段剩余字节预算（<=0 不限）；跑满切回并行再探 */
  budgetLeft: number = -1;
  /** 本阶段 worker 数；=1 时 416 走刷新直链路，不算并行被拒 */
  workers: number = 1;
}

/** r887：慢速下载自适应状态（原生分段路，任务id→状态，仅本轮内存）。
 * 持续慢速时逐级减 worker（多连接只增加射频/TLS/回调开销、总速不涨是
 * 发烫主因之一），降后若总速明显跌落则恢复原并发并本轮不再降（说明
 * 服务端是单连接限速、靠多连接叠速，不能为省电把速度砍掉）。 */
class SlowDownloadState {
  maxWorkers: number = 1;
  desiredWorkers: number = 1;
  backoffLevel: number = 0;
  lastSampleAt: number = 0;
  lastSampleBytes: number = 0;
  lastAdjustAt: number = 0;
  slowStreak: number = 0;
  fastStreak: number = 0;
  /** 降并发前的 worker 数/速度，降后复核用 */
  beforeWorkers: number = 0;
  beforeSpeed: number = 0;
  restoreCheckAt: number = 0;
  /** 复核证明降并发伤速度后置真，本轮不再降 */
  dropDisabled: boolean = false;

  constructor(maxWorkers: number, now: number, bytes: number) {
    this.maxWorkers = maxWorkers;
    this.desiredWorkers = maxWorkers;
    this.lastSampleAt = now;
    this.lastSampleBytes = bytes;
    // 首降最早在约 20 秒（两个 10 秒慢速窗口）后发生
    this.lastAdjustAt = now - 10000;
  }
}

/** r887：Aria2 慢速自适应一轮结果（候选循环据此分流） */
class Aria2AdaptiveResult {
  ok: boolean = false;
  cancelled: boolean = false;
  error: string = '';
  runKey: string = '';
  completedFloor: number = 0;
}

/** r815：PikPak 416 探活的一种请求形态（起点可早于卡点做重叠拉取） */
class PikPakProbeAttempt {
  start: number = 0;
  end: number = 0;
  label: string = '';

  constructor(start: number, end: number, label: string) {
    this.start = start;
    this.end = end;
    this.label = label;
  }
}

/** r814：单连接管道预取的在途子块（写当前块时下一块已在拉）。
 * 进度先缓冲、被消费时才上报，丢弃预取不虚报已下载字节。 */
class ChunkPrefetch {
  from: number = 0;
  to: number = 0;
  base: number = 0;
  received: number = 0;
  active: boolean = false;
  promise: Promise<ArrayBuffer> | null = null;
}

function newTaskId(): string {
  // r558：换 UUID——旧口径毫秒时间戳+5 位随机同毫秒连发理论可碰撞，
  // 且碰撞是静默串话（主键冲突被忽略、新任务劫持旧记录）。全树无人
  // 解析 ID 结构，新旧格式混存无碍。
  return util.generateRandomUUID(true);
}

/** 单个 worker 的错误收集（一个 worker 失败不要立刻中断其它 worker 的写盘） */
class WorkerError {
  error: Error;

  constructor(error: Error) {
    this.error = error;
  }
}

/** Phase 4：多镜像源调度器——分片按序号轮询分配到主 URL + 各镜像域名，
 * 某源连续报错 >=2 次剔除（本轮运行内），分片重试改走健康源。 */
class MirrorScheduler {
  sources: string[] = [];
  private errors: Map<string, number> = new Map<string, number>();
  private dead: Set<string> = new Set<string>();

  constructor(sources: string[]) {
    this.sources = sources;
  }

  /** 给分片选源：首选 segIndex 轮询位，死了顺延找下一个健康源；全死返回主源。 */
  pick(segIndex: number, attempt: number): string {
    const n: number = this.sources.length;
    for (let i: number = 0; i < n; i++) {
      const cand: string = this.sources[(segIndex + attempt + i) % n];
      if (!this.dead.has(cand)) {
        return cand;
      }
    }
    return this.sources[0];
  }

  recordSuccess(source: string): void {
    this.errors.delete(source);
  }

  /** 记一次失败；连续 >=2 次剔除并返回 true（调用方打日志）。 */
  recordError(source: string): boolean {
    const c: number = (this.errors.get(source) ?? 0) + 1;
    this.errors.set(source, c);
    if (c >= 2 && !this.dead.has(source)) {
      this.dead.add(source);
      return true;
    }
    return false;
  }

  aliveCount(): number {
    return this.sources.length - this.dead.size;
  }
}

/** r342：实时速度滑动窗口的采样点（emitProgress 每次落点，取近 2 秒首尾算速率） */
interface SpeedSample {
  t: number;
  bytes: number;
}

/** r672：JSON 中间页里提取的媒体条目（高度选链用） */
class JsonMediaEntry {
  url: string = '';
  height: number = 0;
  isHls: boolean = false;
}

/** r751：任务产物记录（artifactPathsJson 的元素）：路径+大小+mtime+种类，
 * 删除/孤儿清理只认指纹对得上的记录，绝不按文件名推算误删。 */
interface ArtifactRecord {
  path: string;
  size: number;
  mtime: number;
  kind: string;
}

/** r669/r671：成品落地内容分类（readLandedHtml 返回） */
interface LandedHtml {
  /** skip=不查 / media=真媒体 / html=HTML 中间页 / text=文本或 JSON /
   * gzip-small / unknown-small / error=读取失败 */
  kind: string;
  html: string;
  readFailed: boolean;
}

/** 通知进度口径结果（见 DownloadEngine.notifyBasis） */
interface NotifyBasis {
  percent: number;
  segText: string;
}

export class DownloadEngine {
  private static instance: DownloadEngine | null = null;
  private store: DownloadStore | null = null;
  /** 593修复：初始化 Promise 缓存，并发 init 共等同一轮、失败可重试 */
  private initPromise: Promise<void> | null = null;
  private context: Context | null = null;
  // r705 切网自动重连：网络监听对象 + 上一次网络句柄 id + 待执行自动重试的定时器。
  private netConn: connection.NetConnection | null = null;
  private lastNetId: number = -1;
  /** r607：uTLS 连接池清池去抖——netId 在 101/148 间反复横跳时每跳
   * 都清池，在途连接全废、EOF 连环（11:06–11:12 三跳实证）。15s 内
   * 只清一次（首次真切网照清），叫醒重试不受影响 */
  private lastPoolClearAt: number = 0;
  private retryTimers: Map<string, number> = new Map<string, number>();
  /** r786：等待重试每秒倒计时定时器（卡/详情/通知一致更新） */
  private retryCountdownTimers: Map<string, number> = new Map<string, number>();
  /** r629：自动重试 Regrab 在途任务（保活判据 + 防重入）。 */
  private autoRegrabInFlight: Set<string> = new Set<string>();
  /** r636：后处理在途任务（FFmpeg 合并/转码/移动/相册登记/去重搬移）。
   * 任务进后处理前状态已切 COMPLETED，refreshBackgroundState 只数
   * DOWNLOADING/QUEUED 时，多任务并行下另一个任务收尾触发 refresh
   * 会误判无活动、提前 stopBackgroundRunning，大文件收尾被后台冻结。 */
  private postProcessInFlight: Set<string> = new Set<string>();
  private tasks: Map<string, DownloadTaskInfo> = new Map<string, DownloadTaskInfo>();
  private running: Set<string> = new Set<string>();
  private deletingTasks: Map<string, Promise<string>> = new Map<string, Promise<string>>(); // r894 删除去重
  /** 593修复：启动占用登记（任务id→代次），首次异步等待前原子登记防并发双跑 */
  private starting: Map<string, number> = new Map<string, number>();
  private startingCounter: number = 0;
  /** 593残余(750)：入队在途锁链（去重键→链尾 Promise），同键入队串行化 */
  private pendingAddChains: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  /** 本地成品登记串行链（registerLocalCompleted 防并发重复登记） */
  private registerLocalChain: Promise<void> = Promise.resolve();
  /** 图片正本收敛按任务串行链（593修复412：最新路径不丢失） */
  private collapseChains: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  /** 任务表是否已全量载入（速度历史剪枝等依赖） */
  private tasksReady: boolean = false;
  /** 网页来源地址（任务id→来源页 URL；模型字段 webPageSourceUrl 未落地前的内存镜像） */
  private webPageSourceUrls: Map<string, string> = new Map<string, string>();
  private pauseFlags: Set<string> = new Set<string>();
  /** r584：singleShot 流式下载在途请求注册表（任务id → HttpRequest）。
   * pauseTask/cancelTask 置位后立即从这里取请求当场 off+destroy 秒断，
   * 不等下一块数据/readTimeout。请求结束由 streamToFile 的 finally 注销。 */
  private activeStreamRequests: Map<string, http.HttpRequest> = new Map<string, http.HttpRequest>();
  /** r882：分段在途请求登记（任务id → 请求集，多 worker 一对多）。
   * 此前 fetchRange 请求未登记，暂停/切网只能等子块 readTimeout（真机暂停收尾 117 秒）。 */
  private activeSegmentRequests: Map<string, Set<http.HttpRequest>> =
    new Map<string, Set<http.HttpRequest>>();
  /** r882：切网打断代次（任务id → 代次），pullChunks 据此识别切网打断、不计失败立即重拉。 */
  private netInterruptEpoch: Map<string, number> = new Map<string, number>();
  private cancelFlags: Set<string> = new Set<string>();
  /** r392：暂停收尾（worker 未退出）期间用户点了继续——先记意图，worker 在
   * startTask 的 finally 真正退出后重新拉起；暂停/取消/删除都会清掉它 */
  private resumeRequested: Set<string> = new Set<string>();
  /** r432：“网页无媒体”终局失败的任务 id（内存集合；落库的 errorMessage 是跨重启的同一标记） */
  private pageNoMediaTasks: Set<string> = new Set<string>();
  /** r925：抖音观测首包已落日志的任务（每任务一行） */
  private traceFirstByteLogged: Set<string> = new Set<string>();
  /** r669：HTML 中间页真链已重试过的任务（只重试一轮防循环） */
  private htmlLandingRetried: Set<string> = new Set<string>();
  /** r580：入队去重命中已完成任务时记下，紧随的 startTask 跳过一次
   * （调用方建完照例 startTask，不能把已完成文件重下） */
  private dedupeSkipStart: Set<string> = new Set<string>();
  // r465：直链 Aria2 下载的运行代次取消键（任务id → “任务id#代次”），与
  // HlsDownloader.runKeys 同款：tryAria2DirectVideo 每轮开跑先换新键登记，
  // pauseTask/cancelTask/deleteTask 按当前键调 bridge.cancelDownload 掐断
  // 在途直链下载（此前直链没传 cancelKey，点暂停只是界面翻状态、后台照下
  // 到底）。条目不主动删——键带代次全局唯一，残留条目指向的键永远不会再
  // 有下载登记，无运行在跑时按它取消也只是 native 侧空操作（同 HLS 口径）。
  private directRunKeys: Map<string, string> = new Map<string, string>();
  private directRunCounter: number = 0;
  /** r521：宿主占用等待的代次（任务id → 已连续等待次数）。兼作退避计数与
   * 延后重跑定时器的防伪令牌：等待期间用户暂停/手动开始/任务真失败都会
   * 让代次失效（删除或递增），定时器到点先对代次再重跑，防复活错任务。
   * 任务真正跑完一轮（runOnce 正常返回）或落真失败时清零。 */
  private hostBusyWaits: Map<string, number> = new Map<string, number>();
  /** r491：定时开始检查的定时器（init 后常驻，30 秒一轮）与防重入标记。
   * Batch 优化第一轮：本表是全 App 唯一常驻调度表——Scheduler 的
   * 定时下载检查（原独立 60 秒表）改为注册进来、每隔一拍执行，
   * 两套定时语义与粒度（30s/60s）不变，后台常驻唤醒减半。 */
  private scheduleTimer: number = -1;
  private scheduleChecking: boolean = false;
  private scheduleTickCount: number = 0;
  private externalSchedulePollers: Array<() => void> = [];
  /** 定时到期执行期间用户取消定时的请求集（checkScheduledTasks 复核用） */
  private scheduleClearRequested: Set<string> = new Set<string>();
  /** moveTask 在途集（防并发移动同一任务） */
  private moveInFlight: Set<string> = new Set<string>();
  /** 存量迁移/去重对账在途标记（防重入） */
  private dedupeLegacyRunning: boolean = false;
  private progressListeners: Array<(e: ProgressEvent) => void> = [];
  private statusListeners: Array<(task: DownloadTaskInfo) => void> = [];
  private removeListeners: Array<(taskId: string) => void> = [];
  private lastEmitTime: Map<string, number> = new Map<string, number>();
  /** r564：进度节流的尾随发送定时器（任务 id → timer）——500ms 窗口
   * 内被节流掉的逐片到达进度不再直接丢弃，窗口到期补发一次最新值，
   * 界面逐片涨、不等下一批写盘事件才跳 */
  private pendingEmitTimers: Map<string, number> = new Map<string, number>();
  private lastEmitBytes: Map<string, number> = new Map<string, number>();
  /** r630：恢复态置位时的已下载字节基线（任务 id → 字节）。重拉进入
   * DOWNLOADING 后字节真实越过基线 = 已正常拉取，恢复态立即退出；
   * 整任务重下字节先回落时基线跟随回落，重新增长即退出。 */
  private recoveryBaselineBytes: Map<string, number> = new Map<string, number>();
  /** 通知进度单调地板（任务 id → 已发最高百分比）：暂存/接管口径切换、
   * 字节重锚都不得让通知百分比回退；进度单位（到手片数/已下字节）真正
   * 变小（整任务重下/清单变更重置）时才清地板，见 notifyBasis。 */
  private notifyPctFloor: Map<string, number> = new Map<string, number>();
  /** 上次通知口径的进度单位（HLS=到手片数、直链=已下字节），重置判读用 */
  private notifyUnitsSeen: Map<string, number> = new Map<string, number>();
  /** 通知口径已切到「到手片数」的任务（切换日志每任务只打一行） */
  private notifyBasisLogged: Set<string> = new Set<string>();
  /** r617：上次通知所处音轨阶段（''/audio/merge），阶段切换清单调地板用 */
  private notifyStageSeen: Map<string, string> = new Map<string, string>();
  /** r342：速度滑动窗口采样（{时刻, 已下载字节}）——与下方速度历史是两套数据：
   * 窗口采样只为算实时速率，历史存的是算好的速率值本身 */
  private speedSamples: Map<string, Array<SpeedSample>> = new Map<string, Array<SpeedSample>>();
  /** r342：速度历史（详情页图表用，单位 B/s、旧→新）：下载中逐 emit 记录、
   * 超 240 条抽稀；完成/失败保留、任务删除才清。内存是运行时数据源，
   * filesDir/speed-history.json 是持久镜像（完成/失败/暂停/删除时及下载中
   * 每 20 次 emit 落盘），重启后 init 时载入并剪掉任务已不存在的条目 */
  private speedHistory: Map<string, number[]> = new Map<string, number[]>();
  /** r342：速度历史是否已从 JSON 载入（只载一次） */
  private speedHistoryLoaded: boolean = false;
  /** r342：每任务 emit 计数（速度历史下载中落盘节流用） */
  private speedHistoryEmitCounts: Map<string, number> = new Map<string, number>();
  /** 593修复(626)：速度历史共享防抖落盘（全局脏标记+定时器合并写入） */
  private speedHistoryLastFlushTime: number = 0;
  private speedHistoryFlushTimer: number = -1;
  private speedHistoryFlushIntervalMs: number = 5000;
  /** r381：速度历史区间平均的锚点（{时刻, 已下载字节}）——历史每点记自上一个
   * 记录点以来的平均速度，锚点即上一个记录点；暂停/完成/失败与删除时清 */
  private speedHistoryAnchors: Map<string, SpeedSample> = new Map<string, SpeedSample>();
  /** 正在跑的任务数（排队上限用） */
  private activeCount: number = 0;
  /** 593残余(2068)：已取得槽位真正在传输的任务（带宽配额只统计这些，
   * 不含 running 里尚未取得槽位的排队任务） */
  private slotHolders: Set<string> = new Set<string>();
  /** 等空位的任务唤醒函数 */
  private waiters: Array<() => void> = [];
  /** 正在自动转码的任务 id（防重复触发） */
  private autoTranscoding: Set<string> = new Set<string>();
  /** 走过 WebView 兜底的任务 id（和 HLS 一致）：原生被 CDN 按指纹拦过一次后，
   * 后续分段默认直接走 WebView，不再浪费时间原生重试。 */
  private webViewPreferredTasks: Set<string> = new Set<string>();
  /** r814：PikPak 自适应多段/单连接状态（任务id→状态，runSegmented 入口重置） */
  private pikpakModes: Map<string, PikPakAdaptiveState> = new Map<string, PikPakAdaptiveState>();
  /** r887：慢速自适应降连接状态（原生分段路，任务id→状态） */
  private slowModes: Map<string, SlowDownloadState> = new Map<string, SlowDownloadState>();
  /** r816：PikPak 全局串行闸——同时只跑 1 个 PikPak 任务（其余排队），
   * 防多任务×多 worker 并行 Range 互打触发限流/整批超时（2026-12-21
   * 真机三任务同跑 12 连接、60% 处 416/超时实证）。空串=闸空闲。 */
  private pikpakActiveTaskId: string = '';
  /** r751：YouTube 合并代次守卫（任务id→代次），超时后旧合并不得提交 */
  private youtubeMergeGuards: Map<string, number> = new Map<string, number>();
  // r247：Aria2 桥接模块缓存（动态 import，.so 缺失/加载失败时为 null，不抛错）。
  private static aria2Bridge: typeof import('./Aria2Bridge') | null | undefined = undefined;

  static getInstance(): DownloadEngine {
    if (!DownloadEngine.instance) {
      DownloadEngine.instance = new DownloadEngine();
    }
    return DownloadEngine.instance;
  }

  /** 初始化：加载数据库里的任务，未完成的统一置为已暂停。
   * 593修复(254)：并发 init 共等同一 Promise；失败清缓存允许重试，
   * 不再提前设置 store 让并发调用误以为已就绪。 */
  async init(context: Context): Promise<void> {
    if (this.initPromise !== null) {
      return this.initPromise;
    }
    const p: Promise<void> = this.initInner(context);
    this.initPromise = p;
    try {
      await p;
    } catch (e) {
      if (this.initPromise === p) {
        this.initPromise = null;
        this.store = null;
        this.tasksReady = false;
      }
      throw e as Error;
    }
  }

  private async initInner(context: Context): Promise<void> {
    this.context = context;
    // r522：旁听后台保活（AVSession + AUDIO_PLAYBACK 长时任务）需要应用
    // 上下文——与 BackgroundRunner 共用引擎这一个，在此一并绑定给保活服务
    SniffBackgroundKeepAlive.bindContext(context);
    // r539：全局「浏览器门」host 标记存储同处初始化（落盘在 filesDir，
    // 与 speed-history 同口径；HlsDownloader 与抓取侧共用）
    BrowserGateHosts.init(context);
    // r631：临时文件根目录注入（filesDir/download-temp/<类型>/<taskId>）
    TempDirs.init(context.filesDir, context.cacheDir);
    this.store = DownloadStore.getInstance();
    await this.store.init(context);
    // r705：切网自动重连——注册系统网络监听。Wi-Fi↔流量切换时 netLost→netAvailable，
    // 网络恢复立即叫醒「等待退避重试」的任务，别干等 60~900s 的 403 长间隔。
    this.setupNetworkListener();
    // 列表不读清单正文（省内存），HLS 任务启动前再按 id 补读
    const tasks: DownloadTaskInfo[] = await this.store.getAllTasks(false);
    // r751：分段一次性全量载入（getAllSegments），不再逐任务查询
    const allSegments: Map<string, SegmentInfo[]> = await this.store.getAllSegments();
    const pendingUpdates: Promise<void>[] = [];
    for (const task of tasks) {
      if (task.webPageSourceUrl.length > 0) {
        this.webPageSourceUrls.set(task.id, task.webPageSourceUrl);
      }
      if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.QUEUED) {
        // 上次是被关掉应用打断的（不是用户点的暂停）：打上标记，供“启动自动续传”判断。
        // 用户主动暂停的任务库里本来就是 PAUSED，走不到这里，所以下次启动不会被偷偷续上。
        task.interruptedByRestart = true;
        if (task.url.startsWith('youtube-sabr://')) {
          // r758：录制会话随进程消失，残留卡标失败可重试重录，不进普通续传
          task.status = TaskStatus.FAILED;
          task.errorMessage = '录制中断（应用重启），点重试重新录制';
        } else {
          task.status = TaskStatus.PAUSED;
          task.errorMessage = '';
        }
        pendingUpdates.push(this.store.updateTask(task));
      }
      if (!task.isM3u8) {
        task.segments = allSegments.get(task.id) ?? [];
        if (task.status === TaskStatus.COMPLETED) {
          // 已完成的任务：已下载就是总量。别用分段的和——降级单次拉取后库里还留着 downloaded=0
          // 的旧分段，用它会把 35.7 MB 盖回 0 B，列表就显示“已完成却 0 B”、进度条也是空的。
          if (task.totalSize > 0) {
            task.downloadedSize = task.totalSize;
          }
        } else {
          // 未完成：已下载字节以分段记录为准，避免库里的总数与分段累计漂移
          let sum = 0;
          for (const seg of task.segments) {
            sum += seg.downloaded;
          }
          if (task.segments.length > 0) {
            task.downloadedSize = sum;
          }
        }
      }
      this.tasks.set(task.id, task);
    }
    await Promise.all(pendingUpdates);
    this.tasksReady = true;
    // Phase 7 防僵尸启动对账：此刻无活跃下载（中断任务已置暂停），
    // 清上个进程残留的长时任务/实况窗/ongoing 进度通知；随后定时/
    // 自动续传拉起的任务会重新申请，不受影响。fire-and-forget。
    BackgroundRunner.reconcileStale(context).catch(() => {});
    DownloadNotifier.getInstance().cleanupStaleOngoing().catch(() => {});
    // r342：任务表就位后载入持久化的速度历史（详情页图表用），顺带剪掉任务已不存在的条目
    this.ensureSpeedHistoryLoaded();
    // r631：启动清扫已完成/已取消任务的临时残留（含历史版本平铺在
    // 目标目录的 .hls_*_<taskId>*）；暂停/失败待重试的不动（续传要用）
    for (const task of tasks) {
      if (task.status === TaskStatus.COMPLETED || task.status === TaskStatus.CANCELED) {
        TempDirs.cleanupTaskTemp(task, '启动清扫');
      }
    }
    // r640：僵尸临时目录清扫（强杀/删除遗留的无主 download-temp 子目录）。
    // 延后后台跑不阻塞启动；执行时刻现取任务表+在跑集合，期间新建/
    // 已拉起下载的任务目录绝不误伤。
    setTimeout(() => {
      const known: Set<string> = new Set<string>(this.tasks.keys());
      for (const id of this.running) {
        known.add(id);
      }
      // r942：清扫改异步分片，fire-and-forget 不阻塞启动
      TempDirs.sweepOrphanTempDirs(known).catch(() => {});
    }, 3000);
    logInfo(`DownloadEngine 初始化完成，载入 ${tasks.length} 个任务`);
    // r491：定时开始——启动先补跑一轮已到期的（应用没运行时错过的），再挂
    // 30 秒轮询；检查方法内部先清标记再启动，每个任务只会被补跑一次
    this.checkScheduledTasks();
    // r892：无定时任务不常驻 30 秒唤醒（此前活动任务=0 也全天轮询）
    this.syncScheduleTimer();
  }

  /** 注册外部定时检查（Scheduler 定时下载用）：随本表每 60 秒跑一轮。
   * 同一函数重复注册只留一份；注销传同一函数引用。 */
  registerSchedulePoller(poller: () => void): void {
    if (!this.externalSchedulePollers.includes(poller)) {
      this.externalSchedulePollers.push(poller);
    }
    this.syncScheduleTimer();
  }

  unregisterSchedulePoller(poller: () => void): void {
    this.externalSchedulePollers =
      this.externalSchedulePollers.filter((p) => p !== poller);
    this.syncScheduleTimer();
  }

  /** r892：调度表按需启停——有定时开始任务或外部定时检查才转，
   * 都没有就停表，消除无任务时每 30 秒后台唤醒。 */
  private syncScheduleTimer(): void {
    let needed: boolean = this.externalSchedulePollers.length > 0;
    if (!needed) {
      for (const task of this.tasks.values()) {
        if (task.scheduledAt > 0) { needed = true; break; }
      }
    }
    if (needed && this.scheduleTimer < 0) {
      this.scheduleTimer = setInterval(() => {
        this.checkScheduledTasks();
        this.scheduleTickCount++;
        if (this.scheduleTickCount % 2 === 0) {
          for (const poller of this.externalSchedulePollers.slice()) {
            poller();
          }
        }
        this.syncScheduleTimer();
      }, 30000);
    } else if (!needed && this.scheduleTimer >= 0) {
      clearInterval(this.scheduleTimer);
      this.scheduleTimer = -1;
    }
  }

  /** 任务列表（返回副本：页面拿到的对象不能反写引擎状态） */
  getAllTasks(): DownloadTaskInfo[] {
    const list: DownloadTaskInfo[] = Array.from(this.tasks.values());
    list.sort((a: DownloadTaskInfo, b: DownloadTaskInfo) => b.createdAt - a.createdAt);
    return list.map((t: DownloadTaskInfo) => t.clone());
  }

  getTask(taskId: string): DownloadTaskInfo | undefined {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    return task ? task.clone() : undefined;
  }

  /** r342：速度历史副本（B/s、旧→新），详情页速度图播种用；无记录返回空数组 */
  getSpeedHistory(taskId: string): number[] {
    this.ensureSpeedHistoryLoaded();
    const history: number[] | undefined = this.speedHistory.get(taskId);
    return history ? history.slice() : [];
  }

  addProgressListener(fn: (e: ProgressEvent) => void): void {
    this.progressListeners.push(fn);
  }

  removeProgressListener(fn: (e: ProgressEvent) => void): void {
    this.progressListeners = this.progressListeners.filter((f) => f !== fn);
  }

  addStatusListener(fn: (task: DownloadTaskInfo) => void): void {
    this.statusListeners.push(fn);
  }

  removeStatusListener(fn: (task: DownloadTaskInfo) => void): void {
    this.statusListeners = this.statusListeners.filter((f) => f !== fn);
  }

  addRemoveListener(fn: (taskId: string) => void): void {
    this.removeListeners.push(fn);
  }

  removeRemoveListener(fn: (taskId: string) => void): void {
    this.removeListeners = this.removeListeners.filter((f) => f !== fn);
  }

  /** 通知页面：这个任务已被删掉，从列表里拿掉 */
  private emitRemoved(taskId: string): void {
    // r751：文件列表脏标记递增，文件页据此刷新
    AppStorage.setOrCreate<number>('filesDirtyTick',
      (AppStorage.get<number>('filesDirtyTick') ?? 0) + 1);
    for (const fn of this.removeListeners) {
      fn(taskId);
    }
  }

  /** r342：速度历史 JSON 路径（filesDir 下，与 MediaHelper 的 gallery-copies.json 同口径） */
  private speedHistoryPath(): string {
    return this.context ? `${this.context.filesDir}/speed-history.json` : '';
  }

  /** r342：懒载速度历史（只读一次）：文件缺失/解析失败一律按空处理；
   * 载入时剪掉任务已不存在的条目，避免陈年垃圾越积越多 */
  private ensureSpeedHistoryLoaded(): void {
    if (this.speedHistoryLoaded || !this.tasksReady) {
      // 任务表未就绪时不载入（剪枝会误删全部条目），就绪后再懒载
      return;
    }
    this.speedHistoryLoaded = true;
    const path: string = this.speedHistoryPath();
    if (path.length === 0) {
      return;
    }
    try {
      const stat: fs.Stat = fs.statSync(path);
      if (stat.size <= 0) {
        return;
      }
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        fs.readSync(file.fd, buf, { offset: 0, length: stat.size });
        const text: string = new util.TextDecoder().decodeToString(new Uint8Array(buf));
        const obj: Record<string, number[]> = JSON.parse(text) as Record<string, number[]>;
        for (const id of Object.keys(obj)) {
          if (!this.tasks.has(id)) {
            continue;
          }
          const raw: number[] = obj[id];
          if (!Array.isArray(raw)) {
            continue;
          }
          const clean: number[] = [];
          for (const v of raw) {
            if (typeof v === 'number' && Number.isFinite(v) && v >= 0) {
              clean.push(v);
            }
          }
          if (clean.length > 0) {
            this.speedHistory.set(id, clean.slice(0, 240));
          }
        }
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      // 文件不存在或已损坏：空表重来（与 MediaHelper 映射同口径）
      this.speedHistory.clear();
    }
  }

  /** 593修复(626)：速度历史共享防抖落盘——多任务并发只合并成一次写，
   * 间隔内重复请求挂一个定时器到期补写，不再每任务全量同步写盘。 */
  private flushSpeedHistory(): void {
    const now: number = Date.now();
    const elapsed: number = now - this.speedHistoryLastFlushTime;
    if (elapsed >= this.speedHistoryFlushIntervalMs) {
      this.writeSpeedHistoryNow();
      return;
    }
    if (this.speedHistoryFlushTimer >= 0) {
      return;
    }
    this.speedHistoryFlushTimer = setTimeout((): void => {
      this.speedHistoryFlushTimer = -1;
      this.writeSpeedHistoryNow();
    }, this.speedHistoryFlushIntervalMs - elapsed);
  }

  /** 速度历史整表落盘：先写临时文件再 rename 原子替换，失败只记一行 */
  private writeSpeedHistoryNow(): void {
    this.ensureSpeedHistoryLoaded();
    if (!this.speedHistoryLoaded) {
      return;
    }
    const path: string = this.speedHistoryPath();
    if (path.length === 0) {
      return;
    }
    this.speedHistoryLastFlushTime = Date.now();
    const tmpPath: string = `${path}.tmp`;
    try {
      const obj: Record<string, number[]> = {};
      this.speedHistory.forEach((arr: number[], id: string): void => {
        obj[id] = arr;
      });
      const file: fs.File = fs.openSync(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(obj));
      } finally {
        fs.closeSync(file);
      }
      fs.renameSync(tmpPath, path);
    } catch (e) {
      try {
        fs.unlinkSync(tmpPath);
      } catch (err) {
        // 临时文件不在就算了
      }
      logWarn(`速度历史落盘失败: ${(e as Error).message}`);
    }
  }

  /**
   * 通知进度口径（统一入口，emitProgress/暂停通知共用）。
   * HLS：一律按「到手片数 ÷ 总片数」——到手 = max(顺序写盘前缀
   * hlsDoneSegments, HlsDownloader 显示到手集 segmentProgress.done)，
   * 含暂存（spool）与直拉接管已落盘但被缺口挡在写盘点之后的片。
   * 旧口径只用写盘前缀：2026-12-14 真机第 217 片挂起后写盘点冻结，
   * 接管已下 700→900 片、通知仍停 217/1994≈11%。totalSize 对 HLS
   * 是未知/残留值，不再让它否决分片百分比（旧口径 totalSize>0 时
   * 退回字节比，与分片口径冲突）。
   * 直链：字节比。两者都过单调地板：百分比只涨不跌，进度单位真正
   * 变小（整任务重下）才重置地板并打日志。
   */
  private notifyBasis(task: DownloadTaskInfo): NotifyBasis {
    let percent: number = -1;
    let segText: string = '';
    // units=-1 表示口径未明（HLS 总片数未解析），不参与重置判读，
    // 免得字节单位与片数单位切换时误判重下。
    let units: number = task.isM3u8 ? -1 : task.downloadedSize;
    if (task.isM3u8) {
      const prog = HlsDownloader.getInstance().getSegmentProgress(task.id);
      const totalSegs: number = prog && prog.total > 0 ? prog.total : task.hlsTotalSegments;
      if (totalSegs > 0) {
        const arrived: number = prog ? prog.done : 0;
        const doneSegs: number = Math.min(totalSegs,
          Math.max(task.hlsDoneSegments, arrived));
        units = doneSegs;
        // r617：阶段直显百分比与卡面同口径（视频段视频%、音轨段音轨%、
        // 合并 99）；segText 换阶段文案，不再停「100/100 片」
        percent = Math.floor(stageHlsPercent(task, (doneSegs / totalSegs) * 100));
        const stageText: string = audioStageText(task);
        segText = stageText.length > 0 ? stageText : `${doneSegs}/${totalSegs} 片`;
        if (task.parkedWaiting) {
          segText += ' · 等待补片';
        }
        if (arrived > task.hlsDoneSegments && !this.notifyBasisLogged.has(task.id)) {
          this.notifyBasisLogged.add(task.id);
          logInfo(`通知进度口径：任务 ${task.id} 写盘前缀 ${task.hlsDoneSegments} 片被缺口挡住，` +
            `改按到手片数 ${doneSegs}/${totalSegs}（含暂存/接管已落盘片）发通知进度`);
        }
      }
    } else if (task.totalSize > 0) {
      percent = Math.floor((task.downloadedSize / task.totalSize) * 100);
    }
    // r617：阶段切换（视频→音轨→合并）百分比口径换基数，单调地板与
    // 通知侧钳位同步清，否则视频段 100 的地板会把音轨段钉死在 100
    const prevStage: string = this.notifyStageSeen.get(task.id) ?? '';
    if (task.audioStage !== prevStage) {
      this.notifyStageSeen.set(task.id, task.audioStage);
      this.notifyPctFloor.delete(task.id);
      DownloadNotifier.getInstance().resetProgressFloor(task.id);
    }
    const prevUnits: number | undefined = this.notifyUnitsSeen.get(task.id);
    if (units >= 0 && prevUnits !== undefined && units < prevUnits) {
      // 进度单位变小 = 整任务重下/重置：地板作废，通知侧同步清，
      // 否则单调钳位会把新一轮进度长期钉在旧高位。
      this.notifyPctFloor.delete(task.id);
      this.notifyBasisLogged.delete(task.id);
      DownloadNotifier.getInstance().resetProgressFloor(task.id);
      logInfo(`通知进度口径：任务 ${task.id} 进度单位 ${prevUnits}→${units}（重下重置），单调地板已清`);
    }
    if (units >= 0) {
      this.notifyUnitsSeen.set(task.id, units);
    }
    if (percent >= 0) {
      const floor: number = this.notifyPctFloor.get(task.id) ?? -1;
      if (percent < floor) {
        percent = floor;
      } else {
        this.notifyPctFloor.set(task.id, percent);
      }
    }
    return { percent: percent, segText: segText };
  }

  private emitProgress(task: DownloadTaskInfo, force: boolean, forceNotify: boolean = false): void {
    // 已删的任务不再发进度
    if (!this.tasks.has(task.id)) {
      return;
    }
    // r925：抖音观测首包（已下字节首次 >0 落一行，纯日志）
    if (task.traceId.length > 0 && task.downloadedSize > 0 &&
      !this.traceFirstByteLogged.has(task.id)) {
      this.traceFirstByteLogged.add(task.id);
      logInfo(`[r925] douyin trace=${task.traceId} stage=first-bytes task=${task.id} ` +
        `downloaded=${task.downloadedSize} total=${task.totalSize} segments=${task.segments.length}`);
    }
    // r630：恢复态退出——此前恢复文案只在收尾（完成/暂停/失败）清，
    // Regrab 刷新成功进入正常分片下载后卡面仍粘着「正在重新拉取」
    // （r627 有意保留作恢复轮标识，用户实机否决）。字节越过置位基线
    // 即证明新清单/新一轮已真实拉取，当场清恢复态并刷状态；退避/
    // Regrab 嗅探期 status 非 DOWNLOADING 或字节未动，不受影响。
    if (task.recoveryText.length > 0 && task.status === TaskStatus.DOWNLOADING) {
      const baseline: number | undefined = this.recoveryBaselineBytes.get(task.id);
      if (baseline === undefined || task.downloadedSize < baseline) {
        // 无基线（直写置位漏记）或整任务重下字节回落：基线锚到当前点
        this.recoveryBaselineBytes.set(task.id, task.downloadedSize);
      } else if (task.downloadedSize > baseline) {
        task.recoveryText = '';
        this.recoveryBaselineBytes.delete(task.id);
        logInfo(`恢复态退出：已进入正常下载，清除正在重新拉取: ${task.fileName}`);
        this.emitStatus(task);
      }
    } else if (task.recoveryText.length === 0) {
      this.recoveryBaselineBytes.delete(task.id);
    }
    const now: number = Date.now();
    const lastTime: number = this.lastEmitTime.get(task.id) ?? 0;
    // 500ms 一次（r4 曾提到 1 秒：列表每刷新一次都要重算整屏进度条/文字，
    // 多任务同时下载时高频重绘占 CPU；但用户反馈 1 秒看着不实时，改回 500ms）。
    // r887：已进入慢速降连接模式时放宽到 2 秒——慢速下进度变化本就小，
    // 高频重绘/通知只增发热；恢复并发后自动回到 500ms。
    const slowState: SlowDownloadState | undefined = this.slowModes.get(task.id);
    // r920：后台进度 1 秒一刷（恢复托管前通知平滑口径；r888 的 5 秒
    // 让通知中心进度成段跳变 0%→15%→39%）。列表重绘仍由前台门控，
    // 1 秒事件只喂通知与速度采样。
    const emitIntervalMs: number = !UiActivity.isForeground() ? 1000 :
      (slowState !== undefined &&
      slowState.desiredWorkers < slowState.maxWorkers ? 2000 : 500);
    if (!force && now - lastTime < emitIntervalMs) {
      // r564：尾随补发——节流窗口内只挂一个定时器，到期以最新
      // downloadedSize 补发（emitProgress 读的是 task 活对象）
      if (!this.pendingEmitTimers.has(task.id)) {
        const timer: number = setTimeout((): void => {
          this.pendingEmitTimers.delete(task.id);
          this.emitProgress(task, false);
        }, emitIntervalMs - (now - lastTime));
        this.pendingEmitTimers.set(task.id, timer);
      }
      return;
    }
    const pendingTimer: number | undefined = this.pendingEmitTimers.get(task.id);
    if (pendingTimer !== undefined) {
      clearTimeout(pendingTimer);
      this.pendingEmitTimers.delete(task.id);
    }
    // r342：速度改滑动窗口——旧口径按上次 emit 以来的增量算，500ms 窗口太短，
    // 数字在 0 与尖峰之间跳（用户：「速度要实时的」）。改成每次 emit 落一个
    // {时刻, 已下载字节} 采样、只留近 2 秒，速度取窗口首尾的均值：平稳且实时。
    // 窗口跨度 <300ms 时样本不够，保持上次速度（首个样本时为 0）。
    if (task.status === TaskStatus.DOWNLOADING) {
      let samples: Array<SpeedSample> = this.speedSamples.get(task.id) ?? [];
      const prevSample: SpeedSample | undefined =
        samples.length > 0 ? samples[samples.length - 1] : undefined;
      if (prevSample !== undefined && task.downloadedSize < prevSample.bytes) {
        // 进度被重置（HLS 重新开始等）：旧采样作废，从当前点重新采样
        samples = [];
      }
      samples.push({ t: now, bytes: task.downloadedSize });
      while (samples.length > 0 && now - samples[0].t > 2000) {
        samples.shift();
      }
      this.speedSamples.set(task.id, samples);
      const oldest: SpeedSample = samples[0];
      const span: number = now - oldest.t;
      if (span >= 300) {
        const delta: number = task.downloadedSize - oldest.bytes;
        task.speed = delta > 0 ? Math.floor(delta * 1000 / span) : 0;
      }
      // 速度历史（详情页图表，与窗口采样是两套数据）。r342 原记采样瞬间的
      // 滑动窗口速度；r381 改记区间平均：每点是自上一个记录点（锚点）以来的
      // 平均速度（字节增量÷时间，锚点间隔至少 1 秒）——HLS 分片是攒批写盘的，
      // 瞬间值大多为 0、夹几个尖峰，拼不成整条曲线；区间平均把空窗摊平，
      // 整段下载连成一条连续曲线。首个记录点（无锚点）仍记当时的窗口速度。
      // 超 240 条抽稀（隔条保留），曲线始终覆盖整个下载过程；完成/失败不清，
      // 任务删除才清（见 deleteTask）。落盘节流：每 20 次 emit 写一次 JSON，
      // 完成/失败/暂停另有 emitStatus 的落点（见彼处）。
      let history: number[] = this.speedHistory.get(task.id) ?? [];
      const anchor: SpeedSample | undefined = this.speedHistoryAnchors.get(task.id);
      if (anchor === undefined || task.downloadedSize < anchor.bytes) {
        // 无锚点或进度被重置：以当前点为锚，第一点记当时的窗口速度
        this.speedHistoryAnchors.set(task.id, { t: now, bytes: task.downloadedSize });
        history.push(task.speed);
      } else if (now - anchor.t >= 1000) {
        history.push(Math.floor((task.downloadedSize - anchor.bytes) * 1000 / (now - anchor.t)));
        this.speedHistoryAnchors.set(task.id, { t: now, bytes: task.downloadedSize });
      }
      if (history.length > 240) {
        const halved: number[] = [];
        for (let i = 0; i < history.length; i += 2) {
          halved.push(history[i]);
        }
        history = halved;
      }
      this.speedHistory.set(task.id, history);
      const emitCount: number = (this.speedHistoryEmitCounts.get(task.id) ?? 0) + 1;
      if (emitCount >= 20) {
        this.speedHistoryEmitCounts.set(task.id, 0);
        this.flushSpeedHistory();
      } else {
        this.speedHistoryEmitCounts.set(task.id, emitCount);
      }
    } else {
      // 非下载中：清窗口采样（暂停/完成/失败后重下不带旧窗口）；历史保留给图表。
      // r381：同时清历史锚点，续传时重新起锚，不把暂停间隙算进区间平均
      this.speedSamples.delete(task.id);
      this.speedHistoryAnchors.delete(task.id);
    }
    this.lastEmitTime.set(task.id, now);
    this.lastEmitBytes.set(task.id, task.downloadedSize);
    const event: ProgressEvent = new ProgressEvent(
      task.id, task.downloadedSize, task.totalSize, task.speed, task.status);
    for (const fn of this.progressListeners) {
      fn(event);
    }
    // 下载进度通知（Notifier 内 2 秒/≥1% 节流；源头本函数 500ms 节流）
    if (task.status === TaskStatus.DOWNLOADING) {
      const basis: NotifyBasis = this.notifyBasis(task);
      const stageLabel: string = audioStageText(task);
      DownloadNotifier.getInstance().notifyProgress(
        task.id, task.fileName, task.downloadedSize,
        task.isM3u8 ? -1 : task.totalSize, task.speed,
        basis.percent, basis.segText,
        stageLabel.length > 0 ? stageLabel : '下载中', forceNotify).catch(() => {
        // 通知失败不影响下载
      });
    }
  }

  private emitStatus(task: DownloadTaskInfo): void {
    // 已删的任务不再发状态（否则正在跑的循环收尾时会把删掉的任务又推回列表）
    if (!this.tasks.has(task.id)) {
      return;
    }
    // r342：速度历史落盘点——完成/失败/暂停时整表刷进 JSON（下载中另有
    // emitProgress 每 20 次 emit 的节流落盘），重启后详情页仍能画出速度曲线
    if (task.status === TaskStatus.COMPLETED || task.status === TaskStatus.FAILED ||
      task.status === TaskStatus.PAUSED) {
      this.flushSpeedHistory();
    }
    if (task.status === TaskStatus.COMPLETED) {
      AppStorage.setOrCreate<number>('filesDirtyTick',
        (AppStorage.get<number>('filesDirtyTick') ?? 0) + 1);
    }
    for (const fn of this.statusListeners) {
      fn(task.clone());
    }
  }

  /**
   * r615：登记一个「外部已生成好的本地文件」为已完成下载任务——SABR 年龄门视频
   * 由 WebView 边播边录、端侧合成 mp4 后走这里入库，让用户在下载列表看到成品。
   * 不走 addTask/startTask（那些是针对在线 URL 的下载流程），直接构造 COMPLETED 任务
   * 写库 + 加入内存 map + 发状态通知。重复调用（同一 url）返回既有任务，幂等。
   */
  async registerLocalCompleted(url: string, fileName: string, filePath: string,
    size: number): Promise<DownloadTaskInfo> {
    // r751：串行链登记，防并发同 url 重复建任务
    const run: Promise<DownloadTaskInfo> = this.registerLocalChain.then(
      (): Promise<DownloadTaskInfo> => this.registerLocalCompletedInner(url, fileName, filePath, size));
    this.registerLocalChain = run.then((): void => {}, (): void => {});
    return run;
  }

  private async registerLocalCompletedInner(url: string, fileName: string,
    filePath: string, size: number): Promise<DownloadTaskInfo> {
    if (!this.store) {
      throw new Error('DownloadEngine 未初始化');
    }
    const key: string = DownloadEngine.normalizedUrlKey(url);
    if (key.length > 0) {
      for (const existing of this.tasks.values()) {
        if (DownloadEngine.normalizedUrlKey(existing.url) === key &&
          existing.status === TaskStatus.COMPLETED) {
          logInfo(`本地成品任务已存在，跳过重复登记: ${existing.fileName}`);
          return existing;
        }
      }
      // r751：部分录制（FAILED 且同路径）已登记过则幂等返回
      for (const existing of this.tasks.values()) {
        if (DownloadEngine.normalizedUrlKey(existing.url) === key &&
          existing.status === TaskStatus.FAILED && existing.filePath === filePath) {
          logInfo(`部分录制任务已存在，跳过重复登记: ${existing.fileName}`);
          return existing;
        }
      }
    }
    // r751：以磁盘实际文件为准校验（存在/普通文件/非空），传入 size 只作参考
    let actualSize: number = 0;
    try {
      const stat: fs.Stat = fs.statSync(filePath);
      if (!stat.isFile() || stat.size <= 0) {
        throw new Error(`本地成品文件不存在、非普通文件或文件为空: ${filePath}`);
      }
      actualSize = stat.size;
    } catch (e) {
      if ((e as Error).message.startsWith('本地成品文件不存在')) {
        throw e as Error;
      }
      throw new Error(`本地成品文件不存在、非普通文件或文件为空: ${filePath}`);
    }
    const partial: boolean = size > 0 && actualSize < size;
    const task: DownloadTaskInfo = new DownloadTaskInfo();
    task.id = newTaskId();
    task.url = url;
    task.fileName = fileName;
    task.filePath = filePath;
    task.totalSize = size > 0 ? size : actualSize;
    task.downloadedSize = actualSize;
    task.createdAt = Date.now();
    if (partial) {
      // 未录完：登记为失败任务保留部分文件，用户可见可重试/删除
      task.status = TaskStatus.FAILED;
      task.errorMessage = '未录完，已保存部分录制';
    } else {
      task.status = TaskStatus.COMPLETED;
      task.errorMessage = '';
      task.downloadedSize = task.totalSize;
    }
    DownloadEngine.recordArtifact(task, filePath, 'primary');
    await this.store.insertTask(task);
    this.tasks.set(task.id, task);
    this.emitStatus(task);
    if (partial) {
      logWarn(`部分录制已登记为失败任务: ${fileName} (${actualSize}B) 传入大小=${size}B path=${filePath}`);
    } else {
      logInfo(`本地成品已登记为完成任务: ${fileName} (${actualSize}B) 传入大小=${size}B path=${filePath}`);
    }
    return task;
  }

  /**
   * r758：外部录制任务（YouTube SABR 边播边录）——录制开始即建 DOWNLOADING
   * 任务卡，进度由录制宿主推送，完成/失败在此收尾。url 沿用
   * youtube-sabr://<watchUrl> 前缀标识，重试分流靠它识别。
   */
  async startExternalTask(url: string, fileName: string, totalSize: number = -1): Promise<string> {
    if (!this.store) {
      throw new Error('DownloadEngine 未初始化');
    }
    const task: DownloadTaskInfo = new DownloadTaskInfo();
    task.id = newTaskId();
    task.url = url;
    task.fileName = fileName;
    task.filePath = '';
    task.totalSize = totalSize > 0 ? totalSize : -1;
    task.downloadedSize = 0;
    task.status = TaskStatus.DOWNLOADING;
    task.createdAt = Date.now();
    task.errorMessage = '';
    await this.store.insertTask(task);
    this.tasks.set(task.id, task);
    this.emitStatus(task);
    logInfo(`外部录制任务已建: ${fileName} id=${task.id}`);
    return task.id;
  }

  /** r758：外部录制进度推送（终态/已删忽略；速度走 emitProgress 窗口） */
  updateExternalProgress(taskId: string, downloaded: number, total: number): void {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || task.status !== TaskStatus.DOWNLOADING) {
      return;
    }
    task.downloadedSize = Math.max(0, downloaded);
    // r767：总大小只在未设时填一次，之后固定不漂移
    if (total > 0 && task.totalSize <= 0) {
      task.totalSize = total;
    }
    if (task.totalSize > 0) {
      task.downloadedSize = Math.min(task.downloadedSize, task.totalSize);
    }
    this.emitProgress(task, false);
  }

  /** r758：外部任务当前状态（-1=不存在/已删），录制宿主感知取消/暂停 */
  externalTaskStatus(taskId: string): number {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    return task ? task.status : -1;
  }

  /** r758：外部录制完成收尾（修正真实大小/路径；已取消则不复活） */
  async completeExternalTask(taskId: string, fileName: string, filePath: string,
    size: number, partial: boolean): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || task.status === TaskStatus.CANCELED ||
      task.status === TaskStatus.COMPLETED || task.status === TaskStatus.FAILED) {
      return;
    }
    task.fileName = fileName;
    task.filePath = filePath;
    task.totalSize = size;
    task.downloadedSize = size;
    task.speed = 0;
    if (partial) {
      task.status = TaskStatus.FAILED;
      task.errorMessage = '未录完，已保存部分录制';
    } else {
      task.status = TaskStatus.COMPLETED;
      task.errorMessage = '';
    }
    DownloadEngine.recordArtifact(task, filePath, 'primary');
    await this.persistTask(task);
    this.emitStatus(task);
    logInfo(`外部录制任务收尾 status=${task.status} ${fileName} (${size}B)`);
    // r769：外部录制补完成/失败通知（此前只有普通下载有）
    if (partial) {
      DownloadNotifier.getInstance().notifyFailed(taskId, fileName, '未录完，已保存部分录制')
        .catch((e: Error): void => { logWarn(`外部录制失败通知异常: ${e.message}`); });
    } else {
      DownloadNotifier.getInstance().notifyComplete(taskId, fileName)
        .catch((e: Error): void => { logWarn(`外部录制完成通知异常: ${e.message}`); });
    }
  }

  /** r758：外部录制失败收尾（已取消/已完成不覆盖） */
  async failExternalTask(taskId: string, message: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || task.status === TaskStatus.CANCELED ||
      task.status === TaskStatus.COMPLETED) {
      return;
    }
    task.status = TaskStatus.FAILED;
    task.errorMessage = message;
    task.speed = 0;
    await this.persistTask(task);
    this.emitStatus(task);
    logWarn(`外部录制任务失败: ${task.fileName} ${message}`);
    DownloadNotifier.getInstance().notifyFailed(taskId, task.fileName, message)
      .catch((e: Error): void => { logWarn(`外部录制失败通知异常: ${e.message}`); });
  }

  /**
   * 新建下载任务：探测后写入数据库，不自动开始。
   *
   * HLS 判定不能只看地址后缀：嗅探层（r81 起）已经按清单正文 / Content-Type 认无后缀的流地址，
   * 这里如果又退回只看 `.m3u8` 后缀，嗅探到的无后缀正片就会被当普通文件处理——
   * probe 拿到的是清单本身那几百字节，最后“下载完成”的其实是一个内容是 #EXTM3U 的 .ts 文件。
   * 所以这里按 后缀 / 清单正文 / Content-Type / 调用方显式标记 四者取或。
   */
  async addTask(url: string, fileName?: string, referer?: string, cookies?: string,
    additionalHeaders?: string, playlistText?: string, isHls?: boolean,
    contentType?: string, uiContext?: common.UIAbilityContext,
    audioUrl?: string, qualityKey?: string, qualityBandwidth?: number,
    qualityHeight?: number, knownTotalSize?: number): Promise<DownloadTaskInfo> {
    if (!this.store || !this.context) {
      throw new Error('DownloadEngine 未初始化');
    }
    // r591：粘贴链接常带首尾空白，先 trim（内部空格不动，防破坏签名）
    url = url.trim();
    // r592：入队前 URL 校验——scheme 必须 http/https（ftp 为既有功能保留），
    // 内部含空白即畸形：明确报错、不入队、不触发重试。
    const lowerForCheck: string = url.toLowerCase();
    const schemeOk: boolean = lowerForCheck.startsWith('http://') ||
      lowerForCheck.startsWith('https://') || lowerForCheck.startsWith('ftp://');
    const hasWhitespace: boolean = /[\s]/.test(url);
    const hostMissing: boolean = schemeOk && hostOf(url).length === 0;
    if (!schemeOk || hasWhitespace || hostMissing) {
      const reason: string = hasWhitespace
        ? '链接格式不正确：地址中间不能有空格，请检查后重新粘贴'
        : (hostMissing ? '链接格式不正确：地址缺少主机名，请检查后重新粘贴'
          : '链接格式不正确：只支持 http:// 或 https:// 开头的地址');
      logWarn(`URL 校验拒绝入队: ${reason}`);
      throw new Error(reason);
    }
    // 593残余(750)：首次异步等待前按去重键登记在途锁，同键入队串行化，
    // 并发添加相同链接不再重复建任务；锁在 finally 统一释放。
    const dedupeKey: string = DownloadEngine.normalizedUrlKey(url);
    const dedupeFp: string = DownloadEngine.playlistFingerprint(playlistText, url);
    const lockKeys: string[] = [];
    if (dedupeKey.length > 0) {
      lockKeys.push(`url:${dedupeKey}`);
    }
    if (dedupeFp.length > 0) {
      lockKeys.push(`fp:${dedupeFp}`);
    }
    const release: () => void = await this.acquireAddLocks(lockKeys);
    try {
      return await this.addTaskLocked(url, fileName, referer, cookies,
        additionalHeaders, playlistText, isHls, contentType, uiContext,
        audioUrl, qualityKey, qualityBandwidth, qualityHeight,
        dedupeKey, dedupeFp, knownTotalSize);
    } finally {
      release();
    }
  }

  /** 入队锁：多键按序串行获取（排序防死锁），返回统一释放函数 */
  private async acquireAddLocks(keys: string[]): Promise<() => void> {
    const sorted: string[] = keys.slice().sort();
    const releases: Array<() => void> = [];
    for (const key of sorted) {
      if (releases.length > 0 && sorted.indexOf(key) !== sorted.lastIndexOf(key)) {
        continue;
      }
      const prev: Promise<void> = this.pendingAddChains.get(key) ?? Promise.resolve();
      let releaseOne: () => void = (): void => {};
      const mine: Promise<void> = new Promise<void>((resolve: () => void): void => {
        releaseOne = resolve;
      });
      const chain: Promise<void> = prev.then((): Promise<void> => mine);
      this.pendingAddChains.set(key, chain);
      await prev;
      releases.push((): void => {
        releaseOne();
        if (this.pendingAddChains.get(key) === chain) {
          this.pendingAddChains.delete(key);
        }
      });
    }
    return (): void => {
      for (const r of releases) {
        r();
      }
    };
  }

  private async addTaskLocked(url: string, fileName?: string, referer?: string,
    cookies?: string, additionalHeaders?: string, playlistText?: string,
    isHls?: boolean, contentType?: string, uiContext?: common.UIAbilityContext,
    audioUrl?: string, qualityKey?: string, qualityBandwidth?: number,
    qualityHeight?: number, dedupeKey: string = '',
    dedupeFp: string = '', knownTotalSize?: number): Promise<DownloadTaskInfo> {
    if (!this.store || !this.context) {
      throw new Error('DownloadEngine 未初始化');
    }
    // r580：入队去重（引擎层统一口径，此前只有分享解析派发有去重，抓取
    // 入队没有——真机同文件建了三个任务）。去重键规范化：scheme://host/path
    // 去签名 query/fragment（签名参数每轮变化，全串比对拦不住）。同键任务
    // 进行中/排队/暂停/已完成 → 返回既有任务不新建；失败/取消允许重建。
    if (dedupeKey.length > 0 || dedupeFp.length > 0) {
      for (const existing of this.tasks.values()) {
        if (existing.status === TaskStatus.FAILED ||
          existing.status === TaskStatus.CANCELED) {
          continue;
        }
        // r751：既有 HLS 任务正文未载入时补读再算指纹，防重启后去重失效
        if (dedupeFp.length > 0 && existing.isM3u8 && !existing.playlistLoaded &&
          this.store) {
          try {
            const full: DownloadTaskInfo | null = await this.store.getTaskById(existing.id);
            const live: DownloadTaskInfo | undefined = this.tasks.get(existing.id);
            if (full && live) {
              live.playlistText = full.playlistText;
              live.playlistLoaded = true;
            }
          } catch (e) {
            logWarn(`入队去重补读清单正文失败: ${(e as Error).message}`);
          }
        }
        // r711：同址 URL（r580）或同清单正文（r711）任一命中即判重复；
        // 网页来源页同址也算（真链已换、来源页未变）。
        const sourceUrl: string = this.webPageSourceUrls.get(existing.id) ?? existing.webPageSourceUrl;
        const sameUrl: boolean = dedupeKey.length > 0 &&
          (DownloadEngine.normalizedUrlKey(existing.url) === dedupeKey ||
            (sourceUrl.length > 0 &&
              DownloadEngine.normalizedUrlKey(sourceUrl) === dedupeKey));
        const sameList: boolean = dedupeFp.length > 0 &&
          DownloadEngine.playlistFingerprint(existing.playlistText, existing.url) === dedupeFp;
        // 不同画质/分离音频是用户主动选择，不误去重
        const wantHeight: number = Math.max(0, qualityHeight ?? 0);
        const diffQuality: boolean =
          ((qualityKey ?? '').trim().length > 0 && existing.qualityKey.length > 0 &&
            existing.qualityKey !== (qualityKey ?? '').trim()) ||
          (wantHeight > 0 && existing.qualityHeight > 0 &&
            existing.qualityHeight !== wantHeight) ||
          ((audioUrl ?? '').length > 0) !== (existing.audioUrl.length > 0);
        if (diffQuality) {
          continue;
        }
        if (sameUrl || sameList) {
          logInfo(`入队去重：同址/同清单任务已存在（${existing.fileName}，状态=${existing.status}，${
            sameList ? '清单指纹' : '同址'}），跳过新建`);
          if (existing.status === TaskStatus.COMPLETED) {
            this.dedupeSkipStart.add(existing.id);
          }
          return existing;
        }
      }
    }
    // r171：每次新下载都新取一次公共目录 URI（DOWNLOAD 模式临时授权不能跨多次写复用，
    // r170 的会话内复用正好撞上这一点；新取是静默的、无弹窗）。
    // r167 的沙箱保底仍在：确立失败就先存应用专属目录，完成后点“导出”可移到
    // 系统下载目录。公共目录一旦确立，新下载自动走公共目录。
    if (uiContext) {
      await PublicDownloadDir.ensurePublicDirPath(uiContext);
    }
    if (PublicDownloadDir.resolveDir().length === 0) {
      logWarn('系统下载目录未确立，下载先存应用专属目录，完成后点“导出”可移到系统下载目录');
    }
    const suffixM3u8: boolean = url.split('?')[0].toLowerCase().endsWith('.m3u8');
    const bodyM3u8: boolean = (playlistText ?? '').trim().startsWith('#EXTM3U');
    const typeM3u8: boolean = isM3u8ContentType(contentType ?? '');
    const nameM3u8: boolean = (fileName ?? '').toLowerCase().endsWith('.m3u8');
    const isM3u8: boolean = isHls === true || suffixM3u8 || bodyM3u8 || typeM3u8 || nameM3u8;
    // r587：DASH 判定同口径——后缀 / Content-Type / 清单正文三者取或
    const isMpd: boolean = !isM3u8 && (isMpdUrl(url) || isDashContentType(contentType ?? '') ||
      looksLikeMpdText(playlistText ?? ''));
    const task: DownloadTaskInfo = new DownloadTaskInfo();
    task.id = newTaskId();
    task.url = url;
    task.createdAt = Date.now();
    task.isM3u8 = isM3u8;
    task.isMpd = isMpd;
    task.status = TaskStatus.QUEUED;
    task.referer = referer ?? '';
    task.cookies = cookies ?? '';
    task.additionalHeaders = additionalHeaders ?? '';
    // r598：YouTube 分离流的音频地址，随任务落库；完成后引擎拉音频合并
    task.audioUrl = audioUrl ?? '';
    task.qualityKey = (qualityKey ?? '').trim();
    task.qualityBandwidth = Math.max(0, qualityBandwidth ?? 0);
    task.qualityHeight = Math.max(0, qualityHeight ?? 0);
    task.playlistText = playlistText ?? '';
    task.playlistLoaded = task.playlistText.length > 0;
    task.fileName = sanitizeFileName(fileName ?? guessFileName(url));
    if (isMpd) {
      let dashName: string = task.fileName.replace(/\.mpd$/i, '.mp4');
      if (!dashName.toLowerCase().endsWith('.mp4')) {
        dashName = `${dashName}.mp4`;
      }
      task.fileName = sanitizeFileName(dashName);
    }
    if (isM3u8) {
      // fMP4 流（嗅探到的清单里有 #EXT-X-MAP）：成品是 MP4，直接叫 .mp4；
      // 清单还没拉到的，在 HlsDownloader 开始下载、认出 fMP4 后再改名。
      const targetExt: string = (playlistText ?? '').includes('#EXT-X-MAP') ? '.mp4' : '.ts';
      let hidName: string = task.fileName.replace(/\.m3u8$/i, targetExt);
      const lowerName: string = hidName.toLowerCase();
      if (!lowerName.endsWith('.ts') && !lowerName.endsWith('.mp4')) {
        // 无后缀的流地址（嗅探出来的正片）：不补后缀，文件管理器和播放器都认不出类型
        hidName = `${hidName}${targetExt}`;
      }
      task.fileName = sanitizeFileName(hidName);
    }
    // 同名文件唯一化：两条任务写同一个路径会并发写坏，删其中一个还会把另一个的文件删掉
    // r185 M-41：保持文件夹结构时把链接传进去，按链接路径建子文件夹
    task.filePath = this.uniquePathFor(task.fileName, task.id, task.url);
    const slash: number = task.filePath.lastIndexOf('/');
    if (slash >= 0) {
      task.fileName = task.filePath.substring(slash + 1);
    }
    // 乐观建卡：探测是网络等待（真机约1秒起、限流时更久），任务先入内存
    // 列表并落库、立即通知 UI 显示「正在创建…」，探测结果随后回填更新；
    // 点开始下载后任务卡即时出现，不再等探测完才冒出来。
    task.recoveryText = '正在创建…';
    this.tasks.set(task.id, task);
    this.emitStatus(task);
    try {
      await this.store.insertTask(task);
    } catch (e) {
      this.tasks.delete(task.id);
      this.pageNoMediaTasks.delete(task.id);
      this.webPageSourceUrls.delete(task.id);
      throw e as Error;
    }
    // 非 HLS：先探测大小、Range 支持与版本标识，再切分段
    // r340：FTP 例外——探测是 HTTP 语义（HEAD/Range），FTP 应答码（350/226）会被
    // 误读成 HTTP 状态，FTP 任务直接跳过探测：totalSize 留 -1、segments 留空，
    // 下载时走 Aria2 的 FTP 客户端（runOnce 的 aria2 尝试已放开到 ftp://）。
    if (isMpd) {
      logInfo('DASH 任务跳过 HTTP 探测，下载时解析 MPD');
    } else if (!isM3u8 && DownloadEngine.isGoogleVideoUrl(url)) {
      // r753：googlevideo 对 HEAD/整段 GET 常 403，探测只会白撞并把任务
      // 打成无大小单流。大小取候选透传的 contentLength，其次直链 clen，
      // 直接切 Range 分段（每段 ≤4MB，yt-dlp 同款分块口径）原生拉取。
      const known: number = Math.max(0, knownTotalSize ?? 0);
      const clen: number = DownloadEngine.googleVideoClen(url);
      // r787：clen 是直链精确总长，优先于候选透传（估算 known 不得
      // 覆盖精确值切错 Range 分段）；known 仅 clen 缺失时兜底。
      task.totalSize = clen > 0 ? clen : known;
      if (task.totalSize <= 0) {
        // r787：无 clen 无精确 known（估算已在派发层拦截）时 Range
        // 探测取 Content-Range 真实总长再切段，探不到保持未知单流，
        // 绝不拿估算值切段（估小缺尾/估大 416）。
        try {
          const probe = await HttpClient.probe(url,
            HttpClient.buildDownloadHeaders(task.referer, task.cookies,
              task.additionalHeaders, task.url));
          if (probe.totalSize > 0) {
            task.totalSize = probe.totalSize;
          }
        } catch (e) {
          logWarn(`YouTube 直链 Range 探测大小失败，按未知大小处理: ${(e as Error).message}`);
        }
      }
      if (task.totalSize > 0) {
        task.segments = DownloadEngine.splitSegments(task.totalSize);
      }
      logInfo(`YouTube 直链跳过探测 totalSize=${task.totalSize} ` +
        `segments=${task.segments.length} known=${known} clen=${clen}: ${task.fileName}`);
    } else if (!isM3u8 && url.toLowerCase().startsWith('ftp://')) {
      logInfo('FTP 任务跳过 HTTP 探测');
    } else if (!isM3u8) {
      try {
        const probe = await HttpClient.probe(url,
          HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, task.url));
        if ((probe.contentType ?? '').toLowerCase().includes('text/html') &&
          DownloadEngine.hasDirectMediaSuffix(url)) {
          // r668：媒体直链后缀命中但探测返回 HTML（CDN 挑战/防盗链页）——
          // 绕过网页嗅探，按直链下载，下载链自带 403 自愈/WebView 兜底。
          logInfo('r668：媒体直链后缀命中，探测返回 HTML，绕过网页嗅探，按直链下载');
          task.totalSize = -1;
        } else if ((probe.contentType ?? '').toLowerCase().includes('text/html')) {
          // r432：探测确认是网页——先嗅探页面里的媒体换成下载目标；
          // 一个都没有判终局失败；正文拉取失败保留任务待重试不判终局。
          const swapped: string = await this.resolveWebPageTask(task, url);
          if (swapped === 'fetch-failed') {
            logWarn('网页正文拉取失败，任务保留待重试，不判终局失败');
            task.status = TaskStatus.QUEUED;
            task.totalSize = -1;
          } else if (swapped !== 'ok') {
            task.status = TaskStatus.FAILED;
            task.errorMessage = ERR_PAGE_NO_MEDIA;
            this.pageNoMediaTasks.add(task.id);
          } else if (!task.isM3u8) {
            // 换成了普通媒体地址：按新地址再探测一次大小/Range/版本标识（口径与普通任务一致）
            const mediaProbe = await HttpClient.probe(task.url,
              HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, task.url));
            task.totalSize = mediaProbe.totalSize;
            task.etag = mediaProbe.etag;
            task.lastModified = mediaProbe.lastModified;
            if (mediaProbe.acceptRanges && mediaProbe.totalSize > DownloadEngine.segmentSize()) {
              task.segments = DownloadEngine.splitSegments(mediaProbe.totalSize);
            }
          }
        } else {
          task.totalSize = probe.totalSize;
          task.etag = probe.etag;
          task.lastModified = probe.lastModified;
          if (probe.statusCode === 429) {
            // 探测限流是可恢复等待，不是创建失败：QUEUED+等待原因，
            // startTask 冷却门到点自动继续，不闪报错
            task.recoveryText = `等待重试（429限流，${probe.retryAfterSec}秒后自动继续）`;
            logWarn(`创建任务探测遇 429，进入等待重试（不报错）: ${task.fileName}`);
          }
          if (probe.acceptRanges && probe.totalSize > DownloadEngine.segmentSize()) {
            task.segments = DownloadEngine.splitSegments(probe.totalSize);
          }
        }
      } catch (e) {
        logWarn(`探测失败，按单次拉取处理: ${(e as Error).message}`);
        task.totalSize = -1;
      }
      // r787：引擎探测无大小（失败/429/挑战页）但候选已带实测/精确
      // 大小（弹窗回填写回、解析 contentLength）时以 known 兜底
      // totalSize，任务卡总大小与候选显示一致；地址已被网页嗅探
      // 换掉时 known 对应旧文件，不兜底。估算 known 派发层已拦截。
      const knownFallback: number = Math.max(0, knownTotalSize ?? 0);
      if (task.totalSize <= 0 && knownFallback > 0 && task.url === url &&
        task.status !== TaskStatus.FAILED) {
        task.totalSize = knownFallback;
        logInfo(`探测无大小，以候选已知大小兜底 totalSize=${knownFallback}: ${task.fileName}`);
      }
    }
    if (task.recoveryText === '正在创建…') {
      task.recoveryText = '';
    }
    try {
      await this.store.updateTask(task);
      logInfo(`任务已建: rawHeaders=${task.rawHeadersJson.length}B mirror=${task.mirrorUrlsJson} priority=${task.priority} cleanFp=${task.cleanFingerprint.length > 0 ? '有' : '待清单解析'}`);
      if (task.segments.length > 0) {
        await this.store.saveSegments(task.id, task.segments);
      }
    } catch (e) {
      logWarn(`任务探测回填落库失败（保留任务）: ${(e as Error).message}`);
    }
    this.emitStatus(task);
    return task;
  }

  /**
   * r432：直链任务探测到网页时，把任务改成下载页面里的媒体（通用规则，不针对任何站点）：
   * 拉页面正文（带任务的身份头；被拦/正文过短时和 Grabber 一样改走浏览器上下文再拉一次），
   * 在正文里找 .mp4 / .m3u8 地址（含 JS 字符串里嵌的、斜杠转义的），选第一个 .mp4、
   * 没有就第一个 .m3u8。任务地址换成媒体地址、来源页作 Referer、文件名按 GrabbedLink
   * 同款规则定（hash 名/通用名用“标题_清晰度_短码”兜底名）。找到返回 true 并已改好任务；
   * 一个媒体都没有（或页面根本拉不到）返回 false，调用方把任务直接判失败。
   */
  private async resolveWebPageTask(task: DownloadTaskInfo, pageUrl: string): Promise<string> {
    logInfo(`检测到网页，嗅探页面媒体: ${maskUrlPassword(pageUrl).substring(0, 120)}`);
    let html: string = '';
    try {
      html = await HttpClient.fetchText(pageUrl,
        HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, pageUrl));
    } catch (e) {
      logWarn(`嗅探拉取网页失败: ${(e as Error).message}`);
      html = '';
    }
    // 与 Grabber 同款判断：原生拉到的像被拦（挑战页/正文过短）就换浏览器上下文再拉一次
    const looksBlocked: boolean = html.length < 400 ||
      /just a moment|cf-mitigated|正在进行安全验证|enable javascript and cookies/i.test(html);
    if (looksBlocked && WebViewFetcher.hasWebController()) {
      try {
        const viaBrowser: string = await WebViewFetcher.fetchText(pageUrl, { 'Referer': pageUrl });
        if (viaBrowser.length > html.length) {
          html = viaBrowser;
          logInfo(`嗅探改走浏览器上下文: ${maskUrlPassword(pageUrl).substring(0, 120)}（${html.length} 字符）`);
        }
      } catch (e) {
        logWarn(`嗅探拉取网页（浏览器）也失败: ${(e as Error).message}`);
      }
    }
    if (html.length === 0) {
      return 'fetch-failed';
    }
    // r672：按任务所选高度选链（JSON/网页统一），不降档
    const chosen: string = DownloadEngine.pickHeightMatchedMedia(task, html, pageUrl, '');
    if (chosen.length === 0) {
      logWarn(`网页里未找到可下载的媒体（.mp4/.m3u8）: ${maskUrlPassword(pageUrl).substring(0, 120)}`);
      return 'no-media';
    }
    const chosenIsHls: boolean = DownloadEngine.isHlsMediaUrl(chosen);
    logInfo(`网页嗅探到媒体，替换下载目标: ${maskUrlPassword(pageUrl).substring(0, 100)} -> ${maskUrlPassword(chosen).substring(0, 100)}`);
    this.webPageSourceUrls.set(task.id, pageUrl);
    task.webPageSourceUrl = pageUrl;
    task.url = chosen;
    task.referer = pageUrl;
    task.isM3u8 = chosenIsHls;
    // 文件名与 GrabbedLink 同规则：先按地址猜，HLS 换 .ts；hash 名/通用名用标题兜底名
    let mediaName: string = guessFileName(chosen);
    if (chosenIsHls) {
      mediaName = mediaName.replace(/\.m3u8$/i, '.ts');
      // 无后缀的流地址：和 addTask 的 HLS 改名口径一致，补 .ts（不补播放器认不出类型）
      const lowerMediaName: string = mediaName.toLowerCase();
      if (!lowerMediaName.endsWith('.ts') && !lowerMediaName.endsWith('.mp4')) {
        mediaName = `${mediaName}.ts`;
      }
    }
    if (isHashLikeName(mediaName) || isGenericMediaName(mediaName)) {
      mediaName = fallbackMediaName(chosen, chosenIsHls, DownloadEngine.pageTitleOf(html));
    }
    task.fileName = sanitizeFileName(mediaName);
    task.filePath = this.uniquePathFor(task.fileName, task.id, task.url);
    const slash: number = task.filePath.lastIndexOf('/');
    if (slash >= 0) {
      task.fileName = task.filePath.substring(slash + 1);
    }
    return 'ok';
  }

  /**
   * r432：从网页正文里提 .mp4 / .m3u8 地址：先全文扫绝对地址（属性值和 JS 字符串里的
   * 都在内，\/ 转义先还原），再扫 href/src/data-url/data-src 属性里的相对地址并补全；
   * 去重、保持出现顺序。
   */
  private static extractPageMediaUrls(html: string, pageUrl: string): string[] {
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    const push = (u: string): void => {
      if (u.length > 0 && !seen.has(u)) {
        seen.add(u);
        out.push(u);
      }
    };
    const unescaped: string = html.replace(/\\\//g, '/').replace(/&amp;/g, '&');
    const absPattern: RegExp = /https?:\/\/[^\s"'<>\\]+/g;
    let m: RegExpExecArray | null;
    while ((m = absPattern.exec(unescaped)) !== null) {
      const u: string = m[0].replace(/[),;]+$/, '');
      if (DownloadEngine.isMediaFileUrl(u)) {
        push(u);
      }
    }
    const attrPattern: RegExp = /(?:href|src|data-url|data-src)\s*=\s*["']([^"']+)["']/gi;
    while ((m = attrPattern.exec(html)) !== null) {
      const raw: string = m[1];
      if (!raw || raw.startsWith('javascript:') || raw.startsWith('mailto:') || raw.startsWith('#')) {
        continue;
      }
      const abs: string = resolveUrl(pageUrl, raw.replace(/&amp;/g, '&'));
      if ((abs.startsWith('http://') || abs.startsWith('https://')) &&
        DownloadEngine.isMediaFileUrl(abs)) {
        push(abs);
      }
    }
    return out;
  }

  /** r672：从 JSON 中间页提取媒体条目（url/height/isHls）。
   * 扫扁平对象字面量，解 \\uXXXX、\\/、&amp; 转义；只收 http(s) 媒体地址。 */
  private static parseJsonMediaEntries(text: string): JsonMediaEntry[] {
    const out: JsonMediaEntry[] = [];
    const seen: Set<string> = new Set<string>();
    const trimmed: string = text.trim();
    if (!trimmed.startsWith('[') && !trimmed.startsWith('{')) {
      return out;
    }
    const objPattern: RegExp = /\{[^{}]*\}/g;
    let m: RegExpExecArray | null;
    while ((m = objPattern.exec(text)) !== null) {
      const obj: string = m[0];
      const urlMatch: RegExpExecArray | null =
        /"(?:url|src|playUrl|videoUrl|downloadUrl|href)"\s*:\s*"([^"]+)"/i.exec(obj);
      if (!urlMatch) {
        continue;
      }
      let rawUrl: string = urlMatch[1];
      const uPattern: RegExp = /\\u([0-9a-fA-F]{4})/g;
      let um: RegExpExecArray | null;
      let unescapedUrl: string = '';
      let lastIdx: number = 0;
      while ((um = uPattern.exec(rawUrl)) !== null) {
        unescapedUrl += rawUrl.substring(lastIdx, um.index) +
          String.fromCharCode(parseInt(um[1], 16));
        lastIdx = um.index + um[0].length;
      }
      rawUrl = unescapedUrl + rawUrl.substring(lastIdx);
      let u: string = rawUrl
        .replace(/\\\//g, '/')
        .replace(/&amp;/gi, '&')
        .trim();
      if (!/^https?:\/\//i.test(u) || seen.has(u)) {
        continue;
      }
      if (!DownloadEngine.isMediaFileUrl(u) &&
        !DownloadEngine.hasDirectMediaSuffix(u)) {
        continue;
      }
      let height: number = 0;
      const hMatch: RegExpExecArray | null =
        /"(?:height|qualityHeight|resolution|quality)"\s*:\s*"?([0-9]{3,4})/i.exec(obj);
      if (hMatch) {
        const hv: number = parseInt(hMatch[1], 10);
        if (Number.isFinite(hv)) {
          height = hv;
        }
      }
      if (height === 0) {
        const pMatch: RegExpExecArray | null = /(?:^|\D)(\d{3,4})p(?!\d)/i.exec(u);
        if (pMatch) {
          height = parseInt(pMatch[1], 10);
        }
      }
      const entry: JsonMediaEntry = new JsonMediaEntry();
      entry.url = u;
      entry.height = height;
      entry.isHls = DownloadEngine.isHlsMediaUrl(u);
      seen.add(u);
      out.push(entry);
    }
    return out;
  }

  /** r672：按任务所选高度选媒体真链。不降档：有所选高度且候选无此档
   * 返回空串；无所选高度时优先非 HLS、再取最高档。excludeUrl 排除原地址。 */
  private static pickHeightMatchedMedia(task: DownloadTaskInfo, text: string,
    pageUrl: string, excludeUrl: string): string {
    const want: number = task.qualityHeight;
    const entries: JsonMediaEntry[] = DownloadEngine.parseJsonMediaEntries(text)
      .filter((e: JsonMediaEntry): boolean => e.url !== excludeUrl);
    if (entries.length > 0) {
      if (want > 0) {
        const heights: number[] = [];
        for (const e of entries) {
          if (e.height > 0 && !heights.includes(e.height)) {
            heights.push(e.height);
          }
        }
        const matched: JsonMediaEntry[] = entries
          .filter((e: JsonMediaEntry): boolean => e.height === want);
        if (matched.length === 0) {
          logWarn(`r672：JSON 候选无所选高度 ${want}p 档（可用高度 ${heights.length > 0 ? heights.join('、') : '无'}），不降档`);
          return '';
        }
        const nonHls: JsonMediaEntry[] = matched
          .filter((e: JsonMediaEntry): boolean => !e.isHls);
        const chosen: JsonMediaEntry = nonHls.length > 0 ? nonHls[0] : matched[0];
        logInfo(`r672：JSON 媒体选链，任务高度 ${want}p，选中高度 ${chosen.height}p，HLS=${chosen.isHls}，同档候选 ${matched.length} 个`);
        return chosen.url;
      }
      const sorted: JsonMediaEntry[] = entries.slice()
        .sort((a: JsonMediaEntry, b: JsonMediaEntry): number => b.height - a.height);
      const nonHls: JsonMediaEntry[] = sorted
        .filter((e: JsonMediaEntry): boolean => !e.isHls);
      return (nonHls.length > 0 ? nonHls[0] : sorted[0]).url;
    }
    if (text.trim().startsWith('[') || text.trim().startsWith('{')) {
      logWarn('r672：JSON 候选排除原地址后无可用媒体');
      return '';
    }
    // 网页正文：从地址里推断高度档
    const candidates: string[] = DownloadEngine.extractPageMediaUrls(text, pageUrl)
      .filter((u: string): boolean => u !== excludeUrl);
    if (candidates.length === 0) {
      return '';
    }
    if (want > 0) {
      const inferred: number[] = [];
      for (const cand of candidates) {
        const pm: RegExpExecArray | null = /(?:^|\D)(\d{3,4})p(?!\d)/gi.exec(cand);
        if (pm) {
          const hv: number = parseInt(pm[1], 10);
          if (!inferred.includes(hv)) {
            inferred.push(hv);
          }
          if (hv === want) {
            return cand;
          }
        }
      }
      if (inferred.length > 0) {
        logWarn(`r672：网页媒体候选无所选高度 ${want}p 档（可推断高度 ${inferred.join('、')}），不降档`);
        return '';
      }
      // 推断不出高度：按原口径优先非 HLS
    }
    for (const cand of candidates) {
      if (!DownloadEngine.isHlsMediaUrl(cand)) {
        return cand;
      }
    }
    return candidates[0];
  }

  /** 地址路径以 .mp4 / .m3u8 结尾（不看查询串和锚点） */
  private static isMediaFileUrl(url: string): boolean {
    const path: string = url.split('?')[0].split('#')[0].toLowerCase();
    return path.endsWith('.mp4') || path.endsWith('.m3u8');
  }

  /** 地址路径以 .m3u8 结尾（HLS 清单） */
  private static isHlsMediaUrl(url: string): boolean {
    return url.split('?')[0].split('#')[0].toLowerCase().endsWith('.m3u8');
  }

  /** 取网页 <title>（给兜底文件名用，顺手解掉常见 HTML 实体） */
  private static pageTitleOf(html: string): string {
    const m: RegExpExecArray | null = /<title[^>]*>([^<]*)<\/title>/i.exec(html);
    if (!m) {
      return '';
    }
    return m[1].replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"').replace(/&#39;/g, "'").trim();
  }

  /**
   * r432：下载完成但大小与声明不符时的“动态内容”判定（Aria2 / 分段 / 单次三条路线共用）：
   * - 实际比声明大：服务器给的比声明多（动态/不稳定响应），文件已完整落盘 → 接受；
   * - 实际比声明小：复探一次，复探声明的大小和原来不一样 → 内容本身大小不稳定 → 接受；
   *   复探大小和原来一致（或复探拿不到大小）→ 是真截断 → 返回 false，保持原失败行为。
   * 接受时调用方把 task.totalSize 改成实际大小再按完成收尾。稳定内容大小相等，
   * 根本进不了这个判定，原行为一字不变。
   */
  private async acceptUnstableSize(task: DownloadTaskInfo, actual: number, route: string): Promise<boolean> {
    const expected: number = task.totalSize;
    // 593修复(1048)：复探声明必须与实际大小一致才接受，实际比声明大
    // 也不再无条件接受（防截断/拼接文件被判完成）。
    let fresh: number = -1;
    let freshEtag: string = '';
    try {
      const probe = await HttpClient.probe(task.url,
        HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, task.url));
      fresh = probe.totalSize;
      freshEtag = probe.etag;
    } catch (e) {
      fresh = -1;
    }
    const etagOk: boolean = task.etag.length === 0 || freshEtag.length === 0 ||
      task.etag === freshEtag;
    if (fresh > 0 && fresh === actual && etagOk) {
      logWarn(`${route}大小与原声明不符（应为 ${expected}，实际 ${actual}），复探声明与实际一致，按已完成接受: ${task.fileName}`);
      return true;
    }
    logWarn(`[r936] 大小不一致 downloaded=${actual} total=${expected} 判失败重试` +
      `（${route}复探声明 ${fresh > 0 ? fresh : '未知'}，与实际不一致，不判完成）: ${task.fileName}`);
    return false;
  }

  /**
   * r936：完成时总大小仍未知（入队探测超时、响应无 Content-Length、
   * aria2 未报 totalLength）时，收尾前再探一次 Content-Length 把
   * 「已知总大小」补上再核对——实证 muse.ai 直链探测超时后
   * aria2 只下 12.5MB/31MB 就报完成，正是全程无已知总量可核。
   * 探不到（仍超时/无声明）返回 -1，调用方按未知不误杀照旧放行；
   * FTP/googlevideo 不探（前者 HTTP 探测无意义，后者 HEAD 必 403
   * 只添延迟，其总量走 clen/分段口径）。
   */
  private async probeKnownTotal(task: DownloadTaskInfo): Promise<number> {
    const lower: string = task.url.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return -1;
    }
    if (DownloadEngine.isGoogleVideoUrl(task.url)) {
      return -1;
    }
    try {
      const probe = await HttpClient.probe(task.url,
        HttpClient.buildDownloadHeaders(task.referer, task.cookies,
          task.additionalHeaders, task.url));
      if (probe.totalSize > 0) {
        logInfo(`[r936] 完成时复探到已知总大小 total=${probe.totalSize}: ${task.fileName}`);
        return probe.totalSize;
      }
    } catch (e) {
      // 复探失败按未知处理，不阻塞收尾
    }
    return -1;
  }

  /** 593修复(1337)：完成证据复核——成品已落位且完整才允许进完成流程，
   * 不只凭下载计数达到总量。 */
  private verifyFinishedEvidence(task: DownloadTaskInfo): boolean {
    let size: number = -1;
    try {
      const stat: fs.Stat = fs.statSync(task.filePath);
      if (!stat.isFile()) {
        return false;
      }
      size = stat.size;
    } catch (e) {
      return false;
    }
    if (size <= 0) {
      return false;
    }
    if (task.segments.length > 0) {
      let covered: number = 0;
      for (const seg of task.segments) {
        if (seg.status !== SegmentStatus.DONE) {
          return false;
        }
        covered += seg.downloaded;
      }
      return covered >= size && (task.totalSize <= 0 || size === task.totalSize);
    }
    if (task.isM3u8) {
      if (task.hlsTotalSegments > 0 && task.hlsDoneSegments < task.hlsTotalSegments) {
        return false;
      }
      return task.hlsBytesDone <= 0 || size >= task.hlsBytesDone;
    }
    if (task.totalSize > 0) {
      return size === task.totalSize && task.downloadedSize >= task.totalSize;
    }
    return task.downloadedSize > 0 && size >= task.downloadedSize;
  }

  // ---------------- 排队（任务级并发上限） ----------------

  private async acquireSlot(task: DownloadTaskInfo): Promise<boolean> {
    const limit: number = Math.max(1, SettingsStore.getInstance().maxParallelTasks);
    // r816：PikPak 全局串行——已有 PikPak 任务在跑时本任务排队等待
    // （不占任务槽位、状态 QUEUED），闸释放后由 wakeWaiters 唤醒复检。
    const isPikPak: boolean = DownloadEngine.isPikPakTask(task);
    let pikpakQueueLogged: boolean = false;
    while (this.activeCount >= limit ||
      (isPikPak && this.pikpakActiveTaskId.length > 0 &&
        this.pikpakActiveTaskId !== task.id)) {
      if (isPikPak && this.pikpakActiveTaskId.length > 0 &&
        this.pikpakActiveTaskId !== task.id && !pikpakQueueLogged) {
        pikpakQueueLogged = true;
        logInfo(`[r816] pikpak 全局串行排队等待: ${task.fileName}`);
      }
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        return false;
      }
      // 593修复(1065)：先同步登记 waiter 再落库排队状态，落库期间槽位
      // 释放/暂停唤醒不会错过；醒来后循环复检槽位与停止标记。
      let wake: () => void = (): void => {};
      const waited: Promise<void> = new Promise<void>((resolve: () => void): void => {
        wake = resolve;
      });
      this.waiters.push(wake);
      if (task.status !== TaskStatus.QUEUED) {
        task.status = TaskStatus.QUEUED;
        await this.persistTask(task);
        this.emitStatus(task);
      }
      if ((this.activeCount < limit &&
          !(isPikPak && this.pikpakActiveTaskId.length > 0 &&
            this.pikpakActiveTaskId !== task.id)) ||
        this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        const idx: number = this.waiters.indexOf(wake);
        if (idx >= 0) {
          this.waiters.splice(idx, 1);
        }
        continue;
      }
      await waited;
    }
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      return false;
    }
    this.activeCount++;
    this.slotHolders.add(task.id);
    if (isPikPak) {
      this.pikpakActiveTaskId = task.id;
    }
    // 取得槽位后才激活极速优先配额登记
    SpeedLimiter.getInstance().setTaskPriority(task.id, task.priority, true);
    return true;
  }

  private releaseSlot(taskId: string = ''): void {
    if (taskId.length > 0) {
      this.slotHolders.delete(taskId);
      // r816：释放 PikPak 全局串行闸
      if (this.pikpakActiveTaskId === taskId) {
        this.pikpakActiveTaskId = '';
      }
    }
    if (this.activeCount > 0) {
      this.activeCount--;
    }
    // r816：唤醒全部排队者复检（队首可能是被 PikPak 闸挡住的任务，
    // 只唤醒队首会让后面可跑的任务干等）；醒来各自复检槽位与闸。
    this.wakeWaiters();
  }

  /** 唤醒所有排队中的任务（暂停/取消时用，让它们重新判断标志位退出等待） */
  private wakeWaiters(): void {
    const list: Array<() => void> = this.waiters;
    this.waiters = [];
    for (const w of list) {
      w();
    }
  }

  /** 开始（或继续）一个任务；没空位就排队等着 */
  /** r580/r751：去重键——scheme://host/path + 身份查询参数。
   * 593修复(1102)：只剥离明确识别的临时签名参数，保留 id 等决定资源
   * 身份的参数（download?id=1 与 id=2 不再误判同一任务）；参数排序后拼接。 */
  private static normalizedUrlKey(url: string): string {
    const noFrag: string = url.split('#')[0];
    const qMark: number = noFrag.indexOf('?');
    const noQuery: string = qMark >= 0 ? noFrag.substring(0, qMark) : noFrag;
    const schemeEnd: number = noQuery.indexOf('://');
    if (schemeEnd < 0) {
      return '';
    }
    const rest: string = noQuery.substring(schemeEnd + 3);
    const slash: number = rest.indexOf('/');
    let base: string;
    if (slash < 0) {
      base = noQuery.toLowerCase();
    } else {
      // 去掉 userinfo（user:pass@host）
      let authority: string = rest.substring(0, slash);
      const at: number = authority.lastIndexOf('@');
      if (at >= 0) {
        authority = authority.substring(at + 1);
      }
      base = `${noQuery.substring(0, schemeEnd).toLowerCase()}://` +
        `${authority.toLowerCase()}${rest.substring(slash)}`;
    }
    if (qMark < 0) {
      return base;
    }
    const SIGN_PARAMS: string[] = ['sig', 'signature', 'token', 'expires', 'auth_key',
      'access_token', 'authorization', 'expire', 'expiry', 'key-pair-id', 'nonce',
      'ossaccesskeyid', 'policy', 'q-ak', 'q-header-list', 'q-key-time',
      'q-sign-algorithm', 'q-sign-time', 'q-signature', 'q-url-param-list',
      'security-token', 'sign', 'timestamp', 'txsecret', 'txtime', 'wssecret',
      'wstime', 'x-amz-algorithm', 'x-amz-credential', 'x-amz-date', 'x-amz-expires',
      'x-amz-security-token', 'x-amz-signature', 'x-amz-signedheaders',
      'x-goog-algorithm', 'x-goog-credential', 'x-goog-date', 'x-goog-expires',
      'x-goog-signature', 'x-goog-signedheaders'];
    const kept: string[] = [];
    for (const pair of noFrag.substring(qMark + 1).split('&')) {
      if (pair.length === 0) {
        continue;
      }
      const eq: number = pair.indexOf('=');
      const key: string = (eq >= 0 ? pair.substring(0, eq) : pair).toLowerCase();
      if (!SIGN_PARAMS.includes(key)) {
        kept.push(pair);
      }
    }
    if (kept.length === 0) {
      return base;
    }
    kept.sort();
    return `${base}?${kept.join('&')}`;
  }

  /**
   * r711/r751：清单正文指纹——同一份 HLS 清单的多个变体 URL path 不同，
   * 正文相同即同一个流。593修复(1138)：分片路径按清单基址解析为绝对
   * 路径、取完整分片序列，并纳入 #EXT-X-MAP/#EXT-X-KEY/#EXT-X-BYTERANGE
   * 等关键属性（剥签名参数）；不再只取前 40 条相对名。结果做哈希压缩。
   * 非 HLS / 正文没拿到 → 空串，退回 URL 键判定。
   */
  private static playlistFingerprint(playlistText: string | undefined,
    baseUrl: string = ''): string {
    const text: string = (playlistText ?? '').trim();
    if (!text.startsWith('#EXTM3U')) {
      return '';
    }
    const stripSign = (u: string): string => {
      return u.replace(/([?&])(sig|signature|token|expires|auth_key)=[^&]*/gi, '$1')
        .replace(/[?&]+$/, '');
    };
    const resolveSeg = (line: string): string => {
      if (baseUrl.length === 0 || line.indexOf('://') >= 0) {
        return stripSign(line);
      }
      const abs: string = resolveUrl(baseUrl, line);
      return stripSign(abs.length > 0 ? abs : line);
    };
    const parts: string[] = [];
    let count: number = 0;
    for (const raw of text.split('\n')) {
      const line: string = raw.trim();
      if (line.length === 0) {
        continue;
      }
      if (line.startsWith('#EXT-X-BYTERANGE') || line.startsWith('#EXT-X-MAP') ||
        line.startsWith('#EXT-X-KEY')) {
        parts.push(stripSign(line));
        continue;
      }
      if (line.startsWith('#')) {
        continue;
      }
      parts.push(resolveSeg(line));
      count++;
    }
    if (count === 0) {
      return '';
    }
    const joined: string = parts.join('|');
    let hash: number = 0x811c9dc5;
    for (let i: number = 0; i < joined.length; i++) {
      hash = Math.imul(hash ^ joined.charCodeAt(i), 0x01000193);
    }
    return `${count}:${(hash >>> 0).toString(36)}:${joined.length}`;
  }

  /**
   * Phase 7 防爆盘预检（statvfs）。返回 ''=放行，非空=拦截原因。
   * 口径：
   * - 目标路径取任务文件所在目录（公共下载目录/沙箱同一文件系统），
   *   statfs.getFreeSizeSync 查可用字节；调用失败降级放行不误杀。
   * - 已知总量：还需下载 remaining=total-downloaded（续传已落盘不重复
   *   计），要求可用 > remaining*1.2（20% 余量覆盖临时文件/合并/去重
   *   副本）；并行其他活跃任务的 remaining 一并预留，防多任务各自
   *   过检、合计爆盘。
   * - HLS 总量未知但有分片进度：按已下字节/已完成片数估算总量，
   *   同 1.2 口径；无任何估算依据时安全底线 500MB——低于此拦截
   *   （临时文件+合并至少要这个量级，且系统本身低空间会先出问题），
   *   高于底线放行不误杀未知大小任务。
   */
  private checkDiskSpace(task: DownloadTaskInfo): string {
    const dir: string = parentDirOf(task.filePath);
    const probePath: string = dir.length > 0 ? dir
      : (this.context ? this.context.filesDir : '');
    if (probePath.length === 0) {
      return '';
    }
    let freeBytes: number = -1;
    try {
      freeBytes = statfs.getFreeSizeSync(probePath);
    } catch (e) {
      logWarn(`防爆盘预检：statvfs 失败，降级放行: ${(e as Error).message}`);
      return '';
    }
    if (!Number.isFinite(freeBytes) || freeBytes < 0) {
      return '';
    }
    let remaining: number = -1;
    if (task.totalSize > 0) {
      remaining = Math.max(0, task.totalSize - Math.max(0, task.downloadedSize));
    } else if (task.hlsTotalSegments > 0 && task.hlsDoneSegments > 0 && task.downloadedSize > 0) {
      const estimatedTotal: number =
        Math.floor(task.downloadedSize / task.hlsDoneSegments * task.hlsTotalSegments);
      remaining = Math.max(0, estimatedTotal - task.downloadedSize);
    }
    if (remaining >= 0) {
      let reserved: number = 0;
      this.tasks.forEach((t: DownloadTaskInfo) => {
        if (t.id !== task.id && t.status === TaskStatus.DOWNLOADING && t.totalSize > 0) {
          reserved += Math.max(0, t.totalSize - Math.max(0, t.downloadedSize));
        }
      });
      const need: number = Math.floor(remaining * 1.2) + reserved;
      if (freeBytes <= need) {
        return `存储空间不足：还需约 ${formatSize(remaining)}（含 20% 安全余量需 ${formatSize(need)}），` +
          `当前可用 ${formatSize(freeBytes)}。请清理空间后重试`;
      }
      return '';
    }
    const FLOOR_BYTES: number = 500 * 1024 * 1024;
    if (freeBytes < FLOOR_BYTES) {
      return `存储空间不足：文件大小未知，当前可用 ${formatSize(freeBytes)}，` +
        `低于安全底线 ${formatSize(FLOOR_BYTES)}。请清理空间后重试`;
    }
    return '';
  }

  /** r636：合并/拷贝落盘前防爆盘。free 须 > 待处理总大小*1.2，不足返回
   * 明确拦截文案（需清理约 XX MB）；statvfs 失败降级放行不误杀（同
   * checkDiskSpace 口径）。probePath 取目标所在目录（同分区）。 */
  private checkFreeSpaceForWrite(probePath: string, inputBytes: number, what: string): string {
    if (probePath.length === 0 || inputBytes <= 0) {
      return '';
    }
    let freeBytes: number = -1;
    try {
      freeBytes = statfs.getFreeSizeSync(probePath);
    } catch (e) {
      logWarn(`防爆盘(${what})：statvfs 失败，降级放行: ${(e as Error).message}`);
      return '';
    }
    if (!Number.isFinite(freeBytes) || freeBytes < 0) {
      return '';
    }
    const need: number = Math.floor(inputBytes * 1.2);
    if (freeBytes > need) {
      return '';
    }
    const cleanMb: number = Math.ceil((need - freeBytes) / (1024 * 1024));
    return `存储空间不足（需清理约 ${cleanMb} MB）：${what}需约 ${formatSize(need)}` +
      `（含 20% 安全余量），当前可用 ${formatSize(freeBytes)}`;
  }

  async startTask(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    // r762：SABR 录制任务不是直链，引擎层拦截（任一调用方误拉都不进下载器，
    // 不再 Unsupported protocol 后自动重试 3 次）；重试走解析宿主补合成/重录。
    if (task.url.startsWith('youtube-sabr://')) {
      logWarn(`SABR 录制任务不进入下载引擎: ${task.fileName}`);
      return;
    }
    // 593修复(1259)：首次异步等待前原子登记启动占用，并发启动同一任务
    // 只放行一个；暂停收尾中点继续记 resumeRequested 意图。
    if (this.starting.has(taskId) || this.running.has(taskId)) {
      if (task.status === TaskStatus.PAUSED && this.pauseFlags.has(taskId)) {
        this.resumeRequested.add(taskId);
      }
      return;
    }
    if (task.traceId.length > 0) {
      logInfo(`[r925] douyin trace=${task.traceId} stage=download-start task=${task.id} ` +
        `downloaded=${task.downloadedSize} total=${task.totalSize} failCount=${task.failCount}`);
    }
    this.startingCounter++;
    const gen: number = this.startingCounter;
    this.starting.set(taskId, gen);
    try {
      await this.startTaskInner(task, gen);
    } finally {
      if (this.starting.get(taskId) === gen) {
        this.starting.delete(taskId);
      }
    }
  }

  private async startTaskInner(task: DownloadTaskInfo, gen: number): Promise<void> {
    const taskId: string = task.id;
    // r580：去重命中已完成任务后调用方照例 startTask——跳过一次不重下
    if (this.dedupeSkipStart.has(taskId)) {
      this.dedupeSkipStart.delete(taskId);
      if (task.status === TaskStatus.COMPLETED) {
        logInfo(`入队去重：已完成任务不重新下载: ${task.fileName}`);
        return;
      }
    }
    // r432：“网页无媒体”是终局失败——不启动下载（调用方建完任务照例调 startTask，
    // 不能把这个失败又冲掉）；自动重试走 retryTask，那边也拦，这里是双保险。
    if (this.pageNoMediaTasks.has(taskId) ||
      (task.status === TaskStatus.FAILED && task.errorMessage === ERR_PAGE_NO_MEDIA)) {
      if (task.status !== TaskStatus.FAILED || task.errorMessage !== ERR_PAGE_NO_MEDIA) {
        task.status = TaskStatus.FAILED;
        task.errorMessage = ERR_PAGE_NO_MEDIA;
        await this.persistTask(task);
        this.emitStatus(task);
      }
      return;
    }
    // 仅 Wi-Fi 设置：当前不是 Wi-Fi 就不开始，任务置为已暂停并写明原因
    if (SettingsStore.getInstance().wifiOnly && !(await DownloadEngine.isWifiConnected())) {
      task.status = TaskStatus.PAUSED;
      task.errorMessage = '仅 Wi-Fi 下载已开启，当前不是 Wi-Fi 网络';
      await this.persistTask(task);
      this.emitStatus(task);
      return;
    }
    this.pauseFlags.delete(taskId);
    this.cancelFlags.delete(taskId);
    // r491：任务一旦真正开始（手动点开始、定时到期、自动续传都算），定时标记
    // 即消费掉，防到期检查把在跑/已跑完的任务再拉一次；单任务限速同步登记
    // 给限速器（aria2 直链另经桥的 max-download-limit 下发，见 tryAria2DirectVideo）。
    if (task.scheduledAt > 0) {
      task.scheduledAt = 0;
      await this.persistTask(task);
    }
    SpeedLimiter.getInstance().setTaskLimit(task.id, task.speedLimitKBps);
    // Phase 4/593残余(2068)：极速优先配额在取得槽位后才激活（acquireSlot），
    // 退出时 finally 摘除；排队任务不占配额。
    // r231：手动开始（含用户点“继续”）就清掉“因 WebView 暂停”的标记，避免之后
    // 用户手动暂停的任务被回到前台时误续传。
    task.pausedByWebView = false;
    this.running.add(taskId);
    let slotAcquired = false;
    try {
      // HLS：启动前把清单正文按 id 补读（启动时为了省内存没读）
      if ((task.isM3u8 || task.isMpd || isMpdUrl(task.url)) && !task.playlistLoaded && this.store) {
        const full: DownloadTaskInfo | null = await this.store.getTaskById(task.id);
        if (full) {
          task.playlistText = full.playlistText;
          task.playlistLoaded = true;
        }
      }
      slotAcquired = await this.acquireSlot(task);
      if (!slotAcquired) {
        // 排队期间被暂停/取消
        if (this.pauseFlags.has(taskId) && !this.cancelFlags.has(taskId)) {
          await this.onTaskPaused(task, '排队期间用户暂停');
        }
        return;
      }
      // Phase 7 防爆盘预检：空间不足直接标失败（不进自动重试——空间
      // 不会自己变多，用户清空间后手动重试即可），toast+日志明示。
      const spaceReason: string = this.checkDiskSpace(task);
      if (spaceReason.length > 0) {
        task.status = TaskStatus.FAILED;
        task.errorMessage = spaceReason;
        task.speed = 0;
        try {
          await this.persistTask(task);
        } catch (persistErr) {
          logWarn(`空间不足失败状态落库失败: ${(persistErr as Error).message}`);
        }
        this.emitStatus(task);
        this.refreshBackgroundState();
        DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
        promptAction.showToast({ message: `存储空间不足，已停止下载：${task.fileName}` });
        logWarn(`防爆盘拦截: ${task.fileName} - ${spaceReason}`);
        return;
      }
      // 429 冷却中不立即开下（创建后先报错再恢复的闪烁根源）：保持
      // QUEUED 等待态显示等待原因，到点自动重试，不发请求不报错
      const coolRemain: number = HttpClient.rateLimitRemainingSec(task.url);
      if (coolRemain > 0 && !task.isM3u8) {
        task.status = TaskStatus.QUEUED;
        task.errorMessage = '';
        task.recoveryText = `等待重试（429限流，${coolRemain}秒后自动继续）`;
        await this.persistTask(task);
        this.emitStatus(task);
        logInfo(`429 冷却等待: ${task.fileName}，${coolRemain} 秒后自动继续（不报错）`);
        this.scheduleAutoRetry(taskId, coolRemain);
        this.refreshBackgroundState();
        return;
      }
      task.status = TaskStatus.DOWNLOADING;
      task.errorMessage = '';
      task.recoveryText = '';
      await this.persistTask(task);
      this.emitStatus(task);
      this.refreshBackgroundState();
      await this.runTaskWithRecovery(task);
      if (this.pauseFlags.has(taskId) && !this.cancelFlags.has(taskId) && this.tasks.has(taskId) &&
        (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.PAUSED)) {
        // 暂停收尾。r392：pauseTask 已在点击时即时置 PAUSED（不等 worker 排空
        // 在途分片），到这里状态可能是 PAUSED——对账照旧走：暂停时文件还没
        // 下完才算暂停；单次下载在暂停前已拉完的，仍算完成。onTaskPaused
        // 幂等，与即时置位重复执行无副作用（“已暂停”日志只在这里打）。
        // 取消中的任务状态是 CANCELED，不进此分支（保持原有行为）。
        const finished: boolean = this.verifyFinishedEvidence(task);
        if (finished) {
          await this.onTaskCompleted(task);
        } else {
          await this.onTaskPaused(task);
        }
      } else if (task.status === TaskStatus.DOWNLOADING && !this.cancelFlags.has(taskId)) {
        await this.onTaskCompleted(task);
      }
    } catch (e) {
      // 593修复(1347)：加载清单/排队期间异常也要落失败原因，不静默卡等待；
      // 用户暂停/取消/删除导致的异常除外。
      if (!this.pauseFlags.has(taskId) && !this.cancelFlags.has(taskId) &&
        this.tasks.has(taskId) && task.status !== TaskStatus.COMPLETED &&
        task.status !== TaskStatus.CANCELED) {
        await this.onTaskFailed(task, (e as Error).message);
      }
    } finally {
      // r392：先取“暂停收尾后继续”的意图再清标志（意图已在上方暂停分支判断过，
      // 这里只认最终状态仍是 PAUSED 的——排空期间下完的走完成、取消的走取消，
      // 都不再拉起；任务若已被删，startTask 查不到任务会直接返回，不会复活）
      const resumeAfterDrain: boolean = this.resumeRequested.delete(taskId) &&
        task.status === TaskStatus.PAUSED;
      SpeedLimiter.getInstance().setTaskPriority(taskId, 0, false); // Phase 4 摘除活跃优先级
      task.sessionWaiting = false; task.parkedWaiting = false; task.audioStage = ''; // r473：本轮退出统一清会话等待标记（取消/删除等不走 onTask* 的出口也覆盖）
      this.running.delete(taskId);
      // r631：取消/删除的 worker 已停稳，清临时（暂停不进此分支，续传保留）
      if (this.cancelFlags.has(taskId)) {
        TempDirs.cleanupTaskTemp(task, '取消/删除收尾');
      }
      // 任务真正停下来了才清标志：删任务/取消时设的标志要活到 worker 退出为止（见 deleteTask）
      this.pauseFlags.delete(taskId);
      this.cancelFlags.delete(taskId);
      if (slotAcquired) {
        this.releaseSlot(taskId);
      }
      if (resumeAfterDrain) {
        this.startTask(taskId).catch(() => {
          // 忽略：失败原因已由 startTask 内部记录
        });
      }
    }
  }

  /**
   * 跑一次下载，并处理两类可自动恢复的错误：
   * - 远端文件变了（REMOTE_CHANGED）：重置分段重下一次；
   * - 服务器不支持 Range（RANGE_UNSUPPORTED）：降级单次整文件下载。
   * 另有两类「不是失败」的出口在此拦截：WEBVIEW_UNAVAILABLE（真后台，
   * 暂停等回前台续传）与 HOST_BUSY（r521：宿主被旁听会话占用，暂停 +
   * 退避延后重跑）——都不落 FAILED、不耗重试次数。
   */
  private async runTaskWithRecovery(task: DownloadTaskInfo): Promise<void> {
    try {
      await this.runOnce(task);
      // r521：真跑完一轮，宿主占用等待的连续计数清零（下次再让行从头退避）
      this.hostBusyWaits.delete(task.id);
      return;
    } catch (e) {
      // r216：别直接取 (e as Error).message——非 Error 对象或 message 是对象时，
      // 拼进日志/失败原因就变成 “[object Object]”，真实原因全丢了。
      let msg: string;
      if (e instanceof Error) {
        msg = e.message;
      } else if (typeof e === 'string') {
        msg = e;
      } else {
        try {
          msg = JSON.stringify(e);
        } catch (err) {
          msg = '未知错误';
        }
      }
      if (msg.startsWith(ERR_REMOTE_CHANGED)) {
        logWarn(`远端文件已变化，整任务重下: ${task.fileName}`);
        await this.resetForFullRestart(task);
        await this.runOnce(task);
        return;
      }
      // r231：应用切到后台，WebView 不可用（控制器已和 Web 组件分离）——这不是下载失败，
      // 是暂时没法用浏览器。任务暂停、不算失败、不耗重试次数，回到前台后自动续传。
      if (msg.startsWith(ERR_WEBVIEW_UNAVAILABLE)) {
        // r605：用户已主动暂停时不打 pausedByWebView——否则回前台
        // 自动续传会把用户暂停的任务误拉起来；收尾交 startTask 尾巴
        // 的用户暂停对账（本函数直接 return，尾巴 pauseFlags 分支接住）
        if (this.pauseFlags.has(task.id)) {
          logInfo(`WebView 不可用但用户已暂停，不打自动续传标记: ${task.fileName}`);
          return;
        }
        logWarn(`应用在后台，WebView 不可用，已暂停（回到前台自动继续）: ${task.fileName}`);
        task.pausedByWebView = true;
        await this.onTaskPaused(task, '后台 WebView 不可用自动暂停');
        return;
      }
      // r521：宿主被另一个任务的旁听会话占用、清单宿主链让行——不是失败、
      // 是等待：不落 FAILED、不耗 failCount，置暂停后按自动重试同款退避
      // （基数取设置 retryIntervalSec、指数退避、上限 5 分钟）延后重跑；
      // 会话结束宿主空出后，某一轮重跑自然能取到清单续下。判定只认
      // HlsDownloader 抛的 ERR_HOST_BUSY 前缀；与上面的 WEBVIEW_UNAVAILABLE
      // 严格分开——不设 pausedByWebView、回前台续传逻辑不会误拉它，它的
      // 重跑只由这里的定时器按代次对账触发。
      if (msg.startsWith(ERR_HOST_BUSY)) {
        // r605：用户已主动暂停时不进宿主等待重跑——自动让行不得覆盖
        // 用户暂停意图（定时器会把用户停的任务再拉起来）；收尾交
        // startTask 尾巴的用户暂停对账
        if (this.pauseFlags.has(task.id)) {
          logInfo(`宿主占用但用户已暂停，不排自动重跑: ${task.fileName}`);
          return;
        }
        const gen: number = (this.hostBusyWaits.get(task.id) ?? 0) + 1;
        this.hostBusyWaits.set(task.id, gen);
        const wSettings: SettingsStore = SettingsStore.getInstance();
        // r604：宿主排队结合 priority——极速优先任务短轮询（3s 起、
        // 封顶 60s）优先抢空出的宿主；普通任务照旧退避封顶 120s；
        // 加 0-2s 抖动防多任务同秒醒来抢切页。注：这是宿主通道排队，
        // 与任务槽 acquireSlot 的 FIFO 排队是两回事（后者未动）
        // r610：让行退避拉长收敛（旧 6/10/20s 高频重试，每轮重走
        // 清单链+状态切换）；宿主会话通常分钟级，普通 15s 起翻倍
        // 封顶 300s、极速优先 5s 起封顶 90s
        const wBaseSec: number = task.priority === 1 ? 5 :
          Math.max(15, wSettings.retryIntervalSec);
        const wCapSec: number = task.priority === 1 ? 90 : 300;
        const wBackoff: number = Math.min(wCapSec,
          wBaseSec * Math.pow(2, Math.min(gen - 1, 4))) + Math.floor(Math.random() * 3);
        logInfo(`宿主占用，等待中（不计失败）: ${task.fileName}，${wBackoff} 秒后重试（第 ${gen} 次等待${task.priority === 1 ? '，极速优先短轮询' : ''}）`);
        await this.onTaskPaused(task, '宿主占用自动让行，非用户暂停');
        setTimeout(() => {
          const t: DownloadTaskInfo | undefined = this.tasks.get(task.id);
          // 代次对得上（等待期间没被用户暂停/手动开始/删除）才重跑；
          // r605 双保险：pauseFlags 在册（用户暂停中）一律不重跑
          if (t && t.status === TaskStatus.PAUSED && !this.pauseFlags.has(task.id) &&
            this.hostBusyWaits.get(task.id) === gen) {
            this.startTask(task.id).catch((err: Error) => {
              logWarn(`宿主等待重跑启动失败: ${err.message}`);
            });
          }
        }, wBackoff * 1000);
        return;
      }
      if (msg.startsWith(ERR_RANGE_UNSUPPORTED) && task.segments.length > 0) {
        logWarn(`服务器不支持 Range，降级为单次整文件下载: ${task.fileName}`);
        task.segments = [];
        task.downloadedSize = 0;
        // 库里分段还是 downloaded=0 的旧记录，一起删掉，别让下次启动加载时把已下载盖回 0。
        if (this.store) {
          await this.store.resetSegments(task.id, []).catch((err: Error): void => {
            logWarn(`降级单次下载时清除分段记录失败: ${err.message}`);
          });
        }
        try {
          fs.truncateSync(task.filePath, 0);
        } catch (err) {
          // 文件还不存在，忽略
        }
        this.emitStatus(task);
        await this.runOnce(task);
        return;
      }
      throw e instanceof Error ? e : new Error(msg);
    }
  }

  /**
   * r465：按任务当前运行代次的取消键中断在途的直链 Aria2 下载（fire-and-forget，
   * 与 HlsDownloader.cancelAria2Run 同口径）。桥缓存未就绪时动态 import 后再发；
   * 没有键（任务没在跑直链）或桥不可用时静默跳过——pauseFlags 仍会在引擎
   * 收尾对账时兜底，只是回到旧节奏。
   */
  private cancelDirectAria2Run(taskId: string): void {
    const key: string | undefined = this.directRunKeys.get(taskId);
    if (!key) {
      return;
    }
    const cached: typeof import('./Aria2Bridge') | null | undefined = DownloadEngine.aria2Bridge;
    if (cached) {
      cached.cancelDownload(key);
      return;
    }
    if (cached === null) {
      return;
    }
    import('./Aria2Bridge').then((bridge: typeof import('./Aria2Bridge')): void => {
      DownloadEngine.aria2Bridge = bridge;
      bridge.cancelDownload(key);
    }).catch((): void => {
      // 桥加载失败也不影响暂停标志兜底
    });
  }

  /**
   * r247：MP4 直链先试 Aria2（抓取列表里的 MP4 直链就是完整视频，542MB，带 flbk=1 的那条；
   * 奇妙下载用 Aria2 实测能下通）。只对直链视频文件（mp4/mov/mkv/webm/m4v）生效，
   * 成功返回 true（任务已完成）；任何失败都返回 false（删掉残留文件），调用方落回
   * 原有分段/单次流程——原有逻辑一行不动。
   * r340（用户定向，引擎路由例外）：放开到全部 http/https/ftp 任务，不再只限视频——
   * 全 App 下载统一先走 Aria2（多连接/续传/进度口径一致），FTP 也由此走通
   * （aria2 内置 FTP 客户端；r339 真机实证 FTP 任务被 HTTP 流程误判 226 失败）。
   * 兜底语义不变：尝试失败返回 false，原有分段/单次流程照旧接手。其余协议
   * （magnet 等）不进本函数、直接落回原有流程。flbk 试探仍只对视频（见下方候选）。
   */
  /**
   * r473：会话等待标记落到任务上（桥的 onSessionWait 回调接点）：底层单
   * 会话串行，等锁期间卡面显示「等待中」而非假的 0 速度。只在变化时
   * emitStatus 刷新卡面；清除由各收尾路径（暂停/完成/失败/取消/finally）做。
   */
  private setSessionWaiting(task: DownloadTaskInfo, waiting: boolean): void {
    if (task.sessionWaiting === waiting) {
      return;
    }
    task.sessionWaiting = waiting;
    this.emitStatus(task);
  }

  /**
   * r543：挂起待补标记落到任务上（HlsDownloader 的 onParkedWait 回调接点）：
   * 任务主体已下完、只剩挂起片等回前台补抓期间卡面显示「等待补片」而非
   * 假的 0 速度。只在变化时 emitStatus 刷新卡面；清除由各收尾路径
   * （暂停/完成/失败/取消/finally）与 sessionWaiting 同点位做。
   */
  private setParkedWaiting(task: DownloadTaskInfo, waiting: boolean): void {
    if (task.parkedWaiting === waiting) {
      return;
    }
    task.parkedWaiting = waiting;
    this.emitStatus(task);
  }

  /** 原生 Range 分块并行补齐截断半成品（连续前缀专用，见 aria2ResumeFill）。
   * 真机实证单连接逐块 1MB 补 18MB 用 59 秒（约 0.3MB/s，单连接被 CDN
   * 限速），与原生分段同口径多 worker 并行拉块（maxThreads 封顶 4，
   * 高级下载方式开着时 1）。每块 fetchRange 校验区间与总大小、写盘到
   * 对应偏移；全部补齐返回总大小。暂停/取消返回 -1；失败把文件截回
   * 原连续前缀（并行块可能已写出空洞，截回保半成品仍是连续前缀，
   * 后续续传/接管不误判），返回原大小。 */
  private async nativeRangeFill(task: DownloadTaskInfo, url: string,
    ariaTmp: string, headers: Record<string, string>,
    size: number): Promise<number> {
    logWarn(`Aria2 下载提前结束（应为 ${task.totalSize}，实际 ${size}，` +
      `缺 ${task.totalSize - size}），原生 Range 并行补齐: ${task.fileName}`);
    const fd: number = fs.openSync(ariaTmp,
      fs.OpenMode.READ_WRITE).fd;
    const CHUNK: number = 256 * 1024;
    let nextFrom: number = size;
    let filled: number = 0;
    let firstErrorMsg: string = '';
    const threadSetting: number = SettingsStore.getInstance().maxThreads;
    const workerCount: number = SettingsStore.getInstance().advanceDownloadMethod ?
      1 : Math.max(1, Math.min(4, threadSetting));
    const workers: Promise<void>[] = [];
    for (let w = 0; w < workerCount; w++) {
      workers.push((async (): Promise<void> => {
        while (firstErrorMsg.length === 0) {
          if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
            return;
          }
          const from: number = nextFrom;
          if (from >= task.totalSize) {
            return;
          }
          const to: number = Math.min(task.totalSize - 1, from + CHUNK - 1);
          nextFrom = to + 1;
          const expected: number = to - from + 1;
          try {
            // r813：缩短 206 子区间逐段续拉本块剩余，不留空洞
            let offset: number = from;
            while (offset <= to) {
              const buffer: ArrayBuffer = await HttpClient.fetchRange(url, offset, to,
                headers, undefined, '', task.totalSize);
              if (buffer.byteLength <= 0 || buffer.byteLength > to - offset + 1) {
                throw new Error(`Range 补齐长度不符（区间 ${offset}-${to}，实际 ${buffer.byteLength}）`);
              }
              let written: number = 0;
              while (written < buffer.byteLength) {
                const n: number = fs.writeSync(fd, buffer,
                  { offset: offset + written, length: buffer.byteLength - written });
                if (n <= 0) {
                  throw new Error('Range 补齐写盘零写入');
                }
                written += n;
              }
              offset += buffer.byteLength;
            }
            filled += expected;
            task.downloadedSize = size + filled;
            this.emitProgress(task, false);
            await SpeedLimiter.getInstance().throttle(task.id, task.url, expected);
          } catch (e) {
            if (firstErrorMsg.length === 0) {
              firstErrorMsg = e instanceof Error ? e.message : `${e}`;
            }
            return;
          }
        }
      })());
    }
    try {
      await Promise.all(workers);
    } finally {
      fs.closeSync(fd);
    }
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      // 并行块可能已写出空洞：截回原前缀，暂停续传仍按连续前缀接管
      try { fs.truncateSync(ariaTmp, size); } catch (e) { /* 忽略 */ }
      task.downloadedSize = size;
      return -1;
    }
    if (firstErrorMsg.length > 0 || size + filled < task.totalSize) {
      try { fs.truncateSync(ariaTmp, size); } catch (e) { /* 忽略 */ }
      task.downloadedSize = size;
      logWarn(`原生 Range 并行补齐失败，保留半成品 ${size} B: ` +
        `${firstErrorMsg.length > 0 ? firstErrorMsg : '补齐不完整'}`);
      return size;
    }
    logInfo(`原生 Range 并行补齐完成（${task.totalSize} B）: ${task.fileName}`);
    return task.totalSize;
  }

  /**
   * aria2 自报完成但文件截断（实际 < 声明总大小）时原地续传补齐：
   * 保留半成品，continue=true 按已有字节 Range 续，最多 3 轮；
   * 每轮无进展（大小没涨）即停，交调用方判动态内容/落回流程。
   * 返回补齐后的文件大小；被暂停/取消返回 -1（半成品保留，
   * 调用方交引擎尾巴对账）。续传轮次失败不抛错、保留半成品。
   */
  private async aria2ResumeFill(task: DownloadTaskInfo,
    bridge: typeof import('./Aria2Bridge'), url: string, ariaTmp: string,
    headers: Record<string, string>, runKey: string,
    size: number, contiguous: boolean = false): Promise<number> {
    // 截断判完成后 .aria2 控制文件已被 aria2 删除，此时再调 aria2 续传
    // 会因 allow-overwrite=false 报错误码 13「文件已存在」无进展（真机
    // .hap 两次实证）。单连接半成品是连续前缀，改原生 Range 分块追加
    // 补齐；多分片半成品可能有空洞，只在有控制文件时走 aria2 续。
    if (contiguous && !fs.accessSync(`${ariaTmp}.aria2`)) {
      return this.nativeRangeFill(task, url, ariaTmp, headers, size);
    }
    let current: number = size;
    for (let round: number = 1; round <= 3 && current < task.totalSize; round++) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        return -1;
      }
      const baseline: number = current;
      logWarn(`Aria2 下载提前结束（应为 ${task.totalSize}，实际 ${current}，` +
        `缺 ${task.totalSize - current}），保留半成品续传补齐第 ${round} 轮: ${task.fileName}`);
      try {
        await bridge.download(url, ariaTmp, headers, undefined,
          (completed: number, total: number): void => {
            task.downloadedSize = Math.max(completed, baseline);
            // r936：aria2 totalLength 是本响应声明总量，大于已有
            // totalSize 时采信较大值（已有值可能被流式进度估算污染
            // 成偏小值，拿它核对会把截断文件判成下完）；小于已有值
            // 不下调，收尾核对+复探判定动态内容。
            if (total > 0 && total > task.totalSize) {
              task.totalSize = total;
            }
            this.emitProgress(task, false);
          }, runKey,
          (waiting: boolean): void => {
            this.setSessionWaiting(task, waiting);
          },
          this.effectiveAria2LimitKBps(task),
          DownloadEngine.isOneDriveHost(url), undefined, true, contiguous);
      } catch (e) {
        this.setSessionWaiting(task, false);
        if (bridge.isAria2Cancelled(e as Error)) {
          logInfo(`Aria2 续传补齐已被取消，半成品保留待对账: ${task.fileName}`);
          return -1;
        }
        logWarn(`Aria2 续传补齐第 ${round} 轮失败，保留半成品: ${(e as Error).message}`);
      }
      this.setSessionWaiting(task, false);
      try {
        current = fs.statSync(ariaTmp).size;
      } catch (e) {
        return current;
      }
      if (current >= task.totalSize) {
        logInfo(`Aria2 续传补齐完成（${current} B）: ${task.fileName}`);
        break;
      }
      if (current <= baseline) {
        logWarn(`Aria2 续传补齐第 ${round} 轮无进展（仍 ${current} B），停止续传: ${task.fileName}`);
        break;
      }
    }
    return current;
  }

  /** r887：Aria2 直链慢速自适应。aria2 在途改不了 split/连接数，
   * 持续慢速（10 秒两窗低于每连接约 48KB/s、总速封顶 512KB/s）时
   * 取消本轮、退避后以减半连接数 continue 续传（控制文件在才取消，
   * 防多分片空洞半成品按字节续损坏）；降后 20 秒复核总速跌超 35%
   * 则恢复原连接数且本轮不再降。OneDrive/googlevideo 靠多连接叠速
   * 不降；非视频本就单连接不进自适应。每次重开换新取消键，旧键的
   * 取消标记不误伤新一轮；用户暂停/取消优先于自适应取消。 */
  private async downloadAria2Adaptive(task: DownloadTaskInfo,
    bridge: typeof import('./Aria2Bridge'), cand: string, ariaTmp: string,
    headers: Record<string, string>, isVideo: boolean,
    initialRunKey: string, resumeBaseline: number): Promise<Aria2AdaptiveResult> {
    const result: Aria2AdaptiveResult = new Aria2AdaptiveResult();
    result.runKey = initialRunKey;
    result.completedFloor = resumeBaseline;
    const settings: SettingsStore = SettingsStore.getInstance();
    let connLimit: number = isVideo ?
      Math.max(1, Math.min(settings.aria2Split, settings.aria2MaxConnectionPerServer)) : 1;
    const adaptiveEnabled: boolean = isVideo && connLimit > 1 &&
      !DownloadEngine.isOneDriveHost(cand) && !DownloadEngine.isGoogleVideoUrl(cand) &&
      !this.slowLimitIntentional(task);
    let backoffLevel: number = 0;
    let dropDisabled: boolean = false;
    let beforeLimit: number = 0;
    let beforeSpeed: number = 0;
    let restoreCheckPending: boolean = false;
    while (true) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        result.cancelled = true;
        return result;
      }
      // 每轮新取消键并登记，暂停/取消/删除按当前键掐断
      this.directRunCounter++;
      const runKey: string = `${task.id}#${this.directRunCounter}`;
      result.runKey = runKey;
      this.directRunKeys.set(task.id, runKey);
      let pendingLimit: number = 0;
      let pendingRestore: boolean = false;
      let waitingSession: boolean = false;
      let attemptStartAt: number = Date.now();
      let lastSampleAt: number = attemptStartAt;
      // 速度只认 aria2 实报 completed（续传基线可能是预分配文件大小，
      // 拿它当采样起点会把正常速度误判成 0）；首报前不采样。
      let lastCompleted: number = -1;
      let lastSampleBytes: number = -1;
      let slowStreak: number = 0;
      let monitorActive: boolean = true;
      const monitor = (): void => {
        if (!monitorActive || !adaptiveEnabled || pendingLimit > 0) {
          return;
        }
        const now: number = Date.now();
        if (waitingSession || lastCompleted < 0) {
          // 等会话/首报前不计时，拿到会话后从实报字节重新采样
          attemptStartAt = now;
          lastSampleAt = now;
          lastSampleBytes = lastCompleted;
        } else if (lastSampleBytes < 0) {
          lastSampleAt = now;
          lastSampleBytes = lastCompleted;
        } else if (now - lastSampleAt >= 10000 &&
          !this.pauseFlags.has(task.id) && !this.cancelFlags.has(task.id)) {
          const elapsed: number = now - lastSampleAt;
          const curBytes: number = lastCompleted;
          const speed: number = Math.floor(
            Math.max(0, curBytes - lastSampleBytes) * 1000 / elapsed);
          lastSampleAt = now;
          lastSampleBytes = curBytes;
          const remaining: number = task.totalSize > 0 ?
            task.totalSize - curBytes : Number.MAX_SAFE_INTEGER;
          if (restoreCheckPending && now - attemptStartAt >= 20000) {
            restoreCheckPending = false;
            if (beforeSpeed > 128 * 1024 && speed < beforeSpeed * 0.65) {
              pendingLimit = beforeLimit;
              pendingRestore = true;
              logWarn(`[r887] Aria2 降连接后总速明显跌落（${Math.round(beforeSpeed / 1024)}→` +
                `${Math.round(speed / 1024)} KB/s），恢复 ${beforeLimit} 连接且本轮不再降: ${task.fileName}`);
              bridge.cancelDownload(runKey);
              return;
            }
            logInfo(`[r887] Aria2 降连接复核通过（降前 ${Math.round(beforeSpeed / 1024)} KB/s，` +
              `降后 ${Math.round(speed / 1024)} KB/s，现 ${connLimit} 连接）: ${task.fileName}`);
            slowStreak = 0;
          } else if (!dropDisabled && connLimit > 1 && remaining > 8 * 1024 * 1024) {
            const slowLine: number = Math.min(512 * 1024, connLimit * 48 * 1024);
            if (speed < slowLine) {
              slowStreak++;
            } else {
              slowStreak = 0;
            }
            if (slowStreak >= 2) {
              if (fs.accessSync(`${ariaTmp}.aria2`)) {
                beforeLimit = connLimit;
                beforeSpeed = speed;
                pendingLimit = Math.max(1, Math.ceil(connLimit / 2));
                logWarn(`[r887] Aria2 持续慢速 ${Math.round(speed / 1024)} KB/s，` +
                  `连接 ${connLimit}→${pendingLimit}，取消续传降连接: ${task.fileName}`);
                bridge.cancelDownload(runKey);
                return;
              }
              // 无控制文件取消续传可能把空洞当已下：不降，等控制文件落盘再判
              slowStreak = 1;
            }
          }
        }
        if (monitorActive) {
          setTimeout(monitor, 1000);
        }
      };
      if (adaptiveEnabled) {
        setTimeout(monitor, 1000);
      }
      try {
        await bridge.download(cand, ariaTmp, headers, undefined,
          (completed: number, total: number): void => {
            if (completed > lastCompleted) {
              lastCompleted = completed;
            }
            if (completed > result.completedFloor) {
              result.completedFloor = completed;
            }
            task.downloadedSize = Math.max(completed, resumeBaseline,
              result.completedFloor);
            // r936：同续传补齐口径——aria2 totalLength 大于已有
            // totalSize 时采信较大值供完成核对，不下调已有值。
            if (total > 0 && total > task.totalSize) {
              if (task.totalSize > 0) {
                logInfo(`[r936] aria2 totalLength=${total} 大于已有总大小 ` +
                  `${task.totalSize}，完成核对改按 ${total}: ${task.fileName}`);
              }
              task.totalSize = total;
            }
            this.emitProgress(task, false);
          }, runKey,
          (waiting: boolean): void => {
            waitingSession = waiting;
            this.setSessionWaiting(task, waiting);
          },
          this.effectiveAria2LimitKBps(task),
          DownloadEngine.isOneDriveHost(cand), undefined, true, !isVideo,
          connLimit, backoffLevel > 0 ? Math.min(15, 5 * backoffLevel) : 0);
        monitorActive = false;
        result.ok = true;
        return result;
      } catch (e) {
        monitorActive = false;
        const err: Error = e instanceof Error ? e : new Error(`${e}`);
        if (bridge.isAria2Cancelled(err)) {
          if (pendingLimit > 0 && !this.pauseFlags.has(task.id) &&
            !this.cancelFlags.has(task.id)) {
            // 自适应取消：退避后以新连接数续传同一候选
            connLimit = pendingLimit;
            if (pendingRestore) {
              dropDisabled = true;
              backoffLevel = 0;
              await DownloadEngine.sleep(2000);
            } else {
              backoffLevel++;
              restoreCheckPending = true;
              const waitMs: number = Math.min(20000,
                5000 * Math.pow(2, backoffLevel - 1));
              logWarn(`[r887] Aria2 慢速退避 ${Math.round(waitMs / 1000)} 秒后以 ` +
                `${connLimit} 连接续传（退避等级 ${backoffLevel}）: ${task.fileName}`);
              await DownloadEngine.sleep(waitMs);
            }
            continue;
          }
          result.cancelled = true;
          return result;
        }
        result.error = err.message;
        return result;
      }
    }
  }

  private async tryAria2DirectVideo(task: DownloadTaskInfo): Promise<boolean> {
    try {
      return await this.tryAria2DirectVideoInner(task);
    } finally {
      // 593修复(1608)：直链运行结束注销 runKey，不长期累积失效键
      this.directRunKeys.delete(task.id);
    }
  }

  private async tryAria2DirectVideoInner(task: DownloadTaskInfo): Promise<boolean> {
    const lowerUrl: string = task.url.toLowerCase();
    if (!lowerUrl.startsWith('http://') && !lowerUrl.startsWith('https://') &&
      !lowerUrl.startsWith('ftp://')) {
      return false;
    }
    const lower: string = task.url.split('?')[0].toLowerCase();
    const isVideo: boolean = lower.endsWith('.mp4') || lower.endsWith('.mov') ||
      lower.endsWith('.mkv') || lower.endsWith('.webm') || lower.endsWith('.m4v');
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      return false;
    }
    let bridge: typeof import('./Aria2Bridge') | null = null;
    if (DownloadEngine.aria2Bridge !== undefined) {
      bridge = DownloadEngine.aria2Bridge;
    } else {
      try {
        bridge = await import('./Aria2Bridge');
        DownloadEngine.aria2Bridge = bridge;
      } catch (e) {
        logWarn(`Aria2 桥接加载失败，MP4 直链走原有流程: ${(e as Error).message}`);
        DownloadEngine.aria2Bridge = null;
        return false;
      }
    }
    if (!bridge) {
      return false;
    }
    const headers: Record<string, string> = HttpClient.downloadHeaders(
      task.referer, task.cookies, task.additionalHeaders, task.url);
    // r252：MP4 直链先试带 flbk=1 的地址（奇妙下载用 Aria2 实测能下通完整视频的正是这形式），
    // 再试原地址；两个都失败才落回原有流程。地址里已有 flbk= 就只试一次。
    // r340：flbk 试探只对视频保留（上方逻辑一字不动）；非视频只试原地址一次——
    // 给普通文件乱加参数会污染带签名的链接。
    let candidates: string[];
    if (isVideo) {
      const flbkUrl: string = task.url.includes('flbk=')
        ? task.url
        : task.url + (task.url.includes('?') ? '&flbk=1' : '?flbk=1');
      candidates = flbkUrl === task.url ? [task.url] : [flbkUrl, task.url];
    } else {
      candidates = [task.url];
    }
    // r465：本轮直链下载先登记新的取消键（任务id#代次），候选循环内各次
    // 尝试共用此键，暂停/取消/删除按它一键掐断在途下载；下一轮（续传/重试）
    // 进到这里会换新键，已被取消的旧键不会复用到新一轮、也不会误伤它。
    this.directRunCounter++;
    let runKey: string = `${task.id}#${this.directRunCounter}`;
    this.directRunKeys.set(task.id, runKey);
    // r631：Aria2 直链下到临时子目录（.aria2 伴随文件随之隔离），校验
    // 通过才 moveTo 成品路径对外暴露；历史半成品在成品路径的先迁入
    // 临时目录（含 .aria2 控制文件）保续传。
    const ariaTmp: string = `${TempDirs.taskTempDir(task)}/direct.tmp`;
    // 原生分段半成品可能有空洞（后段已下、前段未满）：迁给 aria2 按
    // 文件大小 Range 续会把空洞当已下、成品损坏。非连续前缀不迁移，
    // aria2 在临时路径新下，分段进度留待下一轮原生续补。
    let segmentedHoles: boolean = false;
    if (task.segments.length > 0) {
      const sortedSegs: SegmentInfo[] = task.segments.slice()
        .sort((a: SegmentInfo, b: SegmentInfo): number => a.start - b.start);
      let prefixOpen: boolean = false;
      for (const seg of sortedSegs) {
        if (prefixOpen && seg.downloaded > 0) {
          segmentedHoles = true;
        }
        if (seg.downloaded < seg.end - seg.start + 1) {
          prefixOpen = true;
        }
      }
    }
    try {
      if (!fs.accessSync(ariaTmp) && fs.accessSync(task.filePath) &&
        !DownloadEngine.hasValidArtifact(task, task.filePath) &&
        task.downloadedSize <= 0) {
        // 成品路径已有非本任务产物文件：不迁移不覆盖，落回原有流程判读
        logWarn(`成品路径已被其他文件占用: ${task.filePath}`);
      } else if (!segmentedHoles &&
        !fs.accessSync(ariaTmp) && fs.accessSync(task.filePath)) {
        TempDirs.moveTo(task.filePath, ariaTmp);
        try {
          TempDirs.moveTo(`${task.filePath}.aria2`, `${ariaTmp}.aria2`);
        } catch (e) {
          // 无控制文件就按已有字节续（aria2 continue 口径）
        }
      }
    } catch (e) {
      // 迁不进来就让 aria2 在临时路径新下，不阻塞
    }
    // r639：恢复基线——已有半成品字节数（文件大小，分片乱序写时为最高
    // 偏移近似）。进度回调不得低于基线回退（aria2 续传确认前可能先报 0，
    // 曾触发「进度单位 94289920→0 重下重置」）；半成品已达总大小直接走
    // 成功收尾（allow-overwrite=false 下 aria2 会报文件已存在）；超过总
    // 大小说明内容已变，删掉重下。
    let resumeBaseline: number = 0;
    try {
      if (fs.accessSync(ariaTmp)) {
        resumeBaseline = fs.statSync(ariaTmp).size;
      }
    } catch (e) {
      resumeBaseline = 0;
    }
    if (resumeBaseline > 0) {
      const hasControl: boolean = fs.accessSync(`${ariaTmp}.aria2`);
      logInfo(`Aria2 直链续传: 已有半成品 ${resumeBaseline} B，控制文件${hasControl ? '在' : '缺失（按已有字节 Range 续）'}: ${task.fileName}`);
      if (task.totalSize > 0 && resumeBaseline > task.totalSize) {
        logWarn(`Aria2 半成品大于总大小（${resumeBaseline}>${task.totalSize}），内容已变，删掉重下: ${task.fileName}`);
        try { fs.unlinkSync(ariaTmp); } catch (e) { /* 忽略 */ }
        try { fs.unlinkSync(`${ariaTmp}.aria2`); } catch (e) { /* 忽略 */ }
        resumeBaseline = 0;
      }
    }
    // 593修复(1648)：半成品大小已满不等于下完（预分配/分片空洞），
    // 须有完成字节证据（downloadedSize 已达总量）才跳过下载直接收尾。
    let aria2Ok: boolean = false;
    if (task.totalSize > 0 && resumeBaseline === task.totalSize) {
      if (task.downloadedSize >= task.totalSize) {
        aria2Ok = true;
        logInfo(`Aria2 半成品已达总大小且有完成字节证据，跳过下载直接收尾: ${task.fileName}`);
      } else {
        logWarn(`Aria2 半成品大小已满但无完成证据（已下 ${task.downloadedSize}/${task.totalSize}），可能有分片空洞，删掉重下: ${task.fileName}`);
        try { fs.unlinkSync(ariaTmp); } catch (e) { /* 忽略 */ }
        try { fs.unlinkSync(`${ariaTmp}.aria2`); } catch (e) { /* 忽略 */ }
        resumeBaseline = 0;
        task.downloadedSize = 0;
      }
    }
    // 截断续传补齐要用成功那条候选地址（视频 flbk 形态与原址不可混续）
    let aria2Url: string = candidates[0];
    for (const cand of aria2Ok ? [] : candidates) {
      // r340：日志脱敏——FTP 地址里嵌着密码，先过 maskUrlPassword 再截断打印
      if (DownloadEngine.isOneDriveHost(cand)) {
        logInfo(`[r744] OneDrive 直链多连接下载 min-split=1M host=${hostOf(cand)}`);
      }
      logInfo(`Aria2 下载开始: ${maskUrlPassword(cand).substring(0, 100)} -> ${ariaTmp}`);
      // r887：慢速自适应（持续慢速取消续传降连接+退避，见
      // downloadAria2Adaptive）；进度口径与原直调一致。
      const adaptive: Aria2AdaptiveResult = await this.downloadAria2Adaptive(
        task, bridge, cand, ariaTmp, headers, isVideo, runKey, resumeBaseline);
      runKey = adaptive.runKey;
      if (adaptive.completedFloor > resumeBaseline) {
        resumeBaseline = adaptive.completedFloor;
      }
      if (adaptive.ok) {
        aria2Ok = true;
        aria2Url = cand;
        break;
      }
      if (adaptive.cancelled) {
        // r465：被取消键掐断（暂停/取消/删除）不是失败——不删半成品文件
        // （续传要用）、不再试下一个候选、也不落回原有流程；直接报“已处理”，
        // 由 startTask 的尾巴按暂停/取消的既有对账收尾（暂停走 onTaskPaused、
        // 取消保持 CANCELED、删除不复活）。
        // r639：暂停强摘后核对半成品与控制文件在否（native 无 pause/
        // saveSession API，等价落盘靠 auto-save-interval=5 周期保存 +
        // 恢复时 allow-overwrite=false 按字节续，见 Aria2Bridge）。
        let keptBytes: number = 0;
        try {
          if (fs.accessSync(ariaTmp)) {
            keptBytes = fs.statSync(ariaTmp).size;
          }
        } catch (err) {
          keptBytes = 0;
        }
        logInfo(`Aria2 直链下载已被取消，交引擎尾巴对账: ${task.fileName}，半成品保留 ${keptBytes} B，控制文件${fs.accessSync(`${ariaTmp}.aria2`) ? '在' : '缺失（恢复按字节续）'}`);
        return true;
      }
      {
        logWarn(`Aria2 下载失败: ${adaptive.error}`);
        // r639：候选失败绝不删已有半成品——flbk 候选在恢复轮失败曾把
        // 88MB 半成品连控制文件一起删掉，下一候选从 0 重下。保留半成品
        // 给下一候选/下一轮 continue 续；只有空文件才清。
        let partialBytes: number = 0;
        try {
          if (fs.accessSync(ariaTmp)) {
            partialBytes = fs.statSync(ariaTmp).size;
          }
        } catch (err) {
          logWarn(`Aria2 候选失败后读取半成品异常，保留半成品及控制文件待续传重试: ${task.fileName}，${(err as Error).message}`);
          partialBytes = Math.max(resumeBaseline, 1);
        }
        if (partialBytes > 0) {
          resumeBaseline = Math.max(resumeBaseline, partialBytes);
          logInfo(`Aria2 候选失败保留半成品 ${partialBytes} B 供续传: ${task.fileName}`);
        } else {
          try {
            fs.unlinkSync(ariaTmp);
          } catch (err) {
            // 残留文件删不掉也不阻塞
          }
          try {
            fs.unlinkSync(`${ariaTmp}.aria2`);
          } catch (err) {
            // 伴随控制文件没有就算了
          }
        }
      }
    }
    // r473：候选循环结束 = 本轮 aria2 阶段结束（被取消的已在 catch 里提前
    // 返回、走收尾对账）：无论成功还是落回兜底流程，等待标记到此为止——
    // 兜底的 ArkTS 分段/单次是真并行，不能带着「等待中」继续跑。
    this.setSessionWaiting(task, false);
    if (!aria2Ok) {
      if (resumeBaseline > 0) {
        // r639：已有半成品时不落回分段/单次流程（那条路不认 direct.tmp，
        // 会从 0 覆盖重下）；抛错走自动重试，下一轮 Aria2 continue 续。
        // 半成品可能有分片空洞，也不能转交单次 Range 追加。
        throw new Error(`Aria2 直链失败但保留半成品 ${resumeBaseline} B 待续传重试`);
      }
      logWarn(`Aria2 下载失败，落回原有流程`);
      return false;
    }
    let size: number = 0;
    try {
      size = fs.statSync(ariaTmp).size;
    } catch (e) {
      logWarn(`Aria2 下载完成但文件不存在，落回原有流程`);
      return false;
    }
    if (size <= 0) {
      logWarn(`Aria2 下载完成但文件是空的，落回原有流程`);
      try {
        fs.unlinkSync(ariaTmp);
      } catch (e) {
        // 忽略
      }
      return false;
    }
    // r936：总大小全程未知（探测超时+aria2 未报 totalLength）时，
    // 落位前复探一次 Content-Length 补已知总量再核对；探不到仍按
    // 未知放行不误杀。视频跳过：flbk 候选与原址大小口径可能不同，
    // 其总量以 aria2 totalLength/候选大小为准（已在上方采信）。
    if (task.totalSize <= 0 && !isVideo) {
      const probedTotal: number = await this.probeKnownTotal(task);
      if (probedTotal > 0) {
        task.totalSize = probedTotal;
      }
    }
    if (task.totalSize > 0 && size !== task.totalSize) {
      // aria2 自报完成但文件比声明小 = 提前结束（真机 .hap 直链：
      // 应为 29718885、实际 11613499，服务器响应被截断 aria2 却判
      // 完成）。实际大小是连续前缀，先保留半成品用 aria2 continue
      // 续传补齐，不删文件落回原流程从头重下。
      if (size < task.totalSize) {
        size = await this.aria2ResumeFill(task, bridge, aria2Url, ariaTmp,
          headers, runKey, size, !isVideo);
        if (size < 0) {
          // 续传中被暂停/取消：半成品保留，交引擎尾巴对账
          return true;
        }
      }
    }
    if (task.totalSize > 0 && size !== task.totalSize) {
      // r432：大小不符先判是不是动态内容（同一地址每次返回大小都变）——是就接受
      // 已下完的文件；不是（复探大小没变、真截断）才落回原有流程。
      const acceptDynamic: boolean = await this.acceptUnstableSize(task, size, 'Aria2 下载');
      if (!acceptDynamic) {
        if (size < task.totalSize) {
          // 续传补齐仍截断：保留半成品（落回流程完成时统一清临时，
          // 失败重试时 aria2 还能接着续），不删了从头重下。
          logWarn(`[r936] 大小不一致 downloaded=${size} total=${task.totalSize} ` +
            `判失败重试（Aria2 续传补齐后仍截断，保留半成品落回原有流程/重试续传）`);
        } else {
          logWarn(`[r936] 大小不一致 downloaded=${size} total=${task.totalSize} ` +
            `判失败重试（Aria2 文件大于声明总量，落回原有流程）`);
          try {
            fs.unlinkSync(ariaTmp);
          } catch (e) {
            // 忽略
          }
          try {
            fs.unlinkSync(`${ariaTmp}.aria2`);
          } catch (e) {
            // 忽略
          }
        }
        return false;
      }
      task.totalSize = size;
    }
    // 成功：校验通过才落位成品路径（r631）；落位前确认成品路径未被
    // 其他任务引用、且已有文件指纹与本任务产物记录一致，防覆盖他人文件。
    if (fs.accessSync(task.filePath) &&
      this.isReferencedByOtherTask(task.id, task.filePath)) {
      logWarn(`成品路径已被其他文件占用（其他任务正在引用）: ${task.filePath}`);
      return false;
    }
    if (fs.accessSync(task.filePath) &&
      DownloadEngine.artifactsOf(task).some(
        (r: ArtifactRecord): boolean => r.path === task.filePath) &&
      !DownloadEngine.hasValidArtifact(task, task.filePath)) {
      logWarn(`成品路径已被其他文件占用（产物指纹不符，文件已被替换）: ${task.filePath}`);
      return false;
    }
    try {
      TempDirs.moveTo(ariaTmp, task.filePath);
    } catch (e) {
      logWarn(`Aria2 产物落位失败，落回原有流程: ${(e as Error).message}`);
      return false;
    }
    try {
      fs.unlinkSync(`${ariaTmp}.aria2`);
    } catch (e) {
      // 伴随控制文件没有就算了
    }
    task.downloadedSize = size;
    if (task.totalSize < 0) {
      task.totalSize = size;
    }
    task.segments = [];
    if (this.store) {
      await this.store.resetSegments(task.id, []).catch((e: Error) => {
        // r782 P0：分段清库失败打日志（内存已清，重启可能残留旧分段记录）
        logWarn(`Aria2 完成清分段落库失败 ${task.fileName}: ${e.message}`);
      });
    }
    await this.persistTask(task);
    this.emitProgress(task, true);
    logInfo(`Aria2 下载完成: ${task.filePath}（${size} B）`);
    return true;
  }

  private static isOneDriveHost(url: string): boolean {
    const host: string = hostOf(url).toLowerCase();
    return host === 'microsoftpersonalcontent.com' ||
      host.endsWith('.microsoftpersonalcontent.com') ||
      host === 'onedriveusercontent.com' ||
      host.endsWith('.onedriveusercontent.com');
  }

  /**
   * 非视频直链原生优先时接管 aria2 半成品：单连接 direct.tmp 是连续
   * 前缀（无 .aria2 控制文件），分段路把它拷到成品路径并按前缀标记
   * 各段已下字节，runSegmented 只补剩余段；单次路把它挪成 single.tmp，
   * downloadSingleShot 带 Range 追加。已有分段进度/单次半成品时不接管
   * （两份半成品不可混拼），有控制文件（多分片可能有空洞）也不接管。
   */
  private async adoptAria2Partial(task: DownloadTaskInfo): Promise<void> {
    const ariaTmp: string = `${TempDirs.taskTempDir(task)}/direct.tmp`;
    let partial: number = 0;
    try {
      if (fs.accessSync(ariaTmp) && !fs.accessSync(`${ariaTmp}.aria2`)) {
        partial = fs.statSync(ariaTmp).size;
      }
    } catch (e) {
      partial = 0;
    }
    if (partial <= 0 || (task.totalSize > 0 && partial > task.totalSize)) {
      return;
    }
    if (task.segments.length > 0) {
      const segDone: number = task.segments.reduce(
        (sum: number, s: SegmentInfo): number => sum + s.downloaded, 0);
      if (segDone > 0) {
        return;
      }
      try {
        fs.copyFileSync(ariaTmp, task.filePath);
      } catch (e) {
        logWarn(`接管 Aria2 半成品拷贝失败，按原生从头下载: ${(e as Error).message}`);
        return;
      }
      for (const seg of task.segments) {
        const segSize: number = seg.end - seg.start + 1;
        seg.downloaded = Math.max(0, Math.min(segSize, partial - seg.start));
        seg.status = seg.downloaded >= segSize ?
          SegmentStatus.DONE : SegmentStatus.PENDING;
        seg.failCount = 0;
      }
      task.downloadedSize = partial;
      if (this.store) {
        await this.store.resetSegments(task.id, task.segments).catch((): void => {
          // 落库失败不阻塞下载，内存分段状态已对齐
        });
      }
      try { fs.unlinkSync(ariaTmp); } catch (e) { /* 忽略 */ }
      logInfo(`原生接管 Aria2 半成品 ${partial} B，分段续补剩余: ${task.fileName}`);
    } else {
      const singleTmp: string = `${TempDirs.taskTempDir(task)}/single.tmp`;
      if (fs.accessSync(singleTmp)) {
        return;
      }
      try {
        TempDirs.moveTo(ariaTmp, singleTmp);
        task.downloadedSize = partial;
        logInfo(`原生接管 Aria2 半成品 ${partial} B，流式 Range 追加: ${task.fileName}`);
      } catch (e) {
        logWarn(`接管 Aria2 半成品失败，按原生从头下载: ${(e as Error).message}`);
      }
    }
  }

  /** r753：是否 googlevideo 签名直链（YouTube 逐格式直链/分离音频轨） */
  static isGoogleVideoUrl(url: string): boolean {
    const host: string = hostOf(url).toLowerCase();
    return host === 'googlevideo.com' || host.endsWith('.googlevideo.com');
  }

  /** r813：PikPak 任务判定（qualityKey 存 share/file id，或直链 host） */
  static isPikPakTask(task: DownloadTaskInfo): boolean {
    if (task.qualityKey.startsWith('pikpak://share/')) {
      return true;
    }
    const host: string = hostOf(task.url).toLowerCase();
    return host === 'mypikpak.com' || host === 'mypikpak.net' ||
      host.endsWith('.mypikpak.com') || host.endsWith('.mypikpak.net');
  }

  /** r753：googlevideo 直链 query 里的 clen（文件总大小，探测被 403 时的可靠来源） */
  static googleVideoClen(url: string): number {
    const m: RegExpExecArray | null = /[?&]clen=(\d+)/.exec(url);
    if (m && m[1]) {
      const n: number = parseInt(m[1], 10);
      return isNaN(n) ? 0 : n;
    }
    return 0;
  }

  /**
   * r753：googlevideo 任务开跑前补齐——旧任务（候选没带大小/Cookie 建的）
   * 重试时按 clen 补总大小与 Range 分段，网页客户端签发的直链补浏览器
   * 登录 Cookie（年龄限制直链绑定登录会话）。UA/Referer/Origin 对齐在
   * HttpClient.buildDownloadHeaders 按 c= 现场完成。
   */
  private async prepareGoogleVideoTask(task: DownloadTaskInfo): Promise<void> {
    if (!DownloadEngine.isGoogleVideoUrl(task.url) || task.isM3u8) {
      return;
    }
    let changed: boolean = false;
    if (task.totalSize <= 0) {
      const clen: number = DownloadEngine.googleVideoClen(task.url);
      if (clen > 0) {
        task.totalSize = clen;
        changed = true;
      }
    }
    if (task.totalSize > 0 && task.segments.length === 0) {
      task.segments = DownloadEngine.splitSegments(task.totalSize);
      changed = true;
      if (this.store) {
        await this.store.saveSegments(task.id, task.segments).catch((): void => {
          // 落库失败不阻塞，内存分段已就绪
        });
      }
    }
    const clientMatch: RegExpExecArray | null = /[?&]c=([A-Za-z0-9_]+)/.exec(task.url);
    const client: string = clientMatch && clientMatch[1] ? clientMatch[1] : '';
    const isWebClient: boolean = client === 'WEB' || client === 'MWEB' ||
      client === 'WEB_EMBEDDED' || client === '';
    if (isWebClient && task.cookies.length === 0) {
      try {
        let cookie: string =
          webview.WebCookieManager.fetchCookieSync('https://www.youtube.com/');
        if (cookie.length === 0) {
          cookie = webview.WebCookieManager.fetchCookieSync('https://m.youtube.com/');
        }
        if (cookie.length > 0) {
          task.cookies = cookie;
          changed = true;
        }
      } catch (e) {
        // 取不到 Cookie 照常下载，Range+对齐 UA 仍可能放行
      }
    }
    if (changed) {
      logInfo(`YouTube 直链开跑补齐 totalSize=${task.totalSize} ` +
        `segments=${task.segments.length} cookie=${task.cookies.length > 0}: ${task.fileName}`);
      await this.persistTask(task).catch((): void => {
        // 落库失败不阻塞下载
      });
    }
  }

  /**
   * 非视频 http/https 直链原生优先：真机实证签名 CDN 对 aria2 响应
   * 截断（单连接仍约 11.6MB 提前结束，与分片无关），原生分段/流式
   * 反而完整且快（分段 4 线程并行）。有分段走 runSegmented（并行
   * Range、覆盖+大小校验、断点续传），无分段走 downloadSingleShot
   * （流式写盘、Range 试探续传、大小校验）。失败抛错由调用方落
   * aria2 兜底；暂停/取消时两条路都正常返回（尾巴对账）。
   */
  private async runNativeDirect(task: DownloadTaskInfo): Promise<void> {
    await this.adoptAria2Partial(task);
    if (task.segments.length > 0) {
      logInfo(`非视频直链原生分段优先: ${task.fileName}（${task.segments.length} 段）`);
      await this.runSegmented(task);
    } else {
      logInfo(`非视频直链原生流式优先: ${task.fileName}`);
      await this.downloadSingleShot(task);
    }
  }

  private async runOnce(task: DownloadTaskInfo): Promise<void> {
    this.metric('task_start', task);
    // r587：DASH——isMpd 不落库，重启后按后缀/正文再判定
    if (!task.isM3u8 && (task.isMpd || isMpdUrl(task.url) || looksLikeMpdText(task.playlistText))) {
      task.isMpd = true;
      this.metric('route_selected', task, 'dash');
      await DashDownloader.download(task, (t: DownloadTaskInfo): void => {
        this.emitProgress(t, false);
      });
      return;
    }
    // r751：直播录制路由——斗鱼/虎牙直播流没有总大小、不会自然结束，
    // 不能走点播管线。HLS 先探直播清单（探不到/非直播落回点播 HLS），
    // 非 HLS 的直播 FLV/虎牙无后缀流直接录制。成品写 task.filePath
    // 一份（公共 Download 落点由建任务时决定），收尾走 startTask 尾巴。
    if (task.isM3u8) {
      const livePlaylistUrl: string =
        await LiveRecorder.probeLiveHls(task as LiveRecordTask);
      if (livePlaylistUrl.length > 0) {
        this.metric('route_selected', task, 'live_hls');
        await LiveRecorder.recordHls(task as LiveRecordTask, livePlaylistUrl,
          (t: LiveRecordTask): void => {
            this.emitProgress(t as DownloadTaskInfo, false);
          });
        return;
      }
    } else if (LiveRecorder.isLiveFlv(task as LiveRecordTask)) {
      this.metric('route_selected', task, 'live_flv');
      await LiveRecorder.recordFlv(task as LiveRecordTask,
        (t: LiveRecordTask): void => {
          this.emitProgress(t as DownloadTaskInfo, false);
        });
      return;
    }
    if (task.isM3u8) {
      this.metric('route_selected', task, 'hls');
      await HlsDownloader.getInstance().start(task, {
        onProgress: (t: DownloadTaskInfo, done: number, total: number): void => {
          this.emitProgress(t, false);
        },
        onSessionWait: (t: DownloadTaskInfo, waiting: boolean): void => {
          // r473：HLS 等会话期间卡面显示「等待中」（HlsDownloader 已按轮聚合）
          this.setSessionWaiting(t, waiting);
        },
        onParkedWait: (t: DownloadTaskInfo, waiting: boolean): void => {
          // r543：HLS 只剩挂起片等回前台补抓期间卡面显示「等待补片」
          this.setParkedWaiting(t, waiting);
        },
        onAudioStage: (t: DownloadTaskInfo): void => {
          // r616：音轨阶段/片数变化刷卡面+通知（emitProgress 内 500ms 节流，
          // 通知侧另有 2s/≥1% 节流；阶段切换点 force 立即刷）
          this.emitProgress(t, t.audioDoneSegments === 0 ||
            t.audioStage === 'merge');
        },
        onComplete: (t: DownloadTaskInfo): void => {
          // 完成收尾统一由 startTask 的尾巴做（这里再收一次会重复落库/重复通知）
        },
        onFailed: (t: DownloadTaskInfo, error: string): void => {
          // 失败由 HlsDownloader 自己抛给上层，这里只记日志（回调里抛会打乱它的收尾）
          logWarn(`HLS 下载失败: ${error}`);
        }
      });
      return;
    }
    // Phase 4：有备用源的直链任务优先走原生多镜像分段（aria2 桥单 URL、
    // 不支持多 URI，见 Aria2Bridge.download 签名；用户手动加了备用源即明确意图）。
    // 探测不到大小/不支持 Range 时返回 false，落回 aria2 单源路。
    await this.prepareGoogleVideoTask(task);
    // r813/r814：PikPak 原生自适应下载（先多段、被拒切单连接、再自动探
    // 多段，见 runSegmented），不走镜像/aria2 多连接兜底
    if (DownloadEngine.isPikPakTask(task)) {
      await this.runNativeDirect(task);
      this.metric('route_selected', task, 'pikpak-adaptive');
      return;
    }
    const mirrors: string[] = DownloadEngine.parseMirrorUrls(task);
    if (mirrors.length > 0 && !task.url.toLowerCase().startsWith('ftp://')) {
      if (await this.runMirrorSegmented(task, mirrors)) {
        this.metric('route_selected', task, 'mirror');
        return;
      }
    }
    // 非视频 http/https 直链原生优先（见 runNativeDirect：aria2 被签名
    // CDN 截断、原生完整且快）；原生失败落 aria2 兜底。视频直链保持
    // aria2 多连接优先不变，FTP 只有 aria2 能下。恢复类错误（远端
    // 变化/不支持 Range/WebView 不可用/宿主占用）不落 aria2，照旧抛
    // 给 runTaskWithRecovery 处理。
    const lowerDirect: string = task.url.toLowerCase();
    const directPath: string = lowerDirect.split('?')[0];
    const isVideoDirect: boolean = directPath.endsWith('.mp4') ||
      directPath.endsWith('.mov') || directPath.endsWith('.mkv') ||
      directPath.endsWith('.webm') || directPath.endsWith('.m4v');
    let nativeError: Error | null = null;
    // r753：googlevideo 必须原生 Range 分段优先（整段 GET/aria2 多连接
    // 都被 403，11:07 真机实证），不按扩展名走视频 aria2 优先路。
    const isGoogleVideo: boolean = DownloadEngine.isGoogleVideoUrl(task.url);
    if ((!isVideoDirect || isGoogleVideo) &&
      (lowerDirect.startsWith('http://') || lowerDirect.startsWith('https://'))) {
      try {
        await this.runNativeDirect(task);
        this.metric('route_selected', task,
          task.segments.length > 0 ? 'segmented' : 'single');
        return;
      } catch (e) {
        const err: Error = e instanceof Error ? e : new Error(`${e}`);
        if (err.message.startsWith(ERR_REMOTE_CHANGED) ||
          err.message.startsWith(ERR_RANGE_UNSUPPORTED) ||
          err.message.startsWith(ERR_WEBVIEW_UNAVAILABLE) ||
          err.message.startsWith(ERR_HOST_BUSY) ||
          this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
          throw err;
        }
        if (HttpClient.isRateLimitError(err.message)) {
          // 429 限流：换引擎立即再打只会加重封禁，直接抛走退避重试
          logWarn(`非视频直链原生遇 429 限流，不换 Aria2 轰炸，走退避: ${err.message}`);
          throw err;
        }
        nativeError = err;
        logWarn(`非视频直链原生下载失败，落 Aria2 兜底: ${err.message}`);
      }
    }
    // r247：直链视频文件先试 Aria2（实测能过 CDN）；失败落回原有流程。
    // r340：aria2 尝试已放开到全部 http/https/ftp 任务（函数内按协议把关），位置不变。
    if (await this.tryAria2DirectVideo(task)) {
      this.metric('route_selected', task, 'aria2');
      return;
    }
    if (nativeError !== null) {
      // 原生已试过且 aria2 兜底也失败：抛原生错误走自动重试，
      // 不在本轮立刻重跑一遍原生（分段进度已落库，下一轮续补）
      throw nativeError;
    }
    if (task.segments.length > 0) {
      this.metric('route_selected', task, 'segmented');
      await this.runSegmented(task);
    } else {
      this.metric('route_selected', task, 'single');
      await this.downloadSingleShot(task);
    }
  }

  /** r584：暂停/取消瞬间秒断在途流式请求（不等下一块数据到达）。
   * destroy 后 requestInStream 的 reject 由 HttpClient 按 shouldStop 归类为
   * 暂停/取消，不走网络错误自动重试。无在途请求时为空操作。 */
  private killActiveStreamRequest(taskId: string, why: string): void {
    let killed: number = 0;
    const req: http.HttpRequest | undefined = this.activeStreamRequests.get(taskId);
    if (req) {
      this.activeStreamRequests.delete(taskId);
      try { req.off('dataReceive'); } catch (e) { /* 忽略 */ }
      try { req.off('dataEnd'); } catch (e) { /* 忽略 */ }
      try { req.off('dataReceiveProgress'); } catch (e) { /* 忽略 */ }
      try { req.off('headersReceive'); } catch (e) { /* 忽略 */ }
      try { req.destroy(); } catch (e) { /* 忽略 */ }
      killed++;
    }
    // r882：分段在途请求一并秒断（暂停/取消/删除/切网共用）
    const segReqs: Set<http.HttpRequest> | undefined =
      this.activeSegmentRequests.get(taskId);
    if (segReqs) {
      this.activeSegmentRequests.delete(taskId);
      segReqs.forEach((r: http.HttpRequest): void => {
        try { r.off('dataReceive'); } catch (e) { /* 忽略 */ }
        try { r.off('dataReceiveProgress'); } catch (e) { /* 忽略 */ }
        try { r.off('headersReceive'); } catch (e) { /* 忽略 */ }
        try { r.destroy(); } catch (e) { /* 忽略 */ }
        killed++;
      });
    }
    if (killed > 0) {
      logInfo(`[r882] 下载秒断: ${why} 触发，任务 ${taskId} 在途请求 ${killed} 条已 destroy`);
    }
  }

  /** r882：分段 fetchRange 登记钩子（请求创建登记、结束注销，只删自己那条）。 */
  private segmentHooks(taskId: string): FetchRangeHooks {
    return {
      onRequestReady: (req: http.HttpRequest): void => {
        let set: Set<http.HttpRequest> | undefined =
          this.activeSegmentRequests.get(taskId);
        if (!set) {
          set = new Set<http.HttpRequest>();
          this.activeSegmentRequests.set(taskId, set);
        }
        set.add(req);
      },
      onRequestDone: (req: http.HttpRequest): void => {
        const set: Set<http.HttpRequest> | undefined =
          this.activeSegmentRequests.get(taskId);
        if (set) {
          set.delete(req);
          if (set.size === 0) {
            this.activeSegmentRequests.delete(taskId);
          }
        }
      }
    };
  }

  /** 暂停一个任务 */
  async pauseTask(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    // r392：新的暂停操作作废之前记下的“收尾后继续”意图（最后一次操作为准）
    this.resumeRequested.delete(taskId);
    // r521：用户手动暂停作废宿主占用等待的延后重跑（代次删除，定时器失效）
    this.hostBusyWaits.delete(taskId);
    this.clearAutoRetry(taskId); // r629：退避等待中暂停=停自动重试
    // r605：暂停请求当场落日志——与收尾「下载已暂停（用户暂停）」配对，
    // 双任务时序里一眼分清用户动作与自动让行（旧口径只有收尾一行，
    // 还与自动暂停同文案，排查时无从定性）
    logInfo(`用户暂停请求: ${task.fileName}（当前状态 ${task.status}）`);
    if (task.status === TaskStatus.QUEUED) {
      // 排队中：直接置暂停并叫醒排队循环
      this.pauseFlags.add(taskId);
      task.status = TaskStatus.PAUSED;
      task.errorMessage = '';
      await this.persistTask(task);
      this.emitStatus(task);
      this.wakeWaiters();
      return;
    }
    if (task.status !== TaskStatus.DOWNLOADING) {
      return;
    }
    // r751：直播录制中点暂停 = 停止录制并按完成收尾（已录成品保留），
    // 不走普通暂停（直播流没有断点可续）；录制器收尾后 startTask 尾巴
    // 按完成落库/通知/进相册。
    if (LiveRecorder.isRecording(taskId)) {
      LiveRecorder.requestStop(taskId);
      return;
    }
    this.pauseFlags.add(taskId);
    // r717：置任务对象标志，流式下载 dataReceive 回调下一块即读到并停流（毫秒级暂停）
    task.isPaused = true;
    // r584：不等下一块——当场秒断在途流式请求（连接挂住没数据也立即断）
    this.killActiveStreamRequest(taskId, '暂停');
    // m3u8 也要通知 HLS 下载器停下
    HlsDownloader.getInstance().pause(taskId);
    DashDownloader.pause(taskId);
    // r465：直链任务同步掐断在途的 Aria2 下载（约 1 秒断流，不再后台下完）；
    // HLS 任务没有直链键，此调用自动跳过
    this.cancelDirectAria2Run(taskId);
    // r392：状态即时翻 PAUSED 并通知界面——不再等 worker 把在途分片排空
    // （慢 CDN 上一批要二十多秒，按钮看起来像没反应）。在途分片仍由下载器
    // 自己停下；startTask 的尾巴负责最后对账（见 onTaskPaused，日志在那边打，
    // 这里不重复打）。
    task.status = TaskStatus.PAUSED;
    task.speed = 0;
    task.audioStage = ''; task.recoveryText = ''; // r616/r626：暂停即清阶段文案
    await this.persistTask(task);
    this.emitStatus(task);
    // r574：进度通知即时标“已暂停”，不等 worker 排空后的 onTaskPaused
    DownloadNotifier.getInstance().notifyPaused(
      task.id, task.fileName, task.downloadedSize,
      task.isM3u8 ? -1 : task.totalSize,
      this.notifyBasis(task).percent).catch(() => {});
  }

  /**
   * r231：回到前台时自动续传“因 WebView 不可用而暂停”的任务。
   * 只续传带 pausedByWebView 标记的——用户手动暂停的任务绝不会带这个标记，不会被误续传。
   * 由 EntryAbility.onForeground 调。
   */
  resumeWebViewPausedTasks(): void {
    this.tasks.forEach((task: DownloadTaskInfo) => {
      if (task.pausedByWebView && task.status === TaskStatus.PAUSED) {
        task.pausedByWebView = false;
        logInfo(`回到前台，自动续传: ${task.fileName}`);
        this.startTask(task.id).catch(() => {
          // 忽略：失败原因已由 startTask 的 onTaskFailed 记录
        });
      }
    });
  }

  // ---------------- r491：单任务限速 / 定时开始 / 完成后处理 ----------------

  /**
   * r491：设置单任务限速（KB/s，0 = 取消单任务限速、跟随全局）。
   * 立即落库；任务正在下载时，SpeedLimiter 路径即时生效，aria2 直链路径在
   * 本任务下次启动时经 max-download-limit 生效（在途会话的选项改不了）。
   */
  async setTaskSpeedLimit(taskId: string, kbps: number): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    task.speedLimitKBps = Math.max(0, Math.floor(kbps));
    SpeedLimiter.getInstance().setTaskLimit(task.id, task.speedLimitKBps);
    await this.persistTask(task);
    this.emitStatus(task);
    logInfo(`单任务限速已设置: ${task.fileName} → ${task.speedLimitKBps > 0 ? `${task.speedLimitKBps} KB/s` : '不限'}`);
  }

  /** Phase 4：解析 mirrorUrlsJson（try-catch 兜底 []，空串/脏数据一并兜；
   * 只保留 http/https、去重、排除主 URL 本身）。 */
  static parseMirrorUrls(task: DownloadTaskInfo): string[] {
    const raw: string = (task.mirrorUrlsJson ?? '').trim();
    if (raw.length === 0) {
      return [];
    }
    let parsed: Object | null = null;
    try {
      parsed = JSON.parse(raw) as Object;
    } catch (e) {
      return [];
    }
    if (!Array.isArray(parsed)) {
      return [];
    }
    const out: string[] = [];
    for (const item of parsed as Object[]) {
      if (typeof item !== 'string') {
        continue;
      }
      const u: string = (item as string).trim();
      const lower: string = u.toLowerCase();
      if ((lower.startsWith('http://') || lower.startsWith('https://')) &&
        u !== task.url && !out.includes(u)) {
        out.push(u);
      }
    }
    return out;
  }

  /** Phase 4 UI 接口：给任务添加备用源。校验（trim/http(s)/无内部空白/不重复）
   * 不过返回原因串，成功返回空串。落库+发状态，下次启动（或重试）走多镜像路。 */
  async addMirrorUrl(taskId: string, url: string): Promise<string> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return '任务不存在';
    }
    const u: string = url.trim();
    const lower: string = u.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return '备用源必须是 http:// 或 https:// 链接';
    }
    if (/\s/.test(u)) {
      return '链接格式不正确：地址中间不能有空格';
    }
    if (u === task.url) {
      return '备用源与主链接相同';
    }
    const mirrors: string[] = DownloadEngine.parseMirrorUrls(task);
    if (mirrors.includes(u)) {
      return '该备用源已添加过';
    }
    mirrors.push(u);
    task.mirrorUrlsJson = JSON.stringify(mirrors);
    await this.persistTask(task);
    this.emitStatus(task);
    logInfo(`备用源已添加: ${task.fileName} 现有 ${mirrors.length} 个备用源（${hostOf(u)}）`);
    return '';
  }

  /** Phase 4 UI 接口：设/取消极速优先（priority 1/0）。落库+发状态；
   * 原生路配额即时生效（SpeedLimiter 登记更新），aria2 路下次启动时下发。 */
  async setTaskPriority(taskId: string, priority: number): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    task.priority = priority === 1 ? 1 : 0;
    if (this.slotHolders.has(taskId)) {
      SpeedLimiter.getInstance().setTaskPriority(taskId, task.priority, true);
    }
    await this.persistTask(task);
    this.emitStatus(task);
    const globalKBps: number = SettingsStore.getInstance().speedLimitKBps;
    logInfo(`极速优先${task.priority === 1 ? '已开启' : '已取消'}: ${task.fileName}` +
      (globalKBps > 0 ? `（全局限速 ${globalKBps} KB/s，极速配额 80% / 普通 20%）`
        : '（未设全局限速，配额暂不生效）'));
  }

  /** Phase 4：aria2 本轮 max-download-limit 有效值（KB/s，undefined=不下发）。
   * 配额基数取 aria2 全局上限（max-overall）与全局限速中已设的那个（前者优先）；
   * 有极速活跃时极速任务 80%、普通任务共享 20%（按活跃普通任务数均分）；
   * 单任务限速更低时以单任务为准。无配额场景保持 r491 口径。 */
  private effectiveAria2LimitKBps(task: DownloadTaskInfo): number | undefined {
    const settings: SettingsStore = SettingsStore.getInstance();
    const cap: number = settings.aria2MaxOverallDownloadLimitKBps > 0
      ? settings.aria2MaxOverallDownloadLimitKBps : settings.speedLimitKBps;
    let quota: number = 0;
    if (cap > 0 && SpeedLimiter.getInstance().hasActivePriority()) {
      if (task.priority === 1) {
        quota = Math.max(1, Math.floor(cap * 0.8));
      } else {
        let normals: number = 0;
        this.tasks.forEach((t: DownloadTaskInfo) => {
          if (t.priority !== 1 && this.slotHolders.has(t.id)) {
            normals++;
          }
        });
        quota = Math.max(1, Math.floor(cap * 0.2 / Math.max(1, normals)));
      }
      logInfo(`优先级配额: ${task.fileName} priority=${task.priority} 本轮 aria2 限速 ${quota} KB/s（基数 ${cap} KB/s）`);
    }
    if (task.speedLimitKBps > 0 && quota > 0) {
      return Math.min(task.speedLimitKBps, quota);
    }
    if (quota > 0) {
      return quota;
    }
    return task.speedLimitKBps > 0 ? task.speedLimitKBps : undefined;
  }

  /** Phase 4：多镜像分段下载。先逐源探测（主源优先）拿总大小+Range 支持；
   * 拿不到返回 false 落回 aria2 单源。分段复用已有 segments（续传兼容），
   * 无分段时按 8MB 切（上限 64 段）。分片轮询分配各源、并发封顶 4。 */
  /** 593修复(2096)：镜像源请求头——跨 origin 不继承主源 Cookie/附加头 */
  private static headersForSource(task: DownloadTaskInfo, sourceUrl: string): Record<string, string> {
    const sameOrigin: boolean = originOf(sourceUrl) === originOf(task.url) &&
      originOf(sourceUrl).length > 0;
    return HttpClient.buildDownloadHeaders(task.referer,
      sameOrigin ? task.cookies : '',
      sameOrigin ? task.additionalHeaders : '', sourceUrl);
  }

  private async runMirrorSegmented(task: DownloadTaskInfo, mirrors: string[]): Promise<boolean> {
    const sources: string[] = [task.url, ...mirrors];
    // 593修复(2135)+残余：逐源探测验证长度与强 ETag 一致性；无强 ETag
    // 或与基准不一致的源剔除，无法确认一致性时禁止多源拼接、落回单源。
    // 已有分段（续传）同样逐源探测，不跳过。
    let total: number = task.totalSize;
    let baseEtag: string = task.etag;
    const usable: string[] = [];
    for (const src of sources) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id) ||
        !this.tasks.has(task.id)) {
        return false;
      }
      try {
        const probe = await HttpClient.probe(src,
          DownloadEngine.headersForSource(task, src));
        if (probe.totalSize <= 0) {
          logWarn(`多镜像剔除 ${hostOf(src)}：文件大小未知`);
          continue;
        }
        if (total > 0 && probe.totalSize !== total) {
          logWarn(`多镜像剔除 ${hostOf(src)}：文件大小不一致，期望 ${total}，实际 ${probe.totalSize}`);
          continue;
        }
        if (!probe.acceptRanges) {
          logWarn(`多镜像剔除 ${hostOf(src)}：不支持 Range`);
          continue;
        }
        const etag: string = probe.etag;
        const strong: boolean = etag.length > 0 && !etag.startsWith('W/');
        if (baseEtag.length > 0 && !baseEtag.startsWith('W/')) {
          if (!strong || etag !== baseEtag) {
            logWarn(`多镜像剔除 ${hostOf(src)}：ETag 不一致`);
            continue;
          }
        } else if (usable.length === 0 && src === task.url) {
          // 主源作基准：记录其强 ETag（弱/无则后续源无法确认一致性）
          if (strong) {
            baseEtag = etag;
            task.etag = etag;
            task.lastModified = probe.lastModified;
          }
        } else if (!strong || baseEtag.length === 0 || baseEtag.startsWith('W/') ||
          etag !== baseEtag) {
          logWarn(`多镜像剔除 ${hostOf(src)}：无强 ETag 或与基准不一致，拒绝多源拼接`);
          continue;
        }
        if (total <= 0) {
          total = probe.totalSize;
        }
        usable.push(src);
      } catch (e) {
        logWarn(`多镜像探测失败，剔除 ${hostOf(src)}: ${(e as Error).message}`);
      }
    }
    if (usable.length < 2 || total <= 0) {
      logWarn(`多镜像无可用源，落回单源路: ${task.fileName}`);
      return false;
    }
    task.totalSize = total;
    if (task.segments.length === 0) {
      const segTarget: number = 8 * 1024 * 1024;
      const count: number = Math.min(64, Math.max(1, Math.ceil(total / segTarget)));
      const segSize: number = Math.ceil(total / count);
      const segs: SegmentInfo[] = [];
      for (let i: number = 0; i < count; i++) {
        segs.push(new SegmentInfo(i, i * segSize, Math.min(total - 1, (i + 1) * segSize - 1)));
      }
      task.segments = segs;
      if (this.store) {
        await this.store.resetSegments(task.id, segs).catch((e: Error) => {
          // r782 P0：分段落库失败打日志，内存分段继续本轮、重启按无分段重探
          logWarn(`多镜像分段落库失败 ${task.fileName}: ${e.message}`);
        });
      }
    }
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id) ||
      !this.tasks.has(task.id)) {
      return false;
    }
    await this.persistTask(task);
    logInfo(`多镜像下载: ${task.fileName} 共 ${usable.length} 源（${usable.map((u: string): string => hostOf(u)).join('/')}）` +
      `，${task.segments.length} 分段轮询，并发封顶 4`);
    await this.runSegmented(task, new MirrorScheduler(usable));
    return true;
  }

  /**
   * r491：给任务设定时开始（毫秒时间戳）。只接受未在下载的任务：
   * 排队中的先按 pauseTask 的排队口径停进 PAUSED；失败的转 PAUSED（顺带挡掉
   * 自动重试——其回调只认 FAILED 态）。到点由 checkScheduledTasks 拉起。
   */
  async setTaskSchedule(taskId: string, atMs: number): Promise<boolean> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return false;
    }
    if (!Number.isFinite(atMs) || atMs <= 0) {
      return false;
    }
    if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.COMPLETED ||
      task.status === TaskStatus.CANCELED) {
      return false;
    }
    this.scheduleClearRequested.delete(taskId);
    task.scheduledAt = atMs;
    if (task.status === TaskStatus.QUEUED) {
      this.pauseFlags.add(taskId);
      task.status = TaskStatus.PAUSED;
      task.errorMessage = '';
      await this.persistTask(task);
      this.emitStatus(task);
      this.wakeWaiters();
    } else {
      if (task.status === TaskStatus.FAILED) {
        task.status = TaskStatus.PAUSED;
      }
      await this.persistTask(task);
      this.emitStatus(task);
    }
    this.syncScheduleTimer();
    logInfo(`已设定时开始: ${task.fileName} → ${new Date(atMs).toLocaleString()}`);
    return true;
  }

  /** r491：取消定时开始（任务保持已暂停，用户可手动开始） */
  async clearTaskSchedule(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || task.scheduledAt <= 0) {
      return;
    }
    this.scheduleClearRequested.add(taskId);
    task.scheduledAt = 0;
    await this.persistTask(task);
    this.emitStatus(task);
    this.syncScheduleTimer();
    logInfo(`已取消定时开始: ${task.fileName}`);
  }

  /**
   * r491：到期检查（init 补跑 + 30 秒轮询共用）。逐个任务先清标记落库、再启动、
   * 再发一条“定时下载已开始”通知——先清后启保证每个任务只被拉起一次，
   * 哪怕 startTask 内部因仅 Wi-Fi 等原因没跑起来，也不会每 30 秒重复打扰。
   */
  private checkScheduledTasks(): void {
    if (this.scheduleChecking) {
      return;
    }
    this.scheduleChecking = true;
    const now: number = Date.now();
    const due: Array<DownloadTaskInfo> = [];
    const dueAt: Map<string, number> = new Map<string, number>();
    this.tasks.forEach((task: DownloadTaskInfo) => {
      if (task.scheduledAt > 0 && task.scheduledAt <= now && task.status === TaskStatus.PAUSED) {
        due.push(task);
        dueAt.set(task.id, task.scheduledAt);
      }
    });
    const run: () => Promise<void> = async (): Promise<void> => {
      try {
        for (const snapshot of due) {
          // 593修复(2204)：执行前复核任务存在/状态/定时时间未变/未被取消
          const task: DownloadTaskInfo | undefined = this.tasks.get(snapshot.id);
          if (!task || task.status !== TaskStatus.PAUSED ||
            task.scheduledAt !== (dueAt.get(snapshot.id) ?? -1) ||
            this.scheduleClearRequested.has(task.id)) {
            continue;
          }
          this.scheduleClearRequested.delete(task.id);
          task.scheduledAt = 0;
          await this.persistTask(task);
          this.emitStatus(task);
          logInfo(`定时开始到期，自动启动: ${task.fileName}`);
          DownloadNotifier.getInstance().notifyScheduledStart(task.id, task.fileName).catch(() => {
            // 忽略：通知发不出不影响下载本身
          });
          this.startTask(task.id).catch(() => {
            // 忽略：失败原因已由 startTask 内部记录
          });
        }
      } finally {
        this.scheduleChecking = false;
      }
    };
    run().catch(() => {
      this.scheduleChecking = false;
    });
  }

  /**
   * r491：下载完成后的文件后处理（完成链末尾调用，在自动移入公共目录之后、
   * 相册登记之前——登记用的是归位后的最终路径）：
   * 1. 「按类型分类」开着：把文件移入其所在目录下的分类子文件夹（同目录
   *    rename，重名加序号不覆盖；失败留原地记日志，任务保持已完成）；
   * 2. 「自动解压 ZIP」开着且文件是 .zip：在（分类后的）同目录解压到同名
   *    文件夹——即先归位到「压缩包」再就地解压，解压文件夹与原包同处。
   *    解压前先校验条目防路径穿越；失败保留原包、任务不标失败、只记日志。
   */
  private async postProcessCompletedFile(task: DownloadTaskInfo): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.categorizeByType && !settings.autoUnzipZip) {
      return;
    }
    if (!this.tasks.has(task.id)) {
      return;
    }
    let exists: boolean = false;
    try {
      exists = fs.accessSync(task.filePath);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      logWarn(`完成后处理跳过（文件不存在）: ${task.filePath}`);
      return;
    }
    // 1. 分类归位
    if (settings.categorizeByType) {
      const parent: string = parentDirOf(task.filePath);
      if (parent.length > 0) {
        const category: string = categoryOfFile(task.fileName);
        const targetDir: string = `${parent}/${category}`;
        if (ensureDir(targetDir)) {
          const dest: string = uniqueFilePath(targetDir, task.fileName);
          const originalPath: string = task.filePath;
          const originalArtifacts: string = task.artifactPathsJson;
          try {
            if (dest !== originalPath) {
              fs.renameSync(originalPath, dest);
              task.filePath = dest;
              DownloadEngine.recordArtifact(task, dest, 'primary');
              DownloadEngine.removeArtifactRecord(task, originalPath);
              try {
                await this.persistTask(task);
              } catch (persistErr) {
                // 落库失败回滚文件与记录，任务仍指向原地
                task.filePath = originalPath;
                task.artifactPathsJson = originalArtifacts;
                try {
                  fs.renameSync(dest, originalPath);
                } catch (rollbackErr) {
                  logWarn(`分类移动回滚失败: ${(rollbackErr as Error).message}`);
                }
                logWarn(`按类型分类落库失败，已回滚原地: ${task.fileName}: ${(persistErr as Error).message}`);
                return;
              }
              this.emitStatus(task);
              logInfo(`已按类型分类: ${task.fileName} → ${category}/`);
            }
          } catch (e) {
            logWarn(`按类型分类移动失败（文件留在原地）: ${task.fileName}: ${(e as Error).message}`);
          }
        } else {
          logWarn(`按类型分类失败（建不出分类目录）: ${targetDir}`);
        }
      }
    }
    // 2. 自动解压 ZIP（在归位后的位置就地解压）
    if (settings.autoUnzipZip && extOfFile(task.fileName) === 'zip') {
      const parent: string = parentDirOf(task.filePath);
      if (parent.length === 0) {
        return;
      }
      const unsafe: string = await findUnsafeZipEntry(task.filePath);
      if (unsafe.length > 0) {
        logWarn(`自动解压已拒绝（路径穿越防护）: ${task.fileName}: ${unsafe}`);
        return;
      }
      const folderName: string = task.fileName.substring(0, task.fileName.length - 4);
      const destDir: string = uniqueDirPath(parent, folderName.length > 0 ? folderName : '未命名压缩包');
      if (!ensureDir(destDir)) {
        logWarn(`自动解压失败（建不出目标文件夹）: ${destDir}`);
        return;
      }
      const err: string = await unzipZipTo(task.filePath, destDir);
      if (err.length > 0) {
        logWarn(`自动解压失败（原包保留、任务仍为已完成）: ${task.fileName}: ${err}`);
      }
    }
  }

  /** 登记任务产物并落库（ImageExtensionFixer 改名重试落库等外部入口） */
  async recordTaskArtifact(taskId: string, path: string, kind: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      throw new Error('任务不存在');
    }
    if (!DownloadEngine.recordArtifact(task, path, kind)) {
      throw new Error(`产物登记失败: ${path}`);
    }
    await this.persistTask(task);
  }

  /** 路径是否被其他任务引用（正本或产物记录） */
  private isReferencedByOtherTask(taskId: string, path: string): boolean {
    let referenced: boolean = false;
    this.tasks.forEach((t: DownloadTaskInfo): void => {
      if (referenced || t.id === taskId) {
        return;
      }
      if (t.filePath === path) {
        referenced = true;
        return;
      }
      for (const rec of DownloadEngine.artifactsOf(t)) {
        if (rec.path === path) {
          referenced = true;
          return;
        }
      }
    });
    return referenced;
  }

  /** 正本文件是否已被替换（有产物记录但指纹对不上） */
  private primaryReplaced(task: DownloadTaskInfo, path: string): boolean {
    const hasRecord: boolean = DownloadEngine.artifactsOf(task)
      .some((r: ArtifactRecord): boolean => r.path === path);
    return hasRecord && !DownloadEngine.hasValidArtifact(task, path);
  }

  /** 取消一个任务（删文件） */
  async cancelTask(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    // r392：取消作废“收尾后继续”意图，任务不能被 finally 重新拉起
    this.resumeRequested.delete(taskId);
    this.dedupeSkipStart.delete(taskId);
    this.clearAutoRetry(taskId); // r629
    this.cancelFlags.add(taskId);
    this.pauseFlags.add(taskId);
    // r717：置任务对象标志，流式下载 dataReceive 回调下一块即读到并停流（毫秒级）
    task.isCanceled = true;
    task.isPaused = true;
    // r584：同暂停口径，当场秒断在途流式请求
    this.killActiveStreamRequest(taskId, '取消');
    // r751：直播录制一并请求停止（isCanceled 已置位，录制器抛取消收尾）
    if (LiveRecorder.isRecording(taskId)) {
      LiveRecorder.requestStop(taskId);
    }
    HlsDownloader.getInstance().cancel(taskId);
    DashDownloader.cancel(taskId);
    // r465：直链任务同步掐断在途的 Aria2 下载（同 pauseTask 口径）
    this.cancelDirectAria2Run(taskId);
    this.wakeWaiters();
    task.sessionWaiting = false; task.parkedWaiting = false; task.audioStage = ''; task.recoveryText = ''; // r473/r626：收尾清阶段标记
    task.status = TaskStatus.CANCELED;
    await this.persistTask(task);
    this.emitStatus(task);
    this.refreshBackgroundState();
    DownloadNotifier.getInstance().cancel(taskId).catch(() => {
      // 忽略
    });
    // 593修复(2416)：只删确认归属本任务的正本，他人引用/指纹不符跳过
    if (this.isReferencedByOtherTask(taskId, task.filePath)) {
      logWarn(`取消任务跳过被其他任务引用的正本: ${task.filePath}`);
    } else if (this.primaryReplaced(task, task.filePath)) {
      logWarn(`取消任务跳过指纹对不上的正本（可能已被替换）: ${task.filePath}`);
    } else {
      try {
        fs.unlinkSync(task.filePath);
      } catch (e) {
        // 文件不存在就忽略
      }
    }
    // r631：取消清临时；worker 还在跑时等 startTask finally 停稳再清
    if (!this.running.has(taskId)) {
      TempDirs.cleanupTaskTemp(task, '用户取消');
    }
  }

  /** 删除一个任务（连同文件和数据库记录）；回残留提示（''=干净删完）。
   * r894：并发删同一任务去重，防第二路清临时目录/叠删 */
  async deleteTask(taskId: string): Promise<string> {
    const existing: Promise<string> | undefined = this.deletingTasks.get(taskId);
    if (existing) {
      return existing;
    }
    const run: Promise<string> = this.deleteTaskInner(taskId);
    this.deletingTasks.set(taskId, run);
    try {
      return await run;
    } finally {
      this.deletingTasks.delete(taskId);
    }
  }

  private async deleteTaskInner(taskId: string): Promise<string> {
    let residual: string = '';
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      // r640：内存无此任务（已删/仅 DB 残留）也不能只返回——删 DB 记录
      // 并按 id 物理清临时子目录，防几百 MB 半成品成僵尸占沙箱。
      if (this.store) {
        await this.store.deleteTask(taskId);
      }
      TempDirs.cleanupTaskTempById(taskId, '删除任务（无内存对象）');
      return residual;
    }
    // r392：删除作废“收尾后继续”意图，已删任务绝不能被 finally 重新拉起
    this.resumeRequested.delete(taskId);
    this.clearAutoRetry(taskId); // r629
    // 正在跑的任务：只设标志，不能在这里清。
    // 以前设完立刻 delete，worker 循环里 `pauseFlags.has()` 就永远为 false，
    // 用户删掉任务后它还会把剩下的分段全下完（写进已 unlink 的 fd，纯耗流量和电）。
    // 标志统一由 startTask 的 finally 在下载真正停下来之后清理。
    const wasRunning: boolean = this.running.has(taskId);
    if (wasRunning) {
      this.cancelFlags.add(taskId);
      this.pauseFlags.add(taskId);
      task.isCanceled = true; // r640：同 cancelTask 口径，流式回调下一块即停
      task.isPaused = true;
      // r640：单次流式在途请求一并秒断（此前删除只掐 HLS/DASH/Aria2，
      // singleShot 直链还会对着已删临时目录继续写）
      this.killActiveStreamRequest(taskId, '删除');
      // r782 P0：直播删任务联动停录（此前只置 isCanceled，HLS 轮询/FLV 流
      // 还会对着已删正本继续写）；先 requestStop 再等录制退出才删文件
      if (LiveRecorder.isRecording(taskId)) {
        LiveRecorder.requestStop(taskId);
      }
      HlsDownloader.getInstance().cancel(taskId);
    DashDownloader.cancel(taskId);
      // r465：直链任务同步掐断在途的 Aria2 下载，别让它对着已删文件白下
      this.cancelDirectAria2Run(taskId);
      this.wakeWaiters();
    }
    // r783：UI 先移除——取消标志/requestStop 已置位后立即从任务表摘除并
    // emitRemoved，卡片当场消失；直播停录等待/删库/删文件在后台继续，
    // 文件仍等录制退出后才删。emitProgress/emitStatus 已有 tasks.has
    // 守卫，摘除后迟到进度/状态不会把卡片推回列表。
    this.tasks.delete(taskId);
    this.emitRemoved(taskId);
    if (wasRunning && LiveRecorder.isRecording(taskId)) {
      // 等录制循环退出释放 fd/连接后才删文件（r783：UI 已先移除，
      // 这里后台等到底不设上限——在途分片请求未返回时绝不先删文件；
      // 轮询等待可打断后正常停录为 100ms 级检查间隔）
      const waitStart: number = Date.now();
      while (LiveRecorder.isRecording(taskId) || this.running.has(taskId)) {
        await new Promise<void>((resolve: () => void) => {
          setTimeout(resolve, 50);
        });
        if (Date.now() - waitStart > 15000 && (Date.now() - waitStart) % 15000 < 60) {
          logWarn(`删除直播任务等停录中（已等 ${Math.round((Date.now() - waitStart) / 1000)}s）: ${task.fileName}`);
        }
      }
      logInfo(`删除直播任务已停录: ${task.fileName} 等待${Date.now() - waitStart}ms`);
    }
    this.tasks.delete(taskId);
    if (!wasRunning) {
      // 排队/暂停态没有 worker 在跑，直接清；否则会留在集合里越积越多
      this.pauseFlags.delete(taskId);
      this.cancelFlags.delete(taskId);
    }
    this.lastEmitTime.delete(taskId);
    this.lastEmitBytes.delete(taskId);
    this.recoveryBaselineBytes.delete(taskId); // r630
    this.notifyPctFloor.delete(taskId);
    this.notifyUnitsSeen.delete(taskId);
    this.notifyBasisLogged.delete(taskId);
    const pendingEmit: number | undefined = this.pendingEmitTimers.get(taskId);
    if (pendingEmit !== undefined) {
      clearTimeout(pendingEmit);
      this.pendingEmitTimers.delete(taskId);
    }
    // r342：速度窗口采样与历史一并清，并立即落盘防止文件里的旧条目复活
    this.starting.delete(taskId);
    this.htmlLandingRetried.delete(taskId);
    this.webPageSourceUrls.delete(taskId);
    this.directRunKeys.delete(taskId);
    this.scheduleClearRequested.delete(taskId);
    this.moveInFlight.delete(taskId);
    this.youtubeMergeGuards.delete(taskId);
    this.speedSamples.delete(taskId);
    this.speedHistory.delete(taskId);
    this.speedHistoryEmitCounts.delete(taskId);
    this.speedHistoryAnchors.delete(taskId);
    this.flushSpeedHistory();
    SpeedLimiter.getInstance().clear(taskId);
    // r535：HLS 的 browserOnly 落盘标记随任务删除一并清理（标记文件由
    // HlsDownloader 自管，这里只调它的清理入口）
    HlsDownloader.getInstance().clearPersistedBrowserOnlyMark(task);
    // r543：挂起/暂存状态（内存表 + 暂存文件）随任务删除一并清理
    HlsDownloader.getInstance().clearParkedState(task);
    DownloadNotifier.getInstance().cancel(taskId).catch(() => {
      // 忽略
    });
    if (this.store) {
      try {
        await this.store.deleteTask(taskId);
      } catch (e) {
        // r894：删库失败中止删文件并上报，防重启后记录复活但文件已没
        logWarn(`删除任务数据库记录失败，中止删文件: ${(e as Error).message}`);
        throw new Error('删除任务记录失败，文件已保留');
      }
    }
    // 删磁盘文件：只删产物记录确认归属本任务的文件（593修复2416），
    // 不再按文件名推算公共副本/同名 MP4，防误删他人/用户文件。
    // 默认下载位置是沙箱（文件管理器看不到），用户点过“导出”后公共目录里会多一份同名副本；
    // 以前只删本体，导出的副本就留在文件管理器里，看起来像“删了文件还在”。
    // r634：正本在 App 私有沙箱（或公共目录），直接按路径删即可。相册那份由
    // deleteGalleryCopies 走 MediaAssetChangeRequest.deleteAssets 单独从媒体库删除。
    if (this.isReferencedByOtherTask(taskId, task.filePath)) {
      residual = '文件被其他任务引用，已保留';
      logWarn(`删除任务跳过被其他任务引用的正本: ${task.filePath}`);
    } else if (DownloadEngine.artifactFileState(task, task.filePath) === 'missing') {
      logInfo(`删除任务：正本文件已不存在，跳过: ${task.filePath}`);
    } else if (this.primaryReplaced(task, task.filePath)) {
      residual = '文件可能已被替换，已保留';
      logWarn(`删除任务跳过指纹对不上的正本（可能已被替换）: ${task.filePath}`);
    } else {
      DownloadEngine.deleteFileIfExists(task.filePath);
    }
    for (const rec of DownloadEngine.artifactsOf(task)) {
      if (rec.path === task.filePath) {
        continue;
      }
      if (this.isReferencedByOtherTask(taskId, rec.path)) {
        logWarn(`删除任务跳过被其他任务引用的产物: ${rec.path}`);
        continue;
      }
      const state: string = DownloadEngine.artifactFileState(task, rec.path);
      if (state === 'missing') {
        logInfo(`删除任务：产物文件已不存在，跳过陈旧记录: ${rec.path}`);
        continue;
      }
      if (state !== 'valid') {
        logWarn(`删除任务跳过指纹对不上的产物记录（可能已被替换）: ${rec.path}`);
        continue;
      }
      DownloadEngine.deleteFileIfExists(rec.path);
    }
    // r631：删除清临时子目录+历史残留；worker 在跑时 finally 停稳再清
    if (!wasRunning) {
      TempDirs.cleanupTaskTemp(task, '删除任务');
    }
    this.emitRemoved(taskId);
    this.refreshBackgroundState();
    return residual;
  }

  // ---------------- r751：产物记录（artifactPathsJson） ----------------

  /** 解析任务产物记录；脏数据一律按空表处理 */
  private static artifactsOf(task: DownloadTaskInfo): ArtifactRecord[] {
    try {
      const parsed: Object = JSON.parse(task.artifactPathsJson) as Object;
      if (!Array.isArray(parsed)) {
        return [];
      }
      const out: ArtifactRecord[] = [];
      for (const item of parsed as Object[]) {
        const rec: ArtifactRecord = item as ArtifactRecord;
        if (typeof rec.path === 'string' && rec.path.length > 0 &&
          typeof rec.size === 'number' && typeof rec.mtime === 'number' &&
          typeof rec.kind === 'string') {
          out.push({ path: rec.path, size: rec.size, mtime: rec.mtime, kind: rec.kind });
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  /** 登记产物指纹（路径+大小+mtime+种类）；文件不存在/非普通文件返回 false */
  private static recordArtifact(task: DownloadTaskInfo, path: string, kind: string): boolean {
    if (path.length === 0) {
      return false;
    }
    try {
      const stat: fs.Stat = fs.statSync(path);
      if (!stat.isFile()) {
        return false;
      }
      const list: ArtifactRecord[] = DownloadEngine.artifactsOf(task)
        .filter((r: ArtifactRecord): boolean => r.path !== path);
      list.push({ path: path, size: stat.size, mtime: stat.mtime, kind: kind });
      task.artifactPathsJson = JSON.stringify(list);
      return true;
    } catch (e) {
      return false;
    }
  }

  /** 摘除产物记录（正本路径不摘）；无此记录返回 false */
  private static removeArtifactRecord(task: DownloadTaskInfo, path: string): boolean {
    if (path.length === 0 || path === task.filePath) {
      return false;
    }
    const before: ArtifactRecord[] = DownloadEngine.artifactsOf(task);
    const after: ArtifactRecord[] = before
      .filter((r: ArtifactRecord): boolean => r.path !== path);
    if (after.length === before.length) {
      return false;
    }
    task.artifactPathsJson = JSON.stringify(after);
    return true;
  }

  /** 产物文件状态：valid=指纹一致 / replaced=已被替换 / missing=不存在 / unknown=无记录或读不到 */
  private static artifactFileState(task: DownloadTaskInfo, path: string): string {
    let found: ArtifactRecord | null = null;
    for (const rec of DownloadEngine.artifactsOf(task)) {
      if (rec.path === path) {
        found = rec;
        break;
      }
    }
    if (found === null) {
      return 'unknown';
    }
    try {
      const stat: fs.Stat = fs.statSync(path);
      if (!stat.isFile()) {
        return 'replaced';
      }
      return stat.size === found.size && stat.mtime === found.mtime ? 'valid' : 'replaced';
    } catch (e) {
      const msg: string = (e as Error).message;
      return msg.indexOf('No such file or directory') >= 0 ? 'missing' : 'unknown';
    }
  }

  /** 该路径是否有指纹一致的产物记录 */
  private static hasValidArtifact(task: DownloadTaskInfo, path: string): boolean {
    for (const rec of DownloadEngine.artifactsOf(task)) {
      if (rec.path !== path) {
        continue;
      }
      try {
        const stat: fs.Stat = fs.statSync(path);
        return stat.isFile() && stat.size === rec.size && stat.mtime === rec.mtime;
      } catch (e) {
        return false;
      }
    }
    return false;
  }

  /** 取某类产物中指纹仍有效的路径，无则空串 */
  private static validArtifactPath(task: DownloadTaskInfo, kind: string): string {
    for (const rec of DownloadEngine.artifactsOf(task)) {
      if (rec.kind === kind && DownloadEngine.hasValidArtifact(task, rec.path)) {
        return rec.path;
      }
    }
    return '';
  }

  /** 两文件同一性判定（大小先行，头/中/尾各 64KB 采样比对）。
   * r942：旧口径全文件逐字节同步比对，大视频（GB 级）一比就是
   * 主线程长卡（APP_FREEZE 嫌疑）；且 readSync offset 恒 0 实际只
   * 反复比了头部。采样口径与 sampleFingerprint 一致：同大小 +
   * 头中尾一致即判同一（副本/孤儿去重场景足够，审计已接受）。
   * 文件 ≤192KB 时三采样覆盖全文件，等价逐字节。 */
  private static filesIdentical(a: string, b: string): boolean {
    let fa: fs.File | null = null;
    let fb: fs.File | null = null;
    try {
      const sizeA: number = fs.statSync(a).size;
      const sizeB: number = fs.statSync(b).size;
      if (sizeA !== sizeB) {
        return false;
      }
      if (sizeA === 0) {
        return true;
      }
      fa = fs.openSync(a, fs.OpenMode.READ_ONLY);
      fb = fs.openSync(b, fs.OpenMode.READ_ONLY);
      const SAMPLE: number = 64 * 1024;
      const bufA: ArrayBuffer = new ArrayBuffer(SAMPLE);
      const bufB: ArrayBuffer = new ArrayBuffer(SAMPLE);
      const offsets: number[] = [
        0,
        Math.max(0, Math.floor(sizeA / 2) - Math.floor(SAMPLE / 2)),
        Math.max(0, sizeA - SAMPLE)
      ];
      for (const off of offsets) {
        const want: number = Math.min(SAMPLE, sizeA - off);
        if (want <= 0) {
          continue;
        }
        // readFully 补齐短读；offset 为文件偏移（FsIo 口径）
        const readA: number = readFully(fa.fd, bufA, want, off);
        const readB: number = readFully(fb.fd, bufB, want, off);
        if (readA !== readB || readA !== want) {
          return false;
        }
        const va: Uint8Array = new Uint8Array(bufA);
        const vb: Uint8Array = new Uint8Array(bufB);
        for (let i: number = 0; i < readA; i++) {
          if (va[i] !== vb[i]) {
            return false;
          }
        }
      }
      return true;
    } catch (e) {
      return false;
    } finally {
      if (fa !== null) {
        try { fs.closeSync(fa); } catch (e) { /* 忽略 */ }
      }
      if (fb !== null) {
        try { fs.closeSync(fb); } catch (e) { /* 忽略 */ }
      }
    }
  }

  /** 采样指纹：大小 + 头/中/尾采样 FNV 哈希（孤儿/副本同一性快速判读） */
  private static sampleFingerprint(path: string): string {
    let file: fs.File | null = null;
    try {
      const size: number = fs.statSync(path).size;
      file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      const SAMPLE: number = 8192;
      const offsets: number[] = [0,
        Math.max(0, Math.floor(size / 2) - Math.floor(SAMPLE / 2)),
        Math.max(0, size - SAMPLE)];
      let hash: number = 0x811c9dc5;
      const buf: ArrayBuffer = new ArrayBuffer(SAMPLE);
      for (const off of offsets) {
        if (off > 32 * 1024 * 1024) {
          continue;
        }
        const want: number = Math.min(SAMPLE, size - off);
        if (want <= 0) {
          continue;
        }
        // readSync 的 offset 是缓冲偏移，文件位置靠顺序读推进；采样需定位，
        // 故每段重开句柄后顺序跳读到 off（采样段至多 3 段，代价可控）
        const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
        try {
          let skipped: number = 0;
          const skipBuf: ArrayBuffer = new ArrayBuffer(64 * 1024);
          while (skipped < off) {
            const n: number = fs.readSync(f.fd, skipBuf,
              { offset: 0, length: Math.min(64 * 1024, off - skipped) });
            if (n <= 0) {
              break;
            }
            skipped += n;
          }
          const read: number = fs.readSync(f.fd, buf, { offset: 0, length: want });
          const view: Uint8Array = new Uint8Array(buf);
          for (let i: number = 0; i < read; i++) {
            hash = Math.imul(hash ^ view[i], 0x01000193);
          }
        } finally {
          fs.closeSync(f);
        }
      }
      return `${size}:${(hash >>> 0).toString(36)}`;
    } catch (e) {
      return '';
    } finally {
      if (file !== null) {
        try { fs.closeSync(file); } catch (e) { /* 忽略 */ }
      }
    }
  }

  /** 「name (1).mp4」→「name.mp4」；非编号副本名返回空串 */
  private static numberedOriginalName(name: string): string {
    const m: RegExpExecArray | null = /^(.*) \(\d+\)(\.[^.]+)?$/.exec(name);
    if (!m) {
      return '';
    }
    return `${m[1]}${m[2] ?? ''}`;
  }

  private static isImageName(name: string): boolean {
    const dot: number = name.lastIndexOf('.');
    if (dot < 0) {
      return false;
    }
    return ['jpg', 'jpeg', 'png', 'webp', 'gif', 'avif', 'bmp']
      .includes(name.substring(dot + 1).toLowerCase());
  }

  /** 沙箱媒体名（视频+图片）：正本收敛/孤儿清理的范围判定 */
  private static isSandboxMediaName(name: string): boolean {
    const dot: number = name.lastIndexOf('.');
    if (dot < 0) {
      return false;
    }
    return ['mp4', 'mkv', 'mov', 'webm', 'avi', 'ts', 'm4v',
      'jpg', 'jpeg', 'png', 'webp', 'gif', 'avif', 'bmp']
      .includes(name.substring(dot + 1).toLowerCase());
  }

  /** 地址路径带媒体直链后缀（r668：探测返回 HTML 时绕过网页嗅探按直链下） */
  private static hasDirectMediaSuffix(url: string): boolean {
    const path: string = url.split('?')[0].split('#')[0].toLowerCase();
    return /\.(mp4|mkv|webm|mov|m4v|ts|m2ts|mts|avi|flv|wmv|mpg|mpeg|3gp|ogv|m3u8|mpd|mp3|m4a|aac|flac|wav|ogg|oga|opus|wma|alac|ape|ac3|eac3)$/
      .test(path);
  }

  /** 删一个文件：不存在就跳过；删失败记一条警告（以前是静默吞掉，文件还在用户也不知道）。 */
  private static deleteFileIfExists(path: string): void {
    let exists: boolean = false;
    try {
      exists = fs.accessSync(path);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      return;
    }
    try {
      fs.unlinkSync(path);
    } catch (e) {
      logWarn(`删除文件失败: ${path}，${(e as Error).message}`);
    }
  }

  /** r626：置/清恢复中文案并刷卡面（Regrab 刷清单/重拉阶段用） */
  setRecoveryText(taskId: string, text: string): void {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || task.recoveryText === text) {
      return;
    }
    task.recoveryText = text;
    // r630：记字节基线，正常拉取越过即退出恢复态（见 emitProgress）
    if (text.length > 0) {
      this.recoveryBaselineBytes.set(taskId, task.downloadedSize);
    } else {
      this.recoveryBaselineBytes.delete(taskId);
    }
    this.emitStatus(task);
  }

  /**
   * r627：Regrab 扑空/异常判定最终失败——清恢复态（蓝字退、红字回）并
   * 发失败通知，与自动重试耗尽口径一致（此前只有 toast）。通知开关/
   * opt-out 由 DownloadNotifier 内部把关。
   * r628：红字 errorMessage 同步为 Regrab 原因（此前仍是旧失败原因，
   * 与日志/通知口径不一致），并落库防重启后回旧原因。
   */
  notifyRegrabFailed(taskId: string, reason: string): void {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    task.recoveryText = '';
    task.errorMessage = reason;
    this.emitStatus(task);
    this.persistTask(task).catch((e: Error) => {
      logWarn(`Regrab 失败原因落库失败: ${task.fileName}，${e.message}`);
    });
    logWarn(`Regrab 最终失败，正在重新拉取结束: ${task.fileName}（${reason}）`);
    TempDirs.cleanupTaskTemp(task, 'Regrab 最终失败'); // r631
    DownloadNotifier.getInstance().notifyFailed(task.id, task.fileName, reason).catch(() => {
      // 通知失败不影响任务状态
    });
  }

  /** r626：错误原文是否为 HTTP 400（清单/分片均可，词边界防 4000 误认） */
  private static isHttp400(error: string): boolean {
    return /HTTP 400(?![0-9])/.test(error);
  }

  /** 确定性 HTTP 错误码（403/404/410），无则 0；词边界防 4030 误认。 */
  private static deterministicHttpCode(error: string): number {
    const m: RegExpExecArray | null = /HTTP (403|404|410)(?![0-9])/.exec(error);
    return m ? Number(m[1]) : 0;
  }

  /**
   * 重试一个失败的任务。
   * resetCount=true 是用户手动重试（清零重试计数）；自动重试必须传 false，
   * 否则每轮都把 failCount 清回 0，日志永远是“第 1 次”，会无限重试（实机日志里就是这个现象）。
   */
  async retryTask(taskId: string, resetCount: boolean = true): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    // r762：录制任务不走引擎重试（不清计数不改状态）；手动入口提示走列表重试
    if (task.url.startsWith('youtube-sabr://')) {
      logWarn(`SABR 录制任务不走引擎重试: ${task.fileName}`);
      if (resetCount) {
        promptAction.showToast({ message: '录制任务请在下载列表点重试（先补合成，失败再重录）' });
      }
      return;
    }
    // r432：“网页无媒体”的任务重试也还是同一个网页，直接拦下（要在清 errorMessage 之前判）
    if (this.pageNoMediaTasks.has(taskId) || task.errorMessage === ERR_PAGE_NO_MEDIA) {
      logWarn(`网页无媒体的任务不重试: ${task.fileName}`);
      return;
    }
    if (resetCount) {
      // 429 冷却期内手动重试不清计数（防 1/3→2/3→1/3 反复重置轰炸服务器）；
      // 冷却已过才按手动重试清零
      if (HttpClient.rateLimitRemainingSec(task.url) > 0) {
        logWarn(`429 冷却中手动重试不清重试计数（当前第 ${task.failCount} 次）: ${task.fileName}`);
      } else {
        task.failCount = 0;
      }
    }
    task.errorMessage = '';
    if (task.recoveryText.length > 0) {
      logInfo(`正在重新拉取: ${task.fileName}（${task.recoveryText}）`);
    }
    if (!task.isM3u8) {
      for (const seg of task.segments) {
        if (seg.status === SegmentStatus.FAILED) {
          seg.status = SegmentStatus.PENDING;
          seg.downloaded = 0;
        }
      }
    }
    await this.startTask(taskId);
  }

  /**
   * r401（用户定点授权的唯一破例）：把内存里任务的下载地址换掉并落库。
   * 失败任务重试前重抓新鲜直链用——引擎只认内存对象的 url，只写库的话
   * 本次会话重试仍拿旧链接，故换链必须经这里改内存对象再 persistTask。
   */
  async updateTaskUrl(taskId: string, newUrl: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || newUrl.length === 0 || newUrl === task.url) {
      return;
    }
    task.url = newUrl;
    await this.persistTask(task);
  }

  /**
   * r545：读落库的嗅探清单正文。引擎内存里的任务列表不带正文（省内存，
   * 启动任务时才按需补读），手动重试的分流判定要用，先经这里单查；
   * 没有存量正文返回空串。
   */
  async getStoredPlaylistText(taskId: string): Promise<string> {
    if (!this.store) {
      return '';
    }
    const full: DownloadTaskInfo | null = await this.store.getTaskById(taskId);
    return full ? full.playlistText : '';
  }

  /**
   * r545：宿主嗅探 Regrab 拿到新鲜清单后落账——清单地址（与旧地址不同
   * 时才换）+ 正文一次写入并落库，playlistLoaded 置真让随后的 retryTask
   * 直接用新正文起步。续传还是整任务重下，由 HlsDownloader 的清单指纹
   * 守卫按新正文裁决（与 updateTaskUrl 换链同口径，这里不清已下计数）。
   */
  async updateTaskPlaylist(taskId: string, newUrl: string, playlistText: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || playlistText.length === 0) {
      return;
    }
    if (newUrl.length > 0 && newUrl !== task.url) {
      task.url = newUrl;
    }
    task.playlistText = playlistText;
    task.playlistLoaded = true;
    await this.persistTask(task);
  }

  /** 把任务的文件移到另一个目录（同沙箱内） */
  async moveTask(taskId: string, newDirName: string): Promise<boolean> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || !this.context || this.moveInFlight.has(taskId)) {
      return false;
    }
    this.moveInFlight.add(taskId);
    try {
      return await this.moveTaskInner(task, newDirName);
    } finally {
      this.moveInFlight.delete(taskId);
    }
  }

  private async moveTaskInner(task: DownloadTaskInfo, newDirName: string): Promise<boolean> {
    if (!this.context) {
      return false;
    }
    const safeDir: string = sanitizeFileName(newDirName);
    const dir: string = `${this.context.filesDir}/${safeDir}`;
    try {
      fs.mkdirSync(dir);
    } catch (e) {
      // 已存在
    }
    const originalPath: string = task.filePath;
    const originalArtifacts: string = task.artifactPathsJson;
    const newPath: string = `${dir}/${task.fileName}`;
    if (newPath === originalPath) {
      return true;
    }
    // 593修复(2598)：源文件不存在返回失败，不更新路径造假记录；
    // 目标已存在不覆盖。
    try {
      if (!fs.accessSync(originalPath)) {
        logWarn(`移动文件失败: 源文件不存在 ${originalPath}`);
        return false;
      }
      if (fs.accessSync(newPath)) {
        logWarn(`移动文件失败: 目标已存在 ${newPath}`);
        return false;
      }
      fs.renameSync(originalPath, newPath);
    } catch (e) {
      logWarn(`移动文件失败: ${(e as Error).message}`);
      return false;
    }
    task.filePath = newPath;
    DownloadEngine.recordArtifact(task, newPath, 'primary');
    DownloadEngine.removeArtifactRecord(task, originalPath);
    try {
      await this.persistTask(task);
    } catch (e) {
      logWarn(`移动任务记录保存失败: ${(e as Error).message}`);
      task.filePath = originalPath;
      task.artifactPathsJson = originalArtifacts;
      try {
        if (fs.accessSync(originalPath)) {
          logWarn(`移动文件回滚失败: 原路径已存在 ${originalPath}`);
        } else {
          fs.renameSync(newPath, originalPath);
        }
      } catch (rollbackErr) {
        logWarn(`移动文件回滚失败: ${(rollbackErr as Error).message}`);
      }
      return false;
    }
    this.emitStatus(task);
    return true;
  }

  /**
   * r196：导出成功后把任务指到公共副本（并删掉沙箱里的旧文件，和 M-52 自动移动一致）。
   * 这样下次点“导出”/“打开”直接认出文件已在公共目录，不再重写、不再弹选择器。
   * 只在导出的文件确实存在、且路径和任务原来指的不同时才动；删旧文件只删沙箱里的、
   * 且只删和导出文件同名的那个（导出的是转好的 mp4/m4a 时不删原文件，用户可能还要）。
   */
  async repointTaskFile(taskId: string, exportedPath: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || exportedPath.length === 0 || exportedPath === task.filePath) {
      return;
    }
    // 目标必须是有效的非空普通文件才切换正本
    try {
      const stat: fs.Stat = fs.statSync(exportedPath);
      if (!stat.isFile() || stat.size <= 0) {
        logWarn(`导出后跳过切换正本，目标不是有效的非空文件: ${exportedPath}`);
        return;
      }
    } catch (e) {
      logWarn(`导出后跳过切换正本，读取目标文件状态失败: ${exportedPath}，${(e as Error).message}`);
      return;
    }
    const original: string = task.filePath;
    const originalName: string = task.fileName;
    const originalArtifacts: string = task.artifactPathsJson;
    const exportedName: string = exportedPath.substring(exportedPath.lastIndexOf('/') + 1);
    task.filePath = exportedPath;
    if (exportedName.length > 0) {
      task.fileName = exportedName;
    }
    if (!DownloadEngine.recordArtifact(task, exportedPath, 'primary')) {
      task.filePath = original;
      task.fileName = originalName;
      task.artifactPathsJson = originalArtifacts;
      logWarn(`导出后正本产物登记失败，已回滚并保留原文件: ${exportedPath}`);
      throw new Error('导出后正本产物登记失败');
    }
    try {
      await this.persistTask(task);
    } catch (e) {
      task.filePath = original;
      task.fileName = originalName;
      task.artifactPathsJson = originalArtifacts;
      logWarn(`导出后正本持久化失败，已回滚并保留原文件: ${exportedPath}`);
      throw e as Error;
    }
    // 落库成功后才清理沙箱原件（同名、指纹一致、无他人引用）
    if (original.length > 0 && original !== exportedPath && this.context) {
      const filesDir: string = this.context.filesDir;
      const origName: string = original.substring(original.lastIndexOf('/') + 1);
      if (filesDir.length > 0 && original.startsWith(filesDir) &&
        origName === exportedName) {
        if (this.isReferencedByOtherTask(taskId, original)) {
          logWarn(`导出后跳过被其他任务引用的沙箱原文件: ${original}`);
        } else if (this.primaryReplaced(task, original)) {
          logWarn(`导出后跳过指纹对不上的沙箱原文件（可能已被替换）: ${original}`);
        } else {
          try {
            DownloadEngine.deleteFileIfExists(original);
            if (DownloadEngine.removeArtifactRecord(task, original)) {
              await this.persistTask(task).catch((err: Error): void => {
                logWarn(`导出后摘旧产物记录落库失败（删任务时按已不存在收敛）: ${err.message}`);
              });
            }
          } catch (e) {
            logWarn(`导出后清理沙箱原文件失败，保留原文件: ${original}，${(e as Error).message}`);
          }
        }
      }
    }
    this.emitStatus(task);
    logInfo(`导出后任务已指到公共副本: ${original} -> ${exportedPath}`);
  }

  /** 按设置清理 N 天前的旧下载记录（只删记录与文件） */
  async cleanupOldTasks(): Promise<number> {
    const settings: SettingsStore = SettingsStore.getInstance();
    const days: number = settings.deleteLinksAfterDays;
    if (days <= 0 || !this.store) {
      return 0;
    }
    const cutoff: number = Date.now() - days * 24 * 60 * 60 * 1000;
    let removed = 0;
    const all: DownloadTaskInfo[] = await this.store.getAllTasks(false);
    for (const snapshot of all) {
      if (snapshot.createdAt >= cutoff) {
        continue;
      }
      // 593修复(2662)：删除前复核内存最新状态，排除已恢复下载/后处理中
      const task: DownloadTaskInfo | undefined = this.tasks.get(snapshot.id);
      if (!task || task.createdAt >= cutoff) {
        continue;
      }
      if (settings.deleteOnlyFinished && task.status !== TaskStatus.COMPLETED) {
        continue;
      }
      if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.QUEUED ||
        this.running.has(task.id) || this.postProcessInFlight.has(task.id)) {
        continue;
      }
      await this.deleteTask(task.id);
      if (!this.tasks.has(task.id)) {
        removed++;
      }
    }
    if (removed > 0) {
      logInfo(`自动清理旧下载记录 ${removed} 条`);
    }
    return removed;
  }

  /** 一个任务被暂停：置为已暂停并落库，不算完成。
   * r605：reason 必填口径（默认用户暂停）——旧日志只有「下载已暂停」
   * 一行，用户主动暂停、宿主占用自动让行、后台 WebView 自动暂停三者
   * 无法区分（2026-12-14 10:51:14 双任务场景排查时无从判读 SSIS-477
   * 是谁停的）。日志带来源，后续时序分析直接定性。 */
  private async onTaskPaused(task: DownloadTaskInfo,
    reason: string = '用户暂停'): Promise<void> {
    if (!this.tasks.has(task.id) || this.cancelFlags.has(task.id)) {
      return; // r894 已删/取消中不再发暂停通知、不落库复活
    }
    task.sessionWaiting = false; task.parkedWaiting = false; task.audioStage = ''; task.recoveryText = ''; // r473/r626：收尾清阶段标记
    task.status = TaskStatus.PAUSED;
    task.speed = 0;
    task.errorMessage = '';
    await this.persistTask(task);
    if (!this.tasks.has(task.id)) {
      return;
    }
    this.emitStatus(task);
    this.refreshBackgroundState();
    DownloadNotifier.getInstance().notifyPaused(
      task.id, task.fileName, task.downloadedSize,
      task.isM3u8 ? -1 : task.totalSize,
      this.notifyBasis(task).percent).catch(() => {});
    logInfo(`下载已暂停（${reason}）: ${task.fileName}`);
  }

  /** r582：结构化遥测——只记可确证事实，route 用任务的已知类型推导，不编造实际通道。
   *  dedup 默认开，重试/分段不会把同一事件刷屏。 */
  private metric(event: MetricEvent, task: DownloadTaskInfo, route: string = '',
    durationMs: number = 0, code: string = '', dedup: boolean = true): void {
    const r: string = route.length > 0 ? route : (task.isM3u8 ? 'hls' : 'direct');
    TaskMetricsStore.getInstance().record(event, task.id, hostOf(task.url), r, durationMs, code, dedup);
  }

  /** r669/r671：读成品头部判读内容类别。媒体扩展名且头部像媒体→media；
   * HTML/JSON 中间页→html/text 待真链恢复；读失败→error。 */
  private readLandedHtml(task: DownloadTaskInfo): LandedHtml {
    const result: LandedHtml = { kind: 'unknown', html: '', readFailed: false };
    const name: string = task.fileName;
    const isMediaName: boolean =
      /\.(mp4|m4v|mov|webm|mkv|avi|flv|wmv|asf|mpg|mpeg|mpe|ts|m2ts|mts|3gp|3g2|ogv|ogg|mp3|m4a|aac|wav|flac|opus|wma|amr|ape|ac3|eac3)$/i
        .test(name);
    const baseName: string = name.replace(/^.*[\\/]/, '');
    const dot: number = baseName.lastIndexOf('.');
    const hasExt: boolean = dot > 0;
    const isTextName: boolean =
      /\.(html|htm|xhtml|txt|md|json|xml|log|csv)$/i.test(name);
    if (!isMediaName && hasExt && !isTextName) {
      result.kind = 'skip';
      return result;
    }
    let size: number = -1;
    try {
      size = fs.statSync(task.filePath).size;
    } catch (e) {
      result.kind = 'error';
      result.readFailed = true;
      logWarn(`[完成校验] task=${task.id} size=${size} class=error error=${(e as Error).message}`);
      return result;
    }
    const want: number = Math.min(size, 256 * 1024);
    let text: string = '';
    let file: fs.File | null = null;
    try {
      file = fs.openSync(task.filePath, fs.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(want);
      const read: number = fs.readSync(file.fd, buf, { offset: 0, length: want });
      if (read < want && size <= 256 * 1024) {
        result.kind = 'error';
        result.readFailed = true;
        logWarn(`成品文件读取失败：文件大小=${size}，实际读取=${read}`);
        return result;
      }
      const bytes: Uint8Array = new Uint8Array(buf);
      // gzip 魔数 1f 8b 且文件很小：多半是错误页压缩体
      if (read >= 2 && bytes[0] === 0x1f && bytes[1] === 0x8b && size < 64 * 1024) {
        result.kind = 'gzip-small';
        logWarn(`[完成校验] task=${task.id} size=${size} class=gzip-small head=`);
        return result;
      }
      text = new util.TextDecoder().decodeToString(
        new Uint8Array(buf, 0, read));
    } catch (e) {
      result.kind = 'error';
      result.readFailed = true;
      logWarn(`[完成校验] task=${task.id} size=${size} class=error error=${(e as Error).message}`);
      return result;
    } finally {
      if (file !== null) {
        try { fs.closeSync(file); } catch (e) { /* 忽略 */ }
      }
    }
    const head: string = text.trim().substring(0, 512);
    if (/<!doctype\s+html|<html|<head|<body|<title|<meta|<script|<!--/i.test(head)) {
      result.kind = 'html';
      result.html = text;
    } else if (head.startsWith('<') || head.startsWith('{') || head.startsWith('[')) {
      result.kind = 'text';
      result.html = text;
    } else if (isMediaName && size >= 1024) {
      result.kind = 'media';
    } else if (size < 1024) {
      result.kind = 'unknown-small';
      result.html = text;
    } else {
      result.kind = isMediaName ? 'media' : 'skip';
    }
    logInfo(`[完成校验] task=${task.id} size=${size} class=${result.kind} head=${head.substring(0, 80)}`);
    return result;
  }

  private isHtmlLandingStopped(task: DownloadTaskInfo): boolean {
    return task.status === TaskStatus.PAUSED ||
      task.status === TaskStatus.CANCELED ||
      this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id);
  }

  private removeHtmlLandingFile(task: DownloadTaskInfo): void {
    try {
      if (fs.accessSync(task.filePath)) {
        fs.unlinkSync(task.filePath);
      }
    } catch (e) {
      logWarn(`r669：删除 HTML 假媒体失败 task=${task.id}: ${(e as Error).message}`);
    }
  }

  /** r669/r672：HTML/JSON 中间页里提取真链重试一轮；成功返回 true */
  private async recoverHtmlLanding(task: DownloadTaskInfo, html: string): Promise<boolean> {
    if (this.isHtmlLandingStopped(task) || this.htmlLandingRetried.has(task.id)) {
      return false;
    }
    const exclude: string = task.url.trim().split('#')[0];
    const chosen: string = DownloadEngine.pickHeightMatchedMedia(
      task, html, task.referer.length > 0 ? task.referer : task.url, exclude);
    logInfo(`r672：HTML/JSON 中间页提取媒体，任务高度 ${task.qualityHeight}p，真链${chosen.length > 0 ? '已找到' : '未找到'}: ${task.fileName}`);
    if (chosen.length === 0) {
      return false;
    }
    this.htmlLandingRetried.add(task.id);
    this.webPageSourceUrls.set(task.id, task.url);
    task.webPageSourceUrl = task.url;
    logInfo(`r669：改用 HTML 内真链重试: ${maskUrlPassword(chosen).substring(0, 120)}`);
    this.removeHtmlLandingFile(task);
    task.url = chosen;
    task.isM3u8 = DownloadEngine.isHlsMediaUrl(chosen);
    await this.resetForFullRestart(task);
    await this.persistTask(task);
    await this.runOnce(task);
    if (this.isHtmlLandingStopped(task)) {
      return false;
    }
    const landed: LandedHtml = this.readLandedHtml(task);
    if (landed.readFailed) {
      logWarn(`自检A组(H29)：真链重试后无法读取成品文件 task=${task.id}`);
      return false;
    }
    if (landed.kind === 'html' || landed.kind === 'text') {
      logWarn(`r669：真链重试后仍是 HTML 中间页 task=${task.id}`);
      return false;
    }
    try {
      const size: number = fs.statSync(task.filePath).size;
      logInfo(`r669：HTML 中间页真链恢复成功 task=${task.id} size=${size}`);
    } catch (e) {
      logWarn(`自检A组(H29)：真链重试后查询成品文件失败 task=${task.id}`);
      return false;
    }
    return true;
  }

  private async onTaskCompleted(task: DownloadTaskInfo): Promise<void> {
    if (task.traceId.length > 0) {
      logInfo(`[r925] douyin trace=${task.traceId} stage=download-complete-check task=${task.id} ` +
        `downloaded=${task.downloadedSize} total=${task.totalSize}`);
    }
    task.sessionWaiting = false; task.parkedWaiting = false; task.audioStage = ''; task.recoveryText = ''; // r473/r626：收尾清阶段标记
    // r669/r671：成品内容校验——HTML/JSON 中间页先真链恢复，恢复不了
    // 判失败不登记相册；读取失败同样判失败（593修复2755）。
    if (!this.isHtmlLandingStopped(task)) {
      const landed: LandedHtml = this.readLandedHtml(task);
      if (landed.readFailed) {
        logWarn(`自检A组(H29)：下载完成校验失败，无法读取成品文件（${task.filePath}）: ${task.fileName}`);
        task.status = TaskStatus.FAILED;
        task.errorMessage = '下载完成校验失败：无法读取成品文件，请重试';
        task.speed = 0;
        this.metric('task_failed', task, '', 0, 'ERR_LANDED_UNREADABLE');
        await this.persistTask(task);
        this.emitStatus(task);
        SpeedLimiter.getInstance().clear(task.id);
        DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
        this.refreshBackgroundState();
        return;
      }
      if (landed.kind === 'html' || landed.kind === 'text') {
        const recovered: boolean = await this.recoverHtmlLanding(task, landed.html);
        if (!recovered) {
          if (this.isHtmlLandingStopped(task)) {
            return;
          }
          this.removeHtmlLandingFile(task);
          task.status = TaskStatus.FAILED;
          task.errorMessage = '下载到的不是媒体文件（站点返回非媒体内容），未登记相册';
          task.speed = 0;
          this.metric('task_failed', task, '', 0, 'ERR_HTML_LANDING');
          CapturedLinksStore.getInstance().markFailure(task.url).catch(() => {});
          await this.persistTask(task);
          this.emitStatus(task);
          SpeedLimiter.getInstance().clear(task.id);
          DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
          TempDirs.cleanupTaskTemp(task, '非媒体内容最终失败');
          logWarn(`r671：非媒体内容判失败，不登记相册: ${task.fileName}`);
          this.refreshBackgroundState();
          return;
        }
      }
    }
    // r606：落盘极小视频兜底——埋点/统计端点（如 youtube.com/measurement/follow_on）
    // 只回几十字节，却因无后缀混进抓取候选被当视频下载完成、登记相册，污染相册。
    // 视频扩展名文件 <1KB 不可能含有效 moov/mdat 盒，判为无效：删文件、判失败、
    // 不登记相册、也不把该 URL 标记成功。字幕/图片等小文件不受影响（只看视频后缀）。
    let landedSize: number = -1;
    try {
      const landedStat: fs.Stat = fs.statSync(task.filePath);
      if (!landedStat.isFile() || landedStat.size <= 0) {
        throw new Error('成品为空或非普通文件');
      }
      landedSize = landedStat.size;
      if (/\.(mp4|m4v|mkv|webm|mov|avi|flv|ts)$/i.test(task.fileName) && landedSize < 1024) {
        // r607：把极小响应体的原文 dump 进日志，用于定性——年龄门直链若仍鉴权失败，
        // googlevideo 会回一段短错误体（如探测响应/PO-token 提示），看到原文就知道下一步该补什么。
        try {
          const tinyFile: fs.File = fs.openSync(task.filePath, fs.OpenMode.READ_ONLY);
          try {
            const tinyBuf: ArrayBuffer = new ArrayBuffer(landedSize);
            fs.readSync(tinyFile.fd, tinyBuf, { offset: 0, length: landedSize });
            const tinyText: string = new util.TextDecoder().decodeToString(new Uint8Array(tinyBuf));
            logWarn(`过小响应体原文(前200字): ${tinyText.substring(0, 200)}`);
          } finally {
            fs.closeSync(tinyFile);
          }
        } catch (e) {
          logWarn(`读取过小响应体原文失败 task=${task.id}: ${(e as Error).message}`);
        }
        logWarn(`下载结果过小(${landedSize}B)，疑似埋点/无效端点，判为失败且不登记相册: ${task.fileName}`);
        try {
          fs.unlinkSync(task.filePath);
        } catch (e) {
          logWarn(`删除过小响应体失败 task=${task.id}: ${(e as Error).message}`);
        }
        task.status = TaskStatus.FAILED;
        task.errorMessage = `下载内容过小（${landedSize} 字节），疑似无效链接或网站埋点/统计端点，未登记相册`;
        task.speed = 0;
        this.metric('task_failed', task, '', 0, 'ERR_TINY_MEDIA');
        CapturedLinksStore.getInstance().markFailure(task.url).catch(() => {});
        await this.persistTask(task);
        this.emitStatus(task);
        SpeedLimiter.getInstance().clear(task.id);
        // Phase 7 防僵尸：此终态不发结果通知，进度通知必须显式撤掉
        DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
        TempDirs.cleanupTaskTemp(task, '无效内容最终失败'); // r631
        this.refreshBackgroundState();
        return;
      }
    } catch (e) {
      // 593修复(2755)：成品 stat 失败判失败，不再落库完成+成功通知
      logWarn(`自检A组(H30)：查询成品文件状态失败 task=${task.id}: ${(e as Error).message}`);
      logWarn(`下载完成校验失败：成品文件不存在、为空或不是普通文件（${task.filePath}），判为失败: ${task.fileName}`);
      task.status = TaskStatus.FAILED;
      task.errorMessage = '下载完成校验失败：成品文件不存在、为空或不是普通文件，请重试';
      task.speed = 0;
      this.metric('task_failed', task, '', 0, 'ERR_LANDED_MISSING');
      await this.persistTask(task);
      this.emitStatus(task);
      SpeedLimiter.getInstance().clear(task.id);
      DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
      this.refreshBackgroundState();
      return;
    }
    // r936：最终完成门——直链任务已知总大小时，成品大小必须与之一致
    // 才许落库完成/发完成通知。此前正常完成路径不做此核对（只有
    // 暂停排空路径走 verifyFinishedEvidence），任一通道漏检的截断
    // 文件都会在此被报完成。HLS/DASH 总量口径不同（分片合计）、
    // 直播录制无总大小、YouTube 分离音轨待合并（成品还不是最终
    // 形态），四类不进此门、原媒体校验不变；总大小未知不误杀。
    // 不一致先走 r432 复探判定动态内容，坐实不了抛错交
    // startTask 尾巴 onTaskFailed 走现有自动重试/续传，不报完成、
    // 不登记相册（半成品文件保留在成品路径，续传通道会接管/覆盖）。
    if (!task.isM3u8 && !task.isMpd && task.audioUrl.length === 0 &&
      task.liveRecordedSec <= 0 && !task.isLiveRecording &&
      task.totalSize > 0 && landedSize > 0 && landedSize !== task.totalSize) {
      const acceptDynamic: boolean =
        await this.acceptUnstableSize(task, landedSize, '完成校验');
      if (!acceptDynamic) {
        logWarn(`[r936] 大小不一致 downloaded=${landedSize} total=${task.totalSize} ` +
          `判失败重试（最终完成门核对，不报完成）: ${task.fileName}`);
        if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
          // 复探期间用户暂停/取消：抛错会被尾巴按暂停吞掉、状态卡
          // DOWNLOADING，这里直接落暂停态收尾（取消态由尾巴对账）
          task.status = TaskStatus.PAUSED;
          task.speed = 0;
          await this.persistTask(task);
          this.emitStatus(task);
          this.refreshBackgroundState();
          return;
        }
        throw new Error(`${ERR_SHORT_READ}: 下载不完整（已下 ${landedSize}，` +
          `总大小 ${task.totalSize}），判失败重试续传`);
      }
      task.totalSize = landedSize;
    }
    // 成品产物登记（指纹），登记失败判失败不冒充完成
    if (!DownloadEngine.recordArtifact(task, task.filePath, 'primary')) {
      logWarn(`自检A组(H30)：下载完成校验失败，成品登记失败（${task.filePath}）: ${task.fileName}`);
      task.status = TaskStatus.FAILED;
      task.errorMessage = '下载完成校验失败：成品登记失败，请重试';
      task.speed = 0;
      this.metric('task_failed', task, '', 0, 'ERR_LANDED_RECORD');
      await this.persistTask(task);
      this.emitStatus(task);
      SpeedLimiter.getInstance().clear(task.id);
      DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
      this.refreshBackgroundState();
      return;
    }
    if (!this.tasks.has(task.id)) {
      return;
    }
    this.metric('task_complete', task);
    CapturedLinksStore.getInstance().markSuccess(task.url).catch(() => {});
    task.status = TaskStatus.COMPLETED;
    task.speed = 0;
    // 完成时已下载就是总量：分段/单次路径都可能留下一个中间值，写死总量再落库，列表不再显示 0 B。
    if (task.totalSize > 0) {
      task.downloadedSize = task.totalSize;
    }
    await this.persistTask(task);
    if (!this.tasks.has(task.id)) {
      DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
      return; // r894 persist 期间被删：不发完成通知、不跑后处理
    }
    this.emitStatus(task);
    this.emitProgress(task, true);
    DownloadNotifier.getInstance().notifyComplete(task.id, task.fileName).catch(() => {
      // 忽略
    });
    logInfo(`下载完成: ${task.fileName}`);
    if (task.traceId.length > 0) {
      logInfo(`[r925] douyin trace=${task.traceId} stage=download-done task=${task.id} ` +
        `downloaded=${task.downloadedSize} total=${task.totalSize} failCount=${task.failCount}`);
    }
    SpeedLimiter.getInstance().clear(task.id);
    // r600：后台保活不再在合并前释放——音频合并/转码/移动/相册登记全在进程内跑，
    // 这段时间必须保持长时任务，否则 App 退到后台被冻结，音频请求永久 pending。
    // 保活刷新移到整条后处理链结束（runPostProcess 末尾）。
    // r600：后处理链独立成方法。音频合并带硬超时、每步单独兜底，
    // 任何一步卡住/失败都不再连坐相册登记（真机「无声 + 相册没视频」根因）。
    this.runPostProcess(task);
  }

  /** r600：下载完成后的收尾链。要点：
   *  ① 音频合并带硬超时，宁可保留无声原文件也不能让后处理永久挂着；
   *  ② 转码/移动/分类各自 try/catch，任一步失败仍继续下一步；
   *  ③ 相册登记独立于合并结果，任何情况下都尝试（无声视频也要能进相册）；
   *  ④ 全部结束后才刷新后台保活。 */
  private async runPostProcess(task: DownloadTaskInfo): Promise<void> {
    // r636：同步登记后处理在途（本方法未被 await，首个 await 前执行到
    // 这里），refreshBackgroundState 据此保活到整条链结束。
    this.postProcessInFlight.add(task.id);
    this.refreshBackgroundState();
    try {
    await this.mergeYoutubeAudioGuarded(task);
    try {
      await this.autoTranscodeToMp4(task);
    } catch (e) {
      logWarn(`自动转码失败，不影响后续: ${(e as Error).message}`);
    }
    try {
      await this.autoMoveToPublicDir(task);
    } catch (e) {
      logWarn(`自动移动失败，不影响后续: ${(e as Error).message}`);
    }
    try {
      await this.postProcessCompletedFile(task);
    } catch (e) {
      logWarn(`文件后处理失败，不影响相册登记: ${(e as Error).message}`);
    }
    // r624：音频/BGM 任务隔离视频后处理——不走相册登记与视频去重，
    // 按音频文件正常落盘（转码链 VIDEO_EXTS 本就不含音频扩展名）。
    const doneExt: string = extOfFile(task.fileName).toLowerCase();
    const isAudioTask: boolean = ['mp3', 'm4a', 'aac', 'ogg', 'opus', 'flac', 'wav']
      .includes(doneExt);
    if (isAudioTask) {
      logInfo(`音频/BGM 任务完成，跳过视频相册登记与去重: ${task.fileName}`);
    }
    try {
      if (!isAudioTask && this.context && this.tasks.has(task.id)) {
        // r751：成品只一份——正本在公共 Download（autoMove 已归位），
        // 相册登记同一份可见可播；图片同走此链（ImageExtensionFixer 委托）。
        if (task.fileName.toLowerCase().endsWith('.mp4')) {
          await MediaHelper.registerVideoInGallery(
            this.context as common.UIAbilityContext, task.filePath, task.fileName);
        } else if (DownloadEngine.isImageName(task.fileName)) {
          await MediaHelper.registerImageInGallery(
            this.context as common.UIAbilityContext, task.filePath, task.fileName);
        }
      }
    } catch (e) {
      logWarn(`迁移公共目录失败（保留原处）: ${(e as Error).message}`);
    }
    // r631：成品校验/合并/转码/入库全完成后清本任务临时子目录+历史残留；
    // 图片的 WebP→JPEG 转换在状态监听里异步跑，image 子目录等它 finally 自清防竞态
    TempDirs.cleanupTaskTemp(task, '下载完成',
      TempDirs.kindOf(task) === 'image' ? 'image' : '');
    // 成品已落位：清缩略图负缓存，任务卡下一次请求即生成
    // （下载中提前请求把路径毒进 missingAt 的收尾）
    ThumbnailService.invalidate(task.filePath);
    } finally {
      this.postProcessInFlight.delete(task.id);
      this.refreshBackgroundState();
    }
  }

  /**
   * r634：把单个已完成视频的正本从公共下载目录搬回 App 私有沙箱（相册那份保留）。
   * 新下载（runPostProcess 相册登记后）与存量（dedupeLegacyGalleryVideos）共用此路径。
   * 前置：task 是已完成 mp4、filePath 在公共目录、且相册映射里有这一份——三者缺一
   * 都不动，绝不删用户唯一副本。全程 best-effort，任一步失败保留原状；幂等（搬过
   * 的任务 filePath 已不在公共目录，自动跳过）。
   */
  /** r751：图片/媒体正本收敛——自动移动到公共 Download 后登记相册，
   * 只保留一份（ImageExtensionFixer.registerInGallery 委托入口）。 */
  async collapseMediaById(taskId: string): Promise<void> {
    const prev: Promise<void> = this.collapseChains.get(taskId) ?? Promise.resolve();
    const run: Promise<void> = prev.then(
      (): Promise<void> => this.collapseMediaByIdInner(taskId));
    this.collapseChains.set(taskId, run.then((): void => {}, (): void => {}));
    return run;
  }

  private async collapseMediaByIdInner(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || task.status !== TaskStatus.COMPLETED) {
      return;
    }
    await this.autoMoveToPublicDir(task);
    if (!this.context || !this.tasks.has(taskId)) {
      return;
    }
    if (DownloadEngine.isImageName(task.fileName)) {
      await MediaHelper.registerImageInGallery(
        this.context as common.UIAbilityContext, task.filePath, task.fileName);
    } else if (task.fileName.toLowerCase().endsWith('.mp4')) {
      await MediaHelper.registerVideoInGallery(
        this.context as common.UIAbilityContext, task.filePath, task.fileName);
    }
  }

  /** r751：正本改留公共 Download，此入口保留为空操作兼容旧调用 */
  private async collapseVideoToSandbox(task: DownloadTaskInfo): Promise<void> {
    return;
  }

  /**
   * r634：存量去重——老版本把视频正本放公共下载目录、又登记了相册，系统文件管理里
   * 出现「图库一份 + Download 一份」两个一样的视频。首帧后公共目录就绪时由
   * EntryAbility 调用，逐个走 collapseVideoToSandbox（与新建共用、幂等、失败保留原状）。
   */
  async dedupeLegacyGalleryVideos(): Promise<void> {
    if (this.dedupeLegacyRunning) {
      return;
    }
    this.dedupeLegacyRunning = true;
    this.postProcessInFlight.add('__dedupe_legacy__');
    this.refreshBackgroundState();
    try {
      // r735/r747/r748：存量迁移+相册补注册，标记落 preferences，
      // 完成后跳过全量扫描，失败任务定向重试。
      let done: boolean = false;
      let pendingIds: string[] = [];
      let prefs: preferences.Preferences | null = null;
      if (this.context) {
        try {
          prefs = await preferences.getPreferences(this.context, 'onedm_maintenance');
          done = (await prefs.get('legacy735_done', false)) as boolean;
          const raw: string = (await prefs.get('legacy735_pending', '[]')) as string;
          const parsed: Object = JSON.parse(raw) as Object;
          if (Array.isArray(parsed)) {
            pendingIds = (parsed as Object[])
              .filter((x: Object): boolean => typeof x === 'string') as string[];
          }
        } catch (e) {
          logWarn(`存量迁移标记读取失败，按未完成全量处理: ${(e as Error).message}`);
        }
      }
      await this.backfillGalleryStock(prefs);
      if (done && pendingIds.length === 0) {
        logInfo('存量迁移已完成（r735 标记），跳过全量扫描');
        return;
      }
      const tasks: DownloadTaskInfo[] = Array.from(this.tasks.values())
        .filter((t: DownloadTaskInfo): boolean => t.status === TaskStatus.COMPLETED &&
          (!done || pendingIds.includes(t.id)));
      if (done) {
        logInfo(`存量迁移定向重试失败任务 ${tasks.length} 个`);
      }
      const failed: string[] = [];
      for (const task of tasks) {
        try {
          await this.ensureGalleryForCollapse(task);
          await this.autoMoveToPublicDir(task);
          await this.ensureGalleryForSandbox(task);
          await this.collapseNumberedDuplicate(task);
          await this.cleanPublicOrphanCopy(task);
          if (DownloadEngine.isSandboxMediaName(task.fileName) &&
            this.context &&
            task.filePath.startsWith(
              MediaHelper.sandboxDownloadDir(this.context) + '/')) {
            failed.push(task.id);
          }
        } catch (e) {
          failed.push(task.id);
        }
      }
      await this.cleanNumberedOrphans();
      if (prefs !== null) {
        try {
          await prefs.put('legacy735_done', true);
          await prefs.put('legacy735_pending', JSON.stringify(failed));
          await prefs.flush();
          logInfo(`存量迁移标记已落盘 done=true 待重试=${failed.length}`);
        } catch (e) {
          logWarn(`存量迁移标记落盘失败，下次启动重扫: ${(e as Error).message}`);
        }
      }
    } finally {
      this.postProcessInFlight.delete('__dedupe_legacy__');
      this.dedupeLegacyRunning = false;
      this.refreshBackgroundState();
    }
  }

  /** r747/r748：存量相册补注册——已完成媒体无相册映射的补登记，
   * 标记 gallery748_done/pending，失败下次重扫。 */
  private async backfillGalleryStock(
    prefsIn: preferences.Preferences | null): Promise<void> {
    if (!this.context) {
      return;
    }
    let prefs: preferences.Preferences | null = prefsIn;
    let done: boolean = false;
    let pendingIds: string[] = [];
    try {
      if (prefs === null) {
        prefs = await preferences.getPreferences(this.context, 'onedm_maintenance');
      }
      done = (await prefs.get('gallery748_done', false)) as boolean;
      const raw: string = (await prefs.get('gallery748_pending', '[]')) as string;
      const parsed: Object = JSON.parse(raw) as Object;
      if (Array.isArray(parsed)) {
        pendingIds = (parsed as Object[])
          .filter((x: Object): boolean => typeof x === 'string') as string[];
      }
    } catch (e) {
      logWarn(`相册补注册标记读取失败，按未完成处理: ${(e as Error).message}`);
    }
    const targets: DownloadTaskInfo[] = Array.from(this.tasks.values())
      .filter((t: DownloadTaskInfo): boolean => t.status === TaskStatus.COMPLETED &&
        (DownloadEngine.isImageName(t.fileName) ||
          t.fileName.toLowerCase().endsWith('.mp4')) &&
        (!done || pendingIds.includes(t.id)));
    if (targets.length === 0) {
      return;
    }
    const granted: boolean = MediaHelper.hasGalleryWritePermission();
    logInfo(`[r748] 存量相册补注册权限 granted=${granted} targets=${targets.length}`);
    let registered: number = 0;
    let adopted: number = 0;
    let skipped: number = 0;
    const pending: string[] = [];
    for (const task of targets) {
      if (!this.tasks.has(task.id) || task.status !== TaskStatus.COMPLETED) {
        skipped++;
        continue;
      }
      let ok: boolean = false;
      try {
        const stat: fs.Stat = fs.statSync(task.filePath);
        ok = stat.isFile() && stat.size > 0;
      } catch (e) {
        ok = false;
      }
      if (!ok) {
        skipped++;
        continue;
      }
      if (MediaHelper.hasGalleryCopy(task.filePath)) {
        adopted++;
        continue;
      }
      if (MediaHelper.isInPublicDownloadDir(task.filePath)) {
        // 成品只一份：正本已在公共 Download，系统媒体扫描索引同一份，
        // 补注册复制进相册只会变双份；视为已完成不进 pending 反复重试
        skipped++;
        continue;
      }
      try {
        let doneReg: boolean = false;
        if (DownloadEngine.isImageName(task.fileName)) {
          doneReg = await MediaHelper.registerImageInGallery(
            this.context as common.UIAbilityContext, task.filePath, task.fileName);
        } else {
          const uri: string = await MediaHelper.registerVideoInGallery(
            this.context as common.UIAbilityContext, task.filePath, task.fileName);
          doneReg = uri.length > 0;
        }
        if (doneReg || MediaHelper.hasGalleryCopy(task.filePath)) {
          registered++;
        } else {
          pending.push(task.id);
        }
      } catch (e) {
        pending.push(task.id);
      }
    }
    logInfo(`[r747] 存量相册补注册完成 targets=${targets.length} registered=${registered} adopted=${adopted} skipped=${skipped} pending=${pending.length}`);
    if (prefs !== null) {
      try {
        await prefs.put('gallery748_done', true);
        await prefs.put('gallery748_pending', JSON.stringify(pending));
        await prefs.flush();
      } catch (e) {
        logWarn(`相册补注册标记落盘失败，下次重扫: ${(e as Error).message}`);
      }
    }
  }

  /** 编号副本收敛：正本是「name (1).mp4」且公共目录有同内容原名文件时，
   * 采纳原名、删编号副本（指纹一致才删）。 */
  private async collapseNumberedDuplicate(task: DownloadTaskInfo): Promise<void> {
    const originalName: string = DownloadEngine.numberedOriginalName(task.fileName);
    if (originalName.length === 0 || !this.context) {
      return;
    }
    const pubDir: string = PublicDownloadDir.resolveDir();
    if (pubDir.length === 0 || !task.filePath.startsWith(pubDir + '/')) {
      return;
    }
    const originalPath: string = `${pubDir}/${originalName}`;
    if (originalPath === task.filePath ||
      this.isReferencedByOtherTask(task.id, originalPath)) {
      return;
    }
    try {
      if (!fs.accessSync(originalPath) ||
        !DownloadEngine.filesIdentical(task.filePath, originalPath)) {
        return;
      }
    } catch (e) {
      return;
    }
    const numberedPath: string = task.filePath;
    const originalArtifacts: string = task.artifactPathsJson;
    task.filePath = originalPath;
    task.fileName = originalName;
    DownloadEngine.recordArtifact(task, originalPath, 'primary');
    try {
      await this.persistTask(task);
    } catch (e) {
      task.filePath = numberedPath;
      task.fileName = numberedPath.substring(numberedPath.lastIndexOf('/') + 1);
      task.artifactPathsJson = originalArtifacts;
      logWarn(`(n)副本收敛落库失败，保留副本重试: ${(e as Error).message}`);
      return;
    }
    try {
      await PublicDownloadDir.ensurePublicDirPath(
        this.context as common.UIAbilityContext);
      fs.unlinkSync(numberedPath);
      logInfo(`已生成(n)重复副本已清理: ${numberedPath}（与原件指纹一致）`);
    } catch (e) {
      logWarn(`(n)重复副本删除失败，下次重试: ${(e as Error).message}`);
    }
    this.emitStatus(task);
  }

  /** 公共目录无引用编号副本清理：原名文件存在且指纹一致、且无任务引用才删。
   * 593残余(3059)：不再仅按文件名+大小删，须逐字节一致并排除任务占用。 */
  private async cleanNumberedOrphans(): Promise<void> {
    if (!this.context) {
      return;
    }
    let pubDir: string = PublicDownloadDir.resolveDir();
    if (pubDir.length === 0) {
      pubDir = await PublicDownloadDir.ensurePublicDirPath(
        this.context as common.UIAbilityContext);
    }
    if (pubDir.length === 0) {
      return;
    }
    let names: string[] = [];
    try {
      names = fs.listFileSync(pubDir);
    } catch (e) {
      logWarn(`公共目录列举失败，(n)副本清理下次重试: ${(e as Error).message}`);
      return;
    }
    const referenced: Set<string> = new Set<string>();
    for (const t of this.tasks.values()) {
      referenced.add(t.filePath);
      for (const rec of DownloadEngine.artifactsOf(t)) {
        referenced.add(rec.path);
      }
    }
    for (const name of names) {
      const originalName: string = DownloadEngine.numberedOriginalName(name);
      if (originalName.length === 0) {
        continue;
      }
      const numberedPath: string = `${pubDir}/${name}`;
      const originalPath: string = `${pubDir}/${originalName}`;
      if (referenced.has(numberedPath) || referenced.has(originalPath)) {
        continue;
      }
      try {
        if (!fs.accessSync(originalPath) ||
          !DownloadEngine.filesIdentical(numberedPath, originalPath)) {
          continue;
        }
        fs.unlinkSync(numberedPath);
        logInfo(`无引用(n)重复副本已清理: ${numberedPath}（与原件指纹一致）`);
      } catch (e) {
        logWarn(`无引用(n)副本删除失败，下次重试: ${(e as Error).message}`);
      }
    }
  }

  /** 存量双份对账：成品只一份——正本已在公共 Download 时系统媒体扫描
   * 索引同一份，绝不再 register 复制进相册（旧逻辑正是双份来源之一）。
   * 已有相册副本映射的存量双份不自动删用户文件，只记日志待用户处理。 */
  private async ensureGalleryForCollapse(task: DownloadTaskInfo): Promise<void> {
    if (!this.context || task.status !== TaskStatus.COMPLETED ||
      !task.fileName.toLowerCase().endsWith('.mp4')) {
      return;
    }
    if (!MediaHelper.isInPublicDownloadDir(task.filePath)) {
      return;
    }
    if (MediaHelper.hasGalleryCopy(task.filePath)) {
      logInfo(`存量双份对账: ${task.fileName} 公共正本与相册副本并存，` +
        `不自动删，删任务时同步删副本`);
    }
  }

  private async ensureGalleryForSandbox(task: DownloadTaskInfo): Promise<void> {
    if (!this.context || MediaHelper.hasGalleryCopy(task.filePath)) {
      return;
    }
    if (MediaHelper.isInPublicDownloadDir(task.filePath)) {
      // autoMove 已归位公共 Download：只一份，不复制登记相册
      return;
    }
    try {
      const stat: fs.Stat = fs.statSync(task.filePath);
      if (!stat.isFile() || stat.size <= 0) {
        return;
      }
    } catch (e) {
      return;
    }
    if (task.fileName.toLowerCase().endsWith('.mp4')) {
      await MediaHelper.registerVideoInGallery(
        this.context as common.UIAbilityContext, task.filePath, task.fileName);
    } else if (DownloadEngine.isImageName(task.fileName)) {
      await MediaHelper.registerImageInGallery(
        this.context as common.UIAbilityContext, task.filePath, task.fileName);
    }
  }

  /** 未记录公共孤儿清理：沙箱正本与公共同名文件逐字节一致且无他人引用才删 */
  private async cleanUnrecordedPublicOrphan(task: DownloadTaskInfo): Promise<void> {
    if (!this.context) {
      return;
    }
    const pubDir: string = PublicDownloadDir.resolveDir();
    if (pubDir.length === 0) {
      return;
    }
    const orphan: string = `${pubDir}/${task.fileName}`;
    if (orphan === task.filePath ||
      this.isReferencedByOtherTask(task.id, orphan)) {
      return;
    }
    try {
      if (!fs.accessSync(orphan) || !fs.accessSync(task.filePath)) {
        return;
      }
      if (fs.statSync(orphan).size !== fs.statSync(task.filePath).size ||
        !DownloadEngine.filesIdentical(orphan, task.filePath)) {
        return;
      }
      await PublicDownloadDir.ensurePublicDirPath(
        this.context as common.UIAbilityContext);
      fs.unlinkSync(orphan);
      logInfo(`存量公共孤儿已合并清理: ${orphan}（指纹一致，只保留软件内一份）`);
    } catch (e) {
      logWarn(`存量公共孤儿清理失败，下次对账重试: ${(e as Error).message}`);
    }
  }

  /**
   * r620/r751：存量孤儿对账——只删产物记录（publicCopy/export）确认归属、
   * 指纹一致且无他人引用的公共副本；无记录时走逐字节一致的未记录清理。
   * 593残余(3059)：授权刷新后重新核验再删除。
   */
  private async cleanPublicOrphanCopy(task: DownloadTaskInfo): Promise<void> {
    if (!this.context || task.status !== TaskStatus.COMPLETED) {
      return;
    }
    if (!DownloadEngine.isSandboxMediaName(task.fileName)) {
      return;
    }
    const sandboxDir: string = MediaHelper.sandboxDownloadDir(this.context);
    if (!task.filePath.startsWith(sandboxDir + '/')) {
      return;
    }
    const recorded: ArtifactRecord[] = DownloadEngine.artifactsOf(task)
      .filter((r: ArtifactRecord): boolean =>
        (r.kind === 'publicCopy' || r.kind === 'export') && r.path !== task.filePath);
    if (recorded.length === 0) {
      await this.cleanUnrecordedPublicOrphan(task);
      return;
    }
    for (const rec of recorded) {
      if (this.isReferencedByOtherTask(task.id, rec.path) ||
        !DownloadEngine.hasValidArtifact(task, rec.path)) {
        continue;
      }
      try {
        await PublicDownloadDir.ensurePublicDirPath(
          this.context as common.UIAbilityContext);
      } catch (e) {
        logWarn(`孤儿清理前刷新公共目录授权失败，继续尝试: ${(e as Error).message}`);
      }
      // 授权刷新后重新核验指纹与引用，再删除
      if (this.isReferencedByOtherTask(task.id, rec.path) ||
        !DownloadEngine.hasValidArtifact(task, rec.path)) {
        continue;
      }
      try {
        fs.unlinkSync(rec.path);
        logInfo(`已记录公共副本已清理: ${rec.path}（正本在沙箱，只保留软件内一份）`);
        if (DownloadEngine.removeArtifactRecord(task, rec.path)) {
          await this.persistTask(task).catch((err: Error): void => {
            logWarn(`孤儿清理后摘记录落库失败（删任务时按已不存在收敛）: ${err.message}`);
          });
        }
      } catch (e) {
        logWarn(`已记录公共副本清理失败，下次对账重试: ${(e as Error).message}`);
      }
    }
  }

  /** r600：音频合并硬超时包装——杜绝后台冻结/网络挂起时 Promise 永久 pending，
   * 连坐后面的转码、移动、相册登记。超时后放弃合并、保留无声原文件继续收尾。 */
  private async mergeYoutubeAudioGuarded(task: DownloadTaskInfo): Promise<void> {
    // r604：音频已改为分片并发（与视频同策略），9.5MB 数秒内可下完；90s 兜底足够，
    // 同时保留超时 dump——若仍慢/失败，日志能暴露 aria2 底层原因。
    // （r603 的 55s 是为单连接短超时设的，已随单连接方案作废。）
    const timeoutMs: number = 90000;
    const audioOutPath: string = `${task.filePath.substring(0, task.filePath.lastIndexOf('/'))}/${task.id}_audio_guard.m4a`;
    // 593修复(3092)：合并代次令牌，超时后旧合并禁止提交文件/改任务
    const gen: number = (this.youtubeMergeGuards.get(task.id) ?? 0) + 1;
    this.youtubeMergeGuards.set(task.id, gen);
    return new Promise<void>((resolve: (v: void) => void): void => {
      let settled: boolean = false;
      const finish: () => void = (): void => {
        if (!settled) {
          settled = true;
          resolve();
        }
      };
      const timer: number = setTimeout((): void => {
        this.youtubeMergeGuards.set(task.id, gen + 1);
        logWarn(`音视频合并超时（${timeoutMs / 1000}s），放弃合并继续相册登记: ${task.fileName}`);
        try {
          import('./Aria2Bridge').then((bridge: typeof import('./Aria2Bridge')): void => {
            try { bridge.cancelDownload(`${task.id}#audio`); } catch (e) { /* 忽略 */ }
            try { bridge.dumpLogTail(audioOutPath); } catch (e) { /* 忽略 */ }
          }).catch((): void => { /* 忽略 */ });
        } catch (e) {
          // 忽略：兜底日志拿不到不影响收尾
        }
        finish();
      }, timeoutMs);
      this.mergeYoutubeAudio(task, gen).then((): void => {
        clearTimeout(timer);
        finish();
      }).catch((e: Error): void => {
        clearTimeout(timer);
        logWarn(`音视频合并异常，继续相册登记: ${(e as Error).message}`);
        finish();
      });
    });
  }

  /**
   * r598：YouTube 分离流音视频合并。视频流（无声 mp4）已下完，这里拉 audioUrl 的音频，
   * 用 FFmpeg 流复制合并成有声 mp4，替换原文件（filePath 不变，后续转码/移动/相册链路无感）。
   * 任何一步失败都只记日志、保留无声原文件，绝不阻塞下载收尾。
   */
  private async mergeYoutubeAudio(task: DownloadTaskInfo, gen: number = 0): Promise<void> {
    if (task.audioUrl.length === 0) {
      return;
    }
    if (task.isM3u8) {
      logInfo(`[YT]合并跳过 reason=SKIP_HLS file=${task.fileName}`);
      return;
    }
    if (!task.fileName.toLowerCase().endsWith('.mp4')) {
      logInfo(`[YT]合并跳过 reason=SKIP_UNSUPPORTED_CONTAINER file=${task.fileName}`);
      return;
    }
    logInfo(`[YT]合并开始 task=${task.id} file=${task.fileName} hasAudioUrl=true`);
    let videoExists: boolean = false;
    try {
      videoExists = fs.accessSync(task.filePath);
    } catch (e) {
      videoExists = false;
    }
    if (!videoExists) {
      logWarn(`音视频合并跳过：视频文件不存在 ${task.fileName}`);
      return;
    }
    const dir: string = TempDirs.taskTempDir(task); // r631：合并临时进 video/<taskId>
    const stamp: string = `${task.id}_${Date.now()}`;
    const audioPath: string = `${dir}/${stamp}.audio.m4a`;
    const outPath: string = `${dir}/${stamp}.merged.mp4`;
    const cleanTemp = (): void => {
      for (const p of [audioPath, `${audioPath}.aria2`, outPath]) {
        try {
          if (fs.accessSync(p)) {
            fs.unlinkSync(p);
          }
        } catch (e) {
          // 临时文件清理失败无所谓
        }
      }
    };
    try {
      // 音频地址与视频同源，带上同样的浏览器身份头（Referer / Cookie / UA）
      const headers: Record<string, string> = HttpClient.downloadHeaders(
        task.referer.length > 0 ? task.referer : 'https://www.youtube.com/',
        task.cookies, task.additionalHeaders, task.audioUrl);
      logInfo(`音视频合并：aria2 拉取音频 ${maskUrlPassword(task.audioUrl).substring(0, 90)}`);
      // r602：诊断音频流 URL 带了哪些参数名（不打印值），确认是否被 YouTube 加了 PO token 门槛
      // （pot / potc 等），一次定位「视频能下、音频卡死」的差异根因。
      try {
        const qMark: number = task.audioUrl.indexOf('?');
        if (qMark >= 0) {
          const keys: string[] = task.audioUrl.substring(qMark + 1)
            .split('&').map((kv: string): string => kv.split('=')[0]);
          logWarn(`音视频合并：音频URL参数名诊断=[${keys.join(',')}] 含pot=${keys.indexOf('pot') >= 0 || keys.indexOf('potc') >= 0}`);
        }
      } catch (e) {
        // 诊断失败不影响合并
      }
      // r600：音频下载从进程内原生 http 改用 aria2 通道——与视频下载同一路径。
      // 原生 http 在 App 退后台被冻结时请求永久 pending（r599 真机实证：日志止于"拉取音频"），
      // aria2 是 native 独立下载进程，后台可续跑，且内部已对 googlevideo 强制 IPv4(r599)+TLS 指纹整形。
      let bridge: typeof import('./Aria2Bridge');
      try {
        bridge = await import('./Aria2Bridge');
      } catch (bridgeErr) {
        throw new Error(`aria2 桥接不可用: ${(bridgeErr as Error).message}`);
      }
      // r604（真因修复）：音频必须和视频一样「分片并发」下载。r603 误判为"卡死"改成单连接，
      // 真机日志证实单连接只有 32KB/s（9.5MB 要 300s）；视频之所以快 52s/234MB 是因为
      // 234MB>min-split-size(20M) 触发了 16 分片并发。这里把音频按"并行小流"处理——
      // 仅把 min-split-size 降到 1M 让 9.5MB 能分片，其余走并发默认，速度应与视频同级。
      const audioCancelKey: string = `${task.id}#audio`;
      let audioErr: Error | null = null;
      for (let attempt: number = 1; attempt <= 2; attempt++) {
        try {
          await bridge.download(task.audioUrl, audioPath, headers, undefined,
            (completed: number, total: number): void => {
              logInfo(`音视频合并：音频进度 ${completed}/${total}`);
            }, audioCancelKey, undefined, undefined, true);
          audioErr = null;
          break;
        } catch (e) {
          audioErr = e as Error;
          logWarn(`[YT]音频下载失败 attempt=${attempt} msg=${audioErr.message}`);
          try { fs.unlinkSync(`${audioPath}.aria2`); } catch (err) { /* 忽略 */ }
        }
      }
      if (audioErr !== null) {
        throw audioErr;
      }
      let audioSize: number = 0;
      try {
        audioSize = fs.statSync(audioPath).size;
      } catch (e) {
        audioSize = 0;
      }
      if (audioSize < 1024) {
        throw new Error(`音频内容过小(${audioSize}B)，疑似 403`);
      }
      logInfo(`音视频合并：音频已落盘 ${audioSize}B，开始流复制合并`);
      await MediaConverter.mergeAudioVideo(task.filePath, audioPath, outPath);
      // 593修复(3092/3190)：超时/代次失效后禁止提交；产物先校验，
      // 原视频备份后落位，失败回滚保留原件，绝不先删原视频。
      if (gen !== 0 && this.youtubeMergeGuards.get(task.id) !== gen) {
        cleanTemp();
        return;
      }
      let mergedSize: number = 0;
      try {
        const mergedStat: fs.Stat = fs.statSync(outPath);
        if (!mergedStat.isFile() || mergedStat.size <= 0) {
          throw new Error('音视频合并产物无效');
        }
        mergedSize = mergedStat.size;
      } catch (e) {
        throw new Error('音视频合并产物无效');
      }
      const backupPath: string =
        `${task.filePath}.merge_backup_${Date.now()}_${Math.floor(Math.random() * 100000)}`;
      fs.renameSync(task.filePath, backupPath);
      try {
        TempDirs.moveTo(outPath, task.filePath);
        if (fs.statSync(task.filePath).size !== mergedSize) {
          throw new Error('合并成品替换后校验失败');
        }
      } catch (e) {
        try {
          if (fs.accessSync(task.filePath)) {
            fs.unlinkSync(task.filePath);
          }
          fs.renameSync(backupPath, task.filePath);
        } catch (rollbackErr) {
          logWarn(`音视频合并回滚失败，原视频备份保留于: ${backupPath}，${(rollbackErr as Error).message}`);
        }
        throw new Error(`合并成品替换失败: ${(e as Error).message}`);
      }
      try {
        fs.unlinkSync(backupPath);
      } catch (e) {
        logWarn(`音视频合并成功，原视频备份清理失败: ${(e as Error).message}`);
      }
      task.totalSize = mergedSize;
      task.downloadedSize = mergedSize;
      task.audioUrl = ''; // 合并完成，清掉避免重复合并（如重试）
      DownloadEngine.recordArtifact(task, task.filePath, 'primary');
      try {
        await this.persistTask(task);
      } catch (e) {
        logWarn(`[YT]合并成品落库失败（成品已落位，内存状态为准）: ${(e as Error).message}`);
      }
      this.emitProgress(task, true);
      logInfo(`[YT]合并成功 reason=MERGE_SUCCESS file=${task.fileName} size=${mergedSize}`);
      cleanTemp();
    } catch (e) {
      cleanTemp();
      logWarn(`[YT]合并失败 reason=MERGE_FAILED file=${task.fileName}`);
      logWarn(`音视频合并失败，保留无声视频: ${task.fileName}，${(e as Error).message}`);
    }
  }

  /**
   * r192 M-52：下载完成自动移动文件——文件还在沙箱里（下载时公共目录未确立才落沙箱），
   * 且公共目录现在已确立，就直接拷过去、删沙箱原文件、更新任务路径。
   * 静默拷（不弹保存选择器，自动的不该打扰用户）：下载本身就能直接写进公共目录，
   * 同一个目录的拷入不需要再过选择器；拷失败就留沙箱里、记一条日志，用户仍可手动导出。
   */
  private async autoMoveToPublicDir(task: DownloadTaskInfo): Promise<void> {
    if (task.status !== TaskStatus.COMPLETED || !this.tasks.has(task.id)) {
      return;
    }
    if (!this.context) {
      return;
    }
    let publicDir: string = PublicDownloadDir.resolveDir();
    if (publicDir.length === 0) {
      publicDir = await PublicDownloadDir.ensurePublicDirPath(
        this.context as common.UIAbilityContext);
      if (publicDir.length === 0 || !this.tasks.has(task.id)) {
        return;
      }
    }
    if (task.filePath.startsWith(publicDir + '/')) {
      // 已在公共目录：补登记产物指纹即可
      if (DownloadEngine.recordArtifact(task, task.filePath, 'primary')) {
        await this.persistTask(task).catch((): void => {});
      }
      return;
    }
    let srcSize: number = 0;
    try {
      const stat: fs.Stat = fs.statSync(task.filePath);
      if (!stat.isFile() || stat.size <= 0) {
        return;
      }
      srcSize = stat.size;
    } catch (e) {
      return;
    }
    // 593残余(3267)：目标冲突检测——同名已有同内容文件则采纳（删沙箱份），
    // 同名不同内容换编号名，绝不覆盖；编号原名也一并查。
    const candidates: string[] = [task.fileName];
    const originalName: string = DownloadEngine.numberedOriginalName(task.fileName);
    if (originalName.length > 0 && originalName !== task.fileName) {
      candidates.push(originalName);
    }
    for (const name of candidates) {
      const dest: string = `${publicDir}/${name}`;
      if (this.isReferencedByOtherTask(task.id, dest)) {
        continue;
      }
      try {
        if (fs.accessSync(dest) && fs.statSync(dest).size === srcSize &&
          DownloadEngine.filesIdentical(task.filePath, dest)) {
          await this.adoptExistingPublic(task, dest);
          return;
        }
      } catch (e) {
        // 继续查下一个候选
      }
    }
    if (DownloadEngine.hasValidArtifact(task, `${publicDir}/${task.fileName}`)) {
      return;
    }
    // 独占分配目标名（同名占用加编号，同步更新实际文件名在 commit 时做）
    let destName: string = task.fileName;
    const dot: number = destName.lastIndexOf('.');
    const base: string = dot > 0 ? destName.substring(0, dot) : destName;
    const ext: string = dot > 0 ? destName.substring(dot) : '';
    let n: number = 1;
    while (fs.accessSync(`${publicDir}/${destName}`) ||
      this.isReferencedByOtherTask(task.id, `${publicDir}/${destName}`)) {
      if (n > 999) {
        logWarn(`自动移动失败（已留沙箱，可手动导出）: 目标编号耗尽 ${task.fileName}`);
        return;
      }
      destName = `${base} (${n})${ext}`;
      n++;
    }
    const dest: string = `${publicDir}/${destName}`;
    const moveSpaceReason: string =
      this.checkFreeSpaceForWrite(publicDir, srcSize, '移动到公共目录');
    if (moveSpaceReason.length > 0) {
      logWarn(`自动移动拦截（已留沙箱，可清理后手动导出）: ${moveSpaceReason}`);
      return;
    }
    // 先拷到公共目录临时名校验大小，再落位正式名（593修复3267/3275）
    const tmpName: string = `.onedm-part-${task.id.replace(/[^a-zA-Z0-9]/g, '')}-${Date.now()}`;
    const tmpDest: string = `${publicDir}/${tmpName}`;
    try {
      fs.copyFileSync(task.filePath, tmpDest);
      if (fs.statSync(tmpDest).size !== srcSize) {
        throw new Error('自动移动副本大小校验失败');
      }
      if (fs.accessSync(dest)) {
        throw new Error('自动移动落位大小校验失败');
      }
      fs.renameSync(tmpDest, dest);
      if (fs.statSync(dest).size !== srcSize) {
        throw new Error('自动移动落位大小校验失败');
      }
    } catch (e) {
      try {
        if (fs.accessSync(tmpDest)) {
          fs.unlinkSync(tmpDest);
        }
      } catch (cleanupErr) {
        logWarn(`自动移动临时副本清理失败: ${(cleanupErr as Error).message}`);
      }
      logWarn(`自动移动失败（已留沙箱，可手动导出）: ${(e as Error).message}`);
      return;
    }
    await this.commitMovedTask(task, dest, true);
  }

  /** 公共目录已有同内容文件：采纳为正本，删沙箱份不复制 */
  private async adoptExistingPublic(task: DownloadTaskInfo, dest: string): Promise<void> {
    logInfo(`迁移去重：公共已有同内容文件，删沙箱份不复制: ${dest}`);
    await this.commitMovedTask(task, dest, true);
  }

  /** 自动移动提交：先登记产物+落库新路径，成功后才删沙箱原件 */
  private async commitMovedTask(task: DownloadTaskInfo, dest: string,
    deleteOriginal: boolean): Promise<void> {
    const original: string = task.filePath;
    const originalName: string = task.fileName;
    const originalArtifacts: string = task.artifactPathsJson;
    task.filePath = dest;
    task.fileName = dest.substring(dest.lastIndexOf('/') + 1);
    DownloadEngine.recordArtifact(task, dest, 'primary');
    try {
      await this.persistTask(task);
    } catch (e) {
      task.filePath = original;
      task.fileName = originalName;
      task.artifactPathsJson = originalArtifacts;
      if (deleteOriginal && dest !== original) {
        try {
          if (fs.accessSync(dest) &&
            !this.isReferencedByOtherTask(task.id, dest)) {
            fs.unlinkSync(dest);
          }
        } catch (cleanupErr) {
          logWarn(`自动移动落库失败后副本清理失败: ${(cleanupErr as Error).message}`);
        }
      }
      logWarn(`自动移动落库失败（保留沙箱原件）: ${(e as Error).message}`);
      return;
    }
    MediaHelper.remapGalleryCopy(original, dest);
    if (deleteOriginal && original !== dest) {
      try {
        if (fs.accessSync(original) &&
          !this.isReferencedByOtherTask(task.id, original)) {
          fs.unlinkSync(original);
        }
      } catch (e) {
        // 原件删不掉留待孤儿对账清理
      }
      if (DownloadEngine.removeArtifactRecord(task, original)) {
        await this.persistTask(task).catch((err: Error): void => {
          logWarn(`自动移动后摘旧产物记录落库失败（删任务时按已不存在收敛）: ${err.message}`);
        });
      }
    }
    this.emitStatus(task);
    logInfo(`下载完成自动移动: ${original} -> ${dest}`);
  }

  /** 可自动转 MP4 的视频后缀（不含 mp4 本身） */
  private static readonly VIDEO_EXTS: Array<string> = ['ts', 'mkv', 'avi', 'mov', 'flv', 'wmv', 'webm',
    'm4v', '3gp', 'mpg', 'mpeg', 'rm', 'rmvb', 'f4v', 'vob', 'asf'];

  /**
   * 下载完成后自动转 MP4：非 MP4 的视频转完后删原文件；转码失败保留原文件。
   */
  private async autoTranscodeToMp4(task: DownloadTaskInfo): Promise<void> {
    if (!SettingsStore.getInstance().autoTranscodeMp4) {
      return;
    }
    const dot: number = task.filePath.lastIndexOf('.');
    const ext: string = dot >= 0 ? task.filePath.substring(dot + 1).toLowerCase() : '';
    if (ext.length === 0 || !DownloadEngine.VIDEO_EXTS.includes(ext)) {
      return;
    }
    if (this.autoTranscoding.has(task.id) || !this.tasks.has(task.id)) {
      return;
    }
    let exists: boolean = false;
    try {
      exists = fs.accessSync(task.filePath);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      return;
    }
    // 593修复(3357)：转码目标独占分配，同名已有/他人引用换编号不覆盖
    let dst: string = task.filePath.substring(0, dot) + '.mp4';
    if (fs.accessSync(dst) || this.isReferencedByOtherTask(task.id, dst)) {
      const dirPart: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
      const baseName: string = task.fileName.substring(0, task.fileName.lastIndexOf('.'));
      let tn: number = 1;
      while (tn <= 999 &&
        (fs.accessSync(`${dirPart}/${baseName} (${tn}).mp4`) ||
          this.isReferencedByOtherTask(task.id, `${dirPart}/${baseName} (${tn}).mp4`))) {
        tn++;
      }
      dst = `${dirPart}/${baseName} (${tn}).mp4`;
    }
    // r631：转码中间产物进临时子目录，成功才落位 dst（失败不留半成品 mp4）
    const dstTmp: string = `${TempDirs.taskTempDir(task)}/transcode.mp4`;
    this.autoTranscoding.add(task.id);
    promptAction.showToast({ message: `正在自动转 MP4：${task.fileName}` });
    task.transcodeProgress = 0;
    this.emitStatus(task);
    // 转码阶段通知：下载完成通知已发，转码再发一条带阶段文案的进度
    // （Notifier 节流），不再让通知中心停在下载百分比假停；收尾撤掉。
    DownloadNotifier.getInstance().notifyProgress(
      task.id, task.fileName, 0, -1, 0, 0, '', '转码中').catch(() => {});
    let lastTranscodeEmitAt: number = Date.now();
    let lastTranscodePct: number = 0;
    try {
      // 带进度：AVTranscoder 没有进度事件，用输出文件大小 / 源文件大小估算，
      // 每 500ms 回一次（和手动转码同一套数据），任务卡片上就能看到进度条
      await MediaConverter.convertToMp4(task.filePath, dstTmp,
        (dstSize: number, srcSize: number, elapsedMs: number): void => {
          if (!this.tasks.has(task.id)) {
            return;
          }
          const percent: number = srcSize > 0 ? Math.floor((dstSize / srcSize) * 100) : 0;
          // 单调不回退（输出大小估算会抖）+ 源头节流：百分比变了或
          // 距上次 ≥2 秒才 emitStatus/发通知，500ms 回调不刷 UI。
          const pct: number = Math.max(lastTranscodePct,
            Math.min(99, Math.max(1, percent)));
          task.transcodeProgress = pct;
          const nowMs: number = Date.now();
          if (pct !== lastTranscodePct || nowMs - lastTranscodeEmitAt >= 2000) {
            lastTranscodePct = pct;
            lastTranscodeEmitAt = nowMs;
            this.emitStatus(task);
            DownloadNotifier.getInstance().notifyProgress(
              task.id, task.fileName, dstSize, srcSize, 0, pct, '', '转码中').catch(() => {});
          }
        });
      if (!this.tasks.has(task.id)) {
        // 任务中途被删了：刚转好的也清掉
        try {
          fs.unlinkSync(dstTmp);
        } catch (e) {
          // 忽略
        }
        return;
      }
      TempDirs.moveTo(dstTmp, dst);
      const original: string = task.filePath;
      const originalName: string = task.fileName;
      const originalArtifacts: string = task.artifactPathsJson;
      task.transcodeProgress = -1;
      task.filePath = dst;
      task.fileName = dst.substring(dst.lastIndexOf('/') + 1);
      task.transcodeError = '';
      try {
        const size: number = fs.statSync(dst).size;
        task.downloadedSize = size;
        task.totalSize = size;
      } catch (e) {
        // 读不到大小就保持原值
      }
      DownloadEngine.recordArtifact(task, dst, 'primary');
      try {
        await this.persistTask(task);
      } catch (persistErr) {
        task.filePath = original;
        task.fileName = originalName;
        task.artifactPathsJson = originalArtifacts;
        try {
          fs.unlinkSync(dst);
        } catch (cleanupErr) {
          logWarn(`转码落库回滚删 MP4 副本失败: ${(cleanupErr as Error).message}`);
        }
        logWarn(`转码成品落库失败，已回滚原文件: ${(persistErr as Error).message}`);
        throw persistErr as Error;
      }
      this.emitStatus(task);
      let originalDeleted: boolean = false;
      try {
        fs.unlinkSync(original);
        originalDeleted = true;
        logInfo(`自动转码完成，已删原文件: ${original}`);
      } catch (e) {
        logWarn(`自动转码完成，但删原文件失败: ${(e as Error).message}`);
      }
      if (originalDeleted &&
        DownloadEngine.removeArtifactRecord(task, original)) {
        await this.persistTask(task).catch((err: Error): void => {
          logWarn(`转码后摘旧产物记录落库失败（删任务时按已不存在收敛）: ${err.message}`);
        });
      }
      promptAction.showToast({
        message: originalDeleted ? '已自动转成 MP4，原文件已删除'
          : '已自动转成 MP4，原文件删除失败已保留'
      });
    } catch (e) {
      try {
        fs.unlinkSync(dstTmp);
      } catch (err) {
        // 中间产物没有就算了
      }
      const reason: string = `转码失败：${(e as Error).message}`;
      logWarn(`自动转码失败，已保留原文件: ${(e as Error).message}`);
      task.transcodeProgress = -1;
      task.transcodeError = reason;
      promptAction.showToast({ message: '转码失败，已保留原文件' });
      try {
        await this.persistTask(task);
        this.emitStatus(task);
      } catch (err) {
        logWarn(`保存转码失败标记失败: ${(err as Error).message}`);
      }
    } finally {
      this.autoTranscoding.delete(task.id);
      // 撤转码进度通知（完成通知是另一条，不受影响）
      DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
    }
  }

  /** 设置/清除任务的转码失败标记（供下载列表页手动转码调用），会持久化并刷新列表。 */
  async setTranscodeError(taskId: string, error: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    task.transcodeError = error;
    try {
      await this.persistTask(task);
    } catch (e) {
      logWarn(`保存转码失败标记失败: ${(e as Error).message}`);
    }
    this.emitStatus(task);
  }

  /**
   * r558：非 HLS 任务的薄版失败归因——onTaskFailed 是全任务类型共用
   * 入口，直链/Aria2/分段/单次各通道在此汇合、无法事后区分实际死在
   * 哪条通道，故只写可确证的字段（类型/协议/已下/分段数/错误原文），
   * 不拼 HLS 专属字段、不编造通道。
   */
  private static thinFailureAttribution(task: DownloadTaskInfo, error: string): string {
    const protoMatch: RegExpExecArray | null = /^([a-zA-Z][a-zA-Z0-9+.-]*):\/\//.exec(task.url);
    const proto: string = protoMatch ? protoMatch[1].toLowerCase() : '';
    const parts: string[] = [`类型=${proto === 'ftp' ? 'FTP' : '直链'}`];
    if (proto.length > 0) {
      parts.push(`协议=${proto}`);
    }
    if (task.totalSize > 0) {
      parts.push(`已下=${task.downloadedSize}/${task.totalSize}`);
    } else if (task.downloadedSize > 0) {
      parts.push(`已下=${task.downloadedSize}`);
    }
    if (task.segments.length > 0) {
      parts.push(`分段=${task.segments.length}`);
    }
    const flat: string = error.replace(/\s+/g, ' ').trim();
    parts.push(`错误=${flat.length > 240 ? `${flat.substring(0, 240)}…` : flat}`);
    return `归因：${parts.join(' ')}`;
  }

  private async onTaskFailed(task: DownloadTaskInfo, error: string): Promise<void> {
    task.sessionWaiting = false; task.parkedWaiting = false; task.audioStage = ''; task.recoveryText = ''; // r473/r626：收尾清阶段标记
    this.hostBusyWaits.delete(task.id); // r521：落真失败，宿主等待代次一并清掉
    let attribution: string = '';
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      task.status = TaskStatus.PAUSED;
      task.errorMessage = '';
    } else {
      task.status = TaskStatus.FAILED;
      task.failCount++;
      this.metric('task_failed', task, '', 0, error.substring(0, 80));
      CapturedLinksStore.getInstance().markFailure(task.url).catch(() => {});
      // 确定性 HTTP 错误（403/404/410）：链接失效/需登录的概率远高于
      // 临时风控，失败原因直接写明，别让用户干等自动重试。
      const deterministicCode: number = DownloadEngine.deterministicHttpCode(error);
      if (deterministicCode > 0) {
        logLoginHint(LOGIN_HINT_GENERIC);
      }
      task.errorMessage = deterministicCode === 403
        ? `${error}；服务器拒绝访问(HTTP 403)，链接可能已失效。${LOGIN_HINT_GENERIC}`
        : (deterministicCode > 0
          ? `${error}；服务器返回(HTTP ${deterministicCode})，链接可能已失效。${LOGIN_HINT_GENERIC}`
          : error);
      // r558：终局失败一行结构化归因拼进 errorMessage（复用现有字段、
      // 零 schema 改动；本轮口径、自动重试每轮覆盖）。HLS 走
      // HlsDownloader 只读汇总，状态拿不到/异常时安全降级薄版；非
      // HLS 直接薄版。例外：「网页无媒体」靠 errorMessage 精确相等
      // 识别终局（startTask/retryTask 双拦），拼接会破相等——该错误
      // 只打日志归因、不拼进字段。
      try {
        attribution = task.isM3u8
          ? HlsDownloader.getInstance().failureAttribution(task, error)
          : DownloadEngine.thinFailureAttribution(task, error);
      } catch (e) {
        attribution = DownloadEngine.thinFailureAttribution(task, error);
      }
      if (error !== ERR_PAGE_NO_MEDIA) {
        task.errorMessage = `${task.errorMessage}\n${attribution}`;
      }
    }
    task.speed = 0;
    // r626：先判自动重试去向再发状态——HTTP 400 且还会重试时是恢复中
    // 不是终局失败，卡面显「正在重新拉取（第N/M次）」、日志不写下载失败；
    // 耗尽/不重试才清恢复文案走最终失败口径（下方通知同判据复用）。
    const settings: SettingsStore = SettingsStore.getInstance();
    const noMediaTerminal: boolean = this.pageNoMediaTasks.has(task.id) ||
      error === ERR_PAGE_NO_MEDIA;
    const unlimited: boolean = settings.retryCount < 0;
    // 确定性 403/404/410 最多自动重试 1 次（首轮内已做 Aria2/403 自愈
    // A/B/WebView 兜底，再整轮重演 3 次只是刷日志）；手动重试不受限。
    const deterministic: boolean = DownloadEngine.deterministicHttpCode(error) > 0;
    // r815：PikPak 区间损坏已探活/刷新全试过，自动重试只会重演
    // 同一剧本耗尽次数——终局失败明确文案，手动重试不受限
    const pikpakDamaged: boolean = error.startsWith(ERR_PIKPAK_RANGE_DAMAGED);
    const willAutoRetry: boolean = task.status === TaskStatus.FAILED &&
      settings.autoRetry && !noMediaTerminal && !pikpakDamaged &&
      !task.url.startsWith('youtube-sabr://') &&
      (unlimited || task.failCount <= settings.retryCount) &&
      (!deterministic || task.failCount <= 1);
    const http400: boolean = DownloadEngine.isHttp400(error);
    // 可恢复错误（429/5xx/网络/短读/400 等非确定性）且还会自动重试：
    // 走 QUEUED 等待重试态显示等待原因，不落 FAILED 红字闪报错
    // （用户反馈：创建后先报错、过一会才开始下载）
    const recoverableWait: boolean = willAutoRetry && !deterministic;
    let waitBackoff: number = 0;
    if (recoverableWait) {
      waitBackoff = DownloadEngine.retryDelaySec(task.failCount, error, settings.retryIntervalSec);
      const countLabel: string = unlimited ? '无限' : `${settings.retryCount}`;
      const reason: string = HttpClient.isRateLimitError(error) ? '429限流' :
        (http400 ? '正在重新拉取' : '网络异常');
      task.status = TaskStatus.QUEUED;
      task.errorMessage = '';
      task.recoveryText = http400
        ? `正在重新拉取（第${task.failCount}/${countLabel}次）`
        : `等待重试（${reason}，${waitBackoff}秒后第${task.failCount}/${countLabel}次）`;
      this.recoveryBaselineBytes.set(task.id, task.downloadedSize);
    }
    try {
      await this.persistTask(task);
    } catch (e) {
      logWarn(`失败状态落库失败，继续收尾: ${(e as Error).message}`);
    }
    this.emitStatus(task);
    if (recoverableWait) {
      logInfo(`等待重试（不报错）: ${task.fileName}，${waitBackoff} 秒后第 ${task.failCount} 次，原因 ${error}`);
    } else if (http400 && task.status === TaskStatus.FAILED) {
      logWarn(`HTTP 400 重试耗尽，最终失败: ${task.fileName} - ${error}`);
    } else {
      logWarn(`下载失败: ${task.fileName} - ${error}`);
    }
    if (task.traceId.length > 0 && (task.status === TaskStatus.FAILED || recoverableWait)) {
      logInfo(`[r925] douyin trace=${task.traceId} stage=download-failed task=${task.id} ` +
        `downloaded=${task.downloadedSize} total=${task.totalSize} failCount=${task.failCount} ` +
        `retry=${willAutoRetry ? 1 : 0} err=${error.replace(/\s+/g, ' ').substring(0, 120)}`);
    }
    if (attribution.length > 0) {
      logWarn(attribution);
    }
    this.refreshBackgroundState();
    SpeedLimiter.getInstance().clear(task.id);
    // Phase 7 防僵尸：失败（含等待自动重试的退避期）先撤进度通知，
    // 重试真正跑起来时会重新发布；彻底失败的结果通知在下方另发。
    DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
    if (task.status === TaskStatus.FAILED || recoverableWait) {
      // 自动重试判据已在上方算好；失败通知仍只在彻底失败时发，
      // 还会重试的不发。可恢复错误已置 QUEUED 等待态。
      if (willAutoRetry) {
        const backoff: number = recoverableWait ? waitBackoff :
          DownloadEngine.retryDelaySec(task.failCount, error, settings.retryIntervalSec);
        const countLabel: string = unlimited ? '无限' : `${settings.retryCount}`;
        logInfo(`自动重试 ${task.fileName}，${backoff} 秒后（第 ${task.failCount}/${countLabel} 次，原因 ${DownloadEngine.retryReasonOf(error)}）`);
        this.scheduleAutoRetry(task.id, backoff);
        // r629：退避期也要保活——此前 refreshBackgroundState 在排定时器
        // 之前跑、只认 DOWNLOADING/QUEUED，退避期常驻任务被释放，切
        // 后台进程被冻结，12s 退避拖到回前台才触发（11:02:34→11:07:28）。
        this.refreshBackgroundState();
      } else {
        if (pikpakDamaged) {
          logWarn(`PikPak 服务端区间损坏，停止自动重试（可手动重试）: ${task.fileName}`);
        } else if (settings.autoRetry && !noMediaTerminal) {
          logWarn(deterministic && task.failCount > 1
            ? `确定性 HTTP 错误自动重试已达 1 次上限，停止重试: ${task.fileName}`
            : `自动重试已达上限（${settings.retryCount} 次），停止重试: ${task.fileName}`);
        }
        DownloadNotifier.getInstance().notifyFailed(task.id, task.fileName, error).catch(() => {
          // 忽略
        });
        if (task.isMpd || isMpdUrl(task.url) || looksLikeMpdText(task.playlistText)) {
          logInfo(`DASH 彻底失败保留续传缓存待手动重试: ${task.fileName}`);
        } else {
          // r631：彻底失败清临时（还会自动重试的退避期保留，见 willAutoRetry 分支）
          TempDirs.cleanupTaskTemp(task, '彻底失败');
        }
      }
    }
  }

  /** r629：作废待执行的自动重试（暂停/取消/删除退避中任务时，防保活空挂+到点误拉）。 */
  private clearAutoRetry(taskId: string): void {
    const timer: number | undefined = this.retryTimers.get(taskId);
    if (timer !== undefined) {
      clearTimeout(timer);
      this.retryTimers.delete(taskId);
    }
    const countdown: number | undefined =
      this.retryCountdownTimers.get(taskId);
    if (countdown !== undefined) {
      clearInterval(countdown);
      this.retryCountdownTimers.delete(taskId);
    }
  }

  /** r629：排自动重试定时器（切网可提前叫醒，触发后清表）。 */
  private scheduleAutoRetry(taskId: string, delaySec: number): void {
    this.clearAutoRetry(taskId);
    // r762：录制任务永不排自动重试（双保险，遗留定时器一并清掉）
    const guardTask: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (guardTask && guardTask.url.startsWith('youtube-sabr://')) {
      logWarn(`SABR 录制任务不排自动重试: ${guardTask.fileName}`);
      return;
    }
    const timer: number = setTimeout(() => {
      this.clearAutoRetry(taskId);
      this.runAutoRetry(taskId).catch((e: Error) => {
        logWarn(`自动重试失败: ${e.message}`);
      });
    }, delaySec * 1000);
    this.retryTimers.set(taskId, timer);
    // r786：所有等待重试每秒倒数——recoveryText 里的秒数按 deadline
    // 重算（防漂移），emitStatus 刷任务卡+详情，通知同文案强制更新
    if (delaySec > 1) {
      const deadlineMs: number = Date.now() + delaySec * 1000;
      const countdown: number = setInterval(() => {
        const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
        if (!task || task.status === TaskStatus.DOWNLOADING ||
          task.status === TaskStatus.COMPLETED ||
          !/\d+秒后/.test(task.recoveryText)) {
          // 只停倒数不清 retryTimer：文案被覆盖不代表重试失效，
          // 到点 runAutoRetry 自行判状态（GPT P1 返工）
          const cd: number | undefined =
            this.retryCountdownTimers.get(taskId);
          if (cd !== undefined) {
            clearInterval(cd);
            this.retryCountdownTimers.delete(taskId);
          }
          return;
        }
        const remain: number = Math.max(0,
          Math.ceil((deadlineMs - Date.now()) / 1000));
        const next: string = task.recoveryText.replace(/\d+秒后/,
          `${remain}秒后`);
        if (next !== task.recoveryText) {
          task.recoveryText = next;
          this.emitStatus(task);
          DownloadNotifier.getInstance().notifyProgress(task.id,
            task.fileName, task.downloadedSize, task.totalSize, 0, -1, '',
            next, true).catch(() => {});
        }
        if (remain <= 0) {
          const cd: number | undefined =
            this.retryCountdownTimers.get(taskId);
          if (cd !== undefined) {
            clearInterval(cd);
            this.retryCountdownTimers.delete(taskId);
          }
        }
      }, 1000);
      this.retryCountdownTimers.set(taskId, countdown);
    }
  }

  /**
   * r629：自动重试到点。HLS + HTTP 400 + 存量清单正文不可用 + 有来源页
   * 可回时，先宿主嗅探 Regrab 刷新鲜 auth_key 清单再接力——此前 Regrab
   * 只挂手动重试（HomeTab/TaskDetails.retryFailedHlsTask），冷启动恢复/
   * 自动续跑的任务只拿过期清单重拉，400 耗尽必失败（11:02 _0b49 实证；
   * referer 有落库、未丢）。判定与手动路径同口径（正文形状级可用则跳过
   * Regrab 复用正文）。Regrab 扑空/异常不判终局：本轮退回旧清单重试，
   * 次数耗尽仍走 onTaskFailed 最终失败+通知口径；旁听会话占用不顶宿主，
   * 同样退回旧清单。已有捕获进行中（手动 Regrab）则延后 5s 再判，防竞态
   * 双跑（10:13 手动 Regrab 与自动定时器同轮双拉实证）。
   */
  private async runAutoRetry(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || (task.status !== TaskStatus.FAILED &&
      task.status !== TaskStatus.QUEUED)) {
      this.refreshBackgroundState();
      return;
    }
    if (task.isM3u8 && DownloadEngine.isHttp400(task.errorMessage) &&
      task.referer.length > 0 && task.referer !== task.url &&
      !this.autoRegrabInFlight.has(taskId)) {
      let body: string = '';
      try {
        body = await this.getStoredPlaylistText(taskId);
      } catch (e) {
        logWarn(`自动重试读存量清单失败，按正文缺失处理: ${(e as Error).message}`);
        body = '';
      }
      const trimmed: string = body.trim();
      const usable: boolean = trimmed.startsWith('#EXTM3U') &&
        (trimmed.indexOf('#EXTINF') >= 0 || trimmed.indexOf('#EXT-X-STREAM-INF') >= 0);
      if (!usable) {
        const why: string = body.length === 0 ? '正文缺失' : '正文形状异常';
        if (CdpFetcher.isCapturingPlaylist()) {
          logInfo(`自动重试延后：已有清单捕获进行中，5 秒后再判: ${task.fileName}`);
          this.setRecoveryText(taskId, '等待重试（清单捕获中，5秒后继续）');
          this.scheduleAutoRetry(taskId, 5);
          this.refreshBackgroundState();
          return;
        }
        if (CdpPassiveSniffer.hasActiveSession()) {
          logWarn(`自动重试：存量清单不可用（${why}），旁听会话进行中未做宿主嗅探，本轮退回旧清单重试: ${task.fileName}`);
        } else {
          this.autoRegrabInFlight.add(taskId);
          this.refreshBackgroundState();
          this.setRecoveryText(taskId, '正在重新拉取（刷新清单）');
          logInfo(`自动重试：存量清单不可用（${why}），转宿主嗅探 Regrab，正在重新拉取: ${task.fileName}`);
          try {
            const cap: CapturedPlaylist | null = await CdpFetcher.capturePlaylistViaHost(task.referer);
            if (cap) {
              await this.updateTaskPlaylist(taskId, cap.url, cap.text);
              logInfo(`重试前已刷新清单: ${task.fileName} ${maskUrlPassword(cap.url)}`);
            } else {
              logWarn(`自动重试 Regrab 扑空（宿主嗅探未捕获到清单），本轮退回旧清单重试: ${task.fileName}`);
            }
          } catch (e) {
            logWarn(`自动重试 Regrab 出错（${(e as Error).message}），本轮退回旧清单重试: ${task.fileName}`);
          } finally {
            this.autoRegrabInFlight.delete(taskId);
          }
        }
      }
    }
    const t: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (t && (t.status === TaskStatus.FAILED || t.status === TaskStatus.QUEUED)) {
      await this.retryTask(taskId, false);
    } else {
      this.refreshBackgroundState();
    }
  }

  /**
   * r701 速度包：按失败类型计算任务级自动重试间隔（秒）。
   * 依据《1DM-vs-OneDM-逆向对比表》§一「重试/429/403」实证：
   *  - 429（限流）：指数退避 30s 起翻倍封顶 900s，尊重 Retry-After。
   *  - 403（风控/限速）：长间隔 60 → 300 → 900s，封顶 900s——等太短只会拖长封禁。
   *  - 其它：沿用原指数退避（基数 retryIntervalSec，5→10→20…封顶 300s）。
   * 三条路统一叠加 ±20% 抖动，避免多任务被同一站点限流后同时重试形成雷群。
   * @param failCount 当前失败次数（从 1 起）
   * @param error 失败错误原文（HTTP 429 / HTTP 403 从这里识别）
   * @param baseIntervalSec 设置的重试基数（retryIntervalSec）
   */
  private static retryDelaySec(failCount: number, error: string, baseIntervalSec: number): number {
    const n: number = Math.max(1, failCount);
    let base: number;
    if (error.indexOf('HTTP 429') >= 0) {
      // 指数退避 30→60→120…封顶 900s，并尊重 Retry-After（错误串
      // retry-after=<秒> 由 HttpClient 冷却口径写入）
      base = Math.min(900, 30 * Math.pow(2, Math.min(n - 1, 5)));
      const raMatch: RegExpExecArray | null = /retry-after=(\d+)/i.exec(error);
      if (raMatch) {
        base = Math.max(base, Math.min(3600, Number(raMatch[1])));
      }
    } else if (error.indexOf('HTTP 403') >= 0) {
      // 403 长间隔：第1次60s、第2次300s、第3次及以后900s
      base = n <= 1 ? 60 : (n === 2 ? 300 : 900);
    } else {
      // 普通失败：指数退避，封顶 300s
      const b: number = Math.max(5, baseIntervalSec);
      base = Math.min(300, b * Math.pow(2, Math.min(n - 1, 4)));
    }
    // ±20% 抖动，取整秒、至少 1s
    const jitter: number = 0.8 + Math.random() * 0.4;
    return Math.max(1, Math.round(base * jitter));
  }

  /** 重试原因短标签（仅用于日志）——从错误原文识别 HTTP 码 */
  private static retryReasonOf(error: string): string {
    if (DownloadEngine.isHttp400(error)) {
      return '400重新拉取';
    }
    if (error.indexOf('HTTP 429') >= 0) {
      return '429限流(指数退避)';
    }
    if (error.indexOf('HTTP 403') >= 0) {
      return '403风控(长间隔)';
    }
    return '普通失败(指数退避)';
  }

  private async persistTask(task: DownloadTaskInfo): Promise<void> {
    if (this.store) {
      await this.store.updateTask(task);
    }
  }

  /** 下载路径（r167）：公共目录优先；未确立走应用专属目录保底，不再返回 '' 拦下载。
   * r185 M-41：保持文件夹结构下载开着时，按链接路径建子文件夹（去掉文件名那段，只留目录段） */
  private getDownloadPath(fileName: string, url: string = ''): string {
    if (!this.context) {
      return '';
    }
    const base: string = MediaHelper.downloadDirForDownload(this.context);
    if (SettingsStore.getInstance().keepFolderStructure && url.length > 0) {
      const folders: string = DownloadEngine.folderSegmentsOf(url);
      if (folders.length > 0) {
        const fullDir: string = `${base}/${folders}`;
        try {
          fs.mkdirSync(fullDir, true);
        } catch (e) {
          // 已存在或建失败就退回扁平
          return `${base}/${fileName}`;
        }
        return `${fullDir}/${fileName}`;
      }
    }
    return `${base}/${fileName}`;
  }

  /** 从链接里取目录段（去掉协议、域名、查询串和文件名那段），每段只留安全字符 */
  private static folderSegmentsOf(url: string): string {
    try {
      const noProto: string = url.replace(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//, '');
      const slash: number = noProto.indexOf('/');
      if (slash < 0) {
        return '';
      }
      let path: string = noProto.substring(slash + 1);
      const q: number = path.indexOf('?');
      if (q >= 0) {
        path = path.substring(0, q);
      }
      const hash: number = path.indexOf('#');
      if (hash >= 0) {
        path = path.substring(0, hash);
      }
      const segs: string[] = path.split('/').filter((s: string) => s.length > 0);
      if (segs.length <= 1) {
        return '';
      }
      // 最后一项是文件名，去掉；前面的是目录
      const dirs: string[] = segs.slice(0, segs.length - 1).map((s: string) => {
        try {
          s = decodeURIComponent(s);
        } catch (e) {
          // 解码失败就用原样
        }
        return s.replace(/[\\/:*?"<>|]/g, '_').trim();
      }).filter((s: string) => s.length > 0 && s !== '.' && s !== '..');
      return dirs.join('/');
    } catch (e) {
      return '';
    }
  }

  /** 这个路径是否已被别的任务占用、或磁盘上已存在同名文件 */
  private static pathTaken(candidate: string, excludeTaskId: string,
    tasks: Map<string, DownloadTaskInfo>): boolean {
    let taken: boolean = false;
    tasks.forEach((t: DownloadTaskInfo) => {
      if (taken || t.id === excludeTaskId) {
        return;
      }
      if (t.filePath === candidate) {
        taken = true;
        return;
      }
      for (const rec of DownloadEngine.artifactsOf(t)) {
        if (rec.path === candidate) {
          taken = true;
          return;
        }
      }
    });
    if (taken) {
      return true;
    }
    try {
      return fs.accessSync(candidate);
    } catch (e) {
      return false;
    }
  }

  /**
   * 给文件名找一个不冲突的完整路径：同名任务 / 同名文件已存在时依次加 " (1)"、" (2)"…
   * excludeTaskId 传自己的任务 id（HLS 改后缀时排除自己），新建任务时传新 id 即可。
   */
  uniquePathFor(fileName: string, excludeTaskId: string = '', url: string = ''): string {
    const clean: string = sanitizeFileName(fileName);
    const dir: string = this.context ? MediaHelper.downloadDirForDownload(this.context) : '';
    if (dir.length === 0) {
      return '';
    }
    const dot: number = clean.lastIndexOf('.');
    const base: string = dot > 0 ? clean.substring(0, dot) : clean;
    const ext: string = dot > 0 ? clean.substring(dot) : '';
    let candidate: string = this.getDownloadPath(clean, url);
    // r185 M-41：保持文件夹结构时，同名去重也要在子文件夹里算
    const parentDir: string = candidate.substring(0, candidate.lastIndexOf('/'));
    let n: number = 1;
    while (DownloadEngine.pathTaken(candidate, excludeTaskId, this.tasks) && n <= 999) {
      candidate = `${parentDir}/${base} (${n})${ext}`;
      n++;
    }
    if (DownloadEngine.pathTaken(candidate, excludeTaskId, this.tasks)) {
      // 593修复(3771)：编号耗尽改唯一后缀，绝不返回已占用路径
      candidate = `${parentDir}/${base}_${Date.now()}_${Math.floor(Math.random() * 1000000)}${ext}`;
    }
    return candidate;
  }

  /** 按当前活动任务刷新后台常驻任务（r919 删系统托管后恢复原生口径：
   * 下载中/排队/后处理/退避/Regrab 在途都计保活，切后台靠
   * DATA_TRANSFER 长时任务继续原生多连接下载）。 */
  async refreshBackgroundState(): Promise<void> {
    if (!this.context) {
      return;
    }
    let downloadingCount: number = 0;
    this.tasks.forEach((task: DownloadTaskInfo) => {
      if (task.status === TaskStatus.QUEUED ||
        task.status === TaskStatus.DOWNLOADING) {
        downloadingCount++;
      }
    });
    // r636：释放条件严格为 下载中===0 && 后处理===0（退避/Regrab 在途
    // 另算活动，见下）；任一非零都保持 DATA_TRANSFER 常驻。
    const postProcessCount: number = this.postProcessInFlight.size;
    let active: boolean = downloadingCount > 0 || postProcessCount > 0;
    // r629：退避等待/自动 Regrab 在途也算活动——释放常驻任务切后台进程
    // 被冻结，setTimeout 不触发，退避被拖到回前台。长退避（403 900s）
    // 可能超系统无进度回收线，仍比必冻结好；到点/终局各收尾点都会再
    // refresh 释放。
    if (this.retryTimers.size > 0 || this.autoRegrabInFlight.size > 0) {
      active = true;
    }
    try {
      if (active) {
        const wasRunning: boolean = BackgroundRunner.isRunning();
        await BackgroundRunner.start(this.context);
        if (!wasRunning && BackgroundRunner.isRunning()) {
          // r920：系统通用条刚出现，立即以最新进度同 id 合并覆盖，
          // 不等下一轮节流，避免通用条与进度条双条并存/进度跳变
          this.tasks.forEach((task: DownloadTaskInfo) => {
            if (task.status === TaskStatus.DOWNLOADING) {
              this.emitProgress(task, true, true);
            }
          });
        }
      } else {
        await BackgroundRunner.stop(this.context);
      }
    } catch (e) {
      logWarn(`${active ? '申请' : '释放'}后台常驻失败: ${(e as Error).message}`);
    }
  }

  /**
   * 分段粒度：开了限速就按“约 3 秒的额度”缩小分段（256 KB – 4 MB），
   * 让令牌桶平滑消耗，暂停也更快生效。
   */
  private static segmentSize(): number {
    let limitKBps = 0;
    try {
      limitKBps = SettingsStore.getInstance().speedLimitKBps;
    } catch (e) {
      limitKBps = 0;
    }
    if (limitKBps <= 0) {
      return SEGMENT_SIZE;
    }
    const bytes = Math.floor(limitKBps * 1024 * 3);
    return Math.max(MIN_SEGMENT_SIZE, Math.min(SEGMENT_SIZE, bytes));
  }

  /** 按分段粒度切段，最多 16 段 */
  private static splitSegments(totalSize: number): SegmentInfo[] {
    const segments: SegmentInfo[] = [];
    const segSizeTarget: number = DownloadEngine.segmentSize();
    const count: number = Math.min(MAX_SEGMENTS, Math.ceil(totalSize / segSizeTarget));
    const segSize: number = Math.ceil(totalSize / count);
    for (let i = 0; i < count; i++) {
      const start: number = i * segSize;
      const end: number = Math.min(totalSize - 1, (i + 1) * segSize - 1);
      segments.push(new SegmentInfo(i, start, end));
    }
    return segments;
  }

  /** 远端文件变化后整任务重下：清空文件、重置分段与版本标识 */
  private async resetForFullRestart(task: DownloadTaskInfo): Promise<void> {
    try {
      if (fs.accessSync(task.filePath)) {
        fs.truncateSync(task.filePath, 0);
      }
    } catch (e) {
      logWarn(`整任务重下前截断半成品失败: ${(e as Error).message}`);
    }
    task.downloadedSize = 0;
    task.etag = '';
    task.lastModified = '';
    for (const seg of task.segments) {
      seg.downloaded = 0;
      seg.status = SegmentStatus.PENDING;
      seg.failCount = 0;
    }
    if (this.store && task.segments.length > 0) {
      await this.store.resetSegments(task.id, task.segments);
    }
    await this.persistTask(task);
    this.emitStatus(task);
  }

  /** r887：用户限速是否已把速度压到慢速线下（是则慢是用户意图，不降连接） */
  private slowLimitIntentional(task: DownloadTaskInfo): boolean {
    let limitKBps: number = task.speedLimitKBps;
    if (limitKBps <= 0) {
      try {
        limitKBps = SettingsStore.getInstance().getSpeedLimitForUrl(task.url);
      } catch (e) {
        limitKBps = 0;
      }
    }
    return limitKBps > 0 && limitKBps <= 512;
  }

  /** r887：慢速判定与降/升连接（10 秒一窗，进度回调与停放 worker 共同驱动）。
   * 慢速线 = 每连接约 96KB/s、总速封顶 512KB/s：4 连接总速 <384KB/s
   * 持续两窗降到 2，再慢降到 1；降后 20 秒复核，总速跌超 35% 说明
   * 服务端单连接限速靠多连接叠速，恢复原并发且本轮不再降。速度回升
   * （>512KB/s 且每连接 >256KB/s）持续三窗逐级加回。 */
  private evaluateSlowMode(task: DownloadTaskInfo): void {
    const state: SlowDownloadState | undefined = this.slowModes.get(task.id);
    if (state === undefined || state.maxWorkers <= 1) {
      return;
    }
    const now: number = Date.now();
    const elapsed: number = now - state.lastSampleAt;
    if (elapsed < 10000) {
      return;
    }
    const delta: number = Math.max(0, task.downloadedSize - state.lastSampleBytes);
    const speed: number = Math.floor(delta * 1000 / elapsed);
    state.lastSampleAt = now;
    state.lastSampleBytes = task.downloadedSize;
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      return;
    }
    // 快下完不折腾（剩余不足 8MiB 时降连接只拖收尾）
    if (task.totalSize > 0 && task.totalSize - task.downloadedSize < 8 * 1024 * 1024) {
      return;
    }
    if (state.restoreCheckAt > 0 && now >= state.restoreCheckAt) {
      state.restoreCheckAt = 0;
      if (state.beforeSpeed > 128 * 1024 && speed < state.beforeSpeed * 0.65) {
        logWarn(`[r887] 慢速降连接后总速明显跌落（${Math.round(state.beforeSpeed / 1024)}→` +
          `${Math.round(speed / 1024)} KB/s），恢复 ${state.beforeWorkers} 连接且本轮不再降: ${task.fileName}`);
        state.desiredWorkers = state.beforeWorkers;
        state.backoffLevel = 0;
        state.dropDisabled = true;
        state.lastAdjustAt = now;
        state.slowStreak = 0;
        state.fastStreak = 0;
        return;
      }
      logInfo(`[r887] 慢速降连接复核通过（降前 ${Math.round(state.beforeSpeed / 1024)} KB/s，` +
        `降后 ${Math.round(speed / 1024)} KB/s，现 ${state.desiredWorkers} 连接）: ${task.fileName}`);
    }
    const slowLine: number = Math.min(512 * 1024, state.desiredWorkers * 96 * 1024);
    if (speed < slowLine && !this.slowLimitIntentional(task)) {
      state.slowStreak++;
      state.fastStreak = 0;
    } else if (speed > Math.max(512 * 1024, state.desiredWorkers * 256 * 1024)) {
      state.fastStreak++;
      state.slowStreak = 0;
    } else {
      state.slowStreak = 0;
      state.fastStreak = 0;
    }
    if (!state.dropDisabled && state.desiredWorkers > 1 &&
      state.slowStreak >= 2 && now - state.lastAdjustAt >= 30000) {
      state.beforeWorkers = state.desiredWorkers;
      state.beforeSpeed = speed;
      state.desiredWorkers = Math.max(1, Math.ceil(state.desiredWorkers / 2));
      state.backoffLevel++;
      state.lastAdjustAt = now;
      state.restoreCheckAt = now + 20000;
      state.slowStreak = 0;
      logWarn(`[r887] 持续慢速 ${Math.round(speed / 1024)} KB/s，连接 ` +
        `${state.beforeWorkers}→${state.desiredWorkers}，退避等级 ${state.backoffLevel}: ${task.fileName}`);
      return;
    }
    if (state.desiredWorkers < state.maxWorkers && state.fastStreak >= 3 &&
      now - state.lastAdjustAt >= 60000) {
      state.desiredWorkers++;
      if (state.backoffLevel > 0) {
        state.backoffLevel--;
      }
      state.lastAdjustAt = now;
      state.fastStreak = 0;
      logInfo(`[r887] 速度回升 ${Math.round(speed / 1024)} KB/s，连接恢复到 ` +
        `${state.desiredWorkers}: ${task.fileName}`);
    }
  }

  /** r887：慢速模式块间退避毫秒（0=不退避）。慢速下 1MiB 子块本就要
   * 数秒，块间歇 200~800ms 对总速影响可忽略，但减少请求/落库突发。 */
  private slowChunkGapMs(taskId: string): number {
    const state: SlowDownloadState | undefined = this.slowModes.get(taskId);
    if (state === undefined || state.backoffLevel <= 0) {
      return 0;
    }
    return Math.min(800, 200 * state.backoffLevel);
  }

  /** r887：原生分段动态 worker 池。worker 槽位固定 0..max-1，生效
   * 连接数由 state.desiredWorkers 控制：槽位 >= desired 的 worker 在
   * 子块边界让出当前段（进度已落盘、回 PENDING）后停放，不占连接；
   * 速度回升 desired 加回时停放 worker 自动醒来续拉。任一 worker
   * 真失败后不再领新段，在途段写完统一抛错（少做无用功、少发热）。 */
  private async runAdaptiveSegmented(task: DownloadTaskInfo, fd: number,
    scheduler: MirrorScheduler | undefined, maxWorkers: number): Promise<void> {
    const state: SlowDownloadState = new SlowDownloadState(
      maxWorkers, Date.now(), task.downloadedSize);
    this.slowModes.set(task.id, state);
    const claimed: Set<number> = new Set<number>();
    const errors: WorkerError[] = [];
    try {
      const workers: Promise<void>[] = [];
      for (let slot = 0; slot < maxWorkers; slot++) {
        const mySlot: number = slot;
        workers.push((async (): Promise<void> => {
          while (true) {
            if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id) ||
              errors.length > 0) {
              return;
            }
            if (task.segments.every((s: SegmentInfo): boolean =>
              s.status === SegmentStatus.DONE)) {
              return;
            }
            this.evaluateSlowMode(task);
            if (mySlot >= state.desiredWorkers) {
              await DownloadEngine.sleep(1000);
              continue;
            }
            let seg: SegmentInfo | undefined = undefined;
            for (const cand of task.segments) {
              if (cand.status !== SegmentStatus.DONE && !claimed.has(cand.index)) {
                seg = cand;
                break;
              }
            }
            if (seg === undefined) {
              if (claimed.size === 0) {
                return;
              }
              await DownloadEngine.sleep(250);
              continue;
            }
            claimed.add(seg.index);
            try {
              await this.downloadSegment(task, seg, fd, scheduler, mySlot);
            } catch (e) {
              errors.push(new WorkerError(e instanceof Error ? e : new Error(`${e}`)));
              return;
            } finally {
              claimed.delete(seg.index);
            }
          }
        })());
      }
      await Promise.all(workers);
    } finally {
      this.slowModes.delete(task.id);
    }
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      return;
    }
    if (errors.length > 0) {
      throw errors[0].error;
    }
  }

  /** 多线程分段下载 */
  private async runSegmented(task: DownloadTaskInfo, scheduler?: MirrorScheduler): Promise<void> {
    // 续传初始进度：以各段已写总和为地板立即上报，卡面不从 0B 起跳
    const writtenTotal: number = task.segments.reduce(
      (sum: number, s: SegmentInfo): number => sum + s.downloaded, 0);
    if (task.downloadedSize < writtenTotal) {
      task.downloadedSize = writtenTotal;
    }
    this.emitProgress(task, true);
    const file: fs.File = fs.openSync(task.filePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
    const fd: number = file.fd;
    try {
      const threadSetting: number = SettingsStore.getInstance().maxThreads;
      const maxThreads: number = Math.max(1, Math.min(8, threadSetting));
      // r814/r816：PikPak 自适应——2 worker 低并发起步（原 4 并行到
      // 第三波分段 9/10 必触发限流 416），被拒切单连接，单连接跑满
      // 96MiB 预算只再探 1 次多段（并行尝试封顶 2 次，之后单连接
      // 跑完，不再每 24MiB 反复撞墙）；状态仅本轮内存，下一个文件
      // 重新先试。高级下载方式开着时尊重用户设置恒单连接。
      const pikpakAdaptive: boolean = DownloadEngine.isPikPakTask(task) && !scheduler &&
        !SettingsStore.getInstance().advanceDownloadMethod;
      let pikpakState: PikPakAdaptiveState | null = null;
      if (pikpakAdaptive) {
        pikpakState = new PikPakAdaptiveState();
        this.pikpakModes.set(task.id, pikpakState);
      }
      try {
        if (pikpakState === null) {
          // r887：普通/多镜像分段走慢速自适应动态池（持续慢速自动降
          // 连接+退避，见 runAdaptiveSegmented）；高级下载方式恒 1 连接
          // 尊重用户设置，多镜像封顶 4 不变。
          const pendingCount: number =
            task.segments.filter((s) => s.status !== SegmentStatus.DONE).length;
          const workerCount: number = SettingsStore.getInstance().advanceDownloadMethod ?
            1 : Math.max(1, Math.min(
              scheduler ? Math.min(4, maxThreads) : maxThreads, pendingCount));
          await this.runAdaptiveSegmented(task, fd, scheduler, workerCount);
          if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
            return;
          }
        } else while (true) {
          const pending: SegmentInfo[] =
            task.segments.filter((s) => s.status !== SegmentStatus.DONE);
          if (pending.length === 0) {
            break;
          }
          let workerCount: number;
          if (pikpakState !== null) {
            pikpakState.stopPhase = false;
            pikpakState.rejected = false;
            if (pikpakState.single) {
              workerCount = 1;
              // 还有并行尝试额度才设预算探活；额度用完单连接跑到底
              pikpakState.budgetLeft = pikpakState.parallelAttempts < 2 ?
                96 * 1024 * 1024 : -1;
            } else {
              pikpakState.parallelAttempts++;
              pikpakState.budgetLeft = -1;
              workerCount = Math.min(2, maxThreads, pending.length);
              logInfo(`[r816] pikpak 多段并行 workers=${workerCount} ` +
                `attempt=${pikpakState.parallelAttempts} pending=${pending.length}: ${task.fileName}`);
            }
          } else {
            // r187 M-43：高级下载方式开着时分片排队逐个下载（并发 1），不开时按 maxThreads 并行
            // Phase 4：多镜像路并发封顶 4（防多域名同时打爆连接/触发风控）
            workerCount = SettingsStore.getInstance().advanceDownloadMethod ?
              1 : Math.min(scheduler ? Math.min(4, maxThreads) : maxThreads, pending.length);
          }
          if (pikpakState !== null) {
            pikpakState.workers = workerCount;
          }
          let nextIndex = 0;
          const workers: Promise<void>[] = [];
          const errors: WorkerError[] = [];
          for (let w = 0; w < workerCount; w++) {
            workers.push((async () => {
              while (true) {
                if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
                  return;
                }
                if (pikpakState !== null && pikpakState.stopPhase) {
                  return;
                }
                const seg: SegmentInfo | undefined = pending[nextIndex++];
                if (!seg) {
                  return;
                }
                try {
                  await this.downloadSegment(task, seg, fd, scheduler);
                } catch (e) {
                  const err: Error = e as Error;
                  if (pikpakState !== null &&
                    err.message.startsWith(ERR_PIKPAK_PARALLEL_REJECTED)) {
                    // 并行被拒不是任务失败：叫停其它 worker，切单连接
                    pikpakState.rejected = true;
                    pikpakState.stopPhase = true;
                    return;
                  }
                  if (pikpakState !== null && pikpakState.rejected &&
                    pikpakState.stopPhase) {
                    // 降级收尾期间其它 worker 的连带错误不判死，
                    // 单连接阶段会重试本段，真失败那时再报
                    logWarn(`[r814] pikpak 降级收尾忽略连带错误: ${err.message}`);
                    return;
                  }
                  // 记下来但不立刻抛出：让其它 worker 把当前段安全写完再统一报错
                  errors.push(new WorkerError(err));
                  return;
                }
              }
            })());
          }
          await Promise.all(workers);
          if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
            return;
          }
          if (errors.length > 0) {
            throw errors[0].error;
          }
          if (pikpakState === null) {
            break;
          }
          const remaining: boolean =
            task.segments.some((s) => s.status !== SegmentStatus.DONE);
          if (!remaining) {
            break;
          }
          if (!pikpakState.single && pikpakState.rejected) {
            pikpakState.single = true;
            logWarn(`[r814] pikpak 多段被拒，切单连接续传: ${task.fileName}`);
            // 短暂冷却再单连接，避免刚被限流立刻再打
            await DownloadEngine.sleep(2000);
            continue;
          }
          if (pikpakState.single && pikpakState.parallelAttempts < 2) {
            // 单连接预算跑满：下一段再探多段，服务端放开即自动提速
            pikpakState.single = false;
            logInfo(`[r814] pikpak 单连接预算跑满，再探多段: ${task.fileName}`);
            continue;
          }
          break;
        }
      } finally {
        if (pikpakState !== null) {
          this.pikpakModes.delete(task.id);
        }
      }
      const allDone: boolean = task.segments.every((s) => s.status === SegmentStatus.DONE);
      if (!allDone) {
        throw new Error('部分分段下载失败，请重试');
      }
      // 分段覆盖校验：排序后逐段无缝覆盖 [0,totalSize)，防空洞/重叠
      if (task.totalSize > 0) {
        const sorted: SegmentInfo[] = task.segments.slice()
          .sort((a: SegmentInfo, b: SegmentInfo): number => a.start - b.start);
        let coveredTo: number = 0;
        for (const seg of sorted) {
          if (seg.start > coveredTo || seg.downloaded < seg.end - seg.start + 1) {
            throw new Error(`分段覆盖校验失败（覆盖到 ${coveredTo}/${task.totalSize}），已停止并标记失败`);
          }
          coveredTo = Math.max(coveredTo, seg.end + 1);
        }
        if (coveredTo < task.totalSize) {
          throw new Error(`分段覆盖校验失败（覆盖到 ${coveredTo}/${task.totalSize}），已停止并标记失败`);
        }
      }
      // 收尾校验：磁盘上的文件必须正好等于声明的总大小，否则宁可判失败也不报“完成”
      if (task.totalSize > 0) {
        let size = -1;
        try {
          size = fs.statSync(task.filePath).size;
        } catch (e) {
          size = -1;
        }
        if (size !== task.totalSize) {
          // r432：动态内容（大小不稳定）接受已下完的文件并把总大小改成实际值；
          // 真截断（复探大小没变）保持原失败行为。stat 失败（size=-1）不进判定，照旧失败。
          const acceptDynamic: boolean = size >= 0 &&
            await this.acceptUnstableSize(task, size, '分段下载');
          if (!acceptDynamic) {
            logWarn(`[r936] 大小不一致 downloaded=${size} total=${task.totalSize} ` +
              `判失败重试（分段下载收尾核对）`);
            throw new Error(`${ERR_SHORT_READ}: 文件大小不符（应为 ${task.totalSize} 字节，实际 ${size} 字节），已停止并标记失败`);
          }
          task.totalSize = size;
        }
      }
    } finally {
      fs.closeSync(fd);
    }
  }

  /** 下载单个分段（含断点续传与重试），直接写盘到对应偏移 */
  /** 经 WebView 拉一个分段的字节区间（浏览器 TLS 指纹 + Cookie）：带 Range 头只拉该区间。
   * fetchArrayBuffer 的进度按 base64 估算，末尾补位有零头，拉完按实际字节数校准一次。 */
  private async fetchSegmentRangeViaWebView(task: DownloadTaskInfo, from: number, to: number,
    headers: Record<string, string>, onProgress?: (received: number) => void): Promise<ArrayBuffer> {
    const webHeaders: Record<string, string> = {};
    for (const k of Object.keys(headers)) {
      webHeaders[k] = headers[k];
    }
    webHeaders['Range'] = `bytes=${from}-${to}`;
    let lastReceived = 0;
    const buf: ArrayBuffer = await WebViewFetcher.fetchArrayBuffer(task.url, webHeaders,
      (received: number) => {
        lastReceived = received;
        if (onProgress) {
          onProgress(received);
        }
      });
    // base64 估算的零头（末尾补位）在这里校准成实际字节数
    if (buf.byteLength > lastReceived && onProgress) {
      onProgress(buf.byteLength);
    }
    const expected: number = to - from + 1;
    if (buf.byteLength !== expected) {
      throw new Error(`${ERR_SHORT_READ}: WebView 返回长度不符（期望 ${expected}，实际 ${buf.byteLength}）`);
    }
    return buf;
  }

  /** 分段拉到后的共享收尾：长度校验、写盘、记段进度、持久化、限速、发进度。 */
  private async finishSegment(task: DownloadTaskInfo, seg: SegmentInfo, fd: number,
    buffer: ArrayBuffer, from: number, expected: number): Promise<void> {
    const bytes: Uint8Array = new Uint8Array(buffer);
    if (bytes.byteLength !== expected) {
      throw new Error(`${ERR_SHORT_READ}: 分段长度不符（期望 ${expected}，实际 ${bytes.byteLength}）`);
    }
    // 异步分片写盘（≤256KB/片 await fs.write 防主线程卡死），短写补齐，
    // 零写入抛错不提交分段状态
    let written: number = 0;
    while (written < bytes.byteLength) {
      const end: number = Math.min(bytes.byteLength, written + 256 * 1024);
      const n: number = await fs.write(fd, buffer.slice(written, end),
        { offset: from + written });
      if (n <= 0 || n > end - written) {
        throw new Error(`${ERR_SHORT_READ}: 分段写盘零写入（段 ${seg.index}）`);
      }
      written += n;
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, 0);
      });
    }
    await this.commitWrittenSegment(task, seg, written);
  }

  /** 593修复(3973)：写盘提交与网络重试分离——已落盘分段先记 DONE，
   * 落库/限速失败不重试本段（防 from 超段尾的非法 Range）。 */
  private async commitWrittenSegment(task: DownloadTaskInfo, seg: SegmentInfo,
    written: number): Promise<void> {
    const segSize: number = seg.end - seg.start + 1;
    if (seg.downloaded + written > segSize) {
      throw new Error(`${task.fileName}: 分段 ${seg.index} 累计写盘长度不符（期望 ${segSize}，已写 ${seg.downloaded + written}）`);
    }
    seg.downloaded += written;
    if (seg.downloaded >= segSize) {
      seg.status = SegmentStatus.DONE;
    }
    // 写盘地板：downloadedSize 含在途计数，正常应 ≥ 各段已写总和；
    // 在途回调漏报时以已写总和兜底，进度至少随子块写盘推进，不停 0B。
    const writtenTotal: number = task.segments.reduce(
      (sum: number, s: SegmentInfo): number => sum + s.downloaded, 0);
    if (task.downloadedSize < writtenTotal) {
      task.downloadedSize = writtenTotal;
    }
    try {
      if (this.store) {
        await this.store.updateSegment(task.id, seg);
        await this.store.updateTask(task);
      }
    } catch (e) {
      logWarn(`分段 ${seg.index} 已写盘，落库失败（不重试本段）: ${(e as Error).message}`);
    }
    try {
      await SpeedLimiter.getInstance().throttle(task.id, task.url, written);
    } catch (e) {
      logWarn(`分段 ${seg.index} 限速等待异常（不重试本段）: ${(e as Error).message}`);
    }
    this.emitProgress(task, false);
  }

  /** 593修复(3833)：逻辑分段拆固定上限子块逐块拉取写盘，
   * 单块缓冲封顶，不再整段加载 ArrayBuffer。返回本段已写字节。 */
  private async pullChunks(task: DownloadTaskInfo, seg: SegmentInfo, fd: number,
    sourceUrl: string, headers: Record<string, string>, ifRange: string,
    trackProgress: (received: number) => void, slot: number = -1): Promise<number> {
    // r814：PikPak 单连接子块 256KiB→4MiB（请求/落库/限速开销摊薄，
    // 单连接约 500KB/s 的主因是小块往返与逐块提交）；并行阶段 1MiB
    // （被拒时在途浪费小、停得快）。开了限速按约 1 秒额度封顶防突发。
    const pikpakState: PikPakAdaptiveState | undefined = this.pikpakModes.get(task.id);
    const pikpakSingle: boolean = DownloadEngine.isPikPakTask(task) &&
      (pikpakState === undefined || pikpakState.single || pikpakState.workers <= 1);
    let chunkSize: number = 1024 * 1024;
    if (pikpakSingle) {
      chunkSize = 4 * 1024 * 1024;
      let limitKBps: number = 0;
      try {
        limitKBps = SettingsStore.getInstance().speedLimitKBps;
      } catch (e) {
        limitKBps = 0;
      }
      if (limitKBps > 0) {
        chunkSize = Math.max(256 * 1024, Math.min(chunkSize, limitKBps * 1024));
      }
    }
    const CHUNK: number = chunkSize;
    let totalWritten: number = 0;
    let receivedBase: number = 0;
    let prefetch: ChunkPrefetch | null = null;
    const startPrefetch = (from: number, base: number): ChunkPrefetch => {
      const pf: ChunkPrefetch = new ChunkPrefetch();
      pf.from = from;
      pf.to = Math.min(seg.end, from + CHUNK - 1);
      pf.base = base;
      pf.promise = HttpClient.fetchRange(sourceUrl, pf.from, pf.to,
        headers, (received: number): void => {
          pf.received = received;
          if (pf.active) {
            trackProgress(pf.base + received);
          }
        }, ifRange, task.totalSize, this.segmentHooks(task.id));
      // 写盘期间预取失败先吞 unhandled，消费时 await 原 Promise 照常抛
      pf.promise.catch((): void => {});
      return pf;
    };
    while (seg.start + seg.downloaded <= seg.end) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        break;
      }
      if (pikpakState !== undefined && pikpakState.stopPhase) {
        break;
      }
      // r887：慢速降连接后超额 worker 在子块边界让出本段（进度已落盘）
      const slowState: SlowDownloadState | undefined = this.slowModes.get(task.id);
      if (slot >= 0 && slowState !== undefined && slot >= slowState.desiredWorkers) {
        break;
      }
      const from: number = seg.start + seg.downloaded;
      const to: number = Math.min(seg.end, from + CHUNK - 1);
      let buffer: ArrayBuffer;
      const epochAtChunk: number = this.netInterruptEpoch.get(task.id) ?? 0;
      try {
        if (prefetch !== null && prefetch.from === from && prefetch.promise !== null) {
          const pf: ChunkPrefetch = prefetch;
          prefetch = null;
          pf.active = true;
          trackProgress(pf.base + pf.received);
          buffer = await (pf.promise as Promise<ArrayBuffer>);
        } else {
          prefetch = null;
          const baseAtChunk: number = receivedBase;
          buffer = await HttpClient.fetchRange(sourceUrl, from, to,
            headers, (received: number): void => {
              trackProgress(baseAtChunk + received);
            }, ifRange, task.totalSize, this.segmentHooks(task.id));
        }
      } catch (e) {
        // r882：暂停/取消秒断在途请求后立即退出，不进重试退避；
        // 切网打断不计失败，从同一偏移（已落盘进度不变）立即重拉子块。
        if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
          break;
        }
        if ((this.netInterruptEpoch.get(task.id) ?? 0) !== epochAtChunk) {
          logInfo(`[r882] 切网打断分段 ${seg.index} 子块，新网络立即重拉（偏移 ${from}）`);
          await DownloadEngine.sleep(500);
          continue;
        }
        throw e instanceof Error ? e : new Error(`${e}`);
      }
      // r813：接受缩短的 206 子区间，写实际字节，下一块从 end+1 继续
      const actual: number = buffer.byteLength;
      if (actual <= 0 || actual > to - from + 1) {
        throw new Error(`${ERR_SHORT_READ}: 子块长度不符（区间 ${from}-${to}，实际 ${actual}）`);
      }
      // r814 管道预取：写盘/落库/限速等待期间下一块已在拉，
      // 连接不空转等提交。暂停/取消/阶段切换时不预取（丢弃浪费封顶一块）。
      const nextFrom: number = from + actual;
      if (pikpakSingle && nextFrom <= seg.end &&
        !this.pauseFlags.has(task.id) && !this.cancelFlags.has(task.id) &&
        !(pikpakState !== undefined && pikpakState.stopPhase) &&
        !(pikpakState !== undefined && pikpakState.budgetLeft > 0 &&
          pikpakState.budgetLeft - actual <= 0)) {
        prefetch = startPrefetch(nextFrom, receivedBase + actual);
      }
      await this.finishSegment(task, seg, fd, buffer, from, actual);
      totalWritten += actual;
      receivedBase += actual;
      // r887：子块边界评估慢速并按退避等级歇一拍再拉下一块
      this.evaluateSlowMode(task);
      const gapMs: number = this.slowChunkGapMs(task.id);
      if (gapMs > 0 && seg.start + seg.downloaded <= seg.end &&
        !this.pauseFlags.has(task.id) && !this.cancelFlags.has(task.id)) {
        await DownloadEngine.sleep(gapMs);
      }
      // r814：单连接预算扣减，跑满停阶段切回并行探活
      if (pikpakState !== undefined && pikpakState.single &&
        pikpakState.budgetLeft > 0) {
        pikpakState.budgetLeft -= actual;
        if (pikpakState.budgetLeft <= 0) {
          pikpakState.stopPhase = true;
        }
      }
    }
    return totalWritten;
  }

  private async pullChunksViaWebView(task: DownloadTaskInfo, seg: SegmentInfo,
    fd: number, headers: Record<string, string>,
    trackProgress: (received: number) => void, slot: number = -1): Promise<number> {
    const CHUNK: number = 1024 * 1024;
    let totalWritten: number = 0;
    let receivedBase: number = 0;
    while (seg.start + seg.downloaded <= seg.end) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        break;
      }
      // r887：与原生路同口径，超额 worker 子块边界让出
      const slowState: SlowDownloadState | undefined = this.slowModes.get(task.id);
      if (slot >= 0 && slowState !== undefined && slot >= slowState.desiredWorkers) {
        break;
      }
      const from: number = seg.start + seg.downloaded;
      const to: number = Math.min(seg.end, from + CHUNK - 1);
      const expected: number = to - from + 1;
      const baseAtChunk: number = receivedBase;
      const buffer: ArrayBuffer = await this.fetchSegmentRangeViaWebView(
        task, from, to, headers, (received: number): void => {
          trackProgress(baseAtChunk + received);
        });
      await this.finishSegment(task, seg, fd, buffer, from, expected);
      totalWritten += expected;
      receivedBase += expected;
      this.evaluateSlowMode(task);
      const gapMs: number = this.slowChunkGapMs(task.id);
      if (gapMs > 0 && seg.start + seg.downloaded <= seg.end &&
        !this.pauseFlags.has(task.id) && !this.cancelFlags.has(task.id)) {
        await DownloadEngine.sleep(gapMs);
      }
    }
    return totalWritten;
  }

  /** r815：PikPak 固定偏移 416 探活绕行。服务端曾在某缓存边界截断
   * 206 子区间，此后从截断终点+1 起的 Range 恒 416（单连接/新直链
   * 都救不回）。依次换请求形态试：1 字节、64KiB 小步长、到 MiB
   * 对齐边界、8MiB 大块、MiB 对齐起点重叠拉取（丢弃已写前缀只写
   * 后缀）——任一形态拿到新字节即写盘推进、返回推进字节数；全部 416 返回
   * 0（上层刷新直链再探一轮，仍全 416 判区间损坏）；出现非 416
   * 错误返回 -1（交回普通重试，不误判损坏）。 */
  private async tryPikPak416Bypass(task: DownloadTaskInfo, seg: SegmentInfo,
    fd: number, sourceUrl: string, headers: Record<string, string>,
    ifRange: string): Promise<number> {
    const from: number = seg.start + seg.downloaded;
    const mib: number = 1024 * 1024;
    const alignedStart: number = Math.floor(from / mib) * mib;
    const alignedEnd: number = Math.ceil((from + 1) / mib) * mib - 1;
    // 重叠拉取起点在 from 之前，写盘时切后缀
    const attempts: PikPakProbeAttempt[] = [
      new PikPakProbeAttempt(from, from, '1字节'),
      new PikPakProbeAttempt(from,
        Math.min(seg.end, from + 64 * 1024 - 1), '64KiB小步长'),
      new PikPakProbeAttempt(from, Math.min(seg.end, alignedEnd),
        'MiB对齐终点'),
      new PikPakProbeAttempt(from,
        Math.min(seg.end, from + 8 * mib - 1), '8MiB大块'),
    ];
    if (alignedStart < from && alignedStart >= seg.start) {
      attempts.push(new PikPakProbeAttempt(alignedStart,
        Math.min(seg.end, from + mib - 1), 'MiB对齐起点重叠'));
    }
    let sawOtherError: boolean = false;
    for (const attempt of attempts) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        return -1;
      }
      const start: number = attempt.start;
      const end: number = attempt.end;
      const label: string = attempt.label;
      if (end < start || end < from) {
        continue;
      }
      try {
        logWarn(`[r815] 分段 ${seg.index} PikPak 416 探活 ${label}: ` +
          `bytes=${start}-${end}（卡点 ${from}）`);
        const buffer: ArrayBuffer = await HttpClient.fetchRange(
          sourceUrl, start, end, headers, undefined, ifRange, task.totalSize);
        const skip: number = from - start;
        if (buffer.byteLength <= skip) {
          // 缩短子区间只给到卡点之前，没有新字节，换下一形态
          logWarn(`[r815] 分段 ${seg.index} 探活 ${label} 无新字节` +
            `（返回 ${buffer.byteLength}，需越过 ${skip}）`);
          continue;
        }
        const suffix: ArrayBuffer = skip > 0 ?
          buffer.slice(skip) : buffer;
        await this.finishSegment(task, seg, fd, suffix, from, suffix.byteLength);
        logInfo(`[r815] 分段 ${seg.index} PikPak 416 探活 ${label} 成功，` +
          `推进 ${suffix.byteLength} 字节到 ${seg.start + seg.downloaded}`);
        return suffix.byteLength;
      } catch (e) {
        const msg: string = (e as Error).message;
        logWarn(`[r815] 分段 ${seg.index} 探活 ${label} 失败: ${msg}`);
        if (!msg.includes('HTTP 416')) {
          sawOtherError = true;
        }
      }
    }
    return sawOtherError ? -1 : 0;
  }

  private async downloadSegment(task: DownloadTaskInfo, seg: SegmentInfo, fd: number,
    scheduler?: MirrorScheduler, slot: number = -1): Promise<void> {
    seg.status = SegmentStatus.DOWNLOADING;
    const ifRange: string = task.etag.length > 0 ? task.etag : task.lastModified;
    let attempt = 0;
    // 本段是否已试过 WebView 兜底（只试一次；成功后记到 webViewPreferredTasks，后续分段直接走 WebView）
    let webViewTried: boolean = false;
    let pikpakRefreshes: number = 0;
    // r815/r816：固定偏移 416 探活轮数（每换一条 medias 节点直链
    // 再探一轮，封顶 4）；已试直链集合防换回同一节点
    let pikpakProbeRounds: number = 0;
    const pikpakTriedUrls: Set<string> = new Set<string>();
    // r816：PikPak 单连接超时只重试本段的连续计数（有实质推进清零）
    let pikpakTimeouts: number = 0;
    // Phase 4：多镜像时重试次数按源数放宽，保证剔除坏源后还有机会落到健康源
    const maxAttempt: number = scheduler ? Math.max(MAX_RETRY, scheduler.sources.length * 2) : MAX_RETRY;
    while (attempt < maxAttempt) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        seg.status = SegmentStatus.PENDING;
        return;
      }
      // r814：阶段切换叫停（并行被拒/单连接预算跑满）——已写进度保留，
      // 本段回 PENDING 由下一阶段续拉，不算失败不重试
      const pikpakState0: PikPakAdaptiveState | undefined = this.pikpakModes.get(task.id);
      if (pikpakState0 !== undefined && pikpakState0.stopPhase &&
        (seg.status as SegmentStatus) !== SegmentStatus.DONE) {
        seg.status = SegmentStatus.PENDING;
        return;
      }
      // r887：重试前已降连接的超额 worker 直接让出，不再重打
      const slowState0: SlowDownloadState | undefined = this.slowModes.get(task.id);
      if (slot >= 0 && slowState0 !== undefined && slot >= slowState0.desiredWorkers &&
        (seg.status as SegmentStatus) !== SegmentStatus.DONE) {
        seg.status = SegmentStatus.PENDING;
        return;
      }
      const from: number = seg.start + seg.downloaded;
      // Phase 4：本段本轮的源（无调度器=主 URL）；请求头按源 host 现拼
      const sourceUrl: string = scheduler ? scheduler.pick(seg.index, attempt) : task.url;
      if (scheduler && attempt === 0) {
        logInfo(`多镜像分片 ${seg.index} → ${hostOf(sourceUrl)}（字节 ${from}-${seg.end}）`);
      }
      const headers: Record<string, string> =
        DownloadEngine.headersForSource(task, sourceUrl);
      let lastReceived = 0;
      const trackProgress = (received: number): void => {
        const delta: number = received - lastReceived;
        lastReceived = received;
        if (delta > 0) {
          task.downloadedSize += delta;
          // r887：数据到达即驱动慢速评估（内部 10 秒一窗节流），
          // 不等 1MiB 子块写完才发现持续慢速
          this.evaluateSlowMode(task);
          this.emitProgress(task, false);
        }
      };
      const segDownloadedAtStart: number = seg.downloaded;
      try {
        // 593修复(3833)：子块逐块拉取写盘，缓冲封顶 1MB
        if (this.webViewPreferredTasks.has(task.id)) {
          webViewTried = true;
          try {
            await this.pullChunksViaWebView(task, seg, fd, headers, trackProgress, slot);
          } catch (e) {
            logWarn(`分段 ${seg.index} WebView 拉取失败（${(e as Error).message}），改回原生再试`);
            this.webViewPreferredTasks.delete(task.id);
            const writtenWeb: number = seg.downloaded - segDownloadedAtStart;
            task.downloadedSize = Math.max(0,
              task.downloadedSize - Math.max(0, lastReceived - writtenWeb));
            lastReceived = writtenWeb;
            await this.pullChunks(task, seg, fd, sourceUrl, headers, ifRange,
              (received: number): void => { trackProgress(writtenWeb + received); }, slot);
          }
        } else {
          await this.pullChunks(task, seg, fd, sourceUrl, headers, ifRange, trackProgress, slot);
        }
        const pikpakState1: PikPakAdaptiveState | undefined = this.pikpakModes.get(task.id);
        const slowState1: SlowDownloadState | undefined = this.slowModes.get(task.id);
        const slowYielded: boolean = slot >= 0 && slowState1 !== undefined &&
          slot >= slowState1.desiredWorkers;
        if ((seg.status as SegmentStatus) !== SegmentStatus.DONE &&
          !this.pauseFlags.has(task.id) && !this.cancelFlags.has(task.id) &&
          !(pikpakState1 !== undefined && pikpakState1.stopPhase) && !slowYielded) {
          throw new Error('分段下载失败');
        }
        if ((seg.status as SegmentStatus) !== SegmentStatus.DONE) {
          seg.status = SegmentStatus.PENDING;
        }
        if (scheduler) {
          scheduler.recordSuccess(sourceUrl);
        }
        return;
      } catch (e) {
        const msg: string = (e as Error).message;
        // r882：暂停/取消优先级最高——秒断引发的错误不重试、不退避、不走 WebView 兜底
        if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
          seg.status = SegmentStatus.PENDING;
          return;
        }
        // 远端变化 / 不支持 Range 属于“需要整任务重来”，交给上层处理，别在这里空转重试
        if (msg.startsWith(ERR_REMOTE_CHANGED) || msg.startsWith(ERR_RANGE_UNSUPPORTED)) {
          throw e instanceof Error ? e : new Error(msg);
        }
        // 已写盘子块不扣（续传从 seg.downloaded 继续），只扣未写盘的在途计数
        const writtenThisAttempt: number = seg.downloaded - segDownloadedAtStart;
        task.downloadedSize = Math.max(0,
          task.downloadedSize - Math.max(0, lastReceived - writtenThisAttempt));
        lastReceived = writtenThisAttempt;
        // r814：PikPak 并行阶段被拒（416/429）立即上抛切单连接，
        // 不在这里退避刷新（那是单连接阶段的事）、不重试并行撞墙
        const pikpakState2: PikPakAdaptiveState | undefined = this.pikpakModes.get(task.id);
        if (pikpakState2 !== undefined && !pikpakState2.single &&
          pikpakState2.workers > 1 &&
          (msg.includes('HTTP 416') || msg.includes('HTTP 429'))) {
          seg.status = SegmentStatus.PENDING;
          logWarn(`分段 ${seg.index} PikPak 并行被拒（${msg}），切单连接`);
          throw new Error(`${ERR_PIKPAK_PARALLEL_REJECTED}: ${msg}`);
        }
        // r816：PikPak 超时不整任务重试——并行阶段超时视为限流信号
        // 立即切单连接；单连接阶段只重试本段（续传偏移保留）、退避
        // 拉长，连续 8 次无实质推进才落普通失败。原先多 worker 整批
        // 超时各耗 3 次后整任务失败、0 字节循环重试。
        const isTimeout: boolean = msg.includes('2300028') ||
          msg.toLowerCase().includes('operation timeout') ||
          msg.toLowerCase().includes('timed out');
        if (isTimeout && DownloadEngine.isPikPakTask(task) &&
          !this.pauseFlags.has(task.id) && !this.cancelFlags.has(task.id)) {
          if (writtenThisAttempt >= 1024 * 1024) {
            pikpakTimeouts = 0;
          }
          const pikpakStateT: PikPakAdaptiveState | undefined =
            this.pikpakModes.get(task.id);
          if (pikpakStateT !== undefined && !pikpakStateT.single &&
            pikpakStateT.workers > 1) {
            seg.status = SegmentStatus.PENDING;
            logWarn(`[r816] 分段 ${seg.index} PikPak 并行超时，切单连接`);
            throw new Error(`${ERR_PIKPAK_PARALLEL_REJECTED}: ${msg}`);
          }
          pikpakTimeouts++;
          if (pikpakTimeouts <= 8) {
            const backoffMs: number =
              Math.min(30000, 5000 * Math.pow(2, pikpakTimeouts - 1));
            logWarn(`[r816] 分段 ${seg.index} PikPak 超时只重试本段 ` +
              `第 ${pikpakTimeouts}/8 次，退避 ${Math.round(backoffMs / 1000)} 秒`);
            seg.status = SegmentStatus.PENDING;
            await DownloadEngine.sleep(backoffMs);
            if (this.pauseFlags.has(task.id) ||
              this.cancelFlags.has(task.id)) {
              return;
            }
            seg.status = SegmentStatus.DOWNLOADING;
            continue;
          }
          logWarn(`[r816] 分段 ${seg.index} PikPak 连续超时 8 次，落普通失败`);
        }
        // 原生被 CDN 拦（连接直接挂住直到超时 / 403）且浏览器页还在、本段还没试过 WebView：
        // 改走 WebView 再拉一次（浏览器指纹），不用等 3 次原生重试都耗完。
        if (scheduler && scheduler.recordError(sourceUrl)) {
          logWarn(`多镜像源剔除: ${hostOf(sourceUrl)} 连续报错，分片改走健康源（剩 ${scheduler.aliveCount()} 源）`);
        }
        if (!webViewTried && sourceUrl === task.url &&
          !DownloadEngine.isPikPakTask(task) &&
          (HttpClient.isConnectionError(e as Error) || HttpClient.is403(e as Error)) &&
          WebViewFetcher.hasWebController()) {
          webViewTried = true;
          let webReceived = 0;
          const webSegStart: number = seg.downloaded;
          try {
            await this.pullChunksViaWebView(task, seg, fd, headers,
              (received: number): void => {
                const delta: number = received - webReceived;
                webReceived = received;
                if (delta > 0) {
                  task.downloadedSize += delta;
                  this.evaluateSlowMode(task);
                  this.emitProgress(task, false);
                }
              }, slot);
            this.webViewPreferredTasks.add(task.id);
            if ((seg.status as SegmentStatus) !== SegmentStatus.DONE) {
              // r887：慢速降连接让出/暂停，进度保留回 PENDING
              seg.status = SegmentStatus.PENDING;
              return;
            }
            logWarn(`分段 ${seg.index} 原生拉取失败（${msg}），改走 WebView 已拉到`);
            return;
          } catch (webErr) {
            const webWritten: number = seg.downloaded - webSegStart;
            task.downloadedSize = Math.max(0,
              task.downloadedSize - Math.max(0, webReceived - webWritten));
            logWarn(`分段 ${seg.index} WebView 兜底也失败: ${(webErr as Error).message}`);
          }
        }
        // r815：PikPak 单连接固定偏移 416——先小步长探活/换对齐偏移
        // 绕边界（拿到新字节直接续传）；全形态 416 再退避刷新直链探
        // 第二轮；仍全 416 判服务端区间损坏终局抛出，不再逐轮重复
        // 多段→单连接→刷新耗尽自动重试。探活遇非 416 错误不误判，
        // 落回下方普通重试。
        if (msg.includes('HTTP 416') && DownloadEngine.isPikPakTask(task) &&
          !this.pauseFlags.has(task.id) && !this.cancelFlags.has(task.id)) {
          if (pikpakProbeRounds < 4) {
            pikpakProbeRounds++;
            const probe: number = await this.tryPikPak416Bypass(
              task, seg, fd, sourceUrl, headers, ifRange);
            if (probe > 0) {
              // 探活实质推进（≥64KiB）才清零计数，正常续传、新位置
              // 再卡死重走探活；只推进几字节不清零，防 1 字节爬行
              // 无限探活，轮数耗尽判损坏
              if (probe >= 64 * 1024) {
                pikpakProbeRounds = 0;
                pikpakRefreshes = 0;
                pikpakTriedUrls.clear();
              }
              continue;
            }
            if (probe === 0 && pikpakRefreshes < 3 &&
              task.qualityKey.startsWith('pikpak://share/')) {
              pikpakRefreshes++;
              // r816：判损坏前先换 medias 节点——收集全部直链，挑一条
              // 没试过的换上再探；节点全试过仍 416 才判区间损坏。
              pikpakTriedUrls.add(task.url);
              logWarn(`分段 ${seg.index} PikPak 探活全 416，` +
                `退避10秒换节点直链再探（第 ${pikpakRefreshes} 次）`);
              await DownloadEngine.sleep(10000);
              if (this.pauseFlags.has(task.id) ||
                this.cancelFlags.has(task.id)) {
                seg.status = SegmentStatus.PENDING;
                return;
              }
              const links: string[] = await PikPakShare.refreshDirectLinks(
                task.qualityKey, task.fileName);
              let fresh: string = '';
              for (const link of links) {
                if (!pikpakTriedUrls.has(link)) {
                  fresh = link;
                  break;
                }
              }
              if (fresh.length > 0) {
                task.url = fresh;
                await this.persistTask(task).catch((): void => {});
                logInfo(`[r816] 分段 ${seg.index} PikPak 已换节点直链` +
                  `（候选 ${links.length} 条），单连接续传`);
                continue;
              }
              logWarn(`分段 ${seg.index} PikPak 无未试节点直链，判区间损坏`);
            }
            if (probe === 0) {
              seg.status = SegmentStatus.FAILED;
              if (this.store) {
                await this.store.updateSegment(task.id, seg);
              }
              logWarn(`[r815] 分段 ${seg.index} PikPak 固定偏移 ` +
                `${seg.start + seg.downloaded} 探活/刷新全 416，判服务端区间损坏`);
              throw new Error(ERR_PIKPAK_RANGE_DAMAGED);
            }
          } else {
            seg.status = SegmentStatus.FAILED;
            if (this.store) {
              await this.store.updateSegment(task.id, seg);
            }
            throw new Error(ERR_PIKPAK_RANGE_DAMAGED);
          }
        }
        attempt++;
        seg.failCount = attempt;
        logWarn(`分段 ${seg.index} 第 ${attempt} 次失败: ${msg}`);
        if (attempt >= maxAttempt) {
          seg.status = SegmentStatus.FAILED;
          if (this.store) {
            await this.store.updateSegment(task.id, seg);
          }
          throw e instanceof Error ? e : new Error('分段下载失败');
        }
        // r887：慢速模式分段重试长退避（5/10 秒+抖动），不再 1/2 秒
        // 高频重打慢速/限流服务器；普通速度维持原 1/2 秒。
        const slowStateR: SlowDownloadState | undefined = this.slowModes.get(task.id);
        if (slowStateR !== undefined && slowStateR.backoffLevel > 0) {
          const backoffMs: number = Math.min(30000,
            5000 * Math.pow(2, attempt - 1)) + Math.floor(Math.random() * 1000);
          logWarn(`[r887] 分段 ${seg.index} 慢速退避 ${Math.round(backoffMs / 1000)} 秒后重试`);
          await DownloadEngine.sleep(backoffMs);
        } else {
          await DownloadEngine.sleep(1000 * Math.pow(2, attempt - 1));
        }
      }
    }
  }

  /**
   * r717：不可续传链接——流式整文件下载（废弃整文件进内存）。
   *
   * 三条硬要求：
   *  1. requestInStream + on('dataReceive') 每块 ArrayBuffer 立即 fs.writeSync 到沙箱 cacheDir
   *     临时文件，内存恒定（只留一块，十几 KB），不再把整个文件读进 ArrayBuffer；
   *  2. 每块到达先看 task.isPaused / task.isCanceled（毫秒级暂停），并把进度刷进 relationalStore；
   *  3. 下载与校验全在临时子目录内完成，仅在最终成功后流式拷贝（copyFileSync）到目标路径
   *     （公共目录或沙箱正本），失败/暂停绝不污染用户可见的最终文件。
   *
   * r584：恢复时带 Range 试探——206 合法则 APPEND 追加续传，200 则清空重下，
   * 416/区间不合法回退全量。已下载但没下完的临时文件不写进最终路径。
   */
  private async downloadSingleShot(task: DownloadTaskInfo): Promise<void> {
    // 进入即清掉上一次可能残留的运行控制位（重下/续跑都从头开始）
    task.isPaused = false;
    task.isCanceled = false;
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      return;
    }
    if (!this.context) {
      throw new Error('下载上下文未初始化');
    }
    // 统一走 HttpClient 的请求头出口：自定义 UA / Cookie / Referer 与分段下载保持一致
    const headers: Record<string, string> = HttpClient.downloadHeaders(
      task.referer, task.cookies, task.additionalHeaders, task.url);
    const timeoutMs: number = Math.max(30000, SettingsStore.getInstance().downloadTimeoutSec * 1000);
    // ①沙箱临时子目录文件：所有下载/校验都在这里完成，不碰最终路径
    // r631：单次下载临时文件进 <类型>/<taskId> 子目录；历史 cacheDir
    // 平铺的暂停半成品先迁入保续传偏移
    const tempPath: string = `${TempDirs.taskTempDir(task)}/single.tmp`;
    try {
      const legacySingle: string = `${this.context.cacheDir}/single_${task.id}.tmp`;
      if (!fs.accessSync(tempPath) && fs.accessSync(legacySingle)) {
        TempDirs.moveTo(legacySingle, tempPath);
      }
    } catch (e) {
      // 迁不进来就新下，不阻塞
    }

    // db 进度刷盘串行化：同一时刻只允许一个 update 在飞；飞行期间的新进度记在
    // pendingBytes，写完后再补一次，保证最后一块的进度一定落库（块太密也压不垮 DB）。
    // 先声明，供下面 handleChunk 闭包调用（避免前向引用）。
    let dbFlushing: boolean = false;
    let pendingBytes: number = -1;
    const store: DownloadStore | null = this.store;
    const dbFlushFlush = (): void => {
      pendingBytes = task.downloadedSize;
      if (dbFlushing || store === null) {
        return;
      }
      dbFlushing = true;
      const bytes: number = pendingBytes;
      pendingBytes = -1;
      store.updateProgressBytes(task.id, bytes).catch(() => {
        // 落库失败不影响下载本身，下一块会再写
      }).finally(() => {
        dbFlushing = false;
        // 飞行期间攒了新进度 → 再刷一次
        if (pendingBytes >= 0) {
          dbFlushFlush();
        }
      });
    };

    // ②每块回调：毫秒级暂停/取消检查 + 进度刷盘。严格 ArkTS：用独立函数，不用对象字面量。
    const handleChunk = (chunkBytes: number, received: number, total: number): void => {
      task.downloadedSize = received;
      if (total > 0 && task.totalSize < total) {
        task.totalSize = total;
      }
      this.emitProgress(task, false);
      // r717：每块都触发一次轻量进度落库（只写 downloaded_size 一列），不阻塞数据流。
      dbFlushFlush();
    };
    const checkStop = (): StreamStopDecision => {
      if (task.isCanceled || this.cancelFlags.has(task.id)) {
        return 'cancel';
      }
      if (task.isPaused || this.pauseFlags.has(task.id)) {
        return 'pause';
      }
      return 'continue';
    };

    // r584：恢复时先看临时文件实际大小（以文件为准，修正 downloadedSize），
    // >0 就带 Range 试探续传：206 合法追加、200 清空重下、416/区间不合法回退全量。
    let existingSize: number = 0;
    try {
      if (fs.accessSync(tempPath)) {
        existingSize = fs.statSync(tempPath).size;
      }
    } catch (e) {
      existingSize = 0;
    }
    if (existingSize > 0 && task.totalSize > 0 && existingSize > task.totalSize) {
      // 593修复(4191)：临时文件超长判定失效，删除重下不改计数冒充
      logWarn(`临时文件超长（${existingSize} > 总量 ${task.totalSize}），删除重下: ${task.fileName}`);
      this.removeTempQuietly(tempPath);
      existingSize = 0;
      task.downloadedSize = 0;
    }
    if (existingSize > 0 && task.totalSize > 0 && existingSize === task.totalSize) {
      // 临时文件已下满（暂停卡在校验/拷贝前）：直接走下方校验拷贝，不再发请求
      existingSize = task.totalSize;
      task.downloadedSize = existingSize;
      logInfo(`Range 试探: 临时文件已下满 ${existingSize} 字节，直接校验拷贝`);
      const doneResult: StreamResult = { written: existingSize, total: task.totalSize, responseCode: 206 };
      await this.finishSingleShot(task, tempPath, doneResult);
      return;
    }
    if (existingSize > 0) {
      task.downloadedSize = existingSize;
      logInfo(`Range 试探: 临时文件已有 ${existingSize} 字节，带 Range 恢复`);
    }
    const streamOptions: StreamToFileOptions = {
      resumeFrom: existingSize,
      expectedTotal: task.totalSize > 0 ? task.totalSize : -1,
      onRequestReady: (req: http.HttpRequest): void => {
        this.activeStreamRequests.set(task.id, req);
      },
      onRequestDone: (req: http.HttpRequest): void => {
        // 只删自己注册的那条，防旧请求 finally 误删新请求
        if (this.activeStreamRequests.get(task.id) === req) {
          this.activeStreamRequests.delete(task.id);
        }
      }
    };
    let result: StreamResult;
    try {
      // Phase 2 403 防盗链自愈（仅原生直链 singleShot 路）：首请求用 rawHeadersJson
      // 快照头；403→策略A 保留 Cookie 清 Referer/Origin；再 403→策略B Referer=
      // 目标主域名根路径。每策略一次、总封顶 3 次请求，之后落既有 WebView 兜底/
      // 失败重试链，不与 HLS/接管 403 链叠加。
      let attemptHeaders: Record<string, string> = headers;
      let strategy: number = 0;
      let rangeFellBack: boolean = false;
      while (true) {
        try {
          result = await HttpClient.streamToFile(task.url, tempPath, attemptHeaders, handleChunk, checkStop,
            { connect: 30000, read: timeoutMs }, streamOptions);
          break;
        } catch (e1) {
          const err1: Error = e1 instanceof Error ? e1 : new Error(`${e1}`);
          if (err1.message.startsWith(ERR_STREAM_RANGE_INVALID) && existingSize > 0 && !rangeFellBack) {
            // 416/区间不合法：不带 Range 全量重下（TRUNC 清空临时文件），同策略只回退一次
            rangeFellBack = true;
            existingSize = 0;
            logWarn(`Range 试探不合法（${err1.message}），回退全量重下`);
            task.downloadedSize = 0;
            streamOptions.resumeFrom = 0;
            continue;
          }
          const stopping: boolean = task.isPaused || task.isCanceled ||
            this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id);
          if (!HttpClient.is403(err1) || strategy >= 2 || stopping) {
            throw err1;
          }
          strategy++;
          // 403 响应体可能已写进临时文件（resumeFrom=0 时 TRUNC 直写）：重试同为
          // TRUNC/同偏移 APPEND，错误页字节不会混进成品；进度计数复位到续传偏移
          task.downloadedSize = existingSize;
          attemptHeaders = DownloadEngine.headersFor403Strategy(headers, task.url, strategy);
          logWarn(strategy === 1
            ? `403 自愈策略A：保留 Cookie、清空 Referer/Origin 重试: ${task.fileName}`
            : `403 自愈策略B：Referer 改为目标主域名根路径重试: ${task.fileName}`);
        }
      }
    } catch (e) {
      const err: Error = e instanceof Error ? e : new Error(`${e}`);
      // r583 双保险：错误原文没带暂停/取消前缀、但任务控制位已置位时，仍按暂停/取消
      // 归类，绝不走网络错误自动重试（用户点了暂停却自己重下）。
      const paused: boolean = err.message.startsWith(ERR_STREAM_PAUSED) ||
        task.isPaused || this.pauseFlags.has(task.id);
      const canceled: boolean = err.message.startsWith(ERR_STREAM_CANCELED) ||
        task.isCanceled || this.cancelFlags.has(task.id);
      if (canceled) {
        // 取消：临时文件删掉，不污染最终路径；上层 startTask 尾巴按 cancelFlags 对账
        this.removeTempQuietly(tempPath);
        return;
      }
      if (paused) {
        // 暂停：保留临时文件（下次恢复带 Range 试探续传）。Phase 2：以临时文件
        // 实际大小为准对账最新偏移并刷库（每块已轻量刷 downloaded_size，这里
        // 再全量 persist 一次，冷启动读到的偏移与磁盘一致；临时文件路径为
        // 临时子目录 single.tmp 确定性命名，无需另存列）。
        try {
          if (fs.accessSync(tempPath)) {
            task.downloadedSize = fs.statSync(tempPath).size;
          }
        } catch (e2) {
          // 读不到就保留内存计数，下次恢复仍以文件大小修正
        }
        await this.persistTask(task);
        logInfo(`暂停偏移已刷库: ${task.fileName} 已下 ${task.downloadedSize} 字节，临时文件 ${tempPath}`);
        return;
      }
      // 原生被 CDN 拦（连接挂住直到超时 / 403）且浏览器页还在：改走 WebView 再拉一次（浏览器指纹）。
      // WebViewFetcher 只有整文件接口，这条兜底仍进内存；它是极少数被 CDN 按指纹拦的场景，
      // 主路径（上面的流式）才是常规路径，符合「内存恒定」的设计目标。
      if ((HttpClient.isConnectionError(err) || HttpClient.is403(err)) && WebViewFetcher.hasWebController()) {
        logWarn(`流式下载原生拉取失败（${err.message}），改走 WebView: ${maskUrlPassword(task.url).substring(0, 100)}`);
        // 593修复(4295)：WebView 整文件内存兜底设严格上限，超限放弃
        const WEBVIEW_FALLBACK_MAX: number = 128 * 1024 * 1024;
        if (task.totalSize > WEBVIEW_FALLBACK_MAX) {
          logWarn(`WebView 兜底文件过大（${task.totalSize} 字节），已放弃整文件内存下载`);
          throw err;
        }
        task.downloadedSize = 0;
        const onProgress = (received: number): void => {
          // 593修复(4296)：进度回调检查暂停/取消
          if (task.isPaused || task.isCanceled ||
            this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
            return;
          }
          task.downloadedSize = received;
          this.emitProgress(task, false);
        };
        let buffer: ArrayBuffer;
        try {
          buffer = await WebViewFetcher.fetchArrayBuffer(task.url, headers, onProgress);
        } catch (webErr) {
          const webMsg: string = webErr instanceof Error ? webErr.message : `${webErr}`;
          if (isWebViewUnavailableError(webMsg)) {
            // WebView 兜底不可用（浏览器页未打开等）不是失败根因：
            // 保留原始 HTTP 错误归因，不让 WEBVIEW_DETACHED 覆盖它。
            logWarn(`WebView 兜底不可用（${webMsg}），保留原始错误: ${err.message}`);
            this.removeTempQuietly(tempPath);
            throw err;
          }
          throw new Error(webMsg);
        }
        if (task.isCanceled || this.cancelFlags.has(task.id)) {
          this.removeTempQuietly(tempPath);
          return;
        }
        if (task.isPaused || this.pauseFlags.has(task.id)) {
          return;
        }
        if (buffer.byteLength > WEBVIEW_FALLBACK_MAX) {
          logWarn(`WebView 兜底文件过大（${buffer.byteLength} 字节），已放弃整文件内存下载`);
          throw err;
        }
        const fb: fs.File = fs.openSync(tempPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
          // 分块写盘并补短写
          let writtenFb: number = 0;
          while (writtenFb < buffer.byteLength) {
            const endFb: number = Math.min(buffer.byteLength, writtenFb + 256 * 1024);
            const n: number = await fs.write(fb.fd, buffer.slice(writtenFb, endFb));
            if (n <= 0) {
              throw new Error('WebView 兜底写盘零写入');
            }
            writtenFb += n;
            await new Promise<void>((resolve: () => void): void => {
              setTimeout(resolve, 0);
            });
          }
        } finally {
          fs.closeSync(fb.fd);
        }
        result = { written: buffer.byteLength, total: task.totalSize, responseCode: 200 };
      } else {
        // 保留半成品供 Range 续传（旧口径删临时文件，每轮重试从 0 重下
        // 且 429 时反复全量请求）；彻底失败由 onTaskFailed 清临时
        try {
          if (fs.accessSync(tempPath)) {
            task.downloadedSize = fs.statSync(tempPath).size;
          }
        } catch (e2) { /* 保留内存计数 */ }
        throw err;
      }
    }

    await this.finishSingleShot(task, tempPath, result);
  }

  /** r584：singleShot 收尾（沙箱内校验 → 流式拷贝到最终路径 → 落库）。
   * 正常下完与「临时文件已下满直接校验」两条路共用。 */
  private async finishSingleShot(task: DownloadTaskInfo, tempPath: string,
    result: StreamResult): Promise<void> {
    // ③沙箱内完成校验（不碰最终路径）
    const written: number = result.written;
    task.downloadedSize = written;
    // r936：已知总大小取三源最大值核对——task.totalSize（探测/
    // 候选透传）、本响应声明 result.total（Content-Length/
    // Content-Range）。此前 result.total>0 就覆盖 task.totalSize，
    // 本响应声明偏小（或进度估算污染）时截断文件与被覆盖后的
    // 总量自洽、直接判完成；现在任一已知且不一致都进复探判定，
    // 复探坐实动态内容才接受（r432 口径不变）。
    let knownTotal: number = Math.max(task.totalSize, result.total);
    if (knownTotal <= 0 && written > 0 && !task.isM3u8 && !task.isMpd &&
      task.audioUrl.length === 0) {
      // 全程未知总量：落位前复探一次 Content-Length 补已知总量
      knownTotal = await this.probeKnownTotal(task);
    }
    if (knownTotal > 0) {
      task.totalSize = knownTotal;
    }
    if (task.totalSize > 0 && written !== task.totalSize) {
      const acceptDynamic: boolean = await this.acceptUnstableSize(task, written, '流式下载');
      if (!acceptDynamic) {
        logWarn(`[r936] 大小不一致 downloaded=${written} total=${task.totalSize} ` +
          `判失败重试（流式下载不落位成品，半成品保留 Range 续传）`);
        if (written > task.totalSize) {
          // 超长半成品续传无意义（下轮 existingSize>total 也会删），
          // 当场清掉；偏小保留供 Range 追加补齐，不从头重下。
          this.removeTempQuietly(tempPath);
        }
        throw new Error(`${ERR_SHORT_READ}: 文件大小不符（应为 ${task.totalSize} 字节，实际 ${written} 字节）`);
      }
      task.totalSize = written;
    }
    if (task.totalSize <= 0) {
      // 总大小全未知且复探也探不到：按实际落盘收尾，不误杀
      task.totalSize = written;
    }

    // ④仅在最终成功后，流式拷贝临时文件到目标路径（公共目录/沙箱正本）
    await this.copyStreamToFile(tempPath, task.filePath);
    this.removeTempQuietly(tempPath);

    await this.persistTask(task);
    this.emitProgress(task, true);
  }

  /** Phase 2 403 自愈请求头：strategy=1 清 Referer/Origin 保 Cookie；
   * strategy=2 Referer/Origin 改目标主域名根。大小写变体一并清，防快照头残留。 */
  private static headersFor403Strategy(base: Record<string, string>, url: string,
    strategy: number): Record<string, string> {
    // r753：googlevideo 的 403 不是防盗链 Referer 问题，剥 Referer/Origin
    // 只会更像伪造客户端——身份头原样保留，靠 Range 分段与对齐 UA 放行。
    if (DownloadEngine.isGoogleVideoUrl(url)) {
      const keep: Record<string, string> = {};
      for (const key of Object.keys(base)) {
        keep[key] = base[key];
      }
      return keep;
    }
    const out: Record<string, string> = {};
    for (const key of Object.keys(base)) {
      const lower: string = key.toLowerCase();
      if (lower === 'referer' || lower === 'origin') {
        continue;
      }
      out[key] = base[key];
    }
    if (strategy === 2) {
      const origin: string = originOf(url);
      if (origin.length > 0) {
        out['Referer'] = `${origin}/`;
        out['Origin'] = origin;
      }
    }
    return out;
  }

  /** r717：删除流式下载临时文件（不存在也忽略） */
  private removeTempQuietly(path: string): void {
    try {
      if (fs.accessSync(path)) {
        fs.unlinkSync(path);
      }
    } catch (e) {
      // 删不掉不影响主流程
    }
  }

  /** r717：流式拷贝文件（固定 1MB 缓冲，内存恒定）——从沙箱临时子目录文件到最终路径。
   *  r583：拷贝后大小复核；失败（异常或大小不一致）删除残留的半截最终文件，
   *  源临时文件保留（调用方只在拷贝成功后才删），重试不必整文件重下校验前的数据。 */
  private async copyStreamToFile(src: string, dest: string): Promise<void> {
    const CHUNK: number = 1024 * 1024;
    const buffer: ArrayBuffer = new ArrayBuffer(CHUNK);
    const srcSize: number = fs.statSync(src).size;
    const dir: string = dest.substring(0, dest.lastIndexOf('/'));
    if (dir.length > 0) {
      try { fs.mkdirSync(dir, true); } catch (e) { /* 已存在 */ }
    }
    // 593修复(4403)：先拷到独占临时目标校验，再备份旧文件原子落位；
    // 失败只清本次临时文件，绝不删除未成功打开的已有 dest。
    const stamp: string = `${Date.now()}_${Math.floor(Math.random() * 1000000)}`;
    const tmpDest: string = `${dest}.copytmp_${stamp}`;
    const backupDest: string = `${dest}.copybak_${stamp}`;
    const srcFd: number = fs.openSync(src, fs.OpenMode.READ_ONLY).fd;
    let destFd: number = -1;
    let copied: number = 0;
    try {
      destFd = fs.openSync(tmpDest,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC).fd;
      // 异步分片拷贝（官方指导：耗时 read/write 用异步接口防主线程卡死）
      let read: number = 0;
      do {
        read = await fs.read(srcFd, buffer, { offset: copied, length: CHUNK });
        if (read < 0 || read > CHUNK) {
          throw new Error(
            `文件拷贝读取异常: 已拷贝 ${copied}，期望至多 ${CHUNK}，本次返回 ${read}`);
        }
        if (read > 0) {
          let written: number = 0;
          while (written < read) {
            const n: number = await fs.write(destFd,
              buffer.slice(written, read));
            if (n <= 0) {
              throw new Error('文件拷贝写盘零写入');
            }
            written += n;
          }
          copied += read;
          await new Promise<void>((resolve: () => void): void => {
            setTimeout(resolve, 0);
          });
        }
      } while (read > 0);
      try { fs.fsyncSync(destFd); } catch (e) { /* 大小复核兜底 */ }
    } catch (e) {
      if (destFd >= 0) {
        try { fs.closeSync(destFd); } catch (e2) { /* 忽略 */ }
        destFd = -1;
      }
      this.removeTempQuietly(tmpDest);
      throw new Error(`拷贝到最终路径失败：${e instanceof Error ? e.message : `${e}`}`);
    } finally {
      try { fs.closeSync(srcFd); } catch (e) { /* 忽略 */ }
      if (destFd >= 0) {
        try { fs.closeSync(destFd); } catch (e) { /* 忽略 */ }
      }
    }
    let tmpSize: number = -1;
    try { tmpSize = fs.statSync(tmpDest).size; } catch (e) { tmpSize = -1; }
    if (copied !== srcSize || tmpSize !== srcSize) {
      this.removeTempQuietly(tmpDest);
      throw new Error(`拷贝到最终路径大小不一致（源 ${srcSize} 字节，拷贝 ${copied}，落盘 ${tmpSize}）`);
    }
    // 落位：已有 dest 先备份，rename 成功后删备份；失败恢复备份
    let backedUp: boolean = false;
    try {
      if (fs.accessSync(dest)) {
        fs.renameSync(dest, backupDest);
        backedUp = true;
      }
      fs.renameSync(tmpDest, dest);
      if (fs.statSync(dest).size !== srcSize) {
        throw new Error('拷贝到最终路径大小不一致');
      }
      if (backedUp) {
        this.removeTempQuietly(backupDest);
      }
    } catch (e) {
      this.removeTempQuietly(tmpDest);
      if (backedUp) {
        try {
          if (fs.accessSync(dest)) {
            fs.unlinkSync(dest);
          }
          fs.renameSync(backupDest, dest);
        } catch (rollbackErr) {
          // 备份保留待人工/对账处理
        }
      }
      throw new Error(`拷贝到最终路径落位失败：${e instanceof Error ? e.message : `${e}`}`);
    }
  }

  /** 当前是否连着 Wi-Fi（仅 Wi-Fi 下载设置用） */
  /**
   * r705 切网自动重连：注册系统默认网络的可用/丢失监听。
   * 对标 1DM「监听网络变化，立即关活跃连接重连」——Wi-Fi↔流量切换、断网复网时，
   * 立即叫醒正在等待退避（尤其 403 的 60~900s 长间隔）的失败任务，不必干等。
   * 只在网络句柄 netId 真正变化时动作，忽略注册初次的抖动回调。
   */
  private setupNetworkListener(): void {
    try {
      if (this.netConn !== null) {
        return;
      }
      const conn: connection.NetConnection = connection.createNetConnection();
      this.netConn = conn;
      conn.register((err: BusinessError): void => {
        if (err) {
          logWarn(`切网重连：网络监听注册失败: ${err.message}`);
          return;
        }
        // 记下当前默认网络 netId 作为基线
        connection.getDefaultNet().then((h: connection.NetHandle): void => {
          this.lastNetId = h.netId;
        }).catch((): void => {});
        logInfo('切网重连：网络监听已注册（netAvailable/netLost）');
      });
      conn.on('netAvailable', (handle: connection.NetHandle): void => {
        this.onNetworkReconnected(handle.netId);
      });
      conn.on('netLost', (): void => {
        logInfo('切网重连：网络丢失，等待恢复后重连');
      });
    } catch (e) {
      logWarn(`切网重连：注册网络监听异常: ${(e as Error).message}`);
    }
  }

  /** 网络恢复：netId 变化才算真切网，立即叫醒等待退避重试的任务。 */
  private onNetworkReconnected(newNetId: number): void {
    const changed: boolean = this.lastNetId >= 0 && newNetId !== this.lastNetId;
    this.lastNetId = newNetId;
    if (!changed) {
      return;
    }
    // r602：真切网先清 uTLS 连接池——池里是旧网络的连接，复用即
    // unexpected EOF（2026-12-14 10:10:19 切网同秒 6 片 EOF 连败）。
    // 与「切网自动重连」开关无关：清池是正确性动作，不叫醒任务。
    if (Date.now() - this.lastPoolClearAt < 15000) {
      logInfo('切网重连：netId 抖动去抖，15s 内已清过 uTLS 连接池，本次跳过清池');
    } else {
      this.lastPoolClearAt = Date.now();
      // r635：与清池同去抖门——切网瞬间打断在途 Aria2 分片批次，
      // 不让它死等旧网卡到超时；结算层改走兜底链在新网络重发。
      // 与切网重连开关无关（同清池，属正确性动作）。
      HlsDownloader.getInstance().interruptAria2ForNetworkSwitch();
      import('./UtlsProbeBridge').then((bridge: typeof import('./UtlsProbeBridge')): void => {
        if (bridge.utlsResetPool()) {
          logInfo('切网重连：uTLS 连接池已清（旧网络连接不再复用）');
        }
      }).catch((): void => {
        // 桥不可用时静默：Go 侧 EOF 重试仍会清池兜底
      });
    }
    // r882：真切网打断在途分段请求——旧网卡半开连接只会死等 readTimeout
    // （夸克 58GB 切网后挂着不恢复实证）；代次+1 后 pullChunks 不计失败
    // 立即在新网络重拉同一子块。与清池/HLS 打断同属正确性动作，不受
    // 切网重连开关 gate（开关只管叫醒退避任务）。
    this.tasks.forEach((t: DownloadTaskInfo): void => {
      if (t.status === TaskStatus.DOWNLOADING &&
        this.activeSegmentRequests.has(t.id)) {
        this.netInterruptEpoch.set(t.id,
          (this.netInterruptEpoch.get(t.id) ?? 0) + 1);
        // 只断分段请求，不动单流（单流秒断会落 aria2 兜底误判）
        const segReqs: Set<http.HttpRequest> | undefined =
          this.activeSegmentRequests.get(t.id);
        if (segReqs) {
          this.activeSegmentRequests.delete(t.id);
          segReqs.forEach((r: http.HttpRequest): void => {
            try { r.destroy(); } catch (e) { /* 忽略 */ }
          });
          logInfo(`[r882] 切网打断在途分段请求 ${segReqs.size} 条: ${t.fileName}`);
        }
      }
    });
    if (!SettingsStore.getInstance().networkSwitchReconnect) {
      return;
    }
    logInfo(`切网重连：网络已切换（netId ${newNetId}），叫醒等待重试的任务`);
    // 清掉所有待执行的退避定时器，立即重试这些任务（保留 failCount，不当成功清账）
    const pendingIds: string[] = Array.from(this.retryTimers.keys());
    for (const id of pendingIds) {
      this.clearAutoRetry(id);
      const t: DownloadTaskInfo | undefined = this.tasks.get(id);
      if (t && (t.status === TaskStatus.FAILED || t.status === TaskStatus.QUEUED) && !this.pageNoMediaTasks.has(id)) {
        logInfo(`切网重连：立即重试 ${t.fileName}`);
        // r629：与定时器到点同路（HLS 400 先 Regrab 刷清单再接力）
        this.runAutoRetry(id).catch((e: Error): void => {
          logWarn(`切网重连重试失败: ${e.message}`);
        });
      }
    }
  }

  private static async isWifiConnected(): Promise<boolean> {
    try {
      const netHandle: connection.NetHandle = await connection.getDefaultNet();
      const caps: connection.NetCapabilities = await connection.getNetCapabilities(netHandle);
      return caps.bearerTypes.includes(connection.NetBearType.BEARER_WIFI);
    } catch (e) {
      logWarn(`Wi-Fi 状态查询失败，按非 Wi-Fi 处理: ${(e as Error).message}`);
      return false;
    }
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }
}
