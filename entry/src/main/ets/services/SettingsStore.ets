/**
 * 设置存储（原创实现）
 * 基于 @ohos.data.preferences，保存全部用户偏好：浏览器、下载、拦截、限速、主题等。
 * 对应原 1DM 的设置体系（除 BT 相关外）：UA、线程数、仅 Wi-Fi、嗅探、广告拦截、
 * 限速（全局/按站点）、主题、隐私模式、桌面模式、密码保存、Cloudflare 修复、剪贴板检测。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

/** 浏览器默认 UA（现代 Chrome 131 移动版；ArkWeb 自带 UA 太旧，谷歌会报“浏览器已不再受支持”） */
export const DEFAULT_USER_AGENT: string =
  'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

/** 桌面模式 UA（桌面版 Chrome） */
export const DESKTOP_USER_AGENT: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/** 主题模式 */
export type ThemeMode = 'light' | 'dark' | 'system';

/** 搜索引擎 */
export class SearchEngine {
  name: string = '';
  /** 搜索地址，%s 会被换成搜索词 */
  searchUrl: string = '';
  /** 搜索建议地址，%s 会被换成输入词（空 = 不提供建议） */
  suggestUrl: string = '';
  constructor(name: string, searchUrl: string, suggestUrl: string = '') {
    this.name = name;
    this.searchUrl = searchUrl;
    this.suggestUrl = suggestUrl;
  }
}

/** 内置搜索引擎（原版 assets 里的搜索引擎图标对应的几家） */
export const SEARCH_ENGINES: SearchEngine[] = [
  new SearchEngine('Google', 'https://www.google.com/search?q=%s',
    'https://suggestqueries.google.com/complete/search?client=firefox&q=%s'),
  new SearchEngine('Bing', 'https://www.bing.com/search?q=%s',
    'https://api.bing.com/osjson.aspx?query=%s'),
  new SearchEngine('DuckDuckGo', 'https://duckduckgo.com/?q=%s',
    'https://duckduckgo.com/ac/?q=%s&type=list'),
  new SearchEngine('百度', 'https://www.baidu.com/s?wd=%s',
    'https://suggestion.baidu.com/su?wd=%s&cb=window.baidu.sug'),
  new SearchEngine('Yandex', 'https://yandex.com/search/?text=%s'),
  new SearchEngine('Brave', 'https://search.brave.com/search?q=%s'),
  new SearchEngine('Startpage', 'https://www.startpage.com/sp/search?query=%s'),
  new SearchEngine('雅虎', 'https://search.yahoo.com/search?p=%s')
];

const PREFS_NAME = 'onedm_lite_settings';

export class SettingsStore {
  private static instance: SettingsStore | null = null;
  private prefs: preferences.Preferences | null = null;

  // ---- 浏览器 ----
  /** 浏览器自定义 UA（默认 DEFAULT_USER_AGENT） */
  customUserAgent: string = DEFAULT_USER_AGENT;
  /** 默认开启桌面模式 */
  desktopModeDefault: boolean = false;
  /** 默认开启隐私模式（不保存历史/Cookie） */
  incognitoDefault: boolean = false;
  /** 保存网站密码（加密存） */
  savePasswords: boolean = true;
  /** 视频嗅探开关 */
  sniffEnabled: boolean = true;
  /** 修复 Cloudflare 验证问题（换 UA/绕过检测，见 1DM 的 Fix Cloudflare issue 选项） */
  cloudflareFix: boolean = false;
  /**
   * 浏览器是否使用 ArkWeb 自带 UA（默认 true）。
   * 伪装成 Android/Chrome 的 UA 字符串和引擎真实发出去的 UA-CH（Sec-CH-UA）客户端提示对不上，
   * Cloudflare 的托管验证会直接判成机器人：验证页一直转、页面永远进不去，
   * 而系统浏览器（UA 与 UA-CH 自洽）能进。所以浏览器默认用自带 UA，
   * 只有确实被站点按“旧浏览器”拒绝时才让用户关掉它换自定义 UA。
   */
  browserRealUa: boolean = false;
  /**
   * 按站点的 UA 模式：host → 'native' | 'fake'。
   * Google 一类站点要“新 Chrome”的伪装 UA，Cloudflare 一类要“UA 与 UA-CH 自洽”的系统 UA，
   * 两者互斥，所以做站点级记忆：哪个站自动切过、下次直接用对的那种。
   */
  siteUaModes: Record<string, string> = {};
  /**
   * 安全 DNS（DoH）：让 Web 内核用加密 DNS 解析域名，绕过本地 DNS 被污染/被拦导致的
   * ERR_CONNECTION_REFUSED（-102）。默认关，打开后在设置里改，重开页面生效。
   */
  secureDns: boolean = false;
  /** r472：↓ 回程是否带回网页内历史链（开=恢复后侧滑逐级退链、退完回首页；
   *  关=恢复只回当前页、侧滑直接回首页，即 r470 行为）。r473：默认关（用户定版） */
  browserReturnChain: boolean = false;

