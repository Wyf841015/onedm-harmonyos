/**
 * 站点抓取器（原创实现）
 * 复刻原 1DM Grabber 的核心思路：拉取页面 HTML，提取全部链接，
 * 过滤出可下载文件（按扩展名 + m3u8/mp4），批量加入下载队列。
 * 递归只跟进同源 HTML 页面，默认深度 1，单次上限 20 个页面、200 条链接。
 *
 * 1DM 的做法：加入队列时把 Referer（来源页）+ 浏览器 Cookie +
 * 页面原请求头一起交给下载引擎，下载时这套身份信息一起发给 CDN。
 */
import webview from '@ohos.web.webview';
import { WebViewFetcher } from './WebViewFetcher';
import { DownloadEngine } from './DownloadEngine';
import { HttpClient } from '../utils/HttpClient';
import { SettingsStore } from './SettingsStore';
import { guessFileName, isDownloadableUrl, resolveUrl, isHashLikeName, isGenericMediaName, fallbackMediaName, isM3u8ContentType, isHlsTechName, hlsTitleFileName, isStubMediaName, titleAsPrefix } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { isDashContentType, isMpdUrl, looksLikeMpdText } from './MpdParser';
import common from '@ohos.app.ability.common';
import { SniffRuleManager } from './SniffRuleManager';

/** 抓到的可下载链接 */
export class GrabbedLink {
  url: string = '';
  fileName: string = '';
  /** 是否为 HLS 流 */
  isM3u8: boolean = false;
  /** r587：是否为 DASH（MPD）流 */
  isMpd: boolean = false;
  /** 页面请求该地址时用的原请求头（JSON 字符串，1DM 的做法：下载时原样带上） */
  headersJson: string = '';
  /** 嗅探时浏览器自己拉到的 m3u8 清单正文（1DM 的做法：下载时直接用它，不重新拉清单） */
  playlistText: string = '';
  /** 嗅探时响应头的 Content-Type（原版 1DM 用它认流地址）：无后缀地址靠它才算 HLS/视频 */
  contentType: string = '';
  /** 清单总时长（秒，抓取时按 #EXTINF 累加）：用来分辨正片和几十秒的广告/预览 */
  durationSec: number = 0;
  /** r713：页面 <video> 读到的正片时长（秒）。MP4 直链没有清单时长，用它兜底显示，
   * 独立于 durationSec（排序/广告判定仍用 durationSec），对所有站点一致生效。 */
  pageDurationSec: number = 0;
  /** 判定为广告/预览分片：页面里真正在播的视频远长于它 */
  adLike: boolean = false;
  /** r638：短时长降权保留（未命中广告黑名单、与长正片混排）：排长正片之后、
   * 不占 ★、不默认勾选，但保留在候选列表可下载；区别于 adLike 的滤除口径 */
  shortClip: boolean = false;
  /** r253：从页面 DOM 的 <video> 里读到的源地址——播放器正在用的就是主视频（见 collectDomVideoSources） */
  domVideo: boolean = false;

  constructor(url: string, headersJson?: string, playlistText?: string, title?: string, contentType?: string) {
    this.url = url;
    // 无后缀的流地址也可能是 HLS：正文以 #EXTM3U 开头就是清单（r73 嗅探已按正文认，
    // 这里也要认，否则抓取里它不算 m3u8、不算视频，预览就赢了）。
    // r86：Content-Type 是 m3u8 的 MIME 也算 HLS（原版 1DM 的做法，响应一到就按类型认，
    // 不等 body 被读成 text——播放器用 arrayBuffer 读清单时正文根本拿不到）。
    this.isM3u8 = url.split('?')[0].toLowerCase().endsWith('.m3u8') ||
      (playlistText ?? '').trim().startsWith('#EXTM3U') || isM3u8ContentType(contentType ?? '');
    this.isMpd = !this.isM3u8 && (isMpdUrl(url) || isDashContentType(contentType ?? '') ||
      looksLikeMpdText(playlistText ?? ''));
    this.fileName = this.isM3u8
      ? guessFileName(url).replace(/\.m3u8$/i, '.ts')
      : (this.isMpd ? guessFileName(url).replace(/\.mpd$/i, '.mp4') : guessFileName(url));
    // r464：HLS 的名字是技术名（hls、hls-1080p-8a92c）/哈希名/通用名时一样没法读，
    // 有页面标题就按“标题-画质”命名（与 MP4 候选用的是同一套标题来源）。
    // 这里还不知道谁是 ★ 主视频，先按非主档给（带画质后缀）；抓取定稿/派发时
    // BrowserLite 会按主选规则把 ★ 那条改回纯标题。标题不可用就保持原行为。
    let titledHls: boolean = false;
    if (this.isM3u8 &&
      (isHashLikeName(this.fileName) || isGenericMediaName(this.fileName) || isHlsTechName(this.fileName) ||
        isStubMediaName(this.fileName))) {
      const titled: string = hlsTitleFileName(url, title ?? '', playlistText ?? '', false);
      if (titled.length > 0) {
        this.fileName = titled;
        titledHls = true;
      }
    }
    // CDN 常把真实文件名换成 hash（纯十六进制/数字长串），这种名字没法读，
    // 用“站点_清晰度_时间”兜底（例：pornhub_720p_084432.ts）
    if (!titledHls && (isHashLikeName(this.fileName) || isGenericMediaName(this.fileName))) {
      this.fileName = fallbackMediaName(url, this.isM3u8, title);
    }
    // r537：残名兜底（"v.ts" 这类短代号名，旧三道判定全漏）——有页面标题
    // 就按标题命名（与哈希/通用名同一条标题路径）；标题也拿不到时保留原
    // 推导名，不套「站点_时间」（那是哈希/通用名的既有口径，不扩围）。
    // 走到这里文件名仍是残名，说明上面的标题/兜底分支都没改动它。
    if (!titledHls && isStubMediaName(this.fileName) && titleAsPrefix(title ?? '').length > 0) {
      this.fileName = fallbackMediaName(url, this.isM3u8, title);
    }
    this.headersJson = headersJson ?? '';
    this.playlistText = playlistText ?? '';
    this.contentType = contentType ?? '';
  }
}

