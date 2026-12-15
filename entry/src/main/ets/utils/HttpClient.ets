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
import { BusinessError } from '@ohos.base';
import { SettingsStore } from '../services/SettingsStore';
import { SiteSettingsStore, SiteSettings } from '../services/SiteSettingsStore';
import { logInfo, logWarn } from './Logger';
import { originOf, hostOf, registrableDomain, maskUrlPassword, isMediaContentType } from './UrlUtils';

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

/** r584：streamToFile 附加选项（续传偏移 + 在途请求注册/注销回调，供暂停瞬间秒断） */
export interface StreamToFileOptions {
  resumeFrom: number;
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

  /** r580：抓取候选探测熔断（host → 连续失败数/熔断到期/已汇总日志数） */
  private static probeFailStreak: Map<string, number> = new Map<string, number>();
  private static probeCircuitUntil: Map<string, number> = new Map<string, number>();
  private static probeSuppressedLogs: Map<string, number> = new Map<string, number>();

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

  static buildDownloadHeaders(referer: string, cookies: string, additionalHeadersJson: string, targetUrl: string = ''): Record<string, string> {
    const headers: Record<string, string> = {};
    // r183 M-25：本站移除识别头开着时，不发 Referer/Origin（也不发 Cookie，避免身份识别）
    let stripIdentifying: boolean = false;
    let siteDnt: boolean = false;
    try {
      const siteUrl: string = targetUrl.length > 0 ? targetUrl : referer;
      const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(siteUrl);
      if (site) {
        stripIdentifying = site.removeIdentifyingHeaders === true;
        siteDnt = site.doNotTrack === true;
      }
    } catch (e) {
      // 忽略，按默认发
    }
    if (referer.length > 0 && !stripIdentifying) {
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
        for (const key of Object.keys(extra)) {
          const lower: string = key.toLowerCase();
          if (lower === 'range' || lower === 'accept-encoding' || lower === 'host' ||
            lower === 'content-length' || lower === 'connection' || lower === 'if-range') {
            continue;
          }
          headers[key] = extra[key];
        }
      } catch (e) {
        // 请求头 JSON 解析失败就忽略，只用 Referer/Cookie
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
      if (SettingsStore.getInstance().doNotTrack) {
        out['DNT'] = '1';
      }
    } catch (e) {
      // 忽略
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
  static downloadHeaders(referer: string, cookies: string, additionalHeadersJson: string, targetUrl: string = ''): Record<string, string> {
    return HttpClient.mergeHeaders(HttpClient.defaultHeaders,
      HttpClient.buildDownloadHeaders(referer, cookies, additionalHeadersJson, targetUrl));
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
   */
  static async fetchRaw(url: string, method: string, extraHeaders?: Record<string, string>,
    bodyText: string = ''): Promise<RawHttpResponse> {
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = HttpClient.timeouts();
    try {
      const upper: string = method.toUpperCase();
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
   * 用 requestInStream + on('dataReceive')：每收到一块 ArrayBuffer 立刻 fs.writeSync 落盘，
   * 内存占用恒定（只留一块数据，通常几十 KB），不随文件大小增长，10MB 以内有保障。
   *
   * 每块到达时：
   *  1. 先问 cb.shouldStop()——用户点暂停/取消后，下一块（毫秒级）就停流并抛对应错误；
   *  2. fs.writeSync 把这块写进 fd，累计 received；
   *  3. cb.onChunk() 通知上层刷盘 relationalStore 进度（暂停响应粒度=单块，不再是 4MB）。
   *
   * 严格 ArkTS：不用 any、不在运行时改对象结构；停止原因用显式的局部联合类型变量记录。
   *
   * @param url 目标地址
   * @param filePath 落盘路径（调用方保证在沙箱 cacheDir 临时文件）
   * @param extraHeaders 请求头（浏览器身份）
   * @param onChunk 每写一块后的回调（收累计字节数，供上层刷盘进度）
   * @param shouldStop 每块到达时问一次：是否暂停/取消（毫秒级响应）
   * @param override 超时覆盖
   */
  static async streamToFile(url: string, filePath: string,
    extraHeaders: Record<string, string>,
    onChunk: (chunkBytes: number, received: number, total: number) => void,
    shouldStop: () => StreamStopDecision,
    override?: Timeouts,
    options?: StreamToFileOptions): Promise<StreamResult> {
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = override ?? HttpClient.timeouts();
    const resumeFrom: number = options?.resumeFrom ?? 0;
    // r584：resumeFrom>0 时先不打开文件——等 headersReceive 判定 200/206 再决定
    // TRUNC 全量写还是 APPEND 追加写；判定前到达的数据块先缓冲（上限见下），
    // 绝不能把 200 全量响应体 append 到旧文件尾。resumeFrom=0 口径不变：立即 TRUNC 直写。
    let fd: number = -1;
    let decided: boolean = false;
    let appendMode: boolean = false;
    let pendingChunks: Array<ArrayBuffer> = [];
    let pendingBytes: number = 0;
    // Phase 2：预决策缓冲封顶 4MB，给在途单块留余量，流式路径内存恒定 <10MB
    const PENDING_CAP: number = 4 * 1024 * 1024;
    let stopReason: 'pause' | 'cancel' | null = null;
    let received: number = 0;
    let total: number = -1;
    let responseCode: number = -1;
    let streamErrorMessage: string = '';
    let rangeInvalid: boolean = false;

    const openForWrite = (append: boolean): void => {
      const mode: number = append
        ? (fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND)
        : (fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fd = fs.openSync(filePath, mode).fd;
      appendMode = append;
      decided = true;
      if (append) {
        received = resumeFrom;
      }
      // 判定前缓冲的块按序落盘
      for (const buf of pendingChunks) {
        if (buf.byteLength > 0) {
          fs.writeSync(fd, buf);
          received += buf.byteLength;
          onChunk(buf.byteLength, received, total);
        }
      }
      pendingChunks = [];
      pendingBytes = 0;
    };

    const dataHandler = (chunk: ArrayBuffer): void => {
      if (stopReason !== null || rangeInvalid) {
        return;
      }
      const decision: StreamStopDecision = shouldStop();
      if (decision !== 'continue') {
        stopReason = decision;
        try { request.destroy(); } catch (e) { /* 已断开则忽略 */ }
        return;
      }
      try {
        if (chunk.byteLength === 0) {
          return;
        }
        if (!decided) {
          pendingChunks.push(chunk);
          pendingBytes += chunk.byteLength;
          if (pendingBytes > PENDING_CAP) {
            // 响应头迟迟不来还一直来数据：不敢猜 200/206，判 Range 试探无效，
            // 上层回退全量重下（安全优先于省流量）。
            rangeInvalid = true;
            logWarn(`Range 试探: 响应头未到已缓冲 ${pendingBytes} 字节，回退全量重下`);
            try { request.destroy(); } catch (e) { /* 忽略 */ }
          }
          return;
        }
        fs.writeSync(fd, chunk);
        received += chunk.byteLength;
        onChunk(chunk.byteLength, received, total);
      } catch (e) {
        streamErrorMessage = e instanceof Error ? e.message : `${e}`;
        try { request.destroy(); } catch (e2) { /* 忽略 */ }
      }
    };
    const progressHandler = (info: http.DataReceiveProgressInfo): void => {
      if (info.totalSize > 0) {
        // 206 追加时 totalSize 是剩余长度，补上已下偏移才是全长
        const full: number = appendMode ? resumeFrom + info.totalSize : info.totalSize;
        if (full > total) {
          total = full;
        }
      }
    };
    const endHandler = (): void => {
      // 数据全部到达；真正的完成判定在 await requestInStream resolve 后做
    };
    const headersHandler = (header: Object): void => {
      if (decided || resumeFrom <= 0) {
        return;
      }
      const headers: Record<string, string> = header as Record<string, string>;
      let statusLine: string = '';
      let contentRange: string = '';
      for (const key of Object.keys(headers)) {
        const lk: string = key.toLowerCase();
        if (lk === 'status-line') {
          statusLine = `${headers[key]}`;
        } else if (lk === 'content-range') {
          contentRange = `${headers[key]}`;
        }
      }
      const statusMatch: RegExpExecArray | null = /(\d{3})/.exec(statusLine);
      const status: number = statusMatch ? parseInt(statusMatch[1], 10) : -1;
      try {
        if (status === 206 || contentRange.length > 0) {
          const m: RegExpExecArray | null = /bytes\s+(\d+)-(\d+)\/(\d+|\*)/.exec(contentRange);
          const start: number = m ? parseInt(m[1], 10) : -1;
          if (start === resumeFrom) {
            if (m && m[3] !== '*') {
              total = parseInt(m[3], 10);
            }
            logInfo(`Range 试探: 206 合法，从 ${resumeFrom} 字节追加续传`);
            openForWrite(true);
          } else {
            rangeInvalid = true;
            logWarn(`Range 试探: 206 但 Content-Range 起点不符（期望 ${resumeFrom}，头=${contentRange}），回退全量重下`);
            try { request.destroy(); } catch (e) { /* 忽略 */ }
          }
        } else if (status === 200) {
          logInfo(`Range 试探: 服务器回 200 不支持续传，清空临时文件从 0 重下`);
          openForWrite(false);
        } else if (status === 416) {
          rangeInvalid = true;
          logWarn(`Range 试探: 416（偏移 ${resumeFrom} 不可满足），回退全量重下`);
          try { request.destroy(); } catch (e) { /* 忽略 */ }
        }
        // status 读不到（-1）时不判定：继续缓冲，等 requestInStream 的状态码
        // 在收尾处兜底（见下方 decided 兜底），缓冲上限防内存堆积。
      } catch (e) {
        streamErrorMessage = e instanceof Error ? e.message : `${e}`;
        try { request.destroy(); } catch (e2) { /* 忽略 */ }
      }
    };

    try {
      if (resumeFrom <= 0) {
        openForWrite(false);
      }
      // r584：启动前注册在途请求，暂停/取消可当场 off+destroy 秒断，不等下一块
      if (options?.onRequestReady) {
        options.onRequestReady(request);
      }
      request.on('headersReceive', headersHandler);
      request.on('dataReceive', dataHandler);
      request.on('dataReceiveProgress', progressHandler);
      request.on('dataEnd', endHandler);
      const headers: Record<string, string> = HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders);
      if (resumeFrom > 0) {
        headers['Range'] = `bytes=${resumeFrom}-`;
        headers['Accept-Encoding'] = 'identity';
      }
      responseCode = await request.requestInStream(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: t.connect,
        readTimeout: t.read
      });
      if (rangeInvalid) {
        throw new Error(`${ERR_STREAM_RANGE_INVALID}: Range 试探不合法`);
      }
      if (responseCode !== 200 && responseCode !== 206) {
        throw new Error(`HTTP ${responseCode}`);
      }
      if (!decided) {
        // headersReceive 没给出可判定状态（无 Status-Line 等）：用最终状态码兜底。
        // 206 但没校验过 Content-Range 起点，不敢 append，回退全量；200 直接 TRUNC 写缓冲。
        if (responseCode === 206) {
          throw new Error(`${ERR_STREAM_RANGE_INVALID}: 206 但响应头无法校验区间`);
        }
        openForWrite(false);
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
      return { written: received, total: total, responseCode: responseCode };
    } catch (e) {
      const err: Error = e instanceof Error ? e : new Error(`${e}`);
      if (err.message.startsWith(ERR_STREAM_PAUSED) || err.message.startsWith(ERR_STREAM_CANCELED) ||
        err.message.startsWith(ERR_STREAM_RANGE_INVALID)) {
        throw err;
      }
      if (rangeInvalid) {
        throw new Error(`${ERR_STREAM_RANGE_INVALID}: Range 试探不合法`);
      }
      // r583/r584：destroy()（含暂停瞬间外部秒断）后 requestInStream 多以通用异常
      // reject，只要停止原因已置位、或此刻 shouldStop 仍要求停，就归类为暂停/取消，
      // 绝不能包成网络错误触发上层自动重试。
      let decision: StreamStopDecision = stopReason ?? 'continue';
      if (decision === 'continue') {
        try { decision = shouldStop(); } catch (e2) { /* 问不到就按原错误走 */ }
      }
      if (decision === 'pause') {
        throw new Error(`${ERR_STREAM_PAUSED}: 用户暂停`);
      }
      if (decision === 'cancel') {
        throw new Error(`${ERR_STREAM_CANCELED}: 用户取消`);
      }
      throw HttpClient.normalizeError(e as Object);
    } finally {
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
   * 严格校验：必须是 206、Content-Range 起点必须等于 from、返回字节数必须等于区间长度。
   * 任何一个不满足都抛错（前缀见 ERR_* 常量），绝不把不确定的数据交给调用方写盘。
   * @param ifRange 续传校验用（ETag 或 Last-Modified），传空则不校验
   */
  static async fetchRange(url: string, from: number, to: number,
    extraHeaders?: Record<string, string>,
    onProgress?: (received: number, total: number) => void,
    ifRange?: string, expectedTotal: number = -1): Promise<ArrayBuffer> {
    const expected: number = to - from + 1;
    if (expected <= 0) {
      throw new Error(`${ERR_SHORT_READ}: 分段区间非法 ${from}-${to}`);
    }
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = HttpClient.timeouts();
    const progressHandler = (info: http.DataReceiveProgressInfo): void => {
      if (onProgress) {
        onProgress(info.receiveSize, info.totalSize);
      }
    };
    try {
      request.on('dataReceiveProgress', progressHandler);
      const headers: Record<string, string> = HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders);
      headers['Range'] = `bytes=${from}-${to}`;
      // r224：Range 分段必须 identity——服务器按压缩后的流算区间会把分段打乱，
      // 只能强制不压缩（这是 identity 唯一合法的用途；不带 Range 的请求已改成浏览器同款）。
      headers['Accept-Encoding'] = 'identity';
      if (ifRange && ifRange.length > 0) {
        headers['If-Range'] = ifRange;
      }
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: t.connect,
        readTimeout: t.read
      });
      // 200 = 服务器忽略了 Range，或者 If-Range 校验失败（远端文件已变）把整份返回了。
      // 这两种要分开报：带 If-Range 还回 200 说明文件变了，得整任务重下（REMOTE_CHANGED）；
      // 没带 If-Range 才是真的不支持 Range，降级单次整文件下载。
      if (response.responseCode !== 206) {
        if (response.responseCode === 200) {
          if (ifRange && ifRange.length > 0) {
            throw new Error(`${ERR_REMOTE_CHANGED}: 远端文件已变化（If-Range 校验失败，返回 HTTP 200）`);
          }
          throw new Error(`${ERR_RANGE_UNSUPPORTED}: 服务器未按 Range 返回（HTTP 200）`);
        }
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const respHeaders: Record<string, string> = response.header as Record<string, string>;
      let contentRangeStart: number = -1;
      let contentRangeTotal: number = -1;
      for (const key of Object.keys(respHeaders)) {
        if (key.toLowerCase() === 'content-range') {
          const m: RegExpExecArray | null = /bytes\s+(\d+)-(\d+)\/(\d+|\*)/.exec(respHeaders[key]);
          if (m) {
            contentRangeStart = parseInt(m[1], 10);
            contentRangeTotal = m[3] === '*' ? -1 : parseInt(m[3], 10);
          }
        }
      }
      if (contentRangeStart >= 0 && contentRangeStart !== from) {
        throw new Error(`${ERR_SHORT_READ}: 返回区间起点不符（期望 ${from}，实际 ${contentRangeStart}）`);
      }
      const buffer: ArrayBuffer = response.result as ArrayBuffer;
      if (buffer.byteLength !== expected) {
        // 长度不符只可能是短读（长读说明服务器没照 Range 给）；都不许写盘
        throw new Error(`${ERR_SHORT_READ}: 分段长度不符（期望 ${expected}，实际 ${buffer.byteLength}）`);
      }
      // 远端总大小和当初切分段时算的不一样 = 文件被换了，新旧内容拼一起就是坏文件
      if (contentRangeTotal >= 0 && expectedTotal > 0 && contentRangeTotal !== expectedTotal) {
        throw new Error(
          `${ERR_REMOTE_CHANGED}: 远端文件大小已变化（${expectedTotal} → ${contentRangeTotal}）`);
      }
      return buffer;
    } catch (e) {
      throw HttpClient.normalizeError(e as Object);
    } finally {
      request.off('dataReceiveProgress', progressHandler);
      request.destroy();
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
    if (forGrab && Date.now() < (HttpClient.probeCircuitUntil.get(host) ?? 0)) {
      return emptyProbe();
    }
    const result: ProbeResult = await HttpClient.probeInner(url, extraHeaders, forGrab);
    if (forGrab) {
      // r701 速度包：探针成功判定修正——旧逻辑只要 contentType 非空就算成功，
      // 而 4xx/5xx 错误页也带 Content-Type（text/html），会把失败的探测算成成功、
      // 清掉失败连击、熔断永不触发。新判据：拿到真实大小，或是真正的媒体类型
      // （video/* audio/* m3u8/dash）——text/html 错误页不再算成功。
      const probeOK: boolean = result.totalSize >= 0 || isMediaContentType(result.contentType);
      if (probeOK) {
        HttpClient.probeFailStreak.delete(host);
      } else {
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
      }
    }
    return result;
  }

  private static async probeInner(url: string, extraHeaders?: Record<string, string>,
    forGrab: boolean = false): Promise<ProbeResult> {
    const request: http.HttpRequest = http.createHttp();
    const t: Timeouts = HttpClient.timeouts();
    const timeout: number = forGrab ? Math.min(t.connect, 5000) : t.connect;
    try {
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.HEAD,
        header: HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders),
        connectTimeout: timeout,
        readTimeout: timeout
      });
      if (response.responseCode === 200 || response.responseCode === 206) {
        const headers: Record<string, string> = response.header as Record<string, string>;
        return HttpClient.probeResultFromHeaders(headers, response.responseCode === 206);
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
  }

  /** 用 Range bytes=0-0 探测（部分服务器不支持 HEAD） */
  private static async probeByRange(url: string, extraHeaders?: Record<string, string>,
    forGrab: boolean = false): Promise<ProbeResult> {
    const request: http.HttpRequest = createHttpSafe();
    const t: Timeouts = HttpClient.timeouts();
    const timeout: number = forGrab ? Math.min(t.connect, 5000) : t.connect;
    try {
      const headers: Record<string, string> = HttpClient.mergeHeaders(HttpClient.defaultHeaders, extraHeaders);
      headers['Range'] = 'bytes=0-0';
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: timeout,
        readTimeout: timeout
      });
      // r701 速度包：探针成功判定修正——Range 探测拿到 4xx/5xx（限流/风控/错误页）
      // 时，错误页同样带 Content-Type，旧逻辑据此当成“探测成功”，导致熔断永不触发、
      // 每个坏候选都白探一轮。只有 200/206 才算探测成功并解析响应头。
      if (response.responseCode !== 200 && response.responseCode !== 206) {
        if (forGrab) {
          HttpClient.noteProbeFailure(hostOf(url));
        }
        return emptyProbe();
      }
      const respHeaders: Record<string, string> = response.header as Record<string, string>;
      const result: ProbeResult = HttpClient.probeResultFromHeaders(respHeaders, response.responseCode === 206);
      if (response.responseCode === 206) {
        result.acceptRanges = true;
      }
      return result;
    } catch (e) {
      if (forGrab) {
        HttpClient.noteProbeFailure(hostOf(url));
      } else {
        logWarn(`Range 探测失败: ${maskUrlPassword(url).substring(0, 120)} | ${(e as Error).message}`);
      }
      return emptyProbe();
    } finally {
      request.destroy();
    }
  }

  /** 从响应头解析探测结果 */
  private static probeResultFromHeaders(headers: Record<string, string>, rangeOk: boolean): ProbeResult {
    const result: ProbeResult = emptyProbe();
    result.acceptRanges = rangeOk;
    for (const key of Object.keys(headers)) {
      const lower: string = key.toLowerCase();
      const value: string = headers[key];
      if (lower === 'content-length') {
        const n: number = parseInt(value, 10);
        if (!isNaN(n)) {
          result.totalSize = n;
        }
      } else if (lower === 'content-range') {
        // Content-Range: bytes 0-0/12345
        const slash: number = value.lastIndexOf('/');
        if (slash >= 0) {
          const n: number = parseInt(value.substring(slash + 1), 10);
          if (!isNaN(n)) {
            result.totalSize = n;
          }
        }
        result.acceptRanges = true;
      } else if (lower === 'accept-ranges') {
        result.acceptRanges = value.toLowerCase() !== 'none';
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
    lastModified: ''
  };
}

/** 创建 http 请求对象（单独包一层，便于以后统一加代理等能力） */
function createHttpSafe(): http.HttpRequest {
  return http.createHttp();
}