  // ---- 下载 ----
  /** 最大并行线程数（单个任务内的分段并发数，1-8） */
  maxThreads: number = 4;
  /** r588：门禁接管并发配置（2/4/8/12，默认 8）——接管自适应并发的
   * 起步值与上限；慢速均时降并发、429/503 降至 4 路退避的保护不变，
   * 恢复上限即此值。普通 HLS 路线并发（maxThreads）不动。 */
  takeoverConcurrency: number = 8;
  /** 同时下载的任务数上限（排队执行，默认 3） */
  maxParallelTasks: number = 3;
  /** 仅 Wi-Fi 下载 */
  wifiOnly: boolean = false;
  /** 旧的子文件夹名（r165 起不再用于拼公共下载路径，仅保留兼容旧偏好） */
  downloadDir: string = 'downloads';
  /** 下载位置：固定为 public = 系统“下载”公共目录（r164 起不再提供应用专属目录选项） */
  downloadLocation: string = 'public';
  /**
   * 下载完成后自动转 MP4：非 MP4 的视频下完自动转成 MP4，并删除原文件（转码失败保留原文件）。
   * 默认关闭：AVTranscoder 是重新编码（不是无损重封装），持续满载 CPU，是手机发热的主要来源之一；
   * 需要时在设置里打开，或用任务卡片上的“转 MP4”按钮手动转。
   */
  /** 下载完成后自动转 MP4（默认开：HLS 出来的是 .ts，系统播放器通常打不开，转好才能点开就看） */
  autoTranscodeMp4: boolean = true;
  /** r185 M-41：保持文件夹结构下载（默认关：按链接的路径建子文件夹，关着就是扁平落盘） */
  keepFolderStructure: boolean = false;
  /** r187 M-43：高级下载方式（默认关：开着时分片排队逐个下载，不并行；原版文案“分片排队、一个下完再下下一个”，可能多用流量） */
  advanceDownloadMethod: boolean = false;
  /** r192 M-52：下载完成自动移动文件（默认开：下到沙箱里的文件，下完自动移到系统下载目录；公共目录未确立时不动，等手动导出） */
  autoMoveOnComplete: boolean = true;
  /** r192 M-53：字幕自动随片下载（默认开：抓取视频时，同页嗅到的字幕文件一起下，文件名跟视频走） */
  autoDownloadSubtitles: boolean = true;
  /** 全局限速（KB/s，0 = 不限速） */
  speedLimitKBps: number = 0;
  /** 按站点限速：域名 -> KB/s（0 = 不限速） */
  siteSpeedLimits: Record<string, number> = {};
  /** 启动时自动继续未完成的下载（鸿蒙无开机自启，用启动续传代替） */
  autoResumeOnStart: boolean = true;
  /**
   * 后台保活：下载时向系统申请“数据传输”长时任务，切后台不被冻结。
   * 开启后系统会在通知栏挂一条“正在运行数据传输任务”（删不掉），
   * 所以开启期间不再重复发我们自己的进度通知；关闭则只剩带进度的下载通知。
   */
  backgroundKeepAlive: boolean = true;

  // ---- Aria2（r253：设置页可改，下次下载生效；默认值 = 奇妙下载实测能下通的那套） ----
  /** 最大同时下载数 */
  aria2MaxConcurrent: number = 5;
  /** 单服务器最大连接数 */
  aria2MaxConnectionPerServer: number = 16;
  /** 单任务最大线程数 */
  aria2Split: number = 16;
  /** 最小分片大小（MB）：r705 默认 4MB（1DM 约 2MiB，普通站切更多段提速；原 20MB 太大） */
  aria2MinSplitSizeMB: number = 4;
  /** 全局最大下载速度（KB/s，0 = 不限制） */
  aria2MaxOverallDownloadLimitKBps: number = 0;
  /** 单任务最大下载速度（KB/s，0 = 不限制） */
  aria2MaxDownloadLimitKBps: number = 0;
  /** 断点续传 */
  aria2Continue: boolean = true;
  /** 文件预分配方式：none / prealloc / falloc */
  aria2FileAllocation: string = 'none';
  /** 磁盘缓存（MB） */
  aria2DiskCacheMB: number = 16;
  /** Aria2 的 User-Agent */
  aria2UserAgent: string = 'Transmission/2.94';
  /** 连接超时（秒） */
  aria2ConnectTimeoutSec: number = 60;
  /** 下载超时（秒） */
  aria2TimeoutSec: number = 60;
  /** 最大重试次数（0 = 不限制） */
  aria2MaxTries: number = 5;
  /** 重试等待时间（秒）：v2 速度包默认 3s（原 0 导致失败立刻重试、容易被站点风控） */
  aria2RetryWaitSec: number = 3;

  // ---- 广告拦截 ----
  /** 广告拦截总开关 */
  adblockEnabled: boolean = true;
  /** 拦截弹窗 */
  blockPopups: boolean = true;
  /** 拦截白名单（域名列表，这些站不拦截） */
  adblockWhitelist: string[] = [];
  /** r180 M-06：化妆品过滤器（用 CSS 隐藏广告元素，默认开） */
  cosmeticFilterEnabled: boolean = true;
  /** r180 M-06：自定义化妆品规则（CSS 选择器列表，用户自己加的隐藏规则） */
  customCosmeticRules: string[] = [];
  /** r180 M-17：数据节省（全局：不加载图片 + 下载发 Save-Data 请求头，默认关） */
  dataSaver: boolean = false;
  /** r181 M-09：页内视频预览（抓取到的视频可在应用内直接预览播放，默认开） */
  previewVideo: boolean = true;
  /** r181 M-10：视频横屏播放（网页视频全屏时自动转横屏，默认开） */
  playVideoLandscape: boolean = true;

  // ---- 外观 ----
  /** 主题模式：light / dark / system */
  themeMode: ThemeMode = 'light';
  /** 沉浸式显示：内容延伸到状态栏，状态栏透明 */
  immersive: boolean = true;
  /** 跟随环境光自动切换深色 / 浅色（光感） */
  followLightSensor: boolean = false;
  /** 强调色（十六进制，如 #007DFF） */
  accentColor: string = '#007DFF';
  /**
   * 沉浸光感材质厚度：thin / regular / thick（薄 / 中 / 厚）。
   * 只影响按钮与弹窗的玻璃厚度（底色不透明度、描边、以及底部页签栏的系统材质档），不影响功能。
   */
  materialStrength: string = 'thick';

  // ---- 下载后处理（r491） ----
  /** 下载完成后按文件类型把新文件移入下载目录下的分类子文件夹（视频/图片/音频/文档/压缩包/其他） */
  categorizeByType: boolean = false;
  /** 下载完成后自动解压 .zip 到同名文件夹（仅 ZIP；失败保留原包、不标任务失败） */
  autoUnzipZip: boolean = false;

  // ---- 其他 ----
  /** 启动时检测剪贴板里的链接并提示下载 */
  clipboardCheck: boolean = true;
  /** 启动时检查更新（当前版本没有更新检查功能，字段保留仅用于兼容旧备份文件） */
  checkUpdatesOnStart: boolean = false;
  /** Google Drive OAuth 访问令牌（授权后保存） */
  driveAccessToken: string = '';
  /** Google Drive OAuth 刷新令牌 */
  driveRefreshToken: string = '';

