/**
 * r637：动态嗅探规则库（参考 cat-catch 通用规则行为学，原创实现，不抄代码）。
 * - 内置规则随包 rawfile/sniff-rules.json，仓库根 rules/sniff-rules.json 同源维护；
 * - 启动秒读：沙箱缓存（filesDir/sniff-rules.json）优先，其次 rawfile，最后代码内兜底，
 *   全程同步、不阻塞首帧；后台异步热更新（5 秒超时，主源+国内镜像容错切换），
 *   远程规则 version 更高且通过全量校验才覆盖沙箱并热切换内存规则；
 * - 云端损坏隔离：JSON.parse + 字段类型 + 正则预编译 + 长度/条数上限全校验，
 *   任一不过整包丢弃、沿用本地有效规则，绝不因云端改错一字导致启动闪退。
 */
import fs from '@ohos.file.fs';
import http from '@ohos.net.http';
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';

/** 站点覆盖规则：按域名匹配，stripCsp 开主文档 CSP 剥离，extraHeaders 合并入
 * 下载请求头快照（不覆盖已有头、永不覆盖 Cookie），customJs 页面加载后 IIFE 执行 */
export interface SniffSiteOverride {
  hostPatterns: string[];
  stripCsp: boolean;
  extraHeaders: Record<string, string>;
  customJs: string;
}

/** 嗅探规则表（与 sniff-rules.json 一一对应） */
export interface SniffRules {
  version: number;
  mediaExtensions: string[];
  mediaMimePrefixes: string[];
  bodyScanRegex: string;
  adBlockPatterns: string[];
  minMainVideoDurationSec: number;
  siteOverrides: SniffSiteOverride[];
}

/** 远程规则源（可改）：主源 GitHub raw，镜像 jsDelivr 国内可达 */
const REMOTE_RULE_SOURCES: string[] = [
  'https://raw.githubusercontent.com/zuoshuo3/onedm-harmonyos/master/rules/sniff-rules.json',
  'https://cdn.jsdelivr.net/gh/zuoshuo3/onedm-harmonyos@master/rules/sniff-rules.json'
];
/** 热更新单源超时（毫秒） */
const REMOTE_TIMEOUT_MS: number = 5000;
/** 规则文件大小上限：防云端误传大文件/二进制进内存与沙箱 */
const MAX_RULE_BYTES: number = 256 * 1024;
const MAX_LIST_ITEMS: number = 200;
const MAX_REGEX_LEN: number = 512;
const MAX_CUSTOM_JS_LEN: number = 32 * 1024;

/** 代码内兜底规则（与内置 sniff-rules.json 同内容，rawfile 读取失败时保底可用） */
const FALLBACK_RULES: SniffRules = {
  version: 1,
  mediaExtensions: ['.m3u8', '.mpd', '.mp4', '.m4v', '.webm', '.mov', '.mkv', '.flv',
    '.3gp', '.3g2', '.mpg', '.mpeg', '.avi', '.wmv', '.ts', '.m4s',
    '.mp3', '.m4a', '.aac', '.flac', '.ogg', '.wav', '.opus'],
  mediaMimePrefixes: ['video/', 'audio/', 'application/vnd.apple.mpegurl',
    'application/x-mpegurl', 'application/dash+xml', 'application/octet-stream-m3u8'],
  bodyScanRegex: 'https?:\\/\\/[^\\s"\'<>\\\\]+?\\.(?:m3u8|mpd|mp4|flv|m4s)(?:\\?[^\\s"\'<>\\\\]*)?',
  adBlockPatterns: ['adjump', 'advert', '_ad_', 'preroll', 'midroll', 'postroll',
    '/ads/', 'adserver', 'doubleclick', 'googlesyndication'],
  minMainVideoDurationSec: 15,
  siteOverrides: []
};

export class SniffRuleManager {
  private static instance: SniffRuleManager | null = null;
  private rules: SniffRules = FALLBACK_RULES;
  private cachePath: string = '';
  private initialized: boolean = false;

  static getInstance(): SniffRuleManager {
    if (!SniffRuleManager.instance) {
      SniffRuleManager.instance = new SniffRuleManager();
    }
    return SniffRuleManager.instance;
  }

