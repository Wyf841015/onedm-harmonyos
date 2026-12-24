/**
 * 广告拦截器（原创实现）
 * 对应原 1DM 的广告拦截（assets/adblocker/ 的 uBlock 风格规则 + 域名拦截 + 白名单 + 弹窗拦截）。
 * 鸿蒙上用 Web 的 onInterceptRequest 做域名级拦截：请求地址的域名命中内置/自定义拦截规则
 * 且当前站不在白名单里，就返回空响应（广告资源加载不到）；弹窗拦截靠注入脚本封掉 window.open。
 * 内置规则是常见的广告/追踪域名清单（EasyList/AdGuard 类公开规则里常见的域名），
 * 用户可在设置里加自定义规则和白名单。
 */
import preferences from '@ohos.data.preferences';
import { yieldToFrame } from '../utils/YieldFrame';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { SettingsStore } from './SettingsStore';
import { FilterSourceStore } from './FilterSourceStore';
import { SiteSettingsStore, SiteSettings } from './SiteSettingsStore';
import {
  FilterEngine, FilterEngineSnapshot, NetworkFilter, RedirectResources,
  FilterMatch, ResourceType
} from './FilterEngine';
import { logInfo, logWarn } from '../utils/Logger';
import { UiActivity } from '../utils/UiActivity';

/** 内置拦截域名（广告/追踪服务常见域名，子域名也命中） */
const BUILTIN_BLOCKED_DOMAINS: string[] = [
  'doubleclick.net', 'googlesyndication.com', 'googleadservices.com', 'google-analytics.com',
  'googletagmanager.com', 'googletagservices.com', 'adservice.google.com', 'ads.google.com',
  'pagead2.googlesyndication.com', 'tpc.googlesyndication.com', 'adsense.google.com',
  'amazon-adsystem.com', 'ads.yahoo.com', 'ads.yandex.ru', 'yandexadexchange.net',
  'connect.facebook.net', 'graph.facebook.com',
  'ads.twitter.com', 'analytics.twitter.com', 'ads.linkedin.com',
  'scorecardresearch.com', 'quantserve.com', 'hotjar.com', 'mixpanel.com',
  'segment.com', 'amplitude.com', 'fullstory.com', 'crazyegg.com',
  'adnxs.com', 'adsrvr.org', 'criteo.com', 'criteo.net', 'outbrain.com',
  'taboola.com', 'mgid.com', 'revcontent.com', 'zemanta.com',
  'popads.net', 'popcash.net', 'adcash.com', 'propellerads.com',
  'exoclick.com', 'trafficjunky.com', 'juicyads.com', 'adsterra.com',
  'a-ads.com', 'coinzilla.com', 'bitmedia.io', 'adbit.co',
  'adskeeper.com', 'advertising.com', 'smartadserver.com', 'pubmatic.com',
  'rubiconproject.com', 'openx.net', 'moatads.com', 'adsafeprotected.com',
  'adcolony.com', 'unityads.unity3d.com', 'applovin.com',
  'vungle.com', 'ironsrc.com', 'chartboost.com', 'tapjoy.com',
  'flurry.com', 'appsflyer.com', 'adjust.com', 'branch.io',
  'onesignal.com', 'pushwoosh.com', 'cleverpush.com',
  '2mdn.net', 'adsystem.com', 'adform.net', 'adnxs.net',
  'liadm.com', 'mathtag.com', 'bluekai.com', 'rlcdn.com',
  'demdex.net', 'everesttech.net', 'krxd.net', 'contextweb.com',
  'simpli.fi', 'bidswitch.net', 'smaato.com', 'inmobi.com',
  'leadbolt.com', 'airpush.com', 'startapp.com', 'appnext.com'
];

/**
 * 站点“基础资源 CDN”白名单：这些域承载门户/搜索/视频站的 CSS/JS/图片骨架，
 * 被规则源误杀会让整站样式与脚本全挂（实机日志里百度 ms.bdstatic.com 的 css/js 被拦，
 * 页面直接白板 + 一堆 ERR_FAILED）。它们确实也会挂广告，但拦了代价更大。
 */
const BUILTIN_ALLOW_DOMAINS: string[] = [
  'bdstatic.com', 'bcebos.com', 'bdimg.com', 'bdurl.net',
  'gtimg.com', 'qpic.cn', 'myqcloud.com', 'tencent-cloud.com',
  'alicdn.com', 'aliyun.com', 'taobao.com', 'tmall.com',
  'byteimg.com', 'pstatp.com', 'bytednsdoc.com', 'bytecdn.cn',
  'sinaimg.cn', 'weibo.com', 'sina.com.cn', 'zhimg.com', 'hdslb.com',
  'gstatic.com', 'googleusercontent.com', 'ggpht.com',
  'x.com', 'twitter.com', 'twimg.com',
  '1drv.ms', 'onedrive.com', 'onedrive.live.com', '1drv.com',
  'sharepoint.com', 'sharepointonline.com', 'onedriveusercontent.com',
  'login.live.com', 'account.live.com', 'login.microsoftonline.com',
  'login.microsoft.com', 'graph.microsoft.com', 'msauth.net', 'msftauth.net',
  'msauthimages.net', 'msftauthimages.net', 'cdn.office.net',
  'static.microsoft', 'substrate.office.com', 'ecs.office.com'
];

