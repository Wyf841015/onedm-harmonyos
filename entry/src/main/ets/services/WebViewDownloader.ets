/**
 * WebView 下载器（r229/r751）：用浏览器自身的下载机制拉文件。
 *
 * 背景：CDN（Cloudflare）按 TLS 指纹拦非浏览器客户端——原生 @ohos.net.http 403、
 * FFmpeg/OpenSSL 也 403。只有真浏览器（WebView/ArkWeb）的指纹能过。
 * 但 WebView 的 fetch 拉 .ts 分片又被 CORS 拦（CDN 只给 .m3u8 发 CORS 头，不给 .ts 发）。
 * 浏览器“下载”不走 CORS（CORS 只拦 fetch/XHR，不拦导航/下载），所以用浏览器自身的
 * 下载机制拉 .ts 分片：走浏览器自己的网络栈（指纹能过 Cloudflare），又不触发 CORS。
 * 触发方式是页面内隐藏 iframe 导航到带标记的地址（markerUrl，片段里加
 * onedm-dl-<frameId>）：startDownload 不带 Referer 会被 CDN 403，编程式锚点
 * 点击在 ArkWeb 里只导航不下载；iframe 导航是真实浏览器导航（指纹 + Referer
 * + Cookie 全是浏览器的），二进制内容浏览器认不出就触发下载，delegate 按
 * markerUrl 认领后 item.start(targetPath) 指定落点。清单（文本）不走这里，
 * 导航取流见 NavWebFetcher。
 *
 * r516：iframe 导航对浏览器可直接显示的内容类型（伪装的 .css/.svg/.webp 等）
 * 不产生下载、onBeforeDownload 永不触发，加 30 秒未触发看门狗快速失败。
 *
 * r751（593 审查带回）：
 * - 超时隔离：超时时真正 cancel 已启动的下载项并登记 stale 计数，同 URL
 *   在隔离期内重试直接快速失败；旧下载的迟到 updated/finish/failed 回调
 *   按 guid 核对归属，guid 不符只消费 stale 计数、绝不结算新任务。
 * - 同 URL 不同目标路径不再合并：串行排队（queueTail），各自落到各自
 *   目标；同目标才合并，且进度回调维护独立订阅列表不互相覆盖。
 * - 无标记的同 URL 下载项先暂存 1 秒（holdPendingItem）：等带标记的
 *   本服务下载项到达再认领，避免把用户自己点的同 URL 下载抢走；
 *   标记项先到则暂存项按用户下载放行。
 * - 完成先校验落盘文件（非空、头部不是 HTML 中间页）才结算成功。
 *
 * 注意：delegate 是挂在 WebViewController 上的全局回调，onBeforeDownload 会收到
 * 应用里所有的浏览器下载（包括用户在页面上点的下载链接）。不是本服务发起的，
 * 按默认下载目录 + 建议文件名起一个（不拦截、不丢弃），避免改掉用户正常下载的行为。
 */
import webview from '@ohos.web.webview';
import fs from '@ohos.file.fs';
import { WebViewFetcher } from './WebViewFetcher';
import { logInfo, logWarn } from '../utils/Logger';
import { isWebViewUnavailableError, makeWebViewUnavailableError } from '../utils/HttpClient';
import { readFully } from '../utils/FsIo';

interface PendingDownload {
  url: string;
  /** 带 onedm-dl 标记片段的触发地址，delegate 靠它确切认领本服务的下载项 */
  markerUrl: string;
  /** 无标记同 URL 下载项暂存（等标记项，1 秒后仍无标记才认领它） */
  heldItem: webview.WebDownloadItem | null;
  heldTimer: number;
  targetPath: string;
  resolve: (path: string) => void;
  reject: (err: Error) => void;
  timer: number;
  received: number;
  /** 独立进度订阅列表：同目标合并的每个调用方各一份，不互相覆盖 */
  progressListeners: Array<(received: number) => void>;
  /** 页面里给这次下载建的隐藏 iframe id（下载结束/失败/超时后删掉）。 */
  frameId: string;
  /** onBeforeDownload 已认领（下载真的开始了）。 */
  started: boolean;
  /** 未触发看门狗的定时器 id（认领/结算时清掉）。 */
  watchdog: number;
  /** 已认领的下载项（超时要真正 cancel 它） */
  item: webview.WebDownloadItem | null;
  /** 已认领下载项的 guid，迟到回调按它核对归属 */
  guid: string;
  /** 发起下载时的 controller（删 iframe 用它，不用后来换上的） */
  controller: webview.WebviewController | null;
  /** 本次下载结算（成功/失败）时兑现，同 URL 排队靠它串行 */
  done: Promise<void>;
  doneResolve: () => void;
}

