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
import { MediaConverter } from './MediaConverter';
import promptAction from '@ohos.promptAction';
import { HttpClient, StreamResult, StreamStopDecision, ERR_RANGE_UNSUPPORTED, ERR_SHORT_READ, ERR_REMOTE_CHANGED, ERR_WEBVIEW_UNAVAILABLE, ERR_STREAM_PAUSED, ERR_STREAM_CANCELED, ERR_STREAM_RANGE_INVALID, StreamToFileOptions } from '../utils/HttpClient';
import { WebViewFetcher } from './WebViewFetcher';
import { guessFileName, sanitizeFileName, isM3u8ContentType, maskUrlPassword, resolveUrl, isHashLikeName, isGenericMediaName, fallbackMediaName, hostOf, originOf, formatSize } from '../utils/UrlUtils';
import { TaskMetricsStore, MetricEvent } from './TaskMetricsStore';
import { CapturedLinksStore } from './CapturedLinksStore';
import { logInfo, logWarn } from '../utils/Logger';
import { PublicDownloadDir } from './PublicDownloadDir';
import common from '@ohos.app.ability.common';
import util from '@ohos.util';

const MAX_RETRY = 3;
/** r432：直链任务探测到网页、且页面里一个媒体都没找到时的失败原因。
 * 原文写进任务的 errorMessage（用户在列表里直接能看到）；startTask / retryTask
 * 靠它（加内存集合）识别这类终局失败——不下载、不自动重试，重试也还是同一个网页。 */
const ERR_PAGE_NO_MEDIA: string = '这是网页，未找到可下载的媒体';
const SEGMENT_SIZE = 4 * 1024 * 1024;
const MIN_SEGMENT_SIZE = 256 * 1024;
const MAX_SEGMENTS = 16;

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

/** 通知进度口径结果（见 DownloadEngine.notifyBasis） */
interface NotifyBasis {
  percent: number;
  segText: string;
}

export class DownloadEngine {
  private static instance: DownloadEngine | null = null;
  private store: DownloadStore | null = null;
  private context: Context | null = null;
  // r705 切网自动重连：网络监听对象 + 上一次网络句柄 id + 待执行自动重试的定时器。
  private netConn: connection.NetConnection | null = null;
  private lastNetId: number = -1;
  /** r607：uTLS 连接池清池去抖——netId 在 101/148 间反复横跳时每跳
   * 都清池，在途连接全废、EOF 连环（11:06–11:12 三跳实证）。15s 内
   * 只清一次（首次真切网照清），叫醒重试不受影响 */
  private lastPoolClearAt: number = 0;
  private retryTimers: Map<string, number> = new Map<string, number>();
  /** r629：自动重试 Regrab 在途任务（保活判据 + 防重入）。 */
  private autoRegrabInFlight: Set<string> = new Set<string>();
  /** r636：后处理在途任务（FFmpeg 合并/转码/移动/相册登记/去重搬移）。
   * 任务进后处理前状态已切 COMPLETED，refreshBackgroundState 只数
   * DOWNLOADING/QUEUED 时，多任务并行下另一个任务收尾触发 refresh
   * 会误判无活动、提前 stopBackgroundRunning，大文件收尾被后台冻结。 */
  private postProcessInFlight: Set<string> = new Set<string>();
  private tasks: Map<string, DownloadTaskInfo> = new Map<string, DownloadTaskInfo>();
  private running: Set<string> = new Set<string>();
  private pauseFlags: Set<string> = new Set<string>();
  /** r584：singleShot 流式下载在途请求注册表（任务id → HttpRequest）。
   * pauseTask/cancelTask 置位后立即从这里取请求当场 off+destroy 秒断，
   * 不等下一块数据/readTimeout。请求结束由 streamToFile 的 finally 注销。 */
  private activeStreamRequests: Map<string, http.HttpRequest> = new Map<string, http.HttpRequest>();
  private cancelFlags: Set<string> = new Set<string>();
  /** r392：暂停收尾（worker 未退出）期间用户点了继续——先记意图，worker 在
   * startTask 的 finally 真正退出后重新拉起；暂停/取消/删除都会清掉它 */
  private resumeRequested: Set<string> = new Set<string>();
  /** r432：“网页无媒体”终局失败的任务 id（内存集合；落库的 errorMessage 是跨重启的同一标记） */
  private pageNoMediaTasks: Set<string> = new Set<string>();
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
  /** r491：定时开始检查的定时器（init 后常驻，30 秒一轮）与防重入标记 */
  private scheduleTimer: number = -1;
  private scheduleChecking: boolean = false;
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
  /** r381：速度历史区间平均的锚点（{时刻, 已下载字节}）——历史每点记自上一个
   * 记录点以来的平均速度，锚点即上一个记录点；暂停/完成/失败与删除时清 */
  private speedHistoryAnchors: Map<string, SpeedSample> = new Map<string, SpeedSample>();
  /** 正在跑的任务数（排队上限用） */
  private activeCount: number = 0;
  /** 等空位的任务唤醒函数 */
  private waiters: Array<() => void> = [];
  /** 正在自动转码的任务 id（防重复触发） */
  private autoTranscoding: Set<string> = new Set<string>();
  /** 走过 WebView 兜底的任务 id（和 HLS 一致）：原生被 CDN 按指纹拦过一次后，
   * 后续分段默认直接走 WebView，不再浪费时间原生重试。 */
  private webViewPreferredTasks: Set<string> = new Set<string>();
  // r247：Aria2 桥接模块缓存（动态 import，.so 缺失/加载失败时为 null，不抛错）。
  private static aria2Bridge: typeof import('./Aria2Bridge') | null | undefined = undefined;

  static getInstance(): DownloadEngine {
    if (!DownloadEngine.instance) {
      DownloadEngine.instance = new DownloadEngine();
    }
    return DownloadEngine.instance;
  }

