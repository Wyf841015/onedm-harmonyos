/**
 * r928 建、r930 改顺序：抖音 / 小红书 / 推特 / B站服务器解析优先，
 * 本地解析做兜底（ShareParseSession 先调本类，失败/无候选/未配置
 * 再走本地）。B站本地无解析（platform=bilibili，候选含视频/音频/
 * 封面图，DASH 分离音频经 audioUrl 透传引擎合并、note 附到候选标签）。
 * POST {解析服务器}/parse-any {url} + Bearer
 * 令牌（复用 r927 视频号解析服务器设置 wxsphServerUrl/Token，
 * 设置里清空任一即停用服务器、直走本地），15 秒封顶。
 * 响应候选按本地口径组装成 ShareParseResult/ShareCandidate：
 * 抖音候选带桌面 UA 请求头防 CDN 403；实况图+视频配对标 isLive
 * （服务器以 *_live.mp4 紧跟静图下发，标签/文件名对齐本地展开
 * 口径「图片 N」+「视频 N」同主名）；推特变体按高度序列恢复
 * twGroup/twTop 分组（服务器未下发媒体分组，变体同组内高度
 * 降序、新媒体重新升序，据此切组）；抖音/小红书不收背景音乐。
 * 失败返回 null，由会话层转本地兜底；本地也失败保留本地原始错误，不掩盖。
 * 令牌不进日志，只记 platform/ok/counts。
 */
