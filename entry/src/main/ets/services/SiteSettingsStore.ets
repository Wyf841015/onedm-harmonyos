/**
 * 按站点设置（原创实现）
 * 对应原 1DM 的 WebSiteSettingsActivity / WebsiteSettingsListActivity：
 * 每个网站可以单独设：广告拦截开/关、桌面模式、JavaScript 开/关、自定义 UA。
 * 没单独设过的站走全局设置。存在偏好里，按域名匹配（子域名继承主域名设置）。
 */
import preferences from '@ohos.data.preferences';
import { url } from '@kit.ArkTS';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_site_settings';

/** 一个站点的设置（null 的字段表示“跟随全局”） */
export class SiteSettings {
  domain: string = '';
  /** 广告拦截：true 开，false 关，null 跟随全局 */
  adblock: boolean | null = null;
  /** 桌面模式：true 桌面，false 移动，null 跟随全局 */
  desktopMode: boolean | null = null;
  /** JavaScript：true 开，false 关，null 跟随全局 */
  javascript: boolean | null = null;
  /** 自定义 UA（空 = 跟随全局） */
  userAgent: string = '';
  /** 弹窗拦截 */
  popupBlock: boolean | null = null;
  /** 捕获音视频（嗅探）：false = 本站不抓 */
  captureAudioVideo: boolean | null = null;
  /** 屏蔽整个网站：true = 打开本站直接拦截 */
  blockWebsite: boolean | null = null;
  /** 强制允许缩放 */
  forceZoom: boolean | null = null;
  /** 强制允许文本选择复制 */
  forceTextSelection: boolean | null = null;
  /** 强制允许右键菜单 */
  forceContextMenu: boolean | null = null;
  /** 省流量 */
  saveData: boolean | null = null;
  /** 忽略 SSL 错误（鸿蒙 Web 不支持忽略，本项只记录，不生效） */
  ignoreSslErrors: boolean | null = null;
  /** 发送 Do Not Track */
  doNotTrack: boolean | null = null;
  /** 移除识别头（Referer 等） */
  removeIdentifyingHeaders: boolean | null = null;
  /** 第三方 Cookie */
  thirdPartyCookies: boolean | null = null;

  constructor(domain: string) {
    this.domain = domain;
  }
}

/** 序列化用的站点设置（存偏好时用；undefined 表示旧数据里没有这一项） */
interface SiteSettingsJson {
  adblock: boolean | null | undefined;
  desktopMode: boolean | null | undefined;
  javascript: boolean | null | undefined;
  userAgent: string | null | undefined;
  popupBlock: boolean | null | undefined;
  captureAudioVideo: boolean | null | undefined;
  blockWebsite: boolean | null | undefined;
  forceZoom: boolean | null | undefined;
  forceTextSelection: boolean | null | undefined;
  forceContextMenu: boolean | null | undefined;
  saveData: boolean | null | undefined;
  ignoreSslErrors: boolean | null | undefined;
  doNotTrack: boolean | null | undefined;
  removeIdentifyingHeaders: boolean | null | undefined;
  thirdPartyCookies: boolean | null | undefined;
}

export class SiteSettingsStore {
  private static instance: SiteSettingsStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private settings: Map<string, SiteSettings> = new Map<string, SiteSettings>();
  // 共享初始化任务，区分加载中与加载成功：读取失败时禁止覆盖存量
  private initPromise: Promise<void> | null = null;
  private loaded: boolean = false;

  static getInstance(): SiteSettingsStore {
    if (!SiteSettingsStore.instance) {
      SiteSettingsStore.instance = new SiteSettingsStore();
    }
    return SiteSettingsStore.instance;
  }

