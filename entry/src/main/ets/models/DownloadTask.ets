/**
 * 下载任务数据模型（原创实现）
 * 对应原 1DM 的 downloads / threads 两张表，按鸿蒙 relationalStore 重新设计。
 */

/** 任务状态 */
export enum TaskStatus {
  /** 已入队，等待开始 */
  QUEUED = 0,
  /** 下载中 */
  DOWNLOADING = 1,
  /** 已暂停 */
  PAUSED = 2,
  /** 已完成 */
  COMPLETED = 3,
  /** 失败（可重试） */
  FAILED = 4,
  /** 已取消 */
  CANCELED = 5
}

/** 单个分段的状态 */
export enum SegmentStatus {
  PENDING = 0,
  DOWNLOADING = 1,
  DONE = 2,
  FAILED = 3
}

/** 分段信息：一段连续字节区间 */
export class SegmentInfo {
  index: number = 0;
  /** 区间起始字节（含） */
  start: number = 0;
  /** 区间结束字节（含） */
  end: number = 0;
  /** 该段已下载字节数 */
  downloaded: number = 0;
  status: SegmentStatus = SegmentStatus.PENDING;
  /** 连续失败次数 */
  failCount: number = 0;

  constructor(index: number, start: number, end: number) {
    this.index = index;
    this.start = start;
    this.end = end;
  }

  /** 该段总长度 */
  get size(): number {
    return this.end - this.start + 1;
  }

  /** 该段剩余未下载字节数 */
  get remaining(): number {
    return this.size - this.downloaded;
  }
}

