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
import connection from '@ohos.net.connection';
import { BusinessError } from '@ohos.base';
import { DownloadTaskInfo, ProgressEvent, SegmentInfo, SegmentStatus, TaskStatus } from '../models/DownloadTask';
import { DownloadStore } from './DownloadStore';
import { HlsDownloader, ERR_HOST_BUSY } from './HlsDownloader';
import { SniffBackgroundKeepAlive } from './SniffBackgroundKeepAlive';
import { BrowserGateHosts } from './BrowserGateHosts';
import { SettingsStore } from './SettingsStore';
import { SpeedLimiter } from './SpeedLimiter';
import { DownloadNotifier } from './DownloadNotifier';
import { categoryOfFile, ensureDir, extOfFile, findUnsafeZipEntry, parentDirOf, uniqueDirPath, uniqueFilePath, unzipZipTo } from './FilePostProcess';
import { BackgroundRunner } from './BackgroundRunner';
import { MediaHelper } from './MediaHelper';
import { MediaConverter } from './MediaConverter';
import promptAction from '@ohos.promptAction';
import { HttpClient, StreamResult, StreamStopDecision, ERR_RANGE_UNSUPPORTED, ERR_SHORT_READ, ERR_REMOTE_CHANGED, ERR_WEBVIEW_UNAVAILABLE, ERR_STREAM_PAUSED, ERR_STREAM_CANCELED } from '../utils/HttpClient';
import { WebViewFetcher } from './WebViewFetcher';
import { guessFileName, sanitizeFileName, isM3u8ContentType, maskUrlPassword, resolveUrl, isHashLikeName, isGenericMediaName, fallbackMediaName, hostOf } from '../utils/UrlUtils';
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

/** r342：实时速度滑动窗口的采样点（emitProgress 每次落点，取近 2 秒首尾算速率） */
interface SpeedSample {
  t: number;
  bytes: number;
}

export class DownloadEngine {
  private static instance: DownloadEngine | null = null;
  private store: DownloadStore | null = null;
  private context: Context | null = null;
  // r705 切网自动重连：网络监听对象 + 上一次网络句柄 id + 待执行自动重试的定时器。
  private netConn: connection.NetConnection | null = null;
  private lastNetId: number = -1;
  private retryTimers: Map<string, number> = new Map<string, number>();
  private tasks: Map<string, DownloadTaskInfo> = new Map<string, DownloadTaskInfo>();
  private running: Set<string> = new Set<string>();
  private pauseFlags: Set<string> = new Set<string>();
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
    // r342：任务表就位后载入持久化的速度历史（详情页图表用），顺带剪掉任务已不存在的条目
    this.ensureSpeedHistoryLoaded();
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

