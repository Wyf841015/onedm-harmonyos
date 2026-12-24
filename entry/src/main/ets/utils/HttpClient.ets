/**
 * HTTP 客户端（原创实现）
 * 基于 @ohos.net.http，统一处理文本/二进制拉取、Range 分段、HEAD 探测。
 *
 * 1DM 的做法（反编译 1DM+ 18.2 得出）：下载请求要带上整套“浏览器身份”——
 * Referer（来源页）+ Origin + Cookie（浏览器的 Cookie）+ 页面原请求头 +
 * 和浏览器一致的 UA + Accept-Encoding: identity（强制不压缩，Range 分段才不会错）+
 * Cache-Control: no-cache。很多视频 CDN 靠这些认是不是浏览器在拉流，缺了就 403。
 *
 * 3.1.80 起的关键变化（修复“静默产出坏文件”）：
 * - fetchRange 只接受 206；服务器返回 200（忽略了 Range）直接抛 RANGE_UNSUPPORTED。
 * - fetchRange 校验 Content-Range 起点与返回字节数，短读抛 SHORT_READ 交给上层重试，
 *   不再把半段数据当成功写盘。
 * - 续传请求可带 If-Range；远端文件变了（返回 200 或 total 变化）抛 REMOTE_CHANGED，
 *   由下载引擎把分段回退重下，避免新旧内容拼成一个坏文件。
 * - 所有请求的超时统一读设置里的 downloadTimeoutSec（之前是写死的）。
 */
import http from '@ohos.net.http';
import fs from '@ohos.file.fs';
import { SettingsStore } from '../services/SettingsStore';
import { SiteSettingsStore, SiteSettings } from '../services/SiteSettingsStore';
import { logInfo, logWarn } from './Logger';
import { originOf, hostOf, registrableDomain, maskUrlPassword, isMediaContentType,
  isSensitiveHeaderName, sameSiteUrl } from './UrlUtils';

/** 错误前缀：上层按前缀判断类型，避免依赖自定义 Error 子类的 instanceof */
export const ERR_RANGE_UNSUPPORTED: string = 'RANGE_UNSUPPORTED';
export const ERR_SHORT_READ: string = 'SHORT_READ';
export const ERR_REMOTE_CHANGED: string = 'REMOTE_CHANGED';
/**
 * r231：WebView 不可用（应用切到后台，浏览器组件已分离，WebviewController 不再关联 Web 组件）。
 * ArkWeb 抛 "Init error. The WebviewController must be associated with a Web component"。
 * 这不是下载失败，是暂时没法用浏览器——任务应暂停、回到前台后自动续传，而不是算失败重试。
 */
export const ERR_WEBVIEW_UNAVAILABLE: string = 'WEBVIEW_UNAVAILABLE';

/**
 * r519：前台但浏览器页不在（用户回了首页/切了页签，BrowserLite 已弹出、其 Web
 * 组件被销毁）时的 WebView 不可用标记。与 WEBVIEW_UNAVAILABLE 严格区分：
 * 引擎只对 WEBVIEW_UNAVAILABLE 按「应用在后台」暂停任务；把前台切页误打成
 * 后台标记，任务就会被误暂停、日志还误报「应用在后台」（2026-12-05 12:43
 * 真机：用户在应用内按回首页，fetchPlaylistText 整链被误判后台而死）。
 */
export const ERR_WEBVIEW_DETACHED: string = 'WEBVIEW_DETACHED';

/** r717：流式下载被用户暂停/取消时抛出的错误前缀（区分于网络错误，上层据此走暂停/取消对账） */
export const ERR_STREAM_PAUSED: string = 'STREAM_PAUSED';
export const ERR_STREAM_CANCELED: string = 'STREAM_CANCELED';

/**
 * r717：流式下载的停止决策（每块数据到达时问一次调用方，毫秒级响应暂停/取消）。
 * 用显式字符串联合类型，不用 any。
 */
export type StreamStopDecision = 'pause' | 'cancel' | 'continue';

/** r717：流式下载结果（落盘字节数 + 服务器声明的总大小，-1 表示未知） */
export interface StreamResult {
  written: number;
  total: number;
  responseCode: number;
}

/** r584：Range 试探不合法（416 / Content-Range 起点不符 / 响应头迟迟不来）——
 * 上层据此回退为不带 Range 的全量重下，不算下载失败。 */
export const ERR_STREAM_RANGE_INVALID: string = 'STREAM_RANGE_INVALID';

/** r584：streamToFile 附加选项（续传偏移 + 在途请求注册/注销回调，供暂停瞬间秒断）。
 * r751 扩：ifRange/expectedTotal 续传远端版本校验；liveStream/appendFrom/
 * stripFlvHeader 直播段落盘（FLV 魔数校验、续段剥头）。 */
export interface StreamToFileOptions {
  resumeFrom: number;
  ifRange?: string;
  expectedTotal?: number;
  liveStream?: boolean;
  appendFrom?: number;
  stripFlvHeader?: boolean;
  onRequestReady?: (request: http.HttpRequest) => void;
  onRequestDone?: (request: http.HttpRequest) => void;
}

/** r882：fetchRange 在途请求登记钩子（暂停/取消/切网时上层 destroy 秒断）。 */
export interface FetchRangeHooks {
  onRequestReady?: (request: http.HttpRequest) => void;
  onRequestDone?: (request: http.HttpRequest) => void;
}

/**
 * r519：WebView 不可用错误的统一构造——按应用真实前后台状态决定标记：
 * 真后台 → WEBVIEW_UNAVAILABLE（原口径：引擎暂停、回前台自动续传）；
 * 前台但浏览器组件不可用 → WEBVIEW_DETACHED（普通失败，调用方走兜底/宿主链，
 * 不许误报后台、不许按后台暂停）。appForeground 由调用方从
 * WebViewFetcher.isAppForeground() 取（EntryAbility 的 onForeground/
 * onBackground 喂的进程级状态，不再绑浏览器页控制器是否挂载）。
 */
export function makeWebViewUnavailableError(appForeground: boolean): Error {
  if (appForeground) {
    return new Error(`${ERR_WEBVIEW_DETACHED}: 浏览器页未打开，浏览器组件不可用（应用在前台）`);
  }
  return new Error(`${ERR_WEBVIEW_UNAVAILABLE}: 应用在后台，浏览器组件已分离`);
}

/** 是否是“WebView 不可用”错误（ArkWeb 控制器未关联 Web 组件，或已带上标记）。 */
export function isWebViewUnavailableError(msg: string): boolean {
  return msg.startsWith(ERR_WEBVIEW_UNAVAILABLE) ||
    msg.startsWith(ERR_WEBVIEW_DETACHED) ||
    msg.indexOf('must be associated with a Web component') >= 0;
}

/** HEAD/Range 探测结果 */
interface ProbeResult {
  totalSize: number;
  acceptRanges: boolean;
  contentType: string;
  contentDisposition: string;
  /** 远端版本标识：续传时用 If-Range 校验，文件被替换就不会把新旧内容拼一起 */
  etag: string;
  lastModified: string;
  /** 429 限流冷却秒数（Retry-After 或默认退避），0=未限流 */
  retryAfterSec: number;
  statusCode: number;
}

/** 超时（毫秒）：连接固定 15s，读超时取设置里的 downloadTimeoutSec */
interface Timeouts {
  connect: number;
  read: number;
}

/** r632：原始响应（状态码+响应头+二进制正文），主文档 CSP 剥离代发与 GM_xmlhttpRequest 用；
 * 非 2xx 不抛错，状态原样交调用方 */
/** r633：主文档代发被第二道防线中止（非 HTML / 超上限），上层据此安全结束响应 */
export const ERR_MAIN_DOC_ABORTED: string = 'MAIN_DOC_ABORTED';

export interface RawHttpResponse {
  code: number;
  headers: Record<string, string>;
  body: ArrayBuffer;
}

export class HttpClient {
  /**
   * 浏览器（WebView）的真实 UA，由 BrowserLite 在页面加载后用 navigator.userAgent 抓回来。
   * 下载必须发这个 UA：有些站（MissAV 的 CDN）把会话/Cookie 绑在 UA 上，下载器发写死的
   * Pixel UA、浏览器发鸿蒙默认 UA，两边对不上就 403。有值时它优先于自定义 UA。
   */
  static webUserAgent: string = '';
  /** 全局写盘队列缓冲总预算：所有 streamToFile 在途队列字节合计。
   * 单流封顶 32MB，但多任务多分段并发时全局无上限理论可堆积数百 MB；
   * 全局超 96MB 且本流队列超 4MB 时断流续传背压（不误杀小队列流）。 */
  private static globalQueuedBytes: number = 0;
  private static activeStreams: number = 0;

  /** r580：抓取候选探测熔断（host → 连续失败数/熔断到期/已汇总日志数） */
  private static probeFailStreak: Map<string, number> = new Map<string, number>();
  private static probeCircuitUntil: Map<string, number> = new Map<string, number>();
  private static probeSuppressedLogs: Map<string, number> = new Map<string, number>();
  /** 429 共享冷却：host → 冷却到期时间戳。探测/下载/换引擎共用，
   * 冷却期内不再发任何请求轰炸服务器（2026-12-19 真机 429 连环重试）。 */
  private static rateLimitUntil: Map<string, number> = new Map<string, number>();
  private static rateLimitStreak: Map<string, number> = new Map<string, number>();

  /** 解析 Retry-After（秒数或 HTTP 日期），无/非法返回 0 */
  static parseRetryAfterSec(value: string): number {
    const v: string = (value ?? '').trim();
    if (/^\d+$/.test(v)) {
      return Math.min(3600, Number(v));
    }
    const at: number = Date.parse(v);
    if (Number.isFinite(at)) {
      return Math.max(0, Math.min(3600, Math.ceil((at - Date.now()) / 1000)));
    }
    return 0;
  }

  /** 记录一次 429：冷却 = max(Retry-After, 指数退避 30→60→120…封顶 900s) */
  static noteRateLimited(url: string, retryAfterSec: number = 0): number {
    const host: string = hostOf(url);
    if (host.length === 0) {
      return Math.max(30, retryAfterSec);
    }
    const streak: number = (HttpClient.rateLimitStreak.get(host) ?? 0) + 1;
    HttpClient.rateLimitStreak.set(host, streak);
    const backoff: number = Math.min(900, 30 * Math.pow(2, Math.min(streak - 1, 5)));
    const cool: number = Math.max(retryAfterSec, backoff);
    HttpClient.rateLimitUntil.set(host, Date.now() + cool * 1000);
    HttpClient.pruneMap(HttpClient.rateLimitUntil);
    HttpClient.pruneMap(HttpClient.rateLimitStreak);
    logWarn(`429 限流冷却: ${host} 第 ${streak} 次，${cool} 秒内不再请求该主机`);
    return cool;
  }

  /** 该 URL 主机剩余冷却秒数，0=未限流 */
  static rateLimitRemainingSec(url: string): number {
    const until: number = HttpClient.rateLimitUntil.get(hostOf(url)) ?? 0;
    const remain: number = Math.ceil((until - Date.now()) / 1000);
    return remain > 0 ? remain : 0;
  }

  static isRateLimitError(message: string): boolean {
    return /HTTP 429(?![0-9])/.test(message ?? '');
  }

  /** 请求成功后清 429 连击（冷却到期自然失效） */
  static clearRateLimitStreak(url: string): void {
    HttpClient.rateLimitStreak.delete(hostOf(url));
  }

