/**
 * 分享解析会话（r751pre 自 HomeTab.parseShareInput 抽出，HomeTab 与
 * BrowserLite 共用一份分流口径）。
 *
 * 四个平台各有两段式：纯 HTTP 拿不到数据的平台先在本文件里跟跳 /
 * 首试，再交给 UI 层注册进来的隐藏 Web 提取函数（弹窗出现时登记，
 * 见 ShareParseDialog 的 register*WebExtractor）；提取函数未注册
 * （弹窗不可用）时按平台原文案抛错，不静默失败。其余输入（抠不到
 * 链接、未知平台）统一落 ShareParser.parse 抛原有提示。
 *
 * - 抖音：短链跟跳成最终分享地址后走 Web 提取（页面自己跑签名请求）。
 * - 小红书：HTTP 首试命中即收工，未命中跟跳落点走 Web 渲染提取。
 * - 推特：syndication 先行；只对 tombstone / not-found / network
 *   三类 miss 并发竞速 fxtwitter + GraphQL；network 竞速未命中直接
 *   抛原文案（不进重的 Web 轨），墓碑 / 404 才落 Web 渲染兜底。
 * - YouTube：HTTP 轨优先，失败转 Web 登录态兜底；年龄门直接抛
 *   引导文案（SABR 录制只能拿残缺片段，不给半截文件）。
 * - r930（用户改定，推翻 r928 顺序）：抖音 / 小红书 / 推特 / B站
 *   解析服务器 /parse-any 优先（ServerParseFallback，复用 r927
 *   服务器设置）；r947 改为服务器与本地并行竞速（见下）。
 * - r936：B站本地解析落地（BilibiliShare，移植服务器
 *   parseBilibili + 浏览器 cookie 登录态），服务器失败走本地
 *   兜底，推翻 r929「本地无解析抛专用文案」。
 * - r933：斗鱼/虎牙直播同口径服务器优先、本地兜底（本地
 *   DouyuLive/HuyaLive 组装同抖音直播候选），不再进嗅探。
 * - r947（用户改定）：上述六平台服务器与本地并行竞速，谁先返回
 *   有候选的结果用谁，迟到结果丢弃（本地隐藏 Web 随弹窗关闭
 *   settle 静默收尾，不残留不重复建任务）；两边都失败抛本地原始
 *   错误；服务器未配置只走本地。视频号竞速在 WeixinChannelsShare。
 * - r948（用户改定）：三台服务器（Cloudflare/Wispbyte/HelioHost）
 *   + 本地多路竞速，平台分工见 ServerParseFallback.endpointsFor
 *   （B站直连 wisp+helio 不经 Cloudflare 转发）；用户改了服务器
 *   地址只用其填的那台，清空只走本地。
 *
 * 日志里的分享地址一律过 redactUrlForLog（分享链常带签名参数）。
 */
import { ShareParser, ShareParseResult, ShareCaptionTrack, DouyinShareTarget, TwHttpOutcome, TwGqlOutcome } from './ShareParser';
import { ServerParseFallback, ParseServerEndpoint } from './ServerParseFallback';
import { DouyinLive } from './DouyinLive';
import { GenericSiteParser } from './GenericSiteParser';
import { SniffRuleManager } from './SniffRuleManager';
import { logInfo, redactUrlForLog } from '../utils/Logger';
import { hostnameOf } from '../utils/UrlUtils';

/** 隐藏 Web 提取函数签名：给落点地址，返回组装好的解析结果 */
export type ShareWebExtractor = (url: string, quality?: number, estSize?: number,
  traceId?: string) => Promise<ShareParseResult>;

/** r925：抖音观测 traceId 计数器（进程内递增，与时间戳拼唯一串） */
let douyinTraceSeq: number = 0;

/** r785 P2：YouTube 录制宿主注册表——HomeTab 根层常驻宿主登记其
 * extractor，BrowserLite 等其它入口优先用宿主（弹窗关闭不中断录制），
 * 宿主未登记时各入口回退弹窗本地 extractor（旧路径保留） */
