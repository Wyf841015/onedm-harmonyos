/**
 * 应用入口 Ability（原创实现）
 * 启动时初始化设置、下载引擎、广告拦截、密码库、已捕获链接库、书签、历史、
 * 按站点设置、拦截规则源、定时器，然后加载首页（下载列表）。
 * 智能下载：其他应用分享/发来的链接（ACTION_SEND 或深链）会走 onNewWant，
 * 按设置决定是否直接新建下载。
 * 退出时按设置清除 Cookie/历史/网页存储。
 */
import UIAbility from '@ohos.app.ability.UIAbility';
import AbilityConstant from '@ohos.app.ability.AbilityConstant';
import { BusinessError } from '@ohos.base';
import Want from '@ohos.app.ability.Want';
import ConfigurationConstant from '@ohos.app.ability.ConfigurationConstant';
import { Configuration } from '@ohos.app.ability.Configuration';
import window from '@ohos.window';
import webview from '@ohos.web.webview';
import pasteboard from '@ohos.pasteboard';
import promptAction from '@ohos.promptAction';
import { systemShare } from '@kit.ShareKit';
import { DownloadEngine } from '../services/DownloadEngine';
import { Theme } from '../services/Theme';
import { ImageExtensionFixer } from '../services/ImageExtensionFixer';
import { CdpFetcher } from '../services/CdpFetcher';
import { WebViewFetcher } from '../services/WebViewFetcher';
import { SettingsStore } from '../services/SettingsStore';
import { AdBlocker } from '../services/AdBlocker';
import { PasswordStore } from '../services/PasswordStore';
import { CapturedLinksStore } from '../services/CapturedLinksStore';
import { TaskMetricsStore } from '../services/TaskMetricsStore';
import { BookmarkStore } from '../services/BookmarkStore';
import { HistoryStore } from '../services/HistoryStore';
import { SiteSettingsStore } from '../services/SiteSettingsStore';
import { FilterSourceStore } from '../services/FilterSourceStore';
import { UrlAppMappingStore } from '../services/UrlAppMappingStore';
import { ShortcutStore } from '../services/ShortcutStore';
import { NotificationOptOutStore } from '../services/NotificationOptOutStore';
import { Scheduler } from '../services/Scheduler';
import { Immersive } from '../services/Immersive';
import { LightSensor } from '../services/LightSensor';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { MediaHelper } from '../services/MediaHelper';
import { DownloadNotifier } from '../services/DownloadNotifier';
import { logError, logInfo, logWarn, initLogger, redactUrlForLog, flushLogPersist } from '../utils/Logger';
import { UiActivity } from '../utils/UiActivity';
import { CrashRecorder } from '../utils/CrashRecorder';
import { MountTrace } from '../utils/MountTrace';
import { MediaConverter } from '../services/MediaConverter';
import { LegacyCookieCleanup } from '../services/LegacyCookieCleanup';
import { SniffHost } from '../services/SniffHost';
import { CdpPassiveSniffer } from '../services/CdpPassiveSniffer';
import { SniffRuleManager } from '../services/SniffRuleManager';
import { TaskStatus } from '../models/DownloadTask';
import { ShareParser } from '../services/ShareParser';
import { WeixinChannelsShare } from '../services/WeixinChannelsShare';
import { QuarkShare } from '../services/QuarkShare';
import { BaiduShare } from '../services/BaiduShare';
import { PikPakShare } from '../services/PikPakShare';
import { OneDriveShare } from '../services/OneDriveShare';

export default class EntryAbility extends UIAbility {
  /** 待打开的主题链接（idmtheme 深链收到后由首页 onPageShow 消费） */
  static pendingThemeUrl: string = '';
  /** r382：待消费的通知点击动作（'openFile' 打开文件 / 'openDetails' 进详情）与任务 ID。
   * 与 pendingThemeUrl 同款暂存：onCreate（冷启动点通知）与 onNewWant（后台拉回）
   * 两路都先经 captureNotifyAction 暂存到这里 + AppStorage，首页 HomeTab 消费一次后清空。 */
  static pendingNotifyAction: string = '';
  static pendingNotifyTaskId: string = '';
  /** r491：待消费的外部分享链接（其他应用经 sendData 分享进来的文本/链接里
   * 抠出的第一个 URL）。智能下载关闭时不再直接忽略：暂存到这里 + AppStorage
   * 'sharedInUrl'，由首页 HomeTab 消费并走与 + 号粘贴相同的入口流（平台链接
   * 解析弹窗、直链新建确认、普通网页嗅探）。冷启动（onCreate 收到启动 Want）
   * 时设置还没初始化，只能先存静态字段，onWindowStageCreate 里引擎就绪后再
   * 按智能下载开关分流；热启动（onNewWant）当场分流。 */
  static pendingSharedUrl: string = '';
  static pendingMagnetUrl: string = '';
  /** r921：设置+引擎就绪标记。Share Kit getSharedData 是异步的，冷启动分享
   * 可能在 onWindowStageCreate 分流之后才解析完——就绪前只暂存静态字段等
   * onWindowStageCreate 分流，就绪后直接分流，避免链接丢在暂存里没人消费。 */
  private static shareDispatchReady: boolean = false;

