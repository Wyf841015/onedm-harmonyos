/**
 * r637：动态嗅探规则库（参考 cat-catch 通用规则行为学，原创实现，不抄代码）。
 * - 内置规则随包 rawfile/sniff-rules.json，仓库根 rules/sniff-rules.json 同源维护；
 * - 启动秒读：沙箱缓存（filesDir/sniff-rules.json）优先，其次 rawfile，最后代码内兜底，
 *   全程同步、不阻塞首帧；后台异步热更新（5 秒超时，主源+国内镜像容错切换），
 *   远程规则 version 更高且通过全量校验才覆盖沙箱并热切换内存规则；
 * - 云端损坏隔离：JSON.parse + 字段类型 + 正则预编译 + 长度/条数上限全校验，
 *   任一不过整包丢弃、沿用本地有效规则，绝不因云端改错一字导致启动闪退。
 * - r929：解析服务器 GET /rules（Bearer 令牌，复用 SettingsStore
 *   wxsphServerUrl/Token，清空即停用）作为第三远程源与现有双源并行、
 *   先到先采用；响应包装格式 {ok,version,sniff,adBlock} 取 sniff 字段
 *   再走同一 validateUntrusted 全量校验。服务器未配置/失败/校验不过
 *   沿用现有双源与本地，绝不影响现有功能。adBlock.patterns 与
 *   sniff.adBlockPatterns 以 sniff 为准（本次下发一致），不另建广告
 *   规则通道——广告拦截订阅源已有 FilterSourceStore 远程更新。
 * - r955：网页解析规则云端下发 v2——siteParsers 声明式站点解析器
 *   （域名 + URL 正则抠 id + 接口/页面模板 + JSON 路径/内嵌 JSON/
 *   HTML 正则提取候选），GenericSiteParser 本地执行、解析服务器同
 *   DSL 执行；适配新站只需改云端规则递增 version，不用更新软件。
 *   无任意脚本：模板只许 https 公网、请求头剥敏感项、正则预编译
 *   与条数/长度上限全校验，坏规则整包丢弃沿用本地。
 */
import fs from '@ohos.file.fs';
import http from '@ohos.net.http';
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';
import { hostnameOf, hostMatchesSuffix, isSensitiveHeaderName } from '../utils/UrlUtils';
import { writeTextFully } from '../utils/FsIo';
import { SettingsStore } from './SettingsStore';

/** 站点覆盖规则：按域名匹配，stripCsp 开主文档 CSP 剥离，extraHeaders 合并入
 * 下载请求头快照（不覆盖已有头、永不覆盖 Cookie），customJs 页面加载后 IIFE 执行 */
export interface SniffSiteOverride {
  hostPatterns: string[];
  stripCsp: boolean;
  extraHeaders: Record<string, string>;
  customJs: string;
}

/** r955：声明式站点解析候选规则——path 为 JSON 路径（a.b[].c、
 * a.*.b、a[0].b，| 分隔备选），regex 为 HTML 正则（取第 1 组），
 * 二者取一；urlTemplate 含 {value}/$1..$9 时拼最终地址，
 * valueRegex 过滤原始值，urlReplaceFrom/To 做字面替换（如去水印）。 */
export interface SniffSiteCandidateRule {
  kind: string;
  path: string;
  regex: string;
  label: string;
  ext: string;
  urlTemplate: string;
  valueRegex: string;
  urlReplaceFrom: string;
  urlReplaceTo: string;
  thumbnailPath: string;
}

/** r955：声明式站点解析器——hostPatterns 命中且 urlPattern 匹配时，
 * 按 fetchUrlTemplate（空=原页面，$1..$9 为 urlPattern 捕获组、
 * $1e 为 URL 编码版）取数，extractType=json/embeddedJson/htmlRegex。 */
export interface SniffSiteParser {
  name: string;
  hostPatterns: string[];
  urlPattern: string;
  fetchUrlTemplate: string;
  fetchHeaders: Record<string, string>;
  refererTemplate: string;
  extractType: string;
  embeddedVar: string;
  titlePath: string;
  titleRegex: string;
  candidates: SniffSiteCandidateRule[];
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
  siteParsers: SniffSiteParser[];
}