let hostYtExtractor: ShareWebExtractor | null = null;

export function registerHostYtExtractor(fn: ShareWebExtractor): void {
  hostYtExtractor = fn;
}

export function getHostYtExtractor(): ShareWebExtractor | null {
  return hostYtExtractor;
}

/** 宿主卸载注销（身份核对，旧实例不清新登记） */
export function unregisterHostYtExtractor(fn: ShareWebExtractor | null): void {
  if (fn !== null && hostYtExtractor === fn) {
    hostYtExtractor = null;
  }
}

/** r947 竞速单路结果：成功带 result，失败带 error（空候选两者皆空） */
class RaceOutcome {
  source: string = '';
  result: ShareParseResult | null = null;
  error: Error | null = null;
  costMs: number = 0;
}

export class ShareParseSession {
  /** 抖音 Web 提取（解析弹窗注册） */
  webExtractor: ShareWebExtractor | null = null;
  /** 小红书 Web 提取（解析弹窗注册） */
  xhsExtractor: ShareWebExtractor | null = null;
  /** 推特 Web 提取（解析弹窗注册） */
  twExtractor: ShareWebExtractor | null = null;
  /** YouTube Web 登录态提取（解析弹窗注册） */
  ytExtractor: ShareWebExtractor | null = null;
  /** r930：最近一次抖音解析的 traceId（服务器优先与本地兜底共用一条） */
  private lastDouyinTraceId: string = '';