  async init(context: Context): Promise<void> {
    // 并发初始化等待同一任务，失败后允许重试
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

  private async load(context: Context): Promise<void> {
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(context, PREFS_NAME);
      // 在局部集合中解析并校验，全部成功后统一提交；任一项类型不对就
      // 整体放弃本次读取，保留原有设置，避免把坏数据当空数据覆盖回去
      const text: preferences.ValueType = await prefs.get('sites', '{}');
      if (typeof text !== 'string') {
        throw new Error('站点设置存储类型错误');
      }
      const obj: Record<string, SiteSettingsJson> = JSON.parse(text) as Record<string, SiteSettingsJson>;
      if (obj === null || typeof obj !== 'object' || Array.isArray(obj)) {
        throw new Error('站点设置顶层类型错误');
      }
      const next: Map<string, SiteSettings> = new Map<string, SiteSettings>();
      for (const domain of Object.keys(obj)) {
        const key: string = SiteSettingsStore.normalizeDomainKey(domain);
        const o: SiteSettingsJson = obj[domain];
        if (o === null || typeof o !== 'object' || Array.isArray(o)) {
          throw new Error('站点设置项类型错误');
        }
        if (o.userAgent !== undefined && o.userAgent !== null && typeof o.userAgent !== 'string') {
          throw new Error('站点设置自定义 UA 类型错误');
        }
        const booleans: (boolean | null | undefined)[] = [
          o.adblock, o.desktopMode, o.javascript, o.popupBlock,
          o.captureAudioVideo, o.blockWebsite, o.forceZoom, o.forceTextSelection,
          o.forceContextMenu, o.saveData, o.ignoreSslErrors, o.doNotTrack,
          o.removeIdentifyingHeaders, o.thirdPartyCookies
        ];
        for (const value of booleans) {
          if (value !== undefined && value !== null && typeof value !== 'boolean') {
            throw new Error('站点设置布尔字段类型错误');
          }
        }
        const s: SiteSettings = new SiteSettings(key);
        s.adblock = o.adblock ?? null;
        s.desktopMode = o.desktopMode ?? null;
        s.javascript = o.javascript ?? null;
        s.userAgent = o.userAgent ?? '';
        s.popupBlock = o.popupBlock ?? null;
        s.captureAudioVideo = o.captureAudioVideo ?? null;
        s.blockWebsite = o.blockWebsite ?? null;
        s.forceZoom = o.forceZoom ?? null;
        s.forceTextSelection = o.forceTextSelection ?? null;
        s.forceContextMenu = o.forceContextMenu ?? null;
        s.saveData = o.saveData ?? null;
        s.ignoreSslErrors = o.ignoreSslErrors ?? null;
        s.doNotTrack = o.doNotTrack ?? null;
        s.removeIdentifyingHeaders = o.removeIdentifyingHeaders ?? null;
        s.thirdPartyCookies = o.thirdPartyCookies ?? null;
        next.set(key, s);
      }
      this.settings = next;
      this.prefs = prefs;
      this.loaded = true;
    } catch (e) {
      logInfo(`SiteSettingsStore 读取失败，保留原有设置：${e}`);
      return;
    }
    logInfo(`SiteSettingsStore 初始化完成，${this.settings.size} 个站点有单独设置`);
  }

  private async save(): Promise<void> {
    if (!this.loaded || !this.prefs) {
      return;
    }
    const obj: Record<string, SiteSettingsJson> = {};
    this.settings.forEach((s: SiteSettings, domain: string) => {
      const item: SiteSettingsJson = {
        adblock: s.adblock, desktopMode: s.desktopMode,
        javascript: s.javascript, userAgent: s.userAgent,
        popupBlock: s.popupBlock, captureAudioVideo: s.captureAudioVideo,
        blockWebsite: s.blockWebsite, forceZoom: s.forceZoom,
        forceTextSelection: s.forceTextSelection, forceContextMenu: s.forceContextMenu,
        saveData: s.saveData, ignoreSslErrors: s.ignoreSslErrors,
        doNotTrack: s.doNotTrack, removeIdentifyingHeaders: s.removeIdentifyingHeaders,
        thirdPartyCookies: s.thirdPartyCookies
      };
      obj[domain] = item;
    });
    await this.prefs.put('sites', JSON.stringify(obj));
    await this.prefs.flush();
  }

