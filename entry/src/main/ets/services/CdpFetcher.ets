/**
 * CDP 取流器（r239）：通过 Chrome DevTools Protocol 读浏览器子资源响应体。
 *
 * 背景：导航取清单已死（r238 日志：CDN 对直接导航到 .m3u8 返回 HTTP 403，Sec-Fetch-Dest:
 * document 暴露了这是顶层导航）。只有页面内子资源请求（fetch/XHR，Sec-Fetch-Dest: empty）
 * 才放行，但子资源响应的正文又被 CORS 拦着读不到（WebViewFetcher 只能碰运气等 CDN 发
 * CORS 头）。CDP 是 ArkWeb 下唯一能看到子资源响应体的口子：WebviewController.
 * setWebDebuggingAccess(true, 端口) 起一个 TCP DevTools 服务（SDK 已核实 API 20 起可用，
 * 端口 0–1024 禁用），经 WebSocket 连上后，Network.getResponseBody 能读到浏览器收到的
 * 任意子资源响应体——CORS 只拦页面 JS 读响应，不拦调试接口读网络层。
 *
 * 做法：页面里放一个隐藏的 <video> 元素加载该地址（媒体加载，不是 fetch；r244），
 * CDP 的 Network 域同时监听 responseReceived/loadingFinished，拿到 requestId 后调
 * Network.getResponseBody 取正文。只用于 HLS（清单/分片/密钥），其他路径不动。
 * 调试接口官方建议不在正式版开启，这是实验性兜底；连不上/取不到时调用方退回 WebView fetch。
 *
 * r245：触发前先找播放器嵌套页地址当 Referer。CDN 按 Referer 做防盗链：播放器发请求时
 * Referer 是嵌套页地址，我方之前带的是主页面地址，所以连 <video> 媒体加载也被 403
 * （r244 日志证实：媒体加载的响应到了，type 是 Media，但状态 403）。用 CDP 的
 * Network.setExtraHTTPHeaders 把 Referer 改成嵌套页地址（页面里 src 含 embed 的 iframe），
 * 再触发加载。找不到嵌套页时不改。
 *
 * 注意：ArkTS 禁 any/unknown、不用 JSON.parse（返回 any），CDP 消息与 /json 目标列表
 * 都用正则手工提字段；getResponseBody 的正文是 base64（二进制）或 JSON 转义文本，
 * 按 base64Encoded 标志分别解码。
 */
import webview from '@ohos.web.webview';
import webSocket from '@ohos.net.webSocket';
import http from '@ohos.net.http';
import util from '@ohos.util';
import { BusinessError } from '@ohos.base';
import { logInfo, logWarn } from '../utils/Logger';
import { WebViewFetcher } from './WebViewFetcher';
import { SniffHost } from './SniffHost';
import { encodeCp1252Block, unescapeJsonString } from './SniffBodyCodec';
import { isWebViewUnavailableError, makeWebViewUnavailableError } from '../utils/HttpClient';

interface CdpTarget {
  url: string;
  wsUrl: string;
}

interface PendingCommand {
  resolve: (resultJson: string) => void;
  reject: (err: Error) => void;
  timer: number;
}

interface PendingFetch {
  resolve: (buf: ArrayBuffer) => void;
  reject: (err: Error) => void;
  timer: number;
  requestId: string;
  url: string;
  /** 已绑定的全部 requestId（重定向链/多请求都记，任一存活就不判死）。 */
  boundIds: string[];
  /** 触发 JS 已跑完（之后无存活请求才允许 grace 判死）。 */
  triggerDone: boolean;
  graceTimer: number;
  status: number;
  mimeType: string;
  contentRange: string;
  lastDeadError: string;
}

/** r545：宿主嗅探 Regrab 捕获到的新鲜清单（播放器实际请求的地址 + 正文）。 */
export interface CapturedPlaylist {
  url: string;
  text: string;
}

/**
 * r545：清单捕获等待者——在宿主连接上旁观 Network 事件，命中的清单响应
 * （requestId → 地址）等 loadingFinished 后取正文。媒体清单（含 #EXTINF）
 * 一到立即兑现；只拿到主清单（#EXT-X-STREAM-INF）时先存 fallback，
 * 等到截止时再兑现（播放器通常先拉主清单再拉媒体清单，给它留窗口）。
 */
interface PlaylistCaptureWaiter {
  resolve: (r: CapturedPlaylist | null) => void;
  timer: number;
  candidates: Map<string, string>;
  fallback: CapturedPlaylist | null;
  /** 可疑媒体清单（广告/预览类）低优先兜底，正片到了就不用它。 */
  suspectFallback: CapturedPlaylist | null;
  settled: boolean;
  /** 来源页已开始载入才旁观登记（连接切换期的旧响应不算）。 */
  ready: boolean;
}

export class CdpFetcher {
  /** r883 按华为手册排查：端口被占用/无权限时调试开不起来。9222 为惯用
   * 端口最易撞，失败连败 3 次自动轮换到冷门端口重注册再探，全轮完才熔断。 */
  private static readonly PORTS: number[] = [9222, 19222, 28888];
  private static portIndex: number = 0;
  static cdpPort(): number {
    return CdpFetcher.PORTS[CdpFetcher.portIndex];
  }
  private static endpointEverOk: boolean = false;
  /** r600：单次 CDP 拉取超时 90s→20s 快速降级（挂起补片不再死等） */
  private static readonly TIMEOUT_MS: number = 12000; // r606：20s→12s，宿主繁忙时早降级 fetch（11:03 实证 CDP 级白等 20s 后 fetch 秒回）
  private static readonly CMD_TIMEOUT_MS: number = 15000;
  private static debuggingEnabled: boolean = false;
  /** r882：CDP 端点熔断——release/自签包 setWebDebuggingAccess 不抛错但
   * 9222 端点不起（疑非 debuggable 限制），listTargets 每次 1.5s 超时刷日志。
   * 连败 3 次熔断 5 分钟快速短路，期满半开探一次并重注册调试访问。 */
  private static endpointFailStreak: number = 0;
  private static endpointDownUntil: number = 0;
  static cdpEndpointDown(): boolean {
    return Date.now() < CdpFetcher.endpointDownUntil;
  }
  static noteCdpSuccess(): void {
    if (!CdpFetcher.endpointEverOk) {
      CdpFetcher.endpointEverOk = true;
      logInfo(`[r883] CDP 端点应答，端口 ${CdpFetcher.cdpPort()} 可用`);
    }
    CdpFetcher.endpointFailStreak = 0;
    CdpFetcher.endpointDownUntil = 0;
  }
  static noteCdpFailure(): void {
    CdpFetcher.endpointFailStreak++;
    if (CdpFetcher.endpointFailStreak >= 3 &&
      !CdpFetcher.cdpEndpointDown()) {
      if (CdpFetcher.portIndex < CdpFetcher.PORTS.length - 1) {
        const oldPort: number = CdpFetcher.cdpPort();
        CdpFetcher.portIndex++;
        CdpFetcher.endpointFailStreak = 0;
        logWarn(`[r883] CDP 端口 ${oldPort} 连败 3 次，轮换到 ${CdpFetcher.cdpPort()} 重注册再探`);
        CdpFetcher.reenableDebugging('端口轮换');
      } else {
        CdpFetcher.endpointDownUntil = Date.now() + 5 * 60 * 1000;
        CdpFetcher.portIndex = 0;
        logWarn('[r883] CDP 三个端口全连败，熔断 5 分钟走兜底，期满从 9222 重探');
      }
    }
  }
  private static ws: webSocket.WebSocket | null = null;
  private static wsConnected: boolean = false;
  /** r519：当前这条 WS 连的是宿主页（true）还是浏览器页（false）——两种目标
   * 不能共用一条连接，模式不同时先断开再连目标页（引擎串行，切换时无在途取流）。 */
  private static connectedToHost: boolean = false;
  /** 当前连接绑定的控制器实例；控制器换了（页面重建）旧连接即失效。 */
  private static connectedController: webview.WebviewController | null = null;
  /** r519：因切换目标主动关连接时置位，close 回调据此跳过 failAllPending。 */
  private static intentionalClose: boolean = false;
  private static connecting: Promise<boolean> | null = null;
  private static nextMsgId: number = 1;
  private static pendingCommands: Map<number, PendingCommand> = new Map<number, PendingCommand>();
  private static pendingFetches: Map<string, PendingFetch> = new Map<string, PendingFetch>();
  private static pendingByRequestId: Map<string, string> = new Map<string, string>();
  /** r545：进行中的清单捕获（同时只允许一个，见 capturePlaylistViaHost）。 */
  private static playlistCapture: PlaylistCaptureWaiter | null = null;
  /** r545：清单捕获总时限（宿主载页自带 25 秒上限，其余留给播放器起播拉清单）。 */
  private static readonly CAPTURE_TIMEOUT_MS: number = 60000;
  /** r240 诊断：收到的前几条 WS 消息记下来（确认消息到底有没有到达、长什么样）。 */
  private static msgLogCount: number = 0;

