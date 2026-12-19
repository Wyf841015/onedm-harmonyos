/**
 * 导航取流器（r236）：隐藏的取流 WebView，用真实导航拉 HLS 清单。
 *
 * 背景：CDN（Cloudflare）按 TLS 指纹拦原生 @ohos.net.http 和 FFmpeg/OpenSSL（403），
 * WebView fetch 拉 .m3u8 又被 CORS 拦（CDN 的 CORS 头时有时无），startDownload 不带
 * Referer 被 403（WebDownloadErrorCode 36），编程式锚点点击在 ArkWeb 里只导航、不触发
 * 下载（r234/r235 日志：点击后 WebView 直接导航到了 .m3u8 地址）。华为浏览器能下，是因为
 * 它就是浏览器本身——请求从浏览器自己的网络栈发出，自带真实 TLS 指纹 + Referer + Cookie。
 * 第三方应用拿不到内核级拦截（onInterceptRequest 只能由应用提供响应，看不到网络回包，
 * SDK web.d.ts 已核实），最接近的办法就是让浏览器自己去导航：loadUrl(url, [Referer])
 * 是真实的浏览器导航，请求从浏览器网络栈发出（指纹 + Referer + Cookie 全是浏览器的），
 * 又不走 fetch 所以不触发 CORS。清单是文本，导航后直接读 document.body.innerText 就是
 * 清单正文。分片/密钥是二进制，导航会触发浏览器下载——那条路由在 WebViewDownloader
 * （页面内隐藏 iframe 导航）。只用于 HLS 清单；其他路径不动。隐藏 WebView 挂不上时
 * 调用方退回 WebView fetch。
 *
 * 593 审查修复：请求带代次（pendingGen），统一经 settlePending 结算；
 * onPageBegin 确认本次导航已开始（pendingNavBegun），onPageEnd/导航错误/
 * HTTP 错误只认与当前请求 URL 归一化匹配（或已 begin 后的同站重定向）
 * 的回调，迟到/无关回调一律过滤；读正文期间保持占用与超时
 * （pendingReading），读取中到达的匹配 onPageEnd 先排队
 * （queuedPageEndUrl），读到的页面不符时再按排队事件重走；控制器
 * 更换时立即结算挂起请求，不留永久等待。
 */
import webview from '@ohos.web.webview';
import { logInfo, logWarn } from '../utils/Logger';
import { isWebViewUnavailableError, makeWebViewUnavailableError } from '../utils/HttpClient';
import { sameSiteUrl } from '../utils/UrlUtils';
import { WebViewFetcher } from './WebViewFetcher';

export class NavWebFetcher {
  /** 隐藏 WebView 的控制器（BrowserLite 里那个 1x1 透明 Web 挂上后才有）。 */
  private static controller: webview.WebviewController | null = null;
  /** 正在等的清单导航（一次只拉一个清单，串行）。 */
  private static pendingTextUrl: string = '';
  private static pendingTextResolve: ((text: string) => void) | null = null;
  private static pendingTextReject: ((err: Error) => void) | null = null;
  private static pendingTextTimer: number = 0;
  /** 请求代次：每次发起导航递增，结算/超时按代次对账，迟到回调不串单 */
  private static pendingGen: number = 0;
  /** 正文读取中：保持占用与超时到读取结束，期间错误回调不抢结算 */
  private static pendingReading: boolean = false;
  /** 本次导航的 onPageBegin 是否已确认（重定向放行与迟到过滤的门） */
  private static pendingNavBegun: boolean = false;
  /** 读取期间到达的匹配 onPageEnd 的 URL，读错页时按它重走结算 */
  private static queuedPageEndUrl: string = '';
  private static readonly TIMEOUT_MS: number = 30000;
  private static readonly PROBE_TIMEOUT_MS: number = 1500;