  /** 取某地址的站点设置（按域名匹配，子域名继承主域名） */
  getForUrl(url: string): SiteSettings | null {
    const host: string = SiteSettingsStore.hostOf(url);
    if (host.length === 0) {
      return null;
    }
    if (this.settings.has(host)) {
      return this.settings.get(host) ?? null;
    }
    // 子域名继承：a.b.example.com 继承 example.com 的设置
    const parts: string[] = host.split('.');
    for (let i = 1; i < parts.length - 1; i++) {
      const parent: string = parts.slice(i).join('.');
      if (this.settings.has(parent)) {
        return this.settings.get(parent) ?? null;
      }
      // r937：本站设置多在 www.example.com 上存，passport/m 等兄弟
      // 子域也要继承同一份（B站桌面模式在 www 设、passport 登录页
      // 不生效实证）
      const wwwParent: string = `www.${parent}`;
      if (this.settings.has(wwwParent)) {
        return this.settings.get(wwwParent) ?? null;
      }
    }
    // www.example.com 本身也继承 example.com 上存的设置
    if (host.startsWith('www.') && this.settings.has(host.substring(4))) {
      return this.settings.get(host.substring(4)) ?? null;
    }
    return null;
  }

  /** 取或新建某域名的站点设置 */
  getOrCreate(domain: string): SiteSettings {
    const key: string = SiteSettingsStore.normalizeDomainKey(domain);
    if (!this.loaded) {
      throw new Error('站点设置尚未加载成功，无法创建或编辑配置');
    }
    let s: SiteSettings | undefined = this.settings.get(key);
    if (!s) {
      s = new SiteSettings(key);
      this.settings.set(key, s);
    }
    return s;
  }

  async set(domain: string, settings: SiteSettings): Promise<void> {
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const key: string = SiteSettingsStore.normalizeDomainKey(domain);
    settings.domain = key;
    this.settings.set(key, settings);
    await this.save();
  }

  async remove(domain: string): Promise<void> {
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const key: string = SiteSettingsStore.normalizeDomainKey(domain);
    this.settings.delete(key);
    await this.save();
  }

  getAll(): SiteSettings[] {
    return Array.from(this.settings.values());
  }

