/**
 * 抖音 / 小红书 / YouTube / 推特 分享链接解析（r312 新增，原创实现）。
 *
 * 用户从三个平台复制分享链接（或整段分享文案）粘贴进来，抠出视频 / 图片直链，
 * 再交给下载引擎按普通 URL 任务下载。平台的页面结构与接口随时可能变，
 * 解析失败统一抛带平台前缀的中文错误，由 UI 弹 toast。
 * r313：抖音改版——iesdouyin 分享页已改成纯前端渲染的空壳，_ROUTER_DATA 里
 * 只有页面上下文、没有作品数据；官方接口又被 Argus 安全插件拦（要 JS 现算的
 * 安全参数），纯 HTTP 解析走不通。抖音改为两段式：本文件只负责把短链跟跳成
 * 最终分享地址（douyinShareTarget），真正的提取由 UI 层开一个隐藏 Web 把页面
 * 跑起来、再从 DOM 里读 video / img 地址（douyinVideoResultFromWeb 等负责
 * 把读回的数据组装成候选）。小红书 / YouTube 仍走 HTTP，未动。
 * r318：Web 提取组装两处补强（细节在 TaskDialogs 文件头）——视频地址里的
 * aweme/v1/playwm/ 换成 aweme/v1/play/ 取无水印版；DouyinWebData 新增
 * imagesAll（DOM 全量图集，懒加载未真加载的图也从 data-src 等属性里收）。
 * r496：抖音新版分享页再改版——SSR 源码不再内嵌作品数据，详情由页面 JS
 * 加载后调带签名的接口获取，无签名 HTTP 直调全灭（iteminfo 回空、web
 * detail 被 Argus 拦）。修法：跟跳失败不再抛错判死（原样把链接交给隐藏
 * Web，页面在 Web 里自己跟跳并跑完签名请求）；DouyinWebData 新增
 * pageText（页面可见文本前 200 字），供 UI 层认页面自渲染的错误提示。
 * r497：小红书识别补 xhslink.cn 短链域名（此前只有 xhslink.com，用户的
 * 小红书分享文走 .cn 被判「暂不支持」）；extractShareUrl 扫描遇中文字符
 * 即停，避免链接后紧贴中文文案时把字吞进链接。
 * r498：小红书解析本体修复——短链落点已变成 rednote.com 的前端渲染页，
 * 纯 HTTP 抠 __INITIAL_STATE__ 拿不到笔记数据（真机实证报「未找到笔记
 * 数据」）。改与抖音同构的两段式：HTTP 路线保留为首试（xhsHttpResult，
 * 命中落 hit=http-state 日志），未命中由 HomeTab 把落点页（xhsShareTarget
 * 跟跳）交给隐藏 Web 渲染后从 DOM 提取（XhsWebData / parseXhsWebData /
 * xhsVideoResultFromWeb / xhsImageResultFromWeb）；detectPlatform 一并认
 * rednote.com 为小红书落点。抖音 / YouTube 分支未动。
 * r499：实况（live photo）笔记出混合候选——r498 的 Web 轨视频一命中就
 * 收尾，实况笔记的静图组被压掉（真机：厦门实况日落 kept=15 却只给一个
 * 视频）。组装侧新增 xhsMixedResultFromWeb（视频 1 个 + 静图全量，与
 * HTTP 路线 parseXiaohongshu 的视频+图片同结果口径一致）；XhsWebData
 * 新增 poster（video 元素的封面地址），供 UI 层在只剩一张图时判它到底
 * 是视频封面还是真照片（xhsIsRealPhoto）。收尾判定在 TaskDialogs。
 * r500：Web 轨图片提取收紧到笔记本体——r499 真机厦门实况笔记本体只有
 * 3 张照片却出了 11 张图，多出来的是评论区图（路径带 /comment/ 段）等
 * 杂图，现行过滤只看域名 / 尺寸 / 外链包裹，拦不住。xhsKeptImages 加
 * 路径围栏（实现见 xhsFilterImages）：硬剔 /comment/，再只留路径段带
 * notes_ / note_ 前缀的本体图（样本：本体 notes_pre_post / notes_uhdr）；
 * 白名单落空时退回「预选减评论图」防整页打死。本函数只被 Web 轨调用，
 * HTTP 首试的结构化数据不经这里、不套围栏。另：XhsWebData 新增
 * videos / dormantVideoUrls / perfVideos / hasNextControl / slideTotal，
 * 供 UI 层把多实况笔记的整组视频收齐；xhsMixedResultFromWeb 泛化为
 * 视频数组 + 静图组装（多视频按序编号，单视频口径不变）。
 * r501：XhsWebData 新增 stateVideoUrls / stateHitName——轮询脚本的内存
 * 探针在渲染后页面全局状态对象（__INITIAL_STATE__ 等）里扫到的视频地
 * 址与命中的对象名（动机与定性见 TaskDialogs 文件头 r501 注）。本文件
 * 只负责解析回填，收集合并在 TaskDialogs 的 collectXhsVideos。
 * r503：YouTube 年龄门报错口径——匿名解析遇年龄门（playabilityStatus
 * 结构化判定，见 isYoutubeAgeGate）不再报泛化的「YouTube 解析失败」，
 * 改抛专用提示「该视频需要年龄认证，无法解析」；非年龄门失败与成功
 * 路径逐字不变。账号登录 / 会话重试不复活（r494 定案）。
 * r504：新增推特（X）分享解析——走官方 syndication 免登录通道
 * （cdn.syndication.twimg.com 的 tweet-result，token 由推文 id 按公开
 * 算法派生；本机 curl 实测可达、token 算法与响应结构均坐实）：视频取
 * mediaDetails 里 video_info 的 MP4 变体按码率降序出候选、最高档
 * 标 ★，GIF（animated_gif）本质是无声 MP4 同口径；图片取
 * media_url_https 的 orig 原图；多媒体混合组装与小红书同口径（视频
 * 在前）。失败按 404（不存在、已删或不可见）、tombstone、限流、
 * 无媒体、结构变更分开报错，落 tw hit 或 miss 日志。识别按域名精确
 * 认 x.com 与 twitter.com 系（含子域）。
 * r506：推特加 Web 渲染兜底——syndication 对墓碑（TweetTombstone）与
 * 404 一律不发数据（已删 / 上锁 / 敏感内容同待遇，服务端不细分），但
 * 这类推文在带用户登录态的浏览器里能正常播放（真机实证）。parseTwitter
 * 拆成 twitterSyndication（返回 TwHttpOutcome：结果或 miss 原因键，不
 * 再直接抛错）+ 薄包装（口径与文案逐字不变）；HomeTab 只对 tombstone /
 * not-found 两类 miss 转 TaskDialogs 的推特 Web 轨渲染提取（TwWebData /
 * parseTwWebData / twitterWebResult 组装，含脚本扫描到的 twimg 地址），
 * 其余 miss 仍按原 syndication 文案收尾。
 * r508：推特链路中间加 GraphQL 会话路线（twitterGraphql）——syndication
 * 对敏感推文在接口层回墓碑（X 内部 reason 是 NsfwLoggedOut：未登录不给
 * 看），但带登录会话调官方 GraphQL（TweetResultByRestId）能拿到完整
 * 媒体（yt-dlp 源码实证，本版 features / fieldToggles / Bearer 照其现行
 * _build_graphql_query 与 _AUTH 原样）。会话取自浏览器现成的 X 登录
 * cookie（WebCookieManager 读 x.com 的 auth_token 与 ct0，只在内存拼
 * 请求头，严禁落日志 / 落库，日志只记 session=present|absent）。链路
 * 顺序：syndication →（tombstone / not-found）GraphQL →（再失败）Web
 * 渲染兜底；TweetUnavailable 是终局（按 reason 分文案：NsfwLoggedOut=
 * 会话失效、Protected=受保护未关注、其它原样带 reason），TweetTombstone
 * 与接口错误不报错、继续落 Web 兜底。分流在 HomeTab；parseTwitter 薄
 * 包装与公开推文 syndication 直出逐字不变。
 * r510：链路再插一段 fxtwitter 第三方通道（twitterFxtwitter，位置在
 * syndication 之后、GraphQL 之前）——与 + 老路 TwitterResolver 同一
 * 端点（api.fxtwitter.com），用户手机网络实证可通、不带任何用户凭证、
 * 免登录就能拿敏感推文的完整媒体，正好补墓碑类。取数后把响应映射成
 * twitterResultFromData 的入参形状复用组装（全部 MP4 变体、图片原图、
 * 混合视频在前，口径与 syndication 路一致），命中落 tw fx hit、miss
 * 落 tw fx miss 定性后继续 GraphQL。触发口径与 GraphQL 相同（只认
 * tombstone / not-found）。TwitterResolver 本身未动。
 * r511：推特组装给视频候选打组标记（ShareCandidate.twGroup / twTop：
 * 同一媒体的变体同组、组内降序、组首即最高档）；r512 起组标记改供结果
 * 弹窗的推特分组呈现与「全部下载」选档用（默认只显最高档、可展开选
 * 其它档，见 ShareResultDialog / HomeTab.shareDownloadAllIndices）；
 * 其余平台候选不填这两字段、弹窗流程不变。本文件组装口径未动。
 * 注意：本文件块注释里不要出现星号紧跟斜杠的字符组合，会提前闭合注释把文件解析搞崩。
 */
import http from '@ohos.net.http';
import webview from '@ohos.web.webview';
import { logInfo, logWarn, redactLogText, redactUrlForLog } from '../utils/Logger';
import { LOGIN_HINT_TWITTER, LOGIN_HINT_TWITTER_EXPIRED, LOGIN_HINT_YOUTUBE_AGE, logLoginHint } from '../utils/LoginHints';
import { hostMatchesAny, hostnameOf, isSensitiveHeaderName } from '../utils/UrlUtils';
import { ShareResolverRegistry, ShareResolver } from './ShareResolverRegistry';
import { HashUtil } from './HashUtil';
import { DouyinLive, DouyinLiveInfo } from './DouyinLive';
import { DouyuLive, DouyuLiveInfo } from './DouyuLive';
import { HuyaLive, HuyaLiveInfo } from './HuyaLive';
import { BilibiliShare, BilibiliInfo } from './BilibiliShare';

/** 一个可下载的媒体候选（视频或图片） */
export class ShareCandidate {
  /** 'video' | 'image' */
  kind: string = 'video';
  url: string = '';
  /** 展示用标签：视频 / 图片 1 / 图片 2 … */
  label: string = '';
  /** 建议文件名（引擎建任务时还会再过一遍 sanitizeFileName） */
  fileName: string = '';
  /** 展示名：抖音 / 小红书 / YouTube */
  platform: string = '';
  /** 下载时要带的 Referer（平台 CDN 防盗链） */
  referer: string = '';
  /** r607：下载时要带的 Cookie（YouTube 年龄门 Web 登录态轨抓到的直链绑定登录会话，必须带上） */
  cookies: string = '';
  /** r621：下载时要带的额外请求头 JSON（抖音候选带桌面 UA 防 CDN 403，其余平台恒空） */
  headers: string = '';
  /** r398：实况照片的视频地址（仅抖音图文 cleanapi 命中时填，其余平台/流程恒空） */
  liveVideoUrl: string = '';
  /** r598：YouTube 分离流的音频地址（videoOnly 时填；引擎下完视频后再拉音频合并，其余平台恒空） */
  audioUrl: string = '';
  /** r399pre2：实况照片展开出的静图行与视频行都为 true（结果弹窗分组用），其余候选恒 false */
  isLive: boolean = false;
  /** r511：推特视频候选的媒体组序号（同一视频的多个码率变体同组、组内按码率 / 分辨率降序排列；仅推特两处组装填，其余平台恒 -1） */
  twGroup: number = -1;
  /** r511：是否为本组最高档（组内第一个；单变体组也为 true——★ 标签只在多变体时才打印，选最高档不能只认标签）。推特解析直下最高画质靠 twGroup / twTop 选档 */
  twTop: boolean = false;
  /** 文件大小（字节，0=未知，弹窗打开后直链探测补）；推特变体按码率×时长估算 */
  sizeBytes: number = 0;
  /** true=sizeBytes 是估算值，展示带「约」 */
  sizeEstimated: boolean = false;
  /** r753：sizeBytes 里包含的分离音频轨大小（YouTube adaptive 弹窗标总大小，
   * 建任务时视频文件大小 = sizeBytes - audioSizeBytes；其余平台恒 0） */
  audioSizeBytes: number = 0;
  /** r759：SABR 录制档位高度（1080/720/480/360）；>0 表示录制候选，选后建录制任务不走直链下载 */
  recordQuality: number = 0;
  /** r759：录制候选的 watch 页地址（recordQuality>0 时填） */
  recordWatchUrl: string = '';
  /** r773：候选缩略图（视频封面/图片预览），空则 UI 用配对图片或官方图标占位 */
  thumbnailUrl: string = '';
  /** r931：直播流候选（抖音直播四档 FLV，同一路流不同画质）——
   * 无总大小不探大小、弹窗默认只选最高档且档间互斥、派发后走
   * LiveRecorder 录制。注意与 isLive（实况照片）语义完全不同。 */
  liveStream: boolean = false;
}

/** r340：YouTube 字幕轨道（来自 player 响应的 captions 段；抖音/小红书不用） */
export class ShareCaptionTrack {
  languageCode: string = '';
  /** 展示名（name.simpleText，没有时拼 name.runs，再没有退回语言代码） */
  displayName: string = '';
  /** true = 自动生成字幕（kind === 'asr'） */
  isAsr: boolean = false;
  /** timedtext 地址（自带 fmt=srv3，下字幕时要换成 fmt=json3） */
  baseUrl: string = '';
}

/** 一次解析的完整结果 */
export class ShareParseResult {
  /** r925：抖音观测 traceId（会话层生成，串解析→候选→入队→下载；其余平台恒空，纯日志零行为） */
  traceId: string = '';
  platform: string = '';
  title: string = '';
  referer: string = '';
  candidates: ShareCandidate[] = [];
  /** r340：字幕轨道（仅 YouTube 解析填充，其余平台恒空） */
  captions: ShareCaptionTrack[] = [];
  /** r756：YouTube 全部客户端直链探活失败、退回兜底候选（下载大概率 403，
   * 会话层据此转 Web 登录态录制；探活通过/manifest/其余平台恒 false） */
  youtubeProbeFailed: boolean = false;
  /** r756：解析时浏览器是否已登录 YouTube（会话层转 Web 录制的门槛） */
  youtubeLogin: boolean = false;
  /** r759：探活全失败已登录时供选档的录制候选（1080/720/480/360 标预估大小） */
  youtubeRecordTiers: ShareCandidate[] = [];
}

/** 一次 HTTP 请求的落地结果（手动跟重定向后用；finalUrl 是跟跳后真正落到的地址） */
class HttpTextResult {
  code: number = 0;
  body: string = '';
  finalUrl: string = '';
}

/** r504：推特一个视频媒体的 MP4 变体（地址 + 码率） */
class TwMp4Variant {
  url: string = '';
  bitrate: number = 0;
}

/**
 * r506：syndication 一枪的结果——result 非空即成功；失败时 miss 是原因
 * 键（no-id / network / not-found / rate-limit / http-<code> / bad-data /
 * tombstone / structure / no-media），errorMessage 是给用户的文案（与
 * r504 parseTwitter 抛出的 Error 文案逐字一致，包装层原样抛）。
 * HomeTab 据 miss 决定要不要转 Web 渲染兜底（只认 tombstone / not-found）。
 */
export class TwHttpOutcome {
  result: ShareParseResult | null = null;
  miss: string = '';
  errorMessage: string = '';
}

/**
 * r508：GraphQL 会话路线一枪的结果——result 非空即命中收工；
 * terminalMessage 非空是终局错误（TweetUnavailable 按 reason 定性，
 * HomeTab 直接抛、不再进 Web 轨）；两者都空表示继续落 Web 兜底
 * （miss 记原因键：no-id / session-absent / tombstone / network /
 * http-<code> / bad-data / gql-errors / structure / no-media）。
 */
export class TwGqlOutcome {
  result: ShareParseResult | null = null;
  terminalMessage: string = '';
  miss: string = '';
}

/**
 * r510：fxtwitter 第三方通道一枪的结果——result 非空即命中收工；
 * miss 记原因键（no-user / network / http-<code> / bad-data /
 * no-media），HomeTab 据此继续落 GraphQL 会话路线。此通道不带任何
 * 用户凭证（纯第三方公开接口），没有终局文案概念。
 */
class TwFxOutcome {
  result: ShareParseResult | null = null;
  miss: string = '';
}

/** r508：TweetResultByRestId 的 queryId（X 轮换接口版本时改这里；值取自 yt-dlp 现行 _GRAPHQL_ENDPOINT） */
const TW_GQL_QUERY_ID: string = '2ICDjqPd81tulZcYrtpTuQ';
/** r508：X 网页端公开 Bearer（yt-dlp _AUTH 同款常量，网页前端公开值、非用户凭证） */
const TW_GQL_BEARER: string =
  'AAAAAAAAAAAAAAAAAAAAANRILgAAAAAAnNwIzUejRCOuH5E6I8xnZz4puTs%3D1Zv7ttfk8LF81IUq16cHjhLTvJu4FA33AGWWjCpTnA';

/** r506：隐藏 Web 轮询脚本读回的一张图（pbs.twimg.com/media 地址 + natural 尺寸，没真加载时尺寸为 0） */
export class TwWebImage {
  url: string = '';
  width: number = 0;
  height: number = 0;
  /** 组装原图时定的扩展名（从源地址的 format 参数或路径后缀来，默认 jpg） */
  ext: string = 'jpg';
}

/** r506：隐藏 Web 轮询脚本读回的一个 video 元素（地址可能为空或 blob，poster 是封面地址） */
class TwWebVideo {
  url: string = '';
  poster: string = '';
}

/** r506：隐藏 Web 在推文页里读回的一帧 DOM 数据（轮询脚本的返回） */
export class TwWebData {
  /** 第一个 video 元素的 currentSrc / src（可能为空，或 blob: 开头的中转地址） */
  video: string = '';
  /** 页面里有没有 video 元素 */
  hasVideo: boolean = false;
  /** 全部 video 元素（地址 + poster） */
  videos: TwWebVideo[] = [];
  /** document.title（X 的标题形如「用户名 on X: "正文" / X」） */
  title: string = '';
  /** og:description（一般就是推文正文，标题组装优先用它） */
  desc: string = '';
  /** DOM 里的 pbs.twimg.com/media 图（脚本侧已按 /media/ 路径预筛） */
  images: TwWebImage[] = [];
  /** 性能条目里第一个 video.twimg.com 的视频地址（mp4 / m3u8，video 只给 blob 时的旁路） */
  perf: string = '';
  /** 性能条目里全部 video.twimg.com 的视频地址（perf 仍是第一个） */
  perfVideos: string[] = [];
  /** 页面 <script> 文本里扫到的 video.twimg.com 视频地址（推文数据内嵌在页面的 JSON 里，变体 MP4 主要靠它） */
  stateVideoUrls: string[] = [];
  /** r642：内联状态里 video_info/animated_gif 等视频结构提示数（>0 说明推文带视频，单图多半是封面/占位） */
  videoHint: number = 0;
  /** r642：内联状态里扫到的 pbs 媒体图数（隐藏多图深探，地址已并入 images） */
  stateImageCount: number = 0;
  /** 敏感内容拦截层在场、且有可点的「显示 / 查看」钮（ArkTS 侧据此发一次点击脚本） */
  revealGate: boolean = false;
  /** r507：探到的敏感确认钮文案（探不到为空）——reveal 探针每轮落日志定性用 */
  revealBtn: string = '';
  /** 页面状态定性：'' 无异常 / 'sensitive' 敏感拦截层 / 'login' 登录墙（r507 起 gate 在场禁止成功收尾，见 TaskDialogs pollTwWeb） */
  gate: string = '';
  /** r507：页面登录态探针：'in' 已登录 / 'out' 未登录 / '' 判不出——定性隐藏 Web 与浏览器是否同会话 */
  auth: string = '';
  /** 当前文档 HTML 长度，没读到时为 -1 */
  htmlLen: number = -1;
  /** 页面可见文本前 200 字，认页面自渲染的错误提示用 */
  pageText: string = '';
}

/** r506：Web 轨收集到的一条 MP4（地址 + 分辨率面积 + 媒体分组键，同组是同一视频的不同清晰度变体） */
class TwWebMp4 {
  url: string = '';
  area: number = 0;
  group: string = '';
}

/** r313：抖音短链跟跳的结果——最终分享地址 + 能抠出来时的作品 id */
export class DouyinShareTarget {
  finalUrl: string = '';
  itemId: string = '';
}

/** r313：隐藏 Web 在抖音分享页里读回的一帧 DOM 数据（轮询脚本的返回） */
export class DouyinWebData {
  /** video 元素的 currentSrc / src（可能为空，或 blob: 开头的中转地址） */
  video: string = '';
  /** 页面里有没有 video 元素（有元素但还没给地址时要继续等） */
  hasVideo: boolean = false;
  /** og:title，没有时退回 document.title */
  title: string = '';
  /** meta description */
  desc: string = '';
  /** naturalWidth 不小于 500 的 img 地址（DOM 顺序，未过滤域名、未去重） */
  images: string[] = [];
  /**
   * r318：DOM 全量图集——所有 img 的 currentSrc / src / data-src / data-original /
   * srcset 首址，已在脚本侧按抖音 CDN 域名过滤、排除 avatar、去重保序；懒加载
   * 还没真加载的图只有 data-src 里有地址，靠这个字段才能收齐整组图。
   */
  imagesAll: string[] = [];
  /** r314 诊断：性能条目里探到的疑似视频文件直链（video 只给 blob 地址时的旁路证据） */
  perf: string = '';
  /** r314 诊断：当前文档 HTML 长度，没读到时为 -1 */
  htmlLen: number = -1;
  /** r314 诊断：页面正文开头一小段，用来认验证页、拦截页 */
  bodyHint: string = '';
  /** r496：页面可见文本（document.body.innerText）前 200 字，认页面自渲染的错误提示用 */
  pageText: string = '';
  /** r621：桌面页 _ROUTER_DATA/RENDER_DATA 里抠出的图文全量图（无水印优先），移动页恒空 */
  routerImages: string[] = [];
  /** r621：与 routerImages 平行的实况视频地址（无实况为空串） */
  routerLive: string[] = [];
  /** r621：桌面路由数据里的背景音乐直链（图文作品 music.play_url，无则空） */
  routerMusic: string = '';
  routerMusicTitle: string = '';
  /** r622：路由数据 aweme_type（68=图文），读不到 -1 */
  awemeType: number = -1;
  /** r622：DOM 背景音乐直链（图文页 <video> 播音乐时抠出，归 audio 不归 video） */
  music: string = '';
  /** r623：路由 detail.video 的非音频播放地址（slides/note 与图集并存时归 video 候选） */
  routerVideo: string = '';
  /** r641：实况特征提示——detail/images 带 live_photo 等实况字段（地址可能还没抠到） */
  liveHint: boolean = false;
  /** r641：页面首个非音频 <video> 时长秒（实况动图通常 ≤8s，BGM 明显更长），读不到 -1 */
  videoDurSec: number = -1;
  /** r641：路由 detail.video 时长毫秒，读不到 -1 */
  routerVideoDurMs: number = -1;
}

/** r498：隐藏 Web 轮询脚本读回的一张图（地址 + natural 尺寸，没真加载时尺寸为 0） */
export class XhsWebImage {
  url: string = '';
  width: number = 0;
  height: number = 0;
}

/** r500：隐藏 Web 轮询脚本读回的一个 video 元素（地址可能为空或 blob，data 属性里可能躺着未播放实况的视频地址） */
export class XhsWebVideo {
  /** 元素 currentSrc / src / source 地址（可能为空或 blob: 中转地址） */
  url: string = '';
  /** 元素的 poster（封面）地址 */
  poster: string = '';
  /** 元素自身或其父元素 data 属性里躺着的疑似视频地址（未播放的实况常把真地址放这） */
  dormant: string = '';
}

/** r498：隐藏 Web 在小红书笔记页里读回的一帧 DOM 数据（轮询脚本的返回） */
export class XhsWebData {
  /** video 元素的 currentSrc / src（可能为空，或 blob: 开头的中转地址） */
  video: string = '';
  /** 页面里有没有 video 元素（有元素但还没给地址时要继续等） */
  hasVideo: boolean = false;
  /** og:title，没有时退回 document.title */
  title: string = '';
  /** og:type（视频笔记常带 video 字样），与 video 元素、地址参数共同认视频笔记 */
  ogType: string = '';
  /** r499：video 元素的 poster 地址（视频封面），认实况笔记里唯一一张图是不是封面用 */
  poster: string = '';
  /** DOM 里的 img 候选（脚本侧已剔除「被其他笔记链接包裹」的图，余下未过滤） */
  images: XhsWebImage[] = [];
  /** 性能条目里探到的疑似视频文件直链（video 只给 blob 地址时的旁路证据） */
  perf: string = '';
  /** 当前文档 HTML 长度，没读到时为 -1 */
  htmlLen: number = -1;
  /** 页面可见文本前 200 字，认页面自渲染的错误提示用 */
  pageText: string = '';
  /** r500：页面里全部 video 元素的逐个记录（多实况笔记每张实况一个元素时靠它收齐） */
  videos: XhsWebVideo[] = [];
  /** r500：非 video 元素 data 属性里躺着的疑似视频地址（轮播 slide 上的潜伏视频） */
  dormantVideoUrls: string[] = [];
  /** r500：性能条目里全部疑似视频地址（perf 仍是第一个，旧口径不变） */
  perfVideos: string[] = [];
  /** r500：页面里有没有轮播「下一张」控件（脚本驱动翻页的依据之一） */
  hasNextControl: boolean = false;
  /** r500：轮播总张数（分页圆点 / 分数分页能读到时才有，读不到为 -1） */
  slideTotal: number = -1;
  /** r501：内存探针在页面全局状态对象里扫到的疑似视频地址（判据与 perf 同口径，见 TaskDialogs 的 XHS_POLL_SCRIPT） */
  stateVideoUrls: string[] = [];
  /** r501：内存探针命中的全局状态对象名（__INITIAL_STATE__ 命中时记 INITIAL_STATE），一个都没命中为空串 */
  stateHitName: string = '';
}

/** r500：xhsFilterImages 的统计结果（kept 是围栏后图集，dropped 是围栏剔掉的杂图数，fenced 是白名单是否生效） */
export class XhsFilterResult {
  kept: XhsWebImage[] = [];
  dropped: number = 0;
  fenced: boolean = false;
}

const IPHONE_UA: string =
  'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1';
const DESKTOP_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const YOUTUBE_ANDROID_UA: string = 'com.google.android.youtube/21.02.35 (Linux; U; Android 11) gzip';
const YOUTUBE_INNERTUBE_KEY: string = 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8';

/**
 * r595：一次 YouTube player 请求的结果（客户端回退用）。
 * status=OK 但 formats 全无直链时，playabilityStatus 通过、hasUrl=false，
 * 此时换客户端重试——这是 SABR 灰度下唯一低成本、端侧可行的方向。
 */
interface YoutubePlayerOutcome {
  data: Record<string, Object> | null;
  status: string;
  hasUrl: boolean;
  /** r601：是否返回了「声画同文件」的 progressive 直链（formats 里带 url 的合并流）。
   *  有它就优先采用——直接下到的就是有声 mp4，彻底绕开分离流合并那条必挂的链。 */
  hasProgressive: boolean;
  httpCode: number;
  /** r613：网络异常时的真实错误消息（超时/DNS/TLS），供诊断日志用，成功时为空 */
  errorMsg: string;
}

/** r751：挑中的一条 YouTube 视频轨（合并流带 ext，分离流只认 url/itag/mime） */
interface YoutubeProgressivePick {
  url: string;
  ext: string;
  itag: number;
  mime: string;
  height: number;
  sizeBytes: number;
  sizeEstimated: boolean;
  qualityLabel: string;
}

/** r751：挑中的一条 YouTube 分离轨（视频或音频） */
interface YoutubeTrackPick {
  url: string;
  itag: number;
  mime: string;
  height: number;
  sizeBytes: number;
  sizeEstimated: boolean;
  qualityLabel: string;
}

/** r753：一条 YouTube 格式的大小（contentLength/clen 精确值优先，码率×时长估算兜底） */
interface YoutubeFormatSize {
  sizeBytes: number;
  estimated: boolean;
}

/** r751：manifest 兜底挑中项——类型由来源字段定（hlsManifestUrl / dashManifestUrl），不靠扩展名猜 */
interface YoutubeManifestPick {
  url: string;
  isDash: boolean;
}

/** r595：逐格式数组里是否存在可直接请求的明文 url */
function formatsHaveUrl(sd: Record<string, Object> | null): boolean {
  if (!sd) {
    return false;
  }
  const groups: Object[][] = [arrOf(sd['formats']) ?? [], arrOf(sd['adaptiveFormats']) ?? []];
  for (const arr of groups) {
    for (const node of arr) {
      const f: Record<string, Object> | null = recOf(node);
      if (f && strOf(f['url']).length > 0) {
        return true;
      }
    }
  }
  return false;
}

/** r601/r751：streamingData.formats 里是否有经真实元数据确认的「声画同文件」progressive 直链 */
function formatsHaveProgressive(sd: Record<string, Object> | null): boolean {
  if (!sd) {
    return false;
  }
  const fmts: Object[] = arrOf(sd['formats']) ?? [];
  for (const node of fmts) {
    const f: Record<string, Object> | null = recOf(node);
    if (f && isConfirmedProgressive(f)) {
      return true;
    }
  }
  return false;
}

/**
 * r751（审查 :2274）：一条格式是否可确认是声画同文件的合并流——必须有明文 url、
 * mimeType 是 video/ 开头，且满足任一音频证据：itag 18/22（YouTube 已知合并档）、
 * mimeType 的 codecs 里带音频编码（mp4a/opus/vorbis/ac-3/ec-3）、或带
 * audioQuality / audioChannels / audioSampleRate 元数据。证据不足一律不确认，
 * 宁可落分离流/manifest，也不把纯音频/无声视频伪装成有声 MP4。
 */
function isConfirmedProgressive(f: Record<string, Object>): boolean {
  if (strOf(f['url']).length === 0) {
    return false;
  }
  const mime: string = strOf(f['mimeType']).toLowerCase();
  if (mime.indexOf('video/') !== 0) {
    return false;
  }
  const itag: number = numOf(f['itag']);
  if (itag === 18 || itag === 22) {
    return true;
  }
  const audioCodecs: string[] = ['mp4a', 'opus', 'vorbis', 'ac-3', 'ec-3'];
  for (const codec of audioCodecs) {
    if (mime.indexOf(codec) >= 0) {
      return true;
    }
  }
  return strOf(f['audioQuality']).length > 0 || numOf(f['audioChannels']) > 0 ||
    numOf(f['audioSampleRate']) > 0 || strOf(f['audioSampleRate']).length > 0;
}

