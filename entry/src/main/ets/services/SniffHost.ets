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
 * 宿主页识别：载入时给页面 URL 追加片段标记 #odh518（服务端渲染页不受
 * 片段影响；片段不进 Referer、不发往服务器），CDP 目标列表里宿主页的 URL
 * 带该标记，CdpPassiveSniffer 据此锁定宿主目标，不会误连用户的浏览器页。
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
 */
import webview from '@ohos.web.webview';
import { logInfo, logWarn } from '../utils/Logger';

interface HostLoadWaiter {
  url: string;
  resolve: (ok: boolean) => void;
  timer: number;
}

/** r519：宿主导航取正文（清单宿主链的导航级）的等待者 */
interface HostNavTextWaiter {
  url: string;
  resolve: (text: string) => void;
  reject: (err: Error) => void;
  timer: number;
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
   * 窗口），不再凭「应用在后台」一律推定宿主已死。 */
  private static bgAliveAt: number = 0;
  private static readonly BG_ALIVE_FRESH_MS: number = 90000;
  private static loadedUrl: string = '';
  /** r613：提前放行（loadPageEarly）已确认文档上下文就绪的目标页——
   * onPageEnd 前 loadedUrl 尚为空，靠它让同页的下一次提前载入走复用
   * 短路（如主清单→变体清单连走两轮宿主链），不重复重载。blank/
   * onPageEnd/控制器卸载时清。普通 loadPage 不认它（旁听要整页）。 */
  private static earlyLoadedUrl: string = '';
  private static waiter: HostLoadWaiter | null = null;
  private static navTextWaiter: HostNavTextWaiter | null = null;
  /** r519：宿主导航串行锁——loadPage（旁听载入来源页）与 fetchTextViaNav
   * （清单导航取正文）都驱动同一个宿主 Web 的主框架导航，必须排队，
   * 不许两个导航在宿主上互踩。 */
  private static navLockTail: Promise<void> = Promise.resolve();
  private static readonly NAV_TEXT_TIMEOUT_MS: number = 30000;
  /** 宿主目标页 URL 的片段标记：CDP 目标列表里据此认出宿主页 */
  static readonly URL_MARK: string = '#odh518';

  /**
   * 按承载槽登记控制器。根层（maintabs）为唯一活动承载（r581 子窗口
   * 代码已删）；第二个根层实例只作备用。页面回调靠 isActiveSlot 分流，
   * 只有活动槽的回调喂进本注册表。
   */
  static setController(c: webview.WebviewController, slot: string = 'maintabs'): void {
    if (SniffHost.controller === c) {
      return;
    }
    if (!SniffHost.controller) {
      SniffHost.controller = c;
      SniffHost.activeSlot = slot;
      SniffHost.attached = true;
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
      // 同 setController 换人清理：被卸实例的页面状态对顶上者全是假的
      SniffHost.loadedUrl = '';
      SniffHost.earlyLoadedUrl = '';
      SniffHost.failWaiter();
      SniffHost.failNavTextWaiter();
      if (SniffHost.controller) {
        logInfo(`旁听：宿主 Web 备用实例已顶上（槽=${SniffHost.activeSlot}）`);
      }
    }
  }