/** 抓取队列项 */
interface QueueItem {
  url: string;
  level: number;
}

const MAX_PAGES = 20;
const MAX_LINKS = 200;

export class Grabber {
  private static instance: Grabber | null = null;

  static getInstance(): Grabber {
    if (!Grabber.instance) {
      Grabber.instance = new Grabber();
    }
    return Grabber.instance;
  }

  /**
   * 抓取一个页面（可递归一层同源页面）。
   * @param pageUrl 入口页面地址
   * @param depth 递归深度：1 只抓本页，2 再跟进一层同源链接
   */
  async grab(pageUrl: string, depth: number = 1, pageTitle?: string): Promise<GrabbedLink[]> {
    const found: Map<string, GrabbedLink> = new Map();
    const visited: Set<string> = new Set();
    const queue: Array<QueueItem> = [{ url: pageUrl, level: 1 }];
    const origin: string = Grabber.getOrigin(pageUrl);

    while (queue.length > 0 && visited.size < MAX_PAGES && found.size < MAX_LINKS) {
      const item: QueueItem | undefined = queue.shift();
      if (!item || visited.has(item.url)) {
        continue;
      }
      visited.add(item.url);
      // 先走原生（快）；被 Cloudflare 之类拦（403 / 挑战页 / 空正文）就换浏览器上下文再拉一次：
      // 原生 http 的 TLS 指纹和 cookies 都跟浏览器不一样，MissAV 这种站直接 403，
      // 结果就是“抓取结果 0 个”，可页面在 WebView 里明明是能看的。
      let html = '';
      try {
        html = await HttpClient.fetchText(item.url);
      } catch (e) {
        logWarn(`抓取页面（原生）失败: ${item.url} - ${(e as Error).message}`);
        html = '';
      }
      const looksBlocked: boolean = html.length < 400 ||
        /just a moment|cf-mitigated|正在进行安全验证|enable javascript and cookies/i.test(html);
      if (looksBlocked && WebViewFetcher.hasWebController()) {
        try {
          const viaBrowser: string = await WebViewFetcher.fetchText(item.url, { 'Referer': pageUrl });
          if (viaBrowser.length > html.length) {
            html = viaBrowser;
            logInfo(`抓取改走浏览器上下文: ${item.url}（${html.length} 字符）`);
          }
        } catch (e) {
          logWarn(`抓取页面（浏览器）也失败: ${item.url} - ${(e as Error).message}`);
        }
      }
      if (html.length === 0) {
        continue;
      }
      // 提取 href/src/data-url 等链接
      const linkPattern: RegExp = /(?:href|src|data-url|data-src)\s*=\s*["']([^"']+)["']/gi;
      let m: RegExpExecArray | null;
      while ((m = linkPattern.exec(html)) !== null && found.size < MAX_LINKS) {
        const raw: string = m[1];
        if (!raw || raw.startsWith('javascript:') || raw.startsWith('mailto:') || raw.startsWith('#')) {
          continue;
        }
        const abs: string = resolveUrl(item.url, raw);
        if (!abs.startsWith('http://') && !abs.startsWith('https://')) {
          continue;
        }
        if (isDownloadableUrl(abs, SettingsStore.getInstance().sniffExtraTypes)) {
          if (!found.has(abs)) {
            found.set(abs, new GrabbedLink(abs, '', '', pageTitle));
          }
        } else if (depth >= 2 && item.level < depth && Grabber.getOrigin(abs) === origin) {
          // 同源 HTML 页面：跟进一层
          if (!visited.has(abs)) {
            queue.push({ url: abs, level: item.level + 1 });
          }
        }
      }
    }
    // r637：规则库候选过滤/降权——adBlockPatterns 命中标广告、清单时长短于
    // minMainVideoDurationSec 且另有达标候选时标 shortClip 降权保留不滤除；非广告排前（主视频首位标 ★
    // 由 BrowserLite 主选规则定稿，这里保证抓取列表顺序同口径）
    const ruleManager: SniffRuleManager = SniffRuleManager.getInstance();
    const grabbed: GrabbedLink[] = Array.from(found.values());
    const minMainSec: number = ruleManager.minMainVideoDurationSec;
    const hasQualified: boolean = grabbed.some((l: GrabbedLink) =>
      l.durationSec >= minMainSec && !ruleManager.isAdByRules(l.url));
    for (const link of grabbed) {
      if (ruleManager.isAdByRules(link.url)) {
        link.adLike = true;
      } else if (hasQualified && link.durationSec > 0 && link.durationSec < minMainSec) {
        link.shortClip = true;
      }
    }
    grabbed.sort((a: GrabbedLink, b: GrabbedLink) => {
      if (a.adLike !== b.adLike) {
        return a.adLike ? 1 : -1;
      }
      if (a.shortClip !== b.shortClip) {
        return a.shortClip ? 1 : -1;
      }
      return b.durationSec - a.durationSec;
    });
    logInfo(`抓取完成: ${pageUrl}，找到 ${found.size} 个可下载链接`);
    return grabbed;
  }