/** 远程规则源（可改）：主源 GitHub raw，镜像 jsDelivr 国内可达 */
const REMOTE_RULE_SOURCES: string[] = [
  'https://cdn.jsdelivr.net/gh/zuoshuo3/onedm-harmonyos@master/rules/sniff-rules.json',
  'https://raw.githubusercontent.com/zuoshuo3/onedm-harmonyos/master/rules/sniff-rules.json'
];
/** 热更新单源超时（毫秒）：与 REMOTE_RULE_SOURCES 同序，
 * raw 源在国内网络常连接超时，缩短且不重试，避免拖住判定 */
const REMOTE_TIMEOUTS_MS: number[] = [15000, 8000];
/** 各源是否重试一次（同序） */
const REMOTE_RETRY: boolean[] = [true, false];
const REMOTE_RETRY_DELAY_MS: number = 1000;
/** r929：解析服务器 /rules 源超时（毫秒）；自有服务器响应快，不重试，
 * 失败还有现有双源兜底，不拖住先到先采用判定 */
const SERVER_RULE_TIMEOUT_MS: number = 10000;

/** 一次远程拉取的源描述：label 只进日志（服务器源不打完整地址/令牌），
 * authToken 仅服务器源非空，wrapped=true 时响应是 {ok,sniff,...} 包装格式 */
interface SniffRemoteSource {
  url: string;
  label: string;
  timeoutMs: number;
  retry: boolean;
  authToken: string;
  wrapped: boolean;
}
/** r892：远程规则检查节流——6 小时内成功检查过就不再双源拉取，
 * 免每次冷启动都联网唤醒（规则更新最迟延后 6 小时生效） */
const REMOTE_CHECK_INTERVAL_MS: number = 6 * 60 * 60 * 1000;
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
  siteOverrides: [],
  siteParsers: []
};

interface SniffFetchResult {
  source: string;
  ok: boolean;
  text: string;
  stage: string;
  code: number;
  costMs: number;
  retryable: boolean;
}

