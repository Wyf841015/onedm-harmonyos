/**
 * B站本地解析（r936 新增，移植解析服务器 worker.js parseBilibili）。
 * 此前 B站只有服务器解析（r929/r930），服务器不可用即报错；本文件
 * 把同一套公开接口搬到本地做兜底：BV/av 识别、b23.tv 短链跟跳、
 * 分P（?p=）、WBI 签名（nav 取 wbi_img 派生 mixin key，
 * HashUtil.md5Text 签名）、view 取 cid/title/pic/pages、
 * playurl 取流——fnval=0 的 durl 是音视频合一单文件（优先），
 * fnval=16 的 DASH 音视频分离，视频候选带 audioUrl/audioSizeBytes
 * 由派发层透传引擎下载后合并（同 YouTube 分离流口径），另出纯
 * 音频候选与封面图。view 被风控时兜底视频页 INITIAL_STATE /
 * pagelist 取元数据（同 worker）。
 *
 * 登录态：读浏览器现成的 B站 cookie（WebCookieManager，只在内存
 * 拼请求头，严禁落日志/落库，日志只记 login=0/1）；有 SESSDATA
 * 算已登录，playurl 按登录档请求更高 qn。未登录候选就是接口给
 * 的画质，不假报更高档。cookie 只发给 *.bilibili.com，短链跟跳
 * 的 b23.tv 等其它域不带。
 *
 * 大会员/付费/地区/试看/直播/番剧如实报错，不给半截文件。
 * 本类只出原始候选（同 DouyuLive 口径），ShareCandidate 组装在
 * ShareParser.bilibiliResult。
 */
import util from '@ohos.util';
import webview from '@ohos.web.webview';
import { HashUtil } from './HashUtil';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { logInfo } from '../utils/Logger';
import { LOGIN_HINT_BILIBILI_HD, LOGIN_HINT_BILIBILI_NEED, logLoginHint } from '../utils/LoginHints';
import { hostMatchesAny, hostnameOf } from '../utils/UrlUtils';

/** 一条原始候选（ShareParser 据此组装 ShareCandidate） */
export class BilibiliCandidate {
  /** 'video' | 'audio' | 'image' */
  kind: string = 'video';
  url: string = '';
  /** 展示标签（画质 + 说明，与服务器候选同口径） */
  label: string = '';
  fileName: string = '';
  width: number = 0;
  height: number = 0;
  /** 总大小（DASH 含分离音频轨）；0=未知 */
  sizeBytes: number = 0;
  /** true=sizeBytes 是码率×时长估算（durl 的 seg.size 是精确值） */
  sizeEstimated: boolean = false;
  /** DASH 分离音频轨地址（仅 DASH 视频候选填，引擎合并用） */
  audioUrl: string = '';
  /** sizeBytes 里包含的分离音频轨大小（估算） */
  audioSizeBytes: number = 0;
  thumbnailUrl: string = '';
}

/** 一次 B站本地解析结果；error 非空即失败（中文文案，可直接抛给 UI） */
export class BilibiliInfo {
  error: string = '';
  /** 解析时浏览器是否已登录 B站（有 SESSDATA） */
  login: boolean = false;
  title: string = '';
  author: string = '';
  cover: string = '';
  referer: string = '';
  candidates: BilibiliCandidate[] = [];
}

/** 链接里抠出的视频标识与分P序号（1 起） */
class BiliIds {
  bvid: string = '';
  aid: string = '';
  page: number = 1;
}

/** 一次接口调用结果；debug 只含各次尝试的 HTTP/code，不含签名与 cookie */
class ApiOutcome {
  status: number = 0;
  root: Record<string, Object> | null = null;
  debug: string = '';
}

/** DASH 视频轨挑中项（按画质档 id 去重后） */
class DashPick {
  id: number = 0;
  url: string = '';
  codec: string = '';
  width: number = 0;
  height: number = 0;
  bandwidth: number = 0;
}

const DESKTOP_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const MOBILE_UA: string =
  'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';
