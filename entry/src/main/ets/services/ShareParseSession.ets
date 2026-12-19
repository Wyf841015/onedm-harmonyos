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
export type ShareWebExtractor = (url: string) => Promise<ShareParseResult>;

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
    // 已登录账号的 cookie 读播放页数据）；正常视频 HTTP 命中即返回
    if (url.length > 0 && ShareParser.detectPlatform(url) === 'youtube') {
      try {
        return await ShareParser.parse(text);
      } catch (e) {
        const httpMsg: string = (e as Error).message;
        // 年龄门放弃 SABR Web 录制：受 attestation 保护只能录残缺
        // 片段，给半截文件不诚实，直接抛清晰的年龄验证限制提示
        if (httpMsg.indexOf('年龄认证') >= 0 || httpMsg.indexOf('年龄验证') >= 0) {
          throw new Error('该视频受年龄验证限制，当前无法下载。请先在浏览页签登录' +
            '已通过年龄验证的 YouTube 账号后重试。');
        }
        const ytExtractor: ShareWebExtractor | null = this.ytExtractor;
        if (ytExtractor === null) {
          throw e as Error;
        }
        const watchUrl: string = ShareParser.youtubeWatchUrl(url);
        logInfo(`ShareParse youtube HTTP失败转Web登录态兜底 msg=${httpMsg} ` +
          `url=${redactUrlForLog(watchUrl)}`);
        try {
          return await ytExtractor(watchUrl);
        } catch (webErr) {
          // Web 轨也失败：年龄门 / 登录墙给 Web 的引导文案，其余保留 HTTP 原错误
          const webMsg: string = (webErr as Error).message;
          if (webMsg.length > 0 &&
            (webMsg.indexOf('登录') >= 0 || webMsg.indexOf('年龄') >= 0)) {
            throw webErr as Error;
          }
          throw e as Error;
        }
      }
    }
    return await ShareParser.parse(text);
  }
}