export class SniffRuleManager {
  private static instance: SniffRuleManager | null = null;
  private rules: SniffRules = FALLBACK_RULES;
  private cachePath: string = '';
  private initialized: boolean = false;
  private refreshing: boolean = false;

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
      // 沙箱缓存与内置 rawfile 分别校验，选 version 最高的有效规则，
      // 避免应用升级后旧缓存长期遮蔽随包更新的内置规则
      const cached: SniffRules | null = this.readCacheSync();
      const bundled: SniffRules | null = this.readRawfileSync(context);
      if (bundled && bundled.version >= this.rules.version &&
        (!cached || bundled.version >= cached.version)) {
        this.rules = bundled;
        logInfo(`嗅探规则载入内置 rawfile v${bundled.version}`);
      } else if (cached && cached.version >= this.rules.version) {
        this.rules = cached;
        logInfo(`嗅探规则载入沙箱缓存 v${cached.version}`);
      } else {
        logInfo(`嗅探规则使用代码内兜底 v${this.rules.version}`);
      }
    } catch (e) {
      logWarn(`嗅探规则本地载入异常，沿用兜底: ${(e as Error).message}`);
    }
    // 后台热更新延迟启动，不抢首帧/启动关键路径；r892 节流：
    // 6 小时内成功检查过直接跳过，不再每次冷启动双源拉取
    if (this.remoteCheckedRecently()) {
      logInfo('嗅探规则 6 小时内已检查，跳过远程拉取');
      return;
    }
    setTimeout(() => {
      this.refreshRemote().catch((): void => {
      });
    }, 8000);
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

  /** r955：按 URL 匹配声明式站点解析器（保序，调用方逐个试） */
  matchSiteParsers(url: string): SniffSiteParser[] {
    const host: string = SniffRuleManager.hostOf(url);
    const out: SniffSiteParser[] = [];
    if (host.length === 0) {
      return out;
    }
    for (const parser of this.rules.siteParsers) {
      let hostHit: boolean = false;
      for (const pat of parser.hostPatterns) {
        if (pat === '*' || SniffRuleManager.hostMatches(host, pat.toLowerCase())) {
          hostHit = true;
          break;
        }
      }
      if (!hostHit) {
        continue;
      }
      try {
        if (new RegExp(parser.urlPattern, 'i').test(url)) {
          out.push(parser);
        }
      } catch (e) {
        // 校验期已预编译，运行期异常跳过该规则
      }
    }
    return out;
  }

  /**
   * r955：解析未命中时强制刷新规则（10 分钟节流）——云端刚加的新站
   * 规则不用等 6 小时冷启动检查，粘贴链接当场拉到就能解析。
   * 至多等 6 秒，超时沿用当前规则不拖住解析。
   */
  async refreshForParse(): Promise<void> {
    if (this.remoteCheckedRecently(10 * 60 * 1000)) {
      return;
    }
    const done: Promise<void> = this.refreshRemote();
    await Promise.race([
      done,
      new Promise<void>((resolve: () => void) => {
        setTimeout(resolve, 6000);
      })
    ]);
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
      if (existing.has(lk) || SniffRuleManager.isBlockedExtraHeader(lk)) {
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
      return SniffRuleManager.validateUntrusted(text);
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

  /** 上次成功检查时刻戳文件（cachePath 同目录 .checked）是否在节流窗内 */
  private remoteCheckedRecently(intervalMs: number = REMOTE_CHECK_INTERVAL_MS): boolean {
    try {
      if (this.cachePath.length === 0) {
        return false;
      }
      const stampPath: string = `${this.cachePath}.checked`;
      if (!fs.accessSync(stampPath)) {
        return false;
      }
      const ageMs: number = Date.now() - fs.statSync(stampPath).mtime;
      return ageMs >= 0 && ageMs < intervalMs;
    } catch (e) {
      return false;
    }
  }

  private markRemoteChecked(): void {
    try {
      if (this.cachePath.length === 0) {
        return;
      }
      const file: fs.File = fs.openSync(`${this.cachePath}.checked`,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        writeTextFully(file.fd, `${Date.now()}`);
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      // 戳写失败只影响节流，下次启动再拉一次
    }
  }

  private refreshRemote(): Promise<void> {
    if (this.refreshing) {
      return Promise.resolve();
    }
    this.refreshing = true;
    let resolveDone: () => void = (): void => {};
    const donePromise: Promise<void> = new Promise<void>(
      (resolve: () => void) => { resolveDone = resolve; });
    // r929：源清单 = 解析服务器 /rules（已配置才加，排最前）+ 现有双源。
    // SettingsStore 在 EntryAbility 启动期已 await init、本方法又延迟 8 秒
    // 才跑，读到的地址/令牌是落盘值；未配置（清空任一）不加服务器源，
    // 行为与此前逐字一致。SettingsStore 只依赖 Logger，无循环 import。
    const sources: SniffRemoteSource[] = [];
    const settings: SettingsStore = SettingsStore.getInstance();
    const serverBase: string = settings.parseServerBase();
    if (serverBase.length > 0) {
      sources.push({
        url: `${serverBase}/rules`, label: 'parse-server',
        timeoutMs: SERVER_RULE_TIMEOUT_MS, retry: false,
        authToken: settings.wxsphServerToken.trim(), wrapped: true
      });
    }
    for (let i: number = 0; i < REMOTE_RULE_SOURCES.length; i++) {
      sources.push({
        url: REMOTE_RULE_SOURCES[i], label: REMOTE_RULE_SOURCES[i],
        timeoutMs: REMOTE_TIMEOUTS_MS[i] ?? 15000,
        retry: REMOTE_RETRY[i] ?? false, authToken: '', wrapped: false
      });
    }
    // 多源并行、先到先采用：任一源先成功且 version 高于当前规则立即生效，
    // 不等其余源（raw 源常 15 秒超时+重试，曾让热更新白等约 30 秒）；
    // 迟到源若 version 更高再更新，不高于已采用则忽略；都失败沿用本地。
    let settled: number = 0;
    let adopted: boolean = false;
    let sawCandidate: boolean = false;
    const onSettled = (): void => {
      settled++;
      if (settled >= sources.length) {
        this.refreshing = false;
        if (sawCandidate) {
          this.markRemoteChecked();
        }
        if (!adopted && !sawCandidate) {
          logWarn('嗅探规则远程各源均未取得有效规则，沿用本地');
        }
        resolveDone();
      }
    };
    for (const source of sources) {
      SniffRuleManager.fetchWithRetry(source)
        .then((result: SniffFetchResult): void => {
          if (result.ok) {
            const ruleText: string | null = source.wrapped ?
              SniffRuleManager.unwrapServerRules(result.text) : result.text;
            const remote: SniffRules | null = ruleText === null ? null :
              SniffRuleManager.validateUntrusted(ruleText);
            if (!remote) {
              logWarn(`嗅探规则远程校验不通过，丢弃该源: ${result.source}`);
            } else {
              sawCandidate = true;
              logInfo(`嗅探规则远程候选 v${remote.version}（源 ${result.source}，${result.costMs}ms）`);
              if (remote.version <= this.rules.version) {
                logInfo(`嗅探规则候选 v${remote.version} 不高于当前 v${this.rules.version}，忽略（源 ${result.source}）`);
              } else if (!this.writeCacheSync(JSON.stringify(remote))) {
                // 先落沙箱再热切换：写失败不切换内存
                logWarn('嗅探规则沙箱写入失败，本次不热切换');
              } else {
                this.rules = remote;
                adopted = true;
                logInfo(`嗅探规则热更新成功 v${remote.version}（先到先采用，源 ${result.source}，耗时 ${result.costMs}ms）`);
              }
            }
          }
          onSettled();
        })
        .catch((): void => {
          onSettled();
        });
    }
    return donePromise;
  }

  /**
   * r929：解析服务器 /rules 包装响应拆包：{ok,version,sniff,adBlock}
   * 取 sniff 字段序列化回规则文本，再走 validateUntrusted 全量校验；
   * ok !== true 或 sniff 不是对象返回 null 丢弃该源。adBlock.patterns
   * 不单独采用——以 sniff.adBlockPatterns 为准（本次下发一致），广告
   * 拦截订阅源另有 FilterSourceStore 远程更新，不另建通道。
   * 无 sniff 字段时原样返回文本（兼容服务器直发裸规则格式），
   * 校验不过同样整包丢弃。
   */
  private static unwrapServerRules(text: string): string | null {
    try {
      const root: Record<string, Object> | null =
        SniffRuleManager.asRecord(JSON.parse(text) as Object);
      if (!root) {
        return null;
      }
      if (root['sniff'] === undefined) {
        return text;
      }
      if (root['ok'] !== true) {
        return null;
      }
      const sniff: Record<string, Object> | null =
        SniffRuleManager.asRecord(root['sniff']);
      return sniff === null ? null : JSON.stringify(sniff);
    } catch (e) {
      return null;
    }
  }

  private writeCacheSync(text: string): boolean {
    try {
      const tmpPath: string = `${this.cachePath}.tmp`;
      const file: fs.File = fs.openSync(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        writeTextFully(file.fd, text);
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

  private static async fetchWithRetry(source: SniffRemoteSource): Promise<SniffFetchResult> {
    const first: SniffFetchResult = await SniffRuleManager.fetchOnce(source);
    logInfo(`嗅探规则拉取 src=${source.label} attempt=1 ok=${first.ok} stage=${first.stage} ` +
      `code=${first.code} costMs=${first.costMs}`);
    if (first.ok || !first.retryable || !source.retry) {
      return first;
    }
    await new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, REMOTE_RETRY_DELAY_MS);
    });
    const second: SniffFetchResult = await SniffRuleManager.fetchOnce(source);
    logInfo(`嗅探规则拉取 src=${source.label} attempt=2 ok=${second.ok} stage=${second.stage} ` +
      `code=${second.code} costMs=${second.costMs}`);
    return second;
  }

  /**
   * 流式拉取规则：响应头先查 Content-Length、数据块累计超上限立即中止，
   * 完整响应不先进内存才判大小（上限 MAX_RULE_BYTES）。
   */
  private static fetchOnce(source: SniffRemoteSource): Promise<SniffFetchResult> {
    const url: string = source.url;
    const timeoutMs: number = source.timeoutMs;
    const startedAt: number = Date.now();
    return new Promise<SniffFetchResult>(
      (resolve: (v: SniffFetchResult) => void) => {
        const request: http.HttpRequest = http.createHttp();
        const buffer: Uint8Array = new Uint8Array(MAX_RULE_BYTES);
        let received: number = 0;
        let headersReceived: boolean = false;
        let settled: boolean = false;
        const cleanup = (): void => {
          try {
            request.off('headersReceive', onHeaders);
          } catch (e) {
            // 忽略
          }
          try {
            request.off('dataReceive', onData);
          } catch (e) {
            // 忽略
          }
          request.destroy();
        };
        const fail = (stage: string, code: number, retryable: boolean): void => {
          if (settled) {
            return;
          }
          settled = true;
          resolve({
            source: source.label, ok: false, text: '', stage: stage, code: code,
            costMs: Date.now() - startedAt, retryable: retryable
          });
          cleanup();
        };
        const onHeaders = (header: Object): void => {
          if (settled) {
            return;
          }
          headersReceived = true;
          let statusLine: string = '';
          let contentLength: number = -1;
          const raw: Record<string, Object> = header as Record<string, Object>;
          for (const key of Object.keys(raw)) {
            const lk: string = key.toLowerCase();
            if (lk === 'status-line') {
              statusLine = `${raw[key]}`;
            } else if (lk === 'content-length') {
              contentLength = Number(`${raw[key]}`);
            }
          }
          // 重定向中间响应不判定，等最终响应头
          if (/(^|\s)3\d{2}(\s|$)/.test(statusLine)) {
            return;
          }
          if (contentLength > MAX_RULE_BYTES) {
            fail('oversize', 0, false);
          }
        };
        const onData = (data: ArrayBuffer): void => {
          if (settled) {
            return;
          }
          if (data.byteLength > MAX_RULE_BYTES - received) {
            fail('oversize', 0, false);
            return;
          }
          buffer.set(new Uint8Array(data), received);
          received += data.byteLength;
        };
        request.on('headersReceive', onHeaders);
        request.on('dataReceive', onData);
        // r929：仅解析服务器源带 Bearer 令牌，现有双源不带；令牌不进日志
        const reqHeader: Record<string, string> = { 'Accept-Encoding': 'identity' };
        if (source.authToken.length > 0) {
          reqHeader['Authorization'] = `Bearer ${source.authToken}`;
        }
        const reqOptions: http.HttpRequestOptions = {
          method: http.RequestMethod.GET,
          header: reqHeader,
          expectDataType: http.HttpDataType.ARRAY_BUFFER,
          connectTimeout: timeoutMs,
          readTimeout: timeoutMs
        };
        if (source.authToken.length > 0) {
          // 带令牌的请求不跟重定向，防 Authorization 被带到跳转目标；
          // 服务器若跳转则本源失败、落现有双源，不影响规则可用性
          reqOptions.maxRedirects = 0;
        }
        request.requestInStream(url, reqOptions).then((code: number) => {
          if (settled) {
            return;
          }
          if (code !== 200) {
            fail('http', code, code === 408 || code === 429 || code >= 500);
            return;
          }
          settled = true;
          const text: string = new util.TextDecoder()
            .decodeToString(buffer.subarray(0, received));
          resolve({
            source: source.label, ok: true, text: text, stage: 'ok', code: 200,
            costMs: Date.now() - startedAt, retryable: false
          });
          cleanup();
        }).catch((e: Error) => {
          const rec: Record<string, Object> = e as Object as Record<string, Object>;
          const code: number = typeof rec['code'] === 'number' ?
            rec['code'] as number : 0;
          fail(SniffRuleManager.classifyStage(code, e.message ?? '', headersReceived),
            code, true);
        });
      });
  }

  /** 拉取失败阶段分类（日志/重试口径） */
  private static classifyStage(code: number, message: string,
    headersReceived: boolean): string {
    if (code === 2300006) {
      return 'dns';
    }
    if (code === 2300007) {
      return 'connect';
    }
    if (code === 2300035) {
      return 'tls';
    }
    const m: string = (message ?? '').toLowerCase();
    if (code === 2300028 || m.includes('timeout') || m.includes('timed out')) {
      return headersReceived ? 'timeout-read' : 'timeout-connect';
    }
    if (m.includes('resolve') || m.includes('dns') || m.includes('host')) {
      return 'dns';
    }
    if (m.includes('ssl') || m.includes('tls') || m.includes('certificate')) {
      return 'tls';
    }
    if (m.includes('connect') || m.includes('refused') || m.includes('reset') ||
      m.includes('unreachable') || m.includes('network')) {
      return 'connect';
    }
    return headersReceived ? 'read' : 'unknown';
  }

  // ---------- 校验（云端损坏隔离核心） ----------

  /**
   * 全量校验规则文本：空/超大/JSON 坏/字段类型错/正则非法/条数超限一律返回 null。
   * 正则在此预编译（new RegExp）——非法正则在写入沙箱前就被拦下。
   */
  static validate(text: string): SniffRules | null {
    try {
      if (!text || text.trim().length === 0 ||
        new util.TextEncoder().encodeInto(text).byteLength > MAX_RULE_BYTES) {
        return null;
      }
      const root: Record<string, Object> | null =
        SniffRuleManager.asRecord(JSON.parse(text) as Object);
      if (!root) {
        return null;
      }
      const version: Object = root['version'];
      if (typeof version !== 'number' || (version as number) <= 0 ||
        (version as number) > 1000000 ||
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
      // bodyScanRegex 预编译：非法正则抛错 → 整包丢弃。
      // adBlockPatterns 运行时是子串匹配，不按正则校验（合法字面关键词
      // 含未配对括号不应导致整包被拒）
      new RegExp(bodyScanRegex as string, 'gi');
      const minDur: Object = root['minMainVideoDurationSec'];
      if (typeof minDur !== 'number' || (minDur as number) < 0 || (minDur as number) > 3600) {
        return null;
      }
      const siteOverrides: SniffSiteOverride[] | null =
        SniffRuleManager.parseOverrides(root['siteOverrides']);
      if (!siteOverrides) {
        return null;
      }
      const siteParsers: SniffSiteParser[] | null =
        SniffRuleManager.parseSiteParsers(root['siteParsers']);
      if (!siteParsers) {
        return null;
      }
      const rules: SniffRules = {
        version: version as number,
        mediaExtensions: mediaExtensions,
        mediaMimePrefixes: mediaMimePrefixes,
        bodyScanRegex: bodyScanRegex as string,
        adBlockPatterns: adBlockPatterns,
        minMainVideoDurationSec: minDur as number,
        siteOverrides: siteOverrides,
        siteParsers: siteParsers
      };
      return rules;
    } catch (e) {
      return null;
    }
  }

  /**
   * 不可信来源（远程/沙箱缓存）校验：全量校验后剥离敏感字段——
   * customJs 清空、stripCsp 关闭、extraHeaders 只留非敏感头。
   * 规则源/镜像失陷也不能下发任意脚本或关 CSP（无签名通道的硬隔离）。
   */
  static validateUntrusted(text: string): SniffRules | null {
    const rules: SniffRules | null = SniffRuleManager.validate(text);
    if (!rules) {
      return null;
    }
    for (const ov of rules.siteOverrides) {
      ov.customJs = '';
      ov.stripCsp = false;
      const kept: Record<string, string> = {};
      for (const k of Object.keys(ov.extraHeaders)) {
        if (!SniffRuleManager.isBlockedExtraHeader(k.trim().toLowerCase())) {
          kept[k] = ov.extraHeaders[k];
        }
      }
      ov.extraHeaders = kept;
    }
    for (const parser of rules.siteParsers) {
      const kept: Record<string, string> = {};
      for (const k of Object.keys(parser.fetchHeaders)) {
        if (!SniffRuleManager.isBlockedExtraHeader(k.trim().toLowerCase())) {
          kept[k] = parser.fetchHeaders[k];
        }
      }
      parser.fetchHeaders = kept;
    }
    return rules;
  }

  /** extraHeaders 禁止项：凭据类 + 逐跳/长度/来源类头 */
  private static isBlockedExtraHeader(name: string): boolean {
    if (isSensitiveHeaderName(name)) {
      return true;
    }
    return name === 'host' || name === 'range' || name === 'if-range' ||
      name === 'content-length' || name === 'connection' ||
      name === 'accept-encoding' || name === 'referer' || name === 'origin' ||
      name === 'proxy-connection' || name === 'te' || name === 'trailer' ||
      name === 'transfer-encoding' || name === 'upgrade';
  }

  /**
   * r955：声明式站点解析器全量校验——正则预编译、模板只许 https、
   * 条数/长度上限、kind/extractType 白名单；任一不过整包丢弃。
   */
  private static parseSiteParsers(value: Object): SniffSiteParser[] | null {
    if (value === undefined || value === null) {
      return [];
    }
    if (!Array.isArray(value) || (value as Object[]).length > 100) {
      return null;
    }
    const out: SniffSiteParser[] = [];
    for (const item of value as Object[]) {
      const rec: Record<string, Object> | null = SniffRuleManager.asRecord(item);
      if (!rec) {
        return null;
      }
      const str = (key: string, maxLen: number): string | null => {
        const v: Object = rec[key];
        if (v === undefined || v === null) {
          return '';
        }
        if (typeof v !== 'string' || (v as string).length > maxLen) {
          return null;
        }
        return v as string;
      };
      const name: string | null = str('name', 64);
      const urlPattern: string | null = str('urlPattern', MAX_REGEX_LEN);
      const fetchUrlTemplate: string | null = str('fetchUrlTemplate', 1024);
      const refererTemplate: string | null = str('refererTemplate', 1024);
      const extractType: string | null = str('extractType', 32);
      const embeddedVar: string | null = str('embeddedVar', 128);
      const titlePath: string | null = str('titlePath', 512);
      const titleRegex: string | null = str('titleRegex', MAX_REGEX_LEN);
      const hostPatterns: string[] | null =
        SniffRuleManager.stringArray(rec['hostPatterns']);
      if (name === null || name.length === 0 || urlPattern === null ||
        urlPattern.length === 0 || fetchUrlTemplate === null ||
        refererTemplate === null || extractType === null ||
        embeddedVar === null || titlePath === null || titleRegex === null ||
        !hostPatterns || hostPatterns.length === 0) {
        return null;
      }
      if (extractType !== 'json' && extractType !== 'embeddedJson' &&
        extractType !== 'htmlRegex') {
        return null;
      }
      if (fetchUrlTemplate.length > 0 &&
        !fetchUrlTemplate.toLowerCase().startsWith('https://')) {
        return null;
      }
      if (refererTemplate.length > 0 &&
        !refererTemplate.toLowerCase().startsWith('https://')) {
        return null;
      }
      try {
        new RegExp(urlPattern, 'i');
        if (titleRegex.length > 0) {
          new RegExp(titleRegex, 'i');
        }
      } catch (e) {
        return null;
      }
      const fetchHeaders: Record<string, string> = {};
      const rawHeaders: Object = rec['fetchHeaders'];
      if (rawHeaders !== undefined && rawHeaders !== null) {
        const headerRec: Record<string, Object> | null =
          SniffRuleManager.asRecord(rawHeaders);
        if (!headerRec) {
          return null;
        }
        for (const k of Object.keys(headerRec)) {
          const v: Object = headerRec[k];
          if (typeof v !== 'string' || k.length > 128 ||
            (v as string).length > 1024) {
            return null;
          }
          fetchHeaders[k] = v as string;
        }
      }
      const rawCands: Object = rec['candidates'];
      if (!Array.isArray(rawCands) || (rawCands as Object[]).length === 0 ||
        (rawCands as Object[]).length > 20) {
        return null;
      }
      const candidates: SniffSiteCandidateRule[] = [];
      for (const candItem of rawCands as Object[]) {
        const crec: Record<string, Object> | null =
          SniffRuleManager.asRecord(candItem);
        if (!crec) {
          return null;
        }
        const cstr = (key: string, maxLen: number): string | null => {
          const v: Object = crec[key];
          if (v === undefined || v === null) {
            return '';
          }
          if (typeof v !== 'string' || (v as string).length > maxLen) {
            return null;
          }
          return v as string;
        };
        const kind: string | null = cstr('kind', 16);
        const path: string | null = cstr('path', 512);
        const regex: string | null = cstr('regex', MAX_REGEX_LEN);
        const label: string | null = cstr('label', 64);
        const ext: string | null = cstr('ext', 16);
        const urlTemplate: string | null = cstr('urlTemplate', 1024);
        const valueRegex: string | null = cstr('valueRegex', MAX_REGEX_LEN);
        const urlReplaceFrom: string | null = cstr('urlReplaceFrom', 256);
        const urlReplaceTo: string | null = cstr('urlReplaceTo', 256);
        const thumbnailPath: string | null = cstr('thumbnailPath', 512);
        if (kind === null || path === null || regex === null ||
          label === null || ext === null || urlTemplate === null ||
          valueRegex === null || urlReplaceFrom === null ||
          urlReplaceTo === null || thumbnailPath === null) {
          return null;
        }
        if (kind !== 'video' && kind !== 'image' && kind !== 'audio' &&
          kind !== 'file') {
          return null;
        }
        if (path.length === 0 && regex.length === 0) {
          return null;
        }
        if (urlTemplate.length > 0 &&
          !urlTemplate.toLowerCase().startsWith('https://') &&
          urlTemplate.indexOf('{value}') !== 0) {
          return null;
        }
        try {
          if (regex.length > 0) {
            new RegExp(regex, 'gi');
          }
          if (valueRegex.length > 0) {
            new RegExp(valueRegex, 'i');
          }
        } catch (e) {
          return null;
        }
        candidates.push({
          kind: kind, path: path, regex: regex, label: label, ext: ext,
          urlTemplate: urlTemplate, valueRegex: valueRegex,
          urlReplaceFrom: urlReplaceFrom, urlReplaceTo: urlReplaceTo,
          thumbnailPath: thumbnailPath
        });
      }
      out.push({
        name: name, hostPatterns: hostPatterns, urlPattern: urlPattern,
        fetchUrlTemplate: fetchUrlTemplate, fetchHeaders: fetchHeaders,
        refererTemplate: refererTemplate, extractType: extractType,
        embeddedVar: embeddedVar, titlePath: titlePath,
        titleRegex: titleRegex, candidates: candidates
      });
    }
    return out;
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
    // 严格主机名解析：用户信息/端口/IPv6 不会被误认成受信站点
    return hostnameOf(url);
  }

  private static hostMatches(host: string, pattern: string): boolean {
    let h: string = host;
    let pat: string = pattern;
    if (h.endsWith('.')) {
      h = h.substring(0, h.length - 1);
    }
    if (pat.endsWith('.')) {
      pat = pat.substring(0, pat.length - 1);
    }
    if (h.length === 0 || pat.length === 0) {
      return false;
    }
    if (pat.startsWith('*.')) {
      const suffix: string = pat.substring(2);
      if (suffix.length > 0 && suffix.indexOf('*') < 0) {
        return h !== suffix && hostMatchesSuffix(h, suffix);
      }
      return false;
    }
    if (pat.indexOf('*') >= 0) {
      return false;
    }
    return hostMatchesSuffix(h, pat);
  }
}
