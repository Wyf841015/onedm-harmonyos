/**
 * 任务详情页（r254 布局改版新增）。
 * 基本信息（文件名、状态、文件大小、已下载+百分比、下载速度、预计剩余、分块大小、
 * 分块数、连接数、保存路径、下载链接）+ 下载速度折线图（Canvas 画，单位 MB/s，
 * 记录最近的速度样本）+ 下载分块网格（蓝=已完成、灰=未完成）。
 * 注意：分块网格是按已下载字节占总大小的比例填充的近似显示——Aria2 不上报逐块状态。
 * 顶部右侧：下载中显示暂停+删除，已完成显示打开+导出+删除（暂停/继续/重试按状态切换）。
 */
import promptAction from '@ohos.promptAction';
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';
import { DownloadEngine } from '../services/DownloadEngine';
import { HlsDownloader } from '../services/HlsDownloader';
import { SettingsStore } from '../services/SettingsStore';
import { MediaHelper, PublicExportResult } from '../services/MediaHelper';
import { MediaConverter } from '../services/MediaConverter';
import { TempDirs } from '../services/TempDirs';
import { Theme } from '../services/Theme';
import { DownloadTaskInfo, ProgressEvent, TaskStatus, audioStageText, stageHlsPercent } from '../models/DownloadTask';
import { formatSize, maskUrlPassword } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { RegrabHost, RegrabResult, RegrabFn } from '../components/RegrabHost';
import { CdpFetcher, CapturedPlaylist } from '../services/CdpFetcher';
import { CdpPassiveSniffer } from '../services/CdpPassiveSniffer';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { DeleteConfirmDialog, SpeedLimitDialog } from '../components/TaskDialogs';
import { HashUtil, HashControl, HASH_CANCELLED } from '../services/HashUtil';
import { NavStore } from '../services/NavStore';
import { PlayerQueue, PlayerQueueItem } from '../services/PlayerQueue';
import { UiActivity } from '../utils/UiActivity';

/** r491：定时开始时间的显示文案（如「12/3 23:00」，与首页卡片同口径） */
function formatScheduleTime(atMs: number): string {
  const d: Date = new Date(atMs);
  const hh: string = `${d.getHours()}`.padStart(2, '0');
  const mm: string = `${d.getMinutes()}`.padStart(2, '0');
  return `${d.getMonth() + 1}/${d.getDate()} ${hh}:${mm}`;
}

/** r751：任务产物记录（artifactPathsJson 元素，与 DownloadEngine 同口径） */
interface ArtifactRecord {
  path: string;
  size: number;
  mtime: number;
  kind: string;
}

function statusText(status: TaskStatus): string {
  switch (status) {
    case TaskStatus.QUEUED:
      return '等待中';
    case TaskStatus.DOWNLOADING:
      return '下载中';
    case TaskStatus.PAUSED:
      return '已暂停';
    case TaskStatus.COMPLETED:
      return '已完成';
    case TaskStatus.FAILED:
      return '失败';
    case TaskStatus.CANCELED:
      return '已取消';
    default:
      return '未知';
  }
}

/** r288 A6：HdsNavigation 目标页（页眉是带操作按钮的复合形态，宿主隐藏原生标题栏、
 * 页眉保持原样；返回走导航栈），不再是 @Entry 路由页；taskId 由宿主经 taskIdParam 传入 */
@Component
export struct TaskDetails {
  /** 宿主传入的任务 ID（原 router 参数 taskId） */
  @Prop taskIdParam: string = '';
  @State task: DownloadTaskInfo | null = null;
  @State taskId: string = '';
  /** 最近的速度样本（MB/s），最多 40 个；r342：打开时先用引擎记录的历史播种，
   * 本页打开期间再续接实时采样（此前只有本页采样、完成任务打开恒为空图） */
  @State speedSamples: number[] = [];
  /** 速度图画布尺寸（vp，onAreaChange 量到；Canvas 2D 坐标同为 vp，字段名沿用 Px 后缀） */
  @State chartWidthPx: number = 0;
  @State chartHeightPx: number = 0;
  /** 提音频转码进度 */
  @State converting: boolean = false;
  @State convertingText: string = '';
  @State convertingPercent: number = 0;
  /** 删除确认 */
  @State showDeleteConfirm: boolean = false;
  /** r491：限速弹窗控制器（与首页长按菜单共用 SpeedLimitDialog） */
  private speedLimitController: CustomDialogController | null = null;
  /** r491：MD5 校验状态（计算中进度、结果、期望值与比对结论） */
  @State md5Busy: boolean = false;
  @State md5Progress: number = 0;
  @State md5Value: string = '';
  @State md5Expected: string = '';
  @State md5Verdict: string = '';
  private hashControl: HashControl | null = null;
  /** 状态栏高度（r255 同款：顶栏 top 留出状态栏，防与状态栏重叠） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  /** r892：回前台信号——后台停掉的活同步节拍靠它重启 */
  @StorageProp('appForegroundTick') @Watch('onAppForegroundTick') appForegroundTick: number = 0;
  private engine: DownloadEngine = DownloadEngine.getInstance();
  /** r566：1 秒活同步节拍——与首页同因：只靠进度事件时事件间隙内
   * 字节/分片/速度整段冻结；节拍把活对象对齐进 @State task 触发重
   * 建，至多滞后 1 秒。aboutToAppear 起、aboutToDisappear 停 */
  private liveTickTimer: number = -1;
  private chartCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D();
  private deleteConfirmController: CustomDialogController | null = null;
  /** r401：隐藏 Web 重抓宿主（RegrabHost）经 registerRegrab 登记进来的重抓函数 */
  private regrabFn: RegrabFn | null = null;
  /** r401：本页已有重抓在跑（宿主同时只跑一次，这里先挡住并发点按） */
  private regrabBusy: boolean = false;
  /** r751：删除进行中/已退栈标记——删除只执行一次、退栈只发生一次 */
  private deleteBusy: boolean = false;
  private deleteExitDone: boolean = false;

  private progressListener: (e: ProgressEvent) => void = (e: ProgressEvent) => {
    if (!this.task || e.taskId !== this.task.id) {
      return;
    }
    const updated: DownloadTaskInfo = this.task.clone();
    updated.downloadedSize = e.downloadedSize;
    updated.totalSize = e.totalSize;
    updated.speed = e.speed;
    updated.status = e.status;
    this.task = updated;
    this.pushSpeedSample(e.speed);
    this.syncLiveTick();
  };
  private statusListener: (task: DownloadTaskInfo) => void = (task: DownloadTaskInfo) => {
    if (this.task && task.id === this.task.id) {
      this.task = task;
      this.syncLiveTick();
    }
  };
  private removeListener: (taskId: string) => void = (taskId: string) => {
    if (this.task && taskId === this.task.id) {
      this.exitAfterDelete();
    }
  };

  /** r751：删除成功后统一退栈（删除监听与 deleteWithGallery 共用，一次性） */
  private exitAfterDelete(): void {
    if (this.deleteExitDone) {
      return;
    }
    this.deleteExitDone = true;
    promptAction.showToast({ message: '任务已删除' });
    NavStore.pop();
  }