/** 超时隔离登记：旧下载可能迟到的终局回调数 + 超时时刻 */
interface StaleEntry {
  count: number;
  timedOutAt: number;
}

export class WebViewDownloader {
  /** delegate 挂在哪个 controller 上（controller 换了要重挂）。 */
  private static delegateController: webview.WebviewController | null = null;
  /** 待完成的下载（按原始 URL 索引）。 */
  private static pending: Map<string, PendingDownload> =
    new Map<string, PendingDownload>();
  /** 非本服务发起的下载默认落到这里（随最近一次目标路径目录更新）。 */
  private static defaultDir: string = '';
  private static readonly TIMEOUT_MS: number = 90000;
  /** 超时隔离期：与单次超时同长，期内同 URL 重试快速失败、迟到回调只消费计数 */
  private static readonly STALE_TTL_MS: number = WebViewDownloader.TIMEOUT_MS;
  private static stale: Map<string, StaleEntry> = new Map<string, StaleEntry>();
  /** 已主动 cancel 的下载项 guid（其回调直接再 cancel/忽略，防误结算） */
  private static cancelledGuids: Map<string, number> = new Map<string, number>();
  /** 触发后多久没被 onBeforeDownload 认领就算“未触发”（真实下载的
   * 认领发生在响应头到达时，实测 1 秒量级；30 秒留足慢源站余量）。 */
  private static readonly TRIGGER_WATCHDOG_MS: number = 30000;
  /** 隐藏 iframe id 序号（分片并发下，每个下载用独立 iframe）。 */
  private static frameSeq: number = 0;
  /** 同 URL 不同目标的串行队列尾（按 URL 索引，值为队尾完成承诺） */
  private static queueTail: Map<string, Promise<void>> =
    new Map<string, Promise<void>>();
  /** 排队轮到自己时重入 download 的放行标记（同步执行器内消费） */
  private static queueBypass: Set<string> = new Set<string>();

  private static guidOf(item: webview.WebDownloadItem): string {
    try {
      return item.getGuid() || '';
    } catch (e) {
      return '';
    }
  }

  /** 登记已 cancel 的 guid，上限 1024 条淘汰最旧，防无限积累。 */
  private static rememberCancelled(guid: string): void {
    if (guid.length === 0) {
      return;
    }
    WebViewDownloader.cancelledGuids.set(guid, Date.now());
    while (WebViewDownloader.cancelledGuids.size > 1024) {
      let oldest: string = '';
      WebViewDownloader.cancelledGuids.forEach(
        (_at: number, guid: string): void => {
          if (oldest.length === 0) {
            oldest = guid;
          }
        });
      if (oldest.length === 0) {
        break;
      }
      WebViewDownloader.cancelledGuids.delete(oldest);
    }
  }