  /**
   * 初始化（幂等、不阻塞）：同步秒读沙箱缓存/rawfile 定版当前规则，
   * 随后后台异步热更新，绝不 await 网络。
   */
  init(context: Context): void {
    if (this.initialized) {
      return;
    }
    this.initialized = true;
    try {
      this.cachePath = `${context.filesDir}/sniff-rules.json`;
      // 1) 沙箱缓存（上次热更新落盘的）：合法且 version 不低于兜底才用
      const cached: SniffRules | null = this.readCacheSync();
      if (cached && cached.version >= this.rules.version) {
        this.rules = cached;
        logInfo(`嗅探规则载入沙箱缓存 v${cached.version}`);
      } else {
        // 2) 内置 rawfile
        const bundled: SniffRules | null = this.readRawfileSync(context);
        if (bundled && bundled.version >= this.rules.version) {
          this.rules = bundled;
          logInfo(`嗅探规则载入内置 rawfile v${bundled.version}`);
        } else {
          logInfo(`嗅探规则使用代码内兜底 v${this.rules.version}`);
        }
      }
    } catch (e) {
      logWarn(`嗅探规则本地载入异常，沿用兜底: ${(e as Error).message}`);
    }
    // 3) 后台热更新（fire-and-forget，失败静默沿用本地）
    this.refreshRemote().catch(() => {});
  }

  getRules(): SniffRules {
    return this.rules;
  }

  get version(): number {
    return this.rules.version;
  }

  get minMainVideoDurationSec(): number {
    return this.rules.minMainVideoDurationSec;
  }

  get bodyScanRegex(): string {
    return this.rules.bodyScanRegex;
  }

  /** URL 是否命中广告关键词（adBlockPatterns 子串、大小写不敏感） */
  isAdByRules(url: string): boolean {
    const lower: string = url.toLowerCase();
    for (const pat of this.rules.adBlockPatterns) {
      if (pat.length > 0 && lower.includes(pat.toLowerCase())) {
        return true;
      }
    }
    return false;
  }

  /** 按 URL 域名匹配站点覆盖规则（hostPatterns 支持 *.example.com / 精确域名 / 子串） */
  matchSiteOverride(url: string): SniffSiteOverride | null {
    const host: string = SniffRuleManager.hostOf(url);
    if (host.length === 0) {
      return null;
    }
    for (const ov of this.rules.siteOverrides) {
      for (const pat of ov.hostPatterns) {
        if (SniffRuleManager.hostMatches(host, pat.toLowerCase())) {
          return ov;
        }
      }
    }
    return null;
  }

  /**
   * 把站点 extraHeaders 合并入请求头快照 JSON：只补缺失键（大小写不敏感判重），
   * 永不覆盖已有头、永不写入/覆盖 Cookie（登录态以浏览器实取为准）。
   * pageUrl 优先匹配（规则按站点配），不命中再按链接 URL 匹配。
   */
  mergeExtraHeaders(headersJson: string, pageUrl: string, linkUrl: string): string {
    let ov: SniffSiteOverride | null = this.matchSiteOverride(pageUrl);
    if (!ov) {
      ov = this.matchSiteOverride(linkUrl);
    }
    if (!ov) {
      return headersJson;
    }
    const extraKeys: string[] = Object.keys(ov.extraHeaders);
    if (extraKeys.length === 0) {
      return headersJson;
    }
    let headers: Record<string, string> = {};
    if (headersJson.length > 0) {
      try {
        const parsed: Object = JSON.parse(headersJson) as Object;
        const rec: Record<string, Object> | null = SniffRuleManager.asRecord(parsed);
        if (rec) {
          for (const k of Object.keys(rec)) {
            const v: Object = rec[k];
            if (typeof v === 'string') {
              headers[k] = v as string;
            }
          }
        }
      } catch (e) {
        headers = {};
      }
    }
    const existing: Set<string> = new Set<string>();
    for (const k of Object.keys(headers)) {
      existing.add(k.toLowerCase());
    }
    let added: number = 0;
    for (const k of extraKeys) {
      const lk: string = k.toLowerCase();
      if (lk === 'cookie' || existing.has(lk)) {
        continue;
      }
      headers[k] = ov.extraHeaders[k];
      existing.add(lk);
      added++;
    }
    if (added > 0) {
      logInfo(`嗅探规则 extraHeaders 合并 ${added} 项（不覆盖已有头/Cookie）`);
    }
    return JSON.stringify(headers);
  }

  // ---------- 本地载入 ----------

  private readCacheSync(): SniffRules | null {
    try {
      if (this.cachePath.length === 0 || !fs.accessSync(this.cachePath)) {
        return null;
      }
      const text: string = fs.readTextSync(this.cachePath);
      return SniffRuleManager.validate(text);
    } catch (e) {
      logWarn(`嗅探规则沙箱缓存读取失败，忽略: ${(e as Error).message}`);
      return null;
    }
  }