  /**
   * 域名键规范化：合法域名转小写、去尾点；IPv6（带不带方括号）压成
   * 规范形式。认不出来的旧键原样保留（只做 trim/小写），旧数据不丢。
   */
  private static normalizeDomainKey(domain: string): string {
    const key: string = domain.trim().toLowerCase();
    if ((key.startsWith('[') && key.endsWith(']')) || key.indexOf(':') >= 0) {
      const bare: string = key.startsWith('[') && key.endsWith(']') ?
        key.substring(1, key.length - 1) : key;
      const normalized: string = SiteSettingsStore.normalizeIpv6(bare);
      return normalized.length > 0 ? normalized : key;
    }
    const host: string = key.endsWith('.') ? key.substring(0, key.length - 1) : key;
    if (host.length === 0 || host.length > 253) {
      return host;
    }
    const labels: string[] = host.split('.');
    for (const label of labels) {
      if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) {
        return host;
      }
    }
    return labels.join('.');
  }

  /**
   * IPv6 规范化：校验并压成最短形式（如 0:0:0:0:0:0:0:1 → ::1），
   * 尾部 IPv4 写法（::ffff:192.168.0.1）先换成十六进制段再压。
   * 不合法返回空串。
   */
  private static normalizeIpv6(value: string): string {
    if (value.length === 0 || !/^[0-9a-fA-F:.]+$/.test(value)) {
      return '';
    }
    let text: string = value.toLowerCase();
    if (text.indexOf('.') >= 0) {
      const colon: number = text.lastIndexOf(':');
      if (colon < 0) {
        return '';
      }
      const octets: string[] = text.substring(colon + 1).split('.');
      if (octets.length !== 4) {
        return '';
      }
      for (const octet of octets) {
        if (!/^(0|[1-9][0-9]{0,2})$/.test(octet) || Number(octet) > 255) {
          return '';
        }
      }
      const high: number = Number(octets[0]) * 256 + Number(octets[1]);
      const low: number = Number(octets[2]) * 256 + Number(octets[3]);
      text = `${text.substring(0, colon + 1)}${high.toString(16)}:${low.toString(16)}`;
    }
    const halves: string[] = text.split('::');
    if (halves.length > 2) {
      return '';
    }
    const head: string[] = halves[0].length > 0 ? halves[0].split(':') : [];
    const tail: string[] = halves.length === 2 && halves[1].length > 0 ? halves[1].split(':') : [];
    const total: number = head.length + tail.length;
    if (halves.length === 1 ? total !== 8 : total >= 8) {
      return '';
    }
    const parts: string[] = [];
    for (const part of head) {
      if (!/^[0-9a-f]{1,4}$/.test(part)) {
        return '';
      }
      parts.push(parseInt(part, 16).toString(16));
    }
    if (halves.length === 2) {
      for (let i = 0; i < 8 - total; i++) {
        parts.push('0');
      }
    }
    for (const part of tail) {
      if (!/^[0-9a-f]{1,4}$/.test(part)) {
        return '';
      }
      parts.push(parseInt(part, 16).toString(16));
    }
    // 找最长的一段连续 0（至少 2 段）压成 ::
    let bestStart: number = -1;
    let bestLength: number = 0;
    let currentStart: number = -1;
    let currentLength: number = 0;
    for (let i = 0; i < parts.length; i++) {
      if (parts[i] === '0') {
        if (currentStart < 0) {
          currentStart = i;
        }
        currentLength++;
        if (currentLength >= 2 && currentLength > bestLength) {
          bestStart = currentStart;
          bestLength = currentLength;
        }
      } else {
        currentStart = -1;
        currentLength = 0;
      }
    }
    if (bestStart < 0) {
      return parts.join(':');
    }
    const left: string = parts.slice(0, bestStart).join(':');
    const right: string = parts.slice(bestStart + bestLength).join(':');
    return `${left}::${right}`;
  }

  /**
   * 取地址的规范化 hostname（站点规则匹配用）。
   * 用 HarmonyOS URL 解析 API（@kit.ArkTS 的 url.URL.parseURL）而不是
   * 手工拆串：用户信息（user:pass@）、IPv6 字面量、无路径查询串
   * （https://example.com?x=1）、默认端口、IDN 转 punycode 都由它
   * 按 WHATWG 口径处理，与 WebView 看到的 host 一致。
   * 只认 http/https（含协议相对 //）；解析失败、端口越界、域名标签
   * 不合法一律返回空串（不匹配任何站点规则）。
   * 注：SettingsStore.hostOf 现版是 private 的手工拆分版，本批不改它，
   * 两处口径暂时不一致，待 SettingsStore 批次对齐到同一实现。
   */
  static hostOf(input: string): string {
    try {
      const text: string = input.trim();
      let candidate: string = '';
      if (text.startsWith('//')) {
        candidate = `https:${text}`;
      } else if (/^https?:\/\//i.test(text)) {
        candidate = text;
      } else {
        return '';
      }
      const parsed: url.URL = url.URL.parseURL(candidate);
      const protocol: string = parsed.protocol.toLowerCase();
      if (protocol !== 'http:' && protocol !== 'https:') {
        return '';
      }
      if (parsed.port.length > 0 && Number(parsed.port) > 65535) {
        return '';
      }
      let host: string = parsed.hostname.toLowerCase();
      if (host.startsWith('[') && host.endsWith(']')) {
        host = host.substring(1, host.length - 1);
      }
      if (host.indexOf(':') >= 0) {
        return SiteSettingsStore.normalizeIpv6(host);
      }
      if (host.endsWith('.')) {
        host = host.substring(0, host.length - 1);
      }
      if (host.length === 0 || host.length > 253) {
        return '';
      }
      const labels: string[] = host.split('.');
      for (const label of labels) {
        if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) {
          return '';
        }
      }
      return labels.join('.');
    } catch (e) {
      return '';
    }
  }
}