  // ---- 搜索引擎与主页 ----
  /** 搜索引擎名（SEARCH_ENGINES 里的 name） */
  searchEngineName: string = 'Google';
  /** 主页地址 */
  homepageUrl: string = 'about:blank';
  /** 搜索建议开关 */
  searchSuggestions: boolean = true;

  // ---- 网页内容开关 ----
  /** 允许 JavaScript */
  javascriptEnabled: boolean = true;
  /** 加载图片 */
  imagesEnabled: boolean = true;
  /** 允许 Cookie */
  cookiesEnabled: boolean = true;
  /** 文字大小（百分比，100 = 默认） */
  textSizePercent: number = 100;
  /** 强制缩放（允许网页缩放） */
  forceZoom: boolean = false;
  /** r179 M-07：文字重排（窄屏自动放大过小文字，默认开） */
  textReflow: boolean = true;
  /** 网页深色模式（强制网页内容变深色） */
  webDarkMode: boolean = false;
  /** 发送 Do Not Track 请求头 */
  doNotTrack: boolean = false;
  /** r182 M-24：允许复制粘贴选择（全局：强制允许文字选择与右键菜单，默认关） */
  allowSelectionCopyPaste: boolean = false;

  // ---- 标签页与地址栏 ----
  /** 启动时恢复上次打开的标签页 */
  restoreTabsOnStart: boolean = false;
  /** r179 M-18：允许新窗口（window.open / 新窗口链接在新标签页打开，默认关） */
  allowNewWindow: boolean = false;
  /** 地址栏放底部 */
  bottomAddressBar: boolean = false;

  // ---- 退出时清除 ----
  /** 退出时清除 Cookie */
  clearCookiesOnExit: boolean = false;
  /** 退出时清除历史 */
  clearHistoryOnExit: boolean = false;
  /** 退出时清除网页存储 */
  clearWebStorageOnExit: boolean = false;
  /** r182 M-26：退出时清除缓存 */
  clearCacheOnExit: boolean = false;

  // ---- 下载重试与清理 ----
  /** 失败自动重试 */
  autoRetry: boolean = true;
  /** 自动重试次数（-1 = 无限重试，对标 1DM 永不放弃） */
  retryCount: number = 3;
  /** 重试间隔（秒） */
  retryIntervalSec: number = 5;
  /** r705：切网自动重连——Wi-Fi↔流量切换/复网时立即叫醒等待退避的任务 */
  networkSwitchReconnect: boolean = true;
  /** 下载超时（秒，0 = 默认 30 秒） */
  downloadTimeoutSec: number = 30;
  /** N 天后自动删除旧下载记录（0 = 不删） */
  deleteLinksAfterDays: number = 0;
  /** 只删已完成的旧记录 */
  deleteOnlyFinished: boolean = true;

  // ---- 通知 ----
  /** 下载通知开关 */
  notificationsEnabled: boolean = true;
  /** 常驻下载通知（下载进行时一直显示） */
  showPersistentNotification: boolean = true;
  /** 通知里显示进度条 */
  showProgressbarNotification: boolean = true;
  /** 通知里显示操作按钮（暂停/取消） */
  showActionButtonsNotification: boolean = true;
  /** 合并多条下载通知为一条 */
  combineNotifications: boolean = false;
  /** 下载完成播放提示音 */
  playSoundOnComplete: boolean = false;
  /** 下载完成震动 */
  vibrateOnComplete: boolean = false;

  // ---- 嗅探 ----
  /** 嗅探附加文件类型（逗号分隔，如 mp3,flac,zip） */
  sniffExtraTypes: string = '';
  /** r716：对齐 1DM 的嗅探增强（全部默认保守，逐条可开） */
  /** ①注入时机前移：页面开始/导航/进度处重复注入嗅探 Hook（幂等，脚本自带 __onedmHooked 守卫） */
  sniffEarlyInject: boolean = true;
  /** ②正文过筛挖流：对所有 XHR/fetch 响应正文过筛，挖 JSON/HTML 里嵌的流地址（带去重节流） */
  sniffBodyMine: boolean = true;
  /** ③候选入列前主动探测：候选入列前先 HEAD 探真实类型/大小，提升列表可信度 */
  sniffProbeOnEnqueue: boolean = true;
  /** ④广告源头拦截：只拦高置信广告域名（不碰媒体/文档），带开关默认保守 */
  sniffAdSourceBlock: boolean = false;
  /** r587：MSE 加密流提示——页面用 MediaSource 播放且没嗅到明文清单时提示会话旁听 */
  sniffMseHint: boolean = true;
  /** 抓取链接后关闭标签页 */
  closeTabAfterCapture: boolean = false;
  /** 嗅探时同时记页面标题 */
  capturePageTitle: boolean = true;

  // ---- 智能下载（拦截其他应用发来的链接） ----
  /** 智能下载开关：其他应用分享/发来的下载链接自动用本应用下载 */
  smartDownload: boolean = false;

  // ---- 代理（Plus 专属功能；鸿蒙 Web 跟随系统代理，此处设置用于下载引擎与记录） ----