  private readRawfileSync(context: Context): SniffRules | null {
    try {
      const bytes: Uint8Array = context.resourceManager.getRawFileContentSync('sniff-rules.json');
      const text: string = new util.TextDecoder().decodeToString(bytes);
      return SniffRuleManager.validate(text);
    } catch (e) {
      logWarn(`嗅探规则 rawfile 读取失败，忽略: ${(e as Error).message}`);
      return null;
    }
  }

  // ---------- 远程热更新 ----------

  private async refreshRemote(): Promise<void> {
    for (const source of REMOTE_RULE_SOURCES) {
      try {
        const text: string = await SniffRuleManager.fetchWithTimeout(source, REMOTE_TIMEOUT_MS);
        const remote: SniffRules | null = SniffRuleManager.validate(text);
        if (!remote) {
          logWarn(`嗅探规则远程校验不通过，丢弃该源: ${source}`);
          continue;
        }
        if (remote.version <= this.rules.version) {
          // r638：主源陈旧（200 但版本不高于本地）不直接收工，继续探测镜像源，
          // 取两者中 version 更高的有效规则——主源 CDN 缓存未刷新时镜像可能已更新
          logInfo(`嗅探规则远程 v${remote.version} 不高于本地 v${this.rules.version}，继续探测下一源`);
          continue;
        }
        // 先落沙箱再热切换：写失败不切换内存，避免重启后版本回退不一致
        if (!this.writeCacheSync(text)) {
          logWarn('嗅探规则沙箱写入失败，本次不热切换');
          return;
        }
        this.rules = remote;
        logInfo(`嗅探规则热更新成功 v${remote.version}（源 ${source}）`);
        return;
      } catch (e) {
        logWarn(`嗅探规则远程拉取失败，试下一源: ${source} - ${(e as Error).message}`);
      }
    }
  }