  static setController(c: webview.WebviewController | null): void {
    if (c !== NavWebFetcher.controller && NavWebFetcher.pendingTextResolve) {
      // 控制器被换掉/卸下：挂起请求在旧控制器上永远等不到回调，
      // 立即按前后台口径结算，调用方据此重评场景
      NavWebFetcher.settlePending(NavWebFetcher.pendingGen, '',
        makeWebViewUnavailableError(WebViewFetcher.isAppForeground()));
    }
    NavWebFetcher.controller = c;
    if (c) {
      logInfo('取流 WebView 已挂载（导航取清单）');
    }
  }

  static hasController(): boolean {
    return NavWebFetcher.controller !== null;
  }

  /**
   * r523：探针——取流 Web 控制器在、且还关联着 Web 组件才算可用。
   * 与 WebViewFetcher.probeAttached 同手法（runJavaScript('0') 探活，
   * 1500ms 竞速超时算不可用）。hasController() 只看引用非空：组件已随
   * 浏览器页弹出销毁后引用仍在（本类从无清零点），引用非空 ≠ 能干活。
   */
  static probeAttached(): Promise<boolean> {
    const c: webview.WebviewController | null = NavWebFetcher.controller;
    if (!c) {
      return Promise.resolve(false);
    }
    let probe: Promise<boolean>;
    try {
      probe = c.runJavaScript('0').then(
        (): boolean => true,
        (e: Error): boolean => !isWebViewUnavailableError(e.message ?? ''));
    } catch (e) {
      return Promise.resolve(!isWebViewUnavailableError((e as Error).message ?? ''));
    }
    const timeout: Promise<boolean> = new Promise<boolean>((resolve: (v: boolean) => void) => {
      setTimeout(() => resolve(false), NavWebFetcher.PROBE_TIMEOUT_MS);
    });
    return Promise.race([probe, timeout]);
  }

  private static stripFrag(url: string): string {
    const at: number = url.indexOf('#');
    return at >= 0 ? url.substring(0, at) : url;
  }

  /**
   * URL 匹配归一化：去片段、scheme/主机小写、去默认端口、空路径补
   * '/'、'?' 开头的尾巴补 '/' 前缀；userinfo 原样保留。无 '://' 的
   * 地址只去片段原样返回。
   */
  private static normalizeUrl(url: string): string {
    const stripped: string = NavWebFetcher.stripFrag(url);
    const schemeAt: number = stripped.indexOf('://');
    if (schemeAt < 0) {
      return stripped;
    }
    const scheme: string = stripped.substring(0, schemeAt).toLowerCase();
    const rest: string = stripped.substring(schemeAt + 3);
    let end: number = rest.length;
    const slashAt: number = rest.indexOf('/');
    if (slashAt >= 0 && slashAt < end) {
      end = slashAt;
    }
    const queryAt: number = rest.indexOf('?');
    if (queryAt >= 0 && queryAt < end) {
      end = queryAt;
    }
    const authority: string = rest.substring(0, end);
    const tail: string = rest.substring(end);
    const at: number = authority.lastIndexOf('@');
    const userinfo: string = at >= 0 ? authority.substring(0, at + 1) : '';
    let hostPort: string = (at >= 0 ? authority.substring(at + 1) : authority)
      .toLowerCase();
    if ((scheme === 'http' && hostPort.endsWith(':80')) ||
      (scheme === 'https' && hostPort.endsWith(':443'))) {
      hostPort = hostPort.substring(0, hostPort.lastIndexOf(':'));
    }
    const path: string = tail.length === 0 ? '/' :
      (tail.startsWith('?') ? '/' + tail : tail);
    return `${scheme}://${userinfo}${hostPort}${path}`;
  }

  /**
   * 隐藏 Web 的 onPageBegin 调这里：本次导航真正开始且 URL 与当前请求
   * 归一化相等时确认 begun，之后同站重定向的完成/错误回调才放行。
   */
  static onPageBegin(url: string): void {
    if (NavWebFetcher.pendingTextResolve &&
      NavWebFetcher.pendingTextUrl.length > 0 && url.length > 0 &&
      NavWebFetcher.normalizeUrl(url) ===
        NavWebFetcher.normalizeUrl(NavWebFetcher.pendingTextUrl)) {
      NavWebFetcher.pendingNavBegun = true;
    }
  }

