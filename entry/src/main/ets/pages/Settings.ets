/**
 * 设置页（原创实现）
 * 全部设置：浏览器、下载、限速、广告拦截、外观、Google Drive、Cookie 导入、定时与清理。
 * 对应原 1DM 的设置体系（除 BT 相关外）。
 */
import promptAction from '@ohos.promptAction';
import pasteboard from '@ohos.pasteboard'; // r870 交流群复制群号
import webview from '@ohos.web.webview';
import common from '@ohos.app.ability.common';
import { NavStore } from '../services/NavStore';
import { SettingsStore, DEFAULT_USER_AGENT, ThemeMode, SEARCH_ENGINES, SearchEngine } from '../services/SettingsStore';
import { HistoryStore } from '../services/HistoryStore';
import { AdBlocker } from '../services/AdBlocker';
import { MediaHelper } from '../services/MediaHelper';
import { Theme } from '../services/Theme';
import { FilterSourceStore, FilterSource } from '../services/FilterSourceStore';
import { Immersive } from '../services/Immersive';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { LightSensor } from '../services/LightSensor';
import { NotificationOptOutStore, NotificationType } from '../services/NotificationOptOutStore';
import { GlassDialog } from '../components/GlassDialog';
import { TabScrollers, TabBarScrollHideTracker } from '../services/TabScrollers';
import { DownloadEngine } from '../services/DownloadEngine';
import { StrongSniffStore } from '../services/StrongSniff';
import { logInfo, logWarn } from '../utils/Logger';
import { LOGIN_HINT_YUANBAO, logLoginHint } from '../utils/LoginHints';
import { calcMenuWidth } from '../utils/MenuWidth';
import { FrameCallback } from '@kit.ArkUI';

/** r860：转场首帧/空闲回调（官方 FrameCallback，替代 setTimeout 16ms 猜帧） */
class SettingsFrameCallback extends FrameCallback {
  private frameCb: (() => void) | null;
  private idleCb: (() => void) | null;
  constructor(frameCb: (() => void) | null, idleCb: (() => void) | null) {
    super();
    this.frameCb = frameCb;
    this.idleCb = idleCb;
  }
  onFrame(frameTimeInNano: number): void {
    if (this.frameCb !== null) { this.frameCb(); }
  }
  onIdle(timeLeftInNano: number): void {
    if (this.idleCb !== null) { this.idleCb(); }
  }
}

const ACCENT_PRESETS: string[] = ['#007DFF', '#E91E63', '#4CAF50', '#FF9800', '#9C27B0', '#009688'];

/** 一条按站点限速 */
interface SiteLimit {
  domain: string;
  limit: number;
}

/** 下拉菜单触发按钮的位置（开菜单时定位用） */
interface MenuAnchor {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** r288 A6：本组件两个身份——主入口第 4 个页签，以及 HdsNavigation 目标页（从浏览页/
 * 浏览器菜单打开时压栈）。不再是 @Entry 路由页；目标页形态下子菜单开着时先关子菜单
 * 的返回逻辑由宿主目标页的 onBackPressed 接管（读同一个 settingsSubMenu），本组件
 * 内部页眉（分组标题/子菜单标题/返回箭头）保持原样，宿主隐藏原生标题栏。
 * r424：页签形态改走 tabHosted（MainTabs 传入）——标题改由 Home 目标页的
 * 宿主标题栏承载（渐变模糊滚动联动需内容钻到栏下，页内页眉无此作用面）：
 * 页内页眉停渲、根 Scroll 绑 TabScrollers.settings 并在内容首加栏高占位；
 * 压栈形态（tabHosted=false）渲染与滚动逐项不变 */
@Component
export struct Settings {
  // 浏览器
  @State customUa: string = '';
  @State desktopModeDefault: boolean = false;
  @State incognitoDefault: boolean = false;
  @State savePasswords: boolean = true;
  @State sniffEnabled: boolean = true;
  // r583：411 四条嗅探增强开关补 UI（此前只有字段、用户拨不了）
  @State sniffEarlyInject: boolean = true;
  @State sniffBodyMine: boolean = true;
  @State sniffProbeOnEnqueue: boolean = true;
  @State sniffAdSourceBlock: boolean = false;
  @State sniffMseHint: boolean = true;
  /** r751：强力嗅探（原在油猴页，油猴删除后入口移到设置；状态存 StrongSniffStore） */
  @State strongSniff: boolean = false;
  @State cloudflareFix: boolean = false;
  @State browserRealUa: boolean = false;
  /** 安全 DNS（DoH）：绕开域名被拦/DNS 污染导致的 ERR_CONNECTION_REFUSED */
  @State secureDns: boolean = false;
  /** r472：↓ 回程带回历史链开关（SettingsStore.browserReturnChain 的镜像）；r473 默认关 */
  @State browserReturnChain: boolean = false;
  // 下载
  @State maxThreads: number = 4;
  @State maxParallelTasks: number = 3;
  /** r588：门禁接管并发（2/4/8/12，默认 8） */
  @State takeoverConcurrency: number = 8;
  /** r253：四个下拉菜单改真 CustomDialog（见 openSettingsMenu），bindPopup 的 show*Menu 状态已删。 */
  private menuController: CustomDialogController | null = null;
  /** r254：清空任务数据 / 清空使用记录的确认弹窗控制器 */
  private confirmController: CustomDialogController | null = null;
  /** 各下拉触发按钮的位置（开菜单时定位用；滚动推新位置时 onAreaChange 刷新）。 */
  private menuAnchors: Map<string, MenuAnchor> = new Map();
  /** 页面宽高（vp，根 Scroll 的 onAreaChange 记；菜单超宽/超高时夹紧或翻到按钮上方）。 */
  private pageWidthVp: number = 0;
  private pageHeightVp: number = 0;
  /** r254：子菜单（存 AppStorage，主入口 MainTabs 的 onBackPress 读它：子菜单开着时先回主菜单） */
  @Watch('onSubMenuChanged') @StorageLink('settingsSubMenu') subMenu: string = '';
  /** 子菜单切换转场（滑入+淡入，返回反向；此前瞬间叠现无动画） */
  @State subAnimX: number = 0;
  @State subAnimOpacity: number = 1;
  private subAnimGen: number = 0;
  /** r860：重页非首屏分组延后挂载（转场结束置 true；快速返回靠 gen 守卫） */
  @State subHeavyReady: boolean = true;
  private browserRuleLoadPending: boolean = false;
  /** 顶部安全区高度（vp）：沉浸式下标题行避让状态栏用，照抄 BrowserLite 同款写法 */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  /** r254：嵌入主入口页签时底部留出悬浮页签栏的高度；独立打开时为 0 */
  @Prop bottomPadding: number = 0;
  /** r424：页签托管形态（仅 MainTabs 页签实例传 true）：标题由宿主标题栏
   * 承载（见文件头 r424 注）；压栈目标页恒 false、原样渲染 */
  @Prop tabHosted: boolean = false;
  /** r863：压栈子页固定子菜单（download/browser/engine/language/appearance），空=设置主页 */
  @Prop fixedSubMenu: string = '';
  private effSubMenu(): string { return this.fixedSubMenu !== '' ? this.fixedSubMenu : this.subMenu; }
  /** r424：压栈形态下根 Scroll 的私有控制器（无人引用、仅占位——根
   * Scroll 构造须按 tabHosted 二选一传实例，tabHosted 时传
   * TabScrollers.settings 供宿主 bindToScrollable 绑定） */
  private localScroller: Scroller = new Scroller();
  /** r451：底部页签栏滚动隐藏跟踪器（与 HomeTab 同构，判定与阈值见
   * TabScrollers 的 TabBarScrollHideTracker 注）——仅页签形态喂入：
   * 根 Scroll 的 onScroll 回调给绝对 offset、多选概念不适用恒不
   * suppressed；压栈形态无页签栏、不喂。结果经 'tabBarScrollHidden'
   * 桥由 MainTabs 消费 */
  private barScrollHide: TabBarScrollHideTracker = new TabBarScrollHideTracker();
  /** r751：增量保存基线——aboutToAppear 载入时拍快照，保存只回写变更字段，
   * 页签/压栈两实例互不覆盖对方刚保存的设置 */
  private baseline: Map<string, string> = new Map();
  private baselineReady: boolean = false;
  /** r751：压栈实例进来时记下页签实例的子菜单，退出时恢复（实例隔离） */
  private localSubMenuStart: string = '';
  /** r751：副作用待办（保存失败/并发时保留，下次保存补做）与代次守卫 */
  private immersivePending: boolean = false;
  private lightSensorPending: boolean = false;
  private themePending: boolean = false;
  private adblockSavePending: boolean = false;
  private effectGeneration: number = 0;
  /** r751：下载目录大小进下载子菜单才统计（不在首次渲染同步扫盘） */
  private downloadDirSizeLoaded: boolean = false;
  /** r751：保存失败提示节流（间隔内只记日志） */
  private lastSaveFailureToastAt: number = 0;
  private saveFailureToastInterval: number = 5000;
  @State wifiOnly: boolean = false;
  @State speedLimitKBps: number = 0;
  @State speedLimitText: string = '0';
  @State autoResumeOnStart: boolean = true;
  @State backgroundKeepAlive: boolean = true;
  @State autoTranscodeMp4: boolean = true;
  /** r185 M-41：保持文件夹结构下载 */
  @State keepFolderStructure: boolean = false;
  /** r187 M-43：高级下载方式 */
  @State advanceDownloadMethod: boolean = false;
  /** r192 M-52：下载完成自动移动文件 */
  @State autoMoveOnComplete: boolean = true;
  /** r192 M-53：字幕自动随片下载 */
  @State autoDownloadSubtitles: boolean = true;
  /** r491：全局下载限速（绑 SettingsStore.aria2MaxOverallDownloadLimitKBps，
   * 经 Aria2 通道下发 max-overall-download-limit；开关关 = 0 不限） */
  @State globalLimitOn: boolean = false;
  @State globalLimitText: string = '1024';
  /** r491：下载后按类型分类 */
  @State categorizeByType: boolean = false;
  /** r491：下载后自动解压 ZIP */
  @State autoUnzipZip: boolean = false;
  @State downloadLocation: string = 'public';
  @State downloadDirPathText: string = '';
  @State siteLimitDomain: string = '';
  @State siteLimitValue: string = '';
  @State siteLimits: SiteLimit[] = [];
  // 广告拦截
  @State adblockEnabled: boolean = true;
  @State blockPopups: boolean = true;
  /** r180 M-06：化妆品过滤器 */
  @State cosmeticFilterEnabled: boolean = true;
  @State customCosmeticRules: string[] = [];
  @State customCosmeticInput: string = '';
  /** r180 M-17：数据节省 */
  @State dataSaver: boolean = false;
  /** r181 M-09：页内视频预览 */
  @State previewVideo: boolean = true;
  /** r181 M-10：视频横屏播放 */
  @State playVideoLandscape: boolean = true;
  @State whitelistDomain: string = '';
  @State whitelist: string[] = [];
  @State customBlockDomain: string = '';
  @State customBlocked: string[] = [];
  @State blockedCount: number = 0;
  // 外观
  @State themeMode: ThemeMode = 'light';
  @State immersive: boolean = true;
  @State followLightSensor: boolean = false;
  /** 主题变化监听：光感在后台切了主题，回到设置页时同步开关状态 */
  private themeListener: () => void = () => {
    this.themeMode = SettingsStore.getInstance().themeMode;
  };
  @State accentColor: string = '#007DFF';
  /** 玻璃厚度：thin/regular/thick = 薄/中/厚 */
  @State materialStrength: string = 'thick';
  // 其他
  @State clipboardCheck: boolean = true;
  @State downloadDirSizeText: string = '';
  // 搜索引擎与主页
  @State searchEngineName: string = 'Google';
  @State homepageUrl: string = 'about:blank';
  /** r927/r928：解析服务器（地址+令牌，空=未配置走本地解析） */
  @State wxsphServerUrl: string = '';
  @State wxsphServerToken: string = '';
  @State searchSuggestions: boolean = true;
  // 网页内容
  @State javascriptEnabled: boolean = true;
  @State imagesEnabled: boolean = true;
  @State cookiesEnabled: boolean = true;
  /** r182 M-24：允许复制粘贴选择（全局） */
  @State allowSelectionCopyPaste: boolean = false;
  @State textSizePercent: number = 100;
  @State forceZoom: boolean = false;
  /** r179 M-07：文字重排 */
  @State textReflow: boolean = true;
  /** r179 M-18：允许新窗口 */
  @State allowNewWindow: boolean = false;
  @State webDarkMode: boolean = false;
  @State doNotTrack: boolean = false;
  // 标签页与地址栏
  @State restoreTabsOnStart: boolean = false;
  @State bottomAddressBar: boolean = false;
  // 退出时清除
  @State clearCookiesOnExit: boolean = false;
  @State clearHistoryOnExit: boolean = false;
  @State clearWebStorageOnExit: boolean = false;
  /** r182 M-26：退出时清除缓存 */
  @State clearCacheOnExit: boolean = false;
  // 重试与清理
  @State autoRetry: boolean = true;
  @State retryCount: number = 3;
  @State retryCountText: string = '3';
  @State networkSwitchReconnect: boolean = true;
  @State retryIntervalSec: number = 5;
  @State retryIntervalText: string = '5';
  @State downloadTimeoutSec: number = 30;
  @State timeoutText: string = '30';
  @State deleteLinksAfterDays: number = 0;
  @State deleteDaysText: string = '0';
  @State deleteOnlyFinished: boolean = true;
  // 通知
  @State notificationsEnabled: boolean = true;
  @State showPersistentNotification: boolean = true;
  // r194：下载完成提示音 / 震动（原 1DM playSoundOnComplete / vibrateOnComplete，之前是死字段）
  @State playSoundOnComplete: boolean = false;
  @State vibrateOnComplete: boolean = false;
  // 嗅探
  @State sniffExtraTypes: string = '';
  @State closeTabAfterCapture: boolean = false;
  @State capturePageTitle: boolean = true;
  // 智能下载
  @State smartDownload: boolean = false;
  // 代理
  // 规则源与 Hosts
  @State filterSourceUrl: string = '';
  @State filterSources: FilterSource[] = [];
  @State optOutComplete: boolean = false;
  @State optOutFailed: boolean = false;
  @State hostsDomain: string = '';
  @State hostsDomains: string[] = [];
  /** 边缘右滑返回：触摸起点 X（-1 = 未按下） */