  /**
   * 把抓到的链接批量加入下载队列并开始下载，返回成功加入的数量。
   * referer 为抓取来源页地址；每个链接还会取浏览器里该地址的 Cookie、
   * 并带上页面原请求头（link.headersJson）和嗅探到的清单正文（link.playlistText）——
   * 1DM 的做法，下载时这套身份信息一起发给 CDN，很多视频站靠它们认是不是浏览器在拉流。
   */
  /**
   * 合并两份 Cookie（同名以后一份为准）：下载 CDN 常认页面主域上的身份 Cookie，
   * 只按链接地址（CDN 域）取会漏掉，CDN 回 403。两边都取再合并。
   */
  static mergeCookies(first: string, second: string): string {
    const map: Map<string, string> = new Map<string, string>();
    for (const part of (first + ';' + second).split(';')) {
      const trimmed: string = part.trim();
      if (trimmed.length === 0) {
        continue;
      }
      const eq: number = trimmed.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const name: string = trimmed.substring(0, eq).trim();
      const value: string = trimmed.substring(eq + 1).trim();
      if (name.length > 0) {
        map.set(name, value);
      }
    }
    const out: string[] = [];
    map.forEach((v: string, k: string) => {
      out.push(`${k}=${v}`);
    });
    return out.join('; ');
  }

  async addAllToQueue(links: GrabbedLink[], referer?: string, uiContext?: common.UIAbilityContext): Promise<number> {
    const engine: DownloadEngine = DownloadEngine.getInstance();
    let added = 0;
    for (const link of links) {
      try {
        let cookies = '';
        try {
          cookies = webview.WebCookieManager.fetchCookieSync(link.url);
        } catch (e) {
          // 取不到 Cookie 就按无 Cookie 处理
        }
        // 再取一份页面主域的 Cookie 合并：认身份的 Cookie 常在主域上，只按 CDN 域取会漏，CDN 回 403
        if (referer && referer.length > 0) {
          try {
            const pageCookies: string = webview.WebCookieManager.fetchCookieSync(referer);
            if (pageCookies.length > 0) {
              cookies = Grabber.mergeCookies(pageCookies, cookies);
            }
          } catch (e) {
            // 取不到就按只有链接域的 Cookie 处理
          }
        }
        // isM3u8 / contentType 一定要透传：无后缀的流地址在嗅探层已经靠正文和 Content-Type 认成 HLS 了，
        // 引擎只按后缀判会把正片当普通文件下（最后得到一个内容是 #EXTM3U 的小文件）
        // r637：规则库 siteOverrides extraHeaders 合并入请求头快照（只补缺失键，
        // 不覆盖页面原头、永不覆盖 Cookie——cookies 独立参数走浏览器实取登录态）
        const mergedHeaders: string = SniffRuleManager.getInstance()
          .mergeExtraHeaders(link.headersJson, referer ?? '', link.url);
        const task = await engine.addTask(link.url, link.fileName, referer, cookies,
          mergedHeaders, link.playlistText, link.isM3u8, link.contentType, uiContext);
        added++;
        // 加入后立即开始下载（不在这里 await：startTask 会跑完整下载，await 会卡住循环）
        engine.startTask(task.id).catch(() => {
          // 启动失败已由引擎记为“失败”并显示原因，这里忽略
        });
      } catch (e) {
        logWarn(`加入下载队列失败: ${link.url} - ${(e as Error).message}`);
      }
    }
    return added;
  }

  /** 取 URL 的 origin（scheme://host），如 https://example.com */
  private static getOrigin(url: string): string {
    try {
      const parts: string[] = url.split('/');
      if (parts.length >= 3) {
        return `${parts[0]}//${parts[2]}`;
      }
    } catch (e) {
      // 忽略
    }
    return url;
  }
}
