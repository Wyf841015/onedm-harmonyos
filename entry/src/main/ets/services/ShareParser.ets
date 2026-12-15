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
import { logInfo, logWarn } from '../utils/Logger';
import { ShareResolverRegistry, ShareResolver } from './ShareResolverRegistry';
import { HashUtil } from './HashUtil';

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
  platform: string = '';
  title: string = '';
  referer: string = '';
  candidates: ShareCandidate[] = [];
  /** r340：字幕轨道（仅 YouTube 解析填充，其余平台恒空） */
  captions: ShareCaptionTrack[] = [];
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
const YOUTUBE_ANDROID_UA: string = 'com.google.android.youtube/21.26.364 (Linux; U; Android 11) gzip';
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

/** r601：streamingData.formats 里是否有「声画同文件」的 progressive 直链。
 *  formats 数组本就是合并流（video+audio 同 mp4，itag 18=360p / 22=720p），
 *  只要其中一项带明文 url，下到的就是有声文件，无需拉音频合并。 */
function formatsHaveProgressive(sd: Record<string, Object> | null): boolean {
  if (!sd) {
    return false;
  }
  const fmts: Object[] = arrOf(sd['formats']) ?? [];
  for (const node of fmts) {
    const f: Record<string, Object> | null = recOf(node);
    if (!f || strOf(f['url']).length === 0) {
      continue;
    }
    const itag: number = numOf(f['itag']);
    const mime: string = strOf(f['mimeType']);
    // 真 progressive：itag 18/22，或 mimeType 是 video/ 且不是明确的纯视频流标记
    // （formats 数组本身就是合并流，这里再认 itag 兜底，避免个别客户端把它塞进 adaptiveFormats）
    if (itag === 18 || itag === 22 || mime.indexOf('video/') === 0) {
      return true;
    }
  }
  return false;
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
    throw new Error('暂不支持该链接，目前支持抖音 / 小红书 / YouTube / 推特');
  }

  /** 从任意粘贴文本里抠出第一个 http(s) 链接（分享文案前后都混着文字） */
  static extractShareUrl(text: string): string {
    let start: number = text.indexOf('https://');
    const alt: number = text.indexOf('http://');
    if (alt >= 0 && (start < 0 || alt < start)) {
      start = alt;
    }
    if (start < 0) {
      return '';
    }
    let end: number = start;
    while (end < text.length) {
      const ch: string = text.charAt(end);
      if (ch === ' ' || ch === '\n' || ch === '\r' || ch === '\t' || ch === '"' || ch === "'" ||
        ch === '<' || ch === '>' || ch === '　') {
        break;
      }
      // r497：链接后紧贴中文时也在这里停（URL 本身不会含原始中文字符），
      // 免得把后面的文案吞进链接；覆盖汉字、CJK 标点与全角符号三段
      const code: number = text.charCodeAt(end);
      if ((code >= 0x3400 && code <= 0x4DBF) || (code >= 0x4E00 && code <= 0x9FFF) ||
        (code >= 0x3000 && code <= 0x303F) || (code >= 0xFF00 && code <= 0xFFEF)) {
        break;
      }
      end++;
    }
    let url: string = text.substring(start, end);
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

  /** 按域名认平台：'douyin' | 'xhs' | 'youtube' | ''（不认识） */
  static detectPlatform(url: string): string {
    const u: string = url.toLowerCase();
    if (u.indexOf('douyin.com') >= 0 || u.indexOf('iesdouyin.com') >= 0) {
      return 'douyin';
    }
    // 小红书：主站 xiaohongshu.com（含 /discovery/item/、/explore/ 等路径）与
    // 官方短链 xhslink.com / xhslink.cn（r497 补 .cn，含 /o/ 短链路径）；
    // r498 补海外落点 rednote.com（短链跟跳的实际落点，长链直贴也要能认）
    if (u.indexOf('xiaohongshu.com') >= 0 || u.indexOf('xhslink.com') >= 0 ||
      u.indexOf('xhslink.cn') >= 0 || u.indexOf('rednote.com') >= 0) {
      return 'xhs';
    }
    if (u.indexOf('youtube.com') >= 0 || u.indexOf('youtu.be') >= 0) {
      return 'youtube';
    }
    // r504：推特 / X——x.com 太短，整串子串匹配会误伤 max.com 之类域名，
    // 改按 host 精确认：x.com / twitter.com 本体及其任意子域
    const host: string = ShareParser.hostOf(url);
    if (host === 'x.com' || host.endsWith('.x.com') ||
      host === 'twitter.com' || host.endsWith('.twitter.com')) {
      return 'twitter';
    }
    return '';
  }

  /** 从链接里抠出小写域名（去掉 scheme、路径与端口），只供日志定性用 */
  private static hostOf(url: string): string {
    let s: string = url;
    const scheme: number = s.indexOf('://');
    if (scheme >= 0) {
      s = s.substring(scheme + 3);
    }
    const slash: number = s.indexOf('/');
    if (slash >= 0) {
      s = s.substring(0, slash);
    }
    const colon: number = s.indexOf(':');
    if (colon >= 0) {
      s = s.substring(0, colon);
    }
    return s.toLowerCase();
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
   * 底层请求：header 里塞 UA 与附加头；3xx 且还有跳数时按 Location 相对解析后重发 GET。
   * r313：改成循环式跟跳并记录 finalUrl（抖音短链跟跳只需要最终地址、正文丢弃，
   * 递归版拿不到落点）；对外行为与旧递归版一致（跟跳都用 GET、不带 body、透传附加头）。
   */
  private static async requestText(url: string, method: http.RequestMethod, ua: string,
    extraHeaders: Record<string, string> | null, body: string | null,
    redirectsLeft: number, forceIPv4: boolean = false,
    timeoutMs: number = 15000): Promise<HttpTextResult> {
    const header: Record<string, string> = { 'User-Agent': ua };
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
      // r599：YouTube 整条链路（visitorData + player API）强制 IPv4——
      // 用户 IPv6 出口段被 googlevideo 网络层封禁，且 URL 里的 ip= 参数
      // 必须与下载出口同族，故解析也必须 IPv4（对齐 yt-dlp --force-ipv4）。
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
        // r613：把被吞掉的真实网络错误（超时 / DNS / TLS）打出来——此前调用方只拿到
        // 硬编码的 http=0，日志完全看不出是「网络不通」还是「服务端拒绝」。
        logWarn(`ShareParse HTTP异常 url=${current} ipv4=${forceIPv4} msg=${(e as Error).message}`);
        throw e as Error;
      } finally {
        request.destroy();
      }
      if (hopsLeft > 0 && loc.length > 0 &&
        (code === 301 || code === 302 || code === 303 || code === 307 || code === 308)) {
        current = ShareParser.resolveRedirect(current, loc);
        currentMethod = http.RequestMethod.GET;
        currentBody = null;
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

  /** 把 Location 相对地址拼回绝对地址（绝对 / 协议相对 / 根相对 / 同目录相对） */
  private static resolveRedirect(base: string, loc: string): string {
    if (loc.startsWith('http://') || loc.startsWith('https://')) {
      return loc;
    }
    const schemeEnd: number = base.indexOf('://');
    if (loc.startsWith('//')) {
      return (schemeEnd > 0 ? base.substring(0, schemeEnd) : 'https') + ':' + loc;
    }
    if (loc.startsWith('/')) {
      if (schemeEnd > 0) {
        const hostEnd: number = base.indexOf('/', schemeEnd + 3);
        const origin: string = hostEnd > 0 ? base.substring(0, hostEnd) : base;
        return origin + loc;
      }
      return loc;
    }
    const q: number = base.indexOf('?');
    const clean: string = q > 0 ? base.substring(0, q) : base;
    const slash: number = clean.lastIndexOf('/');
    return (slash > 0 ? clean.substring(0, slash + 1) : clean + '/') + loc;
  }

  /** 文件名基底：标题截断 50 字，空了用平台兜底名（引擎建任务时还会再 sanitize 一遍） */
  private static fileBase(title: string, fallback: string): string {
    let t: string = title.trim();
    if (t.length > 50) {
      t = t.substring(0, 50);
    }
    return t.length > 0 ? t : fallback;
  }

  /** 从图片直链猜扩展名（认不出来按 jpg） */
  private static imageExt(url: string): string {
    const path: string = url.split('?')[0].toLowerCase();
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
   * 第一段：把抖音链接落成最终分享地址。
   * 输入本身带 /video/数字 或 /note/数字 的（完整分享地址）直接用，不发请求；
   * 短链（v.douyin.com）用 GET 跟跳到底（正文丢弃，只取落点地址）。
   * 作品 id 能从最终地址里抠出来就一并带回（抠不到也不算失败，Web 提取不依赖它）。
   * r496：落点定案后落一行 resolved 日志；跟跳请求失败不再抛错——原样把
   * 输入链接当落点带回，隐藏 Web 加载它时自己会跟跳（旧口径一抛错就全盘
   * 失败，真机实证 HTTP 层回过「Internal error」、连页面都没见着就报了失败）。
   */
  static async douyinShareTarget(inputUrl: string): Promise<DouyinShareTarget> {
    const out: DouyinShareTarget = new DouyinShareTarget();
    const directId: string = ShareParser.extractDouyinId(inputUrl);
    if (directId.length > 0) {
      out.finalUrl = inputUrl;
      out.itemId = directId;
      logInfo(`ShareParse douyin resolved id=${directId}`);
      return out;
    }
    let r: HttpTextResult;
    try {
      r = await ShareParser.requestText(inputUrl, http.RequestMethod.GET, IPHONE_UA, null, null, 5);
    } catch (e) {
      logWarn(`ShareParse douyin resolve failed msg=${(e as Error).message} fallback=raw-url`);
      out.finalUrl = inputUrl;
      out.itemId = '';
      return out;
    }
    out.finalUrl = r.finalUrl.length > 0 ? r.finalUrl : inputUrl;
    out.itemId = ShareParser.extractDouyinId(out.finalUrl);
    logInfo(`ShareParse douyin resolved id=${out.itemId.length > 0 ? out.itemId : '-'}`);
    return out;
  }

  /** 从 /video/数字 或 /note/数字 里抠作品 id（至少 6 位数字才认） */
  private static extractDouyinId(url: string): string {
    const markers: string[] = ['/video/', '/note/'];
    for (const m of markers) {
      const idx: number = url.indexOf(m);
      if (idx < 0) {
        continue;
      }
      let id: string = '';
      for (let i: number = idx + m.length; i < url.length; i++) {
        const ch: string = url.charAt(i);
        if (ch >= '0' && ch <= '9') {
          id += ch;
        } else {
          break;
        }
      }
      if (id.length >= 6) {
        return id;
      }
    }
    return '';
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
    const rimgs: Object[] | null = arrOf(obj['rimgs']);
    if (rimgs) {
      for (const n of rimgs) {
        const u: string = strOf(n);
        if (u.startsWith('http')) {
          d.routerImages.push(u);
        }
      }
    }
    const rlive: Object[] | null = arrOf(obj['rlive']);
    if (rlive) {
      for (const n of rlive) {
        d.routerLive.push(strOf(n));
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

  /** r624：两条抖音媒体地址是否同一资源（忽略签名 query/fragment） */
  static sameDouyinMediaUrl(a: string, b: string): boolean {
    if (a.length === 0 || b.length === 0) {
      return false;
    }
    return a.split('?')[0].split('#')[0] === b.split('?')[0].split('#')[0];
  }

  /**
   * r622：畸形 play URL 净化——video_id 参数里嵌了完整 http(s) 地址时严禁原样
   * 交付：内层是音频返回空（调用方归 audio/继续等），内层是真视频直链则解包
   * 取内层；正常 video_id=<id> 原样返回。
   */
  static sanitizeDouyinPlayUrl(url: string): string {
    const marker: string = 'video_id=';
    const at: number = url.indexOf(marker);
    if (at < 0) {
      return ShareParser.isDouyinAudioUrl(url) ? '' : url;
    }
    let inner: string = url.substring(at + marker.length);
    const amp: number = inner.indexOf('&');
    if (amp >= 0) {
      inner = inner.substring(0, amp);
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
   * 图文版结果：图片先按抖音 CDN 域名过滤（byteimg / snssdk / douyinpic / bytecdn），
   * 去重保序后全量组装（r329 起不再按仓库丢弃，多仓库只落观察日志）；一张都没有返回 null。
   * 页面里有 video 元素时不要调这个方法——
   * 那是视频作品还没给出地址，封面图混进来会误报（调用方负责判断）。
   */
  static douyinImageResultFromWeb(data: DouyinWebData): ShareParseResult | null {
    const hosts: string[] = ['byteimg', 'snssdk', 'douyinpic', 'bytecdn'];
    const seen: Set<string> = new Set<string>();
    const urls: string[] = [];
    for (const u of data.images) {
      const low: string = u.toLowerCase();
      let ok: boolean = false;
      for (const h of hosts) {
        if (low.indexOf(h) >= 0) {
          ok = true;
          break;
        }
      }
      if (!ok || seen.has(u)) {
        continue;
      }
      seen.add(u);
      urls.push(u);
    }
    if (urls.length === 0) {
      return null;
    }
    // r329：r324 的仓库分组丢弃已删除——它误丢过异仓库正片（slides 五图只剩四图，
    // 20:24 与 20:57 两次实证）；表情混入改由 r328 的 scriptids 成员资格在页面侧分离。
    // 这里全量保留，跨仓库时只落一行 buckets 观察日志，不改变结果。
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
   * 小红书：分享页 HTML 里有 window.__INITIAL_STATE__，笔记在 note.noteDetailMap
   * 第一个条目的 note 里。状态块里有裸的 undefined 值，JSON.parse 前先换成 null。
   */
  /** r585：public 供 ShareResolverRegistry 插件委托调用（行为不变） */
  static async parseXiaohongshu(shareUrl: string): Promise<ShareParseResult> {
    let html: string;
    try {
      html = await ShareParser.fetchText(shareUrl, DESKTOP_UA);
    } catch (e) {
      throw new Error(`小红书解析失败：${(e as Error).message}`);
    }
    const data: Record<string, Object> | null = ShareParser.sliceJson(
      html, 'window.__INITIAL_STATE__', '小红书');
    if (!data) {
      throw new Error('小红书解析失败：未找到笔记数据');
    }
    let note: Record<string, Object> | null = null;
    const noteStore: Record<string, Object> | null = recOf(data['note']);
    if (noteStore) {
      const map: Record<string, Object> | null = recOf(noteStore['noteDetailMap']);
      if (map) {
        const keys: string[] = Object.keys(map);
        if (keys.length > 0) {
          const entry: Record<string, Object> | null = recOf(map[keys[0]]);
          if (entry) {
            note = recOf(entry['note']);
          }
        }
      }
    }
    if (!note) {
      note = ShareParser.findXhsNote(data, 0);
    }
    if (!note) {
      throw new Error('小红书解析失败：未找到笔记数据');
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

    const videoRec: Record<string, Object> | null = recOf(note['video']);
    if (videoRec) {
      let vUrl: string = '';
      const media: Record<string, Object> | null = recOf(videoRec['media']);
      const stream: Record<string, Object> | null = media ? recOf(media['stream']) : null;
      if (stream) {
        const h264: Object[] | null = arrOf(stream['h264']);
        if (h264 && h264.length > 0) {
          const first: Record<string, Object> | null = recOf(h264[0]);
          vUrl = first ? strOf(first['masterUrl']) : '';
        }
        if (vUrl.length === 0) {
          const h265: Object[] | null = arrOf(stream['h265']);
          if (h265 && h265.length > 0) {
            const first: Record<string, Object> | null = recOf(h265[0]);
            vUrl = first ? strOf(first['masterUrl']) : '';
          }
        }
      }
      if (vUrl.length === 0) {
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
    }
    const imageList: Object[] | null = arrOf(note['imageList']);
    if (imageList) {
      let imgIdx: number = 0;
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
        if (iUrl.length === 0) {
          continue;
        }
        imgIdx++;
        const c: ShareCandidate = new ShareCandidate();
        c.kind = 'image';
        c.url = iUrl;
        c.label = `图片 ${imgIdx}`;
        c.fileName = `${base}_${imgIdx}.${ShareParser.imageExt(iUrl)}`;
        c.platform = result.platform;
        c.referer = result.referer;
        result.candidates.push(c);
      }
    }
    if (result.candidates.length === 0) {
      throw new Error('小红书解析失败：未找到可下载的视频或图片');
    }
    logWarn(`小红书解析成功: ${result.title}，${result.candidates.length} 个媒体`);
    return result;
  }

  /** 结构路径没命中时的兜底：找带 imageList、或带 video 且有标题的对象 */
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
    if (rec['imageList'] !== undefined ||
      (rec['video'] !== undefined && (rec['title'] !== undefined || rec['desc'] !== undefined))) {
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
      logInfo(`ShareParse xhs http miss msg=${(e as Error).message}`);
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
      return r.finalUrl.length > 0 ? r.finalUrl : inputUrl;
    } catch (e) {
      logWarn(`ShareParse xhs resolve failed msg=${(e as Error).message} fallback=raw-url`);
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
   * r498：图文候选过滤——域名认小红书 / rednote 系图片 CDN（sns-webpic、
   * sns-img、ci.xiaohongshu.com、rednotecdn、xhscdn），剔除头像 / 静态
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
   * r500：带路径围栏与统计的过滤——r499 真机厦门实况笔记本体只有 3 张
   * 照片却出了 11 张图，多出来的是评论区图（路径形如 …/comment/1040g2h…）
   * 等杂图：它们同 CDN、尺寸也够大、又没被别的笔记链接包住，r498 的
   * 内容过滤拦不住。围栏两层（与预选叠加）：
   * 一、硬剔评论区：路径带 /comment/ 段的一律不要（任何模式下都剔）。
   * 二、本体白名单：路径任一段是 notes / note 或以 notes_ / note_ 开头
   * 才算笔记本体图（真机样本：本体是 notes_pre_post / notes_uhdr 段，
   * 评论图是 comment 段，作者头像等杂图也没有 notes 段）。
   * 白名单一张都没剩下时不把整页打死：退回「预选减评论图」交付（页面
   * 图路径哪天换了格式不至于全灭），fenced=false 标明这次没围住。
   * dropped 是围栏相对预选剔掉的张数，轮询日志据此核对。
   * 注意：本函数只被 Web 轨调用；HTTP 首试（parseXiaohongshu）的结构化
   * 数据本来就是笔记本体，不经这里、不套围栏。
   */
  static xhsFilterImages(data: XhsWebData): XhsFilterResult {
    const hosts: string[] = ['sns-webpic', 'sns-img', 'ci.xiaohongshu.com', 'rednotecdn', 'xhscdn'];
    const seen: Set<string> = new Set<string>();
    const pre: XhsWebImage[] = [];
    for (const img of data.images) {
      const u: string = img.url;
      if (!u.startsWith('http')) {
        continue;
      }
      const low: string = u.toLowerCase();
      let ok: boolean = false;
      for (const h of hosts) {
        if (low.indexOf(h) >= 0) {
          ok = true;
          break;
        }
      }
      if (!ok) {
        continue;
      }
      if (low.indexOf('avatar') >= 0 || low.indexOf('qrcode') >= 0 ||
        low.indexOf('qr_code') >= 0 || low.indexOf('picasso-static') >= 0 ||
        low.indexOf('fe-platform') >= 0) {
        continue;
      }
      if ((img.width > 0 || img.height > 0) && (img.width < 200 || img.height < 200)) {
        continue;
      }
      const key: string = ShareParser.xhsImageBaseKey(u);
      if (seen.has(key)) {
        continue;
      }
      seen.add(key);
      pre.push(img);
      if (pre.length >= 30) {
        break;
      }
    }
    const result: XhsFilterResult = new XhsFilterResult();
    const noComment: XhsWebImage[] = [];
    const body: XhsWebImage[] = [];
    for (const img of pre) {
      if (ShareParser.xhsIsCommentImage(img.url)) {
        continue;
      }
      noComment.push(img);
      if (ShareParser.xhsIsNoteBodyImage(img.url)) {
        body.push(img);
      }
    }
    if (body.length > 0) {
      result.kept = body;
      result.dropped = pre.length - body.length;
      result.fenced = true;
    } else {
      result.kept = noComment;
      result.dropped = pre.length - noComment.length;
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

  /** 静图候选按页面顺序全量压进结果（图文 / 混合共用），返回压入张数 */
  private static pushXhsImageCandidates(result: ShareParseResult, kept: XhsWebImage[]): number {
    const base: string = ShareParser.fileBase(result.title, '小红书笔记');
    let idx: number = 0;
    for (const img of kept) {
      idx++;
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
    ShareParser.pushXhsImageCandidates(result, kept);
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
   */
  /** r585：public 供 ShareResolverRegistry 插件委托调用（行为不变） */
  static async parseYoutube(pageUrl: string): Promise<ShareParseResult> {
    const videoId: string = ShareParser.extractYoutubeId(pageUrl);
    if (videoId.length === 0) {
      throw new Error('YouTube 解析失败：无法识别视频 ID');
    }
    // r340：先取 visitorData 再发 player 请求。旧客户端 19.09.37 已被 YouTube
    // 下线，且如今不带 visitorData 的请求会被以 FAILED_PRECONDITION 拒掉
    // （HTTP 400，本地与真机都实测中招——这正是 r312 起 YouTube 解析全灭的原因；
    // 配方照 yt-dlp 现行客户端定义：版本 21.26.364 + 首页抠 visitorData）。
    // 取不到就照常发（不带），并落一行日志标记。
    let visitorData: string = '';
    // r613：区分「网络不通」与「页面里没匹配到 visitorData」——只有前者才快速失败。
    // 之前两者都被吞成 visitorData=missing，然后 8 个客户端各空等 15s（共 2 分钟）
    // 再误报「需要登录」，用户白等还被误导去登录。
    let homeNetFailed: boolean = false;
    try {
      const home: string = await ShareParser.fetchText('https://www.youtube.com/', DESKTOP_UA, undefined, true);
      const m: RegExpExecArray | null = /"visitorData":"([^"]+)"/.exec(home);
      if (m && m[1]) {
        visitorData = m[1];
      }
    } catch (e) {
      visitorData = '';
      homeNetFailed = true;
      logWarn(`ShareParse youtube 首页不可达，判定为网络问题 msg=${(e as Error).message}`);
    }
    logInfo(`ShareParse youtube visitorData=${visitorData.length > 0 ? 'ok' : 'missing'} homeNetFailed=${homeNetFailed}`);
    if (homeNetFailed) {
      throw new Error('无法连接 YouTube 服务器（网络超时或被阻断），请检查网络/代理/VPN 后重试，与账号登录无关');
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
    const cookieKeys: string = ShareParser.cookieKeyNames(sessionCookie);
    const authHeader: string = await ShareParser.youtubeSapisidAuth(sessionCookie);
    logInfo(`ShareParse youtube Cookie键=${cookieKeys.length > 0 ? cookieKeys : 'empty'} SAPISIDHASH=${authHeader.length > 0 ? 'ok' : 'missing'}`);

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
    const profiles: string[] = ['ANDROID_VR', 'MWEB', 'WEB_EMBEDDED', 'ANDROID', 'VISIONOS', 'IOS', 'TV', 'WEB'];
    let firstReason: string = '';
    let sawAgeGate: boolean = false;
    let sawBotGate: boolean = false;
    // 两阶段：阶段 1 只要 progressive 有声直链；阶段 2 退回任意直链（分离流）。
    // 收集所有 status=OK 且有直链的结果，阶段 1 无 progressive 时逐个退回。
    const fallbackDatas: Record<string, Object>[] = [];
    const fallbackProfiles: string[] = [];
    for (const profile of profiles) {
      const outcome: YoutubePlayerOutcome = await ShareParser.youtubePlayerRequest(
        profile, videoId, visitorData, sessionCookie, authHeader);
      if (outcome.httpCode !== 200 || !outcome.data) {
        logWarn(`ShareParse youtube[${profile}] 请求失败 http=${outcome.httpCode} msg=${outcome.errorMsg}`);
        continue;
      }
      const data: Record<string, Object> = outcome.data as Record<string, Object>;
      const ps: Record<string, Object> | null = recOf(data['playabilityStatus']);
      const status: string = ps ? strOf(ps['status']) : '';
      const reason: string = ps ? strOf(ps['reason']) : '';
      // r596：不可播放不再立即抛错退出——记录信号后继续试下一个客户端，
      // 否则 TV 的 bot 验证会中断 IOS/WEB 的回退机会。
      if (status !== 'OK') {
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
      // status=OK 但全无直链 → SABR-only，换下一个客户端
      if (!outcome.hasUrl) {
        ShareParser.logYoutubeNoUrlDiagnostic(recOf(data['streamingData']));
        logWarn(`ShareParse youtube[${profile}] status=OK 但无直链（疑似 SABR），换下一个客户端`);
        continue;
      }
      // r601：有 progressive 有声直链 → 立刻采用（声画同文件，无需合并）
      if (outcome.hasProgressive) {
        logInfo(`ShareParse youtube[${profile}] 拿到有声 progressive 直链，采用该客户端`);
        return ShareParser.youtubeResultFromData(data);
      }
      // 只有分离流：记下来，阶段 2 兜底用
      logWarn(`ShareParse youtube[${profile}] 仅分离流（无声），暂存兜底，继续找有声 progressive`);
      fallbackDatas.push(data);
      fallbackProfiles.push(profile);
    }
    // 阶段 2：所有客户端都无 progressive，退回第一个有直链的（现状行为，VISIONOS 优先）
    if (fallbackDatas.length > 0) {
      logWarn(`ShareParse youtube 无客户端返回有声 progressive，退回分离流合并: ${fallbackProfiles.join(',')}`);
      return ShareParser.youtubeResultFromData(fallbackDatas[0]);
    }
    // r596：四个客户端都试完才统一决策报错类型
    if (sawAgeGate) {
      throw new Error('该视频需要年龄认证，无法解析');
    }
    if (sawBotGate) {
      throw new Error('该视频触发了 YouTube 的登录验证（疑似机器人检测），可尝试更换网络或登录后再解析');
    }
    if (firstReason.length > 0) {
      throw new Error(`YouTube 解析失败：${firstReason}`);
    }
    throw new Error('YouTube 未返回可直接下载的地址（该视频已启用 SABR 流，客户端暂不支持）');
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
   * r609：按 yt-dlp 配方从登录 Cookie 算 SAPISIDHASH 授权头。
   * 格式：SAPISIDHASH <unix秒>_<sha1("<秒> <SAPISID> https://www.youtube.com")>
   * 没有 SAPISID 就返回空串（调用方行为与 r608 前一致）。
   */
  private static async youtubeSapisidAuth(cookie: string): Promise<string> {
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
    const raw: string = `${stamp} ${sapisid} https://www.youtube.com`;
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
  private static async youtubePlayerRequest(
    profile: string, videoId: string, visitorData: string, cookie: string = '',
    auth: string = ''): Promise<YoutubePlayerOutcome> {
    const client: Record<string, Object> = ShareParser.youtubeClientFor(profile, visitorData);
    const ua: string = ShareParser.youtubeUaFor(profile);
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
    if (profile === 'VISIONOS' && visitorData.length > 0) {
      headers['X-Goog-Visitor-Id'] = visitorData;
    }
    // r601：ANDROID_VR 需带 X-YouTube-Client-Name=28 / Version，否则被判为非法客户端。
    if (profile === 'ANDROID_VR') {
      headers['X-YouTube-Client-Name'] = '28';
      headers['X-YouTube-Client-Version'] = '1.60.19';
    }
    // r610：WEB_EMBEDDED 的 clientName 数字是 56，带对应头避免被判非法客户端
    if (profile === 'WEB_EMBEDDED') {
      headers['X-YouTube-Client-Name'] = '56';
      headers['X-YouTube-Client-Version'] = '2.20260708.00.00';
    }
    // r608：带 WebView 登录 Cookie 以账号身份请求 player API，突破年龄门。
    // 同时带 X-Goog-Visitor-Id 让访客上下文与 Cookie 对齐（有 visitorData 时才发）。
    if (cookie.length > 0) {
      headers['Cookie'] = cookie;
      if (visitorData.length > 0) {
        headers['X-Goog-Visitor-Id'] = visitorData;
      }
    }
    // r609：登录态三件套——yt-dlp 用登录 Cookie 请求 player API 的标准做法。
    // 光有裸 Cookie 会被当"未登录"挡年龄门；必须补 SAPISIDHASH 授权头 +
    // X-Goog-AuthUser，且浏览器客户端的 Origin/Referer 要与 Cookie 域一致。
    if (auth.length > 0) {
      headers['Authorization'] = auth;
      headers['X-Goog-AuthUser'] = '0';
    }
    if ((profile === 'WEB' || profile === 'MWEB' || profile === 'WEB_EMBEDDED') && cookie.length > 0) {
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
      return {
        'clientName': 'ANDROID_VR',
        'clientVersion': '1.60.19',
        'androidSdkVersion': 32,
        'osName': 'Android',
        'osVersion': '12',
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
        'clientVersion': '20.10.4',
        'deviceMake': 'Apple',
        'deviceModel': 'iPhone16,2',
        'osName': 'iPhone',
        'osVersion': '18.3.1.22D72',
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
      'clientVersion': '21.26.364',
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
      return 'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12; en_US; Quest 3) gzip';
    }
    if (profile === 'MWEB') {
      return 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';
    }
    if (profile === 'VISIONOS') {
      // tunebox 实测：VISIONOS 的 /player 用浏览器 UA 即可，无需 X-YouTube-Client-* 头
      return DESKTOP_UA;
    }
    if (profile === 'IOS') {
      return 'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_1 like Mac OS X)';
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
   * r594：逐格式 URL 全空时，尝试 streamingData 自带的 HLS/DASH manifest 兜底。
   * YouTube 对部分客户端只给 hlsManifestUrl / dashManifestUrl 而不给逐格式 url，
   * 这条分支原本必然失败，兜底成功是纯增益，不影响正常逐格式解析。
   */
  private static pickYoutubeManifest(sd: Record<string, Object> | null): string {
    if (!sd) {
      return '';
    }
    const hls: string = strOf(sd['hlsManifestUrl']);
    if (hls.length > 0) {
      return hls;
    }
    return strOf(sd['dashManifestUrl']);
  }

  /**
   * r605：YouTube 播放页 WebView 登录态抠流——页面脚本读 window.ytInitialPlayerResponse
   * （用户已在浏览器登录且账号满龄时它含完整 streamingData），把 JSON 交给既有组装逻辑。
   * 供解析弹窗的 YouTube Web 轨调用，复用 progressive / 分离流 / 合并全套，口径与 HTTP 轨一致。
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
      throw new Error(status === 'LOGIN_REQUIRED'
        ? '该视频需要登录 YouTube 且账号已通过年龄验证，请先在浏览器登录后再解析'
        : `YouTube 网页端不可播放（${status}）`);
    }
    return ShareParser.youtubeResultFromData(data);
  }

  /** r605：页面 <video>/performance 抓到的 decipher 后明文直链兜底组装（pr 无直链时用） */
  static youtubeWebDirectResult(url: string, titleText: string): ShareParseResult {
    if (url.indexOf('videoplayback') < 0 || url.indexOf('http') !== 0) {
      throw new Error('YouTube 网页端未给出可下载地址');
    }
    // ArkTS 禁裸对象字面量：逐层用显式 Record 变量赋值（不用内联字面量）
    const safeTitle: string = titleText.length > 0 ? titleText : 'YouTube 视频';
    const detailsRec: Record<string, Object> = {};
    detailsRec['title'] = safeTitle;
    const fmtRec: Record<string, Object> = {};
    fmtRec['url'] = url;
    fmtRec['itag'] = 18;
    fmtRec['mimeType'] = 'video/mp4';
    const formatsArr: Object[] = [fmtRec];
    const sdRec: Record<string, Object> = {};
    sdRec['formats'] = formatsArr;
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

  private static youtubeResultFromData(data: Record<string, Object>): ShareParseResult {
    const details: Record<string, Object> | null = recOf(data['videoDetails']);
    let title: string = details ? strOf(details['title']) : '';
    if (title.length === 0) {
      title = 'YouTube 视频';
    }
    const sd: Record<string, Object> | null = recOf(data['streamingData']);
    let chosenUrl: string = '';
    let videoOnly: boolean = false;
    let audioUrl: string = '';
    if (sd) {
      chosenUrl = ShareParser.pickProgressive(arrOf(sd['formats']));
      if (chosenUrl.length === 0) {
        chosenUrl = ShareParser.pickAdaptiveVideo(arrOf(sd['adaptiveFormats']));
        videoOnly = chosenUrl.length > 0;
        // r598：分离流同时挑一条音频（audio/mp4，itag 140 优先），下完视频后引擎拉它合并
        if (videoOnly) {
          audioUrl = ShareParser.pickAdaptiveAudio(arrOf(sd['adaptiveFormats']));
        }
      }
    }
    if (chosenUrl.length === 0) {
      // r594：先尝试 streamingData 自带的 HLS/DASH manifest 兜底
      const manifestUrl: string = ShareParser.pickYoutubeManifest(sd);
      if (manifestUrl.length > 0) {
        logWarn(`ShareParse youtube 逐格式无直链，改用 manifest 兜底: ${manifestUrl.substring(0, 120)}`);
        const mResult: ShareParseResult = new ShareParseResult();
        mResult.platform = 'YouTube';
        mResult.referer = 'https://www.youtube.com/';
        mResult.title = title;
        const mIsDash: boolean = manifestUrl.indexOf('.mpd') >= 0;
        const mCand: ShareCandidate = new ShareCandidate();
        mCand.kind = 'video';
        mCand.url = manifestUrl;
        mCand.label = mIsDash ? 'DASH 流' : 'HLS 流';
        mCand.fileName = `${ShareParser.fileBase(title, 'YouTube视频')}.${mIsDash ? 'mpd' : 'm3u8'}`;
        mCand.platform = mResult.platform;
        mCand.referer = mResult.referer;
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
    result.referer = 'https://www.youtube.com/';
    result.title = title;
    const c: ShareCandidate = new ShareCandidate();
    c.kind = 'video';
    c.url = chosenUrl;
    // r598：音频流地址随候选下传，派发时写进任务的 audioUrl
    c.audioUrl = audioUrl;
    c.label = '视频';
    c.fileName = `${ShareParser.fileBase(title, 'YouTube视频')}.mp4`;
    c.platform = result.platform;
    c.referer = result.referer;
    result.candidates.push(c);
    // r340：字幕轨道一并带回（结果弹窗列出、可单独下成 SRT）
    result.captions = ShareParser.parseCaptionTracks(data);
    const fmtArr: Object[] | null = sd ? arrOf(sd['formats']) : null;
    const adpArr: Object[] | null = sd ? arrOf(sd['adaptiveFormats']) : null;
    const fmtCount: number = (fmtArr ? fmtArr.length : 0) + (adpArr ? adpArr.length : 0);
    logInfo(`ShareParse youtube play=OK formats=${fmtCount} captions=${result.captions.length}`);
    logWarn(`YouTube 解析成功: ${title}`);
    return result;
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

  /** 合并流（带声音）里挑：itag 22 优先，其次 18，再其次画质最高且带直链的 */
  private static pickProgressive(formats: Object[] | null): string {
    if (!formats) {
      return '';
    }
    let url22: string = '';
    let url18: string = '';
    let bestUrl: string = '';
    let bestHeight: number = -1;
    let bestBitrate: number = -1;
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      if (u.length === 0) {
        continue; // 没直链的是加密签名格式，解不了，跳过
      }
      const itag: number = numOf(f['itag']);
      if (itag === 22) {
        url22 = u;
      } else if (itag === 18) {
        url18 = u;
      }
      const h: number = numOf(f['height']);
      const b: number = numOf(f['bitrate']);
      if (h > bestHeight || (h === bestHeight && b > bestBitrate)) {
        bestHeight = h;
        bestBitrate = b;
        bestUrl = u;
      }
    }
    if (url22.length > 0) {
      return url22;
    }
    if (url18.length > 0) {
      return url18;
    }
    return bestUrl;
  }

  /** 分离流里挑视频：只要 video/mp4 且带直链的，取码率最高（下回来是无声的） */
  private static pickAdaptiveVideo(formats: Object[] | null): string {
    if (!formats) {
      return '';
    }
    let bestUrl: string = '';
    let bestBitrate: number = -1;
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      if (u.length === 0) {
        continue;
      }
      if (strOf(f['mimeType']).indexOf('video/mp4') < 0) {
        continue;
      }
      const b: number = numOf(f['bitrate']);
      if (b > bestBitrate) {
        bestBitrate = b;
        bestUrl = u;
      }
    }
    return bestUrl;
  }

  /**
   * r598：分离流里挑音频（audio/mp4，带直链）。优先 itag 140（m4a 128k，兼容性最好），
   * 否则取 audio/ 里码率最高的一条。视频流下完后引擎拉这条音频做流复制合并，产出有声 mp4。
   */
  private static pickAdaptiveAudio(formats: Object[] | null): string {
    if (!formats) {
      return '';
    }
    let fallbackUrl: string = '';
    let fallbackBitrate: number = -1;
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      if (u.length === 0) {
        continue;
      }
      const mime: string = strOf(f['mimeType']);
      if (mime.indexOf('audio/') < 0) {
        continue;
      }
      if (numOf(f['itag']) === 140) {
        return u; // itag 140 = m4a 128k，首选
      }
      const b: number = numOf(f['bitrate']);
      if (b > fallbackBitrate) {
        fallbackBitrate = b;
        fallbackUrl = u;
      }
    }
    return fallbackUrl;
  }

  /** 从 watch / youtu.be / shorts / live / embed 各种链接形态里抠视频 ID */
  private static extractYoutubeId(url: string): string {
    const markers: string[] = ['youtu.be/', 'shorts/', 'live/', 'embed/', 'v/'];
    for (const m of markers) {
      const idx: number = url.indexOf(m);
      if (idx >= 0) {
        return ShareParser.takeId(url, idx + m.length);
      }
    }
    const q: number = url.indexOf('?v=');
    if (q >= 0) {
      return ShareParser.takeId(url, q + 3);
    }
    const a: number = url.indexOf('&v=');
    if (a >= 0) {
      return ShareParser.takeId(url, a + 3);
    }
    return '';
  }

  /** 从 start 起连取 ID 合法字符（字母数字与 - _），最长 20 */
  private static takeId(url: string, start: number): string {
    let out: string = '';
    for (let i: number = start; i < url.length && out.length < 20; i++) {
      const ch: string = url.charAt(i);
      const ok: boolean = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
        (ch >= '0' && ch <= '9') || ch === '-' || ch === '_';
      if (!ok) {
        break;
      }
      out += ch;
    }
    return out;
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
      logWarn(`ShareParse tw miss reason=network id=${tweetId} msg=${(e as Error).message}`);
      outcome.miss = 'network';
      outcome.errorMessage = `推特解析失败：${(e as Error).message}`;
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
    if (outcome.miss === 'tombstone' || outcome.miss === 'not-found' || outcome.miss === 'network') {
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
    if (title.length > 100) {
      title = title.substring(0, 100);
    }
    result.title = title.length > 0 ? title : '推特推文';
    const base: string = ShareParser.fileBase(result.title, '推特推文');

    // 先数带 MP4 变体的视频媒体个数：多于一个时标签与文件名要带序号防撞
    let videoMediaTotal: number = 0;
    for (const node of mediaDetails) {
      const m: Record<string, Object> | null = recOf(node);
      if (m && ShareParser.twitterMp4Variants(m).length > 0) {
        videoMediaTotal++;
      }
    }

    const videoCands: ShareCandidate[] = [];
    const imageCands: ShareCandidate[] = [];
    const usedNames: string[] = [];
    let imgIdx: number = 0;
    let videoIdx: number = 0;
    let durationMs: number = 0;
    for (const node of mediaDetails) {
      const m: Record<string, Object> | null = recOf(node);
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
        const variants: TwMp4Variant[] = ShareParser.twitterMp4Variants(m);
        if (variants.length === 0) {
          continue;
        }
        videoIdx++;
        const vi: Record<string, Object> | null = recOf(m['video_info']);
        if (vi && durationMs === 0) {
          durationMs = numOf(vi['duration_millis']);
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
    logWarn(`推特解析成功: ${result.title}，${result.candidates.length} 个媒体`);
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

  /** 从 /<user>/status/<id> 路径里抠推文 ID（纯数字，至少 6 位才认；/i/web/status/ 同样命中） */
  private static extractTweetId(url: string): string {
    const idx: number = url.indexOf('/status/');
    if (idx < 0) {
      return '';
    }
    let id: string = '';
    for (let i: number = idx + 8; i < url.length; i++) {
      const ch: string = url.charAt(i);
      if (ch >= '0' && ch <= '9') {
        id += ch;
      } else {
        break;
      }
    }
    return id.length >= 6 ? id : '';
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
    if (user.length === 0 || tweetId.length === 0) {
      logWarn(`ShareParse tw fx miss reason=no-user id=${tweetId}`);
      outcome.miss = 'no-user';
      return outcome;
    }
    const apiUrl: string = `https://api.fxtwitter.com/${user}/status/${tweetId}`;
    const headers: Record<string, string> = { 'Accept': 'application/json' };
    let resp: HttpTextResult;
    try {
      // r635：与前段一致——强制 IPv4 + 8s 短超时，避免抖动时干等满超时
      resp = await ShareParser.requestText(apiUrl, http.RequestMethod.GET, DESKTOP_UA, headers, null, 5, true, 8000);
    } catch (e) {
      logWarn(`ShareParse tw fx miss reason=network id=${tweetId} msg=${(e as Error).message}`);
      outcome.miss = 'network';
      return outcome;
    }
    if (resp.code !== 200) {
      logWarn(`ShareParse tw fx miss reason=http-${resp.code} id=${tweetId}`);
      outcome.miss = `http-${resp.code}`;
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
          if (gqlOut !== null && gqlOut.terminalMessage.length > 0) {
            out.terminalMessage = gqlOut.terminalMessage;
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
      logWarn(`ShareParse tw gql miss reason=network id=${tweetId} msg=${(e as Error).message}`);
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
        outcome.terminalMessage = '推特解析失败：X 会话已失效，请先在浏览器里重新登录 X 再试';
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
      const low: string = u.toLowerCase();
      if (low.indexOf('pbs.twimg.com') < 0) {
        continue;
      }
      const path: string = u.split('?')[0];
      if (path.indexOf('/media/') < 0) {
        continue;
      }
      if ((img.width > 0 || img.height > 0) && (img.width < 200 || img.height < 200)) {
        continue;
      }
      if (seen.has(path)) {
        continue;
      }
      seen.add(path);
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
    return ShareParser.hostOf(url).indexOf('video.twimg.com') >= 0;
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
   * 一条 MP4 都没有时才收 HLS：perf / 脚本扫描里的 .m3u8 取 master（路
   * 径不带分辨率段的优先），文件名 .m3u8（引擎按地址后缀认 HLS、落盘
   * 时自动换成媒体后缀）。图片走 twKeptImages 的原图口径。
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
      if (!path.toLowerCase().endsWith('.mp4')) {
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

    // ---- HLS 兜底：一条 MP4 都没有才收 master 播放列表 ----
    if (mp4s.length === 0) {
      let master: string = '';
      let firstM3u8: string = '';
      const scanHls = (u: string): void => {
        if (!ShareParser.twIsTwimgVideo(u)) {
          return;
        }
        const path: string = ShareParser.twPathOf(u);
        if (!path.toLowerCase().endsWith('.m3u8')) {
          return;
        }
        if (firstM3u8.length === 0) {
          firstM3u8 = u;
        }
        // master 清单的路径不带分辨率段；变体清单带 /<宽>x<高>/ 段
        if (master.length === 0 && !/\/\d{3,4}x\d{3,4}\//.test(path)) {
          master = u;
        }
      };
      for (const p of data.perfVideos) {
        scanHls(p);
      }
      if (data.perf.length > 0) {
        scanHls(data.perf);
      }
      for (const s of data.stateVideoUrls) {
        scanHls(s);
      }
      const hlsUrl: string = master.length > 0 ? master : firstM3u8;
      if (hlsUrl.length > 0) {
        const c: ShareCandidate = new ShareCandidate();
        c.kind = 'video';
        c.url = hlsUrl;
        c.label = '视频';
        c.fileName = `${base}.m3u8`;
        c.platform = result.platform;
        c.referer = result.referer;
        // r511：HLS 兜底只有这一条候选，自成一组且即最高档（组号 0 与 MP4 组不撞——有 MP4 时不进这支）
        c.twGroup = 0;
        c.twTop = true;
        result.candidates.push(c);
      }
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
    if (t.length > 100) {
      t = t.substring(0, 100);
    }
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
    if (raw.length > 100) {
      raw = raw.substring(0, 100);
    }
    const rawLow: string = raw.toLowerCase();
    const rawWarn: boolean = rawLow.indexOf('sensitive content') >= 0 ||
      rawLow.indexOf('age-restricted') >= 0 || rawLow.indexOf('adult content') >= 0 ||
      raw.indexOf('敏感内容') >= 0 || raw.indexOf('年龄限制') >= 0 || raw.indexOf('成人内容') >= 0;
    return raw.length > 0 && !rawWarn ? raw : '推特推文';
  }

  // ---------------- 共享工具 ----------------

  /**
   * 从 HTML 里切出 `marker = {…}` 的 JSON 并解析：从等号后取到紧跟的 script 闭合标签前。
   * 小红书的状态块有裸 undefined，解析前先整体换成 null。
   */
  private static sliceJson(html: string, marker: string, platformName: string): Record<string, Object> | null {
    const mIdx: number = html.indexOf(marker);
    if (mIdx < 0) {
      return null;
    }
    const eq: number = html.indexOf('=', mIdx);
    const endTag: number = eq > 0 ? html.indexOf('</script>', eq) : -1;
    if (eq < 0 || endTag < 0) {
      return null;
    }
    let jsonText: string = html.substring(eq + 1, endTag).trim();
    if (jsonText.endsWith(';')) {
      jsonText = jsonText.substring(0, jsonText.length - 1);
    }
    if (platformName === '小红书') {
      jsonText = jsonText.split('undefined').join('null');
    }
    try {
      return recOf(JSON.parse(jsonText));
    } catch (e) {
      logWarn(`${platformName} 状态 JSON 解析失败: ${(e as Error).message}`);
      return null;
    }
  }
}