  static getInstance(): SettingsStore {
    if (!SettingsStore.instance) {
      SettingsStore.instance = new SettingsStore();
    }
    return SettingsStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    const p: preferences.Preferences = this.prefs;
    const storedUa: string = (await p.get('custom_ua', DEFAULT_USER_AGENT)) as string;
    this.customUserAgent = storedUa.length > 0 ? storedUa : DEFAULT_USER_AGENT;
    this.desktopModeDefault = (await p.get('desktop_mode_default', false)) as boolean;
    this.incognitoDefault = (await p.get('incognito_default', false)) as boolean;
    this.savePasswords = (await p.get('save_passwords', true)) as boolean;
    this.sniffEnabled = (await p.get('sniff_enabled', true)) as boolean;
    this.cloudflareFix = (await p.get('cloudflare_fix', false)) as boolean;
    // v1 默认是“用系统 UA”，但 ArkWeb 自带 UA（`Phone; OpenHarmony 7.0`，既没有 Android 也没有 Mobile）
    // 会被不少站点判成桌面/平板——PornHub 直接给电脑版布局。现在默认改回“伪装移动版 Chrome”，
    // Cloudflare 类站点靠页面自动切换回系统 UA（只有那类站点需要 UA 与 UA-CH 自洽）。
    const uaMigrated: boolean = (await p.get('ua_default_v2', false)) as boolean;
    if (!uaMigrated) {
      this.browserRealUa = false;
      await p.put('browser_real_ua', false);
      await p.put('ua_default_v2', true);
      await p.flush();
    } else {
      this.browserRealUa = (await p.get('browser_real_ua', false)) as boolean;
    }
    this.secureDns = (await p.get('secure_dns', false)) as boolean;
    this.browserReturnChain = (await p.get('browser_return_chain', false)) as boolean;
    try {
      const uaText: string = (await p.get('site_ua_modes', '{}')) as string;
      const uaObj = JSON.parse(uaText) as Record<string, string>;
      this.siteUaModes = (uaObj && typeof uaObj === 'object') ? uaObj : {};
    } catch (e) {
      this.siteUaModes = {};
    }
    this.maxThreads = (await p.get('max_threads', 4)) as number;
    // r588：接管并发只认 2/4/8/12 四档，存值异常回默认 8
    const tc: number = (await p.get('takeover_concurrency', 8)) as number;
    this.takeoverConcurrency = (tc === 2 || tc === 4 || tc === 8 || tc === 12) ? tc : 8;
    this.maxParallelTasks = (await p.get('max_parallel_tasks', 3)) as number;
    if (this.maxParallelTasks < 1) {
      this.maxParallelTasks = 1;
    }
    if (this.maxParallelTasks > 5) {
      this.maxParallelTasks = 5;
    }
    this.wifiOnly = (await p.get('wifi_only', false)) as boolean;
    this.downloadDir = (await p.get('download_dir', 'downloads')) as string;
    this.downloadLocation = (await p.get('download_location', 'public')) as string;
    // r164：下载位置固定为系统“下载”目录；老安装存的 'sandbox' 迁移成 'public' 并落盘。
    if (this.downloadLocation === 'sandbox') {
      this.downloadLocation = 'public';
      await p.put('download_location', 'public');
      await p.flush();
    }
    // 老安装迁移：以前默认关，导致下完的 .ts 点“打开”系统认不出。改成默认开，只迁一次。
    const tcMigrated: boolean = (await p.get('auto_transcode_v2', false)) as boolean;
    if (!tcMigrated) {
      this.autoTranscodeMp4 = true;
      await p.put('auto_transcode_mp4', true);
      await p.put('auto_transcode_v2', true);
      await p.flush();
    } else {
      this.autoTranscodeMp4 = (await p.get('auto_transcode_mp4', true)) as boolean;
    }
    this.keepFolderStructure = (await p.get('keep_folder_structure', false)) as boolean;
    this.advanceDownloadMethod = (await p.get('advance_download_method', false)) as boolean;
    this.autoMoveOnComplete = (await p.get('auto_move_on_complete', true)) as boolean;
    this.autoDownloadSubtitles = (await p.get('auto_download_subtitles', true)) as boolean;
    this.speedLimitKBps = (await p.get('speed_limit_kbps', 0)) as number;
    this.siteSpeedLimits = SettingsStore.parseJsonRecord(
      (await p.get('site_speed_limits', '{}')) as string);
    this.autoResumeOnStart = (await p.get('auto_resume_on_start', true)) as boolean;
    this.backgroundKeepAlive = (await p.get('background_keep_alive', true)) as boolean;
    this.aria2MaxConcurrent = SettingsStore.clampInt((await p.get('aria2_max_concurrent', 5)) as number, 1, 10, 5);
    this.aria2MaxConnectionPerServer = SettingsStore.clampInt((await p.get('aria2_max_conn_per_server', 16)) as number, 1, 16, 16);
    this.aria2Split = SettingsStore.clampInt((await p.get('aria2_split', 16)) as number, 1, 16, 16);
    this.aria2MinSplitSizeMB = SettingsStore.clampInt((await p.get('aria2_min_split_mb', 4)) as number, 1, 100, 4);
    // r583 一次性迁移：411 把 min-split 默认 20MB→4MB，但已存旧值的用户不受新默认影响。
    // 仅当存值恰为旧默认 20 且无迁移标记时改 4 并置标记；用户后来手动改回 20 不再被覆盖。
    const minSplitMigrated: boolean = (await p.get('aria2_min_split_migrated_411', false)) as boolean;
    if (!minSplitMigrated) {
      if (this.aria2MinSplitSizeMB === 20) {
        this.aria2MinSplitSizeMB = 4;
        await p.put('aria2_min_split_mb', 4);
      }
      await p.put('aria2_min_split_migrated_411', true);
      await p.flush();
    }
    this.aria2MaxOverallDownloadLimitKBps = Math.max(0, (await p.get('aria2_max_overall_kbps', 0)) as number);
    this.aria2MaxDownloadLimitKBps = Math.max(0, (await p.get('aria2_max_download_kbps', 0)) as number);
    this.aria2Continue = (await p.get('aria2_continue', true)) as boolean;
    const alloc: string = (await p.get('aria2_file_allocation', 'none')) as string;
    this.aria2FileAllocation = (alloc === 'prealloc' || alloc === 'falloc') ? alloc : 'none';
    this.aria2DiskCacheMB = SettingsStore.clampInt((await p.get('aria2_disk_cache_mb', 16)) as number, 0, 64, 16);
    const aria2Ua: string = (await p.get('aria2_user_agent', 'Transmission/2.94')) as string;
    this.aria2UserAgent = aria2Ua.length > 0 ? aria2Ua : 'Transmission/2.94';
    this.aria2ConnectTimeoutSec = SettingsStore.clampInt((await p.get('aria2_connect_timeout', 60)) as number, 10, 300, 60);
    this.aria2TimeoutSec = SettingsStore.clampInt((await p.get('aria2_timeout', 60)) as number, 10, 600, 60);
    this.aria2MaxTries = SettingsStore.clampInt((await p.get('aria2_max_tries', 5)) as number, 0, 20, 5);
    this.aria2RetryWaitSec = SettingsStore.clampInt((await p.get('aria2_retry_wait', 3)) as number, 0, 60, 3);
    this.adblockEnabled = (await p.get('adblock_enabled', true)) as boolean;
    this.blockPopups = (await p.get('block_popups', true)) as boolean;
    this.adblockWhitelist = SettingsStore.parseJsonArray(
      (await p.get('adblock_whitelist', '[]')) as string);
    this.cosmeticFilterEnabled = (await p.get('cosmetic_filter_enabled', true)) as boolean;
    this.customCosmeticRules = SettingsStore.parseJsonArray(
      (await p.get('custom_cosmetic_rules', '[]')) as string);
    this.dataSaver = (await p.get('data_saver', false)) as boolean;
    this.previewVideo = (await p.get('preview_video', true)) as boolean;
    this.playVideoLandscape = (await p.get('play_video_landscape', true)) as boolean;
    this.themeMode = (await p.get('theme_mode', 'light')) as ThemeMode;
    this.immersive = (await p.get('immersive', true)) as boolean;
    this.followLightSensor = (await p.get('follow_light_sensor', false)) as boolean;
    const accent: string = (await p.get('accent_color', '#007DFF')) as string;
    this.accentColor = accent.length > 0 ? accent : '#007DFF';
    const strength: string = (await p.get('material_strength', 'thick')) as string;
    // 旧版本存过 'ultra'，归到“厚”
    this.materialStrength = strength === 'ultra' ? 'thick' : strength;
    this.categorizeByType = (await p.get('categorize_by_type', false)) as boolean;
    this.autoUnzipZip = (await p.get('auto_unzip_zip', false)) as boolean;
    this.clipboardCheck = (await p.get('clipboard_check', true)) as boolean;
    this.checkUpdatesOnStart = (await p.get('check_updates_on_start', false)) as boolean;
    this.driveAccessToken = (await p.get('drive_access_token', '')) as string;
    this.driveRefreshToken = (await p.get('drive_refresh_token', '')) as string;
    // 没改过就是 Google；存的值如果不在内置列表里（老版本/脏数据）也回落到 Google，
    // 免得顶栏图标与真正走的引擎对不上
    const storedEngine: string = (await p.get('search_engine_name', 'Google')) as string;
    let engineOk: boolean = false;
    for (const engine of SEARCH_ENGINES) {
      if (engine.name === storedEngine) {
        engineOk = true;
        break;
      }
    }
    this.searchEngineName = engineOk ? storedEngine : 'Google';
    this.homepageUrl = (await p.get('homepage_url', 'about:blank')) as string;
    // r45：主页默认改为空白页；把旧默认值（谷歌主页）迁移成空白页（用户明确要求删掉谷歌主页）
    if (this.homepageUrl === 'https://www.google.com' || this.homepageUrl === 'https://www.google.com/') {
      this.homepageUrl = 'about:blank';
    }
    this.searchSuggestions = (await p.get('search_suggestions', true)) as boolean;
    this.javascriptEnabled = (await p.get('javascript_enabled', true)) as boolean;
    this.imagesEnabled = (await p.get('images_enabled', true)) as boolean;
    this.cookiesEnabled = (await p.get('cookies_enabled', true)) as boolean;
    this.textSizePercent = (await p.get('text_size_percent', 100)) as number;
    this.forceZoom = (await p.get('force_zoom', false)) as boolean;
    this.textReflow = (await p.get('text_reflow', true)) as boolean;
    this.webDarkMode = (await p.get('web_dark_mode', false)) as boolean;
    this.doNotTrack = (await p.get('do_not_track', false)) as boolean;
    this.allowSelectionCopyPaste = (await p.get('allow_selection_copy_paste', false)) as boolean;
    this.restoreTabsOnStart = (await p.get('restore_tabs_on_start', false)) as boolean;
    this.allowNewWindow = (await p.get('allow_new_window', false)) as boolean;
    this.bottomAddressBar = (await p.get('bottom_address_bar', false)) as boolean;
    this.clearCookiesOnExit = (await p.get('clear_cookies_on_exit', false)) as boolean;
    this.clearHistoryOnExit = (await p.get('clear_history_on_exit', false)) as boolean;
    this.clearWebStorageOnExit = (await p.get('clear_web_storage_on_exit', false)) as boolean;
    this.clearCacheOnExit = (await p.get('clear_cache_on_exit', false)) as boolean;
    this.autoRetry = (await p.get('auto_retry', true)) as boolean;
    this.retryCount = (await p.get('retry_count', 3)) as number;
    this.retryIntervalSec = (await p.get('retry_interval_sec', 5)) as number;
    this.networkSwitchReconnect = (await p.get('network_switch_reconnect', true)) as boolean;
    this.downloadTimeoutSec = (await p.get('download_timeout_sec', 30)) as number;
    this.deleteLinksAfterDays = (await p.get('delete_links_after_days', 0)) as number;
    this.deleteOnlyFinished = (await p.get('delete_only_finished', true)) as boolean;
    this.notificationsEnabled = (await p.get('notifications_enabled', true)) as boolean;
    this.showPersistentNotification = (await p.get('show_persistent_notification', true)) as boolean;
    this.showProgressbarNotification = (await p.get('show_progressbar_notification', true)) as boolean;
    this.showActionButtonsNotification = (await p.get('show_action_buttons_notification', true)) as boolean;
    this.combineNotifications = (await p.get('combine_notifications', false)) as boolean;
    this.playSoundOnComplete = (await p.get('play_sound_on_complete', false)) as boolean;
    this.vibrateOnComplete = (await p.get('vibrate_on_complete', false)) as boolean;
    this.sniffExtraTypes = (await p.get('sniff_extra_types', '')) as string;
    // r716：对齐 1DM 的四条嗅探增强（默认保守，逐条可开）
    this.sniffEarlyInject = (await p.get('sniff_early_inject', true)) as boolean;
    this.sniffBodyMine = (await p.get('sniff_body_mine', true)) as boolean;
    this.sniffProbeOnEnqueue = (await p.get('sniff_probe_on_enqueue', true)) as boolean;
    this.sniffAdSourceBlock = (await p.get('sniff_ad_source_block', false)) as boolean;
    this.sniffMseHint = (await p.get('sniff_mse_hint', true)) as boolean;
    this.closeTabAfterCapture = (await p.get('close_tab_after_capture', false)) as boolean;
    this.capturePageTitle = (await p.get('capture_page_title', true)) as boolean;
    this.smartDownload = (await p.get('smart_download', false)) as boolean;
    logInfo('SettingsStore 初始化完成');
  }