/**
 * r943 登录/验证码域放行集：订阅规则（EasyPrivacy/AdGuard/Fanboy 等）
 * 常把极验等验证码域当追踪拦掉，B站登录弹窗在 www 页内跨域请求
 * passport 二维码/验证码接口也被误杀——表现为扫码“接口请求失败”、
 * 二次校验验证码空白。这些域只承载登录与人机验证，拦了代价是
 * 登不进去，整域放行（passport 只放子域本身，不放 bilibili.com
 * 全域，data.bilibili.com 等埋点照拦）。
 */
const LOGIN_ALLOW_DOMAINS: string[] = [
  'passport.bilibili.com', 'api.bilibili.com', 'account.bilibili.com',
  'geetest.com', 'geetest.cn',
  'hcaptcha.com', 'recaptcha.net', 'captcha.qq.com',
  'turing.captcha.qcloud.com'
];
const LOGIN_ALLOW_SET: Set<string> = new Set<string>();
for (const d of LOGIN_ALLOW_DOMAINS) {
  LOGIN_ALLOW_SET.add(d);
}

/** 微软家族域（OneDrive/SharePoint/登录）：弹窗跨域放行与拦截豁免的判定集 */
const MICROSOFT_FAMILY_DOMAINS: string[] = [
  '1drv.ms', 'onedrive.com', 'onedrive.live.com', '1drv.com',
  'sharepoint.com', 'sharepointonline.com', 'login.live.com', 'account.live.com',
  'login.microsoftonline.com', 'login.microsoft.com'
];

/** 白名单 Set（与拦截表同样的“查 host 及各级父域”逻辑） */
const ALLOW_SET: Set<string> = new Set<string>();
for (const d of BUILTIN_ALLOW_DOMAINS) {
  ALLOW_SET.add(d);
}
const MICROSOFT_FAMILY_SET: Set<string> = new Set<string>();
for (const d of MICROSOFT_FAMILY_DOMAINS) {
  MICROSOFT_FAMILY_SET.add(d);
}

const PREFS_NAME = 'onedm_lite_adblock';

/** 拦截统计（本次启动） */
interface AdBlockStats {
  blockedCount: number;
  blockedDomains: string[];
}

export class AdBlocker {
  private static instance: AdBlocker | null = null;
  private prefs: preferences.Preferences | null = null;
  /** 用户自定义拦截域名 */
  customBlockedDomains: string[] = [];
  private blockedCount: number = 0;
  private blockedDomains: Set<string> = new Set<string>();
  /** r197：uBlock 风格过滤引擎（原版 AdBlock 三引擎的等价实现：订阅+手动+临时走同一个引擎查） */
  private engine: FilterEngine = new FilterEngine();
  private engineBuilt: boolean = false;
  // r941 判定缓存：桌面页同址埋点反复请求，每次跑 20 万规则匹配堵主线程
  private decisionCache: Map<string, FilterMatch | null> = new Map<string, FilterMatch | null>();
  /** r942：慢 match 计数（>5ms 采样记日志，首条 + 每 50 条一条） */
  private slowMatchCount: number = 0;
  /** 引擎重建代次：分片构建/指纹/缓存加载的迟到结果按代次丢弃 */
  private buildVersion: number = 0;
  private filesDir: string = '';
  /** 已加载/已落盘编译缓存对应的规则指纹 */
  private cacheFingerprint: string = '';
  private pendingFingerprint: string = '';
  /** 编译缓存加载任务（只跑一次；大规则集重编前先等它，避免缓存未到先重编+落盘、缓存到了再解析一遍的双份重活） */
  private cacheLoadPromise: Promise<void> | null = null;
  /** 编译缓存空闲加载到点时在后台：挂起标记，回前台重新排程 */
  private cacheIdlePendingBackground: boolean = false;
  /** r868：全量规则未就绪时首次拦截留痕（不静默漏判，内置91条先行） */
  private notReadyLogged: boolean = false;
  /** save 串行尾：并发 save 依次落盘，不互相覆盖 */
  private saveTail: Promise<void> = Promise.resolve();
  /** 编译缓存格式版本（FilterEngineSnapshot 行格式变更时递增） */
  private static readonly CACHE_VERSION: number = 2;
  /** r943 登录放行日志去重（每 host 只记一条，防二维码轮询刷屏） */
  private static loginAllowLogged: Set<string> = new Set<string>();