import util from '@ohos.util';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';
import { ShareCandidate, ShareCaptionTrack, ShareParseResult, ShareParser } from './ShareParser';
import { PageMediaCandidate, PageMediaResult } from './PageMediaProbe';
import { QualityOption } from './QualityProbe';
import { formatSize } from '../utils/UrlUtils';
import { SettingsStore } from './SettingsStore';
import { isSensitiveHeaderName } from '../utils/UrlUtils';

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
/** 文件名去重：撞了在扩展名前加 -2、-3（与 ShareParser 推特口径一致） */
function dedupeFileName(name: string, used: string[]): string {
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

/** r948 竞速服务器端点：name 进日志区分胜出来源 */
export class ParseServerEndpoint {
  name: string = '';
  base: string = '';
  // r957：单台专属令牌（Altare 面板令牌与三台统一令牌不同）；
  // 空表示用设置里的统一令牌
  token: string = '';
}

export class ServerParseFallback {
  // r957：Altare 专属令牌，自用包构建时注入、构建后还原为空，
  // 不进仓库/公开版（公开版 altare 走免令牌通道）
  static readonly ALTARE_TOKEN: string = '';

  /**
   * r948 三台竞速列表、r956 加 Altare 第四台（用户改定）：地址为
   * 内置默认时按平台分工——B站直连 Wispbyte+HelioHost+Altare
   * （Cloudflare 出口被 B站 412 拦，不再经它转发）；
   * 抖音/小红书/推特/斗鱼/虎牙四台全上；视频号不走本类
   * （WeixinChannelsShare 只用 Cloudflare，它挂元宝 cookie，
   * Altare 无 cookie 不加入视频号）。
   * 用户改了地址只返回其填的那台（name=server）；清空返回空。
   * cf/wisp/helio 用设置里的统一令牌；altare 面板令牌不同，
   * r957 起单独带专属令牌（自用包构建注入，仓库内为空；
   * 公开版无令牌时 altare 走免令牌通道、B站不走服务器）。
   */
  static endpointsFor(platformKey: string): ParseServerEndpoint[] {
    const settings: SettingsStore = SettingsStore.getInstance();
    const base: string = settings.parseServerBase();
    if (base.length === 0) {
      return [];
    }
    // 免令牌通道：无令牌时仅免登录平台走服务器，B站只走本地
    if (settings.wxsphServerToken.trim().length === 0 &&
      platformKey === 'bilibili') {
      return [];
    }
    const mk = (name: string, url: string,
      token: string = ''): ParseServerEndpoint => {
      const ep: ParseServerEndpoint = new ParseServerEndpoint();
      ep.name = name;
      ep.base = url;
      ep.token = token;
      return ep;
    };
    if (!settings.isDefaultParseServer()) {
      return [mk('server', base)];
    }
    const cf: ParseServerEndpoint =
      mk('cf', SettingsStore.DEFAULT_PARSE_SERVER_URL);
    const wisp: ParseServerEndpoint =
      mk('wisp', 'https://onedm-parse.wispbyte.app');
    const helio: ParseServerEndpoint =
      mk('helio', 'https://zuoshuo3.helioho.st');
    const altare: ParseServerEndpoint =
      mk('altare', 'https://onedm-parse.go.altare.global',
        ServerParseFallback.ALTARE_TOKEN);
    if (platformKey === 'bilibili') {
      return [wisp, helio, altare];
    }
    return [cf, wisp, helio, altare];
  }

  /** r947：解析服务器是否已配置（清空地址即停用，竞速层据此决定
   * 只走本地还是服务器与本地并行） */
  static isConfigured(): boolean {
    return SettingsStore.getInstance().parseServerBase().length > 0;
  }

  /**
   * 服务器优先解析一枪：成功且有候选返回组装好的结果；
   * 未配置/超时/失败/无候选返回 null（调用方转本地兜底）。
   * platformKey 为 ShareParser.detectPlatform 的返回值
   * （douyin / xhs / twitter / bilibili / douyu / huya）。
   */
  static async tryResolve(url: string, platformKey: string,
    endpoint: ParseServerEndpoint | null = null): Promise<ShareParseResult | null> {
    const settings: SettingsStore = SettingsStore.getInstance();
    // r929：根地址统一口径（剥 /parse 后缀、清空停用）见 SettingsStore
    // r948：竞速时由调用方传端点（cf/wisp/helio/altare），未传走设置单台
    const base: string = endpoint !== null ? endpoint.base :
      settings.parseServerBase();
    const serverName: string = endpoint !== null ? endpoint.name : 'server';
    const settingsToken: string = settings.wxsphServerToken.trim();
    // r957：altare 专属令牌仅在用户已填统一令牌（自用）时启用；
    // 公开版无令牌时不带专属令牌，走免令牌通道
    const token: string = (endpoint !== null &&
      endpoint.token.length > 0 && settingsToken.length > 0) ?
      endpoint.token : settingsToken;
    if (base.length === 0) {
      return null;
    }
    let timerId: number = -1;
    const cap: Promise<null> = new Promise<null>((resolve: (v: null) => void) => {
      timerId = setTimeout(() => resolve(null), 15000);
    });
    const channel: string = token.length > 0 ? 'token' : 'free';
    logInfo(`[r952] server platform=${platformKey} server=${serverName} channel=${channel}` +
      (channel === 'free' ? '（免令牌通道，每IP限流）' : '（令牌通道）'));
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'Accept': 'application/json'
    };
    if (token.length > 0) {
      headers['Authorization'] = `Bearer ${token}`;
    }
    let resp: RawHttpResponse | null = null;
    try {
      resp = await Promise.race([
        HttpClient.fetchRaw(`${base}/parse-any`, 'POST', headers,
          JSON.stringify({ url: url }), 0),
        cap
      ]);
    } catch (e) {
      logWarn(`[r948] server platform=${platformKey} server=${serverName} ok=false network`);
      return null;
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
    }
    if (resp === null) {
      logWarn(`[r948] server platform=${platformKey} server=${serverName} ok=false timeout`);
      return null;
    }
    let root: Record<string, Object> | null = null;
    try {
      const text: string =
        new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
      root = asRecord(JSON.parse(text) as Object);
    } catch (e) {
      root = null;
    }
    if (root === null || root['ok'] !== true) {
      logWarn(`[r948] server platform=${platformKey} server=${serverName} ok=false http=${resp.code}`);
      return null;
    }
    const result: ShareParseResult | null =
      ServerParseFallback.buildResult(root, platformKey);
    if (result === null) {
      logWarn(`[r948] server platform=${platformKey} server=${serverName} ok=false candidates=0`);
      return null;
    }
    let nV: number = 0;
    let nI: number = 0;
    let nA: number = 0;
    for (const c of result.candidates) {
      if (c.kind === 'video') {
        nV++;
      } else if (c.kind === 'image') {
        nI++;
      } else if (c.kind === 'audio') {
        nA++;
      }
    }
    logInfo(`[r948] server platform=${platformKey} server=${serverName} ok=true ` +
      `video=${nV} image=${nI} audio=${nA}`);
    return result;
  }


  /** r958 封面代理：已知防盗链图片 CDN 走解析服务器 /cover，
   * 其余原样返回；服务器未配置时原样返回。 */
  static coverProxyUrl(raw: string): string {
    if (!raw.startsWith('https://')) {
      return raw;
    }
    const m: RegExpExecArray | null = /^https:\/\/([^/?#]+)/i.exec(raw);
    if (m === null) {
      return raw;
    }
    const host: string = m[1].toLowerCase();
    const hosts: string[] = ['hdslb.com', 'douyinpic.com', 'byteimg.com',
      'xhscdn.com', 'sinaimg.cn', 'twimg.com', 'biliimg.com'];
    let hit: boolean = false;
    for (const d of hosts) {
      if (host === d || host.endsWith('.' + d)) {
        hit = true;
      }
    }
    if (!hit) {
      return raw;
    }
    const base: string = SettingsStore.getInstance().parseServerBase();
    if (base.length === 0) {
      return raw;
    }
    return `${base}/cover?u=${encodeURIComponent(raw)}`;
  }


  /** r958 下载中转地址：设置开启且大小已知 ≤200MB 时把直链改走
   * 服务器 /relay（带令牌头由调用方合并）；否则返回空串走直连。
   * 大文件/直播/大小未知不走中转，避免吃服务器流量。 */
  static relayUrlFor(url: string, sizeBytes: number): string {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.relayDownload || !url.startsWith('https://') ||
      sizeBytes <= 0 || sizeBytes > 200 * 1024 * 1024) {
      return '';
    }
    const base: string = settings.parseServerBase();
    if (base.length === 0 || settings.wxsphServerToken.trim().length === 0) {
      return '';
    }
    return `${base}/relay?u=${encodeURIComponent(url)}`;
  }

  static relayHeaders(existingJson: string): string {
    const token: string =
      SettingsStore.getInstance().wxsphServerToken.trim();
    let rec: Record<string, string> = {};
    if (existingJson.length > 0) {
      try {
        const parsed: Object = JSON.parse(existingJson) as Object;
        const asRec: Record<string, Object> | null = asRecord(parsed);
        if (asRec !== null) {
          for (const k of Object.keys(asRec)) {
            const v: Object = asRec[k];
            if (typeof v === 'string') {
              rec[k] = v as string;
            }
          }
        }
      } catch (e) {
        rec = {};
      }
    }
    rec['Authorization'] = `Bearer ${token}`;
    return JSON.stringify(rec);
  }

  private static tokenFor(ep: ParseServerEndpoint): string {
    const settingsToken: string =
      SettingsStore.getInstance().wxsphServerToken.trim();
    return (ep.token.length > 0 && settingsToken.length > 0) ?
      ep.token : settingsToken;
  }

  /** r958 字幕抓取：四台 /subtitle 竞速，先出轨道者胜；
   * B站免登录多为空轨（如实返回空），YouTube 服务器抓 captionTracks。 */
  static async fetchCaptions(url: string,
    platformKey: string): Promise<ShareCaptionTrack[]> {
    const endpoints: ParseServerEndpoint[] =
      ServerParseFallback.endpointsFor(platformKey);
    if (endpoints.length === 0) {
      return [];
    }
    const one = async (ep: ParseServerEndpoint):
      Promise<ShareCaptionTrack[]> => {
      const token: string = ServerParseFallback.tokenFor(ep);
      const headers: Record<string, string> = {
        'Content-Type': 'application/json'
      };
      if (token.length > 0) {
        headers['Authorization'] = `Bearer ${token}`;
      }
      let timerId: number = -1;
      const cap: Promise<null> = new Promise<null>(
        (resolve: (v: null) => void) => {
          timerId = setTimeout(() => resolve(null), 8000);
        });
      let resp: RawHttpResponse | null = null;
      try {
        resp = await Promise.race([
          HttpClient.fetchRaw(`${ep.base}/subtitle`, 'POST', headers,
            JSON.stringify({ url: url }), 0),
          cap
        ]);
      } catch (e) {
        return [];
      } finally {
        if (timerId !== -1) {
          clearTimeout(timerId);
        }
      }
      if (resp === null) {
        return [];
      }
      let root: Record<string, Object> | null = null;
      try {
        const text: string =
          new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
        root = asRecord(JSON.parse(text) as Object);
      } catch (e) {
        return [];
      }
      if (root === null || root['ok'] !== true) {
        return [];
      }
      const raw: Object | undefined = root['tracks'];
      const items: Object[] = Array.isArray(raw) ? raw as Object[] : [];
      const tracks: ShareCaptionTrack[] = [];
      for (const itemRaw of items) {
        const item: Record<string, Object> | null = asRecord(itemRaw);
        if (item === null || asString(item['baseUrl']).length === 0) {
          continue;
        }
        const track: ShareCaptionTrack = new ShareCaptionTrack();
        track.languageCode = asString(item['languageCode']);
        track.displayName = asString(item['displayName']).length > 0 ?
          asString(item['displayName']) : track.languageCode;
        track.isAsr = item['isAsr'] === true;
        track.baseUrl = asString(item['baseUrl']);
        tracks.push(track);
      }
      if (tracks.length > 0) {
        logInfo(`[r958] subtitle platform=${platformKey} server=${ep.name} tracks=${tracks.length}`);
      }
      return tracks;
    };
    return await new Promise<ShareCaptionTrack[]>(
      (resolve: (v: ShareCaptionTrack[]) => void) => {
        let done: number = 0;
        let settled: boolean = false;
        for (const ep of endpoints) {
          const lane: ParseServerEndpoint = ep;
          one(lane).then((tracks: ShareCaptionTrack[]): void => {
            done++;
            if (!settled && tracks.length > 0) {
              settled = true;
              resolve(tracks);
            } else if (!settled && done >= endpoints.length) {
              settled = true;
              resolve([]);
            }
          }, (): void => {
            done++;
            if (!settled && done >= endpoints.length) {
              settled = true;
              resolve([]);
            }
          });
        }
      });
  }

  /** r958 网盘服务器竞速：四台 /parse-any + 本地并行，
   * 先出候选者胜；百度候选为 baidu:// 懒链接（本地登录取直链），
   * 夸克候选多为服务器已取的直链。localFn 为本地 Quark/Baidu resolve。 */
  static async resolveNetdiskRace(url: string, platformKey: string,
    localFn: () => Promise<PageMediaResult | null>):
    Promise<PageMediaResult | null> {
    const endpoints: ParseServerEndpoint[] =
      ServerParseFallback.endpointsFor(platformKey);
    const serverOne = async (ep: ParseServerEndpoint):
      Promise<PageMediaResult | null> => {
      const token: string = ServerParseFallback.tokenFor(ep);
      const headers: Record<string, string> = {
        'Content-Type': 'application/json'
      };
      if (token.length > 0) {
        headers['Authorization'] = `Bearer ${token}`;
      }
      let timerId: number = -1;
      const cap: Promise<null> = new Promise<null>(
        (resolve: (v: null) => void) => {
          timerId = setTimeout(() => resolve(null), 20000);
        });
      let resp: RawHttpResponse | null = null;
      try {
        resp = await Promise.race([
          HttpClient.fetchRaw(`${ep.base}/parse-any`, 'POST', headers,
            JSON.stringify({ url: url }), 0),
          cap
        ]);
      } catch (e) {
        return null;
      } finally {
        if (timerId !== -1) {
          clearTimeout(timerId);
        }
      }
      if (resp === null) {
        return null;
      }
      let root: Record<string, Object> | null = null;
      try {
        const text: string =
          new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
        root = asRecord(JSON.parse(text) as Object);
      } catch (e) {
        return null;
      }
      if (root === null || root['ok'] !== true) {
        logWarn(`[r958] netdisk platform=${platformKey} server=${ep.name} ok=false http=${resp.code}`);
        return null;
      }
      const result: PageMediaResult | null =
        ServerParseFallback.buildNetdiskResult(root, url, platformKey);
      if (result !== null) {
        logInfo(`[r958] netdisk platform=${platformKey} server=${ep.name} ok=true candidates=${result.candidates.length}`);
      }
      return result;
    };
    const lanes: Promise<PageMediaResult | null>[] = [];
    for (const ep of endpoints) {
      lanes.push(serverOne(ep));
    }
    lanes.push(localFn());
    return await new Promise<PageMediaResult | null>(
      (resolve: (v: PageMediaResult | null) => void) => {
        let done: number = 0;
        let settled: boolean = false;
        let noteResult: PageMediaResult | null = null;
        for (const lane of lanes) {
          lane.then((r: PageMediaResult | null): void => {
            done++;
            if (settled) {
              return;
            }
            if (r !== null && r.candidates.length > 0) {
              settled = true;
              resolve(r);
              return;
            }
            if (r !== null && r.noteText.length > 0 && noteResult === null) {
              noteResult = r;
            }
            if (done >= lanes.length) {
              settled = true;
              resolve(noteResult);
            }
          }, (): void => {
            done++;
            if (!settled && done >= lanes.length) {
              settled = true;
              resolve(noteResult);
            }
          });
        }
      });
  }

  private static buildNetdiskResult(root: Record<string, Object>,
    pageUrl: string, platformKey: string): PageMediaResult | null {
    const raw: Object | undefined = root['candidates'];
    const items: Object[] = Array.isArray(raw) ? raw as Object[] : [];
    const result: PageMediaResult = new PageMediaResult();
    result.pageUrl = pageUrl;
    result.title = platformKey === 'quark' ? '夸克网盘' : '百度网盘';
    const note: string = asString(root['note']).trim();
    if (note.length > 0 && platformKey === 'baidu') {
      result.noteText = note;
    }
    for (const itemRaw of items) {
      const item: Record<string, Object> | null = asRecord(itemRaw);
      if (item === null) {
        continue;
      }
      const url: string = asString(item['url']);
      const name: string = asString(item['fileName']);
      if (url.length === 0 || name.length === 0) {
        continue;
      }
      const ext: string = asString(item['format']).toLowerCase();
      const size: number = asNumber(item['size']);
      const candidate: PageMediaCandidate = new PageMediaCandidate();
      candidate.url = url;
      candidate.fileName = name;
      candidate.title = name;
      candidate.format = ext;
      candidate.estimatedBytes = size;
      candidate.sizeExact = size > 0;
      candidate.durationSec = asNumber(item['durationSec']);
      candidate.mainVideo = asString(item['kind']) === 'video';
      candidate.isAudio = asString(item['kind']) === 'audio';
      candidate.kind = asString(item['kind']) === 'file' ? '' :
        asString(item['kind']);
      candidate.referer = asString(item['referer']);
      const option: QualityOption = new QualityOption();
      option.key = `${result.candidates.length}`;
      option.groupKey = `${platformKey}:${result.candidates.length}`;
      option.estimatedBytes = size;
      option.label = asString(item['label']).length > 0 ?
        asString(item['label']) : name;
      option.subLabel = `${ext.length > 0 ? ext.toUpperCase() + ' · ' : ''}` +
        `${size > 0 ? formatSize(size) : '大小待下载时确认'}`;
      result.candidates.push(candidate);
      result.options.push(option);
    }
    return result.candidates.length > 0 ? result : null;
  }

  /** 服务器响应 → ShareParseResult（候选口径对齐本地各平台组装） */
  private static buildResult(root: Record<string, Object>,
    platformKey: string): ShareParseResult | null {
    const isBili: boolean = platformKey === 'bilibili';
    // r933：斗鱼/虎牙直播服务器候选与抖音直播同口径透传
    const display: string = platformKey === 'douyin' ? '抖音' :
      (platformKey === 'xhs' ? '小红书' :
        (isBili ? 'B站' :
          (platformKey === 'douyu' ? '斗鱼' :
            (platformKey === 'huya' ? '虎牙' : '推特'))));
    const fallbackTitle: string = platformKey === 'douyin' ? '抖音作品' :
      (platformKey === 'xhs' ? '小红书笔记' :
        (isBili ? 'B站视频' :
          (platformKey === 'douyu' ? '斗鱼直播' :
            (platformKey === 'huya' ? '虎牙直播' : '推特推文'))));
    const defaultReferer: string = platformKey === 'douyin' ?
      'https://www.douyin.com/' :
      (platformKey === 'xhs' ? 'https://www.xiaohongshu.com/' :
        (isBili ? 'https://www.bilibili.com/' :
          (platformKey === 'douyu' ? 'https://www.douyu.com/' :
            (platformKey === 'huya' ? 'https://www.huya.com/' : 'https://x.com/'))));
    const title: string = asString(root['title']).trim().length > 0 ?
      asString(root['title']).trim() : fallbackTitle;
    const baseName: string = safeName(title, fallbackTitle);
    const candRaw: Object | undefined = root['candidates'];
    const items: Object[] = Array.isArray(candRaw) ? candRaw as Object[] : [];

    // 预数非实况视频个数，定「视频」还是「视频 N」标签口径；
    // B站另预数图片/音频个数，定「封面」与「音频」标签口径
    let plainVideoTotal: number = 0;
    let imageTotal: number = 0;
    let audioTotal: number = 0;
    for (const itemRaw of items) {
      const item: Record<string, Object> | null = asRecord(itemRaw);
      if (item === null) {
        continue;
      }
      const itemKind: string = asString(item['kind']);
      if (itemKind === 'video' &&
        asString(item['fileName']).indexOf('_live.') < 0) {
        plainVideoTotal++;
      } else if (itemKind === 'image') {
        imageTotal++;
      } else if (itemKind === 'audio') {
        audioTotal++;
      }
    }

    const result: ShareParseResult = new ShareParseResult();
    result.platform = display;
    result.title = title;
    result.referer = asString(root['referer']).length > 0 ?
      asString(root['referer']) : defaultReferer;
    const seen: Set<string> = new Set<string>();
    const usedNames: string[] = [];
    const heights: number[] = [];
    let imageIdx: number = 0;
    let plainVideoIdx: number = 0;
    let audioIdx: number = 0;
    let lastImage: ShareCandidate | null = null;
    let lastImageIdx: number = 0;
    for (const itemRaw of items) {
      const item: Record<string, Object> | null = asRecord(itemRaw);
      if (item === null) {
        continue;
      }
      const kind: string = asString(item['kind']);
      const url: string = asString(item['url']);
      // 抖音/小红书不要背景音乐（用户定），推特无音频候选：audio 不收；
      // 仅 B站收音频候选（DASH 分离音轨/纯音频，r929）
      if ((kind !== 'video' && kind !== 'image' && !(isBili && kind === 'audio')) ||
        !url.startsWith('http') || seen.has(url)) {
        continue;
      }
      seen.add(url);
      const serverName: string = asString(item['fileName']);
      const isLiveVideo: boolean = kind === 'video' &&
        serverName.indexOf('_live.') >= 0;
      // r931：抖音直播候选（服务器 liveStream 标记；旧服务器无标记
      // 时按 label「直播 」/文件名「抖音直播」兜底认）
      const serverLabel: string = asString(item['label']).trim();
      const isLiveStream: boolean = kind === 'video' &&
        (item['liveStream'] === true || serverLabel.startsWith('直播 ') ||
          serverName.startsWith('抖音直播') ||
          serverName.startsWith('斗鱼直播') ||
          serverName.startsWith('虎牙直播'));
      const fallbackExt: string = kind === 'video' ? 'mp4' :
        (kind === 'audio' ? 'm4a' : 'jpg');
      const format: string = asString(item['format']).length > 0 ?
        asString(item['format']) : extOfUrl(url, fallbackExt);
      // 扩展名只留字母数字，服务器 format 异常时不拼出带路径的文件名
      const ext: string = format.replace(/[^A-Za-z0-9]/g, '').length > 0 ?
        format.replace(/[^A-Za-z0-9]/g, '') : fallbackExt;
      const c: ShareCandidate = new ShareCandidate();
      c.kind = kind;
      c.url = url;
      c.platform = display;
      c.referer = asString(item['referer']).length > 0 ?
        asString(item['referer']) : defaultReferer;
      c.thumbnailUrl = asString(item['thumbnail']).length > 0 ?
        asString(item['thumbnail']) :
        (asString(item['thumbnailUrl']).length > 0 ?
          asString(item['thumbnailUrl']) : asString(item['cover']));
      const size: number = asNumber(item['size']);
      if (size > 0) {
        c.sizeBytes = size;
        // 推特大小是码率×时长估算，展示带「约」且可被直链探测覆盖
        c.sizeEstimated = platformKey === 'twitter';
      }
      if (platformKey === 'douyin') {
        c.headers = ShareParser.DOUYIN_DL_HEADERS;
      }
      if (isBili) {
        // r929：B站候选附加字段——DASH 分离音频 audioUrl 透传派发层
        // （引擎下完视频拉音频合并，同 YouTube 分离流口径；audioSize
        // 为分离音频轨大小、size 为成品总大小，同 ShareCandidate 约定），
        // 服务器下发的 headers 过滤凭据类后透传（CDN 防盗链靠 referer，
        // 已在上方逐候选透传）
        const audioUrl: string = asString(item['audioUrl']).length > 0 ?
          asString(item['audioUrl']) : asString(item['audio_url']);
        if (kind === 'video' && audioUrl.startsWith('http')) {
          c.audioUrl = audioUrl;
          const audioSize: number = asNumber(item['audioSize']) > 0 ?
            asNumber(item['audioSize']) : asNumber(item['audio_size']);
          if (audioSize > 0) {
            c.audioSizeBytes = audioSize;
          }
        }
        c.headers = ServerParseFallback.safeHeadersJson(item['headers']);
      }
      if (isLiveStream) {
        // r933：直播直链统一 https（虎牙/抖音明文 FLV 鸿蒙端 0B，
        // 服务器已升、旧缓存候选在此兜底；斗鱼同口径）
        if (c.url.startsWith('http://')) {
          c.url = 'https://' + c.url.substring(7);
        }
        // r931：直播四档同一路流不同画质，透传服务器档位标签
        // （此前被「视频 N」覆盖、看不出档位），不探大小
        c.liveStream = true;
        c.sizeBytes = 0;
        c.sizeEstimated = false;
        c.label = serverLabel.length > 0 ? serverLabel : '直播';
        c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
          `${baseName}.flv`, usedNames);
      } else if (kind === 'image') {
        imageIdx++;
        // B站单张图片即视频封面，标「封面」；多图仍「图片 N」
        c.label = isBili && imageTotal === 1 ? '封面' : `图片 ${imageIdx}`;
        c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
          (isBili && imageTotal === 1 ? `${baseName}_cover.${ext}` :
            `${baseName}_${imageIdx}.${format}`), usedNames);
        lastImage = c;
        lastImageIdx = imageIdx;
      } else if (kind === 'audio') {
        audioIdx++;
        c.label = audioTotal > 1 ? `音频 ${audioIdx}` : '音频';
        c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
          (audioTotal > 1 ? `${baseName}_audio_${audioIdx}.${ext}` :
            `${baseName}_audio.${ext}`), usedNames);
      } else if (isLiveVideo) {
        // 实况配对：与紧邻的上一张静图同序号、同主名，标 isLive
        c.isLive = true;
        if (lastImage !== null) {
          lastImage.isLive = true;
          c.label = `视频 ${lastImageIdx}`;
          const dot: number = lastImage.fileName.lastIndexOf('.');
          const stem: string = dot > 0 ?
            lastImage.fileName.substring(0, dot) : lastImage.fileName;
          c.fileName = dedupeFileName(`${stem}.mp4`, usedNames);
        } else {
          c.label = '视频';
          c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
            `${baseName}_live.mp4`, usedNames);
        }
      } else {
        plainVideoIdx++;
        const height: number = asNumber(item['height']);
        if (isBili && height > 0) {
          // B站多档是同一视频的画质变体，标画质不标序号
          c.label = `视频 ${Math.round(height)}P`;
        } else {
          c.label = plainVideoTotal > 1 && platformKey !== 'twitter' ?
            `视频 ${plainVideoIdx}` : '视频';
        }
        c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
          (isBili ? (height > 0 ? `${baseName}_${Math.round(height)}P.${ext}` :
            `${baseName}.${ext}`) : `${baseName}.mp4`), usedNames);
      }
      // r929：服务器 note（如 DASH 分离说明）附到标签尾，用户勾选前可见
      const note: string = asString(item['note']).trim();
      if (note.length > 0) {
        c.label = `${c.label} · ${note.substring(0, 30)}`;
      }
      result.candidates.push(c);
      heights.push(asNumber(item['height']));
    }
    if (result.candidates.length === 0) {
      return null;
    }
    if (platformKey === 'twitter') {
      ServerParseFallback.applyTwitterGroups(result, heights, baseName);
    }
    return result;
  }

  /**
   * 服务器候选 headers（对象或 JSON 字符串）→ 候选 headers JSON：
   * 只留字符串值的非敏感头（Cookie/Authorization 等凭据类一律剥掉，
   * 同 SniffRuleManager extraHeaders 口径），无可用头返回空串。
   */
  private static safeHeadersJson(raw: Object | undefined): string {
    let rec: Record<string, Object> | null = asRecord(raw);
    if (rec === null && typeof raw === 'string' && (raw as string).length > 0) {
      try {
        rec = asRecord(JSON.parse(raw as string) as Object);
      } catch (e) {
        rec = null;
      }
    }
    if (rec === null) {
      return '';
    }
    const kept: Record<string, string> = {};
    for (const k of Object.keys(rec)) {
      const v: Object = rec[k];
      if (typeof v === 'string' && k.length <= 128 &&
        (v as string).length <= 1024 &&
        !isSensitiveHeaderName(k.trim().toLowerCase())) {
        kept[k] = v as string;
      }
    }
    return Object.keys(kept).length > 0 ? JSON.stringify(kept) : '';
  }

  /**
   * 推特变体分组恢复：服务器候选视频在前、同媒体变体按码率
   * （高度）降序相邻下发，但不带媒体分组。高度回升（>= 上一
   * 变体）即新媒体一组；组首标 twTop，标签/文件名对齐本地
   * twitterResultFromData 口径（最高档纯标题、多档带画质后缀、
   * 多视频带序号）。
   */
  private static applyTwitterGroups(result: ShareParseResult, heights: number[],
    baseName: string): void {
    const groupOf: number[] = [];
    let group: number = 0;
    let prevHeight: number = 0;
    for (let i: number = 0; i < result.candidates.length; i++) {
      const c: ShareCandidate = result.candidates[i];
      if (c.kind !== 'video') {
        groupOf.push(-1);
        continue;
      }
      const h: number = heights[i];
      if (group === 0 || (h > 0 && prevHeight > 0 && h >= prevHeight)) {
        group++;
      }
      groupOf.push(group);
      if (h > 0) {
        prevHeight = h;
      }
    }
    const groupSizes: Map<number, number> = new Map<number, number>();
    for (const g of groupOf) {
      if (g > 0) {
        groupSizes.set(g, (groupSizes.get(g) ?? 0) + 1);
      }
    }
    const usedNames: string[] = [];
    const seenGroup: Set<number> = new Set<number>();
    for (let i: number = 0; i < result.candidates.length; i++) {
      const c: ShareCandidate = result.candidates[i];
      if (c.kind !== 'video') {
        c.fileName = dedupeFileName(c.fileName, usedNames);
        continue;
      }
      const g: number = groupOf[i];
      const isTop: boolean = !seenGroup.has(g);
      seenGroup.add(g);
      c.twGroup = g;
      c.twTop = isTop;
      const h: number = heights[i];
      const q: string = h > 0 ? `${Math.round(h)}P` : '';
      let label: string = group > 1 ? `视频 ${g}` : '视频';
      if (q.length > 0) {
        label += ` ${q}`;
      }
      if (isTop && (groupSizes.get(g) ?? 0) > 1) {
        label += ' ★';
      }
      c.label = label;
      let fileName: string;
      if (isTop) {
        fileName = group > 1 ? `${baseName}_${g}.mp4` : `${baseName}.mp4`;
      } else {
        const suffix: string = q.length > 0 ? q : `${g}`;
        fileName = group > 1 ? `${baseName}_${g}-${suffix}.mp4` :
          `${baseName}-${suffix}.mp4`;
      }
      c.fileName = dedupeFileName(fileName, usedNames);
    }
  }
}
