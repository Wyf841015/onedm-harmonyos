/**
 * r518：旁听专用常驻宿主 Web 的静态注册表（照 NavWebFetcher 的既有模式）。
 *
 * 背景：r517 旁听的 CDP 目标是浏览器页（BrowserLite）的 WebView——用户一回
 * 首页，BrowserLite 目标页被弹出、Web 组件销毁，播放器即死、会话断在
 * 10/1972（2026-12-05 12:28 真机）。本轮把播放器搬进根层常驻的隐藏宿主
 * Web（components/SniffHostWeb.ets，挂在 MainTabs 根 Stack 里、HdsNavigation
 * 的下层）：应用内切页（回首页/切页签）不销毁它，旁听会话统一在宿主里跑。
 * 抓取/嗅探/清单正文等既有流程仍走浏览器页，与宿主无关。
 *
 * 宿主页识别：载入时给页面 URL 追加片段标记（URL_MARK，进程内随机生成，
 * 见下），CDP 目标列表里宿主页的 URL 带该标记，CdpPassiveSniffer 据此
 * 锁定宿主目标，不会误连用户的浏览器页。SPA 路由片段（#/、#!/）不追加
 * 标记（markedUrl），免得把站点自己的路由打坏。
 *
 * r519：宿主再兼清单获取链的浏览器环节（用户停在首页时）——导航取正文
 * （fetchTextViaNav，本文件）、宿主 CDP 取正文（CdpFetcher 的宿主模式）、
 * 宿主 fetch（WebViewFetcher.fetchTextViaHost）三级都在宿主上跑；用户停在
 * 浏览器页时清单链仍走浏览器页原路，抓取阶段行为不变。
 *
 * r521：新增 isOnPage / reloadPage（强制重载，不走同 URL 复用短路）——
 * 旁听 CDP 预挂载时序（先 enable 后导航/重载）与扫掠解死结（目标片已
 * 缓冲时重载逼请求）共用；等待者与导航锁机制与 loadPage 完全一致。
 *
 * r556：另加 reactivate（切后台时调 WebviewController.onActive 再激活）
 * 与后台在场标记（探针阳性时刻，补抓起轮门据此放行）。
 * r561/r581：子窗口承载真机证伪（永不显示的窗口内页面不运行，旁听
 * 0/973，2026-12-11 09:22），承载恒为 MainTabs 根层，子窗口代码已删。
 * reactivate/探针标记/补抓后台放行保留（已验有效）。
 * 「独立第二 UIAbility」路线经官方口径证伪：UIAbility 按定义绑定
 * WindowStage+主窗口、启动即成前台独立任务，没有隐藏/后台启动形态，
 * 且拉起它必然使 EntryAbility 进 onBackground（本应用的前后台判定随之
 * 翻转），与「零打扰常驻」目标自相矛盾——子窗口是官方模型内最强变体。
 *
 * 593 审查修复（r661 起）：回调归属改认控制器对象身份（isActiveController，
 * 槽名只作登记信息）；每次主框架导航带代次（navGen）与目标 URL，等待者
 * 只认自己那次导航的 onPageBegin（begun/lastBegin，跟踪合法重定向）与
 * onPageEnd，迟到/空白/错误页回调一律过滤；超时/失败/释放的目标记入
 * staleUrl/failedUrl，同 URL 的迟到完成事件不得再把缓存页判活；blank /
 * 控制器卸载递增 navCancelGen，排队中的载入/取正文/身份握手进锁后先
 * 复核代次与最新状态再动手。另加 early script 注入通道（armEarlyScript
 * 登记、onHostPageBegin/onHostProgress 在页面早期注入）与
 * runPlaybackJavaScript（带超时竞速的播放控制脚本执行）。
 */
import webview from '@ohos.web.webview';
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';
import { hostnameOf } from '../utils/UrlUtils';

interface HostLoadWaiter {
  gen: number;
  url: string;
  resolve: (ok: boolean) => void;
  timer: number;
  /** 本次导航的 onPageBegin 是否已确认（迟到回调过滤的门） */
  begun: boolean;
  /** 最近一次 onPageBegin 的 URL（合法重定向的目标跟踪） */
  lastBegin: string;
}

/** r519：宿主导航取正文（清单宿主链的导航级）的等待者 */
interface HostNavTextWaiter {
  gen: number;
  url: string;
  resolve: (text: string) => void;
  reject: (err: Error) => void;
  timer: number;
  begun: boolean;
  lastBegin: string;
}

export class SniffHost {
  private static controller: webview.WebviewController | null = null;
  private static attached: boolean = false;
  /** 活动控制器的承载槽，恒为 'maintabs'（主界面根层，r581 子窗口已删）。 */
  private static activeSlot: string = '';
  private static standbyController: webview.WebviewController | null = null;
  private static standbySlot: string = '';
  /** r556：后台在场标记——CdpPassiveSniffer.probeHostAlive 探针的最近
   * 一次阳性时刻。后台补抓的起轮门/等待循环据此放行（同步查、带新鲜度
   * 窗口），不再凭「应用在后台」一律推定宿主已死。活动实例变更时清零。 */
  private static bgAliveAt: number = 0;
  private static readonly BG_ALIVE_FRESH_MS: number = 90000;
  private static loadedUrl: string = '';
  /** r613：提前放行（loadPageEarly）已确认文档上下文就绪的目标页——
   * onPageEnd 前 loadedUrl 尚为空，靠它让同页的下一次提前载入走复用
   * 短路（如主清单→变体清单连走两轮宿主链），不重复重载。blank/
   * onPageEnd/控制器卸载时清。普通 loadPage 不认它（旁听要整页）。 */
  private static earlyLoadedUrl: string = '';
  private static waiter: HostLoadWaiter | null = null;
  /** 导航代次：每次发起主框架导航/拨空白页递增，等待者与回调按代次对账 */
  private static navGen: number = 0;
  /** early script 通道：待注入脚本与其目标主机（空主机 = 不限） */
  private static earlyScript: string = '';
  private static earlyScriptHost: string = '';
  /** 本次导航是否已在进度窗口（10~30）注入过 early script */
  private static earlyScriptProgressInjected: boolean = false;
  /** 导航取正文正文读取中：等待者与超时保留到读取结束才统一结算 */
  private static navTextReading: boolean = false;
  /** 已超时/被释放导航的目标（归一化）：其迟到完成事件不得判活缓存 */
  private static staleUrl: string = '';
  /** 取消代次：blank/控制器卸载递增，排队请求进锁后据此放弃 */
  private static navCancelGen: number = 0;
  /** 导航/HTTP 失败的实际 URL（归一化）：同 staleUrl 的过滤用途 */
  private static failedUrl: string = '';
  /** 当前空白页是否为本类主动拨的（身份握手/释放），其 onPageEnd 才认 */
  private static blankExpected: boolean = true;
  private static navTextWaiter: HostNavTextWaiter | null = null;
  /** r519：宿主导航串行锁——loadPage（旁听载入来源页）与 fetchTextViaNav
   * （清单导航取正文）都驱动同一个宿主 Web 的主框架导航，必须排队，
   * 不许两个导航在宿主上互踩。 */
  private static navLockTail: Promise<void> = Promise.resolve();
  private static readonly NAV_TEXT_TIMEOUT_MS: number = 30000;
  /** 宿主目标页 URL 的片段标记：CDP 目标列表里据此认出宿主页。进程内
   * 随机生成（'#odh' + UUID 去横线），站点页面无法预先伪造同名片段。 */
  static readonly URL_MARK: string = '#odh' +
    util.generateRandomUUID(true).split('-').join('');