  private writeCacheSync(text: string): boolean {
    try {
      const tmpPath: string = `${this.cachePath}.tmp`;
      const file: fs.File = fs.openSync(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, text);
      } finally {
        fs.closeSync(file);
      }
      fs.renameSync(tmpPath, this.cachePath);
      return true;
    } catch (e) {
      logWarn(`嗅探规则缓存写入异常: ${(e as Error).message}`);
      return false;
    }
  }

  private static fetchWithTimeout(url: string, timeoutMs: number): Promise<string> {
    return new Promise<string>((resolve: (v: string) => void, reject: (e: Error) => void) => {
      const request: http.HttpRequest = http.createHttp();
      request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs
      }).then((response: http.HttpResponse) => {
        try {
          if (response.responseCode !== 200) {
            reject(new Error(`HTTP ${response.responseCode}`));
            return;
          }
          const text: string = response.result as string;
          if (text.length > MAX_RULE_BYTES) {
            reject(new Error('规则文件超大小上限'));
            return;
          }
          resolve(text);
        } finally {
          request.destroy();
        }
      }).catch((e: Error) => {
        request.destroy();
        reject(e);
      });
    });
  }

  // ---------- 校验（云端损坏隔离核心） ----------

  /**
   * 全量校验规则文本：空/超大/JSON 坏/字段类型错/正则非法/条数超限一律返回 null。
   * 正则在此预编译（new RegExp）——非法正则在写入沙箱前就被拦下。
   */
  static validate(text: string): SniffRules | null {
    try {
      if (!text || text.trim().length === 0 || text.length > MAX_RULE_BYTES) {
        return null;
      }
      const root: Record<string, Object> | null =
        SniffRuleManager.asRecord(JSON.parse(text) as Object);
      if (!root) {
        return null;
      }
      const version: Object = root['version'];
      if (typeof version !== 'number' || (version as number) <= 0 ||
        Math.floor(version as number) !== (version as number)) {
        return null;
      }
      const mediaExtensions: string[] | null =
        SniffRuleManager.stringArray(root['mediaExtensions']);
      const mediaMimePrefixes: string[] | null =
        SniffRuleManager.stringArray(root['mediaMimePrefixes']);
      const adBlockPatterns: string[] | null =
        SniffRuleManager.stringArray(root['adBlockPatterns']);
      if (!mediaExtensions || !mediaMimePrefixes || !adBlockPatterns) {
        return null;
      }
      const bodyScanRegex: Object = root['bodyScanRegex'];
      if (typeof bodyScanRegex !== 'string' ||
        (bodyScanRegex as string).length === 0 ||
        (bodyScanRegex as string).length > MAX_REGEX_LEN) {
        return null;
      }
      // 正则预编译：非法正则抛错 → 整包丢弃；adBlockPatterns 同样预编译防坏词
      new RegExp(bodyScanRegex as string, 'gi');
      for (const pat of adBlockPatterns) {
        new RegExp(pat, 'i');
      }
      const minDur: Object = root['minMainVideoDurationSec'];
      if (typeof minDur !== 'number' || (minDur as number) < 0 || (minDur as number) > 3600) {
        return null;
      }
      const siteOverrides: SniffSiteOverride[] | null =
        SniffRuleManager.parseOverrides(root['siteOverrides']);
      if (!siteOverrides) {
        return null;
      }
      const rules: SniffRules = {
        version: version as number,
        mediaExtensions: mediaExtensions,
        mediaMimePrefixes: mediaMimePrefixes,
        bodyScanRegex: bodyScanRegex as string,
        adBlockPatterns: adBlockPatterns,
        minMainVideoDurationSec: minDur as number,
        siteOverrides: siteOverrides
      };
      return rules;
    } catch (e) {
      return null;
    }
  }

  private static parseOverrides(value: Object): SniffSiteOverride[] | null {
    if (value === undefined || value === null) {
      return [];
    }
    if (!Array.isArray(value) || (value as Object[]).length > MAX_LIST_ITEMS) {
      return null;
    }
    const out: SniffSiteOverride[] = [];
    for (const item of value as Object[]) {
      const rec: Record<string, Object> | null = SniffRuleManager.asRecord(item);
      if (!rec) {
        return null;
      }
      const hostPatterns: string[] | null = SniffRuleManager.stringArray(rec['hostPatterns']);
      if (!hostPatterns || hostPatterns.length === 0) {
        return null;
      }
      const stripCsp: Object = rec['stripCsp'];
      if (stripCsp !== undefined && typeof stripCsp !== 'boolean') {
        return null;
      }
      const extraHeaders: Record<string, string> = {};
      const rawHeaders: Object = rec['extraHeaders'];
      if (rawHeaders !== undefined && rawHeaders !== null) {
        const headerRec: Record<string, Object> | null = SniffRuleManager.asRecord(rawHeaders);
        if (!headerRec) {
          return null;
        }
        for (const k of Object.keys(headerRec)) {
          const v: Object = headerRec[k];
          if (typeof v !== 'string' || k.length > 128 || (v as string).length > 1024) {
            return null;
          }
          extraHeaders[k] = v as string;
        }
      }
      const customJs: Object = rec['customJs'];
      if (customJs !== undefined &&
        (typeof customJs !== 'string' || (customJs as string).length > MAX_CUSTOM_JS_LEN)) {
        return null;
      }
      const ov: SniffSiteOverride = {
        hostPatterns: hostPatterns,
        stripCsp: stripCsp === true,
        extraHeaders: extraHeaders,
        customJs: typeof customJs === 'string' ? customJs as string : ''
      };
      out.push(ov);
    }
    return out;
  }

  private static asRecord(value: Object): Record<string, Object> | null {
    if (typeof value === 'object' && value !== null && !Array.isArray(value)) {
      return value as Record<string, Object>;
    }
    return null;
  }

  private static stringArray(value: Object): string[] | null {
    if (!Array.isArray(value) || (value as Object[]).length > MAX_LIST_ITEMS) {
      return null;
    }
    const out: string[] = [];
    for (const item of value as Object[]) {
      if (typeof item !== 'string' || (item as string).length > 256) {
        return null;
      }
      out.push(item as string);
    }
    return out;
  }

  private static hostOf(url: string): string {
    try {
      const parts: string[] = url.split('/');
      if (parts.length >= 3) {
        return parts[2].split(':')[0].toLowerCase();
      }
    } catch (e) {
      // 忽略
    }
    return '';
  }

  private static hostMatches(host: string, pattern: string): boolean {
    if (pattern.length === 0) {
      return false;
    }
    if (pattern.startsWith('*.')) {
      const suffix: string = pattern.substring(1);
      return host.endsWith(suffix) && host.length > suffix.length;
    }
    if (pattern.includes('*')) {
      const cleaned: string = pattern.replace(/\*/g, '');
      return cleaned.length > 0 && host.includes(cleaned);
    }
    return host === pattern || host.endsWith(`.${pattern}`);
  }
}