  /** 默认请求头。UA 与浏览器保持一致（Chrome 131，见 SettingsStore.DEFAULT_USER_AGENT）。 */
  static defaultHeaders: Record<string, string> = {
    'User-Agent': 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
    // 浏览器拉媒体一定带 Accept: */*；不带会被严的 CDN 当成非浏览器客户端直接 403。
    // Cache-Control: no-cache 去掉：浏览器拉媒体不发这个，显眼，且下载地址都是带签名的唯一地址，不怕缓存。
    'Accept': '*/*',
    // r225：补浏览器同款 Sec-CH-UA 三件套 + Accept-Language。r224 只改了
    // Accept-Encoding，08:40:01 日志仍是 403，说明光改压缩头不够；Chrome 拉媒体
    // 一定带这几样，缺了会被严的 CDN 当成非浏览器客户端。值要和 UA 对得上
    //（Chrome 131 / Android / 移动版 / 中文）。
    'Sec-CH-UA': '"Chromium";v="131", "Google Chrome";v="131", "Not-A.Brand";v="99"',
    'Sec-CH-UA-Mobile': '?1',
    'Sec-CH-UA-Platform': '"Android"',
    'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
    // r224：改成浏览器同款 gzip, deflate, br。之前写死 identity（强制不压缩）是
    // 为了 Range 分段不被压缩打乱，但 identity 是真浏览器从不发的头，Cloudflare 这类
    // CDN 拿它当机器人信号直接 403（清单原生拉取 403 就是这么来的）。不带 Range 的
    // 请求（清单、整文件、分片）走这套；带 Range 的 fetchRange 里再单独改回 identity。
    'Accept-Encoding': 'gzip, deflate, br'
  };

  /** 读设置里的超时（设置未就绪或非法值时按 30s） */
  private static timeouts(): Timeouts {
    let sec: number = 30;
    try {
      const v: number = SettingsStore.getInstance().downloadTimeoutSec;
      if (v >= 5 && v <= 3600) {
        sec = v;
      }
    } catch (e) {
      // 设置未初始化，用默认值
    }
    return { connect: 15000, read: sec * 1000 };
  }

  /** 是不是 HTTP 403：CDN 按指纹拦原生 / 签名过期都长这样（供下载引擎、HLS 共用）。 */
  static is403(e: Error): boolean {
    return (e.message ?? '').indexOf('HTTP 403') >= 0;
  }

  /** r579：把任意抛出物转成可读 Error。@ohos.net.http 失败抛的是
   * BusinessError 普通对象（{code,message}，不是 Error 实例），旧口径
   * `new Error(`${e}`)` 把它吞成 [object Object]、(e as Error).message
   * 只剩无码的「Internal error」，失败定性全丢。本函数统一提取
   * code/message/name，Error 实例原样返回。 */
  static normalizeError(e: Object): Error {
    if (e === null || e === undefined) {
      return new Error('未知错误（异常值为空）');
    }
    if (e instanceof Error) {
      return e;
    }
    const o: Record<string, Object> = e as Record<string, Object>;
    const code: Object | undefined = o['code'];
    const msg: Object | undefined = o['message'];
    const name: Object | undefined = o['name'];
    const parts: string[] = [];
    if (name !== undefined && `${name}`.length > 0 && `${name}` !== 'Error') {
      parts.push(`${name}`);
    }
    if (code !== undefined && `${code}`.length > 0 && `${code}` !== '0') {
      parts.push(`code=${code}`);
    }
    if (msg !== undefined && `${msg}`.length > 0) {
      parts.push(`${msg}`);
    }
    return new Error(parts.length > 0 ? parts.join(' ') : `${e}`);
  }

  /** r579：是不是 TLS 握手类失败（Aria2 的 SSL/TLS handshake failure、
   * 原生栈的 ssl/tls/certificate 报错）。这类失败是客户端 TLS 指纹/
   * 协议被 CDN 拒绝，同路线重试无意义，应直接降级到换指纹的路线
   * （uTLS / 浏览器上下文）。check-certificate=false 只关证书校验，
   * 握手在校验之前被对端掐断时照样 protocol error。 */
  static isTlsError(e: Error): boolean {
    const m: string = (e.message ?? '').toLowerCase();
    return m.indexOf('ssl') >= 0 || m.indexOf('tls') >= 0 ||
      m.indexOf('handshake') >= 0 || m.indexOf('certificate') >= 0;
  }

  /** 是不是连接层失败（超时 / 连不上）：CDN 按 TLS 指纹拦原生客户端时就是这个表现——
   * 连接直接挂住、一个字节都不回，直到读超时。原生重试多少次都没用，改走 WebView（浏览器指纹）才行。
   * r579 扩：TLS 握手类 + 原生 http 的「Internal error」（BusinessError
   * message，2026-12-11 15:06 phncdn 分片实证：Aria2 握手失败后原生
   * 同样 Internal error，旧口径不归类、兜底尾巴进不去）一并算连接层。 */
  static isConnectionError(e: Error): boolean {
    const m: string = (e.message ?? '').toLowerCase();
    return m.indexOf('timeout') >= 0 || m.indexOf('timed out') >= 0 ||
      m.indexOf('failed to connect') >= 0 || m.indexOf('connection refused') >= 0 ||
      m.indexOf('connection reset') >= 0 || m.indexOf('connection abort') >= 0 ||
      m.indexOf('connection closed') >= 0 || m.indexOf('network') >= 0 ||
      m.indexOf('econnrefused') >= 0 || m.indexOf('econnreset') >= 0 ||
      // r618：VPN/代理抖动三形态（2300999 Internal error 已含、2300028
      // timeout 已含、2300018 Transferred a partial file 补归类）——
      // partial 不归类时原生同路线空重试且兜底尾巴门进不去。
      m.indexOf('partial file') >= 0 || m.indexOf('2300018') >= 0 ||
      m.indexOf('internal error') >= 0 || HttpClient.isTlsError(e);
  }

  /**
   * 拼下载用的“身份”请求头（1DM 的做法）：Referer + Origin + Cookie +
   * 页面原请求头（additionalHeaders，JSON）。additionalHeaders 里跳过
   * Range / Accept-Encoding / Host / Content-Length（这几个由下载逻辑自己定，
   * 由页面带进来的话会直接让请求失败）。
   */
  /**
   * Sec-Fetch-Site 按目标地址和来源页的实际关系算（浏览器就是这么发的）：
   * 同 host → same-origin；同注册域（子域）→ same-site；否则 cross-site。
   * 以前写死 cross-site：正片 CDN 如果是页面同站的子域，浏览器发的是 same-site，
   * 下载器发 cross-site 会被严的 CDN 当成伪造直接 403，而预览走的另一个 CDN 不查这个所以能下。
   */
  private static secFetchSite(targetUrl: string, referer: string): string {
    try {
      const tHost: string = hostOf(targetUrl);
      const rHost: string = hostOf(referer);
      if (tHost.length === 0 || rHost.length === 0) {
        return 'cross-site';
      }
      if (tHost === rHost) {
        return 'same-origin';
      }
      if (registrableDomain(tHost) === registrableDomain(rHost)) {
        return 'same-site';
      }
      return 'cross-site';
    } catch (e) {
      return 'cross-site';
    }
  }

  static buildDownloadHeaders(referer: string, cookies: string, additionalHeadersJson: string,
    targetUrl: string = '', sourcePageUrl: string = ''): Record<string, string> {
    let headers: Record<string, string> = {};
    // r183 M-25：本站移除识别头开着时，不发 Referer/Origin（也不发 Cookie，避免身份识别）
    let stripIdentifying: boolean = false;
    let siteDnt: boolean = false;
    try {
      const siteUrl: string = targetUrl.length > 0 ? targetUrl : referer;
      const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(siteUrl);
      if (site) {
        stripIdentifying = site.removeIdentifyingHeaders === true;
        siteDnt = site.doNotTrack === true;
        if (site.doNotTrack === false) { headers['DNT'] = '0'; } // r938 本站关压全局
      }
    } catch (e) {
      // 忽略，按默认发
    }
    // r751：twimg.com 媒体 CDN 带 Referer/Origin 反而 403（X 图片直链口径），不发
    const targetHost: string = targetUrl.length > 0 ? hostOf(targetUrl).toLowerCase() : '';
    const isTwimg: boolean = targetHost === 'twimg.com' || targetHost.endsWith('.twimg.com');
    if (referer.length > 0 && !stripIdentifying && !isTwimg) {
      headers['Referer'] = referer;
      const origin: string = originOf(referer);
      if (origin.length > 0) {
        headers['Origin'] = origin;
      }
    }
    if (cookies.length > 0 && !stripIdentifying) {
      headers['Cookie'] = cookies;
    }
    // r183 M-25：本站 DNT 开着时发 DNT: 1（全局 DNT 在 mergeHeaders 里另行处理）
    if (siteDnt) {
      headers['DNT'] = '1';
    }
    // 浏览器 fetch/XHR 拉媒体时带的 Sec-Fetch 三件套：缺了会被严的 CDN（MissAV）当机器人 403。
    // Dest=empty、Mode=cors（播放器拉流是跨站 CORS）；Site 按目标地址和来源页的实际关系算，不写死。
    headers['Sec-Fetch-Dest'] = 'empty';
    headers['Sec-Fetch-Mode'] = 'cors';
    headers['Sec-Fetch-Site'] = HttpClient.secFetchSite(targetUrl, referer);
    if (additionalHeadersJson.length > 0) {
      try {
        const extra: Record<string, string> = JSON.parse(additionalHeadersJson) as Record<string, string>;
        // r751（审查 307）：页面原请求头不能把身份头塞回来——Cookie/Cookie2/
        // Proxy-Authorization 一律不透传（Cookie 只走 cookies 参数）；敏感头
        // （Authorization/token 类）只在与来源页同站时透传，跨站 CDN 不给；
        // 本站移除识别头时 Referer/Origin/敏感头全拦。
        const sourceUrl: string = sourcePageUrl.length > 0 ? sourcePageUrl : targetUrl;
        const allowSensitive: boolean = targetUrl.length === 0 || sameSiteUrl(targetUrl, sourceUrl);
        for (const key of Object.keys(extra)) {
          const lower: string = key.trim().toLowerCase();
          if (lower === 'range' || lower === 'accept-encoding' || lower === 'host' ||
            lower === 'content-length' || lower === 'connection' || lower === 'if-range' ||
            lower === 'cookie' || lower === 'cookie2' || lower === 'proxy-authorization') {
            continue;
          }
          if (!allowSensitive && isSensitiveHeaderName(lower)) {
            continue;
          }
          if (stripIdentifying &&
            (lower === 'referer' || lower === 'origin' || isSensitiveHeaderName(lower))) {
            continue;
          }
          headers[key] = extra[key];
        }
      } catch (e) {
        // 请求头 JSON 解析失败就忽略，只用 Referer/Cookie
      }
    }
    // r753：googlevideo 直链身份对齐。直链 query 的 c= 是签发客户端
    // （MWEB/WEB/ANDROID_VR…），下载 UA/Referer/Origin 必须与签发客户端
    // 一致，整段 GET + 浏览器 UA + www Referer 混搭会被 403（11:07 真机
    // MWEB itag18 实证）。候选已带对齐头时不覆盖；旧任务（候选没带头）
    // 按 c= 现场补齐，重试即可恢复。原生客户端不发 Referer/Origin/Sec-Fetch。
    if (targetHost === 'googlevideo.com' || targetHost.endsWith('.googlevideo.com')) {
      const clientMatch: RegExpExecArray | null = /[?&]c=([A-Za-z0-9_]+)/.exec(targetUrl);
      const client: string = clientMatch && clientMatch[1] ? clientMatch[1] : '';
      const isWebClient: boolean = client === 'WEB' || client === 'MWEB' ||
        client === 'WEB_EMBEDDED' || client === 'TVHTML5' || client === '';
      let hasUa: boolean = false;
      for (const key of Object.keys(headers)) {
        if (key.toLowerCase() === 'user-agent') {
          hasUa = true;
        }
      }
      if (!hasUa) {
        if (client === 'MWEB') {
          headers['User-Agent'] =
            'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';
        } else if (client === 'ANDROID_VR') {
          headers['User-Agent'] =
            'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12; en_US; Quest 3) gzip';
        } else if (client === 'IOS') {
          headers['User-Agent'] =
            'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_1 like Mac OS X)';
        } else if (client === 'ANDROID') {
          headers['User-Agent'] =
            'com.google.android.youtube/21.26.364 (Linux; U; Android 11) gzip';
        } else if (client === 'WEB_EMBEDDED') {
          headers['User-Agent'] =
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.5 Safari/605.1.15,gzip(gfe)';
        } else if (client === 'WEB' || client === 'TVHTML5') {
          headers['User-Agent'] =
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
        }
      }
      if (isWebClient && !stripIdentifying) {
        const ytOrigin: string = client === 'MWEB'
          ? 'https://m.youtube.com' : 'https://www.youtube.com';
        headers['Referer'] = `${ytOrigin}/`;
        headers['Origin'] = ytOrigin;
      } else if (!isWebClient) {
        const stripKeys: string[] = ['referer', 'origin', 'sec-fetch-dest',
          'sec-fetch-mode', 'sec-fetch-site'];
        const kept: Record<string, string> = {};
        for (const key of Object.keys(headers)) {
          if (!stripKeys.includes(key.toLowerCase())) {
            kept[key] = headers[key];
          }
        }
        headers = kept;
      }
    }
    return headers;
  }