  /**
   * 按承载槽登记控制器。根层（maintabs）为唯一活动承载（r581 子窗口
   * 代码已删）；第二个根层实例只作备用。页面回调靠 isActiveController
   * 按控制器对象身份分流（槽名可能相同，不能作归属判据），只有活动
   * 控制器的回调喂进本注册表。
   */
  static setController(c: webview.WebviewController, slot: string = 'maintabs'): void {
    if (SniffHost.controller === c) {
      return;
    }
    if (!SniffHost.controller) {
      SniffHost.controller = c;
      SniffHost.activeSlot = slot;
      SniffHost.attached = true;
      SniffHost.bgAliveAt = 0;
      logInfo('旁听：宿主 Web 已挂载（根层常驻）');
    } else if (SniffHost.standbyController !== c) {
      SniffHost.standbyController = c;
      SniffHost.standbySlot = slot;
      logInfo('旁听：宿主 Web 备用实例已登记（主界面根层）');
    }
  }

  /** r556：某槽的组件销毁时清登记；活动槽被清且有备用时备用顶上。 */
  static clearController(c: webview.WebviewController): void {
    if (SniffHost.standbyController === c) {
      SniffHost.standbyController = null;
      SniffHost.standbySlot = '';
    }
    if (SniffHost.controller === c) {
      logWarn(`旁听：宿主 Web 活动实例已卸载（槽=${SniffHost.activeSlot}）`);
      SniffHost.controller = SniffHost.standbyController;
      SniffHost.activeSlot = SniffHost.standbySlot;
      SniffHost.standbyController = null;
      SniffHost.standbySlot = '';
      SniffHost.attached = SniffHost.controller !== null;
      // 同 setController 换人清理：被卸实例的页面状态对顶上者全是假的；
      // 后台存活标记一并清零，排队中的导航请求按取消代次放弃。
      SniffHost.loadedUrl = '';
      SniffHost.earlyLoadedUrl = '';
      SniffHost.bgAliveAt = 0;
      SniffHost.navGen++;
      SniffHost.navCancelGen++;
      SniffHost.blankExpected = true;
      SniffHost.failWaiter();
      SniffHost.failNavTextWaiter();
      if (SniffHost.controller) {
        logInfo(`旁听：宿主 Web 备用实例已顶上（槽=${SniffHost.activeSlot}）`);
      }
    }
  }

  /** r556：页面回调分流（旧口径，保留兼容）——只有活动槽实例的回调才喂进注册表。 */
  static isActiveSlot(slot: string): boolean {
    return SniffHost.attached && SniffHost.activeSlot === slot;
  }

  /** 回调归属判据：控制器对象身份（主备同槽名时槽名分不出来）。 */
  static isActiveController(c: webview.WebviewController): boolean {
    return SniffHost.attached && SniffHost.controller === c;
  }

  /** 登记 early script：下一次宿主导航到目标主机时在页面早期注入。
   * host 为空表示不限主机；登记即重置进度注入标记。 */
  static armEarlyScript(script: string, host: string): void {
    SniffHost.earlyScript = script;
    SniffHost.earlyScriptHost = host.trim().toLowerCase();
    SniffHost.earlyScriptProgressInjected = false;
  }

  /** 撤销 early script 登记。 */
  static disarmEarlyScript(): void {
    SniffHost.earlyScript = '';
    SniffHost.earlyScriptHost = '';
    SniffHost.earlyScriptProgressInjected = false;
  }

  private static getEarlyScriptHostname(url: string): string {
    try {
      return hostnameOf(url).toLowerCase();
    } catch (e) {
      return '';
    }
  }

  /** 当前页面是否命中 early script 的目标主机（about: 页不注入）。 */
  static matchesEarlyScriptHost(url: string): boolean {
    if (SniffHost.earlyScript.length === 0) {
      return false;
    }
    const trimmed: string = url.trim();
    if (trimmed.length === 0 || trimmed.toLowerCase().startsWith('about:')) {
      return false;
    }
    if (SniffHost.earlyScriptHost.length === 0) {
      return true;
    }
    const hostname: string = SniffHost.getEarlyScriptHostname(trimmed);
    return hostname.length > 0 && hostname.includes(SniffHost.earlyScriptHost);
  }

  private static injectEarlyScript(c: webview.WebviewController): void {
    const script: string = SniffHost.earlyScript;
    if (script.length === 0) {
      return;
    }
    try {
      c.runJavaScript(script).catch((): string => '');
    } catch (e) {
      // 页面尚未就绪/控制器已分离时注入失败不阻塞导航本身
    }
  }

