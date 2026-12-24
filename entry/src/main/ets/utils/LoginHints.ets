/**
 * r951：登录提示统一文案（用户要求：哪些地方需要登录、怎么登录，
 * 日志和报错里写清楚）。每条都写明：哪个平台、没登录有什么影响、
 * 去哪里登录、怎么登录、登录后怎么办。日志统一前缀 [登录提示]，
 * 用户在日志页一眼能找到。
 */
import { logWarn } from './Logger';

export const LOGIN_HINT_TWITTER: string =
  '推特/X 未登录：敏感/受限推文看不到也解析不了。' +
  '登录方法：到浏览页签打开 x.com，点登录用你的 X 账号登录，' +
  '再回来重新解析这条链接';
export const LOGIN_HINT_TWITTER_EXPIRED: string =
  '推特/X 登录已失效：敏感/受限推文解析不了。' +
  '登录方法：到浏览页签打开 x.com 重新登录你的 X 账号，再回来重新解析';
export const LOGIN_HINT_BILIBILI_HD: string =
  'B站未登录：最高只能拿到 720P 档，1080P/4K/大会员画质拿不到。' +
  '登录方法：到浏览页签打开 bilibili.com，点右上角登录（扫码或账号密码），' +
  '登录后再回来重新解析即可出高清档';
export const LOGIN_HINT_BILIBILI_NEED: string =
  'B站需要登录后才能解析这个视频。' +
  '登录方法：到浏览页签打开 bilibili.com 登录你的 B站账号，再回来重新解析';
export const LOGIN_HINT_YUANBAO: string =
  '微信视频号的视频/背景音乐需要腾讯元宝登录态，没登录只能出图片。' +
  '登录方法：到浏览页签打开 yuanbao.tencent.com，用微信扫码登录元宝，' +
  '登录后随便发一条消息（这样才会下发登录凭证），再回来重新解析';
export const LOGIN_HINT_BAIDU: string =
  '百度网盘未登录：分享能列目录，但取下载直链必须登录。' +
  '登录方法：到浏览页签打开 pan.baidu.com 登录你的百度账号，再回来重新解析/下载';
export const LOGIN_HINT_QUARK: string =
  '夸克网盘解析失败，可能是链接失效或需要登录。' +
  '登录方法：到浏览页签打开 pan.quark.cn 登录你的夸克账号，再回来重新解析';
export const LOGIN_HINT_YOUTUBE_AGE: string =
  'YouTube 年龄限制视频需要登录且账号满 18 岁。' +
  '登录方法：到浏览页签打开 youtube.com 登录已满 18 岁的 Google 账号，再回来重新解析';
export const LOGIN_HINT_PIKPAK: string =
  'PikPak 非视频文件需要登录转存后才能下载。' +
  '登录方法：到浏览页签打开 pikpak.com 登录你的 PikPak 账号并转存该文件，再回来下载';
export const LOGIN_HINT_GENERIC: string =
  '这个站点可能需要登录后才能下载。' +
  '登录方法：到浏览页签打开该站点登录你的账号，再回来重新解析/下载';

/** 日志里写一行明确的登录提示（统一前缀，方便用户在日志页找） */
export function logLoginHint(hint: string): void {
  logWarn(`[登录提示] ${hint}`);
}
