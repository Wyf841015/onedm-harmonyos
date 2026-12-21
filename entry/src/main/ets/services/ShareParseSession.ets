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
 *
 * 日志里的分享地址一律过 redactUrlForLog（分享链常带签名参数）。
 */
import { ShareParser, ShareParseResult, DouyinShareTarget, TwHttpOutcome, TwGqlOutcome } from './ShareParser';
import { logInfo, redactUrlForLog } from '../utils/Logger';

/** 隐藏 Web 提取函数签名：给落点地址，返回组装好的解析结果 */
export type ShareWebExtractor = (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>;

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

export class ShareParseSession {
  /** 抖音 Web 提取（解析弹窗注册） */
  webExtractor: ShareWebExtractor | null = null;
  /** 小红书 Web 提取（解析弹窗注册） */
  xhsExtractor: ShareWebExtractor | null = null;
  /** 推特 Web 提取（解析弹窗注册） */
  twExtractor: ShareWebExtractor | null = null;
  /** YouTube Web 登录态提取（解析弹窗注册） */
  ytExtractor: ShareWebExtractor | null = null;

  /** 解析一段分享文案 / 链接，按平台分流（口径见文件头） */
  async parse(text: string): Promise<ShareParseResult> {
    const url: string = ShareParser.extractShareUrl(text);
    if (url.length > 0 && ShareParser.detectPlatform(url) === 'douyin') {
      const target: DouyinShareTarget = await ShareParser.douyinShareTarget(url);
      logInfo(`ShareParseWeb resolve input=${redactUrlForLog(url)} ` +
        `final=${redactUrlForLog(target.finalUrl)} ` +
        `id=${target.itemId.length > 0 ? target.itemId : '-'}`);
      const extractor: ShareWebExtractor | null = this.webExtractor;
      if (extractor === null) {
        throw new Error('抖音解析失败：页面解析不可用');
      }
      return await extractor(target.finalUrl);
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