  static getInstance(): AdBlocker {
    if (!AdBlocker.instance) {
      AdBlocker.instance = new AdBlocker();
    }
    return AdBlocker.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.filesDir = context.filesDir;
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('custom_blocked', '[]')) as string;
      const arr = JSON.parse(text) as string[];
      this.customBlockedDomains = Array.isArray(arr) ? arr : [];
    } catch (e) {
      this.customBlockedDomains = [];
    }
    this.rebuildEngine();
    // 编译缓存空闲加载：启动期不解析 24MB 缓存；大规则集 rebuild
    // 提前发生时由 ensureCacheLoad 立即启动并等待（见 rebuildEngine）。
    // Batch 优化第一轮：与 FilterSource 空闲加载（30 秒）错峰到
    // 20 秒——Batch 0 实测两者同刻触发叠加抢主线程出 severe 掉帧；
    // 到点用户正在滑动同样延后 5 秒重试（最多 12 次）。
    // r890：不再开机 20 秒空闲加载 24MB 编译缓存——停首页不用浏览器
    // 也白烧 CPU 发烫。改首次拦截（进浏览器/嗅探宿主请求）时按需
    // 加载，见 checkRequest；此前开机前 20 秒同样只有内置 91 条。
    logInfo(`AdBlocker 初始化完成，内置规则 ${BUILTIN_BLOCKED_DOMAINS.length} 条，自定义 ${this.customBlockedDomains.length} 条`);
  }

  /** 空闲加载编译缓存的定时臂：滑动中延后重试，语义同 FilterSourceStore.armIdleLoad */
  private armIdleCacheLoad(delayMs: number, deferCount: number): void {
    setTimeout(() => {
      if (this.cacheLoadPromise) {
        return;
      }
      if (!UiActivity.isForeground()) {
        this.cacheIdlePendingBackground = true;
        logInfo('[启动耗时] AdBlocker 编译缓存空闲加载在后台挂起，回前台再加载');
        return;
      }
      if (deferCount < 12 && UiActivity.isInteracting()) {
        logInfo(`[启动耗时] AdBlocker 编译缓存空闲加载避让滑动，延后5秒（第${deferCount + 1}次）`);
        this.armIdleCacheLoad(5000, deferCount + 1);
        return;
      }
      this.ensureCacheLoad().catch((e: Error) => {
        logWarn(`AdBlocker 编译缓存加载异常，走正常编译: ${e.message}`);
      });
    }, delayMs);
  }

  /**
   * r197：重建过滤引擎（幂等，随时可调）。
   * 规则来源（按原版三引擎的查表顺序合并进一个引擎，例外规则在引擎内优先）：
   * 内置域名 → ||域名^；用户自定义域名 → ||域名^；手动规则原文；已启用订阅源的规则原文。
   * hosts 拦截不进引擎（它是单独的域名集，由 checkRequest 另行查）。
   */
  rebuildEngine(): void {
    this.decisionCache.clear(); // r941
    const lines: string[] = [];
    for (const d of BUILTIN_BLOCKED_DOMAINS) {
      lines.push(`||${d}^`);
    }
    for (const d of this.customBlockedDomains) {
      const clean: string = d.toLowerCase().trim();
      if (clean.length > 0) {
        lines.push(`||${clean}^`);
      }
    }
    for (const r of FilterSourceStore.getInstance().getManualRules()) {
      lines.push(r);
    }
    const segments: string[][] = [lines];
    for (const arr of FilterSourceStore.getInstance().getEnabledRuleArrays()) {
      segments.push(arr);
    }
    let total: number = 0;
    for (const segment of segments) {
      total += segment.length;
    }
    const version: number = ++this.buildVersion;
    const startedAt: number = Date.now();
    const startBuild = (): void => {
      if (version !== this.buildVersion) {
        return;
      }
      this.buildEngineChunked(segments, version).then((engine: FilterEngine) => {
        if (version !== this.buildVersion) {
          return;
        }
        this.engine = engine;
        this.engineBuilt = true;
        // r942：引擎换入即清判定缓存——旧引擎（含内置先行期）的判定
        // 不得在全量引擎就绪后继续命中
        this.decisionCache.clear();
        if (total > 10000 && this.pendingFingerprint.length > 0) {
          this.cacheFingerprint = this.pendingFingerprint;
          this.writeEngineCache(engine, this.pendingFingerprint).catch((e: Error) => {
            logWarn(`AdBlocker 编译缓存落盘失败，下次启动重编: ${e.message}`);
          });
        }
        logInfo(`[r942] AdBlocker 引擎就绪(分片重建) rules=${engine.ruleCount}` +
          ` generic=${engine.genericCount()} genericNoGram=${engine.genericNoGramCount()}` +
          ` elapsedMs=${Date.now() - startedAt}`);
      }).catch((): void => {
        // 分片构建异常保留旧引擎，下次 rebuild 再试
      });
    };
    if (total > 10000) {
      // 大规则集先等编译缓存加载完、再算指纹比对：缓存未到就判未命中
      // 会整表重编+落盘，缓存随后又解析一遍（启动日志双份 3-4 秒重活）。
      this.ensureCacheLoad().then((): Promise<string> => {
        return this.fingerprintOf(segments, version);
      }).then((fp: string) => {
        if (version !== this.buildVersion || fp.length === 0) {
          return;
        }
        if (fp === this.cacheFingerprint && this.engineBuilt &&
          this.engine.ruleCount > 10000) {
          logInfo(`[启动耗时] AdBlocker 编译缓存命中，指纹吻合跳过重编 ` +
            `rules=${total} fp=${fp}`);
          return;
        }
        logInfo(`[启动耗时] AdBlocker 编译缓存未命中 cacheFp=${this.cacheFingerprint} ` +
          `srcFp=${fp} engineRules=${this.engine.ruleCount}，重编并刷新缓存`);
        this.pendingFingerprint = fp;
        startBuild();
      }).catch((): void => {
        startBuild();
      });
    } else {
      startBuild();
    }
  }

  /** 分片构建引擎：每片最多约 2ms 让出主线程，规则去重，代次过期即弃 */
  private async buildEngineChunked(segments: string[][],
    version: number): Promise<FilterEngine> {
    const engine: FilterEngine = new FilterEngine();
    const seen: Set<string> = new Set<string>();
    for (const segment of segments) {
      let i: number = 0;
      while (i < segment.length) {
        if (version !== this.buildVersion) {
          return engine;
        }
        const sliceStart: number = Date.now();
        const batch: string[] = [];
        while (i < segment.length && Date.now() - sliceStart < 6) {
          const line: string = segment[i];
          i++;
          if (!seen.has(line)) {
            seen.add(line);
            batch.push(line);
          }
        }
        if (batch.length > 0) {
          engine.addText(batch.join('\n'));
        }
        if (i < segment.length) {
          await yieldToFrame(); // r869 等下一帧再下一片，防 setTimeout(0) 饿死帧回调
        }
      }
    }
    return engine;
  }

  private cachePath(): string {
    return this.filesDir.length > 0 ? `${this.filesDir}/filter-engine-cache.txt` : '';
  }

  /** 规则集指纹（FNV-1a + 总行数），分片计算；代次过期返回 '' */
  private async fingerprintOf(segments: string[][], version: number): Promise<string> {
    let hash: number = 2166136261;
    let total: number = 0;
    for (const segment of segments) {
      let i: number = 0;
      while (i < segment.length) {
        if (version !== this.buildVersion) {
          return '';
        }
        const sliceStart: number = Date.now();
        while (i < segment.length && Date.now() - sliceStart < 6) {
          const line: string = segment[i];
          i++;
          total++;
          for (let k: number = 0; k < line.length; k++) {
            hash = Math.imul(hash ^ line.charCodeAt(k), 0x01000193);
          }
          hash = Math.imul(hash ^ 10, 0x01000193);
        }
        if (i < segment.length) {
          await yieldToFrame(); // r869 等下一帧再下一片，防 setTimeout(0) 饿死帧回调
        }
      }
    }
    return `${total}:${(hash >>> 0).toString(16)}`;
  }

  /** 编译缓存落盘：头行 JSON + 快照行，分批写 tmp 后校验大小再 rename */
  private async writeEngineCache(engine: FilterEngine, fp: string): Promise<void> {
    const path: string = this.cachePath();
    if (path.length === 0) {
      logWarn('AdBlocker 编译缓存落盘跳过：filesDir 未就绪');
      return;
    }
    const startedAt: number = Date.now();
    const rules: NetworkFilter[] = engine.allRules();
    logInfo(`[启动耗时] AdBlocker 编译缓存落盘开始 rules=${rules.length} fp=${fp}`);
    const tmpPath: string = `${path}.tmp`;
    const file: fs.File = await fs.open(tmpPath,
      fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
    let writtenBytes: number = 0;
    const writeBatch = async (text: string): Promise<void> => {
      const encoded: Uint8Array = new util.TextEncoder().encodeInto(text);
      let offset: number = 0;
      while (offset < encoded.length) {
        const buf: ArrayBuffer = encoded.buffer.slice(
          encoded.byteOffset + offset, encoded.byteOffset + encoded.length);
        const n: number = await fs.write(file.fd, buf);
        if (n <= 0) {
          throw new Error(`缓存短写 已写 ${writtenBytes} 字节`);
        }
        offset += n;
        writtenBytes += n;
      }
    };
    try {
      await writeBatch(`{"v":${AdBlocker.CACHE_VERSION},"fp":"${fp}",` +
        `"ruleCount":${rules.length}}\n`);
      let i: number = 0;
      while (i < rules.length) {
        const sliceStart: number = Date.now();
        const batch: string[] = [];
        while (i < rules.length && Date.now() - sliceStart < 4) {
          batch.push(FilterEngineSnapshot.lineOf(rules[i]));
          i++;
        }
        await writeBatch(batch.join('\n') + (i < rules.length ? '\n' : ''));
        if (i < rules.length) {
          await yieldToFrame(); // r869 等下一帧再下一片，防 setTimeout(0) 饿死帧回调
        }
      }
    } finally {
      await fs.close(file);
    }
    const st: fs.Stat = await fs.stat(tmpPath);
    if (st.size !== writtenBytes) {
      await fs.unlink(tmpPath);
      throw new Error(`缓存落盘大小不符 stat=${st.size} written=${writtenBytes}`);
    }
    await fs.rename(tmpPath, path);
    logInfo(`[启动耗时] AdBlocker 编译缓存已落盘 rules=${rules.length} ` +
      `bytes=${writtenBytes} fp=${fp} elapsedMs=${Date.now() - startedAt}`);
  }

  /** 回前台恢复后台挂起的编译缓存空闲加载（与 FilterSource 错峰：本缓存延后 1 秒） */
  resumeIdleCacheLoad(): void {
    if (!this.cacheIdlePendingBackground || this.cacheLoadPromise) {
      return;
    }
    this.cacheIdlePendingBackground = false;
    logInfo('[启动耗时] AdBlocker 回前台，编译缓存空闲加载重新排程1秒');
    this.armIdleCacheLoad(1000, 0);
  }

  /** 启动（或复用）编译缓存加载；filesDir 未就绪时不缓存任务、直接返回。 */
  private ensureCacheLoad(): Promise<void> {
    this.cacheIdlePendingBackground = false;
    if (this.cacheLoadPromise) {
      return this.cacheLoadPromise;
    }
    if (this.filesDir.length === 0) {
      return Promise.resolve();
    }
    this.cacheLoadPromise = this.loadEngineCache();
    return this.cacheLoadPromise;
  }

  /** 加载编译缓存：流式解码+增量拆行+边读边分片解析（r865，不再全行驻留），校验头/指纹/完整性，引擎已重编则不覆盖 */
  private async loadEngineCache(): Promise<void> {
    const path: string = this.cachePath();
    if (path.length === 0) {
      logWarn('AdBlocker 编译缓存未加载：filesDir 未就绪');
      return;
    }
    const startedAt: number = Date.now();
    const versionAtStart: number = this.buildVersion;
    const engine: FilterEngine = new FilterEngine();
    let headerSeen: boolean = false;
    let fp: string = '';
    let expectCount: number = 0;
    let headerBad: boolean = false;
    // 一批规则行分片解析入引擎，每片后让出一帧
    const parseBatch = async (batchLines: string[]): Promise<void> => {
      let i: number = 0;
      while (i < batchLines.length) {
        const sliceStart: number = Date.now();
        const batch: NetworkFilter[] = [];
        while (i < batchLines.length && Date.now() - sliceStart < 6) {
          const f: NetworkFilter | null = FilterEngineSnapshot.parseLine(batchLines[i]);
          i++;
          if (f) {
            batch.push(f);
          }
        }
        if (batch.length > 0) {
          engine.addRules(batch);
        }
        if (i < batchLines.length) {
          await new Promise<void>((resolve: () => void) => {
            setTimeout(resolve, 0);
          });
        }
      }
    };
    try {
      const st: fs.Stat = await fs.stat(path);
      if (!st.isFile() || st.size <= 0 || st.size > 64 * 1024 * 1024) {
        logWarn(`AdBlocker 编译缓存未命中：文件尺寸异常 size=${st.size}`);
        return;
      }
      const file: fs.File = await fs.open(path, fs.OpenMode.READ_ONLY);
      try {
        const decoder: util.TextDecoder = new util.TextDecoder();
        let pending: string = '';
        let read: number = 0;
        while (read < st.size && !headerBad) {
          const chunkSize: number = Math.min(64 * 1024, st.size - read) // r868 小片读，单片解码+拆行不超一帧;
          const chunk: ArrayBuffer = new ArrayBuffer(chunkSize);
          const n: number = await fs.read(file.fd, chunk, { offset: read });
          if (n <= 0) {
            throw new Error(`缓存短读 已读 ${read}/${st.size}`);
          }
          read += n;
          pending += decoder.decodeToString(new Uint8Array(chunk, 0, n),
            { stream: read < st.size });
          const parts: string[] = pending.split('\n');
          pending = parts.pop() ?? '';
          if (!headerSeen) {
            if (parts.length === 0) {
              continue;
            }
            const headLine: string = parts.shift() ?? '';
            try {
              const header: Record<string, Object> =
                JSON.parse(headLine) as Record<string, Object>;
              const fpObj: Object = header['fp'];
              const cntObj: Object = header['ruleCount'];
              if (header['v'] !== AdBlocker.CACHE_VERSION ||
                typeof fpObj !== 'string' || typeof cntObj !== 'number' ||
                (cntObj as number) < 1) {
                headerBad = true;
              } else {
                fp = fpObj as string;
                expectCount = cntObj as number;
                headerSeen = true;
              }
            } catch (e) {
              headerBad = true;
            }
            if (headerBad) {
              break;
            }
          }
          if (parts.length > 0) {
            await parseBatch(parts);
          }
          if (read < st.size) {
            await new Promise<void>((resolve: () => void) => {
              setTimeout(resolve, 0); // r868
            });
          }
        }
        if (!headerBad && headerSeen && pending.length > 0) {
          await parseBatch([pending]);
        }
      } finally {
        await fs.close(file);
      }
      logInfo(`[启动耗时] AdBlocker 编译缓存文件已读 bytes=${st.size}`);
    } catch (e) {
      logInfo(`[启动耗时] AdBlocker 编译缓存未命中：无缓存文件或读失败 ` +
        `(${(e as Error).message})，走正常编译后落盘`);
      return;
    }
    if (headerBad || !headerSeen) {
      logWarn('AdBlocker 编译缓存未命中：文件头缺失或版本不符，弃用重编');
      return;
    }
    if (engine.ruleCount <= 10000 ||
      (expectCount > 0 && engine.ruleCount !== expectCount)) {
      logWarn(`AdBlocker 编译缓存不完整 expect=${expectCount} ` +
        `got=${engine.ruleCount}，弃用重编`);
      return;
    }
    if (this.buildVersion !== versionAtStart && this.engine.ruleCount > 10000) {
      logInfo('[启动耗时] AdBlocker 编译缓存已加载但引擎已重编，不覆盖');
      return;
    }
    this.engine = engine;
    this.engineBuilt = true;
    this.cacheFingerprint = fp;
    // r942：同分片重建路，换入清判定缓存
    this.decisionCache.clear();
    logInfo(`[r942] AdBlocker 引擎就绪(编译缓存) rules=${engine.ruleCount}` +
      ` generic=${engine.genericCount()} genericNoGram=${engine.genericNoGramCount()}` +
      ` elapsedMs=${Date.now() - startedAt} fp=${fp}`);
  }

  private ensureEngine(): void {
    if (!this.engineBuilt) {
      this.rebuildEngine();
    }
  }

  async save(): Promise<void> {
    this.rebuildEngine();
    this.saveTail = this.saveTail.then(async (): Promise<void> => {
      if (!this.prefs) {
        return;
      }
      await this.prefs.put('custom_blocked', JSON.stringify(this.customBlockedDomains));
      await this.prefs.flush();
    }).catch((): void => {
    });
    await this.saveTail;
  }

  /**
   * host 是否命中规则集：依次查 example.com、com 这类父域，
   * 命中任意一级就算命中（等价于原来的 endsWith 判断，但只查几次）。
   */
  private static matchesSet(host: string, set: Set<string>): boolean {
    let rest: string = host;
    while (rest.length > 0) {
      if (set.has(rest)) {
        return true;
      }
      const dot: number = rest.indexOf('.');
      if (dot < 0) {
        return false;
      }
      rest = rest.substring(dot + 1);
    }
    return false;
  }

  /** host 是否属微软家族（OneDrive/SharePoint/登录域，含子域） */
  static isMicrosoftFamilyHost(host: string): boolean {
    const h: string = (host ?? '').toLowerCase();
    return h.length > 0 && AdBlocker.matchesSet(h, MICROSOFT_FAMILY_SET);
  }

  /**
   * r197：按原版逻辑判定一个请求（导航或子资源）的处置。
   * 豁免（原版没有“同站豁免”——引擎的规则精度足够，删掉了；同站广告域也该拦）：
   * 总开关关 / 当前页在白名单 / 媒体流 / Cloudflare 验证流量 / 基础资源 CDN 白名单。
   * 然后查 hosts，再查过滤引擎（例外规则优先，$redirect 返回 redirect）。
   * 返回 null = 不拦（放行）。
   */
  checkRequest(requestUrl: string, pageUrl: string, resourceType: ResourceType): FilterMatch | null {
    // r890：首次真正拦截才按需加载全量规则（编译缓存+规则源），
    // 两边都有在途/已载守卫，重复调用零成本
    if (!this.cacheLoadPromise) {
      this.ensureCacheLoad().catch(() => {});
      if (!FilterSourceStore.getInstance().isLoaded()) {
        FilterSourceStore.getInstance().ensureLoaded('first-intercept').catch(() => {});
      }
    }
    const settings: SettingsStore = SettingsStore.getInstance();
    // r372 开关普查：本站设置的“广告拦截”三态此前无人消费（这里只看全局开关
    // 与白名单，本站设了关也照拦、全局关着本站设开也不拦）。接上：本站显式关
    // → 本站不拦；本站显式开 → 全局关着也拦；跟随全局（null）→ 看全局开关。
    // 白名单是用户显式的放行名单，仍优先于本站开。
    let siteAdblock: boolean | null = null;
    if (pageUrl.length > 0) {
      try {
        const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(pageUrl);
        siteAdblock = site ? site.adblock : null;
      } catch (e) {
        // 忽略，按跟随全局走
      }
    }
    if (siteAdblock === false) {
      return null;
    }
    if (siteAdblock === null && !settings.adblockEnabled) {
      return null;
    }
    if (pageUrl.length > 0 && settings.isWhitelisted(pageUrl)) {
      return null;
    }
    const host: string = AdBlocker.hostOf(requestUrl);
    if (host.length === 0) {
      return null;
    }
    // 媒体流永远不拦：规则源里偶尔把视频域名当广告域（拦掉就是播放器黑屏、下载 0 字节），
    // 而广告本来也很少是 .m3u8/.ts 这种分片地址。
    if (/\.(m3u8|mp4|ts|m4s|mp3|m4a|aac|webm|flv|mov)(\?|#|$)/i.test(requestUrl)) {
      return null;
    }
    // Cloudflare 的人机验证流量永远不拦：拦了验证脚本/挑战页，站点就永远停在“Just a moment…”，
    // 页面进不去（用户订阅的规则源里常把 challenges.cloudflare.com 当追踪域名拦掉）。
    const lowerUrl: string = requestUrl.toLowerCase();
    if (lowerUrl.includes('/cdn-cgi/') || host === 'challenges.cloudflare.com' ||
      host === 'cloudflare.com' || host.endsWith('.cloudflare.com')) {
      return null;
    }
    // 基础资源 CDN 白名单：拦了会把门户/搜索站的 css/js 一起打掉，整页白板
    if (AdBlocker.matchesSet(host, ALLOW_SET)) {
      return null;
    }
    // r943 登录/验证码放行：请求落到登录/验证码域，或当前页本身就是
    // 登录页（passport），一律不拦——二维码生成/轮询、验证码图片与
    // 极验脚本被订阅规则误杀时登录直接失败。放在 hosts/引擎判定与
    // 判定缓存之前，旧缓存里的拦截判定也不会再命中。
    if (AdBlocker.matchesSet(host, LOGIN_ALLOW_SET) ||
      AdBlocker.matchesSet(AdBlocker.hostOf(pageUrl), LOGIN_ALLOW_SET)) {
      if (!AdBlocker.loginAllowLogged.has(host)) {
        AdBlocker.loginAllowLogged.add(host);
        logInfo(`[r944] 登录请求放行 host=${host} url=${requestUrl.substring(0, 120)}`);
      }
      return null;
    }
    // hosts 拦截（单独的域名集，不进引擎）；订阅源未载入时顺手触发加载
    // r942：已 loaded 直接短路，不再每请求调 ensureLoaded 分配 Promise
    if (!FilterSourceStore.getInstance().isLoaded()) {
      FilterSourceStore.getInstance().ensureLoaded('intercept').catch((): void => {
      });
    }
    if (FilterSourceStore.getInstance().isHostBlocked(host)) {
      this.recordBlocked(host);
      return { action: 'block', redirect: '' };
    }
    // 过滤引擎（内置+自定义+手动+订阅规则，例外优先）
    this.ensureEngine();
    if (this.engine.ruleCount <= 10000) {
      // r868 P0：全量未就绪不静默——立即触发规则源+编译缓存加载，内置规则先行拦截
      if (!this.notReadyLogged) {
        this.notReadyLogged = true;
        logWarn(`[启动耗时] AdBlocker 全量规则未就绪（现 ${this.engine.ruleCount} 条），内置先行并立即加载全量`);
      }
      this.ensureCacheLoad().catch((): void => {});
    }
    // r942：缓存键归一化为 type|pageHost|host+path（去 query/fragment、
    // 路径小写截 256）——埋点每请求换签名参数，旧键含完整 URL 永远
    // 不命中、缓存形同虚设。代价：只靠 query 区分的规则同 path 共用
    // 判定，审计已接受（规则绝大多数按 host/path 命中）。
    const pathStart: number = lowerUrl.indexOf('/', lowerUrl.indexOf('://') + 3);
    let normPath: string = pathStart >= 0 ? lowerUrl.substring(pathStart) : '/';
    const qAt: number = normPath.indexOf('?');
    if (qAt >= 0) {
      normPath = normPath.substring(0, qAt);
    }
    const hashAt: number = normPath.indexOf('#');
    if (hashAt >= 0) {
      normPath = normPath.substring(0, hashAt);
    }
    if (normPath.length > 256) {
      normPath = normPath.substring(0, 256);
    }
    const cacheKey: string = resourceType + '|' + AdBlocker.hostOf(pageUrl) +
      '|' + host + normPath;
    let m: FilterMatch | null | undefined = this.decisionCache.get(cacheKey);
    if (m === undefined) {
      const matchStart: number = Date.now();
      m = this.engine.match(requestUrl, pageUrl, resourceType);
      const matchMs: number = Date.now() - matchStart;
      if (matchMs > 5) {
        this.slowMatchCount++;
        if (this.slowMatchCount === 1 || this.slowMatchCount % 50 === 0) {
          logWarn(`[r942] match慢 ${matchMs}ms host=${host} type=${resourceType}` +
            ` candidates=${this.engine.lastMatchCandidates}` +
            ` rules=${this.engine.ruleCount} generic=${this.engine.genericCount()}` +
            ` slowTotal=${this.slowMatchCount}`);
        }
      }
      if (this.decisionCache.size >= 1024) { this.decisionCache.clear(); }
      this.decisionCache.set(cacheKey, m);
    }
    if (m) {
      if (m.action === 'block' || m.action === 'redirect') {
        this.recordBlocked(host);
      }
      return m;
    }
    return null;
  }

  /** 某请求地址是否应被拦截（导航门调用；子资源走 checkRequest 拿 redirect 细节） */
  shouldBlock(requestUrl: string, pageUrl: string): boolean {
    const m: FilterMatch | null = this.checkRequest(requestUrl, pageUrl, 'document');
    return m !== null && m.action !== 'allow';
  }

  /** $redirect 规则的替换响应（原版 assets/adblocker/ 的同名资源） */
  static redirectResponse(name: string): WebResourceResponse | null {
    const res: [ArrayBuffer, string] | null = RedirectResources.resolve(name);
    if (!res) {
      return null;
    }
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseData(res[0]);
    response.setResponseCode(200);
    response.setResponseMimeType(res[1]);
    response.setResponseEncoding('utf-8');
    return response;
  }

  /** 构造一个空响应（拦截时返回，广告资源加载不到） */
  static emptyResponse(): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseData(new ArrayBuffer(0));
    response.setResponseCode(200);
    response.setResponseMimeType('text/plain');
    response.setResponseEncoding('utf-8');
    return response;
  }

  /** 弹窗拦截注入脚本（封掉 window.open，只允许用户手势触发的打开） */
  static get popupBlockScript(): string {
    return `(function () {
  if (window.__onedmPopupBlocked) return;
  window.__onedmPopupBlocked = true;
  var origOpen = window.open;
  function regDomain(h) {
    var parts = (h || '').toLowerCase().split('.');
    if (parts.length <= 2) return h.toLowerCase();
    return parts.slice(-2).join('.');
  }
  // r743：微软家族（OneDrive/SharePoint/登录域）跨域 window.open 放行，
  // 否则登录/播放弹窗被封死；来源与目标都必须在家族内，防借道跳广告站。
  var MS_FAMILY = ['1drv.ms', 'onedrive.com', 'onedrive.live.com', '1drv.com',
    'sharepoint.com', 'sharepointonline.com', 'login.live.com', 'account.live.com',
    'login.microsoftonline.com', 'login.microsoft.com'];
  function msFamily(h) {
    h = (h || '').toLowerCase();
    for (var i = 0; i < MS_FAMILY.length; i++) {
      if (h === MS_FAMILY[i] || h.endsWith('.' + MS_FAMILY[i])) return true;
    }
    return false;
  }
  window.open = function (url) {
    try {
      // 只放行明确由用户点击触发、且同站的打开；跨站弹窗（点播放跳广告站）一律拦掉。
      // 以前只认手势不认域，点播放本身就是一次点击，广告借着手势放行了。
      var e = window.event;
      if (e && (e.type === 'click' || e.type === 'touchend') && url) {
        var a = document.createElement('a');
        a.href = String(url);
        if (regDomain(a.hostname) === regDomain(location.hostname) ||
          (msFamily(location.hostname) && msFamily(a.hostname))) {
          return origOpen.apply(this, arguments);
        }
      }
    } catch (err) {}
    return null;
  };
})();`;
  }

  getStats(): AdBlockStats {
    return {
      blockedCount: this.blockedCount,
      blockedDomains: Array.from(this.blockedDomains).slice(0, 20)
    };
  }

  private recordBlocked(host: string): void {
    this.blockedCount++;
    this.blockedDomains.add(host);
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
}
