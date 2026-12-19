/**
 * WebView 拉流器：用页面 WebView 的 fetch 拉二进制/文本。
 *
 * 背景：原生 @ohos.net.http 的 TLS 握手指纹和浏览器不一样，严的 CDN（如 MissAV 的
 * 正片 CDN）按指纹认出不是浏览器就直接 403，头和 Cookie 再怎么对齐都没用（r69/r75/r76
 * 三轮都证实了）。浏览器本身能播，说明 WebView 的 fetch 能拿到数据——所以原生拿到
 * HTTP 403 时，改走 WebView 的 fetch 兜底。
 *
 * 做法：ArkTS 经 WebController.runJavaScript 调页面里的
 * window.__onedmWebFetch(id, token, url, headersJson)（由 SNIFF_SCRIPT
 * 注入，用页面原生的 fetch + credentials:include）；JS 把响应体流式读出
 * 转 base64，按约 43KB 一截经 JSInterface.onWebFetchChunk(id, token, b64,
 * isLast) 推回来；这里按 id+token 对账拼起来解码成 ArrayBuffer。一次
 * 请求 90 秒超时，超时/超限/控制器更换时经 AbortController 注册表终止
 * 页面侧 fetch。累计上限 128MB，解码长度与累计字节数严格对账。
 *
 * 注意：WebController 由 BrowserLite 在 onControllerAttached 里挂进来；页面不在时
 * hasWebController() 为 false，调用方直接走原错误，不会因此多失败一次。
 */
import webview from '@ohos.web.webview';
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';
import { isWebViewUnavailableError, makeWebViewUnavailableError } from '../utils/HttpClient';
import { SniffHost } from './SniffHost';

/**
 * r519：宿主页专用的拉流函数定义。浏览器页的 window.__onedmWebFetch 来自
 * BrowserLite 注入的 SNIFF_SCRIPT（宿主页没有那套注入），这里给宿主页单独
 * 备一份同口径定义：原生 fetch、credentials 用 same-origin、带头拉失败时
 * 只保留 Range/If-Range 裸拉一次、响应体流式分块回传（累计 128MB 上限，
 * 无流式读取时 arrayBuffer 回落限 8MB）、AbortController 注册表供原生
 * 超时终止——与 SNIFF_SCRIPT 里的原版逐项一致，只是宿主页没有被包装
 * 过的 fetch，window.fetch 即原生。宿主 Web 组件注册了同名 JSInterface
 * 桥（components/SniffHostWeb.ets），回调仍进本类的 onWebFetchChunk。
 */