/** 下载任务 */
export class DownloadTaskInfo {
  /** 任务 id（时间戳 + 随机后缀） */
  id: string = '';
  url: string = '';
  fileName: string = '';
  /** 本地保存的完整路径 */
  filePath: string = '';
  /** 文件总大小（字节），-1 表示未知 */
  totalSize: number = -1;
  /** 已下载字节数 */
  downloadedSize: number = 0;
  status: TaskStatus = TaskStatus.QUEUED;
  /**
   * r717：细粒度流式下载控制标志（运行时字段，不落库）。
   * 下载器在每块 dataReceive 回调里读这两个标志，实现毫秒级暂停/取消响应，
   * 不再等 4MB 分片边界。由 DownloadEngine.pauseTask/cancelTask 置位。
   */
  isPaused: boolean = false;
  isCanceled: boolean = false;
  /** 当前速度（字节/秒） */
  speed: number = 0;
  /** 创建时间（毫秒时间戳） */
  createdAt: number = 0;
  /** 失败原因 */
  errorMessage: string = '';
  /** 转码失败原因（空 = 没失败过）：下载完成后自动/手动转 MP4 失败时写在这里，任务卡片上红字显示 */
  transcodeError: string = '';
  /** 转码进度（0-99，-1 = 没在转码）；运行时字段，不落库 */
  transcodeProgress: number = -1;
  /** r925：抖音观测 traceId（派发层写入，运行时字段不落库；重启续下为空，纯日志零行为） */
  traceId: string = '';
  /** 是否为 HLS（m3u8）任务 */
  isM3u8: boolean = false;
  /** r587：是否为 DASH（MPD）任务。运行时字段不落库——重启后按 URL 后缀/清单正文再判定 */
  isMpd: boolean = false;
  /** HLS 是否加密 */
  isM3u8Encrypted: boolean = false;
  /** HLS 解密密钥（十六进制字符串，任务完成后可清除） */
  m3u8KeyHex: string = '';
  /** HLS 解密 IV（十六进制字符串） */
  m3u8IvHex: string = '';
  /**
   * r598：YouTube 分离流的音频地址（videoOnly 任务才有）。视频流下完后引擎拉这个音频，
   * 用 FFmpeg 流复制合并进同一个 mp4，产出带声音的成品。空 = 无音频可合（普通任务）。
   * 落库：应用重启/后台续跑后仍能拿到音频地址补合并。
   */
  audioUrl: string = '';
  /** 抓取来源页地址（下载时作为 Referer 发给 CDN，很多视频站防盗链，没它会 403） */
  referer: string = '';
  /** r751：网页来源地址（抓取页 URL，落库口径待 DownloadStore 批次对齐；
   * 当前引擎仍以内存镜像 webPageSourceUrls 为准，本字段先落地供接线） */
  webPageSourceUrl: string = '';
  /** 浏览器里该地址的 Cookie（下载时带上，1DM 的做法；很多 CDN 靠它认是不是浏览器在拉流） */
  cookies: string = '';
  /** 页面请求该地址时用的原请求头（JSON 字符串，1DM 的做法：下载时原样带上） */
  additionalHeaders: string = '';
  /**
   * 嗅探时浏览器自己拉到的 m3u8 清单正文（1DM 的做法：JS hook 把响应正文传给原生）。
   * 有它就不用重新拉清单——清单那一跳最容易被 CDN 403，直接用浏览器拉到的正文最稳。
   */
  playlistText: string = '';
  /** 远端版本标识（ETag / Last-Modified）：续传时用 If-Range 校验，防止远端换文件后新旧内容拼接 */
  etag: string = '';
  lastModified: string = '';
  /** HLS 已完成的分片数（断点续传用）：重启/挂后台回来后跳过已下的分片、续写文件，不再从头截断 */
  hlsDoneSegments: number = 0;
  /**
   * HLS 续传用的清单指纹（分片数 + 首/尾分片地址 + 加密密钥地址的哈希）。
   * 清单换了内容（换变体、换 CDN、插广告分片）指纹就变，续传必须整任务重来，
   * 否则会把另一条流的数据追加到旧文件后面，产出花屏文件却显示“完成”。
   */
  hlsPlaylistKey: string = '';
  /**
   * HLS 续传用的“已落盘字节数”（不是下载进度，是真实写进文件的字节）。
   * 分片是整段写盘的，若在 writeSync 与落库之间被杀，文件末尾会有半截分片；
   * 续传前按这个值把文件截断，保证“文件内容”和“已完成分片数”严格对齐。
   */
  hlsBytesDone: number = 0;
  /**
   * r392：HLS 清单的分片总数（解析清单时落库）。内存里的分片进度表重启即失，
   * 进度条/分块图改用 已下分片 ÷ 本字段 兜底，重启后暂停态也能显示进度；
   * 0 = 还没解析过清单（未开始或老记录）。
   */
  hlsTotalSegments: number = 0;
  /** 清单正文是否已从库里加载（启动时为了省内存不读 playlist_text，用到再查） */
  playlistLoaded: boolean = false;
  /** r751：任务产物路径登记（JSON 数组字符串，落库 artifact_paths；成品只一份的归属依据） */
  artifactPathsJson: string = '[]';
  /** r751：所选画质键（落库 quality_key，空 = 未选/老记录） */
  qualityKey: string = '';
  /** r751：所选画质码率（bps，落库 quality_bandwidth，0 = 未知） */
  qualityBandwidth: number = 0;
  /** r751：所选画质高度（px，落库 quality_height，0 = 未知） */
  qualityHeight: number = 0;
  /** 分段列表（普通下载用；HLS 任务为空） */
  segments: SegmentInfo[] = [];
  /** 连续失败次数（整任务） */
  failCount: number = 0;
  /**
   * 启动时被“打断”的任务：上次退出时它还处于 下载中/排队 状态（不是用户点的暂停）。
   * 只在内存里用，不落库——用来区分“用户主动暂停”和“被关掉应用打断”，
   * 前者下次启动绝不能自动续传。初始化时由 DownloadEngine 置 true。
   */
  interruptedByRestart: boolean = false;
  /**
   * r231：因应用切到后台导致 WebView 不可用而暂停的任务（只在内存里用，不落库）。
   * 回到前台时由 EntryAbility.onForeground 自动续传；用户手动暂停的任务绝不会带这个标记。
   */
  pausedByWebView: boolean = false;
  /**
   * r473：等 aria2 会话中（运行时字段，不落库）：底层单会话串行，本任务的
   * aria2 调用还在等锁期间为 true，卡面据此显示「等待中」而非 0 速度；
   * 开始出数据、或本轮收尾（暂停/完成/失败/取消）即清。
   */
  sessionWaiting: boolean = false;
  /**
   * r543：挂起待补中（运行时字段，不落库）：任务主体分片已下完、只剩
   * 个别分片因浏览器组件在后台被分离而挂起，等回前台补抓期间为 true，
   * 卡面据此显示「等待补片」；补齐或本轮收尾（暂停/完成/失败/取消）即清。
   */
  parkedWaiting: boolean = false;
  /**
   * r616：独立音轨阶段（运行时字段，不落库）：'' = 视频下载/无分离音轨，
   * 'audio' = 拉取独立音轨分片中，'merge' = 合并音视频中。视频分片
   * 100/100 后还要下音轨+合并，卡面/通知据此切换阶段文案与阶段进度，
   * 不再满条假停。暂停/取消/失败/完成各收尾点与 sessionWaiting 同点位清；
   * 重启后为 ''，续传走 alreadyDone 路径重进音轨阶段时重新置位。
   */
  audioStage: string = '';
  /**
   * r626：恢复中文案（运行时字段，不落库）：HTTP 400 自动重试等待/
   * Regrab 刷清单/重拉阶段为「正在重新拉取…」，卡面/详情优先于
   * 「失败」显示；重试耗尽/完成/暂停/取消即清，终局才显失败。
   */
  recoveryText: string = '';
  /** r616：独立音轨已下/总分片（运行时字段，不落库；音轨整条重拉不续片） */
  audioDoneSegments: number = 0;
  audioTotalSegments: number = 0;
  /**
   * r751：直播录制中（运行时字段，不落库——反汇编无对应 DB 列）。
   * LiveRecorder 录制期间置 true、收尾清；卡面据此显示录制态。
   */
  isLiveRecording: boolean = false;
  /** r751：已录时长（秒，运行时字段，不落库）；LiveRecorder 逐片/计时更新 */
  liveRecordedSec: number = 0;
  /**
   * r491：单任务限速（KB/s，落库）；0 = 未设置（跟随全局/站点限速）。
   * 启动任务时经 Aria2Bridge 以 max-download-limit 下发（aria2 路径），
   * 非 aria2 路径由 SpeedLimiter 的单任务桶兜底（优先级 单任务 > 站点 > 全局）。
   */
  speedLimitKBps: number = 0;
  /**
   * r491：定时开始时间（毫秒时间戳，落库）；0 = 未设置。
   * 任务保持 PAUSED 态等到点：引擎运行时每 30 秒检查、启动时补跑所有已到期
   * 任务（补跑前先清本字段，防重复触发）；用户手动开始任务时也清。
   */
  scheduledAt: number = 0;
  /** Phase 1：多镜像源 URL 数组 JSON（同文件备用 CDN），默认 '[]'；调度使用留待 Phase 4 */
  mirrorUrlsJson: string = '[]';
  /** Phase 1：调度优先级（0 普通 / 1 极速优先），默认 0 */
  priority: number = 0;