  /** 初始化：加载数据库里的任务，未完成的统一置为已暂停 */
  async init(context: Context): Promise<void> {
    if (this.store) {
      return;
    }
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
    for (const task of tasks) {
      if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.QUEUED) {
        // 上次是被关掉应用打断的（不是用户点的暂停）：打上标记，供“启动自动续传”判断。
        // 用户主动暂停的任务库里本来就是 PAUSED，走不到这里，所以下次启动不会被偷偷续上。
        task.interruptedByRestart = true;
        task.status = TaskStatus.PAUSED;
        task.errorMessage = '';
        await this.store.updateTask(task);
      }
      if (!task.isM3u8) {
        task.segments = await this.store.getSegments(task.id);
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
      TempDirs.sweepOrphanTempDirs(known);
    }, 3000);
    logInfo(`DownloadEngine 初始化完成，载入 ${tasks.length} 个任务`);
    // r491：定时开始——启动先补跑一轮已到期的（应用没运行时错过的），再挂
    // 30 秒轮询；检查方法内部先清标记再启动，每个任务只会被补跑一次
    this.checkScheduledTasks();
    if (this.scheduleTimer < 0) {
      this.scheduleTimer = setInterval(() => {
        this.checkScheduledTasks();
      }, 30000);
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
    if (this.speedHistoryLoaded) {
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
            if (typeof v === 'number' && v >= 0) {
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

  /** r342：速度历史整表落盘（同步写、量小：每任务至多 240 个数）；
   * 失败只记一行、绝不影响下载 */
  private flushSpeedHistory(): void {
    this.ensureSpeedHistoryLoaded();
    const path: string = this.speedHistoryPath();
    if (path.length === 0) {
      return;
    }
    try {
      const obj: Record<string, number[]> = {};
      this.speedHistory.forEach((arr: number[], id: string): void => {
        obj[id] = arr;
      });
      const file: fs.File = fs.openSync(path,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(obj));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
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

  private emitProgress(task: DownloadTaskInfo, force: boolean): void {
    // 已删的任务不再发进度
    if (!this.tasks.has(task.id)) {
      return;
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
    if (!force && now - lastTime < 500) {
      // r564：尾随补发——节流窗口内只挂一个定时器，到期以最新
      // downloadedSize 补发（emitProgress 读的是 task 活对象）
      if (!this.pendingEmitTimers.has(task.id)) {
        const timer: number = setTimeout((): void => {
          this.pendingEmitTimers.delete(task.id);
          this.emitProgress(task, false);
        }, 500 - (now - lastTime));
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
        stageLabel.length > 0 ? stageLabel : '下载中').catch(() => {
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
    }
    const task: DownloadTaskInfo = new DownloadTaskInfo();
    task.id = newTaskId();
    task.url = url;
    task.fileName = fileName;
    task.filePath = filePath;
    task.totalSize = size > 0 ? size : -1;
    task.downloadedSize = size > 0 ? size : 0;
    task.status = TaskStatus.COMPLETED;
    task.createdAt = Date.now();
    task.errorMessage = '';
    await this.store.insertTask(task);
    this.tasks.set(task.id, task);
    this.emitStatus(task);
    logInfo(`本地成品已登记为完成任务: ${fileName} (${size}B) path=${filePath}`);
    return task;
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
    audioUrl?: string): Promise<DownloadTaskInfo> {
    if (!this.store || !this.context) {
      throw new Error('DownloadEngine 未初始化');
    }
    // r591：粘贴链接常带首尾空白，先 trim（内部空格不动，防破坏签名）
    url = url.trim();
    // r592：入队前 URL 校验——scheme 必须 http/https（ftp 为既有功能保留），
    // 内部含空白即畸形（如 mux 链接中间多了空格）：明确报错、不入队、
    // 不触发重试，避免 Aria2 %20 404 与原生 2300003 反复重试。
    const lowerForCheck: string = url.toLowerCase();
    const schemeOk: boolean = lowerForCheck.startsWith('http://') ||
      lowerForCheck.startsWith('https://') || lowerForCheck.startsWith('ftp://');
    const hasWhitespace: boolean = /[\s]/.test(url);
    if (!schemeOk || hasWhitespace) {
      const reason: string = hasWhitespace
        ? '链接格式不正确：地址中间不能有空格，请检查后重新粘贴'
        : '链接格式不正确：只支持 http:// 或 https:// 开头的地址';
      logWarn(`URL 校验拒绝入队: ${reason}`);
      throw new Error(reason);
    }
    // r580：入队去重（引擎层统一口径，此前只有分享解析派发有去重，抓取
    // 入队没有——真机同文件建了三个任务）。去重键规范化：scheme://host/path
    // 去签名 query/fragment（签名参数每轮变化，全串比对拦不住）。同键任务
    // 进行中/排队/暂停/已完成 → 返回既有任务不新建；失败/取消允许重建。
    const dedupeKey: string = DownloadEngine.normalizedUrlKey(url);
    // r711：清单正文指纹——同一份 HLS 清单的 master/qc 变体 URL path 不同、
    // r580 的 URL 键挡不住；正文指纹相同即同一视频，补齐这层去重。
    const dedupeFp: string = DownloadEngine.playlistFingerprint(playlistText);
    if (dedupeKey.length > 0 || dedupeFp.length > 0) {
      for (const existing of this.tasks.values()) {
        if (existing.status === TaskStatus.FAILED ||
          existing.status === TaskStatus.CANCELED) {
          continue;
        }
        // r711：同址 URL（r580）或同清单正文（r711）任一命中即判重复。
        // 清单指纹只在两边都拿到正文时才比，避免空串互相撞。
        const sameUrl: boolean = dedupeKey.length > 0 &&
          DownloadEngine.normalizedUrlKey(existing.url) === dedupeKey;
        const sameList: boolean = dedupeFp.length > 0 &&
          DownloadEngine.playlistFingerprint(existing.playlistText) === dedupeFp;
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
    // 非 HLS：先探测大小、Range 支持与版本标识，再切分段
    // r340：FTP 例外——探测是 HTTP 语义（HEAD/Range），FTP 应答码（350/226）会被
    // 误读成 HTTP 状态，FTP 任务直接跳过探测：totalSize 留 -1、segments 留空，
    // 下载时走 Aria2 的 FTP 客户端（runOnce 的 aria2 尝试已放开到 ftp://）。
    if (isMpd) {
      logInfo('DASH 任务跳过 HTTP 探测，下载时解析 MPD');
    } else if (!isM3u8 && url.toLowerCase().startsWith('ftp://')) {
      logInfo('FTP 任务跳过 HTTP 探测');
    } else if (!isM3u8) {
      try {
        const probe = await HttpClient.probe(url,
          HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, task.url));
        if ((probe.contentType ?? '').toLowerCase().includes('text/html')) {
          // r432：探测确认是网页（按响应 Content-Type 判，不看地址后缀）——网页不是文件，
          // 不能把 HTML 当文件下：先嗅探页面里的媒体换成下载目标；一个都没有就直接判
          // 失败（原因见 ERR_PAGE_NO_MEDIA），不进下载、也不进自动重试。
          const swapped: boolean = await this.resolveWebPageTask(task, url);
          if (!swapped) {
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
          if (probe.acceptRanges && probe.totalSize > DownloadEngine.segmentSize()) {
            task.segments = DownloadEngine.splitSegments(probe.totalSize);
          }
        }
      } catch (e) {
        logWarn(`探测失败，按单次拉取处理: ${(e as Error).message}`);
        task.totalSize = -1;
      }
    }
    await this.store.insertTask(task);
    // Phase 1 新字段落库自检（只打长度/计数，不打头内容防泄 cookie）
    logInfo(`任务已建: rawHeaders=${task.rawHeadersJson.length}B mirror=${task.mirrorUrlsJson} priority=${task.priority} cleanFp=${task.cleanFingerprint.length > 0 ? '有' : '待清单解析'}`);
    if (task.segments.length > 0) {
      await this.store.saveSegments(task.id, task.segments);
    }
    this.tasks.set(task.id, task);
    // 建完立即通知列表页，任务马上可见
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
  private async resolveWebPageTask(task: DownloadTaskInfo, pageUrl: string): Promise<boolean> {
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
      return false;
    }
    const candidates: string[] = DownloadEngine.extractPageMediaUrls(html, pageUrl);
    if (candidates.length === 0) {
      logWarn(`网页里未找到可下载的媒体（.mp4/.m3u8）: ${maskUrlPassword(pageUrl).substring(0, 120)}`);
      return false;
    }
    let chosen: string = '';
    let chosenIsHls: boolean = false;
    for (const cand of candidates) {
      if (!DownloadEngine.isHlsMediaUrl(cand)) {
        chosen = cand;
        chosenIsHls = false;
        break;
      }
    }
    if (chosen.length === 0) {
      chosen = candidates[0];
      chosenIsHls = true;
    }
    logInfo(`网页嗅探到媒体，替换下载目标: ${maskUrlPassword(pageUrl).substring(0, 100)} -> ${maskUrlPassword(chosen).substring(0, 100)}`);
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
    return true;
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
    if (actual > expected) {
      logWarn(`${route}大小大于声明（应为 ${expected}，实际 ${actual}），内容大小不稳定，按已完成接受: ${task.fileName}`);
      return true;
    }
    let fresh: number = -1;
    try {
      const probe = await HttpClient.probe(task.url,
        HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, task.url));
      fresh = probe.totalSize;
    } catch (e) {
      fresh = -1;
    }
    if (fresh > 0 && fresh !== expected) {
      logWarn(`${route}大小不符（应为 ${expected}，实际 ${actual}），复探声明大小已变为 ${fresh}，内容大小不稳定，按已完成接受: ${task.fileName}`);
      return true;
    }
    return false;
  }

  // ---------------- 排队（任务级并发上限） ----------------

  private async acquireSlot(task: DownloadTaskInfo): Promise<boolean> {
    const limit: number = Math.max(1, SettingsStore.getInstance().maxParallelTasks);
    while (this.activeCount >= limit) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        return false;
      }
      if (task.status !== TaskStatus.QUEUED) {
        task.status = TaskStatus.QUEUED;
        await this.persistTask(task);
        this.emitStatus(task);
      }
      await new Promise<void>((resolve: () => void) => {
        this.waiters.push(resolve);
      });
    }
    if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      return false;
    }
    this.activeCount++;
    return true;
  }

  private releaseSlot(): void {
    if (this.activeCount > 0) {
      this.activeCount--;
    }
    const next: (() => void) | undefined = this.waiters.shift();
    if (next) {
      next();
    }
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
  /** r580：去重键——scheme://host/path（host 小写，去 query/fragment 签名） */
  private static normalizedUrlKey(url: string): string {
    const noFrag: string = url.split('#')[0];
    const noQuery: string = noFrag.split('?')[0];
    const schemeEnd: number = noQuery.indexOf('://');
    if (schemeEnd < 0) {
      return '';
    }
    const rest: string = noQuery.substring(schemeEnd + 3);
    const slash: number = rest.indexOf('/');
    if (slash < 0) {
      return noQuery.toLowerCase();
    }
    return `${noQuery.substring(0, schemeEnd).toLowerCase()}://` +
      `${rest.substring(0, slash).toLowerCase()}${rest.substring(slash)}`;
  }

  /**
   * r711：清单正文指纹——同一份 HLS 清单的多个变体 URL（master / qc/ 子目录）
   * path 不同，r580 的 URL 键挡不住，但正文相同即同一个流（真机连点抓取导致
   * 同一视频建了两个任务、一个完成一个还在下、两条通知并存的根因）。
   * 取「非 # 开头的行」（分片路径）拼指纹，去 query 签名（每次签发会变）；
   * 多画质各有独立清单、正文不同，绝不会误伤用户主动选的两个画质。
   * 非 HLS / 清单正文没拿到 → 返回空串，退回 r580 的 URL 键判定。
   */
  private static playlistFingerprint(playlistText: string | undefined): string {
    const text: string = (playlistText ?? '').trim();
    if (!text.startsWith('#EXTM3U')) {
      return '';
    }
    const lines: string[] = text.split('\n');
    let sig: string = '';
    let count: number = 0;
    for (const raw of lines) {
      const line: string = raw.trim();
      if (line.length === 0 || line.startsWith('#')) {
        continue;
      }
      const q: number = line.indexOf('?');
      sig += `${q > 0 ? line.substring(0, q) : line}|`;
      count++;
      if (count >= 40) {
        break;
      }
    }
    return count > 0 ? `${count}:${sig}` : '';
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
    if (this.running.has(taskId)) {
      // r392：暂停还在收尾（worker 未退出）时点继续——记下意图，worker 在
      // finally 真正退出后重新拉起，不让这次点击白点（见 finally 的处理）
      if (task.status === TaskStatus.PAUSED && this.pauseFlags.has(taskId)) {
        this.resumeRequested.add(taskId);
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
    // Phase 4：登记活跃优先级（配额桶判定用），退出时 finally 摘除
    SpeedLimiter.getInstance().setTaskPriority(task.id, task.priority, true);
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
        await this.persistTask(task);
        this.emitStatus(task);
        this.refreshBackgroundState();
        DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
        promptAction.showToast({ message: `存储空间不足，已停止下载：${task.fileName}` });
        logWarn(`防爆盘拦截: ${task.fileName} - ${spaceReason}`);
        return;
      }
      task.status = TaskStatus.DOWNLOADING;
      task.errorMessage = '';
      await this.persistTask(task);
      this.emitStatus(task);
      this.refreshBackgroundState();
      await this.runTaskWithRecovery(task);
      if (this.pauseFlags.has(taskId) &&
        (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.PAUSED)) {
        // 暂停收尾。r392：pauseTask 已在点击时即时置 PAUSED（不等 worker 排空
        // 在途分片），到这里状态可能是 PAUSED——对账照旧走：暂停时文件还没
        // 下完才算暂停；单次下载在暂停前已拉完的，仍算完成。onTaskPaused
        // 幂等，与即时置位重复执行无副作用（“已暂停”日志只在这里打）。
        // 取消中的任务状态是 CANCELED，不进此分支（保持原有行为）。
        const finished: boolean = task.totalSize > 0 && task.downloadedSize >= task.totalSize;
        if (finished) {
          await this.onTaskCompleted(task);
        } else {
          await this.onTaskPaused(task);
        }
      } else if (task.status === TaskStatus.DOWNLOADING && !this.cancelFlags.has(taskId)) {
        await this.onTaskCompleted(task);
      }
    } catch (e) {
      if (task.status === TaskStatus.DOWNLOADING) {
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
        this.releaseSlot();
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
          await this.store.resetSegments(task.id, []).catch(() => {
            // 忽略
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

  private async tryAria2DirectVideo(task: DownloadTaskInfo): Promise<boolean> {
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
    const runKey: string = `${task.id}#${this.directRunCounter}`;
    this.directRunKeys.set(task.id, runKey);
    // r631：Aria2 直链下到临时子目录（.aria2 伴随文件随之隔离），校验
    // 通过才 moveTo 成品路径对外暴露；历史半成品在成品路径的先迁入
    // 临时目录（含 .aria2 控制文件）保续传。
    const ariaTmp: string = `${TempDirs.taskTempDir(task)}/direct.tmp`;
    try {
      if (!fs.accessSync(ariaTmp) && fs.accessSync(task.filePath)) {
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
    let aria2Ok: boolean = task.totalSize > 0 && resumeBaseline === task.totalSize;
    if (aria2Ok) {
      logInfo(`Aria2 半成品已达总大小，跳过下载直接收尾: ${task.fileName}`);
    }
    for (const cand of aria2Ok ? [] : candidates) {
      // r340：日志脱敏——FTP 地址里嵌着密码，先过 maskUrlPassword 再截断打印
      logInfo(`Aria2 下载开始: ${maskUrlPassword(cand).substring(0, 100)} -> ${ariaTmp}`);
      try {
        // r253：进度实时化——native 约每 200ms 报一次已下载/总字节（绝对值，
        // 续传时含已落盘部分），这里直接对齐到 task.downloadedSize 再走现有
        // 500ms 节流发给列表；下载完成仍以收尾的 stat 大小为准。
        await bridge.download(cand, ariaTmp, headers, undefined,
          (completed: number, total: number): void => {
            // r639：续传确认前 aria2 可能先报 0/低值，不回退已落盘进度
            task.downloadedSize = Math.max(completed, resumeBaseline);
            if (total > 0 && task.totalSize <= 0) {
              task.totalSize = total;
            }
            this.emitProgress(task, false);
          }, runKey,
          (waiting: boolean): void => {
            // r473：等会话期间卡面显示「等待中」（见 setSessionWaiting）
            this.setSessionWaiting(task, waiting);
          },
          // r491 单任务限速 + Phase 4 优先级配额（见 effectiveAria2LimitKBps）：
          // 在途会话改不了速，配额在每次 aria2 启动时按当时活跃集计算下发。
          this.effectiveAria2LimitKBps(task), undefined, undefined, true);
        aria2Ok = true;
        break;
      } catch (e) {
        // r465：被取消键掐断（暂停/取消/删除）不是失败——不删半成品文件
        // （续传要用）、不再试下一个候选、也不落回原有流程；直接报“已处理”，
        // 由 startTask 的尾巴按暂停/取消的既有对账收尾（暂停走 onTaskPaused、
        // 取消保持 CANCELED、删除不复活）。
        if (bridge.isAria2Cancelled(e as Error)) {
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
        logWarn(`Aria2 下载失败: ${(e as Error).message}`);
        // r639：候选失败绝不删已有半成品——flbk 候选在恢复轮失败曾把
        // 88MB 半成品连控制文件一起删掉，下一候选从 0 重下。保留半成品
        // 给下一候选/下一轮 continue 续；只有空文件才清。
        let partialBytes: number = 0;
        try {
          if (fs.accessSync(ariaTmp)) {
            partialBytes = fs.statSync(ariaTmp).size;
          }
        } catch (err) {
          partialBytes = 0;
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
    if (task.totalSize > 0 && size !== task.totalSize) {
      // r432：大小不符先判是不是动态内容（同一地址每次返回大小都变）——是就接受
      // 已下完的文件；不是（复探大小没变、真截断）才按原行为删文件、落回原有流程。
      const acceptDynamic: boolean = await this.acceptUnstableSize(task, size, 'Aria2 下载');
      if (!acceptDynamic) {
        logWarn(`Aria2 下载文件大小不符（应为 ${task.totalSize}，实际 ${size}），落回原有流程`);
        try {
          fs.unlinkSync(ariaTmp);
        } catch (e) {
          // 忽略
        }
        return false;
      }
      task.totalSize = size;
    }
    // 成功：校验通过才落位成品路径（r631），清 .aria2 伴随与分段记录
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
      await this.store.resetSegments(task.id, []).catch(() => {
        // 忽略
      });
    }
    await this.persistTask(task);
    this.emitProgress(task, true);
    logInfo(`Aria2 下载完成: ${task.filePath}（${size} B）`);
    return true;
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
    const mirrors: string[] = DownloadEngine.parseMirrorUrls(task);
    if (mirrors.length > 0 && !task.url.toLowerCase().startsWith('ftp://')) {
      if (await this.runMirrorSegmented(task, mirrors)) {
        this.metric('route_selected', task, 'mirror');
        return;
      }
    }
    // r247：直链视频文件先试 Aria2（实测能过 CDN）；失败落回原有流程。
    // r340：aria2 尝试已放开到全部 http/https/ftp 任务（函数内按协议把关），位置不变。
    if (await this.tryAria2DirectVideo(task)) {
      this.metric('route_selected', task, 'aria2');
      return;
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
    const req: http.HttpRequest | undefined = this.activeStreamRequests.get(taskId);
    if (!req) {
      return;
    }
    this.activeStreamRequests.delete(taskId);
    try { req.off('dataReceive'); } catch (e) { /* 忽略 */ }
    try { req.off('dataEnd'); } catch (e) { /* 忽略 */ }
    try { req.off('dataReceiveProgress'); } catch (e) { /* 忽略 */ }
    try { req.off('headersReceive'); } catch (e) { /* 忽略 */ }
    try { req.destroy(); } catch (e) { /* 忽略 */ }
    logInfo(`流式下载秒断: ${why} 触发，任务 ${taskId} 在途请求已 destroy`);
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
    if (this.running.has(taskId)) {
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
          if (t.priority !== 1 && this.running.has(t.id)) {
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
  private async runMirrorSegmented(task: DownloadTaskInfo, mirrors: string[]): Promise<boolean> {
    const sources: string[] = [task.url, ...mirrors];
    let total: number = task.totalSize;
    let rangeOk: boolean = task.segments.length > 0;
    if (total <= 0 || !rangeOk) {
      for (const src of sources) {
        try {
          const probe = await HttpClient.probe(src,
            HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, src));
          if (probe.totalSize > 0 && probe.acceptRanges) {
            total = probe.totalSize;
            rangeOk = true;
            if (src === task.url) {
              task.etag = probe.etag;
              task.lastModified = probe.lastModified;
            }
            break;
          }
          if (probe.totalSize > 0 && total <= 0) {
            total = probe.totalSize;
          }
        } catch (e) {
          logWarn(`多镜像探测失败 ${hostOf(src)}: ${(e as Error).message}`);
        }
      }
    }
    if (total <= 0 || !rangeOk) {
      logWarn(`多镜像不可用（大小未知或不支持 Range），落回单源路: ${task.fileName}`);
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
        await this.store.resetSegments(task.id, segs).catch(() => {});
      }
    }
    await this.persistTask(task);
    logInfo(`多镜像下载: ${task.fileName} 共 ${sources.length} 源（${sources.map((u: string): string => hostOf(u)).join('/')}）` +
      `，${task.segments.length} 分段轮询，并发封顶 4`);
    await this.runSegmented(task, new MirrorScheduler(sources));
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
    if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.COMPLETED ||
      task.status === TaskStatus.CANCELED) {
      return false;
    }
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
    logInfo(`已设定时开始: ${task.fileName} → ${new Date(atMs).toLocaleString()}`);
    return true;
  }

  /** r491：取消定时开始（任务保持已暂停，用户可手动开始） */
  async clearTaskSchedule(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task || task.scheduledAt <= 0) {
      return;
    }
    task.scheduledAt = 0;
    await this.persistTask(task);
    this.emitStatus(task);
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
    const due: DownloadTaskInfo[] = [];
    this.tasks.forEach((task: DownloadTaskInfo) => {
      if (task.scheduledAt > 0 && task.scheduledAt <= now && task.status === TaskStatus.PAUSED) {
        due.push(task);
      }
    });
    const run: () => Promise<void> = async (): Promise<void> => {
      try {
        for (const task of due) {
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
          try {
            fs.renameSync(task.filePath, dest);
            if (dest !== task.filePath) {
              task.filePath = dest;
              await this.persistTask(task);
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

  /** 取消一个任务（删文件） */
  async cancelTask(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    // r392：取消作废“收尾后继续”意图，任务不能被 finally 重新拉起
    this.resumeRequested.delete(taskId);
    this.clearAutoRetry(taskId); // r629
    this.cancelFlags.add(taskId);
    this.pauseFlags.add(taskId);
    // r717：置任务对象标志，流式下载 dataReceive 回调下一块即读到并停流（毫秒级）
    task.isCanceled = true;
    task.isPaused = true;
    // r584：同暂停口径，当场秒断在途流式请求
    this.killActiveStreamRequest(taskId, '取消');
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
    try {
      fs.unlinkSync(task.filePath);
    } catch (e) {
      // 文件不存在就忽略
    }
    // r631：取消清临时；worker 还在跑时等 startTask finally 停稳再清
    if (!this.running.has(taskId)) {
      TempDirs.cleanupTaskTemp(task, '用户取消');
    }
  }

  /** 删除一个任务（连同文件和数据库记录） */
  async deleteTask(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      // r640：内存无此任务（已删/仅 DB 残留）也不能只返回——删 DB 记录
      // 并按 id 物理清临时子目录，防几百 MB 半成品成僵尸占沙箱。
      if (this.store) {
        await this.store.deleteTask(taskId);
      }
      TempDirs.cleanupTaskTempById(taskId, '删除任务（无内存对象）');
      return;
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
      HlsDownloader.getInstance().cancel(taskId);
    DashDownloader.cancel(taskId);
      // r465：直链任务同步掐断在途的 Aria2 下载，别让它对着已删文件白下
      this.cancelDirectAria2Run(taskId);
      this.wakeWaiters();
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
      await this.store.deleteTask(taskId);
    }
    // 删磁盘文件：本体 + 公共目录里的导出副本一起删。
    // 默认下载位置是沙箱（文件管理器看不到），用户点过“导出”后公共目录里会多一份同名副本；
    // 以前只删本体，导出的副本就留在文件管理器里，看起来像“删了文件还在”。
    // r634：正本在 App 私有沙箱（或公共目录），直接按路径删即可。相册那份由
    // deleteGalleryCopies 走 MediaAssetChangeRequest.deleteAssets 单独从媒体库删除。
    DownloadEngine.deleteFileIfExists(task.filePath);
    const pubDir: string = PublicDownloadDir.resolveDir();
    if (pubDir.length > 0) {
      const pubPath: string = `${pubDir}/${task.fileName}`;
      if (pubPath !== task.filePath) {
        DownloadEngine.deleteFileIfExists(pubPath);
      }
      // 导出时优先导转好的 MP4：原文件是 .ts 这类时，公共目录里留的是同名 .mp4，也一起清掉。
      const dot: number = task.fileName.lastIndexOf('.');
      if (dot > 0) {
        const mp4Name: string = task.fileName.substring(0, dot) + '.mp4';
        if (mp4Name !== task.fileName) {
          const pubMp4: string = `${pubDir}/${mp4Name}`;
          if (pubMp4 !== task.filePath) {
            DownloadEngine.deleteFileIfExists(pubMp4);
          }
        }
      }
    }
    // r631：删除清临时子目录+历史残留；worker 在跑时 finally 停稳再清
    if (!wasRunning) {
      TempDirs.cleanupTaskTemp(task, '删除任务');
    }
    this.emitRemoved(taskId);
    this.refreshBackgroundState();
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
    // r432：“网页无媒体”的任务重试也还是同一个网页，直接拦下（要在清 errorMessage 之前判）
    if (this.pageNoMediaTasks.has(taskId) || task.errorMessage === ERR_PAGE_NO_MEDIA) {
      logWarn(`网页无媒体的任务不重试: ${task.fileName}`);
      return;
    }
    if (resetCount) {
      task.failCount = 0;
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
    if (!task || !this.context) {
      return false;
    }
    const safeDir: string = sanitizeFileName(newDirName);
    const dir: string = `${this.context.filesDir}/${safeDir}`;
    try {
      fs.mkdirSync(dir);
    } catch (e) {
      // 已存在
    }
    const newPath: string = `${dir}/${task.fileName}`;
    try {
      if (fs.accessSync(task.filePath)) {
        fs.renameSync(task.filePath, newPath);
      }
    } catch (e) {
      logWarn(`移动文件失败: ${(e as Error).message}`);
      return false;
    }
    task.filePath = newPath;
    await this.persistTask(task);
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
    let exists: boolean = false;
    try {
      exists = fs.accessSync(exportedPath);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      return;
    }
    const original: string = task.filePath;
    const exportedName: string = exportedPath.substring(exportedPath.lastIndexOf('/') + 1);
    task.filePath = exportedPath;
    if (exportedName.length > 0) {
      task.fileName = exportedName;
    }
    if (original.length > 0 && original !== exportedPath && this.context) {
      try {
        const filesDir: string = this.context.filesDir ?? '';
        const origName: string = original.substring(original.lastIndexOf('/') + 1);
        if (filesDir.length > 0 && original.startsWith(filesDir) && origName === exportedName) {
          fs.unlinkSync(original);
        }
      } catch (e) {
        // 删不掉就留着，不阻塞
      }
    }
    await this.persistTask(task);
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
    for (const task of all) {
      if (task.createdAt >= cutoff) {
        continue;
      }
      if (settings.deleteOnlyFinished && task.status !== TaskStatus.COMPLETED) {
        continue;
      }
      if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.QUEUED) {
        continue;
      }
      await this.deleteTask(task.id);
      removed++;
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
    task.sessionWaiting = false; task.parkedWaiting = false; task.audioStage = ''; task.recoveryText = ''; // r473/r626：收尾清阶段标记
    task.status = TaskStatus.PAUSED;
    task.speed = 0;
    task.errorMessage = '';
    await this.persistTask(task);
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

  private async onTaskCompleted(task: DownloadTaskInfo): Promise<void> {
    task.sessionWaiting = false; task.parkedWaiting = false; task.audioStage = ''; task.recoveryText = ''; // r473/r626：收尾清阶段标记
    // r606：落盘极小视频兜底——埋点/统计端点（如 youtube.com/measurement/follow_on）
    // 只回几十字节，却因无后缀混进抓取候选被当视频下载完成、登记相册，污染相册。
    // 视频扩展名文件 <1KB 不可能含有效 moov/mdat 盒，判为无效：删文件、判失败、
    // 不登记相册、也不把该 URL 标记成功。字幕/图片等小文件不受影响（只看视频后缀）。
    try {
      const landedSize: number = fs.statSync(task.filePath).size;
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
          // dump 失败不影响判失败收尾
        }
        logWarn(`下载结果过小(${landedSize}B)，疑似埋点/无效端点，判为失败且不登记相册: ${task.fileName}`);
        try {
          fs.unlinkSync(task.filePath);
        } catch (e) {
          // 删除失败不影响判失败收尾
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
      // statSync 抛错=文件不在，交回正常完成流程，不阻断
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
    this.emitStatus(task);
    this.emitProgress(task, true);
    DownloadNotifier.getInstance().notifyComplete(task.id, task.fileName).catch(() => {
      // 忽略
    });
    logInfo(`下载完成: ${task.fileName}`);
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
      if (!isAudioTask && this.context && task.fileName.toLowerCase().endsWith('.mp4')) {
        // r634：登记相册（相册那份可见可播），随后把公共下载目录里的 mp4 正本搬回
        // App 私有沙箱——新下载与存量走同一条去重路径。这样系统文件管理里只剩
        // 相册一份，软件内从沙箱正本播放/导出/删除，链路稳定。
        await MediaHelper.registerVideoInGallery(
          this.context as common.UIAbilityContext, task.filePath, task.fileName);
        await this.collapseVideoToSandbox(task);
      }
    } catch (e) {
      logWarn(`相册登记/去重失败: ${(e as Error).message}`);
    }
    // r631：成品校验/合并/转码/入库全完成后清本任务临时子目录+历史残留；
    // 图片的 WebP→JPEG 转换在状态监听里异步跑，image 子目录等它 finally 自清防竞态
    TempDirs.cleanupTaskTemp(task, '下载完成',
      TempDirs.kindOf(task) === 'image' ? 'image' : '');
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
  private async collapseVideoToSandbox(task: DownloadTaskInfo): Promise<void> {
    if (!this.context) {
      return;
    }
    if (task.status !== TaskStatus.COMPLETED) {
      return;
    }
    if (!task.fileName.toLowerCase().endsWith('.mp4')) {
      return;
    }
    const src: string = task.filePath;
    const pubDir: string = PublicDownloadDir.resolveDir();
    const inPublic: boolean = (pubDir.length > 0 && src.startsWith(pubDir + '/')) ||
      src.includes('/Download/com.example.onedm.lite/');
    if (!inPublic) {
      // 已在沙箱 / 别处：无需搬（存量孤儿公共副本由 dedupeLegacyGalleryVideos 对账清理）
      return;
    }
    // r620：手机公共目录是 DOWNLOAD 选择器临时授权，单次/短时有效。下载时取的授权
    // 到收尾/重启对账时多半已过期，直接 fs.copy/unlink 公共正本会失败——旧代码删
    // 失败只记日志且任务已切沙箱，公共孤儿从此永不重试、双份残留。搬移前先新取
    // 一次目录授权（DOWNLOAD 模式无弹窗），失败也继续尝试原路径。
    try {
      await PublicDownloadDir.ensurePublicDirPath(this.context as common.UIAbilityContext);
    } catch (e) {
      logWarn(`去重前刷新公共目录授权失败，继续尝试: ${(e as Error).message}`);
    }
    // 相册里必须有这一份，才敢删公共正本
    if (!MediaHelper.hasGalleryCopy(src)) {
      logWarn(`相册无对应副本，保留公共正本不搬移: ${task.fileName}`);
      return;
    }
    let exists: boolean = false;
    try {
      exists = fs.accessSync(src);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      return;
    }
    const sandboxDir: string = MediaHelper.sandboxDownloadDir(this.context);
    let dest: string = `${sandboxDir}/${task.fileName}`;
    try {
      const srcSize: number = fs.statSync(src).size;
      let destOk: boolean = false;
      try {
        destOk = fs.accessSync(dest) && fs.statSync(dest).size === srcSize;
      } catch (e) {
        destOk = false;
      }
      if (!destOk) {
        // 目标被同名文件占用（大小不同）或不存在：换唯一名，绝不覆盖已有文件
        const dot: number = task.fileName.lastIndexOf('.');
        const base: string = dot > 0 ? task.fileName.substring(0, dot) : task.fileName;
        const ext: string = dot > 0 ? task.fileName.substring(dot) : '';
        let n: number = 1;
        while (n <= 999) {
          const candidate: string = `${sandboxDir}/${base} (${n})${ext}`;
          let taken: boolean = false;
          try {
            taken = fs.accessSync(candidate);
          } catch (e) {
            taken = false;
          }
          if (!taken) {
            dest = candidate;
            break;
          }
          n++;
        }
        // r636：公共→沙箱拷贝前防爆盘，不足保留公共正本不强写。
        const collapseSpaceReason: string =
          this.checkFreeSpaceForWrite(sandboxDir, srcSize, '视频正本搬回沙箱');
        if (collapseSpaceReason.length > 0) {
          logWarn(`正本搬移拦截，保留公共副本: ${collapseSpaceReason}`);
          return;
        }
        fs.copyFileSync(src, dest);
        if (fs.statSync(dest).size !== srcSize) {
          try {
            fs.unlinkSync(dest);
          } catch (e) {
            // 忽略
          }
          logWarn(`正本搬移大小不一致，保留公共副本: ${task.fileName}`);
          return;
        }
      }
    } catch (e) {
      logWarn(`正本搬移失败，保留原状: ${(e as Error).message}`);
      return;
    }
    // 映射键跟着切换，删任务时仍能同步删相册副本；落库失败则整体回滚
    MediaHelper.remapGalleryCopy(src, dest);
    const oldPath: string = task.filePath;
    const oldName: string = task.fileName;
    task.filePath = dest;
    task.fileName = dest.substring(dest.lastIndexOf('/') + 1);
    try {
      await this.persistTask(task);
    } catch (e) {
      MediaHelper.remapGalleryCopy(dest, src);
      task.filePath = oldPath;
      task.fileName = oldName;
      logWarn(`正本搬移落库失败，保留原状: ${(e as Error).message}`);
      return;
    }
    this.emitStatus(task);
    this.emitProgress(task, true);
    try {
      fs.unlinkSync(src);
      logInfo(`视频去重完成: ${src} -> ${dest}（公共副本已删，相册那份保留）`);
    } catch (e) {
      // r620：删公共副本失败必须回滚任务指向公共正本，否则任务切沙箱后存量对账
      // 再也看不到这份孤儿。回滚后下次启动/回前台对账会重试（沙箱副本已就位，
      // 重试只剩删公共那一步）。软件内播放仍走公共正本，不受影响。
      MediaHelper.remapGalleryCopy(dest, src);
      task.filePath = oldPath;
      task.fileName = oldName;
      try {
        await this.persistTask(task);
      } catch (e2) {
        logWarn(`删公共副本失败且回滚落库失败: ${(e2 as Error).message}`);
      }
      this.emitStatus(task);
      logWarn(`删公共副本失败，已回滚任务指向待下次对账重试: ${(e as Error).message}`);
    }
  }

  /**
   * r634：存量去重——老版本把视频正本放公共下载目录、又登记了相册，系统文件管理里
   * 出现「图库一份 + Download 一份」两个一样的视频。首帧后公共目录就绪时由
   * EntryAbility 调用，逐个走 collapseVideoToSandbox（与新建共用、幂等、失败保留原状）。
   */
  async dedupeLegacyGalleryVideos(): Promise<void> {
    // r636：存量去重搬移同属后处理，计入保活判据防搬移中途释放常驻。
    this.postProcessInFlight.add('__dedupe_legacy__');
    this.refreshBackgroundState();
    try {
      const tasks: DownloadTaskInfo[] = Array.from(this.tasks.values());
      for (const task of tasks) {
        await this.collapseVideoToSandbox(task);
        await this.cleanPublicOrphanCopy(task);
      }
    } finally {
      this.postProcessInFlight.delete('__dedupe_legacy__');
      this.refreshBackgroundState();
    }
  }

  /**
   * r620：存量孤儿对账——旧版删公共副本失败时任务已切沙箱，公共目录留下一份
   * 无人跟踪的同名文件（图库里与相册资产成对出现）。任务已完成 mp4、正本在
   * 沙箱、相册映射存在、公共目录同名文件大小与沙箱正本一致，四者齐备才删
   * 公共孤儿；大小不一致绝不删（可能是用户自己的同名文件）。
   */
  private async cleanPublicOrphanCopy(task: DownloadTaskInfo): Promise<void> {
    if (!this.context || task.status !== TaskStatus.COMPLETED) {
      return;
    }
    if (!task.fileName.toLowerCase().endsWith('.mp4')) {
      return;
    }
    const sandboxDir: string = MediaHelper.sandboxDownloadDir(this.context);
    if (!task.filePath.startsWith(sandboxDir + '/')) {
      return;
    }
    if (!MediaHelper.hasGalleryCopy(task.filePath)) {
      return;
    }
    let pubDir: string = PublicDownloadDir.resolveDir();
    if (pubDir.length === 0 || !pubDir.includes('/Download/')) {
      pubDir = '/storage/Users/currentUser/Download/com.example.onedm.lite';
    }
    // 正本名可能带去重后缀「 (1)」，公共孤儿是原名，两个候选都查
    const orphanNames: string[] = [task.fileName];
    const suffixMatch: RegExpExecArray | null = /^(.*) \(\d+\)(\.mp4)$/i.exec(task.fileName);
    if (suffixMatch) {
      orphanNames.push(`${suffixMatch[1]}${suffixMatch[2]}`);
    }
    let orphan: string = '';
    for (const name of orphanNames) {
      const candidate: string = `${pubDir}/${name}`;
      try {
        if (fs.accessSync(candidate)) {
          orphan = candidate;
          break;
        }
      } catch (e) {
        // 继续查下一个候选
      }
    }
    if (orphan.length === 0) {
      return;
    }
    try {
      if (!fs.accessSync(orphan) || !fs.accessSync(task.filePath)) {
        return;
      }
      if (fs.statSync(orphan).size !== fs.statSync(task.filePath).size) {
        logWarn(`公共目录同名文件大小与正本不一致，保留不删: ${task.fileName}`);
        return;
      }
    } catch (e) {
      return;
    }
    try {
      await PublicDownloadDir.ensurePublicDirPath(this.context as common.UIAbilityContext);
    } catch (e) {
      logWarn(`孤儿清理前刷新公共目录授权失败，继续尝试: ${(e as Error).message}`);
    }
    try {
      fs.unlinkSync(orphan);
      logInfo(`存量公共孤儿副本已清理: ${orphan}（正本在沙箱，相册那份保留）`);
    } catch (e) {
      logWarn(`存量公共孤儿副本清理失败，下次对账重试: ${(e as Error).message}`);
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
    return new Promise<void>((resolve: (v: void) => void): void => {
      let settled: boolean = false;
      const finish: () => void = (): void => {
        if (!settled) {
          settled = true;
          resolve();
        }
      };
      const timer: number = setTimeout((): void => {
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
      this.mergeYoutubeAudio(task).then((): void => {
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
  private async mergeYoutubeAudio(task: DownloadTaskInfo): Promise<void> {
    if (task.audioUrl.length === 0 || task.isM3u8) {
      return;
    }
    if (!task.fileName.toLowerCase().endsWith('.mp4')) {
      return;
    }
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
      await bridge.download(task.audioUrl, audioPath, headers, undefined,
        (completed: number, total: number): void => {
          logInfo(`音视频合并：音频进度 ${completed}/${total}`);
        }, audioCancelKey, undefined, undefined, true);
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
      // 合并产物替换原文件：保持 task.filePath 不变，后续链路无感
      fs.unlinkSync(task.filePath);
      TempDirs.moveTo(outPath, task.filePath);
      try {
        task.totalSize = fs.statSync(task.filePath).size;
        task.downloadedSize = task.totalSize;
      } catch (e) {
        // stat 失败不影响成品
      }
      task.audioUrl = ''; // 合并完成，清掉避免重复合并（如重试）
      await this.persistTask(task);
      this.emitProgress(task, true);
      logInfo(`音视频合并完成，成品有声: ${task.fileName}（${task.totalSize} B）`);
      cleanTemp();
    } catch (e) {
      cleanTemp();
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
    if (!SettingsStore.getInstance().autoMoveOnComplete) {
      return;
    }
    // r634：mp4 会登记进系统相册（相册已有一份可见副本）。若再把正本移到公共下载
    // 目录，系统文件管理里就会出现「图库一份 + Download 一份」两个一样的视频。
    // 视频正本改留 App 私有沙箱：软件内播放/导出/删除都走这条已有链路、稳定可靠，
    // 系统文件管理也扫不到沙箱。非视频文件（文档/压缩包等）不受影响，照常自动移动。
    if (task.fileName.toLowerCase().endsWith('.mp4')) {
      return;
    }
    if (!this.tasks.has(task.id)) {
      return;
    }
    let publicDir: string = PublicDownloadDir.resolveDir();
    if (publicDir.length === 0) {
      if (!this.context) {
        return;
      }
      // init 时传进来的是 EntryAbility 的 UIAbilityContext（见 EntryAbility:79），这里只是声明类型是基类 Context
      publicDir = await PublicDownloadDir.ensurePublicDirPath(this.context as common.UIAbilityContext);
      if (publicDir.length === 0) {
        return;
      }
    }
    if (task.filePath.startsWith(publicDir + '/')) {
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
    const dest: string = `${publicDir}/${task.fileName}`;
    // r636：沙箱→公共目录拷贝前防爆盘，不足留沙箱不强写。
    let moveSize: number = 0;
    try {
      moveSize = fs.statSync(task.filePath).size;
    } catch (e) {
      moveSize = 0;
    }
    const moveSpaceReason: string =
      this.checkFreeSpaceForWrite(publicDir, moveSize, '移动到公共目录');
    if (moveSpaceReason.length > 0) {
      logWarn(`自动移动拦截（已留沙箱，可清理后手动导出）: ${moveSpaceReason}`);
      return;
    }
    try {
      fs.copyFileSync(task.filePath, dest);
    } catch (e) {
      logWarn(`自动移动失败（已留沙箱，可手动导出）: ${(e as Error).message}`);
      return;
    }
    const original: string = task.filePath;
    task.filePath = dest;
    try {
      fs.unlinkSync(original);
    } catch (e) {
      // 原文件删不掉就留着，不阻塞
    }
    await this.persistTask(task);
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
    const dst: string = task.filePath.substring(0, dot) + '.mp4';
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
      await this.persistTask(task);
      this.emitStatus(task);
      try {
        fs.unlinkSync(original);
        logInfo(`自动转码完成，已删原文件: ${original}`);
      } catch (e) {
        logWarn(`自动转码完成，但删原文件失败: ${(e as Error).message}`);
      }
      promptAction.showToast({ message: '已自动转成 MP4，原文件已删除' });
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
      // 403 多半是站点限速/风控（不是链接失效）：把“该怎么办”直接写进失败原因，
      // 用户不用去猜要等多久、要不要换网络。
      task.errorMessage = error.indexOf('403') >= 0
        ? `${error}（站点限速/风控，建议等 10–30 分钟再点重试，或换 Wi-Fi/流量）`
        : error;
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
    const willAutoRetry: boolean = task.status === TaskStatus.FAILED &&
      settings.autoRetry && !noMediaTerminal &&
      (unlimited || task.failCount <= settings.retryCount);
    const http400: boolean = DownloadEngine.isHttp400(error);
    if (http400 && willAutoRetry) {
      const countLabel: string = unlimited ? '无限' : `${settings.retryCount}`;
      task.recoveryText = `正在重新拉取（第${task.failCount}/${countLabel}次）`;
      this.recoveryBaselineBytes.set(task.id, task.downloadedSize); // r630
    }
    await this.persistTask(task);
    this.emitStatus(task);
    if (http400 && willAutoRetry) {
      logInfo(`HTTP 400 恢复中，正在重新拉取: ${task.fileName}（第${task.failCount}次，${error}）`);
    } else if (http400 && task.status === TaskStatus.FAILED) {
      logWarn(`HTTP 400 重试耗尽，最终失败: ${task.fileName} - ${error}`);
    } else {
      logWarn(`下载失败: ${task.fileName} - ${error}`);
    }
    if (attribution.length > 0) {
      logWarn(attribution);
    }
    this.refreshBackgroundState();
    SpeedLimiter.getInstance().clear(task.id);
    // Phase 7 防僵尸：失败（含等待自动重试的退避期）先撤进度通知，
    // 重试真正跑起来时会重新发布；彻底失败的结果通知在下方另发。
    DownloadNotifier.getInstance().cancel(task.id).catch(() => {});
    if (task.status === TaskStatus.FAILED) {
      // 自动重试判据已在上方算好（r626，与恢复中文案同口径）；失败通知
      // 仍只在彻底失败时发（r551），还会重试的不发。
      if (willAutoRetry) {
        // r701 速度包：按失败类型分流退避——429 线性退避、403 长间隔、其余指数退避，
        // 统一叠加 ±20% 抖动防多任务雷群。详见 retryDelaySec。
        const backoff: number = DownloadEngine.retryDelaySec(task.failCount, error, settings.retryIntervalSec);
        const countLabel: string = unlimited ? '无限' : `${settings.retryCount}`;
        logInfo(`自动重试 ${task.fileName}，${backoff} 秒后（第 ${task.failCount}/${countLabel} 次，原因 ${DownloadEngine.retryReasonOf(error)}）`);
        this.scheduleAutoRetry(task.id, backoff);
        // r629：退避期也要保活——此前 refreshBackgroundState 在排定时器
        // 之前跑、只认 DOWNLOADING/QUEUED，退避期常驻任务被释放，切
        // 后台进程被冻结，12s 退避拖到回前台才触发（11:02:34→11:07:28）。
        this.refreshBackgroundState();
      } else {
        if (settings.autoRetry && !noMediaTerminal) {
          logWarn(`自动重试已达上限（${settings.retryCount} 次），停止重试: ${task.fileName}`);
        }
        DownloadNotifier.getInstance().notifyFailed(task.id, task.fileName, error).catch(() => {
          // 忽略
        });
        // r631：彻底失败清临时（还会自动重试的退避期保留，见 willAutoRetry 分支）
        TempDirs.cleanupTaskTemp(task, '彻底失败');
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
  }

  /** r629：排自动重试定时器（切网可提前叫醒，触发后清表）。 */
  private scheduleAutoRetry(taskId: string, delaySec: number): void {
    const oldTimer: number | undefined = this.retryTimers.get(taskId);
    if (oldTimer !== undefined) {
      clearTimeout(oldTimer);
    }
    const timer: number = setTimeout(() => {
      this.retryTimers.delete(taskId);
      this.runAutoRetry(taskId).catch((e: Error) => {
        logWarn(`自动重试失败: ${e.message}`);
      });
    }, delaySec * 1000);
    this.retryTimers.set(taskId, timer);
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
    if (!task || task.status !== TaskStatus.FAILED) {
      this.refreshBackgroundState();
      return;
    }
    if (task.isM3u8 && DownloadEngine.isHttp400(task.errorMessage) &&
      task.referer.length > 0 && task.referer !== task.url &&
      !this.autoRegrabInFlight.has(taskId)) {
      const body: string = await this.getStoredPlaylistText(taskId);
      const trimmed: string = body.trim();
      const usable: boolean = trimmed.startsWith('#EXTM3U') &&
        (trimmed.indexOf('#EXTINF') >= 0 || trimmed.indexOf('#EXT-X-STREAM-INF') >= 0);
      if (!usable) {
        const why: string = body.length === 0 ? '正文缺失' : '正文形状异常';
        if (CdpFetcher.isCapturingPlaylist()) {
          logInfo(`自动重试延后：已有清单捕获进行中，5 秒后再判: ${task.fileName}`);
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
    if (t && t.status === TaskStatus.FAILED) {
      await this.retryTask(taskId, false);
    } else {
      this.refreshBackgroundState();
    }
  }

  /**
   * r701 速度包：按失败类型计算任务级自动重试间隔（秒）。
   * 依据《1DM-vs-OneDM-逆向对比表》§一「重试/429/403」实证：
   *  - 429（限流）：线性退避 10s × 次数，封顶 300s（1DM 口径）。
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
      // 线性退避：10s × 次数，封顶 300s
      base = Math.min(300, 10 * n);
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
      return '429限流(线性退避)';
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
      if (!taken && t.id !== excludeTaskId && t.filePath === candidate) {
        taken = true;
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
    return candidate;
  }

  /** 按当前活动任务刷新后台常驻任务 */
  refreshBackgroundState(): void {
    if (!this.context) {
      return;
    }
    let downloadingCount: number = 0;
    this.tasks.forEach((task: DownloadTaskInfo) => {
      if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.QUEUED) {
        downloadingCount++;
      }
    });
    // r636：释放条件严格为 下载中===0 && 后处理===0（退避/Regrab 在途
    // 另算活动，见下）；任一非零都保持 DATA_TRANSFER 常驻。
    const postProcessCount: number = this.postProcessInFlight.size;
    let active: boolean = downloadingCount > 0 || postProcessCount > 0;
    // r629：退避等待/自动 Regrab 在途也算活动——释放常驻任务切后台进程
    // 被冻结，setTimeout 不触发，退避被拖到回前台（11:02:34 排 12s、
    // 11:07:28 才跑）。长退避（403 900s）可能超系统无进度回收线，仍
    // 比必冻结好；到点/终局各收尾点都会再 refresh 释放。
    if (this.retryTimers.size > 0 || this.autoRegrabInFlight.size > 0) {
      active = true;
    }
    if (active) {
      BackgroundRunner.start(this.context).catch((e: Error) => {
        logWarn(`申请后台常驻失败: ${e.message}`);
      });
    } else {
      BackgroundRunner.stop(this.context).catch((e: Error) => {
        logWarn(`释放后台常驻失败: ${e.message}`);
      });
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
      fs.truncateSync(task.filePath, 0);
    } catch (e) {
      // 文件不存在，忽略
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

  /** 多线程分段下载 */
  private async runSegmented(task: DownloadTaskInfo, scheduler?: MirrorScheduler): Promise<void> {
    const file: fs.File = fs.openSync(task.filePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
    const fd: number = file.fd;
    try {
      let nextIndex = 0;
      const pending: SegmentInfo[] = task.segments.filter((s) => s.status !== SegmentStatus.DONE);
      const workers: Promise<void>[] = [];
      const errors: WorkerError[] = [];
      const threadSetting: number = SettingsStore.getInstance().maxThreads;
      const maxThreads: number = Math.max(1, Math.min(8, threadSetting));
      // r187 M-43：高级下载方式开着时分片排队逐个下载（并发 1），不开时按 maxThreads 并行
      // Phase 4：多镜像路并发封顶 4（防多域名同时打爆连接/触发风控）
      const workerCount: number = SettingsStore.getInstance().advanceDownloadMethod ?
        1 : Math.min(scheduler ? Math.min(4, maxThreads) : maxThreads, pending.length);
      for (let w = 0; w < workerCount; w++) {
        workers.push((async () => {
          while (true) {
            if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
              return;
            }
            const seg: SegmentInfo | undefined = pending[nextIndex++];
            if (!seg) {
              return;
            }
            try {
              await this.downloadSegment(task, seg, fd, scheduler);
            } catch (e) {
              // 记下来但不立刻抛出：让其它 worker 把当前段安全写完再统一报错
              errors.push(new WorkerError(e as Error));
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
      const allDone: boolean = task.segments.every((s) => s.status === SegmentStatus.DONE);
      if (!allDone) {
        throw new Error('部分分段下载失败，请重试');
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
            throw new Error(`文件大小不符（应为 ${task.totalSize} 字节，实际 ${size} 字节），已停止并标记失败`);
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
    // HttpClient / WebView 都已校验，这里再兜一层：长度不对绝不写盘
    if (bytes.byteLength !== expected) {
      throw new Error(`${ERR_SHORT_READ}: 分段长度不符（期望 ${expected}，实际 ${bytes.byteLength}）`);
    }
    fs.writeSync(fd, bytes.buffer, { offset: from, length: bytes.byteLength });
    seg.downloaded += bytes.byteLength;
    seg.status = SegmentStatus.DONE;
    if (this.store) {
      await this.store.updateSegment(task.id, seg);
      await this.store.updateTask(task);
    }
    // 限速：本段下载完后按限额等待（全局令牌桶）
    await SpeedLimiter.getInstance().throttle(task.id, task.url, bytes.byteLength);
    this.emitProgress(task, false);
  }

  private async downloadSegment(task: DownloadTaskInfo, seg: SegmentInfo, fd: number,
    scheduler?: MirrorScheduler): Promise<void> {
    seg.status = SegmentStatus.DOWNLOADING;
    const ifRange: string = task.etag.length > 0 ? task.etag : task.lastModified;
    let attempt = 0;
    // 本段是否已试过 WebView 兜底（只试一次；成功后记到 webViewPreferredTasks，后续分段直接走 WebView）
    let webViewTried: boolean = false;
    // Phase 4：多镜像时重试次数按源数放宽，保证剔除坏源后还有机会落到健康源
    const maxAttempt: number = scheduler ? Math.max(MAX_RETRY, scheduler.sources.length * 2) : MAX_RETRY;
    while (attempt < maxAttempt) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        seg.status = SegmentStatus.PENDING;
        return;
      }
      const from: number = seg.start + seg.downloaded;
      const expected: number = seg.end - from + 1;
      // Phase 4：本段本轮的源（无调度器=主 URL）；请求头按源 host 现拼
      const sourceUrl: string = scheduler ? scheduler.pick(seg.index, attempt) : task.url;
      if (scheduler && attempt === 0) {
        logInfo(`多镜像分片 ${seg.index} → ${hostOf(sourceUrl)}（字节 ${from}-${seg.end}）`);
      }
      const headers: Record<string, string> =
        HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, sourceUrl);
      let lastReceived = 0;
      const trackProgress = (received: number): void => {
        const delta: number = received - lastReceived;
        lastReceived = received;
        if (delta > 0) {
          task.downloadedSize += delta;
          this.emitProgress(task, false);
        }
      };
      try {
        let buffer: ArrayBuffer;
        // 这条任务之前走过 WebView 兜底：默认后续分段直接走 WebView（和 HLS 一致），不再浪费时间原生重试。
        // WebView 也会失败——记日志并退回原生再试，别直接抛。
        if (this.webViewPreferredTasks.has(task.id)) {
          webViewTried = true;
          try {
            buffer = await this.fetchSegmentRangeViaWebView(task, from, seg.end, headers, trackProgress);
          } catch (e) {
            logWarn(`分段 ${seg.index} WebView 拉取失败（${(e as Error).message}），改回原生再试`);
            this.webViewPreferredTasks.delete(task.id);
            // WebView 已计的进度扣掉，再走原生（trackProgress 从 0 重新计）
            task.downloadedSize = Math.max(0, task.downloadedSize - lastReceived);
            lastReceived = 0;
            buffer = await HttpClient.fetchRange(sourceUrl, from, seg.end, headers,
              (received: number) => { trackProgress(received); }, ifRange, task.totalSize);
          }
        } else {
          buffer = await HttpClient.fetchRange(sourceUrl, from, seg.end, headers,
            (received: number) => { trackProgress(received); }, ifRange, task.totalSize);
        }
        await this.finishSegment(task, seg, fd, buffer, from, expected);
        if (scheduler) {
          scheduler.recordSuccess(sourceUrl);
        }
        return;
      } catch (e) {
        const msg: string = (e as Error).message;
        // 远端变化 / 不支持 Range 属于“需要整任务重来”，交给上层处理，别在这里空转重试
        if (msg.startsWith(ERR_REMOTE_CHANGED) || msg.startsWith(ERR_RANGE_UNSUPPORTED)) {
          throw e instanceof Error ? e : new Error(msg);
        }
        // 这次失败前已收到的字节已经算进已下载里，扣掉再重试，否则重试会重复计
        task.downloadedSize = Math.max(0, task.downloadedSize - lastReceived);
        // 原生被 CDN 拦（连接直接挂住直到超时 / 403）且浏览器页还在、本段还没试过 WebView：
        // 改走 WebView 再拉一次（浏览器指纹），不用等 3 次原生重试都耗完。
        if (scheduler && scheduler.recordError(sourceUrl)) {
          logWarn(`多镜像源剔除: ${hostOf(sourceUrl)} 连续报错，分片改走健康源（剩 ${scheduler.aliveCount()} 源）`);
        }
        if (!webViewTried && sourceUrl === task.url &&
          (HttpClient.isConnectionError(e as Error) || HttpClient.is403(e as Error)) &&
          WebViewFetcher.hasWebController()) {
          webViewTried = true;
          let webReceived = 0;
          try {
            const webFrom: number = seg.start + seg.downloaded;
            const webExpected: number = seg.end - webFrom + 1;
            const webBuffer: ArrayBuffer = await this.fetchSegmentRangeViaWebView(task, webFrom, seg.end,
              headers, (received: number) => {
                const delta: number = received - webReceived;
                webReceived = received;
                if (delta > 0) {
                  task.downloadedSize += delta;
                  this.emitProgress(task, false);
                }
              });
            logWarn(`分段 ${seg.index} 原生拉取失败（${msg}），改走 WebView 已拉到`);
            await this.finishSegment(task, seg, fd, webBuffer, webFrom, webExpected);
            this.webViewPreferredTasks.add(task.id);
            return;
          } catch (webErr) {
            task.downloadedSize = Math.max(0, task.downloadedSize - webReceived);
            logWarn(`分段 ${seg.index} WebView 兜底也失败: ${(webErr as Error).message}`);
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
        await DownloadEngine.sleep(1000 * Math.pow(2, attempt - 1));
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
    if (existingSize > 0 && task.totalSize > 0 && existingSize >= task.totalSize) {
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
        task.downloadedSize = 0;
        const onProgress = (received: number): void => {
          task.downloadedSize = received;
          this.emitProgress(task, false);
        };
        const buffer: ArrayBuffer = await WebViewFetcher.fetchArrayBuffer(task.url, headers, onProgress);
        const fb: fs.File = fs.openSync(tempPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
          fs.writeSync(fb.fd, buffer);
        } finally {
          fs.closeSync(fb.fd);
        }
        result = { written: buffer.byteLength, total: task.totalSize, responseCode: 200 };
      } else {
        this.removeTempQuietly(tempPath);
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
    if (task.totalSize < 0 || result.total > 0) {
      task.totalSize = result.total > 0 ? result.total : written;
    }
    if (task.totalSize > 0 && written !== task.totalSize) {
      const acceptDynamic: boolean = await this.acceptUnstableSize(task, written, '流式下载');
      if (!acceptDynamic) {
        this.removeTempQuietly(tempPath);
        throw new Error(`文件大小不符（应为 ${task.totalSize} 字节，实际 ${written} 字节）`);
      }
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
    const srcFd: number = fs.openSync(src, fs.OpenMode.READ_ONLY).fd;
    let destFd: number = -1;
    let copied: number = 0;
    try {
      // 目标目录不存在则创建（公共目录首次写入时可能还没有）
      const dir: string = dest.substring(0, dest.lastIndexOf('/'));
      if (dir.length > 0) {
        try { fs.mkdirSync(dir, true); } catch (e) { /* 已存在 */ }
      }
      destFd = fs.openSync(dest, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC).fd;
      let read: number = 0;
      do {
        read = fs.readSync(srcFd, buffer, { offset: 0, length: CHUNK });
        if (read > 0) {
          fs.writeSync(destFd, buffer, { offset: 0, length: read });
          copied += read;
        }
      } while (read > 0);
      try { fs.fsyncSync(destFd); } catch (e) { /* 个别文件系统不支持，大小复核兜底 */ }
    } catch (e) {
      if (destFd >= 0) {
        try { fs.closeSync(destFd); } catch (e2) { /* 忽略 */ }
        destFd = -1;
      }
      this.removeTempQuietly(dest);
      throw new Error(`拷贝到最终路径失败：${e instanceof Error ? e.message : `${e}`}`);
    } finally {
      try { fs.closeSync(srcFd); } catch (e) { /* 忽略 */ }
      if (destFd >= 0) {
        try { fs.closeSync(destFd); } catch (e) { /* 忽略 */ }
      }
    }
    // 大小复核：拷贝字节与最终文件大小都必须等于源大小，不一致按失败处理
    let destSize: number = -1;
    try { destSize = fs.statSync(dest).size; } catch (e) { destSize = -1; }
    if (copied !== srcSize || destSize !== srcSize) {
      this.removeTempQuietly(dest);
      throw new Error(`拷贝到最终路径大小不一致（源 ${srcSize} 字节，拷贝 ${copied}，落盘 ${destSize}）`);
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
    if (!SettingsStore.getInstance().networkSwitchReconnect) {
      return;
    }
    logInfo(`切网重连：网络已切换（netId ${newNetId}），叫醒等待重试的任务`);
    // 清掉所有待执行的退避定时器，立即重试这些任务（保留 failCount，不当成功清账）
    const pendingIds: string[] = Array.from(this.retryTimers.keys());
    for (const id of pendingIds) {
      const timer: number | undefined = this.retryTimers.get(id);
      if (timer !== undefined) {
        clearTimeout(timer);
      }
      this.retryTimers.delete(id);
      const t: DownloadTaskInfo | undefined = this.tasks.get(id);
      if (t && t.status === TaskStatus.FAILED && !this.pageNoMediaTasks.has(id)) {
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