  /** r556：页面回调分流——只有活动槽实例的回调才喂进注册表。 */
  static isActiveSlot(slot: string): boolean {
    return SniffHost.attached && SniffHost.activeSlot === slot;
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

  /** r556：后台在场是否新鲜可信（探针阳性且在新鲜度窗口内）。 */
  static isBackgroundAlive(): boolean {
    return SniffHost.bgAliveAt > 0 &&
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

  /** 给页面 URL 加宿主标记片段（已有片段则原样返回） */
  static markedUrl(pageUrl: string): string {
    if (pageUrl.indexOf('#') >= 0) {
      return pageUrl;
    }
    return pageUrl + SniffHost.URL_MARK;
  }

  private static stripFrag(url: string): string {
    const at: number = url.indexOf('#');
    return at >= 0 ? url.substring(0, at) : url;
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
   * 导航取正文（fetchTextViaNav）排队，不互踩。
   */
  static async loadPage(pageUrl: string): Promise<boolean> {
    return await SniffHost.runNavExclusive<boolean>(async (): Promise<boolean> => {
      return await SniffHost.loadPageLocked(pageUrl, false, false);
    });
  }

  /**
   * r613：提前版载入——只等文档上下文就绪（location 已切到目标页且
   * readyState 非 loading，即 DOM 解析完、deferred 脚本已跑），不等整页
   * 子资源（广告/图片/播放器）加载完的 onPageEnd。清单宿主链与挂起
   * 补片的宿主 CDP/fetch 两级只需来源页上下文（origin/Referer/Cookie），
   * 12:02 真机段载入等了约 2 秒才注入 fetch，其中大半是子资源等待。
   * 旁听会话仍走 loadPage 整页等待（要播放器真跑起来），不走这里。
   * URL 精确匹配（去片段）才提前放行：站点重定向到别的路径时轮询
   * 永不命中、自动退回 onPageEnd 等待，不误放行旧页上下文。
   */
  static async loadPageEarly(pageUrl: string): Promise<boolean> {
    return await SniffHost.runNavExclusive<boolean>(async (): Promise<boolean> => {
      return await SniffHost.loadPageLocked(pageUrl, false, true);
    });
  }

  /** r521：宿主当前是否就停在该来源页上（片段不计，标记/无标记都算同页）。 */
  static isOnPage(pageUrl: string): boolean {
    if (pageUrl.length === 0 || SniffHost.loadedUrl.length === 0) {
      return false;
    }
    return SniffHost.stripFrag(SniffHost.loadedUrl) === SniffHost.stripFrag(pageUrl);
  }

  /**
   * r521：强制重载来源页——已在该页也真重载（不走 loadPage 的同 URL 复用
   * 短路）。两个用途：①旁听 CDP 预挂载后宿主已在来源页时，重载让播放器
   * 首批请求在 Network.enable 之后重发（消灭载页期盲区）；②扫掠解死结
   * （目标片已被播放器缓冲、不会再发请求时，重载逼它重新请求）。
   * 与 loadPage 走同一把导航串行锁、同一套等待者/onPageEnd 兑现机制。
   */
  static async reloadPage(pageUrl: string): Promise<boolean> {
    return await SniffHost.runNavExclusive<boolean>(async (): Promise<boolean> => {
      return await SniffHost.loadPageLocked(pageUrl, true, false);
    });
  }

  private static async loadPageLocked(pageUrl: string, force: boolean,
    early: boolean): Promise<boolean> {
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      return false;
    }
    const target: string = SniffHost.markedUrl(pageUrl);
    if (!force && SniffHost.loadedUrl === target) {
      logInfo('旁听：宿主已在目标页，复用当前页');
      return true;
    }
    if (early && !force && SniffHost.earlyLoadedUrl === target) {
      logInfo('旁听：宿主文档上下文已就绪（提前放行页），复用当前页');
      return true;
    }
    const loadStart: number = Date.now();
    SniffHost.failWaiter();
    const p: Promise<boolean> = new Promise<boolean>((resolve: (ok: boolean) => void) => {
      const timer: number = setTimeout(() => {
        if (SniffHost.waiter && SniffHost.waiter.url === target) {
          SniffHost.waiter = null;
        }
        logWarn('旁听：宿主页面加载超时（25 秒）');
        resolve(false);
      }, 25000);
      SniffHost.waiter = { url: target, resolve: resolve, timer: timer };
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
    let settled: boolean = false;
    const earlyP: Promise<boolean> = SniffHost.pollContextReady(c, target,
      () => settled).then((ok: boolean) => {
      if (ok && !settled) {
        settled = true;
        const w: HostLoadWaiter | null = SniffHost.waiter;
        if (w && w.url === target) {
          SniffHost.waiter = null;
          clearTimeout(w.timer);
        }
        SniffHost.earlyLoadedUrl = target;
        logInfo(`旁听：宿主文档上下文就绪，提前放行（载入后 ${Date.now() - loadStart}ms，不等整页子资源）`);
        return true;
      }
      return false;
    });
    const pageP: Promise<boolean> = p.then((ok: boolean) => {
      settled = true;
      return ok;
    });
    return await Promise.race([earlyP, pageP]);
  }

  /** r613：轮询宿主文档上下文是否已切到目标页且 DOM 解析完。 */
  private static async pollContextReady(c: webview.WebviewController,
    target: string, isSettled: () => boolean): Promise<boolean> {
    const want: string = SniffHost.stripFrag(target);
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
      if (SniffHost.stripFrag(href) === want && state !== 'loading') {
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
    return await SniffHost.runNavExclusive<string>(async (): Promise<string> => {
      return await SniffHost.fetchTextViaNavLocked(url, referer);
    });
  }

  private static async fetchTextViaNavLocked(url: string, referer: string): Promise<string> {
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      throw new Error('宿主 Web 未挂载');
    }
    if (SniffHost.navTextWaiter) {
      throw new Error('宿主导航取正文正忙');
    }
    const p: Promise<string> = new Promise<string>((resolve: (text: string) => void,
      reject: (err: Error) => void) => {
      const timer: number = setTimeout(() => {
        if (SniffHost.navTextWaiter && SniffHost.navTextWaiter.url === url) {
          SniffHost.navTextWaiter = null;
        }
        reject(new Error('宿主导航取正文超时'));
      }, SniffHost.NAV_TEXT_TIMEOUT_MS);
      SniffHost.navTextWaiter = { url: url, resolve: resolve, reject: reject, timer: timer };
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
      clearTimeout(w.timer);
    }
  }

  private static failNavTextWaiter(): void {
    const w: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (w) {
      SniffHost.navTextWaiter = null;
      clearTimeout(w.timer);
      w.reject(new Error('宿主导航取正文被中断'));
    }
  }

  /** onPageEnd 且正有人等导航正文时：读当前文档正文兑现等待者（读法同 NavWebFetcher）。 */
  private static settleNavTextWaiter(): void {
    const w: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (!w) {
      return;
    }
    SniffHost.navTextWaiter = null;
    clearTimeout(w.timer);
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      w.reject(new Error('宿主 Web 未挂载'));
      return;
    }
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
          if (typeof ret === 'string' && ret.indexOf('err:') === 0) {
            w.reject(new Error(ret));
            return;
          }
          let raw: string = ret ?? '';
          if (raw.length >= 2 && raw.startsWith('"') && raw.endsWith('"')) {
            raw = raw.substring(1, raw.length - 1)
              .replace(/\\n/g, '\n')
              .replace(/\\t/g, '\t')
              .replace(/\\r/g, '\r')
              .replace(/\\"/g, '"')
              .replace(/\\\\/g, '\\');
          } else {
            raw = raw.replace(/^"|"$/g, '');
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
          w.resolve(text);
        })
        .catch((e: Error) => {
          w.reject(new Error(`宿主读正文失败: ${e.message}`));
        });
    } catch (e) {
      w.reject(new Error(`宿主读正文失败: ${(e as Error).message}`));
    }
  }

  /**
   * 释放宿主：置空页——播放器随页面销毁而停，不许留一个在后台偷偷播的
   * 播放器。会话结束（完成/暂停/取消/删除/判死）的统一出口都会调到这里。
   * r539：置空的目标改成带标记的空白页（about:blank#odh518）——宿主自此
   * 静息时也带着片段标记，下一轮旁听预挂载在 CDP 目标列表里能直接凭
   * 标记认出它（旧版置纯 about:blank 后标记即丢、预挂载只剩「唯一空白
   * 目标」一条路，而取流 Web 同样停在空白页、恒不唯一，见 r539 报告）。
   */
  static blank(reason: string): void {
    SniffHost.failWaiter();
    SniffHost.failNavTextWaiter();
    const c: webview.WebviewController | null = SniffHost.controller;
    const hadPage: boolean = SniffHost.loadedUrl.length > 0 ||
      SniffHost.earlyLoadedUrl.length > 0;
    SniffHost.loadedUrl = '';
    SniffHost.earlyLoadedUrl = '';
    if (c && hadPage) {
      try {
        c.loadUrl('about:blank' + SniffHost.URL_MARK);
        logInfo(`旁听：宿主已释放（${reason}）`);
      } catch (e) {
        logWarn(`旁听：宿主释放失败: ${(e as Error).message}`);
      }
    }
  }

  /**
   * r539：身份握手——把正闲置的宿主拨到带标记的空白页，让随后 listTargets
   * 能凭片段标记在目标列表里确定性认出宿主（预挂载用）。走导航串行锁，
   * 与 loadPage/fetchTextViaNav 排队不互踩；只拨页不等加载完成（空白页
   * 无网络往返）。宿主已带标记时空转。调用方（CdpPassiveSniffer 的
   * preConnect）只在无会话、宿主闲置时调；宿主若正停在清单文档等别家
   * 页面上，那页本就是一次性取正文的落点，拨走不丢任何状态。
   */
  static async pokeIdentityMark(): Promise<void> {
    const c: webview.WebviewController | null = SniffHost.controller;
    if (!c) {
      return;
    }
    if (SniffHost.loadedUrl.indexOf(SniffHost.URL_MARK) >= 0) {
      return;
    }
    await SniffHost.runNavExclusive<void>(async (): Promise<void> => {
      try {
        c.loadUrl('about:blank' + SniffHost.URL_MARK);
      } catch (e) {
        logWarn(`旁听：宿主身份握手拨页失败: ${(e as Error).message}`);
      }
    });
  }

  static onPageEnd(url: string): void {
    if (url.length > 0) {
      SniffHost.loadedUrl = url;
    }
    SniffHost.earlyLoadedUrl = '';
    // r519：导航取正文的等待者优先（它在等这一页的正文）；没有它时才是
    // loadPage 的加载等待者。两者由导航锁串行，同一时刻只会有一个在等。
    if (SniffHost.navTextWaiter) {
      SniffHost.settleNavTextWaiter();
      return;
    }
    const w: HostLoadWaiter | null = SniffHost.waiter;
    if (w) {
      SniffHost.waiter = null;
      clearTimeout(w.timer);
      w.resolve(true);
    }
  }

  /** 主框架导航失败才算加载失败（子资源错误不关宿主的事） */
  static onNavError(code: number, info: string, url: string): void {
    const w: HostLoadWaiter | null = SniffHost.waiter;
    if (w && url.length > 0 &&
      SniffHost.stripFrag(url) === SniffHost.stripFrag(w.url)) {
      logWarn(`旁听：宿主页面导航失败（错误 ${code}: ${info}）`);
      SniffHost.failWaiter();
      return;
    }
    // r519：清单导航取正文的导航失败同样提前失败，别等 30 秒超时
    const nw: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (nw && url.length > 0 &&
      SniffHost.stripFrag(url) === SniffHost.stripFrag(nw.url)) {
      logWarn(`清单（宿主）：导航取正文出错（错误 ${code}: ${info}）`);
      SniffHost.failNavTextWaiter();
    }
  }

  /** 主文档 HTTP 错误（如来源页本身 403）：页面进不去，加载按失败算 */
  static onHttpError(code: number, url: string): void {
    const w: HostLoadWaiter | null = SniffHost.waiter;
    if (w && url.length > 0 &&
      SniffHost.stripFrag(url) === SniffHost.stripFrag(w.url)) {
      logWarn(`旁听：宿主页面 HTTP 错误 ${code}`);
      SniffHost.failWaiter();
      return;
    }
    const nw: HostNavTextWaiter | null = SniffHost.navTextWaiter;
    if (nw && url.length > 0 &&
      SniffHost.stripFrag(url) === SniffHost.stripFrag(nw.url)) {
      logWarn(`清单（宿主）：导航取正文 HTTP 错误 ${code}`);
      SniffHost.failNavTextWaiter();
    }
  }
}