  /** 合并两个请求头表（后者覆盖前者），并注入 UA：浏览器真实 UA 优先，次之自定义 UA。 */
  private static mergeHeaders(base: Record<string, string>, extra?: Record<string, string>): Record<string, string> {
    const out: Record<string, string> = {};
    HttpClient.copyInto(out, base);
    if (extra) {
      HttpClient.copyInto(out, extra);
    }
    // r180 M-17：数据节省开着时，所有下载请求带 Save-Data: on（标准省流信号，服务器可回轻量内容）
    // r182 M-27：DNT 开关开着时，所有下载请求带 DNT: 1
    try {
      if (SettingsStore.getInstance().dataSaver) {
        out['Save-Data'] = 'on';
      }
      if (out['DNT'] === '0') { out['DNT'] = ''; }
      else if (SettingsStore.getInstance().doNotTrack && out['DNT'] === undefined) {
        out['DNT'] = '1';
      }
    } catch (e) {
      // 忽略
    }
    // r753：调用方显式带的 UA（如 YouTube 候选按签发客户端对齐的 UA）
    // 优先于浏览器 UA——签名直链认签发客户端身份，覆盖成浏览器 UA 会 403。
    let explicitUa: string = '';
    if (extra) {
      for (const key of Object.keys(extra)) {
        if (key.toLowerCase() === 'user-agent' && extra[key].length > 0) {
          explicitUa = extra[key];
        }
      }
    }
    if (explicitUa.length > 0) {
      out['User-Agent'] = explicitUa;
      return out;
    }
    if (HttpClient.webUserAgent.length > 0) {
      out['User-Agent'] = HttpClient.webUserAgent;
      return out;
    }
    try {
      const ua: string = SettingsStore.getInstance().customUserAgent;
      if (ua.length > 0) {
        out['User-Agent'] = ua;
      }
    } catch (e) {
      // 忽略，用默认 UA
    }
    return out;
  }

  /**
   * 对外统一的“下载请求头”出口：默认头 + 身份头 + 自定义 UA。
   * 单次整文件下载、分段下载、HLS 全部走这里，避免各写一套导致 UA/Cookie 不一致。
   */
  static downloadHeaders(referer: string, cookies: string, additionalHeadersJson: string,
    targetUrl: string = '', sourcePageUrl: string = ''): Record<string, string> {
    return HttpClient.mergeHeaders(HttpClient.defaultHeaders,
      HttpClient.buildDownloadHeaders(referer, cookies, additionalHeadersJson, targetUrl, sourcePageUrl));
  }

  private static copyInto(dst: Record<string, string>, src: Record<string, string>): void {
    for (const key of Object.keys(src)) {
      dst[key] = src[key];
    }
  }

