/**
 * 首页签（r254 布局改版新增，任务列表逻辑从 DownloadList 改过来，引擎与服务原样复用）。
 * 顶部“首页”大标题 + 右侧多选 / 搜索 / ⋮；下方“下载中 / 已完成”分段切换；
 * 任务卡片 = 视频图标 + 文件名 + 进度条 + 副文案（已下载 · 分片 / 总大小，行尾单挂速度）+ 右侧暂停按钮；
 * 右下角蓝色圆形 + 号悬浮按钮，点开底部“选择下载方式”——只放真正能用的四项
 * （URL链接、M3U8链接、抖音/小红书/YouTube解析、FTP下载；RTSP 等做不了的不出现在列表里）。
 * r469：BT（磁力）下载已按用户要求整个撤除（r466/r468 加入的入口与通道全撤）。
 * 任务卡片长按弹磨砂玻璃菜单：多选、暂停下载/继续/重试、详细信息、删除任务。
 * 页签常驻挂载（MainTabs 用可见性切换，不销毁重建），启动自动续传只跑一次。
 */
import promptAction from '@ohos.promptAction';
import pasteboard from '@ohos.pasteboard';
import preferences from '@ohos.data.preferences';
import window from '@ohos.window';
import display from '@ohos.display';
import displaySync from '@ohos.graphics.displaySync';
import motion from '@ohos.multimodalAwareness.motion';
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import { systemShare } from '@kit.ShareKit';
import { filePreview } from '@kit.PreviewKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { NavStore } from '../services/NavStore';
import EntryAbility from '../entryability/EntryAbility';
import { PlayerQueue, PlayerQueueItem } from '../services/PlayerQueue';
import { ImageQueue, ImageQueueItem } from '../services/ImageQueue';
import { DownloadEngine } from '../services/DownloadEngine';
import { MediaHelper, SavePickerItem } from '../services/MediaHelper';
import { HlsDownloader } from '../services/HlsDownloader';
import { SettingsStore } from '../services/SettingsStore';
import { Scheduler } from '../services/Scheduler';
import { Theme } from '../services/Theme';
import { TabScrollers, HOME_BAR_BOTTOM_HEIGHT, TabBarScrollHideTracker } from '../services/TabScrollers';
import { DownloadTaskInfo, ProgressEvent, TaskStatus, audioStageText, stageHlsPercent } from '../models/DownloadTask';
import { ShareParser, ShareParseResult, ShareCandidate } from '../services/ShareParser';
import { ShareParseSession, registerHostYtExtractor } from '../services/ShareParseSession';
import { ServerParseFallback } from '../services/ServerParseFallback';
import { ShareCandidateDispatcher } from '../services/ShareCandidateDispatcher';
import { QualityProbe, QualityOption, QualityFetchResult } from '../services/QualityProbe';
import { PageMediaProbe, PageMediaCandidate, PageMediaResult } from '../services/PageMediaProbe';
import { GenericPageSniff, GenericPageSniffResult } from '../services/GenericPageSniff';
import { OneDriveShare } from '../services/OneDriveShare';
import { PikPakShare } from '../services/PikPakShare';
import { QuarkShare } from '../services/QuarkShare';
import { BaiduShare } from '../services/BaiduShare';
import { WeixinChannelsShare } from '../services/WeixinChannelsShare';
import { extOfFile } from '../services/FilePostProcess';
import { formatSize, guessFileName, maskUrlPassword } from '../utils/UrlUtils';
import { HttpClient } from '../utils/HttpClient';
import { RegrabHost, RegrabResult, RegrabFn } from '../components/RegrabHost';
import { CdpFetcher, CapturedPlaylist } from '../services/CdpFetcher';
import { CdpPassiveSniffer } from '../services/CdpPassiveSniffer';
import { buildMsBarContent, MsBarParams, MultiSelectBarHost, MS_BAR_SWAP_DELAY_MS } from '../components/MultiSelectBarDialog';
import { logInfo, logWarn, redactUrlForLog } from '../utils/Logger';
import { LOGIN_HINT_BAIDU, LOGIN_HINT_YOUTUBE_AGE, logLoginHint } from '../utils/LoginHints';
import { UiActivity } from '../utils/UiActivity';
import { ClipboardReader } from '../services/ClipboardReader';
import { calcMenuWidth } from '../utils/MenuWidth';
import { NewDownloadDialog, DeleteConfirmDialog, ShareParseDialog, ShareResultDialog, SpeedLimitDialog, MirrorUrlDialog, QualitySelectDialog, ShareParsePanel } from '../components/TaskDialogs';
import { BatchDownloadDialog } from '../components/BatchDownloadDialog';
import { ExternalDownloadItem } from '../services/ExternalDownloadItem';
import { FileThumbnail } from '../components/FileThumbnail';
import { ThumbKind } from '../services/ThumbnailService';
import { GlassDialog, GlassConfirmDialog } from '../components/GlassDialog';
import { uiMaterial, ComponentContent } from '@kit.ArkUI';

/** 备用源弹窗控制器引用（闭包里比对当前控制器是否仍是自己开的那个） */
class MirrorControllerRef {
  current: CustomDialogController | null = null;
}

/** 状态文案 */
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

/** r491：定时开始时间的卡片/提示文案（如「12/3 23:00」） */
function formatScheduleTime(atMs: number): string {
  const d: Date = new Date(atMs);
  const hh: string = `${d.getHours()}`.padStart(2, '0');
  const mm: string = `${d.getMinutes()}`.padStart(2, '0');
  return `${d.getMonth() + 1}/${d.getDate()} ${hh}:${mm}`;
}

/** r491：外部分享分流用——URL 路径尾像不像一个直链文件（已知媒体/文档/压缩包扩展名） */
function looksLikeDirectFileUrl(url: string): boolean {
  const path: string = url.split('?')[0].split('#')[0];
  const ext: string = extOfFile(path.substring(path.lastIndexOf('/') + 1));
  const exts: string[] = [
    // 安装包/可执行
    'hap', 'apk', 'aab', 'ipa', 'exe', 'msi', 'dmg', 'pkg', 'deb', 'rpm', 'appimage',
    // 压缩包/镜像
    'zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'zst', 'iso', 'img', 'bin',
    // 视频
    'mp4', 'mkv', 'mov', 'webm', 'm4v', 'ts', 'm2ts', 'avi', 'wmv', 'flv', 'mpg',
    'mpeg', '3gp', 'rmvb', 'vob', 'm3u8', 'mpd',
    // 音频
    'mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus', 'wma', 'ape', 'mid', 'midi',
    // 图片
    'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg', 'heic', 'heif', 'avif', 'tif', 'tiff', 'ico',
    // 文档/电子书/字幕
    'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt', 'csv', 'md', 'epub',
    'mobi', 'azw3', 'chm', 'srt', 'ass', 'vtt', 'json', 'xml',
    // 字体/其他
    'ttf', 'otf', 'woff', 'woff2', 'torrent'];
  return exts.includes(ext);
}

/** Content-Type 是否像文件直链（非 HTML 页面）：附件/媒体/应用类一律文件 */
function isFileContentType(contentType: string, contentDisposition: string): boolean {
  const disp: string = contentDisposition.toLowerCase();
  if (disp.indexOf('attachment') >= 0) {
    return true;
  }
  const ct: string = contentType.split(';')[0].trim().toLowerCase();
  if (ct.length === 0 || ct === 'text/html' || ct === 'application/xhtml+xml') {
    return false;
  }
  return ct.startsWith('application/') || ct.startsWith('video/') ||
    ct.startsWith('audio/') || ct.startsWith('image/') || ct.startsWith('font/') ||
    ct === 'text/plain' || ct === 'text/csv' || ct === 'text/markdown';
}

/** 从 Content-Disposition 抠文件名（filename*=UTF-8'' 优先，其次 filename=） */
function fileNameFromDisposition(contentDisposition: string): string {
  const star: RegExpExecArray | null =
    /filename\*\s*=\s*(?:UTF-8|utf-8)''([^;]+)/i.exec(contentDisposition);
  if (star !== null) {
    try {
      return decodeURIComponent(star[1].trim());
    } catch (e) {
      return star[1].trim();
    }
  }
  const plain: RegExpExecArray | null =
    /filename\s*=\s*"?([^";]+)"?/i.exec(contentDisposition);
  return plain !== null ? plain[1].trim() : '';
}

