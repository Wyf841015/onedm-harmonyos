/**
 * 已捕获链接库（原创实现）
 * 对应原 1DM 的“Captured links”：浏览器嗅探到的全部视频/媒体地址，持久化保存，
 * 随时可以在“已捕获链接”页里查看、下载或清理。换页面也不丢，应用重启也不丢。
 *
 * r583：同一视频的签名地址会随刷新变化，旧签名过期后下载必 403。按 mediaKey
 * （host + 去 query 的 path）对清单/单文件去重：同一视频只留最新捕获的地址，
 * 并记录失败次数，过期候选可在页面上提示“回源页重抓”。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';
import { hostOf } from '../utils/UrlUtils';

const PREFS_NAME = 'onedm_lite_captured';

/** 一条已捕获的链接 */
export class CapturedLink {
  url: string = '';
  pageUrl: string = '';
  /** m3u8 / video */
  type: string = '';
  /** 捕获时间（毫秒时间戳） */
  capturedAt: number = 0;
  /** 页面原请求头（JSON） */
  headersJson: string = '';
  /** 嗅探到的 m3u8 清单正文 */
  playlistText: string = '';
  /** 归一化媒体键（host + path，去 query），用于签名刷新去重 */
  mediaKey: string = '';
  /** 最近一次下载成功时间（毫秒），0 表示未验证 */
  lastSuccessAt: number = 0;
  /** 连续失败次数（下载 403/过期时累加） */
  failureCount: number = 0;

  constructor(url: string, pageUrl: string, type: string, headersJson: string = '', playlistText: string = '') {
    this.url = url;
    this.pageUrl = pageUrl;
    this.type = type;
    this.capturedAt = Date.now();
    this.headersJson = headersJson;
    this.playlistText = playlistText;
    this.mediaKey = CapturedLinksStore.mediaKeyOf(url);
  }
}

const MAX_STORED = 200;
/** r942：playlistText 入库上限 64KB——200 条 × 几百 KB 清单正文让
 * 每次 save 的全量 JSON.stringify + prefs flush 堵主线程（APP_FREEZE
 * 嫌疑之一）。截断后清单不完整，下载时按 URL 重拉（捕获库本就只是
 * 线索，签名过期也要回源重抓）；任务库 playlist_text 不在此限。 */
const MAX_PLAYLIST_CHARS = 64 * 1024;

function capPlaylist(text: string): string {
  return text.length > MAX_PLAYLIST_CHARS ? text.substring(0, MAX_PLAYLIST_CHARS) : text;
}
/** 签名地址大致存活时间：超过 6 小时且从未验证成功的，标为“疑似过期” */
const EXPIRE_HINT_MS = 6 * 60 * 60 * 1000;
/** 连续失败达到这个次数，标为“疑似过期” */
const EXPIRE_FAIL_COUNT = 2;

export class CapturedLinksStore {
  private static instance: CapturedLinksStore | null = null;
  private prefs: preferences.Preferences | null = null;
  // r751：共享初始化任务，区分加载中与加载成功（与其它 Store 同口径）
  private initPromise: Promise<void> | null = null;
  private loaded: boolean = false;
  private links: CapturedLink[] = [];

  static getInstance(): CapturedLinksStore {
    if (!CapturedLinksStore.instance) {
      CapturedLinksStore.instance = new CapturedLinksStore();
    }
    return CapturedLinksStore.instance;
  }

  /** 已知签名/过期参数名（小写）：刷新签名时只变这些，删掉后同媒体同键。
   * 身份/清晰度参数（id、quality、itag、v 等）不在此列、必须保留，
   * 否则同路径不同 id/清晰度的媒体会互相覆盖（593 审查 CapturedLinks:73）。 */
  private static readonly SIGN_PARAM_NAMES: Set<string> = new Set<string>([
    'sig', 'signature', 'sign', 'expires', 'expire', 'exp', 'expiry',
    'key-pair-id', 'policy', 'hdnts', 'hdnacl', 'acl', 'cksum', 'checksum',
    'auth_key', 'authkey', 'wssecret', 'wstime', 'secref', 'hash', 'hmac',
    'x-amz-signature', 'x-amz-expires', 'x-amz-date', 'x-amz-credential',
    'x-amz-signedheaders', 'x-amz-security-token',
    'x-goog-signature', 'x-goog-expires', 'x-goog-date', 'x-goog-credential',
    'x-goog-signedheaders', 'goog-signature', 'q-signature', 'q-key-time',
    'q-sign-time', 'q-sign-algorithm', 'q-ak', 'q-url-param-list',
    'token', 'access_token', 'nonce'
  ]);