/** JSON 值 → 对象（不是对象时返回 null） */
function recOf(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

/** JSON 值 → 数组（不是数组时返回 null） */
function arrOf(v: Object | undefined): Object[] | null {
  if (!Array.isArray(v)) {
    return null;
  }
  return v as Object[];
}

/** JSON 值 → 字符串（不是字符串时返回空串） */
function strOf(v: Object | undefined): string {
  return typeof v === 'string' ? v as string : '';
}

/** JSON 值 → 数字（不是数字时返回 0） */
function numOf(v: Object | undefined): number {
  return typeof v === 'number' ? v as number : 0;
}

/** r753：JSON 值 → 数字（数字或纯数字字符串都认，contentLength/approxDurationMs 是字符串） */
function numTextOf(v: Object | undefined): number {
  if (typeof v === 'number') {
    return v as number;
  }
  if (typeof v === 'string') {
    const n: number = parseInt(v as string, 10);
    return isNaN(n) ? 0 : n;
  }
  return 0;
}

/**
 * r753：一条 YouTube 格式的真实大小。优先 contentLength，其次直链 query 里的
 * clen（googlevideo 签名参数，日志实证 itag18 clen=37011160），都没有才用
 * 码率×时长估算。弹窗标大小与建任务切 Range 分段都靠它——googlevideo 对
 * HEAD/整段 GET 常 403，探测拿不到大小时这是唯一可靠来源。
 */
function youtubeFormatSize(f: Record<string, Object>): YoutubeFormatSize {
  const declared: number = numTextOf(f['contentLength']);
  if (declared > 0) {
    return { sizeBytes: declared, estimated: false };
  }
  const url: string = strOf(f['url']);
  const m: RegExpExecArray | null = /[?&]clen=(\d+)/.exec(url);
  if (m && m[1]) {
    const clen: number = parseInt(m[1], 10);
    if (!isNaN(clen) && clen > 0) {
      return { sizeBytes: clen, estimated: false };
    }
  }
  const bitrate: number = numOf(f['bitrate']);
  const durMs: number = numTextOf(f['approxDurationMs']);
  if (bitrate > 0 && durMs > 0) {
    return { sizeBytes: Math.round(bitrate * durMs / 8000), estimated: true };
  }
  return { sizeBytes: 0, estimated: false };
}

/** r753：画质标签——qualityLabel 优先，其次 height 拼 p，itag 18/22 兜底 360p/720p */
function youtubeQualityLabel(f: Record<string, Object>): string {
  const ql: string = strOf(f['qualityLabel']).trim();
  if (ql.length > 0) {
    return ql;
  }
  const h: number = numOf(f['height']);
  if (h > 0) {
    return `${h}p`;
  }
  const itag: number = numOf(f['itag']);
  if (itag === 18) {
    return '360p';
  }
  if (itag === 22) {
    return '720p';
  }
  return '';
}


export class ShareParser {
  /**
   * 解析入口：吃整段粘贴文本（分享文案里混着说明文字也没关系，先把链接抠出来），
   * 按域名分发到四个平台的解析器。失败抛带中文说明的 Error。
   */
  static async parse(text: string): Promise<ShareParseResult> {
    const url: string = ShareParser.extractShareUrl(text);
    if (url.length === 0) {
      throw new Error('没有找到链接，请粘贴完整的分享链接或文案');
    }
    const platform: string = ShareParser.detectPlatform(url);
    if (platform.length > 0) {
      // r497 定性日志：识别命中时落一行平台与域名，真机回验直接看这行
      const shown: string = platform === 'xhs' ? 'xiaohongshu' : platform;
      logInfo(`ShareParse platform=${shown} host=${ShareParser.hostOf(url)}`);
    }
    if (platform === 'bilibili') {
      // r936：B站本地解析（BilibiliShare，移植服务器 parseBilibili）；
      // ShareParseSession 仍服务器优先，失败/未配置落到这里兜底，
      // 直达调用（剪贴板/浏览器抓取分流）同样走本地。
      return await ShareParser.bilibiliResult(url);
    }
    if (platform === 'douyu' || platform === 'huya') {
      // r933：斗鱼/虎牙直播本地解析（服务器优先在 ShareParseSession，
      // 走到这里是本地兜底/直达）；非房间页明确报错不进嗅探假装解析
      // r950：别名房间先换数字号（虎牙抠 profileRoom、斗鱼跟
      // Location），抠不到如实报错不降级嗅探
      const roomId: string = platform === 'douyu' ?
        await DouyuLive.resolveRoomId(url) : await HuyaLive.resolveRoomId(url);
      if (roomId.length === 0) {
        throw new Error(platform === 'douyu' ?
          '斗鱼解析失败：不是直播间链接，可在浏览器打开后用抓取下载' :
          '虎牙解析失败：不是直播间链接，可在浏览器打开后用抓取下载');
      }
      return platform === 'douyu' ?
        await ShareParser.douyuLiveResult(roomId) :
        await ShareParser.huyaLiveResult(roomId);
    }
    if (platform === 'douyin') {
      // r313：抖音不在这里解析——纯 HTTP 拿不到作品数据（见文件头注释），
      // 由 HomeTab 先调 douyinShareTarget 跟跳短链、再交给弹窗里的隐藏 Web 提取。
      // 走到这一行说明调用方没分流，属于内部错误。
      throw new Error('抖音解析失败：页面解析不可用');
    }
    // r585：插件化分发——查注册表，命中则委托给对应解析器；新增平台只需
    // register，不再往这里堆 if。内置平台惰性注册，行为与原来的 if 链逐字一致。
    const resolver: ShareResolver | null = ShareResolverRegistry.find(url);
    if (resolver) {
      return await resolver.resolve(url);
    }
    throw new Error('暂不支持该链接，目前支持抖音 / 小红书 / YouTube / 推特 / B站 / 斗鱼直播 / 虎牙直播');
  }

  /** 从任意粘贴文本里抠出第一个 http(s) 链接（分享文案前后都混着文字；scheme 大小写不敏感） */
  static extractShareUrl(text: string): string {
    const m: RegExpExecArray | null = /https?:\/\//i.exec(text);
    if (m === null) {
      // r952：分享文案里抖音链接有时丢了 scheme（只剩 v.douyin.com/<码>），
      // 此前抠不到链接、被当普通网页/无链接；认裸抖音域名补 https 再抠。
      // 前置字符须非域名构成字符，防 notdouyin.com 之类误认。
      const bare: RegExpExecArray | null =
        /(?:^|[^A-Za-z0-9.-])((?:v\.douyin\.com|www\.douyin\.com|m\.douyin\.com|live\.douyin\.com|douyin\.com|www\.iesdouyin\.com|iesdouyin\.com)\/[^\s"'<>]+)/i
          .exec(text);
      if (bare === null || !bare[1]) {
        return '';
      }
      return ShareParser.extractShareUrl(`https://${bare[1]}`);
    }
    const start: number = m.index;
    let end: number = start;
    while (end < text.length) {
      const ch: string = text.charAt(end);
      if (ch === ' ' || ch === '\n' || ch === '\r' || ch === '\t' || ch === '"' || ch === "'" ||
        ch === '<' || ch === '>' || ch === '　') {
        break;
      }
      const code: number = text.charCodeAt(end);
      const isHan: boolean = (code >= 0x3400 && code <= 0x4DBF) ||
        (code >= 0x4E00 && code <= 0x9FFF);
      if (isHan) {
        // r751：汉字段后紧跟 URL 结构字符（/?&=#%）时，汉字是路径/查询的一部分
        // （中文路径链接），整段收进来；否则是文案粘连，在汉字前停。
        let hanEnd: number = end;
        while (hanEnd < text.length) {
          const hc: number = text.charCodeAt(hanEnd);
          if (!((hc >= 0x3400 && hc <= 0x4DBF) || (hc >= 0x4E00 && hc <= 0x9FFF))) {
            break;
          }
          hanEnd++;
        }
        const next: string = hanEnd < text.length ? text.charAt(hanEnd) : '';
        if (next.length === 0 || '/?&=#%'.indexOf(next) < 0) {
          break;
        }
        end = hanEnd;
        continue;
      }
      // CJK 标点与全角符号一律停（r497 口径）
      if ((code >= 0x3000 && code <= 0x303F) || (code >= 0xFF00 && code <= 0xFFEF)) {
        break;
      }
      end++;
    }
    let url: string = text.substring(start, end);
    // scheme 统一小写（HTTPS:// 形态后续 startsWith 判定才认）
    const schemeEnd: number = url.indexOf('://');
    if (schemeEnd > 0) {
      url = url.substring(0, schemeEnd).toLowerCase() + url.substring(schemeEnd);
    }
    // 文案里链接尾巴常粘上中文标点或右括号，逐个剥掉
    const badTail: string = '，。！？；：、）】」』…·';
    while (url.length > 0) {
      const last: string = url.charAt(url.length - 1);
      if (badTail.indexOf(last) >= 0 || (last === ')' && url.indexOf('(') < 0)) {
        url = url.substring(0, url.length - 1);
      } else {
        break;
      }
    }
    return url;
  }

  /**
   * 按域名认平台：'douyin' | 'xhs' | 'youtube' | 'twitter' | 'bilibili' |
   * 'douyu' | 'huya' | ''（不认识）。
   * r751（审查 :550）：只认解析后的 hostname 与目标根域名相等或为其合法子域，
   * 路径/查询里含平台域名字样不再命中，也不会把不可信页面交给隐藏 Web。
   */
  static detectPlatform(url: string): string {
    const host: string = ShareParser.hostOf(url);
    if (hostMatchesAny(host, ['douyin.com', 'iesdouyin.com'])) {
      return 'douyin';
    }
    // r931：抖音直播 reflow 页（短链跟跳落点 / 直接分享的直播链接）
    if (host === 'webcast.amemv.com') {
      return 'douyin';
    }
    // 小红书：主站、官方短链 xhslink.com / .cn（r497）、海外落点 rednote.com（r498）
    if (hostMatchesAny(host, ['xiaohongshu.com', 'xhslink.com', 'xhslink.cn', 'rednote.com'])) {
      return 'xhs';
    }
    if (hostMatchesAny(host, ['youtube.com', 'youtu.be'])) {
      return 'youtube';
    }
    if (hostMatchesAny(host, ['x.com', 'twitter.com'])) {
      return 'twitter';
    }
    // r929 识别、r936 本地解析：B站主站（含 m/www/live 等子域）与
    // 官方短链 b23.tv；ShareParseSession 服务器优先、本地兜底。
    // 内容页判定见 isContentUrl。
    if (hostMatchesAny(host, ['bilibili.com', 'b23.tv'])) {
      return 'bilibili';
    }
    // r933：斗鱼/虎牙直播——识别只为房间页走服务器优先+本地兜底
    // 解析（同抖音直播候选界面）；内容页判定见 isContentUrl，
    // 首页/分区等普通页仍按网页嗅探
    if (hostMatchesAny(host, ['douyu.com'])) {
      return 'douyu';
    }
    if (hostMatchesAny(host, ['huya.com'])) {
      return 'huya';
    }
    return '';
  }

  /**
   * r751：链接是否指向可解析的「内容页」（作品/笔记/视频/推文或官方短链），
   * 而非平台首页/搜索/频道等普通页面。ShareRoute 据此决定 URL 输入框里
   * 粘贴的平台链接要不要转分享解析；普通平台页仍按浏览器导航打开。
   */
  static isContentUrl(url: string): boolean {
    const platform: string = ShareParser.detectPlatform(url);
    if (platform.length === 0) {
      return false;
    }
    const host: string = ShareParser.hostOf(url);
    const schemeEnd: number = url.indexOf('://');
    if (schemeEnd < 0) {
      return false;
    }
    const rest: string = url.substring(schemeEnd + 3);
    const slash: number = rest.indexOf('/');
    const tail: string = slash >= 0 ? rest.substring(slash) : '/';
    const path: string = tail.split('#')[0].split('?')[0];
    const query: string = tail.indexOf('?') >= 0 ? tail.split('#')[0].split('?')[1] : '';
    const segs: string[] = path.split('/').filter((s: string): boolean => s.length > 0);
    if (platform === 'douyin') {
      if (host === 'v.douyin.com') {
        return segs.length >= 1;
      }
      // r931：直播链接是内容页（live.douyin.com/<房间号> 与 reflow 页）
      if (DouyinLive.roomIdOf(url).length > 0) {
        return true;
      }
      // r952：图文 slides 形态（/slides/<id>、/share/slides/<id>）此前
      // 不认、落「抖音网页（可嗅探）」；本地提取与服务器本就认 slides。
      if (segs.length >= 2 &&
        (segs[0] === 'video' || segs[0] === 'note' || segs[0] === 'slides') &&
        /^[0-9]+$/.test(segs[1])) {
        return true;
      }
      if (segs.length >= 3 && segs[0] === 'share' &&
        (segs[1] === 'video' || segs[1] === 'note' || segs[1] === 'slides') &&
        /^[0-9]+$/.test(segs[2])) {
        return true;
      }
      // r952：桌面版在发现/用户/搜索页点开作品，地址是
      // www.douyin.com/discover?modal_id=<作品id>（或 user/search/
      // jingxuan 同形），路径里没有 video/note，此前被识别成网页
      // 嗅探。query 带 modal_id/aweme_id/item_id 数字 id 即内容页
      // （直播域名除外，直播走 roomIdOf 上面已判）。
      if (host !== 'live.douyin.com' &&
        /(^|&)(modal_id|aweme_id|item_id)=[0-9]{6,}(&|$)/.test(query)) {
        return true;
      }
      return false;
    }
    if (platform === 'xhs') {
      if (hostMatchesAny(host, ['xhslink.com', 'xhslink.cn'])) {
        return segs.length >= 1;
      }
      if (segs.length >= 2 && segs[0] === 'explore') {
        return true;
      }
      if (segs.length >= 3 && segs[0] === 'discovery' && segs[1] === 'item') {
        return true;
      }
      return segs.length >= 4 && segs[0] === 'user' && segs[1] === 'profile';
    }
    if (platform === 'youtube') {
      if (hostMatchesAny(host, ['youtu.be'])) {
        return segs.length >= 1;
      }
      if (segs.length >= 1 && segs[0] === 'watch') {
        return /(^|&)v=[^&]+/.test(query);
      }
      return segs.length >= 2 &&
        (segs[0] === 'shorts' || segs[0] === 'live' || segs[0] === 'embed');
    }
    if (platform === 'bilibili') {
      // 官方短链 b23.tv/<code> 一律内容页；主站只认视频/番剧播放页，
      // 首页/搜索/分区等普通页仍按网页嗅探（剪贴板提示不误报）
      if (hostMatchesAny(host, ['b23.tv'])) {
        return segs.length >= 1;
      }
      if (segs.length >= 2 && segs[0] === 'video' &&
        (/^BV[0-9A-Za-z]+$/.test(segs[1]) || /^av[0-9]+$/i.test(segs[1]))) {
        return true;
      }
      return segs.length >= 3 && segs[0] === 'bangumi' && segs[1] === 'play';
    }
    if (platform === 'douyu') {
      // r950：别名房间（douyu.com/yyf）同算直播内容页
      return DouyuLive.isRoomUrl(url);
    }
    if (platform === 'huya') {
      // r950：别名房间（huya.com/chuhe）同算直播内容页，剪贴板标虎牙直播
      return HuyaLive.isRoomUrl(url);
    }
    // twitter
    if (segs.length >= 3 && segs[1] === 'status' && /^[0-9]+$/.test(segs[2])) {
      return true;
    }
    return segs.length >= 4 && segs[0] === 'i' && segs[1] === 'web' &&
      segs[2] === 'status' && /^[0-9]+$/.test(segs[3]);
  }

  /** 从链接里抠出小写 hostname（严格解析，非法/非 http(s) 返回空串） */
  private static hostOf(url: string): string {
    return hostnameOf(url);
  }

  /** GET 拉文本（手动跟最多 5 跳重定向；网络栈若已自动跟随、直接返回 200 也兼容） */
  static async fetchText(url: string, ua: string, extraHeaders?: Record<string, string>,
    forceIPv4: boolean = false): Promise<string> {
    const r: HttpTextResult = await ShareParser.requestText(
      url, http.RequestMethod.GET, ua, extraHeaders ?? null, null, 5, forceIPv4);
    if (r.code !== 200) {
      throw new Error(`网络请求失败（HTTP ${r.code}）`);
    }
    return r.body;
  }

  /**
   * 底层请求：header 里塞 UA 与附加头；3xx 且还有跳数时按 Location 解析后跟跳。
   * r751（审查 :663/:697）：每跳校验目标——HTTPS 降级到 HTTP 一律不跟（返回
   * 当前 3xx 响应、finalUrl 停在降级前地址）；跨源（或任一 origin 无法确认）
   * 时剥掉敏感头（Cookie/Authorization 等，isSensitiveHeaderName 口径），
   * 降级形态下另剥 Referer/Origin 并去掉目标 userinfo 后才判定。
   * 方法语义：303 转 GET（HEAD 除外）、301/302 仅 POST 转 GET、307/308 保方法与 body。
   * 审查 :656：异常日志只记脱敏地址与脱敏后的异常消息，不落完整 URL/签名参数。
   */
  private static async requestText(url: string, method: http.RequestMethod, ua: string,
    extraHeaders: Record<string, string> | null, body: string | null,
    redirectsLeft: number, forceIPv4: boolean = false,
    timeoutMs: number = 10000): Promise<HttpTextResult> {
    let header: Record<string, string> = { 'User-Agent': ua };
    if (extraHeaders) {
      for (const k of Object.keys(extraHeaders)) {
        header[k] = extraHeaders[k];
      }
    }
    let current: string = url;
    let currentMethod: http.RequestMethod = method;
    let currentBody: string | null = body;
    let hopsLeft: number = redirectsLeft;
    for (;;) {
      const options: http.HttpRequestOptions = {
        method: currentMethod,
        header: header,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs
      };
      // r599：YouTube 整条链路强制 IPv4（理由见 parseYoutube）
      if (forceIPv4) {
        options.addressFamily = http.AddressFamily.ONLY_V4;
      }
      if (currentBody !== null) {
        options.extraData = currentBody;
      }
      const request: http.HttpRequest = http.createHttp();
      let code: number = 0;
      let respBody: string = '';
      let loc: string = '';
      try {
        const response: http.HttpResponse = await request.request(current, options);
        code = response.responseCode;
        respBody = typeof response.result === 'string' ? response.result as string : '';
        const headers: Record<string, string> = response.header as Record<string, string>;
        if (headers) {
          const v: string = headers['location'] ?? headers['Location'] ?? '';
          if (typeof v === 'string') {
            loc = v;
          }
        }
      } catch (e) {
        logWarn(`ShareParse HTTP异常 url=${redactUrlForLog(current)} ipv4=${forceIPv4} ` +
          `msg=${redactLogText((e as Error).message ?? '')}`);
        throw e as Error;
      } finally {
        request.destroy();
      }
      if (hopsLeft > 0 && loc.length > 0 &&
        (code === 301 || code === 302 || code === 303 || code === 307 || code === 308)) {
        let next: string = ShareParser.resolveRedirect(current, loc);
        const curOrigin: string = ShareParser.originOf(current);
        const nextOrigin: string = ShareParser.originOf(next);
        const downgrade: boolean = current.toLowerCase().startsWith('https://') &&
          next.toLowerCase().startsWith('http://');
        if (downgrade) {
          // 审查 :663 残余补完：禁止 HTTPS 降级跟跳（r751 只剥头仍跟跳）。
          // 不跟、不抛：把当前 3xx 原样交回，调用方按非 200 / finalUrl 未落点处理，
          // 凭证与正文都不会被送到明文地址。
          logWarn(`ShareParse 拒绝 HTTPS 降级重定向 from=${redactUrlForLog(current)} ` +
            `to=${redactUrlForLog(next)}`);
          const out: HttpTextResult = new HttpTextResult();
          out.code = code;
          out.body = respBody;
          out.finalUrl = current;
          return out;
        }
        if (nextOrigin.length === 0) {
          // 目标不是合法 http(s) 地址（或主机/端口不合法）：不跟跳，原样交回
          logWarn(`ShareParse 拒绝非法重定向目标 from=${redactUrlForLog(current)}`);
          const out: HttpTextResult = new HttpTextResult();
          out.code = code;
          out.body = respBody;
          out.finalUrl = current;
          return out;
        }
        const crossOrigin: boolean = curOrigin.length === 0 || curOrigin !== nextOrigin;
        if (crossOrigin) {
          const stripped: Record<string, string> = {};
          for (const k of Object.keys(header)) {
            if (isSensitiveHeaderName(k)) {
              continue;
            }
            stripped[k] = header[k];
          }
          header = stripped;
          // 跨源目标里的 userinfo 不透传（防凭证嵌进下一跳地址）
          next = ShareParser.stripUrlUserinfo(next);
        }
        current = next;
        if (code === 303) {
          if (currentMethod !== http.RequestMethod.HEAD) {
            currentMethod = http.RequestMethod.GET;
            currentBody = null;
          }
        } else if ((code === 301 || code === 302) &&
          currentMethod === http.RequestMethod.POST) {
          currentMethod = http.RequestMethod.GET;
          currentBody = null;
        }
        hopsLeft--;
        continue;
      }
      const out: HttpTextResult = new HttpTextResult();
      out.code = code;
      out.body = respBody;
      out.finalUrl = current;
      return out;
    }
  }

  /**
   * r751：严格解析 http(s) 地址的 origin（scheme://host[:port]，默认端口省略、
   * host 小写、userinfo 剥掉）；协议/主机/端口任一不合法返回空串。
   * IPv6 字面量逐组校验（:: 压缩至多一处、组数与内嵌 IPv4 都核），
   * 普通主机名逐 label 校验——重定向跨源判定靠它，不靠字符串前缀猜。
   */
  private static originOf(url: string): string {
    const m: RegExpExecArray | null = /^(https?):\/\/([^/?#]+)/i.exec(url);
    if (m === null) {
      return '';
    }
    const scheme: string = m[1].toLowerCase();
    const authority: string = m[2];
    if (/[\s\\\x00-\x1f\x7f]/.test(authority)) {
      return '';
    }
    const at: number = authority.lastIndexOf('@');
    const hostPort: string = at >= 0 ? authority.substring(at + 1) : authority;
    if (hostPort.length === 0) {
      return '';
    }
    let host: string = '';
    let portText: string = '';
    if (hostPort.startsWith('[')) {
      const close: number = hostPort.indexOf(']');
      if (close <= 1) {
        return '';
      }
      let inner: string = hostPort.substring(1, close).toLowerCase();
      if (!/^[0-9a-f:.]+$/.test(inner) || inner.indexOf(':') < 0) {
        return '';
      }
      if (inner.indexOf('.') >= 0) {
        // 内嵌 IPv4 尾段：四段十进制、每段 0-255 且无前导零
        const lastColon: number = inner.lastIndexOf(':');
        const v4: string[] = inner.substring(lastColon + 1).split('.');
        if (v4.length !== 4) {
          return '';
        }
        for (const part of v4) {
          if (!/^(0|[1-9][0-9]{0,2})$/.test(part) || Number(part) > 255) {
            return '';
          }
        }
        inner = `${inner.substring(0, lastColon + 1)}0:0`;
      }
      const halves: string[] = inner.split('::');
      if (halves.length > 2) {
        return '';
      }
      let groups: number = 0;
      for (const half of halves) {
        if (half.length === 0) {
          continue;
        }
        for (const g of half.split(':')) {
          if (!/^[0-9a-f]{1,4}$/.test(g)) {
            return '';
          }
          groups++;
        }
      }
      if ((halves.length === 1 && groups !== 8) ||
        (halves.length === 2 && groups >= 8)) {
        return '';
      }
      host = `[${hostPort.substring(1, close).toLowerCase()}]`;
      const rest: string = hostPort.substring(close + 1);
      if (rest.length > 0) {
        if (!/^:[0-9]+$/.test(rest)) {
          return '';
        }
        portText = rest.substring(1);
      }
    } else {
      const colon: number = hostPort.lastIndexOf(':');
      if (colon >= 0) {
        if (hostPort.indexOf(':') !== colon) {
          return '';
        }
        host = hostPort.substring(0, colon);
        portText = hostPort.substring(colon + 1);
        if (!/^[0-9]+$/.test(portText)) {
          return '';
        }
      } else {
        host = hostPort;
      }
      host = host.toLowerCase();
      if (host.endsWith('.')) {
        host = host.substring(0, host.length - 1);
      }
      if (host.length === 0 || host.length > 253) {
        return '';
      }
      for (const label of host.split('.')) {
        if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) {
          return '';
        }
      }
    }
    let portPart: string = '';
    if (portText.length > 0) {
      const port: number = Number(portText);
      if (!Number.isInteger(port) || port < 0 || port > 65535) {
        return '';
      }
      const isDefault: boolean = (scheme === 'https' && port === 443) ||
        (scheme === 'http' && port === 80);
      if (!isDefault) {
        portPart = `:${port.toString()}`;
      }
    }
    return `${scheme}://${host}${portPart}`;
  }

  /** r751：剥掉 http(s) 地址 authority 里的 userinfo（user:pass@），其余原样 */
  private static stripUrlUserinfo(url: string): string {
    const m: RegExpExecArray | null = /^(https?:\/\/)([^/?#\\]*)/i.exec(url);
    if (m === null) {
      return url;
    }
    const at: number = m[2].lastIndexOf('@');
    if (at < 0) {
      return url;
    }
    return m[1] + m[2].substring(at + 1) + url.substring(m[0].length);
  }

  /**
   * 把 Location 解析成绝对地址（审查 :697）：绝对 http(s) / 协议相对 /
   * 根相对 / 同目录相对 / 仅查询串 / 上级目录引用（.. 与 . 逐段归一）都按
   * 标准基地址语义处理；锚点一律丢弃；非 http(s) 的绝对地址原样交回
   * （由调用方的 origin 校验决定跟不跟）；基地址本身不合法时原样交回 Location。
   */
  private static resolveRedirect(base: string, loc: string): string {
    const baseClean: string = base.split('#')[0];
    const locClean: string = loc.split('#')[0];
    const baseMatch: RegExpExecArray | null =
      /^(https?):\/\/([^/?]*)([^?]*)(\?.*)?$/i.exec(baseClean);
    const baseScheme: string = baseMatch ? baseMatch[1] : 'https';
    const joined: string = locClean.startsWith('//') ? `${baseScheme}:${locClean}` : locClean;
    const absMatch: RegExpExecArray | null =
      /^(https?):\/\/([^/?]*)([^?]*)(\?.*)?$/i.exec(joined);
    let prefix: string = '';
    let path: string = '';
    let query: string = '';
    if (absMatch) {
      prefix = `${absMatch[1]}://${absMatch[2]}`;
      path = absMatch[3];
      query = absMatch[4] ?? '';
    } else {
      if (!baseMatch || /^[A-Za-z][A-Za-z0-9+.-]*:/.test(locClean)) {
        return locClean;
      }
      prefix = `${baseMatch[1]}://${baseMatch[2]}`;
      const basePath: string = baseMatch[3];
      const q: number = locClean.indexOf('?');
      const locPath: string = q >= 0 ? locClean.substring(0, q) : locClean;
      query = q >= 0 ? locClean.substring(q) : '';
      if (locPath.length === 0) {
        return prefix + basePath + (q >= 0 ? query : (baseMatch[4] ?? ''));
      }
      if (locPath.startsWith('/')) {
        path = locPath;
      } else {
        const slash: number = basePath.lastIndexOf('/');
        const dir: string = slash >= 0 ? basePath.substring(0, slash + 1) : '/';
        path = dir + locPath;
      }
    }
    if (path.length === 0) {
      return prefix + query;
    }
    // 点段归一：.. 弹一级（不越根）、. 丢弃、尾部 ./.. 保留尾斜杠
    const segs: string[] = path.split('/');
    const out: string[] = [];
    for (let i: number = 1; i < segs.length; i++) {
      const seg: string = segs[i];
      if (seg === '..') {
        if (out.length > 0) {
          out.pop();
        }
      } else if (seg !== '.') {
        out.push(seg);
      }
      if (i === segs.length - 1 && (seg === '.' || seg === '..')) {
        out.push('');
      }
    }
    return `${prefix}/${out.join('/')}${query}`;
  }

  /** r751：截断到 max 字且不劈开代理对（末字是高代理时再退一格） */
  private static truncateSafe(text: string, max: number): string {
    if (text.length <= max) {
      return text;
    }
    let end: number = max;
    const code: number = text.charCodeAt(end - 1);
    if (code >= 0xD800 && code <= 0xDBFF) {
      end--;
    }
    return text.substring(0, end);
  }

  /** 文件名基底：标题截断 50 字（不劈代理对），空了用平台兜底名 */
  private static fileBase(title: string, fallback: string): string {
    const t: string = ShareParser.truncateSafe(title.trim(), 50);
    return t.length > 0 ? t : fallback;
  }

  /** 从图片直链猜扩展名（认不出来按 jpg；查询串与锚点先剥掉） */
  private static imageExt(url: string): string {
    const path: string = url.split(/[?#]/)[0].toLowerCase();
    const dot: number = path.lastIndexOf('.');
    if (dot >= 0) {
      const ext: string = path.substring(dot + 1);
      if (ext === 'jpg' || ext === 'jpeg') {
        return 'jpg';
      }
      if (ext === 'png' || ext === 'webp' || ext === 'gif' || ext === 'avif' || ext === 'heic') {
        return ext;
      }
    }
    return 'jpg';
  }

  // ---------------- 抖音（r313 两段式：跟跳 + 隐藏 Web 提取） ----------------

  /**
   * 第一段：把抖音链接落成最终分享地址。带 /video/数字 或 /note/数字 的直接用；
   * 短链 GET 跟跳到底（正文只在抠不到 id 时看 canonical）；跟跳失败不抛错，
   * 原样把输入交给隐藏 Web（r496 口径）。
   */
  static async douyinShareTarget(inputUrl: string): Promise<DouyinShareTarget> {
    const out: DouyinShareTarget = new DouyinShareTarget();
    const directId: string = ShareParser.extractDouyinId(inputUrl);
    if (directId.length > 0) {
      // r952：modal_id 形态归一成 /video/<id>，隐藏 Web 才认作品 id
      out.finalUrl = ShareParser.normalizeDouyinUrl(inputUrl);
      out.itemId = directId;
      logInfo(`ShareParse douyin resolved id=${directId}`);
      return out;
    }
    let r: HttpTextResult;
    try {
      r = await ShareParser.requestText(inputUrl, http.RequestMethod.GET, IPHONE_UA, null, null, 5);
    } catch (e) {
      logWarn(`ShareParse douyin resolve failed msg=${redactLogText((e as Error).message ?? '')} fallback=raw-url`);
      out.finalUrl = inputUrl;
      out.itemId = '';
      return out;
    }
    out.finalUrl = r.finalUrl.length > 0 ? r.finalUrl : inputUrl;
    out.itemId = ShareParser.extractDouyinId(out.finalUrl);
    out.finalUrl = ShareParser.normalizeDouyinUrl(out.finalUrl);
    if (out.itemId.length === 0 && r.body.length > 0) {
      // r751：落点地址里抠不到 id 时看页面 canonical / og:url——短链落点常是
      // 带作品 id 的规范地址，抠到就一并把 finalUrl 换成它
      const canonical: string = ShareParser.canonicalUrlOf(r.body);
      out.itemId = ShareParser.extractDouyinId(canonical);
      if (out.itemId.length > 0 && canonical.length > 0) {
        out.finalUrl = canonical;
      }
    }
    logInfo(`ShareParse douyin resolved id=${out.itemId.length > 0 ? out.itemId : '-'}`);
    return out;
  }

  /**
   * r931：抖音直播本地解析——room_id 调免登录 reflow/info 接口出
   * 四档 FLV 录制候选（与服务器候选同口径：label「直播 <档位>」、
   * fileName「抖音直播_<主播>_<标题>_<档位>.flv」、referer=reflow
   * 页、liveStream=true）。已结束/接口失败抛中文 Error，不进隐藏
   * Web 轮询（此前直播链接在 Web 轨白等 25 秒超时）。
   */
  static async douyinLiveResult(roomId: string): Promise<ShareParseResult> {
    const referer: string = DouyinLive.reflowUrl(roomId);
    const info: DouyinLiveInfo = await DouyinLive.fetchInfo(roomId, referer);
    if (info.error.length > 0 || info.rates.length === 0) {
      throw new Error(info.error.length > 0 ? info.error : '抖音直播解析失败');
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '抖音';
    result.title = info.title.length > 0 ? info.title : '抖音直播';
    result.referer = referer;
    const base: string = ShareParser.fileBase(
      `抖音直播_${info.author.length > 0 ? `${info.author}_` : ''}${result.title}`,
      '抖音直播');
    for (const rate of info.rates) {
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'video';
      c.url = rate.url;
      c.label = `直播 ${rate.rateName}`;
      c.fileName = `${base}_${rate.rateName}.flv`;
      c.platform = result.platform;
      c.referer = referer;
      c.headers = ShareParser.DOUYIN_DL_HEADERS;
      c.thumbnailUrl = info.cover;
      c.liveStream = true;
      result.candidates.push(c);
    }
    logInfo(`[r931] douyin live local candidates=${result.candidates.length} room=${roomId}`);
    return result;
  }

  /**
   * r933：斗鱼直播本地解析——与抖音直播同口径候选（label「直播
   * <档位>」、fileName「斗鱼直播_<主播>_<标题>_<档位>.flv」、
   * referer=房间页、liveStream=true），界面与抖音一致。
   */
  static async douyuLiveResult(roomId: string): Promise<ShareParseResult> {
    const referer: string = DouyuLive.roomUrl(roomId);
    const info: DouyuLiveInfo = await DouyuLive.fetchInfo(roomId);
    if (info.error.length > 0 || info.candidates.length === 0) {
      throw new Error(info.error.length > 0 ? info.error : '斗鱼直播解析失败');
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '斗鱼';
    result.title = info.title.length > 0 ? info.title : '斗鱼直播';
    result.referer = referer;
    const base: string = ShareParser.fileBase(
      `斗鱼直播_${info.author.length > 0 ? `${info.author}_` : ''}${result.title}`,
      '斗鱼直播');
    for (const cand of info.candidates) {
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'video';
      c.url = cand.url;
      c.label = `直播 ${cand.rateName}`;
      c.fileName = `${base}_${cand.rateName}.flv`;
      c.platform = result.platform;
      c.referer = referer;
      c.thumbnailUrl = info.cover;
      c.liveStream = true;
      result.candidates.push(c);
    }
    logInfo(`[r933] douyu live local candidates=${result.candidates.length} room=${roomId}`);
    return result;
  }

  /** r933：虎牙直播本地解析——候选口径同斗鱼/抖音直播。 */
  static async huyaLiveResult(roomId: string): Promise<ShareParseResult> {
    const referer: string = HuyaLive.roomUrl(roomId);
    const info: HuyaLiveInfo = await HuyaLive.fetchInfo(roomId);
    if (info.error.length > 0 || info.rates.length === 0) {
      throw new Error(info.error.length > 0 ? info.error : '虎牙直播解析失败');
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '虎牙';
    result.title = info.title.length > 0 ? info.title : '虎牙直播';
    result.referer = referer;
    const base: string = ShareParser.fileBase(
      `虎牙直播_${info.author.length > 0 ? `${info.author}_` : ''}${result.title}`,
      '虎牙直播');
    for (const rate of info.rates) {
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'video';
      c.url = rate.url;
      c.label = `直播 ${rate.rateName}`;
      c.fileName = `${base}_${rate.rateName}.flv`;
      c.platform = result.platform;
      c.referer = referer;
      c.thumbnailUrl = info.cover;
      c.liveStream = true;
      result.candidates.push(c);
    }
    logInfo(`[r933] huya live local candidates=${result.candidates.length} room=${roomId}`);
    return result;
  }

  /**
   * r936：B站本地解析——BilibiliShare 出原始候选（durl 完整文件
   * 优先、DASH 分离流带 audioUrl、纯音频、封面），此处按服务器
   * 候选同口径组装：label 画质+说明、referer=视频页、下载头带
   * 桌面 UA + Referer 防 CDN 403（同服务器下发 headers 口径）、
   * DASH 的 audioUrl/audioSizeBytes 透传派发层由引擎合并音频轨、
   * sizeBytes 为成品总大小（估算标 sizeEstimated）。浏览器 cookie
   * 只在 BilibiliShare 内存里用于取流，不进候选/任务。
   */
  static async bilibiliResult(url: string): Promise<ShareParseResult> {
    const info: BilibiliInfo = await BilibiliShare.fetchInfo(url);
    if (info.error.length > 0 || info.candidates.length === 0) {
      throw new Error(info.error.length > 0 ? info.error : 'B站解析失败');
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = 'B站';
    result.title = info.title.length > 0 ? info.title : 'B站视频';
    result.referer = info.referer.length > 0 ? info.referer :
      'https://www.bilibili.com/';
    const headerRec: Record<string, string> = {
      'User-Agent': DESKTOP_UA,
      'Referer': result.referer
    };
    const headers: string = JSON.stringify(headerRec);
    for (const cand of info.candidates) {
      const c: ShareCandidate = new ShareCandidate();
      c.kind = cand.kind;
      c.url = cand.url;
      c.label = cand.label;
      c.fileName = cand.fileName;
      c.platform = result.platform;
      c.referer = result.referer;
      c.headers = headers;
      c.audioUrl = cand.audioUrl;
      c.audioSizeBytes = cand.audioSizeBytes;
      c.sizeBytes = cand.sizeBytes;
      c.sizeEstimated = cand.sizeEstimated;
      c.thumbnailUrl = cand.thumbnailUrl.length > 0 ?
        cand.thumbnailUrl : info.cover;
      result.candidates.push(c);
    }
    logInfo(`[r936] bilibili local candidates=${result.candidates.length} ` +
      `login=${info.login ? 1 : 0}`);
    return result;
  }

  /** r751：从页面 HTML 里抠 canonical / og:url（两种属性顺序都认，&amp; 还原） */
  private static canonicalUrlOf(html: string): string {
    const patterns: RegExp[] = [
      /<link[^>]+rel=["']canonical["'][^>]+href=["']([^"']+)["']/i,
      /<link[^>]+href=["']([^"']+)["'][^>]+rel=["']canonical["']/i,
      /<meta[^>]+property=["']og:url["'][^>]+content=["']([^"']+)["']/i,
      /<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:url["']/i
    ];
    for (const pattern of patterns) {
      const m: RegExpExecArray | null = pattern.exec(html);
      if (m && m[1] && m[1].startsWith('http')) {
        return m[1].replace(/&amp;/g, '&');
      }
    }
    return '';
  }

  /**
   * 从 /video|note|slides/数字 里抠作品 id（至少 6 位）；路径没有时
   * 再看 query 的 modal_id/aweme_id/item_id（r952 桌面版形态）。
   */
  private static extractDouyinId(url: string): string {
    const path: string = url.split(/[?#]/)[0];
    const m: RegExpExecArray | null =
      /\/(?:video|note|slides)\/([0-9]{6,})/.exec(path);
    if (m && m[1]) {
      return m[1];
    }
    const q: RegExpExecArray | null =
      /[?&](?:modal_id|aweme_id|item_id)=([0-9]{6,})(?:&|#|$)/.exec(url);
    return q && q[1] ? q[1] : '';
  }

  /**
   * r952：query 形态（discover/user/search?modal_id=<id>）归一成
   * www.douyin.com/video/<id> 再进解析——服务器 dyId 与本地隐藏
   * Web 的作品 id 提取都只认路径形态，归一后三台服务器与本地
   * 同口径，不用改服务器。路径已带 video/note/slides 的原样返回。
   */
  static normalizeDouyinUrl(url: string): string {
    const path: string = url.split(/[?#]/)[0];
    if (/\/(?:video|note|slides)\/[0-9]{6,}/.test(path)) {
      return url;
    }
    const q: RegExpExecArray | null =
      /[?&](?:modal_id|aweme_id|item_id)=([0-9]{6,})(?:&|#|$)/.exec(url);
    if (q && q[1]) {
      return `https://www.douyin.com/video/${q[1]}`;
    }
    return url;
  }

  /** 把隐藏 Web 轮询脚本返回的 JSON 文本解成 DouyinWebData（解不开返回 null，当作还没数据） */
  static parseDouyinWebData(payload: string): DouyinWebData | null {
    let obj: Record<string, Object> | null = null;
    try {
      obj = recOf(JSON.parse(payload));
    } catch (e) {
      return null;
    }
    if (!obj) {
      return null;
    }
    const d: DouyinWebData = new DouyinWebData();
    d.video = strOf(obj['v']);
    d.hasVideo = numOf(obj['hv']) > 0;
    d.title = strOf(obj['title']);
    d.desc = strOf(obj['desc']);
    const imgs: Object[] | null = arrOf(obj['imgs']);
    if (imgs) {
      for (const n of imgs) {
        const u: string = strOf(n);
        if (u.length > 0) {
          d.images.push(u);
        }
      }
    }
    // r318：DOM 全量图集（老脚本没带时为空数组，图文收尾自动回退到 images 老规则）
    const imgsAll: Object[] | null = arrOf(obj['imgsAll']);
    if (imgsAll) {
      for (const n of imgsAll) {
        const u: string = strOf(n);
        if (u.length > 0) {
          d.imagesAll.push(u);
        }
      }
    }
    // r314 诊断字段：老脚本没带时 perf / bodyHint 为空、htmlLen 为 -1，不影响原有判定
    d.perf = strOf(obj['perf']);
    const hl: Object | undefined = obj['htmlLen'];
    d.htmlLen = typeof hl === 'number' ? hl as number : -1;
    d.bodyHint = strOf(obj['bodyHint']);
    // r496：页面可见文本（老脚本没带时为空串，不影响原有判定）
    d.pageText = strOf(obj['text']);
    // r621：桌面页路由数据图集（老脚本没带时为空数组）
    // r751（审查 :831）：routerImages 与 routerLive 按原始下标同步过滤——
    // 无效静图整对丢弃，后续实况视频不再与静图错配
    const rimgs: Object[] | null = arrOf(obj['rimgs']);
    const rlive: Object[] | null = arrOf(obj['rlive']);
    if (rimgs) {
      for (let i: number = 0; i < rimgs.length; i++) {
        const u: string = strOf(rimgs[i]);
        if (u.startsWith('http')) {
          d.routerImages.push(u);
          d.routerLive.push(rlive && i < rlive.length ? strOf(rlive[i]) : '');
        }
      }
    }
    d.routerMusic = strOf(obj['rmusic']);
    d.routerMusicTitle = strOf(obj['rmusicTitle']);
    const at: Object | undefined = obj['atype'];
    d.awemeType = typeof at === 'number' ? at as number : -1;
    d.music = strOf(obj['dmusic']);
    d.routerVideo = strOf(obj['rvideo']);
    d.liveHint = numOf(obj['liveHint']) > 0;
    const vd: Object | undefined = obj['vdur'];
    d.videoDurSec = typeof vd === 'number' ? vd as number : -1;
    const rvd: Object | undefined = obj['rvdur'];
    d.routerVideoDurMs = typeof rvd === 'number' ? rvd as number : -1;
    return d;
  }

  /** r622/r624：音频直链判定（ies-music / 常见音频扩展名）——图文背景音乐归 audio，严禁当 video */
  static isDouyinAudioUrl(url: string): boolean {
    const low: string = url.split('?')[0].toLowerCase();
    const full: string = url.toLowerCase();
    return full.indexOf('ies-music') >= 0 ||
      low.endsWith('.mp3') || low.endsWith('.m4a') || low.endsWith('.aac') ||
      low.endsWith('.ogg') || low.endsWith('.opus') || low.endsWith('.flac') ||
      low.endsWith('.wav') || full.indexOf('mime_type=audio') >= 0;
  }

  /** r624：背景音乐落盘扩展名按真实格式；无扩展名默认 mp3，纯音频 mp4 容器落 m4a */
  static douyinAudioExt(url: string): string {
    const low: string = url.split('?')[0].toLowerCase();
    const exts: string[] = ['mp3', 'm4a', 'aac', 'ogg', 'opus', 'flac', 'wav'];
    for (const ext of exts) {
      if (low.endsWith(`.${ext}`)) {
        return ext;
      }
    }
    if (low.endsWith('.mp4') || low.endsWith('.m4v')) {
      return 'm4a';
    }
    return 'mp3';
  }

  /**
   * r624/r751：两条抖音媒体地址是否同一资源——比较键保留资源标识参数
   * （video_id/id/vid/aweme_id/item_id），只丢签名/有效期等其余参数
   * （审查 :886：同一播放接口下仅 video_id 不同的是两个资源，不能误判同一）。
   */
  static sameDouyinMediaUrl(a: string, b: string): boolean {
    if (a.length === 0 || b.length === 0) {
      return false;
    }
    return ShareParser.douyinMediaCompareKey(a) === ShareParser.douyinMediaCompareKey(b);
  }

  /** r751：抖音媒体比较键 = 去锚点的基地址 + 排序后的资源标识参数 */
  private static douyinMediaCompareKey(url: string): string {
    const noFrag: string = url.split('#')[0];
    const q: number = noFrag.indexOf('?');
    if (q < 0) {
      return noFrag;
    }
    const base: string = noFrag.substring(0, q);
    const pairs: string[] = noFrag.substring(q + 1).split('&');
    const kept: string[] = [];
    for (const pair of pairs) {
      const eq: number = pair.indexOf('=');
      const key: string = eq >= 0 ? pair.substring(0, eq) : pair;
      if (key === 'video_id' || key === 'id' || key === 'vid' ||
        key === 'aweme_id' || key === 'item_id') {
        kept.push(pair);
      }
    }
    kept.sort();
    return kept.length > 0 ? `${base}?${kept.join('&')}` : base;
  }

  /**
   * r622/r751：畸形 play URL 净化——video_id 参数里嵌了完整 http(s) 地址时
   * 严禁原样交付：内层是音频返回空（调用方归 audio/继续等），内层是真视频
   * 直链则解包取内层；内层自带查询串时剥掉外层播放参数
   * （ratio/line/codec_type）防污染内层地址；正常 video_id=<id> 原样返回。
   */
  /**
   * r955：抖音站内跳转地址判定——douyin/iesdouyin/snssdk/amemv 域名下
   * /aweme/v1/play|playwm/ 接口地址不是文件直链，下载器不跟跳/跟到空
   * 200 时会下成网页文件（服务器 r953/r954 同口径）。CDN 直链不带此
   * 路径，图片 obj 地址也不命中。
   */
  static isDouyinJumpUrl(url: string): boolean {
    if (url.indexOf('/aweme/v1/play') < 0) {
      return false;
    }
    return hostMatchesAny(hostnameOf(url),
      ['douyin.com', 'iesdouyin.com', 'snssdk.com', 'amemv.com']);
  }

  static sanitizeDouyinPlayUrl(url: string): string {
    const marker: string = 'video_id=';
    const at: number = url.indexOf(marker);
    if (at < 0) {
      return ShareParser.isDouyinAudioUrl(url) ? '' : url;
    }
    let inner: string = url.substring(at + marker.length);
    if ((inner.startsWith('http://') || inner.startsWith('https://')) &&
      inner.indexOf('?') >= 0) {
      const parts: string[] = inner.split('&');
      const kept: string[] = [parts[0]];
      for (let i: number = 1; i < parts.length; i++) {
        const key: string = parts[i].split('=')[0].toLowerCase();
        if (key !== 'ratio' && key !== 'line' && key !== 'codec_type') {
          kept.push(parts[i]);
        }
      }
      inner = kept.join('&');
    } else {
      const amp: number = inner.indexOf('&');
      if (amp >= 0) {
        inner = inner.substring(0, amp);
      }
    }
    try {
      inner = decodeURIComponent(inner);
    } catch (e) {
      // 解不开就按原文判
    }
    if (inner.startsWith('http://') || inner.startsWith('https://')) {
      return ShareParser.isDouyinAudioUrl(inner) ? '' : inner;
    }
    return ShareParser.isDouyinAudioUrl(url) ? '' : url;
  }

  /** 视频版结果：video 地址是 http(s) 直链时组装单视频候选，否则返回 null（继续等） */
  static douyinVideoResultFromWeb(data: DouyinWebData): ShareParseResult | null {
    // r622：图文作品（aweme_type=68）禁止组装视频结果，背景音乐 <video> 不抢跑
    if (data.awemeType === 68 || !data.video.startsWith('http')) {
      return null;
    }
    const cleanVideo: string = ShareParser.sanitizeDouyinPlayUrl(data.video);
    if (cleanVideo.length === 0) {
      return null;
    }
    const result: ShareParseResult = ShareParser.douyinWebBaseResult(data);
    const c: ShareCandidate = new ShareCandidate();
    c.kind = 'video';
    // r318：提取到的常是带水印的 playwm 地址，换成 play 取无水印版（与 r312 老解析器
    // 对 play_addr 地址的处理一致）；perf 探针地址也经此组装，一并覆盖。
    c.url = cleanVideo.replace('aweme/v1/playwm/', 'aweme/v1/play/');
    c.label = '视频';
    c.fileName = `${ShareParser.fileBase(result.title, '抖音作品')}.mp4`;
    c.platform = result.platform;
    c.referer = result.referer;
    c.headers = ShareParser.DOUYIN_DL_HEADERS;
    result.candidates.push(c);
    return result;
  }

  /**
   * 图文版结果：图片只认 http(s) 且 hostname 命中抖音图片 CDN 白名单
   * （byteimg.com / snssdk.com / douyinpic.com / douyincdn.com / bytecdn.cn，
   * 审查 :955：整串子串匹配会放行路径含关键词的外域图），去重保序全量组装；
   * 一张都没有返回 null。页面里有 video 元素时不要调这个方法（调用方负责判断）。
   */
  static douyinImageResultFromWeb(data: DouyinWebData): ShareParseResult | null {
    const hosts: string[] = ['byteimg.com', 'snssdk.com', 'douyinpic.com', 'douyincdn.com', 'bytecdn.cn'];
    const seen: Set<string> = new Set<string>();
    const urls: string[] = [];
    for (let i: number = 0; i < data.images.length; i++) {
      const u: string = data.images[i].trim();
      if (!/^https?:\/\//i.test(u)) {
        continue;
      }
      if (!hostMatchesAny(hostnameOf(u), hosts) || seen.has(u)) {
        continue;
      }
      seen.add(u);
      urls.push(u);
    }
    if (urls.length === 0) {
      return null;
    }
    // r329：全量保留，跨仓库时只落一行 buckets 观察日志，不改变结果
    ShareParser.logImageBuckets(urls);
    const result: ShareParseResult = ShareParser.douyinWebBaseResult(data);
    const base: string = ShareParser.fileBase(result.title, '抖音作品');
    let idx: number = 0;
    for (const u of urls) {
      idx++;
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'image';
      c.url = u;
      c.label = `图片 ${idx}`;
      c.fileName = `${base}_${idx}.${ShareParser.imageExt(u)}`;
      c.platform = result.platform;
      c.referer = result.referer;
      c.headers = ShareParser.DOUYIN_DL_HEADERS;
      result.candidates.push(c);
    }
    return result;
  }

  /**
   * r541：cleanapi 兜底版图文结果——Web 轨失败时用零签名 detail 的全量图
   * （url_list 首条）直接组装，不经 DOM 的 CDN 域名过滤（detail 是作品
   * 本体数据，地址全量可信）。title 用 detail 的 desc（经 douyinWebBaseResult
   * 同一条清洗路），liveUrls 与 urls 按下标平行（实况视频地址，无实况为
   * 空串）。urls 里没有 http 地址时返回 null。
   */
  static douyinNoteResultFromDetail(desc: string, urls: string[], liveUrls: string[]): ShareParseResult | null {
    const data: DouyinWebData = new DouyinWebData();
    data.title = desc;
    const result: ShareParseResult = ShareParser.douyinWebBaseResult(data);
    const base: string = ShareParser.fileBase(result.title, '抖音作品');
    let idx: number = 0;
    for (let i: number = 0; i < urls.length; i++) {
      const u: string = urls[i];
      if (!u.startsWith('http')) {
        continue;
      }
      idx++;
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'image';
      c.url = u;
      c.label = `图片 ${idx}`;
      c.fileName = `${base}_${idx}.${ShareParser.imageExt(u)}`;
      c.platform = result.platform;
      c.referer = result.referer;
    c.headers = ShareParser.DOUYIN_DL_HEADERS;
      c.liveVideoUrl = i < liveUrls.length ? liveUrls[i] : '';
      result.candidates.push(c);
    }
    if (result.candidates.length === 0) {
      return null;
    }
    return result;
  }

  /**
   * 图片地址的仓库键——路径第一段（如 tos-cn-i-0813c000-ce）；
   * 第一段是 obj 时取 obj 加第二段（/obj/tos-cn-i-tsj2vxp0zn/... 按其仓库归组），
   * 抠不出路径段时返回空串（同归一组）。r329 起仅供 logImageBuckets 的观察日志使用，
   * 不再参与任何丢弃判定（r324 的分组丢弃已删除）。
   */
  private static imageBucketKey(url: string): string {
    let rest: string = url;
    const schemeEnd: number = rest.indexOf('://');
    if (schemeEnd >= 0) {
      rest = rest.substring(schemeEnd + 3);
    }
    const q: number = rest.indexOf('?');
    if (q >= 0) {
      rest = rest.substring(0, q);
    }
    // 切分后第 0 段是域名，第 1 段起才是路径
    const parts: string[] = rest.split('/');
    if (parts.length < 2 || parts[1].length === 0) {
      return '';
    }
    if (parts[1] === 'obj' && parts.length >= 3 && parts[2].length > 0) {
      return `obj/${parts[2]}`;
    }
    return parts[1];
  }

  /**
   * r329：仅供观察的仓库分布日志——组装出的图片跨多个仓库时落一行
   * 「ShareParseWeb buckets <键>x<数> ...」（键截断 24 字、按首次出现顺序），
   * 单组不落行；只记日志，不丢任何图片（替代 r324 已删除的分组丢弃）。
   */
  private static logImageBuckets(urls: string[]): void {
    const order: string[] = [];
    const counts: Map<string, number> = new Map<string, number>();
    for (const u of urls) {
      const k: string = ShareParser.imageBucketKey(u);
      const prev: number | undefined = counts.get(k);
      if (prev === undefined) {
        order.push(k);
        counts.set(k, 1);
      } else {
        counts.set(k, prev + 1);
      }
    }
    if (order.length <= 1) {
      return;
    }
    const parts: string[] = [];
    for (const k of order) {
      const n: number | undefined = counts.get(k);
      const label: string = k.length > 24 ? k.substring(0, 24) : k;
      parts.push(`${label}x${n === undefined ? 0 : n}`);
    }
    logInfo(`ShareParseWeb buckets ${parts.join(' ')}`);
  }

  /** Web 提取结果的公共头：平台、Referer、清洗后的标题 */
  /** r621：抖音媒体下载请求头——桌面 UA + 主站 Referer，防 CDN 按 UA/来源 403 */
  static readonly DOUYIN_DL_HEADERS: string =
    '{"User-Agent":"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36","Referer":"https://www.douyin.com/"}';

  private static douyinWebBaseResult(data: DouyinWebData): ShareParseResult {
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '抖音';
    result.referer = 'https://www.douyin.com/';
    let title: string = ShareParser.cleanDouyinTitle(data.title);
    if (title.length === 0) {
      title = ShareParser.cleanDouyinTitle(data.desc);
    }
    result.title = title.length > 0 ? title : '抖音作品';
    return result;
  }

  /** og:title 常带站点后缀（比如结尾的「 - 抖音」），逐个剥掉 */
  private static cleanDouyinTitle(raw: string): string {
    let t: string = raw.trim();
    const suffixes: string[] = [' - 抖音', '- 抖音', ' | 抖音', '_抖音', ' - Douyin'];
    for (const s of suffixes) {
      if (t.endsWith(s)) {
        t = t.substring(0, t.length - s.length).trim();
      }
    }
    return t;
  }

  // ---------------- 小红书 ----------------

  /**
   * 小红书 HTTP 路线：分享页 HTML 里有 window.__INITIAL_STATE__。
   * r751（审查 :1139/:1173）：先从落点/输入/canonical 定目标笔记 ID，
   * noteDetailMap 只认 ID 精确命中的条目（键或 note.id/noteId），多条又对不上
   * 就报未找到目标笔记，绝不固定取首个下错笔记；无目标 ID 且只有一条时才取它，
   * 无 map 时才递归兜底。视频遍历 h264/h265 全部变体找 masterUrl；
   * 图文条目自带 stream 时一并出实况视频候选。
   */
  /** r585：public 供 ShareResolverRegistry 插件委托调用（行为不变） */
  static async parseXiaohongshu(shareUrl: string): Promise<ShareParseResult> {
    let html: string = '';
    let finalUrl: string = '';
    try {
      const resp: HttpTextResult = await ShareParser.requestText(
        shareUrl, http.RequestMethod.GET, DESKTOP_UA, null, null, 5, false);
      if (resp.code !== 200) {
        throw new Error(`网络请求失败（HTTP ${resp.code}）`);
      }
      html = resp.body;
      finalUrl = resp.finalUrl;
    } catch (e) {
      throw new Error(`小红书解析失败：${redactLogText((e as Error).message ?? '')}`);
    }
    const idPattern: RegExp = /\/(?:explore|discovery\/item|note)\/([a-fA-F0-9]+)(?:\/|$)/;
    const finalMatch: RegExpExecArray | null =
      idPattern.exec(finalUrl.split('#')[0].split('?')[0]);
    const inputMatch: RegExpExecArray | null =
      idPattern.exec(shareUrl.split('#')[0].split('?')[0]);
    let targetId: string = finalMatch && finalMatch[1] ? finalMatch[1] :
      (inputMatch && inputMatch[1] ? inputMatch[1] : '');
    if (targetId.length === 0) {
      const canonical: string = ShareParser.canonicalUrlOf(html);
      const canonicalMatch: RegExpExecArray | null =
        idPattern.exec(canonical.split('#')[0].split('?')[0]);
      if (canonicalMatch && canonicalMatch[1]) {
        targetId = canonicalMatch[1];
      }
    }
    const data: Record<string, Object> | null = ShareParser.sliceJson(
      html, 'window.__INITIAL_STATE__', '小红书');
    if (!data) {
      throw new Error(targetId.length > 0 ?
        '小红书解析失败：未找到目标笔记' : '小红书解析失败：未找到笔记数据');
    }
    let note: Record<string, Object> | null = null;
    const noteStore: Record<string, Object> | null = recOf(data['note']);
    const map: Record<string, Object> | null =
      noteStore ? recOf(noteStore['noteDetailMap']) : null;
    if (map) {
      const keys: string[] = Object.keys(map);
      if (targetId.length > 0) {
        if (keys.indexOf(targetId) >= 0) {
          const entry: Record<string, Object> | null = recOf(map[targetId]);
          if (entry) {
            note = recOf(entry['note']);
          }
        }
        if (!note) {
          for (const key of keys) {
            const entry: Record<string, Object> | null = recOf(map[key]);
            if (!entry) {
              continue;
            }
            const candidate: Record<string, Object> | null = recOf(entry['note']);
            if (candidate &&
              (strOf(candidate['id']) === targetId || strOf(candidate['noteId']) === targetId)) {
              note = candidate;
              break;
            }
          }
        }
      } else if (keys.length === 1) {
        const entry: Record<string, Object> | null = recOf(map[keys[0]]);
        if (entry) {
          note = recOf(entry['note']);
        }
      } else if (keys.length > 1) {
        throw new Error('小红书解析失败：未找到目标笔记');
      }
    } else if (targetId.length === 0) {
      note = ShareParser.findXhsNote(data, 0);
    }
    if (!note) {
      throw new Error((targetId.length > 0 || map !== null) ?
        '小红书解析失败：未找到目标笔记' : '小红书解析失败：未找到笔记数据');
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '小红书';
    result.referer = 'https://www.xiaohongshu.com/';
    let title: string = strOf(note['title']);
    if (title.length === 0) {
      title = strOf(note['desc']);
      if (title.length > 60) {
        title = title.substring(0, 60);
      }
    }
    result.title = title.length > 0 ? title : '小红书笔记';
    const base: string = ShareParser.fileBase(result.title, '小红书笔记');
    const noteType: string = strOf(note['type']);
    const videoRec: Record<string, Object> | null = recOf(note['video']);
    const media: Record<string, Object> | null = videoRec ? recOf(videoRec['media']) : null;
    const stream: Record<string, Object> | null = media ? recOf(media['stream']) : null;
    let vUrl: string = '';
    if (videoRec && stream) {
      const codecs: string[] = ['h264', 'h265'];
      for (const codec of codecs) {
        if (vUrl.length > 0) {
          break;
        }
        const variants: Object[] | null = arrOf(stream[codec]);
        if (!variants) {
          continue;
        }
        for (let i: number = 0; i < variants.length && vUrl.length === 0; i++) {
          const variant: Record<string, Object> | null = recOf(variants[i]);
          vUrl = variant ? strOf(variant['masterUrl']) : '';
        }
      }
    }
    if (videoRec && vUrl.length === 0) {
      vUrl = strOf(videoRec['url']);
    }
    if (vUrl.length > 0) {
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'video';
      c.url = vUrl;
      c.label = '视频';
      c.fileName = `${base}.mp4`;
      c.platform = result.platform;
      c.referer = result.referer;
      result.candidates.push(c);
    }
    if (vUrl.length === 0 &&
      (noteType === 'video' || (noteType.length === 0 && stream !== null))) {
      throw new Error('小红书解析失败：视频笔记未找到可下载的视频地址');
    }
    const imageList: Object[] | null = arrOf(note['imageList']);
    if (imageList) {
      let imgIdx: number = 0;
      const seenLive: Set<string> = new Set<string>();
      for (const imgNode of imageList) {
        const imgRec: Record<string, Object> | null = recOf(imgNode);
        if (!imgRec) {
          continue;
        }
        let iUrl: string = strOf(imgRec['urlDefault']);
        if (iUrl.length === 0) {
          iUrl = strOf(imgRec['urlPre']);
        }
        if (iUrl.length === 0) {
          iUrl = strOf(imgRec['url']);
        }
        // 实况：条目自带 stream 时抠实况视频地址（h264/h265 全变体 masterUrl/url）
        let liveUrl: string = '';
        const imgStream: Record<string, Object> | null = recOf(imgRec['stream']);
        if (imgStream) {
          const codecs: string[] = ['h264', 'h265'];
          for (const codec of codecs) {
            if (liveUrl.length > 0) {
              break;
            }
            const variants: Object[] | null = arrOf(imgStream[codec]);
            if (!variants) {
              continue;
            }
            for (let i: number = 0; i < variants.length && liveUrl.length === 0; i++) {
              const variant: Record<string, Object> | null = recOf(variants[i]);
              if (variant) {
                liveUrl = strOf(variant['masterUrl']);
                if (liveUrl.length === 0) {
                  liveUrl = strOf(variant['url']);
                }
              }
            }
          }
          if (liveUrl.length === 0) {
            liveUrl = strOf(imgStream['masterUrl']);
          }
          if (liveUrl.length === 0) {
            liveUrl = strOf(imgStream['url']);
          }
        }
        if (iUrl.length === 0 && liveUrl.length === 0) {
          continue;
        }
        imgIdx++;
        if (iUrl.length > 0) {
          const c: ShareCandidate = new ShareCandidate();
          c.kind = 'image';
          c.url = iUrl;
          c.label = `图片 ${imgIdx}`;
          c.fileName = `${base}_${imgIdx}.${ShareParser.imageExt(iUrl)}`;
          c.platform = result.platform;
          c.referer = result.referer;
          result.candidates.push(c);
        }
        if (liveUrl.length > 0 && !seenLive.has(liveUrl)) {
          seenLive.add(liveUrl);
          const c: ShareCandidate = new ShareCandidate();
          c.kind = 'video';
          c.url = liveUrl;
          c.label = `实况视频 ${imgIdx}`;
          c.fileName = `${base}_${imgIdx}_live.mp4`;
          c.platform = result.platform;
          c.referer = result.referer;
          result.candidates.push(c);
        }
      }
    }
    if (result.candidates.length === 0) {
      throw new Error('小红书解析失败：未找到可下载的视频或图片');
    }
    logWarn(`小红书解析成功: ${result.title}，${result.candidates.length} 个媒体`);
    return result;
  }

  /** 结构路径没命中时的兜底：递归找带真实媒体地址的笔记对象（深度上限 14） */
  private static findXhsNote(node: Object | undefined, depth: number): Record<string, Object> | null {
    if (node === undefined || node === null || depth > 14) {
      return null;
    }
    if (Array.isArray(node)) {
      const arr: Object[] = node as Object[];
      for (const el of arr) {
        const r: Record<string, Object> | null = ShareParser.findXhsNote(el, depth + 1);
        if (r) {
          return r;
        }
      }
      return null;
    }
    const rec: Record<string, Object> | null = recOf(node);
    if (!rec) {
      return null;
    }
    if (ShareParser.xhsNoteHasMedia(rec)) {
      return rec;
    }
    for (const k of Object.keys(rec)) {
      const r: Record<string, Object> | null = ShareParser.findXhsNote(rec[k], depth + 1);
      if (r) {
        return r;
      }
    }
    return null;
  }

  /**
   * r751：对象是否像一篇带可下载媒体的笔记——imageList 里有 http(s)/协议相对
   * 图片地址，或 video 带标题/正文且有 http 视频地址（url 或 stream 变体
   * masterUrl）。只带字段名、地址全空的壳对象不算，防递归兜底认错对象。
   */
  private static xhsNoteHasMedia(rec: Record<string, Object>): boolean {
    const imageList: Object[] | null = arrOf(rec['imageList']);
    if (imageList) {
      for (const node of imageList) {
        const img: Record<string, Object> | null = recOf(node);
        if (!img) {
          continue;
        }
        let u: string = strOf(img['urlDefault']);
        if (u.length === 0) {
          u = strOf(img['urlPre']);
        }
        if (u.length === 0) {
          u = strOf(img['url']);
        }
        if (u.startsWith('http') || u.startsWith('//')) {
          return true;
        }
      }
    }
    const video: Record<string, Object> | null = recOf(rec['video']);
    if (video && (rec['title'] !== undefined || rec['desc'] !== undefined)) {
      if (strOf(video['url']).startsWith('http')) {
        return true;
      }
      const media: Record<string, Object> | null = recOf(video['media']);
      const stream: Record<string, Object> | null = media ? recOf(media['stream']) : null;
      if (stream) {
        const codecs: string[] = ['h264', 'h265'];
        for (const codec of codecs) {
          const variants: Object[] | null = arrOf(stream[codec]);
          if (!variants) {
            continue;
          }
          for (const node of variants) {
            const variant: Record<string, Object> | null = recOf(node);
            if (variant && strOf(variant['masterUrl']).startsWith('http')) {
              return true;
            }
          }
        }
      }
    }
    return false;
  }

  // ---------------- 小红书 Web 渲染提取（r498 两段式主路） ----------------

  /**
   * r498：HTTP 首试的公开包装——成功落一行 hit=http-state 定性日志并返回
   * 结果；任何失败（网络错 / 未找到笔记数据 / 无可下载媒体）只落一行 miss
   * 日志、返回 null，调用方（HomeTab）据此转隐藏 Web 渲染提取主路。
   * parse() 的小红书分支仍直接走 parseXiaohongshu，行为不变。
   */
  static async xhsHttpResult(shareUrl: string): Promise<ShareParseResult | null> {
    try {
      const r: ShareParseResult = await ShareParser.parseXiaohongshu(shareUrl);
      logInfo('ShareParse xhs hit=http-state');
      return r;
    } catch (e) {
      logInfo(`ShareParse xhs http miss msg=${redactLogText((e as Error).message ?? '')}`);
      return null;
    }
  }

  /**
   * r498：把小红书链接落成最终笔记页地址（给隐藏 Web 加载用）。
   * 本身已是落点页（路径带 /discovery/item/ 或 /explore/）的直接用；
   * 短链（xhslink.com / .cn）用 GET 跟跳到底，只取落点（现落点是
   * rednote.com 的渲染页）。跟跳失败不判死：原样把输入交给 Web，页面
   * 在 Web 里自己跟跳（与抖音 r496 同口径）。
   */
  static async xhsShareTarget(inputUrl: string): Promise<string> {
    if (inputUrl.indexOf('/discovery/item/') >= 0 || inputUrl.indexOf('/explore/') >= 0) {
      return inputUrl;
    }
    try {
      const r: HttpTextResult = await ShareParser.requestText(
        inputUrl, http.RequestMethod.GET, DESKTOP_UA, null, null, 5);
      if (r.finalUrl === inputUrl && r.body.length > 0) {
        // r751：没跟出落点时看页面 canonical / og:url，常是带笔记 id 的规范地址
        const canonical: string = ShareParser.canonicalUrlOf(r.body);
        if (canonical.length > 0) {
          return canonical;
        }
      }
      return r.finalUrl.length > 0 ? r.finalUrl : inputUrl;
    } catch (e) {
      logWarn(`ShareParse xhs resolve failed msg=${redactLogText((e as Error).message ?? '')} fallback=raw-url`);
      return inputUrl;
    }
  }

  /** 把隐藏 Web 轮询脚本返回的 JSON 文本解成 XhsWebData（解不开返回 null，当作还没数据） */
  static parseXhsWebData(payload: string): XhsWebData | null {
    let obj: Record<string, Object> | null = null;
    try {
      obj = recOf(JSON.parse(payload));
    } catch (e) {
      return null;
    }
    if (!obj) {
      return null;
    }
    const d: XhsWebData = new XhsWebData();
    d.video = strOf(obj['v']);
    d.hasVideo = numOf(obj['hv']) > 0;
    d.title = strOf(obj['title']);
    d.ogType = strOf(obj['ogType']);
    d.poster = strOf(obj['poster']);
    const imgs: Object[] | null = arrOf(obj['imgs']);
    if (imgs) {
      for (const n of imgs) {
        const rec: Record<string, Object> | null = recOf(n);
        if (!rec) {
          continue;
        }
        const item: XhsWebImage = new XhsWebImage();
        item.url = strOf(rec['u']);
        item.width = numOf(rec['w']);
        item.height = numOf(rec['h']);
        if (item.url.length > 0) {
          d.images.push(item);
        }
      }
    }
    d.perf = strOf(obj['perf']);
    const hl: Object | undefined = obj['htmlLen'];
    d.htmlLen = typeof hl === 'number' ? hl as number : -1;
    d.pageText = strOf(obj['text']);
    // r500：整组实况视频的原料（逐个 video 元素 / 潜伏地址 / 全部 perf 条目 / 轮播信息）
    const vids: Object[] | null = arrOf(obj['vids']);
    if (vids) {
      for (const n of vids) {
        const rec: Record<string, Object> | null = recOf(n);
        if (!rec) {
          continue;
        }
        const item: XhsWebVideo = new XhsWebVideo();
        item.url = strOf(rec['s']);
        item.poster = strOf(rec['p']);
        item.dormant = strOf(rec['d']);
        d.videos.push(item);
      }
    }
    const dors: Object[] | null = arrOf(obj['dormant']);
    if (dors) {
      for (const n of dors) {
        const s: string = strOf(n);
        if (s.length > 0) {
          d.dormantVideoUrls.push(s);
        }
      }
    }
    const perfs: Object[] | null = arrOf(obj['perfs']);
    if (perfs) {
      for (const n of perfs) {
        const s: string = strOf(n);
        if (s.length > 0) {
          d.perfVideos.push(s);
        }
      }
    }
    d.hasNextControl = numOf(obj['hasNext']) > 0;
    const st: Object | undefined = obj['slideTotal'];
    d.slideTotal = typeof st === 'number' ? st as number : -1;
    // r501：内存探针结果（渲染后页面全局状态对象里扫到的视频地址与命中的对象名）
    const sVids: Object[] | null = arrOf(obj['stateVids']);
    if (sVids) {
      for (const n of sVids) {
        const s: string = strOf(n);
        if (s.length > 0) {
          d.stateVideoUrls.push(s);
        }
      }
    }
    d.stateHitName = strOf(obj['stateHit']);
    return d;
  }

  /**
   * r498：图文候选过滤——域名认小红书 / rednote 系图片 CDN（xhscdn.com、
   * rednotecdn.com、ci.xiaohongshu.com，hostname 边界匹配），剔除头像 / 静态
   * 资源 / 二维码；已加载的小图（宽或高不足 200）剔除，未加载的（natural
   * 尺寸为 0）靠地址保留；同一照片的不同尺寸变体按去掉查询串与 ! 格式
   * 后缀的基地址去重保序；至多 30 张。轮询日志的 kept 数与组装共用本口径。
   * r500：上面这套只是预选，其后还要过路径围栏（见 xhsFilterImages）；
   * 本函数保留原签名、返回围栏后的图集，全部调用方（轮询计数 / 图文
   * 组装 / 混合组装）口径自动一致。
   */
  static xhsKeptImages(data: XhsWebData): XhsWebImage[] {
    return ShareParser.xhsFilterImages(data).kept;
  }

  /**
   * r500/r751：带路径围栏与统计的过滤（审查 :1434/:1456）：
   * 预选只认 hostname 命中图片 CDN 白名单（xhscdn.com / rednotecdn.com /
   * ci.xiaohongshu.com，按合法域名边界匹配，不看完整 URL 子串）、剔头像/
   * 二维码/静态资源/小图、评论图先剔并计数、按基地址去重；扫描硬上限
   * 2000 张防异常页面拖死。数量上限 30 只在最后施加：有本体图时取
   * 首张到末张本体图的窗口（窗口内杂图保留、窗口外全剔）再截 30，
   * 无本体图时退回预选截 30（fenced=false）。中间不设会让杂图占满配额的
   * 截断——r751 的预选 300 上限已按残余要求去掉，2000 扫描上限即总界。
   * dropped = 评论图数 + 窗口外剔除数。只被 Web 轨调用，HTTP 结构化数据不经这里。
   */
  static xhsFilterImages(data: XhsWebData): XhsFilterResult {
    const hosts: string[] = ['xhscdn.com', 'rednotecdn.com', 'ci.xiaohongshu.com'];
    const seen: Set<string> = new Set<string>();
    const pre: XhsWebImage[] = [];
    let droppedComment: number = 0;
    let scanned: number = 0;
    for (const img of data.images) {
      scanned++;
      if (scanned > 2000) {
        break;
      }
      const u: string = img.url;
      if (!u.startsWith('http')) {
        continue;
      }
      if (!hostMatchesAny(hostnameOf(u), hosts)) {
        continue;
      }
      const low: string = u.toLowerCase();
      if (low.indexOf('avatar') >= 0 || low.indexOf('qrcode') >= 0 ||
        low.indexOf('qr_code') >= 0 || low.indexOf('picasso-static') >= 0 ||
        low.indexOf('fe-platform') >= 0) {
        continue;
      }
      if ((img.width > 0 || img.height > 0) && (img.width < 200 || img.height < 200)) {
        continue;
      }
      if (ShareParser.xhsIsCommentImage(u)) {
        droppedComment++;
        continue;
      }
      const key: string = ShareParser.xhsImageBaseKey(u);
      if (seen.has(key)) {
        continue;
      }
      seen.add(key);
      pre.push(img);
    }
    const result: XhsFilterResult = new XhsFilterResult();
    const body: XhsWebImage[] = [];
    let firstBody: number = -1;
    let lastBody: number = -1;
    for (let i: number = 0; i < pre.length; i++) {
      if (ShareParser.xhsIsNoteBodyImage(pre[i].url)) {
        body.push(pre[i]);
        if (firstBody < 0) {
          firstBody = i;
        }
        lastBody = i;
      }
    }
    if (body.length > 0) {
      const window: XhsWebImage[] = [];
      for (let i: number = firstBody; i <= lastBody; i++) {
        window.push(pre[i]);
      }
      result.kept = window.slice(0, 30);
      result.dropped = droppedComment + pre.length - window.length;
      result.fenced = true;
    } else {
      result.kept = pre.slice(0, 30);
      result.dropped = droppedComment;
      result.fenced = false;
    }
    return result;
  }

  /** r500：评论区图片（路径带 /comment/ 段） */
  private static xhsIsCommentImage(url: string): boolean {
    return url.split('?')[0].indexOf('/comment/') >= 0;
  }

  /** r500：笔记本体图片（路径任一段是 notes / note，或以 notes_ / note_ 开头） */
  private static xhsIsNoteBodyImage(url: string): boolean {
    const segs: string[] = url.split('?')[0].split('/');
    for (const s of segs) {
      if (s === 'notes' || s === 'note' || s.startsWith('notes_') || s.startsWith('note_')) {
        return true;
      }
    }
    return false;
  }

  /** 同一照片不同尺寸变体的归一键：去掉查询串与 ! 格式后缀的基地址（去重与封面判别共用） */
  private static xhsImageBaseKey(url: string): string {
    let key: string = url.split('?')[0];
    key = key.split('!')[0];
    return key;
  }

  /**
   * r499：只剩一张保留图时，判它是不是真照片——与 video 的 poster 归一
   * 键不同源才算真照片；poster 拿不到（空 / 非 http）时无从判别，按封面
   * 处理返回 false（调用方据此走纯视频收尾，不多给一张封面图）。
   */
  static xhsIsRealPhoto(img: XhsWebImage, poster: string): boolean {
    if (!poster.startsWith('http')) {
      return false;
    }
    return ShareParser.xhsImageBaseKey(img.url) !== ShareParser.xhsImageBaseKey(poster);
  }

  /**
   * 视频候选压进结果（单视频 / 混合共用，命名与标签口径一处）。
   * r500：多视频（实况组）时按序编号——标签「视频 1 / 2 …」、文件名
   * 「标题_1.mp4 …」；单视频（total<=1）保持 r498 口径（标签「视频」、
   * 文件名「标题.mp4」）逐字不变。
   */
  private static pushXhsVideoCandidate(result: ShareParseResult, videoUrl: string,
    total: number = 1, idx: number = 0): void {
    const c: ShareCandidate = new ShareCandidate();
    c.kind = 'video';
    c.url = videoUrl;
    const base: string = ShareParser.fileBase(result.title, '小红书笔记');
    if (total > 1) {
      c.label = `视频 ${idx + 1}`;
      c.fileName = `${base}_${idx + 1}.mp4`;
    } else {
      c.label = '视频';
      c.fileName = `${base}.mp4`;
    }
    c.platform = result.platform;
    c.referer = result.referer;
    result.candidates.push(c);
  }

  /**
   * 静图候选按页面顺序全量压进结果（图文 / 混合共用），返回末张序号。
   * r751：ordinals 给出时按原图在 DOM 中的序号编号（混合实况里静图与
   * 视频序号对应），缺失/非正时顺延编号。
   */
  private static pushXhsImageCandidates(result: ShareParseResult, kept: XhsWebImage[],
    ordinals?: number[]): number {
    const base: string = ShareParser.fileBase(result.title, '小红书笔记');
    let idx: number = 0;
    for (let i: number = 0; i < kept.length; i++) {
      const img: XhsWebImage = kept[i];
      idx = ordinals && i < ordinals.length && ordinals[i] > 0 ? ordinals[i] : idx + 1;
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'image';
      c.url = img.url;
      c.label = `图片 ${idx}`;
      c.fileName = `${base}_${idx}.${ShareParser.imageExt(img.url)}`;
      c.platform = result.platform;
      c.referer = result.referer;
      result.candidates.push(c);
    }
    return idx;
  }

  /** 视频版结果：video 地址是 http(s) 直链时组装单视频候选，否则返回 null（继续等） */
  static xhsVideoResultFromWeb(data: XhsWebData, pageUrl: string): ShareParseResult | null {
    if (!data.video.startsWith('http')) {
      return null;
    }
    const result: ShareParseResult = ShareParser.xhsWebBaseResult(data, pageUrl);
    ShareParser.pushXhsVideoCandidate(result, data.video);
    return result;
  }

  /** 图文版结果：过滤后的图片按页面顺序全量组装，一张都没有返回 null */
  static xhsImageResultFromWeb(data: XhsWebData, pageUrl: string): ShareParseResult | null {
    const kept: XhsWebImage[] = ShareParser.xhsKeptImages(data);
    if (kept.length === 0) {
      return null;
    }
    const result: ShareParseResult = ShareParser.xhsWebBaseResult(data, pageUrl);
    ShareParser.pushXhsImageCandidates(result, kept);
    return result;
  }

  /**
   * r499：实况 / 混合版结果——视频 + 过滤后的静图全量，进同一次解析
   * 结果（与 HTTP 路线 parseXiaohongshu 对同类笔记的组装口径一致，抓取
   * 弹窗按 kind 分行列出、可分别下载）。视频地址或静图任一缺失返回 null。
   * r500：视频入参泛化为数组——多实况笔记整组视频按 slide 顺序全量压入
   * （多于 1 个时编号命名），静图按页面顺序跟随，视频与静图按序号一一
   * 对应（第 i 个视频是第 i 张实况的动图）；单视频时与 r499 逐字一致。
   */
  static xhsMixedResultFromWeb(data: XhsWebData, pageUrl: string, videoUrls: string[]): ShareParseResult | null {
    if (videoUrls.length === 0) {
      return null;
    }
    for (const u of videoUrls) {
      if (!u.startsWith('http')) {
        return null;
      }
    }
    const kept: XhsWebImage[] = ShareParser.xhsKeptImages(data);
    if (kept.length === 0) {
      return null;
    }
    const result: ShareParseResult = ShareParser.xhsWebBaseResult(data, pageUrl);
    for (let i: number = 0; i < videoUrls.length; i++) {
      ShareParser.pushXhsVideoCandidate(result, videoUrls[i], videoUrls.length, i);
    }
    // r751：静图按其在 DOM 全量图中的原始序号编号，与实况视频序号对应
    const ordinals: number[] = [];
    const usedIdx: Set<number> = new Set<number>();
    for (const img of kept) {
      let ordinal: number = 0;
      for (let j: number = 0; j < data.images.length; j++) {
        if (!usedIdx.has(j) && data.images[j] === img) {
          ordinal = j + 1;
          usedIdx.add(j);
          break;
        }
      }
      ordinals.push(ordinal);
    }
    ShareParser.pushXhsImageCandidates(result, kept, ordinals);
    return result;
  }

  /** Web 提取结果的公共头：平台、落点页同源 Referer、清洗后的标题 */
  private static xhsWebBaseResult(data: XhsWebData, pageUrl: string): ShareParseResult {
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '小红书';
    result.referer = ShareParser.xhsOriginOf(pageUrl);
    const title: string = ShareParser.cleanXhsTitle(data.title);
    result.title = title.length > 0 ? title : '小红书笔记';
    return result;
  }

  /** 落点页的同源地址（scheme + host + /），抠不到退回小红书主站 */
  private static xhsOriginOf(url: string): string {
    const schemeEnd: number = url.indexOf('://');
    if (schemeEnd < 0) {
      return 'https://www.xiaohongshu.com/';
    }
    const hostEnd: number = url.indexOf('/', schemeEnd + 3);
    const origin: string = hostEnd > 0 ? url.substring(0, hostEnd) : url;
    return `${origin}/`;
  }

  /** og:title / document.title 常带站点后缀（「 - 小红书」「 - rednote」等），逐个剥掉 */
  private static cleanXhsTitle(raw: string): string {
    let t: string = raw.trim();
    const suffixes: string[] = [
      ' - 小红书 - 你的生活指南', ' - 小红书', ' - rednote', ' | 小红书', ' | rednote', '_小红书'
    ];
    for (const s of suffixes) {
      if (t.endsWith(s)) {
        t = t.substring(0, t.length - s.length).trim();
      }
    }
    return t;
  }

  // ---------------- YouTube ----------------

  /**
   * YouTube：网页里拿不到直链，改调 youtubei 播放器接口（ANDROID 客户端身份，
   * 这个客户端返回的 formats 里常有可直接下载的地址）。带 url 的格式才能用；
   * 只剩分离流时退而求其次取视频流并在标题上标（无声）。
   * r494：r492/r493 的 YouTube 账号（实验）与带会话重试已按用户决定整支
   * 删除，恢复 r491 的纯匿名口径。
   * r503：年龄受限视频改为专用提示收尾（isYoutubeAgeGate 结构化判定后
   * 抛「该视频需要年龄认证，无法解析」），其余不可播放状态仍按接口给
   * 的原因报解析失败，逐字不变。账号 / 会话路线不复活（用户已定案）。
   * r751（审查 :1686/:1762/:1780/:1792）：首页取 visitorData 失败不再
   * 中止解析（继续无 visitorData 的 player 请求）；status=OK 无逐格式直链
   * 但有有效 manifest 的响应保留作兜底；分离流兜底逐组试、优先带音频的组；
   * 全失败时按网络/HTTP/损坏/无直链/被挡状态分类计数，报错与真实原因对应，
   * 不再把一切失败都报成 SABR。
   */
  /** r585：public 供 ShareResolverRegistry 插件委托调用（行为不变） */
  static async parseYoutube(pageUrl: string): Promise<ShareParseResult> {
    const videoId: string = ShareParser.extractYoutubeId(pageUrl);
    if (videoId.length === 0) {
      throw new Error('YouTube 解析失败：无法识别视频 ID');
    }
    // r608：读 WebView 里的 YouTube 登录 Cookie（用户已在浏览页登录满龄账号），
    // 注入下面的 InnerTube player 请求——年龄门视频匿名必被 LOGIN_REQUIRED 挡下，
    // 带账号身份才有机会拿到明文 progressive 直链（yt-dlp --cookies-from-browser 同法）。
    // 读不到就传空串，行为与 r607 前逐字一致；只影响 YouTube 轨。
    let sessionCookie: string = '';
    try {
      sessionCookie = webview.WebCookieManager.fetchCookieSync('https://www.youtube.com/');
      if (sessionCookie.length === 0) {
        sessionCookie = webview.WebCookieManager.fetchCookieSync('https://m.youtube.com/');
      }
    } catch (e) {
      sessionCookie = '';
    }
    logInfo(`ShareParse youtube 登录Cookie=${sessionCookie.length > 0 ? `present(${sessionCookie.length})` : 'absent'}`);
    // r609：裸 Cookie 只证明"认得账号"，InnerTube 还要 SAPISIDHASH 授权头才认登录态——
    // WebView 播放器自己会算这个头，所以它能播、我们的 HTTP 请求却仍被判 LOGIN_REQUIRED。
    // r752：登录态判定前置——visitorData 拉取、客户端顺序、年龄门报错分层都要看它。
    const hasLoginSession: boolean = ShareParser.hasYoutubeLoginSession(sessionCookie);
    const cookieKeys: string = ShareParser.cookieKeyNames(sessionCookie);
    // r752：签名不以 hasLoginSession 为硬条件，有非空 SAPISID 就签（GPT 审查修正）
    const authHeader: string = await ShareParser.youtubeSapisidAuth(sessionCookie);
    const mwebAuthHeader: string = await ShareParser.youtubeSapisidAuth(sessionCookie, 'm');
    logInfo(`ShareParse youtube Cookie键=${cookieKeys.length > 0 ? cookieKeys : 'empty'} SAPISIDHASH=${authHeader.length > 0 ? 'ok' : 'missing'} mSAPISIDHASH=${mwebAuthHeader.length > 0 ? 'ok' : 'missing'} login=${hasLoginSession}`);

    // r340：先取 visitorData 再发 player 请求（旧客户端下线后不带 visitorData
    // 会被 FAILED_PRECONDITION 拒，配方照 yt-dlp：版本 + 首页抠 visitorData）。
    // r751：首页失败只是拿不到 visitorData，继续发 player 请求不提前判死刑。
    // r752：已登录时首页请求带登录 Cookie，拿与账号会话对齐的 visitorData
    // （匿名 visitorData 与登录 Cookie 不对齐会被降级为游客触发年龄门）；
    // 失败/未匹配转匿名兜底，未登录路径与此前逐字一致。
    let visitorData: string = '';
    if (hasLoginSession) {
      try {
        const authHomeHeaders: Record<string, string> = { 'Cookie': sessionCookie };
        const authHome: string = await ShareParser.fetchText(
          'https://www.youtube.com/', DESKTOP_UA, authHomeHeaders, true);
        const authMatch: RegExpExecArray | null = /"visitorData":"([^"]+)"/.exec(authHome);
        if (authMatch && authMatch[1]) {
          visitorData = authMatch[1];
          logInfo('ShareParse youtube 已登录首页请求成功 visitorData=ok');
        } else {
          logWarn('ShareParse youtube 已登录首页请求成功但未匹配 visitorData，转匿名兜底');
        }
      } catch (e) {
        logWarn(`ShareParse youtube 已登录首页请求失败，转匿名兜底 msg=${redactLogText((e as Error).message ?? '')}`);
      }
    }
    if (visitorData.length === 0) {
      try {
        const home: string = await ShareParser.fetchText('https://www.youtube.com/', DESKTOP_UA, undefined, true);
        const m: RegExpExecArray | null = /"visitorData":"([^"]+)"/.exec(home);
        if (m && m[1]) {
          visitorData = m[1];
          logInfo('ShareParse youtube 首页请求成功 visitorData=ok');
        } else {
          logWarn('ShareParse youtube 首页请求成功但未匹配 visitorData，继续无 visitorData 的 player 请求');
        }
      } catch (e) {
        logWarn(`ShareParse youtube 首页请求失败，继续无 visitorData 的 player 请求 msg=${redactLogText((e as Error).message ?? '')}`);
      }
    }

    // r595 多客户端回退：SABR 灰度是按视频/客户端部分下发的。ANDROID 命中灰度时
    // adaptiveFormats 全无 url（只有 initRange/indexRange/contentLength 分段元数据），
    // 换 TV/IOS/WEB 客户端通常仍拿到明文 url。ANDROID 保持第一顺位且行为不变，
    // 只有「status=OK 但无直链」才继续重试，已能解析的视频零影响。
    // r601：治本——优先找「声画同文件」的 progressive 客户端。分离流合并那条链
    // （拉音频 itag 140 → aria2 → FFmpeg）真机已连续证实必挂：视频同域名同签名能下
    // 234MB，音频却卡满 120s 连临时文件都不创建（PO token 门槛/连接挂起）。与其反复
    // 修补，不如直接下有声单文件。ANDROID_VR 是 yt-dlp 现行配方，返回 itag 18/22
    // progressive 直链且无 PO token 门槛，提到首位；VISIONOS 仍是最佳分离流兜底。
    // r602：ANDROID_VR 真机被 bot 验证拦下（Sign in to confirm you're not a bot），
    // 加入 TVHTML5_SIMPLY_EMBEDDED_PLAYER（内嵌播放器身份，bot 信誉更好），
    // 它是 yt-dlp 现行拿 itag 18/22 有声 progressive 的主力客户端之一。
    // r610：WEB_EMBEDDED 是 yt-dlp 对「UNPLAYABLE / The page needs to be reloaded」的官方
    // workaround（issue #17389）——登录态 WEB 客户端触发前端 challenge 时，内嵌播放器
    // 身份常被放行。排在 WEB 前，紧跟已带登录态的 MWEB 之后。
    // r752：未登录顺序逐字不变；已登录把能带 Cookie 的网页客户端提到最前，
    // 只有它们注入登录凭证，原生客户端随后匿名兜底。
    const anonymousProfiles: string[] = ['ANDROID_VR', 'MWEB', 'WEB_EMBEDDED', 'ANDROID', 'VISIONOS', 'IOS', 'TV', 'WEB'];
    let profiles: string[] = anonymousProfiles;
    if (hasLoginSession) {
      // r755：已登录补 TV_AUTH（TVHTML5 原生支持 Cookie+SAPISIDHASH+www Origin/Referer），
      // 匿名兜底逐字不变，WEB/MWEB/WEB_EMBEDDED 去重过滤不变，TV_AUTH 与匿名 TV 并存允许。
      profiles = ['WEB', 'MWEB', 'WEB_EMBEDDED', 'TV_AUTH', 'ANDROID_VR_AUTH', 'IOS_AUTH'];
      for (const p of anonymousProfiles) {
        if (p !== 'WEB' && p !== 'MWEB' && p !== 'WEB_EMBEDDED') {
          profiles.push(p);
        }
      }
    }
    let firstReason: string = '';
    let sawAgeGate: boolean = false;
    let sawBotGate: boolean = false;
    // 两阶段：阶段 1 只要 progressive 有声直链；阶段 2 退回任意直链（分离流）。
    // 收集所有 status=OK 且有直链的结果，阶段 1 无 progressive 时逐组退回。
    const fallbackDatas: Record<string, Object>[] = [];
    const fallbackProfiles: string[] = [];
    // r751：manifest-only 响应保留首个作最后兜底（:1762）
    let manifestData: Record<string, Object> | null = null;
    let manifestProfile: string = '';
    // r751：失败分类计数（:1792），报错时与真实原因对应
    let networkCount: number = 0;
    let httpCount: number = 0;
    let brokenCount: number = 0;
    let okNoUrlCount: number = 0;
    let firstHttp: number = 0;
    let firstStatus: string = '';
    for (const profile of profiles) {
      // r752：SAPISIDHASH 与 Origin 同源，MWEB 用按 m.youtube.com 算的那份
      const profileAuth: string = profile === 'MWEB' ? mwebAuthHeader : authHeader;
      const outcome: YoutubePlayerOutcome = await ShareParser.youtubePlayerRequest(
        profile, videoId, visitorData, sessionCookie, profileAuth);
      if (outcome.httpCode === 0) {
        networkCount++;
        logWarn(`ShareParse youtube[${profile}] player 网络异常 msg=${redactLogText(outcome.errorMsg)}`);
        continue;
      }
      if (outcome.httpCode !== 200) {
        httpCount++;
        if (firstHttp === 0) {
          firstHttp = outcome.httpCode;
        }
        logWarn(`ShareParse youtube[${profile}] player HTTP 请求失败 http=${outcome.httpCode}`);
        continue;
      }
      if (!outcome.data || outcome.status.trim().length === 0) {
        brokenCount++;
        logWarn(`ShareParse youtube[${profile}] player 响应损坏 http=200 data=${outcome.data !== null} status=${outcome.status}`);
        continue;
      }
      const data: Record<string, Object> = outcome.data;
      const ps: Record<string, Object> | null = recOf(data['playabilityStatus']);
      const status: string = outcome.status;
      const reason: string = ps ? strOf(ps['reason']) : '';
      // r596：不可播放不再立即抛错退出——记录信号后继续试下一个客户端，
      // 否则 TV 的 bot 验证会中断 IOS/WEB 的回退机会。
      if (status !== 'OK') {
        if (firstStatus.length === 0) {
          firstStatus = status;
        }
        // 只打 status + reason，避免把整个 errorScreen 刷屏
        logWarn(`ShareParse youtube[${profile}] playability status=${status} reason=${reason}`);
        if (firstReason.length === 0 && reason.length > 0) {
          firstReason = reason;
        }
        if (ShareParser.isYoutubeAgeGate(ps)) {
          sawAgeGate = true;
          logWarn(`ShareParse youtube[${profile}] 判为真年龄门，继续试其他客户端`);
        } else if (ShareParser.isYoutubeBotGate(ps)) {
          sawBotGate = true;
          logWarn(`ShareParse youtube[${profile}] 判为 bot 验证（非年龄门），继续试其他客户端`);
        }
        continue;
      }
      // status=OK 但全无逐格式直链：有有效 manifest 就保留兜底（:1762），
      // 缺 streamingData 算响应损坏，其余才算真无直链（疑似 SABR）
      if (!outcome.hasUrl) {
        const sd: Record<string, Object> | null = recOf(data['streamingData']);
        if (!sd) {
          brokenCount++;
          logWarn(`ShareParse youtube[${profile}] status=OK 但缺少 streamingData，换下一个客户端`);
          continue;
        }
        const manifest: YoutubeManifestPick = ShareParser.pickYoutubeManifest(sd);
        if (manifest.url.length > 0) {
          if (!manifestData) {
            manifestData = data;
            manifestProfile = profile;
          }
          logInfo(`ShareParse youtube[${profile}] 无逐格式直链但存在有效 ${manifest.isDash ? 'DASH' : 'HLS'} manifest，保留兜底并继续尝试`);
          continue;
        }
        okNoUrlCount++;
        ShareParser.logYoutubeNoUrlDiagnostic(sd);
        logWarn(`ShareParse youtube[${profile}] status=OK 但无直链及有效 manifest，换下一个客户端`);
        continue;
      }
      const sd: Record<string, Object> | null = recOf(data['streamingData']);
      const fmtArr: Object[] | null = sd ? arrOf(sd['formats']) : null;
      const adpArr: Object[] | null = sd ? arrOf(sd['adaptiveFormats']) : null;
      logInfo(`[YT]客户端 profile=${profile} formats=${fmtArr ? fmtArr.length : 0} ` +
        `adaptive=${adpArr ? adpArr.length : 0} hasProgressive=${outcome.hasProgressive}`);
      // r601：有 progressive 有声直链 → 立刻采用（声画同文件，无需合并）
      // r754：不再见 progressive 立即采用——先组装候选（含 adaptive
      // 多档）并探活最高档直链（+音频轨），可下载才采用；403 的
      // 客户端（WEB/MWEB n 参数链）暂存兜底、继续试下一家
      // （ANDROID_VR/IOS adaptive 免 pot 实测 Range 206）。
      try {
        const built: ShareParseResult =
          ShareParser.youtubeResultFromData(data, profile, sessionCookie);
        if (built.candidates.length > 0) {
          const probeOk: boolean =
            await ShareParser.youtubeProbeCandidate(built.candidates[0]);
          if (probeOk) {
            logInfo(`ShareParse youtube[${profile}] 探活通过，采用该客户端候选 ${built.candidates.length} 条`);
            built.youtubeLogin = hasLoginSession;
            return built;
          }
          logWarn(`ShareParse youtube[${profile}] 直链探活失败，暂存兜底继续试下一客户端`);
        }
      } catch (e) {
        logWarn(`ShareParse youtube[${profile}] 候选组装失败 msg=${redactLogText((e as Error).message ?? '')}`);
      }
      fallbackDatas.push(data);
      fallbackProfiles.push(profile);
    }
    // 阶段 2：所有客户端都无 progressive，逐组试分离流（:1780）——
    // 带音频的组优先，组装失败/候选为空继续下一组，全无声才退回首个无声组
    if (fallbackDatas.length > 0) {
      logWarn(`ShareParse youtube 无客户端返回有声 progressive，退回分离流合并: ${fallbackProfiles.join(',')}`);
      let silentResult: ShareParseResult | null = null;
      let silentProfile: string = '';
      for (let i: number = 0; i < fallbackDatas.length; i++) {
        try {
          const result: ShareParseResult = ShareParser.youtubeResultFromData(fallbackDatas[i], fallbackProfiles[i], sessionCookie);
          if (result.candidates.length > 0) {
            let hasAudio: boolean = false;
            for (const cand of result.candidates) {
              if (cand.audioUrl.length > 0) {
                hasAudio = true;
                break;
              }
            }
            if (hasAudio) {
              logWarn(`ShareParse youtube[${fallbackProfiles[i]}] 分离流兜底成功（带音频），候选 ${result.candidates.length} 条`);
              // r756：探活全失败的兜底不得冒充成功，标记后会话层转 Web 录制
              result.youtubeProbeFailed = true;
              result.youtubeLogin = hasLoginSession;
              return result;
            }
            if (!silentResult) {
              silentResult = result;
              silentProfile = fallbackProfiles[i];
            }
            logWarn(`ShareParse youtube[${fallbackProfiles[i]}] 分离流无音频，暂存继续找有声组`);
          } else {
            logWarn(`ShareParse youtube[${fallbackProfiles[i]}] 分离流候选为空，继续尝试`);
          }
        } catch (e) {
          logWarn(`ShareParse youtube[${fallbackProfiles[i]}] 分离流组装失败: ${redactLogText((e as Error).message ?? '')}`);
        }
      }
      if (silentResult) {
        logWarn(`ShareParse youtube[${silentProfile}] 无有声组，退回首个无声分离流`);
        silentResult.youtubeProbeFailed = true;
        silentResult.youtubeLogin = hasLoginSession;
        return silentResult;
      }
      logWarn(`ShareParse youtube 分离流兜底全部失败，共 ${fallbackDatas.length} 组，继续检查 manifest`);
    }
    // r751：manifest-only 兜底（:1762）
    if (manifestData) {
      logWarn(`ShareParse youtube 无 progressive 及分离流直链，退回 manifest: ${manifestProfile}`);
      return ShareParser.youtubeResultFromData(manifestData, manifestProfile, sessionCookie);
    }
    // r751：全部失败分类报错（:1792）——年龄门/bot/接口原因优先，
    // 其次真无直链才报 SABR，被挡状态报状态，网络/HTTP/损坏按计数报
    logWarn(`ShareParse youtube 全部客户端失败 total=${profiles.length} network=${networkCount} ` +
      `http=${httpCount} firstHttp=${firstHttp} broken=${brokenCount} ` +
      `okNoUrl=${okNoUrlCount} blockedStatus=${firstStatus}`);
    if (sawAgeGate) {
      // r752：年龄门报错分层——未登录提示先登录，已登录提示账号未过年龄验证
      if (hasLoginSession) {
        throw new Error('该视频受年龄限制，当前登录账号未通过年龄验证（需满 18 岁），无法解析');
      }
      logLoginHint(LOGIN_HINT_YOUTUBE_AGE);
      throw new Error(LOGIN_HINT_YOUTUBE_AGE);
    }
    if (sawBotGate) {
      throw new Error('该视频触发了 YouTube 的登录验证（疑似机器人检测），可尝试更换网络或登录后再解析');
    }
    if (firstReason.length > 0) {
      throw new Error(`YouTube 解析失败：${firstReason}`);
    }
    if (okNoUrlCount > 0) {
      throw new Error('YouTube 未返回可直接下载的地址（可能使用了 SABR 流或其他暂不支持的传输方式）');
    }
    if (firstStatus.length > 0) {
      throw new Error(`YouTube 解析失败：视频暂不可播放（状态：${firstStatus}）`);
    }
    if (networkCount === profiles.length) {
      throw new Error('无法连接 YouTube 播放服务器（网络超时或连接失败），请检查网络/代理/VPN 后重试');
    }
    if (httpCount === profiles.length) {
      throw new Error(`YouTube 播放接口请求失败（HTTP ${firstHttp}），请稍后重试`);
    }
    if (brokenCount === profiles.length) {
      throw new Error('YouTube 播放接口返回的数据损坏或格式异常，请稍后重试');
    }
    const parts: string[] = [];
    if (networkCount > 0) {
      parts.push(`网络异常 ${networkCount} 次`);
    }
    if (httpCount > 0) {
      parts.push(`HTTP 失败 ${httpCount} 次（首个状态码 ${firstHttp}）`);
    }
    if (brokenCount > 0) {
      parts.push(`响应数据异常 ${brokenCount} 次`);
    }
    if (parts.length > 0) {
      throw new Error(`YouTube 播放接口请求失败：${parts.join('，')}，请稍后重试`);
    }
    throw new Error('YouTube 解析失败：未获取到有效的播放响应，请稍后重试');
  }

  /** r609：只列 Cookie 键名用于诊断（绝不打值），确认 SAPISID 是否被取到 */
  private static cookieKeyNames(cookie: string): string {
    if (cookie.length === 0) {
      return '';
    }
    const names: string[] = [];
    for (const part of cookie.split(';')) {
      const idx: number = part.indexOf('=');
      if (idx > 0) {
        names.push(part.substring(0, idx).trim());
      }
    }
    return names.join(',');
  }

  /**
   * r752：判断 WebView Cookie 是否为可用登录会话（稳妥口径）：LOGIN_INFO 与
   * SAPISID（或 __Secure-3PAPISID）必须同时存在——只有 LOGIN_INFO 多为过期残留，
   * 只有 SAPISID 缺会话凭据。只看键名，不取值、不落日志。
   */
  /** r756：会话层转 Web 录制前现读登录态（只判键名，不取值不落日志） */
  static youtubeLoginPresent(): boolean {
    try {
      let cookie: string = webview.WebCookieManager.fetchCookieSync('https://www.youtube.com/');
      if (cookie.length === 0) {
        cookie = webview.WebCookieManager.fetchCookieSync('https://m.youtube.com/');
      }
      return ShareParser.hasYoutubeLoginSession(cookie);
    } catch (e) {
      return false;
    }
  }

  private static hasYoutubeLoginSession(cookie: string): boolean {
    if (cookie.length === 0) {
      return false;
    }
    let hasLoginInfo: boolean = false;
    let hasSapisid: boolean = false;
    for (const part of cookie.split(';')) {
      const idx: number = part.indexOf('=');
      if (idx <= 0) {
        continue;
      }
      const key: string = part.substring(0, idx).trim();
      if (part.substring(idx + 1).trim().length === 0) {
        continue;
      }
      if (key === 'LOGIN_INFO') {
        hasLoginInfo = true;
      } else if (key === 'SAPISID' || key === '__Secure-3PAPISID') {
        hasSapisid = true;
      }
    }
    return hasLoginInfo && hasSapisid;
  }

  /**
   * r752：origin 默认 'www'（WEB/WEB_EMBEDDED 用），'m' 供 MWEB——SAPISIDHASH 里的
   * origin 必须与请求头 Origin 同源，否则 hash 校验失败被当未登录。
   */
  /**
   * r609：按 yt-dlp 配方从登录 Cookie 算 SAPISIDHASH 授权头。
   * 格式：SAPISIDHASH <unix秒>_<sha1("<秒> <SAPISID> https://www.youtube.com")>
   * 没有 SAPISID 就返回空串（调用方行为与 r608 前一致）。
   */
  private static async youtubeSapisidAuth(cookie: string, origin: string = 'www'): Promise<string> {
    if (cookie.length === 0) {
      return '';
    }
    let sapisid: string = '';
    for (const part of cookie.split(';')) {
      const idx: number = part.indexOf('=');
      if (idx > 0 && part.substring(0, idx).trim() === 'SAPISID') {
        sapisid = part.substring(idx + 1).trim();
        break;
      }
    }
    if (sapisid.length === 0) {
      return '';
    }
    const stamp: number = Math.floor(Date.now() / 1000);
    const raw: string = `${stamp} ${sapisid} https://${origin}.youtube.com`;
    try {
      const digest: string = await HashUtil.sha1Text(raw);
      return `SAPISIDHASH ${stamp}_${digest}`;
    } catch (e) {
      return '';
    }
  }

  /**
   * r595：按客户端档案发一次 player 请求。
   * 各客户端的 context 字段不同（ANDROID 带 androidSdkVersion，TV/WEB 用桌面/移动 UA），
   * 统一用 INNERTUBE_KEY + visitorData，逐格式检测明文 url 供回退判定。
   */
  /**
   * r754：直链探活——带候选同口径身份（UA/Origin/Referer/Cookie）发
   * Range bytes=0-1023，200/206 才算可下载。WEB/MWEB 的 n 参数链
   * 解析能过但下载全 403（真机实证），靠探活在解析期就换客户端，
   * 而不是把必失败的候选交给用户。音频轨一并探（分离流合并前提）。
   */
  private static async youtubeProbeCandidate(cand: ShareCandidate): Promise<boolean> {
    const videoOk: boolean = await ShareParser.youtubeProbeUrl(cand, cand.url);
    if (!videoOk) {
      return false;
    }
    if (cand.audioUrl.length > 0) {
      return ShareParser.youtubeProbeUrl(cand, cand.audioUrl);
    }
    return true;
  }

  private static async youtubeProbeUrl(cand: ShareCandidate, url: string): Promise<boolean> {
    const headers: Record<string, string> = { 'Range': 'bytes=0-1023' };
    let ua: string = DESKTOP_UA;
    if (cand.headers.length > 0) {
      try {
        const rec: Record<string, Object> | null = recOf(JSON.parse(cand.headers));
        if (rec) {
          for (const k of Object.keys(rec)) {
            const v: string = strOf(rec[k]);
            if (v.length === 0) {
              continue;
            }
            if (k.toLowerCase() === 'user-agent') {
              ua = v;
            } else {
              headers[k] = v;
            }
          }
        }
      } catch (e) {
        // 头解析失败按桌面 UA 探，探活失败只影响客户端选择不拦解析
      }
    }
    if (cand.referer.length > 0) {
      headers['Referer'] = cand.referer;
    }
    if (cand.cookies.length > 0) {
      headers['Cookie'] = cand.cookies;
    }
    try {
      const r: HttpTextResult = await ShareParser.requestText(
        url, http.RequestMethod.GET, ua, headers, null, 3, true, 6000);
      logInfo(`ShareParse youtube 直链探活 code=${r.code} ok=${r.code === 200 || r.code === 206}`);
      return r.code === 200 || r.code === 206;
    } catch (e) {
      logWarn(`ShareParse youtube 直链探活异常 msg=${redactLogText((e as Error).message ?? '')}`);
      return false;
    }
  }

  private static async youtubePlayerRequest(
    profile: string, videoId: string, visitorData: string, cookie: string = '',
    auth: string = ''): Promise<YoutubePlayerOutcome> {
    // r754：*_AUTH 是带登录 Cookie 的原生客户端变体（年龄门兜底），
    // context/UA 按基名取，凭证注入按网页客户端口径
    const baseProfile: string = profile.endsWith('_AUTH')
      ? profile.substring(0, profile.length - 5) : profile;
    const client: Record<string, Object> = ShareParser.youtubeClientFor(baseProfile, visitorData);
    // r755：仅 *_AUTH 把 visitorData 同步进 context.client（含 TV_AUTH，基名 TV），
    // 匿名 VR/IOS context 不变。
    if (profile.endsWith('_AUTH') && visitorData.length > 0) {
      client['visitorData'] = visitorData;
    }
    const ua: string = ShareParser.youtubeUaFor(baseProfile);
    const contextRec: Record<string, Object> = { 'client': client };
    // r610：web_embedded 变体必须在 context 注入 thirdParty.embedUrl（yt-dlp _fix_embedded_ytcfg）
    if (profile === 'WEB_EMBEDDED') {
      const thirdParty: Record<string, Object> = { 'embedUrl': 'https://www.reddit.com/' };
      contextRec['thirdParty'] = thirdParty;
    }
    const cpc: Record<string, Object> = { 'vis': 0, 'splay': false };
    const pbc: Record<string, Object> = { 'contentPlaybackContext': cpc };
    const payload: Record<string, Object> = {
      'context': contextRec,
      'videoId': videoId,
      'playbackContext': pbc,
      'racyCheckOk': true,
      'contentCheckOk': true
    };
    // r597：VISIONOS 客户端需带 X-Goog-Visitor-Id（值即 visitorData），
    // tunebox 2026-10 实测这是它返回明文 url 且无 PO-token 门槛的必要条件。
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (baseProfile === 'VISIONOS' && visitorData.length > 0) {
      headers['X-Goog-Visitor-Id'] = visitorData;
    }
    // r601：ANDROID_VR 需带 X-YouTube-Client-Name=28 / Version，否则被判为非法客户端。
    if (baseProfile === 'ANDROID_VR') {
      headers['X-YouTube-Client-Name'] = '28';
      headers['X-YouTube-Client-Version'] = '1.65.10';
    }
    // r754：IOS=5 / ANDROID=3 同样带 client 名/版本头（本地对照实测口径）
    if (baseProfile === 'IOS') {
      headers['X-YouTube-Client-Name'] = '5';
      headers['X-YouTube-Client-Version'] = '21.02.3';
    }
    if (baseProfile === 'ANDROID') {
      headers['X-YouTube-Client-Name'] = '3';
      headers['X-YouTube-Client-Version'] = '21.02.35';
    }
    // r610：WEB_EMBEDDED 的 clientName 数字是 56，带对应头避免被判非法客户端
    if (profile === 'WEB_EMBEDDED') {
      headers['X-YouTube-Client-Name'] = '56';
      headers['X-YouTube-Client-Version'] = '2.20260708.00.00';
    }
    // r608：带 WebView 登录 Cookie 以账号身份请求 player API，突破年龄门。
    // 同时带 X-Goog-Visitor-Id 让访客上下文与 Cookie 对齐（有 visitorData 时才发）。
    // r752：凭证只给网页客户端——原生客户端（ANDROID_VR/ANDROID/VISIONOS/IOS/TV）
    // 不带网页 Cookie 与 Authorization，避免被 YouTube 判成伪造客户端。
    // r755：网页档=WEB/MWEB/WEB_EMBEDDED/TV_AUTH；原生 *_AUTH 不算网页档。
    const isWebProfile: boolean = profile === 'WEB' || profile === 'MWEB' ||
      profile === 'WEB_EMBEDDED' || profile === 'TV_AUTH';
    const isNativeAuth: boolean = profile === 'ANDROID_VR_AUTH' ||
      profile === 'IOS_AUTH';
    if (isWebProfile && cookie.length > 0) {
      headers['Cookie'] = cookie;
      if (visitorData.length > 0) {
        headers['X-Goog-Visitor-Id'] = visitorData;
      }
    }
    // r609：登录态三件套——yt-dlp 用登录 Cookie 请求 player API 的标准做法。
    // 光有裸 Cookie 会被当"未登录"挡年龄门；必须补 SAPISIDHASH 授权头 +
    // X-Goog-AuthUser，且浏览器客户端的 Origin/Referer 要与 Cookie 域一致。
    if (isNativeAuth) {
      // r755：原生 *_AUTH 剥离网页头，不发 Origin/Referer/Authorization/X-Goog-AuthUser，
      // 只保留 Cookie 与 X-Goog-Visitor-Id。
      if (cookie.length > 0) {
        headers['Cookie'] = cookie;
      }
      if (visitorData.length > 0) {
        headers['X-Goog-Visitor-Id'] = visitorData;
      }
    }
    if (isWebProfile && auth.length > 0) {
      headers['Authorization'] = auth;
      headers['X-Goog-AuthUser'] = '0';
    }
    if (isWebProfile && cookie.length > 0) {
      // r610：WEB_EMBEDDED 的 HTTP Origin 必须与 SAPISIDHASH 计算时用的 origin 一致
      // （youtubeSapisidAuth 固定用 https://www.youtube.com），否则 hash 校验失败。
      const origin: string = profile === 'MWEB'
        ? 'https://m.youtube.com' : 'https://www.youtube.com';
      headers['Origin'] = origin;
      headers['Referer'] = origin + '/';
    }
    let resp: HttpTextResult;
    try {
      resp = await ShareParser.requestText(
        `https://www.youtube.com/youtubei/v1/player?key=${YOUTUBE_INNERTUBE_KEY}`,
        http.RequestMethod.POST, ua,
        headers, JSON.stringify(payload), 0, true);
    } catch (e) {
      const out: YoutubePlayerOutcome = {
        data: null, status: '', hasUrl: false, hasProgressive: false, httpCode: 0,
        errorMsg: (e as Error).message ?? ''
      };
      return out;
    }
    const out: YoutubePlayerOutcome = {
      data: null, status: '', hasUrl: false, hasProgressive: false, httpCode: resp.code,
      errorMsg: ''
    };
    if (resp.code !== 200) {
      // r755：非 200 只记白名单字段 error.status/code（短枚举），不记自由文本
      // error.message（GPT 审查：服务端文本可能回显凭证），outcome 结构不变。
      let errStatus: string = '';
      let errCode: number = 0;
      try {
        const root: Record<string, Object> | null = recOf(JSON.parse(resp.body));
        const errRec: Record<string, Object> | null = root ? recOf(root['error']) : null;
        if (errRec) {
          const st: string = strOf(errRec['status']);
          if (/^[A-Za-z0-9_.-]{1,32}$/.test(st)) {
            errStatus = st;
          }
          errCode = numOf(errRec['code']);
        }
      } catch (e) {
        errStatus = '';
        errCode = 0;
      }
      if (errStatus.length > 0 || errCode !== 0) {
        logWarn(`ShareParse youtube[${profile}] player 非200 status=${errStatus} code=${errCode}`);
      }
      return out;
    }
    let data: Record<string, Object> | null = null;
    try {
      data = recOf(JSON.parse(resp.body));
    } catch (e) {
      return out;
    }
    if (!data) {
      return out;
    }
    const ps: Record<string, Object> | null = recOf(data['playabilityStatus']);
    out.data = data;
    out.status = ps ? strOf(ps['status']) : '';
    const sdForCheck: Record<string, Object> | null = recOf(data['streamingData']);
    out.hasUrl = formatsHaveUrl(sdForCheck);
    out.hasProgressive = formatsHaveProgressive(sdForCheck);
    return out;
  }

  /** r595/r597：各客户端 context.client 配方（版本取 yt-dlp/NewPipe 现行值） */
  private static youtubeClientFor(profile: string, visitorData: string): Record<string, Object> {
    if (profile === 'ANDROID_VR') {
      // r601：yt-dlp 现行 ANDROID_VR 配方——返回 itag 18/22 progressive（声画同文件），
      // 无 PO token 门槛，是当前拿有声单文件最稳的客户端。
      // r754：钉 1.65.10（本地对照实测 adaptive 全档明文直链、无 n/pot、
      // Range 206；更高版本可能只给 SABR）。device 字段按实测口径补齐。
      return {
        'clientName': 'ANDROID_VR',
        'clientVersion': '1.65.10',
        'deviceMake': 'Oculus',
        'deviceModel': 'Quest 3',
        'androidSdkVersion': 32,
        'osName': 'Android',
        'osVersion': '12L',
        'hl': 'en', 'gl': 'US'
      };
    }
    if (profile === 'MWEB') {
      // r603：yt-dlp 现行移动网页客户端，部分视频会给 itag 18/22 progressive，
      // bot 信誉与 VR/内嵌不同，是拿有声单文件的另一机会。
      const c: Record<string, Object> = {
        'clientName': 'MWEB',
        'clientVersion': '2.20250311.01.00',
        'hl': 'en', 'gl': 'US'
      };
      if (visitorData.length > 0) {
        c['visitorData'] = visitorData;
      }
      return c;
    }
    if (profile === 'VISIONOS') {
      // r597：当前 yt-dlp 默认客户端，明文 url / 无 cipher / 无 PO token / 整文件可下。
      // 配方实测自 tunebox 2026-10（osVersion 是移动目标，失效需更新版本号）。
      const c: Record<string, Object> = {
        'clientName': 'VISIONOS',
        'clientVersion': '1.02',
        'deviceMake': 'Apple',
        'deviceModel': 'RealityDevice14,1',
        'osName': 'visionOS',
        'osVersion': '25.6.0.23O471',
        'platform': 'MOBILE',
        'hl': 'en', 'gl': 'US'
      };
      if (visitorData.length > 0) {
        c['visitorData'] = visitorData;
      }
      return c;
    }
    if (profile === 'TV') {
      return {
        'clientName': 'TVHTML5',
        'clientVersion': '7.20250316.18.00',
        'hl': 'en', 'gl': 'US'
      };
    }
    if (profile === 'IOS') {
      const c: Record<string, Object> = {
        'clientName': 'IOS',
        'clientVersion': '21.02.3',
        'deviceMake': 'Apple',
        'deviceModel': 'iPhone16,2',
        'osName': 'iOS',
        'osVersion': '18.3.2.22D82',
        'hl': 'en', 'gl': 'US'
      };
      return c;
    }
    if (profile === 'WEB') {
      const c: Record<string, Object> = {
        'clientName': 'WEB',
        'clientVersion': '2.20250312.04.00',
        'hl': 'en', 'gl': 'US'
      };
      if (visitorData.length > 0) {
        c['visitorData'] = visitorData;
      }
      return c;
    }
    if (profile === 'WEB_EMBEDDED') {
      // r610：yt-dlp web_embedded 配方——登录态 WEB 触发「page needs to be reloaded」
      // challenge 时的官方 workaround。thirdParty.embedUrl 在 request 里注入 context。
      const c: Record<string, Object> = {
        'clientName': 'WEB_EMBEDDED_PLAYER',
        'clientVersion': '2.20260708.00.00',
        'hl': 'en', 'gl': 'US'
      };
      if (visitorData.length > 0) {
        c['visitorData'] = visitorData;
      }
      return c;
    }
    // ANDROID（默认，保持原行为）
    const c: Record<string, Object> = {
      'clientName': 'ANDROID',
      'clientVersion': '21.02.35',
      'androidSdkVersion': 30,
      'osName': 'Android',
      'osVersion': '11',
      'hl': 'en', 'gl': 'US'
    };
    if (visitorData.length > 0) {
      c['visitorData'] = visitorData;
    }
    return c;
  }

  /** r595/r597：各客户端请求 UA */
  private static youtubeUaFor(profile: string): string {
    if (profile === 'ANDROID_VR') {
      return 'com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip';
    }
    if (profile === 'MWEB') {
      return 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';
    }
    if (profile === 'VISIONOS') {
      // tunebox 实测：VISIONOS 的 /player 用浏览器 UA 即可，无需 X-YouTube-Client-* 头
      return DESKTOP_UA;
    }
    if (profile === 'IOS') {
      return 'com.google.ios.youtube/21.02.3 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)';
    }
    if (profile === 'TV') {
      return 'Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version';
    }
    if (profile === 'WEB') {
      return DESKTOP_UA;
    }
    if (profile === 'WEB_EMBEDDED') {
      // r610：yt-dlp web_embedded 客户端定义里指定的 Safari UA
      return 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.5 Safari/605.1.15,gzip(gfe)';
    }
    return YOUTUBE_ANDROID_UA;
  }

  /**
   * r503：playabilityStatus 是否为年龄门（结构化判定，只认接口字段，
   * 不对本端报错文案做模糊匹配）：status=LOGIN_REQUIRED，或 reason /
   * subreason / 播放器错误屏文案明确是年龄确认类（含 "confirm your age"）。
   */
  private static isYoutubeAgeGate(ps: Record<string, Object> | null): boolean {
    if (!ps) {
      return false;
    }
    // r596：LOGIN_REQUIRED 有三种来源——真年龄门、bot 验证（"not a bot"）、
    // 通用登录墙。旧版把 LOGIN_REQUIRED 一律判年龄门，导致 bot 验证误报
    // 「需要年龄认证」。改为：只有出现明确年龄门特征才返回 true。
    const texts: string[] = [];
    texts.push(strOf(ps['reason']));
    texts.push(ShareParser.renderedText(ps['subreason']));
    const screen: Record<string, Object> | null = recOf(ps['errorScreen']);
    const renderer: Record<string, Object> | null =
      screen ? recOf(screen['playerErrorMessageRenderer']) : null;
    if (renderer) {
      texts.push(ShareParser.renderedText(renderer['reason']));
      texts.push(ShareParser.renderedText(renderer['subreason']));
    }
    // 真年龄门的结构化特征：confirmDialogRenderer / desktopLegacyAgeGateReason
    if (screen && (recOf(screen['confirmDialogRenderer']) !== null ||
        numOf(screen['desktopLegacyAgeGateReason']) > 0 || numOf(ps['desktopLegacyAgeGateReason']) > 0)) {
      return true;
    }
    for (const t of texts) {
      const low: string = t.toLowerCase();
      if (low.indexOf('confirm your age') >= 0 ||
        low.indexOf('inappropriate for some users') >= 0 ||
        low.indexOf('age-restricted') >= 0) {
        return true;
      }
      // bot 验证明确排除，不当年龄门
      if (low.indexOf('not a bot') >= 0) {
        return false;
      }
    }
    return false;
  }

  /** r596：YouTube 的反爬登录验证（Sign in to confirm you're not a bot） */
  private static isYoutubeBotGate(ps: Record<string, Object> | null): boolean {
    if (!ps) {
      return false;
    }
    const texts: string[] = [];
    texts.push(strOf(ps['reason']));
    texts.push(ShareParser.renderedText(ps['subreason']));
    const screen: Record<string, Object> | null = recOf(ps['errorScreen']);
    const renderer: Record<string, Object> | null =
      screen ? recOf(screen['playerErrorMessageRenderer']) : null;
    if (renderer) {
      texts.push(ShareParser.renderedText(renderer['reason']));
    }
    for (const t of texts) {
      if (t.toLowerCase().indexOf('not a bot') >= 0) {
        return true;
      }
    }
    return false;
  }

  /** youtubei 富文本节点（string / {simpleText} / {runs:[{text}]}) → 纯文本 */
  private static renderedText(node: Object | undefined): string {
    if (node === undefined || node === null) {
      return '';
    }
    if (typeof node === 'string') {
      return node as string;
    }
    const rec: Record<string, Object> | null = recOf(node);
    if (!rec) {
      return '';
    }
    const simple: string = strOf(rec['simpleText']);
    if (simple.length > 0) {
      return simple;
    }
    const runs: Object[] | null = arrOf(rec['runs']);
    if (!runs) {
      return '';
    }
    let out: string = '';
    for (const r of runs) {
      const rr: Record<string, Object> | null = recOf(r);
      if (rr) {
        out += strOf(rr['text']);
      }
    }
    return out;
  }

  /**
   * r593 诊断（只记日志、不改解析行为）：YouTube 挑不到直链时，把 streamingData
   * 结构打出来，区分两种根因——
   *   (A) 接口没给流数据（formats/adaptive 都空，sd 缺失或空）；
   *   (B) 格式都在但地址是 signatureCipher 加密串（明文 url 全空、需 decipher）。
   * 下次真机解析失败看这一行即可确诊，不必再靠猜。
   */
  private static logYoutubeNoUrlDiagnostic(sd: Record<string, Object> | null): void {
    if (!sd) {
      logWarn('ShareParse youtube 无直链诊断: streamingData 缺失');
      return;
    }
    const fmtArr: Object[] = arrOf(sd['formats']) ?? [];
    const adpArr: Object[] = arrOf(sd['adaptiveFormats']) ?? [];
    let plainUrl: number = 0;
    let cipherUrl: number = 0;
    let sampleCipher: string = '';
    const countOne = (arr: Object[]): void => {
      for (const node of arr) {
        const f: Record<string, Object> | null = recOf(node);
        if (!f) {
          continue;
        }
        if (strOf(f['url']).length > 0) {
          plainUrl++;
        }
        const cipher: string = strOf(f['signatureCipher']);
        if (cipher.length > 0) {
          cipherUrl++;
          if (sampleCipher.length === 0) {
            sampleCipher = cipher.length > 120 ? cipher.substring(0, 120) : cipher;
          }
        }
      }
    };
    countOne(fmtArr);
    countOne(adpArr);
    logWarn(`ShareParse youtube 无直链诊断: formats=${fmtArr.length} adaptive=${adpArr.length} 明文url=${plainUrl} 签名cipher=${cipherUrl} 样本=${sampleCipher}`);
    // r594 字段级诊断：打印 streamingData 顶层 key 与前两个格式对象的字段名，
    // 一次区分「响应被裁剪（对象里压根没有 url 字段）」与「层级取错（字段藏在子对象）」。
    const sdKeys: string = Object.keys(sd).join(',');
    const hls: string = strOf(sd['hlsManifestUrl']);
    const dash: string = strOf(sd['dashManifestUrl']);
    logWarn(`ShareParse youtube 结构诊断: streamingData keys=${sdKeys} hls=${hls.length > 0} dash=${dash.length > 0}`);
    const probe: Object[] = adpArr.length > 0 ? adpArr : fmtArr;
    const sampleParts: string[] = [];
    for (let i = 0; i < probe.length && i < 2; i++) {
      const f: Record<string, Object> | null = recOf(probe[i]);
      if (f) {
        sampleParts.push(`[${i}]{${Object.keys(f).join(',')}}`);
      }
    }
    logWarn(`ShareParse youtube 格式字段: ${sampleParts.length > 0 ? sampleParts.join(' | ') : '无格式对象'}`);
  }

  /**
   * r594/r751：逐格式 URL 全空时，尝试 streamingData 自带的 HLS/DASH manifest 兜底
   * （审查 :2333）：类型由来源字段决定（hlsManifestUrl=HLS、dashManifestUrl=DASH），
   * 不看 URL 里有没有 .mpd 子串；地址先 trim 并严格校验 http(s) 主机形态，
   * HLS 优先。YouTube 对部分客户端只给 manifest 而不给逐格式 url，
   * 这条分支原本必然失败，兜底成功是纯增益，不影响正常逐格式解析。
   */
  private static pickYoutubeManifest(sd: Record<string, Object> | null): YoutubeManifestPick {
    const empty: YoutubeManifestPick = { url: '', isDash: false };
    if (!sd) {
      return empty;
    }
    const valid: RegExp = /^https?:\/\/[a-z0-9-]+(?:\.[a-z0-9-]+)*(?::[0-9]+)?(?:[/?#][^\s]*)?$/i;
    const hls: string = strOf(sd['hlsManifestUrl']).trim();
    if (valid.test(hls)) {
      const pick: YoutubeManifestPick = { url: hls, isDash: false };
      return pick;
    }
    const dash: string = strOf(sd['dashManifestUrl']).trim();
    if (valid.test(dash)) {
      const pick: YoutubeManifestPick = { url: dash, isDash: true };
      return pick;
    }
    return empty;
  }

  /**
   * r605：YouTube 播放页 WebView 登录态抠流——页面脚本读 window.ytInitialPlayerResponse
   * （用户已在浏览器登录且账号满龄时它含完整 streamingData），把 JSON 交给既有组装逻辑。
   * 供解析弹窗的 YouTube Web 轨调用，复用 progressive / 分离流 / 合并全套，口径与 HTTP 轨一致。
   * r751（审查 :2256）：LOGIN_REQUIRED 不再一律报年龄验证——先用结构化状态判定
   * 区分年龄门 / 机器人门 / 普通登录墙，文案与真实原因对应。
   */
  static youtubeWebResultFromJson(jsonText: string): ShareParseResult {
    if (jsonText.length === 0) {
      throw new Error('YouTube 网页端未给出播放器数据');
    }
    const obj: Object | null = ShareParser.parseJsonLoose(jsonText);
    const data: Record<string, Object> | null = obj !== null ? recOf(obj) : null;
    if (data === null) {
      throw new Error('YouTube 网页端播放器数据格式异常');
    }
    // 页面能播通常 status=OK；仍校验一次，年龄门 / 登录墙页不予组装
    const ps: Record<string, Object> | null = recOf(data['playabilityStatus']);
    const status: string = ps ? strOf(ps['status']) : '';
    if (status.length > 0 && status !== 'OK') {
      if (status === 'LOGIN_REQUIRED' && ps) {
        if (ShareParser.isYoutubeAgeGate(ps)) {
          logLoginHint(LOGIN_HINT_YOUTUBE_AGE);
          throw new Error(LOGIN_HINT_YOUTUBE_AGE);
        }
        if (ShareParser.isYoutubeBotGate(ps)) {
          throw new Error('YouTube 要求确认您不是机器人，请先在浏览器完成验证后再解析');
        }
        logLoginHint(LOGIN_HINT_YOUTUBE_AGE);
        throw new Error(LOGIN_HINT_YOUTUBE_AGE);
      }
      throw new Error(`YouTube 网页端不可播放（${status}）`);
    }
    return ShareParser.youtubeResultFromData(data);
  }

  /**
   * r605/r751：页面 <video>/performance 抓到的 decipher 后明文直链兜底组装
   * （pr 无直链时用）。审查 :2274：不再把任何 videoplayback 伪装成 itag 18
   * 有声 MP4——按 URL 真实元数据（itag / mime / range）区分：
   * 合并流 itag（18/22/37/38/43-46）才进 formats；纯视频 itag 进
   * adaptiveFormats（无音频时标题标无声）；纯音频 itag 或 mime 为 audio/、
   * 未知 itag 一律拒绝组装；带 range 分段参数的不是完整文件，拒绝。
   * 容器按 mime 或 itag 推断（webm 系 itag 给 video/webm），不写死 mp4。
   */
  static youtubeWebDirectResult(url: string, titleText: string): ShareParseResult {
    if (url.indexOf('videoplayback') < 0 || url.indexOf('http') !== 0) {
      throw new Error('YouTube 网页端未给出可下载地址');
    }
    let itag: number = 0;
    let mime: string = '';
    let hasRange: boolean = false;
    const qIdx: number = url.indexOf('?');
    if (qIdx >= 0) {
      const pairs: string[] = url.substring(qIdx + 1).split('#')[0].split('&');
      for (const pair of pairs) {
        const eq: number = pair.indexOf('=');
        if (eq <= 0) {
          continue;
        }
        const key: string = pair.substring(0, eq);
        const value: string = pair.substring(eq + 1);
        if (key === 'itag') {
          const parsed: number = parseInt(value, 10);
          itag = parsed ? parsed : 0;
        } else if (key === 'mime') {
          mime = value.split('%2F').join('/').split('%2f').join('/').toLowerCase();
        } else if (key === 'range' || key === 'sq') {
          // sq 为分段序号（残余补完：与 range 同属分段请求，非完整文件）
          hasRange = true;
        }
      }
    }
    if (hasRange) {
      throw new Error('YouTube 网页端直链为分段请求，不作完整文件');
    }
    const mergedItags: number[] = [18, 22, 37, 38, 43, 44, 45, 46];
    const audioItags: number[] = [139, 140, 141, 171, 172, 249, 250, 251, 256, 258, 325, 328];
    const videoOnlyItags: number[] = [133, 134, 135, 136, 137, 138, 160, 242, 243, 244, 245,
      246, 247, 248, 271, 272, 278, 298, 299, 302, 303, 308, 313, 315, 394, 395, 396, 397,
      398, 399];
    const isMerged: boolean = mergedItags.includes(itag);
    const isAudio: boolean = audioItags.includes(itag) || mime.indexOf('audio/') === 0;
    const isVideoOnly: boolean = videoOnlyItags.includes(itag);
    if (isAudio || (!isMerged && !isVideoOnly)) {
      throw new Error(`YouTube 网页端直链非合并流（itag=${itag}），不作有声视频`);
    }
    // ArkTS 禁裸对象字面量：逐层用显式 Record 变量赋值（不用内联字面量）
    const safeTitle: string = titleText.length > 0 ? titleText : 'YouTube 视频';
    const detailsRec: Record<string, Object> = {};
    detailsRec['title'] = safeTitle;
    const fmtRec: Record<string, Object> = {};
    fmtRec['url'] = url;
    fmtRec['itag'] = itag;
    const webmVideoItags: number[] = [43, 44, 45, 46, 242, 243, 244, 245, 246, 247, 248, 271,
      272, 278, 302, 303, 308, 313, 315];
    const webmAudioItags: number[] = [171, 172, 249, 250, 251];
    fmtRec['mimeType'] = mime.length > 0 ? mime :
      (webmVideoItags.includes(itag) ? 'video/webm' :
        (webmAudioItags.includes(itag) ? 'audio/webm' : 'video/mp4'));
    const formatsArr: Object[] = [fmtRec];
    const sdRec: Record<string, Object> = {};
    sdRec[isMerged ? 'formats' : 'adaptiveFormats'] = formatsArr;
    const data: Record<string, Object> = {};
    data['videoDetails'] = detailsRec;
    data['streamingData'] = sdRec;
    return ShareParser.youtubeResultFromData(data);
  }

  /** r605：宽松 JSON.parse（失败返回 null，不抛）——页面抠来的文本可能带前后空白/截断 */
  private static parseJsonLoose(text: string): Object | null {
    try {
      return JSON.parse(text) as Object;
    } catch (e) {
      return null;
    }
  }

  /** r605：把分享链接规范成桌面 watch 页地址（WebView 登录态轨加载用） */
  static youtubeWatchUrl(pageUrl: string): string {
    const id: string = ShareParser.extractYoutubeId(pageUrl);
    if (id.length === 0) {
      return pageUrl;
    }
    return `https://www.youtube.com/watch?v=${id}`;
  }

  /**
   * r753：profile/cookie 是拿到这组直链的客户端与登录会话——候选必须把对齐的
   * UA/Referer/Origin/Cookie 一并带给下载任务。11:07 真机实证：MWEB 登录态
   * 解析出的 itag18 直链，候选只带 www Referer、无 UA 无 Cookie，建任务后
   * 整段 GET 与 aria2 全 403。Web 轨（profile 空）按 WEB 桌面身份 + 现取
   * 浏览器 Cookie 组装；原生客户端不带网页 Cookie/Referer，只带自身 UA。
   */
  private static youtubeResultFromData(data: Record<string, Object>,
    profile: string = '', cookie: string = ''): ShareParseResult {
    const clientProfile: string = profile.length > 0 ? profile : 'WEB';
    const baseProfile: string = clientProfile.endsWith('_AUTH')
      ? clientProfile.substring(0, clientProfile.length - 5) : clientProfile;
    const isWebProfile: boolean = baseProfile === 'WEB' || baseProfile === 'MWEB' ||
      baseProfile === 'WEB_EMBEDDED' || clientProfile.endsWith('_AUTH');
    let sessionCookie: string = cookie;
    if (isWebProfile && sessionCookie.length === 0) {
      try {
        sessionCookie = webview.WebCookieManager.fetchCookieSync('https://www.youtube.com/');
        if (sessionCookie.length === 0) {
          sessionCookie = webview.WebCookieManager.fetchCookieSync('https://m.youtube.com/');
        }
      } catch (e) {
        sessionCookie = '';
      }
    }
    const origin: string = clientProfile === 'MWEB'
      ? 'https://m.youtube.com' : 'https://www.youtube.com';
    const candReferer: string = isWebProfile ? `${origin}/` : '';
    const candCookies: string = isWebProfile ? sessionCookie : '';
    const headerRec: Record<string, string> = {
      'User-Agent': ShareParser.youtubeUaFor(baseProfile)
    };
    if (isWebProfile) {
      headerRec['Origin'] = origin;
    }
    const candHeaders: string = JSON.stringify(headerRec);
    const details: Record<string, Object> | null = recOf(data['videoDetails']);
    let title: string = details ? strOf(details['title']) : '';
    if (title.length === 0) {
      title = 'YouTube 视频';
    }
    const sd: Record<string, Object> | null = recOf(data['streamingData']);
    let chosenUrl: string = '';
    let chosenExt: string = 'mp4';
    let videoItag: number = 0;
    let videoMime: string = '';
    let audioUrl: string = '';
    let audioItag: number = 0;
    let audioMime: string = '';
    let audioSizeBytes: number = 0;
    let videoOnly: boolean = false;
    let qualityLabel: string = '';
    let sizeBytes: number = 0;
    let sizeEstimated: boolean = false;
    if (sd) {
      const progressive: YoutubeProgressivePick =
        ShareParser.pickProgressive(arrOf(sd['formats']));
      chosenUrl = progressive.url;
      chosenExt = progressive.ext;
      videoItag = progressive.itag;
      videoMime = progressive.mime;
      qualityLabel = progressive.qualityLabel;
      sizeBytes = progressive.sizeBytes;
      sizeEstimated = progressive.sizeEstimated;
      if (chosenUrl.length === 0) {
        const adaptive: YoutubeTrackPick =
          ShareParser.pickAdaptiveVideo(arrOf(sd['adaptiveFormats']));
        chosenUrl = adaptive.url;
        videoItag = adaptive.itag;
        videoMime = adaptive.mime;
        qualityLabel = adaptive.qualityLabel;
        sizeBytes = adaptive.sizeBytes;
        sizeEstimated = adaptive.sizeEstimated;
        chosenExt = adaptive.mime.toLowerCase().indexOf('webm') >= 0 ? 'webm' : 'mp4';
        videoOnly = chosenUrl.length > 0;
        // r598：分离流同时挑一条音频（audio/mp4，itag 140 优先），下完视频后引擎拉它合并
        if (videoOnly) {
          const audio: YoutubeTrackPick =
            ShareParser.pickAdaptiveAudio(arrOf(sd['adaptiveFormats']));
          audioUrl = audio.url;
          audioItag = audio.itag;
          audioMime = audio.mime;
          audioSizeBytes = audio.sizeBytes;
          if (audio.sizeEstimated) {
            sizeEstimated = true;
          }
        }
      }
      logInfo(`[YT]选轨 mode=${videoOnly ? 'adaptive' : 'progressive'} videoItag=${videoItag} ` +
        `videoMime=${videoMime} audioItag=${audioItag} audioMime=${audioMime} ` +
        `hasAudioUrl=${audioUrl.length > 0}`);
    }
    if (chosenUrl.length === 0) {
      // r594/r751：streamingData 自带 HLS/DASH manifest 兜底，类型看来源字段（:2333）
      const manifest: YoutubeManifestPick = ShareParser.pickYoutubeManifest(sd);
      if (manifest.url.length > 0) {
        logWarn(`ShareParse youtube 逐格式无直链，改用 manifest 兜底: ${redactUrlForLog(manifest.url)}`);
        const mResult: ShareParseResult = new ShareParseResult();
        mResult.platform = 'YouTube';
        mResult.referer = candReferer;
        mResult.title = title;
        const mCand: ShareCandidate = new ShareCandidate();
        mCand.kind = 'video';
        mCand.url = manifest.url;
        mCand.label = manifest.isDash ? 'DASH 流' : 'HLS 流';
        mCand.fileName = `${ShareParser.fileBase(title, 'YouTube视频')}.${manifest.isDash ? 'mpd' : 'm3u8'}`;
        mCand.platform = mResult.platform;
        mCand.referer = candReferer;
        mCand.cookies = candCookies;
        mCand.headers = candHeaders;
        mResult.candidates.push(mCand);
        mResult.captions = ShareParser.parseCaptionTracks(data);
        logWarn(`YouTube 解析成功（manifest 兜底）: ${title}`);
        return mResult;
      }
      // r593 诊断（只记日志、不改解析）：区分「接口没给流数据」与
      // 「格式全带 signatureCipher 加密串（需 decipher 才能拿到直链）」。
      ShareParser.logYoutubeNoUrlDiagnostic(sd);
      throw new Error('YouTube 未返回可直接下载的地址');
    }
    // r598：只有「分离流且没挑到音频」才标无声；挑到音频会由引擎合并，成品有声
    if (videoOnly && audioUrl.length === 0) {
      title = `${title}（无声）`;
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = 'YouTube';
    result.referer = candReferer;
    result.title = title;
    // r754：adaptive 明文 mp4 轨枚举多档候选（1080/720/480/360 降序，
    // 最高档 twTop 默认选），每档配同一条音频轨、标视频+音频总大小，
    // 文件名带档位后缀防派发同名去重；progressive 有声单文件作末位
    // 兜底档。无 adaptive 明文轨或无音频时保持旧单候选行为。
    const tiers: YoutubeTrackPick[] = sd
      ? ShareParser.youtubeAdaptiveTiers(arrOf(sd['adaptiveFormats'])) : [];
    const tierAudio: YoutubeTrackPick = sd
      ? ShareParser.pickAdaptiveAudio(arrOf(sd['adaptiveFormats']))
      : { url: '', itag: 0, mime: '', height: 0, sizeBytes: 0, sizeEstimated: false, qualityLabel: '' };
    if (tiers.length > 0 && tierAudio.url.length > 0) {
      const base: string = ShareParser.fileBase(title, 'YouTube视频');
      for (let i: number = 0; i < tiers.length; i++) {
        const t: YoutubeTrackPick = tiers[i];
        const tc: ShareCandidate = new ShareCandidate();
        tc.kind = 'video';
        tc.url = t.url;
        tc.audioUrl = tierAudio.url;
        tc.label = t.qualityLabel.length > 0 ? t.qualityLabel : `${t.height}p`;
        tc.sizeBytes = t.sizeBytes + tierAudio.sizeBytes;
        tc.sizeEstimated = t.sizeEstimated || tierAudio.sizeEstimated;
        tc.audioSizeBytes = tierAudio.sizeBytes;
        tc.fileName = `${base}-${t.height}p.mp4`;
        tc.platform = result.platform;
        tc.referer = candReferer;
        tc.cookies = candCookies;
        tc.headers = candHeaders;
        tc.twGroup = 0;
        tc.twTop = i === 0;
        result.candidates.push(tc);
      }
      if (!videoOnly && chosenUrl.length > 0) {
        const pc: ShareCandidate = new ShareCandidate();
        pc.kind = 'video';
        pc.url = chosenUrl;
        pc.label = `${qualityLabel.length > 0 ? qualityLabel : '视频'} 单文件`;
        pc.sizeBytes = sizeBytes;
        pc.sizeEstimated = sizeEstimated;
        pc.fileName = `${base}.${chosenExt}`;
        pc.platform = result.platform;
        pc.referer = candReferer;
        pc.cookies = candCookies;
        pc.headers = candHeaders;
        pc.twGroup = 0;
        pc.twTop = false;
        result.candidates.push(pc);
      }
      const labels: string[] = [];
      for (const cand of result.candidates) {
        labels.push(`${cand.label}/${cand.sizeBytes}`);
      }
      logInfo(`ShareParse youtube 候选 profile=${clientProfile} tiers=[${labels.join(',')}] ` +
        `audioItag=${tierAudio.itag} hasCookie=${candCookies.length > 0}`);
    } else {
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'video';
      c.url = chosenUrl;
      c.audioUrl = audioUrl;
      c.label = qualityLabel.length > 0 ? qualityLabel : '视频';
      c.sizeBytes = sizeBytes + audioSizeBytes;
      c.sizeEstimated = sizeEstimated;
      c.audioSizeBytes = audioSizeBytes;
      c.fileName = `${ShareParser.fileBase(title, 'YouTube视频')}.${chosenExt}`;
      c.platform = result.platform;
      c.referer = candReferer;
      c.cookies = candCookies;
      c.headers = candHeaders;
      logInfo(`ShareParse youtube 候选 profile=${clientProfile} label=${c.label} ` +
        `sizeBytes=${c.sizeBytes} audioSizeBytes=${audioSizeBytes} ` +
        `estimated=${sizeEstimated} hasCookie=${candCookies.length > 0}`);
      result.candidates.push(c);
    }
    // r340：字幕轨道一并带回（结果弹窗列出、可单独下成 SRT）
    result.captions = ShareParser.parseCaptionTracks(data);
    const fmtArr: Object[] | null = sd ? arrOf(sd['formats']) : null;
    const adpArr: Object[] | null = sd ? arrOf(sd['adaptiveFormats']) : null;
    const fmtCount: number = (fmtArr ? fmtArr.length : 0) + (adpArr ? adpArr.length : 0);
    logInfo(`ShareParse youtube play=OK formats=${fmtCount} captions=${result.captions.length}`);
    logWarn(`YouTube 解析成功: ${title}`);
    // r759：预组录制选档候选（探活全失败已登录时会话层换上，先弹选档再开录）
    result.youtubeRecordTiers = ShareParser.youtubeRecordTiers(sd, title, result.platform);
    return result;
  }

  /** r759：录制选档候选——adaptiveFormats 按高度分档（不要求明文 url），
   * 大小取 contentLength 或码率×时长，叠加最佳音频轨，标估算；无档位信息时
   * 按标准码率表×时长估算四档（时长未知大小 0，弹窗标大小待确认）。 */
  static youtubeRecordTiers(sd: Record<string, Object> | null, title: string,
    platform: string): ShareCandidate[] {
    const heights: number[] = [1080, 720, 480, 360];
    const stdBitrate: Map<number, number> = new Map<number, number>();
    stdBitrate.set(1080, 4500000); stdBitrate.set(720, 2200000);
    stdBitrate.set(480, 1000000); stdBitrate.set(360, 600000);
    const bestSize: Map<number, number> = new Map<number, number>();
    const bestBitrate: Map<number, number> = new Map<number, number>();
    let audioSize: number = 0;
    let durSec: number = 0;
    const adp: Object[] = sd ? (arrOf(sd['adaptiveFormats']) ?? []) : [];
    for (const node of adp) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) { continue; }
      const mime: string = strOf(f['mimeType']).toLowerCase();
      const size: YoutubeFormatSize = youtubeFormatSize(f);
      const durMs: number = numTextOf(f['approxDurationMs']);
      if (durMs > 0) { durSec = Math.max(durSec, durMs / 1000); }
      if (mime.indexOf('audio/') === 0) {
        if (size.sizeBytes > audioSize) { audioSize = size.sizeBytes; }
        continue;
      }
      if (mime.indexOf('video/') !== 0) { continue; }
      const h: number = numOf(f['height']);
      if (heights.indexOf(h) < 0) { continue; }
      const b: number = numOf(f['bitrate']);
      if (b > (bestBitrate.get(h) ?? 0)) {
        bestBitrate.set(h, b);
        bestSize.set(h, size.sizeBytes);
      }
    }
    const base: string = ShareParser.fileBase(title, 'YouTube视频');
    const out: ShareCandidate[] = [];
    for (const h of heights) {
      // 有真实档位信息时只列实际存在的档；全无信息时四档全列（播放器自回落）
      if (bestSize.size > 0 && !bestSize.has(h)) { continue; }
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'video';
      c.label = `${h}p 录制`;
      let sz: number = bestSize.get(h) ?? 0;
      if (sz <= 0 && durSec > 0) {
        sz = Math.floor((stdBitrate.get(h) ?? 0) * durSec / 8);
      }
      c.sizeBytes = sz > 0 ? sz + audioSize : 0;
      c.sizeEstimated = true;
      c.audioSizeBytes = audioSize;
      c.fileName = `${base}-${h}p.mp4`;
      c.platform = platform;
      c.twGroup = 0;
      c.twTop = out.length === 0;
      c.recordQuality = h;
      out.push(c);
    }
    return out;
  }

  /** r759：无档位信息（年龄门抛错等）的录制选档兜底结果 */
  static youtubeRecordFallbackResult(watchUrl: string): ShareParseResult {
    const r: ShareParseResult = new ShareParseResult();
    r.platform = 'YouTube';
    r.title = 'YouTube视频';
    r.youtubeProbeFailed = true;
    r.youtubeLogin = true;
    r.candidates = ShareParser.youtubeRecordTiers(null, r.title, r.platform);
    for (const c of r.candidates) { c.recordWatchUrl = watchUrl; }
    return r;
  }

  /** r340：从 player 响应里抠字幕轨道；结构对不上就返回空数组（字幕是附加信息，不拦解析） */
  private static parseCaptionTracks(data: Record<string, Object>): ShareCaptionTrack[] {
    const out: ShareCaptionTrack[] = [];
    const caps: Record<string, Object> | null = recOf(data['captions']);
    const renderer: Record<string, Object> | null =
      caps ? recOf(caps['playerCaptionsTracklistRenderer']) : null;
    const tracks: Object[] | null = renderer ? arrOf(renderer['captionTracks']) : null;
    if (!tracks) {
      return out;
    }
    for (const node of tracks) {
      const t: Record<string, Object> | null = recOf(node);
      if (!t) {
        continue;
      }
      const baseUrl: string = strOf(t['baseUrl']);
      if (baseUrl.length === 0) {
        continue;
      }
      const track: ShareCaptionTrack = new ShareCaptionTrack();
      track.languageCode = strOf(t['languageCode']);
      track.isAsr = strOf(t['kind']) === 'asr';
      track.baseUrl = baseUrl;
      const name: Record<string, Object> | null = recOf(t['name']);
      let display: string = name ? strOf(name['simpleText']) : '';
      if (display.length === 0 && name) {
        const runs: Object[] | null = arrOf(name['runs']);
        if (runs) {
          for (const rn of runs) {
            const rr: Record<string, Object> | null = recOf(rn);
            if (rr) {
              display += strOf(rr['text']);
            }
          }
        }
      }
      track.displayName = display.length > 0 ? display : track.languageCode;
      out.push(track);
    }
    return out;
  }

  /**
   * 合并流（formats）里挑：只认 isConfirmedProgressive 确认带音频的
   * （审查 :2274——纯视频格式混进 formats 不再冒充有声合并流），
   * 优先 itag 22（720p mp4）> 18（360p mp4）> 最高 height/bitrate。
   * 扩展名按真实 mime/itag 定（webm 系给 .webm），不写死 mp4。
   */
  private static pickProgressive(formats: Object[] | null): YoutubeProgressivePick {
    const empty: YoutubeProgressivePick = {
      url: '', ext: 'mp4', itag: 0, mime: '', height: 0,
      sizeBytes: 0, sizeEstimated: false, qualityLabel: ''
    };
    if (!formats) {
      return empty;
    }
    let pick22: YoutubeProgressivePick | null = null;
    let pick18: YoutubeProgressivePick | null = null;
    let best: YoutubeProgressivePick | null = null;
    let bestHeight: number = -1;
    let bestBitrate: number = -1;
    for (let i: number = 0; i < formats.length; i++) {
      const f: Record<string, Object> | null = recOf(formats[i]);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      if (u.length === 0 || !isConfirmedProgressive(f)) {
        continue; // 没直链的是加密签名格式；未确认带音频的不算合并流
      }
      const itag: number = numOf(f['itag']);
      const mime: string = strOf(f['mimeType']).toLowerCase();
      const size: YoutubeFormatSize = youtubeFormatSize(f);
      const cand: YoutubeProgressivePick = {
        url: u,
        ext: mime.indexOf('webm') >= 0 || (itag >= 43 && itag <= 46) ? 'webm' : 'mp4',
        itag: itag,
        mime: mime.length > 0 ? mime : 'video/mp4',
        height: numOf(f['height']),
        sizeBytes: size.sizeBytes,
        sizeEstimated: size.estimated,
        qualityLabel: youtubeQualityLabel(f)
      };
      if (itag === 22) {
        pick22 = cand;
      } else if (itag === 18) {
        pick18 = cand;
      }
      const h: number = numOf(f['height']);
      const b: number = numOf(f['bitrate']);
      if (h > bestHeight || (h === bestHeight && b > bestBitrate)) {
        bestHeight = h;
        bestBitrate = b;
        best = cand;
      }
    }
    if (pick22) {
      return pick22;
    }
    if (pick18) {
      return pick18;
    }
    return best ?? empty;
  }

  /**
   * r754：adaptive 明文 video/mp4 轨按 height 分档（1080/720/480/360…，
   * 封顶 1080 避免 4K 合并负担；全档 >1080 时取最低一档），同档取码率
   * 最高、avc1 编码优先（合并产物兼容性），降序返回。webm/vp9 不进档
   * （引擎合并只认 mp4）。无明文轨返回空数组，调用方走旧单候选路径。
   */
  private static youtubeAdaptiveTiers(formats: Object[] | null): YoutubeTrackPick[] {
    const byHeight: Map<number, YoutubeTrackPick> = new Map<number, YoutubeTrackPick>();
    const bitrateOf: Map<number, number> = new Map<number, number>();
    if (!formats) {
      return [];
    }
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      const mime: string = strOf(f['mimeType']).toLowerCase();
      const height: number = numOf(f['height']);
      if (u.length === 0 || mime.indexOf('video/mp4') !== 0 || height <= 0) {
        continue;
      }
      const size: YoutubeFormatSize = youtubeFormatSize(f);
      const cand: YoutubeTrackPick = {
        url: u,
        itag: numOf(f['itag']),
        mime: strOf(f['mimeType']),
        height: height,
        sizeBytes: size.sizeBytes,
        sizeEstimated: size.estimated,
        qualityLabel: youtubeQualityLabel(f)
      };
      const b: number = numOf(f['bitrate']);
      const prev: YoutubeTrackPick | undefined = byHeight.get(height);
      if (!prev) {
        byHeight.set(height, cand);
        bitrateOf.set(height, b);
        continue;
      }
      const prevAvc: boolean = prev.mime.toLowerCase().indexOf('avc1') >= 0;
      const candAvc: boolean = mime.indexOf('avc1') >= 0;
      const prevB: number = bitrateOf.get(height) ?? 0;
      if ((candAvc && !prevAvc) || (candAvc === prevAvc && b > prevB)) {
        byHeight.set(height, cand);
        bitrateOf.set(height, b);
      }
    }
    const heights: number[] = [];
    byHeight.forEach((_v: YoutubeTrackPick, h: number) => {
      heights.push(h);
    });
    heights.sort((a: number, b: number) => b - a);
    const tiers: YoutubeTrackPick[] = [];
    for (const h of heights) {
      if (h <= 1080) {
        const t: YoutubeTrackPick | undefined = byHeight.get(h);
        if (t) {
          tiers.push(t);
        }
      }
    }
    if (tiers.length === 0 && heights.length > 0) {
      const lowest: YoutubeTrackPick | undefined = byHeight.get(heights[heights.length - 1]);
      if (lowest) {
        tiers.push(lowest);
      }
    }
    return tiers.slice(0, 6);
  }

  /**
   * 分离流里挑视频：video/mp4 优先、其次 video/webm（r751），各取码率最高
   * （下回来是无声的，靠音频轨合并）。mime 须以 video/mp4|video/webm 开头。
   */
  private static pickAdaptiveVideo(formats: Object[] | null): YoutubeTrackPick {
    const empty: YoutubeTrackPick = {
      url: '', itag: 0, mime: '', height: 0,
      sizeBytes: 0, sizeEstimated: false, qualityLabel: ''
    };
    if (!formats) {
      return empty;
    }
    let mp4Pick: YoutubeTrackPick | null = null;
    let mp4Bitrate: number = -1;
    let webmPick: YoutubeTrackPick | null = null;
    let webmBitrate: number = -1;
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      if (u.length === 0) {
        continue;
      }
      const mime: string = strOf(f['mimeType']).toLowerCase();
      const b: number = numOf(f['bitrate']);
      const size: YoutubeFormatSize = youtubeFormatSize(f);
      const cand: YoutubeTrackPick = {
        url: u,
        itag: numOf(f['itag']),
        mime: strOf(f['mimeType']),
        height: numOf(f['height']),
        sizeBytes: size.sizeBytes,
        sizeEstimated: size.estimated,
        qualityLabel: youtubeQualityLabel(f)
      };
      if (mime.indexOf('video/mp4') === 0) {
        if (b > mp4Bitrate) {
          mp4Bitrate = b;
          mp4Pick = cand;
        }
      } else if (mime.indexOf('video/webm') === 0) {
        if (b > webmBitrate) {
          webmBitrate = b;
          webmPick = cand;
        }
      }
    }
    if (mp4Pick) {
      return mp4Pick;
    }
    return webmPick ?? empty;
  }

  /**
   * r598/r751：分离流里挑音频（只认 audio/mp4 带直链，合并产物是 mp4）。
   * 多音轨时只认默认音轨：audioTrack.audioIsDefault=true 的 id 集合优先，
   * 有默认集时非默认轨全跳过；有音轨信息但无默认集时跳过明确标非默认的。
   * 合格轨里优先 itag 140（m4a 128k，兼容性最好），否则码率最高。
   */
  private static pickAdaptiveAudio(formats: Object[] | null): YoutubeTrackPick {
    const pick: YoutubeTrackPick = {
      url: '', itag: 0, mime: '', height: 0,
      sizeBytes: 0, sizeEstimated: false, qualityLabel: ''
    };
    if (!formats) {
      return pick;
    }
    const defaultIds: Set<string> = new Set<string>();
    let hasTrackInfo: boolean = false;
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const track: Record<string, Object> | null = recOf(f['audioTrack']);
      if (!track) {
        continue;
      }
      hasTrackInfo = true;
      const isDefault: Object | undefined = track['audioIsDefault'];
      if (typeof isDefault === 'boolean' && isDefault) {
        const id: string = strOf(track['id']);
        if (id.length > 0) {
          defaultIds.add(id);
        }
      }
    }
    let fallbackUrl: string = '';
    let fallbackItag: number = 0;
    let fallbackMime: string = '';
    let fallbackBitrate: number = -1;
    let fallbackSize: YoutubeFormatSize = { sizeBytes: 0, estimated: false };
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      if (u.length === 0) {
        continue;
      }
      const mime: string = strOf(f['mimeType']).toLowerCase();
      if (mime.indexOf('audio/mp4') !== 0) {
        continue;
      }
      const track: Record<string, Object> | null = recOf(f['audioTrack']);
      const flag: Object | undefined = track ? track['audioIsDefault'] : undefined;
      const isDefault: boolean = typeof flag === 'boolean' ? flag : false;
      const isNonDefault: boolean = typeof flag === 'boolean' ? !flag : false;
      const trackId: string = track ? strOf(track['id']) : '';
      const matchesDefault: boolean =
        isDefault || (trackId.length > 0 && defaultIds.has(trackId));
      if (defaultIds.size > 0 && !matchesDefault) {
        continue;
      }
      if (hasTrackInfo && defaultIds.size === 0 && isNonDefault) {
        continue;
      }
      if (numOf(f['itag']) === 140) {
        pick.url = u;
        pick.itag = 140;
        pick.mime = mime;
        const size140: YoutubeFormatSize = youtubeFormatSize(f);
        pick.sizeBytes = size140.sizeBytes;
        pick.sizeEstimated = size140.estimated;
        return pick;
      }
      const b: number = numOf(f['bitrate']);
      if (b > fallbackBitrate) {
        fallbackBitrate = b;
        fallbackUrl = u;
        fallbackItag = numOf(f['itag']);
        fallbackMime = mime;
        fallbackSize = youtubeFormatSize(f);
      }
    }
    pick.url = fallbackUrl;
    pick.itag = fallbackItag;
    pick.mime = fallbackMime;
    pick.sizeBytes = fallbackSize.sizeBytes;
    pick.sizeEstimated = fallbackSize.estimated;
    return pick;
  }

  /**
   * 从 watch / youtu.be / shorts / live / embed / v 各种链接形态里抠视频 ID
   * （审查 :2530）：host/path/query 分开解析，只认 youtube 系域名（或子域），
   * ID 必须整段恰好 11 位 [A-Za-z0-9_-]，路径/查询里混进的关键词不再误认。
   */
  private static extractYoutubeId(url: string): string {
    const m: RegExpExecArray | null =
      /^(?:https?:\/\/)?([a-z0-9.-]+)(?::[0-9]+)?(\/[^?#]*)?(?:\?([^#]*))?(?:#.*)?$/i
        .exec(url.trim());
    if (!m) {
      return '';
    }
    const host: string = m[1].toLowerCase();
    const path: string = m[2] ? m[2] : '/';
    const query: string = m[3] ? m[3] : '';
    const isShortHost: boolean = host === 'youtu.be' || host.endsWith('.youtu.be');
    const isYoutubeHost: boolean = host === 'youtube.com' || host.endsWith('.youtube.com') ||
      host === 'youtube-nocookie.com' || host.endsWith('.youtube-nocookie.com');
    if (!isShortHost && !isYoutubeHost) {
      return '';
    }
    const segs: string[] = path.split('/');
    if (isShortHost) {
      return segs.length > 1 ? ShareParser.takeId(segs[1], 0) : '';
    }
    if (path === '/watch' || path === '/watch/') {
      const pairs: string[] = query.split('&');
      for (let i: number = 0; i < pairs.length; i++) {
        const pair: string = pairs[i];
        const eq: number = pair.indexOf('=');
        if (eq < 0 || pair.substring(0, eq) !== 'v') {
          continue;
        }
        try {
          return ShareParser.takeId(decodeURIComponent(pair.substring(eq + 1)), 0);
        } catch (e) {
          return '';
        }
      }
      return '';
    }
    if (segs.length >= 3 &&
      (segs[1] === 'shorts' || segs[1] === 'live' || segs[1] === 'embed' || segs[1] === 'v')) {
      return ShareParser.takeId(segs[2], 0);
    }
    return '';
  }

  /** 从 start 处取 ID：剩余整段必须恰好 11 位合法字符，否则返回 ''（:2530） */
  private static takeId(url: string, start: number): string {
    if (start < 0 || start >= url.length) {
      return '';
    }
    const s: string = url.substring(start);
    return /^[A-Za-z0-9_-]{11}$/.test(s) ? s : '';
  }

  // ---------------- 推特 / X（r504：syndication 免登录通道） ----------------

  /**
   * 推特分享解析：官方 syndication 的 tweet-result 接口免登录可达（本机
   * curl 实测坐实：端点与 token 算法、响应结构都验过；404 只对应推文
   * 不存在、已删或不可见，服务端对 token 不苛求）。响应 mediaDetails
   * 与网页端同构：photo 带 media_url_https，video 与 animated_gif 带
   * video_info.variants。失败口径按原因分开，不糊成一句解析失败。
   */
  /**
   * r504 的解析本体；r506 起改为返回 TwHttpOutcome 不抛错（日志与文案
   * 逐字不变），parseTwitter 是它的薄包装。HomeTab 对 tombstone /
   * not-found 两类 miss 转 Web 渲染兜底，其余 miss 仍由包装层抛原 Error。
   */
  static async twitterSyndication(shareUrl: string): Promise<TwHttpOutcome> {
    const outcome: TwHttpOutcome = new TwHttpOutcome();
    const tweetId: string = ShareParser.extractTweetId(shareUrl);
    if (tweetId.length === 0) {
      logWarn('ShareParse tw miss reason=no-id');
      outcome.miss = 'no-id';
      outcome.errorMessage = '推特解析失败：无法识别推文 ID';
      return outcome;
    }
    const apiUrl: string = 'https://cdn.syndication.twimg.com/tweet-result?id=' + tweetId +
      '&lang=en&token=' + ShareParser.twitterToken(tweetId);
    let resp: HttpTextResult;
    try {
      // r635：推特全链路强制 IPv4（对齐 YouTube——本机 IPv6 出口不稳， syndication
      // 会抛底层 Internal error）+ 8s 短超时（失败快返，不干等满 15s）
      resp = await ShareParser.requestText(apiUrl, http.RequestMethod.GET, DESKTOP_UA, null, null, 5, true, 8000);
    } catch (e) {
      logWarn(`ShareParse tw miss reason=network id=${tweetId} msg=${redactLogText((e as Error).message ?? '')}`);
      outcome.miss = 'network';
      outcome.errorMessage = `推特解析失败：${redactLogText((e as Error).message ?? '')}`;
      return outcome;
    }
    if (resp.code === 404) {
      logWarn(`ShareParse tw miss reason=not-found id=${tweetId}`);
      outcome.miss = 'not-found';
      outcome.errorMessage = '推特解析失败：推文不存在、已删除或账号不可见';
      return outcome;
    }
    if (resp.code === 429) {
      logWarn(`ShareParse tw miss reason=rate-limit id=${tweetId}`);
      outcome.miss = 'rate-limit';
      outcome.errorMessage = '推特解析失败：接口限流，请稍后再试';
      return outcome;
    }
    if (resp.code !== 200) {
      logWarn(`ShareParse tw miss reason=http-${resp.code} id=${tweetId}`);
      outcome.miss = `http-${resp.code}`;
      outcome.errorMessage = `推特解析失败：接口返回 HTTP ${resp.code}`;
      return outcome;
    }
    let data: Record<string, Object> | null = null;
    try {
      data = recOf(JSON.parse(resp.body));
    } catch (e) {
      data = null;
    }
    if (!data) {
      logWarn(`ShareParse tw miss reason=bad-data id=${tweetId}`);
      outcome.miss = 'bad-data';
      outcome.errorMessage = '推特解析失败：接口数据损坏';
      return outcome;
    }
    const typename: string = strOf(data['__typename']);
    if (typename === 'TweetTombstone') {
      logWarn(`ShareParse tw miss reason=tombstone id=${tweetId}`);
      outcome.miss = 'tombstone';
      outcome.errorMessage = '推特解析失败：该推文不可见（可能已删除或账号受保护）';
      return outcome;
    }
    const mediaDetails: Object[] | null = arrOf(data['mediaDetails']);
    if (typename !== 'Tweet' || mediaDetails === null) {
      logWarn(`ShareParse tw miss reason=structure id=${tweetId} typename=${typename}`);
      outcome.miss = 'structure';
      outcome.errorMessage = '推特解析失败：接口结构已变更';
      return outcome;
    }
    const assembled: ShareParseResult | null =
      ShareParser.twitterResultFromData(data, mediaDetails, tweetId);
    if (assembled === null) {
      outcome.miss = 'no-media';
      outcome.errorMessage = '推特解析失败：这条推文没有可下载的视频或图片';
      return outcome;
    }
    outcome.result = assembled;
    return outcome;
  }

  /** r504 原入口（parse() 分发走这里）：成功返结果、失败抛原口径 Error，行为逐字不变 */
  /** r585：public 供 ShareResolverRegistry 插件委托调用（行为不变） */
  static async parseTwitter(shareUrl: string): Promise<ShareParseResult> {
    const outcome: TwHttpOutcome = await ShareParser.twitterSyndication(shareUrl);
    if (outcome.result !== null) {
      return outcome.result;
    }
    // r635：补兜底——旧代码 syndication 一失败（哪怕只是底层网络抖动）就直接抛，
    // 用户看到"一会行一会不行"。现与解析弹窗主链路一致：墓碑 / 404 / 网络抖动
    // 转 fx+gql 并发竞速命中收工、终局报错；其余确定性 miss 保持 syndication 原文案。
    // 2026-12-19 真机实证 syndication 接口恒返 HTTP 403（curl 复现），http-*/限流/结构类 miss
    // 同样转 fx+gql 竞速，不再直接抛错；仅 no-id/no-media 是确定性结论不兜底
    if (outcome.miss !== 'no-id' && outcome.miss !== 'no-media') {
      const race: TwGqlOutcome = await ShareParser.twitterFallbackRace(shareUrl);
      if (race.result !== null) {
        return race.result;
      }
      if (race.terminalMessage.length > 0) {
        throw new Error(race.terminalMessage);
      }
    }
    throw new Error(outcome.errorMessage);
  }

  /**
   * r506：把分享链接规范成 Web 轨要加载的推文页地址——统一到 x.com 的
   * /<user>/status/<id>（twitter.com / mobile 等形态都收敛过去）；抠不出
   * 用户名（如 /i/web/status/ 形态）时用 /i/web/status/<id>（页面会自己
   * 跳到带用户名的地址）；连 id 都没有时原样返回（Web 轨也无从下手）。
   */
  static twitterPageUrl(shareUrl: string): string {
    const tweetId: string = ShareParser.extractTweetId(shareUrl);
    if (tweetId.length === 0) {
      return shareUrl;
    }
    const sIdx: number = shareUrl.indexOf('/status/');
    if (sIdx > 0) {
      const before: string = shareUrl.substring(0, sIdx);
      const user: string = before.substring(before.lastIndexOf('/') + 1);
      if (user.length > 0 && user !== 'i' && user !== 'web') {
        return `https://x.com/${user}/status/${tweetId}`;
      }
    }
    return `https://x.com/i/web/status/${tweetId}`;
  }

  /**
   * tweet-result 响应（已确认是 Tweet 且带 mediaDetails）→ 候选组装：视频在前、图片在后（与小红书混合口径一致）。
   * r506：无任何候选时不再抛错、返回 null（miss 记账与文案由 twitterSyndication 统一出）。
   */
  private static twitterResultFromData(data: Record<string, Object>,
    mediaDetails: Object[], tweetId: string, via: string = ''): ShareParseResult | null {
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '推特';
    result.referer = 'https://x.com/';
    // 标题：推文正文去掉 t.co 短链、合并换行与多余空格，截断 100 字；纯媒体推文正文为空时兜底
    let title: string = strOf(data['text']).replace(/https:\/\/t\.co\/[A-Za-z0-9]+/g, ' ');
    title = title.replace(/[\r\n]+/g, ' ').replace(/ +/g, ' ').trim();
    title = ShareParser.truncateSafe(title, 100);
    result.title = title.length > 0 ? title : '推特推文';
    const base: string = ShareParser.fileBase(result.title, '推特推文');

    // r751（审查 :2718）：变体只算一遍并按媒体缓存，计数与组装共用，
    // 不再每个媒体算两次。先数带 MP4 变体的视频媒体个数：多于一个时
    // 标签与文件名要带序号防撞（非视频媒体缓存空数组占位对齐下标）
    const variantsCache: TwMp4Variant[][] = [];
    let videoMediaTotal: number = 0;
    for (const node of mediaDetails) {
      const m: Record<string, Object> | null = recOf(node);
      const cached: TwMp4Variant[] = m ? ShareParser.twitterMp4Variants(m) : [];
      variantsCache.push(cached);
      if (cached.length > 0) {
        videoMediaTotal++;
      }
    }

    const videoCands: ShareCandidate[] = [];
    const imageCands: ShareCandidate[] = [];
    const usedNames: string[] = [];
    let imgIdx: number = 0;
    let videoIdx: number = 0;
    let durationMs: number = 0;
    for (let mediaIdx: number = 0; mediaIdx < mediaDetails.length; mediaIdx++) {
      const m: Record<string, Object> | null = recOf(mediaDetails[mediaIdx]);
      if (!m) {
        continue;
      }
      const type: string = strOf(m['type']);
      if (type === 'photo') {
        const raw: string = strOf(m['media_url_https']);
        if (raw.length === 0) {
          continue;
        }
        imgIdx++;
        const c: ShareCandidate = new ShareCandidate();
        c.kind = 'image';
        // 原图口径：pbs 地址带 name=orig 取原始尺寸（不带参数回的是展示尺寸）
        c.url = raw + (raw.indexOf('?') >= 0 ? '&' : '?') + 'name=orig';
        c.label = `图片 ${imgIdx}`;
        c.fileName = `${base}_${imgIdx}.${ShareParser.imageExt(raw)}`;
        c.platform = result.platform;
        c.referer = result.referer;
        imageCands.push(c);
      } else if (type === 'video' || type === 'animated_gif') {
        const variants: TwMp4Variant[] = variantsCache[mediaIdx];
        if (variants.length === 0) {
          continue;
        }
        videoIdx++;
        const vi: Record<string, Object> | null = recOf(m['video_info']);
        const mediaDurMs: number = vi ? numOf(vi['duration_millis']) : 0;
        if (mediaDurMs > 0 && durationMs === 0) {
          durationMs = mediaDurMs;
        }
        for (let k: number = 0; k < variants.length; k++) {
          const v: TwMp4Variant = variants[k];
          const isTop: boolean = k === 0;
          const q: string = ShareParser.twitterQualityLabel(v.url);
          let label: string = videoMediaTotal > 1 ? `视频 ${videoIdx}` : '视频';
          if (q.length > 0) {
            label += ` ${q}`;
          } else if (variants.length > 1 && v.bitrate > 0) {
            label += ` ${Math.round(v.bitrate / 1000)}k`;
          }
          if (isTop && variants.length > 1) {
            label += ' ★';
          }
          let fileName: string;
          if (isTop) {
            // ★ 主档用纯标题（r464 口径）；多视频时带序号防撞
            fileName = videoMediaTotal > 1 ? `${base}_${videoIdx}.mp4` : `${base}.mp4`;
          } else {
            const suffix: string = q.length > 0 ? q : `${Math.round(v.bitrate / 1000)}k`;
            fileName = videoMediaTotal > 1 ? `${base}_${videoIdx}-${suffix}.mp4` : `${base}-${suffix}.mp4`;
          }
          const c: ShareCandidate = new ShareCandidate();
          c.kind = 'video';
          c.url = v.url;
          c.label = label;
          c.fileName = ShareParser.dedupeFileName(fileName, usedNames);
          c.platform = result.platform;
          c.referer = result.referer;
          // r511：组标记——同媒体变体同组（videoIdx 即组号），组首（码率最高）标 twTop，供直下选档
          c.twGroup = videoIdx;
          c.twTop = isTop;
          if (v.bitrate > 0 && mediaDurMs > 0) {
            c.sizeBytes = Math.round(v.bitrate * mediaDurMs / 8000);
            c.sizeEstimated = true;
          }
          videoCands.push(c);
        }
      }
    }
    for (const c of videoCands) {
      result.candidates.push(c);
    }
    for (const c of imageCands) {
      result.candidates.push(c);
    }
    if (result.candidates.length === 0) {
      // r508 起：非 syndication 路线（gql / fx）复用本组装时，no-media 由各路线按自家口径落日志，这里不重复落 syndication 口径的行
      if (via.length === 0) {
        logWarn(`ShareParse tw miss reason=no-media id=${tweetId}`);
      }
      return null;
    }
    const hitTag: string = via === 'gql' ? 'ShareParse tw gql hit' :
      (via === 'fx' ? 'ShareParse tw fx hit' : 'ShareParse tw hit');
    if (videoCands.length > 0 && imageCands.length > 0) {
      logInfo(`${hitTag}=mixed video=${videoCands.length} images=${imageCands.length} id=${tweetId}`);
    } else if (videoCands.length > 0) {
      logInfo(`${hitTag}=video n=${videoCands.length} id=${tweetId}` +
        (durationMs > 0 ? ` dur=${Math.round(durationMs / 1000)}s` : ''));
    } else {
      logInfo(`${hitTag}=images n=${imageCands.length} id=${tweetId}`);
    }
    logWarn(`推特解析成功: ${result.title}，${result.candidates.length} 个候选`);
    return result;
  }

  /** 一个媒体条目的 MP4 变体：只收 content_type 为 video/mp4 的（HLS 播放列表不收），按码率降序、同址去重 */
  private static twitterMp4Variants(media: Record<string, Object>): TwMp4Variant[] {
    const out: TwMp4Variant[] = [];
    const type: string = strOf(media['type']);
    if (type !== 'video' && type !== 'animated_gif') {
      return out;
    }
    const vi: Record<string, Object> | null = recOf(media['video_info']);
    const variants: Object[] | null = vi ? arrOf(vi['variants']) : null;
    if (!variants) {
      return out;
    }
    const seen: string[] = [];
    for (const node of variants) {
      const vr: Record<string, Object> | null = recOf(node);
      if (!vr) {
        continue;
      }
      if (strOf(vr['content_type']) !== 'video/mp4') {
        continue;
      }
      const u: string = strOf(vr['url']);
      if (u.length === 0 || seen.indexOf(u) >= 0) {
        continue;
      }
      seen.push(u);
      const v: TwMp4Variant = new TwMp4Variant();
      v.url = u;
      v.bitrate = numOf(vr['bitrate']);
      out.push(v);
    }
    out.sort((a: TwMp4Variant, b: TwMp4Variant) => b.bitrate - a.bitrate);
    return out;
  }

  /** 从变体地址里抠画质标（路径里的 1920x1080 记作 1080P）；抠不到返回空串 */
  private static twitterQualityLabel(url: string): string {
    const m: RegExpExecArray | null = /\/(\d{3,4})x(\d{3,4})\//.exec(url);
    if (m && m[2]) {
      return `${m[2]}P`;
    }
    return '';
  }

  /** 文件名去重：撞了就在扩展名前加 -2、-3 顺延（同推文多档同画质时防互相覆盖） */
  private static dedupeFileName(name: string, used: string[]): string {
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

  /**
   * 从 /<user>/status/<id> 路径里抠推文 ID（/i/web/status/ 同样命中）。
   * r751：只看去查询串/锚点的路径；数字后紧跟字母/下划线/连字符说明
   * 这串数字只是更长 token 的前缀，不是推文 ID，整串拒绝。
   */
  private static extractTweetId(url: string): string {
    const path: string = url.split(/[?#]/)[0];
    const idx: number = path.indexOf('/status/');
    if (idx < 0) {
      return '';
    }
    let id: string = '';
    for (let i: number = idx + 8; i < path.length; i++) {
      const ch: string = path.charAt(i);
      if (ch >= '0' && ch <= '9') {
        id += ch;
      } else {
        break;
      }
    }
    if (id.length > 0 && idx + 8 + id.length < path.length) {
      const next: string = path.charAt(idx + 8 + id.length);
      if ((next >= 'a' && next <= 'z') || (next >= 'A' && next <= 'Z') ||
        next === '_' || next === '-') {
        return '';
      }
    }
    return id;
  }

  /**
   * syndication 的 token：业界通行的公开算法——推文 id 按双精度除以
   * 1e15、乘 π、转 36 进制、去掉 0 与小数点，与官方嵌入脚本同款（本机
   * Node 按同算法算出的值实测可取数；服务端对 token 不苛求，它更像
   * 防滥用标记而非签名，个别位差不影响取数）。
   */
  private static twitterToken(tweetId: string): string {
    const raw: string = ((parseFloat(tweetId) / 1e15) * Math.PI).toString(36);
    return raw.split('0').join('').split('.').join('');
  }

  /** r508：从 Cookie 头字符串里取一个 cookie 的值（取不到返回空串）；只在内存用，严禁把结果落日志 */
  private static cookieValue(cookieHeader: string, name: string): string {
    if (cookieHeader.length === 0) {
      return '';
    }
    const parts: string[] = cookieHeader.split(';');
    for (const part of parts) {
      const t: string = part.trim();
      const eq: number = t.indexOf('=');
      if (eq > 0 && t.substring(0, eq) === name) {
        return t.substring(eq + 1);
      }
    }
    return '';
  }

  /** r510：剥掉 pbs 地址里已有的 name 参数（组装侧会统一补 name=orig，先剥防出现两个 name） */
  private static stripNameParam(url: string): string {
    const q: number = url.indexOf('?');
    if (q < 0) {
      return url;
    }
    const base: string = url.substring(0, q);
    const pairs: string[] = url.substring(q + 1).split('&');
    const kept: string[] = [];
    for (const p of pairs) {
      if (p.length > 0 && !p.startsWith('name=')) {
        kept.push(p);
      }
    }
    return kept.length > 0 ? `${base}?${kept.join('&')}` : base;
  }

  /**
   * r510：推特 fxtwitter 第三方通道（链路第二段，syndication 墓碑 / 404
   * 后、GraphQL 会话路线前，HomeTab 分流调用）。与 + 老路
   * TwitterResolver 同一端点（api.fxtwitter.com），但取弹窗级完整候
   * 选：响应映射成 twitterResultFromData 的入参形状复用组装——视频
   * formats 的全部 MP4 变体按码率降序、最高档标 ★（文件名口径同
   * syndication 路：★ 纯标题、余档带画质后缀）、图片出原图、视频加
   * 图片混合时视频在前；标题取 tweet 正文、清理口径与现行一致。此
   * 通道不带任何用户凭证（纯第三方公开接口），用户手机网络实证可
   * 通、免登录，敏感推文能拿完整媒体。命中即收工；miss 落
   * tw fx miss 定性日志后由 HomeTab 继续落 GraphQL 路线。
   */
  static async twitterFxtwitter(shareUrl: string): Promise<TwFxOutcome> {
    const outcome: TwFxOutcome = new TwFxOutcome();
    const tweetId: string = ShareParser.extractTweetId(shareUrl);
    // 用户名从 /<user>/status/<id> 抠（与 twitterPageUrl 同口径）：端点路径必须带用户名，抠不到如实 miss
    let user: string = '';
    const sIdx: number = shareUrl.indexOf('/status/');
    if (sIdx > 0) {
      const before: string = shareUrl.substring(0, sIdx);
      const seg: string = before.substring(before.lastIndexOf('/') + 1);
      if (seg.length > 0 && seg !== 'i' && seg !== 'web') {
        user = seg;
      }
    }
    if (tweetId.length === 0) {
      logWarn(`ShareParse tw fx miss reason=no-id id=${tweetId}`);
      outcome.miss = 'no-id';
      return outcome;
    }
    // 2026-12-19 实测 api.fxtwitter.com/status/<id> 无用户名也可达（/i/web/status 形态不再 miss）
    const apiUrl: string = user.length > 0 ?
      `https://api.fxtwitter.com/${user}/status/${tweetId}` :
      `https://api.fxtwitter.com/status/${tweetId}`;
    const headers: Record<string, string> = { 'Accept': 'application/json' };
    let resp: HttpTextResult | null = null;
    // 网络抖动 / 限流 / 5xx 重试一次（真机实证：fx 首枪 network miss 后
    // 第二轮同链接即 hit，旧链路不重试直接落浏览器嗅探）
    for (let attempt: number = 0; attempt < 2; attempt++) {
      try {
        // r635：与前段一致——强制 IPv4 + 8s 短超时，避免抖动时干等满超时
        resp = await ShareParser.requestText(apiUrl, http.RequestMethod.GET, DESKTOP_UA, headers, null, 5, true, 8000);
      } catch (e) {
        if (attempt === 0) {
          logWarn(`ShareParse tw fx retry reason=network id=${tweetId}`);
          continue;
        }
        logWarn(`ShareParse tw fx miss reason=network id=${tweetId} msg=${redactLogText((e as Error).message ?? '')}`);
        outcome.miss = 'network';
        return outcome;
      }
      if (resp.code === 200) {
        break;
      }
      if (attempt === 0 && (resp.code === 429 || resp.code >= 500)) {
        logWarn(`ShareParse tw fx retry reason=http-${resp.code} id=${tweetId}`);
        resp = null;
        continue;
      }
      logWarn(`ShareParse tw fx miss reason=http-${resp.code} id=${tweetId}`);
      outcome.miss = `http-${resp.code}`;
      return outcome;
    }
    if (resp === null) {
      outcome.miss = 'network';
      return outcome;
    }
    let root: Record<string, Object> | null = null;
    try {
      root = recOf(JSON.parse(resp.body));
    } catch (e) {
      root = null;
    }
    const tweet: Record<string, Object> | null = root ? recOf(root['tweet']) : null;
    if (!tweet) {
      logWarn(`ShareParse tw fx miss reason=bad-data id=${tweetId}`);
      outcome.miss = 'bad-data';
      return outcome;
    }
    const media: Record<string, Object> | null = recOf(tweet['media']);
    const all: Object[] | null = media ? arrOf(media['all']) : null;
    if (all === null || all.length === 0) {
      logWarn(`ShareParse tw fx miss reason=no-media id=${tweetId}`);
      outcome.miss = 'no-media';
      return outcome;
    }
    // 映射成组装函数的 mediaDetails 形状：photo 给 media_url_https；
    // video / gif 给 video_info.variants（只留 container=mp4 的 formats）
    const mapped: Object[] = [];
    for (const node of all) {
      const item: Record<string, Object> | null = recOf(node);
      if (!item) {
        continue;
      }
      const type: string = strOf(item['type']);
      if (type === 'photo') {
        let raw: string = strOf(item['url']);
        if (raw.length === 0) {
          raw = strOf(item['media_url_https']);
        }
        if (raw.length === 0) {
          continue;
        }
        const m: Record<string, Object> = {};
        m['type'] = 'photo';
        m['media_url_https'] = ShareParser.stripNameParam(raw);
        mapped.push(m);
      } else if (type === 'video' || type === 'gif') {
        const formats: Object[] | null = arrOf(item['formats']);
        if (formats === null) {
          continue;
        }
        const variants: Object[] = [];
        for (const fNode of formats) {
          const f: Record<string, Object> | null = recOf(fNode);
          if (!f || strOf(f['container']) !== 'mp4') {
            continue;
          }
          const v: Record<string, Object> = {};
          v['content_type'] = 'video/mp4';
          v['url'] = strOf(f['url']);
          v['bitrate'] = numOf(f['bitrate']);
          variants.push(v);
        }
        if (variants.length === 0) {
          continue;
        }
        const vi: Record<string, Object> = {};
        vi['variants'] = variants;
        // fx 的 duration 是秒，组装侧按毫秒记日志，换算过来
        vi['duration_millis'] = Math.round(numOf(item['duration']) * 1000);
        const m: Record<string, Object> = {};
        m['type'] = 'video';
        m['video_info'] = vi;
        mapped.push(m);
      }
    }
    if (mapped.length === 0) {
      logWarn(`ShareParse tw fx miss reason=no-media id=${tweetId}`);
      outcome.miss = 'no-media';
      return outcome;
    }
    // 标题垫片：组装函数从 data['text'] 取正文，fx 的正文在 tweet.text
    const shim: Record<string, Object> = {};
    shim['text'] = strOf(tweet['text']);
    const assembled: ShareParseResult | null =
      ShareParser.twitterResultFromData(shim, mapped, tweetId, 'fx');
    if (assembled === null) {
      logWarn(`ShareParse tw fx miss reason=no-media id=${tweetId}`);
      outcome.miss = 'no-media';
      return outcome;
    }
    outcome.result = assembled;
    return outcome;
  }

  /**
   * r636：真·竞速——首个拿到媒体者立即胜出返回，不再干等另一路。
   * r635 旧版虽并发发起，但收尾用了顺序 await，导致 gql 1s 命中却要等 fx 5s
   * 的 404 才返回（真机 19:00:55 实证）。改为：任一路拿到 result 就当场 resolve；
   * 只有一路 miss 时先记账、等另一路；两路都没命中才汇总 terminal / miss。
   * 胜出后另一路仍会在后台跑完（浪费一点网络），但不再占用用户等待时间。
   * 两路各自内部已 catch 网络异常返回 outcome，onRejected 仅作兜底计数。
   */
  static twitterFallbackRace(shareUrl: string): Promise<TwGqlOutcome> {
    return new Promise<TwGqlOutcome>((resolve: (v: TwGqlOutcome) => void) => {
      let settled: boolean = false;
      let done: number = 0;
      let fxMiss: string = '';
      let gqlOut: TwGqlOutcome | null = null;

      // 两路都没命中：汇总终局文案 / miss，一次性收尾
      const settleFail = (): void => {
        done++;
        if (done >= 2 && !settled) {
          settled = true;
          const out: TwGqlOutcome = new TwGqlOutcome();
          const gqlMiss: string = gqlOut !== null ? gqlOut.miss : '';
          if (gqlOut !== null && gqlOut.terminalMessage.length > 0) {
            out.terminalMessage = gqlOut.terminalMessage;
          } else if (fxMiss === 'no-media' && gqlMiss === 'no-media') {
            // 两路都确认无媒体才终局；任一路 no-media 不终局，落隐藏 Web 兜底
            out.terminalMessage = '推特解析失败：这条推文没有可下载的视频或图片';
          } else if (fxMiss === 'http-404' && gqlMiss === 'session-absent') {
            // r947：本地无 X 登录态时 fx 404 分不清敏感推与真删除
            // （2026-12-24 真机：敏感推被报「不存在」）；先引导登录，
            // 登录后 GraphQL 能按 TweetUnavailable reason 定性。
            logLoginHint(LOGIN_HINT_TWITTER);
            out.terminalMessage = `推特解析失败：${LOGIN_HINT_TWITTER}`;
          } else if (fxMiss === 'http-404' && gqlMiss !== 'no-media') {
            out.terminalMessage = '推特解析失败：推文不存在、已删除或账号不可见';
          } else if (fxMiss === 'http-429') {
            out.terminalMessage = '推特解析失败：接口限流，请稍后再试';
          } else {
            out.miss = gqlOut !== null && gqlOut.miss.length > 0 ? gqlOut.miss : fxMiss;
          }
          resolve(out);
        }
      };

      // fx 路：命中即胜出
      ShareParser.twitterFxtwitter(shareUrl).then(
        (f: TwFxOutcome): void => {
          if (!settled && f.result !== null) {
            settled = true;
            const out: TwGqlOutcome = new TwGqlOutcome();
            out.result = f.result;
            resolve(out);
            return;
          }
          fxMiss = f.miss;
          settleFail();
        },
        (): void => { settleFail(); }
      );

      // gql 路：命中即胜出；terminal 暂存，两路都失败才启用
      ShareParser.twitterGraphql(shareUrl).then(
        (g: TwGqlOutcome): void => {
          gqlOut = g;
          if (!settled && g.result !== null) {
            settled = true;
            resolve(g);
            return;
          }
          settleFail();
        },
        (): void => { settleFail(); }
      );
    });
  }

  /**
   * r508：推特 GraphQL 会话路线（链路第三段，syndication 与 r510 的
   * fxtwitter 之后、Web 渲染兜底前，HomeTab 分流调用）。用浏览器现成的 X 登录会话调
   * 官方 TweetResultByRestId：敏感推文在 syndication 是墓碑、在带会话
   * 的 GraphQL 能拿完整 legacy（媒体形状与 syndication 一致，组装复用
   * twitterResultFromData）。query 的 variables / features /
   * fieldToggles 照 yt-dlp 现行 _build_graphql_query 原样（features
   * 19 项一项不漏），Bearer 是 X 网页端公开常量。cookie 只在内存拼头，
   * 日志只记 session=present|absent 与 miss 原因键，绝不落值。
   * 返回口径见 TwGqlOutcome：命中出结果、TweetUnavailable 终局报错、
   * 其余（无会话 / 墓碑 / 接口错误 / 无媒体）继续落 Web 兜底。
   */
  static async twitterGraphql(shareUrl: string): Promise<TwGqlOutcome> {
    const outcome: TwGqlOutcome = new TwGqlOutcome();
    const tweetId: string = ShareParser.extractTweetId(shareUrl);
    if (tweetId.length === 0) {
      outcome.miss = 'no-id';
      return outcome;
    }
    let cookieHeader: string = '';
    try {
      cookieHeader = webview.WebCookieManager.fetchCookieSync('https://x.com/');
    } catch (e) {
      cookieHeader = '';
    }
    const authToken: string = ShareParser.cookieValue(cookieHeader, 'auth_token');
    const ct0: string = ShareParser.cookieValue(cookieHeader, 'ct0');
    if (authToken.length === 0 || ct0.length === 0) {
      logInfo(`ShareParse tw gql session=absent id=${tweetId}`);
      logLoginHint(LOGIN_HINT_TWITTER);
      outcome.miss = 'session-absent';
      return outcome;
    }
    logInfo(`ShareParse tw gql session=present id=${tweetId}`);
    const variables: Record<string, Object> = {
      'tweetId': tweetId,
      'withCommunity': false,
      'includePromotedContent': false,
      'withVoice': false
    };
    const features: Record<string, boolean> = {
      'creator_subscriptions_tweet_preview_api_enabled': true,
      'tweetypie_unmention_optimization_enabled': true,
      'responsive_web_edit_tweet_api_enabled': true,
      'graphql_is_translatable_rweb_tweet_is_translatable_enabled': true,
      'view_counts_everywhere_api_enabled': true,
      'longform_notetweets_consumption_enabled': true,
      'responsive_web_twitter_article_tweet_consumption_enabled': false,
      'tweet_awards_web_tipping_enabled': false,
      'freedom_of_speech_not_reach_fetch_enabled': true,
      'standardized_nudges_misinfo': true,
      'tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled': true,
      'longform_notetweets_rich_text_read_enabled': true,
      'longform_notetweets_inline_media_enabled': true,
      'responsive_web_graphql_exclude_directive_enabled': true,
      'verified_phone_label_enabled': false,
      'responsive_web_media_download_video_enabled': false,
      'responsive_web_graphql_skip_user_profile_image_extensions_enabled': false,
      'responsive_web_graphql_timeline_navigation_enabled': true,
      'responsive_web_enhance_cards_enabled': false
    };
    const fieldToggles: Record<string, boolean> = {
      'withArticleRichContentState': false
    };
    const apiUrl: string = `https://x.com/i/api/graphql/${TW_GQL_QUERY_ID}/TweetResultByRestId` +
      `?variables=${encodeURIComponent(JSON.stringify(variables))}` +
      `&features=${encodeURIComponent(JSON.stringify(features))}` +
      `&fieldToggles=${encodeURIComponent(JSON.stringify(fieldToggles))}`;
    const headers: Record<string, string> = {
      'Authorization': `Bearer ${TW_GQL_BEARER}`,
      'Cookie': `auth_token=${authToken}; ct0=${ct0}`,
      'x-csrf-token': ct0,
      'x-twitter-auth-type': 'OAuth2Session',
      'x-twitter-client-language': 'en',
      'x-twitter-active-user': 'yes',
      'Referer': 'https://x.com/'
    };
    let resp: HttpTextResult;
    try {
      // r635：与前段一致——强制 IPv4 + 8s 短超时；gql 不跟跳（带凭证）保持 redirectsLeft=0
      resp = await ShareParser.requestText(apiUrl, http.RequestMethod.GET, DESKTOP_UA, headers, null, 0, true, 8000);
    } catch (e) {
      logWarn(`ShareParse tw gql miss reason=network id=${tweetId} msg=${redactLogText((e as Error).message ?? '')}`);
      outcome.miss = 'network';
      return outcome;
    }
    if (resp.code !== 200) {
      logWarn(`ShareParse tw gql miss reason=http-${resp.code} id=${tweetId}`);
      outcome.miss = `http-${resp.code}`;
      return outcome;
    }
    let root: Record<string, Object> | null = null;
    try {
      root = recOf(JSON.parse(resp.body));
    } catch (e) {
      root = null;
    }
    if (!root) {
      logWarn(`ShareParse tw gql miss reason=bad-data id=${tweetId}`);
      outcome.miss = 'bad-data';
      return outcome;
    }
    const dataRec: Record<string, Object> | null = recOf(root['data']);
    const tweetResult: Record<string, Object> | null = dataRec ? recOf(dataRec['tweetResult']) : null;
    const result: Record<string, Object> | null = tweetResult ? recOf(tweetResult['result']) : null;
    if (!result) {
      // GraphQL 层错误（errors 数组）：yt-dlp 同口径收集 message 定性；
      // 没有可用 result 就记 gql-errors 继续落 Web 兜底（message 只截断落日志、非凭证）
      const errors: Object[] | null = arrOf(root['errors']);
      let firstMsg: string = '';
      if (errors && errors.length > 0) {
        const e0: Record<string, Object> | null = recOf(errors[0]);
        if (e0) {
          firstMsg = strOf(e0['message']);
        }
      }
      if (firstMsg.length > 0) {
        logWarn(`ShareParse tw gql miss reason=gql-errors id=${tweetId} msg=${firstMsg.substring(0, 120)}`);
        outcome.miss = 'gql-errors';
      } else {
        logWarn(`ShareParse tw gql miss reason=structure id=${tweetId}`);
        outcome.miss = 'structure';
      }
      return outcome;
    }
    const typename: string = strOf(result['__typename']);
    if (typename === 'TweetTombstone') {
      logWarn(`ShareParse tw gql miss reason=tombstone id=${tweetId}`);
      outcome.miss = 'tombstone';
      return outcome;
    }
    if (typename === 'TweetUnavailable') {
      const reason: string = strOf(result['reason']);
      outcome.miss = `unavailable-${reason}`;
      if (reason === 'NsfwLoggedOut') {
        logLoginHint(LOGIN_HINT_TWITTER_EXPIRED);
        outcome.terminalMessage = `推特解析失败：${LOGIN_HINT_TWITTER_EXPIRED}`;
      } else if (reason === 'Protected') {
        outcome.terminalMessage = '推特解析失败：发推账号受保护且未关注，无法获取这条推文';
      } else {
        outcome.terminalMessage = `推特解析失败：推文不可用（${reason.length > 0 ? reason : '未知原因'}）`;
      }
      logWarn(`ShareParse tw gql miss reason=unavailable-${reason} id=${tweetId}`);
      return outcome;
    }
    let tweetObj: Record<string, Object> | null = null;
    if (typename === 'Tweet') {
      tweetObj = result;
    } else if (typename === 'TweetWithVisibilityResults') {
      tweetObj = recOf(result['tweet']);
    }
    const legacy: Record<string, Object> | null = tweetObj ? recOf(tweetObj['legacy']) : null;
    if (!legacy) {
      logWarn(`ShareParse tw gql miss reason=structure id=${tweetId} typename=${typename}`);
      outcome.miss = 'structure';
      return outcome;
    }
    let media: Object[] | null = null;
    const ext: Record<string, Object> | null = recOf(legacy['extended_entities']);
    if (ext) {
      media = arrOf(ext['media']);
    }
    if (media === null) {
      const ent: Record<string, Object> | null = recOf(legacy['entities']);
      if (ent) {
        media = arrOf(ent['media']);
      }
    }
    if (media === null || media.length === 0) {
      logWarn(`ShareParse tw gql miss reason=no-media id=${tweetId}`);
      outcome.miss = 'no-media';
      return outcome;
    }
    // 标题垫片：组装函数从 data['text'] 取正文，GraphQL 的正文在 legacy.full_text
    const shim: Record<string, Object> = {};
    shim['text'] = strOf(legacy['full_text']);
    const assembled: ShareParseResult | null =
      ShareParser.twitterResultFromData(shim, media, tweetId, 'gql');
    if (assembled === null) {
      logWarn(`ShareParse tw gql miss reason=no-media id=${tweetId}`);
      outcome.miss = 'no-media';
      return outcome;
    }
    outcome.result = assembled;
    return outcome;
  }

  // ---------------- 推特 Web 渲染兜底（r506 两段式第二段） ----------------

  /** 把隐藏 Web 轮询脚本返回的 JSON 文本解成 TwWebData（解不开返回 null，当作还没数据） */
  static parseTwWebData(payload: string): TwWebData | null {
    let obj: Record<string, Object> | null = null;
    try {
      obj = recOf(JSON.parse(payload));
    } catch (e) {
      return null;
    }
    if (!obj) {
      return null;
    }
    const d: TwWebData = new TwWebData();
    d.video = strOf(obj['v']);
    d.hasVideo = numOf(obj['hv']) > 0;
    d.title = strOf(obj['title']);
    d.desc = strOf(obj['desc']);
    const vids: Object[] | null = arrOf(obj['vids']);
    if (vids) {
      for (const n of vids) {
        const rec: Record<string, Object> | null = recOf(n);
        if (!rec) {
          continue;
        }
        const item: TwWebVideo = new TwWebVideo();
        item.url = strOf(rec['s']);
        item.poster = strOf(rec['p']);
        d.videos.push(item);
      }
    }
    const imgs: Object[] | null = arrOf(obj['imgs']);
    if (imgs) {
      for (const n of imgs) {
        const rec: Record<string, Object> | null = recOf(n);
        if (!rec) {
          continue;
        }
        const item: TwWebImage = new TwWebImage();
        item.url = strOf(rec['u']);
        item.width = numOf(rec['w']);
        item.height = numOf(rec['h']);
        if (item.url.length > 0) {
          d.images.push(item);
        }
      }
    }
    d.perf = strOf(obj['perf']);
    const perfs: Object[] | null = arrOf(obj['perfs']);
    if (perfs) {
      for (const n of perfs) {
        const s: string = strOf(n);
        if (s.length > 0) {
          d.perfVideos.push(s);
        }
      }
    }
    const svids: Object[] | null = arrOf(obj['svids']);
    if (svids) {
      for (const n of svids) {
        const s: string = strOf(n);
        if (s.length > 0) {
          d.stateVideoUrls.push(s);
        }
      }
    }
    const simgs: Object[] | null = arrOf(obj['simgs']);
    if (simgs) {
      for (const n of simgs) {
        const u: string = strOf(n);
        if (u.length > 0 && !d.images.some((im: TwWebImage): boolean => im.url.split('?')[0] === u.split('?')[0])) {
          const item: TwWebImage = new TwWebImage();
          item.url = u;
          d.images.push(item);
          d.stateImageCount++;
        }
      }
    }
    d.videoHint = numOf(obj['vhint']);
    d.revealGate = numOf(obj['reveal']) > 0;
    d.revealBtn = strOf(obj['btn']);
    d.gate = strOf(obj['gate']);
    d.auth = strOf(obj['auth']);
    const hl: Object | undefined = obj['htmlLen'];
    d.htmlLen = typeof hl === 'number' ? hl as number : -1;
    d.pageText = strOf(obj['text']);
    return d;
  }

  /**
   * r506：Web 轨图片过滤 + 原图组装（轮询日志的 kept 数与组装共用本口径）：
   * 只认 pbs.twimg.com 且路径带 /media/ 的（头像是 /profile_images/、表情
   * 是 /emoji/，脚本侧已预筛、这里再核一遍）；已加载的小图（宽或高不足
   * 200）剔除，未加载的（尺寸为 0）保留；同一照片的不同 name 尺寸变体
   * 按去查询串的基地址去重保序；地址一律换成 orig 原图口径（路径带扩
   * 展名时加 ?name=orig，无扩展名时按源地址的 format 参数拼
   * ?format=<fmt>&name=orig），扩展名随图带回供组装定文件名。
   */
  static twKeptImages(data: TwWebData): TwWebImage[] {
    const out: TwWebImage[] = [];
    const seen: Set<string> = new Set<string>();
    for (const img of data.images) {
      const u: string = img.url;
      if (!u.startsWith('http')) {
        continue;
      }
      // r751（审查 :3436）：hostname 精确等于 pbs.twimg.com，不看完整 URL 子串
      if (hostnameOf(u) !== 'pbs.twimg.com') {
        continue;
      }
      const path: string = u.split('?')[0];
      if (path.indexOf('/media/') < 0) {
        continue;
      }
      if ((img.width > 0 || img.height > 0) && (img.width < 200 || img.height < 200)) {
        continue;
      }
      // r751（审查 :3399）：去重键剥掉图片扩展名——同图 jpg/png 变体算一张，
      // 且尺寸过滤在去重之前，小缩略图被剔后状态原图不会被它挡住
      const dedupeKey: string = path.replace(/\.(jpe?g|png|webp)$/i, '');
      if (seen.has(dedupeKey)) {
        continue;
      }
      seen.add(dedupeKey);
      const item: TwWebImage = new TwWebImage();
      item.width = img.width;
      item.height = img.height;
      const dot: number = path.lastIndexOf('.');
      const pathExt: string = dot >= 0 ? path.substring(dot + 1).toLowerCase() : '';
      if (pathExt === 'jpg' || pathExt === 'jpeg' || pathExt === 'png' || pathExt === 'webp') {
        item.url = `${path}?name=orig`;
        item.ext = pathExt === 'jpeg' ? 'jpg' : pathExt;
      } else {
        let fmt: string = 'jpg';
        const q: number = u.indexOf('?');
        if (q >= 0) {
          const m: RegExpExecArray | null = /format=([a-z0-9]+)/i.exec(u.substring(q + 1));
          if (m && m[1]) {
            const f: string = m[1].toLowerCase();
            if (f === 'jpg' || f === 'jpeg' || f === 'png' || f === 'webp') {
              fmt = f === 'jpeg' ? 'jpg' : f;
            }
          }
        }
        item.url = `${path}?format=${fmt}&name=orig`;
        item.ext = fmt;
      }
      out.push(item);
      if (out.length >= 30) {
        break;
      }
    }
    return out;
  }

  /** r506：twimg 地址的路径（去查询串与锚点），去重与形态判定共用 */
  private static twPathOf(url: string): string {
    let p: string = url.split('?')[0];
    const hash: number = p.indexOf('#');
    if (hash >= 0) {
      p = p.substring(0, hash);
    }
    return p;
  }

  /** r506：是不是 video.twimg.com 的直链（MP4 / HLS 收集的域名门） */
  private static twIsTwimgVideo(url: string): boolean {
    if (!url.startsWith('http')) {
      return false;
    }
    // r751（审查 :3436）：hostname 精确匹配，子串伪装域名不认
    return ShareParser.hostOf(url) === 'video.twimg.com';
  }

  /**
   * r506：MP4 的媒体分组键——同一视频的不同清晰度变体挂在同一个媒体
   * 目录下（ext_tw_video/<媒体id>/… 或 amplify_video/<媒体id>/…），按
   * 「域名 + 前两段路径」归组；tweet_video（GIF）等没有媒体 id 段的按
   * 所在目录归组。
   */
  private static twMp4GroupKey(url: string): string {
    const path: string = ShareParser.twPathOf(url);
    const schemeEnd: number = path.indexOf('://');
    const rest: string = schemeEnd >= 0 ? path.substring(schemeEnd + 3) : path;
    const segs: string[] = rest.split('/');
    // segs[0] 是域名，segs[1] 起是路径段
    if (segs.length >= 3 && (segs[1] === 'ext_tw_video' || segs[1] === 'amplify_video')) {
      return `${segs[0]}/${segs[1]}/${segs[2]}`;
    }
    // r751（审查 :3504）：tweet_video（GIF）没有媒体 id 目录段，多个 GIF
    // 同目录会串组——用去查询串的完整路径作组键，一文件一组
    if (segs.length >= 2 && segs[1] === 'tweet_video') {
      return path.split('?')[0];
    }
    const slash: number = rest.lastIndexOf('/');
    return slash > 0 ? rest.substring(0, slash) : rest;
  }

  /** r506：从变体地址里抠分辨率面积（路径里的 1280x720 → 1280*720）；抠不到返回 0 */
  private static twResolutionArea(url: string): number {
    const m: RegExpExecArray | null = /\/(\d{3,4})x(\d{3,4})\//.exec(url);
    if (m && m[1] && m[2]) {
      return parseInt(m[1]) * parseInt(m[2]);
    }
    return 0;
  }

  /**
   * r506：Web 轨结果组装——视频在前、图片在后（与 syndication 口径一致）。
   * MP4 来源按可靠度：video 元素直链 → perf 条目 → 页面脚本扫描到的地址；
   * 按媒体分组、同组按分辨率降序（组内第一即该视频的最高档），单组时
   * ★ 档文件名用纯标题、多组时带序号防撞（口径同 twitterResultFromData）。
   * HLS 按媒体分组兜底（:3639）：已有 MP4 的组跳过，其余每组取一条
   * master（路径不带分辨率段的优先），文件名 .m3u8（引擎按地址后缀认
   * HLS、落盘时自动换成媒体后缀）。图片走 twKeptImages 的原图口径。
   * 什么都没有返回 null（继续等）。
   */
  static twitterWebResult(data: TwWebData): ShareParseResult | null {
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '推特';
    result.referer = 'https://x.com/';
    result.title = ShareParser.twWebTitle(data);
    const base: string = ShareParser.fileBase(result.title, '推特推文');

    // ---- MP4 收集（元素 → perf → 脚本扫描），按去查询串的路径去重 ----
    const mp4s: TwWebMp4[] = [];
    const seenMp4: Set<string> = new Set<string>();
    const pushMp4 = (u: string): void => {
      if (!ShareParser.twIsTwimgVideo(u)) {
        return;
      }
      const path: string = ShareParser.twPathOf(u);
      const low: string = path.toLowerCase();
      if (!low.endsWith('.mp4')) {
        return;
      }
      // r751：HLS 分片目录 /pu/pl/ 与 init/segment 等分段文件不是完整 MP4，不收
      if (low.includes('/pu/pl/')) {
        return;
      }
      const baseName: string = low.substring(low.lastIndexOf('/') + 1);
      if (/^(init|segment|seg|chunk|part|fragment|frag)[-_.]?[0-9]*\.mp4$/.test(baseName)) {
        return;
      }
      if (seenMp4.has(path)) {
        return;
      }
      seenMp4.add(path);
      const item: TwWebMp4 = new TwWebMp4();
      item.url = u;
      item.area = ShareParser.twResolutionArea(u);
      item.group = ShareParser.twMp4GroupKey(u);
      mp4s.push(item);
    };
    for (const rec of data.videos) {
      pushMp4(rec.url);
    }
    if (data.video.length > 0) {
      pushMp4(data.video);
    }
    for (const p of data.perfVideos) {
      pushMp4(p);
    }
    if (data.perf.length > 0) {
      pushMp4(data.perf);
    }
    for (const s of data.stateVideoUrls) {
      pushMp4(s);
    }
    // 分组保序（首见顺序），组内按分辨率降序
    const groupOrder: string[] = [];
    const groups: Map<string, TwWebMp4[]> = new Map<string, TwWebMp4[]>();
    for (const item of mp4s) {
      let g: TwWebMp4[] | undefined = groups.get(item.group);
      if (g === undefined) {
        g = [];
        groups.set(item.group, g);
        groupOrder.push(item.group);
      }
      g.push(item);
    }
    for (const key of groupOrder) {
      const g: TwWebMp4[] | undefined = groups.get(key);
      if (g) {
        g.sort((a: TwWebMp4, b: TwWebMp4) => b.area - a.area);
      }
    }

    const usedNames: string[] = [];
    const multiGroup: boolean = groupOrder.length > 1;
    for (let gi: number = 0; gi < groupOrder.length; gi++) {
      const g: TwWebMp4[] | undefined = groups.get(groupOrder[gi]);
      if (!g) {
        continue;
      }
      for (let k: number = 0; k < g.length; k++) {
        const v: TwWebMp4 = g[k];
        const isTop: boolean = k === 0;
        const q: string = ShareParser.twitterQualityLabel(v.url);
        let label: string = multiGroup ? `视频 ${gi + 1}` : '视频';
        if (q.length > 0) {
          label += ` ${q}`;
        }
        if (isTop && g.length > 1) {
          label += ' ★';
        }
        let fileName: string;
        if (isTop) {
          fileName = multiGroup ? `${base}_${gi + 1}.mp4` : `${base}.mp4`;
        } else {
          const suffix: string = q.length > 0 ? q : `v${k + 1}`;
          fileName = multiGroup ? `${base}_${gi + 1}-${suffix}.mp4` : `${base}-${suffix}.mp4`;
        }
        const c: ShareCandidate = new ShareCandidate();
        c.kind = 'video';
        c.url = v.url;
        c.label = label;
        c.fileName = ShareParser.dedupeFileName(fileName, usedNames);
        c.platform = result.platform;
        c.referer = result.referer;
        // r511：组标记——组号 gi+1、组首（分辨率最高）标 twTop，供直下选档
        c.twGroup = gi + 1;
        c.twTop = isTop;
        result.candidates.push(c);
      }
    }

    // ---- HLS 兜底（审查 :3639）：按媒体分组分别选，不再以整条推文有无
    // MP4 为条件、也不再最多 1 个。已有 MP4 的组跳过（MP4 更可靠），
    // 其余每组取一条（master 优先：路径不带分辨率段的替换带段的）；
    // 音频播放列表（/aud/、/audio/、文件名带 audio 段）不收。
    // 文件名 .m3u8（引擎按地址后缀认 HLS、落盘时自动换成媒体后缀）。
    const mp4GroupKeys: Set<string> = new Set<string>();
    for (const cand of result.candidates) {
      if (cand.kind === 'video') {
        mp4GroupKeys.add(ShareParser.twMp4GroupKey(cand.url));
      }
    }
    const hlsByGroup: Map<string, string> = new Map<string, string>();
    const hlsGroupKeys: string[] = [];
    const scanHls = (u: string): void => {
      if (!ShareParser.twIsTwimgVideo(u)) {
        return;
      }
      const path: string = ShareParser.twPathOf(u);
      const low: string = path.toLowerCase();
      if (!low.endsWith('.m3u8')) {
        return;
      }
      const baseName: string = low.substring(low.lastIndexOf('/') + 1);
      if (low.includes('/aud/') || low.includes('/audio/') ||
        /(^|[-_.])audio([-_.]|$)/.test(baseName)) {
        return;
      }
      const key: string = ShareParser.twMp4GroupKey(u);
      if (mp4GroupKeys.has(key)) {
        return;
      }
      const existing: string | undefined = hlsByGroup.get(key);
      if (existing === undefined) {
        hlsGroupKeys.push(key);
        hlsByGroup.set(key, u);
        return;
      }
      // master 清单的路径不带分辨率段；已存的是变体清单、新来的是 master 时替换
      if (/\/\d{3,4}x\d{3,4}\//.test(ShareParser.twPathOf(existing)) &&
        !/\/\d{3,4}x\d{3,4}\//.test(low)) {
        hlsByGroup.set(key, u);
      }
    };
    for (const rec of data.videos) {
      scanHls(rec.url);
    }
    if (data.video.length > 0) {
      scanHls(data.video);
    }
    for (const p of data.perfVideos) {
      scanHls(p);
    }
    if (data.perf.length > 0) {
      scanHls(data.perf);
    }
    for (const s of data.stateVideoUrls) {
      scanHls(s);
    }
    const totalGroups: number = mp4GroupKeys.size + hlsGroupKeys.length;
    for (let i: number = 0; i < hlsGroupKeys.length; i++) {
      const hlsUrl: string | undefined = hlsByGroup.get(hlsGroupKeys[i]);
      if (hlsUrl === undefined) {
        continue;
      }
      const groupNo: number = mp4GroupKeys.size + i + 1;
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'video';
      c.url = hlsUrl;
      c.label = totalGroups === 1 ? '视频' : `视频 ${groupNo}`;
      c.fileName = ShareParser.dedupeFileName(
        totalGroups === 1 ? `${base}.m3u8` : `${base}_hls_${groupNo}.m3u8`, usedNames);
      c.platform = result.platform;
      c.referer = result.referer;
      // r511/r751：HLS 组号接在 MP4 组之后不撞号，自组即最高档
      c.twGroup = groupNo;
      c.twTop = true;
      result.candidates.push(c);
    }

    // ---- 图片（原图口径） ----
    const kept: TwWebImage[] = ShareParser.twKeptImages(data);
    let imgIdx: number = 0;
    for (const img of kept) {
      imgIdx++;
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'image';
      c.url = img.url;
      c.label = `图片 ${imgIdx}`;
      c.fileName = `${base}_${imgIdx}.${img.ext}`;
      c.platform = result.platform;
      c.referer = result.referer;
      result.candidates.push(c);
    }

    if (result.candidates.length === 0) {
      return null;
    }
    return result;
  }

  /**
   * r506：Web 轨标题——og:description 一般就是推文正文，优先用它（清
   * 洗口径与 syndication 一致：去 t.co 短链、合并空白、截断 100 字）；
   * 没有时退回 document.title 并剥 X 的标题壳（「用户名 on X: "…" / X」
   * 取引号里的正文，剥不掉就整串截断用）；都为空兜底「推特推文」。
   */
  private static twWebTitle(data: TwWebData): string {
    let t: string = data.desc.replace(/https:\/\/t\.co\/[A-Za-z0-9]+/g, ' ');
    t = t.replace(/[\r\n]+/g, ' ').replace(/ +/g, ' ').trim();
    t = ShareParser.truncateSafe(t, 100);
    // r625：gate 在场时 desc 可能是敏感警告文案本身（r506 假成功标题），不拿它当标题/文件名
    const tLow: string = t.toLowerCase();
    const warnLike: boolean =
      tLow.indexOf('sensitive content') >= 0 || tLow.indexOf('may contain sensitive') >= 0 ||
      tLow.indexOf('age-restricted') >= 0 || tLow.indexOf('adult content') >= 0 ||
      tLow.indexOf('log in to view') >= 0 || tLow.indexOf('sign in to view') >= 0 ||
      t.indexOf('敏感内容') >= 0 || t.indexOf('年龄限制') >= 0 || t.indexOf('成人内容') >= 0 ||
      t.indexOf('登录后查看') >= 0 || t.indexOf('需要登录') >= 0;
    if (t.length > 0 && !warnLike) {
      return t;
    }
    let raw: string = data.title.trim();
    if (raw.endsWith(' / X')) {
      raw = raw.substring(0, raw.length - 4).trim();
    }
    const onIdx: number = raw.indexOf(' on X: ');
    if (onIdx >= 0) {
      raw = raw.substring(onIdx + 7).trim();
      if (raw.length >= 2 &&
        ((raw.startsWith('"') && raw.endsWith('"')) || (raw.startsWith('“') && raw.endsWith('”')))) {
        raw = raw.substring(1, raw.length - 1).trim();
      }
    }
    raw = ShareParser.truncateSafe(raw, 100);
    const rawLow: string = raw.toLowerCase();
    const rawWarn: boolean = rawLow.indexOf('sensitive content') >= 0 ||
      rawLow.indexOf('age-restricted') >= 0 || rawLow.indexOf('adult content') >= 0 ||
      raw.indexOf('敏感内容') >= 0 || raw.indexOf('年龄限制') >= 0 || raw.indexOf('成人内容') >= 0;
    return raw.length > 0 && !rawWarn ? raw : '推特推文';
  }

  // ---------------- 共享工具 ----------------

  /**
   * r751（审查 :3770）：只把字符串外的裸 undefined 换成 null。扫描时跟踪
   * 字符串/转义状态，字符串内容里的 undefined 原样保留；标识符边界
   * （前后是 [a-zA-Z0-9_$]）的也不动（如 myundefined、undefinedX）。
   */
  private static replaceBareUndefined(text: string): string {
    const word: string = 'undefined';
    const ident: RegExp = /[a-zA-Z0-9_$]/;
    let inString: boolean = false;
    let escaped: boolean = false;
    let lastCut: number = 0;
    const parts: string[] = [];
    for (let i: number = 0; i < text.length; i++) {
      const ch: string = text.charAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch === '\\') {
          escaped = true;
        } else if (ch === '"') {
          inString = false;
        }
        continue;
      }
      if (ch === '"') {
        inString = true;
        continue;
      }
      if (ch !== 'u' || !text.startsWith(word, i)) {
        continue;
      }
      const end: number = i + word.length;
      const prevBad: boolean = i > 0 && ident.test(text.charAt(i - 1));
      const nextBad: boolean = end < text.length && ident.test(text.charAt(end));
      if (prevBad || nextBad) {
        continue;
      }
      parts.push(text.substring(lastCut, i));
      parts.push('null');
      lastCut = end;
      i = end - 1;
    }
    if (lastCut === 0) {
      return text;
    }
    parts.push(text.substring(lastCut));
    return parts.join('');
  }

  /**
   * 从 HTML 里切出 `marker = {…}` 的 JSON 并解析（r751）：逐个找 marker
   * 出现处，要求其后（跳空白）是单个 =（不是 == / =>）、再跳空白是 {，
   * 然后按括号配平（认字符串/转义）切出完整对象，不再取到 script 闭合
   * 标签为止；解析失败落日志并继续找下一处 marker。小红书的状态块有裸
   * undefined，解析前用 replaceBareUndefined 只换字符串外的。
   */
  private static sliceJson(html: string, marker: string, platformName: string): Record<string, Object> | null {
    let searchFrom: number = 0;
    while (searchFrom < html.length) {
      const mIdx: number = html.indexOf(marker, searchFrom);
      if (mIdx < 0) {
        return null;
      }
      searchFrom = mIdx + marker.length;
      let i: number = searchFrom;
      while (i < html.length && /\s/.test(html.charAt(i))) {
        i++;
      }
      if (html.charAt(i) !== '=' || html.charAt(i + 1) === '=' || html.charAt(i + 1) === '>') {
        continue;
      }
      i++;
      while (i < html.length && /\s/.test(html.charAt(i))) {
        i++;
      }
      if (html.charAt(i) !== '{') {
        continue;
      }
      const start: number = i;
      let depth: number = 0;
      let inString: boolean = false;
      let escaped: boolean = false;
      let end: number = -1;
      for (let j: number = start; j < html.length; j++) {
        const ch: string = html.charAt(j);
        if (inString) {
          if (escaped) {
            escaped = false;
          } else if (ch === '\\') {
            escaped = true;
          } else if (ch === '"') {
            inString = false;
          }
          continue;
        }
        if (ch === '"') {
          inString = true;
        } else if (ch === '{') {
          depth++;
        } else if (ch === '}') {
          depth--;
          if (depth === 0) {
            end = j;
            break;
          }
        }
      }
      if (end < 0) {
        continue;
      }
      let jsonText: string = html.substring(start, end + 1);
      if (platformName === '小红书') {
        jsonText = ShareParser.replaceBareUndefined(jsonText);
      }
      try {
        const parsed: Record<string, Object> | null = recOf(JSON.parse(jsonText));
        if (parsed !== null) {
          return parsed;
        }
      } catch (e) {
        logWarn(`${platformName} 状态 JSON 解析失败: ${redactLogText((e as Error).message ?? '')}`);
      }
    }
    return null;
  }
}