  /**
   * 回调 URL 是否属于当前请求：归一化相等即认；不等时只有本次导航已
   * begin 且与请求同站（合法重定向）才认。
   */
  private static urlMatchesPending(url: string): boolean {
    const pending: string = NavWebFetcher.pendingTextUrl;
    if (pending.length === 0 || url.length === 0) {
      return false;
    }
    if (NavWebFetcher.normalizeUrl(url) === NavWebFetcher.normalizeUrl(pending)) {
      return true;
    }
    return NavWebFetcher.pendingNavBegun && sameSiteUrl(url, pending);
  }

  /**
   * 统一结算：代次对不上或已无等待者直接忽略（迟到回调）；清登记、
   * 取消超时后按 err 是否为 null 兑现/拒绝。读正文期间的占用也只在
   * 这里释放。
   */
  private static settlePending(gen: number, text: string,
    err: Error | null): void {
    if (gen !== NavWebFetcher.pendingGen || !NavWebFetcher.pendingTextResolve) {
      return;
    }
    const resolve: (text: string) => void = NavWebFetcher.pendingTextResolve;
    const reject: ((err: Error) => void) | null = NavWebFetcher.pendingTextReject;
    NavWebFetcher.pendingTextResolve = null;
    NavWebFetcher.pendingTextReject = null;
    NavWebFetcher.pendingTextUrl = '';
    NavWebFetcher.pendingNavBegun = false;
    NavWebFetcher.pendingReading = false;
    NavWebFetcher.queuedPageEndUrl = '';
    clearTimeout(NavWebFetcher.pendingTextTimer);
    if (err !== null && reject) {
      reject(err);
    } else {
      resolve(text);
    }
  }

  /**
   * 隐藏 Web 的 onErrorReceive 调这里：导航本身失败（断网/DNS/SSL 等），记下错误码与说明，
   * 正在等的 fetchText 立刻失败（不用等 30 秒超时），调用方退回 WebView fetch。
   * 只处理当前导航的错误：URL 与当前请求不匹配、或正文读取中的迟到
   * 错误一律过滤（主框架判定在组件转发层）。
   */
  static onNavError(code: number, info: string, url: string): void {
    logWarn(`导航取清单出错: 码=${code} 说明=${info} 地址=${url.substring(0, 120)}`);
    if (!NavWebFetcher.pendingTextReject || NavWebFetcher.pendingReading ||
      !NavWebFetcher.urlMatchesPending(url)) {
      return;
    }
    NavWebFetcher.settlePending(NavWebFetcher.pendingGen, '',
      new Error(`导航取清单出错（${code}）: ${info}`));
  }

  /**
   * 隐藏 Web 的 onHttpErrorReceive 调这里：导航拿到了 HTTP 错误状态（如 403），记下来，
   * 正在等的 fetchText 立刻失败，调用方退回 WebView fetch。
   * 归属过滤同 onNavError。
   */
  static onHttpError(code: number, url: string): void {
    logWarn(`导航取清单 HTTP 错误: 状态=${code} 地址=${url.substring(0, 120)}`);
    if (!NavWebFetcher.pendingTextReject || NavWebFetcher.pendingReading ||
      !NavWebFetcher.urlMatchesPending(url)) {
      return;
    }
    NavWebFetcher.settlePending(NavWebFetcher.pendingGen, '',
      new Error(`导航取清单 HTTP 错误: ${code}`));
  }