  /** r751：该路径是否有指纹（大小+mtime）一致的产物记录 */
  private hasValidArtifact(task: DownloadTaskInfo, path: string): boolean {
    for (const rec of this.artifactsOf(task)) {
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

  /** r751：取某类产物中指纹仍有效的路径，无则空串（不按同名猜产物） */
  private validArtifactPath(task: DownloadTaskInfo, kind: string): string {
    for (const rec of this.artifactsOf(task)) {
      if (rec.kind === kind && this.hasValidArtifact(task, rec.path)) {
        return rec.path;
      }
    }
    return '';
  }

  private artifactsOf(task: DownloadTaskInfo): ArtifactRecord[] {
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

  /** r751：换扩展名（无扩展名则追加） */
  private artifactDstPath(path: string, ext: string): string {
    const dot: number = path.lastIndexOf('.');
    const slash: number = path.lastIndexOf('/');
    return dot > slash + 1 ? path.substring(0, dot) + ext : path + ext;
  }

  /** r751：产物目标路径——与源同名或已被他人文件占用时编号避让，
   * 本任务自己登记过的产物可覆盖；999 个都占满返回空串 */
  private uniqueArtifactDst(task: DownloadTaskInfo, dst: string): string {
    if (dst !== task.filePath &&
      (!MediaHelper.fileExists(dst) || this.hasValidArtifact(task, dst))) {
      return dst;
    }
    const dot: number = dst.lastIndexOf('.');
    const slash: number = dst.lastIndexOf('/');
    const stem: string = dot > slash + 1 ? dst.substring(0, dot) : dst;
    const ext: string = dot > slash + 1 ? dst.substring(dot) : '';
    for (let i = 1; i <= 999; i++) {
      const candidate: string = `${stem} (${i})${ext}`;
      if (candidate !== task.filePath && !MediaHelper.fileExists(candidate)) {
        return candidate;
      }
    }
    return '';
  }

  aboutToAppear(): void {
    if (this.taskIdParam.length > 0) {
      this.taskId = this.taskIdParam;
    }
    const found: DownloadTaskInfo | undefined = this.engine.getTask(this.taskId);
    if (!found) {
      promptAction.showToast({ message: '找不到这个任务' });
      NavStore.pop();
      return;
    }
    this.task = found;
    // r342：速度图先用引擎记录的历史播种（引擎下载时逐 emit 记录并持久化，
    // 完成后再打开详情也能看到整条曲线）；画布 onReady/onAreaChange 会照样本绘制
    this.seedSpeedSamples(found.id);
    this.engine.addProgressListener(this.progressListener);
    this.engine.addStatusListener(this.statusListener);
    this.engine.addRemoveListener(this.removeListener);
    this.syncLiveTick();
  }

  /** Batch 优化第一轮：1 秒活同步节拍只在 DOWNLOADING 时转。
   * 旧口径进页即起表、非下载中每拍空转 return（Batch 0 实测
   * task-details-1s 满格唤醒）；现按状态启停：进页/状态或进度
   * 事件后调本方法对齐，暂停/完成/失败即停表，恢复下载再起。 */
  private onAppForegroundTick(): void {
    this.syncLiveTick();
  }

  private syncLiveTick(): void {
    const downloading: boolean = UiActivity.isForeground() &&
      this.task !== null && this.task.status === TaskStatus.DOWNLOADING;
    if (!downloading) {
      this.stopLiveTick();
      return;
    }
    if (this.liveTickTimer < 0) {
      this.liveTickTimer = setInterval((): void => {
        const cur: DownloadTaskInfo | null = this.task;
        // r892：切后台停表（此前详情页挂后台每秒克隆重绘），回前台重启
        if (!UiActivity.isForeground() || !cur || cur.status !== TaskStatus.DOWNLOADING) {
          this.stopLiveTick();
          return;
        }
        const live: DownloadTaskInfo | undefined = this.engine.getTask(cur.id);
        if (!live) {
          return;
        }
        const updated: DownloadTaskInfo = cur.clone();
        updated.downloadedSize = live.downloadedSize;
        updated.totalSize = live.totalSize;
        updated.speed = live.speed;
        updated.status = live.status;
        updated.hlsDoneSegments = live.hlsDoneSegments;
        updated.hlsBytesDone = live.hlsBytesDone;
        updated.audioStage = live.audioStage;
        updated.recoveryText = live.recoveryText;
        updated.audioDoneSegments = live.audioDoneSegments;
        updated.audioTotalSegments = live.audioTotalSegments;
        updated.audioUrl = live.audioUrl;
        this.task = updated;
        if (live.downloadedSize !== cur.downloadedSize) {
          this.pushSpeedSample(live.speed);
        }
      }, 1000);
    }
  }

  private stopLiveTick(): void {
    if (this.liveTickTimer >= 0) {
      clearInterval(this.liveTickTimer);
      this.liveTickTimer = -1;
    }
  }

  aboutToDisappear(): void {
    this.stopLiveTick();
    this.engine.removeProgressListener(this.progressListener);
    this.engine.removeStatusListener(this.statusListener);
    this.engine.removeRemoveListener(this.removeListener);
    // r491：离开页面时中止在途的 MD5 计算（结果不再需要，别在后台白算）
    if (this.hashControl) {
      this.hashControl.cancelled = true;
    }
  }

  // ---------------- 进度与采样 ----------------

  private progressPercent(): number {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return 0;
    }
    if (task.isM3u8) {
      const prog = HlsDownloader.getInstance().getSegmentProgress(task.id);
      if (prog && prog.total > 0) {
        // r389：原按已写分片数取整——一批分片拉取期（十几秒）done 不动、条冻结，
        // 写盘时整批跳一截；改按字节插值：落盘字节算平均分片大小，在途字节
        // （downloadedSize 含在途）折算成小数分片，条随字节走；done=0 或落盘
        // 字节未知时回落分片比。引擎与落盘真值未动。
        // r393：暂停态只按落盘分片比显示——downloadedSize 含在途批次字节，
        // 暂停后百分比还涨会像没停住；在途字节落盘前被杀会丢弃，不算已下载
        if (task.status === TaskStatus.PAUSED) {
          return stageHlsPercent(task, (prog.done / prog.total) * 100);
        }
        const live: DownloadTaskInfo | undefined = this.engine.getTask(task.id);
        const written: number = live ? live.hlsBytesDone : 0;
        const writtenSegs: number = live ? live.hlsDoneSegments : 0;
        if (writtenSegs > 0 && written > 0) {
          // r564：插值基数改已写盘片数——旧式以 prog.done（r542 起含
          // 已到手未写盘片）为基数、又把未写字节折成 partial 叠加，
          // 到手片被重复计数：批内百分比虚高、批尾写盘后回落，界面
          // 看着「下一会停一会」。新式 effective = max(到手片数,
          // 已写片数 + 未写字节折算)，逐片到达即涨、写盘不回落。
          const avgSeg: number = written / writtenSegs;
          const partial: number = Math.min(
            Math.max(0, task.downloadedSize - written) / avgSeg, prog.total - writtenSegs);
          const effective: number = Math.min(prog.total,
            Math.max(prog.done, writtenSegs + partial));
          return stageHlsPercent(task, (effective / prog.total) * 100);
        }
        return stageHlsPercent(task, (prog.done / prog.total) * 100);
      }
      // r392：内存分片表不存在时（重启后、还没点继续）用落库的已下/总数兜底，
      // 暂停态进度不再是 0；无落库总数（没解析过清单）才回落 0/100
      if (task.hlsTotalSegments > 0) {
        const pct: number = (task.hlsDoneSegments / task.hlsTotalSegments) * 100;
        return stageHlsPercent(task, Math.min(100, Math.max(0, pct)));
      }
      return task.status === TaskStatus.COMPLETED ? 100 : 0;
    }
    if (task.totalSize > 0) {
      return Math.floor((task.downloadedSize / task.totalSize) * 100);
    }
    return task.status === TaskStatus.COMPLETED ? 100 : 0;
  }

  /** r393：详情页「已下载」显示字节——与首页同口径：暂停态的 HLS 任务只算
   * 落盘字节（hlsBytesDone）；downloadedSize 含在途批次字节、暂停后还会涨，
   * 在途字节落盘前若应用被杀会丢弃，不算已下载。下载中/已完成不变 */
  private displayDownloadedBytes(): number {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return 0;
    }
    if (task.isM3u8 && task.status === TaskStatus.PAUSED) {
      // r751：暂停态直接返回落盘字节（尚无完整分片时为 0，不回退含在途的 downloadedSize）
      const live: DownloadTaskInfo | undefined = this.engine.getTask(task.id);
      return live ? live.hlsBytesDone : task.hlsBytesDone;
    }
    return task.downloadedSize;
  }

  /** r342：用引擎的速度历史播种图表（B/s → MB/s，与 pushSpeedSample 同换算）；
   * 超过本页 40 条上限时等距抽样（首尾都取到，末点即历史最新速度） */
  private seedSpeedSamples(taskId: string): void {
    const history: number[] = this.engine.getSpeedHistory(taskId);
    if (history.length === 0) {
      return;
    }
    const picked: number[] = [];
    if (history.length <= 40) {
      for (const v of history) {
        picked.push(v / 1048576);
      }
    } else {
      const step: number = (history.length - 1) / 39;
      for (let i = 0; i < 40; i++) {
        picked.push(history[Math.round(i * step)] / 1048576);
      }
    }
    this.speedSamples = picked;
  }

  private pushSpeedSample(speedBytes: number): void {
    const mbps: number = speedBytes / 1048576;
    const samples: number[] = this.speedSamples.slice();
    samples.push(mbps);
    while (samples.length > 40) {
      samples.shift();
    }
    this.speedSamples = samples;
    this.drawSpeedChart();
  }

  private formatEta(seconds: number): string {
    const s: number = Math.max(0, Math.floor(seconds));
    if (s >= 3600) {
      return `${Math.floor(s / 3600)}小时${Math.floor((s % 3600) / 60)}分`;
    }
    if (s >= 60) {
      return `${Math.floor(s / 60)}分${s % 60}秒`;
    }
    return `${s}秒`;
  }

  private etaText(): string {
    const task: DownloadTaskInfo | null = this.task;
    if (!task || task.status !== TaskStatus.DOWNLOADING || task.speed <= 0 || task.totalSize <= 0) {
      return '—';
    }
    const remain: number = task.totalSize - task.downloadedSize;
    return remain > 0 ? this.formatEta(remain / task.speed) : '—';
  }

  // ---------------- 分块 ----------------

  /** r391：HLS 任务的分片总数（实时进度优先，r392 起无实时进度时用落库总数兜底）；
   * 非 HLS 或两者都没有时返回 0。
   * HLS 清单不带总字节数（totalSize 恒 -1），分块格子原来只能显示未知；
   * 改用分片总数画格子，与分片进度同源、是真实状态。 */
  private hlsGridTotal(): number {
    const task: DownloadTaskInfo | null = this.task;
    if (!task || !task.isM3u8) {
      return 0;
    }
    const prog = HlsDownloader.getInstance().getSegmentProgress(task.id);
    if (prog && prog.total > 0) {
      return prog.total;
    }
    // r392：内存分片表不存在时（重启后暂停态）用落库的分片总数，分块图照样画得出
    return task.hlsTotalSegments > 0 ? task.hlsTotalSegments : 0;
  }

  /** 分块大小：原版参考值——542.85 MB 的文件分块 1 MB、3.58 MB 的文件分块 512 KB */
  private chunkSize(): number {
    const task: DownloadTaskInfo | null = this.task;
    if (!task || task.totalSize <= 0) {
      return 0;
    }
    return task.totalSize >= 104857600 ? 1048576 : 524288;
  }

  private chunkCount(): number {
    const task: DownloadTaskInfo | null = this.task;
    const size: number = this.chunkSize();
    if (!task || task.totalSize <= 0 || size <= 0) {
      return 0;
    }
    return Math.ceil(task.totalSize / size);
  }

  /** 网格显示的格子数（最多 120 格，按比例缩放显示） */
  private gridCellCount(): number {
    // r391：HLS 有实时分片进度时按分片数画格子；完成任务分片进度已清、仍走 totalSize 字节路径
    const hlsTotal: number = this.hlsGridTotal();
    if (hlsTotal > 0) {
      return Math.min(hlsTotal, 120);
    }
    return Math.min(this.chunkCount(), 120);
  }

  /** 分块格子下标数组（不用 Array.from 泛型推断，ArkTS 严格模式下会报推断受限） */
  private gridIndices(): number[] {
    const arr: number[] = [];
    const n: number = this.gridCellCount();
    for (let i: number = 0; i < n; i++) {
      arr.push(i);
    }
    return arr;
  }

  private gridFilledCount(): number {
    const cells: number = this.gridCellCount();
    if (cells <= 0) {
      return 0;
    }
    return Math.round((cells * this.progressPercent()) / 100);
  }

  // ---------------- 速度折线图 ----------------

  /** 显示平滑：居中移动平均（窗口 5，边缘用可用邻居），只影响绘图、不改原始采样 */
  private smoothSpeedSamples(samples: number[]): number[] {
    const n: number = samples.length;
    const out: number[] = [];
    for (let i = 0; i < n; i++) {
      let sum: number = 0;
      let cnt: number = 0;
      for (let j = i - 2; j <= i + 2; j++) {
        if (j >= 0 && j < n) {
          sum += samples[j];
          cnt++;
        }
      }
      out.push(cnt > 0 ? sum / cnt : 0);
    }
    return out;
  }

  /** 纵轴刻度间隔：取 ≥ peak/5 的最小「好看」值（{0.1,0.2,0.25,0.5,1,2,2.5,5,10}×10^k），
   * 轴顶 = 间隔×5，共 5 段 6 个刻度（与奇妙下载一致）；peak ≤ 0 时返回 0.25（轴顶 1.25） */
  private niceChartInterval(peak: number): number {
    if (peak <= 0) {
      return 0.25;
    }
    const steps: number[] = [0.1, 0.2, 0.25, 0.5, 1, 2, 2.5, 5, 10];
    const target: number = peak / 5;
    let best: number = Number.MAX_VALUE;
    for (let k = -3; k <= 6; k++) {
      const scale: number = Math.pow(10, k);
      for (const s of steps) {
        const cand: number = s * scale;
        if (cand >= target && cand < best) {
          best = cand;
        }
      }
    }
    return best === Number.MAX_VALUE ? 0.25 : best;
  }

  /** 刻度标签：最多 2 位小数，去掉末尾的 0 和小数点（如 0、0.25、0.5、2） */
  private formatChartTick(v: number): string {
    // r751：小数位随刻度量级走，低速时不同刻度不显示成同一个数
    const decimals: number = Math.abs(v) < 0.01 ? 4 : (Math.abs(v) < 0.1 ? 3 : 2);
    let s: string = v.toFixed(decimals);
    if (s.indexOf('.') >= 0) {
      s = s.replace(/0+$/, '');
      if (s.endsWith('.')) {
        s = s.substring(0, s.length - 1);
      }
    }
    return s;
  }

  /** 沿点列描一条平滑曲线路径（Catmull-Rom → 三次贝塞尔，1/6 因子）；只 beginPath+描线，不填充/描边 */
  private traceSmoothCurve(ctx: CanvasRenderingContext2D, xs: number[], ys: number[]): void {
    const n: number = xs.length;
    ctx.beginPath();
    ctx.moveTo(xs[0], ys[0]);
    for (let i = 0; i < n - 1; i++) {
      const p0x: number = xs[Math.max(0, i - 1)];
      const p0y: number = ys[Math.max(0, i - 1)];
      const p1x: number = xs[i];
      const p1y: number = ys[i];
      const p2x: number = xs[i + 1];
      const p2y: number = ys[i + 1];
      const p3x: number = xs[Math.min(n - 1, i + 2)];
      const p3y: number = ys[Math.min(n - 1, i + 2)];
      const c1x: number = p1x + (p2x - p0x) / 6;
      const c1y: number = p1y + (p2y - p0y) / 6;
      const c2x: number = p2x - (p3x - p1x) / 6;
      const c2y: number = p2y - (p3y - p1y) / 6;
      ctx.bezierCurveTo(c1x, c1y, c2x, c2y, p2x, p2y);
    }
  }

  private drawSpeedChart(): void {
    if (this.chartWidthPx <= 0 || this.chartHeightPx <= 0) {
      return;
    }
    const ctx: CanvasRenderingContext2D = this.chartCtx;
    const w: number = this.chartWidthPx;
    const h: number = this.chartHeightPx;
    // r385：Canvas 2D 坐标单位是 vp（SDK canvas.d.ts 各绘图参数 Default unit: vp），
    // 画布尺寸与内边距都直接用 vp 数，不再 vp2px（此前按 px 换算把图形放大了密度倍、
    // 大半画到画布外被裁掉，只剩顶部两条网格线）。
    const padLeft: number = 34;
    const padRight: number = 8;
    const padTop: number = 6;
    const padBottom: number = 6;
    ctx.clearRect(0, 0, w, h);
    const samples: number[] = this.speedSamples;
    if (samples.length < 2) {
      ctx.textAlign = 'left';
      ctx.textBaseline = 'alphabetic';
      ctx.fillStyle = '#8E8E93';
      ctx.font = '12vp sans-serif';
      ctx.fillText(samples.length === 0 ? '暂无速度记录（打开本页后开始采样）' : '采集中…', padLeft, h / 2);
      return;
    }
    const smooth: number[] = this.smoothSpeedSamples(samples);
    let peak: number = 0;
    for (const v of smooth) {
      if (v > peak) {
        peak = v;
      }
    }
    const interval: number = this.niceChartInterval(peak);
    const ceiling: number = interval * 5;
    const plotW: number = w - padLeft - padRight;
    const plotH: number = h - padTop - padBottom;
    const baseY: number = padTop + plotH;
    // 横向网格线 + 纵轴刻度标签（0 刻度线即基线，略深）
    ctx.font = '10vp sans-serif';
    ctx.textAlign = 'right';
    ctx.textBaseline = 'middle';
    for (let t = 0; t <= 5; t++) {
      const val: number = interval * t;
      const y: number = baseY - (plotH * val) / ceiling;
      ctx.strokeStyle = t === 0 ? 'rgba(128, 128, 128, 0.45)' : 'rgba(128, 128, 128, 0.25)';
      ctx.lineWidth = 1;
      ctx.beginPath();
      ctx.moveTo(padLeft, y);
      ctx.lineTo(w - padRight, y);
      ctx.stroke();
      ctx.fillStyle = '#8E8E93';
      ctx.fillText(this.formatChartTick(val), padLeft - 4, y);
    }
    // r385：纵轴竖线（与基线同色，参考图左侧有这条轴线）
    ctx.strokeStyle = 'rgba(128, 128, 128, 0.45)';
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(padLeft, padTop);
    ctx.lineTo(padLeft, baseY);
    ctx.stroke();
    // 点列（平滑后的数值映射到绘图区）
    const xs: number[] = [];
    const ys: number[] = [];
    for (let i = 0; i < smooth.length; i++) {
      xs.push(padLeft + (plotW * i) / (smooth.length - 1));
      ys.push(baseY - (plotH * smooth[i]) / ceiling);
    }
    // 曲线下渐变填充（顶部淡、底部浓，与参考图一致）
    const grad: CanvasGradient = ctx.createLinearGradient(0, padTop, 0, baseY);
    grad.addColorStop(0, 'rgba(0, 122, 255, 0.05)');
    grad.addColorStop(1, 'rgba(0, 122, 255, 0.85)');
    this.traceSmoothCurve(ctx, xs, ys);
    ctx.lineTo(padLeft + plotW, baseY);
    ctx.lineTo(padLeft, baseY);
    ctx.closePath();
    ctx.fillStyle = grad;
    ctx.fill();
    // 平滑曲线本体
    this.traceSmoothCurve(ctx, xs, ys);
    ctx.strokeStyle = '#007AFF';
    ctx.lineWidth = 2;
    ctx.stroke();
  }

  // ---------------- 操作 ----------------

  private togglePause(): void {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    if (task.status === TaskStatus.DOWNLOADING) {
      this.engine.pauseTask(task.id).catch((e: Error) => {
        logWarn(`暂停失败: ${e.message}`);
      });
    } else if (task.status === TaskStatus.PAUSED || task.status === TaskStatus.QUEUED) {
      this.engine.startTask(task.id).catch((e: Error) => {
        logWarn(`继续下载失败: ${e.message}`);
      });
    } else if (task.status === TaskStatus.FAILED) {
      this.retryFailedTask(task);
    }
  }

  /**
   * r401：失败任务重试分流（与 HomeTab.retryFailedTask 同规则，两处入口共用
   * RegrabHost 重抓组件）：存了来源页的失败任务先回原页面重抓新鲜
   * 直链，拿到才换链重试，拿不到就停下说明原因、不回退旧链接；其余失败
   * 任务原重试行为一字不动。r474：HLS 任务一并纳入（此前排除），候选
   * 类型由 RegrabHost 按旧链对齐。
   * r545：HLS 任务改走 retryFailedHlsTask（与 HomeTab 同规则）——带嗅探
   * 清单正文的任务直接复用正文续传（与自动重试同口径），正文不可用才
   * 转宿主嗅探 Regrab；DOM 重抓对播放器动态出链页面必然扑空，不再走。
   * 非 HLS 任务仍走下面 r401 的 DOM 重抓，一字不动。
   */
  private retryFailedTask(task: DownloadTaskInfo): void {
    if (task.isM3u8) {
      this.retryFailedHlsTask(task);
      return;
    }
    if (task.referer.length === 0 || task.referer === task.url) {
      this.engine.retryTask(task.id).catch((e: Error) => {
        logWarn(`重试失败: ${e.message}`);
      });
      return;
    }
    if (this.regrabBusy) {
      // r628：占用是暂时挡下、非本任务最终失败（刷新可能正在进行），
      // 只 toast 不发失败通知，防中途误报/与终局通知重复；已有恢复态
      // （如 400 自动重试排队中）保留不动。
      promptAction.showToast({ message: '正在刷新链接…' });
      return;
    }
    const fn: RegrabFn | null = this.regrabFn;
    if (!fn) {
      // r628：组件未就绪则本次重试无路可走，按最终失败对齐：清恢复态、
      // 红字同步原因、发失败通知（与扑空同口径）。
      this.engine.notifyRegrabFailed(task.id, '刷新组件未就绪');
      logWarn(`拿不到新鲜链接: ${task.fileName}，刷新组件未就绪，已停止重试`);
      promptAction.showToast({ message: '拿不到新鲜链接：刷新组件未就绪，已停止重试' });
      return;
    }
    this.regrabBusy = true;
    promptAction.showToast({ message: '正在刷新链接…' });
    this.engine.setRecoveryText(task.id, '正在重新拉取（刷新链接）'); // r626
    logInfo(`Regrab 刷链接，正在重新拉取: ${task.fileName}`);
    fn(task.referer, task.url).then(async (r: RegrabResult) => {
      if (r.ok) {
        await this.engine.updateTaskUrl(task.id, r.newUrl);
        logInfo(`重试前已刷新直链: ${task.fileName} ${maskUrlPassword(r.newUrl)}`);
        this.engine.retryTask(task.id).catch((e: Error) => {
          logWarn(`重试失败: ${e.message}`);
        });
      } else {
        this.engine.notifyRegrabFailed(task.id, r.reason); // r627：扑空清恢复态+失败通知
        logWarn(`拿不到新鲜链接: ${task.fileName}，${r.reason}，已停止重试`);
        promptAction.showToast({ message: `拿不到新鲜链接：${r.reason}，已停止重试` });
      }
    }).catch((e: Error) => {
      this.engine.notifyRegrabFailed(task.id, '刷新出错'); // r627
      logWarn(`拿不到新鲜链接: ${task.fileName}，${e.message}，已停止重试`);
      promptAction.showToast({ message: '拿不到新鲜链接：刷新出错，已停止重试' });
    }).finally(() => {
      // r751：updateTaskUrl 与 retryTask 都落定后才释放互斥
      this.regrabBusy = false;
    });
  }

  /**
   * r545：HLS 失败任务的手动重试（与 HomeTab.retryFailedHlsTask 同规则）：
   * 落库有可用嗅探清单正文 → 直接 retryTask 复用正文续传（自动重试
   * 同口径）；正文不可用且有来源页 → 转宿主嗅探 Regrab（宿主载入来源
   * 页、捕获播放器实际发出的清单正文），落账后重试；两段都拿不到才
   * 按失败口径收尾，日志写明两段各自结果。
   */
  private retryFailedHlsTask(task: DownloadTaskInfo): void {
    this.engine.getStoredPlaylistText(task.id).then(async (body: string) => {
      const trimmed: string = body.trim();
      const usable: boolean = trimmed.startsWith('#EXTM3U') &&
        (trimmed.indexOf('#EXTINF') >= 0 || trimmed.indexOf('#EXT-X-STREAM-INF') >= 0);
      if (usable) {
        logInfo(`重试：复用嗅探清单正文续传（跳过 Regrab）: ${task.fileName}`);
        this.engine.retryTask(task.id).catch((e: Error) => {
          logWarn(`重试失败: ${e.message}`);
        });
        return;
      }
      const why: string = body.length === 0 ? '正文缺失' : '正文形状异常';
      if (task.referer.length === 0 || task.referer === task.url) {
        // 没有来源页可回：与现行口径一致，直接重试（无正文的任务由
        // 下载器现拉清单）
        this.engine.retryTask(task.id).catch((e: Error) => {
          logWarn(`重试失败: ${e.message}`);
        });
        return;
      }
      if (this.regrabBusy) {
        // r628：占用为暂时挡下，非最终失败，只 toast 不发失败通知
        promptAction.showToast({ message: '正在刷新链接…' });
        return;
      }
      if (CdpPassiveSniffer.hasActiveSession()) {
        // 宿主嗅探要载入来源页，会顶掉正在跑的旁听会话——先停下说明。
        // r628：旁听占用同为暂时挡下（稍后可重试），不发失败通知、
        // 不动已有恢复态，防误报/重复通知。
        logWarn(`拿不到新鲜链接: ${task.fileName}，存量清单不可用（${why}），旁听会话进行中未做宿主嗅探，已停止重试`);
        promptAction.showToast({ message: '拿不到新鲜链接：旁听会话进行中，稍后再试' });
        return;
      }
      this.regrabBusy = true;
      promptAction.showToast({ message: '正在刷新链接…' });
      this.engine.setRecoveryText(task.id, '正在重新拉取（刷新清单）'); // r626
      logInfo(`重试：存量清单不可用（${why}），转宿主嗅探 Regrab，正在重新拉取: ${task.fileName}`);
      // r628：try 只罩刷新清单阶段（宿主嗅探+落账）——只有这一段抛错
      // 才算「刷新清单出错」发失败通知；读存量正文阶段的抛错走外层
      // catch，不误发（此前外层 catch 罩全程）。
      try {
        const cap: CapturedPlaylist | null = await CdpFetcher.capturePlaylistViaHost(task.referer);
        if (cap) {
          await this.engine.updateTaskPlaylist(task.id, cap.url, cap.text);
          logInfo(`重试前已刷新清单: ${task.fileName} ${maskUrlPassword(cap.url)}`);
          this.engine.retryTask(task.id).catch((e: Error) => {
            logWarn(`重试失败: ${e.message}`);
          });
        } else {
          this.engine.notifyRegrabFailed(task.id, '宿主嗅探未捕获到清单'); // r627：扑空清恢复态+失败通知
          logWarn(`拿不到新鲜链接: ${task.fileName}，存量清单不可用（${why}），宿主嗅探未捕获到清单，已停止重试`);
          promptAction.showToast({ message: '拿不到新鲜链接：宿主嗅探未捕获到清单，已停止重试' });
        }
      } catch (e) {
        // r627：宿主嗅探/落账抛异常清恢复态回红字+失败通知（与非 HLS 一致）
        this.engine.notifyRegrabFailed(task.id, `刷新清单出错：${(e as Error).message}`);
        logWarn(`重试失败: ${(e as Error).message}`);
      } finally {
        // r751：刷新清单、落账、重试都落定后才释放互斥
        this.regrabBusy = false;
      }
    }).catch((e: Error) => {
      // r628：读存量清单正文阶段抛错——尚未进入刷新，不发「刷新清单
      // 出错」失败通知、不动恢复态，只记日志说明。
      logWarn(`读取存量清单失败，未做刷新: ${task.fileName}，${e.message}`);
    });
  }

  private async openFile(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    // r751：只认本任务登记且指纹有效的转码/音频产物，不按同名猜（防打开别人文件）
    let path: string = this.validArtifactPath(task, 'converted');
    if (path.length === 0) {
      path = this.validArtifactPath(task, 'audio');
    }
    if (path.length === 0) {
      path = task.filePath;
    }
    const name: string = path.substring(path.lastIndexOf('/') + 1);
    const lower: string = name.toLowerCase();
    const hardToOpen: boolean = lower.endsWith('.flv') ||
      lower.endsWith('.rmvb') || lower.endsWith('.vob');
    if (hardToOpen) {
      promptAction.showToast({ message: '这个格式系统多半播不了，正在转成 MP4，转好后点“打开”即可播放' });
      this.convertToMp4();
      return;
    }
    // r295：视频改走内置播放器（长按快进/快退、横竖屏）。
    // r568：.ts/.m2ts 不再强制先转码——与首页/文件页同路直接进内置播放器
    // （系统无 .ts 关联时至少应用内能播）；转 MP4 改走基本信息区的显式按钮。
    if (MediaHelper.isVideoFile(name)) {
      // r296：详情页打开不建队列，只放单条；同时整表覆盖持有者，防止别处入口的旧队列串入
      const single: PlayerQueueItem = { filePath: path, fileName: name };
      PlayerQueue.set([single]);
      NavStore.push('VideoPlayer', { filePath: path, fileName: name });
      return;
    }
    const pubDir: string = await PublicDownloadDir.ensurePublicDirPath(context);
    if (pubDir.length > 0 && path.startsWith(pubDir + '/')) {
      const opened: boolean = await MediaHelper.openPublicFile(context, path, name);
      if (!opened) {
        promptAction.showToast({ message: '打不开这个文件（没有能打开它的应用）' });
      }
      return;
    }
    const ok: boolean = await MediaHelper.openFile(context, path, name);
    if (!ok) {
      promptAction.showToast({ message: '未能打开这个文件：文件未导出，请重试' });
    }
  }

  private async exportFile(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    // r751：同 openFile，只导出本任务登记的产物；种类决定导出后登记方式
    let src: string = this.validArtifactPath(task, 'converted');
    let kind: string = 'converted';
    if (src.length === 0) {
      src = this.validArtifactPath(task, 'audio');
      kind = 'audio';
    }
    if (src.length === 0) {
      src = task.filePath;
      kind = 'primary';
    }
    const fileName: string = src.substring(src.lastIndexOf('/') + 1);
    const base: string = await PublicDownloadDir.ensurePublicDirPath(context);
    if (base.length > 0 && src.startsWith(base + '/')) {
      promptAction.showToast({ message: `已在系统下载目录：${src}` });
      return;
    }
    let path: string = '';
    let cancelled = false;
    if (base.length > 0) {
      const res: PublicExportResult = await MediaHelper.exportToPublicDir(context, src, fileName);
      path = res.path;
      cancelled = res.cancelled;
    }
    if (path.length > 0) {
      if (kind === 'primary') {
        await this.engine.repointTaskFile(task.id, path);
      } else {
        await this.engine.recordTaskArtifact(task.id, path, kind);
      }
      promptAction.showToast({ message: `已导出到 ${path}` });
      return;
    }
    if (cancelled) {
      promptAction.showToast({ message: '导出未完成' });
      return;
    }
    const savedUri: string = await MediaHelper.exportViaSavePicker(context, src, fileName);
    if (savedUri.length > 0) {
      const savedPath: string = MediaHelper.fileUriToPath(savedUri);
      const finalPath: string = savedPath.length > 0 ? savedPath : savedUri;
      if (kind === 'primary') {
        await this.engine.repointTaskFile(task.id, finalPath);
      } else {
        await this.engine.recordTaskArtifact(task.id, finalPath, kind);
      }
      promptAction.showToast({ message: `已导出到 ${finalPath}` });
      return;
    }
    promptAction.showToast({ message: '导出未完成' });
  }

  private async convertToMp4(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task || this.converting) {
      return;
    }
    if (task.filePath.toLowerCase().endsWith('.mp4')) {
      promptAction.showToast({ message: '源文件已是 MP4，无需转码' });
      return;
    }
    const dst: string = this.uniqueArtifactDst(task, this.artifactDstPath(task.filePath, '.mp4'));
    if (dst.length === 0) {
      promptAction.showToast({ message: '同名文件太多，无法生成 MP4 文件' });
      return;
    }
    this.converting = true;
    this.convertingText = '正在转成 MP4…';
    this.convertingPercent = 0;
    try {
      const dstTmp: string = `${TempDirs.taskTempDir(task)}/transcode.mp4`; // r631
      await MediaConverter.convertToMp4(task.filePath, dstTmp,
        (dstSize: number, srcSize: number, elapsedMs: number) => {
          const pct: number = srcSize > 0 ? Math.min(99, Math.floor((dstSize / srcSize) * 100)) : 0;
          this.convertingPercent = pct;
          this.convertingText = `转 MP4 中… 已出 ${formatSize(dstSize)} · 用时 ${Math.floor(elapsedMs / 1000)}s`;
        });
      TempDirs.moveTo(dstTmp, dst);
      await this.engine.recordTaskArtifact(task.id, dst, 'converted');
      this.convertingPercent = 100;
      this.convertingText = '转码完成';
      promptAction.showToast({ message: `已转成 MP4：${dst}` });
      setTimeout(() => {
        this.converting = false;
      }, 2000);
    } catch (e) {
      this.converting = false;
      promptAction.showToast({ message: `转码失败: ${(e as Error).message}` });
    }
  }

