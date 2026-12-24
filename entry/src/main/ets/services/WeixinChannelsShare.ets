/**
 * 微信视频号分享链接解析（r922 新增）。
 * 预览页（finder-preview）只下发封面图、没有 <video>，通用嗅探 20 秒
 * 只能抓到图片（2026-12-23 真机日志 captured=1 height=0）。
 * 本适配器走腾讯自家链路：隐藏宿主 Web 载入腾讯元宝页面、在页面上下文
 * 调元宝 get_parse_result（自动带元宝匿名/登录 cookie）换 token+eid →
 * 原生调视频号 get_feed_info 取 feedInfo。
 * 候选全出（用户要求图片/视频/音频都要）：h264/h265 视频、picInfo 图集
 * （无图集时封面图）、bgmInfo 背景音乐。
 * token/eid/直链只在内存，日志只记计数与状态码。
 * r924 自写免登录方案（不冒充/不绕过登录保护）：先匿名调公开预览接口
 * get_feed_info（generalToken='' + shortUri，正常响应 201），腾讯公开下发
 * 什么就出什么候选（标题/作者/封面/图集 picInfo/背景音乐如有）。
 * 实测（2026-12-23，AZp8mgk3ln）匿名 feedInfo 只有 coverUrl/description/
 * picInfo（视频作品为空）等元数据，videoUrl/h264/h265/bgmInfo 不下发，
 * dynamicExportId 换 feed 也不给视频——视频流被腾讯扣在元宝登录后，
 * 没有合法免登录路，不用第三方破解接口、不拿访客 cookie 冒充登录。
 * 已在浏览器自愿登录元宝时才走元宝补全视频/音频；未登录直接出图片
 * 候选并明示视频/音频需登录，不再转 30 秒超时、不假装成功。
 */