/** r270：卡片在屏幕上的位置（长按菜单定位用） */
interface ItemArea {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** r270：菜单弹出偏移（相对屏幕左上角，单位 vp） */
interface MenuOffset {
  dx: number;
  dy: number;
}

/** r384：HLS 显示速度的事件采样点（进度事件到达时刻 + 当时已下载字节） */
interface HlsSpeedSample {
  t: number;
  bytes: number;
}

/** 直链下载前探测结果（大小 + 分辨率，探不到为 0） */
interface DirectProbeInfo {
  size: number;
  width: number;
  height: number;
}

/** r886：剪贴板自动提示的识别结果（label 直接标在提示里） */
interface ClipboardLinkInfo {
  url: string;
  label: string;
  host: string;
}

/** r886：剪贴板链接去重指纹——只存双哈希，不把原链接（含签名/提取码）落盘 */
function clipboardLinkHash(url: string): string {
  let h1: number = 2166136261;
  let h2: number = 5381;
  for (let i: number = 0; i < url.length; i++) {
    const c: number = url.charCodeAt(i);
    h1 = Math.imul(h1 ^ c, 0x1000193);
    h2 = Math.imul(h2, 33) ^ c;
  }
  return `${(h1 >>> 0).toString(16)}_${(h2 >>> 0).toString(16)}_${url.length}`;
}

/** r886：抠小写 hostname（去 userinfo 与端口；非法地址回空串） */
function clipboardHostOf(url: string): string {
  const m: RegExpExecArray | null = /^[a-z][a-z0-9+.-]*:\/\/([^/?#]+)/i.exec(url);
  if (m === null) {
    return '';
  }
  let authority: string = m[1];
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  if (authority.startsWith('[')) {
    const close: number = authority.indexOf(']');
    return close > 0 ? authority.substring(1, close).toLowerCase() : '';
  }
  const colon: number = authority.indexOf(':');
  return (colon >= 0 ? authority.substring(0, colon) : authority).toLowerCase();
}

/** r886：抠 URL 路径（不含查询与片段） */
function clipboardPathOf(url: string): string {
  const schemeEnd: number = url.indexOf('://');
  if (schemeEnd < 0) {
    return '';
  }
  const rest: string = url.substring(schemeEnd + 3);
  const slash: number = rest.indexOf('/');
  if (slash < 0) {
    return '/';
  }
  return rest.substring(slash).split('#')[0].split('?')[0];
}

/** r886：直链扩展名 → 提示里的类型名；非直链回空串 */
function clipboardDirectLabel(ext: string): string {
  if (ext === 'm3u8') {
    return 'HLS 流';
  }
  if (ext === 'mpd') {
    return 'DASH 流';
  }
  if (['hap', 'apk', 'aab', 'ipa', 'exe', 'msi', 'dmg', 'pkg', 'deb', 'rpm', 'appimage']
    .includes(ext)) {
    return '安装包直链';
  }
  if (['zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'zst', 'iso', 'img', 'bin']
    .includes(ext)) {
    return '压缩包直链';
  }
  if (['mp4', 'mkv', 'mov', 'webm', 'm4v', 'ts', 'm2ts', 'avi', 'wmv', 'flv', 'mpg',
    'mpeg', '3gp', 'rmvb', 'vob'].includes(ext)) {
    return '视频直链';
  }
  if (['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus', 'wma', 'ape', 'mid', 'midi']
    .includes(ext)) {
    return '音频直链';
  }
  if (['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg', 'heic', 'heif', 'avif', 'tif',
    'tiff', 'ico'].includes(ext)) {
    return '图片直链';
  }
  if (['pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt', 'csv', 'md', 'epub',
    'mobi', 'azw3', 'chm', 'srt', 'ass', 'vtt'].includes(ext)) {
    return '文档直链';
  }
  return looksLikeDirectFileUrl(`https://example.invalid/file.${ext}`) ? '文件直链' : '';
}

@Component
export struct HomeTab {
  /** 顶部安全区高度（vp）：沉浸式下顶栏避让状态栏用，照抄 BrowserLite 同款写法 */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  @State tasks: DownloadTaskInfo[] = [];
  /** r370：主题重画计数（MainTabs / BrowserLite 同款式）。根 Stack 的底色
   * 表达式只调 Theme.background() 静态方法、不读任何 @State，ArkUI 细粒度
   * 渲染下它不在任何状态的依赖集里、首帧求值后永不重算——切深色后任务卡
   * （ForEach 依赖 tasks）已变深、页底却冻在浅色（用户 r369 截图实证）。
   * 故让底色表达式显式读本计数，主题监听里自增，底色随之即时重算。 */
  @State themeTick: number = 0;
  @State loading: boolean = true;
  /** r886：剪贴板自动提示当前链接与识别类型（弹窗内容直读） */
  @State clipboardPromptUrl: string = '';
  @State clipboardPromptLabel: string = '';
  /** 分段：'downloading' 下载中 / 'completed' 已完成 */
  @State segment: string = 'downloading';
  /** r808：首页改单列表切换（去掉双页 Swiper）——下载中/已完成共用
   * 一个 List、一个 Scroller（TabScrollers.home），点按分段只落 segment
   * 换 visibleTasks 数据源。拖选/边缘自动滚动整套照文件页单当前列表
   * 口径：拖选层、行坐标、列表边界、Scroller 恒指向同一可见列表，
   * 不再有双页同挂载时 segment 与实际页脱节滚错页的问题 */
  /** r364：分段组件本体迁 MainTabs 根原生标题栏的 bottomBuilder（标题栏托管，
   * 用户点选的收尾路线）——r357–r363 七版实证：ArkUI 具名组件材质在页内
   * 一律不渲染（两代 SegmentButton、tab/capsule 两型、门控/无门控/默认
   * 实例、撤带模糊、流内托管全排除），只有 HDS 托管面（标题栏/底栏）出
   * 材质；官方生效范围亦称名单外组件只在 Navigation 标题栏/底部 TabBar
   * 生效。本页只保留 segment 字符串这一状态本体：标题栏分段点按经
   * 'homeSegmentRequestSignal' 信号 + 'homeSegmentRequestIndex' 值键回到
   * 本页（见 onHomeSegmentRequestSignal），本页把分段下标与计数经
   * 'homeBarSegmentIndex' / 'homeDlCount' / 'homeCompCount' 发布给标题栏
   * 渲染（见 syncSegmentButton）。本页内不再有分段组件。 */
  /** r430：搜索关键词仍为本页状态本体——过滤口径不变（visibleTasks 读
   * 本字段）；写入方改标题栏搜索行：栏内输入/✕ 清空写 AppStorage
   * 'homeKeyword'，本页经 barHomeKeyword 镜像 Watch 落本字段（见
   * onBarHomeKeywordChanged）。原页内展开态 searching 与标题行 🔍 钮
   * 一并删除（搜索框改常驻标题栏 bottomBuilder，见 MainTabs 的
   * homeBarSearchRow） */
  @State searchKeyword: string = '';
  /** r355：tasks 变更版本号——本页改 tasks 的路径是封闭集（三个引擎监听 +
   * themeListener + aboutToAppear），每处改完自增，供 visibleTasks / 计数缓存判失效。
   * r384：改 @State——原普通字段不被细粒度渲染追踪：监听确实 splice 了 @State
   * tasks（用户点分段切换即见新数据可证），但调 visibleTasks() 的构建器重跑要靠
   * 它读过的 @State 变化触发，memo 命中路径只比对本字段、不读 tasks，于是无人
   * 重跑、卡片冻在旧快照；改 @State 后每次自增即触发重算（与 r370 themeTick 同理） */
  @State tasksVersion: number = 0;
  /** r751：首批渲染上限——任务多时先渲首批、其余分批补齐（scheduleRenderBatch），
   * 防冷启动长列表一次性建卡卡住首帧；0 = 不限（分批完成/任务少时） */
  @State renderLimit: number = 0;
  private renderBatchTimer: number = -1;
  private renderBatchStartedAt: number = 0;
  /** r751：Regrab 宿主延后挂载（首帧后才挂隐藏 Web，见 aboutToAppear） */
  @State regrabMounted: boolean = false;
  private regrabMountTimer: number = -1;
  /** r566：1 秒节拍计数（onStallTick 每拍自增）。r567 改挂法：r566 把
   * 节拍塞进 ForEach 复合 key，下载中项身份每秒变化、列表 remove/
   * insert 动画致卡片双影重叠（真机录屏实证）。改由卡面表达式内部读
   * 本字段挂响应式依赖（progressPercent / taskMetaText / taskSpeedText
   * 下载中分支开头读，见 stallTickDep）——节拍自增只重算读过它的
   * 进度条/副文案/速度表达式，ForEach key 恢复稳定、项不重建、无
   * 增删动画。表达式重算时经 liveTask 读引擎活对象，不吃闭包里的
   * 旧克隆快照 */
  @State stallTickCount: number = 0;
  /** r542：r537 在此加的 shapeVersion（构成变化才自增的第二失效键）已整套
   * 撤除——复盘定案：visibleTasks / 计数缓存的失效键回到 tasksVersion 单键
   * （406 原式）。r537 的问题不在缓存算错，而在把 tasksVersion 换出缓存签
   * 名后，缓存命中时的 visibleTasks() 不再读 tasksVersion / tasks 两个
   * @State——V1 细粒度渲染下，列表分支与 ForEach 的重跑依赖正锚在这两个
   * 读取上（r384 实证过的疾病换了个入口复发）：引擎事件照常改数据、触发
   * 链却时灵时不灵，列表冻在旧段快照上、靠 1 秒停滞节拍与零星事件偶然
   * 纠正，录屏里就是两段列表无点按交替。重算成本（小列表 slice+sort+
   * filter）本就可忽略，正确性优先，逐事件全量失效的 406 口径恢复 */
  private visibleCacheVersion: number = -1;
  private visibleCacheSegment: string = '';
  private visibleCacheKeyword: string = '';
  private visibleCache: DownloadTaskInfo[] = [];
  /** r355：分段计数缓存（签名 = 版本号），与 visibleCache 同因 */
  private countsCacheVersion: number = -1;
  private dlCountCache: number = 0;
  private compCountCache: number = 0;
  /** 多选模式（r291：变化时同步 AppStorage 'homeMultiSelect'，供 MainTabs.onBackPress 判断返回手势是否先退出多选） */
  @Watch('onMultiSelectChanged') @State multiSelect: boolean = false;
  /** r364：选中集每次整表重赋值都经此 Watch 把计数发布给标题栏（本页所有写入点均为整表赋值，无漏报） */
  @Watch('onSelectedTasksChanged') @State selectedTaskIds: string[] = [];
  /** 593修复(3611)：选中集 Set 缓存（引用未变复用），卡面 includes 改 O(1) has */
  private selectedTaskIdsCacheRef: string[] | null = null;
  private selectedTaskIdsCache: Set<string> = new Set<string>();
  /** r832：滑动多选会话态（系统文件管理同款，用户 2026-12-21 定版）——
   * 只有右侧勾选列条带（dragSelStrip，右缘 64vp）负责刷选，列表主体
   * 上下滑永远是原生滚动。active：本次拖动是否已起手；select：方向由
   * 起手行定（未选→整段选、已选→整段取消）；startId/anchorIdx：起手
   * 行即锚点（startId 兼收尾守卫）；base：拖选开始前的选中集快照——
   * 每次应用都以 base 为底、只把锚点到当前手指行之间的范围设为目标
   * 状态，往回滑退出范围的行自动恢复拖前状态，不重复翻转 */
  private dragSelActive: boolean = false;
  private dragSelSelect: boolean = true;
  private dragSelStartId: string = '';
  private dragSelAnchorIdx: number = -1;
  private dragSelBase: string[] = [];
  // r859 刷选增量：base 集 + 上次已应用范围
  private dragSelBaseSet: Set<string> = new Set<string>();
  private dragSelLastLo: number = -1;
  private dragSelLastHi: number = -1;
  private dragSelLastAnchor: number = -1;
  /** r447：滑动多选收尾时记下的起手行 click 守卫——若框架在手势收尾后
   * 仍把这次触摸的 click 派给起手行卡片，onClick 命中守卫即跳过一次
   * （否则刚应用的方向会被点按切换翻回去）；守卫由下一次 List 触摸
   * Down 无条件清除，不会误伤后续真实点按 */
  private dragSelClickGuard: string = '';
  /** r448：滑动多选边缘自动滚动会话态——fingerY：最近一次手势事件的
   * 手指全局 Y（手指停在边缘区时手势事件停发，定时器靠它判定方向与
   * 步长）；listTop /
   * listBottom：List 本体全局纵区段（List.onAreaChange 实测，0 = 未知、
   * 自动滚动不启用）；autoTimer：边缘滚动定时器 id（-1 = 未跑） */
  private dragSelFingerY: number = 0;
  private dragSelTouchDownY: number = -1; // r894 落指 Y（刷选锚点）
  private dragSelListTop: number = 0;
  private dragSelListBottom: number = 0;
  private dragSelAutoDs: displaySync.DisplaySync | null = null; // r859 按帧驱动
  private dragSelAutoLastTs: number = 0;
  private dragSelAutoStuckSince: number = 0;
  /** r448：边缘自动滚动到头检测——autoPrevOffset：上一 tick 滚动前
   * 的列表偏移；autoStuckArm：已发过至少一次滚动（下一 tick 若偏移
   * 纹丝不动即判定到头停表） */
  private dragSelAutoPrevOffset: number = 0;
  private dragSelAutoStuckArm: boolean = false;
  /** r807：到头判定防误停——偏移连续不变拍数，满 3 拍才停表
   * （单拍不变可能只是滚动尚未生效/回弹，旧逻辑一拍即停、
   * 手指停住不动时不再重启，拖到底部选不到下面） */
  private dragSelAutoStuckCount: number = 0;
  /** r449：智感握姿（用户拍板「握姿优先」路线）——订阅 multimodalAwareness
   * motion 的 holdingHandChanged：左手握持 → + 号 FAB 滑到左下，右手握持
   * → 回右下；双手 / 未握持 / 未知保持当前侧不抖动。该事件无初始值查询
   * 接口，未收到事件前恒默认右下。订阅幂等（aboutToAppear 与 onHomeShown
   * 共用，与 attachEngineListeners 同生命周期口径）；权限缺失 / 设备不
   * 支持（801）时订阅抛错被吞、静默降级，FAB 恒右下、无崩溃。
   * fabShiftX：FAB 在 BottomEnd 基准位（右 margin 16）之上的横向平移量，
   * 左侧落点是右侧的镜像：位移 = -(栈宽 − 盘宽 56 − 两侧 margin 16×2)；
   * 栈宽由根 Stack.onAreaChange 实测（fabStackWidth，0 = 未知时不平移） */
  @State fabLeft: boolean = false;
  @State fabShiftX: number = 0;
  private fabStackWidth: number = 0;
  private fabHandSubbed: boolean = false;
  /** r476：FAB 真沉浸光感（华为 2026-12-02 官方回复定案：Toggle 在页面全部
   * 区域可用沉浸光感，官方 demo 即以 Toggle(ToggleType.Button) 做悬浮钮）——
   * 「真材质 + 角落翻转不可兼得」的旧结论就此作废，宿主换 Toggle 后握姿翻转
   * 与真材质并存。支持性与材质实例只算一次（材质对象不可变，不要每次 build
   * 现造，同 Theme 的缓存口径）；materialColor = FAB 蓝 #007AFF（r480：
   * 原按 demo 口径用半透明版 #80007AFF，真机实证 THIN 材质在浅色页底上
   * 把蓝冲淡、用户要求恢复旧蓝盘同色，故改回不透明原色）。fabToggleOn 是 Toggle 的
   * 选中态载体，onChange 执行动作后立刻复位 false，按钮恒回未选中样式。
   * r479：复位要成立须配双保险——onChange 里 false 赋 false 会被 @State
   * 等值跳过、Toggle 内部选中态没同步回去，默认 selectedColor 蓝填充
   * 残留（浏览三钮真机实证，同写法同隐患）；故 isOn 改 $$ 双向绑定
   * （toggle.d.ts 已验明支持 $$：点按真变 true、复位成真变化强制重
   * 渲染），且 selectedColor 设透明、选中态根本不画填充
   * r483：材质改按主题双份缓存、取值走 currentFabMaterial()（与
   * BrowseTab r481 同款式）——只为 lightEffect 按主题分色：浅色
   * '#007AFF'、深色 '#FFFFFF'（用户定版「滑动光效浅色统一蓝、深色
   * 统一白」）；tint 两份都是 '#007AFF'（r480 定版、不随主题变），
   * style/colorInvert/interactive 两份逐项相同 */
  @State fabToggleOn: boolean = false;
  private fabMaterialSupported: boolean = uiMaterial.isImmersiveMaterialSupported();
  private fabMaterialLight: uiMaterial.ImmersiveMaterial | undefined = undefined;
  private fabMaterialDark: uiMaterial.ImmersiveMaterial | undefined = undefined;
  private fabMaterialStrength: string = ''; // r825 厚度变化时失效 FAB 材质缓存
  private holdingHandListener: (status: motion.HoldingHandStatus) => void = (status: motion.HoldingHandStatus): void => {
    if (status === motion.HoldingHandStatus.LEFT_HAND_HELD) {
      this.setFabSide(true);
    } else if (status === motion.HoldingHandStatus.RIGHT_HAND_HELD) {
      this.setFabSide(false);
    }
  };
  /**
   * r483：当前主题下的 FAB 材质。开头读 themeTick 挂主题依赖（本页
   * themeListener 在切外观时自增它，FAB 的 build 求值期内读到即进
   * 依赖集，与 BrowseTab currentStartBtnMaterial 同理）——活页切外
   * 观时 FAB 光效色即时跟变。不支持材质时返回 undefined（Toggle 回
   * 落原蓝盘 + 旧阴影，与改前一致）。
   */
  private currentFabMaterial(): uiMaterial.ImmersiveMaterial | undefined {
    if (!this.fabMaterialSupported) {
      return undefined;
    }
    if (this.fabMaterialStrength !== Theme.materialStrength()) {
      this.fabMaterialStrength = Theme.materialStrength();
      this.fabMaterialLight = undefined;
      this.fabMaterialDark = undefined;
    }
    if (this.themeTick >= 0 && Theme.isDark()) {
      if (this.fabMaterialDark === undefined) {
        this.fabMaterialDark = new uiMaterial.ImmersiveMaterial({
          style: Theme.styleOf(Theme.materialStrength()), // r825 档位同底栏，仅保留蓝色身份赋色
          materialColor: '#CC007AFF', // r818 FAB 80% 蓝保身份色又透材质
          colorInvert: true,
          interactive: true,
          lightEffect: { color: '#FFFFFF' }
        });
      }
      return this.fabMaterialDark;
    }
    if (this.fabMaterialLight === undefined) {
      this.fabMaterialLight = new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.THIN,
        materialColor: '#CC007AFF', // r818 FAB 80% 蓝保身份色又透材质
        colorInvert: true,
        interactive: true,
        lightEffect: { color: '#007AFF' }
      });
    }
    return this.fabMaterialLight;
  }
  /** r452：FAB 显隐与页签栏同步（推翻 r450 的独立滚动链）——r450 时
   * FAB 由任务 List 的 onScrollStart / onScrollStop 独立驱动（起滚即
   * 藏、停滚即现），与 r451 页签栏的方向隐藏（下滑藏、上滑现）步调
   * 不一：下滑停滚后栏还藏着、FAB 却独自浮现，上滑时栏已回、FAB 还
   * 藏着（用户报「悬浮蓝色加号按钮和底部导航栏不同步」）。本版撤掉
   * FAB 自己的滚动门，显隐改与页签栏共用同一状态：本体 if 条件 =
   * !multiSelect（r276 最高优先，不变）&& !fabBarHidden；fabBarHidden
   * 是 'tabBarScrollHidden' 桥的镜像（与 MainTabs 同式 @StorageProp
   * 消费同一本体），由本页的 TabBarScrollHideTracker 写入——滑到底部
   * 两者同藏、离开底部两者同现、到顶同显（2026-12-20 用户定版）。显隐
   * 转场仍是本体 200ms 透明度淡变，与栏的原生动画读作同一动作。
   * r453：撤除 r450 的静止自动变淡（用户「我不要自动变淡」）——
   * fabDimmed 状态与变淡计时整套删除，FAB 可见时恒实心（opacity 1） */
  @StorageProp('tabBarScrollHidden') fabBarHidden: boolean = false;
  /** r451：底部页签栏滚动隐藏跟踪器（滑到底部才隐藏、离开底部恢复，判定与阈值
   * 见 TabScrollers 的 TabBarScrollHideTracker 注）——任务 List 的
   * onDidScroll 喂当前 offset，多选期间 suppressed 让位多选规则；
   * 结果写 'tabBarScrollHidden' 桥：MainTabs 据此显隐页签栏，r452 起
   * 本页亦以同桥镜像（fabBarHidden）驱动 FAB 显隐，两者同源同步 */
  private barScrollHide: TabBarScrollHideTracker = new TabBarScrollHideTracker();
  /** r291：退出多选信号（MainTabs.onBackPress 在多选时自增 'homeMultiExit' 并消费返回手势，本页收到后退出多选） */
  @StorageProp('homeMultiExit') @Watch('onHomeMultiExitSignal') homeMultiExit: number = 0;
  /** r404：底部避让高度（与 MainTabs 同键同默认值）——多选操作条下移到页签栏
   * 原位时，距底与页签栏 barBottomMargin 同式 max(bottomInsetVp, 28) + 8 */
  @StorageProp('bottomInsetVp') bottomInsetVp: number = 20;
  /** r343：切页签退出多选信号（MainTabs 在 HdsTabs.onChange 真切换时自增 'multiSelectExitSignal'，本页收到后退出多选） */
  @StorageProp('multiSelectExitSignal') @Watch('onTabSwitchMultiExitSignal') multiSelectExitSignal: number = 0;
  /** r364：标题栏托管桥——MainTabs 根标题栏的点按经下列信号键回到本页（r353 同款
   * lastValue 守卫：@StorageProp 初次同步也会触发 Watch，值未变直接返回） */
  /** r430：标题栏搜索行的关键词桥（与 FileListView 的 barKeyword 同构）：
   * 栏侧写 AppStorage 'homeKeyword' 本体，本页 Watch 落 searchKeyword */
  @StorageProp('homeKeyword') @Watch('onBarHomeKeywordChanged') barHomeKeyword: string = '';
  @StorageProp('homeMultiSelectToggleSignal') @Watch('onHomeMultiSelectToggleSignal') homeMultiSelectToggleSignal: number = 0;
  @StorageProp('homeMoreMenuSignal') @Watch('onHomeMoreMenuSignal') homeMoreMenuSignal: number = 0;
  @StorageProp('homeSelectAllSignal') @Watch('onHomeSelectAllSignal') homeSelectAllSignal: number = 0;
  @StorageProp('homeSegmentRequestSignal') @Watch('onHomeSegmentRequestSignal') homeSegmentRequestSignal: number = 0;
  /** r379：Home 重新可见信号（MainTabs 在 Home 目标页 onShown 与切回首页页签时
   * 自增 'homeShownTick'）——本页收到后重挂引擎/主题监听并与引擎全量对齐：
   * 目标页被压栈页（如日志页）盖住时 aboutToDisappear 摘掉全部监听、返回时
   * aboutToAppear 不重跑，监听就此丢失、卡片冻在加载快照上（r378 真机实证：
   * 引擎在后台照常下载，卡片一直停在已暂停 + 旧字节数、无分片数） */
  @StorageProp('homeShownTick') @Watch('onHomeShown') homeShownTick: number = 0;
  /** r886：应用回前台信号（EntryAbility.onForeground 自增）——复制链接后
   * 重新打开 App 时据此查剪贴板并自动提示；冷启动由 aboutToAppear 兜底 */
  @StorageProp('appForegroundTick') @Watch('onAppForegroundSignal') appForegroundTick: number = 0;
  /** r382：通知点击动作桥（EntryAbility.captureNotifyAction 在点完成/失败通知时
   * 写 'notifyOpenAction'）——本页 Watch 收到非空值就消费一次（开文件/进详情，
   * 见 consumePendingNotifyAction）；冷启动时 Watch 不补发，靠 aboutToAppear 里
   * 读 EntryAbility 静态字段兜底，两路共用同一消费方法、先清后做只消费一次 */
  @StorageProp('notifyOpenAction') @Watch('onNotifyOpenSignal') notifyOpenAction: string = '';
  /** r491：外部分享链接桥（EntryAbility 在智能下载关闭时写入 'sharedInUrl'）——
   * 与通知点击同款双路消费：Watch 收热启动分享，aboutToAppear 读静态字段捡
   * 冷启动分享（见 consumeSharedInUrl） */
  @StorageProp('sharedInUrl') @Watch('onSharedInSignal') sharedInUrl: string = '';
  /** 外部批量下载清单到达信号：弹出「解析目录」勾选确认 */
  @StorageProp('externalBatchTick') @Watch('onExternalBatchSignal') externalBatchTick: number = 0;
  /** r491：分享解析弹窗的预填文案（外部分享分流时把链接原文带进去，其余入口为空） */
  @State sharePrefillText: string = '';
  /** r491：单任务限速弹窗控制器（长按菜单「限速」用） */
  private speedLimitController: CustomDialogController | null = null;
  /** Phase 4：添加备用源弹窗控制器（长按菜单用） */
  private mirrorController: CustomDialogController | null = null;
  private lastHomeShownTick: number = 0;
  private lastAppForegroundTick: number = 0;
  /** r886：剪贴板自动提示会话态——检查串行化、空读重试、弹窗占用与
   * 本进程已提示指纹（持久指纹另存 preferences，见 rememberClipboardLink） */
  private clipboardCheckTimer: number = -1;
  private clipboardCheckInFlight: boolean = false;
  private clipboardCheckPending: boolean = false;
  private clipboardPromptOpen: boolean = false;
  private clipboardSeenMemory: Set<string> = new Set<string>();
  private lastMultiSignal: number = 0;
  private lastMoreSignal: number = 0;
  private lastSelectAllSignal: number = 0;
  private lastSegmentSignal: number = 0;
  /** 长按菜单的任务 */
  @State menuTask: DownloadTaskInfo | null = null;
  /** 新建下载编辑器 */
  @State showEditor: boolean = false;
  @State editorUrl: string = '';
  @State editorFileName: string = '';
  /** 编辑器模式：'url' 普通链接 / 'm3u8' M3U8 链接（建任务时传 isHls=true）/ 'ftp' FTP（r339） */
  @State editorMode: string = 'url';
  /** r312：分享解析（抖音/小红书/YouTube）的结果与接棒标记（解析弹窗关闭后据此打开结果弹窗） */
  @State shareResult: ShareParseResult | null = null;
  private shareParseOk: boolean = false;
  /** r886：分享解析/结果弹窗是否开着（剪贴板提示避让，防双弹窗叠） */
  private shareDialogOpen: boolean = false;
  /** r751：分享解析会话（四平台分流抽到 ShareParseSession，隐藏 Web 提取函数
   * 由解析弹窗注册进会话字段）；shareParseGeneration 绑定弹窗会话——旧解析
   * 迟到返回不得覆盖新弹窗的 shareResult（593修复 2373） */
  private shareSession: ShareParseSession = new ShareParseSession();
  private shareParseGeneration: number = 0;
  /** 删除确认弹窗 */
  @State showDeleteConfirm: boolean = false;
  @State deleteTaskId: string = '';
  @State deleteTaskName: string = '';
  /** 退出弹窗 */
  @State showExit: boolean = false;
  /** 启动自动续传只跑一次（页签常驻挂载，aboutToAppear 只跑一次；即使重跑也不重复续传） */
  private autoResumed: boolean = false;

  private engine: DownloadEngine = DownloadEngine.getInstance();
  /** r401：隐藏 Web 重抓宿主（RegrabHost）经 registerRegrab 登记进来的重抓函数 */
  private regrabFn: RegrabFn | null = null;
  /** r401：已有任务在重抓中（宿主同时只跑一次，这里先挡住并发点按） */
  private regrabBusy: boolean = false;
  /** r384：HLS 卡片显示速度的事件采样（每任务一组 {时刻, 已下载字节}，只留近
   * 30 秒、上限 40 点）——引擎的 2 秒滑动窗口速度对 HLS 恒为 0（进度事件按分片
   * 批次簇发、间隔 >2 秒，窗口永远采不到字节增量），卡片改用事件时间戳算尾部
   * 平均速度（见 hlsDisplaySpeed）。纯数据收集，与渲染修复无关 */
  private hlsSpeedSamples: Map<string, HlsSpeedSample[]> = new Map<string, HlsSpeedSample[]>();
  /** r475：停滞节拍定时器（1 秒）——分片批次被节流卡住时进度事件断流，卡片
   * 无人重渲染，hlsDisplaySpeed 的停滞判定没机会被求值、速度冻在卡住前的值
   * （真机实证：后台节流卡 61 秒、卡面恒显 4.7M，详情图表却如实归零）。本
   * 定时器只在「本页签可见且有 DOWNLOADING 任务」时运行，每拍沿进度事件
   * 同款路径（tasksVersion++ + tasks 整体赋值）轻推一次重渲染，不改任何
   * 数据；启停由 syncStallTickTimer 按可见态与任务态校准（见该方法） */
  private stallTickTimer: number = -1;
  /** r475：本页签当前是否可见（首页页签选中且未被压栈页盖住）——
   * aboutToAppear / onHomeShown 置真，aboutToDisappear 置假；切去其它页签
   * 经 onTabSwitchMultiExitSignal 的延后复查置假（切回首页时 homeShownTick
   * 同批自增、复查据 homeShownGeneration 已变放行） */
  private homeTabShown: boolean = true;
  /** r475：onHomeShown 实际执行次数（过守卫才自增），供切页签延后复查判别
   * 「本批信号里是否夹着切回首页」——与 homeShownTick 的写入时序无关 */
  private homeShownGeneration: number = 0;
  private progressListener: (e: ProgressEvent) => void = (e: ProgressEvent) => {
    const idx: number = this.tasks.findIndex((t: DownloadTaskInfo) => t.id === e.taskId);
    if (idx < 0) {
      return;
    }
    // 网速采样不限 HLS：DASH/直播/直链在引擎 2 秒窗口速度为 0 时（分片批次
    // 间隔 >2 秒）卡面改用本采样算尾部平均，见 taskSpeedText。同字节去重，
    // 免得重复点把平均压低/掩盖停滞（recordHlsSpeedSample 内处理）
    if (e.status === TaskStatus.DOWNLOADING) {
      this.recordHlsSpeedSample(e.taskId, e.downloadedSize);
    }
    const updated: DownloadTaskInfo = this.tasks[idx].clone();
    updated.downloadedSize = e.downloadedSize;
    updated.totalSize = e.totalSize;
    updated.speed = e.speed;
    updated.status = e.status;
    this.tasks.splice(idx, 1, updated);
    // r542：r537 在此加的「状态变才废缓存、纯进度原地换缓存克隆」已撤——
    // 原地换克隆的前提是缓存签名（shapeVersion）不变，而签名不变时
    // visibleTasks 命中缓存、不读 tasksVersion/tasks，列表重跑的依赖锚被
    // 抽走（见 shapeVersion 旧字段处 r542 注）。回到 406 原式：每个进度
    // 事件都经下面的 tasksVersion++ 全量失效，下一拍 build 必重算
    this.tasksVersion++;
    this.syncSegmentButton();
    // r386：r384 的计数器自增在真机上不触发列表重绘（16:31 日志+截图实证：
    // 卡片停在 resync 快照上、切分段才刷新）；resync 之所以有效是因为它整体
    // 赋值了新数组——监听改完数据后同样补一次整体赋值（slice 浅拷贝，任务
    // 对象本身已是替换过的克隆），与 resync 走同一条触发路径。
    this.tasks = this.tasks.slice();
    // r894：状态迁移可能让选中任务离开当前分段，裁剪不可见选中
    if (this.multiSelect && this.selectedTaskIds.length > 0) { this.syncVisibleSelection(); }
    // r475：任务态可能刚进入 DOWNLOADING，校准停滞节拍定时器启停
    this.syncStallTickTimer();
  };
  /** r783：乐观删除中 id 集——卡片已先移除，后台删相册/引擎期间迟到
   * 状态事件不得把卡片推回；保留/失败恢复时先摘除再放回 */
  private deletingTaskIds: Set<string> = new Set<string>();
  private statusListener: (task: DownloadTaskInfo) => void = (task: DownloadTaskInfo) => {
    if (this.deletingTaskIds.has(task.id)) {
      return;
    }
    if (task.status === TaskStatus.COMPLETED || task.status === TaskStatus.FAILED ||
      task.status === TaskStatus.CANCELED || task.status === TaskStatus.PAUSED) {
      this.hlsSpeedSamples.delete(task.id);
    }
    const idx: number = this.tasks.findIndex((t: DownloadTaskInfo) => t.id === task.id);
    if (idx >= 0) {
      this.tasks.splice(idx, 1, task);
    } else {
      this.tasks.unshift(task);
    }
    this.tasksVersion++;
    this.syncSegmentButton();
    // r386：同 progressListener——改完数据后整体赋值一次，触发列表重绘
    this.tasks = this.tasks.slice();
    // r894：同 progressListener，裁剪迁移后不可见的选中
    if (this.multiSelect && this.selectedTaskIds.length > 0) { this.syncVisibleSelection(); }
    // r475：状态迁移可能让 DOWNLOADING 集合增减，校准停滞节拍定时器启停
    this.syncStallTickTimer();
  };
  private removeListener: (taskId: string) => void = (taskId: string) => {
    this.hlsSpeedSamples.delete(taskId);
    this.taskItemAreas.delete(taskId);
    if (this.selectedTaskIds.includes(taskId)) {
      this.selectedTaskIds = this.selectedTaskIds.filter((x: string) => x !== taskId);
    }
    const idx: number = this.tasks.findIndex((t: DownloadTaskInfo) => t.id === taskId);
    if (idx >= 0) {
      this.tasks.splice(idx, 1);
      this.tasksVersion++;
      this.syncSegmentButton();
      // r386：同 progressListener——改完数据后整体赋值一次，触发列表重绘
      this.tasks = this.tasks.slice();
    }
    // r475：被删的可能是最后一个 DOWNLOADING 任务，校准停滞节拍定时器启停
    this.syncStallTickTimer();
  };
  /** 主题变化监听：光感切主题时刷新任务列表，页面跟着变色。
   * r370：同时自增 themeTick——根 Stack 底色表达式显式读它才会被重算（见
   * themeTick 字段注），只刷 tasks 时底色不在依赖集里、切深色后页底冻浅色。 */
  private themeListener: () => void = () => {
    this.themeTick++;
    // r894：删除在途卡片不得被主题切换全量赋值推回
    this.tasks = this.engine.getAllTasks().filter((t: DownloadTaskInfo) => !this.deletingTaskIds.has(t.id));
    this.tasksVersion++;
    this.syncSegmentButton();
  };

  private menuController: CustomDialogController | null = null;
  private moreController: CustomDialogController | null = null;
  private addSheetController: CustomDialogController | null = null;
  private editorController: CustomDialogController | null = null;
  private clipboardPromptController: CustomDialogController | null = null;
  private shareParseController: CustomDialogController | null = null;
  private shareResultController: CustomDialogController | null = null;
  private batchDownloadController: CustomDialogController | null = null;
  /** r759：录制防重复提交 */
  private ytRecordStarting: boolean = false;
  /** r751：下载前画质确认弹窗控制器与会话代次——qualityGeneration 每开一轮
   * 探测自增，迟到探测结果按代次丢弃；qualityBusy 挡重复提交，busy 代次
   * 保证只有本轮能释放忙标记；pendingQualityOpen/qualityHandoffPending 是
   * 编辑器→画质弹窗的交接（先关编辑器再开画质，防双弹窗叠） */
  private qualityController: CustomDialogController | null = null;
  private pendingQualityOpen: (() => void) | null = null;
  private qualityHandoffPending: boolean = false;
  private qualityGeneration: number = 0;
  private qualityBusy: boolean = false;
  private qualityBusyGeneration: number = 0;
  private lastSniffChallengePending: boolean = false;
  private lastOneDriveShare: boolean = false;
  private regrabGeneration: number = 0;
  private hlsSpeedDiagLastLogMs: number = 0;
  private fabStackHeight: number = 0;
  private fabStackWidthMeasured: boolean = false;
  private taskMenuGeneration: number = 0;
  private deleteConfirmController: CustomDialogController | null = null;
  private browseConfirmController: CustomDialogController | null = null; // r824 浏览位置确认（真材质，替系统实底窗）

  /** r291：多选状态变化时发布到 AppStorage（MainTabs.onBackPress 据此决定返回手势先退出多选）
   * r406：操作条改弹窗承载，开/关也由本 Watch 驱动（进多选开、退多选关） */
  private onMultiSelectChanged(): void {
    AppStorage.setOrCreate<boolean>('homeMultiSelect', this.multiSelect);
    this.syncMsBarDialog();
    // r446：宿主挂载时序（闸门见 msHostShown 字段注）——每次状态变化先
    // 作废待发延时；进多选重新排队（回调内复查 multiSelect，期间已退
    // 出则不挂），退多选即刻撤挂（页签栏的恢复动画随 AppStorage 写在
    // 同一传播拍触发、在已空出的栏位里播，两栏不再重叠）
    if (this.msHostTimer >= 0) {
      clearTimeout(this.msHostTimer);
      this.msHostTimer = -1;
    }
    if (this.multiSelect) {
      this.msHostTimer = setTimeout(() => {
        this.msHostTimer = -1;
        if (this.multiSelect) {
          this.msHostShown = true;
        }
      }, MS_BAR_SWAP_DELAY_MS);
    } else {
      this.msHostShown = false;
      // r447：退多选时作废可能残留的滑动多选会话（防信号路径中途退出
      // 多选时拖动状态跨会话残留）
      this.dragSelActive = false;
      this.dragSelStartId = '';
      this.dragSelAnchorIdx = -1;
      this.dragSelBase = [];
      // r448：退多选同时停边缘自动滚动
      this.dragSelAutoStop();
    }
  }

  /** r406：多选操作条弹窗（内容见 MultiSelectBarDialog；盒子落在页签栏
   * 原位：底部边距与 r404 操作条同式）。r407：材质改挂内容胶囊本体，
   * 弹窗选项不再带 systemMaterial（真机不画盒面） */
  private msBarContent: ComponentContent<MsBarParams> | null = null;
  private msBarShown: boolean = false;
  /** r446：页内操作条宿主的挂载闸门（与 multiSelect 本体分开）——进多选
   * 先等页签栏隐藏动画走完（MS_BAR_SWAP_DELAY_MS）再置 true 挂载，退
   * 多选即刻置 false 撤挂；驱动见 onMultiSelectChanged，时序定案见
   * MultiSelectBarDialog 的 MS_BAR_SWAP_DELAY_MS 注 */
  @State msHostShown: boolean = false;
  private msHostTimer: number = -1;
  /** r406：弹窗三钮的动作信号（内容组件先写 'homeMsBarActionName' 再自增本键） */
  @StorageProp('homeMsBarActionSignal') @Watch('onHomeMsBarActionSignal') homeMsBarActionSignal: number = 0;
  private lastMsBarActionSignal: number = 0;

  private syncMsBarDialog(): void {
    if (this.multiSelect) {
      // r410 实验期断开：操作条改住 HdsTabs 迷你栏（MainTabs 的 miniBar 驱动，
      // 内容组件与桥不变），弹窗不再打开；openMsBarDialog 保留原样作回退
      // r417 定版：操作条改页内直挂（build 根 Stack 底部的
      // MultiSelectBarHost），弹窗路径继续休眠作回退、本方法仍不打开
      return;
    }
    this.closeMsBarDialog();
  }

  private openMsBarDialog(): void {
    if (this.msBarShown) {
      return;
    }
    if (this.msBarContent === null) {
      this.msBarContent = new ComponentContent<MsBarParams>(this.getUIContext(),
        wrapBuilder(buildMsBarContent), { page: 'home' });
    }
    this.msBarShown = true;
    const bottomMargin: number = Math.max(this.bottomInsetVp, 28) + 8;
    this.getUIContext().getPromptAction().openCustomDialog(this.msBarContent, {
      alignment: DialogAlignment.Bottom,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      offset: { dx: 0, dy: -bottomMargin },
      isModal: false,
      autoCancel: false,
      maskColor: Color.Transparent,
      // r409：材质回选项级，但用打开处现造的独立新实例（最小参数：不要
      // interactive / lightEffect / applyShadow，不走 Theme.immersive 缓存）
      // ——r406 用的 Theme.immersive(THIN) 是与标题栏按钮共用的缓存单例，
      // 疑已被别的表面占用而在弹窗上成空操作。内容本身透明带描边（见
      // MultiSelectBarDialog），盒面材质全靠这一项
      // r485：用户点名弹窗也要带滑动光效——「现造独立实例」不变（r409 的
      // 真修复点），仅补 interactive + lightEffect 主题分色（浅蓝深白，
      // Theme.lightEffectColor）；打开处现造，取色即打开时当前主题
      systemMaterial: Theme.barMaterial(), // r825 多选弹窗与底栏同一实例
      // 交互关闭请求（返回键 / 滑动等）一律转调本页既有退出路径（关多选 +
      // 清选中集，与 onHomeMultiExitSignal 同体），由多选态 Watch 统一关
      // 弹窗——不让弹窗自己关掉造成「条没了、人还停在多选态」的脱节；
      // 已不在多选态时才放行弹窗自行关闭
      onWillDismiss: (action) => {
        if (this.multiSelect) {
          this.multiSelect = false;
          this.selectedTaskIds = [];
        } else {
          action.dismiss();
        }
      }
    }).catch((e: BusinessError) => {
      this.msBarShown = false;
      logWarn(`多选操作条弹窗打开失败: ${JSON.stringify(e)}`);
    });
  }

  private closeMsBarDialog(): void {
    if (!this.msBarShown || this.msBarContent === null) {
      return;
    }
    this.msBarShown = false;
    this.getUIContext().getPromptAction().closeCustomDialog(this.msBarContent).catch((e: BusinessError) => {
      logWarn(`多选操作条弹窗关闭失败: ${JSON.stringify(e)}`);
    });
  }

  /** r406：弹窗三钮动作回执（动作体与原 HdsActionBar 三钮 onClick 逐字一致） */
  private onHomeMsBarActionSignal(): void {
    if (this.homeMsBarActionSignal === this.lastMsBarActionSignal) {
      return;
    }
    this.lastMsBarActionSignal = this.homeMsBarActionSignal;
    const action: string = AppStorage.get<string>('homeMsBarActionName') ?? '';
    if (action === 'share') {
      this.shareSelectedTasks();
    } else if (action === 'save') {
      this.saveAsSelectedTasks();
    } else if (action === 'delete') {
      this.deleteSelectedTasks();
    }
  }

  /** r291：收到 MainTabs 转来的退出信号且正在多选时退出（逻辑与原操作条 ✕ 的 onClick 一致） */
  private onHomeMultiExitSignal(): void {
    if (this.multiSelect) {
      this.multiSelect = false;
      this.selectedTaskIds = [];
    }
  }

  /** r343：切页签时退出多选（清理与 onHomeMultiExitSignal 一致：关模式 + 清选中集；
   * multiSelect 变化经 onMultiSelectChanged 同步回 AppStorage 'homeMultiSelect'） */
  private onTabSwitchMultiExitSignal(): void {
    if (this.multiSelect) {
      this.multiSelect = false;
      this.selectedTaskIds = [];
    }
    // r475：本信号对任何切页签都发（含切回首页，MainTabs.onChange 同批还会
    // 自增 homeShownTick）——延后一拍复查可见态：复查时 onHomeShown 若已为
    // 本批信号执行过（homeShownGeneration 已变），说明是切回首页、保持
    // 可见；没变即已切去其它页签，置不可见并停停滞节拍定时器。延后是为
    // 了避开两个 @Watch 的到达时序不确定性，50ms 后两者必都已落定。
    const generationAtSignal: number = this.homeShownGeneration;
    setTimeout(() => {
      if (this.homeShownGeneration === generationAtSignal) {
        this.homeTabShown = false;
        this.syncStallTickTimer();
      }
    }, 50);
  }

  /** r364：标题栏桥发布（值未变不写——引擎高频推送下避免无谓的 AppStorage 通知；
   * MainTabs 侧只订阅渲染、从不回写这些键，无反馈环） */
  private publishBarNumber(key: string, value: number): void {
    if (AppStorage.get<number>(key) !== value) {
      AppStorage.setOrCreate<number>(key, value);
    }
  }

  private publishBarBool(key: string, value: boolean): void {
    if (AppStorage.get<boolean>(key) !== value) {
      AppStorage.setOrCreate<boolean>(key, value);
    }
  }

  /** r364：标题栏标题行要用的选择态（已选数 / 是否全选 / 可见任务数——全选钮的可用态） */
  private publishBarSelection(): void {
    this.publishBarNumber('homeSelectedCount', this.selectedTaskIds.length);
    this.publishBarBool('homeAllSelected', this.isAllSelected());
    this.publishBarNumber('homeVisibleCount', this.visibleTasks().length);
  }

  private onSelectedTasksChanged(): void {
    this.publishBarSelection();
  }

  /** r430：标题栏搜索框的关键词到达 → 落本页 searchKeyword（与原页内
   * 搜索框 onChange 的落点逐项一致：只落状态，过滤由 visibleTasks 读
   * 本字段现算）。同值不落（本页在 aboutToAppear 的发布会让镜像同值
   * 到达，无副作用）。原 onHomeSearchToggleSignal（🔍 钮切换展开态）
   * 随钮与页内搜索行一并删除 */
  /** 593修复(2009/767/825)：过滤/分段变化后清理不可见选中项并发布栏状态 */
  private syncVisibleSelection(): void {
    const visibleIds: Set<string> = new Set<string>();
    for (const t of this.visibleTasks()) {
      visibleIds.add(t.id);
    }
    const kept: string[] = this.selectedTaskIds.filter((id: string) => visibleIds.has(id));
    if (kept.length !== this.selectedTaskIds.length) {
      this.selectedTaskIds = kept;
    }
    this.publishBarSelection();
  }

  private onBarHomeKeywordChanged(): void {
    if (this.barHomeKeyword !== this.searchKeyword) {
      this.searchKeyword = this.barHomeKeyword;
      this.syncVisibleSelection();
    }
  }

  /** r364：标题栏多选 Chip（进/出多选，退出时清选中集——与 r353 同款动作体） */
  private onHomeMultiSelectToggleSignal(): void {
    if (this.homeMultiSelectToggleSignal === this.lastMultiSignal) {
      return;
    }
    this.lastMultiSignal = this.homeMultiSelectToggleSignal;
    if (this.multiSelect) {
      this.multiSelect = false;
      this.selectedTaskIds = [];
    } else {
      this.multiSelect = true;
    }
  }

  /** r364：标题栏 ··· 钮 */
  private onHomeMoreMenuSignal(): void {
    if (this.homeMoreMenuSignal === this.lastMoreSignal) {
      return;
    }
    this.lastMoreSignal = this.homeMoreMenuSignal;
    this.openMoreMenu();
  }

  /** r364：标题栏全选/取消全选钮 */
  private onHomeSelectAllSignal(): void {
    if (this.homeSelectAllSignal === this.lastSelectAllSignal) {
      return;
    }
    this.lastSelectAllSignal = this.homeSelectAllSignal;
    this.toggleSelectAll();
  }

  /** r364：标题栏分段点按——下标经 'homeSegmentRequestIndex' 带来，本页落到
   * segment 状态本体后把下标回发布 'homeBarSegmentIndex' 供标题栏对齐选中态。
   * r396：水位比较改直读 AppStorage 当前值而非 @StorageProp 字段——分段
   * 请求可能在本页被压栈页盖住时写入（如浏览器派发下载跳首页），@Watch
   * 消费不可靠（同 MainTabs 的 goHomeDownloadsSignal 教训）；@Watch 保留
   * 作可见时的快路，onHomeShown 里再补调一次本方法兜底消费 */
  private onHomeSegmentRequestSignal(): void {
    const sig: number = AppStorage.get<number>('homeSegmentRequestSignal') ?? 0;
    if (sig === this.lastSegmentSignal) {
      return;
    }
    this.lastSegmentSignal = sig;
    const index: number = AppStorage.get<number>('homeSegmentRequestIndex') ?? 0;
    const nextSegment: string = index === 1 ? 'completed' : 'downloading';
    // r542 探针：带上信号水位与段位迁移——与 MainTabs 的 onItemClicked
    // 回调日志对照判读：consume 前必有回调行 = 信号来自标题栏分段组件
    // （真点按或组件自发），无回调行却有 consume = 另有发布源
    logInfo(`GoHome segment consume index=${index} sig=${sig} seg=${this.segment}->${nextSegment}`);
    // r542：段位落定回到 406 原式（单赋值）——失效与重绘由 visibleTasks
    // 的 tasksVersion 签名（segment 本就在签名内）与 segment @State 本身
    // 保证；r540 在此补的整套失效动作是冲着 shapeVersion 机制去的，该
    // 机制已整套撤除（见 shapeVersion 旧字段处 r542 注），一并回退
    this.segment = nextSegment;
    this.publishBarNumber('homeBarSegmentIndex', index === 1 ? 1 : 0);
    this.syncVisibleSelection();
  }

  /** r851：新建下载后页面与分段视觉一起切到下载中（源头对齐，
   * 不再靠分段 Watch 自愈——那会与文件页分段互相打架） */
  private switchToDownloading(): void {
    if (this.segment !== 'downloading') {
      this.segment = 'downloading';
      this.publishBarNumber('homeBarSegmentIndex', 0);
      this.syncVisibleSelection();
    }
  }

  /** r379：引擎/主题监听的幂等挂载——先全摘再全挂，调几次都恰好一份。
   * aboutToAppear 与 onHomeShown 共用：目标页被压栈页盖住再回来时
   * aboutToDisappear 已摘监听而 aboutToAppear 不重跑，靠重挂复活。 */
  private attachEngineListeners(): void {
    this.engine.removeProgressListener(this.progressListener);
    this.engine.removeStatusListener(this.statusListener);
    this.engine.removeRemoveListener(this.removeListener);
    Theme.offThemeChanged(this.themeListener);
    this.engine.addProgressListener(this.progressListener);
    this.engine.addStatusListener(this.statusListener);
    this.engine.addRemoveListener(this.removeListener);
    Theme.onThemeChanged(this.themeListener);
  }

  /** r449：FAB 侧位落定——侧位变了才重算平移量（滑动动画由 FAB 本体的
   * .animation 修饰符承担，见 build 里 FAB 的 translate + animation） */
  private setFabSide(left: boolean): void {
    if (this.fabLeft === left) {
      return;
    }
    this.fabLeft = left;
    this.updateFabShift();
  }

  /** r451：任务 List 滚动回调（List.onDidScroll）——把当前 offset 喂
   * 页签栏隐藏跟踪器；offset 直读 Scroller 本体（与拖选边缘自动滚动
   * 同一读法），多选态作 suppressed 传入 */
  private onBarScrollFeed(): void {
    this.barScrollHide.feed((TabScrollers.home.currentOffset()?.yOffset ?? 0), this.multiSelect, TabScrollers.home.isAtEnd());
  }

  /** r449：按当前侧位与实测栈宽算 FAB 平移量（栈宽未知时恒 0、不乱跳；
   * 根 Stack 尺寸变化时也会经 onAreaChange 回调到这里重算） */
  private updateFabShift(): void {
    this.fabShiftX = (this.fabLeft && this.fabStackWidth > 88) ? -(this.fabStackWidth - 88) : 0;
  }

  /** r449：智感握姿订阅（幂等）——权限 ohos.permission.DETECT_GESTURE 已
   * 在 module.json5 声明（system_grant、无需运行时申请）；订阅失败
   * （201 权限 / 801 设备不支持）只记一条日志并降级，FAB 保持默认右下 */
  private subscribeHoldingHand(): void {
    if (this.fabHandSubbed) {
      return;
    }
    try {
      motion.on('holdingHandChanged', this.holdingHandListener);
      this.fabHandSubbed = true;
    } catch (e) {
      logWarn(`r449: holdingHandChanged subscribe failed (${(e as BusinessError).code}), FAB stays bottom-right`);
    }
  }

  /** r449：摘除智感握姿订阅（aboutToDisappear 调用，失败静默无副作用） */
  private unsubscribeHoldingHand(): void {
    if (!this.fabHandSubbed) {
      return;
    }
    this.fabHandSubbed = false;
    try {
      motion.off('holdingHandChanged', this.holdingHandListener);
    } catch (e) {
      // 摘除失败无副作用，静默
    }
  }

  /** r379：与引擎全量对齐（任务整表重取 + 版本自增 + 分段计数回发布） */
  private resyncFromEngine(): void {
    // r894：同 themeListener，过滤删除在途卡片
    this.tasks = this.engine.getAllTasks().filter((t: DownloadTaskInfo) => !this.deletingTaskIds.has(t.id));
    this.tasksVersion++;
    this.syncSegmentButton();
    // r475：全量对齐后任务态已是最新，校准停滞节拍定时器启停（aboutToAppear
    // 与 onHomeShown 共用本方法，两处可见态都在调用前已置真）
    this.syncStallTickTimer();
  }

  /** r379：Home 重新可见（目标页 onShown / 切回首页页签，MainTabs 自增
   * 'homeShownTick'）——重挂监听 + 全量对齐。不碰自动续传（只在
   * aboutToAppear 里由 autoResumed 守卫跑一次），不主动起任何任务。 */
  private onHomeShown(): void {
    if (this.homeShownTick === this.lastHomeShownTick) {
      return;
    }
    this.lastHomeShownTick = this.homeShownTick;
    // r475：本页重新可见（切回首页页签 / 压栈页退去）——置可见态并记一
    // 代，供 onTabSwitchMultiExitSignal 的延后复查判别；定时器启停由随后
    // 的 resyncFromEngine 统一校准
    this.homeTabShown = true;
    this.homeShownGeneration++;
    this.attachEngineListeners();
    // r449：被压栈页盖住回来时重挂智感握姿订阅（幂等，与引擎监听同口径）
    this.subscribeHoldingHand();
    // r451：页面重新可见——页签栏滚动隐藏复位为显示
    this.barScrollHide.reset();
    this.resyncFromEngine();
    // r406：被压栈页盖住期间操作条弹窗已在 aboutToDisappear 关掉，回来时
    // 若仍在多选态则按当前状态补开（syncMsBarDialog 幂等，已开不重开）
    this.syncMsBarDialog();
    // r396：补消费被盖住期间写入的分段请求（方法内直读 AppStorage 水位，
    // 无待处理请求时同值直接返回）——浏览器派发下载跳首页时请求切到
    // 「下载中」，靠这一路在 Home 重新可见时落定
    this.onHomeSegmentRequestSignal();
    // r886：回首页时补查剪贴板（回前台时若被其他弹窗挡住、或在其他页签
    // 复制后切回来，都在这里补提示；同一链接靠指纹去重不重复弹）
    this.scheduleClipboardCheck(450, 0, 0);
  }

  /** r886：应用回前台——延后查剪贴板（等窗口聚焦/外部分享先消费完，
   * 剪贴板在未聚焦时可能读空，空读在 checkClipboard 内再重试一次） */
  private onAppForegroundSignal(): void {
    if (this.appForegroundTick === this.lastAppForegroundTick) {
      return;
    }
    this.lastAppForegroundTick = this.appForegroundTick;
    this.syncStallTickTimer(); // r888 回前台重启停滞节拍（后台已停）
    this.scheduleClipboardCheck(650, 0, 0);
  }

  /** r382：通知点击动作到达（AppStorage 'notifyOpenAction' 被 EntryAbility 写入） */
  private onNotifyOpenSignal(): void {
    this.consumePendingNotifyAction();
  }

  /**
   * r382：消费通知点击（只消费一次）：先把静态字段与 AppStorage 两处暂存全清
   * （清 AppStorage 会再触发一次 Watch，届时静态已空、守卫直接返回），再按动作走
   * 与点卡片完全相同的路——openFile 走 onTaskCardTap（已完成且文件在 → 直开文件：
   * 视频内置播放器/图片查看器/其余系统打开；文件没了或未完成 → 自动落详情），
   * openDetails 走 openTaskDetails。任务已删/不存在就忽略。打开动作都是 NavStore
   * 压栈页（盖在整个页签宿主之上），用户当前停在哪个页签都能直接打开，不需切页签。
   */
  private consumePendingNotifyAction(): void {
    const action: string = EntryAbility.pendingNotifyAction;
    const taskId: string = EntryAbility.pendingNotifyTaskId;
    if (action.length === 0 || taskId.length === 0) {
      return;
    }
    EntryAbility.pendingNotifyAction = '';
    EntryAbility.pendingNotifyTaskId = '';
    AppStorage.setOrCreate<string>('notifyOpenAction', '');
    AppStorage.setOrCreate<string>('notifyOpenTaskId', '');
    const task: DownloadTaskInfo | undefined =
      this.engine.getAllTasks().find((t: DownloadTaskInfo) => t.id === taskId) ??
      this.tasks.find((t: DownloadTaskInfo) => t.id === taskId);
    if (!task) {
      logWarn(`通知点击的任务已不存在: action=${action} taskId=${taskId}`);
      return;
    }
    if (action === 'openFile') {
      this.onTaskCardTap(task);
    } else if (action === 'openDetails') {
      this.openTaskDetails(task);
    }
  }

  /** r491：外部分享链接到达（AppStorage 'sharedInUrl' 被 EntryAbility 写入） */
  private onSharedInSignal(): void {
    this.consumeSharedInUrl();
  }

  /**
   * r491：消费外部分享链接（只消费一次，先清两处暂存再分流——与通知点击同款）：
   * EntryAbility 在智能下载关闭时把其他应用 sendData 分享来的链接暂存到这里，
   * 冷启动时 aboutToAppear 捡静态字段、热启动时 Watch 触发，两路共用本方法。
   */
  private consumeSharedInUrl(): void {
    let url: string = EntryAbility.pendingSharedUrl;
    if (url.length === 0) {
      url = AppStorage.get<string>('sharedInUrl') ?? '';
    }
    if (url.length === 0) {
      return;
    }
    EntryAbility.pendingSharedUrl = '';
    AppStorage.setOrCreate<string>('sharedInUrl', '');
    this.routeIncomingUrl(url);
  }

  /** 外部批量下载清单到达（热启动 Watch） */
  private onExternalBatchSignal(): void {
    this.consumePendingBatchSelection();
  }

  /**
   * 消费外部批量清单：弹「解析目录」勾选弹窗，点确定后才把所选条目加入下载队列。
   * 冷启动由 aboutToAppear 调，热启动由 AppStorage Watch 调，先清静态字段防重复。
   */
  private consumePendingBatchSelection(): void {
    const items: ExternalDownloadItem[] = EntryAbility.pendingBatchSelection;
    if (items.length === 0) {
      return;
    }
    const headers: string = EntryAbility.pendingBatchSelectionHeaders;
    EntryAbility.pendingBatchSelection = [];
    EntryAbility.pendingBatchSelectionHeaders = '';
    AppStorage.setOrCreate<number>('externalBatchTick', 0);
    if (this.batchDownloadController !== null) {
      try { this.batchDownloadController.close(); } catch (e) { /* ignore */ }
      this.batchDownloadController = null;
    }
    const picked: ExternalDownloadItem[] = items.slice();
    this.batchDownloadController = new CustomDialogController({
      builder: BatchDownloadDialog({
        items: picked,
        onConfirm: (selected: ExternalDownloadItem[]) => {
          if (selected.length > 0) {
            EntryAbility.enqueueExternalItems(selected, headers);
          }
        },
        onDismiss: () => {
          this.batchDownloadController = null;
        }
      }),
      alignment: DialogAlignment.Center,
      autoCancel: false,
      onWillDismiss: (action: DismissDialogAction) => {
        if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); }
      },
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(),
      systemMaterial: Theme.materialOrFallback()
    });
    this.batchDownloadController.open();
  }