  /**
   * 解析入口（r947 用户改定并行竞速）：抖音 / 小红书 / 推特 / B站 /
   * 斗鱼 / 虎牙服务器与本地同时启动，谁先返回有候选的结果用谁，
   * 迟到丢弃；两边都失败抛本地原始错误；服务器未配置只走本地。
   * 其余平台（YouTube 等）直接本地分流，行为不变。视频号不在本
   * 会话分流内，其竞速在 WeixinChannelsShare.resolve。
   */
  async parse(text: string): Promise<ShareParseResult> {
    let url: string = ShareParser.extractShareUrl(text);
    const platform: string = url.length > 0 ? ShareParser.detectPlatform(url) : '';
    // r952：抖音 modal_id 形态先归一成 /video/<id>，服务器与本地
    // 竞速同口径（服务器只认路径形态，此前这类链接被当网页嗅探）
    if (platform === 'douyin') {
      const normalized: string = ShareParser.normalizeDouyinUrl(url);
      if (normalized !== url) {
        logInfo('[r952] douyin url normalized form=modal_id');
        url = normalized;
        text = normalized;
      }
    }
    if (platform !== 'douyin' && platform !== 'xhs' && platform !== 'twitter' &&
      platform !== 'bilibili' && platform !== 'douyu' && platform !== 'huya') {
      // r955：网页解析规则云端下发——未知站点先走声明式规则本地执行；
      // 无规则命中时当场刷新云端规则（10 分钟节流）再试，云端刚适配
      // 的新站不用更新软件、不用等 6 小时检查。规则失败落原通用流程。
      if (url.length > 0) {
        let ruled: ShareParseResult | null =
          await GenericSiteParser.tryParse(url);
        if (ruled === null && !GenericSiteParser.hasRule(url)) {
          await SniffRuleManager.getInstance().refreshForParse();
          ruled = await GenericSiteParser.tryParse(url);
        }
        if (ruled !== null) {
          return ruled;
        }
      }
      return await this.parseLocal(text);
    }
    // r930：抖音 trace 在服务器尝试前就生成，服务器命中与本地兜底
    // 共用同一条 trace 串日志（stage 区分走了哪条）
    let douyinTraceId: string = '';
    if (platform === 'douyin') {
      douyinTraceSeq++;
      douyinTraceId = `dy-${Date.now().toString(36)}-${douyinTraceSeq}`;
      this.lastDouyinTraceId = douyinTraceId;
      logInfo(`[r925] douyin trace=${douyinTraceId} stage=server-first ` +
        `inputHost=${hostnameOf(url)}`);
    }
    // r948：竞速车道 = 平台分工的服务器列表 + 本地；服务器未配置
    // （清空地址/令牌）列表为空，只走本地（口径不变）
    const endpoints: ParseServerEndpoint[] =
      ServerParseFallback.endpointsFor(platform);
    if (endpoints.length === 0) {
      if (platform === 'douyin') {
        logInfo(`[r925] douyin trace=${douyinTraceId} stage=local-only`);
      }
      const localOnly: ShareParseResult =
        await this.parseLocal(text, douyinTraceId);
      if (localOnly.candidates.length > 0) {
        return localOnly;
      }
      throw new Error(`${ShareParseSession.displayName(platform)}解析失败：没有可下载的媒体`);
    }
    // r947/r948：多路并行竞速，谁先返回有候选的结果用谁；迟到
    // 各路结果丢弃（只落日志），全失败抛本地原始错误。本地隐藏
    // Web 若已启动，弹窗随胜出结果关闭时 aboutToDisappear 会
    // settle 静默收尾，不残留弹窗、不重复建任务；用户取消弹窗
    // 仍由调用方代次作废迟到胜出结果。
    const raceStart: number = Date.now();
    const traceTag: string = platform === 'douyin' ?
      ` trace=${douyinTraceId}` : '';
    const laneNames: string[] = [];
    for (const ep of endpoints) {
      laneNames.push(ep.name);
    }
    laneNames.push('local');
    logInfo(`[r948] race platform=${platform}${traceTag} ` +
      `stage=race-start lanes=${laneNames.join('+')}`);
    const laneTotal: number = endpoints.length + 1;
    // r958：B站字幕服务器抓取与竞速并行启动，胜出后合并（不等满）
    const captionsPromise: Promise<ShareCaptionTrack[]> = platform === 'bilibili' ?
      ServerParseFallback.fetchCaptions(url, platform) :
      Promise.resolve([] as ShareCaptionTrack[]);
    const winner: ShareParseResult = await new Promise<ShareParseResult>(
      (resolve: (v: ShareParseResult) => void,
        reject: (e: Error) => void) => {
        let settled: boolean = false;
        let doneCount: number = 0;
        let localError: Error | null = null;
        // r952 质量门控：图文/实况类结果图片多、视频明显少于图片
        // 时疑似残缺（实证抖音 CF video=1 image=18 先赢，helio/wisp
        // video=10 image=18 更全），先扣住最多 900ms 等其余车道，
        // 期间来更全的（候选总数多、其次视频多）就换它；普通视频
        // 结果不扣、照旧先到先赢，不给正常解析加延迟。
        let held: RaceOutcome | null = null;
        let heldScore: number = -1;
        const scoreOf = (result: ShareParseResult): number => {
          let video: number = 0;
          for (const c of result.candidates) {
            if (c.kind === 'video') { video++; }
          }
          return result.candidates.length * 100 + video;
        };
        const suspicious = (result: ShareParseResult): boolean => {
          let video: number = 0;
          let image: number = 0;
          for (const c of result.candidates) {
            if (c.kind === 'video') { video++; }
            else if (c.kind === 'image') { image++; }
          }
          return image >= 2 && video < image;
        };
        const settleWin = (outcome: RaceOutcome): void => {
          settled = true;
          const result: ShareParseResult =
            outcome.result as ShareParseResult;
          if (platform === 'douyin') {
            result.traceId = douyinTraceId;
          }
          logInfo(`[r948] race platform=${platform}${traceTag} ` +
            `stage=race-win-${outcome.source} ` +
            `candidates=${result.candidates.length} ` +
            `costMs=${Date.now() - raceStart}`);
          resolve(result);
        };
        const onOutcome = (outcome: RaceOutcome): void => {
          const ok: boolean = outcome.result !== null &&
            outcome.result.candidates.length > 0;
          if (settled) {
            logInfo(`[r948] race platform=${platform}${traceTag} ` +
              `stage=race-late-discard source=${outcome.source} ` +
              `ok=${ok} costMs=${outcome.costMs}`);
            return;
          }
          doneCount++;
          if (ok) {
            const result: ShareParseResult =
              outcome.result as ShareParseResult;
            if (held !== null) {
              const score: number = scoreOf(result);
              if (score > heldScore) {
                logInfo(`[r952] race platform=${platform}${traceTag} ` +
                  `stage=race-quality-upgrade source=${outcome.source} ` +
                  `candidates=${result.candidates.length} ` +
                  `costMs=${outcome.costMs}`);
                held = outcome;
                heldScore = score;
              }
              if (doneCount >= laneTotal) {
                settleWin(held as RaceOutcome);
              }
              return;
            }
            if (suspicious(result) && doneCount < laneTotal) {
              held = outcome;
              heldScore = scoreOf(result);
              // r955：多图少视频（图>=5 且视频<=1，分享页剥实况形态）
              // 扣 3.5 秒——实证更全车道 1.5-5 秒才到，900ms 扣不住；
              // 其余疑似残缺仍扣 900ms。全部车道先结束则立即交付。
              let vN: number = 0;
              let iN: number = 0;
              for (const c of result.candidates) {
                if (c.kind === 'video') { vN++; }
                else if (c.kind === 'image') { iN++; }
              }
              const holdMs: number = (iN >= 5 && vN <= 1) ? 3500 : 900;
              logInfo(`[r952] race platform=${platform}${traceTag} ` +
                `stage=race-quality-hold source=${outcome.source} ` +
                `candidates=${result.candidates.length} holdMs=${holdMs} ` +
                `costMs=${outcome.costMs}`);
              setTimeout((): void => {
                if (!settled && held !== null) {
                  settleWin(held as RaceOutcome);
                }
              }, holdMs);
              return;
            }
            settleWin(outcome);
            return;
          }
          if (outcome.source === 'local' && outcome.error !== null) {
            localError = outcome.error;
          }
          if (doneCount >= laneTotal) {
            if (held !== null) {
              settleWin(held as RaceOutcome);
              return;
            }
            settled = true;
            logInfo(`[r948] race platform=${platform}${traceTag} ` +
              `stage=race-all-failed costMs=${Date.now() - raceStart}`);
            reject(localError !== null ? localError :
              new Error(`${ShareParseSession.displayName(platform)}解析失败：没有可下载的媒体`));
          }
        };
        const runServer = async (ep: ParseServerEndpoint):
          Promise<RaceOutcome> => {
          const outcome: RaceOutcome = new RaceOutcome();
          outcome.source = `server-${ep.name}`;
          try {
            outcome.result =
              await ServerParseFallback.tryResolve(url, platform, ep);
          } catch (e) {
            outcome.error = e as Error;
          }
          outcome.costMs = Date.now() - raceStart;
          return outcome;
        };
        const runLocal = async (): Promise<RaceOutcome> => {
          const outcome: RaceOutcome = new RaceOutcome();
          outcome.source = 'local';
          try {
            outcome.result = await this.parseLocal(text, douyinTraceId);
          } catch (e) {
            outcome.error = e as Error;
          }
          outcome.costMs = Date.now() - raceStart;
          return outcome;
        };
        for (const ep of endpoints) {
          const lane: ParseServerEndpoint = ep;
          runServer(lane).then(onOutcome, (): void => {
            const outcome: RaceOutcome = new RaceOutcome();
            outcome.source = `server-${lane.name}`;
            outcome.costMs = Date.now() - raceStart;
            onOutcome(outcome);
          });
        }
        runLocal().then(onOutcome, (): void => {
          const outcome: RaceOutcome = new RaceOutcome();
          outcome.source = 'local';
          outcome.costMs = Date.now() - raceStart;
          onOutcome(outcome);
        });
      });
    if (platform === 'bilibili' && winner.captions.length === 0) {
      let capTimer: number = -1;
      const capTimeout: Promise<ShareCaptionTrack[]> =
        new Promise<ShareCaptionTrack[]>((resolve: (v: ShareCaptionTrack[]) => void) => {
          capTimer = setTimeout(() => resolve([]), 3500);
        });
      const tracks: ShareCaptionTrack[] =
        await Promise.race([captionsPromise, capTimeout]);
      if (capTimer !== -1) {
        clearTimeout(capTimer);
      }
      if (tracks.length > 0) {
        winner.captions = tracks;
      }
    }
    return winner;
  }