const HOST_FETCH_SCRIPT: string = `
(function () {
  if (typeof window.__onedmWebFetch === 'function') return;
  // 593修复第9批：分片和错误回调原样透传请求令牌，由 WebViewFetcher 统一校验。
  window.__onedmWebFetch = function (id, token, url, headersJson) {
    var headers = {};
    try { headers = JSON.parse(headersJson); } catch (e) {}
    var doFetch = window.__onedmOrigFetch || window.fetch;
    /* B-M280：AbortController 注册表（重复注入不重置），原生超时/清理时按 id 终止。 */
    if (!window.__onedmFetchAborts) { window.__onedmFetchAborts = {}; }
    var abortCtrl = null;
    try { abortCtrl = new AbortController(); } catch (e) {}
    if (abortCtrl) { window.__onedmFetchAborts[id] = abortCtrl; }
    function tryFetch(hdrs) {
      var opts = { headers: hdrs, credentials: 'same-origin' };
      if (abortCtrl) { opts.signal = abortCtrl.signal; }
      return doFetch(url, opts);
    }
    /* B-M275：裸重试只保留 Range/If-Range，保字节区间语义，其余头丢弃绕 CORS 预检。 */
    function rangeOnlyHeaders() {
      var kept = {};
      for (var k in headers) {
        var lk = String(k).toLowerCase();
        if (lk === 'range' || lk === 'if-range') { kept[k] = headers[k]; }
      }
      return kept;
    }
    /* 593修复第3批C：与浏览器页 __onedmWebFetch 同口径——流式读响应体
       分块回传 + 累计 128MB 上限（旧口径 arrayBuffer 整文件入内存，大文件
       可耗尽渲染进程）；getReader 不可用才回落 arrayBuffer 且限 8MB
       （Content-Length 预检 + 实际长度复核）。桥接发送抛错不再吞掉：
       中间分片丢失后末片触发成功结算会返回缺块数据，必须整单报错。 */
    var MAX_WEBFETCH_BYTES = 134217728;
    function sendBytes(bytes, isLast) {
      var CHUNK = 32768;
      if (bytes.length === 0) {
        if (isLast) { JSInterface.onWebFetchChunk(id, token, '', true); }
        return;
      }
      for (var i = 0; i < bytes.length; i += CHUNK) {
        var end = Math.min(i + CHUNK, bytes.length);
        var slice = bytes.subarray(i, end);
        var binary = '';
        var APPLY = 0x8000;
        for (var k = 0; k < slice.length; k += APPLY) {
          binary += String.fromCharCode.apply(null, slice.subarray(k, Math.min(k + APPLY, slice.length)));
        }
        JSInterface.onWebFetchChunk(id, token, btoa(binary), isLast && end >= bytes.length);
      }
    }
    tryFetch(headers)
      .catch(function (e) {
        /* B-M275/M280：已 abort 不得重试（否则终止反而启动第二次请求）。 */
        if (abortCtrl && abortCtrl.signal.aborted) { throw e; }
        return tryFetch(rangeOnlyHeaders());
      })
      .then(function (r) {
        if (!r.ok) { throw new Error('HTTP ' + r.status); }
        /* B-M276：严格解析 Content-Length，未知/非法一律 -1（与浏览器版同口径）。 */
        var declared = -1;
        try {
          var cl = r.headers && r.headers.get ? r.headers.get('content-length') : null;
          if (typeof cl === 'string') {
            cl = cl.trim();
            if (/^[0-9]+$/.test(cl)) {
              var parsedLength = Number(cl);
              if (Number.isSafeInteger(parsedLength) && parsedLength >= 0) {
                declared = parsedLength;
              }
            }
          }
        } catch (e) { declared = -1; }
        if (declared > MAX_WEBFETCH_BYTES) {
          throw new Error('WEBFETCH_SIZE_LIMIT: ' + declared);
        }
        /* B-M276：无流式读取时声明长度未知或超 8MB，读正文前先拒绝，
           不得 arrayBuffer 整读入内存后再查上限。 */
        var canStream = !!(r.body && typeof r.body.getReader === 'function');
        if (!canStream && (declared < 0 || declared > 8388608)) {
          throw new Error('WEBFETCH_STREAM_UNSUPPORTED: ' + declared);
        }
        if (canStream) {
          var reader = r.body.getReader();
          var total = 0;
          var pump = function () {
            return reader.read().then(function (res) {
              if (res.done) {
                JSInterface.onWebFetchChunk(id, token, '', true);
                return;
              }
              var value = res.value;
              total += value.byteLength;
              if (total > MAX_WEBFETCH_BYTES) {
                try { reader.cancel(); } catch (e) {}
                throw new Error('WEBFETCH_SIZE_LIMIT: ' + total);
              }
              try {
                sendBytes(new Uint8Array(value.buffer, value.byteOffset, value.byteLength), false);
              } catch (e) {
                try { reader.cancel(); } catch (e2) {}
                throw e;
              }
              return pump();
            });
          };
          return pump();
        }
        if (declared > 8388608) {
          throw new Error('WEBFETCH_STREAM_UNSUPPORTED: ' + declared);
        }
        return r.arrayBuffer().then(function (buf) {
          if (buf.byteLength > 8388608) {
            throw new Error('WEBFETCH_STREAM_UNSUPPORTED: ' + buf.byteLength);
          }
          sendBytes(new Uint8Array(buf), true);
        });
      })
      .catch(function (e) {
        try { JSInterface.onWebFetchError(id, token, (e && e.message) ? e.message : String(e)); } catch (e2) {}
      })
      .then(function () {
        /* B-M280：结算后删 abort 注册，防注册表累积。 */
        try { delete window.__onedmFetchAborts[id]; } catch (e) {}
      });
  };
})();`;

interface PendingFetch {
  resolve: (buf: ArrayBuffer) => void;
  reject: (err: Error) => void;
  /** 请求令牌：JS 桥回调原样透传，校验不过的回调一律忽略 */
  token: string;
  chunks: string[];
  timer: number;
  received: number;
  onProgress?: (received: number) => void;
  /** 发起请求的控制器：超时终止/控制器更换清理时认它 */
  controller: webview.WebviewController;
}