  /**
   * 宿主主框架导航开始（SniffHostWeb 的 onPageBegin 转发，带控制器身份）。
   * 确认当前等待者的导航已真正开始并跟踪重定向目标（begun/lastBegin）；
   * 与缓存页/等待目标都无关的新导航使 loadedUrl/earlyLoadedUrl 失效；
   * 命中 early script 主机时立即注入一次（进度窗口再补一次）。
   */
  static onHostPageBegin(c: webview.WebviewController, url: string): void {
    if (!SniffHost.isActiveController(c)) {
      return;
    }
    if (url.length > 0 && !url.startsWith('about:')) {
      const w: HostLoadWaiter | null = SniffHost.waiter;
      if (w) {
        w.begun = true;
        w.lastBegin = url;
      }
      const nw: HostNavTextWaiter | null = SniffHost.navTextWaiter;
      if (nw) {
        nw.begun = true;
        nw.lastBegin = url;
      }
      const beginNorm: string = SniffHost.normalizeMatchUrl(url);
      const related: boolean =
        (SniffHost.loadedUrl.length > 0 &&
          SniffHost.normalizeMatchUrl(SniffHost.loadedUrl) === beginNorm) ||
        (SniffHost.earlyLoadedUrl.length > 0 &&
          SniffHost.normalizeMatchUrl(SniffHost.earlyLoadedUrl) === beginNorm) ||
        (w !== null && SniffHost.normalizeMatchUrl(w.url) === beginNorm) ||
        (nw !== null && SniffHost.normalizeMatchUrl(nw.url) === beginNorm) ||
        w !== null || nw !== null;
      if (!related) {
        SniffHost.loadedUrl = '';
        SniffHost.earlyLoadedUrl = '';
      }
    } else if (url.startsWith('about:blank') && !SniffHost.blankExpected &&
      !SniffHost.waiter && !SniffHost.navTextWaiter) {
      // 非本类主动拨的空白页：缓存页已被顶掉，不得再判复用
      SniffHost.loadedUrl = '';
      SniffHost.earlyLoadedUrl = '';
    }
    if (!SniffHost.matchesEarlyScriptHost(url)) {
      return;
    }
    SniffHost.earlyScriptProgressInjected = false;
    SniffHost.injectEarlyScript(c);
  }

  /** 宿主加载进度（SniffHostWeb 的 onProgressChange 转发）：进度 10~30
   * 窗口内补注入一次 early script（onPageBegin 时文档可能还没建好）。 */
  static onHostProgress(c: webview.WebviewController, url: string,
    progress: number): void {
    if (!SniffHost.isActiveController(c)) {
      return;
    }
    if (progress < 10 || progress > 30) {
      return;
    }
    if (SniffHost.earlyScriptProgressInjected) {
      return;
    }
    if (!SniffHost.matchesEarlyScriptHost(url)) {
      return;
    }
    SniffHost.earlyScriptProgressInjected = true;
    SniffHost.injectEarlyScript(c);
  }