  /** 平台中文名（竞速失败文案与旧口径一致） */
  private static displayName(platform: string): string {
    return platform === 'douyin' ? '抖音' :
      (platform === 'xhs' ? '小红书' :
        (platform === 'douyu' ? '斗鱼' :
          (platform === 'huya' ? '虎牙' :
            (platform === 'bilibili' ? 'B站' : '推特'))));
  }

  /** 本地解析分流（口径见文件头）；presetTraceId 为抖音服务器优先
   * 阶段已生成的 trace，本地兜底续用同一条，不另起新 trace */
  private async parseLocal(text: string, presetTraceId: string = ''): Promise<ShareParseResult> {
    const url: string = ShareParser.extractShareUrl(text);
    if (url.length > 0 && ShareParser.detectPlatform(url) === 'douyin') {
      // r925：观测 traceId 串解析→候选→入队→下载，纯日志零行为变更；
      // 只记落点 host/路径形态与作品 id，不打完整 URL/Cookie。
      // r930：服务器优先阶段已生成 trace 时续用，否则（直达本地）新生成
      if (presetTraceId.length === 0) {
        douyinTraceSeq++;
      }
      const traceId: string = presetTraceId.length > 0 ? presetTraceId :
        `dy-${Date.now().toString(36)}-${douyinTraceSeq}`;
      this.lastDouyinTraceId = traceId;
      const t0: number = Date.now();
      logInfo(`[r925] douyin trace=${traceId} stage=parse-start inputHost=${hostnameOf(url)}`);
      let target: DouyinShareTarget;
      try {
        target = await ShareParser.douyinShareTarget(url);
      } catch (e) {
        logInfo(`[r925] douyin trace=${traceId} stage=resolve-failed costMs=${Date.now() - t0} ` +
          `msg=${(e as Error).message.substring(0, 80)}`);
        throw e as Error;
      }
      logInfo(`ShareParseWeb resolve input=${redactUrlForLog(url)} ` +
        `final=${redactUrlForLog(target.finalUrl)} ` +
        `id=${target.itemId.length > 0 ? target.itemId : '-'}`);
      logInfo(`[r925] douyin trace=${traceId} stage=resolved finalHost=${hostnameOf(target.finalUrl)} ` +
        `verify=${target.finalUrl.indexOf('verify') >= 0 ? 1 : 0} ` +
        `id=${target.itemId.length > 0 ? target.itemId : '-'} costMs=${Date.now() - t0}`);
      // r931：直播链接（输入直达 live/reflow，或短链跟跳落 reflow）
      // 本地调 reflow/info 出四档录制候选，不进隐藏 Web 轮询
      // （此前直播页在 Web 轨白等 25 秒超时）；已结束明确抛文案。
      const liveRoomId: string = DouyinLive.roomIdOf(target.finalUrl).length > 0 ?
        DouyinLive.roomIdOf(target.finalUrl) : DouyinLive.roomIdOf(url);
      if (liveRoomId.length > 0) {
        try {
          // r950：live.douyin.com 短数字是 web_rid，先换真实 room_id
          const realRoomId: string = await DouyinLive.resolveRoomId(
            target.finalUrl.indexOf('live.douyin.com') >= 0 ? target.finalUrl : url,
            liveRoomId);
          const liveResult: ShareParseResult =
            await ShareParser.douyinLiveResult(realRoomId);
          liveResult.traceId = traceId;
          logInfo(`[r925] douyin trace=${traceId} stage=live-local ` +
            `candidates=${liveResult.candidates.length} costMs=${Date.now() - t0}`);
          return liveResult;
        } catch (e) {
          logInfo(`[r925] douyin trace=${traceId} stage=live-local-failed ` +
            `costMs=${Date.now() - t0} msg=${(e as Error).message.substring(0, 80)}`);
          throw e as Error;
        }
      }
      const extractor: ShareWebExtractor | null = this.webExtractor;
      if (extractor === null) {
        logInfo(`[r925] douyin trace=${traceId} stage=parse-failed reason=no-extractor`);
        throw new Error('抖音解析失败：页面解析不可用');
      }
      try {
        const result: ShareParseResult = await extractor(target.finalUrl, undefined, undefined, traceId);
        result.traceId = traceId;
        let nV: number = 0; let nI: number = 0; let nA: number = 0; let nLive: number = 0;
        for (const c of result.candidates) {
          if (c.kind === 'video') { nV++; } else if (c.kind === 'image') { nI++; } else if (c.kind === 'audio') { nA++; }
          if (c.liveVideoUrl.length > 0) { nLive++; }
        }
        logInfo(`[r925] douyin trace=${traceId} stage=candidates video=${nV} image=${nI} audio=${nA} ` +
          `live=${nLive} costMs=${Date.now() - t0}`);
        return result;
      } catch (e) {
        logInfo(`[r925] douyin trace=${traceId} stage=parse-failed costMs=${Date.now() - t0} ` +
          `msg=${(e as Error).message.substring(0, 80)}`);
        throw e as Error;
      }
    }
    if (url.length > 0 && ShareParser.detectPlatform(url) === 'xhs') {
      // 两段式：HTTP 首试命中即收工；未命中跟跳落点后走 Web 渲染提取
      const httpResult: ShareParseResult | null = await ShareParser.xhsHttpResult(url);
      if (httpResult !== null) {
        return httpResult;
      }
      const xhsFinal: string = await ShareParser.xhsShareTarget(url);
      logInfo(`ShareParseWeb xhs resolve input=${redactUrlForLog(url)} ` +
        `final=${redactUrlForLog(xhsFinal)}`);
      const xhsExtractor: ShareWebExtractor | null = this.xhsExtractor;
      if (xhsExtractor === null) {
        throw new Error('小红书解析失败：页面解析不可用');
      }
      return await xhsExtractor(xhsFinal);
    }
    if (url.length > 0 && ShareParser.detectPlatform(url) === 'twitter') {
      // syndication 命中即收工；墓碑 / 404 / 网络抖动才进竞速与兜底
      const outcome: TwHttpOutcome = await ShareParser.twitterSyndication(url);
      if (outcome.result !== null) {
        return outcome.result;
      }
      // syndication 现恒 403（2026-12-19 实证）：除确定性 no-id/no-media 外都进竞速兜底
      if (outcome.miss !== 'no-id' && outcome.miss !== 'no-media') {
        // fxtwitter 与 GraphQL 两路并发赛跑（fx 优先）；terminalMessage
        // 是终局错误（TweetUnavailable 定性），直接抛、不进 Web 轨
        const race: TwGqlOutcome = await ShareParser.twitterFallbackRace(url);
        if (race.result !== null) {
          return race.result;
        }
        if (race.terminalMessage.length > 0) {
          throw new Error(race.terminalMessage);
        }
        // 网络抖动且竞速也没命中：不再走重的 Web 渲染兜底（网络问题
        // 下大概率同样失败且要等页面超时），直接抛 syndication 原文案
        if (outcome.miss === 'network') {
          throw new Error(outcome.errorMessage);
        }
        // 墓碑 / 404 / syndication 403 继续落 Web 渲染兜底（带登录态能播的那类）
        const twExtractor: ShareWebExtractor | null = this.twExtractor;
        if (twExtractor === null) {
          throw new Error(outcome.errorMessage);
        }
        const pageUrl: string = ShareParser.twitterPageUrl(url);
        logInfo(`ShareParse tw web fallback reason=${outcome.miss} ` +
          `url=${redactUrlForLog(pageUrl)}`);
        return await twExtractor(pageUrl);
      }
      throw new Error(outcome.errorMessage);
    }
    if (url.length > 0 && ShareParser.detectPlatform(url) === 'bilibili') {
      // r936：B站本地解析兜底（服务器优先失败/未配置才到这里；
      // bilibiliResult 内打 [r936] bilibili local candidates/login 日志，
      // 失败抛本地原始文案：大会员/付费/地区/试看/直播/番剧如实报错）
      return await ShareParser.bilibiliResult(url);
    }
    // YouTube：HTTP 客户端轨优先，失败转 Web 登录态兜底（借浏览器里
    // 已登录账号的 cookie 读播放页数据）；正常视频 HTTP 命中即返回。
    // r756：探活全失败的兜底候选（MWEB 带 n 直链下载全 403）不再冒充
    // 成功——已登录时转 Web 轨 SABR 边播边录（页面同 profile 能播），
    // Web 失败退回 HTTP 兜底候选交用户决断；未登录不启动 Web 录制。
    if (url.length > 0 && ShareParser.detectPlatform(url) === 'youtube') {
      const ytExtractor: ShareWebExtractor | null = this.ytExtractor;
      const watchUrl: string = ShareParser.youtubeWatchUrl(url);
      let httpResult: ShareParseResult | null = null;
      try {
        httpResult = await ShareParser.parse(text);
      } catch (e) {
        const httpMsg: string = (e as Error).message;
        // r756：已登录仍被年龄门挡（账号未过验证口径）转 Web 录制试一次，
        // 页面能播就能录；Web 失败保留原年龄引导。未登录引导不转 Web。
        if (httpMsg.indexOf('当前登录账号未通过年龄验证') >= 0 && ytExtractor !== null) {
          // r759：录制前先弹分辨率选择，选了再建录制任务，不直接开录
          logInfo(`ShareParse youtube 已登录年龄门弹录制选档 url=${redactUrlForLog(watchUrl)}`);
          return ShareParser.youtubeRecordFallbackResult(watchUrl);
        }
        if (httpMsg.indexOf('请先在 App 浏览器登录') >= 0) {
          throw e as Error;
        }
        if (httpMsg.indexOf('年龄认证') >= 0 || httpMsg.indexOf('年龄验证') >= 0) {
          throw new Error('该视频受年龄验证限制，当前无法下载。请先在浏览页签登录' +
            '已通过年龄验证的 YouTube 账号后重试。');
        }
        // r756：通用异常转 Web 也以已登录为门槛，未登录不进 SABR 长录制
        if (ytExtractor === null || !ShareParser.youtubeLoginPresent()) {
          throw e as Error;
        }
        logInfo(`ShareParse youtube HTTP失败弹录制选档 msg=${httpMsg} ` +
          `url=${redactUrlForLog(watchUrl)}`);
        return ShareParser.youtubeRecordFallbackResult(watchUrl);
      }
      const result: ShareParseResult = httpResult as ShareParseResult;
      if (!result.youtubeProbeFailed || !result.youtubeLogin || ytExtractor === null) {
        return result;
      }
      // r759：探活全失败已登录先弹分辨率选择（1080/720/480/360 标预估大小），
      // 用户选档后派发层建录制任务开录，不再直接开录
      if (result.youtubeRecordTiers.length > 0) {
        for (const c of result.youtubeRecordTiers) { c.recordWatchUrl = watchUrl; }
        result.candidates = result.youtubeRecordTiers;
        const labels: string[] = [];
        for (const c of result.candidates) { labels.push(`${c.label}/${c.sizeBytes}`); }
        logInfo(`ShareParse youtube 探活全失败已登录弹录制选档 tiers=[${labels.join(',')}] ` +
          `url=${redactUrlForLog(watchUrl)}`);
        return result;
      }
      // r759：tiers 为空也弹选档兜底，绝不直接开录
      logInfo(`ShareParse youtube 探活全失败已登录弹录制选档兜底 url=${redactUrlForLog(watchUrl)}`);
      return ShareParser.youtubeRecordFallbackResult(watchUrl);
    }
    return await ShareParser.parse(text);
  }
}