export class WebViewFetcher {
  private static webController: webview.WebviewController | null = null;
  private static nextId: number = 1;
  private static pending: Map<number, PendingFetch> = new Map<number, PendingFetch>();
  private static readonly TIMEOUT_MS: number = 90000;
  /** 单次拉取累计字节上限（128MB，与页面侧脚本同口径） */
  private static readonly MAX_FETCH_BYTES: number = 134217728;

  /**
   * 登记浏览器页控制器。旧控制器被换掉/卸下时，它名下挂起的拉取
   * 立即终止并按前后台口径拒绝，不等 90 秒超时（宿主控制器的拉取
   * 不受影响，按 PendingFetch.controller 区分）。
   */
  static setWebController(c: webview.WebviewController | null): void {
    const old: webview.WebviewController | null = WebViewFetcher.webController;
    WebViewFetcher.webController = c;
    if (old !== null && c !== old) {
      const staleIds: number[] = [];
      WebViewFetcher.pending.forEach((p: PendingFetch, id: number) => {
        if (p.controller === old) {
          staleIds.push(id);
        }
      });
      for (const id of staleIds) {
        const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
        if (p !== undefined && p.controller === old) {
          WebViewFetcher.pending.delete(id);
          clearTimeout(p.timer);
          p.chunks = [];
          WebViewFetcher.abortPageFetch(old, id);
          p.reject(makeWebViewUnavailableError(WebViewFetcher.appForeground));
        }
      }
    }
  }

  /** 终止页面侧某次拉取（AbortController 注册表），尽力而为不抛错。 */
  private static abortPageFetch(c: webview.WebviewController, id: number): void {
    try {
      c.runJavaScript('(function(){try{var r=window.__onedmFetchAborts;' +
        `if(r&&r[${id}]){r[${id}].abort();delete r[${id}];}}catch(e){}})()`)
        .catch((): string => '');
    } catch (e) {
      // 控制器已分离时页面侧 fetch 随页面销毁，无需再终止
    }
  }

  static hasWebController(): boolean {
    return WebViewFetcher.webController !== null;
  }

  // ---- r515：回前台续传竞态的等待机制 ----
  // 现象（2026-12-05 10:36 真机日志）：EntryAbility.onForeground 一响，
  // DownloadEngine 立刻续传被暂停的任务，但 BrowserLite 的 Web 组件重新挂载
  // （onControllerAttached）滞后于它——浏览器上下文链整批瞬间以
  // WEBVIEW_UNAVAILABLE 失败、任务随即又被暂停。控制器引用非空 ≠ 可用：
  // 分离期间 runJavaScript 抛 Init error（见 fetchArrayBuffer 的 r231 注）。
  // 解法：通道入口先 probeAttached 探活；前台但未就绪时有界等待（500ms 一探），
  // 等到再开拉。真后台（appForeground=false）不等待、立即按原口径失败暂停。
  // 593 审查修复：每个调用独立计算截止时间（waitUntilReady 不再共享
  // 首个等待 Promise），只共享单次探活结果（probeInFlight）；探活与
  // 轮询都受剩余时间限制且切后台立即唤醒放弃（foregroundWaiters）；
  // 给出过超时备忘的预算内调用在备忘窗口内直接返回，不重复等满。
  /** 应用是否在前台（EntryAbility 的 onForeground/onBackground 喂进来；进程启动默认前台）。 */
  private static appForeground: boolean = true;
  /** 最近一次“等满上限仍未就绪”的时刻：给整批分片的逐片入口做备忘，别逐片重复等满。 */
  private static lastWaitGaveUpAt: number = 0;
  /** 上次等满的预算：备忘只挡预算不大于它的调用，大预算仍真等。 */
  private static lastWaitGaveUpBudget: number = 0;
  /** 前后台切换代次：等待跨代次结束时不写备忘（新一轮前台重新评估）。 */
  private static foregroundEpoch: number = 0;
  /** 正在进行的单次探活（并发入口共享结果，不共享各自截止时间）。 */
  private static probeInFlight: Promise<boolean> | null = null;
  private static probeController: webview.WebviewController | null = null;
  /** 切后台时唤醒的等待者（探活限时/轮询间隔），立即放弃等待。 */
  private static foregroundWaiters: Set<() => void> = new Set<() => void>();
  private static readonly WAIT_POLL_MS: number = 500;
  private static readonly WAIT_GIVEUP_MEMO_MS: number = 20000;
  private static readonly PROBE_TIMEOUT_MS: number = 1500;