  /** 确保 delegate 已挂到当前 controller 上（只挂一次；controller 换了重挂）。 */
  private static ensureDelegate(): boolean {
    const c: webview.WebviewController | null = WebViewFetcher.getWebController();
    if (!c) {
      return false;
    }
    if (WebViewDownloader.delegateController === c) {
      return true;
    }
    try {
      const delegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
      delegate.onBeforeDownload((item: webview.WebDownloadItem): void => {
        const guid: string = WebViewDownloader.guidOf(item);
        if (guid.length > 0 && WebViewDownloader.cancelledGuids.has(guid)) {
          try {
            item.cancel();
          } catch (e) {
            // 已取消/已结束，忽略
          }
          return;
        }
        const url: string = item.getUrl();
        const p: PendingDownload | null = WebViewDownloader.findPending(url);
        if (p && p.started) {
          // 已认领过一个下载项，后来的同 URL 项不是我们的，按用户下载放行
          WebViewDownloader.startAsUserDownload(item);
          return;
        }
        if (p && url === p.markerUrl) {
          // 带标记 = 确切是本服务触发的：暂存的无标记项按用户下载放行
          const held: webview.WebDownloadItem | null =
            WebViewDownloader.takeHeldItem(p);
          if (held) {
            WebViewDownloader.startAsUserDownload(held);
          }
          WebViewDownloader.claimPending(p, item, guid);
          return;
        }
        if (p && url === p.url) {
          // 无标记同 URL：可能是标记被重定向剥掉的我们的项，也可能是
          // 用户自己点的。先暂存 1 秒等标记项，不抢。
          WebViewDownloader.holdPendingItem(p, item, guid);
          return;
        }
        WebViewDownloader.startAsUserDownload(item);
      });
      delegate.onDownloadUpdated((item: webview.WebDownloadItem): void => {
        const url: string = item.getUrl();
        const p: PendingDownload | null = WebViewDownloader.findPending(url);
        if (!p || !p.started) {
          return;
        }
        const guid: string = WebViewDownloader.guidOf(item);
        if (guid.length > 0 && p.guid.length > 0 && guid !== p.guid) {
          // 旧下载的迟到进度：只消费隔离计数，不动新任务进度
          WebViewDownloader.consumeStale(url);
          return;
        }
        try {
          const received: number = item.getReceivedBytes();
          if (received > p.received) {
            p.received = received;
            for (const listener of p.progressListeners) {
              try {
                listener(received);
              } catch (e) {
                // 单个订阅者异常不阻塞其他订阅者
              }
            }
          }
        } catch (e) {
          // 读不到进度不阻塞
        }
      });
      delegate.onDownloadFinish((item: webview.WebDownloadItem): void => {
        const guid: string = WebViewDownloader.guidOf(item);
        if (guid.length > 0) {
          WebViewDownloader.cancelledGuids.delete(guid);
        }
        const url: string = item.getUrl();
        const p: PendingDownload | null = WebViewDownloader.findPending(url);
        if (!p) {
          WebViewDownloader.consumeStaleForTerminal(url);
          return;
        }
        if (p.started && guid.length > 0 && p.guid.length > 0 && guid !== p.guid) {
          WebViewDownloader.consumeStale(url);
          return;
        }
        const invalid: string = WebViewDownloader.validateDownloadedFile(p.targetPath);
        if (invalid.length > 0) {
          WebViewDownloader.failPending(p.url,
            new Error(`下载文件校验失败：${invalid}`), false);
          return;
        }
        WebViewDownloader.pending.delete(p.url);
        WebViewDownloader.releaseHeldItem(p);
        clearTimeout(p.timer);
        clearTimeout(p.watchdog);
        WebViewDownloader.removeFrame(p.frameId, p.controller);
        p.doneResolve();
        logInfo(`WebView 下载完成: ${p.url} -> ${p.targetPath}`);
        p.resolve(p.targetPath);
      });
      delegate.onDownloadFailed((item: webview.WebDownloadItem): void => {
        const guid: string = WebViewDownloader.guidOf(item);
        if (guid.length > 0) {
          WebViewDownloader.cancelledGuids.delete(guid);
        }
        const url: string = item.getUrl();
        const p: PendingDownload | null = WebViewDownloader.findPending(url);
        if (!p) {
          WebViewDownloader.consumeStaleForTerminal(url);
          return;
        }
        if (p.started && guid.length > 0 && p.guid.length > 0 && guid !== p.guid) {
          WebViewDownloader.consumeStale(url);
          return;
        }
        let code: string = '';
        try {
          code = `${item.getLastErrorCode()}`;
        } catch (e) {
          code = '';
        }
        WebViewDownloader.failPending(p.url,
          new Error(`WebView 下载失败${code.length > 0 ? `（${code}）` : ''}`));
      });
      c.setDownloadDelegate(delegate);
      WebViewDownloader.delegateController = c;
      logInfo('WebView 下载 delegate 已挂上');
      return true;
    } catch (e) {
      logWarn(`WebView 下载 delegate 挂载失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 按原始 URL 或 markerUrl 找待完成下载。 */
  private static findPending(url: string): PendingDownload | null {
    const direct: PendingDownload | undefined = WebViewDownloader.pending.get(url);
    if (direct) {
      return direct;
    }
    let found: PendingDownload | null = null;
    WebViewDownloader.pending.forEach((p: PendingDownload): void => {
      if (!found && p.markerUrl === url) {
        found = p;
      }
    });
    return found;
  }

  /** 非本服务发起的下载：默认目录 + 建议文件名起一个，不拦截、不丢弃。 */
  private static startAsUserDownload(item: webview.WebDownloadItem): void {
    if (WebViewDownloader.defaultDir.length === 0 ||
      !WebViewDownloader.ensureDefaultDir()) {
      // 默认目录还没定/不可用：不调 start，让它走浏览器默认临时目录
      return;
    }
    let name: string = '';
    try {
      name = item.getSuggestedFileName();
    } catch (e) {
      name = '';
    }
    if (name.length === 0) {
      name = `download_${Date.now()}`;
    }
    try {
      item.start(`${WebViewDownloader.defaultDir}/${name}`);
    } catch (e) {
      logWarn(`WebView 下载默认路径启动失败: ${(e as Error).message}`);
    }
  }

  /** 默认目录存在且是目录（不存在则递归建），不可用返回 false 并留日志。 */
  private static ensureDefaultDir(): boolean {
    const dir: string = WebViewDownloader.defaultDir;
    if (dir.length === 0) {
      return false;
    }
    try {
      if (fs.statSync(dir).isDirectory()) {
        return true;
      }
    } catch (e) {
      // 不存在走下面建目录
    }
    try {
      fs.mkdirSync(dir, true);
      return fs.statSync(dir).isDirectory();
    } catch (e) {
      logWarn(`WebView 用户下载默认目录不可用: ${dir}`);
      return false;
    }
  }

  /** 消费一次超时隔离计数（旧下载迟到回调），有计数可消费返回 true。 */
  private static consumeStale(url: string): boolean {
    const entry: StaleEntry | undefined = WebViewDownloader.stale.get(url);
    if (!entry) {
      return false;
    }
    entry.count--;
    if (entry.count <= 0) {
      WebViewDownloader.stale.delete(url);
    }
    return true;
  }

  /**
   * 终局回调找不到待完成下载时消费隔离计数：回调 URL 可能带标记片段，
   * 剥掉标记再按原始 URL 对账。
   */
  private static consumeStaleForTerminal(url: string): boolean {
    if (WebViewDownloader.consumeStale(url)) {
      return true;
    }
    let idx: number = url.indexOf('#onedm-dl-');
    if (idx < 0) {
      idx = url.indexOf('&onedm-dl-');
    }
    if (idx > 0) {
      return WebViewDownloader.consumeStale(url.substring(0, idx));
    }
    return false;
  }

  /** 取出暂存的无标记下载项并清暂存定时器（无暂存返回 null）。 */
  private static takeHeldItem(p: PendingDownload): webview.WebDownloadItem | null {
    if (p.heldTimer !== 0) {
      clearTimeout(p.heldTimer);
      p.heldTimer = 0;
    }
    const item: webview.WebDownloadItem | null = p.heldItem;
    p.heldItem = null;
    return item;
  }

  /** 结算时把暂存项按用户下载放行，不让它悬着。 */
  private static releaseHeldItem(p: PendingDownload): void {
    const held: webview.WebDownloadItem | null = WebViewDownloader.takeHeldItem(p);
    if (held) {
      WebViewDownloader.startAsUserDownload(held);
    }
  }

  /** 认领下载项：登记 item/guid、撤看门狗、指定落点启动。 */
  private static claimPending(p: PendingDownload, item: webview.WebDownloadItem,
    guid: string): void {
    if (WebViewDownloader.pending.get(p.url) !== p || p.started) {
      WebViewDownloader.startAsUserDownload(item);
      return;
    }
    p.started = true;
    p.item = item;
    p.guid = guid;
    clearTimeout(p.watchdog);
    logInfo(`WebView 下载已触发: ${p.url.substring(0, 100)}`);
    try {
      item.start(p.targetPath);
    } catch (e) {
      WebViewDownloader.failPending(p.url,
        new Error(`开始下载失败: ${(e as Error).message}`));
    }
  }

  /**
   * 暂存无标记同 URL 下载项 1 秒：标记项到达则它按用户下载放行；
   * 1 秒仍无标记项且本任务未认领，才认领它（标记被剥掉的情形）。
   */
  private static holdPendingItem(p: PendingDownload, item: webview.WebDownloadItem,
    guid: string): void {
    if (p.heldItem) {
      WebViewDownloader.startAsUserDownload(item);
      return;
    }
    p.heldItem = item;
    p.heldTimer = setTimeout((): void => {
      const held: webview.WebDownloadItem | null = WebViewDownloader.takeHeldItem(p);
      if (!held) {
        return;
      }
      const current: PendingDownload | undefined =
        WebViewDownloader.pending.get(p.url);
      if (!current || current !== p || p.started) {
        WebViewDownloader.startAsUserDownload(held);
        return;
      }
      WebViewDownloader.claimPending(p, held, guid);
    }, 1000);
  }

  /**
   * 校验落盘文件：存在、非空、头部不是 HTML 中间页（登录/验证页被当
   * 分片下下来的情形）。返回空串 = 通过，否则返回失败原因。
   */
  private static validateDownloadedFile(path: string): string {
    try {
      const size: number = fs.statSync(path).size;
      if (size <= 0) {
        return '下载文件为空';
      }
      const headLength: number = Math.min(size, 512);
      const buffer: ArrayBuffer = new ArrayBuffer(headLength);
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      let read: number = 0;
      try {
        read = readFully(file.fd, buffer, headLength, 0);
      } finally {
        try {
          fs.closeSync(file.fd);
        } catch (e) {
          // 忽略
        }
      }
      if (read < headLength) {
        return '下载文件头部读取失败';
      }
      const bytes: Uint8Array = new Uint8Array(buffer);
      let offset: number = 0;
      if (bytes.length >= 3 && bytes[0] === 239 && bytes[1] === 187 &&
        bytes[2] === 191) {
        offset = 3;
      }
      while (offset < bytes.length &&
        (bytes[offset] === 32 || bytes[offset] === 9 ||
          bytes[offset] === 13 || bytes[offset] === 10)) {
        offset++;
      }
      let head: string = '';
      for (let i: number = offset; i < bytes.length; i++) {
        head += String.fromCharCode(bytes[i]);
      }
      const lower: string = head.toLowerCase();
      if (lower.startsWith('<!doctype html') || lower.startsWith('<html') ||
        lower.startsWith('<head') || lower.startsWith('<body') ||
        lower.startsWith('<title')) {
        return '下载结果为 HTML 中间页';
      }
      return '';
    } catch (e) {
      return `下载文件不存在或校验失败: ${(e as Error).message}`;
    }
  }

  /** 只失败指定的那个待完成实例（迟到失败不误伤同 URL 的新任务）。 */
  private static failPendingInstance(p: PendingDownload, err: Error): void {
    if (WebViewDownloader.pending.get(p.url) === p) {
      WebViewDownloader.failPending(p.url, err);
    }
  }

  /**
   * 失败结算。isolate=true（超时）时登记隔离计数并真正 cancel 已启动
   * 的下载项，旧项迟到回调只消费计数；普通失败不隔离，同 URL 可立刻重试。
   */
  private static failPending(url: string, err: Error,
    isolate: boolean = false): void {
    const p: PendingDownload | undefined = WebViewDownloader.pending.get(url);
    if (!p) {
      return;
    }
    if (isolate) {
      const existing: StaleEntry | undefined = WebViewDownloader.stale.get(url);
      const entry: StaleEntry = existing ??
        { count: 0, timedOutAt: Date.now() };
      entry.count++;
      entry.timedOutAt = Date.now();
      WebViewDownloader.stale.set(url, entry);
      setTimeout((): void => {
        if (WebViewDownloader.stale.get(url) === entry) {
          WebViewDownloader.stale.delete(url);
        }
      }, WebViewDownloader.STALE_TTL_MS);
      if (p.item) {
        WebViewDownloader.rememberCancelled(p.guid);
        try {
          p.item.cancel();
        } catch (e) {
          logWarn(`WebView 超时下载取消失败: ${(e as Error).message}`);
        }
      }
    }
    WebViewDownloader.pending.delete(url);
    WebViewDownloader.releaseHeldItem(p);
    clearTimeout(p.timer);
    clearTimeout(p.watchdog);
    WebViewDownloader.removeFrame(p.frameId, p.controller);
    p.doneResolve();
    p.reject(err);
  }

  /** 删掉这次下载用的隐藏 iframe（用发起时的 controller，换页后也不误删新页）。 */
  private static removeFrame(frameId: string,
    controller: webview.WebviewController | null = null): void {
    if (frameId.length === 0) {
      return;
    }
    const c: webview.WebviewController | null =
      controller ?? WebViewFetcher.getWebController();
    if (!c) {
      return;
    }
    try {
      const js: string = '(function(){try{var f=document.getElementById(' +
        JSON.stringify(frameId) + ');if(f){f.remove();}}catch(e){}})()';
      c.runJavaScript(js).catch((): void => {
        // 清理失败不阻塞
      });
    } catch (e) {
      // 忽略
    }
  }

  /**
   * 用浏览器下载机制拉一个文件到 targetPath（targetPath 的目录必须已存在）。
   * 完成后 resolve(targetPath)，失败 reject。超时 90s。
   * 同 URL 同目标合并（进度独立订阅）；同 URL 不同目标串行排队各自落盘；
   * 同 URL 刚超时隔离期内直接快速失败。
   */
  static download(url: string, targetPath: string,
    onProgress?: (received: number) => void): Promise<string> {
    return new Promise<string>((resolve: (path: string) => void,
      reject: (err: Error) => void): void => {
      if (!WebViewDownloader.ensureDelegate()) {
        reject(new Error('WebView 未就绪'));
        return;
      }
      const c: webview.WebviewController | null = WebViewFetcher.getWebController();
      if (!c) {
        reject(new Error('WebView 未就绪'));
        return;
      }
      // 默认目录随最近一次目标路径目录更新（用户下载的默认落点）
      const slash: number = targetPath.lastIndexOf('/');
      if (slash > 0) {
        WebViewDownloader.defaultDir = targetPath.substring(0, slash);
      }
      const staleEntry: StaleEntry | undefined = WebViewDownloader.stale.get(url);
      if (staleEntry) {
        if (Date.now() - staleEntry.timedOutAt < WebViewDownloader.STALE_TTL_MS) {
          reject(new Error('同 URL 下载超时后仍在隔离期，请稍后重试'));
          return;
        }
        WebViewDownloader.stale.delete(url);
      }
      const existing: PendingDownload | undefined =
        WebViewDownloader.pending.get(url);
      if (existing && existing.targetPath === targetPath) {
        // 同 URL 同目标才合并：resolve/reject 都链上（只链 resolve 会让
        // 后挂调用方在原下载失败时永不结算），进度独立订阅不覆盖。
        const prevResolve: (path: string) => void = existing.resolve;
        existing.resolve = (path: string): void => {
          prevResolve(path);
          resolve(path);
        };
        const prevReject: (err: Error) => void = existing.reject;
        existing.reject = (err: Error): void => {
          prevReject(err);
          reject(err);
        };
        if (onProgress && existing.progressListeners.indexOf(onProgress) < 0) {
          existing.progressListeners.push(onProgress);
          if (existing.received > 0) {
            onProgress(existing.received);
          }
        }
        return;
      }
      const bypass: boolean = WebViewDownloader.queueBypass.has(url);
      if (bypass) {
        WebViewDownloader.queueBypass.delete(url);
      }
      if (!bypass && (existing || WebViewDownloader.queueTail.has(url))) {
        // 同 URL 不同目标（或已有排队者）：串行排队，前一个结算后
        // 重入 download 真正发起，各自落到各自目标路径。
        const tail: Promise<void> = WebViewDownloader.queueTail.get(url) ??
          (existing ? existing.done : Promise.resolve());
        let releaseQueue: () => void = (): void => {
          // myDone 兑现函数在 Promise 执行器里赋值
        };
        const myDone: Promise<void> = new Promise<void>(
          (res: () => void): void => {
            releaseQueue = res;
          });
        WebViewDownloader.queueTail.set(url, myDone);
        tail.then((): void => {
          WebViewDownloader.queueBypass.add(url);
          WebViewDownloader.download(url, targetPath, onProgress)
            .then(resolve, reject)
            .finally((): void => {
              if (WebViewDownloader.queueTail.get(url) === myDone) {
                WebViewDownloader.queueTail.delete(url);
              }
              releaseQueue();
            });
        });
        return;
      }
      const timer: number = setTimeout((): void => {
        WebViewDownloader.failPending(url, new Error('WebView 下载超时'), true);
      }, WebViewDownloader.TIMEOUT_MS);
      // 未触发看门狗：iframe 导航若没产生下载（内容被浏览器直接显示，
      // 如伪装成 .css/.webp 的分片），30 秒未被认领就快速失败。
      const watchdog: number = setTimeout((): void => {
        const p: PendingDownload | undefined = WebViewDownloader.pending.get(url);
        if (p && !p.started) {
          WebViewDownloader.failPending(url,
            new Error('WebView 下载未触发（30 秒内页面未产生下载，内容可能被直接显示）'));
        }
      }, WebViewDownloader.TRIGGER_WATCHDOG_MS);
      const frameId: string =
        `__onedm_dl_${Date.now()}_${WebViewDownloader.frameSeq++}`;
      const markerUrl: string =
        `${url}${url.includes('#') ? '&' : '#'}onedm-dl-${frameId}`;
      let doneResolve: () => void = (): void => {
        // done 兑现函数在 Promise 执行器里赋值
      };
      const done: Promise<void> = new Promise<void>((res: () => void): void => {
        doneResolve = res;
      });
      const captured: PendingDownload = {
        url: url,
        markerUrl: markerUrl,
        heldItem: null,
        heldTimer: 0,
        targetPath: targetPath,
        resolve: resolve,
        reject: reject,
        timer: timer,
        received: 0,
        progressListeners: onProgress ? [onProgress] : [],
        frameId: frameId,
        started: false,
        watchdog: watchdog,
        item: null,
        guid: '',
        controller: c,
        done: done,
        doneResolve: doneResolve
      };
      WebViewDownloader.pending.set(url, captured);
      const fallbackStart = (): void => {
        if (WebViewDownloader.pending.get(url) !== captured || captured.started) {
          return;
        }
        try {
          c.startDownload(markerUrl);
        } catch (e) {
          const msg: string = (e as Error).message;
          WebViewDownloader.failPendingInstance(captured,
            isWebViewUnavailableError(msg) ?
              makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
              new Error(`开始下载失败: ${msg}`));
        }
      };
      // 每个下载用独立隐藏 iframe 导航到带标记地址：真实浏览器导航
      // （指纹 + Referer + Cookie 全是浏览器的），二进制内容触发下载后
      // delegate 按 markerUrl 认领。JS 起不来时退回 startDownload。
      const js: string = '(function(){try{var f=document.createElement(\'iframe\');' +
        'f.id=' + JSON.stringify(frameId) + ';f.style.display=\'none\';' +
        'document.body.appendChild(f);f.src=' + JSON.stringify(markerUrl) + ';' +
        'return \'ok\';}catch(e){return \'err:\'+e.message;}})()';
      try {
        c.runJavaScript(js).then((ret: string): void => {
          let text: string = (ret ?? '').trim();
          if (text.startsWith('"')) {
            try {
              text = (JSON.parse(text) as string).trim();
            } catch (e) {
              if (text.length >= 2 && text.endsWith('"')) {
                text = text.substring(1, text.length - 1).trim();
              }
            }
          }
          if (text.indexOf('err:') === 0) {
            fallbackStart();
          }
        }).catch((): void => {
          fallbackStart();
        });
      } catch (e) {
        // 应用切到后台时控制器已和 Web 组件分离，runJavaScript 抛 Init error，
        // 统一打上标记，让上层暂停任务、回到前台自动续传。
        const msg: string = (e as Error).message;
        WebViewDownloader.failPendingInstance(captured,
          isWebViewUnavailableError(msg) ?
            makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
            new Error(`开始下载失败: ${msg}`));
      }
    });
  }

  /** 是否有 WebView 可用（HlsDownloader 用来决定要不要走这条路）。 */
  static available(): boolean {
    return WebViewFetcher.hasWebController();
  }
}