  /**
   * r491：外部链接入口分流——与 + 号粘贴相同的入口流：
   * 平台链接（抖音/小红书/YouTube）→ 解析弹窗（预填原文，点「解析」走既有流）；
   * FTP → FTP 新建编辑器（预填地址）；直链文件 → 新建编辑器确认（m3u8 走 HLS 模式）；
   * 普通网页 → 直接建任务，addTask 内部走 r432 嗅探（无媒体落 FAILED 并写明原因）；
   * 磁力 → 明确不支持（与编辑器口径一致）。
   */
  private routeIncomingUrl(rawUrl: string): void {
    const url: string = rawUrl.trim();
    if (url.length === 0) {
      return;
    }
    logInfo(`外部分享链接分流: ${redactUrlForLog(url)}`);
    if (url.toLowerCase().startsWith('magnet:')) {
      promptAction.showToast({ message: '不支持磁力链接' });
      return;
    }
    if (!url.startsWith('http://') && !url.startsWith('https://') && !url.startsWith('ftp://')) {
      // r952：裸抖音域名（丢 scheme）先抠链接补 https，不再误报无链接
      const extracted: string = ShareParser.extractShareUrl(url);
      if (extracted.length === 0) {
        promptAction.showToast({ message: '分享内容里没有可下载的链接' });
        return;
      }
      this.routeIncomingUrl(extracted);
      return;
    }
    if (url.startsWith('ftp://')) {
      this.openEditor('ftp', url);
      return;
    }
    // r929/r933：B站/斗鱼/虎牙只有内容页（视频/直播间）转解析，
    // 首页/分区等普通页保留原嗅探分流；其余平台口径不变
    const incomingPlatform: string = ShareParser.detectPlatform(url);
    if (incomingPlatform.length > 0 &&
      ((incomingPlatform !== 'bilibili' && incomingPlatform !== 'douyu' &&
        incomingPlatform !== 'huya') || ShareParser.isContentUrl(url))) {
      this.openShareParse(url);
      return;
    }
    // r963：视频号/网盘分享链接同样不落网页嗅探——预填新建编辑器，
    // 点下载走 probePageQualityAndAdd 的专用解析（服务器竞速+本地）
    const incomingHostMatch: RegExpExecArray | null = /^https?:\/\/([^/?#]+)/i.exec(url);
    const incomingHost: string = incomingHostMatch !== null ?
      incomingHostMatch[1].toLowerCase() : '';
    if (WeixinChannelsShare.isShareUrl(url) || QuarkShare.isShareHost(incomingHost) ||
      BaiduShare.isShareHost(incomingHost) || PikPakShare.isShareHost(incomingHost)) {
      logInfo('[r963] 外部分享专用链接转编辑器解析');
      this.openEditor('url', url);
      return;
    }
    if (looksLikeDirectFileUrl(url)) {
      const isHls: boolean = url.split('#')[0].split('?')[0].toLowerCase().endsWith('.m3u8');
      this.openEditor(isHls ? 'm3u8' : 'url', url);
      return;
    }
    // 普通网页：建任务走嗅探（与剪贴板链接下载同一条尾巴）
    this.engine.addTask(url, undefined, undefined, undefined, undefined, undefined,
      undefined, undefined, getContext(this) as common.UIAbilityContext).then((task: DownloadTaskInfo) => {
      promptAction.showToast({ message: '已开始下载' });
      this.switchToDownloading(); // r851 源头对齐分段
      return this.engine.startTask(task.id);
    }).catch((e: Error) => {
      logWarn(`外部分享链接新建下载失败: ${e.message}`);
      promptAction.showToast({ message: `新建下载失败: ${e.message}` });
    });
  }

  aboutToAppear(): void {
    // r475：进页即可见（定时器启停由下方 resyncFromEngine 内统一校准）
    this.homeTabShown = true;
    AppStorage.setOrCreate<boolean>('homeMultiSelect', this.multiSelect);
    // r451：进页时页签栏滚动隐藏复位为显示
    this.barScrollHide.reset();
    // r430：标题栏搜索行的桥初始对齐（与 FileListView 页签形态同规则）：
    // 关键词按本页状态本体发布、激活标记恒撤防——进页时栏里先是占位
    // 行，真框靠点按激活
    AppStorage.setOrCreate<string>('homeKeyword', this.searchKeyword);
    AppStorage.setOrCreate<boolean>('homeSearchArmed', false);
    // r364：标题栏分段初始选中态（本页 segment 是唯一状态源，启动即发布对齐）
    this.publishBarNumber('homeBarSegmentIndex', this.segment === 'completed' ? 1 : 0);
    this.resyncFromEngine();
    this.attachEngineListeners();
    // r449：智感握姿订阅（+ 号 FAB 左右换位，失败静默降级恒右下）
    this.subscribeHoldingHand();
    // r382：冷启动点通知进来时动作只暂存在 EntryAbility 静态字段里（AppStorage
    // 的 Watch 在挂载前写入不补发），在这里捡一次；热启动走 Watch，两路不重复
    this.consumePendingNotifyAction();
    // r491：冷启动被分享拉起时链接同样只在静态字段里，这里捡一次
    this.consumeSharedInUrl();
    // 冷启动批量下载清单：延迟到首帧后弹出解析目录选择框
    setTimeout(() => {
      this.consumePendingBatchSelection();
    }, 300);
    this.loading = false;
    // 启动时：自动继续未完成的下载（设置开启时，只续传已下载了一部分的；整个应用生命周期只跑一次，
    // 否则每次回到列表页都会把用户手动暂停的任务又续传起来）
    if (SettingsStore.getInstance().autoResumeOnStart && !this.autoResumed) {
      this.autoResumed = true;
      for (const task of this.tasks) {
        if (task.status === TaskStatus.PAUSED && task.downloadedSize > 0 && task.interruptedByRestart) {
          this.engine.startTask(task.id).catch(() => {
            // 忽略启动失败
          });
        }
      }
    }
    Scheduler.getInstance().checkDue().catch(() => {
      // 忽略
    });
    this.engine.cleanupOldTasks().catch(() => {
      // 忽略
    });
    // r886：冷启动查剪贴板自动提示（延后等首帧与窗口聚焦）
    this.scheduleClipboardCheck(650, 0, 0);
    // r751：首批渲染分批补齐 + Regrab 宿主延后挂载（首帧不被隐藏 Web 拖慢）
    const visibleCount: number = this.visibleTasks().length;
    if (this.renderLimit === 0 && visibleCount > 30) {
      this.renderLimit = 30;
      this.renderBatchStartedAt = Date.now();
      logInfo(`[启动耗时] 首页首批渲染 cards=${Math.min(this.renderLimit, visibleCount)} t=${Date.now()}`);
      this.scheduleRenderBatch();
    }
    if (!this.regrabMounted && this.regrabMountTimer < 0) {
      this.regrabMountTimer = setTimeout(() => {
        this.regrabMountTimer = -1;
        this.regrabMounted = true;
        logInfo(`[启动耗时] Regrab宿主延后挂载 t=${Date.now()}`);
      }, 800);
    }
  }

  /** r751：分批补齐渲染上限（每批 +30，补完置 0 不限） */
  private scheduleRenderBatch(): void {
    if (this.renderBatchTimer >= 0) {
      return;
    }
    this.renderBatchTimer = setTimeout(() => {
      this.renderBatchTimer = -1;
      const total: number = this.visibleTasks().length;
      if (this.renderLimit > 0 && this.renderLimit < total) {
        this.renderLimit += 30;
        this.scheduleRenderBatch();
      } else {
        this.renderLimit = 0;
        logInfo(`[启动耗时] 首页分批渲染完成 cards=${total} t=${Date.now()}`);
      }
    }, 50);
  }

  aboutToDisappear(): void {
    if (this.renderBatchTimer >= 0) {
      clearTimeout(this.renderBatchTimer);
      this.renderBatchTimer = -1;
    }
    if (this.regrabMountTimer >= 0) {
      clearTimeout(this.regrabMountTimer);
      this.regrabMountTimer = -1;
    }
    // r475：离页（被压栈页盖住 / 销毁）即不可见，停停滞节拍定时器防残留
    this.homeTabShown = false;
    this.syncStallTickTimer();
    // r430：栏内搜索框离页撤防（与 FileListView 同规则）
    AppStorage.setOrCreate<boolean>('homeSearchArmed', false);
    this.engine.removeProgressListener(this.progressListener);
    this.engine.removeStatusListener(this.statusListener);
    this.engine.removeRemoveListener(this.removeListener);
    Theme.offThemeChanged(this.themeListener);
    // r449：离页摘除智感握姿订阅（回来时 onHomeShown 幂等重挂）
    this.unsubscribeHoldingHand();
    // r448：离页停边缘自动滚动定时器（防会话外残留滚动）
    this.dragSelAutoStop();
    this.taskItemAreas.clear();
    if (this.msHostTimer >= 0) {
      clearTimeout(this.msHostTimer);
      this.msHostTimer = -1;
    }
    this.msHostShown = false;
    // r406：弹窗是窗口级浮层，本页被压栈页盖住 / 销毁时必须收掉，
    // 否则会悬在别的页面上方；回来时由 onHomeShown 按多选态补开
    this.closeMsBarDialog();
  }

  // ---------------- 列表过滤 ----------------

  /** 任务列表（最新在前），按分段与搜索关键词过滤
   * r355：签名（版本号 + segment + searchKeyword）未变时直接回缓存数组，
   * 计算本体与原实现一字不差；签名变了才重算。build 里多处调用不再重复全量排序
   * r542：签名里的版本号回到 tasksVersion（406 原式）——r537 一度换成
   * shapeVersion，真机复发列表冻结/错段（机制见 shapeVersion 旧字段处
   * r542 注）：失效键同时是 V1 渲染依赖的读取锚，每个引擎事件都自增
   * tasksVersion，本方法每次 build 都读到它，列表分支与 ForEach 的重跑
   * 才有保证；重算本身对小列表可忽略，收窄让位于正确性 */
  private visibleTasks(): DownloadTaskInfo[] {
    const kw: string = this.searchKeyword.trim().toLowerCase();
    if (this.visibleCacheVersion === this.tasksVersion
      && this.visibleCacheSegment === this.segment
      && this.visibleCacheKeyword === kw) {
      return this.visibleCache;
    }
    const list: DownloadTaskInfo[] = this.tasks.slice();
    list.sort((a: DownloadTaskInfo, b: DownloadTaskInfo) => b.createdAt - a.createdAt);
    const result: DownloadTaskInfo[] = list.filter((t: DownloadTaskInfo) => {
      const inSegment: boolean = this.segment === 'completed'
        ? t.status === TaskStatus.COMPLETED
        : t.status !== TaskStatus.COMPLETED;
      if (!inSegment) {
        return false;
      }
      if (kw.length > 0 && !t.fileName.toLowerCase().includes(kw)) {
        return false;
      }
      return true;
    });
    this.visibleCache = result;
    this.visibleCacheVersion = this.tasksVersion;
    this.visibleCacheSegment = this.segment;
    this.visibleCacheKeyword = kw;
    return result;
  }

  /** r355：两个分段计数共用一次遍历 + 版本号缓存（原为各自一次全量 filter）
   * r542：签名回到 tasksVersion（与 visibleTasks 同因同式，见彼处 r542 注） */
  private refreshCountsCache(): void {
    if (this.countsCacheVersion === this.tasksVersion) {
      return;
    }
    let dl: number = 0;
    let comp: number = 0;
    for (const t of this.tasks) {
      if (t.status === TaskStatus.COMPLETED) {
        comp++;
      } else {
        dl++;
      }
    }
    this.dlCountCache = dl;
    this.compCountCache = comp;
    this.countsCacheVersion = this.tasksVersion;
  }

  private downloadingCount(): number {
    this.refreshCountsCache();
    return this.dlCountCache;
  }

  private completedCount(): number {
    this.refreshCountsCache();
    return this.compCountCache;
  }

  /** r357：把分段计数同步进分段组件（原地改字）；调用点与 tasks 的变更点同集
   * （三个引擎监听 + themeListener + aboutToAppear），计数走 r355 版本缓存。
   * r364：分段组件迁标题栏后，写入目标改为 AppStorage 值键——计数发布给
   * MainTabs 的标题栏分段改字（'homeDlCount' / 'homeCompCount'），顺带刷新
   * 标题行选择态（可见数随任务集变化）；发布口 publishBarNumber 自带值守卫，
   * 引擎高频推送下计数未变不写。方法名沿用旧名，五个调用点不动。 */
  private syncSegmentButton(): void {
    this.publishBarNumber('homeDlCount', this.downloadingCount());
    this.publishBarNumber('homeCompCount', this.completedCount());
    this.publishBarSelection();
  }

  // r370：r367 的穿栏补偿（barSpaceVp / topCompVp 及五处应用点）整套删除——
  // r369 真机截图几何实证：分段与首卡之间拖着约 140vp 死空白，正是补偿量
  // 本身（topInsetVp + 100），说明 expandSafeArea 的帧上扩在真机从未发生、
  // 补偿无从吸收、只剩纯空白。静止几何回到 r366（栏预留区 + 列顶 padding 8）。

  // ---------------- 进度 ----------------

  /** 进度百分比（0-100）；m3u8 用分片进度，总大小未知时用分片数 */
  /** r567：节拍依赖锚——卡面表达式（进度条/副文案/速度）求值时经本
   * 方法读 @State stallTickCount，细粒度渲染把依赖记在该表达式上，
   * 节拍每秒自增即重算表达式（与 tasksVersion 锚 visibleTasks、themeTick
   * 锚根底色同理；taskCard 内 multiSelect/selectedTaskIds 的 @State 读取
   * 一直靠同一机制驱动卡面更新）。非下载中不读、不挂依赖 */
  private stallTickDep(task: DownloadTaskInfo): void {
    if (task.status === TaskStatus.DOWNLOADING) {
      const tick: number = this.stallTickCount;
      if (tick < 0) {
        return;
      }
    }
  }

  /** r567：下载中卡面读引擎活对象——ForEach key 稳定后 item builder
   * 不再随进度事件重跑，闭包里的 task 是挂载时克隆快照，字节/速度/
   * 总量/等待标记必须现读活对象才不冻在旧值；非下载中原样返回 */
  private liveTask(task: DownloadTaskInfo): DownloadTaskInfo {
    if (task.status !== TaskStatus.DOWNLOADING) {
      return task;
    }
    const live: DownloadTaskInfo | undefined = this.engine.getTask(task.id);
    return live ? live : task;
  }

  private progressPercent(taskIn: DownloadTaskInfo): number {
    this.stallTickDep(taskIn);
    const task: DownloadTaskInfo = this.liveTask(taskIn);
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
      // 暂停态的卡片进度条不再是空条；无落库总数（没解析过清单）才回落 0/100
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

  /** r393：卡片「已下载」显示字节——暂停态的 HLS 任务只算落盘字节
   * （hlsBytesDone）：downloadedSize 含在途批次字节、暂停后还会涨，看着像
   * 没停住；在途字节落盘前若应用被杀会丢弃，本就不该算已下载。落盘字节与
   * 已下分片都为 0（从没下过）时回落 downloadedSize（同为 0）。下载中不变 */
  private displayDownloadedBytes(taskIn: DownloadTaskInfo): number {
    const task: DownloadTaskInfo = this.liveTask(taskIn);
    if (task.isM3u8 && task.status === TaskStatus.PAUSED) {
      const live: DownloadTaskInfo | undefined = this.engine.getTask(task.id);
      const written: number = live ? live.hlsBytesDone : task.hlsBytesDone;
      const doneSegs: number = live ? live.hlsDoneSegments : task.hlsDoneSegments;
      if (written > 0 || doneSegs > 0) {
        return written;
      }
    }
    return task.downloadedSize;
  }

  /** 进度文案：m3u8 显示“已下载 X · 分片 x/y”，其它显示“已下载 X / 总计 Y”。
   * r455：速度不再拼进本串——副文案 Text 带 layoutWeight + 单行省略号，串尾
   * 元素（旧序的已下载字节、速度、剩余）会被整段截掉（用户截图：下载中卡
   * 只剩「分片 120/388 · 已下载 …」、速度看不见）；速度改由 taskSpeedText
   * 单独成 Text 钉在副文案行尾（见 taskCard），本串只留可截元素且把重要项
   * 前置：已下载字节在前、分片数放尾任截 */
  /** 紧凑大小（去空格，卡面副文案用） */
  private formatSizeCompact(bytes: number): string {
    return formatSize(bytes).replace(' ', '');
  }

  private formatProgressCompact(downloaded: number, total: number): string {
    if (total > 0) {
      return `${this.formatSizeCompact(downloaded)}/${this.formatSizeCompact(total)}`;
    }
    return this.formatSizeCompact(downloaded);
  }

  private progressText(taskIn: DownloadTaskInfo): string {
    const task: DownloadTaskInfo = this.liveTask(taskIn);
    // r751：直播录制中卡面显示已录时长 + 已录大小（无总大小/分片数）
    if (task.isLiveRecording) {
      const sec: number = Math.floor(task.liveRecordedSec);
      const mm: string = `${Math.floor(sec / 60)}`.padStart(2, '0');
      const ss: string = `${sec % 60}`.padStart(2, '0');
      // r933：与斗鱼 HLS 卡面同格式「直播录制中 00:12 · 1.6MB」
      // （速度行尾「 · 415KB/s」），字号同降 11.5 防省略号吃掉时长大小
      return `录制中 ${mm}:${ss}·${this.formatSizeCompact(task.downloadedSize)}`;
    }
    let base = '';
    // r616：独立音轨/合并阶段副标题换阶段文案（音轨 X/总数），不再停「分片 100/100」
    const stageText: string = audioStageText(task);
    if (stageText.length > 0) {
      base = stageText;
    } else if (task.isM3u8) {
      const prog = HlsDownloader.getInstance().getSegmentProgress(task.id);
      if (prog) {
        base = `已下载${this.formatSizeCompact(this.displayDownloadedBytes(task))}·分片${prog.done}/${prog.total}`;
      } else if (task.hlsTotalSegments > 0) {
        // 暂停/重启后内存分片表不在，用落库分片数兜底，不再只剩「HLS流·已下载」
        base = `已下载${this.formatSizeCompact(this.displayDownloadedBytes(task))}·分片${task.hlsDoneSegments}/${task.hlsTotalSegments}`;
      } else {
        base = `HLS流·已下载${this.formatSizeCompact(this.displayDownloadedBytes(task))}`;
      }
    } else if (task.totalSize > 0) {
      // r769：任务卡带百分比（下载中封顶99%，完成才100%）
      const pctRaw: number = Math.floor(task.downloadedSize / task.totalSize * 100);
      const pct: number = task.status === TaskStatus.DOWNLOADING
        ? Math.min(99, Math.max(0, pctRaw)) : Math.min(100, Math.max(0, pctRaw));
      base = `已下载${this.formatProgressCompact(task.downloadedSize, task.totalSize)}·${pct}%`;
    } else {
      base = `已下载${this.formatSizeCompact(task.downloadedSize)}`;
    }
    return base;
  }

  /** r455：卡片速度段（下载中才有）：HLS 走 hlsDisplaySpeed（事件尾部平均，
   * 与 r384 口径一致）、其它走 task.speed；无速度（0 或非下载中）回空串，
   * taskCard 据此决定是否挂行尾速度 Text。速度独立成 Text、不带
   * layoutWeight，行宽再紧也按固有宽全显，永不吃省略号。
   * r459：格式改紧凑（见 formatSpeedCompact）——中列约 190vp 内要同时放下
   * 已下载大小 + 分片数 + 速度，r458 撤 ETA 后仍截（用户截图复证），用户
   * 拍板「整行改紧凑格式，三项都留」，位置与卡高不动 */
  private taskSpeedText(taskIn: DownloadTaskInfo): string {
    this.stallTickDep(taskIn);
    const task: DownloadTaskInfo = this.liveTask(taskIn);
    if (task.status !== TaskStatus.DOWNLOADING) {
      return '';
    }
    // r473：等 aria2 会话中（底层单会话串行、字节未动）——行尾速度位如实
    // 显示「等待中」，不显示假的 0 速度；标记清掉后自动恢复速度显示。
    if (task.sessionWaiting) {
      return '等待中';
    }
    // r543：只剩挂起片等回前台补抓——行尾速度位显示「等待补片」
    if (task.parkedWaiting) {
      return '等待补片';
    }
    // r616：合并段无字节流动，行尾不挂旧速度假装在下
    if (task.audioStage === 'merge') {
      return '';
    }
    // HLS 恒走采样平均；其它先用引擎窗口速度，为 0 时回落采样平均
    // （DASH/直播录制同为分片批次推进，引擎窗口速度同样常为 0）
    const speed: number = task.isM3u8 ? this.hlsDisplaySpeed(task) :
      (task.speed > 0 ? task.speed : this.hlsDisplaySpeed(task));
    return speed > 0 ? this.formatSpeedCompact(speed) : '';
  }

  /** r459：卡片速度紧凑格式（仅 taskSpeedText 用，不动 formatSize 本体）：
   * 单位 B/KB/MB/GB、与数值无空格、/s 后缀；≥100 取整（172.7KB →
   * 173KB/s），<100 留一位小数并去尾 .0（1.2MB/s、45.5KB/s、
   * 45KB/s），字节段整数（850B/s）。与 formatSize 同为 1024 进制 */
  private formatSpeedCompact(bytesPerSec: number): string {
    const units: string[] = ['B', 'KB', 'MB', 'GB'];
    let v: number = bytesPerSec;
    let u: number = 0;
    while (v >= 1024 && u < units.length - 1) {
      v = v / 1024;
      u++;
    }
    if (u === 0) {
      return `${Math.round(v)}B/s`;
    }
    if (v >= 100) {
      return `${Math.round(v)}${units[u]}/s`;
    }
    const one: string = v.toFixed(1);
    return `${one.endsWith('.0') ? one.substring(0, one.length - 2) : one}${units[u]}/s`;
  }

  /** r384：HLS 卡片显示速度（字节/秒）——用进度事件采样算尾部平均：近 30 秒
   * 窗口内首末两点间隔 ≥3 秒且字节有增长时取 (Δ字节×1000/Δ毫秒)；样本不足时
   * 回落 task.speed（引擎 2 秒窗口速度，HLS 下通常为 0，即不显示速度段）
   * r475：停滞如实归零——最新样本距今 >4 秒即判停滞直接回 0（真机实证：
   * 一批分片被后台节流卡住 61 秒、无新样本到达，原尾部平均一直拿卡住前
   * 的首末两点算、卡面冻结在 4.7M）。最新样本时刻在窗口修剪前先记下：
   * 停滞 >30 秒时样本会被修剪殆尽，修剪后数组为空、无从取 last，靠这个
   * 先记值照样判停滞（此情形原先回落 task.speed——那是最后一次事件带来
   * 的旧值、同样是假数）。求值机会由停滞节拍定时器每秒轻推重渲染保证
   * （见 syncStallTickTimer） */
  /** HLS 速度采样停滞超时（按样本间隔自适应，封顶 30 秒） */
  private hlsSpeedStallTimeout(samples: HlsSpeedSample[]): number {
    if (samples.length < 2) {
      return 5000;
    }
    let maxGap: number = 0;
    for (let i: number = 1; i < samples.length; i++) {
      maxGap = Math.max(maxGap, samples[i].t - samples[i - 1].t);
    }
    return Math.min(30000, Math.max(5000, Math.ceil(maxGap * 2)));
  }

  /** 记录 HLS 速度采样（去重同字节、封顶 40 点/30 秒） */
  private recordHlsSpeedSample(taskId: string, bytes: number): void {
    const now: number = Date.now();
    let samples: HlsSpeedSample[] | undefined = this.hlsSpeedSamples.get(taskId);
    if (samples === undefined) {
      samples = [];
      this.hlsSpeedSamples.set(taskId, samples);
    }
    if (samples.length > 0 && samples[samples.length - 1].bytes === bytes) {
      return;
    }
    samples.push({ t: now, bytes: bytes });
    const timeout: number = this.hlsSpeedStallTimeout(samples);
    while (samples.length > 0 &&
      (now - samples[0].t > Math.max(30000, timeout) || samples.length > 40)) {
      samples.shift();
    }
  }

  private hlsDisplaySpeed(task: DownloadTaskInfo): number {
    const samples: HlsSpeedSample[] | undefined = this.hlsSpeedSamples.get(task.id);
    if (samples === undefined || samples.length === 0) {
      return 0;
    }
    const now: number = Date.now();
    const newestT: number = samples[samples.length - 1].t;
    while (samples.length > 0 && now - samples[0].t > 30000) {
      samples.shift();
    }
    // r475：停滞判定（窗口修剪之后、算平均之前）——样本非空时 newestT 即
    // 末点时刻，与 last.t 同值；样本被修剪殆尽时 newestT 必然 >30 秒、
    // 同样命中。正常流动时样本间隔约 1 秒，永不误触
    // r566：停滞归零门槛 4 秒→10 秒，且平均速度的分母改「窗口起点
    // 到此刻」而非「首末样本间隔」——旧式在无新样本的间隙里速度纹丝
    // 不动、满 4 秒突然消失；新式随节拍逐秒平滑衰减（稳态流动时末
    // 样本≈此刻，与旧值一致），真停滞 10 秒才归零
    if (now - newestT > Math.max(10000, this.hlsSpeedStallTimeout(samples))) {
      return 0;
    }
    if (samples.length >= 2) {
      const first: HlsSpeedSample = samples[0];
      const last: HlsSpeedSample = samples[samples.length - 1];
      if (now - first.t >= 1000 && last.bytes > first.bytes) {
        return Math.floor((last.bytes - first.bytes) * 1000 / (now - first.t));
      }
    }
    return task.speed;
  }

  /** r475：停滞节拍定时器的启停校准（幂等，任务/可见态变化处都调）——
   * 运行条件：本页签可见（homeTabShown）且任务表里有 DOWNLOADING 任务。
   * 不满足即停表清句柄，无残留 */
  private syncStallTickTimer(): void {
    // r888：后台不跑——homeTabShown 在切后台时仍为 true，此前每秒整表
    // 重绘+逐任务克隆在后台空转耗电发烫；回前台由 onAppForegroundSignal 重启
    const shouldRun: boolean = this.homeTabShown && UiActivity.isForeground() &&
      this.tasks.some((t: DownloadTaskInfo) => t.status === TaskStatus.DOWNLOADING);
    if (shouldRun && this.stallTickTimer < 0) {
      this.stallTickTimer = setInterval(() => {
        this.onStallTick();
      }, 1000);
    } else if (!shouldRun && this.stallTickTimer >= 0) {
      clearInterval(this.stallTickTimer);
      this.stallTickTimer = -1;
    }
  }

  /** r475：停滞节拍每拍——先复查运行条件（任务全停 / 页面已不可见时自停，
   * 防某条状态变化路径漏调校准），再沿进度事件同款渲染路径轻推一次：
   * tasksVersion++ 作废 visibleTasks 缓存、tasks 整体赋值触发列表重绘
   * （r386 实证路径），卡面随之按当前时刻重算 hlsDisplaySpeed。不改任务
   * 数据、不发 AppStorage（分段计数未变，syncSegmentButton 无需跟随） */
  private onStallTick(): void {
    if (!this.homeTabShown || !UiActivity.isForeground() ||
      !this.tasks.some((t: DownloadTaskInfo) => t.status === TaskStatus.DOWNLOADING)) {
      this.syncStallTickTimer();
      return;
    }
    // r566：每拍先把下载中任务的克隆与引擎活对象对齐（字节/速度/
    // 状态/总量）——进度事件万一被节流吞掉或监听漏接，卡面至多滞后
    // 1 秒自愈，不再等下一批结算事件；字节真变了才补速度采样（与
    // progressListener 同口径，防重复点把尾部平均压低）
    let changed: boolean = false;
    for (let i: number = 0; i < this.tasks.length; i++) {
      const cur: DownloadTaskInfo = this.tasks[i];
      if (cur.status !== TaskStatus.DOWNLOADING) {
        continue;
      }
      const live: DownloadTaskInfo | undefined = this.engine.getTask(cur.id);
      if (!live) {
        continue;
      }
      if (live.downloadedSize !== cur.downloadedSize || live.speed !== cur.speed ||
        live.status !== cur.status || live.totalSize !== cur.totalSize ||
        live.isLiveRecording || cur.isLiveRecording) {
        const updated: DownloadTaskInfo = cur.clone();
        updated.downloadedSize = live.downloadedSize;
        updated.speed = live.speed;
        updated.status = live.status;
        updated.totalSize = live.totalSize;
        updated.isLiveRecording = live.isLiveRecording;
        updated.liveRecordedSec = live.liveRecordedSec;
        this.tasks.splice(i, 1, updated);
        changed = true;
        if (live.downloadedSize !== cur.downloadedSize) {
          this.recordHlsSpeedSample(cur.id, live.downloadedSize);
        }
      }
    }
    this.stallTickCount++;
    // 593残余(1458)：无数据变化时不废缓存/不复制整表，仅节拍计数驱动卡面重算；
    // 有变化才同步分段计数并整体赋值（1440）
    if (changed) {
      this.tasksVersion++;
      this.syncSegmentButton();
      this.tasks = this.tasks.slice();
    }
    const nowMs: number = Date.now();
    if (nowMs - this.hlsSpeedDiagLastLogMs > 10000) {
      this.hlsSpeedDiagLastLogMs = nowMs;
      for (const t of this.tasks) {
        if (t.status === TaskStatus.DOWNLOADING && t.isM3u8) {
          const samples: HlsSpeedSample[] = this.hlsSpeedSamples.get(t.id) ?? [];
          const newestAge: number = samples.length > 0 ? nowMs - samples[samples.length - 1].t : -1;
          logInfo(`[HLS网速诊断] task=${t.id.substring(0, 8)} samples=${samples.length} ` +
            `newestAgeMs=${newestAge} speed=${this.hlsDisplaySpeed(t)} ` +
            `text=${this.taskSpeedText(t)} bytes=${t.downloadedSize}`);
          break;
        }
      }
    }
  }

  /** 卡片副文案（不含速度——r455 起速度由 taskSpeedText 行尾单挂，见 taskCard） */
  private taskMetaText(taskIn: DownloadTaskInfo): string {
    this.stallTickDep(taskIn);
    const task: DownloadTaskInfo = this.liveTask(taskIn);
    if (task.recoveryText.length > 0 && task.status !== TaskStatus.DOWNLOADING) {
      // r627：蓝字状态词已是「正在重新拉取」，副文案只留括号内细节
      // （第N/M次/刷新清单）去重；进入重拉下载（DOWNLOADING）后本分支
      // 让位，下面的 HLS 分片/总大小文案照常显示，不再整程盖住进度
      const open: number = task.recoveryText.indexOf('（');
      return open >= 0 ? task.recoveryText.substring(open) : task.recoveryText;
    }
    if (task.status === TaskStatus.COMPLETED) {
      return task.totalSize > 0
        ? `总大小${this.formatSizeCompact(task.totalSize)}·已完成`
        : `已下载${this.formatSizeCompact(task.downloadedSize)}·已完成`;
    }
    // r784：直播录制优先于 HLS 分支——斗鱼 HLS 录制此前被下面 isM3u8 分支
    // 截走只显示「HLS流·已下载」，虎牙 FLV 落 progressText 才有录制文案；
    // 统一走 progressText 直播分支「直播录制中 mm:ss·大小」（暂停=停录收尾，
    // LiveRecorder 停止置 isLiveRecording=false，不会停在录制文案）
    if (task.isLiveRecording) {
      return this.progressText(task);
    }
    // r384：HLS 下载中专属文案——引擎窗口速度对 HLS 恒 0、总大小恒未知，下面
    // 的总大小分支进不去、原先只能落 progressText 的文案；这里直接按分片
    // 进度拼「已下载 · 分片」（速度由 taskSpeedText 以事件尾部平均单挂行尾）
    if (task.isM3u8) {
      // r617：音轨/合并阶段文案优先——r616 只把阶段分支加进 progressText，
      // 但下载中卡面实际走本函数 HLS 分支直接拼「分片 d/t」，从不落到
      // progressText，副标题故停在「分片 100/100」（真机截图实证）
      const stageText: string = audioStageText(task);
      if (stageText.length > 0 && task.status === TaskStatus.DOWNLOADING) {
        return stageText;
      }
      const prog = HlsDownloader.getInstance().getSegmentProgress(task.id);
      if (prog) {
        // r455：重要项前置，分片数放尾；速度不在串内（taskSpeedText 行尾
        // 单挂，见 taskCard）。r458：撤掉「剩余 ETA」段——中列仅约 190vp，
        // 已下载 + 剩余 + 分片仍塞不下、ETA 与分片数被省略号整段吃掉
        // （用户截图「已下载 38.6 MB · … · 162.2 KB/s」），用户拍板去掉
        // 剩余时间，分片数完整显示：已下载 X · 分片 d/t
        // r459：紧凑格式——本串内全部空格撤除（已下载后、· 两侧、分片后、
        // 大小内部的单位空格），定版「已下载41.0MB·分片123/388」；配合
        // 行尾速度紧凑格式（formatSpeedCompact）、速度前分隔点去空格与
        // 本行字号 11.5（见 taskCard），三项在中列内全显不截。仅本组合
        // 串内处理，formatSize 本体、暂停态 progressText 逐字不动
        return `已下载${formatSize(this.displayDownloadedBytes(task)).replace(' ', '')}·分片${prog.done}/${prog.total}`;
      }
      if (task.hlsTotalSegments > 0) {
        // 暂停/排队/失败态内存分片表不在：落库分片数兜底，信息与下载中同口径
        return `已下载${this.formatSizeCompact(this.displayDownloadedBytes(task))}·分片${task.hlsDoneSegments}/${task.hlsTotalSegments}`;
      }
      return `HLS流·已下载${this.formatSizeCompact(this.displayDownloadedBytes(task))}`;
    }
    if (task.status === TaskStatus.DOWNLOADING && task.totalSize > 0) {
      // 统一口径：已下载/总大小（速度行尾单挂）；原先只报总大小，
      // 已下载多少看不见（真机截图）。紧凑格式防截断
      return `已下载${this.formatProgressCompact(task.downloadedSize, task.totalSize)}`;
    }
    return this.progressText(task);
  }

  // ---------------- 任务操作 ----------------

  /** 右侧暂停/继续/重试按钮：按状态切换（已完成没有这个按钮，卡片右侧显示 ✓） */
  private togglePause(task: DownloadTaskInfo): void {
    if (task.status === TaskStatus.DOWNLOADING) {
      this.engine.pauseTask(task.id).catch((e: Error) => {
        logWarn(`暂停失败: ${e.message}`);
      });
    } else if (task.status === TaskStatus.PAUSED || task.status === TaskStatus.QUEUED) {
      if (task.url.startsWith('youtube-sabr://')) {
        // r758：录制暂停=停录保存，继续=重新解析重录，不走普通下载器
        this.openShareParse(task.url.substring('youtube-sabr://'.length), true);
        return;
      }
      this.engine.startTask(task.id).catch((e: Error) => {
        logWarn(`继续下载失败: ${e.message}`);
      });
    } else if (task.status === TaskStatus.FAILED) {
      this.retryFailedTask(task);
    }
  }

  /**
   * r401：失败任务重试分流。浏览器抓来的签名直链会过期——存了来源页
   * （referer 是抓取页面地址、与直链不同）的失败任务，先经隐藏 Web 回原页面
   * 重抓新鲜直链：拿到 → updateTaskUrl 换链（改内存 + 落库）→ 再走原重试；
   * 拿不到 → 停下并说明原因，绝不拿旧链接再失败一遍。其余失败任务（手动
   * 链接等没有来源页可回的）原重试行为一字不动。
   * r474：HLS 任务一并纳入（此前排除）——RegrabHost 按旧链类型对齐候选，
   * m3u8 任务只认新鲜 m3u8；换链后 HLS 侧有 r154 清单刷新与指纹守卫兜底，
   * 旧清单状态不会串进续传。
   * r545：HLS 任务改走 retryFailedHlsTask（见下）——r474 纳入 Regrab 是
   * 误判：RegrabHost 只在页面 HTML/DOM 里找静态直链，「播放器 JS 动态
   * 出链」的页面（123av 类）根本没有静态清单地址，必然扑空并中止重试；
   * 而自动重试走引擎 retryTask、复用落库的嗅探清单正文续传，两边口径
   * 不一致。非 HLS 任务仍走下面 r401 的 DOM 重抓，一字不动。
   */
  private retryFailedTask(task: DownloadTaskInfo): void {
    // r758：SABR 录制失败重试=重新解析原 watch 链接再录（旧任务保留）
    if (task.url.startsWith('youtube-sabr://')) {
      const watchUrl: string = task.url.substring('youtube-sabr://'.length);
      logInfo(`SABR 录制重试，重新解析: ${watchUrl}`);
      this.openShareParse(watchUrl, true);
      return;
    }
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
    if (!fn && !this.regrabMounted) {
      promptAction.showToast({ message: '正在准备刷新组件，请稍后再点重试' });
      return;
    }
    if (!fn) {
      // r628：组件未就绪则本次重试无路可走，按最终失败对齐：清恢复态、
      // 红字同步原因、发失败通知（与扑空同口径）。
      this.engine.notifyRegrabFailed(task.id, '刷新组件未就绪');
      logWarn(`拿不到新鲜链接: ${task.fileName}，刷新组件未就绪，已停止重试`);
      promptAction.showToast({ message: '拿不到新鲜链接：刷新组件未就绪，已停止重试' });
      return;
    }
    const generation: number = ++this.regrabGeneration;
    this.runRegrabRetry(task, fn, generation);
  }

  /** r751：Regrab 重试执行体（代次守卫：旧请求不误清新请求的 busy/恢复态，
   * updateTaskUrl 完成前不释放 busy——593修复 1577） */
  private async runRegrabRetry(task: DownloadTaskInfo, fn: RegrabFn,
    generation: number): Promise<void> {
    this.regrabBusy = true;
    promptAction.showToast({ message: '正在刷新链接…' });
    this.engine.setRecoveryText(task.id, '正在重新拉取（刷新链接）');
    logInfo(`Regrab 刷链接，正在重新拉取: ${task.fileName} referer=${redactUrlForLog(task.referer)}`);
    try {
      const r: RegrabResult = await fn(task.referer, task.url);
      if (r.ok) {
        await this.engine.updateTaskUrl(task.id, r.newUrl);
        logInfo(`重试前已刷新直链: ${task.fileName} ${maskUrlPassword(r.newUrl)}`);
        await this.engine.retryTask(task.id);
      } else {
        this.engine.notifyRegrabFailed(task.id, r.reason);
        logWarn(`拿不到新鲜链接: ${task.fileName}，${r.reason}，已停止重试`);
        promptAction.showToast({ message: `拿不到新鲜链接：${r.reason}，已停止重试` });
      }
    } catch (e) {
      this.engine.notifyRegrabFailed(task.id, '刷新出错');
      logWarn(`拿不到新鲜链接: ${task.fileName}，${(e as Error).message}，已停止重试`);
      promptAction.showToast({ message: '拿不到新鲜链接：刷新出错，已停止重试' });
    } finally {
      if (generation === this.regrabGeneration) {
        this.regrabBusy = false;
      }
    }
  }

  /**
   * r545：HLS 失败任务的手动重试——与自动重试同口径，不再先 Regrab：
   * 1) 落库里有可用的嗅探清单正文 → 直接 engine.retryTask，下载器自会
   *    复用正文从已写盘分片数续下（与自动重试的日志口径完全一致）；
   * 2) 正文不可用（缺失/形状异常）且有来源页可回 → 转宿主嗅探 Regrab
   *    （CdpFetcher.capturePlaylistViaHost：宿主载入来源页、捕获播放器
   *    实际发出的清单正文，与原始抓取同路），拿到后经
   *    engine.updateTaskPlaylist 落账再重试；
   * 3) 宿主嗅探也拿不到 → 按现行失败口径收尾，日志写明两段各自结果。
   * 正文「可用」的判定是形状级：#EXTM3U 开头且含 #EXTINF（媒体清单）
   * 或 #EXT-X-STREAM-INF（主清单）——存量正文是浏览器真捕获且本任务
   * 已用它下过分片，形状正常即与下载器的解析口径对齐。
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
        // 没有来源页可回：与非 HLS 的现行口径一致，直接重试（无正文的
        // 任务由下载器现拉清单）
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
        this.regrabBusy = false;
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
        // r627：宿主嗅探/落账抛异常清恢复态回红字+失败通知（与非 HLS
        // 一致），regrabBusy 一并复位，防蓝字永久残留、后续重试被挡
        this.regrabBusy = false;
        this.engine.notifyRegrabFailed(task.id, `刷新清单出错：${(e as Error).message}`);
        logWarn(`重试失败: ${(e as Error).message}`);
      }
    }).catch((e: Error) => {
      // r628：读存量清单正文阶段抛错——尚未进入刷新，不发「刷新清单
      // 出错」失败通知、不动恢复态，只记日志说明。
      logWarn(`读取存量清单失败，未做刷新: ${task.fileName}，${e.message}`);
    });
  }

  /** 多选：勾选/取消勾选一个任务 */
  /** 593修复(3611)：卡面选中判定走 Set 缓存 */
  private isTaskSelectedCached(id: string): boolean {
    if (this.selectedTaskIdsCacheRef !== this.selectedTaskIds) {
      this.selectedTaskIdsCacheRef = this.selectedTaskIds;
      this.selectedTaskIdsCache = new Set<string>(this.selectedTaskIds);
    }
    return this.selectedTaskIdsCache.has(id);
  }

  private toggleSelectTask(id: string): void {
    if (this.selectedTaskIds.includes(id)) {
      this.selectedTaskIds = this.selectedTaskIds.filter((x: string) => x !== id);
    } else {
      this.selectedTaskIds = [...this.selectedTaskIds, id];
    }
  }

  /** r447：滑动多选——全局 Y 命中哪一行（taskItemAreas 是 r270 起
   * ListItem.onAreaChange 实测的全局纵区段，与手势 fingerList 的
   * globalY 同为窗口坐标；按当前可见顺序查，行间 8vp 间隙与占位/
   * 剪贴板行不在表内、天然不命中） */
  private dragSelRowAt(globalY: number): string {
    const visible: DownloadTaskInfo[] = this.visibleTasks();
    for (const t of visible) {
      const area: ItemArea | undefined = this.taskItemAreas.get(t.id);
      if (area !== undefined && area.h > 0 && globalY >= area.y && globalY < area.y + area.h) {
        return t.id;
      }
    }
    return '';
  }

  /** r448：滑动多选——全局 Y 命中行的可见序下标（dragSelRowAt 的
   * 下标版；自动滚动时内容在静止手指下移动，靠下标定位当前行） */
  private dragSelIndexAt(globalY: number): number {
    const visible: DownloadTaskInfo[] = this.visibleTasks();
    for (let i = 0; i < visible.length; i++) {
      const area: ItemArea | undefined = this.taskItemAreas.get(visible[i].id);
      if (area !== undefined && area.h > 0 && globalY >= area.y && globalY < area.y + area.h) {
        return i;
      }
    }
    return -1;
  }

  /** r832：全局 Y 的最近行下标（照文件页 r831）——手指落在行间隙、
   * 尾部最后一行下方（胶囊带）或顶缘占位区时精确命中为 -1，用最近
   * 行作范围端点：条带内拖动恒为刷选，尾部停住靠边缘自动滚动带出
   * 新行；条带外（列表主体/尾部空白）不经此路、原生滚动不受影响 */
  private dragSelNearestIndexAt(globalY: number): number {
    const visible: DownloadTaskInfo[] = this.visibleTasks();
    let best: number = -1;
    for (let i = 0; i < visible.length; i++) {
      const area: ItemArea | undefined = this.taskItemAreas.get(visible[i].id);
      if (area === undefined || area.h <= 0) {
        continue;
      }
      if (globalY >= area.y && globalY < area.y + area.h) {
        return i;
      }
      if (area.y <= globalY) {
        best = i;
      } else if (best < 0) {
        return i;
      }
    }
    return best;
  }

  /** r832：锚点范围应用（系统文件管理同款）——以拖前快照 base 为底，
   * 只把锚点行到当前手指行之间的范围统一设为目标状态，整表一次赋值
   * （计数经 onSelectedTasksChanged Watch 实时发布）。往回滑范围收缩，
   * 退出范围的行因不在本次改动集内、自动恢复 base 的拖前状态；快速
   * 拖动跨多行由范围整段覆盖，不跳行。base 中不在当前可见集的选中
   * （另一分段/被搜索过滤）原样保留 */
  private dragSelApplyTo(curIdx: number): void {
    const visible: DownloadTaskInfo[] = this.visibleTasks();
    if (curIdx < 0 || curIdx >= visible.length || visible.length === 0) {
      return;
    }
    let anchor: number = visible.findIndex((t: DownloadTaskInfo) => t.id === this.dragSelStartId);
    if (anchor < 0) {
      anchor = Math.min(Math.max(this.dragSelAnchorIdx, 0), visible.length - 1);
    }
    const lo: number = Math.min(anchor, curIdx);
    const hi: number = Math.max(anchor, curIdx);
    if (lo === this.dragSelLastLo && hi === this.dragSelLastHi && anchor === this.dragSelLastAnchor) {
      return; // r859 同范围不重算
    }
    const next: Set<string> = new Set<string>(this.selectedTaskIds);
    if (this.dragSelLastLo >= 0) {
      for (let i = this.dragSelLastLo; i <= this.dragSelLastHi && i < visible.length; i++) {
        if (i < lo || i > hi) {
          if (this.dragSelBaseSet.has(visible[i].id)) { next.add(visible[i].id); }
          else { next.delete(visible[i].id); }
        }
      }
    }
    for (let i = lo; i <= hi; i++) {
      if (this.dragSelSelect) { next.add(visible[i].id); } else { next.delete(visible[i].id); }
    }
    this.dragSelLastLo = lo; this.dragSelLastHi = hi; this.dragSelLastAnchor = anchor;
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const id of this.dragSelBase) {
      if (next.has(id) && !seen.has(id)) { seen.add(id); out.push(id); }
    }
    for (let i = lo; i <= hi; i++) {
      if (next.has(visible[i].id) && !seen.has(visible[i].id)) { seen.add(visible[i].id); out.push(visible[i].id); }
    }
    for (const id of this.selectedTaskIds) {
      if (next.has(id) && !seen.has(id)) { seen.add(id); out.push(id); }
    }
    this.selectedTaskIds = out;
  }

  /** r448：多选操作条栏带高（胶囊 58 + 距底，与页内宿主 bottomMargin
   * 同式）——列表底缘以下这段被胶囊盖住，自动滚动的底部边缘区以
   * 胶囊顶缘为有效底界 */
  private dragSelBandH(): number {
    return 58 + Math.max(this.bottomInsetVp, 28) + 8;
  }

  /** r448：手指 Y 的边缘区判定——回 [方向, 步长]：方向 −1 上滚 /
   * +1 下滚 / 0 不在区内；边缘区为列表顶缘内 64vp 与有效底界（胶囊
   * 顶缘）上 64vp；步长随侵入深度由 2vp 线性放大到 14vp */
  private dragSelEdge(y: number): number[] {
    if (this.dragSelListBottom <= this.dragSelListTop) {
      return [0, 0];
    }
    const topEnd: number = this.dragSelListTop + this.barSpacerH() + 64; // r894 顶部区从标题栏底缘算
    if (y < topEnd) {
      const depth: number = Math.min(64, Math.max(0, topEnd - y));
      return [-1, 2 + 12 * depth / 64];
    }
    const botStart: number = this.dragSelListBottom - this.dragSelBandH() - 64;
    if (y > botStart) {
      const depth: number = Math.min(64, Math.max(0, y - botStart));
      return [1, 2 + 12 * depth / 64];
    }
    return [0, 0];
  }

  /** r859：停边缘自动滚动（DisplaySync 按帧驱动） */
  private dragSelAutoStop(): void {
    if (this.dragSelAutoDs !== null) {
      try { this.dragSelAutoDs.stop(); } catch (e) { }
      this.dragSelAutoDs = null;
    }
    this.dragSelAutoLastTs = 0;
    this.dragSelAutoStuckSince = 0;
    this.dragSelAutoPrevOffset = 0;
    this.dragSelAutoStuckArm = false;
    this.dragSelAutoStuckCount = 0;
  }

  private dragSelAutoUpdate(): void {
    if (!this.dragSelActive) {
      this.dragSelAutoStop();
      return;
    }
    if (this.dragSelEdge(this.dragSelFingerY)[0] !== 0) {
      if (this.dragSelAutoDs === null) {
        try {
          const ds: displaySync.DisplaySync = displaySync.create();
          ds.setExpectedFrameRateRange({ min: 0, max: 120, expected: 120 });
          ds.on('frame', (info: displaySync.IntervalInfo) => {
            const ts: number = info.timestamp / 1000000;
            const dt: number = this.dragSelAutoLastTs > 0 ? Math.min(50, ts - this.dragSelAutoLastTs) : 16;
            this.dragSelAutoLastTs = ts;
            this.dragSelAutoTick(dt);
          });
          this.dragSelAutoDs = ds;
          ds.start();
        } catch (e) {
          this.dragSelAutoDs = null;
        }
      }
    } else {
      this.dragSelAutoStop();
    }
  }

  /** r859：按帧匀速滚动（原 40ms 步长换算速度）；到头改 150ms 时间窗判定 */
  private dragSelAutoTick(dtMs: number): void {
    if (!this.dragSelActive || !this.multiSelect) {
      this.dragSelAutoStop();
      return;
    }
    const edge: number[] = this.dragSelEdge(this.dragSelFingerY);
    if (edge[0] === 0) {
      this.dragSelAutoStop();
      return;
    }
    const offset: number = (TabScrollers.home.currentOffset()?.yOffset ?? 0);
    const now: number = Date.now();
    if (this.dragSelAutoStuckArm && offset === this.dragSelAutoPrevOffset) {
      if (this.dragSelAutoStuckSince === 0) { this.dragSelAutoStuckSince = now; }
      if (now - this.dragSelAutoStuckSince >= 150) {
        this.dragSelAutoStop();
        return;
      }
    } else {
      this.dragSelAutoStuckSince = 0;
    }
    this.dragSelApplyTo(this.dragSelNearestIndexAt(this.dragSelFingerY));
    TabScrollers.home.scrollBy(0, edge[0] * edge[1] * dtMs / 40);
    this.dragSelAutoPrevOffset = offset;
    this.dragSelAutoStuckArm = true;
  }

  /** r448：右侧条带点按——切换点中行（与卡片点按多选分支同一路径
   * toggleSelectTask；条带已遮住选择圈列，卡片本体不会再收到这次
   * 点按，不会二次翻转） */
  private dragSelTapToggle(globalY: number): void {
    const id: string = this.dragSelRowAt(globalY);
    if (id.length === 0) {
      return;
    }
    // 新触摸先清拖选守卫（与 List 触摸 Down 清守卫同规则）
    this.dragSelClickGuard = '';
    this.toggleSelectTask(id);
  }

  /** r832：滑动多选起手（条带 PanGesture 识别时触发，此时手指已
   * 移动约 5vp、与落点同行）——起手行（间隙/尾部/顶缘回退最近行）
   * 为锚点并决定整段方向，拖前选中集存快照后立即应用单行范围 */
  private dragSelBegin(globalY: number): void {
    // r448：新拖动先清上一段拖选可能残留的 click 守卫（条带触摸不
    // 经 List，List 触摸 Down 的清守卫够不着它，见 dragSelTapToggle）
    this.dragSelClickGuard = '';
    this.dragSelFingerY = globalY;
    // r894：锚点取落指行而非手势识别行（快速起手识别时已跨行）
    const anchorY: number = this.dragSelTouchDownY >= 0 ? this.dragSelTouchDownY : globalY;
    const idx: number = this.dragSelNearestIndexAt(anchorY);
    const visible: DownloadTaskInfo[] = this.visibleTasks();
    const id: string = idx >= 0 && idx < visible.length ? visible[idx].id : '';
    logInfo(`dragSelBegin seg=${this.segment} hit=${id.length > 0 ? id : 'none'} y=${Math.round(globalY)}`);
    if (id.length === 0) {
      this.dragSelActive = false;
      this.dragSelAnchorIdx = -1;
      this.dragSelAutoStop();
      return;
    }
    this.dragSelActive = true;
    this.dragSelStartId = id;
    this.dragSelAnchorIdx = idx;
    this.dragSelSelect = !this.selectedTaskIds.includes(id);
    this.dragSelBase = this.selectedTaskIds.slice();
    this.dragSelBaseSet = new Set<string>(this.dragSelBase);
    this.dragSelLastLo = -1; this.dragSelLastHi = -1; this.dragSelLastAnchor = -1;
    this.dragSelApplyTo(this.dragSelNearestIndexAt(globalY));
    this.dragSelAutoUpdate();
  }

  /** r832：滑动多选拖动中——当前手指行作范围端点重算（往回滑收缩、
   * 退出范围的行恢复拖前状态，见 dragSelApplyTo） */
  private dragSelMove(globalY: number): void {
    if (!this.dragSelActive) {
      return;
    }
    this.dragSelFingerY = globalY;
    this.dragSelApplyTo(this.dragSelNearestIndexAt(globalY));
    this.dragSelAutoUpdate();
  }

  /** r447：滑动多选收尾（抬手/手势取消）——置起手行 click 守卫并清
   * 会话态（守卫语义见 dragSelClickGuard 字段注） */
  private dragSelFinish(): void {
    // r448：收尾先停边缘自动滚动（抬手/取消/退多选都经此或 Watch）
    this.dragSelAutoStop();
    if (this.dragSelActive && this.dragSelStartId.length > 0) {
      this.dragSelClickGuard = this.dragSelStartId;
    }
    this.dragSelActive = false;
    this.dragSelStartId = '';
    this.dragSelAnchorIdx = -1;
    this.dragSelBase = [];
    this.dragSelBaseSet = new Set<string>();
    this.dragSelLastLo = -1; this.dragSelLastHi = -1; this.dragSelLastAnchor = -1;
  }

  /** 多选是否已全选当前可见任务（可见 = 当前分段 + 搜索过滤后的列表） */
  private isAllSelected(): boolean {
    const visible: DownloadTaskInfo[] = this.visibleTasks();
    if (visible.length === 0) {
      return false;
    }
    const selectedIds: Set<string> = new Set<string>(this.selectedTaskIds);
    return visible.every((t: DownloadTaskInfo) => selectedIds.has(t.id));
  }

  /** 全选 / 取消全选当前可见任务 */
  private toggleSelectAll(): void {
    if (this.isAllSelected()) {
      this.selectedTaskIds = [];
    } else {
      this.selectedTaskIds = this.visibleTasks().map((t: DownloadTaskInfo) => t.id);
    }
  }

  /**
   * r331 诊断：删除确认后、真正删任务前落一行任务的磁盘路径——排查「应用内
   * 删了任务、系统文件管理器里文件还在」：引擎 deleteTask 会删 filePath 本体
   * 与公共目录同名副本，先看清任务里存的到底是什么路径（路径截断 160 字）。
   */
  private logDeleteTask(id: string): void {
    const t: DownloadTaskInfo | undefined = this.tasks.find((x: DownloadTaskInfo) => x.id === id);
    if (t) {
      const p: string = t.filePath.length > 160 ? `${t.filePath.substring(0, 160)}...` : t.filePath;
      logInfo(`DeleteTask id=${id} path=${p} name=${t.fileName}`);
    } else {
      logInfo(`DeleteTask id=${id} path=- name=-`);
    }
  }

  /** r332：收齐一批任务当前记着的文件路径（删任务前先收，删完任务记录就没了） */
  private taskFilePaths(ids: string[]): string[] {
    const paths: string[] = [];
    for (const id of ids) {
      const t: DownloadTaskInfo | undefined = this.tasks.find((x: DownloadTaskInfo) => x.id === id);
      if (t && t.filePath.length > 0) {
        paths.push(t.filePath);
      }
    }
    return paths;
  }

  /**
   * r332：删任务后同步删相册副本——登记进相册的图片/视频在媒体库里是另一份
   * 拷贝，引擎 deleteTask 只删下载文件，相册那份不会跟着没（r331 真机实证：
   * 文件管理器里没了、相册里还在）。按 MediaHelper 的路径→资产映射删，
   * best-effort，失败只记日志、不影响删除本身。
   */
  /**
   * r618：删任务与相册副本联动——先删相册副本，成功（或无副本/开关关）
   * 才删对应任务记录；相册未删掉（系统弹窗取消/权限未授权等）的任务
   * 保留并提示，保证相册与软件内状态一致。多选部分成功只删成功的。
   */
  private async deleteTasksWithGallery(ids: string[]): Promise<string[]> {
    // 593修复(1992/1998/2009)：先快照 id→路径，删除前按可见集复核；
    // 同步删开关关时不删相册副本；deleteTask 逐个 await 并记账失败
    const visibleIds: Set<string> = new Set<string>();
    for (const t of this.visibleTasks()) {
      visibleIds.add(t.id);
    }
    const snapshot: Map<string, string> = new Map<string, string>();
    for (const id of ids) {
      const t: DownloadTaskInfo | undefined =
        this.tasks.find((x: DownloadTaskInfo) => x.id === id);
      if (t && t.filePath.length > 0) {
        snapshot.set(id, t.filePath);
      }
    }
    const paths: string[] = [];
    snapshot.forEach((path: string) => {
      paths.push(path);
    });
    // r783：乐观移除——确认后卡片立即消失，不等相册删除/引擎删任务
    // （直播停录等待也在后台）；相册失败保留/路径变化/删除失败的
    // 任务按原位置恢复（见下方 keptIds 恢复段）
    const removedSnapshot: DownloadTaskInfo[] = [];
    const removedIndex: Map<string, number> = new Map<string, number>();
    for (const id of ids) {
      const idx: number = this.tasks.findIndex((x: DownloadTaskInfo) => x.id === id);
      if (idx >= 0) {
        removedSnapshot.push(this.tasks[idx]);
        removedIndex.set(id, idx);
      }
      this.deletingTaskIds.add(id);
    }
    if (removedSnapshot.length > 0) {
      this.tasks = this.tasks.filter((x: DownloadTaskInfo) => ids.indexOf(x.id) < 0);
      this.tasksVersion++;
      this.syncSegmentButton();
    }
    let failedPaths: string[] = [];
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    if (paths.length > 0 && MediaHelper.getGallerySyncDeleteEnabled(ctx)) {
      try {
        const res = await MediaHelper.deleteGalleryCopies(paths, ctx);
        failedPaths = res.failedPaths;
      } catch (e) {
        failedPaths = paths.slice();
      }
    }
    let keptGallery: number = 0;
    let keptChanged: number = 0;
    let deleteFailed: number = 0;
    const keptIds: string[] = [];
    for (const id of ids) {
      const snapPath: string = snapshot.get(id) ?? '';
      // r783：卡片已乐观移除，路径复核改看快照对象（引擎侧活对象）
      const t: DownloadTaskInfo | undefined =
        this.engine.getAllTasks().find((x: DownloadTaskInfo) => x.id === id);
      if (snapPath.length > 0 && failedPaths.indexOf(snapPath) >= 0) {
        keptGallery++;
        keptIds.push(id);
        continue;
      }
      if (t && snapPath.length > 0 && t.filePath !== snapPath) {
        keptChanged++;
        keptIds.push(id);
        continue;
      }
      this.logDeleteTask(id);
      try {
        const residual: string = await this.engine.deleteTask(id);
        if (residual.length > 0) {
          keptChanged++;
        }
      } catch (e) {
        deleteFailed++;
        keptIds.push(id);
        logWarn(`删除任务失败，任务 ${id} : ${(e as Error).message}`);
      }
    }
    // r783：保留/失败的任务恢复卡片（原位置、仍不在列表才放回）；
    // 成功删除的摘除 deleting 标记。引擎已删掉的失败任务不复活。
    for (const id of ids) {
      this.deletingTaskIds.delete(id);
    }
    const restore: DownloadTaskInfo[] = removedSnapshot.filter((x: DownloadTaskInfo) =>
      keptIds.indexOf(x.id) >= 0 &&
      this.engine.getAllTasks().some((y: DownloadTaskInfo) => y.id === x.id) &&
      !this.tasks.some((y: DownloadTaskInfo) => y.id === x.id));
    if (restore.length > 0) {
      const merged: DownloadTaskInfo[] = this.tasks.slice();
      restore.sort((a: DownloadTaskInfo, b: DownloadTaskInfo) =>
        (removedIndex.get(a.id) ?? 0) - (removedIndex.get(b.id) ?? 0));
      for (const task of restore) {
        const at: number = Math.min(removedIndex.get(task.id) ?? merged.length, merged.length);
        merged.splice(at, 0, task);
      }
      this.tasks = merged;
      this.tasksVersion++;
      this.syncSegmentButton();
    }
    const notes: string[] = [];
    if (keptGallery > 0) {
      notes.push(`相册副本未删除，已保留 ${keptGallery} 个任务`);
    }
    if (keptChanged > 0) {
      notes.push(`文件已保留 ${keptChanged} 个任务（路径变化/被引用/已被替换）`);
    }
    if (deleteFailed > 0) {
      notes.push(`任务删除失败 ${deleteFailed} 个`);
    }
    if (notes.length > 0) {
      promptAction.showToast({ message: notes.join('；') });
    }
    // r894：回保留/失败的任务 id，批量删调用方据此恢复选中可重试
    return keptIds;
  }

  /** 删除选中任务（多选底部栏，删前先弹确认） */
  private deleteSelectedTasks(): void {
    if (this.showDeleteConfirm) { return; } // r894 防叠确认窗
    const ids: string[] = this.selectedTaskIds.slice();
    if (ids.length === 0) {
      return;
    }
    this.deleteTaskId = '__MULTI__';
    // r830：确认文案按文件类型（全安装包报安装包，不出现图片/视频字样）
    const names: string[] = [];
    for (const id of ids) {
      const t: DownloadTaskInfo | undefined =
        this.tasks.find((x: DownloadTaskInfo) => x.id === id);
      if (t) {
        names.push(t.fileName);
      }
    }
    const label: string = MediaHelper.deleteTypeLabel(names);
    this.deleteTaskName = label === '文件' ? `${ids.length} 个任务` :
      `${ids.length} 个${label}`;
    this.showDeleteConfirm = true;
    this.deleteConfirmController = new CustomDialogController({
      builder: DeleteConfirmDialog({
        taskName: this.deleteTaskName,
        onConfirm: () => {
          this.closeDeleteConfirm();
          this.deleteTasksWithGallery(ids).then((keptIds: string[]) => {
            // r894：有保留/失败项恢复选中+多选态可直接重试，
            // 不再删失败还要重新逐个勾选
            if (keptIds.length > 0 && this.selectedTaskIds.length === 0 && !this.multiSelect) {
              this.selectedTaskIds = keptIds;
              this.multiSelect = true;
            }
          }).catch((e: Error) => {
            // r782 P0：删除失败不再静默吞（假成功），提示用户
            promptAction.showToast({ message: `删除失败：${e.message}` });
            if (this.selectedTaskIds.length === 0 && !this.multiSelect) {
              this.selectedTaskIds = ids;
              this.multiSelect = true;
            }
          });
          this.selectedTaskIds = [];
          this.multiSelect = false;
        },
        onDismiss: () => {
          this.showDeleteConfirm = false;
        }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.deleteConfirmController.open();
  }

  /** r345：分享选中任务（多选底部栏）——语义照文件页 shareSelected（ShareKit 系统
   * 分享面板、多选走 BATCH），数据源换成选中的任务：按 selectedTaskIds 在任务表里
   * 找，filePath 为空（还没落盘路径）的跳过；一条可用记录都没有就静默返回 */
  private async shareSelectedTasks(): Promise<void> {
    if (this.selectedTaskIds.length === 0) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const records: systemShare.SharedRecord[] = [];
    for (const id of this.selectedTaskIds) {
      const t: DownloadTaskInfo | undefined = this.tasks.find((x: DownloadTaskInfo) => x.id === id);
      if (!t || t.filePath.length === 0) {
        continue;
      }
      records.push({
        utd: MediaHelper.shareUtdOfFileName(t.fileName),
        label: MediaHelper.shareLabelOfFileName(t.fileName),
        uri: MediaHelper.toShareUri(t.filePath),
        title: t.fileName
      });
    }
    if (records.length === 0) {
      return;
    }
    try {
      const data: systemShare.SharedData = new systemShare.SharedData(records[0]);
      for (let i = 1; i < records.length; i++) {
        data.addRecord(records[i]);
      }
      const controller: systemShare.ShareController = new systemShare.ShareController(data);
      await controller.show(ctx, {
        selectionMode: records.length > 1 ? systemShare.SelectionMode.BATCH : systemShare.SelectionMode.SINGLE
      });
    } catch (e) {
      promptAction.showToast({ message: '分享失败' });
    }
  }

  /** 另存选中任务（多选底部栏）：一次保存选择器选目录批量另存，
   * filePath 为空的任务跳过并计失败 */
  private async saveAsSelectedTasks(): Promise<void> {
    if (this.selectedTaskIds.length === 0) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const items: SavePickerItem[] = [];
    let skipped: number = 0;
    for (const id of this.selectedTaskIds) {
      const t: DownloadTaskInfo | undefined = this.tasks.find((x: DownloadTaskInfo) => x.id === id);
      if (!t || t.filePath.length === 0) {
        skipped++;
        continue;
      }
      items.push({ filePath: t.filePath, fileName: t.fileName });
    }
    const results: boolean[] = await MediaHelper.exportManyViaSavePicker(ctx, items);
    const done: number = results.filter((r: boolean) => r).length;
    const failed: number = items.length - done + skipped;
    promptAction.showToast({ message: `另存成功 ${done} 个，失败 ${failed} 个` });
  }

  /** 清空已完成（⋮ 菜单；无已完成任务时该项置灰，见 moreMenuContent） */
  private clearCompleted(): void {
    const ids: string[] = this.tasks
      .filter((t: DownloadTaskInfo) => t.status === TaskStatus.COMPLETED)
      .map((t: DownloadTaskInfo) => t.id);
    if (ids.length === 0) {
      return;
    }
    this.deleteTaskId = '__COMPLETED__';
    this.deleteTaskName = `全部 ${ids.length} 个已完成任务`;
    this.showDeleteConfirm = true;
    this.deleteConfirmController = new CustomDialogController({
      builder: DeleteConfirmDialog({
        taskName: this.deleteTaskName,
        onConfirm: () => {
          this.closeDeleteConfirm();
          this.deleteTasksWithGallery(ids).catch((e: Error) => {
            // r782 P0：删除失败不再静默吞（假成功），提示用户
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
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.deleteConfirmController.open();
  }

  private openDeleteConfirm(task: DownloadTaskInfo): void {
    this.deleteTaskId = task.id;
    this.deleteTaskName = task.fileName;
    this.showDeleteConfirm = true;
    this.deleteConfirmController = new CustomDialogController({
      builder: DeleteConfirmDialog({
        taskName: this.deleteTaskName,
        onConfirm: () => {
          const id: string = this.deleteTaskId;
          this.closeDeleteConfirm();
          this.deleteTasksWithGallery([id]).catch((e: Error) => {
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
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.deleteConfirmController.open();
  }

  private closeDeleteConfirm(): void {
    this.showDeleteConfirm = false;
    this.deleteConfirmController?.close();
  }

  // ---------------- 新建下载 ----------------

  /**
   * r886：剪贴板自动提示调度——冷启动、回前台、回首页三处触发，延后等
   * 窗口聚焦再读（鸿蒙剪贴板仅前台可读，未聚焦时可能读空）。检查串行化：
   * 已有检查在跑时只记 pending，跑完补查一次；已有定时器不重复排。
   */
  private scheduleClipboardCheck(delayMs: number, emptyAttempt: number,
    deferAttempt: number): void {
    if (!SettingsStore.getInstance().clipboardCheck || this.clipboardPromptOpen) {
      return;
    }
    if (this.clipboardCheckInFlight) {
      this.clipboardCheckPending = true;
      return;
    }
    if (this.clipboardCheckTimer >= 0) {
      return;
    }
    this.clipboardCheckTimer = setTimeout(() => {
      this.clipboardCheckTimer = -1;
      this.checkClipboard(emptyAttempt, deferAttempt).catch((e: Error) => {
        logWarn(`[r886] clipboard check failed: ${e.message}`);
      });
    }, delayMs);
  }

  /**
   * r886：查剪贴板并自动弹下载提示。所有可解析链接都提示并标明类型：
   * 抖音/小红书/YouTube/推特内容、夸克/百度/PikPak/OneDrive 分享、
   * HLS/DASH、各类直链、FTP 与普通网页（可嗅探）。只弹提示不解析不下载，
   * 点「下载」才进既有解析流。同一链接靠持久指纹只提示一次（忽略或下载
   * 后回前台/重启都不再弹）；已有同链接任务也不弹。
   */
  private async checkClipboard(emptyAttempt: number, deferAttempt: number): Promise<void> {
    if (!SettingsStore.getInstance().clipboardCheck || this.clipboardCheckInFlight ||
      this.clipboardPromptOpen || !UiActivity.isForeground()) {
      return;
    }
    this.clipboardCheckInFlight = true;
    let retryEmpty: boolean = false;
    let defer: boolean = false;
    try {
      // r891：按华为官方流程读（hasData/detectPatterns 先判有链接，
      // 再申请 READ_PASTEBOARD 授权后 getData）——无权限时 getData
      // 读回空，正是此前一直识别不到的根因
      const text: string = await ClipboardReader.readLinkText(
        getContext(this) as common.UIAbilityContext);
      if (text.trim().length === 0) {
        // 窗口刚聚焦时剪贴板可能读空，隔 600ms 重试一次（与解析框预填同口径）
        retryEmpty = emptyAttempt < 1;
        return;
      }
      const info: ClipboardLinkInfo | null = this.classifyClipboardLink(text);
      if (info === null) {
        return;
      }
      if (this.clipboardPromptBlocked()) {
        // 已有弹窗/外部分享在处理：不叠窗、不记指纹，稍后重试（上限约 30 秒，
        // 之后等下次回前台/回首页再查）
        defer = true;
        return;
      }
      const hash: string = clipboardLinkHash(info.url);
      if (this.clipboardSeenMemory.has(hash) ||
        (await this.loadClipboardSeenHashes()).includes(hash)) {
        this.clipboardSeenMemory.add(hash);
        logInfo(`[r886] clipboard prompt skip seen type=${info.label} host=${info.host}`);
        return;
      }
      const existing: boolean = this.engine.getAllTasks()
        .some((t: DownloadTaskInfo) => t.url === info.url) ||
        this.tasks.some((t: DownloadTaskInfo) => t.url === info.url);
      if (existing) {
        await this.rememberClipboardLink(hash);
        logInfo(`[r886] clipboard prompt skip existing type=${info.label} host=${info.host}`);
        return;
      }
      // 先记指纹再弹窗：点空白/侧滑忽略后同一链接也不再重复弹
      await this.rememberClipboardLink(hash);
      this.openClipboardPrompt(info);
    } catch (e) {
      retryEmpty = emptyAttempt < 1;
      logWarn(`[r886] clipboard read failed: ${(e as Error).message}`);
    } finally {
      this.clipboardCheckInFlight = false;
      if (retryEmpty) {
        this.scheduleClipboardCheck(600, emptyAttempt + 1, deferAttempt);
      } else if (defer && deferAttempt < 20) {
        this.scheduleClipboardCheck(1500, emptyAttempt, deferAttempt + 1);
      } else if (this.clipboardCheckPending) {
        this.clipboardCheckPending = false;
        this.scheduleClipboardCheck(350, 0, 0);
      }
    }
  }

  /** r886：剪贴板提示避让——已有本页弹窗/多选/外部分享待处理时不叠窗 */
  private clipboardPromptBlocked(): boolean {
    return this.clipboardPromptOpen || this.showEditor || this.qualityBusy ||
      this.shareDialogOpen || this.multiSelect || this.showDeleteConfirm ||
      this.showExit || EntryAbility.pendingSharedUrl.length > 0 ||
      EntryAbility.pendingNotifyAction.length > 0 ||
      (AppStorage.get<string>('sharedInUrl') ?? '').length > 0;
  }

  /** r886：从剪贴板文本抠链接并识别类型（分享文案混排也能抠，见 extractShareUrl） */
  private classifyClipboardLink(text: string): ClipboardLinkInfo | null {
    let url: string = ShareParser.extractShareUrl(text);
    if (url.length === 0) {
      const ftpMatch: RegExpExecArray | null = /ftp:\/\/[^\s"'<>]+/i.exec(text);
      if (ftpMatch === null) {
        return null;
      }
      url = ftpMatch[0];
      const badTail: string = '，。！？；：、）】」』…·';
      while (url.length > 0 && badTail.indexOf(url.charAt(url.length - 1)) >= 0) {
        url = url.substring(0, url.length - 1);
      }
      url = `ftp://${url.substring(url.indexOf('://') + 3)}`;
    }
    url = this.rewrite24vids(url);
    const host: string = clipboardHostOf(url);
    if (host.length === 0) {
      return null;
    }
    const platform: string = ShareParser.detectPlatform(url);
    let platformName: string = '';
    if (platform === 'douyin') {
      platformName = '抖音';
    } else if (platform === 'xhs') {
      platformName = '小红书';
    } else if (platform === 'youtube') {
      platformName = 'YouTube';
    } else if (platform === 'twitter') {
      platformName = '推特';
    } else if (platform === 'bilibili') {
      platformName = 'B站';
    } else if (platform === 'douyu') {
      platformName = '斗鱼';
    } else if (platform === 'huya') {
      platformName = '虎牙';
    }
    if (platformName.length > 0 && ShareParser.isContentUrl(url)) {
      // r933：斗鱼/虎牙房间页标明直播（非房间页下方落「网页（可嗅探）」）
      const label: string = (platform === 'douyu' || platform === 'huya') ?
        `${platformName}直播` : platformName;
      return { url: url, label: label, host: host };
    }
    const path: string = clipboardPathOf(url);
    if (BaiduShare.isShareHost(host) && /^\/s\/1?[A-Za-z0-9_-]+/.test(path)) {
      return { url: url, label: '百度网盘', host: host };
    }
    if (QuarkShare.isShareHost(host) && /^\/s\/[A-Za-z0-9_-]+/.test(path)) {
      return { url: url, label: '夸克网盘', host: host };
    }
    if (WeixinChannelsShare.isShareUrl(url)) {
      return { url: url, label: '微信视频号', host: host };
    }
    if (PikPakShare.isShareHost(host) && /^\/s\/[A-Za-z0-9_-]+/.test(path)) {
      return { url: url, label: 'PikPak', host: host };
    }
    if (OneDriveShare.isShareHost(host) && path.length > 1) {
      return { url: url, label: 'OneDrive', host: host };
    }
    const ext: string = extOfFile(path.substring(path.lastIndexOf('/') + 1));
    const directLabel: string = clipboardDirectLabel(ext);
    if (url.startsWith('ftp://')) {
      return {
        url: url,
        label: directLabel.length > 0 ? `FTP ${directLabel}` : 'FTP 链接',
        host: host
      };
    }
    if (directLabel.length > 0) {
      return { url: url, label: directLabel, host: host };
    }
    if (platformName.length > 0) {
      return { url: url, label: `${platformName}网页（可嗅探）`, host: host };
    }
    return { url: url, label: '网页链接（可嗅探）', host: host };
  }

  /** r886：读持久已提示指纹（只存哈希数组，不存原链接） */
  private async loadClipboardSeenHashes(): Promise<string[]> {
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(
        getContext(this) as common.UIAbilityContext, 'onedm_clipboard_prompt');
      const value: preferences.ValueType = await prefs.get('seen_hashes', '[]');
      if (typeof value !== 'string') {
        return [];
      }
      const parsed: string[] = JSON.parse(value) as string[];
      const out: string[] = [];
      if (Array.isArray(parsed)) {
        for (const item of parsed) {
          if (typeof item === 'string' && item.length > 0) {
            out.push(item);
          }
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  /** r886：记已提示指纹（内存 + 持久各一份，持久只留最近 200 条） */
  private async rememberClipboardLink(hash: string): Promise<void> {
    this.clipboardSeenMemory.add(hash);
    try {
      const seen: string[] = await this.loadClipboardSeenHashes();
      if (seen.includes(hash)) {
        return;
      }
      seen.push(hash);
      const kept: string[] = seen.length > 200 ? seen.slice(seen.length - 200) : seen;
      const prefs: preferences.Preferences = await preferences.getPreferences(
        getContext(this) as common.UIAbilityContext, 'onedm_clipboard_prompt');
      await prefs.put('seen_hashes', JSON.stringify(kept));
      await prefs.flush();
    } catch (e) {
      // 持久失败时内存指纹仍保证本进程不重复弹
      logWarn(`[r886] clipboard seen persist failed: ${(e as Error).message}`);
    }
  }

  /** r886：弹剪贴板下载提示（居中 92% 真材质窗，无取消钮，点空白/侧滑忽略） */
  private openClipboardPrompt(info: ClipboardLinkInfo): void {
    this.clipboardPromptUrl = info.url;
    this.clipboardPromptLabel = info.label;
    this.clipboardPromptOpen = true;
    logInfo(`[r886] clipboard prompt type=${info.label} host=${info.host}`);
    this.clipboardPromptController?.close();
    this.clipboardPromptController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false,
        contentBuilder: () => {
          this.clipboardPromptContent();
        },
        onDismiss: () => {
          this.clipboardPromptOpen = false;
          this.clipboardPromptController = null;
        }
      }),
      alignment: DialogAlignment.Center,
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => {
        if (action.reason === DismissReason.PRESS_BACK) {
          action.dismiss();
        }
      },
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(),
      systemMaterial: Theme.materialOrFallback()
    });
    this.clipboardPromptController.open();
  }

  /** r886：剪贴板提示内容——标题、识别类型、链接与全宽下载钮 */
  @Builder
  private clipboardPromptContent() {
    Column({ space: 12 }) {
      Text('检测到可下载链接')
        .fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        .width('100%').textAlign(TextAlign.Start)
      Text(`类型：${this.clipboardPromptLabel}`)
        .fontSize(15).fontWeight(FontWeight.Medium).fontColor(Theme.text())
        .width('100%').textAlign(TextAlign.Start)
      Text(this.clipboardPromptUrl)
        .fontSize(13).fontColor(Theme.muted()).width('100%')
        .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
      Text('点“解析”开始解析，解析后可选择画质或文件；不会自动下载。')
        .fontSize(13).fontColor(Theme.muted()).width('100%')
      Button('解析').border({ width: 1, color: Theme.controlBorder() })
        .width('100%').height(48).borderRadius(24).fontSize(15)
        .backgroundColor(Theme.dialogBtnBg()).fontColor(Theme.text()).focusable(false)
        .onClick(() => {
          this.downloadClipboardPrompt();
        })
    }.padding(16).width('100%').backgroundColor(Color.Transparent)
  }


  /** r817：24vids 聚合页套 Cloudflare 验证且播放器不唤醒只出头像图；
   * 链接末尾 -p-tw-<推文ID> 直接改走现有推特解析，绕开该站 */
  private rewrite24vids(url: string): string {
    const m: RegExpExecArray | null =
      /^https?:\/\/(?:www\.)?24vids\.com\/[^?#]*-p-tw-(\d+)/i.exec(url);
    if (m === null) {
      return url;
    }
    const rewritten: string = `https://x.com/i/status/${m[1]}`;
    logInfo(`[r817] 24vids 提取推文ID走推特解析 id=${m[1]}`);
    return rewritten;
  }

  /**
   * r886：点剪贴板提示的「下载」才开始解析——先关净提示窗再进解析流，
   * 防双弹窗重影。平台内容走分享解析自动解析出候选；其余（网盘/直链/
   * HLS/DASH/FTP/普通网页）走与 + 号新建下载完全相同的 confirmAddDownload
   * 分流（画质/候选确认后才建任务，绝不自动下载）。
   */
  private downloadClipboardPrompt(): void {
    const url: string = this.clipboardPromptUrl;
    const label: string = this.clipboardPromptLabel;
    if (url.length === 0) {
      return;
    }
    this.clipboardPromptController?.close();
    setTimeout(() => {
      this.startClipboardDownload(url, label).catch((e: Error) => {
        logWarn(`[r886] clipboard download failed: ${e.message}`);
        promptAction.showToast({ message: `解析失败：${e.message}` });
      });
    }, 150);
  }

  private async startClipboardDownload(url: string, label: string): Promise<void> {
    logInfo(`[r886] clipboard download clicked type=${label} host=${clipboardHostOf(url)}`);
    if (ShareParser.isContentUrl(url)) {
      this.openShareParse(url, true);
      return;
    }
    if (this.qualityBusy) {
      promptAction.showToast({ message: '正在解析其他链接，请稍后再试' });
      return;
    }
    const pathOnly: string = url.split('#')[0].split('?')[0].toLowerCase();
    this.editorMode = url.startsWith('ftp://') ? 'ftp'
      : (pathOnly.endsWith('.m3u8') ? 'm3u8' : 'url');
    this.editorUrl = url;
    this.editorFileName = '';
    // showEditor 是画质/页面解析会话的存活标记（probe* 据此判取消）；
    // 本路不开编辑器弹窗，只借它作会话标记，画质窗交接时 closeEditor 会清掉
    this.showEditor = true;
    try {
      await this.confirmAddDownload();
    } finally {
      if (!this.qualityBusy && this.pendingQualityOpen === null &&
        this.qualityController === null) {
        this.showEditor = false;
      }
    }
  }

  /** 打开新建下载编辑器（+ 号底弹窗点 URL/M3U8/FTP/BT 后进来）。
   * r491：presetUrl 给外部分享分流预填地址（直链确认/FTP），缺省行为不变 */
  private openEditor(mode: string, presetUrl: string = ''): void {
    this.editorMode = mode;
    this.editorUrl = presetUrl;
    this.editorFileName = '';
    this.openEditorDialog();
  }

  private openEditorDialog(): void {
    this.showEditor = true;
    this.editorController = new CustomDialogController({
      builder: NewDownloadDialog({
        url: this.editorUrl,
        fileName: this.editorFileName,
        mode: this.editorMode,
        onConfirm: async (url: string, fileName: string): Promise<string> => {
          this.editorUrl = url;
          this.editorFileName = fileName;
          return await this.confirmAddDownload();
        },
        onParseShare: async (text: string): Promise<boolean> => {
          return await this.parseShareForDialog(text, this.shareParseGeneration);
        },
        onShareParseCancel: () => {
          // r772：取消即作废代次，迟到 tiers 不写 shareResult、不污染下一轮
          ++this.shareParseGeneration;
          this.shareResult = null;
          this.shareParseOk = false;
          logInfo('分享解析已作废（用户取消，迟到结果丢弃）');
        },
        registerWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          this.shareSession.webExtractor = fn;
        },
        registerXhsWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          this.shareSession.xhsExtractor = fn;
        },
        registerTwWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          this.shareSession.twExtractor = fn;
        },
        registerYtWebExtractor: (_fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          // r758：YouTube 录制走根层常驻宿主，弹窗面板不注册（防覆盖宿主）
        },
        onShareResultReady: (): ShareParseResult | null => {
          return this.shareResult;
        },
        onDownloadOne: (index: number): boolean => {
          return this.dispatchShareCandidate(index, false);
        },
        onDownloadAll: (): boolean[] => {
          const r: ShareParseResult | null = this.shareResult;
          return r !== null ? this.dispatchAllShareCandidates(r) : [];
        },
        onDownloadSelected: (indices: number[]): boolean[] => {
          const r: ShareParseResult | null = this.shareResult;
          if (r !== null && indices.length > 0 && indices[0] < r.candidates.length &&
            r.candidates[indices[0]].recordQuality > 0) {
            const flags: boolean[] = r.candidates.map((): boolean => false);
            flags[indices[0]] = this.dispatchShareCandidate(indices[0], false);
            return flags;
          }
          return r !== null ? ShareCandidateDispatcher.dispatchAllShareCandidates(r,
            getContext(this) as common.UIAbilityContext, indices) : [];
        },
        onCancelCreate: () => {
          // 取消/超时作废本轮画质探测代次，迟到结果不再弹窗/建任务
          this.qualityGeneration++;
          this.qualityBusy = false;
          logInfo('新建下载本轮已作废（取消或超时）');
        },
        onDismiss: () => {
          this.showEditor = false;
        }
      }),
      // r439：按用户决定退回 r434 之前的居中弹窗（撤 Bottom + width 100%
      // + keyboardAvoidMode 的底页口径，与删除确认/解析结果弹窗同式）
      alignment: DialogAlignment.Center,
      autoCancel: false, // r779：加号入口保留取消钮，点空白不关
      onWillDismiss: (action: DismissDialogAction) => { // r778：侧滑/返回=取消（清理与取消钮同体），点空白不关
        if (action.reason === DismissReason.PRESS_BACK) { this.qualityGeneration++; this.qualityBusy = false; ++this.shareParseGeneration; this.shareResult = null; this.shareParseOk = false; action.dismiss(); }
      },
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      // 与解析/画质/结果弹窗同宽（左右各约16vp边距），转交时不变宽跳变
      width: '92%',
      // 位置固定：开始嗅探自动收键盘，弹窗不随键盘起落位移
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.editorController.open();
  }

  private closeEditor(): void {
    this.showEditor = false;
    this.editorController?.close();
  }

  /** 确认新建下载（从编辑器）：平台链接转分享解析；M3U8/DASH 先读画质档、
   * 直链先探大小、普通网页先解析页面媒体——一律弹画质确认（标大小）后建任务；
   * FTP 直建。593残余(2305)：解析与建任务异常分离，建任务失败不误报解析失败 */
  private async confirmAddDownload(): Promise<string> {
    let url: string = this.editorUrl.trim();
    if (!url.startsWith('http://') && !url.startsWith('https://') &&
      !url.startsWith('ftp://')) {
      // 粘贴的是整段分享文案时先抠出链接，避免误判非 http 后卡忙碌态
      const extracted: string = ShareParser.extractShareUrl(url);
      if (extracted.length > 0) {
        url = extracted;
      }
    }
    url = this.rewrite24vids(url);
    if (url.length === 0) {
      promptAction.showToast({ message: '请输入下载链接' });
      return '';
    }
    const fileName: string = this.editorFileName.trim();
    if (this.editorMode === 'ftp') {
      if (!url.startsWith('ftp://')) {
        promptAction.showToast({ message: '请输入 ftp:// 开头的地址' });
        return '';
      }
      await this.createDirectTask(url, fileName);
      return '';
    }
    if (url.toLowerCase().startsWith('magnet:?')) {
      promptAction.showToast({ message: '不支持磁力链接' });
      return '';
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      promptAction.showToast({ message: '请输入 http(s) 链接' });
      return '';
    }
    const platform: string = ShareParser.detectPlatform(url);
    // r886：只认内容页转分享解析；平台首页/搜索等普通页落下面的网页嗅探
    // （剪贴板提示点下载也走本分流，非内容页不能在这里返回空转）
    if (this.editorMode !== 'm3u8' && ShareParser.isContentUrl(url)) {
      logInfo(`新建下载平台链接同弹窗转解析 platform=${platform}`);
      // 键盘手动控制（用户明确要求）：同一弹窗内切解析段，链接输入框
      // 不销毁、焦点不转移，键盘不自动收起也不自动弹出。
      ++this.shareParseGeneration;
      this.shareResult = null;
      this.shareParseOk = false;
      return url;
    }
    const pathOnly: string = url.split('#')[0].split('?')[0].toLowerCase();
    const isDash: boolean = pathOnly.endsWith('.mpd');
    if (this.editorMode === 'm3u8' || pathOnly.endsWith('.m3u8') || isDash) {
      await this.probeQualityAndAdd(url, fileName, isDash);
      return '';
    }
    if (looksLikeDirectFileUrl(url)) {
      await this.confirmDirectDownload(url, fileName);
      return '';
    }
    // r812：PikPak 分享页跳过 HEAD 直链判定，直接进适配器
    const hostMatch2: RegExpExecArray | null = /^https?:\/\/([^/?#]+)/i.exec(url);
    if (hostMatch2 !== null && (PikPakShare.isShareHost(hostMatch2[1].toLowerCase()) ||
      QuarkShare.isShareHost(hostMatch2[1].toLowerCase()) ||
      BaiduShare.isShareHost(hostMatch2[1].toLowerCase()) ||
      WeixinChannelsShare.isShareUrl(url))) {
      await this.probePageQualityAndAdd(url, fileName);
      return '';
    }
    // 无扩展名/未知扩展名：先 HEAD 查 Content-Type/Disposition，
    // 是文件直链直接确认下载，不再当网页探测+通用嗅探白等 30 秒
    if (await this.tryDirectByContentType(url, fileName)) {
      return '';
    }
    await this.probePageQualityAndAdd(url, fileName);
    return '';
  }

  /** HEAD 判定文件直链（6 秒竞速）：非 HTML/附件 → 直链确认（标大小）；
   * HTML/探测失败 → false，交回网页解析。探到的大小/文件名透传不复探 */
  private async tryDirectByContentType(url: string, fileName: string): Promise<boolean> {
    promptAction.showToast({ message: '正在识别链接…' });
    let timerId: number = -1;
    const timeoutPromise: Promise<null> = new Promise<null>(
      (resolve: (value: null) => void) => {
        timerId = setTimeout(() => {
          resolve(null);
        }, 6000);
      });
    try {
      const probe = await Promise.race([
        HttpClient.probe(url), timeoutPromise]);
      if (probe === null) {
        logWarn('直链 Content-Type 判定超时，转网页解析');
        return false;
      }
      if (!isFileContentType(probe.contentType, probe.contentDisposition)) {
        return false;
      }
      logInfo(`直链文件判定命中 contentType=${probe.contentType} ` +
        `size=${probe.totalSize}，直接确认下载`);
      const dispName: string = fileNameFromDisposition(probe.contentDisposition);
      await this.confirmDirectDownload(url, fileName,
        probe.totalSize > 0 ? probe.totalSize : 0, dispName);
      return true;
    } catch (e) {
      logWarn(`直链 Content-Type 判定失败，转网页解析: ${(e as Error).message}`);
      return false;
    } finally {
      if (timerId >= 0) {
        clearTimeout(timerId);
      }
    }
  }

  // ---------------- r751：下载前画质确认 ----------------

  /** 释放画质探测忙标记（只有本代次能释放，迟到轮次不误清新轮次） */
  private releaseQualityBusy(generation: number): void {
    if (this.qualityBusyGeneration === generation) {
      this.qualityBusy = false;
    }
  }

  /** 单档选项（直链/推特等只有一个候选时）：subLabel 标分辨率（探到才标）+
   * 大小；探不到大小写「大小待下载时确认」，不裸奔「大小未知」，也不误标
   * 「最高画质」于未知档位——只有一个候选只标「唯一档位」 */
  private makeSingleQualityOption(key: string, label: string, estimatedBytes: number,
    bandwidth: number = 0, width: number = 0, height: number = 0): QualityOption {
    const option: QualityOption = new QualityOption();
    option.key = key;
    option.bandwidth = bandwidth;
    option.width = width;
    option.height = height;
    option.estimatedBytes = Number.isFinite(estimatedBytes) && estimatedBytes > 0 ? estimatedBytes : 0;
    option.label = label;
    const parts: string[] = [];
    if (option.width > 0 && option.height > 0) {
      parts.push(`${option.width}×${option.height}`);
    } else if (option.height > 0) {
      parts.push(`${option.height}p`);
    }
    parts.push(option.estimatedBytes > 0 ? formatSize(option.estimatedBytes) : '大小待下载时确认');
    parts.push('唯一档位');
    option.subLabel = parts.join(' · ');
    option.groupKey = 'single';
    return option;
  }

  /**
   * 归一化画质档 subLabel：保证每档都标大小（探不到为「大小待下载时
   * 确认」）与分辨率/码率估算；多档时首档标「最高画质」，单档只标
   * 「唯一档位」不误标最高；已有大小文案不重复添加。
   */
  private normalizeQualityOptions(options: QualityOption[]): QualityOption[] {
    const sizeRe: RegExp = /\d+(?:\.\d+)?\s*(?:[KMGTPE]i?B|B|字节)(?![a-z/])/i;
    const rateRe: RegExp = /码率|[kmgt]?bps|[kmgt]?bit\/s/i;
    const out: QualityOption[] = [];
    for (let i: number = 0; i < options.length; i++) {
      const src: QualityOption = options[i];
      const option: QualityOption = new QualityOption();
      option.key = src.key;
      option.bandwidth = src.bandwidth;
      option.width = src.width;
      option.height = src.height;
      option.estimatedBytes = src.estimatedBytes;
      option.label = src.label;
      option.groupKey = src.groupKey;
      const parts: string[] = [];
      const existing: string = src.subLabel.trim();
      if (existing.length > 0) {
        for (const part of existing.split('·')) {
          const text: string = part.trim();
          if (text.length > 0 && text !== '最高画质' && text !== '唯一档位' &&
            text !== '最高画质·唯一档位' && text !== '大小未知' &&
            text !== '大小待下载时确认') {
            parts.push(text);
          }
        }
      }
      const joined: string = parts.join(' · ');
      if (!sizeRe.test(joined)) {
        const sizeText: string = Number.isFinite(src.estimatedBytes) && src.estimatedBytes > 0
          ? `约 ${formatSize(src.estimatedBytes)}` : '大小待下载时确认';
        parts.unshift(sizeText);
      }
      // 分辨率：label/subLabel 都没标时补进 subLabel（大小之后）
      const resolutionText: string = src.width > 0 && src.height > 0
        ? `${src.width}×${src.height}` : (src.height > 0 ? `${src.height}p` : '');
      if (resolutionText.length > 0 &&
        `${src.label} ${parts.join(' · ')}`.indexOf(resolutionText) < 0 &&
        (src.height <= 0 || `${src.label} ${parts.join(' · ')}`.indexOf(`${src.height}p`) < 0)) {
        parts.splice(Math.min(1, parts.length), 0, resolutionText);
      }
      if (!rateRe.test(parts.join(' · ')) && src.bandwidth > 0) {
        const rateText: string = src.bandwidth >= 1000000
          ? `估算码率 ${(src.bandwidth / 1000000).toFixed(1)} Mbps`
          : `估算码率 ${Math.max(1, Math.round(src.bandwidth / 1000))} Kbps`;
        parts.push(rateText);
      }
      // 最高画质只标多档视频的首档：图片/文件/音频混排与未知画质不标
      const videoOptions: QualityOption[] = options.filter(
        (o: QualityOption): boolean => !o.groupKey.startsWith('image-') &&
          !o.groupKey.startsWith('archive-') && !o.groupKey.startsWith('installer-') &&
          !o.groupKey.startsWith('audio-'));
      if (videoOptions.length > 1 && videoOptions[0] === src && src.height > 0) {
        parts.push('最高画质');
      }
      if (options.length === 1) {
        parts.push('唯一档位');
      }
      option.subLabel = parts.join(' · ');
      out.push(option);
    }
    return out;
  }

  /**
   * 打开画质确认弹窗（下载前必经）：先关编辑器再开（交接标记防双弹窗），
   * onPick 回传勾选下标；errorText 非空时弹窗显示失败原因 + 仍按最高档下载。
   */
  private openQualityDialog(title: string, options: QualityOption[],
    onPick: (indices: number[]) => void, errorText: string = '',
    fallbackText: string = '', fallbackHint: string = '',
    noteText: string = '',
    sizeCandidates: PageMediaCandidate[] = []): void {
    const normalizedOptions: QualityOption[] = this.normalizeQualityOptions(options);
    const openQuality = (): void => {
      this.qualityController?.close();
      this.qualityController = new CustomDialogController({
        builder: QualitySelectDialog({
          title: title,
          options: normalizedOptions,
          sizeCandidates: sizeCandidates,
          noteText: noteText,
          errorText: errorText,
          fallbackText: fallbackText,
          fallbackHint: fallbackHint,
          onPick: (indices: number[]) => {
            onPick(indices);
          },
          onCancel: () => {
            this.qualityGeneration++;
            this.qualityBusy = false;
          },
          onDismiss: () => {
            this.qualityController = null;
          }
        }),
        alignment: DialogAlignment.Center,
        // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
        keyboardAvoidMode: KeyboardAvoidMode.NONE,
        autoCancel: false, // r781：加号流程保留取消钮，点空白不关
        onWillDismiss: (action: DismissDialogAction) => { // 侧滑/返回=取消（清理与取消钮同体）
        if (action.reason === DismissReason.PRESS_BACK) { this.qualityGeneration++; this.qualityBusy = false; action.dismiss(); }
      },
        customStyle: false,
        backgroundColor: Color.Transparent,
        cornerRadius: 24,
        width: '92%',
        maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
        backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
        systemMaterial: Theme.materialOrFallback()
      });
      this.qualityController.open();
    };
    if (this.showEditor) {
      this.pendingQualityOpen = openQuality;
      this.qualityHandoffPending = true;
      this.closeEditor();
      // 同帧关编辑器开画质窗会叠窗残留，延迟等关窗收尾再开
      setTimeout(() => {
        const pending: (() => void) | null = this.pendingQualityOpen;
        this.pendingQualityOpen = null;
        this.qualityHandoffPending = false;
        if (pending !== null) {
          pending();
        }
      }, 350);
    } else {
      openQuality();
    }
  }

  /** 按画质档建 HLS/DASH 任务（qualityKey/bandwidth/height 传引擎选档） */
  private async createQualityTask(url: string, fileName: string, option: QualityOption,
    playlistText: string, isDash: boolean): Promise<void> {
    try {
      this.closeEditor();
      this.closeEditor();
      const task: DownloadTaskInfo = await this.engine.addTask(url,
        fileName.length > 0 ? fileName : undefined, undefined, undefined, undefined,
        playlistText.length > 0 ? playlistText : undefined, isDash ? undefined : true,
        undefined, getContext(this) as common.UIAbilityContext, undefined,
        option.key.length > 0 ? option.key : undefined,
        option.bandwidth > 0 ? option.bandwidth : undefined,
        option.height > 0 ? option.height : undefined);
      promptAction.showToast({ message: '已开始下载' });
      this.switchToDownloading(); // r851 源头对齐分段
      this.engine.startTask(task.id).catch((e: Error) => {
        logWarn(`下载失败: ${e.message}`);
      });
    } catch (e) {
      logWarn(`新建下载失败: ${(e as Error).message}`);
      promptAction.showToast({ message: `新建下载失败: ${(e as Error).message}` });
    }
  }

  /** M3U8/DASH 链接：先拉清单解析画质档（标大小），弹窗确认后才建任务；
   * 清单失败也弹确认（仍按最高档下载），不静默直下 */
  private async probeQualityAndAdd(url: string, fileName: string, isDash: boolean): Promise<void> {
    if (this.qualityBusy) {
      return;
    }
    const generation: number = ++this.qualityGeneration;
    this.qualityBusy = true;
    this.qualityBusyGeneration = generation;
    promptAction.showToast({ message: '正在读取画质…' });
    let result: QualityFetchResult | null = null;
    let errorText: string = '';
    try {
      result = await QualityProbe.fetchOptions(url, isDash);
    } catch (e) {
      errorText = (e as Error).message;
      logWarn(`读取画质失败: ${errorText}`);
    }
    if (generation !== this.qualityGeneration || !this.showEditor) {
      this.releaseQualityBusy(generation);
      return;
    }
    this.releaseQualityBusy(generation);
    const options: QualityOption[] = result !== null ? result.options.slice() : [];
    const playlistText: string = result !== null ? result.playlistText : '';
    if (options.length === 0) {
      const fallback: QualityOption = new QualityOption();
      fallback.key = isDash ? 'dash-default' : 'hls-default';
      fallback.label = isDash ? 'DASH 原始画质' : 'HLS 原始画质';
      fallback.subLabel = '大小待下载时确认 · 唯一档位';
      fallback.groupKey = 'manifest';
      options.push(fallback);
      if (errorText.length === 0) {
        errorText = '清单里没有可选择的画质档';
      }
    }
    this.openQualityDialog('选择画质', options, (indices: number[]) => {
      const picked: number = indices.length > 0 ? indices[0] : 0;
      const option: QualityOption = options[Math.min(picked, options.length - 1)];
      this.createQualityTask(url, fileName, option, playlistText, isDash);
    }, errorText.length > 0 ? `清单拉取/解析失败：${errorText}` : '',
      errorText.length > 0 ? '仍按原始档下载' : '',
      errorText.length > 0 ? '可以仍按原始画质下载，或取消后改链接重试' : '');
  }

  /** 页面候选建任务（带 referer/cookie/请求头与画质键，成品只建一份） */
  private async createPageCandidateTask(candidate: PageMediaCandidate,
    title: string): Promise<boolean> {
    try {
      const task: DownloadTaskInfo = await this.engine.addTask(candidate.url,
        candidate.fileName.length > 0 ? candidate.fileName : undefined,
        candidate.referer.length > 0 ? candidate.referer : undefined,
        candidate.cookies.length > 0 ? candidate.cookies : undefined,
        candidate.headersJson.length > 0 ? candidate.headersJson : undefined,
        undefined, candidate.isHls ? true : undefined,
        candidate.contentType.length > 0 ? candidate.contentType : undefined,
        getContext(this) as common.UIAbilityContext, undefined,
        candidate.qualityKey.length > 0 ? candidate.qualityKey : undefined,
        candidate.bandwidth > 0 ? candidate.bandwidth : undefined,
        candidate.height > 0 ? candidate.height : undefined,
        candidate.sizeExact && candidate.estimatedBytes > 0 ?
          candidate.estimatedBytes : undefined);
      this.engine.startTask(task.id).catch((e: Error) => {
        logWarn(`下载失败: ${e.message}`);
      });
      return true;
    } catch (e) {
      logWarn(`新建下载失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 页面候选多选建任务：逐个建、汇总提示（音频时长/标题多选同走此路） */
  private async createPageCandidateTasks(candidates: PageMediaCandidate[],
    title: string): Promise<void> {
    let added: number = 0;
    let lazyFailed: number = 0;
    for (const candidate of candidates) {
      // r812：PikPak 懒取直链，勾选后才取 file_info
      if (PikPakShare.isLazyUrl(candidate.url)) {
        // r813：share/file id 落 qualityKey，引擎据此单连接+416刷新直链
        candidate.qualityKey = candidate.url;
      }
      if (PikPakShare.isLazyUrl(candidate.url) &&
        !await PikPakShare.fetchDirectLink(candidate)) {
        lazyFailed++;
        continue;
      }
      if (QuarkShare.isLazyUrl(candidate.url) &&
        !await QuarkShare.fetchDirectLink(candidate)) {
        lazyFailed++;
        continue;
      }
      if (BaiduShare.isLazyUrl(candidate.url) &&
        !await BaiduShare.fetchDirectLink(candidate)) {
        lazyFailed++;
        continue;
      }
      if (await this.createPageCandidateTask(candidate, title)) {
        added++;
      }
    }
    this.closeEditor();
    if (added > 0) {
      promptAction.showToast({ message: lazyFailed > 0
        ? `已开始下载 ${added} 个，${lazyFailed} 个取直链失败（可能需登录或提取码）`
        : `已开始下载 ${added} 个` });
    } else {
      if (lazyFailed > 0) {
        logLoginHint(LOGIN_HINT_BAIDU);
      }
      promptAction.showToast({ message: lazyFailed > 0
        ? `取直链失败：${LOGIN_HINT_BAIDU}（其他网盘可能需登录或提取码）`
        : '新建下载失败，请重试' });
    }
  }

  /** 页面解析结果 → 画质确认弹窗（候选与档位同序，subLabel 标大小/时长）。
   * 单档直链若大小/分辨率仍未知（上游探测超时/熔断），弹窗前带候选的
   * referer/cookie 复探一次（HEAD/Range 大小 + 头尾字节分辨率），
   * 探不到才走「大小待下载时确认」兜底，不裸奔「大小未知」 */
  private async openPageQualityOptions(result: PageMediaResult, generation: number): Promise<void> {
    if (generation !== this.qualityGeneration) {
      return;
    }
    const candidates: PageMediaCandidate[] = result.candidates;
    // r785 P2：单候选大小/分辨率不再弹窗前阻塞复探，弹窗打开后后台回填
    let options: QualityOption[] = result.options.slice();
    if (options.length !== candidates.length) {
      options = [];
      for (let i: number = 0; i < candidates.length; i++) {
        const c: PageMediaCandidate = candidates[i];
        const option: QualityOption = new QualityOption();
        option.key = c.qualityKey.length > 0 ? c.qualityKey : `page-${i}`;
        option.bandwidth = c.bandwidth;
        option.width = c.width;
        option.height = c.height;
        option.estimatedBytes = c.estimatedBytes;
        option.label = c.title.length > 0 ? c.title :
          (c.fileName.length > 0 ? c.fileName : `媒体 ${i + 1}`);
        const parts: string[] = [];
        if (c.height > 0) {
          parts.push(`${c.height}p`);
        }
        if (c.estimatedBytes > 0) {
          parts.push(`约 ${formatSize(c.estimatedBytes)}`);
        } else if (c.bandwidth > 0 && c.durationSec > 0) {
          parts.push(`约 ${formatSize(Math.round(c.bandwidth * c.durationSec / 8))}`);
        }
        if (c.durationSec > 0) {
          const total: number = Math.round(c.durationSec);
          const mm: number = Math.floor(total / 60);
          const ss: number = total % 60;
          parts.push(`时长 ${mm}:${ss < 10 ? '0' : ''}${ss}`);
        }
        if (c.bandwidth > 0) {
          parts.push(`${Math.round(c.bandwidth / 1000)} Kbps`);
        }
        option.subLabel = parts.join(' · ');
        option.groupKey = c.isAudio ? 'audio' : 'video';
        options.push(option);
      }
    }
    const title: string = result.title.length > 0 ? result.title : '选择画质';
    this.openQualityDialog(title, options, (indices: number[]) => {
      const picked: PageMediaCandidate[] = [];
      for (const idx of indices) {
        if (idx >= 0 && idx < candidates.length) {
          picked.push(candidates[idx]);
        }
      }
      if (picked.length > 0) {
        this.createPageCandidateTasks(picked, result.title);
      }
    }, '', '', '', result.noteText, candidates);
  }

  /** 候选可疑判定（触发通用嗅探兜底）：无候选/未知单档/预览小图低画质 */
  private suspiciousReason(result: PageMediaResult): string {
    const candidates: PageMediaCandidate[] = result.candidates;
    if (candidates.length === 0) {
      return 'no-candidate';
    }
    let hasMedia: boolean = false;
    for (let i: number = 0; i < candidates.length; i++) {
      if (!PageMediaProbe.isNonMedia(candidates[i])) {
        hasMedia = true;
        break;
      }
    }
    if (!hasMedia) {
      return 'non-media-only';
    }
    // 单视频候选尺寸未知（清单无 RESOLUTION 且分片探测被 CDN 指纹拒绝，
    // 如 18mh）：静态结果本身可用，只补一轮隐藏 Web 读 video 尺寸回填，
    // 不走整轮通用嗅探合并，避免重复候选（2026-12-20 第五轮）。
    const videoCandidates: PageMediaCandidate[] = candidates.filter(
      (c: PageMediaCandidate): boolean =>
        !PageMediaProbe.isNonMedia(c) && !c.isAudio);
    if (videoCandidates.length === 1 && videoCandidates[0].height <= 0) {
      return 'unknown-height';
    }
    if (candidates.length === 1) {
      const c: PageMediaCandidate = candidates[0];
      if (!c.isHls && !c.isDash && !c.isAudio && c.height <= 0 && c.estimatedBytes <= 0) {
        return 'unknown-single';
      }
      if (c.height > 0 && c.height < 360) {
        return 'preview-low';
      }
      if (c.estimatedBytes > 0 && c.estimatedBytes < 512 * 1024 && !c.isAudio) {
        return 'preview-small';
      }
    }
    return '';
  }

  /**
   * 尺寸未知补探：隐藏 Web（浏览器内核同 profile）载页读 video 元素
   * videoWidth/videoHeight 回填单视频候选。CDN 拒系统栈/uTLS/aria2
   * 指纹时浏览器内核仍可过（2026-12-20 18mh 五轮实证）。
   * 超时封顶 12 秒，失败保留未知画质不阻塞下载；不合并嗅探候选。
   */
  private async fillUnknownHeightFromWeb(url: string,
    result: PageMediaResult,
    preStarted: Promise<GenericPageSniffResult> | null = null,
    preStartedOwner: number = 0): Promise<void> {
    const videoCandidates: PageMediaCandidate[] = result.candidates.filter(
      (c: PageMediaCandidate): boolean =>
        !PageMediaProbe.isNonMedia(c) && !c.isAudio);
    if (videoCandidates.length !== 1 || videoCandidates[0].height > 0) {
      return;
    }
    logInfo('[r688] web-size-probe start timeoutMs=12000');
    try {
      let sniff: GenericPageSniffResult;
      if (preStarted !== null) {
        // 投机嗅探预算20s，本分支仍按原12s封顶等待
        let timerId: number = -1;
        const capped: Promise<GenericPageSniffResult | null> =
          new Promise<GenericPageSniffResult | null>(
            (resolve: (value: GenericPageSniffResult | null) => void) => {
              timerId = setTimeout(() => {
                resolve(null);
              }, 12000);
            });
        const raced: GenericPageSniffResult | null =
          await Promise.race([preStarted, capped]);
        if (timerId >= 0) {
          clearTimeout(timerId);
        }
        if (raced === null) {
          GenericPageSniff.cancelCurrentSniff(preStartedOwner);
          logWarn('[r785] web-size-probe speculative capped, keep unknown');
          return;
        }
        sniff = raced;
      } else {
        sniff = await GenericPageSniff.sniff(url, 12000);
      }
      const height: number = Math.max(sniff.maxVideoHeight, sniff.videoHeight);
      if (height > 0) {
        videoCandidates[0].height = height;
        if (sniff.videoWidth > 0) {
          videoCandidates[0].width = sniff.videoWidth;
        }
        result.options = PageMediaProbe.buildOptions(result.candidates);
        logInfo(`[r688] web-size-probe applied width=${videoCandidates[0].width} height=${height}`);
      } else {
        logWarn('[r688] web-size-probe no-size keep unknown');
      }
    } catch (e) {
      logWarn(`[r688] web-size-probe failed keep unknown: ${(e as Error).message}`);
    }
  }

  /** 通用嗅探兜底：隐藏 Web 载页收集媒体，再组候选弹画质确认 */
  private async tryGenericSniff(url: string, generation: number,
    first: PageMediaResult | null = null, timeoutMs: number = 20000,
    preStarted: Promise<GenericPageSniffResult> | null = null,
    preStartedOwner: number = 0): Promise<boolean> {
    promptAction.showToast({ message: '正在通用嗅探页面媒体…' });
    try {
      let sniff: GenericPageSniffResult;
      if (preStarted !== null) {
        // r785 P2：投机并行已启动的嗅探按本分支预算封顶等待，
        // 超时取消投机嗅探、按无结果走原兜底（不拖满其20s预算）
        let timerId: number = -1;
        const capped: Promise<GenericPageSniffResult | null> =
          new Promise<GenericPageSniffResult | null>(
            (resolve: (value: GenericPageSniffResult | null) => void) => {
              timerId = setTimeout(() => {
                resolve(null);
              }, timeoutMs);
            });
        const raced: GenericPageSniffResult | null =
          await Promise.race([preStarted, capped]);
        if (timerId >= 0) {
          clearTimeout(timerId);
        }
        if (raced === null) {
          GenericPageSniff.cancelCurrentSniff(preStartedOwner);
          logWarn('[r785] speculative sniff wait capped, cancelled');
          return false;
        }
        sniff = raced;
      } else {
        sniff = await GenericPageSniff.sniff(url, timeoutMs);
      }
      this.lastSniffChallengePending = sniff.challengePending;
      if (generation !== this.qualityGeneration || !this.showEditor) {
        return false;
      }
      logInfo(`[r681] generic-sniff captured=${sniff.urls.length}`);
      if (sniff.urls.length === 0) {
        logWarn('[r681] generic-sniff empty');
        return false;
      }
      const hinted: PageMediaCandidate[] = [];
      for (const pc of sniff.playbackCandidates) {
        const item: PageMediaCandidate = new PageMediaCandidate();
        item.url = pc.url;
        item.width = pc.width;
        item.height = pc.height;
        item.bandwidth = pc.bandwidth;
        hinted.push(item);
      }
      const sniffedResult: PageMediaResult =
        await PageMediaProbe.fetchCandidatesFromSniffedUrls(
          url, sniff.urls, sniff.title, sniff.videoWidth, sniff.maxVideoHeight, hinted);
      const merged: PageMediaResult = PageMediaProbe.mergeResults(first, sniffedResult);
      // r817：只有头像/垃圾图不算成功（验证后播放器未唤醒曾弹一堆头像），
      // 剔除后为空走兜底弹窗引导浏览器验证/抓取
      merged.candidates = merged.candidates.filter(
        (c: PageMediaCandidate): boolean =>
          !(PageMediaProbe.kindOf(c) === 'image' &&
            PageMediaProbe.isJunkImageUrl(c.url)));
      merged.options = PageMediaProbe.buildOptions(merged.candidates);
      const result: PageMediaResult = merged;
      if (generation !== this.qualityGeneration || !this.showEditor) {
        return false;
      }
      if (result.candidates.length === 0) {
        logWarn('[r681] generic-sniff no valid candidates');
        return false;
      }
      let topHeight: number = 0;
      for (const c of result.candidates) {
        topHeight = Math.max(topHeight, c.height);
      }
      logInfo(`[r681] generic-sniff selected candidates=${result.candidates.length} topHeight=${topHeight}`);
      await this.openPageQualityOptions(result, generation);
      return true;
    } catch (e) {
      logWarn(`[r681] generic-sniff failed: ${(e as Error).message}`);
      return false;
    }
  }

  /** 解析失败兜底弹窗：不建任务，给打开浏览器/验证入口（非假按钮） */
  private openFallbackDialog(url: string): void {
    const challenge: boolean = this.lastSniffChallengePending;
    const oneDrive: boolean = this.lastOneDriveShare;
    const hint: string = oneDrive
      ? 'OneDrive 自动解析与隐藏嗅探均未成功，不会创建任务；点「打开浏览器」在网页中播放后，用底部下载图标抓取'
      : (challenge
        ? '该网站需要安全验证，自动验证未通过，不会创建任务；点「打开验证」在浏览器里完成验证并播放后，用底部下载图标抓取'
        : '未找到可下载媒体，不会创建任务；可在浏览器打开播放后用底部下载图标抓取');
    const option: QualityOption = this.makeSingleQualityOption('fallback',
      challenge ? '打开验证' : '打开浏览器', 0);
    this.openQualityDialog('选择画质', [option], (indices: number[]) => {
      if (indices.length > 0) {
        NavStore.push('BrowserLite', { url: url });
        promptAction.showToast({
          message: challenge ? '请完成验证并播放视频，然后点底部下载图标抓取'
            : '请在网页中播放视频，然后点底部下载图标抓取'
        });
      }
    }, hint, challenge ? '打开验证' : '打开浏览器', '知道了');
  }

  /**
   * 普通网页/分享页链接：OneDrive 直解 → PageMediaProbe 页面解析 →
   * 可疑结果通用嗅探兜底 → 画质确认弹窗；全失败弹兜底弹窗不建任务。
   */
  private async probePageQualityAndAdd(url: string, fileName: string): Promise<void> {
    if (this.qualityBusy) {
      return;
    }
    const generation: number = ++this.qualityGeneration;
    this.qualityBusy = true;
    this.qualityBusyGeneration = generation;
    this.lastSniffChallengePending = false;
    this.lastOneDriveShare = false;
    const hostMatch: RegExpExecArray | null = /^https?:\/\/([^/?#]+)/i.exec(url);
    const host: string = hostMatch !== null ? hostMatch[1].toLowerCase() : '';
    try {
      if (WeixinChannelsShare.isShareUrl(url)) {
        promptAction.showToast({ message: '正在解析微信视频号…' });
        const resolved: PageMediaResult | null = await WeixinChannelsShare.resolve(url,
          (): boolean => generation !== this.qualityGeneration || !this.showEditor);
        if (generation !== this.qualityGeneration || !this.showEditor) {
          return;
        }
        if (resolved !== null && resolved.candidates.length > 0) {
          this.releaseQualityBusy(generation);
          await this.openPageQualityOptions(resolved, generation);
          return;
        }
        logWarn('[r922] wxsph resolve failed, fallback dialog');
        this.releaseQualityBusy(generation);
        if (resolved !== null && resolved.noteText.length > 0) {
          promptAction.showToast({ message: resolved.noteText });
        }
        this.openFallbackDialog(url);
        return;
      }
      if (BaiduShare.isShareHost(host)) {
        promptAction.showToast({ message: '正在解析百度网盘分享链接…' });
        const resolved: PageMediaResult | null =
          await ServerParseFallback.resolveNetdiskRace(url, 'baidu',
            (): Promise<PageMediaResult | null> => BaiduShare.resolve(url,
              (): boolean => generation !== this.qualityGeneration || !this.showEditor));
        if (generation !== this.qualityGeneration || !this.showEditor) {
          return;
        }
        if (resolved !== null && resolved.candidates.length > 0) {
          this.releaseQualityBusy(generation);
          await this.openPageQualityOptions(resolved, generation);
          return;
        }
        logWarn('[r881] baidu resolve failed, fallback dialog');
        this.releaseQualityBusy(generation);
        if (resolved !== null && resolved.noteText.length > 0) {
          promptAction.showToast({ message: resolved.noteText });
        }
        this.openFallbackDialog(url);
        return;
      }
      if (QuarkShare.isShareHost(host)) {
        promptAction.showToast({ message: '正在解析夸克网盘分享链接…' });
        const resolved: PageMediaResult | null =
          await ServerParseFallback.resolveNetdiskRace(url, 'quark',
            (): Promise<PageMediaResult | null> => QuarkShare.resolve(url,
              (): boolean => generation !== this.qualityGeneration || !this.showEditor));
        if (generation !== this.qualityGeneration || !this.showEditor) {
          return;
        }
        if (resolved !== null && resolved.candidates.length > 0) {
          this.releaseQualityBusy(generation);
          await this.openPageQualityOptions(resolved, generation);
          return;
        }
        logWarn('[r880] quark resolve failed, fallback dialog');
        this.releaseQualityBusy(generation);
        if (resolved !== null && resolved.noteText.length > 0) {
          promptAction.showToast({ message: resolved.noteText });
        }
        this.openFallbackDialog(url);
        return;
      }
      if (PikPakShare.isShareHost(host)) {
        promptAction.showToast({ message: '正在解析 PikPak 分享链接…' });
        const resolved: PageMediaResult | null = await PikPakShare.resolve(url,
          (): boolean => generation !== this.qualityGeneration || !this.showEditor);
        if (generation !== this.qualityGeneration || !this.showEditor) {
          return;
        }
        if (resolved !== null && resolved.candidates.length > 0) {
          this.releaseQualityBusy(generation);
          await this.openPageQualityOptions(resolved, generation);
          return;
        }
        logWarn('[r811] pikpak resolve failed, fallback dialog');
        this.releaseQualityBusy(generation);
        this.openFallbackDialog(url);
        return;
      }
      if (OneDriveShare.isShareHost(host)) {
        this.lastOneDriveShare = true;
        promptAction.showToast({ message: '正在解析 OneDrive 分享链接…' });
        const resolved: PageMediaResult | null = await OneDriveShare.resolve(url);
        if (generation !== this.qualityGeneration || !this.showEditor) {
          return;
        }
        if (resolved !== null && resolved.candidates.length > 0) {
          this.releaseQualityBusy(generation);
          await this.openPageQualityOptions(resolved, generation);
          return;
        }
        logWarn('[r743] onedrive badger failed, fallback hidden sniff');
        promptAction.showToast({ message: '正在嗅探 OneDrive 视频…' });
        const sniffed: boolean = await this.tryGenericSniff(url, generation);
        if (!sniffed && generation === this.qualityGeneration && this.showEditor) {
          this.releaseQualityBusy(generation);
          this.openFallbackDialog(url);
        }
        return;
      }
      promptAction.showToast({ message: '正在解析页面画质…' });
      let result: PageMediaResult | null = null;
      let probeError: string = '';
      // r785 P2 条件并行竞速：静态解析 3.5 秒未回才投机启动隐藏 Web
      // 嗅探并行跑；静态结果不可疑（高清多档）直接用并取消投机嗅探，
      // 防低清抢先/宿主白占；可疑则等已启动的嗅探合并（省串行等待）。
      let speculative: Promise<GenericPageSniffResult> | null = null;
      let speculativeSettled: boolean = false;
      let speculativeOwner: number = 0;
      const cancelSpeculative = (): void => {
        if (speculative !== null && !speculativeSettled) {
          GenericPageSniff.cancelCurrentSniff(speculativeOwner);
        }
      };
      const speculativeTimer: number = setTimeout(() => {
        if (generation === this.qualityGeneration && this.showEditor &&
          speculative === null) {
          logInfo('[r785] static slow, speculative sniff start');
          speculative = GenericPageSniff.sniff(url, 20000);
          speculativeOwner = GenericPageSniff.currentSniffOwner();
          speculative.then((): void => {
            speculativeSettled = true;
          }, (): void => {
            speculativeSettled = true;
          });
        }
      }, 3500);
      try {
        result = await PageMediaProbe.fetchCandidates(url);
      } catch (e) {
        probeError = (e as Error).message;
      } finally {
        clearTimeout(speculativeTimer);
      }
      if (generation !== this.qualityGeneration || !this.showEditor) {
        cancelSpeculative();
        return;
      }
      if (result !== null && result.directMedia && result.candidates.length > 0) {
        cancelSpeculative();
        this.releaseQualityBusy(generation);
        await this.openPageQualityOptions(result, generation);
        return;
      }
      const reason: string = result !== null ? this.suspiciousReason(result) : 'probe-exception';
      if (reason === 'unknown-height' && result !== null) {
        logInfo('[r681] generic-sniff trigger=unknown-height web-size-probe');
        await this.fillUnknownHeightFromWeb(url, result, speculative, speculativeOwner);
        if (generation !== this.qualityGeneration || !this.showEditor) {
          return;
        }
        this.releaseQualityBusy(generation);
        await this.openPageQualityOptions(result, generation);
        return;
      }
      // 静态候选已有安装包/压缩包（如 GitHub Releases 资产）：候选已齐，
      // 不再等通用嗅探满 8 秒，直接出弹窗，大小后台回填
      if (reason === 'non-media-only' && result !== null &&
        result.candidates.some((c: PageMediaCandidate): boolean => {
          const k: string = PageMediaProbe.kindOf(c);
          return k === 'installer' || k === 'archive';
        })) {
        cancelSpeculative();
        logInfo('[r879] static installer/archive candidates ready, skip generic sniff');
        this.releaseQualityBusy(generation);
        await this.openPageQualityOptions(result, generation);
        return;
      }
      if (reason.length > 0) {
        logInfo(`[r681] generic-sniff trigger=${reason}`);
        const sniffed: boolean = await this.tryGenericSniff(url, generation, result,
          reason === 'non-media-only' ? 8000 : 20000, speculative, speculativeOwner);
        if (sniffed) {
          this.releaseQualityBusy(generation);
          return;
        }
        if (generation !== this.qualityGeneration || !this.showEditor) {
          return;
        }
        if (reason === 'non-media-only' && result !== null &&
          result.candidates.length > 0) {
          this.releaseQualityBusy(generation);
          await this.openPageQualityOptions(result, generation);
          return;
        }
        if (this.lastSniffChallengePending) {
          this.releaseQualityBusy(generation);
          this.openFallbackDialog(url);
          return;
        }
        if (result !== null && result.candidates.length > 0 && reason !== 'unknown-single') {
          logInfo(`[r681] generic-sniff keep original candidates=${result.candidates.length}`);
          this.releaseQualityBusy(generation);
          await this.openPageQualityOptions(result, generation);
          return;
        }
        if (reason === 'unknown-single') {
          logWarn('[r682] generic-sniff no downloadable media, discard unknown-single');
        }
        this.releaseQualityBusy(generation);
        this.openFallbackDialog(url);
        return;
      }
      cancelSpeculative();
      if (result !== null && result.candidates.length > 0) {
        this.releaseQualityBusy(generation);
        await this.openPageQualityOptions(result, generation);
        return;
      }
      this.releaseQualityBusy(generation);
      if (probeError.length > 0) {
        logWarn(`页面画质解析失败：${probeError}`);
      }
      this.openFallbackDialog(url);
    } finally {
      this.releaseQualityBusy(generation);
    }
  }

  /**
   * 直链大小+分辨率探测（8 秒竞速超时）：大小走 HttpClient.probe
   * （HEAD Content-Length，403/不支持时 Range bytes=0-0 读 Content-Range
   * 总长），分辨率走 PageMediaProbe 头/尾 Range 字节解析 MP4 tkhd/avcC
   * （见 probeDirectCandidate）。探不到回 0，弹窗按「大小待下载时确认」标。
   */
  private async probeDirectDownloadInfo(url: string): Promise<DirectProbeInfo> {
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = url;
    let timerId: number = -1;
    const timeoutPromise: Promise<boolean> = new Promise<boolean>(
      (resolve: (value: boolean) => void) => {
        timerId = setTimeout(() => {
          resolve(false);
        }, 8000);
      });
    try {
      await Promise.race([
        PageMediaProbe.probeDirectCandidate(candidate).then((): boolean => true),
        timeoutPromise]);
    } catch (e) {
      logWarn(`直链大小/分辨率探测失败: ${(e as Error).message}`);
    } finally {
      if (timerId >= 0) {
        clearTimeout(timerId);
      }
    }
    const info: DirectProbeInfo = {
      size: candidate.estimatedBytes > 0 ? candidate.estimatedBytes : 0,
      width: candidate.width > 0 ? candidate.width : 0,
      height: candidate.height > 0 ? candidate.height : 0
    };
    return info;
  }

  /** 直链确认：先探大小，弹画质确认（标大小）后才建任务；
   * presetSize/presetName 为上游 HEAD 已探到值，透传免复探 */
  private async confirmDirectDownload(url: string, fileName: string,
    presetSize: number = 0, presetName: string = ''): Promise<void> {
    if (this.qualityBusy) {
      return;
    }
    const generation: number = ++this.qualityGeneration;
    this.qualityBusy = true;
    this.qualityBusyGeneration = generation;
    try {
      // r785 P2：直链不再弹窗前阻塞探大小（旧竞速8s），先出确认弹窗，
      // 大小/分辨率后台探测回填行内；预探大小先标、回填补分辨率
      const name: string = fileName.length > 0 ? fileName
        : (presetName.length > 0 ? presetName : guessFileName(url));
      const option: QualityOption = this.makeSingleQualityOption('direct',
        name.length > 0 ? name : '下载文件', presetSize);
      const candidate: PageMediaCandidate = new PageMediaCandidate();
      candidate.url = url;
      this.releaseQualityBusy(generation);
      this.openQualityDialog('选择画质', [option], (indices: number[]) => {
        if (indices.length > 0) {
          this.createDirectTask(url,
            fileName.length > 0 ? fileName : presetName);
        }
      }, '', '', '', '', [candidate]);
    } catch (e) {
      logWarn(`直链画质确认失败: ${(e as Error).message}`);
      promptAction.showToast({ message: '获取下载信息失败，请重试' });
    } finally {
      this.releaseQualityBusy(generation);
    }
  }

  /** 直链/FTP 建任务（确认后调用；FTP 不走画质探测） */
  private async createDirectTask(url: string, fileName: string): Promise<void> {
    try {
      const isHls: boolean = this.editorMode === 'm3u8';
      const task: DownloadTaskInfo = await this.engine.addTask(url,
        fileName.length > 0 ? fileName : undefined, undefined, undefined, undefined,
        undefined, isHls ? true : undefined, undefined,
        getContext(this) as common.UIAbilityContext);
      promptAction.showToast({ message: '已开始下载' });
      this.switchToDownloading(); // r851 源头对齐分段
      this.engine.startTask(task.id).catch((e: Error) => {
        logWarn(`下载失败: ${e.message}`);
      });
    } catch (e) {
      logWarn(`新建下载失败: ${(e as Error).message}`);
      promptAction.showToast({ message: `新建下载失败: ${(e as Error).message}` });
    }
  }


  // ---------------- r312：分享解析（抖音 / 小红书 / YouTube） ----------------

  /** 打开分享解析输入弹窗；解析成功后弹窗自关，onDismiss 里接棒打开结果弹窗。
   * r491：presetText 给外部分享分流预填分享原文（弹窗以它为准、不再读剪贴板）
   * r512：推特恢复与其他三家一致的结果弹窗（r511 的直下分流撤销——用户：
   * 「这个窗口还是在，但是只显示画质最高的，但是我可以选择」，弹窗默认只列
   * 最高档、可展开选其它档，呈现细节在 ShareResultDialog 侧） */
  /** 解析回调共用体（独立弹窗与新建下载嵌入段同口径） */
  private async parseShareForDialog(text: string, generation: number): Promise<boolean> {
    try {
      const r: ShareParseResult = await this.parseShareInput(text);
      if (generation !== this.shareParseGeneration) {
        return false;
      }
      this.shareResult = r;
      this.shareParseOk = true;
      return true;
    } catch (e) {
      const msg: string = (e as Error).message;
      if (msg.indexOf('已录制完成并保存') >= 0) {
        logWarn(`年龄门视频已保存: ${msg}`);
      } else {
        logWarn(`分享解析失败: ${msg}`);
      }
      if (msg.length > 0) {
        promptAction.showToast({ message: msg });
      }
      return false;
    }
  }

  private openShareParse(presetText: string = '', autoParse: boolean = false): void {
    const generation: number = ++this.shareParseGeneration;
    this.shareResult = null;
    this.shareParseOk = false;
    this.sharePrefillText = presetText;
    this.shareDialogOpen = true;
    this.shareParseController?.close();
    this.shareParseController = new CustomDialogController({
      builder: ShareParseDialog({
        initialText: this.sharePrefillText,
        autoParse: autoParse,
        registerWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          this.shareSession.webExtractor = fn;
        },
        registerXhsWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          this.shareSession.xhsExtractor = fn;
        },
        registerTwWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          this.shareSession.twExtractor = fn;
        },
        registerYtWebExtractor: (_fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          // r758：YouTube 录制走根层常驻宿主，弹窗面板不注册（防覆盖宿主）
        },
        onParse: async (text: string): Promise<boolean> => {
          return await this.parseShareForDialog(text, generation);
        },
        onCancelParse: () => {
          ++this.shareParseGeneration;
          this.shareResult = null;
          this.shareParseOk = false;
          logInfo('分享解析已作废（用户取消，迟到结果丢弃）');
        },
        onDismiss: () => {
          if (this.shareParseOk) {
            this.shareParseOk = false;
            // 关净解析窗再开候选窗，防同帧关开重影叠现（shareDialogOpen
            // 保持 true 交接给候选窗，剪贴板提示不插队）
            setTimeout(() => { this.openShareResult(); }, 150);
          } else {
            this.shareDialogOpen = false;
          }
        }
      }),
      // 与新建下载同口径居中呈现：开始解析自动收键盘、弹窗位置固定
      // 不变（keyboardAvoidMode NONE 不随键盘起落位移）；贴底+NONE 会被
      // 键盘整窗盖住输入框，故不用贴底。
      alignment: DialogAlignment.Center,
      autoCancel: false,
      onWillDismiss: (action: DismissDialogAction) => { // r778：侧滑/返回=取消（清理与取消钮同体），点空白不关
        if (action.reason === DismissReason.PRESS_BACK) { ++this.shareParseGeneration; this.shareResult = null; this.shareParseOk = false; action.dismiss(); }
      },
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.shareParseController.open();
  }

  /**
   * r313：解析分流。抖音纯 HTTP 拿不到作品数据，单独走两段式——先跟跳短链拿最终
   * 分享地址，再交给解析弹窗里的隐藏 Web 提取；小红书 / YouTube 仍走 ShareParser 的
   * HTTP 解析，与 r312 一字未变。抠不到链接时不在这里报错，交给 ShareParser.parse
   * 抛原来的「没有找到链接」提示。
   * r498：小红书改两段式——短链落点已变成 rednote.com 的渲染页，纯 HTTP
   * 抠不到笔记数据：先走 HTTP 首试（xhsHttpResult，命中即收工），未命中
   * 再跟跳落点、交给隐藏 Web 渲染提取（与抖音共用弹窗里的 Web，两轨在
   * 弹窗侧各自独立）。YouTube 仍走 ShareParser 的 HTTP 解析，未动。
   * r506：推特改两段半式——syndication 先行（twitterSyndication，命中
   * 即收工）；只对 tombstone / not-found 两类 miss 转隐藏 Web 渲染兜底
   * （这类推文匿名通道不发数据、但在带登录态的浏览器里能播，真机实
   * 证），其余 miss（限流 / 无媒体 / 结构变更等）按 syndication 原文案
   * 收尾、不进 Web 轨（口径分开）。
   * r508：链路变三段——syndication 与 Web 兜底之间插入 GraphQL 会话
   * 路线（twitterGraphql，借浏览器里的 X 登录态调官方接口，敏感推文
   * 在接口层能拿完整媒体）：命中即收工、TweetUnavailable 终局报错，
   * 其余情况才继续落 Web 兜底。Web 轨本身（r507 的 gate 处理）不动。
   * r510：链路变四段——GraphQL 之前再插 fxtwitter 第三方通道
   * （twitterFxtwitter，与 + 老路同端点、免登录，用户拍板补敏感推文
   * 这一类）：命中即收工、miss 继续 GraphQL。新顺序 syndication →
   * fxtwitter → GraphQL → Web 兜底。
   */
  private async parseShareInput(text: string): Promise<ShareParseResult> {
    return await this.shareSession.parse(text);
  }

  /** 打开解析结果弹窗（候选列表，逐项下载或全部下载；点下载派发后自动关，也可点外侧/侧滑关） */
  private openShareResult(): void {
    const r: ShareParseResult | null = this.shareResult;
    if (!r) {
      this.shareDialogOpen = false;
      return;
    }
    this.shareDialogOpen = true;
    this.shareResultController?.close();
    this.shareResultController = new CustomDialogController({
      builder: ShareResultDialog({
        showCancel: true, // r781：加号流程候选保留取消钮
        result: r,
        onDownloadOne: (index: number): boolean => {
          return this.dispatchShareCandidate(index, false);
        },
        onDownloadAll: (): boolean[] => {
          return this.dispatchAllShareCandidates(r);
        },
        onDownloadSelected: (indices: number[]): boolean[] => {
          if (indices.length > 0 && indices[0] < r.candidates.length &&
            r.candidates[indices[0]].recordQuality > 0) {
            const flags: boolean[] = r.candidates.map((): boolean => false);
            flags[indices[0]] = this.dispatchShareCandidate(indices[0], false);
            return flags;
          }
          return ShareCandidateDispatcher.dispatchAllShareCandidates(r,
            getContext(this) as common.UIAbilityContext, indices);
        },
        onDismiss: () => {
          this.shareDialogOpen = false;
        }
      }),
      alignment: DialogAlignment.Center,
      autoCancel: false, // r781：加号流程保留取消钮，点空白不关
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } },
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      // 候选弹窗位置固定：不随键盘起落位移
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.shareResultController.open();
  }

  /** r751：同步派发单个候选（建任务走 ShareCandidateDispatcher 后台并发，
   * 弹窗据返回值立即关窗；三态汇总 toast 由派发器弹） */
  private dispatchShareCandidate(index: number, quiet: boolean): boolean {
    const r: ShareParseResult | null = this.shareResult;
    if (!r || index < 0 || index >= r.candidates.length) {
      return false;
    }
    // r759：录制选档候选——用户选了分辨率才建录制任务开录，锁档按所选
    const cand = r.candidates[index];
    if (cand.recordQuality > 0) {
      const extractor = this.shareSession.ytExtractor;
      if (extractor === null || cand.recordWatchUrl.length === 0) {
        promptAction.showToast({ message: '录制不可用，请重试' });
        return false;
      }
      if (!ShareParser.youtubeLoginPresent()) {
        logLoginHint(LOGIN_HINT_YOUTUBE_AGE);
        promptAction.showToast({ message: LOGIN_HINT_YOUTUBE_AGE });
        return false;
      }
      if (this.ytRecordStarting) {
        promptAction.showToast({ message: '录制已在进行中' });
        return true;
      }
      this.ytRecordStarting = true;
      logInfo(`ShareParse youtube 用户选档录制 quality=${cand.recordQuality}p label=${cand.label}`);
      extractor(cand.recordWatchUrl, cand.recordQuality, cand.sizeBytes).then(() => {
        this.ytRecordStarting = false;
        promptAction.showToast({ message: '录制完成' });
      }).catch((e: Error) => {
        this.ytRecordStarting = false;
        const msg: string = e.message;
        if (msg.length > 0) { promptAction.showToast({ message: msg }); }
      });
      return true;
    }
    ShareCandidateDispatcher.dispatchAllShareCandidates(r,
      getContext(this) as common.UIAbilityContext, [index]);
    return true;
  }

  /** r751：「全部下载」默认派发下标（推特分组只取最高档，口径在派发器） */
  private shareDownloadAllIndices(r: ShareParseResult): number[] {
    return ShareCandidateDispatcher.shareDownloadAllIndices(r);
  }

  /** r751：同步派发全部默认候选（快照去重+三态汇总在派发器） */
  private dispatchAllShareCandidates(r: ShareParseResult): boolean[] {
    // r759：录制选档「全部下载」只录最高档（默认选中档）
    if (r.candidates.length > 0 && r.candidates[0].recordQuality > 0) {
      const flags: boolean[] = r.candidates.map((): boolean => false);
      flags[0] = this.dispatchShareCandidate(0, false);
      return flags;
    }
    return ShareCandidateDispatcher.dispatchAllShareCandidates(r,
      getContext(this) as common.UIAbilityContext);
  }

  // ---------------- 退出 ----------------

  private async exitApp(stopDownload: boolean): Promise<void> {
    this.showExit = false;
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    if (stopDownload) {
      // 593修复(2842/2846)：逐个暂停、单个失败不中断；terminateSelf 回调错误要提示
      for (const t of this.engine.getAllTasks()) {
        if (t.status === TaskStatus.DOWNLOADING || t.status === TaskStatus.QUEUED) {
          try {
            await this.engine.pauseTask(t.id);
          } catch (e) {
            logWarn(`暂停任务失败: ${(e as Error).message}`);
          }
        }
      }
      try {
        context.terminateSelf((err) => {
          if (err) {
            promptAction.showToast({ message: `退出失败: ${err.message}` });
          }
        });
      } catch (e) {
        promptAction.showToast({ message: `退出失败: ${(e as Error).message}` });
      }
    } else {
      this.engine.refreshBackgroundState();
      try {
        const win: window.Window = await window.getLastWindow(context);
        win.minimize((err) => {
          if (err) {
            logWarn(`退到后台失败: ${err.message}`);
            promptAction.showToast({ message: '退到后台失败，请按 Home 键' });
          }
        });
      } catch (e) {
        logWarn(`退到后台失败: ${(e as Error).message}`);
        promptAction.showToast({ message: '退到后台失败，请按 Home 键' });
      }
    }
  }

  /** r270：长按菜单定位用——各任务卡片的屏幕位置（onAreaChange 实测，key 为任务 id） */
  private taskItemAreas: Map<string, ItemArea> = new Map();

  /** r270：Area 里的坐标/尺寸（Length）转 vp 数字 */
  private areaNum(v: Length | undefined): number {
    return typeof v === 'number' ? v : 0;
  }

  /** r270：长按菜单的条目数（算弹窗高度用）：已完成且文件存在 6 项，已完成但文件没了 3 项，其余状态 4 项。
   * r491：下载中 +限速 = 5；已暂停/排队/失败 +限速 +定时 = 6；已取消维持 4（原估算） */
  private taskMenuItemCount(task: DownloadTaskInfo): number {
    if (task.status === TaskStatus.COMPLETED) {
      return this.canShareTask(task) ? 6 : 3;
    }
    // Phase 4：下载中/暂停/排队/失败 +极速优先 +添加备用源 = 各 +2
    if (task.status === TaskStatus.DOWNLOADING) {
      return 7;
    }
    if (task.status === TaskStatus.PAUSED || task.status === TaskStatus.QUEUED ||
      task.status === TaskStatus.FAILED) {
      return 8;
    }
    return 3;
  }

  /** r270：长按菜单的估算高度（vp）：每项 48 + 分隔线 + 上下内边距 16（r292：文件名头已删，原 +28 去掉） */
  private taskMenuHeight(task: DownloadTaskInfo): number {
    const n: number = this.taskMenuItemCount(task);
    return n * 48 + (n - 1) * 1 + 16;
  }

  /** r270：菜单弹出位置——左对齐卡片左缘、贴卡片下方；下方放不下改贴卡片上方；钳住不超屏 */
  /** 菜单可用窗口尺寸（优先实测根栈宽高，分屏/外接屏不按默认屏钳制） */
  private taskMenuWindowSize(): number[] {
    if (this.fabStackWidthMeasured && this.fabStackWidth > 0 && this.fabStackHeight > 0) {
      return [this.fabStackWidth, this.fabStackHeight];
    }
    try {
      const disp = display.getDefaultDisplaySync();
      if (disp.densityPixels > 0) {
        return [disp.width / disp.densityPixels, disp.height / disp.densityPixels];
      }
    } catch (e) {
      // 取不到用默认值
    }
    return [366, 1000];
  }

  private taskMenuMaxHeight(): number {
    const size: number[] = this.taskMenuWindowSize();
    return Math.max(200, size[1] - this.topInsetVp - 16);
  }

  /** 取走菜单任务快照并关菜单（593修复 3067/2937：先快照后关，onDismiss 清空不影响动作） */
  private takeTaskMenuTask(): DownloadTaskInfo | null {
    const task: DownloadTaskInfo | null = this.menuTask;
    this.taskMenuGeneration++;
    this.menuController?.close();
    return task;
  }

  private menuOffsetFor(area: ItemArea, menuH: number, MENU_W: number): MenuOffset { // r781：宽按文字自适应
    const GAP: number = 8;
    const winSize: number[] = this.taskMenuWindowSize();
    const sw: number = winSize[0];
    const sh: number = winSize[1];
    let dx: number = area.x;
    if (dx + MENU_W > sw - 8) {
      dx = sw - MENU_W - 8;
    }
    if (dx < 8) {
      dx = 8;
    }
    // r277：customStyle:false 时弹窗显示区排除顶部安全区，offset 原点比卡片的
    // 窗口坐标少 topInsetVp；锚点 y 与屏高先一起换算到弹窗坐标系再算，下贴/上翻
    // 的判断与最终 offset 用同一套坐标（判断结果与换算前等价）。
    const anchorY: number = area.y - this.topInsetVp;
    const limitH: number = sh - this.topInsetVp;
    let dy: number = anchorY + area.h + GAP;
    if (dy + menuH > limitH - 8) {
      dy = anchorY - menuH - GAP;
    }
    if (dy < 8) {
      dy = 8;
    }
    if (dy + menuH > limitH - 8) {
      dy = Math.max(8, limitH - menuH - 8);
    }
    return { dx: dx, dy: dy };
  }

  // ---------------- 菜单与底弹窗 ----------------

  /** r781：任务长按菜单可见项文案（与 taskMenuContent 条件同口径，供自适应宽） */
  private taskMenuLabels(task: DownloadTaskInfo): string[] {
    const labels: string[] = ['多选', '详细信息', '删除任务'];
    if (task.status === TaskStatus.COMPLETED && this.canShareTask(task)) {
      labels.push('分享', '另存为', '浏览位置');
    } else if (task.status === TaskStatus.DOWNLOADING) {
      labels.push('暂停下载');
    } else if (task.status === TaskStatus.PAUSED || task.status === TaskStatus.QUEUED) {
      labels.push('继续下载');
    } else if (task.status === TaskStatus.FAILED) {
      labels.push('重试');
    }
    if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.PAUSED ||
      task.status === TaskStatus.QUEUED || task.status === TaskStatus.FAILED) {
      labels.push(task.speedLimitKBps > 0 ? `限速（${task.speedLimitKBps} KB/s）` : '限速');
      labels.push(task.priority === 1 ? '取消极速优先' : '设为极速优先');
      labels.push('添加备用源');
    }
    if (task.status === TaskStatus.PAUSED || task.status === TaskStatus.QUEUED ||
      task.status === TaskStatus.FAILED) {
      labels.push(task.scheduledAt > Date.now() ?
        `取消定时（${formatScheduleTime(task.scheduledAt)}）` : '定时开始');
    }
    return labels;
  }

  /** 任务卡片长按菜单（磨砂玻璃弹窗，r270：位置改为贴卡片下方、左对齐，照奇妙下载；拿不到卡片位置时退回居中） */
  private openTaskMenu(task: DownloadTaskInfo): void {
    const generation: number = ++this.taskMenuGeneration;
    this.menuController?.close();
    this.menuTask = task;
    const area: ItemArea | undefined = this.taskItemAreas.get(task.id);
    const alignment: DialogAlignment = area ? DialogAlignment.TopStart : DialogAlignment.Center;
    const menuW: number = calcMenuWidth(this.taskMenuLabels(task), false); // r781
    const off: MenuOffset = area ? this.menuOffsetFor(area, 320, menuW) : { dx: 0, dy: 0 };
    const offset: Offset = { dx: off.dx, dy: off.dy };
    this.menuController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false, // r778：纯菜单/单选/信息窗无取消钮，点空白/返回/侧滑关闭
        alignStart: true,
        contentBuilder: () => {
          this.taskMenuContent();
        },
        onDismiss: () => {
          if (generation === this.taskMenuGeneration) {
            this.menuTask = null;
          }
        }
      }),
      alignment: alignment,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      offset: offset,
      autoCancel: true, // r778：点空白关闭
      // r278：显式给窗口宽 240（= 内容卡宽）。SDK 文档：customStyle:false 且未设
      // 宽高时窗口宽按栅格自适应（约 334），卡片右边会挂一块空玻璃；设了宽按宽渲染。
      width: menuW, // r781：按文字自适应宽
      // r277：customStyle 必须为 false，系统背板（沉浸光感）才会渲染；r275 改
      // true 后菜单全透明。位置靠 alignStart + menuOffsetFor 的 topInsetVp 补偿。
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.menuController.open();
  }

  /** r491：长按菜单「限速」——输入弹窗（与详情页共用 SpeedLimitDialog） */
  private openSpeedLimitDialog(task: DownloadTaskInfo): void {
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
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.speedLimitController.open();
  }

  /** Phase 4：长按菜单「添加备用源」——输入弹窗，校验/落库走引擎 addMirrorUrl */
  private openMirrorDialog(task: DownloadTaskInfo): void {
    this.mirrorController?.close();
    const controllerRef: MirrorControllerRef = new MirrorControllerRef();
    this.mirrorController = new CustomDialogController({
      builder: MirrorUrlDialog({
        mirrorCount: DownloadEngine.parseMirrorUrls(task).length,
        onConfirm: (url: string) => {
          this.engine.addMirrorUrl(task.id, url).then((err: string) => {
            if (err.length > 0) {
              promptAction.showToast({ message: err });
            } else {
              if (this.mirrorController === controllerRef.current) {
                this.mirrorController?.close();
              }
              promptAction.showToast({ message: '备用源已添加，下次下载走多镜像' });
            }
          }).catch((e: Error) => {
            logWarn(`添加备用源失败: ${e.message}`);
          });
        },
        onDismiss: () => {
        }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    controllerRef.current = this.mirrorController;
    this.mirrorController.open();
  }

  /** r491：长按菜单「定时开始」——系统日期时间选择器（showTime 带时间），
   * 选定且在未来才落库；过去时间直接提示重选 */
  private openSchedulePicker(task: DownloadTaskInfo): void {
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

  @Builder
  private taskMenuContent() {
    if (this.menuTask) {
    Column({ space: 0 }) {
      Button('多选').width('100%').height(42).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
          const t: DownloadTaskInfo | null = this.takeTaskMenuTask();
          this.multiSelect = true;
          if (t && !this.selectedTaskIds.includes(t.id)) {
            this.selectedTaskIds = [...this.selectedTaskIds, t.id];
          }
        })
            if (this.menuTask!.status === TaskStatus.COMPLETED && this.canShareTask(this.menuTask!)) {
        // 已完成且文件存在：奇妙下载同款 6 项（多选 / 分享 / 另存为 / 浏览位置 / 详细信息 / 删除任务）
        Button('分享').width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo | null = this.takeTaskMenuTask();
            if (t) {
              this.shareTask(t);
            }
          })
                Button('另存为').width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo | null = this.takeTaskMenuTask();
            if (t) {
              this.saveAsTask(t);
            }
          })
                Button('浏览位置').width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo | null = this.takeTaskMenuTask();
            if (t) {
              this.browseTaskLocation(t);
            }
          })
              } else if (this.menuTask!.status === TaskStatus.DOWNLOADING) {
        Button('暂停下载').width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo | null = this.takeTaskMenuTask();
            if (t) {
              this.togglePause(t);
            }
          })
              } else if (this.menuTask!.status === TaskStatus.PAUSED || this.menuTask!.status === TaskStatus.QUEUED) {
        Button('继续下载').width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo | null = this.takeTaskMenuTask();
            if (t) {
              this.togglePause(t);
            }
          })
              } else if (this.menuTask!.status === TaskStatus.FAILED) {
        Button('重试').width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo | null = this.takeTaskMenuTask();
            if (t) {
              this.togglePause(t);
            }
          })
              }
      if (this.menuTask!.status === TaskStatus.DOWNLOADING || this.menuTask!.status === TaskStatus.PAUSED ||
        this.menuTask!.status === TaskStatus.QUEUED || this.menuTask!.status === TaskStatus.FAILED) {
        Button(this.menuTask!.speedLimitKBps > 0 ? `限速（${this.menuTask!.speedLimitKBps} KB/s）` : '限速')
          .width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo = this.menuTask!;
            this.menuController?.close();
            this.openSpeedLimitDialog(t);
          })
              }
      if (this.menuTask!.status === TaskStatus.DOWNLOADING || this.menuTask!.status === TaskStatus.PAUSED ||
        this.menuTask!.status === TaskStatus.QUEUED || this.menuTask!.status === TaskStatus.FAILED) {
        // Phase 4：极速优先开关 + 添加备用源（真生效：配额/多镜像，见引擎）
        Button(this.menuTask!.priority === 1 ? '取消极速优先' : '设为极速优先')
          .width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo = this.menuTask!;
            const next: number = t.priority === 1 ? 0 : 1;
            this.menuController?.close();
            this.engine.setTaskPriority(t.id, next).then(() => {
              promptAction.showToast({ message: next === 1 ? '已设为极速优先' : '已取消极速优先' });
            }).catch((e: Error) => {
              logWarn(`设置极速优先失败: ${e.message}`);
            });
          })
                Button('添加备用源').width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            const t: DownloadTaskInfo = this.menuTask!;
            this.menuController?.close();
            this.openMirrorDialog(t);
          })
              }
      if (this.menuTask!.status === TaskStatus.PAUSED || this.menuTask!.status === TaskStatus.QUEUED ||
        this.menuTask!.status === TaskStatus.FAILED) {
        if (this.menuTask!.scheduledAt > Date.now()) {
          Button(`取消定时（${formatScheduleTime(this.menuTask!.scheduledAt)}）`)
            .width('100%').height(42).fontSize(16).fontColor(Theme.text())
            .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
              const t: DownloadTaskInfo = this.menuTask!;
              this.menuController?.close();
              this.engine.clearTaskSchedule(t.id).then(() => {
                promptAction.showToast({ message: '已取消定时' });
              }).catch((e: Error) => {
                logWarn(`取消定时失败: ${e.message}`);
              });
            })
                  } else {
          Button('定时开始').width('100%').height(42).fontSize(16).fontColor(Theme.text())
            .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
              const t: DownloadTaskInfo = this.menuTask!;
              this.menuController?.close();
              this.openSchedulePicker(t);
            })
                  }
      }
      Button('详细信息').width('100%').height(42).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
          const t: DownloadTaskInfo | null = this.takeTaskMenuTask();
          if (t) {
            NavStore.push('TaskDetails', { taskId: t.id });
          }
        })
            Button('删除任务').width('100%').height(42).fontSize(16).fontColor(Color.Red)
        .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
          this.menuController?.close();
          this.openDeleteConfirm(this.menuTask!);
        })
    }.padding({ top: 6, bottom: 6 }).width('100%').constraintSize({ maxHeight: this.taskMenuMaxHeight() })
    }
  }

  /** 首页右上角 ⋮ 菜单：只有真实功能的项（清空已完成无任务时置灰） */
  private openMoreMenu(): void {
    this.moreController?.close();
    this.moreController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false, // r778：纯菜单/单选/信息窗无取消钮，点空白/返回/侧滑关闭
        contentBuilder: () => {
          this.moreMenuContent();
        },
        onDismiss: () => {
        }
      }),
      alignment: DialogAlignment.TopEnd, // r780：右上角按钮下方右对齐
      offset: { dx: -16, dy: 56 },
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      autoCancel: true, // r778：点空白关闭
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 16,
      width: calcMenuWidth(['清空已完成', '打开日志', '关于', '退出应用'], false), // r781
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.moreController.open();
  }

  @Builder
  private clearCompletedMenuButton(hasCompleted: boolean) {
    Button('清空已完成').width('100%').height(42).borderRadius(0).fontSize(16).backgroundColor(Color.Transparent).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' })
      .fontColor(hasCompleted ? Theme.text() : Theme.muted())
      .enabled(hasCompleted)
      .opacity(hasCompleted ? 1 : 0.5)
      .onClick(() => {
        this.moreController?.close();
        this.clearCompleted();
      })
  }

  @Builder
  private moreMenuContent() {
    Column({ space: 0 }) {
      this.clearCompletedMenuButton(this.completedCount() > 0)
      Button('打开日志').width('100%').height(42).borderRadius(0).fontSize(16).backgroundColor(Color.Transparent).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).fontColor(Theme.text())
        .onClick(() => {
          this.moreController?.close();
          NavStore.push('Logs');
        })
      Button('关于').width('100%').height(42).borderRadius(0).fontSize(16).backgroundColor(Color.Transparent).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).fontColor(Theme.text())
        .onClick(() => {
          this.moreController?.close();
          NavStore.push('About');
        })
      Button('退出应用').width('100%').height(42).borderRadius(0).fontSize(16).backgroundColor(Color.Transparent).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).fontColor(Theme.text())
        .onClick(() => {
          this.moreController?.close();
          this.showExit = true;
        })
    }.padding({ top: 6, bottom: 6 }).width('100%')
  }

  /** + 号底部“选择下载方式”：只放真正能用的四项（URL链接、M3U8链接、分享解析、FTP下载） */
  private openAddSheet(): void {
    this.addSheetController?.close();
    this.addSheetController = new CustomDialogController({
      builder: GlassDialog({
        contentBuilder: () => {
          this.addSheetContent();
        },
        // r772：选择下载方式例外——不用取消按钮，点空白关闭
        showCancel: false
      }),
      // 选择下载方式靠下呈现（贴底底表：92% 宽上抬 16vp 悬浮卡），
      // 其余窗口保持居中；切换目标弹窗先关净延迟开，无重影跳变
      alignment: DialogAlignment.Bottom,
      offset: { dx: 0, dy: -16 },
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      // r772：例外于只能点取消——点空白/返回关闭
      autoCancel: true,
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.addSheetController.open();
  }

  @Builder
  private addSheetContent() {
    Column({ space: 8 }) {
      Text('选择下载方式').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
        .margin({ bottom: 4 })
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.link')).fontSize(20).fontColor([Theme.text()])
        Text('URL链接').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([Theme.muted()])
      }.padding(16).width('100%')
      .backgroundColor(Theme.dialogBtnBg()).borderRadius(16) // r825 选择下载方式行半透明白，同弹窗按钮
      .onClick(() => {
        this.addSheetController?.close();
        // 先关净底表再开目标弹窗：同帧关开材质重绘叠现重影，延迟一帧收尾
        setTimeout(() => { this.openEditor('url'); }, 150);
      })
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.list_bullet')).fontSize(20).fontColor([Theme.text()])
        Text('M3U8链接').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([Theme.muted()])
      }.padding(16).width('100%')
      .backgroundColor(Theme.dialogBtnBg()).borderRadius(16) // r825 选择下载方式行半透明白，同弹窗按钮
      .onClick(() => {
        this.addSheetController?.close();
        // 先关净底表再开目标弹窗：同帧关开材质重绘叠现重影，延迟一帧收尾
        setTimeout(() => { this.openEditor('m3u8'); }, 150);
      })
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.play_circle')).fontSize(20).fontColor([Theme.text()])
        Text('抖音/小红书/YouTube/推特/B站/斗鱼/虎牙直播').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([Theme.muted()])
      }.padding(16).width('100%')
      .backgroundColor(Theme.dialogBtnBg()).borderRadius(16) // r825 选择下载方式行半透明白，同弹窗按钮
      .onClick(() => {
        this.addSheetController?.close();
        setTimeout(() => { this.openShareParse(); }, 150);
      })
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.square_and_arrow_down')).fontSize(20).fontColor([Theme.text()])
        Text('FTP下载').fontSize(16).fontColor(Theme.text()).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([Theme.muted()])
      }.padding(16).width('100%')
      .backgroundColor(Theme.dialogBtnBg()).borderRadius(16) // r825 选择下载方式行半透明白，同弹窗按钮
      .onClick(() => {
        this.addSheetController?.close();
        // 先关净底表再开目标弹窗：同帧关开材质重绘叠现重影，延迟一帧收尾
        setTimeout(() => { this.openEditor('ftp'); }, 150);
      })
    }.padding(16).width('100%')
  }

  // ---------------- 渲染 ----------------

  /** r268：左滑分享按钮只在已完成且文件存在时出现（其余任务不显示绿按钮） */
  private canShareTask(task: DownloadTaskInfo): boolean {
    if (task.status !== TaskStatus.COMPLETED || task.filePath.length === 0) {
      return false;
    }
    try {
      return fs.accessSync(task.filePath);
    } catch (e) {
      return false;
    }
  }

  /** r282：左滑分享（绿）：ShareKit 系统分享面板（原手拼 sendData Want 已换掉），分享已下载完成的文件 */
  private async shareTask(task: DownloadTaskInfo): Promise<void> {
    if (!this.canShareTask(task)) {
      promptAction.showToast({ message: '文件不存在，无法分享' });
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    try {
      const data: systemShare.SharedData = new systemShare.SharedData({
        utd: MediaHelper.shareUtdOfFileName(task.fileName),
        label: MediaHelper.shareLabelOfFileName(task.fileName),
        uri: MediaHelper.toShareUri(task.filePath),
        title: task.fileName
      });
      const controller: systemShare.ShareController = new systemShare.ShareController(data);
      await controller.show(ctx, {});
    } catch (e) {
      promptAction.showToast({ message: '分享失败' });
    }
  }

  /** r270：长按菜单“另存为”——复用文件页的保存选择器，把已下载的文件另存到用户选的位置 */
  private async saveAsTask(task: DownloadTaskInfo): Promise<void> {
    if (!this.canShareTask(task)) {
      promptAction.showToast({ message: '文件不存在，无法另存' });
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const savedUri: string = await MediaHelper.exportViaSavePicker(ctx, task.filePath, task.fileName);
    promptAction.showToast({ message: savedUri.length > 0 ? '已另存' : '另存未完成' });
  }

  /**
   * r270：长按菜单“浏览位置”——在系统文件管理器里打开文件所在的文件夹。
   * 做法（华为社区《鸿蒙 Next PC 文件适配最佳实践》2.1.2 节“通过 startAbility 方法拉起指定目录”）：
   * startAbility 拉起系统文件管理器（com.huawei.hmos.filemanager / MainAbility），
   * parameters.fileUri 传文件夹的文档 URI（file://docs/... 形式）。
   * 文件本身在公共目录就直接用它的父文件夹；只在沙箱里时，先找已有的公共副本，
   * 没有就静默导出一份到公共目录（与“打开”文件的逻辑一致），再打开那个文件夹。
   */
  private async browseTaskLocation(task: DownloadTaskInfo): Promise<void> {
    if (!this.canShareTask(task)) {
      promptAction.showToast({ message: '文件不存在，无法打开所在位置' });
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    let publicPath: string = '';
    if (task.filePath.startsWith('/storage/')) {
      publicPath = task.filePath;
    } else {
      const existing: string = await MediaHelper.findPublicCopy(ctx, task.fileName);
      if (existing.length > 0 && MediaHelper.isPublicCopyComplete(existing, task.filePath)) {
        publicPath = existing;
      } else {
        // 593修复(3380)：沙箱文件复制到公共目录前明确确认，不静默扩大可见范围
        // r824：改真材质确认窗（系统 showDialog 实底无沉浸光感）；确认先回调置标记，关窗 onDismiss 再结算
        const confirmed: boolean = await new Promise<boolean>((resolve: (v: boolean) => void) => {
          let picked: boolean = false;
          let settled: boolean = false;
          const settle = (): void => {
            if (!settled) {
              settled = true;
              resolve(picked);
            }
          };
          this.browseConfirmController?.close();
          this.browseConfirmController = new CustomDialogController({
            builder: GlassConfirmDialog({
              title: '浏览文件位置',
              message: '该文件保存在应用沙箱中。继续操作将复制一份文件到公共下载目录，并打开所在文件夹。是否继续？',
              cancelText: '取消',
              confirmText: '复制并打开',
              confirmColor: '#007DFF',
              onConfirm: () => {
                picked = true;
              },
              onDismiss: () => {
                settle();
              }
            }),
            alignment: DialogAlignment.Center,
            keyboardAvoidMode: KeyboardAvoidMode.NONE,
            openAnimation: { duration: 0 },
            closeAnimation: { duration: 0 },
            autoCancel: true,
            onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } },
            customStyle: false,
            backgroundColor: Color.Transparent,
            cornerRadius: 24,
            width: '92%',
            maskColor: 'rgba(0, 0, 0, 0.22)',
            backgroundBlurStyle: Theme.dialogBlurStyle(),
            systemMaterial: Theme.materialOrFallback()
          });
          this.browseConfirmController.open();
        });
        if (!confirmed) {
          return;
        }
        const res = await MediaHelper.exportToPublicDir(ctx, task.filePath, task.fileName);
        publicPath = res.path;
        if (publicPath.length > 0) {
          await this.engine.recordTaskArtifact(task.id, publicPath, 'primary').catch((e: Error) => {
            // r782 P0：登记失败打日志（不阻塞打开位置，但不再无感知）
            logWarn(`产物登记失败 ${task.fileName}: ${e.message}`);
          });
        }
      }
    }
    if (publicPath.length === 0) {
      promptAction.showToast({ message: '无法打开所在位置' });
      return;
    }
    // r894：与文件页文件夹钮同口径——fileUri 传文件本身的文档 URI，
    // 系统文件管理器打开 Download/OneDM 并定位该文件
    const folderUri: string = MediaHelper.toDocumentUri(publicPath);
    try {
      await ctx.startAbility({
        bundleName: 'com.huawei.hmos.filemanager',
        abilityName: 'MainAbility',
        parameters: { 'fileUri': folderUri }
      });
    } catch (e) {
      promptAction.showToast({ message: '无法打开所在位置' });
    }
  }

  /** r268：左滑详情（蓝）与菜单“详细信息”同一入口；点卡片 r294 起已完成且文件在先直开文件、其余也落到这里 */
  private openTaskDetails(task: DownloadTaskInfo): void {
    NavStore.push('TaskDetails', { taskId: task.id });
  }

  /**
   * r294：点卡片分流（普通模式；多选在 onClick 里先行处理，不进这里）：
   * 已完成且文件还在（canShareTask 同一判定：COMPLETED + filePath 非空 + accessSync 存在）
   * → 直接打开文件；其余（下载中/暂停/失败、已完成但文件没了）仍进任务详情。
   */
  private onTaskCardTap(task: DownloadTaskInfo): void {
    if (this.canShareTask(task)) {
      this.openTaskFile(task);
      return;
    }
    this.openTaskDetails(task);
  }

  /** r294：直接打开已完成任务的文件，与 FileListView.openFile 同路：先 PreviewKit 应用内预览，不可预览再走系统应用打开 */
  private async openTaskFile(task: DownloadTaskInfo): Promise<void> {
    // r295：视频改走内置播放器（长按快进/快退、横竖屏），其余文件保持原路
    if (MediaHelper.isVideoFile(task.fileName)) {
      // r296：给播放器写队列——当前显示列表里能直接打开的视频任务（canShareTask 同一
      // 判定 + 视频），按显示顺序，播放器里可上/下一个切换
      const queue: PlayerQueueItem[] = this.visibleTasks()
        .filter((t: DownloadTaskInfo) => t.status === TaskStatus.COMPLETED && MediaHelper.isVideoFile(t.fileName) && this.canShareTask(t))
        .map((t: DownloadTaskInfo): PlayerQueueItem => {
          const item: PlayerQueueItem = { filePath: t.filePath, fileName: t.fileName };
          return item;
        });
      PlayerQueue.set(queue);
      NavStore.push('VideoPlayer', { filePath: task.filePath, fileName: task.fileName });
      return;
    }
    // r344：图片改走内置查看器（与文件页同路；此前图片任务走 PreviewKit 只出通用文档页）。
    // 队列与视频同规矩——当前显示列表里能直接打开的图片任务（canShareTask 同一判定），按显示顺序
    if (MediaHelper.isImageFile(task.fileName)) {
      const imgQueue: ImageQueueItem[] = this.visibleTasks()
        .filter((t: DownloadTaskInfo) => t.status === TaskStatus.COMPLETED && MediaHelper.isImageFile(t.fileName) && this.canShareTask(t))
        .map((t: DownloadTaskInfo): ImageQueueItem => {
          const item: ImageQueueItem = { filePath: t.filePath, fileName: t.fileName };
          return item;
        });
      ImageQueue.set(imgQueue);
      NavStore.push('ImageViewer', { filePath: task.filePath, fileName: task.fileName });
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const uri: string = MediaHelper.toDocumentUri(task.filePath);
    try {
      const can: boolean = await filePreview.canPreview(ctx, uri);
      if (can) {
        await filePreview.openPreview(ctx, { title: task.fileName, uri: uri, mimeType: MediaHelper.mimeOf(task.fileName) });
        return;
      }
    } catch (e) {
      // 预览不可用，落到原来的打开方式
    }
    const ok: boolean = await MediaHelper.openPublicFile(ctx, task.filePath, task.fileName);
    if (!ok) {
      promptAction.showToast({ message: '打不开这个文件（没有能打开它的应用）' });
    }
  }

  /**
   * r346：任务卡左侧砖的符号按文件类型选（与文件页 fileIcon 同口径）：图片
   * 全类型映射见 MediaHelper.fileTileSymbol（音频 music_note_list、压缩包
   * doc_zipper_fill、安装包 install 等），与文件页/文件夹页同口径。
   */
  private taskTileIcon(task: DownloadTaskInfo): Resource {
    // 无扩展名任务按任务类型判定：HLS/DASH 为视频；音轨阶段/纯音频
    // 画质键为音频；其余再按 URL 路径扩展名兜底（见 MediaHelper）
    let hint: string = '';
    if (task.isM3u8 || task.isMpd) {
      hint = 'video';
    } else if (task.audioStage === 'audio' ||
      task.qualityKey.toLowerCase().includes('audio')) {
      hint = 'audio';
    }
    const name: string = task.fileName.length > 0 ? task.fileName : task.filePath;
    return MediaHelper.fileTileIcon(name, hint, task.url);
  }

  /** r348：左滑单钮（与文件页 swipeCircleButton 同形：圆钮、白色
   * Symbol 居中、无文字——照奇妙下载截图的圆钮形态）
   * r350：按奇妙下载截图实测改小——直径 56 → 43、字形 24 → 20
   * （钮距 space 同步 12 → 14，见 taskSwipeEndActions；右距 8 不变）
   * r352：end 行加左内边距 16（原只有右 8）——真机截图里首圆（绿）几乎贴住
   * 卡片右缘/尾随文件夹钮，用户报「靠太近了」；文件页同改（见 FileListView） */
  @Builder
  private taskSwipeCircleButton(bgColor: string, icon: Resource, onTap: () => void) {
    Column() {
      SymbolGlyph(icon).fontSize(20).fontColor([Color.White])
    }.width(43).height(43).borderRadius(21.5)
    .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
    .backgroundColor(bgColor).onClick(onTap)
  }

  /**
   * r348：任务卡左滑三钮，撤掉 r284 的 HdsListItem swipeActionOptions、回到
   * r268 的 ArkUI ListItem .swipeAction + 自定义 end builder（与文件页 r346/
   * r348 同一路）。撤换原因（真机报障「首页左滑没有、只在文件页有效」）：
   * HMS SDK 声明（@hms.hds.HdsStyle.d.ets）里 HdsListItem 的 swipeActionOptions
   * 没有任何响应式装饰器（同结构的 menuStyle / isSelected 都带 @Prop），是
   * 仅创建时消费的 init 参数；而本页在 ForEach 里现算现传、每次 build 都新建
   * 整个 options 对象（含 SymbolGlyphModifier 实例），且引擎进度/状态推送使
   * 本页高频重渲染——本应用 r287 已在真机证实 HDS 组件对「替换传入的选项
   * 对象」不保证传导到内部状态（HdsActionBar endButtons 曾因此停在旧状态，
   * 被迫改分支销毁重建）。左滑选项从无此稳定化处理，原生行始终拿不到一份
   * 活的左滑配置，手势自然露不出可用按钮；且 HDS 左滑自有 chrome 也画不出
   * 用户要的圆钮形态。回调与 r284 完全一致（分享 shareTask——仍仅
   * canShareTask 时出现、详情 openTaskDetails、删除 openDeleteConfirm 先弹
   * 确认框）；多选时挂载处传 {} 不启用（同文件页）。
   */
  @Builder
  private taskSwipeEndActions(task: DownloadTaskInfo) {
    Row({ space: 14 }) {
      if (this.canShareTask(task)) {
        this.taskSwipeCircleButton('#34C759', $r('sys.symbol.share'), () => {
          this.shareTask(task);
        })
      }
      this.taskSwipeCircleButton('#007AFF', $r('sys.symbol.info_circle_fill'), () => {
        this.openTaskDetails(task);
      })
      this.taskSwipeCircleButton('#FF0000', $r('sys.symbol.trash_fill'), () => {
        this.openDeleteConfirm(task);
      })
    }.height('100%').alignItems(VerticalAlign.Center).padding({ left: 16, right: 8 })
  }

  @Builder
  private taskCard(task: DownloadTaskInfo) {
    Column() {
      Row({ space: 12 }) {
        // r346：砖内图标按文件类型选（图片/视频/音频/其他，见 taskTileSymbol /
        // taskTileSymbol）——原写死 video_fill 致图片任务也顶摄像机（用户截图报障）；
        // 砖几何 r878 与文件页统一 56×56、圆角 12
        FileThumbnail({
          path: task.filePath,
          kind: MediaHelper.isVideoFile(task.fileName) ? ThumbKind.VIDEO : ThumbKind.PHOTO,
          fileSize: task.totalSize > 0 ? task.totalSize : task.downloadedSize,
          mtime: task.createdAt,
          thumbWidth: 56, // r878 与文件页统一56x56圆角12
          thumbHeight: 56,
          radius: 12,
          icon: this.taskTileIcon(task)
        })
        // 文件名 + 进度条 + 副文案
        Column({ space: 4 }) {
          Text(task.fileName).fontSize(15).fontColor(Theme.text())
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Progress({ value: this.progressPercent(task), total: 100, type: ProgressType.Linear }).width('100%')
          Row() {
            // r457：下载中 / 已暂停两态撤状态词（用户：「把已暂停和下载中这
            // 几个文字删除」——状态靠右侧 ▶/⏸ 钮已明示）；其余状态（等待
            // 中 / 已完成 / 失败 / 已取消）逐字不变。行无 space、副文案带
            // layoutWeight，撤掉后自动合拢不留空位
            // r491：带未到期定时标记的任务优先显示「定时 M/d HH:mm」（与
            // 「等待中」区分，蓝色以便扫一眼认出）；定时被消费/取消后自动回落
            // Phase 4：极速优先角标（蓝字，与定时标记同语言）
            if (task.priority === 1) {
              Text('⚡极速 ').fontSize(12).fontColor('#007AFF')
            }
            if (task.scheduledAt > Date.now()) {
              Text(`定时 ${formatScheduleTime(task.scheduledAt)}`).fontSize(12).fontColor('#007AFF')
            } else if (task.recoveryText.length > 0 && task.status !== TaskStatus.DOWNLOADING) {
              // r630：下载中以活跃阶段为准，恢复文案不粘卡面（引擎侧
              // 字节推进即清 recoveryText，这里是展示兜底）
              Text(`${task.recoveryText.split('（')[0]} `).fontSize(12).fontColor('#007AFF')
            } else if (task.status !== TaskStatus.DOWNLOADING && task.status !== TaskStatus.PAUSED) {
              Text(statusText(task.status)).fontSize(12).fontColor(Theme.muted())
            }
            // r459：HLS 下载中这一行字号降 11.5（meta 与行尾速度同步降，
            // 其余状态恒 12）——宽度账（12sp 按字宽估）：紧凑格式后极端例
            // 「已下载1.02GB·分片1024/2048」+「·1023K/s」约 209vp，仍超
            // 中列实宽约 198vp（栏内 310 − 砖 48 − 间距 12×2 − 钮 40）；
            // 降 11.5 后约 200vp 贴线全显，常见例（41.0MB / 388 分片 /
            // 173K/s）约 181vp 有余量。位置、卡高、进度条均不动
            Text(this.taskMetaText(task))
              .fontSize(task.isLiveRecording ? 11 :
                ((task.isM3u8) && task.status !== TaskStatus.COMPLETED ? 11.5 : 12))
              .fontColor(Theme.muted())
              .maxLines(1).textOverflow({ overflow: TextOverflow.Clip })
              .layoutWeight(1).textAlign(TextAlign.Start)
            // r455：速度独立成行尾 Text（无 layoutWeight、按固有宽全显），
            // 副文案再长也只截 taskMetaText 的尾（分片数），速度永不被截
            // r459：速度串改紧凑格式（见 formatSpeedCompact），前置分隔点
            // 同步去空格贴连（`·173K/s`），与 meta 内紧凑口径一致
            // 速度必须内联求值：@Builder 参数按值传入、不随 stallTickCount
            // 重算，挂载时速度为 0 便永远不出现（图6 实证）；内联 if/Text
            // 与 taskMetaText 同走节拍依赖，下载中每秒随节拍刷新
            if (this.taskSpeedText(task).length > 0) {
              Text(`·${this.taskSpeedText(task)}`)
                .fontSize((task.isM3u8 || task.isLiveRecording) &&
                  task.status !== TaskStatus.COMPLETED ? 11.5 : 12)
                .fontColor(Theme.muted()).maxLines(1)
            }
          }.width('100%')
          if (task.status === TaskStatus.FAILED && task.recoveryText.length === 0 && task.errorMessage.length > 0) {
            Text(task.errorMessage).fontSize(12).fontColor(Color.Red)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.layoutWeight(1).justifyContent(FlexAlign.Center)
        // 右侧：多选模式为选择圆圈（选中蓝 ✓ / 未选空心圆），点卡片即切换；
        // 普通模式下未完成任务保留暂停/继续按钮，已完成不显示任何徽标
        if (this.multiSelect) {
          Column() {
            if (this.isTaskSelectedCached(task.id)) {
              SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(24).fontColor(['#007AFF'])
            } else {
              SymbolGlyph($r('sys.symbol.circle')).fontSize(24).fontColor([Theme.muted()])
            }
          }.justifyContent(FlexAlign.Center).height(56)
        } else if (task.status !== TaskStatus.COMPLETED) {
          Button() {
            if (task.status === TaskStatus.DOWNLOADING) {
              SymbolGlyph($r('sys.symbol.pause_fill')).fontSize(18).fontColor([Theme.text()])
            } else if (task.status === TaskStatus.FAILED) {
              SymbolGlyph($r('sys.symbol.arrow_clockwise')).fontSize(18).fontColor([Theme.text()])
            } else {
              SymbolGlyph($r('sys.symbol.play_fill')).fontSize(18).fontColor([Theme.text()])
            }
          }.border({ width: 1, color: Theme.controlBorder() }).width(40).height(40).borderRadius(20)
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass())
          .onClick(() => {
            this.togglePause(task);
          })
        }
      }.padding(12).width('100%')
    }
    .backgroundColor(Theme.surface())
    .borderRadius(8)
    .onClick(() => {
      if (this.multiSelect) {
        // r447：滑动多选收尾守卫——本次触摸若已走完一段拖选，起手行
        // 的 click 跳过一次，防刚应用的方向被翻回（见 dragSelClickGuard）
        if (this.dragSelClickGuard === task.id) {
          this.dragSelClickGuard = '';
          return;
        }
        this.toggleSelectTask(task.id);
        return;
      }
      this.onTaskCardTap(task);
    })
    .gesture(LongPressGesture({ repeat: false }).onAction(() => {
      if (!this.multiSelect) {
        this.openTaskMenu(task);
      }
    }))
  }

  /** r364：分段控件本体已迁 MainTabs 标题栏 bottomBuilder（见 segment 字段注
   * 与 syncSegmentButton）——本页原 segmentControl()（r357–r363 的
   * SegmentButton / SegmentButtonV2 页内实现）随浮带一并删除。 */

  /** r406：操作条三构建器（actionBarCount / actionBarWithSelection /
   * multiSelectActionBar）删除——操作条改由 promptAction 自定义弹窗承载
   * （内容组件 MultiSelectBarDialog，材质走弹窗 systemMaterial），本页只
   * 负责按多选态开/关弹窗与消费三钮动作信号（见 onMultiSelectChanged 旁）。 */

  /** r364：headerBandHeight() 删除——浮带与页内分段均已迁标题栏托管，
   * 内容顶距改由 Navigation 的标题栏预留区 + Column 顶 padding 8 承担。 */

  /** r422：首页列表首部占位行高 = 宿主标题栏总高（状态栏避让 topInsetVp +
   * HDS 标题行 56 + bottomBuilder 高）。r422 起 Home 目标页标题栏关
   * 组件安全区（enableComponentSafeArea false，见 MainTabs r422 注），
   * 内容从 y=0 铺起，本占位把静止时首行顶到栏底缘之下（再加 List
   * space 8 即旧「栏预留 + Column 顶 padding 8」的静止几何）；滚动时占位
   * 随列表滑走，卡片钻到栏下成为渐变模糊的作用面。标题行 56 为 HDS 标准
   * 行高（HGhubX 同口径、已真机验证）。
   * r430：bottomBuilder 高改 HOME_BAR_BOTTOM_HEIGHT（100 = 分段区 44 +
   * 搜索区 56，搜索框自本版起常驻栏内、见 MainTabs 的 homeBarSearchRow；
   * 常量与栏侧声明同源共读，见 TabScrollers 的导出注）。 */
  private barSpacerH(): number {
    return this.topInsetVp + 56 + HOME_BAR_BOTTOM_HEIGHT;
  }

  /** r430：页内 searchRow 构建器已删——搜索框改常驻标题栏
   * bottomBuilder（MainTabs 的 homeBarSearchRow，关键词经 'homeKeyword'
   * 桥回本页落 searchKeyword）；原行内容/度量已逐项搬进栏内行。 */

  /** r886：旧剪贴板提示行已撤——改打开应用自动弹窗（见 checkClipboard），
   * 行与弹窗并存会重复提示且忽略后行还在 */

  /** r448：多选拖选条带——列表右缘 64vp 透明覆盖列（仅多选态挂载，
   * 与 List 同 Stack 叠放、右对齐正盖选择圈列）：条带内的触摸全归
   * 它——点按切换点中行、纵向拖动走滑动多选；条带外拖动一律是列表
   * 本体的原生滚动，多选与滚动自此共存（分区模型，用户定版）。
   * Tap 与 Pan 以 Exclusive 手势组仲裁：移动超 5vp 由 Pan 接管、
   * Tap 取消；原地抬手则 Tap 命中，不会双触发 */
  @Builder
  private dragSelStrip() {
    Column()
      .width(64) // r832 收回右缘勾选列（推翻 r804 整行刷选）：主体/尾部下滑归原生滚动，照系统文件管理分区
      .height('100%')
      .backgroundColor(Color.Transparent)
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down && event.touches.length > 0) {
          this.dragSelTouchDownY = event.touches[0].windowY;
        }
      })
      .priorityGesture(
        GestureGroup(GestureMode.Exclusive,
          TapGesture({ count: 1 })
            .onAction((event: GestureEvent) => {
              if (event.fingerList.length > 0) {
                this.dragSelTapToggle(event.fingerList[0].globalY);
              }
            }),
          PanGesture({ fingers: 1, direction: PanDirection.Vertical, distance: 5 })
            .onActionStart((event: GestureEvent) => {
              if (event.fingerList.length > 0) {
                this.dragSelBegin(event.fingerList[0].globalY);
              }
            })
            .onActionUpdate((event: GestureEvent) => {
              if (event.fingerList.length > 0) {
                this.dragSelMove(event.fingerList[0].globalY);
              }
            })
            .onActionEnd(() => {
              this.dragSelFinish();
            })
            .onActionCancel(() => {
              this.dragSelFinish();
            })
        )
      )
  }

  /** r808 单列表内容（下载中/已完成共用，数据源随 segment 切换） */
  @Builder
  private taskPane() {
// 任务列表 / 空态
if (this.loading) {
  Text('加载中…').textAlign(TextAlign.Center).layoutWeight(1).fontColor(Theme.text())
    .padding({ top: this.barSpacerH() + 8 })
} else if (this.visibleTasks().length === 0) {
  // r886：剪贴板提示改自动弹窗，空态不再置顶剪贴板行
  Column() {
    Column({ space: 12 }) {
      SymbolGlyph($r('sys.symbol.inbox')).fontSize(64).fontColor([Theme.muted()])
      Text(this.searchKeyword.trim().length > 0 ? '没有匹配的任务'
        : (this.segment === 'completed' ? '还没有已完成的下载' : '暂无下载任务'))
        .fontSize(16).fontColor(Theme.text())
      Text(this.segment === 'completed' ? '下载完成的任务会出现在这里'
        : '去浏览器抓取视频，或点右下角 + 新建下载')
        .fontSize(13).fontColor(Theme.muted())
    }.layoutWeight(1).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
    .padding({ left: 24, right: 24 })
  }.width('100%').height('100%').padding({ top: this.barSpacerH() + 8 })
} else {
  // r448：列表与拖选条带同 Stack 叠放（条带见 dragSelStrip，
  // 仅多选态挂载、右对齐覆盖选择圈列）
  Stack({ alignContent: Alignment.End }) {
  List({ space: 8, scroller: TabScrollers.home }) {
    // r422：占位行（高 barSpacerH()，见该方法注）——静止时把首行顶
    // 到分段底缘之下，滚动时随列表滑走、卡片钻到栏下
    ListItem() {
      Column().width('100%').height(this.barSpacerH())
    }
    // r886：剪贴板提示改自动弹窗，列表首部不再挂剪贴板行
    // r355 改稳定 id key 是误判——数据对象是普通类（非 @Observed）时，
    // V1 ForEach 对同 key 的项直接复用、item builder 不重跑，新克隆对象
    // 永远进不了卡片，进度事件再勤卡片也不动（r387 诊断日志实证）。
    // r388 起复合 key 带字节/速度靠换 key 重建卡面；r566 又把 1 秒
    // 节拍塞进 key，下载中项身份每秒变化、remove/insert 动画致
    // 卡片双影重叠（真机录屏实证）。r567 key 恢复稳定：id+状态，
    // 非下载中附字节/总量/定时/错误段（只在真实数据变化时换
    // key，如暂停后字节落定）；下载中卡面刷新改走表达式内节拍
    // 依赖 + 活对象现读（见 stallTickDep / liveTask），项不重建、
    // 无增删动画，进度仍逐秒重算
    ForEach(this.renderLimit > 0 ? this.visibleTasks().slice(0, this.renderLimit) : this.visibleTasks(), (task: DownloadTaskInfo) => {
      // r348：列表行改回 ArkUI ListItem（撤 r284 的 HdsListItem，原因见
      // taskSwipeEndActions 注）：卡片内容仍走 taskCard，左滑走
      // .swipeAction 的圆钮 end builder；多选模式传 {} 不启用左滑
      ListItem() {
        this.taskCard(task)
      }
      .swipeAction(this.multiSelect ? {} : { end: { builder: () => { this.taskSwipeEndActions(task); } } })
      // r270：记卡片屏幕位置，长按菜单贴卡片下方弹出
      .onAreaChange((oldArea: Area, newArea: Area) => {
        // r808：单列表行坐标登记（照文件页，当前可见行坐标即拖选命中表）
        this.taskItemAreas.set(task.id, {
          x: this.areaNum(newArea.globalPosition.x),
          y: this.areaNum(newArea.globalPosition.y),
          w: this.areaNum(newArea.width),
          h: this.areaNum(newArea.height)
        });
      })
    }, (task: DownloadTaskInfo) => (task.status === TaskStatus.DOWNLOADING
      ? `${task.id}|${task.status}|${task.priority}`
      : `${task.id}|${task.status}|${task.downloadedSize}|${task.totalSize}|${task.scheduledAt}|${task.priority}|${task.errorMessage}|${task.recoveryText}`)
      // r855 key 只带多选态不带选中态，防刷选重建重影
      + '|' + (this.multiSelect ? '1' : '0'))
  }.width('100%').height('100%').padding({ left: 16, right: 16, bottom: 0 })
  // r406：多选时列表底部留白 = 弹窗操作条壳高 58 + 距底（页签栏同式
  // max(bottomInsetVp, 28) + 8）+ 间隙 8——操作条改弹窗悬浮覆盖后
  // 不再占在流布局，最后一行靠这段留白滚到条上方、不被遮
  // r445：撤掉多选留白（两模式恒 0，与非多选/主底栏同）——审计
  // 定案：留白 102–110vp 高过整条栏带，内容永远到不了栏后方、
  // 两侧才透不出东西；撤后内容可滑到胶囊下、经材质与渐变罩
  // 羽化，与主底栏压列表的行为一致（末行可停在胶囊下，靠材质
  // 透视与两侧穿透操作，同主栏口径）
  // r347：弹性越界手感（照奇妙下载录屏：卡片跟手滑出边界、松手弹回）——
  // Spring 本是 List 默认边缘效果，但 alwaysEnabled 默认 false、内容不足
  // 一屏时不触发；单任务列表正是用户录屏场景，故显式开启 alwaysEnabled
  .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  // r807：撤 r806 多选禁滚动——禁滚动后拖选只能靠边缘自动滚动，
  // 拖到底部选不到下面；与文件页对齐恢复原生滚动，拖选层已有
  // priorityGesture 不被滚动吞
  // r448：滑动多选改条带分区模型（推翻 r447 的整表手势仲裁）
  // ——列表滚动交互两态都恢复原生（不再关 enableScrollInteraction、
  // List 本体不再挂 PanGesture），拖选改由右缘条带独占（见
  // dragSelStrip）；条带外拖动一律原生滚动，多选与滚动共存。
  // 条带内拖选进行中手指停到列表上下边缘区时另有边缘自动
  // 滚动（见 dragSelAuto* 系列），其区界基准是 List 本体区段
  .onAreaChange((oldArea: Area, newArea: Area) => {
    this.dragSelListTop = this.areaNum(newArea.globalPosition.y);
    this.dragSelListBottom = this.dragSelListTop + this.areaNum(newArea.height);
  })
  .onTouch((event: TouchEvent) => {
    // r447：新触摸 Down 即清 click 守卫（守卫只拦拖选那一次
    // 触摸收尾的 click，见 dragSelClickGuard 字段注）
    if (event.type === TouchType.Down) {
      this.dragSelClickGuard = '';
    }
  })
  // r451：页签栏滚动隐藏——滚动中把当前 offset 喂跟踪器
  // （判定见 onBarScrollFeed 与 TabBarScrollHideTracker 注）。
  // r452：r450 给 FAB 独立挂的 onScrollStart / onScrollStop
  // 滚动门已整段撤除——FAB 显隐改随本跟踪器写的同一座桥、
  // 与页签栏同步（见 fabBarHidden 字段注）
  .onScrollStart(() => {
    UiActivity.noteScrollStart();
  })
  .onScrollStop(() => {
    UiActivity.noteScrollStop();
  })
  .onDidScroll(() => {
    this.onBarScrollFeed();
  })
    // r448：拖选条带（仅多选态挂载）——右对齐覆盖选择圈列，
    // 条带内点按/拖动归条带，条带外仍是列表原生滚动
    // r808：拖选层挂单列表（照文件页当前页口径）
    if (this.multiSelect) {
      this.dragSelStrip()
    }
  }.width('100%').height('100%')
}
  }

  build() {
    Stack() {
      Column() {

        // r364：标题行与分段已迁 MainTabs 根标题栏（stackBuilder +
        // bottomBuilder 托管，见 MainTabs 的 homeBarTitleRow /
        // homeBarSegmentRow）。
        // r422：本 Column 顶 padding 8 与布局流打头的条件行（搜索 / 剪贴板）
        // 一并撤除——内容改从 y=0 铺起（标题栏关组件安全区），条件行抽成
        // 构建器：有任务时作列表首部 ListItem（占位行之后），空态时在本
        // 分支置顶（见下），两处都不缺席；加载 / 空态分支靠
        // barSpacerH() + 8 的顶距避开标题栏。
        // r430：搜索行自本版起不在页内——改常驻标题栏 bottomBuilder
        // （见 MainTabs 的 homeBarSearchRow），页内只剩剪贴板条件行。

        // r808 单列表（去掉双页 Swiper）：分段点按只换数据源，
        // 拖选/滚动与文件页单当前列表同构
        Column() {
          this.taskPane();
        }.width('100%').layoutWeight(1).backgroundColor(Theme.background())

        // r406：页内操作条（r285–r404 的 HdsActionBar + 玻璃壳）整段删除——
        // 操作条改由 promptAction 自定义弹窗承载（见 onMultiSelectChanged
        // 旁的 syncMsBarDialog 与 MultiSelectBarDialog），多选时列表靠
        // List 底部留白避让（见 List padding 的 r406 注）。
        // r417：操作条又回页内——不在本 Column 里，改挂根 Stack 底部
        // （见下方 Column 之后的 r417 块），本段删除史保留备查。
      }.width('100%').height('100%')

      // r417：多选操作条定版回页内直挂（推翻 r406 弹窗 / r410 迷你栏，
      // 用户最终拍板）——根 Stack 底部居中一条操作条（计数/动作桥与旧
      // 宿主同一套键，见 MultiSelectBarDialog）；距底与页签栏
      // barBottomMargin 同式 max(bottomInsetVp, 28) + 8：进多选时页签栏
      // 由 MainTabs 隐藏动画整条收起，操作条正落在原页签栏位置（r404
      // 形态）。外层 Row 整宽 + 内部居中——根 Stack 的 BottomEnd 对齐只
      // 定纵向落点，满宽 Row 的横向由自身 justifyContent 居中；多选时
      // 列表底部留白（List padding 的多选式）已按此壳位预留，最后一行
      // 不被遮。
      // r433：条本体换 HdsTabs 宿主的真系统材质悬浮栏（MultiSelectBarHost，
      // 华为工单 D657224 demo 形态）；距底改经宿主的 bottomMargin 传入
      // （= 原 padding-bottom 同值），外层 Row 不再带 padding。
      // r446：挂载条件由 multiSelect 本体改闸门 msHostShown（进多选延
      // 时等页签栏收净、退多选即刻撤，见 onMultiSelectChanged）；入场
      // 一次短促升起+淡入（200ms），退场无过渡即刻消失（不对称转场，
      // 保证与页签栏恢复动画零重叠）
      if (this.msHostShown) {
        Row() {
          MultiSelectBarHost({ page: 'home', bottomMargin: Math.max(this.bottomInsetVp, 28) + 8 })
        }.width('100%').height('100%').justifyContent(FlexAlign.Center)
        // r442：宿主改全屏覆盖（见 MultiSelectBarDialog 头注）——外层
        // Row 同步撑满根 Stack 并设 Transparent，胶囊外区域不阻塞
        // 列表点按 / 滚动与侧滑，命中只落在胶囊本体上
        .hitTestBehavior(HitTestMode.Transparent)
        .transition(TransitionEffect.asymmetric(
          TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 16 }))
            .animation({ duration: 250, curve: Curve.EaseOut }),
          TransitionEffect.OPACITY.animation({ duration: 0 })
        ))
      }

      // r364：原悬浮页眉带（r350–r363 的标题行 + 条件行整段）删除——标题行 /
      // 分段迁 MainTabs 标题栏托管，条件行移入上方内容 Column 打头。

      // 右下角蓝色圆形 + 号悬浮按钮（原版样式，蓝底是设计本身）
      // 位置：Stack 用 .alignContent(Alignment.BottomEnd) 定位——子组件自身的 .align()
      // 在真机上对悬浮按钮无效（r254 底栏同类问题，r255 用 Stack 对齐修好），此处照抄
      // r276：多选模式下隐藏——否则它会压住多选底部操作条最右的「取消」按钮
      // （用户 2026-11-25 在三个方案里选了「多选时隐藏+号」）；退出多选后随状态自动恢复
      // r449：智感握姿换位——基准位（BottomEnd + 右 margin 16）与尺寸/配色/
      // 阴影一概不动，只叠一层横向 translate：左手握持时 fabShiftX 变为镜像
      // 位移、整盘滑到左下（左 margin 16 等效），.animation 让平移 250ms
      // 平滑滑动而非跳变；握姿事件源与降级见 fabLeft 字段注
      // r453：静止自动变淡已撤除（用户「我不要自动变淡」）——FAB
      // 可见时恒实心，无 opacity 修饰
      // r452：挂载条件 = !multiSelect && !fabBarHidden（与页签栏共用
      // 'tabBarScrollHidden' 桥同步显隐，状态模型见 fabBarHidden 字段
      // 注）——整钮撤挂与多选隐藏同一机制，显隐走 200ms 透明度转场
      // （进出对称，与 r446 操作条的转场同款写法）
      if (!this.multiSelect && !this.fabBarHidden) {
        // r476：宿主由 Button 换 Toggle(ToggleType.Button) 挂真沉浸光感
        // （官方 demo 配方，字段注见 fabToggleOn / currentFabMaterial 声明处）。支持时背景置透明
        // 交材质接管、systemMaterial 放在 backgroundColor 之后（demo 口径）；
        // 不支持时降级回原蓝盘外观（#007AFF 底 + 蓝阴影，材质的 applyShadow
        // 生效时本来也优先于通用 shadow，保留此行只为降级态）。尺寸 / 圆角 /
        // margin / translate / animation / transition 与改前逐字一致，握姿
        // 翻转与同步显隐两条链路不受影响；点击动作移入 onChange：先把
        // fabToggleOn 复位 false（demo 口径），仅 isOn 为真时开底表，防复位
        // 回声二次触发。r479：isOn 改 $$ 双向绑定 + selectedColor 透明，
        // 防选中蓝残留（字段注见 fabToggleOn 声明处）
        Toggle({ type: ToggleType.Button, isOn: $$this.fabToggleOn }) {
          SymbolGlyph($r('sys.symbol.plus')).fontSize(30).fontWeight(FontWeight.Bold).fontColor([Color.White])
        }.width(56).height(56).borderRadius(28)
          .backgroundColor(this.fabMaterialSupported ? Color.Transparent : '#007AFF')
          .systemMaterial(this.currentFabMaterial())
          .selectedColor(Color.Transparent)
          .shadow({ radius: 16, color: 'rgba(0, 122, 255, 0.4)', offsetY: 4 })
          .margin({ right: 16, bottom: 104 })
          .translate({ x: this.fabShiftX })
          .animation({ duration: 250, curve: Curve.EaseInOut })
          .transition(TransitionEffect.OPACITY.animation({ duration: 250, curve: Curve.EaseInOut }))
          .onChange((isOn: boolean) => {
            this.fabToggleOn = false;
            if (isOn) {
              this.openAddSheet();
            }
          })
      }

      // 退出弹窗（两种语义，对应原 1DM 的两个退出入口）
      // r290：原「取消」按钮已删；本浮层不是 CustomDialog（返回手势到不了它），
      // 改 Stack 底层点外侧取消——回调与原按钮一致（showExit = false），卡片是上层兄弟节点不误触
      if (this.showExit) {
        Stack() {
          Column().width('100%').height('100%').backgroundColor('rgba(0,0,0,0.22)')
            .onClick(() => {
              this.showExit = false;
            })
          Column({ space: 8 }) {
            Text('退出应用').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
            Text('“退出并停止下载”会停掉正在下载的任务再关应用；“退到后台继续下载”只把应用收到后台，下载继续跑。')
              .fontSize(13).fontColor(Theme.muted())
            Button('退出并停止下载').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(48).borderRadius(24).fontSize(15)
              .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor($r('sys.color.font_primary')).borderRadius(20)
              .onClick(() => {
                this.exitApp(true);
              })/* r819 内容区假挂载删，统一玻璃回落 */
            Button('退到后台继续下载').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(48).borderRadius(24).fontSize(15)
              .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor($r('sys.color.font_primary')).borderRadius(20)
              .onClick(() => {
                this.exitApp(false);
              })/* r819 内容区假挂载删，统一玻璃回落 */
          }.padding(16).backgroundColor(Theme.glass()).backgroundEffect(Theme.glassEffect()) // r824 自绘浮层补模糊（内容区无真材质宿主）
          .border({ width: 0.8, color: Theme.glassBorder() })
          .shadow({ radius: 32, color: 'rgba(0, 0, 0, 0.22)', offsetY: 12 })
          .borderRadius(24).clip(true).width('92%')/* r819 内容区假挂载删，统一玻璃回落 */
        }.width('100%').height('100%')
      }

      // r401：失败重试重抓直链的隐藏 Web 宿主（常驻挂载，Web 自带 position
      // 绝对定位脱离布局流，透明不接手势，用户看不见）
      if (this.regrabMounted) {
        RegrabHost({
          registerRegrab: (fn: RegrabFn) => {
            this.regrabFn = fn;
          }
        })
      }
      // r758：YouTube SABR 录制常驻宿主（隐藏 Web，录制进任务列表后
      // 解析弹窗关闭、后台继续录；与 Regrab 同延后挂载口径）
      if (this.regrabMounted) {
        ShareParsePanel({
          hostOnly: true,
          embedded: true,
          registerYtWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
            this.shareSession.ytExtractor = fn;
            registerHostYtExtractor(fn);
          },
          onYtRecordingStarted: () => {
            logInfo('录制任务卡已建，关闭解析弹窗后台录制');
            this.editorController?.close();
            this.shareParseController?.close();
            this.shareResultController?.close();
            promptAction.showToast({ message: '已加入下载列表，正在后台录制' });
          }
        })
      }
    }.width('100%').height('100%')
    // r370：底色表达式显式读 themeTick（见 themeTick 字段注）——原先只调
    // Theme.background() 不读任何状态，切深色后本行永不重算、页底冻浅色。
    .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    .alignContent(Alignment.BottomEnd)
    // r449：实测根栈宽供 FAB 握姿平移量计算（见 fabStackWidth 字段注）；
    // 只记宽度数字，不触发任何额外渲染
    .onAreaChange((oldArea: Area, newArea: Area) => {
      const w: number = this.areaNum(newArea.width);
      const h: number = this.areaNum(newArea.height);
      if (w > 0) {
        this.fabStackWidthMeasured = true;
        this.fabStackHeight = h;
      }
      if (w > 0 && w !== this.fabStackWidth) {
        this.fabStackWidth = w;
        this.updateFabShift();
      }
    })
    // r370：r368 在此补的 expandSafeArea 随穿栏线一并撤除（真机几何实证
    // 帧上扩从未发生，见 helpers 删除处 r370 注），布局链回到 r366 原样。
  }
}