  static setAppForeground(f: boolean): void {
    if (f !== WebViewFetcher.appForeground) {
      WebViewFetcher.foregroundEpoch++;
      WebViewFetcher.lastWaitGaveUpAt = 0;
      WebViewFetcher.lastWaitGaveUpBudget = 0;
    }
    WebViewFetcher.appForeground = f;
    if (!f) {
      WebViewFetcher.probeInFlight = null;
      WebViewFetcher.probeController = null;
      WebViewFetcher.foregroundWaiters.forEach((wake: () => void) => {
        wake();
      });
      WebViewFetcher.foregroundWaiters.clear();
    }
  }

  static isAppForeground(): boolean {
    return WebViewFetcher.appForeground;
  }

  // ---- r523：浏览器页「在不在」的同步信号 ----
  // probeAttached 是异步探针且判读宽松（非「不可用类」错误一律算在场），
  // 页面刚被弹出的瞬间组件销毁还没落定，探针会回阳性——r522 真机：任务
  // 启动后 1 秒内回首页，清单独链分流误判浏览器页还在，掉进已销毁的
  // 浏览器页白等 30 秒。导航栈状态是同步事实：MainTabs 的
  // BrowserDestination 在目标页 onShown 时置 true、onHidden /
  // aboutToDisappear 时置 false，fetchPlaylistText 的场景分流先看它、
  // 再看探针。默认 false：从没打开过浏览器就是不在（走宿主链正是对的）。
  private static browserPagePresent: boolean = false;

  static setBrowserPagePresent(f: boolean): void {
    WebViewFetcher.browserPagePresent = f;
  }

  static isBrowserPagePresent(): boolean {
    return WebViewFetcher.browserPagePresent;
  }