  aboutToAppear(): void {
    // r751：重进时先把本实例未落盘的变更增量回写，再重新载入拍基线
    if (this.baselineReady) {
      this.applyChanged(this.currentValues());
    }
    // r751：只有压栈实例重置子菜单（进来记下页签实例的子菜单、退出恢复）；
    // 页签实例子菜单跨页签切换保留
    if (this.subMenu !== '') { this.subMenu = ''; } // r863 清旧桥残留，子页走压栈
    const s: SettingsStore = SettingsStore.getInstance();
    this.customUa = s.customUserAgent;
    this.desktopModeDefault = s.desktopModeDefault;
    this.incognitoDefault = s.incognitoDefault;
    this.savePasswords = s.savePasswords;
    this.sniffEnabled = s.sniffEnabled;
    this.sniffEarlyInject = s.sniffEarlyInject;
    this.sniffBodyMine = s.sniffBodyMine;
    this.sniffProbeOnEnqueue = s.sniffProbeOnEnqueue;
    this.sniffAdSourceBlock = s.sniffAdSourceBlock;
    this.sniffMseHint = s.sniffMseHint;
    this.strongSniff = StrongSniffStore.getInstance().strongSniff;
    StrongSniffStore.getInstance().init(getContext(this) as common.UIAbilityContext).then(() => {
      this.strongSniff = StrongSniffStore.getInstance().strongSniff;
    }).catch(() => {
      // 初始化失败保持当前显示，拨动时会明确报错
    });
    this.cloudflareFix = s.cloudflareFix;
    this.browserRealUa = s.browserRealUa;
    this.secureDns = s.secureDns;
    this.browserReturnChain = s.browserReturnChain;
    this.maxThreads = s.maxThreads;
    this.maxParallelTasks = s.maxParallelTasks;
    this.takeoverConcurrency = s.takeoverConcurrency;
    this.wifiOnly = s.wifiOnly;
    this.speedLimitKBps = s.speedLimitKBps;
    this.speedLimitText = `${s.speedLimitKBps}`;
    this.autoResumeOnStart = s.autoResumeOnStart;
    this.backgroundKeepAlive = s.backgroundKeepAlive;
    this.autoTranscodeMp4 = s.autoTranscodeMp4;
    this.keepFolderStructure = s.keepFolderStructure;
    this.advanceDownloadMethod = s.advanceDownloadMethod;
    this.autoMoveOnComplete = s.autoMoveOnComplete;
    this.autoDownloadSubtitles = s.autoDownloadSubtitles;
    this.globalLimitOn = s.aria2MaxOverallDownloadLimitKBps > 0;
    this.globalLimitText = `${s.aria2MaxOverallDownloadLimitKBps > 0 ? s.aria2MaxOverallDownloadLimitKBps : 1024}`;
    this.categorizeByType = s.categorizeByType;
    this.autoUnzipZip = s.autoUnzipZip;
    this.downloadLocation = s.downloadLocation;
    this.refreshDownloadDirPath();
    this.siteLimits = [];
    for (const d of Object.keys(s.siteSpeedLimits)) {
      const item: SiteLimit = { domain: d, limit: s.siteSpeedLimits[d] };
      this.siteLimits.push(item);
    }
    this.adblockEnabled = s.adblockEnabled;
    this.blockPopups = s.blockPopups;
    this.cosmeticFilterEnabled = s.cosmeticFilterEnabled;
    this.customCosmeticRules = s.customCosmeticRules.slice();
    this.dataSaver = s.dataSaver;
    this.previewVideo = s.previewVideo;
    this.playVideoLandscape = s.playVideoLandscape;
    this.whitelist = s.adblockWhitelist.slice();
    this.customBlocked = AdBlocker.getInstance().customBlockedDomains.slice();
    this.blockedCount = AdBlocker.getInstance().getStats().blockedCount;
    this.themeMode = s.themeMode;
    this.immersive = s.immersive;
    this.followLightSensor = s.followLightSensor;
    Theme.onThemeChanged(this.themeListener);
    this.accentColor = s.accentColor;
    this.materialStrength = s.materialStrength;
    this.clipboardCheck = s.clipboardCheck;
    this.searchEngineName = s.searchEngineName;
    this.homepageUrl = s.homepageUrl;
    this.wxsphServerUrl = s.wxsphServerUrl;
    this.wxsphServerToken = s.wxsphServerToken;
    this.searchSuggestions = s.searchSuggestions;
    this.javascriptEnabled = s.javascriptEnabled;
    this.imagesEnabled = s.imagesEnabled;
    this.cookiesEnabled = s.cookiesEnabled;
    this.allowSelectionCopyPaste = s.allowSelectionCopyPaste;
    this.textSizePercent = s.textSizePercent;
    this.forceZoom = s.forceZoom;
    this.textReflow = s.textReflow;
    this.allowNewWindow = s.allowNewWindow;
    this.webDarkMode = s.webDarkMode;
    this.doNotTrack = s.doNotTrack;
    this.restoreTabsOnStart = s.restoreTabsOnStart;
    this.bottomAddressBar = s.bottomAddressBar;
    this.clearCookiesOnExit = s.clearCookiesOnExit;
    this.clearHistoryOnExit = s.clearHistoryOnExit;
    this.clearWebStorageOnExit = s.clearWebStorageOnExit;
    this.clearCacheOnExit = s.clearCacheOnExit;
    this.autoRetry = s.autoRetry;
    this.retryCount = s.retryCount;
    this.retryCountText = `${s.retryCount}`;
    this.networkSwitchReconnect = s.networkSwitchReconnect;
    this.retryIntervalSec = s.retryIntervalSec;
    this.retryIntervalText = `${s.retryIntervalSec}`;
    this.downloadTimeoutSec = s.downloadTimeoutSec;
    this.timeoutText = `${s.downloadTimeoutSec}`;
    this.deleteLinksAfterDays = s.deleteLinksAfterDays;
    this.deleteDaysText = `${s.deleteLinksAfterDays}`;
    this.deleteOnlyFinished = s.deleteOnlyFinished;
    this.notificationsEnabled = s.notificationsEnabled;
    this.showPersistentNotification = s.showPersistentNotification;
    this.playSoundOnComplete = s.playSoundOnComplete;
    this.vibrateOnComplete = s.vibrateOnComplete;
    this.sniffExtraTypes = s.sniffExtraTypes;
    this.closeTabAfterCapture = s.closeTabAfterCapture;
    this.capturePageTitle = s.capturePageTitle;
    this.smartDownload = s.smartDownload;
    this.filterSources = FilterSourceStore.getInstance().getSources();
    this.optOutComplete = NotificationOptOutStore.getInstance().isOptedOut(NotificationType.DOWNLOAD_COMPLETE);
    this.optOutFailed = NotificationOptOutStore.getInstance().isOptedOut(NotificationType.DOWNLOAD_FAILED);
    this.hostsDomains = FilterSourceStore.getInstance().getHostsDomains();
    // r751：载入完成拍基线；下载目录大小等进下载子菜单再统计
    this.baseline = this.currentValues();
    this.baselineReady = true;
    this.ensureDownloadDirSize();
    if (this.fixedSubMenu === 'browser') { this.browserRuleLoadPending = true; }
    if (this.fixedSubMenu === 'download' || this.fixedSubMenu === 'browser') {
      this.scheduleHeavyMount();
    }
  }

  /** r751：进下载子菜单时才统计目录大小（只统计一次，清理后刷新） */
  private ensureDownloadDirSize(): void {
    if (this.downloadDirSizeLoaded || this.effSubMenu() !== 'download') {
      return;
    }
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const size: number = MediaHelper.downloadDirSize(ctx);
      this.downloadDirSizeText = Settings.formatSizeText(size);
      this.downloadDirSizeLoaded = true;
    } catch (e) {
      // 统计失败下次进子菜单再试
    }
  }

  aboutToDisappear(): void {
    this.subAnimGen++; // r863 作废重分组/规则延后回调
    Theme.offThemeChanged(this.themeListener);
    // 任何退出方式（系统返回手势、侧滑、跳别的页面）都先安静保存一次兜底，
    // 文本框这类没接自动保存的改动就靠这一下（3.1.19 的教训：切了系统下载目录再回来又跳回应用专属）
    this.retryCount = this.normalizeInteger(this.retryCountText, -1, 100, 3);
    this.retryIntervalSec = this.normalizeInteger(this.retryIntervalText, 0, 3600, 5);
    this.downloadTimeoutSec = this.normalizeInteger(this.timeoutText, 1, 3600, 30);
    this.deleteLinksAfterDays = this.normalizeInteger(this.deleteDaysText, 0, 3650, 0);
    this.saveSettings(true).catch((e: Error) => {
      this.reportSaveFailure('退出时保存设置', e);
    });
  }

  /** 官方系统返回回调（左边缘侧滑 / 返回键都会走这里，仅 @Entry 页面生效）。
   * r214 的 onTouch 侧滑之所以在二级菜单里直接跳回下载列表，是因为系统返回手势
   * 本来就会弹页：onTouch 把 subMenu 置空后，系统照样 router.back()。只有 onBackPress
   * 返回 true 才能把这次返回消费掉、阻止弹页。二级菜单里回主菜单，主菜单里放行默认返回。 */
  /** 子菜单变化统一转场：进子页自右滑入、回主菜单自左滑入。
   * 与压栈子页（Aria2/定时/Drive/密码/站点/映射/日志/关于等走
   * HdsNavigation 系统转场，真机视频逐帧测得约 320ms）统一时长：
   * 此前页内子菜单（更多下载/语言/外观/搜索引擎/更多浏览器）260ms
   * 明显快一档，用户反馈速度不统一。先统一 320ms 后用户仍觉不一致：
   * 根因是位移只有 48vp+淡入，系统压栈是整页宽滑入不透明覆盖，
   * 同样 320ms 小位移体感快得多。改整页宽滑入（pageWidthVp）、
   * 不透明（opacity 恒 1），320ms EaseOut，进出同参数反向，与系统
   * 转场同形同速；同时滚动回顶，避免沿用主菜单滚动偏移导致子页
   * 从半屏叠现 */
  private onSubMenuChanged(): void { /* r863 页内切换已删，桥仅兼容清残留 */ }

  /** r863：压栈重页非首屏分组转场后空闲挂载（保留 r860 分帧+规则空闲触发） */
  private scheduleHeavyMount(): void {
    const gen: number = ++this.subAnimGen;
    this.subHeavyReady = false;
    setTimeout(() => {
      if (gen !== this.subAnimGen) { return; }
      const mountHeavy = (): void => {
        if (gen === this.subAnimGen) {
          this.subHeavyReady = true;
          this.maybeLoadBrowserRules(gen);
        }
      };
      const ctx = this.getUIContext();
      if (ctx !== undefined) {
        ctx.postFrameCallback(new SettingsFrameCallback(null, mountHeavy));
      } else {
        mountHeavy();
      }
    }, 340);
  }

  /** r860：规则加载等转场结束+重分组挂载后的空闲帧再触发，不压转场尾巴 */
  private maybeLoadBrowserRules(gen: number): void {
    if (!this.browserRuleLoadPending || this.effSubMenu() !== 'browser') {
      return;
    }
    this.browserRuleLoadPending = false;
    const load = (): void => {
      if (gen !== this.subAnimGen || this.effSubMenu() !== 'browser') {
        // 已离开浏览器设置：仍预加载规则（下次进入直接用），但不回写已离页列表
        FilterSourceStore.getInstance().ensureLoaded('browser-settings').catch(() => {});
        return;
      }
      FilterSourceStore.getInstance().ensureLoaded('browser-settings').then(() => {
        this.filterSources = FilterSourceStore.getInstance().getSources();
        this.hostsDomains = FilterSourceStore.getInstance().getHostsDomains();
      }).catch(() => {
        // 加载失败列表保持现状，添加/更新时会再报错
      });
    };
    const ctx = this.getUIContext();
    if (ctx !== undefined) {
      ctx.postFrameCallback(new SettingsFrameCallback(null, load));
    } else {
      load();
    }
  }