  private async extractAudio(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task || this.converting) {
      return;
    }
    if (task.filePath.toLowerCase().endsWith('.m4a')) {
      promptAction.showToast({ message: '源文件已是 M4A，无需提取音频' });
      return;
    }
    const dst: string = this.uniqueArtifactDst(task, this.artifactDstPath(task.filePath, '.m4a'));
    if (dst.length === 0) {
      promptAction.showToast({ message: '同名文件太多，无法生成音频文件' });
      return;
    }
    const dstTmp: string = `${TempDirs.taskTempDir(task)}/extract.m4a`; // r631
    this.converting = true;
    this.convertingPercent = 0;
    this.convertingText = '正在提取音频…';
    try {
      await MediaConverter.extractAudio(task.filePath, dstTmp,
        (dstSize: number, srcSize: number, elapsedMs: number) => {
          const pct: number = srcSize > 0 ? Math.min(99, Math.floor((dstSize / srcSize) * 100)) : 0;
          this.convertingPercent = pct;
          this.convertingText = `提音频中… 已出 ${formatSize(dstSize)} · 用时 ${Math.floor(elapsedMs / 1000)}s`;
        });
      TempDirs.moveTo(dstTmp, dst);
      await this.engine.recordTaskArtifact(task.id, dst, 'audio');
      this.convertingPercent = 100;
      this.convertingText = '提取完成';
      promptAction.showToast({ message: `音频已提取：${dst}` });
      setTimeout(() => {
        this.converting = false;
      }, 2000);
    } catch (e) {
      this.converting = false;
      promptAction.showToast({ message: `提取失败: ${(e as Error).message}` });
    }
  }

  private isVideoFile(): boolean {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return false;
    }
    const lower: string = task.fileName.toLowerCase();
    return lower.endsWith('.mp4') || lower.endsWith('.mkv') || lower.endsWith('.ts') ||
      lower.endsWith('.mov') || lower.endsWith('.flv') || lower.endsWith('.webm') ||
      lower.endsWith('.m2ts');
  }

  private openDeleteConfirm(): void {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    this.showDeleteConfirm = true;
    this.deleteConfirmController = new CustomDialogController({
      builder: DeleteConfirmDialog({
        taskName: task.fileName,
        onConfirm: () => {
          this.closeDeleteConfirm();
          // r618：先删相册副本，未删掉（弹窗取消等）保留任务不退出
          this.deleteWithGallery(task).catch((e: Error) => {
            promptAction.showToast({ message: `删除失败：${e.message}` });
          });
        },
        onDismiss: () => {
          this.showDeleteConfirm = false;
        }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.deleteConfirmController.open();
  }

  private closeDeleteConfirm(): void {
    this.showDeleteConfirm = false;
    this.deleteConfirmController?.close();
  }

  private async deleteWithGallery(task: DownloadTaskInfo): Promise<void> {
    if (this.deleteBusy || this.deleteExitDone) {
      return;
    }
    this.deleteBusy = true;
    try {
      if (task.filePath.length > 0) {
        let failed: string[] = [];
        try {
          const res = await MediaHelper.deleteGalleryCopies([task.filePath],
            getContext(this) as common.UIAbilityContext);
          failed = res.failedPaths;
        } catch (e) {
          failed = [task.filePath];
        }
        if (failed.length > 0) {
          promptAction.showToast({ message: '相册副本未删除，已保留任务' });
          return;
        }
      }
      // r751：等删除真正落定，失败留在本页提示，不假装已删
      await this.engine.deleteTask(task.id);
      this.exitAfterDelete();
    } catch (e) {
      logWarn(`删除任务失败: ${task.fileName}，${(e as Error).message || ''}`);
      promptAction.showToast({ message: '删除任务失败，请重试' });
    } finally {
      this.deleteBusy = false;
    }
  }

  // ---------------- r491：下载设置（限速/定时）与 MD5 校验 ----------------

  /** r491：详情页「设置限速」——与首页长按菜单同一个弹窗 */
  private openSpeedLimitDialog(): void {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    this.speedLimitController?.close();
    this.speedLimitController = new CustomDialogController({
      builder: SpeedLimitDialog({
        currentKBps: task.speedLimitKBps,
        isHls: task.isM3u8,
        onConfirm: (kbps: number) => {
          this.speedLimitController?.close();
          this.engine.setTaskSpeedLimit(task.id, kbps).then(() => {
            promptAction.showToast({ message: kbps > 0 ? `已限速 ${kbps} KB/s` : '已取消限速' });
          }).catch((e: Error) => {
            logWarn(`设置限速失败: ${e.message}`);
          });
        },
        onDismiss: () => {
        }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.speedLimitController.open();
  }

  /** r491：详情页「定时开始」——系统日期时间选择器（与首页菜单同口径） */
  private openSchedulePicker(): void {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    const now: Date = new Date();
    DatePickerDialog.show({
      start: now,
      selected: new Date(now.getTime() + 60 * 60 * 1000),
      showTime: true,
      useMilitaryTime: true,
      onDateAccept: (value: Date) => {
        const at: number = value.getTime();
        if (at <= Date.now()) {
          promptAction.showToast({ message: '所选时间已过，请选一个未来的时间' });
          return;
        }
        this.engine.setTaskSchedule(task.id, at).then((ok: boolean) => {
          promptAction.showToast({
            message: ok ? `已定时：${formatScheduleTime(at)} 开始下载` : '该任务当前状态不能设定时'
          });
        }).catch((e: Error) => {
          logWarn(`设定时失败: ${e.message}`);
        });
      }
    });
  }

  /** r491：流式计算本任务文件的 MD5（HashUtil 增量摘要、1MB 分块，大文件不整读入内存） */
  private async computeMd5(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task || this.md5Busy) {
      return;
    }
    this.md5Busy = true;
    this.md5Progress = 0;
    // r751：重算先清旧摘要与结论，失败/取消后旧值不复活参与比对
    this.md5Value = '';
    this.md5Verdict = '';
    const control: HashControl = new HashControl();
    this.hashControl = control;
    try {
      const value: string = await HashUtil.hashFile(task.filePath, 'MD5',
        (done: number, total: number) => {
          this.md5Progress = total > 0 ? Math.floor((done / total) * 100) : 100;
        }, control);
      this.md5Value = value;
      this.md5Progress = 100;
    } catch (e) {
      if ((e as Error).message === HASH_CANCELLED) {
        promptAction.showToast({ message: '已取消计算' });
      } else {
        logWarn(`MD5 计算失败: ${(e as Error).message}`);
        promptAction.showToast({ message: `计算失败: ${(e as Error).message}` });
      }
    } finally {
      this.md5Busy = false;
      this.hashControl = null;
    }
  }

  /** r491：取消在途的 MD5 计算（下一块边界生效） */
  private cancelMd5(): void {
    if (this.hashControl) {
      this.hashControl.cancelled = true;
    }
  }

  /** r491：把算出的 MD5 与用户粘贴的期望值比对（忽略大小写与空格） */
  private compareMd5(): void {
    if (this.md5Value.length === 0) {
      return;
    }
    this.md5Verdict = HashUtil.matches(this.md5Value, this.md5Expected) ? 'match' : 'mismatch';
  }

  // ---------------- 渲染 ----------------

  /** 信息行一律内联在 build 里（不用 @Builder 传值）：华为官方口径
   * @Builder 默认按值传参，状态变量变化不引起 Builder 内 UI 刷新
   * （HomeTab 速度行同病实证）。2026-12-20 两轮真机冻结：先 HdsListItemCard
   * SuffixText 不采纳新值，改普通 Row 后仍经 infoRow(label,value) 按值
   * 传参冻结在进页瞬间；进度条/页眉按钮内联在 build 故能动。内联后
   * 值随 @State task 整体替换（clone 后赋值）每秒/每事件重算。 */

  @Builder
  private actionButton(label: string, isDanger: boolean, action: () => void) {
    Button(label).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 16, right: 16 }).height(36).borderRadius(18).fontSize(13)
      /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass())
      .fontColor(isDanger ? Color.Red : Theme.text()).backgroundEffect(Theme.glassEffect())
      .onClick(action)
  }

  build() {
    Column() {
      // 顶部栏：标题 + 右侧操作（r290：返回按钮已按用户要求删除，退出走导航侧滑返回）
      Row({ space: 8 }) {
        Text('任务详情').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        if (this.task) {

          if (this.task!.status === TaskStatus.DOWNLOADING) {
            this.actionButton('暂停', false, () => {
              this.togglePause();
            })
          } else if (this.task!.status === TaskStatus.PAUSED || this.task!.status === TaskStatus.QUEUED) {
            this.actionButton('继续', false, () => {
              this.togglePause();
            })
          } else if (this.task!.status === TaskStatus.FAILED) {
            this.actionButton('重试', false, () => {
              this.togglePause();
            })
          } else if (this.task!.status === TaskStatus.COMPLETED) {
            this.actionButton('打开', false, () => {
              this.openFile();
            })
            this.actionButton('导出', false, () => {
              this.exportFile();
            })
          }
          this.actionButton('删除', true, () => {
            this.openDeleteConfirm();
          })
        }
      }.padding({ left: 16, right: 16, top: Math.max(this.topInsetVp, 36) + 56, bottom: 8 }).width('100%')

      if (!this.task) {
        Text('加载中…').fontSize(15).fontColor(Theme.text())
          .layoutWeight(1).textAlign(TextAlign.Center)
      } else {

        Scroll() {
          Column({ space: 12 }) {
            // 基本信息
            Column() {
              Text('基本信息').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                .margin({ bottom: 4 })
              Row() {
                Text('文件名').fontSize(14).fontColor(Theme.muted()).width(96)
                Text(this.task!.fileName).fontSize(14).fontColor(Theme.text()).layoutWeight(1)
                  .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
              }.width('100%').padding({ top: 4, bottom: 4 })
              Row({ space: 8 }) {
                Text('状态').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                Text((this.task!.recoveryText.length > 0 && this.task!.status !== TaskStatus.DOWNLOADING) ? this.task!.recoveryText : (audioStageText(this.task!).length > 0 ? audioStageText(this.task!) : statusText(this.task!.status))).fontSize(16).fontColor(Theme.muted())
              }.width('100%').padding({ top: 13, bottom: 13 })
              Row({ space: 8 }) {
                Text('文件大小').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                Text(this.task!.totalSize > 0 ? formatSize(this.task!.totalSize) : '未知').fontSize(16).fontColor(Theme.muted())
              }.width('100%').padding({ top: 13, bottom: 13 })
              Row({ space: 8 }) {
                Text('已下载').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                Text(`${formatSize(this.displayDownloadedBytes())}（${this.progressPercent()}%）`).fontSize(16).fontColor(Theme.muted())
              }.width('100%').padding({ top: 13, bottom: 13 })
              Row({ space: 8 }) {
                Text('下载速度').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                Text(this.task!.status === TaskStatus.DOWNLOADING && this.task!.speed > 0 ? `${formatSize(this.task!.speed)}/s` : '—').fontSize(16).fontColor(Theme.muted())
              }.width('100%').padding({ top: 13, bottom: 13 })
              Row({ space: 8 }) {
                Text('预计剩余').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                Text(this.etaText()).fontSize(16).fontColor(Theme.muted())
              }.width('100%').padding({ top: 13, bottom: 13 })
              Row({ space: 8 }) {
                Text('分块大小').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                Text(this.hlsGridTotal() > 0 ? (this.task!.hlsDoneSegments > 0 && this.task!.hlsBytesDone > 0 ? formatSize(Math.round(this.task!.hlsBytesDone / this.task!.hlsDoneSegments)) : '—') : (this.chunkSize() > 0 ? formatSize(this.chunkSize()) : '—')).fontSize(16).fontColor(Theme.muted())
              }.width('100%').padding({ top: 13, bottom: 13 })
              Row({ space: 8 }) {
                Text('分块数').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                Text(this.hlsGridTotal() > 0 ? `${this.hlsGridTotal()} 片` : (this.chunkCount() > 0 ? `${this.chunkCount()} 块` : '—')).fontSize(16).fontColor(Theme.muted())
              }.width('100%').padding({ top: 13, bottom: 13 })
              Row({ space: 8 }) {
                Text('连接数').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                Text(`${SettingsStore.getInstance().aria2MaxConnectionPerServer}`).fontSize(16).fontColor(Theme.muted())
              }.width('100%').padding({ top: 13, bottom: 13 })
              Row() {
                Text('保存路径').fontSize(14).fontColor(Theme.muted()).width(96)
                Text(this.task!.filePath).fontSize(14).fontColor(Theme.text()).layoutWeight(1)
                  .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
              }.width('100%').padding({ top: 4, bottom: 4 })
              Row() {
                Text('下载链接').fontSize(14).fontColor(Theme.muted()).width(96)
                Text(maskUrlPassword(this.task!.url)).fontSize(14).fontColor(Theme.text()).layoutWeight(1)
                  .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
              }.width('100%').padding({ top: 4, bottom: 4 })
              Progress({ value: this.progressPercent(), total: 100, type: ProgressType.Linear })
                .width('100%').margin({ top: 8 })
              // 提音频（仅已完成视频任务）：转码进度
              if (this.task!.status === TaskStatus.COMPLETED && this.isVideoFile()) {
                Row({ space: 8 }) {
                  // r568：显式重新转封装入口——下载完成自动转 MP4 失败留下的
                  // .ts（如 FC2 Invalid data）可在此重试（带裁坏头容错）
                  this.actionButton('转 MP4', false, () => {
                    this.convertToMp4();
                  })
                  this.actionButton('提音频', false, () => {
                    this.extractAudio();
                  })
                  if (this.converting) {
                    Text(this.convertingText).fontSize(12).fontColor(Theme.muted()).layoutWeight(1)
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                }.width('100%').margin({ top: 8 })
                if (this.converting) {
                  Progress({ value: this.convertingPercent, total: 100, type: ProgressType.Linear })
                    .width('100%')
                }
              } else if (this.converting) {
                Text(this.convertingText).fontSize(12).fontColor(Theme.muted())
                Progress({ value: this.convertingPercent, total: 100, type: ProgressType.Linear })
                  .width('100%')
              }
            }.padding(16).width('100%')
            .backgroundColor(Theme.surface()).borderRadius(12)

            // r491：下载设置（限速 / 定时开始）——已完成/已取消任务不再显示
            if (this.task!.status === TaskStatus.DOWNLOADING || this.task!.status === TaskStatus.PAUSED ||
              this.task!.status === TaskStatus.QUEUED || this.task!.status === TaskStatus.FAILED) {
              Column() {
                Text('下载设置').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                  .margin({ bottom: 4 })
                Row({ space: 8 }) {
                  Text('限速').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                  Text(this.task!.speedLimitKBps > 0 ? `${this.task!.speedLimitKBps} KB/s` : '不限速').fontSize(16).fontColor(Theme.muted())
                }.width('100%').padding({ top: 13, bottom: 13 })
                Row({ space: 8 }) {
                  Text('定时开始').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
                  Text(this.task!.scheduledAt > Date.now() ? formatScheduleTime(this.task!.scheduledAt) : '未设置').fontSize(16).fontColor(Theme.muted())
                }.width('100%').padding({ top: 13, bottom: 13 })
                Row({ space: 8 }) {
                  this.actionButton('设置限速', false, () => {
                    this.openSpeedLimitDialog();
                  })
                  if (this.task!.status === TaskStatus.PAUSED || this.task!.status === TaskStatus.QUEUED ||
                    this.task!.status === TaskStatus.FAILED) {
                    if (this.task!.scheduledAt > Date.now()) {
                      this.actionButton('取消定时', false, () => {
                        this.engine.clearTaskSchedule(this.task!.id).then(() => {
                          promptAction.showToast({ message: '已取消定时' });
                        }).catch((e: Error) => {
                          logWarn(`取消定时失败: ${e.message}`);
                        });
                      })
                    } else {
                      this.actionButton('定时开始', false, () => {
                        this.openSchedulePicker();
                      })
                    }
                  }
                }.width('100%').margin({ top: 8 })
              }.padding(16).width('100%')
              .backgroundColor(Theme.surface()).borderRadius(12)
            }

            // r491：文件校验（MD5）——仅已完成任务
            if (this.task!.status === TaskStatus.COMPLETED) {
              Column() {
                Text('文件校验').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                  .margin({ bottom: 4 })
                if (this.md5Busy) {
                  Row({ space: 8 }) {
                    Text(`计算中 ${this.md5Progress}%`).fontSize(13).fontColor(Theme.muted()).layoutWeight(1)
                    this.actionButton('取消', false, () => {
                      this.cancelMd5();
                    })
                  }.width('100%')
                  Progress({ value: this.md5Progress, total: 100, type: ProgressType.Linear })
                    .width('100%').margin({ top: 8 })
                } else {
                  Row({ space: 8 }) {
                    this.actionButton('计算 MD5', false, () => {
                      this.computeMd5().catch((e: Error) => {
                        logWarn(`MD5 计算异常: ${e.message}`);
                      });
                    })
                    if (this.md5Value.length > 0) {
                      Text(this.md5Value).fontSize(12).fontColor(Theme.text()).layoutWeight(1)
                        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                  }.width('100%')
                }
                if (this.md5Value.length > 0 && !this.md5Busy) {
                  Row({ space: 8 }) {
                    TextInput({ placeholder: '粘贴期望的 MD5 值', text: this.md5Expected })
                      .height(36).borderRadius(18).padding({ left: 14, right: 14 }).layoutWeight(1)
                      .backgroundColor(Theme.inputBg())
                      .placeholderColor('#8E8E93').fontColor(Theme.text()).fontSize(13)
                      .onChange((v: string) => {
                        this.md5Expected = v;
                        this.md5Verdict = '';
                      })
                    this.actionButton('比对', false, () => {
                      this.compareMd5();
                    })
                  }.width('100%').margin({ top: 8 })
                  if (this.md5Verdict === 'match') {
                    Text('✓ 一致，文件完整').fontSize(13).fontColor('#34C759').margin({ top: 8 })
                  } else if (this.md5Verdict === 'mismatch') {
                    Text('✗ 不一致，文件可能损坏或期望值填错').fontSize(13).fontColor(Color.Red).margin({ top: 8 })
                  }
                }
              }.padding(16).width('100%')
              .backgroundColor(Theme.surface()).borderRadius(12)
            }

            // 下载速度折线图
            Column() {
              Row() {
                Text('下载速度').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                  .layoutWeight(1)
              }.width('100%')
              Canvas(this.chartCtx)
                .width('100%').height(180)
                .onReady(() => {
                  this.drawSpeedChart();
                })
                .onAreaChange((oldArea: Area, newArea: Area) => {
                  // r385：Area 的宽高单位是 vp（SDK units.d.ts），Canvas 2D 坐标也是 vp，
                  // 直接用原值；此前 vp2px 再乘一次密度，图形被放大、画到画布外被裁掉。
                  const w: number = newArea.width as number;
                  const h: number = newArea.height as number;
                  if (w !== this.chartWidthPx || h !== this.chartHeightPx) {
                    this.chartWidthPx = w;
                    this.chartHeightPx = h;
                    this.drawSpeedChart();
                  }
                })
              Text(`单位： MB/s · 记录数： ${this.speedSamples.length}`).fontSize(12).fontColor(Theme.muted())
                .alignSelf(ItemAlign.Start).margin({ top: 8 })
            }.padding(16).width('100%')
            .backgroundColor(Theme.surface()).borderRadius(12)

            // 下载分块网格
            Column() {
              Row() {
                Text('下载分块').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                  .layoutWeight(1)
                Text(this.gridCellCount() > 0
                  ? (this.hlsGridTotal() > 0
                    ? `共 ${this.hlsGridTotal()} 个分片 · 已完成约 ${this.progressPercent()}%`
                    : `共 ${this.chunkCount()} 块 · 已完成约 ${this.progressPercent()}%`)
                  : '未知大小').fontSize(12).fontColor(Theme.muted())
              }.width('100%')
              if (this.gridCellCount() > 0) {
                Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                  ForEach(this.gridIndices(),
                    (i: number) => {
                      Column()
                        .width(10).height(10).borderRadius(2)
                        .backgroundColor(i < this.gridFilledCount() ? '#007AFF' : (Theme.isDark() ? '#3A3A3C' : '#D1D1D6'))
                        .margin(2)
                    })
                }.width('100%').margin({ top: 8 })
              } else {
                Text('文件大小未知，无法显示分块').fontSize(13).fontColor(Theme.muted())
                  .margin({ top: 8 })
              }
              Text(this.hlsGridTotal() > 0
                ? '分块按分片显示（蓝=已下载分片，真实状态）'
                : '分块按已下载比例填充（Aria2 不上报逐块状态，近似显示）')
                .fontSize(12).fontColor(Theme.muted()).margin({ top: 8 })
            }.padding(16).width('100%')
            .backgroundColor(Theme.surface()).borderRadius(12)
          }.padding({ left: 16, right: 16, bottom: 24 })
        }.layoutWeight(1).width('100%').edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true }) // r885 云测滑动边界
      }

      // r401：失败重试重抓直链的隐藏 Web 宿主（常驻挂载，Web 自带 position
      // 绝对定位脱离布局流，透明不接手势，用户看不见）
      RegrabHost({
        registerRegrab: (fn: RegrabFn) => {
          this.regrabFn = fn;
        }
      })
    }.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