import util from '@ohos.util';
import webview from '@ohos.web.webview';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';
import { LOGIN_HINT_YUANBAO, logLoginHint } from '../utils/LoginHints';
import { PageMediaCandidate, PageMediaResult } from './PageMediaProbe';
import { QualityOption } from './QualityProbe';
import { SniffHost } from './SniffHost';
import { CdpPassiveSniffer } from './CdpPassiveSniffer';
import { SettingsStore } from './SettingsStore';

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}
function asString(v: Object | undefined): string {
  return typeof v === 'string' ? v : '';
}
function asNumber(v: Object | undefined): number {
  if (typeof v === 'number' && Number.isFinite(v)) {
    return v;
  }
  if (typeof v === 'string') {
    const n: number = parseFloat(v);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}
function firstString(rec: Record<string, Object>, keys: string[]): string {
  for (const key of keys) {
    const v: string = asString(rec[key]);
    if (v.startsWith('http://') || v.startsWith('https://')) {
      return v;
    }
  }
  return '';
}
function firstNumber(rec: Record<string, Object>, keys: string[]): number {
  for (const key of keys) {
    const v: number = asNumber(rec[key]);
    if (v > 0) {
      return v;
    }
  }
  return 0;
}
function bodyJson(resp: RawHttpResponse): Record<string, Object> | null {
  try {
    const text: string = new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
    return asRecord(JSON.parse(text) as Object);
  } catch (e) {
    return null;
  }
}
function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}
function safeName(raw: string, fallback: string): string {
  const cleaned: string = raw.replace(/[\\/:*?"<>|#\s]+/g, '_')
    .replace(/_{2,}/g, '_').replace(/^[._]+|[._]+$/g, '');
  return cleaned.length > 0 ? cleaned.substring(0, 50) : fallback;
}
function extOfUrl(url: string, fallback: string): string {
  const path: string = url.split('?')[0].split('#')[0].toLowerCase();
  const m: RegExpExecArray | null = /\.([a-z0-9]{2,5})$/.exec(path);
  return m !== null ? m[1] : fallback;
}

const DESKTOP_UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0';
const YUANBAO_HOME: string = 'https://yuanbao.tencent.com/';
const FEED_API: string =
  'https://channels.weixin.qq.com/finder-preview/api/feed/get_feed_info';
const REFERER: string = 'https://channels.weixin.qq.com/';

interface FeedBaseReq { generalToken: string; }
interface FeedBody { baseReq: FeedBaseReq; exportId: string; }
interface FeedAnonBody { baseReq: FeedBaseReq; shortUri: string; }
interface FeedData {
  feed: Record<string, Object> | null;
  author: Record<string, Object> | null;
  code: number;
}
interface YuanbaoResult {
  token: string;
  eid: string;
  playableUrl: string;
  status: number;
}

export class WeixinChannelsShare {
  static isShareUrl(url: string): boolean {
    return WeixinChannelsShare.shareId(url).length > 0;
  }

  static shareId(url: string): string {
    const hostMatch: RegExpExecArray | null = /^https?:\/\/([^/?#]+)/i.exec(url);
    if (hostMatch === null) {
      return '';
    }
    const host: string = hostMatch[1].toLowerCase();
    if (host === 'weixin.qq.com' || host.endsWith('.weixin.qq.com')) {
      const m: RegExpExecArray | null = /\/sph\/([A-Za-z0-9_-]{6,})/.exec(url);
      return m !== null ? m[1] : '';
    }
    if (host === 'channels.weixin.qq.com' && url.indexOf('/finder-preview/') >= 0) {
      const m: RegExpExecArray | null = /[?&]id=([A-Za-z0-9_-]{6,})/.exec(url);
      return m !== null ? m[1] : '';
    }
    return '';
  }

  private static parseYuanbaoText(status: number, text: string): YuanbaoResult {
    let data: Record<string, Object> | null = null;
    try {
      const root: Record<string, Object> | null =
        asRecord(JSON.parse(text) as Object);
      data = root !== null ? asRecord(root['data']) : null;
    } catch (e) {
      data = null;
    }
    const playableUrl: string = data !== null ? asString(data['playable_url']) : '';
    const tokenMatch: RegExpExecArray | null = /[?&]token=([^&#]+)/.exec(playableUrl);
    const eidMatch: RegExpExecArray | null = /[?&]eid=([^&#]+)/.exec(playableUrl);
    return {
      token: tokenMatch !== null ? decodeURIComponent(tokenMatch[1]) : '',
      eid: eidMatch !== null ? decodeURIComponent(eidMatch[1]) :
        (data !== null ? asString(data['wx_export_id']) : ''),
      playableUrl: playableUrl,
      status: status
    };
  }

  /**
   * r923：元宝接口要登录 cookie（hy_user/hy_token）+ x-* 头，无 cookie 匿名
   * 不给解析。先原生带浏览器已登录 cookie 直调（10 秒封顶），401 直接提示
   * 登录不浪费时间；原生网络失败才落页面上下文 fetch 兜底。原 r922 页面
   * fetch 缺 x-* 头、无 Abort 超时、3 次×12 秒超外层 30 秒，真机 status=-1
   * 全是等满超时。cookie 只在内存，日志只记有无与状态码。
   */
  private static async yuanbaoNative(shareUrl: string): Promise<YuanbaoResult | null> {
    let cookie: string = '';
    try {
      cookie = webview.WebCookieManager.fetchCookieSync(YUANBAO_HOME) || '';
    } catch (e) {
      cookie = '';
    }
    const hasHy: boolean = cookie.indexOf('hy_token=') >= 0 ||
      cookie.indexOf('hy_user=') >= 0;
    logInfo(`[r923] wxsph native hasHy=${hasHy} cookieLen=${cookie.length}`);
    if (!hasHy) {
      return null;
    }
    const body: string = JSON.stringify(
      { type: 'video_channel_url', url: shareUrl, scene: 1 });
    let timerId: number = -1;
    const cap: Promise<null> = new Promise<null>((resolve: (v: null) => void) => {
      timerId = setTimeout(() => resolve(null), 10000);
    });
    try {
      const resp: RawHttpResponse | null = await Promise.race([
        HttpClient.fetchRaw('https://yuanbao.tencent.com/api/weixin/get_parse_result',
          'POST', {
            'User-Agent': DESKTOP_UA,
            'Accept': 'application/json, text/plain, */*',
            'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
            'Content-Type': 'application/json',
            'Origin': 'https://yuanbao.tencent.com',
            'Referer': 'https://yuanbao.tencent.com/chat/',
            'Cookie': cookie,
            'x-language': 'zh-CN',
            'x-platform': 'web',
            'x-source': 'web',
            'x-webversion': '2.69.0'
          }, body, 0),
        cap
      ]);
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
      if (resp === null) {
        logWarn('[r923] wxsph native timeout status=-2');
        return { token: '', eid: '', playableUrl: '', status: -2 };
      }
      const text: string =
        new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
      const parsed: YuanbaoResult =
        WeixinChannelsShare.parseYuanbaoText(resp.code, text);
      logInfo(`[r923] wxsph native status=${resp.code} ` +
        `hasToken=${parsed.token.length > 0} hasEid=${parsed.eid.length > 0}`);
      return parsed;
    } catch (e) {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
      logWarn(`[r923] wxsph native failed: ${(e as Error).message}`);
      return { token: '', eid: '', playableUrl: '', status: -3 };
    }
  }

  /** 元宝页面上下文解析兜底：等页面稳定后带 x-* 头 fetch，8 秒 Abort */
  private static async yuanbaoParse(shareUrl: string,
    isCancelled: () => boolean): Promise<YuanbaoResult | null> {
    const native: YuanbaoResult | null =
      await WeixinChannelsShare.yuanbaoNative(shareUrl);
    if (native !== null && native.token.length > 0 && native.eid.length > 0) {
      return native;
    }
    if (native !== null && (native.status === 401 || native.status === 403)) {
      // 登录态失效：页面 fetch 同样带这份 cookie，不会更好，直接提示重登
      return native;
    }
    if (isCancelled()) {
      return null;
    }
    if (CdpPassiveSniffer.hasActiveSession()) {
      logWarn('[r923] wxsph host busy (passive session), skip page fallback');
      return native;
    }
    const controller: webview.WebviewController | null = SniffHost.getController();
    if (controller === null) {
      logWarn('[r923] wxsph no host controller');
      return native;
    }
    try {
      controller.setCustomUserAgent(DESKTOP_UA);
    } catch (e) {
    }
    try {
      let timerId: number = -1;
      const cap: Promise<boolean> = new Promise<boolean>(
        (resolve: (v: boolean) => void) => {
          timerId = setTimeout(() => resolve(false), 6000);
        });
      const loaded: boolean = await Promise.race(
        [SniffHost.loadPageEarly(YUANBAO_HOME), cap]);
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
      // 等 SPA 稳定（readyState complete 且路径不再跳），最多 4 秒；
      // 只记路径与 cookie 有无，不记值
      let pageState: string = '';
      const settleDeadline: number = Date.now() + 4000;
      while (Date.now() < settleDeadline && !isCancelled()) {
        try {
          pageState = await controller.runJavaScript(
            `document.readyState+'|'+location.pathname+'|'+` +
            `(document.cookie.indexOf('hy_token=')>=0?'hy':'nohy')`);
        } catch (e) {
          pageState = '';
        }
        if (pageState.startsWith('complete|')) {
          break;
        }
        await sleep(400);
      }
      logInfo(`[r923] wxsph yuanbao page loaded=${loaded} state=${pageState}`);
      const parsed: YuanbaoResult | null =
        await WeixinChannelsShare.yuanbaoFetch(controller, shareUrl, isCancelled);
      if (parsed !== null && parsed.token.length > 0 && parsed.eid.length > 0) {
        logInfo(`[r923] wxsph yuanbao page ok status=${parsed.status}`);
        return parsed;
      }
      logWarn(`[r923] wxsph yuanbao page status=` +
        `${parsed !== null ? parsed.status : -1}`);
      return parsed !== null ? parsed : native;
    } catch (e) {
      logWarn(`[r923] wxsph yuanbao failed: ${(e as Error).message}`);
      return native;
    } finally {
      try {
        controller.setCustomUserAgent('');
      } catch (e) {
      }
      SniffHost.blank('wxsph-done');
    }
  }

  private static async yuanbaoFetch(controller: webview.WebviewController,
    shareUrl: string, isCancelled: () => boolean): Promise<YuanbaoResult | null> {
    const script: string = `(function(){try{` +
      `window.__onedmWxSph={done:false,status:0,text:''};` +
      `var ctl=(typeof AbortController!=='undefined')?new AbortController():null;` +
      `var tm=ctl?setTimeout(function(){try{ctl.abort();}catch(e){}},8000):0;` +
      `fetch('https://yuanbao.tencent.com/api/weixin/get_parse_result',{` +
      `method:'POST',credentials:'include',signal:ctl?ctl.signal:undefined,` +
      `headers:{'content-type':'application/json','accept':'application/json, text/plain, */*',` +
      `'x-language':'zh-CN','x-platform':'web','x-source':'web','x-webversion':'2.69.0'},` +
      `body:JSON.stringify({type:'video_channel_url',url:${JSON.stringify(shareUrl)},scene:1})})` +
      `.then(function(r){return r.text().then(function(t){if(tm)clearTimeout(tm);` +
      `window.__onedmWxSph={done:true,status:r.status,text:t.substring(0,20000)};});})` +
      `.catch(function(e){if(tm)clearTimeout(tm);` +
      `window.__onedmWxSph={done:true,status:(e&&e.name==='AbortError')?-2:-3,` +
      `text:String(e&&e.name?e.name:e)};});` +
      `return 'started';}catch(e){return 'error';}})();`;
    try {
      await controller.runJavaScript(script);
    } catch (e) {
      return null;
    }
    const deadline: number = Date.now() + 9000;
    while (Date.now() < deadline && !isCancelled()) {
      await sleep(300);
      let raw: string = '';
      try {
        raw = await controller.runJavaScript(
          `JSON.stringify(window.__onedmWxSph||{done:false,status:0,text:''})`);
      } catch (e) {
        continue;
      }
      let state: Record<string, Object> | null = null;
      try {
        state = asRecord(JSON.parse(raw) as Object);
      } catch (e) {
        state = null;
      }
      if (state === null || state['done'] !== true) {
        continue;
      }
      const status: number = asNumber(state['status']);
      const text: string = asString(state['text']);
      if (status < 0) {
        logWarn(`[r923] wxsph yuanbao page fetch err=${text.substring(0, 60)}`);
      }
      return WeixinChannelsShare.parseYuanbaoText(status, text);
    }
    return null;
  }


  /** 浏览器里是否已有元宝登录 cookie（只判有无，值不记日志） */
  private static hasYuanbaoCookie(): boolean {
    try {
      const cookie: string = webview.WebCookieManager.fetchCookieSync(YUANBAO_HOME) || '';
      return cookie.indexOf('hy_token=') >= 0 || cookie.indexOf('hy_user=') >= 0;
    } catch (e) {
      return false;
    }
  }

  private static feedHasVideo(feed: Record<string, Object>): boolean {
    if (asString(feed['videoUrl']).startsWith('http')) {
      return true;
    }
    for (const codec of ['h264', 'h265']) {
      const node: Record<string, Object> | null = asRecord(feed[`${codec}VideoInfo`]);
      if (node !== null && asString(node['videoUrl']).startsWith('http')) {
        return true;
      }
    }
    return false;
  }

  /**
   * r924 免登录公开预览：匿名 get_feed_info（shortUri），正常响应 201。
   * 只取腾讯公开下发的字段；日志只记状态码与计数。
   */
  private static async fetchFeedAnon(id: string): Promise<FeedData> {
    const pageUrl: string =
      `https://channels.weixin.qq.com/finder-preview/pages/sph?id=${id}`;
    const rid: string =
      `${Date.now().toString(16)}${Math.floor(Math.random() * 65536).toString(16)}`;
    const apiUrl: string = `${FEED_API}?_rid=${rid}` +
      `&_pageUrl=${encodeURIComponent(pageUrl)}`;
    const body: string = JSON.stringify(
      { baseReq: { generalToken: '' }, shortUri: id } as FeedAnonBody);
    const resp: RawHttpResponse = await HttpClient.fetchRaw(apiUrl, 'POST', {
      'User-Agent': DESKTOP_UA,
      'Content-Type': 'application/json',
      'Referer': pageUrl,
      'Origin': 'https://channels.weixin.qq.com'
    }, body, 0);
    const root: Record<string, Object> | null = bodyJson(resp);
    const data: Record<string, Object> | null =
      root !== null ? asRecord(root['data']) : null;
    const feed: Record<string, Object> | null =
      data !== null ? asRecord(data['feedInfo']) : null;
    const author: Record<string, Object> | null =
      data !== null ? asRecord(data['authorInfo']) : null;
    if (feed !== null) {
      const picRaw: Object | undefined = feed['picInfo'];
      const picCount: number = Array.isArray(picRaw) ? picRaw.length : 0;
      logInfo(`[r924] wxsph anon http=${resp.code} ` +
        `video=${WeixinChannelsShare.feedHasVideo(feed)} pic=${picCount} ` +
        `cover=${asString(feed['coverUrl']).startsWith('http')} ` +
        `bgm=${asRecord(feed['bgmInfo']) !== null}`);
    } else {
      logWarn(`[r924] wxsph anon http=${resp.code} no feed`);
    }
    return { feed: feed, author: author, code: resp.code };
  }


  /**
   * r927：视频号解析服务器优先（设置→更多浏览器设置配置地址+令牌，
   * 内置默认值见 SettingsStore，正式版前删内置令牌）。
   * POST {地址}/parse {url} + Bearer 令牌，15 秒封顶；成功且有候选
   * 才用服务器候选，失败/无候选/未配置返回 null 落回 r924 本地路线。
   * 令牌不进日志，只记 ok/counts/partial。
   */
  /** r947：解析服务器是否已配置（竞速层据此决定只走本地还是并行） */
  private static serverConfigured(): boolean {
    const settings: SettingsStore = SettingsStore.getInstance();
    const base: string = settings.wxsphServerUrl.trim();
    const token: string = settings.wxsphServerToken.trim();
    return base.length > 0 && token.length > 0 &&
      (base.startsWith('https://') || base.startsWith('http://'));
  }

  private static async serverResolve(normalized: string, shareUrl: string,
    isCancelled: () => boolean): Promise<PageMediaResult | null> {
    const settings: SettingsStore = SettingsStore.getInstance();
    let base: string = settings.wxsphServerUrl.trim();
    const token: string = settings.wxsphServerToken.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (!WeixinChannelsShare.serverConfigured()) {
      return null;
    }
    const apiUrl: string = base.endsWith('/parse') ? base : `${base}/parse`;
    let timerId: number = -1;
    const cap: Promise<null> = new Promise<null>((resolve: (v: null) => void) => {
      timerId = setTimeout(() => resolve(null), 15000);
    });
    let resp: RawHttpResponse | null = null;
    try {
      resp = await Promise.race([
        HttpClient.fetchRaw(apiUrl, 'POST', {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'Authorization': `Bearer ${token}`
        }, JSON.stringify({ url: normalized }), 0),
        cap
      ]);
    } catch (e) {
      logWarn('[r927] wxsph server failed, fallback local');
      return null;
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
    }
    if (isCancelled()) {
      return null;
    }
    if (resp === null) {
      logWarn('[r927] wxsph server timeout, fallback local');
      return null;
    }
    const root: Record<string, Object> | null = bodyJson(resp);
    if (root === null || root['ok'] !== true) {
      logWarn(`[r927] wxsph server http=${resp.code} ok=false, fallback local`);
      return null;
    }
    const candRaw: Object | undefined = root['candidates'];
    const items: Object[] = Array.isArray(candRaw) ? candRaw as Object[] : [];
    const title: string = asString(root['title']).length > 0 ?
      asString(root['title']) : '微信视频号';
    const result: PageMediaResult = new PageMediaResult();
    result.pageUrl = shareUrl;
    result.title = title;
    const seen: Set<string> = new Set<string>();
    let videoCount: number = 0;
    let imageCount: number = 0;
    let audioCount: number = 0;
    for (const itemRaw of items) {
      const item: Record<string, Object> | null = asRecord(itemRaw);
      if (item === null) {
        continue;
      }
      const kind: string = asString(item['kind']);
      const url: string = asString(item['url']);
      if ((kind !== 'video' && kind !== 'image' && kind !== 'audio') ||
        !url.startsWith('http') || seen.has(url)) {
        continue;
      }
      seen.add(url);
      const fallbackExt: string = kind === 'video' ? 'mp4' :
        (kind === 'audio' ? 'mp3' : 'jpg');
      const format: string = asString(item['format']).length > 0 ?
        asString(item['format']) : extOfUrl(url, fallbackExt);
      const size: number = asNumber(item['size']);
      const candidate: PageMediaCandidate = new PageMediaCandidate();
      candidate.url = url;
      candidate.fileName = asString(item['fileName']).length > 0 ?
        asString(item['fileName']) :
        `${safeName(title, '微信视频号')}.${format}`;
      candidate.title = asString(item['title']).length > 0 ?
        asString(item['title']) : title;
      candidate.format = format;
      candidate.kind = kind;
      candidate.mainVideo = kind === 'video';
      candidate.isAudio = kind === 'audio';
      candidate.width = asNumber(item['width']);
      candidate.height = asNumber(item['height']);
      candidate.durationSec = asNumber(item['durationSec']) > 0 ?
        asNumber(item['durationSec']) : asNumber(item['duration']);
      candidate.estimatedBytes = size;
      candidate.sizeExact = size > 0;
      candidate.referer = asString(item['referer']).length > 0 ?
        asString(item['referer']) : REFERER;
      result.candidates.push(candidate);
      const option: QualityOption = new QualityOption();
      option.estimatedBytes = size;
      option.width = candidate.width;
      option.height = candidate.height;
      if (kind === 'video') {
        videoCount++;
        const codec: string = asString(item['codec']).length > 0 ?
          asString(item['codec']).toUpperCase() : 'H264';
        option.key = `wxsph-video-${codec.toLowerCase()}`;
        option.groupKey = 'wxsph:video';
        option.label = `视频 ${codec}` +
          (candidate.width > 0 && candidate.height > 0 ?
            ` ${candidate.width}×${candidate.height}` : '');
        option.subLabel = size > 0 ? '' : '大小待下载时确认';
      } else if (kind === 'image') {
        imageCount++;
        const isCover: boolean = candidate.fileName.indexOf('封面') >= 0;
        option.key = isCover ? 'wxsph-cover' : `wxsph-image-${imageCount}`;
        option.groupKey = isCover ? 'image-wxsph-cover' :
          `image-wxsph-${imageCount}`;
        option.label = isCover ? '封面图' : `图片 ${imageCount}`;
        option.subLabel = '大小待下载时确认';
      } else {
        audioCount++;
        option.key = 'wxsph-audio';
        option.groupKey = 'audio-wxsph';
        option.label = candidate.title.length > 0 && candidate.title !== title ?
          `背景音乐 · ${candidate.title}` : '背景音乐';
        option.subLabel = '大小待下载时确认';
      }
      result.options.push(option);
    }
    const partial: boolean = root['partial'] === true;
    logInfo(`[r927] wxsph server ok=true video=${videoCount} ` +
      `image=${imageCount} audio=${audioCount} partial=${partial} ` +
      `hasDecodeKey=${root['hasDecodeKey'] === true}`);
    if (result.candidates.length === 0) {
      return null;
    }
    const note: string = asString(root['note']);
    if (note.length > 0 && (partial || videoCount === 0)) {
      result.noteText = note;
    }
    return result;
  }

  /**
   * r947 建、r948 标名：Cloudflare（只有它挂元宝 cookie）与本地并行竞速；
   * 用户改了服务器地址则用其填的那台（source=server），默认 source=server-cf。质量门控：带视频候选的结果先到先用；
   * 图片-only 的 partial（本地匿名预览/服务器 cookie 过期）先扣住等
   * 另一路，避免本地图片抢先丢掉服务器视频；两路都无视频时优先
   * 服务器结果（图文作品口径不变），其次本地。服务器未配置只走本地。
   * 用户取消由 isCancelled 守卫，迟到结果丢弃只落日志。
   */
  static async resolve(shareUrl: string,
    isCancelled: () => boolean = (): boolean => false): Promise<PageMediaResult | null> {
    const id: string = WeixinChannelsShare.shareId(shareUrl);
    if (id.length === 0) {
      return null;
    }
    const normalized: string = `https://weixin.qq.com/sph/${id}`;
    if (!WeixinChannelsShare.serverConfigured()) {
      return await WeixinChannelsShare.resolveLocal(shareUrl, normalized, id,
        isCancelled);
    }
    const raceStart: number = Date.now();
    const serverSource: string =
      SettingsStore.getInstance().isDefaultParseServer() ?
        'server-cf' : 'server';
    logInfo(`[r948] race platform=weixin stage=race-start ` +
      `lanes=${serverSource}+local`);
    const hasVideo = (r: PageMediaResult | null): boolean => {
      if (r === null) {
        return false;
      }
      for (const c of r.candidates) {
        if (c.kind === 'video') {
          return true;
        }
      }
      return false;
    };
    return await new Promise<PageMediaResult | null>(
      (resolve: (v: PageMediaResult | null) => void) => {
        let settled: boolean = false;
        let doneCount: number = 0;
        let serverPartial: PageMediaResult | null = null;
        let localPartial: PageMediaResult | null = null;
        const onOutcome = (source: string,
          result: PageMediaResult | null): void => {
          const costMs: number = Date.now() - raceStart;
          if (settled) {
            logInfo(`[r948] race platform=weixin stage=race-late-discard ` +
              `source=${source} ok=${result !== null && result.candidates.length > 0} ` +
              `costMs=${costMs}`);
            return;
          }
          if (isCancelled()) {
            settled = true;
            resolve(null);
            return;
          }
          if (hasVideo(result)) {
            settled = true;
            logInfo(`[r948] race platform=weixin stage=race-win-${source} ` +
              `candidates=${(result as PageMediaResult).candidates.length} ` +
              `costMs=${costMs}`);
            resolve(result);
            return;
          }
          if (result !== null && result.candidates.length > 0) {
            if (source !== 'local') {
              serverPartial = result;
            } else {
              localPartial = result;
            }
            logInfo(`[r948] race platform=weixin stage=race-partial-hold ` +
              `source=${source} candidates=${result.candidates.length} ` +
              `costMs=${costMs}`);
          } else if (source === 'local' && result !== null) {
            // 本地失败结果带 noteText，两路都无候选时保留其提示
            localPartial = result;
          }
          doneCount++;
          if (doneCount >= 2) {
            settled = true;
            const best: PageMediaResult | null = serverPartial !== null &&
              serverPartial.candidates.length > 0 ? serverPartial :
              localPartial;
            logInfo(`[r948] race platform=weixin stage=race-settle-partial ` +
              `source=${best === serverPartial && best !== null ? serverSource : 'local'} ` +
              `costMs=${Date.now() - raceStart}`);
            resolve(best);
          }
        };
        WeixinChannelsShare.serverResolve(normalized, shareUrl, isCancelled)
          .then((r: PageMediaResult | null): void =>
              onOutcome(serverSource, r),
            (): void => onOutcome(serverSource, null));
        WeixinChannelsShare.resolveLocal(shareUrl, normalized, id, isCancelled)
          .then((r: PageMediaResult | null): void => onOutcome('local', r),
            (): void => onOutcome('local', null));
      });
  }

  /** 本地路线（r924 匿名预览 + 元宝登录态补全，口径不变） */
  private static async resolveLocal(shareUrl: string, normalized: string,
    id: string,
    isCancelled: () => boolean): Promise<PageMediaResult | null> {
    const failed: PageMediaResult = new PageMediaResult();
    failed.pageUrl = shareUrl;
    try {
      // r924 免登录优先：匿名公开预览先行，公开字段全出候选
      let anon: FeedData = { feed: null, author: null, code: 0 };
      try {
        anon = await WeixinChannelsShare.fetchFeedAnon(id);
      } catch (e) {
        logWarn(`[r924] wxsph anon failed: ${(e as Error).message}`);
      }
      if (isCancelled()) {
        return null;
      }
      let feed: Record<string, Object> | null = null;
      let author: Record<string, Object> | null = null;
      let partialNote: string = '';
      if (anon.feed !== null && WeixinChannelsShare.feedHasVideo(anon.feed)) {
        // 腾讯公开下发了视频流：免登录完整解析
        feed = anon.feed;
        author = anon.author;
        logInfo('[r924] wxsph anon complete, no login needed');
      } else if (WeixinChannelsShare.hasYuanbaoCookie()) {
        // 用户已自愿登录元宝：用其登录态补全视频/音频（不冒充、不绕过）
        const yuanbao: YuanbaoResult | null =
          await WeixinChannelsShare.yuanbaoParse(normalized, isCancelled);
        if (isCancelled()) {
          return null;
        }
        if (yuanbao !== null && yuanbao.token.length > 0 && yuanbao.eid.length > 0) {
          const pageUrl: string = yuanbao.playableUrl.startsWith('https://') ?
            yuanbao.playableUrl :
            `https://channels.weixin.qq.com/finder-preview/pages/sph?id=${id}`;
          const rid: string =
            `${Date.now().toString(16)}${Math.floor(Math.random() * 65536).toString(16)}`;
          const apiUrl: string = `${FEED_API}?_rid=${rid}` +
            `&_pageUrl=${encodeURIComponent(pageUrl)}`;
          const feedBody: FeedBody = {
            baseReq: { generalToken: yuanbao.token },
            exportId: yuanbao.eid
          };
          const resp: RawHttpResponse = await HttpClient.fetchRaw(apiUrl, 'POST', {
            'User-Agent': DESKTOP_UA,
            'Content-Type': 'application/json',
            'Referer': pageUrl,
            'Origin': 'https://channels.weixin.qq.com'
          }, JSON.stringify(feedBody), 0);
          const root: Record<string, Object> | null = bodyJson(resp);
          const data: Record<string, Object> | null =
            root !== null ? asRecord(root['data']) : null;
          feed = data !== null ? asRecord(data['feedInfo']) : null;
          author = data !== null ? asRecord(data['authorInfo']) : null;
          if (feed === null) {
            logWarn(`[r922] wxsph feed failed HTTP ${resp.code}`);
          }
        } else {
          const st: number = yuanbao !== null ? yuanbao.status : 0;
          logWarn(`[r923] wxsph yuanbao no token status=${st}`);
          if (st !== -2 && st !== -3) {
            logLoginHint(LOGIN_HINT_YUANBAO);
          }
          partialNote = (st === -2 || st === -3) ?
            '已免登录列出图片；视频/音频解析超时（网络到腾讯元宝不通），换网络后重试' :
            `已免登录列出图片；${LOGIN_HINT_YUANBAO}（登录可能已失效）`;
        }
      } else {
        logLoginHint(LOGIN_HINT_YUANBAO);
        partialNote = `已免登录列出图片；${LOGIN_HINT_YUANBAO}`;
      }
      if (feed === null && anon.feed !== null) {
        // 免登录部分结果：公开图片/图集照出，不假装有视频
        feed = anon.feed;
        author = anon.author;
      }
      if (feed === null) {
        failed.noteText = partialNote.length > 0 ? partialNote :
          '微信视频号解析失败：内容可能已删除、私密或需付费';
        return failed;
      }
      // 元宝 feed 缺图/封面/音乐时用匿名公开字段补齐（同作品公开数据）
      if (anon.feed !== null && feed !== anon.feed) {
        for (const key of ['coverUrl', 'picInfo', 'bgmInfo', 'description']) {
          const cur: Object | undefined = feed[key];
          const pub: Object | undefined = anon.feed[key];
          const curEmpty: boolean = cur === undefined || cur === null ||
            (typeof cur === 'string' && cur.length === 0) ||
            (Array.isArray(cur) && cur.length === 0);
          if (curEmpty && pub !== undefined && pub !== null) {
            feed[key] = pub;
          }
        }
        if (author === null) {
          author = anon.author;
        }
      }
      const nickname: string = author !== null ? asString(author['nickname']) : '';
      const desc: string = asString(feed['description']).trim();
      const title: string = desc.length > 0 ? desc :
        (nickname.length > 0 ? nickname : '微信视频号');
      const baseName: string = safeName(
        nickname.length > 0 && desc.length > 0 ? `${nickname}_${desc}` : title,
        '微信视频号');
      const result: PageMediaResult = new PageMediaResult();
      result.pageUrl = shareUrl;
      result.title = title;
      const seen: Set<string> = new Set<string>();
      let videoCount: number = 0;
      let imageCount: number = 0;
      let audioCount: number = 0;

      // 视频：h264 与 h265 都出（兼容优先 h264 在前）
      const codecs: string[] = ['h264', 'h265'];
      for (const codec of codecs) {
        const node: Record<string, Object> | null = asRecord(feed[`${codec}VideoInfo`]);
        let url: string = node !== null ? asString(node['videoUrl']) : '';
        if (!url.startsWith('http') && codec === 'h264') {
          url = asString(feed['videoUrl']);
        }
        if (!url.startsWith('http') || seen.has(url)) {
          continue;
        }
        seen.add(url);
        videoCount++;
        const width: number = node !== null ?
          firstNumber(node, ['width', 'videoWidth']) : 0;
        const height: number = node !== null ?
          firstNumber(node, ['height', 'videoHeight']) : 0;
        const duration: number = node !== null ?
          firstNumber(node, ['duration', 'durationSec', 'videoDuration']) : 0;
        const candidate: PageMediaCandidate = new PageMediaCandidate();
        candidate.url = url;
        candidate.fileName = `${baseName}.mp4`;
        candidate.title = title;
        candidate.format = 'mp4';
        candidate.kind = 'video';
        candidate.mainVideo = true;
        candidate.width = width;
        candidate.height = height;
        candidate.durationSec = duration > 1000 ? duration / 1000 : duration;
        candidate.referer = REFERER;
        const size: number = node !== null ?
          firstNumber(node, ['fileSize', 'size', 'videoSize']) : 0;
        candidate.estimatedBytes = size;
        candidate.sizeExact = size > 0;
        result.candidates.push(candidate);
        const option: QualityOption = new QualityOption();
        option.key = `wxsph-video-${codec}`;
        option.groupKey = 'wxsph:video';
        option.label = `视频 ${codec.toUpperCase()}` +
          (width > 0 && height > 0 ? ` ${width}×${height}` : '');
        option.subLabel = size > 0 ? '' : '大小待下载时确认';
        option.estimatedBytes = size;
        option.width = width;
        option.height = height;
        result.options.push(option);
      }

      // 图片：picInfo 图集全出；无图集时封面图
      const picRaw: Object | undefined = feed['picInfo'];
      const pics: Object[] = Array.isArray(picRaw) ? picRaw as Object[] : [];
      for (let i: number = 0; i < pics.length && imageCount < 50; i++) {
        const pic: Record<string, Object> | null = asRecord(pics[i]);
        if (pic === null) {
          continue;
        }
        const url: string = firstString(pic,
          ['url', 'picUrl', 'imageUrl', 'imgUrl', 'thumbUrl', 'coverUrl']);
        if (url.length === 0 || seen.has(url)) {
          continue;
        }
        seen.add(url);
        imageCount++;
        const ext: string = extOfUrl(url, 'jpg');
        const candidate: PageMediaCandidate = new PageMediaCandidate();
        candidate.url = url;
        candidate.fileName = `${baseName}_${imageCount}.${ext}`;
        candidate.title = title;
        candidate.format = ext;
        candidate.kind = 'image';
        candidate.width = firstNumber(pic, ['width', 'picWidth']);
        candidate.height = firstNumber(pic, ['height', 'picHeight']);
        candidate.referer = REFERER;
        result.candidates.push(candidate);
        const option: QualityOption = new QualityOption();
        option.key = `wxsph-image-${imageCount}`;
        option.groupKey = `image-wxsph-${imageCount}`;
        option.label = `图片 ${imageCount}`;
        option.subLabel = '大小待下载时确认';
        result.options.push(option);
      }
      if (imageCount === 0) {
        const cover: string = asString(feed['coverUrl']);
        if (cover.startsWith('http') && !seen.has(cover)) {
          seen.add(cover);
          imageCount++;
          const ext: string = extOfUrl(cover, 'jpg');
          const candidate: PageMediaCandidate = new PageMediaCandidate();
          candidate.url = cover;
          candidate.fileName = `${baseName}_封面.${ext}`;
          candidate.title = title;
          candidate.format = ext;
          candidate.kind = 'image';
          candidate.referer = REFERER;
          result.candidates.push(candidate);
          const option: QualityOption = new QualityOption();
          option.key = 'wxsph-cover';
          option.groupKey = 'image-wxsph-cover';
          option.label = '封面图';
          option.subLabel = '大小待下载时确认';
          result.options.push(option);
        }
      }

      // 音频：bgmInfo 背景音乐
      const bgm: Record<string, Object> | null = asRecord(feed['bgmInfo']);
      if (bgm !== null) {
        const url: string = firstString(bgm,
          ['bgmUrl', 'url', 'audioUrl', 'musicUrl']);
        if (url.length > 0 && !seen.has(url)) {
          seen.add(url);
          audioCount++;
          const bgmTitle: string = asString(bgm['bgmTitle']) ||
            asString(bgm['title']) || asString(bgm['name']);
          const ext: string = extOfUrl(url, 'mp3');
          const candidate: PageMediaCandidate = new PageMediaCandidate();
          candidate.url = url;
          candidate.fileName = `${safeName(bgmTitle, `${baseName}_背景音乐`)}.${ext}`;
          candidate.title = bgmTitle.length > 0 ? bgmTitle : title;
          candidate.format = ext;
          candidate.kind = 'audio';
          candidate.isAudio = true;
          candidate.durationSec = firstNumber(bgm, ['duration', 'durationSec']);
          candidate.referer = REFERER;
          result.candidates.push(candidate);
          const option: QualityOption = new QualityOption();
          option.key = 'wxsph-audio';
          option.groupKey = 'audio-wxsph';
          option.label = bgmTitle.length > 0 ? `背景音乐 · ${bgmTitle}` : '背景音乐';
          option.subLabel = '大小待下载时确认';
          result.options.push(option);
        }
      }

      const mediaType: number = asNumber(feed['mediaType']);
      // GitHub 现成方案（capty/ltaoo）：部分视频前 128KB ISAAC64 加密，
      // feedInfo.decodeKey 非 0 时直链下完需解密；先记有无供真机判定
      const hasDecodeKey: boolean =
        asString(feed['decodeKey']).length > 0 &&
        asString(feed['decodeKey']) !== '0' ||
        asNumber(feed['decodeKey']) !== 0;
      logInfo(`[r924] wxsph ok mediaType=${mediaType} video=${videoCount} ` +
        `image=${imageCount} audio=${audioCount} hasDecodeKey=${hasDecodeKey} ` +
        `partial=${partialNote.length > 0}`);
      if (result.candidates.length === 0) {
        failed.noteText = '微信视频号没有可下载的视频/图片/音频（可能已删除或私密）';
        return failed;
      }
      if (partialNote.length > 0 && videoCount === 0) {
        result.noteText = partialNote;
      } else if (videoCount === 0 && imageCount > 0) {
        result.noteText = '该作品为图文内容，没有视频流，已列出图片与音频';
      }
      return result;
    } catch (e) {
      logWarn(`[r922] wxsph failed: ${(e as Error).message}`);
      failed.noteText = '微信视频号解析失败，请稍后重试';
      return failed;
    }
  }
}