  /** GET 拉取文本（如 m3u8 清单、HTML），非 200/206 抛错 */
  static async fetchText(url: string, extraHeaders?: Record<string, string>): Promise<string> {
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = HttpClient.timeouts();
    try {
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        header: HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders),
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: t.connect,
        readTimeout: t.read
      });
      if (response.responseCode !== 200 && response.responseCode !== 206) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      return response.result as string;
    } catch (e) {
      throw HttpClient.normalizeError(e as Object);
    } finally {
      request.destroy();
    }
  }

  /**
   * r632：原始请求——任意方法/头/字符串正文，返回状态码+响应头+二进制正文，非 2xx 不抛错。
   * 主文档 CSP 剥离代发（要原样状态与头）和 GM_xmlhttpRequest（绕网页跨域）共用。
   * 调用方传入的头优先于默认头（mergeHeaders 口径）。
   * r751：方法白名单校验（不支持的方法直接抛，不再静默降级 GET）；
   * maxRedirects >= 0 时透传（GM_xmlhttpRequest 的重定向控制）。
   */
  static async fetchRaw(url: string, method: string, extraHeaders?: Record<string, string>,
    bodyText: string = '', maxRedirects: number = -1): Promise<RawHttpResponse> {
    const upper: string = method.toUpperCase();
    if (upper !== 'GET' && upper !== 'POST' && upper !== 'PUT' && upper !== 'DELETE' &&
      upper !== 'HEAD' && upper !== 'OPTIONS') {
      throw new Error(`不支持的 HTTP 方法: ${upper}`);
    }
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = HttpClient.timeouts();
    try {
      let reqMethod: http.RequestMethod = http.RequestMethod.GET;
      if (upper === 'POST') {
        reqMethod = http.RequestMethod.POST;
      } else if (upper === 'PUT') {
        reqMethod = http.RequestMethod.PUT;
      } else if (upper === 'DELETE') {
        reqMethod = http.RequestMethod.DELETE;
      } else if (upper === 'HEAD') {
        reqMethod = http.RequestMethod.HEAD;
      } else if (upper === 'OPTIONS') {
        reqMethod = http.RequestMethod.OPTIONS;
      }
      const reqOptions: http.HttpRequestOptions = {
        method: reqMethod,
        header: HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders),
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: t.connect,
        readTimeout: Math.min(t.read, 30000)
      };
      if (bodyText.length > 0 && upper !== 'GET' && upper !== 'HEAD') {
        reqOptions.extraData = bodyText;
      }
      if (maxRedirects >= 0) {
        reqOptions.maxRedirects = maxRedirects;
      }
      const response: http.HttpResponse = await request.request(url, reqOptions);
      const headers: Record<string, string> = (response.header ?? {}) as Record<string, string>;
      const body: ArrayBuffer = (response.result instanceof ArrayBuffer)
        ? response.result as ArrayBuffer : new ArrayBuffer(0);
      return { code: response.responseCode, headers: headers, body: body };
    } catch (e) {
      throw HttpClient.normalizeError(e as Object);
    } finally {
      request.destroy();
    }
  }

  /**
   * r633：主文档 CSP 剥离专用流式代发（第二道防线，防无后缀直链爆内存）。
   * requestInStream 流式接收，绝不整包进内存后才判定：
   * - headersReceive 一到就查 Content-Type（非 text/html / application/xhtml+xml
   *   立即 destroy 中止）与 Content-Length（> maxBodyBytes 立即中止）；
   * - dataReceive 累计超过 maxBodyBytes 立即 destroy 中止；
   * - 中止抛 ERR_MAIN_DOC_ABORTED 前缀错误，上层安全结束响应不转圈。
   * Accept-Encoding 强制 identity：流式块不经透明解压，压缩正文塞回 WebView
   * 且已剔除 content-encoding 头会成乱码；identity 同时让上限按真实字节算。
   */
  static async fetchHtmlCapped(url: string, extraHeaders: Record<string, string>,
    maxBodyBytes: number): Promise<RawHttpResponse> {
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = HttpClient.timeouts();
    const chunks: Array<ArrayBuffer> = [];
    let received: number = 0;
    let abortReason: string = '';
    let respHeaders: Record<string, string> = {};
    let headerStatus: number = -1;
    const abort = (reason: string): void => {
      if (abortReason.length === 0) {
        abortReason = reason;
        logWarn(`主文档代发中止（${reason}）: ${url.substring(0, 120)}`);
        try { request.destroy(); } catch (e) { /* 已断开忽略 */ }
      }
    };
    const headersHandler = (header: Object): void => {
      const headers: Record<string, string> = {};
      const raw: Record<string, Object> = header as Record<string, Object>;
      for (const key of Object.keys(raw)) {
        headers[key] = `${raw[key]}`;
      }
      respHeaders = headers;
      let statusLine: string = '';
      let contentType: string = '';
      let contentLength: number = -1;
      for (const key of Object.keys(headers)) {
        const lk: string = key.toLowerCase();
        if (lk === 'status-line') {
          statusLine = headers[key];
        } else if (lk === 'content-type') {
          contentType = headers[key].toLowerCase();
        } else if (lk === 'content-length') {
          const n: number = parseInt(headers[key], 10);
          if (!isNaN(n)) {
            contentLength = n;
          }
        }
      }
      const m: RegExpExecArray | null = /(\d{3})/.exec(statusLine);
      headerStatus = m ? parseInt(m[1], 10) : -1;
      // 重定向中间响应不判定，等最终响应头（headersReceive 会再触发）
      if (headerStatus >= 300 && headerStatus < 400) {
        return;
      }
      if (contentType.length > 0 &&
        contentType.indexOf('text/html') < 0 &&
        contentType.indexOf('application/xhtml+xml') < 0) {
        abort(`Content-Type 非 HTML: ${contentType.substring(0, 60)}`);
        return;
      }
      if (contentLength > maxBodyBytes) {
        abort(`Content-Length ${contentLength} 超上限 ${maxBodyBytes}`);
      }
    };
    const dataHandler = (chunk: ArrayBuffer): void => {
      if (abortReason.length > 0 || chunk.byteLength === 0) {
        return;
      }
      received += chunk.byteLength;
      if (received > maxBodyBytes) {
        abort(`累计接收 ${received} 超上限 ${maxBodyBytes}`);
        return;
      }
      chunks.push(chunk);
    };
    try {
      request.on('headersReceive', headersHandler);
      request.on('dataReceive', dataHandler);
      const headers: Record<string, string> = HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders);
      headers['Accept-Encoding'] = 'identity';
      const code: number = await request.requestInStream(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: t.connect,
        readTimeout: Math.min(t.read, 30000)
      });
      if (abortReason.length > 0) {
        throw new Error(`${ERR_MAIN_DOC_ABORTED}: ${abortReason}`);
      }
      const body: Uint8Array = new Uint8Array(received);
      let offset: number = 0;
      for (const chunk of chunks) {
        body.set(new Uint8Array(chunk), offset);
        offset += chunk.byteLength;
      }
      return { code: code > 0 ? code : headerStatus, headers: respHeaders, body: body.buffer as ArrayBuffer };
    } catch (e) {
      if (abortReason.length > 0) {
        throw new Error(`${ERR_MAIN_DOC_ABORTED}: ${abortReason}`);
      }
      throw HttpClient.normalizeError(e as Object);
    } finally {
      try { request.off('headersReceive', headersHandler); } catch (e) { /* 忽略 */ }
      try { request.off('dataReceive', dataHandler); } catch (e) { /* 忽略 */ }
      try { request.destroy(); } catch (e) { /* 忽略 */ }
    }
  }

  /** GET 拉取二进制（如 TS 分片、密钥），非 200/206 抛错 */
  static async fetchArrayBuffer(url: string, extraHeaders?: Record<string, string>,
    forceIPv4: boolean = false): Promise<ArrayBuffer> {
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = HttpClient.timeouts();
    try {
      const reqOptions: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders),
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: t.connect,
        readTimeout: t.read
      };
      // r599：YouTube 音频流同属 googlevideo，用户 IPv6 出口被封，强制 IPv4。
      if (forceIPv4) {
        reqOptions.addressFamily = http.AddressFamily.ONLY_V4;
      }
      const response: http.HttpResponse = await request.request(url, reqOptions);
      if (response.responseCode !== 200 && response.responseCode !== 206) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      return response.result as ArrayBuffer;
    } catch (e) {
      throw HttpClient.normalizeError(e as Object);
    } finally {
      request.destroy();
    }
  }

  /** GET 拉取二进制并按块报进度（分片下载时网速实时更新用） */
  static async fetchArrayBufferWithProgress(url: string, extraHeaders?: Record<string, string>,
    onProgress?: (received: number, total: number) => void, override?: Timeouts): Promise<ArrayBuffer> {
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = override ?? HttpClient.timeouts();
    const progressHandler = (info: http.DataReceiveProgressInfo): void => {
      if (onProgress) {
        onProgress(info.receiveSize, info.totalSize);
      }
    };
    try {
      request.on('dataReceiveProgress', progressHandler);
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        header: HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders),
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: t.connect,
        readTimeout: t.read
      });
      if (response.responseCode !== 200 && response.responseCode !== 206) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      return response.result as ArrayBuffer;
    } catch (e) {
      throw HttpClient.normalizeError(e as Object);
    } finally {
      request.off('dataReceiveProgress', progressHandler);
      request.destroy();
    }
  }

  /**
   * r717：流式下载到磁盘——废弃「整文件拉进内存」的 fetchArrayBufferWithProgress。
   * 用 requestInStream + on('dataReceive')：每收到一块 ArrayBuffer 立刻落盘，
   * 内存占用恒定（只留一块数据，通常几十 KB），不随文件大小增长。
   *
   * r751 口径（审查 655/661/734/765/777/779/811/912）：
   * - 一律 Accept-Encoding: identity 且响应头回压缩编码直接拒绝落盘——
   *   压缩正文的字节数与 Range/总大小对不上，续传必坏；
   * - 状态确认前绝不开文件/TRUNC：判定前数据只进 4MB 预决策缓冲，
   *   错误页/重定向中间响应不污染临时文件；
   * - 续传只认严格校验的 206（Content-Range 起点=断点、终点/总大小
   *   与 expectedTotal 一致），APPEND 前核对临时文件实际长度=断点；
   *   回 200 先验 Content-Length 与正文（非 HTML 中间页）才清文件重下，
   *   校验不过保留临时文件回退；
   * - 写盘走 writeFully 短写循环；结束核对已写=区间终点+1/总大小，
   *   不满抛 SHORT_READ，不把半成品报成功；
   * - liveStream 直播段：首包 FLV/TS 魔数校验后才落盘，续段可剥 FLV 头。
   *
   * @param url 目标地址
   * @param filePath 落盘路径（调用方保证在沙箱 cacheDir 临时文件）
   * @param extraHeaders 请求头（浏览器身份）
   * @param onChunk 每写一块后的回调（chunk 字节、累计字节、总大小）
   * @param shouldStop 每块到达时问一次：是否暂停/取消（毫秒级响应）
   * @param override 超时覆盖
   * @param options 续传/直播附加选项
   */
  static async streamToFile(url: string, filePath: string,
    extraHeaders: Record<string, string>,
    onChunk: (chunkBytes: number, received: number, total: number) => void,
    shouldStop: () => StreamStopDecision,
    override?: Timeouts,
    options?: StreamToFileOptions): Promise<StreamResult> {
    HttpClient.activeStreams++;
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = override ?? HttpClient.timeouts();
    const resumeFrom: number = options?.resumeFrom ?? 0;
    const liveStream: boolean = options?.liveStream === true;
    const appendFrom: number = liveStream ? (options?.appendFrom ?? 0) : 0;
    const stripFlvHeader: boolean = liveStream && options?.stripFlvHeader === true;
    let livePrefixChecked: boolean = false;
    let liveFirstChunkLogged: boolean = false;
    let liveWatchdog: number = -1;
    let fd: number = -1;
    let decided: boolean = false;
    let appendMode: boolean = false;
    let pendingChunks: Array<ArrayBuffer> = [];
    let pendingBytes: number = 0;
    // 预决策缓冲封顶 4MB，给在途单块留余量，流式路径内存恒定 <10MB
    const PENDING_CAP: number = 1024 * 1024;
    let stopReason: 'pause' | 'cancel' | null = null;
    let received: number = 0;
    let total: number = -1;
    // r936：total 是否来自响应头声明（200 的 Content-Length / 206 的
    // Content-Range 总量）。声明值是完成核对的权威口径，dataReceiveProgress
    // 的估算 totalSize 不得把它顶大（顶大后正常下完也会误判短读）。
    let declaredTotal: boolean = false;
    let responseCode: number = -1;
    let streamErrorMessage: string = '';
    let rangeInvalid: boolean = false;
    let rangeEnd: number = -1;
    let httpErrorStatus: number = -1;
    let waitingResume200: boolean = false;
    let resumeContentLength: number = -1;
    // 目标本身是 .html/.htm/.xhtml 时正文像 HTML 不算中间页
    const allowHtml: boolean = /\.(html|htm|xhtml)$/i.test(url.split(/[?#]/)[0]);
    let sniffChunkIndex: number = 0;
    let sniffPrefix: string = '';
    let sniffRawBytes: number = 0;
    let redirectPending: boolean = false;
    let retryAfterSec: number = 0;
    let alreadyComplete: boolean = false;
    // 异步写盘队列（华为官方指导：耗时 write 用异步接口避免阻塞主线程；
    // 2026-12-19 真机同步 writeFully 整包 4MB 落盘触发 APP_FREEZE）。
    // dataReceive 只入队（每片 ≤256KB），drain 逐片 await fs.write；
    // 队列封顶背压：超限断流抛错，半成品保留由上层 Range 续传。
    const WRITE_SLICE: number = 256 * 1024;
    const WRITE_QUEUE_CAP: number = 32 * 1024 * 1024;
    let writeQueue: Array<ArrayBuffer> = [];
    let queuedBytes: number = 0;
    let draining: boolean = false;
    let drainPromise: Promise<void> | null = null;
    let writeError: string = '';
    let queueAbandoned: boolean = false;

    const drainWrites = async (): Promise<void> => {
      if (draining) {
        return;
      }
      draining = true;
      try {
        while (writeQueue.length > 0 && writeError.length === 0) {
          if (stopReason === 'cancel') {
            writeQueue = [];
            HttpClient.globalQueuedBytes -= queuedBytes;
            queuedBytes = 0;
            break;
          }
          const buf: ArrayBuffer = writeQueue[0];
          let done: number = 0;
          while (done < buf.byteLength) {
            const slice: ArrayBuffer = done === 0 ? buf : buf.slice(done);
            const n: number = await fs.write(fd, slice);
            if (n <= 0 || n > slice.byteLength) {
              throw new Error(`流式写盘异常: 期望至多 ${slice.byteLength}，返回 ${n}`);
            }
            done += n;
          }
          writeQueue.shift();
          queuedBytes -= buf.byteLength;
          HttpClient.globalQueuedBytes -= buf.byteLength;
          received += buf.byteLength;
          onChunk(buf.byteLength, received, total);
          // 每片后让出事件循环，UI/看门狗有机会跑，杜绝长任务饿死主线程
          await new Promise<void>((resolve: () => void): void => {
            setTimeout(resolve, 0);
          });
        }
      } catch (e) {
        if (writeError.length === 0) {
          writeError = e instanceof Error ? e.message : `${e}`;
        }
        try { request.destroy(); } catch (e2) { /* 忽略 */ }
      } finally {
        draining = false;
        if (queueAbandoned && queuedBytes > 0) {
          HttpClient.globalQueuedBytes -= queuedBytes;
          queuedBytes = 0;
          writeQueue = [];
        }
        if (HttpClient.globalQueuedBytes < 0) {
          HttpClient.globalQueuedBytes = 0;
        }
      }
    };

    const enqueueWrite = (chunk: ArrayBuffer): void => {
      let offset: number = 0;
      while (offset < chunk.byteLength) {
        const end: number = Math.min(chunk.byteLength, offset + WRITE_SLICE);
        writeQueue.push(offset === 0 && end === chunk.byteLength ?
          chunk : chunk.slice(offset, end));
        queuedBytes += end - offset;
        HttpClient.globalQueuedBytes += end - offset;
        offset = end;
      }
      const fairShare: number = Math.max(1024 * 1024, Math.min(
        WRITE_QUEUE_CAP,
        Math.floor(96 * 1024 * 1024 / Math.max(1, HttpClient.activeStreams))));
      const globalOver: boolean =
        HttpClient.globalQueuedBytes > 96 * 1024 * 1024 &&
        queuedBytes > fairShare;
      if ((queuedBytes > WRITE_QUEUE_CAP || globalOver) && writeError.length === 0) {
        writeError = `${ERR_SHORT_READ}: 写盘背压超限（队列 ${queuedBytes} 字节），断流续传`;
        logWarn(`流式下载背压超限，断流保留半成品续传: 队列 ${queuedBytes} 字节 ` +
          `全局 ${HttpClient.globalQueuedBytes} 字节`);
        try { request.destroy(); } catch (e) { /* 忽略 */ }
        return;
      }
      if (!draining) {
        drainPromise = drainWrites();
      }
    };

    const flushWrites = async (): Promise<void> => {
      while (draining || writeQueue.length > 0) {
        if (!draining) {
          drainPromise = drainWrites();
        }
        if (drainPromise !== null) {
          await drainPromise;
        }
        if (writeError.length > 0 || stopReason === 'cancel') {
          break;
        }
      }
      if (writeError.length > 0 && streamErrorMessage.length === 0) {
        streamErrorMessage = writeError;
      }
    };

    const openForWrite = (append: boolean): void => {
      if (append) {
        // 审查 655：APPEND 前核对临时文件实际长度与断点，长度对不上
        // （被截断/被别的任务写过）绝不续写，保留文件回退全量重下
        const expected: number = liveStream ? appendFrom : resumeFrom;
        let size: number = -1;
        try {
          size = fs.statSync(filePath).size;
        } catch (e) {
          size = -1;
        }
        if (size !== expected) {
          rangeInvalid = true;
          throw new Error(`续传临时文件长度 ${size} 与断点 ${expected} 不一致，回退全量重下`);
        }
      }
      const mode: number = append
        ? (fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND)
        : (fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fd = fs.openSync(filePath, mode).fd;
      appendMode = append;
      decided = true;
      if (append) {
        received = liveStream ? appendFrom : resumeFrom;
      }
      // 判定前缓冲的块按序入异步写队列（分片 await fs.write，不阻塞主线程）
      for (const buf of pendingChunks) {
        if (buf.byteLength > 0) {
          enqueueWrite(buf);
        }
      }
      pendingChunks = [];
      pendingBytes = 0;
    };

    const rejectResume200 = (reason: string): void => {
      rangeInvalid = true;
      logWarn(`Range 试探: 200 ${reason}，保留临时文件，回退全量重下`);
      try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
    };

    // 续传回 200：先验声明大小与正文像不像 HTML 中间页，通过才清文件从 0 写；
    // final=true 是流已结束的最后一验（正文为空直接短读报错）
    const verifyResume200 = (final: boolean): void => {
      if (decided || stopReason !== null || httpErrorStatus > 0 ||
        streamErrorMessage.length > 0) {
        return;
      }
      const expectedTotal: number = options?.expectedTotal ?? -1;
      if (expectedTotal > 0 && resumeContentLength > 0 &&
        resumeContentLength !== expectedTotal) {
        rejectResume200(`Content-Length ${resumeContentLength} 与期望大小 ${expectedTotal} 不符`);
        return;
      }
      if (pendingBytes === 0) {
        if (final) {
          throw new Error(`${ERR_SHORT_READ}: 续传回 200 但正文为空`);
        }
        return;
      }
      if (!allowHtml) {
        while (sniffChunkIndex < pendingChunks.length && sniffPrefix.length < 512) {
          const bytes: Uint8Array = new Uint8Array(pendingChunks[sniffChunkIndex]);
          sniffChunkIndex++;
          for (let i: number = 0; i < bytes.length && sniffPrefix.length < 512; i++) {
            const b: number = bytes[i];
            sniffRawBytes++;
            if (sniffPrefix.length === 0 && (b === 32 || (b >= 9 && b <= 13))) {
              continue;
            }
            sniffPrefix += String.fromCharCode(b);
            if (sniffRawBytes === 3 && sniffPrefix === 'ï»¿') {
              sniffPrefix = '';
            }
          }
        }
        if (!final && sniffPrefix.length < 16) {
          return;
        }
        const lower: string = sniffPrefix.toLowerCase();
        const isXml: boolean = lower.startsWith('<?xml');
        const htmlish: boolean = isXml || lower.startsWith('<!doctype html') ||
          lower.startsWith('<html') || lower.startsWith('<head') ||
          lower.startsWith('<body') || lower.startsWith('<title') ||
          (isXml && lower.indexOf('<html') >= 0);
        if (htmlish) {
          rejectResume200('正文疑似 HTML 中间页');
          return;
        }
        if (isXml && !final && sniffPrefix.length < 512) {
          return;
        }
      }
      waitingResume200 = false;
      logInfo('Range 试探: 服务器回 200，正文检查通过，清空临时文件从 0 重下');
      openForWrite(false);
    };

    // 直播段首包：FLV（首段/续段）或 TS 同步字节（首段）才落盘，
    // 错误页/中间页的 HTML 首包直接拒绝；续段按需剥 FLV 头+PreviousTagSize
    const processLivePrefix = (final: boolean): void => {
      if (livePrefixChecked || rangeInvalid) {
        return;
      }
      if (pendingBytes < 13 && !final) {
        return;
      }
      if (pendingBytes === 0) {
        return;
      }
      if (final && pendingBytes < 13) {
        streamErrorMessage = 'INVALID_FLV: 直播段不足完整文件头';
        return;
      }
      const head: Uint8Array = new Uint8Array(Math.min(pendingBytes, 64));
      let filled: number = 0;
      for (const buf of pendingChunks) {
        const bytes: Uint8Array = new Uint8Array(buf);
        for (let i: number = 0; i < bytes.length && filled < head.length; i++) {
          head[filled] = bytes[i];
          filled++;
        }
        if (filled >= head.length) {
          break;
        }
      }
      const isFlv: boolean = filled >= 3 && head[0] === 0x46 && head[1] === 0x4C &&
        head[2] === 0x56;
      const isTsSync: boolean = filled >= 1 && head[0] === 0x47;
      if ((!isFlv && !isTsSync) || (appendFrom > 0 && !isFlv)) {
        streamErrorMessage = 'INVALID_FLV: 直播首包魔数不符（疑似错误页）';
        logWarn(`直播流首包魔数不符 head=${head[0]},${head[1]},${head[2]}，拒绝落盘`);
        try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
        return;
      }
      livePrefixChecked = true;
      let strip: number = 0;
      if (stripFlvHeader && filled >= 9) {
        const headerSize: number = head[5] * 16777216 + head[6] * 65536 +
          head[7] * 256 + head[8];
        if (headerSize >= 9 && headerSize <= 1024) {
          strip = headerSize + 4;
        }
      }
      if (strip > 0) {
        let skip: number = strip;
        const kept: Array<ArrayBuffer> = [];
        for (const buf of pendingChunks) {
          if (skip >= buf.byteLength) {
            skip -= buf.byteLength;
          } else if (skip > 0) {
            kept.push(buf.slice(skip));
            skip = 0;
          } else {
            kept.push(buf);
          }
        }
        pendingChunks = kept;
        pendingBytes = Math.max(0, pendingBytes - strip);
      }
      openForWrite(appendFrom > 0);
    };

    const parseStatus = (text: string): number => {
      const m: RegExpExecArray | null =
        /^(?:HTTP\/[\d.]+\s+)?(\d{3})(?:\s|$)/i.exec(text.trim());
      return m ? parseInt(m[1], 10) : -1;
    };

    const headersHandler = (header: Object): void => {
      if (decided || rangeInvalid) {
        return;
      }
      const raw: Record<string, Object> = header as Record<string, Object>;
      let statusLine: string = '';
      let pseudoStatus: string = '';
      let statusHeader: string = '';
      let httpKey: string = '';
      let contentRange: string = '';
      let contentEncoding: string = '';
      let contentLengthText: string = '';
      let retryAfterText: string = '';
      for (const key of Object.keys(raw)) {
        const lower: string = key.toLowerCase();
        if (lower === 'status-line') {
          statusLine = `${raw[key]}`;
        } else if (lower === ':status') {
          pseudoStatus = `${raw[key]}`;
        } else if (lower === 'status') {
          statusHeader = `${raw[key]}`;
        } else if (lower.startsWith('http/')) {
          httpKey = key;
        } else if (lower === 'content-range') {
          contentRange = `${raw[key]}`;
        } else if (lower === 'content-encoding') {
          contentEncoding = `${raw[key]}`.trim().toLowerCase();
        } else if (lower === 'content-length') {
          contentLengthText = `${raw[key]}`.trim();
        } else if (lower === 'retry-after') {
          retryAfterText = `${raw[key]}`.trim();
        }
      }
      let status: number = parseStatus(statusLine);
      if (status < 0) {
        status = parseStatus(pseudoStatus);
      }
      if (status < 0) {
        status = parseStatus(statusHeader);
      }
      if (status < 0 && httpKey.length > 0) {
        status = parseStatus(httpKey);
      }
      if (status === 301 || status === 302 || status === 303 ||
        status === 307 || status === 308) {
        // 重定向中间响应：丢弃已缓冲的中间正文，等最终响应头再判定
        redirectPending = true;
        pendingChunks = [];
        pendingBytes = 0;
        return;
      }
      redirectPending = false;
      if (retryAfterText.length > 0) {
        retryAfterSec = HttpClient.parseRetryAfterSec(retryAfterText);
      }
      if (status < 0 && /^bytes\s+\d+-\d+\//i.test(contentRange)) {
        status = 206;
      }
      if (liveStream) {
        let contentType: string = '';
        let transferEncoding: string = '';
        for (const key of Object.keys(raw)) {
          const lower: string = key.toLowerCase();
          if (lower === 'content-type') {
            contentType = `${raw[key]}`;
          } else if (lower === 'transfer-encoding') {
            transferEncoding = `${raw[key]}`;
          }
        }
        logInfo(`直播流响应头 status=${status} contentType=${contentType} ` +
          `contentLength=${contentLengthText} transferEncoding=${transferEncoding}`);
        if (status >= 300) {
          httpErrorStatus = status;
        }
        return;
      }
      if (resumeFrom > 0 && status === 200) {
        resumeContentLength = /^\d+$/.test(contentLengthText)
          ? Number(contentLengthText) : -1;
        if (!Number.isSafeInteger(resumeContentLength)) {
          resumeContentLength = -1;
        }
      }
      try {
        // 审查 779：identity 被无视回压缩编码，字节口径全乱，拒绝落盘
        if (contentEncoding.length > 0 && contentEncoding !== 'identity') {
          rangeInvalid = true;
          logWarn(`流式下载: 服务器无视 identity 回 ${contentEncoding}，拒绝落盘`);
          try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
          return;
        }
        if (status === 206) {
          // 审查 734/912：只有严格校验过的 206 才 APPEND，Content-Range
          // 缺失/起点终点总大小任一不符都回退，绝不凭一个头就追加
          const m: RegExpExecArray | null =
            /bytes\s+(\d+)-(\d+)\/(\d+|\*)/i.exec(contentRange);
          const start: number = m ? parseInt(m[1], 10) : -1;
          const end: number = m ? parseInt(m[2], 10) : -1;
          const rangeTotal: number = m && m[3] !== '*' ? parseInt(m[3], 10) : -1;
          const expectedTotal: number = options?.expectedTotal ?? -1;
          const valid: boolean = start === resumeFrom && end >= start &&
            (rangeTotal < 0 || end < rangeTotal) &&
            (expectedTotal <= 0 || rangeTotal < 0 || rangeTotal === expectedTotal);
          if (valid) {
            rangeEnd = end;
            if (rangeTotal > 0) {
              total = rangeTotal;
              declaredTotal = true;
            }
            if (resumeFrom > 0) {
              logInfo(`Range 试探: 206 合法，从 ${resumeFrom} 字节追加续传`);
              openForWrite(true);
            } else {
              openForWrite(false);
            }
          } else {
            rangeInvalid = true;
            logWarn(`Range 试探: 206 但 Content-Range 不合法（期望起点 ${resumeFrom}，` +
              `头=${contentRange}），回退全量重下`);
            try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
          }
        } else if (status === 200) {
          rangeEnd = -1;
          // r936：200 的 Content-Length 就是整文件总大小，必须纳入完成
          // 核对。此前只在续传回 200 时记 resumeContentLength、从不写
          // total，progress 回调又不报 totalSize 时 total 恒 -1，服务器
          // 提前断流（干净关闭）会被当下完报成功。identity 编码已在
          // 上方把关，CL 与落盘字节同口径。
          const declaredLength: number = /^\d+$/.test(contentLengthText)
            ? Number(contentLengthText) : -1;
          if (declaredLength > 0 && Number.isSafeInteger(declaredLength)) {
            total = declaredLength;
            declaredTotal = true;
          }
          if (resumeFrom > 0) {
            waitingResume200 = true;
            verifyResume200(false);
          } else {
            openForWrite(false);
          }
        } else if (status === 416 && resumeFrom > 0) {
          // 416 且断点=声明总大小（或 Content-Range */total 与断点一致）：
          // 临时文件已完整，判完成落位，不再回退重下/换引擎（真机重启后
          // 29739169 字节完整文件带 Range 得 416 又落 aria2 兜底实证）
          const starMatch: RegExpExecArray | null =
            /bytes\s+\*\/(\d+)/i.exec(contentRange);
          const starTotal: number = starMatch ? parseInt(starMatch[1], 10) : -1;
          const expectedTotal416: number = options?.expectedTotal ?? -1;
          const completeTotal: number = starTotal > 0 ? starTotal : expectedTotal416;
          if (completeTotal > 0 && resumeFrom === completeTotal) {
            alreadyComplete = true;
            decided = true;
            total = completeTotal;
            received = resumeFrom;
            rangeEnd = completeTotal - 1;
            logInfo(`Range 试探: 416 且临时文件已完整（${resumeFrom}/${completeTotal}），判完成落位`);
          } else {
            rangeInvalid = true;
            logWarn(`Range 试探: 416（偏移 ${resumeFrom} 不可满足），回退全量重下`);
          }
          try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
        } else if (status >= 300) {
          // 审查 765：错误状态在开文件前拦下，错误页不污染临时文件
          httpErrorStatus = status;
          try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
        }
      } catch (e) {
        if (!rangeInvalid && streamErrorMessage.length === 0) {
          streamErrorMessage = e instanceof Error ? e.message : `${e}`;
        }
        try { request.destroy(); } catch (e2) { /* 已断开则忽略 */ }
      }
    };

    const dataHandler = (chunk: ArrayBuffer): void => {
      if (stopReason !== null || rangeInvalid) {
        return;
      }
      try {
        const decision: StreamStopDecision = shouldStop();
        if (decision !== 'continue') {
          stopReason = decision;
          try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
          return;
        }
        if (redirectPending || chunk.byteLength === 0) {
          return;
        }
        if (liveStream && !liveFirstChunkLogged) {
          liveFirstChunkLogged = true;
          logInfo(`[r932] 直播流首包到达 bytes=${chunk.byteLength}`);
        }
        if (!decided) {
          pendingChunks.push(chunk);
          pendingBytes += chunk.byteLength;
          if (liveStream) {
            processLivePrefix(false);
            return;
          }
          if (waitingResume200) {
            verifyResume200(false);
          }
          if (!decided && !rangeInvalid && pendingBytes > PENDING_CAP) {
            // 响应头迟迟不来还一直来数据：零起点且正文非 HTML 可直接落盘，
            // 其余不敢猜 200/206，判 Range 试探无效回退全量重下
            let prefix: string = '';
            if (pendingChunks.length > 0) {
              const bytes: Uint8Array = new Uint8Array(pendingChunks[0]);
              const n: number = Math.min(bytes.length, 64);
              for (let i: number = 0; i < n; i++) {
                prefix += String.fromCharCode(bytes[i]);
              }
            }
            const lower: string = prefix.trimStart().toLowerCase();
            const htmlish: boolean = lower.startsWith('<!doctype') ||
              lower.startsWith('<html') || lower.startsWith('<head') ||
              lower.startsWith('<body') || lower.startsWith('<?xml');
            if ((resumeFrom === 0 || waitingResume200) && !htmlish) {
              logInfo(`Range 试探: 状态未知但正文已缓冲 ${pendingBytes} 字节且非 HTML，零起点直接落盘`);
              openForWrite(false);
            } else {
              rangeInvalid = true;
              logWarn(`Range 试探: 判定前已缓冲 ${pendingBytes} 字节，回退全量重下`);
              try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
            }
          }
          return;
        }
        enqueueWrite(chunk);
      } catch (e) {
        if (streamErrorMessage.length === 0) {
          streamErrorMessage = e instanceof Error ? e.message : `${e}`;
        }
        try { request.destroy(); } catch (e2) { /* 已断开则忽略 */ }
      }
    };

    const progressHandler = (info: http.DataReceiveProgressInfo): void => {
      // r936：已有响应头声明总量时，进度估算不得再顶大 total
      if (!declaredTotal && info.totalSize > 0) {
        const reported: number = (appendMode ? resumeFrom : 0) + info.totalSize;
        if (reported > total) {
          total = reported;
        }
      }
    };

    const endHandler = (): void => {
    };

    try {
      if (options?.onRequestReady) {
        options.onRequestReady(request);
      }
      request.on('headersReceive', headersHandler);
      request.on('dataReceive', dataHandler);
      request.on('dataReceiveProgress', progressHandler);
      request.on('dataEnd', endHandler);
      let headers: Record<string, string> =
        HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders);
      // 审查 779：流式一律 identity，首下/续传同一口径
      headers['Accept-Encoding'] = 'identity';
      if (liveStream) {
        const filtered: Record<string, string> = {};
        for (const key of Object.keys(headers)) {
          const lower: string = key.toLowerCase();
          if (lower !== 'range' && lower !== 'if-range') {
            filtered[key] = headers[key];
          }
        }
        headers = filtered;
      }
      if (resumeFrom > 0 && !liveStream) {
        headers['Range'] = `bytes=${resumeFrom}-`;
        // 审查 777：带 If-Range 做远端版本校验，文件换了服务器回 200，
        // 走 verifyResume200 校验而不是把新文件尾巴拼到旧文件上
        const ifRange: string = options?.ifRange ?? '';
        if (ifRange.length > 0) {
          headers['If-Range'] = ifRange;
        }
      }
      if (liveStream) {
        // r932 停录看门狗：直播流无数据时 dataReceive 不触发，暂停/删除
        // 原先要等 readTimeout（60s）才停；每 500ms 查 shouldStop 立即断流
        liveWatchdog = setInterval((): void => {
          if (stopReason !== null) {
            return;
          }
          let decision: StreamStopDecision = 'continue';
          try {
            decision = shouldStop();
          } catch (e) {
            return;
          }
          if (decision !== 'continue') {
            stopReason = decision;
            logInfo(`[r932] 直播停录看门狗触发 decision=${decision}`);
            try { request.destroy(); } catch (e) { /* 忽略 */ }
          }
        }, 500);
      }
      responseCode = await request.requestInStream(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: t.connect,
        readTimeout: t.read
      });
      // 等异步写队列排空再判定（暂停保留已写进度，取消丢弃队列）
      await flushWrites();
      if (alreadyComplete) {
        return { written: received, total: total, responseCode: 206 };
      }
      if (httpErrorStatus === 429 || responseCode === 429) {
        const cool: number = HttpClient.noteRateLimited(url, retryAfterSec);
        throw new Error(`HTTP 429 retry-after=${cool}`);
      }
      if (httpErrorStatus > 0) {
        throw new Error(`HTTP ${httpErrorStatus}`);
      }
      if (rangeInvalid) {
        throw new Error(`${ERR_STREAM_RANGE_INVALID}: Range 试探不合法`);
      }
      if (responseCode !== 200 && responseCode !== 206) {
        throw new Error(`HTTP ${responseCode}`);
      }
      if (redirectPending) {
        throw new Error('HTTP 重定向未完成：最终响应头未到达');
      }
      if (!decided && liveStream) {
        processLivePrefix(true);
        if (streamErrorMessage.length > 0) {
          throw new Error(streamErrorMessage);
        }
      }
      if (!decided && !liveStream) {
        if (responseCode === 206) {
          throw new Error(`${ERR_STREAM_RANGE_INVALID}: 206 但响应头无法校验区间`);
        }
        if (resumeFrom > 0) {
          if (stopReason === null && streamErrorMessage.length === 0) {
            const decision: StreamStopDecision = shouldStop();
            if (decision !== 'continue') {
              stopReason = decision;
            } else {
              verifyResume200(true);
              if (rangeInvalid) {
                throw new Error(`${ERR_STREAM_RANGE_INVALID}: 续传回 200 正文校验失败`);
              }
            }
          }
        } else {
          openForWrite(false);
        }
      }
      // 晚开分支（processLivePrefix/verifyResume200/openForWrite）入队的
      // pending 先排空：小分片（如 DASH init 706B）headers 未判定、pending
      // 不超预决策 cap，流结束才开文件入队，received 在写完后才累加；
      // 不先排空就做大小核对会误报 SHORT_READ（已写 0，总大小 706）
      try {
        await flushWrites();
      } catch (flushErr) {
        // 写错误已记 streamErrorMessage，由下方检查抛出
      }
      if (streamErrorMessage.length > 0) {
        throw new Error(streamErrorMessage);
      }
      if (stopReason === 'pause') {
        throw new Error(`${ERR_STREAM_PAUSED}: 用户暂停`);
      }
      if (stopReason === 'cancel') {
        throw new Error(`${ERR_STREAM_CANCELED}: 用户取消`);
      }
      // 审查 811：结束核对已写与声明区间/总大小，不满不报成功
      // r936：核对本响应声明——Content-Range 区间终点、Content-Length
      // 总量（progress 总量兜底）；不一致（尤其已写更小）判短读失败，
      // 半成品保留由上层 Range 续传/自动重试。总大小全未知（chunked
      // 且无声明）不误杀；直播段 liveStream 不进核对。
      if (!liveStream && rangeEnd >= 0 && received !== rangeEnd + 1) {
        logWarn(`[r936] 大小不一致 downloaded=${received} total=${rangeEnd + 1} ` +
          `判失败重试（流式区间未写满）`);
        throw new Error(`${ERR_SHORT_READ}: 流式下载区间未写满（已写 ${received}，` +
          `区间终点 ${rangeEnd}）`);
      }
      if (!liveStream && total > 0 && received !== total) {
        logWarn(`[r936] 大小不一致 downloaded=${received} total=${total} ` +
          `判失败重试（流式 Content-Length 核对）`);
        throw new Error(`${ERR_SHORT_READ}: 流式下载大小不符（已写 ${received}，` +
          `总大小 ${total}）`);
      }
      // 调用方已知总大小 expectedTotal 与已写不一致不在此硬抛：动态
      // 内容（r432）要由引擎层复探判定接受/判失败，这里只认本响应
      // 自己的声明（区间终点/Content-Length），声明与正文对不上才是
      // 无可辩驳的截断。
      HttpClient.clearRateLimitStreak(url);
      return { written: received, total: total, responseCode: responseCode };
    } catch (e) {
      // 异常/断流也要先排空写队列，半成品进度与磁盘一致供续传
      try { await flushWrites(); } catch (flushErr) { /* 写错误已记 streamErrorMessage */ }
      if (alreadyComplete) {
        return { written: received, total: total, responseCode: 206 };
      }
      const err: Error = e instanceof Error ? e : new Error(`${e}`);
      if ((httpErrorStatus === 429 || responseCode === 429) &&
        !err.message.startsWith('HTTP 429')) {
        const cool: number = HttpClient.noteRateLimited(url, retryAfterSec);
        throw new Error(`HTTP 429 retry-after=${cool}`);
      }
      if (err.message.startsWith(ERR_STREAM_PAUSED) ||
        err.message.startsWith(ERR_STREAM_CANCELED) ||
        err.message.startsWith(ERR_STREAM_RANGE_INVALID)) {
        throw err;
      }
      if (httpErrorStatus > 0) {
        throw new Error(`HTTP ${httpErrorStatus}`);
      }
      if (rangeInvalid) {
        throw new Error(`${ERR_STREAM_RANGE_INVALID}: Range 试探不合法`);
      }
      let decision: string | null = stopReason;
      if (decision === null || decision === 'continue') {
        try {
          decision = shouldStop();
        } catch (e2) {
          // shouldStop 自身异常不掩盖原始错误
        }
      }
      if (decision === 'pause') {
        throw new Error(`${ERR_STREAM_PAUSED}: 用户暂停`);
      }
      if (decision === 'cancel') {
        throw new Error(`${ERR_STREAM_CANCELED}: 用户取消`);
      }
      if (resumeFrom > 0 && responseCode === 206 && decided &&
        err.message.startsWith(ERR_SHORT_READ)) {
        throw err;
      }
      if (streamErrorMessage.length > 0) {
        throw new Error(streamErrorMessage);
      }
      throw HttpClient.normalizeError(e as Object);
    } finally {
      if (liveWatchdog >= 0) {
        clearInterval(liveWatchdog);
        liveWatchdog = -1;
      }
      queueAbandoned = true;
      HttpClient.activeStreams = Math.max(0, HttpClient.activeStreams - 1);
      if (!draining && queuedBytes > 0) {
        HttpClient.globalQueuedBytes -= queuedBytes;
        queuedBytes = 0;
        writeQueue = [];
        if (HttpClient.globalQueuedBytes < 0) {
          HttpClient.globalQueuedBytes = 0;
        }
      }
      try { request.off('headersReceive', headersHandler); } catch (e) { /* 忽略 */ }
      try { request.off('dataReceive', dataHandler); } catch (e) { /* 忽略 */ }
      try { request.off('dataReceiveProgress', progressHandler); } catch (e) { /* 忽略 */ }
      try { request.off('dataEnd', endHandler); } catch (e) { /* 忽略 */ }
      try { request.destroy(); } catch (e) { /* 忽略 */ }
      if (fd >= 0) {
        try { fs.closeSync(fd); } catch (e) { /* 忽略 */ }
      }
      if (options?.onRequestDone) {
        options.onRequestDone(request);
      }
    }
  }

  /**
   * Range 拉取指定字节区间，用于多线程分段下载。
   * r751 改流式（审查 912）：headersReceive 一到就严格校验 206 的
   * Content-Range（起点/终点/总大小全对），200/错误状态/区间不符
   * 立即 destroy，不把整包正文拉进内存才判定；累计字节超区间即中止。
   * 任何一个不满足都抛错（前缀见 ERR_* 常量），绝不把不确定的数据交给调用方写盘。
   * @param ifRange 续传校验用（ETag 或 Last-Modified），传空则不校验
   */
  static async fetchRange(url: string, from: number, to: number,
    extraHeaders?: Record<string, string>,
    onProgress?: (received: number, total: number) => void,
    ifRange?: string, expectedTotal: number = -1,
    hooks?: FetchRangeHooks): Promise<ArrayBuffer> {
    const expected: number = to - from + 1;
    if (expected <= 0) {
      throw new Error(`${ERR_SHORT_READ}: 分段区间非法 ${from}-${to}`);
    }
    const request: http.HttpRequest = http.createHttp();
    if (hooks && hooks.onRequestReady) { hooks.onRequestReady(request); }
    const t: Timeouts = HttpClient.timeouts();
    const chunks: Array<ArrayBuffer> = [];
    let received: number = 0;
    let terminalError: string = '';
    let redirectPending: boolean = false;
    let contentRange: string = '';
    let rangeValidated: boolean = false;
    // r813：服务端可回缩短的 206 子区间（PikPak CDN 实证只给约460KB），
    // 起点对齐、终点在请求区间内即接受实际字节，上层从 end+1 继续。
    let actualExpected: number = expected;

    const failTerminal = (message: string): void => {
      if (terminalError.length === 0) {
        terminalError = message;
      }
      try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
    };

    const errorFor200 = (): string => {
      // 200 = 服务器忽略了 Range，或者 If-Range 校验失败（远端文件已变）。
      // 带 If-Range 还回 200 说明文件变了，得整任务重下（REMOTE_CHANGED）；
      // 没带 If-Range 才是真的不支持 Range，降级单次整文件下载。
      if (ifRange && ifRange.length > 0) {
        return `${ERR_REMOTE_CHANGED}: 远端文件已变化（If-Range 校验失败，返回 HTTP 200）`;
      }
      return `${ERR_RANGE_UNSUPPORTED}: 服务器未按 Range 返回（HTTP 200）`;
    };

    // 返回空串=校验通过；否则是终局错误信息
    const validate206 = (rangeHeader: string): string => {
      const m: RegExpExecArray | null =
        /bytes\s+(\d+)-(\d+)\/(\d+|\*)/i.exec(rangeHeader);
      const start: number = m ? parseInt(m[1], 10) : -1;
      const end: number = m ? parseInt(m[2], 10) : -1;
      const rangeTotal: number = m && m[3] !== '*' ? parseInt(m[3], 10) : -1;
      if (start !== from || end < from || end > to || (rangeTotal >= 0 && end >= rangeTotal)) {
        return `${ERR_SHORT_READ}: 返回区间不符（期望 ${from}-${to}，` +
          `实际 ${start}-${end}/${rangeTotal}）`;
      }
      // 远端总大小和当初切分段时算的不一样 = 文件被换了，新旧内容拼一起就是坏文件
      if (rangeTotal >= 0 && expectedTotal >= 0 && rangeTotal !== expectedTotal) {
        return `${ERR_REMOTE_CHANGED}: 远端文件大小已变化（${expectedTotal} → ${rangeTotal}）`;
      }
      actualExpected = end - from + 1;
      return '';
    };

    const parseStatus = (text: string): number => {
      const m: RegExpExecArray | null =
        /^(?:HTTP\/[\d.]+\s+)?(\d{3})(?:\s|$)/i.exec(text.trim());
      return m ? parseInt(m[1], 10) : -1;
    };

    const headersHandler = (header: Object): void => {
      if (terminalError.length > 0) {
        return;
      }
      const raw: Record<string, Object> = header as Record<string, Object>;
      let statusLine: string = '';
      let pseudoStatus: string = '';
      let statusHeader: string = '';
      let httpKey: string = '';
      let rangeHeader: string = '';
      for (const key of Object.keys(raw)) {
        const lower: string = key.toLowerCase();
        if (lower === 'status-line') {
          statusLine = `${raw[key]}`;
        } else if (lower === ':status') {
          pseudoStatus = `${raw[key]}`;
        } else if (lower === 'status') {
          statusHeader = `${raw[key]}`;
        } else if (lower.startsWith('http/')) {
          httpKey = key;
        } else if (lower === 'content-range') {
          rangeHeader = `${raw[key]}`;
        }
      }
      let status: number = parseStatus(statusLine);
      if (status < 0) {
        status = parseStatus(pseudoStatus);
      }
      if (status < 0) {
        status = parseStatus(statusHeader);
      }
      if (status < 0 && httpKey.length > 0) {
        status = parseStatus(httpKey);
      }
      if (status === 301 || status === 302 || status === 303 ||
        status === 307 || status === 308) {
        redirectPending = true;
        chunks.length = 0;
        received = 0;
        return;
      }
      if (status >= 100 && status < 200) {
        return;
      }
      redirectPending = false;
      if (rangeHeader.length > 0) {
        contentRange = rangeHeader;
      }
      if (status === 206) {
        const problem: string = validate206(contentRange);
        if (problem.length > 0) {
          failTerminal(problem);
        } else {
          rangeValidated = true;
        }
      } else if (status === 200) {
        failTerminal(errorFor200());
      } else if (status >= 300) {
        failTerminal(`HTTP ${status}`);
      }
    };

    // 进度双通道单调上报：dataReceiveProgress 在部分机型/Range 响应下
    // 不触发（真机分段下载全程 0B 实证），dataReceive 收到字节即报；
    // 两通道都报累计值，取最大值保证单调，上层按增量计不会重复。
    let reported: number = 0;
    const reportProgress = (value: number): void => {
      if (!onProgress) {
        return;
      }
      const clamped: number = Math.max(0, Math.min(expected, value));
      if (clamped > reported) {
        reported = clamped;
        onProgress(reported, expected);
      }
    };

    const dataHandler = (chunk: ArrayBuffer): void => {
      if (terminalError.length > 0 || chunk.byteLength === 0) {
        return;
      }
      received += chunk.byteLength;
      if (received > actualExpected) {
        failTerminal(`${ERR_SHORT_READ}: 分段长度超区间（期望 ${actualExpected}，已收 ${received}）`);
        return;
      }
      chunks.push(chunk);
      reportProgress(received);
    };

    const progressHandler = (info: http.DataReceiveProgressInfo): void => {
      reportProgress(info.receiveSize);
    };

    try {
      request.on('headersReceive', headersHandler);
      request.on('dataReceive', dataHandler);
      request.on('dataReceiveProgress', progressHandler);
      const headers: Record<string, string> =
        HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders);
      headers['Range'] = `bytes=${from}-${to}`;
      // Range 分段必须 identity——服务器按压缩后的流算区间会把分段打乱
      headers['Accept-Encoding'] = 'identity';
      if (ifRange && ifRange.length > 0) {
        headers['If-Range'] = ifRange;
      }
      const code: number = await request.requestInStream(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: t.connect,
        readTimeout: t.read
      });
      if (terminalError.length > 0) {
        throw new Error(terminalError);
      }
      if (redirectPending) {
        throw new Error('HTTP 重定向未完成：最终响应头未到达');
      }
      if (code !== 206) {
        if (code === 200) {
          throw new Error(errorFor200());
        }
        throw new Error(`HTTP ${code}`);
      }
      if (!rangeValidated) {
        const problem: string = validate206(contentRange);
        if (problem.length > 0) {
          throw new Error(problem);
        }
      }
      if (received !== actualExpected || received <= 0) {
        throw new Error(`${ERR_SHORT_READ}: 分段长度不符（期望 ${actualExpected}，实际 ${received}）`);
      }
      const body: Uint8Array = new Uint8Array(received);
      let offset: number = 0;
      for (const chunk of chunks) {
        body.set(new Uint8Array(chunk), offset);
        offset += chunk.byteLength;
      }
      return body.buffer as ArrayBuffer;
    } catch (e) {
      if (terminalError.length > 0) {
        throw new Error(terminalError);
      }
      throw HttpClient.normalizeError(e as Object);
    } finally {
      try { request.off('headersReceive', headersHandler); } catch (e) { /* 忽略 */ }
      try { request.off('dataReceive', dataHandler); } catch (e) { /* 忽略 */ }
      try { request.off('dataReceiveProgress', progressHandler); } catch (e) { /* 忽略 */ }
      try { request.destroy(); } catch (e) { /* 忽略 */ }
      if (hooks && hooks.onRequestDone) { hooks.onRequestDone(request); }
    }
  }

  /**
   * HEAD 探测：总大小、是否支持 Range、内容类型、ETag。失败时改用 Range 0-0 探测。
   * r580：forGrab（抓取弹窗候选探测）走熔断口径——同 host 连续失败 2 次后
   * 熔断 5 分钟，本轮候选直接未知大小展示，不再逐条 HEAD+Range 双撞
   * （真机 phncdn 批量 Internal error/timeout 拖慢弹窗且刷屏）；探测超时
   * 收紧到 5 秒；失败日志按 host 汇总计数。任务建单探测不走熔断。
   */
  static async probe(url: string, extraHeaders?: Record<string, string>,
    forGrab: boolean = false): Promise<ProbeResult> {
    const host: string = hostOf(url);
    const coolRemain: number = HttpClient.rateLimitRemainingSec(url);
    if (coolRemain > 0) {
      const limited: ProbeResult = emptyProbe();
      limited.retryAfterSec = coolRemain;
      limited.statusCode = 429;
      logWarn(`探测跳过: ${host} 429 冷却中（剩 ${coolRemain} 秒），不重复探测`);
      return limited;
    }
    if (forGrab) {
      const circuitUntil: number = HttpClient.probeCircuitUntil.get(host) ?? 0;
      if (Date.now() < circuitUntil) {
        return emptyProbe();
      }
      if (circuitUntil > 0) {
        HttpClient.probeCircuitUntil.delete(host);
      }
    }
    const result: ProbeResult = await HttpClient.probeInner(url, extraHeaders, forGrab);
    if (forGrab) {
      // 探针成功判定：拿到真实大小，或是真正的媒体类型（video/* audio/*
      // m3u8/dash）才算成功；text/html 错误页既不算成功也不算失败
      // （页面本身能打开只是不是媒体），不清除也不累积失败连击。
      const contentType: string =
        result.contentType.split(';')[0].trim().toLowerCase();
      const isHtml: boolean = contentType === 'text/html' ||
        contentType === 'application/xhtml+xml';
      const probeOK: boolean = !isHtml &&
        (result.totalSize >= 0 || isMediaContentType(result.contentType));
      if (probeOK) {
        HttpClient.probeFailStreak.delete(host);
        HttpClient.probeCircuitUntil.delete(host);
        HttpClient.probeSuppressedLogs.delete(host);
      } else if (!isHtml) {
        const streak: number = (HttpClient.probeFailStreak.get(host) ?? 0) + 1;
        HttpClient.probeFailStreak.set(host, streak);
        if (streak >= 2) {
          HttpClient.probeCircuitUntil.set(host, Date.now() + 300000);
          HttpClient.probeFailStreak.delete(host);
          const suppressed: number = HttpClient.probeSuppressedLogs.get(host) ?? 0;
          HttpClient.probeSuppressedLogs.delete(host);
          logWarn(`抓取探测熔断: ${host} 连续失败，5 分钟内候选跳过探测` +
            (suppressed > 0 ? `（此前汇总 ${suppressed} 条失败日志）` : ''));
        }
        HttpClient.pruneProbeMaps();
      }
    }
    return result;
  }

  /** 熔断三张表封顶，防长跑抓取把 host 表撑爆 */
  private static pruneProbeMaps(): void {
    HttpClient.pruneMap(HttpClient.probeFailStreak);
    HttpClient.pruneMap(HttpClient.probeCircuitUntil);
    HttpClient.pruneMap(HttpClient.probeSuppressedLogs);
  }

  private static pruneMap(map: Map<string, number>): void {
    while (map.size > 256) {
      const keys: string[] = Array.from(map.keys());
      if (keys.length === 0) {
        break;
      }
      map.delete(keys[0]);
    }
  }

  private static async probeInner(url: string, extraHeaders?: Record<string, string>,
    forGrab: boolean = false): Promise<ProbeResult> {
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = HttpClient.timeouts();
    const timeout: number = forGrab ? Math.min(t.connect, 3000) : t.connect;
    try {
      const headers: Record<string, string> =
        HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders);
      // 探测一律 identity：声明大小与 Range 口径一致（审查 779 同源）
      headers['Accept-Encoding'] = 'identity';
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.HEAD,
        header: headers,
        connectTimeout: timeout,
        readTimeout: timeout
      });
      if (response.responseCode === 200 || response.responseCode === 206) {
        const respHeaders: Record<string, string> =
          response.header as Record<string, string>;
        const headResult: ProbeResult = HttpClient.probeResultFromHeaders(
          respHeaders, response.responseCode === 206, false,
          response.responseCode);
        if (headResult.totalSize >= 0) {
          return headResult;
        }
        // HEAD 没给大小再 Range 试探，合并两边信息（HEAD 的类型/ETag 优先）
        const rangeResult: ProbeResult =
          await HttpClient.probeByRange(url, extraHeaders, forGrab);
        if (rangeResult.totalSize < 0 && !rangeResult.acceptRanges) {
          return headResult;
        }
        headResult.totalSize = rangeResult.totalSize;
        headResult.acceptRanges = headResult.acceptRanges || rangeResult.acceptRanges;
        if (headResult.contentType.length === 0) {
          headResult.contentType = rangeResult.contentType;
        }
        if (headResult.contentDisposition.length === 0) {
          headResult.contentDisposition = rangeResult.contentDisposition;
        }
        if (headResult.etag.length === 0) {
          headResult.etag = rangeResult.etag;
        }
        if (headResult.lastModified.length === 0) {
          headResult.lastModified = rangeResult.lastModified;
        }
        return headResult;
      }
      if (response.responseCode === 429) {
        const respHeaders429: Record<string, string> =
          response.header as Record<string, string>;
        let ra: number = 0;
        for (const key of Object.keys(respHeaders429)) {
          if (key.toLowerCase() === 'retry-after') {
            ra = HttpClient.parseRetryAfterSec(`${respHeaders429[key]}`);
          }
        }
        const limited: ProbeResult = emptyProbe();
        limited.statusCode = 429;
        limited.retryAfterSec = HttpClient.noteRateLimited(url, ra);
        logWarn(`HEAD 探测返回 429，不再 Range 复探，冷却 ${limited.retryAfterSec} 秒: ${maskUrlPassword(url)}`);
        return limited;
      }
      if (!forGrab) {
        logWarn(`HEAD 探测返回 ${response.responseCode}，改用 Range 探测: ${maskUrlPassword(url)}`);
      }
      return await HttpClient.probeByRange(url, extraHeaders, forGrab);
    } catch (e) {
      if (forGrab) {
        HttpClient.noteProbeFailure(hostOf(url));
      } else {
        logWarn(`HEAD 探测失败，改用 Range 探测: ${maskUrlPassword(url).substring(0, 120)} | ${(e as Error).message}`);
      }
      return await HttpClient.probeByRange(url, extraHeaders, forGrab);
    } finally {
      request.destroy();
    }
  }

  /** r580：抓取探测失败日志汇总（每 host 只记计数，熔断时一行报出） */
  private static noteProbeFailure(host: string): void {
    HttpClient.probeSuppressedLogs.set(host,
      (HttpClient.probeSuppressedLogs.get(host) ?? 0) + 1);
    HttpClient.pruneProbeMaps();
  }

  /**
   * 用 Range bytes=0-0 探测（部分服务器不支持 HEAD）。
   * r751 改流式（审查 1019）：响应头一到就判定并 destroy，不等正文——
   * 服务器无视 Range 回 200 整包时也只收到头，不会把整文件拉下来；
   * 头迟迟不来但正文先到时 300ms 兜底结束。
   */
  private static async probeByRange(url: string, extraHeaders?: Record<string, string>,
    forGrab: boolean = false): Promise<ProbeResult> {
    const request: http.HttpRequest = createHttpSafe();
    const t: Timeouts = HttpClient.timeouts();
    const timeout: number = forGrab ? Math.min(t.connect, 3000) : t.connect;
    let respHeaders: Record<string, string> = {};
    let decided: boolean = false;
    let destroyed: boolean = false;
    let fallbackTimer: number = -1;
    let finishProbe: (code: number) => void = (_code: number): void => {
    };
    const destroyProbe = (): void => {
      if (destroyed) {
        return;
      }
      destroyed = true;
      try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
    };
    const headersHandler = (header: Object): void => {
      if (decided) {
        return;
      }
      try {
        respHeaders = header as Record<string, string>;
        let status: number = -1;
        const keys: string[] = Object.keys(respHeaders);
        for (let i: number = 0; i < keys.length; i++) {
          const key: string = keys[i];
          const lower: string = key.toLowerCase();
          const value: string = `${respHeaders[key]}`;
          if (lower === 'status-line' || lower === 'status') {
            const m: RegExpExecArray | null =
              /^(?:HTTP\/[\d.]+\s+)?(\d{3})(?:\s|$)/i.exec(value.trim());
            if (m) {
              status = parseInt(m[1], 10);
              break;
            }
          } else if (lower.startsWith('http/')) {
            const m: RegExpExecArray | null =
              /^HTTP\/[\d.]+\s+(\d{3})(?:\s|$)/i.exec(key);
            if (m) {
              status = parseInt(m[1], 10);
              break;
            }
          }
        }
        if (status >= 200 && status !== 301 && status !== 302 &&
          status !== 303 && status !== 307 && status !== 308) {
          finishProbe(status);
        }
      } catch (e) {
        finishProbe(-1);
      }
    };
    const dataHandler = (_chunk: ArrayBuffer): void => {
      if (decided || fallbackTimer !== -1) {
        return;
      }
      fallbackTimer = setTimeout((): void => {
        fallbackTimer = -1;
        finishProbe(-1);
      }, 300);
    };
    try {
      const headers: Record<string, string> =
        HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders);
      headers['Range'] = 'bytes=0-0';
      headers['Accept-Encoding'] = 'identity';
      const code: number = await new Promise<number>(
        (resolve: (code: number) => void, reject: (err: Object) => void): void => {
          finishProbe = (probeCode: number): void => {
            if (decided) {
              return;
            }
            decided = true;
            if (fallbackTimer !== -1) {
              clearTimeout(fallbackTimer);
              fallbackTimer = -1;
            }
            resolve(probeCode);
            destroyProbe();
          };
          request.on('headersReceive', headersHandler);
          request.on('dataReceive', dataHandler);
          request.requestInStream(url, {
            method: http.RequestMethod.GET,
            header: headers,
            expectDataType: http.HttpDataType.ARRAY_BUFFER,
            connectTimeout: timeout,
            readTimeout: timeout
          }).then((streamCode: number): void => {
            finishProbe(streamCode);
          }).catch((e: Object): void => {
            if (!decided) {
              decided = true;
              reject(e);
            }
          });
        });
      if (code !== 200 && code !== 206) {
        if (code === 429) {
          let ra: number = 0;
          for (const key of Object.keys(respHeaders)) {
            if (key.toLowerCase() === 'retry-after') {
              ra = HttpClient.parseRetryAfterSec(`${respHeaders[key]}`);
            }
          }
          const limited: ProbeResult = emptyProbe();
          limited.statusCode = 429;
          limited.retryAfterSec = HttpClient.noteRateLimited(url, ra);
          return limited;
        }
        if (forGrab) {
          HttpClient.noteProbeFailure(hostOf(url));
        }
        return emptyProbe();
      }
      return HttpClient.probeResultFromHeaders(respHeaders, code === 206, true, code);
    } catch (e) {
      if (forGrab) {
        HttpClient.noteProbeFailure(hostOf(url));
      } else {
        logWarn(`Range 探测失败: ${maskUrlPassword(url).substring(0, 120)} | ${(e as Error).message}`);
      }
      return emptyProbe();
    } finally {
      decided = true;
      if (fallbackTimer !== -1) {
        clearTimeout(fallbackTimer);
        fallbackTimer = -1;
      }
      try { request.off('headersReceive', headersHandler); } catch (e) { /* 忽略 */ }
      try { request.off('dataReceive', dataHandler); } catch (e) { /* 忽略 */ }
      destroyProbe();
    }
  }

  /**
   * 从响应头解析探测结果。
   * 审查 1063：Content-Length 与 Content-Range 分开记，206 时总大小
   * 取 Content-Range 的 total，不被头顺序覆盖；acceptRanges 只认
   * Accept-Ranges: bytes 或真实 206 的 bytes 0-0 区间。
   */
  private static probeResultFromHeaders(headers: Record<string, string>,
    rangeOk: boolean, fromRangeProbe: boolean, statusCode: number): ProbeResult {
    const result: ProbeResult = emptyProbe();
    // r786：此前从不赋值，statusCode 恒 -1，DASH 续传 probeOk 恒 false
    result.statusCode = statusCode;
    let contentLength: number = -1;
    let rangeTotal: number = -1;
    let rangeStart: number = -1;
    let rangeEnd: number = -1;
    let acceptRangesBytes: boolean = false;
    for (const key of Object.keys(headers)) {
      const lower: string = key.toLowerCase();
      const value: string = headers[key];
      if (lower === 'content-length') {
        const n: number = parseInt(value, 10);
        if (!isNaN(n)) {
          contentLength = n;
        }
      } else if (lower === 'content-range') {
        const m: RegExpExecArray | null =
          /bytes\s+(\d+)-(\d+)\/(\d+|\*)/i.exec(value);
        if (m) {
          rangeStart = parseInt(m[1], 10);
          rangeEnd = parseInt(m[2], 10);
          if (m[3] !== '*') {
            rangeTotal = parseInt(m[3], 10);
          }
        }
      } else if (lower === 'accept-ranges') {
        for (const part of value.toLowerCase().split(',')) {
          if (part.trim() === 'bytes') {
            acceptRangesBytes = true;
          }
        }
      } else if (lower === 'content-type') {
        result.contentType = value;
      } else if (lower === 'content-disposition') {
        result.contentDisposition = value;
      } else if (lower === 'etag') {
        result.etag = value;
      } else if (lower === 'last-modified') {
        result.lastModified = value;
      }
    }
    const rangeProbeOk: boolean = rangeOk && rangeStart === 0 && rangeEnd === 0;
    result.acceptRanges = fromRangeProbe
      ? rangeProbeOk : (acceptRangesBytes || rangeProbeOk);
    result.totalSize = rangeOk && rangeTotal >= 0 ? rangeTotal : contentLength;
    return result;
  }
}

/** 空探测结果 */
function emptyProbe(): ProbeResult {
  return {
    totalSize: -1,
    acceptRanges: false,
    contentType: '',
    contentDisposition: '',
    etag: '',
    lastModified: '',
    retryAfterSec: 0,
    statusCode: -1
  };
}

/** 创建 http 请求对象（单独包一层，便于以后统一加代理等能力） */
function createHttpSafe(): http.HttpRequest {
  return http.createHttp();
}