  /**
   * 在宿主页执行播放控制脚本（暂停/恢复/音量等），带超时竞速：脚本
   * 挂起或页面无响应时到时即返回，不拖住调用方。无控制器/空脚本直接
   * 返回；执行错误吞掉（播放控制是尽力而为）。
   */
  static async runPlaybackJavaScript(script: string,
    timeoutMs: number = 1500): Promise<void> {
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c || !SniffHost.attached || script.length === 0) {
      return;
    }
    if (!SniffHost.isActiveController(c)) {
      return;
    }
    let timerId: number = -1;
    try {
      const timeout: Promise<string> = new Promise<string>(
        (resolve: (v: string) => void) => {
          timerId = setTimeout(() => resolve(''), timeoutMs);
        });
      await Promise.race([c.runJavaScript(script).catch((): string => ''), timeout]);
    } catch (e) {
      // 同步抛错（控制器已分离等）与脚本错误同口径吞掉
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
    }
  }

  /**
   * r556：主动再激活宿主 Web。官方口径（API 26 SDK @ohos.web.webview）：
   * Web 组件进 inactive 时系统暂停可安全暂停的内容（动画等）但不暂停
   * JavaScript，应用可调 WebviewController.onActive() 把它重新激活。
   * 应用切后台时由 EntryAbility.onBackground 调一次；控制器已与组件
   * 真分离时 onActive 抛 17100001（Init error）——正好作分离信号回给
   * 调用方（探针/自愈据此判读），不吞。
   */
  static reactivate(): boolean {
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      return false;
    }
    try {
      c.onActive();
      logInfo('旁听：宿主 Web 已调 onActive 再激活（后台续跑准备）');
      return true;
    } catch (e) {
      logWarn(`旁听：宿主 Web onActive 再激活失败（疑已分离）: ${(e as Error).message}`);
      return false;
    }
  }

  /** r556：探针结果登记（CdpPassiveSniffer.probeHostAlive 每次探完都调）。 */
  static markBackgroundAlive(alive: boolean): void {
    SniffHost.bgAliveAt = alive ? Date.now() : 0;
  }

  /** r556：后台在场是否新鲜可信（探针阳性且在新鲜度窗口内，且控制器仍挂载）。 */
  static isBackgroundAlive(): boolean {
    return SniffHost.hasController() && SniffHost.bgAliveAt > 0 &&
      (Date.now() - SniffHost.bgAliveAt) < SniffHost.BG_ALIVE_FRESH_MS;
  }

  static hasController(): boolean {
    return SniffHost.controller !== null && SniffHost.attached;
  }

  /** r519：宿主控制器出口（宿主 CDP 取流触发、宿主 fetch 注入拉流函数用）。 */
  static getController(): webview.WebviewController | null {
    return SniffHost.hasController() ? SniffHost.controller : null;
  }

  /** 串行执行一段宿主导航操作：等前一段结束（成败不影响）再跑本段。 */
  private static async runNavExclusive<T>(fn: () => Promise<T>): Promise<T> {
    const prev: Promise<void> = SniffHost.navLockTail;
    let release: () => void = () => {
    };
    SniffHost.navLockTail = new Promise<void>((res: () => void) => {
      release = res;
    });
    await prev;
    try {
      return await fn();
    } finally {
      release();
    }
  }

  static currentUrl(): string {
    return SniffHost.loadedUrl;
  }

  /**
   * 给页面 URL 加宿主标记片段。已带标记原样返回；已有 SPA 路由片段
   * （#/、#!/）原样返回（标记会打坏站点路由，且这类页靠 liveUrl 认）；
   * 其余在末尾追加标记（已有普通片段时标记跟在片段之后，
   * stripHostMark 按后缀剥除）。
   */
  static markedUrl(pageUrl: string): string {
    if (pageUrl.indexOf(SniffHost.URL_MARK) >= 0) {
      return pageUrl;
    }
    const hashAt: number = pageUrl.indexOf('#');
    if (hashAt >= 0) {
      const frag: string = pageUrl.substring(hashAt + 1);
      if (frag.startsWith('/') || frag.startsWith('!/')) {
        return pageUrl;
      }
    }
    return pageUrl + SniffHost.URL_MARK;
  }

  private static stripFrag(url: string): string {
    const at: number = url.indexOf('#');
    return at >= 0 ? url.substring(0, at) : url;
  }

  /** 剥掉末尾的宿主标记片段（没有则原样）。 */
  private static stripHostMark(url: string): string {
    return url.endsWith(SniffHost.URL_MARK) ?
      url.substring(0, url.length - SniffHost.URL_MARK.length) : url;
  }

  /**
   * URL 匹配归一化：剥宿主标记后，主体（scheme/主机/端口/路径/查询）
   * 走 normalizeBaseUrl，片段原样保留在末尾参与匹配（SPA 路由不同
   * 即不同页）。
   */
  private static normalizeMatchUrl(url: string): string {
    const stripped: string = SniffHost.stripHostMark(url);
    const hashAt: number = stripped.indexOf('#');
    if (hashAt < 0) {
      return SniffHost.normalizeBaseUrl(stripped);
    }
    return SniffHost.normalizeBaseUrl(stripped.substring(0, hashAt)) + '#' +
      stripped.substring(hashAt + 1);
  }

  /** 只比主体（不含片段）的归一化：同文档片段导航判定用。 */
  private static baseMatchUrl(url: string): string {
    return SniffHost.normalizeBaseUrl(
      SniffHost.stripFrag(SniffHost.stripHostMark(url)));
  }

  /** 宿主 Web 当前实际 URL（控制器 getUrl，同步事实）；不可用时空串。 */
  private static liveUrl(): string {
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c || !SniffHost.attached) {
      return '';
    }
    try {
      return c.getUrl() ?? '';
    } catch (e) {
      return '';
    }
  }

  /**
   * 主体归一化：scheme/主机小写、去 userinfo、去默认端口、主机尾点
   * 剥除、空路径补 '/'。解析不合规（无 scheme://、权威含空白、主机
   * 不合法、端口超范围）时原样返回，宁可匹配不上也不误判同页。
   */
  private static normalizeBaseUrl(url: string): string {
    try {
      const m: RegExpMatchArray | null =
        url.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/([^\/?#]+)(\/[^?#]*)?(\?[^#]*)?$/);
      if (!m) {
        return url;
      }
      const scheme: string = m[1].toLowerCase();
      const authority: string = m[2];
      if (/\s/.test(authority)) {
        return url;
      }
      const hostPort: string = authority.substring(authority.lastIndexOf('@') + 1);
      const hm: RegExpMatchArray | null =
        hostPort.match(/^(\[[0-9a-fA-F:.]+\]|[^:\[\]\/?#@\\\s]+)(?::([0-9]+))?$/);
      if (!hm) {
        return url;
      }
      let host: string = hm[1].toLowerCase();
      if (host.endsWith('.')) {
        host = host.substring(0, host.length - 1);
      }
      if (host.length === 0) {
        return url;
      }
      let portPart: string = '';
      if (hm[2] !== undefined) {
        const port: number = Number(hm[2]);
        if (port > 65535) {
          return url;
        }
        const isDefault: boolean = (scheme === 'http' && port === 80) ||
          (scheme === 'https' && port === 443);
        if (!isDefault) {
          portPart = ':' + port.toString();
        }
      }
      const path: string = (m[3] !== undefined && m[3].length > 0) ? m[3] : '/';
      const query: string = m[4] !== undefined ? m[4] : '';
      return scheme + '://' + host + portPart + path + query;
    } catch (e) {
      return url;
    }
  }

  /**
   * 回调 URL 是否属于目标导航：与目标归一化相等即认；不等时只有本次
   * 导航已 begin（begun）且与最近一次 begin 的重定向目标相等才认，
   * 且已记 stale/failed 的 URL 永不认（迟到回调过滤）。
   */
  private static urlMatchesTarget(url: string, target: string,
    begun: boolean = false, lastBegin: string = ''): boolean {
    if (url.length === 0 || target.length === 0 || url.startsWith('about:')) {
      return false;
    }
    const urlNorm: string = SniffHost.normalizeMatchUrl(url);
    if (urlNorm === SniffHost.normalizeMatchUrl(target)) {
      return true;
    }
    if (!begun || lastBegin.length === 0) {
      return false;
    }
    if (urlNorm === SniffHost.staleUrl || urlNorm === SniffHost.failedUrl) {
      return false;
    }
    return urlNorm === SniffHost.normalizeMatchUrl(lastBegin);
  }

  /** 目标页已确认载入：清掉同 URL 的 stale/failed 记账。 */
  private static clearStaleFor(url: string): void {
    const norm: string = SniffHost.normalizeMatchUrl(url);
    if (norm === SniffHost.staleUrl) {
      SniffHost.staleUrl = '';
    }
    if (norm === SniffHost.failedUrl) {
      SniffHost.failedUrl = '';
    }
  }

  private static failWaiter(): void {
    const w: HostLoadWaiter | null = SniffHost.waiter;
    if (w) {
      SniffHost.waiter = null;
      clearTimeout(w.timer);
      w.resolve(false);
    }
  }

  /**
   * 把页面载入宿主并等主文档加载结束（onPageEnd）。已在同一 URL 上直接
   * 返回 true（同任务重开会话复用）。主框架导航错误/主文档 HTTP 错误会
   * 提前失败；25 秒超时返回 false。r519：全程走宿主导航串行锁，与清单
   * 导航取正文（fetchTextViaNav）排队，不互踩。排队期间被 blank/卸载
   * 取消（navCancelGen 变化）的请求进锁后直接放弃。
   */
  static async loadPage(pageUrl: string): Promise<boolean> {
    const epoch: number = SniffHost.navCancelGen;
    return await SniffHost.runNavExclusive<boolean>(async (): Promise<boolean> => {
      return await SniffHost.loadPageLocked(pageUrl, false, false, epoch);
    });
  }

  /**
   * r613：提前版载入——只等文档上下文就绪（location 已切到目标页且
   * readyState 非 loading，即 DOM 解析完、deferred 脚本已跑），不等整页
   * 子资源（广告/图片/播放器）加载完的 onPageEnd。清单宿主链与挂起
   * 补片的宿主 CDP/fetch 两级只需来源页上下文（origin/Referer/Cookie），
   * 12:02 真机段载入等了约 2 秒才注入 fetch，其中大半是子资源等待。
   * 旁听会话仍走 loadPage 整页等待（要播放器真跑起来），不走这里。
   * URL 归一化匹配才提前放行：站点重定向到别的路径时轮询不命中、
   * 自动退回 onPageEnd 等待，不误放行旧页上下文。
   */
  static async loadPageEarly(pageUrl: string): Promise<boolean> {
    const epoch: number = SniffHost.navCancelGen;
    return await SniffHost.runNavExclusive<boolean>(async (): Promise<boolean> => {
      return await SniffHost.loadPageLocked(pageUrl, false, true, epoch);
    });
  }

  /** r521：宿主当前是否就停在该来源页上（以 liveUrl 为准，归一化匹配）。 */
  static isOnPage(pageUrl: string): boolean {
    if (pageUrl.length === 0) {
      return false;
    }
    const live: string = SniffHost.liveUrl();
    if (live.length === 0 || live.startsWith('about:')) {
      return false;
    }
    return SniffHost.normalizeMatchUrl(live) ===
      SniffHost.normalizeMatchUrl(pageUrl);
  }

  /**
   * r521：强制重载来源页——已在该页也真重载（不走 loadPage 的同 URL 复用
   * 短路）。两个用途：①旁听 CDP 预挂载后宿主已在来源页时，重载让播放器
   * 首批请求在 Network.enable 之后重发（消灭载页期盲区）；②扫掠解死结
   * （目标片已被播放器缓冲、不会再发请求时，重载逼它重新请求）。
   * 与 loadPage 走同一把导航串行锁、同一套等待者/onPageEnd 兑现机制。
   */
  static async reloadPage(pageUrl: string): Promise<boolean> {
    const epoch: number = SniffHost.navCancelGen;
    return await SniffHost.runNavExclusive<boolean>(async (): Promise<boolean> => {
      return await SniffHost.loadPageLocked(pageUrl, true, false, epoch);
    });
  }

  private static async loadPageLocked(pageUrl: string, force: boolean,
    early: boolean, epoch: number): Promise<boolean> {
    if (epoch !== SniffHost.navCancelGen) {
      logInfo('旁听：宿主载入请求在排队期间已被取消，放弃');
      return false;
    }
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      return false;
    }
    const target: string = SniffHost.markedUrl(pageUrl);
    const targetNorm: string = SniffHost.normalizeMatchUrl(target);
    const live: string = SniffHost.liveUrl();
    const liveMatches: boolean = live.length > 0 &&
      SniffHost.normalizeMatchUrl(live) === targetNorm;
    // 复用短路须 liveUrl 与缓存双确认：缓存可能已被迟到导航顶掉
    if (!force && liveMatches && SniffHost.loadedUrl.length > 0 &&
      SniffHost.normalizeMatchUrl(SniffHost.loadedUrl) === targetNorm) {
      logInfo('旁听：宿主已在目标页，复用当前页');
      return true;
    }
    if (early && !force && liveMatches && SniffHost.earlyLoadedUrl.length > 0 &&
      SniffHost.normalizeMatchUrl(SniffHost.earlyLoadedUrl) === targetNorm) {
      logInfo('旁听：宿主文档上下文已就绪（提前放行页），复用当前页');
      return true;
    }
    // 同文档片段导航：主体相同、仅片段不同时 loadUrl 只改片段不重载，
    // 发完以 liveUrl 复核确认即算到达，不进等待者流程
    if (!force && live.length > 0 && !live.startsWith('about:') &&
      SniffHost.baseMatchUrl(live) === SniffHost.baseMatchUrl(target) &&
      !liveMatches) {
      try {
        c.loadUrl(target);
      } catch (e) {
        logWarn(`旁听：宿主片段导航失败: ${(e as Error).message}`);
        return false;
      }
      const after: string = SniffHost.liveUrl();
      if (after.length > 0 &&
        SniffHost.normalizeMatchUrl(after) === targetNorm) {
        SniffHost.loadedUrl = after;
        SniffHost.earlyLoadedUrl = '';
        SniffHost.clearStaleFor(target);
        logInfo('旁听：宿主同文档片段导航已确认');
        return true;
      }
    }
    const loadStart: number = Date.now();
    SniffHost.failWaiter();
    const gen: number = ++SniffHost.navGen;
    // 新导航开始即失效旧缓存，仅在对应导航确认就绪后更新
    SniffHost.loadedUrl = '';
    SniffHost.earlyLoadedUrl = '';
    SniffHost.blankExpected = false;
    const p: Promise<boolean> = new Promise<boolean>((resolve: (ok: boolean) => void) => {
      const timer: number = setTimeout(() => {
        if (SniffHost.waiter && SniffHost.waiter.gen === gen) {
          SniffHost.waiter = null;
          SniffHost.staleUrl = SniffHost.normalizeMatchUrl(target);
          try {
            SniffHost.controller?.stop();
          } catch (e) {
            // 控制器已分离时 stop 抛错不影响超时结算
          }
        }
        logWarn('旁听：宿主页面加载超时（25 秒）');
        resolve(false);
      }, 25000);
      SniffHost.waiter = {
        gen: gen, url: target, resolve: resolve, timer: timer,
        begun: false, lastBegin: ''
      };
    });
    try {
      c.loadUrl(target);
      logInfo(force ? `旁听：宿主页重载来源页 ${pageUrl.substring(0, 100)}`
        : `旁听：宿主载入来源页 ${pageUrl.substring(0, 100)}`);
    } catch (e) {
      SniffHost.failWaiter();
      logWarn(`旁听：宿主 loadUrl 失败: ${(e as Error).message}`);
      return false;
    }
    if (!early) {
      return await p;
    }
    // r613：与 onPageEnd 等待者竞速——文档上下文先就绪就提前放行并
    // 注销等待者（页面继续在后台加载，onPageEnd 到时只更新 loadedUrl）；
    // 轮询不命中（重定向/慢文档）则由等待者按原口径兑现/超时。
    // 提前放行须代次与控制器身份仍是本次导航的，防排队/换人后误放。
    let settled: boolean = false;
    const earlyP: Promise<boolean> = SniffHost.pollContextReady(c, target,
      () => settled).then((ok: boolean): boolean => {
      if (ok && !settled && gen === SniffHost.navGen &&
        SniffHost.controller === c) {
        settled = true;
        const w: HostLoadWaiter | null = SniffHost.waiter;
        if (w && w.gen === gen) {
          SniffHost.waiter = null;
          clearTimeout(w.timer);
        }
        SniffHost.earlyLoadedUrl = target;
        SniffHost.clearStaleFor(target);
        logInfo(`旁听：宿主文档上下文就绪，提前放行（载入后 ${Date.now() - loadStart}ms，不等整页子资源）`);
        return true;
      }
      return false;
    });
    const pageP: Promise<boolean> = p.then((ok: boolean): boolean => {
      settled = true;
      return ok;
    });
    return await Promise.race([earlyP, pageP]);
  }

  /** r613：轮询宿主文档上下文是否已切到目标页且 DOM 解析完。 */
  private static async pollContextReady(c: webview.WebviewController,
    target: string, isSettled: () => boolean): Promise<boolean> {
    const want: string = SniffHost.normalizeMatchUrl(target);
    const deadline: number = Date.now() + 25000;
    while (!isSettled() && Date.now() < deadline) {
      await new Promise<void>((res: () => void) => {
        setTimeout(res, 150);
      });
      if (isSettled()) {
        return false;
      }
      let out: string = '';
      try {
        out = await Promise.race([
          c.runJavaScript('(location.href + \'|\' + document.readyState)'),
          new Promise<string>((res: (v: string) => void) => {
            setTimeout(() => res(''), 400);
          })
        ]);
      } catch (e) {
        continue;
      }
      const bar: number = out.lastIndexOf('|');
      if (bar <= 0) {
        continue;
      }
      const href: string = out.substring(0, bar).replace(/^"|"$/g, '');
      const state: string = out.substring(bar + 1).replace(/"$/, '');
      if (SniffHost.normalizeMatchUrl(href) === want && state !== 'loading') {
        return true;
      }
    }
    return false;
  }

  /**
   * r519：宿主导航取正文（清单宿主链的导航级）——手法与 NavWebFetcher 的
   * 导航取流逐项同款（真实导航带 Referer、不走 fetch 无 CORS、onPageEnd 后
   * 读 document 的 textContent），只是 Web 换成根层常驻宿主：用户停在首页
   * 时浏览器页的取流 Web 已随 BrowserLite 弹出销毁，宿主还在。
   * 注意：这一级会把宿主页换成清单文档（来源页被顶掉），所以在宿主链里
   * 排最后（CDP/fetch 两级先用页面上下文）；与 loadPage 走同一把导航锁。
   * 超时 30 秒；导航/HTTP 错误经 onNavError/onHttpError 提前失败。
   */
  static async fetchTextViaNav(url: string, referer: string): Promise<string> {
    const epoch: number = SniffHost.navCancelGen;
    return await SniffHost.runNavExclusive<string>(async (): Promise<string> => {
      return await SniffHost.fetchTextViaNavLocked(url, referer, epoch);
    });
  }

  private static async fetchTextViaNavLocked(url: string, referer: string,
    epoch: number): Promise<string> {
    if (epoch !== SniffHost.navCancelGen) {
      throw new Error('宿主导航取正文在排队期间已被取消');
    }
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      throw new Error('宿主 Web 未挂载');
    }
    if (SniffHost.navTextWaiter) {
      throw new Error('宿主导航取正文正忙');
    }
    const gen: number = ++SniffHost.navGen;
    SniffHost.loadedUrl = '';
    SniffHost.earlyLoadedUrl = '';
    SniffHost.blankExpected = false;
    SniffHost.navTextReading = false;
    const p: Promise<string> = new Promise<string>((resolve: (text: string) => void,
      reject: (err: Error) => void) => {
      const timer: number = setTimeout(() => {
        if (SniffHost.navTextWaiter && SniffHost.navTextWaiter.gen === gen) {
          SniffHost.navTextWaiter = null;
          SniffHost.navTextReading = false;
          SniffHost.staleUrl = SniffHost.normalizeMatchUrl(url);
          try {
            SniffHost.controller?.stop();
          } catch (e) {
            // 同 loadPage 超时：stop 失败不影响结算
          }
          reject(new Error('宿主导航取正文超时'));
        }
      }, SniffHost.NAV_TEXT_TIMEOUT_MS);
      SniffHost.navTextWaiter = {
        gen: gen, url: url, resolve: resolve, reject: reject, timer: timer,
        begun: false, lastBegin: ''
      };
    });
    try {
      const headers: Array<webview.WebHeader> = [];
      if (referer.length > 0) {
        headers.push({ headerKey: 'Referer', headerValue: referer });
      }
      logInfo(`清单（宿主）：导航取正文: ${url.substring(0, 120)}`);
      c.loadUrl(url, headers);
    } catch (e) {
      // 还没人 await 上面的 p：直接清掉等待者再抛，别留无人处理的 rejected promise
      SniffHost.clearNavTextWaiter();
      throw new Error(`宿主导航失败: ${(e as Error).message}`);
    }
    return await p;
  }

  /** 只清登记不兑现（loadUrl 同步抛错时用：等待的 promise 随即被放弃） */
  private static clearNavTextWaiter(): void {
    const w: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (w) {
      SniffHost.navTextWaiter = null;
      SniffHost.navTextReading = false;
      clearTimeout(w.timer);
    }
  }

  private static failNavTextWaiter(): void {
    const w: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (w) {
      SniffHost.navTextWaiter = null;
      SniffHost.navTextReading = false;
      clearTimeout(w.timer);
      w.reject(new Error('宿主导航取正文被中断'));
    }
  }

  /**
   * onPageEnd 且正有人等导航正文时：读当前文档正文兑现等待者（读法同
   * NavWebFetcher）。等待者与超时保留到正文读取结束才统一结算
   * （finish），读取期间导航锁不释放、blank/卸载可中断；读到的页面
   * URL 与目标不符（迟到/重定向未跟踪）时不结算，继续等真正的
   * onPageEnd 或超时。runJavaScript 结果的 JSON 字符串包装用
   * JSON.parse 解码并校验类型，解析失败才退回手工转义替换。
   */
  private static settleNavTextWaiter(): void {
    const w: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (!w || SniffHost.navTextReading) {
      return;
    }
    SniffHost.navTextReading = true;
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      SniffHost.navTextWaiter = null;
      SniffHost.navTextReading = false;
      clearTimeout(w.timer);
      w.reject(new Error('宿主 Web 未挂载'));
      return;
    }
    const finish = (text: string, err: Error | null): void => {
      if (SniffHost.navTextWaiter !== w) {
        return;
      }
      SniffHost.navTextWaiter = null;
      SniffHost.navTextReading = false;
      clearTimeout(w.timer);
      if (err !== null) {
        w.reject(err);
      } else {
        SniffHost.clearStaleFor(w.url);
        w.resolve(text);
      }
    };
    try {
      const js: string = '(function(){try{var u=location.href;var b=document.body;' +
        'var t=\'\';var src=\'\';' +
        'if(b){t=b.textContent||\'\';src=\'TC\';' +
        'if(!t){t=b.innerText||\'\';src=\'IT\';}}' +
        'if(!t){var d=document.documentElement;if(d){t=d.textContent||\'\';src=\'DE\';}}' +
        'if(!src){src=\'NB\';}' +
        'return u+\'\\n\'+src+\':\'+t;}catch(e){return \'err:\'+e.message;}})()';
      c.runJavaScript(js)
        .then((ret: string): void => {
          if (SniffHost.navTextWaiter !== w) {
            return;
          }
          let raw: string = ret ?? '';
          if (raw.length >= 2 && raw.startsWith('"') && raw.endsWith('"')) {
            const inner: string = raw.substring(1, raw.length - 1);
            let parsed: string | undefined = undefined;
            try {
              const v: Object = JSON.parse(raw) as Object;
              if (typeof v === 'string') {
                parsed = v as string;
              }
            } catch (e) {
              // 不是合法 JSON 字符串包装：退回手工替换
            }
            raw = parsed !== undefined ? parsed : inner
              .replace(/\\n/g, '\n')
              .replace(/\\t/g, '\t')
              .replace(/\\r/g, '\r')
              .replace(/\\"/g, '"')
              .replace(/\\\\/g, '\\');
          }
          if (raw.indexOf('err:') === 0) {
            finish('', new Error(raw));
            return;
          }
          const nl: number = raw.indexOf('\n');
          let pageUrl: string = '';
          let text: string = raw;
          if (nl >= 0) {
            pageUrl = raw.substring(0, nl);
            text = raw.substring(nl + 1);
          }
          let src: string = '';
          if (text.length >= 3 && (text.startsWith('TC:') || text.startsWith('IT:') ||
            text.startsWith('DE:') || text.startsWith('NB:'))) {
            src = text.substring(0, 2);
            text = text.substring(3);
          }
          logInfo(`清单（宿主）：导航取正文完成: 页=${pageUrl.substring(0, 100)} 来源=${src} 长度=${text.length}`);
          if (pageUrl.length > 0 &&
            !SniffHost.urlMatchesTarget(pageUrl, w.url, w.begun, w.lastBegin)) {
            // 读到的是别的文档（迟到回调/未跟踪重定向）：不结算，
            // 放开读取标记等真正的完成事件，超时仍在保护
            if (SniffHost.navTextWaiter === w) {
              SniffHost.navTextReading = false;
            }
            return;
          }
          finish(text, null);
        })
        .catch((e: Error) => {
          finish('', new Error(`宿主读正文失败: ${e.message}`));
        });
    } catch (e) {
      finish('', new Error(`宿主读正文失败: ${(e as Error).message}`));
    }
  }

  /**
   * 释放宿主：停加载并置空页——播放器随页面销毁而停，不许留一个在后台
   * 偷偷播的播放器。会话结束（完成/暂停/取消/删除/判死）的统一出口都
   * 会调到这里。首次加载尚未 onPageEnd 时也照样 stop+置空（进行中的
   * 导航纳入释放判定）；被释放目标记 stale，其迟到完成事件不判活。
   * r539：置空的目标是带标记的空白页（about:blank+URL_MARK）——宿主
   * 静息时也带着片段标记，下一轮旁听预挂载在 CDP 目标列表里能直接凭
   * 标记认出它。
   */
  /** r868：宿主是否闲置可挂起（无等待者、停在非空白页）——调用方连续
   * 两次（间隔30秒）都闲置且无旁听会话才 blank，防误杀。 */
  static isIdleCandidate(): boolean {
    return SniffHost.controller !== null && !SniffHost.waiter &&
      !SniffHost.navTextWaiter && !SniffHost.navTextReading &&
      SniffHost.loadedUrl.length > 0 &&
      !SniffHost.loadedUrl.startsWith('about:');
  }

  static blank(reason: string): void {
    const pendingUrl: string = SniffHost.waiter ? SniffHost.waiter.url :
      (SniffHost.navTextWaiter ? SniffHost.navTextWaiter.url : SniffHost.loadedUrl);
    if (pendingUrl.length > 0 && !pendingUrl.startsWith('about:')) {
      SniffHost.staleUrl = SniffHost.normalizeMatchUrl(pendingUrl);
    }
    SniffHost.navGen++;
    SniffHost.navCancelGen++;
    SniffHost.blankExpected = true;
    SniffHost.failWaiter();
    SniffHost.failNavTextWaiter();
    const c: webview.WebviewController | null = SniffHost.controller;
    SniffHost.loadedUrl = '';
    SniffHost.earlyLoadedUrl = '';
    if (c) {
      try {
        try {
          c.stop();
        } catch (e) {
          // stop 失败不挡置空导航
        }
        c.loadUrl('about:blank' + SniffHost.URL_MARK);
        logInfo(`旁听：宿主已释放（${reason}）`);
      } catch (e) {
        logWarn(`旁听：宿主释放失败: ${(e as Error).message}`);
      }
    }
  }

  /** 提前放行页是否仍真实在场：earlyLoadedUrl 非空、未记 stale/failed，
   * 且 liveUrl 归一化与之相等。 */
  private static earlyPageActive(): boolean {
    if (SniffHost.earlyLoadedUrl.length === 0) {
      return false;
    }
    const norm: string = SniffHost.normalizeMatchUrl(SniffHost.earlyLoadedUrl);
    if (norm === SniffHost.staleUrl || norm === SniffHost.failedUrl) {
      return false;
    }
    const live: string = SniffHost.liveUrl();
    return live.length > 0 && SniffHost.normalizeMatchUrl(live) === norm;
  }

  /**
   * r539：身份握手——把正闲置的宿主拨到带标记的空白页，让随后 listTargets
   * 能凭片段标记在目标列表里确定性认出宿主（预挂载用）。走导航串行锁，
   * 与 loadPage/fetchTextViaNav 排队不互踩；只拨页不等加载完成（空白页
   * 无网络往返）。宿主已带标记时空转。调用方（CdpPassiveSniffer 的
   * preConnect）只在无会话、宿主闲置时调；宿主若正停在清单文档等别家
   * 页面上，那页本就是一次性取正文的落点，拨走不丢任何状态。
   * 进锁后重新复核：排队期间被取消、控制器已更换、有等待者在等、
   * 页面已带标记或提前放行页仍在场时一律不拨，免得把有效页面置空。
   */
  static async pokeIdentityMark(): Promise<void> {
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      return;
    }
    if (SniffHost.loadedUrl.indexOf(SniffHost.URL_MARK) >= 0) {
      return;
    }
    if (SniffHost.earlyPageActive()) {
      return;
    }
    const epoch: number = SniffHost.navCancelGen;
    await SniffHost.runNavExclusive<void>(async (): Promise<void> => {
      if (epoch !== SniffHost.navCancelGen || SniffHost.controller !== c ||
        SniffHost.waiter || SniffHost.navTextWaiter ||
        SniffHost.loadedUrl.indexOf(SniffHost.URL_MARK) >= 0 ||
        SniffHost.earlyPageActive()) {
        return;
      }
      SniffHost.navGen++;
      SniffHost.blankExpected = true;
      SniffHost.loadedUrl = '';
      SniffHost.earlyLoadedUrl = '';
      try {
        c.loadUrl('about:blank' + SniffHost.URL_MARK);
      } catch (e) {
        logWarn(`旁听：宿主身份握手拨页失败: ${(e as Error).message}`);
      }
    });
  }

  /**
   * 主文档加载结束。只认当前等待者那次导航的完成事件：等待者须已
   * begin 且回调 URL 与目标/重定向目标匹配（urlMatchesTarget），
   * 前次超时/提前放行/空白页的迟到回调不得兑现下一次等待者。
   * 无等待者时仅在 URL 未记 stale/failed 时更新缓存页。
   */
  static onPageEnd(url: string): void {
    if (url.startsWith('about:blank')) {
      if (SniffHost.blankExpected && !SniffHost.waiter &&
        !SniffHost.navTextWaiter) {
        SniffHost.loadedUrl = url;
        SniffHost.earlyLoadedUrl = '';
      }
      return;
    }
    if (url.length === 0 || url.startsWith('about:') ||
      url.startsWith('arkweb-error:')) {
      return;
    }
    // r519：导航取正文的等待者优先（它在等这一页的正文）；没有它时才是
    // loadPage 的加载等待者。两者由导航锁串行，同一时刻只会有一个在等。
    const nw: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (nw) {
      if (!nw.begun ||
        !SniffHost.urlMatchesTarget(url, nw.url, nw.begun, nw.lastBegin)) {
        return;
      }
      SniffHost.loadedUrl = url;
      SniffHost.earlyLoadedUrl = '';
      SniffHost.settleNavTextWaiter();
      return;
    }
    const w: HostLoadWaiter | null = SniffHost.waiter;
    if (w) {
      if (!w.begun ||
        !SniffHost.urlMatchesTarget(url, w.url, w.begun, w.lastBegin)) {
        return;
      }
      SniffHost.loadedUrl = url;
      SniffHost.earlyLoadedUrl = '';
      SniffHost.waiter = null;
      clearTimeout(w.timer);
      SniffHost.clearStaleFor(w.url);
      SniffHost.clearStaleFor(url);
      w.resolve(true);
      return;
    }
    const norm: string = SniffHost.normalizeMatchUrl(url);
    if (norm !== SniffHost.staleUrl && norm !== SniffHost.failedUrl) {
      SniffHost.loadedUrl = url;
      SniffHost.earlyLoadedUrl = '';
    }
  }

  /** 主框架导航失败才算加载失败（子资源错误不关宿主的事） */
  static onNavError(code: number, info: string, url: string): void {
    SniffHost.handleNavFailure(`导航失败（错误 ${code}: ${info}）`, url);
  }

  /** 主文档 HTTP 错误（如来源页本身 403）：页面进不去，加载按失败算 */
  static onHttpError(code: number, url: string): void {
    SniffHost.handleNavFailure(`HTTP 错误 ${code}`, url);
  }

  /**
   * 导航/HTTP 失败统一处理：只认当前等待者那次导航（已 begin 且 URL
   * 匹配目标/重定向目标）的失败，迟到/无关错误不拒绝当前请求；
   * 命中时记 stale/failed 并失效缓存。无等待者时若失败的是缓存页
   * 本身，同样失效缓存。
   */
  private static handleNavFailure(desc: string, url: string): void {
    if (url.length === 0 || url.startsWith('about:')) {
      return;
    }
    const w: HostLoadWaiter | null = SniffHost.waiter;
    if (w && w.begun &&
      SniffHost.urlMatchesTarget(url, w.url, w.begun, w.lastBegin)) {
      logWarn(`旁听：宿主页面${desc}`);
      SniffHost.staleUrl = SniffHost.normalizeMatchUrl(w.url);
      SniffHost.failedUrl = SniffHost.normalizeMatchUrl(url);
      SniffHost.loadedUrl = '';
      SniffHost.earlyLoadedUrl = '';
      SniffHost.failWaiter();
      return;
    }
    const nw: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (nw && nw.begun &&
      SniffHost.urlMatchesTarget(url, nw.url, nw.begun, nw.lastBegin)) {
      logWarn(`清单（宿主）：导航取正文${desc}`);
      SniffHost.staleUrl = SniffHost.normalizeMatchUrl(nw.url);
      SniffHost.failedUrl = SniffHost.normalizeMatchUrl(url);
      SniffHost.loadedUrl = '';
      SniffHost.earlyLoadedUrl = '';
      SniffHost.failNavTextWaiter();
      return;
    }
    if (!w && !nw) {
      const norm: string = SniffHost.normalizeMatchUrl(url);
      const loadedNorm: string = SniffHost.loadedUrl.length > 0 ?
        SniffHost.normalizeMatchUrl(SniffHost.loadedUrl) : '';
      const earlyNorm: string = SniffHost.earlyLoadedUrl.length > 0 ?
        SniffHost.normalizeMatchUrl(SniffHost.earlyLoadedUrl) : '';
      if (norm === loadedNorm || norm === earlyNorm) {
        logWarn(`旁听：宿主缓存页${desc}，失效缓存`);
        SniffHost.staleUrl = norm;
        SniffHost.failedUrl = norm;
        SniffHost.loadedUrl = '';
        SniffHost.earlyLoadedUrl = '';
      }
    }
  }
}
