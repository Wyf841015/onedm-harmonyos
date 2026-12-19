/**
 * 站点抓取器（原创实现）
 * 复刻原 1DM Grabber 的核心思路：拉取页面 HTML，提取全部链接，
 * 过滤出可下载文件（按扩展名 + m3u8/mp4），批量加入下载队列。
 * 递归只跟进同源 HTML 页面，默认深度 1，单次上限 20 个页面、200 条链接。
 *
 * 加入队列时把 Referer（来源页）+ 页面原请求头交给下载引擎；Cookie 只取
 * 目标 URL 自己对应的那份（浏览器按目标域作用域返回），绝不把来源页的
 * Cookie 合并进来——跨域合并等于把来源站登录凭据发给第三方域名
 * （审查表 Grabber:257 残余收口，比 r751 的同站合并更严）。
 */
import webview from '@ohos.web.webview';
import { WebViewFetcher } from './WebViewFetcher';
import { DownloadEngine } from './DownloadEngine';
import { HttpClient } from '../utils/HttpClient';
import { SettingsStore } from './SettingsStore';
import { guessFileName, isDownloadableUrl, resolveUrl, isHashLikeName, isGenericMediaName, fallbackMediaName, isM3u8ContentType, isHlsTechName, hlsTitleFileName, isStubMediaName, titleAsPrefix, sameSiteUrl } from '../utils/UrlUtils';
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
  /** r751：文件名来自服务端 Content-Disposition 附件名（可信名，不再被标题/兜底名覆盖） */
  hasAttachmentFileName: boolean = false;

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
/** 审查表 Grabber:185 残余：分类前给流候选探时长的上限（条数/并发），防抓取被探针拖死 */
const MAX_DURATION_PROBES = 12;
const DURATION_PROBE_CONCURRENCY = 4;
/** 清单正文探时长的安全上限（字符）：超限不解析，避免把整文件当清单读 */
const MAX_PLAYLIST_PROBE_CHARS = 4000000;

/** r751：从一个 HTML 标签串里读属性值（双引号/单引号/无引号都认），读不到返回 '' */
function grabberReadHtmlAttr(tag: string, attr: string): string {
  const re: RegExp = new RegExp(`\\s${attr}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s"'=<>` + '`' + `]+))`, 'i');
  const m: RegExpExecArray | null = re.exec(tag);
  if (m === null) {
    return '';
  }
  return (m[1] ?? m[2] ?? m[3] ?? '').trim();
}

/** r751：ISO 8601 时长（PT1H2M3.5S）转秒；不认/非正返回 0 */
function grabberParseIsoDuration(text: string): number {
  const m: RegExpExecArray | null =
    /^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?$/i.exec(text.trim());
  if (m === null) {
    return 0;
  }
  const total: number = Number(m[1] ?? '0') * 3600 + Number(m[2] ?? '0') * 60 +
    Number(m[3] ?? '0');
  return Number.isFinite(total) && total > 0 ? total : 0;
}

/**
 * r751：从入口页 HTML 读正片时长（秒），读不到返回 0。
 * 优先级：og:video:duration / video:duration（meta，纯秒数；残余补 ISO 形）
 * > itemprop=duration（meta content 或 time datetime，ISO 形）
 * > JSON-LD 的 "duration":"PT…"。注释里的假标签先剥掉。
 */