  /**
   * 隐藏 Web 的 onPageEnd 调这里：导航完成，读当前文档正文交给等着的 fetchText。
   * （about:blank 等无关导航在没人等时直接忽略；导航到 403 错误页时正文是错误页，
   * 调用方按“不是 m3u8”认出来，不会当清单解析。）
   * r237：innerText 改成 textContent——innerText 是“渲染出的文本”，依赖布局；隐藏
   * WebView 是 1x1 透明、不做布局，innerText 恒为空（用户 11:13 日志：导航 1 秒就
   * 回来却是“播放列表为空”）。textContent 是原始文本内容，不依赖渲染。另带回当前
   * URL 与来源标记（TC=textContent / IT=innerText / DE=documentElement），记日志备查。
   * 回调 URL 与当前请求不匹配时忽略（迟到/无关导航不接管新请求）；
   * url 为空（旧调用方未传）时靠读回的页面 URL 再校验。读正文期间
   * 保持占用与超时，期间到达的匹配完成事件排队，读错页时按排队
   * 事件重走；读回页面与请求不符且无排队事件时继续等超时保护。
   */
  static onPageEnd(url: string = ''): void {
    if (!NavWebFetcher.pendingTextResolve || !NavWebFetcher.pendingTextReject) {
      return;
    }
    if (NavWebFetcher.pendingReading) {
      if (url.length > 0 && NavWebFetcher.urlMatchesPending(url)) {
        NavWebFetcher.queuedPageEndUrl = url;
      }
      return;
    }
    if (url.length > 0 && !NavWebFetcher.urlMatchesPending(url)) {
      return;
    }
    const gen: number = NavWebFetcher.pendingGen;
    NavWebFetcher.pendingReading = true;
    const c: webview.WebviewController | null = NavWebFetcher.controller;
    if (!c) {
      NavWebFetcher.settlePending(gen, '', new Error('取流 WebView 未就绪'));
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
          const raw: string = NavWebFetcher.decodeJsString(ret ?? '');
          if (raw.indexOf('err:') === 0) {
            NavWebFetcher.settlePending(gen, '', new Error(raw));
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
          logInfo(`导航取清单完成: 页=${pageUrl.substring(0, 100)} 来源=${src} 长度=${text.length} 开头=${text.substring(0, 60).replace(/\n/g, ' ')}`);
          if (pageUrl.length > 0 && gen === NavWebFetcher.pendingGen &&
            !NavWebFetcher.urlMatchesPending(pageUrl)) {
            // 读到的是别的文档：不结算。读取期间排队的匹配完成事件
            // 若有，按它重走一轮读取；没有则放开读取标记等超时/真事件
            NavWebFetcher.pendingReading = false;
            const queued: string = NavWebFetcher.queuedPageEndUrl;
            NavWebFetcher.queuedPageEndUrl = '';
            if (queued.length > 0 && NavWebFetcher.pendingTextResolve) {
              NavWebFetcher.onPageEnd(queued);
            }
            return;
          }
          NavWebFetcher.settlePending(gen, text, null);
        })
        .catch((e: Error) => {
          NavWebFetcher.settlePending(gen, '',
            NavWebFetcher.classifyReadError(e.message ?? ''));
        });
    } catch (e) {
      // r519：分离类错误按应用真实前后台打标记（真后台才 WEBVIEW_UNAVAILABLE）
      NavWebFetcher.settlePending(gen, '',
        NavWebFetcher.classifyReadError((e as Error).message));
    }
  }

  /** 读正文错误分类：分离类按前后台打标记，其余包成普通读失败。 */
  private static classifyReadError(msg: string): Error {
    return isWebViewUnavailableError(msg) ?
      makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
      new Error(`读清单正文失败: ${msg}`);
  }

  /**
   * 解码 runJavaScript 返回的 JSON 字符串包装：逐字符扫描转义序列
   * （\n \t \r \b \f \" \\ \/ 与 \uXXXX），不做顺序替换——正文中的
   * 字面反斜杠序列不会被二次误解。非引号包装原样返回；非法转义
   * 保留转义字符本身。
   */
  private static decodeJsString(ret: string): string {
    if (ret.length < 2 || !ret.startsWith('"') || !ret.endsWith('"')) {
      return ret;
    }
    const inner: string = ret.substring(1, ret.length - 1);
    let out: string = '';
    let i: number = 0;
    while (i < inner.length) {
      const ch: string = inner.charAt(i);
      if (ch !== '\\' || i + 1 >= inner.length) {
        out += ch;
        i++;
        continue;
      }
      const esc: string = inner.charAt(i + 1);
      if (esc === 'n') {
        out += '\n';
        i += 2;
      } else if (esc === 't') {
        out += '\t';
        i += 2;
      } else if (esc === 'r') {
        out += '\r';
        i += 2;
      } else if (esc === 'b') {
        out += '\b';
        i += 2;
      } else if (esc === 'f') {
        out += '\f';
        i += 2;
      } else if (esc === '"' || esc === '\\' || esc === '/') {
        out += esc;
        i += 2;
      } else if (esc === 'u' && i + 6 <= inner.length) {
        const hex: string = inner.substring(i + 2, i + 6);
        const code: number = parseInt(hex, 16);
        if (/^[0-9a-fA-F]{4}$/.test(hex) && Number.isFinite(code)) {
          out += String.fromCharCode(code);
          i += 6;
        } else {
          out += esc;
          i += 2;
        }
      } else {
        out += esc;
        i += 2;
      }
    }
    return out;
  }

  /**
   * 导航拉文本（.m3u8 清单）：loadUrl 带 Referer，onPageEnd 后读 innerText。
   * 不走 fetch（无 CORS），不走 startDownload（带 Referer）。超时 30 秒。
   * r523：进门先探活——控制器已分离时 loadUrl 会被静默吞掉、onPageEnd/
   * onError 永不来，只能干等满 30 秒超时（r522 真机实证，且超时是普通
   * 错误、无分离标记，上层无从重评场景）。探针阴性立刻按应用前后台
   * 口径快速失败（前台 = WEBVIEW_DETACHED），调用方据此触发场景重评、
   * 本轮改走宿主链。健康控制器探针毫秒级返回，不给正常路径加可感延时。
   */
  static async fetchText(url: string, referer: string): Promise<string> {
    if (!NavWebFetcher.controller) {
      throw new Error('取流 WebView 未就绪');
    }
    if (NavWebFetcher.pendingTextResolve) {
      throw new Error('取流 WebView 正忙');
    }
    if (!(await NavWebFetcher.probeAttached())) {
      throw makeWebViewUnavailableError(WebViewFetcher.isAppForeground());
    }
    return NavWebFetcher.fetchTextNow(url, referer);
  }

  /** fetchText 的原实现（判空/正忙检查与挂起登记，进门探活在外层）。
   * 登记带代次；超时先 stop 停掉本次导航再统一结算。 */
  private static fetchTextNow(url: string, referer: string): Promise<string> {
    return new Promise<string>((resolve: (text: string) => void,
      reject: (err: Error) => void) => {
      const c: webview.WebviewController | null = NavWebFetcher.controller;
      if (!c) {
        reject(new Error('取流 WebView 未就绪'));
        return;
      }
      if (NavWebFetcher.pendingTextResolve) {
        reject(new Error('取流 WebView 正忙'));
        return;
      }
      const gen: number = ++NavWebFetcher.pendingGen;
      NavWebFetcher.pendingReading = false;
      NavWebFetcher.pendingNavBegun = false;
      NavWebFetcher.pendingTextUrl = url;
      NavWebFetcher.pendingTextResolve = resolve;
      NavWebFetcher.pendingTextReject = reject;
      NavWebFetcher.pendingTextTimer = setTimeout(() => {
        if (gen === NavWebFetcher.pendingGen &&
          NavWebFetcher.pendingTextReject) {
          try {
            c.stop();
          } catch (e) {
            // 控制器已分离时 stop 抛错不影响超时结算
          }
          NavWebFetcher.settlePending(gen, '',
            new Error('导航取清单超时'));
        }
      }, NavWebFetcher.TIMEOUT_MS);
      try {
        const headers: Array<webview.WebHeader> = [];
        if (referer.length > 0) {
          headers.push({ headerKey: 'Referer', headerValue: referer });
        }
        logInfo(`导航取清单: ${url.substring(0, 120)}`);
        c.loadUrl(url, headers);
      } catch (e) {
        const msg: string = (e as Error).message;
        NavWebFetcher.settlePending(gen, '', isWebViewUnavailableError(msg) ?
          makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
          new Error(`导航失败: ${msg}`));
      }
    });
  }
}