  /** r491：把分享链接暂存给首页消费（静态字段供冷启动兜底、AppStorage 供已
   * 运行的首页 Watch 立即反应，与 r382 通知点击同一套双路暂存） */
  private static stashSharedUrl(url: string): void {
    EntryAbility.pendingSharedUrl = url;
    AppStorage.setOrCreate<string>('sharedInUrl', url);
    logInfo(`外部分享链接已暂存，待首页处理: ${redactUrlForLog(url)}`);
  }

  /** r921：分享链接统一分流（智能下载开→直接下载；关→暂存给首页走粘贴
   * 入口流，抖音等平台链接弹解析弹窗）。调用前须 shareDispatchReady。 */
  /** r963：平台内容/分享链接判定（与 HomeTab.routeIncomingUrl 同口径）。
   * 智能下载开着也不能直接 addTask——引擎会把推特/抖音等当网页嗅探，
   * 必须暂存给首页走平台解析竞速（服务器+本地）。 */
  private static isPlatformShareUrl(url: string): boolean {
    const platform: string = ShareParser.detectPlatform(url);
    if (platform.length > 0 &&
      ((platform !== 'bilibili' && platform !== 'douyu' && platform !== 'huya') ||
        ShareParser.isContentUrl(url))) {
      return true;
    }
    const m: RegExpExecArray | null = /^https?:\/\/([^/?#]+)/i.exec(url);
    const host: string = m !== null ? m[1].toLowerCase() : '';
    return WeixinChannelsShare.isShareUrl(url) || QuarkShare.isShareHost(host) ||
      BaiduShare.isShareHost(host) || PikPakShare.isShareHost(host) ||
      OneDriveShare.isShareHost(host);
  }

  private static dispatchSharedUrl(url: string): void {
    logInfo(`收到外部链接: ${redactUrlForLog(url)}`);
    if (EntryAbility.isPlatformShareUrl(url)) {
      logInfo(`[r963] 平台分享链接转解析 platform=${ShareParser.detectPlatform(url)}`);
      EntryAbility.stashSharedUrl(url);
      return;
    }
    if (!SettingsStore.getInstance().smartDownload) {
      EntryAbility.stashSharedUrl(url);
      return;
    }
    DownloadEngine.getInstance().addTask(url).then((task) => {
      return DownloadEngine.getInstance().startTask(task.id);
    }).then(() => {
      logInfo(`智能下载已开始: ${redactUrlForLog(url)}`);
    }).catch((e: Error) => {
      logError(`智能下载失败: ${e.message}`);
    });
  }

  /**
   * r921：系统分享面板（Share Kit）接收。华为官方口径：目标应用在
   * module.json5 skills 声明 ohos.want.action.sendData + UTD
   * （general.plain-text/general.text/general.hyperlink）后出现在分享
   * 面板，拉起后用 systemShare.getSharedData(want) 解析，文本/链接在
   * SharedRecord.content（抖音分享文案整段在 content 里，链接抠出来）。
   * 同步 parameters 路径抠不到时才走这里；解析失败只记日志不打扰。
   */
  private static captureSharedDataUrl(want: Want): void {
    if ((want.action ?? '') !== 'ohos.want.action.sendData') {
      return;
    }
    systemShare.getSharedData(want).then((data: systemShare.SharedData) => {
      const records: systemShare.SharedRecord[] = data.getRecords();
      for (let i: number = 0; i < records.length; i++) {
        const record: systemShare.SharedRecord = records[i];
        const candidates: string[] = [
          record.content ?? '', record.title ?? '', record.description ?? '', record.uri ?? ''
        ];
        for (let j: number = 0; j < candidates.length; j++) {
          const m: RegExpExecArray | null = /(https?:\/\/[^\s"']+)/.exec(candidates[j]);
          if (m) {
            const url: string = m[1];
            logInfo(`[r921] 系统分享解析到链接 utd=${record.utd}: ${redactUrlForLog(url)}`);
            if (EntryAbility.shareDispatchReady) {
              EntryAbility.dispatchSharedUrl(url);
            } else {
              EntryAbility.pendingSharedUrl = url;
            }
            return;
          }
        }
      }
      logWarn(`[r921] 系统分享无链接 records=${records.length}`);
    }).catch((e: Error) => {
      logWarn(`[r921] 系统分享解析失败: ${e.message}`);
    });
  }

  /**
   * r382：从 Want 里提取通知点击动作（DownloadNotifier 给终态通知挂的 WantAgent
   * 只带 notifyAction / taskId 两个 parameters）。命中就暂存（静态字段供冷启动时
   * 首页 aboutToAppear 捡，AppStorage 供已运行的首页 Watch 立即反应）并返回 true，
   * 调用方直接 return，不再走下面的 uri 路由。普通深链/分享 Want 没有这两个
   * 参数，返回 false、原样放行。
   */
  private static captureNotifyAction(want: Want): boolean {
    try {
      const params = want.parameters as Record<string, string> | undefined;
      const action: string = (params?.['notifyAction'] as string) ?? '';
      if (action.length === 0) {
        return false;
      }
      const taskId: string = (params?.['taskId'] as string) ?? '';
      EntryAbility.pendingNotifyAction = action;
      EntryAbility.pendingNotifyTaskId = taskId;
      AppStorage.setOrCreate<string>('notifyOpenAction', action);
      AppStorage.setOrCreate<string>('notifyOpenTaskId', taskId);
      logInfo(`收到通知点击: action=${action} taskId=${taskId}`);
      return true;
    } catch (e) {
      return false;
    }
  }

  private static handleMagnetUri(uri: string): void {
    logInfo(`收到磁力链接: ${redactUrlForLog(uri)}`);
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, uri);
      pasteboard.getSystemPasteboard().setData(data);
      promptAction.showToast({ message: '磁力链接需要 BT 下载，当前版本不支持；链接已复制到剪贴板' });
    } catch (e) {
      promptAction.showToast({ message: '磁力链接需要 BT 下载，当前版本不支持' });
    }
  }

  /** magnet/idmtheme 统一 Want 路由（冷/热启动共用）；冷启动 magnet 暂存待窗口就绪后提示。 */
  private static captureSpecialUri(want: Want, coldStart: boolean): boolean {
    const uri: string = want.uri ?? '';
    if (uri.startsWith('magnet:')) {
      if (coldStart) {
        EntryAbility.pendingMagnetUrl = uri;
        logInfo(`冷启动收到磁力链接（待初始化后处理）: ${redactUrlForLog(uri)}`);
      } else {
        EntryAbility.handleMagnetUri(uri);
      }
      return true;
    }
    if (uri.startsWith('idmtheme://')) {
      const id: string = uri.replace(/^idmtheme:\/\//, '').replace(/^theme\//, '').split('/')[0];
      if (id.length > 0) {
        EntryAbility.pendingThemeUrl = `https://www.apps2sd.info/theme/id/${id}`;
        logInfo(`收到主题链接: ${redactUrlForLog(EntryAbility.pendingThemeUrl)}`);
      }
      return true;
    }
    return false;
  }

  onConfigurationUpdate(config: Configuration): void {
    // r751：系统深浅登记进 Theme（'system' 模式时由它通知重画），
    // 不再无条件 notifyThemeChanged
    Theme.setSystemDark(
      config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // r249：日志落盘最先初始化（定下落盘路径，把上次运行的日志读回内存），
    // 再注册崩溃监听——崩了重开，运行日志页里才能看到崩之前的行。
    initLogger(this.context);
    logInfo(`[启动耗时] onCreate t=${Date.now()}`);
    // 崩溃记录：越早注册越好（第一个页面崩也能被记到），并把上次运行留下的崩溃记录
    // 倒进内存日志，打开“运行日志”页就能直接看到。
    CrashRecorder.init(this.context);
    CrashRecorder.loadIntoMemory();
    // r382：冷启动点通知进来时，启动 Want 就带着 notifyAction——先暂存，
    // 首页挂载后由 HomeTab.aboutToAppear 消费（此刻 UI 还不存在，不能直接处理）
    EntryAbility.captureNotifyAction(want);
    // r491：冷启动被其他应用分享拉起时，启动 Want 里带着分享链接——此刻设置
    // 与引擎都没初始化，先存静态字段，onWindowStageCreate 里再分流（智能下载
    // 开 → 直接下载；关 → 暂存给首页走粘贴入口流）
    const coldSpecial: boolean = EntryAbility.captureSpecialUri(want, true);
    const coldSharedUrl: string = coldSpecial ? '' : EntryAbility.extractUrlFromWant(want);
    if (coldSharedUrl.length > 0) {
      EntryAbility.pendingSharedUrl = coldSharedUrl;
      logInfo(`冷启动收到外部分享链接（待初始化后处理）: ${redactUrlForLog(coldSharedUrl)}`);
    } else if (!coldSpecial) {
      // r921：系统分享面板冷启动，链接在 Share Kit SharedData 里异步解析
      EntryAbility.captureSharedDataUrl(want);
    }
    // r143 临时诊断：把上次挂载留下的里程碑倒进内存日志（闪退前走到了哪一步）
    MountTrace.init(this.context);
    MountTrace.loadIntoMemory();
    // r157：FFmpeg native 追踪（定位“点转码闪退”）：把上次重封装留下的里程碑倒进内存日志
    MediaConverter.setTracePath(`${this.context.filesDir}/ffmpeg-trace.txt`);
    MediaConverter.loadTraceIntoMemory();
    logInfo('EntryAbility onCreate');
  }

  async onWindowStageCreate(windowStage: window.WindowStage): Promise<void> {
    try {
      // 首帧之前只做“首页渲染必须用到”的初始化：设置 + 下载引擎 + 公共下载目录缓存。
      // 其余 store（广告拦截/密码/书签/历史/站点设置/过滤规则/映射/快捷方式/通知退订/定时任务）
      // 挪到 loadContent 之后异步做 —— 启动页（startWindow）停留时间直接取决于这之前要等多久，
      // 少 await 10 个 preferences 读盘，冷启动能明显快一截。
      await SettingsStore.getInstance().init(this.context);
      FilterSourceStore.getInstance().registerContext(this.context);
      // r370：把应用上下文交给 Theme 并按已持久化的 themeMode 设一次应用级
      // 颜色模式——HDS 原生组件（HdsTabs 悬浮底栏材质）与 sys.color 资源只认
      // 窗口颜色模式，此前从未传播、切深色后底栏仍浅色（见 Theme.applyColorMode
      // 注）。须在设置读盘之后、loadContent 之前，首帧即跟色；运行期切换由
      // Theme.notifyThemeChanged 漏斗续传。
      // r751：首帧前登记系统深浅（只登记不通知，'system' 模式首帧即跟色）
      try {
        Theme.setSystemDark(this.context.config.colorMode ===
          ConfigurationConstant.ColorMode.COLOR_MODE_DARK, false);
      } catch (e) {
        // 读不到配置就按浅色起步，onConfigurationUpdate 后续纠正
      }
      Theme.setAppContext(this.context.getApplicationContext());
      // r153：应用级默认 UA 设成移动版。华为官方文档（metaViewport）：视口 meta 是否解析，
      // 取决于 UA 里有没有 Mobile 字段；之前只在 Web 挂载后才 setCustomUserAgent，
      // 视口判定那一刻走的还是 ArkWeb 默认 UA（不含 Mobile），meta 被禁用、视口卡在 1024，
      // 所以 r151 的 metaViewport(true) 和 r152 关总览模式都没起效。
      // setAppCustomUserAgent 是静态方法（API 20 起），在任何 Web 创建之前设一次，
      // 之后所有 Web 创建时默认 UA 就是移动版，视口 meta 从一开始就生效；
      // 具体页面的 setCustomUserAgent 优先级更高，照常按站点/桌面模式覆盖。
      try {
        const appUa: string = SettingsStore.getInstance().getEffectiveUserAgent(false);
        if (appUa.length > 0) {
          webview.WebviewController.setAppCustomUserAgent(appUa);
          logInfo('应用级默认 UA 已设为移动版');
        }
      } catch (e) {
        logWarn(`设置应用级默认 UA 失败: ${(e as Error).message}`);
      }
      // r239：CDP 调试接口——和 setAppCustomUserAgent 一样是静态方法，在任何 Web 创建
      // 之前设一次，之后所有 Web 都可被 DevTools 调试；失败只记日志（CdpFetcher 内部
      // 已 try/catch），不影响启动。HLS 的 CDP 兜底靠它读浏览器子资源响应体。
      CdpFetcher.enableDebugging();
      // r538 诊断：4 秒后自检一次 DevTools 端点是否应答（只记日志），
      // 供判读「CDP 连不上」是本进程端点没起来还是会话期问题。
      CdpFetcher.selfCheckDelayed();
      await DownloadEngine.getInstance().init(this.context);
      if (EntryAbility.pendingMagnetUrl.length > 0) {
        const magnetUri: string = EntryAbility.pendingMagnetUrl;
        EntryAbility.pendingMagnetUrl = '';
        EntryAbility.handleMagnetUri(magnetUri);
      }
      // r921：设置与引擎就绪，此后 Share Kit 异步解析到的分享链接直接分流
      EntryAbility.shareDispatchReady = true;
      // r491：冷启动分享链接在此分流（设置与引擎都已就绪）：智能下载开着走
      // 原有直接下载；关着暂存给首页走粘贴入口流（首页挂载后消费，清静态字段）
      if (EntryAbility.pendingSharedUrl.length > 0) {
        const coldUrl: string = EntryAbility.pendingSharedUrl;
        if (EntryAbility.isPlatformShareUrl(coldUrl)) {
          // r963：冷启动平台链接同样转首页解析，不走智能下载网页嗅探
          logInfo(`[r963] 冷启动平台分享链接转解析 platform=${ShareParser.detectPlatform(coldUrl)}`);
          EntryAbility.stashSharedUrl(coldUrl);
        } else if (SettingsStore.getInstance().smartDownload) {
          EntryAbility.pendingSharedUrl = '';
          DownloadEngine.getInstance().addTask(coldUrl).then((task) => {
            return DownloadEngine.getInstance().startTask(task.id);
          }).then(() => {
            logInfo(`智能下载已开始（冷启动分享）: ${redactUrlForLog(coldUrl)}`);
          }).catch((e: Error) => {
            logError(`智能下载失败（冷启动分享）: ${e.message}`);
          });
        } else {
          EntryAbility.stashSharedUrl(coldUrl);
        }
      }
      // r321：图片扩展名纠正——任务完成时按文件头魔数改名（内容与扩展名对不上
      // 系统文件管理器拒绝预览）；进程级状态监听，只注册一次。
      ImageExtensionFixer.register(this.context);
      // 公共下载目录：读缓存并激活已持久化的选择器授权（best-effort，不阻塞启动）
      PublicDownloadDir.init(this.context);
      // 记下主窗口，悬浮按钮点一下可以把它拉回前台
      const mainWindow: window.Window = await windowStage.getMainWindow();
      // 顶部沉浸：开全屏布局（内容延伸到状态栏下面），再按设置应用沉浸式
      // （applyCurrent 会按沉浸开关再设一次：开关关时退回普通布局，设置仍有效）
      await mainWindow.setWindowLayoutFullScreen(true);
      // 状态栏/导航栏背景设成全透明：不透明的实色会盖住伸到状态栏下面的网页（Google 标志顶部被截断就是它）
      await mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000'
      });
      // 沉浸式状态栏（内容延伸到状态栏，状态栏透明）
      await Immersive.applyCurrent(this.context);
      // 监听避让区变化（横竖屏/折叠/分屏切换时重算状态栏高度，写 AppStorage）
      Immersive.startAvoidAreaListener(this.context);
      // 光感按设置恢复
      if (SettingsStore.getInstance().followLightSensor) {
        LightSensor.start(this.context);
      }
      // r561/r581：子窗口承载真机证伪（永不显示的窗口内页面不运行，
      // 旁听 0/973，2026-12-11 09:22），宿主恒由主界面根层承载，子窗口
      // 代码已删；探针实测/onActive 再激活/补抓后台放行保留。
      logInfo('旁听：宿主承载=主界面根层（子窗口已删，r581）');
      logInfo('EntryAbility 初始化完成');
    } catch (e) {
      logError(`初始化失败: ${(e as Error).message}`);
    }
    logInfo(`[启动耗时] loadContent 前 t=${Date.now()}`);
    windowStage.loadContent('pages/MainTabs', (err: BusinessError) => {
      if (err) {
        // 系统有时给一个**没有 message、只有 code** 的错误对象：首页其实已经正常显示了，
        // 这条不是“加载失败”，按 W 记录并带上 code，别再当成致命错误吓自己。
        const code: number = err.code;
        const msg: string = err.message ?? '';
        if (msg.length === 0) {
          logWarn(`首页加载回调带回一个空消息的错误（code=${code}），首页已正常显示，继续`);
        } else {
          logError(`加载首页失败（code=${code}）: ${msg}`);
        }
      }
      // 通知授权：放在首页加载之后申请，避免启动阶段被系统弹窗打断
      DownloadNotifier.getInstance().ensureEnabled(this.context).then((ok: boolean) => {
        logInfo(`通知授权状态: ${ok ? '已开启' : '未开启'}`);
      }).catch((e: Error) => {
        logError(`申请通知授权失败: ${e.message}`);
      });
      // 首帧之后再把其余 store 初始化起来（不阻塞启动；各 store 都是单例、重复 init 会自己返回）
      this.initDeferred();
    });
  }

  /** 首帧之后才需要的初始化：各服务隔离并行，单个失败不跳过其余（审查表 EntryAbility:240）。 */
  private async initDeferred(): Promise<void> {
    const run = async (name: string, task: () => Promise<void>): Promise<void> => {
      try {
        await task();
      } catch (e) {
        logError(`后台初始化失败[${name}]: ${(e as Error).message}`);
      }
    };
    const ctx: Context = this.context;
    await Promise.all([
      run('SniffRuleManager', async (): Promise<void> => { SniffRuleManager.getInstance().init(ctx); }),
      run('AdBlocker', async (): Promise<void> => { await AdBlocker.getInstance().init(ctx); }),
      run('PasswordStore', async (): Promise<void> => { await PasswordStore.getInstance().init(ctx); }),
      run('CapturedLinksStore', async (): Promise<void> => { await CapturedLinksStore.getInstance().init(ctx); }),
      run('TaskMetricsStore', async (): Promise<void> => { await TaskMetricsStore.getInstance().init(ctx); }),
      run('BookmarkStore', async (): Promise<void> => { await BookmarkStore.getInstance().init(ctx); }),
      run('HistoryStore', async (): Promise<void> => { await HistoryStore.getInstance().init(ctx); }),
      run('SiteSettingsStore', async (): Promise<void> => { await SiteSettingsStore.getInstance().init(ctx); }),
      // FilterSource 只登记 context、走空闲 30 秒懒加载（或首次拦截/
      // 进规则页时 ensureLoaded 触发）；此处立即 ensureLoaded 会把
      // 12MB 订阅解析+引擎重编压回启动期，懒加载形同虚设。
      run('FilterSourceStore', async (): Promise<void> => {
        FilterSourceStore.getInstance().registerContext(ctx);
      }),
      run('UrlAppMappingStore', async (): Promise<void> => { await UrlAppMappingStore.getInstance().init(ctx); }),
      run('ShortcutStore', async (): Promise<void> => { await ShortcutStore.getInstance().init(ctx); }),
      run('NotificationOptOutStore', async (): Promise<void> => { await NotificationOptOutStore.getInstance().init(ctx); }),
      run('Scheduler', async (): Promise<void> => {
        await Scheduler.getInstance().init(ctx);
        Scheduler.getInstance().startPolling();
      })
    ]);
    await run('LegacyCookieCleanup', async (): Promise<void> => { await LegacyCookieCleanup.runOnce(ctx); });
    DownloadEngine.getInstance().dedupeLegacyGalleryVideos().then((): void => {
      logInfo('存量相册视频去重检查完成');
    }).catch((e: Error): void => {
      logWarn(`存量相册视频去重异常（不影响使用）: ${e.message}`);
    });
    logInfo('后台初始化流程执行完成');
  }

  /**
   * 收到新的 Want（其他应用分享链接、深链、或从后台拉回前台时调用）。
   * 智能下载开启时，分享来的下载链接直接新建下载；否则只记日志。
   */
  onNewWant(want: Want): void {
    if (EntryAbility.captureNotifyAction(want)) {
      return;
    }
    if (EntryAbility.captureSpecialUri(want, false)) {
      return;
    }
    const url: string = EntryAbility.extractUrlFromWant(want);
    if (url.length === 0) {
      // r921：系统分享面板热启动，链接在 Share Kit SharedData 里异步解析
      EntryAbility.captureSharedDataUrl(want);
      return;
    }
    EntryAbility.dispatchSharedUrl(url);
  }

  /** 从 Want 里取链接：深链 uri 或分享文本里的 http(s) 地址 */
  private static extractUrlFromWant(want: Want): string {
    const uri: string = want.uri ?? '';
    if (uri.startsWith('http://') || uri.startsWith('https://')) {
      return uri;
    }
    // 1dmdownload:// 或 idmdownload:// 深链：地址放在 uri 后面
    if (uri.startsWith('1dmdownload://') || uri.startsWith('idmdownload://')) {
      const rest: string = uri.substring(uri.indexOf('://') + 3);
      if (rest.startsWith('http://') || rest.startsWith('https://')) {
        return rest;
      }
      return `https://${rest}`;
    }
    // 分享来的文本（sendData）：从 parameters 里找文本。
    // r491：系统分享契约的 shareUrl 参数本身就是链接，先于文本参数检查；
    // 文本参数除原有 text 键外再认 shareText（不同来源应用键名不一）。
    try {
      const params = want.parameters as Record<string, string> | undefined;
      if (params) {
        const shareUrl: string = (params['ohos.extra.param.key.shareUrl'] as string) ?? '';
        if (shareUrl.startsWith('http://') || shareUrl.startsWith('https://')) {
          return shareUrl;
        }
        const text: string = (params['ohos.extra.param.key.text'] as string) ??
          (params['text'] as string) ?? (params['shareText'] as string) ??
          (params['ohos.extra.param.key.shareText'] as string) ?? '';
        const m: RegExpExecArray | null = /(https?:\/\/[^\s"']+)/.exec(text);
        if (m) {
          return m[1];
        }
        // 分享文本本身可能就是一条裸链接被放在 shareUrl 之外的位置
        if (shareUrl.length > 0) {
          const m2: RegExpExecArray | null = /(https?:\/\/[^\s"']+)/.exec(shareUrl);
          if (m2) {
            return m2[1];
          }
        }
      }
    } catch (e) {
      // 忽略
    }
    return '';
  }

  onForeground(): void {
    UiActivity.setForeground(true);
    // r892：光感只在前台订阅（后台停、回前台按设置重启）
    if (SettingsStore.getInstance().followLightSensor) {
      LightSensor.start(this.context);
    }
    // r886：回前台信号——HomeTab 据此查剪贴板自动提示（复制链接后重新
    // 打开 App 即弹，点下载才解析；冷启动由 HomeTab.aboutToAppear 兜底）
    const fgTick: number = AppStorage.get<number>('appForegroundTick') ?? 0;
    AppStorage.setOrCreate<number>('appForegroundTick', fgTick + 1);
    // 空闲规则加载在后台挂起的，回前台错峰恢复（缓存 1 秒、规则源 4 秒）
    AdBlocker.getInstance().resumeIdleCacheLoad();
    FilterSourceStore.getInstance().resumeIdleLoad();
    // r515：先记前台状态，浏览器上下文通道的“等 WebView 重新挂载”靠它区分前台竞态与真后台
    WebViewFetcher.setAppForeground(true);
    // 回到前台时重新应用沉浸式（主题可能在后台被光感改过）
    Immersive.applyCurrent(this.context);
    // r231：回到前台时自动续传“因应用切后台、WebView 不可用而暂停”的任务
    DownloadEngine.getInstance().resumeWebViewPausedTasks();
    // r710：回到前台有 UI 上下文了，把后台转完码但因无相册权限而未登记的
    // 视频/图片补登进系统相册（后台申请相册权限会抛 Common inner error 且不弹窗）
    // r715：补登成功后必须再跑一次去重——补登那一刻 file 才第一次有相册映射，
    // 下载完成时的 collapse 因 hasGalleryCopy=false 没搬正本，公共副本一直留着；
    // 若补登后不再去重，就会出现「相册一份 + onedm 下载目录一份」双份。
    // dedupeLegacyGalleryVideos 幂等（搬过的 filePath 已不在公共目录，自动跳过），
    // 只搬「已完成 mp4 + 公共目录 + 相册映射存在」的任务，绝不删用户唯一副本。
    MediaHelper.flushPendingGallery(this.context).then((): void => {
      DownloadEngine.getInstance().dedupeLegacyGalleryVideos().catch(() => {
        // best-effort，失败保留原状
      });
    }).catch(() => {
      // 内部已逐项兜底，这里只吞掉未预期的异常
    });
  }

  onBackground(): void {
    UiActivity.setForeground(false);
    LightSensor.stop(); // r892：后台摘光感订阅，不再每秒唤醒
    // r515：记后台状态（同 onForeground 的 r515 注）
    WebViewFetcher.setAppForeground(false);
    // r556：切后台瞬间把宿主 Web 主动再激活一次——系统随后会把它置
    // inactive（只暂停动画等、不暂停 JS），先按官方口径调 onActive 把
    // 激活态顶满，配合 AVSession 保活与后台探针，宿主在后台续跑旁听。
    // 控制器不在（宿主还没挂载）时 reactivate 内部静默返回，不刷日志。
    // r888：无旁听会话时不再无条件 onActive 再激活隐藏宿主 Web——此前
    // 每次切后台都把宿主 JS 顶回活跃态，后台挂着页面定时器空转耗电；
    // 闲置非空白页直接释放（下轮旁听照常载入），空白页交给系统挂起。
    // 有会话时保持 r556 原路（后台续跑旁听）。
    if (SniffHost.hasController() && !CdpPassiveSniffer.hasActiveSession() &&
      SniffHost.isIdleCandidate()) {
      SniffHost.blank('切后台闲置释放');
    }
    if (SniffHost.hasController() && CdpPassiveSniffer.hasActiveSession()) {
      SniffHost.reactivate();
      // r556：顺手探一次宿主在场并登记（补抓泵起轮门的同步判读靠它）；
      // 异步不阻塞 onBackground，探针内部失败自动判不在场。
      CdpPassiveSniffer.probeHostAlive().then((alive: boolean) => {
        logInfo(`旁听：切后台宿主探针${alive ? '在场，后台可续跑' : '不在场，后台补抓待回前台或下轮探针'}`);
      }).catch(() => {
        // 探针内部已兜底，这里不会真走到
      });
    }
    // 退到后台时再确认一次常驻任务（有下载在跑就保住进程）
    DownloadEngine.getInstance().refreshBackgroundState();
    // r888：切后台时记活动任务数——后台发烫先分清是真有任务在下
    // （如大文件多任务）还是空转，日志一眼可判
    let activeCount: number = 0;
    for (const t of DownloadEngine.getInstance().getAllTasks()) {
      if (t.status === TaskStatus.DOWNLOADING || t.status === TaskStatus.QUEUED) {
        activeCount++;
      }
    }
    logInfo(`EntryAbility onBackground 活动任务=${activeCount}`);
    flushLogPersist(); // r893：切后台刷掉合批日志，防被杀丢行
  }

  onWindowStageDestroy(): void {
    // r561：子窗口已停用（见 onWindowStageCreate 注），无窗口需销毁
    logInfo('EntryAbility onWindowStageDestroy');
  }

  onDestroy(): void {
    Immersive.stopAvoidAreaListener(this.context);
    Scheduler.getInstance().stopPolling();
    // 退出时按设置清除数据
    const settings: SettingsStore = SettingsStore.getInstance();
    if (settings.clearCookiesOnExit) {
      try {
        webview.WebCookieManager.clearAllCookies();
        logInfo('退出时已清除 Cookie');
      } catch (e) {
        // 忽略
      }
    }
    if (settings.clearHistoryOnExit) {
      HistoryStore.getInstance().clear().catch(() => {
        // 忽略
      });
      logInfo('退出时已清除历史');
    }
    if (settings.clearWebStorageOnExit) {
      // r182 M-26：退出时清网页存储——WebStorage.deleteAllData() 清 Web SQL + HTML5 存储
      try {
        webview.WebStorage.deleteAllData();
        logInfo('退出时已清除网页存储');
      } catch (e) {
        logInfo('退出时清除网页存储失败');
      }
    }
    if (settings.clearCacheOnExit) {
      // r182 M-26：退出时清缓存——WebviewController.removeAllCache(true) 清全部缓存（ROM + RAM）
      try {
        webview.WebviewController.removeAllCache(true);
        logInfo('退出时已清除缓存');
      } catch (e) {
        logInfo('退出时清除缓存失败');
      }
    }
    logInfo('EntryAbility onDestroy');
  }
}