function grabberParseEntryDuration(html: string): number {
  const clean: string = html.replace(/<!--[\s\S]*?-->/g, '');
  const tagRe: RegExp = /<(?:meta|time)\b[^>]*>/gi;
  let fallback: number = 0;
  let m: RegExpExecArray | null;
  while ((m = tagRe.exec(clean)) !== null) {
    const tag: string = m[0];
    const property: string = grabberReadHtmlAttr(tag, 'property').toLowerCase();
    const name: string = grabberReadHtmlAttr(tag, 'name').toLowerCase();
    const content: string = grabberReadHtmlAttr(tag, 'content');
    if (property === 'og:video:duration' || property === 'video:duration' ||
      name === 'og:video:duration' || name === 'video:duration') {
      if (/^\d+(?:\.\d+)?$/.test(content)) {
        const seconds: number = Number(content);
        if (Number.isFinite(seconds) && seconds > 0) {
          return seconds;
        }
      }
      // 残余补：个别站 og 时长写 ISO 形（PT…），r751 只认纯秒数会漏
      const iso: number = grabberParseIsoDuration(content);
      if (iso > 0) {
        return iso;
      }
    }
    if (fallback <= 0 &&
      /(?:^|\s)duration(?:\s|$)/.test(grabberReadHtmlAttr(tag, 'itemprop').toLowerCase())) {
      const value: string = content.length > 0 ? content : grabberReadHtmlAttr(tag, 'datetime');
      fallback = grabberParseIsoDuration(value);
    }
  }
  if (fallback > 0) {
    return fallback;
  }
  const scriptRe: RegExp = /<script\b([^>]*)>([\s\S]*?)<\/script\s*>/gi;
  let sm: RegExpExecArray | null;
  while ((sm = scriptRe.exec(clean)) !== null) {
    const type: string = grabberReadHtmlAttr(sm[1], 'type').split(';')[0].trim().toLowerCase();
    if (type !== 'application/ld+json') {
      continue;
    }
    const durRe: RegExp = /"duration"\s*:\s*"(PT[^"]*)"/gi;
    let dm: RegExpExecArray | null;
    while ((dm = durRe.exec(sm[2])) !== null) {
      const seconds: number = grabberParseIsoDuration(dm[1]);
      if (seconds > 0) {
        return seconds;
      }
    }
  }
  return 0;
}

/**
 * 审查表 Grabber:185 残余：从清单正文算时长（秒），算不出返回 0。
 * HLS 累加 #EXTINF（直播无 #EXT-X-ENDLIST 时累加的只是窗口时长，
 * 不作正片时长，返回 0 防短片降权误伤直播）；MPD 读
 * mediaPresentationDuration（ISO 形）。
 */
function grabberPlaylistDurationSec(text: string, isMpd: boolean): number {
  if (text.length === 0 || text.length > MAX_PLAYLIST_PROBE_CHARS) {
    return 0;
  }
  if (isMpd) {
    const m: RegExpExecArray | null =
      /mediaPresentationDuration\s*=\s*"([^"]+)"/.exec(text);
    return m === null ? 0 : grabberParseIsoDuration(m[1]);
  }
  if (!text.trimStart().startsWith('#EXTM3U') || text.indexOf('#EXT-X-ENDLIST') < 0) {
    return 0;
  }
  let total: number = 0;
  const re: RegExp = /#EXTINF:\s*([0-9]+(?:\.[0-9]+)?)/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(text)) !== null) {
    const value: number = parseFloat(m[1]);
    if (Number.isFinite(value) && value > 0) {
      total += value;
    }
  }
  return total;
}

/**
 * 审查表 Grabber:185 残余：给单个流候选补 durationSec。
 * 先用已有清单正文；没有就原生拉一次清单（不带 Cookie，Referer 只在
 * 与来源页同站时带，跨站不泄露来源页地址）；主清单无 EXTINF 时跟一层
 * 首个变体。拉不到/算不出保持 0（未知时长不降权），绝不抛错拖垮抓取。
 * 拉到的媒体清单正文回填 playlistText，下载时可免重拉。
 */