  /** 已落盘的键值快照：只写变化过的键，避免每次改一个开关就把 60 个键全写一遍 */
  private savedSnapshot: Map<string, string> = new Map<string, string>();

  private async putChanged(p: preferences.Preferences, key: string, value: string | number | boolean): Promise<void> {
    const encoded: string = typeof value === 'string' ? `s:${value}` : `v:${String(value)}`;
    if (this.savedSnapshot.get(key) === encoded) {
      return;
    }
    await p.put(key, value);
    this.savedSnapshot.set(key, encoded);
  }

  async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    const p: preferences.Preferences = this.prefs;
    await this.putChanged(p, 'custom_ua', this.customUserAgent);
    await this.putChanged(p, 'desktop_mode_default', this.desktopModeDefault);
    await this.putChanged(p, 'incognito_default', this.incognitoDefault);
    await this.putChanged(p, 'save_passwords', this.savePasswords);
    await this.putChanged(p, 'sniff_enabled', this.sniffEnabled);
    await this.putChanged(p, 'cloudflare_fix', this.cloudflareFix);
    await this.putChanged(p, 'browser_real_ua', this.browserRealUa);
    await this.putChanged(p, 'secure_dns', this.secureDns);
    await this.putChanged(p, 'browser_return_chain', this.browserReturnChain);
    await p.put('site_ua_modes', JSON.stringify(this.siteUaModes));
    await this.putChanged(p, 'max_threads', this.maxThreads);
    await this.putChanged(p, 'takeover_concurrency', this.takeoverConcurrency);
    await this.putChanged(p, 'max_parallel_tasks', this.maxParallelTasks);
    await this.putChanged(p, 'wifi_only', this.wifiOnly);
    await this.putChanged(p, 'download_dir', this.downloadDir);
    await this.putChanged(p, 'download_location', this.downloadLocation);
    await this.putChanged(p, 'auto_transcode_mp4', this.autoTranscodeMp4);
    await this.putChanged(p, 'keep_folder_structure', this.keepFolderStructure);
    await this.putChanged(p, 'advance_download_method', this.advanceDownloadMethod);
    await this.putChanged(p, 'auto_move_on_complete', this.autoMoveOnComplete);
    await this.putChanged(p, 'auto_download_subtitles', this.autoDownloadSubtitles);
    await this.putChanged(p, 'speed_limit_kbps', this.speedLimitKBps);
    await p.put('site_speed_limits', JSON.stringify(this.siteSpeedLimits));
    await this.putChanged(p, 'auto_resume_on_start', this.autoResumeOnStart);
    await this.putChanged(p, 'background_keep_alive', this.backgroundKeepAlive);
    await this.putChanged(p, 'aria2_max_concurrent', this.aria2MaxConcurrent);
    await this.putChanged(p, 'aria2_max_conn_per_server', this.aria2MaxConnectionPerServer);
    await this.putChanged(p, 'aria2_split', this.aria2Split);
    await this.putChanged(p, 'aria2_min_split_mb', this.aria2MinSplitSizeMB);
    await this.putChanged(p, 'aria2_max_overall_kbps', this.aria2MaxOverallDownloadLimitKBps);
    await this.putChanged(p, 'aria2_max_download_kbps', this.aria2MaxDownloadLimitKBps);
    await this.putChanged(p, 'aria2_continue', this.aria2Continue);
    await this.putChanged(p, 'aria2_file_allocation', this.aria2FileAllocation);
    await this.putChanged(p, 'aria2_disk_cache_mb', this.aria2DiskCacheMB);
    await this.putChanged(p, 'aria2_user_agent', this.aria2UserAgent);
    await this.putChanged(p, 'aria2_connect_timeout', this.aria2ConnectTimeoutSec);
    await this.putChanged(p, 'aria2_timeout', this.aria2TimeoutSec);
    await this.putChanged(p, 'aria2_max_tries', this.aria2MaxTries);
    await this.putChanged(p, 'aria2_retry_wait', this.aria2RetryWaitSec);
    await this.putChanged(p, 'adblock_enabled', this.adblockEnabled);
    await this.putChanged(p, 'block_popups', this.blockPopups);
    await p.put('adblock_whitelist', JSON.stringify(this.adblockWhitelist));
    await this.putChanged(p, 'cosmetic_filter_enabled', this.cosmeticFilterEnabled);
    await p.put('custom_cosmetic_rules', JSON.stringify(this.customCosmeticRules));
    await this.putChanged(p, 'data_saver', this.dataSaver);
    await this.putChanged(p, 'preview_video', this.previewVideo);
    await this.putChanged(p, 'play_video_landscape', this.playVideoLandscape);
    await this.putChanged(p, 'theme_mode', this.themeMode);
    await this.putChanged(p, 'immersive', this.immersive);
    await this.putChanged(p, 'follow_light_sensor', this.followLightSensor);
    await this.putChanged(p, 'accent_color', this.accentColor);
    await this.putChanged(p, 'material_strength', this.materialStrength);
    await this.putChanged(p, 'categorize_by_type', this.categorizeByType);
    await this.putChanged(p, 'auto_unzip_zip', this.autoUnzipZip);
    await this.putChanged(p, 'clipboard_check', this.clipboardCheck);
    await this.putChanged(p, 'check_updates_on_start', this.checkUpdatesOnStart);
    await this.putChanged(p, 'drive_access_token', this.driveAccessToken);
    await this.putChanged(p, 'drive_refresh_token', this.driveRefreshToken);
    await this.putChanged(p, 'search_engine_name', this.searchEngineName);
    await this.putChanged(p, 'homepage_url', this.homepageUrl);
    await this.putChanged(p, 'search_suggestions', this.searchSuggestions);
    await this.putChanged(p, 'javascript_enabled', this.javascriptEnabled);
    await this.putChanged(p, 'images_enabled', this.imagesEnabled);
    await this.putChanged(p, 'cookies_enabled', this.cookiesEnabled);
    await this.putChanged(p, 'text_size_percent', this.textSizePercent);
    await this.putChanged(p, 'force_zoom', this.forceZoom);
    await this.putChanged(p, 'text_reflow', this.textReflow);
    await this.putChanged(p, 'web_dark_mode', this.webDarkMode);
    await this.putChanged(p, 'do_not_track', this.doNotTrack);
    await this.putChanged(p, 'allow_selection_copy_paste', this.allowSelectionCopyPaste);
    await this.putChanged(p, 'restore_tabs_on_start', this.restoreTabsOnStart);
    await this.putChanged(p, 'allow_new_window', this.allowNewWindow);
    await this.putChanged(p, 'bottom_address_bar', this.bottomAddressBar);
    await this.putChanged(p, 'clear_cookies_on_exit', this.clearCookiesOnExit);
    await this.putChanged(p, 'clear_history_on_exit', this.clearHistoryOnExit);
    await this.putChanged(p, 'clear_web_storage_on_exit', this.clearWebStorageOnExit);
    await this.putChanged(p, 'clear_cache_on_exit', this.clearCacheOnExit);
    await this.putChanged(p, 'auto_retry', this.autoRetry);
    await this.putChanged(p, 'retry_count', this.retryCount);
    await this.putChanged(p, 'retry_interval_sec', this.retryIntervalSec);
    await this.putChanged(p, 'network_switch_reconnect', this.networkSwitchReconnect);
    await this.putChanged(p, 'download_timeout_sec', this.downloadTimeoutSec);
    await this.putChanged(p, 'delete_links_after_days', this.deleteLinksAfterDays);
    await this.putChanged(p, 'delete_only_finished', this.deleteOnlyFinished);
    await this.putChanged(p, 'notifications_enabled', this.notificationsEnabled);
    await this.putChanged(p, 'show_persistent_notification', this.showPersistentNotification);
    await this.putChanged(p, 'show_progressbar_notification', this.showProgressbarNotification);
    await this.putChanged(p, 'show_action_buttons_notification', this.showActionButtonsNotification);
    await this.putChanged(p, 'combine_notifications', this.combineNotifications);
    await this.putChanged(p, 'play_sound_on_complete', this.playSoundOnComplete);
    await this.putChanged(p, 'vibrate_on_complete', this.vibrateOnComplete);
    await this.putChanged(p, 'sniff_extra_types', this.sniffExtraTypes);
    // r716：四条嗅探增强开关落盘
    await this.putChanged(p, 'sniff_early_inject', this.sniffEarlyInject);
    await this.putChanged(p, 'sniff_body_mine', this.sniffBodyMine);
    await this.putChanged(p, 'sniff_probe_on_enqueue', this.sniffProbeOnEnqueue);
    await this.putChanged(p, 'sniff_ad_source_block', this.sniffAdSourceBlock);
    await this.putChanged(p, 'sniff_mse_hint', this.sniffMseHint);
    await this.putChanged(p, 'close_tab_after_capture', this.closeTabAfterCapture);
    await this.putChanged(p, 'capture_page_title', this.capturePageTitle);
    await this.putChanged(p, 'smart_download', this.smartDownload);
    await p.flush();
  }

  /** 当前搜索引擎 */
  getSearchEngine(): SearchEngine {
    for (const engine of SEARCH_ENGINES) {
      if (engine.name === this.searchEngineName) {
        return engine;
      }
    }
    return SEARCH_ENGINES[0];
  }

  /** 把地址栏输入转成要打开的地址：像网址就直接打开，否则按搜索引擎搜 */
  resolveAddressInput(input: string): string {
    const text: string = input.trim();
    if (text.length === 0) {
      return this.homepageUrl;
    }
    if (text.startsWith('http://') || text.startsWith('https://')) {
      return text;
    }
    if (/^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+(:[0-9]+)?(\/.*)?$/.test(text)) {
      return `https://${text}`;
    }
    return this.getSearchEngine().searchUrl.replace('%s', encodeURIComponent(text));
  }

  /**
   * 浏览器该用的 UA：返回空串表示“不要 setCustomUserAgent，保持 ArkWeb 自带 UA”。
   *
   * Cloudflare 的托管验证（Just a moment…）会拿 UA 字符串和引擎自己发的 UA-CH 比：
   * 我们写死 Android 14 / Pixel 8 / Chrome 131，而 ArkWeb 发出去的 Sec-CH-UA 是它自己的
   * 版本与平台，两边不一致 → 直接判机器人 → 验证页过不去（系统浏览器 UA 自洽，所以能进）。
   */
  getBrowserUserAgent(desktopMode: boolean): string {
    return this.getBrowserUserAgentFor(desktopMode, '');
  }

  /** 可注册域名（google.com / missav.ws）：UA 记忆按它存，别按 www. 这种子域存，否则换个子域就失忆 */
  private static registrableOf(host: string): string {
    const parts: string[] = (host ?? '').toLowerCase().split('.').filter((p: string) => p.length > 0);
    if (parts.length <= 2) {
      return parts.join('.');
    }
    return parts.slice(-2).join('.');
  }

  /** 谷歌系域名：Google 只按 UA 里的 Chrome 版本判断，系统 UA 一定被判“浏览器过期”，固定用伪装 UA */
  private static isGoogleHost(host: string): boolean {
    const h: string = (host ?? '').toLowerCase();
    if (h.length === 0) {
      return false;
    }
    return h === 'google.com' || h.endsWith('.google.com') || h.startsWith('google.') ||
      /\.google\.[a-z]{2,3}(\.[a-z]{2})?$/.test(h);
  }

  /** 按站点取该用的 UA 模式（站点级记忆优先，其次全局开关） */
  getUaModeForUrl(url: string): string {
    const host: string = SettingsStore.hostOf(url);
    if (SettingsStore.isGoogleHost(host)) {
      // 这条不吃“自动检测”：Google 的拦截页不一定读得到正文，靠检测会漏；域名级预设最稳
      return 'fake';
    }
    if (host.length > 0) {
      const direct: string = this.siteUaModes[host] ?? '';
      if (direct === 'native' || direct === 'fake') {
        return direct;
      }
      const domain: string = SettingsStore.registrableOf(host);
      const byDomain: string = this.siteUaModes[domain] ?? '';
      if (byDomain === 'native' || byDomain === 'fake') {
        return byDomain;
      }
      for (const key of Object.keys(this.siteUaModes)) {
        if (host.endsWith(`.${key}`)) {
          const m: string = this.siteUaModes[key];
          if (m === 'native' || m === 'fake') {
            return m;
          }
        }
      }
    }
    return this.browserRealUa ? 'native' : 'fake';
  }

  /** 记住某站点该用哪种 UA（自动切换用，按可注册域名存） */
  setUaModeForUrl(url: string, mode: string): void {
    const host: string = SettingsStore.hostOf(url);
    if (host.length === 0 || (mode !== 'native' && mode !== 'fake')) {
      return;
    }
    this.siteUaModes[SettingsStore.registrableOf(host)] = mode;
    this.save().catch(() => {
      // 存不下也不影响本次浏览
    });
  }

  /** 按当前页面地址决定 UA：'' = 用 ArkWeb 自带 UA */
  getBrowserUserAgentFor(desktopMode: boolean, url: string): string {
    if (desktopMode) {
      return DESKTOP_USER_AGENT;
    }
    if (this.getUaModeForUrl(url) === 'native') {
      return '';
    }
    if (this.cloudflareFix) {
      return this.customUserAgent.replace('Chrome/131.0.0.0', 'Chrome/133.0.0.0');
    }
    return this.customUserAgent;
  }

  /** 当前生效的 UA（下载器/兼容旧调用：这里永远给一个具体字符串） */
  getEffectiveUserAgent(desktopMode: boolean): string {
    if (desktopMode) {
      return DESKTOP_USER_AGENT;
    }
    if (this.cloudflareFix) {
      // Cloudflare 修复：用更新的 Chrome 大版本，降低被识别为旧浏览器的概率
      return this.customUserAgent.replace('Chrome/131.0.0.0', 'Chrome/133.0.0.0');
    }
    return this.customUserAgent;
  }

  /** 取某站点单独配置的限速（KB/s），没有配置返回 -1（不是 0：0 在设置里表示“不限速”） */
  getSiteSpeedLimitForUrl(url: string): number {
    try {
      const host: string = SettingsStore.hostOf(url);
      if (host.length === 0) {
        return -1;
      }
      for (const domain of Object.keys(this.siteSpeedLimits)) {
        if (host === domain || host.endsWith(`.${domain}`)) {
          return this.siteSpeedLimits[domain];
        }
      }
    } catch (e) {
      // 忽略
    }
    return -1;
  }

  /** 取某站点的限速（KB/s），没有按站点设置时返回全局限速 */
  getSpeedLimitForUrl(url: string): number {
    try {
      const host: string = SettingsStore.hostOf(url);
      for (const domain of Object.keys(this.siteSpeedLimits)) {
        if (host === domain || host.endsWith(`.${domain}`)) {
          return this.siteSpeedLimits[domain];
        }
      }
    } catch (e) {
      // 忽略
    }
    return this.speedLimitKBps;
  }

  /** 某域名是否在广告拦截白名单里 */
  isWhitelisted(url: string): boolean {
    try {
      const host: string = SettingsStore.hostOf(url);
      for (const domain of this.adblockWhitelist) {
        if (host === domain || host.endsWith(`.${domain}`)) {
          return true;
        }
      }
    } catch (e) {
      // 忽略
    }
    return false;
  }

  /** 拼给 native 的 Aria2 会话选项（"key=value\n..."）：每次下载都按当前设置现拼，不缓存。
   *  r599：forceIPv4=true 时追加 disable-ipv6，专供 googlevideo 等 IPv6 被封的出口。 */
  aria2OptionsString(forceIPv4: boolean = false): string {
    const lines: string[] = [
      `user-agent=${this.aria2UserAgent}`,
      `max-connection-per-server=${this.aria2MaxConnectionPerServer}`,
      `split=${this.aria2Split}`,
      `min-split-size=${this.aria2MinSplitSizeMB}M`,
      `connect-timeout=${this.aria2ConnectTimeoutSec}`,
      `timeout=${this.aria2TimeoutSec}`,
      `max-tries=${this.aria2MaxTries}`,
      `retry-wait=${this.aria2RetryWaitSec}`,
      `file-allocation=${this.aria2FileAllocation}`,
      `disk-cache=${this.aria2DiskCacheMB}M`,
      `continue=${this.aria2Continue ? 'true' : 'false'}`,
      `max-concurrent-downloads=${this.aria2MaxConcurrent}`,
      `max-overall-download-limit=${this.aria2MaxOverallDownloadLimitKBps > 0 ? `${this.aria2MaxOverallDownloadLimitKBps}K` : '0'}`,
      `max-download-limit=${this.aria2MaxDownloadLimitKBps > 0 ? `${this.aria2MaxDownloadLimitKBps}K` : '0'}`
    ];
    // r599：YouTube/googlevideo 走 IPv4——用户 IPv6 出口段被 googlevideo 网络层封禁（403），
    // aria2 的 disable-ipv6 让它只解析 A 记录走 IPv4，与 player 请求的 IPv4 出口同族。
    if (forceIPv4) {
      lines.push('disable-ipv6=true');
    }
    return lines.join('\n');
  }

  private static clampInt(v: number, min: number, max: number, fallback: number): number {
    if (isNaN(v)) {
      return fallback;
    }
    if (v < min) {
      return min;
    }
    if (v > max) {
      return max;
    }
    return Math.floor(v);
  }

  private static hostOf(url: string): string {
    const parts: string[] = url.split('/');
    return parts.length >= 3 ? parts[2].split(':')[0].toLowerCase() : '';
  }

  private static parseJsonRecord(text: string): Record<string, number> {
    try {
      const obj = JSON.parse(text) as Record<string, number>;
      return obj ?? {};
    } catch (e) {
      return {};
    }
  }

  private static parseJsonArray(text: string): string[] {
    try {
      const arr = JSON.parse(text) as string[];
      return Array.isArray(arr) ? arr : [];
    } catch (e) {
      return [];
    }
  }
}