  /**
   * 归一化媒体键：host + pathname + 保留的身份 query（按参数名稳定排序，
   * 原始编码不重写、同名多值保序）。只删已知签名/过期参数。
   * 只对“清单/单文件”有意义；分片路径（a0.ts 之类）返回空串，表示不去重。
   */
  static mediaKeyOf(url: string): string {
    const raw: string = (url ?? '').trim();
    if (raw.length === 0) {
      return '';
    }
    const noFrag: string = raw.split('#')[0];
    const qAt: number = noFrag.indexOf('?');
    const noQuery: string = qAt >= 0 ? noFrag.substring(0, qAt) : noFrag;
    // 清单/单文件才做签名去重；分片（末尾纯编号或 /seg123.ts）不合并
    if (!/\.(m3u8|mpd|mp4|webm|mov)(\?|#|$)/i.test(noQuery)) {
      return '';
    }
    const host: string = hostOf(raw);
    if (host.length === 0) {
      return '';
    }
    const pathPart: string =
      noQuery.substring(noQuery.indexOf(host) + host.length);
    if (qAt < 0 || qAt === noFrag.length - 1) {
      return `${host}${pathPart}`;
    }
    const kept: string[] = [];
    for (const pair of noFrag.substring(qAt + 1).split('&')) {
      if (pair.length === 0) {
        continue;
      }
      const eq: number = pair.indexOf('=');
      const name: string = (eq >= 0 ? pair.substring(0, eq) : pair).toLowerCase();
      if (!CapturedLinksStore.SIGN_PARAM_NAMES.has(name)) {
        kept.push(pair);
      }
    }
    if (kept.length === 0) {
      return `${host}${pathPart}`;
    }
    // 按参数名稳定排序（同名多值保持原相对顺序），参数顺序不同也同键
    const names: string[] = kept.map((pair: string): string => {
      const eq: number = pair.indexOf('=');
      return (eq >= 0 ? pair.substring(0, eq) : pair).toLowerCase();
    });
    const order: number[] = kept.map((pair: string, idx: number): number => idx);
    order.sort((a: number, b: number): number =>
      names[a] === names[b] ? a - b : (names[a] < names[b] ? -1 : 1));
    const sorted: string[] = order.map((idx: number): string => kept[idx]);
    return `${host}${pathPart}?${sorted.join('&')}`;
  }

  async init(context: Context): Promise<void> {
    // r751：并发初始化等待同一任务，失败后允许重试
    if (this.loaded) {
      return;
    }
    if (this.initPromise) {
      await this.initPromise;
      return;
    }
    this.initPromise = this.load(context);
    try {
      await this.initPromise;
    } finally {
      this.initPromise = null;
    }
  }

  // r751：局部集合解析并逐项校验，全部成功后统一提交；失败保留原有
  // 数据且 loaded 保持 false，禁止后续 save 覆盖存量
  private async load(context: Context): Promise<void> {
    try {
      const prefs: preferences.Preferences =
        await preferences.getPreferences(context, PREFS_NAME);
      const text: preferences.ValueType = await prefs.get('links', '[]');
      if (typeof text !== 'string') {
        throw new Error('已捕获链接存储类型异常');
      }
      const arr: CapturedLink[] = JSON.parse(text) as CapturedLink[];
      if (!Array.isArray(arr)) {
        throw new Error('已捕获链接不是数组');
      }
      const links: CapturedLink[] = [];
      for (const o of arr) {
        if (o === null || typeof o !== 'object' || Array.isArray(o) ||
          typeof o.url !== 'string' ||
          (o.pageUrl !== undefined && typeof o.pageUrl !== 'string') ||
          (o.type !== undefined && typeof o.type !== 'string') ||
          (o.headersJson !== undefined && typeof o.headersJson !== 'string') ||
          (o.playlistText !== undefined && typeof o.playlistText !== 'string') ||
          (o.capturedAt !== undefined && !Number.isFinite(o.capturedAt)) ||
          (o.mediaKey !== undefined && typeof o.mediaKey !== 'string') ||
          (o.lastSuccessAt !== undefined && !Number.isFinite(o.lastSuccessAt)) ||
          (o.failureCount !== undefined && !Number.isFinite(o.failureCount))) {
          throw new Error('已捕获链接条目类型异常');
        }
        const l: CapturedLink = new CapturedLink(
          o.url, o.pageUrl ?? '', o.type ?? '',
          o.headersJson ?? '', capPlaylist(o.playlistText ?? ''));
        l.capturedAt = o.capturedAt ?? 0;
        // 593修复第3批C：存量 mediaKey 按新口径重算（旧键删了全部
        // query，与新捕获的键对不上会失去签名去重/误合并）
        l.mediaKey = CapturedLinksStore.mediaKeyOf(l.url);
        l.lastSuccessAt = o.lastSuccessAt ?? 0;
        l.failureCount = o.failureCount ?? 0;
        links.push(l);
      }
      this.links = links;
      this.prefs = prefs;
      this.loaded = true;
    } catch (e) {
      logInfo(`CapturedLinksStore 初始化失败，保留原有数据: ${(e as Error).message}`);
      return;
    }
    logInfo(`CapturedLinksStore 初始化完成，已存 ${this.links.length} 条`);
  }

  /** r577：保存合并——嗅探密集时每条 add 都全量 JSON 序列化 200 条 + flush，
   * 在浏览滚动期抢主线程。改 800ms 窗口合并落盘，内存数据即时可用，
   * 进程被杀最多丢最后一窗的捕获记录（可接受）。 */
  private saveTimer: number = -1;

  private async save(): Promise<void> {
    // r751：未加载成功时禁止覆盖存量
    if (!this.loaded || !this.prefs) {
      return;
    }
    if (this.saveTimer !== -1) {
      return;
    }
    this.saveTimer = setTimeout(() => {
      this.saveTimer = -1;
      const prefs = this.prefs;
      if (!this.loaded || !prefs) {
        return;
      }
      prefs.put('links', JSON.stringify(this.links)).then(() => prefs.flush()).catch(() => {
        // 忽略保存失败
      });
    }, 800);
  }

  /** 记一条捕获（同地址已存在时只补记新信息；同 mediaKey 的旧签名被新签名替换） */
  async add(url: string, pageUrl: string, type: string, headersJson: string = '', playlistText: string = ''): Promise<void> {
    // r751：等待初始化成功后再修改，加载失败不覆盖存量
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const existing: CapturedLink | undefined = this.links.find((l) => l.url === url);
    if (existing) {
      if (headersJson.length > 0 && existing.headersJson.length === 0) {
        existing.headersJson = headersJson;
      }
      if (playlistText.length > 0 && existing.playlistText.length === 0) {
        existing.playlistText = capPlaylist(playlistText);
      }
      await this.save();
      return;
    }
    // r583：同 mediaKey 的旧签名地址移除，只保留最新捕获的一条
    const key: string = CapturedLinksStore.mediaKeyOf(url);
    if (key.length > 0) {
      const idx: number = this.links.findIndex((l) => l.mediaKey === key);
      if (idx >= 0) {
        this.links.splice(idx, 1);
      }
    }
    this.links.unshift(new CapturedLink(url, pageUrl, type, headersJson, capPlaylist(playlistText)));
    if (this.links.length > MAX_STORED) {
      this.links = this.links.slice(0, MAX_STORED);
    }
    await this.save();
  }

  /** 标记某条下载成功（重置失败计数，更新成功时间） */
  async markSuccess(url: string): Promise<void> {
    // r751：等待初始化成功后再修改，加载失败不覆盖存量
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const link: CapturedLink | undefined = this.links.find((l) => l.url === url);
    if (!link) {
      return;
    }
    link.failureCount = 0;
    link.lastSuccessAt = Date.now();
    await this.save();
  }

  /** 标记某条下载失败（累加失败计数，用于过期判断） */
  async markFailure(url: string): Promise<void> {
    // r751：等待初始化成功后再修改，加载失败不覆盖存量
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const link: CapturedLink | undefined = this.links.find((l) => l.url === url);
    if (!link) {
      return;
    }
    link.failureCount++;
    await this.save();
  }

  /** 疑似过期：连续失败 >= 2，或超过 6 小时且从未成功验证过 */
  static isLikelyExpired(link: CapturedLink, now: number = Date.now()): boolean {
    if (link.failureCount >= EXPIRE_FAIL_COUNT) {
      return true;
    }
    return link.lastSuccessAt === 0 && (now - link.capturedAt) > EXPIRE_HINT_MS;
  }

  getAll(): CapturedLink[] {
    return this.links.slice();
  }

  async remove(url: string): Promise<void> {
    // r751：等待初始化成功后再修改，加载失败不覆盖存量
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.links = this.links.filter((l) => l.url !== url);
    await this.save();
  }

  async clear(): Promise<void> {
    // r751：等待初始化成功后再修改，加载失败不覆盖存量
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.links = [];
    await this.save();
  }
}
