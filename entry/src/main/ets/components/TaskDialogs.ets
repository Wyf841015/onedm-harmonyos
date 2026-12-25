/**
 * 任务相关弹窗（r254 布局改版新增，从 DownloadList 抽出，首页与任务详情页共用）。
 * 真 CustomDialog，材质挂 Controller 上。
 * r312：新增分享解析两弹窗（粘贴链接 → 解析结果列表），样式照 NewDownloadDialog。
 * r313：抖音解析改为弹窗内挂隐藏 Web 把分享页跑起来再读 DOM（纯 HTTP 已拿不到数据，
 * 见 ShareParser 文件头）；小红书 / YouTube 仍走原来的 HTTP 路径，未动。
 * r314：抖音提取加诊断日志（统一前缀 ShareParseWeb）+ 性能条目旁路探针——r313 真机
 * 在 25 秒超时口失败、日志里没有任何提取内部信息，本版先补可见性：每轮轮询的
 * video 地址 / 标题 / 图片数 / 文档长度 / 正文开头都落日志，另探资源加载记录里的
 * 疑似视频文件地址，video 没给直链时探针命中也可直接当视频地址收下。
 * r315：r314 真机日志坐实提取 Web 25 秒全程停在 about:blank（htmlLen 恒 39、目标页
 * pageEnd 从未出现、也无 webError）——目标 loadUrl 根本没生效。根因在加载时序：
 * 旧写法每次提取新建控制器、Web 靠 webActive 条件挂载、且在 onControllerAttached
 * 里同步 loadUrl，与声明式初始 src(about:blank) 的加载相撞被吞。改对齐 BrowserLite
 * 里真机验证过的 NavWebFetcher 时序：Web 在弹窗内常驻挂载、控制器只建一个长期持有，
 * onControllerAttached 只登记 + 设 UA、不发导航；目标导航由提取入口在控制器就绪后
 * 按需 loadUrl（同 fetchText 的发法）。另加安全网：第 3 轮轮询时当前地址仍是
 * about:blank 就重发一次导航（只重发一次，落日志 ShareParseWeb reload issued）。
 * r316：r315 真机证明导航已修好（目标页 pageEnd 到达、htmlLen 涨到 63165），但抖音
 * 给普通安卓 WebView UA 发的是「抱歉出错了 请尝试在抖音内观看」的墙页（无 video、
 * 无图），且页面试图跳起 App 时报 ERR_UNKNOWN_URL_SCHEME(-302) 被当主文档错误直接
 * 收尾。本版两处改动：① 提取 Web 的 UA 换成微信安卓 UA——抖音分享链本就是为微信内
 * 打开设计的，iesdouyin 对 MicroMessenger UA 发的应是带真 <video> 的可播放页（假设，
 * 待真机验证，start 日志带 ua=wechat 标记本实验）；② onErrorReceive 遇 -302
 * （WebNetErrorList.ERR_UNKNOWN_URL_SCHEME）不再收尾，只落一行日志、轮询继续，
 * 其余主文档错误行为不变。
 * r317：r316 真机证明微信 UA 有效（墙页消失、真页面与作品标题都拿到），但视频作品被
 * 误判成图文——微信页里 <video> 要点封面后才创建，轮询全程 hv=0，而「无 video +
 * 跑满 3 秒 + 有大图」的图文判定抢先把视频封面图（68.7KB webp）收下了。本版三改：
 * ① 按 Web 当前地址认页面类型（/share/video/ = 视频、/share/note/ = 图文），视频页
 * 永不走图文收尾，只能等视频地址或 25 秒超时失败；② 视频页内容已加载却连续两轮
 * 没 video 元素时，模拟点一次封面/播放钮唤醒播放器（每次提取至多一次）；③ 结果
 * 弹窗点「下载」/「全部下载」成功后自动关闭（用户问为什么点完下载窗口还在）。
 * r318：r317 真机——视频链全程跑通（playwm 地址提取到、mp4 下完 7.47MB 登记进
 * 相册）；图文链失败，两个实证原因：① 图文页加载约 6.6 秒后自己跳起 App
 * （pageEnd 落到 snssdk1128://aweme/detail/...，click_wap_note_auto_open），
 * 主文档被带走、页面变回 about:blank，剩下 18 秒全是空轮询直到超时；② 页面还
 * 活着时 imgs 恒为 1——图集其余图是懒加载，只躺在 DOM 的 data-src 里、从没真
 * 加载，naturalWidth 门槛永远过不了。本版三改：① 提取 Web 加 onOverrideUrlLoading，
 * 非 http(s) 导航一律拦下（about: 放行），页面不会再被 App 跳转带走；② 轮询脚本
 * 新增 imgsAll——扫所有 img 的 currentSrc/src/data-src/data-original/srcset 首址，
 * 按抖音 CDN 域名过滤、排除 avatar、去重保序，不设 naturalWidth 门槛；图文收尾
 * 改为 imgsAll 连续两轮不变（稳定）才收下它，imgsAll 为空时回退老规则；③ 视频
 * 地址组装处（ShareParser.douyinVideoResultFromWeb）把 playwm 换成 play 取无水印版。
 * r338：撤 r336 的 SDK 探针（真机定案主站在隐藏 Web 里不加载应用与签名 SDK，
 * 此路不通，脚本 / 阶段函数 / 状态字段全删）；图文收尾新增 cleanapi 换图——
 * 2026-11-25 外部验证定案一条零签名通道：原生 HTTP GET douyin.com 的
 * /aweme/v1/web/aweme/detail/（只带 aweme_id + aid=6383，请求头 Origin 为
 * open.douyin.com、桌面 UA，无签名无 cookie）可回 status_code=0 的
 * aweme_detail，images[].url_list[0] 是干净全尺寸地址（模板
 * tplv-dy-aweme-images，实测 2160x2880 对 DOM 水印版 1308x1744），且 detail
 * 图对象 id 与 DOM 赢家逐一同序对应。图文收尾后、交付前发这一枪：按对象 id
 * 匹配（对不上按序位兜底）把赢家地址换成 url_list[0]，恰落一行 cleanapi
 * 日志；该通道不稳定（风控时 403），任何失败静默回退 DOM 水印地址、照旧交付。
 * r496：抖音解析修复——新版分享页 SSR 不再内嵌作品数据、详情靠页面 JS 调
 * 带签名接口（服务端实测无签名直调全灭，跟跳失败也不再判死，见 ShareParser
 * 文件头）。隐藏 Web 改「完整渲染等待」：轮询间隔 800→500ms；视频轨（目标
 * 地址带 /video/、或已认出 video 页、或已有 video 元素）渲染等待上限 12 秒，
 * 到点那一轮仍走完整旧提取（视频 / 性能探针 / 图文门）兜底、再失败；轮询
 * 脚本新增 text（页面可见文本前 200 字），页面自渲染的错误文本（错误标记
 * 清单见 spDouyinErrorMarker）连续两轮命中且无任何媒体时，落 pageText 日志
 * 并带该文本报错，不再干等超时；每次提取落一行 ShareParse douyin render
 * hit=video / data / error / timeout 定性。图文轨的 25 秒总截止与 15 秒
 * 最佳快照阀门不变。
 * r498：小红书解析本体修复——短链落点已变成 rednote.com 的前端渲染页，
 * 纯 HTTP 抠 __INITIAL_STATE__ 拿不到数据（r497 真机：识别命中后报「未
 * 找到笔记数据」）。照抖音两段式迁移：ShareParser 的 HTTP 路线降为首试，
 * 未命中由 HomeTab 把落点页交本弹窗的隐藏 Web（与抖音共用同一常驻 Web /
 * 控制器）渲染提取——独立的 xhs* 状态与轮询（XHS_POLL_SCRIPT，桌面 UA，
 * 500ms 一探、12 秒上限），视频笔记取 <video> 直链、图文笔记取过滤后
 * 的 DOM 图集，页面自渲染错误文本连续两轮命中按页错收尾；每次提取落
 * 一行 ShareParse xhs render hit=video / images / error / timeout 定性
 * （timeout 带 stage=no-render / no-media 分清「页面没渲染出来」与「渲
 * 染了没提取到」）。抖音轨的字段、脚本与判定逐字未动；因两轨共用 Web，
 * 两个提取入口各自在开工时显式设回本轨 UA（抖音微信 UA / 小红书桌面
 * UA），防先后两次解析串味（抖音侧设的是与挂载时同一个值，行为不变）。
 * r500：小红书 Web 轨两件事。一、图片收紧到笔记本体：过滤改走
 * ShareParser.xhsFilterImages 的路径围栏（剔 /comment/ 评论图、只留
 * notes_ / note_ 段本体图），poll 日志加 dropped 数核对。二、多实况
 * 笔记收齐整组视频：r499 只认第一个 video 元素 + 第一条 perf，页面只
 * 自动播第一张实况，另外几张的视频从没被请求过、自然拿不到。轮询脚本
 * 改为枚举全部 video 元素（含 data 属性里的潜伏地址）与全部 perf 条
 * 目；DOM 里仍凑不齐时用 XHS_NEXT_SLIDE_SCRIPT 脚本驱动轮播翻页逐张
 * 收集（翻页后无新视频再补点一次唤醒），收集状态机见 driveXhsCollection；
 * 混合收尾要等收集结束（拿满 / 翻不动 / 轮数耗尽），12 秒上限仍按当时
 * 最佳快照交付。抖音轨与小红书 HTTP 首试未动。
 * r501：小红书多实况视频改走「渲染页内存数据」——r500 真机三次运行同
 * 构定性：围栏已通（每日梗图 kept=8、厦门实况 kept=3 dropped=7~8），
 * 但翻页收集卡死：脚本翻页确实拨动了轮播（新 slide 的 video 元素出
 * 现），新 slide 的视频却始终不产生新的 perf 条目，补点唤醒也没用，
 * 最终 collect blocked、只交付 1 视频 + 3 图。页面自己的详情数据里
 * 必然有全部实况的视频地址（页面要靠它知道每张是不是实况、动图在
 * 哪），HTTP 首试拿不到 __INITIAL_STATE__ 是因为原始 HTML 没内嵌，
 * 但渲染后 WebView 的 JS 上下文里这份状态大概率已生成。故轮询脚本
 * 新增内存探针（见 XHS_POLL_SCRIPT 的 r501 注）：每轮把全局状态对象
 * 序列化扫视频地址，作为新来源追加进 collectXhsVideos 的合并池（元
 * 素→潜伏→perf→内存），poll 日志带 stateVids / stateHit 两字段定
 * 性这条路通不通；内存拿齐即跳过翻页直接组装，拿不齐仍走 r500 的
 * 翻页 + blocked 退化，围栏与翻页逻辑逐字未动。
 * r502：修 r501 的收获环节——探针本身是通的（真机第二轮
 * stateVids=6、stateHit=INITIAL_STATE，3 实况 × 2 个版本量级吻合），
 * 但 6 条一条都没进池：state 地址唯一的并入点在 collectXhsVideos
 * 里，而它只在 xhsPendingMixed 置位后才被调用；探到 state 的那轮还
 * 没有视频命中、kept=0，收获没被调用，下一轮状态对象已被页面水合
 * 消费（stateHit=-），第四轮 perf 命中置 pending 后再 collect 时
 * state 已空，全程无 collect +state 日志。修法：state 并入从
 * collectXhsVideos 拆出为 harvestXhsStateVideos，pollXhsWeb 每轮
 * 无条件调用（探到的当轮落袋）；并入逻辑抽成 pushXhsLiveVideo 与
 * collect 共用；收获带拒绝记账（non-http / path-dup / key-dup），
 * 输（脚本回传地址数组、parseXhsWebData 回填）与收集池的跨轮累积
 * 本身经核查无误，围栏 / 翻页 / 抖音 / HTTP 首试未动。
 * r506：新增推特 Web 渲染兜底轨（tw* 状态 / TW_POLL_SCRIPT /
 * extractTwViaWeb / pollTwWeb，与小红书轨同构、共用同一常驻 Web）：
 * syndication 对墓碑 / 404 的推文不发数据（已删 / 上锁 / 敏感内容同
 * 待遇），但这类推文在带用户登录态的浏览器里能正常播放（真机实证：
 * hot_778 墓碑推文复制到内置浏览器可播；隐藏 Web 与浏览器共用同一
 * cookie 存储，抖音 / 小红书轨已证实）。触发只认 tombstone /
 * not-found 两类 miss（分流在 HomeTab）。UA 用浏览器默认口径
 * （SettingsStore 的有效 UA，即入口应用级默认 UA，不用桌面 UA）；
 * X 对敏感推文先盖一层确认（要点击「显示 / 查看」才露媒体），轮询
 * 脚本探到拦截层就报 reveal，ArkTS 侧发一次 TW_REVEAL_SCRIPT 点掉
 * （落 tw web reveal clicked 定性）；媒体收集三路——video 元素直
 * 链、perf 里 video.twimg.com 的地址（MP4 优先，只有 HLS 时收
 * master 清单）、页面 script 文本扫描（推文数据内嵌的 JSON 里躺着
 * 全部 MP4 变体，与 r501 内存探针同理），图片认 pbs.twimg.com/media
 * 走 orig 原图；收集范围优先圈在第一个 article（主推文）内，防回
 * 复区媒体混入。组装在 ShareParser.twitterWebResult。兜底也失败时
 * 用 TW_WEB_FAIL_MESSAGE 收尾（说明网页端也取不到），不退回泛化
 * 解析失败。抖音 / 小红书轨与 HTTP 首试逐字未动。
 * r507：修推特 Web 兜底的敏感拦截层处理（r506 真机定性）——gate=
 * sensitive 被探到，但全程没有 reveal clicked 行、poll#7 在 gate 还盖
 * 着时以 hit=images n=1 收尾：交付的是警告的模糊占位图、标题是警告文
 * 案本身（假成功）。根因在轮询脚本的探钮口径：reveal 只认 button /
 * [role=button] / a 里 textContent 与标签精确相等的元素，中文 X 网页
 * 的「查看」钮不是这个形态（多为无 role 的 div / span 叶子），探不到
 * → ArkTS 侧点击根本没发出去。本版：① 探钮放宽为两段——先按原口径
 * 找 button 类，再扫 div / span 叶子元素（文本与标签精确相等且子元素
 * 不超过 1 个），探到的钮文案经 btn 字段回传、每轮落一行 reveal
 * probe 定性；点击脚本同口径放宽（命中叶子时经 closest 归到最近
 * 的可点祖先、只派发一次），返回 clicked:<文案>；脚本回 none（钮
 * 还没长出来）时下一轮可重试，
 * 不再一锤定音。② gate（sensitive / login）在场禁止一切成功收尾：
 * 不组装、不更新最佳快照、不走页错收尾，只继续点钮与轮询；12 秒上
 * 限 gate 还在 → 按 gate 类别给专用失败文案收尾（settle reason 带
 * blocked-gate-<gate>），15 秒硬截止同口径。gate 解除后按原口径收
 * 集收尾——占位图问题由此根治（gate 在场根本不交付）。③ 轮询顺带
 * 探页面登录态（auth 字段：账号切换钮 / 底部栏个人页链接判
 * logged-in，/login 链接判 logged-out），poll 行带 auth= 定性隐藏
 * Web 与浏览器是否同会话——代码层面隐藏 Web 是普通 Web 组件、没开
 * incognitoMode，与浏览器同 profile，本版不改、只探。另同版小修：
 * 解析框剪贴板预填首次读到 empty 时隔 600ms 重试一次（疑弹窗刚出
 * 现窗口未聚焦读空），两次结果都落日志；has-text / no-link 不重试。
 * r509：登录墙定性收尾（r508 真机日志）——墓碑推文兜底时 gql 侧
 * session=absent（应用 Web 存储里没存 x.com 会话），Web 轨 auth 全程
 * logged-out、gate=sensitive 全程在场、reveal probe 恒 btn=-：未登
 * 录视角的敏感警告只有「需要登录」文案、根本没有钮可点（probe 空
 * 转是正确现象）；gate 封堵本身已验通（25 轮不假收尾）。本版只加
 * 提前收尾：auth=logged-out 连 3 轮且（gate 在场或本轮毫无媒体信
 * 号）→ 立即以登录引导文案收尾（reason=blocked-login-wall），不再
 * 空转满 12 秒；已登录仍被 gate 挡、auth 探不到两路逐字保留 r507 /
 * r508 口径。gql / syndication / TwitterResolver / 剪贴板均未动。
 * r541：抖音图文（note）分享解析两修（真机口令解析：短链落到
 * iesdouyin 的 /share/note/ 页，微信 UA 拿到的仍是墙页——正文「抱歉
 * 出错了 请尝试在抖音内观看」、htmlLen 自第 3 轮冻结、imgs 恒 1，
 * 轮询空转满 50 轮 / 25 秒才超时报「页面未给出视频地址」）。一、链
 * 路定性：cleanapi 不是独立首发路线，只是 success-images 收尾后的
 * 换图后处理——Web 拿不到图时它根本不会被调用（本轮日志无任何
 * cleanapi 行可证）。本版把它扩成图文轨失败兜底：page-error /
 * timeout 收尾且非视频轨、抠得到作品 id 时，先扣住交付补发一枪
 * detail 直取（runCleanApiRescue，请求口径同 runCleanApi、超时收
 * 紧 5 秒），救回按 detail 全量图交付（实况展开同口径），失败才
 * 兑现原失败。抖音给墙页本身、以及 cleanapi 被风控 403 时属平台
 * 侧限制，救不回、不硬凑。二、r496 页错守卫改判据：旧守卫要求
 * data.images 为空，被墙页上一张非抖音 CDN 的已加载大图恒挡（它
 * 组装不出结果却占着数，streak 每轮清零），改判「无可交付媒体」
 * （douyinImageResultFromWeb 为 null）并加内容冻结条件（本轮
 * htmlLen 与上一轮相同），错误标记 + 冻结 + 无媒体连续两轮即
 * page-error 收尾（本轮形态约 2.5 秒判失败）；错误标记清单补
 * 「请尝试在抖音内观看」。慢渲染的正常页面正文在长、媒体在进，
 * 三条件不齐备，不误伤。三、失败文案按轨区分：图文轨总截止与收
 * 尾默认兜底改报「页面未给出图片」（douyinFailMessage），不再套
 * 视频轨的「未给出视频地址」；视频轨判定与 12 秒分支逐字未动。
 * r625：X 免登录直下优先——gate（login / sensitive）在场不再一刀切
 * 吞掉已抓到的媒体线索：组装出 video.twimg.com 直链（元素 / perf /
 * 脚本扫描）即放行候选流程；只有图片线索时先让 reveal probe 点确认
 * 钮（探不到钮或已点过 gate 仍在才放行 pbs 原图，防 r506 模糊占位假
 * 成功）；零可用线索才走 blocked-login-wall / blocked-gate 登录提示。
 * 12 秒上限与 15 秒硬截止同口径：有最佳快照先交付、不按 gate 判死。
 */
import promptAction from '@ohos.promptAction';
import pasteboard from '@ohos.pasteboard';
import { ClipboardReader } from '../services/ClipboardReader';
import http from '@ohos.net.http';
import webview from '@ohos.web.webview';
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';
import { WebNetErrorList } from '@ohos.web.netErrorList';
import { Theme } from '../services/Theme';
import { ShareParseResult, ShareCandidate, DouyinWebData, XhsWebData, XhsWebImage, XhsWebVideo, XhsFilterResult, TwWebData, TwWebImage, ShareParser, ShareCaptionTrack } from '../services/ShareParser';
import { SettingsStore, DEFAULT_USER_AGENT } from '../services/SettingsStore';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { MediaHelper } from '../services/MediaHelper';
import { logInfo, logWarn } from '../utils/Logger';
import { LOGIN_HINT_TWITTER, LOGIN_HINT_YOUTUBE_AGE, logLoginHint } from '../utils/LoginHints';
import { buildFtpUri, formatSize, hostOf, sanitizeFileName } from '../utils/UrlUtils';
import { ServerParseFallback } from '../services/ServerParseFallback';
import { PageMediaCandidate, PageMediaProbe } from '../services/PageMediaProbe';
import { readFully, writeTextFully } from '../utils/FsIo';
import { QualityOption } from '../services/QualityProbe';
import { ShareWebExtractor, unregisterHostYtExtractor } from '../services/ShareParseSession';
import { redactUrlForLog } from '../utils/Logger';
import util from '@ohos.util';
import { MediaConverter } from '../services/MediaConverter';
import { DownloadEngine } from '../services/DownloadEngine';
import { SniffBackgroundKeepAlive } from '../services/SniffBackgroundKeepAlive';

/**
 * r316：抖音 Web 提取用的微信安卓 UA（仅提取 Web 用，应用默认 UA / BrowserLite 不动）。
 * r313 起用的是普通安卓移动 UA，r315 真机被抖音发了「请在抖音内观看」的墙页；
 * 分享链本为微信内打开设计，换 MicroMessenger UA 试拿可播放页（假设，待验证）。
 */
const DOUYIN_WEB_UA: string =
  'Mozilla/5.0 (Linux; Android 14; SGT-AL00 Build/HUAWEISGT-AL00; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/116.0.0.0 Mobile Safari/537.36 MicroMessenger/8.0.49.2600(0x28003133) WeChat/arm64 Weixin NetType/WIFI Language/zh_CN ABI/arm64';
/** r313：抖音 Web 提取失败（超时 / 只有 blob 地址 / 页面加载出错）统一给用户的提示 */
const DOUYIN_WEB_FAIL_MESSAGE: string = '抖音解析失败：页面未给出视频地址，可在浏览器打开该链接后用抓取下载';
/** r541：图文轨的失败提示——页面没给出可下载图片时用，与视频轨分开，不再误报「视频地址」 */
const DOUYIN_WEB_FAIL_MESSAGE_NOTE: string = '抖音解析失败：页面未给出图片，可在浏览器打开该链接后用抓取下载';
/**
 * r498：小红书 Web 提取用的桌面 Chrome UA——短链落点 rednote.com 与主站
 * 笔记页都是桌面网页口径（真实浏览器未登录即可完整渲染，真机外实测），
 * 与 cleanapi 用的桌面 UA 同串。提取入口每次开工显式设置（与抖音轨共用
 * 同一个 Web，挂载时设的是抖音的微信 UA）。
 */
const XHS_WEB_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
/** r498：小红书 Web 提取失败统一给用户的提示 */
const XHS_WEB_FAIL_MESSAGE: string = '小红书解析失败：页面未给出可下载内容，可在浏览器打开该链接后用抓取下载';
/**
 * r506：推特 Web 渲染兜底也失败时给用户的提示——走到兜底的推文本就是
 * 匿名通道不发数据的那类，网页端再取不到，原因只剩已删 / 上锁 / 需登录，
 * 如实写明，不退回泛化的「推特解析失败」。
 */
const TW_WEB_FAIL_MESSAGE: string = `推特解析失败：该推文在网页端也取不到（可能已删除、账号受保护，或需要登录后查看）。${LOGIN_HINT_TWITTER}`;
/** r507：12 秒上限时敏感拦截层还盖着的专用失败文案（gate 在场不交付占位图，按拦截层定性收尾） */
const TW_WEB_GATE_SENSITIVE_MESSAGE: string = `推特解析失败：该推文为敏感/年龄限制内容，未能提取到有效媒体。${LOGIN_HINT_TWITTER}（已登录请确认账号已开启敏感内容显示）`;
/** r507：12 秒上限时登录墙还挡着的专用失败文案 */
const TW_WEB_GATE_LOGIN_MESSAGE: string = `推特解析失败：该推文需要登录 X 后查看，网页端被登录墙挡住。${LOGIN_HINT_TWITTER}`;
/**
 * r509：auth=logged-out 连 3 轮的登录引导文案——未登录视角的敏感警告
 * 根本没有「显示」钮（r508 真机定性：reveal probe 恒 btn=-），再等满
 * 12 秒也是空转，提前收尾把话说到登录这一步：没登录 + 去哪登 + 重试。
 */
const TW_WEB_LOGIN_WALL_MESSAGE: string = `推特解析失败：内置浏览器尚未登录 X，这类推文登录后才能查看。${LOGIN_HINT_TWITTER}`;
/**
 * r605：YouTube 年龄门 Web 轨——加载播放页时账号 cookie 由 WebView 全局 cookie 池带上；
 * 页面能播说明 ytInitialPlayerResponse 含完整 streamingData，脚本把它 JSON 化回传。
 * 桌面 Chrome UA（与 YouTube 桌面播放器同口径，age-gate 通过率高于移动 UA）。
 */
const YT_WEB_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const YT_WEB_FAIL_MESSAGE: string = `YouTube 网页端未给出可下载地址。${LOGIN_HINT_YOUTUBE_AGE}`;
/** r762：合成失败保留的原始双轨清单（filesDir/sabr-pending-merge.json），
 * 下次同链接解析先补合成，免整片重录。 */
interface SabrPendingMerge {
  watchUrl: string;
  title: string;
  taskId: string;
  stamp: number;
  videoPath: string;
  audioPath: string;
  incomplete: boolean;
  fallbackPath: string;
}
/**
 * r605：YouTube 播放页轮询脚本。优先读 window.ytInitialPlayerResponse（含 streamingData /
 * videoDetails / captions），JSON 化回传；同时兜底扫 <video> 元素的 currentSrc 与
 * performance 资源里的 googlevideo/videoplayback 明文直链（播放器 decipher 后的真实地址）。
 */
const YT_POLL_SCRIPT: string = `(function(){
var out={pr:'',v:'',title:'',status:'',url:'',mse:'',net:'',cur:0,dur:0,ended:0,paused:1,hint:'',q:''};
try{out.url=location.href||'';}catch(e){}
/* r615：读 <video> 播放进度，供端侧判定「录到片尾」；顺带静音+倍速驱动播放，
   让 SABR 播放器持续请求后续分片（隐藏 WebView 里视频常处于暂停/低缓冲态）。 */
try{
var vv=null;
try{var vl=document.querySelectorAll('video');for(var vi=0;vi<vl.length;vi++){
if(vl[vi].duration>0||vl[vi].currentTime>0){vv=vl[vi];break;}if(!vv)vv=vl[vi];}}catch(e){}
if(vv){
try{out.cur=vv.currentTime||0;}catch(e){}
try{out.dur=vv.duration||0;}catch(e){}
try{out.ended=vv.ended?1:0;}catch(e){}
try{out.paused=vv.paused?1:0;}catch(e){}
try{out.hint=(vv.readyState||0)+'/'+(vv.networkState||0)+'/'+(vv.buffered?vv.buffered.length:0);}catch(e){}
try{var __be=0;if(vv.buffered){for(var __bi=0;__bi<vv.buffered.length;__bi++){if(vv.buffered.end(__bi)>__be)__be=vv.buffered.end(__bi);}}out.buf=__be;}catch(e){}
/* r756：页面一就绪就尝试锁定 hd1080（赶在首个 MSE 分片前，防低档分片混入），
   只设一次、失败不阻塞；回传当前画质供日志。无 1080 档时播放器自回落。 */
try{
var mp=document.getElementById('movie_player');
if(mp&&!window.__sabQSet){
var qok=false;
if(mp.setPlaybackQualityRange){mp.setPlaybackQualityRange('hd1080','hd1080');qok=true;}
else if(mp.setPlaybackQuality){mp.setPlaybackQuality('hd1080');qok=true;}
if(qok)window.__sabQSet=1;
}
var qq='';
if(mp&&mp.getPlaybackQuality)qq=mp.getPlaybackQuality()||'';
if(!qq&&vv&&vv.videoWidth)qq=vv.videoWidth+'x'+vv.videoHeight;
out.q=qq;
}catch(e){}
/* r758：静音无条件生效（驱动开启前页面自动播放也不出声，锁屏媒体会话不发声）；倍速/play 只在驱动开启时 */
try{if(!vv.muted){vv.muted=true;}}catch(e){}
try{if(vv.volume!==0){vv.volume=0;}}catch(e){}
try{var __mp=document.getElementById('movie_player');if(__mp){if(__mp.mute)__mp.mute();if(__mp.setVolume)__mp.setVolume(0);}}catch(e){}
if(window.__sabDrive){
try{var rt=(window.__sabRate===2)?2:4;if(rt===2){if(vv.playbackRate!==2){vv.playbackRate=2;}}else if(vv.playbackRate<4){vv.playbackRate=4;}}catch(e){}
try{if(vv.paused){var pp=vv.play();if(pp&&pp.catch)pp.catch(function(e){});}}catch(e){}
/* r621：撤销 r620 的机械 seek——硬改 currentTime 不会让 SABR 客户端发下一批请求，
   反而把播放器状态搞崩（真机 cur=0.0/0.0s）。改为「保活」：分享解析用的是隐藏 WebView，
   Chromium 会节流后台页定时器，YouTube 的 SABR 请求循环因此停摆。这里装一个定时器周期性
   派发 visibilitychange/focus 唤醒播放器，并把 document.hidden 伪装成 false。 */
try{
if(!window.__sabKeepAlive){
window.__sabKeepAlive=1;
try{Object.defineProperty(document,'hidden',{get:function(){return false;},configurable:true});
Object.defineProperty(document,'visibilityState',{get:function(){return 'visible';},configurable:true});}catch(e){}
window.__sabKA=setInterval(function(){
try{document.dispatchEvent(new Event('visibilitychange'));}catch(e){}
try{window.dispatchEvent(new Event('focus'));}catch(e){}
try{var v=document.querySelector('video');if(v){try{v.muted=true;v.volume=0;}catch(e){}if(v.paused&&window.__sabDrive){var q=v.play();if(q&&q.catch)q.catch(function(e){});}}}catch(e){}
},1000);
}
}catch(e){}
out.seek=0;
}
}
}catch(e){}
/* r621 SABR 网络诊断：hook XHR/fetch，观测播放器是否还在向 SABR 端点请求下一批分片。
   目的：定位「60s 后分片冻结」到底是客户端停发请求(可见性/定时器节流)还是服务端拒绝(PO token/保护态)。
   只统计，不改请求，不影响播放。 */
try{
if(!window.__sabNetProbe){
window.__sabNetProbe={xhrN:0,fetchN:0,lastXhrMs:0,lastFetchMs:0,sabrHost:'',sample:''};
/* XHR：YouTube SABR 播放器用 XHR POST protobuf 到 videoplayback/sabr 端点 */
try{
/* r622：判断请求是不是媒体分片请求的关键——记 method + URL path + 响应状态 + 响应体前几字节魔数。
   若响应是 UMP(二进制)且含 1a45dfa3/66747970 则是真分片；若一直 200 但无媒体 = 服务端保护态(PO token)。 */
function __sabIsMedia(u){try{return u&&(u.indexOf('videoplayback')>=0||u.indexOf('/sabr')>=0||u.indexOf('sabr')>=0&&u.indexOf('youtubei')<0);}catch(e){return false;}}
function __sabPath(u){try{var q=u.indexOf('?');var base=q>0?u.substring(0,q):u;var parts=base.split('/');return parts[parts.length-1]||base.substring(base.length-24);}catch(e){return '?';}}
var XO=XMLHttpRequest.prototype.open;
XMLHttpRequest.prototype.open=function(m,u){
try{var s=''+(u||'');if(__sabIsMedia(s)){
var p=window.__sabNetProbe;p.xhrN++;p.lastXhrMs=Date.now();p.lastMethod=''+(m||'');
if(!p.sabrHost){try{p.sabrHost=new URL(s,location.href).host;}catch(e2){p.sabrHost=s.substring(0,40);}}
p.lastPath=__sabPath(s);
if(!p.sample){p.sample=s.substring(0,180);}
}}catch(e){}
return XO.apply(this,arguments);};
/* XHR send：记请求体长度（protobuf body） */
var XS=XMLHttpRequest.prototype.send;
XMLHttpRequest.prototype.send=function(b){
try{var p=window.__sabNetProbe;if(p.lastXhrMs>0&&Date.now()-p.lastXhrMs<50){
p.bodyLen=(b&&b.byteLength)||(typeof b==='string'?b.length:0);
var self=this;var old=this.onreadystatechange;
this.addEventListener('readystatechange',function(){
try{if(self.readyState===4){p.lastStatus=self.status;p.respLen=(self.response&&self.response.byteLength)||(self.responseText?self.responseText.length:0);
try{var ab=self.response;if(ab&&ab.byteLength){var u=new Uint8Array(ab,0,Math.min(8,ab.byteLength)),h='';for(var z=0;z<u.length;z++)h+=('0'+u[z].toString(16)).slice(-2);p.respHead=h;}}catch(e2){}
}}catch(e){}
});
}}catch(e){}
return XS.apply(this,arguments);};
}catch(e){}
/* fetch：记录 method + path + 响应状态 */
try{
var OF=window.fetch;
if(OF){window.fetch=function(){
var s='';var a0=arguments[0];if(typeof a0==='string')s=a0;else if(a0&&a0.url)s=a0.url;
var init=arguments[1]||{};
if(__sabIsMedia(s)){
var p=window.__sabNetProbe;p.fetchN++;p.lastFetchMs=Date.now();
p.fMethod=(init.method||'GET')+'';p.fPath=__sabPath(s);
try{p.fBodyLen=(init.body&&init.body.byteLength)||(typeof init.body==='string'?init.body.length:0);}catch(e){}
if(!p.fSample){p.fSample=s.substring(0,180);}
return OF.apply(this,arguments).then(function(r){
try{p.fStatus=r.status;var ct=r.headers&&r.headers.get?r.headers.get('content-type'):'';p.fContentType=(ct||'').substring(0,40);}catch(e){}
return r;
});
}
return OF.apply(this,arguments);};}
}catch(e){}
}
}catch(e){}
try{
var _np=window.__sabNetProbe||{};
out.net=JSON.stringify({x:_np.xhrN||0,f:_np.fetchN||0,lx:_np.lastXhrMs||0,lf:_np.lastFetchMs||0,h:_np.sabrHost||'',
s:_np.sample||'',fsample:_np.fSample||'',fm:_np.fMethod||'',fp:_np.fPath||'',fst:_np.fStatus||0,fc:_np.fContentType||'',fb:_np.fBodyLen||0,
xm:_np.lastMethod||'',xp:_np.lastPath||'',xs:_np.lastStatus||0,bl:_np.bodyLen||0,rl:_np.respLen||0,rh:_np.respHead||''});
}catch(e){}
/* r611 MSE 探针：纯观测 hook appendBuffer，原样调用不影响播放。统计分片次数/字节/MIME/头部魔数，
   用于确认 SABR 播放器是否把 fMP4 分片喂进 SourceBuffer（是则未来可从这里旁路拼视频）。 */
try{
if(!window.__mseProbe){
window.__mseProbe={n:0,bytes:0,mime:'',heads:[],chunks:[],tracks:{},dropped:0};
window.__sbTk=new WeakMap();window.__sbSeq=0;window.__sbId=new WeakMap();
var SA=window.SourceBuffer;
if(SA&&SA.prototype&&SA.prototype.appendBuffer){
var oa=SA.prototype.appendBuffer;
SA.prototype.appendBuffer=function(dt){
var __ret=oa.apply(this,arguments);
try{
var p=window.__mseProbe;
p.n++;
if(dt&&dt.byteLength){
p.bytes+=dt.byteLength;
/* r614：mimeType 在 ArkWeb 里常读不到（真机 mimes={}），改用 SourceBuffer 实例分轨——
   每个实例一个稳定 id，YouTube 通常 video/audio 各一个 SourceBuffer。 */
var tk=window.__sbTk.get(this);
if(!tk){
tk='t'+window.__sbSeq;window.__sbSeq++;
window.__sbTk.set(this,tk);
var m0='';try{m0=this.mimeType||'';}catch(e2){}
p.tracks[tk]=m0;
}
/* r762：轨身份按 init 段 CodecID 定 tv/ta，跨 pass 重载不漂移（旧 t0/t1 按
   首片顺序编号，重载后音视频顺序互换即混轨，merge 必报 Invalid data）。
   身份未定前的非 init 片不入队；init 本身照常入队，Ark 侧负责写/跳过。
   未知 CodecID 不退回顺序编号（跨 pass 必混轨），丢弃并计 dropped。 */
var __id=window.__sbId.get(this);
if(!__id){
var __u0=new Uint8Array(dt);
var __n0=Math.min(__u0.length,4096);
var __isInit=(__n0>=4&&__u0[0]===0x1A&&__u0[1]===0x45&&__u0[2]===0xDF&&__u0[3]===0xA3)||
(__n0>=8&&__u0[4]===0x66&&__u0[5]===0x74&&__u0[6]===0x79&&__u0[7]===0x70);
if(__isInit){
var __cs='';
for(var __ci=0;__ci<__n0;__ci++){__cs+=String.fromCharCode(__u0[__ci]);}
if(__cs.indexOf('V_VP9')>=0||__cs.indexOf('V_VP8')>=0||__cs.indexOf('V_AV1')>=0||__cs.indexOf('V_MPEG4')>=0||
__cs.indexOf('vp09')>=0||__cs.indexOf('av01')>=0||__cs.indexOf('avc1')>=0||__cs.indexOf('hev1')>=0||__cs.indexOf('hvc1')>=0){__id='tv';}
else if(__cs.indexOf('A_OPUS')>=0||__cs.indexOf('A_VORBIS')>=0||__cs.indexOf('A_AAC')>=0||__cs.indexOf('A_MPEG')>=0||
__cs.indexOf('mp4a')>=0||__cs.indexOf('Opus')>=0){__id='ta';}
if(__id){
var __oldTk=tk;
window.__sbId.set(this,__id);
window.__sbTk.set(this,__id);
tk=__id;
try{var __mm=p.tracks[__oldTk]||'';delete p.tracks[__oldTk];p.tracks[__id]=__mm;}catch(em){}
}else{
/* 未知 CodecID 绝不退回顺序编号（跨 pass 必混轨）：丢弃并标记，Ark 侧标不完整 */
p.dropped=(p.dropped||0)+1;
try{p.tracks[tk]='unknown-codec';}catch(em){}
return __ret;
}
}else{
/* 身份未定前的非 init 片一律不入队（MSE 每轨首片必为 init，正常不触发） */
p.dropped=(p.dropped||0)+1;
return __ret;
}
}
/* r614：拷进普通数组（drain 侧用 slice，不能用 subarray）；最多 1200 片防内存爆 */
if(p.chunks.length<4000&&(p.cachedBytes||0)+dt.byteLength<=268435456){
/* r757：入队预切<=512KB小片——超大单片会堵死drain队首（批次预算至少带1片，
   单片超IPC上限时同批无限重试）；同轨字节流顺序落盘，切片不影响合成 */
try{var __u=new Uint8Array(dt);for(var __o=0;__o<__u.length;__o+=524288){
p.chunks.push({b:Array.prototype.slice.call(__u.subarray(__o,Math.min(__o+524288,__u.length))),t:tk});}
p.cachedBytes=(p.cachedBytes||0)+dt.byteLength;}catch(e){}
}else{p.overflow=1;}
}
if(!p.mime){try{if(this.mimeType)p.mime=this.mimeType;}catch(e){}}
if(p.heads.length<3&&dt&&dt.byteLength>12){
var u=new Uint8Array(dt,0,12),h='';
for(var z=0;z<12;z++){h+=('0'+u[z].toString(16)).slice(-2);}
p.heads.push(h);
}
}catch(e){}
return __ret;
};
}
}
}catch(e){}
try{
var pp=window.__mseProbe||{};
out.mse=JSON.stringify({n:pp.n||0,bytes:pp.bytes||0,mime:pp.mime||'',heads:pp.heads||[],
cap:(pp.chunks||[]).length,tracks:pp.tracks||{},dropped:pp.dropped||0});
}catch(e){}
try{
var pr=window.ytInitialPlayerResponse;
if(pr&&typeof pr==='object'){
try{if(pr.playabilityStatus)out.status=pr.playabilityStatus.status||'';}catch(e){}
try{if(pr.videoDetails)out.title=pr.videoDetails.title||'';}catch(e){}
/* r758：录制驱动开启后跳过 pr 全量序列化——每700ms回传streamingData大JSON挤占runJavaScript IPC，疑与drain/ACK回调挂死相关 */
if(!window.__sabDrive){try{out.pr=JSON.stringify({videoDetails:pr.videoDetails,streamingData:pr.streamingData,captions:pr.captions,playabilityStatus:pr.playabilityStatus});}catch(e){}}
}
}catch(e){}
if(!out.v){try{var vs=document.querySelectorAll('video');for(var i=0;i<vs.length;i++){
var s='';try{s=vs[i].currentSrc||vs[i].src||'';}catch(e){}
if(s&&s.indexOf('videoplayback')>=0){out.v=s;break;}
var ss=vs[i].querySelectorAll?vs[i].querySelectorAll('source'):[];for(var j=0;j<ss.length;j++){
var q='';try{q=ss[j].src||ss[j].getAttribute('src')||'';}catch(e){}
if(q&&q.indexOf('videoplayback')>=0){out.v=q;break;}}
if(out.v)break;}}catch(e){}}
if(!out.v){try{var es=performance.getEntriesByType('resource');for(var k=es.length-1;k>=0;k--){
var nm=es[k].name||'';if(nm.indexOf('googlevideo.com/videoplayback')>=0){out.v=nm;break;}}}catch(e){}}
if(!out.title){try{out.title=document.title||'';}catch(e){}}
return JSON.stringify(out);
})();`;
/**
 * r612：把 r611 hook 缓存的 WebM 分片分批取回。每片转 base64，带 m(轨 mimeType) 供分轨落盘。
 * 游标放 window.__sabDrainIdx，多次调用逐批推进；done=1 表示已取完；total 为分片总数。
 * 每次至多取 40 片（约 1.8MB 原始 → 2.4MB base64），控制单次 runJavaScript 回传体积。
 */
const YT_SABR_DRAIN_SCRIPT: string = `(function(){
/* r751/593残余(440)：分批回传——只窥视队首一批（至多 64 片）并打批次号，
   Ark 侧落盘成功后回 ACK 才从缓存移除；失败/丢包下轮原样重取，不丢片。 */
var o={gtotal:0,remaining:0,batch:-1,overflow:0,parts:[]};
try{
var p=window.__mseProbe;
if(!p||!p.chunks){return JSON.stringify(o);}
var chunks=p.chunks;
o.gtotal=window.__sabGTotal||0;
o.overflow=p.overflow?1:0;
/* r759：毒批次自愈——队列空时建的 pending n=0 会让后续 parts 恒空、drain 永久停摆
   （真机落盘29片后停、cap涨384无ACK日志）；n=0 的 pending 直接清除重建 */
if(window.__sabPendingBatch&&window.__sabPendingBatch.n===0){window.__sabPendingBatch=null;}
if(chunks.length===0){o.remaining=0;return JSON.stringify(o);}
if(window.__sabPendingBatch===undefined||window.__sabPendingBatch===null){
/* r757：批次按字节预算截断（<=1.5MB 且 <=16 片，至少1片）——64片base64载荷可达
   数十MB，超 ArkWeb runJavaScript IPC 上限后静默挂死/解析失败，drain 永久停摆 */
var __bn=0;var __bb=0;
while(__bn<chunks.length&&__bn<16){
var __bl=(chunks[__bn].b||[]).length;
if(__bn>0&&__bb+__bl>1572864)break;
__bb+=__bl;__bn++;
}
window.__sabPendingBatch={id:(window.__sabBatchSeq=(window.__sabBatchSeq||0)+1),n:__bn};
}
var pend=window.__sabPendingBatch;
o.batch=pend.id;
var batch=chunks.slice(0,pend.n);
for(var k=0;k<batch.length;k++){
var it=batch[k];
var b='';
try{
var u=it.b;var CH=0x8000;
for(var z=0;z<u.length;z+=CH){
b+=String.fromCharCode.apply(null,u.slice(z,z+CH));
}
b=btoa(b);
}catch(e){b='';}
o.parts.push({t:it.t||'t0',m:it.m||'',b:b});
}
o.remaining=chunks.length;
}catch(e){}
return JSON.stringify(o);
})();`;
/** r759：SABR 录制忙碌的模块级共享标志——录制在 hostOnly 常驻宿主实例，
 * 解析弹窗是另一实例，submitParse 超时续期查本标志（查自己字段恒 false 误报超时） */
let ytSabrBusyGlobal: boolean = false;
/**
 * r338：cleanapi 详情请求用的桌面 Chrome UA（与 ShareParser 的 DESKTOP_UA
 * 同串；r336 探针阶段曾借它加载主站，探针已撤、常量留给 cleanapi 用）。
 */
const DOUYIN_DESKTOP_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
/**
 * r313：抖音页面轮询脚本——读第一个 video 的地址、og 标题、描述和大图列表，拼成 JSON 返回。
 * runJavaScript 的字符串结果会被 ArkWeb 再包一层引号，调用方按 BrowserLite 的老办法解包。
 * r314：多带三个诊断 / 旁路字段——perf 是性能条目里第一个疑似视频文件的资源地址
 * （域名带 douyinvod，或带 .mp4 且域名带 snssdk / douyin），htmlLen 是文档 HTML
 * 长度，bodyHint 是正文开头 60 字（认验证页、拦截页用）。
 * r318：再多带 imgsAll——DOM 全量图集（扫所有 img 的 currentSrc / src /
 * data-src / data-original / srcset 首址，脚本侧已按抖音 CDN 域名过滤、排除
 * avatar、去重保序），懒加载还没真加载的图靠它才能收齐；imgs 字段原样保留。
 * r496：再多带 text——页面可见文本（body.innerText）前 200 字；新版分享页的
 * 签名接口在 Web 里失败时，页面会自己把错误字样（如 Internal error）渲染
 * 出来，靠它认页错、报错时带页面原话。
 * r319：imgsAll 改按「照片」归组——同一 img 的全部候选地址（srcset 每一项、
 * data-src、data-original、src、currentSrc）先过滤，再以去掉查询串与 ~tplv-
 * 模板后缀的地址为键归组，每组只留最佳变体：优先不带 dy-shrink 的，其次
 * dy-shrink 宽度数字最大的，平局取先遇到的；赢家保留完整原地址（签名不动）。
 * r320：imgsAll 收集时整元素跳过「已加载且 naturalWidth<500」的小图——已加载
 * 又小的一定是页面装饰（logo / 图标 / 角标，r319 真机混进一张 180×72 的抖音
 * logo JPEG、还被命名成 .png）；图集照片要么还没加载（naturalWidth=0，靠
 * data-src 等候选地址照收）、要么加载了也是大图，不受这条门影响。
 * r325：imgsAll 再整元素跳过「被链到其他作品的链接包裹」的 img——用户纠正
 * 「时至今日」那篇作品其实只有 1 张图，我们收的第 2 张是作者另一作品的封面：
 * 分享页下半部会渲染作者其他作品 / 推荐作品的封面，与正片同仓库（tos-cn-i-
 * 0813c000-ce），r324 的仓库分组分不开。脚本从 location.href 抠当前作品 id，
 * 逐 img 往上找最近的 <a> 祖先（至多 8 层），其 href 能抠出作品 id（share/
 * note|video、/detail/、group_id 三种式样依次试）且与当前 id 不同才跳过；
 * href 抠不出 id、或页面地址抠不出当前 id 时整条规则不生效。跳过数经 owSkip
 * 字段回传，收尾时落一行 other-work skip 日志——残余风险：若真机页面把其他
 * 作品封面做成可点 div 而非 <a>，本规则不会触发（skip 恒 0 而多图仍出现），
 * 靠这行日志的有无定性，本版不臆造其他结构规则。
 * r326（诊断版，行为不变）：轮询脚本多带 fps——每个 imgsAll 赢家对应 img 元素
 * 的结构指纹（祖先链 5 层「标签.首个类名」/ getBoundingClientRect 整数 /
 * naturalWidth×naturalHeight，每条截断 110 字、至多 8 条）。赢家→元素映射在
 * 脚本侧用 pElem 与 pBest 同步维护（建组与两次换赢家时都记下贡献元素）。图文
 * 两种收尾（双稳 / 15 秒最佳快照）在 settle 前落一行 ShareParseWeb domfp——
 * r325 真机证明异作品封面不是 <a> 包裹（skip 行未现），且与正片同仓库、地址
 * 形态也像，下一刀的结构判据要先有这份真机 DOM 证据，本版只取证不过滤。
 * （r326 未单独交付，与 r327 一并出。）
 * r327：① 结构过滤——imgsAll 组装完后按赢家元素再筛一轮：第一个赢家元素定
 * 基准（其祖父容器 + 页面 rect 宽高），其余赢家须「与基准同祖父容器」或
 * 「宽高都与基准差 ≤15%」才保留（基准宽或高为 0 时只认容器）；正片是同一
 * 轮播的一组幻灯片、或文章里同尺寸的一组图，异作品封面在推荐区、容器与
 * 尺寸都不同。丢弃数经 structDrop 回传，收尾落一行 struct drop 日志（恒落，
 * 含 0——先看清规则在真机上的实际行为再收紧）。② 优先干净版——同一元素
 * 的候选先分水印（tplv-dy-water / -water-v）与干净两组：只要有干净候选，
 * 水印候选整个不参与挑选（签名地址改不得、403 已验，只能用页面另行签好
 * 的干净变体）；全是水印时照旧。
 * r328：脚本数据成员资格过滤——r327 真机 domfp 定案：正片与异作品封面是
 * 同一条 related 轨道里相邻的两个格子（同祖先链、同尺寸 163×217），容器 /
 * 尺寸判据原理上分不开。改用页面自带数据：当前作品的图片在初始文档的
 * <script> 数据（SSR / 注水 JSON）里有完整地址，异作品封面是页面跑起来
 * 后客户端调接口渲染的，其地址不在任何 <script> 文本里。脚本每轮把全部
 * <script> 文本（上限 300 万字）先解转义（\/ 与 \u002f 归一为 /），再用
 * CDN 地址式样抠出图片对象 id 集合；imgsAll 赢家逐个抠自身对象 id，不在
 * 集合里的丢弃（scriptDrop 回传，scriptIds 回传集合大小）。守卫：集合
 * 非空且至少一个赢家命中才启用过滤——最坏情况与 r327 行为完全一致，
 * 不会把正片误删。集合大小与丢弃数收尾落一行 scriptids 日志。
 */
const DOUYIN_POLL_SCRIPT: string = `(function(){var v='';var hv=0;var dmusic='';var vdur=-1;` +
  `var isAud=function(u){if(!u){return false;}var low=u.split('?')[0].toLowerCase();` +
  `return u.toLowerCase().indexOf('ies-music')>=0||/\\.(mp3|m4a|aac|ogg|opus|flac|wav)$/.test(low)||` +
  `u.toLowerCase().indexOf('video_id=http')>=0&&u.toLowerCase().indexOf('ies-music')>=0;};` +
  `var vs=document.querySelectorAll('video');` +
  `for(var i=0;i<vs.length;i++){var s='';try{s=vs[i].currentSrc||vs[i].src||'';}catch(e){}` +
  `if(!s){var ss=vs[i].querySelectorAll('source');for(var j=0;j<ss.length;j++){` +
  `try{s=ss[j].src||ss[j].getAttribute('src')||'';}catch(e){}if(s)break;}}` +
  `if(s&&isAud(s)){if(!dmusic){dmusic=s.indexOf('video_id=http')>=0?` +
  `decodeURIComponent(s.substring(s.indexOf('video_id=')+9).split('&')[0]):s;}continue;}` +
  `hv=1;try{if(isFinite(vs[i].duration)&&vs[i].duration>0){vdur=vs[i].duration;}}catch(e){}` +
  `if(s){v=s;break;}}` +
  `var title='';var og=document.querySelector('meta[property="og:title"]');` +
  `if(og){title=og.getAttribute('content')||'';}if(!title){title=document.title||'';}` +
  `var desc='';var dm=document.querySelector('meta[name="description"]');` +
  `if(dm){desc=dm.getAttribute('content')||'';}` +
  `var imgs=[];var is=document.querySelectorAll('img');` +
  `for(var k=0;k<is.length;k++){var im=is[k];try{if(im.naturalWidth>=500){` +
  `var u=im.currentSrc||im.src||'';if(u){imgs.push(u);}}}catch(e){}}` +
  `var imgsAll=[];var cdns=['byteimg','snssdk','douyinpic','bytecdn'];` +
  `var pOrder=[];var pBest={};var pElem={};` +
  `var curId='';try{var cm=location.href.match(/(?:share\\/)?(?:note|video|slides)\\/(\\d{10,})/);if(cm){curId=cm[1];}}catch(e){}` +
  `var owSkip=0;` +
  `for(var m=0;m<is.length;m++){var im2=is[m];` +
  `try{if(im2.naturalWidth>0&&im2.naturalWidth<500){continue;}}catch(e){}` +
  `if(curId){var owHit=false;var anc=im2.parentElement;var lv=0;` +
  `while(anc&&lv<8){lv++;` +
  `if(anc.tagName==='A'){var hr='';try{hr=anc.getAttribute('href')||'';}catch(e){}` +
  `if(hr){var wid='';var mm=hr.match(/share\\/(?:note|video|slides)\\/(\\d{10,})/);if(mm){wid=mm[1];}` +
  `if(!wid){mm=hr.match(/\\/detail\\/(\\d{10,})/);if(mm){wid=mm[1];}}` +
  `if(!wid){mm=hr.match(/[?&]group_id=(\\d{10,})/);if(mm){wid=mm[1];}}` +
  `if(wid&&wid!==curId){owHit=true;}}` +
  `break;}` +
  `anc=anc.parentElement;}` +
  `if(owHit){owSkip++;continue;}}` +
  `var cand=[];` +
  `try{var sset=im2.getAttribute('srcset');if(sset){var parts=sset.split(',');` +
  `for(var pi=0;pi<parts.length;pi++){var tok=parts[pi].trim().split(' ')[0];if(tok){cand.push(tok);}}}}catch(e){}` +
  `try{var a2=im2.getAttribute('data-src');if(a2){cand.push(a2);}}catch(e){}` +
  `try{var a3=im2.getAttribute('data-original');if(a3){cand.push(a3);}}catch(e){}` +
  `try{var a1=im2.getAttribute('src');if(a1){cand.push(a1);}}catch(e){}` +
  `try{if(im2.currentSrc){cand.push(im2.currentSrc);}}catch(e){}` +
  `var hasClean=false;for(var cj=0;cj<cand.length;cj++){var cu=cand[cj];if(cu.indexOf('//')===0){cu='https:'+cu;}` +
  `var cl=cu.toLowerCase();if(cu.indexOf('http')!==0||cl.indexOf('avatar')>=0){continue;}` +
  `var cok=false;for(var ch=0;ch<cdns.length;ch++){if(cl.indexOf(cdns[ch])>=0){cok=true;break;}}if(!cok){continue;}` +
  `if(cl.indexOf('tplv-dy-water')<0&&cl.indexOf('-water-v')<0){hasClean=true;break;}}` +
  `for(var n=0;n<cand.length;n++){var uu=cand[n];if(uu.indexOf('//')===0){uu='https:'+uu;}` +
  `if(uu.indexOf('http')!==0){continue;}var low=uu.toLowerCase();if(low.indexOf('avatar')>=0){continue;}` +
  `if(hasClean&&(low.indexOf('tplv-dy-water')>=0||low.indexOf('-water-v')>=0)){continue;}` +
  `var okh=false;for(var h=0;h<cdns.length;h++){if(low.indexOf(cdns[h])>=0){okh=true;break;}}` +
  `if(!okh){continue;}` +
  `var key=uu.split('?')[0];var ti=key.indexOf('~');if(ti>=0){key=key.substring(0,ti);}` +
  `var shr=low.indexOf('dy-shrink')>=0;var wid=0;` +
  `if(shr){var si=low.indexOf('dy-shrink:');if(si>=0){var wn='';var ci=si+10;` +
  `while(ci<low.length&&low.charAt(ci)>='0'&&low.charAt(ci)<='9'){wn+=low.charAt(ci);ci++;}` +
  `if(wn){wid=parseInt(wn,10);}}}` +
  `var cur=pBest[key];` +
  `if(!cur){pBest[key]={u:uu,s:shr,w:wid};pOrder.push(key);pElem[key]=im2;}` +
  `else if(cur.s&&!shr){cur.u=uu;cur.s=false;cur.w=wid;pElem[key]=im2;}` +
  `else if(cur.s&&shr&&wid>cur.w){cur.u=uu;cur.w=wid;pElem[key]=im2;}}}` +
  `for(var oi=0;oi<pOrder.length;oi++){imgsAll.push(pBest[pOrder[oi]].u);}` +
  `var fps=[];` +
  `var fpOne=function(el){var path='';var anc=null;try{anc=el.parentElement;}catch(e){}` +
  `var lv2=0;while(anc&&lv2<5){lv2++;var tg='';try{tg=(anc.tagName||'').toLowerCase();}catch(e){}` +
  `var ct='';try{var cn=anc.className;if(cn!==null&&cn!==undefined){if(typeof cn!=='string'){cn=cn.toString();}` +
  `var toks=(''+cn).split(/\\s+/);for(var txi=0;txi<toks.length;txi++){if(toks[txi]){ct=toks[txi];break;}}}}catch(e){}` +
  `if(ct){ct=ct.toLowerCase().replace(/[^a-z0-9-]/g,'').substring(0,12);}` +
  `path+=(path?'/':'')+tg+(ct?('.'+ct):'');try{anc=anc.parentElement;}catch(e){anc=null;}}` +
  `var rr='';try{var gr=el.getBoundingClientRect();rr='|r'+Math.round(gr.top)+','+Math.round(gr.left)+','+Math.round(gr.width)+','+Math.round(gr.height);}catch(e){}` +
  `var nn='';try{nn='|n'+(el.naturalWidth||0)+'x'+(el.naturalHeight||0);}catch(e){}` +
  `var fs=path+rr+nn;if(fs.length>110){fs=fs.substring(0,110);}return fs;};` +
  `for(var fi=0;fi<pOrder.length&&fi<8;fi++){var fstr='';try{fstr=fpOne(pElem[pOrder[fi]]);}catch(e){}fps.push(fstr);}` +
  `var structDrop=0;` +
  `if(pOrder.length>1){var gpList=[];var gpUid=0;` +
  `var gpKeyOf=function(el){var gp=null;try{gp=el.parentElement?el.parentElement.parentElement:null;}catch(e){}` +
  `if(!gp){gpUid++;return 'u'+gpUid;}` +
  `for(var gi=0;gi<gpList.length;gi++){if(gpList[gi]===gp){return gi;}}` +
  `gpList.push(gp);return gpList.length-1;};` +
  `var rectOf=function(el){var w=0;var h=0;try{var r9=el.getBoundingClientRect();w=Math.round(r9.width);h=Math.round(r9.height);}catch(e){}return [w,h];};` +
  `var refEl=pElem[pOrder[0]];var g0=gpKeyOf(refEl);var r0=rectOf(refEl);var w0=r0[0];var h0=r0[1];` +
  `var keptAll=[];var keptFps=[];` +
  `for(var si2=0;si2<pOrder.length;si2++){var el2=pElem[pOrder[si2]];var keep=false;` +
  `if(si2===0){keep=true;}else if(gpKeyOf(el2)===g0){keep=true;}` +
  `else if(w0>0&&h0>0){var rs=rectOf(el2);if(Math.abs(rs[0]-w0)<=0.15*w0&&Math.abs(rs[1]-h0)<=0.15*h0){keep=true;}}` +
  `if(keep){keptAll.push(imgsAll[si2]);if(si2<fps.length){keptFps.push(fps[si2]);}}else{structDrop++;}}` +
  `imgsAll=keptAll;fps=keptFps;}` +
  `var BS=String.fromCharCode(92);` +
  `var idSet={};var scriptIds=0;` +
  `try{var scs=document.scripts;var sAll='';` +
  `for(var sci=0;sci<scs.length&&sAll.length<3000000;sci++){var st='';try{st=scs[sci].textContent||'';}catch(e){}` +
  `if(st){if(sAll.length+st.length>3000000){st=st.substring(0,3000000-sAll.length);}sAll+=st;}}` +
  `if(sAll){sAll=sAll.split(BS+'/').join('/').split(BS+'u002f').join('/').split(BS+'u002F').join('/').split(BS+'U002f').join('/').split(BS+'U002F').join('/');` +
  `var idRe=/(?:douyinpic|douyincdn|byteimg|snssdk)[^\\/\\s"']*\\/(?:obj\\/)?[^\\/~?"'\\s]+\\/([A-Za-z0-9_-]{16,})(?:[~?"']|$)/g;var sm=null;` +
  `while((sm=idRe.exec(sAll))!==null){if(!idSet[sm[1]]){idSet[sm[1]]=1;scriptIds++;}}}}catch(e){}` +
  `var oidOf=function(u){var mm=null;try{mm=u.match(/(?:douyinpic|douyincdn|byteimg|snssdk)[^\\/]*\\/(?:obj\\/)?[^\\/~?"']+\\/([A-Za-z0-9_-]{16,})(?:[~?"']|$)/);}catch(e){}return mm?mm[1]:'';};` +
  `var scriptDrop=0;` +
  `if(scriptIds>0&&imgsAll.length>0){var oids=[];var anyIn=false;` +
  `for(var wi=0;wi<imgsAll.length;wi++){var oid=oidOf(imgsAll[wi]);oids.push(oid);if(oid&&idSet[oid]){anyIn=true;}}` +
  `if(anyIn){var fAll=[];var fFps=[];` +
  `for(var wj=0;wj<imgsAll.length;wj++){if(oids[wj]&&idSet[oids[wj]]){fAll.push(imgsAll[wj]);if(wj<fps.length){fFps.push(fps[wj]);}}else{scriptDrop++;}}` +
  `imgsAll=fAll;fps=fFps;}}` +
  `var perf='';try{var es=performance.getEntriesByType('resource');` +
  `for(var q=0;q<es.length;q++){var nm=es[q].name||'';var host='';` +
  `try{host=new URL(nm).hostname;}catch(e){}` +
  `if(!isAud(nm)&&(host.indexOf('douyinvod')>=0||(nm.indexOf('.mp4')>=0&&(host.indexOf('snssdk')>=0||host.indexOf('douyin')>=0||host.indexOf('365yg')>=0)))){perf=nm;break;}}}catch(e){}` +
  `var htmlLen=-1;try{htmlLen=document.documentElement.outerHTML.length;}catch(e){}` +
  `var bodyHint='';try{if(document.body&&document.body.innerText){bodyHint=document.body.innerText.substring(0,60);}}catch(e){}` +
  `var text='';try{if(document.body&&document.body.innerText){text=document.body.innerText.substring(0,200);}}catch(e){}` +
  `var rimgs=[];var rlive=[];var rvideo='';var rmusic='';var rmusicTitle='';var atype=-1;var liveHint=0;var rvdur=-1;` +
  `try{var roots=[];try{if(window._ROUTER_DATA){roots.push(window._ROUTER_DATA);}}catch(e){}` +
  `try{var rd=document.getElementById('RENDER_DATA');if(rd&&rd.textContent){roots.push(JSON.parse(decodeURIComponent(rd.textContent)));}}catch(e){}` +
  `var pickUrl=function(list){var best='';var bestW=-1;if(!list||!list.length){return '';}` +
  `for(var i=0;i<list.length;i++){var u=list[i];if(typeof u!=='string'||u.indexOf('http')!==0){continue;}` +
  `var low=u.toLowerCase();var w=0;var si=low.indexOf('dy-shrink:');` +
  `if(si>=0){var wn='';var ci=si+10;while(ci<low.length&&low.charAt(ci)>='0'&&low.charAt(ci)<='9'){wn+=low.charAt(ci);ci++;}if(wn){w=parseInt(wn,10);}}` +
  `if(low.indexOf('dy-water')>=0||low.indexOf('tplv-dy-water')>=0){w=w-100000;}` +
  `if(!best||w>bestW){bestW=w;best=u;}}return best;};` +
  `var playOf=function(rec){if(!rec||typeof rec!=='object'){return '';}` +
  `var pas=[rec.play_addr,rec.play_addr_h264,rec.play_addr_bytevc1,rec.download_addr,rec];` +
  `var jumpFallback='';` +
  `for(var pai=0;pai<pas.length;pai++){var pa=pas[pai];` +
  `if(pa&&Array.isArray(pa.url_list)){var clean=[];var cleanCdn=[];` +
  `for(var pi2=0;pi2<pa.url_list.length;pi2++){var pu=pa.url_list[pi2];` +
  `if(typeof pu==='string'&&pu.indexOf('http')===0&&!isAud(pu)){clean.push(pu);` +
  `if(pu.indexOf('/aweme/v1/play')<0){cleanCdn.push(pu);}}}` +
  `var u=pickUrl(cleanCdn);if(u){return u;}` +
  `if(!jumpFallback){jumpFallback=pickUrl(clean);}}` +
  `if(pa&&typeof pa.uri==='string'&&pa.uri.indexOf('http')===0&&!isAud(pa.uri)){` +
  `if(pa.uri.indexOf('/aweme/v1/play')<0){return pa.uri;}if(!jumpFallback){jumpFallback=pa.uri;}}}` +
  `return jumpFallback;};` +
  `var liveOf=function(imo){var boxes=[imo.video,imo.live_photo,imo.live_video,imo.motion_video,imo.dynamic_video,imo.live_photo_info,imo.livePhoto,imo.motion,imo.dynamic,imo.live];` +
  `for(var bi2=0;bi2<boxes.length;bi2++){var bx=boxes[bi2];` +
  `if(typeof bx==='string'&&bx.indexOf('http')===0&&!isAud(bx)){return bx;}` +
  `if(!bx||typeof bx!=='object'){continue;}var lu=playOf(bx);if(lu){return lu;}` +
  `if(Array.isArray(bx.bit_rate)){for(var bj=0;bj<bx.bit_rate.length;bj++){lu=playOf(bx.bit_rate[bj]);if(lu){return lu;}}}` +
  `if(bx.video&&typeof bx.video==='object'){lu=playOf(bx.video);if(lu){return lu;}` +
  `if(Array.isArray(bx.video.bit_rate)){for(var bk=0;bk<bx.video.bit_rate.length;bk++){lu=playOf(bx.video.bit_rate[bk]);if(lu){return lu;}}}}}` +
  `var direct=[imo.live_url,imo.video_url,imo.motion_url,imo.live_photo_url,imo.live_video_url,imo.dynamic_url];` +
  `for(var di=0;di<direct.length;di++){if(typeof direct[di]==='string'&&direct[di].indexOf('http')===0&&!isAud(direct[di])){return direct[di];}}` +
  `return '';};` +
  `var detail=null;var detailScore=-1;var seen=(typeof WeakSet!=='undefined')?new WeakSet():null;var queue=[];` +
  `for(var ri=0;ri<roots.length;ri++){queue.push({o:roots[ri],d:0});}` +
  `var budget=6000;var qHead=0;` +
  `while(qHead<queue.length&&budget>0){budget--;var node=queue[qHead++];var o=node.o;` +
  `if(!o||typeof o!=='object'||node.d>14){continue;}if(seen){if(seen.has(o)){continue;}seen.add(o);}` +
  `if(!Array.isArray(o)){var aid=''+(o.aweme_id||o.awemeId||'');` +
  `var hasImgs=Array.isArray(o.images)&&o.images.length>0;` +
  `var hasVid=!!(o.video&&typeof o.video==='object'&&(o.video.play_addr||o.video.bit_rate));` +
  `if(hasImgs||hasVid){if(curId&&aid&&aid!==curId){}else{var score=0;if(curId&&aid===curId){score+=100;}if(hasImgs){score+=o.images.length;}` +
  `if(hasVid){score+=10;}if(o.desc){score+=1;}` +
  `if(score>detailScore){detailScore=score;detail=o;}}}}` +
  `for(var k in o){try{var child=o[k];if(child&&typeof child==='object'&&queue.length<12000){queue.push({o:child,d:node.d+1});}}catch(e){}}}` +
  `if(detail){if(typeof detail.aweme_type==='number'){atype=detail.aweme_type;}` +
  `if(!title&&detail.desc){title=''+detail.desc;}if(!desc&&detail.desc){desc=''+detail.desc;}` +
  `if(detail.live_photo||detail.is_live_photo||detail.live_photo_type||detail.is_live||detail.live_video_type){liveHint=1;}` +
  `if(Array.isArray(detail.images)){for(var ii=0;ii<detail.images.length;ii++){var imo=detail.images[ii];` +
  `if(!imo||typeof imo!=='object'){continue;}var iu=pickUrl(imo.url_list);` +
  `if(!iu&&typeof imo.url==='string'&&imo.url.indexOf('http')===0){iu=imo.url;}` +
  `if(!iu){iu=pickUrl(imo.display_url_list)||pickUrl(imo.download_url_list);}` +
  `if(imo.live_photo||imo.is_live_photo||imo.live_video||imo.motion_video||imo.live_photo_type||imo.is_live){liveHint=1;}` +
  `var lv=liveOf(imo);if(lv){liveHint=1;}if(!iu&&!lv){continue;}rimgs.push(iu);rlive.push(lv);}}` +
  `if(detail.music&&typeof detail.music==='object'){rmusicTitle=''+(detail.music.title||'');` +
  `if(detail.music.play_url){rmusic=pickUrl(detail.music.play_url.url_list);` +
  `if(!rmusic&&typeof detail.music.play_url.uri==='string'&&detail.music.play_url.uri.indexOf('http')===0){rmusic=detail.music.play_url.uri;}}}` +
  `if(detail.video){if(typeof detail.video.duration==='number'){rvdur=detail.video.duration;}` +
  `var bestBr=null;var bestScore=-1;` +
  `if(Array.isArray(detail.video.bit_rate)){for(var bi=0;bi<detail.video.bit_rate.length;bi++){var br=detail.video.bit_rate[bi];` +
  `if(!br||typeof br!=='object'){continue;}var sc=(br.bit_rate||0)+((br.play_addr&&br.play_addr.width||0)*(br.play_addr&&br.play_addr.height||0))/1000;` +
  `if(sc>bestScore&&playOf(br)){bestScore=sc;bestBr=br;}}}` +
  `var candV=bestBr?playOf(bestBr):playOf(detail.video);if(candV){candV=candV.replace('playwm','play');` +
  `if(!v&&atype!==68&&!(Array.isArray(detail.images)&&detail.images.length>0)){v=candV;hv=1;}else{rvideo=candV;}}}}}catch(e){}` +
  `return JSON.stringify({v:v,hv:hv,title:title,desc:desc,imgs:imgs,imgsAll:imgsAll,perf:perf,htmlLen:htmlLen,bodyHint:bodyHint,owSkip:owSkip,fps:fps,structDrop:structDrop,scriptDrop:scriptDrop,scriptIds:scriptIds,text:text,rimgs:rimgs,rlive:rlive,rvideo:rvideo,rmusic:rmusic,rmusicTitle:rmusicTitle,atype:atype,dmusic:dmusic,liveHint:liveHint,vdur:vdur,rvdur:rvdur});})()`;

/**
 * r317：唤醒播放器的一次性模拟点击脚本（只在视频页、内容已加载、连续两轮无 video
 * 元素时发一次）。有 video 就直接 play()；没有就找 class/id 带 play 的可见元素，
 * 找不到退而点最大的 img（封面），再退而点 body；事件按 pointerdown → mousedown
 * → mouseup → click 的顺序带冒泡派发，最后再调元素自身的 click()。
 */
const DOUYIN_TAP_SCRIPT: string = `(function(){try{` +
  `var vs=document.querySelectorAll('video');` +
  `if(vs.length>0){try{var pr=vs[0].play();if(pr&&pr.catch){pr.catch(function(){});}}catch(e){}return 'played';}` +
  `var target=null;var all=document.querySelectorAll('*');` +
  `for(var i=0;i<all.length;i++){var el=all[i];var tag='';` +
  `try{tag=((el.className&&el.className.toString)?el.className.toString():'')+' '+(el.id||'');}catch(e){}` +
  `if(tag.toLowerCase().indexOf('play')>=0){var r0=el.getBoundingClientRect();` +
  `if(r0.width>0&&r0.height>0){target=el;break;}}}` +
  `if(!target){var imgs=document.querySelectorAll('img');var best=0;` +
  `for(var j=0;j<imgs.length;j++){var r1=imgs[j].getBoundingClientRect();var area=r1.width*r1.height;` +
  `if(area>best){best=area;target=imgs[j];}}}` +
  `if(!target){target=document.body;}if(!target){return 'none';}` +
  `var r=target.getBoundingClientRect();var cx=r.left+r.width/2;var cy=r.top+r.height/2;` +
  `var opts={bubbles:true,cancelable:true,clientX:cx,clientY:cy,view:window};` +
  `try{target.dispatchEvent(new PointerEvent('pointerdown',opts));}catch(e){}` +
  `try{target.dispatchEvent(new MouseEvent('mousedown',opts));}catch(e){}` +
  `try{target.dispatchEvent(new MouseEvent('mouseup',opts));}catch(e){}` +
  `try{target.click();}catch(e){}` +
  `return 'tapped';}catch(e){return 'err';}})()`;

/**
 * r498：小红书页面轮询脚本——读第一个 video 的地址、og 标题 / 类型、图集
 * 候选（地址 + natural 尺寸）和页面可见文本，拼成 JSON 返回（解包口径与
 * 抖音脚本一致）。图集在脚本侧只做一条结构过滤：被「指向其他笔记的链接」
 * 包裹的 img 剔除（笔记页下半部的相关推荐封面与正片同 CDN、尺寸也像，
 * 与抖音 r325 同一个坑、同一种判据——从 location.href 抠当前笔记 id，
 * 逐 img 往上找最近的 <a> 祖先，其 href 能抠出不同笔记 id 才跳过；抠不
 * 出当前 id 时整条规则不生效）。域名 / 尺寸 / 头像等内容过滤在 ArkTS 侧
 * （ShareParser.xhsFilterImages，r500 起带路径围栏），轮询日志能同时看到原始数与保留数。
 * perf 是性能条目里第一个疑似视频文件地址（sns-video 域名，或带 .mp4
 * 且域名属小红书系 CDN），video 只给 blob 地址时的旁路。
 * r499：多读一个 poster（第一个 video 元素的封面地址）——实况笔记只剩
 * 一张保留图时，靠它与 poster 是否同源判那张图是封面还是真照片。
 * r500：视频侧改为整组枚举——vids 逐个记录全部 video 元素（地址 /
 * poster / 元素自身或父元素 data 属性里的潜伏地址，未播放的实况常把
 * 真地址放在 data 里），dormant 是其他元素 data 属性里的疑似视频地址，
 * perfs 是全部疑似视频 perf 条目（perf 仍为第一个，旧口径不变）；
 * 另探轮播信息 hasNext（有没有下一张控件）与 slideTotal（分页圆点 /
 * 分数分页读到的总张数），供 ArkTS 侧判断整组视频是否收齐、要不要
 * 脚本驱动翻页。内容过滤仍在 ArkTS 侧（xhsFilterImages 路径围栏）。
 * r501：新增内存探针段 stateVids / stateHit——把 window 上的全局状态
 * 对象（__INITIAL_STATE__ / __NUXT__ / __NEXT_DATA__ /
 * __PRELOADED_STATE__ / __APOLLO_STATE__）逐个 JSON 序列化（拼接后
 * 2MB 截断防卡顿），先把双重编码的转义序列还原，再正则扫其中的小
 * 红书系视频地址（sns-video 域名，或带 .mp4 且域名属 xhscdn /
 * xiaohongshu / rednote，与 perf 同判据，上限 40 条）；stateHit 记
 * 第一个成功序列化的对象名（去首尾下划线，没命中为空串）。整段与
 * 逐个对象都各自 try 包住：对象不存在、序列化失败（循环引用等）都
 * 静默跳过，绝不打断轮询主流程。探针动机见文件头 r501 注。
 */
const XHS_POLL_SCRIPT: string = `(function(){var v='';var hv=0;var poster='';var vids=[];` +
  `var scanDormant=function(el){if(!el||!el.attributes){return '';}for(var a=0;a<el.attributes.length;a++){var at=el.attributes[a];` +
  `if(at.name.indexOf('data-')===0){var av=at.value||'';if(av.indexOf('//')===0){av='https:'+av;}` +
  `if(av.indexOf('http')===0&&(av.indexOf('.mp4')>=0||av.indexOf('sns-video')>=0)){return av;}}}return '';};` +
  `var vs=document.querySelectorAll('video');` +
  `for(var i=0;i<vs.length;i++){hv=1;` +
  `var s='';try{s=vs[i].currentSrc||vs[i].src||'';}catch(e){}` +
  `if(!s){var ss=vs[i].querySelectorAll('source');for(var j=0;j<ss.length;j++){` +
  `try{s=ss[j].src||ss[j].getAttribute('src')||'';}catch(e){}if(s)break;}}` +
  `var p='';try{p=vs[i].poster||'';}catch(e){}` +
  `var dmn=scanDormant(vs[i]);if(!dmn){dmn=scanDormant(vs[i].parentElement);}` +
  `vids.push({s:s,p:p,d:dmn});` +
  `if(!poster&&p){poster=p;}if(!v&&s){v=s;}}` +
  `var title='';var og=document.querySelector('meta[property="og:title"]');` +
  `if(og){title=og.getAttribute('content')||'';}if(!title){title=document.title||'';}` +
  `var ogType='';var ot=document.querySelector('meta[property="og:type"]');` +
  `if(ot){ogType=ot.getAttribute('content')||'';}` +
  `var curId='';try{var cm=location.href.match(/(?:discovery\\/item|explore)\\/([0-9a-fA-F]{24})/);` +
  `if(cm){curId=cm[1].toLowerCase();}}catch(e){}` +
  `var imgs=[];var is=document.querySelectorAll('img');` +
  `for(var k=0;k<is.length;k++){var im=is[k];` +
  `if(curId){var owHit=false;var anc=im.parentElement;var lv=0;` +
  `while(anc&&lv<8){lv++;` +
  `if(anc.tagName==='A'){var hr='';try{hr=anc.href||'';}catch(e){}` +
  `if(hr){var mm=hr.match(/(?:discovery\\/item|explore)\\/([0-9a-fA-F]{24})/);` +
  `if(mm&&mm[1].toLowerCase()!==curId){owHit=true;}}` +
  `break;}` +
  `anc=anc.parentElement;}` +
  `if(owHit){continue;}}` +
  `var cand=[];` +
  `try{if(im.currentSrc){cand.push(im.currentSrc);}}catch(e){}` +
  `try{var b1=im.getAttribute('src');if(b1){cand.push(b1);}}catch(e){}` +
  `try{var b2=im.getAttribute('data-src');if(b2){cand.push(b2);}}catch(e){}` +
  `try{var b3=im.getAttribute('data-original');if(b3){cand.push(b3);}}catch(e){}` +
  `try{var sset=im.getAttribute('srcset');if(sset){var tk=sset.split(',')[0].trim().split(' ')[0];if(tk){cand.push(tk);}}}catch(e){}` +
  `var u='';for(var ci=0;ci<cand.length;ci++){var cu=cand[ci];` +
  `if(cu.indexOf('//')===0){cu='https:'+cu;}if(cu.indexOf('http')===0){u=cu;break;}}` +
  `if(!u){continue;}` +
  `var w=0;var h=0;try{w=im.naturalWidth||0;h=im.naturalHeight||0;}catch(e){}` +
  `imgs.push({u:u,w:w,h:h});}` +
  `var perf='';var perfs=[];try{var es=performance.getEntriesByType('resource');` +
  `for(var q=0;q<es.length;q++){var nm=es[q].name||'';var host='';` +
  `try{host=new URL(nm).hostname;}catch(e){}` +
  `if(host.indexOf('sns-video')>=0||(nm.indexOf('.mp4')>=0&&(host.indexOf('xhscdn')>=0||host.indexOf('xiaohongshu')>=0||host.indexOf('rednote')>=0))){perfs.push(nm);if(perfs.length>=40){break;}}}}catch(e){}` +
  `if(perfs.length>0){perf=perfs[0];}` +
  `var stateVids=[];var stateHit='';` +
  `try{var stateNames=['__INITIAL_STATE__','__NUXT__','__NEXT_DATA__','__PRELOADED_STATE__','__APOLLO_STATE__'];` +
  `var blob='';` +
  `for(var si=0;si<stateNames.length;si++){var so=null;try{so=window[stateNames[si]];}catch(e){}` +
  `if(so===undefined||so===null){continue;}` +
  `var sjs='';try{sjs=JSON.stringify(so);}catch(e){}if(!sjs){continue;}` +
  `if(stateHit===''){stateHit=stateNames[si].replace(/^_+|_+$/g,'');}` +
  `blob+=sjs;if(blob.length>=2000000){break;}}` +
  `if(blob.length>2000000){blob=blob.substring(0,2000000);}` +
  `if(blob){blob=blob.split('\\\\\\\\').join('\\\\').split('\\\\u002f').join('/').split('\\\\u002F').join('/').split('\\\\u0026').join('&');` +
  `var ure=/https?:\\/\\/[^\\s"',<>\\\\\\\)\\]}]+/g;var um=null;` +
  `while((um=ure.exec(blob))!==null){var uu=um[0];var uhost='';try{uhost=new URL(uu).hostname;}catch(e){}` +
  `if(uhost.indexOf('sns-video')>=0||(uu.indexOf('.mp4')>=0&&(uhost.indexOf('xhscdn')>=0||uhost.indexOf('xiaohongshu')>=0||uhost.indexOf('rednote')>=0))){` +
  `if(stateVids.indexOf(uu)<0){stateVids.push(uu);}if(stateVids.length>=40){break;}}}}` +
  `}catch(e){}` +
  `var dormant=[];try{var de=document.querySelectorAll('[data-src],[data-video],[data-video-src],[data-video-url],[data-url]');` +
  `for(var di=0;di<de.length&&di<300;di++){var dv=scanDormant(de[di]);if(dv&&dormant.indexOf(dv)<0){dormant.push(dv);}}}catch(e){}` +
  `var hasNext=0;var slideTotal=-1;` +
  `try{if(document.querySelector('.swiper-button-next,[class*="swiper-button-next"]')){hasNext=1;}}catch(e){}` +
  `try{var bl=document.querySelectorAll('.swiper-pagination-bullet');if(bl.length>1){slideTotal=bl.length;}}catch(e){}` +
  `if(slideTotal<0){try{var fe=document.querySelectorAll('[class*="fraction"],[class*="pagination"]');` +
  `for(var fi=0;fi<fe.length;fi++){var fm=(fe[fi].textContent||'').match(/(\\d+)\\s*\\/\\s*(\\d+)/);if(fm){slideTotal=parseInt(fm[2],10);break;}}}catch(e){}}` +
  `var htmlLen=-1;try{htmlLen=document.documentElement.outerHTML.length;}catch(e){}` +
  `var text='';try{if(document.body&&document.body.innerText){text=document.body.innerText.substring(0,200);}}catch(e){}` +
  `return JSON.stringify({v:v,hv:hv,poster:poster,title:title,ogType:ogType,imgs:imgs,perf:perf,htmlLen:htmlLen,text:text,vids:vids,dormant:dormant,perfs:perfs,hasNext:hasNext,slideTotal:slideTotal,stateVids:stateVids,stateHit:stateHit});})()`;

/**
 * r500：小红书轮播「下一张」脚本——多实况笔记里没播过的 slide 视频从没
 * 被请求过，只能把轮播真翻过去、等新 slide 的 video 地址 / perf 条目
 * 出现。先找显式下一张控件点它；没有就对媒体容器（video / 首图往上找
 * 带 swiper / carousel / slider 类名的祖先，找不到退回媒体元素本身）
 * 派发一整套从右往左的滑动事件（touch + pointer + mouse）。返回走的
 * 哪条路（btn / swipe / none / err），只用于日志定性，成不成由后续轮询
 * 有没有新视频说了算。
 */
const XHS_NEXT_SLIDE_SCRIPT: string = `(function(){try{` +
  `var vis=function(el){if(!el){return false;}var r=el.getBoundingClientRect();return r.width>0&&r.height>0;};` +
  `var sels=['.swiper-button-next','[class*="swiper-button-next"]','[aria-label*="下一张"]','[aria-label*="Next"]','[class*="btn-next"]','[class*="nextBtn"]'];` +
  `for(var i=0;i<sels.length;i++){var el=document.querySelector(sels[i]);if(vis(el)){el.click();return 'btn';}}` +
  `var media=document.querySelector('video')||document.querySelector('img');` +
  `var cont=media;var hops=0;` +
  `while(cont&&hops<6){var cn='';try{cn=(cont.className&&cont.className.toString)?cont.className.toString():'';}catch(e){}` +
  `if(cn.indexOf('swiper')>=0||cn.indexOf('carousel')>=0||cn.indexOf('slider')>=0){break;}cont=cont.parentElement;hops++;}` +
  `if(!cont){cont=media;}if(!cont){return 'none';}` +
  `var r=cont.getBoundingClientRect();var y=r.top+r.height/2;var x0=r.left+r.width*0.75;var x1=r.left+r.width*0.25;` +
  `var mk=function(x){return {bubbles:true,cancelable:true,clientX:x,clientY:y,view:window};};` +
  `try{var t1=new Touch({identifier:1,target:cont,clientX:x0,clientY:y});` +
  `cont.dispatchEvent(new TouchEvent('touchstart',{bubbles:true,cancelable:true,touches:[t1],changedTouches:[t1]}));` +
  `var t2=new Touch({identifier:1,target:cont,clientX:x1,clientY:y});` +
  `cont.dispatchEvent(new TouchEvent('touchmove',{bubbles:true,cancelable:true,touches:[t2],changedTouches:[t2]}));` +
  `cont.dispatchEvent(new TouchEvent('touchend',{bubbles:true,cancelable:true,touches:[],changedTouches:[t2]}));}catch(e){}` +
  `try{cont.dispatchEvent(new PointerEvent('pointerdown',mk(x0)));` +
  `cont.dispatchEvent(new PointerEvent('pointermove',mk(x1)));` +
  `cont.dispatchEvent(new PointerEvent('pointerup',mk(x1)));}catch(e){}` +
  `try{cont.dispatchEvent(new MouseEvent('mousedown',mk(x0)));` +
  `cont.dispatchEvent(new MouseEvent('mousemove',mk(x1)));` +
  `cont.dispatchEvent(new MouseEvent('mouseup',mk(x1)));}catch(e){}` +
  `return 'swipe';}catch(e){return 'err';}})()`;

/**
 * r506：推特 Web 轨轮询脚本——每轮把当前 DOM 快照拼成 JSON 返回
 * （与小红书轮询脚本同口径：异常一律吞掉返回空串，JS 侧不许抛）。
 * 收集范围优先圈在第一个 <article> 里（X 的时间线 DOM 中主推文一般
 * 是第一个 article，回复推文排在后面），圈不到时退回整个 document。
 * 读回字段：
 *  - v/hv/vids：video 元素的 currentSrc/src（或 source 子元素）+ poster，
 *    X 网页播放器多走 blob 地址，元素给不出直链时靠下面两路旁路
 *  - perf/perfs：性能条目里 video.twimg.com 的地址（.mp4/.m3u8，至多 40 条）
 *  - svids：页面全部 <script> 文本（封顶约 300 万字、转义斜杠还原成正
 *    斜杠）里扫到的 video.twimg.com 视频地址——推文数据以 JSON 内嵌
 *    在页面里，全部 MP4 变体都在其中，这是 Web 轨拿直链的主通道
 *  - imgs：圈内 img 里 pbs.twimg.com 且路径带 /media/ 的（头像是
 *    /profile_images/、表情是 /emoji/，不在此列）+ natural 尺寸
 *  - title/desc：document.title 与 og:description（推文正文）
 *  - reveal/gate/btn：敏感内容拦截层在场（正文含 sensitive 标记）且
 *    探到「Show / View / 显示 / 查看」类钮时 reveal=1、btn 是探到的
 *    钮文案，ArkTS 侧据此发点击脚本；gate='login' 是登录墙。r507：
 *    探钮放宽为两段（button 类精确匹配 → div / span 叶子兜底），
 *    r506 只认 button 类、中文页的查看钮探不到（真机定性）
 *  - auth：页面登录态探针——账号切换钮 / 底部栏个人页链接在场记
 *    'in'，/login 链接在场记 'out'，都判不出记 ''（r507 新增）
 *  - htmlLen/text：渲染没渲染出来的定性 + 页面自渲染错误文案识别
 */
const TW_POLL_SCRIPT: string = `(function(){
var scope=document;var scoped=0;
try{var art=document.querySelector('article');if(art){scope=art;scoped=1;}}catch(e){}
var v='';var hv=0;var vids=[];
var vs=scope.querySelectorAll('video');
for(var i=0;i<vs.length;i++){hv=1;var s='';try{s=vs[i].currentSrc||vs[i].src||'';}catch(e){}
if(!s){var ss=vs[i].querySelectorAll('source');for(var j=0;j<ss.length;j++){try{s=ss[j].src||ss[j].getAttribute('src')||'';}catch(e){}if(s)break;}}
var p='';try{p=vs[i].poster||'';}catch(e){}
vids.push({s:s,p:p});if(!v&&s){v=s;}}
var title='';try{title=document.title||'';}catch(e){}
var desc='';var dm=document.querySelector('meta[property="og:description"]');if(dm){desc=dm.getAttribute('content')||'';}
if(!desc){var dm2=document.querySelector('meta[name="description"]');if(dm2){desc=dm2.getAttribute('content')||'';}}
var imgs=[];var is=scope.querySelectorAll('img');
for(var k=0;k<is.length;k++){var im=is[k];var cand=[];
try{if(im.currentSrc){cand.push(im.currentSrc);}}catch(e){}
try{var b1=im.getAttribute('src');if(b1){cand.push(b1);}}catch(e){}
try{var b2=im.getAttribute('data-src');if(b2){cand.push(b2);}}catch(e){}
try{var sset=im.getAttribute('srcset');if(sset){var tk=sset.split(',')[0].trim().split(' ')[0];if(tk){cand.push(tk);}}}catch(e){}
var u='';for(var ci=0;ci<cand.length;ci++){var cu=cand[ci];if(cu.indexOf('//')===0){cu='https:'+cu;}if(cu.indexOf('http')===0){u=cu;break;}}
if(!u){continue;}
var low=u.toLowerCase();if(low.indexOf('pbs.twimg.com')<0){continue;}
var upath=u.split('?')[0];if(upath.indexOf('/media/')<0){continue;}
var w=0;var h=0;try{w=im.naturalWidth||0;h=im.naturalHeight||0;}catch(e){}
imgs.push({u:u,w:w,h:h});}
var perf='';var perfs=[];try{var es=performance.getEntriesByType('resource');
for(var q=0;q<es.length;q++){var nm=es[q].name||'';var host='';try{host=new URL(nm).hostname;}catch(e){}
if(host.indexOf('video.twimg.com')>=0&&(nm.indexOf('.mp4')>=0||nm.indexOf('.m3u8')>=0)){perfs.push(nm);if(perfs.length>=40){break;}}}}catch(e){}
if(perfs.length>0){perf=perfs[0];}
var svids=[];var simgs=[];var vhint=0;try{var stext='';var scs=document.querySelectorAll('script');
for(var si2=0;si2<scs.length;si2++){var st=scs[si2].textContent||'';if(st){stext+=st+'\\n';if(stext.length>=3000000){break;}}}
if(stext.length>3000000){stext=stext.substring(0,3000000);}
if(stext){stext=stext.split('\\\\/').join('/');
var ure=/https:\\/\\/video\\.twimg\\.com\\/[^\s"',<>\\\\\\)\\]}]+/g;var um=null;
while((um=ure.exec(stext))!==null){var uu=um[0];if(uu.indexOf('.mp4')>=0||uu.indexOf('.m3u8')>=0){if(svids.indexOf(uu)<0){svids.push(uu);}if(svids.length>=40){break;}}}}
var ire=/https:\\/\\/pbs\\.twimg\\.com\\/media\\/[^\s"',<>\\\\\\)\\]}]+/g;var im2=null;
while((im2=ire.exec(stext))!==null){if(simgs.indexOf(im2[0])<0){simgs.push(im2[0]);}if(simgs.length>=20){break;}}
var vmarks=['video_info','animated_gif','"type":"video"','"type": "video"','ext_tw_video'];
for(var vi=0;vi<vmarks.length;vi++){var vp=0;while(true){vp=stext.indexOf(vmarks[vi],vp);if(vp<0){break;}vhint++;vp+=vmarks[vi].length;if(vhint>=20){break;}}}
}catch(e){}
var gate='';var reveal=0;var revealBtn='';
var labels=['Show','View','显示','查看','Show content','View content','显示内容','查看内容','View media','显示媒体','查看媒体','View post','Show post','查看帖子','显示帖子'];
function findRevealBtn(){
var pass1=document.querySelectorAll('button,[role="button"],a');
for(var i=0;i<pass1.length;i++){var t1=(pass1[i].textContent||'').trim();if(labels.indexOf(t1)>=0){return t1;}}
var pass2=document.querySelectorAll('div,span');
for(var j=0;j<pass2.length;j++){var el=pass2[j];
if(el.children&&el.children.length>1){continue;}
var t2=(el.textContent||'').trim();if(t2.length===0||t2.length>10){continue;}
if(labels.indexOf(t2)>=0){return t2;}}
return '';}
try{var btext='';if(document.body&&document.body.innerText){btext=document.body.innerText;}
var blow=btext.toLowerCase();
var sens=blow.indexOf('sensitive content')>=0||btext.indexOf('敏感')>=0||blow.indexOf('may contain sensitive')>=0||blow.indexOf('age-restricted')>=0||blow.indexOf('adult content')>=0||btext.indexOf('年龄限制')>=0||btext.indexOf('成人内容')>=0;
if(sens){gate='sensitive';revealBtn=findRevealBtn();if(revealBtn){reveal=1;}}
if(location.href.indexOf('/login')>=0||location.href.indexOf('/i/flow/login')>=0){gate='login';}
else if(gate===''&&!document.querySelector('article')&&blow.indexOf('log in')>=0&&blow.indexOf('sign up')>=0){gate='login';}
}catch(e){}
var auth='';
try{
if(document.querySelector('[data-testid="SideNav_AccountSwitcher_Button"]')||document.querySelector('a[data-testid="AppTabBar_Profile_Link"]')){auth='in';}
else if(document.querySelector('a[href="/login"],a[href="/i/flow/login"],a[href^="/i/flow/login"]')){auth='out';}
}catch(e){}
var htmlLen=-1;try{htmlLen=document.documentElement.outerHTML.length;}catch(e){}
var text='';try{if(document.body&&document.body.innerText){text=document.body.innerText.substring(0,200);}}catch(e){}
return JSON.stringify({v:v,hv:hv,vids:vids,title:title,desc:desc,imgs:imgs,perf:perf,perfs:perfs,svids:svids,simgs:simgs,vhint:vhint,reveal:reveal,btn:revealBtn,gate:gate,auth:auth,scoped:scoped,htmlLen:htmlLen,text:text});
})()`;

/**
 * r506：点掉 X 敏感内容拦截层的确认钮（事件派发口径与抖音点按脚本
 * 同款：pointerdown → mousedown → mouseup → click + 原生 click）。
 * r507：候选收集与轮询探针同口径放宽——先 button / [role=button] /
 * a，再 div / span 叶子（子元素 ≤1、文本与标签精确相等）；优先点
 * 「祖先链文本里带 sensitive / 敏感 / 年龄限制字样」的那一个（页面
 * 上别处也可能有同名钮）；命中的是叶子元素时经 closest 归到最近的
 * 可点祖先再派发（只派发一次，防双击把展开又收回去），没有可点祖
 * 先就派发到叶子本身。没点到返回 'none'，点了返回 'clicked:<文案>'。
 */
const TW_REVEAL_SCRIPT: string = `(function(){
var labels=['Show','View','显示','查看','Show content','View content','显示内容','查看内容','View media','显示媒体','查看媒体','View post','Show post','查看帖子','显示帖子'];
function fire(el){try{var r=el.getBoundingClientRect();var x=r.left+r.width/2;var y=r.top+r.height/2;
var opts={bubbles:true,cancelable:true,clientX:x,clientY:y};
try{el.dispatchEvent(new PointerEvent('pointerdown',opts));}catch(e){}
try{el.dispatchEvent(new MouseEvent('mousedown',opts));}catch(e){}
try{el.dispatchEvent(new MouseEvent('mouseup',opts));}catch(e){}
try{el.dispatchEvent(new MouseEvent('click',opts));}catch(e){}
try{el.click();}catch(e){}
return true;}catch(e){return false;}}
function nearSensitive(el){var anc=el;var near='';
for(var d=0;d<6&&anc;d++){near+=(anc.textContent||'')+' ';anc=anc.parentElement;}
return near.indexOf('sensitive')>=0||near.indexOf('Sensitive')>=0||near.indexOf('敏感')>=0||near.indexOf('年龄限制')>=0;}
function collect(){
var out=[];
var pass1=document.querySelectorAll('button,[role="button"],a');
for(var i=0;i<pass1.length;i++){var t1=(pass1[i].textContent||'').trim();if(labels.indexOf(t1)>=0){out.push({el:pass1[i],t:t1});}}
var pass2=document.querySelectorAll('div,span');
for(var j=0;j<pass2.length;j++){var el=pass2[j];
if(el.children&&el.children.length>1){continue;}
var t2=(el.textContent||'').trim();if(t2.length===0||t2.length>10){continue;}
if(labels.indexOf(t2)>=0){out.push({el:el,t:t2});}}
return out;}
var cands=collect();var pick=null;
for(var k=0;k<cands.length;k++){if(nearSensitive(cands[k].el)){pick=cands[k];break;}}
if(!pick&&cands.length>0){pick=cands[0];}
if(!pick){return 'none';}
var target=pick.el;
try{var anc2=pick.el.closest('button,[role="button"],a');if(anc2){target=anc2;}}catch(e){}
return fire(target)?('clicked:'+pick.t):'none';
})()`;

/**
 * r506：X 页面自渲染的错误文案（删帖 / 上锁 / 冻结 / 不存在等在网页端
 * 的说法，中英各备一份）——命中且连着两轮没提取到媒体时按页错收尾，
 * 定性日志与最终文案都用 TW_WEB_FAIL_MESSAGE（原因口径与任务一致：
 * 已删 / 上锁 / 需登录）。
 */
const TW_ERROR_MARKERS: string[] = [
  'This Post was deleted',
  'This post was deleted',
  'This Post is from a protected account',
  'This account is private',
  'page doesn’t exist',
  "page doesn't exist",
  'Account suspended',
  '推文已被删除',
  '此账号已被冻结',
  '该账号已被冻结'
];

/** r506：页面可见文本里命中的第一条 X 错误文案（没命中返回空串） */
function spTwErrorMarker(pageText: string): string {
  for (const marker of TW_ERROR_MARKERS) {
    if (pageText.indexOf(marker) >= 0) {
      return marker;
    }
  }
  return '';
}

/** r506：从推文页地址里抠推文 id（/status/ 后的连续数字，抠不到返回空串）——日志定性用 */
function spTwTweetId(url: string): string {
  const idx: number = url.indexOf('/status/');
  if (idx < 0) {
    return '';
  }
  let out: string = '';
  for (let i: number = idx + 8; i < url.length; i++) {
    const ch: string = url.charAt(i);
    if (ch >= '0' && ch <= '9') {
      out += ch;
    } else {
      break;
    }
  }
  return out.length >= 6 ? out : '';
}

/** r314 诊断日志：长字符串截断，保证单行日志紧凑 */
function spTrunc(s: string, n: number): string {
  return s.length > n ? `${s.substring(0, n)}...` : s;
}

/** r318：两个地址数组是否逐项相同（DOM 全量图集的稳定性判定用） */
function spSameUrls(a: string[], b: string[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i: number = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

/** r314 诊断日志：从最终分享地址里抠作品 id（抠不到给 '-'），只用于日志 */
function spDouyinId(url: string): string {
  const markers: string[] = ['/share/slides/', '/slides/', '/video/', '/note/'];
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
  return '-';
}

/** r496：从地址里抠 host（render hit 日志用；抠不到给 '-'） */
function spHostOf(url: string): string {
  const schemeEnd: number = url.indexOf('://');
  if (schemeEnd < 0) {
    return '-';
  }
  const rest: string = url.substring(schemeEnd + 3);
  const slash: number = rest.indexOf('/');
  const host: string = slash >= 0 ? rest.substring(0, slash) : rest;
  return host.length > 0 ? host : '-';
}

/**
 * r496：抖音分享页自渲染错误文本的标记清单——新版页面的签名接口在 Web 里
 * 失败时，页面把错误字样直接渲染进正文（如英文 Internal error），旧流程
 * 认不出、只会干等超时。命中任一即返回该标记，都不命中返回空串。清单从严：
 * 都是成句的错误文案，不收单字词，配合调用方的「无任何媒体 + 连续两轮」
 * 双守卫，避免把正常作品的标题 / 描述误认成页错。
 */
const DOUYIN_ERROR_MARKERS: string[] = [
  'Internal error', '视频不存在', '作品不存在', '内容不存在', '页面不存在',
  '该视频已被删除', '视频已被删除', '抱歉出错了', '请尝试在抖音内观看'
];

function spDouyinErrorMarker(text: string): string {
  if (text.length === 0) {
    return '';
  }
  for (const m of DOUYIN_ERROR_MARKERS) {
    if (text.indexOf(m) >= 0) {
      return m;
    }
  }
  return '';
}

/**
 * r498：小红书笔记页自渲染错误文本的标记清单——笔记被删 / 下线时落点页
 * 会把提示直接渲染进正文。清单从严（成句文案），配合调用方的「无任何
 * 媒体 + 连续两轮」双守卫，避免把正常笔记正文误认成页错。
 */
const XHS_ERROR_MARKERS: string[] = [
  '笔记不存在', '该笔记已被删除', '笔记已被删除', '内容不存在', '页面不存在',
  '你访问的页面不见了', '访问的页面不存在', '内容已下线'
];

function spXhsErrorMarker(text: string): string {
  if (text.length === 0) {
    return '';
  }
  for (const m of XHS_ERROR_MARKERS) {
    if (text.indexOf(m) >= 0) {
      return m;
    }
  }
  return '';
}

/** r498：从小红书落点地址里抠笔记 id（/discovery/item/ 或 /explore/ 后的 24 位十六进制），抠不到给 '-'，只用于日志 */
function spXhsNoteId(url: string): string {
  const markers: string[] = ['/discovery/item/', '/explore/'];
  for (const m of markers) {
    const idx: number = url.indexOf(m);
    if (idx < 0) {
      continue;
    }
    let id: string = '';
    for (let i: number = idx + m.length; i < url.length && id.length < 24; i++) {
      const ch: string = url.charAt(i);
      const ok: boolean = (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') ||
        (ch >= 'A' && ch <= 'F');
      if (!ok) {
        break;
      }
      id += ch;
    }
    if (id.length >= 20) {
      return id;
    }
  }
  return '-';
}

/** r325：从轮询脚本返回的 JSON 里抠其他作品跳过数（脚本自有字段 owSkip，抠不到给 0） */
function spOwSkip(payload: string): number {
  const marker: string = '"owSkip":';
  const idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return 0;
  }
  let digits: string = '';
  for (let i: number = idx + marker.length; i < payload.length; i++) {
    const ch: string = payload.charAt(i);
    if (ch >= '0' && ch <= '9') {
      digits += ch;
    } else {
      break;
    }
  }
  return digits.length > 0 ? parseInt(digits, 10) : 0;
}

/**
 * r326 诊断：从轮询脚本返回的 JSON 里抠结构指纹数组（脚本自有字段 fps，抠不到给空数组）。
 * 指纹字符集是脚本侧消毒过的（标签 / 类名只剩 [a-z0-9-] 与 / . , | x -），不会含引号
 * 与反斜杠，这里仍按带转义的 JSON 字符串逐个扫，扫坏就停、已抠出的照用。
 */
function spFps(payload: string): string[] {
  const out: string[] = [];
  const marker: string = '"fps":[';
  let idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return out;
  }
  idx += marker.length;
  while (idx < payload.length) {
    const ch: string = payload.charAt(idx);
    if (ch === ']') {
      break;
    }
    if (ch === '"') {
      let s: string = '';
      idx++;
      while (idx < payload.length) {
        const c: string = payload.charAt(idx);
        if (c === '\\' && idx + 1 < payload.length) {
          s += payload.charAt(idx + 1);
          idx += 2;
          continue;
        }
        if (c === '"') {
          idx++;
          break;
        }
        s += c;
        idx++;
      }
      out.push(s);
    } else {
      idx++;
    }
  }
  return out;
}

/**
 * r332：数一组结构指纹里已真加载（natural 宽高都 > 0）的赢家个数。
 * 指纹格式（r326）：祖先链|r<top>,<left>,<w>,<h>|n<natW>x<natH>，natural 段以
 * '|n' 起头；抠不出 natural 段的条目按未加载计（宁可多等一轮，15 秒阀门兜底）。
 * 数据与 domfp 同源（轮询脚本读的同一批 natural 尺寸），不另开抓取。
 */
function spLoadedCount(fps: string[]): number {
  let n: number = 0;
  for (const fp of fps) {
    const idx: number = fp.lastIndexOf('|n');
    if (idx < 0) {
      continue;
    }
    let i: number = idx + 2;
    let w: string = '';
    while (i < fp.length && fp.charAt(i) >= '0' && fp.charAt(i) <= '9') {
      w += fp.charAt(i);
      i++;
    }
    if (i >= fp.length || fp.charAt(i) !== 'x') {
      continue;
    }
    i++;
    let h: string = '';
    while (i < fp.length && fp.charAt(i) >= '0' && fp.charAt(i) <= '9') {
      h += fp.charAt(i);
      i++;
    }
    if (w.length > 0 && h.length > 0 && parseInt(w, 10) > 0 && parseInt(h, 10) > 0) {
      n++;
    }
  }
  return n;
}

/** r327：从轮询脚本返回的 JSON 里抠结构过滤丢弃数（脚本自有字段 structDrop，抠不到给 0） */
function spStructDrop(payload: string): number {
  const marker: string = '"structDrop":';
  const idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return 0;
  }
  let digits: string = '';
  for (let i: number = idx + marker.length; i < payload.length; i++) {
    const ch: string = payload.charAt(i);
    if (ch >= '0' && ch <= '9') {
      digits += ch;
    } else {
      break;
    }
  }
  return digits.length > 0 ? parseInt(digits, 10) : 0;
}

/** r328：从轮询脚本返回的 JSON 里抠脚本数据过滤丢弃数（脚本自有字段 scriptDrop，抠不到给 0） */
function spScriptDrop(payload: string): number {
  const marker: string = '"scriptDrop":';
  const idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return 0;
  }
  let digits: string = '';
  for (let i: number = idx + marker.length; i < payload.length; i++) {
    const ch: string = payload.charAt(i);
    if (ch >= '0' && ch <= '9') {
      digits += ch;
    } else {
      break;
    }
  }
  return digits.length > 0 ? parseInt(digits, 10) : 0;
}

/** r328：从轮询脚本返回的 JSON 里抠脚本图片 id 集合大小（脚本自有字段 scriptIds，抠不到给 0） */
function spScriptIds(payload: string): number {
  const marker: string = '"scriptIds":';
  const idx: number = payload.indexOf(marker);
  if (idx < 0) {
    return 0;
  }
  let digits: string = '';
  for (let i: number = idx + marker.length; i < payload.length; i++) {
    const ch: string = payload.charAt(i);
    if (ch >= '0' && ch <= '9') {
      digits += ch;
    } else {
      break;
    }
  }
  return digits.length > 0 ? parseInt(digits, 10) : 0;
}

/** r314 诊断日志：正文提示压成一行（换行换空格，免得日志断行） */
function spOneLine(s: string): string {
  return s.split('\n').join(' ').split('\r').join(' ');
}

/**
 * 从分享页最终地址里抠作品 id（/share/slides|note|video/<id>，≥6 位数字），
 * 抠不到给空串。r336 为 SDK 探针引入，r338 探针撤除后留给 cleanapi 换图用。
 */
function spSharePageId(url: string): string {
  const markers: string[] = ['/share/slides/', '/share/note/', '/share/video/', '/slides/', '/note/', '/video/'];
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

/** JSON 值 → 对象（与 ShareParser 的 recOf 同口径，ShareParser 的是其文件私有、本文件自带一份） */
function spRecOf(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

/** JSON 值 → 数组（同 ShareParser 的 arrOf 口径） */
function spArrOf(v: Object | undefined): Object[] | null {
  if (!Array.isArray(v)) {
    return null;
  }
  return v as Object[];
}

/** r340：字幕行文案：展示名 · 语言代码（自动生成的后缀「自动」） */
function spCaptionLabel(t: ShareCaptionTrack): string {
  let s: string = `${t.displayName} · ${t.languageCode}`;
  if (t.isAsr) {
    s += ' · 自动';
  }
  return s;
}

function spPad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

function spPad3(n: number): string {
  return n < 10 ? `00${n}` : (n < 100 ? `0${n}` : `${n}`);
}

/** r340：毫秒 → SRT 时间戳 HH:MM:SS,mmm */
function spSrtTimestamp(ms: number): string {
  let t: number = ms < 0 ? 0 : Math.floor(ms);
  const mmm: number = t % 1000;
  t = Math.floor(t / 1000);
  const ss: number = t % 60;
  t = Math.floor(t / 60);
  const mm: number = t % 60;
  const hh: number = Math.floor(t / 60);
  return `${spPad2(hh)}:${spPad2(mm)}:${spPad2(ss)},${spPad3(mmm)}`;
}

/**
 * r340：YouTube 字幕 json3 → SRT（纯函数）。events 逐条取 tStartMs /
 * dDurationMs（缺失默认 2000）与 segs[].utf8 拼接文本；无 segs 或文本为空的
 * 条目跳过（json3 头部常有只有窗口定义的空事件）。返回空串 = 没有可用条目。
 * 本地已用真轨道实测（TED iG9CE55wbtY 英文字幕 json3）：427 条、时间戳单调不减。
 */
function spJson3ToSrt(jsonText: string): string {
  const root: Record<string, Object> | null = spRecOf(JSON.parse(jsonText) as Object);
  if (!root) {
    return '';
  }
  const events: Object[] | null = spArrOf(root['events']);
  if (!events) {
    return '';
  }
  let out: string = '';
  let idx: number = 0;
  for (const node of events) {
    const ev: Record<string, Object> | null = spRecOf(node);
    if (!ev) {
      continue;
    }
    const segs: Object[] | null = spArrOf(ev['segs']);
    if (!segs) {
      continue;
    }
    let text: string = '';
    for (const sn of segs) {
      const seg: Record<string, Object> | null = spRecOf(sn);
      if (seg && typeof seg['utf8'] === 'string') {
        text += seg['utf8'] as string;
      }
    }
    text = text.trim();
    if (text.length === 0) {
      continue;
    }
    const start: number = typeof ev['tStartMs'] === 'number' ? ev['tStartMs'] as number : 0;
    const dur: number = typeof ev['dDurationMs'] === 'number' ? ev['dDurationMs'] as number : 2000;
    idx++;
    out += `${idx}\n${spSrtTimestamp(start)} --> ${spSrtTimestamp(start + dur)}\n${text}\n\n`;
  }
  return out;
}

/**
 * r338：从抖音图片地址里抠对象 id——路径里 tos-cn-i-<仓库段> 之后一段，
 * 到 ~ / . / / / ? / # 为止（赢家水印地址与 detail 干净地址同口径）。
 * 抠不到给空串（调用方走序位兜底）。
 */
function spCleanObjectId(url: string): string {
  const marker: string = 'tos-cn-i-';
  const mi: number = url.indexOf(marker);
  if (mi < 0) {
    return '';
  }
  const slash: number = url.indexOf('/', mi + marker.length);
  if (slash < 0) {
    return '';
  }
  let id: string = '';
  for (let i: number = slash + 1; i < url.length; i++) {
    const ch: string = url.charAt(i);
    if (ch === '~' || ch === '.' || ch === '/' || ch === '?' || ch === '#') {
      break;
    }
    id += ch;
  }
  return id;
}

/**
 * 593修复(1690/3100)：实况标志真值判定——false/0/null/'false'/空串不算实况，
 * 非空对象/非零数/true/非空字符串才算（字段存在≠实况）。
 */
function spLiveFieldTruthy(value: Object | undefined): boolean {
  if (value === undefined || value === null) {
    return false;
  }
  if (typeof value === 'boolean') {
    return value as boolean;
  }
  if (typeof value === 'number') {
    return Number.isFinite(value as number) && (value as number) !== 0;
  }
  if (typeof value === 'string') {
    const text: string = (value as string).trim().toLowerCase();
    return text.length > 0 && text !== 'false' && text !== '0' && text !== 'null';
  }
  if (Array.isArray(value)) {
    return (value as Object[]).length > 0;
  }
  return Object.keys(value as Record<string, Object>).length > 0;
}

/** 抖音候选文件主名（去扩展名与 _序号，标题兜底） */
function spDouyinCandidateStem(candidates: ShareCandidate[], title: string): string {
  for (const c of candidates) {
    if (c.fileName.length > 0) {
      const stem: string = c.fileName.replace(/(?:_[0-9]+)?\.[^.]+$/, '');
      if (stem.length > 0) {
        return stem;
      }
    }
  }
  return title;
}

/** r398/r641/r955：从 video / bit_rate 记录里取播放地址。r955 与服务器
 * dyPlayUrl 同口径：全量收集后优先 CDN 直链，站内跳转地址
 * （douyin.com/aweme/v1/play…）只作兜底——旧版按序取首条，某些作品
 * 首条就是跳转地址，下载下来是网页/空文件。 */
function spLivePlayUrl(rec: Record<string, Object>): string {
  const urls: string[] = [];
  const collect = (raw: Object | undefined): void => {
    if (typeof raw === 'string' && (raw as string).startsWith('http')) {
      const clean: string = ShareParser.sanitizeDouyinPlayUrl(raw as string);
      if (clean.length > 0) {
        urls.push(clean);
      }
    }
  };
  const keys: string[] = ['play_addr', 'play_addr_h264', 'play_addr_bytevc1', 'download_addr'];
  for (const key of keys) {
    const pa: Record<string, Object> | null = spRecOf(rec[key]);
    if (pa === null) {
      continue;
    }
    const list: Object[] | null = spArrOf(pa['url_list']);
    if (list !== null) {
      for (const entry of list) {
        collect(entry);
      }
    }
    collect(pa['uri']);
  }
  const directList: Object[] | null = spArrOf(rec['url_list']);
  if (directList !== null) {
    for (const entry of directList) {
      collect(entry);
    }
  }
  for (const u of urls) {
    if (!ShareParser.isDouyinJumpUrl(u)) {
      return u;
    }
  }
  return urls.length > 0 ? urls[0] : '';
}

/** r641：单张 detail 图的实况动图地址——video/live_photo/live_video/motion 等容器逐个探 */
function spLiveFromImage(img: Record<string, Object>): string {
  const boxes: string[] = ['video', 'live_photo', 'live_video', 'motion_video', 'dynamic_video',
    'live_photo_info', 'livePhoto', 'motion', 'dynamic', 'live'];
  for (const key of boxes) {
    const raw: Object | undefined = img[key];
    if (!spLiveFieldTruthy(raw)) {
      continue;
    }
    if (typeof raw === 'string' && (raw as string).startsWith('http')) {
      const clean: string = ShareParser.sanitizeDouyinPlayUrl(raw as string);
      if (clean.length > 0) {
        return clean;
      }
      continue;
    }
    const box: Record<string, Object> | null = spRecOf(raw);
    if (box === null) {
      continue;
    }
    let live: string = spLivePlayUrl(box);
    if (live.length > 0) {
      return live;
    }
    const brs: Object[] | null = spArrOf(box['bit_rate']);
    if (brs !== null) {
      for (const brObj of brs) {
        const br: Record<string, Object> | null = spRecOf(brObj);
        if (br !== null) {
          live = spLivePlayUrl(br);
          if (live.length > 0) {
            return live;
          }
        }
      }
    }
    const nested: Record<string, Object> | null = spRecOf(box['video']);
    if (nested !== null) {
      live = spLivePlayUrl(nested);
      if (live.length > 0) {
        return live;
      }
    }
  }
  const directKeys: string[] = ['live_url', 'video_url', 'motion_url', 'live_photo_url',
    'live_video_url', 'dynamic_url'];
  for (const key of directKeys) {
    const raw: Object | undefined = img[key];
    if (typeof raw === 'string' && (raw as string).startsWith('http')) {
      const clean: string = ShareParser.sanitizeDouyinPlayUrl(raw as string);
      if (clean.length > 0) {
        return clean;
      }
    }
  }
  return '';
}

/**
 * r638：从 aweme/detail 的 JSON 里抠视频作品的播放地址（墙页兜底用）。
 * 视频作品的详情在 aweme_detail.video：先取 video.play_addr.url_list 首条 http，
 * 取不到再退 bit_rate[0].play_addr（与页面 perf 探针 / 实况视频同口径）。
 * 图文作品没有 video 节点，返回空串，由调用方退回图片逻辑。
 */
function spDetailVideoUrl(root: Object | null): string {
  if (root === null) {
    return '';
  }
  const rec: Record<string, Object> | null = spRecOf(root);
  if (rec === null) {
    return '';
  }
  const sc: Object | undefined = rec['status_code'];
  if (typeof sc !== 'number' || (sc as number) !== 0) {
    return '';
  }
  const detail: Record<string, Object> | null = spRecOf(rec['aweme_detail']);
  if (detail === null) {
    return '';
  }
  // r622/r623：背景音乐地址常挂在 video 节点，靠 spLivePlayUrl 的音频/畸形
  // 净化拒绝；非音频真视频即使与 images 并存（slides 实况合集）也保留，
  // 由调用方与图集同时交付，不再整段丢弃。
  const video: Record<string, Object> | null = spRecOf(detail['video']);
  if (video === null) {
    return '';
  }
  let url: string = spLivePlayUrl(video);
  if (url.length === 0) {
    const brs: Object[] | null = spArrOf(video['bit_rate']);
    if (brs !== null && brs.length > 0) {
      const br0: Record<string, Object> | null = spRecOf(brs[0]);
      if (br0 !== null) {
        url = spLivePlayUrl(br0);
      }
    }
  }
  return ShareParser.sanitizeDouyinPlayUrl(url);
}

function spDetailVideoDurMs(detail: Record<string, Object> | null): number {
  const v: Record<string, Object> | null = detail !== null ? spRecOf(detail['video']) : null;
  const d: Object | undefined = v !== null ? v['duration'] : undefined;
  return typeof d === 'number' ? d as number : -1;
}

/** r338：cleanapi 换图结果（urls 是换好的全量地址，sub 是实际换掉的张数） */
class CleanApiOutcome {
  urls: string[] = [];
  sub: number = 0;
  /** r398：与 winners 平行的实况视频地址（命中的 detail 图是实况照片才非空，其余恒空串） */
  liveUrls: string[] = [];
  /** r399：detail 图数多于 DOM 赢家时按 detail 顺序构建的全量图地址（url_list 首条），否则为空 */
  fullUrls: string[] = [];
  /** r399：与 fullUrls 平行的实况视频地址 */
  fullLiveUrls: string[] = [];
  /** detail JSON 的 status_code，读不到为 -1 */
  code: number = -1;
  /** detail images 张数（status_code=0 且 images 是数组时才记），否则 -1 */
  imgs: number = -1;
  /** 成功口径：status_code=0 且 images 非空（HTTP 200 由调用方另判） */
  ok: boolean = false;
}

/**
 * r338：把 detail JSON 的干净地址换给 DOM 赢家（纯逻辑，不发请求）。
 * 成功口径不满足时 urls 原样、sub=0。匹配先按对象 id（detail 图的 url_list
 * 任一条含该 id 即认），对不上再按同序位兜底；候选须是 http 地址且不带
 * dy-water 才换。外部已用真 detail.json 夹具验证过（含乱序与负例）。
 */
function spCleanApiApply(winners: string[], root: Object | null): CleanApiOutcome {
  const out: CleanApiOutcome = new CleanApiOutcome();
  out.urls = winners.slice();
  out.liveUrls = [];
  for (let i: number = 0; i < winners.length; i++) {
    out.liveUrls.push('');
  }
  if (root === null) {
    return out;
  }
  const rec: Record<string, Object> | null = spRecOf(root);
  if (rec === null) {
    return out;
  }
  const sc: Object | undefined = rec['status_code'];
  if (typeof sc === 'number') {
    out.code = sc as number;
  }
  if (out.code !== 0) {
    return out;
  }
  const detail: Record<string, Object> | null = spRecOf(rec['aweme_detail']);
  if (detail === null) {
    return out;
  }
  const images: Object[] | null = spArrOf(detail['images']);
  if (images === null) {
    return out;
  }
  out.imgs = images.length;
  if (images.length === 0) {
    return out;
  }
  out.ok = true;
  const candFirst: string[] = [];
  const candIds: string[][] = [];
  const candLive: string[] = [];
  for (const imgObj of images) {
    const img: Record<string, Object> | null = spRecOf(imgObj);
    const list: Object[] | null = img !== null ? spArrOf(img['url_list']) : null;
    let first: string = '';
    const ids: string[] = [];
    if (list !== null) {
      for (const entry of list) {
        if (typeof entry === 'string') {
          const u: string = entry as string;
          if (first.length === 0) {
            first = u;
          }
          const oid: string = spCleanObjectId(u);
          if (oid.length > 0) {
            ids.push(oid);
          }
        }
      }
    }
    candFirst.push(first);
    candIds.push(ids);
    // r398/r641：实况动图地址——video/live_photo 等容器逐个探（spLiveFromImage）
    candLive.push(img !== null ? spLiveFromImage(img) : '');
  }
  // r641：单图实况补全——images[].video/live_photo 都没抠到、但 detail.video
  // 是短时长（≤10s）且与背景音乐不同源时，它就是这张实况的动图流，平行挂到
  // 唯一图片上展开交付，不再被 pureNote 口径当 BGM 吞掉。长时长/同源仍归 BGM。
  if (images.length === 1 && candLive.length === 1 && candLive[0].length === 0) {
    const detailVideoRec: Record<string, Object> | null = spRecOf(detail['video']);
    const durRaw: Object | undefined = detailVideoRec !== null ? detailVideoRec['duration'] : undefined;
    const durMs: number = typeof durRaw === 'number' ? durRaw as number : -1;
    const hasLiveField: boolean = detail['live_photo'] !== undefined ||
      detail['is_live_photo'] !== undefined || detail['live_photo_type'] !== undefined ||
      detail['is_live'] !== undefined || detail['live_video_type'] !== undefined;
    if (detailVideoRec !== null) {
      let dv: string = spLivePlayUrl(detailVideoRec);
      if (dv.length === 0) {
        const brs: Object[] | null = spArrOf(detailVideoRec['bit_rate']);
        if (brs !== null) {
          for (const brObj of brs) {
            const br: Record<string, Object> | null = spRecOf(brObj);
            if (br !== null) {
              dv = spLivePlayUrl(br);
              if (dv.length > 0) {
                break;
              }
            }
          }
        }
      }
      const musicRec: Record<string, Object> | null = spRecOf(detail['music']);
      const playUrlRec: Record<string, Object> | null = musicRec !== null ?
        spRecOf(musicRec['play_url']) : null;
      let musicFirst: string = '';
      const mList: Object[] | null = playUrlRec !== null ? spArrOf(playUrlRec['url_list']) : null;
      if (mList !== null) {
        for (const e of mList) {
          if (typeof e === 'string' && (e as string).startsWith('http')) {
            musicFirst = e as string;
            break;
          }
        }
      }
      if (dv.startsWith('http') && !ShareParser.sameDouyinMediaUrl(dv, musicFirst) &&
          (hasLiveField || durMs <= 10000)) {
        candLive[0] = dv;
        logInfo(`ShareParse live-photo detail.video assigned durMs=${durMs} url=${spTrunc(dv, 120)}`);
      }
    }
  }
  // r399：detail 图比 DOM 赢家多（分享页只渲染首图滑页、其余图没进 DOM 赢家时）——
  // 按 detail 顺序备一份全量候选（url_list 首条为图、实况地址平行），调用方据此
  // 整体替换候选列表；张数不占优时保持空、走逐张换图的老口径。
  if (images.length > winners.length) {
    for (let j: number = 0; j < candFirst.length; j++) {
      if (candFirst[j].startsWith('http')) {
        out.fullUrls.push(candFirst[j]);
        out.fullLiveUrls.push(candLive[j]);
      }
    }
  }
  for (let i: number = 0; i < winners.length; i++) {
    const wid: string = spCleanObjectId(winners[i]);
    let cand: string = '';
    let matchJ: number = -1;
    if (wid.length > 0) {
      for (let j: number = 0; j < candIds.length; j++) {
        if (candIds[j].indexOf(wid) >= 0) {
          cand = candFirst[j];
          matchJ = j;
          break;
        }
      }
    }
    if (cand.length === 0 && i < candFirst.length) {
      cand = candFirst[i];
      matchJ = i;
    }
    // r398：命中图是实况照片时，把它的视频地址平行记下（与换图是否生效无关）
    if (matchJ >= 0 && matchJ < candLive.length) {
      out.liveUrls[i] = candLive[matchJ];
    }
    if (cand.startsWith('http') && cand.indexOf('dy-water') < 0 && cand !== winners[i]) {
      out.urls[i] = cand;
      out.sub++;
    }
  }
  return out;
}

/**
 * r399：把模板文件名（如「作品名_1.jpg」）尾部的序号换成 idx，得到同系列的
 * 第 idx 个文件名；尾部不是「_数字」时直接在扩展名前补 _idx。全量替换候选时
 * 给超出 DOM 赢家数的新候选起名用（基名与扩展名都沿用赢家口径）。
 */
function spFullListFileName(template: string, idx: number): string {
  const dot: number = template.lastIndexOf('.');
  const ext: string = dot >= 0 ? template.substring(dot + 1) : 'jpg';
  let stem: string = dot >= 0 ? template.substring(0, dot) : template;
  const us: number = stem.lastIndexOf('_');
  if (us >= 0) {
    const tail: string = stem.substring(us + 1);
    let allDigits: boolean = tail.length > 0;
    for (let k: number = 0; k < tail.length; k++) {
      const ch: string = tail.charAt(k);
      if (ch < '0' || ch > '9') {
        allDigits = false;
        break;
      }
    }
    if (allDigits) {
      stem = stem.substring(0, us);
    }
  }
  return `${stem}_${idx}.${ext}`;
}

/** r623：抖音页面类型识别（仅抖音分支）——slides/is_slides 优先归图集实况类 */
function spDouyinPageType(url: string): string {
  if (url.indexOf('/share/slides/') >= 0 || url.indexOf('/slides/') >= 0 ||
    url.indexOf('is_slides=1') >= 0) {
    return 'slides';
  }
  if (url.indexOf('/share/video/') >= 0 || url.indexOf('douyin.com/video/') >= 0) {
    return 'video';
  }
  if (url.indexOf('/share/note/') >= 0 || url.indexOf('douyin.com/note/') >= 0) {
    return 'note';
  }
  return '';
}

/** r623：slides/note 并存的真视频候选（kind=video，与图片/音乐分开归类） */
function spDouyinVideoCandidate(result: ShareParseResult, url: string): ShareCandidate {
  const c: ShareCandidate = new ShareCandidate();
  c.kind = 'video';
  c.url = url;
  c.label = '视频';
  const stem: string = result.candidates.length > 0 ?
    result.candidates[0].fileName.replace(/_[0-9]+\.[^.]+$/, '').replace(/\.[^.]+$/, '') : result.title;
  c.fileName = `${stem}_视频.mp4`;
  c.platform = result.platform;
  c.referer = result.referer;
  c.headers = ShareParser.DOUYIN_DL_HEADERS;
  return c;
}

/**
 * r623：图集结果补并存视频/背景音乐——视频先净化（音频/畸形 play 地址拒绝）、
 * 与已有候选及实况地址去重；音乐同理去重。图片数组不混入，靠 kind 分开归类。
 */
function spAppendDouyinMixed(result: ShareParseResult, videoUrl: string,
  musicUrl: string, musicTitle: string): void {
  let cleanVideo: string = videoUrl.startsWith('http') ?
    ShareParser.sanitizeDouyinPlayUrl(videoUrl).replace('aweme/v1/playwm/', 'aweme/v1/play/') : '';
  // r624 防线：所谓并存视频实为背景音乐（音频直链，或与已识别 BGM 同一资源）
  // 时绝不组装 _视频.mp4——无音乐候选则改归 audio，已有则丢弃重复流。
  if (cleanVideo.startsWith('http') &&
    (ShareParser.isDouyinAudioUrl(cleanVideo) ||
      ShareParser.sameDouyinMediaUrl(cleanVideo, musicUrl))) {
    logInfo(`ShareParse BGM reclassified kind=audio (was mixed video) url=${spTrunc(cleanVideo, 120)}`);
    if (!musicUrl.startsWith('http')) {
      musicUrl = cleanVideo;
    }
    cleanVideo = '';
  }
  if (cleanVideo.startsWith('http')) {
    let dup: boolean = false;
    let imageCount: number = 0;
    let liveImageCount: number = 0;
    let singleImage: ShareCandidate | null = null;
    for (const c of result.candidates) {
      if (c.url === cleanVideo || c.liveVideoUrl === cleanVideo ||
        ShareParser.sameDouyinMediaUrl(cleanVideo, c.liveVideoUrl) ||
        (c.kind === 'video' && c.isLive && ShareParser.sameDouyinMediaUrl(cleanVideo, c.url))) {
        dup = true;
      }
      if (c.kind === 'image') {
        imageCount++;
        singleImage = c;
        if (c.liveVideoUrl.length > 0 || c.isLive) {
          liveImageCount++;
        }
      }
    }
    // r774 单张实况：唯一图片尚无实况地址时，并存流就是它的动图，挂上展开
    // 成静图+视频两行，不再当背景音乐/独立视频吞掉或错位。
    if (!dup && imageCount === 1 && singleImage !== null &&
      singleImage.liveVideoUrl.length === 0 && !singleImage.isLive) {
      singleImage.liveVideoUrl = cleanVideo;
      result.candidates = spExpandLiveCandidates(result.candidates);
      logInfo('ShareParse live-photo single image attached stream');
    } else if (!dup && !(imageCount > 0 && liveImageCount === imageCount)) {
      result.candidates.push(spDouyinVideoCandidate(result, cleanVideo));
    } else if (!dup) {
      // r774 全实况图集：并存流是首张实况的播放流，与展开的实况视频重复，丢弃
      logInfo(`ShareParse live-photo extra video dropped images=${imageCount} live=${liveImageCount}`);
    }
  }
  // r774 用户定：抖音/小红书不嗅探背景音乐，musicUrl 仅作防冒充识别，不交付候选
}

/** r623：结算 reason 按实际候选归类（视频+图片=success-mixed） */
function spDouyinSettleReason(result: ShareParseResult): string {
  let hasVideo: boolean = false;
  let hasImage: boolean = false;
  for (const c of result.candidates) {
    if (c.kind === 'video') {
      hasVideo = true;
    } else if (c.kind === 'image') {
      hasImage = true;
    }
  }
  if (hasVideo && hasImage) {
    return 'success-mixed';
  }
  return hasVideo ? 'success-video' : 'success-images';
}

/** r623：候选按 kind+url 去重保序（实况展开后与并存视频可能同址） */
function spDedupeCandidates(candidates: ShareCandidate[]): ShareCandidate[] {
  const seen: Set<string> = new Set<string>();
  const out: ShareCandidate[] = [];
  for (const c of candidates) {
    const key: string = `${c.kind}|${c.url}`;
    if (seen.has(key)) {
      continue;
    }
    seen.add(key);
    out.push(c);
  }
  return out;
}

/**
 * r399pre2：实况展开——cleanapi 定稿后的候选里，带 liveVideoUrl 的图片候选
 * 拆成两行：静图行（清掉 liveVideoUrl、标 isLive，标签仍是「图片 N」）紧跟
 * 一行视频候选（kind='video'、标签「视频 N」、文件名同主名换 .mp4、平台与
 * Referer 沿用静图行、标 isLive），让用户在结果弹窗里分开选下哪个；无实况
 * 地址的候选原样透传，整体无实况时输出与输入等价。序号按 kind==='image'
 * 的出现顺序计，与既有「图片 N」编号一致。展开后图片候选的 liveVideoUrl
 * 恒为空，HomeTab 的 r398 自动连带派发不会再被弹窗路径触发。
 */
/**
 * r641：DOM 图集结算前把路由实况地址平行挂到图片候选并展开——此前 DOM
 * 路径只靠 cleanapi 补实况，cleanapi 被风控/失败时已知实况也丢、误判纯
 * 图片。按序位对齐（routerImages 与 DOM 赢家同为作品图集顺序），已有
 * liveVideoUrl 不覆盖；无路由实况时原样透传。
 */
function spAttachRouterLive(result: ShareParseResult, data: DouyinWebData): void {
  let anyLive: boolean = false;
  for (const lv of data.routerLive) {
    if (lv.startsWith('http')) {
      anyLive = true;
      break;
    }
  }
  if (!anyLive) {
    return;
  }
  let imgIdx: number = 0;
  for (const c of result.candidates) {
    if (c.kind !== 'image') {
      continue;
    }
    if (c.liveVideoUrl.length === 0 && imgIdx < data.routerLive.length &&
      data.routerLive[imgIdx].startsWith('http')) {
      c.liveVideoUrl = data.routerLive[imgIdx];
    }
    imgIdx++;
  }
  result.candidates = spDedupeCandidates(spExpandLiveCandidates(result.candidates));
}

/**
 * r774：抖音候选定稿——去掉背景音乐候选；全实况时丢与实况视频重复的
 * 非实况并存视频（CDN 地址不同精确去重抓不到，靠全实况口径兜底）；
 * 再展开实况并去重。真混合（有静态图）保留独立视频。
 */
function spFinalizeDouyinCandidates(candidates: ShareCandidate[]): ShareCandidate[] {
  let imageCount: number = 0;
  let liveImageCount: number = 0;
  const liveUrls: string[] = [];
  for (const c of candidates) {
    if (c.kind === 'image') {
      imageCount++;
      if (c.liveVideoUrl.length > 0 || c.isLive) {
        liveImageCount++;
      }
      if (c.liveVideoUrl.length > 0) {
        liveUrls.push(c.liveVideoUrl);
      }
    }
  }
  const kept: ShareCandidate[] = [];
  for (const c of candidates) {
    if (c.kind === 'audio' && c.label === '背景音乐') {
      continue;
    }
    if (c.kind === 'video' && !c.isLive && liveImageCount > 0) {
      let dupLive: boolean = false;
      for (const lv of liveUrls) {
        if (ShareParser.sameDouyinMediaUrl(c.url, lv)) {
          dupLive = true;
          break;
        }
      }
      if (dupLive || liveImageCount === imageCount) {
        logInfo(`ShareParse live-photo finalize drop extra video images=${imageCount} live=${liveImageCount}`);
        continue;
      }
    }
    kept.push(c);
  }
  return spDedupeCandidates(spExpandLiveCandidates(kept));
}

/**
 * r955：抖音跳转候选清洗（与服务器 dyResolveWebpageUrl 同口径）——
 * 视频候选若仍是站内跳转地址，HEAD 手动跟跳到 CDN 最终直链再交付；
 * 跟跳后是 HTML/空 200/非 video 的候选直接剔除（图文假主视频
 * playwm 静态 obj 实测回空 200，这正是「下载下来是网页文件」来源）。
 * HEAD 不下正文；单候选至多 4 跳、每跳 5 秒，多个跳转候选并行。
 * 非跳转候选原样透传，无跳转时零请求零延迟。
 */
async function spScrubDouyinJumpCandidates(result: ShareParseResult): Promise<void> {
  const jobs: Promise<void>[] = [];
  for (const c of result.candidates) {
    if (c.kind !== 'video' || !ShareParser.isDouyinJumpUrl(c.url)) {
      continue;
    }
    const cand: ShareCandidate = c;
    jobs.push((async (): Promise<void> => {
      let cur: string = cand.url.replace('aweme/v1/playwm/', 'aweme/v1/play/');
      for (let hop: number = 0; hop < 4; hop++) {
        const request: http.HttpRequest = http.createHttp();
        let code: number = 0;
        let loc: string = '';
        let ctype: string = '';
        let clen: string = '';
        try {
          const options: http.HttpRequestOptions = {
            method: http.RequestMethod.HEAD,
            header: { 'User-Agent': DOUYIN_DESKTOP_UA, 'Referer': 'https://www.douyin.com/' },
            expectDataType: http.HttpDataType.STRING,
            connectTimeout: 5000,
            readTimeout: 5000,
            maxRedirects: 0
          };
          const response: http.HttpResponse = await request.request(cur, options);
          code = response.responseCode;
          const headers: Record<string, string> = response.header as Record<string, string>;
          if (headers) {
            for (const k of Object.keys(headers)) {
              const lk: string = k.toLowerCase();
              if (lk === 'location') { loc = `${headers[k]}`; }
              else if (lk === 'content-type') { ctype = `${headers[k]}`.toLowerCase(); }
              else if (lk === 'content-length') { clen = `${headers[k]}`; }
            }
          }
        } catch (e) {
          code = 0;
        } finally {
          request.destroy();
        }
        if ((code === 301 || code === 302 || code === 303 || code === 307 || code === 308) &&
          loc.length > 0) {
          cur = loc.startsWith('http') ? loc :
            (loc.startsWith('//') ? `https:${loc}` : `https://www.douyin.com${loc}`);
          if (!ShareParser.isDouyinJumpUrl(cur)) {
            cand.url = cur;
            logInfo('[r955] douyin jump resolved to cdn');
            return;
          }
          continue;
        }
        if (code === 200 && ctype.indexOf('video/') === 0 && clen !== '0') {
          cand.url = cur;
          return;
        }
        logInfo(`[r955] douyin jump candidate dropped code=${code} ctype=${ctype.substring(0, 40)}`);
        cand.url = '';
        return;
      }
      cand.url = '';
    })());
  }
  if (jobs.length > 0) {
    await Promise.all(jobs);
    result.candidates = result.candidates.filter(
      (c: ShareCandidate): boolean => c.url.length > 0);
  }
}

function spExpandLiveCandidates(candidates: ShareCandidate[]): ShareCandidate[] {
  const out: ShareCandidate[] = [];
  let imageNo: number = 0;
  for (const c of candidates) {
    if (c.kind === 'image') {
      imageNo++;
    }
    if (c.liveVideoUrl.length === 0) {
      out.push(c);
      continue;
    }
    const liveUrl: string = c.liveVideoUrl;
    c.liveVideoUrl = '';
    c.isLive = true;
    out.push(c);
    const v: ShareCandidate = new ShareCandidate();
    v.kind = 'video';
    v.url = liveUrl;
    v.label = `视频 ${imageNo}`;
    const dot: number = c.fileName.lastIndexOf('.');
    const stem: string = dot > 0 ? c.fileName.substring(0, dot) : c.fileName;
    v.fileName = `${stem}.mp4`;
    v.platform = c.platform;
    v.referer = c.referer;
    v.headers = c.headers;
    v.liveVideoUrl = '';
    v.isLive = true;
    out.push(v);
  }
  return out;
}

/**
 * 新建下载编辑器。mode='url' 为普通链接，mode='m3u8' 为 M3U8 链接
 * （M3U8 模式下建任务时传 isHls=true，走现有 HLS 流程；其余逻辑与普通链接相同）。
 * r339：mode='ftp' 为 FTP 下载——多用户名/密码两栏，确认时用 buildFtpUri 把凭据
 * 嵌进地址再走普通任务通道（引擎内的 aria2 原生支持 ftp://；桥接层没有单独的
 * 凭据通道，只能嵌地址，任务详情等展示处用 maskUrlPassword 脱敏）。
 * r434：呈现改底部页（调用方 Controller 改 alignment=Bottom + width 100%，
 * 照 + 号底页 openAddSheet 的选项口径），「开始下载」从行内钮改住底页底部
 * 的材质栏（MaterialBarHost，与多选条共用宿主；钮透明底透栏材质——原行内
 * 钮只挂 systemMaterial + 平灰填充，在内容区材质不渲染、只剩灰）。栏在本
 * Column 布局流的末尾（非自由浮层），键盘弹起时弹窗整体避让（Controller
 * 的 keyboardAvoidMode 默认 DEFAULT），栏随底页底边一起上移、不被 IME 盖。
 * r436：材质栏在弹窗里点按即崩（r435 真机：三张新建页点「开始下载」、
 * 解析页点「解析」都 APP_CRASH；同形态宿主在页面里正常）——整套
 * MaterialBarHost 从弹窗撤除，「开始下载」改回布局流末尾的普通钮，走内
 * 容区玻璃配方（与结果弹窗行内钮同款）。底页呈现与不透明卡面底保留。
 * r439：按用户决定退回居中弹窗——呈现由调用方 Controller 恢复 Center
 * （见 HomeTab），本弹窗撤 r435 的根不透明卡面底（居中弹窗窗口自带卡
 * 面）；玻璃钮、字段与提交逻辑不变。
 */
@CustomDialog
export struct NewDownloadDialog {
  controller?: CustomDialogController;
  url: string = '';
  fileName: string = '';
  mode: string = 'url';
  /** 返回非空字符串 = 平台链接，转入同弹窗解析段（值为解析链接）；
   * 返回空 = 本轮已处理/校验失败，留在编辑段。同一 CustomDialog 内
   * 切换内容、链接输入框不销毁不转移焦点，键盘全程由用户手动控制 */
  onConfirm: (url: string, fileName: string) => Promise<string> =
    async (url: string, fileName: string): Promise<string> => '';
  /** 解析段回调（宿主 HomeTab 提供，与独立解析弹窗同口径） */
  /** r772：嵌入解析段点取消通知宿主作废代次（迟到结果不污染下一轮） */
  onShareParseCancel: () => void = () => {};
  onParseShare: (text: string) => Promise<boolean> =
    async (text: string): Promise<boolean> => false;
  registerWebExtractor: (fn: (url: string, quality?: number, estSize?: number,
    traceId?: string) => Promise<ShareParseResult>) => void = () => {};
  registerXhsWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => void = () => {};
  registerTwWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => void = () => {};
  registerYtWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => void = () => {};
  /** 解析成功后取结果切候选段 */
  onShareResultReady: () => ShareParseResult | null = () => null;
  onDownloadOne: (index: number) => boolean = (index: number): boolean => false;
  onDownloadAll: () => boolean[] = (): boolean[] => [];
  onDownloadSelected: (indices: number[]) => boolean[] =
    (indices: number[]): boolean[] => [];
  /** 创建中取消/超时：调用方作废本轮探测代次，迟到结果不再弹窗建任务 */
  onCancelCreate: () => void = () => {};
  onDismiss: () => void = () => {};
  @State localUrl: string = '';
  @State localFileName: string = '';
  /** r339：FTP 模式的用户名/密码（其余模式不用） */
  @State localUser: string = '';
  @State localPass: string = '';
  /** r751：提交后忙碌文案（防重复点开始下载） */
  @State busyText: string = '';
  /** 同弹窗三段：edit 编辑 / parse 解析 / result 候选，链接输入框恒挂载 */
  @State stage: string = 'edit';
  @State parseUrl: string = '';
  @State parseResult: ShareParseResult | null = null;
  /** 创建轮次令牌：取消/超时/关窗后递增，迟到完成不再复位新一轮状态 */
  private createToken: number = 0;
  private createTimer: number = -1;
  private stageSwitchTimer: number = -1;

  /** r785：同弹窗切段先空一帧关净旧段再挂新段，防材质/旧内容重影叠加 */
  private switchStage(next: string): void {
    if (this.stageSwitchTimer >= 0) {
      clearTimeout(this.stageSwitchTimer);
    }
    this.stage = 'blank';
    this.stageSwitchTimer = setTimeout(() => {
      this.stageSwitchTimer = -1;
      this.stage = next;
    }, 80);
  }
  /** 开始嗅探自动收键盘（官方 TextInputController.stopEditing） */
  private urlInputController: TextInputController = new TextInputController();
  private fileNameInputController: TextInputController = new TextInputController();

  aboutToAppear(): void {
    this.localUrl = this.url;
    this.localFileName = this.fileName;
  }

  aboutToDisappear(): void {
    this.createToken++;
    if (this.stageSwitchTimer >= 0) {
      clearTimeout(this.stageSwitchTimer);
      this.stageSwitchTimer = -1;
    }
    if (this.createTimer >= 0) {
      clearTimeout(this.createTimer);
      this.createTimer = -1;
    }
    this.onDismiss();
  }

  /** r434：「开始下载」的提交逻辑（原行内钮 onClick 原样搬入，FTP 拼址
   * 校验与 onConfirm 回调不变） */
  private async confirmStart(): Promise<void> {
    if (this.busyText.length > 0) {
      // 创建中再点 = 取消本轮：复位按钮可改链接重试，调用方作废探测代次
      this.createToken++;
      if (this.createTimer >= 0) {
        clearTimeout(this.createTimer);
        this.createTimer = -1;
      }
      this.busyText = '';
      logInfo('新建下载已取消（用户点按取消）');
      this.onCancelCreate();
      promptAction.showToast({ message: '已取消创建' });
      return;
    }
    let submitUrl: string = this.localUrl;
    if (this.mode === 'ftp') {
      const uri: string = buildFtpUri(this.localUrl, this.localUser, this.localPass);
      if (uri.length === 0) {
        promptAction.showToast({ message: '请输入有效的 ftp:// 地址（需包含文件名）' });
        return;
      }
      submitUrl = uri;
    }
    // 开始嗅探/解析：自动收起输入法；弹窗 keyboardAvoidMode NONE
    // 位置固定，键盘收起前后不跳变。失败改链接手动点输入框再弹。
    this.urlInputController.stopEditing();
    this.fileNameInputController.stopEditing();
    const token: number = ++this.createToken;
    this.busyText = 'busy'; // r771：仅作忙碌标记，界面只显示取消按钮
    logInfo(`新建下载提交 mode=${this.mode}`);
    // 全链路总超时 30 秒：探测/解析任一环挂起都不再无限转圈，
    // 超时复位按钮并作废本轮代次，迟到结果被调用方丢弃
    this.createTimer = setTimeout(() => {
      if (token !== this.createToken) {
        return;
      }
      this.createToken++;
      this.createTimer = -1;
      this.busyText = '';
      logWarn('新建下载超时（30秒未完成，已复位可重试）');
      this.onCancelCreate();
      promptAction.showToast({ message: '创建超时，请检查网络后重试' });
    }, 30000);
    try {
      const toParseUrl: string = await this.onConfirm(submitUrl, this.localFileName);
      if (token === this.createToken && toParseUrl.length > 0) {
        // 同弹窗内切解析段：不关窗、不转移焦点，键盘不动（手动控制）
        this.parseUrl = toParseUrl;
        this.switchStage('parse');
        logInfo('新建下载同弹窗切解析段（键盘已自动收起）');
      }
    } catch (e) {
      if (token === this.createToken) {
        logWarn(`新建下载异常: ${(e as Error).message}`);
        promptAction.showToast({ message: `新建下载失败: ${(e as Error).message}` });
      }
    } finally {
      if (token === this.createToken) {
        if (this.createTimer >= 0) {
          clearTimeout(this.createTimer);
          this.createTimer = -1;
        }
        // 校验失败/探测失败等未关窗路径也复位，不再卡「正在创建…」
        this.busyText = '';
      }
    }
  }

  build() {
    Column({ space: 8 }) {
      // r768：结果段单标题——宿主标题让位，面板视频名即唯一标题（图二同款）
      if (this.stage !== 'result' && this.stage !== 'blank') {
        Text(this.stage === 'parse' ? '解析分享链接' :
          (this.mode === 'm3u8' ? '新建 M3U8 下载' : (this.mode === 'ftp' ? '新建 FTP 下载' : '新建下载')))
          .fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Start)
      }
      if (this.stage !== 'result') {
      TextInput({ placeholder: this.mode === 'm3u8' ? 'M3U8 链接' : (this.mode === 'ftp' ? 'ftp://服务器/路径/文件' : '下载链接'), text: this.localUrl, controller: this.urlInputController }).height(44).borderRadius(22).padding({ left: 16, right: 16 })
        .id('newDownloadUrlInput')
        // 打开自动获焦弹输入法（官方 defaultFocus+enableKeyboardOnFocus）；
        // 开始嗅探时 confirmStart 显式 stopEditing 收起，弹窗位置固定不变
        .defaultFocus(true)
        .enableKeyboardOnFocus(true)
        .height(40)
        .backgroundColor(Theme.inputBg())
        .borderRadius(20)
        .placeholderColor('#8E8E93')
        .fontColor($r('sys.color.font_primary'))
        .onChange((v: string) => {
          this.localUrl = v;
        })
      }
      if (this.stage === 'edit' && this.mode === 'ftp') {
        TextInput({ placeholder: '用户名（可空 = 匿名）', text: this.localUser }).height(44).borderRadius(22).padding({ left: 16, right: 16 })
          .height(40)
          .backgroundColor(Theme.inputBg())
          .borderRadius(20)
          .placeholderColor('#8E8E93')
          .fontColor($r('sys.color.font_primary'))
          .onChange((v: string) => {
            this.localUser = v;
          })
        TextInput({ placeholder: '密码（可空）', text: this.localPass }).height(44).borderRadius(22).padding({ left: 16, right: 16 })
          .height(40)
          .backgroundColor(Theme.inputBg())
          .borderRadius(20)
          .placeholderColor('#8E8E93')
          .fontColor($r('sys.color.font_primary'))
          .type(InputType.Password)
          .onChange((v: string) => {
            this.localPass = v;
          })
      }
      // r785：编辑段非 edit 段直接卸载（旧 Visibility.None 常驻是重影源之一；
      // 链接输入框在上方恒挂载，键盘口径不变）
      if (this.stage === 'edit') {
      Column({ space: 8 }) {
      TextInput({ placeholder: '文件名（空 = 自动）', text: this.localFileName, controller: this.fileNameInputController }).height(44).borderRadius(22).padding({ left: 16, right: 16 })
        .height(40)
        .backgroundColor(Theme.inputBg())
        .borderRadius(20)
        .placeholderColor('#8E8E93')
        .fontColor($r('sys.color.font_primary'))
        .onChange((v: string) => {
          this.localFileName = v;
        })
      // r436：「开始下载」改回布局流末尾的普通钮（撤 r434 的材质栏，
      // 见结构体头注），走内容区玻璃配方（与结果弹窗行内钮同款：
      // systemMaterial + glass + BlurStyle.Thin + 描边）；全宽、高 56、
      // 圆角 28，提交走 confirmStart 原样。r439 起居中弹窗内原样保留。
      // r771：只能点取消关闭；开始嗅探/创建后只显示取消按钮（无忙碌文案钮），
      // 点取消停本轮并关窗；未忙碌时取消+开始下载双胶囊同款黑字白底
      if (this.busyText.length > 0) {
        Button('取消')
          .border({ width: 1, color: Theme.controlBorder() })
          /* r819 内容区假挂载删，统一玻璃回落 */
          .width('100%').height(48).borderRadius(24)
          .fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
          .fontColor(Theme.text())
          .focusable(false)
          .onClick(() => {
            this.confirmStart();
            this.controller?.close();
          })
      } else {
        Row({ space: 12 }) {
          Button('取消')
            .border({ width: 1, color: Theme.controlBorder() })
            /* r819 内容区假挂载删，统一玻璃回落 */
            .layoutWeight(1).height(48).borderRadius(24)
            .fontSize(15)
            .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
            .fontColor(Theme.text())
            .focusable(false)
            .onClick(() => {
              this.controller?.close();
            })
          Button('下载')
            .border({ width: 1, color: Theme.controlBorder() })
            /* r819 内容区假挂载删，统一玻璃回落 */
            .layoutWeight(1).height(48).borderRadius(24)
            .fontSize(15)
            .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
            .fontColor(Theme.text())
            .focusable(false)
            .onClick(() => {
              this.confirmStart();
            })
        }.width('100%')
      }
      }
      }
      if (this.stage === 'parse') {
        ShareParsePanel({
          initialText: this.parseUrl,
          autoParse: true,
          embedded: true,
          embeddedText: this.localUrl,
          onParse: this.onParseShare,
          registerWebExtractor: this.registerWebExtractor,
          registerXhsWebExtractor: this.registerXhsWebExtractor,
          registerTwWebExtractor: this.registerTwWebExtractor,
          registerYtWebExtractor: this.registerYtWebExtractor,
          onCancelRequest: () => {
            this.onShareParseCancel();
            this.controller?.close();
          },
          onRequestClose: () => {
            const r: ShareParseResult | null = this.onShareResultReady();
            if (r !== null) {
              this.parseResult = r;
              this.switchStage('result');
              logInfo('新建下载同弹窗切候选段');
            }
          },
          onDismiss: () => {}
        })
      }
      if (this.stage === 'result' && this.parseResult !== null) {
        ShareResultPanel({
          embedded: true,
          showCancel: true, // r781：加号流程候选保留取消钮
          result: this.parseResult as ShareParseResult,
          onDownloadOne: this.onDownloadOne,
          onDownloadAll: this.onDownloadAll,
          onDownloadSelected: this.onDownloadSelected,
          onRequestClose: () => {
            this.controller?.close();
          },
          onDismiss: () => {}
        })
      }
    }
    .alignItems(HorizontalAlign.Start)
    .padding(16)
    .width('100%')
    // r439：撤 r435 的根不透明卡面底——那是为底页材质透入蓝污点铺的，
    // 退回居中弹窗后窗口自带卡面，不再需要（解析弹窗同处理）。
  }
}

/**
 * r751：下载前画质确认弹窗——每档一行（label + subLabel 标大小/码率/时长），
 * 同组（groupKey 相同）互斥单选、不同组可多选（音频时长/标题多选同走此路）；
 * errorText 非空时顶部显示失败原因，底部钮变 fallbackText（仍按最高档下载）。
 * 勾选后点「开始下载（N）」经 onPick 回传下标，取消经 onCancel 通知调用方
 * 作废本轮探测；不留假按钮。
 */
@CustomDialog
export struct QualitySelectDialog {
  controller?: CustomDialogController;
  title: string = '选择画质';
  options: QualityOption[] = [];
  noteText: string = '';
  errorText: string = '';
  fallbackText: string = '仍按原始档下载';
  fallbackHint: string = '可以仍按原始画质下载，或取消后改链接重试';
  onPick: (indices: number[]) => void = (indices: number[]): void => {};
  onCancel: () => void = (): void => {};
  onDismiss: () => void = (): void => {};
  /** r785 P2：与 options 等长对齐的候选（可空=不回填）；大小未知者弹窗
   * 打开后后台探测回填行内，不阻塞弹窗（分享候选同款口径） */
  sizeCandidates: PageMediaCandidate[] = [];
  @State selectedIndices: number[] = [0];
  @State creating: boolean = false;
  @State probedSizes: number[] = [];
  @State sizeProbeDone: boolean[] = [];
  private dialogAlive: boolean = false;

  aboutToAppear(): void {
    // r766：多组多选候选默认全不选（用户定）；单组画质确认保留默认最高档
    this.selectedIndices = this.groupCount() <= 1 && this.options.length > 0 ? [0] : [];
    this.dialogAlive = true;
    const sizes: number[] = [];
    const done: boolean[] = [];
    for (let i: number = 0; i < this.options.length; i++) {
      // r794：可直链探测的行不先展示码率估算（峰值估算可虚高数倍，
      // 探到真实大小再回填会从 200MB 跳到 60MB）；探明前标获取中，
      // 探不到标待确认，估算值只留在 option 里不进展示。HLS/DASH
      // 不可探，清单估算照常标「约」。
      const probeable: boolean = this.sizeCandidates.length === this.options.length &&
        this.sizeCandidates[i].url.startsWith('http') && !this.sizeCandidates[i].sizeExact &&
        !this.sizeCandidates[i].isHls && !this.sizeCandidates[i].isDash;
      sizes.push(probeable ? 0 :
        (this.options[i].estimatedBytes > 0 ? this.options[i].estimatedBytes : 0));
      done.push(!probeable);
    }
    this.probedSizes = sizes;
    this.sizeProbeDone = done;
    this.probeOptionSizes();
  }

  aboutToDisappear(): void {
    this.dialogAlive = false;
    this.onDismiss();
  }

  /** 后台探测缺大小的直链候选（批4、单条8s竞速；HLS/DASH 不探，
   * 大小靠清单估算/待下载时确认）；完成整表新数组赋值触发行刷新 */
  private async probeOptionSizes(): Promise<void> {
    if (this.sizeCandidates.length !== this.options.length) {
      return;
    }
    // 同 URL 多行只探一次、结果回填全部对应行；已知大小未知分辨率也入队补探
    const groups: Map<string, number[]> = new Map<string, number[]>();
    for (let i: number = 0; i < this.sizeCandidates.length; i++) {
      const c: PageMediaCandidate = this.sizeCandidates[i];
      // r785：直链视频/音频一律后台探真实 Content-Length 覆盖估算值
      const needSize: boolean = !c.sizeExact; // r812 精确大小不复探
      const needHeight: boolean = c.height <= 0 && !c.isAudio;
      // r787：图片候选同分享弹窗一并探真实 Content-Length 回填，
      // 不再只标「大小待下载时确认」（批4/8s 与去重口径不变）
      if ((needSize || needHeight) && !c.isHls && !c.isDash &&
        c.url.startsWith('http')) {
        const group: number[] | undefined = groups.get(c.url);
        if (group !== undefined) {
          group.push(i);
        } else {
          groups.set(c.url, [i]);
        }
      }
    }
    const pending: number[][] = [];
    groups.forEach((group: number[]) => {
      pending.push(group);
    });
    // r787：视频/音频大小优先回填，图片排后（防大量慢图堵住视频行）
    pending.sort((a: number[], b: number[]) => {
      const aImg: number = PageMediaProbe.kindOf(this.sizeCandidates[a[0]]) === 'image' ? 1 : 0;
      const bImg: number = PageMediaProbe.kindOf(this.sizeCandidates[b[0]]) === 'image' ? 1 : 0;
      return aImg - bImg;
    });
    for (let start: number = 0; start < pending.length; start += 4) {
      if (!this.dialogAlive) {
        return;
      }
      const batch: number[][] = pending.slice(start, start + 4);
      await Promise.all(batch.map(async (group: number[]): Promise<void> => {
        const src: PageMediaCandidate = this.sizeCandidates[group[0]];
        // 副本探测（estimatedBytes 清零强制探真实 Content-Length，
        // 探不到不丢原估算）
        const c: PageMediaCandidate = new PageMediaCandidate();
        c.url = src.url;
        c.referer = src.referer;
        c.cookies = src.cookies;
        c.headersJson = src.headersJson;
        c.isAudio = src.isAudio;
        c.format = src.format;
        c.kind = src.kind;
        let timerId: number = -1;
        const timeoutPromise: Promise<boolean> = new Promise<boolean>(
          (resolve: (value: boolean) => void) => {
            timerId = setTimeout(() => {
              resolve(false);
            }, 4000);
          });
        try {
          await Promise.race([
            PageMediaProbe.probeDirectCandidate(c, true).then((): boolean => true),
            timeoutPromise]);
        } catch (e) {
          // 探不到走兜底文案
        } finally {
          if (timerId >= 0) {
            clearTimeout(timerId);
          }
        }
        if (!this.dialogAlive) {
          return;
        }
        const nextSizes: number[] = this.probedSizes.slice();
        const nextDone: boolean[] = this.sizeProbeDone.slice();
        for (const i of group) {
          const item: PageMediaCandidate = this.sizeCandidates[i];
          if (c.estimatedBytes > 0) {
            item.estimatedBytes = c.estimatedBytes;
            nextSizes[i] = c.estimatedBytes;
          }
          if (c.height > 0) {
            item.height = c.height;
            item.width = c.width;
          }
          nextDone[i] = true;
        }
        this.probedSizes = nextSizes;
        this.sizeProbeDone = nextDone;
      }));
    }
  }

  /** 行副标题：直读 probedSizes/sizeProbeDone（@Builder 只传下标，
   * 状态变化才刷新）；探到大小替换「大小待下载时确认」，探测中标获取中 */
  private optionSubLabel(index: number): string {
    let base: string = this.options[index].subLabel;
    if (this.sizeCandidates.length === this.options.length) {
      const c: PageMediaCandidate = this.sizeCandidates[index];
      if (c.height > 0 && base.indexOf(`${c.height}p`) < 0 && base.indexOf('×') < 0) {
        const res: string = c.width > 0 ? `${c.width}×${c.height}` : `${c.height}p`;
        base = base.length > 0 ? `${res} · ${base}` : res;
      }
    }
    const size: number = index < this.probedSizes.length ? this.probedSizes[index] : 0;
    if (size > 0 && size !== this.options[index].estimatedBytes) {
      // 实测真实大小：替换原估算文案（约 X / 大小待确认），不标约
      const text: string = formatSize(size);
      const replaced: string = base.replace(/约\s*[\d.]+\s*(?:[KMGTPE]i?B|B)/i, text)
        .replace('大小待下载时确认', text);
      return replaced !== base ? replaced
        : (base.length > 0 ? `${text} · ${base}` : text);
    }
    const probeable: boolean = this.sizeCandidates.length === this.options.length &&
      this.sizeCandidates[index].url.startsWith('http') && !this.sizeCandidates[index].sizeExact &&
      !this.sizeCandidates[index].isHls && !this.sizeCandidates[index].isDash;
    if (probeable && size <= 0) {
      // r794：探明前/探不到都不露虚高估算，统一占位文案不跳变
      const placeholder: string = index < this.sizeProbeDone.length &&
        !this.sizeProbeDone[index] ? '大小获取中…' : '大小待下载时确认';
      const replaced: string = base.replace(/约\s*[\d.]+\s*(?:[KMGTPE]i?B|B)/i, placeholder)
        .replace('大小待下载时确认', placeholder);
      if (replaced !== base) {
        return replaced;
      }
      // r817：base 已含同占位文案时不重复拼接（曾显示两遍大小待确认）
      return base.indexOf(placeholder) >= 0 ? base
        : (base.length > 0 ? `${placeholder} · ${base}` : placeholder);
    }
    return base;
  }

  private groupOf(index: number): string {
    if (index < 0 || index >= this.options.length) {
      return `item-${index}`;
    }
    const key: string = this.options[index].groupKey;
    return key.length > 0 ? key : `item-${index}`;
  }

  private groupCount(): number {
    const groups: Set<string> = new Set<string>();
    for (let i: number = 0; i < this.options.length; i++) {
      groups.add(this.groupOf(i));
    }
    return groups.size;
  }

  private isSelected(index: number): boolean {
    return this.selectedIndices.includes(index);
  }

  private isAllSelected(): boolean {
    return this.options.length > 0 &&
      this.selectedIndices.length >= this.groupCount() &&
      this.selectedIndices.length >= this.options.length;
  }

  /** 点一行：同组互斥（选它踢同组其它），已选再点取消 */
  private toggleIndex(index: number): void {
    if (this.creating) {
      return;
    }
    if (this.isSelected(index)) {
      this.selectedIndices = this.selectedIndices.filter((i: number) => i !== index);
      return;
    }
    const group: string = this.groupOf(index);
    const next: number[] = this.selectedIndices.filter(
      (i: number) => this.groupOf(i) !== group);
    next.push(index);
    next.sort((a: number, b: number) => a - b);
    this.selectedIndices = next;
  }

  /** 全选/全不选：全选时每组只取首档（同组互斥不破） */
  private toggleAll(): void {
    if (this.creating) {
      return;
    }
    if (this.selectedIndices.length > 0 && this.isAllSelected()) {
      this.selectedIndices = [];
      return;
    }
    if (this.selectedIndices.length >= this.groupCount() && this.groupCount() > 1) {
      this.selectedIndices = [];
      return;
    }
    const picked: number[] = [];
    const seenGroups: Set<string> = new Set<string>();
    for (let i: number = 0; i < this.options.length; i++) {
      const group: string = this.groupOf(i);
      if (!seenGroups.has(group)) {
        seenGroups.add(group);
        picked.push(i);
      }
    }
    this.selectedIndices = picked;
  }

  /** 按内容估算列表高：长文件名/长副标题行更高，避免单档时行被压扁截断 */
  private listHeight(): number {
    let total: number = 0;
    for (const option of this.options) {
      let row: number = 52;
      if (option.label.length > 24) {
        row += 20;
      }
      if (option.subLabel.length > 0) {
        row += option.subLabel.length > 26 ? 34 : 18;
      }
      total += row + 8;
    }
    return Math.min(Math.max(total, 72), 340); // r960 限高防底钮挤出
  }

  private confirmPick(): void {
    if (this.creating) {
      return;
    }
    this.creating = true;
    const picked: number[] = this.selectedIndices.slice();
    if (picked.length === 0 && this.errorText.length > 0) {
      picked.push(0);
    }
    this.onPick(picked);
    this.controller?.close();
  }

  @Builder
  private optionRow(index: number) {
    Row({ space: 10 }) {
      Column({ space: 2 }) {
        Text(this.options[index].label).fontSize(15).fontColor(Theme.text())
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
        if (this.optionSubLabel(index).length > 0) {
          // 副标题含分辨率/大小/时长，允许换行完整显示，不再单行截断
          Text(this.optionSubLabel(index)).fontSize(12).fontColor(Theme.muted())
            .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
            .lineHeight(16)
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      // r773：勾选圆移尾部右端，去蓝底与「✓ 已选」文字，未选空心圆
      SymbolGlyph(this.isSelected(index) ? $r('sys.symbol.checkmark_circle_fill') :
        $r('sys.symbol.circle')).fontSize(22)
        .fontColor([this.isSelected(index) ? '#007AFF' : Theme.muted()]).flexShrink(0)
    }.width('100%').padding({ left: 12, right: 14, top: 10, bottom: 10 })
    .borderRadius(16)
    .backgroundColor(Theme.rowBg())
    .onClick(() => {
      this.toggleIndex(index);
    })
  }

  build() {
    Column({ space: 10 }) {
      Text(this.title).fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
      if (this.noteText.length > 0) {
        Text(this.noteText).fontSize(12).fontColor(Theme.muted()).width('100%')
          .lineHeight(16)
      }
      if (this.errorText.length > 0) {
        Text(this.errorText).fontSize(13).fontColor(Color.Red).width('100%')
        Text(this.fallbackHint).fontSize(12).fontColor(Theme.muted()).width('100%')
      }
      if (this.options.length > 1) {
        Row() {
          Text(`已选 ${this.selectedIndices.length} / ${this.options.length}`)
            .fontSize(13).fontColor(Theme.muted()).layoutWeight(1)
          // r894：单组互斥单选（如画质确认）不显示全选钮——原「全不选」
          // 点了实际重选首档，名实不符；多组候选才有全选/全不选
          if (this.groupCount() > 1) {
          Button(this.selectedIndices.length >= this.groupCount() ? '全不选' : '全选')
            .border({ width: 1, color: Theme.controlBorder() })
            /* r819 内容区假挂载删，统一玻璃回落 */.padding({ left: 14, right: 14 })
            .height(32).borderRadius(16).fontSize(13)
            .backgroundColor(Theme.glass()).backgroundEffect(Theme.glassEffect())
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => {
              this.toggleAll();
            })
          }
        }.width('100%').padding({ right: 32 })
      }
      List({ space: 8 }) {
        ForEach(this.options, (option: QualityOption, i: number) => {
          ListItem() {
            this.optionRow(i)
          }
        }, (option: QualityOption, i: number) => `${i}-${option.key}`)
      }
      .width('100%')
      .height(this.listHeight())
      // r777：右预留滚动条槽18，滑轨离行约14不压行；副行右padding32对齐勾选圆
      .padding({ right: 18 })
      .scrollBar(BarState.Auto)
      .scrollBarWidth(4)
      // r781：加号流程画质确认保留取消钮（点空白不关，侧滑=取消）；创建中不显示底钮
      if (!this.creating) {
        Row({ space: 12 }) {
          Button('取消')
            .border({ width: 1, color: Theme.controlBorder() })
            /* r819 内容区假挂载删，统一玻璃回落 */.layoutWeight(1).height(48).borderRadius(24)
            .fontSize(15).backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
            .fontColor(Theme.text()).focusable(false)
            .onClick(() => {
              this.onCancel();
              this.controller?.close();
            })
          Button(this.errorText.length > 0 ? this.fallbackText :
            '下载')
            .border({ width: 1, color: Theme.controlBorder() })
            /* r819 内容区假挂载删，统一玻璃回落 */.layoutWeight(1).height(48).borderRadius(24)
            .fontSize(15).backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
            .fontColor(Theme.text()).focusable(false)
            .onClick(() => {
              if (this.selectedIndices.length === 0 && this.errorText.length === 0) {
                promptAction.showToast({ message: '请先勾选' });
                return;
              }
              this.confirmPick();
            })
        }.width('100%')
      }
    }
    .padding(16)
    .width('100%')
  }
}

/**
 * r312：分享链接解析输入弹窗（抖音 / 小红书 / YouTube）。
 * 样式照 NewDownloadDialog：标题 + 圆角输入框 + 玻璃动作钮，无取消钮（点外侧/侧滑关）。
 * r434：与 NewDownloadDialog 同步改底部页（调用方 Controller 改
 * alignment=Bottom + width 100%），「解析」改住底页底部材质栏
 * （MaterialBarHost 共用宿主，钮透明底透栏材质），输入框留在正文区。
 * r436：同 NewDownloadDialog——材质栏在弹窗里点按即崩，整套撤除，
 * 「解析」改回布局流内的普通钮（内容区玻璃配方）；r435 的页底锚定
 * （根 Column height('100%') + 栏前 Blank）保留，钮仍落页底。追改：
 * 表单组（标题 + 输入框）上下各加一个 Blank，在钮上方区域垂直居中，
 * 不再贴顶（隐藏提取 Web 的位置/尺寸/层级不动）。
 * r437：用户纠正——标题不居中、回顶部原位（标题前 Blank 撤除），只
 * 输入框居中（标题下方与钮上方各一 Blank 夹输入框）。追改 2：弹窗出现时
 * 读剪贴板，含 http(s) 链接的整段文案自动预填输入框（只预填不解析，
 * 读法与 HomeTab.checkClipboard 同路，见 prefillFromClipboard）。
 * r505：剪贴板预填改口径——不再整段文案照填，改过 extractShareUrl +
 * detectPlatform、认出支持平台才把抠出的链接本身预填；每条出路落一行
 * ParseDialog clipboard 日志，便于真机定性是没读到还是没认出。
 * r439：按用户决定退回居中弹窗的紧凑形态——撤 r435 起的整页式结构
 * （根 height('100%')、钮前 Blank 页底锚定、r437 的输入框居中 Blank、
 * 根不透明卡面底），标题 + 输入框 + 行内玻璃钮依次排回紧凑列；呈现由
 * 调用方 Controller 恢复 Center。剪贴板预填与常驻隐藏 Web 不动。
 * r471：根容器 Stack 改 Column——SDK position 文档明示只有 Row/Column/
 * Flex 的 position 子组件不占空间，Stack 按最大子节点定尺，r342 的绝对
 * 定位 Web（720 高）在 Stack 里仍把弹窗撑成大半屏高卡（用户：「这个页面
 * 不能做下一点嘛」）。改 Column 后 Web 仍是 position 绝对定位的直接子
 * 节点（位置/尺寸/透明/手势/常驻挂载/控制器持有逐项不变），但在 Column
 * 里不参与定尺，弹窗高度回到表单本身；呈现改由调用方 Controller 贴底
 * （DialogAlignment.Bottom + width 100%，与 + 号底表同口径，r439 的
 * Center 口径撤销）。不用 overlay 挂 Web：SDK 文档明示 CustomBuilder 型
 * overlay 内容会在页面刷新时销毁重建，与 r315 的常驻 Web 要求冲突。
 * onParse 返回 true 表示解析成功——弹窗自关，调用方在 onDismiss 里接棒打开结果弹窗；
 * 返回 false 表示失败（错误 toast 由调用方弹），弹窗保持打开、忙碌态复位，让用户改链接重试。
 * r313：抖音走隐藏 Web 提取——弹窗出现时把 extractDouyinViaWeb 通过 registerWebExtractor
 * 交给调用方；调用方分流到抖音时先跟跳短链，再调这个提取函数，弹窗内挂一个看不见的
 * Web（真尺寸、透明、不接手势——1x1 小尺寸下 ArkWeb 渲染器起不来，BrowserLite r238 教训）
 * 把分享页跑起来，轮询 DOM 读 video / img 地址，成功后照旧走 onParse 的成功通道。
 * r315：Web 改常驻挂载 + 单控制器长期持有，加载时序对齐 NavWebFetcher（见文件头）。
 */
@Component
export struct ShareParsePanel {
  /** r491：调用方预填文案（外部分享分流带进来的链接原文）；非空时以它为准、
   * 不再读剪贴板预填（见 aboutToAppear） */
  initialText: string = '';
  /** r751：预填后自动解析（外部分享/平台链接转入时） */
  autoParse: boolean = false;
  /** 嵌入新建下载弹窗时为 true：不渲染自己的标题/输入框（宿主链接输入框
   * 全程挂载、焦点不转移，键盘不自动收起也不自动弹出，用户手动控制），
   * 只留隐藏 Web + 解析钮；成功经 onRequestClose 通知宿主切候选段 */
  embedded: boolean = false;
  /** 嵌入形态的受控链接文本（宿主输入框当前值，失败改链接后重试用新值） */
  @Watch('onEmbeddedTextChanged') @Prop embeddedText: string = '';
  /** r758：常驻宿主形态（HomeTab 根层隐藏挂载，只承载 YouTube 录制 Web，不渲染表单） */
  hostOnly: boolean = false;
  private hostYtFn: ShareWebExtractor | null = null;
  /** r758：录制任务卡已建通知（调用方关解析弹窗） */
  onYtRecordingStarted: () => void = () => {};
  /** 解析成功请求关闭/切段（独立弹窗=关窗，嵌入=宿主切候选段） */
  onRequestClose: () => void = () => {};
  /** r771：点取消关窗（嵌入=关宿主弹窗；宿主必须显式接线） */
  onCancelRequest: () => void = () => {};
  private autoParseTried: boolean = false;
  onParse: (text: string) => Promise<boolean> = async (text: string): Promise<boolean> => false;
  /** r313：弹窗把自己的 Web 提取函数注册给调用方（入参是跟跳后的最终分享地址） */
  registerWebExtractor: (fn: (url: string, quality?: number, estSize?: number,
    traceId?: string) => Promise<ShareParseResult>) => void = () => {};
  /** r498：小红书 Web 提取函数注册（入参是跟跳后的落点页地址），与抖音提取器并列 */
  registerXhsWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => void = () => {};
  /** r506：HomeTab 在弹窗打开时把推特 Web 提取函数注册进来（syndication 落墓碑 / 404 时兜底用） */
  registerTwWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => void = () => {};
  /** r605：HomeTab 把 YouTube 年龄门 Web 提取函数注册进来（HTTP 轨失败时兜底，带浏览器登录态） */
  registerYtWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => void = () => {};
  onDismiss: () => void = () => {};
  @State localText: string = '';
  /** r505：本次打开是否已发起剪贴板预填（只发起一次；r507 起首次读空内部重试一次，见 prefillFromClipboard） */
  private clipboardPrefillTried: boolean = false;
  private clipboardPrefillTimer: number = -1;
  private clipboardPrefillDisposed: boolean = false;
  @State parsing: boolean = false;
  /** 开始解析自动收键盘（官方 TextInputController.stopEditing） */
  private parseInputController: TextInputController = new TextInputController();
  /** r313：抖音提取中才为 true（r315 起 Web 常驻挂载，此标志只表提取状态） */
  @State webActive: boolean = false;
  /**
   * r315：控制器只建一个、弹窗生命周期内长期持有（对齐 NavWebFetcher 的常驻控制器）；
   * 不再每次提取换新——换控制器 + 条件挂载正是 r313/r314 导航被吞的时序组合。
   */
  private webController: webview.WebviewController = new webview.WebviewController();
  /** r315：控制器已挂载（onControllerAttached 已回） */
  private webAttached: boolean = false;
  /** r315：本次提取的目标分享地址（提取入口存下，导航与安全网重发都用它） */
  private webTargetUrl: string = '';
  /** r315：本次提取的目标导航是否已发出 */
  private webLoadIssued: boolean = false;
  /** r315：安全网是否已重发过一次导航（最多重发一次） */
  private webReloadIssued: boolean = false;
  /** r316：本次提取是否已落过一行 scheme 跳转忽略日志（-302 可能连发，只记第一次） */
  private webSchemeJumpLogged: boolean = false;
  /**
   * r317：页面类型（按 Web 当前地址认：/share/video/ → video、/share/note/ → note、
   * 其余 http 地址 → unknown）。视频页永不走图文收尾——r316 真机上微信页的播放器
   * 要点封面才建 <video>，封面图被图文判定抢先收下，视频作品误下成封面 webp。
   */
  private webPageType: string = 'unknown';
  /** r317：pageType 是否已落过日志（只记第一次从 http 地址认出的类型） */
  private webPageTypeLogged: boolean = false;
  /** r317：视频页内容已加载、却连续无 video 元素的轮数（满 2 轮模拟点一次） */
  private webNoVideoStreak: number = 0;
  /** r317：本次提取是否已模拟点击过（至多一次） */
  private webTapIssued: boolean = false;
  /** r318：本次提取是否已落过一行导航拦截日志（只记第一次被拦的 scheme） */
  private webNavBlockedLogged: boolean = false;
  /** r318：上一轮轮询读到的 DOM 全量图集（与本轮逐项比，判图集是否已稳定） */
  private webPrevImgsAll: string[] = [];
  /** r318：本次提取是否已落过一行 imgsAll 首图日志（只记第一次非空） */
  private webImgsAllFirstLogged: boolean = false;
  /** r319：上一轮轮询读到的文档 HTML 长度（与图集一起判稳定——页面还在长就不算稳） */
  private webPrevHtmlLen: number = -999;
  /** r319：本次提取见过的最大 imgsAll 快照（15 秒还没稳住时用它兜底收尾） */
  private webBestImgsAll: string[] = [];
  /** r326：与 webBestImgsAll 同轮捕获的赢家结构指纹（最佳快照收尾时 domfp 用它，与赢家同源） */
  private webBestFps: string[] = [];
  /** r327：本次提取见过的最大结构过滤丢弃数（脚本每轮回传本轮口径，取最大，收尾时落一行） */
  private webStructDropMax: number = 0;
  /** r328：本次提取见过的最大脚本数据过滤丢弃数（脚本每轮回传本轮口径，取最大，收尾时落一行） */
  private webScriptDropMax: number = 0;
  /** r328：最后一轮轮询的脚本图片 id 集合大小（双稳收尾时 scriptids 日志的 n 用它） */
  private webScriptIdsLast: number = 0;
  /** r328：与 webBestImgsAll 同轮捕获的脚本数据过滤丢弃数（最佳快照收尾时 scriptids 用它） */
  private webBestScriptDrop: number = 0;
  /** r328：与 webBestImgsAll 同轮捕获的脚本图片 id 集合大小（最佳快照收尾时 scriptids 用它） */
  private webBestScriptIds: number = 0;
  /** r319：本次收尾是否走了最佳快照兜底（settle 日志在这种情况下加 best=1 标记） */
  private webSettleBest: boolean = false;
  /** r332：图文收尾时给 settle 行带的 loaded 备注（' loaded=<已加载数>/<ia 数>'，非图文收尾为空） */
  private webSettleLoadedNote: string = '';
  /** r325：本次提取见过的最大「其他作品跳过」数（脚本每轮回传本轮扫描口径，取最大当全程数，收尾时落一行） */
  private webOtherWorkSkip: number = 0;
  /** r338：本次提取最后一次 http pageEnd 的地址（收尾时抠作品 id 给 cleanapi 用，提取入口清空） */
  private webLastPageEndUrl: string = '';
  /** r925：本次抖音提取的观测 traceId（会话层传入，纯日志） */
  private webTraceId: string = '';
  /** r338：本次提取是否已跑过 cleanapi 换图（每次提取至多一次） */
  private webCleanApiDone: boolean = false;
  /** 593残余(2763)：cleanapi 会话代次+在途请求+待拒绝回调——关弹窗可取消请求，
   * 迟到响应按代次丢弃、不再兑现已退出弹窗 */
  private webCleanApiGen: number = 0;
  private webCleanApiRequest: http.HttpRequest | null = null;
  private webPendingReject: ((e: Error) => void) | null = null;
  /** r496：目标地址本身就是视频作品（路径带 /video/）——与 pageType / video
   * 元素共同决定是否走 12 秒渲染等待上限（图文轨不走，见 pollDouyinWeb 末尾） */
  private webExpectVideo: boolean = false;
  /** r496：render hit 定性日志是否已落（每次提取至多一行） */
  private webRenderHitLogged: boolean = false;
  /** r496：页面错误标记连续命中的轮数（满 2 轮才按页错收尾，防加载中一闪而过的误判） */
  private webErrorStreak: number = 0;
  /** r637：本次提取是否已因墙页自动重载过一次（最多一次，防无限重载；总时限仍受 webStartAt 约束） */
  private webWallRetried: boolean = false;
  /** r621：导航代次——重载/切桌面页时递增，在途轮询回包代次对不上即丢弃（旧 DOM 不误判） */
  private webNavGen: number = 0;
  /** r621：重载/切页后等新页面 onPageEnd 期间为 true，轮询暂停检测（8 秒兜底放行防挂死） */
  private webAwaitPageEnd: boolean = false;
  /** r621：本次重载/切页导航发出时刻（等 pageEnd 兜底计时） */
  private webNavIssuedAt: number = 0;
  /** r621：当前阶段（首载/重载/桌面页）起始时刻，图文稳定/视频上限等阶段门槛按它算 */
  private webPhaseStartAt: number = 0;
  /** r621：本次提取是否已切过桌面 UA 详情页兜底（至多一次，之后失败走 cleanapi） */
  private webDesktopTried: boolean = false;
  /** r621：当前是否在桌面详情页阶段 */
  private webDesktopMode: boolean = false;
  /** r621：阶梯管道重试计数（墙页重载/切桌面页各 +1，结构化日志用） */
  private webRetryCount: number = 0;
  /** r621：墙页延迟重载定时器（等 1000ms 再真重载，期间轮询被 await 挡住） */
  private webNavTimer: number = -1;
  /** r621：图文图集连续稳定轮数（满 2 才收尾，防半成品 DOM 误判） */
  private webStableStreak: number = 0;
  /** r623：slides/note 视频元素已挂载但直链未到时是否已多等一轮（仅图集类、至多一轮） */
  private webGalleryPendingWaited: boolean = false;
  /** r496：最近一轮读到的页面可见文本（渲染超时失败时若带错误标记，报错带它） */
  private webPageTextLast: string = '';
  private webResolve: ((r: ShareParseResult) => void) | null = null;
  private webReject: ((e: Error) => void) | null = null;
  private webSettled: boolean = true;
  private webStartAt: number = 0;
  private pollTimer: number = -1;
  private deadlineTimer: number = -1;
  /** r314 诊断：本次提取已完成的轮询次数（只数解出数据的轮） */
  private pollCount: number = 0;
  /**
   * r498：小红书 Web 渲染提取的独立状态——与抖音 web* 字段互不相干，
   * 共用同一个常驻 Web / 控制器；弹窗一次只解析一个链接，两轨不会同时跑。
   */
  private xhsSettled: boolean = true;
  private xhsExtractGen: number = 0;
  private xhsDeadlineGen: number = 0;
  private xhsFirstRenderAt: number = 0;
  private xhsSoftLimitMs: number = 12000;
  private xhsResolve: ((r: ShareParseResult) => void) | null = null;
  private xhsReject: ((e: Error) => void) | null = null;
  private xhsStartAt: number = 0;
  /** 本次提取的目标落点地址（导航与安全网重发都用它） */
  private xhsTargetUrl: string = '';
  /** 本次提取的目标导航是否已发出 */
  private xhsLoadIssued: boolean = false;
  /** 安全网是否已重发过一次导航（最多一次） */
  private xhsReloadIssued: boolean = false;
  /** 本次提取是否已落过一行 scheme 跳转忽略日志 */
  private xhsSchemeJumpLogged: boolean = false;
  private xhsPollTimer: number = -1;
  private xhsDeadlineTimer: number = -1;
  /** 本次提取已完成的轮询次数（只数解出数据的轮） */
  private xhsPollCount: number = 0;
  /** 本次提取是否见过真内容（htmlLen 涨过 2000）——超时定性分 no-render / no-media 用 */
  private xhsSawRender: boolean = false;
  /** render hit 定性日志是否已落（每次提取至多一行） */
  private xhsRenderHitLogged: boolean = false;
  /** 页面错误标记连续命中的轮数（满 2 轮才按页错收尾） */
  private xhsErrorStreak: number = 0;
  /** 最近一轮读到的页面可见文本 */
  private xhsPageTextLast: string = '';
  /** 上一轮过滤后图片地址的拼接签名（判图集稳定用） */
  private xhsPrevKeptKey: string = '';
  /** 视频笔记内容已加载却连续无 video 元素的轮数（满 2 轮模拟点一次） */
  private xhsNoVideoStreak: number = 0;
  /** 本次提取是否已模拟点击过（至多一次） */
  private xhsTapIssued: boolean = false;
  /** 12 秒到点以最佳图集收尾时为 true（settle 日志加 best=1 标记） */
  private xhsSettleBest: boolean = false;
  // ---- r506 推特 Web 轨状态（与小红书轨同构；三轨共用同一 Web，同一时刻只有一轨在跑） ----
  /** 是否已收尾（初值 true 表示未在跑，防回调误触发） */
  private twSettled: boolean = true;
  private twExtractGen: number = 0;
  private twResolve: ((r: ShareParseResult) => void) | null = null;
  private twReject: ((e: Error) => void) | null = null;
  private twStartAt: number = 0;
  /** 本次要提取的推文页地址（规范形态，见 ShareParser.twitterPageUrl） */
  private twTargetUrl: string = '';
  private twLoadIssued: boolean = false;
  private twReloadIssued: boolean = false;
  private twSchemeJumpLogged: boolean = false;
  private twPollTimer: number = -1;
  private twDeadlineTimer: number = -1;
  private twPollCount: number = 0;
  /** 轮询中见过实质渲染（htmlLen > 2000） */
  private twSawRender: boolean = false;
  /** 定性行是否已落过（每轮提取只落一行） */
  private twRenderHitLogged: boolean = false;
  /** 敏感内容确认钮是否已成功点过（脚本回 clicked 后置位，之后不再发） */
  private twRevealClicked: boolean = false;
  /** r642：上次 reveal 点击时刻（gate 仍盖着时隔 3 秒允许重试展开） */
  private twRevealLastAt: number = 0;
  /** r642：本轮是否处于 gate 单图疑似封面深探（硬截止据此拒绝单图快照） */
  private twGateSuspect: boolean = false;
  /** r507：确认钮点击脚本是否已发出未回（在途时不重复发；回 none 清掉、下轮重试） */
  private twRevealInFlight: boolean = false;
  /** 上一帧的 gate 值（镜像当前帧，变化才落日志；硬截止收尾时按它定性） */
  private twGateLogged: string = '';
  /** 页面自渲染错误文案连续命中轮数（连续两轮才判页错） */
  private twErrorStreak: number = 0;
  /** r509：auth=logged-out 连续成立轮数（非 out 的帧立即清零；连 3 轮触发登录墙提前收尾判定） */
  private twLoggedOutStreak: number = 0;
  /** 最近一轮页面可见文本（页错收尾时落一行原文定性） */
  private twPageTextLast: string = '';
  /** 上一轮候选地址签名（连续两轮一致且已过 2.5 秒判稳定，防图片还没加载完就收尾） */
  private twPrevKey: string = '';
  /** 12 秒上限到时用的最佳快照（组装出过结果的最后一版） */
  private twBestResult: ShareParseResult | null = null;
  /** 上限按最佳快照收尾时置真（settle 日志打 best=1） */
  private twSettleBest: boolean = false;
  // ---- r605 YouTube 年龄门 Web 轨状态（与前四轨共用同一 Web / 控制器，同一时刻只一轨在跑） ----
  private ytSettled: boolean = true;
  private ytExtractGen: number = 0;
  private ytMseFirstSeenAt: number = 0;
  private ytSabrTrackMimes: Map<string, string> = new Map<string, string>();
  private ytSabrPendingBatch: number = -1;
  private ytSabrPendingDoneParts: Set<number> = new Set<number>();
  private ytSabrGen: number = 0;
  private ytSabrFinalizing: boolean = false;
  private ytSabrDrainPromise: Promise<void> | null = null;
  private ytSabrOverflow: boolean = false;
  private ytSabrRegisterNote: string = '';
  private ytSabrHardTimer: number = -1;
  private ytSabrTitle: string = '';
  private ytSabrFinalizePaths: Set<string> = new Set<string>();
  private ytSabrIncomplete: boolean = false;
  private ytResolve: ((r: ShareParseResult) => void) | null = null;
  private ytReject: ((e: Error) => void) | null = null;
  private ytStartAt: number = 0;
  private ytTargetUrl: string = '';
  private ytLoadIssued: boolean = false;
  private ytReloadIssued: boolean = false;
  private ytPollTimer: number = -1;
  private ytDeadlineTimer: number = -1;
  private ytPollCount: number = 0;
  private ytSawData: boolean = false;
  private ytHitLogged: boolean = false;
  /** r611：MSE 探针日志节流——分片数变化时打一行，避免每轮刷屏 */
  private ytMseLoggedN: number = -1;
  /** r756：录制画质日志去重（变化才打一行） */
  private ytLastQuality: string = '';
  /** r612：SABR 分片录制状态。cap>=阈值时把分片取回落盘，验证拼接合法性（不登记相册） */
  private ytSabrRecording: boolean = false;
  private ytSabrDrained: boolean = false;
  /** r618：一旦见过 MSE 分片就锁定 SABR 场景（持久，跨轮），封死 video-src 抢跑 */
  private ytSawMse: boolean = false;
  private ytSabrVideoPath: string = '';
  private ytSabrAudioPath: string = '';
  private ytSabrChunkTotal: number = 0;
  private ytSabrFileFd: number = -1;
  private ytSabrPass: number = 0;
  // ---- r615：边播边录到片尾的增量录制状态 ----
  /** 增量录制：各轨的持久 fd / 累计字节 / 路径；边播边追加，播完再合成 */
  private ytSabrTrackFds: Map<string, number> = new Map<string, number>();
  private ytSabrTrackBytes: Map<string, number> = new Map<string, number>();
  private ytSabrTrackPaths: Map<string, string> = new Map<string, string>();
  /** r762：true=合成失败保留原始轨文件待重试合成，cleanup 不删保留集内轨 */
  private ytSabrKeepTracks: boolean = false;
  private ytSabrKeepTrackPaths: Set<string> = new Set<string>();
  /** r762：补合成进行中（挡轮询/导航与新录制并发） */
  private ytSabrResuming: boolean = false;
  /** 已 drain 的分片序号游标（JS 侧 __sabDrainIdx 的端侧镜像，防重复追加） */
  private ytSabrDrainIdx: number = 0;
  /** r615：增量 drain 防重入（async 未被 poll await，700ms 一轮可能重叠） */
  private ytSabrDraining: boolean = false;
  /** 看门狗：本轮 drain 启动时刻(ms) 与启动代次（旧 promise 的 finally 不得清掉重建后的新锁） */
  private ytSabrDrainStartAt: number = 0;
  private ytSabrDrainGen: number = 0;
  /** 看门狗进度时刻：每批落盘/ACK 后刷新；无进展超阈值才强制解锁，防误杀长 drain */
  private ytSabrDrainProgressAt: number = 0;
  /** r759：用户所选录制档位高度（锁档用） */
  private ytRecordQuality: number = 1080;
  /** r767：选档预估总大小（固定总大小，不按进度反推漂移） */
  private ytRecordEstSize: number = 0;
  private ytSabrWatchdogLogAt: number = 0;
  /** r758：录制任务卡 id（空=未建卡，走旧弹窗口径） */
  private ytSabrTaskId: string = '';
  /** 播放进度：上次分片数、连续无增长轮数、录制开始时刻、上次进度日志时刻 */
  private ytSabrLastCap: number = 0;
  private ytSabrStallRounds: number = 0;
  private ytSabrRecStart: number = 0;
  private ytSabrLastProgressLog: number = 0;
  /** 弹窗进度文案：录制中 cur/dur 秒（百分比）；@Builder 按值传参不刷新，文案必须在 build 内直接读本 @State */
  @State ytSabrProgressText: string = '';
  /** 视频总时长(秒)/当前进度(秒)，来自 <video>，用于判定片尾 */
  private ytVideoDuration: number = 0;
  private ytVideoCurrent: number = 0;
  private ytVideoBufferedEnd: number = 0;
  private ytVideoEnded: boolean = false;
  /** r616：cur 推进检测——分片停滞但 cur 仍在涨 = 播放器在消化缓冲，SABR 稍后会补片，不该判 stalled */
  private ytLastCur: number = 0;
  private ytCurStallRounds: number = 0;
  /** 保守恢复分类型节流时间戳（各自 ≥5s，防刷屏） */
  private ytCurBoostAt: number = 0;
  private ytCurNudgeAt: number = 0;
  /** r759：缓冲耗尽前跳状态（60s 墙：buffered 耗尽后小步 seek 逼 SABR 请求下一批） */
  private ytCurExhaustSeekAt: number = 0;
  private ytCurExhaustFail: number = 0;
  private ytCurSeekDrainIdx: number = -1;
  private ytCurExhaustOff: boolean = false;
  /** r760：大步前跳跳过未缓冲区间=内容有空洞，收尾标不完整（GPT P1） */
  private ytCurSeekGap: boolean = false;
  /** r761：分段重载续录状态（60s 墙 seek 被拒且崩播放器，改带 t 参数重载续录） */
  private ytSabrPassStartBufEnd: number = 0;
  /** r764：连续短推进计数（单段 advanced<20 不再永久熔断，连续2次才停） */
  private ytCurShortAdvCount: number = 0;
  /** r764：熔断时 bufEnd 快照，熔断后涨>=20s 自愈恢复 */
  private ytCurExhaustBufEnd: number = 0;
  /** r764：paused 助推次数上限，超限强制分段重载防饿死（GPT P1） */
  private ytCurPausedBoostCount: number = 0;
  /** r768：SABR 录制后台保活持有标志（AVSession+audioPlayback，settle 统一释放防重复） */
  private ytSabrKeepAliveHeld: boolean = false;
  /** r772：录制检查点清单已写标记（stamp|taskId，防每轮 drain 重写） */
  private ytSabrCheckpointKey: string = '';
  /** r768：paused 助推时 bufEnd 快照，缓冲仍推进则不误重载倒退 */
  private ytPausedBufEndSnapshot: number = -1;
  /** r768：录制进度单调地板（按 max(cur,bufEnd) 显示，后台 cur 冻结不显不动/不倒退） */
  private ytSabrShownRatioFloor: number = 0;
  private ytSabrLastReloadAt: number = 0;
  private ytSabrDrainIdxOffset: number = 0;
  private ytSabrPassInitDone: Set<string> = new Set<string>();
  /** r763：接缝去重——重载提前5s重叠，drain按cluster时间戳丢重叠段，防每段丢约1s */
  private ytSabrSeamMs: number = 0;
  private ytSabrSeamPending: Map<string, Uint8Array> = new Map<string, Uint8Array>();
  private ytSabrSeamDone: Set<string> = new Set<string>();
  private ytSabrSeamDropped: Map<string, number> = new Map<string, number>();
  /** r763：各轨 TimestampScale(ns)，默认1ms；init段解析，cluster ts换算用 */
  private ytSabrTsScale: Map<string, number> = new Map<string, number>();
  /** r620：seek 驱动累计次数，来自注入脚本 window.__sabSeekCount */
  private ytSabrSeekCount: number = 0;
  /** r621：SABR 网络诊断——播放器向端点发出的 XHR/fetch 次数与最近时刻 */
  private ytSabNetXhr: number = 0;
  private ytSabNetFetch: number = 0;
  private ytSabNetLastXhr: number = 0;
  private ytSabNetLastFetch: number = 0;
  private ytSabrLastMseN: number = 0;
  private ytSabNetHost: string = '';
  private ytSabNetDiag: string = '';
  private ytVideoHint: string = '';
  private ytVideoPaused: boolean = true;
  /**
   * r499：实况 / 混合笔记待组装的视频直链——视频已命中但同轮还有静图
   * （kept>=2，或 kept==1 且与 poster 不同源判真照片）时先记在这里，
   * 等图片组稳定（或 12 秒上限）再与静图一起组装混合候选收尾。
   */
  private xhsPendingVideoUrl: string = '';
  /** 待组装视频是否来自 perf 旁路（元素直链出现时优先替换它） */
  private xhsPendingFromPerf: boolean = false;
  /**
   * r500：已进入实况收集态（视频命中且同轮有静图，判定见 pollXhsWeb）。
   * 与 xhsPendingVideoUrl 的分工：后者只记第一个命中的视频地址（上限
   * 兜底降级纯视频时用），整组视频在 xhsLiveVideos 里。
   */
  private xhsPendingMixed: boolean = false;
  /** r500：收集到的整组实况视频（按收集顺序≈slide 顺序，按去掉查询串的路径键去重） */
  private xhsLiveVideos: string[] = [];
  /** r500：与 xhsLiveVideos 平行——该条是否来自 perf 旁路（元素直链晚到时替换成元素版） */
  private xhsLiveVideoFromPerf: boolean[] = [];
  /** r501：与 xhsLiveVideos 平行——该条是否来自内存探针（页面全局状态对象） */
  private xhsLiveVideoFromState: boolean[] = [];
  /** r500：收集是否结束（拿满预期数 / 翻页无新增 / 轮数耗尽），混合稳定收尾要等它 */
  private xhsCollectDone: boolean = false;
  /** r500：已执行的翻页次数 */
  private xhsPageTurns: number = 0;
  /** r500：最近一次翻页发生在哪一轮轮询（-1 表示没有在途翻页） */
  private xhsTurnPollMark: number = -1;
  /** r500：翻页那一刻已收集的视频数（判这页翻得值不值） */
  private xhsVideosAtTurn: number = 0;
  /** r500：在途翻页后是否已补点过一次（唤醒新 slide 的播放器） */
  private xhsTurnTapped: boolean = false;

  private onEmbeddedTextChanged(): void {
    if (this.embedded && !this.parsing) {
      this.localText = this.embeddedText;
    }
  }

  aboutToAppear(): void {
    if (this.hostOnly) {
      this.hostYtFn = (url: string, quality?: number, estSize?: number): Promise<ShareParseResult> => this.extractYtViaWeb(url, quality ?? 1080, estSize ?? 0);
      this.registerYtWebExtractor(this.hostYtFn);
      return;
    }
    this.registerWebExtractor((url: string, _q?: number, _e?: number,
      traceId?: string): Promise<ShareParseResult> => this.extractDouyinViaWeb(url, traceId ?? ''));
    this.registerXhsWebExtractor((url: string): Promise<ShareParseResult> => this.extractXhsViaWeb(url));
    this.registerTwWebExtractor((url: string): Promise<ShareParseResult> => this.extractTwViaWeb(url));
    this.registerYtWebExtractor((url: string, quality?: number, estSize?: number): Promise<ShareParseResult> => this.extractYtViaWeb(url, quality ?? 1080, estSize ?? 0));
    // 独立形态输入框 defaultFocus 打开自动弹键盘（autoParse 除外）；
    // 嵌入形态宿主链接框已获焦，切段不转移焦点。
    if (this.embedded && this.embeddedText.length > 0) {
      this.localText = this.embeddedText;
    }
    // r491：调用方给了预填文案（外部分享）就直接用，不读剪贴板
    if (this.initialText.length > 0) {
      this.localText = this.initialText;
      if (this.autoParse && !this.autoParseTried) {
        this.autoParseTried = true;
        this.submitParse();
      }
      return;
    }
    this.prefillFromClipboard();
  }

  /** r436 追改 2：弹窗出现时读系统剪贴板预填（初版是含 http(s) 链接就把
   * 整段文案照填）。r505 改口径：剪贴板文本先过 ShareParser.extractShareUrl
   * 抠链接、detectPlatform 认平台，认出支持平台（抖音 / 小红书 / YouTube /
   * 推特）才把链接本身预填进输入框；认不出就不填。只预填、不自动解析。
   * 读法与 HomeTab 的 checkClipboard 同一路（@ohos.pasteboard：
   * getSystemPasteboard().getData() → getPrimaryText()）。本次打开只读
   * 一次；输入已有内容（打开时与异步读回时各查一次）、调用方 initialText
   * 预填（aboutToAppear 已先行返回、根本不进本函数）都不覆盖。每条出路
   * 落一行日志便于真机定性：成功 `ParseDialog clipboard prefill
   * platform=<x>`（xhs 记 xiaohongshu，与 ShareParse 定性日志同口径），
   * 跳过 `ParseDialog clipboard prefill skip reason=<empty|no-link|
   * has-text>`（empty = 没读到 / 读失败，no-link = 读到了但没认出平台
   * 链接，has-text = 输入框已有内容）；界面上一律静默，不弹 toast。
   * r507：真机两次打开都是 skip reason=empty（用户确有复制动作），疑
   * 弹窗 aboutToAppear 时窗口还没完全聚焦、剪贴板读空——首次读到
   * empty 隔 600ms 重试一次（同一次打开最多读两次），首读空落
   * `prefill retry reason=empty attempt=1`、次读仍空落 skip 时带
   * attempt=2，两次结果都有据可查；has-text / no-link 不重试。 */
  /** 解析轮次令牌：取消/超时后递增，迟到结果不再关窗/弹错 */
  private parseToken: number = 0;

  private ytFormatProgressText(): string {
    const dur: number = this.ytVideoDuration;
    const cur: number = this.ytVideoCurrent;
    if (!Number.isFinite(dur) || !Number.isFinite(cur) || dur <= 0) {
      return `录制中 ${cur.toFixed(1)}/0.0 秒（0%）`;
    }
    const c: number = Math.max(0, Math.min(cur, dur));
    return `录制中 ${c.toFixed(1)}/${dur.toFixed(1)} 秒（${Math.round(c * 100 / dur)}%）`;
  }

  private clearYtSabrProgressText(): void {
    if (this.ytSabrProgressText.length > 0) {
      this.ytSabrProgressText = '';
    }
  }

  /** 提交解析（593修复 5497：onParse 抛错/拒绝也复位 parsing；
   * 解析中再点 = 取消；全链路 45 秒总超时，各源串行等待不再无限挂起） */
  private async submitParse(): Promise<void> {
    if (this.parsing) {
      this.parseToken++;
      this.parsing = false;
      logInfo('分享解析已取消（用户点按取消）');
      promptAction.showToast({ message: '已取消解析' });
      return;
    }
    const text: string = this.localText.trim();
    if (text.length === 0) {
      promptAction.showToast({ message: '请先粘贴分享链接' });
      return;
    }
    // 开始解析：自动收起输入法，弹窗位置固定不跳变；
    // 失败改链接手动点输入框才再弹键盘。
    this.parseInputController.stopEditing();
    const token: number = ++this.parseToken;
    this.parsing = true;
    logInfo('分享解析提交（键盘已自动收起）');
    let timerId: number = -1;
    const parseStartAt: number = Date.now();
    const HARD_LIMIT_MS: number = 15 * 60 * 1000;
    const STEP_MS: number = 30 * 1000;
    // 45s 总超时；若录制中/合成中（ytSabrRecording 或 ytSabrDrained）则不判超时，每次续 30s，总硬上限 15 分钟
    const timeoutPromise: Promise<boolean> = new Promise<boolean>(
      (resolve: (value: boolean) => void) => {
        const arm: (ms: number) => void = (ms: number): void => {
          timerId = setTimeout((): void => {
            const elapsed: number = Date.now() - parseStartAt;
            const busy: boolean = ytSabrBusyGlobal || this.ytSabrRecording || this.ytSabrFinalizing;
            if (busy && elapsed < HARD_LIMIT_MS) {
              const step: number = Math.min(STEP_MS, HARD_LIMIT_MS - elapsed);
              logInfo(`分享解析总超时续期 +${Math.round(step / 1000)}s（录制/合成中，elapsed=${Math.round(elapsed / 1000)}s dur=${this.ytVideoDuration.toFixed(1)}s）`);
              arm(step);
              return;
            }
            resolve(false);
          }, ms);
        };
        arm(45000);
      });
    try {
      const raced: Promise<boolean> = Promise.race([
        this.onParse(text).then((ok: boolean): boolean => ok),
        timeoutPromise.then((): boolean => {
          throw new Error('解析超时，请检查网络后重试');
        })]);
      const ok: boolean = await raced;
      if (token !== this.parseToken) {
        return;
      }
      if (ok) {
        this.onRequestClose();
      }
    } catch (e) {
      if (token !== this.parseToken) {
        return;
      }
      const msg: string = (e as Error).message;
      logWarn(`分享解析未完成: ${msg}`);
      promptAction.showToast({ message: msg.length > 0 ? msg : '解析失败，请重试' });
    } finally {
      if (timerId >= 0) {
        clearTimeout(timerId);
      }
      if (token === this.parseToken) {
        this.parsing = false;
      }
    }
  }

  private prefillFromClipboard(): void {
    if (this.clipboardPrefillTried) {
      return;
    }
    this.clipboardPrefillTried = true;
    this.readClipboardForPrefill(1);
  }

  /** r507：预填的一次剪贴板读取（attempt 从 1 起；空读处理见 onPrefillEmpty） */
  private readClipboardForPrefill(attempt: number): void {
    if (this.localText.length > 0) {
      logInfo('ParseDialog clipboard prefill skip reason=has-text');
      return;
    }
    try {
      // r891：同 HomeTab 走官方权限流程（见 ClipboardReader）
      ClipboardReader.readLinkText(getContext(this) as common.UIAbilityContext)
        .then((text: string) => {
        if (this.localText.length > 0) {
          logInfo('ParseDialog clipboard prefill skip reason=has-text');
          return;
        }
        if (text.trim().length === 0) {
          this.onPrefillEmpty(attempt);
          return;
        }
        const url: string = ShareParser.extractShareUrl(text);
        const platform: string = url.length > 0 ? ShareParser.detectPlatform(url) : '';
        if (url.length === 0 || platform.length === 0) {
          logInfo('ParseDialog clipboard prefill skip reason=no-link');
          return;
        }
        this.localText = url;
        const shown: string = platform === 'xhs' ? 'xiaohongshu' : platform;
        logInfo(`ParseDialog clipboard prefill platform=${shown}`);
      }).catch(() => {
        this.onPrefillEmpty(attempt);
      });
    } catch (e) {
      this.onPrefillEmpty(attempt);
    }
  }

  /** r507：读到空（或读失败）：第一次隔 600ms 重试，第二次按原口径落 skip（带 attempt 数） */
  private onPrefillEmpty(attempt: number): void {
    if (attempt < 2 && !this.clipboardPrefillDisposed) {
      logInfo(`ParseDialog clipboard prefill retry reason=empty attempt=${attempt}`);
      this.clipboardPrefillTimer = setTimeout(() => {
        this.clipboardPrefillTimer = -1;
        if (!this.clipboardPrefillDisposed) {
          this.readClipboardForPrefill(attempt + 1);
        }
      }, 600);
    } else {
      logInfo(`ParseDialog clipboard prefill skip reason=empty attempt=${attempt}`);
    }
  }

  aboutToDisappear(): void {
    if (this.hostOnly) {
      unregisterHostYtExtractor(this.hostYtFn);
    }
    this.clipboardPrefillDisposed = true;
    if (this.clipboardPrefillTimer >= 0) {
      clearTimeout(this.clipboardPrefillTimer);
      this.clipboardPrefillTimer = -1;
    }
    // 593残余(2763)：cleanapi 在途请求随关弹窗取消，待拒绝回调静默兑现
    this.webCleanApiGen++;
    if (this.webCleanApiRequest !== null) {
      try {
        this.webCleanApiRequest.destroy();
      } catch (e) {
        // 请求已结束
      }
      this.webCleanApiRequest = null;
    }
    if (this.webPendingReject !== null) {
      const pendingReject: (e: Error) => void = this.webPendingReject;
      this.webPendingReject = null;
      pendingReject(new Error(''));
    }
    this.closeSabrTrackFds();
    // 解析中被点外侧关掉：先把提取收尾（静默拒绝，调用方不弹 toast），再走原 onDismiss
    if (!this.webSettled) {
      this.settleDouyinWeb(null, new Error(''), 'dialog-closed');
    }
    if (!this.xhsSettled) {
      this.settleXhsWeb(null, new Error(''), 'dialog-closed');
    }
    if (!this.twSettled) {
      this.settleTwWeb(null, new Error(''), 'dialog-closed');
    }
    if (!this.ytSettled) {
      this.settleYtWeb(null, new Error(''), 'dialog-closed');
    }
    this.onDismiss();
  }

  /**
   * r313：抖音 Web 提取入口。让隐藏 Web 加载分享页，800ms 一轮询 DOM，
   * 25 秒超时；成功 resolve 结果、失败 reject 带提示文案的 Error，都经 settleDouyinWeb 收尾。
   * r496：轮询改 500ms；视频轨另有 12 秒渲染等待上限（收尾判定在
   * pollDouyinWeb 末尾），25 秒只剩图文轨的总截止。
   * r315：入口只登记目标并调 tryStartDouyinLoad 发导航——控制器早在弹窗打开时就已
   * 挂载就绪（常驻 Web），这里发 loadUrl 与 NavWebFetcher.fetchText 的发法一致：
   * 在 attach 回调之外、对已完成初始空白页加载的控制器按需导航。
   */
  private extractDouyinViaWeb(url: string, traceId: string = ''): Promise<ShareParseResult> {
    return new Promise<ShareParseResult>((resolve: (r: ShareParseResult) => void,
      reject: (e: Error) => void) => {
      this.webSettled = false;
      this.webResolve = resolve;
      this.webReject = reject;
      this.webStartAt = Date.now();
      this.webTargetUrl = url;
      this.webTraceId = traceId;
      this.webLoadIssued = false;
      this.webReloadIssued = false;
      this.webSchemeJumpLogged = false;
      this.webPageType = spDouyinPageType(url).length > 0 ? spDouyinPageType(url) : 'unknown';
      this.webPageTypeLogged = false;
      this.webNoVideoStreak = 0;
      this.webTapIssued = false;
      this.webNavBlockedLogged = false;
      this.webPrevImgsAll = [];
      this.webImgsAllFirstLogged = false;
      this.webPrevHtmlLen = -999;
      this.webBestImgsAll = [];
      this.webBestFps = [];
      this.webStructDropMax = 0;
      this.webScriptDropMax = 0;
      this.webScriptIdsLast = 0;
      this.webBestScriptDrop = 0;
      this.webBestScriptIds = 0;
      this.webSettleBest = false;
      this.webSettleLoadedNote = '';
      this.webOtherWorkSkip = 0;
      this.webLastPageEndUrl = '';
      this.webCleanApiDone = false;
      this.webExpectVideo = this.webPageType === 'video';
      this.webRenderHitLogged = false;
      this.webErrorStreak = 0;
      this.webPageTextLast = '';
      this.webWallRetried = false;
      this.webNavGen++;
      this.webAwaitPageEnd = false;
      this.webNavIssuedAt = 0;
      this.webPhaseStartAt = this.webStartAt;
      this.webDesktopTried = false;
      this.webDesktopMode = false;
      this.webRetryCount = 0;
      this.webStableStreak = 0;
      this.webGalleryPendingWaited = false;
      if (this.webNavTimer >= 0) {
        clearTimeout(this.webNavTimer);
        this.webNavTimer = -1;
      }
      this.webActive = true;
      this.pollCount = 0;
      // r498：提取 Web 与小红书轨共用，UA 可能被小红书提取改成桌面口径——
      // 这里显式设回微信 UA（与挂载时设的是同一个值，抖音行为不变）。
      try {
        this.webController.setCustomUserAgent(DOUYIN_WEB_UA);
      } catch (e) {
        logWarn(`抖音解析 Web 设置 UA 失败: ${(e as Error).message}`);
      }
      logInfo(`ShareParseWeb start stage=wechat_mobile retry=0 url=${url} id=${spDouyinId(url)} ua=wechat`);
      logInfo(`[r925] douyin trace=${this.webTraceId} stage=web-start pageType=${this.webPageType}`);
      this.tryStartDouyinLoad();
      this.pollTimer = setInterval(() => {
        this.pollDouyinWeb();
      }, 500);
      this.deadlineTimer = setTimeout(() => {
        this.settleDouyinWeb(null, new Error(this.douyinFailMessage()), 'timeout');
      }, 25000);
    });
  }

  /**
   * r315：发出目标导航（只发一次）。控制器还没挂上时先等——onControllerAttached
   * 里会再调本函数补发；正常路径下弹窗打开在先、提取在后，走到这里控制器已就绪，
   * 与 NavWebFetcher 一样是在 attach 之后按需 loadUrl，不与初始 about:blank 相撞。
   */
  private tryStartDouyinLoad(): void {
    if (this.webSettled || this.webLoadIssued || this.webTargetUrl.length === 0) {
      return;
    }
    if (!this.webAttached) {
      return;
    }
    this.webLoadIssued = true;
    try {
      this.webController.loadUrl(this.webTargetUrl);
    } catch (e) {
      logWarn(`抖音解析 Web 加载失败: ${(e as Error).message}`);
    }
  }

  /**
   * r621：重置一轮阶段判定状态（墙页重载/切桌面页共用）——错误 streak、冻结
   * 基准、图集稳定/最佳快照、页面文本、点击/无视频 streak、轮询计数全清，
   * 阶段计时从现在起算，避免旧 DOM 的判定残留串到新页面。
   */
  private resetDouyinPhase(): void {
    this.webErrorStreak = 0;
    this.webPrevHtmlLen = -999;
    this.webPageTextLast = '';
    this.webRenderHitLogged = false;
    this.webNoVideoStreak = 0;
    this.webTapIssued = false;
    this.webPrevImgsAll = [];
    this.webBestImgsAll = [];
    this.webBestFps = [];
    this.webSettleBest = false;
    this.webSettleLoadedNote = '';
    this.webStableStreak = 0;
    this.webGalleryPendingWaited = false;
    this.pollCount = 0;
    this.webPhaseStartAt = Date.now();
  }

  /**
   * r621：发出一次「换页」导航（墙页重载 / 切桌面详情页）——先递增导航代次
   * 并置等待 pageEnd，再 reset 阶段状态、按需切 UA、最后 loadUrl。等待期间
   * pollDouyinWeb 直接返回、在途旧回包按代次丢弃，新页面 onPageEnd 到达
   * （或 8 秒兜底）才恢复检测，杜绝重载后约 50ms 读旧 DOM 误判 page-error。
   * 桌面阶段另把总截止重置为 25 秒（首载+重载已耗的时间不吃桌面页预算）。
   */
  private beginDouyinNav(url: string, desktop: boolean): void {
    this.webNavGen++;
    this.webAwaitPageEnd = true;
    this.webNavIssuedAt = Date.now();
    this.resetDouyinPhase();
    if (desktop) {
      this.webDesktopMode = true;
      if (this.deadlineTimer >= 0) {
        clearTimeout(this.deadlineTimer);
      }
      this.deadlineTimer = setTimeout(() => {
        this.settleDouyinWeb(null, new Error(this.douyinFailMessage()), 'timeout');
      }, 25000);
      try {
        this.webController.setCustomUserAgent(DOUYIN_DESKTOP_UA);
      } catch (e) {
        logWarn(`抖音桌面页设置 UA 失败: ${(e as Error).message}`);
      }
    }
    try {
      this.webController.loadUrl(url);
    } catch (e) {
      logWarn(`抖音解析 Web 换页加载失败: ${(e as Error).message}`);
      this.webAwaitPageEnd = false;
    }
  }

  /**
   * r320：图文收尾时把最终赢家地址落一行备查（总数 + 前 3 个，各截断 100 字）——
   * r319 真机曾有页面装饰图混进图集，靠这行能直接看出赢家是谁。
   */
  private logWinners(candidates: ShareCandidate[]): void {
    let line: string = `ShareParseWeb winners n=${candidates.length}`;
    for (let i = 0; i < candidates.length && i < 3; i++) {
      line += ` u${i + 1}=${spTrunc(candidates[i].url, 100)}`;
    }
    logInfo(line);
  }

  /**
   * r326 诊断：图文收尾时把赢家 img 元素的结构指纹落一行（祖先链 / 页面位置尺寸 /
   * 天然尺寸，与 imgsAll 同序）——异作品封面与正片同仓库、地址形态也像，只能靠它
   * 在真机 DOM 里找结构差异。本版只取证，不据此过滤、不改任何收尾判定。
   */
  private logDomFp(fps: string[], n: number): void {
    let line: string = `ShareParseWeb domfp n=${n}`;
    for (let i = 0; i < fps.length; i++) {
      line += ` [${i + 1}]${fps[i]}`;
    }
    logInfo(line);
  }

  /**
   * r496：渲染等待的定性日志（每次提取至多一行）——hit=video 是 video 元素
   * 给了直链、data 是性能探针旁路捞到播放地址、error 是页面自渲染错误文本、
   * timeout 是视频轨渲染等待到点仍无果；host 是命中地址的域名（无地址给 '-'）。
   */
  private logRenderHit(kind: string, url: string): void {
    if (this.webRenderHitLogged) {
      return;
    }
    this.webRenderHitLogged = true;
    logInfo(`ShareParse douyin render hit=${kind} host=${url.length > 0 ? spHostOf(url) : '-'}`);
    logInfo(`[r925] douyin trace=${this.webTraceId} stage=render hit=${kind} host=${url.length > 0 ? spHostOf(url) : '-'}`);
  }

  /**
   * r623：按地址更新抖音页面类型——slides 粘性（桌面兜底落 douyin.com/note
   * 不降级回 note）、中间重定向页认不出类型时不擦掉已认出的类型；类型变化
   * 落一行 pageType 日志（unknown 不落，免得先落 unknown 再认出 slides 时
   * 验证日志缺席）。
   */
  private noteDouyinPageType(url: string): void {
    const t: string = spDouyinPageType(url);
    if (t.length === 0 || t === this.webPageType) {
      return;
    }
    if (this.webPageType === 'slides' && t === 'note') {
      return;
    }
    this.webPageType = t;
    this.webPageTypeLogged = true;
    logInfo(`ShareParseWeb pageType=${this.webPageType}`);
  }

  /**
   * 提取收尾（只生效一次）：停轮询与超时、停加载、提取状态复位（Web 常驻不卸），再兑现承诺。
   * r314：reason 标明收尾原因（success-video / success-images / timeout /
   * web-error / dialog-closed），连同耗时和轮询次数一起落一条诊断日志。
   */
  private settleDouyinWeb(result: ShareParseResult | null, error: Error | null, reason: string): void {
    if (this.webSettled) {
      return;
    }
    this.webSettled = true;
    if (this.webNavTimer >= 0) {
      clearTimeout(this.webNavTimer);
      this.webNavTimer = -1;
    }
    const elapsed: number = this.webStartAt > 0 ? Date.now() - this.webStartAt : 0;
    let nVideo: number = 0;
    let nImage: number = 0;
    let nAudio: number = 0;
    if (result !== null) {
      for (const c of result.candidates) {
        if (c.kind === 'video') {
          nVideo++;
        } else if (c.kind === 'image') {
          nImage++;
        } else if (c.kind === 'audio') {
          nAudio++;
        }
      }
    }
    logInfo(`ShareParseWeb settle stage=${this.webDesktopMode ? 'pc_web' : 'wechat_mobile'} ` +
      `retry=${this.webRetryCount} reason=${reason} elapsed=${elapsed}ms polls=${this.pollCount} ` +
      `resources video=${nVideo} image=${nImage} audio=${nAudio}` +
      `${this.webSettleBest ? ' best=1' : ''}${this.webSettleLoadedNote}`);
    logInfo(`[r925] douyin trace=${this.webTraceId} stage=settle reason=${reason} ` +
      `polls=${this.pollCount} retry=${this.webRetryCount} desktop=${this.webDesktopMode ? 1 : 0} ` +
      `video=${nVideo} image=${nImage} audio=${nAudio} elapsedMs=${elapsed}`);
    // r325：本次提取有图被「其他作品链接」规则跳过时，在收尾处落一行最终计数
    // （每轮口径取最大后的全程数，只落一次；恒 0 不落——真机上多图仍出现而这行
    // 缺席，就说明封面不是 <a> 包裹、本规则没触发）
    if (this.webOtherWorkSkip > 0) {
      logInfo(`ShareParseWeb other-work skip n=${this.webOtherWorkSkip}`);
    }
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (this.deadlineTimer >= 0) {
      clearTimeout(this.deadlineTimer);
      this.deadlineTimer = -1;
    }
    const res: ((r: ShareParseResult) => void) | null = this.webResolve;
    const rej: ((e: Error) => void) | null = this.webReject;
    this.webResolve = null;
    this.webReject = null;
    // 交付动作收成一处——停加载、提取状态复位、兑现承诺。cleanapi 换图要赶在
    // 交付前改结果时先扣住这一步（承诺不兑现，弹窗就关不了——与 r334 的交付
    // 扣留同一机制），换图收尾或放弃后才执行；不走换图时与旧版逐步一致。
    const deliver = (): void => {
      this.webPendingReject = null;
      this.webCleanApiRequest = null;
      try {
        this.webController.stop();
      } catch (e) {
        // 控制器没挂上时调用会抛，忽略
      }
      this.webActive = false;
      if (result !== null && res !== null) {
        res(result);
      } else if (rej !== null) {
        rej(error !== null ? error : new Error(this.douyinFailMessage()));
      }
    };
    // r338：图文收尾成功且抠得到作品 id 时，先走 cleanapi 换图再交付（只换结果
    // 里的图片地址，视频不经这里）；抠不到 id 落一行 skipped 立即交付；失败
    // 收尾（超时 / 出错 / 弹窗关闭）不进换图、照旧立即交付。
    if ((reason === 'success-images' || reason === 'success-mixed') && result !== null && !this.webCleanApiDone) {
      const workId: string = this.cleanApiWorkId();
      if (workId.length === 0) {
        logInfo('ShareParse cleanapi skipped reason=no-id');
        deliver();
        return;
      }
      this.webCleanApiDone = true;
      this.webPendingReject = rej;
      const gen: number = ++this.webCleanApiGen;
      this.runCleanApi(workId, result, deliver, gen);
      return;
    }
    // r541：失败兜底——page-error（墙页）/ timeout 收尾时，用作品 id 补发
    // 一枪 detail 直取（detail 端点与 Web 页面无关，墙页正是它能绕开的场景）；
    // 救回按 detail 交付，失败才兑现原失败。与换图共用「每次提取至多一枪」
    // 口径（两者触发条件互斥，天然不会重复发）。dialog-closed / web-error
    // 不进这里：用户已关窗、或主文档都没加载起来，不再多等一枪。
    // r638：去掉 r541 的「非视频轨」限制——视频作品墙页顶着 /share/video/ 的
    // URL，被判成 video 页后旧版直接跳过兜底、白白失败。现在视频墙页也发
    // detail：能抠到 video.play_addr 就交视频（见 runCleanApiRescue），图文仍
    // 交全量图；没有作品 id 时 cleanApiWorkId 为空，天然不误发。
    // r955：成功收尾但不进 cleanapi（如单视频/全实况路由）时，跳转
    // 候选同样先跟跳清洗再交付，防网页文件；清洗后无候选按失败交付。
    if (result !== null && reason.indexOf('success') === 0) {
      let hasJump: boolean = false;
      for (const c of result.candidates) {
        if (c.kind === 'video' && ShareParser.isDouyinJumpUrl(c.url)) {
          hasJump = true;
          break;
        }
      }
      if (hasJump) {
        const scrubResult: ShareParseResult = result;
        spScrubDouyinJumpCandidates(scrubResult).then((): void => {
          if (scrubResult.candidates.length === 0 && rej !== null) {
            this.webPendingReject = null;
            this.webActive = false;
            rej(new Error(this.douyinFailMessage()));
            return;
          }
          deliver();
        }).catch((): void => {
          deliver();
        });
        return;
      }
    }
    if (result === null && error !== null && !this.webCleanApiDone &&
      (reason === 'page-error' || reason === 'timeout')) {
      const rescueId: string = this.cleanApiWorkId();
      if (rescueId.length > 0) {
        this.webCleanApiDone = true;
        this.webPendingReject = rej;
        const gen: number = ++this.webCleanApiGen;
        this.runCleanApiRescue(rescueId, deliver, res, gen);
        return;
      }
    }
    deliver();
  }

  /**
   * r541：抖音 Web 提取的失败文案按轨区分——图文轨报「未给出图片」，
   * 不再套视频轨的「未给出视频地址」。轨别取已认出的 pageType，
   * 没认出时看目标地址是否带 /note/。
   */
  private douyinFailMessage(): string {
    if (this.webPageType === 'note' || this.webPageType === 'slides' ||
      this.webTargetUrl.indexOf('/note/') >= 0 || this.webTargetUrl.indexOf('/slides/') >= 0) {
      return DOUYIN_WEB_FAIL_MESSAGE_NOTE;
    }
    return DOUYIN_WEB_FAIL_MESSAGE;
  }

  /** r338：本次提取的作品 id——先从最后一次 pageEnd 地址抠，抠不到再兜底读 Web 当前地址 */
  private cleanApiWorkId(): string {
    const fromEnd: string = spSharePageId(this.webLastPageEndUrl);
    if (fromEnd.length > 0) {
      return fromEnd;
    }
    try {
      return spSharePageId(this.webController.getUrl());
    } catch (e) {
      return '';
    }
  }

  /**
   * r338：cleanapi 换图——原生 HTTP 发一枪零签名 detail 请求（Origin 为
   * open.douyin.com + 桌面 UA、无签名无 cookie，连接 / 读取超时各 8 秒），
   * 成功（HTTP 200 + status_code=0 + images 非空）就把结果候选的图片地址
   * 按 spCleanApiApply 的口径换成干净版；任何失败原样交付。恰落一行
   * cleanapi 日志，请求对象用完即销毁，交付至多等这一枪的超时。
   */
  private async runCleanApi(id: string, result: ShareParseResult, deliver: () => void, gen: number = 0): Promise<void> {
    // r623：换图只动图片候选——并存视频/背景音乐单独保留，全量重建时
    // 拼回尾部，不被 detail 图集整体替换吞掉。
    const imageCandidates: ShareCandidate[] = [];
    const extraCandidates: ShareCandidate[] = [];
    for (const c of result.candidates) {
      if (c.kind === 'image') {
        imageCandidates.push(c);
      } else {
        extraCandidates.push(c);
      }
    }
    const winners: string[] = [];
    for (const c of imageCandidates) {
      winners.push(c.url);
    }
    // r955：进入 cleanapi 前已展开的实况视频行数——detail 实况更少时
    // 保留已有展开行，不被残缺 detail 覆盖丢实况。
    let existingLive: number = 0;
    for (const c of extraCandidates) {
      if (c.kind === 'video' && c.isLive) { existingLive++; }
    }
    let statusText: string = 'err';
    let codeText: string = '-';
    let imgsText: string = '-';
    let subText: string = '-';
    let liveText: string = '-';
    let fullText: string = '0';
    // r955：detail 失败或疑似残缺（图>=5 且实况<=1，分享页剥实况形态）
    // 重试一枪取更全的一份（服务器 r954 同口径；手机出口风控概率低，
    // 一枪失败多为瞬时）。超时 8s->5s 与 rescue 同口径，防本地车道久等。
    let bestOutcome: CleanApiOutcome | null = null;
    let bestLive: number = -1;
    for (let attempt: number = 0; attempt < 2; attempt++) {
      const request: http.HttpRequest = http.createHttp();
      this.webCleanApiRequest = request;
      try {
        const options: http.HttpRequestOptions = {
          method: http.RequestMethod.GET,
          header: { 'Origin': 'https://open.douyin.com', 'User-Agent': DOUYIN_DESKTOP_UA },
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 5000,
          readTimeout: 5000
        };
        const response: http.HttpResponse = await request.request(
          `https://www.douyin.com/aweme/v1/web/aweme/detail/?aweme_id=${id}&aid=6383`, options);
        if (gen !== 0 && gen !== this.webCleanApiGen) {
          request.destroy();
          return;
        }
        statusText = `${response.responseCode}`;
        const body: string = typeof response.result === 'string' ? response.result as string : '';
        let root: Object | null = null;
        try {
          root = JSON.parse(body) as Object;
        } catch (e) {
          root = null;
        }
        const outcome: CleanApiOutcome = spCleanApiApply(winners, root);
        if (outcome.code >= 0) {
          codeText = `${outcome.code}`;
        }
        if (outcome.imgs >= 0) {
          imgsText = `${outcome.imgs}`;
        }
        if (response.responseCode === 200 && outcome.ok) {
          let liveN: number = 0;
          const liveSrc: string[] = outcome.fullLiveUrls.length > 0 ?
            outcome.fullLiveUrls : outcome.liveUrls;
          for (const lv of liveSrc) {
            if (lv.length > 0) { liveN++; }
          }
          if (liveN > bestLive) {
            bestLive = liveN;
            bestOutcome = outcome;
          }
          const suspect: boolean = outcome.imgs >= 5 && liveN <= 1;
          if (!suspect) {
            break;
          }
          logInfo(`[r955] douyin cleanapi suspect imgs=${outcome.imgs} live=${liveN} attempt=${attempt + 1}`);
        } else if (attempt === 0) {
          logInfo(`[r955] douyin cleanapi attempt=1 status=${statusText} retry`);
        }
      } catch (e) {
        statusText = `err:${spTrunc(spOneLine((e as Error).message), 60)}`;
        codeText = '-';
        imgsText = '-';
        if (attempt === 0) {
          logInfo('[r955] douyin cleanapi attempt=1 err retry');
        }
      } finally {
        request.destroy();
      }
    }
    let applied: number = 0;
    let liveCount: number = 0;
    if (bestOutcome !== null) {
      const outcome: CleanApiOutcome = bestOutcome;
      // r955：detail 实况不少于已有展开行时才用 detail 实况重展开，
      // 并剔除旧展开行防重复；detail 更少则保留已有实况、只换图。
      const useDetailLive: boolean = bestLive >= existingLive;
      const keptExtras: ShareCandidate[] = [];
      for (const extra of extraCandidates) {
        if (useDetailLive && extra.kind === 'video' && extra.isLive) {
          continue;
        }
        keptExtras.push(extra);
      }
      if (outcome.fullUrls.length > 0 && imageCandidates.length > 0) {
        const rebuilt: ShareCandidate[] = [];
        const tpl: ShareCandidate = imageCandidates[0];
        for (let j: number = 0; j < outcome.fullUrls.length; j++) {
          let c: ShareCandidate;
          if (j < imageCandidates.length) {
            c = imageCandidates[j];
          } else {
            c = new ShareCandidate();
            c.kind = tpl.kind;
            c.label = `图片 ${j + 1}`;
            c.fileName = spFullListFileName(tpl.fileName, j + 1);
            c.platform = tpl.platform;
            c.referer = tpl.referer;
            c.headers = tpl.headers;
          }
          c.url = outcome.fullUrls[j];
          c.isLive = false;
          c.liveVideoUrl = useDetailLive ? (outcome.fullLiveUrls[j] ?? '') : '';
          if (c.liveVideoUrl.length > 0) {
            liveCount++;
          }
          rebuilt.push(c);
        }
        for (const extra of keptExtras) {
          rebuilt.push(extra);
        }
        result.candidates = rebuilt;
        fullText = `${outcome.fullUrls.length}`;
      } else {
        for (let i: number = 0; i < imageCandidates.length; i++) {
          imageCandidates[i].url = outcome.urls[i];
          imageCandidates[i].isLive = false;
          imageCandidates[i].liveVideoUrl = useDetailLive ?
            (outcome.liveUrls[i] ?? '') : '';
          if (imageCandidates[i].liveVideoUrl.length > 0) {
            liveCount++;
          }
        }
        result.candidates = imageCandidates.concat(keptExtras);
      }
      if (!useDetailLive) {
        liveCount = existingLive;
      }
      applied = outcome.sub;
    }
    subText = `${applied}/${winners.length}`;
    liveText = `${liveCount}`;
    logInfo(`ShareParse stage=cleanapi status=${statusText} code=${codeText} imgs=${imgsText} sub=${subText} live=${liveText} full=${fullText}`);
    logInfo(`[r925] douyin trace=${this.webTraceId} stage=cleanapi status=${statusText} code=${codeText}`);
    result.candidates = spFinalizeDouyinCandidates(result.candidates);
    // r955：交付前清洗站内跳转候选（跟跳 CDN/剔除网页文件）
    await spScrubDouyinJumpCandidates(result);
    let fVideo: number = 0;
    let fImage: number = 0;
    let fAudio: number = 0;
    for (const c of result.candidates) {
      if (c.kind === 'video') {
        fVideo++;
      } else if (c.kind === 'image') {
        fImage++;
      } else if (c.kind === 'audio') {
        fAudio++;
      }
    }
    logInfo(`ShareParse cleanapi final resources video=${fVideo} image=${fImage} audio=${fAudio}`);
    if (gen === 0 || gen === this.webCleanApiGen) {
      deliver();
    }
  }

  /**
   * r541：cleanapi 图文兜底——Web 轨失败（墙页 page-error / 图文 timeout）
   * 后，用零签名 detail 接口直取作品图集（请求口径与 runCleanApi 相同，
   * 连接 / 读取超时收紧到 5 秒：这是失败路径上的补枪，不能让用户再久
   * 等）。HTTP 200 + status_code=0 + images 非空才算救回：按 detail 全
   * 量图组装结果（实况展开口径与 runCleanApi 定稿一致），停加载复位后
   * 直接兑现成功承诺；任何失败落一行 rescue miss 日志、走原 deliver
   * 兑现原失败。通道被风控 403 时救不回，属抖音侧限制，如实落日志。
   */
  private async runCleanApiRescue(id: string, deliver: () => void,
    res: ((r: ShareParseResult) => void) | null, gen: number = 0): Promise<void> {
    let statusText: string = 'err';
    let codeText: string = '-';
    let built: ShareParseResult | null = null;
    let detail: Record<string, Object> | null = null;
    const request: http.HttpRequest = http.createHttp();
    this.webCleanApiRequest = request;
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: { 'Origin': 'https://open.douyin.com', 'User-Agent': DOUYIN_DESKTOP_UA },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 5000,
        readTimeout: 5000
      };
      const response: http.HttpResponse = await request.request(
        `https://www.douyin.com/aweme/v1/web/aweme/detail/?aweme_id=${id}&aid=6383`, options);
      statusText = `${response.responseCode}`;
      const body: string = typeof response.result === 'string' ? response.result as string : '';
      let root: Object | null = null;
      try {
        root = JSON.parse(body) as Object;
      } catch (e) {
        root = null;
      }
      const rootRec: Record<string, Object> | null = root !== null ? spRecOf(root) : null;
      detail = rootRec !== null ? spRecOf(rootRec['aweme_detail']) : null;
      let desc: string = '';
      if (detail !== null && typeof detail['desc'] === 'string') {
        desc = detail['desc'] as string;
      }
      // r638：视频作品优先——墙页详情页里 aweme_detail.video 带播放地址，
      // 旧版只走 spCleanApiApply（仅认 images），视频作品取不到图直接救不回。
      // 先抠 video.play_addr，能组装成视频就直接交付（playwm → play 无水印同口径）。
      const detailVideo: string = spDetailVideoUrl(root);
      // r623：图集与真视频并存（slides）时两者同时交付——先组全量图，
      // 再把非音频 detail.video 作为 video 候选拼上；只有视频才单独交付。
      // r624：纯图文（aweme_type=68 / note 页，非 slides）没有主视频，
      // detail.video 实为背景音乐流——不拼 _视频.mp4，暂存待归 audio。
      const detailType: Object | undefined = detail !== null ? detail['aweme_type'] : undefined;
      const pureNoteDetail: boolean = this.webPageType !== 'slides' &&
        ((typeof detailType === 'number' && (detailType as number) === 68) ||
          this.webPageType === 'note');
      const outcome: CleanApiOutcome = spCleanApiApply([], root);
      if (outcome.code >= 0) {
        codeText = `${outcome.code}`;
      }
      if (response.responseCode === 200 && outcome.ok && outcome.fullUrls.length > 0) {
        built = ShareParser.douyinNoteResultFromDetail(desc, outcome.fullUrls, outcome.fullLiveUrls);
        if (built !== null && detailVideo.startsWith('http')) {
          // r641：detail.video 已作为单图实况动图挂上时不再重复归 BGM
          let detailIsLive: boolean = false;
          for (const lv of outcome.fullLiveUrls) {
            if (ShareParser.sameDouyinMediaUrl(detailVideo, lv)) {
              detailIsLive = true;
              break;
            }
          }
          if (detailIsLive) {
            codeText = 'live-photo';
          } else if (pureNoteDetail && !(built.candidates.length === 1 &&
            ((detail !== null && (detail['live_photo'] !== undefined ||
              detail['is_live_photo'] !== undefined || detail['is_live'] !== undefined)) ||
             spDetailVideoDurMs(detail) <= 10000))) {
            codeText = 'note-bgm';
          } else {
            spAppendDouyinMixed(built, detailVideo, '', '');
            codeText = 'mixed';
          }
        }
      }
      // r643：note 实况救援残余——detail 无 images（outcome 不 ok）但
      // detail.video 是短时长/带实况字段的动图流时按视频交付，不因
      // pureNote 口径整段丢弃；长时长无实况证据仍归 BGM 不交付。
      if (built === null && pureNoteDetail && response.responseCode === 200 &&
        detailVideo.startsWith('http') && detail !== null) {
        const dvRec: Record<string, Object> | null = spRecOf(detail['video']);
        const dvDur: Object | undefined = dvRec !== null ? dvRec['duration'] : undefined;
        const dvDurMs: number = typeof dvDur === 'number' ? dvDur as number : -1;
        const dvLive: boolean = detail['live_photo'] !== undefined ||
          detail['is_live_photo'] !== undefined || detail['live_photo_type'] !== undefined ||
          detail['is_live'] !== undefined || (dvDurMs > 0 && dvDurMs <= 10000);
        if (dvLive) {
          const lvData: DouyinWebData = new DouyinWebData();
          lvData.video = detailVideo;
          lvData.title = desc;
          built = ShareParser.douyinVideoResultFromWeb(lvData);
          if (built !== null) {
            codeText = 'live-photo-only';
            logInfo(`ShareParse live-photo rescue video-only durMs=${dvDurMs}`);
          }
        }
      }
      if (built === null && !pureNoteDetail && response.responseCode === 200 && detailVideo.startsWith('http')) {
        const vData: DouyinWebData = new DouyinWebData();
        vData.video = detailVideo;
        vData.title = desc;
        built = ShareParser.douyinVideoResultFromWeb(vData);
        if (built !== null) {
          codeText = 'video';
        }
      }
    } catch (e) {
      statusText = `err:${spTrunc(spOneLine((e as Error).message), 60)}`;
    } finally {
      request.destroy();
    }
    if (built !== null && res !== null) {
      // r774：不嗅探背景音乐，候选不含背景音乐组
      built.candidates = spFinalizeDouyinCandidates(built.candidates);
      // r955：跳转候选跟跳 CDN/剔除网页文件后再交付
      await spScrubDouyinJumpCandidates(built);
      if (built.candidates.length === 0) {
        built = null;
      }
    }
    if (built !== null && res !== null) {
      logInfo(`ShareParse stage=cleanapi rescue hit n=${built.candidates.length} status=${statusText} code=${codeText}`);
      logInfo(`[r925] douyin trace=${this.webTraceId} stage=cleanapi-rescue hit=1 n=${built.candidates.length} status=${statusText} code=${codeText}`);
      // r638：视频直取只有 1 个候选，文案按候选 kind 分清「个/张」，不再一律报「张」
      const unit: string = built.candidates.length > 0 && built.candidates[0].kind === 'video' ? '个' : '张';
      logWarn(`抖音页面解析成功(cleanapi兜底): ${built.title}，共 ${built.candidates.length} ${unit}`);
      try {
        this.webController.stop();
      } catch (e) {
        // 控制器没挂上时调用会抛，忽略
      }
      this.webActive = false;
      res(built);
      return;
    }
    logInfo(`ShareParse stage=cleanapi rescue miss status=${statusText} code=${codeText}`);
    logInfo(`[r925] douyin trace=${this.webTraceId} stage=cleanapi-rescue hit=0 status=${statusText} code=${codeText}`);
    deliver();
  }

  /**
   * r498：小红书 Web 提取入口（与抖音 extractDouyinViaWeb 同构）。让隐藏
   * Web 加载落点页，500ms 一轮询 DOM，12 秒渲染等待上限（判定在
   * pollXhsWeb 末尾），15 秒总截止兜底；成功 resolve、失败 reject，
   * 都经 settleXhsWeb 收尾。UA 在入口显式设成桌面口径（落点页是桌面
   * 网页；与抖音轨共用 Web，抖音入口同样显式设回微信 UA）。
   */
  private extractXhsViaWeb(url: string): Promise<ShareParseResult> {
    return new Promise<ShareParseResult>((resolve: (r: ShareParseResult) => void,
      reject: (e: Error) => void) => {
      this.xhsSettled = false;
      const xhsGen: number = ++this.xhsExtractGen;
      this.xhsFirstRenderAt = 0;
      this.xhsSoftLimitMs = 12000;
      this.xhsResolve = resolve;
      this.xhsReject = reject;
      this.xhsStartAt = Date.now();
      this.xhsTargetUrl = url;
      this.xhsLoadIssued = false;
      this.xhsReloadIssued = false;
      this.xhsSchemeJumpLogged = false;
      this.xhsPollCount = 0;
      this.xhsSawRender = false;
      this.xhsRenderHitLogged = false;
      this.xhsErrorStreak = 0;
      this.xhsPageTextLast = '';
      this.xhsPrevKeptKey = '';
      this.xhsNoVideoStreak = 0;
      this.xhsTapIssued = false;
      this.xhsSettleBest = false;
      this.xhsPendingVideoUrl = '';
      this.xhsPendingFromPerf = false;
      this.xhsPendingMixed = false;
      this.xhsLiveVideos = [];
      this.xhsLiveVideoFromPerf = [];
      this.xhsLiveVideoFromState = [];
      this.xhsCollectDone = false;
      this.xhsPageTurns = 0;
      this.xhsTurnPollMark = -1;
      this.xhsVideosAtTurn = 0;
      this.xhsTurnTapped = false;
      try {
        this.webController.setCustomUserAgent(XHS_WEB_UA);
      } catch (e) {
        logWarn(`小红书解析 Web 设置 UA 失败: ${(e as Error).message}`);
      }
      logInfo(`ShareParseWeb xhs start url=${url} id=${spXhsNoteId(url)} ua=desktop`);
      this.tryStartXhsLoad();
      this.xhsPollTimer = setInterval(() => {
        if (xhsGen === this.xhsExtractGen) {
          this.pollXhsWeb();
        }
      }, 500);
      this.resetXhsDeadline(xhsGen);
    });
  }

  /** 小红书总截止（重）设定：软限随首帧渲染顺延，代次不符不生效 */
  private resetXhsDeadline(gen: number): void {
    if (this.xhsDeadlineTimer >= 0) {
      clearTimeout(this.xhsDeadlineTimer);
      this.xhsDeadlineTimer = -1;
    }
    const deadlineGen: number = ++this.xhsDeadlineGen;
    const base: number = this.xhsFirstRenderAt > 0 ? this.xhsFirstRenderAt : this.xhsStartAt;
    const waitMs: number = Math.max(3000, base + this.xhsSoftLimitMs + 3000 - Date.now());
    this.xhsDeadlineTimer = setTimeout(() => {
      if (gen !== this.xhsExtractGen || deadlineGen !== this.xhsDeadlineGen) {
        return;
      }
      this.logXhsRenderHit('timeout', 0, this.xhsSawRender ? 'no-media' : 'no-render');
      this.settleXhsWeb(null, new Error(XHS_WEB_FAIL_MESSAGE), 'timeout');
    }, waitMs);
  }

  /** r498：发出小红书目标导航（只发一次；控制器还没挂上时等 onControllerAttached 补发，与抖音同口径） */
  private tryStartXhsLoad(): void {
    if (this.xhsSettled || this.xhsLoadIssued || this.xhsTargetUrl.length === 0) {
      return;
    }
    if (!this.webAttached) {
      return;
    }
    this.xhsLoadIssued = true;
    try {
      this.webController.loadUrl(this.xhsTargetUrl);
    } catch (e) {
      logWarn(`小红书解析 Web 加载失败: ${(e as Error).message}`);
    }
  }

  /**
   * r498：小红书渲染等待的定性日志（每次提取至多一行）——hit=video 是
   * video 元素（或性能探针旁路）给了直链、images 是图文图集组装成功、
   * error 是页面自渲染错误文本、timeout 是 12 秒到点仍无果（stage 分
   * no-render 页面没渲染出来 / no-media 渲染了但没提取到媒体）。
   */
  private logXhsRenderHit(kind: string, n: number, stage: string = ''): void {
    if (this.xhsRenderHitLogged) {
      return;
    }
    this.xhsRenderHitLogged = true;
    logInfo(`ShareParse xhs render hit=${kind} n=${n}${stage.length > 0 ? ` stage=${stage}` : ''}`);
  }

  /**
   * r499：实况 / 混合命中的定性日志——与 logXhsRenderHit 共用「每次提取
   * 至多一行」口径，但混合命中的行式不同（要同时报视频与图片数）：
   * ShareParse xhs render hit=mixed video=<v> images=<n>。
   * r500：视频数改为入参（多实况笔记整组视频，单实况时仍是 1）。
   */
  private logXhsRenderMixed(videoCount: number, imageCount: number): void {
    if (this.xhsRenderHitLogged) {
      return;
    }
    this.xhsRenderHitLogged = true;
    logInfo(`ShareParse xhs render hit=mixed video=${videoCount} images=${imageCount}`);
  }

  /** r500：视频去重键——同一视频重复请求时签名参数会变，路径不变，按去掉查询串的路径认同一条 */
  private xhsVideoKey(url: string): string {
    return url.split('?')[0];
  }

  /**
   * r501：视频路径键——再去掉协议与域名，只剩路径（仍去查询串）。同一
   * 视频在页面状态数据里可能挂在另一家 CDN 域名下（路径相同），全串
   * 键认不出是同一条，内存来源并入前先按本键与已收集的逐条比对。
   */
  private xhsVideoPathKey(url: string): string {
    let s: string = url;
    const schemeEnd: number = s.indexOf('://');
    if (schemeEnd >= 0) {
      const hostEnd: number = s.indexOf('/', schemeEnd + 3);
      s = hostEnd >= 0 ? s.substring(hostEnd) : '/';
    }
    const q: number = s.indexOf('?');
    if (q >= 0) {
      s = s.substring(0, q);
    }
    return s;
  }

  /**
   * r502：实况组单条并入——返回 true 表示新追加了一条。非 http 地址
   * 拒收；与池中已有条目同全串键（xhsVideoKey，去查询串）时不追加，
   * 其中「perf 旁路先记下、后拿到元素直链」时原地替换成元素版（更
   * 可靠），顺序不动、也不算新增；已验证地址（元素 / perf）与池中
   * 内存探针条目只是换 CDN 域名（路径键相同）时同样原地顶替那条未
   * 验证条目。三个平行数组（地址 / 是否来自
   * perf / 是否来自内存探针）同进同出。r500 的 collectXhsVideos 与
   * r502 的 harvestXhsStateVideos 共用本口径。
   */
  private pushXhsLiveVideo(url: string, fromPerf: boolean, fromState: boolean): boolean {
    if (!url.startsWith('http')) {
      return false;
    }
    const key: string = this.xhsVideoKey(url);
    for (let i: number = 0; i < this.xhsLiveVideos.length; i++) {
      if (this.xhsVideoKey(this.xhsLiveVideos[i]) === key) {
        if (this.xhsLiveVideoFromPerf[i] && !fromPerf && !fromState) {
          this.xhsLiveVideos[i] = url;
          this.xhsLiveVideoFromPerf[i] = false;
        }
        return false;
      }
    }
    // r502：内存探针先落袋的条目未经页面请求验证——后来到的已验证地址
    // （元素 / perf）若只是换了 CDN 域名（路径键相同），原地顶替那条
    // state 条目，不另起一条重复计数（perf 后到不冲突）。
    if (!fromState) {
      const pKey: string = this.xhsVideoPathKey(url);
      for (let i: number = 0; i < this.xhsLiveVideos.length; i++) {
        if (this.xhsLiveVideoFromState[i] && this.xhsVideoPathKey(this.xhsLiveVideos[i]) === pKey) {
          this.xhsLiveVideos[i] = url;
          this.xhsLiveVideoFromPerf[i] = fromPerf;
          this.xhsLiveVideoFromState[i] = false;
          return false;
        }
      }
    }
    this.xhsLiveVideos.push(url);
    this.xhsLiveVideoFromPerf.push(fromPerf);
    this.xhsLiveVideoFromState.push(fromState);
    return true;
  }

  /**
   * r500：把本轮见到的一切视频线索并进实况组（xhsLiveVideos），返回新增
   * 条数。来源优先级即 slide 顺序的近似：video 元素地址（DOM 序）→ 元素
   * 与全局 data 属性里的潜伏地址 → perf 条目（请求序）。同一视频先被
   * perf 旁路记下、后拿到元素直链时原地替换成元素版（更可靠），顺序不动。
   * r502：内存探针来源（data.stateVideoUrls）不再在这里并——改由
   * harvestXhsStateVideos 每轮无条件收获（病灶见其注释）。
   */
  private collectXhsVideos(data: XhsWebData): number {
    let added: number = 0;
    const videoRecs: XhsWebVideo[] = data.videos;
    for (const rec of videoRecs) {
      if (this.pushXhsLiveVideo(rec.url, false, false)) {
        added++;
      }
      if (rec.dormant.length > 0) {
        if (this.pushXhsLiveVideo(rec.dormant, false, false)) {
          added++;
        }
      }
    }
    for (const d of data.dormantVideoUrls) {
      if (this.pushXhsLiveVideo(d, false, false)) {
        added++;
      }
    }
    for (const p of data.perfVideos) {
      if (this.pushXhsLiveVideo(p, true, false)) {
        added++;
      }
    }
    return added;
  }

  /**
   * r502：内存探针收获——把本轮状态对象里扫到的视频地址
   * （data.stateVideoUrls）并进实况组，pollXhsWeb 每轮无条件调用，
   * 不再等任何命中 / 待组装状态。
   * r501 的病灶在收获闸门：r501 真机第二轮（t=1123ms）探针命中
   * __INITIAL_STATE__、扫到 6 条地址（stateVids=6），但那一轮还没有
   * 元素 / perf 视频命中、kept=0，xhsPendingMixed 未置位——而 state
   * 地址唯一的并入点在 collectXhsVideos 里、只在 pending 后才被调
   * 用——6 条随该轮快照被丢弃；下一轮起状态对象已被页面水合消费
   * （stateHit=-），第四轮 perf 命中置 pending 后再 collect 时 state
   * 已空，全程没有任何一行 collect +state。状态对象只存在约一轮，
   * 收获必须在探到的当轮落袋；收集池本身每次提取只在开头重置一次、
   * 轮内只增不减，后续空轮不会覆盖存量。
   * 并入口径与 r501 一致：状态地址未经页面实际请求验证，不替换已收
   * 集的任何条目；同视频可能换 CDN 域名在状态里再出现，并入前先按
   * xhsVideoPathKey 与池中逐条比对，路径相同视为同一条；剩下的再走
   * pushXhsLiveVideo 的全串去重。每条被拒都记账（non-http / path-dup
   * / key-dup），本轮只要探到地址就必落一行收获日志（added 可为 0）：
   * ShareParseWeb xhs collect +state added=<n> total=<m> rejected=<r>，
   * 有拒绝时附首条样本与原因，供下份日志直接判读。
   */
  private harvestXhsStateVideos(data: XhsWebData): void {
    if (data.stateVideoUrls.length === 0) {
      return;
    }
    let added: number = 0;
    let rejected: number = 0;
    let firstRejected: string = '';
    let firstWhy: string = '';
    const noteReject = (url: string, why: string): void => {
      rejected++;
      if (firstRejected.length === 0) {
        firstRejected = url;
        firstWhy = why;
      }
    };
    for (const s of data.stateVideoUrls) {
      if (!s.startsWith('http')) {
        noteReject(s, 'non-http');
        continue;
      }
      const sPath: string = this.xhsVideoPathKey(s);
      let dup: boolean = false;
      for (const existing of this.xhsLiveVideos) {
        if (this.xhsVideoPathKey(existing) === sPath) {
          dup = true;
          break;
        }
      }
      if (dup) {
        noteReject(s, 'path-dup');
        continue;
      }
      if (this.pushXhsLiveVideo(s, false, true)) {
        added++;
      } else {
        noteReject(s, 'key-dup');
      }
    }
    logInfo(`ShareParseWeb xhs collect +state added=${added} total=${this.xhsLiveVideos.length} ` +
      `rejected=${rejected} stateHit=${data.stateHitName.length > 0 ? data.stateHitName : '-'}` +
      (rejected > 0 ? ` first=${spTrunc(firstRejected, 80)} why=${firstWhy}` : ''));
  }

  /**
   * r500：实况组收集的驱动——每轮在 collectXhsVideos 之后调用，决定
   * 「收齐了 / 再翻一页 / 到此为止」。预期总数取围栏后静图数与轮播总
   * 张数（slideTotal）的较大者（每张实况恰好配一个视频、静图也在候选
   * 里，所以拿满静图数即整组）。翻页节奏：页面先跑满 2 秒才翻第一页；
   * 一页翻完等两轮没新视频就补点一次唤醒新 slide，四轮还没有就判这
   * 条路走不通、收集结束（上限兜底会按已收集的交付，不硬凑）；翻页
   * 总轮数与 9.5 秒时间闸双限，留出稳定收尾的余量。收集结束只置
   * xhsCollectDone，收尾判定在 pollXhsWeb 本体。
   */
  private driveXhsCollection(data: XhsWebData, keptCount: number): void {
    if (this.xhsCollectDone) {
      return;
    }
    const expected: number = Math.max(keptCount, data.slideTotal > 0 ? data.slideTotal : 0);
    if (expected > 0 && this.xhsLiveVideos.length >= expected) {
      this.xhsCollectDone = true;
      logInfo(`ShareParseWeb xhs collect done videos=${this.xhsLiveVideos.length} expected=${expected} turns=${this.xhsPageTurns}`);
      return;
    }
    const elapsed: number = Date.now() - this.xhsStartAt;
    if (this.xhsTurnPollMark >= 0) {
      if (this.xhsLiveVideos.length > this.xhsVideosAtTurn) {
        // 这页翻得值：清掉在途标记，下面接着判要不要再翻
        this.xhsTurnPollMark = -1;
        this.xhsTurnTapped = false;
      } else {
        const since: number = this.xhsPollCount - this.xhsTurnPollMark;
        if (since >= 2 && !this.xhsTurnTapped) {
          this.xhsTurnTapped = true;
          logInfo('ShareParseWeb xhs tap after turn');
          try {
            this.webController.runJavaScript(DOUYIN_TAP_SCRIPT).catch(() => {
              // 点不到也没关系，还有两轮观察期
            });
          } catch (e) {
            // 控制器异常时忽略
          }
          return;
        }
        if (since >= 4) {
          this.xhsCollectDone = true;
          this.xhsTurnPollMark = -1;
          logInfo(`ShareParseWeb xhs collect blocked: turn yielded no new video videos=${this.xhsLiveVideos.length} expected=${expected}`);
          return;
        }
        return;
      }
    }
    const maxTurns: number = Math.max(expected, 2) + 1;
    if (this.xhsLiveVideos.length >= 1 && this.xhsPageTurns < maxTurns && elapsed >= 2000 && elapsed < 9500) {
      this.xhsPageTurns++;
      this.xhsTurnPollMark = this.xhsPollCount;
      this.xhsVideosAtTurn = this.xhsLiveVideos.length;
      this.xhsTurnTapped = false;
      logInfo(`ShareParseWeb xhs page turn #${this.xhsPageTurns} videos=${this.xhsLiveVideos.length} expected=${expected} hasNext=${data.hasNextControl ? 1 : 0}`);
      try {
        this.webController.runJavaScript(XHS_NEXT_SLIDE_SCRIPT).then((r: string) => {
          logInfo(`ShareParseWeb xhs page turn via=${(r ?? '').replace(/"/g, '')}`);
        }).catch(() => {
          // 翻页脚本失败不致命，观察期到点会判收集结束
        });
      } catch (e) {
        // 控制器没挂上时调用会抛，观察期到点会判收集结束
      }
    } else if (this.xhsPageTurns >= maxTurns || elapsed >= 9500) {
      this.xhsCollectDone = true;
      logInfo(`ShareParseWeb xhs collect stop turns=${this.xhsPageTurns} videos=${this.xhsLiveVideos.length} expected=${expected}`);
    }
  }

  /** r498：小红书提取收尾（只生效一次）：停轮询与截止、停加载，再兑现承诺（与抖音 settle 同构） */
  private settleXhsWeb(result: ShareParseResult | null, error: Error | null, reason: string): void {
    if (this.xhsSettled) {
      return;
    }
    this.xhsSettled = true;
    const elapsed: number = this.xhsStartAt > 0 ? Date.now() - this.xhsStartAt : 0;
    logInfo(`ShareParseWeb xhs settle reason=${reason} elapsed=${elapsed}ms polls=${this.xhsPollCount}` +
      `${this.xhsSettleBest ? ' best=1' : ''}`);
    if (this.xhsPollTimer >= 0) {
      clearInterval(this.xhsPollTimer);
      this.xhsPollTimer = -1;
    }
    if (this.xhsDeadlineTimer >= 0) {
      clearTimeout(this.xhsDeadlineTimer);
      this.xhsDeadlineTimer = -1;
    }
    const res: ((r: ShareParseResult) => void) | null = this.xhsResolve;
    const rej: ((e: Error) => void) | null = this.xhsReject;
    this.xhsResolve = null;
    this.xhsReject = null;
    try {
      this.webController.stop();
    } catch (e) {
      // 控制器没挂上时调用会抛，忽略
    }
    if (result !== null && res !== null) {
      res(result);
    } else if (rej !== null) {
      rej(error !== null ? error : new Error(XHS_WEB_FAIL_MESSAGE));
    }
  }

  /**
   * r506：推特 Web 轨入口（与小红书 extractXhsViaWeb 同构）。UA 设回
   * 浏览器默认口径——用户在内置浏览器（默认 UA）里已证实墓碑推文能播，
   * 隐藏 Web 与浏览器共用 cookie 存储，登录态直接可用；不要换桌面 UA。
   * 500ms 一轮询 DOM，12 秒收尾上限在 pollTwWeb 里，15 秒是硬截止。
   */
  private extractTwViaWeb(url: string): Promise<ShareParseResult> {
    return new Promise<ShareParseResult>((resolve, reject) => {
      this.twResolve = resolve;
      this.twReject = reject;
      this.twSettled = false;
      const twGen: number = ++this.twExtractGen;
      this.twStartAt = Date.now();
      this.twTargetUrl = url;
      this.twLoadIssued = false;
      this.twReloadIssued = false;
      this.twSchemeJumpLogged = false;
      this.twPollCount = 0;
      this.twSawRender = false;
      this.twRenderHitLogged = false;
      this.twRevealClicked = false;
      this.twRevealLastAt = 0;
      this.twGateSuspect = false;
      this.twRevealInFlight = false;
      this.twGateLogged = '';
      this.twErrorStreak = 0;
      this.twLoggedOutStreak = 0;
      this.twPageTextLast = '';
      this.twPrevKey = '';
      this.twBestResult = null;
      this.twSettleBest = false;
      try {
        let ua: string = '';
        try {
          ua = SettingsStore.getInstance().getEffectiveUserAgent(false);
        } catch (e) {
          ua = '';
        }
        this.webController.setCustomUserAgent(ua.length > 0 ? ua : DEFAULT_USER_AGENT);
      } catch (e) {
        // 控制器没挂上时调用会抛，忽略（挂载回调会再试发导航）
      }
      logInfo(`ShareParseWeb tw start url=${url} id=${spTwTweetId(url)} ua=browser`);
      this.tryStartTwLoad();
      this.twPollTimer = setInterval(() => {
        if (twGen === this.twExtractGen) {
          this.pollTwWeb();
        }
      }, 500);
      this.twDeadlineTimer = setTimeout(() => {
        if (!this.twSettled) {
          // r625：硬截止先交付已抓到的最佳快照（免登录线索优先），无快照才按 gate 定性
          // r642：gate 深探中攒下的单图快照疑似封面/占位，不交付、按受限失败收尾
          const bestSuspect: boolean = this.twGateSuspect && this.twBestResult !== null &&
            !this.twBestResult.candidates.some((c: ShareCandidate): boolean => c.kind === 'video') &&
            this.twBestResult.candidates.length <= 1;
          if (this.twBestResult !== null && !bestSuspect) {
            const best: ShareParseResult = this.twBestResult;
            const hasVideo: boolean = best.candidates.some((c: ShareCandidate): boolean => c.kind === 'video');
            const hasImage: boolean = best.candidates.some((c: ShareCandidate): boolean => c.kind === 'image');
            const kind: string = hasVideo && hasImage ? 'mixed' : (hasVideo ? 'video' : 'images');
            this.logTwRenderHit(kind, best.candidates.length,
              this.twGateLogged.length > 0 ? `gate-bypass-${this.twGateLogged}` : '');
            this.twSettleBest = true;
            this.settleTwWeb(best, null, 'success-best');
          } else if (this.twGateLogged.length > 0) {
            this.logTwRenderHit('error', 0, `gate-${this.twGateLogged}`);
            this.settleTwWeb(null, new Error(this.twGateFailMessage(this.twGateLogged)),
              `blocked-gate-${this.twGateLogged}`);
          } else {
            this.logTwRenderHit('timeout', 0, this.twSawRender ? 'no-media' : 'no-render');
            this.settleTwWeb(null, new Error(TW_WEB_FAIL_MESSAGE), 'timeout');
          }
        }
      }, 15000);
    });
  }

  /** r506：控制器挂上后才真发导航（与 tryStartXhsLoad 同构） */
  private tryStartTwLoad(): void {
    if (this.twSettled || this.twLoadIssued || this.twTargetUrl.length === 0) {
      return;
    }
    try {
      this.webController.loadUrl(this.twTargetUrl);
      this.twLoadIssued = true;
      logInfo('ShareParseWeb tw loadUrl issued');
    } catch (e) {
      // 控制器未挂载时 loadUrl 会抛，onControllerAttached 会再调本函数
    }
  }

  /** r507：gate 类别 → 专用失败文案（sensitive 走拦截层文案，其余（login）走登录墙文案） */
  private twGateFailMessage(gate: string): string {
    return gate === 'login' ? TW_WEB_GATE_LOGIN_MESSAGE : TW_WEB_GATE_SENSITIVE_MESSAGE;
  }

  /** r506：定性行——每次提取只落一行（hit=video / images / mixed / error / timeout，timeout 带 stage 分清没渲染还是没提取到） */
  private logTwRenderHit(kind: string, n: number, stage: string = ''): void {
    if (this.twRenderHitLogged) {
      return;
    }
    this.twRenderHitLogged = true;
    logWarn(`ShareParse tw web hit=${kind} n=${n}${stage.length > 0 ? ` stage=${stage}` : ''}`);
  }

  /** r506：推特提取收尾（只生效一次）：停轮询与截止、停加载，再兑现承诺（与小红书 settle 同构） */
  private settleTwWeb(result: ShareParseResult | null, error: Error | null, reason: string): void {
    if (this.twSettled) {
      return;
    }
    this.twSettled = true;
    const elapsed: number = this.twStartAt > 0 ? Date.now() - this.twStartAt : 0;
    logInfo(`ShareParseWeb tw settle reason=${reason} elapsed=${elapsed}ms polls=${this.twPollCount}` +
      `${this.twSettleBest ? ' best=1' : ''}`);
    if (this.twPollTimer >= 0) {
      clearInterval(this.twPollTimer);
      this.twPollTimer = -1;
    }
    if (this.twDeadlineTimer >= 0) {
      clearTimeout(this.twDeadlineTimer);
      this.twDeadlineTimer = -1;
    }
    const res: ((r: ShareParseResult) => void) | null = this.twResolve;
    const rej: ((e: Error) => void) | null = this.twReject;
    this.twResolve = null;
    this.twReject = null;
    try {
      this.webController.stop();
    } catch (e) {
      // 控制器没挂上时调用会抛，忽略
    }
    if (result !== null && res !== null) {
      res(result);
    } else if (rej !== null) {
      rej(error !== null ? error : new Error(TW_WEB_FAIL_MESSAGE));
    }
  }

  // ==================== r605 YouTube 年龄门 Web 轨（带浏览器登录态） ====================

  /** r605：YouTube 登录态提取入口。加载 watch 页，注入轮询脚本读 ytInitialPlayerResponse。 */
  private extractYtViaWeb(url: string, quality: number = 1080, estSize: number = 0): Promise<ShareParseResult> {
    return new Promise<ShareParseResult>((resolve, reject) => {
      this.ytResolve = resolve;
      this.ytReject = reject;
      this.ytSettled = false;
      const ytGen: number = ++this.ytExtractGen;
      this.ytSabrGen = ytGen;
      this.ytMseFirstSeenAt = 0;
      this.ytSabrTrackMimes.clear();
      this.ytSabrPendingBatch = -1;
      this.ytSabrPendingDoneParts.clear();
      this.ytSabrFinalizing = false;
      this.ytSabrDrainPromise = null;
      this.ytSabrOverflow = false;
      this.ytSabrRegisterNote = '';
      this.ytSabrTitle = '';
      this.ytSabrFinalizePaths.clear();
      this.ytSabrIncomplete = false;
      this.ytSabrCheckpointKey = '';
      this.ytSabrKeepTracks = false;
      this.ytSabrKeepTrackPaths.clear();
      this.ytSabrResuming = false;
      if (this.ytSabrHardTimer >= 0) {
        clearTimeout(this.ytSabrHardTimer);
        this.ytSabrHardTimer = -1;
      }
      this.ytStartAt = Date.now();
      this.ytTargetUrl = url;
      this.ytLoadIssued = false;
      this.ytReloadIssued = false;
      this.ytPollCount = 0;
      this.ytSawData = false;
      this.ytHitLogged = false;
      this.ytMseLoggedN = -1;
      this.ytLastQuality = '';
      this.ytSabrRecording = false;
      ytSabrBusyGlobal = false;
      this.ytRecordQuality = quality > 0 ? quality : 1080;
      this.ytRecordEstSize = estSize > 0 ? estSize : 0;
      this.ytSabrTaskId = '';
      this.ytSabrDrained = false;
      this.ytSawMse = false;
      this.ytSabrVideoPath = '';
      this.ytSabrAudioPath = '';
      this.ytSabrChunkTotal = 0;
      this.ytSabrFileFd = -1;
      this.ytSabrPass = 0;
      // r615：增量录制状态复位
      this.ytSabrTrackFds.clear();
      this.ytSabrTrackBytes.clear();
      this.ytSabrTrackPaths.clear();
      this.ytSabrDrainIdx = 0;
      this.ytSabrLastCap = 0;
      this.ytSabrStallRounds = 0;
      this.ytSabrLastMseN = 0;
      this.ytSabNetLastFetch = 0;
      this.ytSabrRecStart = 0;
      this.ytSabrLastProgressLog = 0;
      this.ytVideoDuration = 0;
      this.ytVideoCurrent = 0;
      this.ytVideoEnded = false;
      this.ytLastCur = 0;
      this.ytCurStallRounds = 0;
      this.ytCurExhaustSeekAt = 0;
      this.ytCurExhaustFail = 0;
      this.ytCurSeekDrainIdx = -1;
      this.ytCurExhaustOff = false;
      this.ytCurSeekGap = false;
      this.ytCurShortAdvCount = 0;
      this.ytCurExhaustBufEnd = 0;
      this.ytCurPausedBoostCount = 0;
      this.ytSabrPassStartBufEnd = 0;
      this.ytSabrLastReloadAt = 0;
      this.ytSabrDrainIdxOffset = 0;
      this.ytSabrPassInitDone.clear();
      this.ytSabrSeamMs = 0;
      this.ytSabrSeamPending.clear();
      this.ytSabrSeamDone.clear();
      this.ytSabrSeamDropped.clear();
      this.ytSabrSeekCount = 0;
      try {
        // r615：默认不开驱动；判定为 SABR 录制后由 pollYtWeb 置 __sabDrive=1
        // r620：复位 seek 驱动状态
        this.webController.runJavaScript('try{window.__sabDrainIdx=0;window.__sabDrive=0;window.__sabLastCur=-1;window.__sabStallTicks=0;window.__sabSeekCount=0;window.__sabSeekStep=5;window.__sabNetProbe=null;window.__sabKeepAlive=0;window.__sabQSet=0;window.__sabRate=4;if(window.__sabKA){clearInterval(window.__sabKA);window.__sabKA=0;}}catch(e){}');
      } catch (e) {
        // 控制器未挂载，忽略
      }
      try {
        this.webController.setCustomUserAgent(YT_WEB_UA);
      } catch (e) {
        // 控制器未挂载时抛，忽略（挂载回调会补发导航）
      }
      logInfo(`ShareParseWeb yt start url=${url} recordQuality=${this.ytRecordQuality}p`);
      // r762：同链接有保留双轨（上次合成失败）先补合成，成功直接入库不重录；
      // 补合成期间 drained=true 挡 deadline，失败落回正常加载重录（轨仍保留）。
      // r772：先补合成保留双轨；无则查录制检查点（进程被杀时已录部分）
      const pending: SabrPendingMerge | null = this.readSabrPendingMerge(url) ??
        this.readSabrCheckpoint(url);
      if (pending !== null) {
        this.ytSabrDrained = true;
        this.ytSabrResuming = true;
        this.ytSabrKeepTracks = true;
        this.ytSabrKeepTrackPaths = new Set<string>([pending.videoPath, pending.audioPath]);
        this.ytSabrTaskId = pending.taskId.length > 0 &&
          DownloadEngine.getInstance().externalTaskStatus(pending.taskId) !== -1 ?
          pending.taskId : '';
        logInfo(`ShareParseWeb yt SABR 发现保留双轨，先补合成 stamp=${pending.stamp}`);
        this.tryResumeSabrPendingMerge(pending, ytGen).then((ok: boolean): void => {
          if (ytGen !== this.ytExtractGen || ok) {
            return;
          }
          this.ytSabrDrained = false;
          this.ytSabrResuming = false;
          this.ytSabrKeepTracks = false;
          this.ytSabrKeepTrackPaths.clear();
          this.ytSabrTaskId = '';
          this.ytSabrIncomplete = false;
          logWarn('ShareParseWeb yt SABR 补合成失败，落回重录（保留轨仍在）');
          this.tryStartYtLoad();
        }).catch((e: Error): void => {
          if (ytGen !== this.ytExtractGen) {
            return;
          }
          this.ytSabrDrained = false;
          this.ytSabrResuming = false;
          this.ytSabrKeepTracks = false;
          this.ytSabrKeepTrackPaths.clear();
          this.ytSabrTaskId = '';
          this.ytSabrIncomplete = false;
          logWarn(`ShareParseWeb yt SABR 补合成异常，落回重录: ${e.message}`);
          this.tryStartYtLoad();
        });
      } else {
        this.tryStartYtLoad();
      }
      // 页面自身 pageEnd 会触发一轮轮询；这里加定时兜底，防 pageEnd 早于脚本数据就绪
      this.ytPollTimer = setInterval(() => {
        if (ytGen === this.ytExtractGen) {
          this.pollYtWeb();
        }
      }, 700);
      this.armYtDeadline(ytGen);
    });
  }

  /** r771：20s deadline；no-render（页面没渲染）自动重载重试一次再判失败
   * （真机首次 no-render 超时、手动重试同链接即通） */
  private armYtDeadline(ytGen: number): void {
    this.ytDeadlineTimer = setTimeout(() => {
      if (ytGen !== this.ytExtractGen || this.ytSettled) {
        return;
      }
      // r615/r616：边播边录中、或已进入收尾合成入库（drained）时，20s deadline 都不收尾。
      if (this.ytSabrRecording || this.ytSabrDrained) {
        logInfo(`ShareParseWeb yt deadline 到达但 SABR 处理中(rec=${this.ytSabrRecording} drained=${this.ytSabrDrained})，交给状态机收尾`);
        return;
      }
      if (!this.ytSawData && !this.ytReloadIssued && this.ytTargetUrl.length > 0) {
        this.ytReloadIssued = true;
        logWarn(`ShareParseWeb yt no-render 自动重载重试 polls=${this.ytPollCount}`);
        try {
          this.webController.loadUrl(this.ytTargetUrl);
        } catch (e) {
          logWarn(`ShareParseWeb yt no-render 重载异常: ${(e as Error).message}`);
        }
        this.armYtDeadline(ytGen);
        return;
      }
      this.logYtHit(this.ytSawData ? 'no-url' : 'no-render');
      this.settleYtWeb(null, new Error(YT_WEB_FAIL_MESSAGE), 'timeout');
    }, 20000);
  }

  /** r605：控制器挂上后才真发导航（与其余三轨同构） */
  private tryStartYtLoad(): void {
    if (this.ytSettled || this.ytLoadIssued || this.ytTargetUrl.length === 0 ||
      this.ytSabrResuming) {
      return;
    }
    try {
      this.webController.loadUrl(this.ytTargetUrl);
      this.ytLoadIssued = true;
      logInfo('ShareParseWeb yt loadUrl issued');
    } catch (e) {
      // 控制器未挂载时抛，onControllerAttached 会再调本函数
    }
  }

  /** r605：定性行——每轨只落一行 */
  private logYtHit(kind: string): void {
    if (this.ytHitLogged) {
      return;
    }
    this.ytHitLogged = true;
    logWarn(`ShareParse yt web hit=${kind} polls=${this.ytPollCount}`);
  }

  /** r605：YouTube Web 收尾（只生效一次） */
  private settleYtWeb(result: ShareParseResult | null, error: Error | null, reason: string): void {
    // r768：幂等入口——迟到重复 settle 不得清新录制的全局忙标志/重复释放保活（GPT P1）
    if (this.ytSettled) {
      return;
    }
    this.clearYtSabrProgressText();
    // r758：录制任务卡失败收尾（已保存/取消不覆盖；completeExternal 已收尾的
    // status 已终态，failExternal 内部忽略）
    if (this.ytSabrTaskId.length > 0 && error !== null &&
      error.message.indexOf('已保存') < 0 && error.message.indexOf('录制完成') < 0 &&
      error.message.indexOf('录制已取消') < 0) {
      const failId: string = this.ytSabrTaskId;
      DownloadEngine.getInstance().failExternalTask(failId,
        `录制失败：${error.message}`).catch(() => {});
      // 文案统一带「录制失败」标记，会话层据此不退回候选弹窗
      if (error.message.indexOf('录制失败') < 0) {
        error = new Error(`录制失败：${error.message}`);
      }
    }
    // r758：录制结束恢复音量（best-effort，页面随后 stop/导航）
    try {
      this.webController.runJavaScript('try{var v=document.querySelector("video");if(v){v.muted=false;v.volume=1;}var mp=document.getElementById("movie_player");if(mp){if(mp.unMute)mp.unMute();if(mp.setVolume)mp.setVolume(100);}}catch(e){}');
    } catch (e) {}
    ytSabrBusyGlobal = false;
    // r768：保活统一在 settle 释放（合成完成/失败/取消都汇入此处），标志先清防重复扣减；
    // 合成中不提前 settle，保活覆盖录制+合成全程。release 内部引用计数+20s 合并窗口。
    if (this.ytSabrKeepAliveHeld) {
      this.ytSabrKeepAliveHeld = false;
      SniffBackgroundKeepAlive.release();
      logInfo('ShareParseWeb yt SABR录制后台保活已释放');
    }
    if (this.ytSettled) {
      return;
    }
    this.ytSettled = true;
    const elapsed: number = this.ytStartAt > 0 ? Date.now() - this.ytStartAt : 0;
    logInfo(`ShareParseWeb yt settle reason=${reason} elapsed=${elapsed}ms polls=${this.ytPollCount}`);
    if (this.ytPollTimer >= 0) {
      clearInterval(this.ytPollTimer);
      this.ytPollTimer = -1;
    }
    if (this.ytDeadlineTimer >= 0) {
      clearTimeout(this.ytDeadlineTimer);
      this.ytDeadlineTimer = -1;
    }
    // r626：任何收尾路径（含 timeout / dialog-closed / blocked-login 等提前收尾）
    // 都清一次 WebView 内的 keepalive 定时器。webController 是四平台共用、靠
    // loadUrl 复用的同一实例，stop() 未必销毁页面上下文，__sabKA 会在同页空转
    // 直到下次导航。幂等操作，正常合成路径（已清过一次）重复清无害。
    try {
      this.webController.runJavaScript('try{window.__sabDrive=0;window.__sabKeepAlive=0;if(window.__sabKA){clearInterval(window.__sabKA);window.__sabKA=0;}}catch(e){}');
    } catch (e) {
      // 控制器未挂载，忽略
    }
    const res: ((r: ShareParseResult) => void) | null = this.ytResolve;
    const rej: ((e: Error) => void) | null = this.ytReject;
    this.ytResolve = null;
    this.ytReject = null;
    try {
      this.webController.stop();
    } catch (e) {
      // 控制器没挂上时抛，忽略
    }
    if (result !== null && res !== null) {
      // r607：年龄门视频的 googlevideo 直链绑定登录会话，必须带 WebView 里的 YouTube Cookie
      // 否则 aria2 匿名请求被 googlevideo 拒绝、只回几十字节的错误体（真机 31B）。
      // 这里从 WebCookieManager 现读 youtube 登录态 Cookie，写进每个候选供下载器透传。
      try {
        let ytCookies: string = webview.WebCookieManager.fetchCookieSync('https://www.youtube.com/');
        if (ytCookies.length === 0) {
          ytCookies = webview.WebCookieManager.fetchCookieSync('https://m.youtube.com/');
        }
        if (ytCookies.length > 0) {
          let attached: number = 0;
          for (let i = 0; i < result.candidates.length; i++) {
            // 593修复(3820)：仅可信 YouTube/googlevideo 域名附登录 Cookie
            const host: string = hostOf(result.candidates[i].url).toLowerCase();
            if (host === 'youtube.com' || host.endsWith('.youtube.com') ||
              host.endsWith('.googlevideo.com') || host === 'googlevideo.com') {
              result.candidates[i].cookies = ytCookies;
              attached++;
            }
          }
          logInfo(`ShareParseWeb yt 附登录 Cookie 长度=${ytCookies.length} 候选=${attached}/${result.candidates.length}`);
        } else {
          logWarn('ShareParseWeb yt 未读到 YouTube 登录 Cookie，直链可能鉴权失败');
        }
      } catch (e) {
        logWarn('ShareParseWeb yt 读 Cookie 失败，直链按匿名下载');
      }
      res(result);
    } else if (rej !== null) {
      rej(error !== null ? error : new Error(YT_WEB_FAIL_MESSAGE));
    }
  }

  /** r605：一轮 YouTube 播放器数据轮询。pr 命中→组装；否则用 <video>/perf 明文直链兜底。 */
  private pollYtWeb(): void {
    if (this.ytSettled || this.ytSabrResuming) {
      return;
    }
    try {
      const qLabel: string = this.ytRecordQuality >= 1080 ? 'hd1080' :
        this.ytRecordQuality >= 720 ? 'hd720' :
        this.ytRecordQuality >= 480 ? 'large' : 'medium';
      this.webController.runJavaScript(YT_POLL_SCRIPT.split('hd1080').join(qLabel)).then((raw: string) => {
        if (this.ytSettled) {
          return;
        }
        let payload: string = raw ?? '';
        // ArkWeb 把字符串结果再包一层引号，按老办法解包
        if (payload.startsWith('"')) {
          try {
            payload = JSON.parse(payload) as string;
          } catch (e) {
            payload = '';
          }
        }
        if (payload.length === 0) {
          return;
        }
        const obj: Object | null = (() => {
          try {
            return JSON.parse(payload) as Object;
          } catch (e) {
            return null;
          }
        })();
        const d: Record<string, Object> | null = obj !== null ? spRecOf(obj) : null;
        if (d === null) {
          return;
        }
        this.ytPollCount++;
        const pr: string = typeof d['pr'] === 'string' ? d['pr'] as string : '';
        const v: string = typeof d['v'] === 'string' ? d['v'] as string : '';
        const titleText: string = typeof d['title'] === 'string' ? d['title'] as string : '';
        const status: string = typeof d['status'] === 'string' ? d['status'] as string : '';
        const qualityNow: string = typeof d['q'] === 'string' ? d['q'] as string : '';
        if (qualityNow.length > 0 && qualityNow !== this.ytLastQuality) {
          this.ytLastQuality = qualityNow;
          logInfo(`ShareParseWeb yt 录制画质 q=${qualityNow}`);
        }
        // r618：SABR/MSE 场景标记。播放器一旦走 SourceBuffer.appendBuffer，
        // 就说明是自适应流，<video>.currentSrc / playerResponse 里的 googlevideo 地址
        // 都是 SABR 协商端点，GET 只会回 31B sabr.malformed_config，绝不能当直链 settle。
        let sabrScene: boolean = false;
        // r615：读 <video> 进度，判定「录到片尾」
        try {
          this.ytVideoDuration = typeof d['dur'] === 'number' ? d['dur'] as number : 0;
          this.ytVideoCurrent = typeof d['cur'] === 'number' ? d['cur'] as number : 0;
          this.ytVideoBufferedEnd = typeof d['buf'] === 'number' ? d['buf'] as number : 0;
          this.ytVideoEnded = d['ended'] === 1;
          this.ytVideoPaused = d['paused'] === 1;
          const hintRaw: string = typeof d['hint'] === 'string' ? d['hint'] as string : '';
          if (hintRaw.length > 0) {
            this.ytVideoHint = hintRaw;
          }
          // r620：读 seek 驱动累计次数（注入脚本每轮回传）
          const seekN: number = typeof d['seek'] === 'number' ? d['seek'] as number : -1;
          if (seekN >= 0) {
            this.ytSabrSeekCount = seekN;
          }
        } catch (e) {}
        // r621：读 SABR 网络诊断——判断「分片冻结」时客户端是否还在发请求
        try {
          const netRaw: string = typeof d['net'] === 'string' ? d['net'] as string : '';
          if (netRaw.length > 0) {
            const no: Object | null = JSON.parse(netRaw) as Object;
            if (no !== null) {
              const nrec: Record<string, Object> = no as Record<string, Object>;
              this.ytSabNetXhr = typeof nrec['x'] === 'number' ? nrec['x'] as number : 0;
              this.ytSabNetFetch = typeof nrec['f'] === 'number' ? nrec['f'] as number : 0;
              this.ytSabNetLastXhr = typeof nrec['lx'] === 'number' ? nrec['lx'] as number : 0;
              this.ytSabNetLastFetch = typeof nrec['lf'] === 'number' ? nrec['lf'] as number : 0;
              const nh: string = typeof nrec['h'] === 'string' ? nrec['h'] as string : '';
              if (nh.length > 0 && this.ytSabNetHost.length === 0) {
                this.ytSabNetHost = nh;
                logInfo(`ShareParseWeb yt SABR网络端点 host=${nh} sample=${typeof nrec['s'] === 'string' ? nrec['s'] as string : ''}`);
              }
              // r622：详细抓包诊断（XHR/fetch 的 method/path/status/响应魔数）
              this.ytSabNetDiag = `XHR[${nrec['xm'] || '-'} ${nrec['xp'] || '-'} st=${nrec['xs'] || 0} body=${nrec['bl'] || 0} resp=${nrec['rl'] || 0} head=${nrec['rh'] || '-'}] FETCH[${nrec['fm'] || '-'} ${nrec['fp'] || '-'} st=${nrec['fst'] || 0} ct=${nrec['fc'] || '-'} body=${nrec['fb'] || 0}] s=${typeof nrec['fsample'] === 'string' && (nrec['fsample'] as string).length > 0 ? nrec['fsample'] as string : (typeof nrec['s'] === 'string' ? nrec['s'] as string : '-')}`;
            }
          }
        } catch (e) {}
        // r611/r612/r615：MSE 分片探针 + 边播边录状态机。
        const mseRaw: string = typeof d['mse'] === 'string' ? d['mse'] as string : '';
        if (mseRaw.length > 0) {
          const mseObj: Object | null = (() => {
            try { return JSON.parse(mseRaw) as Object; } catch (e) { return null; }
          })();
          if (mseObj !== null) {
            const mse: Record<string, Object> = mseObj as Record<string, Object>;
            const n: number = typeof mse['n'] === 'number' ? mse['n'] as number : 0;
            const droppedN: number = typeof mse['dropped'] === 'number' ? mse['dropped'] as number : 0;
            if (droppedN > 0 && !this.ytSabrIncomplete) {
              this.ytSabrIncomplete = true;
              logWarn(`ShareParseWeb yt SABR 未识别轨分片已丢弃 n=${droppedN}，标记不完整`);
            }
            const cap: number = typeof mse['cap'] === 'number' ? mse['cap'] as number : 0;
            // r618：只要探针看到分片（n>0），即确认播放器在走 MSE 自适应流 ——
            // 这条视频不存在可直接 GET 的 progressive 直链，video-src 都是 SABR 协商端点。
            // 写入持久字段，后续即使某轮探针数据缺失也不会漏判。
            if (n > 0) {
              sabrScene = true;
              this.ytSawMse = true;
            }
            if (n > 0 && n !== this.ytMseLoggedN) {
              this.ytMseLoggedN = n;
              const bytes: number = typeof mse['bytes'] === 'number' ? mse['bytes'] as number : 0;
              logInfo(`ShareParseWeb yt MSE探针 n=${n} bytes=${bytes} cap=${cap} tracks=${JSON.stringify(mse['tracks'])} heads=${JSON.stringify(mse['heads'])}`);
            }
            // r618：阈值 8→4 —— 分片节奏慢时 video-src 会在 cap<8 时抢跑 settle，
            // 把 SABR 端点当直链交出去（31B malformed_config）。降到 4 让录制尽早启动。
            if (cap >= 4 && !this.ytSabrRecording && !this.ytSabrDrained) {
              this.ytSabrRecording = true;
              ytSabrBusyGlobal = true;
              // r768：录制一启动就申请后台保活（AVSession+dataTransfer/audioPlayback 合并长时任务）。
              // 真机日志：此前只有 dataTransfer，切后台播放器被系统暂停、cur 冻结显不动；
              // 旁听/音频早已走此正门，SABR 录制漏接。settleYtWeb 统一释放。
              if (!this.ytSabrKeepAliveHeld) {
                this.ytSabrKeepAliveHeld = true;
                SniffBackgroundKeepAlive.acquire();
                logInfo('ShareParseWeb yt SABR录制后台保活已申请（AVSession+audioPlayback）');
              }
              this.ytSabrShownRatioFloor = 0;
              this.ytPausedBufEndSnapshot = -1;
              this.ytSabrChunkTotal = cap;
              this.ytSabrRecStart = Date.now();
              this.ytSabrTitle = titleText;
              this.ytSabrLastCap = cap;
              this.ytSabrLastMseN = n;
              this.ytSabrStallRounds = 0;
              try { this.webController.runJavaScript('try{window.__sabDrive=1;}catch(e){}'); } catch (e) {}
              logInfo(`ShareParseWeb yt SABR增量录制启动 cap=${cap} —— 静音4x播放边播边录`);
              this.ytSabrProgressText = this.ytFormatProgressText();
              // r758：建下载任务卡并通知关弹窗，录制在常驻宿主后台继续
              const recTitle: string = titleText.length > 0 ? titleText : 'YouTube视频';
              DownloadEngine.getInstance().startExternalTask(
                'youtube-sabr://' + this.ytTargetUrl,
                sanitizeFileName(recTitle.substring(0, 80) + '.mp4'),
                this.ytRecordEstSize).then((id: string) => {
                this.ytSabrTaskId = id;
                logInfo(`ShareParseWeb yt 录制任务卡已建 id=${id} title=${recTitle}`);
                this.onYtRecordingStarted();
              }).catch((e: Error) => {
                logWarn(`ShareParseWeb yt 录制任务卡建失败（弹窗内继续录）: ${e.message}`);
              });
              // 首轮先建轨文件并落已有的分片
              this.sabrIncrementalDrain();
            } else if (this.ytSabrRecording) {
              // r758：任务卡取消/删除/暂停感知（暂停=停录保存部分，取消=丢弃）
              if (this.ytSabrTaskId.length > 0) {
                const extStatus: number =
                  DownloadEngine.getInstance().externalTaskStatus(this.ytSabrTaskId);
                if (extStatus === -1 || extStatus === 5) {
                  logInfo('ShareParseWeb yt 录制任务已被取消/删除，停止录制');
                  try { this.webController.runJavaScript('try{window.__sabDrive=0;}catch(e){}'); } catch (e) {}
                  this.ytSabrRecording = false;
                  ytSabrBusyGlobal = false;
                  // r772：主动取消丢弃——检查点清单一并清，防重试补合成已取消残片
                  this.clearSabrCheckpoint(this.ytTargetUrl, this.ytSabrRecStart);
                  this.cleanupSabrTempFiles('', '');
                  this.settleYtWeb(null, new Error('录制已取消'), 'sabr-canceled');
                  return;
                }
                if (extStatus === 2 && !this.ytSabrFinalizing) {
                  logInfo('ShareParseWeb yt 录制任务被暂停，停录保存已录部分');
                  this.ytSabrIncomplete = true;
                  this.sabrFinalize(titleText);
                  return;
                }
              }
              // r761：重载续录后新页面 __sabDrive 丢失，每轮幂等补置
              try { this.webController.runJavaScript('try{window.__sabDrive=1;}catch(e){}'); } catch (e) {}
              // r615：后续每轮增量 drain 新分片，并推进收尾判定
              this.sabrIncrementalDrain();
              // r757：stall 看 MSE 总片数 n 无新增，不看 cap（cap 是未取缓存，
              // drain 正常时本就不涨，旧判定把正常消费误判成停滞）
              if (n <= this.ytSabrLastMseN) {
                this.ytSabrStallRounds++;
              } else {
                this.ytSabrStallRounds = 0;
              }
              this.ytSabrLastMseN = n;
              this.ytSabrLastCap = cap;
              this.sabrMaybeFinalize(titleText);
            }
          }
        }
        // r612/r615：录制/落盘期间不 settle（否则 stop() 会中断分片 append 与 drain）
        if (this.ytSabrRecording || this.ytSabrDrained) {
          return;
        }
        // r618：SABR 场景（已看到 MSE 分片）下，pr / video-src 里的 googlevideo
        // 地址是 SABR 协商端点，GET 只会回 31B malformed_config。此时绝不能当直链
        // settle，只能靠录制状态机收尾。若录制尚未启动（cap 还太小），继续等下一轮分片。
        if (sabrScene || this.ytSawMse) {
          return;
        }
        if (pr.length > 0) {
          this.ytSawData = true;
          try {
            const result: ShareParseResult = ShareParser.youtubeWebResultFromJson(pr);
            this.logYtHit('player-response');
            this.settleYtWeb(result, null, 'success-player');
            return;
          } catch (e) {
            // pr 拿到但组装失败（可能无直链/SABR）——落到下面的明文直链兜底，不急收尾
          }
        }
        if (v.length > 0) {
          try {
            const result: ShareParseResult = ShareParser.youtubeWebDirectResult(v, titleText);
            this.logYtHit('video-src');
            this.settleYtWeb(result, null, 'success-video-src');
            return;
          } catch (e) {
            // 明文地址不合法，继续等下一轮
          }
        }
        // status 明确是年龄门/登录墙且长时间无数据：提前给引导文案（连 5 轮）
        if ((status === 'LOGIN_REQUIRED' || status === 'UNPLAYABLE') && this.ytPollCount >= 8) {
          this.logYtHit('login-required');
          logLoginHint(LOGIN_HINT_YOUTUBE_AGE);
          this.settleYtWeb(null, new Error(LOGIN_HINT_YOUTUBE_AGE), 'blocked-login');
        }
      }).catch((e: Error) => {
        // 轮询脚本执行失败（页面导航中）忽略，等下一轮或截止
      });
    } catch (e) {
      // runJavaScript 抛（页面未就绪）忽略
    }
  }

  /**
   * r615：增量 drain——把 JS 侧当前缓存的全部分片取回，按轨追加到持久 fd。
   * 由 pollYtWeb 每轮（700ms）调用，边播边落盘；不 close fd、不合成了结。
   * 音频/视频分轨靠 SourceBuffer 实例的轨 id（t0/t1），不依赖读不到的 mimeType。
   */
  /** 幂等关闭全部 SABR 轨 fd（593修复 3780：重复调用不重复 close） */
  private closeSabrTrackFds(): void {
    const fds: number[] = Array.from(this.ytSabrTrackFds.values());
    this.ytSabrTrackFds.clear();
    for (const fd of fds) {
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e) {
          // 已关闭
        }
      }
    }
    this.ytSabrFileFd = -1;
  }

  private sabrIncrementalDrain(): void {
    // r759：无进展看门狗——录制中缓存有片但落盘进度 12s 未刷新（毒批次类停摆
    // promise 秒退、旧看门狗永不触发），打日志并强制一轮 drain 自愈
    if (this.ytSabrRecording && this.ytSabrLastCap > 0 &&
      this.ytSabrDrainProgressAt > 0 && Date.now() - this.ytSabrDrainProgressAt > 12000 &&
      Date.now() - this.ytSabrWatchdogLogAt > 12000) {
      this.ytSabrWatchdogLogAt = Date.now();
      logWarn(`ShareParseWeb yt SABR drain 无进展看门狗：cap=${this.ytSabrLastCap} ` +
        `落盘停滞 ${Date.now() - this.ytSabrDrainProgressAt}ms，强制 drain 自愈`);
      this.ytSabrDrainPromise = null;
      this.ytSabrDraining = false;
    }
    // 看门狗：promise 非空且无进展超 12s（runJavaScript 卡死/异常路径），logWarn 强制清 promise 与 draining 后继续本轮
    if (this.ytSabrDrainPromise !== null) {
      const held: number = this.ytSabrDrainProgressAt > 0 ? Date.now() - this.ytSabrDrainProgressAt : 0;
      if (held > 12000) {
        logWarn(`ShareParseWeb yt SABR drain 看门狗：promise 挂起 ${held}ms 未清，强制解锁继续本轮`);
        this.ytSabrDrainPromise = null;
        this.ytSabrDraining = false;
        this.ytSabrDrainStartAt = 0;
      } else {
        return;
      }
    }
    const gen: number = this.ytSabrGen;
    const drainGen: number = ++this.ytSabrDrainGen;
    this.ytSabrDrainStartAt = Date.now();
    this.ytSabrDrainProgressAt = Date.now();
    this.ytSabrDrainPromise = this.sabrDrainLoop(gen, drainGen).finally(() => {
      // 代次校验：看门狗重建的新锁（drainGen 已变）不会被旧 promise 的 finally 清掉
      if (drainGen === this.ytSabrDrainGen) {
        this.ytSabrDrainPromise = null;
        this.ytSabrDrainStartAt = 0;
      }
    });
  }

  /** 分批 drain：每批落盘成功才 ACK 移除，字节预算内连续取批 */
  private async sabrDrainLoop(gen: number, drainGen: number): Promise<void> {
    let budget: number = 32 * 1024 * 1024;
    while (budget > 0 && gen === this.ytSabrGen && drainGen === this.ytSabrDrainGen && !this.ytSabrFinalizing) {
      const used: number = await this.sabrDrainInner(gen, drainGen);
      if (used <= 0) {
        break;
      }
      budget -= used;
    }
  }

  private async sabrDrainInner(gen: number, drainGen: number): Promise<number> {
    const tag: string = 'ShareParseWeb yt SABR';
    // r761 GPT P1：记下起始 pass，重载跨导航返回的旧页批次整批丢弃，防按新 pass 规则误写/误 ACK
    const startPass: number = this.ytSabrPass;
    if (this.ytSabrDraining) {
      return 0;
    }
    this.ytSabrDraining = true;
    let raw: string = '';
    try {
      // r757：10s 超时兜底——runJavaScript 载荷过大时可能永不 resolve，
      // 无超时会让 ytSabrDrainPromise 重入锁永久占用、drain 停摆。
      // 超时后 pending batch 保留，下轮原样重取，pendingDoneParts 去重不丢片。
      raw = await Promise.race([
        this.webController.runJavaScript(YT_SABR_DRAIN_SCRIPT),
        new Promise<string>((_resolve: (v: string) => void, reject: (e: Error) => void): void => {
          setTimeout((): void => { reject(new Error('drain runJavaScript 10s 超时')); }, 10000);
        })
      ]);
    } catch (e) {
      logWarn(`${tag} drain 取片失败（下轮重取）: ${(e as Error).message}`);
      this.ytSabrDraining = false;
      return -1;
    }
    this.ytSabrDraining = false;
    // 593修复(4022)：await 后代次已变（新一轮提取）则整批丢弃
    // r758：看门狗已强制解锁重建（drainGen 变）时旧 inner 整批丢弃，防双 loop 并发写同一批
    if (gen !== this.ytSabrGen || drainGen !== this.ytSabrDrainGen || startPass !== this.ytSabrPass) {
      return 0;
    }
    let payload: string = raw ?? '';
    if (payload.startsWith('"')) {
      try { payload = JSON.parse(payload) as string; } catch (e) {
        logWarn(`${tag} drain 载荷解包失败 len=${payload.length}（下轮重取）`);
        return -1;
      }
    }
    if (payload.length === 0) {
      logWarn(`${tag} drain 载荷为空（下轮重取）`);
      return -1;
    }
    const obj: Object | null = (() => {
      try { return JSON.parse(payload) as Object; } catch (e) { return null; }
    })();
    if (obj === null) {
      logWarn(`${tag} drain 载荷 JSON 解析失败 len=${payload.length}（下轮重取）`);
      return -1;
    }
    const d: Record<string, Object> = obj as Record<string, Object>;
    if (typeof d['overflow'] === 'number' && (d['overflow'] as number) !== 0) {
      this.ytSabrOverflow = true;
    }
    const batchId: number = typeof d['batch'] === 'number' ? d['batch'] as number : -1;
    const parts: Object[] | null = spArrOf(d['parts']);
    if (parts === null || parts.length === 0) {
      const remain: number = typeof d['remaining'] === 'number' ? d['remaining'] as number : 0;
      if (remain > 0 && batchId >= 0) {
        // r759：毒批次（pending n=0）自愈——主动 ACK 清除后继续 loop 取片，不再静默停摆
        logWarn(`${tag} drain 空批次毒 pending batch=${batchId} remaining=${remain}，ACK 清除自愈`);
        const healed: boolean = await this.sabrAckBatch(batchId, 0);
        return healed ? 1 : -1;
      }
      return remain > 0 ? -1 : 0;
    }
    if (batchId >= 0 && batchId === this.ytSabrPendingBatch &&
      this.ytSabrPendingDoneParts.size >= parts.length) {
      // 上批已落盘但 ACK 丢失：只补 ACK，不重复写；补 ACK 再失败则断 loop 等下轮 poll，防 3s 一轮空转
      const reAckOk: boolean = await this.sabrAckBatch(batchId, parts.length);
      return reAckOk ? 1 : -1;
    }
    let added: number = 0;
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const baseDir: string = ctx.filesDir;
      const stamp: number = this.ytSabrRecStart > 0 ? this.ytSabrRecStart : Date.now();
      for (let i: number = 0; i < parts.length; i++) {
        if (drainGen !== this.ytSabrDrainGen) {
          return 0;
        }
        if (batchId === this.ytSabrPendingBatch && this.ytSabrPendingDoneParts.has(i)) {
          continue;
        }
        const part: Record<string, Object> = parts[i] as Record<string, Object>;
        const mime: string = typeof part['m'] === 'string' ? part['m'] as string : '';
        const b64: string = typeof part['b'] === 'string' ? part['b'] as string : '';
        let tk: string = typeof part['t'] === 'string' ? part['t'] as string : '';
        if (b64.length === 0) {
          continue;
        }
        let bytes: Uint8Array;
        try {
          bytes = new util.Base64Helper().decodeSync(b64);
        } catch (e) {
          continue;
        }
        if (bytes.byteLength === 0) {
          continue;
        }
        if (tk.length === 0) {
          tk = mime.indexOf('audio') >= 0 ? 'ta' : 'tv';
        }
        if (mime.length > 0) {
          this.ytSabrTrackMimes.set(tk, mime);
        }
        // r761/r762：轨文件已有内容后到的 EBML init 头剥掉（续录 pass 重载
        // init、画质切换 re-init），防 webm 中段重复头丢段；init+cluster
        // 合并片只剥头、保留 cluster 部分，不整片丢。仍走下方记账与 ACK。
        // r763：init段解析 TimestampScale(2AD7B1)，非1ms时cluster ts换算
        if (bytes.byteLength >= 4 && bytes[0] === 0x1A && bytes[1] === 0x45 &&
          bytes[2] === 0xDF && bytes[3] === 0xA3) {
          const scanN: number = Math.min(bytes.byteLength, 8192);
          for (let bi: number = 0; bi + 5 < scanN; bi++) {
            if (bytes[bi] === 0x2A && bytes[bi + 1] === 0xD7 && bytes[bi + 2] === 0xB1) {
              const szByte: number = bytes[bi + 3];
              let szLen: number = 1;
              let szMask: number = 0x80;
              while (szLen <= 8 && (szByte & szMask) === 0) {
                szLen++;
                szMask >>= 1;
              }
              if (szLen <= 8 && bi + 3 + szLen < scanN) {
                let sz: number = szByte & (0xFF >> szLen);
                for (let k: number = 1; k < szLen; k++) {
                  sz = sz * 256 + bytes[bi + 3 + k];
                }
                const vAt: number = bi + 3 + szLen;
                if (sz > 0 && sz <= 8 && vAt + sz <= scanN) {
                  let scale: number = 0;
                  for (let k: number = 0; k < sz; k++) {
                    scale = scale * 256 + bytes[vAt + k];
                  }
                  if (scale > 0) {
                    this.ytSabrTsScale.set(tk, scale);
                  }
                }
              }
              break;
            }
          }
        }
        let skipInitWrite: boolean = false;
        if (this.ytSabrTrackFds.has(tk) &&
          (this.ytSabrTrackBytes.get(tk) as number) > 0 &&
          bytes.byteLength >= 4 &&
          bytes[0] === 0x1A && bytes[1] === 0x45 &&
          bytes[2] === 0xDF && bytes[3] === 0xA3) {
          this.ytSabrPassInitDone.add(tk);
          let clusterAt: number = -1;
          for (let bi: number = 16; bi + 4 <= bytes.byteLength; bi++) {
            if (bytes[bi] === 0x1F && bytes[bi + 1] === 0x43 &&
              bytes[bi + 2] === 0xB6 && bytes[bi + 3] === 0x75) {
              clusterAt = bi;
              break;
            }
          }
          if (clusterAt > 0) {
            logInfo(`${tag} 分段续录剥 init 头 pass=${this.ytSabrPass} track=${tk} head=${clusterAt}B keep=${bytes.byteLength - clusterAt}B`);
            bytes = bytes.slice(clusterAt);
          } else {
            skipInitWrite = true;
            logInfo(`${tag} 分段续录跳过 init 片 pass=${this.ytSabrPass} track=${tk} len=${bytes.byteLength}`);
          }
        }
        // r763：接缝去重过滤（init 已剥）；过滤后为空仍记账 ACK，不落盘
        if (!skipInitWrite && this.ytSabrSeamMs > 0 && !this.ytSabrSeamDone.has(tk)) {
          bytes = this.sabrSeamFilter(tk, bytes);
          if (bytes.byteLength === 0) {
            skipInitWrite = true;
          }
        }
        if (!this.ytSabrTrackFds.has(tk)) {
          const p: string = `${baseDir}/sabr_${stamp}_${tk}.webm`;
          const fd: number = fs.openSync(p,
            fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC).fd;
          this.ytSabrTrackFds.set(tk, fd);
          this.ytSabrTrackPaths.set(tk, p);
          this.ytSabrTrackBytes.set(tk, 0);
          MediaHelper.registerTempFile(p);
        }
        const cur: number = this.ytSabrTrackBytes.get(tk) as number;
        if (!skipInitWrite) {
        // 593残余(4075)：按实际写入字节补写，失败回滚游标且不 ACK 该片
        let written: number = 0;
        while (written < bytes.byteLength) {
          const rest: ArrayBuffer = bytes.buffer.slice(
            bytes.byteOffset + written, bytes.byteOffset + bytes.byteLength);
          const n: number = fs.writeSync(this.ytSabrTrackFds.get(tk) as number, rest,
            { offset: cur + written, length: rest.byteLength });
          if (n <= 0 || n > rest.byteLength) {
            throw new Error(`SABR 短写无法补齐 tk=${tk} written=${written}/${bytes.byteLength}`);
          }
          written += n;
        }
        this.ytSabrTrackBytes.set(tk, cur + bytes.byteLength);
        added += bytes.byteLength;
        }
        if (batchId >= 0) {
          if (batchId !== this.ytSabrPendingBatch) {
            this.ytSabrPendingBatch = batchId;
            this.ytSabrPendingDoneParts.clear();
          }
          this.ytSabrPendingDoneParts.add(i);
        }
      }
      const gtotal: number = typeof d['gtotal'] === 'number' ? d['gtotal'] as number : 0;
      this.ytSabrDrainIdx = this.ytSabrDrainIdxOffset + gtotal + parts.length;
      if (added > 0) {
        logInfo(`${tag} 增量落盘 +${added}B 累计片=${this.ytSabrDrainIdx} 轨字节=${JSON.stringify(Array.from(this.ytSabrTrackBytes.entries()))}`);
        this.maybeWriteSabrCheckpoint();
        this.ytSabrDrainProgressAt = Date.now();
      }
      // 全批落盘成功才确认移除（593残余 440）
      if (batchId >= 0) {
        await this.sabrAckBatch(batchId, parts.length);
      }
      return Math.max(added, 1);
    } catch (e) {
      logWarn(`${tag} 增量落盘异常（不 ACK，下轮重取）: ${(e as Error).message}`);
      return 0;
    }
  }


  /** r763：在 buf 中找合法 WebM Cluster 头（1F43B675+size vint+紧随 E7 Timestamp）。
   * 返回 [offset, tsMs]；无合法头返回 [-1,-1]；尾部疑似半个头返回 [-2, keepFrom]。 */
  private sabrFindCluster(buf: Uint8Array, from: number): number[] {
    for (let i: number = from; i + 4 <= buf.byteLength; i++) {
      if (buf[i] !== 0x1F || buf[i + 1] !== 0x43 || buf[i + 2] !== 0xB6 || buf[i + 3] !== 0x75) {
        continue;
      }
      if (i + 16 > buf.byteLength) {
        return [-2, i];
      }
      // cluster size vint
      let pos: number = i + 4;
      const first: number = buf[pos];
      if (first === 0) {
        continue;
      }
      let vintLen: number = 1;
      let mask: number = 0x80;
      while (vintLen <= 8 && (first & mask) === 0) {
        vintLen++;
        mask >>= 1;
      }
      if (vintLen > 8 || pos + vintLen >= buf.byteLength) {
        continue;
      }
      pos += vintLen;
      // Timestamp 通常紧随，Void/CRC 可在前：64B 内找 E7
      let e7At: number = -1;
      const scanEnd: number = Math.min(buf.byteLength, pos + 64);
      for (let q: number = pos; q < scanEnd; q++) {
        if (buf[q] === 0xE7) {
          e7At = q;
          break;
        }
      }
      if (e7At < 0) {
        continue;
      }
      pos = e7At + 1;
      const tsFirst: number = buf[pos];
      if (tsFirst === 0) {
        continue;
      }
      let tsLen: number = 1;
      let tsMask: number = 0x80;
      while (tsLen <= 8 && (tsFirst & tsMask) === 0) {
        tsLen++;
        tsMask >>= 1;
      }
      if (tsLen > 8 || pos + tsLen > buf.byteLength) {
        continue;
      }
      let tsSize: number = tsFirst & (0xFF >> tsLen);
      for (let k: number = 1; k < tsLen; k++) {
        tsSize = tsSize * 256 + buf[pos + k];
      }
      pos += tsLen;
      if (tsSize <= 0 || tsSize > 8 || pos + tsSize > buf.byteLength) {
        continue;
      }
      let ts: number = 0;
      for (let k: number = 0; k < tsSize; k++) {
        ts = ts * 256 + buf[pos + k];
      }
      // 校验 ts 在接缝附近窗口内，防压缩数据假头
      if (ts < this.ytSabrSeamMs - 30000 || ts > this.ytSabrSeamMs + 180000) {
        continue;
      }
      return [i, ts];
    }
    return [-1, -1];
  }

  /** r763：接缝过滤——丢弃 ts<seam-600ms 的 cluster，首个达标 cluster 起全保留。
   * 返回应落盘字节（可为空）；pending 跨 chunk 缓冲，上限兜底全量 flush 不丢数据。 */
  private sabrSeamFilter(tk: string, bytes: Uint8Array): Uint8Array {
    const tag: string = 'ShareParseWeb yt SABR';
    if (this.ytSabrSeamMs <= 0 || this.ytSabrSeamDone.has(tk)) {
      return bytes;
    }
    const prev: Uint8Array | undefined = this.ytSabrSeamPending.get(tk);
    let buf: Uint8Array;
    if (prev !== undefined && prev.byteLength > 0) {
      buf = new Uint8Array(prev.byteLength + bytes.byteLength);
      buf.set(prev, 0);
      buf.set(bytes, prev.byteLength);
    } else {
      buf = bytes;
    }
    const threshold: number = this.ytSabrSeamMs - 600;
    let dropped: number = this.ytSabrSeamDropped.get(tk) ?? 0;
    while (true) {
      const hit: number[] = this.sabrFindCluster(buf, 0);
      if (hit[0] === -2) {
        // 尾部半个头：头前字节属已丢 cluster，保留尾部等下片
        dropped += hit[1];
        buf = buf.slice(hit[1]);
        break;
      }
      if (hit[0] < 0) {
        // 无合法头：只留尾部 32B 防半头，其余属重叠段丢弃；超上限兜底全量保留
        if (buf.byteLength > 1048576) {
          logWarn(`${tag} 接缝过滤兜底flush pass=${this.ytSabrPass} track=${tk} pending=${buf.byteLength}B seam=${this.ytSabrSeamMs}ms，未找到cluster头全量保留不丢数据`);
          this.ytSabrSeamDone.add(tk);
          this.ytSabrSeamPending.delete(tk);
          this.ytSabrSeamDropped.set(tk, dropped);
          return buf;
        }
        if (buf.byteLength > 32) {
          dropped += buf.byteLength - 32;
          buf = buf.slice(buf.byteLength - 32);
        }
        break;
      }
      const at: number = hit[0];
      const scaleNs: number = this.ytSabrTsScale.get(tk) ?? 1000000;
      const ts: number = Math.round(hit[1] * scaleNs / 1000000);
      if (ts >= threshold) {
        dropped += at;
        logInfo(`${tag} 接缝拼接 pass=${this.ytSabrPass} track=${tk} clusterTs=${ts}ms seam=${this.ytSabrSeamMs}ms gap=${ts - this.ytSabrSeamMs}ms dropped=${dropped}B`);
        this.ytSabrSeamDone.add(tk);
        this.ytSabrSeamPending.delete(tk);
        this.ytSabrSeamDropped.set(tk, dropped);
        return buf.slice(at);
      }
      // 该 cluster 在接缝前：找下一个 cluster 头，整段丢弃；无下一个则等下片
      const next: number[] = this.sabrFindCluster(buf, at + 4);
      if (next[0] === -2) {
        dropped += next[1];
        buf = buf.slice(next[1]);
        break;
      }
      if (next[0] < 0) {
        if (buf.byteLength > 8388608) {
          logWarn(`${tag} 接缝过滤兜底flush pass=${this.ytSabrPass} track=${tk} pending=${buf.byteLength}B seam=${this.ytSabrSeamMs}ms clusterTs=${ts}ms，全量保留`);
          this.ytSabrSeamDone.add(tk);
          this.ytSabrSeamPending.delete(tk);
          this.ytSabrSeamDropped.set(tk, dropped);
          return buf;
        }
        break;
      }
      // 长cluster跨seam：下一cluster已越过seam+600，本cluster含接缝内容，保留拼接
      const nextTs: number = Math.round(next[1] * scaleNs / 1000000);
      if (nextTs > this.ytSabrSeamMs + 600) {
        dropped += at;
        logInfo(`${tag} 接缝拼接(长cluster跨seam) pass=${this.ytSabrPass} track=${tk} clusterTs=${ts}ms nextTs=${nextTs}ms seam=${this.ytSabrSeamMs}ms dropped=${dropped}B`);
        this.ytSabrSeamDone.add(tk);
        this.ytSabrSeamPending.delete(tk);
        this.ytSabrSeamDropped.set(tk, dropped);
        return buf.slice(at);
      }
      dropped += next[0];
      buf = buf.slice(next[0]);
    }
    this.ytSabrSeamPending.set(tk, buf);
    this.ytSabrSeamDropped.set(tk, dropped);
    return new Uint8Array(0);
  }

  /** r763：收尾前处理接缝 pending——只写首个达标 cluster 起的数据，
   * 纯重叠段 pending 丢弃不盲写（防尾部重复）；无达标头同样丢弃并打日志 */
  private sabrFlushSeamPending(): void {
    for (const entry of Array.from(this.ytSabrSeamPending.entries())) {
      const tk: string = entry[0];
      let buf: Uint8Array = entry[1];
      if (buf.byteLength === 0 || !this.ytSabrTrackFds.has(tk)) {
        continue;
      }
      let writeFrom: number = -1;
      let scanFrom: number = 0;
      while (scanFrom < buf.byteLength) {
        const hit: number[] = this.sabrFindCluster(buf, scanFrom);
        if (hit[0] < 0) {
          break;
        }
        const scaleNs: number = this.ytSabrTsScale.get(tk) ?? 1000000;
        if (Math.round(hit[1] * scaleNs / 1000000) >= this.ytSabrSeamMs - 600) {
          writeFrom = hit[0];
          break;
        }
        scanFrom = hit[0] + 4;
      }
      if (writeFrom < 0) {
        logWarn(`ShareParseWeb yt SABR 接缝pending收尾丢弃 track=${tk} bytes=${buf.byteLength} seam=${this.ytSabrSeamMs}ms（纯重叠段）`);
        continue;
      }
      buf = buf.slice(writeFrom);
      try {
        const cur: number = this.ytSabrTrackBytes.get(tk) ?? 0;
        let written: number = 0;
        while (written < buf.byteLength) {
          const rest: ArrayBuffer = buf.buffer.slice(
            buf.byteOffset + written, buf.byteOffset + buf.byteLength);
          const n: number = fs.writeSync(this.ytSabrTrackFds.get(tk) as number, rest,
            { offset: cur + written, length: rest.byteLength });
          if (n <= 0) {
            break;
          }
          written += n;
        }
        this.ytSabrTrackBytes.set(tk, cur + written);
        logWarn(`ShareParseWeb yt SABR 接缝pending收尾flush track=${tk} bytes=${written}`);
      } catch (e) {
        logWarn(`ShareParseWeb yt SABR 接缝pending flush失败 track=${tk}: ${(e as Error).message}`);
      }
    }
    this.ytSabrSeamPending.clear();
  }

  private async sabrAckBatch(batchId: number, count: number): Promise<boolean> {
    const tag: string = 'ShareParseWeb yt SABR';
    let ackRaw: string = '';
    try {
      // 3s 超时兜底：ACK 丢失不阻塞 drain；pendingBatch 不清，下轮靠 pendingDoneParts 去重补 ACK
      ackRaw = await Promise.race([
        this.webController.runJavaScript(
          `(function(){try{var p=window.__mseProbe;var pend=window.__sabPendingBatch;` +
          `if(!p){return 'mismatch';}` +
          `if(!pend){return 'already';}` +
          `if(pend.id!==${batchId}){return 'mismatch';}` +
          `if(${count}===0&&pend.n!==0){return 'mismatch';}` +
          `var removed=p.chunks.splice(0,${count});` +
          `var rb=0;for(var i=0;i<removed.length;i++){rb+=(removed[i].b||[]).length;}` +
          `p.cachedBytes=Math.max(0,(p.cachedBytes||0)-rb);` +
          `window.__sabGTotal=(window.__sabGTotal||0)+removed.length;window.__sabPendingBatch=null;return 'acked';}catch(e){return 'mismatch';}})();`),
        new Promise<string>((_resolve: (v: string) => void, reject: (e: Error) => void): void => {
          setTimeout((): void => { reject(new Error('ACK runJavaScript 3s 超时')); }, 3000);
        })
      ]);
    } catch (e) {
      logWarn(`${tag} ACK 失败（下轮 pendingDoneParts 去重补 ACK）batch=${batchId} count=${count}: ${(e as Error).message}`);
      return false;
    }
    let ackStatus: string = ackRaw ?? '';
    if (ackStatus.startsWith('"')) {
      try { ackStatus = JSON.parse(ackStatus) as string; } catch (e) { ackStatus = ''; }
    }
    if (ackStatus !== 'acked' && ackStatus !== 'already') {
      logWarn(`${tag} ACK 状态异常 status=${ackStatus} batch=${batchId}（保留账本下轮补 ACK）`);
      return false;
    }
    if (this.ytSabrPendingBatch === batchId) {
      this.ytSabrPendingBatch = -1;
      this.ytSabrPendingDoneParts.clear();
    }
    return true;
  }

  /** r761：在 watch URL 上设置/替换 t 参数（续录起点），不叠加、不动其它 query/hash */
  private ytBuildResumeUrl(base: string, tSec: number): string {
    let u: string = base;
    let hash: string = '';
    const hi: number = u.indexOf('#');
    if (hi >= 0) {
      hash = u.substring(hi);
      u = u.substring(0, hi);
    }
    let path: string = u;
    let query: string = '';
    const qi: number = u.indexOf('?');
    if (qi >= 0) {
      path = u.substring(0, qi);
      query = u.substring(qi + 1);
    }
    const kept: string[] = [];
    if (query.length > 0) {
      const segs: string[] = query.split('&');
      for (let i: number = 0; i < segs.length; i++) {
        const seg: string = segs[i];
        if (seg.length === 0) {
          continue;
        }
        const eq: number = seg.indexOf('=');
        const k: string = eq >= 0 ? seg.substring(0, eq) : seg;
        if (k === 't') {
          continue;
        }
        kept.push(seg);
      }
    }
    kept.push('t=' + tSec.toString() + 's');
    return path + '?' + kept.join('&') + hash;
  }

  /** cur 停滞保守恢复（不改流逝判定，仅助推）：4 轮≈3s 抬速助推；9 轮≈6s 且缓冲有余量才微调 currentTime；缓冲耗尽不 seek */
  private async ytMaybeRecoverCurStall(cur: number, bufferedEnd: number): Promise<void> {
    if (!this.ytSabrRecording || this.ytSabrFinalizing) {
      return;
    }
    const rounds: number = this.ytCurStallRounds;
    // r759：上次耗尽前跳后分片增长 = 生效，清连续失败（须在 rounds 门前，cur 恢复推进时 rounds 已清零）
    if (this.ytCurSeekDrainIdx >= 0 && this.ytSabrDrainIdx > this.ytCurSeekDrainIdx) {
      logInfo(`ShareParseWeb yt SABR 耗尽前跳生效 drainIdx ${this.ytCurSeekDrainIdx}->${this.ytSabrDrainIdx}，清失败计数(${this.ytCurExhaustFail})，倍速恢复4x`);
      this.ytCurExhaustFail = 0;
      this.ytCurSeekDrainIdx = -1;
      this.ytCurExhaustOff = false;
      this.webController.runJavaScript(
        `(function(){try{window.__sabRate=4;var v=document.querySelector('video');if(v){try{v.playbackRate=4;}catch(e){}}}catch(e){}})();`
      ).catch((e: Error): void => {
        logWarn(`ShareParseWeb yt SABR 恢复4x脚本异常: ${e.message}`);
      });
    }
    if (rounds < 4) {
      return;
    }
    const now: number = Date.now();
    // ① 约 3s：播一下并抬到 4x 助推，让浏览器消化缓冲继续取流
    if (!this.ytVideoPaused) {
      this.ytCurPausedBoostCount = 0;
    }
    // r764：paused 且缓冲有余量时也走助推 play()（真机 cur433 paused=true 后只微调不播）；
    // 助推3次仍 paused 则落到重载分支，防 play() 无效时饿死重载（GPT P1）
    // r768：后台 paused 但 bufEnd 仍在推进 = SABR 还在取片，只是播放时钟被系统暂停；
    // 此时助推 play 即可，绝不累计重载计数——旧逻辑助推3次强制重载，t 倒退重复录
    // （真机 pass t=159->0、92->81->76）。bufEnd 停涨才累计。
    // 累计基线：快照只在确认推进后前移，小步增长也能累计达阈（GPT P1）；
    // bufEnd=0 是重载期采样未知，清基线待恢复后重建，不误判推进/停滞
    if (bufferedEnd <= 0) {
      this.ytPausedBufEndSnapshot = -1;
    } else if (this.ytPausedBufEndSnapshot < 0) {
      this.ytPausedBufEndSnapshot = bufferedEnd;
    }
    const bufAdvancing: boolean = this.ytVideoPaused && bufferedEnd > 0 &&
      this.ytPausedBufEndSnapshot >= 0 && bufferedEnd > this.ytPausedBufEndSnapshot + 0.5;
    if (bufAdvancing) {
      this.ytCurPausedBoostCount = 0;
      this.ytPausedBufEndSnapshot = bufferedEnd;
    }
    // r771：后台 paused 撞 60s 墙（bufEnd 停涨+分片停滞>=6轮）立即分段重载，
    // 不再等 3 次 5s 节流助推——真机 stalled 收尾先触发、只保存 60s 部分
    const wallStalled: boolean = this.ytVideoPaused && bufferedEnd > cur + 1 &&
      !bufAdvancing && this.ytSabrStallRounds >= 6;
    if (!wallStalled && (rounds < 9 || (this.ytVideoPaused && bufferedEnd > cur + 1 &&
      (this.ytCurPausedBoostCount < 3 || bufAdvancing)))) {
      if (now - this.ytCurBoostAt < 5000) {
        return;
      }
      this.ytCurBoostAt = now;
      if (this.ytVideoPaused && rounds >= 9) {
        this.ytCurPausedBoostCount += 1;
      }
      logInfo(`ShareParseWeb yt SABR cur 停滞助推 cur=${cur.toFixed(1)}/${this.ytVideoDuration.toFixed(1)}s rounds=${rounds}`);
      try {
        await Promise.race([
          this.webController.runJavaScript(
            `(function(){try{var v=document.querySelector('video');if(!v){return;}try{v.muted=true;v.volume=0;}catch(e){}try{var q=v.play();if(q&&q.catch)q.catch(function(e){});}catch(e){}try{var rt=(window.__sabRate===2)?2:4;v.playbackRate=rt;}catch(e){}}catch(e){}})();`),
          new Promise<string>((_resolve: (v: string) => void, reject: (e: Error) => void): void => {
            setTimeout((): void => { reject(new Error('助推 runJavaScript 3s 超时')); }, 3000);
          })
        ]);
      } catch (e) {
        logWarn(`ShareParseWeb yt SABR cur 停滞助推失败: ${(e as Error).message}`);
      }
      return;
    }
    // ③ 约 6s 且缓冲耗尽（60s 墙）：分段重载续录（r761）。seek 前跳真机证伪：
    // mp.seekTo(62) 被吸附回 59.96，随后播放器崩溃 cur/dur=0/0。改带 t 参数
    // 重载 watch 页，轨 fd 不关、继续追加落盘，init 片在 drain 侧跳过。
    if (bufAdvancing) {
      // 缓冲仍在推进：只助推不重载（助推节流在上方分支已处理/或本轮直接等待）
      return;
    }
    if (bufferedEnd <= cur + 1 || wallStalled ||
      (this.ytVideoPaused && this.ytCurPausedBoostCount >= 3)) {
      if (this.ytCurExhaustOff || this.ytVideoEnded) {
        return;
      }
      const dur: number = this.ytVideoDuration;
      if (dur <= 0 || cur >= dur - 3 || bufferedEnd >= dur - 0.5) {
        return;
      }
      if (now - this.ytSabrLastReloadAt < 12000) {
        return;
      }
      const advanced: number = bufferedEnd - this.ytSabrPassStartBufEnd;
      const maxPass: number = Math.ceil(dur / 30) + 2;
      // r764：单段短推进不永久熔断（真机 pass5 advanced=10.5 熔断后 bufEnd 自行涨到
      // 446，证明是临时墙）；连续2次短推进才停，熔断后涨>=20自愈（finalize 侧）
      if (advanced >= 20) {
        this.ytCurShortAdvCount = 0;
      } else if (this.ytSabrPass < maxPass) {
        this.ytCurShortAdvCount += 1;
        if (this.ytCurShortAdvCount < 2) {
          logWarn(`ShareParseWeb yt SABR 分段续录短推进重试 advanced=${advanced.toFixed(1)}s shortCnt=${this.ytCurShortAdvCount}/2 pass=${this.ytSabrPass}/${maxPass} bufEnd=${bufferedEnd.toFixed(1)}`);
        }
      }
      if (this.ytSabrPass >= maxPass || (advanced < 20 && this.ytCurShortAdvCount >= 2)) {
        this.ytCurExhaustOff = true;
        this.ytCurExhaustSeekAt = now;
        this.ytCurExhaustBufEnd = bufferedEnd;
        logWarn(`ShareParseWeb yt SABR 分段续录停止 advanced=${advanced.toFixed(1)}s shortCnt=${this.ytCurShortAdvCount} pass=${this.ytSabrPass}/${maxPass} bufEnd=${bufferedEnd.toFixed(1)}，stalled 收尾保存部分`);
        return;
      }
      // r763：提前5s重叠重载，drain按cluster时间戳去重，补每段约1s接缝缺口；
      // mp4轨无cluster时间戳可去重，不重叠（保持旧口径）
      let hasMp4Track: boolean = false;
      for (const m of Array.from(this.ytSabrTrackMimes.values())) {
        if (m.indexOf('mp4') >= 0) {
          hasMp4Track = true;
        }
      }
      // mime 常读不到，再按轨文件头魔数判 ftyp(mp4)
      for (const tp of Array.from(this.ytSabrTrackPaths.values())) {
        if (this.readHeadHex(tp, 8).indexOf('66747970') >= 0) {
          hasMp4Track = true;
        }
      }
      const overlapSec: number = hasMp4Track ? 0 : 5;
      const tSec: number = Math.max(0, Math.floor(bufferedEnd) - overlapSec);
      this.ytSabrSeamMs = overlapSec > 0 ? Math.round(bufferedEnd * 1000) : 0;
      this.ytSabrSeamPending.clear();
      this.ytSabrSeamDone.clear();
      this.ytSabrSeamDropped.clear();
      this.ytSabrPass += 1;
      this.ytSabrPassStartBufEnd = bufferedEnd;
      this.ytSabrLastReloadAt = now;
      this.ytCurExhaustSeekAt = now;
      this.ytSabrDrainIdxOffset = this.ytSabrDrainIdx;
      this.ytSabrStallRounds = 0;
      this.ytCurStallRounds = 0;
      this.ytSabrLastMseN = 0;
      this.ytSabrLastCap = 0;
      this.ytLastCur = tSec;
      this.ytCurExhaustFail = 0;
      this.ytCurSeekDrainIdx = -1;
      this.ytCurPausedBoostCount = 0;
      this.ytSabrPassInitDone.clear();
      this.ytSabrPendingBatch = -1;
      this.ytSabrPendingDoneParts.clear();
      const resumeUrl: string = this.ytBuildResumeUrl(this.ytTargetUrl, tSec);
      logInfo(`ShareParseWeb yt SABR 分段重载续录 pass=${this.ytSabrPass} t=${tSec}s bufEnd=${bufferedEnd.toFixed(1)} cur=${cur.toFixed(1)} drainIdx=${this.ytSabrDrainIdx} overlap=${overlapSec}s seamMs=${this.ytSabrSeamMs} wall=${wallStalled}`);
      try {
        this.webController.loadUrl(resumeUrl);
      } catch (e) {
        this.ytCurExhaustOff = true;
        logWarn(`ShareParseWeb yt SABR 分段重载 loadUrl 异常，转 stalled 收尾保存部分: ${(e as Error).message}`);
      }
      return;
    }
    if (now - this.ytCurNudgeAt < 5000) {
      return;
    }
    this.ytCurNudgeAt = now;
    const target: number = cur + 0.05;
    logInfo(`ShareParseWeb yt SABR cur 停滞微调 cur=${cur.toFixed(1)} bufEnd=${bufferedEnd.toFixed(1)} target=${target.toFixed(2)} rounds=${rounds}`);
    try {
      await Promise.race([
        this.webController.runJavaScript(
          `(function(){try{var v=document.querySelector('video');if(!v||!v.buffered){return 'noop';}` +
            `var cur=v.currentTime;var tgt=${target};var ok=false;` +
            `for(var i=0;i<v.buffered.length;i++){if(cur>=v.buffered.start(i)&&cur<=v.buffered.end(i)&&tgt>=v.buffered.start(i)&&tgt<=v.buffered.end(i)){ok=true;break;}}` +
            `if(ok){v.currentTime=tgt;return 'seeked';}return 'noop';}catch(e){return 'noop';}})();`),
          new Promise<string>((_resolve: (v: string) => void, reject: (e: Error) => void): void => {
            setTimeout((): void => { reject(new Error('微调 runJavaScript 3s 超时')); }, 3000);
          })
        ]);
    } catch (e) {
      logWarn(`ShareParseWeb yt SABR cur 停滞微调失败: ${(e as Error).message}`);
    }
  }

  /**
   * r615：录制收尾判定。满足任一条件就 finalize：
   *   ① video.ended 或 currentTime>=duration-1（播到片尾）
   *   ② 分片连续 8 轮(约5.6s)无新增且已录够 2MB（播放卡住但已有大量内容）
   *   ③ 录制总时长超过 6 分钟（硬上限，防无限挂）
   * 每 2 秒打一行进度日志。
   */
  private sabrMaybeFinalize(titleText: string): void {
    if (!this.ytSabrRecording || this.ytSabrDrained) {
      return;
    }
    const now: number = Date.now();
    const elapsedSec: number = (now - this.ytSabrRecStart) / 1000;
    let totalBytes: number = 0;
    this.ytSabrTrackBytes.forEach((b: number) => { totalBytes += b; });
    // r616：cur 推进检测——分片停滞时若 cur 仍在涨，说明播放器在消化已缓冲分片，
    // SABR 会在缓冲见底时再请求新分片；只有「分片停 + cur 也停」才算真卡死。
    if (this.ytVideoCurrent > this.ytLastCur + 0.15) {
      this.ytCurStallRounds = 0;
    } else {
      this.ytCurStallRounds++;
    }
    this.ytLastCur = this.ytVideoCurrent;
    // r758：cur 停滞保守恢复（助推/微调，节流在方法内）
    this.ytMaybeRecoverCurStall(this.ytVideoCurrent, this.ytVideoBufferedEnd).catch((e: Error): void => {
      logWarn(`ShareParseWeb yt SABR cur 停滞恢复异常: ${e.message}`);
    });
    // r621：网络活动判定——最近 8 秒内 SABR 端点仍有 XHR 请求 = 客户端还在积极拉流。
    // r757：SABR 真机走 fetch 不走 XHR，只看 XHR 会让 netActive 恒 false 误判卡死
    const netLastMs: number = Math.max(this.ytSabNetLastXhr, this.ytSabNetLastFetch);
    const netIdleMs: number = netLastMs > 0 ? (now - netLastMs) : 999999;
    const netActive: boolean = netIdleMs < 15000;
    // 进度日志节流（每 2s）
    if (now - this.ytSabrLastProgressLog > 2000) {
      this.ytSabrLastProgressLog = now;
      this.ytSabrProgressText = this.ytFormatProgressText();
      if (this.ytSabrTaskId.length > 0) {
        // r769：兜底选档大小为0时，时长一出来按选档码率×时长估总大小，
        // 只填一次固定不漂移（否则总大小为空、进度条/百分比/实况窗全无）
        if (this.ytRecordEstSize <= 0 && this.ytVideoDuration > 0) {
          const bps: number = this.ytRecordQuality >= 1080 ? 2900000
            : this.ytRecordQuality >= 720 ? 1600000
            : this.ytRecordQuality >= 480 ? 900000 : 500000;
          this.ytRecordEstSize = Math.floor(bps * this.ytVideoDuration / 8);
          logInfo(`ShareParseWeb yt 录制总大小兜底估算 quality=${this.ytRecordQuality} dur=${this.ytVideoDuration.toFixed(1)}s est=${this.ytRecordEstSize}B`);
        }
        // r767：总大小固定选档预估，百分比按 cur/dur 换算已下载，不反推漂移
        const fixedTotal: number = this.ytRecordEstSize;
        let shownDownloaded: number = totalBytes;
        if (fixedTotal > 0 && this.ytVideoDuration > 0) {
          // r768：按已缓冲终点显示（后台 cur 冻结但 bufEnd 推进），单调不倒退、未完成封顶99.9%
          const progSec: number = Math.max(this.ytVideoCurrent, this.ytVideoBufferedEnd);
          let ratio: number = Math.min(Math.max(progSec / this.ytVideoDuration, 0), 0.999);
          if (ratio < this.ytSabrShownRatioFloor) {
            ratio = this.ytSabrShownRatioFloor;
          } else {
            this.ytSabrShownRatioFloor = ratio;
          }
          shownDownloaded = Math.floor(fixedTotal * ratio);
        }
        DownloadEngine.getInstance().updateExternalProgress(
          this.ytSabrTaskId, shownDownloaded, fixedTotal);
      }
      logInfo(`ShareParseWeb yt SABR录制进度 elapsed=${elapsedSec.toFixed(0)}s cur=${this.ytVideoCurrent.toFixed(1)}/${this.ytVideoDuration.toFixed(1)}s bufEnd=${this.ytVideoBufferedEnd.toFixed(1)} ended=${this.ytVideoEnded} paused=${this.ytVideoPaused} hint=${this.ytVideoHint} 分片=${this.ytSabrDrainIdx} 字节=${totalBytes}B 分片停滞=${this.ytSabrStallRounds} cur停滞=${this.ytCurStallRounds} net[x=${this.ytSabNetXhr} f=${this.ytSabNetFetch} idle=${(netIdleMs / 1000).toFixed(0)}s ${netActive ? 'ACTIVE' : 'IDLE'}]`);
    }
    const reachedEnd: boolean = this.ytVideoEnded ||
      (this.ytVideoDuration > 0 && this.ytVideoCurrent >= this.ytVideoDuration - 1);
    // r621：真卡死判定——分片停 12 轮 + cur 停 6 轮 + 有内容 + 网络也停摆(netIdle>=8s)。
    // 只要客户端还在发 XHR（netActive），就绝不判卡死：SABR 是「请求一批→消化→再请求」，
    // 60s 处分片冻结但客户端仍在请求时，应继续等待下一批，而不是收尾。
    // r760：前跳熔断且分片停滞>=22轮(约15s)时不再被fetch保活netActive挡住，stalled收尾保存部分
    // r764：熔断观察窗自愈——熔断后 bufEnd 自行涨>=20 说明临时墙已过，清熔断继续
    // 分段续录（maxPass 硬上限不可自愈）；真机熔断后涨46.7却被 exhaustDead 误杀
    if (this.ytCurExhaustOff && this.ytVideoDuration > 0 &&
      this.ytSabrPass < Math.ceil(this.ytVideoDuration / 30) + 2 &&
      this.ytCurExhaustBufEnd > 0 &&
      this.ytVideoBufferedEnd - this.ytCurExhaustBufEnd >= 20) {
      logInfo(`ShareParseWeb yt SABR 分段续录自愈恢复 bufEnd=${this.ytVideoBufferedEnd.toFixed(1)} delta=${(this.ytVideoBufferedEnd - this.ytCurExhaustBufEnd).toFixed(1)}s pass=${this.ytSabrPass}`);
      this.ytCurExhaustOff = false;
      this.ytCurShortAdvCount = 0;
      this.ytCurExhaustBufEnd = 0;
      this.ytSabrStallRounds = 0;
    }
    const exhaustDead: boolean = this.ytCurExhaustOff && this.ytSabrStallRounds >= 22 &&
      this.ytCurStallRounds >= 6 && totalBytes > 2 * 1024 * 1024 &&
      now - this.ytCurExhaustSeekAt >= 15000;
    // r761：分段重载后 30s 宽限（新页面载入期 cur/n 归零，防误判 stalled 截断续录）
    const reloadGrace: boolean = this.ytSabrLastReloadAt > 0 && now - this.ytSabrLastReloadAt < 30000;
    // r771：后台 paused 撞墙且仍可分段重载时 stalled 让路（recover 同轮触发重载；
    // 熔断/达 maxPass 后 exhaustOff/pass 条件释放，真卡死仍收尾保存部分）
    const wallReloadable: boolean = this.ytVideoPaused && !this.ytCurExhaustOff &&
      this.ytVideoBufferedEnd > this.ytVideoCurrent + 1 &&
      this.ytSabrStallRounds >= 6 && this.ytCurStallRounds >= 6 &&
      this.ytVideoDuration > 0 && this.ytVideoBufferedEnd > 0 &&
      this.ytVideoBufferedEnd < this.ytVideoDuration - 0.5 &&
      this.ytSabrPass < Math.ceil(this.ytVideoDuration / 30) + 2;
    const stalled: boolean = !reloadGrace && !wallReloadable && (exhaustDead || (this.ytSabrStallRounds >= 24 &&
      this.ytCurStallRounds >= 6 && totalBytes > 2 * 1024 * 1024 && !netActive));
    // r616：硬上限从 6 分钟提到 12 分钟——650s 视频 4x 播放约 163s，但 SABR 分片
    // 是「缓冲一批→消化→再请求」节奏，实际耗时可能远超 163s，6 分钟太紧。
    const timeout: boolean = elapsedSec >= 720 + this.ytSabrPass * 120;
    // r622：分片停滞达阈值时打一次完整抓包诊断——定位「fetch 一直涨但分片不进」的真因
    if (this.ytSabrStallRounds === 24 && this.ytSabNetDiag.length > 0) {
      logInfo(`ShareParseWeb yt SABR抓包诊断 paused=${this.ytVideoPaused} hint=${this.ytVideoHint} ${this.ytSabNetDiag}`);
    }
    if (reachedEnd || stalled || timeout) {
      logInfo(`ShareParseWeb yt SABR录制收尾 reason=${reachedEnd ? 'video-ended' : (stalled ? 'stalled' : 'timeout')} elapsed=${elapsedSec.toFixed(0)}s cur=${this.ytVideoCurrent.toFixed(1)}/${this.ytVideoDuration.toFixed(1)}s 字节=${totalBytes}B 分片停滞=${this.ytSabrStallRounds} cur停滞=${this.ytCurStallRounds} exhaustOff=${this.ytCurExhaustOff} net[x=${this.ytSabNetXhr} idle=${(netIdleMs / 1000).toFixed(0)}s]`);
      try { this.webController.runJavaScript('try{window.__sabDrive=0;window.__sabRate=4;}catch(e){}'); } catch (e) {}
      this.ytSabrIncomplete = this.ytSabrIncomplete || !reachedEnd || this.ytCurSeekGap;
      this.ytSabrTitle = titleText;
      this.sabrFinalize(titleText);
    }
  }

  /**
   * r615：合成并入库——关闭轨 fd → FFmpeg 合成 mp4 → 拷到公共下载目录 →
   * 登记相册 → 建 COMPLETED 任务 → settle 成功（用户能在下载列表与相册看到）。
   */
  private async sabrFinalize(titleText: string): Promise<void> {
    if (this.ytSabrFinalizing) {
      return;
    }
    this.ytSabrFinalizing = true;
    const gen: number = this.ytSabrGen;
    // 硬截止：合成/入库卡死也不无限挂（593修复 3741）
    this.ytSabrHardTimer = setTimeout(() => {
      if (gen === this.ytSabrGen && !this.ytSettled) {
        this.settleYtWeb(null, new Error('SABR 录制收尾超时，请重试'), 'sabr-hard-timeout');
      }
    }, 360000); // r765：转码看门狗先兜底，硬超时放宽防误杀收尾
    try {
      await this.sabrFinalizeCore(titleText, gen);
    } finally {
      if (this.ytSabrHardTimer >= 0) {
        clearTimeout(this.ytSabrHardTimer);
        this.ytSabrHardTimer = -1;
      }
      this.ytSabrFinalizing = false;
    }
  }

  private async sabrFinalizeCore(titleText: string, gen: number): Promise<void> {
    const tag: string = 'ShareParseWeb yt SABR';
    this.ytSabrRecording = false;
    this.ytSabrDrained = true;
    // 593修复(3949)：先等在途 drain 落盘完成再关 fd
    if (this.ytSabrDrainPromise !== null) {
      try {
        await this.ytSabrDrainPromise;
      } catch (e) {
        // drain 异常已在内部记录
      }
    }
    if (gen !== this.ytSabrGen) {
      return;
    }
    // r757：关 fd 前最终 flush——JS 缓存里未取分片全量 drain 落盘（最多30批），
    // 否则收尾直接丢弃缓存尾巴（真机 cap=186 片/23MB 被丢）
    let flushFail: number = 0;
    let flushDone: boolean = false;
    // r758：flush 用新代次，旧 drain loop 在批次边界自行退出
    const flushGen: number = ++this.ytSabrDrainGen;
    this.ytSabrDrainProgressAt = Date.now();
    for (let flushRound: number = 0; flushRound < 60; flushRound++) {
      const flushed: number = await this.sabrDrainInner(gen, flushGen);
      if (gen !== this.ytSabrGen) {
        break;
      }
      if (flushed === 0) {
        flushDone = true;
        break;
      }
      if (flushed < 0) {
        flushFail++;
        if (flushFail >= 3) {
          break;
        }
        continue;
      }
      flushFail = 0;
      if (flushRound === 0) {
        logInfo(`${tag} 收尾 flush 开始`);
      }
    }
    if (!flushDone && gen === this.ytSabrGen) {
      // 未确认队列清空：成品按不完整保存并明示，不冒充完整录制
      this.ytSabrIncomplete = true;
      logWarn(`${tag} 收尾 flush 未确认清空（失败${flushFail}次），按不完整录制保存`);
    }
    if (gen !== this.ytSabrGen) {
      return;
    }
    if (this.ytSabrOverflow) {
      this.closeSabrTrackFds();
      this.settleYtWeb(null,
        new Error('SABR 分片缓存溢出，录制不完整，未保存成品'), 'sabr-overflow');
      return;
    }
    // r619：转码前必须先停掉 WebView 里的播放器。收尾只置了 __sabDrive=0（停分片请求），
    // 但 <video> 仍在 MSE 解码 VP9；此时系统 AVTranscoder 又要解 VP9+编 H264，
    // 两个视频解码任务并发把 mediaserver 搞崩（Service Died: mediaserver died）。
    // 先 pause + 清 src + load() 释放解码器，再留给 mediaserver 一点回收时间。
    try {
      this.webController.runJavaScript('try{window.__sabDrive=0;if(window.__sabKA){clearInterval(window.__sabKA);window.__sabKA=0;}var v=document.querySelector("video");' +
        'if(v){try{v.pause();}catch(e){}try{v.removeAttribute("src");v.load();}catch(e){}}}catch(e){}');
      logInfo(`${tag} 转码前已暂停 WebView 播放器，释放 mediaserver 解码器`);
    } catch (e) {
      // 控制器暂不可用，忽略
    }
    await new Promise<void>((resolve: (v: void) => void): void => { setTimeout(resolve, 700); });
    if (gen !== this.ytSabrGen) {
      return;
    }
    // r763：关 fd 前 flush 接缝 pending 尾巴
    this.sabrFlushSeamPending();
    // 1) 关所有轨 fd（幂等）
    this.closeSabrTrackFds();
    const trackKeys: string[] = Array.from(this.ytSabrTrackPaths.keys());
    // 按字节排序定主轨（视频）/辅轨（音频）
    const sorted: string[] = trackKeys.slice().sort((a: string, b: string) =>
      (this.ytSabrTrackBytes.get(b) as number) - (this.ytSabrTrackBytes.get(a) as number));
    let detail: string = '';
    for (const tk of trackKeys) {
      detail += `${tk}=${this.ytSabrTrackBytes.get(tk)}B(魔数${this.readHeadHex(this.ytSabrTrackPaths.get(tk) as string, 4)}) `;
    }
    logInfo(`${tag} 全片落盘完成 分轨[${detail}]`);
    // r617：分片是 WebM(VP9 视频 + Opus 音频)。r615/616 把 VP9/Opus 用 -c copy
    // 塞进 MP4，magic 虽是 ftyp 但鸿蒙系统播放器完全打不开（codec 与容器不匹配）。
    // 正解：FFmpeg 先 merge 成 .webm（VP9/Opus 在 MKV 容器天然合法），再用系统
    // AVTranscoder 重编码成 H264/AAC MP4（精简版 FFmpeg 没有视频 encoder，转不了）。
    let finalPath: string = '';
    let finalExt: string = '.mp4';
    let mergeFallback: boolean = false;
    const recordIncomplete: boolean = this.ytSabrIncomplete;
    let retained: boolean = false;
    let retainVideoPath: string = '';
    let retainAudioPath: string = '';
    let retainStamp: number = 0;
    const finTargetUrl: string = this.ytTargetUrl;
    const finTaskId: string = this.ytSabrTaskId;
    try {
      // r762：优先按探针 CodecID 定的 tv/ta 选轨；无 tv/ta 才按 mime/大小
      let videoTk: string = '';
      let audioTk: string = '';
      if (this.ytSabrTrackPaths.has('tv') || this.ytSabrTrackPaths.has('ta')) {
        videoTk = this.ytSabrTrackPaths.has('tv') ? 'tv' : '';
        audioTk = this.ytSabrTrackPaths.has('ta') ? 'ta' : '';
      } else {
        for (const tk of sorted) {
          const mime: string = this.ytSabrTrackMimes.get(tk) ?? '';
          if (mime.indexOf('video') >= 0 && videoTk.length === 0) {
            videoTk = tk;
          } else if (mime.indexOf('audio') >= 0 && audioTk.length === 0) {
            audioTk = tk;
          }
        }
      }
      if (sorted.length > 2) {
        logWarn(`${tag} 忽略额外轨道 n=${sorted.length - 2}`);
      }
      // 已知 ta 绝不当视频轨、已知 tv 绝不当音频轨（单侧识别时另一轨靠排除+大小）
      let bigTk: string = videoTk;
      if (bigTk.length === 0) {
        for (const tk of sorted) {
          if (tk !== 'ta') {
            bigTk = tk;
            break;
          }
        }
      }
      let smallTk: string = audioTk.length > 0 && audioTk !== bigTk ? audioTk : '';
      if (smallTk.length === 0) {
        for (const tk of sorted) {
          if (tk !== bigTk && tk !== 'tv') {
            smallTk = tk;
            break;
          }
        }
      }
      logInfo(`${tag} 选轨 video=${bigTk || '-'} audio=${smallTk || '-'} names=${trackKeys.join(',')}`);
      const bigBytes: number = bigTk.length > 0 ? (this.ytSabrTrackBytes.get(bigTk) as number) : 0;
      const smallBytes: number = smallTk.length > 0 ? (this.ytSabrTrackBytes.get(smallTk) as number) : 0;
      const bigPath: string = bigTk.length > 0 ? (this.ytSabrTrackPaths.get(bigTk) as string) : '';
      const smallPath: string = smallTk.length > 0 ? (this.ytSabrTrackPaths.get(smallTk) as string) : '';
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const stamp: number = this.ytSabrRecStart > 0 ? this.ytSabrRecStart : Date.now();
      retainStamp = stamp;
      if (bigBytes > 4096 && smallBytes > 4096) {
        retainVideoPath = bigPath;
        retainAudioPath = smallPath;
      }
      // 1) FFmpeg 流复制合成 webm（合法容器，不塞进 MP4）
      let webmPath: string = '';
      if (bigBytes > 4096 && smallBytes > 4096 && bigPath !== smallPath) {
        webmPath = `${ctx.filesDir}/sabr_${stamp}.merged.webm`;
        this.ytSabrFinalizePaths.add(webmPath);
        logInfo(`${tag} 双轨合成 merge(${bigTk}=${bigBytes}B,${smallTk}=${smallBytes}B)->webm`);
        const merged: boolean = await this.mergeSabrTracks(bigPath, smallPath, webmPath, tag);
        if (gen !== this.ytSabrGen) {
          logWarn(`${tag} 合成后代次已过期，放弃本代收尾（不动新一代状态）`);
          try { fs.unlinkSync(webmPath); } catch (e) { /* 已不存在 */ }
          return;
        }
        if (!merged) {
          // r762：双序都失败不全丢——保留原始双轨待重试合成，先拿视频轨
          // （无则大轨）作兜底成品入库并标不完整，任务可点重试补合成。
          const pickTk: string = videoTk.length > 0 &&
            (this.ytSabrTrackBytes.get(videoTk) as number) > 4096 ? videoTk : bigTk;
          webmPath = this.ytSabrTrackPaths.get(pickTk) as string;
          mergeFallback = true;
          retained = this.writeSabrPendingMerge(finTargetUrl, titleText, finTaskId,
            stamp, bigPath, smallPath, recordIncomplete, '');
          this.ytSabrIncomplete = true;
          logWarn(`${tag} 双轨合成失败(已试交换序)，兜底保留 ${pickTk} 轨入库` +
            (retained ? '，原始双轨已保留待重试合成' : '，原始双轨保留失败'));
        }
      } else if (bigBytes > 4096) {
        webmPath = bigPath; // 单轨本身就是合法 webm，直接用
        logInfo(`${tag} 单轨使用 webm(${bigTk})`);
        // 缺预期对侧轨（无声或无画）一律标不完整，不冒充完整成品
        this.ytSabrIncomplete = true;
        logWarn(`${tag} 仅单轨(${bigTk})，标记不完整`);
      }
      if (webmPath.length === 0) {
        throw new Error('分片不足，无法合成');
      }
      let webmSize: number = 0;
      try { webmSize = fs.statSync(webmPath).size; } catch (e) { webmSize = 0; }
      logInfo(`${tag} webm合成完成 size=${webmSize}B magic=${this.readHeadHex(webmPath, 8)}`);
      // 2) 系统 AVTranscoder 重编码 webm(VP9/Opus) -> MP4(H264/AAC)，鸿蒙才播得了
      const mp4Path: string = `${ctx.filesDir}/sabr_${stamp}.h264.mp4`;
      this.ytSabrFinalizePaths.add(mp4Path);
      let transcoded: boolean = false;
      try {
        logInfo(`${tag} 系统重编码开始 webm->H264/AAC`);
        await MediaConverter.transcodeToH264Aac(webmPath, mp4Path);
        let mp4Size: number = 0;
        try { mp4Size = fs.statSync(mp4Path).size; } catch (e) { mp4Size = 0; }
        logInfo(`${tag} 系统重编码完成 size=${mp4Size}B magic=${this.readHeadHex(mp4Path, 8)}`);
        if (mp4Size > 4096) {
          finalPath = mp4Path;
          finalExt = '.mp4';
          transcoded = true;
        }
      } catch (te) {
        logWarn(`${tag} 系统重编码失败: ${(te as Error).message}`);
      }
      if (!transcoded) {
        // 兜底：重编码失败就保留 webm 成品（VLC 等第三方播放器可播），文件名用 .webm
        finalPath = webmPath;
        finalExt = '.webm';
        logWarn(`${tag} 重编码不可用，保留 webm 成品 size=${webmSize}B`);
      }
      // 3) 入库：拷到公共下载目录 + 建 COMPLETED 任务 + 登记相册
      const finalName: string = sanitizeFileName(
        (titleText.length > 0 ? titleText : 'YouTube视频').substring(0, 80) + finalExt);
      const savedPath: string = await this.sabrRegisterLocalFile(ctx, finalPath, finalName);
      logInfo(`${tag} 已入库 path=${savedPath} ext=${finalExt}`);
      if (!mergeFallback && !this.ytSabrIncomplete) {
        // 本次完整合成成功才淘汰旧保留集；不完整成品不销毁可恢复的旧双轨
        this.clearSabrPendingMerge(finTargetUrl, -1);
        this.clearSabrCheckpoint(finTargetUrl, -1);
      } else if (!mergeFallback && this.ytSabrIncomplete) {
        // r772：不完整成品已入库、轨文件随 cleanup 删除——只清本代检查点清单，
        // 防清单指向已删轨文件；旧保留集（异 stamp）不动
        this.clearSabrCheckpoint(finTargetUrl, retainStamp);
      } else if (mergeFallback && retained) {
        // 记兜底成品路径，补合成成功后删旧兜底、只留完整版一份
        const fbOk: boolean = this.writeSabrPendingMerge(finTargetUrl, titleText, finTaskId,
          retainStamp, retainVideoPath, retainAudioPath, recordIncomplete, savedPath, false);
        if (!fbOk) {
          logWarn(`${tag} 兜底成品路径记录失败，补合成后旧兜底需手动删`);
        }
      }
      this.cleanupSabrTempFiles(finalPath, savedPath);
      this.settleYtWeb(null,
        new Error(this.ytSabrIncomplete ?
          `视频未录完整，已保存已录部分：${finalName}（已进下载列表与相册）` +
            (mergeFallback ? (retained ?
              '；双轨合成失败，原始双轨已保留，点重试将先补合成' :
              '；双轨合成失败，原始双轨保留失败，点重试将重录') : '') +
            `${this.ytSabrRegisterNote}` :
          `年龄门视频已录制完成并保存：${finalName}（已进下载列表与相册）${this.ytSabrRegisterNote}`),
        'sabr-saved');
    } catch (e) {
      logWarn(`${tag} 合成/入库失败: ${(e as Error).message}`);
      if (gen !== this.ytSabrGen) {
        logWarn(`${tag} 代次已过期，跳过共享清理（不动新一代状态）`);
        return;
      }
      // r762：双轨都在就保留原始轨+清单待重试合成，只清中间产物
      if (retainVideoPath.length > 0 && retainAudioPath.length > 0) {
        retained = this.writeSabrPendingMerge(finTargetUrl, titleText, finTaskId,
          retainStamp, retainVideoPath, retainAudioPath, recordIncomplete, '');
        if (retained) {
          logWarn(`${tag} 原始双轨已保留待重试合成 v=${retainVideoPath} a=${retainAudioPath}`);
        }
      }
      this.cleanupSabrTempFiles('', '');
      if (gen === this.ytSabrGen) {
        this.settleYtWeb(null,
          new Error(`SABR 录制已完成但保存失败：${(e as Error).message}` +
            (retained ? '（原始双轨已保留，点重试将先补合成）' : '（点重试将重录）')),
          'sabr-save-error');
      }
    }
  }

  /** r772：录制检查点——双轨就绪后写 pending-merge 清单（incomplete=true），
   * 进程被杀/重启后点重试先补合成保存已录部分，不再全丢重录。
   * taskId 异步到达后补写一次；同 stamp|taskId 只写一次防 drain 每轮重写。 */
  private maybeWriteSabrCheckpoint(): void {
    if (!this.ytSabrRecording || this.ytSabrFinalizing || this.ytSabrRecStart <= 0) {
      return;
    }
    const vPath: string = this.ytSabrTrackPaths.get('tv') ?? '';
    const aPath: string = this.ytSabrTrackPaths.get('ta') ?? '';
    const vBytes: number = this.ytSabrTrackBytes.get('tv') ?? 0;
    const aBytes: number = this.ytSabrTrackBytes.get('ta') ?? 0;
    if (vPath.length === 0 || aPath.length === 0 || vBytes <= 4096 || aBytes <= 4096) {
      return;
    }
    const key: string = `${this.ytSabrRecStart}|${this.ytSabrTaskId}`;
    if (key === this.ytSabrCheckpointKey) {
      return;
    }
    const ok: boolean = this.writeSabrPendingMerge(this.ytTargetUrl, this.ytSabrTitle,
      this.ytSabrTaskId, this.ytSabrRecStart, vPath, aPath, true, '', false, false,
      this.sabrCheckpointPath(this.ytTargetUrl));
    if (ok) {
      this.ytSabrCheckpointKey = key;
      logInfo(`ShareParseWeb yt SABR 录制检查点已写 stamp=${this.ytSabrRecStart} v=${vBytes}B a=${aBytes}B（进程中断后重试可补合成已录部分）`);
    }
  }

  /** r772：录制检查点清单路径（与 pending-merge 分开，互不淘汰） */
  private sabrCheckpointPath(watchUrl: string): string {
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    const id: string = this.sabrWatchId(watchUrl);
    if (id.length > 0) {
      return `${ctx.filesDir}/sabr-checkpoint-${id}.json`;
    }
    let h: number = 5381;
    for (let i: number = 0; i < watchUrl.length; i++) {
      h = ((h << 5) + h + watchUrl.charCodeAt(i)) >>> 0;
    }
    return `${ctx.filesDir}/sabr-checkpoint-h${h.toString(16)}.json`;
  }

  /** r772：读录制检查点并校验轨文件（口径同 pending-merge） */
  private readSabrCheckpoint(watchUrl: string): SabrPendingMerge | null {
    try {
      const p: string = this.sabrCheckpointPath(watchUrl);
      if (!fs.accessSync(p)) {
        return null;
      }
      const rec: Record<string, Object> =
        JSON.parse(fs.readTextSync(p)) as Record<string, Object>;
      const w: Object | undefined = rec['watchUrl'];
      const v: Object | undefined = rec['videoPath'];
      const a: Object | undefined = rec['audioPath'];
      if (typeof w !== 'string' || typeof v !== 'string' || typeof a !== 'string' ||
        !this.sabrTrackPathOk(v as string) || !this.sabrTrackPathOk(a as string)) {
        return null;
      }
      const idA: string = this.sabrWatchId(w as string);
      const idB: string = this.sabrWatchId(watchUrl);
      if ((w as string) !== watchUrl && (idA.length === 0 || idA !== idB)) {
        return null;
      }
      let vOk: boolean = false;
      let aOk: boolean = false;
      try { vOk = fs.statSync(v as string).size > 4096; } catch (e) { vOk = false; }
      try { aOk = fs.statSync(a as string).size > 4096; } catch (e) { aOk = false; }
      if (!vOk || !aOk) {
        logWarn(`ShareParseWeb yt SABR 检查点轨文件缺失或过小 v=${vOk} a=${aOk}`);
        return null;
      }
      const t: Object | undefined = rec['title'];
      const id: Object | undefined = rec['taskId'];
      const st: Object | undefined = rec['stamp'];
      return {
        watchUrl: w as string,
        title: typeof t === 'string' ? (t as string) : '',
        taskId: typeof id === 'string' ? (id as string) : '',
        stamp: typeof st === 'number' ? (st as number) : Date.now(),
        videoPath: v as string,
        audioPath: a as string,
        incomplete: true,
        fallbackPath: ''
      };
    } catch (e) {
      logWarn(`ShareParseWeb yt SABR 检查点读取失败: ${(e as Error).message}`);
      return null;
    }
  }

  /** r772：只清检查点清单文件（轨文件由调用方清理口径处理），onlyStamp>=0 时同代才清 */
  private clearSabrCheckpoint(watchUrl: string, onlyStamp: number): void {
    try {
      const p: string = this.sabrCheckpointPath(watchUrl);
      if (!fs.accessSync(p)) {
        return;
      }
      if (onlyStamp >= 0) {
        const rec: Record<string, Object> =
          JSON.parse(fs.readTextSync(p)) as Record<string, Object>;
        const st: Object | undefined = rec['stamp'];
        if (typeof st !== 'number' || (st as number) !== onlyStamp) {
          return;
        }
      }
      fs.unlinkSync(p);
    } catch (e) {
      logWarn(`ShareParseWeb yt SABR 检查点清理失败: ${(e as Error).message}`);
    }
  }

  /** r762：保留双轨清单路径（按视频 id 隔离，filesDir 下跨进程保留） */
  private sabrPendingMergePath(watchUrl: string): string {
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    const id: string = this.sabrWatchId(watchUrl);
    if (id.length > 0) {
      return `${ctx.filesDir}/sabr-pending-merge-${id}.json`;
    }
    let h: number = 5381;
    for (let i: number = 0; i < watchUrl.length; i++) {
      h = ((h << 5) + h + watchUrl.charCodeAt(i)) >>> 0;
    }
    return `${ctx.filesDir}/sabr-pending-merge-h${h.toString(16)}.json`;
  }

  /** r762：watch 链接的视频 id（v= 参数），清单匹配容忍 t 等参数差异 */
  private sabrWatchId(url: string): string {
    const m: RegExpExecArray | null = /[?&]v=([A-Za-z0-9_-]{6,})/.exec(url);
    return m !== null ? m[1] : '';
  }

  /** r762：清单轨路径归属校验（只认本沙箱 sabr_ 轨文件，防坏清单误删） */
  private sabrTrackPathOk(path: string): boolean {
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    return path.startsWith(`${ctx.filesDir}/sabr_`) && path.endsWith('.webm') &&
      path.indexOf('..') < 0;
  }

  /** r762：只解析本视频清单不校验大小（清理旧轨用） */
  private readSabrPendingMergeRaw(watchUrl: string): SabrPendingMerge | null {
    try {
      const p: string = this.sabrPendingMergePath(watchUrl);
      if (!fs.accessSync(p)) {
        return null;
      }
      const rec: Record<string, Object> =
        JSON.parse(fs.readTextSync(p)) as Record<string, Object>;
      const w: Object | undefined = rec['watchUrl'];
      const v: Object | undefined = rec['videoPath'];
      const a: Object | undefined = rec['audioPath'];
      if (typeof w !== 'string' || typeof v !== 'string' || typeof a !== 'string' ||
        !this.sabrTrackPathOk(v as string) || !this.sabrTrackPathOk(a as string)) {
        return null;
      }
      const t: Object | undefined = rec['title'];
      const id: Object | undefined = rec['taskId'];
      const st: Object | undefined = rec['stamp'];
      const inc: Object | undefined = rec['incomplete'];
      const fb: Object | undefined = rec['fallbackPath'];
      const res: SabrPendingMerge = {
        watchUrl: w as string,
        title: typeof t === 'string' ? (t as string) : '',
        taskId: typeof id === 'string' ? (id as string) : '',
        stamp: typeof st === 'number' ? (st as number) : Date.now(),
        videoPath: v as string,
        audioPath: a as string,
        incomplete: typeof inc === 'boolean' ? (inc as boolean) : false,
        fallbackPath: typeof fb === 'string' ? (fb as string) : ''
      };
      return res;
    } catch (e) {
      logWarn(`ShareParseWeb yt SABR pending-merge 读取失败: ${(e as Error).message}`);
      return null;
    }
  }

  /** r762：读保留双轨清单并校验同链接、轨文件在且够大 */
  private readSabrPendingMerge(watchUrl: string): SabrPendingMerge | null {
    const pm: SabrPendingMerge | null = this.readSabrPendingMergeRaw(watchUrl);
    if (pm === null) {
      return null;
    }
    const idA: string = this.sabrWatchId(pm.watchUrl);
    const idB: string = this.sabrWatchId(watchUrl);
    if (pm.watchUrl !== watchUrl && (idA.length === 0 || idA !== idB)) {
      return null;
    }
    let vOk: boolean = false;
    let aOk: boolean = false;
    try { vOk = fs.statSync(pm.videoPath).size > 4096; } catch (e) { vOk = false; }
    try { aOk = fs.statSync(pm.audioPath).size > 4096; } catch (e) { aOk = false; }
    if (!vOk || !aOk) {
      logWarn(`ShareParseWeb yt SABR pending-merge 轨文件缺失或过小 v=${vOk} a=${aOk}`);
      return null;
    }
    return pm;
  }

  /** r762：原子写保留双轨清单（临时文件+rename），先置保留集再写；
   * 成功返回 true。同视频旧清单异轨文件在新清单落定后才删。 */
  private writeSabrPendingMerge(watchUrl: string, title: string, taskId: string,
    stamp: number, videoPath: string, audioPath: string,
    incomplete: boolean, fallbackPath: string, rollbackOnFail: boolean = true,
    markKeep: boolean = true, destOverride: string = ''): boolean {
    // r772：录制检查点 markKeep=false——录制中不置保留集，finalize 清理口径不变；
    // 进程被杀时清单+轨文件都在，重试点重试走补合成保存已录部分
    if (markKeep) {
      this.ytSabrKeepTracks = true;
      this.ytSabrKeepTrackPaths = new Set<string>([videoPath, audioPath]);
    }
    try {
      // r772：检查点独立文件，不淘汰同视频上一代保留双轨（GPT P1）
      const old: SabrPendingMerge | null = destOverride.length > 0 ? null :
        this.readSabrPendingMergeRaw(watchUrl);
      const rec: Record<string, Object> = {
        'watchUrl': watchUrl,
        'title': title,
        'taskId': taskId,
        'stamp': stamp,
        'videoPath': videoPath,
        'audioPath': audioPath,
        'incomplete': incomplete,
        'fallbackPath': fallbackPath
      };
      const dest: string = destOverride.length > 0 ? destOverride : this.sabrPendingMergePath(watchUrl);
      const tmp: string = `${dest}.tmp`;
      const fd: number = fs.openSync(tmp,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC).fd;
      try {
        writeTextFully(fd, JSON.stringify(rec));
      } finally {
        fs.closeSync(fd);
      }
      fs.renameSync(tmp, dest);
      if (old !== null) {
        const olds: string[] = [old.videoPath, old.audioPath];
        for (const op of olds) {
          if (op !== videoPath && op !== audioPath) {
            try { fs.unlinkSync(op); } catch (e) { /* 已不存在 */ }
          }
        }
      }
      logInfo(`ShareParseWeb yt SABR pending-merge 已记录 v=${videoPath} a=${audioPath}`);
      return true;
    } catch (e) {
      logWarn(`ShareParseWeb yt SABR pending-merge 写入失败: ${(e as Error).message}`);
      if (rollbackOnFail && markKeep) {
        // 无有效清单就不保留轨文件（防无引用孤儿占盘），提示口径与此一致
        this.ytSabrKeepTracks = false;
        this.ytSabrKeepTrackPaths.clear();
      }
      return false;
    }
  }

  /** r762：只清本视频清单；清单轨不在本次轨表内的一并删（旧保留轨） */
  private clearSabrPendingMerge(watchUrl: string, onlyStamp: number): void {
    try {
      const pm: SabrPendingMerge | null = this.readSabrPendingMergeRaw(watchUrl);
      if (onlyStamp >= 0 && (pm === null || pm.stamp !== onlyStamp)) {
        logWarn('ShareParseWeb yt SABR pending-merge 清单已变更，跳过清理');
        return;
      }
      const p: string = this.sabrPendingMergePath(watchUrl);
      if (fs.accessSync(p)) {
        fs.unlinkSync(p);
      }
      if (pm !== null) {
        const cur: Set<string> = new Set<string>(Array.from(this.ytSabrTrackPaths.values()));
        const olds: string[] = [pm.videoPath, pm.audioPath];
        for (const op of olds) {
          if (!cur.has(op)) {
            try { fs.unlinkSync(op); } catch (e) { /* 已不存在 */ }
          }
        }
        if (pm.fallbackPath.length > 0 && pm.fallbackPath.indexOf('..') < 0) {
          try { fs.unlinkSync(pm.fallbackPath); } catch (e) { /* 已不存在 */ }
        }
      }
    } catch (e) {
      logWarn(`ShareParseWeb yt SABR pending-merge 清理失败: ${(e as Error).message}`);
    }
  }

  /** r762：双序 merge（先 video,audio 再交换；打开阶段失败很快），成功且输出够大返回 true */
  private async mergeSabrTracks(videoPath: string, audioPath: string,
    outPath: string, tag: string): Promise<boolean> {
    const orders: string[][] = [[videoPath, audioPath], [audioPath, videoPath]];
    for (let i: number = 0; i < orders.length; i++) {
      try {
        if (fs.accessSync(outPath)) {
          fs.unlinkSync(outPath);
        }
      } catch (de) {
        logWarn(`${tag} 清理 merge 半成品失败: ${(de as Error).message}`);
      }
      try {
        logInfo(`${tag} merge#${i + 1}(${i === 0 ? 'video,audio' : 'audio,video'}) 开始`);
        await MediaConverter.mergeAudioVideo(orders[i][0], orders[i][1], outPath);
        let sz: number = 0;
        try { sz = fs.statSync(outPath).size; } catch (e) { sz = 0; }
        if (sz > 4096) {
          logInfo(`${tag} merge#${i + 1} 成功 size=${sz}B magic=${this.readHeadHex(outPath, 8)}`);
          return true;
        }
        logWarn(`${tag} merge#${i + 1} 输出过小 ${sz}B`);
      } catch (me) {
        logWarn(`${tag} merge#${i + 1} 失败: ${(me as Error).message}`);
      }
    }
    return false;
  }

  /** r762：仅用保留双轨补合成+转码+入库；成功 settle 并返回 true，失败保留轨返回 false。
   * 代次过期时只清自己捕获的局部临时文件，绝不动共享状态/新一代文件。 */
  private async tryResumeSabrPendingMerge(pm: SabrPendingMerge, gen: number): Promise<boolean> {
    const tag: string = 'ShareParseWeb yt SABR';
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    let vBytes: number = 0;
    let aBytes: number = 0;
    try { vBytes = fs.statSync(pm.videoPath).size; } catch (e) { vBytes = 0; }
    try { aBytes = fs.statSync(pm.audioPath).size; } catch (e) { aBytes = 0; }
    const webmPath: string = `${ctx.filesDir}/sabr_${pm.stamp}.resume${gen}.webm`;
    const mp4Path: string = `${ctx.filesDir}/sabr_${pm.stamp}.resume${gen}.mp4`;
    const ownTemps: string[] = [webmPath, mp4Path];
    const cleanOwn: () => void = (): void => {
      for (const tp of ownTemps) {
        try { fs.unlinkSync(tp); } catch (e) { /* 已不存在 */ }
      }
    };
    logInfo(`${tag} pending-merge 补合成 v=${vBytes}B a=${aBytes}B`);
    const ok: boolean = await this.mergeSabrTracks(pm.videoPath, pm.audioPath, webmPath, tag);
    if (!ok || gen !== this.ytExtractGen) {
      if (!ok) {
        logWarn(`${tag} pending-merge 补合成仍失败，落回重录（轨文件保留）`);
      }
      cleanOwn();
      return false;
    }
    let finalPath: string = webmPath;
    let finalExt: string = '.webm';
    try {
      logInfo(`${tag} pending-merge 系统重编码开始 webm->H264/AAC`);
      await MediaConverter.transcodeToH264Aac(webmPath, mp4Path);
      let mp4Size: number = 0;
      try { mp4Size = fs.statSync(mp4Path).size; } catch (e) { mp4Size = 0; }
      if (mp4Size > 4096) {
        finalPath = mp4Path;
        finalExt = '.mp4';
      }
    } catch (te) {
      logWarn(`${tag} pending-merge 转码失败，保留 webm: ${(te as Error).message}`);
    }
    if (gen !== this.ytExtractGen) {
      cleanOwn();
      return false;
    }
    const baseTitle: string = pm.title.length > 0 ? pm.title : 'YouTube视频';
    const finalName: string = sanitizeFileName(baseTitle.substring(0, 80) + finalExt);
    this.ytSabrIncomplete = pm.incomplete;
    try {
      const savedPath: string = await this.sabrRegisterLocalFile(ctx, finalPath, finalName);
      logInfo(`${tag} pending-merge 入库成功 path=${savedPath} ext=${finalExt}`);
      // 删保留轨+旧兜底成品，只留完整版一份；清单按本视频清
      const olds: string[] = [pm.videoPath, pm.audioPath];
      for (const op of olds) {
        try { fs.unlinkSync(op); } catch (e) { /* 已不存在 */ }
      }
      if (pm.fallbackPath.length > 0 && pm.fallbackPath !== savedPath) {
        try {
          fs.unlinkSync(pm.fallbackPath);
          logInfo(`${tag} pending-merge 已删旧兜底成品 ${pm.fallbackPath}`);
        } catch (e) { /* 已不存在 */ }
      }
      this.clearSabrPendingMerge(pm.watchUrl, pm.stamp);
      this.clearSabrCheckpoint(pm.watchUrl, pm.stamp);
      cleanOwn();
      if (gen !== this.ytExtractGen) {
        return true;
      }
      this.ytSabrKeepTracks = false;
      this.ytSabrKeepTrackPaths.clear();
      this.ytSabrResuming = false;
      this.settleYtWeb(null,
        new Error((pm.incomplete ? '此前保留的双轨已补合成（录制本身不完整）并保存：' :
          '此前保留的双轨已补合成并保存：') + `${finalName}（已进下载列表与相册）${this.ytSabrRegisterNote}`),
        'sabr-saved');
      return true;
    } catch (e) {
      logWarn(`${tag} pending-merge 入库失败: ${(e as Error).message}（轨文件保留）`);
      cleanOwn();
      return false;
    }
  }


  /** 清理 SABR 沙箱临时轨/中间产物，保留已入库成品一份（593修复 4236） */
  private cleanupSabrTempFiles(keepSrc: string, savedPath: string): void {
    const paths: Set<string> = new Set<string>();
    this.ytSabrTrackPaths.forEach((path: string) => {
      // 只保护清单明确引用的保留轨，其余轨照常清（防额外轨孤儿）
      if (!(this.ytSabrKeepTracks && this.ytSabrKeepTrackPaths.has(path))) {
        paths.add(path);
      }
    });
    this.ytSabrFinalizePaths.forEach((path: string) => {
      paths.add(path);
    });
    if (keepSrc.length > 0 && keepSrc !== savedPath &&
      !(this.ytSabrKeepTracks && this.ytSabrKeepTrackPaths.has(keepSrc))) {
      paths.add(keepSrc);
    }
    paths.forEach((path: string) => {
      if (path.length === 0 || path === savedPath) {
        return;
      }
      MediaHelper.unregisterTempFile(path);
      try {
        const st = fs.statSync(path);
        if (st.ino !== BigInt(0)) {
          fs.unlinkSync(path);
        }
      } catch (e) {
        // 已不存在
      }
    });
    this.ytSabrFinalizePaths.clear();
  }

  /**
   * r615：把沙箱合成产物拷到公共下载目录，登记相册，并建一个 COMPLETED 下载任务，
   * 让用户在下载列表与系统相册里都能看到这份成品。
   */
  private async sabrRegisterLocalFile(ctx: common.UIAbilityContext,
    srcPath: string, fileName: string): Promise<string> {
    await PublicDownloadDir.ensurePublicDirPath(ctx);
    const dir: string = MediaHelper.downloadDirForDownload(ctx);
    // 593残余(4259)：唯一文件名排他分配，拷贝失败抛错（不退回沙箱冒充入库），
    // 部分拷贝按 inode 复核清理；成品只留公共目录一份
    const dot: number = fileName.lastIndexOf('.');
    const stem: string = dot > 0 ? fileName.substring(0, dot) : fileName;
    const ext: string = dot > 0 ? fileName.substring(dot) : '';
    let dest: string = '';
    let destName: string = fileName;
    for (let seq: number = 0; seq < 1000; seq++) {
      destName = seq === 0 ? fileName : `${stem} (${seq})${ext}`;
      dest = `${dir}/${destName}`;
      // r757：fs.accessSync 返回 boolean 不抛错，旧 try/catch 永不 break，
      // 序号一路涨到 999 抛「序号已耗尽」，合成成品入库必失败
      if (!fs.accessSync(dest)) {
        break;
      }
      if (seq === 999) {
        throw new Error('成品文件名序号已耗尽');
      }
    }
    let destIno: bigint = BigInt(0);
    try {
      fs.copyFileSync(srcPath, dest);
      destIno = fs.statSync(dest).ino;
      const srcSize: number = fs.statSync(srcPath).size;
      const destSize: number = fs.statSync(dest).size;
      if (destSize !== srcSize) {
        throw new Error(`拷贝不完整 ${destSize}/${srcSize}`);
      }
    } catch (e) {
      try {
        const st = fs.statSync(dest);
        if (destIno === BigInt(0) || st.ino === destIno) {
          fs.unlinkSync(dest);
        }
      } catch (e2) {
        // 目标未创建
      }
      throw new Error(`拷到下载目录失败: ${(e as Error).message}`);
    }
    this.ytSabrRegisterNote = '';
    try {
      await MediaHelper.registerVideoInGallery(ctx, dest, destName);
    } catch (e) {
      logWarn(`ShareParseWeb yt SABR 相册登记失败: ${(e as Error).message}`);
      this.ytSabrRegisterNote += '（相册登记失败，文件在下载目录）';
    }
    try {
      let size: number = 0;
      try { size = fs.statSync(dest).size; } catch (e) { size = 0; }
      if (this.ytSabrTaskId.length > 0) {
        await DownloadEngine.getInstance().completeExternalTask(
          this.ytSabrTaskId, destName, dest, size, this.ytSabrIncomplete);
      } else {
        await DownloadEngine.getInstance().registerLocalCompleted(
          'youtube-sabr://' + this.ytTargetUrl, destName, dest, size);
      }
    } catch (e) {
      logWarn(`ShareParseWeb yt SABR 登记下载任务失败: ${(e as Error).message}`);
      this.ytSabrRegisterNote += '（下载列表登记失败，文件在下载目录）';
    }
    return dest;
  }

  /** r612：读文件前 n 字节的十六进制，用于确认容器魔数 */
  private readHeadHex(path: string, n: number): string {
    try {
      const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(n);
        fs.readSync(f.fd, buf, { offset: 0, length: n });
        const u: Uint8Array = new Uint8Array(buf);
        let h: string = '';
        for (let i: number = 0; i < u.length; i++) {
          h += ('0' + u[i].toString(16)).slice(-2);
        }
        return h;
      } finally {
        fs.closeSync(f);
      }
    } catch (e) {
      return '-';
    }
  }

  /**
   * r506：一轮推特 DOM 轮询。判定顺序：敏感确认钮先点（点完等媒体露
   * 出）→ 每轮用 ShareParser.twitterWebResult 组装（视频在前、图片在
   * 后）→ 纯视频立即收尾、图文 / 混合等候选签名连续两轮一致且已过
   * 2.5 秒再收尾 → 页面自渲染错误文案连续两轮按页错收尾 → 12 秒上
   * 限（有最佳快照按快照交付，否则按 stage 失败）。
   * r625：gate（sensitive / login）在场改免登录直下优先——已组装出
   * twimg 直链 / 可用原图线索即放行成功收尾（reason 带 gate-bypass，
   * 图片线索先让 reveal probe 点钮防 r506 模糊占位假成功）；零可用
   * 线索才封死成功收尾、只继续点钮与轮询，12 秒上限按 gate 类别给
   * 专用失败文案（reason=blocked-gate-<gate>），有最佳快照先交付。
   * gate 解除后的帧按原口径走。登录
   * 墙在加载早期可能闪现（无 article 时误判），只在上限那一帧仍在
   * 场才算数、不会误杀正常渲染。
   * r509：auth=logged-out 连 3 轮且（gate 在场或本轮毫无媒体信号）
   * → 登录墙提前收尾（reason=blocked-login-wall，文案
   * TW_WEB_LOGIN_WALL_MESSAGE 引导去浏览页签登录）：r508 真机定性
   * 未登录视角的敏感警告根本没有可点的「显示」钮，等满 12 秒纯空转。
   */
  private pollTwWeb(): void {
    if (this.twSettled) {
      return;
    }
    try {
      this.webController.runJavaScript(TW_POLL_SCRIPT).then((raw: string) => {
        if (this.twSettled) {
          return;
        }
        let payload: string = raw ?? '';
        if (payload.startsWith('"')) {
          try {
            payload = JSON.parse(payload) as string;
          } catch (e) {
            payload = '';
          }
        }
        const data: TwWebData | null = payload.length > 0 ? ShareParser.parseTwWebData(payload) : null;
        if (data === null) {
          return;
        }
        this.twPollCount++;
        const elapsed: number = Date.now() - this.twStartAt;
        if (data.htmlLen > 2000) {
          this.twSawRender = true;
        }
        this.twPageTextLast = data.pageText;
        const kept: TwWebImage[] = ShareParser.twKeptImages(data);
        const authShown: string = data.auth === 'in' ? 'logged-in' : (data.auth === 'out' ? 'logged-out' : '-');
        logInfo(`ShareParseWeb tw poll#${this.twPollCount} t=${elapsed} v=${data.video.length > 0 ? 1 : 0} ` +
          `hv=${data.hasVideo ? 1 : 0} perf=${data.perf.length > 0 ? 1 : 0} perfs=${data.perfVideos.length} ` +
          `svids=${data.stateVideoUrls.length} vhint=${data.videoHint} simgs=${data.stateImageCount} ` +
          `imgs=${data.images.length} kept=${kept.length} ` +
          `gate=${data.gate.length > 0 ? data.gate : '-'} auth=${authShown} htmlLen=${data.htmlLen}`);
        // r507：reveal 探针每轮一行——钮探没探到、点没点成，下份日志直接定性
        logInfo(`ShareParseWeb tw web reveal probe btn=${data.revealBtn.length > 0 ? data.revealBtn : '-'} ` +
          `clicked=${this.twRevealClicked ? 1 : 0}`);
        // r509：未登录连续轮数镜像——auth='out' 才累加，其余帧（in / 探不到）立即清零，必须连 3 轮
        if (data.auth === 'out') {
          this.twLoggedOutStreak++;
        } else {
          this.twLoggedOutStreak = 0;
        }
        // 与小红书轨同一个安全网：第 3 轮地址仍空 / about:blank 时重发一次导航
        if (this.twPollCount === 3 && !this.twReloadIssued) {
          let cur: string = '';
          try {
            cur = this.webController.getUrl();
          } catch (e) {
            cur = '';
          }
          if (cur.length === 0 || cur === 'about:blank') {
            this.twReloadIssued = true;
            try {
              this.webController.loadUrl(this.twTargetUrl);
              logInfo('ShareParseWeb tw reload issued');
            } catch (e) {
              // 忽略
            }
          }
        }
        // 页面状态定性（敏感拦截层 / 登录墙）：镜像当前帧，出现 / 解除各落一行
        if (data.gate !== this.twGateLogged) {
          if (data.gate.length > 0) {
            logInfo(`ShareParseWeb tw web gate=${data.gate}`);
          } else if (this.twGateLogged.length > 0) {
            logInfo('ShareParseWeb tw web gate cleared');
          }
          this.twGateLogged = data.gate;
        }
        const gated: boolean = data.gate.length > 0;
        // 敏感内容确认钮：探到钮就发点击脚本；脚本回 clicked 才置位，
        // 回 none（钮还没长出来 / 没匹配上）下一轮重试，不再一锤定音
        if (data.revealGate && !this.twRevealInFlight &&
          (!this.twRevealClicked || Date.now() - this.twRevealLastAt >= 3000)) {
          this.twRevealInFlight = true;
          this.twRevealLastAt = Date.now();
          logInfo('ShareParseWeb tw web reveal clicked');
          try {
            this.webController.runJavaScript(TW_REVEAL_SCRIPT).then((r: string) => {
              this.twRevealInFlight = false;
              let out: string = r ?? '';
              if (out.startsWith('"')) {
                try {
                  out = JSON.parse(out) as string;
                } catch (e) {
                  // 解包失败就按原文落日志
                }
              }
              if (out.startsWith('clicked')) {
                this.twRevealClicked = true;
              }
              logInfo(`ShareParseWeb tw web reveal result=${out}`);
            }).catch((e: Error) => {
              this.twRevealInFlight = false;
              logWarn(`ShareParseWeb tw web reveal failed msg=${e.message}`);
            });
          } catch (e) {
            this.twRevealInFlight = false;
          }
        }
        // 本轮组装（有结果就更新最佳快照与候选签名）。r625 免登录直下
        // 优先：gate 在场也先组装判线索——video.twimg.com 直链（元素 /
        // perf / 脚本扫描组装出的 video 候选）是真直链、gate 盖不住，
        // 有即放行；只有 pbs 图片时，若 reveal 钮还没点过先让 probe 点
        // 钮揭开（防 r506 模糊占位假成功），探不到钮 / 已点过 gate 仍在
        // 才放行原图候选。零可用线索 result=null，签名清零、快照不更
        // 新，后面登录墙 / gate 定性收尾照旧。
        const assembled: ShareParseResult | null = ShareParser.twitterWebResult(data);
        const assembledVideo: boolean = assembled !== null &&
          assembled.candidates.some((c: ShareCandidate): boolean => c.kind === 'video');
        const assembledImage: boolean = assembled !== null &&
          assembled.candidates.some((c: ShareCandidate): boolean => c.kind === 'image');
        const assembledImgCount: number = assembled === null ? 0 :
          assembled.candidates.filter((c: ShareCandidate): boolean => c.kind === 'image').length;
        // r642/r643：gate 在场、video=0、image<=1 时单图多半是封面/模糊
        // 占位或登录引导图——不按正常图片结算建任务，继续 reveal 重试+
        // 内联深探；真视频/多图线索出现即走 gate-bypass，深探仍拿不到
        // 有效媒体则按 blocked-gate 登录引导收尾。唯一放行：已登录且已
        // 点开遮罩、无视频结构提示的真单图（登录态下正常解析兼容）。
        const gateSingleTrusted: boolean = data.auth === 'in' && this.twRevealClicked &&
          assembledImgCount === 1 && !data.hasVideo && data.videoHint === 0;
        const gateSuspect: boolean = gated && !assembledVideo && assembledImgCount <= 1 &&
          !gateSingleTrusted;
        this.twGateSuspect = gateSuspect;
        if (gateSuspect) {
          logInfo(`ShareParseWeb tw web gate deep-probe gate=${data.gate} hv=${data.hasVideo ? 1 : 0} ` +
            `vhint=${data.videoHint} imgs=${assembledImgCount} auth=${authShown} elapsed=${elapsed}`);
        }
        const gatedUsable: boolean = gated && assembled !== null && !gateSuspect &&
          (assembledVideo || (assembledImage && (!data.revealGate || this.twRevealClicked)));
        if (gatedUsable && assembled !== null) {
          logInfo(`ShareParseWeb tw web gate bypass gate=${data.gate} candidates=${assembled.candidates.length} ` +
            `video=${assembledVideo ? 1 : 0} image=${assembledImage ? 1 : 0} auth=${authShown}`);
        }
        const result: ShareParseResult | null = (gated && !gatedUsable) ? null : assembled;
        if (result !== null) {
          this.twBestResult = result;
          const sig: string = result.candidates.map((c: ShareCandidate): string => c.url).join('|');
          const hasVideo: boolean = result.candidates.some((c: ShareCandidate): boolean => c.kind === 'video');
          const videoCount: number = result.candidates.filter((c: ShareCandidate): boolean => c.kind === 'video').length;
          const imgCount: number = result.candidates.length - videoCount;
          if (hasVideo && data.images.length === 0) {
            // 纯视频：媒体齐了（图片一张都没有），立即收尾
            this.logTwRenderHit('video', result.candidates.length, gated ? `gate-bypass-${data.gate}` : '');
            logWarn(`推特页面解析成功: ${result.title}，${result.candidates.length} 个媒体`);
            this.settleTwWeb(result, null, gated ? 'success-video-gate-bypass' : 'success-video');
            return;
          }
          if (sig === this.twPrevKey && elapsed >= 2500) {
            // 图文 / 混合：候选连续两轮一致且已过 2.5 秒，判定稳定收尾
            const kind: string = hasVideo ? 'mixed' : 'images';
            this.logTwRenderHit(kind, result.candidates.length, gated ? `gate-bypass-${data.gate}` : '');
            logWarn(`推特页面解析成功: ${result.title}，${result.candidates.length} 个媒体`);
            this.settleTwWeb(result, null,
              gated ? `success-${kind}-gate-bypass` : (hasVideo ? 'success-mixed' : 'success-images'));
            return;
          }
          this.twPrevKey = sig;
        } else {
          this.twPrevKey = '';
        }
        // 页面自渲染错误文案：没提取到任何媒体时才算数，连续两轮命中按页错收尾（r507：gate 在场不走此路，上限处按 gate 定性）
        if (result === null && !gated) {
          const marker: string = spTwErrorMarker(data.pageText);
          if (marker.length > 0 && data.htmlLen > 0) {
            this.twErrorStreak++;
            if (this.twErrorStreak >= 2) {
              logInfo(`ShareParseWeb tw pageText=${spTrunc(this.twPageTextLast.replace(/[\r\n]+/g, ' '), 160)}`);
              this.logTwRenderHit('error', 0);
              this.settleTwWeb(null, new Error(TW_WEB_FAIL_MESSAGE), 'page-error');
              return;
            }
          } else {
            this.twErrorStreak = 0;
          }
        }
        // r509：登录墙提前收尾——auth=logged-out 连 3 轮且（gate 在场或
        // 本轮毫无媒体信号）时立即按登录墙定性收尾，不再空转满 12 秒：
        // 未登录视角的敏感警告没有「显示」钮可点（r508 真机 probe 恒
        // btn=-），等下去不会有进展。有媒体信号的帧不触发（公开推文未
        // 登录也能渲染，组装 / 稳定收尾在上面已先行处理）；auth 要页面
        // 渲染出登录链接才报 out、再加连 3 轮，慢渲染不会误伤。
        if (this.twLoggedOutStreak >= 3) {
          const noMedia: boolean = result === null && kept.length === 0 &&
            data.video.length === 0 && data.perfVideos.length === 0 && data.stateVideoUrls.length === 0;
          // r625：有可用线索（gatedUsable / 已组装结果 / 最佳快照）不走登录墙，先走候选下载
          if (((gated && !gatedUsable && (this.twBestResult === null || gateSuspect)) || noMedia) &&
            !(gateSuspect && elapsed < 6000)) {
            logInfo(`ShareParseWeb tw web login wall streak=${this.twLoggedOutStreak} poll=${this.twPollCount} ` +
              `gate=${data.gate.length > 0 ? data.gate : '-'}`);
            this.logTwRenderHit('error', 0, 'login-wall');
            this.settleTwWeb(null, new Error(TW_WEB_LOGIN_WALL_MESSAGE), 'blocked-login-wall');
            return;
          }
        }
        // 12 秒上限：gate 还在按 gate 定性失败；有最佳快照按快照交付，否则按 stage 失败
        if (elapsed >= 12000) {
          const capSuspect: boolean = gateSuspect && this.twBestResult !== null &&
            !this.twBestResult.candidates.some((c: ShareCandidate): boolean => c.kind === 'video') &&
            this.twBestResult.candidates.length <= 1;
          if (this.twBestResult !== null && !capSuspect) {
            const best: ShareParseResult = this.twBestResult;
            const hasVideo: boolean = best.candidates.some((c: ShareCandidate): boolean => c.kind === 'video');
            const hasImage: boolean = best.candidates.some((c: ShareCandidate): boolean => c.kind === 'image');
            const kind: string = hasVideo && hasImage ? 'mixed' : (hasVideo ? 'video' : 'images');
            this.logTwRenderHit(kind, best.candidates.length, gated ? `gate-bypass-${data.gate}` : '');
            logWarn(`推特页面解析成功: ${best.title}，${best.candidates.length} 个媒体`);
            this.twSettleBest = true;
            this.settleTwWeb(best, null, gated ? 'success-best-gate-bypass' : 'success-best');
          } else if (gated) {
            this.logTwRenderHit('error', 0, `gate-${data.gate}`);
            this.settleTwWeb(null, new Error(this.twGateFailMessage(data.gate)), `blocked-gate-${data.gate}`);
          } else {
            this.logTwRenderHit('timeout', 0, this.twSawRender ? 'no-media' : 'no-render');
            this.settleTwWeb(null, new Error(TW_WEB_FAIL_MESSAGE), 'timeout');
          }
        }
      }).catch((e: Error) => {
        logWarn(`ShareParseWeb tw poll error msg=${e.message}`);
      });
    } catch (e) {
      // 控制器没挂上时调用会抛，忽略
    }
  }

  /**
   * r498：一轮小红书 DOM 轮询。判定顺序与抖音轨同构：video 直链 → 性能
   * 探针旁路 → 页面自渲染错误文本（连续两轮）→ 视频笔记模拟点击唤醒 →
   * 图文双轮稳定收尾 → 12 秒上限（有图走最佳图集、否则按 stage 失败）。
   * 视频笔记（有 video 元素 / og:type 带 video / 当前地址带 type=video）
   * 永不走图文收尾——封面图混进来会误报（抖音 r317 同一个坑）。
   * r499：视频命中先分流——纯视频（kept==0 / 唯一图是封面）立即收尾；
   * 实况 / 混合（kept>=2，或 kept==1 判真照片）记待组装视频，在图文
   * 稳定判定处多一条混合收尾（视频 + 静图全量），12 秒上限处同样先按
   * 混合最佳快照兜底、图集散尽才降为纯视频。
   * r500：图片计数改走围栏后口径（xhsFilterImages）；实况 / 混合先入
   * 收集态——整组视频靠 DOM 枚举 + perf 全量 + 脚本翻页收齐，收集结束
   * （xhsCollectDone）才许稳定收尾，上限兜底按已收集的整组交付。
   */
  private pollXhsWeb(): void {
    if (this.xhsSettled) {
      return;
    }
    try {
      this.webController.runJavaScript(XHS_POLL_SCRIPT).then((raw: string) => {
        if (this.xhsSettled) {
          return;
        }
        // 解包口径与抖音轮询一致：字符串结果会被 ArkWeb 再包一层引号
        let payload: string = (raw ?? '').trim();
        if (payload.startsWith('"')) {
          try {
            payload = JSON.parse(payload) as string;
          } catch (e) {
            payload = '';
          }
        }
        if (payload.length === 0) {
          return;
        }
        const data: XhsWebData | null = ShareParser.parseXhsWebData(payload);
        if (data === null) {
          return;
        }
        this.xhsPollCount++;
        if (data.htmlLen > 2000) {
          if (!this.xhsSawRender) {
          this.xhsSawRender = true;
          this.xhsFirstRenderAt = Date.now();
          this.resetXhsDeadline(this.xhsExtractGen);
        }
        }
        if (data.pageText.length > 0) {
          this.xhsPageTextLast = data.pageText;
        }
        const filtered: XhsFilterResult = ShareParser.xhsFilterImages(data);
        const kept: XhsWebImage[] = filtered.kept;
        logInfo(`ShareParseWeb xhs poll#${this.xhsPollCount} t=${Date.now() - this.xhsStartAt}ms ` +
          `v=${data.video.length > 0 ? spTrunc(data.video, 120) : '-'} hv=${data.hasVideo ? 1 : 0} ` +
          `perf=${data.perf.length > 0 ? spTrunc(data.perf, 120) : '-'} ` +
          `title=${data.title.length > 0 ? spTrunc(data.title, 40) : '-'} imgs=${data.images.length} ` +
          `kept=${kept.length} dropped=${filtered.dropped}${filtered.fenced ? ' fence=wl' : ''} ` +
          `vids=${data.videos.length} perfs=${data.perfVideos.length} ` +
          `stateVids=${data.stateVideoUrls.length} stateHit=${data.stateHitName.length > 0 ? data.stateHitName : '-'} ` +
          `htmlLen=${data.htmlLen}`);
        // r502：内存探针收获——状态对象在页面水合后只存在约一轮，必须
        // 在探到的当轮就落袋，且不能等视频命中 / 待组装置位（r501 真机
        // 就是死在这里：探到 6 条的那轮没命中视频、收获没被调用，下一
        // 轮状态已被消费）。每轮无条件先收，收集池只增不减，后续空轮
        // 不覆盖存量。
        this.harvestXhsStateVideos(data);
        // 安全网：第 3 轮（约 1.5 秒）当前地址仍是 about:blank，说明目标
        // 导航被吞了——重发一次（最多一次），与抖音同口径
        if (this.xhsPollCount === 3 && !this.xhsReloadIssued) {
          let cur: string = 'unknown';
          try {
            cur = this.webController.getUrl();
          } catch (e) {
            // 读不到当前地址就不重发
          }
          if (cur === '' || cur === 'about:blank') {
            this.xhsReloadIssued = true;
            logInfo('ShareParseWeb xhs reload issued');
            try {
              this.webController.loadUrl(this.xhsTargetUrl);
            } catch (e) {
              logWarn(`小红书解析 Web 重发加载失败: ${(e as Error).message}`);
            }
          }
        }
        // 当前落点地址（跟跳后才是真地址，候选 Referer 与视频笔记判定都按它）
        let pageUrl: string = this.xhsTargetUrl;
        try {
          const cur: string = this.webController.getUrl();
          if (cur.startsWith('http')) {
            pageUrl = cur;
          }
        } catch (e) {
          // 读不到就用目标地址
        }
        const isVideoNote: boolean = data.hasVideo ||
          data.ogType.toLowerCase().indexOf('video') >= 0 ||
          pageUrl.indexOf('type=video') >= 0;
        // 视频命中判定（r499 改）：元素直链优先、其次 perf 旁路。实况 /
        // 混合笔记不再一命中就收尾——同轮还有静图（kept>=2，或 kept==1
        // 且与 poster 不同源判真照片）时先把视频记为待组装，等图片组
        // 稳定后与静图一起出混合候选；kept==0（纯视频，如 RePlayX）或
        // 唯一一张图判为封面时仍按 r498 口径单视频立即收尾。
        // r500：进入待组装即置 xhsPendingMixed 并转入收集态（见下方），
        // 整组视频由 collectXhsVideos / driveXhsCollection 收齐，
        // xhsPendingVideoUrl 只保留第一个命中地址供上限兜底降级用。
        let hitVideoUrl: string = '';
        let hitViaPerf: boolean = false;
        if (data.video.startsWith('http')) {
          hitVideoUrl = data.video;
        } else if (data.perf.startsWith('http')) {
          hitVideoUrl = data.perf;
          hitViaPerf = true;
        }
        if (hitVideoUrl.length > 0 && !this.xhsPendingMixed) {
          const wantMixed: boolean = kept.length >= 2 ||
            (kept.length === 1 && ShareParser.xhsIsRealPhoto(kept[0], data.poster));
          if (wantMixed) {
            this.xhsPendingMixed = true;
            this.xhsPendingVideoUrl = hitVideoUrl;
            this.xhsPendingFromPerf = hitViaPerf;
            logInfo(`ShareParseWeb xhs video pending url=${spTrunc(hitVideoUrl, 120)} kept=${kept.length}`);
            if (hitViaPerf) {
              logInfo(`ShareParseWeb xhs perf accepted url=${spTrunc(hitVideoUrl, 120)}`);
            }
          } else {
            // 纯视频收尾（r498 两条分支口径不变：元素直链 / perf 旁路）
            const vResult: ShareParseResult | null = ShareParser.xhsVideoResultFromWeb(data, pageUrl);
            if (vResult !== null) {
              this.logXhsRenderHit('video', 1);
              logWarn(`小红书页面解析成功: ${vResult.title}`);
              this.settleXhsWeb(vResult, null, 'success-video');
              return;
            }
            if (data.perf.startsWith('http')) {
              const perfData: XhsWebData = new XhsWebData();
              perfData.video = data.perf;
              perfData.title = data.title;
              const pResult: ShareParseResult | null = ShareParser.xhsVideoResultFromWeb(perfData, pageUrl);
              if (pResult !== null) {
                logInfo(`ShareParseWeb xhs perf accepted url=${spTrunc(data.perf, 120)}`);
                this.logXhsRenderHit('video', 1);
                logWarn(`小红书页面解析成功(性能条目): ${pResult.title}`);
                this.settleXhsWeb(pResult, null, 'success-video');
                return;
              }
            }
          }
        }
        // r500：收集态——每轮把 DOM / data 属性 / perf 里见到的视频并进
        // 实况组，再驱动翻页收集；混合稳定收尾在下面等 xhsCollectDone。
        // 本轮不满足混合条件（如静图暂时掉回 0 张）也不收尾，继续等
        // 图片组稳定或 12 秒上限兜底交付（与 r499 同口径）。
        if (this.xhsPendingMixed) {
          this.collectXhsVideos(data);
          this.driveXhsCollection(data, kept.length);
        }
        // 页面自渲染错误文本收尾：无 video 元素、无图集、可见文本连续
        // 两轮带错误标记——页面自己已经给出结论，再等也不会有媒体
        const errMarker: string = spXhsErrorMarker(data.pageText);
        if (errMarker.length > 0 && !data.hasVideo && kept.length === 0 && data.htmlLen > 0) {
          this.xhsErrorStreak++;
          if (this.xhsErrorStreak >= 2) {
            logInfo(`ShareParse xhs pageText=${spTrunc(spOneLine(data.pageText), 200)}`);
            this.logXhsRenderHit('error', 0);
            this.settleXhsWeb(null,
              new Error(`小红书解析失败：${spTrunc(spOneLine(data.pageText), 80)}`), 'page-error');
            return;
          }
        } else {
          this.xhsErrorStreak = 0;
        }
        // 视频笔记内容已加载却连续两轮没 video 元素：模拟点一次唤醒
        // 播放器（每次提取至多一次，脚本与抖音共用同一个通用实现）
        if (isVideoNote && !this.xhsTapIssued) {
          if (!data.hasVideo && (data.htmlLen > 10000 || data.title.length > 0)) {
            this.xhsNoVideoStreak++;
            if (this.xhsNoVideoStreak >= 2) {
              this.xhsTapIssued = true;
              logInfo('ShareParseWeb xhs tap simulated');
              try {
                this.webController.runJavaScript(DOUYIN_TAP_SCRIPT).catch(() => {
                  // 点不到也没关系，继续轮询等上限
                });
              } catch (e) {
                // 控制器异常时忽略，后续轮询照常
              }
            }
          } else {
            this.xhsNoVideoStreak = 0;
          }
        }
        // 图文收尾：过滤后图片非空、连续两轮逐项不变（稳定）、已跑满
        // 2.5 秒——懒加载还在往 DOM 里补图时签名会变，不算稳
        const keptKey: string = kept.map((img: XhsWebImage) => img.url).join('|');
        // r499 实况 / 混合收尾：待组装视频在手、图片组连续两轮不变且已
        // 跑满 2.5 秒（与图文轨同一稳定口径）——组装视频 + 静图全量的
        // 混合候选。视频笔记走不到下面的图文收尾，这里是实况笔记唯一
        // 的稳定收尾点。
        // r500：多一条收集闸——整组视频收齐（xhsCollectDone）才许在这
        // 里收尾，否则第一张实况刚播上就会把整组提前交付；组装入参是
        // 收集到的整组视频（单实况时就是 1 个，与 r499 一致）。
        if (this.xhsPendingMixed && this.xhsCollectDone && this.xhsLiveVideos.length > 0 &&
          kept.length > 0 && keptKey === this.xhsPrevKeptKey && Date.now() - this.xhsStartAt >= 2500) {
          const mResult: ShareParseResult | null =
            ShareParser.xhsMixedResultFromWeb(data, pageUrl, this.xhsLiveVideos);
          if (mResult !== null) {
            const imgCount: number = mResult.candidates.length - this.xhsLiveVideos.length;
            this.logXhsRenderMixed(this.xhsLiveVideos.length, imgCount);
            logWarn(`小红书页面解析成功(实况): ${mResult.title}，视频 ${this.xhsLiveVideos.length} 个 + 图片 ${imgCount} 张`);
            this.settleXhsWeb(mResult, null, 'success-mixed');
            return;
          }
        }
        if (!isVideoNote && kept.length > 0 && keptKey === this.xhsPrevKeptKey &&
          Date.now() - this.xhsStartAt >= 2500) {
          const iResult: ShareParseResult | null = ShareParser.xhsImageResultFromWeb(data, pageUrl);
          if (iResult !== null) {
            this.logXhsRenderHit('images', iResult.candidates.length);
            logWarn(`小红书页面解析成功(图文): ${iResult.title}，共 ${iResult.candidates.length} 张`);
            this.settleXhsWeb(iResult, null, 'success-images');
            return;
          }
        }
        this.xhsPrevKeptKey = keptKey;
        // 12 秒渲染等待上限：走到这里说明本轮已把各路提取都跑过仍无果——
        // 手里有图（一直没稳住）用本轮图集交付，否则按 stage 定性失败
        if (Date.now() - this.xhsStartAt >= 12000) {
          // r499：待组装视频在手——图集还在就按最佳快照出混合候选（不
          // 退回纯视频）；图集散尽了按纯视频交付（视频本身实打实命中）
          // r500：混合快照用收集到的整组视频（收集没跑完也按已收到的
          // 交付，不硬凑）；降级纯视频取整组第一个（没有再退回待组装
          // 记录的第一个命中地址）。
          if (this.xhsPendingMixed) {
            if (kept.length > 0 && this.xhsLiveVideos.length > 0) {
              const mResult: ShareParseResult | null =
                ShareParser.xhsMixedResultFromWeb(data, pageUrl, this.xhsLiveVideos);
              if (mResult !== null) {
                this.xhsSettleBest = true;
                const imgCount: number = mResult.candidates.length - this.xhsLiveVideos.length;
                this.logXhsRenderMixed(this.xhsLiveVideos.length, imgCount);
                logWarn(`小红书页面解析成功(实况): ${mResult.title}，视频 ${this.xhsLiveVideos.length} 个 + 图片 ${imgCount} 张`);
                this.settleXhsWeb(mResult, null, 'success-mixed');
                return;
              }
            }
            const onlyData: XhsWebData = new XhsWebData();
            onlyData.video = this.xhsLiveVideos.length > 0 ? this.xhsLiveVideos[0] : this.xhsPendingVideoUrl;
            onlyData.title = data.title;
            const onlyResult: ShareParseResult | null = ShareParser.xhsVideoResultFromWeb(onlyData, pageUrl);
            if (onlyResult !== null) {
              this.xhsSettleBest = true;
              this.logXhsRenderHit('video', 1);
              logWarn(`小红书页面解析成功: ${onlyResult.title}`);
              this.settleXhsWeb(onlyResult, null, 'success-video');
              return;
            }
          }
          if (!isVideoNote && kept.length > 0) {
            const bResult: ShareParseResult | null = ShareParser.xhsImageResultFromWeb(data, pageUrl);
            if (bResult !== null) {
              this.xhsSettleBest = true;
              this.logXhsRenderHit('images', bResult.candidates.length);
              logWarn(`小红书页面解析成功(图文): ${bResult.title}，共 ${bResult.candidates.length} 张`);
              this.settleXhsWeb(bResult, null, 'success-images');
              return;
            }
          }
          this.logXhsRenderHit('timeout', 0, this.xhsSawRender ? 'no-media' : 'no-render');
          this.settleXhsWeb(null, new Error(XHS_WEB_FAIL_MESSAGE), 'timeout');
          return;
        }
      }).catch(() => {
        // 页面还没跑起来时读不到，下一轮再试
      });
    } catch (e) {
      // 控制器没挂上时调用会抛，等下一轮
    }
  }

  /** 一轮 DOM 轮询：video 给了 http 直链就成功；没 video 元素且大图齐了、页面跑满 3 秒按图文成功 */
  private pollDouyinWeb(): void {
    if (this.webSettled || !this.webActive) {
      return;
    }
    // r621：重载/切桌面页后等新页面 onPageEnd 再检测——旧 DOM 还在时轮询
    // 只会读到墙页错误文本误判 page-error（auto-reload 抢跑根因）。8 秒还没
    // 等到 pageEnd 则兜底放行（导航异常时不挂死，总截止仍在）。
    if (this.webAwaitPageEnd) {
      if (Date.now() - this.webNavIssuedAt < 8000) {
        return;
      }
      this.webAwaitPageEnd = false;
      logInfo('ShareParseWeb await pageEnd timeout, resume polling');
    }
    const gen: number = this.webNavGen;
    try {
      this.webController.runJavaScript(DOUYIN_POLL_SCRIPT).then((raw: string) => {
        // r621：在途轮询的回包若已跨代次（期间发了重载/切页）或仍在等新
        // pageEnd，整包丢弃——它读的是旧页面。
        if (this.webSettled || gen !== this.webNavGen || this.webAwaitPageEnd) {
          return;
        }
        // 与 BrowserLite collectDomVideoSources 同一套解包：字符串结果会被再包一层引号
        let payload: string = (raw ?? '').trim();
        if (payload.startsWith('"')) {
          try {
            payload = JSON.parse(payload) as string;
          } catch (e) {
            payload = '';
          }
        }
        if (payload.length === 0) {
          return;
        }
        const data: DouyinWebData | null = ShareParser.parseDouyinWebData(payload);
        if (data === null) {
          return;
        }
        // r314 诊断：每轮解出数据就落一行——地址、探针、标题、图数、文档长度、正文开头
        this.pollCount++;
        const hint: string = spTrunc(spOneLine(data.bodyHint), 60);
        logInfo(`ShareParseWeb poll#${this.pollCount} t=${Date.now() - this.webStartAt}ms ` +
          `v=${data.video.length > 0 ? spTrunc(data.video, 120) : '-'} hv=${data.hasVideo ? 1 : 0} ` +
          `perf=${data.perf.length > 0 ? spTrunc(data.perf, 120) : '-'} ` +
          `title=${data.title.length > 0 ? spTrunc(data.title, 40) : '-'} imgs=${data.images.length} ` +
          `ia=${data.imagesAll.length} htmlLen=${data.htmlLen} body=${hint.length > 0 ? hint : '-'}`);
        // r496：记住最近一轮的页面可见文本（页错判定、渲染超时报错带原话都用它）
        if (data.pageText.length > 0) {
          this.webPageTextLast = data.pageText;
        }
        // r325：脚本回传的其他作品跳过数是本轮扫描口径，取全程最大，收尾时统一落一行
        const owSkipNow: number = spOwSkip(payload);
        if (owSkipNow > this.webOtherWorkSkip) {
          this.webOtherWorkSkip = owSkipNow;
        }
        // r326 诊断：本轮赢家元素的结构指纹（与本轮 imgsAll 同序），收尾落 domfp 时取用
        const fpsNow: string[] = spFps(payload);
        // r327：脚本回传的结构过滤丢弃数是本轮口径，取全程最大，收尾时统一落一行
        const structDropNow: number = spStructDrop(payload);
        if (structDropNow > this.webStructDropMax) {
          this.webStructDropMax = structDropNow;
        }
        // r328：脚本数据过滤的本轮口径——丢弃数取全程最大、集合大小记最后一轮；
        // 最佳快照捕获时再与图集同轮各存一份（见下方快照块）
        const scriptDropNow: number = spScriptDrop(payload);
        if (scriptDropNow > this.webScriptDropMax) {
          this.webScriptDropMax = scriptDropNow;
        }
        const scriptIdsNow: number = spScriptIds(payload);
        this.webScriptIdsLast = scriptIdsNow;
        // r318：DOM 全量图集第一次非空时落一行首图地址备查；并先算好本轮图集
        // 是否与上一轮逐项相同（稳定判定，收尾分支用），上一轮的记录在处理末尾更新。
        // r319：稳定判定还要算上页面本身——图集两轮不变但 htmlLen 还在涨，说明
        // 渲染没完、后面的图还没进 DOM（r318 真机首试就这样只收到 1 张），不算稳；
        // 同时把见过的最大图集存成最佳快照，给 15 秒安全阀兜底用。
        if (data.imagesAll.length > 0 && !this.webImgsAllFirstLogged) {
          this.webImgsAllFirstLogged = true;
          logInfo(`ShareParseWeb imgsAll first=${spTrunc(data.imagesAll[0], 120)}`);
        }
        if (data.imagesAll.length > this.webBestImgsAll.length) {
          this.webBestImgsAll = data.imagesAll.slice();
          // r326：指纹与最佳快照同轮一起存，15 秒兜底收尾时 domfp 才和赢家对得上
          this.webBestFps = fpsNow.slice();
          // r328：脚本数据过滤口径与最佳快照同轮一起存，兜底收尾的 scriptids 才对得上
          this.webBestScriptDrop = scriptDropNow;
          this.webBestScriptIds = scriptIdsNow;
        }
        // r332：赢家全 loaded 才算稳——slides 是渐进渲染，第一轮 ia 才爬到 1 时，
        // 列表会在一个平台期里「列表 + htmlLen 连续两轮不变」被误收尾（r331 真机
        // 21:33:42 那轮 winners n=1、赢家 domfp 为 n0x0，图根本没加载完；第二轮
        // 页面已热才出全 5 张）。任一赢家 natural 为 0、或指纹缺失对不齐，都不算
        // 稳、继续轮询；15 秒最佳快照阀门保持原口径兜底。
        const loadedNow: number = spLoadedCount(fpsNow);
        const imgsAllLoaded: boolean = data.imagesAll.length > 0 &&
          fpsNow.length >= data.imagesAll.length && loadedNow >= data.imagesAll.length;
        const imgsAllStable: boolean = data.imagesAll.length > 0 &&
          spSameUrls(data.imagesAll, this.webPrevImgsAll) &&
          data.htmlLen === this.webPrevHtmlLen && imgsAllLoaded;
        // r317：pageEnd 可能迟到（r316 真机上内容先于最终 pageEnd 可读），轮询里
        // 再用 getUrl 补认一次页面类型——当前地址一落到 /share/video|note/ 就更新。
        try {
          this.noteDouyinPageType(this.webController.getUrl());
        } catch (e) {
          // 读不到当前地址就沿用 pageEnd 认的类型
        }
        // r315 安全网：第 3 轮（r496 起轮询 500ms，约 1.5 秒）当前地址仍是 about:blank，说明目标导航
        // 被吞了——重发一次（最多一次），落日志备查；导航已在途/已到达则不打扰。
        if (this.pollCount === 3 && !this.webReloadIssued) {
          let cur: string = 'unknown';
          try {
            cur = this.webController.getUrl();
          } catch (e) {
            // 读不到当前地址就不重发
          }
          if (cur === '' || cur === 'about:blank') {
            this.webReloadIssued = true;
            logInfo('ShareParseWeb reload issued');
            this.beginDouyinNav(this.webTargetUrl, false);
          }
        }
        // r622/r623：图集判定——pageType note/slides / aweme_type=68 / 路由图集
        // 在手即图集类，禁止 success-video 抢跑丢图片，也不再挡图文收尾分支；
        // 背景音乐归 audio，并存的真视频流归 video 候选与图集同时交付。
        const noteLike: boolean = this.webPageType === 'note' || this.webPageType === 'slides' ||
          data.awemeType === 68 || data.routerImages.length > 0;
        const effHasVideo: boolean = data.hasVideo && !noteLike;
        let musicUrl: string = data.routerMusic.startsWith('http') ? data.routerMusic : data.music;
        if (!musicUrl.startsWith('http') && ShareParser.isDouyinAudioUrl(data.video)) {
          musicUrl = ShareParser.sanitizeDouyinPlayUrl(data.video).length > 0 ?
            ShareParser.sanitizeDouyinPlayUrl(data.video) : data.video;
          const vidAt: number = musicUrl.indexOf('video_id=');
          if (vidAt >= 0) {
            musicUrl = musicUrl.substring(vidAt + 9).split('&')[0];
            try {
              musicUrl = decodeURIComponent(musicUrl);
            } catch (e) {
              // 解不开按原文
            }
          }
        }
        // r623：图集类并存真视频——DOM 直链优先，其次 perf 探针、路由
        // detail.video；音频/畸形 play 地址经净化拒绝（背景音乐不冒充视频）。
        // r624：纯图文（note / aweme_type=68，非 slides）没有主视频，页面
        // <video> 与 detail.video 挂的都是背景音乐流（常为无扩展名音频
        // 直链，靠扩展名判不出来）——绝不组装 _视频.mp4：尚无音乐候选时
        // 改归 audio，已有音乐候选则丢弃这条重复流。实况照片视频走
        // images[].video 独立展开，与主视频流同址时也不重复交付。
        const pureNote: boolean = this.webPageType !== 'slides' &&
          (this.webPageType === 'note' || data.awemeType === 68);
        let mixedVideoUrl: string = '';
        if (noteLike) {
          // r955：多图图文 detail.video duration=0 是背景音乐/静态 obj
          // 假主视频（服务器 r954 同口径），不组装；真实况在 images[].video。
          const multiImage: boolean = data.routerImages.length >= 2 ||
            data.imagesAll.length >= 2 || data.images.length >= 2;
          const mixedSources: string[] = [data.video, data.perf,
            (multiImage && data.routerVideoDurMs === 0) ? '' : data.routerVideo];
          for (const src of mixedSources) {
            if (src.startsWith('http') && !ShareParser.isDouyinAudioUrl(src)) {
              const cleanSrc: string = ShareParser.sanitizeDouyinPlayUrl(src);
              if (cleanSrc.startsWith('http')) {
                if (pureNote) {
                  let isLiveDup: boolean = false;
                  for (const lv of data.routerLive) {
                    if (ShareParser.sameDouyinMediaUrl(cleanSrc, lv)) {
                      isLiveDup = true;
                      break;
                    }
                  }
                  // r641：实况识别——流与已知 BGM 不同源（BGM 已另有地址时这条
                  // 不可能是 BGM）、或带实况字段提示、或时长是动图量级
                  // （video 元素 ≤8s / detail.video ≤10s）时，归实况视频候选
                  // 与图片同时交付；无任何实况证据才按 r624 归 BGM。
                  const knownBgmDistinct: boolean = musicUrl.startsWith('http') &&
                    !ShareParser.sameDouyinMediaUrl(cleanSrc, musicUrl);
                  const liveDur: boolean = (data.videoDurSec > 0 && data.videoDurSec <= 8) ||
                    (data.routerVideoDurMs > 0 && data.routerVideoDurMs <= 10000);
                  const singleImageStream: boolean =
                    (data.imagesAll.length === 1 || data.images.length === 1 ||
                      data.routerImages.length === 1) &&
                    !(data.videoDurSec > 8) && !(data.routerVideoDurMs > 10000);
                  if (!isLiveDup && (knownBgmDistinct || data.liveHint || liveDur || singleImageStream)) {
                    mixedVideoUrl = cleanSrc;
                    logInfo(`ShareParse live-photo stream classified video ` +
                      `hint=${data.liveHint ? 1 : 0} vdur=${data.videoDurSec} ` +
                      `rvdur=${data.routerVideoDurMs} bgmDistinct=${knownBgmDistinct ? 1 : 0}`);
                  } else if (!isLiveDup && !musicUrl.startsWith('http')) {
                    musicUrl = cleanSrc;
                  }
                } else {
                  mixedVideoUrl = cleanSrc;
                }
                break;
              }
            }
          }
        }
        // r623：额外等待仅限 slides/note 未拿全——video 元素已挂载（hv=1）
        // 但真视频直链还没到时，图集结算多等一轮短轮询（至多一轮）；普通
        // 视频快速结算与已拿全的图集都不加等待。
        let holdGallery: boolean = false;
        if (noteLike && !pureNote && data.hasVideo && mixedVideoUrl.length === 0 &&
          !this.webGalleryPendingWaited) {
          this.webGalleryPendingWaited = true;
          holdGallery = true;
          logInfo('ShareParseWeb gallery hold one poll: video element pending url');
        }
        const vResult: ShareParseResult | null = noteLike ? null :
          ShareParser.douyinVideoResultFromWeb(data);
        if (vResult !== null) {
          this.logRenderHit('video', data.video);
          logWarn(`抖音页面解析成功: ${vResult.title}`);
          this.settleDouyinWeb(vResult, null, 'success-video');
          return;
        }
        // r314 旁路：video 没给直链（空或 blob）但性能条目里探到疑似视频文件，
        // 直接把探针地址当视频地址收下（组装仍走 douyinVideoResultFromWeb 同一条路）
        if (!noteLike && data.perf.startsWith('http') && !ShareParser.isDouyinAudioUrl(data.perf)) {
          logInfo(`ShareParseWeb perf accepted url=${spTrunc(data.perf, 120)}`);
          const perfData: DouyinWebData = new DouyinWebData();
          perfData.video = data.perf;
          perfData.hasVideo = data.hasVideo;
          perfData.title = data.title;
          perfData.desc = data.desc;
          perfData.images = data.images;
          const pResult: ShareParseResult | null = ShareParser.douyinVideoResultFromWeb(perfData);
          if (pResult !== null) {
            this.logRenderHit('data', data.perf);
            logWarn(`抖音页面解析成功(性能条目): ${pResult.title}`);
            this.settleDouyinWeb(pResult, null, 'success-video');
            return;
          }
        }
        // r621：桌面页路由数据图集——_ROUTER_DATA/RENDER_DATA 里是作品本体
        // 全量图（无水印优先、实况平行），拿到即收尾，不等 DOM 稳定判定；
        // 图已是干净版，标记 cleanapi 已跑跳过换图（省一枪超时等待），实况
        // 先展开成独立行。视频页不走这里（封面图不冒充图文）。
        if (data.routerImages.length > 0 && this.webPageType !== 'video' && !holdGallery) {
          let rResult: ShareParseResult | null = ShareParser.douyinNoteResultFromDetail(
            data.desc.length > 0 ? data.desc : data.title, data.routerImages, data.routerLive);
          // r643：路由图全无静图地址、只有实况动图流时按视频交付，不单图收口/不丢弃
          if (rResult === null) {
            for (const lvUrl of data.routerLive) {
              if (lvUrl.startsWith('http')) {
                const lvData: DouyinWebData = new DouyinWebData();
                lvData.video = lvUrl;
                lvData.title = data.title;
                lvData.desc = data.desc;
                rResult = ShareParser.douyinVideoResultFromWeb(lvData);
                if (rResult !== null) {
                  logInfo('ShareParse live-photo router video-only delivered');
                }
                break;
              }
            }
          }
          if (rResult !== null) {
            spAppendDouyinMixed(rResult, mixedVideoUrl, musicUrl, data.routerMusicTitle);
            // r775：路由路径此前绕过 finalize（101 重复视频漏删真因之一），统一走定稿
            rResult.candidates = spFinalizeDouyinCandidates(rResult.candidates);
            // r955：分享页路由数据会把实况节点全剥掉（18 图 0 实况、只剩
            // 假主视频，服务器 r954 实证），旧版路由命中就标记 cleanapi 已跑
            // 跳过详情补全，本地实况必然少。改：只有每张图都已有实况视频
            // 才跳过（完整性已自证）；其余一律走 cleanapi detail 补全
            // （纯静态图集多等一枪详情，换实况完整，与 DOM 路径同口径）。
            let imgN: number = 0;
            let liveN: number = 0;
            for (const c of rResult.candidates) {
              if (c.kind === 'image') { imgN++; if (c.isLive) { liveN++; } }
            }
            const allLive: boolean = imgN > 0 && liveN === imgN;
            this.webCleanApiDone = allLive;
            if (!allLive) {
              logInfo(`[r955] douyin router images=${imgN} live=${liveN} cleanapi补实况`);
            }
            logWarn(`抖音页面解析成功(桌面路由图文): ${rResult.title}，共 ${rResult.candidates.length} 个资源`);
            this.settleDouyinWeb(rResult, null, spDouyinSettleReason(rResult));
            return;
          }
        }
        // r496：页面自渲染错误文本收尾——视频 / 探针两路都没命中、可见
        // 文本带错误标记时按页错收尾，不再干等超时后只报通用文案。把可
        // 见文本前 200 字落日志，报错带页面原话（截 80 字）。
        // r541：守卫口径修正——r496 要求 data.images 一张没有，但真机墙
        // 页上恒有一张已加载的大图（非抖音 CDN、组装不出结果），守卫每
        // 轮被它挡下、streak 永不触发，白等满 25 秒。改判「无可交付媒
        // 体」：无 video 元素 / video 直链 / perf 进展、imgsAll 为空，
        // 且 data.images 经 douyinImageResultFromWeb 组装不出结果；再加
        // 「内容冻结」——本轮 htmlLen 与上一轮相同（墙页定型后不再变
        // 化）。错误标记 + 冻结 + 无媒体连续两轮才收尾，慢渲染的正常
        // 页面正文在长、媒体在进，三条件不齐备，不误伤。
        const errMarker: string = spDouyinErrorMarker(data.pageText);
        const errFrozen: boolean = data.htmlLen > 0 && data.htmlLen === this.webPrevHtmlLen;
        // r637：墙页专有的成句文案（"请尝试在抖音内观看"等）——出现即可定性，不必等
        // htmlLen 冻结那几轮；墙页是抖音随机风控，早一拍重载就能早一拍拿到正常页。
        const wallDecisive: boolean = data.pageText.indexOf('请尝试在抖音内观看') >= 0 ||
          data.pageText.indexOf('抱歉出错了') >= 0;
        const wallCond: boolean = errMarker.length > 0 && !effHasVideo &&
          !(data.video.startsWith('http') && !noteLike &&
            !ShareParser.isDouyinAudioUrl(data.video)) &&
          !data.perf.startsWith('http') &&
          data.imagesAll.length === 0 && (errFrozen || wallDecisive) &&
          ShareParser.douyinImageResultFromWeb(data) === null;
        if (wallCond) {
          this.webErrorStreak++;
          // r637：首次判到墙页不急着报失败——自动重载一次（随机风控真机实证同一
          // 链接手动重试第二次就成功），把「用户手动重试」内化成 App 自己做。
          // 重置墙页/渲染判定状态后重新加载（带 cache-buster 绕缓存），继续轮询；
          // 总时限仍受原 25 秒 deadline 约束，不会因重载无限拖延。
          if (!this.webWallRetried) {
            this.webWallRetried = true;
            this.webRetryCount++;
            logInfo(`ShareParse stage=wechat_mobile event=wall retry=${this.webRetryCount} waitMs=1000 ` +
              `pageText=${spTrunc(spOneLine(data.pageText), 120)}`);
            this.webPageType = spDouyinPageType(this.webLastPageEndUrl).length > 0 ?
              spDouyinPageType(this.webLastPageEndUrl) : 'unknown';
            this.webPageTypeLogged = this.webPageType !== 'unknown';
            const bustUrl: string = this.webTargetUrl +
              (this.webTargetUrl.indexOf('?') >= 0 ? '&' : '?') + '_wr=' + Date.now();
            // r621：风控墙先等 1000ms（800-1200 区间）再真重载——等待期先置
            // await+递增代次挡住轮询/旧回包，到点经 beginDouyinNav 换页并
            // 等新 onPageEnd 再检测，auto-reload 不再被抢跑误杀。
            this.webNavGen++;
            this.webAwaitPageEnd = true;
            this.webNavIssuedAt = Date.now();
            this.resetDouyinPhase();
            if (this.webNavTimer >= 0) {
              clearTimeout(this.webNavTimer);
            }
            this.webNavTimer = setTimeout(() => {
              this.webNavTimer = -1;
              if (!this.webSettled) {
                this.beginDouyinNav(bustUrl, false);
              }
            }, 1000);
            return;
          }
          // r621：重载后仍是墙页——先切桌面 UA 详情页（douyin.com/note|video/
          // <id>，路由数据/DOM 提取），桌面页也失败才 page-error 收尾走
          // cleanapi 兜底，不再直接把希望压在 cleanapi 一枪上。
          if (!this.webDesktopTried) {
            const workId: string = this.cleanApiWorkId();
            // r623：slides 桌面兜底走 note 详情页，pageType 保持 slides 不降级
            let kind: string = this.webPageType === 'slides' ? 'note' : this.webPageType;
            if (kind !== 'note' && kind !== 'video') {
              kind = this.webTargetUrl.indexOf('/video/') >= 0 ||
                this.webLastPageEndUrl.indexOf('/video/') >= 0 ? 'video' : 'note';
            }
            if (workId.length > 0) {
              this.webDesktopTried = true;
              this.webExpectVideo = kind === 'video' && this.webPageType !== 'slides';
              if (this.webPageType !== 'slides') {
                this.webPageType = kind;
              }
              this.webRetryCount++;
              logInfo(`ShareParse stage=pc_web retry=${this.webRetryCount} kind=${kind} id=${workId}`);
              this.beginDouyinNav(`https://www.douyin.com/${kind}/${workId}`, true);
              return;
            }
          }
          // 重载+桌面页都给过机会仍判墙页，一次命中就定性收尾（cleanapi 兜底）。
          if (this.webErrorStreak >= 1) {
            logInfo(`ShareParse douyin pageText=${spTrunc(spOneLine(data.pageText), 200)}`);
            this.logRenderHit('error', '');
            this.settleDouyinWeb(null,
              new Error(`抖音解析失败：${spTrunc(spOneLine(data.pageText), 80)}`), 'page-error');
            return;
          }
        } else {
          this.webErrorStreak = 0;
        }
        // r317：视频页内容已加载（文档够大或标题已出）却连续两轮没 video 元素——
        // 微信页的播放器要点封面才建 <video>，模拟点一次唤醒它（每次提取至多一次），
        // 点完继续轮询，等它建元素或发出媒体请求被 perf 探针捞到。
        if (this.webPageType === 'video' && !this.webTapIssued) {
          if (!data.hasVideo && (data.htmlLen > 10000 || data.title.length > 0)) {
            this.webNoVideoStreak++;
            if (this.webNoVideoStreak >= 2) {
              this.webTapIssued = true;
              logInfo('ShareParseWeb tap simulated');
              try {
                this.webController.runJavaScript(DOUYIN_TAP_SCRIPT).catch(() => {
                  // 点不到也没关系，继续轮询等超时口径
                });
              } catch (e) {
                // 控制器异常时忽略，后续轮询照常
              }
            }
          } else {
            this.webNoVideoStreak = 0;
          }
        }
        // r319 安全阀：15 秒还没等到「图集 + 页面双稳」，但手里已有见过的最大
        // 图集——用最佳快照收尾，不再干等到 25 秒超时（真一张都没有的仍走超时
        // 失败）。只走图文路（note / unknown、无 video 元素），视频路不经这里。
        if (!effHasVideo && this.webPageType !== 'video' &&
          Date.now() - this.webPhaseStartAt >= 15000 && this.webBestImgsAll.length > 0) {
          const bestData: DouyinWebData = new DouyinWebData();
          bestData.title = data.title;
          bestData.desc = data.desc;
          bestData.images = this.webBestImgsAll;
          const bResult: ShareParseResult | null = ShareParser.douyinImageResultFromWeb(bestData);
          if (bResult !== null) {
            this.webSettleBest = true;
            logWarn(`抖音页面解析成功(图文): ${bResult.title}，共 ${bResult.candidates.length} 张`);
            this.logWinners(bResult.candidates);
            this.logDomFp(this.webBestFps, this.webBestImgsAll.length);
            logInfo(`ShareParseWeb struct drop n=${this.webStructDropMax} kept=${bResult.candidates.length}`);
            logInfo(`ShareParseWeb scriptids n=${this.webBestScriptIds} drop=${this.webBestScriptDrop}`);
            this.webSettleLoadedNote = ` loaded=${spLoadedCount(this.webBestFps)}/${this.webBestImgsAll.length}`;
            spAttachRouterLive(bResult, data);
            spAppendDouyinMixed(bResult, mixedVideoUrl, musicUrl, data.routerMusicTitle);
            this.settleDouyinWeb(bResult, null, spDouyinSettleReason(bResult));
            return;
          }
        }
        // video 只有 blob 地址、或页面有 video 元素还没给地址：都继续等，超时再统一失败。
        // r317：图文收尾只许 note / unknown 页走——视频页的大图只是封面，收下就是误判，
        // 视频页宁可等到 25 秒超时失败，也不许在这里 settle 成图文。
        // r636：图文收尾门槛 3s→2.4s 提速。真机实证（19:32 图文帖）：poll#6
        // 约 2.5s 时图集与页面已双稳（ia=1、htmlLen 与上一轮相同、图已 loaded），
        // 却因没到 3s 被这道门槛拦下；poll#7 一个 18 字节的评论/时间戳异步抖动
        // 让 htmlLen 变化，稳定性被清零，白等到 poll#8 约 3.5s 才收尾。降到 2.4s
        // 让已稳定的 poll#6 直接收尾，省约 1s。保留 2.4s 下限 + 双稳判定不变，
        // 仍挡得住 r331 那种「首图平台期、后面才补齐全图」的误收。
        if (!effHasVideo && Date.now() - this.webPhaseStartAt >= 2400 && this.webPageType !== 'video') {
          if (data.imagesAll.length > 0) {
            // r318：DOM 里有全量图集时以它为准——懒加载可能还在往 DOM 里补图，
            // 须连续两轮逐项不变（稳定）才用 imgsAll 收尾；还没稳定本轮不收尾，
            // 也不回退老规则（老规则只认已真加载的大图，会先把首图误收走）。
            // r621：放宽首次结算——图集+页面双稳须连续两轮成立（共三轮
            // 逐项不变）才收尾，防懒加载半成品 DOM 在平台期被误收。
            this.webStableStreak = imgsAllStable ? this.webStableStreak + 1 : 0;
            if (imgsAllStable && this.webStableStreak >= 2 && !holdGallery) {
              const allData: DouyinWebData = new DouyinWebData();
              allData.title = data.title;
              allData.desc = data.desc;
              allData.images = data.imagesAll;
              const aResult: ShareParseResult | null = ShareParser.douyinImageResultFromWeb(allData);
              if (aResult !== null) {
                logWarn(`抖音页面解析成功(图文): ${aResult.title}，共 ${aResult.candidates.length} 张`);
                this.logWinners(aResult.candidates);
                this.logDomFp(fpsNow, data.imagesAll.length);
                logInfo(`ShareParseWeb struct drop n=${this.webStructDropMax} kept=${aResult.candidates.length}`);
                logInfo(`ShareParseWeb scriptids n=${this.webScriptIdsLast} drop=${this.webScriptDropMax}`);
                this.webSettleLoadedNote = ` loaded=${loadedNow}/${data.imagesAll.length}`;
                spAttachRouterLive(aResult, data);
                spAppendDouyinMixed(aResult, mixedVideoUrl, musicUrl, data.routerMusicTitle);
                this.settleDouyinWeb(aResult, null, spDouyinSettleReason(aResult));
              }
            }
          } else {
            const iResult: ShareParseResult | null = holdGallery ? null :
              ShareParser.douyinImageResultFromWeb(data);
            if (iResult !== null) {
              spAttachRouterLive(iResult, data);
            spAppendDouyinMixed(iResult, mixedVideoUrl, musicUrl, data.routerMusicTitle);
              logWarn(`抖音页面解析成功(图文): ${iResult.title}，共 ${iResult.candidates.length} 个资源`);
              this.settleDouyinWeb(iResult, null, spDouyinSettleReason(iResult));
            }
          }
        }
        // r318：记住本轮全量图集，下一轮比稳定性用（收尾已发生时不会再有下一轮）
        // r319：连本轮 htmlLen 一起记，下一轮双稳判定用
        this.webPrevImgsAll = data.imagesAll.slice();
        this.webPrevHtmlLen = data.htmlLen;
        // r623：slides/note 只有真视频、图集始终没提取到——等满 6 秒确认
        // 图片确实不在后单独交付视频（+音乐），不干等 25 秒超时丢视频。
        if (!this.webSettled && noteLike && mixedVideoUrl.length > 0 &&
          data.routerImages.length === 0 && data.imagesAll.length === 0 &&
          Date.now() - this.webPhaseStartAt >= 6000 &&
          ShareParser.douyinImageResultFromWeb(data) === null) {
          const onlyResult: ShareParseResult = new ShareParseResult();
          onlyResult.platform = '抖音';
          onlyResult.referer = 'https://www.douyin.com/';
          onlyResult.title = data.title.length > 0 ? data.title :
            (data.desc.length > 0 ? data.desc : '抖音作品');
          spAppendDouyinMixed(onlyResult, mixedVideoUrl, musicUrl, data.routerMusicTitle);
          logWarn(`抖音页面解析成功(图集类仅视频): ${onlyResult.title}`);
          this.settleDouyinWeb(onlyResult, null, spDouyinSettleReason(onlyResult));
          return;
        }
        // r496：视频轨渲染等待上限 12 秒——走到这里说明本轮已把旧提取路径
        // （video 元素 / 性能探针 / 图文门）完整跑过一遍仍无果，这轮就是超时
        // 后的兜底一试，再失败。只管视频轨（目标地址带 /video/、已认出
        // video 页、或已有 video 元素）；图文轨继续走 15 秒阀门与 25 秒
        // 总截止，不受这条影响。页面文本带错误标记时报错带原话，否则旧文案。
        if (!this.webSettled && Date.now() - this.webPhaseStartAt >= 12000 &&
          (this.webExpectVideo || this.webPageType === 'video' || effHasVideo)) {
          this.logRenderHit('timeout', '');
          let failMsg: string = DOUYIN_WEB_FAIL_MESSAGE;
          if (spDouyinErrorMarker(this.webPageTextLast).length > 0) {
            failMsg = `抖音解析失败：${spTrunc(spOneLine(this.webPageTextLast), 80)}`;
          }
          this.settleDouyinWeb(null, new Error(failMsg), 'timeout');
          return;
        }
      }).catch(() => {
        // 页面还没跑起来时读不到，下一轮再试
      });
    } catch (e) {
      // 控制器没挂上时调用会抛，等下一轮
    }
  }

  build() {
    Column() {
      // r313 隐藏提取 Web：铺满弹窗内容区（真尺寸，渲染器能初始化）、透明、不拦截触摸，
      // 用户看不见它。r315：常驻挂载（不再按 webActive 条件进出组件树），声明式只给
      // about:blank；onControllerAttached 只登记就绪 + 设 UA，绝不在此发导航——目标
      // 导航由 extractDouyinViaWeb 在控制器就绪后按需 loadUrl（NavWebFetcher 时序）。
      // r342：改 position 绝对定位 + 固定 360×720vp——百分比宽高会把内容定尺的
      // 弹窗撑到近全屏（用户：「弹出页面太大了」）；脱离 Stack 尺寸测量后弹窗按
      // 下方表单 Column 定尺，Web 仍保留接近全屏的视口，页面渲染/懒加载与
      // 提取门控的预期不变（百分比会塌到弹窗小尺寸，故不能用百分比）。
      // r471：r342 的「脱离测量」对 Stack 不成立（SDK position 文档：只有
      // Row/Column/Flex 的 position 子组件不占空间，Stack 按最大子节点定
      // 尺），根容器改 Column 后本 Web 在父容器里不参与定尺（见结构体头注）；
      // Web 本体与全部事件处理逐字不变。
      Web({ src: 'about:blank', controller: this.webController })
        .position({ x: 0, y: 0 })
        .width(360)
        .height(720)
        .opacity(0)
        .focusable(false)
        .hitTestBehavior(HitTestMode.None)
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .databaseAccess(true)
        .fileAccess(false)
        .mediaPlayGestureAccess(false)
        .onControllerAttached(() => {
          this.webAttached = true;
          try {
            this.webController.setCustomUserAgent(DOUYIN_WEB_UA);
          } catch (e) {
            logWarn(`抖音解析 Web 设置 UA 失败: ${(e as Error).message}`);
          }
          // 提取若先于挂载登记了目标，这里补发（正常路径下提取在挂载之后，不走这支）
          this.tryStartDouyinLoad();
          // r498：小红书提取同理补发
          this.tryStartXhsLoad();
          // r506：推特提取同理补发
          this.tryStartTwLoad();
          // r605：YouTube 提取同理补发
          this.tryStartYtLoad();
        })
        .onOverrideUrlLoading((request: WebResourceRequest) => {
          // r318：图文页会自己跳起 App（r317 真机 pageEnd 落到 snssdk1128://aweme/
          // detail/...，click_wap_note_auto_open），主文档被带走后页面变回
          // about:blank、提取必超时。非 http(s) 导航一律拦下（返回 true 即中止
          // 本次加载，页面留在原地）；about: 是组件自身的初始空白页，放行。
          // 每次提取只落一行拦截日志。
          let url: string = '';
          try {
            url = request.getRequestUrl();
          } catch (e) {
            return false;
          }
          if (url.startsWith('http://') || url.startsWith('https://') || url.startsWith('about:')) {
            return false;
          }
          if (!this.webNavBlockedLogged) {
            this.webNavBlockedLogged = true;
            const colon: number = url.indexOf(':');
            logInfo(`ShareParseWeb nav blocked scheme=${colon > 0 ? url.substring(0, colon) : '-'}`);
          }
          return true;
        })
        .onPageEnd((event: OnPageEndEvent) => {
          logInfo(`ShareParseWeb pageEnd url=${event.url}`);
          // r338：记住最后一次 http 落点地址，收尾时抠作品 id 给 cleanapi 用
          if (event.url.startsWith('http')) {
            this.webLastPageEndUrl = event.url;
          }
          // r317：按落点地址认页面类型（跟跳终点才是 /share/video|note/ 的真地址）；
          // 只认 http 地址，about:blank 不算。类型随后续 pageEnd 更新，日志只记第一次。
          // r621：换页等待的新页面到达——落点带作品路径（分享页/桌面详情页）
          // 才解除等待并以此刻为阶段起点；中间重定向页不解除，免得旧判定抢跑。
          if (this.webAwaitPageEnd && event.url.startsWith('http') &&
            spDouyinPageType(event.url).length > 0) {
            this.webAwaitPageEnd = false;
            this.webPhaseStartAt = Date.now();
            logInfo(`ShareParseWeb pageEnd await cleared gen=${this.webNavGen}`);
          }
          if (event.url.startsWith('http')) {
            this.noteDouyinPageType(event.url);
          }
          this.pollDouyinWeb();
          // r498：小红书提取进行中时顺带触发一轮小红书轮询（未在提取时
          // pollXhsWeb 内部按 xhsSettled 直接返回，不扰抖音轨）
          this.pollXhsWeb();
          // r506：推特提取进行中时顺带触发一轮推特轮询（未在提取时
          // pollTwWeb 内部按 twSettled 直接返回，不扰另两轨）
          this.pollTwWeb();
          // r605：YouTube 提取进行中时顺带触发一轮轮询（未在提取时
          // pollYtWeb 内部按 ytSettled 直接返回，不扰其余轨）
          this.pollYtWeb();
        })
        .onErrorReceive((event: OnErrorReceiveEvent) => {
          try {
            if (event.request.isMainFrame()) {
              const errCode: number = event.error.getErrorCode();
              const errInfo: string = event.error.getErrorInfo();
              // r506：推特提取进行中时，主文档错误归推特轨收尾（三轨不会
              // 同时在跑，先判推特不影响另两轨）——未知 scheme 忽略、继续
              // r605：YouTube 提取进行中时，主文档错误归 YouTube 轨收尾
              if (!this.ytSettled) {
                logInfo(`ShareParseWeb yt webError code=${errCode} info=${errInfo}`);
                this.settleYtWeb(null, new Error(YT_WEB_FAIL_MESSAGE), 'web-error');
                return;
              }
              // 轮询，其余主文档错误按推特失败收尾后返回，不落下面两轨
              if (!this.twSettled) {
                if (errCode === WebNetErrorList.ERR_UNKNOWN_URL_SCHEME) {
                  if (!this.twSchemeJumpLogged) {
                    this.twSchemeJumpLogged = true;
                    logInfo(`ShareParseWeb tw scheme jump ignored code=${errCode}`);
                  }
                  return;
                }
                logInfo(`ShareParseWeb tw webError code=${errCode} info=${errInfo}`);
                logWarn(`推特解析 Web 主文档加载出错: ${errInfo}`);
                this.settleTwWeb(null, new Error(TW_WEB_FAIL_MESSAGE), 'web-error');
                return;
              }
              // r498：小红书提取进行中时，主文档错误归小红书轨收尾——未知
              // scheme 是页面试图跳起 App（与抖音同口径忽略、继续轮询），
              // 其余主文档错误按小红书失败收尾后返回，不落抖音轨
              if (!this.xhsSettled) {
                if (errCode === WebNetErrorList.ERR_UNKNOWN_URL_SCHEME) {
                  if (!this.xhsSchemeJumpLogged) {
                    this.xhsSchemeJumpLogged = true;
                    logInfo(`ShareParseWeb xhs scheme jump ignored code=${errCode}`);
                  }
                  return;
                }
                logInfo(`ShareParseWeb xhs webError code=${errCode} info=${errInfo}`);
                logWarn(`小红书解析 Web 主文档加载出错: ${errInfo}`);
                this.settleXhsWeb(null, new Error(XHS_WEB_FAIL_MESSAGE), 'web-error');
                return;
              }
              // r316：页面跳起抖音 App 的未知 scheme（snssdk1128:// 等）不是加载失败——
              // 分享页本身可能已加载完（r315 真机 pageEnd 在该错误后到达），忽略并继续
              // 轮询，只记第一次；其余主文档错误仍按原路收尾。
              if (errCode === WebNetErrorList.ERR_UNKNOWN_URL_SCHEME) {
                if (!this.webSchemeJumpLogged) {
                  this.webSchemeJumpLogged = true;
                  logInfo(`ShareParseWeb scheme jump ignored code=${errCode}`);
                }
                return;
              }
              logInfo(`ShareParseWeb webError code=${errCode} info=${errInfo}`);
              logWarn(`抖音解析 Web 主文档加载出错: ${errInfo}`);
              this.settleDouyinWeb(null, new Error(DOUYIN_WEB_FAIL_MESSAGE), 'web-error');
            }
          } catch (e) {
            // 读不到错误详情就等超时收尾
          }
        })
      if (!this.hostOnly) {
      Column({ space: 8 }) {
        // r439：紧凑居中弹窗形态——标题在顶、输入框紧随其后、动作钮行内
        // 收尾（撤 r435–r437 的整页式 Blank 锚定/居中，见结构体头注）。
        if (!this.embedded) {
          Text('解析分享链接').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
          TextInput({ placeholder: '粘贴分享链接或整段分享文案', text: this.localText, controller: this.parseInputController }).backgroundColor(Theme.inputBg())
          .id('shareParseInput')
          // 打开自动获焦弹输入法；autoParse 入口马上自动解析并收键盘，不先弹免闪
          .defaultFocus(!this.autoParse)
          .enableKeyboardOnFocus(true)
          .height(40)
          .backgroundColor(Theme.inputBg())
          .borderRadius(20)
          .padding({ left: 16, right: 16 })
          .placeholderColor('#8E8E93')
          .fontColor($r('sys.color.font_primary'))
          .onChange((v: string) => {
            this.localText = v;
          })
        }
        // r436：「解析」改回布局流内的普通钮（撤 r434 的材质栏，见结构
        // 体头注），走内容区玻璃配方（与结果弹窗行内钮同款）；点击逻辑
        // 与原栏内钮逐项一致（忙碌态文案/禁用、空输入 toast、onParse
        // 成功自关、失败复位忙碌态）。r439：钮回到输入框正下方的行内位
        // （撤 r435 起的 Blank 页底锚定）。
        // r771：开始解析后只显示取消按钮（无解析中/录制进度文案钮），
        // 点取消停解析并关窗；未解析时取消+解析双胶囊同款黑字白底
        if (this.parsing) {
          Button('取消')
            .focusable(false)
            .border({ width: 1, color: Theme.controlBorder() })
            /* r819 内容区假挂载删，统一玻璃回落 */
            .width('100%').height(48).borderRadius(24)
            .fontSize(15)
            .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
            .fontColor(Theme.text())
            .onClick(() => {
              this.submitParse();
              this.onCancelRequest();
            })
        } else {
          Row({ space: 12 }) {
            Button('取消')
              .focusable(false)
              .border({ width: 1, color: Theme.controlBorder() })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .layoutWeight(1).height(48).borderRadius(24)
              .fontSize(15)
              .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
              .fontColor(Theme.text())
              .onClick(() => {
                this.onCancelRequest();
              })
            Button('解析')
              .focusable(false)
              .border({ width: 1, color: Theme.controlBorder() })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .layoutWeight(1).height(48).borderRadius(24)
              .fontSize(15)
              .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
              .fontColor(Theme.text())
              .onClick(() => {
                this.submitParse();
              })
          }.width('100%')
        }
      }
      .padding(this.embedded ? 0 : 16)
      .width('100%')
      }
    }
    .width('100%')
    // r439：撤根 height('100%') 与 r435 不透明卡面底——弹窗回到按表单
    // Column 定尺的紧凑居中形态（r342 的 Web 绝对定位正为此定尺方式）。
    // r471：根容器由 Stack 改为 Column（本行是根 Column 的 width）——Web
    // 在 Column 里不参与定尺，弹窗高度即表单高度；呈现贴底在调用方。
  }
}


/** 独立形态解析弹窗（剪贴板/浏览器入口）：面板外套 CustomDialog；
 * 新建下载入口走嵌入形态（同弹窗内切换，键盘手动控制）不用本包装 */
@CustomDialog
export struct ShareParseDialog {
  controller?: CustomDialogController;
  initialText: string = '';
  autoParse: boolean = false;
  onParse: (text: string) => Promise<boolean> = async (text: string): Promise<boolean> => false;
  registerWebExtractor: (fn: (url: string, quality?: number, estSize?: number,
    traceId?: string) => Promise<ShareParseResult>) => void = () => {};
  registerXhsWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => void = () => {};
  registerTwWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => void = () => {};
  registerYtWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => void = () => {};
  /** r772：点取消通知宿主作废解析代次 */
  onCancelParse: () => void = () => {};
  onDismiss: () => void = () => {};

  build() {
    ShareParsePanel({
      initialText: this.initialText,
      autoParse: this.autoParse,
      onParse: this.onParse,
      registerWebExtractor: this.registerWebExtractor,
      registerXhsWebExtractor: this.registerXhsWebExtractor,
      registerTwWebExtractor: this.registerTwWebExtractor,
      registerYtWebExtractor: this.registerYtWebExtractor,
      onCancelRequest: () => {
        this.onCancelParse();
        this.controller?.close();
      },
      onRequestClose: () => {
        this.controller?.close();
      },
      onDismiss: () => {
        this.onDismiss();
      }
    })
  }
}

/**
 * r312：分享解析结果弹窗。标题是作品名（单行省略号），每行一个媒体候选 + 下载钮；
 * 多个候选时顶部有「全部下载」。无关闭钮（点外侧/侧滑关）。
 * r317：点「下载」成功、或「全部下载」至少一项成功后，弹窗自动关闭（用户问为什么
 * 点完下载窗口还在）；「已添加」行状态保留，只是在关闭前不再有机会被看到。
 * r322：r317 的关窗仍要等回调里的建任务（addTask：取目录 + 探测 + 落库）逐个完成，
 * 真机上表现为弹窗等下载都跑完才关、「全部下载」建完一条才建下一条。回调改为同步
 * 派发：点击时只把建任务发起（后台跑），派发成功立刻关窗；建任务成败的 toast 仍由
 * 调用方在后台按原样弹。弹窗据派发结果标行，关闭时机不再被任何下载拖住。
 * r434：行内钮（候选「下载」/「全部下载」/字幕「下载」）改内容区玻璃配方
 * （Theme.glass() + BlurStyle.Thin），撤掉原来的平灰填充 rgba(128,128,128,0.18)
 * ——行内钮不在任何材质栏里，按用户定版走玻璃配方对齐观感，尺寸/行为不变。
 * r512：推特分组呈现——结果带组标记（twGroup / twTop）时默认只列每个视频组
 * 的最高档 + 全部图片，最高档行带「更多画质」展开同组其余档位逐行下载；
 * 「全部下载」只下默认集合（HomeTab 侧选档）。其余平台呈现逐字不变。
 */
@Component
export struct ShareResultPanel {
  /** 派发成功请求关闭（独立弹窗=关窗，嵌入新建下载=关宿主弹窗） */
  onRequestClose: () => void = () => {};
  /** 嵌入新建下载弹窗时去掉自身内边距（宿主已留边距） */
  embedded: boolean = false;
  /** r781：加号流程候选保留取消钮；浏览器抓取入口非加号不显示 */
  showCancel: boolean = false;
  result: ShareParseResult = new ShareParseResult();
  /** 同步派发单个候选的下载（建任务在后台完成）；返回 true 表示已派发 */
  onDownloadOne: (index: number) => boolean = (index: number): boolean => false;
  /** 同步派发全部候选；返回与 candidates 等长的逐项派发结果 */
  onDownloadAll: () => boolean[] = (): boolean[] => [];
  /** r751：多选派发（勾选下标）；未提供时回退逐项派发 */
  onDownloadSelected: (indices: number[]) => boolean[] =
    (indices: number[]): boolean[] => [];
  /** r751：默认勾选下标（空 = 按平台默认集合：推特最高档+图片，其余全选） */
  defaultSelectedIndices: number[] = [];
  onDismiss: () => void = () => {};
  @State added: boolean[] = [];
  /** r751：勾选集（候选原始下标） */
  @State selected: number[] = [];
  /** 593残余(5681)：推特分组缓存（一次遍历算组大小/隐藏数/默认行，不再逐行全表扫描） */
  private twCacheCount: number = -1;
  private twDefaultRows: Set<number> = new Set<number>();
  private twGroupSizes: Map<number, number> = new Map<number, number>();
  private twGroupHiddenSizes: Map<number, number> = new Map<number, number>();
  private twHasGroups: boolean = false;
  /** r512：推特分组呈现中已展开的视频组号（只记组号，组间互不串扰；弹窗每次新建，天然重置） */
  @State twExpanded: number[] = [];
  /** 候选大小（与 candidates 等长；解析已知/估算先填，缺的打开后直链探测补） */
  @State probedSizes: number[] = [];
  @State sizeProbeDone: boolean[] = [];
  private dialogAlive: boolean = false;
  /** r767：展开钮点击时间戳，行点击据此防冒泡误切换选中 */
  private twExpandTapAt: number = 0;

  aboutToAppear(): void {
    // r774：抖音/小红书候选不含背景音乐组（解析侧已不交付，此处兜底过滤）
    if (this.result.platform === '抖音' || this.result.platform === '小红书') {
      this.result.candidates = this.result.candidates.filter(
        (c: ShareCandidate) => !(c.kind === 'audio' && c.label === '背景音乐'));
    }
    // r775 用户定：全实况时静态组那个与视频1同声的重复视频直接删除——
    // 解析侧判重有路径绕过（路由 webCleanApiDone 跳过 finalize、DOM 时
    // live 标记未齐），面板入口强制兜底：有实况行且无非实况图片时，
    // 非实况 video 候选一律删（真混合有静态图时不删独立主视频）。
    // 删后静态组无图，staticIndices 为空整组不渲染，总数 2N。
    if (this.result.platform === '抖音') {
      let hasLive: boolean = false;
      let hasStaticImage: boolean = false;
      for (const c of this.result.candidates) {
        if (c.isLive || c.liveVideoUrl.length > 0) {
          hasLive = true;
        }
        if (c.kind === 'image' && !c.isLive && c.liveVideoUrl.length === 0) {
          hasStaticImage = true;
        }
      }
      if (hasLive && !hasStaticImage) {
        const before: number = this.result.candidates.length;
        this.result.candidates = this.result.candidates.filter(
          (c: ShareCandidate) => !(c.kind === 'video' && !c.isLive));
        if (this.result.candidates.length !== before) {
          logInfo(`ShareParse live-photo panel drop extra video ${before}->${this.result.candidates.length}`);
        }
      }
    }
    const flags: boolean[] = [];
    for (const c of this.result.candidates) {
      flags.push(false);
    }
    this.added = flags;
    this.ensureTwGroupCache();
    // r766：多选候选默认全不选（用户定，不再自动全选/默认集合）；单候选默认选它
    // r931 例外：直播四档是同一路流不同画质，默认只选最高档一档
    // （候选高到低排列，首个直播候选即最高档），不全选误导
    const firstLive: number = this.result.candidates.findIndex(
      (c: ShareCandidate) => c.liveStream);
    // r938 抓取入口预选生效；无预选时直播最高档/单候选默认
    const preset: number[] = this.defaultSelectedIndices.filter(
      (i: number) => i >= 0 && i < this.result.candidates.length);
    this.selected = preset.length > 0 ? preset :
      (firstLive >= 0 ? [firstLive] :
        (this.result.candidates.length === 1 ? [0] : []));
    this.dialogAlive = true;
    const sizes: number[] = [];
    const done: boolean[] = [];
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      const c: ShareCandidate = this.result.candidates[i];
      // r794：可直链探测的估算大小不先展示（推特码率×时长估算
      // 217.9MB、探到真实 69.9MB 跳变）；探明前标获取中、探不到
      // 标待确认。精确大小（clen/Content-Length）与不可探的录制
      // 预估/HLS 估算照常展示。
      const hideEstimate: boolean = c.sizeEstimated && this.candidateProbeable(i);
      sizes.push(hideEstimate ? 0 : (c.sizeBytes > 0 ? c.sizeBytes : 0));
      done.push(!this.candidateProbeable(i));
    }
    this.probedSizes = sizes;
    this.sizeProbeDone = done;
    this.probeCandidateSizes();
  }

  /** r794：该候选能否直链探测真实大小（与 probeCandidateSizes 入队口径一致） */
  private candidateProbeable(i: number): boolean {
    const c: ShareCandidate = this.result.candidates[i];
    // r931：直播流无总大小，不探（探了也只会标获取中/待确认误导）
    if (c.liveStream) {
      return false;
    }
    const pathOnly: string = c.url.split('#')[0].split('?')[0].toLowerCase();
    const nameOnly: string = c.fileName.toLowerCase();
    return c.url.startsWith('http') &&
      !pathOnly.endsWith('.m3u8') && !pathOnly.endsWith('.mpd') &&
      !nameOnly.endsWith('.m3u8') && !nameOnly.endsWith('.mpd');
  }

  /** 候选大小文案：精确/不可探估算标大小，可探估算探明前不露虚高值 */
  private candidateSizeText(i: number): string {
    const c: ShareCandidate = this.result.candidates[i];
    // r931：直播候选副行标录制语义，不显示大小获取中/待确认
    if (c.liveStream) {
      return '直播录制 · 暂停即停录保留';
    }
    const size: number = i < this.probedSizes.length ? this.probedSizes[i] : c.sizeBytes;
    if (size > 0) {
      return `${c.sizeEstimated && size === c.sizeBytes ? '约 ' : ''}${formatSize(size)}`;
    }
    const pathOnly: string = c.url.split('#')[0].split('?')[0].toLowerCase();
    if (pathOnly.endsWith('.m3u8') || pathOnly.endsWith('.mpd')) {
      return '大小待下载时确认';
    }
    if (i < this.sizeProbeDone.length && !this.sizeProbeDone[i]) {
      return '大小获取中…';
    }
    return '大小待下载时确认';
  }

  /** 打开后并发探测缺大小的直链候选（HEAD/Range，复用画质弹窗探测），
   * 每批 4 条、单条 8 秒竞速超时；清单（HLS/DASH）不探 */
  private async probeCandidateSizes(): Promise<void> {
    const pending: number[] = [];
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      const c: ShareCandidate = this.result.candidates[i];
      if ((c.sizeBytes <= 0 || c.sizeEstimated ||
        c.kind === 'video' || c.kind === 'audio') &&
        this.candidateProbeable(i)) {
        pending.push(i);
      }
    }
    for (let start: number = 0; start < pending.length; start += 4) {
      if (!this.dialogAlive) {
        return;
      }
      const batch: number[] = pending.slice(start, start + 4);
      await Promise.all(batch.map(async (i: number): Promise<void> => {
        const c: ShareCandidate = this.result.candidates[i];
        const probe: PageMediaCandidate = new PageMediaCandidate();
        probe.url = c.url;
        probe.referer = c.referer;
        probe.cookies = c.cookies;
        probe.headersJson = c.headers;
        let timerId: number = -1;
        const timeoutPromise: Promise<boolean> = new Promise<boolean>(
          (resolve: (value: boolean) => void) => {
            timerId = setTimeout(() => {
              resolve(false);
            }, 8000);
          });
        try {
          await Promise.race([
            PageMediaProbe.probeDirectCandidate(probe).then((): boolean => true),
            timeoutPromise]);
        } catch (e) {
          // 探不到走兜底文案
        } finally {
          if (timerId >= 0) {
            clearTimeout(timerId);
          }
        }
        if (!this.dialogAlive) {
          return;
        }
        if (probe.estimatedBytes > 0) {
          // r787：探到的是直链文件本身（YouTube 分离流=视频单轨），
          // 显示/写回须叠加分离音频轨大小才是成品总大小；写回候选
          // 使派发 knownSize 与弹窗同源（抖音/小红书/推特实测值不再
          // 只停在 probedSizes）。无音频成分时实测即精确、去「约」；
          // 有音频时保留原估算标记（音频成分可能为估算，不冒充精确）。
          const total: number = probe.estimatedBytes + Math.max(0, c.audioSizeBytes);
          c.sizeBytes = total;
          if (c.audioUrl.length === 0 && c.audioSizeBytes <= 0) {
            c.sizeEstimated = false;
          } else if (c.audioUrl.length > 0 && c.audioSizeBytes <= 0) {
            // 有分离音频但大小未知：成品大小仍是估算，不去「约」
            c.sizeEstimated = true;
          }
          const nextSizes: number[] = this.probedSizes.slice();
          nextSizes[i] = total;
          this.probedSizes = nextSizes;
        }
        const nextDone: boolean[] = this.sizeProbeDone.slice();
        nextDone[i] = true;
        this.sizeProbeDone = nextDone;
      }));
    }
  }

  /** 候选标签列：主行分辨率/档位优先不被按钮挤没，副行标大小；
   * r794：展开的低档位行与主行同字重同色，不灰显（用户反馈灰色
   * 像不可选）；secondary 参数保留调用口径、不再弱化 */
  @Builder
  private candidateLabel(i: number, secondary: boolean = false) {
    Column({ space: 2 }) {
      Text(this.result.candidates[i].label).fontSize(15).lineHeight(20)
        .fontWeight(FontWeight.Medium)
        .fontColor(Theme.text())
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
      Text(this.candidateSizeText(i)).fontSize(12).lineHeight(16).fontColor(Theme.muted())
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
    // 主行多一个展开钮时标签列保底宽度，分辨率不被挤成省略号
    .constraintSize({ minWidth: 92 })
  }

  /** 推特分组缓存：一次遍历算默认行/组大小/隐藏数（593残余 5681） */
  private ensureTwGroupCache(): void {
    if (this.twCacheCount === this.result.candidates.length) {
      return;
    }
    this.twCacheCount = this.result.candidates.length;
    this.twDefaultRows.clear();
    this.twGroupSizes.clear();
    this.twGroupHiddenSizes.clear();
    this.twHasGroups = false;
    if (this.result.platform !== '推特' && this.result.platform !== 'YouTube') {
      return;
    }
    const groupTop: Map<number, number> = new Map<number, number>();
    const groupFirst: Map<number, number> = new Map<number, number>();
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      const c: ShareCandidate = this.result.candidates[i];
      if (c.twGroup >= 0) {
        this.twHasGroups = true;
      }
      if (c.kind === 'video' && c.twGroup >= 0) {
        this.twGroupSizes.set(c.twGroup, (this.twGroupSizes.get(c.twGroup) ?? 0) + 1);
        if (!groupFirst.has(c.twGroup)) {
          groupFirst.set(c.twGroup, i);
        }
        if (c.twTop && !groupTop.has(c.twGroup)) {
          groupTop.set(c.twGroup, i);
        }
      }
    }
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      const c: ShareCandidate = this.result.candidates[i];
      let isDefault: boolean = true;
      if (c.kind === 'video' && c.twGroup >= 0) {
        const top: number = groupTop.get(c.twGroup) ?? (groupFirst.get(c.twGroup) ?? -1);
        isDefault = i === top;
      }
      if (isDefault) {
        this.twDefaultRows.add(i);
      } else {
        this.twGroupHiddenSizes.set(c.twGroup,
          (this.twGroupHiddenSizes.get(c.twGroup) ?? 0) + 1);
      }
    }
  }

  private getSelectedIndices(): number[] {
    return this.selected.slice().sort((a: number, b: number) => a - b);
  }

  private hasSelectedCandidate(): boolean {
    return this.selected.length > 0;
  }

  private isAllCandidatesSelected(): boolean {
    return this.result.candidates.length > 0 &&
      this.selected.length >= this.result.candidates.length;
  }

  private toggleCandidate(index: number): void {
    if (this.selected.includes(index)) {
      this.selected = this.selected.filter((i: number) => i !== index);
    } else if (this.result.candidates[index].liveStream) {
      // r931：直播档间互斥（同一路流选一档录），选新档自动退旧档
      const next: number[] = this.selected.filter(
        (i: number) => !this.result.candidates[i].liveStream);
      next.push(index);
      this.selected = next;
    } else {
      const next: number[] = this.selected.slice();
      next.push(index);
      this.selected = next;
    }
  }

  /** r931：候选是否全是直播档（全选语义改为只选最高档） */
  private allLiveStream(): boolean {
    return this.result.candidates.length > 0 &&
      this.result.candidates.every((c: ShareCandidate) => c.liveStream);
  }

  private toggleAllCandidates(): void {
    if (this.allLiveStream()) {
      // r931：直播四档全选只会重复录同一路流，「全选」=选最高档，
      // 已是最高档单选时再点退选（与全不选同效）
      this.selected = this.selected.length === 1 && this.selected[0] === 0 ?
        [] : [0];
      return;
    }
    if (this.isAllCandidatesSelected()) {
      this.selected = [];
      return;
    }
    const picked: number[] = [];
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      picked.push(i);
    }
    this.selected = picked;
  }

  /** r962：实况全选——只选实况图+视频（isLive 行），再点取消实况选择 */
  private liveCandidateIndices(): number[] {
    const out: number[] = [];
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      if (this.result.candidates[i].isLive) { out.push(i); }
    }
    return out;
  }

  private isAllLiveSelected(): boolean {
    const live: number[] = this.liveCandidateIndices();
    return live.length > 0 && live.every((i: number) => this.selected.includes(i));
  }

  private toggleLiveCandidates(): void {
    const live: number[] = this.liveCandidateIndices();
    if (this.isAllLiveSelected()) {
      this.selected = this.selected.filter((i: number) => !live.includes(i));
    } else {
      this.selected = live.slice();
    }
  }

  private downloadSelectedCandidates(): void {
    const indices: number[] = this.getSelectedIndices();
    if (indices.length === 0) {
      return;
    }
    const oks: boolean[] = this.onDownloadSelected(indices);
    if (oks.length > 0) {
      if (oks.some((ok: boolean) => ok)) {
        this.onRequestClose();
      } else {
        promptAction.showToast({ message: '添加失败，请重试' }); // r938 全失败不关弹窗
      }
      return;
    }
    // 调用方未接多选派发时逐项派发兜底
    let anyOk: boolean = false;
    for (const i of indices) {
      if (this.onDownloadOne(i)) {
        anyOk = true;
      }
    }
    if (anyOk) {
      this.onRequestClose();
    } else {
      promptAction.showToast({ message: '添加失败，请重试' });
    }
  }

  /** r773：候选缩略图源——自身封面优先，视频无封面时取相邻图片候选（实况配对/封面图） */
  private candidateThumbSrc(i: number): string {
    const c: ShareCandidate = this.result.candidates[i];
    if (c.kind === 'image') {
      return c.url;
    }
    if (c.thumbnailUrl.length > 0) {
      // r958：防盗链封面走解析服务器代理
      return ServerParseFallback.coverProxyUrl(c.thumbnailUrl);
    }
    if (c.recordWatchUrl.length > 0) {
      const m: RegExpMatchArray | null = c.recordWatchUrl.match(/[?&]v=([A-Za-z0-9_-]{6,})/);
      if (m !== null) {
        return `https://i.ytimg.com/vi/${m[1]}/hqdefault.jpg`;
      }
    }
    if (c.kind === 'video') {
      const prev: number = i - 1;
      const next: number = i + 1;
      if (prev >= 0 && this.result.candidates[prev].kind === 'image') {
        return this.result.candidates[prev].url;
      }
      if (next < this.result.candidates.length && this.result.candidates[next].kind === 'image') {
        return this.result.candidates[next].url;
      }
    }
    return '';
  }

  /** r773：统一 56x56 缩略图槽 r878 与文件页一致（视频封面/图片真图，探不到官方图标占位同尺寸），
   * 所有候选行标题左对齐同一竖线 */
  @Builder
  private candidateThumb(i: number) {
    Stack() {
      if (this.candidateThumbSrc(i).length > 0) {
        Image(this.candidateThumbSrc(i)).width(56).height(56).borderRadius(12)
          .objectFit(ImageFit.Cover)
      } else {
        Image(MediaHelper.fileTileIcon(this.result.candidates[i].fileName,
          this.result.candidates[i].kind, this.result.candidates[i].url))
          .width(56).height(56).objectFit(ImageFit.Cover)
      }
    }.width(56).height(56).borderRadius(12).clip(true).flexShrink(0)
    .backgroundColor('rgba(128,128,128,0.12)')
    .alignContent(Alignment.Center)
  }

  /** r773：尾部右端勾选圆（整行点击切换，读 this.selected 保刷新，未选空心圆） */
  @Builder
  private candidateCheck(i: number) {
    SymbolGlyph(this.selected.includes(i) ? $r('sys.symbol.checkmark_circle_fill') :
      $r('sys.symbol.circle'))
      .fontSize(24)
      .fontColor([this.selected.includes(i) ? '#007AFF' : Theme.muted()])
      .flexShrink(0)
  }

  /** r768：副行 已选x/y 左 + 全选/全不选胶囊右（图二同款，删全部下载文字链，
   * 全选+开始下载等价；录制多选派发只录首选档语义在调用方不变） */
  @Builder
  private candidateSubRow() {
    Row({ space: 12 }) {
      Text(`已选 ${this.selected.length} / ${this.result.candidates.length}`)
        .fontSize(13).fontColor(Theme.muted()).layoutWeight(1)
      if (this.liveCandidateIndices().length > 0) {
        Button(this.isAllLiveSelected() ? '取消实况' : '实况全选')
          .border({ width: 1, color: Theme.controlBorder() })
          .padding({ left: 16, right: 16 })
          .height(36).borderRadius(18).fontSize(14)
          .backgroundColor(Theme.glass()).backgroundEffect(Theme.glassEffect())
          .fontColor(Theme.text()).focusable(false)
          .onClick(() => { this.toggleLiveCandidates(); })
      }
      Button(this.isAllCandidatesSelected() ? '全不选' : '全选')
        .border({ width: 1, color: Theme.controlBorder() })
        /* r819 内容区假挂载删，统一玻璃回落 */.padding({ left: 16, right: 16 })
        .height(36).borderRadius(18).fontSize(14)
        .backgroundColor(Theme.glass()).backgroundEffect(Theme.glassEffect())
        .fontColor(Theme.text()).focusable(false)
        .onClick(() => { this.toggleAllCandidates(); })
    }.width('100%').padding({ right: 32 })
  }

  /** r767：底部取消+开始下载(N)胶囊 */
  @Builder
  private candidateBottomBar() {
    Row({ space: 12 }) {
      if (this.showCancel) {
        Button('取消')
          .border({ width: 1, color: Theme.controlBorder() })
          /* r819 内容区假挂载删，统一玻璃回落 */.layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
          .fontColor(Theme.text()).focusable(false)
          .onClick(() => {
            this.onRequestClose();
          })
      }
      Button('下载')
        .border({ width: 1, color: Theme.controlBorder() })
        /* r819 内容区假挂载删，统一玻璃回落 */.layoutWeight(1).height(48).borderRadius(24).fontSize(15)
        .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
        // r771：取消勾选也不变灰，与取消同款黑字白底；未选点按提示先勾选
        .fontColor(Theme.text()).focusable(false)
        .onClick(() => {
          if (this.selected.length === 0) {
            promptAction.showToast({ message: '请先勾选' });
            return;
          }
          this.downloadSelectedCandidates();
        })
    }.width('100%').margin({ top: 4 })
  }

  aboutToDisappear(): void {
    this.dialogAlive = false;
    this.onDismiss();
  }

  /** r961：候选行（按原始下标渲染，下载/已添加记账都走原始下标） */
  @Builder
  candidateRow(i: number) {
    Row({ space: 8 }) {
      this.candidateThumb(i)
      this.candidateLabel(i)
      this.candidateCheck(i)
    }.width('100%').height(60)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 12, right: 14, top: 6, bottom: 6 })
    .borderRadius(16)
    .backgroundColor(Theme.rowBg())
    .onClick(() => { this.toggleCandidate(i); })
  }

  /** r512：推特分组呈现是否生效——platform 为「推特」且候选带组标记（twGroup >= 0）时才走；
   * 其余平台候选恒无组标记，弹窗呈现与行为逐字不变 */
  private twGrouped(): boolean {
    this.ensureTwGroupCache();
    return this.twHasGroups;
  }

  /** r512：某组在候选里的视频成员数（大于 1 才有展开入口） */
  private twGroupSize(group: number): number {
    this.ensureTwGroupCache();
    return this.twGroupSizes.get(group) ?? 0;
  }

  private twGroupHiddenSize(group: number): number {
    this.ensureTwGroupCache();
    return this.twGroupHiddenSizes.get(group) ?? 0;
  }

  private twIsDefaultRow(i: number): boolean {
    this.ensureTwGroupCache();
    return this.twDefaultRows.has(i);
  }

  /** r512：当前呈现的扁平下标表——默认行全列，低档位行只在其组展开时出现
   * （组内变体在候选里相邻排列，展开行自然跟在组首行之后） */
  private twVisibleIndices(): number[] {
    const out: number[] = [];
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      if (this.twIsDefaultRow(i) || this.twExpanded.includes(this.result.candidates[i].twGroup)) {
        out.push(i);
      }
    }
    return out;
  }

  /** r512：展开 / 收起一个视频组 */
  private twToggleGroup(group: number): void {
    if (this.twExpanded.includes(group)) {
      this.twExpanded = this.twExpanded.filter((g: number) => g !== group);
    } else {
      const next: number[] = this.twExpanded.slice();
      next.push(group);
      this.twExpanded = next;
    }
  }

  /** r512：推特分组候选行——默认行与现有候选行同款（标签含档位与 ★、同款下载钮）；
   * 多档位组的最高档行多一个「更多画质 / 收起」钮（同玻璃配方、略小）展开同组
   * 低档位；低档位行左边缘与主行对齐（层级靠字重/颜色区分，不缩进），
   * 下载钮行为与逐行下载逐字一致（派发成功即关窗） */
  @Builder
  twCandidateRow(i: number) {
    Row({ space: 8 }) {
      this.candidateThumb(i)
      this.candidateLabel(i, !this.twIsDefaultRow(i))
      if (this.twIsDefaultRow(i) && this.result.candidates[i].kind === 'video' &&
        this.result.candidates[i].twGroup >= 0 &&
        this.twGroupSize(this.result.candidates[i].twGroup) > 1) {
        Button(this.twExpanded.includes(this.result.candidates[i].twGroup) ? '收起' : '展开')
          .border({ width: 1, color: Theme.controlBorder() })
          /* r819 内容区假挂载删，统一玻璃回落 */.padding({ left: 10, right: 10 }).height(34).borderRadius(17).fontSize(14)
          .backgroundColor(Theme.glass()).backgroundEffect(Theme.glassEffect()).fontColor($r('sys.color.font_primary'))
          .flexShrink(0)
          .onClick(() => {
            this.twExpandTapAt = Date.now();
            this.twToggleGroup(this.result.candidates[i].twGroup);
          })
      }
      this.candidateCheck(i)
    }.width('100%').height(60)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 12, right: 14, top: 6, bottom: 6 })
    .borderRadius(16)
    .backgroundColor(Theme.rowBg())
    .onClick(() => { if (Date.now() - this.twExpandTapAt > 350) { this.toggleCandidate(i); } })
  }

  /**
   * r340：下载一条字幕轨道成 SRT 落盘（弹窗不关，用户可接着下别的轨道/视频）。
   * timedtext 地址自带 fmt=srv3——直接追加 fmt=json3 会被服务器忽略、回的还是
   * srv3 的 XML（本地实测坐实），所以已有 fmt 参数时替换其值、没有才追加。
   * 拉取走 Aria2Bridge.fetchText（动态 import，与引擎同款：.so 加载失败不拖垮弹窗），
   * 落点与分享下载同口径：ensurePublicDirPath + MediaHelper.downloadDirForDownload。
   */
  private async downloadSubtitle(index: number): Promise<void> {
    const track: ShareCaptionTrack | undefined = this.result.captions[index];
    if (!track) {
      return;
    }
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    // 593修复(5756)：临时名带随机后缀防并发同毫秒互覆，并登记临时文件
    const uniq: string = `${Date.now()}_${Math.floor(Math.random() * 1000000000)}`;
    const tmpPath: string = `${ctx.tempDir}/subtitle_${uniq}.json`;
    MediaHelper.registerTempFile(tmpPath);
    let stagingPath: string = '';
    try {
      let url: string = track.baseUrl;
      if (/[?&]fmt=[^&]*/.test(url)) {
        url = url.replace(/([?&])fmt=[^&]*/, '$1fmt=json3');
      } else {
        url = url + (url.includes('?') ? '&' : '?') + 'fmt=json3';
      }
      const bridge: typeof import('../services/Aria2Bridge') = await import('../services/Aria2Bridge');
      const jsonText: string = await bridge.fetchText(url, {}, tmpPath);
      const srt: string = spJson3ToSrt(jsonText);
      if (srt.length === 0) {
        throw new Error('字幕轨道没有可用条目');
      }
      await PublicDownloadDir.ensurePublicDirPath(ctx);
      const dir: string = MediaHelper.downloadDirForDownload(ctx);
      let base: string = 'YouTube视频';
      if (this.result.candidates.length > 0) {
        const fn: string = this.result.candidates[0].fileName;
        const dot: number = fn.lastIndexOf('.');
        base = dot > 0 ? fn.substring(0, dot) : fn;
      }
      // 593残余(5772)：文件名带语言+轨道标识，重名排他分配序号，
      // 先写临时文件再提交，失败不丢已有字幕
      const trackTag: string = sanitizeFileName(
        `${track.languageCode}${track.isAsr ? '_asr' : ''}_${index}`);
      let fileName: string = '';
      let path: string = '';
      for (let seq: number = 0; seq < 1000; seq++) {
        const suffix: string = seq === 0 ? '' : ` (${seq})`;
        fileName = sanitizeFileName(`${base}_${trackTag}${suffix}.srt`);
        path = `${dir}/${fileName}`;
        // r757 同类：accessSync 返回 boolean 不抛错
        if (!fs.accessSync(path)) {
          break;
        }
        if (seq === 999) {
          throw new Error('字幕文件名序号已耗尽');
        }
      }
      stagingPath = `${dir}/.subtitle_${uniq}.tmp`;
      MediaHelper.registerTempFile(stagingPath);
      const stagingFile: fs.File = fs.openSync(stagingPath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        writeTextFully(stagingFile.fd, srt);
      } finally {
        fs.closeSync(stagingFile);
      }
      // 提交前复核目标仍不存在（防并发抢占），存在则改序号重分配
      let committed: boolean = false;
      for (let attempt: number = 0; attempt < 20 && !committed; attempt++) {
        let exists: boolean = true;
        try {
          fs.accessSync(path);
        } catch (e) {
          exists = false;
        }
        if (!exists) {
          fs.renameSync(stagingPath, path);
          committed = true;
          stagingPath = '';
        } else {
          const suffix: string = ` (${attempt + 1})`;
          fileName = sanitizeFileName(`${base}_${trackTag}${suffix}.srt`);
          path = `${dir}/${fileName}`;
        }
      }
      if (!committed) {
        throw new Error('字幕文件名序号已耗尽');
      }
      logInfo(`字幕已保存: ${path}`);
      promptAction.showToast({ message: `字幕已保存：${fileName}` });
    } catch (e) {
      logWarn(`字幕下载失败: ${(e as Error).message}`);
      promptAction.showToast({ message: '字幕下载失败' });
    } finally {
      MediaHelper.unregisterTempFile(tmpPath);
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 临时文件可能已被 fetchText 清理
      }
      if (stagingPath.length > 0) {
        MediaHelper.unregisterTempFile(stagingPath);
        try {
          const st = fs.statSync(stagingPath);
          if (st.ino === BigInt(0)) {
            logWarn(`字幕跳过半成品清理：打开时 inode 为零 path=${stagingPath}`);
          } else {
            fs.unlinkSync(stagingPath);
          }
        } catch (e) {
          logWarn(`字幕半成品复核或清理失败 path=${stagingPath}`);
        }
      }
    }
  }

  /** r776：候选列表高度按真实行高累加（candidateRow/twCandidateRow 固定 60，
   * 此前视频/音频按 56 算，2 行少算 4vp 致列表可滚、滚动条压行），行间距 6 */
  private candidateListHeight(indices: number[], cap: number, withThumb: boolean): number {
    let total: number = 0;
    for (const idx of indices) {
      total += 60;
    }
    if (indices.length > 1) {
      total += (indices.length - 1) * 6;
    }
    return Math.min(total, cap);
  }

  private allCandidateIndices(): number[] {
    const out: number[] = [];
    for (let i: number = 0; i < this.result.candidates.length; i++) {
      out.push(i);
    }
    return out;
  }

  build() {
    Column({ space: 8 }) {
      Text(this.result.title).fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
        .textAlign(TextAlign.Start)
      if (this.result.candidates.length > 1) {
        this.candidateSubRow()
      }
      if (this.result.candidates.some((c: ShareCandidate) => c.isLive)) {
        // r961：静态图片与实况合并为单一滚动列表，不分区；
        // 按候选原始顺序排列，实况图+视频配对相邻，下载钮固定在列表下方
        List({ space: 6 }) {
          ForEach(this.allCandidateIndices(), (idx: number) => {
            ListItem() {
              this.candidateRow(idx)
            }
          }, (idx: number) => `${idx}`)
        }
        .width('100%')
        .height(this.candidateListHeight(this.allCandidateIndices(),
          this.result.captions.length > 0 ? 320 : 440, true))
        .padding({ right: 18 })
        .scrollBar(BarState.Auto)
        .scrollBarWidth(4)
      } else if (this.twGrouped()) {
        // r512：推特分组呈现——默认只列各组最高档 + 全部图片，低档位展开本组才见；
        // 「全部下载」只下默认集合（HomeTab 侧按组标记选档），逐行下载仍可下任意档
        List({ space: 6 }) {
          ForEach(this.twVisibleIndices(), (idx: number) => {
            ListItem() {
              this.twCandidateRow(idx)
            }
          }, (idx: number) => `${idx}`)
        }
        .width('100%')
        .height(this.candidateListHeight(this.twVisibleIndices(), 300, false))
        // r777：右预留滚动条槽18，滑轨离行约14不压行；副行右padding32对齐勾选圆
        .padding({ right: 18 })
        .scrollBar(BarState.Auto)
        .scrollBarWidth(4)
      } else {
        List({ space: 6 }) {
          ForEach(this.result.candidates, (c: ShareCandidate, i: number) => {
            ListItem() {
              this.candidateRow(i)
            }
          }, (c: ShareCandidate, i: number) => `${i}`)
        }
        .width('100%')
        .height(this.candidateListHeight(this.allCandidateIndices(), 300, true))
        // r777：右预留滚动条槽18，滑轨离行约14不压行；副行右padding32对齐勾选圆
        .padding({ right: 18 })
        .scrollBar(BarState.Auto)
        .scrollBarWidth(4)
      }
      if (this.result.captions.length > 0) {
        Text('字幕').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%')
        List({ space: 6 }) {
          ForEach(this.result.captions, (t: ShareCaptionTrack, i: number) => {
            ListItem() {
              Row({ space: 8 }) {
                Text(spCaptionLabel(t)).fontSize(15).fontColor(Theme.text()).layoutWeight(1)
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                Button('下载').border({ width: 1, color: Theme.controlBorder() })
                  /* r819 内容区假挂载删，统一玻璃回落 */.padding({ left: 14, right: 14 }).height(34).borderRadius(17).fontSize(14)
                  .backgroundColor(Theme.glass()).backgroundEffect(Theme.glassEffect()).fontColor($r('sys.color.font_primary'))
                  .onClick(() => {
                    this.downloadSubtitle(i);
                  })
              }.width('100%').padding({ left: 12, right: 14, top: 6, bottom: 6 })
                  .borderRadius(16).backgroundColor(Theme.rowBg())
            }
          }, (t: ShareCaptionTrack, i: number) => `${i}`)
        }
        .width('100%')
        .height(Math.min(this.result.captions.length * 46 + Math.max(this.result.captions.length - 1, 0) * 6, 120)) // r960 字幕区限高
        // r777：右预留滚动条槽18，滑轨离行约14不压行；副行右padding32对齐勾选圆
        .padding({ right: 18 })
        .scrollBar(BarState.Auto)
        .scrollBarWidth(4)
      }
      // r768：底部取消+开始下载(N)（此前 candidateBottomBar 定义未调用，图一缺钮真因）
      this.candidateBottomBar()
    }
    .padding(this.embedded ? 0 : 16)
    .width('100%')
  }
}


/** 独立形态结果弹窗：面板外套 CustomDialog（新建下载入口走嵌入形态） */
@CustomDialog
export struct ShareResultDialog {
  controller?: CustomDialogController;
  /** r781：加号流程传 true 保留取消钮，浏览器入口默认 false */
  showCancel: boolean = false;
  result: ShareParseResult = new ShareParseResult();
  onDownloadOne: (index: number) => boolean = (index: number): boolean => false;
  onDownloadAll: () => boolean[] = (): boolean[] => [];
  onDownloadSelected: (indices: number[]) => boolean[] =
    (indices: number[]): boolean[] => [];
  defaultSelectedIndices: number[] = [];
  onDismiss: () => void = () => {};

  build() {
    ShareResultPanel({
      showCancel: this.showCancel,
      result: this.result,
      onDownloadOne: this.onDownloadOne,
      onDownloadAll: this.onDownloadAll,
      onDownloadSelected: this.onDownloadSelected,
      defaultSelectedIndices: this.defaultSelectedIndices,
      onRequestClose: () => {
        this.controller?.close();
      },
      onDismiss: () => {
        this.onDismiss();
      }
    })
  }
}

/** 删除确认：文案与原版一致——“确定要删除 "xxx" 吗？”+ 删除（红色）。
 * r290：「取消」按钮曾按用户要求删除，取消走点弹窗外/侧滑（autoCancel 默认开）。
 * r333：用户定向修正——仅删除确认弹窗恢复「取消」按钮（中性玻璃，与「删除」
 * 同底同描边、主文字色），在左、「删除」在右；点「取消」只关弹窗、无副作用，
 * 点弹窗外关闭的行为保留。其他弹窗不放取消按钮的规则不变。
 * r434：「取消」/「删除」同改内容区玻璃配方（Theme.glass() +
 * BlurStyle.Thin），撤平灰填充；「删除」红字不变。 */
@CustomDialog
export struct DeleteConfirmDialog {
  controller?: CustomDialogController;
  taskName: string = '';
  onConfirm: () => void = () => {};
  onDismiss: () => void = () => {};

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column({ space: 8 }) {
      Text('确认删除').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
      Text(`确定要删除 "${this.taskName}" 吗？下载好的文件也会一起删掉。`)
        .fontSize(13).fontColor(Theme.muted())
      Row({ space: 8 }) {
        // r782：删除确认类恢复取消钮（r779 误删），与删除等宽；点空白不关、侧滑关
        Button('取消').border({ width: 1, color: Theme.controlBorder() })/* r819 内容区假挂载删，统一玻璃回落 */.padding({ left: 12, right: 12 }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Theme.text()).borderRadius(24)
          .onClick(() => {
            this.controller?.close();
          })
        Button('删除').border({ width: 1, color: Theme.controlBorder() })/* r819 内容区假挂载删，统一玻璃回落 */.padding({ left: 12, right: 12 }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Color.Red).borderRadius(24)
          .onClick(() => {
            this.onConfirm();
          })
      }
      .width('100%')
    }
    .padding(16).width('100%').backgroundColor(Color.Transparent).borderRadius(24) // r824 撤 r802 实底：控制器材质+模糊背板透出，与其他弹窗统一
  }
}

/**
 * r491：单任务限速输入弹窗（首页长按菜单与任务详情页共用）。
 * 样式照 NewDownloadDialog：标题 + 圆角数字输入框 + 说明小字 + 玻璃动作钮，
 * 无取消钮（点外侧/侧滑关）。输入 KB/s：空或 0 = 不限速（清除单任务限速）；
 * 点「确定」把解析后的数值（非法输入按 0）交 onConfirm，关弹窗由调用方做。
 */
@CustomDialog
export struct SpeedLimitDialog {
  controller?: CustomDialogController;
  /** 当前限速（KB/s，0 = 未设置），打开时预填 */
  currentKBps: number = 0;
  /** HLS 任务的提示文案不同（aria2 批量分片只受全局限速，见 build 内说明行） */
  isHls: boolean = false;
  onConfirm: (kbps: number) => void = () => {};
  onDismiss: () => void = () => {};
  @State localText: string = '';

  aboutToAppear(): void {
    this.localText = this.currentKBps > 0 ? `${this.currentKBps}` : '';
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column({ space: 8 }) {
      Text('下载限速').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
      TextInput({ placeholder: '限速 KB/s（空或 0 = 不限速）', text: this.localText })
        .defaultFocus(true)
        .enableKeyboardOnFocus(true)
        .height(40).borderRadius(20).padding({ left: 16, right: 16 })
        .backgroundColor(Theme.inputBg())
        .placeholderColor('#8E8E93')
        .fontColor($r('sys.color.font_primary'))
        .type(InputType.Number)
        .onChange((v: string) => {
          this.localText = v;
        })
      Text(this.isHls
        ? '只对本任务生效。HLS 的 aria2 批量分片下载只受全局限速，本设置作用于其余下载路径。'
        : '只对本任务生效：下次启动该任务时按此限速下载（非 aria2 路径即时生效）。')
        .fontSize(12).fontColor(Theme.muted())
      Row({ space: 12 }) {
        Button('确定')
        .border({ width: 1, color: Theme.controlBorder() })
        /* r819 内容区假挂载删，统一玻璃回落 */
        .layoutWeight(1).height(48).borderRadius(24)
        .fontSize(15)
        .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
        .fontColor(Theme.text()).focusable(false)
        .onClick(() => {
          const parsed: number = parseInt(this.localText.trim(), 10);
          const safe: number = Number.isSafeInteger(parsed) && parsed >= 0
            ? Math.min(parsed, 1048576) : 0;
          this.onConfirm(safe);
        })
      }.width('100%')
    }
    .padding(16)
    .width('100%')
  }
}

/**
 * Phase 4：添加备用源输入弹窗（首页长按菜单用）。样式照 SpeedLimitDialog：
 * 标题 + 圆角输入框 + 说明小字 + 玻璃动作钮，无取消钮（点外侧/侧滑关）。
 * 点「确定」把原始输入交 onConfirm，校验在引擎 addMirrorUrl，关弹窗由调用方做。
 */
@CustomDialog
export struct MirrorUrlDialog {
  controller?: CustomDialogController;
  /** 已有备用源个数（说明文案用） */
  mirrorCount: number = 0;
  onConfirm: (url: string) => void = () => {};
  onDismiss: () => void = () => {};
  @State localText: string = '';

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column({ space: 8 }) {
      Text('添加备用源').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
      TextInput({ placeholder: '粘贴同一文件的备用 CDN 链接', text: this.localText })
        .defaultFocus(true)
        .enableKeyboardOnFocus(true)
        .height(40).borderRadius(20).padding({ left: 16, right: 16 })
        .backgroundColor(Theme.inputBg())
        .placeholderColor('#8E8E93')
        .fontColor($r('sys.color.font_primary'))
        .onChange((v: string) => {
          this.localText = v;
        })
      Text(this.mirrorCount > 0
        ? `已有 ${this.mirrorCount} 个备用源。下载时分片在主链接与各备用源间轮询拉取，坏源自动剔除。`
        : '下载时分片在主链接与备用源间轮询拉取，坏源自动剔除；须为同一文件且支持断点续传。')
        .fontSize(12).fontColor(Theme.muted())
      Row({ space: 12 }) {
        Button('确定')
          .border({ width: 1, color: Theme.controlBorder() })
          /* r819 内容区假挂载删，统一玻璃回落 */.layoutWeight(1).height(48).borderRadius(24)
          .fontSize(15).backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
          .fontColor(Theme.text()).focusable(false)
          .onClick(() => {
            this.onConfirm(this.localText);
          })
      }.width('100%')
    }
    .padding(16)
    .width('100%')
  }
}