  onBackPress(): boolean { return false; } // r863 返回走压栈弹出

  build(): void {
    // r424：页签形态绑 TabScrollers.settings（宿主标题栏滚动联动），压栈
    // 形态传私有占位实例（行为与旧无控制器一致）
    Scroll(this.tabHosted ? TabScrollers.settings : this.localScroller) {
      Column() {
        if (this.fixedSubMenu !== '') {
          Column().width('100%').height(this.topInsetVp + 56) // r892 压栈子页避让返回钮行，节标题不与返回钮重叠
        } else if (this.tabHosted) {
          // r424：栏高占位（宿主标题栏关组件安全区后内容从 y=0 铺起，
          // 静止时把首行顶到栏下；滚动时随内容滑走、卡片钻到栏下）
          Column().width('100%').height(this.topInsetVp + 56)
        } else {
          // 顶部标题：主菜单“设置”，二级菜单显示子菜单名。
          // r290：子菜单返回按钮已按用户要求删除（连同 r262 为它配的右侧 40 宽平衡占位），
          // 退出子菜单走系统返回手势（onBackPress 已接管，见上方注释）。
          Row({ space: 8 }) {
            Text(this.effSubMenu() === '' ? '设置' : (this.effSubMenu() === 'download' ? '下载' : (this.effSubMenu() === 'browser' ? '浏览器' : (this.effSubMenu() === 'engine' ? '搜索引擎' : (this.effSubMenu() === 'language' ? '应用语言' : '外观')))))
              .fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1).textAlign(TextAlign.Center)
          }.padding({ left: 16, right: 16, top: Math.max(this.topInsetVp, 36) + 56, bottom: 12 })
        }

        if (this.effSubMenu() === '') {
          // ---- r254 主菜单：原版分组卡片样式 ----
          // 下载设置
          // r787：按使用频率重排——常用在前，清空（危险）放组内最后
          this.groupTitle('下载设置')
          Column() {
            // r874：更多下载设置移组内最后
            this.groupNavRow('定时下载', '', () => {
              NavStore.push('SchedulerPage');
            })
            this.groupNavRow('Aria2 配置', '', () => {
              NavStore.push('Aria2Settings');
            })
            this.groupNavRow('Google Drive', '', () => {
              NavStore.push('DriveBrowser');
            })
            this.groupNavRow('更多下载设置', '', () => {
              NavStore.push('SettingsDownload');
            })
          }.padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .backgroundColor(Theme.surface()).borderRadius(12)
          // 浏览器设置（原版第四组是账号管理/注销账号，本应用没有账号体系，按“不留假按钮”
          // 的要求不放该组；浏览器子菜单里的全部现有设置改由本组进入，不丢功能）
          this.groupTitle('浏览器设置')
          Column() {
            // r874：更多浏览器设置移组内最后
            this.groupNavRow('搜索引擎', this.searchEngineName, () => {
              NavStore.push('SettingsEngine');
            })
            this.groupNavRow('按站点设置', '', () => {
              NavStore.push('SiteSettingsList');
            })
            this.groupNavRow('更多浏览器设置', '', () => {
              NavStore.push('SettingsBrowser');
            })
          }.padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .backgroundColor(Theme.surface()).borderRadius(12)
          // 界面效果
          this.groupTitle('界面效果')
          Column() {
            // r409：应用语言与其他 nav 行一样带真 chevron，进 'language' 子页
            // （应用无内置语言包，子页如实只有「跟随系统」一项且为当前选中）
            this.groupNavRow('外观模式', this.themeModeLabel(), () => {
              NavStore.push('SettingsAppearance');
            })
            this.groupNavRow('应用语言', '跟随系统', () => {
              NavStore.push('SettingsLanguage');
            })
          }.padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .backgroundColor(Theme.surface()).borderRadius(12)
          // ---- 其他：日志 + 关于（版本更新按钮已删；r232：关于页之前没入口，versionCode 看不到，补上） ----
          this.groupTitle('其他')
          Row({ space: 8 }) {
            Button('日志').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
              NavStore.push('Logs');
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())
            Button('关于').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
              NavStore.push('About');
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())
            Button('交流群').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(async () => {
              // r870：复制群号（不跳 QQ，避免假按钮/无 scheme 保障）
              try {
                const data: pasteboard.PasteData =
                  pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, '1107510036');
                await pasteboard.getSystemPasteboard().setData(data);
                promptAction.showToast({ message: '群号已复制：1107510036' });
              } catch (e) {
                promptAction.showToast({ message: '复制失败，群号 1107510036' });
              }
            }).backgroundColor(Theme.glass()).fontColor(Theme.text())
          }.padding({ top: 8, bottom: 8 })
        } else if (this.effSubMenu() === 'download') {
        Text('并发与速度').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column({ space: 8 }) {
          // r781：三按钮一排、标题精简（说明在下方保留）
          Row({ space: 8 }) {
            Column({ space: 6 }) {
              Text('线程数').fontSize(14).fontColor(Theme.text()).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Button(`${this.maxThreads}`).width('100%').height(40).padding({ left: 12, right: 12 }).borderRadius(20)
                .border({ width: 1, color: Theme.controlBorder() })
                .fontSize(16)/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).onClick(() => {
                  this.openSettingsMenu('threads', ['1', '2', '3', '4', '5', '6', '7', '8'], `${this.maxThreads}`, (item: string) => {
                    this.maxThreads = parseInt(item, 10);
                    this.autoSave();
                  });
                })
                .onAreaChange((oldArea: Area, newArea: Area) => {
                  this.trackMenuAnchor('threads', newArea);
                })
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            Column({ space: 6 }) {
              Text('任务数').fontSize(14).fontColor(Theme.text()).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Button(`${this.maxParallelTasks}`).width('100%').height(40).padding({ left: 12, right: 12 }).borderRadius(20)
                .border({ width: 1, color: Theme.controlBorder() })
                .fontSize(16)/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).onClick(() => {
                  this.openSettingsMenu('parallel', ['1', '2', '3', '4', '5'], `${this.maxParallelTasks}`, (item: string) => {
                    this.maxParallelTasks = parseInt(item, 10);
                    this.autoSave();
                  });
                })
                .onAreaChange((oldArea: Area, newArea: Area) => {
                  this.trackMenuAnchor('parallel', newArea);
                })
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            Column({ space: 6 }) {
              Text('接管并发').fontSize(14).fontColor(Theme.text()).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Button(`${this.takeoverConcurrency}`).width('100%').height(40).padding({ left: 12, right: 12 }).borderRadius(20)
                .border({ width: 1, color: Theme.controlBorder() })
                .fontSize(16)/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).onClick(() => {
                  this.openSettingsMenu('takeover', ['2', '4', '8', '12'], `${this.takeoverConcurrency}`, (item: string) => {
                    this.takeoverConcurrency = parseInt(item, 10);
                    this.autoSave();
                  });
                })
                .onAreaChange((oldArea: Area, newArea: Area) => {
                  this.trackMenuAnchor('takeover', newArea);
                })
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          }.width('100%').alignItems(VerticalAlign.Top)
          Text('门禁接管并发是被 TLS 指纹门拦的站点走直拉接管时的分片并发（起步与上限，默认 8）；慢速会自动降并发，遇 429/503 降至 4 路退避重试，恢复后逐步升回。普通站点下载不受影响。')
            .fontSize(12).fontColor(Theme.muted())
          Text('超出“任务数”的任务会排队，前面的下完自动开始。线程数与任务数越大速度越快，手机也越热；想省电就调到 2 和 1。')
            .fontSize(12).fontColor(Theme.muted())
          Text('网络与后台').fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 12, bottom: 4 }) // r873
          this.toggleRow('仅 Wi-Fi 下载', this.wifiOnly, (v: boolean) => {
            this.wifiOnly = v;
          })
          this.toggleRow('启动时自动继续未完成的下载', this.autoResumeOnStart, (v: boolean) => {
            this.autoResumeOnStart = v;
          })
          this.toggleRow('后台保活（切到后台继续下载）', this.backgroundKeepAlive, (v: boolean) => {
            this.backgroundKeepAlive = v;
          })
          Text('保存与整理').fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 12, bottom: 4 }) // r873
          Text('下载位置').fontSize(15).fontColor(Theme.text())
          Text('系统“下载”目录（文件管理器“下载”里直接可见）').fontSize(15).fontColor(Theme.text())
          Text('下载文件保存在系统 Download/OneDM（文件管理只显示一份），视频和图片同时登记到系统相册').fontSize(12).fontColor(Theme.muted())
          // r491：下载后按类型分类（只作用于新完成的文件，历史文件不搬动）
          this.toggleRow('下载后按类型分类（移入 视频/图片/音频/文档/压缩包/其他 子文件夹）', this.categorizeByType, (v: boolean) => {
            this.categorizeByType = v;
          })
          Text('完成后处理').fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 12, bottom: 4 }) // r873
          this.toggleRow('下载完成后自动转 MP4', this.autoTranscodeMp4, (v: boolean) => {
            this.autoTranscodeMp4 = v;
          })
          // r185 M-41：保持文件夹结构下载
          this.toggleRow('保持文件夹结构下载（按链接路径建子文件夹）', this.keepFolderStructure, (v: boolean) => {
            this.keepFolderStructure = v;
          })
          // r187 M-43：高级下载方式
          this.toggleRow('高级下载方式（分片排队逐个下载，可能多用流量）', this.advanceDownloadMethod, (v: boolean) => {
            this.advanceDownloadMethod = v;
          })
          // r938 删假开关：成品只一份无条件统一 Download/OneDM
          // r192 M-53：字幕自动随片下载
          this.toggleRow('字幕自动随片下载（抓取视频时同页的字幕文件一起下）', this.autoDownloadSubtitles, (v: boolean) => {
            this.autoDownloadSubtitles = v;
          })
          Text('非 MP4 的视频下完自动转成 MP4，并删除原文件；转码失败保留原文件。').fontSize(12).fontColor(Theme.muted())
          // r491：全局下载限速（经 Aria2 通道下发 max-overall-download-limit，
          // 与 Aria2 设置页的同名字段是同一个值；对新启动的下载生效）
          // r491：下载后自动解压 ZIP（文案写明只做 ZIP）
          this.toggleRow('下载后自动解压 ZIP（仅 .zip，解压到同名文件夹）', this.autoUnzipZip, (v: boolean) => {
            this.autoUnzipZip = v;
          })
          this.toggleRow('下载限速', this.globalLimitOn, (v: boolean) => {
            this.globalLimitOn = v;
          })
          if (this.globalLimitOn) {
            Text('全局限速（KB/s）').fontSize(15).fontColor(Theme.text())
            TextInput({ text: this.globalLimitText, placeholder: '1024' }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
              .type(InputType.Number)
              .onChange((value: string) => {
                this.globalLimitText = value;
              })
              .onSubmit(() => {
                this.autoSave();
              })
            Text('对新启动的下载生效；单个任务的限速在任务长按菜单或详情页里设置。').fontSize(12).fontColor(Theme.muted())
          }
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        if (this.subHeavyReady) {
        Text('嗅探').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          Text('附加嗅探文件类型（逗号分隔，如 mp3,flac,zip）').fontSize(15).fontColor(Theme.text())
          TextInput({ text: this.sniffExtraTypes, placeholder: 'mp3,flac,zip' }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
            .onChange((value: string) => {
              this.sniffExtraTypes = value;
            })
            .onSubmit(() => {
              this.autoSave();
            })
          this.toggleRow('抓取链接后关闭标签页', this.closeTabAfterCapture, (v: boolean) => {
            this.closeTabAfterCapture = v;
          })
          this.toggleRow('嗅探时同时记页面标题', this.capturePageTitle, (v: boolean) => {
            this.capturePageTitle = v;
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)
        Text('自动接管').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.toggleRow('其他应用分享/发来的下载链接自动用本应用下载', this.smartDownload, (v: boolean) => {
            this.smartDownload = v;
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)


        Text('通知').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.toggleRow('下载通知', this.notificationsEnabled, (v: boolean) => {
            this.notificationsEnabled = v;
          })
          this.toggleRow('下载时常驻进度通知', this.showPersistentNotification, (v: boolean) => {
            this.showPersistentNotification = v;
          })
          this.toggleRow('下载完成提示音', this.playSoundOnComplete, (v: boolean) => {
            this.playSoundOnComplete = v;
          })
          this.toggleRow('下载完成震动', this.vibrateOnComplete, (v: boolean) => {
            this.vibrateOnComplete = v;
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('通知退订').fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          Text('退订后这类通知永久不再弹出（对应原 1DM 的通知退订）。').fontSize(12).fontColor(Theme.muted())
          this.toggleRow('不再显示下载完成通知', this.optOutComplete, (v: boolean) => {
            this.optOutComplete = v;
            NotificationOptOutStore.getInstance().setOptedOut(NotificationType.DOWNLOAD_COMPLETE, v);
          })
          this.toggleRow('不再显示下载失败通知', this.optOutFailed, (v: boolean) => {
            this.optOutFailed = v;
            NotificationOptOutStore.getInstance().setOptedOut(NotificationType.DOWNLOAD_FAILED, v);
          })
          // r373：「不再显示新版本提醒」已按用户决定删除——全应用从无新版本
          // 提醒的发出方（无应用内更新服务器），该开关无可退订对象、属死开关。
          // NotificationOptOutStore 里的 UPDATE_AVAILABLE 条目保留（无害，
          // 旧备份恢复兼容），只是设置页不再有这一行。
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('剪贴板与存储').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column({ space: 8 }) {
          this.toggleRow('打开应用时提示剪贴板链接', this.clipboardCheck, (v: boolean) => {
            this.clipboardCheck = v;
          })
          Text(`下载目录占用：${this.downloadDirSizeText}`).fontSize(13).fontColor(Theme.muted())
          Row({ space: 8 }) {
            Button('清理临时文件').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
              this.cleanTemp();
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())
          }
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('重试与清理').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column({ space: 12 }) {
          this.toggleRow('下载失败自动重试', this.autoRetry, (v: boolean) => {
            this.autoRetry = v;
          })
          this.toggleRow('切网自动重连', this.networkSwitchReconnect, (v: boolean) => {
            this.networkSwitchReconnect = v;
          })
          Text('自动重试次数（0=不重试，-1=无限）').fontSize(15).fontColor(Theme.text())
          TextInput({ text: this.retryCountText, placeholder: '3' }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
            .onChange((value: string) => {
              this.retryCountText = value;
            })
            .onSubmit(() => {
              this.retryCount = this.normalizeInteger(this.retryCountText, -1, 100, 3);
              this.retryCountText = this.retryCount.toString();
              this.autoSave();
            })
            .onBlur(() => { this.retryCount = this.normalizeInteger(this.retryCountText, -1, 100, 3); this.retryCountText = this.retryCount.toString(); this.autoSave(); })
          Text('重试间隔（秒）').fontSize(15).fontColor(Theme.text())
          TextInput({ text: this.retryIntervalText, placeholder: '5' }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
            .onChange((value: string) => {
              this.retryIntervalText = value;
            })
            .onSubmit(() => {
              this.retryIntervalSec = this.normalizeInteger(this.retryIntervalText, 0, 3600, 5);
              this.retryIntervalText = this.retryIntervalSec.toString();
              this.autoSave();
            })
            .onBlur(() => { this.retryIntervalSec = this.normalizeInteger(this.retryIntervalText, 0, 3600, 5); this.retryIntervalText = this.retryIntervalSec.toString(); this.autoSave(); })
          Text('下载超时（秒）').fontSize(15).fontColor(Theme.text())
          TextInput({ text: this.timeoutText, placeholder: '30' }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
            .onChange((value: string) => {
              this.timeoutText = value;
            })
            .onSubmit(() => {
              this.downloadTimeoutSec = this.normalizeInteger(this.timeoutText, 1, 3600, 30);
              this.timeoutText = this.downloadTimeoutSec.toString();
              this.autoSave();
            })
            .onBlur(() => { this.downloadTimeoutSec = this.normalizeInteger(this.timeoutText, 1, 3600, 30); this.timeoutText = this.downloadTimeoutSec.toString(); this.autoSave(); })
          Text('N 天后自动删除旧下载记录（0 = 不删）').fontSize(15).fontColor(Theme.text())
          TextInput({ text: this.deleteDaysText, placeholder: '0' }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
            .onChange((value: string) => {
              this.deleteDaysText = value;
            })
            .onSubmit(() => {
              this.deleteLinksAfterDays = this.normalizeInteger(this.deleteDaysText, 0, 3650, 0);
              this.deleteDaysText = this.deleteLinksAfterDays.toString();
              this.autoSave();
            })
            .onBlur(() => { this.deleteLinksAfterDays = this.normalizeInteger(this.deleteDaysText, 0, 3650, 0); this.deleteDaysText = this.deleteLinksAfterDays.toString(); this.autoSave(); })
          this.toggleRow('只删除已完成的旧记录', this.deleteOnlyFinished, (v: boolean) => {
            this.deleteOnlyFinished = v;
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        }
        // r872 数据管理（危险区垫底，清空任务数据唯一入口由主页下沉至此）
        Text('数据管理').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        Column() {
          this.groupNavRow('清空任务数据', '', () => {
            this.confirmClearTasks();
          })
        }.padding({ left: 16, right: 16, top: 8, bottom: 8 }).backgroundColor(Theme.surface()).borderRadius(12)
        } else if (this.effSubMenu() === 'browser') {
        // r871：无痕/密码/域名映射自主页移入更多浏览器设置，功能与跳转不变
        Text('隐私与映射').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
            // r374 诊断：直连构建（绕开 toggleRow 的 @Builder 传值跳），布局与
            // toggleRow 输出逐项一致；回调加 ToggleDiag 日志。
            Column() {
              Row() {
                Text('无痕模式默认开启').layoutWeight(1).fontColor(Theme.text())
                Toggle({ type: ToggleType.Switch, isOn: this.incognitoDefault })
                  .onChange((v: boolean) => {
                    logInfo('ToggleDiag inline 无痕模式默认开启 -> ' + v);
                    this.incognitoDefault = v;
                    this.autoSave();
                  })
              }.padding({ top: 6, bottom: 6 })
              Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)')
            }
          this.toggleRow('保存网站密码', this.savePasswords, (v: boolean) => {
            this.savePasswords = v;
          })
            this.groupNavRow('密码管理', '', () => {
              NavStore.push('Passwords');
            })
            this.groupNavRow('域名→App 映射', '', () => {
              NavStore.push('UrlAppMapping');
            })
            // r926：复制元宝 Cookie 到剪贴板，供用户粘贴到 Cloudflare Worker
            // 的 YUANBAO_COOKIE secret；cookie 值不进日志。
            this.groupNavRow('复制元宝 Cookie', '', () => {
              this.copyYuanbaoCookie();
            })
        }.padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .backgroundColor(Theme.surface()).borderRadius(12)
        // r951：解析服务器入口恢复显示（用户要求加回）。填自己的解析
        // 服务器地址+令牌后启用服务器解析（与本地并行竞速）；不填
        // （清空）则只走本地解析。保存走既有 autoSave/settings 链。
        Text('解析服务器').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column({ space: 12 }) {
          Text('默认地址免令牌可用：抖音/小红书/推特/直播同时走服务器与本地竞速（服务器每 IP 限流），B站/视频号只走本地。填入令牌后全平台走服务器竞速；清空地址则只走本地解析。')
            .fontSize(13).fontColor(Theme.muted())
          Text('服务器地址').fontSize(15).fontColor(Theme.text())
          TextInput({ text: this.wxsphServerUrl, placeholder: 'https://你的解析服务器地址' })
            .backgroundColor(Theme.inputBg()).height(44).borderRadius(22)
            .padding({ left: 16, right: 16 })
            .onChange((value: string) => {
              this.wxsphServerUrl = value;
            })
            .onSubmit(() => {
              this.autoSave();
            })
            .onBlur(() => {
              this.autoSave();
            })
          Text('访问令牌').fontSize(15).fontColor(Theme.text())
          TextInput({ text: this.wxsphServerToken, placeholder: '服务器访问令牌' })
            .backgroundColor(Theme.inputBg()).height(44).borderRadius(22)
            .padding({ left: 16, right: 16 })
            .onChange((value: string) => {
              this.wxsphServerToken = value;
            })
            .onSubmit(() => {
              this.autoSave();
            })
            .onBlur(() => {
              this.autoSave();
            })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
        .alignItems(HorizontalAlign.Start)
        Text('主页与搜索').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column({ space: 12 }) {
          // 搜索引擎的切换挪到浏览器顶部输入框旁的按钮里（r115），这里不再放一排引擎按钮
          this.toggleRow('搜索建议', this.searchSuggestions, (v: boolean) => {
            this.searchSuggestions = v;
          })
          Text('主页地址').fontSize(15).fontColor(Theme.text())
          TextInput({ text: this.homepageUrl }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
            .onChange((value: string) => {
              this.homepageUrl = value;
            })
            .onSubmit(() => {
              this.autoSave();
            })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('标签页与地址栏').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.toggleRow('启动时恢复上次打开的标签页', this.restoreTabsOnStart, (v: boolean) => {
            this.restoreTabsOnStart = v;
          })
          // r179 M-18：允许新窗口
          this.toggleRow('允许新窗口（新窗口链接在新标签页打开）', this.allowNewWindow, (v: boolean) => {
            this.allowNewWindow = v;
          })
          this.toggleRow('地址栏放底部', this.bottomAddressBar, (v: boolean) => {
            this.bottomAddressBar = v;
          })
          // 交接、恢复后侧滑逐级退链；关 = 只恢复当前页、侧滑直接回首页
          this.toggleRow('回程带回历史链', this.browserReturnChain, (v: boolean) => {
            this.browserReturnChain = v;
          })
          this.toggleRow('默认桌面模式', this.desktopModeDefault, (v: boolean) => {
            this.desktopModeDefault = v;
          })
          // r373：原“需重启浏览器生效”注已删——该说法不实（设置此前无人读），
          // 且本版 BrowserLite 已接回页同步，改完回浏览器即时生效、无需重启。
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('网页内容').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.toggleRow('允许 JavaScript', this.javascriptEnabled, (v: boolean) => {
            this.javascriptEnabled = v;
          })
          this.toggleRow('加载图片', this.imagesEnabled, (v: boolean) => {
            this.imagesEnabled = v;
          })
          // r180 M-17：数据节省（全局）
          this.toggleRow('数据节省（不加载图片 + 下载发省流信号）', this.dataSaver, (v: boolean) => {
            this.dataSaver = v;
          })
          // r181 M-09：页内视频预览
          Text('视频与阅读').fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 12, bottom: 4 }) // r873
          this.toggleRow('页内视频预览（抓取到的视频可直接预览播放）', this.previewVideo, (v: boolean) => {
            this.previewVideo = v;
          })
          // r181 M-10：视频横屏播放
          this.toggleRow('视频横屏播放（网页视频全屏时自动转横屏）', this.playVideoLandscape, (v: boolean) => {
            this.playVideoLandscape = v;
          })
          this.toggleRow('允许 Cookie', this.cookiesEnabled, (v: boolean) => {
            this.cookiesEnabled = v;
          })
          // r182 M-24：允许复制粘贴选择（全局）
          this.toggleRow('允许复制粘贴选择（强制允许文字选择与右键菜单）', this.allowSelectionCopyPaste, (v: boolean) => {
            this.allowSelectionCopyPaste = v;
          })
          this.toggleRow('强制缩放（允许网页缩放）', this.forceZoom, (v: boolean) => {
            this.forceZoom = v;
          })
          // r179 M-07：文字重排
          this.toggleRow('文字重排（窄屏自动放大过小文字）', this.textReflow, (v: boolean) => {
            this.textReflow = v;
          })
          // r192 M-70：文字大小设置入口（字段与 .textZoomRatio() 早就接好，设置页一直没有改的地方）
          Row({ space: 8 }) {
            Text('文字大小').fontSize(15).fontColor(Theme.text()).layoutWeight(1)
            Button(`${this.textSizePercent}%`).height(40).padding({ left: 18, right: 18 }).borderRadius(20).fontSize(13)
              .border({ width: 1, color: Theme.controlBorder() })
              .fontSize(16)/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).onClick(() => {
                this.openSettingsMenu('textSize', ['50%', '75%', '100%', '125%', '150%', '175%', '200%'], `${this.textSizePercent}%`, (item: string) => {
                  this.textSizePercent = parseInt(item.replace('%', ''), 10);
                  this.autoSave();
                });
              })
              .onAreaChange((oldArea: Area, newArea: Area) => {
                this.trackMenuAnchor('textSize', newArea);
              })
          }.width('100%').padding({ top: 6, bottom: 6 })
          this.toggleRow('网页深色模式', this.webDarkMode, (v: boolean) => {
            this.webDarkMode = v;
          })
          this.toggleRow('发送 Do Not Track（仅下载请求）', this.doNotTrack, (v: boolean) => {
            this.doNotTrack = v;
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        if (this.subHeavyReady) {
        Text('广告拦截').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.toggleRow('广告拦截', this.adblockEnabled, (v: boolean) => {
            this.adblockEnabled = v;
          })
          this.toggleRow('拦截弹窗', this.blockPopups, (v: boolean) => {
            this.blockPopups = v;
          })
          // r180 M-06：化妆品过滤器
          this.toggleRow('化妆品过滤器（隐藏广告元素）', this.cosmeticFilterEnabled, (v: boolean) => {
            this.cosmeticFilterEnabled = v;
          })
          Text('自定义隐藏规则（CSS 选择器，如 .ad-banner、#popup）').fontSize(15).fontColor(Theme.text())
          Row({ space: 8 }) {
            TextInput({ placeholder: 'CSS 选择器，如 .ad-banner', text: this.customCosmeticInput }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
              .layoutWeight(1)
              .height(40)
              .onChange((value: string) => {
                this.customCosmeticInput = value;
              })
            Button('添加').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).onClick(() => {
              const d: string = this.customCosmeticInput.trim();
              if (d.length > 0 && !this.customCosmeticRules.includes(d)) {
                this.customCosmeticRules = [...this.customCosmeticRules, d];
                this.customCosmeticInput = '';
                this.autoSave();
              }
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}
          ForEach(this.customCosmeticRules, (rule: string) => {
            Row() {
              Text(rule).layoutWeight(1).fontColor(Theme.text())
              Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).onClick(() => {
                this.customCosmeticRules = this.customCosmeticRules.filter((x) => x !== rule);
                this.autoSave();
              })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}.padding({ top: 4 })
          })
          Text(`本次启动已拦截 ${this.blockedCount} 个广告请求`).fontSize(13).fontColor(Theme.muted())
          Text('白名单（这些站不拦截）').fontSize(15).fontColor(Theme.text())
          Row({ space: 8 }) {
            TextInput({ placeholder: '域名，如 example.com', text: this.whitelistDomain }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
              .layoutWeight(1)
              .height(40)
              .onChange((value: string) => {
                this.whitelistDomain = value;
              })
            Button('添加').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).onClick(() => {
              const d: string = this.whitelistDomain.trim().toLowerCase();
              if (d.length > 0 && !this.whitelist.includes(d)) {
                this.whitelist = [...this.whitelist, d];
                this.whitelistDomain = '';
                this.autoSave();
              }
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}
          ForEach(this.whitelist, (domain: string) => {
            Row() {
              Text(domain).layoutWeight(1).fontColor(Theme.text())
              Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).onClick(() => {
                this.whitelist = this.whitelist.filter((x) => x !== domain);
                this.autoSave();
              })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}.padding({ top: 4 })
          })
          Text('自定义拦截域名').fontSize(15).fontColor(Theme.text())
          Row({ space: 8 }) {
            TextInput({ placeholder: '域名，如 ads.example.com', text: this.customBlockDomain }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
              .layoutWeight(1)
              .height(40)
              .onChange((value: string) => {
                this.customBlockDomain = value;
              })
            Button('添加').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).onClick(() => {
              const d: string = this.customBlockDomain.trim().toLowerCase();
              if (d.length > 0 && !this.customBlocked.includes(d)) {
                this.customBlocked = [...this.customBlocked, d];
                this.customBlockDomain = '';
                this.autoSave();
              }
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}
          ForEach(this.customBlocked, (domain: string) => {
            Row() {
              Text(domain).layoutWeight(1).fontColor(Theme.text())
              Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).onClick(() => {
                this.customBlocked = this.customBlocked.filter((x) => x !== domain);
                this.autoSave();
              }).systemMaterial(Theme.material())
            }.padding({ top: 4 })
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('拦截规则源与 Hosts').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          Text('规则源订阅（过滤规则列表地址，如 EasyList/AdGuard 的域名规则）').fontSize(15).fontColor(Theme.text())
          Row({ space: 8 }) {
            TextInput({ placeholder: '规则列表地址', text: this.filterSourceUrl }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
              .layoutWeight(1)
              .height(40)
              .onChange((value: string) => {
                this.filterSourceUrl = value;
              })
            Button('添加并更新').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).onClick(async () => {
              const url: string = this.filterSourceUrl.trim();
              if (url.length === 0) {
                return;
              }
              try {
                const count: number = await FilterSourceStore.getInstance().addSource(url);
                this.filterSources = FilterSourceStore.getInstance().getSources();
                // r751：成功且输入未被改动才清空，等待期间输入的新地址不丢
                if (this.filterSourceUrl.trim() === url) {
                  this.filterSourceUrl = '';
                }
                promptAction.showToast({ message: count > 0 ? `已添加规则源，新增 ${count} 条规则` : '添加失败或无新规则' });
              } catch (e) {
                this.filterSources = FilterSourceStore.getInstance().getSources();
                promptAction.showToast({ message: `添加规则源失败: ${(e as Error).message || ''}` });
              }
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}
          ForEach(this.filterSources, (src: FilterSource) => {
            Row() {
              Column() {
                Text(src.name).fontSize(14).fontColor(Theme.text()).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(`${src.ruleCount} 条规则 · ${src.url}`).fontSize(12).fontColor(Theme.muted()).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }.layoutWeight(1).alignItems(HorizontalAlign.Start)
              Toggle({ type: ToggleType.Switch, isOn: src.enabled })
                .onChange(async (v: boolean) => {
                  await FilterSourceStore.getInstance().setSourceEnabled(src.url, v);
                  this.filterSources = FilterSourceStore.getInstance().getSources();
                })
              Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).onClick(async () => {
                await FilterSourceStore.getInstance().removeSource(src.url);
                this.filterSources = FilterSourceStore.getInstance().getSources();
              })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}.padding({ top: 4 })
          })
          Row({ space: 8 }) {
            Button('更新全部规则源').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(async () => {
              const count: number = await FilterSourceStore.getInstance().updateAllSources();
              this.filterSources = FilterSourceStore.getInstance().getSources();
              promptAction.showToast({ message: `规则源已更新，新增 ${count} 条规则` });
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())
        Button('手动过滤规则').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
              NavStore.push('ManualFilters');
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}.margin({ top: 8 })
          Text('Hosts 拦截（自己维护的拦截域名）').fontSize(15).fontColor(Theme.text())
          Row({ space: 8 }) {
            TextInput({ placeholder: '域名，如 ads.example.com', text: this.hostsDomain }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22).padding({ left: 16, right: 16 })
              .layoutWeight(1)
              .onChange((value: string) => {
                this.hostsDomain = value;
              })
            Button('添加').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).onClick(async () => {
              const d: string = this.hostsDomain.trim().toLowerCase();
              if (d.length === 0) {
                return;
              }
              await FilterSourceStore.getInstance().addHostsDomain(d);
              this.hostsDomains = FilterSourceStore.getInstance().getHostsDomains();
              this.hostsDomain = '';
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())}
          ForEach(this.hostsDomains, (domain: string) => {
            Row() {
              Text(domain).layoutWeight(1).fontColor(Theme.text())
              Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).onClick(async () => {
                await FilterSourceStore.getInstance().removeHostsDomain(domain);
                this.hostsDomains = FilterSourceStore.getInstance().getHostsDomains();
              }).systemMaterial(Theme.material())
            }.padding({ top: 4 })
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('嗅探').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.toggleRow('视频嗅探', this.sniffEnabled, (v: boolean) => {
            this.sniffEnabled = v;
          })
          this.toggleRow('嗅探提前注入（页面开始就装钩子，少漏抢跑的流）', this.sniffEarlyInject, (v: boolean) => {
            this.sniffEarlyInject = v;
          })
          this.toggleRow('接口正文挖流（从 JSON/HTML 响应里提前挖视频地址）', this.sniffBodyMine, (v: boolean) => {
            this.sniffBodyMine = v;
          })
          this.toggleRow('入队前探测候选（验证真实类型/大小）', this.sniffProbeOnEnqueue, (v: boolean) => {
            this.sniffProbeOnEnqueue = v;
          })
          this.toggleRow('广告源头拦截（拦高置信广告域名，默认关）', this.sniffAdSourceBlock, (v: boolean) => {
            this.sniffAdSourceBlock = v;
          })
          this.toggleRow('MSE 加密流提示（没嗅到明文清单时提示会话旁听）', this.sniffMseHint, (v: boolean) => {
            this.sniffMseHint = v;
          })
          // r751：强力嗅探入口（原在油猴页）——保存成功才提示，失败回滚开关并报错
          Column() {
            Row() {
              Column() {
                Text('强力嗅探模式').fontColor(Theme.text())
                Text('主文档经代发剥离 CSP/X-Frame-Options，刷新页面生效').fontSize(12).fontColor(Theme.muted())
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.strongSniff })
                .onChange((on: boolean) => {
                  this.strongSniff = on;
                  StrongSniffStore.getInstance().setStrongSniff(on).then(() => {
                    promptAction.showToast({ message: on ? '强力嗅探已开，刷新页面生效' : '强力嗅探已关' });
                  }).catch((e: Error) => {
                    this.strongSniff = StrongSniffStore.getInstance().strongSniff;
                    promptAction.showToast({ message: `强力嗅探设置保存失败：${e.message || ''}` });
                  });
                })
            }.padding({ top: 6, bottom: 6 })
            Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)')
          }
          Text('网络与兼容').fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 12, bottom: 4 }) // r873
          this.toggleRow('浏览器使用系统 UA（默认关；Cloudflare 验证页会自动开）', this.browserRealUa, (v: boolean) => {
            this.browserRealUa = v;
          })
          this.toggleRow('修复 Cloudflare 验证问题（改 Chrome 版本号）', this.cloudflareFix, (v: boolean) => {
            this.cloudflareFix = v;
          })
          this.toggleRow('安全 DNS（DoH，绕开域名被拦/被污染导致的连接被拒绝）', this.secureDns, (v: boolean) => {
            this.secureDns = v;
          })
          Text('打开后网页的域名解析改走 HTTPS（阿里公共 DoH），可以解决一部分“网页打开失败：ERR_CONNECTION_REFUSED”：' +
            '这类失败多半是域名被本地网络/运营商/系统风险库拦掉、解析到了错误地址。' +
            '改完返回浏览器即生效；如果换成 DoH 后某些国内站点变慢，把它关掉即可。')
            .fontSize(12)
            .fontColor(Theme.muted())
          // r472：回程历史链开关——开（默认）= 点 ↓ 时把网页内后退链一并
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('退出时清除').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.toggleRow('退出时清除 Cookie', this.clearCookiesOnExit, (v: boolean) => {
            this.clearCookiesOnExit = v;
          })
          this.toggleRow('退出时清除历史', this.clearHistoryOnExit, (v: boolean) => {
            this.clearHistoryOnExit = v;
          })
          this.toggleRow('退出时清除网页存储', this.clearWebStorageOnExit, (v: boolean) => {
            this.clearWebStorageOnExit = v;
          })
          // r182 M-26：退出时清除缓存
          this.toggleRow('退出时清除缓存', this.clearCacheOnExit, (v: boolean) => {
            this.clearCacheOnExit = v;
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('立即清除数据').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Button('清除缓存').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).layoutWeight(1).onClick(() => {
              try {
                webview.WebviewController.removeAllCache(true);
                promptAction.showToast({ message: '缓存已清除' });
              } catch (e) {
                promptAction.showToast({ message: '清除缓存失败' });
              }
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())
        Button('清除 Cookie').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).layoutWeight(1).onClick(() => {
              try {
                webview.WebCookieManager.clearAllCookies();
                promptAction.showToast({ message: 'Cookie 已清除' });
              } catch (e) {
                promptAction.showToast({ message: '清除 Cookie 失败' });
              }
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())
          }
          Row({ space: 8 }) {
            Button('清除历史').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).layoutWeight(1).onClick(() => {
              HistoryStore.getInstance().clear().then(() => {
                promptAction.showToast({ message: '历史已清除' });
              }).catch(() => {
                promptAction.showToast({ message: '清除历史失败' });
              });
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())
        Button('清除网页存储').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13).layoutWeight(1).onClick(() => {
              try {
                webview.WebStorage.deleteAllData();
                promptAction.showToast({ message: '网页存储已清除' });
              } catch (e) {
                promptAction.showToast({ message: '清除网页存储失败' });
              }
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text())
          }
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)
        }
        } else if (this.effSubMenu() === 'engine') {
        // r376：搜索引擎专用选择页（主菜单「搜索引擎」行此前误进 'browser' 子菜单，用户纠正）。
        // 引擎清单复用 SettingsStore 的 SEARCH_ENGINES（与浏览器顶栏切换同一份），
        // 点选即写 searchEngineName + autoSave 落盘；沿用外观页选择器“留在本页、
        // 选中只靠蓝字”的口径，另加右侧蓝色对勾标明当前项。
        Text('搜索引擎').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          ForEach(SEARCH_ENGINES, (engine: SearchEngine) => {
            this.engineRow(engine)
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)
        } else if (this.effSubMenu() === 'language') {
        // r409：应用语言子页。应用没有内置语言包，语言只有「跟随系统」一项
        // 且为当前选中——照 engine 页骨架如实呈现（蓝字 + 蓝对勾、无点击），
        // 不造假选项、不加说明文字。
        Text('应用语言').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          Row({ space: 8 }) {
            Text('跟随系统').layoutWeight(1).fontColor('#007AFF')
            SymbolGlyph($r('sys.symbol.checkmark')).fontSize(18).fontColor(['#007AFF'])
          }.padding({ top: 6, bottom: 6 })
          Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)')
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)
        } else if (this.effSubMenu() === 'appearance') {
        Text('外观模式').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          Row({ space: 8 }) {
            Button('浅色').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13)
              /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass())
              .fontColor(this.themeMode === 'light' ? '#007AFF' : Theme.text())
              .onClick(() => { this.themeMode = 'light'; this.autoSave(); })
            Button('深色').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13)
              /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass())
              .fontColor(this.themeMode === 'dark' ? '#007AFF' : Theme.text())
              .onClick(() => { this.themeMode = 'dark'; this.autoSave(); })
            Button('跟随系统').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(13)
              /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass())
              .fontColor(this.themeMode === 'system' ? '#007AFF' : Theme.text())
              .onClick(() => { this.themeMode = 'system'; this.autoSave(); })
          }
          Text(`当前：${this.themeMode === 'light' ? '浅色' : (this.themeMode === 'dark' ? '深色' : '跟随系统')}`).fontSize(13).fontColor(Theme.muted())
        }.width('100%').padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('材质与沉浸').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          Row({ space: 8 }) {
            Text('沉浸光感').fontSize(15).fontColor(Theme.text()).layoutWeight(1)
            Button(`${Theme.materialStrengthLabel(this.materialStrength)}`).height(40)
              .padding({ left: 18, right: 18 }).borderRadius(20)
              .border({ width: 1, color: Theme.controlBorder() })
              .fontSize(13)/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).onClick(() => {
                this.openSettingsMenu('material', ['薄', '中', '厚'], Theme.materialStrengthLabel(this.materialStrength), (item: string) => {
                  this.setMaterialStrength(item === '薄' ? 'thin' : (item === '中' ? 'regular' : 'thick'));
                });
              })
              .onAreaChange((oldArea: Area, newArea: Area) => {
                this.trackMenuAnchor('material', newArea);
              })
          }.width('100%').padding({ top: 6, bottom: 6 })
          this.toggleRow('沉浸式显示（内容延伸到状态栏）', this.immersive, (v: boolean) => {
            this.immersive = v;
          })
          this.toggleRow('跟随环境光自动切换深色 / 浅色', this.followLightSensor, (v: boolean) => {
            this.followLightSensor = v;
          })
          Text('光感：环境很暗切深色，很亮切浅色，中间亮度不动。')
            .fontSize(12).fontColor(Theme.muted())
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)
        }

      }.padding({ left: 16, right: 16, top: Immersive.statusBarHeightVp, bottom: Immersive.navBarHeightVp + this.bottomPadding }).backgroundColor(Theme.background())
      .translate({ x: this.subAnimX })
      .opacity(this.subAnimOpacity)
    }
    // r451：页签栏滚动隐藏——页签形态下把根 Scroll 的当前 offset 喂
    // 跟踪器（判定见 barScrollHide 字段注与 TabBarScrollHideTracker 注）
    .onScroll((xOffset: number, yOffset: number) => {
      if (this.tabHosted) {
        this.barScrollHide.feed(yOffset, false, TabScrollers.settings.isAtEnd());
      }
    })
    .width('100%').height('100%').backgroundColor(Theme.background())
      .onAreaChange((oldArea: Area, newArea: Area) => {
        // r253：记页面宽高（下拉菜单定位夹紧/翻面用）
        this.pageWidthVp = Number(newArea.width) || 0;
        this.pageHeightVp = Number(newArea.height) || 0;
      })
  }

  /** 一行“文字 + 开关”。r371 回退 r286 的 HdsListItemCard + SuffixSwitch 形态：
   * SuffixSwitch 是构造时传入的对象参数，HDS 组件在 init 时消费（与 r287
   * HdsActionBar、r348 HdsListItem 同病）——点按后 @State 虽已改值并落盘，
   * 重建出的新 SuffixSwitch 实例不被已挂载的卡片采纳，开关视觉弹回原态，
   * 用户表现为“开不起来”（无痕默认、跟随环境光两开关实报）。恢复 r286 之前
   * 用了近 300 版的原生 Toggle 形态：isOn 直接绑 @State、onChange 即回调，
   * 无中间对象层。回调仍是同一个 onChange + autoSave，分隔线保留在卡外。 */
  @Builder
  toggleRow(label: string, value: boolean, onChange: (v: boolean) => void) {
    Column() {
      Row() {
        Text(label).layoutWeight(1).fontColor(Theme.text())
        Toggle({ type: ToggleType.Switch, isOn: value })
          .onChange((v: boolean) => {
            logInfo('ToggleDiag builder ' + label + ' -> ' + v);
            onChange(v);
            this.autoSave();
          })
      }.padding({ top: 6, bottom: 6 })
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)')
    }
  }

  /** r254：分组卡片标题 */
  @Builder
  private groupTitle(title: string) {
    Text(title).fontSize(14).fontColor(Theme.muted())
      .width('100%').textAlign(TextAlign.Start)
      .padding({ left: 16, top: 16, bottom: 6 })
  }

  /** r254：分组内可点的一行（带 ›）。r376：弃 HdsListItemCard 改普通 Row——
   * HDS 卡自带内部内容缩进，标签比 toggleRow 的标签明显靠右（用户截图实证），
   * 且卡无公开选项可把该缩进归零；改与 toggleRow 完全同几何的 Row（标签左齐、
   * 上下 padding 6、同款分隔线），右侧值文本（有值时）+ 浅灰 chevron，点击走整行。 */
  @Builder
  private groupNavRow(label: string, value: string, onClick: () => void) {
    Column() {
      Row({ space: 8 }) {
        Text(label).layoutWeight(1).fontColor(Theme.text())
        if (value.length > 0) {
          Text(value).fontColor(Theme.muted())
        }
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(20).fontColor(['#C7C7CC'])
      }.padding({ top: 6, bottom: 6 }).onClick(onClick)
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)')
    }
  }

  /** r926：读浏览器已登录元宝的 cookie 整串复制到剪贴板（用户自己粘贴到
   * Cloudflare Worker secret）。须含 hy_token/hy_user（登录后随便发一条
   * 消息才下发），没有则提示先登录。cookie 值绝不进日志。 */
  private async copyYuanbaoCookie(): Promise<void> {
    let cookie: string = '';
    try {
      cookie = webview.WebCookieManager.fetchCookieSync('https://yuanbao.tencent.com/') || '';
    } catch (e) {
      cookie = '';
    }
    const hasHy: boolean = cookie.indexOf('hy_token=') >= 0 ||
      cookie.indexOf('hy_user=') >= 0;
    if (!hasHy) {
      logLoginHint(LOGIN_HINT_YUANBAO);
      promptAction.showToast({
        message: LOGIN_HINT_YUANBAO
      });
      return;
    }
    try {
      const data: pasteboard.PasteData =
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, cookie);
      await pasteboard.getSystemPasteboard().setData(data);
      promptAction.showToast({ message: '元宝 Cookie 已复制，去 Cloudflare 粘贴' });
    } catch (e) {
      promptAction.showToast({ message: '复制失败，请重试' });
    }
  }

  /** r376：搜索引擎选择行（'engine' 子菜单用）。与 groupNavRow 同几何（标签左齐、
   * 上下 padding 6、同款分隔线）；选中项蓝字 + 右侧蓝色对勾，点击整行即切换并落盘。 */
  @Builder
  private engineRow(engine: SearchEngine) {
    Column() {
      Row({ space: 8 }) {
        Text(engine.name).layoutWeight(1)
          .fontColor(this.searchEngineName === engine.name ? '#007AFF' : Theme.text())
        if (this.searchEngineName === engine.name) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(18).fontColor(['#007AFF'])
        }
      }.padding({ top: 6, bottom: 6 }).onClick(() => {
        this.searchEngineName = engine.name;
        this.autoSave();
      })
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)')
    }
  }

  /** 外观模式文案 */
  private themeModeLabel(): string {
    if (this.themeMode === 'light') {
      return '浅色';
    }
    if (this.themeMode === 'dark') {
      return '深色';
    }
    return '跟随系统';
  }

  @Builder
  private clearTasksConfirmContent() {
    Column({ space: 12 }) {
      Text('清空任务数据').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
      Text('确定要删除全部下载任务吗？下载好的文件也会一起删掉。')
        .fontSize(15).fontColor(Theme.text())
      Row({ space: 12 }) {
        // r783：删除/清空确认类恢复取消钮，与删除等宽；点空白不关、侧滑关
        Button('取消').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Theme.text())
          .onClick(() => {
            this.confirmController?.close();
          })
        Button('删除').border({ width: 1, color: Theme.controlBorder() }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Color.Red)
          .onClick(async () => {
            this.confirmController?.close();
            const engine: DownloadEngine = DownloadEngine.getInstance();
            // r751：逐条统计成败，全部成功才提示已清空
            let deleted: number = 0;
            let failed: number = 0;
            for (const t of engine.getAllTasks()) {
              try {
                await engine.deleteTask(t.id);
                deleted++;
              } catch (e) {
                failed++;
              }
            }
            if (failed === 0) {
              promptAction.showToast({ message: '任务数据已清空' });
            } else {
              promptAction.showToast({ message: `已删除 ${deleted} 个，${failed} 个删除失败` });
            }
          })
      }.width('100%').justifyContent(FlexAlign.SpaceAround)
    }.padding(16).width('100%').backgroundColor(Color.Transparent).borderRadius(24) // r824 撤 r802 实底：控制器材质+模糊背板透出
  }

  /** r254：清空任务数据（删全部任务记录，文件也一起删） */
  private confirmClearTasks(): void {
    this.confirmController?.close();
    this.confirmController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false, // 内容自带取消+删除行
        contentBuilder: () => {
          this.clearTasksConfirmContent();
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
    this.confirmController.open();
  }

  @Builder
  private clearHistoryConfirmContent() {
    Column({ space: 12 }) {
      Text('清空使用记录').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
      Text('确定要清空全部浏览历史记录吗？').fontSize(15).fontColor(Theme.text())
      Row({ space: 12 }) {
        // r783：删除/清空确认类恢复取消钮，与删除等宽；点空白不关、侧滑关
        Button('取消').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Theme.text())
          .onClick(() => {
            this.confirmController?.close();
          })
        Button('清空').border({ width: 1, color: Theme.controlBorder() }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Color.Red)
          .onClick(async () => {
            this.confirmController?.close();
            await HistoryStore.getInstance().clear();
            promptAction.showToast({ message: '使用记录已清空' });
          })
      }.width('100%').justifyContent(FlexAlign.SpaceAround)
    }.padding(16).width('100%').backgroundColor(Color.Transparent).borderRadius(24) // r824 撤 r802 实底：控制器材质+模糊背板透出
  }

  /** r253：下拉菜单改真 CustomDialog（沉浸光感磨砂玻璃）。
   * 之前 bindPopup + menuContent 是实心白卡：bindPopup 的 systemMaterial 不渲染，
   * menuContent 的半透明白底又把材质盖住。改成 GlassDialog + Controller 后，
   * 材质挂在 Controller 上，弹窗窗口本身就是磨砂玻璃，内容根保持透明。
   * 菜单贴着触发按钮下方出现（超宽夹紧、超高翻到按钮上方），不居中。
   * 四个下拉（线程数/任务数/文字大小/玻璃厚度）共用这一个入口。 */
  private openSettingsMenu(kind: string, items: string[], current: string,
    onPick: (item: string) => void): void {
    const menuW: number = calcMenuWidth(items, true); // r781：按文字自适应宽
    const menuH: number = items.length * 48 + 16;
    const anchor: MenuAnchor | undefined = this.menuAnchors.get(kind);
    let dx: number = 8;
    let dy: number = 100;
    if (anchor) {
      const maxDx: number = Math.max(8, this.pageWidthVp - menuW - 8);
      dx = Math.min(Math.max(8, anchor.x + anchor.w - menuW), maxDx); // r780：右对齐按钮
      // r277：customStyle:false 时弹窗显示区排除顶部安全区，offset 原点落在安全区
      // 下缘，比锚点的窗口坐标少 topInsetVp。锚点 y 与页高先一起换算到弹窗坐标系，
      // 下贴/上翻的判断与最终 offset 用同一套坐标（判断结果与换算前等价）。
      const anchorY: number = anchor.y - this.topInsetVp;
      const pageH: number = this.pageHeightVp - this.topInsetVp;
      dy = anchorY + anchor.h + 8;
      if (this.pageHeightVp > 0 && dy + menuH > pageH - 8) {
        dy = anchorY - 8 - menuH;
      }
      dy = Math.max(8, dy);
    }
    this.menuController?.close();
    this.menuController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false, // r778：纯菜单/单选/信息窗无取消钮，点空白/返回/侧滑关闭
        alignStart: true,
        contentBuilder: () => {
          this.menuContent(items, current, (item: string) => {
            this.menuController?.close();
            onPick(item);
          });
        },
        onDismiss: () => {
          // 点外面 autoCancel 关闭，无状态要同步
        }
      }),
      alignment: DialogAlignment.TopStart, // r780：锚定按钮下方
      offset: { dx: dx, dy: dy },
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true, // r778：点空白关闭
      // r278：显式给窗口宽 180（= 内容卡宽）。SDK 文档：customStyle:false 且未设
      // 宽高时，窗口宽按栅格系统自适应（实测约 334）；设了宽就按设定的宽渲染。
      // 不设宽背板会比卡片宽出一大截，右边挂一块空玻璃（用户 11-25 11:23 截图）。
      width: menuW, // r781：与偏移计算同宽
      // r277：customStyle 必须为 false，系统背板（沉浸光感）才会渲染（BrowserLite
      // 里同款注释）；r275 改 true 修好了位置却让菜单全透明（用户 11-25 截图）。
      // 位置改靠 alignStart 去掉水平居中平移、dy 减 topInsetVp 补偿安全区。
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 16,
      maskColor: Color.Transparent,
      // 材质挂在 Controller 上：弹窗类组件的官方接入方式
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.menuController.open();
  }

  /** 记触发按钮的位置（开菜单时定位用；滚动推新位置时 onAreaChange 刷新）。 */
  private trackMenuAnchor(kind: string, area: Area): void {
    const pos: Position | undefined = area.globalPosition;
    if (!pos) {
      return;
    }
    this.menuAnchors.set(kind, {
      x: Number(pos.x) || 0,
      y: Number(pos.y) || 0,
      w: Number(area.width) || 0,
      h: Number(area.height) || 0
    });
  }

  /** r197：下拉菜单内容（当前项蓝字，点某项后由调用方关菜单）。
   * 内容根保持透明：玻璃感由弹窗 Controller 上的材质提供；这里不再铺
   * backgroundColor(Theme.glass())，半透明白底会把材质盖成实心白卡。
   * 分隔线：只画在两个都未选中的项之间，选中项上下不画线（选中高亮处是干净的，和系统下拉一致）。 */
  @Builder
  menuContent(items: string[], current: string, onPick: (item: string) => void) {
    Column({ space: 0 }) {
      ForEach(items, (item: string) => {
        Row() {
          Text(item).fontSize(16).layoutWeight(1).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor(item === current ? '#007AFF' : Theme.text())
          if (item === current) {
            SymbolGlyph($r('sys.symbol.checkmark')).fontSize(16).fontColor(['#007AFF'])
          }
        }.width('100%').height(44).padding({ left: 14, right: 14 }).borderRadius(12)
        .backgroundColor(item === current ? (Theme.isDark() ? 'rgba(10,132,255,0.24)' : 'rgba(0,122,255,0.12)') : Color.Transparent)
        .onClick(() => { onPick(item); })
      })
    }
    .borderRadius(16)
    .padding(6)
    .width('100%')
    .shadow({ radius: 24, color: 'rgba(0,0,0,0.12)', offsetY: 4 })
  }

  private static formatSizeText(bytes: number): string {
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(1)} KB`;
    }
    if (bytes < 1024 * 1024 * 1024) {
      return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
    }
    return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }

  private cleanTemp(): void {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const count: number = MediaHelper.cleanTempFiles(ctx);
      const size: number = MediaHelper.downloadDirSize(ctx);
      this.downloadDirSizeText = Settings.formatSizeText(size);
      this.downloadDirSizeLoaded = true;
      promptAction.showToast({ message: `已清理 ${count} 个临时文件` });
    } catch (e) {
      promptAction.showToast({ message: `清理失败: ${(e as Error).message}` });
    }
  }

  /** 按页面里当前选的值算出完整下载路径并显示 */
  /** 切换玻璃厚度：立即保存、清材质缓存、广播主题变化让各页面重建 */
  private setMaterialStrength(level: string): void {
    this.materialStrength = level;
    const s: SettingsStore = SettingsStore.getInstance();
    s.materialStrength = level;
    Theme.clearMaterialCache();
    s.save().catch((e: Error) => {
      logWarn(`保存玻璃厚度失败: ${e.message}`);
    });
    Theme.notifyThemeChanged();
    promptAction.showToast({ message: `玻璃厚度：${Theme.materialStrengthLabel(level)}` });
  }

  private refreshDownloadDirPath(): void {
    try {
      // r164：下载位置固定为系统“下载”目录，不再有应用专属目录选项。
      // r165：直接显示公共目录本身，不再拼子文件夹名。
      const pub: string = PublicDownloadDir.resolveDir();
      this.downloadDirPathText = pub.length > 0 ? pub : '（未确立：首次下载时会自动获取）';
    } catch (e) {
      this.downloadDirPathText = '（无法获取）';
    }
  }


  /**
   * 边缘右滑返回：手指从屏幕左边缘（80 以内）按下、向右滑超过 100。
   * 二级菜单里先回主菜单（不退出设置页）；主菜单里保存设置并退出。
   * 替代原来顶栏的“返回”按钮。
   */

  /** r751：保存失败提示（节流：间隔内只记日志，不连环弹 toast） */
  private reportSaveFailure(action: string, e: Error): void {
    const message: string = `${action}失败: ${e.message || ''}`;
    const now: number = Date.now();
    if (this.lastSaveFailureToastAt <= 0 ||
      now - this.lastSaveFailureToastAt >= this.saveFailureToastInterval) {
      promptAction.showToast({ message: message });
      this.lastSaveFailureToastAt = now;
    } else {
      logWarn(`设置保存失败提示未显示: ${e.message || ''}`);
    }
  }

  /** r751：严格整数校验+范围夹紧，非法输入回退默认值 */
  private normalizeInteger(text: string, min: number, max: number, fallback: number): number {
    const trimmed: string = text.trim();
    if (!/^-?[0-9]+$/.test(trimmed)) {
      return fallback;
    }
    return Math.min(max, Math.max(min, parseInt(trimmed, 10)));
  }

  /** r751：全局限速规范值——关=0；开时须为正安全整数，非法按 0（不限） */
  private normalizedGlobalLimit(): number {
    if (!this.globalLimitOn) {
      return 0;
    }
    const trimmed: string = this.globalLimitText.trim();
    if (!/^[0-9]+$/.test(trimmed)) {
      return 0;
    }
    const value: number = parseInt(trimmed, 10);
    return value > 0 && value <= 9007199254740991 ? value : 0;
  }

  /** r751：保存前把限速开关与实际值对齐（开着但值非法/为 0 时自动关开关，
   * 界面显示与实际行为一致） */
  private normalizeGlobalLimitBeforeSave(): void {
    if (this.globalLimitOn && this.normalizedGlobalLimit() <= 0) {
      this.globalLimitOn = false;
    }
  }

  /** r751：当前全部设置值的快照（JSON 串比对用） */
  private currentValues(): Map<string, string> {
    const values: Map<string, string> = new Map();
    values.set('customUserAgent', JSON.stringify(this.customUa.trim().length > 0 ? this.customUa.trim() : DEFAULT_USER_AGENT));
    values.set('desktopModeDefault', JSON.stringify(this.desktopModeDefault));
    values.set('incognitoDefault', JSON.stringify(this.incognitoDefault));
    values.set('savePasswords', JSON.stringify(this.savePasswords));
    values.set('sniffEnabled', JSON.stringify(this.sniffEnabled));
    values.set('sniffEarlyInject', JSON.stringify(this.sniffEarlyInject));
    values.set('sniffBodyMine', JSON.stringify(this.sniffBodyMine));
    values.set('sniffProbeOnEnqueue', JSON.stringify(this.sniffProbeOnEnqueue));
    values.set('sniffAdSourceBlock', JSON.stringify(this.sniffAdSourceBlock));
    values.set('sniffMseHint', JSON.stringify(this.sniffMseHint));
    values.set('cloudflareFix', JSON.stringify(this.cloudflareFix));
    values.set('browserRealUa', JSON.stringify(this.browserRealUa));
    values.set('secureDns', JSON.stringify(this.secureDns));
    values.set('browserReturnChain', JSON.stringify(this.browserReturnChain));
    values.set('maxThreads', JSON.stringify(this.maxThreads));
    values.set('maxParallelTasks', JSON.stringify(this.maxParallelTasks));
    values.set('takeoverConcurrency', JSON.stringify(this.takeoverConcurrency));
    values.set('wifiOnly', JSON.stringify(this.wifiOnly));
    const siteList: SiteLimit[] = this.siteLimits.slice()
      .sort((a: SiteLimit, b: SiteLimit) => a.domain < b.domain ? -1 : (a.domain > b.domain ? 1 : 0));
    values.set('siteSpeedLimits', JSON.stringify(siteList));
    values.set('autoResumeOnStart', JSON.stringify(this.autoResumeOnStart));
    values.set('backgroundKeepAlive', JSON.stringify(this.backgroundKeepAlive));
    values.set('autoTranscodeMp4', JSON.stringify(this.autoTranscodeMp4));
    values.set('keepFolderStructure', JSON.stringify(this.keepFolderStructure));
    values.set('advanceDownloadMethod', JSON.stringify(this.advanceDownloadMethod));
    values.set('autoMoveOnComplete', JSON.stringify(this.autoMoveOnComplete));
    values.set('autoDownloadSubtitles', JSON.stringify(this.autoDownloadSubtitles));
    values.set('aria2MaxOverallDownloadLimitKBps', JSON.stringify(this.normalizedGlobalLimit()));
    values.set('categorizeByType', JSON.stringify(this.categorizeByType));
    values.set('autoUnzipZip', JSON.stringify(this.autoUnzipZip));
    values.set('downloadLocation', JSON.stringify(this.downloadLocation));
    values.set('adblockEnabled', JSON.stringify(this.adblockEnabled));
    values.set('blockPopups', JSON.stringify(this.blockPopups));
    values.set('adblockWhitelist', JSON.stringify(this.whitelist.slice()));
    values.set('cosmeticFilterEnabled', JSON.stringify(this.cosmeticFilterEnabled));
    values.set('customCosmeticRules', JSON.stringify(this.customCosmeticRules.slice()));
    values.set('dataSaver', JSON.stringify(this.dataSaver));
    values.set('previewVideo', JSON.stringify(this.previewVideo));
    values.set('playVideoLandscape', JSON.stringify(this.playVideoLandscape));
    values.set('themeMode', JSON.stringify(this.themeMode));
    values.set('immersive', JSON.stringify(this.immersive));
    values.set('followLightSensor', JSON.stringify(this.followLightSensor));
    values.set('accentColor', JSON.stringify(this.accentColor));
    values.set('materialStrength', JSON.stringify(this.materialStrength));
    values.set('clipboardCheck', JSON.stringify(this.clipboardCheck));
    values.set('searchEngineName', JSON.stringify(this.searchEngineName));
    values.set('homepageUrl', JSON.stringify(this.homepageUrl.trim().length > 0 ? this.homepageUrl.trim() : 'about:blank'));
    values.set('wxsphServerUrl', JSON.stringify(this.wxsphServerUrl.trim()));
    values.set('wxsphServerToken', JSON.stringify(this.wxsphServerToken.trim()));
    values.set('searchSuggestions', JSON.stringify(this.searchSuggestions));
    values.set('javascriptEnabled', JSON.stringify(this.javascriptEnabled));
    values.set('imagesEnabled', JSON.stringify(this.imagesEnabled));
    values.set('cookiesEnabled', JSON.stringify(this.cookiesEnabled));
    values.set('allowSelectionCopyPaste', JSON.stringify(this.allowSelectionCopyPaste));
    values.set('textReflow', JSON.stringify(this.textReflow));
    values.set('allowNewWindow', JSON.stringify(this.allowNewWindow));
    values.set('textSizePercent', JSON.stringify(this.textSizePercent));
    values.set('forceZoom', JSON.stringify(this.forceZoom));
    values.set('webDarkMode', JSON.stringify(this.webDarkMode));
    values.set('doNotTrack', JSON.stringify(this.doNotTrack));
    values.set('restoreTabsOnStart', JSON.stringify(this.restoreTabsOnStart));
    values.set('bottomAddressBar', JSON.stringify(this.bottomAddressBar));
    values.set('clearCookiesOnExit', JSON.stringify(this.clearCookiesOnExit));
    values.set('clearHistoryOnExit', JSON.stringify(this.clearHistoryOnExit));
    values.set('clearWebStorageOnExit', JSON.stringify(this.clearWebStorageOnExit));
    values.set('clearCacheOnExit', JSON.stringify(this.clearCacheOnExit));
    values.set('autoRetry', JSON.stringify(this.autoRetry));
    values.set('retryCount', JSON.stringify(this.retryCount));
    values.set('retryIntervalSec', JSON.stringify(this.retryIntervalSec));
    values.set('networkSwitchReconnect', JSON.stringify(this.networkSwitchReconnect));
    values.set('downloadTimeoutSec', JSON.stringify(this.downloadTimeoutSec));
    values.set('deleteLinksAfterDays', JSON.stringify(this.deleteLinksAfterDays));
    values.set('deleteOnlyFinished', JSON.stringify(this.deleteOnlyFinished));
    values.set('notificationsEnabled', JSON.stringify(this.notificationsEnabled));
    values.set('showPersistentNotification', JSON.stringify(this.showPersistentNotification));
    values.set('playSoundOnComplete', JSON.stringify(this.playSoundOnComplete));
    values.set('vibrateOnComplete', JSON.stringify(this.vibrateOnComplete));
    values.set('sniffExtraTypes', JSON.stringify(this.sniffExtraTypes));
    values.set('closeTabAfterCapture', JSON.stringify(this.closeTabAfterCapture));
    values.set('capturePageTitle', JSON.stringify(this.capturePageTitle));
    values.set('smartDownload', JSON.stringify(this.smartDownload));
    values.set('customBlocked', JSON.stringify(this.customBlocked.slice()));
    return values;
  }

  private isChanged(values: Map<string, string>, key: string): boolean {
    return !this.baselineReady || this.baseline.get(key) !== values.get(key);
  }

  /** r751：只把相对基线变更的字段回写存储（两实例互不覆盖） */
  private applyChanged(values: Map<string, string>): void {
    const s: SettingsStore = SettingsStore.getInstance();
    if (this.isChanged(values, 'customUserAgent')) {
      s.customUserAgent = this.customUa.trim().length > 0 ? this.customUa.trim() : DEFAULT_USER_AGENT;
    }
    if (this.isChanged(values, 'desktopModeDefault')) {
      s.desktopModeDefault = this.desktopModeDefault;
    }
    if (this.isChanged(values, 'incognitoDefault')) {
      s.incognitoDefault = this.incognitoDefault;
    }
    if (this.isChanged(values, 'savePasswords')) {
      s.savePasswords = this.savePasswords;
    }
    if (this.isChanged(values, 'sniffEnabled')) {
      s.sniffEnabled = this.sniffEnabled;
    }
    if (this.isChanged(values, 'sniffEarlyInject')) {
      s.sniffEarlyInject = this.sniffEarlyInject;
    }
    if (this.isChanged(values, 'sniffBodyMine')) {
      s.sniffBodyMine = this.sniffBodyMine;
    }
    if (this.isChanged(values, 'sniffProbeOnEnqueue')) {
      s.sniffProbeOnEnqueue = this.sniffProbeOnEnqueue;
    }
    if (this.isChanged(values, 'sniffAdSourceBlock')) {
      s.sniffAdSourceBlock = this.sniffAdSourceBlock;
    }
    if (this.isChanged(values, 'sniffMseHint')) {
      s.sniffMseHint = this.sniffMseHint;
    }
    if (this.isChanged(values, 'cloudflareFix')) {
      s.cloudflareFix = this.cloudflareFix;
    }
    if (this.isChanged(values, 'browserRealUa')) {
      s.browserRealUa = this.browserRealUa;
    }
    if (this.isChanged(values, 'secureDns')) {
      s.secureDns = this.secureDns;
    }
    if (this.isChanged(values, 'browserReturnChain')) {
      s.browserReturnChain = this.browserReturnChain;
    }
    if (this.isChanged(values, 'maxThreads')) {
      s.maxThreads = this.maxThreads;
    }
    if (this.isChanged(values, 'maxParallelTasks')) {
      s.maxParallelTasks = this.maxParallelTasks;
    }
    if (this.isChanged(values, 'takeoverConcurrency')) {
      s.takeoverConcurrency = this.takeoverConcurrency;
    }
    if (this.isChanged(values, 'wifiOnly')) {
      s.wifiOnly = this.wifiOnly;
    }
    if (this.isChanged(values, 'siteSpeedLimits')) {
      const siteMap: Record<string, number> = {};
      for (const item of this.siteLimits) {
        siteMap[item.domain] = item.limit;
      }
      s.siteSpeedLimits = siteMap;
    }
    if (this.isChanged(values, 'autoResumeOnStart')) {
      s.autoResumeOnStart = this.autoResumeOnStart;
    }
    if (this.isChanged(values, 'backgroundKeepAlive')) {
      s.backgroundKeepAlive = this.backgroundKeepAlive;
    }
    if (this.isChanged(values, 'autoTranscodeMp4')) {
      s.autoTranscodeMp4 = this.autoTranscodeMp4;
    }
    if (this.isChanged(values, 'keepFolderStructure')) {
      s.keepFolderStructure = this.keepFolderStructure;
    }
    if (this.isChanged(values, 'advanceDownloadMethod')) {
      s.advanceDownloadMethod = this.advanceDownloadMethod;
    }
    if (this.isChanged(values, 'autoMoveOnComplete')) {
      s.autoMoveOnComplete = this.autoMoveOnComplete;
    }
    if (this.isChanged(values, 'autoDownloadSubtitles')) {
      s.autoDownloadSubtitles = this.autoDownloadSubtitles;
    }
    if (this.isChanged(values, 'aria2MaxOverallDownloadLimitKBps')) {
      s.aria2MaxOverallDownloadLimitKBps = this.normalizedGlobalLimit();
      s.speedLimitKBps = s.aria2MaxOverallDownloadLimitKBps;
    }
    if (this.isChanged(values, 'categorizeByType')) {
      s.categorizeByType = this.categorizeByType;
    }
    if (this.isChanged(values, 'autoUnzipZip')) {
      s.autoUnzipZip = this.autoUnzipZip;
    }
    if (this.isChanged(values, 'downloadLocation')) {
      s.downloadLocation = this.downloadLocation;
    }
    if (this.isChanged(values, 'adblockEnabled')) {
      s.adblockEnabled = this.adblockEnabled;
    }
    if (this.isChanged(values, 'blockPopups')) {
      s.blockPopups = this.blockPopups;
    }
    if (this.isChanged(values, 'adblockWhitelist')) {
      s.adblockWhitelist = this.whitelist.slice();
    }
    if (this.isChanged(values, 'cosmeticFilterEnabled')) {
      s.cosmeticFilterEnabled = this.cosmeticFilterEnabled;
    }
    if (this.isChanged(values, 'customCosmeticRules')) {
      s.customCosmeticRules = this.customCosmeticRules.slice();
    }
    if (this.isChanged(values, 'dataSaver')) {
      s.dataSaver = this.dataSaver;
    }
    if (this.isChanged(values, 'previewVideo')) {
      s.previewVideo = this.previewVideo;
    }
    if (this.isChanged(values, 'playVideoLandscape')) {
      s.playVideoLandscape = this.playVideoLandscape;
    }
    if (this.isChanged(values, 'themeMode')) {
      s.themeMode = this.themeMode;
    }
    if (this.isChanged(values, 'immersive')) {
      s.immersive = this.immersive;
    }
    if (this.isChanged(values, 'followLightSensor')) {
      s.followLightSensor = this.followLightSensor;
    }
    if (this.isChanged(values, 'accentColor')) {
      s.accentColor = this.accentColor;
    }
    if (this.isChanged(values, 'materialStrength')) {
      s.materialStrength = this.materialStrength;
    }
    if (this.isChanged(values, 'clipboardCheck')) {
      s.clipboardCheck = this.clipboardCheck;
    }
    if (this.isChanged(values, 'searchEngineName')) {
      s.searchEngineName = this.searchEngineName;
    }
    if (this.isChanged(values, 'homepageUrl')) {
      s.homepageUrl = this.homepageUrl.trim().length > 0 ? this.homepageUrl.trim() : 'about:blank';
    }
    if (this.isChanged(values, 'wxsphServerUrl')) {
      s.wxsphServerUrl = this.wxsphServerUrl.trim();
    }
    if (this.isChanged(values, 'wxsphServerToken')) {
      s.wxsphServerToken = this.wxsphServerToken.trim();
    }
    if (this.isChanged(values, 'searchSuggestions')) {
      s.searchSuggestions = this.searchSuggestions;
    }
    if (this.isChanged(values, 'javascriptEnabled')) {
      s.javascriptEnabled = this.javascriptEnabled;
    }
    if (this.isChanged(values, 'imagesEnabled')) {
      s.imagesEnabled = this.imagesEnabled;
    }
    if (this.isChanged(values, 'cookiesEnabled')) {
      s.cookiesEnabled = this.cookiesEnabled;
    }
    if (this.isChanged(values, 'allowSelectionCopyPaste')) {
      s.allowSelectionCopyPaste = this.allowSelectionCopyPaste;
    }
    if (this.isChanged(values, 'textReflow')) {
      s.textReflow = this.textReflow;
    }
    if (this.isChanged(values, 'allowNewWindow')) {
      s.allowNewWindow = this.allowNewWindow;
    }
    if (this.isChanged(values, 'textSizePercent')) {
      s.textSizePercent = this.textSizePercent;
    }
    if (this.isChanged(values, 'forceZoom')) {
      s.forceZoom = this.forceZoom;
    }
    if (this.isChanged(values, 'webDarkMode')) {
      s.webDarkMode = this.webDarkMode;
    }
    if (this.isChanged(values, 'doNotTrack')) {
      s.doNotTrack = this.doNotTrack;
    }
    if (this.isChanged(values, 'restoreTabsOnStart')) {
      s.restoreTabsOnStart = this.restoreTabsOnStart;
    }
    if (this.isChanged(values, 'bottomAddressBar')) {
      s.bottomAddressBar = this.bottomAddressBar;
    }
    if (this.isChanged(values, 'clearCookiesOnExit')) {
      s.clearCookiesOnExit = this.clearCookiesOnExit;
    }
    if (this.isChanged(values, 'clearHistoryOnExit')) {
      s.clearHistoryOnExit = this.clearHistoryOnExit;
    }
    if (this.isChanged(values, 'clearWebStorageOnExit')) {
      s.clearWebStorageOnExit = this.clearWebStorageOnExit;
    }
    if (this.isChanged(values, 'clearCacheOnExit')) {
      s.clearCacheOnExit = this.clearCacheOnExit;
    }
    if (this.isChanged(values, 'autoRetry')) {
      s.autoRetry = this.autoRetry;
    }
    if (this.isChanged(values, 'retryCount')) {
      s.retryCount = this.retryCount;
    }
    if (this.isChanged(values, 'retryIntervalSec')) {
      s.retryIntervalSec = this.retryIntervalSec;
    }
    if (this.isChanged(values, 'networkSwitchReconnect')) {
      s.networkSwitchReconnect = this.networkSwitchReconnect;
    }
    if (this.isChanged(values, 'downloadTimeoutSec')) {
      s.downloadTimeoutSec = this.downloadTimeoutSec;
    }
    if (this.isChanged(values, 'deleteLinksAfterDays')) {
      s.deleteLinksAfterDays = this.deleteLinksAfterDays;
    }
    if (this.isChanged(values, 'deleteOnlyFinished')) {
      s.deleteOnlyFinished = this.deleteOnlyFinished;
    }
    if (this.isChanged(values, 'notificationsEnabled')) {
      s.notificationsEnabled = this.notificationsEnabled;
    }
    if (this.isChanged(values, 'showPersistentNotification')) {
      s.showPersistentNotification = this.showPersistentNotification;
    }
    if (this.isChanged(values, 'playSoundOnComplete')) {
      s.playSoundOnComplete = this.playSoundOnComplete;
    }
    if (this.isChanged(values, 'vibrateOnComplete')) {
      s.vibrateOnComplete = this.vibrateOnComplete;
    }
    if (this.isChanged(values, 'sniffExtraTypes')) {
      s.sniffExtraTypes = this.sniffExtraTypes;
    }
    if (this.isChanged(values, 'closeTabAfterCapture')) {
      s.closeTabAfterCapture = this.closeTabAfterCapture;
    }
    if (this.isChanged(values, 'capturePageTitle')) {
      s.capturePageTitle = this.capturePageTitle;
    }
    if (this.isChanged(values, 'smartDownload')) {
      s.smartDownload = this.smartDownload;
    }
    if (this.isChanged(values, 'customBlocked')) {
      AdBlocker.getInstance().customBlockedDomains = this.customBlocked.slice();
      this.adblockSavePending = true;
    }
  }

  /** 改完就落盘一次；失败明确提示（节流），不再静默吞掉 */
  private autoSave(): void {
    this.saveSettings(true).catch((e: Error) => {
      this.reportSaveFailure('自动保存设置', e);
    });
  }

  private async saveSettings(quiet: boolean = false): Promise<void> {
    if (!this.baselineReady) {
      return;
    }
    this.normalizeGlobalLimitBeforeSave();
    const values: Map<string, string> = this.currentValues();
    const generation: number = ++this.effectGeneration;
    // 副作用按变更字段分类触发（无关改动不刷沉浸/光感/主题）
    if (this.isChanged(values, 'immersive')) {
      this.immersivePending = true;
    }
    if (this.isChanged(values, 'followLightSensor')) {
      this.lightSensorPending = true;
    }
    if (this.isChanged(values, 'themeMode') || this.isChanged(values, 'accentColor') ||
      this.isChanged(values, 'materialStrength')) {
      this.themePending = true;
    }
    this.applyChanged(values);
    const s: SettingsStore = SettingsStore.getInstance();
    await s.save();
    this.baseline = values;
    // 自定义拦截域名独立持久化，失败不被界面副作用挡住、成功才清待办
    if (this.adblockSavePending) {
      await AdBlocker.getInstance().save();
      if (generation === this.effectGeneration) {
        this.adblockSavePending = false;
      }
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    if (this.immersivePending) {
      await Immersive.applyCurrent(ctx);
      if (generation === this.effectGeneration) {
        this.immersivePending = false;
      }
    }
    if (this.lightSensorPending) {
      if (this.followLightSensor) {
        LightSensor.start(ctx);
      } else {
        LightSensor.stop();
      }
      if (generation === this.effectGeneration) {
        this.lightSensorPending = false;
      }
    }
    if (this.themePending) {
      Theme.notifyThemeChanged();
      if (generation === this.effectGeneration) {
        this.themePending = false;
      }
    }
    if (!quiet) {
      this.refreshDownloadDirPath();
      promptAction.showToast({ message: '设置已保存' });
    }
  }
}