  private static sleepMs(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  /** 单次探活本体：runJavaScript('0')，1500ms 竞速超时算未就绪；
   * 分离类错误算未就绪，其余响应说明控制器已经能干活。 */
  private static async runAttachedProbe(
    c: webview.WebviewController): Promise<boolean> {
    let probe: Promise<boolean>;
    try {
      probe = c.runJavaScript('0').then(
        (): boolean => true,
        (e: Error): boolean => !isWebViewUnavailableError(e.message ?? ''));
    } catch (e) {
      return !isWebViewUnavailableError((e as Error).message ?? '');
    }
    let timerId: number = -1;
    const timeout: Promise<boolean> = new Promise<boolean>(
      (resolve: (v: boolean) => void) => {
        timerId = setTimeout(() => resolve(false),
          WebViewFetcher.PROBE_TIMEOUT_MS);
      });
    try {
      return await Promise.race([probe, timeout]);
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
    }
  }

  /**
   * 探针：控制器在、且还关联着 Web 组件才算就绪。应用在后台直接
   * false；并发调用共享同一次探活（同控制器），探活结束后复核
   * 前台状态与控制器身份，期间切后台/换控制器一律不算就绪。
   */
  static async probeAttached(): Promise<boolean> {
    if (!WebViewFetcher.appForeground) {
      return false;
    }
    const c: webview.WebviewController | null = WebViewFetcher.webController;
    if (!c) {
      return false;
    }
    let probe: Promise<boolean> | null = WebViewFetcher.probeInFlight;
    if (probe === null || WebViewFetcher.probeController !== c) {
      probe = WebViewFetcher.runAttachedProbe(c);
      WebViewFetcher.probeInFlight = probe;
      WebViewFetcher.probeController = c;
    }
    try {
      const ok: boolean = await probe;
      return ok && WebViewFetcher.appForeground &&
        WebViewFetcher.webController === c;
    } finally {
      if (WebViewFetcher.probeInFlight === probe) {
        WebViewFetcher.probeInFlight = null;
        WebViewFetcher.probeController = null;
      }
    }
  }

  /** 在截止时间前探活：探活耗时计入预算，切后台立即放弃。 */
  private static async probeBeforeDeadline(deadline: number): Promise<boolean> {
    if (!WebViewFetcher.appForeground || Date.now() >= deadline) {
      return false;
    }
    const probe: Promise<boolean> = WebViewFetcher.probeAttached();
    const remainingMs: number = deadline - Date.now();
    if (!WebViewFetcher.appForeground || remainingMs <= 0) {
      return false;
    }
    let timerId: number = -1;
    let wake: () => void = () => {
    };
    const limit: Promise<boolean> = new Promise<boolean>(
      (resolve: (v: boolean) => void) => {
        wake = () => resolve(false);
        WebViewFetcher.foregroundWaiters.add(wake);
        timerId = setTimeout(wake, remainingMs);
      });
    try {
      const ok: boolean = await Promise.race([probe, limit]);
      return ok && WebViewFetcher.appForeground && Date.now() < deadline;
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
      WebViewFetcher.foregroundWaiters.delete(wake);
    }
  }

  /** 等到下一次探活时刻（轮询间隔与剩余预算取小），切后台立即放弃。 */
  private static async waitForNextProbe(deadline: number): Promise<boolean> {
    const remainingMs: number = deadline - Date.now();
    if (!WebViewFetcher.appForeground || remainingMs <= 0) {
      return false;
    }
    const delayMs: number = Math.min(WebViewFetcher.WAIT_POLL_MS, remainingMs);
    let timerId: number = -1;
    let wake: () => void = () => {
    };
    const waited: Promise<boolean> = new Promise<boolean>(
      (resolve: (v: boolean) => void) => {
        wake = () => resolve(false);
        WebViewFetcher.foregroundWaiters.add(wake);
        timerId = setTimeout(() => resolve(true), delayMs);
      });
    try {
      const elapsed: boolean = await waited;
      return elapsed && WebViewFetcher.appForeground && Date.now() < deadline;
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
      WebViewFetcher.foregroundWaiters.delete(wake);
    }
  }

  /**
   * 等 WebView 就绪（回前台后重新挂载）。每个调用独立计算截止时间；
   * 应用在后台、预算非法直接返回 false（不拖慢后台暂停口径）。
   */
  static async waitUntilReady(maxWaitMs: number): Promise<boolean> {
    const start: number = Date.now();
    if (!WebViewFetcher.appForeground || !Number.isFinite(maxWaitMs) ||
      maxWaitMs <= 0) {
      return false;
    }
    const deadline: number = start + maxWaitMs;
    return WebViewFetcher.doWaitUntilReady(maxWaitMs, deadline);
  }

  private static async doWaitUntilReady(maxWaitMs: number,
    deadline: number): Promise<boolean> {
    const epoch: number = WebViewFetcher.foregroundEpoch;
    if (!WebViewFetcher.appForeground || Date.now() >= deadline) {
      return false;
    }
    if (await WebViewFetcher.probeBeforeDeadline(deadline)) {
      if (!WebViewFetcher.appForeground) {
        return false;
      }
      if (Date.now() < deadline) {
        WebViewFetcher.lastWaitGaveUpAt = 0;
        WebViewFetcher.lastWaitGaveUpBudget = 0;
        return true;
      }
    }
    if (!WebViewFetcher.appForeground) {
      return false;
    }
    const now: number = Date.now();
    if (WebViewFetcher.lastWaitGaveUpAt > 0 &&
      maxWaitMs <= WebViewFetcher.lastWaitGaveUpBudget &&
      now - WebViewFetcher.lastWaitGaveUpAt <
        WebViewFetcher.WAIT_GIVEUP_MEMO_MS) {
      return false;
    }
    if (now < deadline) {
      logInfo(`等待 WebView 重新挂载（上限 ${Math.round(maxWaitMs / 1000)} 秒）`);
    }
    while (Date.now() < deadline) {
      if (!WebViewFetcher.appForeground) {
        return false;
      }
      const elapsed: boolean = await WebViewFetcher.waitForNextProbe(deadline);
      if (!WebViewFetcher.appForeground) {
        logWarn('等待 WebView 挂载期间应用切到后台，停止等待（按原口径暂停）');
        return false;
      }
      if (!elapsed || Date.now() >= deadline) {
        break;
      }
      const ok: boolean = await WebViewFetcher.probeBeforeDeadline(deadline);
      if (!WebViewFetcher.appForeground) {
        logWarn('等待 WebView 挂载期间应用切到后台，停止等待（按原口径暂停）');
        return false;
      }
      if (ok && Date.now() < deadline) {
        WebViewFetcher.lastWaitGaveUpAt = 0;
        WebViewFetcher.lastWaitGaveUpBudget = 0;
        logInfo('WebView 已重新挂载，继续下载');
        return true;
      }
    }
    const end: number = Date.now();
    if (WebViewFetcher.appForeground && end >= deadline &&
      WebViewFetcher.foregroundEpoch === epoch) {
      WebViewFetcher.lastWaitGaveUpAt = end;
      WebViewFetcher.lastWaitGaveUpBudget = maxWaitMs;
      logWarn('等待 WebView 重新挂载超时，仍不可用');
    }
    return false;
  }

  /** r229：WebViewDownloader 用浏览器下载机制拉 HLS 分片，需要拿到 controller。 */
  static getWebController(): webview.WebviewController | null {
    return WebViewFetcher.webController;
  }

  /**
   * 用 WebView 的 fetch 拉二进制。headers 会原样带上（Referer/Cookie/Sec-Fetch-* 等）。
   * onProgress：base64 截到达时就回调已收到的字节数（一段几 MB 靠 base64 逐截回传要很久，
   * 整段拉完才报进度的话界面一直 0 B，看着像卡死）。
   */
  static fetchArrayBuffer(url: string, headers?: Record<string, string>,
    onProgress?: (received: number) => void): Promise<ArrayBuffer> {
    const c: webview.WebviewController | null = WebViewFetcher.webController;
    if (!c) {
      return Promise.reject(new Error('WebView 未就绪'));
    }
    return WebViewFetcher.fetchWithController(c, url, headers, onProgress);
  }

  /** 用 WebView 的 fetch 拉文本（m3u8 清单）。 */
  static async fetchText(url: string, headers?: Record<string, string>): Promise<string> {
    const buf: ArrayBuffer = await WebViewFetcher.fetchArrayBuffer(url, headers);
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  }

  /**
   * r519：用宿主 Web 的 fetch 拉文本（清单宿主链的一级）。宿主页没有浏览器页
   * 的 SNIFF_SCRIPT 注入，先探 window.__onedmWebFetch 在不在，不在就把
   * HOST_FETCH_SCRIPT 注入一次再拉。宿主控制器未挂载/页面未就绪时以普通
   * 错误失败（不打 WEBVIEW_UNAVAILABLE——人在前台、不是后台分离）。
   * 调用前宿主须已载入任务来源页（页面上下文决定 Referer/Cookie 语义，
   * 与抓取时浏览器页拉到正文的那次同条件）。
   */
  static async fetchTextViaHost(url: string, headers?: Record<string, string>): Promise<string> {
    const c: webview.WebviewController | null = SniffHost.getController();
    if (!c) {
      throw new Error('宿主 Web 未挂载');
    }
    await WebViewFetcher.ensureHostFetchHelper(c);
    const buf: ArrayBuffer = await WebViewFetcher.fetchWithController(c, url, headers, undefined);
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  }

  /**
   * r544：用宿主 Web 的 fetch 拉二进制（与 fetchTextViaHost 同路、二进制版）。
   * 挂起补片的宿主 fetch 级用：宿主是根层常驻组件，用户停在任何页面都
   * 在——不像浏览器页控制器那样随页面销毁而未就绪。调用前宿主须已载入
   * 任务来源页（页面上下文决定 Referer/Cookie 语义，同 fetchTextViaHost）。
   */
  static async fetchArrayBufferViaHost(url: string, headers?: Record<string, string>,
    onProgress?: (received: number) => void): Promise<ArrayBuffer> {
    const c: webview.WebviewController | null = SniffHost.getController();
    if (!c) {
      throw new Error('宿主 Web 未挂载');
    }
    await WebViewFetcher.ensureHostFetchHelper(c);
    return await WebViewFetcher.fetchWithController(c, url, headers, onProgress);
  }

  /**
   * 宿主页里没有 __onedmWebFetch 就注入 HOST_FETCH_SCRIPT（幂等，脚本
   * 自带守卫）。探测+注入共用 10 秒截止：runJavaScript 挂起时到时按
   * 宿主页面不可用失败，不无限等。
   */
  private static async ensureHostFetchHelper(c: webview.WebviewController): Promise<void> {
    const deadline: number = Date.now() + 10000;
    const runWithDeadline = async (script: string): Promise<string> => {
      const remaining: number = deadline - Date.now();
      if (remaining <= 0) {
        throw new Error('宿主页面不可用: 探测/注入超时');
      }
      let timerId: number = -1;
      const timeout: Promise<string> = new Promise<string>(
        (resolve: (v: string) => void, reject: (err: Error) => void) => {
          timerId = setTimeout(() => {
            reject(new Error('宿主页面不可用: 探测/注入超时'));
          }, remaining);
        });
      try {
        return await Promise.race([c.runJavaScript(script), timeout]);
      } finally {
        if (timerId !== -1) {
          clearTimeout(timerId);
        }
      }
    };
    let has: string = '';
    try {
      has = await runWithDeadline('(typeof window.__onedmWebFetch === \'function\')');
    } catch (e) {
      const err: Error = e as Error;
      throw err.message.startsWith('宿主页面不可用') ? err :
        new Error(`宿主页面不可用: ${err.message}`);
    }
    if (has.indexOf('true') >= 0) {
      return;
    }
    await runWithDeadline(HOST_FETCH_SCRIPT);
    logInfo('WebView 拉流（宿主）：已向宿主页注入拉流函数');
  }

  /** 在指定控制器（浏览器页或宿主页）的页面上下文里跑 __onedmWebFetch 拉二进制。
   * 每次请求生成随机令牌随调用下发，JS 桥回调必须原样带回才认。 */
  private static fetchWithController(c: webview.WebviewController, url: string,
    headers?: Record<string, string>,
    onProgress?: (received: number) => void): Promise<ArrayBuffer> {
    return new Promise<ArrayBuffer>((resolve: (buf: ArrayBuffer) => void,
      reject: (err: Error) => void) => {
      const id: number = WebViewFetcher.nextId++;
      const token: string = util.generateRandomUUID(true).split('-').join('');
      const headersJson: string = headers ? JSON.stringify(headers) : '{}';
      const timer: number = setTimeout(() => {
        const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
        if (p) {
          WebViewFetcher.pending.delete(id);
          p.chunks = [];
          WebViewFetcher.abortPageFetch(p.controller, id);
          p.reject(new Error('WebView 拉取超时'));
        }
      }, WebViewFetcher.TIMEOUT_MS);
      WebViewFetcher.pending.set(id, {
        resolve: resolve, reject: reject, token: token, chunks: [],
        timer: timer, received: 0, onProgress: onProgress, controller: c
      });
      const js: string = 'window.__onedmWebFetch(' + id + ', ' +
        JSON.stringify(token) + ', ' + JSON.stringify(url) + ', ' +
        JSON.stringify(headersJson) + ')';
      try {
        c.runJavaScript(js).catch((e: Error) => {
          const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
          if (p) {
            WebViewFetcher.pending.delete(id);
            clearTimeout(p.timer);
            // r231/r519：控制器已和 Web 组件分离（runJavaScript 抛 Init error）时
            // 统一打标记——但标记按应用真实前后台分（makeWebViewUnavailableError）：
            // 真后台才是 WEBVIEW_UNAVAILABLE（上层暂停、回前台续传）；前台切页
            // 弹出浏览器页造成的是 WEBVIEW_DETACHED（普通失败，不误报后台）。
            p.reject(isWebViewUnavailableError(e.message) ?
              makeWebViewUnavailableError(WebViewFetcher.appForeground) : e);
          }
        });
      } catch (e) {
        const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
        if (p) {
          WebViewFetcher.pending.delete(id);
          clearTimeout(p.timer);
          const msg: string = (e as Error).message;
          p.reject(isWebViewUnavailableError(msg) ?
            makeWebViewUnavailableError(WebViewFetcher.appForeground) : (e as Error));
        }
      }
    });
  }

  /**
   * JS 桥回调：收到一截 base64 分片；isLast 为 true 时拼起来解码并兑现。
   * id+token 双对账，令牌不符的回调（外部页面伪造/旧请求迟到）忽略。
   * 累计字节按 base64 填充校准并受 128MB 上限约束，超限立即终止
   * 页面侧 fetch 并拒绝；解码后总长与累计字节数严格对账。
   * 兼容旧三参桥（id, b64, isLast）：旧页面脚本未带令牌时按 id 认，
   * 待 BrowserLite/SniffHostWeb 桥与注入脚本升级后可删此分支。
   */
  static onWebFetchChunk(id: number, token: string,
    b64: string | boolean, isLast?: boolean): void {
    const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
    if (!p) {
      return;
    }
    let chunkB64: string;
    let chunkLast: boolean;
    if (typeof b64 === 'boolean') {
      // 旧三参形态：token 位实际是 b64，b64 位实际是 isLast
      chunkB64 = token;
      chunkLast = b64;
    } else {
      if (token !== p.token) {
        return;
      }
      chunkB64 = b64;
      chunkLast = isLast === true;
    }
    if (chunkB64.length > 0) {
      p.chunks.push(chunkB64);
      // base64：4 字符 = 3 字节，扣除末尾 '=' 填充（1 个少 1 字节、
      // 2 个少 2 字节），按截到达就报进度且累计不偏大
      const padding: number = chunkB64.endsWith('==') ? 2 :
        (chunkB64.endsWith('=') ? 1 : 0);
      p.received += Math.floor(chunkB64.length * 3 / 4) - padding;
      if (p.received > WebViewFetcher.MAX_FETCH_BYTES) {
        WebViewFetcher.pending.delete(id);
        clearTimeout(p.timer);
        p.chunks = [];
        WebViewFetcher.abortPageFetch(p.controller, id);
        p.reject(new Error(`WEBFETCH_SIZE_LIMIT: ${p.received}`));
        return;
      }
      if (p.onProgress) {
        try {
          p.onProgress(p.received);
        } catch (e) {
          // 进度回调失败不影响拉取
        }
      }
    }
    if (!chunkLast) {
      return;
    }
    WebViewFetcher.pending.delete(id);
    clearTimeout(p.timer);
    try {
      if (p.chunks.length === 0) {
        // 空正文（204/空清单）：直接给空 buffer，别拿空串去 decode——那样会抛
        // “Parameter error. The type of Parameter must be string and the length greater than 0.”
        p.resolve(new ArrayBuffer(0));
        return;
      }
      if (!Number.isSafeInteger(p.received) || p.received < 0 ||
        p.received > WebViewFetcher.MAX_FETCH_BYTES) {
        throw new Error(`WEBFETCH_SIZE_LIMIT: ${p.received}`);
      }
      // r554：逐截解码再拼字节，不再把各截拼成一串整体解码。JS 侧按
      // 32768 字节一截各自 btoa——32768 不是 3 的倍数，每截的 base64 都
      // 自带 '=' 填充；旧口径 join 成一串再 decodeSync，填充出现在串中
      // 间，整串不是合法 base64：解码器若跳过 '=' 继续解，拼出的字节会
      // 逐截错位、总长多出（截数-1）量级字节——多 MB 分片正文经本路回
      // 传后长度不再是 16 的整数倍，AES 解密 doFinal 直接以「wrong
      // final block length」整轮判死（2026-12-10 13:05 批量实测 21 次、
      // 4 个加密任务中招，均为 WebView 下载超时/CDP 中止后落到本级的
      // 片；≤32KB 的清单文本只有一截、不受影响，故此坑长期只咬分片正
      // 文）。每截本身是完整合法 base64，逐截解码在任何解码器口径下
      // 都逐字精确。解码直接写入按累计字节预分配的缓冲并逐截释放
      // base64 串，总长对不上账整单报错，不返回缺块数据。
      const merged: Uint8Array = new Uint8Array(p.received);
      let off: number = 0;
      for (let i: number = 0; i < p.chunks.length; i++) {
        const u8: Uint8Array = new util.Base64Helper().decodeSync(p.chunks[i]);
        p.chunks[i] = '';
        if (off + u8.byteLength > merged.byteLength) {
          throw new Error('WEBFETCH_DECODE_MISMATCH: 解码长度超过累计字节数');
        }
        merged.set(u8, off);
        off += u8.byteLength;
      }
      p.chunks = [];
      if (off !== merged.byteLength) {
        throw new Error('WEBFETCH_DECODE_MISMATCH: 解码长度与累计字节数不符');
      }
      p.resolve(merged.buffer as ArrayBuffer);
    } catch (e) {
      logWarn(`WebView 拉取结果解码失败: ${(e as Error).message}`);
      p.reject(e as Error);
    }
  }

  /** JS 桥回调：拉取出错。id+token 双对账（旧二参桥兼容同上）。 */
  static onWebFetchError(id: number, token: string, msg?: string): void {
    const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
    if (!p) {
      return;
    }
    let errMsg: string;
    if (msg === undefined) {
      errMsg = token;
    } else {
      if (token !== p.token) {
        return;
      }
      errMsg = msg;
    }
    WebViewFetcher.pending.delete(id);
    clearTimeout(p.timer);
    p.reject(new Error(errMsg.length > 0 ? errMsg : 'WebView 拉取失败'));
  }
}