  private emitProgress(task: DownloadTaskInfo, force: boolean): void {
    // 已删的任务不再发进度
    if (!this.tasks.has(task.id)) {
      return;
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
    // 下载进度通知（内部节流到 1 秒一次）
    if (task.status === TaskStatus.DOWNLOADING) {
      // r575：总量未知时用 HLS 片数进度算百分比（已下片/总片），通知带片数
      const segPct: number = task.totalSize > 0 ? -1
        : (task.hlsTotalSegments > 0
          ? Math.floor((task.hlsDoneSegments / task.hlsTotalSegments) * 100) : -1);
      const segText: string = task.hlsTotalSegments > 0
        ? `${task.hlsDoneSegments}/${task.hlsTotalSegments} 片` : '';
      DownloadNotifier.getInstance().notifyProgress(
        task.id, task.fileName, task.downloadedSize, task.totalSize, task.speed,
        segPct, segText).catch(() => {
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
    const task: DownloadTaskInfo = new DownloadTaskInfo();
    task.id = newTaskId();
    task.url = url;
    task.createdAt = Date.now();
    task.isM3u8 = isM3u8;
    task.status = TaskStatus.QUEUED;
    task.referer = referer ?? '';
    task.cookies = cookies ?? '';
    task.additionalHeaders = additionalHeaders ?? '';
    // r598：YouTube 分离流的音频地址，随任务落库；完成后引擎拉音频合并
    task.audioUrl = audioUrl ?? '';
    task.playlistText = playlistText ?? '';
    task.playlistLoaded = task.playlistText.length > 0;
    task.fileName = sanitizeFileName(fileName ?? guessFileName(url));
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
    if (!isM3u8 && url.toLowerCase().startsWith('ftp://')) {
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
    // r231：手动开始（含用户点“继续”）就清掉“因 WebView 暂停”的标记，避免之后
    // 用户手动暂停的任务被回到前台时误续传。
    task.pausedByWebView = false;
    this.running.add(taskId);
    let slotAcquired = false;
    try {
      // HLS：启动前把清单正文按 id 补读（启动时为了省内存没读）
      if (task.isM3u8 && !task.playlistLoaded && this.store) {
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
          await this.onTaskPaused(task);
        }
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
      task.sessionWaiting = false; task.parkedWaiting = false; // r473：本轮退出统一清会话等待标记（取消/删除等不走 onTask* 的出口也覆盖）
      this.running.delete(taskId);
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
        logWarn(`应用在后台，WebView 不可用，已暂停（回到前台自动继续）: ${task.fileName}`);
        task.pausedByWebView = true;
        await this.onTaskPaused(task);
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
        const gen: number = (this.hostBusyWaits.get(task.id) ?? 0) + 1;
        this.hostBusyWaits.set(task.id, gen);
        const wSettings: SettingsStore = SettingsStore.getInstance();
        const wBaseSec: number = Math.max(5, wSettings.retryIntervalSec);
        const wBackoff: number = Math.min(300, wBaseSec * Math.pow(2, Math.min(gen - 1, 4)));
        logInfo(`宿主占用，等待中（不计失败）: ${task.fileName}，${wBackoff} 秒后重试（第 ${gen} 次等待）`);
        await this.onTaskPaused(task);
        setTimeout(() => {
          const t: DownloadTaskInfo | undefined = this.tasks.get(task.id);
          // 代次对得上（等待期间没被用户暂停/手动开始/删除）才重跑
          if (t && t.status === TaskStatus.PAUSED && this.hostBusyWaits.get(task.id) === gen) {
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
    let aria2Ok: boolean = false;
    for (const cand of candidates) {
      // r340：日志脱敏——FTP 地址里嵌着密码，先过 maskUrlPassword 再截断打印
      logInfo(`Aria2 下载开始: ${maskUrlPassword(cand).substring(0, 100)} -> ${task.filePath}`);
      try {
        // r253：进度实时化——native 约每 200ms 报一次已下载/总字节（绝对值，
        // 续传时含已落盘部分），这里直接对齐到 task.downloadedSize 再走现有
        // 500ms 节流发给列表；下载完成仍以收尾的 stat 大小为准。
        await bridge.download(cand, task.filePath, headers, undefined,
          (completed: number, total: number): void => {
            task.downloadedSize = completed;
            if (total > 0 && task.totalSize <= 0) {
              task.totalSize = total;
            }
            this.emitProgress(task, false);
          }, runKey,
          (waiting: boolean): void => {
            // r473：等会话期间卡面显示「等待中」（见 setSessionWaiting）
            this.setSessionWaiting(task, waiting);
          },
          // r491：单任务限速（KB/s）经 max-download-limit 下发；未设置传
          // undefined，桥内选项串逐字不变。全局上限仍由 max-overall-* 同时管。
          task.speedLimitKBps > 0 ? task.speedLimitKBps : undefined);
        aria2Ok = true;
        break;
      } catch (e) {
        // r465：被取消键掐断（暂停/取消/删除）不是失败——不删半成品文件
        // （续传要用）、不再试下一个候选、也不落回原有流程；直接报“已处理”，
        // 由 startTask 的尾巴按暂停/取消的既有对账收尾（暂停走 onTaskPaused、
        // 取消保持 CANCELED、删除不复活）。
        if (bridge.isAria2Cancelled(e as Error)) {
          logInfo(`Aria2 直链下载已被取消，交引擎尾巴对账: ${task.fileName}`);
          return true;
        }
        logWarn(`Aria2 下载失败: ${(e as Error).message}`);
        try {
          fs.unlinkSync(task.filePath);
        } catch (err) {
          // 残留文件删不掉也不阻塞（单次下载会 TRUNC 覆盖）
        }
      }
    }
    // r473：候选循环结束 = 本轮 aria2 阶段结束（被取消的已在 catch 里提前
    // 返回、走收尾对账）：无论成功还是落回兜底流程，等待标记到此为止——
    // 兜底的 ArkTS 分段/单次是真并行，不能带着「等待中」继续跑。
    this.setSessionWaiting(task, false);
    if (!aria2Ok) {
      logWarn(`Aria2 下载失败，落回原有流程`);
      return false;
    }
    let size: number = 0;
    try {
      size = fs.statSync(task.filePath).size;
    } catch (e) {
      logWarn(`Aria2 下载完成但文件不存在，落回原有流程`);
      return false;
    }
    if (size <= 0) {
      logWarn(`Aria2 下载完成但文件是空的，落回原有流程`);
      try {
        fs.unlinkSync(task.filePath);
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
          fs.unlinkSync(task.filePath);
        } catch (e) {
          // 忽略
        }
        return false;
      }
      task.totalSize = size;
    }
    // 成功：文件已完整，清掉分段记录（Aria2 内部已多线程分段下完），进度收尾。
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
    // m3u8 也要通知 HLS 下载器停下
    HlsDownloader.getInstance().pause(taskId);
    // r465：直链任务同步掐断在途的 Aria2 下载（约 1 秒断流，不再后台下完）；
    // HLS 任务没有直链键，此调用自动跳过
    this.cancelDirectAria2Run(taskId);
    // r392：状态即时翻 PAUSED 并通知界面——不再等 worker 把在途分片排空
    // （慢 CDN 上一批要二十多秒，按钮看起来像没反应）。在途分片仍由下载器
    // 自己停下；startTask 的尾巴负责最后对账（见 onTaskPaused，日志在那边打，
    // 这里不重复打）。
    task.status = TaskStatus.PAUSED;
    task.speed = 0;
    await this.persistTask(task);
    this.emitStatus(task);
    // r574：进度通知即时标“已暂停”，不等 worker 排空后的 onTaskPaused
    DownloadNotifier.getInstance().notifyPaused(
      task.id, task.fileName, task.downloadedSize, task.totalSize,
      task.totalSize > 0 ? -1
        : (task.hlsTotalSegments > 0
          ? Math.floor((task.hlsDoneSegments / task.hlsTotalSegments) * 100) : -1)).catch(() => {});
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
    this.cancelFlags.add(taskId);
    this.pauseFlags.add(taskId);
    // r717：置任务对象标志，流式下载 dataReceive 回调下一块即读到并停流（毫秒级）
    task.isCanceled = true;
    task.isPaused = true;
    HlsDownloader.getInstance().cancel(taskId);
    // r465：直链任务同步掐断在途的 Aria2 下载（同 pauseTask 口径）
    this.cancelDirectAria2Run(taskId);
    this.wakeWaiters();
    task.sessionWaiting = false; task.parkedWaiting = false; // r473：收尾清会话等待标记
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
  }

  /** 删除一个任务（连同文件和数据库记录） */
  async deleteTask(taskId: string): Promise<void> {
    const task: DownloadTaskInfo | undefined = this.tasks.get(taskId);
    if (!task) {
      return;
    }
    // r392：删除作废“收尾后继续”意图，已删任务绝不能被 finally 重新拉起
    this.resumeRequested.delete(taskId);
    // 正在跑的任务：只设标志，不能在这里清。
    // 以前设完立刻 delete，worker 循环里 `pauseFlags.has()` 就永远为 false，
    // 用户删掉任务后它还会把剩下的分段全下完（写进已 unlink 的 fd，纯耗流量和电）。
    // 标志统一由 startTask 的 finally 在下载真正停下来之后清理。
    const wasRunning: boolean = this.running.has(taskId);
    if (wasRunning) {
      this.cancelFlags.add(taskId);
      this.pauseFlags.add(taskId);
      HlsDownloader.getInstance().cancel(taskId);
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

  /** 一个任务被暂停：置为已暂停并落库，不算完成 */
  private async onTaskPaused(task: DownloadTaskInfo): Promise<void> {
    task.sessionWaiting = false; task.parkedWaiting = false; // r473：收尾清会话等待标记
    task.status = TaskStatus.PAUSED;
    task.speed = 0;
    task.errorMessage = '';
    await this.persistTask(task);
    this.emitStatus(task);
    this.refreshBackgroundState();
    DownloadNotifier.getInstance().notifyPaused(
      task.id, task.fileName, task.downloadedSize, task.totalSize,
      task.totalSize > 0 ? -1
        : (task.hlsTotalSegments > 0
          ? Math.floor((task.hlsDoneSegments / task.hlsTotalSegments) * 100) : -1)).catch(() => {});
    logInfo(`下载已暂停: ${task.fileName}`);
  }

  /** r582：结构化遥测——只记可确证事实，route 用任务的已知类型推导，不编造实际通道。
   *  dedup 默认开，重试/分段不会把同一事件刷屏。 */
  private metric(event: MetricEvent, task: DownloadTaskInfo, route: string = '',
    durationMs: number = 0, code: string = '', dedup: boolean = true): void {
    const r: string = route.length > 0 ? route : (task.isM3u8 ? 'hls' : 'direct');
    TaskMetricsStore.getInstance().record(event, task.id, hostOf(task.url), r, durationMs, code, dedup);
  }

  private async onTaskCompleted(task: DownloadTaskInfo): Promise<void> {
    task.sessionWaiting = false; task.parkedWaiting = false; // r473：收尾清会话等待标记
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
    try {
      if (this.context && task.fileName.toLowerCase().endsWith('.mp4')) {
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
    this.refreshBackgroundState();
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
    const pubDir: string = PublicDownloadDir.resolveDir();
    if (pubDir.length === 0) {
      return;
    }
    const prefix: string = pubDir + '/';
    const src: string = task.filePath;
    if (!src.startsWith(prefix)) {
      // 已在沙箱 / 别处：无需搬
      return;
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
      logWarn(`删公共副本失败（正本已归位，可手动删）: ${(e as Error).message}`);
    }
  }

  /**
   * r634：存量去重——老版本把视频正本放公共下载目录、又登记了相册，系统文件管理里
   * 出现「图库一份 + Download 一份」两个一样的视频。首帧后公共目录就绪时由
   * EntryAbility 调用，逐个走 collapseVideoToSandbox（与新建共用、幂等、失败保留原状）。
   */
  async dedupeLegacyGalleryVideos(): Promise<void> {
    const tasks: DownloadTaskInfo[] = Array.from(this.tasks.values());
    for (const task of tasks) {
      await this.collapseVideoToSandbox(task);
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
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    const stamp: string = `${task.id}_${Date.now()}`;
    const audioPath: string = `${dir}/${stamp}.audio.m4a`;
    const outPath: string = `${dir}/${stamp}.merged.mp4`;
    const cleanTemp = (): void => {
      for (const p of [audioPath, outPath]) {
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
      fs.renameSync(outPath, task.filePath);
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
    this.autoTranscoding.add(task.id);
    promptAction.showToast({ message: `正在自动转 MP4：${task.fileName}` });
    task.transcodeProgress = 0;
    this.emitStatus(task);
    try {
      // 带进度：AVTranscoder 没有进度事件，用输出文件大小 / 源文件大小估算，
      // 每 500ms 回一次（和手动转码同一套数据），任务卡片上就能看到进度条
      await MediaConverter.convertToMp4(task.filePath, dst,
        (dstSize: number, srcSize: number, elapsedMs: number): void => {
          if (!this.tasks.has(task.id)) {
            return;
          }
          const percent: number = srcSize > 0 ? Math.floor((dstSize / srcSize) * 100) : 0;
          task.transcodeProgress = Math.min(99, Math.max(1, percent));
          this.emitStatus(task);
        });
      if (!this.tasks.has(task.id)) {
        // 任务中途被删了：刚转好的也清掉
        try {
          fs.unlinkSync(dst);
        } catch (e) {
          // 忽略
        }
        return;
      }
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
    task.sessionWaiting = false; task.parkedWaiting = false; // r473：收尾清会话等待标记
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
    await this.persistTask(task);
    this.emitStatus(task);
    logWarn(`下载失败: ${task.fileName} - ${error}`);
    if (attribution.length > 0) {
      logWarn(attribution);
    }
    this.refreshBackgroundState();
    SpeedLimiter.getInstance().clear(task.id);
    if (task.status === TaskStatus.FAILED) {
      // 自动重试：次数按设置、间隔指数退避（5s → 10s → 20s …，最多 5 分钟）。
      // 站点限速/风控导致的 403 往往要等一会儿才恢复，等太短只会把封禁拖长。
      const settings: SettingsStore = SettingsStore.getInstance();
      // r551：失败通知改到「彻底失败」才发（用户口径）。还会进自动重试的
      // 失败先不发通知——重试救回来就全程无失败通知（完成通知照旧在真
      // 完成时发）；只有重试耗尽、或根本不进自动重试时才在此发。
      // 「网页无媒体」（r432）是终局失败：retryTask/startTask 双拦、永不
      // 真重试，经本路径时按彻底失败立即发（它在 addTask/startTask 里
      // 直置 FAILED 的路径历来不发通知，本次不动）。
      const noMediaTerminal: boolean = this.pageNoMediaTasks.has(task.id) ||
        error === ERR_PAGE_NO_MEDIA;
      // r705：retryCount < 0 表示「无限重试」（1DM 永不放弃，弱网/风控更扛）。
      // 403 仍走长间隔退避，不会因为无限而把封禁拖长。
      const unlimited: boolean = settings.retryCount < 0;
      const willAutoRetry: boolean = settings.autoRetry && !noMediaTerminal &&
        (unlimited || task.failCount <= settings.retryCount);
      if (willAutoRetry) {
        // r701 速度包：按失败类型分流退避——429 线性退避、403 长间隔、其余指数退避，
        // 统一叠加 ±20% 抖动防多任务雷群。详见 retryDelaySec。
        const backoff: number = DownloadEngine.retryDelaySec(task.failCount, error, settings.retryIntervalSec);
        const countLabel: string = unlimited ? '无限' : `${settings.retryCount}`;
        logInfo(`自动重试 ${task.fileName}，${backoff} 秒后（第 ${task.failCount}/${countLabel} 次，原因 ${DownloadEngine.retryReasonOf(error)}）`);
        // r705：存定时器句柄——切网时可提前叫醒；触发后从表里清掉
        const oldTimer: number | undefined = this.retryTimers.get(task.id);
        if (oldTimer !== undefined) {
          clearTimeout(oldTimer);
        }
        const timer: number = setTimeout(() => {
          this.retryTimers.delete(task.id);
          const t: DownloadTaskInfo | undefined = this.tasks.get(task.id);
          if (t && t.status === TaskStatus.FAILED) {
            this.retryTask(task.id, false).catch((e: Error) => {
              logWarn(`自动重试失败: ${e.message}`);
            });
          }
        }, backoff * 1000);
        this.retryTimers.set(task.id, timer);
      } else {
        if (settings.autoRetry && !noMediaTerminal) {
          logWarn(`自动重试已达上限（${settings.retryCount} 次），停止重试: ${task.fileName}`);
        }
        DownloadNotifier.getInstance().notifyFailed(task.id, task.fileName, error).catch(() => {
          // 忽略
        });
      }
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
    let active = false;
    this.tasks.forEach((task: DownloadTaskInfo) => {
      if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.QUEUED) {
        active = true;
      }
    });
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
  private async runSegmented(task: DownloadTaskInfo): Promise<void> {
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
      const workerCount: number = SettingsStore.getInstance().advanceDownloadMethod ?
        1 : Math.min(maxThreads, pending.length);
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
              await this.downloadSegment(task, seg, fd);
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

  private async downloadSegment(task: DownloadTaskInfo, seg: SegmentInfo, fd: number): Promise<void> {
    seg.status = SegmentStatus.DOWNLOADING;
    const ifRange: string = task.etag.length > 0 ? task.etag : task.lastModified;
    let attempt = 0;
    // 本段是否已试过 WebView 兜底（只试一次；成功后记到 webViewPreferredTasks，后续分段直接走 WebView）
    let webViewTried: boolean = false;
    while (attempt < MAX_RETRY) {
      if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
        seg.status = SegmentStatus.PENDING;
        return;
      }
      const from: number = seg.start + seg.downloaded;
      const expected: number = seg.end - from + 1;
      const headers: Record<string, string> =
        HttpClient.buildDownloadHeaders(task.referer, task.cookies, task.additionalHeaders, task.url);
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
            buffer = await HttpClient.fetchRange(task.url, from, seg.end, headers,
              (received: number) => { trackProgress(received); }, ifRange, task.totalSize);
          }
        } else {
          buffer = await HttpClient.fetchRange(task.url, from, seg.end, headers,
            (received: number) => { trackProgress(received); }, ifRange, task.totalSize);
        }
        await this.finishSegment(task, seg, fd, buffer, from, expected);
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
        if (!webViewTried && (HttpClient.isConnectionError(e as Error) || HttpClient.is403(e as Error)) &&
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
        if (attempt >= MAX_RETRY) {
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
   *  3. 下载与校验全在 cacheDir 内完成，仅在最终成功后流式拷贝（copyFileSync）到目标路径
   *     （公共目录或沙箱正本），失败/暂停绝不污染用户可见的最终文件。
   *
   * 不支持 Range 的链接无法断点续传，所以暂停后恢复=重新流式下载（覆盖临时文件）——这是
   * 协议层面的固有限制，不是实现缺陷。已下载但没下完的临时文件不写进最终路径。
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
    // ①沙箱 cacheDir 临时文件：所有下载/校验都在这里完成，不碰最终路径
    const tempPath: string = `${this.context.cacheDir}/single_${task.id}.tmp`;
    try {
      fs.mkdirSync(this.context.cacheDir, true);
    } catch (e) {
      // cacheDir 一定存在，mkdir 只是保险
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

    let result: StreamResult;
    try {
      result = await HttpClient.streamToFile(task.url, tempPath, headers, handleChunk, checkStop,
        { connect: 30000, read: timeoutMs });
    } catch (e) {
      const err: Error = e instanceof Error ? e : new Error(`${e}`);
      const paused: boolean = err.message.startsWith(ERR_STREAM_PAUSED);
      const canceled: boolean = err.message.startsWith(ERR_STREAM_CANCELED);
      if (canceled) {
        // 取消：临时文件删掉，不污染最终路径；上层 startTask 尾巴按 cancelFlags 对账
        this.removeTempQuietly(tempPath);
        return;
      }
      if (paused) {
        // 暂停：保留临时文件（下次恢复会覆盖重下），落到已下载字节；上层按 pauseFlags 对账
        await this.persistTask(task);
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

  /** r717：流式拷贝文件（固定 1MB 缓冲，内存恒定）——从沙箱 cacheDir 临时文件到最终路径 */
  private async copyStreamToFile(src: string, dest: string): Promise<void> {
    const CHUNK: number = 1024 * 1024;
    const buffer: ArrayBuffer = new ArrayBuffer(CHUNK);
    const srcFd: number = fs.openSync(src, fs.OpenMode.READ_ONLY).fd;
    let destFd: number = -1;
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
        }
      } while (read > 0);
    } finally {
      try { fs.closeSync(srcFd); } catch (e) { /* 忽略 */ }
      if (destFd >= 0) {
        try { fs.closeSync(destFd); } catch (e) { /* 忽略 */ }
      }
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
        this.retryTask(id, false).catch((e: Error): void => {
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