  /**
   * Phase 1 rawHeadersJson：嗅探时完整请求头快照。既有 additionalHeaders
   * 语义完全相同（Referer/Origin/Cookie/UA/Sec-Fetch-* 原样 JSON 落库），
   * 故以别名映射同一存储，不双写两份。
   */
  get rawHeadersJson(): string { return this.additionalHeaders; }
  set rawHeadersJson(v: string) { this.additionalHeaders = v; }
  /** Phase 1 cleanFingerprint：清单去参指纹，即既有 hlsPlaylistKey（v2 剥签名），别名映射不双写 */
  get cleanFingerprint(): string { return this.hlsPlaylistKey; }
  set cleanFingerprint(v: string) { this.hlsPlaylistKey = v; }

  /** 浅拷贝（分段数组复制一份，段对象共用），供列表页刷新 UI 用 */
  clone(): DownloadTaskInfo {
    const c: DownloadTaskInfo = new DownloadTaskInfo();
    c.id = this.id;
    c.url = this.url;
    c.fileName = this.fileName;
    c.filePath = this.filePath;
    c.totalSize = this.totalSize;
    c.downloadedSize = this.downloadedSize;
    c.status = this.status;
    c.speed = this.speed;
    // r751（审查表 DownloadTask:215 ✅）：clone 补齐 isPaused/isCanceled
    c.isPaused = this.isPaused;
    c.isCanceled = this.isCanceled;
    c.createdAt = this.createdAt;
    c.errorMessage = this.errorMessage;
    c.transcodeError = this.transcodeError;
    c.transcodeProgress = this.transcodeProgress;
    c.traceId = this.traceId;
    c.isM3u8 = this.isM3u8;
    // r751（审查表 DownloadTask:215 ✅）：clone 补齐 isMpd
    c.isMpd = this.isMpd;
    c.isM3u8Encrypted = this.isM3u8Encrypted;
    c.m3u8KeyHex = this.m3u8KeyHex;
    c.m3u8IvHex = this.m3u8IvHex;
    c.audioUrl = this.audioUrl;
    c.referer = this.referer;
    c.webPageSourceUrl = this.webPageSourceUrl;
    c.cookies = this.cookies;
    c.additionalHeaders = this.additionalHeaders;
    c.playlistText = this.playlistText;
    c.playlistLoaded = this.playlistLoaded;
    c.interruptedByRestart = this.interruptedByRestart;
    c.pausedByWebView = this.pausedByWebView;
    c.sessionWaiting = this.sessionWaiting;
    c.parkedWaiting = this.parkedWaiting;
    c.audioStage = this.audioStage;
    c.recoveryText = this.recoveryText;
    c.audioDoneSegments = this.audioDoneSegments;
    c.audioTotalSegments = this.audioTotalSegments;
    c.isLiveRecording = this.isLiveRecording;
    c.liveRecordedSec = this.liveRecordedSec;
    c.speedLimitKBps = this.speedLimitKBps;
    c.scheduledAt = this.scheduledAt;
    c.mirrorUrlsJson = this.mirrorUrlsJson;
    c.priority = this.priority;
    c.artifactPathsJson = this.artifactPathsJson;
    c.qualityKey = this.qualityKey;
    c.qualityBandwidth = this.qualityBandwidth;
    c.qualityHeight = this.qualityHeight;
    c.etag = this.etag;
    c.lastModified = this.lastModified;
    c.hlsDoneSegments = this.hlsDoneSegments;
    c.hlsPlaylistKey = this.hlsPlaylistKey;
    c.hlsBytesDone = this.hlsBytesDone;
    c.hlsTotalSegments = this.hlsTotalSegments;
    c.segments = this.segments.slice();
    c.failCount = this.failCount;
    return c;
  }
}