const API_BASE: string = 'https://api.bilibili.com';
const HOME_REFERER: string = 'https://www.bilibili.com/';

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}
function asArray(v: Object | undefined): Object[] {
  return Array.isArray(v) ? v as Object[] : [];
}
function asString(v: Object | undefined): string {
  return typeof v === 'string' ? v as string : '';
}
function asNumber(v: Object | undefined): number {
  if (typeof v === 'number' && Number.isFinite(v as number)) {
    return v as number;
  }
  if (typeof v === 'string') {
    const n: number = parseFloat(v as string);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}
function asBool(v: Object | undefined): boolean {
  return v === true || asNumber(v) !== 0;
}
function bodyText(resp: RawHttpResponse): string {
  try {
    return new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
  } catch (e) {
    return '';
  }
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

export class BilibiliShare {
  /** WBI mixin key 缓存（1 小时，同 worker） */
  private static mixinKey: string = '';
  private static mixinAt: number = 0;

  /**
   * 本地解析入口：吃 B站视频/短链地址，返回标题/封面/候选；
   * 失败 error 带中文原因。不抛错（同 DouyuLive.fetchInfo 口径）。
   */
  static async fetchInfo(url: string): Promise<BilibiliInfo> {
    const out: BilibiliInfo = new BilibiliInfo();
    // 浏览器登录态 cookie 只在内存用，不落日志/落库
    let cookie: string = '';
    try {
      cookie = webview.WebCookieManager.fetchCookieSync('https://www.bilibili.com/');
    } catch (e) {
      cookie = '';
    }
    out.login = /(^|;\s*)SESSDATA=[^;\s]/.test(cookie);
    try {
      await BilibiliShare.resolve(url, cookie, out);
    } catch (e) {
      if (out.error.length === 0) {
        out.error = `B站解析失败：${(e as Error).message}`;
      }
      out.candidates = [];
    }
    return out;
  }

  private static async resolve(url: string, cookie: string,
    out: BilibiliInfo): Promise<void> {
    const login: boolean = out.login;
    if (hostnameOf(url).startsWith('live.')) {
      out.error = 'B站直播不支持解析下载';
      return;
    }
    if (/\/bangumi\/play\/(ep|ss)\d+/i.test(url)) {
      out.error = BilibiliShare.bangumiError(login);
      return;
    }
    let ids: BiliIds = BilibiliShare.idsOf(url);
    if (ids.bvid.length === 0 && ids.aid.length === 0) {
      const finalUrl: string = await BilibiliShare.followShort(url, cookie);
      if (hostnameOf(finalUrl).startsWith('live.')) {
        out.error = 'B站直播不支持解析下载';
        return;
      }
      if (/\/bangumi\/play\/(ep|ss)\d+/i.test(finalUrl)) {
        out.error = BilibiliShare.bangumiError(login);
        return;
      }
      ids = BilibiliShare.idsOf(finalUrl);
      // 短链落点常带 ?p=，原链接的 p 优先（分享方指定分P）
      const origPage: number = BilibiliShare.idsOf(url).page;
      if (origPage > 1) {
        ids.page = origPage;
      }
    }
    if (ids.bvid.length === 0 && ids.aid.length === 0) {
      out.error = '无法识别B站 BV/av 号（短链展开失败）';
      return;
    }
    const idParams: Record<string, string> = {};
    if (ids.bvid.length > 0) {
      idParams['bvid'] = ids.bvid;
    } else {
      idParams['aid'] = ids.aid;
    }
    // view 普通版在部分出口几乎必 -412，先签名版（同 worker）
    const viewOutcome: ApiOutcome = await BilibiliShare.api(
      '/x/web-interface/view', '/x/web-interface/wbi/view', idParams, true, cookie);
    let data: Record<string, Object> | null =
      BilibiliShare.okData(viewOutcome.root);
    if (data === null) {
      if (!BilibiliShare.isBanned(viewOutcome)) {
        out.error = BilibiliShare.apiError('视频信息', viewOutcome, false, login);
        return;
      }
      // 接口风控兜底：视频页 INITIAL_STATE → pagelist（只有 cid/分P）
      data = await BilibiliShare.pageData(ids, cookie);
      if (data === null) {
        data = await BilibiliShare.pagelistData(ids, idParams, cookie);
      }
      if (data === null) {
        out.error = BilibiliShare.apiError('视频信息', viewOutcome, false, login);
        return;
      }
    }
    const bvid: string = asString(data['bvid']).length > 0 ?
      asString(data['bvid']) : ids.bvid;
    const title: string = asString(data['title']).length > 0 ?
      asString(data['title']) : 'B站视频';
    const owner: Record<string, Object> | null = asRecord(data['owner']);
    const author: string = owner !== null ? asString(owner['name']) : '';
    const pic: string = asString(data['pic']).replace(/^http:\/\//, 'https://');
    const pages: Record<string, Object>[] = [];
    for (const node of asArray(data['pages'])) {
      const rec: Record<string, Object> | null = asRecord(node);
      if (rec !== null) {
        pages.push(rec);
      }
    }
    if (pages.length > 0 && ids.page > pages.length) {
      out.error = `B站分P不存在（共 ${pages.length} P，链接为第 ${ids.page} P）`;
      return;
    }
    const page: Record<string, Object> | null =
      pages.length > 0 ? pages[ids.page - 1] : null;
    const cid: number = page !== null && asNumber(page['cid']) > 0 ?
      asNumber(page['cid']) : asNumber(data['cid']);
    if (cid <= 0) {
      out.error = 'B站视频无可用 cid（可能为付费/受限内容）';
      return;
    }
    const pageDur: number = page !== null && asNumber(page['duration']) > 0 ?
      asNumber(page['duration']) : asNumber(data['duration']);
    const part: string = page !== null ? asString(page['part']) : '';
    const fullTitle: string = pages.length > 1 && part.length > 0 && part !== title ?
      `${title} - ${part}` : title;
    const base: string = safeName(
      author.length > 0 ? `${author}_${fullTitle}` : fullTitle, 'B站视频');
    const referer: string = bvid.length > 0 ?
      `https://www.bilibili.com/video/${bvid}/` : HOME_REFERER;
    const rights: Record<string, Object> | null = asRecord(data['rights']);
    const paid: boolean = (rights !== null &&
      (asNumber(rights['pay']) !== 0 || asNumber(rights['ugc_pay']) !== 0 ||
        asNumber(rights['arc_pay']) !== 0)) ||
      asBool(data['is_upower_exclusive']);

    // 取流两路：durl 单文件优先，DASH 分离流补画质档
    const durlOutcome: ApiOutcome = await BilibiliShare.api(
      '/x/player/playurl', '/x/player/wbi/playurl',
      BilibiliShare.playParams(bvid, data, ids, cid, 0, login), false, cookie);
    const dashOutcome: ApiOutcome = await BilibiliShare.api(
      '/x/player/playurl', '/x/player/wbi/playurl',
      BilibiliShare.playParams(bvid, data, ids, cid, 16, login), false, cookie);
    const durlData: Record<string, Object> | null =
      BilibiliShare.okData(durlOutcome.root);
    const dashData: Record<string, Object> | null =
      BilibiliShare.okData(dashOutcome.root);
    if (durlData === null && dashData === null) {
      const useDash: boolean = dashOutcome.root !== null &&
        asNumber(dashOutcome.root['code']) !== 0;
      out.error = BilibiliShare.apiError('取流',
        useDash ? dashOutcome : durlOutcome, paid, login);
      return;
    }
    // 试看判定：接口时长远短于分P时长，或显式 preview 标记
    const gotMs: number = Math.max(
      durlData !== null ? asNumber(durlData['timelength']) : 0,
      dashData !== null ? asNumber(dashData['timelength']) : 0);
    const previewFlag: boolean =
      (paid && asBool(data['is_upower_preview'])) ||
      BilibiliShare.isPreview(durlData) || BilibiliShare.isPreview(dashData);
    if (previewFlag || (pageDur > 60 && gotMs > 0 && gotMs / 1000 < pageDur * 0.8)) {
      out.error = login ?
        'B站该视频只有试看（大会员/付费/地区限制），当前账号无法解析完整内容' :
        'B站该视频未登录只有试看（大会员/付费/地区限制），无法解析完整内容';
      return;
    }
    const durationSec: number = pageDur > 0 ? pageDur :
      (gotMs > 0 ? gotMs / 1000 : 0);

    const candidates: BilibiliCandidate[] = [];
    const seen: Set<string> = new Set<string>();
    const usedNames: string[] = [];
    const addCand = (c: BilibiliCandidate): void => {
      if (!c.url.startsWith('http') || seen.has(c.url)) {
        return;
      }
      seen.add(c.url);
      c.fileName = BilibiliShare.dedupeName(c.fileName, usedNames);
      candidates.push(c);
    };

    // DASH 音频轨（最高码率一条，视频候选合并用 + 纯音频候选共用）
    const dash: Record<string, Object> | null =
      dashData !== null ? asRecord(dashData['dash']) : null;
    let dashAudio: Record<string, Object> | null = null;
    if (dash !== null) {
      for (const node of asArray(dash['audio'])) {
        const rec: Record<string, Object> | null = asRecord(node);
        if (rec === null ||
          !BilibiliShare.baseUrlOf(rec).startsWith('http')) {
          continue;
        }
        if (dashAudio === null ||
          asNumber(rec['bandwidth']) > asNumber(dashAudio['bandwidth'])) {
          dashAudio = rec;
        }
      }
    }
    const audioUrl: string = dashAudio !== null ?
      BilibiliShare.baseUrlOf(dashAudio) : '';
    const audioSize: number = dashAudio !== null && durationSec > 0 ?
      Math.round(asNumber(dashAudio['bandwidth']) * durationSec / 8) : 0;

    // 1) durl 单文件（音视频合一，优先）
    const durls: Record<string, Object>[] = [];
    if (durlData !== null) {
      for (const node of asArray(durlData['durl'])) {
        const rec: Record<string, Object> | null = asRecord(node);
        if (rec !== null) {
          durls.push(rec);
        }
      }
    }
    const durlQuality: number = durlData !== null ?
      asNumber(durlData['quality']) : 0;
    const dimRec: Record<string, Object> | null =
      (page !== null ? asRecord(page['dimension']) : null) ??
        asRecord(data['dimension']);
    let dimW: number = dimRec !== null ? asNumber(dimRec['width']) : 0;
    let dimH: number = dimRec !== null ? asNumber(dimRec['height']) : 0;
    if (dimRec !== null && asNumber(dimRec['rotate']) === 1) {
      const t: number = dimW;
      dimW = dimH;
      dimH = t;
    }
    const qh: number = BilibiliShare.qualityHeight(durlQuality);
    let durlW: number = qh > 0 ? Math.round(qh * 16 / 9) : 0;
    let durlH: number = qh;
    if (dimW > 0 && dimH > 0) {
      const scale: number = qh > 0 ? Math.min(1, qh / Math.min(dimW, dimH)) : 1;
      durlW = Math.round(dimW * scale);
      durlH = Math.round(dimH * scale);
    }
    for (let i: number = 0; i < durls.length; i++) {
      const seg: Record<string, Object> = durls[i];
      const segUrl: string = asString(seg['url']);
      const ext: string = extOfUrl(segUrl, 'mp4');
      const c: BilibiliCandidate = new BilibiliCandidate();
      c.kind = 'video';
      c.url = segUrl;
      c.label = BilibiliShare.videoLabel(durlH,
        durls.length > 1 ? `完整文件分段${i + 1}/${durls.length}` : '完整文件');
      c.fileName = base + (durlH > 0 ? `_${durlH}P` : '') +
        (durls.length > 1 ? `_part${i + 1}` : '') + `.${ext}`;
      c.width = durlW;
      c.height = durlH;
      c.sizeBytes = Math.trunc(asNumber(seg['size']));
      c.sizeEstimated = false;
      c.thumbnailUrl = pic;
      addCand(c);
    }

    // 2) DASH 视频轨（按画质档去重，优先 h264 兼容性；带 audioUrl 合并）
    const byQuality: Map<number, DashPick> = new Map<number, DashPick>();
    if (dash !== null) {
      for (const node of asArray(dash['video'])) {
        const rec: Record<string, Object> | null = asRecord(node);
        if (rec === null) {
          continue;
        }
        const trackUrl: string = BilibiliShare.baseUrlOf(rec);
        if (!trackUrl.startsWith('http')) {
          continue;
        }
        const pick: DashPick = new DashPick();
        pick.id = asNumber(rec['id']);
        pick.url = trackUrl;
        pick.codec = BilibiliShare.codecName(
          asString(rec['codecs']), asNumber(rec['codecid']));
        pick.width = Math.trunc(asNumber(rec['width']));
        pick.height = Math.trunc(asNumber(rec['height']));
        pick.bandwidth = asNumber(rec['bandwidth']);
        const prev: DashPick | undefined = byQuality.get(pick.id);
        if (prev === undefined ||
          BilibiliShare.codecRank(pick.codec) < BilibiliShare.codecRank(prev.codec) ||
          (BilibiliShare.codecRank(pick.codec) ===
            BilibiliShare.codecRank(prev.codec) &&
            pick.bandwidth > prev.bandwidth)) {
          byQuality.set(pick.id, pick);
        }
      }
    }
    const dashVideos: DashPick[] = [];
    byQuality.forEach((pick: DashPick) => {
      dashVideos.push(pick);
    });
    dashVideos.sort((a: DashPick, b: DashPick): number =>
      b.height - a.height || b.bandwidth - a.bandwidth);
    const dashTop: DashPick[] = dashVideos.slice(0, 6);
    for (const pick of dashTop) {
      const vSize: number = durationSec > 0 ?
        Math.round(pick.bandwidth * durationSec / 8) : 0;
      const c: BilibiliCandidate = new BilibiliCandidate();
      c.kind = 'video';
      c.url = pick.url;
      c.label = BilibiliShare.videoLabel(pick.height,
        audioUrl.length > 0 ? 'DASH合并音频' : 'DASH无声轨');
      c.fileName = base + (pick.height > 0 ? `_${pick.height}P` : '') + '.mp4';
      c.width = pick.width;
      c.height = pick.height;
      c.sizeBytes = vSize > 0 && audioSize > 0 ? vSize + audioSize : vSize;
      c.sizeEstimated = c.sizeBytes > 0;
      c.audioUrl = audioUrl;
      c.audioSizeBytes = audioUrl.length > 0 ? audioSize : 0;
      c.thumbnailUrl = pic;
      addCand(c);
    }

    // 3) 纯音频 + 4) 封面图
    if (audioUrl.length > 0) {
      const c: BilibiliCandidate = new BilibiliCandidate();
      c.kind = 'audio';
      c.url = audioUrl;
      c.label = '音频';
      c.fileName = `${base}_audio.m4a`;
      c.sizeBytes = audioSize;
      c.sizeEstimated = audioSize > 0;
      c.thumbnailUrl = pic;
      addCand(c);
    }
    if (pic.startsWith('http')) {
      const ext: string = extOfUrl(pic, 'jpg');
      const c: BilibiliCandidate = new BilibiliCandidate();
      c.kind = 'image';
      c.url = pic;
      c.label = '封面';
      c.fileName = `${base}_cover.${ext}`;
      c.thumbnailUrl = pic;
      addCand(c);
    }

    let hasVideo: boolean = false;
    for (const c of candidates) {
      if (c.kind === 'video') {
        hasVideo = true;
      }
    }
    if (!hasVideo) {
      out.error = paid ?
        (login ? 'B站付费/充电专属视频，当前账号无法解析完整内容' :
          'B站付费/充电专属视频，未登录无法解析完整内容') :
        'B站未返回可下载视频流（可能为大会员/地区限制）';
      return;
    }
    // 画质上限如实记日志：accept_quality 最高档 vs 实际拿到的最高档
    // （未登录受限时 accept 更高，候选仍以实际取流为准，不假报）
    let acceptMax: number = 0;
    for (const src of [dashData, durlData]) {
      if (src !== null) {
        for (const q of asArray(src['accept_quality'])) {
          acceptMax = Math.max(acceptMax, asNumber(q));
        }
      }
    }
    let gotQuality: number = durlQuality;
    for (const pick of dashTop) {
      gotQuality = Math.max(gotQuality, pick.id);
    }
    logInfo(`[r936] bilibili acceptMax=${acceptMax} got=${gotQuality} ` +
      `login=${login ? 1 : 0} pages=${pages.length} page=${ids.page}`);
    if (!login) {
      // r951：未登录画质上限写清日志，用户看日志就知道去哪登录拿高清
      logLoginHint(LOGIN_HINT_BILIBILI_HD);
    }
    out.title = fullTitle;
    out.author = author;
    out.cover = pic;
    out.referer = referer;
    out.candidates = candidates;
  }

  private static bangumiError(login: boolean): string {
    return login ?
      'B站番剧/影视暂不支持解析下载（大会员/地区授权内容）' :
      'B站番剧/影视多为大会员或地区授权内容，未登录不解析';
  }

  private static videoLabel(height: number, note: string): string {
    const head: string = height > 0 ? `视频 ${height}P` : '视频';
    return note.length > 0 ? `${head} · ${note}` : head;
  }

  private static dedupeName(name: string, used: string[]): string {
    if (used.indexOf(name) < 0) {
      used.push(name);
      return name;
    }
    const dot: number = name.lastIndexOf('.');
    const stem: string = dot > 0 ? name.substring(0, dot) : name;
    const ext: string = dot > 0 ? name.substring(dot) : '';
    let n: number = 2;
    let candidate: string = `${stem}-${n}${ext}`;
    while (used.indexOf(candidate) >= 0) {
      n++;
      candidate = `${stem}-${n}${ext}`;
    }
    used.push(candidate);
    return candidate;
  }

  private static idsOf(url: string): BiliIds {
    const ids: BiliIds = new BiliIds();
    let decoded: string = url;
    try {
      decoded = decodeURIComponent(url);
    } catch (e) {
      decoded = url;
    }
    const bv: RegExpExecArray | null =
      /\b(BV[0-9A-Za-z]{10})\b/.exec(decoded) ??
      /[?&]bvid=(BV[0-9A-Za-z]{10})/.exec(decoded);
    if (bv !== null) {
      ids.bvid = bv[1];
    }
    const av: RegExpExecArray | null =
      /(?:^|\/)av(\d+)(?:[/?#]|$)/i.exec(url) ?? /[?&]aid=(\d+)/.exec(url);
    if (av !== null) {
      ids.aid = av[1];
    }
    const p: RegExpExecArray | null = /[?&]p=(\d+)/.exec(url);
    if (p !== null) {
      const page: number = parseInt(p[1], 10);
      ids.page = isNaN(page) || page < 1 ? 1 : page;
    }
    return ids;
  }

  /**
   * b23.tv 等短链展开（r945 多路兜底）：桌面 UA 手动跟跳 → 移动 UA
   * 手动跟跳 → 自动跟跳扫正文（canonical/og:url/BV）。只跟 B站系
   * 域名，抠到 BV/av 即停；日志只记跳数/状态码/host，不记完整链接。
   */
  private static async followShort(url: string, cookie: string): Promise<string> {
    const uas: string[] = [DESKTOP_UA, MOBILE_UA];
    for (let round: number = 0; round < uas.length; round++) {
      let cur: string = url;
      for (let i: number = 0; i < 6; i++) {
        const resp: RawHttpResponse | null = await BilibiliShare.getRaw(
          cur, cookie, HOME_REFERER, 'text/html', uas[round], 0);
        if (resp === null) {
          logInfo(`[r945] b23 hop round=${round} i=${i} resp=null`);
          break;
        }
        logInfo(`[r945] b23 hop round=${round} i=${i} code=${resp.code} ` +
          `host=${hostnameOf(cur)}`);
        if (!BilibiliShare.isRedirect(resp.code)) {
          const fromBody: string = BilibiliShare.urlFromBody(bodyText(resp));
          if (fromBody.length > 0) {
            return fromBody;
          }
          break;
        }
        const loc: string = BilibiliShare.locationOf(resp);
        if (loc.length === 0) {
          break;
        }
        const next: string = BilibiliShare.resolveLocation(cur, loc);
        const ids: BiliIds = BilibiliShare.idsOf(next);
        if (ids.bvid.length > 0 || ids.aid.length > 0 ||
          /\/bangumi\/play\/(ep|ss)\d+/i.test(next) ||
          hostnameOf(next).startsWith('live.')) {
          return next;
        }
        if (!hostMatchesAny(hostnameOf(next),
          ['bilibili.com', 'b23.tv', 'bilibili.tv', 'bjt.tv'])) {
          break;
        }
        cur = next;
      }
    }
    // 自动跟跳兜底：系统跟完重定向后扫最终页正文抠 BV/canonical
    const resp: RawHttpResponse | null = await BilibiliShare.getRaw(
      url, cookie, HOME_REFERER, 'text/html', MOBILE_UA, -1);
    if (resp !== null) {
      logInfo(`[r945] b23 auto code=${resp.code} bytes=${resp.body.byteLength}`);
      const fromBody: string = BilibiliShare.urlFromBody(bodyText(resp));
      if (fromBody.length > 0) {
        return fromBody;
      }
    }
    return url;
  }

  /** 从页面正文抠视频地址（canonical/og:url/裸 BV/av） */
  private static urlFromBody(html: string): string {
    if (html.length === 0) {
      return '';
    }
    const canon: RegExpExecArray | null =
      /rel=["']canonical["'][^>]*href=["']([^"']+)["']/i.exec(html) ??
      /property=["']og:url["'][^>]*content=["']([^"']+)["']/i.exec(html);
    if (canon !== null) {
      const ids: BiliIds = BilibiliShare.idsOf(canon[1]);
      if (ids.bvid.length > 0 || ids.aid.length > 0) {
        return canon[1];
      }
    }
    const bv: RegExpExecArray | null = /\b(BV[0-9A-Za-z]{10})\b/.exec(html);
    if (bv !== null) {
      return `https://www.bilibili.com/video/${bv[1]}/`;
    }
    return '';
  }

  private static isRedirect(code: number): boolean {
    return code === 301 || code === 302 || code === 303 ||
      code === 307 || code === 308;
  }

  private static locationOf(resp: RawHttpResponse): string {
    for (const key of Object.keys(resp.headers)) {
      if (key.toLowerCase() === 'location') {
        const v: string = resp.headers[key];
        return typeof v === 'string' ? v.trim() : '';
      }
    }
    return '';
  }

  private static resolveLocation(cur: string, loc: string): string {
    if (/^https?:\/\//i.test(loc)) {
      return loc;
    }
    const schemeEnd: number = cur.indexOf('://');
    if (schemeEnd < 0) {
      return loc;
    }
    const scheme: string = cur.substring(0, schemeEnd);
    if (loc.startsWith('//')) {
      return `${scheme}:${loc}`;
    }
    const rest: string = cur.substring(schemeEnd + 3);
    const slash: number = rest.indexOf('/');
    const origin: string = slash >= 0 ?
      cur.substring(0, schemeEnd + 3 + slash) : cur;
    if (loc.startsWith('/')) {
      return origin + loc;
    }
    const pathEnd: number = cur.lastIndexOf('/');
    return (pathEnd > schemeEnd + 2 ? cur.substring(0, pathEnd + 1) :
      `${origin}/`) + loc;
  }

  /** GET 原始响应；cookie 只发 *.bilibili.com；maxRedirects 0=手动跟跳 */
  private static async getRaw(url: string, cookie: string, referer: string,
    accept: string, ua: string = DESKTOP_UA,
    maxRedirects: number = 0): Promise<RawHttpResponse | null> {
    const headers: Record<string, string> = {
      'User-Agent': ua,
      'Referer': referer,
      'Accept': accept
    };
    if (cookie.length > 0 &&
      hostMatchesAny(hostnameOf(url), ['bilibili.com'])) {
      headers['Cookie'] = cookie;
    }
    try {
      return await HttpClient.fetchRaw(url, 'GET', headers, '', maxRedirects);
    } catch (e) {
      logInfo(`[r945] bilibili getRaw fail host=${hostnameOf(url)} ` +
        `err=${(e as Error).message.substring(0, 80)}`);
      return null;
    }
  }

  private static async getJson(url: string,
    cookie: string): Promise<ApiOutcome> {
    const out: ApiOutcome = new ApiOutcome();
    const resp: RawHttpResponse | null =
      await BilibiliShare.getRaw(url, cookie, HOME_REFERER, 'application/json');
    if (resp === null) {
      return out;
    }
    out.status = resp.code;
    try {
      out.root = asRecord(JSON.parse(bodyText(resp)) as Object);
    } catch (e) {
      out.root = null;
    }
    return out;
  }

  private static queryOf(params: Record<string, string>): string {
    const keys: string[] = Object.keys(params).sort();
    const parts: string[] = [];
    for (const k of keys) {
      parts.push(`${encodeURIComponent(k)}=${encodeURIComponent(params[k])}`);
    }
    return parts.join('&');
  }

  /**
   * 接口双路：普通版与 WBI 签名版按 wbiFirst 定首选，首选被风控
   * （412/-412/-403/无响应）再试另一条；业务错误（-404 等）不重试。
   */
  private static async api(plainPath: string, wbiPath: string,
    params: Record<string, string>, wbiFirst: boolean,
    cookie: string): Promise<ApiOutcome> {
    const attempts: string[] = [];
    let last: ApiOutcome | null = null;
    for (let step: number = 0; step < 2; step++) {
      const useWbi: boolean = wbiFirst ? step === 0 : step === 1;
      let outcome: ApiOutcome | null = null;
      if (useWbi) {
        outcome = await BilibiliShare.tryWbi(wbiPath, params, cookie, attempts);
      } else {
        outcome = await BilibiliShare.getJson(
          `${API_BASE}${plainPath}?${BilibiliShare.queryOf(params)}`, cookie);
        attempts.push(`plain ${outcome.status}/` +
          `${outcome.root !== null ? asNumber(outcome.root['code']) : '-'}`);
      }
      if (outcome === null) {
        continue;
      }
      last = outcome;
      if (outcome.root !== null && asNumber(outcome.root['code']) === 0) {
        outcome.debug = attempts.join(' ');
        return outcome;
      }
      if (!BilibiliShare.isBanned(outcome)) {
        break;
      }
    }
    const out: ApiOutcome = last ?? new ApiOutcome();
    out.debug = attempts.join(' ');
    return out;
  }

  private static async tryWbi(wbiPath: string,
    params: Record<string, string>, cookie: string,
    attempts: string[]): Promise<ApiOutcome | null> {
    if (wbiPath.length === 0) {
      return null;
    }
    const mixin: string = await BilibiliShare.mixin(cookie);
    if (mixin.length === 0) {
      attempts.push('wbi no-mixin');
      return null;
    }
    const signed: Record<string, string> = {};
    for (const k of Object.keys(params)) {
      signed[k] = params[k];
    }
    signed['wts'] = `${Math.floor(Date.now() / 1000)}`;
    const query: string = BilibiliShare.queryOf(signed);
    const wRid: string = await HashUtil.md5Text(query + mixin);
    const outcome: ApiOutcome = await BilibiliShare.getJson(
      `${API_BASE}${wbiPath}?${query}&w_rid=${wRid}`, cookie);
    attempts.push(`wbi ${outcome.status}/` +
      `${outcome.root !== null ? asNumber(outcome.root['code']) : '-'}`);
    return outcome;
  }

  private static isBanned(outcome: ApiOutcome): boolean {
    if (outcome.status === 412 || outcome.root === null) {
      return true;
    }
    const code: number = asNumber(outcome.root['code']);
    return code === -412 || code === -403;
  }

  private static okData(root: Record<string, Object> | null):
    Record<string, Object> | null {
    if (root === null || asNumber(root['code']) !== 0) {
      return null;
    }
    return asRecord(root['data']);
  }

  private static apiError(stage: string, outcome: ApiOutcome,
    paid: boolean, login: boolean): string {
    const code: number = outcome.root !== null ?
      asNumber(outcome.root['code']) : 0;
    const msg: string = outcome.root !== null ?
      asString(outcome.root['message']).substring(0, 80) : '';
    if (outcome.status === 412 || code === -412) {
      return `B站${stage}被风控拦截（-412），请稍后重试` +
        (outcome.debug.length > 0 ? `（${outcome.debug}）` : '');
    }
    if (code === -404) {
      return 'B站视频不存在、已删除或为私密视频';
    }
    if (code === -101 && !login) {
      logLoginHint(LOGIN_HINT_BILIBILI_NEED);
      return `B站解析失败：${LOGIN_HINT_BILIBILI_NEED}`;
    }
    if (code === -403 || code === 62002 || code === 62004 || code === -10403) {
      return (login ? 'B站视频受权限/地区限制，当前账号无法解析' :
        'B站视频受权限/地区限制，未登录无法解析') +
        (msg.length > 0 ? `（${msg}）` : '');
    }
    if (paid) {
      return login ? 'B站付费/充电专属视频，当前账号无法解析完整内容' :
        'B站付费/充电专属视频，未登录无法解析完整内容';
    }
    return `B站${stage}失败（HTTP ${outcome.status}，code ${code}` +
      `${msg.length > 0 ? `，${msg}` : ''}）`;
  }

  /** WBI mixin key：nav 取 wbi_img 派生，nav 被风控时首页兜底 */
  private static async mixin(cookie: string): Promise<string> {
    if (BilibiliShare.mixinKey.length > 0 &&
      Date.now() - BilibiliShare.mixinAt < 3600000) {
      return BilibiliShare.mixinKey;
    }
    const nav: ApiOutcome = await BilibiliShare.getJson(
      `${API_BASE}/x/web-interface/nav`, cookie);
    const navData: Record<string, Object> | null =
      nav.root !== null ? asRecord(nav.root['data']) : null;
    const wbi: Record<string, Object> | null =
      navData !== null ? asRecord(navData['wbi_img']) : null;
    if (wbi !== null) {
      const key: string = BilibiliShare.mixinFromKeys(
        BilibiliShare.keyOfUrl(asString(wbi['img_url'])),
        BilibiliShare.keyOfUrl(asString(wbi['sub_url'])));
      if (key.length > 0) {
        return key;
      }
    }
    const resp: RawHttpResponse | null = await BilibiliShare.getRaw(
      HOME_REFERER, cookie, HOME_REFERER, 'text/html');
    if (resp !== null && resp.code === 200) {
      const html: string = bodyText(resp);
      const img: RegExpExecArray | null =
        /"wbiImgKey":"([0-9a-f]{32})"/.exec(html);
      const sub: RegExpExecArray | null =
        /"wbiSubKey":"([0-9a-f]{32})"/.exec(html);
      if (img !== null && sub !== null) {
        return BilibiliShare.mixinFromKeys(img[1], sub[1]);
      }
    }
    return '';
  }

  private static keyOfUrl(url: string): string {
    const seg: string = url.split('/').pop() ?? '';
    return seg.split('.')[0];
  }

  private static mixinFromKeys(img: string, sub: string): string {
    const table: number[] = [46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31,
      58, 3, 45, 35, 27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38,
      41, 13, 37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
      22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52];
    const orig: string = img + sub;
    let key: string = '';
    for (const i of table) {
      key += i < orig.length ? orig.charAt(i) : '';
    }
    key = key.substring(0, 32);
    if (key.length === 32) {
      BilibiliShare.mixinKey = key;
      BilibiliShare.mixinAt = Date.now();
      return key;
    }
    return '';
  }

  /** view 被风控时的元数据兜底：视频页 INITIAL_STATE.videoData */
  private static async pageData(ids: BiliIds,
    cookie: string): Promise<Record<string, Object> | null> {
    let cur: string = `https://www.bilibili.com/video/` +
      `${ids.bvid.length > 0 ? ids.bvid : `av${ids.aid}`}/`;
    for (let i: number = 0; i < 4; i++) {
      const resp: RawHttpResponse | null = await BilibiliShare.getRaw(
        cur, cookie, HOME_REFERER, 'text/html');
      if (resp === null) {
        return null;
      }
      if (BilibiliShare.isRedirect(resp.code)) {
        const loc: string = BilibiliShare.locationOf(resp);
        if (loc.length === 0) {
          return null;
        }
        const next: string = BilibiliShare.resolveLocation(cur, loc);
        if (!hostMatchesAny(hostnameOf(next), ['bilibili.com', 'b23.tv'])) {
          return null;
        }
        cur = next;
        continue;
      }
      if (resp.code !== 200) {
        return null;
      }
      const html: string = bodyText(resp);
      if (BilibiliShare.mixinKey.length === 0) {
        const img: RegExpExecArray | null =
          /"wbiImgKey":"([0-9a-f]{32})"/.exec(html);
        const sub: RegExpExecArray | null =
          /"wbiSubKey":"([0-9a-f]{32})"/.exec(html);
        if (img !== null && sub !== null) {
          BilibiliShare.mixinFromKeys(img[1], sub[1]);
        }
      }
      const state: Record<string, Object> | null =
        BilibiliShare.sliceInitialState(html);
      const vd: Record<string, Object> | null =
        state !== null ? asRecord(state['videoData']) : null;
      return vd !== null && asNumber(vd['cid']) > 0 ? vd : null;
    }
    return null;
  }

  /** pagelist 兜底（只有 cid/分P，标题缺失时用「B站视频」） */
  private static async pagelistData(ids: BiliIds,
    idParams: Record<string, string>,
    cookie: string): Promise<Record<string, Object> | null> {
    const outcome: ApiOutcome = await BilibiliShare.getJson(
      `${API_BASE}/x/player/pagelist?${BilibiliShare.queryOf(idParams)}`, cookie);
    const list: Record<string, Object>[] = [];
    if (outcome.root !== null && asNumber(outcome.root['code']) === 0) {
      for (const node of asArray(outcome.root['data'])) {
        const rec: Record<string, Object> | null = asRecord(node);
        if (rec !== null) {
          list.push(rec);
        }
      }
    }
    if (list.length === 0 || asNumber(list[0]['cid']) <= 0) {
      return null;
    }
    const data: Record<string, Object> = {};
    data['bvid'] = ids.bvid;
    data['aid'] = ids.aid.length > 0 ? parseInt(ids.aid, 10) : 0;
    data['title'] = '';
    data['pic'] = asString(list[0]['first_frame']);
    data['cid'] = asNumber(list[0]['cid']);
    data['duration'] = asNumber(list[0]['duration']);
    data['pages'] = list as Object;
    return data;
  }

  /** 从页面 HTML 切出 window.__INITIAL_STATE__ 的 JSON 对象 */
  private static sliceInitialState(html: string):
    Record<string, Object> | null {
    const marker: string = 'window.__INITIAL_STATE__';
    let from: number = 0;
    for (;;) {
      const i: number = html.indexOf(marker, from);
      if (i < 0) {
        return null;
      }
      let j: number = i + marker.length;
      while (j < html.length && /\s/.test(html.charAt(j))) {
        j++;
      }
      if (html.charAt(j) !== '=' || html.charAt(j + 1) === '=' ||
        html.charAt(j + 1) === '>') {
        from = i + marker.length;
        continue;
      }
      j++;
      while (j < html.length && /\s/.test(html.charAt(j))) {
        j++;
      }
      if (html.charAt(j) !== '{') {
        from = i + marker.length;
        continue;
      }
      let depth: number = 0;
      let inStr: boolean = false;
      let esc: boolean = false;
      let done: boolean = false;
      for (let k: number = j; k < html.length && !done; k++) {
        const c: string = html.charAt(k);
        if (inStr) {
          if (esc) {
            esc = false;
          } else if (c === '\\') {
            esc = true;
          } else if (c === '"') {
            inStr = false;
          }
          continue;
        }
        if (c === '"') {
          inStr = true;
        } else if (c === '{') {
          depth++;
        } else if (c === '}') {
          depth--;
          if (depth === 0) {
            const raw: string = html.substring(j, k + 1)
              .replace(/:\s*undefined(?=[,}\]])/g, ':null');
            try {
              return asRecord(JSON.parse(raw) as Object);
            } catch (e) {
              done = true;
            }
          }
        }
      }
      from = i + marker.length;
    }
  }

  private static playParams(bvid: string, data: Record<string, Object>,
    ids: BiliIds, cid: number, fnval: number,
    login: boolean): Record<string, string> {
    const params: Record<string, string> = {};
    if (bvid.length > 0) {
      params['bvid'] = bvid;
    } else {
      const aid: number = asNumber(data['aid']);
      params['aid'] = aid > 0 ? `${Math.trunc(aid)}` : ids.aid;
    }
    params['cid'] = `${Math.trunc(cid)}`;
    // 未登录同 worker 请求 80（1080P，接口实际给多少算多少）；
    // 已登录请求 127 解锁更高档（无大会员时接口自动回落实际档）
    params['qn'] = login ? '127' : '80';
    params['fnval'] = `${fnval}`;
    params['fnver'] = '0';
    params['fourk'] = '1';
    return params;
  }

  private static isPreview(data: Record<string, Object> | null): boolean {
    return data !== null &&
      (asBool(data['preview']) || asBool(data['is_preview']));
  }

  private static baseUrlOf(rec: Record<string, Object>): string {
    const u: string = asString(rec['baseUrl']);
    return u.length > 0 ? u : asString(rec['base_url']);
  }

  private static qualityHeight(q: number): number {
    const table: Record<number, number> = {
      6: 240, 16: 360, 32: 480, 64: 720, 74: 720, 80: 1080,
      112: 1080, 116: 1080, 120: 2160, 125: 2160, 126: 2160, 127: 4320
    };
    return table[q] ?? 0;
  }

  private static codecName(codecs: string, codecid: number): string {
    const c: string = codecs.toLowerCase();
    if (c.startsWith('avc')) {
      return 'h264';
    }
    if (c.startsWith('hev') || c.startsWith('hvc')) {
      return 'h265';
    }
    if (c.startsWith('av01')) {
      return 'av1';
    }
    if (c.startsWith('mp4a')) {
      return 'aac';
    }
    const table: Record<number, string> = { 7: 'h264', 12: 'h265', 13: 'av1' };
    return table[codecid] ?? '';
  }

  private static codecRank(codec: string): number {
    return codec === 'h264' ? 0 : (codec === 'h265' ? 1 : 2);
  }
}