  /**
   * 开启 Web 调试（应用启动时调一次，在任何 Web 创建之前；EntryAbility 里调）。
   * 失败只记日志，isAvailable() 会是 false，调用方退回 WebView fetch。
   */
  static enableDebugging(): void {
    if (CdpFetcher.debuggingEnabled) {
      return;
    }
    CdpFetcher.reenableDebugging('启动');
  }

  /** r883：按手册时机重开——手册示例在 Web 组件 aboutToAppear 里开启，
   * 且 Web 加载网页后才有目标。启动时开一次，宿主 Web 挂载后再开一次
   * （端点已应答过则不重开，免打断已连 WS）。异常记错误码+信息。 */
  static reenableDebugging(reason: string): void {
    if (CdpFetcher.endpointEverOk && reason !== '端口轮换') {
      return;
    }
    try {
      webview.WebviewController.setWebDebuggingAccess(true, CdpFetcher.cdpPort());
      CdpFetcher.debuggingEnabled = true;
      logInfo(`CDP 调试已开启（端口 ${CdpFetcher.cdpPort()}，时机=${reason}）`);
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      logWarn(`CDP 开启调试失败（时机=${reason}，端口=${CdpFetcher.cdpPort()}，错误码=${be.code}，${be.message}）`);
    }
  }

  /** 调试已开且主 WebView 在（页面 fetch 才能触发），才值得试 CDP。 */
  static isAvailable(): boolean {
    return CdpFetcher.debuggingEnabled && WebViewFetcher.hasWebController();
  }

  /** r519：调试已开且宿主 Web 在，宿主 CDP 级才值得试。 */
  static isHostAvailable(): boolean {
    return CdpFetcher.debuggingEnabled && SniffHost.hasController();
  }

  /** 用 CDP 拉二进制（.ts 分片/密钥）。 */
  static async fetchArrayBuffer(url: string, referer: string): Promise<ArrayBuffer> {
    return await CdpFetcher.fetchArrayBufferMode(url, referer, false);
  }

  /**
   * r519：用 CDP 在宿主页上下文里拉二进制（清单宿主链的 CDP 级）——目标锁定
   * 宿主页（#odh518 标记）、触发 JS 在宿主控制器上跑，其余与浏览器页模式
   * 同口径（嵌套页 Referer、隐藏 <video> 媒体加载触发、getResponseBody 读体）。
   */
  static async fetchArrayBufferViaHost(url: string, referer: string): Promise<ArrayBuffer> {
    return await CdpFetcher.fetchArrayBufferMode(url, referer, true);
  }