async function grabberProbeStreamDuration(link: GrabbedLink, pageUrl: string): Promise<void> {
  if (link.durationSec > 0) {
    return;
  }
  const fromText: number = grabberPlaylistDurationSec(link.playlistText, link.isMpd);
  if (fromText > 0) {
    link.durationSec = fromText;
    return;
  }
  if (!link.isM3u8 && !link.isMpd) {
    return;
  }
  const headers: Record<string, string> = sameSiteUrl(pageUrl, link.url) ?
    { 'Referer': pageUrl } : {};
  try {
    const text: string = await HttpClient.fetchText(link.url, headers);
    const duration: number = grabberPlaylistDurationSec(text, link.isMpd);
    if (duration > 0) {
      link.durationSec = duration;
      if (link.playlistText.length === 0) {
        link.playlistText = text;
      }
      return;
    }
    if (!link.isM3u8 || text.length > MAX_PLAYLIST_PROBE_CHARS ||
      text.indexOf('#EXT-X-STREAM-INF') < 0) {
      return;
    }
    // 主清单：跟首个变体（非注释行）再算
    for (const rawLine of text.split('\n')) {
      const line: string = rawLine.trim();
      if (line.length === 0 || line.startsWith('#')) {
        continue;
      }
      const variantUrl: string = resolveUrl(link.url, line);
      if (!variantUrl.startsWith('http://') && !variantUrl.startsWith('https://')) {
        return;
      }
      const variantHeaders: Record<string, string> = sameSiteUrl(pageUrl, variantUrl) ?
        { 'Referer': pageUrl } : {};
      const variantText: string = await HttpClient.fetchText(variantUrl, variantHeaders);
      const variantDuration: number = grabberPlaylistDurationSec(variantText, false);
      if (variantDuration > 0) {
        link.durationSec = variantDuration;
      }
      return;
    }
  } catch (e) {
    // 探不到时长就保持未知：分类阶段未知不降权，不影响候选本身
  }
}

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
    // r751（审查表 Grabber:174 ✅）：待访问集合去重 + 总量上限，队列用头指针
    // 代替 shift()（单页大量普通链接不再把队列撑爆、也不再 O(n) 移位）
    const queued: Set<string> = new Set<string>();
    queued.add(pageUrl);
    const maxQueued: number = MAX_PAGES * 4;
    let queueHead: number = 0;
    // r751（审查表 Grabber:185 核心）：入口页正片时长 + 入口页可下载链接集合，
    // 分类前把时长填到候选上，短片降权/时长排序才生效
    const entryUrls: Set<string> = new Set<string>();
    let entryDurationSec: number = 0;
    const origin: string = Grabber.getOrigin(pageUrl);
    const blockedPattern: RegExp =
      /just a moment|cf-mitigated|正在进行安全验证|enable javascript and cookies/i;

    while (queueHead < queue.length && visited.size < MAX_PAGES && found.size < MAX_LINKS) {
      const item: QueueItem = queue[queueHead];
      queueHead++;
      queued.delete(item.url);
      if (visited.has(item.url)) {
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
      const looksBlocked: boolean = html.length < 400 || blockedPattern.test(html);
      if (looksBlocked && WebViewFetcher.hasWebController()) {
        try {
          const viaBrowser: string = await WebViewFetcher.fetchText(item.url, { 'Referer': pageUrl });
          // r751：浏览器版也要过拦截判定——非空且（不像拦截页，或比原生版更长）才采用，
          // 免得拿一张更长的挑战页盖掉原生正文
          const viaBlocked: boolean = viaBrowser.length < 400 || blockedPattern.test(viaBrowser);
          if (viaBrowser.length > 0 && (!viaBlocked || viaBrowser.length > html.length)) {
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
      if (item.level === 1) {
        entryDurationSec = grabberParseEntryDuration(html);
      }
      // 提取 href/src/data-url 等链接（r751：属性名前须是空白/<，防 data-href
      // 之类后缀属性误命中；单双引号分别捕获，值里可含另一种引号）
      const linkPattern: RegExp =
        /(?:^|[\s<])(?:href|src|data-url|data-src)\s*=\s*(?:"([^"]+)"|'([^']+)')/gi;
      let m: RegExpExecArray | null;
      while ((m = linkPattern.exec(html)) !== null && found.size < MAX_LINKS) {
        const raw: string = m[1] ?? m[2] ?? '';
        if (raw.length === 0 || raw.startsWith('javascript:') || raw.startsWith('mailto:') ||
          raw.startsWith('#')) {
          continue;
        }
        const abs: string = resolveUrl(item.url, raw);
        if (!abs.startsWith('http://') && !abs.startsWith('https://')) {
          continue;
        }
        if (isDownloadableUrl(abs, SettingsStore.getInstance().sniffExtraTypes)) {
          if (item.level === 1) {
            entryUrls.add(abs);
          }
          if (!found.has(abs)) {
            found.set(abs, new GrabbedLink(abs, '', '', pageTitle));
          }
        } else if (depth >= 2 && item.level < depth && Grabber.getOrigin(abs) === origin &&
          visited.size + queued.size < maxQueued && !visited.has(abs) && !queued.has(abs)) {
          // 同源 HTML 页面：跟进一层（入队即去重并受总量上限约束）
          queued.add(abs);
          queue.push({ url: abs, level: item.level + 1 });
        }
      }
    }
    const grabbed: GrabbedLink[] = Array.from(found.values());
    // r751 核心：入口页只有一个可下载候选时，入口正片时长就是它的时长
    if (entryDurationSec > 0 && entryUrls.size === 1) {
      const only: GrabbedLink | undefined = found.get(Array.from(entryUrls)[0]);
      if (only !== undefined && only.durationSec <= 0) {
        only.durationSec = entryDurationSec;
      }
    }
    // 审查表 Grabber:185 残余补完：多候选时 r751 全员 durationSec=0，
    // 短片降权/时长排序不生效。分类前给流候选探真实清单时长（入口页
    // 候选优先，上限 12 条、4 并发）；探不到保持 0（未知不降权）。
    const probeTargets: GrabbedLink[] = grabbed
      .filter((l: GrabbedLink) => l.durationSec <= 0 && (l.isM3u8 || l.isMpd))
      .sort((a: GrabbedLink, b: GrabbedLink) =>
        (entryUrls.has(b.url) ? 1 : 0) - (entryUrls.has(a.url) ? 1 : 0))
      .slice(0, MAX_DURATION_PROBES);
    for (let i: number = 0; i < probeTargets.length; i += DURATION_PROBE_CONCURRENCY) {
      const batch: GrabbedLink[] = probeTargets.slice(i, i + DURATION_PROBE_CONCURRENCY);
      await Promise.all(batch.map((l: GrabbedLink) => grabberProbeStreamDuration(l, pageUrl)));
    }
    // 残余补完（续）：入口时长仍无人认领、且入口页只有一个媒体候选
    // （其余是压缩包/图片等非媒体）时，把入口时长归给它
    if (entryDurationSec > 0 && entryUrls.size > 1 &&
      !grabbed.some((l: GrabbedLink) => l.durationSec > 0)) {
      const entryMedia: GrabbedLink[] = grabbed.filter((l: GrabbedLink) =>
        entryUrls.has(l.url) && (l.isM3u8 || l.isMpd ||
          /\.(mp4|webm|mov|mkv|m4v)(\?|#|$)/i.test(l.url)));
      if (entryMedia.length === 1) {
        entryMedia[0].durationSec = entryDurationSec;
      }
    }
    // r637：规则库候选过滤/降权——adBlockPatterns 命中标广告、清单时长短于
    // minMainVideoDurationSec 且另有达标候选时标 shortClip 降权保留不滤除；非广告排前（主视频首位标 ★
    // 由 BrowserLite 主选规则定稿，这里保证抓取列表顺序同口径）
    const ruleManager: SniffRuleManager = SniffRuleManager.getInstance();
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
   * 合并两份 Cookie（同名以后一份为准）。保留给 BrowserLite 等既有调用方；
   * 本类 addAllToQueue 不再用它合并来源页 Cookie（见下，审查表 Grabber:257）。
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

  /**
   * 把抓到的链接批量加入下载队列并开始下载，返回成功加入的数量。
   * referer 为抓取来源页地址；带上页面原请求头（link.headersJson）和嗅探到的
   * 清单正文（link.playlistText）。Cookie 只取目标 URL 自己对应的那份：
   * fetchCookieSync(link.url) 已按目标域作用域返回（含父域 Domain Cookie），
   * 不再合并来源页 Cookie——r751 只在同站时合并，残余收口后一律不合并，
   * 来源站的 host-only 登录凭据绝不发给下载域名（审查表 Grabber:257）。
   */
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
        // 审查表 Grabber:257 残余收口：不取、不合并来源页 Cookie。
        // 目标域该拿到的 Cookie 上面已按 link.url 取全；来源页那份只属于来源站。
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
        // r751：host 段剥掉 ?query / #锚点（无路径的带参地址也能比同源）
        const host: string = parts[2].split('?')[0].split('#')[0];
        return `${parts[0]}//${host}`;
      }
    } catch (e) {
      // 忽略
    }
    return url;
  }
}