/** r616：独立音轨阶段文案（卡面副标题/通知阶段共用）；非音轨阶段回空串 */
export function audioStageText(task: DownloadTaskInfo): string {
  if (task.audioStage === 'audio') {
    return task.audioTotalSegments > 0
      ? `拉取独立音轨 ${task.audioDoneSegments}/${task.audioTotalSegments}`
      : '拉取独立音轨';
  }
  if (task.audioStage === 'merge') {
    return '合并音视频中';
  }
  return '';
}

/**
 * r617：阶段直显进度（用户定版，替代 r616 权重 90/8/2）——视频段按视频
 * 分片百分比；进入独立音轨段进度条直接切换为音轨进度（已下/总音轨片），
 * 合并段固定 99，完成才 100。卡面/详情/通知三处共用，口径一致。
 * 音轨总数未解析出时回 0（文案「拉取独立音轨」无片数，条从 0 起涨）。
 */
export function stageHlsPercent(task: DownloadTaskInfo, videoPercent: number): number {
  if (task.audioStage === 'merge') {
    return 99;
  }
  if (task.audioStage === 'audio') {
    if (task.audioTotalSegments > 0) {
      return Math.min(100, Math.max(0,
        (task.audioDoneSegments / task.audioTotalSegments) * 100));
    }
    return 0;
  }
  return videoPercent;
}

/** 进度回调事件 */
export class ProgressEvent {
  taskId: string = '';
  downloadedSize: number = 0;
  totalSize: number = -1;
  speed: number = 0;
  status: TaskStatus = TaskStatus.DOWNLOADING;

  constructor(taskId: string, downloadedSize: number, totalSize: number, speed: number, status: TaskStatus) {
    this.taskId = taskId;
    this.downloadedSize = downloadedSize;
    this.totalSize = totalSize;
    this.speed = speed;
    this.status = status;
  }
}