  private static async fetchArrayBufferMode(url: string, referer: string,
    hostMode: boolean): Promise<ArrayBuffer> {
    if (!CdpFetcher.debuggingEnabled) {
      throw new Error('CDP 调试未开启');
    }
    const c: webview.WebviewController | null = hostMode ?
      SniffHost.getController() : WebViewFetcher.getWebController();
    if (!c) {
      throw new Error(hostMode ? '宿主 Web 未挂载' : 'WebView 未就绪');
    }
    const ok: boolean = await CdpFetcher.ensureConnected(referer, hostMode);
    if (!ok) {
      throw new Error(hostMode ? 'CDP（宿主）连接失败' : 'CDP 连接失败');
    }
    // r245：找播放器嵌套页地址当 Referer。CDN 按 Referer 做防盗链：播放器发请求时
    // Referer 是嵌套页地址，我方之前带的是主页面地址，所以连 <video> 媒体加载也被 403
    // （r244 日志）。用 CDP 的 Network.setExtraHTTPHeaders 把 Referer 改成嵌套页地址，
    // 再触发加载。找不到嵌套页时不改（和原来一样）。
    const embedReferer: string = await CdpFetcher.findEmbedReferer(c);
    if (embedReferer.length > 0 && embedReferer !== referer) {
      try {
        const params: string = '{"headers":{"Referer":' + JSON.stringify(embedReferer) + '}}';
        await CdpFetcher.sendCommand('Network.setExtraHTTPHeaders', params);
        logInfo(`CDP 用 Referer: ${embedReferer.substring(0, 100)}`);
      } catch (e) {
        logInfo(`CDP 设 Referer 失败，继续用默认: ${(e as Error).message}`);
      }
    }
    return new Promise<ArrayBuffer>((resolve: (buf: ArrayBuffer) => void,
      reject: (err: Error) => void) => {
      if (CdpFetcher.pendingFetches.has(url)) {
        reject(new Error('CDP 同URL已有取流进行中'));
        return;
      }
      // 先登记再触发，避免响应事件先到（responseReceived 可能在 fetch 发出后立刻到）。
      const pending: PendingFetch = {
        resolve: resolve,
        reject: reject,
        timer: -1,
        requestId: '',
        url: url,
        boundIds: [],
        triggerDone: false,
        graceTimer: -1,
        status: 0,
        mimeType: '',
        contentRange: '',
        lastDeadError: ''
      };
      pending.timer = setTimeout(() => {
        CdpFetcher.failPending(url, new Error('CDP 拉取超时'), pending);
      }, CdpFetcher.TIMEOUT_MS);
      CdpFetcher.pendingFetches.set(url, pending);
      // 页面里触发一次取流：用一个隐藏的 <video> 元素加载该地址（媒体加载，不是 fetch）。
      // r244：r243 的 no-cors fetch 虽然让 responseReceived 触发了，但 CDN 对它回 403——
      // fetch（即使 no-cors）仍是“抓取”类请求，CDN 的 WAF 会拦；<video> 是媒体加载，
      // 和播放器走同一类请求，CDN 必须放行（否则视频播不了）。浏览器自动带 Referer +
      // Cookie；CDP 在网络层读正文。元素 15 秒后自行移除（只取清单正文，不真的播放）。
      try {
        const js: string = '(function(){try{' +
          'var v=document.createElement(\'video\');' +
          'v.style.display=\'none\';v.preload=\'auto\';' +
          'v.src=' + JSON.stringify(url) + ';' +
          'document.body.appendChild(v);' +
          'setTimeout(function(){try{if(v.parentNode){v.parentNode.removeChild(v);}}catch(e){}},15000);' +
          '}catch(e){}})();';
        c.runJavaScript(js).then(() => {
          const p: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
          if (p === pending) {
            p.triggerDone = true;
            if (p.lastDeadError.length > 0) {
              CdpFetcher.armGraceIfDead(url, pending);
            }
          }
          logInfo(`CDP 已触发媒体加载: ${url.substring(0, 80)}`);
        }).catch((e: Error) => {
          // r519：分离类错误按应用真实前后台打标记（真后台才 WEBVIEW_UNAVAILABLE）
          CdpFetcher.failPending(url, isWebViewUnavailableError(e.message) ?
            makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) : e, pending);
        });
      } catch (e) {
        const msg: string = (e as Error).message;
        CdpFetcher.failPending(url, isWebViewUnavailableError(msg) ?
          makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) : (e as Error), pending);
      }
    });
  }

  /** 用 CDP 拉文本（.m3u8 清单）。 */
  static async fetchText(url: string, referer: string): Promise<string> {
    const buf: ArrayBuffer = await CdpFetcher.fetchArrayBuffer(url, referer);
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  }

  /** r519：用 CDP 在宿主页上下文里拉文本（.m3u8 清单，清单宿主链的 CDP 级）。 */
  static async fetchTextViaHost(url: string, referer: string): Promise<string> {
    const buf: ArrayBuffer = await CdpFetcher.fetchArrayBufferViaHost(url, referer);
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  }

  /**
   * r545：宿主嗅探 Regrab——失败任务手动重试的兜底找链路。老 RegrabHost
   * 只读 DOM <video> 地址与页面 HTML 里的明文 .m3u8，对「播放器 JS 动态
   * 出链」的页面（123av 类）必然扑空。这里换原始抓取同路：把来源页载入
   * 常驻宿主（强制重载，保证请求发生在 Network.enable 之后），在本连接的
   * Network 事件里旁观播放器自己发出的清单响应，loadingFinished 后经
   * getResponseBody 取正文——捕获到的是播放器真在用的新鲜清单（含签名）。
   * 捕获不到（超时/载页失败/连接失败）返回 null，调用方按失败口径收尾。
   * 调用前须确认没有旁听会话在跑（载页会顶掉会话的宿主页），由调用方查
   * CdpPassiveSniffer.hasActiveSession() 把关。
   */
  /** r629：是否已有清单捕获进行中（自动重试据此延后，防与手动 Regrab 竞态双跑）。 */
  static isCapturingPlaylist(): boolean {
    return CdpFetcher.playlistCapture !== null;
  }

  static async capturePlaylistViaHost(referer: string): Promise<CapturedPlaylist | null> {
    if (!CdpFetcher.debuggingEnabled) {
      logWarn('宿主嗅探 Regrab：CDP 调试未开启');
      return null;
    }
    if (!SniffHost.hasController()) {
      logWarn('宿主嗅探 Regrab：宿主 Web 未挂载');
      return null;
    }
    if (CdpFetcher.playlistCapture) {
      logWarn('宿主嗅探 Regrab：已有捕获进行中');
      return null;
    }
    const result: CapturedPlaylist | null = await new Promise<CapturedPlaylist | null>(
      (resolve: (r: CapturedPlaylist | null) => void) => {
        const waiter: PlaylistCaptureWaiter = {
          resolve: resolve,
          timer: -1,
          candidates: new Map<string, string>(),
          fallback: null,
          suspectFallback: null,
          settled: false,
          ready: false
        };
        waiter.timer = setTimeout(() => {
          CdpFetcher.settlePlaylistCapture(null);
        }, CdpFetcher.CAPTURE_TIMEOUT_MS);
        CdpFetcher.playlistCapture = waiter;
        // 先登记等待者再连/载页，别漏掉页面刚加载就发出的清单请求；
        // ready 置位前不旁观登记，连接切换期的旧响应不算捕获。
        CdpFetcher.startPlaylistCapture(referer, waiter);
      });
    if (result) {
      logInfo(`宿主嗅探 Regrab：捕获到清单正文: ${result.url.substring(0, 100)}（${result.text.length} 字符）`);
    } else {
      logWarn('宿主嗅探 Regrab：未捕获到清单正文');
    }
    return result;
  }

  /** r545：兑现清单捕获（只兑现一次）；result 为 null 时用已存的主清单 fallback 兜底。 */
  private static settlePlaylistCapture(result: CapturedPlaylist | null): void {
    const w: PlaylistCaptureWaiter | null = CdpFetcher.playlistCapture;
    if (!w || w.settled) {
      return;
    }
    w.settled = true;
    clearTimeout(w.timer);
    CdpFetcher.playlistCapture = null;
    w.resolve(result !== null ? result : (w.fallback !== null ? w.fallback : w.suspectFallback));
  }

  /**
   * r545：清单捕获的响应观察钩（onResponseReceived 分发前调用）——
   * 地址去查询串以 .m3u8 结尾、或 mime 是 mpegurl 系的 2xx 响应记为候选。
   * 只旁观登记，不碰在途取流的对账。
   */
  private static captureOnResponse(requestId: string, url: string, status: number, mimeType: string): void {
    const w: PlaylistCaptureWaiter | null = CdpFetcher.playlistCapture;
    if (!w || w.settled || !w.ready || requestId.length === 0) {
      return;
    }
    if (status < 200 || status >= 300) {
      return;
    }
    const bare: string = CdpFetcher.stripQuery(url).toLowerCase();
    const mime: string = mimeType.toLowerCase();
    if (bare.endsWith('.m3u8') || mime.indexOf('mpegurl') >= 0) {
      w.candidates.set(requestId, url);
    }
  }

  /**
   * r545：候选清单响应就绪 → 取正文验形状。含 #EXTINF 的媒体清单立即
   * 兑现；只有 #EXT-X-STREAM-INF 的主清单先存 fallback 继续等（播放器
   * 随后会拉它选中的媒体清单，那份才是分片全表）。
   */
  private static captureOnFinished(requestId: string): void {
    const w: PlaylistCaptureWaiter | null = CdpFetcher.playlistCapture;
    if (!w || w.settled) {
      return;
    }
    const url: string | undefined = w.candidates.get(requestId);
    if (!url) {
      return;
    }
    w.candidates.delete(requestId);
    CdpFetcher.sendCommand('Network.getResponseBody',
      `{"requestId":${JSON.stringify(requestId)}}`)
      .then((msg: string) => {
        const cur: PlaylistCaptureWaiter | null = CdpFetcher.playlistCapture;
        if (!cur || cur.settled) {
          return;
        }
        const base64: boolean = CdpFetcher.extractBool(msg, 'base64Encoded');
        const body: string = CdpFetcher.extractString(msg, 'body');
        let text: string = '';
        try {
          text = new util.TextDecoder().decodeToString(
            new Uint8Array(CdpFetcher.decodeBody(body, base64)));
        } catch (e) {
          return;
        }
        const trimmed: string = text.trim();
        if (!trimmed.startsWith('#EXTM3U')) {
          return;
        }
        if (trimmed.indexOf('#EXTINF') >= 0) {
          if (CdpFetcher.isSuspectMediaPlaylist(url, text)) {
            if (!cur.suspectFallback) {
              cur.suspectFallback = { url: url, text: text };
              logInfo(`宿主嗅探 Regrab：命中可疑媒体清单，低优先兜底，继续等正片: ${url.substring(0, 100)}`);
            }
            return;
          }
          logInfo(`宿主嗅探 Regrab：命中媒体清单: ${url.substring(0, 100)}`);
          CdpFetcher.settlePlaylistCapture({ url: url, text: text });
        } else if (CdpFetcher.hasVariantUri(text) && !cur.fallback) {
          cur.fallback = { url: url, text: text };
          logInfo(`宿主嗅探 Regrab：先收到主清单，继续等媒体清单: ${url.substring(0, 100)}`);
        }
      })
      .catch((e: Error) => {
        // 取不到这条的正文就当没捕获到，等下一条/超时
      });
  }

  /**
   * 找播放器嵌套页（iframe）的地址：页面里 src 含 embed 的那个 iframe。
   * 找不到返回 ''。runJavaScript 的返回值是 JSON 编码的字符串（带引号、转义），按
   * NavWebFetcher 的做法解码；不用 JSON.parse（ArkTS 禁 unknown）。
   * r519：控制器由调用方给（浏览器页或宿主页），在哪个页面触发就在哪个页面找。
   */
  private static async findEmbedReferer(c: webview.WebviewController): Promise<string> {
    const js: string = '(function(){try{' +
      'var f=document.getElementsByTagName(\'iframe\');' +
      'for(var i=0;i<f.length;i++){var s=f[i].src||\'\';' +
      'if(s && s.toLowerCase().indexOf(\'embed\')>=0){return s;}}' +
      'return \'\';}catch(e){return \'\';}})()';
    try {
      const ret: string = await c.runJavaScript(js);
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
      return raw;
    } catch (e) {
      return '';
    }
  }

  /** 兑现并清掉一个等着的取流（expected 给定时只清那一条，防误杀同 URL 新取流）。 */
  private static failPending(url: string, err: Error, expected?: PendingFetch): void {
    const p: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
    if (!p || (expected !== undefined && p !== expected)) {
      return;
    }
    CdpFetcher.pendingFetches.delete(url);
    if (p.timer >= 0) {
      clearTimeout(p.timer);
      p.timer = -1;
    }
    if (p.graceTimer >= 0) {
      clearTimeout(p.graceTimer);
      p.graceTimer = -1;
    }
    for (let i: number = 0; i < p.boundIds.length; i++) {
      if (CdpFetcher.pendingByRequestId.get(p.boundIds[i]) === url) {
        CdpFetcher.pendingByRequestId.delete(p.boundIds[i]);
      }
    }
    p.boundIds.length = 0;
    p.reject(err);
  }

  /**
   * 一条绑定请求死了（HTTP 错误/HTML/不完整 206/加载失败）：摘绑定、记死因；
   * 触发已完成且再无存活请求时 arm grace，grace 内没有新请求绑定就按死因失败
   * （重定向链上先死一条不误杀，后续请求还能接上）。
   */
  private static noteDead(url: string, requestId: string, error: string): void {
    const p: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
    if (!p) {
      return;
    }
    const idx: number = p.boundIds.indexOf(requestId);
    if (idx < 0) {
      return;
    }
    p.boundIds.splice(idx, 1);
    if (CdpFetcher.pendingByRequestId.get(requestId) === url) {
      CdpFetcher.pendingByRequestId.delete(requestId);
    }
    if (p.requestId === requestId) {
      p.requestId = '';
      p.status = 0;
      p.mimeType = '';
      p.contentRange = '';
    }
    p.lastDeadError = error;
    CdpFetcher.armGraceIfDead(url, p);
  }

  /** 无存活绑定且触发已完成：800ms 后仍无新绑定就按最后死因失败。 */
  private static armGraceIfDead(url: string, pending: PendingFetch): void {
    const p: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
    if (p !== pending || p.boundIds.length > 0 || !p.triggerDone ||
      p.requestId.length > 0 || p.graceTimer >= 0) {
      return;
    }
    p.graceTimer = setTimeout(() => {
      const cur: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
      if (cur !== pending || cur.graceTimer < 0) {
        return;
      }
      cur.graceTimer = -1;
      if (cur.boundIds.length > 0 || cur.requestId.length > 0 || !cur.triggerDone) {
        return;
      }
      CdpFetcher.failPending(url, new Error(cur.lastDeadError), pending);
    }, 800);
  }

  /** 连接断了：所有等着的取流与命令都失败，让调用方退回 WebView fetch（别等 90 秒超时）。 */
  private static failAllPending(err: Error): void {
    CdpFetcher.pendingFetches.forEach((p: PendingFetch, url: string) => {
      CdpFetcher.failPending(url, err, p);
    });
    CdpFetcher.pendingCommands.forEach((cmd: PendingCommand, id: number) => {
      CdpFetcher.pendingCommands.delete(id);
      clearTimeout(cmd.timer);
      cmd.reject(err);
    });
    // r545：连接断了清单捕获也没法继续，按未捕获收尾（已读到的主清单
    // fallback 仍有效，settle 内部会优先用它）
    CdpFetcher.settlePlaylistCapture(null);
  }

  /** 当前模式对应的控制器（宿主页/浏览器页），没有返回 null。 */
  private static currentController(hostMode: boolean): webview.WebviewController | null {
    return hostMode ? SniffHost.getController() : WebViewFetcher.getWebController();
  }

  /** 清单捕获启动：连宿主 → 置 ready → 载来源页（任一步失败按未捕获收尾）。 */
  private static async startPlaylistCapture(pageUrl: string,
    waiter: PlaylistCaptureWaiter): Promise<void> {
    const connected: boolean = await CdpFetcher.ensureConnected(pageUrl, true);
    if (!connected) {
      if (CdpFetcher.playlistCapture === waiter && !waiter.settled) {
        logWarn('宿主嗅探 Regrab：CDP（宿主）连接失败');
        CdpFetcher.settlePlaylistCapture(null);
      }
      return;
    }
    waiter.ready = true;
    logInfo(`宿主嗅探 Regrab：载入来源页捕获清单: ${pageUrl.substring(0, 100)}`);
    try {
      const ok: boolean = await SniffHost.reloadPage(pageUrl);
      if (!ok && CdpFetcher.playlistCapture === waiter && !waiter.settled) {
        logWarn('宿主嗅探 Regrab：来源页载入失败');
        CdpFetcher.settlePlaylistCapture(null);
      }
    } catch (e) {
      if (CdpFetcher.playlistCapture === waiter && !waiter.settled) {
        logWarn(`宿主嗅探 Regrab：来源页载入出错: ${(e as Error).message}`);
        CdpFetcher.settlePlaylistCapture(null);
      }
    }
  }

  /**
   * 已连就复用；正在连就等那一次；否则新连一次。
   * r519：连接分浏览器页/宿主页两种目标——已连的连接目标模式与本次不同时，
   * 先断开再连新目标（两种页面不能共用一条 WS）。控制器实例换了（页面重建）
   * 旧连接同样失效。有在途取流/命令时不切换，本级按连接失败处理。
   */
  private static async ensureConnected(referer: string, hostMode: boolean): Promise<boolean> {
    const controller: webview.WebviewController | null =
      CdpFetcher.currentController(hostMode);
    if (!controller) {
      return false;
    }
    if (CdpFetcher.connecting) {
      const waited: boolean = await CdpFetcher.connecting;
      if (waited && CdpFetcher.connectedToHost === hostMode &&
        CdpFetcher.connectedController === CdpFetcher.currentController(hostMode)) {
        return true;
      }
      // 等到的连接是另一种目标/旧控制器：继续往下断开重连
    }
    if (CdpFetcher.wsConnected && CdpFetcher.ws &&
      CdpFetcher.connectedToHost === hostMode &&
      CdpFetcher.connectedController === controller) {
      return true;
    }
    const task: Promise<boolean> = CdpFetcher.switchAndConnect(referer, hostMode);
    CdpFetcher.connecting = task;
    try {
      return await task;
    } finally {
      if (CdpFetcher.connecting === task) {
        CdpFetcher.connecting = null;
      }
    }
  }

  /** 断开旧目标连接（有在途取流则拒绝切换）后连新目标。 */
  private static async switchAndConnect(referer: string, hostMode: boolean): Promise<boolean> {
    if (CdpFetcher.wsConnected && CdpFetcher.ws) {
      if (CdpFetcher.pendingFetches.size > 0 || CdpFetcher.pendingCommands.size > 0 ||
        (CdpFetcher.playlistCapture !== null && CdpFetcher.playlistCapture.ready)) {
        logWarn('CDP：切换目标时仍有在途取流，本级先按连接失败处理');
        return false;
      }
      logInfo(`CDP：切换连接目标（${CdpFetcher.connectedToHost ? '宿主页' : '浏览器页'} → ${hostMode ? '宿主页' : '浏览器页'}）`);
      CdpFetcher.intentionalClose = true;
      const old: webSocket.WebSocket = CdpFetcher.ws;
      CdpFetcher.ws = null;
      CdpFetcher.wsConnected = false;
      CdpFetcher.connectedToHost = false;
      CdpFetcher.connectedController = null;
      try {
        await old.close();
      } catch (e) {
        // 关不掉也继续重连
      }
      CdpFetcher.intentionalClose = false;
    }
    return await CdpFetcher.connect(referer, hostMode);
  }

  /** 连接失败收尾：清掉自己这条 WS 的登记并关掉（不碰后来居上的新连接）。 */
  private static abortConnect(ws: webSocket.WebSocket): boolean {
    if (CdpFetcher.ws === ws) {
      CdpFetcher.wsConnected = false;
      CdpFetcher.ws = null;
      CdpFetcher.connectedToHost = false;
    }
    ws.close().catch(() => {
      // 关不掉就算了
    });
    return false;
  }

  /** 列目标、挑页面、连 WebSocket、开 Network 域。 */
  private static async connect(referer: string, hostMode: boolean): Promise<boolean> {
    CdpFetcher.connectedController = CdpFetcher.currentController(hostMode);
    let ws: webSocket.WebSocket | null = null;
    try {
      const targets: CdpTarget[] = await CdpFetcher.listTargets();
      logInfo(`CDP 目标列表: ${targets.length} 个页面`);
      const target: CdpTarget | null = hostMode ?
        CdpFetcher.pickHostTarget(targets) : CdpFetcher.pickTarget(targets, referer);
      if (!target) {
        logWarn(hostMode ? 'CDP（宿主）：目标列表里没有宿主页' : 'CDP：没有可用的页面目标');
        const stale: webSocket.WebSocket | null = CdpFetcher.ws;
        if (stale) {
          return CdpFetcher.abortConnect(stale);
        }
        return false;
      }
      logInfo(`CDP 选目标: ${target.url.substring(0, 100)}`);
      ws = webSocket.createWebSocket();
      const sock: webSocket.WebSocket = ws;
      CdpFetcher.ws = sock;
      CdpFetcher.wsConnected = false;
      CdpFetcher.connectedToHost = false;
      // 先挂消息回调再连，避免漏掉早期事件。
      // r240：不以 err 为准——成功时 err 应为 undefined，但个别实现 err 非空会把消息误丢；
      // data 可能是字符串或 ArrayBuffer（二进制帧），都转文本再处理；极少数实现用 (data)
      // 单参数回调，此时 data 为 undefined、第一个参数就是消息本身（String(err) 兜底）。
      sock.on('message', (err: BusinessError, data: string | ArrayBuffer) => {
        let text: string = '';
        if (typeof data === 'string') {
          text = data;
        } else if (data instanceof ArrayBuffer) {
          text = new util.TextDecoder().decodeToString(new Uint8Array(data));
        } else {
          const maybe: string = String(err);
          if (maybe.length > 0 && maybe.charAt(0) === '{') {
            text = maybe;
          }
        }
        if (text.length > 0) {
          CdpFetcher.onWsMessage(text);
        }
      });
      sock.on('close', () => {
        if (CdpFetcher.ws !== sock) {
          return;
        }
        CdpFetcher.wsConnected = false;
        CdpFetcher.ws = null;
        CdpFetcher.connectedToHost = false;
        // r519：切换目标时的主动关闭不算断线，别把（本应为空的）等待者误杀
        if (!CdpFetcher.intentionalClose) {
          CdpFetcher.failAllPending(new Error('CDP 连接已断开'));
        }
      });
      sock.on('error', () => {
        if (CdpFetcher.ws !== sock) {
          return;
        }
        CdpFetcher.wsConnected = false;
        CdpFetcher.ws = null;
        CdpFetcher.connectedToHost = false;
        CdpFetcher.failAllPending(new Error('CDP 连接出错'));
      });
      // r240：等 WebSocket 真正打开（open 事件）再发命令。connect() 的 Promise 可能在
      // 握手完成前就兑现，立刻发命令会被静默丢掉（r239 日志：Network.enable 15 秒超时，
      // 响应从未到达）。open 已发过时 resolve 立刻兑现，不会死等。
      const openPromise: Promise<boolean> = new Promise<boolean>((resolve: (v: boolean) => void) => {
        sock.on('open', () => {
          resolve(true);
        });
        setTimeout(() => {
          resolve(false);
        }, 10000);
      });
      const connected: boolean = await sock.connect(target.wsUrl);
      if (!connected) {
        logWarn('CDP：WebSocket 连接失败');
        return CdpFetcher.abortConnect(sock);
      }
      const isOpen: boolean = await openPromise;
      if (!isOpen) {
        logWarn('CDP：WebSocket 未在 10 秒内打开');
        return CdpFetcher.abortConnect(sock);
      }
      if (CdpFetcher.ws !== sock ||
        CdpFetcher.connectedController !== CdpFetcher.currentController(hostMode)) {
        return CdpFetcher.abortConnect(sock);
      }
      logInfo('CDP WebSocket 已打开');
      CdpFetcher.wsConnected = true;
      CdpFetcher.connectedToHost = hostMode;
      await CdpFetcher.sendCommand('Network.enable', '');
      if (CdpFetcher.ws !== sock ||
        CdpFetcher.connectedController !== CdpFetcher.currentController(hostMode)) {
        return CdpFetcher.abortConnect(sock);
      }
      logInfo(`CDP 已连接: ${target.url.substring(0, 100)}`);
      return true;
    } catch (e) {
      logWarn(`CDP 连接失败: ${(e as Error).message}`);
      if (ws) {
        return CdpFetcher.abortConnect(ws);
      }
      return false;
    }
  }

  /** GET /json 列出 DevTools 目标（页面）。 */
  private static async listTargets(): Promise<CdpTarget[]> {
    if (CdpFetcher.cdpEndpointDown()) {
      throw new Error('CDP端点熔断中 timeout');
    }
    if (CdpFetcher.endpointFailStreak >= 3) {
      // 半开：熔断期满重注册调试访问再探（端点可能需 Web 创建后重开）
      try {
        CdpFetcher.reenableDebugging('熔断期满半开');
      } catch (e) { /* 忽略，探活结果为准 */ }
    }
    const request: http.HttpRequest = http.createHttp();
    // r538 诊断（只记日志、不改连接行为）：r537pre 真机出现整轮 CDP 在
    // listTargets 这步超时（端点不应答），而连接路径代码与 406 逐字一致、
    // 无从定位是端点未起还是请求被挂。失败时把阶段/耗时/错误码记全，
    // 下一轮日志能直接判读；成功不记（避免刷屏，自检处单独记）。
    const startedAt: number = Date.now();
    try {
      const response: http.HttpResponse = await request.request(
        `http://127.0.0.1:${CdpFetcher.cdpPort()}/json`, {
          method: http.RequestMethod.GET,
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 1500,
          readTimeout: 1500
        });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const targets: CdpTarget[] = CdpFetcher.parseTargets(response.result as string);
      CdpFetcher.noteCdpSuccess();
      return targets;
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      logWarn(`CDP 诊断：listTargets 失败（用时 ${Date.now() - startedAt}ms，错误码 ${be.code}，${be.message}）`);
      CdpFetcher.noteCdpFailure();
      throw new Error(be.message);
    } finally {
      request.destroy();
    }
  }

  /**
   * r538 诊断：启动后自检 DevTools 端点是否应答（EntryAbility 在 enableDebugging 后调）。
   * r592：冷启动竞态——setWebDebuggingAccess 后内核初始化端点偶发晚于首次自检点，
   * 单次失败易误判成「端点没起来」。改为失败后隔 2s、4s 各重试一次（共 3 次），
   * 任一成功即停；仍全失败才下结论。只改诊断探测、不改任何连接行为。
   */
  static selfCheckDelayed(): void {
    setTimeout(() => {
      CdpFetcher.selfCheckOnce(1, 9);
    }, 4000);
  }

  /** r592：自检单次探测；失败按 2s/4s 递增重试，成功即止。 */
  private static selfCheckOnce(attempt: number, maxAttempt: number): void {
    const startedAt: number = Date.now();
    CdpFetcher.listTargets()
      .then((targets: CdpTarget[]) => {
        logInfo(`CDP 自检：端点应答正常（第 ${attempt}/${maxAttempt} 次，${targets.length} 个目标，用时 ${Date.now() - startedAt}ms）`);
      })
      .catch((e: Error) => {
        const elapsed: number = Date.now() - startedAt;
        if (attempt < maxAttempt) {
          const delay: number = attempt % 3 === 0 ? 1000 : 2000;
          logWarn(`CDP 自检：第 ${attempt}/${maxAttempt} 次不应答（用时 ${elapsed}ms），${delay}ms 后重试`);
          setTimeout(() => {
            CdpFetcher.selfCheckOnce(attempt + 1, maxAttempt);
          }, delay);
        } else {
          logWarn(`CDP 自检：连续 ${maxAttempt} 次不应答（末次用时 ${elapsed}ms，${e.message}）——本进程 DevTools 端点可能未起来，CDP 各级会连不上，先强停应用重开再试`);
        }
      });
  }

  /** /json 是 [{type,url,webSocketDebuggerUrl,...}]，手工扫描对象提字段（不用 JSON.parse；
   * 对象里可能嵌套/带花括号字符串，按字符串状态+深度切分，别被正则截断）。 */
  private static parseTargets(json: string): CdpTarget[] {
    const targets: CdpTarget[] = [];
    let depth: number = 0;
    let inStr: boolean = false;
    let escaped: boolean = false;
    let objStart: number = -1;
    for (let i: number = 0; i < json.length; i++) {
      const ch: string = json.charAt(i);
      if (inStr) {
        if (escaped) {
          escaped = false;
        } else if (ch === '\\') {
          escaped = true;
        } else if (ch === '"') {
          inStr = false;
        }
        continue;
      }
      if (ch === '"') {
        inStr = true;
      } else if (ch === '{') {
        if (depth === 0) {
          objStart = i;
        }
        depth++;
      } else if (ch === '}') {
        depth--;
        if (depth === 0 && objStart >= 0) {
          const obj: string = json.substring(objStart, i + 1);
          objStart = -1;
          if (CdpFetcher.extractString(obj, 'type') !== 'page') {
            continue;
          }
          const url: string = CdpFetcher.extractString(obj, 'url');
          const wsUrl: string = CdpFetcher.extractString(obj, 'webSocketDebuggerUrl');
          if (url.length > 0 && wsUrl.length > 0) {
            targets.push({ url: url, wsUrl: wsUrl });
          }
        } else if (depth < 0) {
          depth = 0;
          objStart = -1;
        }
      }
    }
    return targets;
  }

  /**
   * 挑目标：优先与 Referer 同 host 的页面（就是主 WebView 正在看的视频页，
   * 页面 fetch 的 Referer 才对）；没有就取第一个页面。
   * r519：带 #odh518 标记的是宿主页，浏览器页模式一律跳过——宿主页与浏览器
   * 页可能同开一个视频页（URL 只差片段），按域名匹配会误连宿主。
   */
  private static pickTarget(targets: CdpTarget[], referer: string): CdpTarget | null {
    if (targets.length === 0) {
      return null;
    }
    const host: string = CdpFetcher.hostOfUrl(referer);
    if (host.length > 0) {
      for (let i: number = 0; i < targets.length; i++) {
        if (targets[i].url.indexOf(SniffHost.URL_MARK) >= 0) {
          continue;
        }
        if (CdpFetcher.hostOfUrl(targets[i].url) === host) {
          return targets[i];
        }
      }
    }
    for (let i: number = 0; i < targets.length; i++) {
      if (targets[i].url.indexOf(SniffHost.URL_MARK) < 0) {
        return targets[i];
      }
    }
    return null;
  }

  /**
   * r519：挑宿主目标——先认 URL 里的 #odh518 片段标记；没有标记时退而认
   * 「与宿主当前页 URL 去片段后相同」的那个目标；标记/同路径目标多个时
   * 拒绝连接（分不清哪个是宿主就不许误连），都没有返回 null。
   */
  private static pickHostTarget(targets: CdpTarget[]): CdpTarget | null {
    let marked: CdpTarget | null = null;
    for (let i: number = 0; i < targets.length; i++) {
      if (targets[i].url.indexOf(SniffHost.URL_MARK) >= 0) {
        if (marked !== null) {
          logWarn('CDP：发现多个宿主标记目标，拒绝连接');
          return null;
        }
        marked = targets[i];
      }
    }
    if (marked !== null) {
      logInfo('CDP（宿主）：目标已锁定（URL 片段标记）');
      return marked;
    }
    const cur: string = SniffHost.currentUrl();
    if (cur.length > 0) {
      const bare: string = CdpFetcher.stripQuery(cur);
      const same: CdpTarget[] = [];
      for (let i: number = 0; i < targets.length; i++) {
        if (CdpFetcher.stripQuery(targets[i].url) === bare) {
          same.push(targets[i]);
        }
      }
      if (same.length > 1) {
        logWarn('CDP：宿主标记缺失且同路径目标多个，拒绝连接');
        return null;
      }
      if (same.length === 1) {
        logInfo('CDP（宿主）：目标已锁定（当前页 URL 对照）');
        return same[0];
      }
    }
    return null;
  }

  /** 发一条 CDP 命令，等结果（整条 JSON 消息原样回给调用方，由调用方提字段）。 */
  private static sendCommand(method: string, paramsJson: string): Promise<string> {
    return new Promise<string>((resolve: (resultJson: string) => void,
      reject: (err: Error) => void) => {
      const ws: webSocket.WebSocket | null = CdpFetcher.ws;
      if (!ws || !CdpFetcher.wsConnected) {
        reject(new Error('CDP 未连接'));
        return;
      }
      const id: number = CdpFetcher.nextMsgId++;
      const timer: number = setTimeout(() => {
        CdpFetcher.pendingCommands.delete(id);
        reject(new Error(`CDP 命令超时: ${method}`));
      }, CdpFetcher.CMD_TIMEOUT_MS);
      CdpFetcher.pendingCommands.set(id, { resolve, reject, timer });
      const msg: string = paramsJson.length > 0 ?
        `{"id":${id},"method":"${method}","params":${paramsJson}}` :
        `{"id":${id},"method":"${method}"}`;
      ws.send(msg).then((sent: boolean) => {
        if (!sent) {
          const p: PendingCommand | undefined = CdpFetcher.pendingCommands.get(id);
          if (p) {
            CdpFetcher.pendingCommands.delete(id);
            clearTimeout(p.timer);
            p.reject(new Error(`CDP 发送失败: ${method}`));
          }
        }
      }).catch((e: Error) => {
        const p: PendingCommand | undefined = CdpFetcher.pendingCommands.get(id);
        if (p) {
          CdpFetcher.pendingCommands.delete(id);
          clearTimeout(p.timer);
          p.reject(e);
        }
      });
    });
  }

  /** WebSocket 消息分发：Network 事件走事件处理，带 id 的走命令结果。 */
  private static onWsMessage(data: string): void {
    // r240 诊断：前 5 条消息记下来（确认消息到底有没有到达、长什么样）。
    if (CdpFetcher.msgLogCount < 5) {
      CdpFetcher.msgLogCount++;
      logInfo(`CDP 收到消息 #${CdpFetcher.msgLogCount}: ${data.substring(0, 150)}`);
    }
    if (data.indexOf('"method":"Network.responseReceived"') >= 0) {
      CdpFetcher.onResponseReceived(data);
      return;
    }
    // r246：ExtraInfo 必须先判——它的 method 名以 requestWillBeSent 开头，不先判会被
    // 当成 requestWillBeSent 误路由（ExtraInfo 里没有 url 字段，对不上任何待取流）。
    if (data.indexOf('"method":"Network.requestWillBeSentExtraInfo"') >= 0) {
      CdpFetcher.onRequestExtraInfo(data);
      return;
    }
    if (data.indexOf('"method":"Network.requestWillBeSent"') >= 0) {
      CdpFetcher.onRequestWillBeSent(data);
      return;
    }
    if (data.indexOf('"method":"Network.loadingFinished"') >= 0) {
      CdpFetcher.onLoadingFinished(data);
      return;
    }
    if (data.indexOf('"method":"Network.loadingFailed"') >= 0) {
      CdpFetcher.onLoadingFailed(data);
      return;
    }
    if (data.indexOf('"id":') >= 0) {
      const id: number = CdpFetcher.extractNumber(data, 'id');
      const cmd: PendingCommand | undefined = CdpFetcher.pendingCommands.get(id);
      if (!cmd) {
        return;
      }
      CdpFetcher.pendingCommands.delete(id);
      clearTimeout(cmd.timer);
      if (data.indexOf('"error"') >= 0) {
        cmd.reject(new Error(`CDP 命令出错: ${CdpFetcher.extractString(data, 'message')}`));
        return;
      }
      cmd.resolve(data);
    }
  }

  /**
   * 请求发出前就把 requestId 和待取流对上。只认精确 URL（request.url 或重定向的
   * redirectResponse.url 与登记的 URL 完全相同），只对上自己触发的那次 fetch；
   * 播放器自己拉同一条 .m3u8（签名不同）不会对上。重定向链上多个 requestId
   * 都绑定到同一条取流（boundIds），任一存活就不判死。
   */
  private static onRequestWillBeSent(data: string): void {
    const requestId: string = CdpFetcher.extractString(data, 'requestId');
    const url: string = CdpFetcher.extractString(data, 'url');
    const redirectUrl: string = CdpFetcher.extractRedirectUrl(data);
    if (requestId.length === 0 || (url.length === 0 && redirectUrl.length === 0)) {
      return;
    }
    if (CdpFetcher.pendingByRequestId.has(requestId)) {
      return;
    }
    let pendingUrl: string = CdpFetcher.findPendingUrl(url);
    if (pendingUrl.length === 0 && redirectUrl.length > 0) {
      pendingUrl = CdpFetcher.findPendingUrl(redirectUrl);
    }
    if (pendingUrl.length === 0) {
      return;
    }
    const p: PendingFetch | undefined = CdpFetcher.pendingFetches.get(pendingUrl);
    if (!p || p.boundIds.indexOf(requestId) >= 0) {
      return;
    }
    const bound: string | undefined = CdpFetcher.pendingByRequestId.get(requestId);
    if (bound !== undefined && bound !== pendingUrl) {
      return;
    }
    p.boundIds.push(requestId);
    CdpFetcher.pendingByRequestId.set(requestId, pendingUrl);
    if (p.graceTimer >= 0) {
      clearTimeout(p.graceTimer);
      p.graceTimer = -1;
    }
  }

  /**
   * r246 诊断：ExtraInfo 里带真实请求头，记下我方请求实际发出的 Referer，确认
   * setExtraHTTPHeaders 到底有没有把 Referer 改成嵌套页地址。只记对上待取流的那次请求。
   * （之前 ExtraInfo 被误路由到 onRequestWillBeSent，白白丢了请求头。）
   */
  private static onRequestExtraInfo(data: string): void {
    const requestId: string = CdpFetcher.extractString(data, 'requestId');
    if (requestId.length === 0) {
      return;
    }
    if (!CdpFetcher.pendingByRequestId.has(requestId)) {
      return;
    }
    const referer: string = CdpFetcher.extractString(data, 'referer');
    logInfo(`CDP 请求头 Referer: ${referer.length > 0 ? referer.substring(0, 120) : '(无)'}`);
  }

  /** 去掉 URL 的查询串与锚点，只剩 scheme://host/path。 */
  private static stripQuery(u: string): string {
    let end: number = u.length;
    const q: number = u.indexOf('?');
    if (q >= 0 && q < end) {
      end = q;
    }
    const h: number = u.indexOf('#');
    if (h >= 0 && h < end) {
      end = h;
    }
    return u.substring(0, end);
  }

  /** 从 requestWillBeSent 里提 redirectResponse.url（没有重定向就返回空串）。 */
  private static extractRedirectUrl(data: string): string {
    const m: RegExpExecArray | null =
      /"redirectResponse":\s*\{[^}]*"url":\s*"((?:[^"\\]|\\.)*)"/.exec(data);
    if (!m) {
      return '';
    }
    return m[1];
  }

  /** 在待取流里找 URL 对应的那条（只认精确相同），找不到返回空串。 */
  private static findPendingUrl(url: string): string {
    return CdpFetcher.pendingFetches.has(url) ? url : '';
  }

  /**
   * 响应头到了：3xx 是重定向、等最终响应；>=400/HTML/不完整 206 记死因
   * （noteDead，grace 内无新绑定才失败）；2xx 记下状态/mime/Content-Range，
   * 等 loadingFinished 后取正文。
   */
  private static onResponseReceived(data: string): void {
    const requestId: string = CdpFetcher.extractString(data, 'requestId');
    const url: string = CdpFetcher.extractString(data, 'url');
    const status: number = CdpFetcher.extractNumber(data, 'status');
    if (requestId.length === 0 || url.length === 0) {
      return;
    }
    // r545：清单捕获旁观登记（与在途取流对账互不影响，先于下面的早退）
    CdpFetcher.captureOnResponse(requestId, url, status,
      CdpFetcher.extractString(data, 'mimeType'));
    if ((status < 200 || status >= 300) && status < 400) {
      return;
    }
    let pendingUrl: string | undefined = CdpFetcher.pendingByRequestId.get(requestId);
    if (!pendingUrl) {
      const found: string = CdpFetcher.findPendingUrl(url);
      if (found.length > 0) {
        pendingUrl = found;
      }
    }
    if (!pendingUrl) {
      return;
    }
    const p: PendingFetch | undefined = CdpFetcher.pendingFetches.get(pendingUrl);
    if (!p) {
      return;
    }
    if (p.requestId.length > 0 && p.requestId !== requestId &&
      p.boundIds.indexOf(requestId) < 0) {
      return;
    }
    if (p.boundIds.indexOf(requestId) < 0) {
      p.boundIds.push(requestId);
      CdpFetcher.pendingByRequestId.set(requestId, pendingUrl);
      if (p.graceTimer >= 0) {
        clearTimeout(p.graceTimer);
        p.graceTimer = -1;
      }
    }
    const mimeType: string = CdpFetcher.extractString(data, 'mimeType').toLowerCase();
    const contentRange: string = CdpFetcher.extractContentRange(data);
    if (status >= 400) {
      CdpFetcher.noteDead(pendingUrl, requestId, `CDP 响应 HTTP 错误: ${status}`);
      return;
    }
    if (mimeType.indexOf('text/html') >= 0 ||
      mimeType.indexOf('application/xhtml+xml') >= 0) {
      CdpFetcher.noteDead(pendingUrl, requestId, `CDP 取流返回 HTML 响应: ${mimeType}`);
      return;
    }
    if (status === 206 && !CdpFetcher.isCompleteContentRange(contentRange)) {
      CdpFetcher.noteDead(pendingUrl, requestId,
        `CDP 取流返回不完整 206 响应: ${contentRange}`);
      return;
    }
    if (p.requestId.length === 0) {
      p.requestId = requestId;
    }
    p.status = status;
    p.mimeType = mimeType;
    p.contentRange = contentRange;
    logInfo(`CDP 响应已记录: ${pendingUrl.substring(0, 80)} 状态=${status}`);
  }

  /** 响应体已就绪：调 Network.getResponseBody 取回并兑现（空正文/HTML 中间页判失败）。 */
  private static onLoadingFinished(data: string): void {
    const requestId: string = CdpFetcher.extractString(data, 'requestId');
    if (requestId.length === 0) {
      return;
    }
    // r545：清单捕获的候选就绪处理（不依赖在途取流对账，先于下面的早退）
    CdpFetcher.captureOnFinished(requestId);
    const url: string | undefined = CdpFetcher.pendingByRequestId.get(requestId);
    if (!url) {
      return;
    }
    const p: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
    if (!p) {
      return;
    }
    if (p.requestId === requestId && (p.status < 200 || p.status >= 300) &&
      p.boundIds.indexOf(requestId) >= 0) {
      CdpFetcher.noteDead(url, requestId, 'CDP 最终响应非 2xx');
      return;
    }
    CdpFetcher.sendCommand('Network.getResponseBody',
      `{"requestId":${JSON.stringify(requestId)}}`)
      .then((msg: string) => {
        const pending: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
        if (!pending || pending.requestId !== requestId) {
          return;
        }
        const base64: boolean = CdpFetcher.extractBool(msg, 'base64Encoded');
        const body: string = CdpFetcher.extractString(msg, 'body');
        if (body.length === 0) {
          CdpFetcher.failPending(url, new Error('CDP 取流正文为空'), pending);
          return;
        }
        try {
          const buf: ArrayBuffer = CdpFetcher.decodeBody(body, base64);
          if (buf.byteLength === 0) {
            CdpFetcher.failPending(url, new Error('CDP 取流正文为空'), pending);
            return;
          }
          if (CdpFetcher.isHtmlBody(buf)) {
            CdpFetcher.failPending(url, new Error('CDP 取流正文为 HTML 中间页'), pending);
            return;
          }
          CdpFetcher.pendingFetches.delete(url);
          for (let i: number = 0; i < pending.boundIds.length; i++) {
            if (CdpFetcher.pendingByRequestId.get(pending.boundIds[i]) === url) {
              CdpFetcher.pendingByRequestId.delete(pending.boundIds[i]);
            }
          }
          pending.boundIds.length = 0;
          if (pending.graceTimer >= 0) {
            clearTimeout(pending.graceTimer);
            pending.graceTimer = -1;
          }
          clearTimeout(pending.timer);
          logInfo(`CDP 取流成功: ${url.substring(0, 100)} ${buf.byteLength} 字节`);
          pending.resolve(buf);
        } catch (e) {
          CdpFetcher.failPending(url, e as Error, pending);
        }
      })
      .catch((e: Error) => {
        const pending: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
        if (!pending || pending.requestId !== requestId) {
          return;
        }
        CdpFetcher.failPending(url, new Error(`CDP 取响应体失败: ${e.message}`), pending);
      });
  }

  /** 请求在网络层失败（DNS/连接被掐等）：记死因，grace 内无新绑定才失败。 */
  private static onLoadingFailed(data: string): void {
    const requestId: string = CdpFetcher.extractString(data, 'requestId');
    if (requestId.length === 0) {
      return;
    }
    // r545：清单捕获的候选失败就摘掉，别等它就绪
    const cap: PlaylistCaptureWaiter | null = CdpFetcher.playlistCapture;
    if (cap) {
      cap.candidates.delete(requestId);
    }
    const url: string | undefined = CdpFetcher.pendingByRequestId.get(requestId);
    if (!url) {
      return;
    }
    const p: PendingFetch | undefined = CdpFetcher.pendingFetches.get(url);
    if (!p || p.boundIds.indexOf(requestId) < 0) {
      return;
    }
    const errText: string = CdpFetcher.extractString(data, 'errorText');
    // r242 诊断：blockedReason 说明到底为什么失败（csp / subresource-filter / other…），
    // canceled 说明是不是被取消。没有它，ERR_FAILED 只是一个笼统的代号。
    const canceled: boolean = CdpFetcher.extractBool(data, 'canceled');
    const blockedReason: string = CdpFetcher.extractString(data, 'blockedReason');
    const reason: string = blockedReason.length > 0 ? ` 原因=${blockedReason}` : '';
    const cancelMark: string = canceled ? ' 已取消' : '';
    CdpFetcher.noteDead(url, requestId,
      `CDP 加载失败: ${errText.length > 0 ? errText : '网络错误'}${reason}${cancelMark}`);
  }

  /** getResponseBody 的正文：base64 解码，或 JSON 转义文本还原原始字节。
   * r569：base64Encoded=false 时正文是浏览器按 windows-1252 解码原始字节
   * 的字符串，含 CP1252 特殊码点/高位字节时逐字逆映射（encodeCp1252Block）；
   * 出现 CP1252 表达不了的码点说明正文是真 Unicode 文本，按 UTF-8 编码。 */
  private static decodeBody(body: string, base64Encoded: boolean): ArrayBuffer {
    if (base64Encoded) {
      if (body.length === 0) {
        return new ArrayBuffer(0);
      }
      const u8: Uint8Array = new util.Base64Helper().decodeSync(body);
      if (u8.byteOffset === 0 && u8.byteLength === u8.buffer.byteLength) {
        return u8.buffer;
      }
      return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
    }
    const text: string = unescapeJsonString(body);
    if (text.length === 0) {
      return new ArrayBuffer(0);
    }
    for (let i: number = 0; i < text.length; i++) {
      const code: number = text.charCodeAt(i);
      if (code > 0xFF && !CdpFetcher.isCp1252Special(code)) {
        const u8: Uint8Array = new util.TextEncoder().encodeInto(text);
        return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
      }
    }
    return encodeCp1252Block(text);
  }

  /** CP1252 高位区特殊码点（0x80–0x9F 字节映射出的 Unicode 码点集）。 */
  private static isCp1252Special(code: number): boolean {
    return code === 0x20AC || code === 0x201A || code === 0x0192 || code === 0x201E ||
      code === 0x2026 || code === 0x2020 || code === 0x2021 || code === 0x02C6 ||
      code === 0x2030 || code === 0x0160 || code === 0x2039 || code === 0x0152 ||
      code === 0x017D || code === 0x2018 || code === 0x2019 || code === 0x201C ||
      code === 0x201D || code === 0x2022 || code === 0x2013 || code === 0x2014 ||
      code === 0x02DC || code === 0x2122 || code === 0x0161 || code === 0x203A ||
      code === 0x0153 || code === 0x017E || code === 0x0178;
  }

  /** 正文是不是 HTML 中间页（跳过 BOM/空白后以 doctype/html/head/body/title/xml+html 开头）。 */
  private static isHtmlBody(buf: ArrayBuffer): boolean {
    const bytes: Uint8Array = new Uint8Array(buf);
    let i: number = 0;
    if (bytes.length >= 3 && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
      i = 3;
    }
    while (i < bytes.length &&
      (bytes[i] === 0x20 || (bytes[i] >= 0x09 && bytes[i] <= 0x0D))) {
      i++;
    }
    if (i >= bytes.length || bytes[i] !== 0x3C) {
      return false;
    }
    const end: number = Math.min(bytes.length, i + 512);
    let head: string = '';
    for (let j: number = i; j < end; j++) {
      head += String.fromCharCode(bytes[j]);
    }
    const lower: string = head.toLowerCase();
    if (/^<!doctype\s+html(?:[\s>]|$)/.test(lower) ||
      /^<(?:html|head|body|title)(?:[\s/>]|$)/.test(lower)) {
      return true;
    }
    return lower.startsWith('<?xml') && /<html(?:[\s/>]|$)/.test(lower);
  }

  /** 主清单里有没有变体 URI 行（#EXT-X-STREAM-INF 后跟非 # 的地址行）。 */
  private static hasVariantUri(text: string): boolean {
    const lines: string[] = text.split('\n');
    for (let i: number = 0; i < lines.length; i++) {
      if (lines[i].trim().startsWith('#EXT-X-STREAM-INF')) {
        for (let j: number = i + 1; j < lines.length; j++) {
          const line: string = lines[j].trim();
          if (line.length === 0) {
            continue;
          }
          if (!line.startsWith('#')) {
            return true;
          }
          break;
        }
      }
    }
    return false;
  }

  /**
   * 媒体清单是不是可疑的广告/预览片：URL 带广告标记，或带 ENDLIST 且
   * #EXTINF 总时长不足 20 秒（无 ENDLIST 的直播清单不算可疑）。
   */
  private static isSuspectMediaPlaylist(url: string, text: string): boolean {
    const lower: string = url.toLowerCase();
    const markers: string[] = ['/ads/', '/ad/', 'advert', 'preroll', 'midroll',
      'outstream', 'vast', 'vpaid', 'preview', 'trailer', 'sample', '/audio/',
      'audio-only'];
    for (let i: number = 0; i < markers.length; i++) {
      if (lower.indexOf(markers[i]) >= 0) {
        return true;
      }
    }
    if (text.indexOf('#EXT-X-ENDLIST') < 0) {
      return false;
    }
    let total: number = 0;
    const lines: string[] = text.split('\n');
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (line.startsWith('#EXTINF:')) {
        const dur: number = parseFloat(line.substring(8));
        if (isFinite(dur) && dur > 0) {
          total += dur;
          if (total >= 20) {
            return false;
          }
        }
      }
    }
    return total > 0 && total < 20;
  }

  /** URL 的 host（小写，剥 userinfo/端口，IPv6 保留括号），解析不了返回 ''。 */
  private static hostOfUrl(u: string): string {
    const schemeEnd: number = u.indexOf('://');
    if (schemeEnd < 0) {
      return '';
    }
    let authority: string = u.substring(schemeEnd + 3);
    const ends: string[] = ['/', '?', '#'];
    let end: number = authority.length;
    for (let i: number = 0; i < ends.length; i++) {
      const idx: number = authority.indexOf(ends[i]);
      if (idx >= 0 && idx < end) {
        end = idx;
      }
    }
    authority = authority.substring(0, end);
    const at: number = authority.lastIndexOf('@');
    if (at >= 0) {
      authority = authority.substring(at + 1);
    }
    if (authority.startsWith('[')) {
      const close: number = authority.indexOf(']');
      if (close > 1) {
        return authority.substring(0, close + 1).toLowerCase();
      }
      return '';
    }
    const colon: number = authority.indexOf(':');
    if (colon >= 0) {
      authority = authority.substring(0, colon);
    }
    return authority.toLowerCase();
  }

  /** 从 responseReceived 的 headers 对象里提 Content-Range（没有返回 ''）。 */
  private static extractContentRange(data: string): string {
    const m: RegExpExecArray | null =
      /"headers"\s*:\s*(\{(?:[^{}"]|"(?:[^"\\]|\\.)*")*\})/.exec(data);
    if (!m) {
      return '';
    }
    const headers: string = m[1];
    const lower: string = CdpFetcher.extractString(headers, 'content-range');
    if (lower.length > 0) {
      return lower;
    }
    return CdpFetcher.extractString(headers, 'Content-Range');
  }

  /** Content-Range 是不是完整单段（bytes 0-(total-1)/total）。 */
  private static isCompleteContentRange(contentRange: string): boolean {
    const m: RegExpExecArray | null =
      /^bytes\s+0-([0-9]+)\/([0-9]+)$/i.exec(contentRange.trim());
    if (!m) {
      return false;
    }
    const end: number = Number(m[1]);
    const total: number = Number(m[2]);
    return Number.isSafeInteger(end) && Number.isSafeInteger(total) &&
      total > 0 && end === total - 1;
  }

  /** 从 JSON 文本里提一个字符串字段的值（处理 \" \\ 等转义）。 */
  private static extractString(json: string, key: string): string {
    const pattern: string = '"' + key + '":\\s*"((?:[^"\\\\]|\\\\.)*)"';
    const re: RegExp = new RegExp(pattern);
    const m: RegExpExecArray | null = re.exec(json);
    return m ? m[1] : '';
  }

  /** 从 JSON 文本里提一个整数字段的值，提不到返回 -1。 */
  private static extractNumber(json: string, key: string): number {
    const pattern: string = '"' + key + '":\\s*(-?\\d+)';
    const re: RegExp = new RegExp(pattern);
    const m: RegExpExecArray | null = re.exec(json);
    return m ? parseInt(m[1], 10) : -1;
  }

  /** 从 JSON 文本里提一个布尔字段（只认 true）。 */
  private static extractBool(json: string, key: string): boolean {
    return json.indexOf('"' + key + '":true') >= 0;
  }
}
